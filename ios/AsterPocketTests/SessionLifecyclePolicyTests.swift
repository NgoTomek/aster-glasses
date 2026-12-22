// SessionLifecyclePolicy (docs/lens-fix/FIX_PLAN.md §1.7 items 1-8, §2.6, §10 item 1). Owner: R.
// Pure logic only; nothing here says how the glasses behave (only the founder's re-test can).

import XCTest

final class SessionLifecyclePolicyTests: XCTestCase {
    // 1. Minimum gap after an end.
    func testMinGapAfterEnd() {
        var p = SessionLifecyclePolicy()
        p.sessionEnded(.glassesEnded, now: 100)
        XCTAssertEqual(p.decide(.talk, conversationLive: false, now: 105), .after(seconds: 5, reason: "min_gap"))
        XCTAssertEqual(p.decide(.talk, conversationLive: false, now: 110), .createNow)
    }

    // 2. Budget: 3 automatic creates per 600 s; a successful start does not reset it.
    func testBudgetSlidesAndSuccessDoesNotReset() {
        var p = SessionLifecyclePolicy()
        for t in [0.0, 100, 200] {
            XCTAssertEqual(p.decide(.appForeground, conversationLive: false, now: t), .createNow)
            p.noteCreate(.appForeground, now: t)
            p.sessionStarted(now: t + 0.1)
        }
        XCTAssertEqual(p.decide(.appForeground, conversationLive: false, now: 300), .refused(reason: "budget_spent"))
        XCTAssertEqual(p.budgetFreesAt(now: 300), 600)
        XCTAssertEqual(p.decide(.appForeground, conversationLive: false, now: 601), .createNow, "the window slides")
        // Foundation patch F2-1b: the wearer's own Talk is never refused (nor counted) by the automatic budget.
        XCTAssertEqual(p.decide(.talk, conversationLive: false, now: 300), .createNow)
    }

    // 3. Deliberate acts skip the budget, never the gap.
    func testDeliberateTriggersSkipBudgetButNotGap() {
        var p = SessionLifecyclePolicy()
        for t in [0.0, 100, 200] { p.noteCreate(.linkBack, now: t) }
        XCTAssertEqual(p.decide(.connect, conversationLive: false, now: 300), .createNow)
        XCTAssertEqual(p.decide(.manualReconnect, conversationLive: false, now: 300), .createNow)
        p.noteCreate(.manualReconnect, now: 300)
        XCTAssertEqual(p.budgetUsed(now: 300), 3, "a deliberate create is not counted")
        p.sessionEnded(.glassesEnded, now: 310)
        XCTAssertEqual(p.decide(.connect, conversationLive: false, now: 312), .after(seconds: 8, reason: "min_gap"))
        XCTAssertEqual(p.decide(.manualReconnect, conversationLive: false, now: 315), .after(seconds: 5, reason: "min_gap"))
    }

    // 4. HFP: refused while up; 3 s quiet after it goes down.
    func testHFPRules() {
        var p = SessionLifecyclePolicy()
        p.hfpChanged(active: true, now: 50)
        XCTAssertEqual(p.decide(.talk, conversationLive: true, now: 55), .refused(reason: "hfp_active"))
        // Patch M2 K1: a deliberate Reconnect lens waits for HFP to be steady 8 s, then may create.
        XCTAssertEqual(p.decide(.manualReconnect, conversationLive: true, now: 55), .after(seconds: 3, reason: "hfp_steady"))
        XCTAssertEqual(p.decide(.manualReconnect, conversationLive: true, now: 58), .createNow)
        p.hfpChanged(active: false, now: 60)
        XCTAssertEqual(p.decide(.talk, conversationLive: false, now: 61), .after(seconds: 2, reason: "hfp_quiet"))
        XCTAssertEqual(p.decide(.talk, conversationLive: false, now: 63), .createNow)
    }

    // 5. A session is stopped only with HFP quiet.
    func testMayStopOnlyWhenQuiet() {
        var p = SessionLifecyclePolicy()
        XCTAssertTrue(p.mayStopSession(now: 0))
        p.hfpChanged(active: true, now: 10)
        XCTAssertFalse(p.mayStopSession(now: 20))
        XCTAssertNil(p.stopQuietRemaining(now: 20))
        p.hfpChanged(active: false, now: 30)
        XCTAssertFalse(p.mayStopSession(now: 32.9))
        XCTAssertEqual(p.stopQuietRemaining(now: 31) ?? -1, 2, accuracy: 1e-9)
        XCTAssertTrue(p.mayStopSession(now: 33))
    }

