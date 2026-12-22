// Wave 2 fast answers FA1-2 (docs/wave2/fast-answers-design.md §5.2 "Pacer", §5.5 and critique A1): the pacer that
// keeps speculative searches from costing his real lookups on a server without spec admission (the live server
// allows one quick-route call per device per second, 10 a minute and 120 an hour, specs and real calls together).
// A fake monotonic clock: every time is passed in. Nothing here is a phone, network or server measurement.

import XCTest

final class QuickRoutePacerTests: XCTestCase {
    func testRealCallWaitsUntilOnePointZeroFiveSecondsAfterSpec() {
        XCTAssertEqual(QuickRoutePacer.interval, 1.05)
        var pacer = QuickRoutePacer()
        XCTAssertEqual(pacer.delayForReal(now: 5), 0, "nothing sent yet")
        pacer.noteSent(speculative: true, at: 10)
        XCTAssertEqual(pacer.delayForReal(now: 10.3), 0.75, accuracy: 1e-9)
        XCTAssertEqual(pacer.delayForReal(now: 11.0), 0.05, accuracy: 1e-9)
        XCTAssertEqual(pacer.delayForReal(now: 11.05), 0)
        XCTAssertEqual(pacer.delayForReal(now: 12), 0)
        // A real call never paces another real call: siblings leave together and the server admits them as a group.
        var real = QuickRoutePacer()
        real.noteSent(speculative: false, at: 10)
        XCTAssertEqual(real.delayForReal(now: 10.2), 0)
    }

    func testSiblingsShareOneReleaseTime() {
        var pacer = QuickRoutePacer()
        pacer.noteSent(speculative: true, at: 20)
        // Two sibling calls of one response ask at different moments: both leave at the same release time.
        XCTAssertEqual(20.3 + pacer.delayForReal(now: 20.3), 21.05, accuracy: 1e-9)
        XCTAssertEqual(20.6 + pacer.delayForReal(now: 20.6), 21.05, accuracy: 1e-9)
        // The first goes out at the release time; the second is not held behind it.
        pacer.noteSent(speculative: false, at: 21.05)
        XCTAssertEqual(pacer.delayForReal(now: 21.05), 0)
        XCTAssertEqual(pacer.delayForReal(now: 21.06), 0)
    }

    func testSpecSkippedJustAfterARealCall() {
        var pacer = QuickRoutePacer()
        XCTAssertEqual(pacer.allowSpec(now: 0), .send)
        pacer.noteSent(speculative: false, at: 10)
        XCTAssertEqual(pacer.allowSpec(now: 10.5), .skip(.paced))
        XCTAssertEqual(pacer.allowSpec(now: 11.04), .skip(.paced))
        XCTAssertEqual(pacer.allowSpec(now: 11.05), .send)
        // The live server refuses any second call within 1 s, so a spec right after a spec is paced too.
        pacer.noteSent(speculative: true, at: 12)
        XCTAssertEqual(pacer.allowSpec(now: 12.5), .skip(.paced))
        XCTAssertEqual(pacer.allowSpec(now: 13.1), .send)
        XCTAssertEqual(QuickRoutePacer.SpecSkip.paced.rawValue, "paced")
    }

    func testNoWaitOnceServerEchoesOrRefusesSpec() {
        var echoed = QuickRoutePacer()
        echoed.noteSent(speculative: true, at: 0)
        echoed.noteEcho()
        XCTAssertTrue(echoed.specAdmission)
        XCTAssertEqual(echoed.delayForReal(now: 0.2), 0)
        echoed.noteSent(speculative: false, at: 0.3)
        XCTAssertEqual(echoed.allowSpec(now: 0.4), .send)
        // A refusal from the spec bucket proves the server knows the header too.
        var refused = QuickRoutePacer()
        refused.noteSent(speculative: true, at: 0)
        refused.noteRefusal(code: "quick_spec_too_soon", speculative: true, at: 0.1)
        XCTAssertTrue(refused.specAdmission)
        XCTAssertEqual(refused.delayForReal(now: 0.2), 0)
        // Other refusals do not.
        var old = QuickRoutePacer()
        old.noteSent(speculative: true, at: 0)
        old.noteRefusal(code: "quick_too_soon", speculative: true, at: 0.1)
        XCTAssertFalse(old.specAdmission)
        XCTAssertEqual(old.delayForReal(now: 0.2), 0.85, accuracy: 1e-9)
    }

