// Interface smoke tests for the shared experience contract. Owner: P6.
//
// This bundle is HOSTLESS: it compiles the pure-logic sources directly (Shared/, Lens/,
// */Logic/) and imports no app module, DAT, WebRTC, SwiftUI or UIKit. Tests here pass
// only on observed values, never on "dispatched" (PM 28). Hardware behaviour is out of
// scope: nothing in this bundle proves anything about the glasses.

import AVFoundation
import XCTest

final class InterfaceSmokeTests: XCTestCase {
    func testFounderDefaultMicWindowIsUntilIPause() {
        let settings = ExperienceSettings()
        XCTAssertEqual(settings.micWindow, .untilPause)
        XCTAssertNil(settings.micWindow.seconds)
        XCTAssertEqual(MicWindow.allCases.compactMap(\.seconds), [30, 60, 120, 600])
    }

    func testSettingsDecodeToleratesMissingKeys() throws {
        let decoded = try JSONDecoder().decode(ExperienceSettings.self, from: Data(#"{"strictMode":true}"#.utf8))
        XCTAssertTrue(decoded.strictMode)
        XCTAssertEqual(decoded.micWindow, .untilPause)
        XCTAssertEqual(decoded.warmTime, .m5, "Foundation patch F2-4")
    }

    func testEarconTonesMatchSpecTable() {
        XCTAssertEqual(Earcon.micOpen.tones.map(\.hz), [587, 880])
        XCTAssertEqual(Earcon.micClose.tones.map(\.hz), [880, 587])
        XCTAssertEqual(Earcon.result.tones.map(\.hz), [660, 880])
        XCTAssertEqual(Earcon.problem.tones.map(\.hz), [523, 415])
        XCTAssertEqual(Earcon.ack.peak, 0.25)
        for e in Earcon.allCases {
            XCTAssertTrue(e.tones.allSatisfy { (300...3400).contains($0.hz) }, "\(e) must sit inside the HFP band")
        }
    }

    func testEarconRendersNonSilentBuffer() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(renderEarcon(.micOpen, format: format, leadIn: 0.08))
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        XCTAssertGreaterThan(samples.map(abs).max() ?? 0, 0.1)
        XCTAssertLessThanOrEqual(samples.map(abs).max() ?? 1, 0.35 + 1e-4)
        XCTAssertEqual(samples.prefix(1000).map(abs).max() ?? 1, 0, "80 ms lead-in must be silent")
    }

    func testSoundsOffKeepsMicEarconsUnlessConfirmed() {
        XCTAssertTrue(EarconPolicy.shouldPlay(.micOpen, sounds: .off, offConfirmed: false))
        XCTAssertFalse(EarconPolicy.shouldPlay(.micOpen, sounds: .off, offConfirmed: true))
        XCTAssertFalse(EarconPolicy.shouldPlay(.ack, sounds: .micOnly, offConfirmed: false))
    }

    @MainActor
    func testMicGateOpensOnlyOnUserTalk() {
        let track = FakeTrack()
        let cues = FakeCues()
        let gate = MicGate(track: track, earcons: cues)
        for reason in MicReason.allCases where reason != .userTalk {
            XCTAssertFalse(gate.open(reason), "T1: \(reason) must not open the mic")
        }
        XCTAssertFalse(track.captureEnabled)
        XCTAssertTrue(gate.open(.userTalk))
        XCTAssertTrue(track.captureEnabled)
        gate.close(.userPause)
        XCTAssertFalse(track.captureEnabled)
        XCTAssertEqual(cues.played, [.micOpen, .micClose], "T3: every open and close plays its earcon")
    }

    func testRetryBackoffCapsAtThreePerMinute() {
        var backoff = RetryBackoff()
        XCTAssertEqual(backoff.nextDelay(now: 0), 2)
        XCTAssertEqual(backoff.nextDelay(now: 2), 4)
        XCTAssertEqual(backoff.nextDelay(now: 6), 8)
        XCTAssertNil(backoff.nextDelay(now: 14))
        XCTAssertNotNil(backoff.nextDelay(now: 61))
    }

    func testToolResultWireShape() {
        let sent = LensToolResult(sent: true, cardId: "c_1", trimmed: ["lines[1]"], correctedHero: nil, reason: nil)
        XCTAssertEqual(sent.json["lens"], "sent")
        XCTAssertEqual(sent.json["corrected_hero"], .null)
        XCTAssertEqual(LensToolResult.notSent(.userHidLens).json["reason"], "user_hid_lens")
    }
}

@MainActor
private final class FakeTrack: CaptureTrackControl {
    private(set) var captureEnabled = false
    func setCaptureEnabled(_ enabled: Bool) { captureEnabled = enabled }
}

@MainActor
private final class FakeCues: EarconPlaying {
    private(set) var played: [Earcon] = []
    func play(_ earcon: Earcon) { played.append(earcon) }
    func playFaultClose() { played.append(.micClose); played.append(.problem) }
}
