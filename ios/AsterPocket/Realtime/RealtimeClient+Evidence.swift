// RealtimeClient conformances for the mic gate and the evidence clocks
// (LENS_EXPERIENCE.md §4.1 T2, §10.1). Owner: P4.
//
// - `setCaptureEnabled` is the capture gate (MicGate is its only caller). Closing it
//   disables the WebRTC track AND, with the speech-path device, stops reading mic
//   samples and releases the input unit (§10.1 "stops local capture"). It does not
//   send `create_response:false`.
// - `lastCaptureFrameMonoNs` comes from mic frames actually rendered by the input unit
//   while the gate is open (speech-path device). With the `.stock` device it falls back
//   to the stats counter `totalSamplesDuration` growing (50 ms granularity, still not
//   loudness).
// - `playoutActive` / `lastPlayoutDrainedMonoNs` come from the samples handed to the
//   output unit (speech-path device), with a 350 ms hangover [HW H6]; never from
//   `output_audio_buffer.*` events (PM 3). `.stock` falls back to the inbound
//   `audioLevel` stat (coarser).
// Nothing here is hardware-verified.

import Foundation

extension RealtimeClient: CaptureTrackControl {
    var captureEnabled: Bool { effectiveCapture }

    func setCaptureEnabled(_ enabled: Bool) {
        setCaptureGate(enabled)
    }
}

extension RealtimeClient: AudioEvidence {
    /// Stock-device playout hangover (stats arrive every 50 ms). [HW H6]
    private static let stockHangoverNs: UInt64 = 400_000_000

    private var usesSpeechPath: Bool { speechPath != nil && factoryMode == .speechPath }

    var lastCaptureFrameMonoNs: UInt64 {
        #if DEBUG
        if let e = debugSpeechPathEvidenceForTests { return e.lastCaptureFrameNs }
        #endif
        if usesSpeechPath, let e = speechPath?.evidence() { return e.lastCaptureFrameNs }
        return stockEvidence.lastCaptureNs
    }

    var playoutActive: Bool {
        #if DEBUG
        if let forced = debugPlayoutActiveForTests { return forced }
        #endif
        let now = ProbeClock.monoNs()
        if usesSpeechPath, let e = speechPath?.evidence() { return e.running && e.playout.isActive(at: now) }
        let last = stockEvidence.lastAudibleNs
        return last > 0 && now < last &+ Self.stockHangoverNs
    }

    var lastPlayoutDrainedMonoNs: UInt64 {
        let now = ProbeClock.monoNs()
        if usesSpeechPath, let e = speechPath?.evidence() {
            let drained = e.playout.drainedNs(at: now)
            return drained > 0 ? drained : lastDrainNs
        }
        let last = stockEvidence.lastAudibleNs
        return (last > 0 && now >= last &+ Self.stockHangoverNs) ? last : lastDrainNs
    }

    /// Full speech-path snapshot for Diagnostics (nil with the stock device).
    var speechPathEvidence: SpeechPathEvidence? {
        #if DEBUG
        if let e = debugSpeechPathEvidenceForTests { return e }
        #endif
        return usesSpeechPath ? speechPath?.evidence() : nil
    }
}
