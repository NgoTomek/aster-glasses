// Wave 2 cloud bridge (docs/cloud-bridge/WIRE.md §1, §4; design §5.4, §5.11, §10; crits S18, S19, S20; build plan step
// P7): the phone's hands client, store and event pump in the Debug app, against a stub server (no network, synthetic
// values only). Nothing here proves anything about aster-api's lane, the bridge, the phone in a pocket or the glasses.
// - A server without the lane: GET status answers 404 and every hands POST 403
//   device_scope. Both mean "lane missing", never "pair again"; the lane is probed again at the next trigger.
// - Every route sends exactly WIRE.md's keys, X-Aster-Device on every call and Origin on POSTs.
// - The events long-poll waits wait + 10 s and logs nothing for a 2xx page; the pump logs hands_poll only for
//   non-empty pages and errors, backs off 2/4/8/15/30 s, takes a snapshot on resync or a gap, and stops on a repair code.
// - The events poll has a bucket of its own (WIRE §3, §4): the pump waits a second after any page that came back in
//   under a second, a page's retryAfterMs (at most 30 s), and what a 429 asks (Retry-After, at most 60 s).
// - voice/call sends `hands` only when asked, and drops it first on a 400 (the newest value), for the rest of the run.

import XCTest
@testable import AsterPocket

// MARK: - Canned bodies (synthetic)

private enum HandsBodies {
    static let notFound = #"{"error":{"code":"not_found","message":"That resource is not available."}}"#
    static let deviceScope =
        #"{"error":{"code":"device_scope","message":"This device connection cannot use companion tools."}}"#
    static let invalidRequest = #"{"error":{"code":"invalid_request","message":"Unknown field."}}"#
    static let unavailable = #"{"error":{"code":"connection_unavailable","message":"Try later."}}"#
    static let machine = #"{"state":"online","bridgeId":"b_0123456789ab","name":"aster-machine","runtime":"openclaw","#
        + #""version":"1.0.0","runtimeVersion":"2026.10.6","gateway":"up","admin":true,"update":"ok","#
        + #""updateAt":"2026-10-25T04:02:00.000Z","lastSeen":"2026-10-25T08:59:50.000Z"}"#
    static let status = #"{"lane":1,"halted":false,"open":0,"upSeq":5,"machine":"# + machine
        + #","limits":{"maxOpen":5,"maxRunning":3}}"#
    static let jobView = #"{"jobId":"j_00000000000000a1","no":1,"state":"queued","kind":"prices","label":"Flights WAW","#
        + #""understood":"LON → WAW · Mon 2 Nov · direct","createdAt":"2026-10-25T09:00:00.000Z","startedAt":null,"#
        + #""closedAt":null,"lastStep":null,"found":[],"pending":null,"result":null,"error":null,"#
        + #""limits":{"softSec":20,"wrapSec":45,"hardSec":60,"extended":false}}"#
    static let emptyPage = #"{"events":[],"next":0,"resync":false,"halted":false,"machine":null,"retryAfterMs":null}"#
    static let voiceAnswer = #"{"sdp":"v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\n","callId":"rtc_test","#
        + #""model":"gpt-realtime-2.1-mini","maxSessionSeconds":600}"#
}

// MARK: - The stub server

/// One request as the stub server saw it.
private struct HandsSeen: @unchecked Sendable {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: [String: Any]?
    let timeout: TimeInterval

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    var bodyKeys: Set<String> { Set(body?.keys.map { $0 } ?? []) }
}

/// The stub's reply to one request; nil holds the request open until the caller cancels it.
private struct HandsReply: Sendable {
    let status: Int
    let body: String
    let headers: [String: String]
    init(_ status: Int, _ body: String, headers: [String: String] = [:]) {
        self.status = status
        self.body = body
        self.headers = headers
    }
}

private typealias HandsHandler = @Sendable (HandsSeen) -> HandsReply?

private final class HandsStubServer: @unchecked Sendable {
    static let shared = HandsStubServer()
    private let lock = NSLock()
    private var seen: [HandsSeen] = []
    private var handler: HandsHandler = { _ in nil }

    func reset(_ handler: @escaping HandsHandler) {
        lock.withLock {
            seen = []
            self.handler = handler
        }
    }

    func handle(_ request: HandsSeen) -> HandsReply? {
        let current = lock.withLock { () -> HandsHandler in
            seen.append(request)
            return handler
        }
        return current(request)
    }

    var requests: [HandsSeen] { lock.withLock { seen } }
}

private final class HandsStubURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        var query: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let body = Self.bodyData(request).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let seen = HandsSeen(method: request.httpMethod ?? "GET", path: url.path, query: query,
                             headers: request.allHTTPHeaderFields ?? [:], body: body, timeout: request.timeoutInterval)
        guard let reply = HandsStubServer.shared.handle(seen),
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"].merging(reply.headers) { $1 })
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession hands a custom protocol the body as a stream.
    static func bodyData(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

// MARK: - Recorders

private final class HandsProbeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [ProbeRecord] = []
    func append(_ record: ProbeRecord) { lock.withLock { records.append(record) } }
    var all: [ProbeRecord] { lock.withLock { records } }
    func events(_ name: String) -> [ProbeRecord] { all.filter { $0.ev == name } }
}

private final class HandsSleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var delays: [Double] = []
    func append(_ seconds: Double) { lock.withLock { delays.append(seconds) } }
    var all: [Double] { lock.withLock { delays } }
}

private final class HandsCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var flags: Set<String> = []
    func next(_ key: String) -> Int {
        lock.withLock {
            counts[key, default: 0] += 1
            return counts[key, default: 0]
        }
    }
    func set(_ flag: String) { _ = lock.withLock { flags.insert(flag) } }
    func isSet(_ flag: String) -> Bool { lock.withLock { flags.contains(flag) } }
}

// MARK: - A scripted HandsAPIClient (the pump's backoff, resync and repair stop)

private final class ScriptedHandsAPI: HandsAPIClient, @unchecked Sendable {
    enum Step {
        case page(HandsEventsPage)
        /// A page the server held this long first (a long-poll that waited for its event).
        case slowPage(HandsEventsPage, seconds: Double)
        case error(AsterAPIError)
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var snapshots: [HandsJobsReply]
    private var afters: [Int] = []
    private var snapshotCalls = 0
    private var laneMissing = false

    init(steps: [Step], snapshots: [HandsJobsReply]) {
        self.steps = steps
        self.snapshots = snapshots
    }

    var eventAfters: [Int] { lock.withLock { afters } }
    var snapshotCount: Int { lock.withLock { snapshotCalls } }
    var stepsLeft: Int { lock.withLock { steps.count } }
    var handsLaneMissing: Bool { lock.withLock { laneMissing } }

    func handsEvents(after cursor: Int, wait seconds: Int) async throws -> HandsEventsPage {
        let step: Step? = lock.withLock {
            afters.append(cursor)
            return steps.isEmpty ? nil : steps.removeFirst()
        }
        switch step {
        case .page(let page)?:
            return page
        case .slowPage(let page, let seconds)?:
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return page
        case .error(let error)?:
            if error.status == 404 { lock.withLock { laneMissing = true } }
            throw error
        case nil:
            // The script is over: hold the poll open until the pump is stopped.
            try await Task.sleep(nanoseconds: 3_600_000_000_000)
            throw AsterAPIError.cancelled
        }
    }

    func handsJobs(includeClosed: Bool) async throws -> HandsJobsReply {
        try lock.withLock {
            snapshotCalls += 1
            guard includeClosed, !snapshots.isEmpty else { throw AsterAPIError.invalidResponse }
            return snapshots.removeFirst()
        }
    }

    func handsStatus() async throws -> HandsStatusReply { throw AsterAPIError.invalidResponse }
    func handsCreateJob(_ request: HandsCreateRequest) async throws -> HandsCreateReply { throw AsterAPIError.invalidResponse }
    func handsDecideQuestion(jobId: String, ref: String, choice: Int?, text: String?, source: HandsDecisionSource,
                             clientId: String) async throws { throw AsterAPIError.invalidResponse }
    func handsDecideConfirm(jobId: String, ref: String, decision: HandsConfirmDecision, source: HandsDecisionSource,
                            shownMs: Int, clientId: String) async throws { throw AsterAPIError.invalidResponse }
    func handsSteer(jobId: String, text: String, extend: Bool, clientId: String) async throws -> HandsSteerReply {
        throw AsterAPIError.invalidResponse
    }
    func handsCancel(jobId: String, clientId: String) async throws -> HandsCancelReply { throw AsterAPIError.invalidResponse }
    func handsStopAll(source: HandsStopSource, clientId: String) async throws -> HandsStopAllReply {
        throw AsterAPIError.invalidResponse
    }
    func handsResume(clientId: String) async throws -> HandsResumeReply { throw AsterAPIError.invalidResponse }
    func handsPairClaim(code: String) async throws -> HandsPairClaimReply { throw AsterAPIError.invalidResponse }
    func handsPairApprove(code: String, approve: Bool) async throws -> HandsPairApproveReply {
        throw AsterAPIError.invalidResponse
    }
    func handsBridges() async throws -> [HandsBridgeRow] { throw AsterAPIError.invalidResponse }
    func handsRevoke(bridgeId: String) async throws { throw AsterAPIError.invalidResponse }
}

// MARK: - The tests

@MainActor
final class HandsAPIHostTests: XCTestCase {
    private let baseURL = URL(string: "https://stub.aster.invalid/")!
    private let token = "test-token-hands"
    /// 2026-10-25T09:00:00Z.
    private let t0 = Date(timeIntervalSince1970: 1_792_918_800)
    private let jobId = "j_00000000000000a1"

