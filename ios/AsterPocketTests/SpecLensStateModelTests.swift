// Spec-driven tests for the P2 lens state model (LENS_EXPERIENCE.md §3.3, §4.1, §4.2,
// §4.4, §9.1-§9.3). Owner: P6.
//
// Written from the spec; failures against P2 stubs are expected until P2 lands. Times are
// plain seconds. Nothing here says anything about what the glasses actually do [HW].

import XCTest

final class SpecLensFrameDeriverTests: XCTestCase {
    private func snapshot(_ voice: VoiceState, availability: LensAvailability = .available,
                          card: LensCardSlot? = nil, now: Double = 100,
                          configure: (inout LensStateSnapshot) -> Void = { _ in }) -> LensStateSnapshot {
        var s = LensStateSnapshot()
        s.voice.voice = voice
        s.availability = availability
        s.card = card
        s.now = now
        configure(&s)
        return s
    }

    private func frame(_ s: LensStateSnapshot, file: StaticString = #filePath, line: UInt = #line) -> LensFrame? {
        LensFrameDeriver.frame(for: s)
    }

    private let answerCard = LensFrame(id: "c_1", cls: .content,
                                       content: .answer(hero: "Rain from 3 pm", lines: ["Dry until then"], provenance: nil),
                                       note: nil, rail: LensRail(.speaking, primary: .stop))

    private func slot(sentAt: Double = 95, pinned: Bool = false) -> LensCardSlot {
        LensCardSlot(card: answerCard, sentAt: sentAt, pinned: pinned)
    }

    func testNothingIsSentWithoutAVoiceSessionOrWhenTheLensIsNotOurs() {
        XCTAssertNil(frame(snapshot(.off)), "OFF: black")
        XCTAssertNil(frame(snapshot(.ended(.userPhone))), "ENDED: cleared")
        for availability in [LensAvailability.dismissed, .hidden, .lost(.thermal), .idle, .starting] {
            XCTAssertNil(frame(snapshot(.listening, availability: availability)), "\(availability)")
        }
    }

    func testListeningRailAndRouteNote() throws {
        let f = try XCTUnwrap(frame(snapshot(.listening)))
        XCTAssertEqual(f.rail?.word, .listening)
        XCTAssertEqual(f.rail?.primary, .pause)
        XCTAssertNil(f.rail?.secondary)
        XCTAssertEqual(f.cls, .micTruth)
        XCTAssertTrue(f.railOnly)
        XCTAssertNil(f.note)
        let routed = try XCTUnwrap(frame(snapshot(.listening) { $0.voice.routeQualifier = "Phone mic" }))
        XCTAssertEqual(routed.note?.text, "Phone mic")
        XCTAssertEqual(routed.note?.glyph, .iCircle)
        XCTAssertEqual(routed.note?.channel, .status)
    }

    func testSideTalkQuietKeepsListeningOnTheLens() throws {
        // Outside the follow-up window the wearer's speech does not change the lens (§4.3).
        let quietHearing = try XCTUnwrap(frame(snapshot(.hearing) { $0.voice.addressedTurn = false }))
        XCTAssertEqual(quietHearing.rail?.word, .listening)
        let quietThinking = try XCTUnwrap(frame(snapshot(.thinking) { $0.voice.addressedTurn = false }))
        XCTAssertEqual(quietThinking.rail?.word, .listening)

        let hearing = try XCTUnwrap(frame(snapshot(.hearing) { $0.voice.addressedTurn = true }))
        XCTAssertEqual(hearing.rail?.word, .hearing)
        XCTAssertEqual(hearing.rail?.primary, .pause)
        XCTAssertEqual(hearing.cls, .cosmetic)
        let thinking = try XCTUnwrap(frame(snapshot(.thinking) { $0.voice.addressedTurn = true }))
        XCTAssertEqual(thinking.rail?.word, .thinking)
        XCTAssertEqual(thinking.rail?.primary, .stop)
        XCTAssertEqual(thinking.cls, .cosmetic)
    }

