// Patch M5 P3 (docs/memory-import-m5/BUILD_PLAN.md, owner R): T13 (`UpcomingSource`'s pure half: calendar denied still
// gives the timetable; wakes at start, end and start - 5 min; the merged list is capped AFTER the merge with the timetable
// kept first on weekdays) and T14 (dashboard hero "Now" at +9 min, the next class at +11 min; hedged "12:00?"; a 36-char
// title wraps and a longer one uses the short title under the conservative table; the first-dashboard Today header once
// per day, retried after a failed send, none on an empty day). Synthetic data only. Nothing here is hardware-verified.

import XCTest

final class M5LensDashboardTests: XCTestCase {
    private let london = M5Scenarios.london
    private func at(_ s: String) -> Date { M5Scenarios.instant(s)! }
    private func v1() throws -> ScheduleSnapshot { try M5Scenarios.snapshot(["v1"], in: try M5Scenarios.root()) }

    /// A lens context whose wall clock reads `now` (London).
    private func ctx(_ now: Date, events: [LV2Event], mode: LV2Mode = .still) -> LensV2Context {
        var c = LensV2Context()
        c.mode = mode
        c.now = 1000
        c.wallOffset = now.timeIntervalSince1970 - 1000
        c.timeZone = london
        c.uses24HourClock = true
        c.events = events
        return c
    }

    private func texts(_ g: LV2Group?) -> [String] {
        (g?.blocks ?? []).compactMap(\.line).map { l in [l.lead?.text, l.main.text, l.trailing?.text].compactMap { $0 }.joined(separator: " ") }
    }

    private func events(_ now: Date, calendar: [LV2Event] = []) throws -> [LV2Event] {
        UpcomingPlan.lensEvents(snapshot: try v1(), calendarToday: calendar, notes: [], now: now, zone: london)
    }

    // MARK: T14: hero

    func testHeroIsNowForTheFirstTenMinutesThenTheNextClass() throws {
        // Monday 5 Oct: Algorithms and Data Structures 09:00-11:00, then the tutorial at 14:00.
        let at9 = at("2026-10-05T09:09:00+01:00")
        let hero9 = try XCTUnwrap(LensV2Composer.dashboardHero(ctx(at9, events: try events(at9)), table: .conservative))
        XCTAssertEqual(texts(hero9.group).first, "Now")
        XCTAssertTrue(texts(hero9.group).contains("09:00"))
        XCTAssertTrue(texts(hero9.group).contains("Algorithms and Data Structures"))
        let at11 = at("2026-10-05T09:11:00+01:00")
        let c11 = ctx(at11, events: try events(at11))
        let hero11 = try XCTUnwrap(LensV2Composer.dashboardHero(c11, table: .conservative))
        XCTAssertEqual(texts(hero11.group).first, "Next")
        XCTAssertTrue(texts(hero11.group).contains("14:00"))
        XCTAssertTrue(texts(hero11.group).contains("Algorithms Tutorial"))
        // The running class stays in Today as "Now · until 11:00"; the hero's class is not repeated.
        let today = texts(LensV2Composer.todayGroup(c11, skipNext: true))
        XCTAssertTrue(today.contains { $0.hasPrefix("Now · until 11:00") && $0.contains("Algorithms and Data Structures") }, "\(today)")
        XCTAssertFalse(today.contains { $0.contains("Algorithms Tutorial") }, "\(today)")
        // The time leads in heading style; the title is its own body row on up to two lines; the room is meta.
        let lines = hero11.group.blocks.compactMap(\.line)
        XCTAssertEqual(lines[1].main.style, .heading)
        XCTAssertEqual(lines[2].main.style, .body)
        XCTAssertEqual(lines[2].maxLines, 2)
        XCTAssertEqual(lines.last?.main.text, "Quay Building K0.18")
        XCTAssertFalse(lines.contains { $0.trailing?.text == "timetable" }, "no source suffix in the hero")
    }

    func testHedgedTimeAndRoom() throws {
        let root = try M5Scenarios.root()
        let grid = try M5Scenarios.snapshot(["tt_gridlines_only"], in: root)
        let now = at("2026-10-05T07:00:00+01:00")
        let ev = UpcomingPlan.lensEvents(snapshot: grid, calendarToday: [], notes: [], now: now, zone: london)
        let hero = try XCTUnwrap(LensV2Composer.dashboardHero(ctx(now, events: ev), table: .conservative))
        XCTAssertTrue(try XCTUnwrap(texts(hero.group).dropFirst().first).hasSuffix("?"), "\(texts(hero.group))")
        // A room note: "1.12?" with the time unhedged.
        let snap = try v1()
        let set = try XCTUnwrap(snap.sets.first)
        let note = ScheduleNote(id: UUID(), text: "My seminar moved to 1.12", createdAt: set.updatedAt.addingTimeInterval(86_400))
        let thu = at("2026-10-08T11:20:00+01:00")
        let thuEvents = UpcomingPlan.lensEvents(snapshot: snap, calendarToday: [], notes: [note], now: thu, zone: london)
        let h = texts(try XCTUnwrap(LensV2Composer.dashboardHero(ctx(thu, events: thuEvents), table: .conservative)).group)
        XCTAssertEqual(h[1], "12:00")
        XCTAssertEqual(h.last, "1.12?")
    }

