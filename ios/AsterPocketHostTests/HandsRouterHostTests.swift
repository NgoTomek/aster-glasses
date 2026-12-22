// Wave 2 cloud bridge (P8b; docs/wave2/cloud-bridge-design.md §5.2, §5.3, §5.5, §5.6 and its Critique B8, B9, B10, B15,
// S4, S12, S13): the machine tools and job deliveries through the REAL ToolRouter and HandsCoordinator, hosted (inside the
// Debug app). The harness follows r2's R2Harness pattern (real router, recorded sends, a moved clock), with a recording
// router delegate in place of the conversation, a scripted HandsAPIClient in place of aster-api's lane, and a recording
// lens host in place of the glasses. Requests, labels and results are synthetic; nothing here has run against aster-api,
// the bridge or the glasses.

import XCTest
@testable import AsterPocket

// MARK: - Doubles

/// The router's owner, recording what the router sends and asks.
@MainActor
private final class RecordingDelegate: ToolRouterDelegate {
    var sent: [RealtimeClientEvent] = []
    var work: [LensWorkSlot?] = []
    var endedWork: [(task: String, reason: String)] = []
    var tasks: [TaskItem] = []
    var played: [Earcon] = []
    var responseActive = false
    var held = false
    var floorFree = true
    var wearerSpeaking = false
    var asterSpeaking = false
    var currentTurn: String?
    var flags = ToolRouterFlags()
    var lensHasCard = false

    var outputs: [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for event in sent {
            if case .functionCallOutput(let id, let output) = event { out[id] = JSONValue.decode(Data(output.utf8)) }
        }
        return out
    }
    var injected: [String] { sent.compactMap { if case .userText(let t) = $0 { return t }; return nil } }
    /// Every create's instructions: today's `response.create`, and r2's body create (a phone line's no-context create,
    /// `ScriptedLine.responseBody`, whose instructions carry the line's words).
    var creates: [String?] {
        sent.compactMap { event in
            switch event {
            case .responseCreate(let instructions): return .some(instructions)
            case .responseCreateBody(let body): return .some(body["instructions"]?.stringValue)
            default: return nil
            }
        }
    }
    var lastWork: LensWorkSlot? { work.last ?? nil }

    func toolRouterPresentCard(_ args: ShowCardArgs, callId: String) async -> LensToolResult { .notSent(.lensOff) }
    func toolRouterPresentAppCard(_ content: LensContent, primary: LensAction, secondary: LensAction?) async -> LensToolResult {
        .notSent(.lensOff)
    }
    func toolRouterClearCard(_ cardId: String) {}
    func toolRouterSend(_ event: RealtimeClientEvent) { sent.append(event) }
    func toolRouterIsResponseActive() -> Bool { responseActive }
    func toolRouterIsHeld() -> Bool { held }
    func toolRouterFloorIsFree() -> Bool { floorFree }
    func toolRouterLatestUtterance() -> (text: String, at: Double)? { currentTurn.map { ($0, 0) } }
    func toolRouterCurrentTurnUtterance() -> String? { currentTurn }
    func toolRouterDiscretionLines() -> [String] { [] }
    func toolRouterBaseInstructions() -> String? { nil }
    func toolRouterPlay(_ earcon: Earcon) { played.append(earcon) }
    func toolRouterSearchChanged() {}
    func toolRouterResultReady(topic: String?) {}
    /// Responsive round fix-up: the wearer's answered requests (0 unless a test moves it on).
    var wearerTurns = 0
    func toolRouterWearerTurns() -> Int { wearerTurns }
    func toolRouterQuickContext() -> (timeZone: String, place: QuickPlace?) { ("Europe/London", nil) }
    func toolRouterValidationContext() -> CardValidationContext? { nil }
    func toolRouterLensHasCard() -> Bool { lensHasCard }
    func toolRouterQuickRecorded(query: String, cardSent: Bool) {}
    func toolRouterLook(_ call: RealtimeFunctionCall, origin: ResponseOrigin?) async -> LookDispatch {
        LookDispatch(output: ["status": "refused"], started: false)
    }
    func toolRouterCancelLook(reason: String) {}
    func toolRouterSourcesUpdated(_ refs: [SearchSourceRef], links: [HistorySourceLink]) {}
    func toolRouterWaitForUser() {}
    func toolRouterMemorySaved(_ item: MemoryItem) {}
    func toolRouterMemoryRemoved(_ id: String) {}
    func toolRouterAmbiguousForget(_ items: [MemoryItem]) {}
    func toolRouterOfferOnPhone(fact: String) {}
    func toolRouterUpdateOnPhone(fact: String, oldText: String) {}
    func toolRouterTaskStatus(_ event: TaskStatusEvent) {}
    func toolRouterPrefetchImage(_ url: String) {}
    func toolRouterFactImage(url: String, wait: Double) async -> LensImageRef? { nil }
    func toolRouterMemoryTurnContext() -> MemoryTurnContext { MemoryTurnContext() }
    func toolRouterMemoryChanged(saved: String?, removed: String?) {}
    func toolRouterMemoryNotice(id: String, text: String) {}
    func toolRouterWorkChanged(_ slot: LensWorkSlot?) { work.append(slot) }
    func toolRouterRecord(arguments: String) async -> JSONValue { [:] }
    func toolRouterPresentResultCard(_ content: LensContent, primary: LensAction, secondary: LensAction?,
                                     replacingWork: String?, expectSpeech: Bool) async -> LensToolResult { .notSent(.lensOff) }
    /// The router ends a banner here (not with a nil work slot); the lens then shows no banner for that task.
    func toolRouterEndWork(_ taskId: String, reason: String) {
        endedWork.append((taskId, reason))
        if lastWork?.taskId == taskId { work.append(nil) }
    }
    func toolRouterEndWorkAtSpeakingStart(_ taskId: String) {
        endedWork.append((taskId, "speaking_start"))
        if lastWork?.taskId == taskId { work.append(nil) }
    }
    func toolRouterFlags() -> ToolRouterFlags { flags }
    func toolRouterShowImage(arguments: String, callId: String) async -> (output: JSONValue, speak: Bool) { ([:], false) }
    func toolRouterWearerSpeaking() -> Bool { wearerSpeaking }
    func toolRouterAsterSpeaking() -> Bool { asterSpeaking }
    func toolRouterTasksChanged(_ items: [TaskItem]) { tasks = items }
    func toolRouterMemoPhase() -> MemoPhase { .idle }
    func toolRouterCurrentCard() -> (id: String, content: LensContent?)? { nil }
    func toolRouterReplaceTaskCard(taskId: String, progress: String?) {}
    func toolRouterTaskResultArrived(taskId: String) {}
}

/// The lens as the coordinator sees it (P8c's ConversationController+Hands draws the cards for real).
@MainActor
private final class RecordingLens: HandsLensHost {
    var available = true
    var cardAge: Double?
    var decisionUp = false
    var cards: [HandsCard] = []
    var decisions: [HandsCard] = []

    var handsLensAvailable: Bool { available }
    var handsLensCardAge: Double? { cardAge }
    var handsDecisionCardUp: Bool { decisionUp }

    func presentHandsCard(_ card: HandsCard, replacingWork: String?, expectSpeech: Bool) async -> LensToolResult {
        cards.append(card)
        return available ? LensToolResult(sent: true, cardId: "a_\(cards.count)", reason: nil) : .notSent(.lensOff)
    }

