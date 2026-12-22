// Build A package Q: the research card (BACKLOG A10 item 2) and the research lane's message (A10 item 3).
// Pure logic only; nothing here touches the network or says anything about hardware.

import XCTest

final class ResearchFixCardTests: XCTestCase {
    func testResearchResultGetsAWholeWordCardWithItsSource() {
        let built = ResearchCard.build(query: "trains to Leeds tomorrow morning",
                                       answer: "The 08:10 from King's Cross is fastest at 2h10, off-peak £28.60. More later.",
                                       sources: [("LNER", "https://www.lner.co.uk/times")], context: CardValidationContext())
        guard case .answer(let hero, let lines, let prov)? = built?.content else { return XCTFail("no card") }
        // Patch M4 (SPEC §3.7 W5): the hero is the answer, never the query.
        XCTAssertEqual(hero, "The 08:10 from")
        XCTAssertFalse(lines.isEmpty)
        XCTAssertLessThanOrEqual(lines.count, LensBudget.maxLines)
        for line in lines { XCTAssertLessThanOrEqual(LensText.visibleLength(line), LensBudget.line) }
        XCTAssertEqual(lines.first, "King's Cross is fastest at", "whole words")
        XCTAssertTrue("The 08:10 from King's Cross is fastest at 2h10,".hasPrefix(([hero] + lines).joined(separator: " ")),
                      "the first sentence only; the validator may keep fewer lines to fit the lens")
        XCTAssertEqual(prov?.text, "lner.co.uk")
        XCTAssertEqual(built?.hasSources, true)
    }

    func testShortAnswerFitsWithoutAnEllipsis() {
        let built = ResearchCard.build(query: "Tate Modern late opening", answer: "Open until 22:00 on Fridays.",
                                       sources: [], context: CardValidationContext())
        guard case .answer(let hero, let lines, let prov)? = built?.content else { return XCTFail("no card") }
        XCTAssertEqual(([hero] + lines).joined(separator: " "), "Open until 22:00 on Fridays", "fragments: no end punctuation")
        XCTAssertNil(prov)
    }

    func testNoCardWithoutAWord() {
        XCTAssertNil(ResearchCard.build(query: "   ", answer: "Yes.", sources: [], context: CardValidationContext()))
        XCTAssertNil(ResearchCard.build(query: "x", answer: "", sources: [], context: CardValidationContext()))
    }
}
