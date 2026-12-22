// Lens design system tests (P1): LensText, HeightEstimator, CardValidator, ArithmeticCheck,
// LensFrames and RailWidthCache, against LENS_EXPERIENCE.md §2.4, §3.4, §5, §8.1, §8.3.
//
// Hostless and pure: these check the phone-side arithmetic of the layout, never the glasses.
// Every pixel constant is v0 [HW H1]; passing here proves nothing about what the lens shows.

import XCTest

final class LensTextP1Tests: XCTestCase {
    func testCleanStripsMarkdownEmojiQuotesAndTrailingPeriod() {
        XCTAssertEqual(LensText.clean("**Rain** from 3 pm 🌧️."), "Rain from 3 pm")
        XCTAssertEqual(LensText.clean("\"Sam's flat is 4B\""), "Sam's flat is 4B")
        XCTAssertEqual(LensText.clean("  `Locker`   214  "), "Locker 214")
        XCTAssertEqual(LensText.clean("[Leeds trains](https://x.y/z)"), "Leeds trains")
        XCTAssertEqual(LensText.clean("# Heading"), "Heading")
    }

    func testFitCutsAtWordBoundaryWithEllipsis() throws {
        let r = try XCTUnwrap(LensText.fit("Dry until then and cloudy later", limit: 20))
        XCTAssertEqual(r.text, "Dry until then and…")
        XCTAssertTrue(r.didCut)
        XCTAssertLessThanOrEqual(LensText.visibleLength(r.text), 20)
        let same = try XCTUnwrap(LensText.fit("Rain from 3 pm", limit: 20))
        XCTAssertEqual(same.text, "Rain from 3 pm")
        XCTAssertFalse(same.didCut)
    }

    func testFitNeverCutsOrLosesAProtectedToken() {
        // The time would be lost past the cut: drop the line (nil), never "Trains from 09:10…".
        XCTAssertNil(LensText.fit("Trains from 09:10 to 11:00", limit: 20))
        // A number glued to its unit is not split ("3…" without "pm").
        XCTAssertNil(LensText.fit("Rain from 3 pm", limit: 13))
        // A single over-long code is never cut mid-token.
        XCTAssertNil(LensText.fit("ABCD-1234-EFGH-5678", limit: 10))
        // A non-protected over-long word is cut with an ellipsis.
        XCTAssertEqual(LensText.fit("Supercalifragilistic", limit: 10)?.text, "Supercali…")
    }

    func testStripDomains() {
        let a = LensText.stripDomains("Rain from 3 pm via metoffice.gov.uk")
        XCTAssertTrue(a.removed)
        XCTAssertEqual(a.text, "Rain from 3 pm")
        let b = LensText.stripDomains("See https://www.bbc.co.uk/news/123")
        XCTAssertTrue(b.removed)
        XCTAssertEqual(b.text, "")
        let c = LensText.stripDomains("£24 · 2h10")
        XCTAssertFalse(c.removed)
        XCTAssertEqual(c.text, "£24 · 2h10")
    }

    func testRegistrableDomain() {
        XCTAssertEqual(LensText.registrableDomain("www.bbc.co.uk"), "bbc.co.uk")
        XCTAssertEqual(LensText.registrableDomain("https://news.example.com/a?b=c"), "example.com")
        XCTAssertEqual(LensText.registrableDomain("lner.co.uk"), "lner.co.uk")
        XCTAssertEqual(LensText.registrableDomain("shop.abc.com.au"), "abc.com.au")
        XCTAssertEqual(LensText.registrableDomain("metoffice.gov.uk"), "metoffice.gov.uk")
    }

    func testVisibleLengthCountsWideGlyphsTwice() {
        XCTAssertEqual(LensText.visibleLength("abc"), 3)
        XCTAssertEqual(LensText.visibleLength("東京"), 4)
        XCTAssertEqual(LensText.visibleLength("…"), 1)
    }
}

final class HeightEstimatorP1Tests: XCTestCase {

    // Build A (package L): these pin the LENS_EXPERIENCE §2.4 table, which is computed at the v0
    // characters per line. The app uses the conservative width table (LensFitTests covers it).
    override func setUp() {
        super.setUp()
        LensWidthTable.current = .v0
    }

    override func tearDown() {
        LensWidthTable.current = .conservative
        super.tearDown()
    }

