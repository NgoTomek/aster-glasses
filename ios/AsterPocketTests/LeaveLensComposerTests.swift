// Wave 2 leave-now L2 (docs/wave2/leave-now-design.md §2.1-§2.2): the Lens v2 "leave" screen. Every sample and the
// heaviest card fit both modes at the conservative widths, also with what rides on a card in the app (the route
// qualifier or the task board's summary, "Pinch to stop", a memo's REC row); the hero, the sub and an alert status are
// never dropped, and the trip row only goes while walking, before an alert status (a row is kept there for a note);
// walking puts the hero nearest the rail; the strip skips the next event; nothing ticks; and the rows are chosen with the
// tallest rail the card can get and with one note row counted the same whichever note the voice state puts on the card,
// so neither the mic closing (Listening · Done -> Mic off · Talk | Done) nor the note changing with the voice state ever
// re-lays the card out (the lens-glasses#1 lesson, fix-ios-b f727fab and main's d622bff). Sample words only. Nothing here
// is hardware-verified.

import XCTest

final class LeaveLensComposerTests: XCTestCase {
    /// 2 Oct 2026 14:02 UTC (15:02 in London), as the samples.
    private let wall0 = LensV2Samples.wall0
    private let doneRail = LensRail(.listening, primary: .done)
    private let micOffRail = LensRail(.micOff, primary: .talk, secondary: .done)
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

    /// What rides on a leave card in the app (LensStateModel.cardFrame, recordingFrame): nothing; while listening the route
    /// qualifier (the screen may drop it) or the task board's summary (status channel: never dropped, read from the same
    /// board the context carries); while Aster speaks on a half-duplex route "Pinch to stop" (degraded: never dropped);
    /// during a memo the REC row (`memo` set, the REC note).
    private enum Extra: String, CaseIterable { case none, route, summary, pinch, rec }

    private func apply(_ extra: Extra, _ f: inout LensFrame, _ c: inout LensV2Context) {
        switch extra {
        case .none: break
        case .route: f.note = LensFrames.routeNote("Earbud mic")
        case .summary:
            let tasks = [LensV2Samples.task(1, "Pret prices"), LensV2Samples.task(2, "Leeds trains", .done, finished: 995)]
            c.tasks = tasks
            f.note = summaryNote(tasks, now: c.now)
        case .pinch: f.note = LensFrames.pinchToStopNote
        case .rec:
            c.memo = MemoLensState(since: c.now - 65)
            f.note = LensFrames.recNote(elapsed: 65, step: LensTiming.recNoteStepOverCard)
        }
    }

    /// The rails a card can have with `extra` (LensStateModel.cardFrame): Listening · Done, the stacked Mic off · Talk | Done
    /// and Speaking · Stop, except that the route qualifier rides only the one-row rails (it may drop under the stacked one,
    /// as on the calendar card); during a memo also its own Recording · Stop.
    private func rails(_ extra: Extra) -> [LensRail] {
        switch extra {
        case .route: return [doneRail, LensFrames.speakingRail]
        case .rec: return [doneRail, micOffRail, LensFrames.recordingRail]
        case .none, .summary, .pinch: return [doneRail, micOffRail, LensFrames.speakingRail]
        }
    }

    /// The board's one note row as LensStateModel.summaryNote builds it ("1 running · 1 ready"), nil for an empty board.
    private func summaryNote(_ tasks: [TaskItem], now: Double) -> LensNote? {
        TaskCopy.summaryNote(tasks, now: now).map { LensNote(TaskCopy.summaryGlyph(tasks), $0, channel: .status) }
    }

