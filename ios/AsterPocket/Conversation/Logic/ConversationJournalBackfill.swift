// s1023 journal J3 (docs/s1023/journal-design.md §8 and critique C10): the one-time backfill's pure mapping. The
// wearer's earlier conversations exist on the phone only in the encrypted archive (and the newest in History);
// on the first launch of the journal build the app decrypts them in RAM (it already does, `MemoryTranscriptArchive`)
// and writes them once as `source: "archive"` journal files, so they become readable on a Mac.
//
// - One file per conversation, sorted by start: the header (the backfilling build, `backfilled`, the run it ran in;
//   the original run is unknown), the lines, the cards and sources from History when History still has the same id,
//   then `end` (`endedAt`, else the last line).
// - Archive lines the wearer forgot (`forgottenBy`) are skipped and counted; private lines read `[private]`, and so do
//   Aster's lines after one until the next wearer line and, as live, Aster's lines in the window around one: after it
//   even past the next wearer line (a split turn), and before it (a late transcript is stored after Aster's echo)
//   (S1023 fix privacy#3). Lookup lines (history's `aside`) are skipped and counted too: they are not speech.
// - Conversations only in History are `source: "history"`. With the archive open, History is merged into the same
//   pass, so a forgotten line never comes back through History (its lines are matched against the forgotten notes'
//   hashed shapes, the archive's own rule).
// - s1023 review (the history track's R2 turn rule): a forgotten wearer line takes its turn with it (Aster's echo of
//   the detail, and the History cards shown in that turn); archive lines and card summaries are matched against the
//   forgotten shapes too; the topic is dropped when it is private or forgotten; and a conversation History still holds
//   gets a file even when every line was forgotten (else the Mac would render History's own copy, which keeps them).
// - Skipped: archive off-the-record ids, the current History conversation, ids already journaled, ids deleted or taken
//   off the record (critique C10), ids a resumed pass already wrote.
// PURE (Foundation only; compiled into AsterPocketTests). Masking as everywhere: `JournalMasking`.

import Foundation

enum JournalBackfill {
    /// A History conversation as plain values (the app glue maps `ConversationRecord`; this file never sees it).
    struct HistoryConversation: Sendable, Equatable {
        struct Line: Sendable, Equatable {
            var you: Bool
            var text: String
            var at: Date
            var addressed: Bool?
        }

        struct Card: Sendable, Equatable {
            var kind: String
            var summary: String
            var sent: Bool
            var at: Date
        }

        var id: UUID
        var startedAt: Date
        var endedAt: Date?
        var topic: String
        var lines: [Line] = []
        var cards: [Card] = []
        var sources: [JournalLink] = []
    }

    struct Source: Sendable {
        /// The archive's conversations; nil when the archive cannot open in this configuration (memory or the vault off).
        var archive: [MemoryTranscript]?
        var archiveOffRecord: [UUID] = []
        /// `MemoryTranscriptArchive.forgottenShapes`: hashed content words of forgotten notes.
        var forgottenShapes: [[String]] = []
        var history: [HistoryConversation] = []
        var currentId: UUID?
    }

    struct Line: Sendable, Equatable {
        var you: Bool
        var text: String
        var at: Date
        var addressed: Bool?
        var isPrivate: Bool
    }

    struct Planned: Sendable, Equatable {
        var id: UUID
        var started: Date
        var ended: Date?
        /// "archive" or "history".
        var source: String
        var topic: String
        var lines: [Line]
        var cards: [HistoryConversation.Card]
        var links: [JournalLink]
    }

    /// Counts only (`journal_backfill`).
    struct Counts: Sendable, Equatable {
        var archive = false
        var conversations = 0
        var lines = 0
        var cards = 0
        var skippedForgotten = 0
        /// Archived lookup lines (history's `aside`), never written as speech.
        var skippedLookups = 0
        var privateLines = 0
        var existing = 0
        var offRecord = 0
        var deleted = 0
        var current = 0
        var alreadyDone = 0
        var historyOnly = 0
        var written = 0
        var skippedDuringPass = 0
        var failed = 0

