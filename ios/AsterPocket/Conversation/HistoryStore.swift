// HistoryStore: transcripts and the card log, kept ON THIS PHONE only (LENS_EXPERIENCE.md
// §6.3 "forget this conversation", §10.3, §11.4). Owner: P3 (writes); P5 reads for the
// History screens.
//
// Persistence: one JSON file in Application Support (`History/history.json`) written
// atomically with file protection `completeUntilFirstUserAuthentication`, excluded from
// backups. Writes are coalesced (about 0.5 s). Retention follows
// ExperienceSettings.historyRetention (Off / 1 / 7 / 30 days / Keep all): with Off nothing is written
// to disk and a conversation is dropped from memory when it ends.
// "Forget this conversation" deletes the transcript and card log from this phone; notes
// saved during it are kept (they live on aster-api), and OpenAI's own retention is not
// affected (the copy never implies otherwise, PM 25).
// The card log says "sent", never "shown" (PM 2). Never logs content to ProbeLog.
// s1023 journal: every write below also reaches the conversation journal (`journal`, one statement per site), and the
// init purge uses the stored retention (J4: it used 7 days whatever was chosen). "Keep all" never reaches a cutoff.
// S1023 fix concurrency#0 (docs/s1023/REVIEW_FINDINGS.md §4; journal-design J4.4, which critique C15 had dropped): every
// change to the file runs on one serial `writer` queue. The coalesced save hands a value snapshot to it, so the JSON
// encode and the write of a Keep-all History (up to 300 conversations) leave the main actor; newest snapshot wins.
// `saveNow` stays synchronous and waits for the queue, so a Delete, Clear all or off-the-record is on disk when it
// returns and an older queued write can never bring it back. A purge that removes nothing does not rewrite the file,
// and (skeptic's should-fix, FOUNDATION F2-10's rule) it touches the writer only for a change on disk, so the main
// actor never waits behind a long coalesced write for nothing.

import Combine
import Foundation
import UIKit

struct HistoryLine: Codable, Equatable, Sendable, Identifiable {
    enum Speaker: String, Codable, Sendable { case you, aster }
    let id: UUID
    let speaker: Speaker
    let text: String
    let at: Date
    /// Memory v2 (MEMORY_SPEC §2.5): the wearer line was addressed to Aster. nil on lines written
    /// by older builds = NOT addressed for memory purposes. Only `true` lines may feed retrieval,
    /// name triggers, grounding and offers. Owner of the writes: M2.
    var addressed: Bool? = nil
    /// Aster lines only: aliases of the notes this answer used (transparency ledger). Owner: M2.
    var memoryIds: [String]? = nil
}

struct HistoryCardEntry: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let kind: String
    /// Plain-text rendering of what was sent (phone mirror text).
    let summary: String
    /// Sent to the glasses (Display.send succeeded) — not proof it was seen.
    let sent: Bool
    let at: Date
    /// Big round (V): the fact or chart behind this card, drawn by `HistoryVisualView` in Recent
    /// conversations. nil for every other card and for history written by older builds.
    var visual: HistoryVisual? = nil

    init(id: UUID, kind: String, summary: String, sent: Bool, at: Date, visual: HistoryVisual? = nil) {
        self.id = id
        self.kind = kind
        self.summary = summary
        self.sent = sent
        self.at = at
        self.visual = visual
    }

    private enum CodingKeys: String, CodingKey { case id, kind, summary, sent, at, visual }

    /// Foundation patch F2-9: a visual this build cannot read (a newer chart shape, a damaged image) drops only the
    /// visual, never the card or the conversation around it.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(String.self, forKey: .kind)
        summary = try c.decode(String.self, forKey: .summary)
        sent = try c.decode(Bool.self, forKey: .sent)
        at = try c.decode(Date.self, forKey: .at)
        visual = (try? c.decodeIfPresent(HistoryVisual.self, forKey: .visual)) ?? nil
    }
}

