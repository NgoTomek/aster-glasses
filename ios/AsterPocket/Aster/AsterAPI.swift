// AsterAPI: HTTPS client for aster-api (pairing, voice call SDP exchange,
// research stream, saved notes). Owner: G3.
//
// Routes and shapes follow the backend
// server.py, pairing.py, ai_backend.py, wearer-assistant.js and glasses.js on
// 2026-10-01. Nothing here has been exercised against the live service or on
// hardware yet.
//
// - POST /api/pair/start      {}                         -> {code, secret, expiresIn}
//     (server.py renames pairing.py's `pairSecret` to `secret`; PAIR_TTL 60 s)
// - POST /api/pair/poll       {secret}                   -> {status:"waiting",expiresIn}
//                                                          | {status:"awaitingApproval",assistant,expiresIn}
//                                                          | {status:"paired",deviceToken,deviceId,sessionId,assistant}  (lost-response receipt)
//                                                          | {status:"rejected",requiresNewCode}
//                                                          | 410 pairing_expired
// - POST /api/pair/approve    {secret, approved:Bool}    -> {status:"paired", deviceToken, deviceId, sessionId, assistant}
//                                                          | {status:"rejected", requiresNewCode}
//   Pair routes need Content-Type application/json and NO X-Aster-Device header.
//   The `assistant` grant is chosen by the OWNER when claiming the code in the
//   web companion (pairing.py claim(..., assistant)); the device cannot request
//   it. A device paired without it gets 403 assistant_pair_required on every
//   assistant route, so callers should only approve when poll reports
//   `awaitingApproval(assistant: true)`.
// - POST /api/device/voice/call (X-Aster-Device) {sdp, model:"mini"|"full", vad, audioConfig}
//   -> 200 {sdp, callId|null, model, maxSessionSeconds}; errors 400/401/403/413/415/429/502/503/504.
//   callId is null when OpenAI's Location header was missing (the call exists and is billed).
//   Big round (BIG_ROUND_PLAN D1, D2): the server waits up to 25 s for OpenAI (504 `upstream_slow`
//   after that) and sends `Server-Timing: upstream;dur=<ms>` on 200 and 504; the phone's total
//   deadline is 32 s and every attempt logs `voice_call_timing {status, code, total_ms,
//   upstream_ms}`. A failed attempt no longer sets the server's 20 s interval (VoicePacing).
// - GET  /api/health (no auth, no device id, no body): the warm-up ping (FIX_PLAN §5.3), 15 s (Build A A12:
//   a cold Cloud Run start took longer than the old 5 s, run 6).
//   (New route: aster-ios/backend/server.py patch, NOT deployed; absent from the published server.py.)
// - POST /api/device/ask/stream (X-Aster-Device) {mode:"research", question, speed:"quick", useSaved:false[, followUp]}
//   -> text/event-stream frames `event: <type>\ndata: <json>\n\n` (server.py _sse_event):
//      status{stage,message} | delta{text} | done{answer,sources[{title,url}],model,elapsedMs,...}
//      | error{error{code,message}}. Validation errors are plain JSON HTTP errors.
//   (Never send `savedNoteId`: that field belongs to an unshipped draft.)
// - POST /api/device/search/quick (X-Aster-Device) {query, timezone[, place{city,country}]}
//   -> 200 {answer, facts[], unsure, sources[{id,title,url|null,feed|null}], live, searched,
//      model, serviceTier, elapsedMs}; 404 on servers without the route (00009: research fallback).
//   (FAST_SEARCH_AND_VISION_SPEC §3; backend NOT deployed.)
//   Build A (BUILD_A_PLAN §3.3.1, backend NOT deployed): the answer may add `provider` and
//   `arms[{arm, ms, gate}]` (decoded tolerantly); the phone deadline is the server's 12 / 20 s + 3 s.
// - Build A, all NOT deployed: research may add `timezone` and `place` (a 400 from an old server is
//   retried once without them and not sent again this run); `POST /api/device/context/weather
//   {city, country, timezone}` -> {tempC, condition, outlook|null, observedAt} (404 = old server);
//   voice/call may add `memo:"on"` and answers `instructionsSha`.
// - GET  /api/device/assistant (X-Aster-Device) -> {enabled, saved[{id,title,text}], limit, version, configured}
// - POST /api/device/assistant/save (X-Aster-Device) {requestId(lowercase UUID), title<=120, text<=6000 bytes}
//   -> {id, saved[...], version}. The server requires EXACTLY these three keys.
// - Every error body is {"error":{"code","message"}} -> AsterAPIError(status, code, message).
// - Never send X-Aster-Token / X-Aster-Owner. Never log the device token (only a
//   SHA-256 hash prefix). Request/response bodies are logged as lengths only.
// - No automatic retries anywhere (voice/call is a paid action; save is single-shot).
//
// ORIGIN HEADER (open risk, see `originHeader`): server.py `_guard(mutation=True)`
// rejects every POST that does not carry exactly one `Origin` header from
// ASTER_ALLOWED_ORIGINS (hosted) or `http://<Host>` (local). Browsers add it
// automatically; URLSession does not. This client therefore sends an explicit
// Origin on POSTs. The device token remains the actual authorisation; Origin is
// a browser CSRF signal. Whether the hosted allowlist accepts this from a
// native client is NOT verified.

import CryptoKit
import Foundation

struct AsterAPIError: Error, Sendable, Equatable {
    /// HTTP status; 0 for transport errors, -1 for undecodable responses /
    /// local validation failures.
    let status: Int
    let code: String
    let message: String
    /// The seconds a 429 asks the client to wait (its Retry-After header, or a retryAfterMs in its body); nil when it
    /// asks none, and for any other status.
    var retryAfter: Double? = nil

    static func transport(_ message: String) -> AsterAPIError { AsterAPIError(status: 0, code: "transport", message: message) }
    static let invalidResponse = AsterAPIError(status: -1, code: "invalid_response", message: "The server reply could not be read.")
    static let notPaired = AsterAPIError(status: 401, code: "device_required", message: "Pair this phone with Aster again.")
    static let timeout = AsterAPIError(status: 0, code: "timeout", message: "The request took too long.")
    static let cancelled = AsterAPIError(status: 0, code: "cancelled", message: "The request was cancelled.")
    static func invalidInput(_ message: String) -> AsterAPIError { AsterAPIError(status: -1, code: "invalid_input", message: message) }

    /// True when the stored device can no longer be used and the user must pair
    /// again (AsterAPI has already cleared the Keychain item in that case).
    var requiresRepair: Bool {
        if status == 401 && code != "transport" { return true }
        return status == 403 && AsterAPI.repairCodes.contains(code)
    }
}

// MARK: Pairing

struct PairStartResponse: Decodable, Sendable, Equatable {
    let code: String
    let secret: String
    let expiresIn: Int
}

struct PairedDevice: Decodable, Sendable, Equatable {
    let deviceToken: String
    let deviceId: String
    let sessionId: String
    let assistant: Bool
}

enum PairStatus: Sendable, Equatable {
    case waiting(expiresIn: Int)
    case awaitingApproval(assistant: Bool, expiresIn: Int)
    case paired(PairedDevice)
    case rejected
}

// MARK: Voice call

struct VoiceCallOptions: Encodable, Sendable, Equatable, VoiceCallFallbackOptions {
    let model: RealtimeModelChoice
    /// `var` since Patch A2: an old server's refusal of a new semantic preset falls back (M10).
    var vad: VADPreset
    private(set) var audioConfig: AudioConfig
    /// Strict mode selects the server's `# Addressing` variant B (LENS_EXPERIENCE.md §8.7).
    var addressing: AddressingMode = .standard
    /// Memory off removes the memory tools from the pinned session (§10.2 rule 3).
    var memoryEnabled: Bool = true
    /// Camera on adds the `look` tool and the "Seeing (camera on)" block to the pinned session
    /// (FAST_SEARCH_AND_VISION_SPEC §4.3, §11). On only when the setting, the dev flag, the DAT
    /// permission and the route all allow a look; the session is pinned at creation.
    var cameraEnabled: Bool = false
    /// Memory v2 (MEMORY_SPEC §4.1; BUILD_PLAN §3): true only once the phone vault is the source
    /// of truth (`flagMemoryV2` on and migration done). Sends `memory:"v2"`, or `"v2-nooffer"`
    /// when the wearer turned "Aster may suggest saving" off. A server that refuses it with
    /// `invalid_request` gets one retry with this false (v1 behaviour); owner of the retry: M2.
    var memoryV2: Bool = false
    var memorySuggestions: Bool = true
    /// Build A voice memos (BUILD_A_PLAN §3.3.5): sends `memo:"on"` so the server pins the `record` tool
    /// and the "# Voice memos" lines. From `experience.voiceMemos`; a server that predates it refuses
    /// the key with 400 `invalid_request` (the caller's retry drops it).
    var voiceMemos: Bool = false
    /// Build B renewal (docs/BUILD_B_PLAN.md §3.3.2, owner R sets it): sends `renewal:"handover"` on a call
    /// opened to replace a live one, so the server keeps the old call up to 10 s instead of hanging it
    /// up at once (make before break). A server that predates it refuses the key with 400
    /// `invalid_request` before any paid call; `voiceCall` retries once without it and remembers.
    var renewalHandover: Bool = false
    /// Build B task board (BUILD_B_PLAN §3.3.3, owner T sets it from `flagTaskBoard`): sends `tasks:"on"`
    /// so the server pins `cancel_task` / `task_result`, the `# Tasks` block and the longer-look
    /// `research` description. Refused by an older server like `renewal` (one free retry without it).
    var tasks: Bool = false
    /// Patch A2 "remembers everything": sends `memory:"auto"` (remember / recall over notes and past
    /// conversations / forget, no offers) instead of v2. Needs `memoryV2` (the vault is the store); an
    /// old server's refusal falls back to `"v2-nooffer"` (`VoiceCallFallback`).
    var memoryAuto: Bool = false
    /// Patch A2 X2 "show me" pictures: sends `images:"on"` (the server pins show_image). Set by the
    /// conversation from `flagLensImages && personalUse` (`ConversationController.a2Options`).
    var images: Bool = false
    /// Patch M4 review fix: sends `visuals:"on"` so the server pins the M4 `show_card` (`points`, `entity`, 4 rows) and
    /// the M4 lens prompt lines. Without it (an M3 phone) the session is the M3 one byte for byte. An older server
    /// refuses it (400 `invalid_request`): one free retry without it, then not sent again this app run.
    var visuals: Bool = false
    /// Patch M5 Step 6: sends `import:"on"` (from `flagMemoryImport`) so the server pins the `schedule` tool, `look`'s
    /// `purpose`, `recall scope: documents` and the M5 memory lines (they apply with `memory:"auto"` only). Without it
    /// the session is the M4 one byte for byte. An M4 server refuses it (400 `invalid_request`): one free retry without
    /// it, then not sent again this app run. It is the newest value, so it is dropped first.
    var memoryImport: Bool = false
    /// Wave 2 cloud bridge (design §3.11; build plan steps P7, P8c): sends `hands:"on"` so a server with the hands lane
    /// switched on pins do_task / task_reply / stop_everything and the `# Machine` block. Set only with the machine switch,
    /// the task board, the lane and a paired machine (P8c); false sends nothing, so the session is byte for byte today's.
    /// A server that predates it refuses it (400 `invalid_request`): one free retry without it, then not sent again this
    /// app run. It is now the newest value, so it is dropped first.
    var hands: Bool = false

