// s1025 quality (25 Oct glasses test, item G1): after one clean drop the glasses came back at +14.3 s with their
// audio, but the lens only at +31 s: the HFP-up recovery waited for HFP to be steady 8 s and then the link 15 s, waits
// made for links that flap around HFP bring-up. The phone also said "Lens paused after several drops" (one drop) and
// "Voice continues" while the mic stayed paused. Edge times from boot 89ce5b9e's probe log (seconds after the drop);
// no ids or words. Nothing here is hardware-verified.

import XCTest

final class Quality25OctLensReturnTests: XCTestCase {
    private func assertAfter(_ d: SessionCreateDecision, max seconds: Double, _ reason: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        guard case .after(let s, let r) = d else { return XCTFail("expected after(\(reason)), got \(d)", file: file, line: line) }
        XCTAssertEqual(r, reason, file: file, line: line)
        XCTAssertLessThanOrEqual(s, seconds, file: file, line: line)
        XCTAssertGreaterThan(s, 0, file: file, line: line)
    }

    /// 89ce5b9e: the session lived 61.5 s with the glasses' audio up; the device ended it with the link drop at 0;
    /// HFP went down at 0.373, came back at 14.226 and the link at 14.281 (the same Bluetooth return).
    private func cleanDrop(hfpBackAt: Double = 14.226, linkBackAt: Double = 14.281) -> SessionLifecyclePolicy {
        var p = SessionLifecyclePolicy()
        p.conversationBegan()
        p.noteCreate(.talk, now: -63)
        p.sessionStarted(now: -61.5)
        p.hfpChanged(active: true, now: -51)
        p.linkChanged(connected: false, now: 0)
        p.sessionEnded(.disconnected, now: 0.017)
        p.hfpChanged(active: false, now: 0.373)
        if hfpBackAt < linkBackAt {
            p.hfpChanged(active: true, now: hfpBackAt)
            p.linkChanged(connected: true, now: linkBackAt)
        } else {
            p.linkChanged(connected: true, now: linkBackAt)
            p.hfpChanged(active: true, now: hfpBackAt)
        }
        return p
    }

    // MARK: The clean return

    func testCleanLinkReturnWithHFPCreatesThreeSecondsAfterTheGlassesAreBack() {
        let p = cleanDrop()
        XCTAssertTrue(p.cleanLinkReturn)
        // Before: after(7.94, hfp_steady), then after(6.94, link_steady): the create came 15.05 s after the link.
        assertAfter(p.decide(.linkBack, conversationLive: true, now: 14.289), max: 3, "clean_return_settle")
        XCTAssertEqual(p.decide(.linkBack, conversationLive: true, now: 17.3), .createNow)
        XCTAssertEqual(SessionLifecyclePolicy.cleanReturnSettle, SessionLifecyclePolicy.hfpQuiet, "the existing HFP rule")
    }

    /// The link before HFP (the other order of the same return) is the same clean return.
    func testTheOtherOrderIsTheSameReturn() {
        let p = cleanDrop(hfpBackAt: 14.4, linkBackAt: 14.2)
        XCTAssertTrue(p.cleanLinkReturn)
        assertAfter(p.decide(.linkBack, conversationLive: true, now: 14.45), max: 3, "clean_return_settle")
        XCTAssertEqual(p.decide(.linkBack, conversationLive: true, now: 17.45), .createNow)
    }

    /// Not clean, so the M2 waits stay: a blip shorter than 5 s, HFP back long after the link, a second drop inside the
    /// minute, an end that was not the drop, or no conversation.
    func testOnlyACleanSingleDropSkipsTheSteadyWaits() {
        let blip = cleanDrop(hfpBackAt: 1.3, linkBackAt: 1.2)
        XCTAssertFalse(blip.cleanLinkReturn, "down 1.2 s")
        let late = cleanDrop(hfpBackAt: 20.5, linkBackAt: 14.281)
        XCTAssertFalse(late.cleanLinkReturn, "HFP 6 s after the link: not the same return")
        if case .after(_, let reason) = late.decide(.linkBack, conversationLive: true, now: 20.6) {
            XCTAssertEqual(reason, "hfp_steady")
        } else {
            XCTFail("the steady wait stays")
        }
        var twice = cleanDrop()
        twice.linkChanged(connected: false, now: 20)
        twice.linkChanged(connected: true, now: 30)
        XCTAssertFalse(twice.cleanLinkReturn, "a second drop inside 60 s")
        XCTAssertNil(cleanDrop().hfpRecoveryDecision(.linkBack, conversationLive: false, now: 20), "never without a conversation")
    }

