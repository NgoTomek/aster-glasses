// Cloud bridge (docs/cloud-bridge/WIRE.md §1, §4, §7; design §5.1, §10; crits S18, S19; wave-2 build plan step P7): the
// phone's client for aster-api's hands lane, the device routes of WIRE §4 on `sendJSON`.
//
// - Bodies are built and replies read by HandsWire (Conversation/Logic/HandsTypes.swift): exactly WIRE.md's keys, null
//   when unset, every limit checked again. A body the server would refuse never leaves the phone (invalid_input).
// - Every call sends the device token (X-Aster-Device) and, on a POST, the companion Origin (`makeRequest`). One attempt
//   per call, never retried here: the pump and the coordinator decide what to try again.
// - Lane missing (WIRE §1): a server without the lane answers a hands GET with 404 not_found and a hands POST with
//   403 device_scope (unknown POSTs reach its companion-token check). Either sets `handsLaneMissing` for this app run.
//   device_scope is not a repair code, so the device token is kept and nothing says "Pair again". The lane's own 404s
//   (job_not_found, ref_not_found, pairing_not_found) mean what they say. Any 2xx from a hands route clears the flag,
//   so the probe at the next foreground or conversation start finds a morning deploy without a relaunch (crit S19).
// - The events long-poll waits the server's hold plus 10 s, and logs nothing for a 2xx page (crit S18: `quiet`); its
//   errors still log api_request and api_response.
// Nothing here has run against a server with the lane: the server in use on 23 October has none, and the switch
// (`flagHands`) ships off, so nothing calls these yet.

import Foundation

/// The hands lane's device routes (WIRE §4). AsterAPI conforms; the coordinator's tests use fakes.
protocol HandsAPIClient: AnyObject, Sendable {
    /// The server has no hands lane, as far as this app run knows (WIRE §1). Cleared by any hands 2xx.
    var handsLaneMissing: Bool { get }
    func handsStatus() async throws -> HandsStatusReply
    /// The reply's job carries the phone's own copy (clientJobId, request and heard words, as sent).
    func handsCreateJob(_ request: HandsCreateRequest) async throws -> HandsCreateReply
    /// `includeClosed`: also the jobs closed in the last 24 h (open=0), as a resync needs.
    func handsJobs(includeClosed: Bool) async throws -> HandsJobsReply
    /// The long-poll: `wait` is held to 0-20 s; the request allows wait + 10 s.
    func handsEvents(after cursor: Int, wait seconds: Int) async throws -> HandsEventsPage
    func handsDecideQuestion(jobId: String, ref: String, choice: Int?, text: String?, source: HandsDecisionSource,
                             clientId: String) async throws
    func handsDecideConfirm(jobId: String, ref: String, decision: HandsConfirmDecision, source: HandsDecisionSource,
                            shownMs: Int, clientId: String) async throws
    func handsSteer(jobId: String, text: String, extend: Bool, clientId: String) async throws -> HandsSteerReply
    func handsCancel(jobId: String, clientId: String) async throws -> HandsCancelReply
    func handsStopAll(source: HandsStopSource, clientId: String) async throws -> HandsStopAllReply
    func handsResume(clientId: String) async throws -> HandsResumeReply
    func handsPairClaim(code: String) async throws -> HandsPairClaimReply
    func handsPairApprove(code: String, approve: Bool) async throws -> HandsPairApproveReply
    func handsBridges() async throws -> [HandsBridgeRow]
    func handsRevoke(bridgeId: String) async throws
}

/// The app run's "no lane" flag: set by a lane-missing answer, cleared by any hands 2xx. Never persisted (HandsStore
/// keeps the last probe's answer with its time instead).
final class HandsLaneFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var missing = false

    var isSet: Bool { lock.withLock { missing } }
    func set() { lock.withLock { missing = true } }
    func clear() { lock.withLock { missing = false } }
}

extension AsterAPI: HandsAPIClient {
    static let handsStatusRoute = "/api/device/hands/status"
    static let handsJobsRoute = "/api/device/hands/jobs"
    static let handsEventsRoute = "/api/device/hands/events"
    static let handsDecideRoute = "/api/device/hands/decide"
    static let handsSteerRoute = "/api/device/hands/steer"
    static let handsCancelRoute = "/api/device/hands/cancel"
    static let handsStopAllRoute = "/api/device/hands/stop_all"
    static let handsResumeRoute = "/api/device/hands/resume"
    static let handsPairClaimRoute = "/api/device/hands/pair/claim"
    static let handsPairApproveRoute = "/api/device/hands/pair/approve"
    static let handsBridgesRoute = "/api/device/hands/bridges"
    static let handsRevokeRoute = "/api/device/hands/bridges/revoke"

