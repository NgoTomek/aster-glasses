// MicGate: the ONLY owner of the capture track (LENS_EXPERIENCE.md §10.1, T1, T3). Owner: P3.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
// - `open` accepts only `.userTalk` (T1): nothing else can open the mic.
// - `close` accepts every reason.
// - The earcon plays inside the gate, on every path (T3). A fault close
//   (micLost) plays mic-close then problem 150 ms later.
// - Reconnecting keeps the gate open (frames are discarded locally, §4.1).
// - `syncTrack()` re-applies the gate to a capture track created by a new call
//   (reconnect / rotation) without an earcon: the gate's state did not change.

import Foundation

@MainActor
final class MicGate {
    private let track: CaptureTrackControl
    private let earcons: EarconPlaying
    private(set) var isOpen = false
    /// Last open/close reason (logs, Live Activity).
    private(set) var lastReason: MicReason?
    /// Called after every successful open/close (state machine, Live Activity, logs).
    var onChange: ((_ open: Bool, _ reason: MicReason) -> Void)?

    init(track: CaptureTrackControl, earcons: EarconPlaying) {
        self.track = track
        self.earcons = earcons
    }

    /// T1: only deliberate user acts open the mic. Returns true when the gate is open afterwards.
    @discardableResult
    func open(_ reason: MicReason) -> Bool {
        guard reason == .userTalk else { return isOpen }
        guard !isOpen else { return true }
        track.setCaptureEnabled(true)
        isOpen = true
        lastReason = reason
        earcons.play(.micOpen)
        onChange?(true, reason)
        return true
    }

    func close(_ reason: MicReason) {
        guard isOpen else { return }
        track.setCaptureEnabled(false)
        isOpen = false
        lastReason = reason
        if reason == .micLost { earcons.playFaultClose() } else { earcons.play(.micClose) }
        onChange?(false, reason)
    }

    /// Pushes the gate's current state to the capture track again (a new call created a new
    /// track). No earcon and no `onChange`: nothing the wearer chose has changed.
    func syncTrack() {
        if track.captureEnabled != isOpen { track.setCaptureEnabled(isOpen) }
    }
}
