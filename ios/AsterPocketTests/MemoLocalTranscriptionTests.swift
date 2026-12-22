// Build B package O, B-D9: on-device memo transcription with a per-segment server fallback
// (docs/BUILD_B_PLAN.md §5 O item 4; MemoSession.localTranscribe). The local transcriber is a fake
// here (SpeechTranscriber is app-only and untested on HFP audio); this pins the session's contract:
// local text wins and skips the upload, a segment with no local text (nil, empty, whitespace) is
// uploaded on its own with the usual retry, logs say local / fallback and never carry text.

import XCTest

@MainActor
final class MemoLocalTranscriptionTests: XCTestCase {
    private var logs: [(String, [String: JSONValue])] = []

    private func session(_ transport: FakeMemoTransport) -> MemoSession {
        let s = MemoSession(transport: transport, createdAt: Date(timeIntervalSince1970: 1_790_000_000), clock: { 0 },
                            log: { [weak self] e, d in self?.logs.append((e, d)) })
        s.retryDelaySeconds = 0
        return s
    }

    private func audio(_ n: Int) -> Data { Data(repeating: UInt8(n), count: 100 + n) }

    func testLocalFirstWithPerSegmentFallback() async {
        let transport = FakeMemoTransport()
        transport.segmentTexts = [1: "Server heard the fitter.", 2: "Server heard the date.", 3: "Server heard Sam."]
        transport.segmentErrors = [3: [MemoTransportError(code: "upstream_error", retryable: true)]]
        let s = session(transport)
        // seq 0: local text; seq 1: local nil; seq 2: local whitespace; seq 3: local nil + one server retry.
        let local: [UInt8: String?] = [0: "Kitchen meeting about the worktop.", 1: nil, 2: "  \n ", 3: nil]
        s.localTranscribe = { data, type in
            XCTAssertEqual(type, "audio/mp4")
            return local[data.first ?? 0] ?? nil
        }
        for seq in 0..<4 { s.submit(audio: audio(seq), contentType: "audio/mp4") }
        let sink = RecordingMemoSink()
        let outcome = await s.finish(durationSeconds: 230, levels: nil, timezone: "Europe/London", sink: sink)
        guard case .saved(let memo) = outcome else { return XCTFail("not saved: \(outcome)") }
        XCTAssertEqual(memo.transcript,
                       "Kitchen meeting about the worktop. Server heard the fitter. Server heard the date. Server heard Sam.")
        XCTAssertEqual(transport.segmentCalls.sorted(), [1, 2, 3, 3], "only the segments with no local text were uploaded")
        let segments = logs.filter { $0.0 == "memo_segment" }.sorted { ($0.1["seq"]?.intValue ?? 0) < ($1.1["seq"]?.intValue ?? 0) }
        XCTAssertEqual(segments.map { $0.1["local"]?.boolValue }, [true, false, false, false])
        XCTAssertEqual(segments.map { $0.1["fallback"]?.boolValue }, [false, true, true, true])
        XCTAssertEqual(segments.map { $0.1["ok"]?.boolValue }, [true, true, true, true])
        for (event, data) in logs {
            let encoded = JSONValue.object(data).encodedString()
            XCTAssertFalse(encoded.contains("Kitchen") || encoded.contains("fitter"), "\(event) logs no memo text")
        }
    }

    func testLocalAndServerBothFailLeavesAGap() async {
        let transport = FakeMemoTransport()
        transport.segmentTexts = [0: "First part."]
        transport.segmentErrors = [1: [MemoTransportError(code: "bad_audio", retryable: false)]]
        let s = session(transport)
        s.localTranscribe = { _, _ in nil }
        s.submit(audio: audio(0), contentType: "audio/mp4")
        s.submit(audio: audio(1), contentType: "audio/mp4")
        let outcome = await s.finish(durationSeconds: 100, levels: nil, timezone: "Europe/London", sink: RecordingMemoSink())
        guard case .saved(let memo) = outcome else { return XCTFail("not saved: \(outcome)") }
        XCTAssertEqual(memo.transcript, "First part. [gap]")
        XCTAssertTrue(logs.contains { $0.0 == "memo_segment" && $0.1["fallback"]?.boolValue == true && $0.1["ok"]?.boolValue == false })
    }

    func testWithoutLocalTheSessionIsUnchanged() async {
        let transport = FakeMemoTransport()
        transport.segmentTexts = [0: "Only the server."]
        let s = session(transport)
        XCTAssertNil(s.localTranscribe, "off by default (flagMemoLocalTranscription off, B-D9)")
        s.submit(audio: audio(0), contentType: "audio/mp4")
        _ = await s.finish(durationSeconds: 60, levels: nil, timezone: "Europe/London", sink: RecordingMemoSink())
        XCTAssertEqual(transport.segmentCalls, [0])
        let segment = logs.first { $0.0 == "memo_segment" }!.1
        XCTAssertNil(segment["local"], "Build A's log shape when local transcription is off")
        XCTAssertNil(segment["fallback"])
        XCTAssertFalse(ExperienceSettings().flagMemoLocalTranscription)
    }

    func testLocalTextIsCappedLikeServerText() async {
        let transport = FakeMemoTransport()
        let s = session(transport)
        let long = String(repeating: "word ", count: MemoLimits.maxTranscriptChars)
        s.localTranscribe = { _, _ in long }
        s.submit(audio: audio(0), contentType: "audio/mp4")
        _ = await s.finish(durationSeconds: 60, levels: nil, timezone: "Europe/London", sink: RecordingMemoSink())
        XCTAssertEqual(transport.segmentCalls, [])
        XCTAssertLessThanOrEqual(s.texts[0]??.count ?? 0, MemoLimits.maxTranscriptChars)
    }
}
