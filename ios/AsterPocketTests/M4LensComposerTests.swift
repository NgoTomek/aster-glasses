// Patch M4 package P1, the lens composer (docs/visuals-m4/SPEC.md §3, §5; BUILD_PLAN P1 tests).
// SPEC test 13 (working label), test 2 (kept / recent / last never hold speech), test 4 (caps from the width table),
// test 7 (staleness), and the new layouts (points, place, score, full-screen / zoom views) and rails.
// Pure: no DAT, no glasses. Nothing here is hardware-verified.

import XCTest

final class M4LensComposerTests: XCTestCase {
    private var savedTable = LensWidthTable.conservative
    private let wall0: Double = 1_790_949_720

    override func setUp() {
        super.setUp()
        savedTable = LensWidthTable.current
        LensWidthTable.current = .conservative
    }

    override func tearDown() {
        LensWidthTable.current = savedTable
        super.tearDown()
    }

    private func ctx(_ mode: LV2Mode = .still) -> LensV2Context {
        var c = LensV2Context()
        c.mode = mode
        c.now = 1000
        c.wallOffset = wall0 - 1000
        c.timeZone = TimeZone(identifier: "UTC")!
        c.uses24HourClock = true
        return c
    }

    /// The v1 ruler readings (heading 20, body 26, meta 34 characters per line) saved as a calibration: margin 1.10.
    private var calibrated: LensWidthTable {
        .calibrated(LensCalibration(headingCpl: 20, bodyCpl: 26, metaCpl: 34, railsWhole: [:], buttonMaxChars: 7,
                                    measuredAt: "2026-10-02"))
    }

    private func texts(_ f: LV2Frame?) -> [String] {
        guard let f else { return [] }
        return f.strip.map(\.text) + f.main.flatMap { $0.blocks.flatMap(LensTextLog.strings(of:)) }
    }

    private func task(_ id: String, _ title: String, state: TaskState = .running, started: Double = 900) -> TaskItem {
        TaskItem(id: id, number: 1, kind: .quick, title: title, query: title, state: state, startedAt: started,
                 finishedAt: state == .running ? nil : started + 4)
    }

    // MARK: SPEC test 13: the working state names the task, never the query

    private let query = "cheapest Pret flat white near Kings Cross"

    func testBannerUsesTheLabelOrTheVerbNeverTheQuery() {
        let labelled = LensWorkSlot(taskId: "q1", lane: .search, topic: query, since: 0, taskLabel: "Pret prices")
        XCTAssertEqual(labelled.bannerText, "Searching · Pret prices")
        let bare = LensWorkSlot(taskId: "q1", lane: .search, topic: query, since: 0)
        XCTAssertEqual(bare.bannerText, "Searching")
        XCTAssertEqual(LensWorkSlot(taskId: "r1", lane: .research, topic: query, since: 0).bannerText, "Reading sources")
        // Every phase draws its own words plus the label: the phase's topic (the query) never reaches the lens.
        let phases: [ProgressPhase] = [.searching(topic: query, inHand: 0), .searching(topic: query, inHand: 1),
                                       .stillChecking(topic: query), .working(topic: query), .readingSources(topic: query),
                                       .comparing(count: 2), .checkingMaths]
        for p in phases {
            var w = labelled
            w.phase = p
            XCTAssertFalse(w.bannerText.contains("Kings"), "\(p): \(w.bannerText)")
            let row = LV2Line(glyph: .triangleRight, main: .b(w.bannerText), plate: true, maxLines: 2)
            XCTAssertLessThanOrEqual(LV2Measure.lines(row, in: LV2.inner), 2, "the v2 banner holds it: \(w.bannerText)")
            w.taskLabel = nil
            XCTAssertFalse(w.bannerText.contains("Pret"), "\(p): \(w.bannerText)")
        }
        var still = labelled
        still.phase = .stillChecking(topic: query)
        XCTAssertEqual(still.bannerText, "Still checking · Pret prices")
        var counted = bare
        counted.phase = .searching(topic: query, inHand: 2)
        XCTAssertEqual(counted.bannerText, "Searching · 2 in")
        XCTAssertEqual(LensFrames.workingText(label: nil), "Searching")
        XCTAssertEqual(LensFrames.workingText(label: "Flights LHR→LIS"), "Searching · Flights LHR→LIS")
    }

