// r2 (s1023, docs/s1023/r2-design.md §1.7 and its Critique): phone lines are fresh, true and exact.
//
// The log replays drive the REAL pure queue (`ScriptedLineQueue`) with a 100 ms tick, the logged floor blockers and
// the logged lens availability. Times only, from the probe logs (seconds after each loss); no wearer or Aster text.
// Line texts are the app's own fixed lines or synthetic. Nothing here is hardware-verified.

import XCTest

final class R2ScriptedLineTests: XCTestCase {
    // MARK: Replay harness (the router's prune / next / take, as ToolRouter.tick drives them)

    final class LineSim {
        var queue = ScriptedLineQueue()
        var sent: [(t: Double, reason: String)] = []
        var drops: [(t: Double, reason: String, why: ScriptedLineQueue.Drop)] = []
        let availability: (Double) -> LensAvailability
        let floorFree: (Double) -> Bool
        private var nextId = 0

        init(availability: @escaping (Double) -> LensAvailability, floorFree: @escaping (Double) -> Bool) {
            self.availability = availability
            self.floorFree = floorFree
        }

        /// The lens line as `ConversationController.sayLensLossLine` asks for it: due 3 s after the loss.
        func askLensLine(at t: Double, reason: String = "lens_lost") {
            ask(reason, at: t, notBefore: t + LensLineCause.minimumLoss)
        }

        func ask(_ reason: String, at t: Double, notBefore: Double? = nil, words: String = "A synthetic phone line.") {
            nextId += 1
            let line = OwedScriptedLine(id: nextId, reason: reason, words: words, instructions: nil, requestedAt: t,
                                        notBefore: notBefore ?? t)
            for d in queue.add(line) { drops.append((t, d.line.reason, d.why)) }
        }

        func cause(at t: Double) -> (OwedScriptedLine) -> ScriptedLineCause {
            { [availability] line in
                ScriptedLinePolicy.family(reason: line.reason) == "lens" ? LensLineCause.state(availability(t)) : .holds
            }
        }

        func tick(_ t: Double, plainOwed: Bool = false) {
            for d in queue.prune(now: t, cause: cause(at: t)) { drops.append((t, d.line.reason, d.why)) }
            guard floorFree(t), let line = queue.next(now: t, plainOwed: plainOwed, cause: cause(at: t)) else { return }
            queue.take(id: line.id)
            sent.append((t, line.reason))
        }

        /// 100 ms ticks over [from, to] (integer steps: no drift).
        func run(from: Double, to: Double) {
            var i = 0
            while true {
                let t = from + Double(i) * 0.1
                if t > to + 1e-9 { break }
                tick(t)
                i += 1
            }
        }
    }

    /// One logged lens loss: the loss at t = 0, then the availability and the first free floor.
    struct LossCase {
        let name: String
        /// When the display came back (nil = not in the log), and when it was `starting` before that.
        let backAt: Double?
        var startingAt: Double? = nil
        /// From when the floor was free (nil = never, until the conversation ended).
        let floorFreeFrom: Double?
        /// When the conversation ended (everything owed is dropped `cancel`).
        var endedAt: Double? = nil
        /// The lens line was asked this long after the loss (the mic was open).
        var askedAt: Double = 0
    }

    static func availability(_ c: LossCase) -> (Double) -> LensAvailability {
        { t in
            if let back = c.backAt, t >= back { return .available }
            if let starting = c.startingAt, t >= starting { return .starting }
            return .lost(.lensOff)
        }
    }

    func replay(_ c: LossCase) -> LineSim {
        let sim = LineSim(availability: Self.availability(c), floorFree: { t in c.floorFreeFrom.map { t >= $0 } ?? false })
        sim.askLensLine(at: c.askedAt)
        let end = c.endedAt ?? 50
        sim.run(from: 0.1, to: end)
        if c.endedAt != nil { for d in sim.queue.removeAll() { sim.drops.append((end, d.line.reason, d.why)) } }
        return sim
    }

    // MARK: Item A replays (Critique T1, point 9)

