// Patch A1 (runA3 device log, 1 Oct 2026): voice memo segments on a locked phone and the tap
// buffer, the 1 s REC tick through the repaint governor, the Pause · Record rail, the lens send
// policy at startup (slow is not lost), and the audio interruption ping-pong. Synthetic inputs
// only: nothing here is a measurement of the glasses or of iOS on the founder's phone.

import AVFoundation
import XCTest

// MARK: - (1) Memo

private final class FakeMemoSink: MemoSink {
    var saved: [VoiceMemo] = []
    func saveMemo(_ memo: VoiceMemo) throws { saved.append(memo) }
}

private struct LockedPhoneRead: Error {}

private final class WriterFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

final class PatchA1MemoTests: XCTestCase {
    private var dirs: [URL] = []

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
    }

    private func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("patch-a1-memo-\(UUID().uuidString)", isDirectory: true)
        dirs.append(d)
        return d
    }

    private func tone(seconds: Double, rate: Double = 16_000, amplitude: Double = 0.2) -> [Int16] {
        (0..<Int(seconds * rate)).map { Int16(amplitude * 32767 * sin(Double($0) * 2 * .pi * 220 / rate)) }
    }

    /// Feeds `samples` through the tap in capture-callback-sized chunks, draining as the 100 ms timer would.
    private func capture(_ samples: [Int16], rate: Double, into worker: MemoCaptureWorker, chunk: Int = 368) {
        let drainEvery = Int(rate / 10)
        var sinceDrain = 0
        var i = 0
        samples.withUnsafeBufferPointer { buf in
            while i < buf.count {
                let n = min(chunk, buf.count - i)
                XCTAssertTrue(worker.tap.write(buf.baseAddress! + i, count: n, sampleRate: rate))
                i += n
                sinceDrain += n
                if sinceDrain >= drainEvery {
                    worker.drainNowForTesting()
                    sinceDrain = 0
                }
            }
        }
    }

    /// runA3: a 52 s memo recorded with the phone locked. The segment file cannot be read back (the
    /// `.completeUnlessOpen` class), so the encoder sends the in-memory WAV: exactly one final
    /// segment, uploaded as seq 0, counted, and the memo is saved (never "Nothing was heard").
    @MainActor
    func testA52SecondMemoOnALockedPhoneMakesExactlyOneFinalSegmentUploadedAndCounted() async {
        var events: [(String, [String: JSONValue])] = []
        let encoder = MemoSegmentEncoder(directory: tempDir(), log: { e, d in events.append((e, d)) },
                                         readBack: { _ in throw LockedPhoneRead() })
        let worker = MemoCaptureWorker(listener: nil, encoder: encoder)
        var midSegments: [Int] = []
        worker.onSegment = { _, _, seq in midSegments.append(seq) }
        capture(tone(seconds: 52), rate: 16_000, into: worker)
        let summary = await worker.finish()

        XCTAssertEqual(summary.dropped, 0)
        XCTAssertEqual(summary.seconds, 52, accuracy: 0.01)
        XCTAssertEqual(summary.segments, 1, "exactly one (final) segment")
        XCTAssertEqual(summary.lastSeq, 0)
        XCTAssertFalse(summary.captureFailed)
        XCTAssertTrue(midSegments.isEmpty, "52 s < 60 s: no mid-memo segment")
        let last = try? XCTUnwrap(summary.lastSegment)
        XCTAssertEqual(last?.contentType, "audio/wav")
        let bytes = last?.data.count ?? 0
        XCTAssertEqual(Double(bytes - 44) / 2 / 16_000, 52, accuracy: 0.1, "the whole 52 s is in the segment")
        XCTAssertLessThanOrEqual(bytes, 2 * 1024 * 1024, "under aster-api's 2 MiB segment limit")
        XCTAssertTrue(events.contains { $0.0 == "memo_encode" && $0.1["step"] == "read" && $0.1["fallback"] == "wav_memory" },
                      "the read-back failure is logged, never silent")

        // Uploaded and counted.
        let transport = FakeMemoTransport()
        transport.segmentTexts = [0: "Remind me to call the fitter about the worktop."]
        var logs: [(String, [String: JSONValue])] = []
        let session = MemoSession(transport: transport, createdAt: Date(), clock: { 0 }, log: { e, d in logs.append((e, d)) })
        session.retryDelaySeconds = 0
        session.lateSegmentWaitSeconds = 0
        if let last { session.submit(audio: last.data, contentType: last.contentType, seq: summary.lastSeq) }
        XCTAssertEqual(session.segmentCount, 1, "memo_stop logs segments:1")
        let sink = FakeMemoSink()
        let outcome = await session.finish(durationSeconds: summary.seconds, levels: summary.levels, timezone: "Europe/London",
                                           sink: sink, expectedSegments: summary.segments)
        guard case .saved = outcome else { return XCTFail("expected saved, got \(outcome)") }
        XCTAssertEqual(transport.segmentCalls, [0])
        XCTAssertEqual(sink.saved.count, 1)
        let saved = logs.first { $0.0 == "memo_saved" }?.1
        XCTAssertEqual(saved?["segments"], .int(1))
        XCTAssertFalse(logs.contains { $0.0 == "memo_refused" })
    }

    /// Unlocked phone: the AAC (or WAV) file is read back as before.
    func testUnlockedPhoneStillUsesTheEncodedFile() async {
        let worker = MemoCaptureWorker(listener: nil, encoder: MemoSegmentEncoder(directory: tempDir()))
        capture(tone(seconds: 3), rate: 16_000, into: worker)
        let summary = await worker.finish()
        XCTAssertEqual(summary.segments, 1)
        XCTAssertNotNil(summary.lastSegment)
        XCTAssertFalse(summary.lastSegment?.data.isEmpty ?? true)
    }

    /// A 70 s locked memo at the HFP rate: one 60 s segment mid-memo (seq 0) and the final one (seq 1).
    @MainActor
    func testA70SecondLockedMemoMakesTwoSegmentsInOrder() async {
        let encoder = MemoSegmentEncoder(directory: tempDir(), readBack: { _ in throw LockedPhoneRead() })
        let worker = MemoCaptureWorker(listener: nil, encoder: encoder)
        var mid: [(Int, Int)] = []
        worker.onSegment = { data, _, seq in mid.append((seq, data.count)) }
        capture(tone(seconds: 70), rate: 16_000, into: worker)
        let summary = await worker.finish()
        for _ in 0..<20 where mid.isEmpty { await Task.yield() }
        XCTAssertEqual(mid.map(\.0), [0])
        XCTAssertEqual(Double((mid.first?.1 ?? 0) - 44) / 32_000, 60, accuracy: 0.2)
        XCTAssertEqual(summary.lastSeq, 1)
        XCTAssertEqual(summary.segments, 2)
        XCTAssertEqual(Double((summary.lastSegment?.data.count ?? 0) - 44) / 32_000, 10, accuracy: 0.2)
    }

    /// A 10 s backlog (a stalled worker) still closes segments within ~1 s of 60 s (2 MiB limit).
    @MainActor
    func testABacklogNeverMakesAnOversizedSegment() async {
        let encoder = MemoSegmentEncoder(directory: tempDir(), useFile: false)
        let worker = MemoCaptureWorker(listener: nil, encoder: encoder, tap: MemoTapBuffer(capacity: 16_000 * 12))
        capture(tone(seconds: 55), rate: 16_000, into: worker)
        let backlog = tone(seconds: 10)
        backlog.withUnsafeBufferPointer { XCTAssertTrue(worker.tap.write($0.baseAddress!, count: $0.count, sampleRate: 16_000)) }
        var sizes: [Int] = []
        let done = expectation(description: "segment")
        worker.onSegment = { data, _, _ in sizes.append(data.count); done.fulfill() }
        worker.drainNowForTesting()
        await fulfillment(of: [done], timeout: 2)
        XCTAssertLessThanOrEqual(Double((sizes.first ?? 0) - 44) / 32_000, 61.01)
    }

    func testWAVHeader() {
        let d = MemoWAV.encode([1, -1, 300], sampleRate: 16_000)
        XCTAssertEqual(d.count, 50)
        XCTAssertEqual(String(data: d.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: d.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        XCTAssertEqual(d.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }, 16_000)
        XCTAssertEqual(d.subdata(in: 40..<44).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }, 6)
        XCTAssertEqual(d.subdata(in: 48..<50).withUnsafeBytes { $0.loadUnaligned(as: Int16.self).littleEndian }, 300)
    }

    // MARK: Tap buffer

    /// runA3 dropped 13,616 frames when a write found the lock busy. Now those frames are parked in
    /// the writer's stash and published, in order, by the next write.
    func testWritesWhileTheReaderHoldsTheLockAreKeptInOrder() {
        let tap = MemoTapBuffer(capacity: 16_000)
        var a: [Int16] = [1, 2, 3], b: [Int16] = [4, 5], c: [Int16] = [6]
        tap.withLockHeldForTesting {
            XCTAssertFalse(tap.write(&a, count: 3, sampleRate: 16_000))
            XCTAssertFalse(tap.write(&b, count: 2, sampleRate: 16_000))
        }
        XCTAssertTrue(tap.write(&c, count: 1, sampleRate: 16_000))
        let d = tap.drain()
        XCTAssertEqual(d.samples, [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(d.dropped, 0)
    }

    func testStashOverflowIsCounted() {
        let tap = MemoTapBuffer(capacity: 100, stashCapacity: 4)
        var a: [Int16] = [1, 2, 3], b: [Int16] = [4, 5, 6], c: [Int16] = [7]
        tap.withLockHeldForTesting {
            tap.write(&a, count: 3, sampleRate: 16_000)
            tap.write(&b, count: 3, sampleRate: 16_000)
        }
        tap.write(&c, count: 1, sampleRate: 16_000)
        let d = tap.drain()
        XCTAssertEqual(d.samples, [1, 2, 3, 4, 7])
        XCTAssertEqual(d.dropped, 2)
    }

    func testWrapAroundBlockCopies() {
        let tap = MemoTapBuffer(capacity: 5)
        var a: [Int16] = [1, 2, 3, 4]
        tap.write(&a, count: 4, sampleRate: 16_000)
        XCTAssertEqual(tap.drain().samples, [1, 2, 3, 4])
        var b: [Int16] = [5, 6, 7, 8, 9, 10, 11]
        tap.write(&b, count: 7, sampleRate: 16_000)
        let d = tap.drain()
        XCTAssertEqual(d.samples, [7, 8, 9, 10, 11])
        XCTAssertEqual(d.dropped, 2)
    }

    /// No frame drops at the HFP rate (16 kHz, 368-frame callbacks) with a reader draining
    /// concurrently every ~10 ms (faster than real time, so collisions are frequent).
    func testNoDropsAtTheHFPRateUnderNormalDrain() {
        let tap = MemoTapBuffer()
        let total = 16_000 * 4
        let source = (0..<total).map { Int16(truncatingIfNeeded: $0) }
        var received: [Int16] = []
        var dropped = 0
        let writerDone = DispatchSemaphore(value: 0)
        let finished = WriterFlag()
        Thread.detachNewThread {
            source.withUnsafeBufferPointer { buf in
                var i = 0
                while i < total {
                    let n = min(368, total - i)
                    tap.write(buf.baseAddress! + i, count: n, sampleRate: 16_000)
                    i += n
                    usleep(500)
                }
            }
            finished.set()
            writerDone.signal()
        }
        while !finished.isSet {
            let d = tap.drain()
            received += d.samples
            dropped += d.dropped
            usleep(10_000)
        }
        writerDone.wait()
        // The capture thread keeps writing in real use: one more callback (from this thread, now the
        // only writer) publishes anything parked in the stash by the last collision.
        var sentinel: [Int16] = [42]
        tap.write(&sentinel, count: 1, sampleRate: 16_000)
        let tail = tap.drain()
        received += tail.samples
        dropped += tail.dropped
        XCTAssertEqual(dropped, 0)
        XCTAssertEqual(received, source + [42], "every frame, in order")
    }
}

// MARK: - (2) REC tick

final class PatchA1RecTickTests: XCTestCase {
    private func recFrame(elapsed: Double, card: Bool = false) -> LensFrame {
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = .listening
        s.voice.memo = MemoLensState(since: 1000)
        s.now = 1000 + elapsed
        if card { s.card = LensCardSlot(card: LensFrames.answer(id: "c_1", hero: "Rain"), sentAt: 1000, pinned: false) }
        return LensFrameDeriver.frame(for: s)!
    }

    func testRecNoteStepIsOneSecond() {
        XCTAssertEqual(LensTiming.recNoteStep, 1)
        XCTAssertEqual(recFrame(elapsed: 7.4).note?.text, "\u{25CF} REC 0:07")
        XCTAssertEqual(recFrame(elapsed: 8.0).note?.text, "\u{25CF} REC 0:08")
        XCTAssertEqual(recFrame(elapsed: 8.0, card: true).note?.text, "\u{25CF} REC 0:05", "a card keeps 5 s steps")
    }

    func testOnlyTheRecTimeChangingIsARecTick() {
        XCTAssertEqual(LensChange.classify(from: recFrame(elapsed: 7), to: recFrame(elapsed: 8), asterAudio: false), .recTick)
        XCTAssertEqual(LensChange.recTick.why, "rec_tick")
        XCTAssertEqual(LensChange.classify(from: recFrame(elapsed: 7, card: true), to: recFrame(elapsed: 8, card: true),
                                           asterAudio: false), .identical, "no repaint for a card in the same 5 s step")
        XCTAssertEqual(LensChange.classify(from: recFrame(elapsed: 9, card: true), to: recFrame(elapsed: 10, card: true),
                                           asterAudio: false), .railOther, "over a card the 1.5 s rail rule still applies")
        let listening = LensFrames.listening()
        XCTAssertEqual(LensChange.classify(from: recFrame(elapsed: 7), to: listening, asterAudio: false), .micTruth)
    }

    /// The REC frame repaints once per second, every second (no skipped or doubled step), and only
    /// the REC note changes between sends (no other part of the frame is re-sent).
    func testGovernorLetsOneRecRepaintThroughEachSecond() {
        var g = LensRepaintGovernor()
        var shown = recFrame(elapsed: 0)
        g.noteSent(at: 1000)
        var sentTexts: [String] = []
        for second in 1...30 {
            let t = 1000 + Double(second) + 0.01   // the controller's tick lands just after each step
            let next = recFrame(elapsed: Double(second) + 0.01)
            let d = g.decide(next: next, shown: shown, inFlight: nil, waiting: nil, asterAudio: false,
                             holdReleased: false, explicitResend: false, now: t)
            guard case .sendNow(.recTick) = d else { return XCTFail("second \(second): \(d)") }
            var a = shown, b = next
            a.note = nil
            b.note = nil
            XCTAssertTrue(LensRepaintGovernor.sameLook(a, b), "only the REC note differs")
            g.noteSent(at: t)
            shown = next
            sentTexts.append(next.note?.text ?? "")
        }
        XCTAssertEqual(sentTexts.first, "\u{25CF} REC 0:01")
        XCTAssertEqual(sentTexts.last, "\u{25CF} REC 0:30")
        XCTAssertEqual(Set(sentTexts).count, 30)
    }

    func testARecTickRightAfterAnotherSendWaitsUnderASecond() {
        var g = LensRepaintGovernor()
        g.noteSent(at: 1000.5)
        let d = g.decide(next: recFrame(elapsed: 1), shown: recFrame(elapsed: 0), inFlight: nil, waiting: nil,
                         asterAudio: false, holdReleased: false, explicitResend: false, now: 1001)
        XCTAssertEqual(d, .sendAt(1000.5 + LensRepaintGovernor.recTickInterval, .recTick))
        XCTAssertLessThan(LensRepaintGovernor.recTickInterval, LensTiming.recNoteStep)
    }
}

// MARK: - (3) Pause · Record

final class PatchA1RecordRailTests: XCTestCase {
    private func listening(record: Bool, quiet: Bool = false, toggle: Bool = true) -> LensFrame? {
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = .listening
        s.voice.quiet = quiet
        s.voice.quietToggle = toggle
        s.recordOffered = record
        return LensFrameDeriver.frame(for: s)
    }

    func testListeningRailIsPauseRecordWithMemosOn() {
        let f = listening(record: true)
        XCTAssertEqual(f?.rail?.word, .listening)
        XCTAssertEqual(f?.rail?.primary, .pause, "focus stays on Pause")
        XCTAssertEqual(f?.rail?.secondary, .record)
        XCTAssertEqual(f?.rail?.secondary?.label, "Record")
        XCTAssertNil(LensAction.record.glyph, "subtle: no icon")
        XCTAssertEqual(listening(record: true, quiet: true)?.rail?.secondary, .record, "quiet stays a voice / phone setting")
        XCTAssertTrue(listening(record: true, quiet: true)?.rail?.quiet ?? false)
        XCTAssertEqual(listening(record: false)?.rail?.secondary, .goQuiet, "memos off: unchanged")
        XCTAssertNil(listening(record: true, toggle: false)?.rail?.secondary, "no live session: no buttons")
    }

    func testRecordingReplacesTheRecordButton() {
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = .listening
        s.voice.quietToggle = true
        s.recordOffered = true
        s.voice.memo = MemoLensState(since: 0)
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.rail, LensFrames.recordingRail)
    }

    func testPauseRecordRailFits() {
        let table = RailWidthTable.conservative
        for quiet in [false, true] {
            let rail = LensFrames.listeningRecordRail(quiet: quiet)
            XCTAssertLessThanOrEqual(table.buttonsRowWidth(rail), LensMetrics.railMaxWidth, rail.label)
        }
        XCTAssertLessThanOrEqual(LensAction.record.label.count, LensBudget.button)
    }

    /// The Record action from the Listening rail starts a memo: the conversation routes `.record` to
    /// `memoLensRecord` -> `MemoController.start(.lensRecord)`, whose policy admits a live C1 session.
    func testRecordFromListeningIsAdmittedByTheMemoPolicy() {
        XCTAssertNil(MemoPolicy.startRefusal(enabled: true, phase: .idle, sessionLive: true, glassesHFP: true,
                                             speechPath: true, paired: true, vaultReady: true))
        XCTAssertNil(PinchGrace.redirect(previous: LensFrames.listeningRail, current: LensFrames.listeningRecordRail(quiet: false),
                                         tapped: .record, sinceChange: 0.1), "Record is never redirected")
    }
}

