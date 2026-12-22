// Lens v2 (design/lens-v2/LENS_V2_SPEC.md, AGENTS.md "Lens v2 balance"): layout budgets, the fill rule,
// the drop order, mode switching, the zone-diff send policy, the governor hook and every screen the
// composer builds, in both modes. Pure: no DAT, no timers; times are literals.

import XCTest

final class LensV2Tests: XCTestCase {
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

    // MARK: Fixtures

    /// 2 Oct 2026 14:02:00 UTC at monotonic 1000 s.
    private let wall0: Double = 1_790_949_720
    private func ctx(_ mode: LV2Mode = .still) -> LensV2Context {
        var c = LensV2Context()
        c.mode = mode
        c.now = 1000
        c.wallOffset = wall0 - 1000
        c.timeZone = TimeZone(identifier: "UTC")!
        c.uses24HourClock = true
        return c
    }

    private func task(_ n: Int, _ title: String, _ state: TaskState = .running, started: Double = 900,
                      finished: Double? = nil, kind: TaskKind = .quick) -> TaskItem {
        TaskItem(id: "t\(n)", number: n, kind: kind, title: title, query: title, state: state, startedAt: started,
                 finishedAt: finished, resultRef: state == .done ? TaskResultRef(key: "r\(n)") : nil)
    }

    private var listening: LensFrame { LensFrames.state(LensFrames.listeningRail, cls: .micTruth) }
    private var paused: LensFrame { LensFrames.paused() }

    private func compose(_ f: LensFrame, _ c: LensV2Context) -> LV2Frame {
        guard let v2 = LensV2Composer.compose(f, c) else {
            XCTFail("no v2 frame for \(f.id)")
            return LV2Frame(screen: "none", mode: c.mode, strip: [], main: [], rail: LV2Rail(rail: LensFrames.listeningRail, stacked: false),
                            sendClass: .content)
        }
        return v2
    }

    private func assertFits(_ f: LV2Frame, file: StaticString = #filePath, line: UInt = #line) {
        let r = LV2Check.run(f)
        XCTAssertFalse(r.overflow, "\(f.screen)/\(f.mode): \(r.problems)", file: file, line: line)
        let caps = LV2Budget.caps(f.mode)
        XCTAssertLessThanOrEqual(r.chars, caps.chars, file: file, line: line)
        XCTAssertLessThanOrEqual(r.rows, Double(caps.rows) + 0.25, file: file, line: line)
        XCTAssertLessThanOrEqual(r.headings, 1, file: file, line: line)
        XCTAssertLessThanOrEqual(r.bodies, 2, file: file, line: line)
        XCTAssertLessThanOrEqual(r.plates, 1, file: file, line: line)
        XCTAssertLessThanOrEqual(f.strip.count, caps.stripItems, file: file, line: line)
    }

    private func texts(_ f: LV2Frame) -> [String] {
        var out: [String] = []
        func walk(_ b: LV2Block) {
            switch b {
            case .row(let l): out.append(([l.mark, l.lead?.text, l.main.text, l.trailing?.text].compactMap { $0 }).joined(separator: " "))
            case .table(let cols): for c in cols { out += c.cells.map(\.text) }
            case .panes(let panes): for p in panes { p.blocks.forEach(walk) }
            case .photo(let p): p.beside.forEach(walk)
            }
        }
        f.main.forEach { $0.blocks.forEach(walk) }
        return out
    }

    private func heroGroup(_ f: LV2Frame) -> LV2Group? { f.main.first { $0.placement == .hero } }

    // MARK: Budgets (spec §3.3, balance ceilings)

    func testMainBudgetByModeStripAndRail() {
        let one = LV2Rail(rail: LensFrames.listeningRail, stacked: false)
        let two = LV2Rail(rail: LensFrames.workingRail, stacked: true)
        // Still: 600 - 24 - 28 - rail - 2 x 10 - strip(42) - 10: strip? · spacer · MAIN · spacer · rail has a region
        // gap between every pair of children (review fix: the gap next to an empty spacer counts).
        XCTAssertEqual(LV2Budget.mainBudget(mode: .still, rail: one, strip: true), 396)
        XCTAssertEqual(LV2Budget.mainBudget(mode: .still, rail: one, strip: false), 438)
        // The stacked rail is 40 + 10 + 80 (its own inner gap), as v1's stackedRailHeight.
        XCTAssertEqual(LV2Budget.mainBudget(mode: .still, rail: two, strip: true), 346)
        // Moving: top 168, spacer · strip? · MAIN · rail (no centring gap).
        XCTAssertEqual(LV2Budget.mainBudget(mode: .moving, rail: one, strip: true), 262)
        XCTAssertEqual(LV2Budget.mainBudget(mode: .moving, rail: two, strip: false), 254)
    }

    func testCeilingsAreTheBalanceCeilingsNotTargets() {
        XCTAssertEqual(LV2Budget.caps(.still), LV2Caps(chars: 280, rows: 13, columns: 5, stripItems: 3))
        XCTAssertEqual(LV2Budget.caps(.moving), LV2Caps(chars: 160, rows: 6, columns: 4, stripItems: 1))
        XCTAssertLessThan(LV2Budget.comfortChars, LV2Budget.caps(.still).chars)
        XCTAssertLessThan(LV2Budget.comfortFill, 1)
        XCTAssertLessThan(LV2Budget.fillTarget, LV2Budget.comfortFill)
    }