    func testHourBudgetSkipsSpecsAt80() {
        XCTAssertEqual(QuickRoutePacer.hourBudget, 80)
        var pacer = QuickRoutePacer()
        for i in 0..<79 { pacer.noteSent(speculative: i % 2 == 0, at: Double(i) * 30) }
        let now = 79 * 30.0
        XCTAssertEqual(pacer.allowSpec(now: now), .send, "79 calls in the hour")
        pacer.noteSent(speculative: false, at: now)
        XCTAssertEqual(pacer.allowSpec(now: now + 2), .skip(.budgetHour), "80 in the hour: specs stop")
        // When the oldest call leaves the rolling hour, specs may go again.
        XCTAssertEqual(pacer.allowSpec(now: 3600.5), .send)
        // With spec admission the server keeps a separate spec budget, so the phone does not count the hour.
        pacer.noteEcho()
        XCTAssertEqual(pacer.allowSpec(now: now + 2), .send)
    }

    func testSpecRefusalStopsSpecsForTheWindow() {
        var pacer = QuickRoutePacer()
        pacer.noteSent(speculative: true, at: 100)
        pacer.noteRefusal(code: "quick_rate_limited", speculative: true, at: 100.2)
        XCTAssertEqual(pacer.allowSpec(now: 130), .skip(.serverBudget))
        XCTAssertEqual(pacer.allowSpec(now: 160.3), .send, "the minute is over")
        pacer.noteSent(speculative: true, at: 200)
        pacer.noteRefusal(code: "quick_hourly_limit", speculative: true, at: 200)
        XCTAssertEqual(pacer.allowSpec(now: 3799), .skip(.serverBudget))
        XCTAssertEqual(pacer.allowSpec(now: 3800), .send, "the hour is over")
        pacer.noteRefusal(code: "quick_daily_limit", speculative: true, at: 5000)
        XCTAssertEqual(pacer.allowSpec(now: 5000 + 86_399), .skip(.serverBudget))
        // A busy server or a timing miss is not a budget.
        var busy = QuickRoutePacer()
        busy.noteRefusal(code: "quick_busy", speculative: true, at: 0)
        busy.noteRefusal(code: "quick_too_soon", speculative: true, at: 0)
        XCTAssertEqual(busy.allowSpec(now: 5), .send)
        // Without spec admission his own lookups share that budget: a real call refused for it stops specs too.
        var shared = QuickRoutePacer()
        shared.noteRefusal(code: "quick_rate_limited", speculative: false, at: 0)
        XCTAssertEqual(shared.allowSpec(now: 30), .skip(.serverBudget))
        // With spec admission a real call's budget is its own; a spec-bucket refusal stops specs for its window.
        var admitted = QuickRoutePacer()
        admitted.noteEcho()
        admitted.noteRefusal(code: "quick_rate_limited", speculative: false, at: 0)
        XCTAssertEqual(admitted.allowSpec(now: 30), .send)
        admitted.noteRefusal(code: "quick_spec_rate_limited", speculative: true, at: 40)
        XCTAssertEqual(admitted.allowSpec(now: 70), .skip(.serverBudget))
        XCTAssertEqual(admitted.allowSpec(now: 100), .send)
        admitted.noteRefusal(code: "quick_spec_hourly_limit", speculative: true, at: 200)
        XCTAssertEqual(admitted.allowSpec(now: 3799), .skip(.serverBudget))
        XCTAssertEqual(QuickRoutePacer.SpecSkip.serverBudget.rawValue, "server_budget")
        XCTAssertEqual(QuickRoutePacer.SpecSkip.budgetHour.rawValue, "budget_hour")
    }

