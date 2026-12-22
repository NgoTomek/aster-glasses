// Next phone build (int-next), the early crash hunt's confirmed findings (mini-session crash/confirmed-early.json):
// addressing-1 (a decline whose 2 s wait outlives its call, and the addressing book that outlived its conversation),
// session-audio-2 (a result cut because only the phone's own speaker could play it) and session-audio-3 (the echo's hold
// that ends during a reconnect). Through the REAL ConversationController, ToolRouter and LensController (R2BHarness);
// server events are synthetic, the next call, the playout evidence and the live route are Debug overrides. Synthetic
// ids, words and timings. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class Quality25OctCrashHuntHostTests: XCTestCase {
    /// Aster's answer the side talk talks over (its words so far: the cut reply a decline keeps).
    private static let answer = "A synthetic answer that runs on for a while "

    /// `talkWindow`: the mic opened by a deliberate Talk with no Aster speech since (R2BHarness.start without its
    /// `asterFinishedSpeaking`), so the first turn is in the Talk window.
    private func harness(talkWindow: Bool = false, quickStub: URLProtocol.Type? = nil) async -> R2BHarness {
        let h = R2BHarness(quickStub: quickStub)
        h.conversation.options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1)
        guard talkWindow else {
            await h.start()
            return h
        }
        var v = VoiceLensSnapshot()
        v.voice = .listening
        h.lens.voiceChanged(v)
        await h.settle(0.15)
        h.lens.debugForceAvailableForTests()
        h.conversation.gate.open(.userTalk)
        EarconMixer.shared.clearBargeIn()
        return h
    }

    private func declined(_ h: R2BHarness, response: String) {
        let call = RealtimeFunctionCall(callId: "call_" + response, name: "wait_for_user", arguments: "{}", itemId: nil,
                                        responseId: response)
        h.server(.responseDone(responseId: response, status: "completed", functionCalls: [call]))
    }

    /// The wearer asks, Aster's answer is audible, and the wearer talks over it to someone else: the server cuts the
    /// answer and turns the side talk into a turn, and the model answers that turn with wait_for_user alone before its
    /// words land (the router reports the decline first, the order the code calls common): its 2 s wait starts.
    private func sideTalkOverAnAnswerDeclinedBeforeItsWords(_ h: R2BHarness) async {
        h.server(.speechStarted(itemId: "item_Q", audioStartMs: nil))
        h.server(.speechStopped(itemId: "item_Q", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_Q"))
        h.server(.inputTranscriptCompleted(itemId: "item_Q", transcript: "tell me a synthetic story"))
        h.server(.outputTranscriptDelta(responseId: "resp_Q", delta: Self.answer))
        h.server(.speechStarted(itemId: "item_S", audioStartMs: nil))
        h.server(.responseDone(responseId: "resp_Q", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        h.server(.speechStopped(itemId: "item_S", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_S"))
        declined(h, response: "resp_S")
        await h.settle(0.15)   // the router's batch sends wait_for_user's output, then reports the decline
        XCTAssertEqual(h.conversation.addressingBook.turn("item_S")?.talkedOver, true, "it talked over the answer")
        XCTAssertEqual(h.conversation.addressingBook.turn("item_S")?.cutReply, Self.answer, "the answer so far is kept")
        XCTAssertTrue(h.conversation.addressingBook.isPending("item_S"), "its decline waits for its words")
    }

    /// A turn begun in the Talk window that the model declines before its words land: its 2 s wait starts.
    private func talkWindowTurnDeclinedBeforeItsWords(_ h: R2BHarness) async {
        h.server(.speechStarted(itemId: "item_S", audioStartMs: nil))
        h.server(.speechStopped(itemId: "item_S", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_S"))
        declined(h, response: "resp_S")
        await h.settle(0.15)
        XCTAssertEqual(h.conversation.addressingBook.turn("item_S")?.inTalkWindow, true, "it began in the Talk window")
        XCTAssertTrue(h.conversation.addressingBook.isPending("item_S"), "its decline waits for its words")
    }

    /// The decline's 2 s wait runs out (real time).
    private func waitOutTheDeclineWait(_ h: R2BHarness) async {
        await h.settle(AddressingRules.declineTranscriptWait + 0.4)
    }

    /// The next call ready (the Debug standby: no peer), as Quality25OctSeamHostTests has it: this call is 850 s old and
    /// the next one connected 1 s ago; `swapToRenewedCall(forced: true)` is the swap at the deadline.
    private func readyNextCall(_ h: R2BHarness) {
        let t = h.conversation.now
        h.conversation.sessionStart = t - 850
        h.conversation.renewal.ready = RenewalRun.ReadyCall(
            answer: SDPAnswer(sdp: "", callId: "rtc_next", model: nil, maxSessionSeconds: 900), instructions: nil,
            overlapSeconds: 10, exchangeStartedAt: t - 1, connectedAt: t - 1)
        h.realtime.debugStandbyReadyForTests = true
    }

    private func swapRecord(_ h: R2BHarness) -> ProbeRecord? {
        h.records("conv_renew").last { $0.data["phase"]?.stringValue == "swap" }
    }

    /// The renewal swap at the deadline, and what it may never bring back: a decision of the old turn's decline, the
    /// answer that turn talked over (a note or a card) and "Sorry, say that again?".
    private func swapBringsNothingBack(_ h: R2BHarness, _ label: String) async {
        readyNextCall(h)
        h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
        XCTAssertNotNil(swapRecord(h), "\(label): swapped")
        await h.settle(0.3)   // a cut-reply card is logged once its send returns
        XCTAssertFalse(h.records("side_talk_declined").contains { $0.data["renewal"] == .bool(true) },
                       "\(label): the swap decides no old decline")
        XCTAssertTrue(h.records("side_talk_cut_reply").isEmpty, "\(label): the old answer never comes back")
        XCTAssertFalse(h.injected.contains(AddressingRules.cutReplyNote), "\(label): no cut-reply note to the new call")
        XCTAssertNil(swapRecord(h)?.data["ask_again"], "\(label): the new call asks nothing")
        XCTAssertFalse(h.tools.owedScriptedReasons.contains(RenewalHandover.askAgainReason), label)
    }

    // MARK: addressing-1: a decline whose 2 s wait outlives its call

    /// addressing-1 (a). The model declines a turn before its words land, and the call is gone inside the 2 s wait (here
    /// the conversation goes offline; also a close-then-open rotation, a forget's fresh call, the end). That call's words
    /// never arrive, and the wait gave up with the item still pending, so the next renewal swap, minutes later on another
    /// call, decided it: the answer the side talk had talked over came back as a cut-reply note (or card), and a turn
    /// begun in a Talk window was asked again ("Sorry, say that again?") of a wearer who had said nothing since. The wait
    /// that outlives its call now decides the decline itself: it stands, with nothing more.
    func testADeclineWhoseWaitOutlivesItsCallComesBackAtNoLaterSwap() async {
        for start in ["talked_over", "talk_window"] {
            let h = await harness(talkWindow: start == "talk_window")
            if start == "talked_over" {
                await sideTalkOverAnAnswerDeclinedBeforeItsWords(h)
            } else {
                await talkWindowTurnDeclinedBeforeItsWords(h)
            }
            h.conversation.goOffline(code: "synthetic_offline")
            await waitOutTheDeclineWait(h)
            XCTAssertFalse(h.conversation.addressingBook.isPending("item_S"), "\(start): decided when its wait ran out")
            XCTAssertEqual(h.records("side_talk_decline_dropped").count, 1, "\(start): logged once")
            XCTAssertEqual(h.records("side_talk_decline_dropped").last?.data["why"]?.stringValue, "call_gone", start)
            XCTAssertTrue(h.records("side_talk_declined").isEmpty, "\(start): never decided as on a live call")
            // Try again: the conversation's next call (the harness opens none: openCall's own resets), then its swap.
            h.conversation.resetResponseBookkeeping()
            h.conversation.phase = .live
            h.conversation.channelOpen = true
            h.conversation.gate.open(.userTalk)
            await swapBringsNothingBack(h, start)
            h.cleanUp()
        }
    }

    // MARK: addressing-1: the addressing book is the conversation's

    /// addressing-1 (b), the finding's own trigger: the wearer taps End while that wait runs, and a later conversation's
    /// first renewal swap (about 14 minutes in) decided the old item. Every other per-conversation record starts over
    /// at a conversation's start (side talk, answered turns, the transcript); the addressing book did not: its turns,
    /// the words they carried (the wearer's transcripts, the answer a turn talked over), its declines and its bare name
    /// went on into the next conversation, in RAM. The next conversation now starts with an empty book.
    func testTheNextConversationStartsWithNothingOfTheLastOnesAddressing() async {
        let h = await harness()
        defer { h.cleanUp() }
        await sideTalkOverAnAnswerDeclinedBeforeItsWords(h)
        XCTAssertEqual(h.conversation.addressingBook.transcript("item_Q"), "tell me a synthetic story")
        h.conversation.end(cause: .userPhone)
        await waitOutTheDeclineWait(h)
        // The next conversation's cold start (the harness opens no call: its own steps up to the live call).
        h.conversation.options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1)
        h.conversation.beginConversationIfNeeded()
        XCTAssertEqual(h.conversation.addressingBook, AddressingTurnBook(),
                       "nothing of the last conversation: no turn, word, decline or bare name")
        h.conversation.phase = .live
        h.conversation.channelOpen = true
        h.conversation.gate.open(.userTalk)
        await swapBringsNothingBack(h, "next_conversation")
    }

    /// addressing-1 (c): "forget this conversation" while a decline waits for its words. The fresh call the forget asks
    /// for waits out the server's interval, so this call goes on meanwhile and the 2 s wait decides the decline on it;
    /// the book still held the forgotten answer that turn had talked over, so it came back: as a cut-reply note, or with
    /// the spoken-card flag on, as a card of its own words on the lens. The forget now drops the book's words (the
    /// transcripts and the answers turns talked over); the decline is still decided, and nothing of it comes back, then
    /// or at a later swap.
    func testNothingForgottenComesBackAsACutReply() async {
        for path in ["note", "card"] {
            let h = await harness()
            if path == "card" { h.conversation.experience.flagSpokenCards = true }
            await sideTalkOverAnAnswerDeclinedBeforeItsWords(h)
            // No channel while the forget runs: the fresh call it would schedule is not under test (it waits out the
            // server's interval, keeping this call), and this call goes on.
            h.conversation.channelOpen = false
            h.conversation.forgetThisConversation()
            h.conversation.channelOpen = true
            XCTAssertNil(h.conversation.addressingBook.transcript("item_Q"), "\(path): the forgotten words are gone")
            XCTAssertNil(h.conversation.addressingBook.turn("item_S")?.cutReply, "\(path): and the answer it talked over")
            XCTAssertTrue(h.conversation.addressingBook.isPending("item_S"), "\(path): the decline still waits")
            await waitOutTheDeclineWait(h)
            await h.settle(0.3)   // a cut-reply card is logged once its send returns
            XCTAssertEqual(h.records("side_talk_declined").count, 1, "\(path): decided by the wait, on this call")
            XCTAssertTrue(h.records("side_talk_cut_reply").isEmpty, "\(path): the forgotten answer never comes back")
            XCTAssertFalse(h.injected.contains(AddressingRules.cutReplyNote), path)
            await swapBringsNothingBack(h, path)
            h.cleanUp()
        }
    }

    // MARK: session-audio-2: a result cut because only the phone's own speaker could play it

    private static func route(output type: String) -> RouteSnapshot {
        let input = type == "Receiver" ? "MicrophoneBuiltIn" : "BluetoothHFP"
        return RouteSnapshot(monoNs: ProbeClock.monoNs(), category: "AVAudioSessionCategoryPlayAndRecord",
                             mode: "AVAudioSessionModeVoiceChat",
                             inputs: [PortSnapshot(portType: input, portName: "in", uid: "in")],
                             outputs: [PortSnapshot(portType: type, portName: "out", uid: "out")],
                             sampleRate: 16_000, ioBufferDuration: 0.02, inputNumberOfChannels: 1, outputNumberOfChannels: 1)
    }

    /// The glasses' HFP drops (25 Oct 11:58:34.923): the output is the phone's receiver.
    private func glassesAudioDrops(_ h: R2BHarness) {
        h.conversation.addOns.liveOutputTypes = { ["Receiver"] }
        h.conversation.handle(audioEvent: .routeChanged(reason: "oldDeviceUnavailable", snapshot: Self.route(output: "Receiver")))
    }

    private func glassesAudioIsBack(_ h: R2BHarness) {
        h.conversation.addOns.liveOutputTypes = { ["BluetoothHFP"] }
        h.conversation.handle(audioEvent: .routeChanged(reason: "newDeviceAvailable",
                                                        snapshot: Self.route(output: "BluetoothHFP")))
    }

    private func sentWithOrigin(_ h: R2BHarness, _ origin: String) -> Bool {
        h.records("tool_create_sent").contains { $0.data["origin"]?.stringValue == origin }
    }

    /// session-audio-2 (25 Oct 11:58:34.9, with a result in place of the lens line). A quick result is delivered: its
    /// card, the chime, the quoted note and one create, and it leaves the list of results to deliver. Before that
    /// create's reply makes a sound, the glasses' audio drops: the reply is cut, as it is created, or at the drop when it
    /// was created before it with no audio yet (a word that streamed after the cut went out changes nothing: the phone's
    /// playout was muted). It was never owed again, so when the glasses' audio came back nothing was delivered, and the
    /// model was told the wearer had spoken over it. Now it is owed again (as a collision's reply is), delivered once the
    /// glasses' audio is back, and the model is never told he spoke over it.
    func testAResultCutForThePhonesSpeakerIsOwedAgainAndNeverSaidToBeSpokenOver() async {
        for order in ["created_after_the_drop", "a_word_before_the_cut_lands", "created_before_the_drop"] {
            let h = await harness(quickStub: StubQuickURLProtocol.self)
            h.tools.handleCompleted([RealtimeFunctionCall(callId: "call_quick", name: "quick_search",
                                                          arguments: #"{"query":"price of a synthetic flat white","label":"Coffee prices"}"#,
                                                          itemId: nil, responseId: nil)],
                                    responseHadAudio: false)
            await h.wait { self.sentWithOrigin(h, "quick_result") }
            XCTAssertTrue(sentWithOrigin(h, "quick_result"), "\(order): the result's create went out")
            if order == "created_before_the_drop" {
                h.server(.responseCreated(responseId: "resp_result"))
                glassesAudioDrops(h)
            } else {
                glassesAudioDrops(h)
                h.server(.responseCreated(responseId: "resp_result"))
                if order == "a_word_before_the_cut_lands" {
                    h.server(.outputTranscriptDelta(responseId: "resp_result", delta: "A synthetic"))
                }
            }
            XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_result")), "\(order): cut before a sound")
            h.server(.responseDone(responseId: "resp_result", status: "cancelled", functionCalls: []))
            XCTAssertFalse(h.injected.contains { $0.contains("The wearer spoke over") },
                           "\(order): the model is never told the wearer spoke over it")
            XCTAssertFalse(sentWithOrigin(h, "result_redelivery"), "\(order): nothing goes to the phone's receiver")
            glassesAudioIsBack(h)
            h.tools.debugClockOffsetForTests += ToolRouter.deliverySpacing + 0.1
            await h.wait(seconds: 3) { self.sentWithOrigin(h, "result_redelivery") }
            XCTAssertTrue(sentWithOrigin(h, "result_redelivery"), "\(order): given once the glasses' audio is back")
            XCTAssertTrue(h.injected.contains { $0.contains("quick_result call_quick") && $0.contains("was cut off before it was heard") },
                          "\(order): with the note that it was cut off before it was heard")
            h.cleanUp()
        }
    }

    // MARK: session-audio-3: the echo's hold that ends during a reconnect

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

    /// The glasses mic hears the line as it starts playing; the server cuts it (its interrupt is on) and turns the echo
    /// into a turn, whose words land as Aster's own.
    private func echoOfTheLine(_ h: R2BHarness) {
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        h.server(.speechStarted(itemId: "item_echo", audioStartMs: 358_668))
        h.server(.outputAudioBufferCleared(responseId: "resp_line"))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: "item_echo", audioEndMs: 360_420))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
    }

    private func interruptSent(_ h: R2BHarness, _ on: Bool) -> Int {
        h.sent.filter {
            guard case .sessionUpdate(let s) = $0 else { return false }
            return s["audio"]?["input"]?["turn_detection"]?["interrupt_response"] == .bool(on)
        }.count
    }

    /// session-audio-3. Aster's own echo turns voice barge-in off for the hold (interrupt_response false). The link blips
    /// with the mic open: the same call is kept while it reconnects, and the tick runs on. The hold ended then: it was
    /// cleared before its interrupt_response true could go (no live call) and never tried again, and when ICE recovered
    /// by itself on that same call (which hears no session.update then), voice barge-in stayed off for the rest of the
    /// call while the lens no longer said Pinch to stop. The hold now ends only once barge-in is back: the tick tries
    /// again, and the recovered call gets it.
    func testAnEchoHoldEndingDuringAReconnectRestoresBargeInOnTheRecoveredCall() async {
        let h = await harness()
        defer { h.cleanUp() }
        h.conversation.addOns.echoHalfDuplexHold = 0.2
        sayLensLine(h)
        echoOfTheLine(h)
        XCTAssertEqual(h.records("echo_heard").count, 1)
        XCTAssertEqual(interruptSent(h, false), 1, "voice barge-in is off for the hold")
        h.conversation.handle(update: .state(.disconnected(reason: "synthetic")))
        h.conversation.reconnectTask?.cancel()   // the harness opens no new call: ICE recovers by itself below
        guard case .reconnecting = h.conversation.phase else { return XCTFail("reconnecting, the same call kept") }
        await h.settle(0.3)
        h.conversation.debugTickForTests()   // the hold's time is up while the link is down
        XCTAssertEqual(interruptSent(h, true), 0, "nothing can go while the link is down")
        h.conversation.handle(update: .state(.connected))
        XCTAssertTrue(h.conversation.phase == .live, "ICE recovered on the same call")
        XCTAssertEqual(interruptSent(h, true), 0, "the recovered call hears no session.update of its own")
        h.conversation.debugTickForTests()
        XCTAssertEqual(interruptSent(h, true), 1, "voice barge-in is back on the recovered call")
        XCTAssertFalse(h.conversation.halfDuplexNow)
        XCTAssertEqual(h.records("echo_half_duplex").last?.data["phase"]?.stringValue, "off")
        XCTAssertEqual(h.records("echo_half_duplex").last?.data["restored"], .bool(true))
        h.conversation.debugTickForTests()
        XCTAssertEqual(interruptSent(h, true), 1, "once")
    }
}

// MARK: - int-next-4 fix-up (the turn-taking check's should-fix): a result the echo guard cuts is owed again

extension Quality25OctCrashHuntHostTests {
    private func sentCount(_ h: R2BHarness, _ origin: String) -> Int {
        h.records("tool_create_sent").filter { $0.data["origin"]?.stringValue == origin }.count
    }

    /// A quick check whose result is ready at once: its card, the chime, the quoted note and one plain create.
    private func askQuick(_ h: R2BHarness) async {
        h.tools.handleCompleted([RealtimeFunctionCall(callId: "call_quick", name: "quick_search",
                                                      arguments: #"{"query":"price of a synthetic flat white","label":"Coffee prices"}"#,
                                                      itemId: nil, responseId: nil)],
                                responseHadAudio: false)
        await h.wait { self.sentCount(h, "quick_result") > 0 }
        XCTAssertEqual(sentCount(h, "quick_result"), 1, "setup: the result's create went out")
    }

    /// The glasses mic hears the lens line as it starts playing; the server cuts it (its interrupt is on) and turns the
    /// echo into a turn whose words have not landed yet.
    private func echoOfTheLineWordsToCome(_ h: R2BHarness) {
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        h.server(.speechStarted(itemId: "item_echo", audioStartMs: 358_668))
        h.server(.outputAudioBufferCleared(responseId: "resp_line"))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: "item_echo", audioEndMs: 360_420))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
    }

    /// The result the echo guard cut is owed again: never "spoke over", given once through the one gate with the note
    /// that it was cut off before it was heard, and that redelivery's own reply plays.
    private func theCutResultIsOwedAgain(_ h: R2BHarness, _ label: String) async {
        XCTAssertFalse(h.injected.contains { $0.contains("The wearer spoke over") },
                       "\(label): the model is never told the wearer spoke over it")
        XCTAssertEqual(h.records("tool_result_unheard").last?.data["echo"], .bool(true), "\(label): logged as the echo's cut")
        h.tools.debugClockOffsetForTests += ToolRouter.deliverySpacing + 0.1
        await h.wait(seconds: 3) { self.sentCount(h, "result_redelivery") > 0 }
        XCTAssertEqual(sentCount(h, "result_redelivery"), 1, "\(label): given again, once")
        XCTAssertTrue(h.injected.contains { $0.contains("quick_result call_quick") && $0.contains("was cut off before it was heard") },
                      "\(label): with the note that it was cut off before it was heard")
        h.server(.responseCreated(responseId: "resp_again"))
        XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_again")), "\(label): the redelivery plays")
    }

    /// The turn-taking check's should-fix (echo-lens-2's own full-duplex variant; 25 Oct's event order). The echo's short
    /// reply is created and done before the echo's words land, and a quick result's plain create goes out at the free
    /// floor next; every response is booked with the last speech item, so the result's reply is booked with the echo's.
    /// When the echo's words land while it is still generating (or after a word of it streamed, its audio not yet
    /// audible), the guard cuts it as the echo's reply: the result was gone (never owed again) and the model was told the
    /// wearer had spoken over it. Which reply is the echo's cannot be told by position, so the cut stands, and a result
    /// it carried is owed again.
    func testAResultTheEchosWordsCutAsItsReplyIsOwedAgainAndNeverSaidToBeSpokenOver() async {
        for path in ["words_land_while_it_generates", "a_word_streamed_before_its_audio"] {
            let h = await harness(quickStub: StubQuickURLProtocol.self)
            sayLensLine(h)
            echoOfTheLineWordsToCome(h)
            h.lens.debugForceAvailableForTests()   // the lens is back: the line is not said again
            h.server(.responseCreated(responseId: "resp_echo"))
            h.server(.outputTranscriptDelta(responseId: "resp_echo", delta: "Okay."))
            h.server(.responseDone(responseId: "resp_echo", status: "completed", functionCalls: []))
            await askQuick(h)
            h.server(.responseCreated(responseId: "resp_result"))
            XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_result")), "\(path): not cut at its creation")
            if path == "a_word_streamed_before_its_audio" {
                h.server(.outputTranscriptDelta(responseId: "resp_result", delta: "A Pret"))
            }
            h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
            XCTAssertEqual(h.records("echo_heard").count, 1, "\(path): the echo is caught")
            XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_result")), "\(path): cut as the echo's reply")
            h.server(.responseDone(responseId: "resp_result", status: "cancelled", functionCalls: []))
            await theCutResultIsOwedAgain(h, path)
            h.cleanUp()
        }
    }

    /// The should-fix, echo-lens-2's half-duplex variant: in the echo's hold the answer's opening words come back while
    /// it is still generating, so the server makes no reply of the echo's own (unverified server behaviour) and its item
    /// waits for one. The next plain create, a quick result's, is booked with that item and cut at its creation as the
    /// echo's reply: the result was gone and "spoke over" was said. It is owed again now.
    func testAResultAParkedEchoCutsAtItsCreationIsOwedAgainAndNeverSaidToBeSpokenOver() async {
        let h = await harness(quickStub: StubQuickURLProtocol.self)
        defer { h.cleanUp() }
        sayLensLine(h)
        echoOfTheLineWordsToCome(h)
        h.lens.debugForceAvailableForTests()
        h.server(.responseCreated(responseId: "resp_echo"))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        h.server(.responseDone(responseId: "resp_echo", status: "cancelled", functionCalls: []))
        XCTAssertTrue(h.conversation.halfDuplexNow, "setup: the echo's hold is on")
        h.server(.speechStarted(itemId: "item_q", audioStartMs: 380_000))
        h.server(.speechStopped(itemId: "item_q", audioEndMs: 381_500))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_ans"))
        h.server(.inputTranscriptCompleted(itemId: "item_q", transcript: "How long to the station from here"))
        h.server(.outputTranscriptDelta(responseId: "resp_ans", delta: "About ten minutes on foot. "))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        await h.settle(0.2)
        h.server(.speechStarted(itemId: "item_e", audioStartMs: 390_000))
        await h.settle(0.5)
        h.server(.speechStopped(itemId: "item_e", audioEndMs: 391_000))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.inputTranscriptCompleted(itemId: "item_e", transcript: "About ten minutes on foot"))
        XCTAssertEqual(h.records("echo_heard").count, 2, "setup: the answer's own opening words heard back")
        XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_ans")), "setup: the answer plays on")
        h.server(.outputTranscriptDelta(responseId: "resp_ans", delta: "Along the river path."))
        h.server(.responseDone(responseId: "resp_ans", status: "completed", functionCalls: []))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        XCTAssertEqual(h.conversation.addOns.echoItems, ["item_e"], "setup: the echo's item waits for its reply")
        await askQuick(h)
        h.server(.responseCreated(responseId: "resp_result"))
        XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_result")), "cut at its creation as the echo's reply")
        XCTAssertEqual(h.records("echo_response_cancelled").count, 1)
        h.server(.responseDone(responseId: "resp_result", status: "cancelled", functionCalls: []))
        await theCutResultIsOwedAgain(h, "parked_echo")
    }
}

// MARK: - int-next-4 fix-up (the turn-taking check's nit): the conversation-start reset, by what it protects

extension Quality25OctCrashHuntHostTests {
    /// The turn-taking check's nit: the conversation-start reset of the addressing book (addressing-1 b), by what it
    /// protects. A bare "Aster" just before End, and the next conversation's first turn within the name's 5 s: plain
    /// words the model declines. Carried over, the last conversation's bare name made that turn "after the bare name",
    /// and the phone answered it after all. Nothing of the last conversation's addressing decides this one's.
    func testABareNameJustBeforeTheEndNeverAnswersTheNextConversationsDeclinedTurn() async {
        let h = await harness()
        defer { h.cleanUp() }
        h.server(.speechStarted(itemId: "item_name", audioStartMs: nil))
        h.server(.speechStopped(itemId: "item_name", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_name"))
        h.server(.inputTranscriptCompleted(itemId: "item_name", transcript: "Aster."))
        XCTAssertEqual(h.conversation.addressingBook.bareName?.item, "item_name", "setup: a bare name in this conversation")
        h.conversation.end(cause: .userPhone)
        await h.settle(0.2)
        // The next conversation's cold start (the harness opens no call), the mic opened by Talk; Aster has spoken since,
        // so its first turn is not in the Talk window.
        h.conversation.options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1)
        h.conversation.beginConversationIfNeeded()
        h.conversation.phase = .live
        h.conversation.channelOpen = true
        h.conversation.gate.open(.userTalk)
        h.conversation.addressing.asterFinishedSpeaking(at: h.conversation.now)
        h.server(.speechStarted(itemId: "item_N", audioStartMs: nil))
        h.server(.speechStopped(itemId: "item_N", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_N"))
        h.server(.inputTranscriptCompleted(itemId: "item_N", transcript: "how far is the station"))
        declined(h, response: "resp_N")
        await h.settle(0.2)
        XCTAssertEqual(h.records("side_talk_declined").last?.data["item"]?.stringValue, "item_N", "its decline is decided")
        XCTAssertEqual(h.records("side_talk_declined").last?.data["after_bare_name"], .bool(false),
                       "never after the last conversation's bare name")
        XCTAssertTrue(h.records("side_talk_override").isEmpty, "the decline stands")
        XCTAssertFalse(h.injected.contains(AddressingRules.overrideNote), "nothing answers it")
    }
}

// MARK: - int-next-4 fix-up (the turn-taking check's nit): a cut-reply note logs whether it went

extension Quality25OctCrashHuntHostTests {
    /// The turn-taking check's nit (probe A2): the link drops with the mic open while a decline waits for its words, and
    /// the wait decides it on the reconnecting call. The cut-reply note cannot go then (no channel; ICE may recover the
    /// call later), yet `side_talk_cut_reply` read as kept. It says whether the note went (`sent`, r2 design §10's field).
    func testACutReplyNoteLogsWhetherItWent() async {
        for path in ["live", "reconnecting"] {
            let h = await harness()
            await sideTalkOverAnAnswerDeclinedBeforeItsWords(h)
            if path == "reconnecting" {
                h.conversation.handle(update: .state(.disconnected(reason: "synthetic")))
                h.conversation.reconnectTask?.cancel()   // the same call kept while it reconnects
                guard case .reconnecting = h.conversation.phase else {
                    h.cleanUp()
                    return XCTFail("reconnecting, the same call kept")
                }
            }
            await waitOutTheDeclineWait(h)
            XCTAssertFalse(h.conversation.addressingBook.isPending("item_S"), "\(path): decided by the wait")
            let live = path == "live"
            XCTAssertEqual(h.injected.contains(AddressingRules.cutReplyNote), live, "\(path): the note went only on a live call")
            XCTAssertEqual(h.records("side_talk_cut_reply").count, 1, path)
            XCTAssertEqual(h.records("side_talk_cut_reply").last?.data["card"], .bool(false), path)
            XCTAssertEqual(h.records("side_talk_cut_reply").last?.data["sent"], .bool(live), "\(path): logged as it went")
            h.cleanUp()
        }
    }
}

// MARK: - s1026 landing fix-up (the int-next-4 skeptic's probe P6): a cut whose cancel crossed the server's done

extension Quality25OctCrashHuntHostTests {
    private func clearsSent(_ h: R2BHarness) -> Int { h.sent.filter { $0.type == "output_audio_buffer.clear" }.count }

    /// The server had finished the result's reply when the phone's cut reached it: its words still arrive, its
    /// response.done says completed, and the cancel is answered response_cancel_not_active.
    private func theServersDoneCrossedTheCut(_ h: R2BHarness) {
        h.server(.outputTranscriptDelta(responseId: "resp_result", delta: "A flat white near you is four pounds ten."))
        h.server(.responseDone(responseId: "resp_result", status: "completed", functionCalls: []))
        h.server(.error(code: "response_cancel_not_active", message: "synthetic", eventId: nil))
    }

    /// The echo-cut test's order up to the result's reply: the lens line, its echo (words to come), the echo's short
    /// reply created and done, a quick result's create, then its reply created (booked with the echo's item).
    /// `echoReplyAudible`: the echo's short reply became audible once the result's create had gone, and still plays.
    private func upToTheResultsReplyAfterTheEchos(_ h: R2BHarness, echoReplyAudible: Bool) async {
        sayLensLine(h)
        echoOfTheLineWordsToCome(h)
        h.lens.debugForceAvailableForTests()
        h.server(.responseCreated(responseId: "resp_echo"))
        h.server(.outputTranscriptDelta(responseId: "resp_echo", delta: "Okay."))
        h.server(.responseDone(responseId: "resp_echo", status: "completed", functionCalls: []))
        await askQuick(h)
        if echoReplyAudible {
            h.realtime.debugPlayoutActiveForTests = true
            h.conversation.playoutChanged(active: true, monoNs: 0)
        }
        h.server(.responseCreated(responseId: "resp_result"))
        XCTAssertFalse(h.cancels.contains(.responseCancel(responseId: "resp_result")), "setup: not cut at its creation")
    }

    /// The parked-echo test's order up to the result's cut: in the echo's hold the answer's opening words come back
    /// while it plays, the server makes no reply of the echo's own, and its item waits; a quick result's plain create
    /// is booked with it and cut at its creation, nothing else audible then.
    private func parkedEchoUpToTheResultsCut(_ h: R2BHarness) async {
        sayLensLine(h)
        echoOfTheLineWordsToCome(h)
        h.lens.debugForceAvailableForTests()
        h.server(.responseCreated(responseId: "resp_echo"))
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        h.server(.responseDone(responseId: "resp_echo", status: "cancelled", functionCalls: []))
        h.server(.speechStarted(itemId: "item_q", audioStartMs: 380_000))
        h.server(.speechStopped(itemId: "item_q", audioEndMs: 381_500))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_ans"))
        h.server(.inputTranscriptCompleted(itemId: "item_q", transcript: "How long to the station from here"))
        h.server(.outputTranscriptDelta(responseId: "resp_ans", delta: "About ten minutes on foot. "))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        await h.settle(0.2)
        h.server(.speechStarted(itemId: "item_e", audioStartMs: 390_000))
        await h.settle(0.5)
        h.server(.speechStopped(itemId: "item_e", audioEndMs: 391_000))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.inputTranscriptCompleted(itemId: "item_e", transcript: "About ten minutes on foot"))
        h.server(.outputTranscriptDelta(responseId: "resp_ans", delta: "Along the river path."))
        h.server(.responseDone(responseId: "resp_ans", status: "completed", functionCalls: []))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        XCTAssertEqual(h.conversation.addOns.echoItems, ["item_e"], "setup: the echo's item waits for its reply")
        await askQuick(h)
        let clears = clearsSent(h)
        h.server(.responseCreated(responseId: "resp_result"))
        XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_result")), "parked_echo: cut at its creation")
        XCTAssertEqual(clearsSent(h), clears + 1, "parked_echo: nothing else audible, so its audio is cleared with it")
    }

    /// The skeptic's probe P6, a race (rare): the echo guard cuts the result's reply as the echo's, with nothing else
    /// audible, so the output buffer is cleared with it; but the server had already finished the reply, so the cancel
    /// is not active and its response.done says completed. The delivery book owes a result again only for a cancelled
    /// reply, so the result was lost silently: nothing of it played, no redelivery, no note. A cut that took the
    /// reply's audio with it now leaves it unheard whatever status the server reports: owed again with the cut-off
    /// note, never "spoke over". Both of the guard's cuts: when the echo's words land, and at creation behind a parked
    /// echo item.
    func testAResultTheEchoCutWithItsAudioIsOwedAgainWhenTheServersDoneCrossedTheCut() async {
        for path in ["words_land", "parked_echo"] {
            let h = await harness(quickStub: StubQuickURLProtocol.self)
            if path == "words_land" {
                await upToTheResultsReplyAfterTheEchos(h, echoReplyAudible: false)
                let clears = clearsSent(h)
                h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
                XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_result")), "\(path): cut as the echo's reply")
                XCTAssertEqual(clearsSent(h), clears + 1, "\(path): nothing else audible, so its audio is cleared with it")
            } else {
                await parkedEchoUpToTheResultsCut(h)
            }
            theServersDoneCrossedTheCut(h)
            XCTAssertEqual(h.records("tool_result_unheard").last?.data["crossed"], .bool(true),
                           "\(path): logged as a cut its done crossed")
            await theCutResultIsOwedAgain(h, path)
            h.cleanUp()
        }
    }

    /// The fix's limit, pinned: while the echo's own short reply still plays, the guard cuts the result's reply by id
    /// alone and clears nothing, so the reply he hears keeps its end. When the server had already finished the result's
    /// reply, its audio waits behind that reply and then plays (the server's buffer, untouched): heard, so it is never
    /// owed again (said twice) when its done says completed.
    func testAResultTheEchoCutByIdAloneIsNotOwedAgainWhenTheServersDoneCrossedTheCut() async {
        let h = await harness(quickStub: StubQuickURLProtocol.self)
        defer { h.cleanUp() }
        await upToTheResultsReplyAfterTheEchos(h, echoReplyAudible: true)
        XCTAssertEqual(h.conversation.addOns.replyAudibleSince?.responseId, "resp_echo", "setup: the echo's reply is audible")
        let clears = clearsSent(h)
        h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Lens is off"))
        XCTAssertEqual(h.records("echo_heard").count, 1, "the echo is caught")
        XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_result")), "cut as the echo's reply")
        XCTAssertEqual(clearsSent(h), clears, "by id alone: the reply still playing keeps its end")
        theServersDoneCrossedTheCut(h)
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        XCTAssertTrue(h.records("tool_result_unheard").isEmpty, "its audio still plays: nothing is owed")
        h.tools.debugClockOffsetForTests += ToolRouter.deliverySpacing + 0.1
        for _ in 0..<10 { h.tools.tick() }
        await h.settle(0.5)
        XCTAssertEqual(sentCount(h, "result_redelivery"), 0, "never given twice")
        XCTAssertFalse(h.injected.contains { $0.contains("The wearer spoke over") }, "never said to be spoken over")
    }

    /// The same race for session-audio-2's cut, which the skeptic noted has the same hole: the glasses' audio drops and
    /// the phone cuts the result's reply before a sound (cancelled and cleared, the phone's playout muted), but the
    /// server had already finished it, so its done says completed. It is owed again too, given once the glasses' audio
    /// is back with the cut-off note, never "spoke over".
    func testAResultCutForThePhonesSpeakerIsOwedAgainWhenTheServersDoneCrossedTheCut() async {
        for order in ["created_after_the_drop", "created_before_the_drop"] {
            let h = await harness(quickStub: StubQuickURLProtocol.self)
            h.tools.handleCompleted([RealtimeFunctionCall(callId: "call_quick", name: "quick_search",
                                                          arguments: #"{"query":"price of a synthetic flat white","label":"Coffee prices"}"#,
                                                          itemId: nil, responseId: nil)],
                                    responseHadAudio: false)
            await h.wait { self.sentWithOrigin(h, "quick_result") }
            XCTAssertTrue(sentWithOrigin(h, "quick_result"), "\(order): the result's create went out")
            if order == "created_before_the_drop" {
                h.server(.responseCreated(responseId: "resp_result"))
                glassesAudioDrops(h)
            } else {
                glassesAudioDrops(h)
                h.server(.responseCreated(responseId: "resp_result"))
            }
            XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_result")), "\(order): cut before a sound")
            theServersDoneCrossedTheCut(h)
            XCTAssertEqual(h.records("tool_result_unheard").last?.data["phone_speaker"], .bool(true),
                           "\(order): logged as the phone's speaker cut")
            XCTAssertEqual(h.records("tool_result_unheard").last?.data["crossed"], .bool(true), "\(order): logged as crossed")
            XCTAssertFalse(h.injected.contains { $0.contains("The wearer spoke over") },
                           "\(order): the model is never told the wearer spoke over it")
            XCTAssertFalse(sentWithOrigin(h, "result_redelivery"), "\(order): nothing goes to the phone's receiver")
            glassesAudioIsBack(h)
            h.tools.debugClockOffsetForTests += ToolRouter.deliverySpacing + 0.1
            await h.wait(seconds: 3) { self.sentWithOrigin(h, "result_redelivery") }
            XCTAssertTrue(sentWithOrigin(h, "result_redelivery"), "\(order): given once the glasses' audio is back")
            XCTAssertTrue(h.injected.contains { $0.contains("quick_result call_quick") && $0.contains("was cut off before it was heard") },
                          "\(order): with the note that it was cut off before it was heard")
            h.cleanUp()
        }
    }
}

// MARK: - Quality 25 Oct r3 landing (the seam): a model reply cut at the echo, and a result the echo guard cut

/// Round 3's resay (`EchoResay`: a model reply the server cut at Aster's own echo is said once more) meets this build's
/// pre-install round (`ToolRouter.noteCutForEcho`: a result whose reply the echo guard cut as the echo's is owed again)
/// and seam 4 (a Stop beats what an echo would owe again). Through the REAL controller, router and lens: never both said
/// again for one echo, no answer said twice, a lens pinch Stop or a spoken "stop" stops both, and neither answers the
/// echo. Synthetic lines (round 3's train reply, this file's quick result); event order from the 25 Oct probe log.
extension Quality25OctCrashHuntHostTests {
    private static let trainQuestion = "What time does the York train leave?"
    private static let trainReply = "The next train to York leaves at 18:05 from platform 4. It takes about two hours."
    /// The echo: the reply's first four words.
    private static let trainEcho = "The next train to"

    /// A model reply (the wearer's, or with `delivered` a quick result's: the phone's create carried it) generated in
    /// full, then playing; 0.23 s after it became audible the glasses mic's speech starts and the server cuts the reply
    /// (its interrupt is on): its audio cleared and a second response.done, cancelled with turn_detected (25 Oct
    /// 11:53:27.133-134). The server turns the speech into a turn whose words have not landed yet.
    private func modelReplyCutByItsEcho(_ h: R2BHarness, delivered: Bool = false) async {
        if delivered {
            h.tools.requestResponse(reason: "quick_result", instructions: nil,
                                    delivery: ResultDelivery(kind: .quick, callId: "call_q1", query: "trains to York"))
            XCTAssertEqual(h.creates.count, 1, "setup: the delivery's create")
        } else {
            h.server(.speechStarted(itemId: "item_q", audioStartMs: 10_000))
            h.server(.speechStopped(itemId: "item_q", audioEndMs: 11_600))
            h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        }
        h.server(.responseCreated(responseId: "resp_r"))
        if !delivered { h.server(.inputTranscriptCompleted(itemId: "item_q", transcript: Self.trainQuestion)) }
        h.server(.outputTranscriptDelta(responseId: "resp_r", delta: Self.trainReply))
        h.server(.outputTranscriptDone(responseId: "resp_r", transcript: Self.trainReply))
        h.server(.responseDone(responseId: "resp_r", status: "completed", functionCalls: []))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        await h.settle(0.23)
        h.server(.speechStarted(itemId: "item_echo", audioStartMs: 14_000))
        h.server(.outputAudioBufferCleared(responseId: "resp_r"))
        h.server(.responseDone(responseId: "resp_r", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: "item_echo", audioEndMs: 15_400))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
    }

    /// The phases `echo_resay` logged, in order, and the last one's why.
    private func resayPhases(_ h: R2BHarness) -> [String] {
        h.records("echo_resay").compactMap { $0.data["phase"]?.stringValue }
    }

    private func resayWhy(_ h: R2BHarness) -> String? { h.records("echo_resay").last?.data["why"]?.stringValue }

    /// A create that says the cut reply's words again.
    private func replySaidAgain(_ h: R2BHarness) -> Int {
        h.creates.filter { h.instructions($0)?.contains("from platform 4") == true }.count
    }

    /// Every way the wearer stops Aster: a lens pinch, a spoken "stop", and (Quality 25 Oct r3 landing fix-up, the
    /// turn-taking check's should-fix) the Home screen's Stop (`AppModel.stopFromPhone`) and the Lock Screen's (the Live
    /// Activity's Stop and the Shortcut "Stop Aster talking", `AppModel.intentStop`), as the one controller step those two
    /// call (`testThePhoneAndLockScreenStopsTakeTheWearersStopStep` pins that they call it).
    private static let stops = ["lens_pinch", "voice", "phone_app", "lock_screen"]

    private func stop(_ h: R2BHarness, _ how: String) {
        switch how {
        case "lens_pinch": h.conversation.handle(lensAction: .stop, frameId: "f_speaking", source: .lens)
        case "voice": h.conversation.perform(voiceCommand: .stop)
        case "phone_app": h.conversation.wearerStop(source: .phone)
        default: h.conversation.wearerStop(source: .intent)
        }
    }

    /// 25 Oct's full-duplex order with a model reply in place of the lens line: the server cut the reply at its echo,
    /// the echo's own short reply was created and done (heard), and a quick result's create went out at the free floor
    /// next, its reply booked with the echo's item. The echo's words land while the result's reply generates: the guard
    /// cuts it as the echo's and the result is owed again, with the cut-off note. The cut model reply is never said
    /// again beside it: a response ended after the reply's cut (the echo's own, heard first), so `echo_resay` skips it
    /// (newer_response), where only the newest response was looked at and the reply's words went out as well.
    /// And a delivered result's own reply cut at its echo is said once more by the resay alone: never owed again too.
    func testAReplyCutAtTheEchoAndAResultTheGuardCutAreNeverBothSaidAgain() async {
        do {
            let h = await harness(quickStub: StubQuickURLProtocol.self)
            await modelReplyCutByItsEcho(h)
            h.server(.responseCreated(responseId: "resp_echo"))
            h.server(.outputTranscriptDelta(responseId: "resp_echo", delta: "Okay."))
            h.server(.responseDone(responseId: "resp_echo", status: "completed", functionCalls: []))
            await askQuick(h)
            h.server(.responseCreated(responseId: "resp_result"))
            h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: Self.trainEcho))
            XCTAssertEqual(h.records("echo_heard").count, 1, "25 Oct's order: the echo is caught")
            XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_result")), "25 Oct's order: cut as the echo's")
            h.server(.responseDone(responseId: "resp_result", status: "cancelled", functionCalls: []))
            XCTAssertEqual(resayPhases(h), ["skipped"], "25 Oct's order: the cut reply is not owed again beside the result")
            XCTAssertEqual(resayWhy(h), "newer_response", "25 Oct's order: the echo's own reply ended after the cut")
            XCTAssertFalse(h.tools.owedScriptedReasons.contains(EchoResay.reason))
            await theCutResultIsOwedAgain(h, "25 Oct's order")
            h.server(.outputTranscriptDelta(responseId: "resp_again", delta: "A Pret flat white is £3.95."))
            h.server(.responseDone(responseId: "resp_again", status: "completed", functionCalls: []))
            h.tools.debugClockOffsetForTests += ToolRouter.deliverySpacing + 0.1
            await h.wait(seconds: 1) { false }
            XCTAssertEqual(replySaidAgain(h), 0, "25 Oct's order: the cut reply's words never go out again")
            XCTAssertEqual(sentCount(h, "result_redelivery"), 1, "25 Oct's order: the result once")
            XCTAssertEqual(h.creates.count, 2, "25 Oct's order: the result's create and its one redelivery, nothing else")
            h.cleanUp()
        }
        do {
            let h = await harness(quickStub: StubQuickURLProtocol.self)
            await modelReplyCutByItsEcho(h, delivered: true)
            h.server(.responseCreated(responseId: "resp_echo"))
            h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: Self.trainEcho))
            XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_echo")), "delivered: the echo is never answered")
            XCTAssertEqual(resayPhases(h), ["owed"], "delivered: its reply is owed once more")
            XCTAssertEqual(resayWhy(h), "result")
            h.server(.responseDone(responseId: "resp_echo", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
            await h.wait(seconds: 3) { h.creates.count > 1 }
            guard h.creates.count == 2, case .responseCreateBody(let body)? = h.creates.last else {
                h.cleanUp()
                return XCTFail("delivered: the resay's create")
            }
            XCTAssertEqual(body["input"], .array([]), "delivered: no context, so it never answers the echo")
            let tag = body["metadata"]?["aster_line"]?.stringValue
            h.server(.responseCreated(responseId: "resp_resay", metadata: tag.map { ["aster_line": $0] } ?? [:]))
            XCTAssertEqual(resayPhases(h), ["owed", "said"])
            h.server(.outputTranscriptDelta(responseId: "resp_resay", delta: Self.trainReply))
            h.server(.responseDone(responseId: "resp_resay", status: "completed", functionCalls: []))
            XCTAssertTrue(h.records("tool_result_unheard").isEmpty, "delivered: the result is never owed again too")
            h.tools.debugClockOffsetForTests += ToolRouter.deliverySpacing + 0.1
            await h.wait(seconds: 1) { false }
            XCTAssertEqual(sentCount(h, "result_redelivery"), 0, "delivered: said once, by the resay")
            XCTAssertEqual(replySaidAgain(h), 1, "delivered: the reply's words once more, once")
            XCTAssertEqual(h.creates.count, 2, "delivered: its create and the resay, nothing else")
            h.cleanUp()
        }
    }

    /// Both owed at once (no reply of the echo's own before the result's, so the result's reply booked with the echo's
    /// item is the one cut as the echo's): the cut model reply owed once more, and the result owed again. A lens pinch
    /// Stop or a spoken "stop" stops both: right after the cut, before the result's reply ended and past the window in
    /// which a Stop cancels a result's create; once both are owed; or while the reply is being said again. Nothing is
    /// said after it (seam 4's rule, for the resay and for the result the echo guard cut), where the result came back.
    /// Quality 25 Oct r3 landing fix-up: so do the Home screen's Stop and the Lock Screen's (the check's probe SK6: the
    /// result came back after them).
    func testStopStopsBothTheReplyAndTheResultTheEchoOwesAgain() async {
        for how in Self.stops {
            for moment in ["cut_not_ended", "both_owed", "while_the_reply_is_said"] {
                let label = how + "/" + moment
                let h = await harness(quickStub: StubQuickURLProtocol.self)
                await modelReplyCutByItsEcho(h)
                await askQuick(h)
                h.server(.responseCreated(responseId: "resp_result"))
                h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: Self.trainEcho))
                XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_result")), "\(label): cut as the echo's")
                XCTAssertEqual(resayPhases(h).first, "owed", "\(label): setup: the cut reply is owed once more")
                if moment == "cut_not_ended" {
                    h.tools.debugClockOffsetForTests += ToolRouter.expectSpeechWindow + 0.5
                } else {
                    h.server(.responseDone(responseId: "resp_result", status: "cancelled", functionCalls: []))
                    XCTAssertEqual(h.records("tool_result_unheard").last?.data["echo"], .bool(true),
                                   "\(label): setup: the result is owed again")
                }
                if moment == "while_the_reply_is_said" {
                    await h.wait(seconds: 3) { self.replySaidAgain(h) > 0 }
                    guard case .responseCreateBody(let body)? = h.creates.last else {
                        h.cleanUp()
                        return XCTFail("\(label): the resay's create")
                    }
                    let tag = body["metadata"]?["aster_line"]?.stringValue
                    h.server(.responseCreated(responseId: "resp_resay", metadata: tag.map { ["aster_line": $0] } ?? [:]))
                    h.server(.outputTranscriptDelta(responseId: "resp_resay", delta: "The next train to York"))
                    XCTAssertEqual(resayPhases(h), ["owed", "said"], "\(label): setup: being said again")
                }
                let creates = h.creates.count
                let cancels = h.cancels.count
                stop(h, how)
                if moment == "cut_not_ended" {
                    h.server(.responseDone(responseId: "resp_result", status: "cancelled", functionCalls: []))
                    XCTAssertTrue(h.records("tool_result_unheard").isEmpty, "\(label): the result is never owed again")
                }
                if moment == "while_the_reply_is_said" {
                    XCTAssertGreaterThan(h.cancels.count, cancels, "\(label): the reply said again is cut")
                    h.server(.responseDone(responseId: "resp_resay", status: "cancelled", functionCalls: [],
                                           reason: "client_cancelled"))
                }
                XCTAssertFalse(h.tools.owedScriptedReasons.contains(EchoResay.reason), "\(label): the resay is not owed")
                h.tools.debugClockOffsetForTests += ToolRouter.deliverySpacing + 0.1
                await h.wait(seconds: 1.5) { false }
                XCTAssertEqual(sentCount(h, "result_redelivery"), 0, "\(label): the result never comes back after the Stop")
                XCTAssertEqual(h.creates.count, creates, "\(label): nothing is said after the Stop")
                h.cleanUp()
            }
        }
    }

    /// Round 3's resay check (should-fix 0, probe P17a), now seam 4's rule for the resay: the wearer stops Aster in the
    /// seconds between the echo's cut and its words (a pinch as Aster goes quiet, or a spoken "stop"). The echo is still
    /// never answered, and the reply the wearer stopped is never said again (echo_resay skipped, stopped), where it came
    /// back in full about 3 s after the Stop. Quality 25 Oct r3 landing fix-up: also after the Home screen's Stop and the
    /// Lock Screen's (the check's probe SK5: owed, why wearer, and said).
    func testAStopBetweenTheEchosCutAndItsWordsSaysTheReplyNeverAgain() async {
        for how in Self.stops {
            let h = await harness()
            await modelReplyCutByItsEcho(h)
            stop(h, how)
            h.server(.responseCreated(responseId: "resp_echo"))
            h.server(.inputTranscriptCompleted(itemId: "item_echo", transcript: Self.trainEcho))
            XCTAssertEqual(h.records("echo_heard").count, 1, "\(how): still Aster's own echo")
            XCTAssertTrue(h.cancels.contains(.responseCancel(responseId: "resp_echo")), "\(how): never answered")
            XCTAssertEqual(resayPhases(h), ["skipped"], "\(how): never owed again")
            XCTAssertEqual(resayWhy(h), "stopped", how)
            h.server(.responseDone(responseId: "resp_echo", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
            await h.wait(seconds: 0.6) { false }
            XCTAssertTrue(h.creates.isEmpty, "\(how): nothing is said after the Stop")
            h.cleanUp()
        }
    }

    /// Quality 25 Oct r3 landing fix-up (the turn-taking check's should-fix): the app's own Stop entry points, which this
    /// target cannot run (AppModel), take the one wearer Stop step the two tests above drive for them, as the lens and
    /// voice paths do: the Home screen's Stop (`stopFromPhone`) and the Lock Screen's (`intentStop`: the Live Activity's
    /// Stop and the Shortcut "Stop Aster talking"). They called `stopSpeaking` alone, so a reply cut at Aster's own echo,
    /// or a result the echo guard cut, still came back 1-3 s after the Stop.
    func testThePhoneAndLockScreenStopsTakeTheWearersStopStep() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func body(_ file: String, _ signature: String) throws -> String {
            let text = try String(contentsOf: root.appendingPathComponent("AsterPocket/" + file), encoding: .utf8)
            return String(try XCTUnwrap(SourceCode.body(of: signature, in: SourceCode.withoutComments(text)), signature))
        }
        let phone = try body("App/AppModel+Phone.swift", "func stopFromPhone()")
        XCTAssertTrue(phone.contains("conversation.wearerStop(source: .phone)"), phone)
        let lock = try body("App/AppModel.swift", "func intentStop() async")
        XCTAssertTrue(lock.contains("conversation.wearerStop(source: .intent)"), lock)
        for (name, code) in [("stopFromPhone", phone), ("intentStop", lock)] {
            XCTAssertFalse(code.contains("stopSpeaking("), "\(name): never the speech alone: \(code)")
            XCTAssertTrue(code.contains("noteStopRequested()"), "\(name): the Stop timing is still measured")
        }
        // The step itself, and the lens and voice paths that take it.
        let step = try body("Conversation/ConversationController+Controls.swift", "func wearerStop(source: ActionSource)")
        for part in ["tools.cancelPendingDelivery(reason: source.rawValue)", "addOns.wearerStoppedAt = now",
                     "stopSpeaking(source: source)"] {
            XCTAssertTrue(step.contains(part), "\(part) in \(step)")
        }
        let lens = try body("Conversation/ConversationController+Controls.swift", "func handle(lensAction action: LensAction")
        XCTAssertTrue(lens.contains("wearerStop(source: source)"), "the lens Stop")
        // W2 capture (the merge): C10's perform(voiceCommand:words:sideTalk:) carries the transcript to the capture's stop
        // rule, so the signature is matched up to its first parameter, as the lens path's is above.
        let voice = try body("Conversation/ConversationController+Controls.swift", "func perform(voiceCommand command: VoiceCommand")
        XCTAssertTrue(voice.contains("wearerStop(source: .voice)"), "the spoken stop")
    }
}
