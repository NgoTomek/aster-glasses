// s1023 lens track (docs/s1023/lens-design.md and its Critique CR-1 to CR-12): faster lens recovery after the glasses
// end a session (L1a, one strike CR-2; no HFP-budget refund CR-3), the floor's free edge (L1b), the foreground gate
// (L2, HANDOFF open bug 2) and the idle frame's settle (L2c). Pure logic only. Timelines are synthetic numbers that
// mirror the saved phone logs (seconds since the boot's first record, event names and states only): boot 28e1db9f
// (23 Oct 21:39) and boot b79d3088 (3 Oct 11:08). No ids, no text. Nothing here says the glasses accept a create 5 s
// after a device end, or that a background display start on an unlocked phone brings Aster forward [HW].

import XCTest

private func assertAfter(_ d: SessionCreateDecision, _ seconds: Double, _ reason: String, accuracy: Double = 1e-6,
                         file: StaticString = #filePath, line: UInt = #line) {
    guard case .after(let s, let r) = d else { return XCTFail("expected after(\(reason)), got \(d)", file: file, line: line) }
    XCTAssertEqual(r, reason, file: file, line: line)
    XCTAssertEqual(s, seconds, accuracy: accuracy, file: file, line: line)
}

final class S1023RecoveryPolicyTests: XCTestCase {
    /// A conversation's session (Talk create at 0, started 0.1, HFP up at 5) that the glasses end at `endAt`.
    private func deviceEnd(at endAt: Double = 100, kind: SessionEndKind = .glassesEnded, started: Bool = true)
        -> SessionLifecyclePolicy {
        var p = SessionLifecyclePolicy()
        p.noteCreate(.talk, now: 0)
        if started { p.sessionStarted(now: 0.1) }
        p.conversationBegan()
        p.hfpChanged(active: true, now: 5)
        p.sessionEnded(kind, now: endAt)
        return p
    }

