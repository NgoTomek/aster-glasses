// Wave 2 capture C11 (docs/wave2/capture-design.md §4.1 and §4.3 with its Critique M16; the build plan's C11): the capture
// route's client. App-only.
//
// `POST /api/device/capture/read` reads one photo fast (C13's route: Gemini first, OpenAI after about 2 s, Anthropic on an
// error; a 9 s server deadline). It exists only on a server deployed with ASTER_CAPTURE_TOOL on, the same switch that pins
// `capture_event` in the session's tools, so the phone tries it only while the session pins that tool (CaptureReadRouting,
// no probe); today's server answers 403 `device_scope` before reading the body (its device guard refuses an unknown device
// path; older servers answer 404 `not_found`), and the run reads the same photo on the live import route then.
// - One attempt, never retried here: the capture run decides what follows (CaptureReadRouting.afterFailure).
// - The body is CaptureRequestBuilder.captureBody's exact allowlist (job, timezone, at, want, image), sent as given.
// - `device_scope` is not a repair code (AsterAPI.repairCodes): the device token is kept, and nothing says "Pair again".
// The photo is in the body only, in memory; nothing here logs or keeps it (sendJSON logs the route, the status and sizes).
// Nothing here is deployed or hardware-verified.

import Foundation

extension AsterAPI {
    static let captureReadRoute = "/api/device/capture/read"
    /// The capture route's deadline on the phone (CaptureTiming.captureRouteDeadline): the server answers within 9 s.
    static let captureReadTimeoutSeconds: TimeInterval = CaptureTiming.captureRouteDeadline

    /// `POST /api/device/capture/read` with C4's capture body: the reader's answer (design §4.3), for
    /// CaptureResponseParser. One attempt.
    func captureRead(_ body: [String: JSONValue]) async throws -> JSONValue {
        try await sendJSON(route: Self.captureReadRoute, method: "POST", body: body, device: try currentDevice(),
                           timeout: Self.captureReadTimeoutSeconds)
    }
}