   private let rail = LensRail(.listening, primary: .done)

    private func top(_ c: LensContent, note: LensNote? = nil, lift: Double = 0) -> Double {
        HeightEstimator.estimate(LensFrames.card(id: "t", c, rail: rail, note: note, lift: lift)).top
    }

    /// §2.4 table, v0 constants, no note row, lift 0 (±2 px).
    func testEstimatedTopsMatchSpecTable() {
        XCTAssertEqual(top(.answer(hero: "Rain from 3 pm", lines: ["Dry until then · 14°"], provenance: .sources("metoffice.gov.uk", more: 2))), 318, accuracy: 2)
        XCTAssertEqual(top(.figure(value: "£32.40 each", caption: "£86.40 + 12.5% ÷ 3", provenance: .checked)), 318, accuracy: 2)
        let rows = [CompareRow(label: "07:40", value: "£32 · 2h05"), CompareRow(label: "09:10", value: "£24 · 2h10"),
                    CompareRow(label: "11:00", value: "£29 · 2h40")]
        XCTAssertEqual(top(.compare(topic: "Trains to Leeds · Tue", rows: rows, pick: 1, provenance: nil)), 280, accuracy: 2)
        XCTAssertEqual(top(.sources(domains: ["nationalrail.co.uk", "lner.co.uk", "bbc.co.uk"], checkedAt: "14:02")), 280, accuracy: 2)
        XCTAssertEqual(top(.memory(header: .saved, fact: "Locker 214, 2nd floor", meta: "Undo for 8 s")), 334, accuracy: 2)
        let threeLine = "Sam's flat is 4B, the buzzer is broken so knock twice, bins out on Tue"
        XCTAssertEqual(HeightEstimator.lines(threeLine, cpl: 26), 3)
        XCTAssertEqual(top(.memory(header: .saved, fact: threeLine, meta: "Undo for 8 s")), 254, accuracy: 2)
        XCTAssertEqual(top(.checklist(current: "Rail card", next: "Umbrella", done: 2, total: 5)), 318, accuracy: 2)
        XCTAssertEqual(HeightEstimator.lines("Hold reset for ten seconds", cpl: 20), 2)
        let twoLineDo = StepItem(doText: "Hold reset for ten seconds", expect: "Light blinks blue")
        XCTAssertEqual(top(.step(n: 2, of: 5, item: twoLineDo)), 270, accuracy: 2)
        // The spec table says ≈310 after dropping expect; its own formula gives 316 (the gap above
        // the expect row is 6 px). Pinned to the formula.
        XCTAssertEqual(top(.step(n: 2, of: 5, item: StepItem(doText: twoLineDo.doText, expect: nil))), 316, accuracy: 2)
    }

    func testNoteRowAndLiftAndStackedRail() {
        let answer = LensContent.answer(hero: "Rain from 3 pm", lines: ["Dry until then · 14°"], provenance: nil)
        let base = top(answer)
        XCTAssertEqual(top(answer, note: LensFrames.routeNote("Phone mic")), base - 42, accuracy: 0.01)
        XCTAssertEqual(top(answer, lift: 48), base - 48, accuracy: 0.01)
        var stacked = LensFrames.card(id: "s", answer, rail: rail)
        stacked.stackedRail = true
        // Build A: the stacked cluster is one body line plus a gap (50 px), not a second rail (80 px).
        XCTAssertEqual(HeightEstimator.estimate(stacked).top, base - 50, accuracy: 0.01)
        // A status note shares the stacked cluster's line: no extra row.
        stacked.note = LensFrames.routeNote("Phone mic")
        XCTAssertEqual(HeightEstimator.estimate(stacked).top, base - 50, accuracy: 0.01)
        // Rail-only state frame: 600 − 28 − 80.
        XCTAssertEqual(HeightEstimator.estimate(LensFrames.listening()).top, 492, accuracy: 0.01)
    }

