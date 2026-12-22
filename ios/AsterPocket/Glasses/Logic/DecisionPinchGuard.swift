// Wave 2 cloud bridge (P8a; docs/wave2/cloud-bridge-design.md §5.5 "Pinch guard" and its Critique B3 and B14; Wave 2
// schedule, shared infrastructure 6): one pinch guard for every decision card on the lens.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). LensController notes every frame it hands to the display
// and asks the guard in handleTap, after PinchGrace. Built minimal for the cloud bridge, in the shape capture's guard
// takes (rules per frame-id prefix, each with its own arm delay), so capture (feature 3) adds its rules to this one
// guard rather than building a second.
//
// Why: each DAT send replaces the whole view, so the focus most likely lands on the first button again after every send
// [HW H3]. A pinch meant for what was on the lens a moment before (Stop while Aster spoke, the card before, the rail
// before a re-send) can land on a decision button. So a guarded button counts only when:
// - the lens's latest transmit is that frame and still offers that button. Another frame, the same frame showing
//   `Speaking · Stop`, or nothing at all (never sent, or cleared since) is `notOnLens`;
// - at least the button's arm delay has passed since that transmit (whole milliseconds, so 1.0 s is 1000 ms on any clock
//   value). Sooner is `early`. Every transmit re-arms it: a keep-alive repaint, the rail coming back after speech, a
//   resumed or re-created display. The tap's own rendition age counts too when the glasses report it.
// Only the buttons the rules name are guarded (the machine's: choices, Decline and Approve at 1.0 s, HandsLensCopy);
// every other button passes untouched, the undo card's Cancel included. A dropped pinch costs a second pinch; a wrong
// approval costs more. The delays are design values; the glasses' own send-to-render time decides the real ones.
// Wave 2 capture C6: its rule (CaptureCard.pinchRule: Add, and choiceA / choiceB on `e_` frames, CaptureTiming.armDelay
// 0.8 s) sits beside the machine's in LensController's guard. LensController.handleTap applies every rule the same way:
// - It logs each dropped pinch once: a machine card's as `hands_pinch_ignored` {why: early, stale or duplicate, action,
//   frame_id, since_card_ms} (docs/probe-protocol.md), a capture card's as `lens_action` {action, frame_id, source,
//   guarded: `Verdict.logReason` or decision_stale / decision_duplicate, since_ms}.
// - It forwards a card's guarded button once (`decidedFrames`): a second guarded pinch on the same frame id is dropped
//   as `duplicate` (a second Add would be a second write). So each capture stage goes up as its own card, with the new
//   `e_` id every present call makes, never as the decided card changed in place. The stages after a decision (added,
//   removed, deferred, a problem card) offer no guarded button anyway, since a pick adds at once.
// Which cards wait for a decision at all (lensBusyReason, the job delivery gate) is DecisionCards' rule.
// Nothing here is hardware-verified.

import Foundation

struct DecisionPinchGuard: Equatable, Sendable {
    /// Decision buttons: `actions` on frames whose id starts with `framePrefix` (nil: any frame) count only `armDelay`
    /// seconds after each transmit that put them on the lens.
    struct Rule: Equatable, Sendable {
        var actions: Set<LensAction>
        var framePrefix: String?
        var armDelay: Double

        init(actions: Set<LensAction>, framePrefix: String? = nil, armDelay: Double) {
            self.actions = actions
            self.framePrefix = framePrefix
            self.armDelay = armDelay
        }

        func covers(_ action: LensAction, frameId: String) -> Bool {
            guard actions.contains(action) else { return false }
            guard let framePrefix else { return true }
            return frameId.hasPrefix(framePrefix)
        }
    }

    enum Verdict: Equatable, Sendable {
        /// Not a guarded button on this frame: handled exactly as without the guard.
        case unguarded
        /// A guarded button, pinched at least its arm delay after the transmit that put it on the lens.
        case accepted(sinceMs: Int)
        /// Too soon after that transmit: dropped, and the card stays.
        case early(sinceMs: Int)
        /// The lens's latest transmit is another frame, this frame without this button, or nothing: dropped.
        case notOnLens