    func testCheckerFlagsOverflowAndCounts() {
        let rail = LV2Rail(rail: LensFrames.listeningRail, stacked: false)
        var rows: [LV2Block] = []
        for i in 0..<16 { rows.append(.r(.m("Row number \(i)"))) }
        let tall = LV2Frame(screen: "t", mode: .still, strip: [], main: [LV2Group("g", .hero, rows)], rail: rail, sendClass: .content)
        XCTAssertTrue(LV2Check.run(tall).overflow)
        let headings = LV2Frame(screen: "h", mode: .still, strip: [],
                                main: [LV2Group("g", .hero, [.r(.h("22:00")), .r(.h("23:00"))])], rail: rail, sendClass: .content)
        let r = LV2Check.run(headings)
        XCTAssertTrue(r.overflow)
        XCTAssertEqual(r.headings, 2)
        // A never-cut value that needs two lines is refused; an ordinary row is ellipsized by the fitter.
        let long = String(repeating: "W", count: 60)
        let value = LV2Frame(screen: "v", mode: .still, strip: [], main: [LV2Group("g", .hero, [.r(.h(long), neverCut: true)])],
                             rail: rail, sendClass: .content)
        XCTAssertTrue(LV2Check.run(value).overflow)
        let fitted = LV2Fit.layout(screen: "e", mode: .still, strip: [], required: [LV2Group("g", .hero, [.r(.m(long + " end words here"))])],
                                   optional: [], rail: rail, sendClass: .content)
        XCTAssertFalse(LV2Check.run(fitted).overflow)
        XCTAssertTrue(texts(fitted).first?.hasSuffix(LensText.ellipsis) ?? false)
    }

    func testCalibratedWidthsWidenRows() {
        let line = LV2Line(main: .m(String(repeating: "a", count: 36)))
        XCTAssertGreaterThan(LV2Measure.lines(line, in: LV2.inner, table: .conservative), 1)
        let cal = LensWidthTable.calibrated(LensCalibration(headingCpl: 24, bodyCpl: 32, metaCpl: 44, buttonMaxChars: 9, measuredAt: "2026-10-02"))
        XCTAssertEqual(LV2Measure.lines(line, in: LV2.inner, table: cal), 1)
    }

    // MARK: Fill rule (spec §5.3, balanced)

    private func optionalGroups(_ n: Int) -> [LV2Group] {
        (0..<n).map { i in LV2Group("ctx\(i)", .below, drop: .context, [.r(.ms("Context \(i)")), .r(.m("Detail line \(i) a"), drop: .old),
                                                                         .r(.m("Detail line \(i) b"), drop: .old)]) }
    }

    func testFillRuleAddsContextUntilTargetButNotPastComfort() {
        let rail = LV2Rail(rail: LensFrames.listeningRail, stacked: false)
        let hero = [LV2Group("hero", .hero, [.r(.h("22:00"), neverCut: true, align: .center)])]
        let bare = LV2Fit.layout(screen: "a", mode: .still, strip: [], required: hero, optional: [], rail: rail, sendClass: .content)
        XCTAssertLessThan(LV2Check.run(bare).fill, LV2Budget.fillTarget)
        let filled = LV2Fit.layout(screen: "a", mode: .still, strip: [], required: hero, optional: optionalGroups(8), rail: rail,
                                   sendClass: .content)
        let r = LV2Check.run(filled)
        XCTAssertGreaterThanOrEqual(r.fill, LV2Budget.fillTarget)
        XCTAssertLessThanOrEqual(r.fill, LV2Budget.comfortFill)
        XCTAssertLessThanOrEqual(r.chars, LV2Budget.comfortChars)
        // Not crammed: of 8 offered groups, only what reaches the target goes on.
        XCTAssertLessThan(filled.main.count, 9)
        XCTAssertEqual(filled.main.first?.tag, "hero")
    }

    func testFillRuleDoesNotAddToAFullFrame() {
        let rail = LV2Rail(rail: LensFrames.listeningRail, stacked: false)
        let rows: [LV2Block] = (0..<8).map { .r(.m("Fact row \($0)")) }
        let full = LV2Fit.layout(screen: "a", mode: .still, strip: [], required: [LV2Group("hero", .hero, rows)],
                                 optional: optionalGroups(3), rail: rail, sendClass: .content)
        XCTAssertEqual(full.main.map(\.tag), ["hero"])
    }

    func testMovingAddsLittleContext() {
        let rail = LV2Rail(rail: LensFrames.listeningRail, stacked: false)
        let hero = [LV2Group("hero", .hero, [.r(.b("Left at Euston Rd"))])]
        let f = LV2Fit.layout(screen: "a", mode: .moving, strip: [], required: hero, optional: optionalGroups(5), rail: rail,
                              sendClass: .content)
        let r = LV2Check.run(f)
        XCTAssertLessThanOrEqual(r.rows, LV2Budget.movingComfortRows + 0.4)
        XCTAssertLessThanOrEqual(r.chars, LV2Budget.movingComfortChars)
        XCTAssertEqual(f.main.last?.tag, "hero", "Moving: the hero is nearest the rail")
    }

    // MARK: Drop order (spec §5.4)

    func testDropOrderStripSourceDetailOldThenContext() {
        let rail = LV2Rail(rail: LensFrames.workingRail, stacked: true)
        let strip = [LV2StripItem(glyph: .sun, text: "14°"), LV2StripItem(glyph: .calendar, text: "14:30 Standup")]
        let required: [LV2Group] = [
            LV2Group("hero", .hero, [.r(.h("£28.60"), neverCut: true), .r(.m("REC never"), mark: "\u{25CF}")]),
            LV2Group("details", .below, [.r(.m("Detail one")), .r(.m("Detail two"), drop: .detail), .r(.ms("lner.co.uk"), .globe, drop: .source)]),
            LV2Group("old", .below, (0..<4).map { .r(.ms("Old \($0)"), drop: .old) }),
            LV2Group("ctx1", .below, drop: .context, [.r(.m("Context A")), .r(.m("Context B"))]),
            LV2Group("ctx2", .below, drop: .context, [.r(.m("Context C")), .r(.m("Context D"))]),
        ]
        var f = LV2Frame(screen: "d", mode: .moving, strip: strip, main: required, rail: rail, sendClass: .content)
        XCTAssertTrue(LV2Check.run(f).overflow)
        f = LV2Fit.fitHard(f)
        XCTAssertFalse(LV2Check.run(f).overflow, "\(LV2Check.run(f).problems)")
        XCTAssertEqual(f.dropped.first, "strip")
        let order = f.dropped.dropFirst()
        if let src = order.firstIndex(of: "details.source"), let det = order.firstIndex(of: "details.detail") {
            XCTAssertLessThan(src, det)
        } else {
            XCTFail("source and detail rows should both go: \(f.dropped)")
        }
        if let det = order.firstIndex(of: "details.detail"), let old = order.firstIndex(of: "old.old") {
            XCTAssertLessThan(det, old)
        }
        if let old = order.lastIndex(of: "old.old"), let ctx = order.firstIndex(of: "ctx2") {
            XCTAssertLessThan(old, ctx)
        }
        // The oldest rows go first.
        let remainingOld = texts(f).filter { $0.hasPrefix("Old") }
        if !remainingOld.isEmpty { XCTAssertEqual(remainingOld.last, "Old 3") }
        // Never-dropped rows stay.
        XCTAssertTrue(texts(f).contains("£28.60"))
        XCTAssertTrue(texts(f).contains("\u{25CF} REC never"))
        XCTAssertTrue(texts(f).contains("Detail one"))
    }