    /// Boot 28e1db9f, 23 Oct 21:52:12: the lens was lost while the wearer spoke, came back at +11.4 s (starting at
    /// +10.285), and the floor was first free at +26.261. Before r2 the line went out then, and the model spoke an
    /// off-topic reply. Now it is dropped when the lens is back, while the floor is still busy, and nothing is said.
    func testReplay28e1db9fSpeaksNothing() {
        let c = LossCase(name: "28e1db9f", backAt: 11.436, startingAt: 10.285, floorFreeFrom: 26.261, askedAt: 0.021)
        let sim = replay(c)
        XCTAssertTrue(sim.sent.isEmpty, "nothing is spoken")
        XCTAssertEqual(sim.drops.count, 1)
        XCTAssertEqual(sim.drops.first?.why, .causeGone)
        let droppedAt = sim.drops.first?.t ?? .infinity
        XCTAssertGreaterThanOrEqual(droppedAt, 11.436, "not while the display was only starting (+10.285)")
        XCTAssertLessThanOrEqual(droppedAt, 11.6, "the first tick after the lens came back")
        XCTAssertLessThan(droppedAt, 26.261, "dropped while the floor was still busy")
    }

    /// The same timeline with the display still down: the line is TRUE when the floor frees, so it is said (the cause
    /// decides; age is only a 45 s backstop).
    func testReplay28e1db9fControlLensStillDownSaysTheLine() {
        let c = LossCase(name: "28e1db9f control", backAt: nil, floorFreeFrom: 26.261, askedAt: 0.021)
        let sim = replay(c)
        XCTAssertEqual(sim.sent.count, 1)
        XCTAssertEqual(sim.sent.first?.reason, "lens_lost")
        XCTAssertEqual(sim.sent.first?.t ?? 0, 26.3, accuracy: 0.05)
        XCTAssertTrue(sim.drops.isEmpty)
    }

    /// Every logged lens-loss line (Critique point 9's table), replayed through the real queue.
    func testReplayEveryLoggedLossCase() {
        let cases: [(LossCase, sentAt: Double?, drop: ScriptedLineQueue.Drop?)] = [
            // b79d3088 11:10:33: back after 21.0 s, the floor never free before the end (25 s): dropped as untrue.
            (LossCase(name: "b79d3088 11:10:33", backAt: 21.0, floorFreeFrom: nil, endedAt: 25), nil, .causeGone),
            // b79d3088 11:21:58: still down when the floor freed at +20.7 (back at +31.5): the true line is said.
            (LossCase(name: "b79d3088 11:21:58", backAt: 31.5, floorFreeFrom: 20.7), 20.7, nil),
            // c0580d97 02:25:48: no return logged; the floor free at +6.8: said then.
            (LossCase(name: "c0580d97", backAt: nil, floorFreeFrom: 6.8), 6.8, nil),
            // 94d1acfc 21:48:40: a 2 s loss (one of six in 36 s), the floor free from +0.6: never said.
            (LossCase(name: "94d1acfc", backAt: 2.0, floorFreeFrom: 0.6), nil, .causeGone),
            // 7534460b 16:44 / 20:06: back after 22 s, the floor free from +1.5 / +1.3: said once the loss lasted 3 s.
            (LossCase(name: "7534460b 16:44", backAt: 22, floorFreeFrom: 1.5), 3.0, nil),
            (LossCase(name: "7534460b 20:06", backAt: 22, floorFreeFrom: 1.3), 3.0, nil),
        ]
        for (c, sentAt, drop) in cases {
            let sim = replay(c)
            if let sentAt {
                XCTAssertEqual(sim.sent.count, 1, c.name)
                XCTAssertEqual(sim.sent.first?.t ?? 0, sentAt, accuracy: 0.11, c.name)
                XCTAssertTrue(sim.drops.isEmpty, c.name)
            } else {
                XCTAssertTrue(sim.sent.isEmpty, c.name)
                XCTAssertEqual(sim.drops.first?.why, drop, c.name)
            }
        }
    }

    /// 94d1acfc: the display came back after 2.0 s: the line is owed but never eligible (3 s minimum loss).
    func testShortLossIsNeverAnnounced() {
        let c = LossCase(name: "94d1acfc", backAt: 2.0, floorFreeFrom: 0.0)
        let sim = replay(c)
        XCTAssertTrue(sim.sent.isEmpty)
        XCTAssertEqual(sim.drops.first?.t ?? 0, 2.0, accuracy: 0.11)
    }

    /// A starting display is neither said nor dropped (point 10); falling back to lost keeps the line.
    func testStartingIsPendingAndCanFallBackToLost() {
        var state: LensAvailability = .lost(.lensOff)
        let sim = LineSim(availability: { _ in state }, floorFree: { _ in true })
        sim.askLensLine(at: 0)
        state = .starting
        sim.run(from: 3.0, to: 5.0)
        XCTAssertTrue(sim.sent.isEmpty, "not said while starting")
        XCTAssertTrue(sim.drops.isEmpty, "not dropped while starting")
        state = .lost(.lensOff)
        sim.tick(5.1)
        XCTAssertEqual(sim.sent.map(\.reason), ["lens_lost"])
    }

