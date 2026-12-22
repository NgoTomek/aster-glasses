// Spec-driven tests for the P1 lens design system (LENS_EXPERIENCE.md §2.2-§2.4, §3.2,
// §3.4, §5, §8.1, §8.3). Owner: P6.
//
// Written from the spec, not from the implementation: a test that fails against a P1
// stub is expected until P1 lands. Every pixel and cpl constant is a v0 proxy [HW H1];
// these tests check the arithmetic and the rules, never what the glasses show.

import XCTest

final class SpecLensTextTests: XCTestCase {
    func testCleanStripsMarkdownEmojiQuotesAndTrailingPeriod() {
        XCTAssertEqual(LensText.clean("**Rain** from 3 pm."), "Rain from 3 pm")
        XCTAssertEqual(LensText.clean("  Dry   until\n then  "), "Dry until then")
        XCTAssertEqual(LensText.clean("\"Platform 4\""), "Platform 4")
        XCTAssertEqual(LensText.clean("Sunny ☀️ all day"), "Sunny all day")
        XCTAssertEqual(LensText.clean("# Heading"), "Heading")
        XCTAssertEqual(LensText.clean("`code` A12"), "code A12")
        // A decimal point inside a number is not a trailing period.
        XCTAssertEqual(LensText.clean("£32.40"), "£32.40")
    }

    func testFitCutsAtAWordBoundaryWithOneCharacterEllipsis() throws {
        let fitted = try XCTUnwrap(LensText.fit("Dry until then and cloudy later", limit: 20))
        XCTAssertTrue(fitted.didCut)
        XCTAssertTrue(fitted.text.hasSuffix(LensText.ellipsis))
        XCTAssertLessThanOrEqual(LensText.visibleLength(fitted.text), 20, "… counts as 1 character")
        let kept = String(fitted.text.dropLast())
        XCTAssertTrue("Dry until then and cloudy later".hasPrefix(kept))
        XCTAssertFalse(kept.hasSuffix(" "))
        // The cut lands on a word boundary: the next original character is a space.
        let next = "Dry until then and cloudy later".dropFirst(kept.count).first
        XCTAssertEqual(next, " ")
    }

    func testFitLeavesShortTextAlone() throws {
        let fitted = try XCTUnwrap(LensText.fit("Rain from 3 pm", limit: 20))
        XCTAssertEqual(fitted.text, "Rain from 3 pm")
        XCTAssertFalse(fitted.didCut)
    }

    func testFitNeverCutsANumberCodeOrAmountMidToken() {
        // A protected token longer than the limit cannot be cut at a word boundary: drop the line.
        XCTAssertNil(LensText.fit("0123456789012345", limit: 10))
        XCTAssertNil(LensText.fit("£1234567890.99", limit: 8))
        XCTAssertNil(LensText.fit("RX9-4471-2208-AB", limit: 12))
    }

    func testProtectedTokens() {
        for token in ["09:10", "£32.40", "4B", "A12", "3", "14°", "2h05"] {
            XCTAssertTrue(LensText.isProtectedToken(Substring(token)), token)
        }
        for token in ["Rain", "from", "Leeds"] {
            XCTAssertFalse(LensText.isProtectedToken(Substring(token)), token)
        }
    }

    func testStripDomainsRemovesDomainsAndURLsOnly() {
        let a = LensText.stripDomains("See metoffice.gov.uk for rain")
        XCTAssertTrue(a.removed)
        XCTAssertFalse(a.text.contains("metoffice"))
        let b = LensText.stripDomains("https://www.bbc.co.uk/news/123 says so")
        XCTAssertTrue(b.removed)
        XCTAssertFalse(b.text.lowercased().contains("bbc"))
        XCTAssertFalse(b.text.contains("http"))
        let c = LensText.stripDomains("BOOKING.COM has rooms")
        XCTAssertTrue(c.removed, "the pattern is case-insensitive (§8.3 /i)")
        for clean in ["Booking has rooms", "Rain from 3 pm", "3.5 km away", "£32.40 each"] {
            let r = LensText.stripDomains(clean)
            XCTAssertFalse(r.removed, clean)
            XCTAssertEqual(r.text, clean)
        }
    }