    /// The same options on another audio route (every other field survives the route change).
    func with(audioConfig: AudioConfig) -> VoiceCallOptions {
        var copy = self
        copy.audioConfig = audioConfig
        return copy
    }

    init(model: RealtimeModelChoice, vad: VADPreset, audioConfig: AudioConfig,
         addressing: AddressingMode = .standard, memoryEnabled: Bool = true, cameraEnabled: Bool = false,
         memoryV2: Bool = false, memorySuggestions: Bool = true, voiceMemos: Bool = false) {
        self.model = model
        self.vad = vad
        self.audioConfig = audioConfig
        self.addressing = addressing
        self.memoryEnabled = memoryEnabled
        self.cameraEnabled = cameraEnabled
        self.memoryV2 = memoryV2
        self.memorySuggestions = memorySuggestions
        self.voiceMemos = voiceMemos
    }

    /// Wire value of `memory`, or nil for the default `"on"` (never sent, see `wireFields`).
    var memoryWireValue: String? {
        VoiceMemoryWire.value(memoryEnabled: memoryEnabled, memoryV2: memoryV2, memoryAuto: memoryAuto,
                              suggestions: memorySuggestions)
    }

    /// Body fields besides `sdp`, using wire values. `addressing`, `memory` and `camera` are sent
    /// ONLY when they differ from the default, because the currently deployed server (00009)
    /// refuses any unknown body key with 400 (backend/VOICE_ROUTE.md §3 rule 7; vision spec §4.3).
    var wireFields: [String: String] {
        var fields = ["model": model.wireValue, "vad": vad.wireValue, "audioConfig": audioConfig.wireValue]
        if addressing != .standard { fields["addressing"] = addressing.rawValue }
        if let memory = memoryWireValue { fields["memory"] = memory }
        if cameraEnabled { fields["camera"] = "on" }
        if voiceMemos { fields["memo"] = "on" }
        if tasks { fields["tasks"] = "on" }
        if renewalHandover { fields["renewal"] = "handover" }
        if images { fields["images"] = "on" }
        if visuals { fields["visuals"] = "on" }
        if memoryImport { fields["import"] = "on" }
        if hands { fields["hands"] = "on" }
        return fields
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wireFields)
    }
}

struct VoiceCallAnswer: Decodable, Sendable, Equatable {
    let sdp: String
    let callId: String?
    let model: String
    let maxSessionSeconds: Int
    /// The server-pinned instructions (LENS_EXPERIENCE.md §8.7), returned so the phone can
    /// append the §8.6 context block with `session.update`. nil from servers that predate it.
    var instructions: String? = nil
    /// Build A (STABILITY_SPEC §5.1): first 12 hex of SHA-256 of the pinned instructions, for the session
    /// log. nil from servers that predate it.
    var instructionsSha: String? = nil
    /// Build B (BUILD_B_PLAN §3.3.2): seconds the server keeps the previous call of this device open
    /// after this one was created (`renewal:"handover"` honoured). nil: the server hung the previous
    /// call up at once (an older server, or no handover asked), so the swap must happen now.
    var handoverOverlapSeconds: Int? = nil
    /// Patch A2: the options the server accepted (after any free 400 fallback, `VoiceCallFallback`).
    var applied: VoiceCallOptions? = nil

    /// `applied` is the phone's own record, never decoded from the server.
    enum CodingKeys: String, CodingKey {
        case sdp, callId, model, maxSessionSeconds, instructions, instructionsSha, handoverOverlapSeconds
    }

    var sdpAnswer: SDPAnswer { SDPAnswer(sdp: sdp, callId: callId, model: model, maxSessionSeconds: maxSessionSeconds) }
}

// MARK: Research

struct ResearchSource: Codable, Sendable, Equatable {
    let title: String
    let url: String

    /// Host only, for the lens (full URLs stay on the phone).
    var host: String { URL(string: url)?.host ?? "" }
}

/// Optional preceding turn (server validates: question<=500 chars, answer<=1600, <=2 sources).
struct ResearchFollowUp: Encodable, Sendable, Equatable {
    let question: String
    let answer: String
    let mode: String
    let sources: [ResearchSource]
}

struct ResearchResult: Sendable, Equatable {
    let answer: String
    let sources: [ResearchSource]
    let model: String?
    let elapsedMs: Int?
}

enum ResearchStreamEvent: Sendable, Equatable {
    case status(stage: String, message: String)
    case delta(String)
    case done(ResearchResult)
}

// MARK: Saved notes

struct SavedNote: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let title: String
    let text: String
}

struct AssistantSnapshot: Decodable, Sendable, Equatable {
    let enabled: Bool
    let saved: [SavedNote]
    let limit: Int
    let version: Int
    let configured: Bool?
}

struct SaveNoteResponse: Decodable, Sendable, Equatable {
    let id: String
    let saved: [SavedNote]
    let version: Int
}

// MARK: Client

final class AsterAPI: Sendable {
    static let defaultBaseURL = URL(string: "https://aster-api-000000000000.europe-west2.run.app")!
    /// Companion origin sent as `Origin` on POSTs to the default hosted API
    /// (HOSTING.md names this Firebase site; whether it is in
    /// ASTER_ALLOWED_ORIGINS for direct Cloud Run POSTs is not verified).
    /// Deliberately NOT aster.example (2 Oct switch): this is a CSRF signal, never shown, and the
    /// aster.example env update keeps this origin in ASTER_ALLOWED_ORIGINS, so the app keeps working
    /// whether it is installed before or after that update (and against backend/tools/dev_voice_server.py,
    /// whose `--origin` default is this value). The user-facing link is `AppModel.companionURL`.
    static let defaultCompanionOrigin = "https://aster-web.example.com"

    /// Research client deadline (server budget is ~50 s; Firebase closes at 60 s).
    static let researchDeadlineSeconds: Double = 55
    /// Quick search total client deadline for a short query (server: 12 s, FAST_SEARCH_AND_VISION_SPEC
    /// §5.7). Build A: `QuickDeadline.phoneTimeout(query:)` (15 s, or 23 s for a query over 60 characters).
    static let quickSearchDeadlineSeconds: Double = 15
    /// Build A A12: the warm-up ping's total deadline (was 5 s).
    static let healthDeadlineSeconds: Double = 15
    /// Build A D5: the weather route's client deadline (the server's upstream budget is 4 s).
    static let weatherDeadlineSeconds: Double = 8
    static let maxResearchStreamBytes = 2 * 1024 * 1024
    static let maxResearchFrameBytes = 128 * 1024

    /// 403 codes after which the stored device is unusable for this app.
    static let repairCodes: Set<String> = ["device_required", "assistant_pair_required", "device_disconnected"]

    let baseURL: URL
    let tokenStore: DeviceTokenStore
    /// Value of the `Origin` header on POSTs (nil = send none). Defaults to the
    /// companion origin for every base URL: the hosted API and the LAN dev
    /// launcher (backend/tools/dev_voice_server.py, `--origin` default) both
    /// run hosted-mode origin checks against that value. (Plain local-mode
    /// server.py is loopback-only and unreachable from the phone.)
    let originHeader: String?
    /// The quick route answered 404 on this app run (a 00009 server): later quick searches go
    /// straight to research (§5.7). Never persisted; a new run (or base URL) tries again.
    private let quickRouteMissingFlag = OnceFlag()
    var quickRouteMissing: Bool { quickRouteMissingFlag.isSet }
    /// Wave 2 fast answers FA1-4 (design §5.5, critique A1): the quick route's pacer behind its lock, on this API's
    /// monotonic clock. Until a speculative search goes out it never waits, retries or adds a header. Never persisted.
    private let quickPacer: QuickRoutePacerBox
    /// Build A: an old server refused research `timezone` / `place` (400): not sent again this app run.
    private let researchLocalRefusedFlag = OnceFlag()
    /// Patch M4: the server refused the quick `group_key` once this app run (an M2/M3 server): not sent again.
    private let quickGroupKeyRefusedFlag = OnceFlag()
    /// Build A: an old server refused voice/call `memo` (400): not sent again this app run.
    private let voiceMemoRefusedFlag = OnceFlag()
    /// Build B: the server refused `renewal` / `tasks` once this app run (BUILD_B_PLAN §3.3.2, §3.3.3).
    private let renewalRefusedFlag = OnceFlag()
    private let tasksRefusedFlag = OnceFlag()
    /// Patch M4 review fix: the server refused `visuals` once this app run (an M2/M3 server).
    private let visualsRefusedFlag = OnceFlag()
    /// Patch M5 Step 6: an M4 server refused `import:"on"` this app run.
    private let importRefusedFlag = OnceFlag()
    /// Wave 2 cloud bridge (P7): a server without the hands lane refused `hands:"on"` this app run.
    private let handsRefusedFlag = OnceFlag()
    /// Wave 2 cloud bridge (P7, AsterAPI+Hands.swift): this app run's "the server has no hands lane" (WIRE §1). Unlike
    /// the route-missing flags above it clears again: any hands 2xx clears it, so a morning deploy shows (crit S19).
    let handsLane = HandsLaneFlag()
    /// Build B: the longer-look route answered 404 on this app run (an older server, e.g. `00012`): later
    /// longer looks go straight to the research stream, capped at `longerFallbackSeconds`. Never persisted.
    private let longerRouteMissingFlag = OnceFlag()
    var longerRouteMissing: Bool { longerRouteMissingFlag.isSet }
    /// BUILD_B_PLAN §3.3.1: the old-server fallback (research stream) gives up after this long, as
    /// `search_timeout`. The research stream's own 55 s deadline never applies to a longer look.
    static let longerFallbackSeconds: Double = TaskLimits.longerFallbackSeconds
    static let longerLookRoute = "/api/device/search/longer"