    func testLensBackstopIsFortyFiveSeconds() {
        let sim = LineSim(availability: { _ in .lost(.lensOff) }, floorFree: { _ in false })
        sim.askLensLine(at: 0)
        sim.run(from: 0.1, to: 46)
        XCTAssertEqual(sim.drops.map(\.why), [.stale])
        XCTAssertEqual(sim.drops.first?.t ?? 0, 45.05, accuracy: 0.11)
    }

    // MARK: Classes and order (Critique MUST-2, MUST-3, T2)

    func testThermalNoticeEndsTheLensLineAndGoesFirst() {
        let sim = LineSim(availability: { _ in .lost(.thermal) }, floorFree: { t in t >= 5 })
        // Thermal at critical: lensLost(.thermal), notice(thermal), end; the two loops may interleave.
        sim.askLensLine(at: 0)
        sim.ask("notice:thermal", at: 0.01)
        sim.askLensLine(at: 0.02, reason: "lens_lost_held")
        XCTAssertEqual(sim.drops.map(\.why), [.ending, .ending], "the lens line and a later one are dropped")
        sim.run(from: 0.1, to: 10)
        XCTAssertEqual(sim.sent.map(\.reason), ["notice:thermal"], "the ending notice is said")
    }

    func testEndingNoticeIsNeverStaleNorSuperseded() {
        let sim = LineSim(availability: { _ in .available }, floorFree: { t in t >= 100 })
        sim.ask("notice:battery_critical", at: 0)
        sim.ask("notice:battery_critical", at: 1)
        XCTAssertTrue(sim.drops.isEmpty)
        sim.run(from: 0.1, to: 99)
        XCTAssertTrue(sim.drops.isEmpty, "no age limit before the end")
        XCTAssertEqual(sim.queue.reasons, ["notice:battery_critical", "notice:battery_critical"])
    }

    func testAnswerGoesBeforeAPlainCreateAndStatusAfterIt() {
        var queue = ScriptedLineQueue()
        queue.add(line(1, "lens_lost", at: 0))
        queue.add(line(2, "lens_status", at: 1))
        let holds: (OwedScriptedLine) -> ScriptedLineCause = { _ in .holds }
        XCTAssertEqual(queue.next(now: 5, plainOwed: true, cause: holds)?.reason, "lens_status", "the answer first")
        queue.take(id: 2)
        XCTAssertNil(queue.next(now: 5, plainOwed: true, cause: holds), "the status line waits behind the plain create")
        XCTAssertEqual(queue.next(now: 5, plainOwed: false, cause: holds)?.reason, "lens_lost")
    }

    func testFamiliesSupersedeOnlyThemselves() {
        var queue = ScriptedLineQueue()
        XCTAssertTrue(queue.add(line(1, "notice:battery_low", at: 0)).isEmpty)
        XCTAssertTrue(queue.add(line(2, "notice:eligibility_nil", at: 1)).isEmpty, "two notice ids are both kept")
        XCTAssertEqual(queue.add(line(3, "notice_held:battery_low", at: 2)).map(\.why), [.superseded], "same notice id")
        XCTAssertEqual(queue.add(line(4, "lens_lost_held", at: 3)), [], "a lens line does not touch notices")
        XCTAssertEqual(queue.add(line(5, "lens_lost", at: 4)).map(\.line.id), [4], "two lens lines: the newer")
        XCTAssertEqual(queue.add(line(6, "camera_perm", at: 5)), [], "a status line never supersedes an answer")
        XCTAssertEqual(queue.reasons, ["camera_perm", "notice:eligibility_nil", "notice_held:battery_low", "lens_lost"])
    }

    func testAnswersStayUntilANewerTurnIsAnsweredOrTwentySeconds() {
        let sim = LineSim(availability: { _ in .available }, floorFree: { _ in false })
        sim.ask("lens_status", at: 10)
        sim.run(from: 10.1, to: 29.9)
        XCTAssertTrue(sim.drops.isEmpty, "not dropped for a busy floor within 20 s")
        XCTAssertEqual(sim.queue.dropAnswers(askedBefore: 9).count, 0, "a turn that started before the ask: kept")
        XCTAssertEqual(sim.queue.dropAnswers(askedBefore: 12).map(\.why), [.answered], "a newer turn got its reply")
        sim.ask("profile_saved", at: 40)
        sim.run(from: 40.1, to: 61)
        XCTAssertEqual(sim.drops.map(\.why), [.stale], "the 20 s cap")
    }