    func testRegistrableDomainHandlesMultiPartSuffixes() {
        XCTAssertEqual(LensText.registrableDomain("www.bbc.co.uk"), "bbc.co.uk")
        XCTAssertEqual(LensText.registrableDomain("news.bbc.co.uk"), "bbc.co.uk")
        XCTAssertEqual(LensText.registrableDomain("www.metoffice.gov.uk"), "metoffice.gov.uk")
        XCTAssertEqual(LensText.registrableDomain("www.abc.net.au"), "abc.net.au")
        XCTAssertEqual(LensText.registrableDomain("shop.example.com.au"), "example.com.au")
        XCTAssertEqual(LensText.registrableDomain("a.b.example.com"), "example.com")
        XCTAssertEqual(LensText.registrableDomain("lner.co.uk"), "lner.co.uk")
    }

    func testVisibleLengthCountsWideGlyphsAsTwo() {
        XCTAssertEqual(LensText.visibleLength("Leeds"), 5)
        XCTAssertEqual(LensText.visibleLength("…"), 1)
        XCTAssertEqual(LensText.visibleLength("東京"), 4, "wide CJK glyph ≈ 2 [HW H1]")
    }
}

// MARK: - Height estimator (§2.4 table)

final class SpecHeightEstimatorTests: XCTestCase {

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

   private let done = LensRail(.listening, primary: .done)

    private func top(_ content: LensContent, rail: LensRail? = nil, note: LensNote? = nil, lift: Double = 0,
                     stacked: Bool = false) -> Double {
        HeightEstimator.estimate(LensFrame(id: "t", cls: .content, content: content, note: note, rail: rail ?? done,
                                           lift: lift, stackedRail: stacked)).top
    }

    private let answer = LensContent.answer(hero: "Rain from 3 pm", lines: ["Dry until then · 14°"],
                                            provenance: .sources("metoffice.gov.uk", more: 2))
    private let compare3 = LensContent.compare(topic: "Trains to Leeds · Tue",
                                               rows: [CompareRow(label: "07:40", value: "£32 · 2h05"),
                                                      CompareRow(label: "09:10", value: "£24 · 2h10"),
                                                      CompareRow(label: "11:00", value: "£29 · 2h40")],
                                               pick: 1, provenance: nil)

    func testTableOfEstimatedTops() {
        XCTAssertEqual(top(answer), 318, accuracy: 2, "answer, hero + 1 line + provenance")
        XCTAssertEqual(top(.figure(value: "£32.40 each", caption: "£86.40 + 12.5% ÷ 3", provenance: .checked)), 318, accuracy: 2)
        XCTAssertEqual(top(compare3), 280, accuracy: 2, "3-row compare")
        XCTAssertEqual(top(.sources(domains: ["nationalrail.co.uk", "lner.co.uk", "bbc.co.uk"], checkedAt: "14:02")), 280,
                       accuracy: 2, "sources, 3 rows")
        XCTAssertEqual(top(.memory(header: .recalled, fact: "Sam's flat is 4B", meta: "Saved 24 Sep"),
                           rail: LensRail(.listening, primary: .done, secondary: .forget)), 334, accuracy: 2, "memory, 1-line fact")
        XCTAssertEqual(top(.memory(header: .recalled,
                                   fact: "Sam's flat is 4B on the second floor; the buzzer is broken so call",
                                   meta: "Saved 24 Sep"),
                           rail: LensRail(.listening, primary: .done, secondary: .forget)), 254, accuracy: 2, "memory, 3-line fact")
        XCTAssertEqual(top(.checklist(current: "Rail card", next: "Umbrella", done: 2, total: 5),
                           rail: LensRail(.listening, primary: .gotIt, secondary: .endList)), 318, accuracy: 2)
        XCTAssertEqual(top(.step(n: 2, of: 5, item: StepItem(doText: "Hold the reset button for 10 s", expect: "Light blinks blue")),
                           rail: LensRail(.listening, primary: .next, secondary: .done)), 270, accuracy: 2, "step, 2-line do + expect")
    }