        /// The pinch goes on to the action handler.
        var forwards: Bool {
            switch self {
            case .unguarded, .accepted: return true
            case .early, .notOnLens: return false
            }
        }

        /// A capture card's `lens_action {guarded}` code for a dropped pinch (LensController.handleTap, `e_` frames); nil
        /// when it forwards. A machine card's drop is `hands_pinch_ignored` {why} instead.
        var logReason: String? {
            switch self {
            case .unguarded, .accepted: return nil
            case .early: return "decision_early"
            case .notOnLens: return "decision_not_on_lens"
            }
        }

        /// The age the verdict was made on; nil when no transmit was compared.
        var sinceMs: Int? {
            switch self {
            case .accepted(let ms), .early(let ms): return ms
            case .unguarded, .notOnLens: return nil
            }
        }
    }

    /// The lens's latest transmit.
    private struct Transmit: Equatable, Sendable {
        let frameId: String
        let rail: LensRail?
        let at: Double
    }

    let rules: [Rule]
    private var latest: Transmit?

    init(rules: [Rule]) {
        self.rules = rules
    }

    /// The arm delay of `action` on `frameId` in seconds (the longest rule that covers it); nil when unguarded.
    func armDelay(for action: LensAction, frameId: String) -> Double? {
        rules.filter { $0.covers(action, frameId: frameId) }.map(\.armDelay).max()
    }

    /// Every frame that reached the display, decision card or not (`at`: monotonic seconds), so a frame that replaced the
    /// card disarms it.
    mutating func noteTransmit(_ frame: LensFrame, at: Double) {
        latest = Transmit(frameId: frame.id, rail: frame.rail, at: at)
    }

    /// The lens shows nothing now; the next transmit arms again.
    mutating func reset() {
        latest = nil
    }

    /// What happens to a lens pinch on `action` of frame `frameId` at `now` (the transmit clock). `sinceSendMs`: the
    /// tap's own rendition age (`LensActionTap.sinceSendMs`), nil when unknown.
    func verdict(for action: LensAction, frameId: String, now: Double, sinceSendMs: Double? = nil) -> Verdict {
        guard let delay = armDelay(for: action, frameId: frameId) else { return .unguarded }
        guard let latest, latest.frameId == frameId, Self.offers(latest.rail, action) else { return .notOnLens }
        var since = Self.wholeMs(now - latest.at)
        if let sinceSendMs { since = min(since, Self.wholeMs(sinceSendMs / 1000)) }
        return since >= Self.wholeMs(delay) ? .accepted(sinceMs: since) : .early(sinceMs: since)
    }

    /// `verdict(for:frameId:now:sinceSendMs:).forwards`.
    func accepts(_ action: LensAction, frameId: String, now: Double, sinceSendMs: Double? = nil) -> Bool {
        verdict(for: action, frameId: frameId, now: now, sinceSendMs: sinceSendMs).forwards
    }

    /// A rail offers its two buttons. A frame drawn without a rail carries its buttons in its content (pairing), which the
    /// guard cannot see, so it may offer any.
    static func offers(_ rail: LensRail?, _ action: LensAction) -> Bool {
        guard let rail else { return true }
        return rail.primary == action || rail.secondary == action
    }

    /// Seconds to whole milliseconds, rounded (100.8 - 100 is 800, not 799) and clamped. A broken clock value never traps
    /// and never counts as armed: NaN and -infinity are the earliest possible.
    static func wholeMs(_ seconds: Double) -> Int {
        let ms = (seconds * 1000).rounded()
        guard ms.isFinite else { return ms > 0 ? Int(Int32.max) : Int(Int32.min) }
        return Int(min(max(ms, Double(Int32.min)), Double(Int32.max)))
    }
}