    /// Every (rail, note) pair LensStateModel.cardFrame gives a leave card (not pinned, no rail of its own) with `board` on
    /// the task board: listening, the route qualifier else the board's summary; Aster speaking, "Pinch to stop" on a
    /// half-duplex route, else Caption Aster, else the route qualifier; the mic off, a ready result else the summary
    /// (Mic off · Stop while Aster speaks with the mic closed); connecting, a tool without the work slot and a look, the
    /// route qualifier.
    private func cardStates(board: [TaskItem]) -> [(name: String, rail: LensRail, note: LensNote?)] {
        let summary = summaryNote(board, now: 1000)
        let route = LensFrames.routeNote("Earbud mic")
        let speaking = LensFrames.speakingRail
        return [
            ("listening", doneRail, summary),
            ("listening, earbud mic", doneRail, route),
            ("speaking", speaking, nil),
            ("speaking, half duplex", speaking, LensFrames.pinchToStopNote),
            ("speaking, captions", speaking, LensFrames.captionNote("It is a seventeen minute walk, so leave by 15:08")),
            ("speaking, earbud mic", speaking, route),
            ("mic off", micOffRail, summary),
            ("mic off, a result ready", micOffRail, LensFrames.resultReadyNote(topic: "Pret prices")),
            ("mic off, Aster speaking", LensFrames.micOffStopRail, summary),
            ("connecting", LensRail(.connecting, primary: .done), route),
            ("working", LensRail(.working, primary: .done), route),
            ("looking", LensFrames.lookingRail, route),
        ]
    }

    private func ctx(_ mode: LV2Mode, weather: Bool = true) -> LensV2Context {
        var c = LensV2Context()
        c.mode = mode
        c.now = 1000
        c.wallOffset = wall0 - 1000
        c.timeZone = TimeZone(identifier: "Europe/London")!
        if weather { c.weather = LV2Weather(temperature: "14°", condition: "light rain", outlook: nil) }
        c.events = [LV2Event(title: "ML lecture", start: Date(timeIntervalSince1970: wall0 + 1680), end: nil, location: "Bush House")]
        return c
    }

    private func walk() -> LensLeave {
        LensLeave(kind: .headsUp, hero: "Leave in 6 min", sub: ["by 15:08 · 17 min walk", "by 15:08 · 17 min", "by 15:08"],
                  eventTime: "15:30", title: "ML lecture", place: "Bush House", source: "Apple Maps · 15:01", leaveClock: "15:08",
                  summaryTail: "by 15:08")
    }

    /// The heaviest card: a long title, a 14-character place, an alert status, a platform and the source.
    private func heavy() -> LensLeave {
        LensLeave(kind: .change, hero: "Leave in 12 min",
                  sub: ["4 min earlier · part suspended", "part suspended · by 15:14", "part suspended · 15:14", "by 15:14"],
                  eventTime: "15:40? UK", title: "Advanced Machine Learning Systems lecture", place: "Harland Campus",
                  status: "Hammersmith & City: part suspended +1", statusAlert: true, platform: "Platform 6 · King's Cross 15:20",
                  source: "TfL · 15:01", leaveClock: "15:14", summaryTail: "by 15:14")
    }

    private func frame(_ l: LensLeave, rail: LensRail? = nil, lift: Double = 0) -> LensFrame {
        LensFrames.card(id: "a_leave", .leave(l), rail: rail ?? doneRail, lift: lift)
    }

    private func compose(_ l: LensLeave, _ c: LensV2Context, rail: LensRail? = nil, lift: Double = 0, extra: Extra = .none) -> LV2Frame {
        var f = frame(l, rail: rail, lift: lift)
        var c = c
        apply(extra, &f, &c)
        return LensV2Composer.compose(f, c)!
    }