    /// The 10 s after the end still applies after the settle (the HFP recovery gap, as rule 4's minimum gap).
    func testTheMinimumGapStillHolds() {
        var p = SessionLifecyclePolicy()
        p.conversationBegan()
        p.noteCreate(.talk, now: -63)
        p.sessionStarted(now: -61.5)
        p.hfpChanged(active: true, now: -51)
        p.linkChanged(connected: false, now: 0)
        p.sessionEnded(.disconnected, now: 0)
        p.hfpChanged(active: false, now: 0.3)
        p.linkChanged(connected: true, now: 5.5)
        p.hfpChanged(active: true, now: 5.6)
        XCTAssertTrue(p.cleanLinkReturn)
        assertAfter(p.decide(.linkBack, conversationLive: true, now: 8.7), max: 1.4, "hfp_recovery_gap")
        XCTAssertEqual(p.decide(.linkBack, conversationLive: true, now: 10.1), .createNow)
    }

    /// One strike (as CR-2): a clean-return session whose first display start fails, or that ends young other than by
    /// a fold or the glasses coming off, turns the clean return off for the rest of the run.
    func testOneStrikeTurnsTheCleanReturnOff() {
        var p = cleanDrop()
        p.noteCreate(.linkBack, now: 17.3)
        p.sessionStarted(now: 17.7)
        XCTAssertEqual(p.displayStartFinished(ok: false), "display_start_failed")
        XCTAssertTrue(p.cleanReturnDisarmed)
        p.linkChanged(connected: false, now: 90)
        p.sessionEnded(.disconnected, now: 90)
        p.hfpChanged(active: false, now: 90.3)
        p.hfpChanged(active: true, now: 104.2)
        p.linkChanged(connected: true, now: 104.3)
        XCTAssertFalse(p.cleanLinkReturn)
        if case .after(_, let reason) = p.decide(.linkBack, conversationLive: true, now: 104.4) {
            XCTAssertEqual(reason, "hfp_steady", "back to the M2 waits")
        } else {
            XCTFail("the steady wait")
        }
        var young = cleanDrop()
        young.noteCreate(.linkBack, now: 17.3)
        young.sessionStarted(now: 17.7)
        XCTAssertNil(young.displayStartFinished(ok: true))
        young.linkChanged(connected: false, now: 25)
        young.sessionEnded(.disconnected, now: 25)
        XCTAssertTrue(young.cleanReturnDisarmed, "ended young")
        var folded = cleanDrop()
        folded.noteCreate(.linkBack, now: 17.3)
        folded.sessionStarted(now: 17.7)
        folded.sessionEnded(.folded, now: 25)
        XCTAssertFalse(folded.cleanReturnDisarmed, "the wearer folded them")
    }

    /// s1025 r2 (item 5): 89ce5b9e 11:59:08: the glasses came off 4 s after the lens came back; the stop was classified
    /// `disconnected` (the classifier checks the link before the don), its don read `doffed`. The glasses coming off is
    /// the wearer's act, not a failed return: the breaker must not turn the clean return off for the rest of the run.
    func testAStopWhoseDonReadDoffedNeverTripsTheBreaker() {
        var doffed = cleanDrop()
        doffed.noteCreate(.linkBack, now: 17.3)
        doffed.sessionStarted(now: 17.7)
        doffed.linkChanged(connected: false, now: 21.75)
        doffed.sessionEnded(.disconnected, now: 21.75, doffedAtStop: true)
        XCTAssertFalse(doffed.cleanReturnDisarmed, "taken off, whatever the link did")
        var donned = cleanDrop()
        donned.noteCreate(.linkBack, now: 17.3)
        donned.sessionStarted(now: 17.7)
        donned.linkChanged(connected: false, now: 21.75)
        donned.sessionEnded(.disconnected, now: 21.75, doffedAtStop: false)
        XCTAssertTrue(donned.cleanReturnDisarmed, "a young drop with the glasses on still trips it")
    }