    /// Patch A2: an old server refused `images` / `memory:"auto"` / a new semantic VAD preset (400).
    private let voiceImagesRefusedFlag = OnceFlag()
    private let voiceMemoryAutoRefusedFlag = OnceFlag()
    private let voiceVADRefusedFlag = OnceFlag()
    /// Internal (not private) so the memo segment upload (AsterAPI+Memo.swift) uses the same session.
    let session: URLSession
    private let log: ProbeLog

    /// Patch M4 crash hunt: the paired device the hosted tests use (Debug-only init; the unsigned simulator app has no
    /// keychain entitlement). Always nil in the app.
    private let testDevice: StoredDevice?

    init(baseURL: URL = AsterAPI.defaultBaseURL, tokenStore: DeviceTokenStore, session: URLSession = .shared,
         log: ProbeLog = .shared, originHeader: String?? = nil) {
        self.baseURL = baseURL
        self.tokenStore = tokenStore
        self.session = session
        self.log = log
        self.testDevice = nil
        if let explicit = originHeader {
            self.originHeader = explicit
        } else {
            self.originHeader = AsterAPI.defaultOrigin(for: baseURL)
        }
        self.quickPacer = QuickRoutePacerBox()
    }

    #if DEBUG
    /// Patch M4 crash hunt (Debug only): an API that is "paired" as `testDevice` without the keychain (hosted tests).
    /// Wave 2 fast answers FA1-4: `clock` and `sleep` drive the quick route's pacer (the hosted tests pass a hand-moved
    /// clock); the defaults are the real ones.
    init(baseURL: URL, testDevice: StoredDevice, session: URLSession, log: ProbeLog = .shared,
         clock: @escaping @Sendable () -> Double = QuickRoutePacerBox.monotonicNow,
         sleep: @escaping @Sendable (Double) async throws -> Void = QuickRoutePacerBox.taskSleep) {
        self.baseURL = baseURL
        self.tokenStore = DeviceTokenStore(service: "app.aster.pocket.hosttests", account: "unused")
        self.session = session
        self.log = log
        self.testDevice = testDevice
        self.originHeader = AsterAPI.defaultOrigin(for: baseURL)
        self.quickPacer = QuickRoutePacerBox(clock: clock, sleep: sleep)
    }
    #endif

    static func defaultOrigin(for baseURL: URL) -> String? { defaultCompanionOrigin }

    /// True when a non-expired device token for this base URL is stored.
    var hasValidDevice: Bool {
        guard let device = tokenStore.load() else { return false }
        return !device.isExpired() && device.baseURL == baseURL.absoluteString
    }