    // 6. Lazy: an end with no conversation schedules nothing.
    func testEndWithoutTriggerIsLazy() {
        var p = SessionLifecyclePolicy()
        p.sessionEnded(.glassesEnded, now: 0)
        XCTAssertEqual(p.decideWithoutTrigger(), .waitForTrigger)
        XCTAssertEqual(p.budgetUsed(now: 1), 0)
    }

    // 7. DWA: unreachable -> recovery after 30 s -> wedged on a second fault -> link back re-arms.
    func testDWARecoveryAndWedge() {
        var p = SessionLifecyclePolicy()
        XCTAssertTrue(p.displayStartAllowed)
        p.dwaReported(false, now: 0)
        XCTAssertEqual(p.dwa, .unreachable(since: 0))
        XCTAssertFalse(p.displayStartAllowed, "no display.start() while unreachable")
        XCTAssertEqual(p.dwaLossCause, .glassesAppNotResponding)
        XCTAssertEqual(p.decide(.dwaRecovery, conversationLive: false, now: 10), .after(seconds: 20, reason: "dwa_recovery"))
        XCTAssertEqual(p.decide(.dwaRecovery, conversationLive: false, now: 30), .createNow)
        p.noteCreate(.dwaRecovery, now: 30)
        XCTAssertEqual(p.dwa, .pendingVerify(since: 30))
        XCTAssertTrue(p.displayStartAllowed, "the recovery session's first start decides")
        p.dwaReported(false, now: 40)
        XCTAssertEqual(p.dwa, .wedged(since: 40))
        XCTAssertEqual(p.dwaLossCause, .glassesAppStuck)
        XCTAssertEqual(p.decide(.talk, conversationLive: false, now: 100), .refused(reason: "dwa_wedged"))
        XCTAssertEqual(p.decide(.appForeground, conversationLive: false, now: 100), .refused(reason: "dwa_wedged"))
        p.linkChanged(connected: false, now: 200)
        p.sessionEnded(.disconnected, now: 200)
        p.linkChanged(connected: true, now: 220)
        XCTAssertEqual(p.dwa, .unknown, "a power cycle re-arms")
        p.sessionEnded(.dwaUnavailable, now: 222)
        XCTAssertEqual(p.decide(.linkBack, conversationLive: false, now: 232), .createNow)
    }

    /// Review fix: appForeground(1) → conversationPaused(2) → fault → dwaRecovery(3) → wedged → power
    /// cycle. The budget is 3/3, yet the one link-back after the power cycle still creates. (F2-1b: the first create
    /// was a Talk before; a Talk is no longer counted, so an automatic trigger stands in.)
    func testLinkBackAfterWedgeIsExemptFromTheBudgetOnce() {
        var p = SessionLifecyclePolicy()
        p.noteCreate(.appForeground, now: 0)
        p.sessionEnded(.glassesEnded, now: 5)
        p.noteCreate(.conversationPaused, now: 20)
        p.dwaReported(false, now: 25)
        p.sessionEnded(.dwaUnavailable, now: 26)
        p.noteCreate(.dwaRecovery, now: 60)
        p.dwaReported(false, now: 65)
        XCTAssertEqual(p.dwa, .wedged(since: 65))
        p.sessionEnded(.dwaUnavailable, now: 66)
        XCTAssertEqual(p.budgetUsed(now: 100), 3)
        p.linkChanged(connected: false, now: 100)
        p.linkChanged(connected: true, now: 120)
        XCTAssertEqual(p.decide(.linkBack, conversationLive: false, now: 130), .createNow)
        XCTAssertEqual(p.decide(.appForeground, conversationLive: false, now: 130), .refused(reason: "budget_spent"),
                       "only the link-back recovery is exempt")
        p.noteCreate(.linkBack, now: 130)
        XCTAssertEqual(p.budgetUsed(now: 131), 3, "the exempt create is not counted")
        p.sessionEnded(.glassesEnded, now: 140)
        XCTAssertEqual(p.decide(.linkBack, conversationLive: false, now: 160), .refused(reason: "budget_spent"),
                       "the exemption is one-shot")
    }

    func testLinkBackWithoutADownDWAIsCounted() {
        var p = SessionLifecyclePolicy()
        for t in [0.0, 100, 200] { p.noteCreate(.appForeground, now: t) }
        p.linkChanged(connected: false, now: 250)
        p.linkChanged(connected: true, now: 260)
        XCTAssertEqual(p.decide(.linkBack, conversationLive: false, now: 270), .refused(reason: "budget_spent"))
    }

