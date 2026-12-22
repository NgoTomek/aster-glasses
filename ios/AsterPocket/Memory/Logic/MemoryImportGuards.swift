// Patch M5 phone acceptance (docs/memory-import-m5/SPEC.md rev 2 §4.5) and the read -> schedule step (§2.4, §4.6).
// Owner P5. Pure (Foundation), compiled into AsterPocketTests.
//
// An entry is kept when both readers agree, or when it was read once AND is grounded in the phone's accurate OCR text
// (start and end appear as time tokens and the title passes `MemoryGrounding.check` at 0.8). Then:
// - `time_printed == false` -> `check: notPrinted`, whatever the readers agree (agreement is not correctness);
// - single-read and grounded -> `check: single`;
// - a title or room disagreement: the OCR-grounded candidate wins; neither grounded -> the first reader's version,
//   `check: single`;
// - dropped: single-read and ungrounded (counts only are logged); over 30 % dropped -> "Some classes couldn't be read".
// A `check` is a hedge ("12:00?"), never a question: the entry is used at once.
// Facts: grounded against the OCR text and the text parts at 0.8, numbers exact (`MemoryGrounding`).
// Nothing here logs text.

import Foundation

// MARK: - Entry acceptance (T4)

struct ImportGuardOutcome: Equatable, Sendable {
    var kept: [ScheduleEntry]
    var dropped: Int
    var total: Int

    var dropRate: Double { total == 0 ? 0 : Double(dropped) / Double(total) }
    /// "Some classes couldn't be read · Re-read".
    var tooManyDropped: Bool { dropRate > MemoryImportGuards.maxDropRate }
}

enum MemoryImportGuards {
    static let maxDropRate = 0.30
    static let titleShare = 0.80

    /// SPEC §4.5. `ocrText` is the phone's accurate OCR (plus any text layer); empty when there is none.
    static func accept(_ entries: [ImportReadEntry], ocrText: String) -> ImportGuardOutcome {
        let times = timeTokens(in: ocrText)
        var kept: [ScheduleEntry] = []
        var dropped = 0
        for entry in entries {
            let both = entry.agreement == .both
            let titleCandidates = [entry.title] + (entry.alternatives ?? []).compactMap(\.title)
            let groundedTitle = titleCandidates.first { titleGrounded($0, ocrText: ocrText) }
            let timeOK = times.contains(entry.start) && times.contains(entry.end)
            if !both, !(timeOK && groundedTitle != nil) {
                dropped += 1
                continue
            }
            var check = false
            var reason: CheckReason?
            var title = entry.title
            var location = entry.location
            if !entry.timePrinted {
                check = true
                reason = .notPrinted
            }
            if !both {
                check = true
                reason = reason ?? .single
                title = groundedTitle ?? entry.title
            } else if let alternatives = entry.alternatives, !alternatives.isEmpty {
                // Title or room disagreement between the readers.
                if let groundedTitle {
                    title = groundedTitle
                } else if alternatives.contains(where: { $0.title != nil && $0.title != entry.title }) {
                    check = true
                    reason = reason ?? .single
                }
                let rooms = [entry.location] + alternatives.map(\.location)
                let roomCandidates = rooms.compactMap { $0 }.filter { !$0.isEmpty }
                if Set(roomCandidates).count > 1 {
                    if let grounded = roomCandidates.first(where: { roomGrounded($0, ocrText: ocrText) }) {
                        location = grounded
                    } else {
                        check = true
                        reason = reason ?? .single
                    }
                }
            }
            var weeks: [ClosedRange<Int>]?
            if let text = entry.weeks, !text.isEmpty {
                weeks = ImportWeeks.parse(text)
                if weeks == nil {
                    check = true
                    reason = reason ?? .weeks
                }
            }
            // Review fix: the server's own `check` (weeks it could not normalise, a bad date range, a cycle/parity
            // clash) and a slot label the cycle does not name hedge the entry; the printed weeks text is kept.
            switch entry.serverCheck {
            case "weeks"?:
                check = true
                reason = reason ?? .weeks
            case "cycle"?:
                check = true
                reason = reason ?? .cycle
            default:
                break
            }
            let printedWeeks = entry.weeksText.flatMap { $0.isEmpty ? nil : $0 } ?? entry.weeks
            kept.append(ScheduleEntry(
                id: UUID(), weekday: entry.weekday, start: entry.start, end: entry.end, title: title,
                shortTitle: entry.shortTitle, kind: entry.kind, location: location, notes: entry.notes, group: entry.group,
                weeks: weeks, weeksText: printedWeeks, cycleSlot: entry.cycleSlot, dateRanges: entry.dateRanges,
                dates: entry.dates, timePrinted: entry.timePrinted, check: check, checkReason: reason, latestNoteId: nil,
                edited: false, agreement: entry.agreement))
        }
        return ImportGuardOutcome(kept: kept, dropped: dropped, total: entries.count)
    }

