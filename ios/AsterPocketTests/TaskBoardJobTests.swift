// Wave 2 cloud bridge (docs/wave2/cloud-bridge-design.md §5.3; critique B7, S10, S11; build plan step P2): machine jobs
// on the Build B task board. Jobs never count toward the three-at-once cap, survive a new conversation's reset with
// their ids and numbers, put only app-built words into the model's Tasks lines, and are never dropped from those lines
// while they need the wearer. Pure; synthetic values; times are literals. Nothing here has run on the phone, the glasses
// or the machine.

import XCTest

final class TaskBoardJobTests: XCTestCase {
    private let request = "find the cheapest direct flight to Warsaw on the 2nd"

    private func job(_ b: TaskBoard, _ id: String, _ query: String? = nil, label: String? = "Flights WAW",
                     at t: Double = 0) -> TaskBoard {
        b.apply(.started(id: id, kind: .job, query: query ?? request, at: t, promotedFrom: nil)).labelled(id, label: label)
    }

    private func phone(_ b: TaskBoard, _ id: String, _ kind: TaskKind = .quick, at t: Double = 0) -> TaskBoard {
        b.apply(.started(id: id, kind: kind, query: "weather Leeds", at: t, promotedFrom: nil))
    }

    // MARK: cancel_task (P8b: the router hands a job's cancel to the hands coordinator)

