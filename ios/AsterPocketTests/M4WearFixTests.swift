// Patch M4 wear fix (2 Oct: the mic closed and the lens stayed dark while the glasses were worn).
// runN5 evidence: the glasses' wear sensor reported doffed while worn (donned 10274.7 -> doffed 10278.0 -> donned
// 10321.6 in df751234; minutes of "doffed" in boots 13:43-13:47 while the wearer talked through the glasses mic).
// Each doff closed the mic (`mic_gate doff`), paused the conversation and refused lens creates (`doffed`).
// Pure: WearPolicy, SessionLifecyclePolicy rule 2b and the phone pause guard. Nothing here is hardware-verified.

import XCTest

final class M4WearFixTests: XCTestCase {

    // MARK: WearPolicy: never close the mic on a doff reading with the hinge open

    func testDoffWithHingeOpenKeepsTheMicOpenAndLogsIt() {
        var p = WearPolicy()
        _ = p.wearChanged(don: "donned", hinge: "open", conversationLive: true, now: 0)
        XCTAssertEqual(p.wearChanged(don: "doffed", hinge: "open", conversationLive: true, now: 1.5), [],
                       "runN5 12023.6: the mic closed 1.5 s after Talk; now nothing closes")
        XCTAssertTrue(p.needsTicks, "the doff clock runs")
        XCTAssertEqual(p.takeDecisions().map(\.decision), ["doff_ignored_hinge_open"])
        XCTAssertEqual(p.takeDecisions(), [], "drained once")
    }

    func testDoffWithUnknownHingeCountsAsOpen() {
        var p = WearPolicy()
        XCTAssertEqual(p.wearChanged(don: "doffed", hinge: "unknown", conversationLive: true, now: 0), [])
        XCTAssertEqual(p.tick(now: 45), [.pauseConversation(.doff)])
    }

    func testWearerSpeechRestartsTheDoffClock() {
        var p = WearPolicy()
        _ = p.wearChanged(don: "doffed", hinge: "open", conversationLive: true, now: 0)
        // Talking through the glasses mic every ~20 s for minutes (boots 13:43-13:47): never paused, never ended.
        var t = 0.0
        while t < 240 {   // within the 300 s speech-only ceiling (testSpeechAloneKeepsTheMicOpenAtMostTheCeiling)
            t += 20
            XCTAssertEqual(p.tick(now: t), [], "t=\(t)")
            XCTAssertTrue(p.wearerActive(kind: "speech", now: t))
        }
        XCTAssertEqual(p.tick(now: t + 44), [])
        XCTAssertEqual(p.tick(now: t + 45), [.pauseConversation(.doff)], "45 s of silence after the last speech")
        let decisions = p.takeDecisions().map(\.decision)
        XCTAssertEqual(decisions.filter { $0 == "wearer_speech" }.count, 12)
        XCTAssertEqual(decisions.last, "pause_sustained")
    }

    // MARK: Review fixes: privacy bound, doff before the conversation, one override per doff reading

    func testSpeechAloneKeepsTheMicOpenAtMostTheCeiling() {
        // Glasses really off on a table, hinge open, other people talking near them: speech restarts the quiet
        // clock, but speech alone never keeps the mic open past the ceiling (privacy bound).
        var p = WearPolicy()
        _ = p.wearChanged(don: "doffed", hinge: "open", conversationLive: true, now: 0)
        var t = 0.0
        var paused: Double?
        while t < 1000, paused == nil {
            t += 10
            if p.tick(now: t) == [.pauseConversation(.doff)] { paused = t; break }
            p.wearerActive(kind: "speech", now: t)
        }
        XCTAssertEqual(paused, WearPolicy.doffSpeechCeiling)
        XCTAssertEqual(p.takeDecisions().last?.decision, "pause_ceiling")
        // The mic is closed now (no more speech arrives). Foundation patch F2-5: with the hinge open a doff reading
        // alone never ends the conversation (the warm time does); once the glasses themselves stop the session on the
        // doff, ENDED follows 120 s after the last speech, as before.
        XCTAssertEqual(p.tick(now: (t - 10) + 120), [])
        _ = p.sessionStopped(.doffed, conversationLive: true, usesDATSpeech: false, now: (t - 10) + 121)
        XCTAssertEqual(p.tick(now: (t - 10) + 122), [.endConversation(.doffLong)])
    }