    func testNoteRowLiftAndStackedRail() {
        let base = top(answer)
        XCTAssertEqual(top(answer, note: LensNote(.iCircle, "Phone mic", channel: .status)), base - 42, accuracy: 0.5)
        XCTAssertEqual(top(answer, lift: LensPosition.middle.lift), base - 48, accuracy: 0.5)
        // Build A: the stacked cluster row is one body line plus a stack gap (50 px) above the rail.
        XCTAssertEqual(top(answer, stacked: true), base - (HeightEstimator.stackedRailHeight - LensMetrics.railHeight),
                       accuracy: 0.5, "stacked rail adds the cluster row")
        XCTAssertEqual(top(compare3, lift: 48), 232, accuracy: 2, "3-row compare at Middle")
    }

    func testRulesAreFlaggedOnTheEstimate() {
        let ok = HeightEstimator.estimate(LensFrame(id: "a", cls: .content, content: answer, note: nil, rail: done))
        XCTAssertTrue(ok.meetsHardRule)
        XCTAssertTrue(ok.meetsSoftTarget)
        let tall = HeightEstimator.estimate(LensFrame(id: "c", cls: .content, content: compare3, note: nil, rail: done, lift: 48))
        XCTAssertFalse(tall.meetsHardRule, "232 < 240")
    }

    func testCompareAtMiddleDowngradesToTwoRowsAndNeverPages() {
        let frame = LensFrame(id: "c", cls: .content, content: compare3, note: nil, rail: done, lift: 48)
        let fitted = HeightEstimator.fit(frame)
        guard case .compare(_, let rows, _, _) = fitted.frame.content else { return XCTFail("compare must stay compare") }
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(fitted.dropped.contains("rows[2]"), "\(fitted.dropped)")
        XCTAssertEqual(HeightEstimator.estimate(fitted.frame).top, 278, accuracy: 2)
        XCTAssertTrue(HeightEstimator.estimate(fitted.frame).meetsHardRule)
    }

    func testDropOrderKeepsTheMemoryDisclosure() {
        // hero + 2 lines + memory disclosure + status note at Middle: 182 px. Drop 0 (status note),
        // skip 1 (the disclosure is never dropped), drop 2 (second support line).
        let content = LensContent.answer(hero: "Locker 214", lines: ["Second floor by the lifts", "Code 4471 on the pad"],
                                         provenance: .memory("24 Sep"))
        let frame = LensFrame(id: "m", cls: .content, content: content,
                              note: LensNote(.iCircle, "Phone mic", channel: .status), rail: done, lift: 48)
        let fitted = HeightEstimator.fit(frame)
        XCTAssertTrue(HeightEstimator.estimate(fitted.frame).meetsHardRule)
        XCTAssertNil(fitted.frame.note, "status note row is drop step 0")
        guard case .answer(_, let lines, let provenance) = fitted.frame.content else { return XCTFail() }
        XCTAssertEqual(provenance?.isMemoryDisclosure, true, "the memory disclosure is never dropped")
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(fitted.dropped.contains("lines[1]"), "\(fitted.dropped)")
        XCTAssertFalse(fitted.dropped.contains("provenance"))
    }

    func testDegradedNoteIsNeverDropped() {
        let frame = LensFrame(id: "c", cls: .content, content: compare3,
                              note: LensNote(.exclamationCircle, "Mic lost", channel: .degraded), rail: done, lift: 48)
        let fitted = HeightEstimator.fit(frame)
        XCTAssertEqual(fitted.frame.note?.channel, .degraded)
    }

    func testStepDropsExpectFirst() {
        let content = LensContent.step(n: 2, of: 5, item: StepItem(doText: "Hold the reset button for 10 s", expect: "Light blinks blue"))
        let frame = LensFrame(id: "s", cls: .content, content: content, note: nil,
                              rail: LensRail(.listening, primary: .next, secondary: .done))
        let fitted = HeightEstimator.fit(frame)
        if case .step(_, _, let item) = fitted.frame.content {
            XCTAssertNil(item.expect, "soft target 300 applies to steps: expect goes first")
            XCTAssertTrue(fitted.dropped.contains("expect") || fitted.dropped.contains("steps[1].expect")
                          || fitted.dropped.contains { $0.hasSuffix("expect") }, "\(fitted.dropped)")
        } else {
            XCTFail("step must stay a step")
        }
        XCTAssertGreaterThanOrEqual(HeightEstimator.estimate(fitted.frame).top, LensMetrics.softTop)
    }

