// Wave 2 leave-now L7 (docs/wave2/leave-now-design.md §4.1, critique A4, A5, B9; plan issue 15): the "Leave:" context line,
// its place in ConversationContext and its latch. The line gives clock times only and never the origin, in 48 tokens at
// most; the urgent line sits outside the token budget and ends "Mention only if asked."; the latch moves only on a 2 min
// change, a new stage as the line words it, a new travel mode or trip, or a check more than 10 min old, so walking-time
// jitter never re-sends the session instructions. Synthetic trips, times and public-landmark coordinates only. Nothing here
// is hardware-verified.

import XCTest

final class LeaveContextLineTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let home = LeaveCoordinate(51.5290, -0.1255)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    private let kingsCross = LeaveCoordinate(51.5308, -0.1238)
    private let coventGarden = LeaveCoordinate(51.5129, -0.1243)
    private let tail = " Say clock times for leave questions; no search."
    private let ask = " Mention only if asked."

    private func t(_ hhmm: String, _ seconds: Double = 0) -> Date {
        monday.at(hhmm, in: london)!.addingTimeInterval(seconds)
    }

    // MARK: - Fixtures

    private func trip(_ id: String = "cal-ml", title: String = "ML lecture", start: String = "10:00",
                      place: String = "Bush House") -> LeaveTrip {
        let s = t(start)
        return LeaveTrip(key: LeaveTrips.tripKey(sourceId: id, start: s), title: title, start: s, end: s.addingTimeInterval(3600),
                         placeText: place + ", Strand, London", placeTitle: place, source: .calendar)
    }

    /// The 10:00 ML lecture at Bush House on foot from home: leave 09:41 for a 14 min walk (5 min early), checked at `checked`.
    private func walk(_ stage: LeaveStage, leave: String = "09:41", minutes: Double = 14, checked: String = "09:35",
                      eta: String? = nil, late: Int = 0, trip: LeaveTrip? = nil, place: String = "Bush House",
                      previousEnd: String? = nil) -> LeavePlan {
        let trip = trip ?? self.trip()
        let leaveAt = t(leave)
        let route = LeaveRoute(kind: .walk, travelSeconds: minutes * 60, provider: .mapkitWalk, checkedAt: t(checked))
        return LeavePlan(trip: trip, place: LeavePlace(coordinate: bushHouse, name: place, source: .geo), route: route,
                         leaveAt: leaveAt, arriveBy: trip.start.addingTimeInterval(-5 * 60),
                         etaArrive: eta.map { t($0) } ?? leaveAt.addingTimeInterval(minutes * 60), checkedAt: t(checked),
                         lateMinutes: late, stage: stage, origin: LeaveFix(coordinate: home, accuracy: 20, at: t(checked)),
                         previousEventEnd: previousEnd.map { t($0) })
    }

    /// §1.2: the 10:00 Seminar at Covent Garden by the Piccadilly line from King's Cross (TfL, checked at `checked`). The leg,
    /// the platform row and the fix all name King's Cross: the lens may show it, the model never gets it.
    private func tube(_ stage: LeaveStage, leave: String = "09:28", minutes: Double = 26, checked: String = "09:23",
                      severity: Int = 10, desc: String = "Good Service", eta: String? = nil, late: Int = 0) -> LeavePlan {
        let trip = self.trip("cal-seminar", title: "Seminar", place: "Covent Garden")
        let depart = t(leave)
        let legs = [TransitLeg(mode: .walking, durationSeconds: 360, departAt: depart),
                    TransitLeg(mode: .tube, lineId: "piccadilly", lineName: "Piccadilly", durationSeconds: minutes * 60 - 360,
                               departAt: depart.addingTimeInterval(360), fromName: "King's Cross St. Pancras Underground Station",
                               fromNaptan: "940GZZLUKSX", directions: ["Heathrow Terminal 5"])]
        let route = LeaveRoute(kind: .transit, travelSeconds: minutes * 60, departAt: depart,
                               arriveAt: depart.addingTimeInterval(minutes * 60), legs: legs, walkToFirstStop: 360, provider: .tfl,
                               checkedAt: t(checked))
        let status = LineStatus(lineId: "piccadilly", lineName: "Piccadilly", mode: .tube, severity: severity, description: desc,
                                checkedAt: t(checked))
        let platform = PlatformInfo(kind: .tube, platform: "Platform 6", stopName: "King's Cross St. Pancras Underground Station",
                                    at: depart.addingTimeInterval(420), checkedAt: t(checked))
        return LeavePlan(trip: trip, place: LeavePlace(coordinate: coventGarden, name: "Covent Garden", source: .geo), route: route,
                         leaveAt: depart, arriveBy: t("09:55"), etaArrive: eta.map { t($0) } ?? depart.addingTimeInterval(minutes * 60),
                         statuses: [status], platform: platform, checkedAt: t(checked), lateMinutes: late, stage: stage,
                         origin: LeaveFix(coordinate: kingsCross, accuracy: 20, at: t(checked)))
    }

    private func line(_ plan: LeavePlan?, unavailable: LeaveUnavailable? = nil, trip: LeaveTrip? = nil, title: Bool = true,
                      at now: Date, uses24h: Bool = true) -> LeaveContextLine? {
        LeaveContext.line(plan: plan, unavailable: unavailable, trip: trip ?? plan?.trip, includeTitle: title, now: now, zone: london,
                          uses24h: uses24h)
    }

    /// M5ContextLineTests' block (Leeds, a fixed instant).
    private func context(schedule: String? = nil, memory: [String] = [], background: String? = nil,
                         shows: String? = nil) -> ConversationContext {
        var c = ConversationContext(now: Date(timeIntervalSince1970: 1_790_000_000), timeZone: london,
                                    unitsLine: "Units: °C, £, miles, 24 h.", nearCity: "Leeds", lensLine: "Lens: on.", micLine: nil,
                                    lensShows: shows, pending: nil, memoryLines: memory, background: background,
                                    modeLine: "answer when addressed")
        c.scheduleLine = schedule
        return c
    }

    private let schedule = "Schedule: next 12:00-13:00 Seminar."
    /// A device line (DeviceContextLines): rendered right after "Near:" (the fast-reply fix-up: before the lines the budget
    /// drops).
    private let weather = "Weather: 14°C, dry."
    private let fullMemory = (1...12).map { "m_\($0) \"A longer remembered note number \($0) about something\"" }

    /// Every line shape with its moment, for the rules that hold for all of them.
    private var everyLine: [(plan: LeavePlan?, unavailable: LeaveUnavailable?, at: Date)] {
        [(walk(.later, checked: "08:20"), nil, t("08:20")), (walk(.soon), nil, t("09:35")), (walk(.now, checked: "09:42"), nil, t("09:42")),
         (tube(.headsUp), nil, t("09:23")), (tube(.now, leave: "09:24", minutes: 31, checked: "09:25", severity: 6, desc: "Severe Delays"), nil, t("09:25")),
         (walk(.late, checked: "09:52", eta: "10:06", late: 6), nil, t("09:52")),
         (tube(.late, checked: "09:40", severity: 6, desc: "Severe Delays", eta: "10:12", late: 12), nil, t("09:40")),
         (walk(.underway, checked: "09:50", eta: "09:58"), nil, t("09:50")), (walk(.there, checked: "09:57", eta: "09:57"), nil, t("09:57")),
         (nil, .locationOff, t("09:35")), (nil, .placeNotFound, t("08:20"))]
    }

    // MARK: - The line (design §4.1)

    func testLineVariants() throws {
        // Walk, more than 60 min before leaving: not urgent.
        let later = try XCTUnwrap(line(walk(.later, checked: "08:20"), at: t("08:20")))
        XCTAssertEqual(later.text, "Leave: by 09:41 for 10:00 ML lecture, Bush House; 14 min walk (Apple Maps 08:20)." + tail)
        XCTAssertFalse(later.urgent)
        // Walk, within 60 min of leaving: urgent.
        let soon = try XCTUnwrap(line(walk(.soon), at: t("09:35")))
        XCTAssertEqual(soon.text, "Leave: by 09:41 for 10:00 ML lecture, Bush House; 14 min walk (Apple Maps 09:35)." + tail + ask)
        XCTAssertTrue(soon.urgent)
        // The heads-up and the leave time itself read the same until he is late.
        XCTAssertEqual(line(walk(.headsUp, checked: "09:37"), at: t("09:37"))?.text,
                       "Leave: by 09:41 for 10:00 ML lecture, Bush House; 14 min walk (Apple Maps 09:37)." + tail + ask)
        XCTAssertEqual(line(walk(.now, checked: "09:42"), at: t("09:42"))?.text,
                       "Leave: by 09:41 for 10:00 ML lecture, Bush House; 14 min walk (Apple Maps 09:42)." + tail + ask)
        // Transit (TfL): the line, the ride's minutes and the line status.
        XCTAssertEqual(line(tube(.headsUp), at: t("09:23"))?.text,
                       "Leave: by 09:28 for 10:00 Seminar, Covent Garden; Piccadilly 26 min, good service (TfL 09:23)." + tail + ask)
        XCTAssertEqual(line(tube(.now, leave: "09:24", minutes: 31, checked: "09:25", severity: 6, desc: "Severe Delays"), at: t("09:25"))?.text,
                       "Leave: by 09:24 for 10:00 Seminar, Covent Garden; Piccadilly 31 min, severe delays (TfL 09:25)." + tail + ask)
        // Late: the arrival leaving now (and how late, when he will be).
        let late = try XCTUnwrap(line(walk(.late, checked: "09:52", eta: "10:06", late: 6), at: t("09:52")))
        XCTAssertEqual(late.text, "Leave: now; arrive about 10:06 for 10:00 ML lecture (6 min late; Apple Maps 09:52)." + tail + ask)
        XCTAssertTrue(late.urgent)
        XCTAssertEqual(line(walk(.late, checked: "09:43", eta: "09:59"), at: t("09:43"))?.text,
                       "Leave: now; arrive about 09:59 for 10:00 ML lecture (Apple Maps 09:43)." + tail + ask)
        // Underway: the arrival from the route left to go.
        let underway = try XCTUnwrap(line(walk(.underway, checked: "09:50", eta: "09:58"), at: t("09:50")))
        XCTAssertEqual(underway.text, "Leave: on the way to 10:00 ML lecture; arrive about 09:58 (Apple Maps 09:50)." + tail + ask)
        XCTAssertTrue(underway.urgent)
        // There.
        let there = try XCTUnwrap(line(walk(.there, checked: "09:57", eta: "09:57"), at: t("09:57")))
        XCTAssertEqual(there.text, "Leave: already there for 10:00 ML lecture.")
        XCTAssertFalse(there.urgent)
        // No travel time: the honest reason; urgent once the event is within 60 min.
        let off = try XCTUnwrap(line(nil, unavailable: .locationOff, trip: trip(), at: t("09:35")))
        XCTAssertEqual(off.text, "Leave: travel time to 10:00 ML lecture unknown (location off for Aster)." + ask)
        XCTAssertTrue(off.urgent)
        let calm = try XCTUnwrap(line(nil, unavailable: .locationOff, trip: trip(), at: t("08:20")))
        XCTAssertEqual(calm.text, "Leave: travel time to 10:00 ML lecture unknown (location off for Aster).")
        XCTAssertFalse(calm.urgent)
        let reasons: [(LeaveUnavailable, String)] = [(.preciseOff, "precise location off"), (.locationNotReady, "location not ready"),
                                                     (.placeNotFound, "place not found"), (.noRoute, "no route found")]
        for (why, words) in reasons {
            XCTAssertEqual(line(nil, unavailable: why, trip: trip(), at: t("08:20"))?.text,
                           "Leave: travel time to 10:00 ML lecture unknown (\(words)).")
        }
        // Back-to-back (critique B6): he leaves at the other event's end and gets there after the start. The full line is
        // over 48 tokens, so the place goes.
        let seminar = trip("cal-seminar", title: "Seminar", place: "Covent Garden")
        XCTAssertEqual(line(walk(.soon, leave: "10:00", minutes: 10, checked: "09:40", eta: "10:10", late: 10, trip: seminar,
                                 place: "Covent Garden", previousEnd: "10:00"), at: t("09:40"))?.text,
                       "Leave: at 10:00 for 10:00 Seminar; 10 min walk, arrive about 10:10 (Apple Maps 09:40)." + tail + ask)
        // The phone's 12-hour clock (the card's and the alert's own formatter).
        XCTAssertEqual(line(walk(.soon), at: t("09:35"), uses24h: false)?.text,
                       "Leave: by 9:41am for 10:00am ML lecture, Bush House; 14 min walk (Apple Maps 9:35am)." + tail + ask)
        // A bus on a diversion.
        XCTAssertEqual(line(bus(), at: t("09:23"))?.text,
                       "Leave: by 09:28 for 10:00 Seminar, Covent Garden; Bus 26, 26 min, diverted (TfL 09:23)." + tail + ask)
        // Nothing to say: no trip, or the event started more than 15 min ago.
        XCTAssertNil(line(nil, at: t("09:35")))
        XCTAssertNil(line(nil, unavailable: .locationOff, trip: nil, at: t("09:35")))
        XCTAssertNil(line(walk(.gone, checked: "10:16"), at: t("10:16")))
    }

    /// The tube plan as a 26 bus from stop F outside King's Cross, on a diversion.
    private func bus() -> LeavePlan {
        var p = tube(.headsUp)
        p.route.legs[1] = TransitLeg(mode: .bus, lineId: "26", lineName: "26", durationSeconds: 1200, departAt: t("09:34"),
                                     fromName: "King's Cross Station", fromPlatform: "F")
        p.statuses = [LineStatus(lineId: "26", lineName: "26", mode: .bus, severity: 15, description: "Diverted", checkedAt: t("09:23"))]
        p.platform = PlatformInfo(kind: .bus, platform: "F", stopName: nil, at: t("09:34"), checkedAt: t("09:23"))
        return p
    }

    func testNoOriginStationInModelText() throws {
        // The route leaves from King's Cross: the leg's stop, the platform row and the fix all say so. The model never hears
        // where he is (critique A5), whatever the shape, with or without the title, whatever the clock.
        let plans: [(LeavePlan, Date)] = [(tube(.later, checked: "08:00"), t("08:00")), (tube(.headsUp), t("09:23")),
                                          (tube(.now, leave: "09:24", minutes: 31, checked: "09:25", severity: 6, desc: "Severe Delays"), t("09:25")),
                                          (tube(.late, checked: "09:40", severity: 6, desc: "Severe Delays", eta: "10:12", late: 12), t("09:40")),
                                          (tube(.underway, checked: "09:35", eta: "09:54"), t("09:35")), (bus(), t("09:23"))]
        var latch = LeaveContextLatch()
        for (plan, now) in plans {
            latch.update(plan: plan, unavailable: nil, trip: nil, now: now, zone: london, uses24h: true)
            let snap = try XCTUnwrap(latch.snapshot)
            for title in [true, false] {
                for uses24h in [true, false] {
                    let text = try XCTUnwrap(line(plan, title: title, at: now, uses24h: uses24h)).text
                    for text in [text, snap.line(includeTitle: title).text] {
                        for origin in ["King's Cross", "Kings Cross", "Pancras", "Underground", "Station", "Platform", "Stop F",
                                       "Heathrow", " from "] {
                            XCTAssertFalse(text.contains(origin), "\(text) names the origin (\(origin))")
                        }
                    }
                }
            }
        }
    }

    func testLineFitsFortyEightTokensAndShortens() throws {
        XCTAssertEqual(LeaveContext.maxTokens, 48)
        XCTAssertEqual(LeaveContext.maxTokens, LeaveTiming.urgentLineMaxTokens)
        // Every everyday line fits as it is.
        for c in everyLine {
            for title in [true, false] {
                let text = try XCTUnwrap(line(c.plan, unavailable: c.unavailable, trip: trip(), title: title, at: c.at)).text
                XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(text), 48, text)
            }
        }
        // A long title and place: the place goes first, then the title is cut at a word (never ending on "and").
        let long = trip("cal-adv", title: "Advanced Topics in Machine Learning and Data Mining (Week 5 Lecture)",
                        place: "Harland College London Bush House Building")
        let longPlace = "Harland College London Bush House Building, Strand"
        let urgent = try XCTUnwrap(line(walk(.soon, trip: long, place: longPlace), at: t("09:35")))
        XCTAssertEqual(urgent.text, "Leave: by 09:41 for 10:00 Advanced Topics in Machine Learning; 14 min walk (Apple Maps 09:35)." + tail + ask)
        XCTAssertEqual(ConversationContext.estimateTokens(urgent.text), 48)
        XCTAssertEqual(line(walk(.later, checked: "08:20", trip: long, place: longPlace), at: t("08:20"))?.text,
                       "Leave: by 09:41 for 10:00 Advanced Topics in Machine Learning; 14 min walk (Apple Maps 08:20)." + tail)
        // A short title keeps its place.
        XCTAssertTrue(try XCTUnwrap(line(walk(.soon), at: t("09:35"))).text.contains("ML lecture, Bush House;"))
        // A long title on a two-line route with a delay on the second line: the delay decides the trip, so the title goes
        // before it does.
        var transit = tube(.now, leave: "09:24", minutes: 31, checked: "09:25")
        transit.trip = long
        transit.place = LeavePlace(coordinate: bushHouse, name: longPlace, source: .geo)
        transit.route.legs.insert(TransitLeg(mode: .elizabethLine, lineId: "elizabeth", lineName: "Elizabeth line", durationSeconds: 300,
                                             departAt: t("09:30")), at: 1)
        transit.statuses = [LineStatus(lineId: "elizabeth", lineName: "Elizabeth line", mode: .elizabethLine, severity: 10,
                                       description: "Good Service", checkedAt: t("09:25")),
                            LineStatus(lineId: "piccadilly", lineName: "Piccadilly", mode: .tube, severity: 6,
                                       description: "Severe Delays", checkedAt: t("09:25"))]
        XCTAssertEqual(line(transit, at: t("09:25"))?.text,
                       "Leave: by 09:24 for your 10:00; Elizabeth line 31 min, Piccadilly: severe delays (TfL 09:25)." + tail + ask)
        // Whatever the wire holds, the line stays within 48 tokens and keeps its instruction.
        var weird = tube(.headsUp)
        weird.route.legs[1].lineName = String(repeating: "Very long line name ", count: 6).trimmingCharacters(in: .whitespaces)
        let cut = try XCTUnwrap(line(weird, at: t("09:23"))).text
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(cut), 48, cut)
        XCTAssertTrue(cut.hasPrefix("Leave: by 09:28 for your 10:00; Very long line name"), cut)
        XCTAssertTrue(cut.hasSuffix(tail + ask), cut)
    }

    func testTitleFreeWhenMemoryOffOrOffRecord() throws {
        // The schedule line's gate (ConversationController.buildContext): the title only with Memory on and on the record.
        XCTAssertTrue(LeaveContext.includesTitle(memoryEnabled: true, offRecord: false))
        XCTAssertFalse(LeaveContext.includesTitle(memoryEnabled: false, offRecord: false))
        XCTAssertFalse(LeaveContext.includesTitle(memoryEnabled: true, offRecord: true))
        XCTAssertFalse(LeaveContext.includesTitle(memoryEnabled: false, offRecord: true))
        // "…for your 10:00…": no title and no place.
        XCTAssertEqual(line(walk(.soon), title: false, at: t("09:35"))?.text,
                       "Leave: by 09:41 for your 10:00; 14 min walk (Apple Maps 09:35)." + tail + ask)
        XCTAssertEqual(line(tube(.headsUp), title: false, at: t("09:23"))?.text,
                       "Leave: by 09:28 for your 10:00; Piccadilly 26 min, good service (TfL 09:23)." + tail + ask)
        XCTAssertEqual(line(walk(.late, checked: "09:52", eta: "10:06", late: 6), title: false, at: t("09:52"))?.text,
                       "Leave: now; arrive about 10:06 for your 10:00 (6 min late; Apple Maps 09:52)." + tail + ask)
        XCTAssertEqual(line(walk(.underway, checked: "09:50", eta: "09:58"), title: false, at: t("09:50"))?.text,
                       "Leave: on the way to your 10:00; arrive about 09:58 (Apple Maps 09:50)." + tail + ask)
        XCTAssertEqual(line(walk(.there, checked: "09:57", eta: "09:57"), title: false, at: t("09:57"))?.text,
                       "Leave: already there for your 10:00.")
        XCTAssertEqual(line(nil, unavailable: .placeNotFound, trip: trip(), title: false, at: t("08:20"))?.text,
                       "Leave: travel time to your 10:00 unknown (place not found).")
        for c in everyLine {
            let text = try XCTUnwrap(line(c.plan, unavailable: c.unavailable, trip: trip(), title: false, at: c.at)).text
            for secret in ["ML lecture", "Seminar", "Bush House", "Covent Garden"] {
                XCTAssertFalse(text.contains(secret), "\(text) carries \(secret)")
            }
            XCTAssertTrue(text.contains("your 10:00"), text)
        }
        // One latch holds both forms; the conversation picks one when it renders.
        var latch = LeaveContextLatch()
        XCTAssertTrue(latch.update(plan: walk(.soon), unavailable: nil, trip: nil, now: t("09:35"), zone: london, uses24h: true))
        let snap = try XCTUnwrap(latch.snapshot)
        XCTAssertEqual(snap.line(includeTitle: true), line(walk(.soon), at: t("09:35")))
        XCTAssertEqual(snap.line(includeTitle: false), line(walk(.soon), title: false, at: t("09:35")))
    }

    func testLineAsksForTheClockTime() throws {
        // "Now:" in the block can be 10 min old (sendContextNow keys on 10 min buckets), so the line never says "in N min":
        // the phone's card and its search answer carry the relative minutes (plan issue 15).
        XCTAssertTrue(LeaveContext.tail.contains("clock times"))
        for c in everyLine {
            for title in [true, false] {
                for uses24h in [true, false] {
                    let l = try XCTUnwrap(line(c.plan, unavailable: c.unavailable, trip: trip(), title: title, at: c.at, uses24h: uses24h))
                    XCTAssertNil(l.text.range(of: #"\bin \d+ min"#, options: .regularExpression), l.text)
                    XCTAssertNil(l.text.range(of: #"\d+ min(ute)?s? (left|away|from now)"#, options: .regularExpression), l.text)
                    // Every line with a travel time tells the model how to use it.
                    if let plan = c.plan, plan.stage != .there {
                        XCTAssertTrue(l.text.contains(tail), l.text)
                    }
                }
            }
        }
        // The times are the phone's clock times.
        XCTAssertTrue(try XCTUnwrap(line(walk(.soon), at: t("09:35"))).text.contains("by 09:41"))
        XCTAssertTrue(try XCTUnwrap(line(walk(.late, checked: "09:52", eta: "10:06", late: 6), at: t("09:52"))).text.contains("arrive about 10:06"))
        XCTAssertTrue(try XCTUnwrap(line(walk(.underway, checked: "09:50", eta: "09:58"), at: t("09:50"))).text.contains("arrive about 09:58"))
        XCTAssertTrue(try XCTUnwrap(line(walk(.soon), at: t("09:35"), uses24h: false)).text.contains("by 9:41am"))
    }

    // MARK: - Its place in the context block

    func testUrgentLineDropsNothing() throws {
        let leave = try XCTUnwrap(line(walk(.soon), at: t("09:35")))
        XCTAssertTrue(leave.urgent)
        // A block at the budget: the budget runs without the urgent line, so it pushes nothing out.
        var c = context(schedule: schedule, memory: fullMemory, background: "talked about trains", shows: "Lens shows: a card")
        let without = c.render()
        c.leaveLine = leave.text
        c.leaveUrgent = true
        let with = c.render()
        XCTAssertEqual(with.replacingOccurrences(of: "\n" + leave.text, with: ""), without, "every other line stays exactly as it was")
        XCTAssertGreaterThan(ConversationContext.estimateTokens(with), ConversationContext.tokenBudget, "it sits outside the budget")
        // At its place, the last of the lines the budget drops (Responsive round, fast-reply fix-up: it sat at the schedule
        // position): the budget dropped Background and the schedule line here, so right above the card.
        XCTAssertFalse(without.contains(schedule))
        var lines = with.components(separatedBy: "\n")
        XCTAssertEqual(lines[try XCTUnwrap(lines.firstIndex(of: "Lens shows: a card")) - 1], leave.text)
        // In a small block it sits right after the schedule line and Background, after the device lines (real blocks
        // always carry them).
        var small = context(schedule: schedule, memory: ["m_1 \"note\""], background: "short")
        small.deviceLines = [weather]
        let smallWithout = small.render()
        small.leaveLine = leave.text
        small.leaveUrgent = true
        lines = small.render().components(separatedBy: "\n")
        let at = try XCTUnwrap(lines.firstIndex(of: schedule))
        XCTAssertEqual(Array(lines[at...(at + 2)]), [schedule, "Background (may be stale): short", leave.text])
        XCTAssertLessThan(try XCTUnwrap(lines.firstIndex(of: weather)), at)
        XCTAssertEqual(small.render().replacingOccurrences(of: "\n" + leave.text, with: ""), smallWithout)
        // An empty line renders nothing.
        var empty = context(schedule: schedule)
        let plain = empty.render()
        empty.leaveLine = ""
        empty.leaveUrgent = true
        XCTAssertEqual(empty.render(), plain)
        // Outside the budget it is still held to 48 tokens, whatever the caller passes.
        var long = context(schedule: schedule)
        long.leaveLine = "Leave: " + String(repeating: "word ", count: 80) + "end."
        long.leaveUrgent = true
        let cut = try XCTUnwrap(long.render().components(separatedBy: "\n").first { $0.hasPrefix("Leave:") })
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(cut), 48, cut)
        XCTAssertTrue(cut.hasPrefix("Leave: word word"), cut)
    }

    func testNonUrgentDropsFirst() throws {
        let leave = try XCTUnwrap(line(walk(.later, checked: "08:20"), at: t("08:20")))
        XCTAssertFalse(leave.urgent)
        // A small block keeps it, right after the schedule line and Background: the first line the budget drops is the
        // last of the lines it drops (Responsive round, fast-reply fix-up; it sat before the device lines).
        var small = context(schedule: schedule, memory: ["m_1 \"note\""], background: "short")
        small.deviceLines = [weather]
        small.leaveLine = leave.text
        var lines = small.render().components(separatedBy: "\n")
        let at = try XCTUnwrap(lines.firstIndex(of: schedule))
        XCTAssertEqual(Array(lines[at...(at + 2)]), [schedule, "Background (may be stale): short", leave.text])
        XCTAssertTrue(small.render().contains("Background (may be stale): short"))
        // Memory lines until the block no longer fits with the line, though it still does without it.
        let background = "talked about trains"
        var memory: [String] = []
        func block(_ m: [String], leave text: String?) -> ConversationContext {
            var c = context(schedule: schedule, memory: m, background: background)
            c.leaveLine = text
            return c
        }
        while ConversationContext.estimateTokens(block(memory, leave: nil).render() + "\n" + leave.text) <= ConversationContext.tokenBudget {
            memory.append("m_\(memory.count + 1) \"A remembered note number \(memory.count + 1)\"")
        }
        let fits = block(memory, leave: nil).render()
        XCTAssertTrue(fits.contains("Background"), "the block fits without the leave line")
        XCTAssertTrue(fits.contains(schedule))
        // The leave line is the one that goes: before the background, the schedule line and any memory line.
        XCTAssertEqual(block(memory, leave: leave.text).render(), fits)
        // Urgent, the same line stays and the block keeps everything else.
        var urgent = block(memory, leave: leave.text)
        urgent.leaveUrgent = true
        lines = urgent.render().components(separatedBy: "\n")
        XCTAssertEqual(lines[try XCTUnwrap(lines.firstIndex(of: "Background (may be stale): \(background)")) + 1], leave.text)
        XCTAssertEqual(urgent.render().replacingOccurrences(of: "\n" + leave.text, with: ""), fits)
        // Further over the budget, the old drop order follows: the background, then the schedule line.
        let more = memory + (1...6).map { "m_x\($0) \"Another remembered note number \($0) about something\"" }
        let crowded = block(more, leave: leave.text).render()
        XCTAssertFalse(crowded.contains("Leave:"))
        XCTAssertFalse(crowded.contains("Background"))
        XCTAssertEqual(crowded, block(more, leave: nil).render())
    }

    func testUrgentLineAndHistoryLineBothOutsideTheBudget() throws {
        let leave = try XCTUnwrap(line(walk(.soon), at: t("09:35")))
        var c = context(schedule: schedule, memory: fullMemory, background: "talked about trains", shows: "Lens shows: a card")
        let without = c.render()
        c.historyLine = RecentHistoryLine.kept
        c.leaveLine = leave.text
        c.leaveUrgent = true
        let with = c.render()
        XCTAssertEqual(with.replacingOccurrences(of: "\n" + RecentHistoryLine.kept, with: "").replacingOccurrences(of: "\n" + leave.text, with: ""),
                       without, "both go in after the budget: every other line stays exactly as it was")
        let lines = with.components(separatedBy: "\n")
        // Responsive round (fast-reply): the first line under the heading now that "Now:" moved to the end.
        XCTAssertEqual(lines[1], RecentHistoryLine.kept, "History after the profile lines (none here), before Near")
        XCTAssertEqual(lines[try XCTUnwrap(lines.firstIndex(of: "Lens shows: a card")) - 1], leave.text,
                       "Leave at its place, right above the card (the budget dropped Background and the schedule line)")
        // Each alone keeps the other lines too.
        var historyOnly = c
        historyOnly.leaveLine = nil
        XCTAssertEqual(historyOnly.render().replacingOccurrences(of: "\n" + RecentHistoryLine.kept, with: ""), without)
        var leaveOnly = c
        leaveOnly.historyLine = nil
        XCTAssertEqual(leaveOnly.render().replacingOccurrences(of: "\n" + leave.text, with: ""), without)
        // A new urgent line changes the key (the conversation re-sends the block); the same line does not.
        var moved = c
        moved.leaveLine = try XCTUnwrap(line(walk(.soon, leave: "09:38", minutes: 17), at: t("09:35"))).text
        XCTAssertNotEqual(moved.changeKey(), c.changeKey())
        var same = c
        same.leaveLine = try XCTUnwrap(line(walk(.soon), at: t("09:35"))).text
        XCTAssertEqual(same.changeKey(), c.changeKey())
    }

    /// The skeptic's L7 nit: the urgent line's 48-token cap lives in ConversationContext, so the folders the macOS lens
    /// preview tool compiles (its swiftc line in design/lens-v2/preview-built/main.swift) need nothing from LeaveNow/Logic,
    /// and the cap the block holds the line to agrees with the cap LeaveContext builds it to. Comments are left out before
    /// matching.
    func testTheUrgentCapLivesInTheContextBlockSoThePreviewToolBuilds() throws {
        // The two caps agree, and the block's own cut holds an over-long urgent line to it.
        XCTAssertEqual(ConversationContext.urgentLeaveMaxTokens, LeaveTiming.urgentLineMaxTokens)
        XCTAssertEqual(ConversationContext.urgentLeaveMaxTokens, 48)
        let long = "Leave: by 09:41 for 10:00 " + String(repeating: "Advanced Machine Learning Systems ", count: 6)
        XCTAssertGreaterThan(ConversationContext.estimateTokens(long), 48)
        let capped = ConversationContext.cappedLeaveLine(long)
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(capped), ConversationContext.urgentLeaveMaxTokens, capped)
        XCTAssertTrue(capped.hasPrefix("Leave: by 09:41 for 10:00") && capped.hasSuffix("…"), capped)

        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("AsterPocket")
        func code(_ url: URL) throws -> String {
            try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n").compactMap { line -> String? in
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { return nil }
                if let range = line.range(of: " // ") { return String(line[..<range.lowerBound]) }
                return line
            }.joined(separator: "\n")
        }
        func swiftFiles(_ folder: String) throws -> [URL] {
            let dir = app.appendingPathComponent(folder)
            return try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "swift" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        // Every type LeaveNow/Logic declares at the top level.
        let declaration = try NSRegularExpression(pattern: "^(?:(?:public|internal|fileprivate|private|final) )*(?:enum|struct|class|protocol|actor|typealias) ([A-Za-z_][A-Za-z0-9_]*)",
                                                  options: .anchorsMatchLines)
        var leaveTypes: Set<String> = []
        for file in try swiftFiles("LeaveNow/Logic") {
            let text = try code(file)
            for m in declaration.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let r = Range(m.range(at: 1), in: text) { leaveTypes.insert(String(text[r])) }
            }
        }
        XCTAssertTrue(leaveTypes.isSuperset(of: ["LeaveTiming", "LeaveContext", "LeaveContextLatch", "LeavePlan", "LeaveCopy"]),
                      "\(leaveTypes.sorted())")
        // The tool's folders, and the four pure M4 files it compiles with them.
        let folders = ["Shared", "Lens", "Glasses/Logic", "Conversation/Logic", "Audio/Logic", "App/Logic", "Memory/Logic", "Memo/Logic"]
        var files = try folders.flatMap(swiftFiles)
        files += ["Visual/PictureCommandDedup.swift", "Visual/PictureZoom.swift", "Visual/PictureTone.swift", "Probe/LensTextLog.swift"]
            .map { app.appendingPathComponent($0) }
        XCTAssertGreaterThan(files.count, 100)
        let identifier = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_"))
        for file in files {
            let words = Set(try code(file).components(separatedBy: identifier.inverted))
            for name in words.intersection(leaveTypes).sorted() {
                XCTFail("\(file.path.replacingOccurrences(of: app.path + "/", with: "")) names LeaveNow/Logic's \(name)")
            }
        }
    }

    // MARK: - The latch (critique A4)

    func testLatchIgnoresJitterAndMovesOnTwoMinutesStageOrTenMinuteAge() throws {
        var latch = LeaveContextLatch()
        func feed(_ plan: LeavePlan?, unavailable: LeaveUnavailable? = nil, trip: LeaveTrip? = nil, at now: Date) -> Bool {
            latch.update(plan: plan, unavailable: unavailable, trip: trip, now: now, zone: london, uses24h: true)
        }
        func text() -> String? { latch.snapshot?.line(includeTitle: true).text }

        // 09:30: the first plan latches.
        XCTAssertTrue(feed(walk(.soon, checked: "09:30"), at: t("09:30")))
        XCTAssertEqual(text(), "Leave: by 09:41 for 10:00 ML lecture, Bush House; 14 min walk (Apple Maps 09:30)." + tail + ask)
        // Walking-time jitter (±1 min) with a new check every minute: the line stays as it was.
        XCTAssertFalse(feed(walk(.soon, leave: "09:40", minutes: 15, checked: "09:31"), at: t("09:31")))
        XCTAssertFalse(feed(walk(.soon, leave: "09:42", minutes: 13, checked: "09:32"), at: t("09:32")))
        XCTAssertEqual(text(), "Leave: by 09:41 for 10:00 ML lecture, Bush House; 14 min walk (Apple Maps 09:30)." + tail + ask)
        XCTAssertEqual(latch.snapshot?.plan?.leaveAt, t("09:41"), "the latched plan is the one the model was given")
        // A 2 min move rebuilds it.
        XCTAssertTrue(feed(walk(.soon, leave: "09:39", minutes: 16, checked: "09:33"), at: t("09:33")))
        XCTAssertEqual(text(), "Leave: by 09:39 for 10:00 ML lecture, Bush House; 16 min walk (Apple Maps 09:33)." + tail + ask)
        // The heads-up and the leave time read the same as "soon": no rebuild.
        XCTAssertFalse(feed(walk(.headsUp, leave: "09:40", minutes: 15, checked: "09:36"), at: t("09:36")))
        XCTAssertFalse(feed(walk(.now, leave: "09:39", minutes: 16, checked: "09:40"), at: t("09:40")))
        XCTAssertEqual(latch.snapshot?.plan?.stage, .soon)
        // A stage the line words differently rebuilds it: late, then underway, then there.
        XCTAssertTrue(feed(walk(.late, leave: "09:39", minutes: 16, checked: "09:43", eta: "09:59"), at: t("09:43")))
        XCTAssertEqual(text(), "Leave: now; arrive about 09:59 for 10:00 ML lecture (Apple Maps 09:43)." + tail + ask)
        XCTAssertTrue(feed(walk(.underway, leave: "09:39", minutes: 12, checked: "09:44", eta: "09:59"), at: t("09:44")))
        XCTAssertTrue(text()?.hasPrefix("Leave: on the way to 10:00 ML lecture; arrive about 09:59") == true)
        XCTAssertFalse(feed(walk(.underway, leave: "09:39", minutes: 11, checked: "09:45", eta: "10:00"), at: t("09:45")),
                       "on the way, the arrival is held within 2 min too")
        XCTAssertTrue(feed(walk(.there, checked: "09:58", eta: "09:58"), at: t("09:58")))
        XCTAssertEqual(text(), "Leave: already there for 10:00 ML lecture.")

        // Late: the arrival it states moves with the clock, so it is held within 2 min.
        latch = LeaveContextLatch()
        XCTAssertTrue(feed(walk(.late, checked: "09:52", eta: "10:06", late: 6), at: t("09:52")))
        XCTAssertFalse(feed(walk(.late, checked: "09:53", eta: "10:07", late: 7), at: t("09:53")))
        XCTAssertTrue(feed(walk(.late, checked: "09:54", eta: "10:08", late: 8), at: t("09:54")))
        XCTAssertTrue(text()?.hasPrefix("Leave: now; arrive about 10:08 for 10:00 ML lecture (8 min late;") == true)

        // The latched check more than 10 min old: rebuilt with the newer one, jitter and all.
        latch = LeaveContextLatch()
        XCTAssertTrue(feed(walk(.later, checked: "08:20"), at: t("08:20")))
        XCTAssertFalse(feed(walk(.later, leave: "09:40", minutes: 15, checked: "08:25"), at: t("08:25")))
        XCTAssertFalse(feed(walk(.later, leave: "09:40", minutes: 15, checked: "08:30"), at: t("08:30")), "10 min is not more than 10")
        XCTAssertTrue(feed(walk(.later, leave: "09:40", minutes: 15, checked: "08:31"), at: t("08:31")))
        XCTAssertEqual(text(), "Leave: by 09:40 for 10:00 ML lecture, Bush House; 15 min walk (Apple Maps 08:31)." + tail)

        // The travel mode: walking to the tube with the same leave time; a route line turning to an alert; another trip.
        latch = LeaveContextLatch()
        let seminarWalk = walk(.headsUp, leave: "09:28", minutes: 27, checked: "09:23", trip: trip("cal-seminar", title: "Seminar",
                                                                                                    place: "Covent Garden"))
        XCTAssertTrue(feed(seminarWalk, at: t("09:23")))
        XCTAssertTrue(feed(tube(.headsUp, checked: "09:24"), at: t("09:24")), "walk to transit")
        XCTAssertFalse(feed(tube(.headsUp, checked: "09:25"), at: t("09:25")))
        XCTAssertTrue(feed(tube(.headsUp, checked: "09:26", severity: 6, desc: "Severe Delays"), at: t("09:26")), "good service to delays")
        XCTAssertTrue(text()?.contains("severe delays") == true)
        XCTAssertTrue(feed(walk(.headsUp, checked: "09:27"), at: t("09:27")), "another trip")
        XCTAssertTrue(text()?.contains("ML lecture") == true)

        // No travel time: a new reason rebuilds it, the same one does not; then a plan.
        latch = LeaveContextLatch()
        XCTAssertTrue(feed(nil, unavailable: .locationOff, trip: trip(), at: t("08:20")))
        XCTAssertFalse(feed(nil, unavailable: .locationOff, trip: trip(), at: t("08:25")))
        XCTAssertTrue(feed(nil, unavailable: .placeNotFound, trip: trip(), at: t("08:30")))
        XCTAssertEqual(text(), "Leave: travel time to 10:00 ML lecture unknown (place not found).")
        XCTAssertTrue(feed(walk(.later, checked: "08:35"), at: t("08:35")))
        // No trip (or leave-now off): the line goes, once.
        XCTAssertTrue(feed(nil, at: t("08:40")))
        XCTAssertNil(latch.snapshot)
        XCTAssertFalse(feed(nil, at: t("08:45")))
        // The event started more than 15 min ago: gone too.
        XCTAssertTrue(feed(walk(.later, checked: "08:50"), at: t("08:50")))
        XCTAssertTrue(feed(walk(.gone, checked: "10:16"), at: t("10:16")))
        XCTAssertNil(latch.snapshot)
    }

    func testLatchReportsAChangeOnlyWhenTheTextOrUrgencyChanges() throws {
        var latch = LeaveContextLatch()
        func feed(_ plan: LeavePlan?, unavailable: LeaveUnavailable? = nil, trip: LeaveTrip? = nil, at now: Date) -> Bool {
            let before = latch.snapshot.map { [$0.line(includeTitle: true), $0.line(includeTitle: false)] }
            let changed = latch.update(plan: plan, unavailable: unavailable, trip: trip, now: now, zone: london, uses24h: true)
            let after = latch.snapshot.map { [$0.line(includeTitle: true), $0.line(includeTitle: false)] }
            XCTAssertEqual(changed, before != after, "changed exactly when a form's text or the urgency changed (at \(now))")
            return changed
        }
        // 08:40: leaving at 09:41 is 61 min away: not urgent.
        XCTAssertTrue(feed(walk(.later, checked: "08:40"), at: t("08:40")))
        XCTAssertEqual(latch.snapshot?.urgent, false)
        // 08:41:30, the same plan: now within 60 min. The urgency alone moves the line, which gains "Mention only if asked."
        XCTAssertTrue(feed(walk(.later, checked: "08:40"), at: t("08:41", 30)))
        XCTAssertEqual(latch.snapshot?.urgent, true)
        XCTAssertEqual(latch.snapshot?.line(includeTitle: true).text,
                       "Leave: by 09:41 for 10:00 ML lecture, Bush House; 14 min walk (Apple Maps 08:40)." + tail + ask)
        // 08:51: the check is 11 min old but nothing newer came: rebuilt, unchanged, so no change is reported.
        XCTAssertFalse(feed(walk(.later, checked: "08:40"), at: t("08:51")))
        XCTAssertFalse(feed(walk(.soon, checked: "08:40"), at: t("09:12")))
        // A renamed event, caught by the 10 min rule with nothing else new: the titled form changes, the title-free one does
        // not. Reported.
        var renamed = trip()
        renamed.title = "ML lecture (moved)"
        XCTAssertTrue(feed(walk(.soon, checked: "08:40", trip: renamed), at: t("09:13")))
        XCTAssertEqual(latch.snapshot?.line(includeTitle: false).text,
                       "Leave: by 09:41 for your 10:00; 14 min walk (Apple Maps 08:40)." + tail + ask)
        XCTAssertTrue(latch.snapshot?.line(includeTitle: true).text.contains("10:00 ML lecture (moved), Bush House") == true)
        // A newer check (the latched one is long past 10 min): rebuilt and reported. Then jitter: nothing. Then a real move,
        // then the line gone.
        XCTAssertTrue(feed(walk(.soon, checked: "09:14", trip: renamed), at: t("09:14")))
        XCTAssertFalse(feed(walk(.soon, leave: "09:42", minutes: 13, checked: "09:15", trip: renamed), at: t("09:15")))
        XCTAssertTrue(feed(walk(.soon, leave: "09:44", minutes: 11, checked: "09:16", trip: renamed), at: t("09:16")))
        XCTAssertTrue(feed(nil, at: t("09:17")))
        XCTAssertFalse(feed(nil, at: t("09:18")))
    }

    func testBackToBackArrivalIsHeldWithinTwoMinutesByTheLineAndTheAskedCard() throws {
        // Critique B6: he leaves when the lecture he is in ends (10:00) for the 10:05 seminar, so with a walk of 5 min or more
        // the leave time cannot move, while the arrival the line states ("arrive about 10:10") moves with the walk. The latch
        // holds that arrival within 2 min, as it holds the late and on-the-way ones: a walk going from 10 to 11 min is jitter,
        // 10 to 15 min re-latches and reports the change.
        let seminar = trip("cal-seminar", title: "Seminar", start: "10:05", place: "Covent Garden")
        func b2b(_ minutes: Double, checked: String) -> LeavePlan {
            var p = walk(.soon, leave: "10:00", minutes: minutes, checked: checked, trip: seminar, place: "Covent Garden",
                         previousEnd: "10:00")
            p.leaveAt = max(t("10:00"), t("10:05").addingTimeInterval(-minutes * 60))
            p.etaArrive = p.leaveAt.addingTimeInterval(minutes * 60)
            p.lateMinutes = max(0, Int((p.etaArrive.timeIntervalSince(t("10:05")) / 60).rounded(.up)))
            return p
        }
        var latch = LeaveContextLatch()
        func feed(_ plan: LeavePlan, at now: Date) -> Bool {
            latch.update(plan: plan, unavailable: nil, trip: nil, now: now, zone: london, uses24h: true)
        }
        func text() -> String? { latch.snapshot?.line(includeTitle: true).text }
        XCTAssertTrue(feed(b2b(10, checked: "09:40"), at: t("09:40")))
        XCTAssertEqual(text(), "Leave: at 10:00 for 10:05 Seminar; 10 min walk, arrive about 10:10 (Apple Maps 09:40)." + tail + ask)
        XCTAssertFalse(feed(b2b(11, checked: "09:41"), at: t("09:41")), "a minute is jitter")
        XCTAssertTrue(feed(b2b(15, checked: "09:42"), at: t("09:42")), "5 min: the stale arrival goes")
        XCTAssertEqual(text(), "Leave: at 10:00 for 10:05 Seminar; 15 min walk, arrive about 10:15 (Apple Maps 09:42)." + tail + ask)
        XCTAssertEqual(latch.snapshot?.plan?.etaArrive, t("10:15"))
        // Back in time for the start, the line states no arrival: a stated one that moved 2 min or more still re-latches,
        // though the leave time moved only a minute.
        XCTAssertFalse(feed(b2b(14, checked: "09:43"), at: t("09:43")))
        XCTAssertTrue(feed(b2b(4, checked: "09:44"), at: t("09:44")))
        let onTime = try XCTUnwrap(text())
        XCTAssertTrue(onTime.hasPrefix("Leave: at 10:01 for 10:05 Seminar"), onTime)
        XCTAssertFalse(onTime.contains("arrive about"), onTime)

        // The card he asks for moves on the same rule, so it never shows a walk the line has dropped (critique B11).
        var lineAt10 = LeaveContextLatch()
        lineAt10.update(plan: b2b(10, checked: "09:40"), unavailable: nil, trip: nil, now: t("09:40"), zone: london, uses24h: true)
        var jitter = try XCTUnwrap(LeaveAskedCard(latched: lineAt10.snapshot, at: t("09:45")))
        XCTAssertFalse(jitter.refreshed(b2b(11, checked: "09:45"), at: t("09:45", 2)))
        XCTAssertEqual(jitter.plan?.route.travelMinutes, 10)
        var moved = try XCTUnwrap(LeaveAskedCard(latched: lineAt10.snapshot, at: t("09:45")))
        XCTAssertTrue(moved.refreshed(b2b(15, checked: "09:45"), at: t("09:45", 2)))
        XCTAssertEqual(moved.plan?.etaArrive, t("10:15"))
    }

    func testTenTicksWithJitterChangeTheContextKeyAtMostStagesPlusOne() throws {
        // Ten ticks a minute apart inside the active window, from the real planner, the walk jittering by a minute and
        // checked every tick. Each latched line goes into the block; the change key (which gates sendContextNow) may change
        // at most once per stage change, plus once for the first line.
        let trip = self.trip()
        let place = LeavePlace(coordinate: bushHouse, name: "Bush House", source: .geo)
        let settings = LeaveSettings(ExperienceSettings())
        var latch = LeaveContextLatch()
        var stages: [LeaveStage] = []
        var keys: [String] = []
        var rawKeys: [String] = []
        for (i, minutes) in [14, 15, 13, 14, 15, 14, 13, 14, 15, 14].enumerated() {
            let now = t("09:30", 30 + Double(i) * 60)
            let walk = LeaveRoute(kind: .walk, travelSeconds: Double(minutes) * 60 - 20, provider: .mapkitWalk, checkedAt: now)
            let inputs = LeavePlanInputs(trip: trip, place: place, fix: LeaveFix(coordinate: home, accuracy: 20, at: now), walk: walk)
            let plan = try XCTUnwrap(LeavePlanner.plan(inputs, settings: settings, now: now).plan)
            stages.append(plan.stage)
            latch.update(plan: plan, unavailable: nil, trip: nil, now: now, zone: london, uses24h: true)
            let snap = try XCTUnwrap(latch.snapshot)
            // sendContextNow's key: the block with the time bucket (one 10 min bucket here) and the latched line.
            var c = context(schedule: schedule)
            c.leaveLine = snap.line(includeTitle: true).text
            c.leaveUrgent = snap.urgent
            keys.append(c.changeKey())
            // Without the latch: the line as built this tick.
            let raw = try XCTUnwrap(line(plan, at: now))
            c.leaveLine = raw.text
            c.leaveUrgent = raw.urgent
            rawKeys.append(c.changeKey())
        }
        func changes(_ xs: [String]) -> Int { zip([""] + xs, xs).filter { $0 != $1 }.count }
        let stageChanges = zip(stages, stages.dropFirst()).filter { $0 != $1 }.count
        XCTAssertTrue(Set(stages).isSubset(of: [.soon, .headsUp]), "\(stages)")
        XCTAssertLessThanOrEqual(changes(keys), stageChanges + 1, "keys changed \(changes(keys)) times over \(stageChanges) stage changes")
        XCTAssertEqual(changes(keys), 1, "only the first line: the jitter never re-sends")
        XCTAssertEqual(changes(rawKeys), 10, "without the latch every tick would re-send the instructions")
    }

    // MARK: - Critique B9

    func testProactiveSummaryAndLineSayOnlyIfAsked() throws {
        // The urgent line ends "Mention only if asked."; a line more than 60 min ahead, "already there" and a calm unknown
        // line do not carry it.
        for c in everyLine {
            let l = try XCTUnwrap(line(c.plan, unavailable: c.unavailable, trip: trip(), at: c.at))
            XCTAssertEqual(l.text.hasSuffix(ask), l.urgent, l.text)
            XCTAssertEqual(l.text.contains("only if asked"), l.urgent, l.text)
        }
        XCTAssertEqual(LeaveContext.onlyIfAsked, "Mention only if asked.")
        // After a proactive card the block also says "Lens shows: leave card from the phone (mention it only if asked): …"
        // (the card's own summary, L2's LensLeave.lensShowsSummary). The budget may cut that summary; the urgent line,
        // outside the budget, still says it.
        let summary = "Lens shows: leave card from the phone (mention it only if asked): \"Leave in 5 min\" — by 09:41"
        var c = context(schedule: schedule, memory: fullMemory, background: "talked about trains", shows: summary)
        c.deviceLines = ["Weather: " + String(repeating: "dry and mild, ", count: 30) + "14°C."]
        let leave = try XCTUnwrap(line(walk(.headsUp, checked: "09:36"), at: t("09:36")))
        c.leaveLine = leave.text
        c.leaveUrgent = leave.urgent
        let text = c.render()
        XCTAssertFalse(text.contains("(mention it only if asked)"), "the budget cut the card's summary")
        XCTAssertTrue(text.components(separatedBy: "\n").contains(leave.text))
        XCTAssertTrue(leave.text.hasSuffix(ask))
    }
}