    /// The rows that never go: the hero (never cut), the sub, an alert status with its glyph, the note or the REC row; and
    /// the trip, except while walking with an alert status (a row is kept there for a note, so the trip is the row that
    /// goes when the alert needs its room, note or no note).
    private func assertKeepsTheCard(_ f: LV2Frame, _ l: LensLeave, extra: Extra, _ name: String,
                                    file: StaticString = #filePath, line: UInt = #line) {
        let hero = lines(f, "hero")
        XCTAssertTrue(hero.contains { $0.main.text == l.hero && $0.neverCut }, "\(name): the hero", file: file, line: line)
        if !l.sub.isEmpty {
            XCTAssertTrue(hero.contains { l.sub.contains($0.main.text) && $0.main.style == .body }, "\(name): the sub", file: file, line: line)
        }
        if l.statusAlert, let status = l.status {
            XCTAssertEqual(lines(f, "status").first?.main.text, status, "\(name): the alert status", file: file, line: line)
            XCTAssertEqual(lines(f, "status").first?.glyph, .exclamationTriangle, name, file: file, line: line)
        }
        if !(f.mode == .moving && l.statusAlert) {
            XCTAssertTrue(lines(f, "trip").contains { $0.lead?.text == l.eventTime }, "\(name): the trip", file: file, line: line)
        }
        switch extra {
        case .none: break
        case .rec: XCTAssertNotNil(f.main.first { $0.tag == "rec" }, "\(name): the REC row", file: file, line: line)
        // The route qualifier may drop on this screen, but it fits in the room kept for a note.
        case .route, .summary, .pinch: XCTAssertNotNil(f.main.first { $0.tag == "note" }, "\(name): the note", file: file, line: line)
        }
    }

    private func assertFits(_ f: LV2Frame, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let r = LV2Check.run(f)
        XCTAssertFalse(r.overflow, "\(name)/\(f.mode): \(r.problems)", file: file, line: line)
        XCTAssertLessThanOrEqual(r.chars, f.mode == .still ? 280 : 160, name, file: file, line: line)
        XCTAssertLessThanOrEqual(r.headings, 1, name, file: file, line: line)
        XCTAssertLessThanOrEqual(r.bodies, 2, name, file: file, line: line)
        XCTAssertLessThanOrEqual(r.plates, 1, name, file: file, line: line)
    }

    private func lines(_ f: LV2Frame, _ tag: String) -> [LV2Line] {
        f.main.first { $0.tag == tag }?.blocks.compactMap(\.line) ?? []
    }

    // MARK: Fit

    func testEveryLeaveSampleFitsBothModes() {
        let samples = LensV2Samples.all().filter { $0.name.contains("leave") }
        XCTAssertEqual(samples.map(\.name), ["19-leave-heads-up-walk", "20-leave-heads-up-tube", "21-leave-change", "22-leave-late",
                                             "23-leave-asked", "24-leave-unknown"])
        XCTAssertFalse(samples.contains { $0.name.contains("calendar") })
        for s in samples {
            guard case .leave(let l)? = s.frame.content else { XCTFail(s.name); continue }
            for mode in LV2Mode.allCases {
                guard let f = s.composed(mode: mode), let v2 = f.v2 else { return XCTFail("\(s.name) has no v2 form") }
                XCTAssertEqual(v2.screen, "leave", s.name)
                assertFits(v2, s.name)
                // With what rides on a card in the app, under each rail it can have, at both lens positions: an overflow
                // would send the v1 form instead (LensController.composeV2).
                var c = s.context
                c.mode = mode
                for extra in Extra.allCases {
                    for rail in rails(extra) {
                        for lift in [0.0, 48] {
                            let name = "\(s.name)/\(mode)/\(extra)/\(rail.word)/\(lift)"
                            let v2 = compose(l, c, rail: rail, lift: lift, extra: extra)
                            XCTAssertEqual(v2.screen, "leave", name)
                            assertFits(v2, name)
                            assertKeepsTheCard(v2, l, extra: extra, name)
                        }
                    }
                }
            }
        }
        // The heaviest card fits too: both modes, every rail, both lens positions, with whatever rides on it.
        for mode in LV2Mode.allCases {
            for extra in Extra.allCases {
                for rail in rails(extra) {
                    for lift in [0.0, 48] {
                        let name = "heavy/\(mode)/\(extra)/\(rail.word)/\(lift)"
                        let f = compose(heavy(), ctx(mode), rail: rail, lift: lift, extra: extra)
                        assertFits(f, name)
                        assertKeepsTheCard(f, heavy(), extra: extra, name)
                    }
                }
            }
        }
    }