    func testRequeueKeepsTheFirstRequestTime() {
        var queue = ScriptedLineQueue()
        let first = line(1, "mic_lost", at: 0)
        queue.add(first)
        let taken = queue.take(id: 1)
        XCTAssertEqual(taken, first)
        XCTAssertTrue(queue.requeue(first).isEmpty)
        XCTAssertEqual(queue.prune(now: 8.5, cause: { _ in .holds }).map(\.why), [.stale], "its age kept counting")
        queue.add(line(2, "mic_lost", at: 9))
        XCTAssertEqual(queue.requeue(line(1, "mic_lost", at: 0)).map(\.why), [.superseded], "a newer one of its family wins")
    }

    func testStopHandOverAndCancel() {
        var queue = ScriptedLineQueue()
        queue.add(line(2, "camera_perm", at: 0))
        queue.add(line(3, "search_hand_back", at: 0))
        XCTAssertEqual(queue.handOver().map(\.line.reason), ["search_hand_back"], "status lines belonged to the old call")
        queue.add(line(1, "notice:thermal", at: 0))
        XCTAssertEqual(queue.stop().map(\.line.reason), ["camera_perm"], "Stop keeps only the ending notice")
        XCTAssertEqual(queue.reasons, ["notice:thermal"])
        XCTAssertEqual(queue.add(line(5, "lens_lost", at: 1)).map(\.why), [.ending], "no status line after an ending notice")
        XCTAssertEqual(queue.removeAll().map(\.why), [.cancel])
        XCTAssertFalse(queue.ending, "a new conversation starts without the ending latch")
        XCTAssertTrue(queue.add(line(4, "lens_lost", at: 1)).isEmpty)
    }

    // MARK: The table (Critique point 23)

    func testEveryScriptedReasonHasAPinnedClassAndAge() {
        let table: [String: (ScriptedLineClass, Double)] = [
            "notice": (.status, 20), "notice_held": (.status, 20), "lens_lost": (.status, 45), "lens_lost_held": (.status, 45),
            "reconnected": (.status, 10), "mic_lost": (.status, 8), "search_hand_back": (.status, 10),
            "quick_timeout": (.status, 15), "longer_timeout": (.status, 15), "search_timeout": (.status, 15),
            "voice_cmd": (.answer, 20), "camera_perm": (.answer, 20), "profile_saved": (.answer, 20),
            "lens_status": (.answer, 20), "look_line": (.status, 10), "forget_conversation": (.answer, 20),
            "renewal_reask": (.answer, 20),
            // Wave 2 cloud bridge (design §1.10), joined in the r2 merge: "On it." and the lines that send him to the phone.
            "hands_ack": (.answer, 4), "hands_phone": (.status, 10),
            // s1025 r3 (T5): a model reply the server cut at Aster's own echo, said once more (EchoResay): an answer, 8 s.
            "echo_resay": (.answer, 8),
        ]
        XCTAssertEqual(Set(ScriptedResponse.fixedPrefixes), Set(table.keys), "a new scripted reason needs a row here")
        for (prefix, expected) in table {
            for reason in [prefix, prefix + ":x"] {
                let rule = ScriptedLinePolicy.rule(reason: reason)
                XCTAssertEqual(rule.lineClass, expected.0, reason)
                XCTAssertEqual(rule.maxAge, expected.1, reason)
            }
        }
        for id in ["thermal", "battery_critical"] {
            for prefix in ["notice", "notice_held"] {
                let rule = ScriptedLinePolicy.rule(reason: prefix + ":" + id)
                XCTAssertEqual(rule.lineClass, .ending)
                XCTAssertEqual(rule.maxAge, .infinity)
            }
        }
        XCTAssertEqual(ScriptedLinePolicy.rule(reason: "voice_cmd:calendar").lineClass, .answer, "the cal track's line")
        XCTAssertEqual(ScriptedLinePolicy.rule(reason: "reconnected").extraWords, 5)
        XCTAssertEqual(ScriptedLinePolicy.rule(reason: "unknown_line").maxAge, ScriptedLinePolicy.unknownMaxAge)
        XCTAssertFalse(ScriptedResponse.isScripted(reason: "quiet_fallback"), "the quiet fallback keeps today's path")
        XCTAssertFalse(ScriptedResponse.isScripted(reason: "declined_override"), "the override is a plain create")
    }