    func testCompareAtMiddleDropsToTwoRowsKeepingThePick() {
        let rows = [CompareRow(label: "07:40", value: "£32 · 2h05"), CompareRow(label: "09:10", value: "£24 · 2h10"),
                    CompareRow(label: "11:00", value: "£29 · 2h40")]
        let frame = LensFrames.card(id: "c", .compare(topic: "Trains to Leeds", rows: rows, pick: 2, provenance: nil), rail: rail, lift: 48)
        XCTAssertFalse(HeightEstimator.estimate(frame).meetsHardRule)   // ≈232
        let fit = HeightEstimator.fit(frame)
        XCTAssertTrue(HeightEstimator.estimate(fit.frame).meetsHardRule) // ≈278
        XCTAssertEqual(fit.dropped, ["rows[1]"])
        guard case .compare(_, let kept, let pick, _)? = fit.frame.content else { return XCTFail() }
        XCTAssertEqual(kept.count, 2)
        XCTAssertEqual(pick.map { kept[$0].label }, "11:00", "the recommended row is never the one dropped")
    }

    func testStatusNoteDropsFirstOnACardAndDegradedNeverDrops() {
        let answer = LensContent.answer(hero: "Rain from 3 pm", lines: ["Dry until then · 14°"], provenance: .estimate)
        let withRoute = LensFrames.card(id: "a", answer, rail: rail, note: LensFrames.routeNote("Phone mic"))
        let fit = HeightEstimator.fit(withRoute)
        XCTAssertEqual(fit.dropped, ["note"])
        XCTAssertNil(fit.frame.note)
        let degraded = LensFrames.card(id: "a", answer, rail: rail, note: LensNote(.exclamationCircle, "Mic lost", channel: .degraded))
        let fit2 = HeightEstimator.fit(degraded)
        XCTAssertNotNil(fit2.frame.note)
        XCTAssertFalse(fit2.dropped.contains("note"))
    }

    func testMemoryDisclosureIsNeverDropped() {
        let c = LensContent.answer(hero: "Flat 4B", lines: ["Buzzer broken", "Knock twice"], provenance: .memory("24 Sep"))
        let frame = LensFrames.card(id: "m", c, rail: rail, note: LensFrames.routeNote("Phone mic"), lift: 48)
        let fit = HeightEstimator.fit(frame)
        XCTAssertFalse(fit.dropped.contains("provenance"))
        guard case .answer(_, _, let prov)? = fit.frame.content else { return XCTFail() }
        XCTAssertEqual(prov?.isMemoryDisclosure, true)
    }

    func testLongMemoryFactShowsTwoLinesAndFullTextOnPhone() {
        let fact = "Sam's flat is 4B, the buzzer is broken so knock twice, bins out on Tue"
        let frame = LensFrames.card(id: "m", .memory(header: .saved, fact: fact, meta: "Undo for 8 s"), rail: rail,
                                    note: LensNote(.exclamationCircle, "Mic lost", channel: .degraded), lift: 48)
        let fit = HeightEstimator.fit(frame)
        XCTAssertEqual(fit.dropped, ["fact"])
        guard case .memory(_, let shown, let meta)? = fit.frame.content else { return XCTFail() }
        XCTAssertLessThanOrEqual(HeightEstimator.lines(shown, cpl: LensBudget.line), 2)
        XCTAssertTrue(shown.hasSuffix("…"))
        XCTAssertEqual(meta, "Undo for 8 s · Full text on phone")
    }
}

final class CardValidatorP1Tests: XCTestCase {
    private func valid(_ outcome: CardValidationOutcome, file: StaticString = #filePath, line: UInt = #line) -> ValidatedCard? {
        guard case .valid(let card) = outcome else { XCTFail("expected valid, got \(outcome)", file: file, line: line); return nil }
        return card
    }

    private var context: CardValidationContext {
        var c = CardValidationContext()
        c.locale = Locale(identifier: "en_GB")
        c.timeZone = TimeZone(identifier: "UTC")!
        c.sources = [
            SearchSourceRef(id: "s1", title: "Met Office", url: "https://www.metoffice.gov.uk/weather", domain: "www.metoffice.gov.uk"),
            SearchSourceRef(id: "s2", title: "BBC", url: "https://www.bbc.co.uk/weather", domain: "bbc.co.uk"),
        ]
        c.sourcesCheckedAt = Date(timeIntervalSince1970: 1_727_791_320) // 2024-10-01 14:02 UTC
        c.memory = [MemoryItem(id: "m_17", fact: "Sam's flat is 4B", savedAt: Date(timeIntervalSince1970: 1_727_136_000))]
        c.injectedMemoryIds = ["m_17"]
        return c
    }

    func testUnknownKindIsInvalid() {
        XCTAssertEqual(CardValidator.validate(ShowCardArgs(kind: "poster", title: "x"), context: context), .notSent(.invalid))
    }