// MARK: - (4) Lens send policy at startup

final class PatchA1LensSendHealthTests: XCTestCase {
    private let timeout = "Display error: Timed out waiting for display response"

    func testATimeoutOnAStartedDisplayIsSlowNotLost() {
        var h = LensSendHealth()
        XCTAssertEqual(h.noteFailure(error: timeout, displayStarted: true, now: 42.8), .slow(consecutive: 1))
        XCTAssertEqual(h.noteFailure(error: timeout, displayStarted: true, now: 47.8), .slow(consecutive: 2))
        XCTAssertEqual(h.noteFailure(error: timeout, displayStarted: true, now: 52.8), .slow(consecutive: 3), "3 in 10 s: still slow")
        XCTAssertEqual(h.noteFailure(error: timeout, displayStarted: true, now: 58.0), .lost(cause: "send_timeout", announce: false))
    }

    func testSuccessEndsTheStreak() {
        var h = LensSendHealth()
        _ = h.noteFailure(error: timeout, displayStarted: true, now: 0)
        _ = h.noteFailure(error: timeout, displayStarted: true, now: 5)
        h.noteSuccess()
        XCTAssertEqual(h.noteFailure(error: timeout, displayStarted: true, now: 30), .slow(consecutive: 1))
    }

    func testOtherErrorsAndAStoppedDisplayAreLostAtOnce() {
        var h = LensSendHealth()
        XCTAssertEqual(h.noteFailure(error: "Display error: busy", displayStarted: true, now: 0), .lost(cause: "send_failed", announce: true))
        XCTAssertEqual(h.noteFailure(error: timeout, displayStarted: false, now: 1), .lost(cause: "send_failed", announce: true))
    }

