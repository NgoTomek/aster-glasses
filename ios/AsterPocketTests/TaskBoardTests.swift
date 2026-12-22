// Build B package T (docs/BUILD_B_PLAN.md §3.2-§3.4; TASKS_RESEARCH_MEETINGS_SPEC §10.2): the task board,
// titles, the panel / phone / context words, the task tools' outputs and the memo task. Pure; times are
// literals.

import XCTest

final class TaskBoardTests: XCTestCase {
    private func start(_ b: TaskBoard, _ id: String, _ kind: TaskKind = .quick, _ query: String = "weather Leeds",
                       at t: Double = 0, promotedFrom: String? = nil) -> TaskBoard {
        // Patch M4 (SPEC §5): a board title is the tool's `label`, never the query. These panel tests stand for a
        // model that labels its tasks the way `TaskTitle.make` shortens a query; no label -> the kind word.
        b.apply(.started(id: id, kind: kind, query: query, at: t, promotedFrom: promotedFrom))
            .labelled(id, label: kind == .memo || promotedFrom != nil ? nil : TaskTitle.make(query, kind: kind))
    }

    // MARK: Board

    func testNumbersInStartOrderAndNeverReused() {
        var b = TaskBoard()
        b = start(b, "a")
        b = start(b, "b", .longerLook)
        b = b.apply(.cancelled(id: "a", reason: .wearer, at: 1))
        b = b.apply(.tick(at: 100))
        b = start(b, "c", at: 101)
        XCTAssertEqual(b.items.map(\.number), [2, 3])
        XCTAssertEqual(b.task(number: 3)?.id, "c")
        XCTAssertNil(b.task(number: 1))
    }

    func testTwoQuickChecksBothRunAndNothingCancelsAnother() {
        var b = TaskBoard()
        b = start(b, "q1", at: 0)
        b = start(b, "q2", at: 2)
        XCTAssertEqual(b.running.map(\.id), ["q1", "q2"])
        b = b.apply(.finished(id: "q2", result: TaskResultRef(key: "q2"), at: 4))
        b = b.apply(.finished(id: "q1", result: TaskResultRef(key: "q1"), at: 5))
        XCTAssertEqual(b.items.map(\.state), [.done, .done])
    }

    func testFourthTaskIsNotAdmittedButALookReplacingALookIs() {
        var b = TaskBoard()
        b = start(b, "a")
        b = start(b, "b", .longerLook)
        XCTAssertTrue(b.admits(.look))
        b = start(b, "c", .look)
        XCTAssertFalse(b.admits(.quick))
        XCTAssertFalse(b.admits(.longerLook))
        XCTAssertTrue(b.admits(.look), "a new look replaces the running look (one camera)")
        XCTAssertTrue(b.admits(.memo), "a memo is the wearer's act, never refused by the board")
        b = b.apply(.finished(id: "a", result: nil, at: 3))
        XCTAssertTrue(b.admits(.quick))
        XCTAssertEqual(TaskLimits.maxRunning, 3)
    }

    func testLateAndDuplicateEventsAreIgnored() {
        var b = start(TaskBoard(), "a")
        b = b.apply(.finished(id: "a", result: nil, at: 2))
        let done = b
        XCTAssertEqual(b.apply(.failed(id: "a", code: "timeout", retryable: true, at: 3)), done)
        XCTAssertEqual(b.apply(.cancelled(id: "a", reason: .wearer, at: 3)), done)
        XCTAssertEqual(b.apply(.finished(id: "zzz", result: nil, at: 3)), done)
        XCTAssertEqual(b.apply(.hint(id: "a", .stillChecking)), done)
        XCTAssertEqual(start(b, "a").items.count, 1, "a second start for the same id is ignored")
    }

    func testRetention() {
        var b = TaskBoard()
        b = start(b, "opened", at: 0)
        b = start(b, "unopened", at: 0)
        b = start(b, "failed", at: 0)
        b = b.apply(.finished(id: "opened", result: nil, at: 10))
        b = b.apply(.opened(id: "opened"))
        b = b.apply(.finished(id: "unopened", result: nil, at: 10))
        b = b.apply(.failed(id: "failed", code: "timeout", retryable: true, at: 10))
        b = b.apply(.tick(at: 39))
        XCTAssertEqual(b.items.count, 3)
        b = b.apply(.tick(at: 40))
        XCTAssertNil(b.task(id: "failed"), "failed lines stay 30 s")
        b = b.apply(.tick(at: 69))
        XCTAssertNotNil(b.task(id: "opened"))
        b = b.apply(.tick(at: 70))
        XCTAssertNil(b.task(id: "opened"), "opened + 60 s")
        b = b.apply(.tick(at: 609))
        XCTAssertNotNil(b.task(id: "unopened"))
        b = b.apply(.tick(at: 610))
        XCTAssertNil(b.task(id: "unopened"), "unopened 10 min after it finished")
        XCTAssertEqual(b.expiredNumbers, [1, 2, 3])
    }

