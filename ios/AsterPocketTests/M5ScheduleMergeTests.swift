// Patch M5 P3 (docs/memory-import-m5/BUILD_PLAN.md, owner R): T5 (`ScheduleMerge.apply`, SPEC §4.6): v1 -> v2 (a
// weekday superset) replaces; split A then B (not a superset) unions per weekday into one Mon-Fri set; a split job's
// requests union into the job's set; the 10-minute same-origin join; a single-day screenshot stays dated; an edited entry
// carries over with `check: edited`; Restore within 30 days. Synthetic data only. Nothing here is hardware-verified.

import XCTest

final class M5ScheduleMergeTests: XCTestCase {
    private let london = M5Scenarios.london
    private func at(_ s: String) -> Date { M5Scenarios.instant(s)! }

    private func library(_ name: String) throws -> (ScheduleSet, [ScheduleEntry]) {
        try M5Scenarios.set(name, in: try M5Scenarios.root())
    }

    /// A fresh read of `entries` as a new set (new ids, as the importer builds it).
    private func read(_ base: ScheduleSet, _ entries: [ScheduleEntry], label: String? = nil, at date: Date) -> ScheduleImport {
        let s = ScheduleSet(id: UUID(), label: label ?? base.label, kind: base.kind, timezone: base.timezone, validFrom: base.validFrom,
                        validTo: base.validTo, validToSource: base.validToSource, week1Monday: base.week1Monday,
                        anchored: base.anchored, cycle: base.cycle, importOrigin: ImportOrigin.share, status: .active,
                        createdAt: date, updatedAt: date)
        let fresh = entries.map { e -> ScheduleEntry in
            ScheduleEntry(id: UUID(), weekday: e.weekday, start: e.start, end: e.end, title: e.title, shortTitle: e.shortTitle,
                              kind: e.kind, location: e.location, weeks: e.weeks, weeksText: e.weeksText, timePrinted: e.timePrinted,
                              check: e.check, checkReason: e.checkReason, agreement: e.agreement)
        }
        return ScheduleImport(set: s, entries: fresh, importedAt: date)
    }

    private func titles(_ snap: ScheduleSnapshot, _ id: UUID, weekday: Int) -> [String] {
        (snap.entries[id] ?? []).filter { ScheduleMerge.weekday(of: $0) == weekday }.map(\.title).sorted()
    }

    // MARK: Superset replace (v1 -> v2)

    func testNewerVersionWithAWeekdaySupersetReplacesAndCanBeRestored() throws {
        let (v1, v1e) = try library("v1")
        let (v2, v2e) = try library("v2")
        let start = ScheduleMerge.apply(read(v1, v1e, at: at("2026-09-21T12:00:00Z")), to: ScheduleSnapshot())
        guard case .created(let first) = start.outcome else { return XCTFail("\(start.outcome)") }
        let importDay = at("2026-10-10T12:00:00+01:00")
        let r = ScheduleMerge.apply(read(v2, v2e, at: importDay), to: start.snapshot)
        guard case .replaced(let old, let new) = r.outcome else { return XCTFail("\(r.outcome)") }
        XCTAssertEqual(old, first)
        XCTAssertEqual(r.snapshot.activeSets.map(\.id), [new])
        XCTAssertEqual(r.snapshot.replacedSets.map(\.id), [first])
        XCTAssertEqual(r.snapshot.sets.first { $0.id == first }?.replacedBy, new)
        XCTAssertEqual(r.snapshot.sets.first { $0.id == new }?.validFrom, "2026-10-10", "the new set rules from the import day")
        // The v2 Friday lab answers next (S9).
        let res = ScheduleResolver(snapshot: r.snapshot, zone: london)
        XCTAssertEqual(res.next(at("2026-10-16T09:00:00+01:00")).next?.title, "Machine Learning Lab")
        // Restore within 30 days swaps them back; after 30 days it is archived instead.
        let restored = try XCTUnwrap(ScheduleMerge.restore(first, in: r.snapshot, now: importDay.addingTimeInterval(86_400)))
        XCTAssertEqual(restored.snapshot.activeSets.map(\.id), [first])
        XCTAssertEqual(restored.snapshot.replacedSets.map(\.id), [new])
        XCTAssertNil(ScheduleMerge.restore(first, in: r.snapshot, now: importDay.addingTimeInterval(31 * 86_400)))
        let expired = ScheduleMerge.expireReplaced(r.snapshot, now: importDay.addingTimeInterval(31 * 86_400))
        XCTAssertEqual(expired.archived, [first])
    }

