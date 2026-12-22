// s1025 r2 (item 3): the model is told a card is on the lens only after the glasses acknowledged it (card_send_ok).
// 25 Oct (boot 7f97f8c2, 11:54:36-11:54:47): with personal quiet on, the quick result went to the model with "The card
// is already on the lens" before the card was sent; the lens had just come back and the compare card's two sends timed
// out (5 s each), so it never reached the lens. Synthetic values only. Nothing here is hardware-verified.

import XCTest

final class Quality25OctR2CardTests: XCTestCase {
    private func result() -> QuickSearchResult {
        var q = QuickSearchResult(answer: "Tickets run from £40 to £95.", facts: ["£40–£95"], unsure: false,
                                  sources: [QuickSource(id: "s1", title: "Box office", url: "https://tickets.example", feed: nil)],
                                  live: false, searched: true, model: "m", serviceTier: nil, elapsedMs: 900)
        q.fact = QuickFact(value: "£40–£95", label: "Tickets")
        return q
    }

    /// The parallel path (personal quiet: the card and the reply start together) names the card as on its way, never
    /// as on the lens, and never asks the model for a card of its own.
    func testAParallelCardIsNamedAsOnItsWayNeverAsOnTheLens() {
        let text = QuickMessage.result(callId: "call_c1", query: "ticket prices", result: result(), cardText: nil,
                                       movedOn: false, noCardHint: true, cardPending: "£40–£95 · Tickets")
        XCTAssertFalse(text.contains("already on the lens"), text)
        XCTAssertFalse(text.contains("No card is on the lens"), text)
        XCTAssertFalse(text.contains(CardFallback.noCardLine), "never a second card")
        XCTAssertTrue(text.contains(QuickMessage.pendingCardLine("£40–£95 · Tickets")), text)
        XCTAssertTrue(QuickMessage.pendingCardLine("x").contains("Do not call show_card"))
        XCTAssertTrue(QuickMessage.pendingCardLine("x").contains("do not say it is on the lens"))
    }

    /// A card the glasses acknowledged is still named as on the lens (the awaited path).
    func testAnAcknowledgedCardIsStillNamedAsOnTheLens() {
        let text = QuickMessage.result(callId: "call_c1", query: "ticket prices", result: result(),
                                       cardText: "£40–£95 · Tickets", movedOn: false)
        XCTAssertTrue(text.contains("The card is already on the lens: \"£40–£95 · Tickets\""), text)
    }
}
