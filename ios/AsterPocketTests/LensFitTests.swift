// STABILITY_SPEC §4 and §9 "LensFitTests" (Build A A17, package L): state words, button labels,
// the quiet icon, the conservative width table, phone-side ellipsis, calibration and the ruler.

import XCTest

final class LensFitTests: XCTestCase {
    private let table = LensWidthTable.conservative

    override func tearDown() {
        LensWidthTable.current = .conservative
        super.tearDown()
    }

    // MARK: Words and labels (§4.1, §4.3)

    func testStateWordsAtMostNineChars() {
        XCTAssertEqual(LensBudget.stateWord, 9)
        for w in StateWord.allCases { XCTAssertLessThanOrEqual(w.text.count, LensBudget.stateWord, w.text) }
        XCTAssertEqual(StateWord.hearing.text, "Hearing")
        XCTAssertEqual(StateWord.connecting.text, "Starting")
        XCTAssertEqual(StateWord.reconnecting.text, "Retrying")
    }

    func testButtonLabelsAtMostSevenChars() {
        XCTAssertEqual(LensBudget.button, 7)
        for a in LensAction.allCases { XCTAssertLessThanOrEqual(a.label.count, LensBudget.button, a.rawValue) }
        XCTAssertEqual(LensAction.tryAgain.label, "Retry")
        XCTAssertEqual(LensAction.retryMic.label, "Retry")
        XCTAssertEqual(LensAction.lastCard.label, "Again")
        XCTAssertEqual(LensAction.goQuiet.label, "Quiet")
        XCTAssertEqual(LensAction.endList.label, "End")
        XCTAssertEqual(LensAction.confirmSeen.label, "Seen")
    }

    func testQuietIsIconNotText() {
        let rail = LensRail(.listening, primary: .pause, quiet: true)
        XCTAssertEqual(LensWidthTable.lensWord(rail), "Listening", "the lens draws the word; quiet is the speakerOff icon")
        XCTAssertEqual(rail.label, "Listening · Quiet", "the phone label keeps Quiet")
        XCTAssertEqual(table.clusterWidth(rail) - table.clusterWidth(LensRail(.listening, primary: .pause)), table.quietGlyph,
                       accuracy: 1e-9)
    }

    // MARK: Width table (§4.4)

    func testSpecWidthsReproduce() {
        // The spec's §4.4 numbers (px after the 1.25 margin), to the pixel.
        func w(_ r: LensRail) -> Double { table.railWidth(r) * table.margin }
        XCTAssertEqual(w(LensRail(.listening, primary: .pause)), 510, accuracy: 1)
        XCTAssertEqual(w(LensRail(.speaking, primary: .stop)), 420, accuracy: 1)
        XCTAssertEqual(w(LensRail(.micOff, primary: .talk)), 396, accuracy: 1)
        XCTAssertEqual(w(LensRail(.hearing, primary: .pause)), 460, accuracy: 1)
        XCTAssertEqual(w(LensRail(.listening, primary: .pause, secondary: .goQuiet)), 703, accuracy: 1)
        // Patch M2 I-V5 (FIX_PLAN rank 22): the Sources button lost its globe glyph (was 768 px).
        XCTAssertEqual(w(LensRail(.listening, primary: .done, secondary: .sources)), 727.5, accuracy: 1)
        XCTAssertEqual(w(LensRail(.working, primary: .hide, secondary: .cancel)), 654, accuracy: 1)
    }

