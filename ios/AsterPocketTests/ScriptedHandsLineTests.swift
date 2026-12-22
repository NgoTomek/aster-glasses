// Wave 2 cloud bridge (docs/wave2/cloud-bridge-design.md §1.10; build plan step P5): the phone's own machine lines are
// scripted responses, so their create switches tool use off (Patch M2 C11): a scripted "On it." or "Your machine needs an
// OK on your phone." can never call do_task or task_reply. A machine delivery is not scripted and keeps its tools (the
// origin guard, HandsOriginGuard, refuses do_task and task_reply in it instead). Pure.
// The r2 merge gave them r2's rows (ScriptedLinePolicy): hands_ack is an answer line, dropped as stale after 4 s;
// hands_phone (the OK and the question) is a status line, 10 s; stop everything and resume keep voice_cmd's row (answer,
// 20 s). The coordinator passes each its cause (r2's `stillValid`): the ack holds while its job is open, a phone line while
// its item is still pending (HandsRouterHostTests pins both through the real router).

import XCTest

final class ScriptedHandsLineTests: XCTestCase {
    func testHandsLinesAreScriptedAndMachineDeliveriesKeepTheirTools() {
        for reason in [HandsReason.ack, HandsReason.phoneOK, HandsReason.phoneQuestion, HandsReason.stopAll,
                       HandsReason.resumeMachine, "hands_phone"] {
            XCTAssertTrue(ScriptedResponse.isScripted(reason: reason), reason)
        }
        for reason in [HandsReason.result, HandsReason.question, HandsReason.notice, "hands", "hands_acknowledged",
                       "hands_phoneline", "quick_result", "result_redelivery"] {
            XCTAssertFalse(ScriptedResponse.isScripted(reason: reason), reason)
        }
        XCTAssertEqual(ScriptedResponse.fixedPrefixes.filter { $0.hasPrefix("hands") }, ["hands_ack", "hands_phone"],
                       "one prefix per line class (r2 pins one class and one age per prefix)")
        XCTAssertEqual([HandsReason.ack, HandsReason.phoneOK, HandsReason.phoneQuestion],
                       ["hands_ack", "hands_phone:ok", "hands_phone:question"])
    }

    /// Design §1.10: `hands:ack` answer 4 s; `hands:phone_ok` and `hands:phone_question` status 10 s; `voice_cmd:*` answer
    /// 20 s (the existing prefix).
    func testHandsLinesHaveTheirClassAndAge() {
        let expected: [String: (ScriptedLineClass, Double)] = [
            HandsReason.ack: (.answer, 4), HandsReason.phoneOK: (.status, 10), HandsReason.phoneQuestion: (.status, 10),
            HandsReason.stopAll: (.answer, 20), HandsReason.resumeMachine: (.answer, 20),
        ]
        for (reason, rule) in expected {
            XCTAssertEqual(ScriptedLinePolicy.rule(reason: reason).lineClass, rule.0, reason)
            XCTAssertEqual(ScriptedLinePolicy.rule(reason: reason).maxAge, rule.1, reason)
        }
        // A newer line of a kind replaces the older one (one "On it.", one "needs an OK"); the OK and the question are
        // different lines.
        XCTAssertEqual(ScriptedLinePolicy.family(reason: HandsReason.ack), HandsReason.ack)
        XCTAssertNotEqual(ScriptedLinePolicy.family(reason: HandsReason.phoneOK),
                          ScriptedLinePolicy.family(reason: HandsReason.phoneQuestion))
        var queue = ScriptedLineQueue()
        XCTAssertTrue(queue.add(line(1, HandsReason.phoneOK, at: 0)).isEmpty)
        XCTAssertTrue(queue.add(line(2, HandsReason.ack, at: 0)).isEmpty)
        XCTAssertEqual(queue.add(line(3, HandsReason.ack, at: 1)).map(\.why), [.superseded])
        XCTAssertTrue(queue.add(line(4, HandsReason.phoneQuestion, at: 1)).isEmpty)
        XCTAssertEqual(queue.reasons, [HandsReason.ack, HandsReason.phoneOK, HandsReason.phoneQuestion],
                       "the answer goes first, then the status lines oldest first")
    }

    /// A line still owed past its age is dropped, never said late: "On it." after 4 s, a phone line after 10 s.
    func testAStaleHandsLineIsDroppedNotSaid() {
        let holds: (OwedScriptedLine) -> ScriptedLineCause = { _ in .holds }
        var queue = ScriptedLineQueue()
        queue.add(line(1, HandsReason.ack, at: 0))
        queue.add(line(2, HandsReason.phoneOK, at: 0))
        XCTAssertTrue(queue.prune(now: 3.9, cause: holds).isEmpty)
        XCTAssertEqual(queue.prune(now: 4.1, cause: holds).map { $0.line.reason + " " + $0.why.rawValue },
                       [HandsReason.ack + " stale"])
        XCTAssertTrue(queue.prune(now: 9.9, cause: holds).isEmpty)
        XCTAssertEqual(queue.prune(now: 10.1, cause: holds).map { $0.line.reason + " " + $0.why.rawValue },
                       [HandsReason.phoneOK + " stale"])
        XCTAssertTrue(queue.isEmpty)
    }

    /// r2's `stillValid`: an ack whose job closed, or a phone line whose item was decided, is dropped as cause_gone the next
    /// time the queue is checked, before its age runs out; one whose cause holds stays owed.
    func testACauseGoneDropsAHandsLine() {
        var queue = ScriptedLineQueue()
        queue.add(line(1, HandsReason.ack, at: 0))
        queue.add(line(2, HandsReason.phoneQuestion, at: 0))
        let ackGone: (OwedScriptedLine) -> ScriptedLineCause = { $0.reason == HandsReason.ack ? .gone : .holds }
        XCTAssertEqual(queue.prune(now: 1, cause: ackGone).map(\.why), [.causeGone])
        XCTAssertEqual(queue.reasons, [HandsReason.phoneQuestion])
        XCTAssertNil(queue.next(now: 1, plainOwed: false, cause: { _ in .pending }), "pending: not sent, not dropped")
        XCTAssertEqual(queue.next(now: 1, plainOwed: false, cause: { _ in .holds })?.reason, HandsReason.phoneQuestion)
        XCTAssertEqual(queue.prune(now: 2, cause: { _ in .gone }).map(\.why), [.causeGone])
        XCTAssertTrue(queue.isEmpty)
    }

    private func line(_ id: Int, _ reason: String, at t: Double) -> OwedScriptedLine {
        OwedScriptedLine(id: id, reason: reason, words: "A synthetic machine line.", instructions: nil, requestedAt: t,
                         notBefore: t)
    }
}