    override func tearDown() {
        HandsStubServer.shared.reset { _ in nil }
        super.tearDown()
    }

    // MARK: Lane missing

    func testStatus404SetsLaneMissingAndIsReprobed() async throws {
        let counter = HandsCounter()
        HandsStubServer.shared.reset { seen in
            guard seen.path == AsterAPI.handsStatusRoute else { return HandsReply(500, "{}") }
            return counter.isSet("lane") ? HandsReply(200, HandsBodies.status) : HandsReply(404, HandsBodies.notFound)
        }
        let (api, recorder) = makeAPI()
        do {
            _ = try await api.handsStatus()
            XCTFail("a server without the lane answers 404")
        } catch let error as AsterAPIError {
            XCTAssertEqual(error.status, 404)
            XCTAssertEqual(error.code, "not_found")
            XCTAssertFalse(error.requiresRepair, "lane missing is never Pair again")
        }
        XCTAssertTrue(api.handsLaneMissing)

        let directory = tempDirectory("probe")
        var now = t0
        let store = HandsStore(directory: directory, log: nil, clock: { now })
        var uptime = 1_000.0
        let pump = HandsEventPump(api: api, store: store, log: probeLog(recorder), sleep: { _ in }, uptime: { uptime })
        let missing = await pump.probe(.launch, flagHands: true)
        XCTAssertEqual(missing, .laneMissing)
        XCTAssertFalse(pump.laneAvailable)
        XCTAssertEqual(store.snapshot.lane, HandsRememberedLane(available: false, at: t0))

        // Crit S19: a foreground within 30 s shares the last probe; with the switch off nothing is probed at all.
        uptime += 10
        let shared = await pump.probe(.foreground, flagHands: true)
        XCTAssertEqual(shared, .skipped)
        let off = await pump.probe(.conversationStart, flagHands: false)
        XCTAssertEqual(off, .skipped)
        XCTAssertEqual(HandsStubServer.shared.requests.count, 2, "the direct call and the launch probe only")

        // The morning deploy: the next foreground probes again (a 404 earlier in the run never stops it) and finds it.
        counter.set("lane")
        uptime += 40
        now = t0.addingTimeInterval(50)
        let found = await pump.probe(.foreground, flagHands: true)
        XCTAssertEqual(found, .available)
        XCTAssertFalse(api.handsLaneMissing, "a status answer clears the run's flag")
        XCTAssertTrue(pump.laneAvailable)
        XCTAssertTrue(pump.machinePaired)
        XCTAssertEqual(store.state.machine?.state, .online)
        XCTAssertEqual(store.snapshot.lane, HandsRememberedLane(available: true, at: now))
        XCTAssertTrue(store.snapshot.everPaired)
        XCTAssertEqual(recorder.events("hands_status").compactMap { $0.data["lane"]?.stringValue }, ["missing", "ok"])
        XCTAssertEqual(recorder.events("hands_status").last?.data["machine"]?.stringValue, "online")

        // A cold start (a new app run) reads the remembered lane, so its first voice call needs no probe; a day later
        // the memory has expired and only a probe can say.
        store.saveNow()
        let (coldAPI, _) = makeAPI()
        let later = now.addingTimeInterval(3_600)
        let cold = HandsStore(directory: directory, log: nil, clock: { later })
        let coldPump = HandsEventPump(api: coldAPI, store: cold, log: probeLog(HandsProbeRecorder()), sleep: { _ in })
        XCTAssertTrue(coldPump.laneAvailable, "the remembered lane stands in until the first probe")
        XCTAssertTrue(coldPump.machinePaired)
        let muchLater = now.addingTimeInterval(HandsPumpPolicy.rememberedLaneLifetime + 60)
        let stale = HandsStore(directory: directory, log: nil, clock: { muchLater })
        let stalePump = HandsEventPump(api: coldAPI, store: stale, log: probeLog(HandsProbeRecorder()), sleep: { _ in })
        XCTAssertFalse(stalePump.laneAvailable)
    }

    func testLaneLessServerPostRefusalMeansLaneMissing() async throws {
        HandsStubServer.shared.reset { _ in HandsReply(403, HandsBodies.deviceScope) }
        let (api, recorder) = makeAPI()
        do {
            _ = try await api.handsStopAll(source: .phone, clientId: UUID().uuidString.lowercased())
            XCTFail("a server without the lane refuses every hands POST")
        } catch let error as AsterAPIError {
            XCTAssertEqual(error.status, 403)
            XCTAssertEqual(error.code, "device_scope")
            XCTAssertFalse(error.requiresRepair, "device_scope is not a repair code: the device token is kept")
        }
        XCTAssertTrue(api.handsLaneMissing)

        // Every hands POST reads the same way.
        let job = jobId
        let request = createRequest()
        let posts: [(String, () async throws -> Void)] = [
            ("cancel", { _ = try await api.handsCancel(jobId: job, clientId: UUID().uuidString.lowercased()) }),
            ("decide", { try await api.handsDecideQuestion(jobId: job, ref: "q_0123456789ab", choice: 1, text: nil,
                                                           source: .lens, clientId: UUID().uuidString.lowercased()) }),
            ("confirm", { try await api.handsDecideConfirm(jobId: job, ref: "c_0123456789ab", decision: .deny, source: .phone,
                                                           shownMs: 1_200, clientId: UUID().uuidString.lowercased()) }),
            ("steer", { _ = try await api.handsSteer(jobId: job, text: "also check Luton", extend: false,
                                                     clientId: UUID().uuidString.lowercased()) }),
            ("resume", { _ = try await api.handsResume(clientId: UUID().uuidString.lowercased()) }),
            ("create", { _ = try await api.handsCreateJob(request) }),
            ("claim", { _ = try await api.handsPairClaim(code: "482913") }),
            ("approve", { _ = try await api.handsPairApprove(code: "482913", approve: true) }),
            ("revoke", { try await api.handsRevoke(bridgeId: "b_0123456789ab") }),
        ]
        for (name, call) in posts {
            do {
                try await call()
                XCTFail("\(name) should be refused")
            } catch let error as AsterAPIError {
                XCTAssertEqual(error.code, "device_scope", name)
                XCTAssertFalse(error.requiresRepair, name)
            }
        }
        XCTAssertEqual(HandsStubServer.shared.requests.count, 10)
        XCTAssertTrue(api.handsLaneMissing)
        XCTAssertTrue(recorder.events("device_cleared").isEmpty, "no Keychain clear, no Pair again")

        // No pump runs while the lane is missing, and it never claims a repair.
        let store = HandsStore(directory: tempDirectory("refusal"), log: nil, clock: { Date() })
        let pump = HandsEventPump(api: api, store: store, log: probeLog(recorder), sleep: { _ in })
        pump.update(HandsPumpInput(flagHands: true, machinePaired: true, conversationLive: true, openJobs: 1))
        XCTAssertFalse(pump.isRunning)
        XCTAssertFalse(pump.repairStopped)
        XCTAssertFalse(pump.laneAvailable)

        // A GET answered 403 device_scope is a lane server seeing a stray header, not a missing lane.
        let (fresh, _) = makeAPI()
        do {
            _ = try await fresh.handsBridges()
            XCTFail("refused")
        } catch let error as AsterAPIError {
            XCTAssertEqual(error.code, "device_scope")
        }
        XCTAssertFalse(fresh.handsLaneMissing)
    }

    // MARK: The wire