    /// 28e1db9f, 23 Oct 21:52:12: the only in-conversation loss of the passing session (lens down 11.4 s).
    func testTheHealthyDeviceEndAt2152ComesBackAfterFiveSeconds() {
        var p = SessionLifecyclePolicy()
        // Launch: the link-back create failed at start ("No eligible device"); the wear sensor read doffed, then donned.
        p.noteCreate(.linkBack, now: 0.327)
        p.sessionEnded(.stoppedNoReason, now: 0.328)
        p.donChanged(doffed: true)
        p.donChanged(doffed: false)
        // The auto-return session (never displayed), ended by the glasses after 35.4 s.
        p.noteCreate(.deviceReady, now: 10.411)
        p.sessionStarted(now: 10.699)
        p.sessionEnded(.glassesEnded, now: 46.058)
        // The wearer's Talk, the conversation, HFP up 3 s later.
        p.noteCreate(.talk, now: 88.971)
        p.sessionStarted(now: 89.062)
        p.conversationBegan()
        p.hfpChanged(active: true, now: 92.082)
        // 21:52:12.08: the glasses ended it after 650.9 s (display started, link up, donned, hinge open, phone locked).
        p.sessionEnded(.glassesEnded, now: 739.939)
        XCTAssertEqual(p.lastEndedLifetime ?? 0, 650.877, accuracy: 1e-6)
        XCTAssertTrue(p.healthyDeviceEnd)
        XCTAssertTrue(p.fastRecoveryArmed)
        // The installed build answered after(9.99, hfp_recovery_gap) here and created at 750.005.
        assertAfter(p.decide(.sessionEnded, conversationLive: true, now: 739.949), 4.990, "hfp_recovery_gap")
        XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: 744.95), .createNow)
        XCTAssertEqual(p.budgetUsed(now: 744.95), 0)
        // The floor was free (listening since before the end): lens down ~5.0 + 0.19 start + 1.14 display = ~6.4 s.
        XCTAssertTrue(ConversationFloor.isFree(.listening))
    }

    /// b79d3088, 3 Oct (the failing F2 session), in the RECORDED world: the creates, starts and ends the phone logged.
    /// The first device end takes the fast path; its recovery session lived only 9.2 s (the conversation ended, the idle
    /// frame restarted the display 78 ms after its stop), which trips the one-strike breaker (CR-2): the second end gets
    /// the 10 s gap, and the young recovery session after it backs off to 30 s exactly as before.
    func testThreeOctoberEndsReplay() {
        var p = SessionLifecyclePolicy()
        p.noteCreate(.linkBack, now: 0.166)
        p.sessionEnded(.stoppedNoReason, now: 0.168)
        p.noteCreate(.deviceReady, now: 10.228)
        p.sessionStarted(now: 10.678)
        p.conversationBegan()
        p.hfpChanged(active: true, now: 13.695)
        // 11:10:33.24: ended by the glasses after 139.2 s.
        p.sessionEnded(.glassesEnded, now: 149.878)
        assertAfter(p.decide(.sessionEnded, conversationLive: true, now: 149.892), 4.986, "hfp_recovery_gap")
        XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: 154.928), .createNow)
        // The recorded recovery (11:10:51.53) was made while the fast path was armed.
        p.noteCreate(.sessionEnded, now: 168.169)
        XCTAssertTrue(p.currentFastRecovery)
        p.sessionStarted(now: 169.709)
        XCTAssertNil(p.displayStartFinished(ok: true), "its display started")
        p.hfpChanged(active: false, now: 175.668)
        p.conversationFinished()
        p.sessionEnded(.glassesEnded, now: 178.918)
        XCTAssertTrue(p.fastRecoveryDisarmed)
        XCTAssertEqual(p.fastRecoveryDisarmedWhy, "ended_young")
        // Two idle sessions after dons; the second one carries the next conversation.
        p.noteCreate(.donned, now: 703.388)
        p.sessionStarted(now: 703.508)
        p.sessionEnded(.glassesEnded, now: 737.919)
        p.noteCreate(.donned, now: 773.647)
        p.sessionStarted(now: 774.185)
        p.conversationBegan()
        p.hfpChanged(active: true, now: 821.432)
        // 11:21:58.28: ended by the glasses after 60.7 s: healthy, but the breaker holds for the rest of the run.
        p.sessionEnded(.glassesEnded, now: 834.914)
        XCTAssertTrue(p.healthyDeviceEnd)
        XCTAssertFalse(p.fastRecoveryArmed)
        assertAfter(p.decide(.sessionEnded, conversationLive: true, now: 834.914), 10, "hfp_recovery_gap")
        // The recorded recovery at 11:22:24.79 lived 40.2 s: the streak backs off to 30 s (unchanged).
        p.noteCreate(.sessionEnded, now: 861.428)
        XCTAssertFalse(p.currentFastRecovery)
        p.sessionStarted(now: 864.312)
        p.sessionEnded(.glassesEnded, now: 904.552)
        XCTAssertEqual(p.hfpRecoveryStreak, 1)
        assertAfter(p.decide(.sessionEnded, conversationLive: true, now: 904.563), 29.989, "hfp_recovery_gap")
    }

    /// CR-2: DIAGNOSIS W1's shape (a 132 s session with the display started and HFP up ends by device; a re-create 2.6 s
    /// later wedged the display app). The fast path runs once; a failed first display start turns it off for the run.
    func testW1ShapeTakesTheFastPathOnceThenDisarms() {
        var p = SessionLifecyclePolicy()
        p.noteCreate(.talk, now: 0)
        p.sessionStarted(now: 0.2)
        p.conversationBegan()
        p.hfpChanged(active: true, now: 12.6)
        p.sessionEnded(.glassesEnded, now: 132.6)
        assertAfter(p.decide(.sessionEnded, conversationLive: true, now: 132.6), 5, "hfp_recovery_gap")
        XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: 137.6), .createNow)
        p.noteCreate(.sessionEnded, now: 137.6)
        p.sessionStarted(now: 137.8)
        XCTAssertEqual(p.displayStartFinished(ok: false), "display_start_failed")
        XCTAssertTrue(p.fastRecoveryDisarmed)
        XCTAssertNil(p.displayStartFinished(ok: false), "only the first start counts, and the breaker trips once")
        // The session lives on and is ended by the glasses much later: healthy, yet the 10 s gap applies.
        p.sessionEnded(.glassesEnded, now: 900)
        XCTAssertTrue(p.healthyDeviceEnd)
        assertAfter(p.decide(.sessionEnded, conversationLive: true, now: 900), 10, "hfp_recovery_gap")
        // The next recovery dies young: 30 s, as the M1 back-off always did.
        p.noteCreate(.sessionEnded, now: 910)
        p.sessionStarted(now: 910.2)
        p.sessionEnded(.glassesEnded, now: 920)
        assertAfter(p.decide(.sessionEnded, conversationLive: true, now: 920), 30, "hfp_recovery_gap")
    }

    /// CR-2: the breaker's three strikes, and what is not one (the app's own stop, a fold; s1025 r3: the glasses coming
    /// off).
    func testTheBreakerTripsOnAYoungEndOrADWAFaultButNotOnTheAppsStopOrAFold() {
        func fastSession() -> SessionLifecyclePolicy {
            var p = deviceEnd()
            p.noteCreate(.sessionEnded, now: 105)
            p.sessionStarted(now: 105.2)
            XCTAssertTrue(p.currentFastRecovery)
            return p
        }
        var requested = fastSession()
        requested.sessionEnded(.requested, now: 110)
        XCTAssertFalse(requested.fastRecoveryDisarmed, "the app's own stop")
        var folded = fastSession()
        folded.sessionEnded(.folded, now: 110)
        XCTAssertFalse(folded.fastRecoveryDisarmed, "the wearer folded")
        var doffed = fastSession()
        doffed.sessionEnded(.doffed, now: 110)
        // s1025 r3 (T1): the glasses coming off is the wearer's act, like a fold (s1023 counted it: "a doff reading may be
        // wrong"). A young end with the glasses on still trips it (Quality25OctLensReturnTests).
        XCTAssertFalse(doffed.fastRecoveryDisarmed, "the wearer took them off")
        var neverStarted = deviceEnd()
        neverStarted.noteCreate(.sessionEnded, now: 105)
        neverStarted.sessionEnded(.stoppedNoReason, now: 120)
        XCTAssertEqual(neverStarted.fastRecoveryDisarmedWhy, "ended_young", "a failed fast create")
        var dwa = fastSession()
        dwa.dwaReported(false, now: 106)
        XCTAssertEqual(dwa.fastRecoveryDisarmedWhy, "dwa_unreachable")
        var lived = fastSession()
        XCTAssertNil(lived.displayStartFinished(ok: true))
        lived.sessionEnded(.glassesEnded, now: 200)
        XCTAssertFalse(lived.fastRecoveryDisarmed, "a fast recovery that lived keeps the fast path")
        XCTAssertEqual(lived.hfpRecoveryGap, SessionLifecyclePolicy.healthyEndRecoveryGap)
    }

    func testFastGapNeedsAGlassesEndOfASessionThatLived() {
        // Lived 59.9 s: not healthy, the M1 gap.
        let young = deviceEnd(at: 60)
        XCTAssertFalse(young.healthyDeviceEnd)
        assertAfter(young.decide(.sessionEnded, conversationLive: true, now: 60), 10, "hfp_recovery_gap")
        // Never started.
        let never = deviceEnd(at: 70, started: false)
        XCTAssertNil(never.lastEndedLifetime)
        XCTAssertFalse(never.healthyDeviceEnd)
        // A session that lived but did not end by device: the link drop keeps 10 s; the others keep waiting for HFP.
        let link = deviceEnd(kind: .disconnected)
        XCTAssertFalse(link.healthyDeviceEnd)
        assertAfter(link.decide(.sessionEnded, conversationLive: true, now: 100), 10, "hfp_recovery_gap")
        for kind in [SessionEndKind.folded, .doffed, .stoppedNoReason, .dwaUnavailable, .requested] {
            let p = deviceEnd(kind: kind)
            XCTAssertFalse(p.healthyDeviceEnd, kind.rawValue)
            XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: 105), .refused(reason: "hfp_active"), kind.rawValue)
        }
        // Healthy: 5 s.
        let healthy = deviceEnd()
        assertAfter(healthy.decide(.sessionEnded, conversationLive: true, now: 100), 5, "hfp_recovery_gap")
        XCTAssertEqual(healthy.decide(.sessionEnded, conversationLive: true, now: 105), .createNow)
    }

    func testFastGapOnlyWhileHFPIsUpAndSteady() {
        // HFP went down 0.19 s after the end (a pause, an interruption, a call): every 10 s rule stays.
        var down = deviceEnd()
        down.hfpChanged(active: false, now: 100.19)
        XCTAssertFalse(down.fastRecoveryArmed)
        assertAfter(down.decide(.sessionEnded, conversationLive: true, now: 101), 2.19, "hfp_quiet")
        assertAfter(down.decide(.sessionEnded, conversationLive: true, now: 103.5), 6.5, "min_gap")
        XCTAssertEqual(down.decide(.sessionEnded, conversationLive: true, now: 110), .createNow)
        // HFP changed 3 s before the end: it must be steady 8 s first.
        var flip = SessionLifecyclePolicy()
        flip.noteCreate(.talk, now: 0)
        flip.sessionStarted(now: 0.1)
        flip.conversationBegan()
        flip.hfpChanged(active: true, now: 5)
        flip.hfpChanged(active: false, now: 95)
        flip.hfpChanged(active: true, now: 97)
        flip.sessionEnded(.glassesEnded, now: 100)
        assertAfter(flip.decide(.sessionEnded, conversationLive: true, now: 100), 5, "hfp_steady")
        XCTAssertEqual(flip.decide(.sessionEnded, conversationLive: true, now: 105), .createNow)
        // No conversation: never an HFP-up create.
        XCTAssertEqual(deviceEnd().decide(.sessionEnded, conversationLive: false, now: 200), .refused(reason: "hfp_active"))
    }

    func testFastGapKeepsEverySafetyRule() {
        var blocked = deviceEnd()
        blocked.blockingError = "thermalCritical"
        XCTAssertEqual(blocked.decide(.sessionEnded, conversationLive: true, now: 105), .refused(reason: "blocking_error"))
        var dwa = deviceEnd()
        dwa.dwaReported(false, now: 101)
        XCTAssertEqual(dwa.decide(.sessionEnded, conversationLive: true, now: 105), .refused(reason: "hfp_active"),
                       "a display app known to be down is never recovered with HFP up")
        var doffed = deviceEnd()
        doffed.donChanged(doffed: true)
        XCTAssertEqual(doffed.decide(.sessionEnded, conversationLive: true, now: 105), .refused(reason: "doffed"))
        var flapping = deviceEnd()
        for (t, up) in [(100.5, false), (101, true), (101.5, false), (102, true), (102.5, false), (103, true)] {
            flapping.linkChanged(connected: up, now: t)
        }
        XCTAssertEqual(flapping.decide(.sessionEnded, conversationLive: true, now: 105), .refused(reason: "flapping"))
        var link = deviceEnd()
        link.linkChanged(connected: false, now: 100.5)
        link.linkChanged(connected: true, now: 101)
        assertAfter(link.decide(.sessionEnded, conversationLive: true, now: 105), 11, "link_steady")
        // The general budget: three young automatic creates before the conversation.
        var budget = SessionLifecyclePolicy()
        for t in [1.0, 2, 3] {
            budget.noteCreate(.deviceReady, now: t)
            budget.sessionStarted(now: t)
            budget.sessionEnded(.glassesEnded, now: t + 0.5)
        }
        budget.noteCreate(.talk, now: 4)
        budget.sessionStarted(now: 4.1)
        budget.conversationBegan()
        budget.hfpChanged(active: true, now: 6)
        budget.sessionEnded(.glassesEnded, now: 100)
        XCTAssertTrue(budget.fastRecoveryArmed)
        XCTAssertEqual(budget.decide(.sessionEnded, conversationLive: true, now: 105), .refused(reason: "budget_spent"))
    }

    /// CR-3: the design's HFP-budget refund (L1c) was dropped: recovery sessions that lived still spend it, so glasses that
    /// end every session after ~60-70 s cannot be re-created every minute (#231 / #292 cycling).
    func testHealthyRecoveriesStillSpendTheHFPBudget() {
        var p = deviceEnd()
        for (create, end) in [(105.0, 200.0), (205.0, 300.0)] {
            XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: create), .createNow)
            p.noteCreate(.sessionEnded, now: create)
            p.sessionStarted(now: create + 0.2)
            p.sessionEnded(.glassesEnded, now: end)
            XCTAssertFalse(p.fastRecoveryDisarmed, "both lived")
        }
        XCTAssertEqual(p.hfpRecoveriesUsed(now: 305), 2)
        XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: 305), .refused(reason: "hfp_recovery_spent"))
        // The 5-minute trickle still lets one more through (Patch M2 K3).
        XCTAssertEqual(p.decide(.sessionEnded, conversationLive: true, now: 505), .createNow)
    }

    func testDecisionWordsAreUnchanged() {
        let p = deviceEnd()
        XCTAssertEqual(p.nextCreateText(conversationLive: true, now: 102, clock: { _ in "" }), "in 3 s (lens coming back)")
    }
}

