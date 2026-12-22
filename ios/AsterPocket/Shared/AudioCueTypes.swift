// Seams between the mic gate (P3), the earcon player (P4) and the capture track (P4).
// Owner: coordinator (frozen). PURE FILE (Foundation only; compiled into AsterPocketTests).
// `Earcon` itself is defined in Audio/Logic/Earcons.swift (P4).

import Foundation

/// The only thing MicGate may do to the microphone (§10.1): enable or disable capture.
/// RealtimeClient conforms (P4); tests use a fake.
@MainActor
protocol CaptureTrackControl: AnyObject {
    /// True when the local capture track is enabled (frames may flow).
    var captureEnabled: Bool { get }
    /// Enable/disable the WebRTC capture track AND local capture (§10.1: not create_response:false).
    func setCaptureEnabled(_ enabled: Bool)
}

/// Plays earcons through the SAME output path as model speech (§7; never a separate
/// AVAudioPlayer) so the echo canceller has them as reference [HW H6].
@MainActor
protocol EarconPlaying: AnyObject {
    /// Plays `earcon` unless the Sounds policy suppresses it. Mic-open/close survive
    /// Sounds: Off unless the wearer confirmed on the phone (T3).
    func play(_ earcon: Earcon)
    /// Plays mic-close, then problem 150 ms later (fault close, §4.1).
    func playFaultClose()
    /// Waits until queued earcons have been mixed into the output (or `timeout` seconds pass).
    /// Called between the last `MicGate.close` and tearing the audio down, so the closing
    /// mic-close is not cut off (T3).
    func drained(timeout: Double) async
}

extension EarconPlaying {
    /// Default for players with no queue (tests, the silent fallback): nothing to wait for.
    func drained(timeout: Double) async {}
}

/// Evidence clocks for T2 / SPEAKING (§4.1): derived from frames and the player queue,
/// never from loudness or network events (PM 3, PM 6). RealtimeClient provides them (P4).
@MainActor
protocol AudioEvidence: AnyObject {
    /// ProbeClock.monoNs of the last captured mic frame handed to WebRTC (0 = none yet).
    var lastCaptureFrameMonoNs: UInt64 { get }
    /// True while the player queue has audible samples queued or playing.
    var playoutActive: Bool { get }
    /// ProbeClock.monoNs when the player queue last drained (end of Aster's speech).
    var lastPlayoutDrainedMonoNs: UInt64 { get }
}
