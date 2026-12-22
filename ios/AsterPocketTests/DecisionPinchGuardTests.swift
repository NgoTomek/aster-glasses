// Wave 2 capture (C6, pure part): one pinch guard for every decision card (docs/wave2/capture-design.md §2.6 with its
// Critique B3; Wave 2 schedule, shared infrastructure 6). The guard arms from each transmit record, never from the
// card's install, so the first send, a rail coming back from Stop, a resume, a re-create and any re-send each restart
// the arm delay. Only the decision buttons it is given are guarded, each with its own delay (capture: Add, and the
// options on its e_ cards, 0.8 s; the machine's, on its h_ cards: Approve, Decline and its choices, 1.0 s); every other
// button passes untouched. Since the merge with main the guard is the cloud bridge's one guard, and the machine's own
// rule (HandsLensCopy.decisionPinchRule) is pinned in HandsPinchGuardTests.
// `.add` arrives with C5, so these tests guard capture's pick card (choiceA / choiceB on an e_ frame) and, on the
// machine's real h_ prefix, a trimmed copy of its rule (Approve only). C6 adds the two real rules as LensController's
// guard holds them (CaptureCard.pinchRule beside HandsLensCopy.decisionPinchRule) and the decision-card rule
// (DecisionCards). Synthetic frames: only the id and the rail matter to the guard. Nothing here is hardware-verified.

import XCTest

final class DecisionPinchGuardTests: XCTestCase {
    private let captureArm = 0.8
    private let bridgeArm = 1.0
    /// The real prefix of the machine's decision cards (`h_`).
    private let machinePrefix = HandsLensCopy.decisionFramePrefix
    /// Ids in the app's card style: `e_` capture (C5), `c_` the model's cards, and `h_` the machine's decision cards.
    private let card = "e_1a2b3c4d"
    private let modelCard = "c_5e6f7a8b"
    private let bridgeCard = HandsLensCopy.decisionFramePrefix + "9c0d1e2f"

    /// Capture's pick card options on `e_` frames, and the machine's Approve on its `h_` cards (a trimmed copy of its
    /// rule: Approve only).
    private func makeGuard() -> DecisionPinchGuard {
        DecisionPinchGuard(rules: [
            DecisionPinchGuard.Rule(actions: [.choiceA, .choiceB], framePrefix: "e_", armDelay: captureArm),
            DecisionPinchGuard.Rule(actions: [.approve], framePrefix: machinePrefix, armDelay: bridgeArm),
        ])
    }

    private func frame(_ id: String, _ word: StateWord, _ primary: LensAction, _ secondary: LensAction? = nil) -> LensFrame {
        LensFrame(id: id, cls: .content, content: nil, note: nil, rail: LensRail(word, primary: primary, secondary: secondary))
    }

    /// The capture pick card with its decision rail (option 1 focused).
    private func pickCard() -> LensFrame { frame(card, .listening, .choiceA, .choiceB) }

    /// The same card while Aster speaks (T4: `Speaking · Stop`).
    private func speakingCard() -> LensFrame { frame(card, .speaking, .stop) }

    private func approveCard() -> LensFrame { frame(bridgeCard, .listening, .approve, .decline) }

    // MARK: Arming (Critique B3: from every transmit record, never from the install)

