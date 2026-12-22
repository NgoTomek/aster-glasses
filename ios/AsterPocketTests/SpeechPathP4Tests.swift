// P4 tests: speech-path logic (earcon mixer, playout evidence, pre-roll ring, watchdog,
// route quiet, duplex policy) and earcon rendering at HFP rates.
// Written from LENS_EXPERIENCE.md §4.1, §4.3, §7 and PM 3-6. Hardware-free: these check
// the arithmetic, not what the glasses play (H6/H7 decide that).

import AVFoundation
import XCTest

final class SpeechPathP4Tests: XCTestCase {

    // MARK: Earcon rendering at HFP rates (§7: 415-1000 Hz inside the 8 kHz band)

    func testEarconsRenderAtHFPRatesWithoutClipping() throws {
        for rate in [8_000.0, 16_000.0, 48_000.0] {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
            for e in Earcon.allCases {
                let buffer = try XCTUnwrap(renderEarcon(e, format: format, leadIn: 0))
                let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
                let peak = samples.map(abs).max() ?? 0
                XCTAssertGreaterThan(peak, 0.05, "\(e) silent at \(rate)")
                XCTAssertLessThanOrEqual(peak, e.peak + 0.001, "\(e) exceeds its peak at \(rate)")
                XCTAssertLessThan(e.tones.map(\.hz).max() ?? 0, rate / 2, "\(e) above Nyquist at \(rate)")
            }
        }
    }

