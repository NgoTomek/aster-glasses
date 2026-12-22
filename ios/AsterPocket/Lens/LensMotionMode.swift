// Lens v2 density mode from motion (design/lens-v2/LENS_V2_SPEC.md §2): the whole lens when still.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). The signal comes from the phone's motion
// coprocessor (Glasses/LensMotionSource.swift, CoreMotion activity); times are monotonic seconds passed in.
//
// - Still needs a stationary signal that has lasted `toStill` (10 s, the spec's hysteresis), or a memo
//   recording (the wearer is in a meeting or dictating).
// - Moving comes back after `toMoving` (3 s) of a walking / running / cycling / driving signal: a safety
//   choice (the street must come back quickly; the spec's 10 s applies to entering Still).
// - Patch M1 (hardware log 2 Oct 03:24) made `unknown` keep the mode for a 30 s grace.
// - Patch M2 V7 (audit-lens-ui L2: the motion API reports `unknown` most of the time, so a seated wearer had the
//   walking layout for 516 of 540 s): the lens STARTS in Still, `unknown` keeps the current mode with no time
//   limit (it subsumes M1's grace), and only a positive moving signal (walking, running, cycling, automotive at
//   medium / high confidence, Glasses/LensMotionSource.swift) held for `toMoving` (3 s) switches to Moving.
//   Stationary held for `toStill` (10 s) switches back. `reset()` (the motion source stopped) goes back to Still,
//   and a memo is Still at once.
// - `LensModeRepaintGate`: a switch to Moving always repaints (safety); a switch to Still re-sends the same
//   content card at most once.
// Nothing here is hardware-verified [HW G8: the walking glance].

import Foundation

enum LensMotionSignal: String, Equatable, Sendable {
    case stationary
    case moving
    case unknown
}

struct LensMotionClassifier: Equatable, Sendable {
    /// A stationary signal must last this long before the lens uses the whole display again.
    static let toStill: Double = 10
    /// A moving signal must last this long before the lens clears the top band.
    static let toMoving: Double = 3
    /// Patch M2 V7: the mode a conversation starts in (and goes back to on `reset`).
    static let initialMode: LV2Mode = .still

    private(set) var mode: LV2Mode = LensMotionClassifier.initialMode
    private(set) var signal: LensMotionSignal = .unknown
    /// When the current signal started (monotonic seconds).
    private(set) var signalSince: Double = 0
    private(set) var memoRunning = false

    init() {}

    /// The mode the inputs call for at `now` once their hold time has passed. `unknown` keeps the mode.
    func target(at now: Double) -> LV2Mode {
        if memoRunning { return .still }
        switch signal {
        case .stationary: return .still
        case .moving: return .moving
        case .unknown: return mode
        }
    }

    /// Feeds a signal (repeated signals keep their start time). Returns true when `mode` changed.
    @discardableResult
    mutating func update(signal new: LensMotionSignal, memoRunning memo: Bool, now: Double) -> Bool {
        if new != signal {
            signal = new
            signalSince = now
        }
        memoRunning = memo
        return settle(now: now)
    }

    /// The motion source stopped (end of a conversation, setting changed): forget the signal and go back to
    /// Still, the conversation's starting mode. Returns true when `mode` changed.
    @discardableResult
    mutating func reset(memoRunning memo: Bool, now: Double) -> Bool {
        let before = mode
        signal = .unknown
        signalSince = now
        memoRunning = memo
        mode = Self.initialMode
        return mode != before
    }

    /// Re-evaluates at `now` (the caller's timer fires at `nextChangeAt`). Returns true when `mode` changed.
    @discardableResult
    mutating func settle(now: Double) -> Bool {
        let want = target(at: now)
        guard want != mode else { return false }
        if memoRunning, want == .still {
            mode = .still
            return true
        }
        let hold = want == .still ? Self.toStill : Self.toMoving
        guard now - signalSince >= hold - 1e-9 else { return false }
        mode = want
        return true
    }

    /// When a pending change would take effect (nil = none pending).
    var nextChangeAt: Double? {
        if memoRunning { return mode == .still ? nil : signalSince }
        switch signal {
        case .stationary: return mode == .still ? nil : signalSince + Self.toStill
        case .moving: return mode == .moving ? nil : signalSince + Self.toMoving
        case .unknown: return nil
        }
    }

    /// The mode a frame uses: with motion modes off the lens is always Moving-safe, with "Always use the
    /// whole lens" always Still.
    static func effective(_ mode: LV2Mode, setting: LensDensitySetting) -> LV2Mode {
        switch setting {
        case .auto: return mode
        case .alwaysMoving: return .moving
        case .alwaysStill: return .still
        }
    }
}

/// Patch M1: a mode switch re-lays out the card on the lens. A switch to Moving ALWAYS repaints (the street
/// must come back quickly); a switch to Still re-sends the same content card at most once (a later switch to
/// Still for that card waits for the next real change, which carries the new mode).
struct LensModeRepaintGate: Equatable, Sendable {
    /// The content card already re-sent once for a switch to Still.
    private(set) var resentCardId: String?

    init() {}

    /// Whether a switch to `mode` may repaint now. `cardId` is the content card on the lens (nil = no card:
    /// state / caption / idle screens always follow the mode).
    mutating func allowRepaint(cardId: String?, to mode: LV2Mode) -> Bool {
        if mode == .moving { return true }
        guard let cardId else { return true }
        if resentCardId == cardId { return false }
        resentCardId = cardId
        return true
    }
}

/// Settings › Lens › Layout (Lens v2). `auto` follows motion.
enum LensDensitySetting: String, Codable, Sendable, CaseIterable {
    case auto
    /// Always keep the top of the lens clear (the walking layout).
    case alwaysMoving
    /// Always use the whole lens (the still layout), even while walking.
    case alwaysStill
}