    /// S1024 merge (handoff task 4, Critique point 23): every reason a `speak(`, `sayPhoneLine(`, `sayNotice(` or
    /// `sayLensLossLine(` call site passes after the merge with S1023 (grepped) is a phone line with its class. S1023's
    /// calendar line falls under `voice_cmd`; `quiet_fallback` is the one `speak(` site that keeps today's plain create.
    /// A new call site needs a row here. The wave 2 cloud bridge's machine lines joined in the r2 merge: the ack and the
    /// phone lines (HandsCoordinator), stop everything and resume (`voice_cmd`, its own rule).
    func testEveryCallSiteReasonAfterTheS1023MergeIsAPhoneLine() {
        let callSites: [String: ScriptedLineClass] = [
            "search_hand_back": .status, "quick_timeout": .status, "longer_timeout": .status, "search_timeout": .status,
            "voice_cmd:record": .answer, CalendarSpeech.lineReason: .answer, "lens_lost": .status, "lens_lost_held": .status,
            "notice:battery_low": .status, "notice_held:battery_low": .status, "notice:thermal": .ending,
            "notice_held:battery_critical": .ending, "reconnected": .status, "mic_lost": .status,
            "mic_lost:silent": .status,   // s1025 quality A1: the silent-mic line
            "forget_conversation": .answer, "look_line": .status, "camera_perm": .answer, "lens_status": .answer,
            "profile_saved": .answer,
            // r2 follow-up (renewal skeptic): "Sorry, say that again?" after a forced swap cut an addressed request.
            RenewalHandover.askAgainReason: .answer,
            HandsReason.ack: .answer, HandsReason.phoneOK: .status, HandsReason.phoneQuestion: .status,
            HandsReason.stopAll: .answer, HandsReason.resumeMachine: .answer,
            EchoResay.reason: .answer,   // s1025 r3 (T5): ToolRouter.resayAfterEcho
        ]
        XCTAssertEqual(RenewalHandover.askAgainReason, "renewal_reask")
        for (reason, lineClass) in callSites {
            XCTAssertTrue(ScriptedResponse.isScripted(reason: reason), reason)
            XCTAssertEqual(ScriptedLinePolicy.rule(reason: reason).lineClass, lineClass, reason)
        }
        XCTAssertEqual(CalendarSpeech.lineReason, "voice_cmd:calendar")
        XCTAssertFalse(ScriptedResponse.isScripted(reason: "quiet_fallback"))
    }

    /// Point 10: every display state is a visible decision (a new LensAvailability case does not compile here).
    func testLensLineCauseForEveryAvailability() {
        func expected(_ a: LensAvailability) -> ScriptedLineCause {
            switch a {
            case .lost, .dismissed: return .holds
            case .starting: return .pending
            case .available, .hidden, .cardsOff, .idle: return .gone
            }
        }
        var all: [LensAvailability] = [.idle, .starting, .available, .dismissed, .hidden, .cardsOff]
        all += LensNotSentReason.allCases.map { LensAvailability.lost($0) }
        for a in all { XCTAssertEqual(LensLineCause.state(a), expected(a), "\(a)") }
        XCTAssertEqual(LensLineCause.minimumLoss, 3)
    }

    // MARK: The guard (§1.3 item 4, Critique point 11)

    func testGuardFollowsTheLineAndCutsAnotherReply() {
        let lens = "Lens is off for now; I'll keep talking."
        XCTAssertEqual(ScriptedLineGuard.verdict(expected: lens, spoken: lens), .ok)
        XCTAssertEqual(ScriptedLineGuard.verdict(expected: lens, spoken: "The lens is off for now, I'll keep talking."), .ok)
        XCTAssertEqual(ScriptedLineGuard.verdict(expected: lens, spoken: "Lens is off for now; I\u{2019}ll keep talking."), .ok,
                       "curly apostrophes fold")
        XCTAssertEqual(ScriptedLineGuard.verdict(expected: lens, spoken: "Sure, happy to help with that file."),
                       .diverged(words: 7), "a synthetic unrelated reply: three content words, none from the line")
        XCTAssertEqual(ScriptedLineGuard.verdict(expected: lens, spoken: lens + " Also, about the rest."), .diverged(words: 12),
                       "more than three words past the line")
        XCTAssertEqual(ScriptedLineGuard.verdict(expected: lens, spoken: "Lens"), .pending, "a word still streaming")
        XCTAssertEqual(ScriptedLineGuard.verdict(expected: lens, spoken: "Lens is "), .pending)
        XCTAssertEqual(ScriptedLineGuard.verdict(expected: "I lost the mic.", spoken: "Sorry, I didn't catch that."),
                       .diverged(words: 5), "a short line: its two content words")
        XCTAssertEqual(ScriptedLineGuard.verdict(expected: "The display's on.", spoken: "The display is on."), .ok,
                       "a possessive folds")
        XCTAssertEqual(ScriptedLineGuard.verdict(expected: "Got it, Tom.", spoken: "Got it, Tom."), .ok)
    }

