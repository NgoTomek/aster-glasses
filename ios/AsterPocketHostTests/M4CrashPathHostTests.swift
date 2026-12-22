// Patch M4 crash hunt (2 Oct): the quick-result card install crashed on the founder's phone with a Swift
// exclusivity violation (`snapshot.card?.frozenWord = <reads snapshot>` in LensController.install / showAgain;
// crash reports runN5/crash/*.ips: ToolRouter.deliverQuick closure #6 -> toolRouterPresentResultCard ->
// presentRouterAppCard -> LensController.presentAppCard -> install -> swift_beginAccess abort).
//
// These HOSTED tests run inside the Debug app in the simulator, so Swift's runtime exclusivity checks are on and
// app-only code (LensController, ConversationController) really executes. With the 2 Oct hotfix reverted, every
// test that installs a card aborts the test run (that is the regression signal). The display is a Debug-only
// stand-in (`LensDisplay.debugAcceptSendsForTests`): no DAT, no glasses. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class M4CrashPathHostTests: XCTestCase {

    // MARK: Helpers

    /// A LensController whose display accepts every send, with a live conversation in `voice`.
    private func makeLens(voice: VoiceState = .listening) async -> (LensController, LensDisplay) {
        let display = LensDisplay()
        display.debugAcceptSendsForTests = true
        let lens = LensController(display: display)
        var v = VoiceLensSnapshot()
        v.voice = voice
        lens.voiceChanged(v)
        // The defensive display bring-up for a voice session runs on the lifecycle queue; let it settle first.
        try? await Task.sleep(nanoseconds: 150_000_000)
        lens.debugForceAvailableForTests()
        return (lens, display)
    }

    private func factCard(_ value: String = "£4.50") -> LensContent {
        .fact(value: value, label: "Flat white", provenance: LensProvenance(glyph: .globeWesternHemisphere, text: "Pret menu",
                                                                         isMemoryDisclosure: false),
              image: nil)
    }

    private func makeConversation() -> ConversationController {
        let api = AsterAPI(tokenStore: DeviceTokenStore(service: "app.aster.pocket.hosttests", account: "crash-path"))
        return ConversationController(realtime: RealtimeClient(), audio: AudioRoute(), lens: LensDisplay(),
                                      tools: ToolRouter(api: api), speech: SpeechSource(), api: api)
    }

    // MARK: LensController.presentAppCard -> install (the crashing frames)

    func testPresentAppCardInstallsWithMicOpen() async {
        let (lens, _) = await makeLens(voice: .listening)
        let result = await lens.presentAppCard(factCard(), rail: LensRail(.listening, primary: .done))
        XCTAssertTrue(result.sent, "the stand-in display accepts the card")
        XCTAssertNotNil(lens.debugCardIdForTests)
        XCTAssertEqual(lens.debugFrozenWordForTests, .listening, "the rail word the card went up with (mic open)")
    }

    func testPresentAppCardInstallsWithMicClosed() async {
        let (lens, _) = await makeLens(voice: .paused(.userPinch))
        let result = await lens.presentAppCard(factCard(), rail: LensRail(.micOff, primary: .done))
        XCTAssertTrue(result.sent)
        XCTAssertEqual(lens.debugFrozenWordForTests, .micOff)
    }

    /// The quick-result form: replacing the running work slot, expecting the spoken reply, with a typed visual.
    func testQuickResultFormInstallsAndReplacesAnEarlierCard() async {
        let (lens, _) = await makeLens(voice: .thinking)
        lens.setWork(LensWorkSlot(taskId: "call_quick_1", lane: .search, topic: "Pret prices", since: 0))
        let first = await lens.presentAppCard(factCard("£4.50"), rail: LensRail(.thinking, primary: .done, secondary: .sources),
                                              replacingWork: "call_quick_1", expectSpeech: true, origin: nil, visual: .fact)
        XCTAssertTrue(first.sent)
        // A second result replaces the first card (install clears the slot first, then writes the new one).
        let second = await lens.presentAppCard(factCard("£3.95"), rail: LensRail(.thinking, primary: .done),
                                               replacingWork: nil, expectSpeech: true, origin: nil, visual: .fact)
        XCTAssertTrue(second.sent)
        XCTAssertNotEqual(first.cardId, second.cardId)
        XCTAssertEqual(lens.debugCardIdForTests, second.cardId)
    }

    /// The other hotfixed site: "show that again" re-installs the last card (`showAgain`, saved-card branch).
    func testShowAgainReinstallsTheLastCard() async {
        let (lens, _) = await makeLens(voice: .listening)
        let sent = await lens.presentAppCard(.sources(domains: ["pret.com", "bbc.co.uk"], checkedAt: "13:45"),
                                             rail: LensRail(.listening, primary: .done))
        XCTAssertTrue(sent.sent)
        lens.clearCard(id: nil, reason: "done")
        XCTAssertNil(lens.debugCardIdForTests)
        XCTAssertTrue(lens.lastCardAvailable, "a cleared sources card is offered again")
        let again = await lens.showAgain()
        XCTAssertTrue(again, "the saved card comes back")
        XCTAssertNotNil(lens.debugCardIdForTests)
        XCTAssertEqual(lens.debugFrozenWordForTests, .listening)
    }

    /// The same card with a card already up: showAgain's first branch re-stamps the slot in place.
    func testShowAgainWithTheCardStillUp() async {
        let (lens, _) = await makeLens(voice: .listening)
        let sent = await lens.presentAppCard(factCard(), rail: LensRail(.listening, primary: .done))
        XCTAssertTrue(sent.sent)
        let again = await lens.showAgain()
        XCTAssertTrue(again)
        XCTAssertEqual(lens.debugCardIdForTests, sent.cardId)
    }

    // MARK: ConversationController -> LensController (the delegate entry ToolRouter.deliverQuick calls)

    func testRouterResultCardThroughTheConversation() async {
        let (lens, _) = await makeLens(voice: .listening)
        let conversation = makeConversation()
        conversation.lensController = lens
        // Exactly what ToolRouter.deliverQuick's delivery closure passes (primary Done, Sources, expect speech, visual).
        let result = await conversation.toolRouterPresentResultCard(factCard(), primary: .done, secondary: .sources,
                                                                    replacingWork: "call_quick_2", expectSpeech: true,
                                                                    visual: .fact)
        XCTAssertTrue(result.sent)
        XCTAssertEqual(lens.debugCardIdForTests, result.cardId)
        // The moved-on form (no work slot, no expected speech) takes presentAppCard's short overload.
        let silent = await conversation.toolRouterPresentResultCard(factCard("£3.10"), primary: .done, secondary: nil,
                                                                    replacingWork: nil, expectSpeech: false, visual: .score)
        XCTAssertTrue(silent.sent)
        // The older delegate overload (no visual).
        let plain = await conversation.toolRouterPresentResultCard(factCard("£2.80"), primary: .done, secondary: nil,
                                                                   replacingWork: nil, expectSpeech: true)
        XCTAssertTrue(plain.sent)
    }

    /// Voice state changes while a card is up re-derive the frame from the slot (reads of `snapshot.card`).
    func testVoiceChangesWithACardUp() async {
        let (lens, _) = await makeLens(voice: .listening)
        let sent = await lens.presentAppCard(factCard(), rail: LensRail(.listening, primary: .done), replacingWork: nil,
                                             expectSpeech: true, origin: nil, visual: .fact)
        XCTAssertTrue(sent.sent)
        for state in [VoiceState.hearing, .thinking, .speaking, .listening, .paused(.userPinch), .listening] {
            var v = VoiceLensSnapshot()
            v.voice = state
            lens.voiceChanged(v)
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(lens.availability, .available)
    }
}
