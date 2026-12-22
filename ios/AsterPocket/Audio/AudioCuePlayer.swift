// AudioCuePlayer: plays earcons through the same output path as model speech
// (LENS_EXPERIENCE.md §7 "Path"). Owner: P4.
//
// Mechanism: earcons are rendered in code (`renderEarcon`) directly at the running
// output rate of the speech path and queued on `EarconMixer.shared`; the app's WebRTC
// audio device (`SpeechPathAudioDevice`) mixes them into the very buffers that carry
// Aster's speech, before the output unit. So the echo canceller (VPIO) gets them as
// reference and they should not trigger a false barge-in [HW H6]. Never a separate
// AVAudioPlayer (PM 4). Rendering at the playout rate replaces a resampling step
// (`AVAudioConverter` is not needed when the tones are synthesised at that rate).
//
// Rules:
// - Sounds setting (§7): `EarconPolicy.shouldPlay`. Mic-open/close survive Off unless
//   the wearer confirmed it on the phone (T3).
// - After a barge-in (pinch Stop or voice) nothing plays except mic earcons, until Aster
//   is audible again or `bargeInHoldSeconds` pass (`EarconMixer.lastBargeInNs`, set and
//   cleared by RealtimeClient).
// - Level: about −6 dB under Aster's speech while it plays (`EarconLevel`) [HW H7].
//   `leadIn` 0 or 0.08 s if the HFP/A2DP switch clips onsets [HW H7].
// - No speech path running yet (cold Talk, D7): the earcon waits for the device. A
//   mic-open waits up to `privacyWaitSeconds`, so it sounds when the mic is really open;
//   others wait `otherWaitSeconds`. If the path never starts it is logged as not played.
// - Fault close: mic-close, then problem starting 150 ms after mic-close ends
//   (sample-accurate offset in the mixer).
// - s1025 r3 (T3): never on the phone's own receiver or speaker (`EarconPolicy.mayMix`), mic-open and mic-close
//   included: they are the glasses' privacy signal, and the phone is not the glasses. 24-25 Oct: 4 of 4 route-loss
//   closes played mic-close there, after the glasses' HFP dropped (e9c3258 muted only Aster's speech). The live output
//   (`outputTypes`) is read at `play`, again right before the mixer takes an earcon (the route can change while one
//   waits), and on every pump pass while one is in the mixer: once it is the phone's, what the mixer holds is dropped
//   (`EarconMixer.dropAll`). Logged `earcon {played: false, reason: phone_speaker}`. The Diagnostics self-test
//   (unchecked) is left as it was.
//
// Log: `earcon_queued {name, delay_ms, rate, waited_ms}`, then
// `earcon {name, played, route, reason?, start_ns?, queue_to_start_ms?}` where
// `played` means "mixed into the speech playout", not "heard" (nothing proves audibility
// until H7). Nothing here is hardware-verified.
//
// Patch M2 K7 (audit C4; fac0e3b5 t=494.7 / 499.1): a mic-close and a mic-open queued together on an
// interruption resume played at the same instant (a double chirp). A mic-open asked for while a
// mic-close is still unplayed in the queue removes it and is not played either (`earcon_collapsed`);
// with the speech path running a mic-close waits `EarconPairCollapse.window` (300 ms) first so the
// pair can meet. Earcons queued behind a held mic-close wait with it (order and offsets kept).

import AVFoundation
import Foundation