    /// First 8 hex chars of SHA-256(token): the only token-derived value that is ever logged.
    static func tokenHashPrefix(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Pairing

    func pairStart() async throws -> PairStartResponse {
        let json = try await sendJSON(route: "/api/pair/start", method: "POST", body: [:], device: nil, timeout: 15)
        guard let code = json["code"]?.stringValue, code.count == 6, code.allSatisfy({ $0.isASCII && $0.isNumber }),
              let secret = json["secret"]?.stringValue, AsterAPI.isCapability(secret),
              let expiresIn = json["expiresIn"]?.intValue, (1...3600).contains(expiresIn)
        else { throw AsterAPIError.invalidResponse }
        log.log("pair_start", data: ["expires_in": .int(expiresIn)])
        return PairStartResponse(code: code, secret: secret, expiresIn: expiresIn)
    }

    func pairPoll(secret: String) async throws -> PairStatus {
        guard AsterAPI.isCapability(secret) else { throw AsterAPIError.invalidInput("Invalid pairing secret.") }
        let json = try await sendJSON(route: "/api/pair/poll", method: "POST", body: ["secret": .string(secret)], device: nil, timeout: 15)
        let status = try parsePairStatus(json)
        if case .paired(let device) = status { try store(device) }
        return status
    }

    /// Approves (or rejects) a claimed code. On `.paired` the device is stored
    /// in the Keychain when `store` is true.
    /// `name` (optional, approve only): the device's name in the web companion's device list
    /// (server: plain text, 1-40 characters; see `PairingDeviceName`).
    func pairApprove(secret: String, approved: Bool, store: Bool = true, name: String? = nil) async throws -> PairStatus {
        guard AsterAPI.isCapability(secret) else { throw AsterAPIError.invalidInput("Invalid pairing secret.") }
        var body: [String: JSONValue] = ["secret": .string(secret), "approved": .bool(approved)]
        if approved, let name = name.flatMap(PairingDeviceName.sanitize) { body["name"] = .string(name) }
        let json = try await sendJSON(route: "/api/pair/approve", method: "POST", body: body, device: nil, timeout: 15)
        let status = try parsePairStatus(json)
        if case .paired(let device) = status, store { try self.store(device) }
        return status
    }

    private func parsePairStatus(_ json: JSONValue) throws -> PairStatus {
        switch json["status"]?.stringValue {
        case "waiting":
            return .waiting(expiresIn: json["expiresIn"]?.intValue ?? 0)
        case "awaitingApproval":
            return .awaitingApproval(assistant: json["assistant"]?.boolValue == true, expiresIn: json["expiresIn"]?.intValue ?? 0)
        case "paired":
            guard let token = json["deviceToken"]?.stringValue, AsterAPI.isCapability(token),
                  let deviceId = json["deviceId"]?.stringValue, !deviceId.isEmpty, deviceId.count <= 128,
                  let sessionId = json["sessionId"]?.stringValue, sessionId.count <= 256
            else { throw AsterAPIError.invalidResponse }
            return .paired(PairedDevice(deviceToken: token, deviceId: deviceId, sessionId: sessionId,
                                        assistant: json["assistant"]?.boolValue == true))
        case "rejected", "expired", "revoked":
            return .rejected
        default:
            throw AsterAPIError.invalidResponse
        }
    }

    /// Device self-revoke (`POST /api/device/unpair`, device token only): the server removes this
    /// device's pairing (and hangs up its open voice call). Best effort: returns false on any
    /// failure; callers clear the Keychain whatever happens. Never retried.
    @discardableResult
    func unpair(_ device: StoredDevice) async -> Bool {
        guard device.baseURL == baseURL.absoluteString else { return false }
        do {
            _ = try await sendJSON(route: "/api/device/unpair", method: "POST", body: [:], device: device, timeout: 8)
            log.log("device_unpaired", data: ["dev": .string(AsterAPI.tokenHashPrefix(device.deviceToken)), "ok": true])
            return true
        } catch {
            log.log("device_unpaired", data: ["dev": .string(AsterAPI.tokenHashPrefix(device.deviceToken)), "ok": false,
                                              "code": .string((error as? AsterAPIError)?.code ?? "error")])
            return false
        }
    }

    private func store(_ device: PairedDevice) throws {
        // A new pairing replaces a stored one: the old device is unpaired on the server afterwards
        // (best effort), so it never keeps one of the 5 device slots for 30 days.
        let previous = tokenStore.load()
        let stored = StoredDevice(deviceToken: device.deviceToken, deviceId: device.deviceId, sessionId: device.sessionId,
                                  assistant: device.assistant, pairedAt: Date(), baseURL: baseURL.absoluteString)
        do {
            try tokenStore.save(stored)
        } catch {
            log.log("device_store_error", data: ["error": .string(String(describing: error).prefix(120).description)])
            throw AsterAPIError(status: -1, code: "keychain", message: "The pairing could not be saved on this phone.")
        }
        log.log("device_paired", data: ["device_id": .string(device.deviceId), "assistant": .bool(device.assistant),
                                        "token_hash": .string(AsterAPI.tokenHashPrefix(device.deviceToken))])
        if let previous, previous.deviceToken != device.deviceToken {
            Task { [weak self] in await self?.unpair(previous) }
        }
    }

    // MARK: Voice

    /// SDP offer -> answer via aster-api (server pins the OpenAI session; no key on
    /// the phone). Single attempt: this is a paid action, never retried here.
    /// Patch M2 review: `connectAttempt` is one id per connect, sent on BOTH hedge legs as
    /// `X-Aster-Connect-Attempt` (a header, so an older server simply ignores it). The server tracks the first
    /// leg of an attempt and hangs up a later sibling (409 `voice_superseded`) instead of letting it replace
    /// the call the phone is using.
    func voiceCall(sdpOffer: String, options: VoiceCallOptions, connectAttempt: String? = nil) async throws -> VoiceCallAnswer {
        // Optional body keys that an older server refuses with 400 `invalid_request` BEFORE any paid call.
        // Each retry drops the newest value still sent (free). Merge A1/A2 order, newest first: `renewal`
        // (Build B R), `tasks` (Build B T), then Patch A2's `VoiceCallFallback` steps (images -> memory auto
        // -> new VAD preset -> memo). The A2 server (00013) knows the A2 values but not Build B's; the Build A
        // server (00012) knows `memo` only. A value an attempt dropped is not sent again this app run once a
        // later attempt is accepted (a 400 alone does not prove which value it was; Patch A2 M10 rule).
        // Patch M4 review fix: `visuals` is the newest value, so it is dropped first.
        // Wave 2 cloud bridge (P7): `hands` is now the newest value, so it goes before `import`.
        var current = options
        if handsRefusedFlag.isSet { current.hands = false }
        if importRefusedFlag.isSet { current.memoryImport = false }
        if visualsRefusedFlag.isSet { current.visuals = false }
        if renewalRefusedFlag.isSet { current.renewalHandover = false }
        if tasksRefusedFlag.isSet { current.tasks = false }
        for step in VoiceCallFallback.Step.allCases where refusedFlag(step).isSet {
            current = VoiceCallFallback.apply(step, to: current) ?? current
        }
        var droppedHands = false
        var droppedImport = false
        var droppedVisuals = false
        var droppedRenewal = false
        var droppedTasks = false
        var dropped: [VoiceCallFallback.Step] = []
        while true {
            do {
                var answer = try await voiceCallOnce(sdpOffer: sdpOffer, options: current, connectAttempt: connectAttempt)
                if droppedHands {
                    handsRefusedFlag.set()
                    log.log("voice_call_hands_refused", data: ["status": 400])
                }
                if droppedImport {
                    importRefusedFlag.set()
                    log.log("voice_call_import_refused", data: ["status": 400])
                }
                if droppedVisuals {
                    visualsRefusedFlag.set()
                    log.log("voice_call_visuals_refused", data: ["status": 400])
                }
                if droppedRenewal {
                    renewalRefusedFlag.set()
                    log.log("voice_call_renewal_refused", data: ["status": 400])
                }
                if droppedTasks {
                    tasksRefusedFlag.set()
                    log.log("voice_call_tasks_refused", data: ["status": 400])
                }
                for step in dropped {
                    refusedFlag(step).set()
                    log.log(step.logEvent, data: ["status": 400])
                }
                answer.applied = current
                return answer
            } catch let error as AsterAPIError where error.status == 400 && error.code == "invalid_request" {
                if current.hands {
                    droppedHands = true
                    current.hands = false
                } else if current.memoryImport {
                    droppedImport = true
                    current.memoryImport = false
                } else if current.visuals {
                    droppedVisuals = true
                    current.visuals = false
                } else if current.renewalHandover {
                    droppedRenewal = true
                    current.renewalHandover = false
                } else if current.tasks {
                    droppedTasks = true
                    current.tasks = false
                } else {
                    guard let (step, next) = VoiceCallFallback.next(current) else { throw error }
                    dropped.append(step)
                    current = next
                }
            }
        }
    }

    private func refusedFlag(_ step: VoiceCallFallback.Step) -> OnceFlag {
        switch step {
        case .images: return voiceImagesRefusedFlag
        case .memoryAuto: return voiceMemoryAutoRefusedFlag
        case .vad: return voiceVADRefusedFlag
        case .memo: return voiceMemoRefusedFlag
        }
    }

    private func voiceCallOnce(sdpOffer: String, options: VoiceCallOptions, connectAttempt: String?) async throws -> VoiceCallAnswer {
        guard sdpOffer.hasPrefix("v=0"), sdpOffer.utf8.count <= 64 * 1024 else { throw AsterAPIError.invalidInput("Invalid SDP offer.") }
        var body: [String: JSONValue] = ["sdp": .string(sdpOffer)]
        for (key, value) in options.wireFields { body[key] = .string(value) }
        let device = try currentDevice()
        let t0 = ProbeClock.monoNs()
        let upstream = UpstreamTimingBox()
        let deadline = VoicePacing.clientDeadline
        let requestBody = body
        let json: JSONValue
        do {
            // D1: 32 s total (URLRequest.timeoutInterval is only an idle timeout), above the
            // server's 25 s upstream budget.
            json = try await withDeadline(seconds: deadline) { [self] in
                try await self.sendJSON(route: "/api/device/voice/call", method: "POST", body: requestBody, device: device,
                                        timeout: deadline,
                                        extraHeaders: connectAttempt.map { ["X-Aster-Connect-Attempt": $0] } ?? [:],
                                        onResponse: { http in
                                            upstream.set(ServerTiming.upstreamMs(http.value(forHTTPHeaderField: "Server-Timing")))
                                        })
            }
        } catch let error as AsterAPIError {
            noteVoiceTiming(status: error.status, code: error.code, startNs: t0, upstreamMs: upstream.value)
            throw error
        }
        noteVoiceTiming(status: 200, code: "ok", startNs: t0, upstreamMs: upstream.value)
        guard let sdp = json["sdp"]?.stringValue, sdp.hasPrefix("v=0") else { throw AsterAPIError.invalidResponse }
        // The backend returns callId null when OpenAI omitted Location; the answer is still usable.
        let callId = json["callId"]?.stringValue.flatMap { !$0.isEmpty && $0.count <= 256 ? $0 : nil }
        let instructions = json["instructions"]?.stringValue.flatMap { !$0.isEmpty && $0.utf8.count <= 32 * 1024 ? $0 : nil }
        let sha = json["instructionsSha"]?.stringValue.flatMap { value in
            value.count == 12 && value.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdef").contains($0) } ? value : nil
        }
        let answer = VoiceCallAnswer(sdp: sdp, callId: callId, model: json["model"]?.stringValue ?? options.model.rawValue,
                                     maxSessionSeconds: json["maxSessionSeconds"]?.intValue ?? 600,
                                     instructions: instructions, instructionsSha: sha,
                                     handoverOverlapSeconds: json["handoverOverlapSeconds"]?.intValue.flatMap { (0...10).contains($0) ? $0 : nil })
        var answerLog: [String: JSONValue] = ["call_id": callId.map { .string($0) } ?? .null, "model": .string(answer.model),
                                              "max_session_s": .int(answer.maxSessionSeconds), "sdp_len": .int(sdp.utf8.count),
                                              "instructions_sha": sha.map { .string($0) } ?? .null,
                                              "memo": .bool(options.voiceMemos), "vad": .string(options.vad.wireValue),
                                              "memory": .string(options.memoryWireValue ?? "on"),
                                              "images": .bool(options.images), "visuals": .bool(options.visuals),
                                              "import": .bool(options.memoryImport)]
        // Wave 2 cloud bridge (P7): named only when sent, so a call without the machine logs exactly as before.
        if options.hands { answerLog["hands"] = true }
        log.log("voice_call_answer", data: answerLog)
        return answer
    }

    /// One `voice_call_timing` line per attempt (FIX_PLAN §5.3) and the Diagnostics ring.
    private func noteVoiceTiming(status: Int, code: String, startNs: UInt64, upstreamMs: Double?) {
        let total = ProbeClock.ms(from: startNs, to: ProbeClock.monoNs())
        log.log("voice_call_timing", data: ["status": .int(status), "code": .string(code), "total_ms": .double(total),
                                            "upstream_ms": upstreamMs.map { .double($0) } ?? .null])
        AsterAPI.voiceCallTimings.append(VoiceCallTiming(at: Date(), status: status, code: code, totalMs: total,
                                                         upstreamMs: upstreamMs))
    }

    /// The last voice/call attempts (Developer Diagnostics "Last 5 voice calls").
    static let voiceCallTimings = VoiceCallTimingLog()

    // MARK: Warm-up

    /// `GET /api/health` (no auth, no device id, no body), 15 s total (Build A A12). Never throws: returns
    /// the HTTP status (0 on a transport failure) and the elapsed ms. Fire-and-forget (FIX_PLAN §5.3).
    func health() async -> (status: Int, ms: Double) {
        let t0 = ProbeClock.monoNs()
        do {
            _ = try await withDeadline(seconds: AsterAPI.healthDeadlineSeconds) { [self] in
                try await self.sendJSON(route: "/api/health", method: "GET", body: nil, device: nil,
                                        timeout: AsterAPI.healthDeadlineSeconds)
            }
            return (200, ProbeClock.ms(from: t0, to: ProbeClock.monoNs()))
        } catch let error as AsterAPIError {
            return (error.status, ProbeClock.ms(from: t0, to: ProbeClock.monoNs()))
        } catch {
            return (0, ProbeClock.ms(from: t0, to: ProbeClock.monoNs()))
        }
    }

    // MARK: Research

    /// Streams `/api/device/ask/stream` in research mode. Finishes after `.done`
    /// or throws AsterAPIError on an `error` event / HTTP error / 55 s client
    /// deadline / a stream that closes before `done`. Cancelling the consuming
    /// task (or dropping the stream) cancels the request.
    /// Build A (BUILD_A_PLAN §3.3.2): `local` adds the wearer's time zone and (City only) place, so the
    /// server can put "Local time: …" in the research input. An old server refuses the keys with 400
    /// `invalid_request`: the request is retried once without them, and they are not sent again this run.
    func researchStream(question: String, followUp: ResearchFollowUp? = nil,
                        local: (timeZone: String, place: QuickPlace?)? = nil) -> AsyncThrowingStream<ResearchStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let deadlineHit = OnceFlag()
            let local = self.researchLocalRefusedFlag.isSet ? nil : local
            let task = Task {
                do {
                    do {
                        try await self.runResearch(question: question, followUp: followUp, local: local,
                                                   continuation: continuation)
                    } catch let error as AsterAPIError where local != nil && error.status == 400
                                && ResearchLocalRefusal.retriesWithoutLocal(code: error.code) {
                        // Review fix: `local_unsupported` (this server) proves the local fields caused it; an
                        // old server's generic `invalid_request` is proven only when the retry without them works.
                        if ResearchLocalRefusal.isDefinitive(code: error.code) { self.researchLocalRefusedFlag.set() }
                        self.log.log("research_local_refused", data: ["status": .int(error.status), "code": .string(error.code)])
                        try await self.runResearch(question: question, followUp: followUp, local: nil,
                                                   continuation: continuation)
                        self.researchLocalRefusedFlag.set()
                    }
                    continuation.finish()
                } catch {
                    let mapped: AsterAPIError
                    if deadlineHit.isSet {
                        mapped = .timeout
                    } else if let error = error as? AsterAPIError {
                        mapped = error
                    } else if error is CancellationError || (error as? URLError)?.code == .cancelled {
                        mapped = .cancelled
                    } else if (error as? URLError)?.code == .timedOut {
                        mapped = .timeout
                    } else {
                        mapped = .transport(AsterAPI.sanitize(error.localizedDescription))
                    }
                    continuation.finish(throwing: mapped)
                }
            }
            // Total client deadline (URLRequest.timeoutInterval is only an idle timeout).
            let deadline = Task {
                try? await Task.sleep(nanoseconds: UInt64(AsterAPI.researchDeadlineSeconds * 1_000_000_000))
                if !Task.isCancelled {
                    deadlineHit.set()
                    task.cancel()
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                deadline.cancel()
            }
        }
    }