    func testHearingIsNeverSentOverACard() throws {
        let f = try XCTUnwrap(frame(snapshot(.hearing, card: slot()) { $0.voice.addressedTurn = true }))
        XCTAssertNotNil(f.content, "the card stays; HEARING is sent only when no card is up")
        XCTAssertFalse(LensFrameDeriver.mayShowCosmetic(snapshot(.hearing, card: slot()) { $0.voice.addressedTurn = true }))
        XCTAssertTrue(LensFrameDeriver.mayShowCosmetic(snapshot(.hearing) { $0.voice.addressedTurn = true }))
    }

    func testSpeakingStopIsPrimaryAndHalfDuplexNote() throws {
        let f = try XCTUnwrap(frame(snapshot(.speaking)))
        XCTAssertEqual(f.rail?.word, .speaking)
        XCTAssertEqual(f.rail?.primary, .stop, "T4")
        XCTAssertNil(f.rail?.secondary)
        XCTAssertNotEqual(f.cls, .cosmetic, "SPEAKING entry is never held back")
        let hd = try XCTUnwrap(frame(snapshot(.speaking) { $0.voice.halfDuplex = true }))
        XCTAssertEqual(hd.note?.text, "Pinch to stop")
    }

    func testCardUnderTheRightRail() throws {
        let speaking = try XCTUnwrap(frame(snapshot(.speaking, card: slot())))
        XCTAssertNotNil(speaking.content, "the card is shown while Aster speaks")
        XCTAssertEqual(speaking.rail?.primary, .stop)
        let drained = try XCTUnwrap(frame(snapshot(.listening, card: slot()) { $0.voice.speechEndedAt = 99 }))
        XCTAssertNotNil(drained.content)
        XCTAssertEqual(drained.rail?.primary, .done, "Stop → Done after the player drains")
        XCTAssertEqual(drained.rail?.word, .listening)
    }

    func testPausedStandbyReconnectingOffline() throws {
        let paused = try XCTUnwrap(frame(snapshot(.paused(.userPinch))))
        XCTAssertEqual(paused.rail?.word, .micOff)
        XCTAssertEqual(paused.rail?.primary, .talk)
        XCTAssertEqual(paused.note?.text, "Paused · place kept")
        XCTAssertEqual(paused.cls, .micTruth)

        let standby = try XCTUnwrap(frame(snapshot(.standby)))
        XCTAssertEqual(standby.rail?.word, .micOff)
        XCTAssertEqual(standby.rail?.primary, .talk)
        XCTAssertNil(standby.rail?.secondary)
        let withLast = try XCTUnwrap(frame(snapshot(.standby, now: 200) { $0.lastCardClearedAt = 100 }))
        XCTAssertEqual(withLast.rail?.secondary, .lastCard, "[Last card] for 2 min after a card cleared")
        let tooLate = try XCTUnwrap(frame(snapshot(.standby, now: 221) { $0.lastCardClearedAt = 100 }))
        XCTAssertNil(tooLate.rail?.secondary)

        let reconnecting = try XCTUnwrap(frame(snapshot(.reconnecting(attempt: 2, of: 3))))
        XCTAssertEqual(reconnecting.rail?.word, .reconnecting)
        XCTAssertEqual(reconnecting.rail?.primary, .cancel)
        XCTAssertEqual(reconnecting.note?.text, "Audio stays on phone")
        XCTAssertEqual(reconnecting.cls, .micTruth)

        let offline = try XCTUnwrap(frame(snapshot(.offline)))
        XCTAssertEqual(offline.rail?.word, .offline)
        XCTAssertEqual(offline.rail?.primary, .tryAgain)
        XCTAssertEqual(offline.rail?.secondary, .done)
    }

    func testWorkingRailHidesWork() throws {
        let f = try XCTUnwrap(frame(snapshot(.working(topic: "Checking train times"))))
        XCTAssertEqual(f.rail?.word, .working)
        XCTAssertEqual(f.rail?.primary, .hide)
        XCTAssertEqual(f.rail?.secondary, .cancel)
    }

