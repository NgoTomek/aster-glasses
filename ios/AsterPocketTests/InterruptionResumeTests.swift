// InterruptionResume (docs/lens-fix/FIX_PLAN.md §10 item 2; RUN2_FINDINGS item 1). Owner: R.

import XCTest

final class InterruptionResumeTests: XCTestCase {
    func testResumesOnlyAnInterruptionThatClosedAnOpenMic() {
        for cause in [PauseCause.call, .siri, .audioInterruption] {
            XCTAssertEqual(InterruptionResume.decide(pausedBy: cause, shouldResume: true, wearerPaused: false), .resume, "\(cause)")
        }
        XCTAssertEqual(InterruptionResume.decide(pausedBy: .audioInterruption, shouldResume: false, wearerPaused: false),
                       .stayPaused(reason: "no_should_resume"), "without shouldResume, Talk resumes")
        XCTAssertEqual(InterruptionResume.decide(pausedBy: .call, shouldResume: true, wearerPaused: true),
                       .stayPaused(reason: "wearer_paused"), "a wearer pause is never auto-resumed")
    }

    func testNeverResumesAWearerOrSystemPause() {
        for cause in PauseCause.allCases where !InterruptionResume.interruptionCauses.contains(cause) {
            XCTAssertEqual(InterruptionResume.decide(pausedBy: cause, shouldResume: true, wearerPaused: false),
                           .stayPaused(reason: "not_interruption"), "\(cause)")
        }
        XCTAssertEqual(InterruptionResume.decide(pausedBy: nil, shouldResume: true, wearerPaused: false),
                       .stayPaused(reason: "not_interruption"))
    }

    func testGlassesRoutesOnly() {
        XCTAssertTrue(InterruptionResume.routeAllowsResume("C1"))
        XCTAssertTrue(InterruptionResume.routeAllowsResume("C2"))
        XCTAssertFalse(InterruptionResume.routeAllowsResume("C4"), "never the phone mic")
        XCTAssertFalse(InterruptionResume.routeAllowsResume("C5"))
    }

    /// RUN2: the warm clock ran out while paused(call) (warm_timeout 120 s later). It is held
    /// while the interruption has the mic, at most `holdMax`.
    func testWarmClockHeldDuringTheInterruption() {
        XCTAssertFalse(InterruptionResume.warmClockHeld(interruptionSince: nil, now: 100))
        XCTAssertTrue(InterruptionResume.warmClockHeld(interruptionSince: 0, now: 121))
        XCTAssertFalse(InterruptionResume.warmClockHeld(interruptionSince: 0, now: InterruptionResume.holdMax))
    }

    /// Review fix (RUN2 item 1, log seq 512/516 → 536/537 → 553/555): began (mic open) → began
    /// (mic already closed by the interruption) → ended(shouldResume) still resumes, and the
    /// second began does not move the clock.
    func testSecondBeganKeepsTheResumeArmed() {
        var state = InterruptionResume.began(since: nil, armed: false, now: 10, tracked: true, micOpen: true, live: true)
        XCTAssertEqual(state.since, 10); XCTAssertTrue(state.armed)
        state = InterruptionResume.began(since: state.since, armed: state.armed, now: 12, tracked: true, micOpen: false, live: true)
        XCTAssertEqual(state.since, 10, "the second began keeps the episode start")
        XCTAssertTrue(state.armed, "the second began must not disarm the resume")
        XCTAssertEqual(InterruptionResume.decide(pausedBy: .audioInterruption, shouldResume: true, wearerPaused: !state.armed),
                       .resume)
    }

    func testBeganWithTheMicClosedIsNotArmed() {
        let state = InterruptionResume.began(since: nil, armed: false, now: 5, tracked: true, micOpen: false, live: true)
        XCTAssertFalse(state.armed)
        let untracked = InterruptionResume.began(since: nil, armed: false, now: 5, tracked: false, micOpen: true, live: false)
        XCTAssertNil(untracked.since)
    }
}

// Patch M2 K7 (audit C4; FIX_PLAN M2-F.2): the reclaim keeps trickling instead of giving up, and a
// mic-close / mic-open pair queued together collapses.
final class M2InterruptionTests: XCTestCase {

    /// After 2 / 4 / 8 s, one try every 15 s while Talk is in force, up to 5 min from the episode's
    /// first ask (the scheduler asks again right after each attempt).
    func testTrickleScheduleAndGivesUpAtFiveMinutes() {
        var r = InterruptionReclaim()
        var t = 0.0
        var delays: [Double] = []
        while let d = r.nextDelay(now: t) {
            delays.append(d)
            t += d + 0.3                                  // the attempt itself takes a moment
            XCTAssertLessThan(delays.count, 40, "bounded")
        }
        XCTAssertEqual(Array(delays.prefix(4)), [2, 4, 8, 15])
        XCTAssertTrue(delays.dropFirst(3).allSatisfy { $0 == 15 })
        XCTAssertLessThanOrEqual(t, InterruptionReclaim.trickleMax + 16)
        XCTAssertGreaterThan(t, InterruptionReclaim.trickleMax - 16, "it keeps going for about 5 min")
        XCTAssertNil(r.nextDelay(now: t + 1), "the episode is over")
        XCTAssertEqual(r.nextDelay(now: t + 120), 2, "a new episode after a quiet minute starts fast again")
    }