    func testTalkOrPinchRestartsTheCeiling() {
        var p = WearPolicy()
        _ = p.wearChanged(don: "doffed", hinge: "open", conversationLive: true, now: 0)
        var t = 0.0
        while t < 590 {
            t += 10
            if t == 250 { p.wearerActive(kind: "pinch_done", now: t) } else { p.wearerActive(kind: "speech", now: t) }
            XCTAssertEqual(p.tick(now: t), [], "t=\(t)")
            if t == 540 { break }
        }
        XCTAssertEqual(p.tick(now: 550), [.pauseConversation(.doff)], "300 s after the pinch at 250")
    }

    func testDoffedBeforeTheConversationStartsTheClockOnActivity() {
        // The glasses already read doffed (hinge open) when a phone Talk starts the conversation: no doff edge
        // arrives, so the first wearer activity in the live conversation starts the doff clock (bounded).
        var p = WearPolicy()
        XCTAssertEqual(p.wearChanged(don: "doffed", hinge: "open", conversationLive: false, now: 0), [])
        XCTAssertFalse(p.needsTicks)
        p.wearerActive(kind: "talk_phoneApp", now: 5, conversationLive: false)
        XCTAssertFalse(p.needsTicks, "not live yet")
        p.wearerActive(kind: "speech", now: 10, conversationLive: true)
        XCTAssertTrue(p.needsTicks)
        XCTAssertEqual(p.tick(now: 54), [])
        XCTAssertEqual(p.tick(now: 55), [.pauseConversation(.doff)])
        XCTAssertEqual(p.takeDecisions().map(\.decision), ["doff_clock_started", "wearer_speech", "pause_sustained"])
        // A folded (hinge closed) reading never starts it this way.
        var q = WearPolicy()
        _ = q.wearChanged(don: "doffed", hinge: "closed", conversationLive: false, now: 0)
        q.wearerActive(kind: "speech", now: 1, conversationLive: true)
        XCTAssertFalse(q.needsTicks)
    }

    func testOneOverrideCreatePerDoffReadingKeepsTheBudgetForTheDon() {
        // Glasses really off: the device ends the override session after ~3.9 s. Repeated Talks must not spend the
        // automatic budget, or putting the glasses on would not bring the lens back (budget_spent for 10 min).
        var p = SessionLifecyclePolicy()
        p.donChanged(doffed: true)
        XCTAssertTrue(p.overridesDoffedNow(.talk))
        XCTAssertEqual(p.decide(.talk, conversationLive: true, now: 0), .createNow)
        p.noteCreate(.talk, now: 0)
        p.sessionStarted(now: 1)
        p.sessionEnded(.doffed, now: 4)
        XCTAssertFalse(p.overridesDoffedNow(.talk))
        XCTAssertEqual(p.decide(.talk, conversationLive: true, now: 30), .refused(reason: "doffed"))
        XCTAssertEqual(p.decide(.talk, conversationLive: true, now: 60), .refused(reason: "doffed"))
        p.donChanged(doffed: false)
        XCTAssertEqual(p.decide(.donned, conversationLive: true, now: 90), .createNow, "the don still brings the lens back")
        // A new doff reading allows one override again.
        p.donChanged(doffed: true)
        XCTAssertTrue(p.overridesDoffedNow(.talk))
    }

    func testAnOverrideSessionThatLivedAllowsTheNextOverride() {
        // The sensor is wrong (worn): the device keeps the override session; after it ends for another reason a
        // later Talk may override again.
        var p = SessionLifecyclePolicy()
        p.donChanged(doffed: true)
        p.noteCreate(.talk, now: 0)
        p.sessionStarted(now: 1)
        p.sessionEnded(.glassesEnded, now: 200)
        XCTAssertTrue(p.overridesDoffedNow(.talk))
        XCTAssertEqual(p.decide(.talk, conversationLive: true, now: 215), .createNow)
    }

    func testTalkAfterASustainedDoffPauseRearmsThePause() {
        var p = WearPolicy()
        _ = p.wearChanged(don: "doffed", hinge: "open", conversationLive: true, now: 0)
        XCTAssertEqual(p.tick(now: 45), [.pauseConversation(.doff)])
        XCTAssertEqual(p.tick(now: 50), [])
        // The wearer pinches / presses Talk (the conversation reopens the mic itself): the clock restarts.
        XCTAssertTrue(p.wearerActive(kind: "talk_lensPinch", now: 60))
        XCTAssertEqual(p.tick(now: 104), [])
        XCTAssertEqual(p.tick(now: 105), [.pauseConversation(.doff)], "a later quiet stretch may pause again")
        XCTAssertEqual(p.tick(now: 180), [], "F2-5: a hinge-open doff reading alone never ends")
        XCTAssertTrue(p.corroborateDoff(reason: "hfp_dropped", now: 181))
        XCTAssertEqual(p.tick(now: 182), [.endConversation(.doffLong)], "corroborated: 120 s of quiet doff ends, as before")
        let decisions = p.takeDecisions()
        XCTAssertEqual(decisions.map(\.decision), ["doff_ignored_hinge_open", "pause_sustained", "wearer_talk_lensPinch",
                                                   "pause_sustained", "doff_corroborated_hfp_dropped", "end_sustained"])
        XCTAssertEqual(decisions[2].paused, true, "the Talk came after the sustained pause")
        XCTAssertEqual(decisions[2].quietS, 60, accuracy: 0.001)
    }

