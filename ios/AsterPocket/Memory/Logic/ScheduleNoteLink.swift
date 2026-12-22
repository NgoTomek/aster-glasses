// Patch M5 latest-note link (docs/memory-import-m5/SPEC.md rev 2 §5.6; BUILD_PLAN P3, owner R).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). A port of `link_notes` / `note_value` in
// `docs/memory-import-m5/fixtures/reference_resolver.py` (T17 and the `note_values` cases replay it).
//
// When an `.autoLearned` note NEWER than the set (its `updatedAt`) carries a room or a time token and its subject words
// match an entry ("my seminar moved to 1.12" -> "Discrete Mathematics Seminar"), the entry is hedged with the note:
// the lens shows "1.12?", the schedule result carries the note's value, the week view offers "Update entry". Nothing
// asks: the hedge is already in use.
//
// Matching: subject S = the note's letter-only words minus `stopWords`; T = the words of the entry's title, short title
// and kind; score = |S ∩ T| / |S| >= 0.6 (a literal Jaccard cannot link the SPEC's own example). Only the best score
// wins; two DIFFERENT titles tied at the best score link nothing (never a guess). The newest matching note wins per
// entry. The resolver links on the fly from the notes it is given; `link` writes the same answer into
// `ScheduleEntry.latestNoteId` for the importer (P5: at import, at every auto-learner save, at unlock). Nothing logs.

import Foundation

enum ScheduleNoteLink {
    static let threshold = 0.6

    /// The reference's `NOTE_STOP`.
    static let stopWords: Set<String> = Set("""
        a am an and are at be been change changed changes class day end ends for from has have i in into instead is it \
        its lecture moved moving move my new next now of on our pm room s start starts that the this to today tomorrow \
        until was week will
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static let timeRegex = try? NSRegularExpression(
        pattern: #"(?<![\w.:])(\d{1,2}):(\d{2})(?!\d)|(?<![\w.:])(\d{1,2})(?:[.:](\d{2}))?\s?(am|pm)\b"#,
        options: [.caseInsensitive])
    private static let roomRegex = try? NSRegularExpression(
        pattern: #"(?<![\w.:])([A-Za-z]{1,2}-?\d{1,2}\.\d{1,3}|\d{1,2}\.\d{1,3})(?![\w.:])"#)

    // MARK: Values

    /// Room and time tokens of a note. Times first, so an am/pm or colon token is never read as a room.
    static func value(_ text: String, id: UUID? = nil) -> ScheduleNoteValue {
        var out = ScheduleNoteValue(id: id)
        let ns = text as NSString
        var rest = text
        if let m = timeRegex?.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
            func group(_ i: Int) -> String? {
                let r = m.range(at: i)
                return r.location == NSNotFound ? nil : ns.substring(with: r)
            }
            var h = 0, mi = 0
            if let hh = group(1), let mm = group(2) {
                h = Int(hh) ?? 99
                mi = Int(mm) ?? 99
            } else if let hh = group(3) {
                h = Int(hh) ?? 99
                mi = Int(group(4) ?? "0") ?? 99
                let suffix = (group(5) ?? "").lowercased()
                if suffix == "am" { h = h == 12 ? 0 : h } else { h = h == 12 ? h : h + 12 }
            }
            if h <= 23, mi <= 59 { out.time = String(format: "%02d:%02d", h, mi) }
            rest = ns.substring(to: m.range.location) + " " + ns.substring(from: m.range.location + m.range.length)
        }
        let restNS = rest as NSString
        if let r = roomRegex?.firstMatch(in: rest, range: NSRange(location: 0, length: restNS.length)) {
            out.room = restNS.substring(with: r.range(at: 1))
        }
        return out
    }

    /// The subject words of a note (letters only, stop words removed).
    static func subject(_ text: String) -> Set<String> {
        Set(ScheduleText.words(text, lettersOnly: true)).subtracting(stopWords)
    }

    /// Share of the note's subject words found in the entry's title, short title and kind.
    static func score(subject s: Set<String>, entry e: ScheduleEntry) -> Double {
        guard !s.isEmpty else { return 0 }
        let t = ScheduleText.tokens(e.title).union(ScheduleText.tokens(e.shortTitle)).union(ScheduleText.tokens(e.kind))
        return Double(s.intersection(t).count) / Double(s.count)
    }

    // MARK: Link

    /// Entry id -> the newest matching note's value (the reference's `link_notes`).
    static func links(entries: [ScheduleEntry], setUpdatedAt: Date, notes: [ScheduleNote]) -> [UUID: ScheduleNoteValue] {
        var best: [UUID: (at: Date, value: ScheduleNoteValue)] = [:]
        for note in notes where note.autoLearned && note.createdAt > setUpdatedAt {
            let value = value(note.text, id: note.id)
            guard !value.isEmpty else { continue }
            let s = subject(note.text)
            guard !s.isEmpty else { continue }
            let scored = entries.map { (score(subject: s, entry: $0), $0) }.filter { $0.0 >= threshold }
            guard let top = scored.map(\.0).max() else { continue }
            let winners = scored.filter { $0.0 == top }.map(\.1)
            let titles = Set(winners.map { $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            guard titles.count == 1 else { continue }   // ambiguous: two different titles tie
            for e in winners where best[e.id] == nil || note.createdAt > best[e.id]!.at {
                best[e.id] = (note.createdAt, value)
            }
        }
        return best.mapValues(\.value)
    }

    /// The same link written into the entries (`latestNoteId`, `check: note`; a stronger existing reason is kept).
    /// Review fix: an entry whose linked note no longer exists (forgotten, or no longer automatic) loses the link and
    /// its note hedge. `notes` must be every automatic note (the vault's relink passes them all).
    static func link(entries: [ScheduleEntry], setUpdatedAt: Date, notes: [ScheduleNote]) -> [ScheduleEntry] {
        let found = links(entries: entries, setUpdatedAt: setUpdatedAt, notes: notes)
        let live = Set(notes.filter(\.autoLearned).map(\.id))
        return entries.map { e in
            var out = e
            if let v = found[e.id], let id = v.id {
                out.latestNoteId = id
                if !out.check || out.checkReason == nil || out.checkReason == .note {
                    out.check = true
                    out.checkReason = .note
                }
            } else if let old = out.latestNoteId, !live.contains(old) {
                out.latestNoteId = nil
                if out.checkReason == .note {
                    out.check = false
                    out.checkReason = nil
                }
            }
            return out
        }
    }
}