    /// Review fix: GlassesSession calls `noteCreate` only after `createSession` succeeded, so a
    /// `.talk` create that fails before (device not connected) spends nothing.
    func testAFailedPreCreateSpendsNoBudget() {
        let p = SessionLifecyclePolicy()
        for t in [0.0, 20, 40] {
            XCTAssertEqual(p.decide(.talk, conversationLive: false, now: t), .createNow)
            // createAndStart threw deviceNotConnected before createSession: no noteCreate.
        }
        XCTAssertEqual(p.budgetUsed(now: 41), 0)
        XCTAssertEqual(p.decide(.linkBack, conversationLive: false, now: 60), .createNow)
    }

    /// Review fix: an HFP configure in flight counts as HFP up, so a pending create is refused;
    /// a failed configure flips it down and the quiet rule starts from then.
    func testConfigureInFlightCountsAsHFPUp() {
        var p = SessionLifecyclePolicy()
        let up = SessionLifecyclePolicy.hfpReportedActive(sessionActive: false, routeHasHFP: false, transitioning: true)
        XCTAssertTrue(up)
        p.hfpChanged(active: up, now: 10)
        XCTAssertEqual(p.decide(.talk, conversationLive: true, now: 10.05), .refused(reason: "hfp_active"))
        let down = SessionLifecyclePolicy.hfpReportedActive(sessionActive: false, routeHasHFP: true, transitioning: false)
        XCTAssertFalse(down, "HFP on the route without Aster's session is not Aster's HFP")
        p.hfpChanged(active: down, now: 16)
        XCTAssertEqual(p.decide(.talk, conversationLive: false, now: 17), .after(seconds: 2, reason: "hfp_quiet"))
        XCTAssertTrue(SessionLifecyclePolicy.hfpReportedActive(sessionActive: true, routeHasHFP: true, transitioning: false))
    }

    func testRecoveryThatStartsIsHealthy() {
        var p = SessionLifecyclePolicy()
        p.dwaReported(false, now: 0)
        p.noteCreate(.dwaRecovery, now: 31)
        p.dwaReported(true, now: 32)
        XCTAssertEqual(p.dwa, .ok)
        XCTAssertNil(p.dwaLossCause)
        p.dwaReported(false, now: 100)
        XCTAssertEqual(p.dwa, .unreachable(since: 100), "a new fault after a healthy recovery starts over")
    }

    // §2.6: Reconnect lens while wedged creates once; a second tap within 10 s waits.
    func testManualReconnectWhileWedged() {
        var p = SessionLifecyclePolicy()
        p.dwaReported(false, now: 0)
        p.noteCreate(.dwaRecovery, now: 30)
        p.dwaReported(false, now: 35)
        p.sessionEnded(.dwaUnavailable, now: 40)
        XCTAssertEqual(p.decide(.manualReconnect, conversationLive: false, now: 60), .createNow)
        p.noteCreate(.manualReconnect, now: 60)
        p.dwaReported(false, now: 62)
        XCTAssertEqual(p.dwa, .wedged(since: 62))
        p.sessionEnded(.dwaUnavailable, now: 63)
        XCTAssertEqual(p.decide(.manualReconnect, conversationLive: false, now: 65), .after(seconds: 8, reason: "min_gap"))
    }

