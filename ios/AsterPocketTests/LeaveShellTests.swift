// Wave 2 leave-now L10 (docs/wave2/leave-now-design.md §6.2, §6.4, §6.10, §8, critique B5, G): the shell's own rules, pure
// and hostless. LeaveNowController (app-only) runs them; LeaveNowHostTests drives the controller itself with stub sources.
// Synthetic events, times and public-landmark coordinates only. Nothing here is hardware-verified.

import XCTest

final class LeaveShellTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let home = LeaveCoordinate(51.5290, -0.1255)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    private let coventGarden = LeaveCoordinate(51.5129, -0.1243)

    private func t(_ hhmm: String, _ seconds: Double = 0) -> Date {
        monday.at(hhmm, in: london)!.addingTimeInterval(seconds)
    }

    private func trip(_ title: String = "ML lecture", at start: String = "10:00", hedged: Bool = false) -> LeaveTrip {
        LeaveTrip(key: "trip-1", title: title, start: t(start), end: t(start).addingTimeInterval(3600), placeText: "Bush House",
                  placeTitle: "Bush House", geo: bushHouse, source: .calendar, hedged: hedged)
    }

    /// The real planner's plan for a walk (or a transit route) checked at `checked`, seen at `now`.
    private func plan(_ trip: LeaveTrip, now: Date, walk minutes: Double = 14, checked: Date? = nil, transit: LeaveRoute? = nil,
                      statuses: [LineStatus] = [], fixAt: Date? = nil, fix: LeaveCoordinate? = nil) throws -> LeavePlan {
        let place = LeavePlace(coordinate: trip.geo ?? bushHouse, name: "Bush House", source: .geo)
        let walk = LeaveRoute(kind: .walk, travelSeconds: minutes * 60, provider: .mapkitWalk, checkedAt: checked ?? now)
        var x = ExperienceSettings()
        x.leaveTfL = false
        if transit != nil { x.leaveMode = .transit }
        let inputs = LeavePlanInputs(trip: trip, place: place, fix: LeaveFix(coordinate: fix ?? home, accuracy: 20, at: fixAt ?? now),
                                     origin: LeaveFix(coordinate: home, accuracy: 20, at: fixAt ?? now), walk: walk,
                                     mapkitTransit: transit, statuses: statuses)
        return try XCTUnwrap(LeavePlanner.plan(inputs, settings: LeaveSettings(x), now: now).plan)
    }

    // MARK: - The status lines (design §8)

    func testStatusLinesForSettingsAndDiagnostics() throws {
        let lecture = trip()
        // Walking: the leave time, the travel, the oldest check.
        let walk = try plan(lecture, now: t("09:35"))
        let lines = LeaveShell.statusLines(plan: walk, unavailable: nil, trip: lecture, zone: london, uses24h: true)
        XCTAssertEqual(lines.plan, "leave 09:41 · 14 min walk · checked 09:35")
        XCTAssertEqual(lines.next, "10:00 ML lecture · leave 09:41 · 14 min walk · checked 09:35")
        // The 12-hour clock, as the lens and the alert.
        XCTAssertEqual(LeaveShell.statusLines(plan: walk, unavailable: nil, trip: lecture, zone: london, uses24h: false).plan,
                       "leave 9:41am · 14 min walk · checked 9:35am")
        // The check is the route's own time, never the moment the status is drawn.
        let older = try plan(lecture, now: t("09:35"), checked: t("09:20"))
        XCTAssertEqual(LeaveShell.statusLines(plan: older, unavailable: nil, trip: lecture, zone: london, uses24h: true).plan,
                       "leave 09:41 · 14 min walk · checked 09:20")

        // MapKit transit (no legs) and a line on an alert.
        let ride = LeaveRoute(kind: .transit, travelSeconds: 20 * 60, departAt: t("09:30"), arriveAt: t("09:50"),
                              provider: .mapkitTransit, checkedAt: t("09:23"))
        let transit = try plan(lecture, now: t("09:23"), walk: 40, transit: ride)
        XCTAssertEqual(LeaveShell.statusLines(plan: transit, unavailable: nil, trip: lecture, zone: london, uses24h: true).plan,
                       "leave 09:30 · 20 min by transit · checked 09:23")

        // Late: the arrival; on the way: the arrival only; there.
        let late = try plan(lecture, now: t("09:52"))
        XCTAssertEqual(late.stage, .late)
        XCTAssertEqual(LeaveShell.statusLines(plan: late, unavailable: nil, trip: lecture, zone: london, uses24h: true).plan,
                       "late · arrive 10:06 · 14 min walk · checked 09:52")
        let away = LeaveCoordinate(51.5250, -0.1230)   // about 500 m from home: on the way
        let underway = try plan(lecture, now: t("09:44"), fixAt: t("09:44"), fix: away)
        XCTAssertEqual(underway.stage, .underway)
        XCTAssertEqual(LeaveShell.statusLines(plan: underway, unavailable: nil, trip: lecture, zone: london, uses24h: true).plan,
                       "on the way · arrive 09:58 · checked 09:44")
        let there = try plan(lecture, now: t("09:58"), fixAt: t("09:58"), fix: bushHouse)
        XCTAssertEqual(there.stage, .there)
        XCTAssertEqual(LeaveShell.statusLines(plan: there, unavailable: nil, trip: lecture, zone: london, uses24h: true).next,
                       "10:00 ML lecture · there")

        // No travel time, and why; a hedged timetable time keeps its "?".
        let off = LeaveShell.statusLines(plan: nil, unavailable: .locationOff, trip: trip(hedged: true), zone: london, uses24h: true)
        XCTAssertNil(off.plan)
        XCTAssertEqual(off.next, "10:00? ML lecture · no travel time: location off for Aster")
        // Nothing ahead.
        let none = LeaveShell.statusLines(plan: nil, unavailable: nil, trip: nil, zone: london, uses24h: true)
        XCTAssertEqual(none.next, "Nothing with a place in the next 4 hours")
        XCTAssertNil(none.plan)
    }

    // MARK: - Critique G: no leave network tick while a conversation connects

    func testConversationGateHoldsTicksUntilFirstAudioOrThreeSeconds() {
        var gate = LeaveConversationGate()
        let start = t("09:20")
        XCTAssertFalse(gate.blocks(at: start))
        // A cold start with an old plan: the start's tick is owed, nothing runs while connecting.
        XCTAssertEqual(gate.voiceChanged(.connecting, wasCold: true, now: start, planAge: 600), .none)
        XCTAssertTrue(gate.blocks(at: start.addingTimeInterval(30)))
        XCTAssertTrue(gate.owed)
        // A timer tick that comes due meanwhile waits; with no connection time yet nothing is scheduled.
        XCTAssertEqual(gate.hold(.timer, now: start.addingTimeInterval(1)), .none)
        // Connected: the tick waits 3 s for the first audio.
        let connected = start.addingTimeInterval(5)
        XCTAssertEqual(gate.voiceChanged(.listening, wasCold: false, now: connected, planAge: 605), .tickAt(connected.addingTimeInterval(3)))
        XCTAssertTrue(gate.blocks(at: connected.addingTimeInterval(2.9)))
        XCTAssertFalse(gate.blocks(at: connected.addingTimeInterval(3)))
        XCTAssertEqual(gate.release(now: connected.addingTimeInterval(3)), .tick(.conversationStarted))
        XCTAssertFalse(gate.owed)
        XCTAssertNil(gate.held)
        XCTAssertEqual(gate.release(now: connected.addingTimeInterval(4)), .none, "released once")

        // The first audio releases at once.
        var early = LeaveConversationGate()
        _ = early.voiceChanged(.connecting, wasCold: true, now: start, planAge: nil)
        _ = early.voiceChanged(.listening, wasCold: false, now: connected, planAge: nil)
        XCTAssertEqual(early.voiceChanged(.speaking, wasCold: false, now: connected.addingTimeInterval(1), planAge: nil),
                       .tick(.conversationStarted))
        XCTAssertFalse(early.blocks(at: connected.addingTimeInterval(1)))

        // A fresh plan (5 min or younger) owes no start tick, but a tick held while connecting still runs at the release.
        var fresh = LeaveConversationGate()
        _ = fresh.voiceChanged(.connecting, wasCold: true, now: start, planAge: 300)
        XCTAssertFalse(fresh.owed)
        XCTAssertEqual(fresh.voiceChanged(.listening, wasCold: false, now: connected, planAge: 305), .none)
        XCTAssertTrue(fresh.blocks(at: connected.addingTimeInterval(1)), "the first 3 s stay quiet anyway")
        XCTAssertEqual(fresh.hold(.calendarChanged, now: connected.addingTimeInterval(1)), .tickAt(connected.addingTimeInterval(3)))
        XCTAssertEqual(fresh.release(now: connected.addingTimeInterval(3)), .tick(.calendarChanged))

        // A call that never connects blocks nothing: what waited runs now.
        var failed = LeaveConversationGate()
        _ = failed.voiceChanged(.connecting, wasCold: true, now: start, planAge: nil)
        XCTAssertEqual(failed.voiceChanged(.offline, wasCold: false, now: connected, planAge: nil), .tick(.conversationStarted))
        XCTAssertFalse(failed.blocks(at: connected))
        // A rotation (connecting again with the mic open) blocks, but owes nothing.
        var rotation = LeaveConversationGate()
        _ = rotation.voiceChanged(.connecting, wasCold: false, now: start, planAge: 3600)
        XCTAssertTrue(rotation.blocks(at: start))
        XCTAssertFalse(rotation.owed)
        XCTAssertEqual(rotation.voiceChanged(.listening, wasCold: false, now: connected, planAge: 3600), .none)
        // A start that never shows Connecting still waits 3 s.
        var warm = LeaveConversationGate()
        XCTAssertEqual(warm.voiceChanged(.listening, wasCold: true, now: start, planAge: nil), .tickAt(start.addingTimeInterval(3)))
        XCTAssertTrue(warm.blocks(at: start.addingTimeInterval(1)))
    }

    func testALiftOpensTheGateOnlyForItsOwnConnection() {
        // The 3 s lift is a timer. One left from an earlier connection must not open the gate while a new call connects (a
        // rotation within 3 s), nor before the new connection's own 3 s; the owed tick runs once, at the right lift.
        var gate = LeaveConversationGate()
        let start = t("09:20")
        _ = gate.voiceChanged(.connecting, wasCold: true, now: start, planAge: nil)
        XCTAssertEqual(gate.voiceChanged(.listening, wasCold: false, now: start.addingTimeInterval(1), planAge: nil),
                       .tickAt(start.addingTimeInterval(4)))
        // A rotation starts connecting at +2 s; the first connection's lift comes due at +4 s.
        XCTAssertEqual(gate.voiceChanged(.connecting, wasCold: false, now: start.addingTimeInterval(2), planAge: nil), .none)
        XCTAssertEqual(gate.lift(now: start.addingTimeInterval(4)), .none, "not while a call connects")
        XCTAssertTrue(gate.blocks(at: start.addingTimeInterval(4)))
        XCTAssertTrue(gate.owed, "the start's tick is still owed")
        // Connected again at +5 s: a lift before its own 3 s does nothing; at +8 s the owed tick runs, once.
        XCTAssertEqual(gate.voiceChanged(.listening, wasCold: false, now: start.addingTimeInterval(5), planAge: nil),
                       .tickAt(start.addingTimeInterval(8)))
        XCTAssertEqual(gate.lift(now: start.addingTimeInterval(7)), .none, "before the connection's own 3 s")
        XCTAssertTrue(gate.owed)
        XCTAssertEqual(gate.lift(now: start.addingTimeInterval(8)), .tick(.conversationStarted))
        XCTAssertFalse(gate.blocks(at: start.addingTimeInterval(8)))
        XCTAssertEqual(gate.lift(now: start.addingTimeInterval(9)), .none, "once")
        // With no call at all, a late lift does nothing.
        var idle = LeaveConversationGate()
        XCTAssertEqual(idle.lift(now: start), .none)
    }

    // MARK: - Places (design §6.4, critique B5)

    func testPlacePickNeedsTokenOverlapAndTenKilometres() {
        let query = LeavePlaceQuery(search: "Bush House", match: "Bush House", campus: false)
        let center = LeaveShell.searchCenter(fix: home, campus: nil)
        let farAway = LeaveCoordinate(51.6200, -0.0300)            // about 12 km from home
        let tooFarFromTheRegion = LeaveCoordinate(51.7700, -0.4000) // about 33 km out
        let candidates = [
            LeavePlaceCandidate(name: "Bush Theatre", address: "7 Uxbridge Road", coordinate: LeaveCoordinate(51.5040, -0.2240)),
            LeavePlaceCandidate(name: "Bush House", address: "North East Wing", coordinate: farAway),
            LeavePlaceCandidate(name: "Bush House", address: "Strand, London WC2B", coordinate: bushHouse),
        ]
        // The first that shares the tokens and lies within 10 km of the fix wins; its own name is the place's name.
        let place = LeaveShell.pick(candidates, query: query, center: center, anchors: [home], source: .search)
        XCTAssertEqual(place, LeavePlace(coordinate: bushHouse, name: "Bush House", source: .search))
        // A name that only shares a word is not the place; nothing near is "not found".
        XCTAssertNil(LeaveShell.pick(Array(candidates.prefix(2)), query: query, center: center, anchors: [home], source: .search))
        // Never beyond 30 km of the region's centre, whatever the anchors say.
        let distant = [LeavePlaceCandidate(name: "Bush House", address: nil, coordinate: tooFarFromTheRegion)]
        XCTAssertNil(LeaveShell.pick(distant, query: query, center: center, anchors: [tooFarFromTheRegion], source: .geocode))
        // The campus is an anchor too; a candidate without a name takes the query's own words.
        let campusQuery = LeavePlaceQuery(search: "Harland College London", match: "Harland College London", campus: true)
        let unnamed = [LeavePlaceCandidate(name: nil, address: "Harland College London, Strand", coordinate: bushHouse)]
        XCTAssertEqual(LeaveShell.pick(unnamed, query: campusQuery, center: LeaveShell.centralLondon, anchors: [coventGarden],
                                       source: .campus)?.name, "Harland College London")

        // The region: the fix, else the campus, else central London.
        XCTAssertEqual(LeaveShell.searchCenter(fix: home, campus: coventGarden), home)
        XCTAssertEqual(LeaveShell.searchCenter(fix: nil, campus: coventGarden), coventGarden)
        XCTAssertEqual(LeaveShell.searchCenter(fix: nil, campus: nil), LeaveShell.centralLondon)
        XCTAssertEqual(LeaveShell.searchSpanDegrees, 0.25)
    }

    func testPlaceBookKeepsThirtyDaysAndTwoHundredPlaces() {
        var book = LeavePlaceBook()
        let day0 = t("09:00")
        let bush = LeavePlace(coordinate: bushHouse, name: "Bush House", source: .search)
        book.save(bush, for: "Bush House, Strand Campus", now: day0)
        // The key is the normalised query: case, accents, spaces and punctuation do not matter.
        XCTAssertEqual(LeaveShell.placeKey("  Bush  House,  Strand CAMPUS "), LeaveShell.placeKey("bush house strand campus"))
        XCTAssertEqual(LeaveShell.placeKey("Café Nero"), "cafe nero")
        XCTAssertEqual(book.place(for: "bush house strand campus", now: day0.addingTimeInterval(29 * 86_400)), bush)
        XCTAssertNil(book.place(for: "Bush House, Strand Campus", now: day0.addingTimeInterval(31 * 86_400)), "30 days at most")
        XCTAssertEqual(LeavePlaceBook.maxAge, 30 * 86_400)
        XCTAssertEqual(LeavePlaceBook.capacity, 200)

        // 200 places at most: the oldest goes first; saving a place again refreshes it.
        var full = LeavePlaceBook()
        for i in 0..<200 {
            full.save(LeavePlace(coordinate: bushHouse, name: "Place \(i)", source: .search), for: "place \(i)",
                      now: day0.addingTimeInterval(Double(i)))
        }
        full.save(LeavePlace(coordinate: bushHouse, name: "Place 0", source: .search), for: "place 0", now: day0.addingTimeInterval(500))
        full.save(LeavePlace(coordinate: coventGarden, name: "Covent Garden", source: .geocode), for: "Covent Garden",
                  now: day0.addingTimeInterval(600))
        XCTAssertEqual(full.count, 200)
        XCTAssertNotNil(full.place(for: "place 0", now: day0.addingTimeInterval(700)), "refreshed, so kept")
        XCTAssertNil(full.place(for: "place 1", now: day0.addingTimeInterval(700)), "the oldest went")
        XCTAssertNotNil(full.place(for: "covent garden", now: day0.addingTimeInterval(700)))
        // Expired places go before the cap counts.
        var aging = LeavePlaceBook()
        aging.save(bush, for: "Bush House", now: day0)
        aging.save(bush, for: "Strand", now: day0.addingTimeInterval(31 * 86_400))
        XCTAssertEqual(aging.count, 1)
    }

    // MARK: - Location (design §6.10, critique G)

    func testLocationAsksWhenInUseThenAlwaysAndMapsAccess() {
        XCTAssertEqual(LeaveShell.locationAsk(active: true, auth: .notDetermined, askedAlways: false), .whenInUse)
        XCTAssertEqual(LeaveShell.locationAsk(active: true, auth: .whenInUse, askedAlways: false), .always)
        XCTAssertNil(LeaveShell.locationAsk(active: true, auth: .whenInUse, askedAlways: true), "Always is asked once a launch")
        XCTAssertNil(LeaveShell.locationAsk(active: true, auth: .always, askedAlways: false))
        XCTAssertNil(LeaveShell.locationAsk(active: true, auth: .denied, askedAlways: false), "a refusal is his; Settings links iOS")
        XCTAssertNil(LeaveShell.locationAsk(active: false, auth: .notDetermined, askedAlways: false), "Time to leave off asks nothing")

        XCTAssertEqual(LeaveShell.locationAccess(auth: .always, precise: true), .allowed)
        XCTAssertEqual(LeaveShell.locationAccess(auth: .whenInUse, precise: true), .allowed)
        XCTAssertEqual(LeaveShell.locationAccess(auth: .whenInUse, precise: false), .preciseOff)
        XCTAssertEqual(LeaveShell.locationAccess(auth: .notDetermined, precise: true), .off)
        XCTAssertEqual(LeaveShell.locationAccess(auth: .denied, precise: true), .off)

        // A CoreLocation reading with no valid accuracy, or off the globe, is no fix.
        XCTAssertEqual(LeaveShell.fix(latitude: 51.529, longitude: -0.1255, accuracy: 25, at: t("09:00")),
                       LeaveFix(coordinate: LeaveCoordinate(51.529, -0.1255), accuracy: 25, at: t("09:00")))
        XCTAssertNil(LeaveShell.fix(latitude: 51.529, longitude: -0.1255, accuracy: -1, at: t("09:00")))
        XCTAssertNil(LeaveShell.fix(latitude: 91, longitude: -0.1255, accuracy: 25, at: t("09:00")))

        // `leave_fix.acc`: a bucket, never the fix.
        XCTAssertEqual([12, 50, 51, 100, 101, 300, 301].map { LeaveShell.accuracyBucket($0) }, ["50", "50", "100", "100", "300", "300", "more"])
    }

    func testTheLastFixIsKeptThirtyMinutesAtMost() {
        // Design §6.11: his location stays in memory only as the last fix, 30 min or younger.
        let fix = LeaveFix(coordinate: home, accuracy: 25, at: t("09:00"))
        XCTAssertEqual(LeaveShell.fixKeptFor, 30 * 60)
        XCTAssertEqual(LeaveShell.keptFix(fix, now: t("09:00")), fix)
        XCTAssertEqual(LeaveShell.keptFix(fix, now: t("09:30")), fix, "30 min old: kept")
        XCTAssertNil(LeaveShell.keptFix(fix, now: t("09:30", 1)), "older: gone")
        XCTAssertNil(LeaveShell.keptFix(nil, now: t("09:00")))
    }

    func testMotionMinutesAreTheLastThreeMinutesOldestFirst() {
        let now = t("09:40")
        XCTAssertEqual(LeaveShell.activity(stationary: true, walking: true, running: false, cycling: false, automotive: true), .automotive)
        XCTAssertEqual(LeaveShell.activity(stationary: false, walking: true, running: true, cycling: false, automotive: false), .running)
        XCTAssertEqual(LeaveShell.activity(stationary: false, walking: true, running: false, cycling: false, automotive: false), .walking)
        XCTAssertEqual(LeaveShell.activity(stationary: true, walking: false, running: false, cycling: false, automotive: false), .stationary)
        XCTAssertEqual(LeaveShell.activity(stationary: false, walking: false, running: false, cycling: false, automotive: false), .unknown)
        // The activity in effect in the middle of each of the last three minutes.
        let samples: [(start: Date, activity: LeaveActivity)] = [
            (now.addingTimeInterval(-600), .stationary), (now.addingTimeInterval(-130), .walking), (now.addingTimeInterval(-70), .automotive),
        ]
        XCTAssertEqual(LeaveShell.motionMinutes(samples, now: now), [.stationary, .walking, .automotive])
        XCTAssertEqual(LeaveShell.motionMinutes([], now: now), [.unknown, .unknown, .unknown])
        XCTAssertEqual(LeaveShell.motionMinutes(samples.reversed(), now: now), [.stationary, .walking, .automotive], "any order in")
    }

    // MARK: - The calendar mirror's small rules (critique B14)

    func testHolidaySubscriptionsAndFirstLines() {
        XCTAssertTrue(LeaveShell.isHolidayCalendar(title: "UK Holidays", subscribed: true))
        XCTAssertTrue(LeaveShell.isHolidayCalendar(title: "Holidays in United Kingdom", subscribed: true))
        XCTAssertFalse(LeaveShell.isHolidayCalendar(title: "Lecture Timetable", subscribed: true), "a timetable ICS stays in")
        XCTAssertFalse(LeaveShell.isHolidayCalendar(title: "Holiday plans", subscribed: false), "his own calendar")
        XCTAssertFalse(LeaveShell.isHolidayCalendar(title: nil, subscribed: true))
        XCTAssertEqual(LeaveShell.firstLine("Bush House\nStrand, London WC2B 4BG"), "Bush House")
        XCTAssertEqual(LeaveShell.firstLine("  Bush House  "), "Bush House")
        XCTAssertNil(LeaveShell.firstLine("\n"))
        XCTAssertNil(LeaveShell.firstLine(nil))
    }
}
