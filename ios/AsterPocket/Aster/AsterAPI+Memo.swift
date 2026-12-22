// Voice memo routes (Build A, docs/BUILD_A_PLAN.md §3.3.4, D8). Owner: M. App-only.
//
// - `POST /api/device/memo/segment?seq=<n>`: raw audio (`audio/mp4` AAC 16 kHz mono, or
//   `audio/wav`), at most 2 MB -> `{text, seq}`. aster-api transcribes with OpenAI and keeps nothing.
// - `POST /api/device/memo/summary {transcript, timezone}` -> `{title, summary, todos[]}`.
// - One attempt per call here; `MemoSession` makes the one retry on a transient error.
// - Logs: route, status, lengths and ms only (never audio, transcript, title or to-dos).
// A server without these routes answers 404 `not_found` (the memo fails with that code; nothing
// is stored on the phone without a transcript). Nothing here is deployed or hardware-verified.

import Foundation

extension AsterAPI {
    static let memoSegmentRoute = "/api/device/memo/segment"
    static let memoSummaryRoute = "/api/device/memo/summary"
    /// Server cap (`MAX_SEGMENT_AUDIO_BYTES`).
    static let memoSegmentMaxBytes = 2 * 1024 * 1024

    /// One closed segment for transcription.
    func memoSegment(seq: Int, audio: Data, contentType: String) async throws -> MemoSegmentResult {
        guard !audio.isEmpty, audio.count <= Self.memoSegmentMaxBytes else {
            throw AsterAPIError(status: 413, code: "audio_too_large", message: "The recording segment is too large.")
        }
        let device = try currentDevice()
        let route = Self.memoSegmentRoute + "?seq=\(max(0, seq))"
        guard let url = URL(string: route, relativeTo: baseURL)?.absoluteURL else { throw AsterAPIError.invalidInput("Invalid base URL.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: MemoLimits.segmentRequestTimeoutSeconds)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.httpBody = audio
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let originHeader { request.setValue(originHeader, forHTTPHeaderField: "Origin") }
        request.setValue(device.deviceToken, forHTTPHeaderField: "X-Aster-Device")
        let log = ProbeLog.shared
        log.log("api_request", data: ["route": .string(Self.memoSegmentRoute), "method": "POST", "body_len": .int(audio.count),
                                      "dev": .string(Self.tokenHashPrefix(device.deviceToken))])
        let started = ProbeClock.monoNs()
        func done(_ status: Int, _ length: Int, _ code: String?) {
            var fields: [String: JSONValue] = ["route": .string(Self.memoSegmentRoute), "status": .int(status), "len": .int(length),
                                               "ms": .double(ProbeClock.ms(from: started, to: ProbeClock.monoNs()))]
            if let code { fields["code"] = .string(code) }
            log.log("api_response", data: fields)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            let mapped: AsterAPIError = switch error.code {
            case .cancelled: .cancelled
            case .timedOut: .timeout
            default: .transport(Self.sanitize(error.localizedDescription))
            }
            done(0, 0, mapped.code)
            throw mapped
        } catch {
            done(0, 0, "transport")
            throw AsterAPIError.transport(Self.sanitize(error.localizedDescription))
        }
        guard let http = response as? HTTPURLResponse else {
            done(-1, data.count, "invalid_response")
            throw AsterAPIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let error = Self.decodeError(status: http.statusCode, data: data)
            done(http.statusCode, data.count, error.code)
            throw error
        }
        guard let json = JSONValue.decode(data), let text = json["text"]?.stringValue else {
            done(http.statusCode, data.count, "invalid_response")
            throw AsterAPIError.invalidResponse
        }
        done(http.statusCode, data.count, nil)
        return MemoSegmentResult(text: String(text.prefix(MemoLimits.maxTranscriptChars)), seq: json["seq"]?.intValue ?? seq)
    }

    /// Title, summary and to-dos for a finished transcript (the transcript is never logged).
    func memoSummary(transcript: String, timezone: String) async throws -> MemoSummaryResult {
        let body: [String: JSONValue] = ["transcript": .string(MemoPolicy.capped(transcript)),
                                         "timezone": .string(timezone)]
        let json = try await sendJSON(route: Self.memoSummaryRoute, method: "POST", body: body, device: try currentDevice(), timeout: MemoLimits.summaryRequestTimeoutSeconds)
        guard let title = json["title"]?.stringValue else { throw AsterAPIError.invalidResponse }
        let todos = (json["todos"]?.arrayValue ?? []).compactMap(\.stringValue)
        return MemoSummaryResult(title: title, summary: json["summary"]?.stringValue ?? "",
                                 todos: Array(todos.prefix(MemoLimits.maxTodos)))
    }
}

/// `MemoTransport` over AsterAPI (app). Maps `AsterAPIError` to `MemoTransportError` for the pure
/// pipeline: transport / timeout / 5xx / 429 are worth the one retry; the rest are not.
final class AsterMemoTransport: MemoTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _api: AsterAPI

    /// Replaced by AppModel after a base-URL change.
    var api: AsterAPI {
        get { lock.withLock { _api } }
        set { lock.withLock { _api = newValue } }
    }

    init(api: AsterAPI) { _api = api }

    func memoSegment(seq: Int, audio: Data, contentType: String) async throws -> MemoSegmentResult {
        try await mapped { try await self.api.memoSegment(seq: seq, audio: audio, contentType: contentType) }
    }

    func memoSummary(transcript: String, timezone: String) async throws -> MemoSummaryResult {
        try await mapped { try await self.api.memoSummary(transcript: transcript, timezone: timezone) }
    }

    private func mapped<T>(_ call: () async throws -> T) async throws -> T {
        do {
            return try await call()
        } catch let error as AsterAPIError {
            throw MemoTransportError(code: error.code, retryable: Self.retryable(error))
        }
    }

    static func retryable(_ error: AsterAPIError) -> Bool {
        if error.status == 0 { return error.code != "cancelled" }
        return error.status >= 500 || error.status == 429 && error.code != "memo_rate_limited"
    }
}