    // §10 item 1: never while doffed; donned re-decides.
    func testDoffedBlocksCreates() {
        var p = SessionLifecyclePolicy()
        p.donChanged(doffed: true)
        p.sessionEnded(.doffed, now: 0)
        // Patch M4 wear fix: the wearer's Talk / pinch overrides the doffed reading; nothing else does.
        XCTAssertEqual(p.decide(.talk, conversationLive: true, now: 30), .createNow)
        XCTAssertEqual(p.decide(.connect, conversationLive: false, now: 30), .refused(reason: "doffed"))
        XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: 30), .refused(reason: "doffed"))
        p.donChanged(doffed: false)
        XCTAssertEqual(p.decide(.donned, conversationLive: false, now: 5), .after(seconds: 5, reason: "min_gap"))
        XCTAssertEqual(p.decide(.donned, conversationLive: false, now: 10), .createNow)
    }

    func testBlockingErrorRefusesEverything() {
        var p = SessionLifecyclePolicy()
        p.blockingError = "thermalCritical"
        for trigger in CreateTrigger.allCases {
            XCTAssertEqual(p.decide(trigger, conversationLive: false, now: 0), .refused(reason: "blocking_error"), "\(trigger)")
        }
    }

    func testDisplayStartAllowedTable() {
        XCTAssertTrue(LensSendPolicy.displayStartAllowed(dwa: .unknown))
        XCTAssertTrue(LensSendPolicy.displayStartAllowed(dwa: .ok))
        XCTAssertTrue(LensSendPolicy.displayStartAllowed(dwa: .pendingVerify(since: 0)))
        XCTAssertFalse(LensSendPolicy.displayStartAllowed(dwa: .unreachable(since: 0)))
        XCTAssertFalse(LensSendPolicy.displayStartAllowed(dwa: .wedged(since: 0)))
    }

    func testNextCreateTextIsPlain() {
        var p = SessionLifecyclePolicy()
        p.hfpChanged(active: true, now: 0)
        XCTAssertEqual(p.nextCreateText(conversationLive: true, now: 1, clock: { _ in "14:42" }), "waiting: glasses audio up")
        var q = SessionLifecyclePolicy()
        for t in [0.0, 1, 2] { q.noteCreate(.appForeground, now: t) }
        XCTAssertEqual(q.nextCreateText(conversationLive: false, now: 3, clock: { _ in "14:42" }),
                       "lazy: next Talk (automatic budget 3/3, frees at 14:42)", "F2-1b: a Talk is not budgeted")
    }

    func testReconnectRefusalCopyIsPlain() {
        for reason in ["hfp_active", "min_gap", "hfp_quiet", "dwa_recovery", "doffed", "blocking_error", "not_registered",
                       "device_not_ready", "start_failed", "something_new"] {
            let text = LensReconnectCopy.refusal(reason)
            XCTAssertFalse(text.isEmpty)
            for banned in ["DWA", "DAT", "HFP", "error", "Error", "_"] {
                XCTAssertFalse(text.contains(banned), "\(reason): \(text)")
            }
        }
    }

    // Warm-up ping throttle (FIX_PLAN §5.3): once per 4 min, only when paired.
    func testWarmUpThrottle() {
        var w = WarmUpThrottle()
        XCTAssertFalse(w.take(paired: false, now: 0), "never unpaired")
        XCTAssertTrue(w.take(paired: true, now: 0))
        XCTAssertFalse(w.take(paired: true, now: 239))
        XCTAssertTrue(w.take(paired: true, now: 240))
        XCTAssertFalse(w.take(paired: true, now: 241))
    }
}

// Patch M1: the HFP recovery (rule 3's one exception). Hardware run M1 (2 Oct 03:24, boot
// c0580d97): the glasses ended the session at t=101.1 while HFP had been up for 92 s, and every
// re-create was refused `hfp_active` for the rest of the conversation. Pure logic only; nothing
// here says the glasses accept a create while HFP is up (only the founder's re-test can).
final class HFPRecoveryPolicyTests: XCTestCase {
    /// The M1 timeline: created at 1.5 with HFP down, HFP up at 8.9, device end at 101.1.
    private func m1Policy() -> SessionLifecyclePolicy {
        var p = SessionLifecyclePolicy()
        p.noteCreate(.linkBack, now: 1.4)
        p.sessionStarted(now: 1.5)
        p.hfpChanged(active: true, now: 8.9)
        p.sessionEnded(.glassesEnded, now: 101.1)
        return p
    }

    private func assertAfter(_ d: SessionCreateDecision, _ seconds: Double, _ reason: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        guard case .after(let s, let r) = d else { return XCTFail("expected after(\(reason)), got \(d)", file: file, line: line) }
        XCTAssertEqual(r, reason, file: file, line: line)
        XCTAssertEqual(s, seconds, accuracy: 1e-6, file: file, line: line)
    }

    func testM1ReplayRecreatesAfterTheGapWhileHFPStaysUp() {
        // s1023 L1a: the session lived 99.6 s, so the gap after this device end is 5 s (was 10).
        let p = m1Policy()
        assertAfter(p.decide(.conversationPaused, conversationLive: true, now: 101.1), 5, "hfp_recovery_gap")
        XCTAssertEqual(p.decide(.conversationPaused, conversationLive: true, now: 106.1), .createNow)
        XCTAssertEqual(p.hfpRecoveryDecision(.conversationPaused, conversationLive: true, now: 106.1), .createNow)
        XCTAssertEqual(p.decide(.conversationPaused, conversationLive: true, now: 111.2), .createNow)
    }

    func testNoConversationKeepsTheOldRefusal() {
        let p = m1Policy()
        XCTAssertEqual(p.decide(.conversationPaused, conversationLive: false, now: 200), .refused(reason: "hfp_active"))
        XCTAssertNil(p.hfpRecoveryDecision(.conversationPaused, conversationLive: false, now: 200))
    }

    /// Patch M2 K1: a device end or a link drop is eligible; every other end still waits for HFP to drop.
    func testOnlyADeviceEndOrALinkDropIsEligible() {
        for kind in SessionEndKind.allCases {
            var p = SessionLifecyclePolicy()
            p.hfpChanged(active: true, now: 0)
            p.sessionEnded(kind, now: 50)
            if SessionLifecyclePolicy.hfpRecoverableEnds.contains(kind) {
                XCTAssertEqual(p.decide(.conversationPaused, conversationLive: true, now: 200), .createNow, kind.rawValue)
            } else {
                XCTAssertEqual(p.decide(.conversationPaused, conversationLive: true, now: 200), .refused(reason: "hfp_active"),
                               "\(kind.rawValue) must wait for HFP to drop")
            }
        }
        XCTAssertEqual(SessionLifecyclePolicy.hfpRecoverableEnds, [.glassesEnded, .disconnected])
    }