    /// s1025 r2 (item 5): the settle needs HFP unchanged: an HFP change inside it starts it again from that change (within
    /// the 2 s pairing window), or, later than that, is no clean return at all (the M2 waits).
    func testTheSettleNeedsHFPUnchanged() {
        var restart = cleanDrop()
        restart.hfpChanged(active: false, now: 15.0)
        restart.hfpChanged(active: true, now: 15.6)
        XCTAssertTrue(restart.cleanLinkReturn, "HFP back 1.3 s after the link: still the same return")
        assertAfter(restart.decide(.linkBack, conversationLive: true, now: 17.3), max: 1.4, "clean_return_settle")
        XCTAssertEqual(restart.decide(.linkBack, conversationLive: true, now: 18.7), .createNow)
        var late = cleanDrop()
        late.hfpChanged(active: false, now: 16.0)
        late.hfpChanged(active: true, now: 16.5)
        XCTAssertFalse(late.cleanLinkReturn, "HFP changed 2.2 s after the link")
        if case .after(_, let reason) = late.decide(.linkBack, conversationLive: true, now: 17.3) {
            XCTAssertEqual(reason, "hfp_steady", "the M2 waits")
        } else {
            XCTFail("the steady wait")
        }
    }

    // MARK: s1025 r3 (T1): taken off and put back on within a minute

    /// 89ce5b9e after the clean return (seconds after the first drop): the lens came back at 17.3 (started 17.7); the
    /// don read doffed at 33.16; the link dropped at 33.74 with the stop (`disconnected`, don `doffed`); HFP went at
    /// 34.07. Put back on 21 s later (the usual pattern; the log has no re-don here): HFP at 54.95, the link at 55.0,
    /// the don at 55.03. `donEdge: false`: the doff reading came in the same device event as the drop, after it
    /// (`publish(device:)` handles the link before the don), so only the stop carries it.
    private func takenOffAndPutBack(donEdge: Bool) -> SessionLifecyclePolicy {
        var p = cleanDrop()
        p.noteCreate(.linkBack, now: 17.3)
        p.sessionStarted(now: 17.7)
        if donEdge { p.donChanged(doffed: true) }      // 33.16
        p.linkChanged(connected: false, now: 33.74)
        if !donEdge { p.donChanged(doffed: true) }     // with the drop
        p.sessionEnded(.disconnected, now: 33.74, doffedAtStop: true)
        p.hfpChanged(active: false, now: 34.07)
        p.hfpChanged(active: true, now: 54.95)
        p.linkChanged(connected: true, now: 55.0)
        p.donChanged(doffed: false)                    // 55.03
        return p
    }

    /// The take-off's drop is the wearer's act, not a flap: it never counts toward the one-drop rule, so putting the
    /// glasses back on 21 s later is a clean return (the 3 s settle), whichever way the doff reading came.
    func testATakeOffAndPutBackWithinAMinuteIsACleanReturn() {
        for donEdge in [true, false] {
            let p = takenOffAndPutBack(donEdge: donEdge)
            XCTAssertTrue(p.cleanLinkReturn, "donEdge \(donEdge)")
            // Before: after(7.9, hfp_steady), then link_steady until 70.0 (two drops inside 60 s).
            assertAfter(p.decide(.linkBack, conversationLive: true, now: 55.05), max: 3, "clean_return_settle")
        }
    }

