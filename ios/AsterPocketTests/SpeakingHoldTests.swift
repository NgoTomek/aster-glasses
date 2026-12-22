// Build A package C: STABILITY_SPEC §2.1 speaking hold (`SpeakingHold`, `SpeakingHoldLog`) and its
// effect on the pure deriver / addressing rules. Owner: C.
//
// Hostless: pure sources only; times are plain seconds on a virtual clock. The controller wiring
// (ConversationController, not in this bundle) feeds these exact calls. Nothing here says anything
// about the glasses, HFP or the player queue on hardware [HW].

import XCTest

final class SpeakingHoldTests: XCTestCase {
    private func speaking(_ h: SpeakingHold, at t: Double, playout: Bool = false, response: Bool = false) -> Bool {
        h.isSpeaking(playoutActive: playout, responseActive: response, now: t)
    }

    /// Run 3: audible to 104.014, drained 104.375, audible again 104.566, server stopped 106.047,
    /// final drain 106.12 → Speaking throughout 102.012–106.42.
    func testBridgesGapWhileServerBufferOpen() {
        var h = SpeakingHold()
        h.serverBuffer(started: true)                       // output_audio_buffer.started ~102.0
        h.playout(active: true, at: 102.012, lastAudibleEnd: nil)
        h.playout(active: false, at: 104.375, lastAudibleEnd: 104.014)
        for t in stride(from: 104.375, to: 104.566, by: 0.02) {
            XCTAssertTrue(speaking(h, at: t, response: true), "gap bridged at \(t)")
        }
        h.playout(active: true, at: 104.566, lastAudibleEnd: nil)
        XCTAssertTrue(speaking(h, at: 105, playout: true))
        h.serverBuffer(started: false)                      // stopped 106.047
        h.playout(active: false, at: 106.12, lastAudibleEnd: 106.0)
        XCTAssertTrue(speaking(h, at: 106.40))
        XCTAssertFalse(speaking(h, at: 106.43), "server confirmed + no response: drain + 0.3 s")
        XCTAssertEqual(h.endCause(responseActive: false, now: 106.43), "server_confirmed")
    }

    func testEndsAtDrainPlus1_2WithoutServerEvents() {
        var h = SpeakingHold()
        h.playout(active: true, at: 10, lastAudibleEnd: nil)
        h.playout(active: false, at: 12, lastAudibleEnd: 11.65)
        XCTAssertTrue(speaking(h, at: 13.19))
        XCTAssertFalse(speaking(h, at: 13.21))
        XCTAssertEqual(h.endCause(responseActive: false, now: 13.21), "drain_tail")
    }

    func testEndsAtDrainPlus0_3WhenServerConfirmedAndNoResponse() {
        var h = SpeakingHold()
        h.serverBuffer(started: true)
        h.playout(active: true, at: 10, lastAudibleEnd: nil)
        h.serverBuffer(started: false)
        h.playout(active: false, at: 12, lastAudibleEnd: nil)
        XCTAssertTrue(speaking(h, at: 12.29))
        XCTAssertFalse(speaking(h, at: 12.31))
        // A response still active keeps the full 1.2 s tail (more audio may follow).
        XCTAssertTrue(speaking(h, at: 12.31, response: true))
        XCTAssertFalse(speaking(h, at: 13.21, response: true))
    }

    func testCapEndsSilentOpenBufferAfter4s() {
        var h = SpeakingHold()
        h.serverBuffer(started: true)
        h.playout(active: true, at: 10, lastAudibleEnd: nil)
        h.playout(active: false, at: 11, lastAudibleEnd: nil)
        XCTAssertTrue(speaking(h, at: 14.9, response: true))
        XCTAssertFalse(speaking(h, at: 15.0, response: true), "never stuck on a silent open buffer")
        XCTAssertEqual(h.endCause(responseActive: true, now: 15.0), "cap")
    }