    /// runA3 replay (t = s since boot): timeouts at 42.8, 47.8, 54.8, 59.8, 64.8, a success at 69.1,
    /// a timeout at 78.8. The lens is never "lost" with a spoken line, and never "didn't start".
    func testRunA3Replay() {
        var h = LensSendHealth()
        var verdicts: [LensSendHealth.Verdict] = []
        for t in [42.8, 47.8, 54.8] { verdicts.append(h.noteFailure(error: timeout, displayStarted: true, now: t)) }
        XCTAssertTrue(verdicts.allSatisfy { if case .slow = $0 { return true } else { return false } },
                      "the first 12 s of timeouts never become a loss (runA3 said 'Lens is off' at 42.8)")
        let fourth = h.noteFailure(error: timeout, displayStarted: true, now: 59.8)
        XCTAssertEqual(fourth, .lost(cause: "send_timeout", announce: false), "a long stall is lost, silently")
        h.noteSuccess()
        XCTAssertEqual(h.noteFailure(error: timeout, displayStarted: true, now: 78.8), .slow(consecutive: 1))
    }

    func testOnlyARealStartResetsTheRetryBackoff() {
        XCTAssertFalse(LensSendHealth.resetsBackoff(wasStartedBefore: true), "a retry that found the display started")
        XCTAssertTrue(LensSendHealth.resetsBackoff(wasStartedBefore: false))
        // With no reset, retries grow 2 / 4 / 8 and stop at 3 per minute (runA3: delay_s 2 every time).
        var b = RetryBackoff()
        XCTAssertEqual([b.nextDelay(now: 42.8), b.nextDelay(now: 47.8), b.nextDelay(now: 54.8), b.nextDelay(now: 59.8)],
                       [2, 4, 8, nil])
    }