    /// Reads (status, jobs, bridges) and actions.
    static let handsReadTimeout: TimeInterval = 12
    static let handsActionTimeout: TimeInterval = 15
    /// The events request allows the server's hold plus this (design §5.1: wait + 10 s).
    static let handsEventsSlack: TimeInterval = 10
    /// The lane's own 404s mean what they say (WIRE §1, §7); any other 404 on a hands route is a server without it.
    static let handsLaneOwn404Codes: Set<String> = ["job_not_found", "ref_not_found", "pairing_not_found"]

    var handsLaneMissing: Bool { handsLane.isSet }

    /// WIRE §1: a 404 that isn't one of the lane's own, from any hands route; or a 403 device_scope from a hands POST.
    /// A GET answered 403 device_scope is a lane server seeing a stray header, which this phone never sends.
    static func isHandsLaneMissing(_ error: AsterAPIError, method: String) -> Bool {
        if error.status == 404 { return !handsLaneOwn404Codes.contains(error.code) }
        return method == "POST" && error.status == 403 && error.code == "device_scope"
    }

    // MARK: Reads

    func handsStatus() async throws -> HandsStatusReply {
        let json = try await handsSend(Self.handsStatusRoute, method: "GET", body: nil, timeout: Self.handsReadTimeout)
        guard let reply = HandsWire.statusReply(json) else { throw AsterAPIError.invalidResponse }
        return reply
    }

    func handsJobs(includeClosed: Bool) async throws -> HandsJobsReply {
        let route = Self.handsJobsRoute + (includeClosed ? "?open=0" : "?open=1")
        let json = try await handsSend(route, method: "GET", body: nil, timeout: Self.handsReadTimeout)
        guard let reply = HandsWire.jobsReply(json) else { throw AsterAPIError.invalidResponse }
        return reply
    }

    func handsEvents(after cursor: Int, wait seconds: Int) async throws -> HandsEventsPage {
        let wait = min(max(seconds, 0), HandsLimits.Poll.deviceWaitMaxSec)
        let route = Self.handsEventsRoute + "?after=\(max(cursor, 0))&wait=\(wait)"
        let json = try await handsSend(route, method: "GET", body: nil, timeout: Double(wait) + Self.handsEventsSlack,
                                       quiet: true)
        guard let page = HandsWire.eventsPage(json) else { throw AsterAPIError.invalidResponse }
        return page
    }

    func handsBridges() async throws -> [HandsBridgeRow] {
        let json = try await handsSend(Self.handsBridgesRoute, method: "GET", body: nil, timeout: Self.handsReadTimeout)
        guard let rows = HandsWire.bridgesReply(json) else { throw AsterAPIError.invalidResponse }
        return rows
    }

    // MARK: Actions

    func handsCreateJob(_ request: HandsCreateRequest) async throws -> HandsCreateReply {
        guard let body = HandsWire.createBody(request) else { throw AsterAPIError.invalidInput("The machine job is not valid.") }
        let json = try await handsSend(Self.handsJobsRoute, method: "POST", body: body, timeout: Self.handsActionTimeout)
        guard var reply = HandsWire.createReply(json) else { throw AsterAPIError.invalidResponse }
        // JobView leaves the request and the heard words out (WIRE §6): the phone keeps the copy it sent.
        reply.job.clientJobId = request.clientJobId
        reply.job.request = body["request"]?.stringValue
        reply.job.heard = (body["heard"]?.arrayValue ?? []).compactMap(\.stringValue)
        return reply
    }

    func handsDecideQuestion(jobId: String, ref: String, choice: Int?, text: String?, source: HandsDecisionSource,
                             clientId: String) async throws {
        guard let body = HandsWire.decideQuestionBody(jobId: jobId, ref: ref, choice: choice, text: text, source: source,
                                                      clientId: clientId)
        else { throw AsterAPIError.invalidInput("The answer is not valid.") }
        try await handsAction(Self.handsDecideRoute, body: body)
    }

    func handsDecideConfirm(jobId: String, ref: String, decision: HandsConfirmDecision, source: HandsDecisionSource,
                            shownMs: Int, clientId: String) async throws {
        guard let body = HandsWire.decideConfirmBody(jobId: jobId, ref: ref, decision: decision, source: source,
                                                     shownMs: shownMs, clientId: clientId)
        else { throw AsterAPIError.invalidInput("The decision is not valid.") }
        try await handsAction(Self.handsDecideRoute, body: body)
    }