    func testReleasedImmediatelyOnBargeIn() {
        var h = SpeakingHold()
        h.serverBuffer(started: true)
        h.playout(active: true, at: 10, lastAudibleEnd: nil)
        h.playout(active: false, at: 11, lastAudibleEnd: nil)
        XCTAssertTrue(speaking(h, at: 11.2))
        h.release(.bargeIn)
        XCTAssertFalse(speaking(h, at: 11.2))
        XCTAssertEqual(h.endCause(responseActive: false, now: 11.2), "barge_in")
    }

    func testReleasedOnStop() {
        var h = SpeakingHold()
        h.playout(active: true, at: 10, lastAudibleEnd: nil)
        h.release(.stop)
        // Local samples still queued for a few ms after Stop: the raw player queue wins.
        XCTAssertTrue(speaking(h, at: 10.05, playout: true))
        h.playout(active: false, at: 10.1, lastAudibleEnd: nil)
        XCTAssertFalse(speaking(h, at: 10.1), "the drain after Stop is not held")
        XCTAssertEqual(h.endCause(responseActive: false, now: 10.1), "stop")
    }

    func testReleasedOnBufferCleared() {
        var h = SpeakingHold()
        h.serverBuffer(started: true)
        h.playout(active: true, at: 10, lastAudibleEnd: nil)
        h.playout(active: false, at: 10.5, lastAudibleEnd: nil)
        h.serverBuffer(started: false)
        h.release(.cleared)
        XCTAssertFalse(speaking(h, at: 10.5, response: true))
        XCTAssertFalse(h.serverBufferOpen)
    }

    /// Pause mid-answer, then a 552 ms gap with the server buffer still open: the hold is untouched
    /// by the mic close (there is no mic input to `SpeakingHold` at all), so `Mic off · Stop` stays.
    func testMicCloseDoesNotReleaseHold() {
        var h = SpeakingHold()
        h.serverBuffer(started: true)
        h.playout(active: true, at: 100, lastAudibleEnd: nil)
        // (mic closes here: nothing is called on the hold)
        h.playout(active: false, at: 104.014, lastAudibleEnd: 104.0)
        XCTAssertTrue(speaking(h, at: 104.566, response: true))
        var e = VoiceEvidence()
        e.phase = .live
        e.micGateOpen = false
        e.closedAs = .paused(.userPinch)
        e.asterSpeaking = speaking(h, at: 104.566, response: true)
        XCTAssertEqual(VoiceStateDeriver.derive(e).state, .paused(.userPinch), "the rail word stays Mic off")
        XCTAssertTrue(e.asterSpeaking, "…and Stop stays reachable (speakingWithMicClosed)")
    }

    func testReleasedResetsOnNextAudibleStart() {
        var h = SpeakingHold()
        h.playout(active: true, at: 10, lastAudibleEnd: nil)
        h.release(.stop)
        h.playout(active: false, at: 10.1, lastAudibleEnd: nil)
        h.playout(active: true, at: 20, lastAudibleEnd: nil)
        XCTAssertFalse(h.released)
        h.playout(active: false, at: 21, lastAudibleEnd: nil)
        XCTAssertTrue(speaking(h, at: 22.0), "the next answer gets its full hold")
    }

    /// The follow-up window opens at the REAL drain, so a reply 0.2 s after the drain (inside the
    /// hold tail) is addressed, shows Hearing and releases the hold.
    func testQuickReplyInHoldTailIsAddressed() {
        var h = SpeakingHold()
        var addressing = AddressingPolicy(strict: false)
        h.playout(active: true, at: 50, lastAudibleEnd: nil)
        h.playout(active: false, at: 52, lastAudibleEnd: 51.65)
        addressing.asterFinishedSpeaking(at: 52)              // raw drain side effect
        XCTAssertTrue(speaking(h, at: 52.2))
        let addressed = addressing.lensMayReact(now: 52.2, transcriptSoFar: nil)
        XCTAssertTrue(addressed, "\"Yes\" inside the hold tail is not side talk")
        if addressed { h.release(.bargeIn) }
        var e = VoiceEvidence()
        e.phase = .live
        e.micGateOpen = true
        e.gateOpenedAt = 40
        e.lastFrameAt = 52.1
        e.channelOpen = true
        e.now = 52.2
        e.wearerSpeaking = true
        e.asterSpeaking = speaking(h, at: 52.2)
        XCTAssertEqual(VoiceStateDeriver.derive(e).state, .hearing)
    }