    /// Review fix: after a silent loss, the retry that finds the display started is not lost again by
    /// its first timeout; a fresh streak (3 timeouts over 15 s) is needed.
    func testALossStartsAFreshStreak() {
        var h = LensSendHealth()
        for t in [0.0, 5.0, 10.0] { _ = h.noteFailure(error: timeout, displayStarted: true, now: t) }
        XCTAssertEqual(h.noteFailure(error: timeout, displayStarted: true, now: 15.0), .lost(cause: "send_timeout", announce: false))
        XCTAssertEqual(h.noteFailure(error: timeout, displayStarted: true, now: 24.0), .slow(consecutive: 1))
    }

    func testTimeoutRecognition() {
        XCTAssertTrue(LensSendHealth.isTimeout(timeout))
        XCTAssertFalse(LensSendHealth.isTimeout("display_stopped"))
    }
}

// MARK: - (5) Interruptions

final class PatchA1InterruptionTests: XCTestCase {
    /// A model of the speech-path device's flags driven by SpeechPathUnitPolicy (the device's
    /// `reconcile`): counts every unit start (each one re-activates the session implicitly).
    private struct DeviceModel {
        var interrupted = false
        var hasUnit = true
        var running = true
        var gateOpen = true
        var starts = 0
        var rate: Double = 16_000

