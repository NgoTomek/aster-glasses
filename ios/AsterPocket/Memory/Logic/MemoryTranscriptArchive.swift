// Patch A2 "remembers everything" (PATCH_A2_PLAN.md §2 M1, D-X1-3, D-X1-4). Owner: X1.
// Every conversation's addressed wearer lines and Aster's lines, kept ENCRYPTED on this phone until the
// wearer forgets them. Separate from History (whose retention setting does not limit this archive) and
// from the memory backup: transcripts and day summaries are local only in A2 (D-X1-3).
//
// - AES-GCM under a key derived (HKDF, own label) from the memory master key in the Keychain; one file
//   per conversation plus one state file, in Application Support/MemoryArchive, file protection
//   `completeUntilFirstUserAuthentication`, excluded from device backups.
// - Writes are coalesced (about every 2 s) and flushed when a conversation ends.
// - "Off the record" stops archiving for the rest of that conversation and deletes what it held.
// - "Forget this conversation" deletes its transcript (the learner also drops its auto notes); Forget
//   everything deletes the whole archive (the vault's `onWipe`).
// Nothing here logs text (counts only). Nothing here is hardware-verified.

import CryptoKit
import Foundation

@MainActor
final class MemoryTranscriptArchive: ObservableObject {
    enum State: Equatable { case off, locked, ready, failed }

    /// The parts of the archive that are not transcripts (tombstones, day summaries).
    struct Meta: Codable, Equatable {
        var summaries: [MemoryDaySummary] = []
        /// `MemoryExtraction.fingerprint` of forgotten auto notes: the same lines never re-create them.
        var tombstones: [String] = []
        /// Conversations that went off the record: never archived again (ids only).
        var offRecord: [UUID] = []
        /// Forgotten note fingerprint -> its hashed content words (`MemoryExtraction.forgottenShape`): a reworded
        /// copy of a forgotten note is never learned again.
        var forgottenShapes: [String: [String]] = [:]

        init() {}