    // MARK: Mode switching (spec §2)

    /// Patch M2 V7: the lens starts in Still; after Moving, Still needs 10 s of stationary.
    func testStillNeedsTenSecondsOfStationary() {
        var m = LensMotionClassifier()
        XCTAssertEqual(m.mode, .still)
        m.update(signal: .moving, memoRunning: false, now: 90)
        XCTAssertTrue(m.settle(now: 93))
        m.update(signal: .stationary, memoRunning: false, now: 100)
        XCTAssertEqual(m.mode, .moving)
        XCTAssertEqual(m.nextChangeAt, 110)
        XCTAssertFalse(m.settle(now: 109.9))
        XCTAssertTrue(m.settle(now: 110))
        XCTAssertEqual(m.mode, .still)
    }

    func testMovingComesBackAfterThreeSeconds() {
        var m = LensMotionClassifier()
        m.update(signal: .stationary, memoRunning: false, now: 0)
        m.settle(now: 10)
        m.update(signal: .moving, memoRunning: false, now: 20)
        XCTAssertEqual(m.mode, .still)
        XCTAssertFalse(m.settle(now: 22.9))
        XCTAssertTrue(m.settle(now: 23))
        XCTAssertEqual(m.mode, .moving)
    }

    func testFlappingSignalNeverSwitches() {
        var m = LensMotionClassifier()
        var t = 0.0
        for i in 0..<20 {
            m.update(signal: i % 2 == 0 ? .stationary : .moving, memoRunning: false, now: t)
            t += 2
        }
        XCTAssertEqual(m.mode, .still, "Patch M2 V7: the starting mode holds; 2 s of moving never reaches the 3 s hold")
    }

    /// Patch M2 V7: a memo is Still at once; its end with the signal unknown keeps Still (unknown is inert now).
    func testMemoIsStillAtOnceAndMemoEndWithUnknownKeepsStill() {
        var m = LensMotionClassifier()
        m.update(signal: .moving, memoRunning: false, now: 0)
        m.settle(now: 3)
        XCTAssertEqual(m.mode, .moving)
        XCTAssertTrue(m.update(signal: .unknown, memoRunning: true, now: 5))
        XCTAssertEqual(m.mode, .still)
        XCTAssertFalse(m.update(signal: .unknown, memoRunning: false, now: 6))
        XCTAssertEqual(m.mode, .still)
        XCTAssertNil(m.nextChangeAt)
        var fresh = LensMotionClassifier()
        fresh.update(signal: .unknown, memoRunning: false, now: 0)
        XCTAssertFalse(fresh.settle(now: 100))
        XCTAssertEqual(fresh.mode, .still, "with no known signal the lens is Still")
        XCTAssertEqual(LensMotionClassifier.effective(.still, setting: .alwaysMoving), .moving)
        XCTAssertEqual(LensMotionClassifier.effective(.moving, setting: .alwaysStill), .still)
        XCTAssertEqual(LensMotionClassifier.effective(.still, setting: .auto), .still)
    }

    /// Patch M2 V7: a memo that ends after walking, with the signal unknown, keeps the memo's Still.
    func testMemoEndAfterMovingThenUnknownKeepsStill() {
        var m = LensMotionClassifier()
        m.update(signal: .moving, memoRunning: true, now: 0)
        XCTAssertEqual(m.mode, .still)
        m.update(signal: .unknown, memoRunning: true, now: 20)
        XCTAssertFalse(m.update(signal: .unknown, memoRunning: false, now: 25))
        XCTAssertEqual(m.mode, .still)
    }

    /// Patch M2 V7 (subsumes M1's 30 s grace): unknown keeps Still with no time limit.
    func testUnknownKeepsStillWithNoLimit() {
        var m = LensMotionClassifier()
        m.update(signal: .stationary, memoRunning: false, now: 0)
        m.update(signal: .unknown, memoRunning: false, now: 40)
        XCTAssertNil(m.nextChangeAt)
        XCTAssertFalse(m.settle(now: 70))
        XCTAssertFalse(m.settle(now: 400))
        XCTAssertEqual(m.mode, .still)
    }

    /// Patch M2 V7: the source stopping (end of a conversation) resets to Still, the starting mode.
    func testResetGoesBackToStill() {
        var m = LensMotionClassifier()
        m.update(signal: .moving, memoRunning: false, now: 0)
        m.settle(now: 3)
        XCTAssertTrue(m.reset(memoRunning: false, now: 50))
        XCTAssertEqual(m.mode, .still)
        m.update(signal: .unknown, memoRunning: false, now: 51)
        XCTAssertFalse(m.settle(now: 200))
        XCTAssertEqual(m.mode, .still)
        XCTAssertNil(m.nextChangeAt)
        XCTAssertFalse(m.reset(memoRunning: false, now: 201))
    }