    func testHeroSubTripAndAlertNeverDropped() {
        for mode in LV2Mode.allCases {
            for rail in [doneRail, micOffRail] {
                for lift in [0.0, 48] {
                    let name = "\(mode)/\(rail.word)/\(lift)"
                    let f = compose(heavy(), ctx(mode), rail: rail, lift: lift)
                    let hero = lines(f, "hero")
                    XCTAssertEqual(hero.count, 2, name)
                    XCTAssertTrue(hero.contains { $0.main.text == "Leave in 12 min" && $0.neverCut }, name)
                    XCTAssertTrue(hero.contains { heavy().sub.contains($0.main.text) && $0.main.style == .body }, name)
                    // The trip row stays in Still; walking, the alert status outranks it (a row is kept for a note).
                    XCTAssertEqual(lines(f, "trip").contains { $0.main.text.hasPrefix("Advanced") }, mode == .still, name)
                    let status = lines(f, "status")
                    XCTAssertEqual(status.first?.glyph, .exclamationTriangle, name)
                    XCTAssertEqual(status.first?.main.text, "Hammersmith & City: part suspended +1", name)
                }
            }
        }
        // A status that is not an alert is a detail: no glyph, dropped before the trip.
        var info = heavy()
        info.status = "Bus 26: special service"
        info.statusAlert = false
        let f = compose(info, ctx(.still))
        XCTAssertEqual(lines(f, "status").first?.main.text, "Bus 26: special service")
        XCTAssertNil(lines(f, "status").first?.glyph)
        // With little room (walking, stacked rail, Middle position) the source and the details go first; the hero and an
        // alert stay, and so does the trip when the status is not an alert.
        let tight = compose(heavy(), ctx(.moving), rail: micOffRail, lift: 48)
        XCTAssertNil(tight.main.first { $0.tag == "source" }, "the source is dropped first")
        XCTAssertNil(tight.main.first { $0.tag == "platform" })
        XCTAssertNotNil(tight.main.first { $0.tag == "status" })
        XCTAssertEqual(lines(tight, "hero").map(\.main.text).last, "Leave in 12 min")
        let tightInfo = compose(info, ctx(.moving), rail: micOffRail, lift: 48)
        XCTAssertNil(tightInfo.main.first { $0.tag == "source" })
        XCTAssertNotNil(tightInfo.main.first { $0.tag == "trip" })
    }

    /// Walking, the frame holds the hero, the sub and two more rows (the 6-row cap), and one of them is kept for the REC row
    /// or a note, whichever comes in the card's 60 s: so one is left, a detail-ranked status goes there, and an alert status
    /// stays while the trip row makes the room, with a note on the card now or without one.
    func testAlertStatusOutlastsTheTripWhileWalking() {
        for extra in Extra.allCases {
            for rail in rails(extra) {
                for lift in [0.0, 48] {
                    let name = "\(extra)/\(rail.word)/\(lift)"
                    let alert = compose(heavy(), ctx(.moving), rail: rail, lift: lift, extra: extra)
                    assertFits(alert, name)
                    XCTAssertEqual(lines(alert, "status").first?.main.text, "Hammersmith & City: part suspended +1", name)
                    XCTAssertEqual(lines(alert, "status").first?.glyph, .exclamationTriangle, name)
                    XCTAssertNil(alert.main.first { $0.tag == "trip" }, "\(name): the trip row goes before an alert")
                    XCTAssertEqual(lines(alert, "hero").map(\.main.text).last, "Leave in 12 min", name)
                    // The same card whose status is not an alert: the status is the detail that goes, the trip stays.
                    var info = heavy()
                    info.statusAlert = false
                    let plain = compose(info, ctx(.moving), rail: rail, lift: lift, extra: extra)
                    assertFits(plain, "info/" + name)
                    XCTAssertNil(plain.main.first { $0.tag == "status" }, "\(name): a status that is not an alert is a detail")
                    XCTAssertEqual(lines(plain, "trip").first?.lead?.text, "15:40? UK", name)
                }
            }
        }
        // Still has room for both under any of them.
        for extra in Extra.allCases {
            let f = compose(heavy(), ctx(.still), rail: micOffRail, lift: 48, extra: extra)
            XCTAssertNotNil(f.main.first { $0.tag == "trip" }, "\(extra)")
            XCTAssertNotNil(f.main.first { $0.tag == "status" }, "\(extra)")
        }
    }