    func testCancelledLinesLeaveEverySurfaceAtOnce() {
        var b = start(TaskBoard(), "a")
        b = b.apply(.cancelled(id: "a", reason: .wearer, at: 1))
        XCTAssertTrue(b.visible.isEmpty)
        XCTAssertTrue(TaskCopy.panelLines(b.items, now: 1).isEmpty)
        XCTAssertTrue(TaskLines.render(b.items, now: 1).isEmpty)
        XCTAssertNotNil(b.task(number: 1), "kept briefly so the number still resolves")
    }

    func testPromotionKeepsTheSameNumber() {
        var b = start(TaskBoard(), "q1", .quick, "trains to Leeds", at: 0)
        b = start(b, "q2", .quick, at: 1)
        b = start(b, "promoted_q1", .longerLook, "trains to Leeds", at: 12, promotedFrom: "q1")
        XCTAssertEqual(b.items.map(\.id), ["promoted_q1", "q2"])
        XCTAssertEqual(b.task(id: "promoted_q1")?.number, 1)
        XCTAssertEqual(b.task(id: "promoted_q1")?.kind, .longerLook)
        XCTAssertEqual(b.nextNumber, 3)
        XCTAssertEqual(b.running.count, 2)
    }

    func testResetEmptiesTheBoardAndRestartsNumbers() {
        var b = start(start(TaskBoard(), "a"), "b")
        b = b.apply(.reset)
        XCTAssertTrue(b.items.isEmpty)
        XCTAssertEqual(start(b, "c").items.first?.number, 1)
    }

    func testNewestUnopenedIsTheOpenTarget() {
        var b = start(start(TaskBoard(), "a"), "b")
        b = b.apply(.finished(id: "a", result: TaskResultRef(key: "a"), at: 5))
        b = b.apply(.finished(id: "b", result: TaskResultRef(key: "b"), at: 6))
        XCTAssertEqual(b.newestUnopened?.id, "b")
        b = b.apply(.opened(id: "b"))
        XCTAssertEqual(b.newestUnopened?.id, "a")
    }

    // MARK: Titles (spec §1.2)

    func testTitles() {
        XCTAssertEqual(TaskTitle.make("trains to Leeds on Friday morning", kind: .longerLook), "Trains to Leeds")
        XCTAssertEqual(TaskTitle.make("best noise cancelling earbuds under £200", kind: .longerLook), "Best noise")
        XCTAssertEqual(TaskTitle.make("what's the weather in Leeds?", kind: .quick), "Weather in Leeds")
        XCTAssertEqual(TaskTitle.make("can you look into the cheapest flights", kind: .longerLook), "Cheapest flights")
        XCTAssertEqual(TaskTitle.make("Supercalifragilisticexpialidocious facts", kind: .quick), "Quick check")
        XCTAssertEqual(TaskTitle.make("", kind: .longerLook), "Longer look")
        for query in ["how much is a flat white at Pret near Kings Cross", "a b c d e f g h i j k l m n o p"] {
            let title = TaskTitle.make(query, kind: .quick)
            XCTAssertLessThanOrEqual(title.count, TaskLimits.titleMaxCharacters, title)
            XCTAssertFalse(title.isEmpty)
        }
    }

    // MARK: Panel lines (§3.4)

    private func board3() -> TaskBoard {
        var b = TaskBoard()
        b = start(b, "q", .quick, "weather Leeds", at: 0)
        b = start(b, "l", .longerLook, "trains to Leeds on Friday", at: 1)
        b = start(b, "k", .look, "the sign", at: 2)
        return b
    }