    /// Every rail the lens draws: a one-row rail must fit 552 px with the margin; any rail that does not
    /// fit stacks, and its button row alone must fit.
    func testEveryCatalogRailFitsOrStacksUnderConservativeTable() {
        var cache = RailWidthCache(widths: table)
        for rail in Self.catalogueRails() {
            let stacks = cache.needsStacking(rail)
            if !stacks {
                XCTAssertLessThanOrEqual(table.railWidth(rail) * table.margin, LensMetrics.railMaxWidth, RailWidthCache.key(rail))
            }
            XCTAssertLessThanOrEqual(table.buttonsRowWidth(rail) * table.margin, LensMetrics.railMaxWidth, RailWidthCache.key(rail))
        }
        // Spec §4.4: every one-button rail fits; every two-button rail stacks.
        XCTAssertFalse(cache.needsStacking(LensFrames.listeningRail))
        XCTAssertFalse(cache.needsStacking(LensFrames.speakingRail))
        XCTAssertTrue(cache.needsStacking(LensFrames.workingRail))
        XCTAssertTrue(cache.needsStacking(LensRail(.listening, primary: .notNow, secondary: .save)))
    }

    func testEveryButtonRowAloneFits() {
        for rail in Self.catalogueRails() {
            XCTAssertLessThanOrEqual(table.buttonsRowWidth(rail) * table.margin, LensMetrics.railMaxWidth)
        }
        // Choice buttons: two 7-character options without icons fit one row.
        let labels: [LensAction: String] = [.choiceA: "Abcdefg", .choiceB: "Abcdefg"]
        XCTAssertLessThanOrEqual(table.buttonsRowWidth(LensRail(.listening, primary: .choiceA, secondary: .choiceB), labels: labels)
                                 * table.margin, LensMetrics.railMaxWidth)
    }

    static func catalogueRails() -> [LensRail] {
        var rails: [LensRail] = [
            LensFrames.listeningRail, LensFrames.hearingRail, LensFrames.thinkingRail, LensFrames.speakingRail,
            LensFrames.pausedRail, LensFrames.reconnectingRail, LensFrames.offlineRail, LensFrames.workingRail,
            LensFrames.connectingRail, LensFrames.micLostRail, LensFrames.micOffStopRail, LensFrames.lookingRail,
            LensFrames.bannerMicOffRail, LensFrames.recordingRail, LensFrames.pausedRecordRail,
            LensFrames.standbyRail(lastCard: true), LensFrames.standbyRail(lastCard: false),
            LensRail(.listening, primary: .pause, secondary: .lastCard),
        ]
        for quiet in [false, true] {
            rails.append(LensFrames.listeningRail(quietToggle: true, quiet: quiet))
            rails.append(LensRail(.listening, primary: .pause, quiet: quiet))
        }
        let contents: [LensContent] = [
            .answer(hero: "x", lines: [], provenance: .sources("a.com", more: 0)), .figure(value: "1", caption: "c", provenance: .checked),
            .list(topic: "t", page: "1 / 2", items: ["a"]), .list(topic: "t", page: nil, items: ["a"]),
            .checklist(current: "a", next: nil, done: 0, total: 2), .step(n: 1, of: 2, item: StepItem(doText: "d", expect: nil)),
            .sources(domains: ["a.com"], checkedAt: "1"), .memory(header: .offer, fact: "f", meta: nil),
            .memory(header: .updateOffer, fact: "f", meta: nil), .memory(header: .saved, fact: "f", meta: nil),
            .memory(header: .recalled, fact: "f", meta: nil), .problem(glyph: .exclamationTriangle, fact: "f", wayOut: "w"),
            .fact(value: "1", label: "l", provenance: .sources("a", more: 0), image: nil),
        ]
        for c in contents {
            for word in [StateWord.listening, .micOff, .working, .connecting] {
                rails.append(LensFrames.restingRail(for: c, hasSources: true, word: word))
            }
        }
        return rails
    }

    // MARK: Ellipsis (§4.5)

    func testEllipsisCutsAtWordBoundaryWithU2026() {
        let out = table.ellipsized("Checking the cheapest trains to Leeds tomorrow", .body, in: LensWidthTable.noteWidth)
        XCTAssertNotNil(out)
        XCTAssertTrue(out!.hasSuffix("\u{2026}"))
        XCTAssertTrue("Checking the cheapest trains to Leeds tomorrow".hasPrefix(String(out!.dropLast())))
        XCTAssertTrue(table.fits(out!, .body, in: LensWidthTable.noteWidth))
        XCTAssertFalse(out!.dropLast().hasSuffix(" "))
    }