    func testLinesWrapsAtCpl() {
        XCTAssertEqual(HeightEstimator.lines("Rain from 3 pm", cpl: 20), 1)
        XCTAssertEqual(HeightEstimator.lines("Hold the reset button for 10 s", cpl: 20), 2)
        XCTAssertEqual(HeightEstimator.lines("", cpl: 20), 1)
    }
}

// MARK: - Validator (§8.1 "what each kind needs", §8.3)

final class SpecCardValidatorTests: XCTestCase {
    private var context: CardValidationContext {
        var c = CardValidationContext()
        c.sources = [SearchSourceRef(id: "s1", title: "National Rail", url: "https://www.nationalrail.co.uk/x", domain: "nationalrail.co.uk"),
                     SearchSourceRef(id: "s2", title: "LNER", url: "https://www.lner.co.uk/y", domain: "lner.co.uk")]
        c.sourcesCheckedAt = Date(timeIntervalSince1970: 1_790_000_000)
        c.memory = [MemoryItem(id: "m1", fact: "Sam's flat is 4B", savedAt: Date(timeIntervalSince1970: 1_789_000_000)),
                    MemoryItem(id: "m2", fact: "Locker 214, 2nd floor", savedAt: nil)]
        c.now = 1000
        c.locale = Locale(identifier: "en_GB")
        c.timeZone = TimeZone(identifier: "Europe/London")!
        return c
    }

    private func valid(_ args: ShowCardArgs, _ ctx: CardValidationContext? = nil,
                       file: StaticString = #filePath, line: UInt = #line) -> ValidatedCard? {
        switch CardValidator.validate(args, context: ctx ?? context) {
        case .valid(let card): return card
        case .notSent(let reason):
            XCTFail("expected valid, got not_sent \(reason.rawValue)", file: file, line: line)
            return nil
        }
    }

    private func visibleTexts(_ content: LensContent) -> [String] {
        switch content {
        case .answer(let h, let l, let p): return [h] + l + [p?.text].compactMap { $0 }
        case .figure(let v, let c, let p): return [v, c, p.text]
        case .compare(let t, let rows, _, let p): return [t] + rows.flatMap { [$0.label, $0.value] } + [p?.text].compactMap { $0 }
        case .list(let t, let page, let items): return [t] + [page].compactMap { $0 } + items
        case .checklist(let c, let n, _, _): return [c] + [n].compactMap { $0 }
        case .step(_, _, let item): return [item.doText] + [item.expect].compactMap { $0 }
        case .sources(let d, let at): return d + [at]
        case .memory(_, let f, let m): return [f] + [m].compactMap { $0 }
        default: return []
        }
    }

    func testUnknownKindOrEmptyTitleIsInvalid() {
        XCTAssertEqual(CardValidator.validate(ShowCardArgs(kind: "poster", title: "Hi"), context: context), .notSent(.invalid))
        XCTAssertEqual(CardValidator.validate(ShowCardArgs(kind: "answer", title: "   "), context: context), .notSent(.invalid))
    }

    func testAnswerFieldsRespectCpl() throws {
        let card = try XCTUnwrap(valid(ShowCardArgs(kind: "answer", title: "Rain from 3 pm onwards today, heavy",
                                                    lines: ["Dry until then and warm for the time of year", "14°", "extra"])))
        guard case .answer(let hero, let lines, _) = card.content else { return XCTFail() }
        XCTAssertLessThanOrEqual(LensText.visibleLength(hero), LensBudget.title)
        XCTAssertLessThanOrEqual(lines.count, LensBudget.maxLines)
        XCTAssertTrue(lines.allSatisfy { LensText.visibleLength($0) <= LensBudget.line })
        XCTAssertTrue(card.trimmed.contains("title"), "\(card.trimmed)")
    }

