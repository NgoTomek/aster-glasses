// Cloud bridge (docs/wave2/cloud-bridge-design.md §5.4, §5.10, §5.11; crits S9, S19; wave-2 build plan step P7): the
// phone's machine jobs, kept on this phone so the Jobs screen opens at once and offline, and the event pump resumes
// from its cursor after a relaunch.
//
// - One file, `Application Support/Hands/jobs.json`, written atomically with file protection
//   `completeUntilFirstUserAuthentication`, in a folder excluded from device backups, like HistoryStore. Writes are
//   coalesced (about 0.5 s); a change of the heartbeat clocks alone (every events page moves them) is written at most
//   once a minute. The format, the caps (200 jobs, 30 days) and the off-the-record redaction are HandsStoreCodec's
//   (Conversation/Logic, hostless-tested).
// - The single owner of the reducer state: the pump applies pages and snapshots here, the coordinator (P8) its own
//   moves; each returns the HandsChange list the reducer made, so the caller updates the board, the lens and the phone.
// - A file that exists but can't be read (a launch before first unlock, an I/O error) is never replaced: writes are
//   held until protected data becomes available and the file reads again.
// Never logs content: only `hands_store_error {op, ...}` with codes and counts.

import Combine
import Foundation
import UIKit

@MainActor
final class HandsStore: ObservableObject {
    @Published private(set) var snapshot: HandsStoreSnapshot
    let fileURL: URL?
    /// The file exists but could not be read: writes are held so it is never replaced by a partial copy.
    private(set) var readFailed = false

    private let log: ProbeLog?
    private let clock: () -> Date
    private var saveTask: Task<Void, Never>?
    /// Something changed in memory since the file was read (a held read that succeeds later then keeps memory).
    private var changedSinceLoad = false
    /// When the file was last written (the store's clock), for the clocks-only rule below.
    private var lastSaveAt: Date?
    private var backupExclusionChecked = false
    nonisolated(unsafe) private var protectedDataObserver: NSObjectProtocol?

    static let saveDelayNs: UInt64 = 500_000_000
    /// Every events page carries the machine's record, so its heartbeat (`lastSeen`) and the "checked" time move about
    /// every 20 s while the pump runs. A change of those clocks alone rewrites the file (up to 200 jobs, encoded on the
    /// main actor) at most this often; any other change is written at once (coalesced).
    static let clockSaveInterval: TimeInterval = 60

    /// `directory` nil = Application Support/Hands. Tests pass a temporary folder and a clock.
    init(directory: URL? = nil, log: ProbeLog? = nil, clock: @escaping () -> Date = { Date() }) {
        let folder = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Hands", isDirectory: true)
        fileURL = folder?.appendingPathComponent("jobs.json")
        self.log = log
        self.clock = clock
        snapshot = HandsStoreSnapshot()
        load()
        if readFailed { watchForProtectedData() }
    }

    deinit {
        if let protectedDataObserver { NotificationCenter.default.removeObserver(protectedDataObserver) }
    }

    var state: HandsState { snapshot.state }
    var now: Date { clock() }

    // MARK: Changes

    /// A page of the events long-poll.
    @discardableResult
    func apply(_ page: HandsEventsPage) -> [HandsChange] { mutate { $0.apply(page, now: $1) } }

    /// The status reply.
    @discardableResult
    func applyStatus(_ reply: HandsStatusReply) -> [HandsChange] { mutate { $0.applyStatus(reply, now: $1) } }

    /// A machine record from another reply (create).
    @discardableResult
    func noteMachine(_ machine: HandsMachine) -> [HandsChange] { mutate { $0.noteMachine(machine, now: $1) } }

    /// GET jobs (`includesClosed` for open=0). `requestedAt` is when it was asked (HandsState.applySnapshot).
    @discardableResult
    func applySnapshot(_ reply: HandsJobsReply, includesClosed: Bool, requestedAt: Date) -> [HandsChange] {
        mutate { $0.applySnapshot(reply, includesClosed: includesClosed, requestedAt: requestedAt, now: $1) }
    }