    /// Patch M2 K1: with no end at all, an automatic create still waits; a deliberate Reconnect lens
    /// (the founder's act) may create once HFP is steady.
    func testNoEndAtAllKeepsTheOldRefusalForAutomaticOnly() {
        var p = SessionLifecyclePolicy()
        p.hfpChanged(active: true, now: 0)
        XCTAssertEqual(p.decide(.talk, conversationLive: true, now: 100), .refused(reason: "hfp_active"))
        XCTAssertEqual(p.decide(.manualReconnect, conversationLive: true, now: 100), .createNow)
    }

    func testHFPMustBeSteady() {
        var p = m1Policy()
        p.hfpChanged(active: false, now: 115)
        p.hfpChanged(active: true, now: 116)
        assertAfter(p.decide(.conversationPaused, conversationLive: true, now: 118), 6, "hfp_steady")
        XCTAssertEqual(p.decide(.conversationPaused, conversationLive: true, now: 124), .createNow)
    }

    func testRecoveryBudgetIsTwoPerWindowAndDeliberateIsExempt() {
        var p = m1Policy()
        p.noteCreate(.conversationPaused, now: 111.1)
        p.sessionStarted(now: 111.2)
        p.sessionEnded(.glassesEnded, now: 120)                  // young: streak 1 -> 30 s gap
        assertAfter(p.decide(.conversationPaused, conversationLive: true, now: 130), 20, "hfp_recovery_gap")
        p.noteCreate(.conversationPaused, now: 150)
        p.sessionStarted(now: 150.1)
        p.sessionEnded(.glassesEnded, now: 160)
        XCTAssertEqual(p.hfpRecoveriesUsed(now: 160), 2)
        XCTAssertEqual(p.decide(.conversationPaused, conversationLive: true, now: 400), .refused(reason: "hfp_recovery_spent"))
        // A deliberate Reconnect lens skips the recovery budget (never the steady/gap rules).
        XCTAssertEqual(p.decide(.manualReconnect, conversationLive: true, now: 400), .createNow)
        // The window frees the budget.
        XCTAssertEqual(p.decide(.conversationPaused, conversationLive: true, now: 711.2), .createNow)
    }

    func testGapBacksOffAndAHealthyRecoveryResetsIt() {
        var p = m1Policy()
        XCTAssertEqual(p.hfpRecoveryGap, 5, "s1023 L1a: after a healthy device end")
        p.noteCreate(.conversationPaused, now: 111.1)
        XCTAssertTrue(p.currentCreatedWithHFP)
        p.sessionStarted(now: 111.2)
        p.sessionEnded(.glassesEnded, now: 115)
        XCTAssertEqual(p.hfpRecoveryStreak, 1)
        XCTAssertEqual(p.hfpRecoveryGap, 30)
        XCTAssertFalse(p.currentCreatedWithHFP)
        var q = p
        q.noteCreate(.conversationPaused, now: 150)
        q.sessionStarted(now: 150)
        q.sessionEnded(.glassesEnded, now: 155)
        XCTAssertEqual(q.hfpRecoveryGap, 90)
        p.noteCreate(.conversationPaused, now: 150)
        p.sessionStarted(now: 150)
        p.sessionEnded(.glassesEnded, now: 300)                  // lived 150 s: healthy
        XCTAssertEqual(p.hfpRecoveryStreak, 0)
        // s1023 CR-2: the young fast recovery (111.1-115) tripped the breaker: 10 s, not 5, for the rest of the run.
        XCTAssertTrue(p.fastRecoveryDisarmed)
        XCTAssertEqual(p.hfpRecoveryGap, 10)
    }

    func testAFailedRecoveryCreateWaitsForHFPToDrop() {
        var p = m1Policy()
        p.noteCreate(.conversationPaused, now: 111.1)
        p.sessionEnded(.stoppedNoReason, now: 113)               // never reached .started
        XCTAssertEqual(p.hfpRecoveryStreak, 1)
        XCTAssertEqual(p.decide(.conversationPaused, conversationLive: true, now: 500), .refused(reason: "hfp_active"))
        p.hfpChanged(active: false, now: 600)
        assertAfter(p.decide(.conversationPaused, conversationLive: true, now: 601), 2, "hfp_quiet")
        XCTAssertEqual(p.decide(.conversationPaused, conversationLive: true, now: 603), .createNow)
    }