    func testPanelOrderGlyphsAndTails() {
        var b = board3()
        b = b.apply(.finished(id: "q", result: TaskResultRef(key: "q"), at: 4))
        b = start(b, "m", .memo, "voice memo", at: 5)
        let lines = TaskCopy.panelLines(b.items, now: 30)
        XCTAssertEqual(lines.map(\.taskId), ["m", "l", "k"], "memo first, running oldest first; the 4th is +1")
        XCTAssertEqual(lines[0].text, "\u{25CF} REC \u{00B7} Voice memo")
        XCTAssertEqual(lines[1].text, "Trains to Leeds")
        XCTAssertEqual(lines[1].glyph, .globeWesternHemisphere)
        XCTAssertEqual(lines[2].glyph, .eye)
        XCTAssertEqual(lines[2].text, "Sign \u{00B7} +1")
        for line in lines { XCTAssertLessThanOrEqual(line.text.count, TaskLimits.lineMaxCharacters) }
    }

    func testDoneNewestFirstThenFailed() {
        var b = TaskBoard()
        b = start(b, "a", .quick, "weather Leeds", at: 0)
        b = start(b, "b", .quick, "score Arsenal", at: 0)
        b = start(b, "c", .longerLook, "trains York", at: 0)
        b = b.apply(.failed(id: "c", code: "timeout", retryable: true, at: 3))
        b = b.apply(.finished(id: "a", result: TaskResultRef(key: "a"), at: 4))
        b = b.apply(.finished(id: "b", result: TaskResultRef(key: "b"), at: 5))
        let lines = TaskCopy.panelLines(b.items, now: 6)
        XCTAssertEqual(lines.map(\.taskId), ["b", "a", "c"])
        XCTAssertEqual(lines.map(\.glyph), [.checkmarkCircle, .checkmarkCircle, .exclamationTriangle])
        XCTAssertEqual(lines[2].text, "Trains York \u{00B7} failed")
        b = b.apply(.opened(id: "b"))
        XCTAssertEqual(TaskCopy.panelLines(b.items, now: 6).map(\.taskId), ["a", "c"], "opened lines leave the panel")
    }

    func testElapsedIsCoarseAndStillCheckingReplacesIt() {
        var b = start(TaskBoard(), "l", .longerLook, "trains to Leeds", at: 0)
        XCTAssertEqual(TaskCopy.panelLines(b.items, now: 59)[0].text, "Trains to Leeds")
        XCTAssertEqual(TaskCopy.panelLines(b.items, now: 60)[0].text, "Trains to Leeds \u{00B7} 1m")
        XCTAssertEqual(TaskCopy.panelLines(b.items, now: 179)[0].text, "Trains to Leeds \u{00B7} 2m")
        b = start(b, "q", .quick, "weather Leeds", at: 0)
        b = b.apply(.hint(id: "q", .stillChecking))
        XCTAssertEqual(TaskCopy.panelLines(b.items, now: 9)[1].text, "Weather Leeds \u{00B7} still checking")
    }

    func testLineBudgetDropsTheTailFirstNeverMidWord() {
        XCTAssertEqual(TaskCopy.line(title: "Cheapest flights London", tail: "still checking"), "Cheapest flights London")
        XCTAssertEqual(TaskCopy.line(title: "a very long title that cannot fit at all here", tail: nil),
                       "a very long title that cannot fit")
        XCTAssertEqual(TaskCopy.line(title: "Cheapest flights London", tail: "+2"), "Cheapest flights London \u{00B7} +2")
    }

    func testSummaryNote() {
        var b = board3()
        XCTAssertEqual(TaskCopy.summaryNote(b.items, now: 3), "3 running")
        b = b.apply(.finished(id: "q", result: TaskResultRef(key: "q"), at: 4))
        XCTAssertEqual(TaskCopy.summaryNote(b.items, now: 5), "2 running \u{00B7} 1 ready")
        XCTAssertEqual(TaskCopy.summaryGlyph(b.items), .globeWesternHemisphere)
        XCTAssertNil(TaskCopy.summaryNote([], now: 0))
    }

    // MARK: Phone rows

    func testPhoneRowsActions() {
        var b = board3()
        b = b.apply(.finished(id: "q", result: TaskResultRef(key: "q"), at: 4))
        b = b.apply(.failed(id: "l", code: "timeout", retryable: true, at: 25))
        let rows = TaskCopy.phoneRows(b.items, now: 30)
        let byId = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        XCTAssertEqual(byId["q"]?.actions, [.open])
        XCTAssertEqual(byId["q"]?.state, "Ready")
        XCTAssertEqual(byId["l"]?.actions, [.tryAgain])
        XCTAssertEqual(byId["l"]?.state, "Took too long")
        XCTAssertEqual(byId["k"]?.actions, [], "a look is cancelled by its own Cancel")
        XCTAssertEqual(byId["k"]?.elapsed, "28 s")
        let running = TaskCopy.phoneRow(start(TaskBoard(), "x", .longerLook, at: 0).items[0], now: 75)
        XCTAssertEqual(running.actions, [.cancel])
        XCTAssertEqual(running.elapsed, "1 min")
        XCTAssertEqual(running.state, "Taking a longer look")
    }