        /// Tolerant: a field missing from an older state file takes its default (never a dropped file).
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            summaries = try c.decodeIfPresent([MemoryDaySummary].self, forKey: .summaries) ?? []
            tombstones = try c.decodeIfPresent([String].self, forKey: .tombstones) ?? []
            offRecord = try c.decodeIfPresent([UUID].self, forKey: .offRecord) ?? []
            forgottenShapes = try c.decodeIfPresent([String: [String]].self, forKey: .forgottenShapes) ?? [:]
        }
    }

    /// History deletes and off-the-record requests that arrived while the archive was not open (Memory off,
    /// vault locked). Ids only (no text), kept in a small plain file next to the archive and replayed by the
    /// learner right after the next unlock.
    struct PendingRequests: Codable, Equatable {
        var forget: [UUID] = []
        var offRecord: [UUID] = []
        var clearAll = false
        var isEmpty: Bool { forget.isEmpty && offRecord.isEmpty && !clearAll }
    }

    @Published private(set) var state: State = .off
    @Published private(set) var transcripts: [MemoryTranscript] = []
    @Published private(set) var meta = Meta()

    static let keyInfo = Data("aster.memory.transcripts.v1".utf8)
    static let maxConversations = 5_000
    static let maxLinesPerConversation = 1_000

    private var keys: MemoryKeyStore?
    private var key: SymmetricKey?
    private let directory: URL?
    private var dirty: Set<UUID> = []
    private var metaDirty = false
    private var flushTask: Task<Void, Never>?
    private let flushDelay: Double

    /// `directory` nil = Application Support/MemoryArchive. Tests pass a temporary directory.
    init(directory: URL? = nil, flushDelay: Double = 2) {
        self.directory = directory ?? Self.defaultDirectory
        self.flushDelay = flushDelay
    }

    nonisolated static var defaultDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MemoryArchive", isDirectory: true)
    }

    /// s1023 review (journal J3): an archive state was written on this phone (it holds the forgotten notes' shapes),
    /// checked without the key, while memory is off.
    nonisolated static func storedStateExists(in directory: URL? = defaultDirectory) -> Bool {
        guard let directory else { return false }
        return FileManager.default.fileExists(atPath: directory.appendingPathComponent("state.bin").path)
    }

    func configure(keys: MemoryKeyStore) { self.keys = keys }

    // MARK: Lifecycle

    /// Derives the key and decrypts the archive into RAM. A file that does not open is moved to
    /// `quarantine/` (never loaded, removed by Forget everything) rather than deleted: it may be sealed under
    /// a key this phone replaced (an iCloud Keychain restore), and a delete would lose tombstones too.
    func unlock() {
        guard state != .ready, let keys else { return }
        do {
            key = try Self.deriveKey(keys)
        } catch MemoryVaultError.locked {
            state = .locked
            return
        } catch {
            state = .failed
            return
        }
        var loaded: [MemoryTranscript] = []
        var loadedMeta = Meta()
        for url in files() {
            guard let data = try? Data(contentsOf: url) else { continue }
            if url.lastPathComponent == "state.bin" {
                if let m: Meta = open(data) { loadedMeta = m } else { quarantine(url) }
            } else if let t: MemoryTranscript = open(data) {
                loaded.append(t)
            } else {
                quarantine(url)
            }
        }
        transcripts = loaded.sorted { $0.startedAt > $1.startedAt }
        meta = loadedMeta
        state = .ready
    }

    private static func deriveKey(_ keys: MemoryKeyStore) throws -> SymmetricKey {
        let master = try keys.loadOrCreateMasterKey()
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: master), info: keyInfo, outputByteCount: 32)
    }

    /// The memory master key changed while the archive was open (the vault adopted the iCloud Keychain copy
    /// on restore): re-derive the key and re-seal everything held in RAM under it now, so the next launch
    /// opens every file.
    func rekey() {
        guard state == .ready, let keys, let fresh = try? Self.deriveKey(keys) else { return }
        key = fresh
        dirty = Set(transcripts.map(\.id))
        metaDirty = true
        flushNow()
    }

    /// Memory off: drop plaintext from RAM (files stay).
    func lockDown() {
        flushNow()
        transcripts = []
        meta = Meta()
        key = nil
        state = .off
    }

    // MARK: Writing

    func begin(_ id: UUID, at: Date) {
        guard state == .ready, !meta.offRecord.contains(id), transcript(id) == nil else { return }
        transcripts.insert(MemoryTranscript(id: id, startedAt: at), at: 0)
        if transcripts.count > Self.maxConversations { transcripts.removeLast(transcripts.count - Self.maxConversations) }
        markDirty(id)
    }

    /// Appends one line (an addressed wearer line or an Aster line). Opens the conversation if needed.
    /// s1023 history: `after` puts a lookup's result right behind its ask line when that line is still here (the
    /// checkpoint moves with it, so no line changes its extracted state).
    func append(_ id: UUID, line: MemoryTranscriptLine, startedAt: Date? = nil, after: UUID? = nil) {
        guard state == .ready, !meta.offRecord.contains(id) else { return }
        if transcript(id) == nil { begin(id, at: startedAt ?? line.at) }
        mutate(id) { t in
            if let after, let i = t.lines.firstIndex(where: { $0.id == after }) {
                t.lines.insert(line, at: i + 1)
                if i + 1 < t.extractedThrough { t.extractedThrough += 1 }
            } else {
                t.lines.append(line)
            }
            if t.lines.count > Self.maxLinesPerConversation {
                let drop = t.lines.count - Self.maxLinesPerConversation
                t.lines.removeFirst(drop)
                t.extractedThrough = max(0, t.extractedThrough - drop)
            }
        }
    }

    func end(_ id: UUID, at: Date) {
        mutate(id) { $0.endedAt = at }
        flushNow()
    }

    /// s1025 r2 re-check 2 (should-fix): "Keep that private." points back (`MemorySaveIntent.asksPrivateForPrevious`):
    /// the conversation's latest turn, its last wearer line and every line after it (Aster's reply, its lookups and
    /// their results), is marked private, so recall, the extractor and RECENT CONVERSATION treat it as private. Returns
    /// how many lines it marked. A batch that already extracted that turn is not undone here (a batch waits for the
    /// conversation's end, a pause of 60 s or 10 turns; the request usually comes right after): the learner deletes the
    /// notes learned from it and, s1025 r3 privacy unit, drops that day's summary (`MemoryAutoLearner.privateLine`).
    /// s1025 r3 (re-check 3, should-fix): a voice command or the bare name ("Stop.", "Aster.") is never the turn meant.
    /// History keeps them as wearer lines, so after a search, "Stop." and "Keep that private." marked only "Stop." and the
    /// search stayed open. The turn before them is marked, and with it the command and its reply.
    /// s1025 r3 fix-up (skeptic, must-fix): the turn meant is the latest one of its own (`meantTurnStart`), so a camera
    /// look is (9de728d skipped it), and a follow-up ("Tell me more.") goes with the turn before it. `turns`: a counted
    /// request's (`MemorySaveIntent.PrivateScope.turns`: "the last two searches" marks the last two).
    @discardableResult
    func markLatestTurnPrivate(_ id: UUID, turns: Int = 1) -> Int {
        var marked = 0
        mutate(id) { t in
            guard let start = Self.meantTurnStart(t.lines, turns: turns) else { return }
            for i in start..<t.lines.count where t.lines[i].isPrivate != true {
                t.lines[i].isPrivate = true
                marked += 1
            }
        }
        return marked
    }

    /// Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 1): line `id` of `conversation` is private, wherever
    /// its place puts it: an Aster line that delivers a private turn's result, archived after a clear turn that began
    /// meanwhile (ConversationController+History `recentNoteAster`). A line's turn is its place (a wearer line starts
    /// one), so without the mark recall, the extractor and RECENT CONVERSATION took it as the clear turn's. Returns
    /// whether it was marked now.
    @discardableResult
    func markLinePrivate(_ id: UUID, in conversation: UUID) -> Bool {
        guard transcript(conversation)?.lines.contains(where: { $0.id == id && $0.isPrivate != true }) == true else {
            return false
        }
        mutate(conversation) { t in
            for i in t.lines.indices where t.lines[i].id == id { t.lines[i].isPrivate = true }
        }
        return true
    }

    /// s1025 r3 privacy unit (P1): moves line `id` of `conversation` to just before line `target` (`id` lies after it). A
    /// wearer line whose transcript landed after the asks of its own turn (they waited `RecentContextPolicy.asideHoldSeconds`
    /// for it and were written) goes back in front of them, so its turn holds them again (`RecentContextPolicy.archiveTurns`:
    /// a wearer line starts a turn). The checkpoint moves as an insert's does (`append` with `after`): a line taken out of
    /// the read part shrinks it, a line put into it grows it, so no line already read is read again. Returns whether the
    /// line moved.
    @discardableResult
    func moveLine(_ id: UUID, before target: UUID, in conversation: UUID) -> Bool {
        guard let t = transcript(conversation), let from = t.lines.firstIndex(where: { $0.id == id }),
              let to = t.lines.firstIndex(where: { $0.id == target }), from > to else { return false }
        mutate(conversation) { t in
            let line = t.lines.remove(at: from)
            if from < t.extractedThrough { t.extractedThrough -= 1 }
            t.lines.insert(line, at: to)
            if to < t.extractedThrough { t.extractedThrough += 1 }
        }
        return true
    }

    /// s1025 r3 fix-up (skeptic, must-fix): where the turn a request that points back means starts: the latest wearer line
    /// that opens a turn of its own (`MemorySaveIntent.opensOwnTurn`: never a command with no words of its own or a
    /// follow-up of the turn before; the commands and follow-ups after it go with it). With none, the conversation's first
    /// wearer line: what it holds is commands and follow-ups (a follow-up opening the conversation, "Tell me more.", has
    /// its reply), all of it. nil when it holds no wearer line. s1025 r3 fix-up (should-fix): `turns` of their own back
    /// for a counted request (with fewer, from the first wearer line); for `MemorySaveIntent.wholeConversation`, the
    /// first line.
    nonisolated static func meantTurnStart(_ lines: [MemoryTranscriptLine], turns: Int = 1) -> Int? {
        let wearer = lines.indices.filter { lines[$0].speaker == .you && lines[$0].aside == nil }
        guard let first = wearer.first else { return nil }
        if turns == MemorySaveIntent.wholeConversation { return lines.startIndex }
        let own = wearer.filter { MemorySaveIntent.opensOwnTurn(lines[$0].text) }
        return own.count >= max(1, turns) ? own[own.count - max(1, turns)] : first
    }

    /// Off the record: what this conversation holds is deleted and nothing more is kept.
    func setOffRecord(_ id: UUID) {
        guard state == .ready else { return }
        if !meta.offRecord.contains(id) { meta.offRecord.append(id); metaDirty = true }
        if meta.offRecord.count > 200 { meta.offRecord.removeFirst(meta.offRecord.count - 200) }
        delete([id])
    }

    func setCheckpoint(_ id: UUID, through: Int) {
        mutate(id) { t in
            t.extractedThrough = min(max(t.extractedThrough, through), t.lines.count)
            t.failures = 0
            t.nextAttemptAt = nil
        }
    }

    func noteFailure(_ id: UUID, now: Date) {
        mutate(id) { t in
            t.failures += 1
            t.nextAttemptAt = now.addingTimeInterval(MemoryExtraction.backoff(afterFailures: t.failures))
        }
    }

    /// Gives up on the rest of a transcript (older than 14 days): it stays archived, nothing is learned.
    func giveUp(_ id: UUID) {
        mutate(id) { t in
            t.extractedThrough = t.lines.count
            t.nextAttemptAt = nil
        }
    }

    func mergeDaySummary(day: String, text: String, at: Date) {
        guard state == .ready, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let i = meta.summaries.firstIndex(where: { $0.day == day }) {
            meta.summaries[i].text = MemoryExtraction.mergedSummary(meta.summaries[i].text, text)
            meta.summaries[i].updatedAt = at
        } else {
            meta.summaries.append(MemoryDaySummary(day: day, text: MemoryExtraction.mergedSummary(nil, text), updatedAt: at))
            meta.summaries.sort { $0.day > $1.day }
            if meta.summaries.count > 400 { meta.summaries.removeLast(meta.summaries.count - 400) }
        }
        metaDirty = true
        scheduleFlush()
    }

    /// Clear all History: every day summary goes with the transcripts (a summary says what they were about).
    func dropAllDaySummaries() {
        guard state == .ready, !meta.summaries.isEmpty else { return }
        meta.summaries.removeAll()
        metaDirty = true
        scheduleFlush()
    }

    // MARK: Forgotten notes

    /// The wearer forgot a note: every line that grounds it (in `conversation` when known, else anywhere) is
    /// marked with its fingerprint, so recall and extraction skip it, and its hashed content words are kept.
    /// Returns the local days of the marked lines (their day summaries may hold it too).
    func forgetLines(fingerprint: String, text: String, conversation: UUID?, calendar: Calendar) -> Set<String> {
        guard state == .ready else { return [] }
        let shape = MemoryExtraction.forgottenShape(text)
        if !shape.isEmpty { meta.forgottenShapes[fingerprint] = shape; metaDirty = true }
        if meta.forgottenShapes.count > 2_000, let first = meta.forgottenShapes.keys.sorted().first {
            meta.forgottenShapes.removeValue(forKey: first)
        }
        let words = MemoryGrounding.contentWords(text)
        // Cheap prefilter: the longest content word must appear in the line.
        let probe = words.max { $0.count < $1.count }?.lowercased()
        var days = Set<String>()
        for i in transcripts.indices {
            if let conversation, transcripts[i].id != conversation { continue }
            var changed = false
            for j in transcripts[i].lines.indices where !transcripts[i].lines[j].isForgotten {
                let line = transcripts[i].lines[j]
                if let probe, !line.text.lowercased().contains(probe) { continue }
                guard MemoryGrounding.check(fact: text, sources: [line.text], share: MemoryExtraction.groundingShare).grounded else {
                    continue
                }
                transcripts[i].lines[j].forgottenBy = fingerprint
                days.insert(MemoryExtraction.dayKey(line.at, calendar: calendar))
                changed = true
            }
            if changed { dirty.insert(transcripts[i].id) }
        }
        scheduleFlush()
        return days
    }

    /// Undo of a forget: the lines it marked come back, and its shape goes.
    func restoreLines(fingerprint: String) {
        guard state == .ready else { return }
        if meta.forgottenShapes.removeValue(forKey: fingerprint) != nil { metaDirty = true }
        for i in transcripts.indices {
            var changed = false
            for j in transcripts[i].lines.indices where transcripts[i].lines[j].forgottenBy == fingerprint {
                transcripts[i].lines[j].forgottenBy = nil
                changed = true
            }
            if changed { dirty.insert(transcripts[i].id) }
        }
        scheduleFlush()
    }

    var forgottenShapes: [[String]] { Array(meta.forgottenShapes.values) }

    // MARK: Requests while closed

    /// Queues a History delete (nil = Clear all) or an off-the-record request made while the archive is
    /// not open. Ids only, written at once.
    func queue(forget ids: Set<UUID>?, offRecord: UUID? = nil) {
        var p = loadPending()
        if let ids { p.forget = Array(Set(p.forget).union(ids)) } else if offRecord == nil { p.clearAll = true }
        if let offRecord, !p.offRecord.contains(offRecord) { p.offRecord.append(offRecord) }
        savePending(p)
    }

    /// The queued requests, removed from disk (the caller replays them now).
    func takePending() -> PendingRequests {
        let p = loadPending()
        if let url = pendingURL { try? FileManager.default.removeItem(at: url) }
        return p
    }

    private var pendingURL: URL? { directory?.appendingPathComponent("pending.json") }

    private func loadPending() -> PendingRequests {
        guard let url = pendingURL, let data = try? Data(contentsOf: url),
              let p = try? JSONDecoder().decode(PendingRequests.self, from: data) else { return PendingRequests() }
        return p
    }

    private func savePending(_ p: PendingRequests) {
        guard let directory, prepare(directory), let url = pendingURL, let data = try? JSONEncoder().encode(p) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Removes the summaries of `days` ("Forget this conversation" / off the record: a summary is per day,
    /// not per conversation, so the whole day's summary goes).
    func dropDaySummaries(_ days: Set<String>) {
        guard state == .ready, !days.isEmpty else { return }
        let before = meta.summaries.count
        meta.summaries.removeAll { days.contains($0.day) }
        guard meta.summaries.count != before else { return }
        metaDirty = true
        scheduleFlush()
    }

    func addTombstone(_ fingerprint: String) {
        guard state == .ready, !meta.tombstones.contains(fingerprint) else { return }
        meta.tombstones.append(fingerprint)
        if meta.tombstones.count > 5_000 { meta.tombstones.removeFirst(meta.tombstones.count - 5_000) }
        metaDirty = true
        scheduleFlush()
    }

    func removeTombstone(_ fingerprint: String) {
        guard state == .ready, let i = meta.tombstones.firstIndex(of: fingerprint) else { return }
        meta.tombstones.remove(at: i)
        metaDirty = true
        scheduleFlush()
    }

    // MARK: Deleting

    /// "Forget this conversation" (D-X1-4) and off the record. nil = every transcript (tombstones stay; the
    /// learner drops the day summaries with `dropAllDaySummaries`; Forget everything uses `wipe()`).
    func delete(_ ids: Set<UUID>?) {
        guard let ids else {
            for t in transcripts { removeFile(t.id) }
            // Clear all also removes transcripts that could not be opened (quarantine); the state file stays.
            if let directory {
                let q = directory.appendingPathComponent("quarantine", isDirectory: true)
                for url in (try? FileManager.default.contentsOfDirectory(at: q, includingPropertiesForKeys: nil)) ?? []
                where url.lastPathComponent != "state.bin" {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            transcripts.removeAll()
            dirty.removeAll()
            return
        }
        for id in ids {
            transcripts.removeAll { $0.id == id }
            dirty.remove(id)
            removeFile(id)
        }
    }

    /// Moves an undecryptable file aside (see `unlock`).
    private func quarantine(_ url: URL) {
        guard let directory else { return }
        let dir = directory.appendingPathComponent("quarantine", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        let target = dir.appendingPathComponent(url.lastPathComponent)
        try? fm.removeItem(at: target)
        if (try? fm.moveItem(at: url, to: target)) == nil { try? fm.removeItem(at: url) }
    }

    /// Forget everything: every file goes, RAM is cleared, and a fresh archive unlocks with the new key.
    func wipe() {
        flushTask?.cancel()
        flushTask = nil
        for url in files() { try? FileManager.default.removeItem(at: url) }
        if let directory {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("quarantine", isDirectory: true))
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("pending.json"))
        }
        transcripts = []
        meta = Meta()
        dirty.removeAll()
        metaDirty = false
        key = nil
        state = .off
    }

    // MARK: Reading

    func transcript(_ id: UUID) -> MemoryTranscript? { transcripts.first { $0.id == id } }

    var tombstones: Set<String> { Set(meta.tombstones) }

    func search(_ query: MemoryTranscriptQuery) -> [MemoryTranscriptHit] {
        guard state == .ready else { return [] }
        return MemoryTranscriptSearch.search(transcripts, query)
    }

    /// Transcripts with wearer lines not yet extracted, oldest first.
    func pending(now: Date) -> [MemoryTranscript] {
        transcripts.filter { $0.pendingUserLines > 0 && ($0.nextAttemptAt.map { $0 <= now } ?? true) }
            .sorted { $0.startedAt < $1.startedAt }
    }

    var totalLines: Int { transcripts.reduce(0) { $0 + $1.lines.count } }

    // MARK: Persistence

    private func mutate(_ id: UUID, _ change: (inout MemoryTranscript) -> Void) {
        guard state == .ready, let i = transcripts.firstIndex(where: { $0.id == id }) else { return }
        change(&transcripts[i])
        markDirty(id)
    }

    private func markDirty(_ id: UUID) {
        dirty.insert(id)
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        let delay = flushDelay
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.flushTask = nil
            self.flushNow()
        }
    }

    /// Writes every changed file now.
    func flushNow() {
        flushTask?.cancel()
        flushTask = nil
        guard state == .ready, let directory, prepare(directory) else { return }
        for id in dirty {
            guard let t = transcript(id), let data = seal(t) else { continue }
            try? data.write(to: directory.appendingPathComponent(id.uuidString + ".bin"),
                            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        dirty.removeAll()
        if metaDirty, let data = seal(meta) {
            try? data.write(to: directory.appendingPathComponent("state.bin"),
                            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            metaDirty = false
        }
    }

    private func prepare(_ dir: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.path) { return true }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                   attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var url = dir
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
            return true
        } catch {
            return false
        }
    }

    private func files() -> [URL] {
        guard let directory else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "bin" }
    }

    private func removeFile(_ id: UUID) {
        guard let directory else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(id.uuidString + ".bin"))
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("quarantine", isDirectory: true)
            .appendingPathComponent(id.uuidString + ".bin"))
    }

    private func seal<T: Encodable>(_ value: T) -> Data? {
        guard let key else { return nil }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let plain = try? encoder.encode(value) else { return nil }
        return try? AES.GCM.seal(plain, using: key).combined
    }

    private func open<T: Decodable>(_ data: Data) -> T? {
        guard let key, let box = try? AES.GCM.SealedBox(combined: data), let plain = try? AES.GCM.open(box, using: key) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(T.self, from: plain)
    }
}
