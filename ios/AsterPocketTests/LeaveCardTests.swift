// Wave 2 leave-now L2 (docs/wave2/leave-now-design.md §2.1-§2.3 with its critique A5, B8, B9, C1, C3, C6): the leave
// card's exact copy for every kind, the 15-character hero in 24 h and 12 h, the sub forms that shorten at the
// conservative widths, the source time (the oldest checked time on the card), the legacy form, the title-free summaries,
// the absolute Kept hero, the re-show form and the fixed 60 s life. Synthetic trips between public landmarks only.
// Nothing here is hardware-verified.

import XCTest

final class LeaveCardTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    private var savedTable = LensWidthTable.conservative

    override func setUp() {
        super.setUp()
        savedTable = LensWidthTable.current
        LensWidthTable.current = .conservative
    }

    override func tearDown() {
        LensWidthTable.current = savedTable
        super.tearDown()
    }

    /// Monday 26 Oct 2026 (GMT, the day after the clocks went back), Europe/London wall time.
    private func at(_ h: Int, _ m: Int, _ s: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = london
        return cal.date(from: DateComponents(year: 2026, month: 10, day: 26, hour: h, minute: m, second: s))!
    }

    private func trip(_ title: String = "ML lecture", start: Date? = nil, place: String = "Bush House") -> LeaveTrip {
        LeaveTrip(key: "0123456789abcdef", title: title, start: start ?? at(10, 0), end: nil, placeText: place, placeTitle: nil,
                  geo: nil, source: .calendar)
    }

    /// A 14-minute walk to the 10:00 lecture, 5 min early: leave by 09:41, checked 09:35.
    private func walkPlan(stage: LeaveStage = .headsUp) -> LeavePlan {
        let route = LeaveRoute(kind: .walk, travelSeconds: 13 * 60 + 20, provider: .mapkitWalk, checkedAt: at(9, 35))
        return LeavePlan(trip: trip(), place: LeavePlace(coordinate: LeaveCoordinate(51.5129, -0.1171), name: "Bush House",
                                                         source: .search),
                         route: route, leaveAt: at(9, 41), arriveBy: at(9, 55), etaArrive: at(9, 55), checkedAt: at(9, 35),
                         stage: stage)
    }

    private func line(_ id: String, _ name: String, _ mode: TransitMode = .tube, severity: Int, _ text: String,
                      checked: Date? = nil) -> LineStatus {
        LineStatus(lineId: id, lineName: name, mode: mode, severity: severity, description: text, checkedAt: checked ?? at(9, 23))
    }

    /// King's Cross to the 10:00 seminar at Covent Garden on the Piccadilly line: leave by 09:28, 26 min, checked 09:23.
    private func tubePlan(_ statuses: [LineStatus]? = nil, platform: PlatformInfo? = nil) -> LeavePlan {
        let legs = [TransitLeg(mode: .walking, durationSeconds: 180),
                    TransitLeg(mode: .tube, lineId: "piccadilly", lineName: "Piccadilly", durationSeconds: 1200, departAt: at(9, 31),
                               fromName: "King's Cross St. Pancras Underground Station", fromNaptan: "940GZZLUKSX"),
                    TransitLeg(mode: .walking, durationSeconds: 180)]
        let route = LeaveRoute(kind: .transit, travelSeconds: 26 * 60, departAt: at(9, 28), arriveAt: at(9, 54), legs: legs,
                               walkToFirstStop: 180, provider: .tfl, checkedAt: at(9, 23))
        return LeavePlan(trip: trip("Seminar", place: "Covent Garden"),
                         place: LeavePlace(coordinate: LeaveCoordinate(51.5129, -0.1243), name: "Covent Garden", source: .search),
                         route: route, leaveAt: at(9, 28), arriveBy: at(9, 55), etaArrive: at(9, 54),
                         statuses: statuses ?? [line("piccadilly", "Piccadilly", severity: 10, "Good Service")], platform: platform,
                         checkedAt: at(9, 23), stage: .headsUp)
    }

    private func card(_ kind: LensLeave.Kind, _ plan: LeavePlan, now: Date, h24: Bool = true, movedFrom: Date? = nil) -> LensLeave {
        LeaveCardBuilder.card(kind, plan: plan, now: now, zone: london, uses24h: h24, movedFrom: movedFrom)
    }

    // MARK: Copy

    func testWalkHeadsUpStrings() {
        let c = card(.headsUp, walkPlan(), now: at(9, 35, 30))
        XCTAssertEqual(c.kind, .headsUp)
        XCTAssertEqual(c.hero, "Leave in 6 min", "N = ceil((09:41 - 09:35:30) / 60)")
        XCTAssertEqual(c.sub, ["by 09:41 · 14 min walk", "by 09:41 · 14 min", "by 09:41"])
        XCTAssertEqual(c.eventTime, "10:00")
        XCTAssertEqual(c.title, "ML lecture")
        XCTAssertEqual(c.place, "Bush House")
        XCTAssertEqual(c.source, "Apple Maps · 09:35")
        XCTAssertNil(c.status)
        XCTAssertFalse(c.statusAlert)
        XCTAssertNil(c.platform)
        XCTAssertEqual(c.leaveClock, "09:41")
        XCTAssertEqual(c.leaveAt, at(9, 41))
        XCTAssertEqual(card(.headsUp, walkPlan(), now: at(9, 36)).hero, "Leave in 5 min")

        // The timetable's hedge and zone tag ride on the event time; the place is cut at a word to 14 characters.
        var hedged = walkPlan()
        hedged.trip.hedged = true
        hedged.trip.zoneId = "Europe/London"
        hedged.trip.zoneTag = "UK"
        hedged.place.name = "Imperial College London, Exhibition Road"
        let h = card(.headsUp, hedged, now: at(9, 36))
        XCTAssertEqual(h.eventTime, "10:00? UK")
        XCTAssertEqual(h.place, "Imperial")
        XCTAssertEqual(LeaveCopy.shortName("King's Cross St. Pancras"), "King's Cross")
        XCTAssertEqual(LeaveCopy.shortName("Covent Garden"), "Covent Garden")
    }

    func testTransitStatusAndPlatformRows() {
        // C1: no status row while every line is on good service.
        let good = card(.headsUp, tubePlan(), now: at(9, 23))
        XCTAssertNil(good.status)
        XCTAssertEqual(good.hero, "Leave in 5 min")
        XCTAssertEqual(good.sub, ["by 09:28 · Piccadilly 26 min", "by 09:28 · 26 min", "by 09:28"])
        XCTAssertEqual(good.source, "TfL · 09:23")

        let severe = card(.headsUp, tubePlan([line("piccadilly", "Piccadilly", severity: 6, "Severe Delays")]), now: at(9, 23))
        XCTAssertEqual(severe.status, "Piccadilly: severe delays")
        XCTAssertTrue(severe.statusAlert)

        // More than one line off good service: the worst one, with "+1".
        let two = card(.headsUp, tubePlan([line("victoria", "Victoria", severity: 9, "Minor Delays"),
                                           line("piccadilly", "Piccadilly", severity: 6, "Severe Delays"),
                                           line("central", "Central", severity: 10, "Good Service")]), now: at(9, 23))
        XCTAssertEqual(two.status, "Piccadilly: severe delays +1")
        XCTAssertTrue(two.statusAlert)

        // Information (no glyph), bus and Elizabeth line names.
        let info = card(.headsUp, tubePlan([line("26", "26", .bus, severity: 0, "Special Service")]), now: at(9, 23))
        XCTAssertEqual(info.status, "Bus 26: special service")
        XCTAssertFalse(info.statusAlert)
        let lizzy = card(.headsUp, tubePlan([line("elizabeth", "Elizabeth line", .elizabethLine, severity: 9, "Minor Delays")]),
                         now: at(9, 23))
        XCTAssertEqual(lizzy.status, "Elizabeth: minor delays")

        // The alert flag (design §6.6): 1-7, 9, 11, 15-17 and 20; good 10 and 18; the rest information.
        let alert: Set<Int> = [1, 2, 3, 4, 5, 6, 7, 9, 11, 15, 16, 17, 20]
        for code in 0...20 {
            let level = LineStatus.level(code)
            XCTAssertEqual(level == .alert, alert.contains(code), "severity \(code)")
            XCTAssertEqual(level == .good, code == 10 || code == 18, "severity \(code)")
        }
        XCTAssertEqual(LineStatus.level(42), .info, "an unknown code is shown without the glyph")

        // Platforms: tube (the stop name shortened), bus stop, rail.
        let tube = PlatformInfo(kind: .tube, platform: "Platform 6", stopName: "King's Cross St. Pancras Underground Station",
                                at: at(9, 35), checkedAt: at(9, 23))
        XCTAssertEqual(card(.headsUp, tubePlan(platform: tube), now: at(9, 23)).platform, "Platform 6 · King's Cross 09:35")
        let bus = PlatformInfo(kind: .bus, platform: "F", stopName: nil, at: at(9, 43), checkedAt: at(9, 23))
        XCTAssertEqual(card(.headsUp, tubePlan(platform: bus), now: at(9, 23)).platform, "Stop F · 09:43")
        let rail = PlatformInfo(kind: .rail, platform: "Platform 2", stopName: "Farringdon Rail Station", at: at(9, 37),
                                checkedAt: at(9, 23))
        XCTAssertEqual(card(.headsUp, tubePlan(platform: rail), now: at(9, 23)).platform, "Platform 2 · 09:37")
    }

    func testNowLateChangeAskedUnderwayThereUnknown() {
        // Leave now (behind "Remind me again", critique D1).
        let now = card(.now, walkPlan(stage: .now), now: at(9, 41, 20))
        XCTAssertEqual(now.hero, "Leave now")
        XCTAssertEqual(now.sub, ["for 10:00 · 14 min walk", "for 10:00 · 14 min", "for 10:00"])
        XCTAssertEqual(now.leaveClock, "09:41")

        // Running late.
        var latePlan = walkPlan(stage: .late)
        latePlan.etaArrive = at(10, 6)
        latePlan.lateMinutes = 6
        latePlan.checkedAt = at(9, 47)
        latePlan.route.checkedAt = at(9, 47)
        let late = card(.late, latePlan, now: at(9, 47))
        XCTAssertEqual(late.hero, "Running late")
        XCTAssertEqual(late.sub, ["arrive 10:06 · 6 min late", "arrive 10:06", "6 min late"])
        XCTAssertEqual(late.source, "Apple Maps · 09:47")
        XCTAssertNil(late.leaveClock, "the Kept row says Running late, not a leave time already past")
        // C1: a late card on a disrupted line says why in the body.
        var lateTube = tubePlan([line("piccadilly", "Piccadilly", severity: 6, "Severe Delays")])
        lateTube.stage = .late
        lateTube.etaArrive = at(10, 6)
        lateTube.lateMinutes = 6
        XCTAssertEqual(card(.late, lateTube, now: at(9, 33)).sub,
                       ["6 min late · severe delays", "arrive 10:06 · 6 min late", "arrive 10:06", "6 min late"])

        // Change: the re-planned journey starts 4 min earlier and is already due, on a line with severe delays (C1).
        var changed = tubePlan([line("piccadilly", "Piccadilly", severity: 6, "Severe Delays", checked: at(9, 25))])
        changed.leaveAt = at(9, 24)
        changed.route.departAt = at(9, 24)
        changed.checkedAt = at(9, 25)
        changed.route.checkedAt = at(9, 25)
        let change = card(.change, changed, now: at(9, 25), movedFrom: at(9, 28))
        XCTAssertEqual(change.hero, "Leave now")
        XCTAssertEqual(change.sub, ["4 min earlier · severe delays", "severe delays · by 09:24", "severe delays · 09:24", "by 09:24"])
        XCTAssertEqual(change.status, "Piccadilly: severe delays")
        XCTAssertTrue(change.statusAlert)
        XCTAssertEqual(change.source, "TfL · 09:25")
        // A change with no disruption (the walk got longer): the move and the new time.
        var longer = walkPlan()
        longer.leaveAt = at(9, 37)
        let moved = card(.change, longer, now: at(9, 33), movedFrom: at(9, 41))
        XCTAssertEqual(moved.hero, "Leave in 4 min")
        XCTAssertEqual(moved.sub, ["4 min earlier · by 09:37", "4 min earlier · 09:37", "by 09:37"])

        // Asked, more than 15 min away: the absolute time.
        let far = card(.asked, walkPlan(stage: .soon), now: at(9, 19))
        XCTAssertEqual(far.kind, .asked)
        XCTAssertEqual(far.hero, "Leave by 09:41")
        XCTAssertEqual(far.sub, ["14 min walk", "14 min"])
        XCTAssertEqual(card(.asked, tubePlan(), now: at(9, 0)).sub, ["26 min · Piccadilly", "26 min"])
        // Asked within 15 min: the heads-up copy.
        let near = card(.asked, walkPlan(), now: at(9, 35, 30))
        XCTAssertEqual(near.hero, "Leave in 6 min")
        XCTAssertEqual(near.sub, ["by 09:41 · 14 min walk", "by 09:41 · 14 min", "by 09:41"])
        // Asked on the way, and there.
        var underway = walkPlan(stage: .underway)
        underway.etaArrive = at(9, 58)
        let onTheWay = card(.asked, underway, now: at(9, 52))
        XCTAssertEqual(onTheWay.hero, "Arrive 09:58")
        XCTAssertEqual(onTheWay.sub, ["6 min left"])
        let there = card(.asked, walkPlan(stage: .there), now: at(9, 54))
        XCTAssertEqual(there.hero, "You're there")
        XCTAssertEqual(there.sub, ["for 10:00"])

        // Asked with no travel time: every reason, no place, no source.
        let reasons: [(LeaveUnavailable, String)] = [(.locationOff, "Location off for Aster"), (.preciseOff, "Precise location off"),
                                                     (.locationNotReady, "Location not ready"), (.placeNotFound, "Place not found"),
                                                     (.noRoute, "No route found")]
        for (reason, text) in reasons {
            let u = LeaveCardBuilder.unknownCard(reason: reason, trip: trip(), zone: london, uses24h: true)
            XCTAssertEqual(u.kind, .asked)
            XCTAssertEqual(u.hero, "No travel time")
            XCTAssertEqual(u.sub, [text])
            XCTAssertEqual(u.eventTime, "10:00")
            XCTAssertEqual(u.title, "ML lecture")
            XCTAssertNil(u.place)
            XCTAssertNil(u.source)
            XCTAssertNil(u.leaveClock)
            XCTAssertEqual(LeaveCopy.reasonText(reason), text)
        }
    }

    func testHeroWithin15CharactersIn24hAnd12h() {
        XCTAssertEqual(card(.asked, walkPlan(stage: .soon), now: at(9, 19)).hero, "Leave by 09:41")
        XCTAssertEqual(card(.asked, walkPlan(stage: .soon), now: at(9, 19), h24: false).hero, "Leave by 9:41am")
        for (h, m, expected) in [(10, 41, "Leave 10:41am"), (12, 5, "Leave 12:05pm"), (11, 59, "Leave 11:59am"), (21, 7, "Leave by 9:07pm")] {
            var p = walkPlan(stage: .soon)
            p.leaveAt = at(h, m)
            XCTAssertEqual(card(.asked, p, now: at(h, m).addingTimeInterval(-3600), h24: false).hero, expected)
            XCTAssertEqual(LeaveCopy.absoluteHero(clock: LeaveCopy.clock(at(h, m), zone: london, uses24h: false)), expected)
        }
        // The relative hero holds up to 15 minutes ("Leave in 15 min" is 15 characters); beyond that, the clock.
        var p = walkPlan()
        XCTAssertEqual(card(.headsUp, p, now: at(9, 26)).hero, "Leave in 15 min")
        XCTAssertEqual(card(.headsUp, p, now: at(9, 25)).hero, "Leave by 09:41")
        p.leaveAt = at(10, 41)
        XCTAssertEqual(card(.headsUp, p, now: at(10, 15), h24: false).hero, "Leave 10:41am")

        // Every kind's hero, in both clocks, across the day: at most 15 characters.
        var heroes: [String] = []
        for h24 in [true, false] {
            for (h, m) in [(0, 5), (9, 41), (10, 58), (12, 5), (12, 59), (23, 59)] {
                var w = walkPlan()
                w.leaveAt = at(h, m)
                w.etaArrive = at(h, m).addingTimeInterval(840)
                let t = at(h, m)
                for (kind, now) in [(LensLeave.Kind.headsUp, t.addingTimeInterval(-300)), (.now, t), (.late, t.addingTimeInterval(400)),
                                    (.change, t.addingTimeInterval(-120)), (.asked, t.addingTimeInterval(-3000)), (.asked, t.addingTimeInterval(-60))] {
                    heroes.append(card(kind, w, now: now, h24: h24, movedFrom: t.addingTimeInterval(240)).hero)
                }
                var u = w
                u.stage = .underway
                u.etaArrive = at(h, m)
                heroes.append(card(.asked, u, now: t.addingTimeInterval(-300), h24: h24).hero)
                u.stage = .there
                heroes.append(card(.asked, u, now: t, h24: h24).hero)
            }
            heroes.append(LeaveCardBuilder.unknownCard(reason: .noRoute, trip: trip(), zone: london, uses24h: h24).hero)
        }
        XCTAssertTrue(heroes.contains("Arrive 10:58am"))
        for hero in heroes { XCTAssertLessThanOrEqual(LensText.visibleLength(hero), 15, hero) }
    }

    func testSubFormsShortenAtConservativeWidths() {
        let table = LensWidthTable.conservative
        let walk = card(.headsUp, walkPlan(), now: at(9, 36))
        XCTAssertEqual(LensV2Composer.leaveSubForm(walk, table: table), "by 09:41 · 14 min walk", "about 22 characters fit")
        let tube = card(.headsUp, tubePlan(), now: at(9, 23))
        XCTAssertEqual(LensV2Composer.leaveSubForm(tube, table: table), "by 09:28 · 26 min", "the line name goes first")
        var changed = tubePlan([line("piccadilly", "Piccadilly", severity: 6, "Severe Delays")])
        changed.leaveAt = at(9, 24)
        let change = card(.change, changed, now: at(9, 25), movedFrom: at(9, 28))
        XCTAssertEqual(LensV2Composer.leaveSubForm(change, table: table), "severe delays · 09:24", "the reason stays in body (C1)")
        var latePlan = walkPlan(stage: .late)
        latePlan.etaArrive = at(10, 6)
        latePlan.lateMinutes = 6
        XCTAssertEqual(LensV2Composer.leaveSubForm(card(.late, latePlan, now: at(9, 47)), table: table), "arrive 10:06")
        // A calibrated (wider) table shows the longer forms.
        let wide = LensWidthTable.calibrated(LensCalibration(headingCpl: 22, bodyCpl: 30, metaCpl: 40, buttonMaxChars: 9,
                                                             measuredAt: "2026-10-26"))
        XCTAssertEqual(LensV2Composer.leaveSubForm(tube, table: wide), "by 09:28 · Piccadilly 26 min")
        XCTAssertEqual(LensV2Composer.leaveSubForm(change, table: wide), "4 min earlier · severe delays")
        // Nothing fits: the last (shortest) form.
        var none = walk
        none.sub = ["a form far too long to fit on one body line of the lens", "still much too long for one body line here"]
        XCTAssertEqual(LensV2Composer.leaveSubForm(none, table: table), "still much too long for one body line here")
        // Every card's forms run from the longest to the shortest, without repeats.
        for c in [walk, tube, change, card(.late, latePlan, now: at(9, 47)), card(.asked, tubePlan(), now: at(9, 0))] {
            XCTAssertEqual(Set(c.sub).count, c.sub.count, "\(c.sub)")
            XCTAssertEqual(c.sub.map { table.width($0, .body) }, c.sub.map { table.width($0, .body) }.sorted(by: >), "\(c.sub)")
        }
    }

    /// C3: the source time is the oldest checked time of everything the card shows.
    func testSourceTimeIsTheOldestCheckedTime() {
        let olderStatus = tubePlan([line("piccadilly", "Piccadilly", severity: 6, "Severe Delays", checked: at(9, 21))])
        XCTAssertEqual(card(.headsUp, olderStatus, now: at(9, 23)).source, "TfL · 09:21")
        // A line on good service is not on the card, so its time does not count.
        let hidden = tubePlan([line("piccadilly", "Piccadilly", severity: 10, "Good Service", checked: at(9, 20))])
        XCTAssertEqual(card(.headsUp, hidden, now: at(9, 23)).source, "TfL · 09:23")
        let platform = PlatformInfo(kind: .tube, platform: "Platform 6", stopName: "King's Cross St. Pancras Underground Station",
                                    at: at(9, 35), checkedAt: at(9, 22))
        XCTAssertEqual(card(.headsUp, tubePlan(platform: platform), now: at(9, 23)).source, "TfL · 09:22")
        // Never the send time: a card built later keeps the checked time.
        XCTAssertEqual(card(.headsUp, walkPlan(), now: at(9, 39)).source, "Apple Maps · 09:35")
    }

    func testLegacyAnswer() {
        let c = card(.headsUp, walkPlan(), now: at(9, 35, 30))
        let prov = LensProvenance(glyph: .checkmarkCircle, text: "Apple Maps · 09:35", isMemoryDisclosure: false)
        // The v1 plate (512 px) wraps body lines: it gets the first sub form that fits one line there.
        XCTAssertEqual(c.legacyAnswer, .answer(hero: "Leave in 6 min", lines: ["by 09:41 · 14 min", "10:00 ML lecture · Bush House"],
                                               provenance: prov))
        let content = LensContent.leave(c)
        XCTAssertEqual(content.legacyEquivalent, c.legacyAnswer)
        XCTAssertNotEqual(content.legacyEquivalent, content, "legacyEquivalent ends in default: the leave case never maps to itself")
        XCTAssertEqual(content.kindName, "leave")
        XCTAssertFalse(content.isPinnedKind)
        // The v1 plate gets the first sub form that fits it.
        guard case .answer(_, let lines, _) = card(.headsUp, tubePlan(), now: at(9, 23)).legacyAnswer else { return XCTFail("answer") }
        XCTAssertEqual(lines, ["by 09:28 · 26 min", "10:00 Seminar · Covent Garden"])
        // An alert status takes the trip's line: the v1 plate draws two lines, and an alert is never dropped, so a v1
        // fallback (an overflowing v2 frame) keeps it. A status that is not an alert leaves the trip line.
        let severe = card(.headsUp, tubePlan([line("piccadilly", "Piccadilly", severity: 6, "Severe Delays")]), now: at(9, 23))
        XCTAssertEqual(severe.legacyAnswer, .answer(hero: "Leave in 5 min", lines: ["by 09:28 · 26 min", "Piccadilly: severe delays"],
                                                    provenance: LensProvenance(glyph: .checkmarkCircle, text: "TfL · 09:23",
                                                                               isMemoryDisclosure: false)))
        XCTAssertEqual(LensPlateLayout.rawLines(for: .leave(severe)), LensPlateLayout.rawLines(for: severe.legacyAnswer))
        let info = card(.headsUp, tubePlan([line("26", "26", .bus, severity: 0, "Special Service")]), now: at(9, 23))
        guard case .answer(_, let infoLines, _) = info.legacyAnswer else { return XCTFail("answer") }
        XCTAssertEqual(infoLines, ["by 09:28 · 26 min", "10:00 Seminar · Covent Garden"])
        // The unknown card: no place, no provenance.
        let u = LeaveCardBuilder.unknownCard(reason: .locationOff, trip: trip(), zone: london, uses24h: true)
        XCTAssertEqual(u.legacyAnswer, .answer(hero: "No travel time", lines: ["Location off for Aster", "10:00 ML lecture"], provenance: nil))
        // Every legacy switch site reads the legacy form (or the card's own strings).
        XCTAssertEqual(LensFrames.restingRail(for: content, hasSources: true).primary, .done)
        XCTAssertNil(LensFrames.restingRail(for: content, hasSources: true).secondary)
        XCTAssertEqual(CardValidator.visibleCharacters(content), CardValidator.visibleCharacters(c.legacyAnswer))
        XCTAssertEqual(CardText.lines(of: content), CardText.lines(of: c.legacyAnswer))
        XCTAssertEqual(HeightEstimator.plateRows(content), HeightEstimator.plateRows(c.legacyAnswer))
        XCTAssertEqual(LensPlateLayout.rawLines(for: content), LensPlateLayout.rawLines(for: c.legacyAnswer))
        XCTAssertEqual(LensTextLog.strings(of: content), c.visibleStrings)
        XCTAssertEqual(c.visibleStrings, ["Leave in 6 min", "by 09:41 · 14 min walk", "10:00", "ML lecture", "Bush House",
                                          "Apple Maps · 09:35"])
        XCTAssertGreaterThan(LensFrameDeriver.wordCount(content), 5)
    }

    /// A5 and B9: the model-facing summary and the History card carry no title, no place and no origin station.
    func testSummariesHaveNoTitleOrPlaceOrOrigin() {
        let c = card(.headsUp, walkPlan(), now: at(9, 36))
        XCTAssertEqual(c.historySummary, "Leave in 5 min · by 09:41 · 14 min walk")
        XCTAssertEqual(c.lensShowsSummary, "leave card from the phone (mention it only if asked): \"Leave in 5 min\" — by 09:41")
        let platform = PlatformInfo(kind: .tube, platform: "Platform 6", stopName: "King's Cross St. Pancras Underground Station",
                                    at: at(9, 35), checkedAt: at(9, 23))
        var changed = tubePlan([line("piccadilly", "Piccadilly", severity: 6, "Severe Delays")], platform: platform)
        changed.leaveAt = at(9, 24)
        var latePlan = walkPlan(stage: .late)
        latePlan.etaArrive = at(10, 6)
        latePlan.lateMinutes = 6
        let cards = [c, card(.headsUp, tubePlan(platform: platform), now: at(9, 23)), card(.change, changed, now: at(9, 25), movedFrom: at(9, 28)),
                     card(.late, latePlan, now: at(9, 47)), card(.asked, walkPlan(stage: .soon), now: at(9, 19)),
                     LeaveCardBuilder.unknownCard(reason: .placeNotFound, trip: trip(), zone: london, uses24h: true)]
        for x in cards {
            for s in [x.historySummary, x.lensShowsSummary] {
                for secret in ["ML lecture", "Seminar", "Bush House", "Covent Garden", "King's Cross", "Platform"] {
                    XCTAssertFalse(s.contains(secret), "\(s) carries \(secret)")
                }
            }
        }
        // He asked for this one: no "mention it only if asked".
        let asked = card(.asked, walkPlan(stage: .soon), now: at(9, 19))
        XCTAssertEqual(asked.lensShowsSummary, "leave card from the phone: \"Leave by 09:41\" — 14 min walk")
        XCTAssertEqual(asked.historySummary, "Leave by 09:41 · 14 min walk")
    }

    func testKeptIsAbsoluteAndRecentIsNil() {
        let content = LensContent.leave(card(.headsUp, walkPlan(), now: at(9, 36)))
        XCTAssertEqual(LensV2Composer.heroValue(content), "Leave 09:41")
        XCTAssertNil(LensV2Composer.recentText(content))
        XCTAssertEqual(LensMemoryGate.keptText(content, origin: .provider), "Leave 09:41")
        var book = LV2RecentBook()
        XCTAssertFalse(book.note(content, origin: .provider, at: at(9, 36)), "a leave card never enters Recent or Last answer")
        XCTAssertEqual(LensV2Composer.heroValue(.leave(card(.headsUp, walkPlan(), now: at(9, 36), h24: false))), "Leave 9:41am")
        // Kinds without a leave time keep their own hero.
        let unknown = LeaveCardBuilder.unknownCard(reason: .noRoute, trip: trip(), zone: london, uses24h: true)
        XCTAssertEqual(LensV2Composer.heroValue(.leave(unknown)), "No travel time")
    }

    /// B8: "show that again" and a restored Kept card never replay a relative hero that may be minutes old.
    func testReshowRebuildsTheRelativeHero() {
        let c = card(.headsUp, walkPlan(), now: at(9, 36))
        XCTAssertEqual(c.hero, "Leave in 5 min")
        guard case .leave(let r) = LensContent.leave(c).reshowForm else { return XCTFail("leave") }
        XCTAssertEqual(r.hero, "Leave by 09:41")
        XCTAssertEqual(r.sub, ["14 min walk", "14 min"], "the clock is in the hero now")
        XCTAssertEqual(r.leaveAt, c.leaveAt)
        XCTAssertEqual(LensContent.leave(r).reshowForm, .leave(r), "idempotent")
        // "Leave now" too, and the 12 h fallback.
        guard case .leave(let n) = LensContent.leave(card(.now, walkPlan(stage: .now), now: at(9, 41))).reshowForm else { return XCTFail() }
        XCTAssertEqual(n.hero, "Leave by 09:41")
        var p = walkPlan()
        p.leaveAt = at(10, 41)
        guard case .leave(let t) = LensContent.leave(card(.headsUp, p, now: at(10, 36), h24: false)).reshowForm else { return XCTFail() }
        XCTAssertEqual(t.hero, "Leave 10:41am")
        // A change card keeps its reason.
        var changed = tubePlan([line("piccadilly", "Piccadilly", severity: 6, "Severe Delays")])
        changed.leaveAt = at(9, 24)
        guard case .leave(let ch) = LensContent.leave(card(.change, changed, now: at(9, 25), movedFrom: at(9, 28))).reshowForm else {
            return XCTFail()
        }
        XCTAssertEqual(ch.hero, "Leave by 09:24")
        XCTAssertEqual(ch.sub, ["4 min earlier · severe delays", "severe delays"])
        // On the way: the hero is already a clock; the minutes left are not replayed, the event time takes their place.
        var underway = walkPlan(stage: .underway)
        underway.etaArrive = at(9, 58)
        let onTheWay = card(.asked, underway, now: at(9, 52))
        XCTAssertEqual(onTheWay.sub, ["6 min left"])
        guard case .leave(let u) = LensContent.leave(onTheWay).reshowForm else { return XCTFail() }
        XCTAssertEqual(u.hero, "Arrive 09:58")
        XCTAssertEqual(u.sub, ["for 10:00"])
        XCTAssertEqual(LensContent.leave(u).reshowForm, .leave(u), "idempotent")
        // Already absolute cards and every other content come back unchanged.
        let far = LensContent.leave(card(.asked, walkPlan(stage: .soon), now: at(9, 19)))
        XCTAssertEqual(far.reshowForm, far)
        let unknown = LensContent.leave(LeaveCardBuilder.unknownCard(reason: .noRoute, trip: trip(), zone: london, uses24h: true))
        XCTAssertEqual(unknown.reshowForm, unknown)
        let answer = LensContent.answer(hero: "22:00", lines: ["Lidl"], provenance: nil)
        XCTAssertEqual(answer.reshowForm, answer)
    }

    /// C6: 60 s from the send, whatever "cards until topic change" says (with it off a card would get the 19 s hard stop).
    func testLeaveCardLivesSixtySeconds() {
        let frame = LensFrames.card(id: "a_leave", .leave(card(.headsUp, walkPlan(), now: at(9, 36))), rail: LensRail(.listening, primary: .done))
        let slot = LensCardSlot(card: frame, sentAt: 100, pinned: false, position: 0, total: 1, fixedDeadline: nil, restingRail: nil)
        for untilTopicChange in [false, true] {
            for words in [3, 30] {
                XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: slot, speechEndedAt: 101, words: words, scale: .shorter,
                                                             untilTopicChange: untilTopicChange), 160)
            }
        }
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: slot, speechEndedAt: nil, words: 10, scale: .standard), 100 + LensTiming.cardUntilTopicChange)
    }
}