final class S1023FloorEdgeTests: XCTestCase {
    func testFloorMappingMatchesTheOldClosure() {
        let busy: [VoiceState] = [.hearing, .thinking, .speaking, .connecting, .looking(topic: "x")]
        var free: [VoiceState] = [.off, .listening, .working(topic: "x"), .standby, .reconnecting(attempt: 1, of: 3), .offline]
        free += PauseCause.allCases.map { .paused($0) }
        free += EndCause.allCases.map { .ended($0) }
        for v in busy { XCTAssertFalse(ConversationFloor.isFree(v), v.logName) }
        for v in free { XCTAssertTrue(ConversationFloor.isFree(v), v.logName) }
    }

    func testFloorFreedAnswersAnOutstandingWaitOnce() {
        var w = HFPRecoveryFloorWait()
        XCTAssertFalse(w.floorFreed(), "nothing outstanding")
        XCTAssertEqual(w.floorBusy(endAt: 100), .recheck(after: 2, waits: 1))
        XCTAssertTrue(w.floorFreed())
        XCTAssertFalse(w.floorFreed(), "once per wait")
        XCTAssertEqual(w.floorBusy(endAt: 100), .recheck(after: 2, waits: 2), "busy again by the re-ask: one more wait")
        w.reset()
        XCTAssertFalse(w.floorFreed())
        XCTAssertEqual(w.waits, 0)
        XCTAssertEqual(w.floorBusy(endAt: 200), .recheck(after: 2, waits: 1), "a new end counts afresh")
        // The re-arm after 45 waits is unchanged, and a free moment still answers it.
        var long = HFPRecoveryFloorWait()
        for _ in 1...HFPRecoveryFloorWait.maxWaits { _ = long.floorBusy(endAt: 300) }
        XCTAssertEqual(long.floorBusy(endAt: 300), .rearm(after: 30))
        XCTAssertTrue(long.floorFreed())
    }