    func testDisplayAppDownIsNotEligible() {
        var p = m1Policy()
        p.dwaReported(false, now: 100)
        XCTAssertEqual(p.decide(.conversationPaused, conversationLive: true, now: 200), .refused(reason: "hfp_active"))
        var q = m1Policy()
        q.dwaReported(true, now: 50)
        XCTAssertEqual(q.decide(.conversationPaused, conversationLive: true, now: 111.2), .createNow)
    }

    func testGeneralSafetyRulesStillApply() {
        // Three automatic creates before HFP came up: the general budget still refuses. (F2-1a: the session ends
        // young, so its entry is not refunded.)
        var p = SessionLifecyclePolicy()
        for t in [1.0, 2, 3] { p.noteCreate(.deviceReady, now: t) }
        p.sessionStarted(now: 95)
        p.hfpChanged(active: true, now: 8.9)
        p.sessionEnded(.glassesEnded, now: 101.1)
        XCTAssertEqual(p.hfpRecoveriesUsed(now: 111.2), 0)
        XCTAssertEqual(p.budgetUsed(now: 111.2), 3)
        XCTAssertEqual(p.decide(.conversationPaused, conversationLive: true, now: 111.2), .refused(reason: "budget_spent"))
        var d = m1Policy()
        d.donChanged(doffed: true)
        XCTAssertEqual(d.decide(.conversationPaused, conversationLive: true, now: 200), .refused(reason: "doffed"))
        var b = m1Policy()
        b.blockingError = "thermalCritical"
        XCTAssertEqual(b.decide(.conversationPaused, conversationLive: true, now: 200), .refused(reason: "blocking_error"))
    }

    func testStopsStillNeedHFPQuiet() {
        let p = m1Policy()
        XCTAssertFalse(p.mayStopSession(now: 500), "the HFP recovery never relaxes the stop rule")
    }

    func testPlainWords() {
        let p = m1Policy()
        // s1023 L1a: 5 s after this healthy device end (101.1).
        XCTAssertEqual(p.nextCreateText(conversationLive: true, now: 102, clock: { _ in "" }), "in 5 s (lens coming back)")
        for reason in ["hfp_steady", "hfp_recovery_gap", "hfp_recovery_spent", "hfp_active", "link_steady", "flapping"] {
            let text = LensReconnectCopy.refusal(reason)
            for banned in ["DWA", "DAT", "HFP", "error", "Error", "_"] {
                XCTAssertFalse(text.contains(banned), "\(reason): \(text)")
            }
        }
    }
}

// Patch M2 K1, K3, K5 (audit-connection C2, C5, C7; FIX_PLAN M2-C). Pure logic only; nothing here
// says the glasses accept a create with HFP up (only the founder's re-test can).
final class M2LifecyclePolicyTests: XCTestCase {
    private func assertAfter(_ d: SessionCreateDecision, _ seconds: Double, _ reason: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        guard case .after(let s, let r) = d else { return XCTFail("expected after(\(reason)), got \(d)", file: file, line: line) }
        XCTAssertEqual(r, reason, file: file, line: line)
        XCTAssertEqual(s, seconds, accuracy: 1e-6, file: file, line: line)
    }

    /// 7724108a: created at 6.2, HFP up at 9.3, the link dropped with the session at 11.3 (kind
    /// `disconnected`), came back at 18.4 and 25.8 (each died), back and steady at 36.0, HFP up at 36.2.
    /// s1025 quality (G1): two of its drops are modelled (11.3 and 19.2; the third makes it flapping, tested elsewhere),
    /// so it is not a clean link return and the M2 waits (HFP steady 8 s, link steady 15 s) are what it tests.
    private func disconnectedWithHFPUp() -> SessionLifecyclePolicy {
        var p = SessionLifecyclePolicy()
        p.noteCreate(.talk, now: 6.2)
        p.sessionStarted(now: 6.3)
        p.hfpChanged(active: true, now: 9.3)
        p.linkChanged(connected: false, now: 11.3)
        p.sessionEnded(.disconnected, now: 11.3)
        p.hfpChanged(active: false, now: 11.6)
        p.linkChanged(connected: true, now: 18.4)
        p.linkChanged(connected: false, now: 19.2)
        p.linkChanged(connected: true, now: 36.0)
        p.hfpChanged(active: true, now: 36.2)
        XCTAssertFalse(p.cleanLinkReturn)
        return p
    }

    // MARK: K1