    /// One take-off on its own, the shape of 25 Oct's first (boot 7f97f8c2: the session had lived 376.6 s with the glasses'
    /// audio up, the don read doffed 3.9 s before the drop, the stop came with the drop, HFP went 6.25 s later), then a
    /// synthetic put-back at `backAt` with the glasses' audio: HFP 50 ms before the link, then the don. `donEdge: false`:
    /// the doff reading came after the drop, so only the stop carries it.
    private func oneTakeOff(donEdge: Bool, backAt: Double = 20) -> SessionLifecyclePolicy {
        var p = SessionLifecyclePolicy()
        p.conversationBegan()
        p.noteCreate(.talk, now: -380)
        p.sessionStarted(now: -376.6)
        p.hfpChanged(active: true, now: -370)
        if donEdge { p.donChanged(doffed: true) }      // -3.9
        p.linkChanged(connected: false, now: 0)
        if !donEdge { p.donChanged(doffed: true) }     // with the drop
        p.sessionEnded(.disconnected, now: 0.001, doffedAtStop: true)
        p.hfpChanged(active: false, now: 6.25)
        p.hfpChanged(active: true, now: backAt - 0.05)
        p.linkChanged(connected: true, now: backAt)
        p.donChanged(doffed: false)                    // 30 ms after the link
        return p
    }

    /// The take-off's own drop is the only one in the minute and never counted: no counted drop is a clean return too
    /// (the 3 s settle, as before r3 counted that drop as the one). Counting none as a flap would wait the M2 15 s.
    func testOneTakeOffOnItsOwnIsACleanReturn() {
        for donEdge in [true, false] {
            let p = oneTakeOff(donEdge: donEdge)
            XCTAssertTrue(p.cleanLinkReturn, "donEdge \(donEdge)")
            assertAfter(p.decide(.linkBack, conversationLive: true, now: 20.05), max: 3, "clean_return_settle")
            let first = firstCreate(p, from: 20.05)
            XCTAssertEqual(first ?? -1, 23.0, accuracy: 0.011,
                           "donEdge \(donEdge): first create at \(first.map { String(format: "%.2f", $0) } ?? "none")")
        }
    }

    /// A take-off drop never counts, however long the link stayed down: put back on 65 s later with the glasses' audio is a
    /// clean return too (the 3 s settle), where a drop with the glasses on that long before the return is not (the M2
    /// waits: `testTheOneDropRuleStillCountsEveryDropWithTheGlassesOn`).
    func testATakeOffLongerThanAMinuteIsACleanReturnToo() {
        for donEdge in [true, false] {
            let p = oneTakeOff(donEdge: donEdge, backAt: 65)
            XCTAssertTrue(p.cleanLinkReturn, "donEdge \(donEdge)")
            assertAfter(p.decide(.linkBack, conversationLive: true, now: 65.05), max: 3, "clean_return_settle")
            let first = firstCreate(p, from: 65.05)
            XCTAssertEqual(first ?? -1, 68.0, accuracy: 0.011,
                           "donEdge \(donEdge): first create at \(first.map { String(format: "%.2f", $0) } ?? "none")")
        }
    }

    /// The one-drop rule still holds for the drops with the glasses on: after a take-off at most one other drop may be
    /// in the minute. Two with the glasses on and a take-off is no clean return (the M2 waits).
    func testATakeOffNeverHidesTwoDropsWithTheGlassesOn() {
        var p = cleanDrop()
        p.linkChanged(connected: false, now: 20)
        p.linkChanged(connected: true, now: 22)
        p.noteCreate(.linkBack, now: 25)
        p.sessionStarted(now: 25.4)
        p.donChanged(doffed: true)
        p.linkChanged(connected: false, now: 33.74)
        p.sessionEnded(.disconnected, now: 33.74, doffedAtStop: true)
        p.hfpChanged(active: false, now: 34.07)
        p.hfpChanged(active: true, now: 54.95)
        p.linkChanged(connected: true, now: 55.0)
        p.donChanged(doffed: false)
        XCTAssertFalse(p.cleanLinkReturn, "two drops with the glasses on inside 60 s")
        if case .after(_, let reason) = p.decide(.linkBack, conversationLive: true, now: 55.05) {
            XCTAssertEqual(reason, "hfp_steady", "the M2 waits")
        } else {
            XCTFail("the steady wait")
        }
    }