    static func titleGrounded(_ title: String, ocrText: String) -> Bool {
        guard !ocrText.isEmpty else { return false }
        return MemoryGrounding.check(fact: title, sources: [ocrText], share: titleShare).grounded
    }

    /// A room is grounded when its exact text (case and spacing folded) appears in the OCR text.
    static func roomGrounded(_ room: String, ocrText: String) -> Bool {
        let fold: (String) -> String = { $0.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let r = fold(room)
        return !r.isEmpty && fold(ocrText).contains(r)
    }

    // MARK: Time tokens ("9:00", "09:00", "9am", "9.00", "9:05", "1.30pm")

    private static let clockRegex = try! NSRegularExpression(
        pattern: #"(?<![0-9])([0-2]?[0-9])[:.]([0-5][0-9])\s?(am|pm|a\.m\.|p\.m\.)?(?![0-9])"#, options: [.caseInsensitive])
    private static let hourRegex = try! NSRegularExpression(
        pattern: #"(?<![0-9:.])(1[0-2]|0?[1-9])\s?(am|pm|a\.m\.|p\.m\.)(?![a-z])"#, options: [.caseInsensitive])

    /// Every time the text shows, as "HH:MM". A clock time without am/pm under 13 also counts as its pm twin
    /// ("1:30" may be 13:30 on a grid).
    static func timeTokens(in text: String) -> Set<String> {
        var out = Set<String>()
        let normalised = ImportOCRText.normaliseDigits(text)
        let ns = normalised as NSString
        let full = NSRange(location: 0, length: ns.length)
        for m in clockRegex.matches(in: normalised, range: full) {
            guard let h = Int(ns.substring(with: m.range(at: 1))), let min = Int(ns.substring(with: m.range(at: 2))), h <= 24 else { continue }
            let suffix = m.range(at: 3).location == NSNotFound ? nil : ns.substring(with: m.range(at: 3)).lowercased()
            for value in hours(h, suffix: suffix) where value * 60 + min <= 24 * 60 { out.insert(ImportTime.format(value * 60 + min)) }
        }
        for m in hourRegex.matches(in: normalised, range: full) {
            guard let h = Int(ns.substring(with: m.range(at: 1))) else { continue }
            let suffix = ns.substring(with: m.range(at: 2)).lowercased()
            for value in hours(h, suffix: suffix) { out.insert(ImportTime.format(value * 60)) }
        }
        return out
    }

    static func timeTokenCount(in text: String) -> Int {
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        return clockRegex.numberOfMatches(in: text, range: full) + hourRegex.numberOfMatches(in: text, range: full)
    }

    private static func hours(_ h: Int, suffix: String?) -> [Int] {
        switch suffix?.first {
        case "a"?: return [h == 12 ? 0 : h]
        case "p"?: return [h == 12 ? 12 : h + 12]
        default: return h >= 1 && h <= 11 ? [h, h + 12] : [h]
        }
    }

    // MARK: Facts (SPEC §4.5 "Facts")

    /// Facts kept for saving: grounded in the OCR text or the text parts at 0.8 with every number exact.
    static func acceptFacts(_ facts: [ImportReadFact], sources: [String]) -> [ImportReadFact] {
        let usable = sources.filter { !$0.isEmpty }
        guard !usable.isEmpty else { return [] }
        return facts.filter { fact in
            let verdict = MemoryGrounding.check(fact: fact.text, sources: usable)
            return verdict.grounded && verdict.hardRuleOK
        }
    }

    /// The documents of a job whose own text grounds `fact` (review fix: per-document attribution). Empty or 2+ =
    /// no single owner.
    static func factOwners(_ fact: ImportReadFact, documents: [(id: UUID, text: String)]) -> [UUID] {
        documents.filter { doc in
            guard !doc.text.isEmpty else { return false }
            let verdict = MemoryGrounding.check(fact: fact.text, sources: [doc.text])
            return verdict.grounded && verdict.hardRuleOK
        }.map(\.id)
    }

    /// `quality == unreadable`, or no OCR words and nothing extracted -> `unreadable`.
    static func isUnreadable(quality: String, ocrText: String, facts: Int, entries: Int) -> Bool {
        if quality == "unreadable" { return true }
        let words = ocrText.split { $0.isWhitespace }.count
        return words == 0 && facts == 0 && entries == 0
    }
}

// MARK: - Read -> schedule set (SPEC §2.4, §4.6 rule 5)

enum ImportScheduleBuilder {
    /// A set from one read. Open-ended sets end 16 weeks after import (`validToSource: cap`); unanchored weeks and
    /// unanchored cycles hedge their entries; a single-day source (`weekly_pattern: false`) becomes dated entries.
    /// A single-day source (`weekly_pattern: false`) is turned into dated entries by the merge (SPEC §4.6 rule 5; P3's
    /// `ScheduleMerge`, or `ImportScheduleFallback`), never here.
    static func set(from read: ImportReadSchedule, kept: [ScheduleEntry], setId: UUID, documentId: UUID, origin: String,
                    requestTimezone: String, importedAt: Date) -> (set: ScheduleSet, entries: [ScheduleEntry]) {
        let zone = read.timezone ?? requestTimezone
        let calendar = ImportDates.calendar(zone)
        let today = ImportDates.string(importedAt, in: calendar)
        var validTo = read.validTo
        var source: ValidToSource = .printed
        if validTo == nil {
            validTo = ImportDates.addDays(today, ScheduleSet.openEndedWeeks * 7, in: calendar)
            source = .cap
        }
        let anchored = read.week1Monday != nil
        var entries = kept
        for i in entries.indices {
            // Printed weeks the server already turned into dates or a parity slot are not "weeks" hedges.
            let printedOnly = entries[i].weeksText?.isEmpty == false && entries[i].dateRanges == nil && entries[i].cycleSlot == nil
            if !anchored, entries[i].weeks != nil || printedOnly {
                if !entries[i].check { entries[i].checkReason = .weeks }
                entries[i].check = true
            }
            if read.cycle != nil, read.cycle?.anchorMonday == nil, entries[i].cycleSlot != nil {
                if !entries[i].check { entries[i].checkReason = .cycle }
                entries[i].check = true
            }
        }
        let set = ScheduleSet(
            id: setId, label: read.label, kind: read.kind == .unknown ? .other : read.kind, timezone: zone,
            validFrom: read.validFrom ?? (read.weeklyPattern ? today : nil), validTo: validTo, validToSource: source,
            week1Monday: read.week1Monday, anchored: anchored, cycle: read.cycle, exceptDates: read.exceptDates,
            hasParallel: read.hasParallel, hiddenGroups: [], documentIds: [documentId], importOrigin: origin, status: .active,
            replacedBy: nil, replacedAt: nil, weekdayCoverage: coverage(entries, calendar: calendar), truncated: read.truncated,
            createdAt: importedAt, updatedAt: importedAt, version: 1)
        return (set, entries)
    }

    /// ISO weekdays the entries cover (dated entries count by their dates' weekdays).
    static func coverage(_ entries: [ScheduleEntry], calendar: Calendar) -> [Int] {
        var days = Set(entries.compactMap(\.weekday))
        for e in entries {
            for d in e.dates ?? [] { if let date = ImportDates.date(d, in: calendar) { days.insert(ImportDates.isoWeekday(date, in: calendar)) } }
        }
        return days.sorted()
    }

    /// The date with this weekday nearest to `date` (-3…+3 days).
    static func nearestDate(weekday: Int, to date: Date, calendar: Calendar) -> String {
        let today = ImportDates.isoWeekday(date, in: calendar)
        var delta = weekday - today
        if delta > 3 { delta -= 7 }
        if delta < -3 { delta += 7 }
        let moved = calendar.date(byAdding: .day, value: delta, to: date) ?? date
        return ImportDates.string(moved, in: calendar)
    }
}

// MARK: - Schedule apply seam (P3's `ScheduleMerge.apply`, wired by the integrator)

/// One read's set as it reaches the merge.
struct ImportScheduleIncoming: Sendable {
    var set: ScheduleSet
    var entries: [ScheduleEntry]
    /// The set of the job (and of jobs joined within 10 minutes): union into it when it exists.
    var jobSetId: UUID
    /// The reader's `replaces_ref`, resolved to a set id.
    var replacesSetId: UUID?
    var weeklyPattern: Bool
    var importedAt: Date
}

/// What the merge wants written. `entries[setId]` present = that set's entries are replaced; absent = set row only.
struct ImportScheduleWrite: Sendable {
    var sets: [ScheduleSet] = []
    var entries: [UUID: [ScheduleEntry]] = [:]
}

typealias ImportScheduleApplier = @MainActor (ScheduleSnapshot, ImportScheduleIncoming) -> ImportScheduleWrite

/// Used until the integrator wires P3's `ScheduleMerge.apply`: one job one set (union of split requests and joined
/// jobs, identical `(weekday, start, end, title)` deduplicated); an explicit `replaces_ref` with a weekday-coverage
/// superset replaces the old set (kept 30 days under "Replaced"). Everything else coexists.
enum ImportScheduleFallback {
    @MainActor
    static func apply(_ snapshot: ScheduleSnapshot, _ incoming: ImportScheduleIncoming) -> ImportScheduleWrite {
        var incoming = incoming
        if !incoming.weeklyPattern {
            // A one-day screenshot: that date only, never a weekly pattern (SPEC §4.6 rule 5).
            let calendar = ImportDates.calendar(incoming.set.timezone)
            for i in incoming.entries.indices where incoming.entries[i].dates == nil && incoming.entries[i].dateRanges == nil {
                guard let weekday = incoming.entries[i].weekday else { continue }
                incoming.entries[i].dates = [ImportScheduleBuilder.nearestDate(weekday: weekday, to: incoming.importedAt, calendar: calendar)]
                incoming.entries[i].weekday = nil
                incoming.entries[i].weeks = nil
                incoming.entries[i].weeksText = nil
            }
            incoming.set.weekdayCoverage = ImportScheduleBuilder.coverage(incoming.entries, calendar: calendar)
        }
        var write = ImportScheduleWrite()
        if let existing = snapshot.sets.first(where: { $0.id == incoming.jobSetId }) {
            var merged = existing
            let old = snapshot.entries[existing.id] ?? []
            let union = unionEntries(old, incoming.entries)
            merged.documentIds = Array(Set(existing.documentIds + incoming.set.documentIds)).sorted { $0.uuidString < $1.uuidString }
            merged.weekdayCoverage = Array(Set(existing.weekdayCoverage + incoming.set.weekdayCoverage)).sorted()
            merged.truncated = existing.truncated || incoming.set.truncated
            merged.hasParallel = existing.hasParallel || incoming.set.hasParallel
            merged.validFrom = minDate(existing.validFrom, incoming.set.validFrom)
            if existing.validToSource == .cap || incoming.set.validToSource != .cap {
                merged.validTo = maxDate(existing.validTo, incoming.set.validTo)
                merged.validToSource = incoming.set.validToSource == .cap ? existing.validToSource : incoming.set.validToSource
            }
            merged.week1Monday = existing.week1Monday ?? incoming.set.week1Monday
            merged.anchored = merged.week1Monday != nil
            write.sets.append(merged)
            write.entries[merged.id] = union
            return write
        }
        // `ImportScheduleBuilder` already gave the set the job's id.
        let fresh = incoming.set
        write.sets.append(fresh)
        write.entries[fresh.id] = incoming.entries
        if let oldId = incoming.replacesSetId, var old = snapshot.sets.first(where: { $0.id == oldId }), old.status == .active,
           Set(fresh.weekdayCoverage).isSuperset(of: old.weekdayCoverage) {
            old.status = .replaced
            old.replacedBy = fresh.id
            old.replacedAt = incoming.importedAt
            write.sets.append(old)
        }
        return write
    }

    static func unionEntries(_ a: [ScheduleEntry], _ b: [ScheduleEntry]) -> [ScheduleEntry] {
        var seen = Set<String>()
        var out: [ScheduleEntry] = []
        for e in a + b {
            let key = "\(e.weekday ?? 0)|\(e.start)|\(e.end)|\(e.title.lowercased())|\((e.dates ?? []).joined(separator: ","))"
            if seen.insert(key).inserted { out.append(e) }
        }
        return out
    }

    private static func minDate(_ a: String?, _ b: String?) -> String? {
        guard let a else { return b }
        guard let b else { return a }
        return min(a, b)
    }

    private static func maxDate(_ a: String?, _ b: String?) -> String? {
        guard let a else { return b }
        guard let b else { return a }
        return max(a, b)
    }
}
