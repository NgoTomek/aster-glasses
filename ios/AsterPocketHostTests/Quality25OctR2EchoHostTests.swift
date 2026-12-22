// s1025 r2 (item 2) through the REAL ConversationController, ToolRouter and LensController: Aster's own lens line came
// back through the glasses mic and was transcribed as the wearer (boot 7f97f8c2, 11:53:27-30). The server's VAD cut the
// line at speech_started (its interrupt), 2.9 s before any transcript existed, and the model then answered the echo.
// Now the echo is never answered or kept as the wearer's, voice barge-in is off for a short hold so the echo cannot cut
// Aster again, and the cut line is said once more while it is still true. The playout evidence is a Debug override.
// Event order from the probe log; synthetic ids and words. Nothing here is hardware-verified.
//
// s1025 r2 fix-up (skeptic must-fix): an echo is speech that starts while the reply is audible, within
// `EchoGuard.onsetWithin` of it becoming audible, in the reply's opening words. The harness now plays the reply before
// its echo (`playoutChanged`: on 25 Oct playout_audible at 11:53:26.906 came before speech_started at 27.133), and the
// wearer's answer right after Aster's question drains, or a barge-in later in a reply, is answered as before.
//
// s1025 r2 re-check (must-fix): the wearer who asks again just as the reply starts, when the reply opens with the
// question's words, is answered and kept (`EchoGuard.Verdict.askedAgain`, logged `echo_asked_again`).
//
// s1025 r3 (T5): a model reply (the wearer's, or a delivered result's) that the server cut at the echo's speech start is
// said once more, once, as a phone line with exact words: its whole sentences (`EchoResay`). Never after a re-ask or
// other words, never for a phone line (its own respeak) or a reply with a function call, never once a newer wearer turn
// got its own reply, never for a cut more than 8 s old. No 25 Oct case: the only echo cut the lens line.

import XCTest
@testable import AsterPocket

