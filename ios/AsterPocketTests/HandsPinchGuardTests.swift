// Wave 2 cloud bridge (P8a; design §5.5 "Pinch guard", crits B3 and B14): the pure pinch guard for decision cards
// (Glasses/Logic/DecisionPinchGuard.swift) and the machine's rule (HandsLensCopy). Synthetic frames and clock values;
// nothing here is hardware-verified [HW H3].

import XCTest

final class HandsPinchGuardTests: XCTestCase {
    private let machine = HandsLensCopy.decisionPinchRule
    private let okRail = LensRail(.listening, primary: .decline, secondary: .approve)
    private let askRail = LensRail(.listening, primary: .choiceA, secondary: .choiceB)

    private func frame(_ id: String, _ rail: LensRail?) -> LensFrame {
        LensFrame(id: id, cls: .content, content: .answer(hero: "Send this?", lines: [], provenance: nil), note: nil,
                  rail: rail, lift: 0)
    }

    func testMachineRuleGuardsEveryDecisionButtonAtOneSecond() {
        let prefix = HandsLensCopy.decisionFramePrefix
        XCTAssertEqual(prefix, "h_")
        XCTAssertEqual(machine.framePrefix, prefix)
        XCTAssertEqual(machine.armDelay, 1.0, "crit B14: a machine question arms like an OK")
        XCTAssertEqual(machine.actions, [.approve, .decline, .choiceA, .choiceB])
        XCTAssertFalse(machine.covers(.cancel, frameId: "h_1"), "the undo card's Cancel is never held back")
        XCTAssertFalse(machine.covers(.approve, frameId: "a_pairing"), "pairing's Approve is not a machine card")
        XCTAssertFalse(machine.covers(.choiceA, frameId: "c_model"), "the model's own choices card")
    }

    /// Crit B3: the arm delay counts from every transmit of the frame, never from its install.
    func testArmsOnEveryTransmit() {
        var guardian = DecisionPinchGuard(rules: [machine])
        guardian.noteTransmit(frame("h_1", okRail), at: 10)
        XCTAssertEqual(guardian.verdict(for: .approve, frameId: "h_1", now: 10.5), .early(sinceMs: 500))
        XCTAssertEqual(guardian.verdict(for: .decline, frameId: "h_1", now: 10.999), .early(sinceMs: 999))
        XCTAssertEqual(guardian.verdict(for: .approve, frameId: "h_1", now: 11), .accepted(sinceMs: 1000))
        // A keep-alive repaint or the rail coming back after speech is a transmit too.
        guardian.noteTransmit(frame("h_1", okRail), at: 11.2)
        XCTAssertEqual(guardian.verdict(for: .approve, frameId: "h_1", now: 11.5), .early(sinceMs: 300))
        XCTAssertEqual(guardian.verdict(for: .approve, frameId: "h_1", now: 12.2), .accepted(sinceMs: 1000))
        XCTAssertTrue(guardian.accepts(.approve, frameId: "h_1", now: 12.2))
        XCTAssertFalse(guardian.accepts(.approve, frameId: "h_1", now: 11.5))
    }

    /// The latest transmit must be this frame, still offering this button.
    func testOnlyTheFrameOnTheLensOfferingTheButton() {
        var guardian = DecisionPinchGuard(rules: [machine])
        guardian.noteTransmit(frame("h_1", okRail), at: 10)
        // Aster speaks over it: the same frame now offers Stop only.
        guardian.noteTransmit(frame("h_1", LensRail(.speaking, primary: .stop)), at: 12)
        XCTAssertEqual(guardian.verdict(for: .approve, frameId: "h_1", now: 14), .notOnLens)
        XCTAssertEqual(guardian.verdict(for: .stop, frameId: "h_1", now: 14), .unguarded, "Stop is not a decision")
        // Another frame replaced it.
        guardian.noteTransmit(frame("h_2", askRail), at: 15)
        XCTAssertEqual(guardian.verdict(for: .approve, frameId: "h_1", now: 17), .notOnLens)
        XCTAssertEqual(guardian.verdict(for: .choiceB, frameId: "h_2", now: 16.2), .accepted(sinceMs: 1200))
        XCTAssertEqual(guardian.verdict(for: .approve, frameId: "h_2", now: 16.2), .notOnLens, "h_2 offers no Approve")
        // A frame this lens never showed, and a lens that shows nothing.
        XCTAssertEqual(guardian.verdict(for: .approve, frameId: "h_unknown", now: 20), .notOnLens)
        guardian.reset()
        XCTAssertEqual(guardian.verdict(for: .choiceA, frameId: "h_2", now: 20), .notOnLens)
        // A fresh guard has seen nothing.
        XCTAssertEqual(DecisionPinchGuard(rules: [machine]).verdict(for: .approve, frameId: "h_1", now: 1), .notOnLens)
    }

