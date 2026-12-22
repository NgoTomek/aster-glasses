// Next phone build (int-next): the four should-fix seams the int-next-2 merge check found where s1025's echo guard
// (Aster's own speech heard back through the glasses mic, 25 Oct, boot 7f97f8c2) meets s1024-followup and r2: the
// renewal ask-again, phone lines cut at their creation, the cut that must never clear the reply the wearer is still
// hearing, and Stop. Then the follow-ups the int-next-2b check found (MARK int-next-2b check). Through the REAL
// ConversationController, ToolRouter and LensController (R2BHarness); server events are synthetic, the playout evidence
// and the next call are Debug overrides. Synthetic ids and words; the event order is the 25 Oct probe log's. Nothing here
// is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class Quality25OctSeamHostTests: XCTestCase {
    private func harness() async -> R2BHarness {
        let h = R2BHarness()
        h.conversation.options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1)
        await h.start()
        return h
    }

    /// The tag the router gave the last phone line it sent (the line's response.created carries it back).
    private func lastLineTag(_ h: R2BHarness) -> String {
        guard case .responseCreateBody(let body)? = h.creates.last else { return "" }
        return body["metadata"]?[ScriptedLine.metadataKey]?.stringValue ?? ""
    }

    /// The glasses mic hears the line as it starts playing; the server cuts it (its interrupt is on) and turns the echo
    /// into a turn. The player's audible edge comes first, as in the probe log.
    private func echoCutsTheLine(_ h: R2BHarness) {
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        h.server(.speechStarted(itemId: "item_echo", audioStartMs: 358_668))
        h.server(.outputAudioBufferCleared(responseId: "resp_line"))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: "item_echo", audioEndMs: 360_420))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
    }

    /// The next call ready (the Debug standby: no peer), as R2CreateGateHostTests has it: this call is 850 s old and the
    /// next one connected 1 s ago, so `stepRenewal` swaps at a free floor; `swapToRenewedCall(forced: true)` is the
    /// swap forced at the deadline.
    private func readyNextCall(_ h: R2BHarness) {
        let t = h.conversation.now
        h.conversation.sessionStart = t - 850
        h.conversation.renewal.ready = RenewalRun.ReadyCall(
            answer: SDPAnswer(sdp: "", callId: "rtc_next", model: nil, maxSessionSeconds: 900), instructions: nil,
            overlapSeconds: 10, exchangeStartedAt: t - 1, connectedAt: t - 1)
        h.realtime.debugStandbyReadyForTests = true
    }

    /// The swap's `conv_renew` record (nil: no swap yet).
    private func swapRecord(_ h: R2BHarness) -> ProbeRecord? {
        h.records("conv_renew").last { $0.data["phase"]?.stringValue == "swap" }
    }

    // MARK: Seam 1: a renewal swap right after Aster's own echo

    /// The 25 Oct shape after a Talk: the lens went off while the mic was closed, so its line was held; the wearer's Talk
    /// says it (once the loss has lasted 3 s) and the glasses mic hears its opening words while the Talk window is still
    /// open. The server cuts the line and turns the echo into a turn, its reply is created, the transcript lands (an
    /// echo: that reply is cut) and the cut's response.done comes back.
    private func talkHeldLineAndItsEcho(_ h: R2BHarness) {
        h.conversation.pauseMic(cause: .userPinch)
        h.lens.handle(directive: .lensLost(.lensOff))
        h.conversation.handle(lensEvent: .firstLossThisWear)
        XCTAssertTrue(h.conversation.lensLossLineHeld, "the mic is closed: the line waits for the next Talk")
        h.conversation.gate.open(.userTalk)
        for _ in 0..<35 { h.tick() }
        XCTAssertEqual(h.creates.count, 1, "the held line's create")
        h.server(.responseCreated(responseId: "resp_line", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
        h.server(.outputTranscriptDelta(responseId: "resp_line", delta: ConversationController.lensLossLine))
        h.server(.outputTranscriptDone(responseId: "resp_line", transcript: ConversationController.lensLossLine))
        h.server(.responseDone(responseId: "resp_line", status: "completed", functionCalls: []))
        echoCutsTheLine(h)
        XCTAssertEqual(h.conversation.addressingBook.turn("item_echo")?.inTalkWindow, true, "it began in the Talk window")
        h.server(.responseCreated(responseId: "resp_echo"))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        XCTAssertEqual(h.records("echo_heard").count, 1, "Aster's own line heard back")
        XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_echo")), "its reply is cut")
        h.server(.responseDone(responseId: "resp_echo", status: "cancelled", functionCalls: []))
    }

    /// Seam 1 (created by the int-next-2 merge: s1024-followup's renewal ask-again meets s1025's echo guard). The echo's
    /// turn began in the Talk window, and its reply was cut, so no decline was ever reported or decided for it: a renewal
    /// swap then settled it as a decline that only lacked its words, and the new call said "Sorry, say that again?" to a
    /// wearer who had said nothing; the same settle handed the line the echo talked over to the new call as a cut reply.
    /// The echo is decided when it is heard: a swap forced at the deadline, or one at the free floor once the cut line was
    /// said again, asks nothing and leaves no cut-reply note.
    func testARenewalSwapAfterAstersOwnEchoAsksNothing() async {
        for swap in ["forced", "floor_free"] {
            let h = await harness()
            talkHeldLineAndItsEcho(h)
            readyNextCall(h)
            if swap == "forced" {
                h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
            } else {
                await h.wait(seconds: 2) { h.creates.count == 2 }
                XCTAssertEqual(h.creates.count, 2, "\(swap): the cut line is said once more (the lens is still off)")
                h.server(.responseCreated(responseId: "resp_line_2", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
                h.server(.outputTranscriptDelta(responseId: "resp_line_2", delta: ConversationController.lensLossLine))
                h.server(.responseDone(responseId: "resp_line_2", status: "completed", functionCalls: []))
                XCTAssertTrue(h.conversation.renewalFloorFree, "\(swap): the floor is free")
                h.conversation.stepRenewal(at: h.conversation.now)
                XCTAssertEqual(swapRecord(h)?.data["why"]?.stringValue, "floor_free", swap)
            }
            XCTAssertNotNil(swapRecord(h), "\(swap): swapped")
            XCTAssertNil(swapRecord(h)?.data["ask_again"], "\(swap): the new call asks nothing")
            XCTAssertFalse(h.tools.owedScriptedReasons.contains(RenewalHandover.askAgainReason), swap)
            // Creates wait out the 0.6 s speech grace, then go on a tick.
            h.conversation.turnSpeechEndedAt = h.conversation.now - ResultFloor.speechGrace - 0.1
            for _ in 0..<5 { h.tick() }
            XCTAssertFalse(h.records("tool_create_sent").contains {
                $0.data["origin"]?.stringValue == RenewalHandover.askAgainReason
            }, "\(swap): never \"Sorry, say that again?\"")
            XCTAssertTrue(h.records("side_talk_cut_reply").isEmpty, "\(swap): the echo never keeps a cut reply")
            XCTAssertFalse(h.injected.contains(AddressingRules.cutReplyNote), "\(swap): no cut-reply note to the new call")
            h.cleanUp()
        }
    }

    // MARK: Seam 2: the echo's cut at creation and the responses that are not its reply

    /// The lens line through the real path: lost, the once-per-wear event, 3 s, its tagged create and response.
    private func sayLensLine(_ h: R2BHarness) {
        h.lens.handle(directive: .lensLost(.lensOff))
        h.conversation.handle(lensEvent: .firstLossThisWear)
        for _ in 0..<35 { h.tick() }
        XCTAssertEqual(h.creates.count, 1, "the lens line's create")
        h.server(.responseCreated(responseId: "resp_line", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
        h.server(.outputTranscriptDelta(responseId: "resp_line", delta: ConversationController.lensLossLine))
        h.server(.outputTranscriptDone(responseId: "resp_line", transcript: ConversationController.lensLossLine))
        h.server(.responseDone(responseId: "resp_line", status: "completed", functionCalls: []))
    }

    /// Seam 2 (s1025's echo guard, older than the merge; it hits s1024-followup's phone lines too). The echo's reply was
    /// created and done before its transcript landed (25 Oct: the words came 2.9 s after the speech began), and the echo's
    /// item was still kept for a cut at creation: the next response booked with that item took it, here the line said
    /// again because the echo cut it (counted as said, so never said at all). An item whose reply already exists is never
    /// kept: neither the line said again nor the phone's next plain create (a result, booked with the same item until the
    /// wearer's next turn) is cut.
    func testAnEchoWhoseReplyIsDoneCutsNothingLater() async {
        let h = await harness()
        defer { h.cleanUp() }
        sayLensLine(h)
        echoCutsTheLine(h)
        h.server(.responseCreated(responseId: "resp_echo"))
        h.server(.outputTranscriptDelta(responseId: "resp_echo", delta: "Okay."))
        h.server(.responseDone(responseId: "resp_echo", status: "completed", functionCalls: []))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        XCTAssertEqual(h.records("echo_heard").count, 1)
        XCTAssertEqual(h.records("scripted_line_respoken").count, 1, "the cut line is owed once more")
        await h.wait(seconds: 2) { h.creates.count == 2 }
        XCTAssertEqual(h.creates.count, 2, "the line said again")
        h.server(.responseCreated(responseId: "resp_line_2", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
        XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_line_2")), "the line said again is never cut")
        h.server(.outputTranscriptDelta(responseId: "resp_line_2", delta: ConversationController.lensLossLine))
        h.server(.responseDone(responseId: "resp_line_2", status: "completed", functionCalls: []))
        h.tools.respond(instructions: "Give the synthetic result now.", reason: "tools")
        await h.wait(seconds: 2) { h.creates.count == 3 }
        XCTAssertEqual(h.creates.count, 3, "the phone's next create")
        h.server(.responseCreated(responseId: "resp_result"))
        XCTAssertTrue(h.cancels.isEmpty, "nothing after the echo's finished reply is cut")
        XCTAssertTrue(h.records("echo_response_cancelled").isEmpty)
    }

    /// Seam 2: the echo's words land before the server has created its reply, so the item waits for that reply; the line
    /// the echo cut is owed again at once and its response can come back first. A phone line names itself by its own tag,
    /// so it is never taken for the echo's reply (before, it was cut in its place, and the echo's own reply, created next,
    /// was answered). The echo's own reply is still cut at its creation.
    func testALineSaidAgainBeforeTheEchosReplyIsNotCutForIt() async {
        let h = await harness()
        defer { h.cleanUp() }
        sayLensLine(h)
        echoCutsTheLine(h)
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        await h.wait(seconds: 2) { h.creates.count == 2 }
        XCTAssertEqual(h.creates.count, 2, "the line said again")
        h.server(.responseCreated(responseId: "resp_line_2", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
        XCTAssertTrue(h.cancels.isEmpty, "the line said again is not the echo's reply")
        h.server(.outputTranscriptDelta(responseId: "resp_line_2", delta: ConversationController.lensLossLine))
        h.server(.responseDone(responseId: "resp_line_2", status: "completed", functionCalls: []))
        h.server(.responseCreated(responseId: "resp_echo"))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_echo")], "the echo's own reply is cut at its creation")
    }

    /// Seam 2: an echo item still waiting for its reply when a renewal swap goes. That reply belonged to the old call and
    /// never comes on the new one, but the item stayed kept, and the new call's first plain create (booked with the old
    /// call's last speech item) was cut in its place. The swap clears it.
    func testAnEchoItemStillWaitingAtARenewalSwapCutsNothingOnTheNewCall() async {
        let h = await harness()
        defer { h.cleanUp() }
        sayLensLine(h)
        echoCutsTheLine(h)
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        XCTAssertEqual(h.records("echo_heard").count, 1)
        readyNextCall(h)
        h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
        XCTAssertNotNil(swapRecord(h))
        let before = h.creates.count
        h.tools.respond(instructions: "Give the synthetic result now.", reason: "tools")
        await h.wait(seconds: 2) { h.creates.count == before + 1 }
        XCTAssertEqual(h.creates.count, before + 1, "the new call's first create")
        h.server(.responseCreated(responseId: "resp_new"))
        XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_new")), "never cut for the old call's echo")
    }

    // MARK: Seam 3: a cut at creation never clears the reply the wearer is still hearing

    /// `output_audio_buffer.clear` events the phone sent so far.
    private func clears(_ h: R2BHarness) -> Int { h.sent.filter { $0 == .outputAudioBufferClear }.count }

    /// The 30 s hold after Aster's own echo (voice barge-in off): the cut line is said once more and plays (the server no
    /// longer cuts it), done generating while its audio is still audible, and its opening words come back again.
    private func echoAgainDuringTheHold(_ h: R2BHarness) async {
        sayLensLine(h)
        echoCutsTheLine(h)
        h.server(.responseCreated(responseId: "resp_echo"))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        h.server(.responseDone(responseId: "resp_echo", status: "cancelled", functionCalls: []))
        XCTAssertTrue(h.conversation.halfDuplexNow, "the hold is on")
        await h.wait(seconds: 2) { h.creates.count == 2 }
        XCTAssertEqual(h.creates.count, 2, "the line said again")
        h.server(.responseCreated(responseId: "resp_line_2", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
        h.server(.outputTranscriptDelta(responseId: "resp_line_2", delta: ConversationController.lensLossLine))
        h.server(.outputTranscriptDone(responseId: "resp_line_2", transcript: ConversationController.lensLossLine))
        h.server(.responseDone(responseId: "resp_line_2", status: "completed", functionCalls: []))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        h.server(.speechStarted(itemId: "item_echo_2", audioStartMs: 370_000))
        h.server(.speechStopped(itemId: "item_echo_2", audioEndMs: 371_500))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
    }

    /// Seam 3 (s1025's cuts, older than the merge; plausible by code reading). s1024-followup's rule: a response cut as it
    /// is created never cuts the reply still playing (the server creates it seconds before that reply's audio ends). The
    /// echo guard's cuts used the clearing cancel, so in the hold an echo of the line said again cleared the rest of that
    /// line. Now the echo's reply is cut by id only while the line is audible, whether its words land first (the cut at
    /// creation) or after its creation (before any of its audio). int-next-2b check: a reply of the echo whose own audio
    /// is already made waits behind the line on the server (made is not heard), so it is cleared once the line has played,
    /// never with it.
    func testAnEchosReplyCutDuringTheHoldLeavesThePlayingLineAlone() async {
        for order in ["words_first", "reply_first", "reply_with_audio"] {
            let h = await harness()
            await echoAgainDuringTheHold(h)
            let before = clears(h)
            if order == "words_first" {
                h.server(.inputTranscriptCompleted(itemId: "item_echo_2", transcript: "Lens is off for now"))
                XCTAssertEqual(h.records("echo_heard").count, 2, order)
                h.server(.responseCreated(responseId: "resp_echo_2"))
            } else {
                h.server(.responseCreated(responseId: "resp_echo_2"))
                if order == "reply_with_audio" { h.server(.outputTranscriptDelta(responseId: "resp_echo_2", delta: "Okay, ")) }
                h.server(.inputTranscriptCompleted(itemId: "item_echo_2", transcript: "Lens is off for now"))
                XCTAssertEqual(h.records("echo_heard").count, 2, order)
            }
            XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_echo_2")), "\(order): the echo's reply is cut")
            XCTAssertEqual(clears(h), before, "\(order): the line still playing is never cleared")
            XCTAssertTrue(h.conversation.asterSpeaking, "\(order): Aster is still speaking")
            if order == "reply_with_audio" {
                h.realtime.debugPlayoutActiveForTests = false
                h.conversation.playoutChanged(active: false, monoNs: 0)
                XCTAssertEqual(clears(h), before + 1, "\(order): its own audio, made behind the line, is cleared after it")
            }
            h.cleanUp()
        }
    }

    /// Seam 3: the phantom speech_stopped's cut at creation, the same way. A segment opened by Aster's own voice, the
    /// route check closed the mic, and the wearer's pinch reopened it while a reply was still playing: the phantom's
    /// response is cut before a word, by id only, and that reply plays on.
    func testAPhantomsResponseCutAtCreationLeavesThePlayingReplyAlone() async {
        let h = await harness()
        defer { h.cleanUp() }
        h.server(.speechStarted(itemId: "item_open", audioStartMs: 361_996))
        h.conversation.pauseMic(cause: .routeLost)
        h.server(.other(type: "input_audio_buffer.cleared", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_late"))
        h.server(.outputTranscriptDelta(responseId: "resp_late", delta: "The synthetic answer, still playing."))
        h.server(.responseDone(responseId: "resp_late", status: "completed", functionCalls: []))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        h.conversation.gate.open(.userTalk)
        let before = clears(h)
        h.server(.speechStopped(itemId: "item_phantom", audioEndMs: 363_440))
        h.server(.responseCreated(responseId: "resp_phantom"))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_phantom")], "the phantom's response is cut before a word")
        XCTAssertEqual(h.records("phantom_speech_stopped").last?.data["phase"]?.stringValue, "cancelled")
        XCTAssertEqual(clears(h), before, "the reply still playing is never cleared")
        XCTAssertTrue(h.conversation.asterSpeaking, "Aster is still speaking")
    }

    // MARK: Seam 4: Stop between an echo and its words

    /// Seam 4 (s1025's re-speak meets r2's Stop, older than the merge): the wearer stopped Aster after the echo of a phone
    /// line began and before its words landed (25 Oct: 2.9 s later). Stop drops the lines owed and on their way, but the
    /// line already said was owed again by the echo's re-speak and said after the Stop. Stop marks the lines already said:
    /// the echo is still never answered, and nothing is said again, after a Stop pinch or a voice "stop".
    func testStopBetweenAnEchoAndItsWordsSaysNothingAgain() async {
        for stop in ["lens_pinch", "voice"] {
            let h = await harness()
            sayLensLine(h)
            h.realtime.debugPlayoutActiveForTests = true
            h.conversation.playoutChanged(active: true, monoNs: 0)
            h.server(.speechStarted(itemId: "item_echo", audioStartMs: 358_668))
            h.server(.outputAudioBufferCleared(responseId: "resp_line"))
            if stop == "lens_pinch" {
                h.conversation.handle(lensAction: .stop, frameId: "f_speaking", source: .lens)
            } else {
                h.conversation.perform(voiceCommand: .stop)
            }
            h.realtime.debugPlayoutActiveForTests = false
            h.conversation.playoutChanged(active: false, monoNs: 0)
            h.server(.speechStopped(itemId: "item_echo", audioEndMs: 360_420))
            h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
            h.server(.responseCreated(responseId: "resp_echo"))
            h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
            XCTAssertEqual(h.records("echo_heard").count, 1, "\(stop): still Aster's own echo")
            XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_echo")), "\(stop): never answered")
            XCTAssertEqual(h.records("echo_heard").last?.data["respoken"], .bool(false), "\(stop): not owed again")
            XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty, stop)
            h.server(.responseDone(responseId: "resp_echo", status: "cancelled", functionCalls: []))
            for _ in 0..<5 { h.tick() }
            XCTAssertEqual(h.creates.count, 1, "\(stop): the stopped line is never said after the Stop")
            h.cleanUp()
        }
    }

    // MARK: int-next-2b check, should-fix 1: an echo's reply whose audio waits behind the reply still playing

    /// The model's answer to the wearer's question (synthetic).
    private static let answer = "About ten minutes on foot, along the river path and past the old market."

    /// The hold is on (the lens line's echo, the lens back since, so nothing is said again); the wearer asks, and the
    /// model's long answer, done generating, starts to play.
    private func answerPlaysInTheHold(_ h: R2BHarness) {
        sayLensLine(h)
        echoCutsTheLine(h)
        h.lens.debugForceAvailableForTests()
        h.server(.responseCreated(responseId: "resp_echo"))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        h.server(.responseDone(responseId: "resp_echo", status: "cancelled", functionCalls: []))
        XCTAssertTrue(h.conversation.halfDuplexNow, "the hold is on")
        h.server(.speechStarted(itemId: "item_q", audioStartMs: 380_000))
        h.server(.speechStopped(itemId: "item_q", audioEndMs: 381_500))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_ans"))
        h.server(.inputTranscriptCompleted(itemId: "item_q", transcript: "How long to the station from here"))
        h.server(.outputTranscriptDelta(responseId: "resp_ans", delta: Self.answer))
        h.server(.outputTranscriptDone(responseId: "resp_ans", transcript: Self.answer))
        h.server(.responseDone(responseId: "resp_ans", status: "completed", functionCalls: []))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
    }

    /// The 25 Oct timing (the int-next-2b check's probe): a short echo of the answer's opening words starts 0.2 s into it
    /// and stops 0.8 s later; the server commits it and creates its reply while the answer still plays; that reply's
    /// first audio is made 0.55 s later and the echo's words land 2.9 s after it began. Returns the clears sent before
    /// the words.
    private func echoOfTheAnswerWithItsReplyMade(_ h: R2BHarness) async -> Int {
        await h.settle(0.2)
        h.server(.speechStarted(itemId: "item_e3", audioStartMs: 390_000))
        await h.settle(0.8)
        h.server(.speechStopped(itemId: "item_e3", audioEndMs: 391_000))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_e3"))
        await h.settle(0.55)
        h.server(.outputTranscriptDelta(responseId: "resp_e3", delta: "Sure, "))
        let before = clears(h)
        await h.settle(1.55)
        h.server(.inputTranscriptCompleted(itemId: "item_e3", transcript: "About ten minutes on foot"))
        XCTAssertEqual(h.records("echo_heard").count, 2, "the answer's own echo")
        XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_e3")), "the echo's reply is cut")
        return before
    }

    /// int-next-2b check (should-fix 1). In the hold the echo's reply is made while the answer still plays, and by the
    /// time its words land (25 Oct: 2.9 s) it has audio of its own: made, not heard, since the server queues it behind the
    /// answer. The clearing cut then took the rest of the answer the hold protects. Now it is cut by id at once, and the
    /// audio it queued is cleared only once the answer has played (before any of it is heard).
    func testAnEchosReplyQueuedBehindTheAnswerIsClearedOnlyOnceTheAnswerHasPlayed() async {
        let h = await harness()
        defer { h.cleanUp() }
        answerPlaysInTheHold(h)
        let before = await echoOfTheAnswerWithItsReplyMade(h)
        XCTAssertEqual(clears(h), before, "the answer still playing is never cleared")
        XCTAssertTrue(h.conversation.asterSpeaking, "Aster is still speaking")
        XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_ans")), "the answer is never cancelled")
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        XCTAssertEqual(clears(h), before + 1, "the audio the echo's reply queued is cleared once the answer has played")
        XCTAssertEqual(h.records("echo_reply_cleared").last?.data["cleared"], .bool(true))
    }

    /// int-next-2b check (should-fix 1): that clear takes nothing else. Never the audio of a newer response (the wearer's
    /// next question, asked while the answer still played), never again after a Stop (its own clear took everything),
    /// never onto the next call after a renewal swap (the queued audio was the old call's).
    func testAQueuedEchoReplysClearTakesNothingElse() async {
        for after in ["newer_response", "stop", "swap"] {
            let h = await harness()
            answerPlaysInTheHold(h)
            let before = await echoOfTheAnswerWithItsReplyMade(h)
            XCTAssertEqual(clears(h), before, "\(after): the answer still playing is never cleared")
            switch after {
            case "newer_response":
                h.server(.responseDone(responseId: "resp_e3", status: "cancelled", functionCalls: []))
                h.server(.speechStarted(itemId: "item_w", audioStartMs: 395_000))
                h.server(.speechStopped(itemId: "item_w", audioEndMs: 396_500))
                h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
                h.server(.responseCreated(responseId: "resp_w"))
            case "stop":
                h.conversation.handle(lensAction: .stop, frameId: "f_speaking", source: .lens)
                XCTAssertEqual(clears(h), before + 1, "\(after): the Stop's own clear")
            default:
                readyNextCall(h)
                h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
                XCTAssertNotNil(swapRecord(h), "\(after): swapped")
            }
            let atDrain = clears(h)
            h.realtime.debugPlayoutActiveForTests = false
            h.conversation.playoutChanged(active: false, monoNs: 0)
            XCTAssertEqual(clears(h), atDrain, "\(after): nothing is cleared when the answer drains")
            if after == "newer_response" {
                XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_w")), "\(after): the wearer is answered")
                XCTAssertEqual(h.records("echo_reply_cleared").last?.data["cleared"], .bool(false), after)
            }
            h.cleanUp()
        }
    }

    // MARK: int-next-2b check, should-fix 2: Stop never drops an ending notice

    /// int-next-2b check (should-fix 2). r2's rule: Stop never drops an ending notice (the session ends next and the wearer
    /// still hears why). Seam 4's Stop marked every line already said, ending notices too: a thermal notice cut by its own
    /// echo, a Stop (a lens pinch, a voice "stop"), then the echo's words, and the notice was never said again. It is said
    /// again once; the echo is still never answered.
    func testAnEndingNoticeCutByItsEchoIsSaidAgainAfterAStop() async {
        for stop in ["lens_pinch", "voice"] {
            let h = await harness()
            let words = "Your glasses are too hot, so I am ending now."
            h.conversation.handle(directive: .notice(PhoneNotice(id: "thermal", channel: .failed,
                                                                 phoneText: "Glasses are hot.", spoken: words)))
            XCTAssertTrue(h.tools.phoneLineInFlight, "\(stop): the ending notice is on its way")
            XCTAssertEqual(h.creates.count, 1, stop)
            h.server(.responseCreated(responseId: "resp_end", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
            h.server(.outputTranscriptDelta(responseId: "resp_end", delta: words))
            h.server(.responseDone(responseId: "resp_end", status: "completed", functionCalls: []))
            h.realtime.debugPlayoutActiveForTests = true
            h.conversation.playoutChanged(active: true, monoNs: 0)
            h.server(.speechStarted(itemId: "item_echo", audioStartMs: 358_668))
            h.server(.outputAudioBufferCleared(responseId: "resp_end"))
            if stop == "lens_pinch" {
                h.conversation.handle(lensAction: .stop, frameId: "f_speaking", source: .lens)
            } else {
                h.conversation.perform(voiceCommand: .stop)
            }
            h.realtime.debugPlayoutActiveForTests = false
            h.conversation.playoutChanged(active: false, monoNs: 0)
            h.server(.speechStopped(itemId: "item_echo", audioEndMs: 360_420))
            h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
            h.server(.responseCreated(responseId: "resp_echo"))
            h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Your glasses are too hot"))
            XCTAssertEqual(h.records("echo_heard").count, 1, "\(stop): Aster's own notice heard back")
            XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_echo")), "\(stop): never answered")
            XCTAssertEqual(h.records("echo_heard").last?.data["respoken"], .bool(true), "\(stop): owed again")
            h.server(.responseDone(responseId: "resp_echo", status: "cancelled", functionCalls: []))
            h.conversation.turnSpeechEndedAt = h.conversation.now - ResultFloor.speechGrace - 0.1
            await h.wait(seconds: 2) { h.creates.count == 2 }
            XCTAssertEqual(h.creates.count, 2, "\(stop): the ending notice is said again after the Stop")
            XCTAssertEqual(h.records("tool_create_sent").last?.data["origin"]?.stringValue, "notice:thermal", stop)
            h.cleanUp()
        }
    }

    // MARK: int-next-2b check, nit: the cut when an echo's words land and a phone line

    /// int-next-2b check (nit; seam 2 in the transcript path). The echo's own short reply was done before its words
    /// landed; a phone line (the battery notice) was created next and is still generating when they land. It is booked
    /// with the echo's item, as every response is until the next speech_stopped, and the cut at the words took it for
    /// the echo's reply. A phone line names itself by its own tag: it is never that reply.
    func testAPhoneLineGeneratingWhenAnEchosWordsLandIsNotCutForIt() async {
        let h = await harness()
        defer { h.cleanUp() }
        sayLensLine(h)
        echoCutsTheLine(h)
        h.server(.responseCreated(responseId: "resp_echo"))
        h.server(.outputTranscriptDelta(responseId: "resp_echo", delta: "Okay."))
        h.server(.responseDone(responseId: "resp_echo", status: "completed", functionCalls: []))
        h.tools.speak("Your glasses battery is low now.", reason: "notice:battery_low")
        h.conversation.turnSpeechEndedAt = h.conversation.now - ResultFloor.speechGrace - 0.1
        await h.wait(seconds: 2) { h.creates.count == 2 }
        XCTAssertEqual(h.creates.count, 2, "the battery notice's create")
        h.server(.responseCreated(responseId: "resp_bat", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        XCTAssertEqual(h.records("echo_heard").count, 1, "Aster's own line heard back")
        XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_bat")), "the phone line is not the echo's reply")
        XCTAssertEqual(h.records("echo_heard").last?.data["cancelled"], .bool(false))
    }
}
