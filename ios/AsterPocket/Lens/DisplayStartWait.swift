// DisplayStartWait: when a `display.start()` has failed (docs/lens-fix/FIX_PLAN.md §2.3).
// Owner: R.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). LensDisplay polls the display
// state every 100 ms after a start and asks `verdict(...)`.
//
// Evidence (DIAGNOSIS §2.2, 2026-10-01): healthy starts went straight to `.started` in 67-107 ms,
// and SDK 1.0.0 never delivered `.starting`, healthy or wedged. Under the wedge a start produced
// no callback at all and the app waited its full 4 s, 13 times. So the signal is a missing
// `.started`, not a missing `.starting`: fail after 1.5 s [HW]. The first start within 20 s of a
// session create keeps the 4 s cap (the DWA may still be launching; no timing exists yet) [HW].
// Two consecutive fast failures in one attach mark the display unresponsive (a DWA fault, §2.1).

import Foundation

struct DisplayStartWait: Equatable, Sendable {
    enum Verdict: Equatable, Sendable {
        case keepWaiting
        case started
        /// "no_started" (fast rule), "refused" (`.stopped` after `.starting`), "timeout" (cap).
        case failed(String)

        var logName: String {
            switch self {
            case .keepWaiting: return "waiting"
            case .started: return "started"
            case .failed(let r): return r
            }
        }
    }

    /// No `.started` within this long after `start()` = failed. [HW]
    static let noStartedFailAfter: Double = 1.5
    /// Overall cap, and the wait for a first start in a fresh session. [HW]
    static let cap: Double = 4.0
    /// Consecutive fast failures (per attach) that mark the display unresponsive.
    static let unresponsiveAfter = 2

    /// - Parameters:
    ///   - elapsed: seconds since `start()` was issued (or since the wait began).
    ///   - state: the mapped display state ("started", "starting", "stopped", ...).
    ///   - sawStarting: `.starting` was observed during this wait (never seen on SDK 1.0.0).
    ///   - issuedStart: this wait follows the app's own `start()` (frames waiting on someone
    ///     else's start pass false and only get the cap).
    ///   - firstStartInFreshSession: the first start within 20 s of a session create.
    static func verdict(elapsed: Double, state: String, sawStarting: Bool, issuedStart: Bool,
                        firstStartInFreshSession: Bool,
                        noStartedFailAfter: Double = DisplayStartWait.noStartedFailAfter,
                        cap: Double = DisplayStartWait.cap) -> Verdict {
        if state == "started" { return .started }
        if state == "stopped", sawStarting { return .failed("refused") }
        let limit = issuedStart && !firstStartInFreshSession ? min(noStartedFailAfter, cap) : cap
        if elapsed >= limit {
            return limit < cap ? .failed("no_started") : .failed("timeout")
        }
        return .keepWaiting
    }

    /// Consecutive no-`.started` failures in this attach. Starts that used the 4 s first-start
    /// cap are not counted (the DWA may have been launching).
    private(set) var consecutiveNoStarted = 0

    init() {}

    /// Feeds one finished start. Returns true when the display just became unresponsive (the
    /// caller reports a DWA fault once and the counter starts again).
    mutating func record(_ verdict: Verdict, usedFirstStartCap: Bool) -> Bool {
        switch verdict {
        case .started:
            consecutiveNoStarted = 0
            return false
        case .keepWaiting:
            return false
        case .failed:
            guard !usedFirstStartCap else { return false }
            consecutiveNoStarted += 1
            if consecutiveNoStarted >= Self.unresponsiveAfter {
                consecutiveNoStarted = 0
                return true
            }
            return false
        }
    }

    mutating func reset() { consecutiveNoStarted = 0 }
}