    /// Patch M1's hardware-log sequence (2 Oct 03:24). M1: Still once at 93 s. Patch M2: Still from the start,
    /// so no switch at all.
    func testLogSequenceStationaryUnknownFlapStaysStill() {
        var m = LensMotionClassifier()
        var changes: [(Double, LV2Mode)] = []
        let signals: [(Double, LensMotionSignal)] = [(9.0, .unknown), (59.9, .stationary), (64.0, .unknown), (83.0, .stationary),
                                                     (95.5, .unknown), (116.4, .stationary), (123.8, .unknown), (130.2, .stationary)]
        var t = 0.0
        var i = 0
        while t <= 150 {
            if i < signals.count, signals[i].0 <= t {
                if m.update(signal: signals[i].1, memoRunning: false, now: t) { changes.append((t, m.mode)) }
                i += 1
            } else if m.settle(now: t) {
                changes.append((t, m.mode))
            }
            t = (t * 10 + 1).rounded() / 10
        }
        XCTAssertTrue(changes.isEmpty, "Still throughout, no flapping")
        XCTAssertEqual(m.mode, .still)
    }

    func testUnknownInterruptsAPendingSwitch() {
        var m = LensMotionClassifier()
        m.update(signal: .moving, memoRunning: false, now: 0)
        m.update(signal: .unknown, memoRunning: false, now: 2)
        XCTAssertNil(m.nextChangeAt)
        XCTAssertFalse(m.settle(now: 12))
        m.update(signal: .moving, memoRunning: false, now: 13)
        XCTAssertEqual(m.nextChangeAt, 16, "consistent signal: the hold starts again")
        XCTAssertTrue(m.settle(now: 16))
        // Still needs 10 s of a real stationary signal; unknown in between restarts it.
        m.update(signal: .stationary, memoRunning: false, now: 30)
        m.update(signal: .unknown, memoRunning: false, now: 32)
        m.update(signal: .stationary, memoRunning: false, now: 33)
        XCTAssertFalse(m.settle(now: 42.9))
        XCTAssertTrue(m.settle(now: 43))
        XCTAssertEqual(m.mode, .still)
    }

    func testModeSwitchResendsTheSameCardAtMostOnce() {
        var g = LensModeRepaintGate()
        XCTAssertTrue(g.allowRepaint(cardId: "a_0729bc5a", to: .still))
        XCTAssertFalse(g.allowRepaint(cardId: "a_0729bc5a", to: .still), "the same card is not re-sent for a second switch to Still")
        XCTAssertTrue(g.allowRepaint(cardId: "a_other", to: .still), "a new card follows the mode once")
        XCTAssertTrue(g.allowRepaint(cardId: nil, to: .still), "state / caption screens always follow the mode")
        XCTAssertTrue(g.allowRepaint(cardId: nil, to: .moving))
    }

    /// Patch M1 review: a switch back to Moving is a safety switch and always repaints, even for the same card.
    func testSwitchToMovingAlwaysRepaints() {
        var g = LensModeRepaintGate()
        XCTAssertTrue(g.allowRepaint(cardId: "x", to: .still))
        XCTAssertTrue(g.allowRepaint(cardId: "x", to: .moving))
        XCTAssertFalse(g.allowRepaint(cardId: "x", to: .still))
        XCTAssertTrue(g.allowRepaint(cardId: "x", to: .moving))
        XCTAssertTrue(g.allowRepaint(cardId: "x", to: .moving))
    }

    /// Patch M1: the longest spoken answer card fits Lens v2 in both modes (hero + first detail never dropped).
    func testSpokenAnswerCardFitsBothModes() throws {
        let reply = "The quickest way from King's Cross to Camden Town is the Northern line northbound towards Edgware. "
            + "Trains run every three minutes and the ride takes about six minutes in total from the platform. "
            + "Step-free access is available at both stations if you need it later on tonight. Buses are slower."
        guard case .answer(let hero, let lines, _)? = SpokenAnswerCard.build(reply: reply) else { return XCTFail("no card") }
        for mode in [LV2Mode.still, .moving] {
            let f = compose(LensFrames.answer(id: "c_spoken", hero: hero, lines: lines), ctx(mode))
            assertFits(f)
            XCTAssertEqual(f.screen, "answer")
        }
    }

    func testModeChangeRelaysOutTheSameFrame() {
        var c = ctx(.still)
        c.weather = LV2Weather(temperature: "14°", condition: "light rain", outlook: "dry from 16:00")
        let still = compose(LensFrames.answer(id: "c_1", hero: "22:00 tonight", lines: ["Lidl Camden"]), c)
        c.mode = .moving
        let moving = compose(LensFrames.answer(id: "c_1", hero: "22:00 tonight", lines: ["Lidl Camden"]), c)
        XCTAssertEqual(still.mode, .still)
        XCTAssertEqual(moving.mode, .moving)
        XCTAssertLessThanOrEqual(moving.strip.count, 1)
        XCTAssertEqual(moving.main.last?.placement, .hero)
        XCTAssertEqual(LV2ZoneDiff.decide(from: still, to: moving), .now)
    }

    // MARK: Zone diff and the governor (spec §7)

    func testZoneDiffTruthTable() {
        let c = ctx(.still)
        let a = compose(listening, c)
        XCTAssertEqual(LV2ZoneDiff.decide(from: nil, to: a), .now)
        XCTAssertEqual(LV2ZoneDiff.decide(from: a, to: a), .skip)
        var word = a
        word.rail.rail = LensFrames.hearingRail
        XCTAssertEqual(LV2ZoneDiff.decide(from: a, to: word), .now)
        var strip = a
        strip.strip = [LV2StripItem(glyph: .sun, text: "15°")]
        XCTAssertEqual(LV2ZoneDiff.decide(from: a, to: strip), .piggyback(maxWait: 60))
        var live = a
        live.sendClass = .liveText
        live.main = [LV2Group("captions", .hero, [.r(.b("Hello"))])]
        XCTAssertEqual(LV2ZoneDiff.decide(from: a, to: live), .notBefore(1.5))
        var ambient = a
        ambient.sendClass = .ambient
        ambient.main = [LV2Group("weather", .hero, [.r(.h("15°"))])]
        XCTAssertEqual(LV2ZoneDiff.decide(from: a, to: ambient), .notBefore(60))
        var panel = a
        panel.sendClass = .panel
        panel.main = [LV2Group("tasks", .hero, [.r(.m("Trains"))])]
        XCTAssertEqual(LV2ZoneDiff.decide(from: a, to: panel), .notBefore(5))
    }