    func testValuesNeverEllipsized() {
        XCTAssertNil(table.ellipsized("£1,234,567.89 per year", .heading, in: 100, isValue: true))
        XCTAssertEqual(table.ellipsized("£4.50", .heading, in: 512, isValue: true), "£4.50")
    }

    func testNumericTokenNeverSplit() {
        let out = table.ellipsized("Trains at 07:40 09:10 11:00 and 13:30 tomorrow", .meta, in: 200)
        XCTAssertNotNil(out)
        for token in out!.replacingOccurrences(of: "\u{2026}", with: "").split(separator: " ") where token.contains(":") {
            XCTAssertEqual(token.count, 5, "a time is kept whole or dropped: \(token)")
        }
    }

    func testNotesFitMetaRowWithIcon() {
        let note = LensFrames.fittedNote(LensNote(.globeWesternHemisphere, "Result ready · the cheapest trains to Leeds tomorrow morning",
                                                  channel: .info))
        XCTAssertTrue(table.fits(note.text, .meta, in: LensWidthTable.noteWidth))
        XCTAssertTrue(note.text.hasSuffix("\u{2026}"))
        // A degraded / status note is never cut (privacy or mic fact, T8).
        let privacy = LensFrames.fittedNote(LensFrames.reconnectingNote(attempt: 3, of: 3))
        XCTAssertEqual(privacy.text, "Last try · audio stays on phone")
    }

    func testStackedStatusLineUsesWidthTable() {
        XCTAssertNil(LensPlateLayout.stackedStatusLine("Listening", note: "Phone mic", table: table),
                     "21 characters do not fit the conservative row: the note gets its own row")
        XCTAssertEqual(LensPlateLayout.stackedStatusLine("Mic off", note: "Paused", table: table), "Mic off · Paused")
        XCTAssertEqual(LensPlateLayout.stackedStatusLine("Listening", note: "Phone mic", table: .v0), "Listening · Phone mic")
    }

    func testHeightEstimatorUsesConservativeCpl() {
        LensWidthTable.current = .conservative
        XCTAssertEqual(LensRowStyle.body.cpl(withIcon: false), 20)
        XCTAssertEqual(LensRowStyle.hero.cpl(withIcon: false), 16)
        XCTAssertEqual(LensRowStyle.meta.cpl(withIcon: false), 27)
        let rows = HeightEstimator.plateRows(.answer(hero: "Hi", lines: ["abcdefghij abcdefghijklm"], provenance: nil))
        XCTAssertEqual(rows[1].lines, 2, "a 24-character body line counts as 2 lines")
        LensWidthTable.current = .v0
        XCTAssertEqual(LensRowStyle.body.cpl(withIcon: false), 26)
        XCTAssertEqual(LensRowStyle.body.cpl(withIcon: true), 24)
        XCTAssertEqual(LensRowStyle.hero.cpl(withIcon: false), 20)
        XCTAssertEqual(LensRowStyle.meta.cpl(withIcon: false), 34)
    }

    func testPlateLabelsEllipsizedValuesKept() {
        LensWidthTable.current = .conservative
        let c = LensContent.compare(topic: "Trains", rows: [CompareRow(label: "Leeds Central", value: "£32 · 2h05"),
                                                             CompareRow(label: "09:10", value: "£24")], pick: 0, provenance: nil)
        let layout = LensPlateLayout.layout(for: c)
        XCTAssertEqual(layout.lines[1].trailing?.text, "£32 · 2h05", "values are never cut")
        let memory = LensPlateLayout.layout(for: .memory(header: .offer, fact: String(repeating: "word ", count: 20), meta: nil))
        XCTAssertTrue(memory.cuts.isEmpty, "memory facts are never shortened by the generic fitter (T6)")
    }

