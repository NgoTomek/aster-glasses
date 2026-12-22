// Wave 2 leave-now L4 (docs/wave2/leave-now-design.md §6.2, §6.5, §6.7, Appendix B, critique B3, B6, F1): the planner
// and the stages. The leave time from the walk or the transit departure; the auto choice; TfL's pick; one transit source
// in London; the stage edges; walking, riding and the distance rules with accuracy; back-to-back events, also through
// the trips read; the UK clock change; the check cadence and each input's freshness. Synthetic trips, routes and
// public-landmark coordinates only. Nothing here is hardware-verified.

import XCTest

final class LeavePlannerTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026: London wall time is UTC.
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let kingsCross = LeaveCoordinate(51.5308, -0.1238)
    private let coventGarden = LeaveCoordinate(51.5129, -0.1243)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    private let somersetHouse = LeaveCoordinate(51.5110, -0.1174)
    private let cambridge = LeaveCoordinate(52.2053, 0.1218)
    private let cambridgeStation = LeaveCoordinate(52.1943, 0.1373)

    private func t(_ hhmm: String, on day: LocalDay? = nil) -> Date { (day ?? monday).at(hhmm, in: london)! }
    private func iso(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }
    private func plus(_ d: Date, minutes: Double) -> Date { d.addingTimeInterval(minutes * 60) }

    private func settings(_ mode: LeaveMode = .auto, walkMax: Int = 20, early: Int = 5, headsUp: Int = 5, tfl: Bool = true,
                          platform: Bool = false) -> LeaveSettings {
        var x = ExperienceSettings()
        x.leaveMode = mode
        x.leaveWalkMaxMinutes = walkMax
        x.leaveEarlyMinutes = early
        x.leaveHeadsUpMinutes = headsUp
        x.leaveTfL = tfl
        x.flagLeavePlatform = platform
        return LeaveSettings(x)
    }

    private func trip(_ title: String = "ML lecture", start: Date, end: Date? = nil, key: String = "trip-ml",
                      askOnly: Bool = false) -> LeaveTrip {
        LeaveTrip(key: key, title: title, start: start, end: end, placeText: "Bush House", source: .calendar, askOnly: askOnly)
    }

    private func place(_ c: LeaveCoordinate? = nil) -> LeavePlace {
        LeavePlace(coordinate: c ?? bushHouse, name: "Bush House", source: .geo)
    }

    private func walk(_ minutes: Double, checked: Date) -> LeaveRoute {
        LeaveRoute(kind: .walk, travelSeconds: minutes * 60, provider: .mapkitWalk, checkedAt: checked)
    }

    private func mapkitTransit(depart: Date, minutes: Double, checked: Date) -> LeaveRoute {
        LeaveRoute(kind: .transit, travelSeconds: minutes * 60, departAt: depart, arriveAt: plus(depart, minutes: minutes),
                   provider: .mapkitTransit, checkedAt: checked)
    }

    /// A TfL journey: a walk to the stop, then one ride.
    private func journey(_ start: String, _ arrive: String, walkMinutes: Double = 6, mode: TransitMode = .tube,
                         line: String = "piccadilly", name: String = "Piccadilly", on day: LocalDay? = nil) -> TransitJourney {
        let s = t(start, on: day), a = t(arrive, on: day)
        return TransitJourney(startAt: s, arriveAt: a, legs: [
            TransitLeg(mode: .walking, durationSeconds: walkMinutes * 60, departAt: s),
            TransitLeg(mode: mode, lineId: line, lineName: name, durationSeconds: a.timeIntervalSince(s) - walkMinutes * 60,
                       departAt: plus(s, minutes: walkMinutes), fromName: "King's Cross St. Pancras Underground Station",
                       fromNaptan: "940GZZLUKSX", directions: ["Heathrow Terminal 5"]),
        ])
    }

    private func fixAt(_ c: LeaveCoordinate, accuracy: Double = 20, at: Date) -> LeaveFix {
        LeaveFix(coordinate: c, accuracy: accuracy, at: at)
    }

    private func inputs(_ trip: LeaveTrip, walk: LeaveRoute? = nil, tfl: [TransitJourney]? = nil, tflChecked: Date? = nil,
                        mapkit: LeaveRoute? = nil, fix: LeaveFix? = nil, origin: LeaveFix? = nil, place: LeavePlace? = nil,
                        statuses: [LineStatus] = [], motion: [LeaveActivity] = [], others: [LeaveTrip] = []) -> LeavePlanInputs {
        LeavePlanInputs(trip: trip, place: place ?? self.place(), fix: fix, origin: origin, walk: walk,
                        tfl: tfl.map { LeaveJourneys(journeys: $0, checkedAt: tflChecked ?? trip.start) }, mapkitTransit: mapkit,
                        statuses: statuses, motion: motion, others: others)
    }

    private func plan(_ i: LeavePlanInputs, _ s: LeaveSettings? = nil, now: Date) -> LeavePlan? {
        LeavePlanner.plan(i, settings: s ?? settings(), now: now).plan
    }

    // MARK: - Leave time and the choice

    func testLeaveTimeMath() throws {
        let lecture = trip(start: t("10:00"), end: t("11:00"))
        let now = t("09:00")
        // leaveAt = start − early − walk, rounded down to the minute: 10:00 − 5 min − 13 min 20 s = 09:41:40 → 09:41.
        let p = try XCTUnwrap(plan(inputs(lecture, walk: walk(13 + 20.0 / 60, checked: t("08:59"))), now: now))
        XCTAssertEqual(p.leaveAt, t("09:41"))
        XCTAssertEqual(p.arriveBy, t("09:55"))
        XCTAssertEqual(p.route.kind, .walk)
        XCTAssertEqual(p.route.travelMinutes, 14)
        XCTAssertEqual(p.etaArrive, t("09:55"), "09:41 + 13 min 20 s, rounded up to the minute")
        XCTAssertEqual(p.lateMinutes, 0)
        XCTAssertEqual(p.checkedAt, t("08:59"), "the route's own checked time")
        XCTAssertEqual(p.stage, .later)
        XCTAssertEqual(p.trip, lecture)
        XCTAssertFalse(p.backToBack)
        // Either side of a whole minute.
        XCTAssertEqual(plan(inputs(lecture, walk: walk(14, checked: now)), now: now)?.leaveAt, t("09:41"))
        XCTAssertEqual(plan(inputs(lecture, walk: walk(14 + 1.0 / 60, checked: now)), now: now)?.leaveAt, t("09:40"))
        XCTAssertEqual(plan(inputs(lecture, walk: walk(14, checked: now)), settings(early: 0), now: now)?.leaveAt, t("09:46"))

        // A transit trip leaves at its departure: TfL's startDateTime, MapKit's expectedDepartureDate (rounded down).
        let tube = try XCTUnwrap(plan(inputs(lecture, walk: walk(35, checked: now), tfl: [journey("09:28", "09:54")], tflChecked: now,
                                             fix: fixAt(kingsCross, at: now), place: place(coventGarden)), now: now))
        XCTAssertEqual(tube.route.provider, .tfl)
        XCTAssertEqual(tube.leaveAt, t("09:28"))
        XCTAssertEqual(tube.etaArrive, t("09:54"))
        let bus = try XCTUnwrap(plan(inputs(lecture, walk: walk(35, checked: now),
                                            mapkit: mapkitTransit(depart: t("09:30").addingTimeInterval(30), minutes: 20, checked: now)),
                                     now: now))
        XCTAssertEqual(bus.route.provider, .mapkitTransit)
        XCTAssertEqual(bus.leaveAt, t("09:30"))

        // Late: leaving at 09:50 with 13 min 20 s to walk arrives 10:04 (rounded up), 4 min late. The leave time stays.
        let late = try XCTUnwrap(plan(inputs(lecture, walk: walk(13 + 20.0 / 60, checked: t("09:49"))), now: t("09:50")))
        XCTAssertEqual(late.stage, .late)
        XCTAssertEqual(late.leaveAt, t("09:41"))
        XCTAssertEqual(late.etaArrive, t("10:04"))
        XCTAssertEqual(late.lateMinutes, 4)
        // A missed train: the arrival comes from the next journey TfL listed that he can still catch.
        let missed = try XCTUnwrap(plan(inputs(lecture, walk: walk(35, checked: now),
                                               tfl: [journey("09:28", "09:54"), journey("09:36", "10:02"), journey("09:44", "10:10")],
                                               tflChecked: now, fix: fixAt(kingsCross, at: now), place: place(coventGarden)),
                                        now: t("09:32")))
        XCTAssertEqual(missed.leaveAt, t("09:28"))
        XCTAssertEqual(missed.stage, .late)
        XCTAssertEqual(missed.etaArrive, t("10:02"), "the 09:36, not the 09:28 ride 4 min later")
        XCTAssertEqual(missed.lateMinutes, 2)

        // No fix and no route yet: location not ready.
        XCTAssertEqual(LeavePlanner.plan(inputs(lecture), settings: settings(), now: now), .unavailable(.locationNotReady))
    }

    func testAutoModeChoice() {
        let now = t("09:00")
        func w(_ minutes: Double) -> LeaveRoute { walk(minutes, checked: now) }
        func tr(_ minutes: Double) -> LeaveRoute { mapkitTransit(depart: plus(t("09:55"), minutes: -minutes), minutes: minutes, checked: now) }
        let auto = settings()
        // Walk when walking takes up to walkMax (20 min).
        XCTAssertEqual(LeavePlanner.choose(walk: w(20), transit: tr(8), settings: auto)?.kind, .walk)
        // Past it, transit only when it is 3 min or more faster.
        XCTAssertEqual(LeavePlanner.choose(walk: w(25), transit: tr(21), settings: auto)?.kind, .transit)
        XCTAssertEqual(LeavePlanner.choose(walk: w(25), transit: tr(22), settings: auto)?.kind, .transit)
        XCTAssertEqual(LeavePlanner.choose(walk: w(25), transit: tr(23), settings: auto)?.kind, .walk)
        // Otherwise walk up to 60 min; past that, no route (no card).
        XCTAssertEqual(LeavePlanner.choose(walk: w(60), transit: nil, settings: auto)?.kind, .walk)
        XCTAssertNil(LeavePlanner.choose(walk: w(61), transit: nil, settings: auto))
        XCTAssertNil(LeavePlanner.choose(walk: w(70), transit: tr(68), settings: auto))
        XCTAssertEqual(LeavePlanner.choose(walk: nil, transit: tr(30), settings: auto)?.kind, .transit)
        XCTAssertNil(LeavePlanner.choose(walk: nil, transit: nil, settings: auto))
        XCTAssertEqual(LeavePlanner.choose(walk: w(25), transit: tr(10), settings: settings(walkMax: 30))?.kind, .walk)
        // Walk mode: walking up to 60 min, never transit.
        XCTAssertEqual(LeavePlanner.choose(walk: w(50), transit: tr(10), settings: settings(.walk))?.kind, .walk)
        XCTAssertNil(LeavePlanner.choose(walk: w(61), transit: tr(10), settings: settings(.walk)))
        // Transit mode: transit, else walking up to 60 min.
        XCTAssertEqual(LeavePlanner.choose(walk: w(10), transit: tr(30), settings: settings(.transit))?.kind, .transit)
        XCTAssertEqual(LeavePlanner.choose(walk: w(45), transit: nil, settings: settings(.transit))?.kind, .walk)
        XCTAssertNil(LeavePlanner.choose(walk: w(61), transit: nil, settings: settings(.transit)))
        // Through the planner, no route is a reason, not a plan.
        XCTAssertEqual(LeavePlanner.plan(inputs(trip(start: t("10:00")), walk: w(70)), settings: auto, now: now),
                       .unavailable(.noRoute))
    }

    func testTfLPickIsLatestStartArrivingInTime() throws {
        let arriveBy = t("09:55")
        let sample = [journey("09:24", "09:51"), journey("09:25", "09:52"), journey("09:28", "09:54")]
        let pick = try XCTUnwrap(LeavePlanner.pickJourney(sample, arriveBy: arriveBy))
        XCTAssertEqual(pick.journey.startAt, t("09:28"))
        XCTAssertFalse(pick.late)
        // A later start that arrives after the arrive-by time is not in time.
        XCTAssertEqual(LeavePlanner.pickJourney(sample + [journey("09:30", "09:58")], arriveBy: arriveBy)?.journey.startAt, t("09:28"))
        // Equal starts: the shorter walk.
        let shortWalk = journey("09:28", "09:53", walkMinutes: 4)
        XCTAssertEqual(LeavePlanner.pickJourney(sample + [shortWalk], arriveBy: arriveBy)?.journey, shortWalk)
        XCTAssertEqual(LeavePlanner.pickJourney([shortWalk] + sample, arriveBy: arriveBy)?.journey, shortWalk)
        // None in time: the earliest arrival, which means late.
        let none = try XCTUnwrap(LeavePlanner.pickJourney(sample, arriveBy: t("09:50")))
        XCTAssertEqual(none.journey.startAt, t("09:24"))
        XCTAssertTrue(none.late)
        XCTAssertNil(LeavePlanner.pickJourney([], arriveBy: arriveBy))
        // A walking-only journey is the walk's business, never TfL's transit.
        let onFoot = TransitJourney(startAt: t("09:35"), arriveAt: t("09:55"),
                                    legs: [TransitLeg(mode: .walking, durationSeconds: 1200, departAt: t("09:35"))])
        XCTAssertEqual(LeavePlanner.pickJourney(sample + [onFoot], arriveBy: arriveBy)?.journey.startAt, t("09:28"))
        XCTAssertNil(LeavePlanner.pickJourney([onFoot], arriveBy: arriveBy))

        // Through the planner: a 10:00 seminar, 5 min early, so arrive by 09:55 and leave at 09:28 on the Piccadilly line.
        let now = t("09:00")
        let good = LineStatus(lineId: "piccadilly", lineName: "Piccadilly", mode: .tube, severity: 10, description: "Good Service",
                              checkedAt: now)
        let elsewhere = LineStatus(lineId: "central", lineName: "Central", mode: .tube, severity: 6, description: "Severe Delays",
                                   checkedAt: now)
        let p = try XCTUnwrap(plan(inputs(trip("Seminar", start: t("10:00")), walk: walk(40, checked: now), tfl: sample,
                                          tflChecked: t("08:58"), fix: fixAt(kingsCross, at: now), place: place(coventGarden),
                                          statuses: [good, elsewhere]), now: now))
        XCTAssertEqual(p.leaveAt, t("09:28"))
        XCTAssertEqual(p.arriveBy, t("09:55"))
        XCTAssertEqual(p.etaArrive, t("09:54"))
        XCTAssertEqual(p.route.kind, .transit)
        XCTAssertEqual(p.route.provider, .tfl)
        XCTAssertEqual(p.route.departAt, t("09:28"))
        XCTAssertEqual(p.route.arriveAt, t("09:54"))
        XCTAssertEqual(p.route.travelMinutes, 26)
        XCTAssertEqual(p.route.legs.compactMap(\.lineId), ["piccadilly"])
        XCTAssertEqual(p.route.walkToFirstStop, 360)
        XCTAssertEqual(p.checkedAt, t("08:58"), "TfL's own answer time")
        XCTAssertEqual(p.statuses, [good], "only the route's own lines")
        XCTAssertEqual(p.stage, .soon)
    }

    func testOneTransitSourceInLondon() {
        let now = t("09:00")
        let seminar = trip("Seminar", start: t("10:00"))
        let inTown = inputs(seminar, walk: walk(40, checked: now), tfl: [journey("09:28", "09:54")], tflChecked: now,
                            mapkit: mapkitTransit(depart: t("09:31"), minutes: 22, checked: now), fix: fixAt(kingsCross, at: now),
                            place: place(coventGarden))
        // In London with TfL on: TfL, and MapKit transit only when TfL failed (critique F1: no cross-check).
        XCTAssertEqual(plan(inTown, now: now)?.route.provider, .tfl)
        var failed = inTown
        failed.tfl = nil
        XCTAssertEqual(plan(failed, now: now)?.route.provider, .mapkitTransit)
        var empty = inTown
        empty.tfl = LeaveJourneys(journeys: [], checkedAt: now)
        XCTAssertEqual(plan(empty, now: now)?.route.provider, .mapkitTransit)
        XCTAssertEqual(plan(inTown, settings(tfl: false), now: now)?.route.provider, .mapkitTransit, "TfL off: Apple Maps only")
        // Outside the London box: MapKit transit whatever TfL said; both ends must be inside.
        var away = inTown
        away.fix = fixAt(cambridge, at: now)
        away.place = place(cambridgeStation)
        XCTAssertEqual(plan(away, now: now)?.route.provider, .mapkitTransit)
        var toOxford = inTown
        toOxford.place = place(LeaveCoordinate(51.7520, -1.2577))
        XCTAssertEqual(plan(toOxford, now: now)?.route.provider, .mapkitTransit)
        var fromCambridge = inTown
        fromCambridge.fix = fixAt(cambridge, at: now)
        XCTAssertEqual(plan(fromCambridge, now: now)?.route.provider, .mapkitTransit, "the start must be in the box too")

        // The box: lat 51.28 to 51.70, lon −0.52 to 0.34.
        XCTAssertTrue(LeavePlanner.inLondon(LeaveCoordinate(51.28, -0.52)))
        XCTAssertTrue(LeavePlanner.inLondon(LeaveCoordinate(51.70, 0.34)))
        XCTAssertFalse(LeavePlanner.inLondon(LeaveCoordinate(51.71, 0)))
        XCTAssertFalse(LeavePlanner.inLondon(LeaveCoordinate(51.27, 0)))
        XCTAssertFalse(LeavePlanner.inLondon(LeaveCoordinate(51.5, 0.35)))
        XCTAssertFalse(LeavePlanner.inLondon(LeaveCoordinate(51.5, -0.53)))

        // The fetches follow the same rule: one transit source.
        let fresh = inputs(seminar, fix: fixAt(kingsCross, at: now), place: place(coventGarden))
        XCTAssertEqual(LeavePlanner.needsRoute(fresh, settings: settings(), now: now, inWindow: false),
                       LeaveRouteNeeds(walk: true, tfl: true, mapkitTransit: false))
        XCTAssertEqual(LeavePlanner.needsRoute(fresh, settings: settings(), now: now, inWindow: false, tflFailed: true),
                       LeaveRouteNeeds(walk: true, tfl: false, mapkitTransit: true))
        XCTAssertEqual(LeavePlanner.needsRoute(fresh, settings: settings(tfl: false), now: now, inWindow: false),
                       LeaveRouteNeeds(walk: true, tfl: false, mapkitTransit: true))
        var freshAway = fresh
        freshAway.fix = fixAt(cambridge, at: now)
        freshAway.place = place(cambridgeStation)
        XCTAssertEqual(LeavePlanner.needsRoute(freshAway, settings: settings(), now: now, inWindow: false),
                       LeaveRouteNeeds(walk: true, tfl: false, mapkitTransit: true))
        var freshIntoTown = fresh
        freshIntoTown.fix = fixAt(cambridge, at: now)
        XCTAssertEqual(LeavePlanner.needsRoute(freshIntoTown, settings: settings(), now: now, inWindow: false),
                       LeaveRouteNeeds(walk: true, tfl: false, mapkitTransit: true))
        // TfL answered with nothing to ride: MapKit transit is asked for while that answer is fresh.
        var nothing = fresh
        nothing.tfl = LeaveJourneys(journeys: [], checkedAt: now)
        XCTAssertEqual(LeavePlanner.needsRoute(nothing, settings: settings(), now: now, inWindow: false),
                       LeaveRouteNeeds(walk: true, tfl: false, mapkitTransit: true))
    }

    // MARK: - Stages

    func testStageBoundaries() {
        let leave = t("09:41"), start = t("10:00")
        func stage(_ now: Date, headsUp: Int = 5, underway: Bool = false, there: Bool = false) -> LeaveStage {
            LeavePlanner.stage(leaveAt: leave, start: start, now: now, headsUpMinutes: headsUp, underway: underway, there: there)
        }
        func before(_ hhmm: String) -> Date { t(hhmm).addingTimeInterval(-1) }
        XCTAssertEqual(stage(before("09:11")), .later)
        XCTAssertEqual(stage(t("09:11")), .soon)
        XCTAssertEqual(stage(before("09:36")), .soon)
        XCTAssertEqual(stage(t("09:36")), .headsUp)
        XCTAssertEqual(stage(before("09:41")), .headsUp)
        XCTAssertEqual(stage(t("09:41")), .now)
        XCTAssertEqual(stage(before("09:44")), .now)
        XCTAssertEqual(stage(t("09:44")), .late)
        XCTAssertEqual(stage(before("10:15")), .late)
        XCTAssertEqual(stage(t("10:15")), .gone)
        // The heads-up minutes move only that edge.
        XCTAssertEqual(stage(before("09:39"), headsUp: 2), .soon)
        XCTAssertEqual(stage(t("09:39"), headsUp: 2), .headsUp)
        // There beats everything but gone; underway counts from the active window on, and is never late.
        XCTAssertEqual(stage(t("09:00"), there: true), .there)
        XCTAssertEqual(stage(t("10:15"), there: true), .gone)
        XCTAssertEqual(stage(t("09:20"), underway: true), .underway)
        XCTAssertEqual(stage(t("09:50"), underway: true), .underway)
        XCTAssertEqual(stage(before("09:11"), underway: true), .later, "before the window, a move means nothing yet")
        // The active window: leave − 30 min to min(start, leave + 15 min).
        XCTAssertEqual(LeavePlanner.activeWindow(leaveAt: leave, start: start), t("09:11")...t("09:56"))
        XCTAssertEqual(LeavePlanner.activeWindow(leaveAt: t("09:50"), start: start), t("09:20")...t("10:00"))
    }

    func testWalkingAloneNeverSuppressesTheHeadsUp() throws {
        let lecture = trip(start: t("10:00"))
        let home = fixAt(kingsCross, at: t("09:36"))
        let walking: [LeaveActivity] = [.walking, .walking, .walking]
        // Walking round the flat at the heads-up: still the heads-up.
        let p = try XCTUnwrap(plan(inputs(lecture, walk: walk(14, checked: t("09:35")), fix: home, origin: home, motion: walking),
                                   now: t("09:37")))
        XCTAssertEqual(p.stage, .headsUp)
        XCTAssertFalse(LeavePlanner.underway(origin: home, fix: home, motion: walking, regionExit: false))
        // Walking only holds back the "Leave now" follow-up (the push policy reads it).
        XCTAssertTrue(LeavePlanner.isWalking(walking))
        XCTAssertFalse(LeavePlanner.isWalking([.walking, .stationary, .stationary]))
        // At the leave time it stays "now", never underway.
        XCTAssertEqual(plan(inputs(lecture, walk: walk(14, checked: t("09:41")), fix: home, origin: home, motion: walking),
                            now: t("09:42"))?.stage, .now)
    }

    func testAutomotiveCountsAsUnderway() throws {
        func riding(_ motion: [LeaveActivity]) -> Bool {
            LeavePlanner.underway(origin: nil, fix: nil, motion: motion, regionExit: false)
        }
        XCTAssertTrue(riding([.stationary, .automotive, .automotive]))
        XCTAssertTrue(riding([.cycling, .running, .walking]))
        XCTAssertFalse(riding([.automotive, .stationary, .stationary]))
        XCTAssertFalse(riding([.walking, .automotive, .walking]))
        XCTAssertFalse(riding([.automotive, .automotive, .stationary, .stationary, .stationary]), "only the last 3 minutes count")
        XCTAssertTrue(LeavePlanner.underway(origin: nil, fix: nil, motion: [], regionExit: true), "a start-region exit")

        // On the bus at the heads-up: underway, and the arrival comes from the route left to go.
        let p = try XCTUnwrap(plan(inputs(trip(start: t("10:00")), walk: walk(10, checked: t("09:44")),
                                          fix: fixAt(kingsCross, at: t("09:44")), motion: [.automotive, .automotive, .stationary]),
                                   now: t("09:45")))
        XCTAssertEqual(p.stage, .underway)
        XCTAssertEqual(p.etaArrive, t("09:55"))
        XCTAssertEqual(p.lateMinutes, 0)
    }

    func testAccuracyIsInTheDistanceRules() {
        let metre = 1 / 111_195.08   // degrees of latitude per metre on the mean Earth radius
        func north(_ c: LeaveCoordinate, _ metres: Double) -> LeaveCoordinate {
            LeaveCoordinate(c.latitude + metres * metre, c.longitude)
        }
        let now = t("09:40")
        let origin = fixAt(kingsCross, accuracy: 10, at: t("09:20"))
        func moved(_ metres: Double, accuracy: Double) -> Bool {
            LeavePlanner.underway(origin: origin, fix: fixAt(north(kingsCross, metres), accuracy: accuracy, at: now), motion: [],
                                  regionExit: false)
        }
        // Underway needs distance − accuracy ≥ 200 m.
        XCTAssertTrue(moved(250, accuracy: 49))
        XCTAssertFalse(moved(250, accuracy: 51))
        XCTAssertFalse(moved(199, accuracy: 0))
        XCTAssertTrue(moved(201, accuracy: 0))
        // There needs distance + accuracy ≤ 150 m.
        func near(_ metres: Double, accuracy: Double) -> Bool {
            LeavePlanner.there(place: bushHouse, fix: fixAt(north(bushHouse, metres), accuracy: accuracy, at: now), regionEnter: false)
        }
        XCTAssertTrue(near(100, accuracy: 49))
        XCTAssertFalse(near(100, accuracy: 51))
        XCTAssertFalse(near(300, accuracy: 150), "a 150 m fix 300 m away is never there")
        XCTAssertTrue(LeavePlanner.there(place: bushHouse, fix: nil, regionEnter: true), "a destination-region entry")
        XCTAssertFalse(LeavePlanner.there(place: bushHouse, fix: nil, regionEnter: false))

        // Through the planner (leave 09:41).
        let lecture = trip(start: t("10:00"))
        XCTAssertEqual(plan(inputs(lecture, walk: walk(14, checked: now), fix: fixAt(north(bushHouse, 100), accuracy: 40, at: now),
                                   origin: origin), now: now)?.stage, .there)
        XCTAssertEqual(plan(inputs(lecture, walk: walk(14, checked: now), fix: fixAt(north(kingsCross, 400), accuracy: 30, at: now),
                                   origin: origin), now: now)?.stage, .underway)
        XCTAssertEqual(plan(inputs(lecture, walk: walk(14, checked: now), fix: fixAt(north(kingsCross, 220), accuracy: 30, at: now),
                                   origin: origin), now: now)?.stage, .headsUp, "220 − 30 = 190 m: fix noise, not a move")
    }

    // MARK: - Back-to-back (critique B6)

    func testBackToBackHeadsUpAtThePreviousEventsEnd() throws {
        let lectureA = trip("Lecture A", start: t("09:00"), end: t("10:00"), key: "trip-a")
        let seminarB = trip("Seminar B", start: t("10:00"), end: t("11:00"), key: "trip-b")
        let tenMinutes = walk(10, checked: t("09:30"))
        let i = inputs(seminarB, walk: tenMinutes, others: [lectureA, seminarB])
        // The leave time (10:00 − 5 − 10 = 09:45) falls inside lecture A: 0 early minutes, and he leaves when A ends.
        let p = try XCTUnwrap(plan(i, now: t("09:30")))
        XCTAssertTrue(p.backToBack, "the notices keep this trip's phone alert silent")
        XCTAssertEqual(p.previousEventEnd, t("10:00"))
        XCTAssertEqual(p.arriveBy, t("10:00"), "0 early minutes")
        XCTAssertEqual(p.leaveAt, t("10:00"), "not before A ends")
        XCTAssertEqual(p.etaArrive, t("10:10"))
        XCTAssertEqual(p.lateMinutes, 10)
        XCTAssertEqual(LeavePlanner.headsUpAt(p, settings: settings()), t("10:00"), "at A's end, not 09:55")
        // No heads-up while A runs (09:55 is 5 min before a 10:00 leave); it comes at A's end, and no "Leave now" or
        // "Running late" stage follows.
        XCTAssertEqual(plan(i, now: t("09:55"))?.stage, .soon)
        XCTAssertEqual(plan(i, now: t("10:00"))?.stage, .headsUp)
        XCTAssertEqual(plan(i, now: t("10:05"))?.stage, .headsUp)
        XCTAssertEqual(plan(i, now: t("10:14"))?.stage, .headsUp)
        XCTAssertEqual(plan(i, now: t("10:15"))?.stage, .gone)

        // A ends at 09:47, before the 0-early leave time (09:50): leave by 09:50, the heads-up at 09:47.
        let shortA = trip("Lecture A", start: t("09:00"), end: t("09:47"), key: "trip-a")
        let j = inputs(seminarB, walk: tenMinutes, others: [shortA])
        let pj = try XCTUnwrap(plan(j, now: t("09:30")))
        XCTAssertEqual(pj.leaveAt, t("09:50"))
        XCTAssertEqual(pj.previousEventEnd, t("09:47"))
        XCTAssertEqual(LeavePlanner.headsUpAt(pj, settings: settings()), t("09:47"))
        XCTAssertEqual(plan(j, now: t("09:46"))?.stage, .soon, "A still runs")
        XCTAssertEqual(plan(j, now: t("09:47"))?.stage, .headsUp)
        XCTAssertEqual(plan(j, now: t("09:52"))?.stage, .headsUp, "never now")
        XCTAssertEqual(plan(j, now: t("09:55"))?.stage, .headsUp, "never late")
        // The checks wake at A's end, the heads-up edge (not up to 60 s after it).
        XCTAssertEqual(LeavePlanner.nextCheck(plan: pj, now: t("09:46").addingTimeInterval(30), settings: settings()), t("09:47"))
        // With two earlier events around the leave time, the later end wins.
        let talk = trip("Talk", start: t("09:30"), end: t("09:52"), key: "trip-talk")
        let both = try XCTUnwrap(plan(inputs(seminarB, walk: tenMinutes, others: [talk, lectureA]), now: t("09:30")))
        XCTAssertEqual(both.previousEventEnd, t("10:00"))
        XCTAssertEqual(both.leaveAt, t("10:00"))

        // A ends exactly at the leave time: not back-to-back.
        let endsAtLeave = trip("Lecture A", start: t("09:00"), end: t("09:45"), key: "trip-a")
        let k = try XCTUnwrap(plan(inputs(seminarB, walk: tenMinutes, others: [endsAtLeave]), now: t("09:30")))
        XCTAssertFalse(k.backToBack)
        XCTAssertEqual(k.leaveAt, t("09:45"))
        XCTAssertEqual(k.arriveBy, t("09:55"))
        // Only another event he is attending: the trip itself and an ask-only occurrence never count.
        XCTAssertEqual(plan(inputs(seminarB, walk: tenMinutes, others: [seminarB]), now: t("09:30"))?.backToBack, false)
        let doubtful = trip("Lab", start: t("09:00"), end: t("10:00"), key: "trip-lab", askOnly: true)
        XCTAssertEqual(plan(inputs(seminarB, walk: tenMinutes, others: [doubtful]), now: t("09:30"))?.backToBack, false)

        // Transit: only a journey that leaves after A ends.
        let tube = inputs(seminarB, walk: walk(30, checked: t("09:30")),
                          tfl: [journey("09:40", "09:58", walkMinutes: 3), journey("10:02", "10:12", walkMinutes: 3)],
                          tflChecked: t("09:30"), fix: fixAt(kingsCross, at: t("09:30")), place: place(coventGarden),
                          others: [lectureA])
        let q = try XCTUnwrap(plan(tube, now: t("09:30")))
        XCTAssertTrue(q.backToBack)
        XCTAssertEqual(q.route.provider, .tfl)
        XCTAssertEqual(q.leaveAt, t("10:02"))
        XCTAssertEqual(q.etaArrive, t("10:12"))
        // MapKit transit too: a ride that leaves before A ends is dropped, so the 30 min walk it beat is the way.
        let bus = mapkitTransit(depart: t("09:40"), minutes: 18, checked: t("09:30"))
        let r = try XCTUnwrap(plan(inputs(seminarB, walk: walk(30, checked: t("09:30")), mapkit: bus, others: [lectureA]),
                                   now: t("09:30")))
        XCTAssertTrue(r.backToBack)
        XCTAssertEqual(r.route.kind, .walk)
        XCTAssertEqual(r.leaveAt, t("10:00"))
        XCTAssertEqual(r.etaArrive, t("10:30"))
        // With no walk to fall back on, that ride is kept, but it cannot arrive before he leaves: the same ride, later.
        let s = try XCTUnwrap(plan(inputs(seminarB, walk: walk(70, checked: t("09:30")), mapkit: bus, others: [lectureA]),
                                   now: t("09:30")))
        XCTAssertEqual(s.route.provider, .mapkitTransit)
        XCTAssertEqual(s.leaveAt, t("10:00"))
        XCTAssertEqual(s.etaArrive, t("10:18"), "10:00 + 18 min, not the 09:58 of a ride he cannot catch")
        XCTAssertEqual(s.lateMinutes, 18)
    }

    func testBackToBackThroughTheTripsRead() throws {
        // Critique B6 wired as the engine reads it: `others` is the trips read's `located` (the events he is already at,
        // and the trips). Lecture A 09:00-10:00 at Somerset House, seminar B at 10:00 at Bush House, 10 min walk.
        let lectureA = LeaveCalendarEvent(id: "a", title: "Lecture A", start: t("09:00"), end: t("10:00"), location: "Somerset House")
        let seminarB = LeaveCalendarEvent(id: "b", title: "Seminar B", start: t("10:00"), end: t("11:00"), location: "Bush House")
        func planB(at now: Date, locked: Bool = false) throws -> LeavePlan {
            let read = LeaveTrips.trips(calendar: locked ? [] : [lectureA, seminarB], timetable: [],
                                        previousCalendar: [lectureA, seminarB], protectedDataAvailable: !locked, now: now,
                                        zone: london)
            let b = try XCTUnwrap(read.trips.first { $0.title == "Seminar B" }, "no seminar trip")
            return try XCTUnwrap(plan(inputs(b, walk: walk(10, checked: now), fix: fixAt(somersetHouse, at: now),
                                             place: place(bushHouse), others: read.located), now: now))
        }
        let early = try planB(at: t("09:05"))
        XCTAssertTrue(early.backToBack)
        XCTAssertEqual(early.leaveAt, t("10:00"))
        XCTAssertEqual(early.stage, .later)
        // 09:40 (09:45 − 5 min, where the heads-up would land without the rule): A is no longer a trip, but he is in it.
        let mid = try planB(at: t("09:40"))
        XCTAssertTrue(mid.backToBack)
        XCTAssertEqual(mid.leaveAt, early.leaveAt, "the leave time does not move once A started")
        XCTAssertEqual(mid.arriveBy, t("10:00"))
        XCTAssertEqual(mid.stage, .soon, "no heads-up while A runs")
        XCTAssertEqual(try planB(at: t("09:59")).stage, .soon)
        // The heads-up at A's end, and still a heads-up after it: never now or late.
        let atEnd = try planB(at: t("10:00"))
        XCTAssertEqual(atEnd.stage, .headsUp)
        XCTAssertEqual(atEnd.leaveAt, t("10:00"))
        let after = try planB(at: t("10:05"))
        XCTAssertTrue(after.backToBack)
        XCTAssertEqual(after.stage, .headsUp)
        // A locked phone's empty read: the last real read stands in, so nothing changes.
        let locked = try planB(at: t("09:40"), locked: true)
        XCTAssertEqual(locked.leaveAt, t("10:00"))
        XCTAssertEqual(locked.stage, .soon)
    }

    // MARK: - The UK clock change

    func testDSTEndDay() throws {
        // Sun 25 Oct 2026: clocks go back at 02:00 BST (01:00 GMT). Leave times are instants; the London wall clock shows
        // them with that instant's offset.
        let sunday = LocalDay(year: 2026, month: 10, day: 25)
        func wall(_ d: Date) -> String { ScheduleClock.hhmm(d, in: london) }
        // A 10:00 (GMT) lecture, 14 min walk, 5 min early: 09:41, no hour error.
        let ten = sunday.at(hour: 10, minute: 0, in: london)
        XCTAssertEqual(ten, iso("2026-10-25T10:00:00Z"))
        let morning = iso("2026-10-25T08:00:00Z")
        let p = try XCTUnwrap(plan(inputs(trip(start: ten), walk: walk(14, checked: morning)), now: morning))
        XCTAssertEqual(p.leaveAt, iso("2026-10-25T09:41:00Z"))
        XCTAssertEqual(wall(p.leaveAt), "09:41")
        XCTAssertEqual(london.secondsFromGMT(for: p.leaveAt), 0)

        // Across the change: a 01:30 GMT start (the second 01:30), 40 min walk, 5 min early: leave at 00:45 GMT, which
        // is 01:45 BST (the first 01:45). 45 real minutes before the start, not 1 h 45 min.
        let night = iso("2026-10-25T01:30:00Z")
        let q = try XCTUnwrap(plan(inputs(trip(start: night), walk: walk(40, checked: iso("2026-10-25T00:00:00Z"))),
                                   now: iso("2026-10-25T00:00:00Z")))
        XCTAssertEqual(q.leaveAt, iso("2026-10-25T00:45:00Z"))
        XCTAssertEqual(wall(q.leaveAt), "01:45")
        XCTAssertEqual(london.secondsFromGMT(for: q.leaveAt), 3600)
        XCTAssertEqual(q.leaveAt.timeIntervalSince(night), -45 * 60)
        // The stages count real minutes through the repeated hour: 01:41 BST is 4 min before leaving, and 01:44 GMT
        // (the second 01:44) is 59 min after it: late, a minute before gone.
        func stage(_ now: String) -> LeaveStage {
            LeavePlanner.stage(leaveAt: q.leaveAt, start: night, now: iso(now), headsUpMinutes: 5, underway: false, there: false)
        }
        XCTAssertEqual(stage("2026-10-25T00:41:00Z"), .headsUp)
        XCTAssertEqual(stage("2026-10-25T01:44:00Z"), .late)
        XCTAssertEqual(stage("2026-10-25T01:45:00Z"), .gone)
        // The check cadence is real time too: 60 s inside the window.
        XCTAssertEqual(LeavePlanner.nextCheck(plan: q, now: iso("2026-10-25T00:30:00Z"), settings: settings()),
                       iso("2026-10-25T00:31:00Z"))

        // TfL's London-local times on that day (L13 parses them): the 09:28 journey leaves at 09:28 GMT.
        let tube = try XCTUnwrap(plan(inputs(trip("Seminar", start: ten), walk: walk(40, checked: morning),
                                             tfl: [journey("09:24", "09:51", on: sunday), journey("09:28", "09:54", on: sunday)],
                                             tflChecked: morning, fix: fixAt(kingsCross, at: morning), place: place(coventGarden)),
                                      now: morning))
        XCTAssertEqual(tube.leaveAt, iso("2026-10-25T09:28:00Z"))
        XCTAssertEqual(wall(tube.leaveAt), "09:28")
    }

    // MARK: - Cadence and freshness

    func testNextCheckCadenceAndFreshness() throws {
        let p = try XCTUnwrap(plan(inputs(trip(start: t("10:00")), walk: walk(14, checked: t("06:00"))), now: t("06:00")))
        XCTAssertEqual(p.leaveAt, t("09:41"))
        XCTAssertNil(p.previousEventEnd)
        XCTAssertEqual(LeavePlanner.headsUpAt(p, settings: settings()), t("09:36"))
        func next(_ now: Date) -> Date { LeavePlanner.nextCheck(plan: p, now: now, settings: settings()) }
        XCTAssertEqual(next(t("06:00")), t("06:15"), "more than 2 h before leaving: every 15 min")
        XCTAssertEqual(next(t("07:40")), t("07:55"))
        XCTAssertEqual(next(t("07:41")), t("07:46"), "within 2 h: every 5 min")
        XCTAssertEqual(next(t("09:08")), t("09:11"), "capped at the window's start")
        XCTAssertEqual(next(t("09:11")), t("09:12"), "in the active window: every 60 s")
        XCTAssertEqual(next(t("09:35").addingTimeInterval(30)), t("09:36"), "capped at the heads-up")
        XCTAssertEqual(next(t("09:40").addingTimeInterval(30)), t("09:41"), "capped at the leave time")
        XCTAssertEqual(next(t("09:43").addingTimeInterval(30)), t("09:44"), "capped at late")
        XCTAssertEqual(next(t("09:57")), t("10:02"), "after the window: every 5 min")
        XCTAssertEqual(next(t("10:12")), t("10:15"), "capped at gone")

        // A fix: 3 min old at most in the window (or with any motion), 15 min outside; 150 m / 300 m accurate.
        let now = t("09:30")
        func fix(age: Double, accuracy: Double = 50) -> LeaveFix {
            fixAt(kingsCross, accuracy: accuracy, at: now.addingTimeInterval(-age))
        }
        XCTAssertTrue(LeavePlanner.needsFix(nil, now: now, inWindow: true, moving: false))
        XCTAssertFalse(LeavePlanner.needsFix(fix(age: 179), now: now, inWindow: true, moving: false))
        XCTAssertTrue(LeavePlanner.needsFix(fix(age: 181), now: now, inWindow: true, moving: false))
        XCTAssertTrue(LeavePlanner.needsFix(fix(age: 60, accuracy: 151), now: now, inWindow: true, moving: false))
        XCTAssertFalse(LeavePlanner.needsFix(fix(age: 899, accuracy: 300), now: now, inWindow: false, moving: false))
        XCTAssertTrue(LeavePlanner.needsFix(fix(age: 901), now: now, inWindow: false, moving: false))
        XCTAssertTrue(LeavePlanner.needsFix(fix(age: 60, accuracy: 301), now: now, inWindow: false, moving: false))
        XCTAssertTrue(LeavePlanner.needsFix(fix(age: 181), now: now, inWindow: false, moving: true))
        XCTAssertTrue(LeavePlanner.isMoving([.stationary, .walking]))
        XCTAssertFalse(LeavePlanner.isMoving([.stationary, .unknown]))

        // Routes: walking 10 min in the window / 15 min outside; transit 3 / 15 min, TfL capped by its recommended age.
        let seminar = trip("Seminar", start: t("10:00"))
        func routes(walkAge: Double?, tflAge: Double? = nil, mapkitAge: Double? = nil, inTown: Bool = true) -> LeavePlanInputs {
            inputs(seminar, walk: walkAge.map { walk(30, checked: now.addingTimeInterval(-$0)) },
                   tfl: tflAge.map { _ in [journey("09:28", "09:54")] }, tflChecked: tflAge.map { now.addingTimeInterval(-$0) },
                   mapkit: mapkitAge.map { mapkitTransit(depart: t("09:33"), minutes: 22, checked: now.addingTimeInterval(-$0)) },
                   fix: fixAt(inTown ? kingsCross : cambridge, at: now), place: place(inTown ? coventGarden : cambridgeStation))
        }
        func needs(_ i: LeavePlanInputs, _ s: LeaveSettings? = nil, inWindow: Bool, tflMaxAge: Double? = nil) -> LeaveRouteNeeds {
            LeavePlanner.needsRoute(i, settings: s ?? settings(), now: now, inWindow: inWindow, tflMaxAge: tflMaxAge)
        }
        XCTAssertEqual(needs(routes(walkAge: 599, tflAge: 179), inWindow: true), LeaveRouteNeeds())
        XCTAssertEqual(needs(routes(walkAge: 601, tflAge: 179), inWindow: true), LeaveRouteNeeds(walk: true))
        XCTAssertEqual(needs(routes(walkAge: 60, tflAge: 181), inWindow: true), LeaveRouteNeeds(tfl: true))
        XCTAssertEqual(needs(routes(walkAge: 899, tflAge: 899), inWindow: false), LeaveRouteNeeds())
        XCTAssertEqual(needs(routes(walkAge: 901, tflAge: 901), inWindow: false), LeaveRouteNeeds(walk: true, tfl: true))
        XCTAssertEqual(needs(routes(walkAge: 60, tflAge: 301), inWindow: false, tflMaxAge: 300), LeaveRouteNeeds(tfl: true),
                       "TfL's recommendedMaxAgeMinutes caps it")
        XCTAssertEqual(needs(routes(walkAge: 60, mapkitAge: 181, inTown: false), inWindow: true), LeaveRouteNeeds(mapkitTransit: true))
        XCTAssertEqual(needs(routes(walkAge: 60, mapkitAge: 179, inTown: false), inWindow: true), LeaveRouteNeeds())
        // No transit fetch when walking wins anyway, nor in walk mode.
        let short = inputs(seminar, walk: walk(14, checked: now), fix: fixAt(kingsCross, at: now), place: place(coventGarden))
        XCTAssertEqual(needs(short, inWindow: true), LeaveRouteNeeds())
        XCTAssertEqual(needs(routes(walkAge: 60), settings(.walk), inWindow: true), LeaveRouteNeeds())

        // Line status: 2 min, inside the window, for a TfL route's lines only.
        let status = LineStatus(lineId: "piccadilly", lineName: "Piccadilly", mode: .tube, severity: 10, description: "Good Service",
                                checkedAt: now.addingTimeInterval(-119))
        var tubeInputs = inputs(seminar, walk: walk(40, checked: now), tfl: [journey("09:28", "09:54")], tflChecked: now,
                                fix: fixAt(kingsCross, at: now), place: place(coventGarden), statuses: [status])
        let tube = try XCTUnwrap(plan(tubeInputs, now: now))
        XCTAssertFalse(LeavePlanner.needsStatus(tube, now: now))
        XCTAssertTrue(LeavePlanner.needsStatus(tube, now: now.addingTimeInterval(2)))
        XCTAssertFalse(LeavePlanner.needsStatus(tube, now: t("09:50")), "past the window (it ends 09:43), though 22 min old")
        XCTAssertFalse(LeavePlanner.needsStatus(p, now: t("09:30")), "a walk has no line")

        // Arrivals (behind flagLeavePlatform): every 60 s from 12 min before the train (the ride leaves at 09:34).
        let platformOn = settings(platform: true)
        let bare = try XCTUnwrap(plan(tubeInputs, platformOn, now: now))
        XCTAssertFalse(LeavePlanner.needsArrivals(bare, now: t("09:22").addingTimeInterval(-1), settings: platformOn))
        XCTAssertTrue(LeavePlanner.needsArrivals(bare, now: t("09:22"), settings: platformOn))
        XCTAssertFalse(LeavePlanner.needsArrivals(bare, now: t("09:22"), settings: settings()), "flag off: no arrivals")
        XCTAssertFalse(LeavePlanner.needsArrivals(bare, now: t("09:34").addingTimeInterval(1), settings: platformOn))
        tubeInputs.platform = PlatformInfo(kind: .tube, platform: "Platform 6", stopName: "King's Cross St. Pancras Underground Station",
                                           at: t("09:35"), checkedAt: t("09:22"))
        let seen = try XCTUnwrap(plan(tubeInputs, platformOn, now: now))
        XCTAssertNotNil(seen.platform)
        XCTAssertNil(plan(tubeInputs, now: now)?.platform, "no platform row with the flag off")
        XCTAssertFalse(LeavePlanner.needsArrivals(seen, now: t("09:22").addingTimeInterval(59), settings: platformOn))
        XCTAssertTrue(LeavePlanner.needsArrivals(seen, now: t("09:22").addingTimeInterval(61), settings: platformOn))
        // A bus stop letter comes with the journey: nothing to poll.
        let busInputs = inputs(seminar, walk: walk(40, checked: now), tfl: [journey("09:28", "09:54", mode: .bus, line: "26", name: "26")],
                               tflChecked: now, fix: fixAt(kingsCross, at: now), place: place(coventGarden))
        let bus = try XCTUnwrap(plan(busInputs, platformOn, now: now))
        XCTAssertFalse(LeavePlanner.needsArrivals(bus, now: t("09:25"), settings: platformOn))
    }
}