    // MARK: Context lines (§3.1)

    func testTaskLinesFormat() {
        var b = TaskBoard()
        b = start(b, "a", .longerLook, "trains Leeds Friday", at: 0)
        b = start(b, "b", .quick, "weather Leeds", at: 10)
        b = start(b, "c", .quick, "score Arsenal", at: 10)
        b = b.apply(.finished(id: "b", result: TaskResultRef(key: "b"), at: 14))
        b = b.apply(.finished(id: "c", result: TaskResultRef(key: "c"), at: 15))
        b = b.apply(.opened(id: "c"))
        XCTAssertEqual(TaskLines.render(b.items, now: 40), [
            "Tasks (oldest first):",
            "Task 1 longer look \"trains Leeds Friday\" \u{2014} running 40 s.",
            "Task 2 quick check \"weather Leeds\" \u{2014} done, not yet given.",
            "Task 3 quick check \"score Arsenal\" \u{2014} done, given.",
        ])
        b = b.apply(.failed(id: "a", code: "search_timeout", retryable: true, at: 41))
        XCTAssertEqual(TaskLines.render(b.items, now: 42)[1],
                       "Task 1 longer look \"trains Leeds Friday\" \u{2014} failed (took too long), can retry.")
    }

    func testTaskLinesKeepTheMemoAndDropGivenFirst() {
        var b = TaskBoard()
        for (i, id) in ["a", "b", "c", "d"].enumerated() {
            b = start(b, id, .quick, "query \(id)", at: Double(i))
            b = b.apply(.finished(id: id, result: nil, at: Double(i) + 1))
        }
        b = b.apply(.opened(id: "a"))
        b = start(b, "m", .memo, "voice memo", at: 0)
        let lines = TaskLines.render(b.items, now: 180)
        XCTAssertEqual(lines.count, 1 + TaskLines.maxTaskLines)
        XCTAssertFalse(lines.contains { $0.contains("\"query a\"") }, "a given answer drops first")
        XCTAssertEqual(lines.last, "Memo: recording 3 min, your voice only.")
    }

    // MARK: Tool outputs (§3.3.3)

    func testStartedAndTooManyOutputs() {
        XCTAssertEqual(TaskToolOutput.started(number: 2, note: "n"), ["status": "started", "task": 2, "note": "n"])
        XCTAssertEqual(TaskToolOutput.tooMany(board3()), ["error": "too_many_tasks", "running": [1, 2, 3]])
    }