    func testChipsAndResultReady() throws {
        let resumed = try XCTUnwrap(frame(snapshot(.listening) { $0.voice.resumedTopic = "Trains to Leeds" }))
        XCTAssertTrue(resumed.note?.text.hasPrefix("Continuing") ?? false)
        let ready = try XCTUnwrap(frame(snapshot(.paused(.call)) { $0.voice.resultReadyTopic = "trains" }))
        XCTAssertTrue(ready.note?.text.hasPrefix("Result ready") ?? false, "§5.10: PAUSED note reads Result ready")
        XCTAssertEqual(ready.rail?.primary, .talk)
    }

    func testLensPositionLift() throws {
        let f = try XCTUnwrap(frame(snapshot(.listening) { $0.lensPosition = .middle }))
        XCTAssertEqual(f.lift, 48)
    }

    func testCardsOffStillSendsTheRail() throws {
        let f = try XCTUnwrap(frame(snapshot(.listening, availability: .cardsOff, card: slot())))
        XCTAssertNil(f.content, "Show cards: Off sends rail frames only")
        XCTAssertEqual(f.rail?.word, .listening)
    }
}

final class SpecCardDeadlineTests: XCTestCase {
    private let card = LensFrame(id: "c", cls: .content, content: .answer(hero: "x", lines: [], provenance: nil),
                                 note: nil, rail: LensRail(.listening, primary: .done))

    private func deadline(sentAt: Double, ended: Double?, words: Int, scale: CardTimeScale = .standard,
                          pinned: Bool = false) -> Double? {
        LensFrameDeriver.cardDeadline(slot: LensCardSlot(card: card, sentAt: sentAt, pinned: pinned),
                                      speechEndedAt: ended, words: words, scale: scale)
    }

    func testTTLFromEndOfSpeech() throws {
        XCTAssertEqual(try XCTUnwrap(deadline(sentAt: 100, ended: 104, words: 10)), 110.5, accuracy: 1e-6,
                       "max(5, 0.35×10 + 3) = 6.5 s after the end of speech")
        XCTAssertEqual(try XCTUnwrap(deadline(sentAt: 100, ended: 101, words: 2)), 106, accuracy: 1e-6, "5 s floor")
    }

    func testCapsAt16sAnd19sAfterSend() throws {
        XCTAssertEqual(try XCTUnwrap(deadline(sentAt: 100, ended: 101, words: 50)), 117, accuracy: 1e-6, "capped at 16 s")
        XCTAssertEqual(try XCTUnwrap(deadline(sentAt: 100, ended: 110, words: 50)), 119, accuracy: 1e-6,
                       "never more than 19 s after the send [HW H4]")
    }

    func testCardTimeScalesTheFirstTermOnly() throws {
        XCTAssertEqual(try XCTUnwrap(deadline(sentAt: 100, ended: 100, words: 10, scale: .longer)), 109.75, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(deadline(sentAt: 100, ended: 100, words: 2, scale: .shorter)), 103.5, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(deadline(sentAt: 100, ended: 100, words: 50, scale: .longer)), 116, accuracy: 1e-6,
                       "the 16 s cap is not scaled")
    }

    func testPinnedKindsAreExempt() {
        XCTAssertNil(deadline(sentAt: 100, ended: 101, words: 10, pinned: true))
        XCTAssertNil(LensFrameDeriver.cardDeadline(slot: nil, speechEndedAt: 1, words: 1, scale: .standard))
    }
}

final class SpecLensSendPolicyTests: XCTestCase {
    private let twoButtonCard = LensFrame(id: "m", cls: .content, content: .memory(header: .saved, fact: "x", meta: nil),
                                          note: nil, rail: LensRail(.listening, primary: .done, secondary: .undo))
    private let oneButtonCard = LensFrame(id: "a", cls: .content, content: .answer(hero: "x", lines: [], provenance: nil),
                                          note: nil, rail: LensRail(.listening, primary: .done))
    private let thinking = LensFrame(id: "state:thinking", cls: .cosmetic, content: nil, note: nil, rail: LensRail(.thinking, primary: .stop))
    private let micOff = LensFrame(id: "state:micOff", cls: .micTruth, content: nil, note: nil, rail: LensRail(.micOff, primary: .talk))
    private let speaking = LensFrame(id: "state:speaking", cls: .micTruth, content: nil, note: nil, rail: LensRail(.speaking, primary: .stop))

