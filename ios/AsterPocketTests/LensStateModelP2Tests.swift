// P2's own tests for the pure lens state model (Glasses/Logic/LensStateModel.swift), beyond
// P6's spec suite (SpecLensStateModelTests.swift): card rails under each voice state, dwell
// for app-owned cards, the send-queue rules and the stateful parts of the wear policy.
//
// Times are plain seconds. Nothing here says anything about what the glasses actually do:
// every timing it checks is a provisional [HW Hn] constant.

import XCTest

final class LensDeriverCardRailP2Tests: XCTestCase {
    private func snapshot(_ voice: VoiceState, card: LensCardSlot?, now: Double = 100,
                          configure: (inout LensStateSnapshot) -> Void = { _ in }) -> LensStateSnapshot {
        var s = LensStateSnapshot()
        s.voice.voice = voice
        s.availability = .available
        s.card = card
        s.now = now
        configure(&s)
        return s
    }

    private func slot(_ content: LensContent, pinned: Bool = false, rail: LensRail? = nil) -> LensCardSlot {
        LensCardSlot(card: LensFrame(id: "c_x", cls: .content, content: content, note: nil,
                                     rail: LensRail(.listening, primary: .done)),
                     sentAt: 90, pinned: pinned, restingRail: rail)
    }

    private let answer = LensContent.answer(hero: "Rain from 3 pm", lines: [], provenance: nil)

