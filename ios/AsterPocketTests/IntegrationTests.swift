// Coordinator tests for the seams changed at integration (2026-10-01): the Connecting word
// (plan D7), the derived working card (§5.10), the send-time fit (P1 contract), and the
// `EarconPlaying.drained` default. Pure code only; nothing here says what the glasses do.

import XCTest

final class IntegrationSeamTests: XCTestCase {
    private func snapshot(_ voice: VoiceState, configure: (inout LensStateSnapshot) -> Void = { _ in }) -> LensStateSnapshot {
        var s = LensStateSnapshot()
        s.voice.voice = voice
        s.availability = .available
        s.now = 100
        configure(&s)
        return s
    }

    // D7: a cold Talk opens the mic only once the call is up, so nothing says "Listening" yet.
    func testConnectingNeverSaysListening() throws {
        XCTAssertEqual(VoiceState.connecting.stateWord, .connecting)
        XCTAssertEqual(StateWord.connecting.text, "Starting", "STABILITY_SPEC §4.1 (Build A)")
        let f = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.connecting)))
        XCTAssertEqual(f.rail?.word, .connecting)
        XCTAssertEqual(f.rail?.primary, .pause, "pinch makes Aster quieter: Pause withdraws the Talk")
        XCTAssertEqual(f.cls, .micTruth)
        XCTAssertEqual(VoiceState.listening.stateWord, .listening)
    }

    func testConnectingUnderACardKeepsTheCardWithTheConnectingWord() throws {
        let card = LensCardSlot(card: LensFrame(id: "c_1", cls: .content,
                                                content: .answer(hero: "Rain from 3 pm", lines: [], provenance: nil),
                                                note: nil, rail: LensRail(.listening, primary: .done)),
                                sentAt: 95, pinned: false)
        let f = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.connecting) { $0.card = card }))
        XCTAssertNotNil(f.content)
        XCTAssertEqual(f.rail?.word, .connecting)
    }

    // §5.10: WORKING shows the app's own words, static, with Hide primary and Cancel secondary.
    func testWorkingStateShowsTheWorkingCard() throws {
        let f = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.working(topic: "train times"))))
        XCTAssertEqual(f.id, LensFrames.workingCardId)
        guard case .working(let text)? = f.content else { return XCTFail("expected the working card") }
        // STABILITY_SPEC §4.4 (Build A): the topic is ellipsized to one row of the conservative table.
        // Patch M4 (visuals-m4 SPEC §5): the voice state's topic is the query: the verb alone.
        XCTAssertEqual(text, "Searching")
        XCTAssertEqual(f.rail?.primary, .hide, "a stray pinch never throws work away")
        XCTAssertEqual(f.rail?.secondary, .cancel)
    }

    func testHiddenWorkingCardLeavesTheWorkingRail() throws {
        let f = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.working(topic: "train times")) {
            $0.workingCardHidden = true
        }))
        XCTAssertNil(f.content)
        XCTAssertEqual(f.rail, LensFrames.workingRail)
    }

    func testWorkingTextIsHeldToItsBudget() throws {
        let f = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.working(topic: "the cheapest direct trains to Leeds tomorrow"))))
        guard case .working(let text)? = f.content else { return XCTFail("expected the working card") }
        XCTAssertLessThanOrEqual(LensText.visibleLength(text), LensBudget.workingText)
        XCTAssertFalse(text.contains("Leeds"), "Patch M4: never the query")
    }

    // P1 contract: every frame is width-cached then height-fitted before submit; fitting twice
    // must not change a frame again (the controller fits frames that the validator already fitted).
    func testSendTimeFitIsIdempotentOverTheCatalogue() {
        var cache = RailWidthCache()
        for frame in LensFrames.specCatalogue() {
            let once = HeightEstimator.fit(cache.apply(frame)).frame
            let twice = HeightEstimator.fit(cache.apply(once)).frame
            XCTAssertEqual(once, twice, "fit changed \(frame.id) twice")
            XCTAssertTrue(HeightEstimator.estimate(once).meetsHardRule, "\(frame.id) breaks the hard height rule")
        }
    }

    // Coordinator change: `drained(timeout:)` joined `EarconPlaying` with a no-op default.
    @MainActor
    func testEarconPlayingDrainedHasADefault() async {
        final class Quiet: EarconPlaying {
            var played: [Earcon] = []
            func play(_ earcon: Earcon) { played.append(earcon) }
            func playFaultClose() { played += [.micClose, .problem] }
        }
        let quiet = Quiet()
        let player: EarconPlaying = quiet
        await player.drained(timeout: 0.1)
        XCTAssertTrue(quiet.played.isEmpty)
    }
}