/// A visual answer kept with the card log on this phone (same retention as the transcript).
enum HistoryVisual: Codable, Equatable, Sendable {
    case fact(HistoryFact)
    case chart(HistoryChart)
}

struct HistoryFact: Codable, Equatable, Sendable {
    let value: String
    let label: String
    /// The source name the lens showed ("Pret A Manger", "Live prices"); nil when none.
    let source: String?
    /// The downscaled source image (<= 160 px, <= 16 KB JPEG) when one was fetched; never the URL.
    let imageJPEG: Data?
}

struct HistoryChart: Codable, Equatable, Sendable {
    let spec: LensChartSpec
    /// The lens got the text fallback instead of the bitmap (flag off, did not fit, too large).
    let shownAsText: Bool
}

struct HistorySourceLink: Codable, Equatable, Sendable, Identifiable {
    var id: String { url }
    let title: String
    let url: String
}

struct ConversationRecord: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    var startedAt: Date
    var endedAt: Date?
    /// Short topic (first addressed question or the first card title).
    var topic: String
    var lines: [HistoryLine] = []
    var cards: [HistoryCardEntry] = []
    var sources: [HistorySourceLink] = []
    /// Memory ids saved during this conversation (kept on forget).
    var savedMemoryIds: [String] = []
}

@MainActor
final class HistoryStore: ObservableObject {
    @Published private(set) var conversations: [ConversationRecord] = []
    @Published private(set) var currentId: UUID?
    var retention: HistoryRetention = .d7 {
        didSet {
            guard retention != oldValue else { return }
            diskStale = true   // S1023 fix concurrency#0: a changed setting rewrites the file, as before
            purgeExpired()
        }
    }
    /// Called after conversations are deleted (their ids), or with nil after Clear all, so
    /// in-memory summaries built from them are dropped too.
    var onDeleted: ((Set<UUID>?) -> Void)?
    /// Patch A2 (PATCH_A2_PLAN §2 M1): every kept line, with its conversation id and start, for the
    /// encrypted memory archive. Not limited by `retention` (the archive keeps lines until forgotten);
    /// never called for an off-the-record conversation.
    var onLine: ((UUID, Date, HistoryLine) -> Void)?
    /// Patch A2: the conversation ended (automatic memory extracts what is left).
    var onEnded: ((UUID) -> Void)?
    /// Patch A2: the wearer deleted conversations ("Forget this conversation"; nil = Clear all). Retention
    /// purges do NOT call this (they only trim History, not the memory archive).
    var onForgotten: ((Set<UUID>?) -> Void)?
    /// Patch A2: the current conversation went off the record.
    var onOffRecord: ((UUID) -> Void)?
    /// s1023 journal (Conversation/ConversationJournal.swift): set by AppModel+Journal; nil in tests and while unwired.
    var journal: ConversationJournal?
    /// s1023 (critique C15): `history_save {bytes, conversations, ms, main}` after each write (content-free), to watch Keep
    /// all's file size. S1023 fix concurrency#0: `main` false = the coalesced save, encoded and written on `writer`.
    var probeLog: ProbeLog?

    /// Bounds so one very long conversation cannot grow the file without limit.
    static let maxLinesPerConversation = HistoryRetentionLimits.maxLinesPerConversation
    static let maxCardsPerConversation = 200
    static let maxConversations = HistoryRetentionLimits.maxConversations