    private func runResearch(question: String, followUp: ResearchFollowUp?, local: (timeZone: String, place: QuickPlace?)?,
                             continuation: AsyncThrowingStream<ResearchStreamEvent, Error>.Continuation) async throws {
        let cleaned = AsterAPI.cleanText(question).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw AsterAPIError.invalidInput("The question is empty.") }
        let q = String(cleaned.prefix(2000))
        var body: [String: JSONValue] = ["mode": "research", "question": .string(q), "speed": "quick", "useSaved": false]
        if let followUp {
            body["followUp"] = [
                "question": .string(String(followUp.question.prefix(500))),
                "answer": .string(String(followUp.answer.prefix(1600))),
                "mode": .string(followUp.mode),
                "sources": .array(followUp.sources.prefix(2).map { ["title": .string(String($0.title.prefix(300))), "url": .string($0.url)] }),
            ]
        }
        if let local, QuickSearchRequest.isValidTimeZone(local.timeZone) {
            body["timezone"] = .string(local.timeZone)
            if let place = local.place { body["place"] = place.json }
        }
        let device = try currentDevice()
        let data = JSONValue.object(body).encodedData()
        guard data.count <= 16 * 1024 else { throw AsterAPIError.invalidInput("The question is too large.") }
        var request = try makeRequest(route: "/api/device/ask/stream", method: "POST", body: data, device: device,
                                      timeout: AsterAPI.researchDeadlineSeconds)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let started = ProbeClock.monoNs()
        let route = "/api/device/ask/stream"
        log.log("api_request", data: ["route": .string(route), "method": "POST", "body_len": .int(data.count),
                                      "dev": .string(AsterAPI.tokenHashPrefix(device.deviceToken))])
        var status = 0
        var events = 0
        var outcome = "error"
        defer {
            log.log("api_response", data: ["route": .string(route), "status": .int(status), "events": .int(events),
                                           "outcome": .string(outcome), "ms": .double(ProbeClock.ms(from: started, to: ProbeClock.monoNs()))])
        }
        do {
            let (bytes, response) = try await self.session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw AsterAPIError.invalidResponse }
            status = http.statusCode
            guard http.statusCode == 200 else {
                var errorBody = Data()
                for try await byte in bytes {
                    errorBody.append(byte)
                    if errorBody.count >= 64 * 1024 { break }
                }
                let error = AsterAPI.decodeError(status: http.statusCode, data: errorBody)
                self.handleAuthFailure(error, device: device)
                throw error
            }
            let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            guard contentType.contains("text/event-stream") else { throw AsterAPIError.invalidResponse }
            var parser = SSEParser()
            var total = 0
            var line = Data()
            var finished = false
            func handle(frame: SSEParser.Frame) throws {
                events += 1
                if let event = try AsterAPI.decodeResearchEvent(frame) {
                    continuation.yield(event)
                    if case .done = event { finished = true }
                }
            }
            for try await byte in bytes {
                try Task.checkCancellation()
                total += 1
                guard total <= AsterAPI.maxResearchStreamBytes else {
                    throw AsterAPIError(status: -1, code: "too_large", message: "The answer was too large.")
                }
                if byte == 0x0A {
                    if line.last == 0x0D { line.removeLast() }
                    if let frame = try parser.feed(line: String(decoding: line, as: UTF8.self)) { try handle(frame: frame) }
                    line.removeAll(keepingCapacity: true)
                    if finished { break }
                } else {
                    line.append(byte)
                    guard line.count <= AsterAPI.maxResearchFrameBytes else {
                        throw AsterAPIError(status: -1, code: "too_large", message: "An answer update was too large.")
                    }
                }
            }
            if !line.isEmpty, let frame = try parser.feed(line: String(decoding: line, as: UTF8.self)) { try handle(frame: frame) }
            if !finished, let frame = parser.flush() { try handle(frame: frame) }
            if !finished {
                throw AsterAPIError(status: 0, code: "stream_incomplete", message: "The research ended before the answer finished.")
            }
            outcome = "done"
        } catch let error as AsterAPIError {
            outcome = error.code
            throw error
        }
    }

    /// Maps one SSE frame to an event; `nil` for ignorable frames. Throws on
    /// `error` events and malformed data.
    static func decodeResearchEvent(_ frame: SSEParser.Frame) throws -> ResearchStreamEvent? {
        let data = frame.data
        guard !data.isEmpty, data != "[DONE]" else { return nil }
        guard let json = JSONValue.decode(Data(data.utf8)) else { throw AsterAPIError.invalidResponse }
        let type = json["type"]?.stringValue ?? frame.event ?? ""
        switch type {
        case "status":
            return .status(stage: String((json["stage"]?.stringValue ?? "").prefix(40)),
                           message: sanitize(json["message"]?.stringValue ?? ""))
        case "delta":
            guard let text = json["text"]?.stringValue else { throw AsterAPIError.invalidResponse }
            return .delta(text)
        case "done":
            guard let answer = json["answer"]?.stringValue, !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  answer.count <= 100_000
            else { throw AsterAPIError(status: -1, code: "empty_answer", message: "The research returned no answer.") }
            var sources: [ResearchSource] = []
            for item in json["sources"]?.arrayValue ?? [] {
                guard sources.count < 20, let url = item["url"]?.stringValue, url.utf8.count <= 2048,
                      let parsed = URL(string: url), ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""), parsed.host != nil,
                      !sources.contains(where: { $0.url == url })
                else { continue }
                let title = item["title"]?.stringValue.map { String(cleanText($0).prefix(240)) } ?? ""
                sources.append(ResearchSource(title: title.isEmpty ? (parsed.host ?? "Source") : title, url: url))
            }
            return .done(ResearchResult(answer: answer, sources: sources, model: json["model"]?.stringValue,
                                        elapsedMs: json["elapsedMs"]?.intValue))
        case "error":
            throw AsterAPIError(status: 0, code: String((json["error"]?["code"]?.stringValue ?? "stream_error").prefix(64)),
                                message: sanitize(json["error"]?["message"]?.stringValue ?? "The research did not finish."))
        default:
            return nil
        }
    }

    // MARK: Quick search (FAST_SEARCH_AND_VISION_SPEC §3, §5.7)

    /// `POST /api/device/search/quick {query, timezone[, place]}` with a 15 s total deadline.
    /// Cancelling the calling task cancels the request (the server's peer monitor then aborts
    /// upstream). Never retried (FA1-4's one exception is below). A 404 from a server without the route (00009)
    /// marks the route missing for this app run and answers through research instead: slower, no card, no error.
    /// Logged: route, status, ms (never the query, place or answer).
    /// Patch M4 (SPEC §3.5): `groupKey` is sent only for sibling calls of one model response
    /// (`QuickGroupKey.plan`). An old server refuses the unknown field with 400 `invalid_request`: the request is
    /// retried once without it (inside the same deadline) and the key is not sent again this app run.
    /// Wave 2 fast answers FA1-4 (design §5.5, critique A1): `speculative` marks a search fired from his own words
    /// before the model asked (FA1-6; nothing passes it yet). It is sent with `X-Aster-Spec: 1`, at most once and with
    /// no group key, and never falls back to research: one the pacer refuses, or one for a server without the quick
    /// route, is not sent and throws one of `quickSpecSkipCodes`. An echoed `X-Aster-Spec: 1`, or a quick_spec_*
    /// refusal, means the server gives specs their own budget (`quickSpecAdmission`, for the app run). On a server
    /// without that, a real call (PictureLookup's included) leaves no sooner than 1.05 s after the last spec, siblings
    /// together, and a refusal that spec caused is retried once (`QuickRoutePacer.retryDelay`), all inside the
    /// deadline. Until a spec goes out, a real call is exactly today's: no header, no wait, no retry.
    func quickSearch(query: String, timeZone: String, place: QuickPlace?, groupKey: String? = nil,
                     speculative: Bool = false) async throws -> QuickSearchResult {
        if speculative { return try await speculativeQuickSearch(query: query, timeZone: timeZone, place: place) }
        if quickRouteMissing { return try await quickViaResearch(query: query) }
        let key = quickGroupKeyRefusedFlag.isSet ? nil : groupKey
        guard let body = QuickSearchRequest.body(query: query, timeZone: timeZone, place: place, groupKey: key),
              let plainBody = QuickSearchRequest.body(query: query, timeZone: timeZone, place: place) else {
            throw AsterAPIError.invalidInput("Invalid quick search.")
        }
        let device = try currentDevice()
        let json: JSONValue
        let deadline = QuickDeadline.phoneTimeout(query: body["query"]?.stringValue ?? query)
        let refused = quickGroupKeyRefusedFlag
        let log = self.log
        let pacer = quickPacer
        do {
            json = try await withDeadline(seconds: deadline) {
                var retried = false
                while true {
                    // FA1-4: after a spec, on a server without spec admission, wait for its release time (else none).
                    // A retry counts as waiting from its retry wait until this step notes its resend.
                    let release = try await pacer.releaseReal(afterRetry: retried)
                    if let paced = release.paced {
                        log.log("quick_paced", data: ["paced_ms": .int(QuickRoutePacerBox.ms(paced))])
                    }
                    let wire = retried && refused.isSet ? plainBody : body
                    do {
                        do {
                            return try await self.sendJSON(route: QuickSearchRequest.route, method: "POST", body: wire,
                                                           device: device, timeout: deadline)
                        } catch let error as AsterAPIError where wire["group_key"] != nil
                            && QuickGroupKey.retriesWithoutKey(status: error.status, code: error.code) {
                            refused.set()
                            log.log("quick_group_key_refused", data: ["code": .string(error.code)])
                            return try await self.sendJSON(route: QuickSearchRequest.route, method: "POST",
                                                           body: plainBody, device: device, timeout: deadline)
                        }
                    } catch let error as AsterAPIError {
                        // FA1-4: one retry, only for a refusal a spec caused (none before any spec went out).
                        guard let wait = pacer.retryDelay(afterRealRefusal: error.code, sentAt: release.sentAt,
                                                          alreadyRetried: retried) else { throw error }
                        retried = true
                        log.log("quick_retry", data: ["code": .string(error.code),
                                                      "wait_ms": .int(QuickRoutePacerBox.ms(wait))])
                        try await pacer.waitForRetry(wait)
                    }
                }
            }
        } catch let error as AsterAPIError where error.status == 404 {
            quickRouteMissingFlag.set()
            log.log("quick_fallback_research", data: ["code": .string(error.code)])
            return try await quickViaResearch(query: query)
        }
        return try parsedQuick(json)
    }

    /// FA1-4: the codes a speculative search throws when it is skipped, never routed to research: the pacer's
    /// `QuickRoutePacer.SpecSkip` codes (nothing was sent), and `route_missing` for a server without the quick route
    /// (checked first; a spec's own 404 sets it). Any other error is the spec's own outcome: a refusal keeps its code.
    static let quickSpecSkipCodes: Set<String> = Set(QuickRoutePacer.SpecSkip.allCases.map(\.rawValue))
        .union([quickSpecRouteMissing])
    static let quickSpecRouteMissing = "route_missing"
    /// FA1-4 (design §6.5): the request header that marks a speculative search; servers with spec admission echo it.
    static let quickSpecHeader = "X-Aster-Spec"

    /// FA1-4: the server echoed X-Aster-Spec, or refused a spec with a quick_spec_* code, on this app run: specs have
    /// their own server budget and real calls never wait (FA1-7's status line). Read-only; never persisted.
    var quickSpecAdmission: Bool { quickPacer.specAdmission }

    /// FA1-7: when a quick answer, his real call's or a spec's, last named the server's fast lane on this app run
    /// (`FastLane.seen`: it won or it raced), for Developer › Fast answers; nil ("not seen") until one does. Wall-clock
    /// time. Read-only; never persisted.
    var quickFastLaneSeenAt: Date? { quickPacer.fastLaneSeenAt }

    /// FA1-4: the quick route as the pacer sees it, for the speculative book (FA1-6): spec admission, the quick-route
    /// calls of the last minute, and why a spec would be skipped now. `now` is on this API's clock (the controller's
    /// ProbeClock seconds in the app); nil reads it.
    func quickRouteStatus(now: Double? = nil) -> SpecRouteStatus { quickPacer.routeStatus(now: now) }

    private static func quickSpecSkipped(_ code: String) -> AsterAPIError {
        AsterAPIError(status: -1, code: code, message: "The speculative search was skipped.")
    }

    /// FA1-4: one speculative quick search (see `quickSearch`). Logged: codes and ms only.
    private func speculativeQuickSearch(query: String, timeZone: String,
                                        place: QuickPlace?) async throws -> QuickSearchResult {
        // A spec never falls back to research, so a server without the quick route gets none.
        if quickRouteMissing { throw Self.quickSpecSkipped(Self.quickSpecRouteMissing) }
        guard let body = QuickSearchRequest.body(query: query, timeZone: timeZone, place: place) else {
            throw AsterAPIError.invalidInput("Invalid quick search.")
        }
        let device = try currentDevice()
        let pacer = quickPacer
        // The pacer's verdict and the note of the send are one step, so no other call slips in between.
        if case .skip(let reason) = pacer.admitSpec() { throw Self.quickSpecSkipped(reason.rawValue) }
        let deadline = QuickDeadline.phoneTimeout(query: body["query"]?.stringValue ?? query)
        let log = self.log
        let json: JSONValue
        do {
            json = try await withDeadline(seconds: deadline) {
                try await self.sendJSON(route: QuickSearchRequest.route, method: "POST", body: body, device: device,
                                        timeout: deadline, extraHeaders: [AsterAPI.quickSpecHeader: "1"],
                                        onResponse: { response in
                    let echo = response.value(forHTTPHeaderField: AsterAPI.quickSpecHeader)
                    if echo?.trimmingCharacters(in: .whitespaces) == "1", pacer.noteEcho() {
                        log.log("quick_spec_admission", data: ["via": "echo"])
                    }
                })
            }
        } catch let error as AsterAPIError {
            // A cancel or the deadline closes the request: the server may hold its slot a moment longer.
            pacer.noteSpecEnded(cancelled: [AsterAPIError.cancelled.code, AsterAPIError.timeout.code].contains(error.code))
            if error.status == 404 {
                // No research call. Later specs are not sent, and real calls take today's research path.
                quickRouteMissingFlag.set()
                throw Self.quickSpecSkipped(Self.quickSpecRouteMissing)
            }
            if pacer.noteRefusal(code: error.code, speculative: true) {
                log.log("quick_spec_admission", data: ["via": "refusal", "code": .string(error.code)])
            }
            throw error
        } catch {
            // Only a cancellation gets here (withDeadline's timer task).
            pacer.noteSpecEnded(cancelled: true)
            throw AsterAPIError.cancelled
        }
        pacer.noteSpecEnded(cancelled: false)
        return try parsedQuick(json)
    }

    /// A quick-route answer (his real call's or a spec's), parsed. FA1-7: one that names the server's fast lane
    /// (`FastLane.seen`) stamps `quickFastLaneSeenAt` with the wall-clock time.
    private func parsedQuick(_ json: JSONValue) throws -> QuickSearchResult {
        guard let result = QuickSearchParser.parse(json) else { throw AsterAPIError.invalidResponse }
        if FastLane.seen(in: result) { quickPacer.noteFastLaneSeen(at: Date()) }
        return result
    }

    /// Build B longer look (docs/BUILD_B_PLAN.md §3.3.1, owner T): `POST /api/device/search/longer
    /// {query, timezone[, place]}`, server budget `TaskLimits.longerLookServerBudget`, phone deadline
    /// `TaskLimits.longerLookPhoneDeadline`; the answer has the quick result's shape. STUB (T): throws
    /// `route_missing` so a caller falls back to today's research stream.
    /// Never retried automatically. Logged: route, status, ms (never the query, place or answer).
    func longerLook(query: String, timeZone: String, place: QuickPlace?) async throws -> QuickSearchResult {
        // Build B review fix: one 25 s budget for the whole look, counted from here, so the 404 round trip
        // on the old server is part of it (the router's 26 s backstop never cuts a fallback still in budget).
        let startedAt = ProcessInfo.processInfo.systemUptime
        if longerRouteMissing { return try await longerViaResearch(query: query, timeZone: timeZone, place: place, code: "route_missing",
                                                                   budget: AsterAPI.longerFallbackSeconds) }
        guard let body = QuickSearchRequest.body(query: query, timeZone: timeZone, place: place) else {
            throw AsterAPIError.invalidInput("Invalid longer look.")
        }
        let device = try currentDevice()
        let json: JSONValue
        let deadline = TaskLimits.longerLookPhoneDeadline
        do {
            json = try await withDeadline(seconds: deadline) {
                try await self.sendJSON(route: AsterAPI.longerLookRoute, method: "POST", body: body, device: device,
                                        timeout: deadline)
            }
        } catch let error as AsterAPIError where error.status == 404 {
            longerRouteMissingFlag.set()
            let left = TaskLimits.longerFallbackBudget(elapsed: ProcessInfo.processInfo.systemUptime - startedAt)
            return try await longerViaResearch(query: query, timeZone: timeZone, place: place, code: error.code, budget: left)
        }
        guard let result = QuickSearchParser.parse(json) else { throw AsterAPIError.invalidResponse }
        return result
    }

    /// The old-server fallback: the research stream (with local time), capped at `longerFallbackSeconds`;
    /// after that it fails as `search_timeout`. Logged once per look as `longer_fallback {code}`.
    private func longerViaResearch(query: String, timeZone: String, place: QuickPlace?, code: String,
                                   budget: Double) async throws -> QuickSearchResult {
        log.log("longer_fallback", data: ["code": .string(code), "budget_s": .double((budget * 10).rounded() / 10)])
        do {
            return try await withDeadline(seconds: budget) {
                var done: ResearchResult?
                for try await event in self.researchStream(question: query, local: (timeZone: timeZone, place: place)) {
                    if case .done(let r) = event { done = r }
                }
                guard let done else { throw AsterAPIError(status: 0, code: "no_result", message: "The research returned no answer.") }
                return QuickSearchParser.fromResearch(answer: done.answer, sources: done.sources.map { ($0.title, $0.url) },
                                                      model: done.model, elapsedMs: done.elapsedMs)
            }
        } catch let error as AsterAPIError where error.code == AsterAPIError.timeout.code {
            throw AsterAPIError(status: 504, code: "search_timeout", message: "The longer look took too long.")
        }
    }

    private func quickViaResearch(query: String) async throws -> QuickSearchResult {
        var done: ResearchResult?
        for try await event in researchStream(question: query) {
            if case .done(let r) = event { done = r }
        }
        guard let done else { throw AsterAPIError(status: 0, code: "no_result", message: "The research returned no answer.") }
        return QuickSearchParser.fromResearch(answer: done.answer, sources: done.sources.map { ($0.title, $0.url) },
                                              model: done.model, elapsedMs: done.elapsedMs)
    }

    /// Runs `body` with a total deadline (URLRequest.timeoutInterval is only an idle timeout):
    /// at the deadline the work is cancelled and `.timeout` is thrown.
    private func withDeadline<T: Sendable>(seconds: Double, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw AsterAPIError.timeout }
            guard let value = first else { throw AsterAPIError.timeout }
            return value
        }
    }

    // MARK: Weather (Build A A8; BUILD_A_PLAN D5)

    /// `POST /api/device/context/weather {city, country, timezone}` with an 8 s total deadline. The city
    /// (never coordinates) goes to aster-api, which asks Open-Meteo. Throws `AsterAPIError` (404 = an old
    /// server without the route). Logged: route, status, ms (never the city or the reading).
    func weather(city: String, country: String, timeZone: String, celsius: Bool) async throws -> WeatherReading {
        guard let body = WeatherWire.body(city: city, country: country, timeZone: timeZone) else {
            throw AsterAPIError.invalidInput("Invalid place.")
        }
        let device = try currentDevice()
        let json = try await withDeadline(seconds: AsterAPI.weatherDeadlineSeconds) {
            try await self.sendJSON(route: WeatherWire.route, method: "POST", body: body, device: device,
                                    timeout: AsterAPI.weatherDeadlineSeconds)
        }
        guard let reading = WeatherWire.parse(json, celsius: celsius, now: Date()) else { throw AsterAPIError.invalidResponse }
        return reading
    }

    // MARK: Saved notes

    func savedList() async throws -> AssistantSnapshot {
        let device = try currentDevice()
        let json = try await sendJSON(route: "/api/device/assistant", method: "GET", body: nil, device: device, timeout: 12)
        return try AsterAPI.parseSnapshot(json)
    }

    /// Saves a note. Only call when the user explicitly asked to remember/save.
    /// Title is clipped to 120 characters and text to 6000 UTF-8 bytes.
    func saveNote(title: String, text: String, requestId: UUID = UUID()) async throws -> SaveNoteResponse {
        let cleanTitle = String(AsterAPI.cleanText(title).trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        let cleanBody = AsterAPI.clipUTF8(AsterAPI.cleanText(text, keepNewlines: true), maxBytes: 6000)
        guard !cleanTitle.isEmpty, !cleanBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AsterAPIError.invalidInput("The note is empty.")
        }
        let id = requestId.uuidString.lowercased()
        let device = try currentDevice()
        let json = try await sendJSON(route: "/api/device/assistant/save", method: "POST",
                                      body: ["requestId": .string(id), "title": .string(cleanTitle), "text": .string(cleanBody)],
                                      device: device, timeout: 15)
        guard let savedId = json["id"]?.stringValue else { throw AsterAPIError.invalidResponse }
        let snapshot = try AsterAPI.parseNotes(json["saved"])
        return SaveNoteResponse(id: savedId, saved: snapshot, version: json["version"]?.intValue ?? 0)
    }

    /// Deletes one saved note (memory Forget, or Undo of a save). Never retried automatically.
    /// Returns the remaining notes. Server: `POST /api/device/assistant/delete {id}`.
    func deleteNote(id: String) async throws -> [SavedNote] {
        let device = try currentDevice()
        let json = try await sendJSON(route: "/api/device/assistant/delete", method: "POST",
                                      body: ["id": .string(id)], device: device, timeout: 15)
        return try AsterAPI.parseNotes(json["saved"])
    }

    /// Restores the most recently deleted note (Undo of a Forget). The server refuses with
    /// 409 `undo_unavailable` when a later change prevents it. Never retried automatically.
    func restoreNote(id: String) async throws -> [SavedNote] {
        let device = try currentDevice()
        let json = try await sendJSON(route: "/api/device/assistant/restore", method: "POST",
                                      body: ["id": .string(id)], device: device, timeout: 15)
        return try AsterAPI.parseNotes(json["saved"])
    }

    static func parseSnapshot(_ json: JSONValue) throws -> AssistantSnapshot {
        AssistantSnapshot(enabled: json["enabled"]?.boolValue == true, saved: try parseNotes(json["saved"]),
                          limit: json["limit"]?.intValue ?? 5, version: json["version"]?.intValue ?? 0,
                          configured: json["configured"]?.boolValue)
    }

    static func parseNotes(_ value: JSONValue?) throws -> [SavedNote] {
        guard let items = value?.arrayValue, items.count <= 50 else { throw AsterAPIError.invalidResponse }
        return try items.map { item in
            guard let id = item["id"]?.stringValue, let title = item["title"]?.stringValue, let text = item["text"]?.stringValue
            else { throw AsterAPIError.invalidResponse }
            return SavedNote(id: id, title: title, text: text)
        }
    }

    // MARK: Transport

    /// Internal (not private) so `AsterAPI+Memory.swift` (M1) can call it; coordinator change.
    func currentDevice() throws -> StoredDevice {
        if let testDevice { return testDevice }
        guard let device = tokenStore.load(), !device.isExpired(), device.baseURL == baseURL.absoluteString else {
            throw AsterAPIError.notPaired
        }
        return device
    }

    private func makeRequest(route: String, method: String, body: Data?, device: StoredDevice?, timeout: TimeInterval) throws -> URLRequest {
        guard let url = URL(string: route, relativeTo: baseURL)?.absoluteURL else { throw AsterAPIError.invalidInput("Invalid base URL.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if method == "POST", let originHeader { request.setValue(originHeader, forHTTPHeaderField: "Origin") }
        if let device { request.setValue(device.deviceToken, forHTTPHeaderField: "X-Aster-Device") }
        return request
    }

    /// One JSON request/response. Never retries. Throws sanitized AsterAPIError. Internal (not
    /// private) so `AsterAPI+Memory.swift` (M1) can call it; coordinator change.
    /// Wave 2 cloud bridge (P7, crit S18): `quiet` (the hands events long-poll, about 3 a minute) logs nothing for a 2xx
    /// reply or a cancelled request; any other failure still logs `api_request` (deferred) and `api_response`.
    func sendJSON(route: String, method: String, body: [String: JSONValue]?, device: StoredDevice?,
                          timeout: TimeInterval,
                          extraHeaders: [String: String] = [:],
                          quiet: Bool = false,
                          onResponse: (@Sendable (HTTPURLResponse) -> Void)? = nil) async throws -> JSONValue {
        let data = body.map { JSONValue.object($0).encodedData() }
        var request = try makeRequest(route: route, method: method, body: data, device: device, timeout: timeout)
        for (name, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: name) }
        var requestFields: [String: JSONValue] = ["route": .string(route), "method": .string(method), "body_len": .int(data?.count ?? 0)]
        if let device { requestFields["dev"] = .string(AsterAPI.tokenHashPrefix(device.deviceToken)) }
        let requestLog = requestFields
        if !quiet { log.log("api_request", data: requestLog) }
        let started = ProbeClock.monoNs()
        func done(_ status: Int, _ length: Int, _ code: String?) {
            if quiet {
                if code == nil || code == AsterAPIError.cancelled.code { return }
                log.log("api_request", data: requestLog)
            }
            var fields: [String: JSONValue] = ["route": .string(route), "status": .int(status), "len": .int(length),
                                               "ms": .double(ProbeClock.ms(from: started, to: ProbeClock.monoNs()))]
            if let code { fields["code"] = .string(code) }
            log.log("api_response", data: fields)
        }
        let responseData: Data
        let response: URLResponse
        do {
            (responseData, response) = try await session.data(for: request)
        } catch let error as URLError {
            let mapped: AsterAPIError = switch error.code {
            case .cancelled: .cancelled
            case .timedOut: .timeout
            default: .transport(AsterAPI.sanitize(error.localizedDescription))
            }
            done(0, 0, mapped.code)
            throw mapped
        } catch is CancellationError {
            done(0, 0, "cancelled")
            throw AsterAPIError.cancelled
        } catch {
            done(0, 0, "transport")
            throw AsterAPIError.transport(AsterAPI.sanitize(error.localizedDescription))
        }
        guard let http = response as? HTTPURLResponse else {
            done(-1, responseData.count, "invalid_response")
            throw AsterAPIError.invalidResponse
        }
        onResponse?(http)
        guard (200..<300).contains(http.statusCode) else {
            var error = AsterAPI.decodeError(status: http.statusCode, data: responseData)
            if http.statusCode == 429 {
                error.retryAfter = AsterAPI.retryAfter(header: http.value(forHTTPHeaderField: "Retry-After"),
                                                       body: responseData)
            }
            done(http.statusCode, responseData.count, error.code)
            if let device { handleAuthFailure(error, device: device) }
            throw error
        }
        guard let json = JSONValue.decode(responseData), json.objectValue != nil else {
            done(http.statusCode, responseData.count, "invalid_response")
            throw AsterAPIError.invalidResponse
        }
        done(http.statusCode, responseData.count, nil)
        return json
    }

    /// Clears the stored device when the server says it is no longer usable,
    /// but only if the Keychain still holds the token this request used.
    private func handleAuthFailure(_ error: AsterAPIError, device: StoredDevice) {
        guard error.requiresRepair, tokenStore.load()?.deviceToken == device.deviceToken else { return }
        tokenStore.clear()
        log.log("device_cleared", data: ["status": .int(error.status), "code": .string(error.code)])
    }

    static func decodeError(status: Int, data: Data) -> AsterAPIError {
        let json = JSONValue.decode(data)
        let code = json?["error"]?["code"]?.stringValue ?? json?["code"]?.stringValue ?? "http_\(status)"
        let message = json?["error"]?["message"]?.stringValue ?? "The request could not finish (HTTP \(status))."
        let safeCode = String(code.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }.prefix(64))
        return AsterAPIError(status: status, code: safeCode.isEmpty ? "http_\(status)" : safeCode, message: sanitize(message))
    }

    /// The wait a 429 asks for, in seconds: its Retry-After header in seconds (an HTTP date is not read), or a
    /// retryAfterMs in its body (at the top or in its error), the longer when both; nil when it names none.
    static func retryAfter(header: String?, body: Data) -> Double? {
        let seconds = header.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        let json = JSONValue.decode(body)
        let ms = [json?["retryAfterMs"], json?["error"]?["retryAfterMs"]].lazy.compactMap { value -> Double? in
            switch value {
            case .int(let number)?: return Double(number)
            case .double(let number)?: return number
            default: return nil
            }
        }.first
        return [seconds, ms.map { $0 / 1_000 }].compactMap { $0 }.filter { $0.isFinite && $0 >= 0 }.max()
    }

    // MARK: Text helpers

    static func isCapability(_ value: String) -> Bool {
        (32...128).contains(value.count) && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    /// Bounded, control-character-free message for UI/logs.
    static func sanitize(_ text: String, limit: Int = 240) -> String {
        String(cleanText(text).prefix(limit))
    }

    /// Replaces control characters (and, unless kept, newlines/tabs) with spaces.
    static func cleanText(_ text: String, keepNewlines: Bool = false) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar -> Unicode.Scalar in
            if keepNewlines && (scalar == "\n" || scalar == "\r" || scalar == "\t") { return scalar }
            if scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) { return " " }
            return scalar
        }))
    }

    static func clipUTF8(_ text: String, maxBytes: Int) -> String {
        if text.utf8.count <= maxBytes { return text }
        var result = ""
        var size = 0
        for character in text {
            let length = String(character).utf8.count
            if size + length > maxBytes { break }
            result.append(character)
            size += length
        }
        return result
    }
}

