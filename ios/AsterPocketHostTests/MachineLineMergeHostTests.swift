// Next phone build, the w2-cloud-bridge merge (int-next-3): the machine's phone lines (HandsVoice, said through the
// router's scripted queue with their own reasons, as HandsCoordinator says them) meet s1025 r2's self-speech guards.
// Through the REAL ConversationController, ToolRouter and LensController (R2BHarness); server events are synthetic and
// the playout evidence is a Debug override, in the 25 Oct probe log's order.
// - A stale "On it." (its job ended) never cuts a later reply that says "on it" in its own words.
// - The machine's two-word lines ("On it.", "Stopped everything.") heard back whole as Aster starts them are Aster's
//   own echo: never answered or kept as the wearer's. The echo guard's opening rule needs three words and a content
//   word, so it could never catch them, and the model answered them.
// - A longer machine line is a phone line to the echo guard as any other: its echo is caught whatever the wearer said
//   before (the fixed-wording rule), and the line said again is never cut as the echo's reply (the cut-at-creation rule).
// - int-next-3 fix-up (skeptic should-fix): the model's own "On it." before do_task (the usual one: the phone says its
//   own only when that reply had no audio) heard back whole is its echo too; other short model replies are not.
// Synthetic ids and words. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class MachineLineMergeHostTests: XCTestCase {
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

    /// One machine line through the router's scripted queue, then its tagged response with its words.
    private func say(_ h: R2BHarness, _ line: String, reason: String, response: String,
                     stillValid: (() -> ScriptedLineCause)? = nil) async {
        let before = h.creates.count
        h.tools.speak(line, reason: reason, stillValid: stillValid)
        await h.wait(seconds: 2) { h.creates.count == before + 1 }
        XCTAssertEqual(h.creates.count, before + 1, "the line's create (\(reason))")
        h.server(.responseCreated(responseId: response, metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
        h.server(.outputTranscriptDelta(responseId: response, delta: line))
        h.server(.outputTranscriptDone(responseId: response, transcript: line))
        h.server(.responseDone(responseId: response, status: "completed", functionCalls: []))
    }

    /// The glasses mic hears the line as it starts playing, and the server cuts it (its interrupt is on).
    private func echoCutsTheLine(_ h: R2BHarness, _ response: String) {
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        h.server(.speechStarted(itemId: "item_echo", audioStartMs: 40_000))
        h.server(.outputAudioBufferCleared(responseId: response))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: "item_echo", audioEndMs: 40_900))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
    }

    /// A model reply, start to end.
    private func reply(_ h: R2BHarness, _ text: String, response: String) {
        h.server(.responseCreated(responseId: response))
        h.server(.outputTranscriptDelta(responseId: response, delta: text))
        h.server(.outputTranscriptDone(responseId: response, transcript: text))
        h.server(.responseDone(responseId: response, status: "completed", functionCalls: []))
    }

    // MARK: The stale-line guard

    /// "On it." was said for a job that has ended since. Replies that say "on it" in their own words (the model's own
    /// "On it." for the next job included) are never cut as that line said again; a stale machine line with words of
    /// its own still is.
    func testRepliesThatSayOnItAreNeverCutOnceTheMachinesOnItWentStale() async {
        let h = await harness()
        defer { h.cleanUp() }
        var jobOpen = true
        await say(h, HandsVoice.ackLine, reason: HandsReason.ack, response: "resp_ack",
                  stillValid: { jobOpen ? .holds : .gone })
        XCTAssertTrue(h.cancels.isEmpty, "the line itself is on script")
        jobOpen = false
        for (i, text) in ["I'm on it, checking the trains now. ", "On it. ", "Based on it, the cheapest is £84. "].enumerated() {
            reply(h, text, response: "resp_reply_\(i)")
        }
        XCTAssertTrue(h.cancels.isEmpty, "\(h.cancels)")
        XCTAssertTrue(h.records("stale_line_repeat").isEmpty)

        // The guard still cuts a machine line with words of its own once its item was settled.
        var pending = true
        await say(h, HandsVoice.phoneOKLine, reason: HandsReason.phoneOK, response: "resp_ok",
                  stillValid: { pending ? .holds : .gone })
        pending = false
        h.server(.responseCreated(responseId: "resp_again"))
        h.server(.outputTranscriptDelta(responseId: "resp_again", delta: "Your machine needs an OK on your phone. "))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_again")])
        XCTAssertEqual(h.records("stale_line_repeat").last?.data["origin"]?.stringValue, HandsReason.phoneOK)
    }

    // MARK: The echo guard

    /// The machine's two-word lines heard back whole as they start: the reply to the echo is cut, the echo is never the
    /// wearer's line, and the cut line is said once more.
    func testTheMachinesTwoWordLinesHeardBackAreNeverAnswered() async {
        for (line, reason) in [(HandsVoice.ackLine, HandsReason.ack), (HandsVoice.stoppedLine, HandsReason.stopAll)] {
            let h = await harness()
            await say(h, line, reason: reason, response: "resp_line")
            echoCutsTheLine(h, "resp_line")
            h.server(.responseCreated(responseId: "resp_echo"))
            h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: line))
            XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_echo")), "\(reason): the echo's reply is cut")
            XCTAssertEqual(h.records("echo_heard").count, 1, reason)
            XCTAssertFalse(h.conversation.transcript.contains("You: " + line), "\(reason): never the wearer's line")
            XCTAssertEqual(h.records("scripted_line_respoken").count, 1, "\(reason): the cut line is owed once more")
            h.cleanUp()
        }
    }

    /// Only the line heard back whole: other short words over it are the wearer's, as before.
    func testOtherShortWordsOverATwoWordLineAreTheWearers() async {
        let h = await harness()
        defer { h.cleanUp() }
        await say(h, HandsVoice.ackLine, reason: HandsReason.ack, response: "resp_line")
        echoCutsTheLine(h, "resp_line")
        h.server(.responseCreated(responseId: "resp_wearer"))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Which one?"))
        XCTAssertTrue(h.cancels.isEmpty, "\(h.cancels)")
        XCTAssertTrue(h.records("echo_heard").isEmpty)
    }

    /// A longer machine line: the wearer's own previous line holds its words (a model reply's echo would then be the
    /// wearer asking again), yet its echo is caught (fixed words); its words land first, and the line said again is
    /// never cut for the echo's reply, which is cut at its creation.
    func testALongerMachineLineHeardBackIsCaughtAsAPhoneLine() async {
        let h = await harness()
        defer { h.cleanUp() }
        h.conversation.lastUserUtterance = ("Your machine needs an OK on your phone?", h.conversation.now)
        await say(h, HandsVoice.phoneOKLine, reason: HandsReason.phoneOK, response: "resp_line", stillValid: { .holds })
        echoCutsTheLine(h, "resp_line")
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Your machine needs an OK"))
        XCTAssertEqual(h.records("echo_heard").count, 1)
        XCTAssertTrue(h.records("echo_asked_again").isEmpty, "fixed words never restate the wearer")
        XCTAssertFalse(h.conversation.transcript.contains("You: Your machine needs an OK"))
        await h.wait(seconds: 2) { h.creates.count == 2 }
        XCTAssertEqual(h.creates.count, 2, "the line said again")
        h.server(.responseCreated(responseId: "resp_line_2", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
        XCTAssertTrue(h.cancels.isEmpty, "the line said again is not the echo's reply")
        h.server(.outputTranscriptDelta(responseId: "resp_line_2", delta: HandsVoice.phoneOKLine))
        h.server(.responseDone(responseId: "resp_line_2", status: "completed", functionCalls: []))
        h.server(.responseCreated(responseId: "resp_echo"))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_echo")], "the echo's own reply is cut at its creation")
    }

    // MARK: The model's own "On it." (int-next-3 fix-up)

    /// The model's own "On it." before do_task (design §1.10: the phone says its own only when that reply had no audio),
    /// alone or opening its reply, heard back whole as it starts: the echo's reply is cut, the echo is never the wearer's
    /// line, and nothing is said again (a model reply never is).
    func testTheModelsOwnOnItHeardBackIsNeverAnswered() async {
        for text in [HandsVoice.ackLine, "On it, checking the fares now."] {
            let h = await harness()
            reply(h, text, response: "resp_model")
            echoCutsTheLine(h, "resp_model")
            h.server(.responseCreated(responseId: "resp_echo"))
            h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: HandsVoice.ackLine))
            XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_echo")), "\(text): the echo's reply is cut")
            XCTAssertEqual(h.records("echo_heard").count, 1, text)
            XCTAssertFalse(h.conversation.transcript.contains("You: " + HandsVoice.ackLine), "\(text): never the wearer's line")
            XCTAssertNil(h.conversation.lastUserUtterance, text)
            XCTAssertTrue(h.records("scripted_line_respoken").isEmpty, "\(text): a model reply is never said again")
            h.cleanUp()
        }
    }

    /// Only "On it.": other short words heard back whole over a short model reply are the wearer's, as s1025 has them
    /// ("Platform three?" over "Platform three."), and so are other words over the model's "On it.": answered and kept.
    func testOtherShortWordsOverAShortModelReplyAreTheWearers() async {
        for (text, heard) in [("Platform three.", "Platform three?"), ("Done.", "Done?"), (HandsVoice.ackLine, "Which one?")] {
            let h = await harness()
            reply(h, text, response: "resp_model")
            echoCutsTheLine(h, "resp_model")
            h.server(.responseCreated(responseId: "resp_wearer"))
            h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: heard))
            XCTAssertTrue(h.cancels.isEmpty, "\(heard): \(h.cancels)")
            XCTAssertTrue(h.records("echo_heard").isEmpty, heard)
            XCTAssertEqual(h.conversation.lastUserUtterance?.text, heard, "the wearer's line")
            h.cleanUp()
        }
    }
}

