// s1025 r2 (item 6, A1): the silent-mic watch's per-gate-open counts, and the way out when no other headset is listed.
// The review: a quiet working mic is kept safe only by the slow-start condition (the zero rule alone has about 2x
// margin at 1 s resolution), so each gate-open now logs its longest zero gap, its input start and whether the watch
// would have fired without the slow-start condition; and "Check other Bluetooth headsets" was said even with none
// listed (folding the glasses is what cleared it on 25 Oct). Synthetic times only. Nothing here is hardware-verified.

import XCTest

final class Quality25OctR2MicTests: XCTestCase {
    private func evidence(now: Double, startedAt: Double = 0, startMs: Double = 300, nonZeroAt: Double? = nil,
                          asterSpeaking: Bool = false) -> MicSilenceEvidence {
        var e = MicSilenceEvidence()
        e.gateOpen = true
        e.applies = true
        e.bluetoothInput = true
        e.inputStartedAt = startedAt
        e.lastInputStartMs = startMs
        e.lastFrameAt = now - 0.02
        e.lastNonZeroAt = nonZeroAt
        e.asterSpeaking = asterSpeaking
        e.now = now
        return e
    }

    // MARK: The way out

    func testWithNoOtherHeadsetListedTheLinesSayFoldAndUnfold() {
        XCTAssertEqual(MicSilenceWatch.wayOut(otherHeadsets: []), "Fold and unfold the glasses")
        XCTAssertEqual(MicSilenceWatch.wayOut(otherHeadsets: ["Studio Headphones"]), MicSilenceWatch.lensWayOut)
        XCTAssertLessThanOrEqual(MicSilenceWatch.wayOut(otherHeadsets: []).count, LensBudget.meta)
        XCTAssertEqual(MicSilenceWatch.spokenLine(otherHeadsets: []), "I can't hear you. Fold and unfold the glasses.")
        XCTAssertEqual(MicSilenceWatch.spokenLine(otherHeadsets: ["Studio Headphones"]), MicSilenceWatch.spokenLine)
        XCTAssertEqual(MicSilenceWatch.phoneText(otherHeadsets: []), "Aster can't hear the glasses mic. Fold and unfold the glasses.")
        XCTAssertFalse(MicSilenceWatch.phoneText(otherHeadsets: []).contains("Check other Bluetooth headsets"))
    }

    /// A mic fault owns the whole lens (over any card), so round 1's "Can't hear you" card never showed: the lens said
    /// "Mic stopped · Pinch to retry". The silent mic's fault frame now carries its own words, with Retry mic.
    func testTheSilentMicsFaultFrameSaysItsOwnWayOut() throws {
        var s = LensStateSnapshot()
        s.voice.voice = .paused(.micLost)
        s.availability = .available
        s.now = 100
        s.voice.micFault = LensMicFault(fact: MicSilenceWatch.lensFact, wayOut: MicSilenceWatch.wayOut(otherHeadsets: []))
        let silent = try XCTUnwrap(LensFrameDeriver.frame(for: s))
        guard case .problem(_, let fact, let wayOut)? = silent.content else { return XCTFail("a problem frame") }
        XCTAssertEqual(fact, "Can't hear you")
        XCTAssertEqual(wayOut, "Fold and unfold the glasses")
        XCTAssertEqual(silent.rail?.primary, .retryMic)
        XCTAssertEqual(silent.cls, .micTruth)
        s.voice.micFault = nil
        let stale = try XCTUnwrap(LensFrameDeriver.frame(for: s))
        guard case .problem(_, let staleFact, _)? = stale.content else { return XCTFail("a problem frame") }
        XCTAssertEqual(staleFact, "Mic stopped", "stale frames keep the generic fault")
    }

    // MARK: The per-gate-open counts

    /// A working mic in a quiet room: single short zero stretches between sounds, a fast start. The longest stretch is
    /// counted; the watch would not fire, with or without the slow-start condition.
    func testAWorkingQuietMicCountsItsLongestZeroStretch() {
        var w = MicSilenceWindow()
        w.observe(evidence(now: 0.5))
        w.observe(evidence(now: 1.0))
        w.observe(evidence(now: 1.6, nonZeroAt: 1.5))
        w.observe(evidence(now: 2.4, nonZeroAt: 1.5))
        XCTAssertEqual(w.longestZero, 1.0, accuracy: 0.001)
        XCTAssertEqual(w.startMs, 300)
        XCTAssertFalse(w.wouldFireWithoutSlowStart)
        XCTAssertFalse(w.fired)
        XCTAssertEqual(w.samples, 4)
    }

    /// Zeros for 4.5 s after a fast start: the slow-start condition is all that kept the watch quiet; the window says so.
    func testTheWindowSaysWhetherItWouldHaveFiredWithoutTheSlowStart() {
        var w = MicSilenceWindow()
        for k in 1...45 { w.observe(evidence(now: Double(k) * 0.1)) }
        XCTAssertEqual(w.longestZero, 4.5, accuracy: 0.001)
        XCTAssertTrue(w.wouldFireWithoutSlowStart)
        XCTAssertFalse(w.fired, "a 300 ms start: the watch itself never fires")
    }

    /// 25 Oct shape: a 4.1 s start, then zeros: the watch fires.
    func testTheSilentShapeFires() {
        var w = MicSilenceWindow()
        for k in 1...42 { w.observe(evidence(now: Double(k) * 0.1, startMs: 4_100)) }
        XCTAssertTrue(w.fired)
        XCTAssertTrue(w.wouldFireWithoutSlowStart)
        XCTAssertEqual(w.startMs, 4_100)
    }

    /// Aster's own audio (and its grace) never counts as a zero stretch, as for the watch.
    func testAstersAudioIsNeverCounted() {
        var w = MicSilenceWindow()
        for k in 1...50 { w.observe(evidence(now: Double(k) * 0.1, asterSpeaking: true)) }
        XCTAssertEqual(w.longestZero, 0)
        XCTAssertFalse(w.wouldFireWithoutSlowStart)
    }
}
