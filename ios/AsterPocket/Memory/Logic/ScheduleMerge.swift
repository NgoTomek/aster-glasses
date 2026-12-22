// Patch M5 schedule merge (docs/memory-import-m5/SPEC.md rev 2 §3.5 step 1, §4.6; BUILD_PLAN P3, owner R).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). The importer (P5) calls `apply` with the store's
// snapshot and one read schedule, and writes the returned sets and entries (P5 owns the writes and the chunking).
//
// Rules (SPEC §4.6):
// 1. same bytes are handled before this (§3.5 step 1);
// 2. one job is one set: requests of a split job, and jobs joined by the 10-minute same-origin rule (`joins`), are
//    merged into the job's set by UNION (identical weekday, start, end and title deduplicated);
// 3. a newer version of an existing set (the reader's `replaces_ref`, or same kind, overlapping validity and the same
//    label or title Jaccard >= 0.5): a weekday-coverage SUPERSET replaces the old set (kept 30 days as `replaced`, with
//    Restore; the new set rules from max(validFrom, the import day)); otherwise PER-WEEKDAY replace into the old set;
// 4. edited entries on a replaced weekday: a new entry with the same weekday and title wins; otherwise the edited
//    entry is carried over with `check: edited`;
// 5. a single-day source (`weeklyPattern == false`) adds dated entries for that date only, never a weekly pattern;
// 6. a week-only override set (validity <= 7 days) is added beside the regular set and never replaces it;
// 7. different kinds coexist.
// Nothing here logs. Nothing here asks: every outcome is applied at once.

import Foundation

/// One read schedule, ready to merge (the importer builds it from the server's `schedule` after the guards).
struct ScheduleImport: Equatable, Sendable {
    /// The new set as read (status active; `weekdayCoverage` may be empty: it is computed from the entries).
    var set: ScheduleSet
    var entries: [ScheduleEntry]
    /// The reader's `replaces_ref`, resolved to a set id by the importer.
    var replacesSetId: UUID?
    /// The reader's `weekly_pattern`; false = a single-day source (SPEC §4.6 rule 5).
    var weeklyPattern: Bool = true
    var importedAt: Date
    /// The job's open set (a split job's earlier request, or a job joined by the 10-minute rule): union into it.
    var joinSetId: UUID?
}

enum ScheduleMergeOutcome: Equatable, Sendable {
    /// A new set (no older version found).
    case created(UUID)
    /// Union into the job's open set (rule 2).
    case unioned(UUID)
    /// The old set became `replaced` by the new one (rule 3, superset).
    case replaced(old: UUID, new: UUID)
    /// Review fix: the new version starts later; the old set runs until the day before `from` (both stay active).
    case handover(old: UUID, new: UUID, from: String)
    /// Per-weekday replace into the old set (rule 3, not a superset).
    case perWeekday(UUID, weekdays: [Int])
    /// Dated entries only (rule 5).
    case dated(UUID)
    /// A week-only override set beside the regular one (rule 6).
    case override(UUID)
}

struct ScheduleMergeResult: Equatable, Sendable {
    var snapshot: ScheduleSnapshot
    var outcome: ScheduleMergeOutcome
    /// Sets whose row or entries changed (the importer rewrites their rows and chunks).
    var changedSetIds: [UUID]
}

enum ScheduleMerge {
    /// Jobs from the same origin within this many seconds join the open job's set (SPEC §3.5 step 1).
    static let joinWindowSeconds: Double = 600
    /// Replaced sets stay this long under "Replaced" with Restore (SPEC §4.6 rule 3).
    static let restoreDays = 30
    static let sameSetTitleJaccard = 0.5

    /// The 10-minute same-origin rule.
    static func joins(previousOrigin: String, previousAt: Date, origin: String, at: Date) -> Bool {
        previousOrigin == origin && at >= previousAt && at.timeIntervalSince(previousAt) <= joinWindowSeconds
    }

    /// ISO weekdays the entries cover (dated entries count by their dates' weekdays).
    static func coverage(_ entries: [ScheduleEntry]) -> [Int] {
        var days = Set<Int>()
        for e in entries {
            if let dates = e.dates, !dates.isEmpty {
                for d in dates { if let day = LocalDay(iso: d) { days.insert(day.isoWeekday) } }
            } else if let w = e.weekday {
                days.insert(w)
            }
        }
        return days.sorted()
    }