// MARK: - Next phone build (int-next-4): the merge's open residual 2, the calendar denial guard and the machine

extension MachineLineMergeHostTests {
    /// The w2-cloud-bridge merge's open residual 2. The calendar denial guard (s1025 C1) cuts a reply that denies the
    /// calendar within 10 minutes of the phone showing it, whoever created it, so a machine result in the machine's own
    /// words about its own job ("Your machine couldn't open your calendar.") was cut quietly as Aster denying the phone's
    /// calendar. A hands delivery (its create's reason, or a job delivery carried by a create that merged it under
    /// another reason) is never judged by the guard; any other reply still is.
    func testTheCalendarDenialGuardNeverCutsAMachineDelivery() async {
        let words = "Your machine couldn't open your calendar. "
        for path in ["machine_result", "merged_into_tools", "plain_reply"] {
            let h = await harness()
            h.conversation.addOns.calendarShownAt = h.conversation.now   // the phone showed the calendar just now
            let job = ResultDelivery(kind: .job, callId: "call_job_1", query: "Calendar export")
            switch path {
            case "machine_result":
                h.tools.requestResponse(reason: HandsReason.result, instructions: nil, delivery: job)
            case "merged_into_tools":
                // Both owed while the wearer speaks: the one create that covers them keeps the latest reason.
                h.conversation.wearerSpeaking = true
                h.tools.requestResponse(reason: HandsReason.result, instructions: nil, delivery: job)
                h.tools.requestResponse(reason: "tools", instructions: nil)
                h.conversation.wearerSpeaking = false
            default:
                h.tools.requestResponse(reason: "tools", instructions: nil)
            }
            await h.wait(seconds: 2) { h.creates.count == 1 }
            XCTAssertEqual(h.creates.count, 1, "\(path): one create")
            if path == "merged_into_tools" {
                XCTAssertEqual(h.records("tool_create_sent").last?.data["origin"]?.stringValue, "tools",
                               "merged under the latest reason")
            }
            h.server(.responseCreated(responseId: "resp_\(path)"))
            h.server(.outputTranscriptDelta(responseId: "resp_\(path)", delta: words))
            let cut = h.cancels.contains(.responseCancel(responseId: "resp_\(path)"))
            XCTAssertEqual(cut, path == "plain_reply", "\(path): \(cut ? "cut" : "kept")")
            XCTAssertEqual(h.records("calendar_denial_cut").count, path == "plain_reply" ? 1 : 0, path)
            h.cleanUp()
        }
    }
}