    func testFigureIsRecomputedAndCorrected() throws {
        let ok = try XCTUnwrap(valid(ShowCardArgs(kind: "figure", title: "£32.40 each", lines: ["Split 3 ways"],
                                                  expression: "86.40*1.125/3")))
        guard case .figure(let value, _, let prov) = ok.content else { return XCTFail() }
        XCTAssertTrue(value.contains("32.40"), value)
        XCTAssertEqual(prov, .checked)
        XCTAssertNil(ok.correctedHero)

        let wrong = try XCTUnwrap(valid(ShowCardArgs(kind: "figure", title: "£30.00 each", lines: ["Split 3 ways"],
                                                     expression: "86.40*1.125/3")))
        XCTAssertNotNil(wrong.correctedHero)
        XCTAssertTrue(wrong.correctedHero?.contains("32.40") ?? false)
        if case .figure(let shown, _, _) = wrong.content { XCTAssertTrue(shown.contains("32.40"), "the app's value is the hero") }

        let estimate = try XCTUnwrap(valid(ShowCardArgs(kind: "figure", title: "About 40 km", lines: ["Leeds to York"])))
        if case .figure(_, _, let p) = estimate.content { XCTAssertEqual(p, .estimate) } else { XCTFail() }

        let percent = try XCTUnwrap(valid(ShowCardArgs(kind: "figure", title: "£97.20", lines: ["With tip"],
                                                       expression: "86.40 + 12.5%")))
        if case .figure(_, _, let p) = percent.content { XCTAssertEqual(p, .estimate, "% is not in the grammar") } else { XCTFail() }
    }

    func testCompareRowsPickAndDowngrade() throws {
        let rows = [CompareRow(label: "07:40", value: "£32 · 2h05"), CompareRow(label: "09:10", value: "£24 · 2h10"),
                    CompareRow(label: "11:00", value: "£29 · 2h40"), CompareRow(label: "13:00", value: "£40 · 2h00")]
        let card = try XCTUnwrap(valid(ShowCardArgs(kind: "compare", title: "Trains to Leeds", rows: rows, pick: 1)))
        guard case .compare(_, let shown, let pick, _) = card.content else { return XCTFail() }
        XCTAssertEqual(shown.count, 3, "a fourth option is never shown")
        XCTAssertEqual(pick, 1)
        XCTAssertTrue(shown.allSatisfy { LensText.visibleLength($0.label) <= LensBudget.rowLabel
                && LensText.visibleLength($0.value) <= LensBudget.rowValue })

        let one = try XCTUnwrap(valid(ShowCardArgs(kind: "compare", title: "Trains", rows: [rows[0]])))
        guard case .answer = one.content else { return XCTFail("compare with < 2 rows downgrades to answer") }
    }

    func testListIsPagedInThrees() throws {
        let items = ["Milk", "Eggs", "Basil", "Bread", "Rice", "Tea", "Soap"]
        let card = try XCTUnwrap(valid(ShowCardArgs(kind: "list", title: "Shopping", items: items)))
        XCTAssertEqual(card.pages.count, 3)
        guard case .list(_, let page, let first) = card.content else { return XCTFail() }
        XCTAssertEqual(first, ["Milk", "Eggs", "Basil"])
        XCTAssertEqual(page, "1 / 3")
        if case .list(_, let last, let lastItems) = card.pages.last { XCTAssertEqual(lastItems, ["Soap"]); XCTAssertEqual(last, "3 / 3") }
    }

    func testChecklistOneItemAtATime() throws {
        let card = try XCTUnwrap(valid(ShowCardArgs(kind: "checklist", title: "Packing",
                                                    items: ["Rail card", "Umbrella", "Charger", "Keys", "Wallet"])))
        XCTAssertEqual(card.pages.count, 5)
        guard case .checklist(let current, let next, let done, let total) = card.content else { return XCTFail() }
        XCTAssertEqual(current, "Rail card")
        XCTAssertEqual(next, "Umbrella")
        XCTAssertEqual(done, 0)
        XCTAssertEqual(total, 5)
        if case .checklist(_, let lastNext, _, _) = card.pages.last { XCTAssertNil(lastNext, "next is omitted on the last item") }
    }

