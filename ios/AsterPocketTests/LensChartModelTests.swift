// Chart model, validator and integration rules (CHART_SPEC §2, §3, §6, §7). Owner: V.
// Pure logic: the bitmap rendering itself is app-only (Visual/) and unproven on glasses (C0-C5).

import XCTest

final class LensChartModelTests: XCTestCase {
    private var savedLocale = Locale.current

    override func setUp() {
        super.setUp()
        savedLocale = LensNumber.locale
        LensNumber.locale = Locale(identifier: "en_GB")
    }

    override func tearDown() {
        LensNumber.locale = savedLocale
        super.tearDown()
    }

    private func args(_ type: String?, takeaway: String? = "Peaks 19° at 3 pm", series: [(String, Double)],
                      unit: String? = "°", target: Double? = nil, highlight: Int? = nil, title: String = "Temperature · today") -> ShowChartArgs {
        ShowChartArgs(chart_type: type, title: title, takeaway: takeaway,
                      series: series.map { LensChartPoint(label: $0.0, value: $0.1) }, unit: unit, target: target, highlight: highlight)
    }

    private func rejection(_ a: ShowChartArgs) -> LensChartRejection? {
        if case .failure(let r) = LensChartValidator.validate(a) { return r }
        return nil
    }

    private let trend: [(String, Double)] = [("9am", 11), ("12", 16), ("3pm", 19), ("9pm", 12)]

    // MARK: Reject list (CHART_SPEC §6)

    func testRejections() {
        XCTAssertEqual(rejection(args("pie", series: trend)), .unknownType)
        XCTAssertEqual(rejection(args(nil, series: trend)), .unknownType)
        XCTAssertEqual(rejection(args("trend", takeaway: "  ", series: trend)), .noTakeaway)
        XCTAssertEqual(rejection(args("trend", series: [("a", 1), ("b", 2)])), .tooFewPoints)
        XCTAssertEqual(rejection(args("trend", series: [("a", 1), ("b", .nan), ("c", 2)])), .nonFiniteValue)
        XCTAssertEqual(rejection(args("bar", series: [("a", 1), ("b", -2)])), .negativeBar)
        XCTAssertEqual(rejection(args("progress", series: [("Saved", 720)])), .noTarget)
        XCTAssertEqual(rejection(args("bar", series: [("a", 3), ("b", 3), ("c", 3)])), .flatSeries)
    }

    // MARK: Repair list

    func testRepairs() throws {
        let dup = try LensChartValidator.validate(args("bar", takeaway: "Best day Mon", series: [("Mon", 3), ("Mon", 5), ("", 4)],
                                                       unit: "")).get()
        XCTAssertEqual(dup.spec.series.map(\.label), ["Mon", "Mon2", "3"])
        let many = (0..<15).map { ("h\($0)", Double($0)) }
        let latest = try LensChartValidator.validate(args("trend", takeaway: "Rising", series: many)).get()
        XCTAssertEqual(latest.spec.series.count, 12)
        XCTAssertEqual(latest.spec.series.first?.label, "h3", "trend keeps the latest N")
        XCTAssertTrue(latest.trimmed.contains("series"))
        let bars = try LensChartValidator.validate(args("bar", takeaway: "x", series: (0..<7).map { ("b\($0)", Double($0 + 1)) })).get()
        XCTAssertEqual(bars.spec.series.first?.label, "b0", "bar keeps the first N")
        let hi = try LensChartValidator.validate(args("trend", series: trend, highlight: 40)).get()
        XCTAssertEqual(hi.spec.highlight, 3)
        XCTAssertTrue(hi.trimmed.contains("highlight"))
    }

    // MARK: Integration rules (CHART_SPEC §6 "add when integrating")

    func testTakeawayNumbersMustMatchTheSeries() throws {
        let ok = try LensChartValidator.validate(args("trend", series: trend)).get().spec
        XCTAssertTrue(LensChartTakeaway.numbersMatchSeries(ok), "19 is a value, 3 is in the label 3pm")
        var bad = ok
        bad.takeaway = "Peaks 21° at 3 pm"
        XCTAssertFalse(LensChartTakeaway.numbersMatchSeries(bad))
        let progress = try LensChartValidator.validate(args("progress", takeaway: "£280 to go", series: [("Saved", 720)],
                                                            unit: "£", target: 1000)).get().spec
        XCTAssertTrue(LensChartTakeaway.numbersMatchSeries(progress), "target − value")
        let spark = try LensChartValidator.validate(args("spark", takeaway: "down 8% on last week",
                                                         series: [("W1", 31), ("W2", 27), ("W3", 26), ("Now", 24)], unit: "£")).get().spec
        XCTAssertFalse(LensChartTakeaway.numbersMatchSeries(spark), "31 → 24 is −23 %, not 8 %")
        let spark2 = try LensChartValidator.validate(args("spark", takeaway: "down 8% on last week",
                                                          series: [("W1", 26), ("W2", 25), ("Now", 24)], unit: "£")).get().spec
        XCTAssertTrue(LensChartTakeaway.numbersMatchSeries(spark2))
        let k = try LensChartValidator.validate(args("bar", takeaway: "Thu best 11.3k", series: [("Mon", 6200), ("Thu", 11300)],
                                                     unit: "")).get().spec
        XCTAssertTrue(LensChartTakeaway.numbersMatchSeries(k), "11.3k matches 11,300")
    }

