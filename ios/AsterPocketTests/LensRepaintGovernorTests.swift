// STABILITY_SPEC §1, §2.2-§2.3 and §9 "LensRepaintGovernorTests" (Build A package L; A13, A20).
// Pure: the governor, the change classes and LensDisplay's queue merge rule. Times are literals.

import XCTest

final class LensRepaintGovernorTests: XCTestCase {
    // MARK: Frames

    private func state(_ rail: LensRail, note: LensNote? = nil, cls: FrameClass = .micTruth) -> LensFrame {
        LensFrames.state(rail, note: note, cls: cls)
    }
    private var listening: LensFrame { state(LensFrames.listeningRail) }
    private var hearing: LensFrame { state(LensFrames.hearingRail, cls: .cosmetic) }
    private var thinking: LensFrame { state(LensFrames.thinkingRail, cls: .cosmetic) }
    private var speaking: LensFrame { state(LensFrames.speakingRail) }
    private var micOff: LensFrame { state(LensFrames.pausedRail, note: LensFrames.pausedNote) }
    private var card: LensFrame { LensFrames.answer(id: "c_1", hero: "Rain from 3 pm") }

    private func cardWith(_ rail: LensRail, note: LensNote? = nil) -> LensFrame {
        var f = card
        f.rail = rail
        f.note = note
        return f
    }

    private func decide(_ g: inout LensRepaintGovernor, _ next: LensFrame, shown: LensFrame?, inFlight: LensFrame? = nil,
                        waiting: LensFrame? = nil, audio: Bool = false, released: Bool = false, resend: Bool = false,
                        at t: Double) -> LensRepaintGovernor.Decision {
        g.decide(next: next, shown: shown, inFlight: inFlight, waiting: waiting, asterAudio: audio,
                 holdReleased: released, explicitResend: resend, now: t)
    }

    // MARK: Identical

    func testIdenticalToOnScreenIsSkipped() {
        var g = LensRepaintGovernor()
        XCTAssertEqual(decide(&g, listening, shown: listening, at: 10), .skip("identical_onscreen"))
    }

    func testIdenticalToInFlightIsSkipped() {
        var g = LensRepaintGovernor()
        XCTAssertEqual(decide(&g, listening, shown: micOff, inFlight: listening, at: 10), .skip("identical_inflight"))
    }

    func testIdenticalToWaitingIsSkipped() {
        var g = LensRepaintGovernor()
        XCTAssertEqual(decide(&g, speaking, shown: listening, inFlight: thinking, waiting: speaking, at: 10),
                       .skip("identical_waiting"))
    }

    func testIdenticalIgnoresFrameClass() {
        var g = LensRepaintGovernor()
        var other = listening
        other.cls = .content
        XCTAssertEqual(decide(&g, other, shown: listening, at: 10), .skip("identical_onscreen"))
    }

    func testForcedResendStillDedupesInFlight() {
        // Run 3 L58/L75: the governor lets an explicit re-send go; LensDisplay merges it into the
        // identical in-flight job (no second send).
        var g = LensRepaintGovernor()
        let connecting = state(LensFrames.connectingRail)
        XCTAssertEqual(decide(&g, connecting, shown: nil, inFlight: connecting, resend: true, at: 10), .sendNow(.identical))
        XCTAssertEqual(LensQueueMerge.decide(connecting, waiting: nil, inFlight: connecting), .joinInFlight)
    }

    func testShowAgainResendsIdenticalOnScreenCard() {
        var g = LensRepaintGovernor()
        XCTAssertEqual(decide(&g, card, shown: card, resend: true, at: 10), .sendNow(.identical))
        XCTAssertEqual(LensQueueMerge.decide(card, waiting: nil, inFlight: nil), .enqueue)
    }

    func testResendAfterReconnectNotSkipped() {
        // LensDisplay clears `currentFrame` on stop / detach: nothing is on screen to match.
        var g = LensRepaintGovernor()
        XCTAssertEqual(decide(&g, listening, shown: nil, resend: true, at: 10), .sendNow(.content))
    }

    // MARK: Mic truth and Stop entry (T2, T4)