    func testOnlyCosmeticFramesAreHeldUnderATwoButtonCard() {
        XCTAssertTrue(LensSendPolicy.shouldDrop(thinking, current: twoButtonCard))
        XCTAssertFalse(LensSendPolicy.shouldDrop(micOff, current: twoButtonCard), "T2: mic truth always goes")
        XCTAssertFalse(LensSendPolicy.shouldDrop(speaking, current: twoButtonCard), "T4: SPEAKING entry always goes")
        XCTAssertFalse(LensSendPolicy.shouldDrop(thinking, current: oneButtonCard))
        XCTAssertFalse(LensSendPolicy.shouldDrop(thinking, current: nil))
    }

    func testAtMostTwoSendsPerSecondAndCosmeticMerge() {
        XCTAssertEqual(LensSendPolicy.delay(for: micOff, lastSendAt: nil, now: 10), 0)
        XCTAssertEqual(LensSendPolicy.delay(for: micOff, lastSendAt: 9.8, now: 10), 0.3, accuracy: 1e-9)
        XCTAssertEqual(LensSendPolicy.delay(for: speaking, lastSendAt: 5, now: 10), 0, "SPEAKING entry is not merged")
        XCTAssertEqual(LensSendPolicy.delay(for: thinking, lastSendAt: 5, now: 10), 0.3, accuracy: 1e-9, "cosmetic waits 300 ms")
        XCTAssertEqual(LensSendPolicy.delay(for: oneButtonCard, lastSendAt: 9.9, now: 10), 0.4, accuracy: 1e-9)
    }

    func testKeepAliveIsGatedOnH4BatteryAndTheOpenMic() {
        XCTAssertTrue(LensSendPolicy.keepAliveAllowed(settingOn: true, h4Passed: true, micOpen: true, batteryPercent: 16))
        XCTAssertFalse(LensSendPolicy.keepAliveAllowed(settingOn: true, h4Passed: false, micOpen: true, batteryPercent: 80),
                       "hidden and off until H4 shows send() resets the dim [HW H4]")
        XCTAssertFalse(LensSendPolicy.keepAliveAllowed(settingOn: true, h4Passed: true, micOpen: true, batteryPercent: 15))
        XCTAssertFalse(LensSendPolicy.keepAliveAllowed(settingOn: true, h4Passed: true, micOpen: false, batteryPercent: 80))
        XCTAssertFalse(LensSendPolicy.keepAliveAllowed(settingOn: false, h4Passed: true, micOpen: true, batteryPercent: 80))
    }
}

final class SpecWearPolicyTests: XCTestCase {
    func testDonOpensNothing() {
        var p = WearPolicy()
        XCTAssertEqual(p.wearChanged(don: "donned", hinge: "open", conversationLive: false, now: 0), [], "T1 / G9")
        XCTAssertEqual(p.wearChanged(don: "donned", hinge: "open", conversationLive: true, now: 1), [])
    }

    /// Patch M4 wear fix: with the hinge open a doff reading never pauses at once (the sensor flips while worn);
    /// only a sustained silent doff (45 s) pauses. A brief doff never ends.
    func testBriefDoffNeitherPausesNorEnds() {
        var p = WearPolicy()
        XCTAssertEqual(p.wearChanged(don: "doffed", hinge: "open", conversationLive: true, now: 0), [])
        XCTAssertEqual(p.tick(now: 30), [])
        XCTAssertEqual(p.wearChanged(don: "donned", hinge: "open", conversationLive: true, now: 40), [],
                       "re-donning opens nothing")
        XCTAssertEqual(p.tick(now: 200), [], "a brief doff never becomes PAUSED or ENDED later")
    }