    static func effectiveCoverage(_ set: ScheduleSet, _ entries: [ScheduleEntry]) -> [Int] {
        set.weekdayCoverage.isEmpty ? coverage(entries) : set.weekdayCoverage.sorted()
    }

    /// Two or more entries overlapping on the same weekday (SPEC §4.4 `has_parallel`).
    static func hasParallel(_ entries: [ScheduleEntry]) -> Bool {
        let timed = entries.compactMap { e -> (Int, Int, Int)? in
            guard let w = e.weekday, let s = ScheduleClock.minutes(e.start) else { return nil }
            // "24:00" and an overnight end run to the end of the day.
            let f = ScheduleClock.minutes(e.end).flatMap { $0 > s ? $0 : nil } ?? 24 * 60
            return (w, s, f)
        }
        for i in timed.indices {
            for j in timed.indices where j > i {
                if timed[i].0 == timed[j].0, timed[i].1 < timed[j].2, timed[j].1 < timed[i].2 { return true }
            }
        }
        return false
    }

    static func key(_ e: ScheduleEntry) -> String {
        "\(e.weekday ?? 0)|\(e.start)|\(e.end)|\(ScheduleText.normalised(e.title))|\((e.dates ?? []).sorted().joined(separator: ","))"
    }

    /// Union, keeping the first copy of each (weekday, start, end, title).
    static func union(_ a: [ScheduleEntry], _ b: [ScheduleEntry]) -> [ScheduleEntry] {
        var seen = Set(a.map(key))
        var out = a
        for e in b where seen.insert(key(e)).inserted { out.append(e) }
        return out
    }

    // MARK: apply

    static func apply(_ imp: ScheduleImport, to snapshot: ScheduleSnapshot) -> ScheduleMergeResult {
        var snap = snapshot
        var newSet = imp.set
        let importDay = LocalDay.of(imp.importedAt, in: TimeZone(identifier: newSet.timezone) ?? .current)
        var entries = imp.entries
        newSet.status = .active

        // Rule 5: a single-day source never becomes a weekly pattern.
        if !imp.weeklyPattern { entries = dated(entries, importDay: importDay) }
        newSet.weekdayCoverage = coverage(entries)
        newSet.hasParallel = newSet.hasParallel || hasParallel(entries)

        // Rule 2: the job's open set.
        if let join = imp.joinSetId, let i = snap.sets.firstIndex(where: { $0.id == join }) {
            var set = snap.sets[i]
            let merged = union(snap.entries[join] ?? [], entries)
            snap.entries[join] = merged
            set.weekdayCoverage = coverage(merged)
            set.hasParallel = set.hasParallel || hasParallel(merged)
            set.truncated = set.truncated || newSet.truncated
            set.documentIds = unique(set.documentIds + newSet.documentIds)
            if set.validFrom == nil { set.validFrom = newSet.validFrom }
            if set.validTo == nil || (set.validToSource == .cap && newSet.validToSource != .cap && newSet.validTo != nil) {
                set.validTo = newSet.validTo
                set.validToSource = newSet.validToSource
            }
            if set.week1Monday == nil, newSet.week1Monday != nil {
                set.week1Monday = newSet.week1Monday
                set.anchored = newSet.anchored
            }
            if set.cycle == nil { set.cycle = newSet.cycle }
            set.exceptDates = unique(set.exceptDates + newSet.exceptDates)
            bump(&set, at: imp.importedAt)
            snap.sets[i] = set
            return ScheduleMergeResult(snapshot: snap, outcome: .unioned(join), changedSetIds: [join])
        }

        // Rule 5 / rule 6: added beside, never replacing.
        if !imp.weeklyPattern {
            return insert(newSet, entries, into: snap, outcome: .dated(newSet.id))
        }
        if ScheduleResolver.isOverride(newSet) {
            return insert(newSet, entries, into: snap, outcome: .override(newSet.id))
        }

        // Rule 3: a newer version of an existing set.
        guard let oldIndex = olderVersion(of: newSet, entries: entries, replacesSetId: imp.replacesSetId, in: snap) else {
            return insert(newSet, entries, into: snap, outcome: .created(newSet.id))
        }
        var old = snap.sets[oldIndex]
        let oldEntries = snap.entries[old.id] ?? []
        let oldCoverage = Set(effectiveCoverage(old, oldEntries))
        let newCoverage = Set(newSet.weekdayCoverage)
        if newCoverage.isSuperset(of: oldCoverage) {
            // Superset: the old set is replaced; edited entries carry over (rule 4).
            entries = carryEdited(old: oldEntries, new: entries, weekdays: newCoverage)
            newSet.weekdayCoverage = coverage(entries)
            let fromDay = max(LocalDay(iso: newSet.validFrom) ?? importDay, importDay)
            newSet.validFrom = fromDay.iso
            // Review fix: a new version that starts later (valid from 2 Nov, imported 20 Oct) leaves the old one running
            // until the day before, so no day goes without classes. It ends there by itself (validity), still active.
            let oldEnd = fromDay.adding(days: -1)
            if fromDay > importDay, (LocalDay(iso: old.validFrom) ?? importDay) <= oldEnd {
                if (LocalDay(iso: old.validTo).map { $0 > oldEnd } ?? true) {
                    old.validTo = oldEnd.iso
                    old.validToSource = .printed
                }
                bump(&old, at: imp.importedAt)
                snap.sets[oldIndex] = old
                var r = insert(newSet, entries, into: snap, outcome: .handover(old: old.id, new: newSet.id, from: fromDay.iso))
                r.changedSetIds = [old.id, newSet.id]
                return r
            }
            old.status = .replaced
            old.replacedBy = newSet.id
            old.replacedAt = imp.importedAt
            bump(&old, at: imp.importedAt)
            snap.sets[oldIndex] = old
            var r = insert(newSet, entries, into: snap, outcome: .replaced(old: old.id, new: newSet.id))
            r.changedSetIds = [old.id, newSet.id]
            return r
        }
        // Per-weekday replace into the old set.
        let replacedDays = newCoverage
        let kept = oldEntries.filter { e in !replacedDays.contains(weekday(of: e) ?? -1) }
        let incoming = carryEdited(old: oldEntries.filter { replacedDays.contains(weekday(of: $0) ?? -1) }, new: entries,
                                   weekdays: replacedDays)
        let merged = union(kept, incoming)
        snap.entries[old.id] = merged
        old.weekdayCoverage = coverage(merged)
        old.hasParallel = hasParallel(merged)
        old.truncated = old.truncated || newSet.truncated
        old.documentIds = unique(old.documentIds + newSet.documentIds)
        if newSet.validToSource != .cap, let to = newSet.validTo, old.validToSource == .cap || old.validTo == nil {
            old.validTo = to
            old.validToSource = newSet.validToSource
        }
        bump(&old, at: imp.importedAt)
        snap.sets[oldIndex] = old
        return ScheduleMergeResult(snapshot: snap, outcome: .perWeekday(old.id, weekdays: replacedDays.sorted()),
                                   changedSetIds: [old.id])
    }