    func testDonAfterADoffClearsTheClockAndOpensNothing() {
        var p = WearPolicy()
        _ = p.wearChanged(don: "doffed", hinge: "open", conversationLive: true, now: 0)
        XCTAssertEqual(p.tick(now: 45), [.pauseConversation(.doff)])
        XCTAssertEqual(p.wearChanged(don: "donned", hinge: "open", conversationLive: true, now: 50), [], "T1: nothing opens")
        XCTAssertFalse(p.needsTicks)
        XCTAssertEqual(p.tick(now: 500), [])
        XCTAssertEqual(p.takeDecisions().last, WearDoffDecision(decision: "donned", hinge: "open", quietS: 50, paused: true))
        XCTAssertFalse(p.wearerActive(kind: "speech", now: 501), "no doff running")
    }

    func testFlappingSensorWhileTalkingNeverPauses() {
        // df751234: donned 10274.7 -> doffed 10278.0 -> donned 10321.6 (43.6 s doffed) with speech in between.
        var p = WearPolicy()
        _ = p.wearChanged(don: "donned", hinge: "open", conversationLive: true, now: 10274.7)
        XCTAssertEqual(p.wearChanged(don: "doffed", hinge: "open", conversationLive: true, now: 10278.0), [])
        XCTAssertEqual(p.tick(now: 10300), [])
        p.wearerActive(kind: "speech", now: 10301)
        XCTAssertEqual(p.tick(now: 10321), [])
        XCTAssertEqual(p.wearChanged(don: "donned", hinge: "open", conversationLive: true, now: 10321.6), [])
        XCTAssertEqual(p.tick(now: 10500), [])
    }

    func testFoldStillEndsAndAClosedHingeDoffStillPausesAtOnce() {
        var p = WearPolicy()
        XCTAssertEqual(p.wearChanged(don: "doffed", hinge: "closed", conversationLive: true, now: 0), [.endConversation(.folded)],
                       "a fold ends, as before")
        var q = WearPolicy()
        _ = q.wearChanged(don: "donned", hinge: "closed", conversationLive: false, now: 0)
        XCTAssertEqual(q.wearChanged(don: "doffed", hinge: "closed", conversationLive: true, now: 10), [.pauseConversation(.doff)],
                       "hinge closed keeps the current behaviour")
        XCTAssertEqual(q.takeDecisions().map(\.decision), ["pause_hinge_closed"])
        XCTAssertEqual(q.tick(now: 45), [], "no second pause")
        XCTAssertEqual(q.tick(now: 130), [.endConversation(.doffLong)])
    }

    func testNoConversationNoClock() {
        var p = WearPolicy()
        XCTAssertEqual(p.wearChanged(don: "doffed", hinge: "open", conversationLive: false, now: 0), [])
        XCTAssertFalse(p.needsTicks)
        XCTAssertEqual(p.takeDecisions(), [])
        XCTAssertFalse(p.wearerActive(kind: "speech", now: 5))
    }

    // MARK: SessionLifecyclePolicy rule 2b: the wearer's Talk / pinch overrides "doffed"

