// s1025 quality (A1): the glasses' mic delivers digital silence.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). ConversationController fills `MicSilenceEvidence` from
// the speech-path device and acts on `MicSilenceWatch.silent` (ConversationController+Session.swift `micSilent`).
//
// 25 Oct, three launches in 12 minutes (98d5cf5d, 3f317295, 7f97f8c2): with another Bluetooth headset listed beside
// the glasses, every start of the glasses' voice-processing input took about 4 s (4029-4144 ms, against 150-300 ms in
// every good run) and the running unit then delivered digital zeros: WebRTC's input energy froze for 22, 191 and 358 s
// while frames kept arriving, so the frame clock said Listening and the lens re-sent Listening every 15 s. It cleared
// only when the glasses' Bluetooth cycled. A working mic in a quiet room is never digital zero for a second (its noise
// floor; the good runs' longest zero stretch with Aster quiet was 1.0 s), and its input starts in a few hundred ms. So
// the watch needs both: no non-zero sample for `silentFor` since the input started (or since the last sound), AND that
// input's start took `slowStartMs` or more. Then the lens and the voice say once that Aster cannot hear and to check
// other Bluetooth headsets (s1025 r2: or, with none listed, to fold and unfold the glasses). Each gate-open's counts
// go to the probe (`MicSilenceWindow`). Replayed on the logs (Quality25OctMicTests); nothing here is hardware-verified.

import Foundation

struct MicSilenceEvidence: Equatable, Sendable {
    /// The mic gate is open (Aster should be hearing the wearer).
    var gateOpen = false
    /// The speech-path device supplies sample evidence (false with the stock WebRTC device).
    var applies = false
    /// The current input is a Bluetooth headset port (the glasses' HFP mic).
    var bluetoothInput = false
    /// When the current unit with input reported started (monotonic seconds; nil = none).
    var inputStartedAt: Double?
    /// How long that start took (ms): the 25 Oct symptom was about 4 s.
    var lastInputStartMs: Double?
    /// The last captured mic frame (frames keep arriving while the mic is silent).
    var lastFrameAt: Double?
    /// The last captured buffer with any non-zero sample.
    var lastNonZeroAt: Double?
    /// When Aster was last audible (the echo canceller may zero the mic under Aster's own voice).
    var lastAudibleAt: Double?
    var asterSpeaking = false
    var now: Double = 0
}

enum MicSilenceWatch {
    /// No non-zero sample for this long: 4x the longest zero stretch of the good runs (1.0 s) [M].
    static let silentFor: Double = 4
    /// The input's start took at least this long: the 25 Oct starts took 4.0-4.1 s, every good run's under 0.7 s [M].
    static let slowStartMs: Double = 2000
    /// Aster's audio and this long after it never count as silence [M].
    static let audibleGrace: Double = 1.5
    /// Frames older than this: the frame clock's own Mic lost decides, not this watch.
    static let freshFrame: Double = 2

    static let lensFact = "Can't hear you"
    /// With another Bluetooth headset listed (the 25 Oct correlate, not proven causal).
    static let lensWayOut = "Check other Bluetooth headsets"
    static let spokenLine = "I can't hear you. Check for other Bluetooth headsets."
    /// s1025 r2 (item 6): with none listed, the fix that cleared it on 25 Oct (the glasses' Bluetooth cycling).
    static let foldWayOut = "Fold and unfold the glasses"
    static let spokenFoldLine = "I can't hear you. Fold and unfold the glasses."

    /// The phone's notice: names the other Bluetooth headsets the session lists (the phone is private; the logs only
    /// count them), and the fix that cleared it on 25 Oct (the glasses' Bluetooth cycling). s1025 r2 (item 6): with
    /// none listed, only that fix (never "Check other Bluetooth headsets" when there are none).
    static func phoneText(otherHeadsets: [String]) -> String {
        let names = Array(otherHeadsets.prefix(3))
        switch names.count {
        case 0: return "Aster can't hear the glasses mic. " + foldWayOut + "."
        case 1: return "Aster can't hear the glasses mic. Disconnect " + names[0] + ", or fold and unfold the glasses."
        default:
            let what = "Disconnect " + names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "")
            return "Aster can't hear the glasses mic. " + what + ", or fold and unfold the glasses."
        }
    }

    /// An audio input port as AVAudioSession lists it (name, port type raw value, uid).
    struct Input: Equatable, Sendable {
        let name: String
        let type: String
        let uid: String
    }

    /// The Bluetooth headset inputs other than the current one.
    static func otherHeadsets(_ inputs: [Input], currentUID: String?) -> [String] {
        inputs.filter { $0.type == "BluetoothHFP" && $0.uid != currentUID }.map(\.name)
    }

    /// The open mic on a Bluetooth input has delivered only zeros for `silentFor` since its slow start (or since the
    /// last non-zero sample, or Aster's last audio plus its grace), while frames keep arriving.
    static func silent(_ e: MicSilenceEvidence) -> Bool {
        guard let ms = e.lastInputStartMs, ms >= slowStartMs, let gap = zeroGap(e) else { return false }
        return gap >= silentFor
    }

    /// s1025 r2 (item 6): how long the open mic has delivered only zeros now (since its input started, its last
    /// non-zero sample, or Aster's audio plus its grace), when every condition of `silent` but the slow start holds;
    /// nil otherwise (mic closed, no sample evidence, not Bluetooth, Aster speaking, stale frames, no input start).
    static func zeroGap(_ e: MicSilenceEvidence) -> Double? {
        guard e.gateOpen, e.applies, e.bluetoothInput, !e.asterSpeaking, let started = e.inputStartedAt,
              let frame = e.lastFrameAt, e.now - frame <= freshFrame else { return nil }
        var since = started
        if let sound = e.lastNonZeroAt { since = max(since, sound) }
        if let audible = e.lastAudibleAt { since = max(since, audible + audibleGrace) }
        return max(0, e.now - since)
    }

    /// s1025 r2 (item 6): what the lens says to do: check the other headsets when one is listed, else fold and unfold
    /// the glasses (what cleared it on 25 Oct).
    static func wayOut(otherHeadsets: [String]) -> String { otherHeadsets.isEmpty ? foldWayOut : lensWayOut }

    /// s1025 r2 (item 6): the one spoken line, with the same way out.
    static func spokenLine(otherHeadsets: [String]) -> String { otherHeadsets.isEmpty ? spokenFoldLine : spokenLine }
}

/// s1025 r2 (item 6): one gate-open's counts for the probe (`mic_silence_window`, logged as the gate closes). The review:
/// a quiet working mic is kept safe only by the slow-start condition (the zero rule alone has about 2x margin at 1 s
/// resolution), so each window records its longest zero stretch, its input start, whether the watch would have fired
/// without the slow-start condition, and whether it fired. Counts and times only.
struct MicSilenceWindow: Equatable, Sendable {
    private(set) var longestZero: Double = 0
    private(set) var startMs: Double?
    private(set) var wouldFireWithoutSlowStart = false
    private(set) var fired = false
    private(set) var samples = 0

    init() {}

    mutating func observe(_ e: MicSilenceEvidence) {
        samples += 1
        if let ms = e.lastInputStartMs { startMs = ms }
        guard let gap = MicSilenceWatch.zeroGap(e) else { return }
        longestZero = max(longestZero, gap)
        if gap >= MicSilenceWatch.silentFor { wouldFireWithoutSlowStart = true }
        if MicSilenceWatch.silent(e) { fired = true }
    }
}