    func testCancelTaskTakesARunningJob() {
        var b = phone(job(TaskBoard(), "j1"), "l1", .look)
        XCTAssertEqual(TaskToolOutput.cancel(b, arguments: #"{"task":1}"#), .cancel(id: "j1", number: 1))
        if case .refuse(let output) = TaskToolOutput.cancel(b, arguments: #"{"task":2}"#) {
            XCTAssertEqual(output["error"], "not_cancellable", "a look is still not cancelled by cancel_task")
        } else {
            XCTFail("a look is not cancellable")
        }
        b = b.apply(.cancelled(id: "j1", reason: .wearer, at: 1))
        XCTAssertEqual(TaskToolOutput.cancel(b, arguments: #"{"task":1}"#),
                       .refuse(["cancelled": false, "error": "not_running", "state": "cancelled"]))
    }

    // MARK: The cap (design §5.3: the three-at-once cap is for the phone's own lookups)

    func testJobsAreExemptFromTheCap() {
        var b = job(job(job(TaskBoard(), "j1"), "j2"), "j3")
        XCTAssertEqual(b.running.count, 3)
        XCTAssertTrue(b.admits(.quick), "three running jobs leave the phone's three slots free")
        XCTAssertTrue(b.admits(.longerLook))
        XCTAssertTrue(b.admits(.look))
        b = phone(phone(phone(b, "q1"), "q2", .longerLook), "q3")
        XCTAssertFalse(b.admits(.quick), "three phone tasks still fill the cap")
        XCTAssertFalse(b.admits(.longerLook))
        XCTAssertFalse(b.admits(.look))
        XCTAssertTrue(b.admits(.job), "the board never refuses a machine job (the server caps open jobs at 5)")
        XCTAssertTrue(b.admits(.memo))
        XCTAssertTrue(phone(phone(phone(TaskBoard(), "a"), "b"), "c").admits(.job))
        XCTAssertEqual(b.items.map(\.number), [1, 2, 3, 4, 5, 6], "one numbering for every kind, in start order")
        XCTAssertEqual(b.task(id: "j1")?.title, "Flights WAW")
        XCTAssertEqual(b.task(id: "j1")?.hint, TaskHint.none, "a job starts with no hint")
        XCTAssertNil(b.task(id: "j1")?.detail)
        XCTAssertNil(b.task(id: "j1")?.jobNote)
        XCTAssertEqual(job(TaskBoard(), "j9", label: nil).task(id: "j9")?.title, "Machine job", "no label: the kind word")
    }

    func testTooManyListsOnlyPhoneTasks() {
        var b = job(TaskBoard(), "j1")
        b = phone(phone(phone(b, "q1", at: 1), "q2", .longerLook, at: 2), "q3", at: 3)
        b = job(b, "j2", at: 4)
        XCTAssertEqual(TaskToolOutput.tooMany(b), ["error": "too_many_tasks", "running": [2, 3, 4]],
                       "a machine job is never offered for cancelling to make room")
        XCTAssertEqual(TaskToolOutput.tooMany(job(TaskBoard(), "j9")), ["error": "too_many_tasks", "running": []])
    }

    // MARK: A new conversation (crit S10)

    func testResetKeepsRunningAndUnopenedJobsWithIdsAndNumbers() {
        var b = phone(TaskBoard(), "q1", at: 0)                          // 1
        b = job(b, "running", at: 1)                                      // 2
        b = job(b, "unopened", at: 2)                                     // 3
        b = job(b, "opened", at: 3)                                       // 4
        b = job(b, "stale", at: 4)                                        // 5
        b = job(b, "failed", at: 5)                                       // 6
        b = job(b, "cancelled", at: 6)                                    // 7
        b = phone(b, "q2", .longerLook, at: 7)                            // 8
        b = b.noted("running", detail: "Google Flights", jobNote: .needsChoiceOnLens)
        b = b.apply(.finished(id: "stale", result: TaskResultRef(key: "stale"), at: 50))
        b = b.apply(.finished(id: "opened", result: TaskResultRef(key: "opened"), at: 640))
        b = b.apply(.opened(id: "opened"))
        b = b.apply(.failed(id: "failed", code: "blocked", retryable: true, at: 640))
        b = b.apply(.cancelled(id: "cancelled", reason: .wearer, at: 640))
        // No tick since 50 s: "stale" is still listed, but it finished 600 s before the board's clock.
        b = b.apply(.finished(id: "unopened", result: TaskResultRef(key: "unopened"), at: 650))
        XCTAssertNotNil(b.task(id: "stale"))
        let before = b
        b = b.apply(.reset)
        XCTAssertEqual(b.items.map(\.id), ["running", "unopened"], "running jobs and unopened jobs under 10 min stay")
        XCTAssertEqual(b.items.map(\.number), [2, 3], "never renumbered")
        XCTAssertEqual(b.task(id: "running"), before.task(id: "running"), "a kept job is unchanged: title, note, detail")
        XCTAssertEqual(b.task(id: "unopened"), before.task(id: "unopened"))
        XCTAssertEqual(b.nextNumber, 4, "numbering continues after the highest kept number")
        XCTAssertTrue(b.expiredNumbers.isEmpty)
        XCTAssertEqual(phone(b, "q3", at: 700).task(id: "q3")?.number, 4)
        // The kept done job still leaves 10 min after it finished.
        XCTAssertNotNil(b.apply(.tick(at: 1249)).task(id: "unopened"))
        XCTAssertNil(b.apply(.tick(at: 1250)).task(id: "unopened"))
        // With no job to keep, a reset is exactly today's: an empty board, numbers from 1.
        XCTAssertEqual(phone(phone(TaskBoard(), "a"), "b").apply(.reset), TaskBoard())
        XCTAssertEqual(job(TaskBoard(), "j").apply(.finished(id: "j", result: nil, at: 1)).apply(.opened(id: "j"))
                        .apply(.reset), TaskBoard())
    }

    func testSeededJobsKeepTheirIdsAndFreeNumbers() {
        func item(_ id: String, _ number: Int, _ kind: TaskKind = .job, state: TaskState = .running,
                  at t: Double) -> TaskItem {
            TaskItem(id: id, number: number, kind: kind, title: "Flights WAW", query: request, state: state, startedAt: t,
                     finishedAt: state == .running ? nil : t + 30, resultRef: state == .done ? TaskResultRef(key: id) : nil)
        }
        var b = job(TaskBoard(), "kept", at: 5)            // 1
        b = b.seeded(jobs: [item("result", 3, state: .done, at: 2), item("kept", 1, at: 5), item("clash", 1, at: 3),
                            item("quick", 2, .quick, at: 4), item("result", 3, state: .done, at: 2), item("open", 7, at: 4),
                            item("odd", 0, at: 6)])
        XCTAssertEqual(b.items.map(\.id), ["result", "clash", "open", "kept", "odd"], "in start order")
        XCTAssertEqual(b.items.map(\.number), [3, 8, 7, 1, 9],
                       "a free number is kept; a taken or invalid one gets a new one after the highest")
        XCTAssertEqual(b.nextNumber, 10)
        XCTAssertEqual(b.task(id: "result")?.state, .done)
        XCTAssertNil(b.task(id: "quick"), "only machine jobs are seeded")
        XCTAssertEqual(TaskBoard().seeded(jobs: []), TaskBoard())
        // A number used and expired earlier in this conversation is never reused.
        var c = phone(TaskBoard(), "q", at: 0).apply(.finished(id: "q", result: nil, at: 1)).apply(.tick(at: 700))
        XCTAssertEqual(c.expiredNumbers, [1])
        c = c.seeded(jobs: [item("late", 1, at: 0)])
        XCTAssertEqual(c.task(id: "late")?.number, 2)
    }

    // MARK: What the coordinator writes on a job's line

    func testNotedSetsHintDetailAndNoteOnRunningJobsOnly() {
        var b = phone(job(TaskBoard(), "j1"), "q1")
        b = b.noted("j1", detail: "  £84   so far ", jobNote: .needsOKOnLens)
        XCTAssertEqual(b.task(id: "j1")?.hint, .needsYou, "the hint follows the note")
        XCTAssertEqual(b.task(id: "j1")?.jobNote, .needsOKOnLens)
        XCTAssertEqual(b.task(id: "j1")?.detail, "£84 so far")
        b = b.noted("j1", detail: "Google Flights · fares and more", jobNote: .queuedOffline)
        XCTAssertEqual(b.task(id: "j1")?.detail, "Google Flights", "at most 16, cut at a word, no trailing separator")
        XCTAssertEqual(b.task(id: "j1")?.hint, .machineWaiting)
        b = b.noted("j1", detail: "Supercalifragilistic", jobNote: .running)
        XCTAssertNil(b.task(id: "j1")?.detail, "no whole word fits: no tail")
        XCTAssertEqual(b.task(id: "j1")?.hint, TaskHint.none)
        let unchanged = b
        XCTAssertEqual(b.noted("q1", detail: "x", jobNote: .running), unchanged, "a phone task takes no job note")
        XCTAssertEqual(b.noted("nope", detail: "x", jobNote: .running), unchanged)
        b = b.apply(.finished(id: "j1", result: nil, at: 9))
        XCTAssertEqual(b.noted("j1", detail: "x", jobNote: .stopping), b, "an ended job takes no note")
        for note in TaskJobNote.allCases {
            let expected: TaskHint
            switch note {
            case .needsChoiceOnLens, .needsSpokenAnswer, .needsChoiceOnPhone, .needsOKOnLens, .needsOKOnPhone: expected = .needsYou
            case .waitingForSlot, .queuedOffline, .machineOffline: expected = .machineWaiting
            case .running, .cancelling, .stopping: expected = .none
            }
            XCTAssertEqual(note.hint, expected, note.rawValue)
        }
    }

    func testSignatureFollowsTheJobNoteButNotTheDetail() {
        let b = job(TaskBoard(), "j1").noted("j1", detail: "Google Flights", jobNote: .needsChoiceOnLens)
        XCTAssertNotEqual(b.signature, b.noted("j1", detail: "Google Flights", jobNote: .needsSpokenAnswer).signature,
                          "the Tasks line changes, so the model's context is refreshed")
        XCTAssertEqual(b.signature, b.noted("j1", detail: "£84 so far", jobNote: .needsChoiceOnLens).signature,
                       "the panel tail is lens-only: no context refresh")
        XCTAssertEqual(phone(TaskBoard(), "q1").signature, "1rsearching", "phone tasks keep today's signature")
    }

    // MARK: The model's Tasks lines (crit B7, S11)

    func testTaskLinesCarryNoMachineText() {
        var b = job(TaskBoard(), "j1", at: 100)
        let head = "Task 1 machine job \"\(request)\" \u{2014} "
        // The panel tail and the title may carry the machine's words; the Tasks lines never do.
        let planted = ["£84", "Google", "fares", "Flights WAW", "Which", "Heathrow", "Sam Patel", "late"]
        let words: [TaskJobNote: String] = [
            .running: "running 40 s.",
            .waitingForSlot: "waiting for a free slot on the machine.",
            .queuedOffline: "queued, machine offline.",
            .machineOffline: "paused, machine offline.",
            .needsChoiceOnLens: "needs a choice on the lens.",
            .needsSpokenAnswer: "waiting for the user's spoken answer.",
            .needsChoiceOnPhone: "needs a choice on the phone.",
            .needsOKOnLens: "needs an OK on the lens.",
            .needsOKOnPhone: "needs an OK on the phone.",
            .cancelling: "cancelling.",
            .stopping: "stopping.",
        ]
        XCTAssertEqual(Set(words.keys), Set(TaskJobNote.allCases))
        for note in TaskJobNote.allCases {
            let noted = b.noted("j1", detail: "£84 so far", jobNote: note)
            guard let line = TaskLines.line(noted.task(id: "j1")!, now: 140) else { return XCTFail(note.rawValue) }
            XCTAssertEqual(line, head + words[note]!, note.rawValue)
            for text in planted { XCTAssertFalse(line.contains(text), "\(note.rawValue): \(text)") }
        }
        XCTAssertEqual(TaskLines.line(b.task(id: "j1")!, now: 112), head + "running 12 s.", "no note yet: running seconds")
        // Ended: the board's words; a failure in the code's own words, never the bridge's text.
        b = b.noted("j1", detail: "£84 so far", jobNote: .running)
        XCTAssertEqual(TaskLines.line(b.apply(.finished(id: "j1", result: TaskResultRef(key: "j1"), at: 130)).task(id: "j1")!,
                                      now: 140), head + "done, not yet given.")
        let given = b.apply(.finished(id: "j1", result: nil, at: 130)).apply(.opened(id: "j1"))
        XCTAssertEqual(TaskLines.line(given.task(id: "j1")!, now: 140), head + "done, given.")
        let failed = b.apply(.failed(id: "j1", code: "blocked", retryable: true, at: 130))
        XCTAssertEqual(TaskLines.line(failed.task(id: "j1")!, now: 140), head + "failed (site blocked the machine), can retry.")
        let lost = b.apply(.failed(id: "j1", code: "lost", retryable: false, at: 130))
        XCTAssertEqual(TaskLines.line(lost.task(id: "j1")!, now: 140), head + "failed (lost in a machine restart).")
        let odd = b.apply(.failed(id: "j1", code: "Skyscanner blocked the machine", retryable: false, at: 130))
        XCTAssertEqual(TaskLines.line(odd.task(id: "j1")!, now: 140), head + "failed (something went wrong).",
                       "an unknown code never reaches the line")
        XCTAssertNil(TaskLines.line(b.apply(.cancelled(id: "j1", reason: .wearer, at: 130)).task(id: "j1")!, now: 140))
        XCTAssertEqual(TaskLines.kindName(.job), "machine job")
    }

    func testNeedsYouJobLineNeverDroppedAndOthersFold() {
        var b = job(TaskBoard(), "needs", at: 0)                            // 1, the oldest
        b = job(job(b, "j2", at: 1), "j3", at: 2)                           // 2, 3
        b = phone(phone(b, "q4", at: 3), "q5", .longerLook, at: 4)          // 4, 5
        b = b.noted("needs", detail: nil, jobNote: .needsChoiceOnLens)
        b = b.apply(.started(id: "memo_1", kind: .memo, query: "voice memo", at: 5, promotedFrom: nil))
        let lines = TaskLines.render(b.items, now: 10)
        XCTAssertEqual(lines, [
            TaskLines.header,
            "Task 1 machine job \"\(request)\" \u{2014} needs a choice on the lens.",
            "Task 5 longer look \"weather Leeds\" \u{2014} running 6 s.",
            "2 more machine jobs (tasks 2 and 3).",
            "Memo: recording 0 min, your voice only.",
        ], "the needs-you line and the memo stay; other jobs fold into one line; the oldest phone task goes")
        XCTAssertEqual(lines.count - 1, TaskLines.maxTaskLines)
        // One folded job.
        var one = job(TaskBoard(), "j1", at: 0)
        one = phone(phone(phone(phone(one, "a", at: 1), "b", at: 2), "c", .longerLook, at: 3), "d", .look, at: 4)
        XCTAssertEqual(TaskLines.render(one.items, now: 10).filter { $0.contains("more machine") },
                       ["1 more machine job (task 1)."])
        // Every needs-you job stays, even over the limit.
        var many = TaskBoard()
        for i in 1...5 { many = job(many, "n\(i)", at: Double(i)).noted("n\(i)", detail: nil, jobNote: .needsOKOnPhone) }
        XCTAssertEqual(TaskLines.render(many.items, now: 10).count, 6)
        // Without jobs, today's lines exactly (given answers go first, then failures, unopened, the oldest running).
        var phoneOnly = phone(TaskBoard(), "p1", at: 0)
        phoneOnly = phone(phone(phone(phone(phoneOnly, "p2", at: 1), "p3", at: 2), "p4", .longerLook, at: 3), "p5", at: 4)
        XCTAssertEqual(TaskLines.render(phoneOnly.items, now: 10).count, 5)
        XCTAssertFalse(TaskLines.render(phoneOnly.items, now: 10).contains { $0.hasPrefix("Task 1 ") })
    }

    // MARK: The panel, the glyphs, the phone row and the v2 row

    func testPanelLineFits34() {
        let label = "Flights Warsaw trips"
        XCTAssertEqual(label.count, VisualLimits.taskLabel, "a full-length label")
        var b = job(TaskBoard(), "j1", label: label, at: 0)
        b = b.noted("j1", detail: "Google Flights x", jobNote: .running)
        XCTAssertEqual(b.task(id: "j1")?.detail?.count, TaskLimits.jobDetailMaxCharacters)
        let line = TaskCopy.panelLines(b.items, now: 30)[0].text
        XCTAssertLessThanOrEqual(line.count, TaskLimits.lineMaxCharacters)
        XCTAssertEqual(line, label, "20 + 3 + 16 = 39 does not fit: the tail goes and the title stays whole")
        let short = job(TaskBoard(), "j1", at: 0).noted("j1", detail: "Google Flights", jobNote: .running)
        XCTAssertEqual(TaskCopy.panelLines(short.items, now: 30)[0].text, "Flights WAW \u{00B7} Google Flights")
        XCTAssertEqual(TaskCopy.panelLines(job(TaskBoard(), "j1", at: 0).items, now: 130)[0].text, "Flights WAW \u{00B7} 2m",
                       "no detail: the elapsed minutes, as for a quick check")
        let words = ["Trip", "Gym", "Warsaw", "Flights", "Rooms", "Prices", "Bilbao", "A"]
        for n in 1...20 {
            let title = String(String(repeating: "Flights WAW ", count: 3).prefix(n)).trimmingCharacters(in: .whitespaces)
            for m in 1...16 {
                let tail = String(words.joined(separator: " ").prefix(m)).trimmingCharacters(in: .whitespaces)
                let item = job(TaskBoard(), "j", label: title.isEmpty ? nil : title).noted("j", detail: tail, jobNote: .running)
                let text = TaskCopy.panelLines(item.items, now: 30)[0].text
                XCTAssertLessThanOrEqual(text.count, TaskLimits.lineMaxCharacters, "\(title) / \(tail)")
            }
        }
    }

    func testGlyphsComeFromTheExistingSet() {
        let running = job(TaskBoard(), "j1", at: 0)
        let needsYou = running.noted("j1", detail: nil, jobNote: .needsOKOnLens)
        let waiting = running.noted("j1", detail: nil, jobNote: .machineOffline)
        let done = running.apply(.finished(id: "j1", result: TaskResultRef(key: "j1"), at: 9))
        let failed = running.apply(.failed(id: "j1", code: "blocked", retryable: true, at: 9))
        let glyphs = [running, needsYou, waiting, done, failed].map { TaskCopy.glyph($0.task(id: "j1")!) }
        XCTAssertEqual(glyphs, [.globeWesternHemisphere, .exclamationCircle, .globeWesternHemisphere, .checkmarkCircle,
                                .exclamationTriangle])
        for glyph in glyphs { XCTAssertTrue(LensGlyph.allCases.contains(glyph)) }
        XCTAssertEqual(glyphs.map(LensV2Composer.taskGlyph), [.triangleRight, .exclamationCircle, .triangleRight,
                                                              .checkmarkCircle, .exclamationTriangle],
                       "the v2 task row draws them with icons the renderer has")
    }

    func testPhoneRowWordsAndActions() {
        let running = job(TaskBoard(), "j1", at: 0)
        func row(_ b: TaskBoard, now: Double = 40) -> TaskCopy.PhoneRow { TaskCopy.phoneRow(b.task(id: "j1")!, now: now) }
        XCTAssertEqual(row(running).symbol, "server.rack")
        XCTAssertEqual(row(running).state, "Working")
        XCTAssertEqual(row(running).elapsed, "40 s")
        XCTAssertEqual(row(running).actions, [.cancel])
        XCTAssertEqual(row(running.noted("j1", detail: nil, jobNote: .needsChoiceOnPhone)).state, "Needs you")
        XCTAssertEqual(row(running.noted("j1", detail: nil, jobNote: .queuedOffline)).state, "Machine offline")
        XCTAssertEqual(row(running.noted("j1", detail: nil, jobNote: .machineOffline)).state, "Machine offline")
        XCTAssertEqual(row(running.noted("j1", detail: nil, jobNote: .waitingForSlot)).state, "Waiting for a free slot",
                       "the Jobs screen's words")
        XCTAssertEqual(row(running.noted("j1", detail: "£84 so far", jobNote: .running)).state, "Working")
        // A job already cancelling or stopping reads as the Jobs screen does, with no Cancel.
        XCTAssertEqual(row(running.noted("j1", detail: nil, jobNote: .cancelling)).state, "Cancelling\u{2026}")
        XCTAssertEqual(row(running.noted("j1", detail: nil, jobNote: .cancelling)).actions, [])
        XCTAssertEqual(row(running.noted("j1", detail: nil, jobNote: .stopping)).state, "Stopping\u{2026}")
        XCTAssertEqual(row(running.noted("j1", detail: nil, jobNote: .stopping)).actions, [])
        XCTAssertEqual(row(running.noted("j1", detail: nil, jobNote: .machineOffline)).actions, [.cancel])
        let done = running.apply(.finished(id: "j1", result: TaskResultRef(key: "j1"), at: 30))
        XCTAssertEqual(row(done).symbol, "checkmark.circle")
        XCTAssertEqual(row(done).actions, [.open])
        let failed = running.apply(.failed(id: "j1", code: "blocked", retryable: true, at: 30))
        XCTAssertEqual(row(failed).state, "Site blocked the machine")
        XCTAssertEqual(row(failed).actions, [.tryAgain])
        XCTAssertEqual(row(running.apply(.failed(id: "j1", code: "lost", retryable: false, at: 30))).actions, [],
                       "no Try again when the coordinator says the job may not be retried")
        XCTAssertEqual(TaskCopy.phoneRow(phone(TaskBoard(), "q").task(id: "q")!, now: 40).state, "Checking",
                       "phone tasks keep their words")
    }

    func testTailAndV2RowUseTheJobDetail() {
        var c = LensV2Context()
        c.timeZone = TimeZone(identifier: "Europe/London")!
        c.wallOffset = 1_795_197_600   // Fri 20 Nov 2026 18:00 London at monotonic 0
        let running = job(TaskBoard(), "j1", at: 60)
        XCTAssertEqual(LensV2Composer.taskRow(running.task(id: "j1")!, c).line?.trailing?.text, "since 18:01")
        let noted = running.noted("j1", detail: "£84 so far", jobNote: .running)
        XCTAssertEqual(LensV2Composer.taskRow(noted.task(id: "j1")!, c).line?.trailing?.text, "£84 so far")
        XCTAssertEqual(TaskCopy.tail(noted.task(id: "j1")!, now: 600), "£84 so far")
        XCTAssertEqual(TaskCopy.tail(running.task(id: "j1")!, now: 600), "9m")
        let done = noted.apply(.finished(id: "j1", result: nil, at: 120))
        XCTAssertEqual(LensV2Composer.taskRow(done.task(id: "j1")!, c).line?.trailing?.text, "done 18:02",
                       "an ended job shows the board's own tail")
        XCTAssertNil(TaskCopy.tail(done.task(id: "j1")!, now: 600))
    }
}

// MARK: - Phone review: with the switch off the machine is inert

extension TaskBoardJobTests {
    /// The switch going off takes the machine's lines off the board (their Cancel, Open and task_result would reach the
    /// server); the phone's own tasks stay, numbers are never reused, and a later re-seed brings a job back with its
    /// number.
    func testRemovingTakesJobLinesOffAndAReseedBringsThemBack() {
        var b = phone(job(job(TaskBoard(), "j1"), "j2"), "q1")
        XCTAssertEqual(b.items.map(\.number), [1, 2, 3])
        let removed = b.removing(ids: ["j1", "j2", "unknown"])
        XCTAssertEqual(removed.items.map(\.id), ["q1"])
        XCTAssertEqual(removed.nextNumber, 4, "numbers are never reused")
        XCTAssertEqual(b.removing(ids: []), b)
        b = removed.seeded(jobs: [TaskItem(id: "j1", number: 1, kind: .job, title: "Flights WAW", query: request,
                                           state: .running, startedAt: 0)])
        XCTAssertEqual(b.task(id: "j1")?.number, 1, "its number back")
    }
}

// MARK: - Machine fixes (crash hunt, 26 Oct): no task number above 99

extension TaskBoardJobTests {
    private func seed(_ id: String, _ number: Int, at t: Double = 0) -> TaskItem {
        TaskItem(id: id, number: number, kind: .job, title: "Flights WAW", query: request, state: .running, startedAt: t)
    }

    /// The crash hunt's store-state-3: the task tools take 1-99 only (TaskToolOutput.number, and the server's schemas), so
    /// the board never hands out a number above 99. Past 99 (numbers kept across resets, a long conversation) a new task,
    /// or a seed that cannot keep its own number, takes the lowest number not on the board and not expired in this
    /// conversation, else the lowest not on the board. Below 100 numbering is as before.
    func testTheBoardNeverHandsOutANumberAbove99() {
        // A job kept with number 99: the next tasks are 1, 2 (never 100, 101).
        var b = TaskBoard().seeded(jobs: [seed("j99", 99)])
        XCTAssertEqual(b.task(id: "j99")?.number, 99)
        b = phone(b, "q1", at: 1)
        b = job(b, "j1", at: 2)
        XCTAssertEqual(b.task(id: "q1")?.number, 1)
        XCTAssertEqual(b.task(id: "j1")?.number, 2)
        XCTAssertEqual(TaskToolOutput.number(#"{"task":1}"#), 1, "the tools reach it")
        // A reset keeps the running jobs; the next conversation's first task is the lowest free number, not 100.
        b = b.apply(.finished(id: "q1", result: nil, at: 3)).apply(.reset)
        XCTAssertEqual(b.items.map(\.number), [99, 2], "in start order")
        b = phone(b, "q2", at: 4)
        XCTAssertEqual(b.task(id: "q2")?.number, 1)
        // A seed whose number is taken, with numbering past 99: the lowest free one.
        b = b.seeded(jobs: [seed("again", 99, at: 5)])
        XCTAssertEqual(b.task(id: "again")?.number, 3)
        // Numbers that expired in this conversation are not reused while another is free.
        var c = phone(phone(TaskBoard(), "a", at: 0), "b", at: 1)
        c = c.apply(.finished(id: "a", result: nil, at: 2)).apply(.finished(id: "b", result: nil, at: 2)).apply(.tick(at: 700))
        XCTAssertEqual(c.expiredNumbers, [1, 2])
        c = c.seeded(jobs: [seed("j99", 99, at: 3)])
        c = phone(c, "d", at: 704)
        XCTAssertEqual(c.task(id: "d")?.number, 3)
        // Every number in use or expired: the lowest one not on the board.
        var full = TaskBoard()
        for n in 1...98 { full = phone(full, "t\(n)", at: Double(n)) }
        full = full.seeded(jobs: [seed("j99", 99, at: 99)])
        for n in 1...98 { full = full.apply(.finished(id: "t\(n)", result: nil, at: 100)) }
        full = full.apply(.tick(at: 800))
        XCTAssertEqual(full.items.map(\.id), ["j99"])
        full = phone(full, "late", at: 801)
        XCTAssertEqual(full.task(id: "late")?.number, 1)
        XCTAssertTrue(full.items.allSatisfy { (1...99).contains($0.number) }, "\(full.items.map(\.number))")
    }
}
