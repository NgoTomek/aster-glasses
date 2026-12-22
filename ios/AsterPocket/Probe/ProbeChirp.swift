// ProbeChirp: a short 1 kHz marker tone for acoustic clock alignment
// (PLAN.md §3a "Acoustic ground truth"). Owner: G5.
//
// The tone is played with AVAudioPlayer on whatever AVAudioSession route is
// currently active. This file never changes the session category, mode or
// preferred input, so pressing the button does not disturb the configuration
// under test. Where the tone is actually heard (glasses, phone speaker,
// earbuds) is an operator observation, not something this code can prove.
//
// Events:
// - "marker_chirp" {freq_hz, dur_ms, play_ok, play_called_ns, device_time_s,
//   session_category, outputs[]} at the moment play() was called.
// - "marker_chirp_end" {ok} when AVAudioPlayer reports completion.
// The recorder-side alignment: the onset of the tone in the external
// recording corresponds to roughly `play_called_ns` plus an unknown output
// latency (route-dependent; Bluetooth adds tens to hundreds of ms). The
// analyzer reports software and acoustic numbers separately for that reason.

import AVFoundation
import Foundation

@MainActor
final class ProbeChirp: NSObject, AVAudioPlayerDelegate {
    let frequencyHz: Double = 1000
    let durationMs: Double = 250
    let amplitude: Double = 0.6
    private let log: ProbeLog
    private var player: AVAudioPlayer?

    init(log: ProbeLog) {
        self.log = log
    }

    /// Plays the marker once and logs it. Returns whether play() accepted it.
    @discardableResult
    func play() -> Bool {
        let session = AVAudioSession.sharedInstance()
        var data: [String: JSONValue] = [
            "freq_hz": .double(frequencyHz),
            "dur_ms": .double(durationMs),
            "session_category": .string(session.category.rawValue),
            "outputs": .array(session.currentRoute.outputs.map {
                .object(["portType": .string($0.portType.rawValue), "portName": .string($0.portName)])
            }),
        ]
        do {
            let player = try AVAudioPlayer(data: Self.makeWAV(frequency: frequencyHz, durationMs: durationMs,
                                                              amplitude: amplitude, sampleRate: 48_000))
            player.delegate = self
            player.prepareToPlay()
            self.player = player
            let calledNs = ProbeClock.monoNs()
            let ok = player.play()
            data["play_ok"] = .bool(ok)
            data["play_called_ns"] = .int(Int(clamping: calledNs))
            data["device_time_s"] = .double(player.deviceCurrentTime)
            log.log("marker_chirp", data: data)
            return ok
        } catch {
            data["play_ok"] = .bool(false)
            data["error"] = .string(String(describing: error))
            log.log("marker_chirp", data: data)
            return false
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        log.log("marker_chirp_end", data: ["ok": .bool(flag)])
    }

    /// 16-bit mono PCM WAV with 5 ms raised-cosine fades (avoids clicks that
    /// would blur the onset in the recording).
    nonisolated static func makeWAV(frequency: Double, durationMs: Double, amplitude: Double,
                                    sampleRate: Int) -> Data {
        let count = Int(Double(sampleRate) * durationMs / 1000)
        let fade = max(1, sampleRate / 200)
        var pcm = Data(capacity: count * 2)
        for n in 0..<count {
            var gain = amplitude
            if n < fade { gain *= 0.5 - 0.5 * cos(Double.pi * Double(n) / Double(fade)) }
            if n >= count - fade { gain *= 0.5 - 0.5 * cos(Double.pi * Double(count - 1 - n) / Double(fade)) }
            let value = Int16(clamping: Int((sin(2 * Double.pi * frequency * Double(n) / Double(sampleRate)) * gain * 32767).rounded()))
            withUnsafeBytes(of: value.littleEndian) { pcm.append(contentsOf: $0) }
        }
        var wav = Data()
        func append32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func append16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); append32(UInt32(36 + pcm.count))
        wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8)); append32(16); append16(1); append16(1)
        append32(UInt32(sampleRate)); append32(UInt32(sampleRate * 2)); append16(2); append16(16)
        wav.append(contentsOf: Array("data".utf8)); append32(UInt32(pcm.count))
        wav.append(pcm)
        return wav
    }
}