    func testLeadInIsSilent() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(renderEarcon(.micOpen, format: format, leadIn: 0.08))
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        XCTAssertEqual(samples.prefix(Int(0.08 * 16_000)).map(abs).max() ?? 1, 0)
    }

    // MARK: Level (§7: about −6 dB under speech) [HW H7]

    func testEarconGainUnderSpeech() {
        XCTAssertEqual(EarconLevel.gain(earconPeak: 0.35, speechPeak: nil), 1)
        XCTAssertEqual(EarconLevel.gain(earconPeak: 0.35, speechPeak: 0.001), 1)
        // Loud speech: earcon peak = speech peak − 6 dB, capped at the rendered level.
        XCTAssertEqual(EarconLevel.gain(earconPeak: 0.35, speechPeak: 0.6), min(1, 0.6 * 0.501 / 0.35), accuracy: 1e-4)
        XCTAssertEqual(EarconLevel.gain(earconPeak: 0.35, speechPeak: 1.0), 1)
        // Quiet speech never pushes the earcon below the floor.
        XCTAssertEqual(EarconLevel.gain(earconPeak: 0.35, speechPeak: 0.05), EarconLevel.minimumGain)
    }

    // MARK: Mixer

    private func mix(_ m: EarconMixer, frames: Int, speech: Int16 = 0, now: UInt64 = 1_000) -> [Int16] {
        var out = [Int16](repeating: speech, count: frames)
        out.withUnsafeMutableBufferPointer { p in
            _ = m.mix(into: p.baseAddress!, frames: frames, channels: 1, speechPeak: nil, nowNs: now, cycleEndNs: now + 1)
        }
        return out
    }

    func testMixerRefusesWithoutRunningSpeechPath() {
        let m = EarconMixer()
        XCTAssertNil(m.enqueue([0.5], sampleRate: 16_000, earcon: .ack))
        m.setOutputRate(16_000)
        XCTAssertNil(m.enqueue([0.5], sampleRate: 48_000, earcon: .ack), "a buffer at another rate would play off-pitch")
        XCTAssertNotNil(m.enqueue([0.5], sampleRate: 16_000, earcon: .ack))
    }

    func testMixerAddsOnTopOfSpeechAndHonoursDelay() {
        let m = EarconMixer()
        m.setOutputRate(16_000)
        XCTAssertNotNil(m.enqueue([0.25, 0.25], sampleRate: 16_000, earcon: .ack, delayFrames: 3))
        let out = mix(m, frames: 6, speech: 100)
        XCTAssertEqual(Array(out[0..<3]), [100, 100, 100])
        XCTAssertEqual(Int(out[3]), 100 + Int(Float(0.25) * 32767), accuracy: 1)
        XCTAssertEqual(Int(out[4]), 100 + Int(Float(0.25) * 32767), accuracy: 1)
        XCTAssertEqual(out[5], 100)
        let done = m.drainCompleted()
        XCTAssertEqual(done.count, 1)
        XCTAssertEqual(done.first?.earcon, .ack)
        XCTAssertEqual(done.first?.dropped, false)
        XCTAssertEqual(m.pendingFrames, 0)
    }

    func testMixerContinuesAcrossCyclesAndClamps() {
        let m = EarconMixer()
        m.setOutputRate(8_000)
        XCTAssertNotNil(m.enqueue([1, 1, 1, 1], sampleRate: 8_000, earcon: .micOpen))
        let first = mix(m, frames: 2, speech: 30_000)
        XCTAssertEqual(first, [32_767, 32_767], "sum is clamped, never wraps")
        XCTAssertEqual(m.pendingFrames, 2)
        XCTAssertTrue(m.drainCompleted().isEmpty)
        _ = mix(m, frames: 2)
        XCTAssertEqual(m.drainCompleted().count, 1)
    }

    func testBargeInDropsAllButMicEarcons() {
        let m = EarconMixer()
        m.setOutputRate(16_000)
        let ack = m.enqueue([Float](repeating: 0.1, count: 100), sampleRate: 16_000, earcon: .ack)
        let close = m.enqueue([Float](repeating: 0.1, count: 100), sampleRate: 16_000, earcon: .micClose)
        m.noteBargeIn(nowNs: 5)
        XCTAssertEqual(m.lastBargeInNs, 5)
        m.dropNonPrivacy()
        _ = mix(m, frames: 200)
        let done = Dictionary(uniqueKeysWithValues: m.drainCompleted().map { ($0.token, $0) })
        XCTAssertEqual(done[ack!]?.dropped, true)
        XCTAssertEqual(done[close!]?.dropped, false, "mic-close is the privacy indicator (T3)")
        m.clearBargeIn()
        XCTAssertEqual(m.lastBargeInNs, 0)
    }

    func testRateChangeAndStopDropQueuedEarcons() {
        let m = EarconMixer()
        m.setOutputRate(16_000)
        _ = m.enqueue([0.1, 0.1], sampleRate: 16_000, earcon: .result)
        m.setOutputRate(8_000)
        XCTAssertEqual(m.drainCompleted().map(\.dropped), [true])
        _ = m.enqueue([0.1, 0.1], sampleRate: 8_000, earcon: .result)
        m.deviceStopped(nowNs: 9)
        XCTAssertEqual(m.outputRate, 0)
        XCTAssertEqual(m.drainCompleted().map(\.dropped), [true])
    }

    func testMixerHasBoundedSlots() {
        let m = EarconMixer()
        m.setOutputRate(16_000)
        for _ in 0..<EarconMixer.slotCount {
            XCTAssertNotNil(m.enqueue([0.1], sampleRate: 16_000, earcon: .ack))
        }
        XCTAssertNil(m.enqueue([0.1], sampleRate: 16_000, earcon: .ack))
    }

    // MARK: Playout evidence (SPEAKING from the player queue, PM 3)

    func testPlayoutActivityFromSamplesWithHangover() {
        var a = PlayoutActivity(audibleThreshold: 0.004, hangoverNs: 350_000_000)
        a.observe(peak: 0.001, startNs: 1_000_000_000, endNs: 1_020_000_000)
        XCTAssertFalse(a.isActive(at: 1_020_000_000), "comfort noise is not speech")
        a.observe(peak: 0.3, startNs: 1_020_000_000, endNs: 1_040_000_000)
        XCTAssertTrue(a.isActive(at: 1_040_000_000))
        XCTAssertEqual(a.runStartNs, 1_020_000_000, "first audible sample")
        XCTAssertEqual(a.drainedNs(at: 1_100_000_000), 0, "not drained inside the hangover")
        // A gap between words shorter than the hangover keeps the same run.
        a.observe(peak: 0.3, startNs: 1_300_000_000, endNs: 1_320_000_000)
        XCTAssertEqual(a.runStartNs, 1_020_000_000)
        XCTAssertFalse(a.isActive(at: 1_320_000_000 + 350_000_000))
        XCTAssertEqual(a.drainedNs(at: 2_000_000_000), 1_320_000_000)
        XCTAssertEqual(a.speechPeak(at: 2_000_000_000) ?? 0, 0.3, accuracy: 1e-6)
        XCTAssertNil(a.speechPeak(at: 9_000_000_000))
    }

    func testPlayoutResetEndsSpeakingAtOnce() {
        var a = PlayoutActivity()
        a.observe(peak: 0.5, startNs: 100, endNs: 200)
        XCTAssertTrue(a.isActive(at: 300))
        a.reset(at: 300)
        XCTAssertFalse(a.isActive(at: 300), "pinch Stop: SPEAKING ends without waiting for the hangover")
    }

    func testPCMPeak() {
        let s: [Int16] = [0, -32768, 100, 16_384]
        XCTAssertEqual(s.withUnsafeBufferPointer { PCMLevel.peak($0.baseAddress!, count: 4) }, 1)
        let q: [Int16] = [0, 3277]
        XCTAssertEqual(q.withUnsafeBufferPointer { PCMLevel.peak($0.baseAddress!, count: 2) }, 0.1, accuracy: 0.001)
    }

    // MARK: Pre-roll ring (D7, §4.3 "at most 5 s")

    func testCaptureRingKeepsNewestWithinLimit() {
        var ring = CaptureRing(capacity: 10)
        ring.limit = 4
        let input: [Int16] = [1, 2, 3, 4, 5, 6]
        input.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: 6) }
        XCTAssertEqual(ring.count, 4)
        XCTAssertEqual(ring.overflowed, 2)
        var out = [Int16](repeating: 0, count: 4)
        let n = out.withUnsafeMutableBufferPointer { ring.pop(into: $0.baseAddress!, max: 3) }
        XCTAssertEqual(n, 3)
        XCTAssertEqual(Array(out[0..<3]), [3, 4, 5], "oldest frames are discarded first, FIFO after")
        ring.clear()
        XCTAssertEqual(ring.count, 0)
    }

    func testPreRollCatchUpIsBounded() {
        XCTAssertEqual(PreRollPacing.framesToDeliver(backlog: 10_000, callbackFrames: 160), 320)
        XCTAssertEqual(PreRollPacing.framesToDeliver(backlog: 100, callbackFrames: 160), 100)
        XCTAssertEqual(PreRollPacing.maxSeconds, 5)
    }

    // MARK: Watchdog (PM 5: duration + 3 s)

    func testWatchdogFiresOnceWhenPlayoutOutlivesServer() {
        var w = PlaybackWatchdog(graceNs: 3_000)
        XCTAssertFalse(w.shouldFire(at: 10_000, playoutActive: true), "unarmed")
        w.serverAudioEnded(at: 1_000)
        XCTAssertFalse(w.shouldFire(at: 3_999, playoutActive: true))
        XCTAssertTrue(w.shouldFire(at: 4_000, playoutActive: true))
        XCTAssertFalse(w.shouldFire(at: 5_000, playoutActive: true), "fires once")
    }

    func testWatchdogDisarmsWhenPlayoutDrains() {
        var w = PlaybackWatchdog(graceNs: 3_000)
        w.serverAudioEnded(at: 1_000)
        XCTAssertFalse(w.shouldFire(at: 2_000, playoutActive: false))
        XCTAssertFalse(w.shouldFire(at: 9_000, playoutActive: true))
        w.serverAudioEnded(at: 10_000)
        w.serverAudioStarted()
        XCTAssertFalse(w.shouldFire(at: 20_000, playoutActive: true))
    }

    // MARK: Route quiet (PM 5: choose after 600 ms without changes)

    func testRouteQuietTracker() {
        var r = RouteQuietTracker()
        XCTAssertTrue(r.isQuiet(at: 5), "no change seen yet")
        r.noteChange(at: 1_000_000_000)
        XCTAssertFalse(r.isQuiet(at: 1_599_000_000))
        XCTAssertTrue(r.isQuiet(at: 1_600_000_000))
    }

    // MARK: Duplex (§4.1 `Pinch to stop`, G6)

    func testDuplexPolicy() {
        XCTAssertFalse(DuplexPolicy.isHalfDuplex(.glassesHFP, verdict: .untested))
        XCTAssertFalse(DuplexPolicy.isHalfDuplex(.phoneMicA2DP, verdict: .passed))
        XCTAssertTrue(DuplexPolicy.isHalfDuplex(.earbudsHFP, verdict: .failed))
        XCTAssertTrue(DuplexPolicy.isHalfDuplex(.glassesASRText, verdict: .passed), "C2 is half-duplex by design")
    }
}

