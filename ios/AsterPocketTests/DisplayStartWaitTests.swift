// DisplayStartWait (docs/lens-fix/FIX_PLAN.md §2.3, §2.6). Owner: R. Pure logic only.

import XCTest

final class DisplayStartWaitTests: XCTestCase {
    private func v(_ elapsed: Double, _ state: String = "stopped", sawStarting: Bool = false, issued: Bool = true,
                   fresh: Bool = false) -> DisplayStartWait.Verdict {
        DisplayStartWait.verdict(elapsed: elapsed, state: state, sawStarting: sawStarting, issuedStart: issued,
                                 firstStartInFreshSession: fresh)
    }

    func testNoStartedAfterOnePointFiveSeconds() {
        XCTAssertEqual(v(1.49), .keepWaiting)
        XCTAssertEqual(v(1.5), .failed("no_started"))
    }

    func testFirstStartInAFreshSessionKeepsTheFourSecondCap() {
        XCTAssertEqual(v(1.5, fresh: true), .keepWaiting)
        XCTAssertEqual(v(3.99, fresh: true), .keepWaiting)
        XCTAssertEqual(v(4.0, fresh: true), .failed("timeout"))
    }

    func testHealthyStartAndRefusal() {
        XCTAssertEqual(v(0.1, "started"), .started, "healthy starts reached .started in 67-107 ms on 2026-10-01")
        XCTAssertEqual(v(0.4, "stopped", sawStarting: true), .failed("refused"), "kept for an SDK that delivers .starting")
        XCTAssertEqual(v(1.0, "starting", sawStarting: true), .keepWaiting)
    }

    func testFramesWaitingOnSomeoneElsesStartGetOnlyTheCap() {
        XCTAssertEqual(v(2.0, "starting", issued: false), .keepWaiting)
        XCTAssertEqual(v(4.0, "starting", issued: false), .failed("timeout"))
    }

    func testTwoFastFailuresInARowMeanUnresponsive() {
        var w = DisplayStartWait()
        XCTAssertFalse(w.record(.failed("no_started"), usedFirstStartCap: false))
        XCTAssertTrue(w.record(.failed("no_started"), usedFirstStartCap: false), "second in a row")
        XCTAssertEqual(w.consecutiveNoStarted, 0, "reported once, then counts again")
    }

    func testFirstStartCapFailuresAndSuccessesDoNotCount() {
        var w = DisplayStartWait()
        XCTAssertFalse(w.record(.failed("timeout"), usedFirstStartCap: true))
        XCTAssertFalse(w.record(.failed("no_started"), usedFirstStartCap: false))
        XCTAssertFalse(w.record(.started, usedFirstStartCap: false), "a success resets the run")
        XCTAssertFalse(w.record(.failed("no_started"), usedFirstStartCap: false))
        XCTAssertTrue(w.record(.failed("no_started"), usedFirstStartCap: false))
    }

    /// On 2026-10-01 the first wedged start came 9.7 s after the session create (not fresh):
    /// the new rule fails each start at 1.5 s and reports the DWA after the second one, instead of
    /// 13 starts of about 4 s each.
    func testWedgeOfTheRunIsDetectedOnTheSecondStart() {
        var w = DisplayStartWait()
        var starts = 0
        var reported = false
        while !reported, starts < 13 {
            starts += 1
            let verdict = v(DisplayStartWait.noStartedFailAfter)
            reported = w.record(verdict, usedFirstStartCap: false)
        }
        XCTAssertEqual(starts, 2)
    }
}