        mutating func reconcile(wantRun: Bool = true, matches: Bool = true) {
            switch SpeechPathUnitPolicy.plan(wantRun: wantRun, interrupted: interrupted, hasUnit: hasUnit,
                                             unitMatches: matches, unitRunning: running) {
            case .teardown, .holdInterrupted: hasUnit = false; running = false
            case .keep: break
            case .start, .build: hasUnit = true; running = true; starts += 1
            }
        }

        mutating func began() { interrupted = true; running = false; reconcile() }
        mutating func setGate(_ open: Bool) {
            gateOpen = open
            if interrupted, SpeechPathUnitPolicy.gateClearsInterruption(open: open) { interrupted = false }
            reconcile(matches: false)
        }
        mutating func routeRateChange(to r: Double) {
            let action = SpeechPathUnitPolicy.routeChange(hasUnit: hasUnit, interrupted: interrupted, suspended: false,
                                                          rateChanged: r != rate, inputNoLongerAllowed: false)
            rate = r
            if action == .rebuild { reconcile(matches: false) }
        }
    }

    /// runA3 t=315-392: began, the gate closes, A2DP (44.1 kHz) then back to HFP (16 kHz), and again,
    /// with no `ended`. Before: two unit starts per cycle (each re-took the route and drew another
    /// `began`). Now: zero until the wearer's Talk / a resume opens the gate.
    func testNoUnitStartsWhileInterrupted() {
        var d = DeviceModel()
        for _ in 0..<5 {
            d.began()
            d.setGate(false)
            d.routeRateChange(to: 44_100)
            d.routeRateChange(to: 16_000)
        }
        XCTAssertEqual(d.starts, 0)
        XCTAssertFalse(d.hasUnit, "torn down while interrupted")
        d.setGate(true)   // resume / Talk
        XCTAssertEqual(d.starts, 1)
        XCTAssertFalse(d.interrupted)
    }