    func testSpeakingOverATwoButtonCardShowsStopOnly() throws {
        let offer = slot(.memory(header: .offer, fact: "Sam's flat is 4B", meta: nil))
        let f = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.speaking, card: offer)))
        XCTAssertEqual(f.rail, LensRail(.speaking, primary: .stop), "T4: one button, Stop")
        XCTAssertEqual(f.cls, .micTruth)
        XCTAssertNotNil(f.content, "the card survives speech")
    }

    func testOfferCardFocusesNotNowWhenSpeechEnds() throws {
        let offer = slot(.memory(header: .offer, fact: "Sam's flat is 4B", meta: nil))
        let f = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.listening, card: offer)))
        XCTAssertEqual(f.rail?.primary, .notNow, "a stray pinch never saves (T6)")
        XCTAssertEqual(f.rail?.secondary, .save)
    }

    func testResultDeliveredWhileMicClosedSitsUnderMicOffTalk() throws {
        let f = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.standby, card: slot(answer))))
        XCTAssertEqual(f.rail?.word, .micOff, "T2: the word tells the truth over a card")
        XCTAssertEqual(f.rail?.primary, .talk, "§5.10 Mic off · [Talk]")
        XCTAssertNotNil(f.content)
    }

    func testPinnedCardKeepsItsOwnPrimaryUnderMicOff() throws {
        let checklist = slot(.checklist(current: "Rail card", next: "Umbrella", done: 2, total: 5), pinned: true)
        let f = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.paused(.userPinch), card: checklist)))
        XCTAssertEqual(f.rail?.word, .micOff)
        XCTAssertEqual(f.rail?.primary, .gotIt, "§9.1: Got it still works by pinch")
        XCTAssertEqual(f.rail?.secondary, .endList)
    }

    func testThinkingShowsStopOverAOneButtonCardOnly() throws {
        // Patch M2 V10 (audit-lens-ui L5b) amends §4.1: the rail is fixed for a card's life, so Thinking no longer
        // repaints a 1-button card either; the card keeps its Listening rail (mic truth is the same: open).
        let one = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.thinking, card: slot(answer)) { $0.voice.addressedTurn = true }))
        XCTAssertEqual(one.rail?.word, .listening)
        XCTAssertEqual(one.rail?.primary, .done)
        XCTAssertEqual(one.cls, .micTruth)
        XCTAssertEqual(one.content, answer, "the card is kept")
        let twoRail = LensRail(.listening, primary: .done, secondary: .sources)
        let two = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.thinking, card: slot(answer, rail: twoRail)) {
            $0.voice.addressedTurn = true
        }))
        XCTAssertEqual(two.rail?.word, .listening)
        XCTAssertEqual(two.rail?.primary, .done)
        let quiet = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.thinking, card: slot(answer))))
        XCTAssertEqual(quiet.rail?.word, .listening, "side talk never shows Thinking")
    }

    func testStopIsThePrimaryWhenAsterSpeaksWithTheMicClosed() throws {
        let card = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.paused(.userPinch), card: slot(answer)) {
            $0.voice.speakingWithMicClosed = true
        }))
        XCTAssertEqual(card.rail?.word, .micOff, "T2: the word stays Mic off")
        XCTAssertEqual(card.rail?.primary, .stop, "T4: one pinch stops Aster")
        let bare = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.standby, card: nil) { $0.voice.speakingWithMicClosed = true }))
        XCTAssertEqual(bare.rail?.word, .micOff)
        XCTAssertEqual(bare.rail?.primary, .stop)
        let drained = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.standby, card: nil)))
        XCTAssertEqual(drained.rail?.primary, .talk, "Talk comes back when playout drains")
    }

    func testHalfDuplexHintWinsOverTheCaptionAndSurvivesTheFit() throws {
        let f = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.speaking, card: slot(answer)) {
            $0.voice.halfDuplex = true
            $0.voice.caption = "it will rain from three"
        }))
        XCTAssertEqual(f.note, LensFrames.pinchToStopNote)
        XCTAssertEqual(LensFrames.pinchToStopNote.channel, .degraded)
        // A tall card: the fit drops what it must, never the half-duplex hint.
        let tall = LensFrames.card(id: "c_t", .answer(hero: "A long answer hero that wraps", lines: [
            "First support line that is long enough to wrap", "Second support line that is also long"],
                                                     provenance: .sources("bbc.co.uk", more: 1)),
                                   rail: LensFrames.speakingRail, note: LensFrames.pinchToStopNote, lift: 48)
        XCTAssertEqual(HeightEstimator.fit(tall).frame.note, LensFrames.pinchToStopNote)
    }

    func testFaultStatesOwnTheLensEvenOverACard() throws {
        let offline = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.offline, card: slot(answer))))
        XCTAssertEqual(offline.rail?.primary, .tryAgain)
        XCTAssertEqual(offline.cls, .micTruth)
        if case .problem = offline.content {} else { XCTFail("offline shows the problem frame") }
        let micLost = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.paused(.micLost), card: slot(answer))))
        XCTAssertEqual(micLost.rail?.primary, .retryMic, "§5.11 degraded: Retry mic")
        XCTAssertEqual(micLost.rail?.word, .micOff)
        let reconnecting = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.reconnecting(attempt: 1, of: 3), card: slot(answer))))
        XCTAssertNil(reconnecting.content)
    }

    func testAppRailOverridesTheCatalogueAndSourcesNeedProvenance() throws {
        let custom = slot(answer, rail: LensRail(.listening, primary: .done, secondary: .undo))
        XCTAssertEqual(try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.listening, card: custom))).rail?.secondary, .undo)
        let sourced = slot(.answer(hero: "Rain from 3 pm", lines: [], provenance: .sources("metoffice.gov.uk", more: 1)))
        XCTAssertEqual(try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.listening, card: sourced))).rail?.secondary, .sources)
        XCTAssertNil(try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.listening, card: slot(answer)))).rail?.secondary)
    }

    func testChipExpiresAfterThreeSecondsAndCaptionsOnlyWhileSpeaking() throws {
        let fresh = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.listening, card: nil, now: 101) {
            $0.voice.resumedTopic = "Trains"; $0.chipUntil = 103
        }))
        XCTAssertEqual(fresh.note?.channel, .chip)
        let expired = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.listening, card: nil, now: 103) {
            $0.voice.resumedTopic = "Trains"; $0.chipUntil = 103
        }))
        XCTAssertNil(expired.note)
        XCTAssertTrue(LensFrameDeriver.isCosmeticChange(from: fresh, to: expired), "chip expiry is cosmetic (§3.3)")

        let captioned = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.speaking, card: nil) { $0.voice.caption = "It'll rain" }))
        XCTAssertEqual(captioned.note?.channel, .caption)
        XCTAssertEqual(captioned.rail?.buttonCount, 1, "captions only under a one-button rail (§12)")
    }

    func testMicTruthChangesAreNeverCosmetic() throws {
        let listening = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.listening, card: nil)))
        let paused = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.paused(.userPinch), card: nil)))
        XCTAssertFalse(LensFrameDeriver.isCosmeticChange(from: listening, to: paused))
    }
}

final class LensDwellP2Tests: XCTestCase {
    private func slot(_ content: LensContent, sentAt: Double = 100, fixed: Double? = nil, pinned: Bool = false) -> LensCardSlot {
        LensCardSlot(card: LensFrame(id: "c", cls: .content, content: content, note: nil, rail: nil),
                     sentAt: sentAt, pinned: pinned, fixedDeadline: fixed)
    }

    func testOfferClearsAfterTenSecondsOfSilence() {
        let d = LensFrameDeriver.cardDeadline(slot: slot(.memory(header: .offer, fact: "x", meta: nil)),
                                              speechEndedAt: 103, words: 3, scale: .standard)
        XCTAssertEqual(d, 110)
    }