    func testMovingHeroNearestTheRail() {
        let moving = compose(walk(), ctx(.moving))
        XCTAssertEqual(moving.main.last?.tag, "hero", "walking: the hero nearest the rail")
        XCTAssertEqual(lines(moving, "hero").map(\.main.text), ["by 15:08 · 17 min walk", "Leave in 6 min"], "the sub above the hero")
        let trip = lines(moving, "trip")
        XCTAssertEqual(trip.count, 1, "walking: one meta row")
        XCTAssertEqual(trip.first?.lead?.text, "15:30")
        XCTAssertEqual(trip.first?.main.text, "ML lecture · Bush House")
        XCTAssertEqual(trip.first?.main.style, .meta)

        let still = compose(walk(), ctx(.still))
        XCTAssertEqual(still.main.first?.tag, "hero")
        XCTAssertEqual(lines(still, "hero").map(\.main.text), ["Leave in 6 min", "by 15:08 · 17 min walk"])
        XCTAssertEqual(lines(still, "hero").first?.main.style, .heading)
        let stillTrip = lines(still, "trip")
        XCTAssertEqual(stillTrip.first?.glyph, .calendar)
        XCTAssertEqual(stillTrip.first?.lead?.text, "15:30")
        XCTAssertEqual(stillTrip.first?.main.text, "ML lecture")
        XCTAssertEqual(stillTrip.first?.main.style, .body)
        // The place fits beside the title, or gets its own indented row. (Rows the tallest-rail trial keeps are marked
        // never-drop on the frame, so a droppable note can never push them out.)
        let place = stillTrip.first?.trailing?.text ?? stillTrip.dropFirst().first?.main.text
        XCTAssertEqual(place, "Bush House")
        if stillTrip.count == 2 { XCTAssertTrue(stillTrip[1].indent) }
        XCTAssertTrue(still.main.allSatisfy { $0.blocks.allSatisfy { $0.line?.drop == .never } }, "kept rows never drop")
        XCTAssertEqual(lines(still, "source").first?.main.text, "Apple Maps · 15:01")
        XCTAssertEqual(lines(still, "source").first?.align, .center)
    }

    /// Nothing ticks: the same card composes to the same frame 30 s later, and a strip that comes or goes never changes
    /// the rows.
    func testStripSkipsEventAndRecomposeIsStable() {
        let f = compose(walk(), ctx(.still))
        XCTAssertFalse(f.strip.contains { $0.glyph == .calendar }, "the card is the event")
        XCTAssertTrue(f.strip.contains { $0.text.hasPrefix("14°") })
        var later = ctx(.still)
        later.now += 30
        XCTAssertEqual(compose(walk(), later), f)
        XCTAssertEqual(compose(heavy(), later), compose(heavy(), ctx(.still)))
        XCTAssertEqual(compose(walk(), ctx(.still, weather: false)).main, f.main)
        XCTAssertEqual(compose(heavy(), ctx(.still, weather: false)).main, compose(heavy(), ctx(.still)).main)
    }