    func testUnitPlan() {
        typealias P = SpeechPathUnitPolicy
        XCTAssertEqual(P.plan(wantRun: false, interrupted: true, hasUnit: true, unitMatches: true, unitRunning: true), .teardown)
        for matches in [true, false] {
            for running in [true, false] {
                XCTAssertEqual(P.plan(wantRun: true, interrupted: true, hasUnit: true, unitMatches: matches, unitRunning: running),
                               .holdInterrupted)
            }
        }
        XCTAssertEqual(P.plan(wantRun: true, interrupted: false, hasUnit: true, unitMatches: true, unitRunning: true), .keep)
        XCTAssertEqual(P.plan(wantRun: true, interrupted: false, hasUnit: true, unitMatches: true, unitRunning: false), .start)
        XCTAssertEqual(P.plan(wantRun: true, interrupted: false, hasUnit: false, unitMatches: true, unitRunning: false), .build)
        XCTAssertEqual(P.routeChange(hasUnit: false, interrupted: true, suspended: false, rateChanged: true, inputNoLongerAllowed: false),
                       .deferred)
        XCTAssertEqual(P.routeChange(hasUnit: true, interrupted: false, suspended: true, rateChanged: true, inputNoLongerAllowed: false),
                       .deferred)
        XCTAssertEqual(P.routeChange(hasUnit: true, interrupted: false, suspended: false, rateChanged: true, inputNoLongerAllowed: false),
                       .rebuild)
        XCTAssertEqual(P.routeChange(hasUnit: true, interrupted: false, suspended: false, rateChanged: false, inputNoLongerAllowed: true),
                       .reconcile)
        XCTAssertFalse(P.gateClearsInterruption(open: false))
    }