    func testStepsOnePerCardAndDowngrade() throws {
        let steps = [ShowCardArgs.StepArg(do: "Unplug the router", expect: nil),
                     ShowCardArgs.StepArg(do: "Hold reset 10 s", expect: "Light blinks blue"),
                     ShowCardArgs.StepArg(do: "Wait for a green light", expect: nil)]
        let card = try XCTUnwrap(valid(ShowCardArgs(kind: "steps", title: "Reset router", steps: steps)))
        XCTAssertEqual(card.pages.count, 3)
        guard case .step(let n, let of, let item) = card.content else { return XCTFail() }
        XCTAssertEqual(n, 1)
        XCTAssertEqual(of, 3)
        XCTAssertEqual(item.doText, "Unplug the router")
        let single = try XCTUnwrap(valid(ShowCardArgs(kind: "steps", title: "Reset", steps: [steps[0]])))
        guard case .answer = single.content else { return XCTFail("steps with < 2 downgrade to answer") }
    }

    func testSourcesResolveIdsToDomainsAndDropUnknownIds() throws {
        let card = try XCTUnwrap(valid(ShowCardArgs(kind: "sources", title: "Sources", sourceIds: ["s1", "nope", "s2"])))
        guard case .sources(let domains, let checkedAt) = card.content else { return XCTFail() }
        XCTAssertEqual(domains, ["nationalrail.co.uk", "lner.co.uk"])
        XCTAssertFalse(checkedAt.isEmpty)
        XCTAssertEqual(CardValidator.validate(ShowCardArgs(kind: "sources", title: "Sources", sourceIds: ["nope"]),
                                              context: context), .notSent(.invalid))
    }

    func testMemoryKindRendersTheStoredTextNeverModelText() throws {
        let card = try XCTUnwrap(valid(ShowCardArgs(kind: "memory", title: "Sam's flat is 9Z", lines: ["made up"],
                                                    memoryIds: ["m1"])))
        guard case .memory(let header, let fact, _) = card.content else { return XCTFail() }
        XCTAssertEqual(header, .recalled)
        XCTAssertEqual(fact, "Sam's flat is 4B", "T6: exact stored text")
        XCTAssertEqual(CardValidator.validate(ShowCardArgs(kind: "memory", title: "x", memoryIds: ["m9"]), context: context),
                       .notSent(.invalid))
    }

    func testDomainsInModelTextAreStripped() throws {
        let card = try XCTUnwrap(valid(ShowCardArgs(kind: "answer", title: "Rain from 3 pm", lines: ["per metoffice.gov.uk"])))
        XCTAssertTrue(card.sourceTextRemoved)
        XCTAssertFalse(visibleTexts(card.content).joined().contains("metoffice.gov.uk"))
    }

    func testMemoryDisclosureFromIdsAndFromOverlap() throws {
        let byId = try XCTUnwrap(valid(ShowCardArgs(kind: "answer", title: "Flat 4B", lines: ["Second floor"], memoryIds: ["m1"])))
        if case .answer(_, _, let p) = byId.content { XCTAssertEqual(p?.isMemoryDisclosure, true) } else { XCTFail() }

        var ctx = context
        ctx.injectedMemoryIds = ["m1"]
        let byOverlap = try XCTUnwrap(valid(ShowCardArgs(kind: "answer", title: "Sam's flat is 4B", lines: ["Second floor"]), ctx))
        if case .answer(_, _, let p) = byOverlap.content {
            XCTAssertEqual(p?.isMemoryDisclosure, true, "≥ 60 % overlap with an injected MEMORY item")
        } else { XCTFail() }
    }

    func testEveryCardStaysWithin110VisibleCharacters() throws {
        let long = String(repeating: "word ", count: 20)
        let all: [ShowCardArgs] = [
            ShowCardArgs(kind: "answer", title: long, lines: [long, long], sourceIds: ["s1", "s2"]),
            ShowCardArgs(kind: "figure", title: long, lines: [long], expression: "1+2"),
            ShowCardArgs(kind: "compare", title: long, rows: Array(repeating: CompareRow(label: long, value: long), count: 3), pick: 0),
            ShowCardArgs(kind: "list", title: long, items: Array(repeating: long, count: 7)),
            ShowCardArgs(kind: "checklist", title: long, items: Array(repeating: long, count: 3)),
            ShowCardArgs(kind: "steps", title: long, steps: Array(repeating: .init(do: long, expect: long), count: 3)),
        ]
        for args in all {
            guard case .valid(let card) = CardValidator.validate(args, context: context) else { continue }
            XCTAssertLessThanOrEqual(card.visibleCharacters, LensBudget.card, args.kind)
            for page in card.pages {
                let count = visibleTexts(page).reduce(0) { $0 + LensText.visibleLength($1) }
                XCTAssertLessThanOrEqual(count, LensBudget.card, "\(args.kind) page")
            }
        }
    }