    private let fileURL: URL?
    /// S1023 fix concurrency#0: every change to the file (write, removal, kept-aside copies) runs on this serial queue.
    private let writer: DispatchQueue
    /// Newest snapshot wins: a queued background write runs only if no later write was asked for since.
    private let writes = HistoryWriteTickets()
    /// S1023 fix concurrency#0: the records differ from the file in a way no scheduled save covers (load closed a
    /// conversation left open or dropped a damaged record, a retried read merged this run's records, the retention
    /// changed): the next purge writes the file even when it removes nothing.
    private var diskStale = false
    private var saveTask: Task<Void, Never>?
    /// Foundation patch F2-9: the file on disk could not be read and could not be moved aside: never overwrite it.
    /// F2 review fix: the wearer's explicit deletions still reach the disk (see `saveNow`).
    var saveBlocked: Bool { block != nil }
    /// Why writes are held. `.keptNothing`: some records were dropped and their copy could not be written (the file is
    /// readable). `.unreadableKeptInPlace`: the file is not readable as history and could not be moved aside.
    /// `.readFailed`: the file exists but its bytes could not be read (before first unlock, an I/O error); retried when
    /// protected data becomes available.
    enum SaveBlock: Equatable { case keptNothing, unreadableKeptInPlace, readFailed }
    private(set) var block: SaveBlock?
    nonisolated(unsafe) private var protectedDataObserver: NSObjectProtocol?
    /// F2-9: what the last load found (nil = a clean load or no file): "dropped:<n>" or "unreadable", plus where the
    /// original bytes were kept. Counts and file names only, never content.
    private(set) var loadIssue: String?

    /// `directory` nil = Application Support/History. Pass a temporary directory in tests. s1023 J4: `retention` is the
    /// stored setting, so the launch purge never uses a shorter default than the wearer chose.
    convenience init(directory: URL? = nil, retention: HistoryRetention = .d7) {
        self.init(directory: directory, retention: retention, writer: DispatchQueue(label: "app.aster.history.writer", qos: .utility))
    }

    /// S1023 fix concurrency#0: `writer` is the serial queue every change to the file runs on (tests pass their own).
    init(directory: URL?, retention: HistoryRetention, writer: DispatchQueue) {
        let dir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("History", isDirectory: true)
        fileURL = dir?.appendingPathComponent("history.json")
        self.writer = writer
        self.retention = retention
        load()
        purgeExpired()
        if block == .readFailed { watchForProtectedData() }
    }

    deinit {
        if let protectedDataObserver { NotificationCenter.default.removeObserver(protectedDataObserver) }
    }

    var current: ConversationRecord? {
        guard let id = currentId else { return nil }
        return conversations.first { $0.id == id }
    }

    // MARK: Writing (P3)

    /// Opens a record for a new conversation. Returns its id.
    @discardableResult
    func begin(at: Date = Date()) -> UUID {
        if currentId != nil { end(at: at) }
        offRecordId = nil
        let record = ConversationRecord(id: UUID(), startedAt: at, endedAt: nil, topic: "")
        conversations.insert(record, at: 0)
        if conversations.count > Self.maxConversations { conversations.removeLast(conversations.count - Self.maxConversations) }
        currentId = record.id
        journal?.historyBegan(record.id, at: at)  // s1023 journal
        scheduleSave()
        return record.id
    }