    func testSameRowsUnderListeningAndStackedMicOffRail() {
        for card in [walk(), heavy()] {
            for mode in LV2Mode.allCases {
                for lift in [0.0, 48] {
                    let listening = compose(card, ctx(mode), rail: doneRail, lift: lift)
                    let micOff = compose(card, ctx(mode), rail: micOffRail, lift: lift)
                    XCTAssertEqual(listening.main, micOff.main, "\(card.hero)/\(mode)/lift \(lift)")
                    XCTAssertTrue(micOff.rail.stacked)
                }
            }
        }
        // The heaviest Middle-position card still keeps its source row with either rail when it fits the stacked one.
        let middle = compose(heavy(), ctx(.still), rail: micOffRail, lift: 48)
        assertFits(middle, "heavy middle")
    }

    /// The review of main's d622bff (the calendar card's route-note fix): the voice state changes the note on a card as well
    /// as its rail (LensStateModel.cardFrame), so the rows are chosen the same way whichever note the frame carries. Every
    /// leave sample and the heaviest card, under every (rail, note) pair the card can get, with a task running on the board
    /// and with an empty board, in both modes at both lens positions: the same main rows apart from the note row itself,
    /// and never an overflow (which would send the v1 form instead).
    func testSameRowsWhicheverNoteTheVoiceStatePutsOnTheCard() {
        var cards: [(name: String, card: LensLeave)] = [("heavy", heavy())]
        for s in LensV2Samples.all() where s.name.contains("leave") {
            guard case .leave(let l)? = s.frame.content else { XCTFail(s.name); continue }
            cards.append((s.name, l))
        }
        XCTAssertEqual(cards.count, 7)
        for (name, card) in cards {
            for board in [[LensV2Samples.task(1, "Pret prices")], []] {
                for mode in LV2Mode.allCases {
                    for lift in [0.0, 48] {
                        var c = ctx(mode)
                        c.tasks = board
                        var first: (state: String, rows: [LV2Group])?
                        for state in cardStates(board: board) {
                            var f = frame(card, rail: state.rail, lift: lift)
                            f.note = state.note
                            let label = "\(name)/\(board.isEmpty ? "no task" : "a task")/\(mode)/lift \(Int(lift))/\(state.name)"
                            guard let v2 = LensV2Composer.compose(f, c) else {
                                XCTFail("\(label): no v2 frame")
                                continue
                            }
                            XCTAssertEqual(v2.screen, "leave", label)
                            assertFits(v2, label)
                            let rows = v2.main.filter { $0.tag != "note" && $0.tag != "caption" }
                            if let first {
                                XCTAssertEqual(rows.map(\.tag), first.rows.map(\.tag), "\(label) vs \(first.state)")
                                XCTAssertEqual(rows, first.rows, "\(label) vs \(first.state)")
                            } else {
                                first = (state.name, rows)
                            }
                        }
                    }
                }
            }
        }
    }