    func testMicOpenAndCloseAreImmediate() {
        var g = LensRepaintGovernor()
        g.noteSent(at: 10)
        XCTAssertEqual(decide(&g, micOff, shown: listening, at: 10.1), .sendNow(.micTruth))
        g.noteSent(at: 10.1)
        XCTAssertEqual(decide(&g, listening, shown: micOff, at: 10.2), .sendNow(.micTruth))
        g.noteSent(at: 10.2)
        XCTAssertEqual(decide(&g, listening, shown: state(LensFrames.connectingRail), at: 10.3), .sendNow(.micTruth))
        XCTAssertEqual(decide(&g, state(LensFrames.reconnectingRail), shown: listening, at: 10.3), .sendNow(.micTruth))
        XCTAssertEqual(decide(&g, LensFrames.offline(), shown: listening, at: 10.3), .sendNow(.content))
    }

    func testMicReopenWhileMicOffInFlightIsSent() {
        // T2: shown Listening, Mic off in flight, the mic reopens: the new Listening equals `shown`
        // but not `effective` (the in-flight Mic off) -> sent at once, never identical_onscreen.
        var g = LensRepaintGovernor()
        g.noteSent(at: 10)
        XCTAssertEqual(decide(&g, listening, shown: listening, inFlight: micOff, at: 10.1), .sendNow(.micTruth))
    }

    func testIdenticalToInFlightButWaitingDiffersSupersedesWaiting() {
        // LensDisplay: Listening in flight, Mic off waiting, the mic reopens -> Listening is the newer
        // truth; the older waiting frame never lands last.
        XCTAssertEqual(LensQueueMerge.decide(listening, waiting: micOff, inFlight: listening), .supersedeWaitingJoinInFlight)
        XCTAssertEqual(LensQueueMerge.decide(micOff, waiting: micOff, inFlight: listening), .joinWaiting)
        XCTAssertEqual(LensQueueMerge.decide(speaking, waiting: micOff, inFlight: listening), .enqueue)
    }

    func testStopEntryImmediateWhenStopNotShown() {
        var g = LensRepaintGovernor()
        g.noteSent(at: 10)
        XCTAssertEqual(decide(&g, speaking, shown: listening, audio: true, at: 10.1), .sendNow(.stopEntry))
    }

    func testSpeakingEntryNotSentWhenCardAlreadyHasStop() {
        // §3.3 expectSpeech: the card went up with Speaking · Stop; audio start derives the same frame.
        var g = LensRepaintGovernor()
        let speakingCard = cardWith(LensFrames.speakingRail)
        XCTAssertEqual(decide(&g, speakingCard, shown: speakingCard, audio: true, at: 10), .skip("identical_onscreen"))
    }

    func testMicClosedSpeakingStopIsImmediate() {
        var g = LensRepaintGovernor()
        g.noteSent(at: 10)
        let micOffTalk = state(LensFrames.pausedRail)
        let micOffStop = state(LensFrames.micOffStopRail)
        XCTAssertEqual(decide(&g, micOffStop, shown: micOffTalk, audio: true, at: 10.1), .sendNow(.stopEntry))
    }

    func testSpeakingEntryOverThinkingStopIsImmediate() {
        var g = LensRepaintGovernor()
        g.noteSent(at: 10)
        XCTAssertEqual(decide(&g, speaking, shown: thinking, audio: true, at: 10.1), .sendNow(.stopEntry))
    }

    func testRouteQualifierAndPinchToStopAreMicTruth() {
        var g = LensRepaintGovernor()
        g.noteSent(at: 10)
        let withRoute = state(LensFrames.listeningRail, note: LensFrames.routeNote("Earbud mic"))
        XCTAssertEqual(decide(&g, withRoute, shown: listening, at: 10.1), .sendNow(.micTruth))
        let pinch = state(LensFrames.speakingRail, note: LensFrames.pinchToStopNote)
        XCTAssertEqual(decide(&g, pinch, shown: speaking, audio: true, at: 10.1), .sendNow(.micTruth))
    }

    // MARK: Cosmetic and rail-only

