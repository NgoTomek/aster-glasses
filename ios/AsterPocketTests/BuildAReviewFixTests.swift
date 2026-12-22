// Build A review fixes (1 Oct, verified findings): the pure halves of each fix. Hostless; synthetic
// inputs only. Nothing here is a glasses, HFP or provider measurement.

import XCTest

final class BuildAReviewLensTests: XCTestCase {
    // MARK: Speaking release latch (raw playout still audible for a tick after Stop)

    func testReleaseStaysLatchedWhileTheSnapshotStillSaysSpeaking() {
        XCTAssertFalse(SpeakingReleaseLatch.shouldClear(pending: true, voice: .speaking, setAt: 10, now: 10.1),
                       "still Speaking one tick after Stop: keep the release for the real exit")
        XCTAssertFalse(SpeakingReleaseLatch.shouldClear(pending: true, voice: .speaking, setAt: 10, now: 10.2))
        XCTAssertTrue(SpeakingReleaseLatch.shouldClear(pending: true, voice: .listening, setAt: 10, now: 10.25),
                      "the first non-speaking snapshot carries the release and clears it")
        XCTAssertFalse(SpeakingReleaseLatch.shouldClear(pending: false, voice: .listening, setAt: nil, now: 11))
    }

    func testStaleLatchEnds() {
        XCTAssertTrue(SpeakingReleaseLatch.shouldClear(pending: true, voice: .speaking, setAt: 10,
                                                       now: 10 + SpeakingReleaseLatch.maxSeconds + 0.1),
                      "a new reply's later exit is not sent as a release")
    }

    /// The latched snapshot reaches the governor as `holdReleased`, so Speaking -> Listening goes at once
    /// instead of waiting for the 1.5 s rail hold.
    func testLatchedReleaseSendsTheExitAtOnce() {
        var gov = LensRepaintGovernor()
        let speaking = LensFrames.state(LensFrames.speakingRail, cls: .micTruth, lift: 0)
        let listening = LensFrames.listening()
        gov.noteSent(at: 0)
        if case .sendNow = gov.decide(next: listening, shown: speaking, inFlight: nil, waiting: nil, asterAudio: false,
                                      holdReleased: true, explicitResend: false, now: 0.4) {} else {
            XCTFail("a released Speaking exit is sent at once")
        }
    }

    // MARK: Pinch grace never across a memo frame

    func testStopOnTheNewRecFrameStopsTheMemo() {
        XCTAssertNil(PinchGrace.redirect(previous: LensFrames.listeningRail, current: LensFrames.recordingRail,
                                         tapped: .stop, sinceChange: 0.3), "Stop on REC is never Pause")
        XCTAssertNil(PinchGrace.redirect(previous: LensFrames.pausedRecordRail, current: LensFrames.recordingRail,
                                         tapped: .stop, sinceChange: 0.3), "Stop on REC is never Talk")
        XCTAssertNil(PinchGrace.redirect(previous: LensFrames.recordingRail, current: LensFrames.listeningRail,
                                         tapped: .pause, sinceChange: 0.3), "nor the other way round")
    }

    func testGraceStillAppliesBetweenVoiceRails() {
        XCTAssertEqual(PinchGrace.redirect(previous: LensFrames.listeningRail, current: LensFrames.speakingRail,
                                           tapped: .stop, sinceChange: 0.3), .pause)
        XCTAssertNil(PinchGrace.redirect(previous: LensFrames.listeningRail, current: LensFrames.speakingRail,
                                         tapped: .stop, sinceChange: LensTiming.pinchGrace + 0.01))
        XCTAssertNil(PinchGrace.redirect(previous: LensFrames.listeningRail, current: LensFrames.speakingRail,
                                         tapped: .hide, sinceChange: 0.1))
    }

    // MARK: REC during a reconnect

    func testReconnectWithAMemoKeepsRecAndStop() {
        var s = LensStateSnapshot()
        s.availability = .available
        s.now = 100
        s.voice.voice = .reconnecting(attempt: 2, of: 3)
        s.voice.memo = MemoLensState(since: 40)
        let f = LensFrameDeriver.frame(for: s)
        XCTAssertEqual(f?.rail?.word, .recording)
        XCTAssertEqual(f?.rail?.primary, .stop, "Stop routes to the memo")
        XCTAssertEqual(f?.note?.text, "\u{25CF} REC 1:00")
        XCTAssertEqual(f?.cls, .micTruth)
    }