    func testTwoMinuteSilentDoffPausesThenEnds() {
        var p = WearPolicy()
        _ = p.wearChanged(don: "doffed", hinge: "open", conversationLive: true, now: 0)
        XCTAssertEqual(p.tick(now: 44), [])
        XCTAssertEqual(p.tick(now: 45), [.pauseConversation(.doff)], "a sustained silent doff pauses")
        XCTAssertEqual(p.tick(now: 60), [], "paused once")
        XCTAssertEqual(p.tick(now: 119), [])
        // Foundation patch F2-5: hinge open, nothing but the wear sensor says doffed: no end (the warm time decides).
        XCTAssertEqual(p.tick(now: 120), [])
        _ = p.sessionStopped(.doffed, conversationLive: true, usesDATSpeech: false, now: 125)
        XCTAssertEqual(p.tick(now: 126), [.endConversation(.doffLong)], "the glasses stopped the session: ends")
        XCTAssertEqual(p.tick(now: 130), [], "ended once")
    }

    func testFoldEndsAndUnknownGatesNothing() {
        var p = WearPolicy()
        XCTAssertEqual(p.wearChanged(don: "donned", hinge: "closed", conversationLive: true, now: 0), [.endConversation(.folded)])
        var q = WearPolicy()
        XCTAssertEqual(q.wearChanged(don: "unknown", hinge: "unknown", conversationLive: true, now: 0), [])
        XCTAssertEqual(q.tick(now: 500), [])
        var r = WearPolicy()
        XCTAssertEqual(r.wearChanged(don: "doffed", hinge: "open", conversationLive: false, now: 0), [], "no conversation, nothing to pause")
    }

    func testSystemSessionStates() {
        var p = WearPolicy()
        XCTAssertEqual(p.sessionStateChanged("paused", conversationLive: true, now: 0), [.pauseConversation(.systemSession)])
        XCTAssertEqual(p.sessionStateChanged("started", conversationLive: true, now: 5), [.sessionResumedShowTalk],
                       "the PAUSED frame with [Talk], never LISTENING")
        // FIX_PLAN §3.4: an unrequested "stopped" no longer ends the conversation by itself; the
        // classified kind decides (WearPolicy.sessionStopped).
        XCTAssertEqual(p.sessionStateChanged("stopped", conversationLive: true, now: 6), [])
    }

    func testUnrequestedStopClassification() {
        XCTAssertEqual(WearPolicy.classifyUnrequestedStop(hinge: "open", link: "connected", don: "donned",
                                                         errorCaseWithin200ms: "unexpectedError"), .glassesEnded)
        XCTAssertEqual(WearPolicy.classifyUnrequestedStop(hinge: "open", link: "disconnected", don: "donned",
                                                         errorCaseWithin200ms: "unexpectedError"), .disconnected)
        XCTAssertEqual(WearPolicy.classifyUnrequestedStop(hinge: "closed", link: "disconnected", don: "doffed",
                                                         errorCaseWithin200ms: nil), .folded)
        XCTAssertEqual(WearPolicy.classifyUnrequestedStop(hinge: "open", link: "connected", don: "doffed",
                                                         errorCaseWithin200ms: "unexpectedError"), .doffed)
        XCTAssertEqual(WearPolicy.classifyUnrequestedStop(hinge: "unknown", link: "connected", don: "unknown",
                                                         errorCaseWithin200ms: nil), .stoppedNoReason)
    }

    func testDeviceEndedKeepsVoice() {
        var p = WearPolicy()
        XCTAssertEqual(p.sessionStopped(.glassesEnded, conversationLive: true, usesDATSpeech: false, now: 0), [.lensLost(.lensOff)],
                       "no end, no pause: voice continues on C1")
        var c2 = WearPolicy()
        XCTAssertEqual(c2.sessionStopped(.glassesEnded, conversationLive: true, usesDATSpeech: true, now: 0),
                       [.lensLost(.lensOff), .pauseConversation(.micLost)], "C2 loses its input: pause, not end")
        var d = WearPolicy()
        XCTAssertEqual(d.sessionStopped(.disconnected, conversationLive: true, usesDATSpeech: false, now: 0), [.lensLost(.lensOff)])
        var n = WearPolicy()
        XCTAssertEqual(n.sessionStopped(.stoppedNoReason, conversationLive: true, usesDATSpeech: false, now: 0),
                       [.lensLost(.lensOff), .pauseConversation(.systemSession)])
        var off = WearPolicy()
        XCTAssertEqual(off.sessionStopped(.doffed, conversationLive: true, usesDATSpeech: false, now: 0), [.lensLost(.lensOff)])
    }

