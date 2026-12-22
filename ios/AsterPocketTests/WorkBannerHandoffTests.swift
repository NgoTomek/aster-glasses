// STABILITY_SPEC §3 and §9 "WorkBannerHandoffTests", lens half (package L): the work slot, its
// rails, Hide, the atomic install and `expectSpeech`, through the pure deriver and the governor.
// The producer half (ToolRouter: when the slot starts, hands off and ends) is package Q's.

import XCTest

final class WorkBannerHandoffTests: XCTestCase {
    private func snapshot(_ voice: VoiceState, work: LensWorkSlot? = LensWorkSlot(taskId: "q1", lane: .search, topic: "train times", since: 0),
                          now: Double = 1) -> LensStateSnapshot {
        var s = LensStateSnapshot()
        s.availability = .available
        s.workSlotEnabled = true
        s.voice.voice = voice
        s.voice.addressedTurn = true
        s.work = work
        s.now = now
        return s
    }

    private func fact(_ id: String = "a_1") -> LensFrame {
        LensFrames.card(id: id, .fact(value: "£32", label: "Leeds, 07:40", provenance: nil, image: nil),
                        rail: LensRail(.listening, primary: .done))
    }

    func testBannerShowsAfter700ms() {
        XCTAssertNotEqual(LensFrameDeriver.frame(for: snapshot(.listening, now: 0.5))?.id, LensFrames.workingCardId)
        let f = LensFrameDeriver.frame(for: snapshot(.listening, now: 0.7))
        XCTAssertEqual(f?.id, LensFrames.workingCardId)
        // Patch M4 (visuals-m4 SPEC §5): the tool verb, never "Checking <query>".
        if case .working(let text)? = f?.content { XCTAssertTrue(text.hasPrefix("Searching")) } else { XCTFail() }
        XCTAssertEqual(f?.rail, LensFrames.workingRail)
    }

    func testBannerWaitsForPreambleHold() {
        // Aster's preamble is still playing (held Speaking): the banner waits for the hold to end.
        let during = LensFrameDeriver.frame(for: snapshot(.speaking, now: 1))
        XCTAssertEqual(during?.id, "state:speaking")
        let after = LensFrameDeriver.frame(for: snapshot(.listening, now: 1.3))
        XCTAssertEqual(after?.id, LensFrames.workingCardId)
    }

    func testBannerSurvivesSpeakingAndHearingDuringResearch() {
        var work = LensWorkSlot(taskId: "r1", lane: .research, topic: "flights", since: 0)
        work.bannerShown = true
        for (voice, word) in [(VoiceState.speaking, StateWord.speaking), (.hearing, .working), (.thinking, .working),
                              (.listening, .working)] {
            let f = LensFrameDeriver.frame(for: snapshot(voice, work: work, now: 12))
            XCTAssertEqual(f?.id, LensFrames.workingCardId, "\(voice): the banner stays")
            XCTAssertEqual(f?.rail?.word, word)
        }
        // Past the old 10 s hand-back the banner is still there (research lane).
        XCTAssertEqual(LensFrameDeriver.frame(for: snapshot(.listening, work: work, now: 40))?.id, LensFrames.workingCardId)
    }