    func testGuardStopwordsNeverDecideAMatch() {
        // Before point 11 "I", "a", "the", "you" were enough for a match; the content words decide now.
        XCTAssertEqual(ScriptedLineGuard.verdict(expected: "I lost the mic.", spoken: "I think the weather is fine."),
                       .diverged(words: 6))
    }

    func testReconnectLineAllowsAShortQuestion() {
        let line = "Lost you for a second."
        let extra = ScriptedLinePolicy.rule(reason: "reconnected").extraWords
        XCTAssertEqual(ScriptedLineGuard.verdict(expected: line, spoken: "Lost you for a second. Still want the trains?",
                                                 extraWords: extra), .ok)
        if case .diverged = ScriptedLineGuard.verdict(expected: line, spoken: "Lost you for a second. Anyway the forecast "
                                                      + "for later today is mostly dry.", extraWords: extra) {} else {
            XCTFail("an answer after the line is cut")
        }
    }

    // MARK: Wire shapes and refusals (Critique MUST-1, MUST-4, point 13)

    func testNoContextInstructionsPinned() {
        XCTAssertEqual(ScriptedLine.noContextInstructions("Camera's still off.", discretion: []),
                       "Say exactly the following, and nothing else, in a calm, natural voice:\nCamera's still off.")
        XCTAssertEqual(ScriptedLine.noContextInstructions("X.", discretion: ["Output: lens only (quiet).", "Y"]),
                       "Say exactly the following, and nothing else, in a calm, natural voice:\nX.\nOutput: lens only (quiet).\nY")
        XCTAssertEqual(ScriptedLine.exactInstruction("I lost the mic."), "Say exactly this, and nothing else: \"I lost the mic.\"",
                       "today's wording for the full-context shapes")
    }