    func testArmRestartsOnEveryDecisionSend() {
        var g = makeGuard()
        // First send.
        g.noteTransmit(pickCard(), at: 100)
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 100.3), .early(sinceMs: 300))
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 100.3).logReason, "decision_early")
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 100.8), .accepted(sinceMs: 800))
        // An identical re-send 10 s later re-arms: the first send's age no longer counts.
        g.noteTransmit(pickCard(), at: 110)
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 110.5), .early(sinceMs: 500))
        XCTAssertFalse(g.accepts(.choiceB, frameId: card, now: 110.5))
        XCTAssertTrue(g.accepts(.choiceA, frameId: card, now: 110.9))
        // A resume sends the card again as it was: armed again from that transmit.
        g.noteTransmit(pickCard(), at: 130)
        XCTAssertEqual(g.verdict(for: .choiceB, frameId: card, now: 130.25), .early(sinceMs: 250))
        XCTAssertEqual(g.verdict(for: .choiceB, frameId: card, now: 131), .accepted(sinceMs: 1000))
        // A re-create: the lens showed nothing for a while (reset), then the card is sent again.
        g.reset()
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 140), .notOnLens)
        g.noteTransmit(pickCard(), at: 150)
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 150.2), .early(sinceMs: 200))
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 150.8), .accepted(sinceMs: 800))
        XCTAssertNil(g.verdict(for: .choiceA, frameId: card, now: 150.8).logReason)
    }

    func testSpeakingRailReturnRearms() {
        var g = makeGuard()
        g.noteTransmit(pickCard(), at: 100)
        XCTAssertTrue(g.accepts(.choiceA, frameId: card, now: 104))
        // Aster speaks: the same card goes out with `Speaking · Stop`. Stop passes untouched; the options are not on
        // the lens now, so a pinch reported on them is dropped.
        g.noteTransmit(speakingCard(), at: 105)
        XCTAssertEqual(g.verdict(for: .stop, frameId: card, now: 105.1), .unguarded)
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 105.4), .notOnLens)
        // The options come back when the speech ends and the focus is on option 1 again: the arm starts from this
        // transmit, not from the card's first send 8 s earlier.
        g.noteTransmit(pickCard(), at: 108)
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 108.5), .early(sinceMs: 500))
        XCTAssertEqual(g.verdict(for: .choiceB, frameId: card, now: 108.3), .early(sinceMs: 300))
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 108.8), .accepted(sinceMs: 800))
        // The machine's Approve re-arms the same way after speech, with its own 1.0 s.
        g.noteTransmit(approveCard(), at: 200)
        g.noteTransmit(frame(bridgeCard, .speaking, .stop), at: 202)
        g.noteTransmit(approveCard(), at: 206)
        XCTAssertEqual(g.verdict(for: .approve, frameId: bridgeCard, now: 206.9), .early(sinceMs: 900))
        XCTAssertEqual(g.verdict(for: .approve, frameId: bridgeCard, now: 207), .accepted(sinceMs: 1000))
    }

    func testBoundary() {
        var g = makeGuard()
        // A monotonic clock value, not 0: the comparison must hold away from zero too (whole milliseconds).
        let sent = 86_400.25
        g.noteTransmit(pickCard(), at: sent)
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: sent + 0.79), .early(sinceMs: 790))
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: sent + 0.8), .accepted(sinceMs: 800))
        XCTAssertFalse(g.accepts(.choiceB, frameId: card, now: sent + 0.79))
        XCTAssertTrue(g.accepts(.choiceB, frameId: card, now: sent + 0.8))
        g.noteTransmit(approveCard(), at: sent)
        XCTAssertEqual(g.verdict(for: .approve, frameId: bridgeCard, now: sent + 0.99), .early(sinceMs: 990))
        XCTAssertEqual(g.verdict(for: .approve, frameId: bridgeCard, now: sent + 1.0), .accepted(sinceMs: 1000))
        // A clock that makes no sense never traps and never lets the pinch through.
        XCTAssertFalse(g.accepts(.approve, frameId: bridgeCard, now: .nan))
        XCTAssertFalse(g.accepts(.approve, frameId: bridgeCard, now: -.infinity))
    }

    // MARK: Scope: only the decision buttons it is given

    func testOnlyDecisionActionsAreGuarded() {
        var g = makeGuard()
        g.noteTransmit(pickCard(), at: 100)
        // Positive control: option 1 on the capture card is guarded.
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 100.1), .early(sinceMs: 100))
        // Every other button on the capture card passes exactly as before (Talk, Stop, Pause, Done, Cancel, Undo ...).
        for action in LensAction.allCases where action != .choiceA && action != .choiceB {
            XCTAssertEqual(g.verdict(for: action, frameId: card, now: 100.1), .unguarded, "\(action)")
            XCTAssertNil(g.armDelay(for: action, frameId: card), "\(action)")
        }
        XCTAssertEqual(g.armDelay(for: .choiceB, frameId: card), captureArm)
        // The model's own choice cards (`c_`) keep their behaviour: their options are never guarded.
        g.noteTransmit(frame(modelCard, .listening, .choiceA, .choiceB), at: 200)
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: modelCard, now: 200.05), .unguarded)
        XCTAssertEqual(g.verdict(for: .choiceB, frameId: modelCard, now: 200.05), .unguarded)
        XCTAssertNil(g.armDelay(for: .choiceA, frameId: modelCard))
        // Pairing's Approve (a setup frame with no rail) is not the machine's Approve: untouched.
        let pairing = LensFrame(id: "pairing:123456", cls: .content, content: .pairingApprove(code: "123456"), note: nil, rail: nil)
        g.noteTransmit(pairing, at: 300)
        XCTAssertEqual(g.verdict(for: .approve, frameId: pairing.id, now: 300.05), .unguarded)
        XCTAssertEqual(g.verdict(for: .decline, frameId: pairing.id, now: 300.05), .unguarded)
        XCTAssertEqual(g.armDelay(for: .approve, frameId: bridgeCard), bridgeArm)
        // The voice controls stay unguarded on any frame, so PinchGrace (A20) sees them exactly as before.
        for action in [LensAction.talk, .stop, .pause, .done] {
            XCTAssertTrue(g.accepts(action, frameId: "state:listening", now: 300.05), "\(action)")
            XCTAssertTrue(g.accepts(action, frameId: bridgeCard, now: 300.05), "\(action)")
        }
    }

    func testArmDelayIsPerAction() {
        // Capture's options 0.8 s and the machine's Approve and questions 1.0 s; when two rules cover one button, the
        // longer delay wins.
        var g = DecisionPinchGuard(rules: [
            .init(actions: [.choiceA, .choiceB], framePrefix: "e_", armDelay: 0.8),
            .init(actions: [.approve, .choiceA, .choiceB], framePrefix: machinePrefix, armDelay: 1.0),
            .init(actions: [.choiceA], armDelay: 0.5),
        ])
        XCTAssertEqual(g.armDelay(for: .choiceA, frameId: card), 0.8)
        XCTAssertEqual(g.armDelay(for: .choiceB, frameId: card), 0.8)
        XCTAssertEqual(g.armDelay(for: .choiceA, frameId: bridgeCard), 1.0)
        XCTAssertEqual(g.armDelay(for: .approve, frameId: bridgeCard), 1.0)
        XCTAssertEqual(g.armDelay(for: .choiceA, frameId: modelCard), 0.5)   // only the any-frame rule
        XCTAssertNil(g.armDelay(for: .choiceB, frameId: modelCard))
        XCTAssertNil(g.armDelay(for: .approve, frameId: card))

        g.noteTransmit(pickCard(), at: 100)
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 100.8), .accepted(sinceMs: 800))
        // A machine question on its h_ card: 0.8 s is still early there.
        g.noteTransmit(frame(bridgeCard, .listening, .choiceA, .choiceB), at: 200)
        XCTAssertEqual(g.verdict(for: .choiceB, frameId: bridgeCard, now: 200.8), .early(sinceMs: 800))
        XCTAssertEqual(g.verdict(for: .choiceB, frameId: bridgeCard, now: 201), .accepted(sinceMs: 1000))
        g.noteTransmit(frame(modelCard, .listening, .choiceA, .choiceB), at: 300)
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: modelCard, now: 300.4), .early(sinceMs: 400))
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: modelCard, now: 300.5), .accepted(sinceMs: 500))
        XCTAssertEqual(g.verdict(for: .choiceB, frameId: modelCard, now: 300.1), .unguarded)
    }

    // MARK: What the lens shows now

    func testAnotherFrameOrAClearDisarms() {
        var g = makeGuard()
        // Never sent: the glasses may draw a card before its first send returns, and a pinch then waits for the
        // transmit record.
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 99), .notOnLens)
        g.noteTransmit(pickCard(), at: 100)
        XCTAssertTrue(g.accepts(.choiceA, frameId: card, now: 101))
        // Another frame replaced the card (an answer card): a late pinch on the old options is dropped.
        g.noteTransmit(frame(modelCard, .listening, .talk, .done), at: 102)
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 103), .notOnLens)
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 103).logReason, "decision_not_on_lens")
        XCTAssertNil(g.verdict(for: .choiceA, frameId: card, now: 103).sinceMs)
        XCTAssertFalse(g.accepts(.choiceA, frameId: card, now: 103))
        // Back on the lens: armed from that transmit.
        g.noteTransmit(pickCard(), at: 104)
        XCTAssertEqual(g.verdict(for: .choiceB, frameId: card, now: 104.6).logReason, "decision_early")
        XCTAssertEqual(g.verdict(for: .choiceB, frameId: card, now: 104.6).sinceMs, 600)
        XCTAssertNil(g.verdict(for: .choiceB, frameId: card, now: 104.9).logReason)
        XCTAssertEqual(g.verdict(for: .choiceB, frameId: card, now: 104.9).sinceMs, 900)
        // Cleared (lens off, hidden or stopped): nothing to pinch until the next transmit.
        g.reset()
        XCTAssertEqual(g.verdict(for: .choiceB, frameId: card, now: 110), .notOnLens)
        // A decision frame without a rail draws its buttons in its content (as pairing does); the guard cannot see
        // them, so it arms on the frame's transmit alone.
        let railless = LensFrame(id: bridgeCard, cls: .content, content: .pairingApprove(code: "123456"), note: nil, rail: nil)
        g.noteTransmit(railless, at: 120)
        XCTAssertEqual(g.verdict(for: .approve, frameId: bridgeCard, now: 120.5), .early(sinceMs: 500))
        XCTAssertEqual(g.verdict(for: .approve, frameId: bridgeCard, now: 121), .accepted(sinceMs: 1000))
    }

    func testPinchOnASendStillInFlightIsEarly() {
        // The clicked rendition's own age (LensActionTap.sinceSendMs, from that send's start) counts too: a re-send the
        // glasses drew before its SDK call returned has no transmit record yet, but a pinch on it is still too early.
        var g = makeGuard()
        g.noteTransmit(pickCard(), at: 100)
        // 10 s later the card is sent again (a resume) and the pinch lands on the new rendition 300 ms after that
        // send started, before the send returned.
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 110.3, sinceSendMs: 300), .early(sinceMs: 300))
        // A pinch on the rendition that has been up for 10 s still counts.
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 110.3, sinceSendMs: 10_300), .accepted(sinceMs: 10_300))
        // Once the record arrives, the transmit decides (a send completes after it starts).
        g.noteTransmit(pickCard(), at: 110.4)
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 110.9, sinceSendMs: 600), .early(sinceMs: 500))
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: card, now: 111.2, sinceSendMs: 900), .accepted(sinceMs: 800))
        // An unknown send age (an old nonce): the transmit alone decides.
        XCTAssertTrue(g.accepts(.choiceA, frameId: card, now: 111.2, sinceSendMs: nil))
        // Unguarded buttons ignore it.
        XCTAssertEqual(g.verdict(for: .stop, frameId: card, now: 111.2, sinceSendMs: 0), .unguarded)
    }
}

