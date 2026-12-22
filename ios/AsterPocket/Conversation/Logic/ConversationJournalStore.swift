// s1023 journal (J1-J3; docs/s1023/journal-design.md §5, §7, §8 and its critique): the conversation journal's writer.
//
// - Threading: one serial utility queue. Every public method stamps the time (and the newest probe seq) on the
//   caller's thread and enqueues; nothing waits on the queue except the tests' `drain()`. Masking, encoding, file I/O,
//   rewrites and the backfill run on the queue, never on the main thread.
// - Files: Documents/conversations/conv-<start>-<id8>.jsonl, one per conversation, appended one line per record
//   (no user-space buffer: an app crash loses nothing already written), fsynced at boundaries (header, off the record,
//   end, call connected / renewal swap / reconnected / session end), at most 10 s after the first unsynced append
//   (checked on append) and on `flush()`. Protection class C (writable while locked after the first unlock, when
//   renewals happen), folder excluded from backup, never pruned (the wearer deletes).
// - A rewrite (off the record, forgetting a note, its Undo, privatising a memory call or Aster's line) closes the open
//   handle first; the next append reopens at the END (critique C4). Off the record and deletes also drop buffered
//   lines.
// - A failed write (an I/O error) keeps up to 500 lines in order and retries them on the next append; overflow drops
//   the oldest and leaves one `gap` record (critique C22: no conversation can start before the first unlock).
// - The probe observer (`observe`) runs on whatever thread logged: it filters `journal_*` before taking any lock,
//   keeps the run and the max seq, and only enqueues (critique C16).
// - A completed call follows its response's conversation and a result its call's (critique C11): a slow call never
//   lands in the file of a conversation that began after it.
// - Deleting and forgetting work even while the journal is off (they are the wearer's privacy controls).
// - s1023 review: forgetting a note follows the turn rule (`JournalForgetTurns`), and for the Undo window every record
//   written after the forget is checked too (the Forgotten card, the forget call, Aster's "Done"), stashed for the Undo.
// Logs counts and codes only (`journal_*` probe events). PURE (Foundation only; compiled into AsterPocketTests).
// Nothing here is hardware-verified: Data Protection is not enforced in the simulator.

import Foundation

// MARK: - File system seam

/// The writer's only way to the disk (tests inject failures and record threads and options through it).
protocol JournalFileSystem: AnyObject, Sendable {
    /// Creates the folder if needed: protection class C, excluded from backup.
    func prepareDirectory(_ url: URL) throws
    /// Opens `url` for appending: created empty with class C protection when missing, positioned at the END (a reopened
    /// file is never overwritten from offset 0). A non-empty file whose last byte is not `\n` (a line torn by a crash)
    /// gets `\n` first, so the torn line stays one bad line that readers skip.
    func openForAppend(_ url: URL) throws -> FileHandle
    func write(_ data: Data, to handle: FileHandle) throws
    func synchronize(_ handle: FileHandle) throws
    func close(_ handle: FileHandle)
    /// Atomic replace (temp file + rename) with class C protection.
    func replace(_ url: URL, with data: Data) throws
    func remove(_ url: URL) throws
    func read(_ url: URL) -> Data?
    /// The first `max` bytes (a header line).
    func readPrefix(_ url: URL, max: Int) -> Data?
    func list(_ directory: URL) -> [URL]
    func size(_ url: URL) -> Int
}

final class LocalJournalFileSystem: JournalFileSystem {
    static let protection = FileProtectionType.completeUntilFirstUserAuthentication

    init() {}

    func prepareDirectory(_ url: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.protectionKey: Self.protection])
        }
        var dir = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
    }

    func openForAppend(_ url: URL) throws -> FileHandle {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path),
           !fm.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: Self.protection]) {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forUpdating: url)
        do {
            let end = try handle.seekToEnd()
            if end > 0 {
                try handle.seek(toOffset: end - 1)
                let last = try handle.read(upToCount: 1)
                _ = try handle.seekToEnd()
                if last != Data([0x0A]) { try handle.write(contentsOf: Data([0x0A])) }
            }
        } catch {
            try? handle.close()
            throw error
        }
        return handle
    }

    func write(_ data: Data, to handle: FileHandle) throws { try handle.write(contentsOf: data) }
    func synchronize(_ handle: FileHandle) throws { try handle.synchronize() }
    func close(_ handle: FileHandle) { try? handle.close() }

    func replace(_ url: URL, with data: Data) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func remove(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    func read(_ url: URL) -> Data? { try? Data(contentsOf: url) }

    func readPrefix(_ url: URL, max: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: max)
    }

    func list(_ directory: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func size(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
    }
}

// MARK: - Values the glue hands over

/// The header's build, device and settings blocks (built by the app glue, which can read the bundle and settings).
struct JournalHeaderContext: Sendable, Equatable {
    var build: JournalFields = [:]
    var device: JournalFields = [:]
    var settings: JournalFields = [:]
}

struct JournalWearerLine: Sendable, Equatable {
    var text: String
    var item: String?
    var late: Bool
    var sideTalk: Bool
    /// As heard; nil = unknown (a late line whose turn Aster did not answer, critique C1).
    var addressed: Bool?
    /// Critique C7: a voice memo is recording.
    var memo: Bool
}

struct JournalCall: Sendable, Equatable {
    var name: String
    var callId: String
    var responseId: String?
    var arguments: String
    var isComplete: Bool = true
    var itemStatus: String? = nil
}

struct JournalResponse: Sendable, Equatable {
    var id: String?
    var status: String?
    var reason: String?
    /// `ConversationController.originName`: voice / text / phone / unknown.
    var origin: String
    /// The controller's current input item (used only when the probe did not say which item this response answers).
    var item: String?
    var answered: Bool
    var sideTalk: Bool
    var hadAudio: Bool
    var calls: [JournalCall]
    var replyText: String
}

struct JournalLink: Sendable, Equatable {
    var title: String
    var url: String
}

/// Where the vault's sealed values come from (critique C9: snapshotted at a conversation start and on vault changes,
/// computed on the queue, never per record on the main actor).
struct JournalSealedSources: Sendable {
    var records: [MemoryRecord] = []
    var memos: [VoiceMemo] = []
    /// `MemoryConversation.transcriptSealedValues` (values spoken in a recalled memo).
    var transcript: [String] = []
}

/// `.journal-state.json` (hidden in Files): the backfill's progress, and the ids deleted or taken off the record while
/// it is unfinished (critique C10: a resumed pass never resurrects them).
struct JournalState: Codable, Equatable, Sendable {
    struct Backfill: Codable, Equatable, Sendable {
        var archiveDone = false
        var historyDone = false
        var done: [UUID] = []

        enum CodingKeys: String, CodingKey { case archiveDone = "archive_done", historyDone = "history_done", done }

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            archiveDone = (try? c.decodeIfPresent(Bool.self, forKey: .archiveDone)) ?? false
            historyDone = (try? c.decodeIfPresent(Bool.self, forKey: .historyDone)) ?? false
            done = (try? c.decodeIfPresent([UUID].self, forKey: .done)) ?? []
        }
    }

    var v = 1
    var backfill = Backfill()
    var deleted: [UUID] = []
    var offRecord: [UUID] = []

    enum CodingKeys: String, CodingKey { case v, backfill, deleted, offRecord = "off_record" }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = (try? c.decodeIfPresent(Int.self, forKey: .v)) ?? 1
        backfill = (try? c.decodeIfPresent(Backfill.self, forKey: .backfill)) ?? Backfill()
        deleted = (try? c.decodeIfPresent([UUID].self, forKey: .deleted)) ?? []
        offRecord = (try? c.decodeIfPresent([UUID].self, forKey: .offRecord)) ?? []
    }

    var finished: Bool { backfill.archiveDone && backfill.historyDone }
}

/// A small insertion-ordered map that forgets its oldest keys past `limit`.
struct JournalBoundedMap<Key: Hashable, Value> {
    let limit: Int
    private var values: [Key: Value] = [:]
    private var order: [Key] = []

    init(limit: Int) { self.limit = limit }

