// s1025 r2 (item 1) through the REAL ConversationController, ToolRouter and LensController: the phantom speech_stopped
// after the mic reopened (boot 7f97f8c2, 11:54:13) and a reply that repeats a phone line whose cause is gone. Event
// order from the probe log; synthetic ids and words. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class Quality25OctR2PhantomHostTests: XCTestCase {
    /// The 25 Oct order: a segment opens (Aster's own echo), the route check closes the mic, the wearer's pinch reopens
    /// it, and the server's speech_stopped (new item, no speech_started, no commit) is followed 5 ms later by
    /// response.created. That response is cancelled quietly, before a word, and nothing waits for a reply.
    func testAPhantomSpeechStoppedAfterTheReopenIsCancelledQuietly() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.server(.speechStarted(itemId: "item_echo", audioStartMs: 361_996))
        h.conversation.pauseMic(cause: .routeLost)
        XCTAssertFalse(h.conversation.gate.isOpen)
        h.server(.other(type: "input_audio_buffer.cleared", raw: .object([:])))
        h.conversation.gate.open(.userTalk)
        let turns = h.conversation.wearerTurnCount
        h.server(.speechStopped(itemId: "item_phantom", audioEndMs: 363_440))
        h.server(.responseCreated(responseId: "resp_phantom"))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_phantom")])
        XCTAssertTrue(h.sent.contains(.outputAudioBufferClear), "its audio is dropped too")
        XCTAssertEqual(h.records("phantom_speech_stopped").last?.data["phase"]?.stringValue, "cancelled")
        XCTAssertNil(h.conversation.awaitingReplySince, "a turn with no words waits for no reply")
        XCTAssertNotEqual(h.conversation.voiceState, .thinking)
        XCTAssertEqual(h.conversation.wearerTurnCount, turns, "not a wearer turn")
        // Any words it still streams are not Aster's (History and RECENT CONVERSATION skip a cut response).
        XCTAssertTrue(h.conversation.addressingBook.wasCut("resp_phantom"))
    }

    /// The server committed audio between the speech_stopped and its response: the wearer may have kept talking across
    /// the reopen, so the turn is kept (logged), never cancelled.
    func testACommittedTurnAcrossTheReopenIsKept() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.server(.speechStarted(itemId: "item_open", audioStartMs: 1_000))
        h.conversation.pauseMic(cause: .routeLost)
        h.conversation.gate.open(.userTalk)
        h.server(.speechStopped(itemId: "item_after", audioEndMs: 4_000))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_kept"))
        XCTAssertTrue(h.cancels.isEmpty)
        XCTAssertEqual(h.records("phantom_speech_stopped").last?.data["phase"]?.stringValue, "kept")
    }

    /// An ordinary turn after a close and reopen (its own speech_started in the new window) is never touched.
    func testAnOrdinaryTurnAfterAReopenIsNeverCancelled() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.server(.speechStarted(itemId: "item_1", audioStartMs: 0))
        h.server(.speechStopped(itemId: "item_1", audioEndMs: 900))
        h.conversation.pauseMic(cause: .userPinch)
        h.conversation.gate.open(.userTalk)
        h.server(.speechStarted(itemId: "item_2", audioStartMs: 3_000))
        h.server(.speechStopped(itemId: "item_2", audioEndMs: 3_900))
        h.server(.responseCreated(responseId: "resp_2"))
        XCTAssertTrue(h.cancels.isEmpty)
        XCTAssertTrue(h.records("phantom_speech_stopped").isEmpty)
    }

    // MARK: S1034 (27 Oct finding 2): a Pause pinched while the wearer is still talking

    /// 27 Oct order: speech_started, the lens Pause (the mic closes and the input buffer is cleared), cleared, then the
    /// server's speech_stopped for that segment with no commit, and its wearer-origin response.created at once. With
    /// the mic off the wearer cannot cut in, so that response is cancelled at creation, before a word.
    func testAPauseMidSpeechNeverLetsTheServerAnswerWithTheMicOff() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.server(.speechStarted(itemId: "item_talking", audioStartMs: 410_000))
        h.conversation.handle(lensAction: .pause, frameId: h.display.currentFrame?.id ?? "", source: .lens)
        XCTAssertFalse(h.conversation.gate.isOpen)
        XCTAssertTrue(h.sent.contains(.inputAudioBufferClear), "setup: the pause clears the input buffer")
        h.server(.other(type: "input_audio_buffer.cleared", raw: .object([:])))
        h.server(.speechStopped(itemId: "item_talking", audioEndMs: 412_900))
        h.server(.responseCreated(responseId: "resp_mic_off"))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_mic_off")])
        XCTAssertTrue(h.sent.contains(.outputAudioBufferClear), "its audio is dropped too")
        XCTAssertEqual(h.records("phantom_speech_stopped").last?.data["phase"]?.stringValue, "cancelled")
        XCTAssertTrue(h.conversation.addressingBook.wasCut("resp_mic_off"))
        XCTAssertFalse(h.conversation.gate.isOpen, "the pause holds")
    }

    /// The wearer finished speaking and the server committed the turn before the pause: its reply is the answer the
    /// wearer asked for, and is kept.
    func testATurnCommittedBeforeThePauseIsStillAnswered() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.server(.speechStarted(itemId: "item_done", audioStartMs: 1_000))
        h.server(.speechStopped(itemId: "item_done", audioEndMs: 2_500))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.conversation.handle(lensAction: .pause, frameId: h.display.currentFrame?.id ?? "", source: .lens)
        h.server(.responseCreated(responseId: "resp_answer"))
        XCTAssertTrue(h.cancels.isEmpty)
        XCTAssertTrue(h.records("phantom_speech_stopped").isEmpty)
    }

    /// The server committed audio for the segment after the pause (audio it already held): words exist, so the reply
    /// is kept (the committed exception, logged).
    func testAPausedSegmentWhoseAudioWasCommittedIsKept() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.server(.speechStarted(itemId: "item_held", audioStartMs: 1_000))
        h.conversation.handle(lensAction: .pause, frameId: h.display.currentFrame?.id ?? "", source: .lens)
        h.server(.speechStopped(itemId: "item_held", audioEndMs: 2_500))
        h.server(.other(type: "input_audio_buffer.committed", raw: .object([:])))
        h.server(.responseCreated(responseId: "resp_held"))
        XCTAssertTrue(h.cancels.isEmpty)
        XCTAssertEqual(h.records("phantom_speech_stopped").last?.data["phase"]?.stringValue, "kept")
    }

    /// A close that is not the wearer's own pause (a lost route) keeps the 25 Oct rule: a speech_stopped while the mic
    /// is closed arms nothing.
    func testAStopWhileTheRouteIsLostArmsNothing() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        h.server(.speechStarted(itemId: "item_route", audioStartMs: 1_000))
        h.conversation.pauseMic(cause: .routeLost)
        h.server(.speechStopped(itemId: "item_route", audioEndMs: 2_500))
        h.server(.responseCreated(responseId: "resp_route"))
        XCTAssertTrue(h.cancels.isEmpty)
        XCTAssertTrue(h.records("phantom_speech_stopped").isEmpty)
    }

    // MARK: A reply that repeats a stale phone line

    /// The lens line was said while the lens was off; the lens is back; a later reply says the line again: it is cut
    /// quietly as it streams (the transcript arrives ahead of the audio).
    func testAReplyRepeatingTheLensLineIsCutOnceTheLensIsBack() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        sayLensLine(h)
        h.lens.debugForceAvailableForTests()
        h.server(.responseCreated(responseId: "resp_vad"))
        h.server(.outputTranscriptDelta(responseId: "resp_vad", delta: "Lens is off for now; "))
        XCTAssertTrue(h.cancels.isEmpty, "too few words to judge")
        h.server(.outputTranscriptDelta(responseId: "resp_vad", delta: "I'll keep talking. "))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_vad")])
        XCTAssertEqual(h.records("stale_line_repeat").last?.data["origin"]?.stringValue, "lens_lost")
        h.server(.outputTranscriptDelta(responseId: "resp_vad", delta: "More words. "))
        XCTAssertEqual(h.cancels.count, 1, "cut once")
    }

    /// While the lens is still off the line is still true: the same reply is never cut.
    func testTheSameReplyIsKeptWhileTheLensIsStillOff() async {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        sayLensLine(h)
        h.server(.responseCreated(responseId: "resp_vad"))
        h.server(.outputTranscriptDelta(responseId: "resp_vad", delta: "Lens is off for now; I'll keep talking. "))
        XCTAssertTrue(h.cancels.isEmpty)
        XCTAssertTrue(h.records("stale_line_repeat").isEmpty)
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
        XCTAssertTrue(h.cancels.isEmpty, "the line itself is on script")
    }
}
