// s1025 r2 (item 6, A1) through the REAL ConversationController: the silent-mic watch reached through
// `refreshVoiceState` with injected speech-path evidence (the review: with MicSilenceWatch switched off every host test
// still passed, because they called `micSilent` directly). The speech-path evidence and the audio route are Debug test
// stand-ins; the 25 Oct shape is a ~4 s input start followed by digital zeros while frames keep arriving. Synthetic
// device names only. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class Quality25OctR2MicHostTests: XCTestCase {
    private static let glasses = MicSilenceWatch.Input(name: "Test Glasses", type: "BluetoothHFP", uid: "glasses-uid")
    private static let headphones = MicSilenceWatch.Input(name: "Test Headphones", type: "BluetoothHFP", uid: "phones-uid")

    /// Frames arriving now; the input unit started `startedAgo` s ago and took `startMs`; no non-zero sample since.
    private func silentEvidence(startedAgo: Double, startMs: Double) -> SpeechPathEvidence {
        let now = ProbeClock.monoNs()
        var e = SpeechPathEvidence()
        e.running = true
        e.inputActive = true
        e.lastCaptureFrameNs = now
        e.inputStartedNs = now - UInt64(startedAgo * 1_000_000_000)
        e.lastInputStartMs = startMs
        e.lastNonZeroCaptureNs = 0
        return e
    }

    private func problemCard(_ h: R2BHarness) -> (fact: String, wayOut: String)? {
        if case .problem(_, let fact, let wayOut)? = h.lens.mirror?.frame.content { return (fact, wayOut) }
        return nil
    }

    /// 25 Oct shape with no other headset listed: found through the voice state, the mic closes as a fault, and the
    /// lens, the phone and the one spoken line all say to fold and unfold the glasses.
    func testASilentGlassesMicIsFoundThroughTheVoiceStateAndSaysFoldAndUnfold() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.addOns.micInputRoute = { (Self.glasses, [Self.glasses]) }
        h.realtime.debugSpeechPathEvidenceForTests = silentEvidence(startedAgo: 5, startMs: 4_100)
        h.conversation.refreshVoiceState()
        XCTAssertFalse(h.conversation.gate.isOpen, "the mic closes as a fault")
        XCTAssertEqual(h.conversation.closedAs, .paused(.micLost))
        XCTAssertEqual(h.records("mic_silent").last?.data["other_hfp"], .int(0))
        XCTAssertEqual(h.conversation.notice?.id, "mic_silent")
        XCTAssertEqual(h.conversation.notice?.phoneText, "Aster can't hear the glasses mic. Fold and unfold the glasses.")
        await h.wait { self.problemCard(h) != nil }
        XCTAssertEqual(problemCard(h)?.wayOut, "Fold and unfold the glasses")
        await h.wait { h.creates.contains { h.instructions($0)?.contains("I can't hear you. Fold and unfold the glasses.") == true } }
        XCTAssertTrue(h.creates.contains { h.instructions($0)?.contains("I can't hear you. Fold and unfold the glasses.") == true })
        let window = h.records("mic_silence_window").last?.data
        XCTAssertEqual(window?["fired"], .bool(true), "the gate-open's counts are logged as it closes")
        XCTAssertEqual(window?["start_ms"], .int(4_100))
    }

    /// Another Bluetooth headset is listed: it is named on the phone and the lens says to check other headsets.
    func testWithAnotherHeadsetListedItIsNamed() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.addOns.micInputRoute = { (Self.glasses, [Self.glasses, Self.headphones]) }
        h.realtime.debugSpeechPathEvidenceForTests = silentEvidence(startedAgo: 5, startMs: 4_036)
        h.conversation.refreshVoiceState()
        XCTAssertFalse(h.conversation.gate.isOpen)
        XCTAssertEqual(h.records("mic_silent").last?.data["other_hfp"], .int(1))
        XCTAssertEqual(h.conversation.notice?.phoneText, MicSilenceWatch.phoneText(otherHeadsets: ["Test Headphones"]))
        await h.wait { self.problemCard(h) != nil }
        XCTAssertEqual(problemCard(h)?.wayOut, MicSilenceWatch.lensWayOut)
    }

    /// A quiet working mic (a 300 ms start) with 5 s of zeros never alerts; its gate-open's counts say the slow-start
    /// condition is what kept it quiet.
    func testAQuietWorkingMicNeverAlertsAndItsCountsSaySo() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.addOns.micInputRoute = { (Self.glasses, [Self.glasses]) }
        h.realtime.debugSpeechPathEvidenceForTests = silentEvidence(startedAgo: 5, startMs: 300)
        h.conversation.refreshVoiceState()
        XCTAssertTrue(h.conversation.gate.isOpen, "never an alert after a fast start")
        XCTAssertTrue(h.records("mic_silent").isEmpty)
        h.conversation.pauseMic(cause: .userPinch)
        let window = h.records("mic_silence_window").last?.data
        XCTAssertEqual(window?["fired"], .bool(false))
        XCTAssertEqual(window?["would_fire_without_slow_start"], .bool(true))
        XCTAssertEqual(window?["start_ms"], .int(300))
        XCTAssertEqual(window?["bluetooth_input"], .bool(true))
        XCTAssertEqual(window?["other_hfp"], .int(0))
        if case .double(let longest)? = window?["longest_zero_s"] {
            XCTAssertGreaterThanOrEqual(longest, 4.9)
        } else {
            XCTFail("longest_zero_s is logged")
        }
    }
}