    func testStateWordIdChangeIsNotContent() {
        XCTAssertEqual(LensChange.classify(from: listening, to: hearing, asterAudio: false), .railCosmetic)
        var stacked = listening
        stacked.stackedRail = true
        XCTAssertNotEqual(LensChange.classify(from: listening, to: stacked, asterAudio: false), .content)
    }

    func testCosmeticAllowsButtonDifferences() {
        let quietToggle = state(LensFrames.listeningRail(quietToggle: true, quiet: false))
        XCTAssertEqual(LensChange.classify(from: quietToggle, to: hearing, asterAudio: false), .railCosmetic)
        XCTAssertEqual(LensChange.classify(from: listening, to: thinking, asterAudio: false), .railCosmetic)
    }

    func testHearingSentOnlyAfter700ms() {
        var g = LensRepaintGovernor()
        g.noteSent(at: 0)
        guard case .sendAt(let at, .railCosmetic) = decide(&g, hearing, shown: listening, at: 51.628) else {
            return XCTFail("Hearing waits")
        }
        XCTAssertEqual(at, 52.328, accuracy: 1e-6)
        // The timer fires and the frame is derived again: still Hearing -> sent.
        XCTAssertEqual(decide(&g, hearing, shown: listening, at: 52.33), .sendNow(.railCosmetic))
    }

    func testListeningBetweenHearingAndThinkingNeverSent() {
        // Run 3: Hearing sent; speech_stopped -> Listening (deriver hysteresis) 52.845; Thinking 53.279.
        var g = LensRepaintGovernor()
        g.noteSent(at: 52.39)
        guard case .sendAt = decide(&g, listening, shown: hearing, at: 52.845) else { return XCTFail("listening must wait") }
        // Patch M2 V10: the entry into Thinking waits 1.2 s (no flash); the Listening candidate is dropped.
        guard case .sendAt(let at, .thinkingEntry) = decide(&g, thinking, shown: hearing, at: 53.279) else {
            return XCTFail("Thinking waits")
        }
        XCTAssertEqual(at, 54.479, accuracy: 1e-6)
    }

    func testThinkingEntryWaits1200msM2() {
        // Patch M2 V10 amends A13 (audit-lens-ui L5a: a ~0.6 s Thinking flash before every reply): the entry goes
        // once Thinking has lasted `thinkingMinDuration` (1.2 s), not subject to the 1.5 s rail interval.
        var g = LensRepaintGovernor()
        g.noteSent(at: 53.2)
        guard case .sendAt(let at, .thinkingEntry) = decide(&g, thinking, shown: listening, at: 53.28) else {
            return XCTFail("Thinking waits")
        }
        XCTAssertEqual(at, 54.48, accuracy: 1e-6)
        XCTAssertEqual(decide(&g, thinking, shown: listening, at: 54.48), .sendNow(.thinkingEntry))
        XCTAssertEqual(LensChange.thinkingEntry.frameClass, .cosmetic, "still held back under 2-button cards")
    }

    func testRailOnlyChangesAtMostEvery1_5s() {
        // Status-note churn: five note changes in 3 s -> at most 2 sends; latest content wins.
        var g = LensRepaintGovernor()
        var shown = state(LensFrames.speakingRail, note: LensNote(nil, "Searching · a", channel: .status))
        g.noteSent(at: 0)
        var sends = 0
        var t = 0.0
        for i in 0..<5 {
            t += 0.6
            let next = state(LensFrames.speakingRail, note: LensNote(nil, "Searching · \(i)", channel: .status))
            switch decide(&g, next, shown: shown, audio: true, at: t) {
            case .sendNow:
                sends += 1
                shown = next
                g.noteSent(at: t)
            case .sendAt(let at, _):
                XCTAssertGreaterThanOrEqual(at, (g.lastSendAt ?? 0) + 1.5 - 1e-9)
            case .skip:
                break
            }
        }
        XCTAssertLessThanOrEqual(sends, 2)
    }

