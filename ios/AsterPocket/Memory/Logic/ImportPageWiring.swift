// Patch M5 Step 6 (integrator): the pure glue between the packages (docs/memory-import-m5/BUILD_PLAN.md §4 step 1).
//
// - `MemoryDocumentSearch`: `recall scope: documents` over the import store (P5's documents and read text), for P3's
//   `MemoryConversation.documentSearch`. Text is already masked by P5; the engine masks the snippet again.
// - `ImportWeekMapping`: P3's `ScheduleResolver` -> P2's week grid (`MemoryWeekItem`) and `.ics` export
//   (`MemoryICSEvent`).
// Pure (Foundation only; compiled into AsterPocketTests). Nothing here logs.

import Foundation

enum MemoryDocumentSearch {
    /// Words that never decide a match ("what did that PDF say about the exam" -> "pdf", "exam").
    static let stopWords: Set<String> = ["a", "an", "and", "about", "at", "did", "do", "does", "for", "from", "in", "is",
                                         "it", "me", "my", "of", "on", "or", "say", "said", "that", "the", "this", "to",
                                         "what", "when", "where", "which", "who", "with", "document", "documents", "file",
                                         "photo", "picture", "screenshot", "saved", "save", "i", "you"]

    static func words(_ text: String) -> [String] {
        let lowered = text.lowercased()
        var out: [String] = []
        var current = ""
        for ch in lowered {
            if ch.isLetter || ch.isNumber { current.append(ch) } else if !current.isEmpty { out.append(current); current = "" }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    static func queryWords(_ query: String) -> [String] {
        var seen = Set<String>()
        return words(query).filter { $0.count >= 2 && !stopWords.contains($0) && seen.insert($0).inserted }
    }

    /// Documents whose title, kind, summary or read text hold at least half the query words (at least one), best first,
    /// then newest. Failed / unread documents match on their title only.
    static func hits(_ query: String, limit: Int, documents: [MemoryDocument],
                     text: (UUID) -> String?) -> [MemoryDocumentHit] {
        let q = queryWords(query)
        guard !q.isEmpty, limit > 0 else { return [] }
        let needed = max(1, (q.count + 1) / 2)
        var scored: [(hit: MemoryDocumentHit, score: Int)] = []
        for doc in documents {
            let body = text(doc.id) ?? ""
            let head = [doc.title, doc.kindGuess ?? "", doc.summary ?? ""].joined(separator: " ")
            let tokens = Set(words(head + " " + body))
            let matched = q.filter { w in tokens.contains(w) || tokens.contains { $0.hasPrefix(w) && w.count >= 4 } }
            guard matched.count >= needed else { continue }
            let snippet = Self.snippet(body, words: matched) ?? doc.summary ?? doc.title
            scored.append((MemoryDocumentHit(docId: doc.id, title: doc.title, kindGuess: doc.kindGuess,
                                             snippet: String(snippet.prefix(MemoryDocumentHit.snippetChars)),
                                             savedAt: doc.createdAt), matched.count))
        }
        scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.hit.savedAt > $1.hit.savedAt }
        return scored.prefix(limit).map(\.hit)
    }

    /// About `snippetChars` characters around the first matched word, on word boundaries; nil when none is in `text`.
    /// Crash fix (24 Oct): the match is found in `text` itself (case-insensitively) and counted in its own characters.
    /// Counted in `text.lowercased()` it could pass the end: a lowercase can hold more characters ("Ⓜ" + ZWJ + emoji is
    /// one character, but its lowercase "ⓜ" is not an emoji and splits off).
    static func snippet(_ text: String, words: [String]) -> String? {
        let first = words.compactMap { text.range(of: $0, options: .caseInsensitive) }.min { $0.lowerBound < $1.lowerBound }
        guard let range = first else { return nil }
        let offset = text.distance(from: text.startIndex, to: range.lowerBound)
        let chars = Array(text)
        let span = MemoryDocumentHit.snippetChars
        var start = max(0, offset - span / 3)
        while start > 0, !chars[start - 1].isWhitespace, offset - start < span / 2 { start -= 1 }
        let end = min(chars.count, start + span)
        var out = String(chars[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        out = out.replacingOccurrences(of: "\n", with: " ")
        return (start > 0 ? "\u{2026}" : "") + out + (end < chars.count ? "\u{2026}" : "")
    }
}

enum ImportWeekMapping {
    /// The set's week starting on `monday` (any instant on that Monday in the set's zone) as grid items. The set is
    /// resolved beside the active sets (so a week-only override changes the week it covers), and is treated as active
    /// itself when it is replaced (the grid shows what it held). Timetable occurrences of this set only.
    static func week(snapshot: ScheduleSnapshot, setId: UUID, monday: Date) -> [MemoryWeekItem] {
        guard let set = snapshot.sets.first(where: { $0.id == setId }) else { return [] }
        let zone = TimeZone(identifier: set.timezone) ?? .current
        var snap = snapshot
        if set.status != .active, let i = snap.sets.firstIndex(where: { $0.id == setId }) {
            snap.sets[i].status = .active
            // A replaced set's own entries only: the active set that replaced it would cover the same slots.
            snap.sets = snap.sets.filter { $0.id == setId || ($0.status == .active && ScheduleResolver.isOverride($0)) }
        }
        let resolver = ScheduleResolver(snapshot: snap, zone: zone)
        let day = LocalDay.of(monday, in: zone)
        return resolver.week(of: day).compactMap { o in
            guard !o.allDay, o.source == .timetable, let entryId = o.entryId, o.setId == setId else { return nil }
            return MemoryWeekItem(entryId: entryId, setId: setId, weekday: LocalDay.of(o.start, in: zone).isoWeekday,
                                  start: ScheduleClock.hhmm(o.start, in: zone), end: ScheduleClock.hhmm(o.end, in: zone),
                                  title: o.title, location: o.location, group: o.group, hedged: o.hedged,
                                  checkReason: o.checkReason)
        }
    }

    /// P2's "Valid to" cleared comes back as `validTo == nil`, `validToSource == .cap`: the store keeps the 16-week cap
    /// (SPEC §2.4), counted from the import day in the set's zone, as at import (`ImportScheduleBuilder`).
    static func cappedIfOpen(_ set: ScheduleSet) -> ScheduleSet {
        guard set.validTo == nil, set.validToSource == .cap else { return set }
        var out = set
        let zone = TimeZone(identifier: set.timezone) ?? .current
        out.validTo = LocalDay.of(set.createdAt, in: zone).adding(days: ScheduleSet.openEndedWeeks * 7).iso
        return out
    }

    /// Timetable occurrences of the active sets from `start` for `weeks` weeks (phone zone), for the `.ics` export.
    static func exportEvents(snapshot: ScheduleSnapshot, start: Date, weeks: Int, zone: TimeZone = .current) -> [MemoryICSEvent] {
        let resolver = ScheduleResolver(snapshot: snapshot, zone: zone)
        let end = start.addingTimeInterval(Double(weeks) * 7 * 86_400)
        return resolver.occurrences(from: start, to: end).compactMap { o in
            guard !o.allDay, o.source == .timetable, let entryId = o.entryId else { return nil }
            return MemoryICSEvent(uid: "\(entryId.uuidString.lowercased())-\(Int(o.start.timeIntervalSince1970))@aster",
                                  start: o.start, end: o.end, title: o.title, location: o.location, hedged: o.hedged)
        }
    }
}