// Patch M2 K6 (audit E2; FIX_PLAN M2-F.1): the background mic. Every `audio_device start_failed`
// in the 8 hardware boots was in the background, on a Talk after a pause; "I lost the mic." was
// spoken three times in 21 s (94d1acfc 22:18:02-22). Pure rules only [HW].
final class M2BackgroundMicTests: XCTestCase {
    func testTheBackgroundTransitionKeepsTheInput() {
        XCTAssertFalse(BackgroundMicPolicy.releaseInputWhenGateClosed(appState: "background", conversationLive: true))
        XCTAssertFalse(BackgroundMicPolicy.releaseInputWhenGateClosed(appState: "inactive", conversationLive: true),
                       "locking the phone passes through inactive: keep the input before iOS stops allowing a start")
        XCTAssertTrue(BackgroundMicPolicy.releaseInputWhenGateClosed(appState: "active", conversationLive: true),
                      "in front the input is released while paused (mic indicator off)")
        XCTAssertTrue(BackgroundMicPolicy.releaseInputWhenGateClosed(appState: "background", conversationLive: false),
                      "no conversation, nothing kept")
    }

    func testCaptureIsCheckedOnlyWhereItCanBe() {
        XCTAssertTrue(BackgroundMicPolicy.checksCapture(speechPathDevice: true, usesWebRTCMic: true, gateOpen: true))
        XCTAssertFalse(BackgroundMicPolicy.checksCapture(speechPathDevice: false, usesWebRTCMic: true, gateOpen: true),
                       "the stock WebRTC device gives no evidence")
        XCTAssertFalse(BackgroundMicPolicy.checksCapture(speechPathDevice: true, usesWebRTCMic: false, gateOpen: true), "C2")
        XCTAssertFalse(BackgroundMicPolicy.checksCapture(speechPathDevice: true, usesWebRTCMic: true, gateOpen: false))
        XCTAssertEqual(BackgroundMicPolicy.lensFact, "Mic needs the phone")
        for banned in ["VPIO", "HFP", "error", "'what'"] {
            XCTAssertFalse(BackgroundMicPolicy.phoneText.contains(banned))
        }
    }