    /// `speechEndedAt` (card TTL) is the real drain: the hold never moves `drainedAt`.
    func testSpeechEndedAtIsRealDrainNotHoldEnd() {
        var h = SpeakingHold()
        h.playout(active: true, at: 10, lastAudibleEnd: nil)
        h.playout(active: false, at: 12, lastAudibleEnd: 11.65)
        XCTAssertEqual(h.drainedAt, 12)
        XCTAssertEqual(h.lastAudibleEnd, 11.65)
        _ = speaking(h, at: 13)
        XCTAssertEqual(h.drainedAt, 12)
    }

    /// The floor (ToolRouter delivery) reads `asterSpeaking`: a mid-answer gap is not a free floor.
    func testFloorNotFreeDuringMidAnswerGap() {
        var h = SpeakingHold()
        h.serverBuffer(started: true)
        h.playout(active: true, at: 10, lastAudibleEnd: nil)
        h.playout(active: false, at: 11, lastAudibleEnd: nil)
        let floorFree = { (t: Double) in !h.isSpeaking(playoutActive: false, responseActive: false, now: t) }
        XCTAssertFalse(floorFree(11.4), "a waiting result is not delivered into a pause inside an answer")
        h.serverBuffer(started: false)
        XCTAssertFalse(floorFree(11.2))
        XCTAssertTrue(floorFree(11.31))
    }

    /// `trackPlayout`'s once-per-answer effects fire once although the raw queue drained twice.
    func testFollowUpWindowStartsOncePerAnswer() {
        var h = SpeakingHold()
        var log = SpeakingHoldLog()
        var events: [SpeakingHoldLog.Event] = []
        func step(_ t: Double, raw: Bool) {
            events += log.update(held: h.isSpeaking(playoutActive: raw, responseActive: true, now: t), rawActive: raw,
                                 serverOpen: h.serverBufferOpen, now: t, endCause: h.endCause(responseActive: true, now: t))
        }
        h.serverBuffer(started: true)
        h.playout(active: true, at: 102.012, lastAudibleEnd: nil); step(102.012, raw: true)
        h.playout(active: false, at: 104.375, lastAudibleEnd: 104.014); step(104.375, raw: false)
        step(104.5, raw: false)
        h.playout(active: true, at: 104.566, lastAudibleEnd: nil); step(104.566, raw: true)
        h.serverBuffer(started: false)
        h.playout(active: false, at: 106.12, lastAudibleEnd: 106.0); step(106.12, raw: false)
        step(107.2, raw: false)
        step(107.4, raw: false)
        XCTAssertEqual(events.filter { $0 == .start }.count, 1)
        XCTAssertEqual(events.compactMap { if case .end = $0 { return 1 } else { return nil } }.count, 1)
        guard case .bridge(let gap, let open)? = events.first(where: { if case .bridge = $0 { return true }; return false }) else {
            return XCTFail("the 104.375-104.566 gap is a bridge")
        }
        XCTAssertEqual(gap, 191)
        XCTAssertTrue(open)
        if case .end(let cause, let held)? = events.last {
            XCTAssertEqual(cause, "drain_tail")
            XCTAssertEqual(held, 5388)
        } else { XCTFail("ends") }
    }

    func testResetForgetsTheOldCall() {
        var h = SpeakingHold()
        h.serverBuffer(started: true)
        h.playout(active: true, at: 10, lastAudibleEnd: nil)
        h.playout(active: false, at: 11, lastAudibleEnd: nil)
        h.reset()
        XCTAssertFalse(speaking(h, at: 11.1))
        XCTAssertEqual(h, SpeakingHold())
    }