    /// The one-drop rule still counts every drop with the glasses on. One more than a minute before the return is not in
    /// the minute, so that return is no clean return (G1, as before r3). A take-off's stop marks only the drop it came
    /// with (within 1 s): taken off with the link up 20 s after a drop leaves that drop counted.
    func testTheOneDropRuleStillCountsEveryDropWithTheGlassesOn() {
        let long = cleanDrop(hfpBackAt: 64.95, linkBackAt: 65.0)
        XCTAssertFalse(long.cleanLinkReturn, "down 65 s with the glasses on")
        if case .after(_, let reason) = long.decide(.linkBack, conversationLive: true, now: 65.05) {
            XCTAssertEqual(reason, "hfp_steady", "the M2 waits")
        } else {
            XCTFail("the steady wait")
        }
        var p = SessionLifecyclePolicy()
        p.conversationBegan()
        p.noteCreate(.talk, now: -63)
        p.sessionStarted(now: -61.5)
        p.linkChanged(connected: false, now: 0)              // with the glasses on, ending the session
        p.sessionEnded(.disconnected, now: 0)
        p.linkChanged(connected: true, now: 8)
        p.noteCreate(.talk, now: 12)
        p.sessionStarted(now: 12.4)
        p.donChanged(doffed: true)
        p.sessionEnded(.doffed, now: 20, doffedAtStop: true) // taken off with the link up, 20 s after that drop
        p.donChanged(doffed: false)
        XCTAssertEqual(p.drops.map(\.takeOff), [false], "a stop 20 s after a drop never marks it")
        p.noteCreate(.talk, now: 30)
        p.sessionStarted(now: 30.4)
        p.linkChanged(connected: false, now: 40)             // with the glasses on, ending the session
        p.sessionEnded(.disconnected, now: 40)
        p.hfpChanged(active: true, now: 49.95)
        p.linkChanged(connected: true, now: 50)
        XCTAssertFalse(p.cleanLinkReturn, "two drops with the glasses on inside 60 s")
    }

    /// K5: three drops with the glasses on inside 60 s still start the flapping hold; three take-offs (the don read
    /// doffed at each drop) do not. A drop that only its stop marks as a take-off still counts here (the safe side).
    func testThreeTakeOffsInAMinuteAreNotAFlap() {
        var on = SessionLifecyclePolicy()
        for t in [0.0, 20] {
            XCTAssertFalse(on.linkChanged(connected: false, now: t))
            on.linkChanged(connected: true, now: t + 10)
        }
        XCTAssertTrue(on.linkChanged(connected: false, now: 40), "the third drop with the glasses on starts the hold")
        var off = SessionLifecyclePolicy()
        for t in [0.0, 20, 40] {
            off.donChanged(doffed: true)
            XCTAssertFalse(off.linkChanged(connected: false, now: t), "take-off at \(t)")
            off.linkChanged(connected: true, now: t + 10)
            off.donChanged(doffed: false)
        }
        XCTAssertFalse(off.isFlapping(now: 50))
        XCTAssertEqual(off.decide(.donned, conversationLive: true, now: 50), .createNow)
        var stopOnly = SessionLifecyclePolicy()
        for t in [0.0, 20, 40] {
            stopOnly.noteCreate(.linkBack, now: t - 5)
            stopOnly.sessionStarted(now: t - 4.6)
            let started = stopOnly.linkChanged(connected: false, now: t)
            stopOnly.sessionEnded(.disconnected, now: t, doffedAtStop: true)
            stopOnly.linkChanged(connected: true, now: t + 10)
            XCTAssertEqual(started, t == 40, "drop at \(t)")
        }
        XCTAssertTrue(stopOnly.isFlapping(now: 50), "the stops' doff readings never lift the flapping hold")
    }

    /// The first moment from `from` (0.01 s steps, up to 2 min) at which the `trigger` create is `.createNow`.
    private func firstCreate(_ p: SessionLifecyclePolicy, _ trigger: CreateTrigger = .linkBack, from: Double) -> Double? {
        (0...12_000).lazy.map { from + Double($0) * 0.01 }
            .first { p.decide(trigger, conversationLive: true, now: $0) == .createNow }
    }

