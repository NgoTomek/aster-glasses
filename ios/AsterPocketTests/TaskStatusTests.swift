// The one status line for search / research / look (BIG_ROUND_PLAN requirement 4, D9). Owner: V.

import XCTest

final class TaskStatusTests: XCTestCase {
    static let failureCodes = ["transport", "stream_incomplete", "timeout", "search_refused", "invalid_request", "invalid_input",
                               "invalid_arguments", "too_large", "quick_busy", "quick_too_soon", "quick_rate_limited",
                               "quick_hourly_limit", "quick_daily_limit", "quick_disabled", "not_configured", "device_required",
                               "assistant_pair_required", "device_disconnected", "http_401", "no_result", "unknown"]

    private func line(_ kind: TaskStatusKind, _ phase: TaskStatusPhase, topic: String = "trains to Leeds") -> TaskStatusLine {
        TaskStatusLine(id: "c1", kind: kind, phase: phase, topic: topic, startedAt: 0, endedAt: phase == .running ? nil : 1)
    }

    func testEveryFailureCodeMatchesTheProblemCardsTryAgain() {
        for lane in [SearchLane.quick, .research] {
            for code in Self.failureCodes {
                let event = TaskStatusEvent.searchFailed(id: "c1", code: code, lane: lane, at: 1)
                let running = TaskStatusReducer.apply(.started(id: "c1", kind: lane == .quick ? .search : .research,
                                                               topic: "x", at: 0), to: nil)
                let failed = TaskStatusReducer.apply(event, to: running)
                XCTAssertEqual(failed?.phase, .failed(retryable: SearchFailureCopy.forCode(code, lane: lane).retryable),
                               "\(lane) \(code)")
                XCTAssertEqual(failed.map(TaskStatusCopy.offersTryAgain), SearchFailureCopy.forCode(code, lane: lane).retryable)
            }
        }
    }

    func testLookFailuresMatchTheLookProblemCard() {
        for f in CameraFailure.allCases {
            guard case .failed(_, let retryable, _) = TaskStatusEvent.lookFailed(id: "l", failure: f, at: 0) else { return XCTFail() }
            let card: Bool
            if case .card(_, _, _, true) = LookProblems.forFailure(f).lens { card = true } else { card = false }
            XCTAssertEqual(retryable, card, f.rawValue)
        }
    }

    func testLensTextEqualsPhoneTextAndFitsTheMetaBudget() {
        let topics = ["", "trains", "trains to Leeds", "the price of a flat white", String(repeating: "w", count: 40)]
        for kind in TaskStatusKind.allCases {
            for phase in [TaskStatusPhase.running, .done, .failed(retryable: true), .failed(retryable: false)] {
                for t in topics {
                    let raw = line(kind, phase, topic: t)
                    let cut = TaskStatusLine(id: raw.id, kind: kind, phase: phase, topic: TaskStatusReducer.cutTopic(t),
                                             startedAt: 0, endedAt: raw.endedAt)
                    for l in [raw, cut] {
                        XCTAssertEqual(TaskStatusCopy.lensText(l), TaskStatusCopy.phoneText(l))
                        XCTAssertLessThanOrEqual(LensText.visibleLength(TaskStatusCopy.lensText(l)), LensBudget.meta)
                    }
                }
            }
        }
    }

    func testWords() {
        XCTAssertEqual(TaskStatusCopy.lensText(line(.search, .running)), "Searching · trains to Leeds")
        XCTAssertEqual(TaskStatusCopy.lensText(line(.research, .done)), "Research done · trains to Leeds")
        XCTAssertEqual(TaskStatusCopy.lensText(line(.look, .running, topic: "the sign")), "Looking · the sign")
        XCTAssertEqual(TaskStatusCopy.lensText(line(.research, .failed(retryable: true))), "Research failed · trains to Leeds")
        XCTAssertEqual(TaskStatusCopy.lensText(line(.research, .failed(retryable: true), topic: "train times to Leeds")),
                       "Research failed", "the topic is dropped rather than cut")
        XCTAssertFalse(TaskStatusCopy.offersTryAgain(line(.search, .done)))
        XCTAssertFalse(TaskStatusCopy.offersTryAgain(line(.search, .failed(retryable: false))))
    }

    func testReducerKeepsTheNewestTaskOnly() {
        var s = TaskStatusReducer.apply(.started(id: "q1", kind: .search, topic: "weather", at: 0), to: nil)
        s = TaskStatusReducer.apply(.started(id: "r1", kind: .research, topic: "trains", at: 1), to: s)
        XCTAssertEqual(s?.id, "r1")
        // A late result of the older task never overwrites the newer line.
        s = TaskStatusReducer.apply(.finished(id: "q1", at: 2), to: s)
        XCTAssertEqual(s?.id, "r1")
        XCTAssertEqual(s?.phase, .running)
        // A cancel of another task leaves it; its own cancel clears it.
        s = TaskStatusReducer.apply(.cancelled(id: "q1"), to: s)
        XCTAssertNotNil(s)
        s = TaskStatusReducer.apply(.finished(id: "r1", at: 3), to: s)
        XCTAssertEqual(s?.phase, .done)
        XCTAssertEqual(s?.endedAt, 3)
        // A terminal line is not changed again by a late failure.
        s = TaskStatusReducer.apply(.failed(id: "r1", retryable: true, at: 4), to: s)
        XCTAssertEqual(s?.phase, .done)
        XCTAssertNil(TaskStatusReducer.apply(.reset, to: s))
        XCTAssertNil(TaskStatusReducer.apply(.cancelled(id: "r1"), to: s))
    }

    func testTerminalLineLingersThenGoes() {
        let done = line(.search, .done)
        XCTAssertTrue(TaskStatusCopy.isVisible(done, now: 1 + TaskStatusCopy.terminalLinger - 0.1))
        XCTAssertFalse(TaskStatusCopy.isVisible(done, now: 1 + TaskStatusCopy.terminalLinger))
        XCTAssertTrue(TaskStatusCopy.isVisible(line(.search, .running), now: 1_000))
        XCTAssertNotNil(LensFrames.taskStatusNote(done, now: 2))
        XCTAssertNil(LensFrames.taskStatusNote(done, now: 100))
        XCTAssertNil(LensFrames.taskStatusNote(nil, now: 0))
        let note = LensFrames.taskStatusNote(line(.look, .running, topic: "the sign"), now: 0)
        XCTAssertEqual(note?.channel, .status, "the height fit drops it first under a card")
        XCTAssertEqual(note?.glyph, .eye)
        XCTAssertEqual(note?.text, "Looking · the sign")
    }

    func testTopicCutAtAWord() {
        XCTAssertEqual(TaskStatusReducer.cutTopic("the price of a flat white at Pret"), "the price of a flat")
        XCTAssertEqual(TaskStatusReducer.cutTopic(String(repeating: "w", count: 30)), "")
    }
}