// MARK: - Wave 2 capture C6: the rules in LensController's one guard, and which cards wait for a decision

extension DecisionPinchGuardTests {
    /// LensController's guard holds the machine's rule (HandsLensCopy.decisionPinchRule) and capture's (CaptureCard.pinchRule,
    /// pinned in CaptureLensTests) side by side: Add and the picks on `e_` cards at 0.8 s, the machine's buttons on `h_`
    /// cards at 1.0 s, and nothing else.
    func testCaptureAndMachineRulesInTheOneGuard() {
        var g = DecisionPinchGuard(rules: [HandsLensCopy.decisionPinchRule, CaptureCard.pinchRule])
        g.noteTransmit(frame(card, .listening, .add, .cancel), at: 100)
        XCTAssertEqual(g.verdict(for: .add, frameId: card, now: 100.79), .early(sinceMs: 790))
        XCTAssertEqual(g.verdict(for: .add, frameId: card, now: 100.8), .accepted(sinceMs: 800))
        XCTAssertEqual(g.verdict(for: .cancel, frameId: card, now: 100.1), .unguarded)
        XCTAssertEqual(g.armDelay(for: .add, frameId: card), captureArm)
        XCTAssertEqual(g.armDelay(for: .choiceA, frameId: card), captureArm)
        XCTAssertEqual(g.armDelay(for: .choiceB, frameId: card), captureArm)
        XCTAssertEqual(g.armDelay(for: .choiceA, frameId: bridgeCard), bridgeArm)
        XCTAssertEqual(g.armDelay(for: .approve, frameId: bridgeCard), bridgeArm)
        XCTAssertNil(g.armDelay(for: .add, frameId: bridgeCard), "no Add on the machine's cards")
        XCTAssertNil(g.armDelay(for: .approve, frameId: card), "no Approve on capture's")
        XCTAssertNil(g.armDelay(for: .add, frameId: modelCard))
        XCTAssertNil(g.armDelay(for: .choiceA, frameId: modelCard), "the model's own choices stay unguarded")
        for action in LensAction.allCases where ![LensAction.add, .choiceA, .choiceB].contains(action) {
            XCTAssertNil(g.armDelay(for: action, frameId: card), "\(action)")
        }
        // The machine's question at 0.8 s is still early on its h_ card.
        g.noteTransmit(frame(bridgeCard, .listening, .choiceA, .choiceB), at: 200)
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: bridgeCard, now: 200.8), .early(sinceMs: 800))
        XCTAssertEqual(g.verdict(for: .choiceA, frameId: bridgeCard, now: 201), .accepted(sinceMs: 1000))
    }

    /// The one rule LensController.decisionCardUp and ToolRouter's job delivery gate read (DecisionCards): the machine's cards
    /// by their `h_` id, and a capture card that asks (Add, a pick); never one that reads or only confirms.
    func testDecisionCardsAreTheMachinesAndCaptureCardsThatAsk() {
        let item = CaptureCard.Item(date: "Sat 31 Oct", time: "10:00–18:00", start: "10:00", title: "Hackathon")
        func capture(_ stage: CaptureCard.Stage) -> LensContent {
            .capture(CaptureCard(stage: stage, want: .calendar, label: "Label", items: stage == .reading ? [] : [item, item]))
        }
        XCTAssertTrue(DecisionCards.isDecision(frameId: card, content: capture(.confirm)))
        XCTAssertTrue(DecisionCards.isDecision(frameId: card, content: capture(.choose)))
        for stage in [CaptureCard.Stage.reading, .added, .removed, .deferred] {
            XCTAssertFalse(DecisionCards.isDecision(frameId: card, content: capture(stage)), "\(stage)")
        }
        let answer = LensContent.answer(hero: "Send this?", lines: [], provenance: nil)
        XCTAssertTrue(DecisionCards.isDecision(frameId: bridgeCard, content: answer))
        XCTAssertTrue(DecisionCards.isDecision(frameId: bridgeCard, content: nil))
        XCTAssertFalse(DecisionCards.isDecision(frameId: "a_1a2b3c4d", content: answer))
        XCTAssertFalse(DecisionCards.isDecision(frameId: modelCard,
                                                content: .choices(prompt: "Which?", options: ["8:10", "8:40"], page: 0)))
        XCTAssertFalse(DecisionCards.isDecision(frameId: "state:listening", content: nil))
    }
}