    func testBusyRetryOnlyNearASpec() {
        var pacer = QuickRoutePacer()
        // quick_busy with no spec near: today's failure, no retry.
        XCTAssertNil(pacer.retryDelay(forRealRefusal: "quick_busy", sentAt: 9.9, now: 10, alreadyRetried: false))
        // While a spec is in flight: once, after 0.5 s.
        pacer.noteSent(speculative: true, at: 20)
        XCTAssertEqual(pacer.retryDelay(forRealRefusal: "quick_busy", sentAt: 21.1, now: 21.3, alreadyRetried: false),
                       0.5)
        XCTAssertNil(pacer.retryDelay(forRealRefusal: "quick_busy", sentAt: 21.8, now: 22, alreadyRetried: true), "once")
        // The spec finished after the call left: it held a slot when the call arrived.
        pacer.noteSpecEnded(cancelled: false, at: 21.2)
        XCTAssertEqual(pacer.retryDelay(forRealRefusal: "quick_busy", sentAt: 21.1, now: 21.3, alreadyRetried: false),
                       0.5)
        // It finished before the call left: no retry.
        XCTAssertNil(pacer.retryDelay(forRealRefusal: "quick_busy", sentAt: 23.4, now: 23.5, alreadyRetried: false))
        // Within 2 s of a spec cancel (the server may still hold its slot).
        pacer.noteSent(speculative: true, at: 30)
        pacer.noteSpecEnded(cancelled: true, at: 31)
        XCTAssertEqual(pacer.retryDelay(forRealRefusal: "quick_busy", sentAt: 32.9, now: 33.1, alreadyRetried: false),
                       0.5)
        XCTAssertNil(pacer.retryDelay(forRealRefusal: "quick_busy", sentAt: 33.1, now: 33.2, alreadyRetried: false))
        // quick_too_soon within 1.2 s of a spec call (cellular jitter): once, after 0.6 s.
        pacer.noteSent(speculative: true, at: 40)
        pacer.noteSpecEnded(cancelled: false, at: 40.9)
        XCTAssertEqual(pacer.retryDelay(forRealRefusal: "quick_too_soon", sentAt: 41.1, now: 41.3,
                                        alreadyRetried: false), 0.6)
        XCTAssertNil(pacer.retryDelay(forRealRefusal: "quick_too_soon", sentAt: 41.3, now: 41.5, alreadyRetried: false))
        XCTAssertNil(pacer.retryDelay(forRealRefusal: "quick_too_soon", sentAt: 41.1, now: 41.3, alreadyRetried: true))
        XCTAssertNil(pacer.retryDelay(forRealRefusal: "quick_rate_limited", sentAt: 41.1, now: 41.3,
                                      alreadyRetried: false), "never another code")
        // With spec admission a too-soon is not the spec's doing; the instance slots are still shared.
        pacer.noteEcho()
        XCTAssertNil(pacer.retryDelay(forRealRefusal: "quick_too_soon", sentAt: 41.1, now: 41.3, alreadyRetried: false))
        pacer.noteSent(speculative: true, at: 50)
        XCTAssertEqual(pacer.retryDelay(forRealRefusal: "quick_busy", sentAt: 50.2, now: 50.4, alreadyRetried: false),
                       0.5)
    }