    func testDisconnectedPlusHFPUpEightSecondsGivesCreate() {
        let p = disconnectedWithHFPUp()
        assertAfter(p.decide(.linkBack, conversationLive: true, now: 36.7), 7.5, "hfp_steady")
        assertAfter(p.decide(.linkBack, conversationLive: true, now: 44.2), 6.8, "link_steady")
        XCTAssertEqual(p.decide(.linkBack, conversationLive: true, now: 51.0), .createNow)
        XCTAssertEqual(p.hfpRecoveryDecision(.sessionEnded, conversationLive: true, now: 51.0), .createNow)
        XCTAssertNil(p.hfpRecoveryDecision(.sessionEnded, conversationLive: false, now: 51.0), "never without a conversation")
    }

    func testLinkMustBeUpForAnAutomaticRecovery() {
        var p = disconnectedWithHFPUp()
        p.linkChanged(connected: false, now: 60)
        XCTAssertNil(p.hfpRecoveryDecision(.sessionEnded, conversationLive: true, now: 70))
        XCTAssertNil(p.linkSteadySeconds(now: 70))
        p.linkChanged(connected: true, now: 80)
        XCTAssertEqual(p.linkSteadySeconds(now: 81) ?? 0, 1, accuracy: 1e-9)
    }

    func testTheM1DeviceEndNeedsASteadyLinkToo() {
        var p = SessionLifecyclePolicy()
        p.noteCreate(.linkBack, now: 1.4)
        p.sessionStarted(now: 1.5)
        p.hfpChanged(active: true, now: 8.9)
        XCTAssertEqual(p.linkSteadySeconds(now: 9), .infinity, "up since launch")
        p.linkChanged(connected: false, now: 90)
        p.linkChanged(connected: true, now: 95)
        p.sessionEnded(.glassesEnded, now: 101.1)
        assertAfter(p.decide(.sessionEnded, conversationLive: true, now: 101.2), 8.8, "link_steady")
        XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: 111.2), .createNow)
    }

    func testDeliberateReconnectWithHFPUpAfterAnyEndKind() {
        for kind in SessionEndKind.allCases where kind != .dwaUnavailable {
            var p = SessionLifecyclePolicy()
            p.hfpChanged(active: true, now: 0)
            p.sessionEnded(kind, now: 50)
            XCTAssertEqual(p.decide(.manualReconnect, conversationLive: true, now: 100), .createNow, kind.rawValue)
            XCTAssertEqual(p.decide(.resumeOnGlasses, conversationLive: false, now: 100), .createNow, kind.rawValue)
            XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: 100),
                           SessionLifecyclePolicy.hfpRecoverableEnds.contains(kind) ? .createNow : .refused(reason: "hfp_active"),
                           kind.rawValue)
        }
        var q = SessionLifecyclePolicy()
        q.sessionEnded(.stoppedNoReason, now: 0)
        q.hfpChanged(active: true, now: 20)
        assertAfter(q.decide(.manualReconnect, conversationLive: true, now: 22), 6, "hfp_steady")
        var d = SessionLifecyclePolicy()
        d.hfpChanged(active: true, now: 0)
        d.donChanged(doffed: true)
        XCTAssertEqual(d.decide(.manualReconnect, conversationLive: true, now: 100), .refused(reason: "doffed"),
                       "the safety rules still apply")
        var m = SessionLifecyclePolicy()
        m.hfpChanged(active: true, now: 0)
        m.sessionEnded(.stoppedNoReason, now: 95)
        assertAfter(m.decide(.manualReconnect, conversationLive: true, now: 100), 5, "min_gap")
    }

    // MARK: K3

    func testBudgetSpentThenFiveMinutesLaterGivesCreate() {
        // F2-1: every session here ends young (< 60 s, a device end), so no entry is refunded; the first create is
        // automatic (a Talk is no longer budgeted).
        var p = SessionLifecyclePolicy()
        p.noteCreate(.appForeground, now: 0)
        p.sessionStarted(now: 90)
        p.hfpChanged(active: true, now: 5)
        for (i, end) in [100.0, 150].enumerated() {
            p.sessionEnded(.glassesEnded, now: end)
            p.noteCreate(.sessionEnded, now: end + 30)
            p.sessionStarted(now: end + 30.1)
            XCTAssertEqual(p.hfpRecoveriesUsed(now: end + 31), i + 1)
        }
        p.sessionEnded(.glassesEnded, now: 200)                      // a 3rd device end in 5 min
        XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: 400), .refused(reason: "hfp_recovery_spent"))
        XCTAssertEqual(p.budgetUsed(now: 400), 3)
        // Five minutes after the last automatic create (180): one more recovery, past both budgets.
        XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: 479), .refused(reason: "hfp_recovery_spent"))
        XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: 480), .createNow)
        p.noteCreate(.sessionEnded, now: 480)
        XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: 481), .refused(reason: "hfp_recovery_spent"),
                       "one per 5 min")
        XCTAssertEqual(p.trickleFreesAt(now: 481), 780)
        XCTAssertTrue(p.nextCreateText(conversationLive: true, now: 481, clock: { _ in "later" }).contains("lens retries used"))
    }

    func testTheTrickleIsOnlyForTheHFPRecovery() {
        var p = SessionLifecyclePolicy()
        for t in [0.0, 1, 2] { p.noteCreate(.deviceReady, now: t) }
        p.sessionEnded(.glassesEnded, now: 3)
        XCTAssertEqual(p.decide(.deviceReady, conversationLive: true, now: 400), .refused(reason: "budget_spent"),
                       "HFP down: the general budget is unchanged")
    }

    func testSessionEndedTriggerIsAutomatic() {
        XCTAssertFalse(CreateTrigger.sessionEnded.isDeliberate)
        XCTAssertEqual(CreateTrigger(rawValue: "sessionEnded"), .sessionEnded)
    }

    func testFloorWaitGivesUpThenRearmsThirtySecondsLater() {
        var w = HFPRecoveryFloorWait()
        for i in 1...HFPRecoveryFloorWait.maxWaits {
            XCTAssertEqual(w.floorBusy(endAt: 100), .recheck(after: 2, waits: i))
        }
        XCTAssertEqual(w.floorBusy(endAt: 100), .rearm(after: 30), "never parks until HFP drops")
        XCTAssertEqual(w.floorBusy(endAt: 100), .recheck(after: 2, waits: 1), "the re-armed wait counts afresh")
        _ = w.floorBusy(endAt: 100)
        XCTAssertEqual(w.floorBusy(endAt: 200), .recheck(after: 2, waits: 1), "a new end starts a new count")
        w.reset()
        XCTAssertEqual(w.waits, 0)
    }

    // MARK: K5

    func testThreeDropsInSixtySecondsGivesRefusedFlapping() {
        var p = SessionLifecyclePolicy()
        XCTAssertFalse(p.linkChanged(connected: false, now: 11.3))
        p.linkChanged(connected: true, now: 18.4)
        XCTAssertFalse(p.linkChanged(connected: false, now: 19.2))
        p.linkChanged(connected: true, now: 25.8)
        XCTAssertTrue(p.linkChanged(connected: false, now: 26.6), "the third drop starts the hold")
        p.linkChanged(connected: true, now: 36.0)
        XCTAssertTrue(p.isFlapping(now: 36.0))
        for trigger in CreateTrigger.allCases where !trigger.isDeliberate {
            XCTAssertEqual(p.decide(trigger, conversationLive: true, now: 40), .refused(reason: "flapping"), trigger.rawValue)
        }
        XCTAssertEqual(p.decide(.manualReconnect, conversationLive: true, now: 40), .createNow, "deliberate acts still pass")
        XCTAssertEqual(p.flapHoldRemaining(now: 40) ?? 0, 46.6, accuracy: 1e-9)
        XCTAssertFalse(p.isFlapping(now: 86.6))
        XCTAssertEqual(p.decide(.linkBack, conversationLive: true, now: 86.7), .createNow)
    }

    func testTwoDropsOrSpreadOutDropsAreNotFlapping() {
        var p = SessionLifecyclePolicy()
        p.linkChanged(connected: false, now: 0)
        p.linkChanged(connected: true, now: 1)
        p.linkChanged(connected: false, now: 30)
        p.linkChanged(connected: true, now: 31)
        XCTAssertFalse(p.isFlapping(now: 31))
        XCTAssertFalse(p.linkChanged(connected: false, now: 61), "the first drop left the 60 s window")
        XCTAssertFalse(p.isFlapping(now: 62))
        XCTAssertNil(p.flapHoldRemaining(now: 62))
        // A further drop inside the hold extends it but is not a new start.
        p.linkChanged(connected: true, now: 62)
        XCTAssertTrue(p.linkChanged(connected: false, now: 63))
        p.linkChanged(connected: true, now: 64)
        XCTAssertFalse(p.linkChanged(connected: false, now: 70))
        XCTAssertEqual(p.flapHoldRemaining(now: 70) ?? 0, 60, accuracy: 1e-9)
    }

    func testRefusalCopyNeverSaysPause() {
        for reason in ["hfp_active", "hfp_recovery_spent", "flapping", "link_steady"] {
            let text = LensReconnectCopy.refusal(reason)
            XCTAssertFalse(text.lowercased().contains("pause"), "\(reason): \(text)")
        }
        XCTAssertTrue(LensReconnectCopy.refusal("flapping").contains("Fold and unfold"))
    }
}