    /// Putting the glasses back on creates when the settle ends (58.0): the take-off's end left the HFP recovery's
    /// back-off as it was and gave its budget entry back; the A2 R2 streak it raised to 1 still allows 10 s after the end.
    /// Before: 70.0 (hfp_steady, then link_steady); with the drop count alone, 63.74 (hfp_recovery_gap 30 s: the take-off
    /// had raised the HFP streak).
    func testPuttingThemBackOnCreatesWhenTheSettleEnds() {
        let budgetBefore = cleanDrop().budgetUsed(now: 17.3)
        for donEdge in [true, false] {
            let p = takenOffAndPutBack(donEdge: donEdge)
            XCTAssertEqual(p.hfpRecoveryStreak, 0, "donEdge \(donEdge)")
            XCTAssertEqual(p.shortEndStreak, 1, "donEdge \(donEdge)")
            XCTAssertEqual(p.budgetUsed(now: 55.05), budgetBefore, "donEdge \(donEdge): the take-off gave its entry back")
            let first = firstCreate(p, from: 55.05)
            XCTAssertEqual(first ?? -1, 58.0, accuracy: 0.011,
                           "donEdge \(donEdge): first create at \(first.map { String(format: "%.2f", $0) } ?? "none")")
        }
    }

    /// Every other end keeps its rules. A young end with the glasses on (the glasses' own, or a drop) still raises both
    /// streaks and keeps its budget entry spent. The glasses coming off (kind doffed, or a stop whose don read doffed)
    /// leaves the HFP recovery's streak as it was, not reset, and gives the entry back; it still raises the A2 R2 streak
    /// (`testATakeOffStillBacksTheNextAutomaticCreateOff`).
    func testOnlyTheGlassesComingOffLeaveTheHFPStreakAndTheBudget() {
        func recovery() -> SessionLifecyclePolicy {      // the clean return's HFP-up create, started
            var p = cleanDrop()
            p.noteCreate(.linkBack, now: 17.3)
            p.sessionStarted(now: 17.7)
            return p
        }
        let before = cleanDrop().budgetUsed(now: 17.3)
        var device = recovery()
        device.sessionEnded(.glassesEnded, now: 33.74)
        var drop = recovery()
        drop.linkChanged(connected: false, now: 33.74)
        drop.sessionEnded(.disconnected, now: 33.74)
        for (name, p) in [("glasses ended", device), ("drop, glasses on", drop)] {
            XCTAssertEqual(p.hfpRecoveryStreak, 1, name)
            XCTAssertEqual(p.shortEndStreak, 1, name)
            XCTAssertEqual(p.budgetUsed(now: 34), before + 1, name)
        }
        var doffed = recovery()
        doffed.sessionEnded(.doffed, now: 33.74)
        var stop = recovery()
        stop.linkChanged(connected: false, now: 33.74)
        stop.sessionEnded(.disconnected, now: 33.74, doffedAtStop: true)
        for (name, p) in [("kind doffed", doffed), ("stop read doffed", stop)] {
            XCTAssertEqual(p.hfpRecoveryStreak, 0, name)
            XCTAssertEqual(p.shortEndStreak, 1, name)
            XCTAssertEqual(p.budgetUsed(now: 34), before, name)
        }
        // As it was: after a young end with the glasses on, a take-off keeps the HFP streak at 1 (the A2 R2 one goes on).
        var after = recovery()
        after.sessionEnded(.glassesEnded, now: 33.74)
        after.noteCreate(.sessionEnded, now: 64)
        after.sessionStarted(now: 64.4)
        after.linkChanged(connected: false, now: 70)
        after.sessionEnded(.disconnected, now: 70, doffedAtStop: true)
        XCTAssertEqual(after.hfpRecoveryStreak, 1)
        XCTAssertEqual(after.shortEndStreak, 2)
    }