/// Minimal SSE frame parser (`event:` / `data:` lines, blank line ends a frame).
struct SSEParser: Sendable {
    struct Frame: Sendable, Equatable {
        var event: String?
        var data: String
    }

    private var event: String?
    private var dataLines: [String] = []

    /// Feeds one line without its terminator; returns a frame on a blank line.
    mutating func feed(line: String) throws -> Frame? {
        if line.isEmpty { return flush() }
        if line.hasPrefix(":") { return nil }
        if line.hasPrefix("data:") {
            var value = line.dropFirst(5)
            if value.first == " " { value = value.dropFirst() }
            dataLines.append(String(value))
        } else if line.hasPrefix("event:") {
            event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    mutating func flush() -> Frame? {
        defer { event = nil; dataLines.removeAll() }
        guard !dataLines.isEmpty else { return nil }
        return Frame(event: event, data: dataLines.joined(separator: "\n"))
    }
}

/// Thread-safe one-way flag (used to tell a deadline cancel from a caller cancel).
/// The `Server-Timing` upstream duration seen inside the request closure.
final class UpstreamTimingBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Double?
    var value: Double? { lock.withLock { _value } }
    func set(_ v: Double?) { lock.withLock { _value = v } }
}

/// One voice/call attempt as the phone saw it (no device id, SDP or call id).
struct VoiceCallTiming: Sendable, Equatable {
    let at: Date
    let status: Int
    let code: String
    let totalMs: Double
    let upstreamMs: Double?
}

/// Ring of the last 5 voice/call attempts (Developer Diagnostics).
final class VoiceCallTimingLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [VoiceCallTiming] = []
    var recent: [VoiceCallTiming] { lock.withLock { items } }
    func append(_ t: VoiceCallTiming) {
        lock.withLock {
            items.append(t)
            if items.count > 5 { items.removeFirst(items.count - 5) }
        }
    }
}

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