    subscript(key: Key) -> Value? { values[key] }

    func contains(_ key: Key) -> Bool { values[key] != nil }

    /// The keys whose value holds `predicate`, oldest first.
    func keys(where predicate: (Value) -> Bool) -> [Key] {
        order.filter { key in values[key].map(predicate) ?? false }
    }

    mutating func set(_ key: Key, _ value: Value) {
        if values.updateValue(value, forKey: key) == nil {
            order.append(key)
            if order.count > limit { values[order.removeFirst()] = nil }
        }
    }

    mutating func removeAll() {
        values = [:]
        order = []
    }
}

// MARK: - The store

final class ConversationJournalStore: @unchecked Sendable {
    typealias Log = @Sendable (String, JournalFields) -> Void

    /// Lines kept in RAM while writes fail (critique C22: transient I/O errors only).
    static let maxPending = 500
    /// fsync at most this long after the first unsynced append (checked on append).
    static let syncInterval: Double = 10
    /// How long a forgotten note's original lines stay in RAM for its Undo.
    static let undoStashSeconds: Double = 600

    let directory: URL
    private let fs: JournalFileSystem
    private let queue = DispatchQueue(label: "app.aster.pocket.journal", qos: .utility)
    private let log: Log
    private let now: @Sendable () -> Date

    // Guarded by `lock` (any thread): the probe position and whether the observer enqueues at all. `observing` is set
    // only on the caller's thread (begin -> true; end, Clear all, off -> false), never from the queue, so a late queue
    // block can never switch off a conversation that began after it.
    private let lock = NSLock()
    private var probeRun = "none"
    private var probeSeq: UInt64 = 0
    private var enabledFlag = false
    private var observing = false

    // Queue-confined.
    private var enabled = false
    private var open: [UUID: OpenConversation] = [:]
    private var current: UUID?
    private var offRecordIds: Set<UUID> = []
    private var deletedIds: Set<UUID> = []
    private var sealed: [String] = []
    private var spoke = JournalBoundedMap<String, String>(limit: 64)
    private var spokeEnd = JournalBoundedMap<String, String>(limit: 64)
    private var audioAt = JournalBoundedMap<String, String>(limit: 64)
    /// Response -> the input item it answers (nil: a phone-created or typed response). Critique C2.
    private var responseItem = JournalBoundedMap<String, String?>(limit: 64)
    /// Quality 25 Oct r3 follow-up: response -> the calls whose results it delivers (`delivers`).
    private var responseDelivers = JournalBoundedMap<String, [String]>(limit: 64)
    private var lastStoppedItem: String?
    /// Critique C11: call id -> the conversation that made the call.
    private var callConversation = JournalBoundedMap<String, UUID>(limit: 256)
    /// Response -> the conversation it ended in (off the record too, where nothing is written). A slow call of it (a
    /// look, a card, a picture) can finish after "forget this conversation" or after the next conversation began: its
    /// `tool` record and its later result stay with that conversation.
    private var responseConversation = JournalBoundedMap<String, UUID>(limit: 64)
    /// Lines a failed write kept, in order. A header is never the one dropped on overflow (its file needs it).
    private var pending: [(id: UUID, url: URL, line: Data, header: Bool)] = []
    private var pendingDropped = 0
    private var failing = false
    private var stash: [String: [StashEntry]] = [:]
    /// s1023 review: notes forgotten in this run (fingerprint -> text, when), kept for the Undo window: every record
    /// written meanwhile is checked against them.
    private var recentForgets: [String: (text: String, at: Date)] = [:]
    private var backfillRun: BackfillRun?
    private var stateCache: JournalState?
    private var orphans = 0
    private var deferredLogged = false
    private var onCount: (@Sendable (Int) -> Void)?
    private var sealedComputationsCount = 0

    init(directory: URL, fs: JournalFileSystem = LocalJournalFileSystem(), log: @escaping Log = { _, _ in },
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.fs = fs
        self.log = log
        self.now = now
    }

    private final class OpenConversation {
        let id: UUID
        let url: URL
        var handle: FileHandle?
        var nextSeq = 0
        var records = 0
        var bytes = 0
        var dropped = 0
        var offRecord = false
        var firstUnsyncedAt: Date?
        var privacy = JournalPrivacyTracker()
        var asterResponses: [String] = []
        /// Recent memory-tool records (seq, time): privatised when a private line arrives after them (C6).
        var memoryCalls: [(seq: Int, at: Date)] = []
        /// S1023 fix privacy#3: recent Aster records written in clear (seq, time, the line's length): privatised when a
        /// private wearer line arrives after them.
        var asterRecords: [(seq: Int, at: Date, len: Int)] = []
        /// s1023 review: the forget turn rule's state at the end of the file (a forgotten turn may still be open).
        var forgetTurns = JournalForgetTurns()
        /// s1025 r3: the wearer record that opened the latest turn (never a late line, side talk, the bare name or a
        /// command): "Keep that private." makes the records from it on private in place (`privatiseTurn`).
        /// s1025 r3 fix-up (skeptic, must-fix): the latest turn of its own (`MemorySaveIntent.opensOwnTurn`: a camera look
        /// is one, 9de728d skipped it), else the conversation's first wearer line; `items`: the input items of it and of
        /// the commands and follow-ups after it (bounded), whose later responses are private too. s1025 r3 fix-up
        /// (should-fix): the latest few such turns, newest last (`maxTurnStarts`), for a counted request ("the last two").
        var turnStarts: [(seq: Int, items: [String])] = []
        /// s1025 r3: calls made in a turn made private (bounded, oldest out): their results are private as they land.
        var privateCalls: [String] = []
        /// s1025 r3 privacy unit: what the results made private say (RAM only, never written; bounded, oldest out): the
        /// card and source link of their delivery, which History records after them with no call id, are private too.
        var privateResults: [JournalPrivateResult] = []

        init(id: UUID, url: URL) {
            self.id = id
            self.url = url
        }
    }

    private struct StashEntry {
        let file: String
        let seq: Int
        let original: Data
        let at: Date
    }

    private struct BackfillRun {
        let archive: Bool
        let conversations: [JournalBackfill.Planned]
        var counts: JournalBackfill.Counts
        let context: JournalHeaderContext
        let backfillRun: String?
        let started: Date
        /// Notes forgotten while the pass runs (fingerprint -> text): applied to every later block (critique C10).
        var forgets: [String: String] = [:]
    }

    // MARK: Probe position (any thread)

    /// The run and seq the observer starts from (critique C16: it is registered after the first boot records).
    func setProbePosition(run: String, seq: UInt64) {
        lock.lock()
        probeRun = run
        probeSeq = max(probeSeq, seq)
        lock.unlock()
    }

    var probePosition: (run: String, seq: UInt64) {
        lock.lock(); defer { lock.unlock() }
        return (probeRun, probeSeq)
    }

    private func stamp() -> (at: Date, pseq: UInt64?) {
        lock.lock()
        let seq = probeSeq
        lock.unlock()
        return (now(), seq == 0 ? nil : seq)
    }

    // MARK: Settings

    func setEnabled(_ on: Bool) {
        lock.lock()
        enabledFlag = on
        if !on { observing = false }
        lock.unlock()
        queue.async { self.applyEnabled(on) }
    }

    func setCountObserver(_ observer: @escaping @Sendable (Int) -> Void) {
        queue.async {
            self.onCount = observer
            self.publishCount()
        }
    }

    /// Critique C9: the vault's sealed values, computed here from a snapshot (sealed values of every note, of every
    /// memo, and those spoken in a recalled memo; unfiltered: the "visible elsewhere" rule belongs to the send audit).
    func updateSealedSources(_ sources: JournalSealedSources) {
        queue.async {
            self.sealed = Self.sealedValues(sources)
            self.sealedComputationsCount += 1
        }
    }

    static func sealedValues(_ s: JournalSealedSources) -> [String] {
        let notes = s.records.flatMap { MemoryMasking.sealedValues($0.text, spans: $0.sealedSpans) }
        let memos = s.memos.flatMap(MemoRecall.sealedValues)
        return Set(notes + memos + s.transcript).filter { $0.count >= 3 }.sorted()
    }

