// Lens send failures: slow vs lost (Patch A1, runA3 1 Oct t=42-79 s). Owner: L.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// runA3: the display reached `.started` (a cold start of 2,913 ms) and then six sends hit the SDK's
// 5 s "Timed out waiting for display response" while the display never reported stopping; sends
// recovered by themselves (under 200 ms from t=80). Every timeout was turned into
// `lens_lost {cause:send_failed}` -> "lens didn't start" on the phone and "Lens is off for now" in
// the ear, and each retry (an instant `available`, since the display was still `.started`) reset the
// backoff and forced another frame onto the slow link.
//
// Policy:
// - A send that TIMED OUT while the display is `.started` is `slow`: no availability change, no
//   loss cause, nothing spoken (`lens_slow` is logged). The latest-wins queue keeps only the newest
//   frame waiting.
// - The lens is called lost after `lostAfterTimeouts` timeouts in a row that span at least
//   `lostAfterSeconds` with no successful send between them (`send_timeout`, silent, cause "lens off"),
//   or at once for any other send error or when the display is not `.started` (`send_failed`).
// - A successful send ends the streak. Display lifecycle events (stopped, detached) stay the
//   controller's business, as before.
// - The display retry backoff is reset only by a real start (`display_start` ran and succeeded) or a
//   successful send, never by a retry that found the display already `.started`.
// Thresholds are provisional [HW]: nothing here is a measurement of the glasses.

import Foundation

struct LensSendHealth: Equatable, Sendable {
    static let lostAfterTimeouts = 3
    static let lostAfterSeconds: Double = 15

    enum Verdict: Equatable, Sendable {
        /// Keep the lens available; log `lens_slow`.
        case slow(consecutive: Int)
        /// Declare the lens lost with this cause (`lens_lost.cause`). `announce`: the once-per-wear
        /// spoken line may follow (false for a slow-but-started display).
        case lost(cause: String, announce: Bool)
    }

    private(set) var consecutiveTimeouts = 0
    private(set) var streakStartedAt: Double?

    init() {}

    /// True for the SDK's display response timeout ("Timed out waiting for display response").
    static func isTimeout(_ error: String) -> Bool {
        let e = error.lowercased()
        return e.contains("timed out") || e.contains("timeout")
    }

    mutating func noteFailure(error: String, displayStarted: Bool, now: Double) -> Verdict {
        guard displayStarted, Self.isTimeout(error) else {
            reset()
            return .lost(cause: "send_failed", announce: true)
        }
        consecutiveTimeouts += 1
        let since = streakStartedAt ?? now
        streakStartedAt = since
        if consecutiveTimeouts >= Self.lostAfterTimeouts, now - since >= Self.lostAfterSeconds {
            // Review fix: a new streak after the loss, so a retry that finds the display started is not
            // declared lost again by its first timeout (lens availability flapping every retry).
            reset()
            return .lost(cause: "send_timeout", announce: false)
        }
        return .slow(consecutive: consecutiveTimeouts)
    }

    mutating func noteSuccess() { reset() }

    mutating func reset() {
        consecutiveTimeouts = 0
        streakStartedAt = nil
    }

    /// Whether `becameAvailable` may reset the display retry backoff: only after a real start
    /// (the display was not already `.started` when the retry ran).
    static func resetsBackoff(wasStartedBefore: Bool) -> Bool { !wasStartedBefore }
}

// MARK: - Patch M4: what a picture costs to send (docs/visuals-m4/SPEC.md §4.2, §4.3.1; BUILD_PLAN P1 item 5)
//
// runN2 (df751234, 09:57:47 to 09:58:07): 7 picture sends for 2 pictures, 1.32-2.79 s each, because mic-state, rail
// and entry repaints re-sent the whole frame. M4 freezes the rail on picture views (LensFrameDeriver) and counts EVERY
// image send of a view, whatever caused it (content, rail, entry, session re-create, governor): `image_sends` in the
// `picture_view` probe line. Target: at most `VisualLimits.maxImageSendsPerView` (2) per view: the first show plus at
// most one re-send when the lens session is re-created.

/// One picture view on the lens: a `picture` card or a full-screen / zoom view, keyed by frame id and level.
struct PictureViewKey: Equatable, Hashable, Sendable {
    var frameId: String
    /// `PictureViewLevel.rawValue` ("picture", "full", "zoom2", "zoom3") or "card" for a fact with a half-panel photo.
    var level: String
    var index: Int
    var of: Int

    /// The view a frame shows, or nil when it carries no picture.
    static func of(_ frame: LensFrame) -> PictureViewKey? {
        switch frame.content {
        case .picture(_, _, _, let index, let of)?:
            return PictureViewKey(frameId: frame.id, level: PictureViewLevel.picture.rawValue, index: index, of: of)
        case .pictureView(let v, _)?:
            return PictureViewKey(frameId: frame.id, level: v.level.rawValue, index: v.index, of: v.of)
        case .fact(_, _, _, _?)? where frame.v2?.sendClass == .image:
            return PictureViewKey(frameId: frame.id, level: PictureViewLevel.card.rawValue, index: 1, of: 1)
        default:
            return nil
        }
    }
}

/// Counts image sends per picture view and keeps the rolling send times (SPEC §4.3.1 measured sizing input).
/// PURE; LensController feeds it from every transmitted frame.
struct PictureSendCounter: Equatable, Sendable {
    struct Send: Equatable, Sendable {
        var view: PictureViewKey
        /// The view's image sends so far, this one included.
        var imageSends: Int
        /// `card_sent.why` of this send.
        var why: String
        /// Over the per-view target (`VisualLimits.maxImageSendsPerView`).
        var overTarget: Bool
    }

    private(set) var current: PictureViewKey?
    private(set) var imageSends = 0
    /// Send times of the last `VisualLimits.sendTimeWindow` image sends (seconds), oldest first.
    private(set) var recentSendSeconds: [Double] = []

    init() {}

    /// A frame reached the glasses. Returns the image send it was (nil when the frame carries no picture). A frame
    /// without a picture ends the view, so the next picture starts a new count.
    mutating func noteTransmit(_ frame: LensFrame, why: String, ms: Double? = nil) -> Send? {
        guard let key = PictureViewKey.of(frame) else {
            current = nil
            imageSends = 0
            return nil
        }
        if key != current {
            current = key
            imageSends = 0
        }
        imageSends += 1
        if let ms { noteSendTime(ms / 1000) }
        return Send(view: key, imageSends: imageSends, why: why, overTarget: imageSends > VisualLimits.maxImageSendsPerView)
    }

    mutating func noteSendTime(_ seconds: Double) {
        recentSendSeconds.append(max(0, seconds))
        if recentSendSeconds.count > VisualLimits.sendTimeWindow {
            recentSendSeconds.removeFirst(recentSendSeconds.count - VisualLimits.sendTimeWindow)
        }
    }

    /// The median of the last `sendTimeWindow` image sends (nil before any).
    var p50Seconds: Double? {
        guard !recentSendSeconds.isEmpty else { return nil }
        let s = recentSendSeconds.sorted()
        let n = s.count
        return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    }

    /// SPEC §4.3.1: step the picture size down one level when the rolling p50 is over 1.5 s (a full window only, so
    /// one slow send never decides). M3's two-failure rule stays as the floor (owner V reads this).
    var suggestsStepDown: Bool {
        guard recentSendSeconds.count >= VisualLimits.sendTimeWindow, let p50 = p50Seconds else { return false }
        return p50 > VisualLimits.sendTimeP50StepDownSeconds
    }
}
