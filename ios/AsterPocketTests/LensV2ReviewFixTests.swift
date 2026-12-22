// Lens v2 review fixes (2 Oct): Lens position lift on v2 frames, the root-column gap in MAIN's budget,
// Caption Aster on card frames (and no identical repaint), wall-clock times after a sleep, never-cut heroes
// at the validator maximums, stale captions vs the dashboard, and the v2 -> v1 fallback swap. Pure: no DAT,
// no timers; times are literals. Nothing here is a glasses measurement [HW H1].

import XCTest

final class LensV2ReviewFixTests: XCTestCase {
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

    private func compose(_ f: LensFrame, _ c: LensV2Context, file: StaticString = #filePath, line: UInt = #line) -> LV2Frame? {
        let v2 = LensV2Composer.compose(f, c)
        XCTAssertNotNil(v2, "no v2 frame for \(f.id)", file: file, line: line)
        return v2
    }

    private func texts(_ f: LV2Frame) -> [String] {
        var out: [String] = []
        func walk(_ b: LV2Block) {
            switch b {
            case .row(let l): out.append(([l.lead?.text, l.main.text, l.trailing?.text].compactMap { $0 }).joined(separator: " "))
            case .table(let cols): for c in cols { out += c.cells.map(\.text) }
            case .panes(let panes): for p in panes { p.blocks.forEach(walk) }
            case .photo(let p): p.beside.forEach(walk)
            }
        }
        f.main.forEach { $0.blocks.forEach(walk) }
        return out
    }

    private var listening: LensFrame { LensFrames.state(LensFrames.listeningRail, cls: .micTruth) }

    // MARK: Lens position (Middle = 48 px) on v2 frames

    func testMiddleLiftMovesTheV2LayoutAndShrinksItsBudget() throws {
        let answer = LensFrames.answer(id: "c_a", hero: "22:00 tonight", lines: ["Lidl Camden Town"], provenance: nil)
        var lifted = answer
        lifted.lift = LensPosition.middle.lift
        for mode in LV2Mode.allCases {
            let low = try XCTUnwrap(compose(answer, ctx(mode)))
            let mid = try XCTUnwrap(compose(lifted, ctx(mode)))
            XCTAssertEqual(low.lift, 0)
            XCTAssertEqual(mid.lift, 48, "the v2 frame carries the Lens position lift")
            XCTAssertEqual(LV2Budget.mainBudget(mid), LV2Budget.mainBudget(low) - 48, "MAIN is budgeted 48 px smaller")
            XCTAssertNotEqual(low, mid, "Middle changes the v2 frame")
            XCTAssertFalse(LV2Check.run(mid).overflow)
        }
        // A lift change goes at once (the whole layout moves).
        let a = try XCTUnwrap(compose(answer, ctx(.still)))
        let b = try XCTUnwrap(compose(lifted, ctx(.still)))
        XCTAssertEqual(LV2ZoneDiff.decide(from: a, to: b), .now)
        // The Developer sample screens carry it too.
        let sample = try XCTUnwrap(LensV2Samples.all().first)
        XCTAssertEqual(sample.composed(mode: .still, lift: 48)?.v2?.lift, 48)
    }

    // MARK: The root column's gaps (spacer · strip? · MAIN · rail)

    func testAMovingPictureWithAStackedRailStaysBelowTheClearBand() throws {
        var c = ctx(.moving)
        c.imagesAllowed = true
        c.readyPictures = ["p1"]
        let ref = LensImageRef(key: "p1", sourceURL: "https://upload.wikimedia.org/x.jpg", width: 400, height: 300)
        let frame = LensFrames.card(id: "a_p", .picture(caption: "The Shard", source: "Wikipedia", image: ref, index: 1, of: 3),
                                    rail: LensRail(.listening, primary: .done, secondary: .next))
        let f = try XCTUnwrap(compose(frame, c))
        XCTAssertTrue(f.rail.stacked)
        let r = LV2Check.run(f)
        XCTAssertFalse(r.overflow, "\(r.problems)")
        // Moving root: top 168 · spacer · gap · MAIN · gap · rail (40 + 10 + 80) · bottom 28.
        let column = LV2.movingTop + LV2.gapRegion + r.height + LV2.gapRegion + LV2Budget.railHeight(f.rail) + LV2.bottom
        XCTAssertLessThanOrEqual(column, LV2.canvas, "nothing is pushed above y = 168")
    }