    func testAnswerWithSourcesGetsAppBuiltProvenance() throws {
        let args = ShowCardArgs(kind: "answer", title: "Rain from 3 pm", lines: ["Dry until then · 14°"], sourceIds: ["s1", "s2", "zz"])
        let card = try XCTUnwrap(valid(CardValidator.validate(args, context: context)))
        XCTAssertEqual(card.content, .answer(hero: "Rain from 3 pm", lines: ["Dry until then · 14°"],
                                             provenance: .sources("metoffice.gov.uk", more: 1)))
        XCTAssertLessThanOrEqual(card.visibleCharacters, LensBudget.card)
    }

    func testModelTypedDomainsAreStripped() throws {
        let args = ShowCardArgs(kind: "answer", title: "Rain from 3 pm", lines: ["per metoffice.gov.uk", "Dry until then"])
        let card = try XCTUnwrap(valid(CardValidator.validate(args, context: context)))
        XCTAssertTrue(card.sourceTextRemoved)
        XCTAssertTrue(card.trimmed.contains("lines[0]"))
        guard case .answer(_, let lines, _) = card.content else { return XCTFail() }
        XCTAssertEqual(lines, ["Dry until then"])
    }

    func testCompareWithOneRowDowngradesToAnswer() throws {
        let args = ShowCardArgs(kind: "compare", title: "Trains", rows: [CompareRow(label: "09:10", value: "£24")])
        let card = try XCTUnwrap(valid(CardValidator.validate(args, context: context)))
        XCTAssertEqual(card.kind, .answer)
    }

    func testCompareRowsHeldToBudgetsAndPickRemapped() throws {
        let args = ShowCardArgs(kind: "compare", title: "Trains to Leeds", rows: [
            CompareRow(label: "07:40", value: "£32 · 2h05"),
            CompareRow(label: "bbc.co.uk", value: "£1"),           // label emptied by the domain strip
            CompareRow(label: "11:00", value: "£29 · 2h40"),
        ], pick: 2)
        let card = try XCTUnwrap(valid(CardValidator.validate(args, context: context)))
        guard case .compare(_, let rows, let pick, _) = card.content else { return XCTFail() }
        XCTAssertEqual(rows.map(\.label), ["07:40", "11:00"])
        XCTAssertEqual(pick, 1)
        for r in rows {
            XCTAssertLessThanOrEqual(r.label.count, LensBudget.rowLabel)
            XCTAssertLessThanOrEqual(r.label.count + r.value.count, LensBudget.rowTotal)
        }
    }

    func testListPagesOfThreeUpToSeven() throws {
        let args = ShowCardArgs(kind: "list", title: "Shopping", items: ["Milk", "Eggs", "Basil", "Bread", "Rice", "Tea", "Oats", "Jam"])
        let card = try XCTUnwrap(valid(CardValidator.validate(args, context: context)))
        XCTAssertEqual(card.pages.count, 3)
        XCTAssertEqual(card.content, .list(topic: "Shopping", page: "1 / 3", items: ["Milk", "Eggs", "Basil"]))
        XCTAssertTrue(card.trimmed.contains("items[7]"))
        XCTAssertEqual(LensFrames.restingRail(for: card.pages[0], hasSources: false).primary, .more)
        XCTAssertEqual(LensFrames.restingRail(for: card.pages[2], hasSources: false).primary, .done)
    }

    func testChecklistAndStepsArePaged() throws {
        let cl = try XCTUnwrap(valid(CardValidator.validate(
            ShowCardArgs(kind: "checklist", title: "Packing", items: ["Rail card", "Umbrella", "Charger"]), context: context)))
        XCTAssertEqual(cl.pages.count, 3)
        XCTAssertEqual(cl.content, .checklist(current: "Rail card", next: "Umbrella", done: 0, total: 3))
        let st = try XCTUnwrap(valid(CardValidator.validate(
            ShowCardArgs(kind: "steps", title: "Reset", steps: [.init(do: "Unplug the router"), .init(do: "Hold reset 10 s", expect: "Light blinks blue")]),
            context: context)))
        XCTAssertEqual(st.pages.count, 2)
        XCTAssertEqual(st.pages[1], .step(n: 2, of: 2, item: StepItem(doText: "Hold reset 10 s", expect: "Light blinks blue")))
        // `do` is held to 2 heading lines by word wrap, not only by character count.
        let wrapped = try XCTUnwrap(valid(CardValidator.validate(
            ShowCardArgs(kind: "steps", title: "Reset", steps: [.init(do: "Unscrew the backplate carefully first"), .init(do: "Wait")]),
            context: context)))
        guard case .step(_, _, let item) = wrapped.content else { return XCTFail() }
        XCTAssertLessThanOrEqual(HeightEstimator.lines(item.doText, cpl: LensBudget.title), 2)
        XCTAssertTrue(wrapped.trimmed.contains("steps[0].do"))
        let one = try XCTUnwrap(valid(CardValidator.validate(
            ShowCardArgs(kind: "steps", title: "Reset", steps: [.init(do: "Unplug it")]), context: context)))
        XCTAssertEqual(one.kind, .answer)
    }