    /// The wear sensor has read doffed while the glasses were worn (runN5). If the glasses then end every lens session on
    /// such a reading, the A2 R2 back-off is the brake left (the take-off gives its budget entry back, K5 skips a drop
    /// whose don read doffed), so a young take-off end still raises it: the next automatic create waits 10, 20, then 40 s
    /// after the end (a session that lived still resets it). With the link up at each reading, or dropping with it.
    func testATakeOffStillBacksTheNextAutomaticCreateOff() {
        for linkDrops in [false, true] {
            var p = SessionLifecyclePolicy()
            p.conversationBegan()
            p.noteCreate(.talk, now: 0)
            p.sessionStarted(now: 0.4)
            var started = 0.4
            for (n, gap) in [10.0, 20, 40, 40].enumerated() {
                let name = "link drops \(linkDrops), end \(n + 1)"
                let off = started + 15                           // young: the glasses end it on the "off" reading
                p.donChanged(doffed: true)
                if linkDrops { p.linkChanged(connected: false, now: off) }
                p.sessionEnded(linkDrops ? .disconnected : .doffed, now: off, doffedAtStop: true)
                if linkDrops { p.linkChanged(connected: true, now: off + 4.4) }
                p.donChanged(doffed: false)                       // 4.5 s later
                XCTAssertEqual(p.shortEndStreak, n + 1, name)
                XCTAssertFalse(p.isFlapping(now: off + 4.5), name)
                XCTAssertLessThan(p.budgetUsed(now: off + 4.5), SessionLifecyclePolicy.autoCreateBudget, name)
                let first = firstCreate(p, .donned, from: off + 4.5)
                XCTAssertEqual(first ?? -1, off + gap, accuracy: 0.011,
                               "\(name): first create at \(first.map { String(format: "%.2f", $0) } ?? "none")")
                guard let at = first else { return }
                p.noteCreate(.donned, now: at)
                p.sessionStarted(now: at + 0.4)
                started = at + 0.4
            }
            p.donChanged(doffed: true)
            p.sessionEnded(.doffed, now: started + 61, doffedAtStop: true)
            XCTAssertEqual(p.shortEndStreak, 0, "link drops \(linkDrops): a session that lived resets it")
        }
    }

    /// A display-app fault is never the glasses coming off: a dead session that the device stops while the don reads
    /// doffed (GlassesSession passes kind dwaUnavailable with that don) keeps its budget entry spent and raises both
    /// streaks, as before r3, and its stop never marks the drop it came with as a take-off.
    func testADisplayAppFaultIsNoTakeOff() {
        let before = cleanDrop().budgetUsed(now: 17.3)
        var p = cleanDrop()
        p.noteCreate(.linkBack, now: 17.3)               // the clean return's HFP-up create, started
        p.sessionStarted(now: 17.7)
        p.dwaReported(false, now: 25)
        p.linkChanged(connected: false, now: 30)
        p.sessionEnded(.dwaUnavailable, now: 30, doffedAtStop: true)
        XCTAssertEqual(p.hfpRecoveryStreak, 1)
        XCTAssertEqual(p.shortEndStreak, 1)
        XCTAssertEqual(p.budgetUsed(now: 31), before + 1, "the fault keeps its entry spent")
        XCTAssertEqual(p.budgetRefunds, 0)
        XCTAssertEqual(p.drops.last?.takeOff, false, "its drop is no take-off")
        XCTAssertFalse(SessionLifecyclePolicy.refundsBudget(kind: .dwaUnavailable, lived: false, doffedAtStop: true))
        XCTAssertTrue(SessionLifecyclePolicy.refundsBudget(kind: .dwaUnavailable, lived: true, doffedAtStop: true),
                      "a session that lived is refunded whatever ended it, as before")
    }

    /// A fold is the wearer's act whatever the don read at the stop: a young HFP-up recovery session folded away leaves
    /// both streaks as they were and gives its budget entry back, with the don reading donned or doffed (before: donned
    /// raised the HFP recovery's streak, doffed did not).
    func testAFoldLeavesTheStreaksWhateverTheDonRead() {
        for doffedAtStop in [false, true] {
            var p = cleanDrop()
            p.noteCreate(.linkBack, now: 17.3)           // the clean return's HFP-up create, started
            p.sessionStarted(now: 17.7)
            p.sessionEnded(.folded, now: 25, doffedAtStop: doffedAtStop)
            XCTAssertEqual(p.hfpRecoveryStreak, 0, "doffedAtStop \(doffedAtStop)")
            XCTAssertEqual(p.shortEndStreak, 0, "doffedAtStop \(doffedAtStop)")
            XCTAssertEqual(p.budgetUsed(now: 26), cleanDrop().budgetUsed(now: 17.3), "doffedAtStop \(doffedAtStop)")
            XCTAssertFalse(p.cleanReturnDisarmed, "doffedAtStop \(doffedAtStop)")
        }
    }