    func presentHandsDecision(_ card: HandsCard, until: Date?, task: Int?) async -> LensToolResult {
        decisions.append(card)
        return available ? LensToolResult(sent: true, cardId: "h_\(decisions.count)", reason: nil) : .notSent(.lensOff)
    }

    func clearHandsCard(_ frameId: String) {}
}

/// The conversation's memory side as the coordinator sees it (P8c's ConversationController+Hands is the real one): the
/// History record now (`historyId`, nil as between conversations unless a test sets it), no ask lines, no History card or
/// archive of its own.
@MainActor
private final class RecordingConversation: HandsConversationHost {
    var historyId: UUID?
    var startedAt: Date?

    func handsIsSideTalkResponse(_ responseId: String?) -> Bool { false }
    var handsConversationId: UUID? { historyId }
    var handsConversationStartedAt: Date? { startedAt }
    func handsAskLineId(callId: String) -> UUID? { nil }
    func handsAppendHistoryCard(kind: String, summary: String, sent: Bool, visual: HistoryVisual?, journalPrivate: Bool) {}
    func handsArchiveLateResult(conversation: UUID, startedAt: Date, line: MemoryTranscriptLine, after: UUID?) -> Bool {
        false
    }
    /// No turn log of its own (Quality 25 Oct r3 landing fix-up's private turns): no call is of a private turn.
    func handsCallIsPrivate(_ callId: String) -> Bool { false }
    /// No turn log or journal of its own: nothing to mark (Quality 25 Oct r3 final fix-up).
    func handsNotePrivateCall(_ callId: String) {}
}

/// aster-api's hands lane, scripted. A create either answers at once (the job running) or never, until the test answers
/// it; every other call answers at once and is recorded.
private final class ScriptedLane: HandsAPIClient, @unchecked Sendable {
    enum CreateMode { case answer, hold }

    private let lock = NSLock()
    private var mode = CreateMode.answer
    private var waiting: [CheckedContinuation<HandsCreateReply, Error>] = []
    private var creates: [HandsCreateRequest] = []
    private var cancelled: [String] = []
    private var stops = 0
    private var decisions: [String] = []
    private var number = 0

    var createMode: CreateMode {
        get { lock.withLock { mode } }
        set { lock.withLock { mode = newValue } }
    }
    var createRequests: [HandsCreateRequest] { lock.withLock { creates } }
    /// Creates held open, waiting for the test to answer them. finishCreate answers only one that is held, so a test waits
    /// for this first: under load the background create may not have reached the lane yet.
    var heldCreates: Int { lock.withLock { waiting.count } }
    var cancelledJobs: [String] { lock.withLock { cancelled } }
    var stopAllCalls: Int { lock.withLock { stops } }
    var decided: [String] { lock.withLock { decisions } }
    var handsLaneMissing: Bool { false }

    static func job(_ request: HandsCreateRequest, number: Int) -> HandsJob {
        var job = HandsJob(jobId: "job-\(number)", no: number, state: .running, kind: request.kind, label: request.label,
                           understood: request.understood, createdAt: Date(), startedAt: Date(),
                           limits: HandsKindLimits.of(request.kind).limits)
        job.clientJobId = request.clientJobId
        return job
    }

    static let online = HandsMachine(state: .online, bridgeId: "b1", name: "Aster VM", runtime: "openclaw", version: "1.0",
                                     runtimeVersion: "2026.10.1", gateway: .up, admin: true, update: nil, updateAt: nil,
                                     lastSeen: Date())

    func handsCreateJob(_ request: HandsCreateRequest) async throws -> HandsCreateReply {
        let (current, n): (CreateMode, Int) = lock.withLock {
            creates.append(request)
            number += 1
            return (mode, number)
        }
        if current == .answer { return HandsCreateReply(job: Self.job(request, number: n), machine: Self.online) }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { waiting.append(continuation) }
        }
    }

    /// Answers the oldest held create; with none held it does nothing (wait for `heldCreates` first).
    func finishCreate(_ result: Result<HandsCreateReply, Error>) {
        let next: CheckedContinuation<HandsCreateReply, Error>? = lock.withLock { waiting.isEmpty ? nil : waiting.removeFirst() }
        next?.resume(with: result)
    }

    func failHeldCreates() {
        let all: [CheckedContinuation<HandsCreateReply, Error>] = lock.withLock {
            defer { waiting.removeAll() }
            return waiting
        }
        for c in all { c.resume(throwing: AsterAPIError.cancelled) }
    }

    func handsCancel(jobId: String, clientId: String) async throws -> HandsCancelReply {
        lock.withLock { cancelled.append(jobId) }
        return HandsCancelReply(state: .cancelling)
    }

    func handsStopAll(source: HandsStopSource, clientId: String) async throws -> HandsStopAllReply {
        lock.withLock { stops += 1 }
        return HandsStopAllReply(jobs: 0, halted: true)
    }

    func handsDecideQuestion(jobId: String, ref: String, choice: Int?, text: String?, source: HandsDecisionSource,
                             clientId: String) async throws {
        lock.withLock { decisions.append("\(jobId):\(ref):\(choice.map(String.init) ?? text ?? "")") }
    }

    func handsDecideConfirm(jobId: String, ref: String, decision: HandsConfirmDecision, source: HandsDecisionSource,
                            shownMs: Int, clientId: String) async throws {
        lock.withLock { decisions.append("\(jobId):\(ref):\(decision.rawValue)") }
    }

    func handsStatus() async throws -> HandsStatusReply { throw AsterAPIError.invalidResponse }
    func handsJobs(includeClosed: Bool) async throws -> HandsJobsReply { throw AsterAPIError.invalidResponse }
    func handsEvents(after cursor: Int, wait seconds: Int) async throws -> HandsEventsPage { throw AsterAPIError.invalidResponse }
    func handsSteer(jobId: String, text: String, extend: Bool, clientId: String) async throws -> HandsSteerReply {
        HandsSteerReply(hardSec: 180)
    }
    func handsResume(clientId: String) async throws -> HandsResumeReply { HandsResumeReply(halted: false) }
    func handsPairClaim(code: String) async throws -> HandsPairClaimReply { throw AsterAPIError.invalidResponse }
    func handsPairApprove(code: String, approve: Bool) async throws -> HandsPairApproveReply {
        throw AsterAPIError.invalidResponse
    }
    func handsBridges() async throws -> [HandsBridgeRow] { [] }
    func handsRevoke(bridgeId: String) async throws {}
}

/// One unsure quick-search answer for every request (no network).
final class UnsureQuickURLProtocol: URLProtocol {
    static let body = Data("""
    {"answer":"Prices vary; no current fare found.","facts":[],"sources":[],"searched":true,"unsure":true,
     "model":"stub","elapsedMs":700}
    """.utf8)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

// MARK: - The harness

@MainActor
private final class HandsHarness {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hands-router-\(UUID().uuidString)")
    let log: ProbeLog
    let delegate = RecordingDelegate()
    let lane = ScriptedLane()
    let lens = RecordingLens()
    let conversation = RecordingConversation()
    let tools: ToolRouter
    let store: HandsStore
    let hands: HandsCoordinator
    var readings = HandsConversationReadings(conversationLive: true)