    func testGovernorRateLimitsCaptionsAndPiggybacksTheStrip() {
        var c = ctx(.still)
        c.captions = [LensCaptionLine(speaker: .you, text: "When does Lidl close?")]
        var shown = listening
        shown.v2 = compose(listening, c)
        c.captions.append(LensCaptionLine(speaker: .aster, text: "Ten tonight."))
        var next = listening
        next.v2 = compose(listening, c)
        var g = LensRepaintGovernor()
        g.noteSent(at: 100)
        XCTAssertEqual(LensChange.classify(from: shown, to: next, asterAudio: false), .liveText)
        XCTAssertEqual(g.decide(next: next, shown: shown, inFlight: nil, waiting: nil, asterAudio: false, holdReleased: false,
                                explicitResend: false, now: 100.2), .sendAt(101.5, .liveText))

        var c2 = ctx(.still)
        c2.weather = LV2Weather(temperature: "14°", condition: "cloudy", outlook: nil)
        c2.captions = c.captions
        var stripOnly = listening
        stripOnly.v2 = compose(listening, c2)
        var shownCaptions = listening
        shownCaptions.v2 = compose(listening, { var x = c; x.weather = nil; return x }())
        XCTAssertEqual(LensChange.classify(from: shownCaptions, to: stripOnly, asterAudio: false), .strip)
        var g2 = LensRepaintGovernor()
        g2.noteSent(at: 100)
        XCTAssertEqual(g2.decide(next: stripOnly, shown: shownCaptions, inFlight: nil, waiting: nil, asterAudio: false,
                                 holdReleased: false, explicitResend: false, now: 101), .sendAt(161, .strip))
    }

    func testGovernorSendsModeChangeAtOnceAndBaseChangesFirst() {
        var still = listening
        still.v2 = compose(listening, ctx(.still))
        var moving = listening
        moving.v2 = compose(listening, ctx(.moving))
        XCTAssertEqual(LensChange.classify(from: still, to: moving, asterAudio: false), .v2Mode)
        var g = LensRepaintGovernor()
        g.noteSent(at: 10)
        XCTAssertEqual(g.decide(next: moving, shown: still, inFlight: nil, waiting: nil, asterAudio: false, holdReleased: false,
                                explicitResend: false, now: 10.1), .sendNow(.v2Mode))
        // A v1 mic-truth change still classifies as mic truth (v2 never delays T2).
        var off = paused
        off.v2 = compose(paused, ctx(.still))
        XCTAssertEqual(LensChange.classify(from: still, to: off, asterAudio: false), .micTruth)
        // Identical v2 frames are identical.
        XCTAssertEqual(LensChange.classify(from: still, to: still, asterAudio: false), .identical)
    }

    func testListeningHearingThinkingChangeOnlyTheRailWord() {
        var c = ctx(.still)
        c.captions = [LensCaptionLine(speaker: .you, text: "Trains to Leeds"), LensCaptionLine(speaker: .aster, text: "Checking now")]
        let l = compose(LensFrames.state(LensFrames.listeningRail, cls: .micTruth), c)
        let h = compose(LensFrames.hearing(), c)
        let t = compose(LensFrames.thinking(), c)
        XCTAssertEqual(l.main, h.main)
        XCTAssertEqual(h.main, t.main)
        XCTAssertNotEqual(l.rail, t.rail)
    }

    // MARK: Screens (both modes fit; hero present; nothing ticks)