    func testDeriverSpeaksFromTheHeldValue() {
        var e = VoiceEvidence()
        e.phase = .live
        e.micGateOpen = true
        e.gateOpenedAt = 100
        e.lastFrameAt = 109.9
        e.channelOpen = true
        e.now = 110
        e.asterSpeaking = true
        XCTAssertEqual(VoiceStateDeriver.derive(e).state, .speaking)
    }
}

/// Build A A13: an addressed end of speech shows Thinking at once; the in-between Listening is never
/// derived. A side-talk turn keeps the withdrawn path. Owner: C.
final class MeasurementThinkingAtOnceTests: XCTestCase {
    private func ended(_ change: (inout VoiceEvidence) -> Void) -> VoiceEvidence {
        var e = VoiceEvidence()
        e.phase = .live
        e.micGateOpen = true
        e.gateOpenedAt = 100
        e.lastFrameAt = 109.95
        e.channelOpen = true
        e.now = 110
        e.awaitingReplySince = 109.95   // speech_stopped 50 ms ago
        change(&e)
        return e
    }

    func testAddressedSpeechStoppedIsThinkingAtOnce() {
        XCTAssertEqual(VoiceStateDeriver.derive(ended { $0.thinkingAtOnce = true }).state, .thinking)
    }

    func testWithoutTheFlagTheHysteresisStays() {
        XCTAssertEqual(VoiceStateDeriver.derive(ended { _ in }).state, .listening)
    }

    func testSideTalkNeverThinks() {
        XCTAssertEqual(VoiceStateDeriver.derive(ended { $0.thinkingAtOnce = true; $0.thinkingWithdrawn = true }).state,
                       .listening)
    }

    func testSpeakingStillWins() {
        XCTAssertEqual(VoiceStateDeriver.derive(ended { $0.thinkingAtOnce = true; $0.asterSpeaking = true }).state, .speaking)
    }
}

// MARK: - Patch M2 C4 (FIX_PLAN rank 10; audit concurrency F3)

final class SpeakingHoldM2Tests: XCTestCase {
    /// fac0e3b5 02:42:02.671: raw playout went inactive, the 30 ms poll had not fed the drain yet, and the
    /// server buffer was still open with 3.1 s to play: the floor read as free for one tick.
    func testRawInactiveBeforeTheDrainIsStillSpeaking() {
        var h = SpeakingHold()
        h.serverBuffer(started: true)
        h.playout(active: true, at: 11.683, lastAudibleEnd: nil)
        // Raw playout reads inactive; no `playout(active:false)` has been fed yet.
        XCTAssertTrue(h.isSpeaking(playoutActive: false, responseActive: false, now: 14.10), "audible fed, not drained")
        h.playout(active: false, at: 14.106, lastAudibleEnd: 14.10)
        XCTAssertTrue(h.isSpeaking(playoutActive: false, responseActive: false, now: 14.2), "server buffer still open")
        h.serverBuffer(started: false)
        XCTAssertFalse(h.isSpeaking(playoutActive: false, responseActive: false, now: 14.5), "server confirmed + 0.3 s")
    }

    func testNoAudioFedIsNotSpeakingAndReleaseClearsIt() {
        var h = SpeakingHold()
        h.serverBuffer(started: true)
        XCTAssertFalse(h.isSpeaking(playoutActive: false, responseActive: true, now: 1), "PM 3: entry is local playout only")
        h.playout(active: true, at: 2, lastAudibleEnd: nil)
        h.release(.stop)
        XCTAssertFalse(h.audibleFed)
        XCTAssertFalse(h.isSpeaking(playoutActive: false, responseActive: false, now: 2.05), "Stop ends it at once")
        h.playout(active: true, at: 3, lastAudibleEnd: nil)
        h.reset()
        XCTAssertFalse(h.isSpeaking(playoutActive: false, responseActive: false, now: 3.05), "a new call starts clear")
    }
}