    func testSavedAndForgottenFollowTheUndoWindow() {
        let saved = slot(.memory(header: .saved, fact: "x", meta: "Undo for 15 s"))
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: saved, speechEndedAt: nil, words: 3, scale: .standard, undo: .s15), 115)
        let forgotten = slot(.memory(header: .forgotten, fact: "x", meta: nil))
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: forgotten, speechEndedAt: nil, words: 3, scale: .standard), 108)
    }

    func testFixedDeadlineAndWorkingCard() {
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: slot(.answer(hero: "All 5 done", lines: [], provenance: nil), fixed: 104),
                                                     speechEndedAt: nil, words: 3, scale: .standard), 104)
        XCTAssertNil(LensFrameDeriver.cardDeadline(slot: slot(.working(text: "Checking")), speechEndedAt: 101, words: 2,
                                                   scale: .standard), "the working card lives while the work does")
    }

    func testStillSpeakingMeansTheNineteenSecondBound() {
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: slot(.answer(hero: "x", lines: [], provenance: nil)),
                                                     speechEndedAt: nil, words: 3, scale: .standard), 119)
    }

    func testSpeechThatEndedBeforeTheSendCountsFromTheSend() {
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: slot(.answer(hero: "x", lines: [], provenance: nil)),
                                                     speechEndedAt: 90, words: 2, scale: .standard), 105)
    }

    func testPinnedPositionLifetimes() {
        let checklist = slot(.checklist(current: "a", next: nil, done: 0, total: 3), pinned: true)
        XCTAssertEqual(LensFrameDeriver.pinnedDeadline(slot: checklist, lastInputAt: 200), 2000)
        let list = slot(.list(topic: "Shopping", page: "1 / 2", items: ["Milk"]), pinned: true)
        XCTAssertEqual(LensFrameDeriver.pinnedDeadline(slot: list, lastInputAt: 200), 320)
        XCTAssertNil(LensFrameDeriver.pinnedDeadline(slot: slot(.answer(hero: "x", lines: [], provenance: nil)), lastInputAt: 0))
    }

    func testWordCountIgnoresTheRail() {
        XCTAssertEqual(LensFrameDeriver.wordCount(.answer(hero: "Rain from 3 pm", lines: ["Dry until then"], provenance: nil)), 7)
        XCTAssertEqual(LensFrameDeriver.wordCount(nil), 0)
    }
}

final class LensSendQueueP2Tests: XCTestCase {
    private let micOff = LensFrame(id: "state:micOff", cls: .micTruth, content: nil, note: nil, rail: LensRail(.micOff, primary: .talk))
    private let thinking = LensFrame(id: "state:thinking", cls: .cosmetic, content: nil, note: nil, rail: LensRail(.thinking, primary: .stop))

    func testCosmeticNeverDisplacesAWaitingTruthFrame() {
        XCTAssertFalse(LensSendPolicy.mayReplaceWaiting(micOff, with: thinking))
        XCTAssertTrue(LensSendPolicy.mayReplaceWaiting(thinking, with: micOff))
        XCTAssertTrue(LensSendPolicy.mayReplaceWaiting(thinking, with: thinking))
    }

    func testMergeWindowCountsFromTheRequest() {
        XCTAssertEqual(LensSendPolicy.delay(for: thinking, lastSendAt: nil, now: 10.2, requestedAt: 10), 0.1, accuracy: 1e-9)
        XCTAssertEqual(LensSendPolicy.delay(for: thinking, lastSendAt: nil, now: 11, requestedAt: 10), 0)
    }

    func testKeepAliveAndCards() {
        XCTAssertTrue(LensSendPolicy.keepAliveCardAllowed(slot: nil, lastInputAt: nil, now: 0))
        let card = LensFrame(id: "c", cls: .content, content: .answer(hero: "x", lines: [], provenance: nil), note: nil, rail: nil)
        XCTAssertFalse(LensSendPolicy.keepAliveCardAllowed(slot: LensCardSlot(card: card, sentAt: 0, pinned: false),
                                                           lastInputAt: 0, now: 1), "a normal card is left to its TTL")
        let pinned = LensCardSlot(card: card, sentAt: 0, pinned: true)
        XCTAssertTrue(LensSendPolicy.keepAliveCardAllowed(slot: pinned, lastInputAt: 0, now: 120))
        XCTAssertFalse(LensSendPolicy.keepAliveCardAllowed(slot: pinned, lastInputAt: 0, now: 121), "pinned: at most 2 min")
        XCTAssertTrue(LensSendPolicy.keepAliveAllowed(settingOn: true, h4Passed: true, micOpen: true, batteryPercent: nil))
    }
}