    func testDuplicateWithinFiveSeconds() throws {
        let args = ShowCardArgs(kind: "answer", title: "Rain from 3 pm", lines: ["Dry until then"])
        let first = try XCTUnwrap(valid(args))
        var ctx = context
        ctx.currentCardSignature = first.signature
        ctx.currentCardSentAt = 997
        ctx.now = 1000
        XCTAssertEqual(CardValidator.validate(args, context: ctx), .notSent(.duplicate))
        ctx.now = 1002.1
        guard case .valid = CardValidator.validate(args, context: ctx) else { return XCTFail("after 5 s it may be sent again") }
        XCTAssertEqual(CardValidator.signatureOf(first.content), first.signature)
    }
}

final class SpecArithmeticCheckTests: XCTestCase {
    private func value(_ expression: String) -> Double? {
        ArithmeticCheck.evaluate(expression).map { NSDecimalNumber(decimal: $0).doubleValue }
    }

    func testBoundedGrammar() throws {
        XCTAssertEqual(try XCTUnwrap(value("86.40*1.125/3")), 32.4, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(value("(2+3)×4")), 20, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(value("10÷4")), 2.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(value("7 − 10")), -3, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(value("2+3*4")), 14, accuracy: 1e-9, "precedence")
    }

    func testRejectsOutsideTheGrammar() {
        for bad in ["86.40 + 12.5%", "x+1", "sqrt(4)", "2+", "(1+2", "1/0", "", "1e3",
                    String(repeating: "1+", count: 20) + "1"] {
            XCTAssertNil(ArithmeticCheck.evaluate(bad), bad)
        }
    }

    func testFormatting() {
        let gb = Locale(identifier: "en_GB")
        XCTAssertTrue(ArithmeticCheck.format(Decimal(string: "32.4")!, like: "£30.00 each", locale: gb).contains("32.40"),
                      "currency: 2 decimals")
        XCTAssertEqual(ArithmeticCheck.format(Decimal(string: "0.333333")!, like: "0.3", locale: gb), "0.333",
                       "otherwise 3 significant figures")
        XCTAssertEqual(ArithmeticCheck.format(Decimal(string: "3.14159")!, like: "3.1416", locale: gb), "3.1416",
                       "more figures when the model's value has more")
    }
}

// MARK: - Frames and rails (§2.6, §3.2, §5.9, §6.2)

final class SpecLensFramesTests: XCTestCase {
    func testWordAndVerbBudgets() {
        XCTAssertTrue(StateWord.allCases.allSatisfy { $0.text.count <= LensBudget.stateWord })
        XCTAssertTrue(LensAction.allCases.allSatisfy { $0.label.count <= LensBudget.button })
    }

    func testRestingRailPerSection6_2() {
        func rail(_ c: LensContent, sources: Bool = false) -> (LensAction, LensAction?) {
            let r = LensFrames.restingRail(for: c, hasSources: sources)
            XCTAssertEqual(r.word, .listening)
            return (r.primary, r.secondary)
        }
        let answer = LensContent.answer(hero: "Rain from 3 pm", lines: [], provenance: nil)
        XCTAssertTrue(rail(answer, sources: true) == (.done, .sources))
        XCTAssertTrue(rail(answer) == (.done, nil), "Sources only when source_ids resolved")
        XCTAssertTrue(rail(.memory(header: .saved, fact: "x", meta: nil)) == (.done, .undo))
        XCTAssertTrue(rail(.memory(header: .forgotten, fact: "x", meta: nil)) == (.done, .undo))
        XCTAssertTrue(rail(.memory(header: .recalled, fact: "x", meta: nil)) == (.done, .forget))
        XCTAssertTrue(rail(.memory(header: .offer, fact: "x", meta: nil)) == (.notNow, .save), "offer focuses Not now")
        XCTAssertTrue(rail(.checklist(current: "a", next: "b", done: 0, total: 2)) == (.gotIt, .endList))
        XCTAssertTrue(rail(.step(n: 1, of: 3, item: StepItem(doText: "a", expect: nil))) == (.next, .done))
        XCTAssertTrue(rail(.step(n: 3, of: 3, item: StepItem(doText: "a", expect: nil))) == (.done, nil), "last step: Done only")
        XCTAssertTrue(rail(.list(topic: "a", page: "1 / 2", items: ["x"])) == (.more, nil))
        XCTAssertTrue(rail(.list(topic: "a", page: "2 / 2", items: ["x"])) == (.done, nil), "last page: Done")
    }