    /// GlassesSession's floor glue over the pure parts: from `allowedAt` (the policy's first `.createNow`), a busy floor
    /// waits (`floorBusy`, re-checked 2 s later plus the ~54 ms the log shows), and with `freeEdges` the first free
    /// voice-state edge answers the wait at once (L1b). Returns the create time.
    private func firstCreate(endAt: Double, allowedAt: Double, states: [(Double, VoiceState)], freeEdges: Bool) -> Double? {
        func voice(at t: Double) -> VoiceState { states.last { $0.0 <= t }?.1 ?? .listening }
        var w = HFPRecoveryFloorWait()
        var t = allowedAt
        while t < endAt + 120 {
            if ConversationFloor.isFree(voice(at: t)) { return t }
            _ = w.floorBusy(endAt: endAt)
            let tick = t + HFPRecoveryFloorWait.recheck + 0.054
            if freeEdges, let edge = states.first(where: { $0.0 > t && $0.0 < tick && ConversationFloor.isFree($0.1) }),
               w.floorFreed() {
                t = edge.0
            } else {
                t = tick
            }
        }
        return nil
    }

    /// b79d3088's logged conversation states around both in-conversation losses (voice-state codes only).
    private let first: [(Double, VoiceState)] = [
        (147.218, .hearing), (148.904, .thinking), (148.922, .hearing), (151.130, .thinking), (152.099, .speaking),
        (155.561, .listening), (156.638, .speaking), (157.361, .hearing), (160.503, .thinking), (160.627, .hearing),
        (162.541, .thinking), (163.147, .speaking), (167.334, .listening), (169.295, .thinking), (169.400, .speaking),
    ]
    private let second: [(Double, VoiceState)] = [
        (831.753, .hearing), (833.924, .thinking), (835.071, .speaking), (838.850, .listening), (841.244, .hearing),
        (845.617, .thinking), (846.470, .speaking), (855.538, .listening), (856.354, .speaking), (856.455, .listening),
        (857.069, .speaking), (860.307, .listening), (861.902, .hearing), (865.331, .thinking), (866.151, .speaking),
    ]