    func testFigureIsCheckedOnThePhone() throws {
        let ok = try XCTUnwrap(valid(CardValidator.validate(
            ShowCardArgs(kind: "figure", title: "£32.40 each", lines: ["Split 3 ways"], expression: "86.40*1.125/3"), context: context)))
        XCTAssertEqual(ok.content, .figure(value: "£32.40 each", caption: "Split 3 ways", provenance: .checked))
        XCTAssertNil(ok.correctedHero)

        let wrong = try XCTUnwrap(valid(CardValidator.validate(
            ShowCardArgs(kind: "figure", title: "£30.00 each", lines: ["Split 3 ways"], expression: "86.40 × 1.125 ÷ 3"), context: context)))
        XCTAssertEqual(wrong.correctedHero, "£32.40 each")
        guard case .figure(let value, _, _) = wrong.content else { return XCTFail() }
        XCTAssertEqual(value, "£32.40 each")

        let estimate = try XCTUnwrap(valid(CardValidator.validate(
            ShowCardArgs(kind: "figure", title: "About 40 km", lines: ["Leeds to York"]), context: context)))
        XCTAssertEqual(estimate.content, .figure(value: "About 40 km", caption: "Leeds to York", provenance: .estimate))
    }

    func testSourcesAndMemoryAreResolvedByTheApp() throws {
        let src = try XCTUnwrap(valid(CardValidator.validate(ShowCardArgs(kind: "sources", title: "Sources", sourceIds: ["s1", "s2"]), context: context)))
        XCTAssertEqual(src.content, .sources(domains: ["metoffice.gov.uk", "bbc.co.uk"], checkedAt: "14:02"))
        XCTAssertEqual(CardValidator.validate(ShowCardArgs(kind: "sources", title: "Sources", sourceIds: ["nope"]), context: context),
                       .notSent(.invalid))

        // Kind memory renders the STORE text, never model text (T6).
        let mem = try XCTUnwrap(valid(CardValidator.validate(
            ShowCardArgs(kind: "memory", title: "Sam is in flat 9Z", memoryIds: ["m_17"]), context: context)))
        guard case .memory(let header, let fact, let meta) = mem.content else { return XCTFail() }
        XCTAssertEqual(header, .recalled)
        XCTAssertEqual(fact, "Sam's flat is 4B")
        // Month abbreviation follows the locale ("24 Sep" / "24 Sept").
        XCTAssertEqual(meta, LensFrames.savedLabel(context.memory[0].savedAt, locale: context.locale, timeZone: context.timeZone))
        XCTAssertTrue(meta?.hasPrefix("Saved 24 Sep") == true)
    }

    func testMemoryDisclosureFromIdsOrOverlap() throws {
        let byOverlap = try XCTUnwrap(valid(CardValidator.validate(
            ShowCardArgs(kind: "answer", title: "Flat 4B", lines: ["Sam's flat"]), context: context)))
        guard case .answer(_, _, let prov) = byOverlap.content else { return XCTFail() }
        XCTAssertEqual(prov?.isMemoryDisclosure, true)
        XCTAssertTrue(prov?.text.hasPrefix("From your note") == true)

        let unrelated = try XCTUnwrap(valid(CardValidator.validate(
            ShowCardArgs(kind: "answer", title: "Rain from 3 pm"), context: context)))
        guard case .answer(_, _, let none) = unrelated.content else { return XCTFail() }
        XCTAssertNil(none)
    }