    init(withHands: Bool = true, autoLive: Bool = true) {
        log = ProbeLog(directory: dir.appendingPathComponent("probe"))
        let base = URL(string: "https://stub.aster.invalid/")!
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: base.absoluteString)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UnsureQuickURLProtocol.self]
        let api = AsterAPI(baseURL: base, testDevice: device, session: URLSession(configuration: config))
        tools = ToolRouter(api: api, log: log)
        tools.delegate = delegate
        store = HandsStore(directory: dir.appendingPathComponent("hands"))
        hands = HandsCoordinator(router: tools, api: lane, store: store, log: log)
        var settings = ExperienceSettings()
        settings.flagHands = true
        settings.flagHandsAutoLive = autoLive
        hands.settings = settings
        hands.lens = lens
        hands.conversation = conversation
        hands.readings = { [unowned self] in self.readings }
        if withHands { tools.hands = hands }
        // A paired machine, online, heard just now (the event pump's last status).
        store.applyStatus(HandsStatusReply(lane: 1, halted: false, open: 0, upSeq: 0, machine: ScriptedLane.online,
                                           maxOpen: 5, maxRunning: 3))
    }

    func cleanUp() {
        lane.failHeldCreates()
        try? FileManager.default.removeItem(at: dir)
    }

    func call(_ name: String, _ arguments: String, id: String, response: String? = nil) -> RealtimeFunctionCall {
        RealtimeFunctionCall(callId: id, name: name, arguments: arguments, itemId: nil, responseId: response)
    }

    func doTask(_ request: String = "find the cheapest direct flight to Warsaw on the 2nd", kind: String = "prices",
                label: String = "Flights WAW", id: String = "call_job_1", response: String? = nil,
                hadAudio: Bool = true) {
        let args = #"{"request":"\#(request)","label":"\#(label)","understood":"cheapest direct flight Warsaw 2nd","kind":"\#(kind)"}"#
        tools.handleCompleted([call("do_task", args, id: id, response: response)], responseHadAudio: hadAudio)
    }

    func settle(_ seconds: Double = 0.1) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    func waitFor(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            await settle(0.02)
        }
        return true
    }

    func records(_ ev: String) -> [ProbeRecord] { log.tail(limit: 1000).filter { $0.ev == ev } }

    /// The server job for a board item, once its create answered.
    func jobId(_ boardId: String) -> String? { hands.jobId(forBoardItem: boardId) }

    private var seq = 0

    /// One up event, as the event pump applies it.
    func event(_ jobId: String, _ payload: HandsUpPayload) {
        seq += 1
        let page = HandsEventsPage(events: [HandsUpEvent(seq: seq, jobId: jobId, at: Date(), bridgeAt: nil, payload: payload)],
                                   next: seq, resync: false, halted: false, machine: nil, retryAfterMs: nil)
        hands.handle(store.apply(page))
    }

    func finish(_ jobId: String, hero: String = "£84", unsure: Bool = false) {
        let source = HandsSource(name: "Google Flights", url: URL(string: "https://www.google.com/travel/flights")!)
        let result = HandsResult(hero: hero, label: "Ryanair 07:10 STN", rows: [HandsResultRow(label: "easyJet 09:40", value: "£91")],
                                 summary: "Synthetic summary that stays on the phone.", sources: [source], checkedAt: Date(),
                                 confidence: unsure ? .unsure : .checked, isPrivate: false, stoppedAt: nil)
        event(jobId, .result(result))
    }

    func tick(_ times: Int = 1) {
        for _ in 0..<times { tools.tick() }
    }
}

// MARK: - Tests

@MainActor
final class HandsRouterHostTests: XCTestCase {
    // MARK: B9: no network wait inside handleCompleted

    /// B9: with an API that never answers, the output goes within 50 ms and L1 is up; a later failure becomes L6, a
    /// framed note and a failed board line.
    func testDoTaskOutputWithoutNetworkWait() async throws {
        let h = HandsHarness()
        defer { h.cleanUp() }
        h.lane.createMode = .hold
        let started = Date()
        h.doTask()
        let answered = await h.waitFor(0.05) { h.delegate.outputs["call_job_1"] != nil }
        XCTAssertTrue(answered, "the output went within 50 ms")
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.25)
        let output = try XCTUnwrap(h.delegate.outputs["call_job_1"])
        XCTAssertEqual(output["status"]?.stringValue, "started")
        XCTAssertEqual(output["task"]?.intValue, 1)
        XCTAssertEqual(h.delegate.lastWork?.taskId, "call_job_1", "L1 is up at once")
        XCTAssertEqual(h.delegate.tasks.first { $0.id == "call_job_1" }?.kind, .job)
        // The create POST runs in the background: answer it once the lane holds it (under load it may not yet).
        let held = await h.waitFor { h.lane.heldCreates == 1 }
        XCTAssertTrue(held, "the create POST runs in the background")
        XCTAssertEqual(h.lane.createRequests.count, 1)