    /// The phone's own moves (create, decide, cancel, stop everything, resume).
    @discardableResult
    func apply(_ action: HandsLocalAction) -> [HandsChange] { mutate { $0.apply(action, now: $1) } }

    func setMemo(_ memo: HandsJobMemo, for jobId: String) {
        _ = mutate { snapshot, _ in
            snapshot.setMemo(memo, for: jobId)
            return []
        }
    }

    /// The last answer to "does the server have the lane?" (crit S19).
    func noteLane(available: Bool) {
        _ = mutate { snapshot, now in
            snapshot.noteLane(available: available, at: now)
            return []
        }
    }

    /// The remembered lane while it may stand in for a probe, else nil.
    func rememberedLane() -> HandsRememberedLane? { snapshot.rememberedLane(now: clock()) }

    private func mutate(_ body: (inout HandsStoreSnapshot, Date) -> [HandsChange]) -> [HandsChange] {
        let now = clock()
        var next = snapshot
        let changes = body(&next, now)
        next = HandsStoreCodec.retained(next, now: now)
        if next != snapshot {
            let clocksOnly = Self.withoutClocks(next) == Self.withoutClocks(snapshot)
            snapshot = next
            changedSinceLoad = true
            if !clocksOnly || lastSaveAt.map({ now.timeIntervalSince($0) >= Self.clockSaveInterval }) ?? true {
                scheduleSave()
            }
        }
        return changes
    }

    /// The snapshot without the clocks every heartbeat moves (when the machine was last seen, and last heard).
    private static func withoutClocks(_ snapshot: HandsStoreSnapshot) -> HandsStoreSnapshot {
        var out = snapshot
        out.machineCheckedAt = nil
        out.state.machine?.lastSeen = nil
        return out
    }

    // MARK: The file

    /// Writes the file now (and cancels a pending coalesced write). Held while the file can't be read.
    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        guard let fileURL, !readFailed else { return }
        lastSaveAt = clock()
        let data = HandsStoreCodec.encode(snapshot, now: clock())
        let fm = FileManager.default
        do {
            let folder = fileURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: folder.path) {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true,
                                       attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
                backupExclusionChecked = false
            }
            if !backupExclusionChecked {
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                var target = folder
                try? target.setResourceValues(values)
                backupExclusionChecked = true
            }
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            // Best effort: the server keeps open jobs for 7 days and closed ones for 24 h; a failed write never blocks.
            log?.log("hands_store_error", data: ["op": "write", "bytes": .int(data.count)])
        }
    }

    private func scheduleSave() {
        guard saveTask == nil else { return }
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: HandsStore.saveDelayNs)
            guard let self, !Task.isCancelled else { return }
            self.saveTask = nil
            self.saveNow()
        }
    }

    private func load() {
        guard let fileURL else { return }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            // A file that exists but can't be read is not "no jobs": hold every write until it reads.
            if FileManager.default.fileExists(atPath: fileURL.path) {
                readFailed = true
                log?.log("hands_store_error", data: ["op": "read"])
            }
            return
        }
        if let decoded = HandsStoreCodec.decode(data, now: clock()) {
            snapshot = decoded
        } else {
            // Not a store file: the next write replaces it (the server holds the open jobs).
            log?.log("hands_store_error", data: ["op": "decode", "bytes": .int(data.count)])
        }
        changedSinceLoad = false
    }

    private func watchForProtectedData() {
        guard protectedDataObserver == nil else { return }
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.retryLoadAfterReadFailure() }
        }
    }

    /// Reads the held file again. If memory changed meanwhile, memory is newer and wins; otherwise the file does.
    func retryLoadAfterReadFailure() {
        guard readFailed else { return }
        let current = snapshot
        let changed = changedSinceLoad
        readFailed = false
        load()
        if readFailed { return }
        if let protectedDataObserver { NotificationCenter.default.removeObserver(protectedDataObserver) }
        protectedDataObserver = nil
        if changed {
            snapshot = current
            changedSinceLoad = true
            scheduleSave()
        }
    }
}