    func testReclaimBackoffIsBounded() {
        var r = InterruptionReclaim()
        // Patch M2 K7: after the fast steps the episode trickles (15 s) instead of giving up; a new
        // episode after a quiet minute gets the fast steps again.
        XCTAssertEqual([r.nextDelay(now: 0), r.nextDelay(now: 2), r.nextDelay(now: 6), r.nextDelay(now: 14)], [2, 4, 8, 15])
        XCTAssertEqual(r.nextDelay(now: 200), 2, "a new episode after a quiet minute")
    }

    func testReclaimSteps() {
        func step(episode: Bool = true, armed: Bool = true, live: Bool = true, gate: Bool = false, call: Bool = false,
                  other: Bool = false, route: Bool = true) -> InterruptionReclaim.Step {
            InterruptionReclaim.step(episodeOpen: episode, armed: armed, live: live, gateOpen: gate, callActive: call,
                                     otherAudioPlaying: other, routeAllows: route)
        }
        XCTAssertEqual(step(), .attempt)
        XCTAssertEqual(step(call: true), .stop("call"))
        XCTAssertEqual(step(other: true), .wait("other_audio"))
        XCTAssertEqual(step(armed: false), .stop("wearer_paused"))
        XCTAssertEqual(step(episode: false), .stop("ended"))
        XCTAssertEqual(step(gate: true), .stop("mic_open"))
        XCTAssertEqual(step(route: false), .stop("route"))
        XCTAssertEqual(step(live: false), .stop("not_live"))
    }

    func testShortInterruptionKeepsTheLensSteady() {
        let paused = VoiceState.paused(.audioInterruption)
        XCTAssertEqual(InterruptionLensHold.shown(actual: paused, lastShown: .listening, interruptionSince: 10, armed: true, now: 10.2),
                       .listening)
        XCTAssertEqual(InterruptionLensHold.holdEnds(actual: paused, shown: .listening, interruptionSince: 10), 11.5)
        XCTAssertEqual(InterruptionLensHold.shown(actual: paused, lastShown: .listening, interruptionSince: 10, armed: true, now: 11.6),
                       paused, "a lasting interruption shows Mic off")
        XCTAssertEqual(InterruptionLensHold.shown(actual: .paused(.call), lastShown: .listening, interruptionSince: 10, armed: true,
                                                  now: 10.1), .paused(.call), "a call shows at once")
        XCTAssertEqual(InterruptionLensHold.shown(actual: paused, lastShown: .listening, interruptionSince: 10, armed: false, now: 10.1),
                       paused, "a mic the wearer had closed is not held")
        XCTAssertEqual(InterruptionLensHold.shown(actual: paused, lastShown: .speaking, interruptionSince: 10, armed: true, now: 10.1),
                       paused, "Speaking is never held (T4)")
        XCTAssertNil(InterruptionLensHold.holdEnds(actual: .listening, shown: .listening, interruptionSince: 10))
    }
}