    func testTaskLabelIsCappedAtTwentyAtAWord() {
        XCTAssertEqual(ProgressCopy.taskLabel("  Pret   prices "), "Pret prices")
        XCTAssertEqual(ProgressCopy.taskLabel("Flights London to Lisbon in November"), "Flights London to")
        XCTAssertNil(ProgressCopy.taskLabel("   "))
        XCTAssertNil(ProgressCopy.taskLabel(nil))
    }

    func testBannerFrameAndProgressScreenHaveNoAskRowAndNoQuery() throws {
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = .listening
        s.workSlotEnabled = true
        s.now = 5
        s.work = LensWorkSlot(taskId: "q1", lane: .search, topic: query, since: 0, bannerShown: true,
                              phase: .searching(topic: query, inHand: 0), taskLabel: "Pret prices")
        let f = try XCTUnwrap(LensFrameDeriver.bannerFrame(s, lift: 0))
        guard case .working(let text)? = f.content else { return XCTFail("\(f)") }
        XCTAssertTrue(text.hasPrefix("Searching · Pret"), "the v1 plate fits its own row: \(text)")

        var c = ctx()
        c.work = s.work
        c.phaseLog = [LV2PhaseEntry(text: "Working · Pret prices", at: 950), LV2PhaseEntry(text: "Searching · Pret prices", at: 990)]
        c.tasks = [task("q1", "Pret prices")]
        let v2 = try XCTUnwrap(LensV2Composer.compose(f, c))
        XCTAssertEqual(v2.screen, "progress")
        XCTAssertEqual(v2.main.first { $0.tag == "current" }?.blocks.first?.line?.main.text, "Searching · Pret prices")
        XCTAssertFalse(v2.main.contains { $0.tag == "ask" }, "SPEC §3.7 W3: no ask row")
        XCTAssertFalse(texts(v2).contains { $0.contains("Kings") || $0.contains("cheapest") }, "\(texts(v2))")
        let steps = try XCTUnwrap(v2.main.first { $0.tag == "steps" })
        XCTAssertEqual(steps.blocks.first?.line?.main.text, "\u{25CF} \u{25CF} \u{25CB}")
        XCTAssertEqual(steps.blocks.first?.line?.trailing?.text, "since 13:45")
    }

    func testPartialSiblingRowsLandUnderTheBanner() throws {
        var w = LensWorkSlot(taskId: "q1", lane: .search, topic: query, since: 0, bannerShown: true, taskLabel: "Coffee prices")
        w.partialRows = [VisualRow(label: "Costa flat white", value: "£3.10")]
        var c = ctx()
        c.work = w
        let f = LensFrames.working(id: LensFrames.workingCardId, text: w.bannerText)
        let v2 = try XCTUnwrap(LensV2Composer.compose(f, c))
        let partial = try XCTUnwrap(v2.main.first { $0.tag == "partial" })
        XCTAssertEqual(partial.blocks.first?.line?.main.text, "£3.10")
        XCTAssertEqual(partial.blocks.first?.line?.lead?.text, "Costa flat white")
    }

    func testDoneTaskNeverRepeatsOnAnswerOrListeningScreens() {
        var c = ctx()
        c.tasks = [task("q1", "check for a music festival", state: .done)]
        let answer = LensFrames.answer(id: "c_1", hero: "£4.05", lines: ["Pret flat white"])
        XCTAssertFalse(LensV2Composer.compose(answer, c)?.main.contains { $0.tag == "tasks" } ?? true)
        let listening = LensFrames.state(LensFrames.listeningRail, cls: .micTruth)
        XCTAssertFalse(LensV2Composer.compose(listening, c)?.main.contains { $0.tag == "tasks" } ?? true)
        let problem = LensFrames.searchFailed()
        // An error lists what was kept by title (owner R makes titles the tool's label, never the query).
        XCTAssertEqual(LensV2Composer.compose(problem, c)?.screen, "error")
        // A running task still shows while it runs.
        c.tasks = [task("q2", "Pret prices")]
        XCTAssertTrue(LensV2Composer.compose(answer, c)?.main.contains { $0.tag == "tasks" } ?? false)
    }

