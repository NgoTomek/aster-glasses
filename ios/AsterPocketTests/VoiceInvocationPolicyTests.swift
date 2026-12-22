// VoiceInvocationPolicy (docs/BUILD_B_PLAN.md §2.3 G1-G4, gaps K4-K6). Owner: G.
// Pure logic only; whether "Hey Meta, start Aster" reaches the app is [HW H15] and needs F-B1.

import XCTest

final class VoiceInvocationPolicyTests: XCTestCase {
    // K5: re-arm backoff 2, 5, 15, 30 s, then stop until a device / setting change.
    func testRearmBackoffThenStops() {
        XCTAssertNil(VoiceInvocationPolicy.rearmDelay(afterFailures: 0))
        XCTAssertEqual(VoiceInvocationPolicy.rearmDelay(afterFailures: 1), 2)
        XCTAssertEqual(VoiceInvocationPolicy.rearmDelay(afterFailures: 2), 5)
        XCTAssertEqual(VoiceInvocationPolicy.rearmDelay(afterFailures: 3), 15)
        XCTAssertEqual(VoiceInvocationPolicy.rearmDelay(afterFailures: 4), 30)
        XCTAssertNil(VoiceInvocationPolicy.rearmDelay(afterFailures: 5))
        XCTAssertNil(VoiceInvocationPolicy.rearmDelay(afterFailures: 50))
    }

    // K5: channel-level errors re-arm; message-level ones leave the stream running.
    func testChannelErrorsRearmMessageErrorsDoNot() {
        for name in ["channelError", "channelNotConnected", "deviceNotFound", "failToSendInitRequest",
                     "initRequestError", "invalidSessionState"] {
            XCTAssertTrue(VoiceInvocationPolicy.rearms(afterError: name), name)
        }
        for name in ["failToSendMessage", "invalidActionMessageProto", "unknownMessageType", "actionFailed", "unknown"] {
            XCTAssertFalse(VoiceInvocationPolicy.rearms(afterError: name), name)
        }
    }

    // K4 / G1: the stream runs only with the setting on AND the Developer Center step confirmed.
    func testStreamRunsOnlyWhenEnabledAndConfigured() {
        func t(_ e: Bool, _ c: Bool, _ sdk: Bool = true, active: String? = "A", known: [String] = ["A", "B"]) -> String? {
            VoiceInvocationPolicy.streamTarget(enabled: e, configured: c, sdkConfigured: sdk, activeDevice: active, knownDevices: known)
        }
        XCTAssertNil(t(false, true))
        XCTAssertNil(t(true, false), "an unconfigured phrase is never listened for")
        XCTAssertNil(t(true, true, false), "SDK not configured")
        XCTAssertEqual(t(true, true), "A")
        XCTAssertEqual(t(true, true, active: nil), "A", "cold launch: first known device before the selector")
        XCTAssertEqual(t(true, true, active: "B"), "B", "the selector wins")
        XCTAssertNil(t(true, true, active: nil, known: []))
    }

    // K4: the copy never says the phrase works while it is not configured, nor that it is proven.
    func testCopyNeverClaimsAnUnconfiguredPhrase() {
        let needs = GlassesStartCopy.voiceStatus(.needsDeveloperCenter)
        XCTAssertTrue(needs.contains("Developer Center"))
        XCTAssertTrue(needs.contains("does nothing"))
        XCTAssertFalse(needs.lowercased().contains("say \u{201C}hey meta"))
        XCTAssertTrue(GlassesStartCopy.voiceStatus(.listening).contains("not yet tested"))
        XCTAssertTrue(GlassesStartCopy.developerFooter.contains("Developer Center"))
        XCTAssertTrue(GlassesStartCopy.developerCenterSteps.contains("app.aster.pocket"))
        XCTAssertTrue(GlassesStartCopy.developerCenterSteps.contains("Voice Invocation permission"))
        XCTAssertEqual(GlassesStartCopy.rowValue(.needsDeveloperCenter, pinch: false), "Voice needs setup")
        XCTAssertEqual(GlassesStartCopy.rowValue(.off, pinch: false), "Off")
        for state in [VoiceInvocationPolicy.SetupState.off, .needsDeveloperCenter, .unavailable] {
            XCTAssertFalse(GlassesStartCopy.voiceStatus(state).hasPrefix("Waiting"), "\(state)")
        }
    }

    // K6: a withdrawn Talk never opens the gate, whatever state the start is in.
    func testWithdrawnTalkNeverOpensTheGate() {
        let phases: [VoiceSessionPhase] = [.off, .ended(.userPhone), .connecting(startedAt: 1), .live,
                                           .reconnecting(attempt: 1, of: 3), .offline]
        for phase in phases {
            let w = VoiceInvocationPolicy.withdrawal(phase: phase, gateOpen: false, pendingTalk: true)
            XCTAssertTrue(w.clearOpenOnConnect, "\(phase)")
            // The connect handler opens only when openGateOnConnect && !talkWithdrawn.
            XCTAssertTrue(w.blocksOpenOnConnect(openGateOnConnect: true, talkWithdrawn: false), "\(phase)")
            XCTAssertFalse(w.micAlreadyOpen)
        }
    }

    func testWithdrawalStagesAndCases() {
        let cold = VoiceInvocationPolicy.withdrawal(phase: .off, gateOpen: false, pendingTalk: true)
        XCTAssertTrue(cold.markWithdrawn, "start() abandons at its first checkpoint")
        XCTAssertEqual(cold.stage, "before_start")
        let nothing = VoiceInvocationPolicy.withdrawal(phase: .off, gateOpen: false, pendingTalk: false)
        XCTAssertEqual(nothing, VoiceInvocationPolicy.Withdrawal(stage: "nothing_pending"))
        let connecting = VoiceInvocationPolicy.withdrawal(phase: .connecting(startedAt: 0), gateOpen: false, pendingTalk: false)
        XCTAssertTrue(connecting.markWithdrawn, "no paid retry, abandon before the call request")
        XCTAssertEqual(connecting.stage, "connecting")
        let live = VoiceInvocationPolicy.withdrawal(phase: .live, gateOpen: false, pendingTalk: false)
        XCTAssertTrue(live.markWithdrawn, "a warm Talk waiting for the audio reclaim must see the withdrawal")
        XCTAssertTrue(live.clearOpenOnConnect)
    }

    // An open mic is never closed by the timeout (the wearer is already talking).
    func testOpenMicIsLeftAlone() {
        let w = VoiceInvocationPolicy.withdrawal(phase: .live, gateOpen: true, pendingTalk: false)
        XCTAssertTrue(w.micAlreadyOpen)
        XCTAssertFalse(w.markWithdrawn)
        XCTAssertFalse(w.clearOpenOnConnect)
        XCTAssertEqual(w.stage, "mic_open")
    }

    func testMicWaitIsEightSeconds() {
        XCTAssertEqual(VoiceInvocationPolicy.micWaitSeconds, 8)
    }
}