    func testThreeOctoberFloorReplay() throws {
        // The installed build (10 s gap, 2 s ticks): the model lands on the recorded creates (11:10:51.53, 11:22:24.79).
        let old1 = try XCTUnwrap(firstCreate(endAt: 149.878, allowedAt: 159.947, states: first, freeEdges: false))
        XCTAssertEqual(old1, 168.166, accuracy: 0.02)
        let old2 = try XCTUnwrap(firstCreate(endAt: 834.914, allowedAt: 844.977, states: second, freeEdges: false))
        XCTAssertEqual(old2, 861.427, accuracy: 0.03)
        // s1023: the 5 s gap (+50 ms task latency), then the first free moment: 11:10:38.92 (lens down ~8.4 s, was 21.0).
        let new1 = try XCTUnwrap(firstCreate(endAt: 149.878, allowedAt: 154.928, states: first, freeEdges: true))
        XCTAssertEqual(new1, 155.561, accuracy: 0.001)
        // The breaker tripped after the first recovery (see S1023RecoveryPolicyTests): 10 s, then the first free moment,
        // 11:22:18.90 (lens down ~25.6 s, was 31.5). Without the breaker it would have been 11:22:03.33.
        let new2 = try XCTUnwrap(firstCreate(endAt: 834.914, allowedAt: 844.964, states: second, freeEdges: true))
        XCTAssertEqual(new2, 855.538, accuracy: 0.001)
        let unbroken = try XCTUnwrap(firstCreate(endAt: 834.914, allowedAt: 839.964, states: second, freeEdges: true))
        XCTAssertEqual(unbroken, 839.964, accuracy: 0.001)
        // Critique CR-10: the decision is timed, not the create: 6 of 19 free windows that night were shorter than 1 s.
        XCTAssertLessThan(156.638 - new1, 1.1, "the free window after the first create was 1.08 s long")
    }
}

final class S1023ForegroundGateTests: XCTestCase {
    private func gate(_ app: String, protected: Bool = true, notice: Double? = nil, wearer: Bool = false)
        -> LensForegroundGate.Decision {
        LensForegroundGate.decide(appState: app, protectedDataAvailable: protected, lockNoticeAge: notice, wearerAsked: wearer)
    }

    func testActiveStarts() {
        XCTAssertEqual(gate("active"), .start(by: "active"))
        XCTAssertEqual(gate("active", protected: false), .start(by: "active"))
        XCTAssertEqual(LensGateReading.open.decision(wearerAsked: false), .start(by: "active"))
    }

    func testLockedStartsInTheBackground() {
        XCTAssertEqual(gate("background", protected: false), .start(by: "locked"))
        XCTAssertEqual(gate("background", notice: 5), .start(by: "locked"), "the notice, while the keys are still there")
        XCTAssertEqual(gate("inactive", notice: 1), .start(by: "locked"))
    }

    func testUnlockedBackgroundWaits() {
        XCTAssertEqual(gate("background"), .wait(why: "phone_in_use"))
        XCTAssertEqual(gate("unknown"), .wait(why: "phone_in_use"))
    }

    func testInactiveWaits() {
        XCTAssertEqual(gate("inactive"), .wait(why: "app_inactive"))
    }

    func testStaleLockNoticeIsIgnored() {
        XCTAssertEqual(gate("background", notice: 11.9), .start(by: "locked"))
        XCTAssertEqual(gate("background", notice: 12), .wait(why: "phone_in_use"))
        XCTAssertEqual(gate("background", notice: 13), .wait(why: "phone_in_use"), "an unlock missed while suspended")
    }

    func testWearerAskStarts() {
        XCTAssertEqual(gate("background", wearer: true), .start(by: "wearer"))
        XCTAssertEqual(gate("background", protected: false, wearer: true), .start(by: "locked"))
    }

    /// CR-1, b79d3088 3 Oct: the phone locked with Aster in front at 11:22:10.872 (847.507), the stray did_become_active
    /// came at 11:22:12.266 (848.901), the background at 11:22:12.297, and the floor freed at 11:22:18.90 (855.538) with
    /// protected data still readable. The activation must not clear the notice.
    func testLockFromTheFrontStaysLocked() {
        var clock = PhoneLockClock()
        clock.lockNoticed(now: 847.507)
        // 848.901: didBecomeActive is not an input of the clock (it only opens the gate edge in AppModel).
        let reading = LensGateReading(appState: "background", protectedDataAvailable: true,
                                      lockNoticeAge: clock.age(now: 855.538))
        XCTAssertEqual(reading.decision(wearerAsked: false), .start(by: "locked"))
        // The design's clock (cleared by the activation) would have held it: nothing in that log released it.
        let cleared = LensGateReading(appState: "background", protectedDataAvailable: true, lockNoticeAge: nil)
        XCTAssertEqual(cleared.decision(wearerAsked: false), .wait(why: "phone_in_use"))
    }

    /// The critique's corrected table (CR-7): every logged background display start whose phone state is known. Unlocked:
    /// 2 of 5 were followed by Aster in front (both with a confound); locked: 0 of 4 (2 Oct 09:57 is ambiguous, an unlock
    /// 2 ms after it). The gate holds the unlocked ones and lets the locked ones go.
    func testLoggedBackgroundStartsMatchTheRule() {
        struct Start { let when: String; let locked: Bool; let cameForward: Bool }
        let starts = [
            Start(when: "1 Oct 21:59:08.66", locked: false, cameForward: false),
            Start(when: "1 Oct 21:59:23.23", locked: false, cameForward: true),
            Start(when: "2 Oct 20:07:15.73", locked: false, cameForward: false),
            Start(when: "3 Oct 11:08:15.21", locked: false, cameForward: true),
            Start(when: "3 Oct 11:23:41.32", locked: false, cameForward: false),
            Start(when: "1 Oct 22:09:42.36", locked: true, cameForward: false),
            Start(when: "1 Oct 22:17:52.27", locked: true, cameForward: false),
            Start(when: "3 Oct 11:10:54.25", locked: true, cameForward: false),
            Start(when: "23 Oct 21:52:23.50", locked: true, cameForward: false),
        ]
        for s in starts {
            let reading = LensGateReading(appState: "background", protectedDataAvailable: !s.locked, lockNoticeAge: nil)
            XCTAssertEqual(reading.decision(wearerAsked: false).isStart, s.locked, s.when)
        }
        XCTAssertEqual(starts.filter { !$0.locked && $0.cameForward }.count, 2)
        XCTAssertEqual(starts.filter { $0.locked && $0.cameForward }.count, 0)
    }