    /// Rule 3's match: the reader's ref, else an active regular set of the same kind with overlapping validity and the
    /// same label or entry-title Jaccard >= 0.5.
    static func olderVersion(of set: ScheduleSet, entries: [ScheduleEntry], replacesSetId: UUID?,
                             in snap: ScheduleSnapshot) -> Int? {
        if let ref = replacesSetId, let i = snap.sets.firstIndex(where: { $0.id == ref && $0.status == .active }) { return i }
        let titles = Set(entries.map { ScheduleText.normalised($0.title) })
        var best: (index: Int, score: Double)?
        for (i, old) in snap.sets.enumerated() where old.status == .active && old.id != set.id && old.kind == set.kind
            && !ScheduleResolver.isOverride(old) && overlaps(old, set) {
            let oldTitles = Set((snap.entries[old.id] ?? []).map { ScheduleText.normalised($0.title) })
            let union = titles.union(oldTitles)
            let score = union.isEmpty ? 0 : Double(titles.intersection(oldTitles).count) / Double(union.count)
            let sameLabel = ScheduleText.normalised(old.label) == ScheduleText.normalised(set.label) && !old.label.isEmpty
            guard sameLabel || score >= sameSetTitleJaccard else { continue }
            let s = sameLabel ? max(score, 1) : score
            if best == nil || s > best!.score { best = (i, s) }
        }
        return best?.index
    }

    /// Validity overlap (an open end overlaps everything).
    static func overlaps(_ a: ScheduleSet, _ b: ScheduleSet) -> Bool {
        let aFrom = LocalDay(iso: a.validFrom), aTo = LocalDay(iso: a.validTo)
        let bFrom = LocalDay(iso: b.validFrom), bTo = LocalDay(iso: b.validTo)
        if let aTo, let bFrom, aTo < bFrom { return false }
        if let bTo, let aFrom, bTo < aFrom { return false }
        return true
    }