    func testTalkOverridesDoffedButKeepsEveryOtherRule() {
        XCTAssertTrue(SessionLifecyclePolicy.overridesDoffed(.talk))
        for trigger in CreateTrigger.allCases where trigger != .talk {
            XCTAssertFalse(SessionLifecyclePolicy.overridesDoffed(trigger), trigger.rawValue)
        }
        // Doffed + nothing else in the way: the Talk creates (runN5 13:44:34 / 13:46:01 / 13:46:33 were refused).
        var p = SessionLifecyclePolicy()
        p.donChanged(doffed: true)
        XCTAssertEqual(p.decide(.talk, conversationLive: false, now: 0), .createNow)
        XCTAssertEqual(p.decide(.appForeground, conversationLive: false, now: 0), .refused(reason: "doffed"))
        XCTAssertEqual(p.decide(.donned, conversationLive: false, now: 0), .refused(reason: "doffed"))
        // Wedge guards still apply.
        var w = SessionLifecyclePolicy()
        w.donChanged(doffed: true)
        w.dwaReported(false, now: 0)
        w.noteCreate(.dwaRecovery, now: 31)
        w.dwaReported(false, now: 32)
        XCTAssertEqual(w.decide(.talk, conversationLive: true, now: 100), .refused(reason: "dwa_wedged"))
        var b = SessionLifecyclePolicy()
        b.donChanged(doffed: true)
        b.blockingError = "thermalCritical"
        XCTAssertEqual(b.decide(.talk, conversationLive: true, now: 0), .refused(reason: "blocking_error"))
        // The min gap after an end still applies.
        var g = SessionLifecyclePolicy()
        g.donChanged(doffed: true)
        g.sessionStarted(now: 0)
        g.sessionEnded(.doffed, now: 100)
        if case .after(_, let reason) = g.decide(.talk, conversationLive: true, now: 102) {
            XCTAssertEqual(reason, "min_gap")
        } else {
            XCTFail("a Talk 2 s after an end waits the gap even while doffed")
        }
        // HFP up with no recovery eligibility: still refused for HFP (not for doffed).
        var h = SessionLifecyclePolicy()
        h.donChanged(doffed: true)
        h.sessionStarted(now: 0)
        h.sessionEnded(.requested, now: 1)
        h.hfpChanged(active: true, now: 2)
        XCTAssertEqual(h.decide(.talk, conversationLive: false, now: 50), .refused(reason: "hfp_active"))
    }

    func testTalkOverrideIsNotBudgetedButAutomaticTriggersStillAre() {
        // Foundation patch F2-1b: the wearer's own Talk / pinch is neither refused nor counted by the automatic budget
        // (it was, and ordinary fold / unfold creates then left the lens off: df751234 13:15:09). Every other rule
        // still paces it (min gap, one override per doff reading unless a session lived), and automatic triggers keep
        // the budget, so glasses that keep ending sessions are not hammered automatically.
        var p = SessionLifecyclePolicy()
        p.donChanged(doffed: true)
        for t in [0.0, 100, 200] {
            XCTAssertEqual(p.decide(.talk, conversationLive: false, now: t), .createNow, "t=\(t)")
            p.noteCreate(.talk, now: t)
            p.sessionStarted(now: t + 1)
            p.sessionEnded(.glassesEnded, now: t + 30)
        }
        XCTAssertEqual(p.budgetUsed(now: 260), 0)
        XCTAssertEqual(p.decide(.talk, conversationLive: false, now: 260), .createNow)
        var q = SessionLifecyclePolicy()
        for t in [0.0, 100, 200] {
            q.noteCreate(.deviceReady, now: t)
            q.sessionStarted(now: t + 1)
            q.sessionEnded(.glassesEnded, now: t + 30)
        }
        XCTAssertEqual(q.decide(.deviceReady, conversationLive: false, now: 300), .refused(reason: "budget_spent"),
                       "automatic creates on glasses that keep ending sessions young are still capped")
    }

    // MARK: Phone pause: exact trigger + double-tap guard

    func testPhonePauseDoubleTapGuard() {
        XCTAssertTrue(PhonePauseGuard.ignore(.homePrimary, sinceTalkTap: 0.4), "Start/Resume turned into Pause under the finger")
        XCTAssertTrue(PhonePauseGuard.ignore(.tryItOut, sinceTalkTap: 1.49))
        XCTAssertFalse(PhonePauseGuard.ignore(.homePrimary, sinceTalkTap: 1.5))
        XCTAssertFalse(PhonePauseGuard.ignore(.homePrimary, sinceTalkTap: nil))
        XCTAssertFalse(PhonePauseGuard.ignore(.homePrimary, sinceTalkTap: 29.9), "runN5 df751234 36.6: a deliberate later tap")
        for automatic in [PhonePauseTrigger.setupVoiceTest, .setupStopTest, .setupStopUnmeasured, .cameraPermission, .homeReminder] {
            XCTAssertFalse(PhonePauseGuard.ignore(automatic, sinceTalkTap: 0.1), automatic.rawValue)
        }
        XCTAssertEqual(Set(PhonePauseTrigger.allCases.map(\.rawValue)).count, PhonePauseTrigger.allCases.count)
    }
}