    func testMemoryOfferCutFactKeepsFullTextOnPhoneAndNotNowPrimary() {
        LensWidthTable.current = .conservative
        let fact = "Sam's new flat is 4B on the second floor of the blue building by the station, buzzer 12"
        let frame = LensFrames.memoryOffer(id: "m_1", fact: fact)
        guard case .memory(_, let shown, let meta)? = frame.content else { return XCTFail() }
        XCTAssertTrue(shown.hasSuffix("\u{2026}"))
        XCTAssertEqual(meta, "Full text on phone")
        XCTAssertEqual(frame.rail?.primary, .notNow, "Not now stays the focused primary (T6)")
        var cache = RailWidthCache(widths: table)
        let fitted = HeightEstimator.fit(cache.apply(frame)).frame
        if case .memory(_, _, let m)? = fitted.content { XCTAssertNotNil(m) }
        XCTAssertTrue(fitted.stackedRail)
    }

    // MARK: Calibration (§4.6)

    func testCalibrationReplacesTableAndMargin() {
        let key = RailWidthCache.key(LensRail(.listening, primary: .done, secondary: .sources))
        let c = LensCalibration(headingCpl: 18, bodyCpl: 24, metaCpl: 30, railsWhole: [key: true], buttonMaxChars: 8,
                                measuredAt: "2026-10-02")
        let t = LensWidthTable.calibrated(c)
        XCTAssertEqual(t.margin, 1.10)
        XCTAssertEqual(t.bodyPx, 512.0 / 24, accuracy: 1e-9)
        XCTAssertEqual(t.cpl(.body, in: 512), Int((512.0 / (512.0 / 24 * 1.10)).rounded(.down)))
        XCTAssertEqual(t.measuredRails[key], 1)
        XCTAssertNotEqual(t.version, LensWidthTable.conservative.version)
        XCTAssertEqual(LensWidthTable.active(useConservative: true, calibration: nil), .conservative)
        XCTAssertEqual(LensWidthTable.active(useConservative: false, calibration: nil), .v0)
        XCTAssertEqual(LensWidthTable.active(useConservative: true, calibration: c), t)
    }

    func testRailCacheRedecidesAfterCalibration() {
        let rail = LensRail(.listening, primary: .done, secondary: .sources)
        var conservative = RailWidthCache(widths: .conservative)
        XCTAssertTrue(conservative.needsStacking(rail))
        let c = LensCalibration(headingCpl: 20, bodyCpl: 26, metaCpl: 34, railsWhole: [RailWidthCache.key(rail): true],
                                buttonMaxChars: 10, measuredAt: "2026-10-02")
        var calibrated = RailWidthCache(widths: .calibrated(c))
        XCTAssertFalse(calibrated.needsStacking(rail), "a rail shown whole on the ruler fits")
        XCTAssertNotEqual(conservative.version, calibrated.version)
    }

    // MARK: Ruler (§4.6)

    func testRulerPagesRenderAndFitCanvas() {
        for page in 1...LensRuler.pageCount {
            let f = LensRuler.frame(page: page)
            XCTAssertEqual(f.id, "dev:ruler:\(page)")
            XCTAssertEqual(LensRuler.page(of: f.id), page)
            XCTAssertEqual(f.rail?.primary, .done)
            XCTAssertFalse(LensRuler.rows(page: page).isEmpty)
            XCTAssertGreaterThanOrEqual(LensRuler.estimatedTop(page: page), LensMetrics.rootTop, "page \(page) fits the canvas")
        }
        XCTAssertNil(LensRuler.page(of: "dev:ruler:9"))
        XCTAssertEqual(LensRuler.headingDigits.count, 29)
        XCTAssertEqual(LensRuler.bodyDigits.count, 33)
        XCTAssertEqual(LensRuler.metaDigits.count, 40)
        XCTAssertEqual(LensRuler.rails.count, 7)
    }
}