    /// Rule 4: an edited old entry on a replaced weekday survives unless a new entry has the same weekday and title.
    static func carryEdited(old: [ScheduleEntry], new: [ScheduleEntry], weekdays: Set<Int>) -> [ScheduleEntry] {
        var out = new
        for e in old where e.edited && weekdays.contains(weekday(of: e) ?? -1) {
            let replaced = new.contains { n in
                weekday(of: n) == weekday(of: e) && ScheduleText.normalised(n.title) == ScheduleText.normalised(e.title)
            }
            guard !replaced else { continue }
            var carried = e
            carried.check = true
            carried.checkReason = .edited
            out.append(carried)
        }
        return out
    }

    /// Rule 5: weekday entries of a single-day source become dated entries in the import week.
    static func dated(_ entries: [ScheduleEntry], importDay: LocalDay) -> [ScheduleEntry] {
        entries.map { e in
            guard e.dates?.isEmpty ?? true, let w = e.weekday, (1...7).contains(w) else { return e }
            var d = e
            d.dates = [importDay.monday.adding(days: w - 1).iso]
            d.weeks = nil
            d.weeksText = nil
            return d
        }
    }

    // MARK: Restore (SPEC §6 "Restore (Replaced, 30 days)")

    /// Whether `set` can still be restored at `now`.
    static func canRestore(_ set: ScheduleSet, now: Date) -> Bool {
        guard set.status == .replaced else { return false }
        guard let at = set.replacedAt else { return true }
        return now.timeIntervalSince(at) <= Double(restoreDays) * 86_400
    }

    /// The replaced set becomes active again; the set that replaced it becomes `replaced` by it.
    static func restore(_ setId: UUID, in snapshot: ScheduleSnapshot, now: Date) -> ScheduleMergeResult? {
        var snap = snapshot
        guard let i = snap.sets.firstIndex(where: { $0.id == setId }), canRestore(snap.sets[i], now: now) else { return nil }
        var changed = [setId]
        if let by = snap.sets[i].replacedBy, let j = snap.sets.firstIndex(where: { $0.id == by }), snap.sets[j].status == .active {
            snap.sets[j].status = .replaced
            snap.sets[j].replacedBy = setId
            snap.sets[j].replacedAt = now
            bump(&snap.sets[j], at: now)
            changed.append(by)
        }
        snap.sets[i].status = .active
        snap.sets[i].replacedBy = nil
        snap.sets[i].replacedAt = nil
        bump(&snap.sets[i], at: now)
        return ScheduleMergeResult(snapshot: snap, outcome: .created(setId), changedSetIds: changed)
    }

    /// Replaced sets past the restore window become `archived` (the importer deletes them and their chunks).
    static func expireReplaced(_ snapshot: ScheduleSnapshot, now: Date) -> (snapshot: ScheduleSnapshot, archived: [UUID]) {
        var snap = snapshot
        var archived: [UUID] = []
        for i in snap.sets.indices where snap.sets[i].status == .replaced && !canRestore(snap.sets[i], now: now) {
            snap.sets[i].status = .archived
            bump(&snap.sets[i], at: now)
            archived.append(snap.sets[i].id)
        }
        return (snap, archived)
    }

    // MARK: Helpers

    static func weekday(of e: ScheduleEntry) -> Int? {
        if let w = e.weekday { return w }
        return e.dates?.first.flatMap { LocalDay(iso: $0)?.isoWeekday }
    }

    private static func insert(_ set: ScheduleSet, _ entries: [ScheduleEntry], into snapshot: ScheduleSnapshot,
                               outcome: ScheduleMergeOutcome) -> ScheduleMergeResult {
        var snap = snapshot
        var s = set
        s.weekdayCoverage = coverage(entries)
        s.hasParallel = s.hasParallel || hasParallel(entries)
        if let i = snap.sets.firstIndex(where: { $0.id == s.id }) { snap.sets[i] = s } else { snap.sets.append(s) }
        snap.entries[s.id] = union([], entries)
        return ScheduleMergeResult(snapshot: snap, outcome: outcome, changedSetIds: [s.id])
    }

    private static func bump(_ set: inout ScheduleSet, at: Date) {
        set.version += 1
        set.updatedAt = max(set.updatedAt, at)
    }

    private static func unique<T: Hashable>(_ xs: [T]) -> [T] {
        var seen = Set<T>()
        return xs.filter { seen.insert($0).inserted }
    }
}
