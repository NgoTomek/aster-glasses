// Earcons synthesised in code (LENS_EXPERIENCE.md §7; `Earcon` / `renderEarcon` from
// design/typecheck-final/AsterLens.swift). Owner: P4.
//
// PURE FILE (Foundation + AVFoundation only; compiled into AsterPocketTests).
// Fundamentals 415-1000 Hz sit inside the HFP 8 kHz band. Gains and the 80 ms
// lead-in are provisional [HW H7]; audibility on HFP/A2DP is not measured.

import AVFoundation
import Foundation

struct Tone: Equatable, Sendable {
    let hz: Double
    let onset: Double      // s from earcon start
    let duration: Double   // s
    let harmonic3: Double  // 0 = pure sine; > 0 adds a 3rd harmonic ("problem" timbre)
}

enum Earcon: String, CaseIterable, Sendable {
    case micOpen, micClose, ack, result, problem

    var tones: [Tone] {
        switch self {
        case .micOpen: return [Tone(hz: 587, onset: 0, duration: 0.09, harmonic3: 0),
                               Tone(hz: 880, onset: 0.13, duration: 0.09, harmonic3: 0)]
        case .micClose: return [Tone(hz: 880, onset: 0, duration: 0.09, harmonic3: 0),
                                Tone(hz: 587, onset: 0.13, duration: 0.09, harmonic3: 0)]
        case .ack: return [Tone(hz: 1000, onset: 0, duration: 0.06, harmonic3: 0)]
        case .result: return [Tone(hz: 660, onset: 0, duration: 0.11, harmonic3: 0),
                              Tone(hz: 880, onset: 0.13, duration: 0.11, harmonic3: 0)]
        case .problem: return [Tone(hz: 523, onset: 0, duration: 0.14, harmonic3: 0.25),
                               Tone(hz: 415, onset: 0.18, duration: 0.14, harmonic3: 0.25)]
        }
    }

    /// Peak linear gain before the speech-relative trim (about −6 dB under speech) [HW H7].
    var peak: Float { self == .ack ? 0.25 : 0.35 }

    /// Mic-open/close are the privacy indicator (T3).
    var isPrivacyIndicator: Bool { self == .micOpen || self == .micClose }

    /// Total length in seconds (without lead-in).
    var duration: Double { tones.map { $0.onset + $0.duration }.max() ?? 0 }

    // MARK: Style (docs/DISCRETION_SPEC.md §4)

    /// Subtle: every onset and duration at 60 %, so contour and rhythm (how the five are told
    /// apart) are kept. [HW H7]
    static let subtleTimeScale = 0.6
    /// Subtle: −6 dB under the §7 peak. [HW H7]
    static let subtleGain: Float = 0.5

    func tones(_ style: EarconStyle) -> [Tone] {
        guard style == .subtle else { return tones }
        let k = Self.subtleTimeScale
        return tones.map { Tone(hz: $0.hz, onset: $0.onset * k, duration: $0.duration * k, harmonic3: $0.harmonic3) }
    }

    func peak(_ style: EarconStyle) -> Float { style == .subtle ? peak * Self.subtleGain : peak }

    func duration(_ style: EarconStyle) -> Double { tones(style).map { $0.onset + $0.duration }.max() ?? 0 }
}

enum EarconPolicy {
    /// Sounds: All / Mic only / Off (§7). Off keeps mic earcons unless confirmed on the phone.
    static func shouldPlay(_ e: Earcon, sounds: SoundsMode, offConfirmed: Bool) -> Bool {
        switch sounds {
        case .all: return true
        case .micOnly: return e.isPrivacyIndicator
        case .off: return e.isPrivacyIndicator && !offConfirmed
        }
    }

    /// s1025 r3 (T3): no earcon is mixed while the live output is the phone's own receiver or speaker
    /// (`GlassesOnlyRoute.phoneSpeaker`), mic-open and mic-close included: they are the glasses' privacy signal, and the
    /// phone is not the glasses (e9c3258 muted only Aster's speech there). 24-25 Oct: 4 of 4 route-loss closes played
    /// mic-close on the phone. `checked` false is the Diagnostics self-test, left as it was (it skips the Sounds setting
    /// and the barge-in rule too).
    static func mayMix(_ e: Earcon, outputTypes: [String], checked: Bool = true) -> Bool {
        !checked || !GlassesOnlyRoute.phoneSpeaker(outputTypes: outputTypes)
    }
}

/// Renders an earcon into a PCM buffer of `format` (any sample rate / channel count).
/// 5 ms linear attack, exponential decay to −40 dB at each tone's end: no clicks.
func renderEarcon(_ e: Earcon, format: AVAudioFormat, leadIn: Double = 0, style: EarconStyle = .standard) -> AVAudioPCMBuffer? {
    let sr = format.sampleRate
    let peak = e.peak(style)
    let frames = AVAudioFrameCount((leadIn + e.duration(style) + 0.02) * sr)
    guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
          let ch = buf.floatChannelData else { return nil }
    buf.frameLength = frames
    let channels = Int(format.channelCount)
    for c in 0..<channels { for i in 0..<Int(frames) { ch[c][i] = 0 } }
    for t in e.tones(style) {
        let start = Int((leadIn + t.onset) * sr), n = Int(t.duration * sr)
        let attack = Int(0.005 * sr)
        for i in 0..<n where start + i < Int(frames) {
            let time = Double(i) / sr
            let env = i < attack ? Double(i) / Double(attack)
                : exp(-4.6 * Double(i - attack) / Double(max(1, n - attack)))
            var s = sin(2 * .pi * t.hz * time)
            if t.harmonic3 > 0 { s = (s + t.harmonic3 * sin(2 * .pi * 3 * t.hz * time)) / (1 + t.harmonic3) }
            let v = Float(s * env) * peak
            for c in 0..<channels { ch[c][start + i] += v }
        }
    }
    return buf
}