/// Wave 2 fast answers FA1-4 (design §5.2 "Pacer", §5.5, critique A1): AsterAPI's `QuickRoutePacer` (pure,
/// SpeculativeLookup.swift) behind a lock, with the monotonic clock and the sleep it runs on (the hosted tests pass a
/// hand-moved clock). Every decision is the pacer's, its rule that no spec is sent while a real call waits (for its
/// release time or its one retry) included; the box reads the clock, notes each send, refusal or wait in the same step
/// as the decision, and waits. A real call counts as waiting from its retry wait until the step that notes its resend
/// (`releaseReal(afterRetry: true)`), so no spec slips in between. FA1-7 keeps the fast lane's last-seen stamp here
/// too, read-only for Developer › Fast answers; the pacer never reads it.
final class QuickRoutePacerBox: @unchecked Sendable {
    /// The controller's clock: ProbeClock seconds (CLOCK_UPTIME_RAW).
    static let monotonicNow: @Sendable () -> Double = { Double(ProbeClock.monoNs()) / 1e9 }
    static let taskSleep: @Sendable (Double) async throws -> Void = { seconds in
        try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }

    private let lock = NSLock()
    private var pacer = QuickRoutePacer()
    /// FA1-7: the wall-clock time a quick answer last named the fast lane (nil: not seen on this app run).
    private var fastLaneSeen: Date?
    private let clock: @Sendable () -> Double
    private let sleeper: @Sendable (Double) async throws -> Void