    private func allScreens(_ c: LensV2Context) -> [(String, LensFrame, LensV2Context)] {
        var out: [(String, LensFrame, LensV2Context)] = []
        let prov = LensProvenance.sources("lidl.co.uk", more: 1)
        out.append(("answer", LensFrames.answer(id: "c_a", hero: "22:00 tonight", lines: ["Lidl Camden Town", "Sunday 10:00 to 16:00"],
                                                provenance: prov), c))
        out.append(("figure", LensFrames.figure(id: "c_f", value: "£28.60", caption: "Leeds return, Saturday", provenance: prov), c))
        var fact = LensFrames.card(id: "c_x", .fact(value: "£4.50", label: "Flat white · Pret", provenance: prov, image: nil),
                                   rail: LensRail(.listening, primary: .done))
        fact.stackedRail = false
        out.append(("fact", fact, c))
        out.append(("compare", LensFrames.compare(id: "c_c", topic: "Earbuds under £200",
                                                  rows: [CompareRow(label: "Sony XM5", value: "£179"), CompareRow(label: "Jabra", value: "£149"),
                                                         CompareRow(label: "AirPods", value: "£199")], pick: 0, provenance: prov), c))
        var steps = c
        let items = (1...6).map { StepItem(doText: "Step number \($0) do this", expect: $0 == 3 ? "It clicks" : nil) }
        steps.cardPages = items.enumerated().map { .step(n: $0.offset + 1, of: 6, item: $0.element) }
        out.append(("steps", LensFrames.card(id: "c_s", .step(n: 3, of: 6, item: items[2]), rail: LensRail(.listening, primary: .next, secondary: .done)), steps))
        var check = c
        let things = ["Passport", "Charger", "Socks", "Toothbrush", "Book", "Snacks"]
        check.cardPages = things.enumerated().map { .checklist(current: $0.element, next: $0.offset + 1 < things.count ? things[$0.offset + 1] : nil, done: 2, total: 6) }
        out.append(("checklist", LensFrames.card(id: "c_k", .checklist(current: "Socks", next: "Toothbrush", done: 2, total: 6),
                                                 rail: LensRail(.listening, primary: .gotIt)), check))
        var list = c
        list.cardPages = [.list(topic: "Shopping", page: "1/2", items: ["Eggs", "Oat milk", "Bread"]),
                          .list(topic: "Shopping", page: "2/2", items: ["Coffee", "Apples", "Rice"])]
        out.append(("list", LensFrames.card(id: "c_l", .list(topic: "Shopping", page: "1/2", items: ["Eggs", "Oat milk", "Bread"]),
                                            rail: LensRail(.listening, primary: .next)), list))
        out.append(("memory", LensFrames.card(id: "c_m", .memory(header: .recalled, fact: "Sam lives at flat 4B, 12 Camden Road",
                                                                 meta: "From your note · 24 Sep"),
                                              rail: LensRail(.listening, primary: .done, secondary: .forget)), c))
        let spec = LensChartSpec(type: .bar, title: "Rain chance · today", takeaway: "Rain from 15:00",
                                 series: (0..<8).map { LensChartPoint(label: "\(12 + $0):00", value: Double($0 * 10)) }, unit: "%",
                                 target: nil, highlight: 3)
        out.append(("chart", LensFrames.card(id: "c_ch", .chart(spec), rail: LensRail(.listening, primary: .done)), c))
        out.append(("error", LensFrames.searchFailed(), { var x = c; x.tasks = [task(1, "Leeds fares", .done, finished: 950)]; return x }()))
        out.append(("choices", LensFrames.card(id: "c_ch2", .choices(prompt: "Which train?", options: ["8:10", "8:40", "9:10"], page: 0),
                                               rail: LensRail(.listening, primary: .choiceA, secondary: .choiceB)), c))
        out.append(("looking", LensFrames.looking(text: "Looking at the menu"), c))
        var prog = c
        prog.work = LensWorkSlot(taskId: "q1", lane: .search, topic: "Leeds Sat under £40", since: 990, bannerShown: true,
                                 phase: .comparing(count: 3), soFar: ["LNER 10:33 £28.60"])
        prog.phaseLog = [LV2PhaseEntry(text: "Searching · Leeds", at: 990), LV2PhaseEntry(text: "Comparing 3 results", at: 995)]
        prog.tasks = [task(1, "Leeds fares", started: 990), task(2, "Earbuds", .done, finished: 960)]
        out.append(("progress", LensFrames.working(id: LensFrames.workingCardId, text: "Comparing 3 results"), prog))
        var act = c
        act.tasks = [task(1, "Leeds fares", started: 990), task(2, "Earbuds", .done, finished: 960),
                     task(3, "BA287", .failed(code: "timeout", retryable: true), finished: 970)]
        var panel = LensFrame(id: LensFrameDeriver.panelFrameId, cls: .micTruth,
                              content: .activity(lines: TaskCopy.panelLines(act.tasks, now: 1000)),
                              note: nil, rail: LensRail(.listening, primary: .pause, secondary: .open))
        panel.stackedRail = true
        out.append(("activity", panel, act))
        let ref = LensImageRef(key: "p1", sourceURL: "https://upload.wikimedia.org/x.jpg", width: 400, height: 300)
        out.append(("picture", LensFrames.card(id: "a_p", .picture(caption: "The Shard", source: "Wikipedia", image: ref, index: 1, of: 3),
                                               rail: LensRail(.listening, primary: .done, secondary: .next)), c))
        var cap = c
        cap.captions = [LensCaptionLine(speaker: .you, text: "What time does Lidl close?"),
                        LensCaptionLine(speaker: .aster, text: "Ten tonight, and it opens at eight tomorrow."),
                        LensCaptionLine(speaker: .you, text: "And the big Sainsbury's?"),
                        LensCaptionLine(speaker: .aster, text: "Eleven. It is a six minute walk from here.")]
        out.append(("captions", listening, cap))
        var idle = c
        idle.weather = LV2Weather(temperature: "14°", condition: "light rain", outlook: "dry from 16:00")
        idle.events = [LV2Event(title: "Standup", start: Date(timeIntervalSince1970: wall0 + 1680), end: Date(timeIntervalSince1970: wall0 + 3480)),
                       LV2Event(title: "Dentist", start: Date(timeIntervalSince1970: wall0 + 7080), end: nil, location: "Harley St")]
        idle.recent = [LV2Recent(text: "Lidl closes 22:00", at: Date(timeIntervalSince1970: wall0 - 600))]
        out.append(("idle", paused, idle))
        var rec = c
        rec.memo = MemoLensState(since: 940)
        var recFrame = LensFrames.state(LensFrames.recordingRail, cls: .micTruth)
        recFrame.note = LensFrames.recNote(elapsed: 60)
        out.append(("recording", recFrame, rec))
        return out
    }

    func testEveryScreenFitsInBothModesWithAHero() {
        for mode in LV2Mode.allCases {
            for (name, frame, c0) in allScreens(ctx(mode)) {
                var c = c0
                c.mode = mode
                let f = compose(frame, c)
                assertFits(f)
                XCTAssertNotNil(heroGroup(f), "\(name)/\(mode) has no hero")
                XCTAssertEqual(f.rail.rail, frame.rail, "\(name): the rail is v1's")
                if mode == .moving {
                    XCTAssertEqual(f.main.last { $0.placement != .footer }?.placement, .hero,
                                   "\(name): hero nearest the rail while walking (only the status note below it)")
                    XCTAssertLessThanOrEqual(LV2Check.run(f).rows, 6.25)
                }
            }
        }
    }

    func testStillScreensUseTheDisplayWithoutCramming() {
        // Everyday context the fill rule may draw on (spec §5.3): earlier answers and the latest sources.
        var base = ctx(.still)
        base.recent = [LV2Recent(text: "Lidl closes 22:00", at: Date(timeIntervalSince1970: wall0 - 600)),
                       LV2Recent(text: "Leeds £28.60", at: Date(timeIntervalSince1970: wall0 - 1200))]
        base.sources = [SearchSourceRef(id: "s1", title: "LNER", url: "https://lner.co.uk", domain: "lner.co.uk"),
                        SearchSourceRef(id: "s2", title: "Trainline", url: "https://thetrainline.com", domain: "thetrainline.com")]
        base.sourcesCheckedAt = Date(timeIntervalSince1970: wall0 - 60)
        for (name, frame, c0) in allScreens(base) {
            var c = c0
            if c.recent.isEmpty { c.recent = base.recent }
            c.sources = base.sources
            c.sourcesCheckedAt = base.sourcesCheckedAt
            let f = compose(frame, c)
            assertFits(f)
            let r = LV2Check.run(f)
            XCTAssertLessThanOrEqual(r.chars, LV2Budget.caps(.still).chars, name)
            if ["answer", "figure", "progress", "idle", "captions", "steps", "checklist", "error"].contains(name) {
                XCTAssertGreaterThan(r.fill, 0.35, "\(name) under-uses the lens: \(r.fill)")
            }
        }
    }