    func testFoldStopEndsOnceWithHingeDedup() {
        var p = WearPolicy()
        XCTAssertEqual(p.wearChanged(don: "donned", hinge: "closed", conversationLive: true, now: 10), [.endConversation(.folded)])
        XCTAssertEqual(p.sessionStopped(.folded, conversationLive: true, usesDATSpeech: false, now: 11), [], "5 s dedup")
        var q = WearPolicy()
        XCTAssertEqual(q.sessionStopped(.folded, conversationLive: true, usesDATSpeech: false, now: 0), [.endConversation(.folded)])
    }

    /// Grep-style sweep: no kind except a fold ends the conversation (FIX_PLAN §3.4).
    func testOnlyAFoldEndsTheConversation() {
        for kind in UnrequestedStopKind.allCases {
            for live in [true, false] {
                for speech in [true, false] {
                    var p = WearPolicy()
                    let out = p.sessionStopped(kind, conversationLive: live, usesDATSpeech: speech, now: 0)
                    let ends = out.contains { if case .endConversation = $0 { return true }; return false }
                    XCTAssertEqual(ends, kind == .folded && live, "\(kind) live=\(live) speech=\(speech)")
                }
            }
        }
        XCTAssertEqual(WearPolicy.lossCause(for: .glassesEnded), .glassesEnded)
        XCTAssertEqual(WearPolicy.lossCause(for: .disconnected), .disconnected)
        XCTAssertNil(WearPolicy.lossCause(for: .folded))
    }

    func testThreeSecondRuleWhenNotificationsPauseTheSession() {
        var p = WearPolicy()
        p.notificationsPauseSession = true
        XCTAssertEqual(p.sessionStateChanged("paused", conversationLive: true, now: 0), [])
        XCTAssertEqual(p.tick(now: 2.9), [])
        XCTAssertEqual(p.tick(now: 3), [.pauseConversation(.systemSession)], "[HW H8] pause only after 3 s")

        var q = WearPolicy()
        q.notificationsPauseSession = true
        _ = q.sessionStateChanged("paused", conversationLive: true, now: 0)
        _ = q.sessionStateChanged("started", conversationLive: true, now: 1)
        XCTAssertEqual(q.tick(now: 5), [], "a 1 s notification pause closes nothing")
    }

    func testDeviceErrorTable() {
        for name in ["thermalCritical", "thermalEmergency", "peakPowerShutdown"] {
            XCTAssertEqual(WearPolicy.directive(forDeviceError: name), .endConversation(.thermal), name)
        }
        XCTAssertEqual(WearPolicy.directive(forDeviceError: "batteryCritical"), .endConversation(.battery))
        for name in ["datAppOnTheGlassesUpdateRequired", "insufficientSDKVersion", "noEligibleDevice", "dwaUnavailable",
                     "unexpectedError", "capabilityNotFound"] {
            guard case .lensLost? = WearPolicy.directive(forDeviceError: name) else { return XCTFail(name) }
        }
        // FIX_PLAN §2.1: dwaOutOfStuRange is non-blocking (keep the display; an update hint only).
        XCTAssertNil(WearPolicy.directive(forDeviceError: "dwaOutOfStuRange"))
        XCTAssertEqual(WearPolicy.notice(forDeviceError: "dwaOutOfStuRange")?.channel, .info)
        for name in ["sessionIdle", "sessionAlreadyStopped", "sessionAlreadyExists", "capabilityAlreadyActive"] {
            XCTAssertNil(WearPolicy.directive(forDeviceError: name), name)
        }
    }

    func testThermalLadder() {
        XCTAssertEqual(WearPolicy.directive(forThermal: "severe"), .lensLost(.thermal), "voice continues")
        XCTAssertEqual(WearPolicy.directive(forThermal: "critical"), .endConversation(.thermal))
        XCTAssertNil(WearPolicy.directive(forThermal: "none"))
        XCTAssertNil(WearPolicy.directive(forThermal: "moderate"))
    }
}