    init(clock: @escaping @Sendable () -> Double = QuickRoutePacerBox.monotonicNow,
         sleep: @escaping @Sendable (Double) async throws -> Void = QuickRoutePacerBox.taskSleep) {
        self.clock = clock
        self.sleeper = sleep
    }

    var specAdmission: Bool { lock.withLock { pacer.specAdmission } }

    var fastLaneSeenAt: Date? { lock.withLock { fastLaneSeen } }

    /// FA1-7: a quick answer named the fast lane at `date`. The stamp never moves back (answers can land out of order).
    func noteFastLaneSeen(at date: Date) {
        lock.withLock { fastLaneSeen = max(fastLaneSeen ?? date, date) }
    }

    /// The pacer's route status at `now` (nil: the box's clock); a spec is also `.paced` while a real call waits.
    func routeStatus(now: Double? = nil) -> SpecRouteStatus {
        lock.withLock { pacer.routeStatus(now: now ?? clock()) }
    }

    /// A spec: the pacer's verdict and, when it may go, the note of its send, in one step.
    func admitSpec() -> QuickRoutePacer.SpecDecision {
        lock.withLock {
            let t = clock()
            let decision = pacer.allowSpec(now: t)
            if decision == .send { pacer.noteSent(speculative: true, at: t) }
            return decision
        }
    }

    /// A real call: waits the pacer's `delayForReal` (0 before any spec and with spec admission, so no sleep at all),
    /// then notes its send. `paced` is the time it waited, nil when it did not. `afterRetry`: this is the call's one
    /// retry, which has counted as waiting since `waitForRetry`; it stops waiting in the step that notes its send. A
    /// cancelled wait throws `.cancelled`.
    func releaseReal(afterRetry: Bool = false) async throws -> (sentAt: Double, paced: Double?) {
        let (askedAt, wait) = lock.withLock { () -> (Double, Double) in
            let t = clock()
            let wait = pacer.delayForReal(now: t)
            if wait > 0 {
                if !afterRetry { pacer.noteRealWaiting() }  // a retry already counts as waiting
            } else if afterRetry {
                pacer.noteRealReleased(at: t)
            } else {
                pacer.noteSent(speculative: false, at: t)
            }
            return (t, wait)
        }
        guard wait > 0 else { return (askedAt, nil) }
        do {
            try await sleeper(wait)
        } catch {
            lock.withLock { pacer.noteRealWaitCancelled() }
            throw AsterAPIError.cancelled
        }
        let sentAt = lock.withLock { () -> Double in
            let t = clock()
            pacer.noteRealReleased(at: t)
            return t
        }
        return (sentAt, sentAt - askedAt)
    }

    /// The wait before a real call's one retry. The call counts as waiting from here until its resend is noted, so no
    /// spec goes out meanwhile or in between: the caller's next step is `releaseReal(afterRetry: true)`. A cancelled
    /// wait stops counting at once and throws `.cancelled`.
    func waitForRetry(_ seconds: Double) async throws {
        lock.withLock { pacer.noteRealWaiting() }
        do {
            try await sleeper(seconds)
        } catch {
            lock.withLock { pacer.noteRealWaitCancelled() }
            throw AsterAPIError.cancelled
        }
    }

    /// A speculative response echoed X-Aster-Spec: 1. True when that turned spec admission on.
    @discardableResult
    func noteEcho() -> Bool {
        lock.withLock {
            let had = pacer.specAdmission
            pacer.noteEcho()
            return !had
        }
    }

    /// A quick-route call was refused with `code`. True when that turned spec admission on (a quick_spec_* code).
    @discardableResult
    func noteRefusal(code: String, speculative: Bool) -> Bool {
        lock.withLock {
            let had = pacer.specAdmission
            pacer.noteRefusal(code: code, speculative: speculative, at: clock())
            return !had && pacer.specAdmission
        }
    }

    /// A spec's request ended: it returned, or the phone closed it (`cancelled`: a cancel or the deadline).
    func noteSpecEnded(cancelled: Bool) {
        lock.withLock { pacer.noteSpecEnded(cancelled: cancelled, at: clock()) }
    }

    /// A real call sent at `sentAt` was refused with `code`: noted, and the delay before its one retry, or nil. The
    /// pacer gives one only for a refusal a spec caused, and never once the call has been retried.
    func retryDelay(afterRealRefusal code: String, sentAt: Double, alreadyRetried: Bool) -> Double? {
        lock.withLock {
            let t = clock()
            pacer.noteRefusal(code: code, speculative: false, at: t)
            return pacer.retryDelay(forRealRefusal: code, sentAt: sentAt, now: t, alreadyRetried: alreadyRetried)
        }
    }

    /// Whole ms, for the logs.
    static func ms(_ seconds: Double) -> Int { Int((seconds * 1000).rounded()) }
}