    func testCancelTaskDecisions() {
        var b = board3()
        b = b.apply(.finished(id: "q", result: nil, at: 4))
        XCTAssertEqual(TaskToolOutput.cancel(b, arguments: #"{"task":2}"#), .cancel(id: "l", number: 2))
        XCTAssertEqual(TaskToolOutput.cancel(b, arguments: #"{"task":1}"#),
                       .refuse(["cancelled": false, "error": "not_running", "state": "done"]))
        XCTAssertEqual(TaskToolOutput.cancel(b, arguments: #"{"task":9}"#), .refuse(["error": "no_such_task"]))
        XCTAssertEqual(TaskToolOutput.cancel(b, arguments: #"{"task":0}"#), .refuse(["error": "invalid_arguments"]))
        if case .refuse(let output) = TaskToolOutput.cancel(b, arguments: #"{"task":3}"#) {
            XCTAssertEqual(output["error"], "not_cancellable")
        } else {
            XCTFail("a look is not cancelled by cancel_task")
        }
    }

    func testTaskResultDecisions() {
        var b = board3()
        var store = TaskResultStore()
        let result = QuickSearchResult(answer: "Light rain from 3 pm.", facts: ["Rain from 3 pm"], unsure: false,
                                       sources: [], live: false, searched: true, model: "gpt-6-luna", serviceTier: nil,
                                       elapsedMs: 900)
        store.put(.answer(query: "weather Leeds", result: result), key: "q", at: 4)
        b = b.apply(.finished(id: "q", result: TaskResultRef(key: "q"), at: 4))
        XCTAssertEqual(TaskToolOutput.result(b, store: store, arguments: #"{"task":1}"#, now: 10),
                       .result(id: "q", number: 1, .answer(query: "weather Leeds", result: result)))
        XCTAssertEqual(TaskToolOutput.result(b, store: store, arguments: #"{"task":2}"#, now: 41),
                       .reply(["state": "running", "seconds": 40]))
        XCTAssertEqual(TaskToolOutput.result(b, store: store, arguments: #"{"task":7}"#, now: 10), .reply(["error": "no_such_task"]))
        // After 10 min the RAM copy is gone: "expired", and the model offers to look again.
        XCTAssertEqual(TaskToolOutput.result(b, store: store, arguments: #"{"task":1}"#, now: 605), .reply(["error": "expired"]))
        b = b.apply(.tick(at: 700))
        XCTAssertEqual(TaskToolOutput.result(b, store: store, arguments: #"{"task":1}"#, now: 700), .reply(["error": "expired"]))
    }

    /// Crash fix (24 Oct): a whole-number `task` too big for an Int (1e300, 1e19) went through `Int(d)` and trapped in
    /// cancel_task / task_result. It is now a number outside 1-99 like 0 or 100: it names no task and gets their answer
    /// (`invalid_arguments`). Synthetic arguments.
    func testHugeTaskNumberNamesNoTaskNeverATrap() {
        var b = board3()
        b = b.apply(.finished(id: "q", result: nil, at: 4))
        let store = TaskResultStore()
        for raw in ["1e300", "-1e300", "1e19", "-1e19", "9.3e18", "100", "0", "2.5"] {
            let json = #"{"task":"# + raw + "}"
            XCTAssertNil(TaskToolOutput.number(json), json)
            XCTAssertEqual(TaskToolOutput.cancel(b, arguments: json), .refuse(["error": "invalid_arguments"]), json)
            XCTAssertEqual(TaskToolOutput.result(b, store: store, arguments: json, now: 10), .reply(["error": "invalid_arguments"]), json)
        }
        // Task numbers in range read as before, also written as a decimal.
        XCTAssertEqual(TaskToolOutput.number(#"{"task":2}"#), 2)
        XCTAssertEqual(TaskToolOutput.number(#"{"task":2.0}"#), 2)
        XCTAssertEqual(TaskToolOutput.number(#"{"task":99}"#), 99)
        XCTAssertEqual(TaskToolOutput.cancel(b, arguments: #"{"task":2.0}"#), .cancel(id: "l", number: 2))
    }

    func testTaskResultMessageIsQuotedAndNumbered() {
        let result = QuickSearchResult(answer: "Off-peak return £28.60.", facts: [], unsure: false, sources: [],
                                       live: false, searched: true, model: "gpt-6-luna", serviceTier: nil, elapsedMs: 900)
        let text = QuickMessage.taskResult(number: 2, callId: "call_x", query: "trains Leeds", result: result)
        XCTAssertTrue(text.hasPrefix("task_result 2\n" + QuickMessage.frame))
        XCTAssertTrue(text.contains("<<<\nOff-peak return £28.60.\n>>>"))
    }

    // MARK: Memo task

    func testMemoTaskFollowsTheRecorder() {
        var tracker = MemoTaskTracker()
        var b = TaskBoard()
        var n = 0
        func feed(_ phase: MemoPhase, at t: Double) {
            for e in tracker.events(phase: phase, now: t, newId: { n += 1; return "memo_\(n)" }) { b = b.apply(e) }
        }
        feed(.idle, at: 0)
        XCTAssertTrue(b.items.isEmpty)
        feed(.recording(since: 1), at: 1)
        XCTAssertEqual(b.running.first?.kind, .memo)
        XCTAssertEqual(b.running.first?.hint, .recording)
        feed(.recording(since: 1), at: 30)
        XCTAssertEqual(b.items.count, 1, "no duplicate on an unchanged phase")
        feed(.processing, at: 61)
        XCTAssertEqual(b.items[0].hint, .writingNotes)
        XCTAssertEqual(TaskCopy.panelLines(b.items, now: 62)[0].text, "Voice memo \u{00B7} writing notes")
        feed(.saved(id: "v1", todos: 2), at: 70)
        XCTAssertEqual(b.items[0].state, .done)
        XCTAssertEqual(b.items[0].resultRef, TaskResultRef(key: "memo:v1"))
    }

    func testBoardSignatureIgnoresTime() {
        let b = start(TaskBoard(), "a", at: 0)
        XCTAssertEqual(b.signature, b.apply(.tick(at: 30)).signature)
        XCTAssertNotEqual(b.signature, b.apply(.hint(id: "a", .stillChecking)).signature)
    }
}