    // MARK: Split screenshots (A: Mon-Wed, B: Thu-Fri)

    func testSplitAThenBUnionsPerWeekdayIntoOneSet() throws {
        let (v1, v1e) = try library("v1")
        let a = v1e.filter { ($0.weekday ?? 0) <= 3 }
        let b = v1e.filter { ($0.weekday ?? 0) >= 4 }
        let first = ScheduleMerge.apply(read(v1, a, at: at("2026-10-01T09:00:00+01:00")), to: ScheduleSnapshot())
        guard case .created(let setId) = first.outcome else { return XCTFail() }
        // A separate job an hour later (no join): the same timetable's Thursday-Friday.
        let second = ScheduleMerge.apply(read(v1, b, at: at("2026-10-01T10:00:00+01:00")), to: first.snapshot)
        guard case .perWeekday(let into, let days) = second.outcome else { return XCTFail("\(second.outcome)") }
        XCTAssertEqual(into, setId)
        XCTAssertEqual(days, [4, 5])
        XCTAssertEqual(second.snapshot.activeSets.count, 1, "one Mon-Fri set")
        XCTAssertEqual(second.snapshot.sets[0].weekdayCoverage, [1, 2, 3, 4, 5])
        XCTAssertEqual(second.snapshot.entries[setId]?.count, 10)
    }

    func testAPerWeekdayReplaceKeepsOtherWeekdays() throws {
        let (v1, v1e) = try library("v1")
        let base = ScheduleMerge.apply(read(v1, v1e, at: at("2026-10-01T09:00:00+01:00")), to: ScheduleSnapshot())
        guard case .created(let setId) = base.outcome else { return XCTFail() }
        // A Friday-only re-read with the lab moved to 11:00.
        var lab = try XCTUnwrap(v1e.first { $0.title == "Machine Learning Lab" })
        lab.start = "11:00"
        lab.end = "12:00"
        let fri = v1e.filter { $0.weekday == 5 && $0.title != lab.title } + [lab]
        let r = ScheduleMerge.apply(read(v1, fri, at: at("2026-10-02T09:00:00+01:00")), to: base.snapshot)
        XCTAssertEqual(r.outcome, .perWeekday(setId, weekdays: [5]))
        XCTAssertEqual(r.snapshot.entries[setId]?.count, 10)
        XCTAssertEqual(r.snapshot.entries[setId]?.first { $0.title == lab.title }?.start, "11:00")
        XCTAssertEqual(titles(r.snapshot, setId, weekday: 1), ["Algorithms Tutorial", "Algorithms and Data Structures"])
    }

    // MARK: One job, one set

    func testSplitJobRequestsAndTheTenMinuteJoinUnion() throws {
        let (v1, v1e) = try library("v1")
        let t0 = at("2026-10-01T09:00:00+01:00")
        let first = ScheduleMerge.apply(read(v1, Array(v1e.prefix(6)), at: t0), to: ScheduleSnapshot())
        guard case .created(let setId) = first.outcome else { return XCTFail() }
        // The second request of the same job (a 7th image) overlaps one entry: union, deduplicated.
        var more = read(v1, Array(v1e.suffix(5)), at: t0.addingTimeInterval(30))
        more.joinSetId = setId
        let joined = ScheduleMerge.apply(more, to: first.snapshot)
        XCTAssertEqual(joined.outcome, .unioned(setId))
        XCTAssertEqual(joined.snapshot.entries[setId]?.count, 10, "identical (weekday, start, end, title) kept once")
        XCTAssertEqual(joined.snapshot.sets.count, 1)
        // The 10-minute same-origin rule.
        XCTAssertTrue(ScheduleMerge.joins(previousOrigin: "share", previousAt: t0, origin: "share", at: t0.addingTimeInterval(599)))
        XCTAssertFalse(ScheduleMerge.joins(previousOrigin: "share", previousAt: t0, origin: "share", at: t0.addingTimeInterval(601)))
        XCTAssertFalse(ScheduleMerge.joins(previousOrigin: "share", previousAt: t0, origin: "photos", at: t0.addingTimeInterval(60)))
    }

    // MARK: Single-day source