@MainActor
final class AudioCuePlayer: EarconPlaying {
    /// Sounds setting (§7) and whether "Off" was confirmed on the phone.
    var sounds: SoundsMode = .all
    var soundsOffConfirmed = false
    /// Subtle (default, −6 dB and 60 % length) or Standard (§7) (docs/DISCRETION_SPEC.md §4).
    var style: EarconStyle = .subtle
    /// 0 or 0.08 s if the HFP/A2DP switch clips onsets [HW H7].
    var leadIn: Double = 0
    /// Set by the conversation while a barge-in is in progress (suppresses everything
    /// but mic earcons). The mixer's barge-in marker applies as well.
    var suppressAfterBargeIn = false
    /// Longest wait for a running speech path before a mic earcon is given up (D7). [HW H10]
    var privacyWaitSeconds: Double = 6
    /// Longest wait for other earcons (a late ack or chime is worse than none).
    var otherWaitSeconds: Double = 1.5
    /// s1025 r3 (T3): the live output's port types (AVAudioSession's current route; hosted tests stand in for it).
    var outputTypes: () -> [String] = { AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue) }

    let mixer: EarconMixer
    private let log: ProbeLog

    private struct Pending {
        let earcon: Earcon
        let delay: Double
        let requestedNs: UInt64
        let deadlineNs: UInt64
        /// False for the self-test (skips the barge-in rule).
        let checked: Bool
    }

    private struct Outstanding {
        let earcon: Earcon
        let queuedNs: UInt64
        let route: String
        let checked: Bool
    }

    private var pending: [Pending] = []
    private var outstanding: [Int: Outstanding] = [:]
    private var cache: [String: [Float]] = [:]
    private var pump: Task<Void, Never>?

    init(log: ProbeLog = .shared, mixer: EarconMixer = .shared) {
        self.log = log
        self.mixer = mixer
    }

    // MARK: EarconPlaying

    func play(_ earcon: Earcon) {
        play(earcon, delaySeconds: 0)
    }

    func playFaultClose() {
        play(.micClose)
        play(.problem, delaySeconds: Earcon.micClose.duration(style) + 0.15)
    }

    // MARK: Status

    /// True when nothing is waiting or still being mixed.
    var isIdle: Bool { pending.isEmpty && outstanding.isEmpty }

    /// Waits until queued earcons have been mixed (or `timeout`). Call between the last
    /// `MicGate.close` and `RealtimeClient.close()` / `AudioRoute.deactivate()`, so the
    /// closing mic-close is not cut off by the audio shutting down (T3).
    func drained(timeout: Double = 0.8) async {
        let deadline = ProbeClock.monoNs() &+ UInt64(max(0, timeout) * 1_000_000_000)
        while !isIdle && ProbeClock.monoNs() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: Internals

    private func play(_ earcon: Earcon, delaySeconds: Double) {
        let now = ProbeClock.monoNs()
        guard EarconPolicy.shouldPlay(earcon, sounds: sounds, offConfirmed: soundsOffConfirmed) else {
            logNotPlayed(earcon, reason: "sounds_setting")
            return
        }
        if !earcon.isPrivacyIndicator && (suppressAfterBargeIn || bargeInInForce(now)) {
            logNotPlayed(earcon, reason: "after_barge_in")
            return
        }
        if earcon == .micOpen, collapsePendingMicClose(now: now) { return }
        // s1025 r3 (T3): never on the phone's own receiver or speaker; what the mixer holds goes too.
        let types = outputTypes()
        guard EarconPolicy.mayMix(earcon, outputTypes: types) else {
            dropMixedOnPhoneSpeaker(types)
            logNotPlayed(earcon, reason: "phone_speaker", types: types)
            return
        }
        let wait = earcon.isPrivacyIndicator ? privacyWaitSeconds : otherWaitSeconds
        enqueue(earcon, delaySeconds: delaySeconds, waitSeconds: wait, checked: true)
    }

    /// Patch M2 K7: a still-queued mic-close of < 300 ms ago and this mic-open cancel each other.
    private func collapsePendingMicClose(now: UInt64) -> Bool {
        guard let i = pending.lastIndex(where: { EarconPairCollapse.collapses(queued: $0.earcon, new: .micOpen) }) else {
            return false
        }
        let closed = pending.remove(at: i)
        log.log("earcon_collapsed", data: ["pair": "mic_close+mic_open",
                                           "gap_ms": .double(ProbeClock.ms(from: closed.requestedNs, to: now))])
        return true
    }

    private func enqueue(_ earcon: Earcon, delaySeconds: Double, waitSeconds: Double, checked: Bool) {
        let now = ProbeClock.monoNs()
        pending.append(Pending(earcon: earcon, delay: max(0, delaySeconds), requestedNs: now,
                               deadlineNs: now &+ UInt64(max(0, waitSeconds) * 1_000_000_000), checked: checked))
        flushPending()
        ensurePump()
    }

    /// Diagnostics self-test (§11.6; P5 button): queues all 5 earcons `spacing` apart on the
    /// speech path, regardless of the Sounds setting and the barge-in rule. Needs a live
    /// session (the speech path runs only then). Each one is logged as `earcon`, so the
    /// probe log shows whether it was mixed into the speech playout; whether it was
    /// audible on the glasses is the wearer's answer (H7).
    func playSelfTest(spacing: Double = 0.6) {
        log.log("earcon_self_test", data: ["count": .int(Earcon.allCases.count), "rate": .double(mixer.outputRate),
                                           "route": .string(Self.routeName(outputTypes()))])
        for (i, e) in Earcon.allCases.enumerated() {
            enqueue(e, delaySeconds: Double(i) * spacing, waitSeconds: 2, checked: false)
        }
    }

    /// Queues every pending earcon the running speech path can take now; expires the rest.
    private func flushPending() {
        guard !pending.isEmpty else { return }
        let now = ProbeClock.monoNs()
        let rate = mixer.outputRate
        var keep: [Pending] = []
        var holding = false
        var types: [String]?   // the live output, read right before this flush's first enqueue
        for p in pending {
            // Patch M2 K7: a young mic-close waits (a mic-open may still cancel it); everything
            // queued after it waits too, so the order is kept.
            if holding || (p.checked && EarconPairCollapse.holdRemaining(
                p.earcon, age: ProbeClock.ms(from: p.requestedNs, to: now) / 1000) > 0) {
                holding = true
                keep.append(p)
                continue
            }
            if p.checked && !p.earcon.isPrivacyIndicator && (suppressAfterBargeIn || bargeInInForce(now)) {
                logNotPlayed(p.earcon, reason: "after_barge_in")
                continue
            }
            guard rate > 0 else {
                if now >= p.deadlineNs { logNotPlayed(p.earcon, reason: "no_speech_path") } else { keep.append(p) }
                continue
            }
            guard let samples = samples(for: p.earcon, rate: rate) else {
                logNotPlayed(p.earcon, reason: "render_failed")
                continue
            }
            // s1025 r3 (T3): the route can change while an earcon waits: checked again right before the mixer takes it.
            let live = types ?? outputTypes()
            types = live
            guard EarconPolicy.mayMix(p.earcon, outputTypes: live, checked: p.checked) else {
                dropMixedOnPhoneSpeaker(live)
                logNotPlayed(p.earcon, reason: "phone_speaker", types: live)
                continue
            }
            // Earcons asked for together (fault close) are queued in the same flush, so the
            // offset is kept even when both waited for the speech path.
            let delayFrames = Int(p.delay * rate)
            guard let token = mixer.enqueue(samples, sampleRate: rate, earcon: p.earcon, delayFrames: delayFrames) else {
                if now >= p.deadlineNs { logNotPlayed(p.earcon, reason: "mixer_full") } else { keep.append(p) }
                continue
            }
            let route = Self.routeName(live)
            outstanding[token] = Outstanding(earcon: p.earcon, queuedNs: now, route: route, checked: p.checked)
            log.log("earcon_queued", data: ["name": .string(p.earcon.rawValue), "token": .int(token),
                                            "delay_ms": .double(Double(delayFrames) / rate * 1000),
                                            "rate": .double(rate), "route": .string(route),
                                            "waited_ms": .double(ProbeClock.ms(from: p.requestedNs, to: now))])
        }
        pending = keep
    }

    private func collectCompleted() {
        for c in mixer.drainCompleted() {
            guard let o = outstanding.removeValue(forKey: c.token) else { continue }
            let played = !c.dropped && c.startNs > 0
            var data: [String: JSONValue] = ["name": .string(c.earcon.rawValue), "played": .bool(played),
                                             "route": .string(o.route)]
            if played {
                data["start_ns"] = .int(Int(clamping: c.startNs))
                data["queue_to_start_ms"] = .double(ProbeClock.ms(from: o.queuedNs, to: c.startNs))
                data["duration_ms"] = .double(ProbeClock.ms(from: c.startNs, to: c.endNs))
            } else {
                data["reason"] = .string(c.startNs > 0 ? "cut" : "dropped")
            }
            log.log("earcon", data: data)
        }
    }

    private func ensurePump() {
        guard pump == nil else { return }
        pump = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 25_000_000)
                guard let self else { return }
                self.checkMixedRoute()   // s1025 r3 (T3): the output may have become the phone's since
                self.flushPending()
                self.collectCompleted()
                // A queued earcon whose device stopped is reported by the mixer as dropped;
                // anything still unreported 3 s after its expected end is given up.
                self.expireStale()
                if self.isIdle { self.pump = nil; return }
            }
        }
    }

    private func expireStale() {
        let now = ProbeClock.monoNs()
        for (token, o) in outstanding where now > o.queuedNs &+ UInt64((o.earcon.duration(style) + 3.6) * 1_000_000_000) {
            outstanding.removeValue(forKey: token)
            log.log("earcon", data: ["name": .string(o.earcon.rawValue), "played": false,
                                     "route": .string(o.route), "reason": "no_completion"])
        }
    }

    /// A barge-in suppresses non-mic earcons until Aster's audio is audible again (the
    /// client clears the marker on the playout edge), for at most `bargeInHoldSeconds`.
    var bargeInHoldSeconds: Double = 10

    private func bargeInInForce(_ now: UInt64) -> Bool {
        let b = mixer.lastBargeInNs
        return b > 0 && now < b &+ UInt64(max(0, bargeInHoldSeconds) * 1_000_000_000)
    }

    private func samples(for earcon: Earcon, rate: Double) -> [Float]? {
        let key = "\(earcon.rawValue)@\(Int(rate))+\(Int(leadIn * 1000))/\(style.rawValue)"
        if let hit = cache[key] { return hit }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let buffer = renderEarcon(earcon, format: format, leadIn: leadIn, style: style),
              let channel = buffer.floatChannelData?[0] else { return nil }
        let out = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        cache[key] = out
        return out
    }

    private func logNotPlayed(_ earcon: Earcon, reason: String, types: [String]? = nil) {
        log.log("earcon", data: ["name": .string(earcon.rawValue), "played": false,
                                 "route": .string(Self.routeName(types ?? outputTypes())), "reason": .string(reason)])
    }

    /// Output port types of a route, for the log (e.g. "BluetoothHFP").
    private static func routeName(_ types: [String]) -> String {
        types.isEmpty ? "none" : types.joined(separator: "+")
    }

    // MARK: s1025 r3 (T3): never on the phone's own receiver or speaker

    /// Every pump pass while an earcon the conversation asked for is in the mixer: the output may have become the
    /// phone's since it was queued.
    private func checkMixedRoute() {
        guard outstanding.values.contains(where: \.checked) else { return }
        let types = outputTypes()
        if outstanding.values.contains(where: { $0.checked && !EarconPolicy.mayMix($0.earcon, outputTypes: types) }) {
            dropMixedOnPhoneSpeaker(types)
        }
    }

    /// The output is the phone's own receiver or speaker: what the mixer holds is dropped there at once
    /// (`EarconMixer.dropAll`, privacy indicators included), each logged as not played. Only while an earcon the
    /// conversation asked for is in it (a Diagnostics self-test alone is left as it was; one queued beside goes too).
    private func dropMixedOnPhoneSpeaker(_ types: [String]) {
        guard outstanding.values.contains(where: \.checked) else { return }
        for token in mixer.dropAll() {
            guard let o = outstanding.removeValue(forKey: token) else { continue }
            log.log("earcon", data: ["name": .string(o.earcon.rawValue), "played": false,
                                     "route": .string(Self.routeName(types)), "reason": "phone_speaker"])
        }
    }
}