    func testBannerRailSaysMicOffWhenMicClosed() {
        var work = LensWorkSlot(taskId: "q1", lane: .search, topic: "trains", since: 0)
        work.bannerShown = true
        let open = LensFrameDeriver.frame(for: snapshot(.listening, work: work))!
        let closed = LensFrameDeriver.frame(for: snapshot(.paused(.userPinch), work: work))!
        XCTAssertEqual(closed.rail, LensFrames.bannerMicOffRail)
        XCTAssertEqual(closed.rail?.word, .micOff, "T2: never Working over a closed mic")
        XCTAssertEqual(LensChange.classify(from: open, to: closed, asterAudio: false), .micTruth)
        var s = snapshot(.paused(.userPinch), work: work)
        s.voice.speakingWithMicClosed = true
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.rail, LensFrames.micOffStopRail, "T4")
    }

    func testHideIsStickyForTheTask() {
        var work = LensWorkSlot(taskId: "q1", lane: .search, topic: "trains", since: 0)
        work.bannerShown = true
        work.hidden = true
        let hidden = LensFrameDeriver.frame(for: snapshot(.listening, work: work))
        XCTAssertNil(hidden?.content)
        XCTAssertEqual(hidden?.rail, LensFrames.workingRail)
        XCTAssertEqual(LensFrameDeriver.frame(for: snapshot(.speaking, work: work))?.id, "state:speaking")
        XCTAssertNil(LensFrameDeriver.frame(for: snapshot(.listening, work: work))?.content, "still hidden after Aster spoke")
        let next = LensWorkSlot(taskId: "q2", lane: .search, topic: "weather", since: 0)
        XCTAssertEqual(LensFrameDeriver.frame(for: snapshot(.listening, work: next))?.id, LensFrames.workingCardId, "a new task shows")
    }

    func testModelCardForOtherTurnCoversBannerThenBannerReturns() {
        var work = LensWorkSlot(taskId: "q1", lane: .search, topic: "trains", since: 0)
        work.bannerShown = true
        var s = snapshot(.listening, work: work)
        s.card = LensCardSlot(card: fact("c_9"), sentAt: 0, pinned: false)
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.id, "c_9")
        s.card = nil
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.id, LensFrames.workingCardId)
    }

    func testQuickResultReplacesBannerWithCardInOneSend() {
        // Atomic install: the slot ends and the card is installed before one derive. The governor
        // sees banner -> card (content): one send, no state frame in between.
        var work = LensWorkSlot(taskId: "q1", lane: .search, topic: "trains", since: 0)
        work.bannerShown = true
        var s = snapshot(.listening, work: work, now: 4)
        let banner = LensFrameDeriver.frame(for: s)!
        s.work = nil
        var slot = LensCardSlot(card: fact(), sentAt: 4, pinned: false)
        slot.expectSpeechUntil = 7
        s.card = slot
        let card = LensFrameDeriver.frame(for: s)!
        XCTAssertEqual(card.id, "a_1")
        XCTAssertEqual(card.rail, LensFrames.speakingRail, "expectSpeech: Stop is the primary from the start (T4)")
        var g = LensRepaintGovernor()
        g.noteSent(at: 3.9)
        XCTAssertEqual(g.decide(next: card, shown: banner, inFlight: nil, waiting: nil, asterAudio: false, holdReleased: false,
                                explicitResend: false, now: 4), .sendNow(.content))
        // Audio starts: the frame is identical (same speaking note), nothing is sent.
        s.voice.voice = .speaking
        let atAudio = LensFrameDeriver.frame(for: s)!
        XCTAssertEqual(g.decide(next: atAudio, shown: card, inFlight: nil, waiting: nil, asterAudio: true, holdReleased: false,
                                explicitResend: false, now: 4.8), .skip("identical_onscreen"))
    }

    func testExpectSpeechFallsBackToRestingRail() {
        var s = snapshot(.listening, work: nil, now: 8)
        var slot = LensCardSlot(card: fact(), sentAt: 4, pinned: false)
        slot.expectSpeechUntil = 7
        s.card = slot
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.rail, LensRail(.listening, primary: .done), "no audio by the deadline")
        s.now = 5
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.rail, LensFrames.speakingRail)
    }

    func testMemoryOfferNeverUsesExpectSpeech() {
        // Only app result / fallback cards set expectSpeech; an offer's rail is Not now (T6).
        var s = snapshot(.listening, work: nil, now: 1)
        s.card = LensCardSlot(card: LensFrames.memoryOffer(id: "m_1", fact: "Sam is 4B"), sentAt: 0, pinned: false)
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.rail?.primary, .notNow)
    }

    func testNoCardEndsBannerAtSpeakingStart() {
        // endWork at the start of the answer's audio: the banner is replaced by Speaking · Stop directly.
        var work = LensWorkSlot(taskId: "q1", lane: .search, topic: "trains", since: 0)
        work.bannerShown = true
        let banner = LensFrameDeriver.frame(for: snapshot(.speaking, work: work))!
        XCTAssertEqual(banner.id, LensFrames.workingCardId)
        let after = LensFrameDeriver.frame(for: snapshot(.speaking, work: nil))!
        XCTAssertEqual(after.rail, LensFrames.speakingRail)
        XCTAssertEqual(LensChange.classify(from: banner, to: after, asterAudio: true), .content)
    }

    func testSearchDoneNoteNotShownWhenCardInstalled() {
        var s = snapshot(.listening, work: nil, now: 5)
        s.voice.taskStatus = TaskStatusLine(id: "q1", kind: .search, phase: .done, topic: "trains", startedAt: 0, endedAt: 4.5)
        s.cardDeliveredTaskIds = ["q1"]
        XCTAssertNil(LensFrameDeriver.frame(for: s)?.note, "the card was the outcome")
        s.voice.taskStatus = TaskStatusLine(id: "q1", kind: .search, phase: .failed(retryable: true), topic: "trains",
                                            startedAt: 0, endedAt: 4.5)
        XCTAssertNotNil(LensFrameDeriver.frame(for: s)?.note, "a failure still says so")
    }

    func testVoiceWorkingNoLongerDrawsTheBannerWithWorkSlot() {
        let f = LensFrameDeriver.frame(for: snapshot(.working(topic: "trains"), work: nil))
        XCTAssertNil(f?.content)
        XCTAssertEqual(f?.rail?.word, .listening)
        var old = snapshot(.working(topic: "trains"), work: nil)
        old.workSlotEnabled = false
        XCTAssertEqual(LensFrameDeriver.frame(for: old)?.id, LensFrames.workingCardId, "flagWorkSlot off: the old frame")
    }

    func testFailureCardReplacesBannerDirectly() {
        var work = LensWorkSlot(taskId: "q1", lane: .search, topic: "trains", since: 0)
        work.bannerShown = true
        var s = snapshot(.listening, work: work, now: 13)
        let banner = LensFrameDeriver.frame(for: s)!
        s.work = nil
        let problem = LensFrames.searchTimedOut()
        s.card = LensCardSlot(card: LensFrames.card(id: "p_1", problem.content!, rail: problem.rail!), sentAt: 13, pinned: false)
        let next = LensFrameDeriver.frame(for: s)!
        XCTAssertEqual(next.id, "p_1")
        XCTAssertEqual(LensChange.classify(from: banner, to: next, asterAudio: false), .content)
    }
}