    // MARK: No-card result: the banner ends at the answer's audio start

    func testDeferredWorkEndWaitsForSpeech() {
        let d = DeferredWorkEnd(taskId: "q1", now: 10)
        XCTAssertNil(d.outcome(currentTask: "q1", speaking: false, expectationEnded: false, now: 11),
                     "the banner stays through the create-to-audio gap")
        XCTAssertEqual(d.outcome(currentTask: "q1", speaking: true, expectationEnded: false, now: 11.5), .speakingStart)
        XCTAssertEqual(d.outcome(currentTask: "q1", speaking: false, expectationEnded: true, now: 11), .noCard,
                       "no audio / failed / cancelled")
        XCTAssertEqual(d.outcome(currentTask: "q1", speaking: false, expectationEnded: false, now: 13), .noCard, "3 s backstop")
        XCTAssertNil(d.outcome(currentTask: "r2", speaking: true, expectationEnded: false, now: 11), "another task's banner")
        XCTAssertEqual(DeferredWorkEnd.Outcome.speakingStart.rawValue, "speaking_start")
    }
}

@MainActor
final class BuildAReviewMemoTests: XCTestCase {
    // MARK: Glasses route and session facts

    func testRouteLossEndsTheGlassesFact() {
        XCTAssertTrue(MemoPolicy.glassesRouteHolds(currentIsC1: true, configuredIsC1: true, pausedForRouteLoss: false,
                                                   routeHolds: { true }))
        XCTAssertFalse(MemoPolicy.glassesRouteHolds(currentIsC1: true, configuredIsC1: true, pausedForRouteLoss: false,
                                                    routeHolds: { false }), "HFP input gone: fell back to the phone mic")
        var asked = false
        XCTAssertFalse(MemoPolicy.glassesRouteHolds(currentIsC1: true, configuredIsC1: true, pausedForRouteLoss: true,
                                                    routeHolds: { asked = true; return true }))
        XCTAssertFalse(asked, "paused for route loss answers without asking the audio session")
        XCTAssertFalse(MemoPolicy.glassesRouteHolds(currentIsC1: false, configuredIsC1: true, pausedForRouteLoss: false,
                                                    routeHolds: { true }))
        XCTAssertFalse(MemoPolicy.glassesRouteHolds(currentIsC1: true, configuredIsC1: false, pausedForRouteLoss: false,
                                                    routeHolds: { true }))
    }

    func testRouteLossRefusesAStart() {
        let glasses = MemoPolicy.glassesRouteHolds(currentIsC1: true, configuredIsC1: true, pausedForRouteLoss: true,
                                                   routeHolds: { true })
        XCTAssertEqual(MemoPolicy.startRefusal(enabled: true, phase: .idle, sessionLive: true, glassesHFP: glasses,
                                               speechPath: true, paired: true, vaultReady: true), .noGlassesRoute)
    }

    func testARotationKeepsTheMemoAlive() {
        XCTAssertTrue(MemoPolicy.sessionAlive(live: false, reconnecting: false, rotating: true))
        XCTAssertTrue(MemoPolicy.sessionAlive(live: true, reconnecting: false, rotating: false))
        XCTAssertTrue(MemoPolicy.sessionAlive(live: false, reconnecting: true, rotating: false))
        XCTAssertFalse(MemoPolicy.sessionAlive(live: false, reconnecting: false, rotating: false))
    }

    // MARK: A segment closed just before stop keeps its place

    private func session(_ t: FakeMemoTransport) -> MemoSession {
        let clock: () -> Double = { Date().timeIntervalSince1970 }
        let s = MemoSession(transport: t, createdAt: Date(), clock: clock, log: { _, _ in })
        s.retryDelaySeconds = 0
        return s
    }

