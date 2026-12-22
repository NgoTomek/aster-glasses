// Spec-driven tests for earcon synthesis (P4, LENS_EXPERIENCE.md §7) and the setup
// checklist (P5, §11.2). Owner: P6.
//
// These check generated samples and pure row logic only. Whether an earcon is audible on
// HFP or A2DP, or clipped by a route switch, is hardware test H7; nothing here proves it.

import AVFoundation
import XCTest

final class SpecEarconSynthesisTests: XCTestCase {
    private func samples(_ e: Earcon, rate: Double = 16_000, channels: AVAudioChannelCount = 1,
                         leadIn: Double = 0) throws -> (buffer: AVAudioPCMBuffer, mono: [Float]) {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
        let buffer = try XCTUnwrap(renderEarcon(e, format: format, leadIn: leadIn))
        let mono = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        return (buffer, mono)
    }

    func testSpecTimings() {
        XCTAssertEqual(Earcon.micOpen.tones.map(\.onset), [0, 0.13])
        XCTAssertEqual(Earcon.micOpen.tones.map(\.duration), [0.09, 0.09])
        XCTAssertEqual(Earcon.ack.tones.map(\.duration), [0.06])
        XCTAssertEqual(Earcon.result.tones.map(\.duration), [0.11, 0.11])
        XCTAssertEqual(Earcon.problem.tones.map(\.onset), [0, 0.18])
        XCTAssertEqual(Earcon.problem.tones.map(\.duration), [0.14, 0.14])
        XCTAssertEqual(Earcon.micOpen.duration, 0.22, accuracy: 1e-9)
        XCTAssertEqual(Earcon.problem.duration, 0.32, accuracy: 1e-9)
    }

    func testOnlyProblemHasTheReedyHarmonic() {
        XCTAssertTrue(Earcon.problem.tones.allSatisfy { $0.harmonic3 == 0.25 })
        for e in Earcon.allCases where e != .problem {
            XCTAssertTrue(e.tones.allSatisfy { $0.harmonic3 == 0 }, "\(e)")
        }
    }

    func testMicOpenAndCloseAreMirrorContours() {
        XCTAssertEqual(Earcon.micOpen.tones.map(\.hz), Earcon.micClose.tones.map(\.hz).reversed())
        XCTAssertTrue(Earcon.micOpen.isPrivacyIndicator && Earcon.micClose.isPrivacyIndicator)
        XCTAssertFalse(Earcon.ack.isPrivacyIndicator || Earcon.result.isPrivacyIndicator || Earcon.problem.isPrivacyIndicator)
    }

    func testPeaksStayUnderTheirGain() throws {
        for e in Earcon.allCases {
            let mono = try samples(e).mono
            let peak = mono.map(abs).max() ?? 0
            XCTAssertLessThanOrEqual(peak, e.peak + 1e-4, "\(e)")
            XCTAssertGreaterThan(peak, e.peak * 0.5, "\(e) must not be near-silent")
        }
    }

    func testLengthIncludesLeadInAndTail() throws {
        let rendered = try samples(.micOpen, rate: 48_000, leadIn: 0.08)
        let expected = (0.08 + Earcon.micOpen.duration) * 48_000
        XCTAssertGreaterThanOrEqual(Double(rendered.buffer.frameLength), expected)
        XCTAssertLessThan(Double(rendered.buffer.frameLength), expected + 0.05 * 48_000)
        XCTAssertEqual(rendered.mono.prefix(Int(0.079 * 48_000)).map(abs).max() ?? 1, 0, "lead-in is silent [HW H7]")
    }

    func testRendersIntoStereoAndOtherRates() throws {
        for rate in [8_000.0, 16_000, 24_000, 44_100, 48_000] {
            let r = try samples(.result, rate: rate, channels: 2)
            let right = Array(UnsafeBufferPointer(start: r.buffer.floatChannelData![1], count: Int(r.buffer.frameLength)))
            XCTAssertEqual(r.mono, right, "both channels carry the same tone at \(rate) Hz")
        }
    }

    func testNoClickAtTheStart() throws {
        // 5 ms attack: the first samples of each tone rise from zero.
        let mono = try samples(.micClose).mono
        XCTAssertLessThan(abs(mono[0]), 0.01)
        XCTAssertLessThan(abs(mono[1]), 0.02)
    }