    func testLongTitlesWrapOrUseTheShortTitleUnderTheConservativeTable() {
        let now = at("2026-10-05T08:00:00+01:00")
        let start = at("2026-10-05T09:00:00+01:00")
        let t36 = "Software Engineering Group Projects!"
        XCTAssertEqual(t36.count, 36)
        var e = LV2Event(title: t36, start: start, end: start.addingTimeInterval(3600), source: .timetable, shortTitle: "SE Project")
        XCTAssertEqual(LensV2Composer.heroTitle(e, table: .conservative), t36, "36 characters wrap onto two body lines")
        e.title = "Advanced Topics in Distributed Computing Systems and Cloud Infrastructure"
        XCTAssertEqual(LensV2Composer.heroTitle(e, table: .conservative), "SE Project", "too long for two lines: the short title")
        e.shortTitle = nil
        XCTAssertEqual(LensV2Composer.heroTitle(e, table: .conservative), e.title, "no short title: the full title (the fitter cuts)")
        let hero = LensV2Composer.dashboardHero(ctx(now, events: [e]), table: .conservative)
        XCTAssertNotNil(hero)
    }

    func testHeroStillFitsTheLensInBothModes() throws {
        let now = at("2026-10-05T09:11:00+01:00")
        for mode in LV2Mode.allCases {
            let c = ctx(now, events: try events(now), mode: mode)
            let f = try XCTUnwrap(LensV2Composer.compose(LensFrames.paused(), c))
            let r = LV2Check.run(f)
            XCTAssertFalse(r.overflow, "\(mode): \(r.problems)")
            XCTAssertLessThanOrEqual(r.headings, 1)
            XCTAssertLessThanOrEqual(r.bodies, 2)
            XCTAssertEqual(f.main.first { $0.placement == .hero }?.tag, "next")
        }
    }

    // MARK: T14: first dashboard of the day

    func testDaySummaryOncePerDayRetriedAfterAFailedSendAndNoneOnAnEmptyDay() throws {
        let snap = try v1()
        var gate = LensDaySummaryGate()
        let morning = at("2026-10-05T07:30:00+01:00")
        let d = UpcomingPlan.dashboard(snapshot: snap, calendarToday: [], notes: [], now: morning, zone: london)
        let summary = try XCTUnwrap(d.summary)
        XCTAssertEqual(summary.header, "2 classes · ends 15:00")
        XCTAssertEqual(summary.freeLine, "Free 11:00-14:00")
        XCTAssertTrue(gate.isDue(now: morning, zone: london, enabled: true, hasOccurrences: !d.events.isEmpty))
        // The composer shows it in Today.
        let c = ctx(morning, events: d.events.map { $0.lensEvent(zone: london) })
        let today = LensV2Composer.todayGroup(c, skipNext: true, daySummary: summary)
        XCTAssertEqual(texts(today).first, "Today · 2 classes · ends 15:00")
        XCTAssertTrue(texts(today).contains("Free 11:00-14:00"))
        // A failed send: still due at the next dashboard.
        XCTAssertTrue(gate.isDue(now: morning.addingTimeInterval(60), zone: london, enabled: true, hasOccurrences: true))
        // Sent OK: done for the day.
        gate.markSent(now: morning.addingTimeInterval(60), zone: london)
        XCTAssertFalse(gate.isDue(now: morning.addingTimeInterval(3600), zone: london, enabled: true, hasOccurrences: true))
        // Next morning again; never before 05:00 or from 12:00; never when switched off or on an empty day.
        XCTAssertTrue(gate.isDue(now: at("2026-10-06T06:00:00+01:00"), zone: london, enabled: true, hasOccurrences: true))
        XCTAssertFalse(gate.isDue(now: at("2026-10-06T04:59:00+01:00"), zone: london, enabled: true, hasOccurrences: true))
        XCTAssertFalse(gate.isDue(now: at("2026-10-06T12:00:00+01:00"), zone: london, enabled: true, hasOccurrences: true))
        XCTAssertFalse(gate.isDue(now: at("2026-10-06T06:00:00+01:00"), zone: london, enabled: false, hasOccurrences: true))
        let sunday = at("2026-10-11T08:00:00+01:00")
        let empty = UpcomingPlan.dashboard(snapshot: snap, calendarToday: [], notes: [], now: sunday, zone: london)
        XCTAssertNil(empty.summary)
        XCTAssertFalse(gate.isDue(now: sunday, zone: london, enabled: true, hasOccurrences: !empty.events.isEmpty))
        XCTAssertTrue(LensV2Composer.todayGroup(ctx(sunday, events: []), skipNext: true, daySummary: nil).blocks.isEmpty)
    }