    func testRoutesSendExactBodiesAndHeaders() async throws {
        HandsStubServer.shared.reset { seen in
            switch (seen.method, seen.path) {
            case ("GET", AsterAPI.handsStatusRoute): return HandsReply(200, HandsBodies.status)
            case ("GET", AsterAPI.handsJobsRoute): return HandsReply(200, #"{"jobs":["# + HandsBodies.jobView + #"],"upSeq":5}"#)
            case ("GET", AsterAPI.handsEventsRoute):
                return HandsReply(200, #"{"events":[],"next":5,"resync":false,"halted":false,"machine":"# + HandsBodies.machine
                                  + #","retryAfterMs":null}"#)
            case ("POST", AsterAPI.handsJobsRoute):
                return HandsReply(201, #"{"job":"# + HandsBodies.jobView + #","machine":"# + HandsBodies.machine + "}")
            case ("POST", AsterAPI.handsDecideRoute): return HandsReply(200, #"{"ok":true}"#)
            case ("POST", AsterAPI.handsSteerRoute): return HandsReply(200, #"{"ok":true,"hardSec":180}"#)
            case ("POST", AsterAPI.handsCancelRoute): return HandsReply(200, #"{"ok":true,"state":"cancelling"}"#)
            case ("POST", AsterAPI.handsStopAllRoute): return HandsReply(200, #"{"ok":true,"jobs":2,"halted":true}"#)
            case ("POST", AsterAPI.handsResumeRoute): return HandsReply(200, #"{"ok":true,"halted":false}"#)
            case ("POST", AsterAPI.handsPairClaimRoute):
                return HandsReply(200, #"{"name":"aster-machine","runtime":"openclaw","version":"1.0.0","#
                                  + #""words":"maple river candle north","replaces":"mac-standin","expiresIn":512}"#)
            case ("POST", AsterAPI.handsPairApproveRoute):
                return HandsReply(200, #"{"bridge":{"bridgeId":"b_0123456789ab","name":"aster-machine"},"declined":false}"#)
            case ("GET", AsterAPI.handsBridgesRoute):
                return HandsReply(200, #"{"bridges":[{"bridgeId":"b_0123456789ab","name":"aster-machine","#
                                  + #""runtime":"openclaw","pairedAt":"2026-10-25T07:00:00.000Z","lastSeen":null,"#
                                  + #""state":"offline"}]}"#)
            case ("POST", AsterAPI.handsRevokeRoute): return HandsReply(200, #"{"ok":true}"#)
            default: return HandsReply(404, HandsBodies.notFound)
            }
        }
        let (api, _) = makeAPI()
        let clientId = "0f8fad5b-d9cb-469f-a165-70867728950e"

        let status = try await api.handsStatus()
        XCTAssertEqual(status.machine.state, .online)
        let created = try await api.handsCreateJob(createRequest())
        XCTAssertEqual(created.job.jobId, jobId)
        XCTAssertEqual(created.job.clientJobId, createRequest().clientJobId, "the phone's own copy rides on the job")
        XCTAssertEqual(created.job.request, "find the cheapest direct flight to Warsaw on the 2nd")
        XCTAssertEqual(created.job.heard, ["find me the cheapest direct flight to Warsaw on the 2nd"])
        let open = try await api.handsJobs(includeClosed: false)
        XCTAssertEqual(open.jobs.map(\.jobId), [jobId])
        let all = try await api.handsJobs(includeClosed: true)
        XCTAssertEqual(all.upSeq, 5)
        let page = try await api.handsEvents(after: 5, wait: 20)
        XCTAssertEqual(page.next, 5)
        try await api.handsDecideQuestion(jobId: jobId, ref: "q_0123456789ab", choice: 2, text: nil, source: .lens,
                                          clientId: clientId)
        try await api.handsDecideQuestion(jobId: jobId, ref: "q_0123456789ab", choice: nil, text: "Heathrow or Gatwick",
                                          source: .voice, clientId: clientId)
        try await api.handsDecideConfirm(jobId: jobId, ref: "c_0123456789ab", decision: .approve, source: .lens,
                                         shownMs: 2_400, clientId: clientId)
        let steered = try await api.handsSteer(jobId: jobId, text: "keep looking", extend: true, clientId: clientId)
        XCTAssertEqual(steered.hardSec, 180)
        let cancelled = try await api.handsCancel(jobId: jobId, clientId: clientId)
        XCTAssertEqual(cancelled.state, .cancelling)
        let stopped = try await api.handsStopAll(source: .voice, clientId: clientId)
        XCTAssertEqual(stopped.jobs, 2)
        let resumed = try await api.handsResume(clientId: clientId)
        XCTAssertFalse(resumed.halted)
        let claim = try await api.handsPairClaim(code: "482913")
        XCTAssertEqual(claim.words, "maple river candle north")
        let approved = try await api.handsPairApprove(code: "482913", approve: true)
        XCTAssertEqual(approved.bridgeId, "b_0123456789ab")
        let bridges = try await api.handsBridges()
        XCTAssertEqual(bridges.map(\.state), [.offline])
        try await api.handsRevoke(bridgeId: "b_0123456789ab")

        let seen = HandsStubServer.shared.requests
        XCTAssertEqual(seen.map { "\($0.method) \($0.path)" }, [
            "GET /api/device/hands/status",
            "POST /api/device/hands/jobs",
            "GET /api/device/hands/jobs",
            "GET /api/device/hands/jobs",
            "GET /api/device/hands/events",
            "POST /api/device/hands/decide",
            "POST /api/device/hands/decide",
            "POST /api/device/hands/decide",
            "POST /api/device/hands/steer",
            "POST /api/device/hands/cancel",
            "POST /api/device/hands/stop_all",
            "POST /api/device/hands/resume",
            "POST /api/device/hands/pair/claim",
            "POST /api/device/hands/pair/approve",
            "GET /api/device/hands/bridges",
            "POST /api/device/hands/bridges/revoke",
        ])
        guard seen.count == 16 else { return }
        for request in seen {
            let route = "\(request.method) \(request.path)"
            XCTAssertEqual(request.header("X-Aster-Device"), token, route)
            for forbidden in ["X-Aster-Token", "X-Aster-Owner", "X-Aster-Bridge", "Sec-Fetch-Site", "Sec-Fetch-Mode",
                              "Sec-Fetch-Dest"] {
                XCTAssertNil(request.header(forbidden), "\(route) sent \(forbidden)")
            }
            if request.method == "POST" {
                XCTAssertEqual(request.header("Origin"), AsterAPI.defaultCompanionOrigin, route)
                XCTAssertEqual(request.header("Content-Type"), "application/json", route)
            } else {
                XCTAssertNil(request.header("Origin"), route)
                XCTAssertNil(request.body, route)
            }
        }
        XCTAssertEqual(seen[0].query, [:])
        XCTAssertEqual(seen[2].query, ["open": "1"])
        XCTAssertEqual(seen[3].query, ["open": "0"])
        XCTAssertEqual(seen[4].query, ["after": "5", "wait": "20"])

        XCTAssertEqual(seen[1].bodyKeys, ["clientJobId", "kind", "label", "understood", "request", "heard", "context", "offRecord"])
        XCTAssertEqual(Set((seen[1].body?["context"] as? [String: Any])?.keys.map { $0 } ?? []), ["timezone", "local", "city"])
        XCTAssertEqual(seen[5].bodyKeys, ["jobId", "ref", "kind", "choice", "text", "source", "clientId"])
        XCTAssertEqual(seen[5].body?["choice"] as? Int, 2)
        XCTAssertTrue(seen[5].body?["text"] is NSNull, "the unused one of choice and text is null, never missing")
        XCTAssertTrue(seen[6].body?["choice"] is NSNull)
        XCTAssertEqual(seen[7].bodyKeys, ["jobId", "ref", "kind", "decision", "source", "shownMs", "clientId"])
        XCTAssertEqual(seen[8].bodyKeys, ["jobId", "text", "extend", "clientId"], "a steer carries no heard (B16)")
        XCTAssertEqual(seen[9].bodyKeys, ["jobId", "clientId"])
        XCTAssertEqual(seen[10].bodyKeys, ["clientId", "source"])
        XCTAssertEqual(seen[10].body?["source"] as? String, "voice")
        XCTAssertEqual(seen[11].bodyKeys, ["clientId"])
        XCTAssertEqual(seen[12].bodyKeys, ["code"])
        XCTAssertEqual(seen[13].bodyKeys, ["code", "approve"])
        XCTAssertEqual(seen[15].bodyKeys, ["bridgeId"])

        // What the server would refuse never leaves the phone: a request under 8 characters, a voice approve, a bad code.
        HandsStubServer.shared.reset { _ in HandsReply(500, "{}") }
        var short = createRequest()
        short.request = "hi"
        let job = jobId
        let refused: [(String, () async throws -> Void)] = [
            ("short request", { _ = try await api.handsCreateJob(short) }),
            ("voice approve", { try await api.handsDecideConfirm(jobId: job, ref: "c_0123456789ab", decision: .approve,
                                                                 source: .voice, shownMs: 0, clientId: clientId) }),
            ("bad code", { _ = try await api.handsPairClaim(code: "48291") }),
        ]
        for (name, call) in refused {
            do {
                try await call()
                XCTFail("\(name) was sent")
            } catch let error as AsterAPIError {
                XCTAssertEqual(error.code, "invalid_input", name)
            }
        }
        XCTAssertTrue(HandsStubServer.shared.requests.isEmpty)
    }

    func testEventsLongPollTimeoutAndQuietLogging() async throws {
        let counter = HandsCounter()
        let progress = #"{"seq":1,"jobId":"j_00000000000000a1","type":"progress","at":"2026-10-25T09:00:05.000Z","#
            + #""bridgeAt":null,"body":{"step":"Google Flights · reading fares","found":["£84 Ryanair 07:10 STN"],"#
            + #""slot":"running"}}"#
        let logEvent = #"{"seq":2,"jobId":"j_00000000000000a1","type":"log","at":"2026-10-25T09:00:06.000Z","#
            + #""bridgeAt":null,"body":{"text":"Opened google.com/travel/flights"}}"#
        let full = #"{"events":["# + progress + "," + logEvent
            + #"],"next":2,"resync":false,"halted":false,"machine":null,"retryAfterMs":null}"#
        HandsStubServer.shared.reset { seen in
            switch seen.path {
            case AsterAPI.handsStatusRoute:
                return HandsReply(200, HandsBodies.status)
            case AsterAPI.handsEventsRoute where counter.isSet("pump"):
                switch counter.next("pump-poll") {
                case 1: return HandsReply(200, HandsBodies.emptyPage)
                case 2: return HandsReply(200, full)
                default: return nil   // held open until the pump stops
                }
            case AsterAPI.handsEventsRoute:
                return counter.isSet("fail") ? HandsReply(503, HandsBodies.unavailable) : HandsReply(200, HandsBodies.emptyPage)
            default:
                return HandsReply(404, HandsBodies.notFound)
            }
        }
        let (api, recorder) = makeAPI()

        // Timeout = wait + 10 s; wait stays within 0-20.
        _ = try await api.handsEvents(after: 0, wait: 20)
        _ = try await api.handsEvents(after: 0, wait: 0)
        _ = try await api.handsEvents(after: 0, wait: 99)
        let polls = HandsStubServer.shared.requests
        XCTAssertEqual(polls.map(\.timeout), [30, 10, 30])
        XCTAssertEqual(polls.map { $0.query["wait"] ?? "" }, ["20", "0", "20"])
        XCTAssertTrue(apiLines(recorder, route: AsterAPI.handsEventsRoute).isEmpty, "crit S18: a 2xx poll logs nothing")

        // An error still logs both lines, so the evidence stays; the status probe logs as every route does.
        counter.set("fail")
        do {
            _ = try await api.handsEvents(after: 0, wait: 20)
            XCTFail("503")
        } catch let error as AsterAPIError {
            XCTAssertEqual(error.code, "connection_unavailable")
        }
        let errorLines = apiLines(recorder, route: AsterAPI.handsEventsRoute)
        XCTAssertEqual(errorLines.map(\.ev), ["api_request", "api_response"])
        XCTAssertEqual(errorLines.last?.data["status"], .int(503))
        _ = try await api.handsStatus()
        XCTAssertEqual(apiLines(recorder, route: AsterAPI.handsStatusRoute).map(\.ev), ["api_request", "api_response"])

        // The pump: nothing for the empty page, one hands_poll for the page with events, and the cursor moves on.
        let start = t0
        let store = HandsStore(directory: tempDirectory("quiet"), log: nil, clock: { start })
        store.apply(.created(queuedJob()))
        let sleeps = HandsSleepRecorder()
        let pump = HandsEventPump(api: api, store: store, log: probeLog(recorder), sleep: { sleeps.append($0) })
        counter.set("pump")
        let before = recorder.all.count
        pump.update(HandsPumpInput(flagHands: true, machinePaired: true, conversationLive: true))
        XCTAssertTrue(pump.isRunning)
        try await waitUntil { store.state.cursor == 2 && HandsStubServer.shared.requests.count >= 8 }
        pump.stop()
        XCTAssertFalse(pump.isRunning)
        let during = Array(recorder.all.dropFirst(before))
        let pollLines = during.filter { $0.ev == "hands_poll" }
        XCTAssertEqual(pollLines.count, 1, "only the page with events")
        XCTAssertEqual(pollLines.first?.data["n"], .int(2))
        XCTAssertEqual(pollLines.first?.data["status"], .int(200))
        XCTAssertEqual(pollLines.first?.data["wait_s"], .int(20))
        XCTAssertEqual(pollLines.first?.data["types"], .object(["progress": .int(1), "log": .int(1)]))
        XCTAssertTrue(during.filter { $0.ev == "api_request" || $0.ev == "api_response" }.isEmpty)
        XCTAssertEqual(during.filter { $0.ev == "hands_pump" }.compactMap { $0.data["phase"]?.stringValue }, ["start", "stop"])
        XCTAssertEqual(sleeps.all, [1, 1], "every page that came back at once waits 1 s, with events or without")
        XCTAssertEqual(store.state.jobs[jobId]?.lastStep, "Google Flights · reading fares")
        XCTAssertEqual(store.state.jobs[jobId]?.logs.map(\.text), ["Opened google.com/travel/flights"])
        for line in during {
            XCTAssertFalse(line.data.values.contains(.string("Google Flights · reading fares")), "no content in the log")
        }
    }

    // MARK: The pump

    func testPumpBackoffResyncAndRepairStop() async throws {
        let job = queuedJob()
        let progress = HandsUpEvent(seq: 10, jobId: jobId, at: t0.addingTimeInterval(10), bridgeAt: nil,
                                    payload: .progress(HandsProgress(step: "Google Flights · reading fares",
                                                                     found: ["£84 Ryanair 07:10 STN"], slot: .running)))
        let late = HandsUpEvent(seq: 12, jobId: jobId, at: t0.addingTimeInterval(12), bridgeAt: nil,
                                payload: .log(HandsLog(text: "Opened google.com/travel/flights")))
        func page(_ events: [HandsUpEvent], next: Int, resync: Bool = false, retryAfterMs: Int? = nil) -> ScriptedHandsAPI.Step {
            .page(HandsEventsPage(events: events, next: next, resync: resync, halted: false, machine: nil,
                                  retryAfterMs: retryAfterMs))
        }
        let unavailable = AsterAPIError(status: 503, code: "connection_unavailable", message: "Try later.")
        // The server's view of the job after seq 10's progress: a snapshot is the server's truth and replaces the phone's.
        var progressed = job
        progressed.lastStep = "Google Flights · reading fares"
        progressed.found = ["£84 Ryanair 07:10 STN"]
        let api = ScriptedHandsAPI(steps: [
            .error(.transport("offline")),
            .error(.timeout),
            .error(unavailable),
            .error(unavailable),
            .error(unavailable),
            .error(unavailable),
            page([], next: 9, resync: true),                  // the cursor is older than what the server keeps
            page([progress], next: 10),
            page([], next: 10, retryAfterMs: 1_000),          // no wait slot free on the server
            .error(unavailable),                              // the backoff starts again from 2 s
            page([late], next: 12),                           // seq 11 is missing: a gap
            .error(AsterAPIError(status: 401, code: "device_disconnected", message: "Pair again.")),
        ], snapshots: [
            HandsJobsReply(jobs: [job], upSeq: 9, skippedJobIds: []),
            HandsJobsReply(jobs: [progressed], upSeq: 12, skippedJobIds: []),
        ])
        let recorder = HandsProbeRecorder()
        let start = t0
        let store = HandsStore(directory: tempDirectory("pump"), log: nil, clock: { start })
        let sleeps = HandsSleepRecorder()
        let pump = HandsEventPump(api: api, store: store, log: probeLog(recorder), sleep: { sleeps.append($0) })
        var changes: [HandsChange] = []
        var stops: [HandsPumpStopReason] = []
        pump.onChanges = { changes += $0 }
        pump.onStop = { stops.append($0) }

        // Crit S20: the app in front is not enough; a live conversation is.
        pump.update(HandsPumpInput(flagHands: true, machinePaired: true, appActive: true))
        XCTAssertFalse(pump.isRunning)
        pump.update(HandsPumpInput(flagHands: false, machinePaired: true, conversationLive: true))
        XCTAssertFalse(pump.isRunning, "the switch off: no pump")
        XCTAssertTrue(recorder.all.isEmpty, "nothing logged while it never ran")
        pump.update(HandsPumpInput(flagHands: true, machinePaired: true, conversationLive: true))
        XCTAssertTrue(pump.isRunning)

        try await waitUntil { stops == [.repair] }
        XCTAssertFalse(pump.isRunning)
        XCTAssertTrue(pump.repairStopped, "a repair code stops it: Pair again")
        // The backoff steps; then a second after each page that came back at once (the resync's, the progress's, the
        // empty one's retryAfterMs, the gap's), and the backoff again from 2 s.
        XCTAssertEqual(sleeps.all, [2, 4, 8, 15, 30, 30, 1, 1, 1, 2, 1])
        XCTAssertEqual(api.eventAfters, [0, 0, 0, 0, 0, 0, 0, 9, 10, 10, 10, 12])
        XCTAssertEqual(api.snapshotCount, 2, "one snapshot for the resync, one for the gap")
        XCTAssertEqual(store.state.cursor, 12)
        XCTAssertEqual(store.state.jobs[jobId]?.lastStep, "Google Flights · reading fares")
        XCTAssertTrue(changes.contains(.added(jobId)), "the snapshot brought the job")
        XCTAssertTrue(changes.contains(.updated(jobId)), "the progress event moved it")
        let pumpLines = recorder.events("hands_pump")
        XCTAssertEqual(pumpLines.compactMap { $0.data["phase"]?.stringValue },
                       ["start", "backoff", "backoff", "backoff", "backoff", "backoff", "backoff", "resync", "backoff",
                        "resync", "stop"])
        XCTAssertEqual(pumpLines.filter { $0.data["phase"]?.stringValue == "backoff" }.compactMap { $0.data["delay_s"] },
                       [.int(2), .int(4), .int(8), .int(15), .int(30), .int(30), .int(2)])
        XCTAssertEqual(pumpLines.last?.data["reason"]?.stringValue, "repair")
        XCTAssertEqual(pumpLines.filter { $0.data["phase"]?.stringValue == "resync" }.compactMap { $0.data["reason"]?.stringValue },
                       ["resync", "gap"])
        let polls = recorder.events("hands_poll")
        XCTAssertEqual(polls.filter { $0.data["code"] != nil }.count, 8, "every failed poll is logged")
        XCTAssertEqual(polls.filter { $0.data["n"] != nil }.count, 2, "and every page with events; never an empty one")

        // Stopped for repair, it stays stopped until the device is paired again.
        pump.update(HandsPumpInput(flagHands: true, machinePaired: true, conversationLive: true))
        XCTAssertFalse(pump.isRunning)
        XCTAssertEqual(api.stepsLeft, 0)
        pump.clearRepairStop()
        pump.update(HandsPumpInput(flagHands: true, machinePaired: true, conversationLive: true))
        XCTAssertTrue(pump.isRunning)
        pump.update(HandsPumpInput(flagHands: true, machinePaired: true))
        XCTAssertFalse(pump.isRunning, "no conversation, no open job, no screen: it stops")
        XCTAssertEqual(recorder.events("hands_pump").last?.data["reason"]?.stringValue, "policy")

        // The lane disappearing (a rollback) stops it as lane missing, not as a repair.
        let gone = ScriptedHandsAPI(steps: [.error(AsterAPIError(status: 404, code: "not_found", message: "Gone."))],
                                    snapshots: [])
        let lanePump = HandsEventPump(api: gone, store: store, log: probeLog(recorder), sleep: { _ in })
        var laneStops: [HandsPumpStopReason] = []
        lanePump.onStop = { laneStops.append($0) }
        lanePump.update(HandsPumpInput(flagHands: true, machinePaired: true, conversationLive: true))
        try await waitUntil { laneStops == [.laneMissing] }
        XCTAssertFalse(lanePump.repairStopped)
        XCTAssertFalse(lanePump.isRunning)
        XCTAssertEqual(recorder.events("hands_pump").last?.data["reason"]?.stringValue, "lane_missing")
    }

    func testStoreWritesItsFileAndReloads() async throws {
        let directory = tempDirectory("store")
        var now = t0
        let store = HandsStore(directory: directory, log: nil, clock: { now })
        XCTAssertEqual(store.fileURL?.lastPathComponent, "jobs.json")
        store.apply(.created(queuedJob()))
        store.setMemo(HandsJobMemo(offRecord: false, conversationId: UUID(), conversationStartedAt: t0, askLineId: UUID()),
                      for: jobId)
        store.noteLane(available: true)
        now = t0.addingTimeInterval(5)
        store.saveNow()
        let url = try XCTUnwrap(store.fileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let folder = try url.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(folder.isExcludedFromBackup, true, "never in a device backup, like History")
        let reloaded = HandsStore(directory: directory, log: nil, clock: { now })
        XCTAssertEqual(reloaded.snapshot, store.snapshot)

        // Writes are coalesced: a burst of changes reaches the file once, shortly after.
        let modified = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        store.apply(.stopAllRequested)
        store.apply(.resumeRequested)
        try await waitUntil(timeout: 5) {
            let date = try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
            return date != modified
        }
        XCTAssertEqual(HandsStore(directory: directory, log: nil, clock: { now }).snapshot, store.snapshot)

        // An unreadable file is never overwritten (a launch before first unlock); the store holds its writes.
        let broken = tempDirectory("broken")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        let brokenURL = broken.appendingPathComponent("jobs.json")
        try Data("{}".utf8).write(to: brokenURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: brokenURL.path)
        let held = HandsStore(directory: broken, log: nil, clock: { now })
        if held.readFailed {
            held.apply(.created(queuedJob()))
            held.saveNow()
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: brokenURL.path)
            XCTAssertEqual(try Data(contentsOf: brokenURL), Data("{}".utf8), "the unreadable file was left alone")
        } else {
            // A runner that can read the file anyway leaves nothing to hold.
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: brokenURL.path)
        }
    }

    // MARK: voice/call

    func testVoiceCallSendsHandsOnlyWhenSetAndDropsItFirstOn400() async throws {
        HandsStubServer.shared.reset(Self.refusesHands)
        let offer = "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\n"
        var options = VoiceCallOptions(model: .mini, vad: .semanticAuto, audioConfig: .c1)
        options.tasks = true
        options.renewalHandover = true
        options.visuals = true
        options.memoryImport = true
        XCTAssertFalse(options.hands, "P8c sets it; nothing here does")
        XCTAssertNil(options.wireFields["hands"])
        var on = options
        on.hands = true
        XCTAssertEqual(on.wireFields["hands"], "on")

        let (api, recorder) = makeAPI()
        // Off: never sent.
        _ = try await api.voiceCall(sdpOffer: offer, options: options)
        XCTAssertEqual(HandsStubServer.shared.requests.count, 1)
        XCTAssertNil(HandsStubServer.shared.requests.first?.body?["hands"])

        // On, against a server that refuses it: hands goes first, and only hands.
        HandsStubServer.shared.reset(Self.refusesHands)
        let answer = try await api.voiceCall(sdpOffer: offer, options: on)
        let tries = HandsStubServer.shared.requests
        XCTAssertEqual(tries.count, 2)
        guard tries.count == 2 else { return }
        XCTAssertEqual(tries[0].body?["hands"] as? String, "on")
        XCTAssertNil(tries[1].body?["hands"])
        for (key, value) in [("import", "on"), ("visuals", "on"), ("renewal", "handover"), ("tasks", "on")] {
            XCTAssertEqual(tries[0].body?[key] as? String, value, key)
            XCTAssertEqual(tries[1].body?[key] as? String, value, "\(key) kept: hands is the newest value, dropped first")
        }
        XCTAssertEqual(answer.applied?.hands, false)
        XCTAssertEqual(answer.applied?.memoryImport, true)
        XCTAssertEqual(answer.applied?.tasks, true)
        XCTAssertEqual(recorder.events("voice_call_hands_refused").count, 1)

        // Remembered for the app run: the next call does not ask again.
        HandsStubServer.shared.reset(Self.refusesHands)
        _ = try await api.voiceCall(sdpOffer: offer, options: on)
        XCTAssertEqual(HandsStubServer.shared.requests.count, 1)
        XCTAssertNil(HandsStubServer.shared.requests.first?.body?["hands"])

        // A server that takes it (a new app run): sent, and kept.
        HandsStubServer.shared.reset { _ in HandsReply(200, HandsBodies.voiceAnswer) }
        let (fresh, _) = makeAPI()
        let accepted = try await fresh.voiceCall(sdpOffer: offer, options: on)
        XCTAssertEqual(HandsStubServer.shared.requests.first?.body?["hands"] as? String, "on")
        XCTAssertEqual(accepted.applied?.hands, true)
    }

    // MARK: Helpers

    /// voice/call on a server that predates `hands`: 400 invalid_request before any paid call.
    private static let refusesHands: HandsHandler = { seen in
        guard seen.path == "/api/device/voice/call" else { return HandsReply(404, HandsBodies.notFound) }
        return seen.body?["hands"] != nil ? HandsReply(400, HandsBodies.invalidRequest) : HandsReply(200, HandsBodies.voiceAnswer)
    }

    private func makeAPI() -> (AsterAPI, HandsProbeRecorder) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HandsStubURLProtocol.self]
        let device = StoredDevice(deviceToken: token, deviceId: "test-device", sessionId: "test-session", assistant: true,
                                  pairedAt: t0, baseURL: baseURL.absoluteString)
        let recorder = HandsProbeRecorder()
        let api = AsterAPI(baseURL: baseURL, testDevice: device, session: URLSession(configuration: config),
                           log: probeLog(recorder))
        return (api, recorder)
    }

    private func probeLog(_ recorder: HandsProbeRecorder) -> ProbeLog {
        let log = ProbeLog(directory: tempDirectory("probe-log"))
        log.addObserver { recorder.append($0) }
        return log
    }

    private func tempDirectory(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hands-\(name)-\(UUID().uuidString)",
                                                                               isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func apiLines(_ recorder: HandsProbeRecorder, route: String) -> [ProbeRecord] {
        recorder.all.filter {
            ($0.ev == "api_request" || $0.ev == "api_response") && ($0.data["route"]?.stringValue ?? "").hasPrefix(route)
        }
    }

    private func createRequest() -> HandsCreateRequest {
        HandsCreateRequest(clientJobId: "9b2f5c1e-6d4a-4f3b-8e7d-1a2b3c4d5e6f", kind: .prices, label: "Flights WAW",
                           understood: "LON → WAW · Mon 2 Nov · direct",
                           request: "find the cheapest direct flight to Warsaw on the 2nd",
                           heard: ["find me the cheapest direct flight to Warsaw on the 2nd"],
                           context: HandsJobContext(timezone: "Europe/London", local: "2026-10-25T09:00:00+00:00",
                                                    city: "London"),
                           offRecord: false)
    }

    private func queuedJob() -> HandsJob {
        HandsJob(jobId: jobId, no: 1, state: .queued, kind: .prices, label: "Flights WAW",
                 understood: "LON → WAW · Mon 2 Nov · direct", createdAt: t0, limits: HandsKindLimits.of(.prices).limits)
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("timed out")
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}

// MARK: - Phone review: heartbeats rewrite jobs.json at most once a minute

extension HandsAPIHostTests {
    /// Every events page carries the machine's record, so its heartbeat and the "checked" time move about every 20 s while
    /// the pump runs. For those clocks alone jobs.json (up to 200 jobs, ~70 ms to encode on the main actor) is rewritten
    /// at most once a minute; any other change still reaches the file at once (coalesced).
    func testHeartbeatPagesRewriteTheFileAtMostOnceAMinute() async throws {
        let directory = tempDirectory("heartbeat")
        var now = t0
        let store = HandsStore(directory: directory, log: nil, clock: { now })
        let url = try XCTUnwrap(store.fileURL)
        func page(seen: Date) -> HandsEventsPage {
            let machine = HandsMachine(state: .online, bridgeId: "b_0123456789ab", name: "aster-machine", runtime: "openclaw",
                                       version: "1.0.0", runtimeVersion: "2026.10.6", gateway: .up, admin: true, update: .ok,
                                       updateAt: nil, lastSeen: seen)
            return HandsEventsPage(events: [], next: 0, resync: false, halted: false, machine: machine, retryAfterMs: nil)
        }
        func onFile() -> HandsStoreSnapshot? {
            (try? Data(contentsOf: url)).flatMap { HandsStoreCodec.decode($0, now: now) }
        }
        store.apply(page(seen: t0))
        store.saveNow()
        XCTAssertEqual(onFile()?.machineCheckedAt, t0)
        for seconds in [20.0, 40.0] {
            now = t0.addingTimeInterval(seconds)
            store.apply(page(seen: now.addingTimeInterval(-2)))      // an empty page: only the clocks moved
            XCTAssertEqual(store.snapshot.machineCheckedAt, now, "memory has them at once")
            try await Task.sleep(nanoseconds: 900_000_000)           // past the 0.5 s coalescing
            XCTAssertEqual(onFile()?.machineCheckedAt, t0, "a heartbeat alone does not rewrite the file (\(seconds) s)")
        }
        now = t0.addingTimeInterval(61)
        store.apply(page(seen: now))
        try await waitUntil(timeout: 3) { onFile()?.machineCheckedAt == t0.addingTimeInterval(61) }
        // A real change goes at once, whatever the clock.
        now = t0.addingTimeInterval(70)
        store.apply(.created(queuedJob()))
        try await waitUntil(timeout: 3) { onFile()?.state.jobs[jobId] != nil }
    }
}

// MARK: - Phone align: the events poll's own bucket (a second between fast pages; a 429's wait)

/// A server that answers every poll at once with one new event (no long-poll hold), for the pump's floor.
private final class EagerHandsAPI: HandsAPIClient, @unchecked Sendable {
    private let lock = NSLock()
    private var polls = 0
    private let jobId: String

    init(jobId: String) { self.jobId = jobId }

    var pollCount: Int { lock.withLock { polls } }
    var handsLaneMissing: Bool { false }

    func handsEvents(after cursor: Int, wait seconds: Int) async throws -> HandsEventsPage {
        lock.withLock { polls += 1 }
        let seq = cursor + 1
        let event = HandsUpEvent(seq: seq, jobId: jobId, at: Date(), bridgeAt: nil,
                                 payload: .log(HandsLog(text: "Opened page \(seq)")))
        return HandsEventsPage(events: [event], next: seq, resync: false, halted: false, machine: nil, retryAfterMs: nil)
    }

    func handsJobs(includeClosed: Bool) async throws -> HandsJobsReply { throw AsterAPIError.invalidResponse }
    func handsStatus() async throws -> HandsStatusReply { throw AsterAPIError.invalidResponse }
    func handsCreateJob(_ request: HandsCreateRequest) async throws -> HandsCreateReply { throw AsterAPIError.invalidResponse }
    func handsDecideQuestion(jobId: String, ref: String, choice: Int?, text: String?, source: HandsDecisionSource,
                             clientId: String) async throws { throw AsterAPIError.invalidResponse }
    func handsDecideConfirm(jobId: String, ref: String, decision: HandsConfirmDecision, source: HandsDecisionSource,
                            shownMs: Int, clientId: String) async throws { throw AsterAPIError.invalidResponse }
    func handsSteer(jobId: String, text: String, extend: Bool, clientId: String) async throws -> HandsSteerReply {
        throw AsterAPIError.invalidResponse
    }
    func handsCancel(jobId: String, clientId: String) async throws -> HandsCancelReply { throw AsterAPIError.invalidResponse }
    func handsStopAll(source: HandsStopSource, clientId: String) async throws -> HandsStopAllReply {
        throw AsterAPIError.invalidResponse
    }
    func handsResume(clientId: String) async throws -> HandsResumeReply { throw AsterAPIError.invalidResponse }
    func handsPairClaim(code: String) async throws -> HandsPairClaimReply { throw AsterAPIError.invalidResponse }
    func handsPairApprove(code: String, approve: Bool) async throws -> HandsPairApproveReply {
        throw AsterAPIError.invalidResponse
    }
    func handsBridges() async throws -> [HandsBridgeRow] { throw AsterAPIError.invalidResponse }
    func handsRevoke(bridgeId: String) async throws { throw AsterAPIError.invalidResponse }
}

extension HandsAPIHostTests {
    /// WIRE §3: the events poll has a rate bucket of its own, 60 a minute. A server that answers every poll at once with
    /// events (no long-poll hold) gets a poll a second at most: every page that came back in under a second waits a
    /// second before the next poll, whatever it held, and its events are all applied.
    func testPumpKeepsASecondBetweenPollsWhenEveryPageComesBackAtOnceWithEvents() async throws {
        let start = t0
        let store = HandsStore(directory: tempDirectory("eager"), log: nil, clock: { start })
        store.apply(.created(queuedJob()))
        let api = EagerHandsAPI(jobId: jobId)
        let sleeps = HandsSleepRecorder()
        let pump = HandsEventPump(api: api, store: store, log: probeLog(HandsProbeRecorder()), sleep: { sleeps.append($0) })
        pump.update(HandsPumpInput(flagHands: true, machinePaired: true, conversationLive: true))
        try await waitUntil { api.pollCount >= 10 }
        pump.stop()
        let polls = api.pollCount
        let waits = sleeps.all
        XCTAssertGreaterThanOrEqual(waits.count, polls - 1, "a wait after every page: \(polls) polls, waits \(waits)")
        XCTAssertTrue(waits.allSatisfy { $0 >= 1 }, "each at least a second: \(waits)")
        XCTAssertGreaterThanOrEqual(store.state.cursor, 9, "every page's events were applied")
    }

    /// WIRE §4: with no wait slot free a page comes back at once with retryAfterMs, which the pump waits (at most 30 s),
    /// whatever the page held; a page the server held for a second or more (the long-poll waiting for its event) is
    /// followed by the next poll at once, events or not. Here: 5 s, the 30 s cap for 90 s, 2.5 s after a page with an
    /// event, then two pages held 1.1 s each (one with an event, one empty) and no wait after either.
    func testPumpWaitsAPagesRetryAfterMsAndPollsAtOnceAfterALongPoll() async throws {
        func event(_ seq: Int) -> HandsUpEvent {
            HandsUpEvent(seq: seq, jobId: jobId, at: t0.addingTimeInterval(Double(seq)), bridgeAt: nil,
                         payload: .log(HandsLog(text: "Opened page \(seq)")))
        }
        func page(_ events: [HandsUpEvent], next: Int, retryAfterMs: Int? = nil) -> HandsEventsPage {
            HandsEventsPage(events: events, next: next, resync: false, halted: false, machine: nil, retryAfterMs: retryAfterMs)
        }
        let api = ScriptedHandsAPI(steps: [
            .page(page([], next: 0, retryAfterMs: 5_000)),
            .page(page([], next: 0, retryAfterMs: 90_000)),
            .page(page([event(1)], next: 1, retryAfterMs: 2_500)),
            .slowPage(page([event(2)], next: 2), seconds: 1.1),
            .slowPage(page([], next: 2), seconds: 1.1),
        ], snapshots: [])
        let start = t0
        let store = HandsStore(directory: tempDirectory("slow"), log: nil, clock: { start })
        store.apply(.created(queuedJob()))
        let sleeps = HandsSleepRecorder()
        let pump = HandsEventPump(api: api, store: store, log: probeLog(HandsProbeRecorder()), sleep: { sleeps.append($0) })
        pump.update(HandsPumpInput(flagHands: true, machinePaired: true, conversationLive: true))
        try await waitUntil { api.eventAfters.count == 6 }   // the sixth poll is held open
        pump.stop()
        XCTAssertEqual(sleeps.all, [5, 30, 2.5], "no wait after a page the long-poll held a second or more")
        XCTAssertEqual(api.eventAfters, [0, 0, 0, 1, 2, 2])
        XCTAssertEqual(store.state.cursor, 2)
    }

    /// WIRE §2 and §7: a 429 hands_rate_limited carries Retry-After: 60. The pump waits at least the wait a 429 asks for,
    /// its Retry-After header or a retryAfterMs in its body (at most 60 s), instead of its own backoff step when that is
    /// shorter: 60 s (over its 2 s step), 5 s (over its 4 s step), 60 s for a Retry-After of 600, then its own 15 s
    /// step for a 429 that asks nothing.
    func testPumpWaitsWhatA429AsksFor() async throws {
        let counter = HandsCounter()
        let limited = #"{"error":{"code":"hands_rate_limited","message":"Too many requests."}}"#
        let limitedMs = #"{"error":{"code":"hands_rate_limited","message":"Too many requests."},"retryAfterMs":5000}"#
        HandsStubServer.shared.reset { seen in
            guard seen.path == AsterAPI.handsEventsRoute else { return HandsReply(404, HandsBodies.notFound) }
            switch counter.next("poll") {
            case 1: return HandsReply(429, limited, headers: ["Retry-After": "60"])
            case 2: return HandsReply(429, limitedMs)
            case 3: return HandsReply(429, limited, headers: ["Retry-After": "600"])
            case 4: return HandsReply(429, limited)
            default: return nil   // held open until the pump stops
            }
        }
        let (api, recorder) = makeAPI()
        let start = t0
        let store = HandsStore(directory: tempDirectory("limited"), log: nil, clock: { start })
        let sleeps = HandsSleepRecorder()
        let pump = HandsEventPump(api: api, store: store, log: probeLog(recorder), sleep: { sleeps.append($0) })
        pump.update(HandsPumpInput(flagHands: true, machinePaired: true, conversationLive: true))
        try await waitUntil { HandsStubServer.shared.requests.count >= 5 }
        pump.stop()
        XCTAssertEqual(sleeps.all, [60, 5, 60, 15])
        XCTAssertEqual(recorder.events("hands_pump").filter { $0.data["phase"]?.stringValue == "backoff" }
            .compactMap { $0.data["delay_s"] }, [.int(60), .int(5), .int(60), .int(15)])
        XCTAssertFalse(pump.repairStopped, "a 429 is never a repair")
    }

    /// The phone check's nit (a mutant survived): a 429 that asks less than the pump's own backoff step waits that
    /// step: after two 503s (2 s, 4 s) a 429 with Retry-After: 1 waits the 8 s step, never the 1 s it asks.
    func testA429ThatAsksLessThanTheStepWaitsTheStep() async throws {
        let counter = HandsCounter()
        let limited = #"{"error":{"code":"hands_rate_limited","message":"Too many requests."}}"#
        HandsStubServer.shared.reset { seen in
            guard seen.path == AsterAPI.handsEventsRoute else { return HandsReply(404, HandsBodies.notFound) }
            switch counter.next("poll") {
            case 1, 2: return HandsReply(503, HandsBodies.unavailable)
            case 3: return HandsReply(429, limited, headers: ["Retry-After": "1"])
            default: return nil   // held open until the pump stops
            }
        }
        let (api, recorder) = makeAPI()
        let start = t0
        let store = HandsStore(directory: tempDirectory("limited-step"), log: nil, clock: { start })
        let sleeps = HandsSleepRecorder()
        let pump = HandsEventPump(api: api, store: store, log: probeLog(recorder), sleep: { sleeps.append($0) })
        pump.update(HandsPumpInput(flagHands: true, machinePaired: true, conversationLive: true))
        try await waitUntil { HandsStubServer.shared.requests.count >= 4 }
        pump.stop()
        XCTAssertEqual(sleeps.all, [2, 4, 8])
    }

    /// The client reads a 429's wait into its error: the Retry-After header in seconds, or a retryAfterMs in its body
    /// (at the top or in the error), the longer when both; nil when it asks none or for any other status.
    func testA429sWaitIsReadIntoItsError() async throws {
        let counter = HandsCounter()
        let limited = #"{"error":{"code":"hands_rate_limited","message":"Too many requests."}}"#
        let inError = #"{"error":{"code":"hands_rate_limited","message":"Too many requests.","retryAfterMs":2500}}"#
        let both = #"{"error":{"code":"hands_rate_limited","message":"Too many requests."},"retryAfterMs":90000}"#
        HandsStubServer.shared.reset { seen in
            switch counter.next("poll") {
            case 1: return HandsReply(429, limited, headers: ["Retry-After": "60"])
            case 2: return HandsReply(429, inError)
            case 3: return HandsReply(429, both, headers: ["Retry-After": "30"])
            case 4: return HandsReply(429, limited)
            case 5: return HandsReply(429, limited, headers: ["Retry-After": "Wed, 21 Oct 2026 07:28:00 GMT"])
            default: return HandsReply(503, HandsBodies.unavailable, headers: ["Retry-After": "120"])
            }
        }
        let (api, _) = makeAPI()
        for expected in [60.0, 2.5, 90.0, nil, nil] as [Double?] {
            do {
                _ = try await api.handsEvents(after: 0, wait: 20)
                XCTFail("429")
            } catch let error as AsterAPIError {
                XCTAssertEqual(error.status, 429)
                XCTAssertEqual(error.code, "hands_rate_limited")
                XCTAssertEqual(error.retryAfter, expected)
            }
        }
        do {
            _ = try await api.handsEvents(after: 0, wait: 20)
            XCTFail("503")
        } catch let error as AsterAPIError {
            XCTAssertEqual(error.status, 503)
            XCTAssertNil(error.retryAfter, "only a 429 asks for a wait")
        }
        XCTAssertEqual(AsterAPI.retryAfter(header: " 12 ", body: Data()), 12)
        XCTAssertNil(AsterAPI.retryAfter(header: "-5", body: Data()))
    }
}

// MARK: - Machine fixes (crash hunt, 26 Oct): a repair stop ends once the phone is paired again

/// aster-api's hands lane for a device token that was revoked, then paired again: while `revoked` every call answers
/// 401 device_disconnected; afterwards the status answers and each events poll brings the job's next progress.
private final class RepairableHandsAPI: HandsAPIClient, @unchecked Sendable {
    static let disconnected = AsterAPIError(status: 401, code: "device_disconnected", message: "Pair again.")
    static let machine = HandsMachine(state: .online, bridgeId: "b_0123456789ab", name: "aster-machine", runtime: "openclaw",
                                      version: "1.0.0", runtimeVersion: "2026.10.6", gateway: .up, admin: true, update: .ok,
                                      updateAt: nil, lastSeen: Date())
    private let lock = NSLock()
    private var _revoked = true
    private var _polls = 0
    private var _statusDelay: Double = 0
    private var _statusAnswers = 0
    private let jobId: String

    init(jobId: String) { self.jobId = jobId }

    var revoked: Bool {
        get { lock.withLock { _revoked } }
        set { lock.withLock { _revoked = newValue } }
    }
    var polls: Int { lock.withLock { _polls } }
    /// Seconds the status takes to answer (a slow server), and the status replies given so far.
    var statusDelay: Double {
        get { lock.withLock { _statusDelay } }
        set { lock.withLock { _statusDelay = newValue } }
    }
    var statusAnswers: Int { lock.withLock { _statusAnswers } }
    var handsLaneMissing: Bool { false }

    func handsStatus() async throws -> HandsStatusReply {
        let delay = statusDelay
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        if revoked { throw Self.disconnected }
        lock.withLock { _statusAnswers += 1 }
        return HandsStatusReply(lane: 1, halted: false, open: 1, upSeq: 0, machine: Self.machine, maxOpen: 5, maxRunning: 3)
    }

    func handsEvents(after cursor: Int, wait seconds: Int) async throws -> HandsEventsPage {
        let revoked: Bool = lock.withLock {
            _polls += 1
            return _revoked
        }
        if revoked { throw Self.disconnected }
        try await Task.sleep(nanoseconds: 200_000_000)
        let seq = cursor + 1
        let progress = HandsProgress(step: "Google Flights \u{00B7} step \(seq)", found: [], slot: .running)
        return HandsEventsPage(events: [HandsUpEvent(seq: seq, jobId: jobId, at: Date(), bridgeAt: nil, payload: .progress(progress))],
                               next: seq, resync: false, halted: false, machine: nil, retryAfterMs: nil)
    }

    func handsJobs(includeClosed: Bool) async throws -> HandsJobsReply {
        if revoked { throw Self.disconnected }
        return HandsJobsReply(jobs: [], upSeq: 0, skippedJobIds: [])
    }

    func handsCreateJob(_ request: HandsCreateRequest) async throws -> HandsCreateReply { throw AsterAPIError.invalidResponse }
    func handsDecideQuestion(jobId: String, ref: String, choice: Int?, text: String?, source: HandsDecisionSource,
                             clientId: String) async throws { throw AsterAPIError.invalidResponse }
    func handsDecideConfirm(jobId: String, ref: String, decision: HandsConfirmDecision, source: HandsDecisionSource,
                            shownMs: Int, clientId: String) async throws { throw AsterAPIError.invalidResponse }
    func handsSteer(jobId: String, text: String, extend: Bool, clientId: String) async throws -> HandsSteerReply {
        throw AsterAPIError.invalidResponse
    }
    func handsCancel(jobId: String, clientId: String) async throws -> HandsCancelReply { throw AsterAPIError.invalidResponse }
    func handsStopAll(source: HandsStopSource, clientId: String) async throws -> HandsStopAllReply {
        throw AsterAPIError.invalidResponse
    }
    func handsResume(clientId: String) async throws -> HandsResumeReply { throw AsterAPIError.invalidResponse }
    func handsPairClaim(code: String) async throws -> HandsPairClaimReply { throw AsterAPIError.invalidResponse }
    func handsPairApprove(code: String, approve: Bool) async throws -> HandsPairApproveReply {
        throw AsterAPIError.invalidResponse
    }
    func handsBridges() async throws -> [HandsBridgeRow] { throw AsterAPIError.invalidResponse }
    func handsRevoke(bridgeId: String) async throws { throw AsterAPIError.invalidResponse }
}

extension HandsAPIHostTests {
    /// The coordinator and its pump over a lane whose device token was revoked, with a job open on the machine (the
    /// pump runs for it, crit S20): the first poll answers 401 device_disconnected and the pump stops for repair.
    private func repairStopped(_ lane: RepairableHandsAPI) async throws -> (HandsCoordinator, HandsEventPump, HandsStore) {
        let recorder = HandsProbeRecorder()
        let store = HandsStore(directory: tempDirectory("repair"), log: nil)
        store.applyStatus(HandsStatusReply(lane: 1, halted: false, open: 1, upSeq: 0, machine: RepairableHandsAPI.machine,
                                           maxOpen: 5, maxRunning: 3))
        store.apply(.created(queuedJob()))
        let router = ToolRouter(api: makeAPI().0, log: probeLog(recorder))
        let hands = HandsCoordinator(router: router, api: lane, store: store, log: probeLog(recorder))
        let pump = HandsEventPump(api: lane, store: store, log: probeLog(recorder), sleep: { _ in })
        hands.pump = pump
        pump.onChanges = { [weak hands] changes in hands?.handle(changes) }
        var settings = ExperienceSettings()
        settings.flagHands = true
        hands.applySettings(settings)
        try await waitUntil { pump.repairStopped && !pump.isRunning }
        hands.updatePump()
        XCTAssertFalse(pump.isRunning, "stopped for repair: Pair again")
        return (hands, pump, store)
    }

    /// The crash hunt's launch-ui-2 (net-glue-1): a repair stop was never cleared (clearRepairStop had no caller), so
    /// after he paired the phone again the pump stayed stopped for the rest of the app run while do_task still made jobs:
    /// no progress, question, OK or result reached him. A successful pairing of the phone ends it at once (before the
    /// status probe that follows it answers), and events flow.
    func testThePumpRunsAgainOnceThePhoneIsPairedAgain() async throws {
        let lane = RepairableHandsAPI(jobId: jobId)
        let (hands, pump, store) = try await repairStopped(lane)
        defer { pump.stop() }
        let polls = lane.polls
        lane.statusDelay = 3                                         // the probe after the pairing is still out
        lane.revoked = false
        hands.devicePaired()                                         // AppModel's pairing reached "paired"
        try await waitUntil(timeout: 2.5) { store.state.jobs[self.jobId]?.lastStep?.hasPrefix("Google Flights") == true }
        XCTAssertEqual(lane.statusAnswers, 0, "before the probe answered")
        XCTAssertFalse(pump.repairStopped)
        XCTAssertTrue(pump.isRunning)
        XCTAssertGreaterThan(lane.polls, polls, "it polls again")
        try await waitUntil(timeout: 6) { lane.statusAnswers == 1 }
        XCTAssertTrue(pump.isRunning, "and keeps running once the probe answered")
    }

    /// A status probe answered 2xx with the phone's device token (the next foreground, conversation start or Jobs screen)
    /// proves the token works again: the repair stop ends, and events flow.
    func testA2xxStatusProbeEndsARepairStop() async throws {
        let lane = RepairableHandsAPI(jobId: jobId)
        let (hands, pump, store) = try await repairStopped(lane)
        defer { pump.stop() }
        lane.revoked = false
        let outcome = await hands.probe(.foreground)
        XCTAssertEqual(outcome, .available)
        try await waitUntil(timeout: 5) { store.state.jobs[self.jobId]?.lastStep?.hasPrefix("Google Flights") == true }
        XCTAssertFalse(pump.repairStopped)
        XCTAssertTrue(pump.isRunning)
    }

    /// AppModel tells the machine side when the phone's own pairing reaches "paired" (only code counts: the call
    /// commented out fails the test).
    func testAppModelTellsTheMachineWhenThePhoneIsPairedAgain() throws {
        let root = HandsCoordinatorHostTests.iosRoot
        let pairing = SourceCode.withoutComments(try String(contentsOf: root.appendingPathComponent(
            "AsterPocket/App/AppModel+Pairing.swift"), encoding: .utf8))
        let publish = try XCTUnwrap(SourceCode.body(of: "private func publishPairing(_ flow: PairingFlow)", in: pairing))
        let paired = try XCTUnwrap(publish.range(of: "case .paired:"))
        let rest = publish[paired.upperBound...]
        let branch = rest[..<(rest.range(of: "case .failed")?.lowerBound ?? rest.endIndex)]
        XCTAssertTrue(branch.contains("handsDevicePaired()"), String(branch))
        let wiring = SourceCode.withoutComments(try String(contentsOf: root.appendingPathComponent(
            "AsterPocket/App/AppModel+Hands.swift"), encoding: .utf8))
        let body = try XCTUnwrap(SourceCode.body(of: "func handsDevicePaired()", in: wiring))
        XCTAssertTrue(body.contains("hands.devicePaired()"), String(body))
    }
}