    // MARK: Conversation lifecycle

    /// A History conversation began. `offRecord`: it continues one that was off the record (critique C12). `after`:
    /// why a live conversation continues in a new file ("forget_conversation").
    func begin(_ id: UUID, at: Date, context: JournalHeaderContext, offRecord: Bool, after: String? = nil) {
        lock.lock()
        let run = probeRun
        let seq = probeSeq
        if enabledFlag { observing = true }
        lock.unlock()
        queue.async {
            guard self.enabled else { return }
            if let cur = self.current, cur != id, let c = self.open[cur] { self.close(c, endAt: at) }
            do { try self.fs.prepareDirectory(self.directory) } catch { self.noteFailure(code: "directory") }
            let url = self.directory.appendingPathComponent(JournalFileName.make(started: at, id: id))
            let c = OpenConversation(id: id, url: url)
            self.open[id] = c
            self.current = id
            self.deletedIds.remove(id)
            // Before the probe's first record the run is unknown ("none"): null here, and the first record's run
            // follows as a `run` record (a reader never looks up a boot called "none").
            let header = JournalRecord.header(conversation: id, started: at, source: "live", run: run == "none" ? nil : run,
                                              build: context.build, device: context.device, settings: context.settings,
                                              after: after)
            self.write(header, to: c, at: at, pseq: seq == 0 ? nil : seq, sync: !offRecord)
            if offRecord {
                c.offRecord = true
                self.offRecordIds.insert(id)
                // History keeps this id (critique C12, its half): an unfinished backfill must skip it after a relaunch.
                self.rememberInState { $0.offRecord.append(id) }
                self.write(JournalRecord.offRecord(source: "continued"), to: c, at: at, pseq: nil, sync: true)
            }
            self.log("journal_begin", ["conv": .string(JournalFileName.id8(id)), "file": .string(url.lastPathComponent),
                                       "off_record": .bool(offRecord)])
            self.publishCount()
        }
    }

    /// The conversation ended (History `end`): its `end` record, an fsync, the handle closed.
    func end(_ id: UUID, at: Date) {
        lock.lock()
        observing = false
        lock.unlock()
        queue.async {
            guard let c = self.open[id] else { return }
            self.close(c, endAt: at)
        }
    }

    /// Off the record (History, or "off the record" by voice off the vault path): what the file holds goes, the header
    /// and one marker stay, and nothing more is written for it but its `end` (the existing retroactive promise).
    func offRecord(_ id: UUID, source: String) {
        let (at, pseq) = stamp()
        queue.async {
            self.offRecordIds.insert(id)
            self.rememberInState { $0.offRecord.append(id) }
            self.pending.removeAll { $0.id == id }
            guard let c = self.open[id] else {
                // Not open (the journal was switched off during it): its file keeps only the header and the marker too.
                for url in self.urls(for: id) {
                    let marker = JournalRecord.line(JournalRecord.offRecord(source: source), at: at, seq: 1, pseq: pseq)
                    if !self.rewrite(url, { Array($0.prefix(1)) + [marker] }) { try? self.fs.remove(url) }
                }
                return
            }
            guard !c.offRecord else { return }
            c.offRecord = true
            var removed = 0
            let marker = JournalRecord.line(JournalRecord.offRecord(source: source), at: at, seq: c.nextSeq, pseq: pseq)
            let ok = self.rewrite(c.url) { lines in
                removed = max(0, lines.count - 1)
                return Array(lines.prefix(1)) + [marker]
            }
            if ok {
                c.nextSeq += 1
                c.records = 2
                self.syncNow(c)
            } else {
                // The file could not be rewritten: it goes (nothing it held may outlive "off the record"), and nothing
                // more is written for this conversation, not even its end.
                try? self.fs.remove(c.url)
                self.open[id] = nil
                if self.current == id { self.current = nil }
            }
            self.log("journal_off_record", ["conv": .string(JournalFileName.id8(id)), "removed": .int(removed),
                                            "source": .string(source), "rewritten": .bool(ok)])
        }
    }

    /// History delete (one or more ids) or Clear all (nil): the files go, open handles first, buffered lines too. A
    /// conversation deleted while live stops here (its next History id gets a new file).
    func delete(_ ids: Set<UUID>?) {
        lock.lock()
        if ids == nil { observing = false }
        lock.unlock()
        queue.async {
            if let ids {
                var count = 0
                for id in ids {
                    if let c = self.open.removeValue(forKey: id) {
                        if let h = c.handle { self.fs.close(h) }
                        c.handle = nil
                    }
                    if self.current == id { self.current = nil }
                    self.deletedIds.insert(id)
                    self.pending.removeAll { $0.id == id }
                    for url in self.urls(for: id) {
                        try? self.fs.remove(url)
                        count += 1
                    }
                }
                self.rememberInState { $0.deleted.append(contentsOf: ids) }
                self.log("journal_deleted", ["count": .int(count), "all": false])
            } else {
                self.removeEverything()
            }
            self.publishCount()
        }
    }

    /// Developer › "Delete the conversation journal": every file, and the backfill finished for good.
    func deleteEverything() {
        lock.lock()
        observing = false
        lock.unlock()
        queue.async {
            self.removeEverything()
            self.publishCount()
        }
    }

    // MARK: Records

    func wearer(_ line: JournalWearerLine) {
        let (at, pseq) = stamp()
        queue.async {
            guard let c = self.currentConversation() else { return }
            let isPrivate = c.privacy.wearerLine(line.text, at: at, item: line.item, late: line.late, sideTalk: line.sideTalk)
            let kind: JournalLineKind = line.memo ? .memo : isPrivate ? .privateLine : .clear
            let fields = JournalRecord.you(text: line.text, item: line.item, addressed: line.addressed, late: line.late,
                                           sideTalk: line.sideTalk, kind: kind, spoke: line.item.flatMap { self.spoke[$0] },
                                           spokeEnd: line.item.flatMap { self.spokeEnd[$0] }, sealed: self.sealed)
            let seq = self.write(fields, to: c, at: at, pseq: pseq)
            if isPrivate { self.privatiseMemoryCalls(c, around: at) }
            // Quality 25 Oct r3 landing fix-up: and the calls already written of the responses that answer its item.
            if isPrivate, let item = line.item { self.privatiseAnswers(c, item: item, before: seq) }
            // s1025 r3 (re-check 3, should-fix): "Keep that private." makes the turn before it private in place (the
            // archive's rule), and the responses answering that turn's item are private from now on. s1025 r3 fix-up
            // (should-fix): the turns a counted request names ("the last two searches"), or the whole file so far for "Keep
            // this conversation private." (its later lines are private too, `JournalPrivacyTracker`).
            if !line.late, MemorySaveIntent.asksPrivateForPrevious(line.text), !c.turnStarts.isEmpty {
                let turns = max(1, MemorySaveIntent.privateScope(line.text)?.turns ?? 1)
                let index = turns >= c.turnStarts.count ? 0 : c.turnStarts.count - turns
                let whole = turns == MemorySaveIntent.wholeConversation
                self.privatiseTurn(c, from: whole ? 0 : c.turnStarts[index].seq, before: seq,
                                   why: whole ? "conversation" : "previous_turn")
                for start in c.turnStarts[index...] { start.items.forEach { c.privacy.notePrivateItem($0) } }
            }
            // s1025 r3 fix-up: a turn of its own starts here; a command or a follow-up goes with the turn before it.
            if !line.late, !line.sideTalk {
                let items = line.item.map { [$0] } ?? []
                if c.turnStarts.isEmpty || MemorySaveIntent.opensOwnTurn(line.text) {
                    c.turnStarts.append((seq, items))
                    if c.turnStarts.count > Self.maxTurnStarts { c.turnStarts.removeFirst() }
                } else if let last = c.turnStarts.last, last.items.count < Self.maxTurnItems {
                    c.turnStarts[c.turnStarts.count - 1] = (last.seq, last.items + items)
                }
            }
        }
    }