    // MARK: SPEC test 2: kept / recent / last never carry speech

    func testDefaultsKeepCaptionsAndSpokenCardsOff() {
        let s = ExperienceSettings()
        XCTAssertFalse(s.lensCaptions)
        XCTAssertFalse(s.flagSpokenCards)
        XCTAssertTrue(s.lensTextLog)
    }

    func testOnlyToolProviderAndPictureOriginsAreRemembered() {
        let fact = LensContent.fact(value: "£4.05", label: "Pret flat white", provenance: .sources("pret.co.uk", more: 0), image: nil)
        for origin in LensOrigin.allCases {
            let remembered = [.tool, .provider, .picture].contains(origin)
            XCTAssertEqual(LensMemoryGate.recentText(fact, origin: origin) != nil, remembered, origin.rawValue)
            XCTAssertEqual(LensMemoryGate.keptText(fact, origin: origin) != nil, remembered, origin.rawValue)
            var book = LV2RecentBook()
            XCTAssertEqual(book.note(fact, origin: origin, at: Date()), remembered)
            XCTAssertEqual(book.entries.isEmpty, !remembered)
        }
        XCTAssertEqual(LensMemoryGate.keptText(fact, origin: .tool), "£4.05", "SPEC §3.7 S4: Kept · £4.05")
        let points = LensContent.points(title: "Pacing a 10K", rows: [VisualRow(label: "First 5K", value: "steady")])
        XCTAssertNil(LensMemoryGate.recentText(points, origin: .tool), "points are never listed, whatever the caller says")
    }

    func testSpokenRepliesNeverReachRecentOrTheRestingScreen() {
        // runN2: 16 spoken cards fed Last answer, Recent and Kept. With M4 a speech-origin card is never remembered.
        let spoken = ["Sure, let me check for more buses tonight.", "I’ll look for current trains from Leeds.",
                      "Checking that price for you.", "Pacing a 10K means a steady first half and a hard finish"]
        var book = LV2RecentBook()
        for line in spoken {
            book.note(.answer(hero: line, lines: [], provenance: nil), origin: .speech, at: Date(timeIntervalSince1970: wall0 - 5))
        }
        XCTAssertTrue(book.entries.isEmpty)
        var c = ctx()
        c.recent = book.entries
        let resting = LensV2Composer.compose(LensFrames.state(LensFrames.listeningRail, cls: .micTruth), c)
        for line in spoken { XCTAssertFalse(texts(resting).contains(line)) }
        XCTAssertTrue(texts(resting).contains(LensV2Composer.restingInvitation))
    }

    func testKeptRowShowsTheHeroValue() {
        let answer = LensFrames.answer(id: "c_2", hero: "14.1M people", lines: ["37M metro area"])
        let fact = LensContent.fact(value: "£4.05", label: "Pret flat white", provenance: nil, image: nil)
        let kept = LensMemoryGate.keptText(fact, origin: .tool)
        let v2 = LensV2Composer.compose(answer, ctx(), kept: (kept ?? "", Date(timeIntervalSince1970: wall0)))
        let row = v2?.main.first { $0.tag == "kept" }?.blocks.first?.line
        XCTAssertEqual(row?.lead?.text, "Kept")
        XCTAssertEqual(row?.main.text, "£4.05")
    }