    /// `addressed` (wearer lines) and `memoryIds` (Aster lines) are memory v2's (MEMORY_SPEC §2.5):
    /// nil keeps the old shape. Only `addressed == true` wearer lines may feed memory.
    func append(_ speaker: HistoryLine.Speaker, _ text: String, at: Date = Date(), addressed: Bool? = nil,
                memoryIds: [String]? = nil) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let ids = memoryIds.flatMap { $0.isEmpty ? nil : $0 }
        let line = HistoryLine(id: UUID(), speaker: speaker, text: t, at: at, addressed: addressed, memoryIds: ids)
        var kept: (UUID, Date)?
        mutateCurrent {
            $0.lines.append(line)
            if $0.lines.count > Self.maxLinesPerConversation { $0.lines.removeFirst($0.lines.count - Self.maxLinesPerConversation) }
            kept = ($0.id, $0.startedAt)
        }
        if let kept { onLine?(kept.0, kept.1, line) }
    }

    /// `journalPrivate` (Quality 25 Oct r3 final fix-up): the journal keeps the card private (a private turn's machine
    /// job's card); History keeps it as it is.
    func appendCard(kind: String, summary: String, sent: Bool, visual: HistoryVisual? = nil, at: Date = Date(),
                    journalPrivate: Bool = false) {
        // A stored image is capped again here (the store already capped it): history never grows by a big blob.
        var visual = visual
        if case .fact(let f)? = visual, let jpeg = f.imageJPEG, jpeg.count > 16_000 {
            visual = .fact(HistoryFact(value: f.value, label: f.label, source: f.source, imageJPEG: nil))
        }
        mutateCurrent {
            $0.cards.append(HistoryCardEntry(id: UUID(), kind: kind, summary: summary, sent: sent, at: at, visual: visual))
            if $0.cards.count > Self.maxCardsPerConversation { $0.cards.removeFirst($0.cards.count - Self.maxCardsPerConversation) }
        }
        journal?.historyCard(kind: kind, summary: summary, sent: sent, at: at, isPrivate: journalPrivate)  // s1023 journal
    }

    func appendSources(_ links: [HistorySourceLink]) {
        journal?.historySources(links)  // s1023 journal
        mutateCurrent { record in
            for link in links where !record.sources.contains(where: { $0.url == link.url }) { record.sources.append(link) }
        }
    }

    func noteSavedMemory(_ id: String) { mutateCurrent { if !$0.savedMemoryIds.contains(id) { $0.savedMemoryIds.append(id) } } }

    /// A saved note was undone / forgotten in this conversation: it is no longer "kept".
    func noteRemovedMemory(_ id: String) { mutateCurrent { $0.savedMemoryIds.removeAll { $0 == id } } }

    func setTopic(_ topic: String) {
        let t = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        mutateCurrent { if $0.topic.isEmpty { $0.topic = String(t.prefix(80)) } }
    }

    /// "Off the record" (memory v2, MEMORY_SPEC §5.6): History does not keep this conversation.
    /// What it already holds is deleted now, nothing more is written, and the record is gone when
    /// the conversation ends. The next conversation is kept again (never sticky).
    private(set) var offRecordId: UUID?

    func setOffRecord() {
        guard let id = currentId, offRecordId != id, let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[i].lines.removeAll()
        conversations[i].cards.removeAll()
        conversations[i].sources.removeAll()
        conversations[i].topic = ""
        offRecordId = id
        journal?.historyOffRecord(id)  // s1023 journal
        saveNow(deletion: true)
        onDeleted?([id])
        onOffRecord?(id)
    }

    func end(at: Date = Date()) {
        if let off = offRecordId, off == currentId {
            conversations.removeAll { $0.id == off }
            offRecordId = nil
        }
        mutateCurrent { $0.endedAt = at }
        if let ended = currentId { onEnded?(ended) }
        if let ended = currentId { journal?.historyEnded(ended, at: at) }  // s1023 journal
        currentId = nil
        // With retention Off nothing outlives the conversation.
        if retention.days == nil { conversations.removeAll() }
        scheduleSave()
    }

    // MARK: Deleting (P3 voice, P5 UI)

    /// Deletes one conversation from this phone. Returns how many saved notes it had (kept).
    @discardableResult
    func delete(_ id: UUID) -> Int {
        let kept = conversations.first { $0.id == id }?.savedMemoryIds.count ?? 0
        conversations.removeAll { $0.id == id }
        if currentId == id { currentId = nil }
        journal?.historyDeleted([id])  // s1023 journal
        saveNow(deletion: true)
        onDeleted?([id])
        onForgotten?([id])
        return kept
    }

    func deleteAll() {
        conversations.removeAll()
        currentId = nil
        journal?.historyDeleted(nil)  // s1023 journal
        // F2 review fix: Clear all removes the file and every kept-aside copy, even while writes are held.
        saveNow(clearAll: true)
        onDeleted?(nil)
        onForgotten?(nil)
    }

    /// Applies the retention setting (also on launch and when the setting changes).
    func purgeExpired(now: Date = Date()) {
        let before = Set(conversations.map(\.id))
        if let days = retention.days {
            let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
            conversations.removeAll { ($0.endedAt ?? $0.startedAt) < cutoff && $0.id != currentId }
            // F2 review fix: a kept-aside copy older than the retention window goes too.
            removeQuarantine(olderThan: cutoff)
        } else {
            conversations.removeAll { $0.id != currentId }
        }
        let removed = before.subtracting(conversations.map(\.id))
        // S1023 fix concurrency#0: nothing removed and retention not Off: the file already holds what is kept (a pending
        // coalesced save covers newer lines), so the launch, every conversation end and opening History no longer rewrite
        // all of it. `diskStale` keeps the rewrites that are still needed. Skeptic's should-fix: retention Off with nothing
        // left on disk has nothing to clear either, so a purge that changes nothing never touches the writer.
        if removed.isEmpty, !diskStale, retention.days != nil || !holdsFilesOnDisk { return }
        // Retention Off: nothing is kept, the kept-aside copies included (`saveNow` clears all).
        saveNow(clearAll: retention.days == nil, deletion: !removed.isEmpty)
        if !removed.isEmpty { onDeleted?(removed) }
    }

    /// Retention Off: history.json or a kept-aside copy is still on disk for a purge to clear. A stat and a directory
    /// listing on the caller's thread, never the writer.
    private var holdsFilesOnDisk: Bool {
        guard let fileURL else { return false }
        return FileManager.default.fileExists(atPath: fileURL.path)
            || !Self.quarantineCopies(in: fileURL.deletingLastPathComponent(), olderThan: nil).isEmpty
    }

    // MARK: Persistence

    private func mutateCurrent(_ change: (inout ConversationRecord) -> Void) {
        guard let id = currentId, id != offRecordId, let i = conversations.firstIndex(where: { $0.id == id }) else { return }
        change(&conversations[i])
        scheduleSave()
    }

    private func scheduleSave() {
        guard saveTask == nil else { return }
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            // `saveNow` cancelled this: it wrote the same records already.
            guard let self, !Task.isCancelled else { return }
            self.saveTask = nil
            self.saveInBackground()
        }
    }

    /// S1023 fix concurrency#0: the coalesced save. `conversations` is a value snapshot; the JSON encode and the atomic
    /// write run on `writer`, never on the main actor. Held writes stay held (F2-9: only a deletion `saveNow` may write
    /// then), and nothing to keep goes through `saveNow` (a removal, no encode).
    private func saveInBackground() {
        guard let fileURL, block == nil else { return }
        let keep = retention.days == nil ? [] : conversations
        if keep.isEmpty {
            saveNow()
            return
        }
        let ticket = writes.next()
        let writes = self.writes
        let probe = probeLog
        writer.async {
            guard writes.isLatest(ticket) else { return }   // a newer write was asked for: newest snapshot wins
            _ = Self.write(keep, to: fileURL, probe: probe)
        }
    }

    /// Encodes `keep` and writes it atomically (protected, excluded from backup). Runs on `writer` only: from the coalesced
    /// save (off the main thread) or inside `saveNow`'s `writer.sync`. True when written.
    nonisolated private static func write(_ keep: [ConversationRecord], to fileURL: URL, probe: ProbeLog?) -> Bool {
        let fm = FileManager.default
        do {
            var dir = fileURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                       attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? dir.setResourceValues(values)
            }
            let started = ProbeClock.monoNs()
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(keep)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            probe?.log("history_save", data: ["bytes": .int(data.count), "conversations": .int(keep.count),
                                              "ms": .double(ProbeClock.ms(from: started, to: ProbeClock.monoNs())),
                                              "main": .bool(Thread.isMainThread)])
            return true
        } catch {
            // Best effort: history is a convenience copy; a failed write never blocks the conversation.
            return false
        }
    }

    /// Writes the file now (or removes it when retention is Off / nothing is kept).
    ///
    /// F2 review fix: while writes are held (`block`), the wearer's deletions still win. `clearAll` (Clear all,
    /// Forget everything with History, retention Off) removes `history.json` and every `history.unreadable-*` copy
    /// whatever the block. With `.keptNothing` (the file was readable, only the copy of dropped records failed) a
    /// `deletion` save (Delete, Off the record, a retention purge that removed something) writes `keep`: the wearer's
    /// deletion beats keeping an original that still holds what they deleted; ordinary saves stay held. With
    /// `.readFailed` / `.unreadableKeptInPlace` the file holds history this run never loaded, so only `clearAll`
    /// touches it (what was deleted in memory was never written).
    ///
    /// S1023 fix concurrency#0: still synchronous, but every file change runs inside `writer.sync`, after any coalesced
    /// write already queued (which is dropped: newest wins). So a deletion is on disk when this returns, and no older
    /// background write can bring it back.
    func saveNow(clearAll: Bool = false, deletion: Bool = false) {
        saveTask?.cancel()
        saveTask = nil
        guard let fileURL else { return }
        writes.supersede()
        let fm = FileManager.default
        if clearAll {
            let gone = writer.sync { () -> Bool in
                try? fm.removeItem(at: fileURL)
                Self.removeQuarantine(in: fileURL.deletingLastPathComponent(), olderThan: nil)
                return !fm.fileExists(atPath: fileURL.path)
            }
            if gone { endBlock() }
            if retention.days == nil || conversations.isEmpty {
                if gone { diskStale = false }
                return
            }
        }
        if let block, !(block == .keptNothing && deletion) { return }
        let keep = retention.days == nil ? [] : conversations
        if keep.isEmpty {
            let gone = writer.sync { () -> Bool in
                try? fm.removeItem(at: fileURL)
                return !fm.fileExists(atPath: fileURL.path)
            }
            if gone {
                endBlock()
                diskStale = false
            }
            return
        }
        let probe = probeLog
        if writer.sync(execute: { Self.write(keep, to: fileURL, probe: probe) }) {
            endBlock()
            diskStale = false
        }
    }

    private func load() {
        guard let fileURL else { return }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            // F2 review fix: a file that EXISTS but cannot be read (a launch before first unlock: pre-warm or a
            // bluetooth-central relaunch; an I/O error) is not "no history": hold every write so the purge below
            // cannot delete it, and load again when protected data becomes available.
            if FileManager.default.fileExists(atPath: fileURL.path) {
                block = .readFailed
                loadIssue = "read_failed"
            }
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // Foundation patch F2-9: one bad record drops only itself; a file that is not readable at all is moved aside
        // (`history.unreadable-<ts>.json`) before anything is written, and never overwritten if it cannot be moved.
        let outcome = HistoryFileDecoding.decode(ConversationRecord.self, from: data, decoder: decoder)
        if outcome.keepOriginal {
            let kept = keepAside(fileURL, data: data, move: outcome.unreadable)
            loadIssue = (outcome.unreadable ? "unreadable" : "dropped:\(outcome.dropped)") + (kept.map { " kept:\($0)" } ?? "")
            if kept == nil { block = outcome.unreadable ? .unreadableKeptInPlace : .keptNothing }
        }
        if outcome.unreadable { return }
        var records = outcome.records
        // S1023 fix concurrency#0: what was dropped or closed below is written back by the launch purge.
        if outcome.keepOriginal || records.contains(where: { $0.endedAt == nil }) { diskStale = true }
        // A conversation left open by a crash is closed at its last line.
        for i in records.indices where records[i].endedAt == nil {
            records[i].endedAt = records[i].lines.last?.at ?? records[i].startedAt
        }
        conversations = records
    }

    /// F2 review fix: the `.readFailed` file is read again once protected data is available; its records join the ones
    /// this run already holds (this run's first), and writes resume.
    private func watchForProtectedData() {
        guard protectedDataObserver == nil else { return }
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.retryLoadAfterReadFailure() }
        }
    }

    /// Internal for tests (the host tests make the file unreadable, then readable again).
    func retryLoadAfterReadFailure() {
        guard block == .readFailed else { return }
        let current = conversations
        block = nil
        loadIssue = nil
        conversations = []
        load()
        if block == .readFailed {
            conversations = current
            return
        }
        let ids = Set(current.map(\.id))
        conversations = current + conversations.filter { !ids.contains($0.id) }
        if conversations.count > Self.maxConversations { conversations.removeLast(conversations.count - Self.maxConversations) }
        if let protectedDataObserver { NotificationCenter.default.removeObserver(protectedDataObserver) }
        protectedDataObserver = nil
        diskStale = true   // S1023 fix concurrency#0: this run's records join the file's at once, as before
        purgeExpired()
    }

    private func endBlock() {
        guard block != nil else { return }
        block = nil
        if let protectedDataObserver { NotificationCenter.default.removeObserver(protectedDataObserver) }
        protectedDataObserver = nil
    }

    /// F2 review fix: removes the kept-aside `history.unreadable-*.json` copies (all of them, or those stamped before
    /// `cutoff`; a name without a readable stamp falls back to the file's creation date). S1023 fix concurrency#0: on
    /// `writer`, in order with the writes. Skeptic's should-fix: only when such a copy is there (listed first, off the
    /// writer), so a purge with none to remove never waits for the writer.
    func removeQuarantine(olderThan cutoff: Date?) {
        guard let dir = fileURL?.deletingLastPathComponent(), !Self.quarantineCopies(in: dir, olderThan: cutoff).isEmpty else {
            return
        }
        writer.sync { Self.removeQuarantine(in: dir, olderThan: cutoff) }
    }

    /// The removal itself; runs on `writer` (never call it from outside a `writer` block).
    nonisolated private static func removeQuarantine(in dir: URL, olderThan cutoff: Date?) {
        for url in quarantineCopies(in: dir, olderThan: cutoff) { try? FileManager.default.removeItem(at: url) }
    }

    /// The kept-aside copies in `dir`: all of them, or those stamped before `cutoff`. It only lists and reads attributes,
    /// so it may run off the writer.
    nonisolated private static func quarantineCopies(in dir: URL, olderThan cutoff: Date?) -> [URL] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names.filter { HistoryFileDecoding.isQuarantineName($0) }.compactMap { name -> URL? in
            let url = dir.appendingPathComponent(name)
            guard let cutoff else { return url }
            var stamp = HistoryFileDecoding.quarantineDate(fromName: name)
            if stamp == nil, let attributes = try? fm.attributesOfItem(atPath: url.path) {
                stamp = attributes[.creationDate] as? Date
            }
            guard let stamp, stamp < cutoff else { return nil }
            return url
        }
    }

    /// F2-9: keeps the original bytes as `history.unreadable-<ts>.json` (moved when nothing loaded, copied when only
    /// some records were dropped). Returns the file name, or nil when nothing could be kept (saving is then blocked).
    /// S1023 fix concurrency#0: on `writer`, like every other change to the folder.
    private func keepAside(_ url: URL, data: Data, move: Bool) -> String? {
        writer.sync { () -> String? in
            let fm = FileManager.default
            var name = HistoryFileDecoding.quarantineName(at: Date())
            if fm.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent(name).path) {
                name = name.replacingOccurrences(of: ".json", with: "-\(UUID().uuidString.prefix(8)).json")
            }
            let target = url.deletingLastPathComponent().appendingPathComponent(name)
            do {
                if move {
                    try fm.moveItem(at: url, to: target)
                } else {
                    try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                }
                return name
            } catch {
                return nil
            }
        }
    }
}

/// S1023 fix concurrency#0: newest-snapshot-wins bookkeeping shared by the main actor, which asks for writes, and the
/// writer queue, which checks a ticket before it encodes. Every write request takes the next number; a queued
/// background write runs only while its number is still the latest, and `saveNow` supersedes them all.
private final class HistoryWriteTickets: @unchecked Sendable {
    private let lock = NSLock()
    private var latest = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        latest += 1
        return latest
    }

    func supersede() { _ = next() }

    func isLatest(_ ticket: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return ticket == latest
    }
}