    /// s1025 r3 fix-up: the input items a turn made private keeps (its own and its commands' and follow-ups').
    private static let maxTurnItems = 8
    /// s1025 r3 fix-up: the turns kept for a counted request (a count says at most five).
    private static let maxTurnStarts = 6

    func aster(_ text: String, response: String?, textOnly: Bool) {
        let (at, pseq) = stamp()
        queue.async {
            guard let c = self.currentConversation() else { return }
            if let response {
                c.asterResponses.append(response)
                if c.asterResponses.count > 32 { c.asterResponses.removeFirst() }
            }
            // S1023 fix privacy#3: a reply in a private turn (or to a private item) is `[private]` too. Quality 25 Oct r3
            // follow-up: and a reply that delivers a private call's result, past the private line's window too.
            let answering: String? = response.flatMap { self.responseItem[$0] } ?? nil
            let isPrivate = c.privacy.asterLine(at: at, answering: answering) || self.deliversPrivateCall(c, response: response)
            let fields = JournalRecord.aster(text: text, response: response, textOnly: textOnly,
                                             audioAt: response.flatMap { self.audioAt[$0] }, isPrivate: isPrivate,
                                             sealed: self.sealed)
            let seq = self.write(fields, to: c, at: at, pseq: pseq)
            if !isPrivate { self.noteAsterRecord(c, seq: seq, at: at, len: text.count) }
        }
    }

    /// `response.done`: the response record, the reply so far when no transcript came (`partial`), and a `call` record
    /// for every call that will never reach `handleCompleted` (critique C8: exactly the `tool_dropped` set).
    func response(_ r: JournalResponse) {
        let (at, pseq) = stamp()
        queue.async {
            self.claim(r.id)
            guard let c = self.currentConversation() else { return }
            // Critique C2: the item comes from the probe's own order (the last speech_stopped before response.created);
            // the controller's current item is only the fallback for a spoken turn.
            let item: String?
            if let id = r.id, let known = self.responseItem[id] {
                item = known
            } else {
                item = r.origin == "voice" ? r.item : nil
            }
            let fields = JournalRecord.response(id: r.id, status: r.status, reason: r.reason, origin: r.origin, item: item,
                                                answered: r.answered, sideTalk: r.sideTalk, hadAudio: r.hadAudio,
                                                calls: r.calls.map(\.name))
            self.write(fields, to: c, at: at, pseq: pseq)
            let reply = r.replyText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let id = r.id, !reply.isEmpty, !c.asterResponses.contains(id) {
                c.asterResponses.append(id)
                let isPrivate = c.privacy.asterLine(at: at, answering: item) || self.deliversPrivateCall(c, response: id)
                let fields = JournalRecord.aster(text: reply, response: id, textOnly: !r.hadAudio, audioAt: self.audioAt[id],
                                                 partial: true, isPrivate: isPrivate, sealed: self.sealed)
                let seq = self.write(fields, to: c, at: at, pseq: pseq)
                if !isPrivate { self.noteAsterRecord(c, seq: seq, at: at, len: reply.count) }
            }
            for call in r.calls where r.status != "completed" || !call.isComplete {
                let reason = r.status != "completed" ? "response_" + (r.status ?? "unknown") : "item_" + (call.itemStatus ?? "unknown")
                let priv = c.privacy.toolIsPrivate(name: call.name, arguments: call.arguments, at: at)
                var fields = JournalRecord.droppedCall(name: call.name, call: call.callId, response: call.responseId,
                                                       arguments: call.arguments, reason: reason, isPrivate: priv,
                                                       sealed: self.sealed)
                if self.answersPrivateTurn(c, response: call.responseId) {
                    if let p = JournalPrivateTurn.privatise(fields) { fields = p }
                    self.notePrivateCall(c, call.callId)
                }
                let seq = self.write(fields, to: c, at: at, pseq: pseq)
                self.callConversation.set(call.callId, c.id)
                self.noteMemoryCall(c, name: call.name, seq: seq, at: at)
            }
        }
    }

    /// A response of a conversation that is off the record: nothing is written, but its calls stay with it.
    func claimResponse(_ id: String?) {
        queue.async { self.claim(id) }
    }

    /// A completed call and its output (`ToolRouter.handleCompleted`). It belongs to its response's conversation (a
    /// slow call can finish after that one was forgotten, went off the record or ended), else to the current one.
    func tool(_ call: JournalCall, output: JSONValue, ms: Double, muted: Bool) {
        let (at, pseq) = stamp()
        queue.async {
            let owner = call.responseId.flatMap { self.responseConversation[$0] } ?? self.current
            if let owner { self.callConversation.set(call.callId, owner) }
            guard let c = self.writable(owner) else { return }
            let priv = c.privacy.toolIsPrivate(name: call.name, arguments: call.arguments, at: at)
            var fields = JournalRecord.tool(name: call.name, call: call.callId, response: call.responseId,
                                            arguments: call.arguments, output: output, ms: ms, muted: muted, isPrivate: priv,
                                            sealed: self.sealed)
            // s1025 r3: a call of a turn made private ("Keep that private.") is private too, and so is its result.
            if self.answersPrivateTurn(c, response: call.responseId) {
                if let p = JournalPrivateTurn.privatise(fields) { fields = p }
                self.notePrivateCall(c, call.callId)
            }
            let seq = self.write(fields, to: c, at: at, pseq: pseq)
            self.noteMemoryCall(c, name: call.name, seq: seq, at: at)
        }
    }

    /// A search answer (`ToolRouter.storeResult`). Critique C11: it goes to the conversation that made the call, or
    /// nowhere when that one was deleted, went off the record or ended. s1025 r3: the result of a call made in a turn
    /// made private is private as it lands (results often come after the next wearer line).
    func result(callId: String, query: String, result: QuickSearchResult) {
        let (at, pseq) = stamp()
        queue.async {
            guard let c = self.conversation(forCall: callId) else { return }
            var fields = JournalRecord.result(call: callId, query: query, result: result, sealed: self.sealed)
            // Quality 25 Oct r3 follow-up: a promoted look ("promoted_" + its id) is its quick check's call.
            if c.privateCalls.contains(TaskItem.callId(of: callId)), let p = JournalPrivateTurn.privatise(fields) {
                fields = p
                self.notePrivateResult(c, JournalPrivateResult(query: query, result: result))
            }
            self.write(fields, to: c, at: at, pseq: pseq)
        }
    }

    /// Quality 25 Oct r3 final fix-up (the final skeptic's should-fix 1): `callId` is a private call of the current
    /// conversation (`ConversationJournal.notePrivateCall`): its result goes to this conversation or nowhere, private as
    /// it lands, and so do the card, the source links and the reply of its delivery (`privateCalls`).
    func notePrivateCall(_ callId: String) {
        queue.async {
            guard self.enabled, let id = self.current, let c = self.open[id], !c.offRecord else { return }
            let call = TaskItem.callId(of: callId)
            self.callConversation.set(call, c.id)
            self.notePrivateCall(c, call)
        }
    }

    /// s1025 r3 privacy unit: a card of a private result's delivery (History records it after the result, with no call
    /// id) is private as it lands (`JournalPrivateResult.delivers`). Quality 25 Oct r3 final fix-up: and a card History
    /// says is private (`isPrivate`: a private turn's machine job's card, which that rule misses).
    func card(kind: String, summary: String, sent: Bool, at: Date, isPrivate: Bool = false) {
        let pseq = stamp().pseq
        queue.async {
            guard let c = self.currentConversation() else { return }
            var fields = JournalRecord.card(kind: kind, summary: summary, sent: sent, sealed: self.sealed)
            if isPrivate || c.privateResults.contains(where: { $0.delivers(card: summary) }),
               let p = JournalPrivateTurn.privatise(fields) {
                fields = p
            }
            self.write(fields, to: c, at: at, pseq: pseq)
        }
    }