    func testLastAnswerShowsOnlyWhileFresh() {
        let listening = LensFrames.state(LensFrames.listeningRail, cls: .micTruth)
        var c = ctx()
        c.recent = [LV2Recent(text: "£4.05 Pret flat white", at: Date(timeIntervalSince1970: wall0 - 30))]
        XCTAssertTrue(texts(LensV2Composer.compose(listening, c)).contains("£4.05 Pret flat white"))
        c.recent = [LV2Recent(text: "£4.05 Pret flat white", at: Date(timeIntervalSince1970: wall0 - 61))]
        let stale = LensV2Composer.compose(listening, c)
        XCTAssertEqual(stale?.main.first?.tag, "last")
        XCTAssertTrue(texts(stale).contains(LensV2Composer.restingInvitation), "an old fact is not the resting hero")
        XCTAssertFalse(texts(stale).contains("Last answer · 14:01"))
        // The dashboard wins whenever it has something (weather here).
        c.weather = LV2Weather(temperature: "13°", condition: "cloudy", outlook: nil)
        XCTAssertEqual(LensV2Composer.compose(listening, c)?.main.first { $0.placement == .hero }?.tag, "weather")
    }

    // MARK: SPEC test 4: caps from the width table

    func testLongestAllowedRowsFitTheCalibratedTable() {
        let t = calibrated
        let label = String(repeating: "a", count: VisualLimits.rowLabel)
        let value = "£" + String(repeating: "8", count: VisualLimits.rowValue - 1)
        let row = LensV2Composer.fitRow(VisualRow(label: label, value: value), table: t)
        XCTAssertEqual(row, VisualRow(label: label, value: value), "a 16 + 10 row fits whole")
        let fragment = String(repeating: "b", count: VisualLimits.rowFragment)
        XCTAssertEqual(LensV2Composer.fitRow(VisualRow(label: fragment), table: t).label, fragment)
        // List item (<= 28, one meta line beside its number).
        let item = LV2Line(mark: "5", main: .m(String(repeating: "c", count: VisualLimits.listItem)))
        XCTAssertEqual(LV2Measure.lines(item, in: LV2.inner, table: t), 1)
        // Step (<= 52) on two lines, never cut.
        let step = String(repeating: "d", count: 8) + String(repeating: " dddddd", count: 6) + " d"
        XCTAssertEqual(step.count, VisualLimits.step)
        guard let stepLine = LensV2Composer.stepRow(step, n: 2, table: t).line else { return XCTFail() }
        XCTAssertLessThanOrEqual(LV2Measure.lines(stepLine, in: LV2.inner, table: t), 2)
        XCTAssertEqual(stepLine.main.text, step)
        // Score hero (<= 21) on one line, never cut.
        let score = "Brighton 3–0 Arsenals"
        XCTAssertEqual(score.count, VisualLimits.scoreHero)
        guard let scoreLine = LensV2Composer.scoreRow(score, table: t).line else { return XCTFail() }
        XCTAssertEqual(LV2Measure.lines(scoreLine, in: LV2.inner, table: t), 1)
        XCTAssertTrue(scoreLine.neverCut)
        XCTAssertEqual(scoreLine.main.text, score)
        // Definition (<= 54) on two lines.
        LensWidthTable.current = t
        let definition = String(repeating: "e", count: 9) + String(repeating: " eeeeeeeee", count: 4) + " eeee"
        XCTAssertEqual(definition.count, VisualLimits.definition)
        guard let defLine = LensV2Composer.heroRow(definition).line else { return XCTFail() }
        XCTAssertLessThanOrEqual(LV2Measure.lines(defLine, in: LV2.inner, table: t), 2)
        XCTAssertEqual(defLine.main.text, definition)
    }

    func testUnderTheConservativeTableTheLabelShortensAndTheValueIsIntact() {
        let t = LensWidthTable.conservative
        let value = "£1,240–£2,980"
        let row = LensV2Composer.fitRow(VisualRow(label: "Return flights in economy class via Dubai", value: value), table: t)
        XCTAssertEqual(row.value, value, "the value is never cut")
        XCTAssertTrue(row.label.hasSuffix(LensText.ellipsis), row.label)
        XCTAssertTrue("Return flights in economy class via Dubai".hasPrefix(String(row.label.dropLast())))
        XCTAssertLessThanOrEqual(LensV2Composer.rowWidth(label: row.label, value: row.value, table: t), LV2.inner)
        // A value that alone takes the row keeps it whole and loses the label.
        let wide = String(repeating: "9", count: 36)
        XCTAssertEqual(LensV2Composer.fitRow(VisualRow(label: "Total", value: wide), table: t), VisualRow(label: "", value: wide))
    }

