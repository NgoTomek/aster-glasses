// Patch M5 Share Extension inbox drain (docs/memory-import-m5/SPEC.md rev 2 §3.1). Owner P1. App-only.
//
// - Inbox key pair at the first ready memory unlock (`InboxKeyStore`; public key to `AppGroup/inbox-key.pub`).
// - Drained on the Darwin notification `app.aster.pocket.inbox` (app running), at launch, on
//   `scenePhase == .active` (`AsterPocketApp`), and at glasses-session start (Step 6 wires
//   `inboxDrain.drain(reason: .session)`). A suspended app gets no Darwin notification; the next open drains.
// - Each committed job is claimed with an `O_EXCL` marker, opened in memory with the app-only key, handed to
//   `MemoryImporter.submit` (P5, through `submit`), and deleted only after the document commit (`.accepted`,
//   `.alreadySaved`, `.rereading`). A refusal like "Memory is off" keeps the ciphertext for a later drain.
// - `.tmp-` folders (and folders without `job.json`) older than 1 hour are removed. Nothing is ever read from them.
// - "Forget everything" (`vault.onWipe`) deletes the inbox, the private key and `inbox-key.pub`.
// Logs counts, reasons and codes only; never a name, text or URL. Nothing here has run on the founder's phone.

import Combine
import CryptoKit
import Foundation

@MainActor
final class InboxDrain: ObservableObject {
    /// App Group shared with `AsterShareExtension` (both targets' entitlements).
    static let appGroup = InboxFormat.appGroup
    /// Darwin notification the extension posts after the atomic rename.
    static let darwinName = InboxFormat.darwinName
    /// One drain per process (the Darwin callback has no context).
    static let shared = InboxDrain()

    /// Committed jobs still in the inbox after the last drain (Memory page "1 shared item waiting · Read now", P2).
    @Published private(set) var waiting = 0
    @Published private(set) var oldestWaiting: Date?
    /// The importer's last refusal for an inbox job (P2 may show "Couldn't save · Memory is off" on the Waiting row).
    @Published private(set) var lastRefusal: ImportRefusal?
    /// Review fix: shared jobs deleted without being saved (sealed to an older key, corrupt, or refused for good:
    /// too many, too large, unsupported) since the wearer last dismissed the line. The Memory page shows
    /// "1 shared item couldn't be opened · Share it again".
    @Published private(set) var droppedJobs = 0

    /// `MemoryImporter.submit` (P5). Wired in Step 6; while nil, jobs wait in the inbox untouched.
    var submit: ((ImportJob) async -> ImportAccept)?
    /// Review fix: `MemoryImporter.submitDetailed` — also says whether every item's bytes are held (`durable`). When
    /// set it is used instead of `submit`, and an accepted job that is not durable stays in the inbox.
    var submitDetailed: ((ImportJob) async -> (accept: ImportAccept, durable: Bool))?
    /// Memory ready (vault unlocked): the inbox key is only made then.
    var isMemoryReady: () -> Bool = { false }
    var log: (String, [String: JSONValue]) -> Void = { _, _ in }

    let keys = InboxKeyStore()
    /// Per-process claim token (a marker with another token was left by a dead process).
    private let token = UUID().uuidString
    private var draining = false
    private var drainAgain = false
    private var observing = false
    private var stateWatch: AnyCancellable?
    private var wipeGeneration = 0

    init() {}