    func testOnlyAutomaticCreatesInAConversationAreHeld() {
        for trigger in CreateTrigger.allCases {
            XCTAssertFalse(LensForegroundGate.holdsCreate(trigger, conversationLive: false), trigger.rawValue)
            let held = !trigger.isDeliberate && trigger != .talk
            XCTAssertEqual(LensForegroundGate.holdsCreate(trigger, conversationLive: true), held, trigger.rawValue)
        }
        XCTAssertTrue(LensForegroundGate.holdsCreate(.sessionEnded, conversationLive: true))
        XCTAssertFalse(LensForegroundGate.holdsCreate(.resumeOnGlasses, conversationLive: true))
    }

    /// CR-8: the attach of a session is the wearer's when its create was, however long the create took.
    func testTheSessionsCreateSaysWhetherItsAttachIsTheWearers() {
        XCTAssertTrue(LensForegroundGate.createIsWearerAsked(.talk, wearerReleased: false))
        XCTAssertTrue(LensForegroundGate.createIsWearerAsked(.manualReconnect, wearerReleased: false))
        XCTAssertTrue(LensForegroundGate.createIsWearerAsked(.resumeOnGlasses, wearerReleased: false))
        XCTAssertTrue(LensForegroundGate.createIsWearerAsked(.sessionEnded, wearerReleased: true))
        XCTAssertFalse(LensForegroundGate.createIsWearerAsked(.sessionEnded, wearerReleased: false))
        XCTAssertFalse(LensForegroundGate.createIsWearerAsked(.linkBack, wearerReleased: false))
    }

    /// CR-11: a release clears the hold before the caller asks again, so a repeated edge finds nothing.
    func testStartHoldReleasesOnceAndClears() {
        var h = LensStartHold()
        XCTAssertNil(h.release(now: 1))
        XCTAssertTrue(h.hold("attached", why: "phone_in_use", now: 10))
        XCTAssertFalse(h.hold("retry", why: "phone_in_use", now: 12), "a repeat is not a new hold (logged once)")
        XCTAssertEqual(h.reason, "retry")
        let released = h.release(now: 15)
        XCTAssertEqual(released?.reason, "retry")
        XCTAssertEqual(released?.heldFor ?? 0, 5, accuracy: 1e-9, "counted from the first hold")
        XCTAssertNil(h.release(now: 15.004), "the duplicated edge (protected-data notices come in pairs)")
        XCTAssertFalse(h.isHeld)
        h.hold("attached", why: "app_inactive", now: 20)
        h.clear()
        XCTAssertNil(h.release(now: 21))
    }

    /// CR-1: only the unlock clears the notice; the age counts from the lock.
    func testPhoneLockClock() {
        var c = PhoneLockClock()
        XCTAssertNil(c.age(now: 5))
        c.lockNoticed(now: 10)
        XCTAssertEqual(c.age(now: 15) ?? -1, 5, accuracy: 1e-9)
        c.unlocked()
        c.unlocked()
        XCTAssertNil(c.age(now: 16))
        c.lockNoticed(now: 20)
        XCTAssertEqual(c.age(now: 19) ?? -1, 0, "never negative")
    }

    /// CR-5: the wearer's ask lets one end's recovery past the gate (keyed to that end, not to a time window).
    func testCreateBypassIsKeyedToTheEnd() {
        var b = CreateGateBypass()
        XCTAssertFalse(b.applies(toEndAt: 100))
        b.note(.appActive, endAt: 100)
        b.note(.phoneLocked, endAt: 100)
        XCTAssertFalse(b.applies(toEndAt: 100), "the gate's edges never bypass it: they read it again")
        b.note(.wearer, endAt: 100)
        XCTAssertTrue(b.applies(toEndAt: 100))
        XCTAssertFalse(b.applies(toEndAt: 200), "a later end is a new recovery")
        XCTAssertTrue(b.wearerAsked)
        XCTAssertFalse(b.passesFloor)
        b.note(.look, endAt: 100)
        XCTAssertTrue(b.wearerAsked && b.passesFloor, "a look on top keeps the wearer's ask")
        b.note(.look, endAt: 200)
        XCTAssertTrue(b.applies(toEndAt: 200))
        XCTAssertFalse(b.wearerAsked, "a new end starts afresh")
        b.clear()
        XCTAssertFalse(b.applies(toEndAt: 200))
        XCTAssertFalse(CreateGateBypass().applies(toEndAt: nil), "inactive until the wearer asks")
    }

    // MARK: CR-5: the wearer's ask and a look release a held create (GlassesSession's `.createNow` step)