final class WearPolicyP2Tests: XCTestCase {
    func testFoldThenStoppedEndsOnce() {
        var p = WearPolicy()
        XCTAssertEqual(p.wearChanged(don: "donned", hinge: "closed", conversationLive: true, now: 10), [.endConversation(.folded)])
        XCTAssertEqual(p.sessionStopped(.folded, conversationLive: true, usesDATSpeech: false, now: 10.5), [],
                       "one event, one end")
    }

    func testStoppedWithClosedHingeIsAFold() {
        var p = WearPolicy()
        _ = p.wearChanged(don: "donned", hinge: "closed", conversationLive: false, now: 0)
        let kind = WearPolicy.classifyUnrequestedStop(hinge: p.hinge, link: "connected", don: p.don, errorCaseWithin200ms: nil)
        XCTAssertEqual(kind, .folded)
        XCTAssertEqual(p.sessionStopped(kind, conversationLive: true, usesDATSpeech: false, now: 100), [.endConversation(.folded)])
    }

    func testStartedWithoutAPauseShowsNothing() {
        var p = WearPolicy()
        XCTAssertEqual(p.sessionStateChanged("started", conversationLive: true, now: 0), [])
        XCTAssertEqual(p.sessionStateChanged("paused", conversationLive: false, now: 1), [], "no conversation, nothing to pause")
        XCTAssertEqual(p.sessionStateChanged("started", conversationLive: false, now: 2), [])
    }

    func testThermalTransitions() {
        var p = WearPolicy()
        XCTAssertEqual(p.thermalChanged("moderate", conversationLive: true, now: 0), [])
        XCTAssertEqual(p.thermalChanged("severe", conversationLive: true, now: 1), [.lensLost(.thermal)], "voice continues")
        let critical = p.thermalChanged("critical", conversationLive: true, now: 2)
        // The ending line is emitted before the end, so it can be spoken before teardown.
        XCTAssertEqual(critical.last, .endConversation(.thermal))
        let noticeIndex = critical.firstIndex(of: .notice(WearPolicy.thermalNotice))
        let endIndex = critical.firstIndex(of: .endConversation(.thermal))
        XCTAssertNotNil(noticeIndex)
        XCTAssertLessThan(noticeIndex ?? 99, endIndex ?? -1)
        XCTAssertEqual(p.thermalChanged("severe", conversationLive: false, now: 3), [], "still lost while cooling")
        XCTAssertEqual(p.thermalChanged("light", conversationLive: false, now: 4), [.lensRestored])
    }

    func testBatteryLowOncePerWear() {
        var p = WearPolicy()
        XCTAssertEqual(p.batteryChanged(40), [])
        XCTAssertEqual(p.batteryChanged(15), [.batteryLow(percent: 15)])
        XCTAssertEqual(p.batteryChanged(12), [])
        XCTAssertEqual(p.batteryChanged(nil), [])
        _ = p.wearChanged(don: "doffed", hinge: "open", conversationLive: false, now: 0)
        _ = p.wearChanged(don: "donned", hinge: "open", conversationLive: false, now: 1)
        XCTAssertEqual(p.batteryChanged(14), [.batteryLow(percent: 14)], "a new wear re-arms it")
    }

    func testNoticesAreOncePerWearAndEndsOnlyWhenLive() {
        var p = WearPolicy()
        let first = p.deviceError("dwaUnavailable", conversationLive: true, now: 0)
        XCTAssertEqual(first.first, .lensLost(.lensOff))
        XCTAssertEqual(first.count, 2, "lens lost + one banner")
        XCTAssertEqual(p.deviceError("dwaUnavailable", conversationLive: true, now: 1), [.lensLost(.lensOff)])
        XCTAssertEqual(p.eligibilityNil().count, 1)
        XCTAssertEqual(p.eligibilityNil(), [], "Open Meta AI is said once per wear")

        var q = WearPolicy()
        XCTAssertEqual(q.deviceError("batteryCritical", conversationLive: false, now: 0).contains(.endConversation(.battery)), false)
        var r = WearPolicy()
        let battery = r.deviceError("batteryCritical", conversationLive: true, now: 0)
        XCTAssertEqual(battery.last, .endConversation(.battery), "the battery line comes before the end")
        XCTAssertEqual(battery.count, 2)
        XCTAssertTrue(q.deviceError("sessionAlreadyExists", conversationLive: true, now: 0).isEmpty, "Diagnostics only")
    }

    func testDoffWithoutConversationNeedsNoTicks() {
        var p = WearPolicy()
        _ = p.wearChanged(don: "doffed", hinge: "open", conversationLive: false, now: 0)
        XCTAssertFalse(p.needsTicks)
        _ = p.wearChanged(don: "donned", hinge: "open", conversationLive: true, now: 1)
        _ = p.wearChanged(don: "doffed", hinge: "open", conversationLive: true, now: 2)
        XCTAssertTrue(p.needsTicks)
    }
}