    func testEveryScreenAtTheBudgetFitsTheRealColumn() throws {
        // Still: strip? · spacer · MAIN · spacer · rail = one region gap per pair of children.
        for strip in [false, true] {
            for stacked in [false, true] {
                let rail = LV2Rail(rail: LensFrames.listeningRail, stacked: stacked)
                let still = LV2Budget.mainBudget(mode: .still, rail: rail, strip: strip)
                let stillGaps = Double(strip ? 4 : 3) * LV2.gapRegion
                XCTAssertEqual(LV2.top + (strip ? LV2.stripH : 0) + still + stillGaps + LV2Budget.railHeight(rail) + LV2.bottom,
                               LV2.canvas)
                let moving = LV2Budget.mainBudget(mode: .moving, rail: rail, strip: strip)
                let movingGaps = Double(strip ? 3 : 2) * LV2.gapRegion
                XCTAssertEqual(LV2.movingTop + (strip ? LV2.stripH : 0) + moving + movingGaps + LV2Budget.railHeight(rail) + LV2.bottom,
                               LV2.canvas)
            }
        }
    }

    // MARK: Caption Aster on card and banner frames

    func testCaptionAsterReachesTheV2CardFrame() throws {
        var answer = LensFrames.answer(id: "c_a", hero: "22:00 tonight", lines: ["Lidl Camden Town"], provenance: nil)
        answer.note = LensNote(nil, "It closes at ten tonight", channel: .caption)
        for mode in LV2Mode.allCases {
            let f = try XCTUnwrap(compose(answer, ctx(mode)))
            XCTAssertTrue(texts(f).contains { $0.contains("It closes at ten tonight") }, "\(mode): the caption is on the lens")
            XCTAssertFalse(LV2Check.run(f).overflow)
        }
        // The resting screen still turns it into the newest caption, once.
        var resting = listening
        resting.note = LensNote(nil, "Ten tonight", channel: .caption)
        let rf = try XCTUnwrap(compose(resting, ctx(.still)))
        XCTAssertEqual(rf.screen, "captions")
        XCTAssertEqual(texts(rf).filter { $0.contains("Ten tonight") }.count, 1)
    }

    func testACaptionChangeTheV2LayoutDoesNotShowIsNotRepainted() throws {
        var a = LensFrames.answer(id: "c_a", hero: "22:00 tonight", lines: [], provenance: nil)
        a.note = LensNote(nil, "first words", channel: .caption)
        var b = a
        b.note = LensNote(nil, "second words", channel: .caption)
        // The same v2 layout on both (the fitter dropped the caption): the lens would show the same picture.
        let layout = try XCTUnwrap(compose(LensFrames.answer(id: "c_a", hero: "22:00 tonight", lines: [], provenance: nil), ctx(.still)))
        a.v2 = layout
        b.v2 = layout
        XCTAssertEqual(LensChange.classify(from: a, to: b, asterAudio: true), .identical)
        var g = LensRepaintGovernor()
        g.noteSent(at: 10)
        XCTAssertEqual(g.decide(next: b, shown: a, inFlight: nil, waiting: nil, asterAudio: true, holdReleased: false,
                                explicitResend: false, now: 12), .skip("identical_onscreen"))
        // A real v2 difference is still sent.
        var c = b
        c.v2 = try XCTUnwrap(compose(c.withoutV2, ctx(.still)))
        XCTAssertNotEqual(LensChange.classify(from: a, to: c, asterAudio: true), .identical)
    }

    // MARK: v2 -> v1 fallback of the same frame

    func testLosingTheV2LayerIsAContentChange() throws {
        let answer = LensFrames.answer(id: "c_a", hero: "22:00 tonight", lines: ["Lidl Camden Town"], provenance: nil)
        var still = answer
        still.v2 = try XCTUnwrap(compose(answer, ctx(.still)))
        var moving = answer
        moving.v2 = try XCTUnwrap(compose(answer, ctx(.moving)))
        XCTAssertEqual(LensChange.classify(from: still, to: answer, asterAudio: false), .v2Mode, "a Still layout uncovers the top band")
        XCTAssertEqual(LensChange.classify(from: moving, to: answer, asterAudio: false), .content)
        var g = LensRepaintGovernor()
        g.noteSent(at: 10)
        XCTAssertEqual(g.decide(next: answer, shown: moving, inFlight: nil, waiting: nil, asterAudio: false, holdReleased: false,
                                explicitResend: false, now: 10.2), .sendNow(.content))
        // A rail-only v1 frame losing its layer is content as well (never a cosmetic rail repaint).
        var rail = listening
        rail.v2 = try XCTUnwrap(compose(listening, ctx(.moving)))
        XCTAssertEqual(LensChange.classify(from: rail, to: listening, asterAudio: false), .content)
    }

    // MARK: Wall clock after a sleep