    func testSingleDayScreenshotStaysDated() throws {
        let (v1, v1e) = try library("v1")
        let thursday = v1e.filter { $0.weekday == 4 }
        var imp = read(v1, thursday, label: "Today", at: at("2026-10-08T08:00:00+01:00"))
        imp.weeklyPattern = false
        imp.set.validFrom = nil
        imp.set.validTo = nil
        let r = ScheduleMerge.apply(imp, to: ScheduleSnapshot())
        guard case .dated(let id) = r.outcome else { return XCTFail("\(r.outcome)") }
        XCTAssertTrue(r.snapshot.entries[id]?.allSatisfy { $0.dates == ["2026-10-08"] } == true)
        let res = ScheduleResolver(snapshot: r.snapshot, zone: london)
        XCTAssertEqual(res.day(LocalDay(year: 2026, month: 10, day: 8)).count, 2)
        XCTAssertTrue(res.day(LocalDay(year: 2026, month: 10, day: 15)).isEmpty, "never a weekly pattern")
    }

    // MARK: Edited carry-over

    func testEditedEntryCarriesOverUnlessTheNewReadHasItsTitle() throws {
        let (v1, v1e) = try library("v1")
        let base = ScheduleMerge.apply(read(v1, v1e, at: at("2026-09-21T12:00:00Z")), to: ScheduleSnapshot())
        guard case .created(let setId) = base.outcome else { return XCTFail() }
        var snap = base.snapshot
        // The wearer added a Friday study group and edited Ethics.
        let study = ScheduleEntry(id: UUID(), weekday: 5, start: "16:00", end: "17:00", title: "Study group", timePrinted: true,
                                  check: false, edited: true, agreement: .both)
        snap.entries[setId]?.append(study)
        if let i = snap.entries[setId]?.firstIndex(where: { $0.title == "Ethics in Computing" }) { snap.entries[setId]?[i].edited = true }
        let r = ScheduleMerge.apply(read(v1, v1e, label: v1.label, at: at("2026-10-05T12:00:00+01:00")), to: snap)
        guard case .replaced(_, let new) = r.outcome else { return XCTFail("\(r.outcome)") }
        let entries = r.snapshot.entries[new] ?? []
        let carried = try XCTUnwrap(entries.first { $0.title == "Study group" })
        XCTAssertTrue(carried.check)
        XCTAssertEqual(carried.checkReason, .edited)
        XCTAssertEqual(entries.filter { $0.title == "Ethics in Computing" }.count, 1, "the new read's Ethics wins")
        XCTAssertFalse(entries.first { $0.title == "Ethics in Computing" }?.edited ?? true)
    }

    // MARK: Override and different kinds

    func testOverrideAndDifferentKindsNeverReplace() throws {
        let (v1, v1e) = try library("v1")
        let base = ScheduleMerge.apply(read(v1, v1e, at: at("2026-09-21T12:00:00Z")), to: ScheduleSnapshot())
        var week = read(v1, Array(v1e.filter { $0.weekday == 5 }), label: "Week 3 changes", at: at("2026-10-09T12:00:00+01:00"))
        week.set.validFrom = "2026-10-12"
        week.set.validTo = "2026-10-16"
        let o = ScheduleMerge.apply(week, to: base.snapshot)
        guard case .override = o.outcome else { return XCTFail("\(o.outcome)") }
        XCTAssertEqual(o.snapshot.activeSets.count, 2)
        var rota = read(v1, [ScheduleEntry(id: UUID(), weekday: 6, start: "10:00", end: "16:00", title: "Cafe shift",
                                            timePrinted: true, check: false, agreement: .both)], label: "Rota", at: Date())
        rota.set.kind = .work
        let w = ScheduleMerge.apply(rota, to: o.snapshot)
        guard case .created = w.outcome else { return XCTFail("\(w.outcome)") }
        XCTAssertEqual(w.snapshot.activeSets.count, 3)
    }

    func testHasParallel() {
        let a = ScheduleEntry(id: UUID(), weekday: 2, start: "10:00", end: "12:00", title: "Lab", group: "Lab Group A",
                              timePrinted: true, check: false, agreement: .both)
        let b = ScheduleEntry(id: UUID(), weekday: 2, start: "11:00", end: "13:00", title: "Lab", group: "Lab Group B",
                          timePrinted: true, check: false, agreement: .both)
        XCTAssertTrue(ScheduleMerge.hasParallel([a, b]))
        XCTAssertFalse(ScheduleMerge.hasParallel([a]))
    }
}