    func testHeroValuesFitOnOneLine() {
        // SPEC §2.2: the hero values the M4 types show.
        for (hero, table) in [("£4.05–£4.20", LensWidthTable.conservative), ("14.1M", .conservative), ("90,000", .conservative),
                              ("13°", .conservative), ("Brighton 3–0 Arsenal", calibrated), ("Brighton 3–0 Arsenal", .conservative)] {
            guard let line = LensV2Composer.scoreRow(hero, table: table).line else { return XCTFail() }
            XCTAssertEqual(LV2Measure.lines(line, in: LV2.inner, table: table), 1, hero)
        }
    }

    // MARK: SPEC test 7: staleness

    func testStalenessDecisions() {
        XCTAssertEqual(LensStaleness.decide(cardAge: 30, topicChanged: false, turnHadVisual: false), .keep)
        XCTAssertEqual(LensStaleness.decide(cardAge: 61, topicChanged: false, turnHadVisual: false), .dashboard)
        XCTAssertEqual(LensStaleness.decide(cardAge: 10, topicChanged: true, turnHadVisual: false), .dashboard)
        XCTAssertEqual(LensStaleness.decide(cardAge: 90, topicChanged: true, turnHadVisual: true), .keep,
                       "a turn with its own visual replaces the card anyway")
        XCTAssertEqual(LensStaleness.onRecreate(cardAge: 30), .card)
        XCTAssertEqual(LensStaleness.onRecreate(cardAge: 90), .dashboard)
        XCTAssertEqual(LensStaleness.onRecreate(cardAge: nil), .dashboard)
        XCTAssertTrue(LensStaleness.topicChanged(from: "Pret flat white", to: "Arsenal score"))
        XCTAssertFalse(LensStaleness.topicChanged(from: "Pret flat white", to: "Pret prices"))
        XCTAssertFalse(LensStaleness.topicChanged(from: nil, to: "Arsenal score"), "an unknown subject is never a change")
    }

    func testStalenessClockSendsTheDashboardOnce() {
        let fact = LensContent.fact(value: "£4.05", label: "Pret flat white", provenance: nil, image: nil)
        var clock = LensStalenessClock()
        clock.install(cardId: "a_1", at: 100, content: fact, pinned: false, subject: "Pret flat white")
        XCTAssertEqual(clock.expiresAt, 160)
        XCTAssertFalse(clock.expire(cardId: "a_1", now: 159))
        XCTAssertTrue(clock.expire(cardId: "a_1", now: 161), "61 s: one dashboard send")
        XCTAssertFalse(clock.expire(cardId: "a_1", now: 200), "never a second one for the same card")
        // A new turn on another subject within 60 s: the dashboard, once.
        clock.install(cardId: "a_2", at: 300, content: fact, pinned: false, subject: "Pret flat white")
        XCTAssertEqual(clock.turnEnded(cardId: "a_2", now: 320, subject: "Arsenal score", hadVisual: false), .dashboard)
        XCTAssertFalse(clock.expire(cardId: "a_2", now: 361))
        // Same subject, fresh: kept.
        clock.install(cardId: "a_3", at: 400, content: fact, pinned: false, subject: "Pret flat white")
        XCTAssertEqual(clock.turnEnded(cardId: "a_3", now: 420, subject: nil, hadVisual: false), .keep)
        // Lens session re-created at 30 s -> the card; at 90 s -> the dashboard.
        XCTAssertEqual(clock.onRecreate(cardId: "a_3", now: 430), .card)
        XCTAssertEqual(clock.onRecreate(cardId: "a_3", now: 490), .dashboard)
        XCTAssertEqual(clock.onRecreate(cardId: "other", now: 430), .dashboard)
    }