    func testResponseBodyShapes() {
        let noContext = JSONValue.object(ScriptedLine.responseBody(instructions: "Say it", noContext: true, tag: "l7"))
        XCTAssertEqual(noContext.encodedString(),
                       #"{"input":[],"instructions":"Say it","metadata":{"aster_line":"l7"},"tool_choice":"none"}"#)
        let tagged = JSONValue.object(ScriptedLine.responseBody(instructions: "Say it", noContext: false, tag: "l8"))
        XCTAssertEqual(tagged.encodedString(), #"{"instructions":"Say it","metadata":{"aster_line":"l8"}}"#)
        let bare = JSONValue.object(ScriptedLine.responseBody(instructions: "Say it", noContext: true, tag: nil))
        XCTAssertEqual(bare.encodedString(), #"{"input":[],"instructions":"Say it","tool_choice":"none"}"#)
        XCTAssertEqual(ScriptedLine.tag(12), "l12")
    }

    /// s1025 r3 (unit fallback): the minimal context, the shape after a refused no-context create. The same exact-words
    /// instructions, an input of one system message that carries them (none of the conversation), `tool_choice: "none"`
    /// on the response and the tag.
    func testMinimalContextBodyPinned() {
        let text = ScriptedLine.noContextInstructions("Lens is off for now; I'll keep talking.", discretion: [])
        let body = JSONValue.object(ScriptedLine.minimalContextBody(instructions: text, tag: "l9"))
        XCTAssertEqual(body.encodedString(),
                       #"{"input":[{"content":[{"text":"Say exactly the following, and nothing else, in a calm, natural voice:\nLens is off for now; I'll keep talking.","type":"input_text"}],"role":"system","type":"message"}],"instructions":"Say exactly the following, and nothing else, in a calm, natural voice:\nLens is off for now; I'll keep talking.","metadata":{"aster_line":"l9"},"tool_choice":"none"}"#)
        let bare = JSONValue.object(ScriptedLine.minimalContextBody(instructions: "Say it", tag: nil))
        XCTAssertEqual(bare.encodedString(),
                       #"{"input":[{"content":[{"text":"Say it","type":"input_text"}],"role":"system","type":"message"}],"instructions":"Say it","tool_choice":"none"}"#)
    }

    /// MG2 (s1025 r3): the minimal context carries the line twice (its instructions and its one message), so the send
    /// audit's redaction (ToolRouter.redactSealed) runs over both, each with its own path; the no-context body has its
    /// instructions only. Synthetic text.
    func testEveryTextOfAScriptedBodyGoesThroughTheSealedRedaction() {
        var paths: [String] = []
        let redact: (String, String) -> String = { text, path in
            paths.append(path)
            return text.replacingOccurrences(of: "4471", with: "[sealed]")
        }
        let minimal = ScriptedLine.mapTexts(ScriptedLine.minimalContextBody(instructions: "Say: code 4471.", tag: "l1"), redact)
        XCTAssertEqual(JSONValue.object(minimal).encodedString(),
                       #"{"input":[{"content":[{"text":"Say: code [sealed].","type":"input_text"}],"role":"system","type":"message"}],"instructions":"Say: code [sealed].","metadata":{"aster_line":"l1"},"tool_choice":"none"}"#)
        XCTAssertEqual(paths, ["response", "response_input"])
        paths = []
        let noContext = ScriptedLine.mapTexts(ScriptedLine.responseBody(instructions: "Say: code 4471.", noContext: true, tag: "l2"),
                                              redact)
        XCTAssertEqual(JSONValue.object(noContext).encodedString(),
                       #"{"input":[],"instructions":"Say: code [sealed].","metadata":{"aster_line":"l2"},"tool_choice":"none"}"#)
        XCTAssertEqual(paths, ["response"])
    }

    /// r2 fix (review #10, #12): a shape falls back one step on a refusal (an `error` naming its create; silence is a
    /// stall, never a refusal), for the rest of that call only: the router starts every call with a fresh
    /// `ScriptedCreateSupport` (R2CreateGateHostTests.testAShapeTheServerRefusesFallsBackForThatCallOnly).
    /// s1025 r3 (unit fallback): the fallback gains a step. No context refused, the minimal context comes next (the
    /// same words, one system message of them as the whole input), then the whole conversation, tagged, then today's
    /// create.
    func testRefusedShapesFallBackOneStepForTheCall() {
        XCTAssertEqual(ScriptedCreateSupport.Shape.allCases.map(\.rawValue),
                       ["no_context", "minimal_context", "tagged", "legacy"], "the fallback order")
        var support = ScriptedCreateSupport()
        XCTAssertEqual(support.shape(needsContext: false), .noContext)
        XCTAssertEqual(support.shape(needsContext: true), .tagged, "the reconnect line needs the conversation")
        XCTAssertTrue(support.tagged(.noContext))
        XCTAssertTrue(support.refused(.noContext))
        XCTAssertEqual(support.shape(needsContext: false), .minimalContext, "no context refused: the minimal context")
        XCTAssertEqual(support.shape(needsContext: true), .tagged, "never the reconnect line's shape")
        XCTAssertTrue(support.tagged(.minimalContext))
        XCTAssertTrue(support.refused(.minimalContext))
        XCTAssertEqual(support.shape(needsContext: false), .tagged)
        XCTAssertTrue(support.refused(.tagged))
        XCTAssertEqual(support.shape(needsContext: false), .legacy)
        XCTAssertFalse(support.tagged(.legacy))
        XCTAssertFalse(support.refused(.legacy), "nothing left: the line is dropped")
        XCTAssertEqual(ScriptedInFlight.stallAfter, 3)
    }

    /// s1025 r3 (unit fallback): once no context and the minimal context were both refused in a call, a status line
    /// with exact words has no shape left in it: it is never sent over the whole conversation, where the model answered
    /// the previous ask and the guard cut it (round 2's bench: the lens line said in 1/16 and 1/24 trials). Answer and
    /// ending lines, and the reconnect line (it needs the conversation), still go over it, tagged. The queue drops the
    /// status lines as refused.
    func testAStatusLineIsNeverSentOverTheWholeConversation() {
        let status = ["lens_lost", "lens_lost_held", "mic_lost", "mic_lost:silent", "notice:battery_low",
                      "notice_held:eligibility_nil", "quick_timeout", "longer_timeout", "search_timeout",
                      "search_hand_back", "look_line"]
        let others = ["camera_perm", "lens_status", "profile_saved", "voice_cmd:record", CalendarSpeech.lineReason,
                      "forget_conversation", "notice:thermal", "notice_held:battery_critical"]
        let reconnect = OwedScriptedLine(id: 99, reason: "reconnected", words: "Lost you for a second.",
                                         instructions: "A synthetic full-context prompt.", requestedAt: 0, notBefore: 0)
        func shapes(_ support: ScriptedCreateSupport, _ reasons: [String]) -> Set<ScriptedCreateSupport.Shape?> {
            Set(reasons.map { support.shape(for: line(1, $0, at: 0)) })
        }
        var support = ScriptedCreateSupport()
        XCTAssertEqual(shapes(support, status + others), [.noContext])
        XCTAssertEqual(support.shape(for: reconnect), .tagged)
        XCTAssertTrue(support.refused(.noContext))
        XCTAssertEqual(shapes(support, status + others), [.minimalContext])
        XCTAssertEqual(support.shape(for: reconnect), .tagged)
        XCTAssertTrue(support.refused(.minimalContext))
        XCTAssertEqual(shapes(support, status), [nil], "no shape left: never the whole conversation")
        XCTAssertEqual(shapes(support, others), [.tagged], "answers and ending lines go over it, tagged")
        XCTAssertEqual(support.shape(for: reconnect), .tagged, "the reconnect line needs the conversation")
        XCTAssertTrue(support.refused(.tagged))
        XCTAssertEqual(shapes(support, status), [nil])
        XCTAssertEqual(shapes(support, others), [.legacy])
        XCTAssertEqual(support.shape(for: reconnect), .legacy)
        // The queue drops them as refused; the rest stays owed.
        var queue = ScriptedLineQueue()
        queue.add(line(1, "lens_lost", at: 0))
        queue.add(line(2, "camera_perm", at: 0))
        queue.add(reconnect)
        queue.add(line(3, "mic_lost", at: 1))
        let dropped = queue.refuse { support.shape(for: $0) == nil }
        XCTAssertEqual(dropped.map(\.why), [.refused, .refused])
        XCTAssertEqual(dropped.map(\.line.reason), ["lens_lost", "mic_lost"])
        XCTAssertEqual(queue.reasons, ["camera_perm", "reconnected"])
    }

    // MARK: Attribution (Critique MUST-1, T3)

    func testTaggedResponseTakesItsOwnEntryAndARefusalLeavesAtOnce() {
        var book = ResponseOriginBook()
        book.notePhoneCreate(reason: "quick_result", at: 0)
        book.notePhoneCreate(reason: "lens_lost", at: 0.1, key: "l1")
        // The line's own response arrives first, tagged: it takes its entry, not the result's.
        XCTAssertEqual(book.noteResponseCreated(id: "r1", now: 0.2, taggedKey: "l1", taggedOrigin: .phone(reason: "lens_lost")),
                       .phone(reason: "lens_lost"))
        XCTAssertEqual(book.noteResponseCreated(id: "r2", now: 0.3), .phone(reason: "quick_result"))
        // A refused line leaves at once: the wearer's next reply is never labelled with it.
        book.notePhoneCreate(reason: "camera_perm", at: 1, key: "l2")
        XCTAssertTrue(book.isOwed(key: "l2"))
        book.dropOwed(key: "l2")
        XCTAssertFalse(book.isOwed(key: "l2"))
        XCTAssertEqual(book.noteResponseCreated(id: "r3", now: 2), .wearerVoice)
    }

    func testDeliveryBookStaysInStepWithTaggedLines() {
        var deliveries = DeliveryBook()
        let d = ResultDelivery(kind: .quick, callId: "c1", query: "q")
        deliveries.noteCreateSent([d], at: 0)
        deliveries.noteCreateSent([], at: 0.1, key: "l1")
        deliveries.noteResponseCreated(id: "line", now: 0.2, taggedKey: "l1")
        deliveries.noteResponseCreated(id: "result", now: 0.3)
        XCTAssertEqual(deliveries.byResponse["result"], [d], "the result's response still carries its delivery")
        XCTAssertNil(deliveries.byResponse["line"])
        deliveries.noteCreateSent([], at: 1, key: "l2")
        deliveries.dropOwed(key: "l2")
        deliveries.noteCreateSent([d], at: 1.1)
        deliveries.noteResponseCreated(id: "next", now: 1.2)
        XCTAssertEqual(deliveries.byResponse["next"], [d])
    }

    // MARK: Helpers

    private func line(_ id: Int, _ reason: String, at t: Double, notBefore: Double? = nil) -> OwedScriptedLine {
        OwedScriptedLine(id: id, reason: reason, words: "A synthetic phone line.", instructions: nil, requestedAt: t,
                         notBefore: notBefore ?? t)
    }
}