    func testArrowsBecomeWords() {
        XCTAssertEqual(LensChartTakeaway.rewriteArrows("↓8% on last week"), "down 8% on last week")
        XCTAssertEqual(LensChartTakeaway.rewriteArrows("Prices ↑ again"), "Prices up again")
    }

    func testCardValidatorSendsAValidChart() {
        let a = ShowCardArgs(kind: "chart", title: "Temperature · today", chartType: "trend", takeaway: "Peaks 19° at 3 pm",
                             series: trend.map { LensChartPoint(label: $0.0, value: $0.1) }, unit: "°")
        guard case .valid(let card) = CardValidator.validate(a, context: CardValidationContext()),
              case .chart(let spec) = card.content else { return XCTFail("chart refused") }
        XCTAssertEqual(card.kind, .chart)
        XCTAssertEqual(spec.highlight, 3)
        XCTAssertEqual(LensFrames.restingRail(for: card.content, hasSources: true), LensRail(.listening, primary: .done))
    }

    func testCardValidatorRefusesACaptionThatDisagreesWithItsChart() {
        let a = ShowCardArgs(kind: "chart", title: "Temperature", chartType: "trend", takeaway: "Peaks 25° at 3 pm",
                             series: trend.map { LensChartPoint(label: $0.0, value: $0.1) }, unit: "°")
        XCTAssertEqual(CardValidator.validate(a, context: CardValidationContext()), .notSent(.invalid))
    }

    func testCutNumberTakeawayFallsBackToTextWithTheTitleAsHero() {
        let a = ShowCardArgs(kind: "chart", title: "Temperature", chartType: "trend",
                             takeaway: "It will peak at about 19° around 3 pm today",
                             series: trend.map { LensChartPoint(label: $0.0, value: $0.1) }, unit: "°")
        guard case .valid(let card) = CardValidator.validate(a, context: CardValidationContext()),
              case .answer(let hero, let lines, _) = card.content else { return XCTFail("expected the text fallback") }
        XCTAssertEqual(hero, "Temperature")
        XCTAssertEqual(lines.first, "9am 11° → 9pm 12°")
        XCTAssertTrue(card.trimmed.contains("takeaway"))
    }

    func testFallbackContent() throws {
        let compare = try LensChartValidator.validate(args("compare", takeaway: "Aldi is cheapest",
                                                           series: [("Tesco", 1.85), ("Aldi", 1.29), ("Co-op", 1.95)],
                                                           unit: "£", highlight: 1, title: "Oat milk 1 L")).get().spec
        guard case .compare(let topic, let rows, let pick, _) = LensChartFallback.content(for: compare) else { return XCTFail() }
        XCTAssertEqual(topic, "Oat milk 1 L")
        XCTAssertEqual(rows.map(\.value), ["£1.85", "£1.29", "£1.95"])
        XCTAssertEqual(pick, 1)
        XCTAssertEqual(LensPlateLayout.lines(for: .chart(compare)), LensPlateLayout.lines(for: LensChartFallback.content(for: compare)))
    }

    // MARK: Frame fit and estimator (CHART_SPEC §2)

    func testFrameFit() {
        XCTAssertEqual(LensChartFrameFit.fit(lift: 0, noteRows: 0), .full)
        XCTAssertEqual(LensChartFrameFit.fit(lift: 48, noteRows: 0), .compact)
        XCTAssertEqual(LensChartFrameFit.fit(lift: 0, noteRows: 1), .compact)
        XCTAssertNil(LensChartFrameFit.fit(lift: 48, noteRows: 1))
    }

    func testEstimatorCountsBitmapPlusTakeaway() throws {
        let spec = try LensChartValidator.validate(args("trend", series: trend)).get().spec
        let frame = LensFrames.card(id: "c", .chart(spec), rail: LensRail(.listening, primary: .done))
        let e = HeightEstimator.estimate(frame)
        XCTAssertEqual(e.plateHeight, 184 + 6 + 48)
        XCTAssertTrue(e.meetsHardRule, "nothing above y = 240")
        var middle = frame
        middle.lift = 48
        XCTAssertEqual(HeightEstimator.chartSize(middle), .compact)
        XCTAssertTrue(HeightEstimator.estimate(middle).meetsHardRule)
        var stacked = frame
        stacked.stackedRail = true
        XCTAssertNil(HeightEstimator.chartSize(stacked), "a stacked rail gets the text fallback")
    }

    func testCodableRoundTripForHistory() throws {
        let spec = try LensChartValidator.validate(args("trend", series: trend)).get().spec
        let data = try JSONEncoder().encode(spec)
        XCTAssertEqual(try JSONDecoder().decode(LensChartSpec.self, from: data), spec)
    }

    /// Review fix: an extreme value/target ratio used to trap in `Int(Double)` (app crash).
    func testExtremeProgressRatioNeverTraps() throws {
        XCTAssertEqual(LensChartSpec.progressPercent(value: 1e19, target: 1), 9_999)
        XCTAssertEqual(LensChartSpec.progressPercent(value: 1e300, target: 1e-300), 9_999)
        XCTAssertEqual(LensChartSpec.progressPercent(value: 720, target: 1000), 72)
        XCTAssertEqual(LensChartSpec.progressPercent(value: 0, target: 1), 0)
        for (v, t) in [(1e19, 1.0), (1e300, 1e-300)] {
            let spec = try LensChartValidator.validate(args("progress", takeaway: "Way over", series: [("Saved", v)],
                                                            unit: "£", target: t)).get().spec
            _ = LensChartFallback.content(for: spec)   // must not crash
        }
    }
}