    func handsSteer(jobId: String, text: String, extend: Bool, clientId: String) async throws -> HandsSteerReply {
        guard let body = HandsWire.steerBody(jobId: jobId, text: text, extend: extend, clientId: clientId) else {
            throw AsterAPIError.invalidInput("The message is not valid.")
        }
        let json = try await handsSend(Self.handsSteerRoute, method: "POST", body: body, timeout: Self.handsActionTimeout)
        guard let reply = HandsWire.steerReply(json) else { throw AsterAPIError.invalidResponse }
        return reply
    }

    func handsCancel(jobId: String, clientId: String) async throws -> HandsCancelReply {
        guard let body = HandsWire.cancelBody(jobId: jobId, clientId: clientId) else {
            throw AsterAPIError.invalidInput("The job is not valid.")
        }
        let json = try await handsSend(Self.handsCancelRoute, method: "POST", body: body, timeout: Self.handsActionTimeout)
        guard let reply = HandsWire.cancelReply(json) else { throw AsterAPIError.invalidResponse }
        return reply
    }

    func handsStopAll(source: HandsStopSource, clientId: String) async throws -> HandsStopAllReply {
        guard let body = HandsWire.stopAllBody(clientId: clientId, source: source) else {
            throw AsterAPIError.invalidInput("The request is not valid.")
        }
        let json = try await handsSend(Self.handsStopAllRoute, method: "POST", body: body, timeout: Self.handsActionTimeout)
        guard let reply = HandsWire.stopAllReply(json) else { throw AsterAPIError.invalidResponse }
        return reply
    }

    func handsResume(clientId: String) async throws -> HandsResumeReply {
        guard let body = HandsWire.resumeBody(clientId: clientId) else {
            throw AsterAPIError.invalidInput("The request is not valid.")
        }
        let json = try await handsSend(Self.handsResumeRoute, method: "POST", body: body, timeout: Self.handsActionTimeout)
        guard let reply = HandsWire.resumeReply(json) else { throw AsterAPIError.invalidResponse }
        return reply
    }

    func handsPairClaim(code: String) async throws -> HandsPairClaimReply {
        guard let body = HandsWire.pairClaimBody(code: code) else { throw AsterAPIError.invalidInput("The code has 6 digits.") }
        let json = try await handsSend(Self.handsPairClaimRoute, method: "POST", body: body, timeout: Self.handsActionTimeout)
        guard let reply = HandsWire.pairClaimReply(json) else { throw AsterAPIError.invalidResponse }
        return reply
    }

    func handsPairApprove(code: String, approve: Bool) async throws -> HandsPairApproveReply {
        guard let body = HandsWire.pairApproveBody(code: code, approve: approve) else {
            throw AsterAPIError.invalidInput("The code has 6 digits.")
        }
        let json = try await handsSend(Self.handsPairApproveRoute, method: "POST", body: body,
                                       timeout: Self.handsActionTimeout)
        guard let reply = HandsWire.pairApproveReply(json) else { throw AsterAPIError.invalidResponse }
        return reply
    }

    func handsRevoke(bridgeId: String) async throws {
        guard let body = HandsWire.revokeBody(bridgeId: bridgeId) else {
            throw AsterAPIError.invalidInput("The machine is not valid.")
        }
        try await handsAction(Self.handsRevokeRoute, body: body)
    }

    // MARK: Transport

    /// A POST answered `{"ok":true}`.
    private func handsAction(_ route: String, body: JSONValue) async throws {
        let json = try await handsSend(route, method: "POST", body: body, timeout: Self.handsActionTimeout)
        guard HandsWire.isOK(json) else { throw AsterAPIError.invalidResponse }
    }

    /// One hands call: the lane flag follows the answer (WIRE §1).
    private func handsSend(_ route: String, method: String, body: JSONValue?, timeout: TimeInterval,
                           quiet: Bool = false) async throws -> JSONValue {
        let device = try currentDevice()
        do {
            let json = try await sendJSON(route: route, method: method, body: body?.objectValue, device: device,
                                          timeout: timeout, quiet: quiet)
            handsLane.clear()
            return json
        } catch let error as AsterAPIError {
            if Self.isHandsLaneMissing(error, method: method) { handsLane.set() }
            throw error
        }
    }
}