    func testSummaryShownOnlyWhenTheFrameCarriesIt() throws {
        let morning = at("2026-10-05T07:30:00+01:00")
        let d = UpcomingPlan.dashboard(snapshot: try v1(), calendarToday: [], notes: [], now: morning, zone: london)
        let group = LensV2Composer.todayGroup(ctx(morning, events: d.events.map { $0.lensEvent(zone: london) }), skipNext: true,
                                              daySummary: d.summary)
        let rail = LV2Rail(rail: LensFrames.listeningRail, stacked: false)
        XCTAssertTrue(LensDaySummary.shown(in: LV2Frame(screen: "idle", mode: .still, strip: [], main: [group], rail: rail, sendClass: .ambient)))
        XCTAssertFalse(LensDaySummary.shown(in: LV2Frame(screen: "idle", mode: .still, strip: [], main: [], rail: rail, sendClass: .ambient)))
    }

    // MARK: T13: UpcomingSource's pure half

    func testCalendarDeniedStillGivesTheTimetable() throws {
        let now = at("2026-10-07T07:30:00+01:00")
        let ev = try events(now, calendar: [])
        XCTAssertEqual(ev.map(\.title), ["Discrete Mathematics", "Machine Learning"])
        XCTAssertTrue(ev.allSatisfy { $0.source == .timetable })
    }

    func testMergedCapAfterTheMergeKeepsTheTimetableFirstOnWeekdays() throws {
        // Wednesday 7 Oct with seven calendar events (one all-day, two at the same start as classes).
        let root = try M5Scenarios.root()
        let busy = try XCTUnwrap(root["scenarios"]?.arrayValue?.first { $0["id"]?.stringValue == "S20c-merged-cap-ranking" })
        let cal = M5Scenarios.calendar(busy["calendar"]).map {
            LV2Event(title: $0.title, start: $0.start, end: $0.end, location: $0.location, allDay: $0.allDay)
        }
        XCTAssertGreaterThan(cal.count, LensCalendarCap.max)
        let now = at("2026-10-07T07:30:00+01:00")
        let ev = try events(now, calendar: cal)
        XCTAssertEqual(ev.count, ScheduleResolver.lensCap)
        XCTAssertEqual(ev.filter { $0.source == .timetable }.count, 2, "both classes kept before calendar events")
        XCTAssertTrue(ev.first?.allDay == true, "the all-day event heads the list")
        // Same start as a class on a weekday: the class first.
        let nine = ev.filter { $0.start == at("2026-10-07T09:00:00+01:00") }
        XCTAssertEqual(nine.first?.source, .timetable)
    }

    func testWakesAtStartEndAndFiveMinutesBefore() throws {
        let now = at("2026-10-05T08:00:00+01:00")
        let ev = try events(now)
        let first = try XCTUnwrap(UpcomingPlan.nextWake(ev, now: now))
        XCTAssertEqual(first, at("2026-10-05T08:55:00+01:00"), "5 minutes before the first start")
        XCTAssertEqual(UpcomingPlan.nextWake(ev, now: first), at("2026-10-05T09:00:00+01:00"), "the start")
        // Review fix: 10 minutes after the start the "Now" hero hands over (SPEC §5.2/§5.3).
        XCTAssertEqual(UpcomingPlan.nextWake(ev, now: at("2026-10-05T09:00:00+01:00")), at("2026-10-05T09:10:00+01:00"), "start + 10 min")
        XCTAssertEqual(UpcomingPlan.nextWake(ev, now: at("2026-10-05T09:10:00+01:00")), at("2026-10-05T11:00:00+01:00"), "the end")
        XCTAssertEqual(UpcomingPlan.nextWake(ev, now: at("2026-10-05T11:00:00+01:00")), at("2026-10-05T13:55:00+01:00"))
        XCTAssertNil(UpcomingPlan.nextWake(ev, now: at("2026-10-05T15:00:00+01:00")))
        // At each wake the context line already names the next class (12:01 rule).
        let line = UpcomingPlan.contextLine(snapshot: try v1(), calendar: [], notes: [], now: at("2026-10-05T11:00:01+01:00"), zone: london)
        XCTAssertTrue(line?.hasPrefix("Schedule: next 14:00-15:00 Algorithms Tutorial") == true, line ?? "nil")
    }
}

/// `LensCalendarSource.maxEvents` lives in an app-only file; the cap it applies to its own feed is 6.
private enum LensCalendarCap { static let max = 6 }