    /// requestCreate's `.createNow` branch with HFP up in a live conversation: the bypass for this end, then the real
    /// `CreateGateStep`; a hold is kept as GlassesSession keeps it.
    private func ask(_ trigger: CreateTrigger, endAt: Double, floorFree: Bool, phone: LensGateReading,
                     bypass: CreateGateBypass, hold: inout LensStartHold, now: Double) -> CreateGateStep {
        let step = CreateGateStep.decide(trigger, hfpActive: true, floorFree: floorFree, conversationLive: true,
                                         bypass: bypass.applies(toEndAt: endAt) ? bypass : nil, gate: phone)
        if case .hold(let why) = step { hold.hold(trigger.rawValue, why: why, now: now) }
        return step
    }

    func testTheCreateStepKeepsItsOrder() {
        let wearer: CreateGateBypass = { var b = CreateGateBypass(); b.note(.wearer, endAt: 1); return b }()
        let look: CreateGateBypass = { var b = CreateGateBypass(); b.note(.look, endAt: 1); return b }()
        func step(_ t: CreateTrigger, hfp: Bool = true, floorFree: Bool = true, live: Bool = true,
                  bypass: CreateGateBypass? = nil, gate: LensGateReading? = nil) -> CreateGateStep {
            CreateGateStep.decide(t, hfpActive: hfp, floorFree: floorFree, conversationLive: live, bypass: bypass,
                                  gate: gate ?? inUse)
        }
        // The floor wait comes first (Patch M1), only with HFP up and not for a deliberate act; a look skips it.
        XCTAssertEqual(step(.sessionEnded, floorFree: false), .floorWait)
        XCTAssertEqual(step(.sessionEnded, hfp: false, floorFree: false), .hold(why: "phone_in_use"))
        XCTAssertEqual(step(.manualReconnect, floorFree: false), .create(wearerAsked: true))
        XCTAssertEqual(step(.sessionEnded, floorFree: false, bypass: wearer), .floorWait, "the wearer's ask keeps the floor")
        XCTAssertEqual(step(.sessionEnded, floorFree: false, bypass: look), .create(wearerAsked: false))
        // Then the gate: only automatic creates in a live conversation, and only while it says wait.
        XCTAssertEqual(step(.sessionEnded, gate: LensGateReading(appState: "inactive", protectedDataAvailable: true,
                                                                 lockNoticeAge: nil)), .hold(why: "app_inactive"))
        XCTAssertEqual(step(.sessionEnded, live: false), .create(wearerAsked: false),
                       "outside a conversation the idle frame's display start has its own gate")
        XCTAssertEqual(step(.talk), .create(wearerAsked: true))
        XCTAssertEqual(step(.resumeOnGlasses), .create(wearerAsked: true))
        XCTAssertEqual(step(.linkBack, gate: .open), .create(wearerAsked: false))
        XCTAssertEqual(CreateGateStep.decide(.sessionEnded, hfpActive: true, floorFree: true, conversationLive: true,
                                             bypass: nil, gate: nil), .create(wearerAsked: false), "no gate wired: open")
        XCTAssertEqual(step(.sessionEnded, bypass: wearer), .create(wearerAsked: true))
    }

    private let inUse = LensGateReading(appState: "background", protectedDataAvailable: true, lockNoticeAge: nil)

    func testAWarmTalkReleasesAHeldCreate() throws {
        var hold = LensStartHold()
        var bypass = CreateGateBypass()
        XCTAssertEqual(ask(.sessionEnded, endAt: 100, floorFree: true, phone: inUse, bypass: bypass, hold: &hold, now: 105),
                       .hold(why: "phone_in_use"))
        // The wearer's Talk (or "show it"): the hold is released (once) and the re-ask goes past the gate.
        bypass.note(.wearer, endAt: 100)
        let released = try XCTUnwrap(hold.release(now: 130))
        let trigger = try XCTUnwrap(CreateTrigger(rawValue: released.reason))
        XCTAssertEqual(ask(trigger, endAt: 100, floorFree: true, phone: inUse, bypass: bypass, hold: &hold, now: 130),
                       .create(wearerAsked: true))
        // Its display start on attach is the wearer's too (CR-8).
        XCTAssertEqual(inUse.decision(wearerAsked: true), .start(by: "wearer"))
        // A warm Talk that comes before anything was held lets the pending recovery of the same end through as well.
        var hold2 = LensStartHold()
        var early = CreateGateBypass()
        early.note(.wearer, endAt: 100)
        XCTAssertEqual(ask(.sessionEnded, endAt: 100, floorFree: true, phone: inUse, bypass: early, hold: &hold2, now: 105),
                       .create(wearerAsked: true))
    }

    func testALookReleasesAHeldCreateButNotTheDisplay() throws {
        var hold = LensStartHold()
        var bypass = CreateGateBypass()
        XCTAssertEqual(ask(.sessionEnded, endAt: 100, floorFree: true, phone: inUse, bypass: bypass, hold: &hold, now: 105),
                       .hold(why: "phone_in_use"))
        bypass.note(.look, endAt: 100)
        let released = try XCTUnwrap(hold.release(now: 140))
        let trigger = try XCTUnwrap(CreateTrigger(rawValue: released.reason))
        // Aster is looking (the floor is busy): the look's create goes anyway, and it is not the wearer's lens.
        XCTAssertEqual(ask(trigger, endAt: 100, floorFree: false, phone: inUse, bypass: bypass, hold: &hold, now: 140),
                       .create(wearerAsked: false))
        XCTAssertEqual(inUse.decision(wearerAsked: false), .wait(why: "phone_in_use"), "its display start stays gated")
        // Without a bypass a busy floor still waits first.
        var none = LensStartHold()
        XCTAssertEqual(ask(.sessionEnded, endAt: 100, floorFree: false, phone: inUse, bypass: CreateGateBypass(),
                           hold: &none, now: 105), .floorWait)
        XCTAssertTrue(GateRelease.look.passesGate && GateRelease.look.passesFloor)
        XCTAssertTrue(GateRelease.wearer.passesGate && !GateRelease.wearer.passesFloor)
        XCTAssertFalse(GateRelease.appActive.passesGate || GateRelease.phoneLocked.passesGate)
    }