    func testHeroIsCentredAndProminent() {
        let f = compose(LensFrames.figure(id: "c_f", value: "£4.50", caption: "Flat white · Pret",
                                          provenance: LensProvenance.sources("pret.co.uk", more: 0)), ctx(.still))
        guard let hero = heroGroup(f)?.blocks.first?.line else { return XCTFail("no hero") }
        XCTAssertEqual(hero.main.style, .heading)
        XCTAssertEqual(hero.align, .center)
        XCTAssertTrue(hero.neverCut)
        XCTAssertEqual(f.main.first?.tag, "label", "Still: the label sits above the hero")
        // A long answer is body on two lines, still centred.
        let long = compose(LensFrames.answer(id: "c_b", hero: "The last train to Leeds leaves at 23:05 from platform 9"), ctx(.still))
        XCTAssertEqual(heroGroup(long)?.blocks.first?.line?.main.style, .body)
        XCTAssertEqual(heroGroup(long)?.blocks.first?.line?.align, .center)
    }

    func testTimesAreAbsoluteAndStable() {
        var c = ctx(.still)
        c.tasks = [task(1, "Leeds fares", started: 990), task(2, "Earbuds", .done, finished: 960)]
        var panel = LensFrame(id: LensFrameDeriver.panelFrameId, cls: .micTruth, content: .activity(lines: TaskCopy.panelLines(c.tasks, now: 1000)),
                              note: nil, rail: LensFrames.listeningRail)
        panel.stackedRail = false
        let a = compose(panel, c)
        let all = texts(a).joined(separator: " | ")
        XCTAssertTrue(all.contains("since 14:01"), all)
        XCTAssertTrue(all.contains("done 14:01"), all)
        XCTAssertFalse(all.contains(" min"), "no elapsed minutes: \(all)")
        // Time passing alone changes nothing (no ticking repaint).
        c.now = 1059
        XCTAssertEqual(compose(panel, c).main, a.main)
    }

    func testTwelveHourClock() {
        var c = ctx(.still)
        c.uses24HourClock = false
        XCTAssertEqual(c.clock(mono: 1000), "2:02pm")
        c.uses24HourClock = true
        XCTAssertEqual(c.clock(mono: 1000), "14:02")
    }

    func testRecordingKeepsTheRecLineFirstAndTheOneTick() {
        var c = ctx(.still)
        c.memo = MemoLensState(since: 940)
        var f = LensFrames.state(LensFrames.recordingRail, cls: .micTruth)
        f.note = LensFrames.recNote(elapsed: 60)
        let v = compose(f, c)
        XCTAssertEqual(v.screen, "recording")
        let first = texts(v).prefix(2).joined(separator: " ")
        XCTAssertTrue(first.contains("REC 1:00"), first)
        XCTAssertTrue(first.contains("since 14:01"), first)
        XCTAssertEqual(heroGroup(v)?.blocks.first?.line?.align, .center)
        // The next second is a different frame (the A1 REC tick); nothing else moved.
        f.note = LensFrames.recNote(elapsed: 61)
        let v2 = compose(f, c)
        XCTAssertNotEqual(v.main.first, v2.main.first)
        XCTAssertEqual(Array(v.main.dropFirst()), Array(v2.main.dropFirst()))
        // Over a card the card stays and the REC line rides above it.
        var card = LensFrames.answer(id: "c_1", hero: "22:00")
        card.note = LensFrames.recNote(elapsed: 65, step: LensTiming.recNoteStepOverCard)
        let over = compose(card, c)
        XCTAssertEqual(over.screen, "answer")
        XCTAssertEqual(over.main.first?.tag, "rec")
    }

    func testPictureUsesThePhotoOnlyWhenStillAllowedAndHeld() {
        let ref = LensImageRef(key: "p1", sourceURL: "https://upload.wikimedia.org/x.jpg", width: 400, height: 300)
        let frame = LensFrames.card(id: "a_p", .picture(caption: "The Shard", source: "Wikipedia", image: ref, index: 1, of: 2),
                                    rail: LensRail(.listening, primary: .done, secondary: .next))
        var c = ctx(.still)
        let twin = compose(frame, c)
        XCTAssertFalse(twin.main.contains { $0.blocks.contains { if case .photo = $0 { return true }; return false } })
        c.imagesAllowed = true
        c.readyPictures = ["p1"]
        let photo = compose(frame, c)
        XCTAssertEqual(photo.sendClass, .image)
        guard case .photo(let p)? = heroGroup(photo)?.blocks.first else { return XCTFail("no photo") }
        XCTAssertTrue(p.full)
        XCTAssertGreaterThanOrEqual(p.height, 160)
        assertFits(photo)
        // "Show me…" is explicit: the picture goes up while walking too, smaller and below the clear band.
        c.mode = .moving
        let walking = compose(frame, c)
        guard case .photo(let wp)? = heroGroup(walking)?.blocks.first else { return XCTFail("no photo while walking") }
        XCTAssertLessThanOrEqual(wp.height, 200)
        assertFits(walking)
        // A definition thumbnail on a fact card stays Still-only.
        let fact = LensFrames.card(id: "c_x", .fact(value: "£4.50", label: "Flat white", provenance: nil, image: ref),
                                   rail: LensRail(.listening, primary: .done))
        XCTAssertFalse(compose(fact, c).main.contains { $0.blocks.contains { if case .photo = $0 { return true }; return false } })
        c.mode = .still
        XCTAssertTrue(compose(fact, c).main.contains { $0.blocks.contains { if case .photo = $0 { return true }; return false } })
    }