    var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroup)
    }

    // MARK: Wiring

    /// Darwin observer; idempotent.
    func startObservingDarwin() {
        guard !observing else { return }
        observing = true
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        Unmanaged.passUnretained(self).toOpaque(),
                                        { _, _, _, _, _ in
                                            Task { @MainActor in await InboxDrain.shared.drain(reason: .darwin) }
                                        },
                                        Self.darwinName as CFString, nil, .deliverImmediately)
    }

    /// Makes the key and drains when memory becomes ready.
    func watchMemoryReady(_ ready: AnyPublisher<Bool, Never>) {
        stateWatch = ready.removeDuplicates().filter { $0 }.sink { [weak self] _ in
            guard let self else { return }
            self.ensureKey()
            Task { await self.drain(reason: .launch) }
        }
    }

    // MARK: Key

    /// Creates the key pair if missing (memory ready only) and keeps `inbox-key.pub` equal to it.
    func ensureKey() {
        guard isMemoryReady(), let container = containerURL else { return }
        do {
            let key = try keys.loadOrCreate()
            let pub = key.publicKey.x963Representation
            let url = container.appendingPathComponent(InboxFormat.publicKeyFile)
            if (try? Data(contentsOf: url)) != pub {
                try pub.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                log("inbox_key_published", [:])
            }
            // Review fix: never in a device backup (an atomic write replaces the file, so set it every time).
            InboxFormat.excludeFromBackup(url)
        } catch MemoryVaultError.locked {
            log("inbox_key_waiting", ["reason": "locked"])
        } catch {
            log("inbox_key_failed", [:])
        }
    }

    /// Review fix: once at launch (existing installs too): the key file and the Inbox folder leave device backups.
    func protectFromBackup() {
        guard let container = containerURL else { return }
        InboxFormat.excludeFromBackup(container.appendingPathComponent(InboxFormat.publicKeyFile))
        InboxFormat.excludeFromBackup(InboxFolderRules.inbox(in: container))
    }

    /// The wearer dismissed "N shared items couldn't be opened".
    func clearDropped() { droppedJobs = 0 }

    // MARK: Drain

    /// Drains every committed job once. Calls while a drain runs are folded into one more pass.
    func drain(reason: InboxDrainReason) async {
        if draining { drainAgain = true; return }
        draining = true
        defer { draining = false }
        repeat {
            drainAgain = false
            await drainOnce(reason: reason)
        } while drainAgain
    }

    private func drainOnce(reason: InboxDrainReason) async {
        guard let container = containerURL else { return }
        ensureKey()
        let inbox = InboxFolderRules.inbox(in: container)
        let scan = InboxFolderRules.scan(inbox: inbox, now: Date())
        for url in scan.stale { try? FileManager.default.removeItem(at: url) }
        defer { recount(inbox) }
        guard !scan.committed.isEmpty else {
            if !scan.stale.isEmpty { log("inbox_drain", ["reason": .string(reason.rawValue), "stale": .int(scan.stale.count)]) }
            return
        }
        let key: P256.KeyAgreement.PrivateKey
        do {
            guard let k = try keys.load() else {
                log("inbox_drain_waiting", ["reason": .string(reason.rawValue), "why": "no_key", "jobs": .int(scan.committed.count)])
                return
            }
            key = k
        } catch {
            log("inbox_drain_waiting", ["reason": .string(reason.rawValue), "why": "key_locked", "jobs": .int(scan.committed.count)])
            return
        }
        guard submit != nil || submitDetailed != nil else {
            log("inbox_drain_waiting", ["reason": .string(reason.rawValue), "why": "no_importer", "jobs": .int(scan.committed.count)])
            return
        }
        let keyId = InboxFormat.keyId(key.publicKey)
        let generation = wipeGeneration
        var done = 0, kept = 0, dropped = 0
        for job in scan.committed {
            guard generation == wipeGeneration else { return }
            guard InboxFolderRules.claim(job: job, token: token) else { continue }
            let opened: InboxOpenedJob
            do {
                opened = try InboxOpener.openJob(at: job, key: key)
            } catch {
                let e = error as? InboxOpenError ?? .badFile
                if InboxDrainRule.disposition(e) == .delete {
                    // Sealed to an older key (a restore brought back `inbox-key.pub` without its private key) or
                    // corrupt: either way it can never be opened. Counted so the Memory page says so.
                    let jobKey = InboxOpener.jobKeyId(at: job)
                    let staleKey = e == .authentication && jobKey != nil && jobKey != keyId
                    try? FileManager.default.removeItem(at: job)
                    dropped += 1
                    droppedJobs += 1
                    log("inbox_job_unopenable", ["code": .string(staleKey ? "stale_key" : String(describing: e))])
                } else {
                    InboxFolderRules.release(job: job)
                    kept += 1
                }
                continue
            }
            guard let importJob = InboxJobMapping.importJob(opened) else {
                try? FileManager.default.removeItem(at: job)
                dropped += 1
                droppedJobs += 1
                continue
            }
            let result: ImportAccept
            let durable: Bool
            if let submitDetailed {
                (result, durable) = await submitDetailed(importJob)
            } else if let submit {
                result = await submit(importJob)
                durable = true
            } else {
                InboxFolderRules.release(job: job)
                continue
            }
            guard generation == wipeGeneration else { return }
            if case .refused(let why) = result { lastRefusal = why } else { lastRefusal = nil }
            switch InboxDrainRule.disposition(result, durable: durable) {
            case .delete:
                try? FileManager.default.removeItem(at: job)
                if case .refused = result { dropped += 1; droppedJobs += 1 } else { done += 1 }
            case .keep:
                InboxFolderRules.release(job: job)
                kept += 1
            }
        }
        log("inbox_drain", ["reason": .string(reason.rawValue), "done": .int(done), "kept": .int(kept),
                            "dropped": .int(dropped), "stale": .int(scan.stale.count)])
    }

    private func recount(_ inbox: URL) {
        let scan = InboxFolderRules.scan(inbox: inbox, now: Date())
        waiting = scan.committed.count
        oldestWaiting = scan.committed.compactMap {
            try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate
        }.min()
    }

    // MARK: Forget everything

    /// Deletes the inbox folder, the private key and `inbox-key.pub`. A new pair is made at the next ready unlock.
    func wipe() {
        wipeGeneration += 1
        keys.destroy()
        if let container = containerURL {
            try? FileManager.default.removeItem(at: InboxFolderRules.inbox(in: container))
            try? FileManager.default.removeItem(at: container.appendingPathComponent(InboxFormat.publicKeyFile))
        }
        waiting = 0
        oldestWaiting = nil
        lastRefusal = nil
        droppedJobs = 0
        log("inbox_wiped", [:])
    }
}

extension AppModel {
    /// The share inbox drain (Step 6: `inboxDrain.submit = { await importer.submit($0) }`, and
    /// `inboxDrain.drain(reason: .session)` at glasses-session start).
    var inboxDrain: InboxDrain { InboxDrain.shared }

    /// Called once from `AsterPocketApp.init` after `onLaunch()`.
    func startInbox() {
        let drain = InboxDrain.shared
        drain.isMemoryReady = { [weak self] in self?.vault.state == .ready }
        drain.log = { [weak self] event, data in self?.log.log(event, data: data) }
        vault.onWipe.append { InboxDrain.shared.wipe() }
        drain.watchMemoryReady(vault.$state.map { $0 == .ready }.eraseToAnyPublisher())
        drain.protectFromBackup()
        drain.startObservingDarwin()
        Task { await drain.drain(reason: .launch) }
    }
}