    /// Quality 25 Oct r3 follow-up: the calls whose results a response the router asked for delivers
    /// (`ToolRouter.noteResponseCreated`). It answers no item (the phone created it), so this is how a delivery of a
    /// private call is private too (`answersPrivateTurn`): its calls, and its reply past the private line's window.
    func delivers(response: String, calls: [String]) {
        guard !calls.isEmpty else { return }
        queue.async { self.responseDelivers.set(response, calls) }
    }

    /// s1025 r3 privacy unit: so is a source link of it.
    func sources(_ links: [JournalLink]) {
        guard !links.isEmpty else { return }
        let (at, pseq) = stamp()
        queue.async {
            guard let c = self.currentConversation() else { return }
            var fields = JournalRecord.sources(links.map { ($0.title, $0.url) }, sealed: self.sealed)
            if c.privateResults.contains(where: { $0.delivers(links: links) }), let p = JournalPrivateTurn.privatise(fields) {
                fields = p
            }
            self.write(fields, to: c, at: at, pseq: pseq)
        }
    }

    // MARK: Probe observer (any thread; O(1), never waits)

    func observe(ev: String, run: String, seq: UInt64, wall: String, data: JournalFields) {
        // Critique C16: the journal's own events never re-enter (and never take the lock).
        if ev.hasPrefix("journal_") { return }
        lock.lock()
        let runChanged = run != probeRun
        if runChanged { probeRun = run }
        if seq > probeSeq { probeSeq = seq }
        let active = observing && enabledFlag
        lock.unlock()
        guard active else { return }
        let timing = JournalMirror.timing(ev: ev, data: data)
        let mirrored = timing == nil ? JournalMirror.fields(ev: ev, data: data) : nil
        guard runChanged || timing != nil || mirrored != nil else { return }
        let callId = JournalMirror.callBound.contains(ev) ? data["call_id"]?.stringValue : nil
        let boundary = mirrored != nil && JournalMirror.isBoundary(ev: ev, data: data)
        queue.async {
            if runChanged, let c = self.currentConversation() {
                self.write(JournalRecord.run(run), to: c, at: JournalTime.parse(wall), pseq: seq)
            }
            if let timing { self.apply(timing, wall: wall) }
            guard var fields = mirrored else { return }
            if ev == "conv_rt_error", let message = fields["message"]?.stringValue {
                fields["message"] = .string(JournalText.bounded(JournalMasking.mask(message, sealedValues: self.sealed),
                                                                JournalSchema.maxEventString).text)
            }
            let target: OpenConversation?
            if let callId { target = self.conversation(forCall: callId) } else { target = self.currentConversation() }
            guard let c = target else { return }
            self.write(JournalRecord.event(ev, data: fields), to: c, at: JournalTime.parse(wall) ?? self.now(), pseq: seq,
                       sync: boundary)
        }
    }

    private func apply(_ timing: JournalMirror.Timing, wall: String) {
        switch timing {
        case .speechStarted(let item): spoke.set(item, wall)
        case .speechStopped(let item):
            spokeEnd.set(item, wall)
            lastStoppedItem = item
        case .audioStarted(let response): audioAt.set(response, wall)
        case .responseCreated(let response): responseItem.set(response, lastStoppedItem)
        case .origin(let response, let spoken): if !spoken { responseItem.set(response, nil) }
        }
    }

    // MARK: Forgetting a note (J2)

    /// The wearer forgot a note: every field that grounds it becomes `[forgotten]`, in every file (the archive's rule),
    /// and so does the rest of each turn whose wearer line grounds it (s1023 review: `JournalForgetTurns`); the originals
    /// stay in RAM for the Undo window. For that window the note also applies to every record written after this.
    func forgetNote(_ text: String) {
        queue.async {
            let fingerprint = MemoryExtraction.fingerprint(text)
            self.backfillRun?.forgets[fingerprint] = text
            self.pruneStash()
            guard let probe = MemoryGrounding.contentWords(text).max(by: { $0.count < $1.count })?.lowercased() else { return }
            var files = 0
            var records = 0
            let at = self.now()
            self.recentForgets[fingerprint] = (text, at)
            let notes = [JournalForgetTurns.Note(fingerprint: fingerprint, text: text)]
            // Each file's pass, in record order; the open conversations carry its end state on.
            var passes: [URL: JournalForgetTurns] = [:]
            for url in self.journalFiles() {
                guard let data = self.fs.read(url), String(decoding: data, as: UTF8.self).lowercased().contains(probe) else { continue }
                var entries: [StashEntry] = []
                var pass = JournalForgetTurns()
                let ok = self.rewrite(url) { lines in
                    var changed = false
                    let out = lines.map { line -> Data in
                        guard let record = JSONValue.decode(line)?.objectValue,
                              let applied = pass.apply(record, notes: notes) else { return line }
                        changed = true
                        entries.append(StashEntry(file: url.lastPathComponent, seq: record["seq"]?.intValue ?? -1,
                                                  original: line, at: at))
                        return JSONValue.object(applied.fields).encodedData()
                    }
                    return changed ? out : nil
                }
                passes[url] = pass
                if ok, !entries.isEmpty {
                    files += 1
                    records += entries.count
                    self.stash[fingerprint, default: []].append(contentsOf: entries)
                }
            }
            // Lines still waiting in RAM are redacted too, after their file's lines (never stashed: an Undo cannot
            // reach them).
            self.pending = self.pending.map { entry in
                var pass = passes[entry.url] ?? JournalForgetTurns()
                defer { passes[entry.url] = pass }
                guard let record = JSONValue.decode(entry.line)?.objectValue,
                      let applied = pass.apply(record, notes: notes) else { return entry }
                var line = JSONValue.object(applied.fields).encodedData()
                line.append(0x0A)
                return (id: entry.id, url: entry.url, line: line, header: entry.header)
            }
            for c in self.open.values { if let pass = passes[c.url] { c.forgetTurns.adopt(pass) } }
            self.log("journal_redacted", ["files": .int(files), "records": .int(records)])
        }
    }

    /// Undo of that forget: the stashed originals come back (a line whose seq no longer holds a redaction is skipped).
    /// After an app relaunch the stash is gone and the redaction stays.
    func undoForgetNote(_ text: String) {
        queue.async {
            let fingerprint = MemoryExtraction.fingerprint(text)
            self.backfillRun?.forgets[fingerprint] = nil
            self.recentForgets[fingerprint] = nil
            for c in self.open.values { c.forgetTurns.undo(fingerprint) }
            guard let entries = self.stash.removeValue(forKey: fingerprint), !entries.isEmpty else { return }
            var files = 0
            var records = 0
            for (file, group) in Dictionary(grouping: entries, by: \.file) {
                let bySeq = Dictionary(group.map { ($0.seq, $0.original) }, uniquingKeysWith: { first, _ in first })
                var restored = 0
                let ok = self.rewrite(self.directory.appendingPathComponent(file)) { lines in
                    let out = lines.map { line -> Data in
                        guard let record = JSONValue.decode(line)?.objectValue, record["forgotten"] == .bool(true),
                              let seq = record["seq"]?.intValue, let original = bySeq[seq] else { return line }
                        restored += 1
                        return original
                    }
                    return restored > 0 ? out : nil
                }
                if ok, restored > 0 {
                    files += 1
                    records += restored
                }
            }
            self.log("journal_restored", ["files": .int(files), "records": .int(records)])
        }
    }

    private func pruneStash() {
        let cutoff = now().addingTimeInterval(-Self.undoStashSeconds)
        for (key, entries) in stash {
            let kept = entries.filter { $0.at >= cutoff }
            stash[key] = kept.isEmpty ? nil : kept
        }
    }

    /// The notes forgotten in this run whose Undo window is still open, in a stable order.
    private func activeForgets() -> [JournalForgetTurns.Note] {
        guard !recentForgets.isEmpty else { return [] }
        let cutoff = now().addingTimeInterval(-Self.undoStashSeconds)
        recentForgets = recentForgets.filter { $0.value.at >= cutoff }
        return recentForgets.keys.sorted().compactMap { key in
            recentForgets[key].map { JournalForgetTurns.Note(fingerprint: key, text: $0.text) }
        }
    }

    // MARK: Flush, state, tests