    func testWallClockReanchorsAfterASleepButNotOnJitter() {
        let offset = wall0 - 1000
        // Timer jitter: the same offset (no minute flicker).
        XCTAssertEqual(LensWallClock.offset(current: offset, wallEpoch: wall0 + 30.4, mono: 1030), offset)
        // The phone slept an hour: the monotonic clock stood still, the wall clock did not.
        let fresh = LensWallClock.offset(current: offset, wallEpoch: wall0 + 3630, mono: 1030)
        XCTAssertEqual(fresh, wall0 + 3630 - 1030)
        XCTAssertEqual(LensWallClock.offset(current: nil, wallEpoch: wall0, mono: 1000), offset)

        // An event that ended during the sleep is no longer "Next"; the one after it is.
        var c = ctx(.still)
        c.now = 1030
        c.events = [LV2Event(title: "Standup", start: Date(timeIntervalSince1970: wall0 + 600), end: Date(timeIntervalSince1970: wall0 + 1800)),
                    LV2Event(title: "Dentist", start: Date(timeIntervalSince1970: wall0 + 5400), end: nil)]
        c.wallOffset = offset
        XCTAssertEqual(c.nextEvent?.title, "Standup", "the stale offset is behind real time")
        c.wallOffset = fresh
        XCTAssertEqual(c.nextEvent?.title, "Dentist")
        XCTAssertEqual(c.clock(c.wallNow), "15:02", "absolute times stay true after a sleep")
        let f = LensV2Composer.compose(LensFrames.paused(), c)
        XCTAssertTrue(f.map(texts)?.contains { $0.contains("Dentist") } == true)
        XCTAssertFalse(f.map(texts)?.contains { $0.contains("Standup") } == true)
    }

    // MARK: Never-cut heroes at the validator maximums

    func testNeverCutHeroesAtTheValidatorMaximumsStayV2() throws {
        let fact = "Sam moved to flat 4B, 12 Camden Road; the buzzer is left of the big blue gates"
        XCTAssertEqual(fact.count, LensBudget.fact)
        let takeaway = "Rain stops by 15:30h"
        XCTAssertEqual(takeaway.count, 20)
        let memory = LensFrames.card(id: "c_m", .memory(header: .recalled, fact: fact, meta: "From your note · 24 Sep"),
                                     rail: LensRail(.listening, primary: .done, secondary: .forget))
        let spec = LensChartSpec(type: .bar, title: "Rain chance · today", takeaway: takeaway,
                                 series: (0..<6).map { LensChartPoint(label: "\(12 + $0):00", value: Double($0 * 10)) }, unit: "%",
                                 target: nil, highlight: 2)
        let chart = LensFrames.card(id: "c_ch", .chart(spec), rail: LensRail(.listening, primary: .done))
        let compare = LensFrames.compare(id: "c_c", topic: "Headphones",
                                         rows: [CompareRow(label: "Sennheiser", value: "£179 £40 off"), CompareRow(label: "Sony", value: "£199")],
                                         pick: 0, provenance: nil)
        for mode in LV2Mode.allCases {
            for (name, frame) in [("memory", memory), ("chart", chart), ("compare", compare)] {
                let f = try XCTUnwrap(compose(frame, ctx(mode)))
                let r = LV2Check.run(f)
                XCTAssertFalse(r.overflow, "\(name)/\(mode): \(r.problems)")
                XCTAssertTrue(texts(f).contains { $0.contains(name == "memory" ? fact : name == "chart" ? takeaway : "Sennheiser £179 £40 off") },
                              "\(name)/\(mode): the value is shown whole")
            }
        }
    }

    // MARK: Stale captions vs the dashboard

    func testStaleCaptionsGiveWayToTheDashboardAndMicOffNeverShowsThem() throws {
        var c = ctx(.still)
        c.weather = LV2Weather(temperature: "14°", condition: "cloudy", outlook: nil)
        c.captions = [LensCaptionLine(speaker: .you, text: "When does Lidl close?", at: 990),
                      LensCaptionLine(speaker: .aster, text: "Ten tonight.", at: 995)]
        XCTAssertEqual(try XCTUnwrap(compose(listening, c)).screen, "captions", "fresh lines: the conversation")
        XCTAssertEqual(try XCTUnwrap(compose(LensFrames.paused(), c)).screen, "idle", "Mic off is the dashboard")
        c.now = 995 + LensV2Composer.captionFreshSeconds + 1
        let stale = try XCTUnwrap(compose(listening, c))
        XCTAssertEqual(stale.screen, "listening")
        XCTAssertTrue(texts(stale).contains("14°"), "the dashboard hero is back")
        XCTAssertFalse(texts(stale).contains { $0.contains("Lidl") })
        // Aster speaking (Caption Aster) is always the newest caption, fresh by definition.
        var speaking = listening
        speaking.note = LensNote(nil, "It opens at eight", channel: .caption)
        XCTAssertEqual(try XCTUnwrap(compose(speaking, c)).screen, "captions")
    }

    func testCaptionTimesSurviveDedupe() {
        var lines: [LensCaptionLine] = []
        lines = LensCaptionLine.appending(LensCaptionLine(speaker: .you, text: "hello", at: 5), to: lines)
        XCTAssertEqual(lines.last?.at, 5)
    }
}