    /// fac0e3b5 t=470.5-496.5: one episode used the three fast steps (other audio playing), then two
    /// new episodes 24 s and 26 s later each logged `gave_up` at once. Replayed: they trickle instead.
    func testFac0e3b5EpisodesTrickleInsteadOfGivingUp() {
        var r = InterruptionReclaim()
        XCTAssertEqual(r.nextDelay(now: 470.524), 2)
        XCTAssertEqual(r.nextDelay(now: 472.582), 4)
        XCTAssertEqual(r.nextDelay(now: 476.592), 8)
        XCTAssertEqual(r.nextDelay(now: 494.278), 15, "was gave_up")
        XCTAssertTrue(r.trickling)
        XCTAssertEqual(r.nextDelay(now: 496.502), 15, "was gave_up")
    }

    func testResetClearsTheEpisode() {
        var r = InterruptionReclaim()
        for t in [0.0, 1, 2] { _ = r.nextDelay(now: t) }
        r.reset()
        XCTAssertEqual(r.nextDelay(now: 3), 2)
        XCTAssertEqual(r.episodeStartedAt, 3)
    }

    // MARK: Earcon pair collapse (the double chirp)

    /// fac0e3b5: mic-close asked at 494.277 and mic-open at 494.341 (both mixed at 494.571, same
    /// start_ns); mic-close at 496.502 and mic-open at 498.588 (the speech path was down in between;
    /// both mixed at 498.921). In both the close was still queued when the open was asked for.
    func testAQueuedMicCloseAndAMicOpenCollapse() {
        XCTAssertTrue(EarconPairCollapse.collapses(queued: .micClose, new: .micOpen))
        XCTAssertFalse(EarconPairCollapse.collapses(queued: .micOpen, new: .micClose), "a mic-open is never hidden")
        XCTAssertFalse(EarconPairCollapse.collapses(queued: .problem, new: .micOpen))
        XCTAssertFalse(EarconPairCollapse.collapses(queued: .micClose, new: .ack))
    }

    func testAMicCloseWaitsThreeHundredMillisecondsForItsPair() {
        XCTAssertEqual(EarconPairCollapse.holdRemaining(.micClose, age: 0), 0.3, accuracy: 1e-9)
        XCTAssertEqual(EarconPairCollapse.holdRemaining(.micClose, age: 0.064), 0.236, accuracy: 1e-9)
        XCTAssertEqual(EarconPairCollapse.holdRemaining(.micClose, age: 0.31), 0)
        for e in Earcon.allCases where e != .micClose {
            XCTAssertEqual(EarconPairCollapse.holdRemaining(e, age: 0), 0, "\(e)")
        }
    }
}

// Patch M2 review: K7 re-opened the episode after `ended`, so a Talk left a stale `since` that blocked
// the next interruption's automatic resume and held the warm clock.
final class M2ReviewInterruptionBookTests: XCTestCase {

    func testTalkAfterEndedWithoutShouldResumeThenNextInterruptionResumes() {
        var book = InterruptionEpisodeBook()
        XCTAssertTrue(book.began(now: 10, tracked: true, micOpen: true, live: true))
        let start = book.endEpisode()
        XCTAssertEqual(start, 10)
        let first = book.decide(pausedBy: .audioInterruption, shouldResume: false)
        XCTAssertEqual(first.decision, .stayPaused(reason: "no_should_resume"))
        XCTAssertTrue(first.wasArmed)
        book.startTrickle(episodeStart: start, now: 12)
        XCTAssertNil(book.since, "ended closes the episode even while the reclaim trickles")
        XCTAssertFalse(InterruptionResume.warmClockHeld(interruptionSince: book.since, now: 20))
        XCTAssertTrue(book.reclaimEpisodeOpen)
        // The wearer's Talk (the documented way back) closes the trickle.
        XCTAssertTrue(book.talk())
        XCTAssertFalse(book.reclaimEpisodeOpen)
        // The next interruption (mic open again after the Talk) is a fresh, armed episode...
        XCTAssertTrue(book.began(now: 100, tracked: true, micOpen: true, live: true))
        XCTAssertEqual(book.since, 100)
        _ = book.endEpisode()
        // ...and its ended(shouldResume) resumes.
        XCTAssertEqual(book.decide(pausedBy: .audioInterruption, shouldResume: true).decision, .resume)
    }

    func testANewInterruptionDuringTheTrickleKeepsTheTalkInForce() {
        var book = InterruptionEpisodeBook()
        book.began(now: 0, tracked: true, micOpen: true, live: true)
        let start = book.endEpisode()
        _ = book.decide(pausedBy: .audioInterruption, shouldResume: false)
        book.startTrickle(episodeStart: start, now: 1)
        // A second interruption arrives while paused (mic closed): still armed, trickle replaced by the episode.
        XCTAssertTrue(book.began(now: 30, tracked: true, micOpen: false, live: true))
        XCTAssertTrue(book.armed)
        XCTAssertNil(book.trickleSince)
        XCTAssertEqual(book.since, 30)
        _ = book.endEpisode()
        XCTAssertEqual(book.decide(pausedBy: .audioInterruption, shouldResume: true).decision, .resume)
    }

    func testGiveUpOrStopClosesTheTrickle() {
        var book = InterruptionEpisodeBook()
        book.began(now: 0, tracked: true, micOpen: true, live: true)
        _ = book.endEpisode()
        _ = book.decide(pausedBy: .audioInterruption, shouldResume: false)
        book.startTrickle(episodeStart: 0, now: 1)
        book.closeTrickle()
        XCTAssertFalse(book.reclaimEpisodeOpen)
        XCTAssertFalse(book.talk(), "nothing left to close")
    }
}