    /// App background / terminate: everything written is fsynced; lines waiting after a failure are retried.
    func flush() {
        queue.async {
            self.retryPendingWrites()
            for c in self.open.values { self.syncNow(c) }
        }
    }

    func retryPending() { queue.async { self.retryPendingWrites() } }

    /// `journal_state` once at launch (files, bytes; counts only).
    func logState(retention: String) {
        queue.async {
            let files = self.journalFiles()
            self.log("journal_state", ["enabled": .bool(self.enabled), "files": .int(files.count),
                                       "bytes": .int(files.reduce(0) { $0 + self.fs.size($1) }),
                                       "retention": .string(retention)])
            self.publishCount()
        }
    }

    /// Waits for every queued block (tests only).
    func drain() { queue.sync {} }

    /// Tests: how many times the sealed values were computed (once per snapshot, never per record).
    var sealedComputations: Int { queue.sync { sealedComputationsCount } }

    /// Tests / the glue: the files on disk now.
    func fileURLs() -> [URL] { queue.sync { journalFiles() } }

    func loadedState() -> JournalState { queue.sync { state() } }

    // MARK: Private (queue)

    private func applyEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        if !on {
            for c in open.values {
                syncNow(c)
                if let h = c.handle { fs.close(h) }
                c.handle = nil
            }
            open = [:]
            current = nil
        }
    }

    private func currentConversation() -> OpenConversation? {
        guard enabled else { return nil }
        guard let id = current, let c = open[id] else {
            orphans += 1
            return nil
        }
        guard !c.offRecord else {
            c.dropped += 1
            return nil
        }
        return c
    }

    /// Quality 25 Oct r3 follow-up: a promoted look's result and events ("promoted_" + the quick check's id) go with the
    /// quick check's call (`TaskItem.callId(of:)`); they went to the conversation open now.
    private func conversation(forCall callId: String) -> OpenConversation? {
        writable(callConversation[TaskItem.callId(of: callId)])
    }

    /// `owner`'s open conversation while records may still go into it (nil: the current one); counts what it drops.
    private func writable(_ owner: UUID?) -> OpenConversation? {
        guard let owner, owner != current else { return currentConversation() }
        guard enabled, let c = open[owner], !offRecordIds.contains(owner), !deletedIds.contains(owner) else {
            orphans += 1
            return nil
        }
        guard !c.offRecord else {
            c.dropped += 1
            return nil
        }
        return c
    }

    /// The response ended in the current conversation (off the record included).
    private func claim(_ response: String?) {
        guard let response, let id = current else { return }
        responseConversation.set(response, id)
    }

    private func close(_ c: OpenConversation, endAt: Date) {
        // `records`: what the file holds before its end (the header included).
        let records = c.records
        write(JournalRecord.end(records: records, dropped: c.dropped), to: c, at: endAt, pseq: nil, sync: true)
        if let h = c.handle { fs.close(h) }
        c.handle = nil
        open[c.id] = nil
        if current == c.id { current = nil }
        log("journal_end", ["conv": .string(JournalFileName.id8(c.id)), "records": .int(records), "bytes": .int(c.bytes),
                            "dropped": .int(c.dropped), "orphans": .int(orphans)])
        orphans = 0
    }

    @discardableResult
    private func write(_ fields: JournalFields, to c: OpenConversation, at: Date?, pseq: UInt64?, sync: Bool = false) -> Int {
        let seq = c.nextSeq
        c.nextSeq += 1
        c.records += 1
        var fields = fields
        // s1023 review: a record written in the Undo window after a forget (or in a forgotten turn) is forgotten too;
        // its original waits in the stash for the Undo.
        let notes = activeForgets()
        if !notes.isEmpty || c.forgetTurns.isActive, let applied = c.forgetTurns.apply(fields, notes: notes) {
            let original = JournalRecord.line(fields, at: at, seq: seq, pseq: pseq).dropLast()
            stash[applied.note, default: []].append(StashEntry(file: c.url.lastPathComponent, seq: seq,
                                                               original: Data(original), at: now()))
            fields = applied.fields
        }
        let line = JournalRecord.line(fields, at: at, seq: seq, pseq: pseq)
        if !pending.isEmpty { retryPendingWrites() }
        if pending.isEmpty, append(line, to: c) {
            c.bytes += line.count
            if sync || c.firstUnsyncedAt.map({ (at ?? now()).timeIntervalSince($0) >= Self.syncInterval }) == true {
                syncNow(c)
            } else if c.firstUnsyncedAt == nil {
                c.firstUnsyncedAt = at ?? now()
            }
        } else {
            pending.append((c.id, c.url, line, fields["t"] == "header"))
            if pending.count > Self.maxPending, let oldest = pending.firstIndex(where: { !$0.header }) {
                pending.remove(at: oldest)
                pendingDropped += 1
            }
        }
        return seq
    }

    private func append(_ line: Data, to c: OpenConversation) -> Bool {
        do {
            if c.handle == nil { c.handle = try fs.openForAppend(c.url) }
            guard let handle = c.handle else { return false }
            try fs.write(line, to: handle)
            if failing, pending.isEmpty { failing = false }
            return true
        } catch {
            if let h = c.handle { fs.close(h) }
            c.handle = nil
            noteFailure(code: "write")
            return false
        }
    }

    private func syncNow(_ c: OpenConversation) {
        c.firstUnsyncedAt = nil
        guard let h = c.handle else { return }
        try? fs.synchronize(h)
    }

    private func noteFailure(code: String) {
        guard !failing else { return }
        failing = true
        log("journal_write_failed", ["code": .string(code), "pending": .int(pending.count + 1)])
    }

    private func retryPendingWrites() {
        guard !pending.isEmpty else { return }
        var flushed = 0
        var lastConversation: OpenConversation?
        while let first = pending.first {
            if let c = open[first.id] {
                guard append(first.line, to: c) else { return }
                c.bytes += first.line.count
                lastConversation = c
            } else {
                // Its conversation already ended: append through a short-lived handle.
                guard let h = try? fs.openForAppend(first.url) else { return }
                let ok = (try? fs.write(first.line, to: h)) != nil
                try? fs.synchronize(h)
                fs.close(h)
                guard ok else { return }
            }
            pending.removeFirst()
            flushed += 1
        }
        let dropped = pendingDropped
        if dropped > 0, let c = lastConversation ?? currentConversation() {
            pendingDropped = 0
            write(JournalRecord.gap(dropped: dropped, why: "write_failed"), to: c, at: now(), pseq: nil, sync: true)
        }
        if failing {
            failing = false
            log("journal_write_recovered", ["flushed": .int(flushed), "dropped": .int(dropped)])
        }
    }

    /// Rewrites one file through `transform` (nil = unchanged). An open handle on it is closed first; the next append
    /// reopens it at the end (critique C4: the replaced file is a new inode).
    private func rewrite(_ url: URL, _ transform: ([Data]) -> [Data]?) -> Bool {
        let owner = open.values.first { $0.url == url }
        if let c = owner, let h = c.handle {
            try? fs.synchronize(h)
            fs.close(h)
            c.handle = nil
            c.firstUnsyncedAt = nil
        }
        guard let data = fs.read(url) else { return false }
        let lines = data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
        guard let out = transform(lines) else { return true }
        var joined = Data()
        for line in out {
            joined.append(line)
            joined.append(0x0A)
        }
        do {
            try fs.replace(url, with: joined)
        } catch {
            noteFailure(code: "rewrite")
            return false
        }
        owner?.bytes = joined.count
        return true
    }

    /// Critique C6: memory calls written before a private line arrived (the transcript often lands after the call)
    /// get their arguments privatised in place. S1023 fix privacy#3: so do Aster's lines written in clear in that window
    /// (its transcript often lands before the wearer's): `[private]` with the line's length.
    private func privatiseMemoryCalls(_ c: OpenConversation, around at: Date) {
        let inWindow = { (t: Date) in abs(t.timeIntervalSince(at)) <= JournalPrivacyTracker.window }
        let calls = Set(c.memoryCalls.filter { inWindow($0.at) }.map(\.seq))
        let asters = Dictionary(c.asterRecords.filter { inWindow($0.at) }.map { ($0.seq, $0.len) },
                                uniquingKeysWith: { first, _ in first })
        let seqs = calls.union(asters.keys)
        guard !seqs.isEmpty else { return }
        c.memoryCalls.removeAll { seqs.contains($0.seq) }
        c.asterRecords.removeAll { seqs.contains($0.seq) }
        var changed = 0
        _ = rewrite(c.url) { lines in
            let out = lines.map { line -> Data in
                guard var record = JSONValue.decode(line)?.objectValue, let seq = record["seq"]?.intValue,
                      seqs.contains(seq), record["private"] != .bool(true) else { return line }
                if let len = asters[seq], record["t"] == "aster" {
                    record["text"] = .string(JournalSchema.privateToken)
                    record["len"] = .int(len)
                    record["truncated"] = nil
                } else if calls.contains(seq) {
                    if let args = record["args"] { record["args"] = JournalMasking.privateLeaves(args) }
                    if record["args_raw"] != nil { record["args_raw"] = .string(JournalSchema.privateToken) }
                } else {
                    return line
                }
                record["private"] = true
                changed += 1
                return JSONValue.object(record).encodedData()
            }
            return changed > 0 ? out : nil
        }
        guard changed > 0 else { return }
        // An Undo of an earlier forget must never bring back what is private now.
        let file = c.url.lastPathComponent
        for (key, entries) in stash {
            let kept = entries.filter { $0.file != file || !seqs.contains($0.seq) }
            stash[key] = kept.isEmpty ? nil : kept
        }
        log("journal_privatised", ["records": .int(changed)])
    }

    /// s1025 r3 (re-check 3, should-fix): "Keep that private." (`MemorySaveIntent.asksPrivateForPrevious`) makes the turn
    /// before it private in place: every record from the wearer line that opened it (`turnStart`) up to the request
    /// (`JournalPrivateTurn.privatise`). The journal kept that turn in clear (only its 60 s window around the request was
    /// marked), and it is the copy that leaves the phone. Calls made in it are remembered: their results are private as
    /// they land. An Undo of an earlier forget never brings back what is private now.
    /// s1025 r3 privacy unit: so are the words of its results, so that a card or source link of their delivery that lands
    /// after the request is private too (`JournalPrivateResult`). `why` (probe, a code): "previous_turn" or "conversation".
    private func privatiseTurn(_ c: OpenConversation, from start: Int, before end: Int, why: String) {
        guard start < end else { return }
        var changed = 0
        var seqs = Set<Int>()
        var calls: [String] = []
        var results: [JournalPrivateResult] = []
        _ = rewrite(c.url) { lines in
            let out = lines.map { line -> Data in
                guard let record = JSONValue.decode(line)?.objectValue, let seq = record["seq"]?.intValue,
                      seq >= start, seq < end else { return line }
                if record["t"] == "tool" || record["t"] == "call", let call = record["call"]?.stringValue { calls.append(call) }
                if let words = JournalPrivateResult(record: record), !words.isEmpty { results.append(words) }
                guard let privatised = JournalPrivateTurn.privatise(record) else { return line }
                changed += 1
                seqs.insert(seq)
                return JSONValue.object(privatised).encodedData()
            }
            return changed > 0 ? out : nil
        }
        for call in calls { notePrivateCall(c, call) }
        for words in results { notePrivateResult(c, words) }
        guard changed > 0 else { return }
        c.memoryCalls.removeAll { seqs.contains($0.seq) }
        c.asterRecords.removeAll { seqs.contains($0.seq) }
        let file = c.url.lastPathComponent
        for (key, entries) in stash {
            let kept = entries.filter { $0.file != file || !seqs.contains($0.seq) }
            stash[key] = kept.isEmpty ? nil : kept
        }
        log("journal_privatised", ["records": .int(changed), "why": .string(why)])
    }

    /// Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 2): a private wearer line ("Privately, …", the line
    /// a forward request carries, a late transcript) for `item` lands after records of the responses that answer `item`
    /// were written (a call is written at its response's done; its transcript can land later, and later still once the
    /// next turn began). Their calls (`tool`, `call`), their Aster lines and a result of those calls already written are
    /// made private in place (`JournalPrivateTurn.privatise`), and the calls are kept (`privateCalls`), as
    /// `privatiseTurn` keeps them: a result, a source link or a card of theirs that lands later is private as it lands.
    /// Only memory calls and Aster lines in the 60 s window were (`privatiseMemoryCalls`), so a quick_search record, its
    /// result (query, answer, facts, source titles and domains), its source link and its card stayed in clear.
    /// Logged `journal_privatised {records, why: private_line}`.
    private func privatiseAnswers(_ c: OpenConversation, item: String, before end: Int) {
        let responses = Set(responseItem.keys { $0 == item })
        guard !responses.isEmpty else { return }
        var changed = 0
        var seqs = Set<Int>()
        var calls: [String] = []
        var results: [JournalPrivateResult] = []
        _ = rewrite(c.url) { lines in
            let records = lines.map { JSONValue.decode($0)?.objectValue }
            func answers(_ record: JournalFields) -> Bool {
                record["response"]?.stringValue.map(responses.contains) ?? false
            }
            for case let record? in records {
                guard let seq = record["seq"]?.intValue, seq < end, record["t"] == "tool" || record["t"] == "call",
                      answers(record), let call = record["call"]?.stringValue, !calls.contains(call) else { continue }
                calls.append(call)
            }
            let out = zip(lines, records).map { line, record -> Data in
                guard let record, let seq = record["seq"]?.intValue, seq < end, let t = record["t"]?.stringValue else {
                    return line
                }
                switch t {
                case "tool", "call", "aster":
                    guard answers(record) else { return line }
                case "result":
                    guard let call = record["call"]?.stringValue, calls.contains(TaskItem.callId(of: call)) else { return line }
                    if let words = JournalPrivateResult(record: record), !words.isEmpty { results.append(words) }
                default:
                    return line
                }
                guard let privatised = JournalPrivateTurn.privatise(record) else { return line }
                changed += 1
                seqs.insert(seq)
                return JSONValue.object(privatised).encodedData()
            }
            return changed > 0 ? out : nil
        }
        for call in calls { notePrivateCall(c, call) }
        for words in results { notePrivateResult(c, words) }
        guard changed > 0 else { return }
        c.memoryCalls.removeAll { seqs.contains($0.seq) }
        c.asterRecords.removeAll { seqs.contains($0.seq) }
        let file = c.url.lastPathComponent
        for (key, entries) in stash {
            let kept = entries.filter { $0.file != file || !seqs.contains($0.seq) }
            stash[key] = kept.isEmpty ? nil : kept
        }
        log("journal_privatised", ["records": .int(changed), "why": "private_line"])
    }

    /// s1025 r3: the response answers an input item whose turn was made private. Quality 25 Oct r3 follow-up: or it
    /// delivers the result of a call made in such a turn (`deliversPrivateCall`).
    private func answersPrivateTurn(_ c: OpenConversation, response: String?) -> Bool {
        guard let response else { return false }
        if let item = responseItem[response] ?? nil, c.privacy.privateItems.contains(item) { return true }
        return deliversPrivateCall(c, response: response)
    }

    /// Quality 25 Oct r3 follow-up (the privacy check's should-fix 1): the phone created the response to deliver the
    /// result of a call made private (`delivers`; a promoted look is its quick check's call). Its own calls (a show_card
    /// when no card reached the lens, a chained quick_search "for the rest") and its reply are private like those of a
    /// response that answers a private item, and so, as their calls are kept, the chained search's result and cards.
    private func deliversPrivateCall(_ c: OpenConversation, response: String?) -> Bool {
        guard let response, let calls = responseDelivers[response] else { return false }
        return calls.contains { c.privateCalls.contains(TaskItem.callId(of: $0)) }
    }

    private func notePrivateCall(_ c: OpenConversation, _ call: String) {
        guard !c.privateCalls.contains(call) else { return }
        c.privateCalls.append(call)
        if c.privateCalls.count > JournalForgetTurns.maxCalls { c.privateCalls.removeFirst() }
    }

    /// s1025 r3 privacy unit: the private results whose delivery may still come (a few: a delivery follows its result).
    private static let maxPrivateResults = 8

    private func notePrivateResult(_ c: OpenConversation, _ words: JournalPrivateResult) {
        c.privateResults.append(words)
        if c.privateResults.count > Self.maxPrivateResults { c.privateResults.removeFirst() }
    }

    private func noteMemoryCall(_ c: OpenConversation, name: String, seq: Int, at: Date) {
        guard JournalPrivacyTracker.memoryTools.contains(name) else { return }
        c.memoryCalls.append((seq, at))
        if c.memoryCalls.count > 16 { c.memoryCalls.removeFirst() }
    }

    private func noteAsterRecord(_ c: OpenConversation, seq: Int, at: Date, len: Int) {
        c.asterRecords.append((seq, at, len))
        if c.asterRecords.count > 16 { c.asterRecords.removeFirst() }
    }

    private func removeEverything() {
        for c in open.values {
            if let h = c.handle { fs.close(h) }
            c.handle = nil
        }
        open = [:]
        current = nil
        pending = []
        pendingDropped = 0
        stash = [:]
        let files = journalFiles()
        for url in files { try? fs.remove(url) }
        backfillRun = nil
        var s = state()
        s.backfill.archiveDone = true
        s.backfill.historyDone = true
        s.deleted = []
        s.offRecord = []
        s.backfill.done = []
        saveState(s)
        log("journal_deleted", ["count": .int(files.count), "all": true])
    }

    private func journalFiles() -> [URL] {
        fs.list(directory).filter { JournalFileName.parse($0.lastPathComponent) != nil }
    }

    /// The conversation id a file's header names (its first line).
    private func headerId(_ url: URL) -> UUID? {
        guard let prefix = fs.readPrefix(url, max: 8_192) else { return nil }
        let first = prefix.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: false).first.map { Data($0) } ?? prefix
        return JSONValue.decode(first)?["conversation"]?.stringValue.flatMap(UUID.init(uuidString:))
    }

    private func urls(for id: UUID) -> [URL] {
        let id8 = JournalFileName.id8(id)
        return journalFiles().filter { url in
            guard JournalFileName.parse(url.lastPathComponent)?.id8 == id8 else { return false }
            // A file whose header cannot be read but carries the id8 goes too (a deletion errs on the wearer's side).
            return headerId(url).map { $0 == id } ?? true
        }
    }

    private func publishCount() {
        guard let onCount else { return }
        onCount(journalFiles().count)
    }

    private var stateURL: URL { directory.appendingPathComponent(JournalSchema.stateFileName) }

    private func state() -> JournalState {
        if let stateCache { return stateCache }
        let loaded = fs.read(stateURL).flatMap { try? JSONDecoder().decode(JournalState.self, from: $0) } ?? JournalState()
        stateCache = loaded
        return loaded
    }

    private func saveState(_ s: JournalState) {
        stateCache = s
        guard let data = try? JSONEncoder().encode(s) else { return }
        do {
            try fs.prepareDirectory(directory)
            try fs.replace(stateURL, with: data)
        } catch {
            noteFailure(code: "state")
        }
    }

    /// Ids the backfill must skip, persisted only while it is unfinished (critique C10b).
    private func rememberInState(_ change: (inout JournalState) -> Void) {
        var s = state()
        guard !s.finished || backfillRun != nil else { return }
        change(&s)
        s.deleted = Array(Set(s.deleted)).sorted { $0.uuidString < $1.uuidString }.suffix(1_000)
        s.offRecord = Array(Set(s.offRecord)).sorted { $0.uuidString < $1.uuidString }.suffix(1_000)
        saveState(s)
    }

    // MARK: Backfill (J3)

    /// One pass over the archive (and History) or over History alone. Single flight (critique C10c: the archive
    /// unlocks twice per launch); one conversation per queue block, so live records interleave; each file written
    /// atomically and its id recorded before the next, so an interrupted pass resumes without duplicates.
    func backfill(archiveAvailable: Bool, context: JournalHeaderContext,
                  source make: @escaping @Sendable () -> JournalBackfill.Source) {
        let run = probePosition.run
        queue.async {
            guard self.backfillRun == nil else { return }
            let s = self.state()
            guard !(archiveAvailable ? s.backfill.archiveDone : s.backfill.historyDone) else { return }
            let started = self.now()
            let source = make()
            var existing = Set<UUID>()
            for url in self.journalFiles() { if let id = self.headerId(url) { existing.insert(id) } }
            let skip = self.deletedIds.union(self.offRecordIds).union(s.deleted).union(s.offRecord)
            var plan = JournalBackfill.plan(source, skip: skip, existing: existing, done: Set(s.backfill.done))
            plan.counts.archive = archiveAvailable
            self.backfillRun = BackfillRun(archive: archiveAvailable, conversations: plan.conversations, counts: plan.counts,
                                           context: context, backfillRun: run == "none" ? nil : run, started: started)
            self.log("journal_backfill", plan.counts.logFields(phase: "started", ms: nil))
            self.backfillStep(0)
        }
    }

    /// With memory and the vault on, the pass waits for the archive to unlock: logged once (counts-only event).
    func noteBackfillDeferred() {
        queue.async {
            guard self.backfillRun == nil, !self.deferredLogged, !self.state().backfill.archiveDone else { return }
            self.deferredLogged = true
            self.log("journal_backfill", ["phase": "deferred", "source": "archive"])
        }
    }

    private func backfillStep(_ index: Int) {
        guard let run = backfillRun else { return }
        guard index < run.conversations.count else { return finishBackfill() }
        let planned = run.conversations[index]
        let s = state()
        let skip = deletedIds.contains(planned.id) || offRecordIds.contains(planned.id)
            || s.deleted.contains(planned.id) || s.offRecord.contains(planned.id)
        if skip {
            backfillRun?.counts.skippedDuringPass += 1
        } else {
            do { try fs.prepareDirectory(directory) } catch { noteFailure(code: "directory") }
            var lines = Data()
            // Notes forgotten during the pass, and (s1023 review) those forgotten earlier in this run, with the turn rule.
            var notes = activeForgets()
            for (fingerprint, text) in run.forgets.sorted(by: { $0.key < $1.key })
            where !notes.contains(where: { $0.fingerprint == fingerprint }) {
                notes.append(JournalForgetTurns.Note(fingerprint: fingerprint, text: text))
            }
            var turns = JournalForgetTurns()
            for (seq, entry) in JournalBackfill.records(planned, context: run.context, backfilledAt: run.started,
                                                        backfillRun: run.backfillRun, sealed: sealed).enumerated() {
                var fields = entry.fields
                if !notes.isEmpty, let applied = turns.apply(fields, notes: notes) { fields = applied.fields }
                lines.append(JournalRecord.line(fields, at: entry.at, seq: seq, pseq: nil))
            }
            let url = directory.appendingPathComponent(JournalFileName.make(started: planned.started, id: planned.id))
            do {
                try fs.replace(url, with: lines)
                var next = state()
                next.backfill.done.append(planned.id)
                saveState(next)
                backfillRun?.counts.written += 1
            } catch {
                // Not marked done: the next launch's pass writes it (the written ones are skipped as existing).
                backfillRun?.counts.failed += 1
                noteFailure(code: "backfill")
            }
        }
        queue.async { self.backfillStep(index + 1) }
    }

    private func finishBackfill() {
        guard let run = backfillRun else { return }
        backfillRun = nil
        var s = state()
        if run.counts.failed == 0 {
            if run.archive { s.backfill.archiveDone = true }
            s.backfill.historyDone = true
        }
        if s.finished {
            s.deleted = []
            s.offRecord = []
        }
        saveState(s)
        log("journal_backfill", run.counts.logFields(phase: "done", ms: now().timeIntervalSince(run.started) * 1000))
        publishCount()
    }
}
