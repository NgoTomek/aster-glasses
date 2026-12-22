// Wave 2 leave-now L2 (docs/wave2/leave-now-design.md critique B8): a leave card that comes back ("show that again" with
// the card still up, "show that again" after it left the lens, the Kept card restored) goes up with the clock ("Leave by
// 09:41"), never the relative hero it was built with ("Leave in 5 min"), which may be minutes old by then.
//
// HOSTED: the real LensController (showAgain's two branches, and restore through reshowLastKept) with the Debug-only
// stand-in display (`LensDisplay.debugAcceptSendsForTests`, as M4CrashPathHostTests): no DAT, no glasses. The card is
// written out with sample words. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class LeaveReshowHostTests: XCTestCase {

    // MARK: Helpers

    /// A LensController whose display accepts every send, with a live conversation (mic open).
    private func makeLens() async -> LensController {
        let display = LensDisplay()
        display.debugAcceptSendsForTests = true
        let lens = LensController(display: display)
        voice(.listening, lens)
        // The defensive display bring-up for a voice session runs on the lifecycle queue; let it settle first.
        try? await Task.sleep(nanoseconds: 150_000_000)
        lens.debugForceAvailableForTests()
        return lens
    }

    private func voice(_ state: VoiceState, _ lens: LensController) {
        var v = VoiceLensSnapshot()
        v.voice = state
        lens.voiceChanged(v)
    }

    /// The heads-up for a 14-minute walk to a 10:00 lecture, as LeaveCardBuilder builds it at 09:36.
    private func headsUp() -> LensLeave {
        LensLeave(kind: .headsUp, hero: "Leave in 5 min", sub: ["by 09:41 · 14 min walk", "by 09:41 · 14 min", "by 09:41"],
                  eventTime: "10:00", title: "ML lecture", place: "Bush House", source: "Apple Maps · 09:35", leaveClock: "09:41",
                  reshowHero: "Leave by 09:41", reshowSub: ["14 min walk", "14 min"], summaryTail: "by 09:41")
    }

    /// Puts the card up as leave-now will: an app card from the phone, rail Done.
    private func present(_ lens: LensController) async -> LensToolResult {
        await lens.presentAppCard(.leave(headsUp()), rail: LensRail(.listening, primary: .done), origin: .provider)
    }

    /// The leave card the lens last took (the mirror of the last successful send), once it is the installed card's frame.
    private func shownLeave(_ lens: LensController) async -> LensLeave? {
        for _ in 0..<100 {
            if let id = lens.debugCardIdForTests, lens.mirror?.frame.id == id, case .leave(let l)? = lens.mirror?.frame.content {
                return l
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }

    /// A new topic while the card is young (an addressed turn, then the answer's audio): the card leaves the main slot
    /// and is kept (the Kept row, and Last card for "show that again").
    private func newTopic(_ lens: LensController) async {
        for state in [VoiceState.hearing, .speaking] {
            voice(state, lens)
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: The three ways back

    /// showAgain with the card still up re-stamps the slot in place.
    func testShowAgainWithTheCardUpSendsTheClock() async {
        let lens = await makeLens()
        let sent = await present(lens)
        XCTAssertTrue(sent.sent, "the stand-in display accepts the card")
        let first = await shownLeave(lens)
        XCTAssertEqual(first?.hero, "Leave in 5 min")
        let again = await lens.showAgain()
        XCTAssertTrue(again)
        XCTAssertEqual(lens.debugCardIdForTests, sent.cardId)
        let shown = await shownLeave(lens)
        XCTAssertEqual(shown?.hero, "Leave by 09:41")
        XCTAssertEqual(shown?.sub, ["14 min walk", "14 min"], "the clock is in the hero now")
    }

    /// showAgain after the card left the lens brings back the saved card (the saved-card branch).
    func testShowAgainAfterTheCardLeftSendsTheClock() async {
        let lens = await makeLens()
        let sent = await present(lens)
        XCTAssertTrue(sent.sent)
        await newTopic(lens)
        XCTAssertNil(lens.debugCardIdForTests, "the card left the main slot")
        XCTAssertTrue(lens.lastCardAvailable, "and is offered again")
        let again = await lens.showAgain()
        XCTAssertTrue(again, "the saved card comes back")
        let shown = await shownLeave(lens)
        XCTAssertEqual(shown?.hero, "Leave by 09:41")
        XCTAssertEqual(shown?.leaveClock, "09:41")
    }

    /// The Kept card restored ("show that again" while it sits in the Kept row: reshowLastKept -> restore).
    func testReshowLastKeptSendsTheClock() async {
        let lens = await makeLens()
        let sent = await present(lens)
        XCTAssertTrue(sent.sent)
        await newTopic(lens)
        guard case .leave(let kept)? = lens.keptCard else { return XCTFail("the leave card is kept") }
        XCTAssertEqual(kept.hero, "Leave in 5 min", "kept as it was built; the clock is for the re-show")
        XCTAssertTrue(lens.reshowLastKept())
        let shown = await shownLeave(lens)
        XCTAssertEqual(shown?.hero, "Leave by 09:41")
        XCTAssertEqual(shown?.sub, ["14 min walk", "14 min"])
    }
}