    func testProgressMergesPhasesSoFarAndOtherTasks() {
        let screens = allScreens(ctx(.still))
        guard let (_, frame, c) = screens.first(where: { $0.0 == "progress" }) else { return XCTFail() }
        let f = compose(frame, c)
        XCTAssertEqual(f.screen, "progress")
        XCTAssertEqual(f.sendClass, .panel)
        let all = texts(f)
        XCTAssertTrue(all.contains { $0.contains("Searching · Leeds") }, "\(all)")
        XCTAssertTrue(all.contains { $0.contains("Comparing 3 results") })
        XCTAssertTrue(all.contains { $0.contains("LNER 10:33 £28.60") })
        let plate = f.main.flatMap(\.blocks).compactMap(\.line).filter(\.plate)
        XCTAssertEqual(plate.count, 1)
        XCTAssertEqual(plate.first?.main.text, "Comparing 3 results")
    }

    func testErrorSaysWhatRetryDoesAndWhatWasKept() {
        var c = ctx(.still)
        c.tasks = [task(1, "Leeds fares", .done, finished: 950)]
        let f = compose(LensFrames.searchFailed(), c)
        let all = texts(f)
        XCTAssertEqual(f.screen, "error")
        XCTAssertTrue(all.contains("Search failed"))
        XCTAssertTrue(all.contains { $0.contains("Try again") })
        XCTAssertTrue(all.contains { $0.contains("Leeds fares") }, "\(all)")
    }

    func testIdleDashboardHeroAndStripNeverRepeat() {
        guard let (_, frame, c) = allScreens(ctx(.still)).first(where: { $0.0 == "idle" }) else { return XCTFail() }
        let f = compose(frame, c)
        XCTAssertEqual(f.screen, "idle")
        XCTAssertEqual(f.sendClass, .ambient)
        XCTAssertTrue(texts(f).contains { $0.contains("Standup") })
        XCTAssertFalse(f.strip.contains { $0.text.contains("Standup") }, "the next event is the hero, not also the strip")
        XCTAssertTrue(f.strip.contains { $0.text.hasPrefix("14°") })
        // The pause note is never dropped (mic truth sits beside the rail).
        XCTAssertTrue(texts(f).contains(LensFrames.pausedNote.text))
    }

    func testStatusNotesAreNeverDropped() {
        var c = ctx(.moving)
        c.captions = (0..<6).map { LensCaptionLine(speaker: $0 % 2 == 0 ? .you : .aster, text: "Caption line number \($0) with words") }
        let f = compose(LensFrames.state(LensFrames.listeningRail, note: LensFrames.routeNote("Earbud mic"), cls: .micTruth), c)
        assertFits(f)
        XCTAssertTrue(texts(f).contains("Earbud mic"))
        XCTAssertTrue(texts(f).contains { $0.contains("number 5") }, "the newest caption stays")
    }

    func testSetupFramesStayV1() {
        XCTAssertNil(LensV2Composer.compose(LensFrame(id: "nonce", cls: .content, content: .nonceTest(code: "42"), note: nil, rail: nil), ctx()))
        XCTAssertNil(LensV2Composer.compose(LensFrame(id: "p", cls: .content, content: .pairingCode("123456"), note: nil,
                                                      rail: LensFrames.listeningRail), ctx()))
    }

    func testEverySampleScreenFitsInBothModes() {
        let samples = LensV2Samples.all()
        XCTAssertGreaterThanOrEqual(samples.count, 14)
        for sample in samples {
            for mode in LV2Mode.allCases {
                guard let f = sample.composed(mode: mode), let v2 = f.v2 else { return XCTFail("\(sample.name) has no v2 form") }
                assertFits(v2)
                XCTAssertTrue(LensV2Sample.isSample(f.id))
                XCTAssertEqual(v2.mode, mode)
            }
        }
    }

    // MARK: Captions, recent, validator

    func testCaptionsAppendDedupeAndKeepSix() {
        var lines: [LensCaptionLine] = []
        lines = LensCaptionLine.appending(LensCaptionLine(speaker: .you, text: "  hello   there "), to: lines)
        lines = LensCaptionLine.appending(LensCaptionLine(speaker: .you, text: "hello there"), to: lines)
        XCTAssertEqual(lines.map(\.text), ["hello there"])
        for i in 0..<10 { lines = LensCaptionLine.appending(LensCaptionLine(speaker: .aster, text: "line \(i)"), to: lines) }
        XCTAssertEqual(lines.count, LensCaptionLine.keep)
        XCTAssertEqual(lines.last?.text, "line 9")
    }

    func testRecentNeverListsMemoryNotes() {
        XCTAssertNil(LensV2Composer.recentText(.memory(header: .recalled, fact: "PIN 4471", meta: nil)))
        XCTAssertEqual(LensV2Composer.recentText(.figure(value: "22:00", caption: "Lidl closes", provenance: .estimate)), "Lidl closes 22:00")
    }

    func testValidatorSkipsThe110CapWithLensV2() {
        let args = ShowCardArgs(kind: "answer", title: "Closes 22:00 tonight",
                                lines: ["Lidl Camden Town, the big one", "Sunday ten to four, holidays eight to eight"])
        var v1 = CardValidationContext()
        v1.lensV2 = false
        var v2 = CardValidationContext()
        v2.lensV2 = true
        guard case .valid(let a) = CardValidator.validate(args, context: v1),
              case .valid(let b) = CardValidator.validate(args, context: v2) else { return XCTFail("invalid") }
        XCTAssertGreaterThanOrEqual(b.visibleCharacters, a.visibleCharacters)
        XCTAssertTrue(b.trimmed.allSatisfy { !$0.hasPrefix("lines") } || b.trimmed.count <= a.trimmed.count)
    }

    func testFrameEqualityIncludesTheV2Layer() {
        var a = listening
        a.v2 = compose(listening, ctx(.still))
        var b = listening
        b.v2 = compose(listening, ctx(.moving))
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a.withoutV2, b.withoutV2)
        XCTAssertFalse(LensRepaintGovernor.sameLook(a, b))
    }
}