    func testMostTurnsPlayNoneAndSoundsPolicy() {
        for e in Earcon.allCases { XCTAssertTrue(EarconPolicy.shouldPlay(e, sounds: .all, offConfirmed: false)) }
        XCTAssertTrue(EarconPolicy.shouldPlay(.micClose, sounds: .micOnly, offConfirmed: false))
        XCTAssertFalse(EarconPolicy.shouldPlay(.result, sounds: .micOnly, offConfirmed: false))
        XCTAssertFalse(EarconPolicy.shouldPlay(.problem, sounds: .off, offConfirmed: false))
        XCTAssertTrue(EarconPolicy.shouldPlay(.micClose, sounds: .off, offConfirmed: false), "T3 unless confirmed")
        XCTAssertFalse(EarconPolicy.shouldPlay(.micClose, sounds: .off, offConfirmed: true))
    }
}

final class SpecSetupChecklistTests: XCTestCase {
    private func statuses(_ e: SetupEvidence) -> [SetupStep: SetupRowStatus] {
        Dictionary(uniqueKeysWithValues: SetupChecklist.rows(e).map { ($0.0, $0.1) })
    }

    func testOrderMatchesTheSpecAndOneLiveRowPerTrack() {
        // Deviation (fix round 2026-10-01): pairing and the microphone are their own track, so
        // disconnected glasses never block voice setup or the daily re-pair. Otherwise one live row.
        let rows = SetupChecklist.rows(SetupEvidence())
        XCTAssertEqual(rows.map(\.0), SetupStep.allCases)
        XCTAssertEqual(rows.first?.1, .active)
        XCTAssertEqual(rows.filter { $0.1 == .active }.map(\.0), [.metaAIInstalled, .pairAster], "one live row per track")
        XCTAssertTrue(rows.dropFirst().filter { $0.0 != .pairAster }.allSatisfy { $0.1 == .pending })
        var e = SetupEvidence()
        e.paired = true
        e.micGranted = true
        e.cantDoAcknowledged = true
        // Voice settled: the glasses track's row and the first try (Test your voice) are live.
        XCTAssertEqual(SetupChecklist.rows(e).filter { $0.1 == .active }.map(\.0), [.metaAIInstalled, .testVoice])
    }

    func testRowsPassOnlyOnEvidence() {
        var e = SetupEvidence()
        e.metaAIInstalled = true
        e.glassesConnected = true
        e.registered = true
        e.paired = true
        e.micGranted = true
        let s = statuses(e)
        XCTAssertEqual(s[.metaAIInstalled].map(isPassed), true)
        XCTAssertEqual(s[.microphone].map(isPassed), true)
        XCTAssertEqual(s[.testLens], .active, "the lens test is live until the nonce click arrives")
    }

    func testLensTestPassesOnlyOnTheNonceClickAndIsSkippable() {
        var e = SetupEvidence()
        e.metaAIInstalled = true; e.glassesConnected = true; e.registered = true; e.paired = true; e.micGranted = true
        e.lensSkipped = true
        e.cantDoAcknowledged = true
        var s = statuses(e)
        XCTAssertEqual(s[.testLens], .skipped, "amber until it passes")
        XCTAssertEqual(s[.testVoice], .active, "voice is never blocked by the lens test")
        e.lensNonceConfirmed = true
        s = statuses(e)
        XCTAssertEqual(s[.testLens].map(isPassed), true)
    }

    func testCompatibilityTurnsTheGlassesRowRedWithTheExactFix() {
        var e = SetupEvidence()
        e.metaAIInstalled = true
        e.registered = true
        e.glassesConnected = true
        e.compatibilityFix = "Update your glasses in Meta AI"
        XCTAssertEqual(statuses(e)[.glassesConnected], .failed(fix: "Update your glasses in Meta AI"))
    }

    func testStoppingRowNeedsAMeasuredSilence() {
        var e = SetupEvidence()
        e.metaAIInstalled = true; e.glassesConnected = true; e.registered = true; e.paired = true; e.micGranted = true
        e.lensNonceConfirmed = true; e.voiceHeard = true; e.voiceLatencyMs = 900
        // The tries follow the voice track, which now ends with the rule 7 statement (fix round 2).
        e.cantDoAcknowledged = true
        XCTAssertEqual(statuses(e)[.testStopping], .active)
        e.stopSilenceMs = 120
        XCTAssertEqual(statuses(e)[.testStopping].map(isPassed), true)
    }

    func testOnlyTheLensAndNearbyRowsAreSkippable() {
        XCTAssertEqual(SetupStep.allCases.filter(\.skippable), [.testLens, .nearbyAnswers])
    }

    private func isPassed(_ status: SetupRowStatus) -> Bool {
        if case .passed = status { return true }
        return false
    }
}