    func testLatestWinsWhenTimerFires() {
        var g = LensRepaintGovernor()
        g.noteSent(at: 0)
        let a = state(LensFrames.listeningRail, note: LensNote(nil, "Searching · a", channel: .status))
        let b = state(LensFrames.listeningRail, note: LensNote(nil, "Searching · b", channel: .status))
        XCTAssertEqual(decide(&g, a, shown: listening, at: 0.5), .sendAt(1.5, .railOther))
        // At fire time the derived frame is b: b is what goes.
        XCTAssertEqual(decide(&g, b, shown: listening, at: 1.5), .sendNow(.railOther))
    }

    func testCardRailStopToDoneIsOneSendAtHoldEnd() {
        var g = LensRepaintGovernor()
        let stopCard = cardWith(LensFrames.speakingRail)
        let doneCard = cardWith(LensRail(.listening, primary: .done))
        g.noteSent(at: 58.52)
        // The hold ended at 64.10 (well past 1.5 s): Stop -> Done is a rail change sent once.
        XCTAssertEqual(decide(&g, doneCard, shown: stopCard, at: 64.10), .sendNow(.railOther))
    }

    func testHearingOverCardKeepsCardRail() {
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = .listening
        s.card = LensCardSlot(card: card, sentAt: 0, pinned: false)
        let atListening = LensFrameDeriver.frame(for: s)
        s.voice.voice = .hearing
        s.voice.addressedTurn = true
        let atHearing = LensFrameDeriver.frame(for: s)
        XCTAssertTrue(LensRepaintGovernor.sameLook(atListening, atHearing), "Hearing over a card derives the same frame")
    }

    func testCosmeticStillHeldBackUnderTwoButtonCard() {
        let twoButton = LensFrames.memoryOffer(id: "m_1", fact: "Sam's flat is 4B")
        XCTAssertTrue(LensSendPolicy.shouldDrop(thinking, current: twoButton))
    }

    func testHoldReleaseExitIsImmediate() {
        var g = LensRepaintGovernor()
        g.noteSent(at: 10)
        // Stop pinched: Speaking -> Listening is railOther, sent at once on the release snapshot.
        XCTAssertEqual(decide(&g, listening, shown: speaking, released: true, at: 10.2), .sendNow(.railOther))
        var h = LensRepaintGovernor()
        h.noteSent(at: 10)
        XCTAssertEqual(decide(&h, listening, shown: speaking, at: 10.2), .sendAt(11.5, .railOther))
    }

    func testHeldMsIsReportedOnce() {
        var g = LensRepaintGovernor()
        g.noteSent(at: 0)
        _ = decide(&g, hearing, shown: listening, at: 1)
        _ = decide(&g, hearing, shown: listening, at: 1.8)
        XCTAssertEqual(g.takeHeldMs(now: 1.8), 800, accuracy: 0.5)
        XCTAssertEqual(g.takeHeldMs(now: 2), 0)
    }

    /// Property: whenever the held `asterAudio` is true, the lens ends on a frame whose primary is
    /// Stop within one send (no delayed frame removes Stop while audio is queued).
    func testNoDelayedFrameRemovesStopWhileAudioQueued() {
        var rng = SeededRandom(seed: 7)
        for _ in 0..<200 {
            var g = LensRepaintGovernor()
            var shown: LensFrame? = listening
            var t = 0.0
            var pending: LensFrame?
            for _ in 0..<30 {
                t += Double(rng.next() % 900) / 1000
                let audio = rng.next() % 2 == 0
                // The deriver always gives Stop while Aster speaks (T4): emulate it.
                let next: LensFrame = audio ? [speaking, cardWith(LensFrames.speakingRail)][Int(rng.next() % 2)]
                    : [listening, hearing, thinking, micOff, cardWith(LensRail(.listening, primary: .done))][Int(rng.next() % 5)]
                switch decide(&g, next, shown: shown, audio: audio, at: t) {
                case .sendNow:
                    shown = next
                    pending = nil
                    g.noteSent(at: t)
                case .sendAt:
                    pending = next
                case .skip:
                    pending = nil
                }
                if audio {
                    XCTAssertEqual(shown?.rail?.primary, .stop, "Stop must be on the lens while Aster speaks")
                    XCTAssertNil(pending.flatMap { $0.rail?.primary == .stop ? nil : $0 })
                }
            }
        }
    }
}

/// A tiny deterministic generator for the property test.
struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}
