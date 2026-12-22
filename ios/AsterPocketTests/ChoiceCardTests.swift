// Build A A21 choice buttons (BUILD_A_PLAN D9, package L): validator, buttons, plate rows, rail.

import XCTest

final class ChoiceCardTests: XCTestCase {
    override func tearDown() {
        LensWidthTable.current = .conservative
        super.tearDown()
    }

    private func validate(_ options: [String]?, title: String = "Which train?") -> CardValidationOutcome {
        CardValidator.validate(ShowCardArgs(kind: "choices", title: title, options: options), context: CardValidationContext())
    }

    func testValidatorAcceptsTwoToFourOptions() {
        for n in 2...4 {
            let options = (1...n).map { "8:\($0)0" }
            guard case .valid(let card) = validate(options) else { return XCTFail("\(n) options refused") }
            XCTAssertEqual(card.kind, .choices)
            XCTAssertEqual(card.content, .choices(prompt: "Which train?", options: options, page: 0))
        }
    }

    func testValidatorRefusesBadOptions() {
        XCTAssertEqual(validate(["Only one"]), .notSent(.invalid))
        XCTAssertEqual(validate(["a", "b", "c", "d", "e"]), .notSent(.invalid))
        XCTAssertEqual(validate(nil), .notSent(.invalid))
        XCTAssertEqual(validate(["8:10", ""]), .notSent(.invalid))
        XCTAssertEqual(validate(["8:10", "The 8:40 fast train via York"]), .notSent(.invalid), "an option over 20 is never cut")
        XCTAssertEqual(validate(["Yes", "yes"]), .notSent(.invalid), "duplicates")
    }

    func testOptionsAreCleanedNotCut() {
        guard case .valid(let card) = validate(["**8:10**", "8:40."]) else { return XCTFail() }
        XCTAssertEqual(card.content, .choices(prompt: "Which train?", options: ["8:10", "8:40"], page: 0))
    }

    func testShortOptionsAreTheButtonLabels() {
        XCTAssertEqual(LensChoices.buttonLabels(options: ["8:10", "8:40"]), [.choiceA: "8:10", .choiceB: "8:40"])
        XCTAssertEqual(LensChoices.buttonLabels(options: ["Pizza Express", "Nandos"]), [.choiceA: "1", .choiceB: "Nandos"])
        for label in LensChoices.buttonLabels(options: ["Abcdefgh", "Abcdefg"]).values {
            XCTAssertLessThanOrEqual(label.count, LensBudget.button)
        }
    }

    func testRestingRailIsTheTwoOptions() {
        let c = LensContent.choices(prompt: "Which?", options: ["8:10", "8:40", "9:10"], page: 0)
        let rail = LensFrames.restingRail(for: c, hasSources: false)
        XCTAssertEqual(rail.primary, .choiceA, "focus lands on option 1")
        XCTAssertEqual(rail.secondary, .choiceB)
        let frame = LensFrames.card(id: "c_1", c, rail: rail)
        XCTAssertEqual(LensChoices.label(.choiceA, in: frame), "8:10")
        XCTAssertEqual(LensChoices.label(.pause, in: frame), "Pause")
    }

    func testPlateRows() {
        LensWidthTable.current = .conservative
        // Two short options: the prompt only (the buttons say the options).
        let two = LensPlateLayout.strings(for: .choices(prompt: "Which train?", options: ["8:10", "8:40"], page: 0))
        XCTAssertEqual(two, ["Which train?"])
        // Four short options: prompt + options 3 and 4 numbered (chosen by voice).
        let four = LensPlateLayout.strings(for: .choices(prompt: "Which train?", options: ["8:10", "8:40", "9:10", "9:40"], page: 0))
        XCTAssertEqual(four, ["Which train?", "3 · 9:10", "4 · 9:40"])
        // Long first options: numbered rows for what the buttons cannot say.
        let long = LensPlateLayout.strings(for: .choices(prompt: "Where?", options: ["Pizza Express", "Nandos"], page: 0))
        XCTAssertEqual(long, ["Where?", "1 · Pizza Express"])
        // Long first options and more: the option rows plus the voice hint (the prompt was spoken).
        let hint = LensPlateLayout.strings(for: .choices(prompt: "Where?", options: ["Pizza Express", "Wagamama", "Nandos"], page: 0))
        XCTAssertEqual(hint, ["1 · Pizza Express", "2 · Wagamama", "Say 3 for the other"])
    }

    func testChoicesCardMeetsHardRuleWithStackedRail() {
        LensWidthTable.current = .conservative
        let cases: [[String]] = [["8:10", "8:40"], ["8:10", "8:40", "9:10", "9:40"], ["Pizza Express", "Wagamama Soho", "Nandos", "Dishoom"]]
        for options in cases {
            let c = LensContent.choices(prompt: "Which one tonight?", options: options, page: 0)
            var cache = RailWidthCache(widths: .conservative)
            let frame = cache.apply(LensFrames.card(id: "c_1", c, rail: LensFrames.restingRail(for: c, hasSources: false)))
            // Short options as labels stack the rail; numbered buttons ("1", "2") fit one row.
            XCTAssertEqual(frame.stackedRail, options[0].count <= LensBudget.button, "\(options)")
            XCTAssertTrue(HeightEstimator.estimate(frame).meetsHardRule, "\(options)")
        }
    }

    func testPickResolvesTheOptionOnTheCard() {
        let c = LensContent.choices(prompt: "Which?", options: ["8:10", "8:40"], page: 0)
        XCTAssertEqual(LensChoices.pick(1, in: c)?.number, 2)
        XCTAssertEqual(LensChoices.pick(1, in: c)?.text, "8:40")
        XCTAssertNil(LensChoices.pick(2, in: c))
        XCTAssertNil(LensChoices.pick(0, in: .answer(hero: "x", lines: [], provenance: nil)))
    }

    func testChoicesCardKeepsItsRailWhenTheMicCloses() {
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = .paused(.userPinch)
        let c = LensContent.choices(prompt: "Which?", options: ["8:10", "8:40"], page: 0)
        s.card = LensCardSlot(card: LensFrames.card(id: "c_1", c, rail: LensFrames.restingRail(for: c, hasSources: false)),
                              sentAt: 0, pinned: false)
        let f = LensFrameDeriver.frame(for: s)
        XCTAssertEqual(f?.rail?.word, .micOff, "T2: the word is the truth")
        XCTAssertEqual(f?.rail?.primary, .choiceA)
    }
}