    func testUnguardedButtonsAndFramesPassUntouched() {
        var guardian = DecisionPinchGuard(rules: [machine])
        guardian.noteTransmit(frame("h_1", LensRail(.listening, primary: .cancel)), at: 10)
        XCTAssertEqual(guardian.verdict(for: .cancel, frameId: "h_1", now: 10.01), .unguarded)
        XCTAssertEqual(guardian.verdict(for: .approve, frameId: "a_pairing", now: 10.01), .unguarded)
        XCTAssertEqual(guardian.verdict(for: .choiceA, frameId: "c_model", now: 10.01), .unguarded)
        XCTAssertNil(guardian.armDelay(for: .done, frameId: "h_1"))
        XCTAssertTrue(DecisionPinchGuard.Verdict.unguarded.forwards)
        XCTAssertTrue(DecisionPinchGuard.Verdict.accepted(sinceMs: 1000).forwards)
        XCTAssertFalse(DecisionPinchGuard.Verdict.early(sinceMs: 10).forwards)
        XCTAssertFalse(DecisionPinchGuard.Verdict.notOnLens.forwards)
    }

    /// A frame drawn without a rail carries its buttons in its content (pairing): the guard cannot see them.
    func testARaillessFrameMayOfferAnyButton() {
        var guardian = DecisionPinchGuard(rules: [machine])
        guardian.noteTransmit(frame("h_1", nil), at: 10)
        XCTAssertEqual(guardian.verdict(for: .approve, frameId: "h_1", now: 11.5), .accepted(sinceMs: 1500))
    }

    func testTheLongestRuleWinsAndTimesAreWholeMilliseconds() {
        let short = DecisionPinchGuard.Rule(actions: [.approve], framePrefix: nil, armDelay: 0.5)
        var guardian = DecisionPinchGuard(rules: [short, machine])
        XCTAssertEqual(guardian.armDelay(for: .approve, frameId: "h_1"), 1.0)
        XCTAssertEqual(guardian.armDelay(for: .approve, frameId: "x_1"), 0.5)
        guardian.noteTransmit(frame("h_1", okRail), at: 100)
        XCTAssertEqual(guardian.verdict(for: .approve, frameId: "h_1", now: 100.8), .early(sinceMs: 800))
        XCTAssertEqual(DecisionPinchGuard.wholeMs(100.8 - 100), 800)
        XCTAssertEqual(DecisionPinchGuard.wholeMs(.nan), Int(Int32.min), "a broken clock never counts as armed")
        XCTAssertEqual(DecisionPinchGuard.wholeMs(-.infinity), Int(Int32.min))
        XCTAssertEqual(guardian.verdict(for: .approve, frameId: "h_1", now: .nan), .early(sinceMs: Int(Int32.min)))
    }

    /// The tap's own rendition age counts too (a re-send drawn before its SDK call returned).
    func testTheRenditionAgeCounts() {
        var guardian = DecisionPinchGuard(rules: [machine])
        guardian.noteTransmit(frame("h_1", okRail), at: 10)
        XCTAssertEqual(guardian.verdict(for: .approve, frameId: "h_1", now: 12, sinceSendMs: 400), .early(sinceMs: 400))
        XCTAssertEqual(guardian.verdict(for: .approve, frameId: "h_1", now: 12, sinceSendMs: 5000), .accepted(sinceMs: 2000))
    }
}