    func testFrameClassesAndIds() {
        let s = LensFrames.state(LensFrames.listeningRail, cls: .micTruth)
        XCTAssertEqual(s.cls, .micTruth)
        XCTAssertTrue(s.railOnly)
        XCTAssertEqual(LensFrames.card(id: "c_1", .working(text: "Checking trains"), rail: LensFrames.workingRail).cls, .content)
        XCTAssertEqual(LensFrames.nonceTest(code: "K7").buttonCount, 1)
        XCTAssertNil(LensFrames.nonceTest(code: "K7").rail)
    }

    func testStateRailsMatchTheTable() {
        XCTAssertEqual(LensFrames.listeningRail.primary, .pause)
        XCTAssertEqual(LensFrames.thinkingRail.primary, .stop)
        XCTAssertEqual(LensFrames.speakingRail.primary, .stop)
        XCTAssertEqual(LensFrames.pausedRail.word, .micOff)
        XCTAssertEqual(LensFrames.pausedRail.primary, .talk)
        XCTAssertEqual(LensFrames.standbyRail(lastCard: true).secondary, .lastCard)
        XCTAssertEqual(LensFrames.reconnectingRail.primary, .cancel)
        XCTAssertEqual(LensFrames.offlineRail.primary, .tryAgain)
        XCTAssertEqual(LensFrames.workingRail.primary, .hide, "Hide is primary: a stray pinch never throws work away")
        for rail in [LensFrames.listeningRail, LensFrames.hearingRail, LensFrames.thinkingRail, LensFrames.speakingRail,
                     LensFrames.pausedRail, LensFrames.standbyRail(lastCard: true), LensFrames.reconnectingRail,
                     LensFrames.offlineRail, LensFrames.workingRail] {
            XCTAssertLessThanOrEqual(rail.buttonCount, LensBudget.maxButtons)
        }
    }

    func testNotesFitTheMetaLine() {
        let chip = LensFrames.resumedChip(topic: "Trains to Leeds on Tuesday morning after the meeting")
        XCTAssertLessThanOrEqual(LensText.visibleLength(chip.text), LensBudget.meta)
        // Patch M4 review fix: the topic (the History title, i.e. the wearer's first line) is never drawn.
        XCTAssertEqual(chip.text, "Continuing")
        XCTAssertEqual(LensFrames.pausedNote.text, "Paused · place kept")
        XCTAssertEqual(LensFrames.reconnectingNote(attempt: 2, of: 3).text, "Audio stays on phone")
        XCTAssertEqual(LensFrames.reconnectingNote(attempt: 3, of: 3).text, "Last try · audio stays on phone")
        XCTAssertLessThanOrEqual(LensText.visibleLength(LensFrames.resultReadyNote(topic: "cheapest trains to Leeds tomorrow").text),
                                 LensBudget.meta)
    }

    func testRailWidthCacheNeverFlips() {
        var cache = RailWidthCache()
        let a = LensRail(.reconnecting, primary: .tryAgain, secondary: .lastCard)
        let b = LensRail(.listening, primary: .pause)
        let first = cache.needsStacking(a)
        for _ in 0..<10 { XCTAssertEqual(cache.needsStacking(a), first) }
        XCTAssertFalse(cache.needsStacking(b), "a one-button rail fits")
        XCTAssertNotEqual(RailWidthCache.key(a), RailWidthCache.key(b))
    }
}