    func testPinnedCardsAndZoomViewsAreExemptButPictureSetsExpire() {
        let step = LensContent.step(n: 1, of: 3, item: StepItem(doText: "Hold reset", expect: nil))
        XCTAssertNil(LensStaleness.expiry(sentAt: 0, content: step, pinned: true))
        let image = LensImageRef(key: "k", sourceURL: "https://upload.wikimedia.org/x.jpg", width: 480, height: 320)
        let view = LensContent.pictureView(PictureViewState(level: .zoom2, index: 1, of: 3), image: image)
        XCTAssertNil(LensStaleness.expiry(sentAt: 0, content: view, pinned: false))
        let picture = LensContent.picture(caption: "The Shard", source: "Wikipedia", image: image, index: 1, of: 3)
        XCTAssertEqual(LensStaleness.expiry(sentAt: 0, content: picture, pinned: true), 60)
    }

    // MARK: New layouts (SPEC §3.2, §3.4, §4.3)

    func testPointsLayout() throws {
        let rows = [VisualRow(label: "First 5K", value: "steady"), VisualRow(label: "Km 6–8", value: "push"),
                    VisualRow(label: "Last 2K", value: "all out")]
        let f = LensFrames.card(id: "c_p", .points(title: "Pacing a 10K", rows: rows), rail: LensRail(.listening, primary: .done))
        let v2 = try XCTUnwrap(LensV2Composer.compose(f, ctx()))
        XCTAssertEqual(v2.screen, "points")
        XCTAssertEqual(v2.main.first { $0.placement == .hero }?.blocks.first?.line?.main.text, "Pacing a 10K")
        for r in rows { XCTAssertTrue(texts(v2).contains(r.value)); XCTAssertTrue(texts(v2).contains(r.label)) }
        XCTAssertTrue(texts(v2).contains("Aster"), "the source line says Aster")
        XCTAssertFalse(LV2Check.run(v2).overflow)
        XCTAssertEqual(LensFrames.restingRail(for: f.content!, hasSources: true), LensRail(.listening, primary: .done))
        // Fragments (value empty) are single lines.
        let frag = LensFrames.card(id: "c_q", .points(title: "Before you go", rows: [VisualRow(label: "Bring a rail card"),
                                                                                       VisualRow(label: "Coach C is quiet")]),
                                   rail: LensRail(.listening, primary: .done))
        XCTAssertTrue(texts(LensV2Composer.compose(frag, ctx())).contains("Coach C is quiet"))
    }

    func testPlaceLayout() throws {
        let place = VisualPlace(name: "Tesco Express Camden", rows: [VisualRow(label: "Closes", value: "23:00"),
                                                                     VisualRow(label: "0.4 mi", value: "Camden St")])
        let prov = LensProvenance.sources("tesco.com", more: 0)
        let f = LensFrames.card(id: "a_pl", .place(place, provenance: prov), rail: LensRail(.listening, primary: .done))
        let v2 = try XCTUnwrap(LensV2Composer.compose(f, ctx()))
        XCTAssertEqual(v2.screen, "place")
        XCTAssertTrue(texts(v2).contains("23:00"))
        XCTAssertTrue(texts(v2).contains("tesco.com"))
        XCTAssertEqual(LensFrames.restingRail(for: f.content!, hasSources: false).secondary, .sources)
        XCTAssertEqual(LensMemoryGate.keptText(f.content!, origin: .tool), "Tesco Express Camden")
    }