    /// Review fix: a look 1 s after a device end finds the recovery still in its 5 s gap (nothing held, nothing in
    /// flight), so it gets no session and fails as before. Its pass ends with it: the recovery 4 s later waits for the
    /// floor and the gate like any automatic create, instead of going mid-speech while the phone is in use.
    func testALookThatGetsNoSessionEndsItsPass() {
        var hold = LensStartHold()
        var bypass = CreateGateBypass()
        bypass.note(.look, endAt: 100)
        bypass.lookEnded()
        XCTAssertFalse(bypass.applies(toEndAt: 100))
        XCTAssertEqual(ask(.sessionEnded, endAt: 100, floorFree: false, phone: inUse, bypass: bypass, hold: &hold, now: 105),
                       .floorWait)
        XCTAssertEqual(ask(.sessionEnded, endAt: 100, floorFree: true, phone: inUse, bypass: bypass, hold: &hold, now: 106),
                       .hold(why: "phone_in_use"))
        // The wearer's own ask for the same end stays (a "show it" before the look): past the gate, not the floor.
        var both = CreateGateBypass()
        both.note(.wearer, endAt: 100)
        both.note(.look, endAt: 100)
        both.lookEnded()
        XCTAssertTrue(both.applies(toEndAt: 100) && both.wearerAsked && !both.passesFloor)
        var hold2 = LensStartHold()
        XCTAssertEqual(ask(.sessionEnded, endAt: 100, floorFree: false, phone: inUse, bypass: both, hold: &hold2, now: 105),
                       .floorWait)
        XCTAssertEqual(ask(.sessionEnded, endAt: 100, floorFree: true, phone: inUse, bypass: both, hold: &hold2, now: 106),
                       .create(wearerAsked: true))
        // Nothing to end: a no-op.
        var wearer = CreateGateBypass()
        wearer.note(.wearer, endAt: 100)
        wearer.lookEnded()
        XCTAssertTrue(wearer.applies(toEndAt: 100) && wearer.wearerAsked)
    }
}

final class S1023IdleSettleTests: XCTestCase {
    /// 3 Oct 11:10:59: HFP down at 175.668, the conversation's end stopped the display at 175.676, and the idle frame
    /// asked to start it 78 ms later.
    func testTheIdleFrameWaitsThreeSecondsAfterADisplayStop() {
        XCTAssertEqual(IdleStartPolicy.settleAfterConversation, SessionLifecyclePolicy.hfpQuiet)
        let remaining = IdleStartPolicy.settleRemaining(now: 175.754, lastStopAt: 175.676, lastHFPChangeAt: 175.668)
        XCTAssertEqual(remaining, 2.922, accuracy: 1e-9)
        XCTAssertEqual(IdleStartPolicy.settleRemaining(now: 178.676, lastStopAt: 175.676, lastHFPChangeAt: 175.668), 0,
                       accuracy: 1e-9)
    }

    func testNoStopMeansNoWait() {
        XCTAssertEqual(IdleStartPolicy.settleRemaining(now: 100, lastStopAt: nil, lastHFPChangeAt: nil), 0)
        XCTAssertEqual(IdleStartPolicy.settleRemaining(now: 100, lastStopAt: 90, lastHFPChangeAt: 50), 0)
    }

    /// CR-12: from the later of the display's stop and the HFP change.
    func testTheSettleCountsFromTheLaterOfStopAndHFPChange() {
        XCTAssertEqual(IdleStartPolicy.settleRemaining(now: 12, lastStopAt: 10, lastHFPChangeAt: 11), 2, accuracy: 1e-9)
        XCTAssertEqual(IdleStartPolicy.settleRemaining(now: 12, lastStopAt: 11, lastHFPChangeAt: nil), 2, accuracy: 1e-9)
        XCTAssertEqual(IdleStartPolicy.settleRemaining(now: 12, lastStopAt: nil, lastHFPChangeAt: 11.5), 2.5, accuracy: 1e-9)
    }

    /// CR-12: the idle frame on a locked phone is its own switch (founder-visible; revertible alone).
    func testTheLockedPhoneStartIsItsOwnSwitch() {
        XCTAssertTrue(IdleStartPolicy.startsOnLockedPhone)
        XCTAssertEqual(IdleStartPolicy.gateAllowsStart(.start(by: "locked")), IdleStartPolicy.startsOnLockedPhone)
        XCTAssertTrue(IdleStartPolicy.gateAllowsStart(.start(by: "active")))
        XCTAssertFalse(IdleStartPolicy.gateAllowsStart(.wait(why: "phone_in_use")))
        XCTAssertFalse(IdleStartPolicy.gateAllowsStart(.wait(why: "app_inactive")))
    }
}

private extension LensForegroundGate.Decision {
    var isStart: Bool { if case .start = self { return true }; return false }
}
