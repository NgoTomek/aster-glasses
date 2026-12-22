import XCTest

/// Voice-call defaults chosen from voicebench 2026-10-01 (tools/voicebench/RESULTS.md, "After tuning").
/// The backend's tests/test_voice_session.py checks that RECOMMENDED_VOICE_MODEL / _VAD equal these.
final class VoiceDefaultsTests: XCTestCase {
    func testRecommendedModelIsMini() {
        XCTAssertEqual(RealtimeModelChoice.recommended, .mini)
        XCTAssertEqual(RealtimeModelChoice.recommended.wireValue, "mini")
    }

    /// Patch A2 (300 ms server VAD cuts long sentences): the default is semantic end-of-turn
    /// detection ("Patient"), provisional until the voicebench pause scenarios run. The deployed server
    /// refuses it with 400; the phone falls back to semanticHigh for free (VoiceCallFallback, A2VoiceTests).
    func testRecommendedVADIsSemanticAutoWithAnOldServerFallback() {
        XCTAssertEqual(VADPreset.recommended, .semanticAuto)
        XCTAssertEqual(VADPreset.recommended.wireValue, "semanticAuto")
        XCTAssertNotEqual(VADPreset.recommended, .server450)
        let detection = VADPreset.recommended.turnDetection()
        XCTAssertEqual(detection["type"], "semantic_vad")
        XCTAssertEqual(detection["eagerness"], "auto")
        XCTAssertEqual(detection["interrupt_response"], .bool(true))
        XCTAssertEqual(VADPreset.recommended.oldServerFallback, .semanticHigh)
        XCTAssertNil(VADPreset.server300.oldServerFallback)
    }

    func testFounderMicWindowOverrideIsUnchanged() {
        XCTAssertEqual(ExperienceSettings().micWindow, .untilPause)
    }
}