    func testScoreIsOneHeadingStyleLine() throws {
        let f = LensFrames.card(id: "a_s", .fact(value: "Brighton 3–0 Arsenal", label: "Premier League · 19 Sep",
                                                 provenance: .sources("bbc.co.uk", more: 0), image: nil),
                                rail: LensRail(.listening, primary: .done))
        var c = ctx()
        c.cardVisual = .score
        let v2 = try XCTUnwrap(LensV2Composer.compose(f, c))
        XCTAssertEqual(v2.screen, "score")
        let hero = try XCTUnwrap(v2.main.first { $0.placement == .hero }?.blocks.first?.line)
        XCTAssertEqual(hero.main.text, "Brighton 3–0 Arsenal", "the whole score, never half of it")
        XCTAssertEqual(LV2Measure.lines(hero, in: LV2.inner), 1)
        XCTAssertFalse(LV2Check.run(v2).overflow)
        // Without the score visual the same content is an ordinary fact card.
        XCTAssertEqual(LensV2Composer.compose(f, ctx())?.screen, "answer")
    }

    func testFullScreenAndZoomViewsTakeTheWholeBox() throws {
        let image = LensImageRef(key: "pv:full", sourceURL: "https://upload.wikimedia.org/x.jpg", width: 552, height: 388)
        let view = PictureViewState(level: .full, index: 1, of: 3)
        let content = LensContent.pictureView(view, image: image)
        let f = LensFrames.card(id: "a_v", content, rail: LensFrames.restingRail(for: content, hasSources: false))
        var c = ctx()
        c.imagesAllowed = true
        c.readyPictures = ["pv:full"]
        c.weather = LV2Weather(temperature: "13°", condition: "cloudy", outlook: nil)
        let v2 = try XCTUnwrap(LensV2Composer.compose(f, c))
        XCTAssertEqual(v2.screen, "picture_full")
        XCTAssertEqual(v2.sendClass, .image)
        XCTAssertTrue(v2.strip.isEmpty, "no strip on a full-screen view")
        XCTAssertEqual(v2.main.count, 1)
        guard case .photo(let p)? = v2.main.first?.blocks.first else { return XCTFail("\(v2.main)") }
        XCTAssertTrue(p.full)
        XCTAssertTrue(p.beside.isEmpty, "no caption or source")
        XCTAssertEqual(p.height, LensV2Composer.pictureViewBoxHeight(mode: .still, level: .full))
        XCTAssertGreaterThan(p.height, PictureLensSize.stillMax - 20)
        XCTAssertFalse(LV2Check.run(v2).overflow)
        // Rails: Zoom · Close on full; Smaller · Close on 2x / 3x.
        XCTAssertEqual(f.rail, LensRail(.listening, primary: .zoomIn, secondary: .close))
        let zoom = LensContent.pictureView(PictureViewState(level: .zoom2, index: 1, of: 3), image: image)
        XCTAssertEqual(LensFrames.restingRail(for: zoom, hasSources: false), LensRail(.listening, primary: .zoomOut, secondary: .close))
        // Not held yet: a one-line placeholder, never an old card.
        c.readyPictures = []
        XCTAssertEqual(texts(LensV2Composer.compose(f, c)), ["Picture 1 of 3"])
    }

    func testPictureRailOffersBigger() {
        XCTAssertEqual(LensFrames.pictureRail(index: 1, of: 3), LensRail(.listening, primary: .bigger, secondary: .next))
        XCTAssertEqual(LensFrames.pictureRail(index: 3, of: 3), LensRail(.listening, primary: .bigger, secondary: .done))
        for a in [LensAction.bigger, .zoomIn, .zoomOut, .close, .next, .done] {
            XCTAssertLessThanOrEqual(a.label.count, LensBudget.button)
        }
    }

    func testNewKindsHaveWordCountsAndSummaries() {
        let points = LensContent.points(title: "Pacing a 10K", rows: [VisualRow(label: "First 5K", value: "steady")])
        XCTAssertEqual(LensFrameDeriver.wordCount(points), 6)
        XCTAssertNil(LensV2Composer.recentText(points))
        XCTAssertEqual(LensMemoryGate.defaultOrigin(points), .points)
        XCTAssertEqual(LensMemoryGate.defaultOrigin(.problem(glyph: .iCircle, fact: "x", wayOut: "y")), .problem)
    }
}
