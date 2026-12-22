// Build A lens state (package L): the voice memo REC frame and its precedence, A15 cards until the
// topic changes, the Last card (Again) rail, the Record button, and A5 (the task line while speaking).

import XCTest

final class LensBuildAStateTests: XCTestCase {
    private func snapshot(_ voice: VoiceState, now: Double = 100) -> LensStateSnapshot {
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = voice
        s.now = now
        return s
    }

    private var card: LensFrame { LensFrames.answer(id: "c_1", hero: "Rain from 3 pm") }

    // MARK: Voice memo REC frame

    func testRecFrameOnRailOnlyState() {
        var s = snapshot(.listening)
        s.voice.memo = MemoLensState(since: 37)
        let f = LensFrameDeriver.frame(for: s)
        XCTAssertEqual(f?.id, "state:recording")
        XCTAssertEqual(f?.rail, LensFrames.recordingRail)
        XCTAssertEqual(f?.note?.text, "\u{25CF} REC 1:03", "Patch A1: the rail-only REC frame moves in 1 s steps")
        XCTAssertEqual(f?.note?.channel, .degraded, "the height fit never drops the REC note")
    }

    func testRecFrameKeepsTheCardPlate() {
        var s = snapshot(.paused(.userPinch))
        s.card = LensCardSlot(card: card, sentAt: 90, pinned: false)
        s.voice.memo = MemoLensState(since: 95)
        let f = LensFrameDeriver.frame(for: s)
        XCTAssertEqual(f?.id, "c_1")
        XCTAssertNotNil(f?.content)
        XCTAssertEqual(f?.rail?.word, .recording)
        XCTAssertEqual(f?.rail?.primary, .stop)
        XCTAssertEqual(f?.note?.text, "\u{25CF} REC 0:05")
    }

    func testFaultsOutrankTheMemo() {
        var s = snapshot(.offline)
        s.voice.memo = MemoLensState(since: 90)
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.id, "problem:offline")
        // Review fix: a memo keeps recording through a reconnect, so the lens keeps REC and its Stop.
        s.voice.voice = .reconnecting(attempt: 1, of: 3)
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.rail, LensFrames.recordingRail)
        s.voice.memo = nil
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.rail?.word, .reconnecting)
    }

    func testMemoOutranksLookingAndBanner() {
        var s = snapshot(.looking(topic: "sign"))
        s.voice.memo = MemoLensState(since: 90)
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.rail?.word, .recording)
        var b = snapshot(.listening)
        b.workSlotEnabled = true
        b.work = LensWorkSlot(taskId: "q", lane: .search, topic: "x", since: 0, bannerShown: true)
        b.voice.memo = MemoLensState(since: 90)
        let f = LensFrameDeriver.frame(for: b)
        XCTAssertEqual(f?.rail?.word, .recording)
        XCTAssertNotNil(f?.content, "the banner keeps its plate under the REC rail")
    }

    func testRecNoteSteps() {
        XCTAssertEqual(LensFrames.recNoteText(elapsed: 0, dot: true), "\u{25CF} REC 0:00")
        // Patch A1: 1 s steps by default; 5 s steps over a card plate.
        XCTAssertEqual(LensFrames.recNoteText(elapsed: 4.9, dot: false), "REC 0:04")
        XCTAssertEqual(LensFrames.recNoteText(elapsed: 5, dot: false), "REC 0:05")
        XCTAssertEqual(LensFrames.recNoteText(elapsed: 4.9, dot: false, step: LensTiming.recNoteStepOverCard), "REC 0:00")
        XCTAssertEqual(LensFrames.recNoteText(elapsed: 1804, dot: false), "REC 30:04")
        XCTAssertEqual(LensFrames.recNoteText(elapsed: 1804, dot: false, step: LensTiming.recNoteStepOverCard), "REC 30:00")
    }

    func testRecordingStartAndStopAreMicTruth() {
        var s = snapshot(.listening)
        let before = LensFrameDeriver.frame(for: s)!
        s.voice.memo = MemoLensState(since: 99)
        let during = LensFrameDeriver.frame(for: s)!
        XCTAssertEqual(LensChange.classify(from: before, to: during, asterAudio: false), .micTruth)
        XCTAssertEqual(LensChange.classify(from: during, to: before, asterAudio: false), .micTruth)
        XCTAssertLessThanOrEqual(StateWord.recording.text.count, LensBudget.stateWord)
    }

    // MARK: Record button

    func testRecordIsTheSecondaryOfMicOffTalkOnly() {
        var s = snapshot(.paused(.userPinch))
        s.recordOffered = true
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.rail, LensFrames.pausedRecordRail)
        s.recordOffered = false
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.rail, LensFrames.pausedRail)
        var listening = snapshot(.listening)
        listening.recordOffered = true
        XCTAssertNotEqual(LensFrameDeriver.frame(for: listening)?.rail?.secondary, .record, "nowhere else")
        var speaking = snapshot(.paused(.userPinch))
        speaking.recordOffered = true
        speaking.voice.speakingWithMicClosed = true
        XCTAssertEqual(LensFrameDeriver.frame(for: speaking)?.rail, LensFrames.micOffStopRail, "T4 wins")
    }

    // MARK: A15

    func testCardsStayUntilTopicChangeOr60s() {
        let slot = LensCardSlot(card: card, sentAt: 10, pinned: false)
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: slot, speechEndedAt: 12, words: 3, scale: .standard,
                                                     untilTopicChange: true), 70)
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: slot, speechEndedAt: 12, words: 3, scale: .standard,
                                                     untilTopicChange: false), 17, "the old TTL")
        let offer = LensCardSlot(card: LensFrames.memoryOffer(id: "m", fact: "x"), sentAt: 10, pinned: false)
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: offer, speechEndedAt: 12, words: 3, scale: .standard,
                                                     untilTopicChange: true), 20, "memory cards keep their clocks")
        let pinned = LensCardSlot(card: card, sentAt: 10, pinned: true)
        XCTAssertNil(LensFrameDeriver.cardDeadline(slot: pinned, speechEndedAt: 12, words: 3, scale: .standard,
                                                   untilTopicChange: true))
    }

    func testListeningRailOffersAgainWhileALastCardCanComeBack() {
        var s = snapshot(.listening)
        s.voice.quietToggle = true
        s.cardsUntilTopicChange = true
        s.lastCardClearedAt = 90
        let f = LensFrameDeriver.frame(for: s)
        XCTAssertEqual(f?.rail?.secondary, .lastCard)
        XCTAssertEqual(f?.rail?.secondary?.label, "Again")
        s.lastCardClearedAt = nil
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.rail?.secondary, .goQuiet)
    }

    // MARK: A5

    func testTaskLineSurvivesSpeaking() {
        var s = snapshot(.speaking)
        s.voice.taskStatus = TaskStatusLine(id: "r1", kind: .research, phase: .running, topic: "flights", startedAt: 90)
        let f = LensFrameDeriver.frame(for: s)
        XCTAssertEqual(f?.note?.channel, .status)
        XCTAssertNotNil(f?.note)
        s.voice.halfDuplex = true
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.note, LensFrames.pinchToStopNote, "the T4 cue keeps priority")
    }
}