        func logFields(phase: String, ms: Double?) -> JournalFields {
            var f: JournalFields = [
                "phase": .string(phase), "source": .string(archive ? "archive" : "history"),
                "conversations": .int(conversations), "lines": .int(lines), "cards": .int(cards),
                "skipped_forgotten": .int(skippedForgotten), "skipped_lookups": .int(skippedLookups),
                "private": .int(privateLines), "existing": .int(existing),
                "off_record": .int(offRecord), "deleted": .int(deleted), "current": .int(current),
                "already_done": .int(alreadyDone), "history_only": .int(historyOnly),
            ]
            if phase == "done" {
                f["written"] = .int(written)
                f["skipped_during_pass"] = .int(skippedDuringPass)
                f["failed"] = .int(failed)
            }
            if let ms { f["ms"] = .int(Int(ms.rounded())) }
            return f
        }
    }

    struct Plan: Sendable, Equatable {
        var conversations: [Planned] = []
        var counts = Counts()
    }

    /// What to write, oldest first. `skip`: ids deleted or taken off the record (live, or remembered across launches);
    /// `existing`: ids that already have a journal file; `done`: ids a previous (interrupted) pass wrote.
    static func plan(_ source: Source, skip: Set<UUID>, existing: Set<UUID>, done: Set<UUID>) -> Plan {
        var plan = Plan()
        plan.counts.archive = source.archive != nil
        let archiveOff = Set(source.archiveOffRecord)
        let historyById = Dictionary(source.history.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<UUID>()

        func admit(_ id: UUID) -> Bool {
            if id == source.currentId { plan.counts.current += 1; return false }
            if skip.contains(id) { plan.counts.deleted += 1; return false }
            if archiveOff.contains(id) { plan.counts.offRecord += 1; return false }
            if existing.contains(id) { plan.counts.existing += 1; return false }
            if done.contains(id) { plan.counts.alreadyDone += 1; return false }
            return true
        }

        let shapes = source.forgottenShapes
        for transcript in source.archive ?? [] {
            guard seen.insert(transcript.id).inserted, admit(transcript.id) else { continue }
            var turns = TurnFilter()
            for line in transcript.lines.sorted(by: { $0.at < $1.at }) {
                // s1023 merge: history's lookup lines (`aside` ask / result, speaker aster) are not speech; a live
                // journal has the calls and results as `tool` / `result` records.
                if line.aside != nil {
                    plan.counts.skippedLookups += 1
                    continue
                }
                let forgotten = line.isForgotten || MemoryExtraction.matchesForgotten(line.text, shapes: shapes)
                turns.add(you: line.speaker == .you, text: line.text, at: line.at, addressed: line.speaker == .you ? true : nil,
                          forgotten: forgotten, markedPrivate: line.isPrivate == true)
            }
            let history = historyById[transcript.id]
            let cards = turns.cards(history?.cards ?? [], shapes: shapes)
            plan.counts.skippedForgotten += turns.skipped
            plan.counts.privateLines += turns.privateCount
            // Nothing left to read (every line forgotten): no file, unless History still holds the conversation (the Mac
            // would render History's own copy instead).
            let historyHolds = history.map { !$0.lines.isEmpty || !$0.cards.isEmpty } ?? false
            guard !turns.lines.isEmpty || !cards.isEmpty || historyHolds else { continue }
            plan.counts.lines += turns.lines.count
            plan.counts.cards += cards.count
            plan.conversations.append(Planned(id: transcript.id, started: transcript.startedAt,
                                              ended: transcript.endedAt ?? history?.endedAt, source: "archive",
                                              topic: turns.safeTopic(history?.topic ?? "", shapes: shapes),
                                              lines: turns.lines, cards: cards,
                                              links: Self.links(history?.sources ?? [], shapes: shapes)))
        }

        for conversation in source.history {
            guard seen.insert(conversation.id).inserted, admit(conversation.id) else { continue }
            var turns = TurnFilter()
            for line in conversation.lines.sorted(by: { $0.at < $1.at }) {
                // With the archive open, a History line that grounds a forgotten note stays out, and its turn with it
                // (its archive copy is marked forgotten; History keeps the words by design).
                turns.add(you: line.you, text: line.text, at: line.at, addressed: line.you ? line.addressed : nil,
                          forgotten: MemoryExtraction.matchesForgotten(line.text, shapes: shapes), markedPrivate: false)
            }
            let cards = turns.cards(conversation.cards, shapes: shapes)
            plan.counts.skippedForgotten += turns.skipped
            plan.counts.privateLines += turns.privateCount
            // A conversation whose every line was forgotten still gets a file (see above).
            guard !turns.lines.isEmpty || !cards.isEmpty || turns.skipped > 0 else { continue }
            plan.counts.lines += turns.lines.count
            plan.counts.cards += cards.count
            plan.counts.historyOnly += 1
            plan.conversations.append(Planned(id: conversation.id, started: conversation.startedAt, ended: conversation.endedAt,
                                              source: "history", topic: turns.safeTopic(conversation.topic, shapes: shapes),
                                              lines: turns.lines, cards: cards,
                                              links: Self.links(conversation.sources, shapes: shapes)))
        }
        plan.conversations.sort { $0.started < $1.started }
        plan.counts.conversations = plan.conversations.count
        return plan
    }

    /// s1023 review: one conversation's spoken lines through the turn rule (the history track's R2, as
    /// `RecentContextPolicy.archiveTurns`), in time order. A wearer line starts a turn; a forgotten one takes every line
    /// of its turn with it, so Aster's echo of the detail never stays alone. The texts left out as forgotten or written
    /// as private are kept for the topic check.
    struct TurnFilter {
        private var tracker = JournalPrivacyTracker()
        private(set) var lines: [Line] = []
        private(set) var skipped = 0
        private(set) var privateCount = 0
        /// Texts the file leaves out as forgotten or writes as `[private]`: the topic never repeats one.
        private(set) var hidden: [String] = []
        /// Each forgotten turn's time span (from its wearer line to the next one): History's cards shown in it go too.
        private(set) var forgottenSpans: [(start: Date, end: Date?)] = []
        private var forgottenTurn = false
        /// S1023 fix privacy#3: the turn's wearer line was private, so Aster's lines in it are `[private]` too (every stored
        /// wearer line starts a turn: the backfill cannot tell a late one, see `privatiseAsterLines`).
        private var privateTurn = false
        /// S1023 fix privacy#3 (review): when the last private wearer line was stored, a forgotten one too. As live
        /// (`JournalPrivacyTracker.asterLine`), an Aster line within the window after it is `[private]` even when a clear
        /// wearer line came in between, e.g. a split turn: "remember privately that I'm seeing a lawyer", "on Monday",
        /// then Aster's echo (over-marking is the safe side).
        private var lastPrivateAt: Date?

        mutating func add(you: Bool, text: String, at: Date, addressed: Bool?, forgotten: Bool, markedPrivate: Bool) {
            if you {
                if forgottenTurn, let last = forgottenSpans.indices.last { forgottenSpans[last].end = at }
                forgottenTurn = forgotten
                if forgotten { forgottenSpans.append((at, nil)) }
            }
            // Every wearer line passes the tracker, a forgotten one too (a bare "remember something privately" carries on).
            let isPrivate: Bool
            if you {
                isPrivate = tracker.wearerLine(text, at: at) || markedPrivate
                privateTurn = isPrivate
                if isPrivate {
                    lastPrivateAt = at
                    privatiseAsterLines(around: at)
                }
            } else {
                isPrivate = privateTurn || markedPrivate || followsPrivateLine(at)
            }
            guard !forgotten, !forgottenTurn else {
                skipped += 1
                hidden.append(text)
                return
            }
            if isPrivate {
                privateCount += 1
                hidden.append(text)
            }
            lines.append(Line(you: you, text: text, at: at, addressed: addressed, isPrivate: isPrivate))
        }

        /// Within the window after the last private wearer line (lines come in time order).
        private func followsPrivateLine(_ at: Date) -> Bool {
            guard let last = lastPrivateAt else { return false }
            return at.timeIntervalSince(last) <= JournalPrivacyTracker.window
        }

        /// S1023 fix privacy#3 (review): Aster's transcript often lands before the wearer's, so a private line can be
        /// stored after Aster's echo of it. As the live store does in place, the private line makes the Aster lines
        /// already planned in its window `[private]` (over-marking is the safe side).
        private mutating func privatiseAsterLines(around at: Date) {
            for i in lines.indices where !lines[i].you && !lines[i].isPrivate
                && abs(lines[i].at.timeIntervalSince(at)) <= JournalPrivacyTracker.window {
                lines[i].isPrivate = true
                privateCount += 1
                hidden.append(lines[i].text)
            }
        }

        /// History's cards without those shown in a forgotten turn or matching a forgotten note (their summaries join
        /// the topic check).
        mutating func cards(_ cards: [HistoryConversation.Card], shapes: [[String]]) -> [HistoryConversation.Card] {
            cards.filter { card in
                let inTurn = forgottenSpans.contains { card.at >= $0.start && ($0.end.map { card.at < $0 } ?? true) }
                guard inTurn || MemoryExtraction.matchesForgotten(card.summary, shapes: shapes) else { return true }
                skipped += 1
                hidden.append(card.summary)
                return false
            }
        }

        /// History's topic (its first addressed line, or a card title), or "" when it asks for privacy, matches a
        /// forgotten note, or repeats the start of a text this file leaves out or writes as `[private]`.
        func safeTopic(_ topic: String, shapes: [[String]]) -> String {
            let t = topic.trimmingCharacters(in: .whitespacesAndNewlines)
            var check = JournalPrivacyTracker()
            guard !t.isEmpty, !check.wearerLine(t, at: .distantPast), !MemoryExtraction.matchesForgotten(t, shapes: shapes) else {
                return ""
            }
            let key = VoiceCommandParser.normalise(t)
            guard !key.isEmpty, !hidden.contains(where: { VoiceCommandParser.normalise($0).hasPrefix(key) }) else { return "" }
            return t
        }
    }

    /// History's source links without those whose title matches a forgotten note.
    static func links(_ links: [JournalLink], shapes: [[String]]) -> [JournalLink] {
        links.filter { !MemoryExtraction.matchesForgotten($0.title, shapes: shapes) }
    }

    /// The records of one planned conversation, each with its own time (the store numbers them).
    static func records(_ p: Planned, context: JournalHeaderContext, backfilledAt: Date, backfillRun: String?,
                        sealed: [String]) -> [(fields: JournalFields, at: Date)] {
        var out: [(fields: JournalFields, at: Date)] = []
        out.append((JournalRecord.header(conversation: p.id, started: p.started, source: p.source, run: nil,
                                         build: context.build, device: context.device, settings: [:], topic: p.topic,
                                         backfilled: backfilledAt, backfillRun: backfillRun, sealed: sealed), p.started))
        var body: [(fields: JournalFields, at: Date, order: Int)] = []
        for (i, line) in p.lines.enumerated() {
            let fields: JournalFields
            if line.you {
                fields = JournalRecord.you(text: line.text, item: nil, addressed: line.addressed, late: false, sideTalk: false,
                                           kind: line.isPrivate ? .privateLine : .clear, sealed: sealed)
            } else {
                fields = JournalRecord.aster(text: line.text, response: nil, textOnly: false, isPrivate: line.isPrivate,
                                             sealed: sealed)
            }
            body.append((fields, line.at, i))
        }
        for (i, card) in p.cards.enumerated() {
            body.append((JournalRecord.card(kind: card.kind, summary: card.summary, sent: card.sent, sealed: sealed), card.at,
                         p.lines.count + i))
        }
        body.sort { $0.at != $1.at ? $0.at < $1.at : $0.order < $1.order }
        out.append(contentsOf: body.map { ($0.fields, $0.at) })
        let last = body.last?.at ?? p.started
        if !p.links.isEmpty {
            out.append((JournalRecord.sources(p.links.map { ($0.title, $0.url) }, sealed: sealed), last))
        }
        let ended = max(p.ended ?? last, last)
        out.append((JournalRecord.end(records: out.count, dropped: 0), ended))
        return out
    }
}