    func testRouteStatusForTheBook() {
        var pacer = QuickRoutePacer()
        for t in [0.0, 10, 20, 30, 59] { pacer.noteSent(speculative: false, at: t) }
        pacer.noteSent(speculative: true, at: 61)
        // Every quick-route call of the last 60 s counts, specs and real calls (the live server's minute), and the
        // pacer's own verdict on a spec goes with it, so the book skips before it cancels or counts anything (A1).
        XCTAssertEqual(pacer.routeStatus(now: 61),
                       SpecRouteStatus(specAdmission: false, callsLastMinute: 5, specBlocked: .paced))
        XCTAssertEqual(pacer.routeStatus(now: 125), SpecRouteStatus(specAdmission: false, callsLastMinute: 0))
        pacer.noteEcho()
        XCTAssertEqual(pacer.routeStatus(now: 62), SpecRouteStatus(specAdmission: true, callsLastMinute: 5))
        pacer.noteRefusal(code: "quick_spec_rate_limited", speculative: true, at: 70)
        XCTAssertEqual(pacer.routeStatus(now: 80).specBlocked, .serverBudget)
        XCTAssertNil(pacer.routeStatus(now: 130).specBlocked, "the minute is over")
        var busy = QuickRoutePacer()
        for i in 0..<80 { busy.noteSent(speculative: false, at: Double(i) * 30) }
        XCTAssertEqual(busy.routeStatus(now: 2400).specBlocked, .budgetHour)
    }

    /// FA1-4's rule, kept in the pacer so it is tested here: no spec while a real call waits, for its release time or
    /// for its one retry, even once the interval alone would allow one, and with spec admission too (the server's
    /// instance slots are shared). A call stops waiting only in the step that notes its send, or when its wait is
    /// cancelled; sibling calls each count. The pacer's budget reasons keep their own codes.
    func testNoSpecWhileARealCallWaits() {
        var pacer = QuickRoutePacer()
        pacer.noteSent(speculative: true, at: 100)
        XCTAssertEqual(pacer.delayForReal(now: 100.2), 0.85, accuracy: 1e-9)
        pacer.noteRealWaiting()
        XCTAssertEqual(pacer.realCallsWaiting, 1)
        XCTAssertEqual(pacer.allowSpec(now: 101.2), .skip(.paced), "past the interval, but his call has not left")
        XCTAssertEqual(pacer.routeStatus(now: 101.2).specBlocked, .paced)
        pacer.noteRealReleased(at: 101.05)
        XCTAssertEqual(pacer.realCallsWaiting, 0)
        XCTAssertEqual(pacer.lastRealAt, 101.05, "its send is noted in the same step")
        XCTAssertEqual(pacer.allowSpec(now: 102.2), .send)

        // Siblings: each waiting call counts, so specs wait for the last one to leave.
        pacer.noteSent(speculative: true, at: 103)
        pacer.noteRealWaiting()
        pacer.noteRealWaiting()
        pacer.noteRealReleased(at: 104.05)
        XCTAssertEqual(pacer.allowSpec(now: 105.2), .skip(.paced), "one sibling still waits")
        pacer.noteRealReleased(at: 104.05)
        XCTAssertEqual(pacer.allowSpec(now: 105.2), .send)

        // With spec admission the pacer alone always sends: a retry wait still holds specs back, and a cancelled wait
        // frees them at once, with nothing sent.
        pacer.noteEcho()
        pacer.noteRealWaiting()
        XCTAssertEqual(pacer.allowSpec(now: 105.3), .skip(.paced))
        XCTAssertEqual(pacer.routeStatus(now: 105.3).specBlocked, .paced)
        pacer.noteRealWaitCancelled()
        XCTAssertEqual(pacer.realCallsWaiting, 0)
        XCTAssertEqual(pacer.allowSpec(now: 105.3), .send)
        XCTAssertEqual(pacer.lastRealAt, 104.05, "a cancelled wait sends nothing")

        // A server budget stop, or the phone's hour budget, keeps its own reason while a call waits.
        pacer.noteRealWaiting()
        pacer.noteRefusal(code: "quick_spec_rate_limited", speculative: true, at: 106)
        XCTAssertEqual(pacer.allowSpec(now: 107), .skip(.serverBudget))
        XCTAssertEqual(pacer.routeStatus(now: 107).specBlocked, .serverBudget)
        var busy = QuickRoutePacer()
        for i in 0..<80 { busy.noteSent(speculative: false, at: Double(i) * 30) }
        busy.noteRealWaiting()
        XCTAssertEqual(busy.allowSpec(now: 2400), .skip(.budgetHour))
    }
}