    func testLateSegmentIsWaitedForAndKeepsItsOrder() async {
        let t = FakeMemoTransport()
        t.segmentTexts = [0: "first part", 1: "second part", 2: "last part"]
        let s = session(t)
        let sink = RecordingMemoSink()
        // The last segment (seq 2) is submitted before seq 1 reaches the main actor.
        s.submit(audio: Data([0]), contentType: "audio/mp4", seq: 0)
        s.submit(audio: Data([2]), contentType: "audio/mp4", seq: 2)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 100_000_000)
            s.submit(audio: Data([1]), contentType: "audio/mp4", seq: 1)
        }
        let outcome = await s.finish(durationSeconds: 150, levels: nil, timezone: "Europe/London", sink: sink,
                                     expectedSegments: 3)
        guard case .saved(let memo) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(memo.transcript, "first part second part last part")
    }

    func testASegmentThatNeverArrivesLeavesAGap() async {
        let t = FakeMemoTransport()
        t.segmentTexts = [0: "first part", 2: "last part"]
        let s = session(t)
        s.lateSegmentWaitSeconds = 0.2
        s.submit(audio: Data([0]), contentType: "audio/mp4", seq: 0)
        s.submit(audio: Data([2]), contentType: "audio/mp4", seq: 2)
        let outcome = await s.finish(durationSeconds: 150, levels: nil, timezone: "Europe/London", sink: RecordingMemoSink(),
                                     expectedSegments: 3)
        guard case .saved(let memo) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(memo.transcript.contains(MemoPolicy.gapMarker), "never silently vanishes: \(memo.transcript)")
    }

    // MARK: Leftover raw segments are swept

    func testLeftoverSegmentsAreRemoved() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("memo-sweep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([1, 2, 3]).write(to: dir.appendingPathComponent("a.m4a"))
        try Data([4]).write(to: dir.appendingPathComponent("b.wav"))
        XCTAssertEqual(MemoFiles.sweep(dir), 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
        XCTAssertEqual(MemoFiles.sweep(dir.appendingPathComponent("missing")), 0)
    }

    // MARK: Recall seals codes spoken in a memo

    func testRecallSealsCodesForTheModel() {
        let memo = VoiceMemo(id: "ABCDEF12-0000", createdAt: Date(timeIntervalSince1970: 1_790_000_000), durationSeconds: 60,
                             title: "Door code for the flat", summary: "The door code is 4417, for Sam.",
                             todos: ["Text Sam the alarm code 9921"],
                             transcript: "Remember the door code is 4417 and the alarm code is 9921, then call Sam about the door.",
                             levels: nil)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        let item = MemoRecall.item(memo, query: "door code", now: Date(timeIntervalSince1970: 1_790_000_600), calendar: calendar)
        let encoded = item.encodedString()
        XCTAssertFalse(encoded.contains("4417"), encoded)
        XCTAssertFalse(encoded.contains("9921"), encoded)
        XCTAssertTrue(encoded.contains(MemoryMasking.sealedToken))
        XCTAssertTrue(Set(MemoRecall.sealedValues(memo)).isSuperset(of: ["4417", "9921"]))
        // The lens card keeps the real text (the wearer's own lens).
        if case .answer(_, let lines, _) = MemoRecall.card(memo, query: "door code", now: Date(timeIntervalSince1970: 1_790_000_600),
                                                           calendar: calendar) {
            XCTAssertTrue(lines.joined(separator: " ").contains("4417"))
        }
    }

    // MARK: Phone memo timeouts sit above the server deadlines

    func testPhoneTimeoutsExceedServerDeadlines() {
        XCTAssertGreaterThanOrEqual(MemoLimits.summaryRequestTimeoutSeconds, MemoLimits.serverSummaryDeadlineSeconds + 5)
        XCTAssertGreaterThanOrEqual(MemoLimits.segmentRequestTimeoutSeconds, MemoLimits.serverSegmentDeadlineSeconds + 5)
        XCTAssertLessThan(MemoLimits.summaryRequestTimeoutSeconds, 60, "inside Cloud Run's request limit")
    }
}

final class BuildAReviewResearchTests: XCTestCase {
    func testOnlyAProvenRefusalDropsLocalTime() {
        XCTAssertTrue(ResearchLocalRefusal.isDefinitive(code: "local_unsupported"))
        XCTAssertFalse(ResearchLocalRefusal.isDefinitive(code: "invalid_request"),
                       "an unrelated invalid request must not turn off local time for the run")
        XCTAssertTrue(ResearchLocalRefusal.retriesWithoutLocal(code: "invalid_request"), "an old server: retried once")
        XCTAssertFalse(ResearchLocalRefusal.retriesWithoutLocal(code: "rate_limited"))
    }
}

/// A memo sink that keeps what it was given.
@MainActor
final class RecordingMemoSink: MemoSink {
    private(set) var saved: [VoiceMemo] = []
    func saveMemo(_ memo: VoiceMemo) throws { saved.append(memo) }
}