@MainActor
final class Quality25OctR2EchoHostTests: XCTestCase {
    private func harness() async -> R2BHarness {
        let h = R2BHarness()
        h.conversation.options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1)
        await h.start()
        return h
    }

    /// The lens line through the real path: lost, the once-per-wear event, 3 s, its tagged create and response.
    private func sayLensLine(_ h: R2BHarness) {
        h.lens.handle(directive: .lensLost(.lensOff))
        h.conversation.handle(lensEvent: .firstLossThisWear)
        for _ in 0..<35 { h.tick() }
        XCTAssertEqual(h.creates.count, 1, "the lens line's create")
        h.server(.responseCreated(responseId: "resp_line", metadata: ["aster_line": "l1"]))
        h.server(.outputTranscriptDelta(responseId: "resp_line", delta: ConversationController.lensLossLine))
        h.server(.outputTranscriptDone(responseId: "resp_line", transcript: ConversationController.lensLossLine))
        h.server(.responseDone(responseId: "resp_line", status: "completed", functionCalls: []))
    }

    /// The glasses mic hears the line as it starts playing; the server cuts it (`cut`: its interrupt is on) and turns the
    /// echo into a turn. The player's audible edge comes first, as in the probe log.
    private func echoCutsTheLine(_ h: R2BHarness, item: String = "item_echo", response: String = "resp_line",
                                 cut: Bool = true) {
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        h.server(.speechStarted(itemId: item, audioStartMs: 358_668))
        if cut { h.server(.outputAudioBufferCleared(responseId: response)) }
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: item, audioEndMs: 360_420))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
    }

    /// Aster asks something (a reply to the wearer): its words, then its audio plays and drains.
    private func askAndDrain(_ h: R2BHarness, question: String, response: String) async {
        h.server(.responseCreated(responseId: response))
        h.server(.outputTranscriptDelta(responseId: response, delta: question))
        h.server(.outputTranscriptDone(responseId: response, transcript: question))
        h.server(.responseDone(responseId: response, status: "completed", functionCalls: []))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        await h.settle(0.3)
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
    }

    private func interruptOff(_ h: R2BHarness) -> Int {
        h.sent.filter {
            guard case .sessionUpdate(let s) = $0 else { return false }
            return s["audio"]?["input"]?["turn_detection"]?["interrupt_response"] == .bool(false)
        }.count
    }

    private func interruptOn(_ h: R2BHarness) -> Int {
        h.sent.filter {
            guard case .sessionUpdate(let s) = $0 else { return false }
            return s["audio"]?["input"]?["turn_detection"]?["interrupt_response"] == .bool(true)
        }.count
    }

    /// 25 Oct: the reply to the echo is cancelled, the echo is never the wearer's line, voice barge-in goes off for the
    /// hold, and the cut lens line (still true: the lens is still off) is owed once more.
    func testAstersOwnLineHeardBackIsNeitherAnsweredNorKept() async {
        let h = await harness()
        defer { h.cleanUp() }
        sayLensLine(h)
        echoCutsTheLine(h)
        h.server(.responseCreated(responseId: "resp_echo"))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_echo")), "the reply to the echo is cancelled")
        XCTAssertFalse(h.conversation.transcript.contains("You: Lens is off"), "never the wearer's line")
        XCTAssertEqual(h.records("echo_heard").count, 1)
        XCTAssertEqual(interruptOff(h), 1, "voice barge-in is off for the hold: the echo cannot cut Aster again")
        XCTAssertTrue(h.conversation.halfDuplexNow, "the lens says Pinch to stop meanwhile")
        XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_lost"], "the cut line is said once more")
        // The line plays again and a second echo of it changes nothing more (said again once, the hold is already on:
        // the server no longer cuts the line).
        h.server(.responseCreated(responseId: "resp_line_2"))
        h.server(.outputTranscriptDelta(responseId: "resp_line_2", delta: ConversationController.lensLossLine))
        echoCutsTheLine(h, item: "item_echo_2", response: "resp_line_2", cut: false)
        h.server(.inputTranscriptCompleted(itemId: "item_echo_2", transcript: "Lens is off for now"))
        XCTAssertEqual(h.records("echo_heard").count, 2)
        XCTAssertEqual(interruptOff(h), 1)
        XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_lost"], "never owed twice")
    }

    /// s1025 r3 (re-check 3, should-fix): the lens line heard back as five words or more whose first word the recogniser
    /// misheard ("Lenz is off …") or put a short word in front of ("The lens is off …") was let through by 510ca33's
    /// opening rule: its reply was not cancelled and echo_heard stayed 0, so the model answered Aster's own lens line, the
    /// 25 Oct failure. It is caught as the exact echo is: the reply cancelled, the hold on, the cut line owed once more.
    func testTheLensLineEchoWithAMisheardOrAddedFirstWordIsCaught() async {
        for heard in ["Lenz is off for now, I'll keep", "The lens is off for now"] {
            let h = await harness()
            defer { h.cleanUp() }
            sayLensLine(h)
            echoCutsTheLine(h)
            h.server(.responseCreated(responseId: "resp_echo"))
            h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: heard))
            XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_echo")), "the echo's reply is cancelled: \(heard)")
            XCTAssertEqual(h.records("echo_heard").count, 1, heard)
            XCTAssertEqual(interruptOff(h), 1, "voice barge-in is off for the hold: \(heard)")
            XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_lost"], "the cut line is said once more: \(heard)")
            XCTAssertNil(h.conversation.lastUserUtterance, "never the wearer's line: \(heard)")
        }
    }

    /// The transcript can land before the server's response for the echo: that response is cancelled at its creation.
    func testAnEchoWhoseWordsComeFirstHasItsResponseCancelledAtCreation() async {
        let h = await harness()
        defer { h.cleanUp() }
        sayLensLine(h)
        echoCutsTheLine(h)
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        XCTAssertTrue(h.cancels.isEmpty)
        h.server(.responseCreated(responseId: "resp_echo"))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_echo")])
    }

    /// A real barge-in (other words over Aster) is the wearer's turn as before: never cancelled, kept, no hold.
    func testARealBargeInIsAnsweredAsBefore() async {
        let h = await harness()
        defer { h.cleanUp() }
        sayLensLine(h)
        echoCutsTheLine(h, item: "item_wearer")
        h.server(.responseCreated(responseId: "resp_wearer"))
        h.server(.inputTranscriptCompleted(itemId: "item_wearer", transcript: "What's the weather tomorrow"))
        XCTAssertTrue(h.cancels.isEmpty)
        XCTAssertTrue(h.records("echo_heard").isEmpty)
        XCTAssertEqual(interruptOff(h), 0)
        XCTAssertFalse(h.conversation.halfDuplexNow)
    }

    /// The cut line is not said again once its cause is gone (the lens came back meanwhile).
    func testACutLineWhoseCauseWentIsNotSaidAgain() async {
        let h = await harness()
        defer { h.cleanUp() }
        sayLensLine(h)
        echoCutsTheLine(h)
        h.lens.debugForceAvailableForTests()
        h.server(.responseCreated(responseId: "resp_echo"))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        XCTAssertEqual(h.records("echo_heard").count, 1)
        XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty)
    }

    /// s1025 r2 fix-up (skeptic must-fix): Aster asks; 0.3-0.8 s after its audio drained the wearer answers with the
    /// option's name, or confirms in Aster's own words. Both are the wearer's: answered, kept, and voice barge-in is never
    /// turned off (round 2 dropped both as echoes and held barge-in off for 30 s).
    func testAnAnswerRightAfterAstersQuestionIsAnswered() async {
        let cases: [(asked: String, answer: String, after: Double)] = [
            ("Do you want the Kestrel Rooms or the Avonmere Arena?", "The Kestrel Rooms.", 0.3),
            ("Shall I book the table for seven?", "Yes, book the table for seven.", 0.7),
        ]
        for (n, c) in cases.enumerated() {
            let h = await harness()
            defer { h.cleanUp() }
            await askAndDrain(h, question: c.asked, response: "resp_q\(n)")
            await h.settle(c.after)
            h.server(.speechStarted(itemId: "item_a\(n)", audioStartMs: 20_000))
            h.server(.speechStopped(itemId: "item_a\(n)", audioEndMs: 21_400))
            h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
            h.server(.responseCreated(responseId: "resp_a\(n)"))
            h.server(.inputTranscriptCompleted(itemId: "item_a\(n)", transcript: c.answer))
            XCTAssertTrue(h.cancels.isEmpty, "answered: \(c.answer)")
            XCTAssertTrue(h.records("echo_heard").isEmpty, c.answer)
            XCTAssertEqual(interruptOff(h), 0, "voice barge-in is never turned off: \(c.answer)")
            XCTAssertFalse(h.conversation.halfDuplexNow, c.answer)
            XCTAssertEqual(h.conversation.lastUserUtterance?.text, c.answer, "the wearer's line")
        }
    }

    /// A barge-in more than `onsetWithin` into a reply is the wearer's, even when it repeats the reply's opening words.
    func testABargeInLaterInAReplyIsAnswered() async {
        let h = await harness()
        defer { h.cleanUp() }
        let reply = "The Kestrel Rooms is cheaper, at twenty-eight pounds."
        h.server(.responseCreated(responseId: "resp_r"))
        h.server(.outputTranscriptDelta(responseId: "resp_r", delta: reply))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        await h.settle(EchoGuard.onsetWithin + 0.3)
        h.server(.speechStarted(itemId: "item_b", audioStartMs: 30_000))
        h.server(.outputAudioBufferCleared(responseId: "resp_r"))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: "item_b", audioEndMs: 31_000))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_b"))
        h.server(.inputTranscriptCompleted(itemId: "item_b", transcript: "The Kestrel Rooms."))
        XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_b")))
        XCTAssertTrue(h.records("echo_heard").isEmpty)
        XCTAssertEqual(interruptOff(h), 0)
        XCTAssertEqual(h.conversation.lastUserUtterance?.text, "The Kestrel Rooms.")
    }

    /// The wearer's question through the real path (its speech, the server's commit and response, its transcript), and
    /// the reply to it starting to play: its words, then the player's first audible edge.
    private func askAndHearTheReplyStart(_ h: R2BHarness, question: String, reply: String, transcriptLate: Bool) {
        h.server(.speechStarted(itemId: "item_q1", audioStartMs: 10_000))
        h.server(.speechStopped(itemId: "item_q1", audioEndMs: 11_600))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_1"))
        if !transcriptLate { h.server(.inputTranscriptCompleted(itemId: "item_q1", transcript: question)) }
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: reply))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
    }

    /// s1025 r2 re-check (must-fix): the wearer asks again just as the reply starts; the reply opens with the question's
    /// own words. The server already cut the reply at the repeat's speech_started (its interrupt), so a cancelled answer to
    /// the repeat would leave half a second of Aster, then silence with "Pinch to stop" for 30 s. The repeat is answered,
    /// kept as the wearer's line, and voice barge-in is never turned off; whether the question's own transcript landed
    /// before the repeat began or only after it.
    func testAReAskAsTheReplyStartsIsAnswered() async {
        let question = "When's the next train to York?"
        for transcriptLate in [false, true] {
            let h = await harness()
            defer { h.cleanUp() }
            askAndHearTheReplyStart(h, question: question, reply: "The next train to York leaves at 18:05 from platform 4.",
                                    transcriptLate: transcriptLate)
            await h.settle(0.3)
            h.server(.speechStarted(itemId: "item_q2", audioStartMs: 14_000))
            h.server(.outputAudioBufferCleared(responseId: "resp_1"))
            h.realtime.debugPlayoutActiveForTests = false
            h.conversation.playoutChanged(active: false, monoNs: 0)
            if transcriptLate { h.server(.inputTranscriptCompleted(itemId: "item_q1", transcript: question)) }
            h.server(.speechStopped(itemId: "item_q2", audioEndMs: 15_700))
            h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
            h.server(.responseCreated(responseId: "resp_2"))
            h.server(.inputTranscriptCompleted(itemId: "item_q2", transcript: question))
            XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_2")), "the repeat is answered (late \(transcriptLate))")
            XCTAssertTrue(h.records("echo_heard").isEmpty, "never Aster's echo (late \(transcriptLate))")
            XCTAssertEqual(interruptOff(h), 0, "voice barge-in is never turned off (late \(transcriptLate))")
            XCTAssertFalse(h.conversation.halfDuplexNow)
            XCTAssertEqual(h.conversation.lastUserUtterance?.text, question, "kept as the wearer's line")
            XCTAssertFalse(h.conversation.sideTalkItemIds.contains("item_q2"), "never side talk")
            XCTAssertEqual(h.records("echo_asked_again").count, 1)
        }
    }

    /// The wearer's question (its transcript `firstTranscript`), the reply to it playing, and the wearer asking again 0.3 s
    /// into it (`again`); `firstLandsLast`: the question's own transcript lands only after the repeat's.
    private func askAgainAsTheReplyStarts(_ h: R2BHarness, firstTranscript: String, reply: String, again: String,
                                          firstLandsLast: Bool = false) async {
        askAndHearTheReplyStart(h, question: firstTranscript, reply: reply, transcriptLate: firstLandsLast)
        await h.settle(0.3)
        h.server(.speechStarted(itemId: "item_q2", audioStartMs: 14_000))
        h.server(.outputAudioBufferCleared(responseId: "resp_1"))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: "item_q2", audioEndMs: 15_700))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_2"))
        h.server(.inputTranscriptCompleted(itemId: "item_q2", transcript: again))
        if firstLandsLast { h.server(.inputTranscriptCompleted(itemId: "item_q1", transcript: firstTranscript)) }
    }

    /// s1025 r2 re-check 2 (should-fix): the residual re-asks through the real controller. The question's transcript wrote
    /// the time in digits and the repeat in words, or the question's transcript landed only after the repeat's: the
    /// repeat's answer was cancelled as Aster's echo (echo_heard), leaving half a second of Aster and then silence with
    /// "Pinch to stop" for 30 s. Both are answered, kept as the wearer's line, and voice barge-in is never turned off.
    func testAReAskWithDigitsFirstOrWhoseQuestionLandsLastIsAnswered() async {
        let cases: [(first: String, reply: String, again: String, last: Bool)] = [
            ("Is the 6:30 to Leeds on time?", "The six thirty to Leeds is on time.", "Is the six thirty to Leeds on time?", false),
            ("Set an alarm for 6:30.", "Setting an alarm for six thirty.", "Set an alarm for six thirty.", false),
            ("Is the Fennick bridge closed today?", "The Fennick bridge is closed today until four.",
             "Is the Fennick bridge closed today?", true),
        ]
        for c in cases {
            let h = await harness()
            defer { h.cleanUp() }
            await askAgainAsTheReplyStarts(h, firstTranscript: c.first, reply: c.reply, again: c.again, firstLandsLast: c.last)
            XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_2")), "answered: \(c.again)")
            XCTAssertTrue(h.records("echo_heard").isEmpty, "never Aster's echo: \(c.again)")
            XCTAssertEqual(interruptOff(h), 0, "voice barge-in is never turned off: \(c.again)")
            XCTAssertFalse(h.conversation.sideTalkItemIds.contains("item_q2"), "never side talk: \(c.again)")
            XCTAssertEqual(h.conversation.lastUserUtterance?.text, c.again, "kept as the wearer's line")
        }
    }

    /// s1025 r2 re-check 2 (should-fix): the 25 Oct lens-line echo came back when the wearer's own previous line held
    /// "lens is off" in order ("The lens is off again.", "My lens is off."): the echo ("Lens is off", 0.227 s into the
    /// line) was let through as the wearer asking again, so its reply was not cancelled and the model answered Aster's
    /// own line, as on 25 Oct, and the cut line was not said again. A phone line with fixed words never restates the
    /// wearer: its echo is caught whatever the wearer said before.
    func testTheLensLineEchoIsCaughtAfterTheWearerSaidTheLensIsOff() async {
        for previous in ["My lens is off.", "The lens is off again.", "Hey Aster, lens is off."] {
            let h = await harness()
            defer { h.cleanUp() }
            h.server(.inputTranscriptCompleted(itemId: "item_w0", transcript: previous))
            XCTAssertEqual(h.conversation.lastUserUtterance?.text, previous)
            sayLensLine(h)
            echoCutsTheLine(h)
            h.server(.responseCreated(responseId: "resp_echo"))
            h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
            XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_echo")), "the echo's reply is cancelled: \(previous)")
            XCTAssertEqual(h.records("echo_heard").count, 1, previous)
            XCTAssertTrue(h.records("echo_asked_again").isEmpty, "never the wearer asking again: \(previous)")
            XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_lost"], "the cut line is said once more: \(previous)")
            XCTAssertEqual(h.conversation.lastUserUtterance?.text, previous, "never the wearer's line")
        }
    }

    /// s1025 r2 re-check 2 (should-fix): the wearer's previous line outlives calls until Forget, so a line said long
    /// before could make an echo of a reply that restates it look like the wearer asking again. Only a line from the last
    /// `EchoGuard.previousWithin` (15) seconds counts: 20 s on, the echo of "The next train to York leaves …" is caught.
    func testAnOldWearerLineNeverMakesAnEchoTheWearers() async {
        let h = await harness()
        defer { h.cleanUp() }
        let reply = "The next train to York leaves at 18:05 from platform 4."
        h.conversation.lastUserUtterance = ("The next train to York?", h.conversation.now - 20)
        h.server(.responseCreated(responseId: "resp_r"))
        h.server(.outputTranscriptDelta(responseId: "resp_r", delta: reply))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        await h.settle(0.2)
        h.server(.speechStarted(itemId: "item_e", audioStartMs: 40_000))
        h.server(.outputAudioBufferCleared(responseId: "resp_r"))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: "item_e", audioEndMs: 41_200))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_e"))
        h.server(.inputTranscriptCompleted(itemId: "item_e", transcript: "The next train to York"))
        XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_e")), "the echo's reply is cancelled")
        XCTAssertEqual(h.records("echo_heard").count, 1)
        XCTAssertTrue(h.records("echo_asked_again").isEmpty)
    }

    /// The same words heard straight after a line let through as asked again are an echo: an echo of a reply that
    /// restates the wearer's words never loops (each round would match the round before).
    func testAnEchoRightAfterAnAskedAgainLineIsAnEcho() async {
        let question = "When's the next train to York?"
        let reply = "The next train to York leaves at 18:05 from platform 4."
        let h = await harness()
        defer { h.cleanUp() }
        askAndHearTheReplyStart(h, question: question, reply: reply, transcriptLate: false)
        await h.settle(0.3)
        h.server(.speechStarted(itemId: "item_q2", audioStartMs: 14_000))
        h.server(.outputAudioBufferCleared(responseId: "resp_1"))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: "item_q2", audioEndMs: 15_700))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_2"))
        h.server(.inputTranscriptCompleted(itemId: "item_q2", transcript: question))
        XCTAssertEqual(h.records("echo_asked_again").count, 1)
        // The answer to the repeat starts and the same words come back within its onset.
        h.server(.outputTranscriptDelta(responseId: "resp_2", delta: reply))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        h.server(.speechStarted(itemId: "item_q3", audioStartMs: 17_000))
        h.server(.outputAudioBufferCleared(responseId: "resp_2"))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: "item_q3", audioEndMs: 18_200))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_3"))
        h.server(.inputTranscriptCompleted(itemId: "item_q3", transcript: "The next train to York"))
        XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_3")), "the second round is an echo")
        XCTAssertEqual(h.records("echo_heard").count, 1)
        XCTAssertEqual(interruptOff(h), 1)
    }

    /// s1025 r2 fix-up (skeptic should-fix): the hold ends through the controller's own tick (with `echoHoldTick` removed
    /// from `tick()` every test stayed green, and voice barge-in never came back after an echo).
    func testTheControllersTickEndsTheHold() async {
        let h = await harness()
        defer { h.cleanUp() }
        h.conversation.addOns.echoHalfDuplexHold = 0.2
        sayLensLine(h)
        echoCutsTheLine(h)
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        XCTAssertTrue(h.conversation.halfDuplexNow)
        h.conversation.debugTickForTests()
        XCTAssertTrue(h.conversation.halfDuplexNow, "not before the hold ends")
        await h.settle(0.3)
        h.conversation.debugTickForTests()
        XCTAssertFalse(h.conversation.halfDuplexNow)
        XCTAssertEqual(interruptOn(h), 1, "voice barge-in is back")
    }

    /// The hold ends by itself: voice barge-in comes back.
    func testTheHalfDuplexHoldEnds() async {
        let h = await harness()
        defer { h.cleanUp() }
        h.conversation.addOns.echoHalfDuplexHold = 0.2
        sayLensLine(h)
        echoCutsTheLine(h)
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        XCTAssertTrue(h.conversation.halfDuplexNow)
        await h.settle(0.3)
        h.conversation.echoHoldTick()
        XCTAssertFalse(h.conversation.halfDuplexNow)
        XCTAssertEqual(interruptOn(h), 1, "voice barge-in is back")
        XCTAssertEqual(h.records("echo_half_duplex").last?.data["phase"]?.stringValue, "off")
    }

    // MARK: s1025 r3 (re-check 3): a question asked well before the reply

    /// A server event received `seconds` before now: a question asked earlier carries its own receive times.
    private func serverAgo(_ h: R2BHarness, _ seconds: Double, _ event: RealtimeServerEvent) {
        h.conversation.handle(update: .server(event, receivedMonoNs: ProbeClock.monoNs() - UInt64(seconds * 1_000_000_000)))
    }

    /// The wearer's question `ago` seconds before now through the real path (its speech, the server's commit and
    /// response, its transcript) and Aster's holding line then; `stray`: a speech start with no words between (a cough).
    /// Then the answer (a later response, as a slow lookup's) starts playing now.
    private func askEarlierAndHearTheAnswerStart(_ h: R2BHarness, question: String, answer: String, ago: Double,
                                                 stray: Bool) {
        serverAgo(h, ago, .speechStarted(itemId: "item_q1", audioStartMs: 10_000))
        serverAgo(h, ago - 1.6, .speechStopped(itemId: "item_q1", audioEndMs: 11_600))
        serverAgo(h, ago - 1.6, .other(type: "input_audio_buffer.committed", raw: .object([:])))
        serverAgo(h, ago - 1.7, .responseCreated(responseId: "resp_1"))
        serverAgo(h, ago - 2.5, .inputTranscriptCompleted(itemId: "item_q1", transcript: question))
        serverAgo(h, ago - 2.6, .outputTranscriptDelta(responseId: "resp_1", delta: "Let me check."))
        serverAgo(h, ago - 2.7, .responseDone(responseId: "resp_1", status: "completed", functionCalls: []))
        if stray {
            serverAgo(h, ago / 2, .speechStarted(itemId: "item_n", audioStartMs: 20_000))
            serverAgo(h, ago / 2 - 0.4, .speechStopped(itemId: "item_n", audioEndMs: 20_400))
        }
        h.server(.responseCreated(responseId: "resp_2"))
        h.server(.outputTranscriptDelta(responseId: "resp_2", delta: answer))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
    }

    /// Speech 0.3 s into the answer, which the server cuts (its interrupt), and its words `heard`.
    private func speechAsTheAnswerStarts(_ h: R2BHarness, heard: String) async {
        await h.settle(0.3)
        h.server(.speechStarted(itemId: "item_q2", audioStartMs: 40_000))
        h.server(.outputAudioBufferCleared(responseId: "resp_2"))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: "item_q2", audioEndMs: 41_700))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_3"))
        h.server(.inputTranscriptCompleted(itemId: "item_q2", transcript: heard))
    }

    /// s1025 r3 (re-check 3, should-fix): the wearer asks again as the answer starts, the question asked well before it
    /// (a slow lookup). f7cdc61 let only a previous line from the last 15 s make such a repeat the wearer's, so from 15 s
    /// after the question the repeat's answer was cancelled as Aster's echo (echo_heard): half a second of Aster, then
    /// silence with "Pinch to stop" for 30 s. The question of the turn right before the repeat counts for a minute
    /// (`EchoGuard.previousTurnWithin`), any other line for 15 s (`previousWithin`). At a realistic 10 s (also with a
    /// stray speech start between, when the 15 s window alone decides), at 18 s and at 45 s: answered, kept, barge-in on.
    func testAReAskAfterASlowLookupIsAnswered() async {
        let answer = "The next train to York leaves at 18:05 from platform 4."
        for (ago, stray) in [(10.0, false), (10.0, true), (18.0, false), (45.0, false)] {
            let h = await harness()
            defer { h.cleanUp() }
            askEarlierAndHearTheAnswerStart(h, question: "When's the next train to York?", answer: answer, ago: ago, stray: stray)
            await speechAsTheAnswerStarts(h, heard: "The next train to York?")
            let label = "\(ago) s" + (stray ? ", a stray start between" : "")
            XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_3")), "the repeat is answered (\(label))")
            XCTAssertTrue(h.records("echo_heard").isEmpty, "never Aster's echo (\(label))")
            XCTAssertEqual(interruptOff(h), 0, "voice barge-in is never turned off (\(label))")
            XCTAssertEqual(h.records("echo_asked_again").count, 1, label)
            XCTAssertEqual(h.conversation.lastUserUtterance?.text, "The next train to York?", "kept (\(label))")
        }
    }

    /// Past those windows the words alone decide: the answer's own opening heard back 70 s after the question of the turn
    /// before, or 18 s after it with a stray speech start between, is Aster's echo (its reply cancelled, the hold on).
    func testAnEchoPastThePreviousLinesWindowIsCaught() async {
        let answer = "The next train to York leaves at 18:05 from platform 4."
        for (ago, stray) in [(70.0, false), (18.0, true)] {
            let h = await harness()
            defer { h.cleanUp() }
            askEarlierAndHearTheAnswerStart(h, question: "When's the next train to York?", answer: answer, ago: ago, stray: stray)
            await speechAsTheAnswerStarts(h, heard: "The next train to York")
            let label = "\(ago) s" + (stray ? ", a stray start between" : "")
            XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_3")), "the echo's reply is cancelled (\(label))")
            XCTAssertEqual(h.records("echo_heard").count, 1, label)
            XCTAssertTrue(h.records("echo_asked_again").isEmpty, label)
            XCTAssertEqual(interruptOff(h), 1, label)
        }
    }

    // MARK: s1025 r3 (T5): a model reply the server cut at Aster's own echo, said once more

    /// A two-sentence train reply and the question it answers (synthetic; the question never holds the echo's words).
    private let trainQuestion = "What time does the York train leave?"
    private let trainReply = "The next train to York leaves at 18:05 from platform 4. It takes about two hours."
    /// The echo: the reply's first four words.
    private let trainEcho = "The next train to"

    /// The wearer's question through the real path (`question`; nil: the reply is a phone create's, sent before), and the
    /// reply `response` with the words `reply`: generated in full first (its transcript, then a completed response.done),
    /// unless `generating`. Then it plays; 0.23 s after it became audible the glasses mic's speech starts (`echoItem`) and
    /// the server cuts the reply (its interrupt is on): the audio cleared and a response.done cancelled with turn_detected
    /// (for a reply still being generated, after its transcript so far), the probe log's order (25 Oct 11:53:27.133-134:
    /// for the lens line, already generated, a second response.done). The server turns the speech into a turn and creates
    /// its reply (`echoResponse`). `calls`: the function calls the reply's last response.done lists. `cutReason`: that
    /// cut's reason; `duringEcho`: what happens as Aster goes quiet, while the echo's speech still runs.
    private func replyCutByItsEcho(_ h: R2BHarness, question: String?, item: String = "item_q", reply: String,
                                   response: String = "resp_r", echoItem: String = "item_echo",
                                   echoResponse: String = "resp_echo", generating: Bool = false,
                                   calls: [RealtimeFunctionCall] = [], cutReason: String = "turn_detected",
                                   duringEcho: (() -> Void)? = nil) async {
        if question != nil {
            h.server(.speechStarted(itemId: item, audioStartMs: 10_000))
            h.server(.speechStopped(itemId: item, audioEndMs: 11_600))
            h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        }
        h.server(.responseCreated(responseId: response))
        if let question { h.server(.inputTranscriptCompleted(itemId: item, transcript: question)) }
        h.server(.outputTranscriptDelta(responseId: response, delta: reply))
        if !generating {
            h.server(.outputTranscriptDone(responseId: response, transcript: reply))
            h.server(.responseDone(responseId: response, status: "completed", functionCalls: calls))
        }
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        await h.settle(0.23)
        h.server(.speechStarted(itemId: echoItem, audioStartMs: 14_000))
        h.server(.outputAudioBufferCleared(responseId: response))
        if generating { h.server(.outputTranscriptDone(responseId: response, transcript: reply)) }
        h.server(.responseDone(responseId: response, status: "cancelled", functionCalls: generating ? calls : [],
                               reason: cutReason))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        duringEcho?()
        h.server(.speechStopped(itemId: echoItem, audioEndMs: 15_400))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: echoResponse))
    }

    /// The phases `echo_resay` logged, in order.
    private func resay(_ h: R2BHarness) -> [String] { h.records("echo_resay").compactMap { $0.data["phase"]?.stringValue } }

    private func resayWhy(_ h: R2BHarness) -> String? { h.records("echo_resay").last?.data["why"]?.stringValue }

    /// The phone's cancel of the echo's own reply lands (its response.done), and the router may send what is owed.
    private func echoReplyEnds(_ h: R2BHarness, _ response: String = "resp_echo") {
        h.server(.responseDone(responseId: response, status: "cancelled", functionCalls: [], reason: "client_cancelled"))
    }

    /// Nothing more is said: the router ticks for 0.6 s, no create beyond `creates` goes out and the cut reply is not owed.
    private func nothingMoreIsSaid(_ h: R2BHarness, creates: Int = 0, _ label: String = "") async {
        await h.wait(seconds: 0.6) { false }
        XCTAssertEqual(h.creates.count, creates, "nothing is said again \(label)")
        XCTAssertFalse(h.tools.owedScriptedReasons.contains(EchoResay.reason), "nothing owed \(label)")
    }

    /// The router's create of the cut reply's words, and its tag.
    private func resayCreate(_ h: R2BHarness, at index: Int = 0) -> (body: [String: JSONValue], tag: String?)? {
        guard h.creates.count > index, case .responseCreateBody(let body) = h.creates[index] else { return nil }
        return (body, body["metadata"]?["aster_line"]?.stringValue)
    }

    /// The server cut the wearer's reply at Aster's own echo, 0.23 s after it became audible, and the echo is ignored:
    /// before, the wearer heard a second of the reply, then silence with "Pinch to stop" for the hold. The reply is now
    /// owed once more: one no-context create (tools off on the response, tagged) carrying the two whole sentences exactly,
    /// sent once the echo's own reply is cancelled; logged echo_resay owed, then said (counts only). The hold stays on.
    func testAModelReplyTheEchoCutIsSaidOnceMore() async {
        let h = await harness()
        defer { h.cleanUp() }
        await replyCutByItsEcho(h, question: trainQuestion, reply: trainReply)
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: trainEcho))
        XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_echo")), "the echo's own reply is cancelled")
        XCTAssertEqual(h.records("echo_heard").count, 1)
        XCTAssertEqual(interruptOff(h), 1, "the hold is on: the server cannot cut it again")
        XCTAssertEqual(resay(h), ["owed"])
        XCTAssertEqual(h.records("echo_resay").last?.data["words"], .int(16))
        XCTAssertEqual(h.records("echo_resay").last?.data["sentences"], .int(2))
        XCTAssertEqual(h.tools.owedScriptedReasons, [EchoResay.reason])
        XCTAssertTrue(h.creates.isEmpty, "not while the echo's own reply is active")
        echoReplyEnds(h)
        await h.wait(seconds: 3) { !h.creates.isEmpty }
        XCTAssertEqual(h.creates.count, 1, "one create")
        guard let create = resayCreate(h) else { return XCTFail("a no-context create") }
        XCTAssertEqual(create.body["input"], .array([]), "no context")
        XCTAssertEqual(create.body["tool_choice"]?.stringValue, "none")
        XCTAssertEqual(create.body["instructions"]?.stringValue,
                       ScriptedLine.noContextInstructions(trainReply, discretion: h.conversation.toolRouterDiscretionLines()),
                       "the two whole sentences, exactly")
        XCTAssertNotNil(create.tag)
        h.server(.responseCreated(responseId: "resp_resay", metadata: create.tag.map { ["aster_line": $0] } ?? [:]))
        XCTAssertEqual(resay(h), ["owed", "said"])
        XCTAssertEqual(h.records("echo_resay").last?.data["words"], .int(16))
        XCTAssertEqual(h.records("echo_resay").last?.data["sentences"], .int(2))
        XCTAssertEqual(h.tools.scriptedLine(forResponse: "resp_resay")?.line.reason, EchoResay.reason, "said as a phone line")
        XCTAssertTrue(h.conversation.halfDuplexNow)
    }

    /// A reply cut while it was still being generated is said again shorter: only the whole sentences it had generated
    /// (its words at the cut ran into a third sentence).
    func testAReplyCutWhileStillGeneratedIsSaidAsItsWholeSentences() async {
        let h = await harness()
        defer { h.cleanUp() }
        await replyCutByItsEcho(h, question: trainQuestion, reply: trainReply + " The one after", generating: true)
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: trainEcho))
        XCTAssertEqual(resay(h), ["owed"])
        echoReplyEnds(h)
        await h.wait(seconds: 3) { !h.creates.isEmpty }
        XCTAssertEqual(h.creates.count, 1)
        XCTAssertEqual(resayCreate(h)?.body["instructions"]?.stringValue,
                       ScriptedLine.noContextInstructions(trainReply, discretion: h.conversation.toolRouterDiscretionLines()),
                       "the two whole sentences, never the third's start")
    }

    /// A reply in two audio items (on 25 Oct the reply to the echo had two transcripts, 14 words and 4): each item's
    /// transcript replaces the reply's words so far, so at the cut they hold the second item's alone, while the words
    /// playing at the echo's start hold both. The longer is said: from the reply's opening, never the second item alone.
    func testAReplyInTwoItemsIsSaidAgainFromItsOpening() async {
        let h = await harness()
        defer { h.cleanUp() }
        let first = "The next train to York leaves at 18:05 from platform 4."
        let second = "It takes about two hours. The"
        h.server(.speechStarted(itemId: "item_q", audioStartMs: 10_000))
        h.server(.speechStopped(itemId: "item_q", audioEndMs: 11_600))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_r"))
        h.server(.inputTranscriptCompleted(itemId: "item_q", transcript: trainQuestion))
        h.server(.outputTranscriptDelta(responseId: "resp_r", delta: first))
        h.server(.outputTranscriptDone(responseId: "resp_r", transcript: first))
        h.server(.outputTranscriptDelta(responseId: "resp_r", delta: " " + second))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        await h.settle(0.23)
        h.server(.speechStarted(itemId: "item_echo", audioStartMs: 14_000))
        h.server(.outputAudioBufferCleared(responseId: "resp_r"))
        h.server(.outputTranscriptDone(responseId: "resp_r", transcript: second))
        h.server(.responseDone(responseId: "resp_r", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: "item_echo", audioEndMs: 15_400))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_echo"))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: trainEcho))
        XCTAssertEqual(resay(h), ["owed"])
        echoReplyEnds(h)
        await h.wait(seconds: 3) { !h.creates.isEmpty }
        XCTAssertEqual(h.creates.count, 1)
        XCTAssertEqual(resayCreate(h)?.body["instructions"]?.stringValue,
                       ScriptedLine.noContextInstructions(trainReply, discretion: h.conversation.toolRouterDiscretionLines()),
                       "both items' whole sentences, from the reply's opening")
    }

    /// A delivered result's reply (the phone's create carried the quick result) is said again too; the record of the
    /// delivery goes at the reply's first response.done, so the phone keeps it for the cut. Another phone create's reply
    /// (a tool's answer) is not: skipped, origin.
    func testADeliveredResultsReplyIsSaidOnceMoreAndNoOtherPhoneCreatesIs() async {
        for delivered in [true, false] {
            let h = await harness()
            defer { h.cleanUp() }
            if delivered {
                h.tools.requestResponse(reason: "quick_result", instructions: nil,
                                        delivery: ResultDelivery(kind: .quick, callId: "call_q1", query: "trains to York"))
            } else {
                h.tools.respond(reason: "tool_output")
            }
            XCTAssertEqual(h.creates.count, 1, "the phone's create (delivered \(delivered))")
            await replyCutByItsEcho(h, question: nil, reply: trainReply)
            h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: trainEcho))
            XCTAssertEqual(h.records("echo_heard").count, 1)
            echoReplyEnds(h)
            if delivered {
                XCTAssertEqual(resay(h), ["owed"])
                await h.wait(seconds: 3) { h.creates.count > 1 }
                XCTAssertEqual(h.creates.count, 2)
                XCTAssertEqual(resayCreate(h, at: 1)?.body["instructions"]?.stringValue,
                               ScriptedLine.noContextInstructions(trainReply,
                                                                  discretion: h.conversation.toolRouterDiscretionLines()))
            } else {
                XCTAssertEqual(resay(h), ["skipped"])
                XCTAssertEqual(resayWhy(h), "origin")
                await nothingMoreIsSaid(h, creates: 1, "after a tool's answer")
            }
        }
    }

    /// The wearer asking again as the reply starts (the question holds the words) is answered as their own turn: nothing
    /// is said again, and echo_resay logs nothing (never after the asked-again verdict).
    func testNothingIsSaidAgainForAReAsk() async {
        let h = await harness()
        defer { h.cleanUp() }
        await replyCutByItsEcho(h, question: "When's the next train to York?", reply: trainReply)
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "The next train to York?"))
        XCTAssertEqual(h.records("echo_asked_again").count, 1)
        XCTAssertTrue(h.records("echo_heard").isEmpty)
        XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_echo")), "the re-ask is answered")
        h.server(.outputTranscriptDelta(responseId: "resp_echo", delta: trainReply))
        h.server(.responseDone(responseId: "resp_echo", status: "completed", functionCalls: []))
        XCTAssertTrue(resay(h).isEmpty)
        await nothingMoreIsSaid(h)
    }

    /// Other words over the reply are the wearer's barge-in: answered, and nothing is said again.
    func testNothingIsSaidAgainForOtherWords() async {
        let h = await harness()
        defer { h.cleanUp() }
        await replyCutByItsEcho(h, question: trainQuestion, reply: trainReply)
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "What about the one after that?"))
        XCTAssertTrue(h.records("echo_heard").isEmpty)
        XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_echo")), "the barge-in is answered")
        h.server(.outputTranscriptDelta(responseId: "resp_echo", delta: "The one after leaves at 18:35."))
        h.server(.responseDone(responseId: "resp_echo", status: "completed", functionCalls: []))
        XCTAssertTrue(resay(h).isEmpty)
        await nothingMoreIsSaid(h)
    }

    /// A reply with a function call (still being generated at the cut) is never said again: skipped, function_call.
    func testNothingIsSaidAgainForAReplyWithAFunctionCall() async {
        let h = await harness()
        defer { h.cleanUp() }
        let call = RealtimeFunctionCall(callId: "call_card", name: AsterTool.showCard.rawValue, arguments: "{}",
                                        itemId: "item_fc", responseId: "resp_r", itemStatus: "incomplete")
        await replyCutByItsEcho(h, question: trainQuestion, reply: trainReply + " The one after", generating: true,
                                calls: [call])
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: trainEcho))
        XCTAssertEqual(h.records("echo_heard").count, 1)
        XCTAssertEqual(resay(h), ["skipped"])
        XCTAssertEqual(resayWhy(h), "function_call")
        echoReplyEnds(h)
        await nothingMoreIsSaid(h)
    }

    /// The wearer's next turn starts before the cut reply could be said again and gets its own reply first: the owed
    /// words are dropped (answered), never said after it.
    func testNothingIsSaidAgainOnceANewerWearerTurnIsAnswered() async {
        let h = await harness()
        defer { h.cleanUp() }
        await replyCutByItsEcho(h, question: trainQuestion, reply: trainReply)
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: trainEcho))
        XCTAssertEqual(resay(h), ["owed"])
        h.server(.speechStarted(itemId: "item_w", audioStartMs: 17_000))
        echoReplyEnds(h)
        XCTAssertTrue(h.creates.isEmpty, "the wearer is talking")
        h.server(.speechStopped(itemId: "item_w", audioEndMs: 18_200))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_w"))
        h.server(.inputTranscriptCompleted(itemId: "item_w", transcript: "And the one after that?"))
        h.server(.outputTranscriptDelta(responseId: "resp_w", delta: "The one after leaves at 18:35."))
        h.server(.outputTranscriptDone(responseId: "resp_w", transcript: "The one after leaves at 18:35."))
        h.server(.responseDone(responseId: "resp_w", status: "completed", functionCalls: []))
        XCTAssertEqual(resay(h), ["owed", "dropped"])
        XCTAssertEqual(resayWhy(h), "answered")
        await nothingMoreIsSaid(h)
    }

    /// The echo's words landed more than `EchoResay.cutWithin` (8 s) after the cut: nothing is said again (too_old).
    func testNothingIsSaidAgainForACutMoreThanEightSecondsOld() async {
        let h = await harness()
        defer { h.cleanUp() }
        await replyCutByItsEcho(h, question: trainQuestion, reply: trainReply)
        let late = ProbeClock.monoNs() + UInt64((EchoResay.cutWithin + 0.5) * 1_000_000_000)
        h.conversation.handle(update: .server(.inputTranscriptCompleted(itemId: "item_echo", transcript: trainEcho),
                                              receivedMonoNs: late))
        XCTAssertEqual(h.records("echo_heard").count, 1, "still Aster's echo")
        XCTAssertEqual(resay(h), ["skipped"])
        XCTAssertEqual(resayWhy(h), "too_old")
        echoReplyEnds(h)
        await nothingMoreIsSaid(h)
    }

    /// A cut phone line gets only today's respeak (25 Oct's order: the line generated in full, then the server's cut as
    /// a second response.done): the line owed once more, echo_resay skipped (phone_line), and no other create.
    func testACutPhoneLineGetsOnlyItsOwnRespeak() async {
        let h = await harness()
        defer { h.cleanUp() }
        sayLensLine(h)
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        await h.settle(0.23)
        h.server(.speechStarted(itemId: "item_echo", audioStartMs: 358_668))
        h.server(.outputAudioBufferCleared(responseId: "resp_line"))
        h.server(.responseDone(responseId: "resp_line", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: "item_echo", audioEndMs: 360_420))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_echo"))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        XCTAssertEqual(h.records("echo_heard").count, 1)
        XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_lost"], "today's respeak")
        XCTAssertEqual(resay(h), ["skipped"])
        XCTAssertEqual(resayWhy(h), "phone_line")
        echoReplyEnds(h)
        await h.wait(seconds: 3) { h.creates.count > 1 }
        XCTAssertEqual(h.creates.count, 2, "the line, then its respeak")
        XCTAssertEqual(h.instructions(h.creates.last)?.contains(ConversationController.lensLossLine), true)
        await nothingMoreIsSaid(h, creates: 2, "after a phone line")
    }

    /// Never twice: the words said again play (the hold is on, so the server does not cut them) and their own echo is
    /// judged as a phone line's, never said again; and once the hold is over, the same reply cut again by its echo (a new
    /// response, the same words) is not said again either (skipped, resaid).
    func testACutReplyIsSaidAgainOnlyOnce() async {
        let h = await harness()
        defer { h.cleanUp() }
        await replyCutByItsEcho(h, question: trainQuestion, reply: trainReply)
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: trainEcho))
        echoReplyEnds(h)
        await h.wait(seconds: 3) { !h.creates.isEmpty }
        guard let create = resayCreate(h) else { return XCTFail("the create") }
        h.server(.responseCreated(responseId: "resp_resay", metadata: create.tag.map { ["aster_line": $0] } ?? [:]))
        XCTAssertEqual(resay(h), ["owed", "said"])
        // Its own echo, with the hold on: the server does not cut it.
        h.server(.outputTranscriptDelta(responseId: "resp_resay", delta: trainReply))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        await h.settle(0.23)
        h.server(.speechStarted(itemId: "item_echo_2", audioStartMs: 20_000))
        h.server(.speechStopped(itemId: "item_echo_2", audioEndMs: 21_400))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.inputTranscriptCompleted(itemId: "item_echo_2", transcript: trainEcho))
        XCTAssertEqual(h.records("echo_heard").count, 2)
        XCTAssertEqual(resay(h), ["owed", "said", "skipped"])
        XCTAssertEqual(resayWhy(h), "phone_line")
        h.server(.outputTranscriptDone(responseId: "resp_resay", transcript: trainReply))
        h.server(.responseDone(responseId: "resp_resay", status: "completed", functionCalls: []))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        // The hold ends: voice barge-in is back.
        h.conversation.addOns.echoHalfDuplexUntil = h.conversation.now
        h.conversation.echoHoldTick()
        XCTAssertFalse(h.conversation.halfDuplexNow)
        // The same words again in a new reply, cut by their echo while the interrupt is on.
        await replyCutByItsEcho(h, question: "Which train should I take?", item: "item_q2", reply: trainReply,
                                response: "resp_r2", echoItem: "item_echo_3", echoResponse: "resp_echo_3")
        h.server(.inputTranscriptCompleted(itemId: "item_echo_3", transcript: trainEcho))
        XCTAssertEqual(h.records("echo_heard").count, 3)
        XCTAssertEqual(resay(h), ["owed", "said", "skipped", "skipped"])
        XCTAssertEqual(resayWhy(h), "resaid")
        echoReplyEnds(h, "resp_echo_3")
        await nothingMoreIsSaid(h, creates: 1, "the second time")
    }

    // MARK: Quality 25 Oct r3 follow-ups (the resay check's should-fix 1 and nit 2)

    /// Should-fix 1, the newer turn: the wearer starts talking (the server cuts the echo's own reply for it) before the
    /// echo's words land. The cut reply is never said again (skipped, newer_turn), and nothing goes out. Only the pure
    /// `decide` test pinned this guard: with the controller passing no newer turn, every test stayed green.
    func testNothingIsSaidAgainWhenTheWearerSpeaksBeforeTheEchosWordsLand() async {
        let h = await harness()
        defer { h.cleanUp() }
        await replyCutByItsEcho(h, question: trainQuestion, reply: trainReply)
        h.server(.speechStarted(itemId: "item_w", audioStartMs: 16_500))
        h.server(.responseDone(responseId: "resp_echo", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: trainEcho))
        XCTAssertEqual(h.records("echo_heard").count, 1, "still Aster's echo")
        XCTAssertEqual(resay(h), ["skipped"])
        XCTAssertEqual(resayWhy(h), "newer_turn")
        h.server(.speechStopped(itemId: "item_w", audioEndMs: 17_800))
        await nothingMoreIsSaid(h)
    }

    /// Should-fix 1, the newer response: the echo's own reply was created and played in full (heard) before the echo's
    /// words land. The cut reply is never said again after it (skipped, newer_response). With the controller passing no
    /// newer response, the reply was said once more after the one the wearer had just heard.
    func testNothingIsSaidAgainWhenTheEchosOwnReplyWasHeardFirst() async {
        let h = await harness()
        defer { h.cleanUp() }
        await replyCutByItsEcho(h, question: trainQuestion, reply: trainReply)
        h.server(.outputTranscriptDelta(responseId: "resp_echo", delta: "Sorry, say that again?"))
        h.server(.outputTranscriptDone(responseId: "resp_echo", transcript: "Sorry, say that again?"))
        h.server(.responseDone(responseId: "resp_echo", status: "completed", functionCalls: []))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: trainEcho))
        XCTAssertEqual(h.records("echo_heard").count, 1, "still Aster's echo")
        XCTAssertEqual(resay(h), ["skipped"])
        XCTAssertEqual(resayWhy(h), "newer_response")
        await nothingMoreIsSaid(h)
    }

    /// Quality 25 Oct r3 landing fix-up (the turn-taking check's nit 1, its probe SK2): the echo's own reply was a
    /// wait_for_user with no audio or text (declined as side talk), done before the echo's words land. Nothing was heard
    /// after the cut, but the guard counted it as a newer response, so the cut answer never came back. A response that
    /// made no sound, no text and no call but wait_for_user is not newer: the reply is said once more, once. One the
    /// wearer heard still stops it (the test above).
    func testTheCutReplyIsSaidOnceMoreWhenTheEchosOwnReplyMadeNoSound() async {
        let h = await harness()
        defer { h.cleanUp() }
        await replyCutByItsEcho(h, question: trainQuestion, reply: trainReply)
        let wait = RealtimeFunctionCall(callId: "call_wait_echo", name: "wait_for_user", arguments: "{}", itemId: nil,
                                        responseId: "resp_echo")
        h.server(.responseDone(responseId: "resp_echo", status: "completed", functionCalls: [wait]))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: trainEcho))
        XCTAssertEqual(h.records("echo_heard").count, 1, "still Aster's echo")
        XCTAssertEqual(resay(h), ["owed"])
        XCTAssertEqual(resayWhy(h), "wearer")
        await h.wait(seconds: 3) { !h.creates.isEmpty }
        XCTAssertEqual(h.creates.count, 1, "said once")
        XCTAssertEqual(resayCreate(h)?.body["instructions"]?.stringValue,
                       ScriptedLine.noContextInstructions(trainReply, discretion: h.conversation.toolRouterDiscretionLines()),
                       "the two whole sentences, with no context")
    }

    /// Should-fix 0's exact order (the check's probe P17a; the landing's fix and test cover a Stop after the echo's speech
    /// ended): the lens pinch Stop comes as Aster goes quiet, while the echo's own speech still runs. The echo is still
    /// never answered, and the reply the wearer stopped is never said again (skipped, stopped).
    func testAPinchStopWhileTheEchosSpeechRunsSaysTheReplyNeverAgain() async {
        let h = await harness()
        defer { h.cleanUp() }
        await replyCutByItsEcho(h, question: trainQuestion, reply: trainReply, duringEcho: {
            h.conversation.handle(lensAction: .stop, frameId: "f_speaking", source: .lens)
        })
        XCTAssertFalse(h.records("conv_interrupt").isEmpty, "the Stop was taken")
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: trainEcho))
        XCTAssertEqual(h.records("echo_heard").count, 1, "still Aster's own echo")
        XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_echo")), "never answered")
        XCTAssertEqual(resay(h), ["skipped"])
        XCTAssertEqual(resayWhy(h), "stopped")
        echoReplyEnds(h)
        await nothingMoreIsSaid(h)
    }

    /// Nit 2: only the server's own cut (turn_detected) is the echo's: a cancel of the reply by the phone at or after the
    /// echo's start (client_cancelled) never makes it owed again (skipped, not_cut).
    func testNothingIsSaidAgainForAReplyThePhoneCancelled() async {
        let h = await harness()
        defer { h.cleanUp() }
        await replyCutByItsEcho(h, question: trainQuestion, reply: trainReply, cutReason: "client_cancelled")
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: trainEcho))
        XCTAssertEqual(h.records("echo_heard").count, 1, "still Aster's echo")
        XCTAssertEqual(resay(h), ["skipped"])
        XCTAssertEqual(resayWhy(h), "not_cut")
        echoReplyEnds(h)
        await nothingMoreIsSaid(h)
    }

    /// Quality 25 Oct r3 landing fix-up (the turn-taking check's nit 2, its probe SK9): a spoken "stop" while the line
    /// said again is on its way (its create sent, its response not created yet) drops it, and its late tagged response is
    /// cut as it is created, before a word. The log read owed, dropped, said: a glasses-log reading took it as said after
    /// the Stop. It reads owed, dropped, cut_at_creation (why: dropped), and nothing more is said.
    func testAResayStoppedOnItsWayIsLoggedCutAtCreationNeverSaid() async {
        let h = await harness()
        defer { h.cleanUp() }
        await replyCutByItsEcho(h, question: trainQuestion, reply: trainReply)
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: trainEcho))
        echoReplyEnds(h)
        await h.wait(seconds: 3) { !h.creates.isEmpty }
        guard let create = resayCreate(h) else { return XCTFail("the resay's create") }
        let cancels = h.cancels.count
        h.conversation.perform(voiceCommand: .stop)
        XCTAssertEqual(resay(h), ["owed", "dropped"], "dropped on its way")
        h.server(.responseCreated(responseId: "resp_resay", metadata: create.tag.map { ["aster_line": $0] } ?? [:]))
        XCTAssertGreaterThan(h.cancels.count, cancels, "cut as it is created")
        XCTAssertEqual(resay(h), ["owed", "dropped", "cut_at_creation"])
        XCTAssertEqual(resayWhy(h), "dropped")
        XCTAssertEqual(Set(h.records("echo_resay").last?.data.keys.map { $0 } ?? []), ["phase", "why", "words", "sentences"],
                       "counts only")
        h.server(.responseDone(responseId: "resp_resay", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        await nothingMoreIsSaid(h, creates: 1)
    }
}