    func testDuplicateWithinFiveSeconds() throws {
        let args = ShowCardArgs(kind: "answer", title: "Rain from 3 pm")
        var ctx = context
        let first = try XCTUnwrap(valid(CardValidator.validate(args, context: ctx)))
        ctx.currentCardSignature = first.signature
        ctx.currentCardSentAt = 100
        ctx.now = 103
        XCTAssertEqual(CardValidator.validate(args, context: ctx), .notSent(.duplicate))
        ctx.now = 106
        XCTAssertNotNil(valid(CardValidator.validate(args, context: ctx)))
    }

    func testWholeCardStaysWithin110Characters() throws {
        let args = ShowCardArgs(kind: "answer", title: "Platform 4 at 09:10",
                                lines: ["Change at York for Leeds", "Seat reservations in B"], sourceIds: ["s1", "s2"])
        let card = try XCTUnwrap(valid(CardValidator.validate(args, context: context)))
        XCTAssertLessThanOrEqual(CardValidator.visibleCharacters(card.content), LensBudget.card)
    }
}

final class ArithmeticCheckP1Tests: XCTestCase {
    func testEvaluateBoundedGrammar() {
        XCTAssertEqual(ArithmeticCheck.evaluate("86.40*1.125/3"), Decimal(string: "32.4"))
        XCTAssertEqual(ArithmeticCheck.evaluate("(2 + 3) × 4 − 1"), 19)
        XCTAssertEqual(ArithmeticCheck.evaluate("-3+5"), 2)
        XCTAssertNil(ArithmeticCheck.evaluate("86.40 + 12.5%"))
        XCTAssertNil(ArithmeticCheck.evaluate("sqrt(4)"))
        XCTAssertNil(ArithmeticCheck.evaluate("1/0"))
        XCTAssertNil(ArithmeticCheck.evaluate("(1+2"))
        XCTAssertNil(ArithmeticCheck.evaluate(String(repeating: "1+", count: 20) + "1"))
        XCTAssertNil(ArithmeticCheck.evaluate(String(repeating: "(", count: 12) + "1" + String(repeating: ")", count: 12)))
    }

    func testFormat() {
        let gb = Locale(identifier: "en_GB")
        XCTAssertEqual(ArithmeticCheck.format(Decimal(string: "32.4")!, like: "£32 each", locale: gb), "£32.40")
        XCTAssertEqual(ArithmeticCheck.format(414, like: "414", locale: gb), "414")
        XCTAssertEqual(ArithmeticCheck.format(Decimal(10) / Decimal(3), like: "3.3", locale: gb), "3.33")
        XCTAssertEqual(ArithmeticCheck.format(Decimal(10) / Decimal(3), like: "3.33333", locale: gb), "3.33333")
        XCTAssertEqual(ArithmeticCheck.format(Decimal(string: "0.125")!, like: "0.1", locale: gb), "0.125")
    }
}

final class LensFramesP1Tests: XCTestCase {

    // Build A (package L): these pin the LENS_EXPERIENCE §2.4 table, which is computed at the v0
    // characters per line. The app uses the conservative width table (LensFitTests covers it).
    override func setUp() {
        super.setUp()
        LensWidthTable.current = .v0
    }

    override func tearDown() {
        LensWidthTable.current = .conservative
        super.tearDown()
    }

   func testFrameClasses() {
        XCTAssertEqual(LensFrames.listening().cls, .micTruth)
        XCTAssertEqual(LensFrames.hearing().cls, .cosmetic)
        XCTAssertEqual(LensFrames.thinking().cls, .cosmetic)
        XCTAssertEqual(LensFrames.speaking().cls, .micTruth)
        XCTAssertEqual(LensFrames.paused().cls, .micTruth)
        XCTAssertEqual(LensFrames.offline().cls, .micTruth)
        XCTAssertEqual(LensFrames.micLost().cls, .micTruth)
        XCTAssertEqual(LensFrames.answer(id: "a", hero: "x").cls, .content)
        XCTAssertEqual(LensFrames.searchFailed().cls, .content)
    }