        h.lane.finishCreate(.failure(AsterAPIError(status: 409, code: "machine_offline", message: "offline")))
        let failed = await h.waitFor { h.lens.cards.contains { $0.kind == .failed } }
        XCTAssertTrue(failed, "L6")
        XCTAssertTrue(h.delegate.injected.contains { $0.contains("could not start") && $0.contains("quick_search") },
                      "a framed note: the machine is offline, check the web instead")
        XCTAssertEqual(h.delegate.tasks.first { $0.id == "call_job_1" }.map { item -> Bool in
            if case .failed = item.state { return true }
            return false
        }, true)
        XCTAssertNotEqual(h.delegate.lastWork?.taskId, "call_job_1", "the banner ended")
    }

    /// B9 and crit S4: a job he waits on, with the machine offline (a fresh record), is refused at once: no board line,
    /// no L1 banner and no scripted "On it.". L8 says the machine is offline.
    func testOfflineWaitedKindRefusedWithNoBannerOrAck() async throws {
        let h = HandsHarness()
        defer { h.cleanUp() }
        var offline = ScriptedLane.online
        offline.state = .offline
        h.store.noteMachine(offline)
        h.lens.available = false                     // the ack would be allowed with the lens off: still none
        h.doTask(hadAudio: false)
        let answered = await h.waitFor { h.delegate.outputs["call_job_1"] != nil }
        XCTAssertTrue(answered)
        let output = try XCTUnwrap(h.delegate.outputs["call_job_1"])
        XCTAssertEqual(output["status"]?.stringValue, "refused")
        XCTAssertEqual(output["reason"]?.stringValue, "machine_offline")
        XCTAssertTrue(h.lane.createRequests.isEmpty, "no POST")
        XCTAssertFalse(h.delegate.tasks.contains { $0.kind == .job }, "no board line")
        XCTAssertFalse(h.delegate.work.contains { $0?.taskId == "call_job_1" }, "no L1 banner")
        await h.settle(0.2)
        XCTAssertFalse(h.delegate.creates.contains { ($0 ?? "").contains(HandsVoice.ackLine) }, "no On it.")
        XCTAssertEqual(h.delegate.creates.count, 1, "one create: the model says the machine is offline")

        // An online machine with the lens off and no audio: the scripted ack is said once.
        h.store.noteMachine(ScriptedLane.online)
        h.doTask(id: "call_job_2", hadAudio: false)
        let acked = await h.waitFor { h.delegate.creates.contains { ($0 ?? "").contains(HandsVoice.ackLine) } }
        XCTAssertTrue(acked, "the lens off, no audio: On it.")
        // With the lens up (L1 shows the job), never.
        h.lens.available = true
        let before = h.delegate.creates.count
        h.doTask("look up the opening hours of the British Museum today", id: "call_job_3", hadAudio: false)
        await h.settle(0.3)
        XCTAssertEqual(h.delegate.creates.count, before)
    }

    // MARK: B15 and the board hooks

    /// B15: the lens Cancel on the job banner (Working · Hide · Cancel) reaches the coordinator, never cancelSearch's
    /// quick check; "cancel that" by voice never cancels a machine job.
    func testJobBannerCancelCancelsTheJob() async {
        let h = HandsHarness()
        defer { h.cleanUp() }
        h.doTask()
        let created = await h.waitFor { h.jobId("call_job_1") != nil }
        XCTAssertTrue(created)
        XCTAssertEqual(h.delegate.lastWork?.taskId, "call_job_1")
        XCTAssertFalse(h.tools.cancelSearch(source: "voice"), "cancel that never cancels a machine job")
        XCTAssertTrue(h.tools.cancelSearch(source: "lens"), "the banner's Cancel")
        let sent = await h.waitFor { h.lane.cancelledJobs == ["job-1"] }
        XCTAssertTrue(sent)
        XCTAssertEqual(h.delegate.tasks.first { $0.id == "call_job_1" }?.jobNote, .cancelling)
    }

    /// cancelTask(id:source:) on a job item (the phone row) and cancel_task by number both cancel the job.
    func testPhoneRowAndToolCancelReachTheJob() async {
        let h = HandsHarness()
        defer { h.cleanUp() }
        h.doTask(id: "call_job_1")
        h.doTask("book a table for two at Dishoom Shoreditch on Friday", kind: "errand", label: "Dishoom table",
                 id: "call_job_2")
        let created = await h.waitFor { h.jobId("call_job_1") != nil && h.jobId("call_job_2") != nil }
        XCTAssertTrue(created)
        XCTAssertTrue(h.tools.cancelTask(id: "call_job_1", source: "phone"))
        h.tools.handleCompleted([h.call("cancel_task", #"{"task":2}"#, id: "call_cancel")], responseHadAudio: true)
        let both = await h.waitFor { Set(h.lane.cancelledJobs) == ["job-1", "job-2"] }
        XCTAssertTrue(both)
        XCTAssertEqual(h.delegate.outputs["call_cancel"]?["cancelled"]?.boolValue, true)
        XCTAssertEqual(h.delegate.outputs["call_cancel"]?["task"]?.intValue, 2)
    }

    /// A reconnect's cancelAll resets the board: machine jobs stay with their ids and numbers, and their events still
    /// land on them.
    func testReconnectResetKeepsJobsAndNumbers() async {
        let h = HandsHarness()
        defer { h.cleanUp() }
        h.doTask(id: "call_job_1")
        h.doTask("book a table for two at Dishoom Shoreditch on Friday", kind: "errand", label: "Dishoom table",
                 id: "call_job_2")
        let created = await h.waitFor { h.jobId("call_job_1") != nil && h.jobId("call_job_2") != nil }
        XCTAssertTrue(created)
        let first = h.jobId("call_job_1") ?? ""   // the creates race to the lane: its ids follow whichever came first
        h.tools.cancelAll()
        let jobs = h.tools.board.items.filter { $0.kind == .job }
        XCTAssertEqual(jobs.map(\.id), ["call_job_1", "call_job_2"])
        XCTAssertEqual(jobs.map(\.number), [1, 2])
        XCTAssertTrue(jobs.allSatisfy(\.isRunning))
        h.finish(first)
        let done = await h.waitFor { h.tools.board.task(id: "call_job_1")?.state == .done }
        XCTAssertTrue(done, "the result lands on task 1 after the reset")
        XCTAssertTrue(h.tools.cancelTask(id: "call_job_2", source: "phone"), "and task 2 still reaches its job")
    }

    // MARK: Owed job deliveries keep their machine framing (crit S13)

    /// Crit S13: a job delivery owed to the old call at a renewal is given on the new call with machine_result
    /// framing, never QuickMessage.result's quick framing.
    func testRenewalHandsOwedJobDeliveryWithMachineFraming() async {
        let h = HandsHarness()
        defer { h.cleanUp() }
        h.doTask()
        let created = await h.waitFor { h.jobId("call_job_1") != nil }
        XCTAssertTrue(created)
        h.delegate.responseActive = true             // the result's create is owed (deferred)
        h.finish("job-1")
        h.tick()
        let owed = await h.waitFor { h.tools.pendingCreate }
        XCTAssertTrue(owed)
        XCTAssertTrue(h.tools.owedResultCallIds.contains("call_job_1"), "the job delivery is owed")
        h.tools.handOverToRenewedCall()
        h.delegate.responseActive = false
        h.delegate.sent.removeAll()
        h.tick()
        let given = h.delegate.injected.last ?? ""
        XCTAssertTrue(given.contains("machine_result for task 1"), given)
        XCTAssertFalse(given.contains("quick_result"))
        XCTAssertEqual(h.delegate.creates.count, 1)
        XCTAssertEqual(h.records("tool_create_sent").last?.data["origin"]?.stringValue, HandsReason.result)
    }

    /// A job delivery the wearer spoke over before any audio comes back as machine_result through the job queue, never
    /// through the quick path.
    func testSpokenOverJobResultIsRedeliveredWithMachineFraming() async {
        let h = HandsHarness()
        defer { h.cleanUp() }
        h.doTask()
        let created = await h.waitFor { h.jobId("call_job_1") != nil }
        XCTAssertTrue(created)
        h.finish("job-1")
        h.tick()
        let first = await h.waitFor { h.delegate.creates.count == 1 }
        XCTAssertTrue(first, "the result's create")
        XCTAssertTrue(h.delegate.injected.last?.contains("machine_result for task 1") == true)
        // The reply starts while the wearer talks: cancelled before any audio (A4), owed again.
        h.delegate.wearerSpeaking = true
        h.tools.noteResponseCreated(id: "resp_result")
        h.tools.resultResponseDone(responseId: "resp_result", status: "cancelled", hadAudio: false, spokenOver: true)
        XCTAssertTrue(h.delegate.injected.last?.contains("The wearer spoke over machine_result") == true)
        h.delegate.wearerSpeaking = false
        h.delegate.sent.removeAll()
        let redelivered = await h.waitFor {
            h.tick()
            return !h.delegate.creates.isEmpty
        }
        XCTAssertTrue(redelivered)
        XCTAssertEqual(h.delegate.injected.last, HandsNotes.redeliver(number: 1, label: "Flights WAW"))
        XCTAssertEqual(h.records("hands_delivery").last?.data["redelivery"]?.boolValue, true, "the job queue gave it")
        XCTAssertTrue(h.records("tool_create_sent_retry").isEmpty, "not the quick path's redelivery")
    }

    // MARK: B8: the Rule of Two in code

    /// B8: a machine result's create merged into the batch's "tools" create keeps the "tools" reason, but the response
    /// carried the job delivery, so do_task in it is refused.
    func testDoTaskRefusedWhenAJobDeliveryMergedIntoAToolsCreate() async throws {
        let h = HandsHarness()
        defer { h.cleanUp() }
        h.doTask()
        let created = await h.waitFor { h.jobId("call_job_1") != nil }
        XCTAssertTrue(created)
        h.finish("job-1")
        h.delegate.responseActive = true
        h.tick()                                     // owed: the delivery waits in the pending create
        let owed = await h.waitFor { h.tools.pendingCreate }
        XCTAssertTrue(owed)
        h.tools.requestResponse(reason: "tools", instructions: nil)
        h.delegate.responseActive = false
        h.tools.responseDidFinish()                  // one create for both, reason "tools"
        XCTAssertEqual(h.records("tool_create_sent").last?.data["origin"]?.stringValue, "tools")
        h.tools.noteResponseCreated(id: "resp_merged")
        XCTAssertEqual(h.tools.deliveries.byResponse["resp_merged"]?.map(\.kind), [.job])
        let before = h.lane.createRequests.count
        h.doTask("send Sam a message that I am running late", kind: "errand", label: "Message Sam", id: "call_job_2",
                 response: "resp_merged")
        // The conversation's order at response.done: the batch is started, then resultResponseDone drops the record
        // before the batch's calls run (so the router reads it when the batch begins).
        h.tools.resultResponseDone(responseId: "resp_merged", status: "completed", hadAudio: true, spokenOver: false)
        XCTAssertNil(h.tools.deliveries.byResponse["resp_merged"])
        let answered = await h.waitFor { h.delegate.outputs["call_job_2"] != nil }
        XCTAssertTrue(answered)
        let output = try XCTUnwrap(h.delegate.outputs["call_job_2"])
        XCTAssertEqual(output["status"]?.stringValue, "refused")
        XCTAssertEqual(output["reason"]?.stringValue, "machine_delivery")
        XCTAssertEqual(h.lane.createRequests.count, before, "no job")
    }

    // MARK: The job delivery gate

    /// Design §5.6, crit B2: a job delivery waits while a create is owed, during a send's undo window and while a phone
    /// line is on its way; then it goes.
    func testNoJobDeliveryWhileACreateIsOwedOrDuringUndoWindowOrPhoneLine() async {
        let h = HandsHarness()
        defer { h.cleanUp() }
        h.doTask(id: "call_job_1")
        h.doTask("send Sam a message that I am running late", kind: "errand", label: "Message Sam", id: "call_job_2")
        let created = await h.waitFor { h.jobId("call_job_1") != nil && h.jobId("call_job_2") != nil }
        XCTAssertTrue(created)
        // The two creates race to the lane in the background, so its job ids follow whichever came first: they are read
        // off the board items (task 1's result is "machine_result for task 1").
        let first = h.jobId("call_job_1") ?? "", second = h.jobId("call_job_2") ?? ""
        h.finish(first)

        // A create is owed (a response is still active; the floor reading alone would let a delivery through).
        h.delegate.responseActive = true
        h.tools.requestResponse(reason: "tools", instructions: nil)
        XCTAssertTrue(h.tools.pendingCreate)
        h.tick(3)
        XCTAssertFalse(h.delegate.injected.contains { $0.contains("machine_result for task 1") }, "a create is owed")
        XCTAssertEqual(h.tools.deliveryGate.closedBecause, .createOwed)
        h.delegate.responseActive = false
        h.tools.responseDidFinish()
        XCTAssertFalse(h.tools.pendingCreate)
        // The server answers the create it got (r2 matches an untagged response.created to the oldest create still owed, so
        // the phone line's below is its own).
        h.tools.noteResponseCreated(id: "resp_tools")
        h.delegate.sent.removeAll()

        // The undo window of an approved send.
        let confirm = HandsConfirm(ref: "c1", verb: .send, title: "Send this?", target: "Sam Patel \u{00B7} gmail.com",
                                   recipients: ["Sam Patel"], preview: "Running ten minutes late", risk: .external,
                                   source: "message-send", expiresAt: Date().addingTimeInterval(600))
        h.event(second, .confirm(confirm))
        h.hands.decide(jobId: second, ref: "c1", decision: .approve, source: .phone)
        XCTAssertTrue(h.hands.undoWindowOpen)
        h.tick(3)
        XCTAssertFalse(h.delegate.injected.contains { $0.contains("machine_result for task 1") }, "during the undo window")
        h.hands.cancelHeldApproval(source: .phone)
        XCTAssertFalse(h.hands.undoWindowOpen)

        // A phone line on its way (a scripted line whose response has not started). Merged with r2: its line in flight
        // (`phoneLineInFlight`, until its response.created), whatever shape its create took.
        h.tools.speak(HandsVoice.phoneOKLine, reason: HandsReason.phoneOK)
        h.delegate.sent.removeAll()
        h.tick(3)
        XCTAssertEqual(h.tools.deliveryGate.closedBecause, .phoneLine)
        XCTAssertFalse(h.delegate.injected.contains { $0.contains("machine_result for task 1") }, "a phone line is on its way")
        h.tools.noteResponseCreated(id: "resp_line")

        // Nothing in the way: it goes, after the spacing (the wait is long for a loaded machine, and a miss says whether
        // the gate was closed, what was delivered and which creates went).
        let given = await h.waitFor(10) {
            h.tick()
            return h.delegate.injected.contains { $0.contains("machine_result for task 1") }
        }
        let deliveries = h.records("hands_delivery").map { record in
            ["kind", "mode", "why"].map { record.data[$0]?.stringValue ?? "-" }.joined(separator: "/")
        }
        XCTAssertTrue(given, "gate: \(h.tools.deliveryGate.closedBecause?.rawValue ?? "open"); deliveries: \(deliveries); "
                      + "creates: \(h.records("tool_create_sent").compactMap { $0.data["origin"]?.stringValue })")
        XCTAssertEqual(h.records("tool_create_sent").last?.data["origin"]?.stringValue, HandsReason.result)
        XCTAssertEqual(h.lane.decided, ["\(second):c1:deny"], "the cancelled send was denied")
    }

    /// Merged with r2: after a bare "Aster" a job's result waits out the hold's answer part, as the router's own results
    /// do (r2 fix, review #7), so it never answers the request that usually follows the name; then it goes.
    func testNoJobDeliveryDuringTheBareNameHold() async {
        let h = HandsHarness()
        defer { h.cleanUp() }
        h.doTask(id: "call_job_1")
        let created = await h.waitFor { h.jobId("call_job_1") != nil }
        XCTAssertTrue(created)
        h.tools.holdPhoneCreatesAfterBareName()
        h.finish("job-1")
        h.tick(3)
        XCTAssertEqual(h.tools.deliveryGate.closedBecause, .bareName)
        await h.settle(0.2)
        XCTAssertFalse(h.delegate.injected.contains { $0.contains("machine_result for task 1") }, "during the hold")

        h.tools.releaseBareNameHold()   // his next turn ended
        let given = await h.waitFor {
            h.tick()
            return h.delegate.injected.contains { $0.contains("machine_result for task 1") }
        }
        XCTAssertTrue(given)
        XCTAssertEqual(h.records("tool_create_sent").last?.data["origin"]?.stringValue, HandsReason.result)
    }

    /// Merged with r2 (design §1.10): the scripted "On it." is owed through r2's queue with its cause, its job still open.
    /// A job refused while the line waits for the floor takes the line with it (cause_gone): nothing is said.
    func testAckLeavesWhenItsJobClosesBeforeItIsSaid() async {
        let h = HandsHarness()
        defer { h.cleanUp() }
        h.lens.available = false                   // the lens off and no audio: the phone's own "On it."
        h.lane.createMode = .hold
        h.delegate.responseActive = true           // Aster is still answering: the line waits for the floor
        h.doTask(hadAudio: false)
        let owed = await h.waitFor { h.tools.owedScriptedReasons.contains(HandsReason.ack) }
        XCTAssertTrue(owed, "the ack is owed")
        let held = await h.waitFor { h.lane.heldCreates == 1 }   // under load the create may not be held yet
        XCTAssertTrue(held, "the create is held")
        h.lane.finishCreate(.failure(AsterAPIError(status: 409, code: "machine_offline", message: "offline")))
        let failed = await h.waitFor {
            guard case .failed? = h.delegate.tasks.first(where: { $0.id == "call_job_1" })?.state else { return false }
            return true
        }
        XCTAssertTrue(failed, "the job failed")
        h.delegate.responseActive = false
        h.tools.responseDidFinish()
        h.tick()
        XCTAssertFalse(h.delegate.creates.contains { ($0 ?? "").contains(HandsVoice.ackLine) }, "no On it. for a failed job")
        let dropped = h.records("tool_create_dropped").last { $0.data["origin"]?.stringValue == HandsReason.ack }
        XCTAssertEqual(dropped?.data["reason"]?.stringValue, "cause_gone")
    }

    /// Merged with r2 (design §1.10): "Your machine needs an OK on your phone." is owed with its cause, the OK still
    /// pending. He declines it on the phone while the line waits for the floor: the line is dropped (cause_gone).
    func testPhoneLineLeavesWhenItsOKIsDecidedFirst() async {
        let h = HandsHarness()
        defer { h.cleanUp() }
        h.doTask("send Sam a message that I am running late", kind: "errand", label: "Message Sam", id: "call_job_1")
        let created = await h.waitFor { h.jobId("call_job_1") != nil }
        XCTAssertTrue(created)
        let job = h.jobId("call_job_1") ?? ""
        h.lens.available = false                   // the lens off: an OK goes to the phone, with its line
        h.delegate.responseActive = true           // Aster is answering: the line waits for the floor
        let confirm = HandsConfirm(ref: "c1", verb: .send, title: "Send this?", target: "Sam Patel \u{00B7} gmail.com",
                                   recipients: ["Sam Patel"], preview: "Running ten minutes late", risk: .external,
                                   source: "message-send", expiresAt: Date().addingTimeInterval(600))
        h.event(job, .confirm(confirm))
        let owed = await h.waitFor {
            h.tick()
            return h.tools.owedScriptedReasons.contains(HandsReason.phoneOK)
        }
        XCTAssertTrue(owed, "the line is owed")
        XCTAssertNil(h.hands.decide(jobId: job, ref: "c1", decision: .deny, source: .phone))
        h.delegate.responseActive = false
        h.tools.responseDidFinish()
        h.tick()
        XCTAssertFalse(h.delegate.creates.contains { ($0 ?? "").contains(HandsVoice.phoneOKLine) }, "not once he decided")
        let dropped = h.records("tool_create_dropped").last { $0.data["origin"]?.stringValue == HandsReason.phoneOK }
        XCTAssertEqual(dropped?.data["reason"]?.stringValue, "cause_gone")
        let posted = await h.waitFor { h.lane.decided == ["\(job):c1:deny"] }
        XCTAssertTrue(posted, "\(h.lane.decided)")
    }

    // MARK: B10: one price rule

    /// B10: an unsure quick result's note offers the machine only with hands and "Check live prices" on; every
    /// QuickMessage.result and .combined call site in the router passes the switch.
    func testUnsureQuickNoteEscalatesOnlyWithHandsAndAutoLive() async throws {
        for (withHands, autoLive, escalates) in [(true, true, true), (true, false, false), (false, true, false)] {
            let h = HandsHarness(withHands: withHands, autoLive: autoLive)
            h.tools.handleCompleted([h.call("quick_search", #"{"query":"cheapest train to Leeds tomorrow","label":"Leeds train"}"#,
                                            id: "call_quick_1")], responseHadAudio: true)
            let delivered = await h.waitFor(5) { h.delegate.injected.contains { $0.contains("quick_result call_quick_1") } }
            XCTAssertTrue(delivered, "\(withHands) \(autoLive)")
            let note = h.delegate.injected.first { $0.contains("quick_result call_quick_1") } ?? ""
            XCTAssertEqual(note.contains(QuickMessage.machineUnsureLine), escalates, "\(withHands) \(autoLive)")
            XCTAssertEqual(note.contains("do_task"), escalates)
            h.cleanUp()
        }
        // Every call site (seven today: d54c41b added personal quiet's fallback-card path): a source pin, so a new site
        // cannot forget the switch.
        let source = try String(contentsOf: Self.iosRoot.appendingPathComponent("AsterPocket/Realtime/ToolRouter.swift"),
                                encoding: .utf8)
        let sites = Self.callSites(of: ["QuickMessage.result(", "QuickMessage.combined("], in: source)
        XCTAssertEqual(sites.count, 7)
        for site in sites {
            XCTAssertTrue(site.contains("machineEscalation:") && site.contains("hands?.autoLiveActive == true"), site)
        }
    }

    /// Responsive round fix-up (the bg-search skeptic's nit): a quick result asked before his latest words is now said
    /// (9c1d96e), and with hands and "Check live prices on the machine" on, its UNSURE line never starts a machine job
    /// for that older question ("Checking it live." and do_task): it gets the plain line, alone and in a comparison. The
    /// result he is on keeps the machine's line (above). Before, the moved-on result carried machineUnsureLine.
    func testAnUnsureQuickResultAskedBeforeHisLatestWordsNeverEscalatesToTheMachine() async {
        for group in [false, true] {
            let h = HandsHarness(withHands: true, autoLive: true)
            let calls = group
                ? [h.call("quick_search", #"{"query":"Pret flat white price","label":"Pret"}"#, id: "call_q1", response: "resp_1"),
                   h.call("quick_search", #"{"query":"Costa flat white price","label":"Costa"}"#, id: "call_q2", response: "resp_1")]
                : [h.call("quick_search", #"{"query":"cheapest train to Leeds tomorrow","label":"Leeds train"}"#, id: "call_q1")]
            h.delegate.floorFree = false
            h.tools.handleCompleted(calls, responseHadAudio: true)
            let landed = await h.waitFor(5) { h.records("quick_result").count == calls.count }
            XCTAssertTrue(landed, "setup (group \(group)): the unsure answers are in")
            h.delegate.wearerTurns = 1   // he asked something else since
            h.delegate.floorFree = true
            let delivered = await h.waitFor(5) {
                h.tick()
                return h.delegate.injected.contains { $0.contains("quick_result call_q1") }
            }
            XCTAssertTrue(delivered, "group \(group)")
            let notes = h.delegate.injected.filter { $0.contains("quick_result call_q") }
            XCTAssertFalse(notes.isEmpty, "group \(group)")
            XCTAssertFalse(notes.contains { $0.contains(QuickMessage.machineUnsureLine) }, "group \(group): \(notes)")
            XCTAssertFalse(notes.contains { $0.contains("do_task") }, "group \(group): \(notes)")
            h.cleanUp()
        }
    }

    // MARK: Results feed the router's stores (crit S12)

    /// Crit S12: a job result goes into taskResults (task_result, Open), the journal's searchResult and the card
    /// evidence, as a quick result does.
    func testStoreExternalResultFeedsJournalTaskResultsAndEvidence() async throws {
        let h = HandsHarness()
        defer { h.cleanUp() }
        let journalDir = h.dir.appendingPathComponent("journal")
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        let journal = ConversationJournal(directory: journalDir)
        journal.enabled = true
        let history = HistoryStore(directory: h.dir.appendingPathComponent("history"), retention: .all)
        history.journal = journal
        history.begin()
        let conversationId = try XCTUnwrap(history.currentId)
        h.tools.journal = journal
        // The job is asked in this conversation (its History record, as ConversationController+Hands names it).
        h.conversation.historyId = conversationId
        h.conversation.startedAt = history.current?.startedAt
        h.doTask()
        let created = await h.waitFor { h.jobId("call_job_1") != nil }
        XCTAssertTrue(created)
        h.finish("job-1")
        let stored = await h.waitFor { h.tools.taskResults.get("call_job_1", now: h.tools.now) != nil }
        XCTAssertTrue(stored)
        guard case .answer(let query, let result)? = h.tools.taskResults.get("call_job_1", now: h.tools.now) else {
            return XCTFail("a quick-shaped answer")
        }
        XCTAssertEqual(query, "find the cheapest direct flight to Warsaw on the 2nd")
        XCTAssertEqual(result.provider, HandsResultBridge.provider)
        XCTAssertTrue(h.tools.evidenceTexts.contains { $0.contains("£84") }, "card evidence")
        XCTAssertFalse(h.tools.evidenceTexts.contains { $0.contains("Synthetic summary") }, "never the summary (B8)")
        XCTAssertEqual(h.tools.board.task(id: "call_job_1")?.state, .done)
        // The journal's searchResult, routed to the conversation that asked (by the do_task call id).
        var results: [JournalFields] = []
        let deadline = Date().addingTimeInterval(5)
        while results.isEmpty, Date() < deadline {
            journal.store.drain()
            results = Self.journalRecords(journalDir, conversationId).filter { $0["t"] == "result" }
            if results.isEmpty { await h.settle(0.05) }
        }
        XCTAssertEqual(results.first?["call"], "call_job_1")
        XCTAssertEqual(results.first?["answer"]?.stringValue?.contains("£84"), true)
        XCTAssertFalse(Self.journalText(journalDir, conversationId).contains("Synthetic summary"))
        history.end()
        journal.store.drain()
    }

    // MARK: task_result, cancel_task and Open for job items

    /// task_result on a running job answers its state, step, found lines and seconds and shows L1 again for 8 s; on a
    /// done job it gives the framed result and puts L5 back up; Open on the panel does the same.
    func testCancelTaskTaskResultAndOpenForJobItems() async throws {
        let h = HandsHarness()
        defer { h.cleanUp() }
        h.doTask()
        let created = await h.waitFor { h.jobId("call_job_1") != nil }
        XCTAssertTrue(created)
        h.event("job-1", .progress(HandsProgress(step: "Google Flights \u{00B7} fares", found: ["£84 Ryanair 07:10"],
                                                 slot: .running)))
        h.hands.debugEndBannersForTests()
        h.tools.tick()
        XCTAssertNotEqual(h.delegate.lastWork?.taskId, "call_job_1", "the first 10 s are over")

        h.tools.handleCompleted([h.call("task_result", #"{"task":1}"#, id: "call_result_1")], responseHadAudio: true)
        let answered = await h.waitFor { h.delegate.outputs["call_result_1"] != nil }
        XCTAssertTrue(answered)
        let running = try XCTUnwrap(h.delegate.outputs["call_result_1"])
        XCTAssertEqual(running["status"]?.stringValue, "running")
        XCTAssertEqual(running["step"]?.stringValue, "Google Flights \u{00B7} fares")
        XCTAssertEqual(running["found"], ["£84 Ryanair 07:10"])
        XCTAssertNotNil(running["elapsed_s"]?.intValue)
        XCTAssertEqual(h.delegate.lastWork?.taskId, "call_job_1", "L1 again")
        XCTAssertEqual(h.hands.debugBannerSecondsLeftForTests("call_job_1") ?? 0, 8, accuracy: 0.5)

        h.finish("job-1")
        _ = await h.waitFor { h.tools.board.task(id: "call_job_1")?.state == .done }
        let cardsBefore = h.lens.cards.filter { $0.kind == .result }.count
        h.tools.handleCompleted([h.call("task_result", #"{"task":1}"#, id: "call_result_2")], responseHadAudio: true)
        let doneAnswer = await h.waitFor { h.delegate.outputs["call_result_2"] != nil }
        XCTAssertTrue(doneAnswer)
        XCTAssertTrue(h.delegate.outputs["call_result_2"]?["quoted_result"]?.stringValue?.contains("machine_result for task 1") == true)
        let reshown = await h.waitFor { h.lens.cards.filter { $0.kind == .result }.count > cardsBefore }
        XCTAssertTrue(reshown, "L5 again")
        let opened = h.tools.openTask(id: "call_job_1", source: "phone")
        XCTAssertTrue(opened)
        let again = await h.waitFor { h.lens.cards.filter { $0.kind == .result }.count > cardsBefore + 1 }
        XCTAssertTrue(again, "Open puts L5 up")
        XCTAssertTrue(h.tools.board.task(id: "call_job_1")?.opened == true)
    }

    /// Payments are parked (phone align): task_result, through the router, on a job whose question names a payment
    /// answers needs_you with reason payments_off: it says the question can't be answered and is on the phone, and it
    /// carries neither the question nor its options (a card's last digits), never asks for his words and never says the
    /// lens has it, lens up or not. Nothing of the question is injected either.
    func testTaskResultOnAPaymentQuestionSaysItCannotBeAnswered() async throws {
        let h = HandsHarness()
        defer { h.cleanUp() }
        h.doTask("get the train tickets to Bristol for Friday", kind: "errand", label: "Train tickets")
        let created = await h.waitFor { h.jobId("call_job_1") != nil }
        XCTAssertTrue(created)
        let card = HandsQuestion(ref: "q_00000000000c", header: "Card", question: "Which card should I use?",
                                 options: ["Visa ending 4242", "Amex ending 0005"], multi: false, other: false,
                                 expiresAt: Date().addingTimeInterval(600))
        h.event("job-1", .question(card))
        for (n, lensUp) in [(1, true), (2, false)] {
            h.lens.available = lensUp
            let id = "call_result_\(n)"
            h.tools.handleCompleted([h.call("task_result", #"{"task":1}"#, id: id)], responseHadAudio: true)
            let answered = await h.waitFor { h.delegate.outputs[id] != nil }
            XCTAssertTrue(answered)
            let output = try XCTUnwrap(h.delegate.outputs[id])
            XCTAssertEqual(output["status"]?.stringValue, "needs_you", "\(output)")
            XCTAssertEqual(output["reason"]?.stringValue, "payments_off", "\(output)")
            XCTAssertNil(output["question"])
            XCTAssertNil(output["options"])
            for words in ["4242", "0005", "Visa", "Ask the user", "on the lens", "task_reply"] {
                XCTAssertFalse(output.encodedString().contains(words), "\(words) in \(output.encodedString())")
            }
        }
        XCTAssertFalse(h.delegate.injected.contains { $0.contains("4242") || $0.contains("Which card") },
                       "nothing of it was injected")
    }

    /// stop_everything (design §5.2, §5.7): every open job stops, the POST goes, and the phone says its one line (the
    /// model says nothing more).
    func testStopEverythingToolStopsJobsAndThePhoneSaysTheLine() async throws {
        let h = HandsHarness()
        defer { h.cleanUp() }
        h.doTask()
        let created = await h.waitFor { h.jobId("call_job_1") != nil }
        XCTAssertTrue(created)
        h.delegate.sent.removeAll()
        h.tools.handleCompleted([h.call("stop_everything", "{}", id: "call_stop")], responseHadAudio: false)
        let answered = await h.waitFor { h.delegate.outputs["call_stop"] != nil }
        XCTAssertTrue(answered)
        let output = try XCTUnwrap(h.delegate.outputs["call_stop"])
        XCTAssertEqual(output["status"]?.stringValue, "stopped")
        XCTAssertEqual(output["jobs"]?.intValue, 1)
        let posted = await h.waitFor { h.lane.stopAllCalls == 1 }
        XCTAssertTrue(posted)
        XCTAssertEqual(h.tools.board.task(id: "call_job_1")?.jobNote, .stopping)
        XCTAssertEqual(h.delegate.creates.count, 1, "one create: the phone's line")
        XCTAssertTrue((h.delegate.creates.first ?? nil)?.contains(HandsVoice.stoppedLine) == true)
    }

    // MARK: Helpers

    static var iosRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The journal file of one History conversation, as ConversationJournalHostTests reads it.
    static func journalFile(_ dir: URL, _ id: UUID) -> URL? {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { JournalFileName.parse($0.lastPathComponent) != nil }
            .first { $0.lastPathComponent.hasSuffix(JournalFileName.id8(id) + ".jsonl") }
    }

    static func journalRecords(_ dir: URL, _ id: UUID) -> [JournalFields] {
        guard let url = journalFile(dir, id), let data = try? Data(contentsOf: url) else { return [] }
        return data.split(separator: 0x0A).compactMap { JSONValue.decode(Data($0))?.objectValue }
    }

    static func journalText(_ dir: URL, _ id: UUID) -> String {
        guard let url = journalFile(dir, id), let data = try? Data(contentsOf: url) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// The text of each call (to its closing parenthesis) of any of `names` in `source`.
    static func callSites(of names: [String], in source: String) -> [String] {
        var sites: [String] = []
        for name in names {
            var rest = source[...]
            while let r = rest.range(of: name) {
                var depth = 0
                var end = r.upperBound
                var i = r.lowerBound
                while i < rest.endIndex {
                    if rest[i] == "(" { depth += 1 }
                    if rest[i] == ")" {
                        depth -= 1
                        if depth == 0 { end = rest.index(after: i); break }
                    }
                    i = rest.index(after: i)
                }
                sites.append(String(rest[r.lowerBound..<end]))
                rest = rest[end...]
            }
        }
        return sites
    }
}

// MARK: - Next phone build (int-next-4): the merge's open residual 4, do_task's started note with the lens off

extension HandsRouterHostTests {
    /// The w2-cloud-bridge merge's open residual 4. do_task's started note told the model the result's card "goes on
    /// the lens by itself" with the lens off too. With the lens off it now promises no card (the result still comes as a
    /// quoted message); with the lens up, and for the same request asked again (B13), the note is the design's, word for
    /// word.
    func testTheStartedNotePromisesALensCardOnlyWithTheLensUp() async throws {
        for lensUp in [true, false] {
            let h = HandsHarness()
            h.lens.available = lensUp
            h.doTask()
            let started = await h.waitFor { h.delegate.outputs["call_job_1"] != nil }
            XCTAssertTrue(started, "lens up \(lensUp)")
            let note = h.delegate.outputs["call_job_1"]?["note"]?.stringValue
            XCTAssertEqual(note, lensUp ? HandsToolOutput.startedNote
                                        : "Say only: On it. The result comes later as a quoted message. Never invent it.",
                           "lens up \(lensUp)")
            h.doTask(id: "call_job_again")
            let again = await h.waitFor { h.delegate.outputs["call_job_again"] != nil }
            XCTAssertTrue(again, "lens up \(lensUp)")
            XCTAssertEqual(h.delegate.outputs["call_job_again"]?["task"]?.intValue, 1, "the same job (lens up \(lensUp))")
            XCTAssertEqual(h.delegate.outputs["call_job_again"]?["note"]?.stringValue, note, "lens up \(lensUp)")
            h.cleanUp()
        }
    }
}

// MARK: - Quality 25 Oct r3 final merge: the wearer's Stop and a machine result the echo cut

extension HandsRouterHostTests {
    /// Quality's Stop rule against the machine's redelivery. A result whose reply the echo guard cut is owed again only
    /// until the wearer's Stop (`ToolRouter.cancelPendingDelivery`, the router's step of `ConversationController.wearerStop`:
    /// a pinch or band, "stop", the phone, the Lock Screen and the Shortcut). A machine job's result goes back to the job
    /// queue at the router's next tick (`HandsCoordinator.redeliver`) and waits there while the floor is busy. The Stop
    /// took nothing out of that queue, so once the floor was free the result was said again after he stopped Aster. With
    /// no Stop it is still given again, once, with the machine's framing.
    func testAStopTakesAJobResultTheEchoCutOutOfTheJobQueueToo() async {
        for stop in [false, true] {
            let h = HandsHarness()
            defer { h.cleanUp() }
            h.doTask()
            let created = await h.waitFor { h.jobId("call_job_1") != nil }
            XCTAssertTrue(created, "stop \(stop)")
            h.finish("job-1")
            h.tick()
            let first = await h.waitFor { h.delegate.creates.count == 1 }
            XCTAssertTrue(first, "the result's create (stop \(stop))")
            // Its reply, cut by the echo guard as the echo's before any of its audio was audible: owed again.
            h.tools.noteResponseCreated(id: "resp_result")
            h.tools.noteCutForEcho(responseId: "resp_result", cleared: true)
            h.tools.resultResponseDone(responseId: "resp_result", status: "cancelled", hadAudio: false, spokenOver: false)
            XCTAssertEqual(h.records("tool_result_unheard").last?.data["echo"]?.boolValue, true, "setup: the echo's cut")
            // The floor is still busy: the router's next tick hands it back to the job queue, where it waits.
            h.delegate.floorFree = false
            h.delegate.sent.removeAll()
            h.tick()
            XCTAssertTrue(h.hands.owedJobIds.contains("call_job_1"), "setup (stop \(stop)): back in the job queue")
            XCTAssertTrue(h.delegate.creates.isEmpty, "setup (stop \(stop)): not given yet")
            if stop {
                _ = h.tools.cancelPendingDelivery(reason: "lens")
                XCTAssertFalse(h.hands.owedJobIds.contains("call_job_1"), "the Stop takes it out of the job queue")
            }
            h.delegate.floorFree = true
            let given = await h.waitFor(1.5) {
                h.tick()
                return !h.delegate.creates.isEmpty
            }
            let redelivered = h.records("hands_delivery").filter { $0.data["redelivery"]?.boolValue == true }.count
            if stop {
                XCTAssertFalse(given, "never said again after the Stop: \(h.delegate.injected)")
                XCTAssertEqual(redelivered, 0, "no redelivery after the Stop")
                XCTAssertFalse(h.delegate.injected.contains(HandsNotes.redeliver(number: 1, label: "Flights WAW")))
            } else {
                XCTAssertTrue(given, "with no Stop it is given again")
                XCTAssertEqual(h.delegate.creates.count, 1, "once")
                XCTAssertEqual(redelivered, 1, "through the job queue")
                XCTAssertEqual(h.delegate.injected.last, HandsNotes.redeliver(number: 1, label: "Flights WAW"))
            }
        }
    }
}