    /// 94d1acfc: losses at 22:18:02, :12 and :22 (each after a Talk retry) are one episode: spoken once.
    func testMicLostIsSpokenOncePerEpisode() {
        var e = MicLostEpisode()
        XCTAssertTrue(e.noteLost(now: 1082))
        XCTAssertFalse(e.noteLost(now: 1092))
        XCTAssertFalse(e.noteLost(now: 1102))
        XCTAssertEqual(e.count, 3)
        XCTAssertTrue(e.noteLost(now: 1300), "a loss minutes later is a new episode")
        XCTAssertEqual(e.count, 1)
        e.reset()
        XCTAssertTrue(e.noteLost(now: 1301), "a new conversation starts fresh")
    }

    /// Patch M2 K5 (c0580d97 t=362-466: HFP route changes 0.1-1 s apart, the unit rebuilt each time).
    func testRouteRebuildsAreLimitedToOnePerTwoSeconds() {
        XCTAssertEqual(AudioRebuildDebounce.delay(lastRebuildAt: nil, now: 10), 0)
        XCTAssertEqual(AudioRebuildDebounce.delay(lastRebuildAt: 10, now: 10.4), 1.6, accuracy: 1e-9)
        XCTAssertEqual(AudioRebuildDebounce.delay(lastRebuildAt: 10, now: 12), 0)
        XCTAssertEqual(AudioRebuildDebounce.delay(lastRebuildAt: 10, now: 30), 0)
    }
}