    /// The samples show the builder's real copy (sample words, the samples' 15:02 London clock).
    func testSamplesShowTheBuildersCopy() {
        let zone = TimeZone(identifier: "Europe/London")!
        let now = Date(timeIntervalSince1970: wall0)
        func t(_ h: Int, _ m: Int) -> Date {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = zone
            return cal.date(bySettingHour: h, minute: m, second: 0, of: now)!
        }
        func plan(_ title: String, start: Date, place: String, route: LeaveRoute, leaveAt: Date, eta: Date,
                  statuses: [LineStatus] = [], platform: PlatformInfo? = nil, stage: LeaveStage, late: Int = 0) -> LeavePlan {
            LeavePlan(trip: LeaveTrip(key: "sample", title: title, start: start, end: nil, placeText: place, placeTitle: nil, geo: nil,
                                      source: .calendar),
                      place: LeavePlace(coordinate: LeaveCoordinate(51.5, -0.12), name: place, source: .search), route: route,
                      leaveAt: leaveAt, arriveBy: start.addingTimeInterval(-300), etaArrive: eta, statuses: statuses, platform: platform,
                      checkedAt: route.checkedAt, lateMinutes: late, stage: stage)
        }
        let walk17 = LeaveRoute(kind: .walk, travelSeconds: 17 * 60, provider: .mapkitWalk, checkedAt: t(15, 1))
        let walk14 = LeaveRoute(kind: .walk, travelSeconds: 14 * 60, provider: .mapkitWalk, checkedAt: t(15, 1))
        let tube = LeaveRoute(kind: .transit, travelSeconds: 26 * 60, departAt: t(15, 7), arriveAt: t(15, 33),
                              legs: [TransitLeg(mode: .tube, lineId: "piccadilly", lineName: "Piccadilly", durationSeconds: 1200)],
                              provider: .tfl, checkedAt: t(15, 1))
        let minor = LineStatus(lineId: "piccadilly", lineName: "Piccadilly", mode: .tube, severity: 9, description: "Minor Delays",
                               checkedAt: t(15, 1))
        let severe = LineStatus(lineId: "piccadilly", lineName: "Piccadilly", mode: .tube, severity: 6, description: "Severe Delays",
                                checkedAt: t(15, 1))
        let platform = PlatformInfo(kind: .tube, platform: "Platform 6", stopName: "King's Cross St. Pancras Underground Station",
                                    at: t(15, 10), checkedAt: t(15, 1))
        var lateRoute = walk17
        lateRoute.checkedAt = t(15, 2)
        let expected: [String: LensLeave] = [
            "19-leave-heads-up-walk": LeaveCardBuilder.card(.headsUp, plan: plan("ML lecture", start: t(15, 30), place: "Bush House",
                                                                                 route: walk17, leaveAt: t(15, 8), eta: t(15, 25), stage: .headsUp),
                                                            now: now, zone: zone, uses24h: true),
            "20-leave-heads-up-tube": LeaveCardBuilder.card(.headsUp, plan: plan("Seminar", start: t(15, 40), place: "Covent Garden",
                                                                                 route: tube, leaveAt: t(15, 7), eta: t(15, 33),
                                                                                 statuses: [minor], platform: platform, stage: .headsUp),
                                                            now: now, zone: zone, uses24h: true),
            "21-leave-change": LeaveCardBuilder.card(.change, plan: plan("Seminar", start: t(15, 30), place: "Covent Garden", route: tube,
                                                                         leaveAt: t(15, 2), eta: t(15, 28), statuses: [severe],
                                                                         stage: .now),
                                                     now: now, zone: zone, uses24h: true, movedFrom: t(15, 6)),
            "22-leave-late": LeaveCardBuilder.card(.late, plan: plan("ML lecture", start: t(15, 30), place: "Bush House", route: lateRoute,
                                                                     leaveAt: t(14, 58), eta: t(15, 38), stage: .late, late: 8),
                                                   now: now, zone: zone, uses24h: true),
            "23-leave-asked": LeaveCardBuilder.card(.asked, plan: plan("Lab session", start: t(16, 0), place: "Strand Campus",
                                                                       route: walk14, leaveAt: t(15, 41), eta: t(15, 55), stage: .later),
                                                    now: now, zone: zone, uses24h: true),
            "24-leave-unknown": LeaveCardBuilder.unknownCard(reason: .locationOff,
                                                             trip: LeaveTrip(key: "sample", title: "Lab session", start: t(16, 0), end: nil,
                                                                             placeText: "Strand Campus", placeTitle: nil, geo: nil,
                                                                             source: .calendar),
                                                             zone: zone, uses24h: true),
        ]
        for s in LensV2Samples.all() where s.name.contains("leave") {
            guard case .leave(let shown)? = s.frame.content else { XCTFail(s.name); continue }
            XCTAssertEqual(shown, expected[s.name], s.name)
        }
    }
}