    /// CR-2's one strike (s1023): a fast-recovery session that the glasses end young, or that drops with the glasses on,
    /// still turns the fast path off; one the wearer takes off does not (kind doffed, or a stop whose don read doffed).
    func testTheGlassesComingOffNeverTripTheFastRecoveryBreaker() {
        func fast() -> SessionLifecyclePolicy {
            var p = SessionLifecyclePolicy()
            p.conversationBegan()
            p.noteCreate(.talk, now: 0)
            p.sessionStarted(now: 0.2)
            p.hfpChanged(active: true, now: 10)
            p.sessionEnded(.glassesEnded, now: 100)      // a healthy device end with HFP up: the 5 s fast path
            p.noteCreate(.sessionEnded, now: 105)
            p.sessionStarted(now: 105.3)
            XCTAssertTrue(p.currentFastRecovery)
            return p
        }
        var device = fast()
        device.sessionEnded(.glassesEnded, now: 112)
        XCTAssertEqual(device.fastRecoveryDisarmedWhy, "ended_young", "the glasses ended it young")
        var drop = fast()
        drop.linkChanged(connected: false, now: 112)
        drop.sessionEnded(.disconnected, now: 112)
        XCTAssertEqual(drop.fastRecoveryDisarmedWhy, "ended_young", "a young drop with the glasses on")
        var doffed = fast()
        doffed.sessionEnded(.doffed, now: 112)
        XCTAssertFalse(doffed.fastRecoveryDisarmed, "taken off")
        var stop = fast()
        stop.linkChanged(connected: false, now: 112)
        stop.sessionEnded(.disconnected, now: 112, doffedAtStop: true)
        XCTAssertFalse(stop.fastRecoveryDisarmed, "taken off, the link dropping with it")
    }

    // MARK: What the phone says meanwhile

    /// HFP back before the link (55 ms on 25 Oct) is never "Lens paused after several drops": the link edge decides.
    func testHFPUpBeforeTheLinkIsNotReconnectPaused() {
        XCTAssertNil(SessionLifecyclePolicy.hfpUpCause(linkConnected: false, decision: nil))
        XCTAssertEqual(SessionLifecyclePolicy.hfpUpCause(linkConnected: true, decision: .createNow), .waitingForPause)
        XCTAssertEqual(SessionLifecyclePolicy.hfpUpCause(linkConnected: true, decision: .after(seconds: 3, reason: "x")),
                       .waitingForPause)
        XCTAssertEqual(SessionLifecyclePolicy.hfpUpCause(linkConnected: true, decision: .refused(reason: "x")), .reconnectPaused)
        XCTAssertEqual(SessionLifecyclePolicy.hfpUpCause(linkConnected: true, decision: nil), .reconnectPaused)
    }

    /// "Voice continues" only while the mic is open; paused, the phone says how to continue.
    func testLensComingBackSaysVoiceContinuesOnlyWithTheMicOpen() {
        XCTAssertEqual(LensCauseCopy.line(.waitingForPause, micOpen: true).text, "Lens coming back\u{2026} Voice continues.")
        XCTAssertEqual(LensCauseCopy.line(.waitingForPause, micOpen: false).text, "Lens coming back\u{2026} Talk to continue.")
        XCTAssertEqual(LensCauseCopy.line(.waitingForPause).text, "Lens coming back\u{2026} Voice continues.", "default unchanged")
        XCTAssertEqual(LensCauseCopy.line(.glassesEnded, micOpen: false).text, "Lens reconnecting. Talk to continue.")
    }
}