    func testRestingRailsFollowThePinchTable() {
        XCTAssertEqual(LensFrames.restingRail(for: .answer(hero: "x", lines: [], provenance: nil), hasSources: true),
                       LensRail(.listening, primary: .done, secondary: .sources))
        XCTAssertEqual(LensFrames.restingRail(for: .answer(hero: "x", lines: [], provenance: nil), hasSources: false).secondary, nil)
        XCTAssertEqual(LensFrames.memoryOffer(id: "o", fact: "x").rail, LensRail(.listening, primary: .notNow, secondary: .save))
        XCTAssertEqual(LensFrames.memorySaved(id: "s", fact: "x", undoSeconds: 8).rail?.secondary, .undo)
        XCTAssertEqual(LensFrames.memoryRecalled(id: "r", fact: "x", savedLabel: "Saved earlier").rail?.secondary, .forget)
        XCTAssertEqual(LensFrames.step(id: "s", n: 2, of: 5, doText: "x", expect: nil).rail, LensRail(.listening, primary: .next, secondary: .done))
        XCTAssertEqual(LensFrames.step(id: "s", n: 5, of: 5, doText: "x", expect: nil).rail, LensRail(.listening, primary: .done))
        XCTAssertEqual(LensFrames.checklist(id: "c", current: "x", next: nil, done: 0, total: 2).rail,
                       LensRail(.listening, primary: .gotIt, secondary: .endList))
        XCTAssertEqual(LensFrames.working(id: "w", text: "Checking train times").rail, LensRail(.working, primary: .hide, secondary: .cancel))
    }

    func testEveryNoteAndChipFitsTheMetaBudget() {
        XCTAssertEqual(LensFrames.resumedChip(topic: "Trains to Leeds").text, "Continuing", "M4 review fix: no raw topic")
        XCTAssertLessThanOrEqual(LensText.visibleLength(LensFrames.resumedChip(topic: "Cheapest return trains to Leeds on Friday").text), LensBudget.meta)
        XCTAssertLessThanOrEqual(LensText.visibleLength(LensFrames.resultReadyNote(topic: "Cheapest return trains to Leeds").text), LensBudget.meta)
        XCTAssertEqual(LensFrames.memorySaved(id: "s", fact: "Locker 214, 2nd floor", undoSeconds: 15).content,
                       .memory(header: .saved, fact: "Locker 214, 2nd floor", meta: "Undo for 15 s"))
    }

    func testLongMemoryFactOnLensSaysFullTextOnPhone() {
        let fact = String(repeating: "word ", count: 30)
        guard case .memory(_, let shown, let meta)? = LensFrames.memoryRecalled(id: "r", fact: fact, savedLabel: "Saved 24 Sep").content else {
            return XCTFail()
        }
        XCTAssertLessThanOrEqual(LensText.visibleLength(shown), LensBudget.fact)
        XCTAssertEqual(meta, "Saved 24 Sep · Full text on phone")
    }

    func testSpecCatalogueFitsTheHardRuleAndHasOnePrimary() {
        #if DEBUG
        let frames = LensFrames.specCatalogue()
        XCTAssertGreaterThanOrEqual(frames.count, 25)
        for f in frames {
            XCTAssertTrue(HeightEstimator.estimate(f).meetsHardRule, "\(f.id) breaks top >= 240")
            XCTAssertLessThanOrEqual(f.buttonCount, LensBudget.maxButtons)
            if let r = f.rail { XCTAssertNotEqual(r.primary, r.secondary) }
            if let n = f.note { XCTAssertLessThanOrEqual(LensText.visibleLength(n.text), LensBudget.meta, f.id) }
        }
        #endif
    }

    func testRailWidthDecisionIsStable() {
        var cache = RailWidthCache(widths: .conservative)
        let rail = LensRail(.listening, primary: .gotIt, secondary: .endList)
        let first = cache.needsStacking(rail)
        XCTAssertTrue(first, "conservative table (STABILITY_SPEC §4.4): every two-button rail stacks [HW H1]")
        // A later measurement does not flip a decision already made.
        cache.table.measured[RailWidthCache.key(rail)] = 400
        XCTAssertEqual(cache.needsStacking(rail), first)
        var fresh = RailWidthCache(table: cache.table)
        XCTAssertFalse(fresh.needsStacking(rail), "a measured width decides a fresh cache")
        fresh = RailWidthCache(widths: .conservative)
        XCTAssertTrue(fresh.needsStacking(rail))
        XCTAssertTrue(fresh.apply(LensFrames.checklist(id: "c", current: "x", next: nil, done: 0, total: 2)).stackedRail)
    }
}
