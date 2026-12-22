// Wave 2 cloud bridge (P8c; docs/wave2/cloud-bridge-design.md §1.6, §5.5-§5.11, §9 case 31 and its Critique B2, B4, B6,
// S8, S9, S10, S17, S27): the hands coordinator wired into the REAL ConversationController (ConversationController+Hands),
// LensController (the Debug stand-in display), ToolRouter, HistoryStore and memory archive, hosted (inside the Debug app).
// A scripted lane stands in for aster-api's hands routes and a recording notifier for UNUserNotificationCenter; the
// lens events are routed the way AppModel's loop routes them (the hands line before the conversation). Built on s1023:
// r2's declined-turn path (+Addressing) is not in this tree, so B4 is pinned on s1023's side-talk path (a turn answered
// with wait_for_user), which is where r2 declines. Requests, labels, questions and results are synthetic; nothing here
// has run against aster-api with the lane, the bridge, the phone or the glasses [HW].

import XCTest
@testable import AsterPocket

// MARK: - Doubles

private final class SilentTrack: CaptureTrackControl {
    var captureEnabled = false
    func setCaptureEnabled(_ enabled: Bool) { captureEnabled = enabled }
}

private final class SilentEarcons: EarconPlaying {
    func play(_ earcon: Earcon) {}
    func playFaultClose() {}
}

private final class HostKeys: MemoryKeyStore, @unchecked Sendable {
    private var key: Data?
    func loadOrCreateMasterKey() throws -> Data {
        if let key { return key }
        let new = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        key = new
        return new
    }
    func hasSyncedCopy() -> Bool { false }
    func setSyncedCopy(_ enabled: Bool) throws {}
    func adoptSyncedCopyIfPresent() throws -> Bool { false }
    func destroy() throws { key = nil }
}

/// UNUserNotificationCenter as the coordinator sees it.
@MainActor
private final class RecordingNotifier: HandsNotifying {
    var posted: [HandsNotificationContent] = []
    var withdrawn: [String] = []
    func post(_ content: HandsNotificationContent) { posted.append(content) }
    func withdraw(ids: [String]) { withdrawn += ids }
}

/// A quick check that never answers (it stays running on the board).
final class HangingQuickURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

/// aster-api's hands lane, scripted: every call answers at once (a cancel after `cancelDelay`) and is recorded; the
/// events long-poll answers an empty page after a short wait. Its status and its pages say `halted` as set.
private final class Lane: HandsAPIClient, @unchecked Sendable {
    private let lock = NSLock()
    private var creates: [HandsCreateRequest] = []
    private var decisions: [String] = []
    private var stops = 0
    private var cancels = 0
    private var cancelWait: Double = 0
    private var stopped = false
    private var statuses = 0
    private var polls = 0
    private var number = 0
    private var loseReplies = false
    private var made: [HandsJob] = []
    private var replyDelay: Double = 0
    private var noMachine = false

    var handsLaneMissing: Bool { false }
    /// No machine is paired to the lane: its status says `never` (Responsive round, fast-reply).
    var unpaired: Bool {
        get { lock.withLock { noMachine } }
        set { lock.withLock { noMachine = newValue } }
    }
    var createRequests: [HandsCreateRequest] { lock.withLock { creates } }
    var decided: [String] { lock.withLock { decisions } }
    var stopAllCalls: Int { lock.withLock { stops } }
    var cancelCalls: Int { lock.withLock { cancels } }
    var statusCalls: Int { lock.withLock { statuses } }
    var pollCalls: Int { lock.withLock { polls } }
    /// Seconds the lane takes to answer a cancel (the phone's cancel POST is on its way meanwhile).
    var cancelDelay: Double {
        get { lock.withLock { cancelWait } }
        set { lock.withLock { cancelWait = newValue } }
    }
    /// The workspace is halted (stop everything from elsewhere): the status and every events page say so.
    var halted: Bool {
        get { lock.withLock { stopped } }
        set { lock.withLock { stopped = newValue } }
    }
    /// The lane makes each job but its create reply is lost on the way back (the phone's 15 s timeout, a transport
    /// error, the app gone mid-request): the phone sees a timeout while the job runs on the machine.
    var loseCreateReplies: Bool {
        get { lock.withLock { loseReplies } }
        set { lock.withLock { loseReplies = newValue } }
    }
    /// Seconds the lane takes to answer a create, or to fail it with `loseCreateReplies` (the phone's timeout): a reply
    /// that lands after the conversation that asked ended.
    var createReplyDelay: Double {
        get { lock.withLock { replyDelay } }
        set { lock.withLock { replyDelay = newValue } }
    }
    /// The jobs the lane made, as its JobViews (WIRE §6: no request, heard words or clientJobId).
    var madeJobs: [HandsJob] { lock.withLock { made } }
    /// The workspace's job counter (WIRE §2: every job ever made, never reused, not the voice model's task number): the
    /// next job made is number `jobCounter + 1`.
    var jobCounter: Int {
        get { lock.withLock { number } }
        set { lock.withLock { number = newValue } }
    }

    static func jobId(_ n: Int) -> String { String(format: "j_%016x", n) }

    static let online = HandsMachine(state: .online, bridgeId: "b1", name: "Aster VM", runtime: "openclaw", version: "1.0",
                                     runtimeVersion: "2026.10.1", gateway: .up, admin: true, update: nil, updateAt: nil,
                                     lastSeen: Date())

    static func status(_ machine: HandsMachine = online, halted: Bool = false) -> HandsStatusReply {
        HandsStatusReply(lane: 1, halted: halted, open: 0, upSeq: 0, machine: machine, maxOpen: 5, maxRunning: 3)
    }

    func handsCreateJob(_ request: HandsCreateRequest) async throws -> HandsCreateReply {
        let n: Int = lock.withLock {
            creates.append(request)
            number += 1
            return number
        }
        var job = HandsJob(jobId: Self.jobId(n), no: n, state: .running, kind: request.kind, label: request.label,
                           understood: request.understood, createdAt: Date(), startedAt: Date(),
                           limits: HandsKindLimits.of(request.kind).limits)
        let (lost, wait): (Bool, Double) = lock.withLock {
            made.append(job)
            return (loseReplies, replyDelay)
        }
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        if lost { throw AsterAPIError.timeout }
        job.clientJobId = request.clientJobId
        job.request = request.request
        job.heard = request.heard
        return HandsCreateReply(job: job, machine: Self.online)
    }

    func handsStatus() async throws -> HandsStatusReply {
        let (halted, none): (Bool, Bool) = lock.withLock {
            statuses += 1
            return (stopped, noMachine)
        }
        return Self.status(none ? .never : Self.online, halted: halted)
    }

    func handsEvents(after cursor: Int, wait seconds: Int) async throws -> HandsEventsPage {
        lock.withLock { polls += 1 }
        try await Task.sleep(nanoseconds: 300_000_000)
        return HandsEventsPage(events: [], next: cursor, resync: false, halted: halted, machine: nil, retryAfterMs: nil)
    }

    func handsJobs(includeClosed: Bool) async throws -> HandsJobsReply {
        HandsJobsReply(jobs: [], upSeq: 0, skippedJobIds: [])
    }

    func handsDecideQuestion(jobId: String, ref: String, choice: Int?, text: String?, source: HandsDecisionSource,
                             clientId: String) async throws {
        lock.withLock { decisions.append("\(jobId):\(ref):\(choice.map(String.init) ?? text ?? "")") }
    }

    func handsDecideConfirm(jobId: String, ref: String, decision: HandsConfirmDecision, source: HandsDecisionSource,
                            shownMs: Int, clientId: String) async throws {
        lock.withLock { decisions.append("\(jobId):\(ref):\(decision.rawValue)") }
    }

    func handsCancel(jobId: String, clientId: String) async throws -> HandsCancelReply {
        let wait: Double = lock.withLock {
            cancels += 1
            return cancelWait
        }
        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        return HandsCancelReply(state: .cancelling)
    }

    func handsStopAll(source: HandsStopSource, clientId: String) async throws -> HandsStopAllReply {
        lock.withLock { stops += 1 }
        return HandsStopAllReply(jobs: 1, halted: true)
    }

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

// MARK: - The harness

/// The real conversation, lens, router, History and coordinator, wired as AppModel+Hands wires them.
@MainActor
private final class Harness {
    let dir: URL
    let log: ProbeLog
    let lane = Lane()
    let notifier = RecordingNotifier()
    let tools: ToolRouter
    let conversation: ConversationController
    let display: LensDisplay
    let lens: LensController
    let history: HistoryStore
    let store: HandsStore
    let hands: HandsCoordinator
    let pump: HandsEventPump
    /// What the wear sensors and the camera say (AppModel adds the wear; the conversation the camera).
    var cameraBusy = false
    var don = "unknown"
    /// Lens actions the conversation received (the hands line let them through).
    var conversationActions: [(LensAction, String)] = []
    private var lensPump: Task<Void, Never>?
    private var seq = 0

    /// `relaunching`: the folder of an earlier harness the app was killed in (`shutDown`): the same files (the machine's
    /// jobs, History, the journal's folder), a new coordinator, router, conversation and lens, as after a relaunch.
    init(flagHands: Bool = true, undoSeconds: Int = 10, paired: Bool = true, laneUnpaired: Bool = false,
         relaunching earlier: URL? = nil) {
        dir = earlier ?? FileManager.default.temporaryDirectory.appendingPathComponent("hands-coordinator-\(UUID().uuidString)")
        log = ProbeLog(directory: dir.appendingPathComponent(earlier == nil ? "probe" : "probe-relaunch"))
        let base = URL(string: "https://stub.aster.invalid/")!
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: base.absoluteString)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HangingQuickURLProtocol.self]
        let api = AsterAPI(baseURL: base, testDevice: device, session: URLSession(configuration: config))
        tools = ToolRouter(api: api, log: log)
        // Merged with r2: a live call's channel is r2's Debug recorder (as R2CreateGateHostTests has it). r2 sends a phone
        // line with a tracked send and drops it (send_failed) when no channel takes it, so a client with no data channel
        // would lose every line a test expects.
        let realtime = RealtimeClient()
        realtime.debugSentEventsForTests = []
        conversation = ConversationController(realtime: realtime, audio: AudioRoute(), lens: LensDisplay(),
                                              tools: tools, speech: SpeechSource(), api: api, log: log)
        conversation.micGate = MicGate(track: SilentTrack(), earcons: SilentEarcons())
        history = HistoryStore(directory: dir.appendingPathComponent("history"), retention: .all)
        conversation.history = history
        display = LensDisplay(log: log)
        display.debugAcceptSendsForTests = true
        lens = LensController(display: display, log: log)
        lens.displayStartGate = { .open }
        conversation.lensController = lens
        store = HandsStore(directory: dir.appendingPathComponent("hands"))
        hands = HandsCoordinator(router: tools, api: lane, store: store, log: log)
        pump = HandsEventPump(api: lane, store: store, log: log)
        hands.pump = pump
        pump.onChanges = { [weak hands] changes in hands?.handle(changes) }
        hands.notifier = notifier
        hands.decidedNoteSeconds = 0.4
        conversation.handsConnect(hands)
        let conversationReadings = hands.readings
        hands.readings = { [unowned self] in
            var r = conversationReadings()
            r.cameraBusy = r.cameraBusy || self.cameraBusy
            r.don = self.don
            return r
        }
        var settings = ExperienceSettings()
        settings.flagHands = flagHands
        settings.handsSendUndoSeconds = undoSeconds
        lane.unpaired = laneUnpaired   // before the switch's first status probe
        hands.applySettings(settings)
        // AppModel's lens-event loop: the hands line first (owned frames), then the conversation.
        let stream = lens.events
        lensPump = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self else { return }
                if case .action(let action, let frameId, let source) = event {
                    if self.hands.handleLensTap(action, frameId: frameId, source: source) { continue }
                    self.conversationActions.append((action, frameId))
                }
                self.conversation.handle(lensEvent: event)
            }
        }
        if paired { store.applyStatus(Lane.status()) }
    }

    func cleanUp() {
        lensPump?.cancel()
        pump.stop()
        try? FileManager.default.removeItem(at: dir)
    }

    /// The app killed: its tasks stop, its files stay for the next launch (`Harness(relaunching: dir)`).
    func shutDown() {
        lensPump?.cancel()
        pump.stop()
    }

    // MARK: Conversation and lens

    /// A live call with the mic open and the lens up (S1023LensGateHostTests' stand-in display).
    func startConversation(lensUp: Bool = true) async {
        conversation.phase = .live
        conversation.channelOpen = true
        _ = conversation.gate.open(.userTalk)
        if history.currentId == nil { history.begin() }
        conversation.recentContextReset()
        hands.conversationStarted()
        guard lensUp else { return }
        voice(.listening)
        await settle()
        display.debugAttachForTests()
        let up = await waitFor { self.lens.availability == .available }
        if !up { lens.debugForceAvailableForTests() }
    }

    func endConversation() {
        conversation.phase = .off
        conversation.channelOpen = false
        hands.conversationEnded()
        history.end()
    }

    /// The memory learner takes asides only with the vault on (ConversationController+Memory: memoryAutoActive and
    /// flagMemoryVault), as HistoryContextHostTests sets it.
    func enableMemoryVault() {
        var x = conversation.experience
        x.flagMemoryVault = true
        conversation.experience = x
    }

    func voice(_ state: VoiceState) {
        var v = VoiceLensSnapshot()
        v.voice = state
        lens.voiceChanged(v)
    }

    func tap(_ action: LensAction, _ frameId: String) {
        lens.debugTapForTests(LensActionTap(action: action, frameId: frameId, nonce: UUID().uuidString,
                                            monoNs: ProbeClock.monoNs(), sinceSendMs: nil))
    }

    /// The frame the lens shows now, and its words.
    var frameOnLens: LensFrame? { lens.mirror?.frame }
    var lensLines: [String] { frameOnLens?.content.map { CardText.lines(of: $0) } ?? [] }

    /// The machine decision card on the lens now (its frame id), if any.
    var decisionFrame: String? {
        guard let frame = frameOnLens, frame.id.hasPrefix(HandsLensCopy.decisionFramePrefix) else { return nil }
        return frame.id
    }

    func send(_ event: RealtimeServerEvent) {
        conversation.handle(update: .server(event, receivedMonoNs: ProbeClock.monoNs()))
    }

    // MARK: Jobs

    func call(_ name: String, _ arguments: String, id: String, response: String? = nil) -> RealtimeFunctionCall {
        RealtimeFunctionCall(callId: id, name: name, arguments: arguments, itemId: nil, responseId: response)
    }

    /// do_task as the model calls it; returns the server job id once the create answered.
    @discardableResult
    func startJob(_ request: String = "find the cheapest direct flight to Warsaw on the 2nd", kind: String = "prices",
                  label: String = "Flights WAW", id: String = "call_job_1") async -> String? {
        let args = #"{"request":"\#(request)","label":"\#(label)","understood":"cheapest direct flight Warsaw","kind":"\#(kind)"}"#
        tools.handleCompleted([call("do_task", args, id: id)], responseHadAudio: true)
        _ = await waitFor { self.hands.jobId(forBoardItem: id) != nil }
        return hands.jobId(forBoardItem: id)
    }

    struct NoJob: Error {}

    /// startJob, failing the test when the create never answered.
    func newJob(_ request: String = "find the cheapest direct flight to Warsaw on the 2nd", kind: String = "prices",
                label: String = "Flights WAW", id: String = "call_job_1") async throws -> String {
        guard let job = await startJob(request, kind: kind, label: label, id: id) else { throw NoJob() }
        return job
    }

    /// One up event, as the event pump applies it (nil job: a workspace notice).
    func event(_ jobId: String?, _ payload: HandsUpPayload) {
        seq += 1
        let page = HandsEventsPage(events: [HandsUpEvent(seq: seq, jobId: jobId, at: Date(), bridgeAt: nil, payload: payload)],
                                   next: seq, resync: false, halted: false, machine: nil, retryAfterMs: nil)
        hands.handle(store.apply(page))
    }

    static func question(_ ref: String = "q1") -> HandsQuestion {
        HandsQuestion(ref: ref, header: "Airports", question: "Which airport?", options: ["Heathrow only", "Gatwick or Luton"],
                      multi: false, other: false, expiresAt: Date().addingTimeInterval(600))
    }

    static func confirm(_ ref: String = "c1") -> HandsConfirm {
        HandsConfirm(ref: ref, verb: .send, title: "Send this?", target: "Sam Patel \u{00B7} gmail.com", recipients: ["Sam Patel"],
                     preview: "Running ten minutes late", risk: .external, source: "message-send",
                     expiresAt: Date().addingTimeInterval(600))
    }

    /// A send to someone else (its target and its one recipient name them).
    static func send(_ ref: String, to name: String) -> HandsConfirm {
        var confirm = confirm(ref)
        confirm.target = name + " \u{00B7} gmail.com"
        confirm.recipients = [name]
        return confirm
    }

    static func result(hero: String = "£84", checked: Date = Date(), isPrivate: Bool = false) -> HandsResult {
        let source = HandsSource(name: "Google Flights", url: URL(string: "https://www.google.com/travel/flights")!)
        return HandsResult(hero: hero, label: "Ryanair 07:10 STN", rows: [HandsResultRow(label: "easyJet 09:40", value: "£91")],
                           summary: "Synthetic summary that stays on the phone.", sources: [source], checkedAt: checked,
                           confidence: .checked, isPrivate: isPrivate, stoppedAt: nil)
    }

    func finish(_ jobId: String, hero: String = "£84", isPrivate: Bool = false) {
        event(jobId, .result(Self.result(hero: hero, isPrivate: isPrivate)))
    }

    // MARK: Waiting and reading

    func tick() { tools.tick() }

    func settle(_ seconds: Double = 0.1) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// The conversation's ticker runs from a call's start to its end (ConversationController.startTicker): the app's
    /// router never ticks between calls.
    var callRuns: Bool { conversation.phase != .off && !ConversationController.isEnded(conversation.phase) }

    /// Ticks the router as the conversation's ticker does (only while a call runs) until `condition` holds; true when
    /// it did.
    func waitFor(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            if callRuns { tools.tick() }
            await settle(0.03)
        }
        return true
    }

    /// Waits for `condition` with no router tick at all (what the phone does between calls); true when it held.
    func waitWithoutTicks(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            await settle(0.03)
        }
        return true
    }

    func records(_ ev: String) -> [ProbeRecord] { log.tail(limit: 2000).filter { $0.ev == ev } }

    /// The function output the app sent for a tool call (r2's recorder of the live call's channel), decoded.
    func output(_ callId: String) -> JSONValue? {
        for event in conversation.realtime.debugSentEventsForTests ?? [] {
            if case .functionCallOutput(let id, let text) = event, id == callId { return JSONValue.decode(Data(text.utf8)) }
        }
        return nil
    }

    /// task_result as the model calls it, through the router; its output once the app sent it.
    func taskResult(_ number: Int, id: String) async throws -> JSONValue {
        tools.handleCompleted([call("task_result", #"{"task":\#(number)}"#, id: id)], responseHadAudio: false)
        _ = await waitFor { self.output(id) != nil }
        return try XCTUnwrap(output(id), "no output for \(id)")
    }

    /// The model's Tasks lines now (the context block's `pending`).
    var tasksLines: String { tools.pendingLine(now: tools.now) ?? "" }

    /// The reasons of every create the router sent or deferred.
    var createReasons: [String] {
        log.tail(limit: 2000).compactMap { r in
            guard r.ev == "tool_create_sent" || r.ev == "tool_create_deferred" else { return nil }
            return r.data["reason"]?.stringValue
        }
    }

    var historyCards: [HistoryCardEntry] { history.current?.cards ?? [] }

    func boardItem(_ id: String) -> TaskItem? { tools.board.task(id: id) }

    /// The `hands_undo` outcomes so far, oldest first.
    var undoOutcomes: [String] { records("hands_undo").compactMap { $0.data["outcome"]?.stringValue } }

    /// Creates asked of the router with this reason, sent at once or deferred (one record each: a deferred one's later
    /// send is logged with its trigger as the reason).
    func asked(_ reason: String) -> Int { createReasons.filter { $0 == reason }.count }

    /// The `hands_card` lines of one card kind.
    func cards(_ kind: HandsCard.Kind) -> [ProbeRecord] {
        records("hands_card").filter { $0.data["kind"]?.stringValue == kind.rawValue }
    }

    /// The phone in his pocket, locked: LensForegroundGate lets the app's own display starts go (HandsLensHostTests).
    static let locked = LensGateReading(appState: "background", protectedDataAvailable: false, lockNoticeAge: nil)
}

// MARK: - Tests

@MainActor
final class HandsCoordinatorHostTests: XCTestCase {
    // MARK: Decisions on the lens

    /// Design §5.5, §5.7, crit S8: a pinch on a question's option (after the 1.0 s guard) answers the machine directly;
    /// the card keeps "Sent to your machine" for its 2.5 s, then leaves; a second pinch on it is dropped; History notes
    /// the answer.
    func testQuestionPinchSendsDecideAndNote() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob()
        h.event(job, .question(Harness.question()))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up, "the question card")
        let frame = try XCTUnwrap(h.decisionFrame)
        XCTAssertEqual(h.frameOnLens?.rail?.primary, .choiceA)
        await h.settle(1.1)                          // the pinch guard arms 1.0 s after the send
        h.tap(.choiceA, frame)
        let sent = await h.waitFor { h.lane.decided == ["\(job):q1:1"] }
        XCTAssertTrue(sent, "\(h.lane.decided)")
        XCTAssertFalse(h.conversationActions.contains { $0.1 == frame }, "the conversation never sees a machine pinch")
        let flashed = await h.waitFor { h.records("lens_note_flash").contains { $0.data["frame_id"]?.stringValue == frame } }
        XCTAssertTrue(flashed, "Sent to your machine on the decided card")
        XCTAssertEqual(h.decisionFrame, frame, "the card stays up for its note")
        h.tap(.choiceB, frame)
        let gone = await h.waitFor { h.decisionFrame == nil }
        XCTAssertTrue(gone, "the card leaves after its note")
        await h.settle(0.2)
        XCTAssertEqual(h.lane.decided.count, 1, "a second pinch on a decided card is dropped")
        XCTAssertTrue(h.historyCards.contains { $0.summary == "Machine: answered \"Heathrow only\"" },
                      "\(h.historyCards.map(\.summary))")
    }

    /// Design §5.7, crit B2: Approve on an OK to send holds it in the undo window (L4b, Cancel); Cancel denies it; when
    /// the window runs out with Cancel showing, the approval goes.
    func testUndoWindowCancelDeniesTimeoutApproves() async throws {
        let h = Harness(undoSeconds: 1)
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob("send Sam a message that I am running late", kind: "errand",
                                                 label: "Message Sam")
        h.event(job, .confirm(Harness.confirm("c1")))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up)
        let okFrame = try XCTUnwrap(h.decisionFrame)
        XCTAssertEqual(h.frameOnLens?.rail?.primary, .decline, "Decline first (crit B3)")
        await h.settle(1.1)
        h.tap(.approve, okFrame)
        let undo = await h.waitFor { h.decisionFrame != nil && h.decisionFrame != okFrame }
        XCTAssertTrue(undo, "L4b replaces the OK card")
        let undoFrame = try XCTUnwrap(h.decisionFrame)
        XCTAssertEqual(h.frameOnLens?.rail?.primary, .cancel)
        XCTAssertTrue(h.hands.undoWindowOpen)
        XCTAssertTrue(h.lane.decided.isEmpty, "held, not sent")
        h.tap(.cancel, undoFrame)                    // Cancel is never held back
        let denied = await h.waitFor { h.lane.decided == ["\(job):c1:deny"] }
        XCTAssertTrue(denied, "\(h.lane.decided)")
        XCTAssertFalse(h.hands.undoWindowOpen)
        XCTAssertTrue(h.historyCards.contains { $0.summary == "Machine: declined a send to Sam Patel" },
                      "\(h.historyCards.map(\.summary))")
        XCTAssertFalse(h.historyCards.contains { $0.summary.contains("Running ten minutes late") }, "never the preview")

        // The second OK: no Cancel within the window, so it goes.
        _ = await h.waitFor { h.decisionFrame == nil }
        h.event(job, .confirm(Harness.confirm("c2")))
        let again = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(again)
        let ok2 = try XCTUnwrap(h.decisionFrame)
        await h.settle(1.1)
        h.tap(.approve, ok2)
        let approved = await h.waitFor(4) { h.lane.decided.last == "\(job):c2:approve" }
        XCTAssertTrue(approved, "\(h.lane.decided)")
        XCTAssertEqual(h.records("hands_undo").last?.data["outcome"]?.stringValue, "sent")
        XCTAssertTrue(h.historyCards.contains { $0.summary == "Machine: approved a send to Sam Patel" })
    }

    /// Crit B2: the countdown runs only while L4b shows its Cancel; while Aster speaks (Speaking · Stop) it pauses, and
    /// it resumes with at least 3 s left.
    func testUndoCountdownPausesWhileCancelHidden() async throws {
        let h = Harness(undoSeconds: 2)
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob("send Sam a message that I am running late", kind: "errand",
                                                 label: "Message Sam")
        h.event(job, .confirm(Harness.confirm("c1")))
        _ = await h.waitFor { h.decisionFrame != nil }
        let okFrame = try XCTUnwrap(h.decisionFrame)
        await h.settle(1.1)
        h.tap(.approve, okFrame)
        let undo = await h.waitFor { h.frameOnLens?.rail?.primary == .cancel }
        XCTAssertTrue(undo)
        // The window has counted down with Cancel showing, so Cancel coming back below is a resume.
        let counting = await h.waitFor { (h.hands.debugUndoSecondsLeftForTests ?? 2) < 1.9 }
        XCTAssertTrue(counting, "the window counts down while Cancel shows")
        h.voice(.speaking)                           // Aster talks: the rail is Speaking · Stop, Cancel is hidden
        let hidden = await h.waitFor { h.frameOnLens?.rail?.primary == .stop }
        XCTAssertTrue(hidden)
        await h.settle(2.2)                          // longer than the whole window
        XCTAssertTrue(h.lane.decided.isEmpty, "paused while Cancel is hidden")
        XCTAssertTrue(h.hands.undoWindowOpen)
        h.voice(.listening)
        let back = await h.waitFor { h.frameOnLens?.rail?.primary == .cancel }
        XCTAssertTrue(back)
        let resumed = await h.waitFor { (h.hands.debugUndoSecondsLeftForTests ?? 0) >= 2.5 }
        XCTAssertTrue(resumed, "at least 3 s once Cancel is back: \(String(describing: h.hands.debugUndoSecondsLeftForTests))")
        await h.settle(1.5)
        XCTAssertTrue(h.lane.decided.isEmpty, "the resumed window still runs")
        let sent = await h.waitFor(4) { h.lane.decided == ["\(job):c1:approve"] }
        XCTAssertTrue(sent, "\(h.lane.decided)")
    }

    /// A held send whose item is settled without the phone (answered in OpenClaw's own UI, or its job closed) ends its
    /// window at once: nothing is posted, the undo card says why, and the window no longer holds job deliveries back.
    func testHeldSendEndsWithoutAPostWhenItsItemIsSettledElsewhere() async throws {
        let h = Harness(undoSeconds: 2)
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob("send Sam a message that I am running late", kind: "errand", label: "Message Sam")
        h.event(job, .confirm(Harness.confirm("c1")))
        _ = await h.waitFor { h.decisionFrame != nil }
        let okFrame = try XCTUnwrap(h.decisionFrame)
        await h.settle(1.1)
        h.tap(.approve, okFrame)
        let undo = await h.waitFor { h.frameOnLens?.rail?.primary == .cancel }
        XCTAssertTrue(undo)
        let undoFrame = try XCTUnwrap(h.decisionFrame)
        h.event(job, .resolved(HandsResolved(ref: "c1", outcome: .denied, by: .elsewhere)))
        XCTAssertFalse(h.hands.undoWindowOpen, "the window ends with its item")
        let noted = await h.waitFor { h.records("lens_note_flash").contains { $0.data["frame_id"]?.stringValue == undoFrame } }
        XCTAssertTrue(noted, "the undo card says it was answered")
        await h.settle(2.5)                          // past the window
        XCTAssertTrue(h.lane.decided.isEmpty, "nothing posted: \(h.lane.decided)")

        // A phone approval waiting in its window when the job closes: nothing is posted either.
        h.event(job, .confirm(Harness.confirm("c2")))
        _ = await h.waitFor { h.decisionFrame != nil && h.decisionFrame != undoFrame }
        h.hands.decide(jobId: job, ref: "c2", decision: .approve, source: .phone)
        XCTAssertTrue(h.hands.undoWindowOpen)
        h.event(job, .cancelled(HandsCancelled(by: .elsewhere)))
        XCTAssertFalse(h.hands.undoWindowOpen)
        await h.settle(2.5)
        XCTAssertTrue(h.lane.decided.isEmpty, "\(h.lane.decided)")
    }

    /// Fail closed (crit B5's rule, for the undo window): a held send whose Cancel stays hidden past the cap (Aster kept
    /// talking, the mic closed, the lens went away) is denied, never sent, and the window ends.
    func testHeldSendHiddenTooLongIsDenied() async throws {
        let h = Harness(undoSeconds: 10)
        defer { h.cleanUp() }
        h.hands.holdCapSeconds = 1.5
        await h.startConversation()
        let job = try await h.newJob("send Sam a message that I am running late", kind: "errand", label: "Message Sam")
        h.event(job, .confirm(Harness.confirm("c1")))
        _ = await h.waitFor { h.decisionFrame != nil }
        let okFrame = try XCTUnwrap(h.decisionFrame)
        await h.settle(1.1)
        h.tap(.approve, okFrame)
        let undo = await h.waitFor { h.frameOnLens?.rail?.primary == .cancel }
        XCTAssertTrue(undo)
        h.voice(.speaking)                           // Cancel hidden from here on
        let denied = await h.waitFor(4) { h.lane.decided == ["\(job):c1:deny"] }
        XCTAssertTrue(denied, "\(h.lane.decided)")
        XCTAssertFalse(h.hands.undoWindowOpen)
        XCTAssertEqual(h.records("hands_undo").last?.data["outcome"]?.stringValue, "timeout")
    }

    /// Cancelling the job while its own send waits in the undo window (the phone row, the model's cancel_task) denies
    /// the send at once: one deny, never an approve once the window would have run out, and the window ends. The lane
    /// answers a cancel with "cancelling", so the job's later "closed" event cannot be what stops the send.
    func testCancellingTheJobDuringItsUndoWindowDeniesTheSend() async throws {
        let h = Harness(undoSeconds: 2)
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob("send Sam a message that I am running late", kind: "errand", label: "Message Sam")
        h.event(job, .confirm(Harness.confirm("c1")))
        _ = await h.waitFor { h.decisionFrame != nil }
        h.hands.decide(jobId: job, ref: "c1", decision: .approve, source: .phone)
        XCTAssertTrue(h.hands.undoWindowOpen)
        h.conversation.cancelTask(id: "call_job_1")                 // the phone row's Cancel
        XCTAssertFalse(h.hands.undoWindowOpen, "the window ends with the cancel")
        await h.settle(2.6)                                         // past the window
        XCTAssertEqual(h.lane.decided, ["\(job):c1:deny"], "a deny, never an approve")
        XCTAssertEqual(h.undoOutcomes, ["held", "job_cancelled"])

        // The model's cancel_task for the wearer's "cancel the second one" while that job's send waits: the same.
        let job2 = try await h.newJob("post the photo to my Instagram story", kind: "errand", label: "Instagram post",
                                      id: "call_job_2")
        h.event(job2, .confirm(Harness.confirm("c2")))
        h.hands.decide(jobId: job2, ref: "c2", decision: .approve, source: .phone)
        XCTAssertTrue(h.hands.undoWindowOpen)
        let number = try XCTUnwrap(h.boardItem("call_job_2")?.number)
        h.tools.handleCompleted([h.call("cancel_task", #"{"task":\#(number)}"#, id: "call_cancel")], responseHadAudio: false)
        let denied = await h.waitFor { h.lane.decided.contains("\(job2):c2:deny") }
        XCTAssertTrue(denied, "\(h.lane.decided)")
        XCTAssertFalse(h.hands.undoWindowOpen)
        await h.settle(2.6)
        XCTAssertFalse(h.lane.decided.contains { $0.hasSuffix(":approve") }, "\(h.lane.decided)")
        XCTAssertEqual(h.undoOutcomes, ["held", "job_cancelled", "held", "job_cancelled"])
    }

    // MARK: B4: a spoken cancel

    /// Crit B4: a spoken "cancel" in the undo window denies the send on the phone; a plain "stop" with no window open
    /// only stops the speech.
    func testVoiceCancelDuringUndoWindowDenies() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob("send Sam a message that I am running late", kind: "errand",
                                                 label: "Message Sam")
        h.event(job, .confirm(Harness.confirm("c1")))
        _ = await h.waitFor { h.decisionFrame != nil }
        h.hands.decide(jobId: job, ref: "c1", decision: .approve, source: .phone)
        XCTAssertTrue(h.hands.undoWindowOpen)
        h.send(.speechStarted(itemId: "item_1", audioStartMs: 0))
        h.send(.inputTranscriptCompleted(itemId: "item_1", transcript: "Cancel!"))
        let denied = await h.waitFor { h.lane.decided == ["\(job):c1:deny"] }
        XCTAssertTrue(denied, "\(h.lane.decided)")
        XCTAssertFalse(h.hands.undoWindowOpen)
        XCTAssertEqual(h.records("hands_undo").last?.data["outcome"]?.stringValue, "cancelled")

        // No window: "stop" stops the speech and nothing else.
        let stopsBefore = h.records("voice_cmd").filter { $0.data["command"]?.stringValue == "stop" }.count
        h.send(.speechStarted(itemId: "item_2", audioStartMs: 3_000))
        h.send(.inputTranscriptCompleted(itemId: "item_2", transcript: "stop"))
        await h.settle(0.2)
        XCTAssertEqual(h.lane.decided.count, 1, "nothing more is decided")
        XCTAssertEqual(h.records("voice_cmd").filter { $0.data["command"]?.stringValue == "stop" }.count, stopsBefore + 1,
                       "the speech stop")
        XCTAssertEqual(h.lane.stopAllCalls, 0)
    }

    /// Crit B4 on the declined path: the model answers a short "cancel" with wait_for_user (side talk; r2's declined
    /// turn on the merged tree), and the send is still denied: the check runs before the side-talk return.
    func testDeclinedCancelDuringUndoWindowStillDenies() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob("send Sam a message that I am running late", kind: "errand",
                                                 label: "Message Sam")
        h.event(job, .confirm(Harness.confirm("c1")))
        _ = await h.waitFor { h.decisionFrame != nil }
        h.hands.decide(jobId: job, ref: "c1", decision: .approve, source: .phone)
        XCTAssertTrue(h.hands.undoWindowOpen)
        h.send(.speechStarted(itemId: "item_1", audioStartMs: 0))
        h.send(.speechStopped(itemId: "item_1", audioEndMs: 400))
        h.send(.responseCreated(responseId: "resp_1"))
        h.send(.responseDone(responseId: "resp_1", status: "completed", functionCalls: [
            RealtimeFunctionCall(callId: "call_w", name: "wait_for_user", arguments: "{}", itemId: nil, responseId: "resp_1"),
        ]))
        XCTAssertTrue(h.conversation.sideTalkItemIds.contains("item_1"), "the model declined the turn")
        XCTAssertNotNil(h.conversation.lastSideTalkAt, "the side talk is timed for the delivery rules")
        h.send(.inputTranscriptCompleted(itemId: "item_1", transcript: "cancel"))
        let denied = await h.waitFor { h.lane.decided == ["\(job):c1:deny"] }
        XCTAssertTrue(denied, "\(h.lane.decided)")
        XCTAssertFalse(h.hands.undoWindowOpen)
    }

    /// The other half of r2's declined path, as far as s1023 has it: the phone never runs "stop everything" from a
    /// declined (side-talk) turn; the declined path parses without the hands context, so the model, which has
    /// stop_everything, answers a named one once r2's override asks it.
    func testDeclinedNamedStopEverythingIsLeftToTheModel() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        _ = try await h.newJob()
        h.send(.speechStarted(itemId: "item_1", audioStartMs: 0))
        h.send(.responseCreated(responseId: "resp_1"))
        h.send(.responseDone(responseId: "resp_1", status: "completed", functionCalls: [
            RealtimeFunctionCall(callId: "call_w", name: "wait_for_user", arguments: "{}", itemId: nil, responseId: "resp_1"),
        ]))
        h.send(.inputTranscriptCompleted(itemId: "item_1", transcript: "Aster, stop everything"))
        await h.settle(0.3)
        XCTAssertEqual(h.lane.stopAllCalls, 0, "no phone stop from a declined turn")
        XCTAssertFalse(h.createReasons.contains(HandsReason.stopAll))
    }

    // MARK: Stop everything by voice (design §5.7, crit B6)

    /// "Aster, stop everything": running quick checks and longer looks are cancelled, stop_all is POSTed, the phone says
    /// its line, L7 says "Stopping…" until the bridge's halted notice and then its counts, and a held send is denied.
    func testStopEverythingByVoice() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob("send Sam a message that I am running late", kind: "errand",
                                                 label: "Message Sam")
        h.tools.handleCompleted([h.call("quick_search", #"{"query":"price of a Pret flat white","label":"Pret prices"}"#,
                                        id: "call_quick_1")], responseHadAudio: true)
        let running = await h.waitFor { h.boardItem("call_quick_1")?.isRunning == true }
        XCTAssertTrue(running, "a quick check runs")
        h.event(job, .confirm(Harness.confirm("c1")))
        _ = await h.waitFor { h.decisionFrame != nil }
        h.hands.decide(jobId: job, ref: "c1", decision: .approve, source: .phone)
        XCTAssertTrue(h.hands.undoWindowOpen)
        XCTAssertTrue(h.conversation.handsCommandContext.stopEverything, "the machine is on: the phone hears the phrase")

        h.send(.speechStarted(itemId: "item_s", audioStartMs: 0))
        h.send(.inputTranscriptCompleted(itemId: "item_s", transcript: "Aster, stop everything"))
        let posted = await h.waitFor { h.lane.stopAllCalls == 1 }
        XCTAssertTrue(posted)
        XCTAssertEqual(h.boardItem("call_quick_1")?.state, .cancelled(.wearer), "the quick check is cancelled")
        XCTAssertTrue(h.lane.decided.contains("\(job):c1:deny"), "the held send becomes a deny: \(h.lane.decided)")
        XCTAssertFalse(h.hands.undoWindowOpen)
        XCTAssertTrue(h.createReasons.contains(HandsReason.stopAll), "the phone's line: \(h.createReasons)")
        let stopping = await h.waitFor { h.lensLines.first == "Stopping\u{2026}" }
        XCTAssertTrue(stopping, "L7 waits for the bridge: \(h.lensLines)")
        // The bridge's halted notice: L7 says what stopped.
        h.event(nil, .notice(HandsNotice(code: HandsNotice.halted, header: nil, aborted: 1, cronPaused: 0)))
        let acked = await h.waitFor { h.lensLines == ["Stopped", "1 job stopped", "Nothing was sent"] }
        XCTAssertTrue(acked, "\(h.lensLines)")
    }

    /// One "Aster, stop everything" is one stop (crit B6). The phone parses the words and the # Machine block has the
    /// model call stop_everything for them, so both arrive for one turn, in either order (the model's tool-only reply
    /// can complete before the transcript lands; the phone's cancel of that reply can lose the race). Whichever comes
    /// first stops; the other sends, shows and says nothing more: one POST, one L7, one "Stopped everything.", and the
    /// line is never cut by a second speech stop.
    func testOneStopEverythingStopsOnceWhicheverPathComesFirst() async throws {
        for toolFirst in [true, false] {
            let h = Harness()
            defer { h.cleanUp() }
            let order = toolFirst ? "tool first" : "transcript first"
            await h.startConversation()
            _ = try await h.newJob()
            let stopTool = RealtimeFunctionCall(callId: "call_stop", name: "stop_everything", arguments: "{}", itemId: nil,
                                                responseId: "resp_s")
            h.send(.speechStarted(itemId: "item_s", audioStartMs: 0))
            h.send(.speechStopped(itemId: "item_s", audioEndMs: 700))
            h.send(.responseCreated(responseId: "resp_s"))
            if toolFirst {
                h.send(.responseDone(responseId: "resp_s", status: "completed", functionCalls: [stopTool]))
                let stopped = await h.waitFor { h.lane.stopAllCalls == 1 && h.asked(HandsReason.stopAll) == 1 }
                XCTAssertTrue(stopped, "the model's stop (\(order))")
                h.send(.inputTranscriptCompleted(itemId: "item_s", transcript: "Aster, stop everything"))
            } else {
                h.send(.inputTranscriptCompleted(itemId: "item_s", transcript: "Aster, stop everything"))
                let stopped = await h.waitFor { h.lane.stopAllCalls == 1 }
                XCTAssertTrue(stopped, "the phone's stop (\(order))")
                h.send(.responseDone(responseId: "resp_s", status: "completed", functionCalls: [stopTool]))
            }
            let said = await h.waitFor { h.asked(HandsReason.stopAll) >= 1 }
            XCTAssertTrue(said, "the line (\(order))")
            for _ in 0..<20 { h.tick(); await h.settle(0.05) }    // a second POST, L7 or line would be out by now
            XCTAssertEqual(h.lane.stopAllCalls, 1, "one POST (\(order))")
            XCTAssertEqual(h.cards(.stopped).count, 1, "one L7 (\(order))")
            XCTAssertEqual(h.asked(HandsReason.stopAll), 1, "one line (\(order)): \(h.createReasons)")
            let speechStops = h.records("conv_interrupt").filter { $0.data["source"]?.stringValue == "voice" }.count
            XCTAssertEqual(speechStops, toolFirst ? 0 : 1, "the line is never cut by a second stop (\(order))")
            XCTAssertEqual(h.records("tool_result").first { $0.data["name"]?.stringValue == "stop_everything" }?
                .data["ok"]?.boolValue, true, "the model's call is answered (\(order))")
        }
    }

    // MARK: Crit S8: the decided card keeps its note

    /// Crit S8: a decision made off the lens (by voice or the phone) while the card is up leaves "Sent to your machine"
    /// on it for its 2.5 s, then the card clears; with no card up, the task line's tail says it instead.
    func testDecidedCardKeepsItsNoteThenClears() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.hands.decidedNoteSeconds = 0.8
        await h.startConversation()
        let job = try await h.newJob()
        h.event(job, .question(Harness.question("q1")))
        _ = await h.waitFor { h.decisionFrame != nil }
        let frame = try XCTUnwrap(h.decisionFrame)
        h.hands.decide(jobId: job, ref: "q1", decision: .choice(2), source: .phone)
        let flashed = await h.waitFor { h.records("lens_note_flash").contains { $0.data["frame_id"]?.stringValue == frame } }
        XCTAssertTrue(flashed)
        await h.settle(0.3)
        XCTAssertEqual(h.decisionFrame, frame, "kept for the note")
        let gone = await h.waitFor { h.decisionFrame == nil }
        XCTAssertTrue(gone, "then cleared")

        // No card up (the lens went away): the tail changes instead.
        h.lens.hideLens(source: .phone)
        _ = await h.waitFor { h.lens.availability != .available }
        h.event(job, .question(Harness.question("q2")))
        h.tick()
        await h.settle(0.2)
        XCTAssertNil(h.decisionFrame)
        h.hands.decide(jobId: job, ref: "q2", decision: .choice(1), source: .phone)
        let tail = await h.waitFor { h.boardItem("call_job_1")?.detail == HandsLensNote.sent.tail }
        XCTAssertTrue(tail, "\(String(describing: h.boardItem("call_job_1")?.detail))")
    }

    // MARK: Design §9 case 31: the camera

    /// Edge case 31 (capture's decisionCard and cameraBusy are not in this tree, so the coordinator parks the card):
    /// a decision card never goes up while the camera runs and is shown once it stops; a card already up is taken off
    /// for the camera and shown again after it; after 30 s it is phone-only (its phone line and notification).
    func testDecisionCardParkedForTheCameraThenReshown() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        h.hands.cameraParkSeconds = 1.0
        await h.startConversation()
        let job = try await h.newJob()
        h.cameraBusy = true
        h.event(job, .question(Harness.question("q1")))
        for _ in 0..<10 { h.tick(); await h.settle(0.03) }
        XCTAssertNil(h.decisionFrame, "no pinch card while the camera runs")
        h.cameraBusy = false
        let shown = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(shown, "shown once the camera stopped")
        let first = try XCTUnwrap(h.decisionFrame)

        // The camera starts while the card is up: it is parked, then shown again.
        h.cameraBusy = true
        let parked = await h.waitFor { h.decisionFrame == nil }
        XCTAssertTrue(parked, "taken off the lens for the camera")
        h.cameraBusy = false
        let reshown = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(reshown)
        XCTAssertNotEqual(h.decisionFrame, first, "a new send, armed again")

        // Longer than the park limit: phone-only.
        h.cameraBusy = true
        _ = await h.waitFor { h.decisionFrame == nil }
        let phone = await h.waitFor(3) { h.notifier.posted.contains { $0.id == "hands.\(job).needs_you" } }
        XCTAssertTrue(phone, "\(h.notifier.posted.map(\.id))")
        XCTAssertTrue(h.createReasons.contains(HandsReason.phoneQuestion), "its one phone line: \(h.createReasons)")
        h.cameraBusy = false
        for _ in 0..<10 { h.tick(); await h.settle(0.03) }
        XCTAssertNil(h.decisionFrame, "it stays on the phone")
    }

    // MARK: Crit S17: notifications

    /// Crit S17: with no conversation (the lens away), a result posts a local notification with generic words only
    /// (never the label, hero or summary); a needs-you item is time-sensitive with the default sound; a tap on it opens
    /// the job on the Jobs screen (the asterpocket://jobs/<id> URL that CameraNoticeController's branch opens).
    func testNotificationWhenLensAwayIsGenericAndTapOpensJobs() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        let job = try await h.newJob()
        h.endConversation()
        h.finish(job)
        // No call: the app's router does not tick, so the event itself must deliver.
        let posted = await h.waitWithoutTicks { !h.notifier.posted.isEmpty }
        XCTAssertTrue(posted)
        let done = try XCTUnwrap(h.notifier.posted.first)
        XCTAssertEqual(done.id, "hands.\(job).done")
        XCTAssertEqual(done.title, "Machine job done")
        XCTAssertEqual(done.level, .passive)
        XCTAssertEqual(done.sound, .silent)
        for word in ["Flights", "WAW", "£84", "Ryanair", "Synthetic"] {
            XCTAssertFalse(done.title.contains(word) || done.body.contains(word), word)
        }
        XCTAssertEqual(h.records("hands_notify").last?.data["kind"]?.stringValue, "done")

        let job2 = try await h.newJob("send Sam a message that I am running late", kind: "errand",
                                                  label: "Message Sam", id: "call_job_2")
        h.event(job2, .confirm(Harness.confirm("c9")))
        let needs = await h.waitWithoutTicks { h.notifier.posted.contains { $0.id == "hands.\(job2).needs_you" } }
        XCTAssertTrue(needs)
        let ask = try XCTUnwrap(h.notifier.posted.last)
        XCTAssertEqual(ask.level, .timeSensitive)
        XCTAssertEqual(ask.sound, .standard)
        XCTAssertFalse(ask.body.contains("Sam"))

        // The tap: the notification's URL opens the job.
        let url = try XCTUnwrap(CameraNoticeController.handsURL(notificationId: ask.id, userInfo: ["url": ask.url]))
        XCTAssertEqual(url.absoluteString, "asterpocket://jobs/\(job2)")
        XCTAssertNil(CameraNoticeController.handsURL(notificationId: CameraNotice.notificationId,
                                                     userInfo: ["url": CameraNotice.urlString]), "the camera notice keeps its own branch")
        XCTAssertTrue(h.hands.openJobs(from: url))
        XCTAssertEqual(h.hands.jobsRequest?.jobId, job2)
        XCTAssertFalse(h.hands.openJobs(from: URL(string: "asterpocket://talk")!))
        // Resolved: the needs-you notification goes.
        h.hands.decide(jobId: job2, ref: "c9", decision: .deny, source: .phone)
        h.event(job2, .resolved(HandsResolved(ref: "c9", outcome: .denied, by: .aster)))
        XCTAssertTrue(h.notifier.withdrawn.contains(ask.id))
    }

    /// Design §5.11: once the conversation ended, deliveries are the phone's. A result still waiting for the floor when
    /// the call closes, and a result owed again (spoken over), go to the phone then, as their notifications, with no
    /// router tick (the router ticks only during a call) and no create asked of a call that is gone.
    func testDeliveriesWaitingAtTheCallsEndGoToThePhone() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        let job = try await h.newJob()
        let job2 = try await h.newJob("find the cheapest train to Bristol tomorrow morning", kind: "prices",
                                      label: "Trains BRS", id: "call_job_2")
        h.finish(job2, hero: "£31")
        let spoken = await h.waitFor { h.records("hands_delivery").contains { $0.data["kind"]?.stringValue == "result" } }
        XCTAssertTrue(spoken, "the second result is given in the call")
        h.send(.responseCreated(responseId: "resp_busy"))         // Aster answers something else: the floor is taken
        h.finish(job)
        h.hands.redeliver(ResultDelivery(kind: .job, callId: "call_job_2", query: "Trains BRS"))   // spoken over
        for _ in 0..<10 { h.tick(); await h.settle(0.03) }
        XCTAssertFalse(h.tools.deliveryGate.isOpen)
        XCTAssertEqual(h.hands.owedJobIds, ["call_job_1", "call_job_2"], "both wait for the floor")
        XCTAssertTrue(h.notifier.posted.isEmpty)
        let resultCreates = h.createReasons.filter { $0 == HandsReason.result }.count

        h.endConversation()
        let phoned = await h.waitWithoutTicks {
            Set(h.notifier.posted.map(\.id)) == ["hands.\(job).done", "hands.\(job2).done"]
        }
        XCTAssertTrue(phoned, "\(h.notifier.posted.map(\.id))")
        XCTAssertTrue(h.hands.owedJobIds.isEmpty)
        let phoneOnly = h.records("hands_delivery").filter { $0.data["mode"]?.stringValue == "phone_only" }
        XCTAssertEqual(phoneOnly.compactMap { $0.data["why"]?.stringValue }, ["no_conversation", "no_conversation"])
        XCTAssertEqual(h.createReasons.filter { $0 == HandsReason.result }.count, resultCreates, "no create without a call")
    }

    // MARK: Crit B1 on the app-card path

    /// Crit B1 for the app cards (results, failures, Stopped, Offline go up through presentAppCard, which restarts a
    /// dismissed display for the app's own cards): with the wearer's dismiss and the phone locked in his pocket, a
    /// machine card that reaches the lens after the coordinator decided (the send runs after the dismiss) is not sent and
    /// starts nothing, not even a held restart, in either presentAppCard form; stop everything's L7 waits too. Once his
    /// own Talk brings the lens back, the next card goes up: the bridge's halted notice puts L7 with its counts up.
    func testMachineAppCardNeverRestartsDismissedLens() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        _ = try await h.newJob()
        h.hands.debugEndBannersForTests()
        h.tick()
        h.lens.dismissGraceSeconds = 0.05
        let starts = h.display.debugStartsForTests
        h.display.debugStopByGlassesForTests()                    // the wearer's two-finger dismiss
        let dismissed = await h.waitFor { h.lens.availability == .dismissed }
        XCTAssertTrue(dismissed, "\(h.lens.availability)")
        h.lens.displayStartGate = { Harness.locked }              // an app restart would go ahead now (LensForegroundGate)

        let card = try XCTUnwrap(HandsLensCopy.resultCard(Harness.result(), clock: h.hands.clock))
        let plain = await h.conversation.presentHandsCard(card, replacingWork: nil, expectSpeech: false)
        let spoken = await h.conversation.presentHandsCard(card, replacingWork: "call_job_1", expectSpeech: true)
        XCTAssertEqual(plain, .notSent(.lensOff))
        XCTAssertEqual(spoken, .notSent(.lensOff))
        h.hands.stopAll(source: .phone)
        let posted = await h.waitFor { h.lane.stopAllCalls == 1 }
        XCTAssertTrue(posted)
        await h.settle(0.3)
        XCTAssertEqual(h.display.debugStartsForTests, starts, "no display start for a machine card")
        XCTAssertEqual(h.lens.availability, .dismissed, "the lens stays dismissed")
        XCTAssertTrue(h.records("lens_dismiss_restart").isEmpty, "no restart, not even a held one")
        XCTAssertTrue(h.cards(.stopped).allSatisfy { $0.data["sent"]?.boolValue == false }, "L7 not sent")

        // His own Talk restarts the dismissed lens; then the halted notice's L7 goes up.
        h.voice(.paused(.userPinch))
        h.lens.noteWearerTalk()
        h.voice(.listening)
        let back = await h.waitFor { h.lens.availability == .available }
        XCTAssertTrue(back, "\(h.lens.availability)")
        XCTAssertEqual(h.records("lens_dismiss_restart").map { $0.data["reason"]?.stringValue }, ["talk"],
                       "the only restart is the wearer's")
        h.event(nil, .notice(HandsNotice(code: HandsNotice.halted, header: nil, aborted: 1, cronPaused: 0)))
        let acked = await h.waitFor { h.lensLines == ["Stopped", "1 job stopped", "Nothing was sent"] }
        XCTAssertTrue(acked, "\(h.lensLines)")
    }

    // MARK: Crit S10: a new conversation

    /// Crit S10: a conversation start re-seeds the board from the store (open jobs and results not given yet, here after
    /// a relaunch the coordinator knows nothing of), and shows the newest unopened result once, at the first resting
    /// moment, only when it was checked within the last 30 min.
    func testConversationStartReseedsBoardAndReshowsOnce() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let now = Date()
        func job(_ n: Int, _ state: HandsJobState, label: String, closedAgo: TimeInterval? = nil,
                 checkedAgo: TimeInterval? = nil) -> HandsJob {
            var j = HandsJob(jobId: Lane.jobId(n), no: n, state: state, kind: .prices, label: label,
                             understood: "synthetic", createdAt: now.addingTimeInterval(-3_600), startedAt: now.addingTimeInterval(-3_590),
                             limits: HandsKindLimits.of(.prices).limits)
            j.request = "synthetic request number \(n) for the machine"
            if let closedAgo { j.closedAt = now.addingTimeInterval(-closedAgo) }
            if let checkedAgo { j.result = Harness.result(hero: "£\(n)0", checked: now.addingTimeInterval(-checkedAgo)) }
            return j
        }
        let fresh = job(1, .done, label: "Fresh result", closedAgo: 600, checkedAgo: 600)
        let older = job(2, .done, label: "Older result", closedAgo: 2_400, checkedAgo: 2_400)
        let open = job(3, .running, label: "Still running")
        h.store.applySnapshot(HandsJobsReply(jobs: [fresh, older, open], upSeq: 3, skippedJobIds: []), includesClosed: true,
                              requestedAt: now)
        await h.startConversation()
        let seeded = await h.waitFor { h.tools.board.items.filter { $0.kind == .job }.count == 3 }
        XCTAssertTrue(seeded, "\(h.tools.board.items.map(\.title))")
        let items = h.tools.board.items.filter { $0.kind == .job }
        XCTAssertEqual(items.first { $0.title == "Still running" }?.isRunning, true)
        XCTAssertEqual(items.filter { $0.state == .done }.count, 2)
        let shown = await h.waitFor { h.lensLines.first == "£10" }
        XCTAssertTrue(shown, "the fresh result is shown: \(h.lensLines)")
        XCTAssertTrue(items.contains { $0.title == "Older result" })
        await h.settle(0.3)
        for _ in 0..<10 { h.tick(); await h.settle(0.03) }
        XCTAssertEqual(h.records("hands_card").filter { $0.data["kind"]?.stringValue == "result" }.count, 1,
                       "the older result stays a task line (and the phone)")
        XCTAssertEqual(h.tools.board.items.first { $0.title == "Fresh result" }?.opened, true)

        // The next conversation: the fresh result was given, so the only unopened result is the one checked 40 min ago.
        // The re-show runs at the first resting moment (the delivery gate open), shows nothing (the 30 min rule), and
        // the fresh one is not shown twice; the older one stays a task line.
        h.lens.clearCard(id: nil, reason: "done")
        h.endConversation()
        await h.startConversation()
        let resting = await h.waitFor(6) { h.tools.deliveryGate.isOpen }
        XCTAssertTrue(resting, "\(h.tools.deliveryGate)")
        for _ in 0..<15 { h.tick(); await h.settle(0.03) }
        XCTAssertEqual(h.cards(.result).count, 1, "once, and never the result checked 40 min ago")
        XCTAssertNotEqual(h.lensLines.first, "£20")
        let olderItem = try XCTUnwrap(h.tools.board.items.first { $0.title == "Older result" })
        XCTAssertEqual(olderItem.state, .done)
        XCTAssertFalse(olderItem.opened, "it stays a task line (and the phone)")
    }

    // MARK: Memory (design §5.10; crit S9)

    /// Crit S9: a result that lands after its conversation ended goes into that conversation's archive, right behind
    /// its ask line, never into the next one; History writes no card into the next one.
    func testLateResultAsideGoesToTheOriginalConversation() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let archive = MemoryTranscriptArchive(directory: h.dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: HostKeys())
        archive.unlock()
        h.enableMemoryVault()
        let learner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        h.conversation.memoryLearner = learner
        XCTAssertTrue(learner.isActive)
        await h.startConversation(lensUp: false)
        let first = try XCTUnwrap(h.history.currentId)
        let firstStart = try XCTUnwrap(h.history.current?.startedAt)
        let job = try await h.newJob()
        // The history track archived the ask (its line id is kept for the result).
        let ask = MemoryTranscriptLine(id: UUID(), speaker: .aster, text: "find the cheapest direct flight to Warsaw on the 2nd",
                                       at: Date(), aside: "ask", tool: "do_task")
        XCTAssertTrue(learner.asideAppended(conversation: first, startedAt: firstStart, line: ask, after: nil))
        h.conversation.recentContext.askLines["call_job_1"] = ask.id
        // He went on talking after the ask, so the ask is no longer the archive's last line.
        let later = MemoryTranscriptLine(id: UUID(), speaker: .you, text: "and remind me to pack the charger", at: Date())
        archive.append(first, line: later, startedAt: firstStart)
        h.endConversation()
        archive.end(first, at: Date())
        await h.startConversation(lensUp: false)
        let second = try XCTUnwrap(h.history.currentId)
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(h.conversation.recentContext.askLines.isEmpty, "the new conversation's ask lines")

        h.finish(job)
        // The aside is written from the job's event itself (no router tick needed).
        let archived = await h.waitWithoutTicks { archive.transcript(first)?.lines.contains { $0.aside == "result" } == true }
        XCTAssertTrue(archived, "the late result reached the original conversation")
        let lines = try XCTUnwrap(archive.transcript(first)?.lines)
        let askIndex = try XCTUnwrap(lines.firstIndex { $0.id == ask.id })
        XCTAssertEqual(lines.count, askIndex + 3, "\(lines.map { $0.aside ?? $0.text })")
        XCTAssertEqual(lines[askIndex + 1].aside, "result", "right behind its ask, not at the end")
        XCTAssertEqual(lines[askIndex + 2].id, later.id, "his later line stays after it")
        XCTAssertEqual(lines[askIndex + 1].tool, "do_task")
        XCTAssertTrue(lines[askIndex + 1].text.contains("£84"))
        XCTAssertFalse(lines[askIndex + 1].text.contains("Synthetic summary"), "never the summary")
        XCTAssertFalse(archive.transcript(second)?.lines.contains { $0.tool == "do_task" } ?? false, "not the next one")
        XCTAssertFalse(h.historyCards.contains { $0.kind == "job" }, "no History card in the next conversation")
        XCTAssertEqual(h.records("hands_memory").last?.data["late_aside"]?.boolValue, true)
    }

    /// Design §5.10 and §9 case 19: off the record, the job runs but writes no History card and no aside, also when its
    /// result lands after the conversation ended.
    func testOffTheRecordWritesNoHistoryOrAside() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let archive = MemoryTranscriptArchive(directory: h.dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: HostKeys())
        archive.unlock()
        h.enableMemoryVault()
        let learner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        h.conversation.memoryLearner = learner
        XCTAssertTrue(learner.isActive, "the archive takes asides, so their absence below means something")
        await h.startConversation()
        let first = try XCTUnwrap(h.history.currentId)
        h.conversation.setOffRecord(true)
        let job = try await h.newJob()
        let late = try await h.newJob("find the cheapest train to Bristol tomorrow morning", kind: "prices",
                                      label: "Trains BRS", id: "call_job_2")
        XCTAssertEqual(h.lane.createRequests.map(\.offRecord), [true, true])
        h.finish(job)
        let delivered = await h.waitFor { h.records("hands_delivery").contains { $0.data["kind"]?.stringValue == "result" } }
        XCTAssertTrue(delivered)
        await h.settle(0.3)
        XCTAssertFalse(h.historyCards.contains { $0.kind == "job" })
        // The second result lands after the off-the-record conversation ended, with no call (no router tick): the
        // phone takes it, and nothing is written anywhere.
        h.endConversation()
        archive.end(first, at: Date())
        h.finish(late, hero: "£31")
        let given = await h.waitWithoutTicks { h.notifier.posted.contains { $0.id == "hands.\(late).done" } }
        XCTAssertTrue(given, "\(h.notifier.posted.map(\.id))")
        XCTAssertEqual(h.records("hands_delivery").filter { $0.data["kind"]?.stringValue == "result" }.count, 2)
        await h.settle(0.3)
        XCTAssertNil(archive.transcript(first)?.lines.first { $0.tool == "do_task" }, "no aside")
        XCTAssertFalse(h.records("hands_memory").contains { $0.data["late_aside"]?.boolValue == true })
        await h.startConversation(lensUp: false)
        for _ in 0..<10 { h.tick(); await h.settle(0.03) }
        XCTAssertFalse(h.historyCards.contains { $0.kind == "job" }, "no History card in the next conversation")
    }

    /// Design §9 case 18: a private result goes to the lens only (no create, no chime), and History keeps only the label.
    func testPrivateResultIsLensOnlyWithLabelOnlyHistory() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob()
        h.finish(job, isPrivate: true)
        let delivered = await h.waitFor { h.records("hands_delivery").contains { $0.data["kind"]?.stringValue == "result" } }
        XCTAssertTrue(delivered)
        let record = try XCTUnwrap(h.records("hands_delivery").last { $0.data["kind"]?.stringValue == "result" })
        XCTAssertEqual(record.data["mode"]?.stringValue, "lens_only")
        XCTAssertEqual(record.data["why"]?.stringValue, "private")
        await h.settle(0.3)
        XCTAssertFalse(h.createReasons.contains(HandsReason.result), "no create: \(h.createReasons)")
        let card = try XCTUnwrap(h.historyCards.first { $0.kind == "job" })
        XCTAssertEqual(card.summary, "Machine: Flights WAW (private result)")
        XCTAssertNil(card.visual)
        XCTAssertFalse(h.historyCards.contains { $0.summary.contains("£84") || $0.summary.contains("Ryanair") })
    }

    /// Design §5.10: a result in its own conversation adds the History card "Machine: <label> → <hero> · <label>
    /// (<source> HH:mm)" with its fact, never the summary.
    func testResultInItsConversationAddsTheHistoryCard() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob()
        h.finish(job)
        let carded = await h.waitFor { h.historyCards.contains { $0.kind == "job" } }
        XCTAssertTrue(carded)
        let card = try XCTUnwrap(h.historyCards.first { $0.kind == "job" })
        XCTAssertTrue(card.summary.hasPrefix("Machine: Flights WAW \u{2192} £84 \u{00B7} Ryanair 07:10 STN (Google Flights "),
                      card.summary)
        XCTAssertFalse(card.summary.contains("Synthetic summary"))
        guard case .fact(let fact)? = card.visual else { return XCTFail("a fact visual") }
        XCTAssertEqual(fact.value, "£84")
        XCTAssertEqual(fact.label, "Ryanair 07:10 STN")
        XCTAssertTrue(fact.source?.hasPrefix("Google Flights \u{00B7} ") == true)
        XCTAssertTrue(card.sent, "the L5 card went up")
    }

    /// W2 fast answers TF-1 follow-up (the skeptic's nit): the machine's result chime is noted for the thinking ack like
    /// the router's own (`ToolRouter.playResultChime`), so no ack can follow it, even while its create waits: here
    /// behind a phone line that went out while the result's card was on its way.
    func testTheMachinesResultChimeIsNotedForTheThinkingAck() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob()
        h.display.debugHoldCardSendsForTests = true
        h.finish(job)
        let carding = await h.waitFor { h.display.debugHeldSendCountForTests == 1 }
        XCTAssertTrue(carding, "the result's card is on its way")
        XCTAssertNil(h.tools.lastResultEarconAt, "no chime before the card")
        h.tools.speak("Camera's still off.", reason: "camera_perm")
        XCTAssertTrue(h.tools.phoneLineInFlight, "a phone line went out while the card was on its way")
        h.display.debugAnswerHeldSendsForTests(ok: true)
        let noted = await h.waitWithoutTicks { h.tools.lastResultEarconAt != nil }
        XCTAssertTrue(noted, "the machine's result chime was noted")
        let deferred = await h.waitWithoutTicks {
            h.records("tool_create_deferred").contains { $0.data["reason"]?.stringValue == HandsReason.result }
        }
        XCTAssertTrue(deferred, "the result's create was asked for")
        XCTAssertEqual(h.records("tool_create_deferred").last { $0.data["reason"]?.stringValue == HandsReason.result }?
                           .data["why"]?.stringValue, "phone_line", "and waits behind the phone line")
        XCTAssertNil(h.tools.lastResultCreateAt, "so no create has carried it yet: the chime alone stops the ack")
    }

    // MARK: The switch (crit S27) and the inert default

    /// Crit S27: switching Aster's machine off answers a pending OK "Don't" (and a held send), and stops the pump.
    func testSettingOffDeniesPendingConfirmsAndStopsThePump() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        let job = try await h.newJob("send Sam a message that I am running late", kind: "errand",
                                                 label: "Message Sam")
        let job2 = try await h.newJob("post the photo to my Instagram story", kind: "errand",
                                                  label: "Instagram post", id: "call_job_2")
        h.store.noteLane(available: true)
        h.hands.updatePump()
        let running = await h.waitFor { h.pump.isRunning }
        XCTAssertTrue(running, "the pump runs while a conversation is live")
        h.event(job, .confirm(Harness.confirm("c1")))
        h.event(job2, .confirm(Harness.confirm("c2")))
        h.hands.decide(jobId: job2, ref: "c2", decision: .approve, source: .phone)
        XCTAssertTrue(h.hands.undoWindowOpen)
        var off = h.hands.settings
        off.flagHands = false
        h.hands.applySettings(off)
        let denied = await h.waitFor { Set(h.lane.decided) == ["\(job):c1:deny", "\(job2):c2:deny"] }
        XCTAssertTrue(denied, "\(h.lane.decided)")
        XCTAssertFalse(h.hands.undoWindowOpen)
        XCTAssertFalse(h.pump.isRunning, "the pump stops")
        XCTAssertFalse(h.hands.voiceCallWantsHands(tasks: true))
    }

    /// With the switch off (the default): no status probe, no pump, no `hands` on the voice call, no voice phrases; and
    /// AppModel's wiring lines are where they belong.
    func testHandsOffMeansNoProbeNoPumpNoHandsField() async throws {
        let h = Harness(flagHands: false)
        defer { h.cleanUp() }
        let probed = await h.hands.probe(.launch)
        XCTAssertEqual(probed, .skipped)
        await h.startConversation(lensUp: false)
        h.hands.updatePump()
        await h.settle(0.4)
        XCTAssertEqual(h.lane.statusCalls, 0, "no probe")
        XCTAssertEqual(h.lane.pollCalls, 0, "no pump")
        XCTAssertFalse(h.pump.isRunning)
        XCTAssertFalse(h.hands.voiceCallWantsHands(tasks: true))
        XCTAssertEqual(h.conversation.handsCommandContext, .none, "no machine phrases")
        XCTAssertNil(h.hands.machineLine, "no machine line in the context")

        // On, with the lane and a paired machine: `hands` goes on calls with the task board, not without it.
        var on = h.hands.settings
        on.flagHands = true
        h.hands.applySettings(on)
        let answered = await h.waitFor { h.lane.statusCalls >= 1 }
        XCTAssertTrue(answered, "switching on probes")
        _ = await h.waitFor { h.pump.laneAvailable }
        XCTAssertTrue(h.hands.voiceCallWantsHands(tasks: true))
        XCTAssertFalse(h.hands.voiceCallWantsHands(tasks: false))

        // AppModel: one-line hooks in the existing closures (the logic is AppModel+Hands').
        let app = try String(contentsOf: Self.iosRoot.appendingPathComponent("AsterPocket/App/AppModel.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains("options.hands = hands.voiceCallWantsHands(tasks: options.tasks)"))
        let pairing = try XCTUnwrap(app.range(of: "if self.handlePairingLensTap(action, frameId: frameId) { continue }"))
        let handsTap = try XCTUnwrap(app.range(of: "if self.handleHandsLensTap(action, frameId: frameId, source: source) { continue }"))
        XCTAssertLessThan(pairing.lowerBound, handsTap.lowerBound, "the hands line comes after the pairing line")
        let journal = try XCTUnwrap(app.range(of: "wireJournal()\n"))
        let wire = try XCTUnwrap(app.range(of: "wireHands()\n"))
        XCTAssertLessThan(journal.lowerBound, wire.lowerBound)
        XCTAssertTrue(app.contains("if handleHandsURL(url) { return }"))
        XCTAssertTrue(app.contains("handsConversationStarted()"))
        XCTAssertTrue(app.contains("handsConversationEnded()"))
        // +Events: the B4 check before the side-talk return; the parse with the hands context.
        let events = try String(contentsOf: Self.iosRoot.appendingPathComponent(
            "AsterPocket/Conversation/ConversationController+Events.swift"), encoding: .utf8)
        let deny = try XCTUnwrap(events.range(of: "handsDenyHeldApproval(text)"))
        let sideTalk = try XCTUnwrap(events.range(of: "if let itemId, sideTalkItemIds.contains(itemId) {"))
        XCTAssertLessThan(deny.lowerBound, sideTalk.lowerBound)
        XCTAssertTrue(events.contains("VoiceCommandParser.parse(text, picture: pictureCommandContext, hands: handsCommandContext)"))
    }

    // MARK: Helpers

    static var iosRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }
}

// MARK: - Phone review: no decision for a job he cancelled or stopped

extension HandsCoordinatorHostTests {
    /// WIRE §4 Decide refuses a cancelling or stopping job (409 job_closed), and the phone mirrors it. An OK that waits in
    /// the queue (behind an answer, crit S2) when he cancels its job never goes up afterwards, and the phone's own Approve
    /// on the cancelling job posts nothing and writes no "approved" History card.
    func testNoOKCardOrApprovalForAJobHeCancelled() async throws {
        let h = Harness(undoSeconds: 1)
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob("send Sam a message that I am running late", kind: "errand", label: "Message Sam")
        h.send(.responseCreated(responseId: "resp_busy"))            // Aster is answering: the OK waits
        h.event(job, .confirm(Harness.confirm("c1")))
        for _ in 0..<10 { h.tick(); await h.settle(0.03) }
        XCTAssertNil(h.decisionFrame, "it waits behind the answer")
        h.conversation.cancelTask(id: "call_job_1")                  // "cancel the first one", or the phone row
        let cancelling = await h.waitFor { h.store.state.jobs[job]?.state == .cancelling }
        XCTAssertTrue(cancelling, "the lane answers cancelling")
        h.send(.responseDone(responseId: "resp_busy", status: "completed", functionCalls: []))
        let shown = await h.waitFor(2) { h.decisionFrame != nil }
        XCTAssertFalse(shown, "no OK card for a job he cancelled")
        XCTAssertTrue(h.cards(.confirm).isEmpty, "\(h.cards(.confirm))")
        h.hands.decide(jobId: job, ref: "c1", decision: .approve, source: .phone)
        XCTAssertFalse(h.hands.undoWindowOpen, "nothing is held for a cancelling job")
        await h.settle(1.4)
        XCTAssertEqual(h.lane.decided, [], "nothing posted")
        XCTAssertTrue(h.records("hands_decide").contains { $0.data["code"]?.stringValue == "job_closed" })
        XCTAssertFalse(h.historyCards.contains { $0.summary.hasPrefix("Machine: approved") }, "\(h.historyCards.map(\.summary))")
    }

    /// An OK card already on the lens leaves it with his cancel (cancel_task here), and a pinch that still lands on that
    /// frame posts nothing.
    func testCancelTakesTheJobsOKCardOffTheLens() async throws {
        let h = Harness(undoSeconds: 1)
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob("send Sam a message that I am running late", kind: "errand", label: "Message Sam")
        h.event(job, .confirm(Harness.confirm("c1")))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up)
        let frame = try XCTUnwrap(h.decisionFrame)
        let number = try XCTUnwrap(h.boardItem("call_job_1")?.number)
        h.tools.handleCompleted([h.call("cancel_task", #"{"task":\#(number)}"#, id: "call_cancel")], responseHadAudio: false)
        let gone = await h.waitFor { h.decisionFrame != frame }
        XCTAssertTrue(gone, "the OK card leaves with the cancel")
        await h.settle(1.1)                                          // past the pinch guard's arm delay
        h.tap(.approve, frame)
        h.hands.decide(jobId: job, ref: "c1", decision: .approve, source: .lens)
        await h.settle(1.4)
        XCTAssertEqual(h.lane.decided, [], "nothing posted for the job he cancelled")
    }

    /// Stop everything: the jobs it stops take no decision either. An OK still waiting in the queue never replaces L7, and
    /// an approval while the machine is stopped posts nothing (409 hands_halted on the server).
    func testNoOKCardOrApprovalAfterStopEverything() async throws {
        let h = Harness(undoSeconds: 1)
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob("send Sam a message that I am running late", kind: "errand", label: "Message Sam")
        h.send(.responseCreated(responseId: "resp_busy"))
        h.event(job, .confirm(Harness.confirm("c1")))
        for _ in 0..<10 { h.tick(); await h.settle(0.03) }
        XCTAssertNil(h.decisionFrame)
        h.hands.stopAll(source: .phone)
        XCTAssertEqual(h.store.state.jobs[job]?.state, .stopping)
        XCTAssertTrue(h.store.state.halted)
        h.send(.responseDone(responseId: "resp_busy", status: "completed", functionCalls: []))
        let shown = await h.waitFor(2) { h.decisionFrame != nil }
        XCTAssertFalse(shown, "no OK card for a job being stopped")
        h.hands.decide(jobId: job, ref: "c1", decision: .approve, source: .phone)
        XCTAssertFalse(h.hands.undoWindowOpen)
        await h.settle(1.4)
        XCTAssertFalse(h.lane.decided.contains { $0.hasSuffix(":approve") }, "\(h.lane.decided)")
        XCTAssertTrue(h.records("hands_decide").contains {
            ["hands_halted", "job_closed"].contains($0.data["code"]?.stringValue ?? "")
        })
    }
}

// MARK: - Phone review: one held send or post on the lens too

extension HandsCoordinatorHostTests {
    /// One held send or post at a time, on the lens too: while B's phone approval waits in its window, A's OK card (up on
    /// the lens since before) leaves it, so no pinch can land on a card whose Approve would be refused (and whose frame the
    /// lens would then drop every later pinch on). Once B's window ends, A comes back as a new frame with a fresh pinch
    /// guard, and a pinch holds and sends A.
    func testAnotherOKCardLeavesTheLensDuringAHoldAndComesBack() async throws {
        let h = Harness(undoSeconds: 1)
        defer { h.cleanUp() }
        await h.startConversation()
        let a = try await h.newJob("send Sam a message that I am running late", kind: "errand", label: "Message Sam")
        let b = try await h.newJob("email Ann that the meeting moved to Friday", kind: "errand", label: "Email Ann",
                                   id: "call_job_2")
        h.event(a, .confirm(Harness.confirm("c_a")))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up)
        let frameA = try XCTUnwrap(h.decisionFrame)
        h.event(b, .confirm(Harness.send("c_b", to: "Ann Lee")))
        h.hands.decide(jobId: b, ref: "c_b", decision: .approve, source: .phone)   // B's row on the Jobs screen
        XCTAssertTrue(h.hands.undoWindowOpen)
        let left = await h.waitFor { h.decisionFrame != frameA }
        XCTAssertTrue(left, "A's card leaves the lens while B's send waits")
        let bSent = await h.waitFor(4) { h.lane.decided.contains("\(b):c_b:approve") }
        XCTAssertTrue(bSent, "\(h.lane.decided)")
        let back = await h.waitFor(4) { h.decisionFrame != nil && h.decisionFrame != frameA }
        XCTAssertTrue(back, "A comes back as a new frame once B's window ended")
        let again = try XCTUnwrap(h.decisionFrame)
        await h.settle(1.1)
        h.tap(.approve, again)
        let held = await h.waitFor { h.hands.undoWindowOpen }
        XCTAssertTrue(held, "the pinch on the new frame holds A")
        let aSent = await h.waitFor(5) { h.lane.decided.contains("\(a):c_a:approve") }
        XCTAssertTrue(aSent, "\(h.lane.decided)")
        XCTAssertFalse(h.records("hands_decide").contains { $0.data["code"]?.stringValue == "held_busy" })
    }
}

// MARK: - Phone review: a held send posts only for its own open item

extension HandsCoordinatorHostTests {
    /// The approve that ends an undo window goes only for the item it was given for, still open and undecided, on a job
    /// that takes decisions, with the machine not stopped. A resync's snapshot that replaced the item (the resolved event
    /// was lost), or a status page that says the machine is stopped, ends the window with nothing posted and no
    /// "approved" History card; the item on the job now still holds and sends.
    func testHeldSendPostsNothingOnceItsItemIsReplacedOrTheMachineStops() async throws {
        let h = Harness(undoSeconds: 1)
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        let job = try await h.newJob("send Sam a message that I am running late", kind: "errand", label: "Message Sam")
        h.event(job, .confirm(Harness.confirm("c1")))
        h.hands.decide(jobId: job, ref: "c1", decision: .approve, source: .phone)
        XCTAssertTrue(h.hands.undoWindowOpen)
        var view = try XCTUnwrap(h.store.state.jobs[job])
        view.pending = HandsPending(item: .confirm(Harness.send("c2", to: "Ann Lee")), decided: false)
        view.state = .needsYou
        h.hands.handle(h.store.applySnapshot(HandsJobsReply(jobs: [view], upSeq: h.store.state.cursor, skippedJobIds: []),
                                             includesClosed: true, requestedAt: Date()))
        XCTAssertEqual(h.store.state.jobs[job]?.pending?.ref, "c2", "the server's item is another one now")
        XCTAssertFalse(h.hands.undoWindowOpen, "the window ends with its item")
        await h.settle(1.5)
        XCTAssertEqual(h.lane.decided, [], "never an approve for an item that is no longer the job's")
        XCTAssertFalse(h.historyCards.contains { $0.summary.hasPrefix("Machine: approved") }, "\(h.historyCards.map(\.summary))")
        // The item the job holds now: held, then sent.
        h.hands.decide(jobId: job, ref: "c2", decision: .approve, source: .phone)
        let sent = await h.waitFor(4) { h.lane.decided == ["\(job):c2:approve"] }
        XCTAssertTrue(sent, "\(h.lane.decided)")

        // Stopped elsewhere (a status page says halted) while another send waits: nothing is posted.
        let job2 = try await h.newJob("send Bo a message that the train is late", kind: "errand", label: "Message Bo",
                                      id: "call_job_2")
        h.event(job2, .confirm(Harness.send("c3", to: "Bo Chen")))
        h.hands.decide(jobId: job2, ref: "c3", decision: .approve, source: .phone)
        XCTAssertTrue(h.hands.undoWindowOpen)
        h.hands.handle(h.store.applyStatus(HandsStatusReply(lane: 1, halted: true, open: 1, upSeq: h.store.state.cursor,
                                                            machine: Lane.online, maxOpen: 5, maxRunning: 3)))
        XCTAssertFalse(h.hands.undoWindowOpen, "a stopped machine takes no approval")
        await h.settle(1.5)
        XCTAssertFalse(h.lane.decided.contains("\(job2):c3:approve"), "\(h.lane.decided)")
    }
}

// MARK: - Phone review: off the record stays off the record in a later conversation

extension HandsCoordinatorHostTests {
    /// Design §5.10, the journal's own rule ("off the record is never kept"): a job asked off the record whose result
    /// lands in the next conversation, on the record, writes nothing into that conversation's journal (neither the
    /// request nor the result), asks for no spoken machine_result there and writes no History card; only its lens card
    /// carries it.
    func testOffTheRecordJobStaysOutOfTheNextConversation() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let journalDir = h.dir.appendingPathComponent("journal")
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        let journal = ConversationJournal(directory: journalDir)
        journal.enabled = true
        h.history.journal = journal
        h.tools.journal = journal
        await h.startConversation(lensUp: false)
        let first = try XCTUnwrap(h.history.currentId)
        h.conversation.setOffRecord(true)
        let job = try await h.newJob("check the overdraft fee on the joint account at the bank", kind: "lookup",
                                     label: "Bank fee")
        XCTAssertEqual(h.lane.createRequests.map(\.offRecord), [true])
        h.endConversation()
        await h.startConversation()                                  // the next conversation, on the record
        h.conversation.resetMemoryConversation()
        let second = try XCTUnwrap(h.history.currentId)
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(h.conversation.offRecord)
        h.finish(job)
        let delivered = await h.waitFor { h.records("hands_delivery").contains { $0.data["kind"]?.stringValue == "result" } }
        XCTAssertTrue(delivered)
        for _ in 0..<15 { h.tick(); await h.settle(0.03) }
        await h.settle(0.3)
        XCTAssertEqual(h.asked(HandsReason.result), 0, "nothing of it is spoken on the record: \(h.createReasons)")
        XCTAssertFalse(h.historyCards.contains { $0.kind == "job" }, "\(h.historyCards.map(\.summary))")
        XCTAssertTrue(h.cards(.result).contains { $0.data["sent"]?.boolValue == true }, "its lens card carries it")
        h.endConversation()
        var text = ""
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            journal.store.drain()
            text = HandsRouterHostTests.journalText(journalDir, second)
            if !text.isEmpty { break }
            await h.settle(0.05)
        }
        XCTAssertNotNil(HandsRouterHostTests.journalFile(journalDir, second), "the next conversation has its journal file")
        for word in ["overdraft", "call_job_1", "£84", "Ryanair"] {
            XCTAssertFalse(text.contains(word), "\(word) in the next conversation's journal")
        }
        XCTAssertFalse(HandsRouterHostTests.journalText(journalDir, first).contains("overdraft"))
    }
}

// MARK: - Phone review: with the switch off the machine is inert

extension HandsCoordinatorHostTests {
    /// Design §5.11: with the switch off there is no decision and no Cancel (each would reach the server). The jobs' lines
    /// leave the board at once (and stay off after a new conversation's reset), so the phone's Now row and cancel_task
    /// have nothing to cancel; a question card leaves the lens, and neither a pinch on it nor the phone decides anything;
    /// task_reply is refused as unavailable.
    func testSwitchOffMakesTheMachineInert() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob()
        h.event(job, .question(Harness.question("q1")))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up)
        let frame = try XCTUnwrap(h.decisionFrame)
        var off = h.hands.settings
        off.flagHands = false
        h.hands.applySettings(off)
        let gone = await h.waitFor { h.decisionFrame == nil }
        XCTAssertTrue(gone, "the question card leaves the lens")
        XCTAssertNil(h.boardItem("call_job_1"), "the job's line leaves the board")
        h.tools.applyTask(.reset)
        XCTAssertNil(h.boardItem("call_job_1"), "and stays off after a new conversation's reset")
        h.conversation.cancelTask(id: "call_job_1")
        h.tools.handleCompleted([h.call("cancel_task", #"{"task":1}"#, id: "call_cancel")], responseHadAudio: false)
        await h.settle(1.1)
        h.tap(.choiceA, frame)
        h.hands.decide(jobId: job, ref: "q1", decision: .choice(1), source: .phone)
        let reply = await h.hands.taskReply(h.call("task_reply", #"{"task":1,"text":"Heathrow only"}"#, id: "call_reply"),
                                            refusal: nil, origin: nil)
        XCTAssertEqual(reply.output["reason"]?.stringValue, "unavailable", "\(reply.output)")
        await h.settle(0.5)
        XCTAssertEqual(h.lane.cancelCalls, 0, "no Cancel reaches the server")
        XCTAssertEqual(h.lane.decided, [], "no decision reaches it either")
    }

    /// Switched on again, the next conversation re-seeds the open job from the store, with its id and number.
    func testSwitchingOnAgainReseedsTheJobAtTheNextConversation() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        _ = try await h.newJob()
        let number = try XCTUnwrap(h.boardItem("call_job_1")?.number)
        var settings = h.hands.settings
        settings.flagHands = false
        h.hands.applySettings(settings)
        XCTAssertNil(h.boardItem("call_job_1"))
        h.endConversation()
        settings.flagHands = true
        h.hands.applySettings(settings)
        await h.startConversation(lensUp: false)
        let back = await h.waitFor { h.boardItem("call_job_1")?.isRunning == true }
        XCTAssertTrue(back, "\(h.tools.board.items.map(\.id))")
        XCTAssertEqual(h.boardItem("call_job_1")?.number, number)
    }
}

// MARK: - Phone review: the pump stops when the app goes to the background

extension HandsCoordinatorHostTests {
    /// SwiftUI sends no onDisappear when the app goes to the background, so AppModel tells the coordinator the scene's
    /// phase itself (crit S20: a Jobs or Machine screen left open in a backgrounded app keeps nobody looking). Only code
    /// counts: the call commented out fails the test.
    func testAppModelPassesTheScenePhaseToTheMachine() throws {
        let app = try String(contentsOf: Self.iosRoot.appendingPathComponent("AsterPocket/App/AppModel.swift"), encoding: .utf8)
        let body = try XCTUnwrap(SourceCode.body(of: "func sceneDidChange(_ phase: String)", in: SourceCode.withoutComments(app)))
        XCTAssertTrue(body.contains("handsSceneChanged(phase)"), "sceneDidChange tells the machine side")
    }
}

// MARK: - Phone review: tracked jobs leave with their board lines

extension HandsCoordinatorHostTests {
    /// The coordinator's list of the jobs this app run started does not grow for good (each holds his request, and a
    /// removed job its whole copy): a closed job whose board line is gone, with nothing waiting for it, leaves the list
    /// at the conversation's end; an open job stays.
    func testTrackedJobsLeaveWithTheirBoardLines() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        var jobs: [String] = []
        for n in 1...4 {
            jobs.append(try await h.newJob("find the cheapest direct flight to Warsaw, check number \(n)", id: "call_job_\(n)"))
        }
        _ = try await h.newJob("find the cheapest train to Bristol tomorrow morning", label: "Trains BRS", id: "call_job_5")
        for job in jobs { h.event(job, .cancelled(HandsCancelled(by: .elsewhere))) }
        XCTAssertEqual((1...4).compactMap { h.boardItem("call_job_\($0)")?.state }, Array(repeating: .cancelled(.wearer), count: 4))
        h.tools.applyTask(.reset)                                    // a new conversation's reset: the closed lines go
        XCTAssertEqual((1...4).filter { h.boardItem("call_job_\($0)") != nil }, [], "their lines are gone")
        h.endConversation()
        XCTAssertEqual((1...4).filter { h.hands.ownsBoardItem("call_job_\($0)") }, [], "and so are they")
        XCTAssertTrue(h.hands.ownsBoardItem("call_job_5"), "an open job stays")
    }
}

// MARK: - Phone review: show that again on a machine result is its L5

extension HandsCoordinatorHostTests {
    /// "Show that again" on a machine job's result puts its L5 card up again through the coordinator, never the quick
    /// card path: no second History card (rows and all), and no "save that" ground (a web result never becomes a note).
    func testShowThatAgainOnAMachineResultIsItsL5Card() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob()
        h.finish(job)
        let carded = await h.waitFor { h.cards(.result).count == 1 && h.historyCards.contains { $0.kind == "job" } }
        XCTAssertTrue(carded)
        await h.settle(0.3)
        let before = h.historyCards.map(\.summary)
        XCTAssertTrue(h.tools.reshowNewestResult())
        let again = await h.waitFor { h.cards(.result).count == 2 }
        XCTAssertTrue(again, "L5 again")
        await h.settle(0.3)
        XCTAssertEqual(h.historyCards.map(\.summary), before, "no History card of the quick path")
        XCTAssertNil(h.conversation.lastShownCard, "no save-that ground")
        XCTAssertEqual(h.lensLines.first, "£84")
    }
}

// MARK: - Phone finish: a question that names a payment takes no answer

extension HandsCoordinatorHostTests {
    /// The re-check's probe: the payment is named only in the question, its options are neutral.
    static func paymentQuestion(_ ref: String = "q_00000000000a") -> HandsQuestion {
        HandsQuestion(ref: ref, header: "Checkout", question: "Pay £84 now with Visa ending 1234?", options: ["Yes", "No"],
                      multi: false, other: true, expiresAt: Date().addingTimeInterval(600))
    }

    /// Payments are parked (the coordinator's decision): a question whose words name a payment is no lens card (the
    /// phone takes it), its Jobs row offers no answer, only Cancel, and says why, and decide refuses every choice and
    /// typed answer to it from the phone, the lens, the band and the voice (code payment); its Cancel stops the job. An
    /// ordinary question ("Order of the slides?") still goes up and its pinch posts.
    func testAQuestionThatNamesAPaymentTakesNoAnswer() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let slides = try await h.newJob("make the slide deck for the Monday meeting", kind: "errand", label: "Slides")
        h.event(slides, .question(HandsQuestion(ref: "q_00000000000b", header: "Slides", question: "Order of the slides?",
                                                options: ["Intro first", "Demo first"], multi: false, other: false,
                                                expiresAt: Date().addingTimeInterval(600))))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up, "an ordinary question's card")
        let frame = try XCTUnwrap(h.decisionFrame)
        await h.settle(1.1)                                          // the pinch guard arms 1.0 s after the send
        h.tap(.choiceA, frame)
        let answered = await h.waitFor { h.lane.decided == ["\(slides):q_00000000000b:1"] }
        XCTAssertTrue(answered, "\(h.lane.decided)")

        let job = try await h.newJob("book the cheapest flight to Warsaw on the 2nd", kind: "errand", label: "Book flight",
                                     id: "call_job_2")
        let pay = Self.paymentQuestion()
        h.event(job, .question(pay))
        let delivered = await h.waitFor {
            h.records("hands_delivery").contains {
                $0.data["kind"]?.stringValue == "needs_you" && $0.data["mode"]?.stringValue == "phone_only"
            }
        }
        XCTAssertTrue(delivered, "the phone takes it: \(h.records("hands_delivery").map(\.data))")
        await h.settle(0.3)
        XCTAssertNil(h.decisionFrame, "no lens card for it")
        XCTAssertEqual(h.cards(.question).count, 1, "only the ordinary question's card went up")
        let row = try XCTUnwrap(h.hands.jobsScreen().sections.flatMap(\.rows).first { $0.id == job })
        XCTAssertEqual(row.buttons, [HandsJobButton(title: "Cancel", action: .cancel)], "nothing to answer it with: Cancel")
        XCTAssertEqual(row.warning, "Payments are off, so this can't be answered.")
        h.hands.phoneAction(.choice(1), jobId: job, ref: row.ref)
        h.hands.answerFromPhone(jobId: job, ref: row.ref, text: "Yes, pay it")
        for source in [HandsDecisionSource.phone, .lens, .band, .voice] {
            h.hands.decide(jobId: job, ref: pay.ref, decision: .choice(1), source: source)
            h.hands.decide(jobId: job, ref: pay.ref, decision: .choice(2), source: source)
            h.hands.decide(jobId: job, ref: pay.ref, decision: .text("yes"), source: source)
        }
        await h.settle(0.5)
        XCTAssertEqual(h.lane.decided, ["\(slides):q_00000000000b:1"], "nothing answers a question that names a payment")
        XCTAssertEqual(h.records("hands_decide").filter { $0.data["code"]?.stringValue == "payment" }.count, 13,
                       "the typed answer and every choice and text, each refused as a payment")
        XCTAssertEqual(h.store.state.jobs[job]?.pending?.decided, false, "it stays open for the machine to end")
        // Its Cancel stops the job (phone align): he need not wait for the question to expire.
        h.hands.phoneAction(.cancel, jobId: job, ref: row.ref)
        let cancelled = await h.waitFor { h.lane.cancelCalls == 1 }
        XCTAssertTrue(cancelled, "the cancel POST goes")
        XCTAssertEqual(h.lane.decided, ["\(slides):q_00000000000b:1"], "and still no answer")
    }

    /// The question's own rules (phone align): a card brand named in its options ("Which card should I use?" over "Visa"
    /// and "Mastercard"), which the bridge relays as a plain question, takes no answer: no lens card, and decide refuses
    /// every choice and typed answer to it with code payment. An ordinary question under a one-word header that names an
    /// act ("Book" over "Which book do you want?") reads it as a label: its card goes up and its pinch posts.
    func testACardBrandTakesNoAnswerAndAShortHeaderIsALabel() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let books = try await h.newJob("find a novel for the train on Friday", kind: "errand", label: "Train novel")
        h.event(books, .question(HandsQuestion(ref: "q_00000000000b", header: "Book", question: "Which book do you want?",
                                               options: ["Dune", "Emma"], multi: false, other: false,
                                               expiresAt: Date().addingTimeInterval(600))))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up, "an ordinary question's card, under its Book header")
        let frame = try XCTUnwrap(h.decisionFrame)
        await h.settle(1.1)                                          // the pinch guard arms 1.0 s after the send
        h.tap(.choiceA, frame)
        let answered = await h.waitFor { h.lane.decided == ["\(books):q_00000000000b:1"] }
        XCTAssertTrue(answered, "\(h.lane.decided)")

        let job = try await h.newJob("get the train tickets to Bristol for Friday", kind: "errand", label: "Train tickets",
                                     id: "call_job_2")
        let card = HandsQuestion(ref: "q_00000000000c", header: "Card", question: "Which card should I use?",
                                 options: ["Visa", "Mastercard"], multi: false, other: true,
                                 expiresAt: Date().addingTimeInterval(600))
        h.event(job, .question(card))
        let delivered = await h.waitFor {
            h.records("hands_delivery").contains {
                $0.data["kind"]?.stringValue == "needs_you" && $0.data["mode"]?.stringValue == "phone_only"
            }
        }
        XCTAssertTrue(delivered, "the phone takes it: \(h.records("hands_delivery").map(\.data))")
        await h.settle(0.3)
        XCTAssertNil(h.decisionFrame, "no lens card for it")
        XCTAssertEqual(h.cards(.question).count, 1, "only the ordinary question's card went up")
        for source in [HandsDecisionSource.phone, .lens, .band, .voice] {
            h.hands.decide(jobId: job, ref: card.ref, decision: .choice(1), source: source)
            h.hands.decide(jobId: job, ref: card.ref, decision: .choice(2), source: source)
            h.hands.decide(jobId: job, ref: card.ref, decision: .text("the Visa"), source: source)
        }
        await h.settle(0.5)
        XCTAssertEqual(h.lane.decided, ["\(books):q_00000000000b:1"], "nothing answers a question that names a card")
        XCTAssertEqual(h.records("hands_decide").filter { $0.data["code"]?.stringValue == "payment" }.count, 12,
                       "every choice and text, each refused as a payment")
    }

    /// With the lens off a machine question is asked aloud, but never one that names a payment: nothing may answer it,
    /// and its words (an amount, a card's last digits) are not said where others hear. The phone carries it (its line and
    /// its notification).
    func testAQuestionThatNamesAPaymentIsNeverAskedAloud() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        let trains = try await h.newJob("find the cheapest train to Bristol tomorrow morning", label: "Trains BRS")
        h.event(trains, .question(Harness.question("q1")))
        let asked = await h.waitFor { h.asked(HandsReason.question) == 1 }
        XCTAssertTrue(asked, "an ordinary question is asked aloud with the lens off: \(h.createReasons)")
        let job = try await h.newJob("book the cheapest flight to Warsaw on the 2nd", kind: "errand", label: "Book flight",
                                     id: "call_job_2")
        h.event(job, .question(Self.paymentQuestion()))
        let phone = await h.waitFor { h.notifier.posted.contains { $0.id == "hands.\(job).needs_you" } }
        XCTAssertTrue(phone, "the phone carries it: \(h.notifier.posted.map(\.id))")
        await h.settle(0.3)
        XCTAssertEqual(h.asked(HandsReason.question), 1, "never asked aloud: \(h.createReasons)")
        XCTAssertEqual(h.records("hands_delivery").last?.data["mode"]?.stringValue, "phone_only")
    }
}

// MARK: - Phone finish: task_reply says "sent" only when decide took the answer

extension HandsCoordinatorHostTests {
    /// task_reply passes his grounded words to decide, and tells the model "sent" only when decide took them: an answer
    /// to a question that names a payment is refused as payments_off before it reaches decide (round 9: whatever his
    /// words, nothing could answer it; Aster tells him payments are off), and an answer to a question he settled on the
    /// phone while his words were on their way is refused as already_answered. Nothing of either reaches the machine.
    func testTaskReplyNeverSaysSentWhenDecideRefusedTheAnswer() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        let job = try await h.newJob("book the cheapest flight to Warsaw on the 2nd", kind: "errand", label: "Book flight")
        let pay = Self.paymentQuestion()
        h.event(job, .question(pay))
        h.send(.speechStarted(itemId: "item_pay", audioStartMs: 0))
        h.send(.inputTranscriptCompleted(itemId: "item_pay", transcript: "yes"))
        await h.settle(0.2)
        let paid = await h.hands.taskReply(h.call("task_reply", #"{"task":1,"text":"yes"}"#, id: "call_pay"), refusal: nil,
                                           origin: nil)
        XCTAssertEqual(paid.output["status"]?.stringValue, "refused", "\(paid.output)")
        XCTAssertEqual(paid.output["reason"]?.stringValue, "payments_off")
        XCTAssertTrue(paid.needsAnswer, "Aster says payments are off")
        XCTAssertFalse(h.records("hands_decide").contains { $0.data["code"]?.stringValue == "payment" },
                       "refused before decide")

        // His words were still on their way when he answered on the phone: the stale call acts on nothing.
        let trains = try await h.newJob("find the cheapest train to Bristol tomorrow morning", label: "Trains BRS",
                                        id: "call_job_2")
        h.event(trains, .question(Harness.question("q2")))
        h.send(.speechStarted(itemId: "item_air", audioStartMs: 0))
        let pending = Task { @MainActor in
            await h.hands.taskReply(h.call("task_reply", #"{"task":2,"text":"Heathrow only"}"#, id: "call_air"),
                                    refusal: nil, origin: .wearerVoice)
        }
        await h.settle(0.3)
        h.hands.decide(jobId: trains, ref: "q2", decision: .choice(2), source: .phone)
        h.send(.inputTranscriptCompleted(itemId: "item_air", transcript: "Heathrow only"))
        let stale = await pending.value
        XCTAssertEqual(stale.output["status"]?.stringValue, "refused", "\(stale.output)")
        XCTAssertEqual(stale.output["reason"]?.stringValue, "already_answered")
        await h.settle(0.3)
        XCTAssertEqual(h.lane.decided, ["\(trains):q2:2"], "only his phone answer went")
    }
}

// MARK: - Phone finish: the guards the phone review left unpinned (G1, G2, G5)

extension HandsCoordinatorHostTests {
    /// A command approval: an allow is approved at once (no undo window), so only decide's own refusals stand before it.
    static func allow(_ ref: String) -> HandsConfirm {
        HandsConfirm(ref: ref, verb: .allow, title: "Run this?", target: "Terminal", recipients: [], preview: "ls ~/Downloads",
                     risk: .other, source: "exec", expiresAt: Date().addingTimeInterval(600))
    }

    /// G1, finding 1 item 4: a job whose cancel the phone sent takes no decision until the lane answers (the server would
    /// answer a decide after the cancel with 409 job_closed). Here both cancels take the lane 2 s: meanwhile an allow's
    /// Approve that still lands (a pinch on its way) posts nothing, and an answer to a question, by voice or on the
    /// phone, posts nothing either, each refused as job_closed, and task_reply tells the model so. The earlier tests
    /// waited for "cancelling" before deciding, so this guard was never reached.
    func testNoDecisionWhileHisCancelIsOnItsWay() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        h.lane.cancelDelay = 2
        let tidy = try await h.newJob("clear the downloads folder on the machine", kind: "errand", label: "Tidy files")
        h.event(tidy, .confirm(Self.allow("c_allow")))
        let trains = try await h.newJob("find the cheapest train to Bristol tomorrow morning", label: "Trains BRS",
                                        id: "call_job_2")
        h.event(trains, .question(Harness.question("q2")))
        h.conversation.cancelTask(id: "call_job_1")                  // his cancels; the lane answers each in 2 s
        h.conversation.cancelTask(id: "call_job_2")
        let posted = await h.waitFor { h.lane.cancelCalls == 2 }
        XCTAssertTrue(posted, "both cancels are on their way")
        XCTAssertEqual(h.store.state.jobs[tidy]?.state, .needsYou, "the lane has not answered yet")
        XCTAssertEqual(h.store.state.jobs[trains]?.state, .needsYou)
        h.hands.decide(jobId: tidy, ref: "c_allow", decision: .approve, source: .lens)
        h.send(.speechStarted(itemId: "item_air", audioStartMs: 0))
        h.send(.inputTranscriptCompleted(itemId: "item_air", transcript: "Heathrow only"))
        await h.settle(0.2)
        let reply = await h.hands.taskReply(h.call("task_reply", #"{"task":2,"text":"Heathrow only"}"#, id: "call_air"),
                                            refusal: nil, origin: nil)
        h.hands.decide(jobId: trains, ref: "q2", decision: .choice(1), source: .phone)
        XCTAssertEqual(reply.output["reason"]?.stringValue, "job_closed", "\(reply.output)")
        XCTAssertEqual(h.records("hands_decide").filter { $0.data["code"]?.stringValue == "job_closed" }.count, 3)
        await h.settle(0.3)
        XCTAssertEqual(h.lane.decided, [], "nothing posted while his cancels were on their way")
        let answered = await h.waitFor(4) {
            h.store.state.jobs[tidy]?.state == .cancelling && h.store.state.jobs[trains]?.state == .cancelling
        }
        XCTAssertTrue(answered, "then the lane answers")
        XCTAssertEqual(h.lane.decided, [])
    }

    /// G2: decide refuses an approve while the machine is stopped by itself (WIRE §4 Decide: 409 hands_halted), even for
    /// a job that still takes decisions: a status page says halted (stop everything from elsewhere) before the job's own
    /// events arrive, and a pinch on an allow's Approve (no undo window, so nothing else would stop it) posts nothing;
    /// neither does the phone's.
    func testDecideRefusesAnApproveWhileTheMachineIsStopped() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let tidy = try await h.newJob("clear the downloads folder on the machine", kind: "errand", label: "Tidy files")
        h.event(tidy, .confirm(Self.allow("c_allow")))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up, "the allow's card")
        let frame = try XCTUnwrap(h.decisionFrame)
        h.lane.halted = true                                         // the server's state from now on
        h.hands.handle(h.store.applyStatus(HandsStatusReply(lane: 1, halted: true, open: 1, upSeq: h.store.state.cursor,
                                                            machine: Lane.online, maxOpen: 5, maxRunning: 3)))
        XCTAssertTrue(h.store.state.halted)
        XCTAssertEqual(h.store.state.jobs[tidy]?.state, .needsYou, "its own events have not arrived")
        await h.settle(1.1)                                          // the pinch guard arms 1.0 s after the send
        h.tap(.approve, frame)
        let refused = await h.waitFor { h.records("hands_decide").contains { $0.data["code"]?.stringValue == "hands_halted" } }
        XCTAssertTrue(refused, "\(h.records("hands_decide").map(\.data))")
        h.hands.decide(jobId: tidy, ref: "c_allow", decision: .approve, source: .phone)
        await h.settle(0.5)
        XCTAssertEqual(h.lane.decided, [], "no approve while the machine is stopped")
        XCTAssertEqual(h.records("hands_decide").filter { $0.data["code"]?.stringValue == "hands_halted" }.count, 2)
        XCTAssertTrue(h.store.state.halted, "still stopped")
    }

    /// G5, finding 6's re-seed path, and the crash hunt's coordinator-3: a result re-seeded at a conversation's start (a
    /// job of an earlier app run that closed within 2 h and was never given) is not a new result. Its journal record was
    /// decided once, at its close (only in the conversation it was asked in, crit C11, else nowhere), so the
    /// conversation that re-seeds it journals nothing of it, asked on the record or off it (design S9:
    /// late journal entries never go to the next conversation). The on-record one still answers task_result there, and a
    /// result asked and given in this conversation shows the journal takes job results here.
    func testReseedKeepsAnOffTheRecordResultOutOfTheJournal() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let journalDir = h.dir.appendingPathComponent("journal")
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        let journal = ConversationJournal(directory: journalDir)
        journal.enabled = true
        h.history.journal = journal
        h.tools.journal = journal
        func earlier(_ n: Int, label: String, hero: String, says: String, offRecord: Bool) -> String {
            let jobId = String(format: "j_%016x", 0xb000 + n)
            var job = HandsJob(jobId: jobId, no: n, state: .running, kind: .lookup, label: label, understood: "",
                               createdAt: Date().addingTimeInterval(-600), startedAt: Date().addingTimeInterval(-590),
                               limits: HandsKindLimits.of(.lookup).limits)
            job.request = "Synthetic machine request number \(n)"
            h.hands.handle(h.store.apply(.created(job)))
            h.store.setMemo(HandsJobMemo(offRecord: offRecord), for: jobId)
            h.event(jobId, .result(HandsResult(hero: hero, label: says, rows: [], summary: "Synthetic summary.", sources: [],
                                               checkedAt: Date(), confidence: .checked, isPrivate: false, stoppedAt: nil)))
            return jobId
        }
        let quiet = earlier(1, label: "Bank fee", hero: "£35", says: "Overdraft fee", offRecord: true)
        let plain = earlier(2, label: "Flights WAW", hero: "£84", says: "Ryanair 07:10 STN", offRecord: false)
        XCTAssertEqual(h.store.state.jobs[quiet]?.state, .done)
        await h.startConversation(lensUp: false)
        h.conversation.resetMemoryConversation()
        let current = try XCTUnwrap(h.history.currentId)
        let seeded = await h.waitFor {
            h.boardItem(HandsCoordinator.seedPrefix + quiet) != nil && h.boardItem(HandsCoordinator.seedPrefix + plain) != nil
        }
        XCTAssertTrue(seeded, "both re-seeded: \(h.tools.board.items.map(\.id))")
        let plainId = HandsCoordinator.seedPrefix + plain
        let plainNumber = try XCTUnwrap(h.boardItem(plainId)?.number)
        let answer = try XCTUnwrap(h.hands.taskResult(boardId: plainId, number: plainNumber))
        XCTAssertEqual(answer["quoted_result"]?.stringValue?.contains("£84"), true, "it still answers: \(answer)")
        // A job asked and finished in this conversation: its result is journaled here.
        let own = try await h.newJob("find the cheapest Eurostar to Paris on Friday", label: "Eurostar PAR",
                                     id: "call_job_own")
        h.event(own, .result(HandsResult(hero: "£42", label: "Eurostar 08:01 STP", rows: [], summary: "Synthetic summary.",
                                         sources: [], checkedAt: Date(), confidence: .checked, isPrivate: false,
                                         stoppedAt: nil)))
        h.endConversation()
        var text = ""
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            journal.store.drain()
            text = HandsRouterHostTests.journalText(journalDir, current)
            if text.contains("Eurostar 08:01") { break }
            await h.settle(0.05)
        }
        XCTAssertTrue(text.contains("Eurostar 08:01"), "a result of this conversation is journaled here")
        for word in ["Overdraft", "£35", "Ryanair", "£84", HandsCoordinator.seedPrefix + quiet, plainId,
                     "Synthetic machine request"] {
            XCTAssertFalse(text.contains(word), "\(word) in the journal")
        }
    }
}

// MARK: - Phone finish: the Jobs row and the lens take no decision a refusal would meet

extension HandsCoordinatorHostTests {
    /// The re-check's nit: the Jobs row offered Approve and answers that decide then refused without a word. Now, while
    /// his cancel of a job is on its way (job_closed) or the machine is stopped (hands_halted), the row offers no decision
    /// and says why ("Cancelling…", "Machine stopped"); a tap that still lands is not offered and posts nothing.
    func testTheJobsRowOffersNoDecisionWhileHisCancelIsOnItsWayOrTheMachineIsStopped() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        func row(_ jobId: String) -> HandsJobRow? { h.hands.jobsScreen().sections.flatMap(\.rows).first { $0.id == jobId } }
        h.lane.cancelDelay = 2
        let trains = try await h.newJob("find the cheapest train to Bristol tomorrow morning", label: "Trains BRS")
        h.event(trains, .question(Harness.question("q1")))
        XCTAssertEqual(row(trains)?.buttons.map(\.action), [.choice(1), .choice(2)])
        h.conversation.cancelTask(id: "call_job_1")                  // the lane answers in 2 s
        XCTAssertEqual(h.store.state.jobs[trains]?.state, .needsYou, "the lane has not answered yet")
        XCTAssertEqual(row(trains)?.buttons, [], "nothing to tap while his cancel is on its way")
        XCTAssertEqual(row(trains)?.detail, "Cancelling\u{2026}")
        h.hands.phoneAction(.choice(1), jobId: trains, ref: "q1")

        let tidy = try await h.newJob("clear the downloads folder on the machine", kind: "errand", label: "Tidy files",
                                      id: "call_job_2")
        h.event(tidy, .confirm(Self.allow("c_allow")))
        XCTAssertEqual(row(tidy)?.buttons.map(\.action), [.decline, .approve])
        h.lane.halted = true                                         // stopped from elsewhere: a status page says so
        h.hands.handle(h.store.applyStatus(HandsStatusReply(lane: 1, halted: true, open: 2, upSeq: h.store.state.cursor,
                                                            machine: Lane.online, maxOpen: 5, maxRunning: 3)))
        XCTAssertEqual(h.store.state.jobs[tidy]?.state, .needsYou, "its own events have not arrived")
        XCTAssertEqual(row(tidy)?.buttons.map(\.action), [.cancel], "no Approve or Decline while stopped")
        XCTAssertEqual(row(tidy)?.detail, "Machine stopped")
        h.hands.phoneAction(.approve, jobId: tidy, ref: "c_allow")
        await h.settle(0.3)
        XCTAssertEqual(h.lane.decided, [], "nothing posted")
        XCTAssertEqual(h.records("hands_phone_action").filter { $0.data["code"]?.stringValue == "not_offered" }.count, 2)
        XCTAssertFalse(h.records("hands_decide").contains { $0.data["ok"]?.boolValue == false }, "never reached decide")
    }

    /// The re-check's nit: a decision card that finished going up during his cancel's round trip stayed on the lens until
    /// the lane answered (its pinch refused as job_closed). The check after it went up now asks whether the job still
    /// takes decisions: the card leaves at once.
    func testACardThatGoesUpDuringHisCancelLeavesAtOnce() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        h.lane.cancelDelay = 3
        let tidy = try await h.newJob("clear the downloads folder on the machine", kind: "errand", label: "Tidy files")
        h.event(tidy, .confirm(Self.allow("c_allow")))
        h.tick()                                                     // its card is on its way to the lens
        h.conversation.cancelTask(id: "call_job_1")                  // his cancel goes first; the lane answers in 3 s
        let sent = await h.waitFor { h.cards(.confirm).contains { $0.data["sent"]?.boolValue == true } }
        XCTAssertTrue(sent, "the card went up: \(h.cards(.confirm))")
        await h.settle(0.5)
        XCTAssertNil(h.decisionFrame, "and left at once")
        XCTAssertEqual(h.store.state.jobs[tidy]?.state, .needsYou, "the lane has not answered yet")
    }

    /// G3 (the park of a card that finished going up after a hold began): one held send or post at a time, also for a
    /// card on its way to the lens when his phone Approve holds another job's send. Once up it leaves the lens (no pinch
    /// can land on an Approve that decide would refuse as held_busy), and it comes back as a new frame after the window.
    func testAnOKCardThatGoesUpDuringAHoldLeavesAndComesBack() async throws {
        let h = Harness(undoSeconds: 1)
        defer { h.cleanUp() }
        await h.startConversation()
        let a = try await h.newJob("send Sam a message that I am running late", kind: "errand", label: "Message Sam")
        let b = try await h.newJob("email Ann that the meeting moved to Friday", kind: "errand", label: "Email Ann",
                                   id: "call_job_2")
        h.event(a, .confirm(Harness.confirm("c_a")))
        h.event(b, .confirm(Harness.send("c_b", to: "Ann Lee")))
        h.tick()                                                     // A's card is on its way to the lens
        h.hands.decide(jobId: b, ref: "c_b", decision: .approve, source: .phone)   // B's row on the Jobs screen
        XCTAssertTrue(h.hands.undoWindowOpen)
        let sent = await h.waitFor { h.cards(.confirm).contains { $0.data["sent"]?.boolValue == true } }
        XCTAssertTrue(sent, "A's card went up")
        await h.settle(0.3)
        XCTAssertNil(h.decisionFrame, "and left the lens while B's send waits")
        XCTAssertTrue(h.records("hands_card").contains { $0.data["why"]?.stringValue == "held_busy" })
        let bSent = await h.waitFor(4) { h.lane.decided.contains("\(b):c_b:approve") }
        XCTAssertTrue(bSent, "\(h.lane.decided)")
        let back = await h.waitFor(4) { h.decisionFrame != nil }
        XCTAssertTrue(back, "A comes back once B's window ended")
    }

    /// G6: switched back on during a conversation, the machine's lines come back at the next tick, not only at the next
    /// conversation: the open job's line returns with its number.
    func testSwitchingOnMidConversationBringsTheLinesBackAtOnce() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        _ = try await h.newJob()
        let number = try XCTUnwrap(h.boardItem("call_job_1")?.number)
        for _ in 0..<5 { h.tick(); await h.settle(0.03) }            // the conversation's first ticks re-seeded already
        var settings = h.hands.settings
        settings.flagHands = false
        h.hands.applySettings(settings)
        XCTAssertNil(h.boardItem("call_job_1"))
        settings.flagHands = true
        h.hands.applySettings(settings)
        let back = await h.waitFor { h.boardItem("call_job_1")?.isRunning == true }
        XCTAssertTrue(back, "\(h.tools.board.items.map(\.id))")
        XCTAssertEqual(h.boardItem("call_job_1")?.number, number)
    }

    /// G7: a job whose delivery is on its way (its notification being posted) stays tracked across a conversation's
    /// start even though its board line is gone (a failed line leaves at the reset), so the delivery still finds it when
    /// it lands.
    func testAJobWhoseDeliveryIsOnItsWayStaysTracked() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        let job = try await h.newJob()
        h.event(job, .failed(HandsJobError(code: "blocked", text: "")))   // it waits for the conversation's floor
        h.endConversation()                                          // the phone takes it now: on its way
        h.tools.applyTask(.reset)                                    // the next conversation's reset takes the line
        XCTAssertNil(h.boardItem("call_job_1"))
        h.hands.conversationStarted()                                // that conversation starts before it landed
        XCTAssertTrue(h.hands.ownsBoardItem("call_job_1"), "its delivery is on its way: still tracked")
        let notified = await h.waitWithoutTicks { h.notifier.posted.contains { $0.id == "hands.\(job).failed" } }
        XCTAssertTrue(notified, "\(h.notifier.posted.map(\.id))")
    }
}

// MARK: - Phone align: a yes/no that messages someone is a send he approves on the phone (w2-bridge 264dd21)

extension HandsCoordinatorHostTests {
    /// What w2-bridge 3fb2bd3 relays for a send asked as a whole question (openclaw_runtime._confirm).
    static func questionSend(_ ref: String, _ preview: String) -> HandsConfirm {
        HandsConfirm(ref: ref, verb: .send, title: "Send this?", target: "", recipients: [], preview: preview,
                     risk: .external, source: "ask_user", expiresAt: Date().addingTimeInterval(600))
    }

    /// The coordinator's decision: an informational send stays his to confirm. w2-bridge 264dd21 relays a yes/no that
    /// messages someone ("WhatsApp Sam: dinner was £84?" over "Yes" and "No") as a send asked as a question, with no
    /// target. The lens cannot show it whole with a target line, so the phone takes it; its Jobs row offers Approve, and
    /// his tap there holds it for the undo window, then approves it. One that would pay ("WhatsApp Sam £20?", which the
    /// bridge denies itself) offers Decline only, and decide refuses its approve as a payment.
    func testAYesNoThatMessagesSomeoneIsASendHeApprovesOnThePhone() async throws {
        let h = Harness(undoSeconds: 1)
        defer { h.cleanUp() }
        await h.startConversation()
        func row(_ jobId: String) -> HandsJobRow? {
            h.hands.jobsScreen().sections.flatMap(\.rows).first { $0.id == jobId }
        }
        let sam = try await h.newJob("tell Sam on WhatsApp that dinner was 84 pounds", kind: "errand",
                                     label: "WhatsApp Sam")
        h.event(sam, .confirm(Self.questionSend("c_sam", "WhatsApp Sam: dinner was £84?")))
        let delivered = await h.waitFor {
            h.records("hands_delivery").contains {
                $0.data["kind"]?.stringValue == "needs_you" && $0.data["mode"]?.stringValue == "phone_only"
            }
        }
        XCTAssertTrue(delivered, "the phone takes it: \(h.records("hands_delivery").map(\.data))")
        XCTAssertNil(h.decisionFrame, "no lens card for it")
        XCTAssertNil(row(sam)?.warning)
        XCTAssertEqual(row(sam)?.buttons.map(\.action), [.decline, .approve])
        h.hands.phoneAction(.approve, jobId: sam, ref: "c_sam")
        let approved = await h.waitFor(5) { h.lane.decided == ["\(sam):c_sam:approve"] }
        XCTAssertTrue(approved, "\(h.lane.decided)")

        let owed = try await h.newJob("tell Sam on WhatsApp that I owe him 20 pounds", kind: "errand",
                                      label: "WhatsApp Sam", id: "call_job_2")
        h.event(owed, .confirm(Self.questionSend("c_owed", "WhatsApp Sam £20?")))
        XCTAssertEqual(row(owed)?.buttons.map(\.action), [.decline])
        XCTAssertEqual(row(owed)?.warning, HandsPresentation.paymentOff)
        XCTAssertEqual(h.hands.decide(jobId: owed, ref: "c_owed", decision: .approve, source: .phone), .payment)
        await h.settle(0.3)
        XCTAssertEqual(h.lane.decided, ["\(sam):c_sam:approve"], "the payment's approve never went")
    }
}

// MARK: - Round 9: task_reply says where the Approve is

extension HandsCoordinatorHostTests {
    /// The phone check's should-fix 4: with the lens up, task_reply sends him to the lens only when its card there
    /// offers Approve. A send asked as a question that messages someone ("WhatsApp Sam: dinner was £84?", from
    /// w2-bridge 264dd21) has no target line on the lens, so it is approved in the Jobs row: the model is told the
    /// phone. A send the lens shows whole is still a pinch.
    /// int-next-4 fix-up (lens check nit): the first half's OK never goes on the lens (the coordinator sends an OK whose
    /// card offers no Approve phone_only), so the Approve rule itself is pinned by the pure HandsReplyMatcherTests and
    /// HandsToolOutputTests.
    func testTaskReplySaysThePhoneWhenTheLensOffersNoApprove() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: true)
        let job = try await h.newJob("tell Sam on WhatsApp that dinner was 84 pounds", kind: "errand", label: "WhatsApp Sam")
        let asked = HandsConfirm(ref: "c_7b3e9a1d5c21", verb: .send, title: "Send this?", target: "", recipients: [],
                                 preview: "WhatsApp Sam: dinner was £84?", risk: .external, source: "ask_user",
                                 expiresAt: Date().addingTimeInterval(600))
        h.event(job, .confirm(asked))
        h.send(.speechStarted(itemId: "item_yes", audioStartMs: 0))
        h.send(.inputTranscriptCompleted(itemId: "item_yes", transcript: "yes send it"))
        await h.settle(0.2)
        let phone = await h.hands.taskReply(h.call("task_reply", #"{"task":1,"text":"yes send it"}"#, id: "call_yes"),
                                            refusal: nil, origin: nil)
        XCTAssertEqual(phone.output["reason"]?.stringValue, "needs_phone", "\(phone.output)")

        let email = try await h.newJob("email Sam that I'm running late", kind: "errand", label: "Email Sam",
                                       id: "call_job_2")
        let whole = HandsConfirm(ref: "c_7b3e9a1d5c22", verb: .send, title: "Send email?", target: "Sam Patel \u{00B7} gmail.com",
                                 recipients: ["Sam Patel"], preview: "Running 10 min late, sorry!", risk: .external,
                                 source: "ask_user", expiresAt: Date().addingTimeInterval(600))
        h.event(email, .confirm(whole))
        // int-next-4 (the w2-cloud-bridge merge's residual 1): task_reply names the lens only for a card the glasses
        // took, so this card goes up first (the coordinator serves it on the router's tick).
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up, "the email's card is on the lens: \(h.lensLines)")
        h.send(.speechStarted(itemId: "item_yes2", audioStartMs: 0))
        h.send(.inputTranscriptCompleted(itemId: "item_yes2", transcript: "yes send it"))
        await h.settle(0.2)
        let lens = await h.hands.taskReply(h.call("task_reply", #"{"task":2,"text":"yes send it"}"#, id: "call_yes2"),
                                           refusal: nil, origin: nil)
        XCTAssertEqual(lens.output["reason"]?.stringValue, "needs_pinch", "\(lens.output)")
    }
}

// MARK: - Next phone build: the w2-cloud-bridge merge (int-next-3)

extension HandsCoordinatorHostTests {
    /// Crit B4 meets s1025 r2's echo guard: a spoken deny in the undo window counts even when the guard takes its words
    /// for Aster's own (they open the reply Aster has just started, heard as it starts). A deny is the safe side, so the
    /// check runs before the echo's return too; the echo is still never answered or kept as the wearer's.
    func testADenyTheEchoGuardTakesForAstersOwnWordsStillDeniesTheHeldSend() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob("send Sam a message that I am running late", kind: "errand", label: "Message Sam")
        h.event(job, .confirm(Harness.confirm("c1")))
        _ = await h.waitFor { h.decisionFrame != nil }
        h.hands.decide(jobId: job, ref: "c1", decision: .approve, source: .phone)
        XCTAssertTrue(h.hands.undoWindowOpen)
        let reply = "Wait a second, I'll check the train times for you."
        h.send(.responseCreated(responseId: "resp_reply"))
        h.send(.outputTranscriptDelta(responseId: "resp_reply", delta: reply))
        h.conversation.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        h.send(.speechStarted(itemId: "item_echo", audioStartMs: 0))
        h.conversation.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.send(.speechStopped(itemId: "item_echo", audioEndMs: 900))
        h.send(.inputTranscriptCompleted(itemId: "item_echo", transcript: "Wait a second."))
        XCTAssertEqual(h.records("echo_heard").count, 1, "the echo guard takes the words for Aster's own")
        XCTAssertFalse(h.conversation.transcript.contains("You: Wait a second."), "never the wearer's line")
        let denied = await h.waitFor { h.lane.decided == ["\(job):c1:deny"] }
        XCTAssertTrue(denied, "a deny is the safe side: \(h.lane.decided)")
        XCTAssertFalse(h.hands.undoWindowOpen)
        XCTAssertEqual(h.records("hands_undo").last?.data["outcome"]?.stringValue, "cancelled")
    }
}

// MARK: - Next phone build (int-next-4): task_reply and task_result name the lens only for a card the glasses took

extension HandsCoordinatorHostTests {
    /// The w2-cloud-bridge merge's open residual 1. task_reply's "Pinch Approve on your lens." and task_result's "It is
    /// on the lens" (and an OK's "with a pinch on the lens") were decided from the lens being up alone. Since the merge
    /// the model's "Lens shows" line and the decision pinch guard count a decision card only once the glasses took its
    /// frame, so while its send was on its way, after it timed out, or once another card replaced it, the model could send
    /// him to a lens with no Approve on it. They now name the lens only when the job's decision card is the frame the
    /// glasses took (an OK's card offering Approve), else the phone.
    func testTaskReplyAndTaskResultNameTheLensOnlyForACardTheGlassesTook() async throws {
        for ok in [true, false] {
            let h = Harness()
            await h.startConversation(lensUp: true)
            let job = try await h.newJob("email Sam that I'm running late", kind: "errand", label: "Email Sam")
            h.display.debugHoldCardSendsForTests = true
            h.event(job, .confirm(Harness.confirm("c_hold")))   // a send the lens shows whole: its card offers Approve
            let onItsWay = await h.waitFor { h.display.debugHeldSendCountForTests > 0 }
            XCTAssertTrue(onItsWay, "the decision card's send is on its way (ok \(ok))")
            h.send(.speechStarted(itemId: "item_yes", audioStartMs: 0))
            h.send(.inputTranscriptCompleted(itemId: "item_yes", transcript: "yes send it"))
            await h.settle(0.2)
            let early = await h.hands.taskReply(h.call("task_reply", #"{"task":1,"text":"yes send it"}"#, id: "call_yes"),
                                                refusal: nil, origin: nil)
            XCTAssertEqual(early.output["reason"]?.stringValue, "needs_phone", "on its way: the phone (\(early.output))")
            XCTAssertEqual(h.hands.taskResult(boardId: "call_job_1", number: 1)?["note"]?.stringValue,
                           "Only the user can approve it, on the phone. You cannot approve it.", "on its way (ok \(ok))")
            h.display.debugAnswerHeldSendsForTests(ok: ok)
            h.display.debugHoldCardSendsForTests = false
            if ok {
                let taken = await h.waitFor { h.decisionFrame != nil }
                XCTAssertTrue(taken, "the glasses took it")
                await h.settle(0.1)
            } else {
                await h.settle(0.3)
            }
            let late = await h.hands.taskReply(h.call("task_reply", #"{"task":1,"text":"yes send it"}"#, id: "call_yes2"),
                                               refusal: nil, origin: nil)
            XCTAssertEqual(late.output["reason"]?.stringValue, ok ? "needs_pinch" : "needs_phone", "ok \(ok): \(late.output)")
            if ok {
                XCTAssertEqual(h.hands.taskResult(boardId: "call_job_1", number: 1)?["note"]?.stringValue,
                               "Only the user can approve it, with a pinch on the lens or on the phone. You cannot approve it.")
            }
            h.cleanUp()
        }
    }

    /// Residual 1 for a question: task_result says "It is on the lens" only once the glasses took its card; while the
    /// card's send is on its way the model asks it aloud instead.
    func testTaskResultSaysAQuestionIsOnTheLensOnlyOnceTheGlassesTookIt() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: true)
        let job = try await h.newJob()
        h.display.debugHoldCardSendsForTests = true
        h.event(job, .question(Harness.question("q_hold")))
        let onItsWay = await h.waitFor { h.display.debugHeldSendCountForTests > 0 }
        XCTAssertTrue(onItsWay, "the question card's send is on its way")
        XCTAssertEqual(h.hands.taskResult(boardId: "call_job_1", number: 1)?["note"]?.stringValue,
                       "Ask the user in one short sentence and pass their own words with task_reply; never answer for them.")
        h.display.debugAnswerHeldSendsForTests(ok: true)
        h.display.debugHoldCardSendsForTests = false
        let taken = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(taken, "the glasses took it")
        await h.settle(0.1)
        XCTAssertEqual(h.hands.taskResult(boardId: "call_job_1", number: 1)?["note"]?.stringValue,
                       "It is on the lens. If the user says an answer, pass their own words with task_reply; never answer for them.")
    }
}

// MARK: - Next phone build (int-next-4 fix-up): the undo card is never the lens's Approve

extension HandsCoordinatorHostTests {
    /// The lens check's should-fix (residual 1 while a send waits). After he pinches Approve on the lens, the undo card
    /// ("Sending in 10 s", its one button Cancel, focused) replaces the OK card under the same item, which stays open
    /// until the send goes. task_reply still answered "Say: Pinch Approve on your lens." and task_result "with a pinch on
    /// the lens", so a pinch would land on Cancel and stop the send he had just approved. Only a decision card (an OK or a
    /// question) counts as the job's card on the lens: during the undo window both name the phone.
    func testOnceHeApprovedOnTheLensTheUndoCardIsNeverSaidToOfferApprove() async throws {
        let h = Harness(undoSeconds: 10)
        defer { h.cleanUp() }
        await h.startConversation(lensUp: true)
        let job = try await h.newJob("email Sam that I'm running late", kind: "errand", label: "Email Sam")
        h.event(job, .confirm(Harness.confirm("c_undo")))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up, "the OK card is on the lens: \(h.lensLines)")
        let okFrame = try XCTUnwrap(h.decisionFrame)
        h.send(.speechStarted(itemId: "item_q", audioStartMs: 0))
        h.send(.inputTranscriptCompleted(itemId: "item_q", transcript: "yes send it"))
        await h.settle(0.2)
        let before = await h.hands.taskReply(h.call("task_reply", #"{"task":1,"text":"yes send it"}"#, id: "call_q"),
                                             refusal: nil, origin: nil)
        XCTAssertEqual(before.output["reason"]?.stringValue, "needs_pinch", "its OK card offers Approve: \(before.output)")
        await h.settle(1.5)   // the decision pinch guard arms (after the card's last transmit)
        h.tap(.approve, okFrame)
        let undo = await h.waitFor { h.decisionFrame != nil && h.decisionFrame != okFrame }
        XCTAssertTrue(undo, "the undo card replaces the OK card: \(h.lensLines)")
        XCTAssertEqual(h.frameOnLens?.rail?.primary, .cancel, "its one button is Cancel")
        XCTAssertNil(h.frameOnLens?.rail?.secondary, "no Approve on it")
        XCTAssertTrue(h.hands.undoWindowOpen)
        h.send(.speechStarted(itemId: "item_yes", audioStartMs: 0))
        h.send(.inputTranscriptCompleted(itemId: "item_yes", transcript: "yes send it"))
        await h.settle(0.2)
        let reply = await h.hands.taskReply(h.call("task_reply", #"{"task":1,"text":"yes send it"}"#, id: "call_yes"),
                                            refusal: nil, origin: nil)
        XCTAssertEqual(reply.output["reason"]?.stringValue, "needs_phone", "never a pinch onto Cancel: \(reply.output)")
        XCTAssertEqual(h.hands.taskResult(boardId: "call_job_1", number: 1)?["note"]?.stringValue,
                       "Only the user can approve it, on the phone. You cannot approve it.", "task_result")
        XCTAssertTrue(h.lane.decided.isEmpty, "the send still waits for its undo window")
        XCTAssertTrue(h.hands.undoWindowOpen)
    }
}

// MARK: - Next phone build (int-next-4 fix-up): a decision card another card is replacing is no longer named

extension HandsCoordinatorHostTests {
    /// The lens check's nit 2: while another card's send is on its way to replace the decision card, the glasses still
    /// show the decision card (the last frame they took) but the slot holds the new card, so the "Lens shows" line no
    /// longer names it. task_reply named the lens until the new card landed, sending him to a card about to go. The
    /// decision card counts only while it is the slot's card the glasses took.
    func testADecisionCardAnotherCardIsReplacingIsNeverNamed() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: true)
        let job = try await h.newJob("email Sam that I'm running late", kind: "errand", label: "Email Sam")
        h.event(job, .confirm(Harness.confirm("c_rep")))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up, "the OK card is on the lens: \(h.lensLines)")
        h.send(.speechStarted(itemId: "item_yes", audioStartMs: 0))
        h.send(.inputTranscriptCompleted(itemId: "item_yes", transcript: "yes send it"))
        await h.settle(0.2)
        let before = await h.hands.taskReply(h.call("task_reply", #"{"task":1,"text":"yes send it"}"#, id: "call_y1"),
                                             refusal: nil, origin: nil)
        XCTAssertEqual(before.output["reason"]?.stringValue, "needs_pinch", "before: \(before.output)")
        h.display.debugHoldCardSendsForTests = true
        let lens = h.lens
        let replacing = Task { @MainActor in
            await lens.presentAppCard(.answer(hero: "£84", lines: ["Ryanair 07:10 STN"], provenance: nil), rail: nil)
        }
        let onItsWay = await h.waitFor { h.display.debugHeldSendCountForTests > 0 }
        XCTAssertTrue(onItsWay, "the replacement's send is on its way")
        XCTAssertNotNil(h.decisionFrame, "the last frame the glasses took is still the decision card")
        XCTAssertNil(h.lens.lensShowsSummary, "the model's Lens shows line already names none")
        let during = await h.hands.taskReply(h.call("task_reply", #"{"task":1,"text":"yes send it"}"#, id: "call_y2"),
                                             refusal: nil, origin: nil)
        XCTAssertEqual(during.output["reason"]?.stringValue, "needs_phone", "during the replacement's send: \(during.output)")
        XCTAssertEqual(h.hands.taskResult(boardId: "call_job_1", number: 1)?["note"]?.stringValue,
                       "Only the user can approve it, on the phone. You cannot approve it.", "task_result during it")
        h.display.debugAnswerHeldSendsForTests(ok: true)
        h.display.debugHoldCardSendsForTests = false
        _ = await replacing.value
        let gone = await h.waitFor { h.decisionFrame == nil }
        XCTAssertTrue(gone, "the app card replaced it: \(h.lensLines)")
        let after = await h.hands.taskReply(h.call("task_reply", #"{"task":1,"text":"yes send it"}"#, id: "call_y3"),
                                            refusal: nil, origin: nil)
        XCTAssertEqual(after.output["reason"]?.stringValue, "needs_phone", "after: \(after.output)")
    }
}

// MARK: - s1026 landing fix-up (the int-next-4 skeptic's nit): a replacement whose send timed out

extension HandsCoordinatorHostTests {
    /// 3073be6 says both answers name the phone while a replacement card's send is on its way "or after it timed out",
    /// but only the first was tested: this harness's stand-in display is not started, so a timeout there reads as a
    /// lens loss, and the OK card is shown again. Here the display reports started, so the timeout is slow, not lost
    /// (LensSendHealth). At the timeout itself the lens keeps the new card in its slot and sends it again; the glasses
    /// still show the OK card (the last frame they took), and the slot's card is not acknowledged, so task_result names
    /// the phone. Then the lens drops the card that never arrived (PM 8) and shows what the state calls for: task_reply
    /// and task_result still name the phone.
    func testADecisionCardWhoseReplacementTimedOutIsNeverNamed() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: true)
        _ = await h.display.startDisplay()   // the stand-in display reports started
        XCTAssertEqual(h.display.state, .started, "setup: a timeout on a started display is slow")
        let job = try await h.newJob("email Sam that I'm running late", kind: "errand", label: "Email Sam")
        h.event(job, .confirm(Harness.confirm("c_slow")))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up, "the OK card is on the lens: \(h.lensLines)")
        let okFrame = try XCTUnwrap(h.decisionFrame)
        h.send(.speechStarted(itemId: "item_yes", audioStartMs: 0))
        h.send(.inputTranscriptCompleted(itemId: "item_yes", transcript: "yes send it"))
        await h.settle(0.2)
        let before = await h.hands.taskReply(h.call("task_reply", #"{"task":1,"text":"yes send it"}"#, id: "call_s1"),
                                             refusal: nil, origin: nil)
        XCTAssertEqual(before.output["reason"]?.stringValue, "needs_pinch", "before: \(before.output)")
        h.display.debugHoldCardSendsForTests = true
        let lens = h.lens
        let replacing = Task { @MainActor in
            await lens.presentAppCard(.answer(hero: "£84", lines: ["Ryanair 07:10 STN"], provenance: nil), rail: nil)
        }
        let onItsWay = await h.waitFor { h.display.debugHeldSendCountForTests > 0 }
        XCTAssertTrue(onItsWay, "the replacement's send is on its way")
        h.display.debugAnswerHeldSendsForTests(ok: false)   // the glasses' display timeout
        // The lens's own handling of the timeout, before the card that never arrived leaves the slot.
        XCTAssertEqual(h.lens.availability, .available, "slow, not lost: the lens stays up")
        XCTAssertFalse(h.records("lens_slow").isEmpty, "logged as slow")
        XCTAssertEqual(h.decisionFrame, okFrame, "the glasses still show the OK card")
        XCTAssertNotNil(h.lens.debugCardIdForTests, "the new card is still in the slot, sent again")
        XCTAssertNil(h.lens.acknowledgedCardId, "the slot's new card never reached them")
        XCTAssertNil(h.lens.lensShowsSummary, "the model's Lens shows line names no card")
        XCTAssertEqual(h.hands.taskResult(boardId: "call_job_1", number: 1)?["note"]?.stringValue,
                       "Only the user can approve it, on the phone. You cannot approve it.", "task_result at the timeout")
        let replaced = await replacing.value
        XCTAssertFalse(replaced.sent, "the replacement's send timed out")
        let after = await h.hands.taskReply(h.call("task_reply", #"{"task":1,"text":"yes send it"}"#, id: "call_s2"),
                                            refusal: nil, origin: nil)
        XCTAssertEqual(after.output["reason"]?.stringValue, "needs_phone", "after the timeout: \(after.output)")
        XCTAssertEqual(h.hands.taskResult(boardId: "call_job_1", number: 1)?["note"]?.stringValue,
                       "Only the user can approve it, on the phone. You cannot approve it.", "task_result after the timeout")
    }
}

// MARK: - Machine fixes (crash hunt, 26 Oct): an off-the-record job in a later conversation on the record

extension HandsCoordinatorHostTests {
    /// The crash hunt's coordinator-1 (net-glue-2): a job asked off the record that is still on the board when a
    /// conversation on the record runs (a running job the reset keeps, a result not opened yet, a re-seeded one) gives
    /// that conversation none of its words. Its Tasks line names it only as asked off the record, and task_result answers
    /// its state alone: no step, found line, question, option or result for the model to say there (Aster's spoken line
    /// would land in that conversation's History, journal and archive). Its lens card still carries it.
    func testAnOffTheRecordJobGivesALaterConversationNoneOfItsWords() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        h.conversation.setOffRecord(true)
        let job = try await h.newJob("check the overdraft fee on the joint account at the bank", kind: "lookup",
                                     label: "Bank fee")
        XCTAssertEqual(h.lane.createRequests.map(\.offRecord), [true])
        h.event(job, .progress(HandsProgress(step: "Example Bank \u{00B7} reading the overdraft page",
                                             found: ["Overdraft fee £35 a month"], slot: .running)))
        XCTAssertTrue(h.tasksLines.contains("overdraft"), "its own conversation's line quotes his ask: \(h.tasksLines)")
        h.endConversation()
        h.tools.applyTask(.reset)                                    // the next conversation's reset keeps the running job
        await h.startConversation()
        h.conversation.resetMemoryConversation()                     // the next conversation, on the record
        XCTAssertFalse(h.conversation.offRecord)
        let number = try XCTUnwrap(h.boardItem("call_job_1")?.number)
        let words = ["overdraft", "joint", "example bank", "£35", "savings", "bank"]
        func leaks(_ text: String) -> [String] { words.filter { text.lowercased().contains($0) } }
        XCTAssertTrue(h.tasksLines.contains("Task \(number) machine job"), h.tasksLines)
        XCTAssertEqual(leaks(h.tasksLines), [], h.tasksLines)

        // Running: its state only (no step, no found line).
        let running = try await h.taskResult(number, id: "call_result_running")
        XCTAssertEqual(running["off_record"], true, "\(running)")
        XCTAssertEqual(leaks(running.encodedString()), [], "\(running)")

        // A question for him: on the lens or the phone, never its words for the model.
        h.event(job, .question(HandsQuestion(ref: "q_bank", header: "Account", question: "Which account has the overdraft?",
                                             options: ["Joint account", "Savings"], multi: false, other: false,
                                             expiresAt: Date().addingTimeInterval(600))))
        let asking = try await h.taskResult(number, id: "call_result_question")
        XCTAssertEqual(asking["status"]?.stringValue, "needs_you", "\(asking)")
        XCTAssertEqual(asking["off_record"], true, "\(asking)")
        XCTAssertEqual(leaks(asking.encodedString()), [], "\(asking)")

        // Done: its card goes on the lens; nothing of the result for the model to say.
        h.event(job, .result(HandsResult(hero: "£35", label: "Overdraft fee a month",
                                         rows: [HandsResultRow(label: "Joint account", value: "£35 a month")],
                                         summary: "Synthetic summary that stays on the phone.", sources: [], checkedAt: Date(),
                                         confidence: .checked, isPrivate: false, stoppedAt: nil)))
        XCTAssertEqual(h.store.state.jobs[job]?.state, .done)
        let done = try await h.taskResult(number, id: "call_result_done")
        XCTAssertEqual(done["status"]?.stringValue, "done", "\(done)")
        XCTAssertNil(done["quoted_result"], "\(done)")
        XCTAssertEqual(leaks(done.encodedString()), [], "\(done)")
        let carded = await h.waitFor { h.cards(.result).contains { $0.data["sent"]?.boolValue == true } }
        XCTAssertTrue(carded, "its lens card carries it")
        XCTAssertEqual(h.asked(HandsReason.result), 0, "nothing of it is spoken here: \(h.createReasons)")
        XCTAssertEqual(leaks(h.tasksLines), [], h.tasksLines)
    }
}

// MARK: - Machine fixes (crash hunt, 26 Oct): a job only a snapshot brought is kept off the record

extension HandsCoordinatorHostTests {
    /// The crash hunt's store-state-2: off the record, a job's create reply is lost after the server made it (the
    /// phone's timeout), so the phone fails its line and never learns the job's memo; the job comes back through the
    /// pump's snapshot, and JobView says nothing of off the record (WIRE §6). Fail closed: it is kept off the record. Once
    /// it closes, the file holds none of its words; a later conversation on the record re-seeds it with none of its
    /// words in its Tasks lines and nothing of it in its journal.
    func testAJobOnlyASnapshotBroughtIsKeptOffTheRecord() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let journalDir = h.dir.appendingPathComponent("journal")
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        let journal = ConversationJournal(directory: journalDir)
        journal.enabled = true
        h.history.journal = journal
        h.tools.journal = journal
        await h.startConversation(lensUp: false)
        h.conversation.setOffRecord(true)
        h.lane.loseCreateReplies = true
        let args = #"{"request":"check the overdraft fee on the joint account at the bank","label":"Bank fee","understood":"overdraft fee, joint account","kind":"lookup"}"#
        h.tools.handleCompleted([h.call("do_task", args, id: "call_job_1")], responseHadAudio: true)
        let failed = await h.waitFor { if case .failed? = h.boardItem("call_job_1")?.state { return true }; return false }
        XCTAssertTrue(failed, "the phone saw a timeout: \(String(describing: h.boardItem("call_job_1")?.state))")
        XCTAssertEqual(h.lane.createRequests.map(\.offRecord), [true])
        // The pump's snapshot brings the job the server made (an event for a job it never saw asks for one).
        let made = try XCTUnwrap(h.lane.madeJobs.first)
        h.hands.handle(h.store.applySnapshot(HandsJobsReply(jobs: [made], upSeq: h.store.state.cursor, skippedJobIds: []),
                                             includesClosed: true, requestedAt: Date()))
        XCTAssertNotNil(h.store.state.jobs[made.jobId])
        h.event(made.jobId, .result(HandsResult(hero: "£35", label: "Overdraft fee a month",
                                                rows: [HandsResultRow(label: "Joint account", value: "£35 a month")],
                                                summary: "Synthetic summary that stays on the phone.", sources: [],
                                                checkedAt: Date(), confidence: .checked, isPrivate: false, stoppedAt: nil)))
        XCTAssertEqual(h.store.state.jobs[made.jobId]?.state, .done)
        h.endConversation()
        let words = ["overdraft", "joint", "£35", "bank"]
        func leaks(_ text: String) -> [String] { words.filter { text.lowercased().contains($0) } }

        // The next conversation, on the record: the job is re-seeded (its result not given yet) with none of its words.
        await h.startConversation(lensUp: false)
        h.conversation.resetMemoryConversation()
        let current = try XCTUnwrap(h.history.currentId)
        let boardId = HandsCoordinator.seedPrefix + made.jobId
        let seeded = await h.waitFor { h.boardItem(boardId) != nil }
        XCTAssertTrue(seeded, "\(h.tools.board.items.map(\.id))")
        XCTAssertEqual(leaks(h.tasksLines), [], h.tasksLines)
        h.endConversation()
        var text = ""
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            journal.store.drain()
            text = HandsRouterHostTests.journalText(journalDir, current)
            if !text.isEmpty { break }
            await h.settle(0.05)
        }
        XCTAssertNotNil(HandsRouterHostTests.journalFile(journalDir, current), "the conversation has its journal file")
        XCTAssertEqual(leaks(text), [], "in the next conversation's journal")

        // What a relaunch reads back: the closed job's shape, none of its words.
        h.store.saveNow()
        let file = try String(contentsOf: h.dir.appendingPathComponent("hands/jobs.json"), encoding: .utf8)
        XCTAssertTrue(file.contains(made.jobId), "the job is in the file")
        XCTAssertEqual(leaks(file), [], "jobs.json")
        let reloaded = HandsStore(directory: h.dir.appendingPathComponent("hands"))
        XCTAssertEqual(reloaded.state.jobs[made.jobId]?.label, "")
        XCTAssertNil(reloaded.state.jobs[made.jobId]?.result)
    }
}

// MARK: - Machine fixes (crash hunt, 26 Oct): a late result never brings back a conversation deleted from History

extension HandsCoordinatorHostTests {
    /// The crash hunt's coordinator-2: he deletes a conversation from History (its archive transcript goes with it,
    /// AppModel+Memory's onForgotten) while a job asked in it is still open. When the job's result lands later in the same
    /// app run, its late aside must not open that conversation's transcript again: recall would bring the deleted
    /// conversation back with the machine's "Found:" line. A conversation that still has its transcript takes its late
    /// aside as before.
    func testALateResultNeverBringsBackAConversationDeletedFromHistory() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let archive = MemoryTranscriptArchive(directory: h.dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: HostKeys())
        archive.unlock()
        h.enableMemoryVault()
        let learner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        h.conversation.memoryLearner = learner
        h.history.onForgotten = { [weak learner] ids in learner?.forgetConversations(ids) }   // as AppModel+Memory wires it
        XCTAssertTrue(learner.isActive)
        func ask(_ conversation: UUID, _ started: Date, callId: String) -> MemoryTranscriptLine {
            let line = MemoryTranscriptLine(id: UUID(), speaker: .aster, text: "find the cheapest direct flight to Warsaw",
                                            at: Date(), aside: "ask", tool: "do_task")
            XCTAssertTrue(learner.asideAppended(conversation: conversation, startedAt: started, line: line, after: nil))
            h.conversation.recentContext.askLines[callId] = line.id
            return line
        }

        // Conversation A asks a job, ends, and he deletes it in History while the job is still open.
        await h.startConversation(lensUp: false)
        let first = try XCTUnwrap(h.history.currentId)
        let firstStart = try XCTUnwrap(h.history.current?.startedAt)
        let job = try await h.newJob()
        _ = ask(first, firstStart, callId: "call_job_1")
        h.endConversation()
        archive.end(first, at: Date())
        XCTAssertNotNil(archive.transcript(first))
        h.history.delete(first)
        XCTAssertNil(archive.transcript(first), "forgotten in the archive too")

        // Conversation B asks another job and ends; it stays in History.
        await h.startConversation(lensUp: false)
        let second = try XCTUnwrap(h.history.currentId)
        let secondStart = try XCTUnwrap(h.history.current?.startedAt)
        let other = try await h.newJob("find the cheapest train to Bristol tomorrow morning", label: "Trains BRS",
                                       id: "call_job_2")
        let otherAsk = ask(second, secondStart, callId: "call_job_2")
        h.endConversation()
        archive.end(second, at: Date())

        // Both results land after their conversations ended.
        h.finish(job, hero: "£84")
        h.finish(other, hero: "£31")
        let both = await h.waitWithoutTicks { h.records("hands_memory").filter { $0.data["late_aside"] != nil }.count >= 2 }
        XCTAssertTrue(both, "\(h.records("hands_memory").map(\.data))")
        XCTAssertNil(archive.transcript(first), "the deleted conversation never comes back")
        XCTAssertFalse(archive.transcripts.contains { $0.lines.contains { $0.text.contains("£84") } },
                       "its result is nowhere in the archive")
        let lines = try XCTUnwrap(archive.transcript(second)?.lines)
        let askIndex = try XCTUnwrap(lines.firstIndex { $0.id == otherAsk.id })
        XCTAssertEqual(lines.count, askIndex + 2, "\(lines.map { $0.aside ?? $0.text })")
        XCTAssertEqual(lines[askIndex + 1].aside, "result", "a conversation still in History takes its late result")
        XCTAssertTrue(lines[askIndex + 1].text.contains("£31"))
    }
}

// MARK: - Machine fixes (crash hunt, 26 Oct): a private result keeps only its label everywhere it is kept

extension HandsCoordinatorHostTests {
    /// The crash hunt's text-logic-5: a private result (its own flag, or a sealed span such as a door code) goes to the
    /// lens only and History keeps only its label (design §9 case 18). Nothing else keeps more: RECENT CONVERSATION's
    /// "Found:" line and its archive aside are the label only, the development journal (Documents/conversations, which
    /// tools/pull_conversations.py copies off the phone) gets no result record of it, and one that lands after its
    /// conversation ended leaves a label-only aside there, marked private. A plain result beside them is archived and
    /// journaled whole.
    func testAPrivateResultKeepsOnlyItsLabelInTheArchiveAndTheJournal() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let journalDir = h.dir.appendingPathComponent("journal")
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        let journal = ConversationJournal(directory: journalDir)
        journal.enabled = true
        h.history.journal = journal
        h.tools.journal = journal
        let archive = MemoryTranscriptArchive(directory: h.dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: HostKeys())
        archive.unlock()
        h.enableMemoryVault()
        let learner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        h.conversation.memoryLearner = learner
        XCTAssertTrue(learner.isActive)
        await h.startConversation(lensUp: false)
        let first = try XCTUnwrap(h.history.currentId)
        /// do_task as a response's completed call: the history track logs the ask first (ConversationController+Events).
        func ask(_ request: String, label: String, id: String) async throws -> String {
            let args = #"{"request":"\#(request)","label":"\#(label)","understood":"synthetic","kind":"lookup"}"#
            let call = h.call("do_task", args, id: id)
            h.conversation.recentNoteAsks([call])
            h.tools.handleCompleted([call], responseHadAudio: true)
            _ = await h.waitFor { h.hands.jobId(forBoardItem: id) != nil }
            return try XCTUnwrap(h.hands.jobId(forBoardItem: id))
        }
        let rent = try await ask("check when my rent is due and how much it is", label: "Rent due", id: "call_job_rent")
        let fares = try await ask("find the cheapest direct flight to Warsaw on the 2nd", label: "Flights WAW",
                                  id: "call_job_fares")
        h.event(rent, .result(HandsResult(hero: "£1,240", label: "Due 1 Nov to Mr Kowalski",
                                          rows: [HandsResultRow(label: "Landlord", value: "Kowalski")],
                                          summary: "Synthetic summary that stays on the phone.", sources: [],
                                          checkedAt: Date(), confidence: .checked, isPrivate: true, stoppedAt: nil)))
        h.finish(fares)
        let secrets = ["1,240", "Kowalski", "4471"]
        func leaks(_ text: String) -> [String] { secrets.filter { text.contains($0) } }

        // RECENT CONVERSATION's lines and their archive asides (written once each ask's hold is over).
        let archived = await h.waitFor(8) {
            (archive.transcript(first)?.lines.filter { $0.aside == "result" }.count ?? 0) >= 2
        }
        XCTAssertTrue(archived, "\(archive.transcript(first)?.lines.map { $0.aside ?? $0.text } ?? [])")
        let found = archive.transcript(first)?.lines.filter { $0.aside == "result" } ?? []
        XCTAssertTrue(found.contains { $0.text.contains("£84") }, "a plain result is archived whole: \(found.map(\.text))")
        XCTAssertTrue(found.contains { $0.text.contains("Rent due") }, "\(found.map(\.text))")
        XCTAssertEqual(leaks(found.map(\.text).joined(separator: " ")), [], "\(found.map(\.text))")
        let logged = h.conversation.recentContext.log.entries.filter { $0.kind == .result }.map(\.text)
        XCTAssertEqual(leaks(logged.joined(separator: " ")), [], "\(logged)")

        // One asked here that lands after the conversation ended: its late aside is the label only, marked private.
        let code = try await ask("find the access details for the flat viewing on Saturday", label: "Viewing access",
                                 id: "call_job_code")
        h.endConversation()
        archive.end(first, at: Date())
        h.event(code, .result(HandsResult(hero: "Booked", label: "Viewing on Saturday",
                                          rows: [HandsResultRow(label: "Door code", value: "4471")],
                                          summary: "Synthetic summary that stays on the phone.", sources: [],
                                          checkedAt: Date(), confidence: .checked, isPrivate: false, stoppedAt: nil)))
        let late = await h.waitWithoutTicks {
            archive.transcript(first)?.lines.contains { $0.aside == "result" && $0.text.contains("Viewing access") } == true
        }
        XCTAssertTrue(late, "\(archive.transcript(first)?.lines.map(\.text) ?? [])")
        let lateLine = try XCTUnwrap(archive.transcript(first)?.lines.last { $0.text.contains("Viewing access") })
        XCTAssertEqual(lateLine.isPrivate, true)
        XCTAssertEqual(leaks(archive.transcripts.flatMap(\.lines).map(\.text).joined(separator: " ")), [])

        // The development journal: the plain result's record, nothing of either private one.
        var text = ""
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            journal.store.drain()
            text = HandsRouterHostTests.journalText(journalDir, first)
            if text.contains("Ryanair") { break }
            await h.settle(0.05)
        }
        XCTAssertTrue(text.contains("Ryanair"), "the plain result is journaled")
        XCTAssertEqual(leaks(text), [], "in the journal")
        let records = HandsRouterHostTests.journalRecords(journalDir, first).filter { $0["t"] == "result" }
        XCTAssertTrue(records.contains { $0["call"] == "call_job_fares" }, "the plain result's record")
        XCTAssertFalse(records.contains { $0["call"] == "call_job_rent" || $0["call"] == "call_job_code" },
                       "no result record of a private one, not even its label")
    }
}

// MARK: - Machine fixes (crash hunt, 26 Oct): a re-seeded job takes a board number

extension HandsCoordinatorHostTests {
    /// The crash hunt's store-state-3: a job re-seeded at a conversation's start takes a number of this board, never its
    /// workspace number (WIRE §2: job.no counts every job ever made and is not the voice model's task number). With
    /// job.no in the 90s the old re-seed made it task 97 and numbered every later task from 98 up, past the 99 the task
    /// tools take. A job whose line the switch took off comes back with its own board number.
    func testAReseededJobTakesABoardNumberNotItsWorkspaceNumber() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        // An earlier app run's job, still open: the workspace had made 96 jobs before it.
        let earlier = Lane.jobId(0x97)
        var job = HandsJob(jobId: earlier, no: 97, state: .running, kind: .lookup, label: "Trains BRS",
                           understood: "London to Bristol tomorrow", createdAt: Date().addingTimeInterval(-300),
                           startedAt: Date().addingTimeInterval(-290), limits: HandsKindLimits.of(.lookup).limits)
        job.request = "find the cheapest train to Bristol tomorrow morning"
        h.hands.handle(h.store.apply(.created(job)))
        h.store.setMemo(HandsJobMemo(offRecord: false), for: earlier)
        h.lane.jobCounter = 97
        await h.startConversation(lensUp: false)
        let boardId = HandsCoordinator.seedPrefix + earlier
        let seeded = await h.waitFor { h.boardItem(boardId) != nil }
        XCTAssertTrue(seeded, "\(h.tools.board.items.map(\.id))")
        XCTAssertEqual(h.boardItem(boardId)?.number, 1, "the board's own number")
        // The next jobs are tasks 2 and 3 (the Jobs screen shows their workspace numbers, 98 and 99).
        _ = try await h.newJob(id: "call_job_2")
        let third = try await h.newJob("find the opening hours of the Science Museum this Saturday", kind: "lookup",
                                       label: "Museum hours", id: "call_job_3")
        XCTAssertEqual(h.boardItem("call_job_2")?.number, 2)
        XCTAssertEqual(h.boardItem("call_job_3")?.number, 3)
        XCTAssertEqual(h.store.state.jobs[third]?.no, 99)
        let answer = try await h.taskResult(1, id: "call_result_seeded")
        XCTAssertEqual(answer["status"]?.stringValue, "running", "the task tools reach it: \(answer)")
        // The switch off and on again: each line comes back with its own board number.
        var settings = h.hands.settings
        settings.flagHands = false
        h.hands.applySettings(settings)
        XCTAssertNil(h.boardItem("call_job_3"))
        settings.flagHands = true
        h.hands.applySettings(settings)
        let back = await h.waitFor { h.boardItem("call_job_3")?.isRunning == true && h.boardItem(boardId) != nil }
        XCTAssertTrue(back, "\(h.tools.board.items.map(\.id))")
        XCTAssertEqual(h.boardItem("call_job_3")?.number, 3, "its own board number, not its workspace number")
        XCTAssertEqual(h.boardItem("call_job_2")?.number, 2)
        XCTAssertEqual(h.boardItem(boardId)?.number, 1)
    }
}

// MARK: - Machine fixes (crash hunt, 26 Oct): a card whose item a snapshot replaced or cleared leaves the lens

extension HandsCoordinatorHostTests {
    /// The crash hunt's coordinator-4: a snapshot that skipped an item's own resolved event (the machine moved on while
    /// the phone was away: the question was answered elsewhere, expired, or replaced by another) left that item's card
    /// dead on the lens: a pinch on it was refused (not_pending), the lens guard dropped every later pinch on the frame,
    /// and the job queue waited behind it until its deadline (up to 120 s). Now the card says "Already answered" and
    /// leaves; the item that replaced it goes up as a new card and takes his pinch.
    func testACardWhoseItemASnapshotReplacedOrClearedLeavesTheLens() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob()
        h.event(job, .question(Harness.question("q1")))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up, "q1's card")
        let stale = try XCTUnwrap(h.decisionFrame)
        func snapshot(_ change: (inout HandsJob) -> Void) throws {
            var view = try XCTUnwrap(h.store.state.jobs[job])
            change(&view)
            h.hands.handle(h.store.applySnapshot(HandsJobsReply(jobs: [view], upSeq: h.store.state.cursor, skippedJobIds: []),
                                                 includesClosed: true, requestedAt: Date()))
        }
        // Replaced: the machine asked q2 meanwhile; the snapshot carries only q2.
        let bags = HandsQuestion(ref: "q2", header: "Bags", question: "How many bags?", options: ["No bags", "1 bag"],
                                 multi: false, other: false, expiresAt: Date().addingTimeInterval(600))
        try snapshot { view in
            view.pending = HandsPending(item: .question(bags), decided: false)
            view.state = .needsYou
        }
        XCTAssertEqual(h.store.state.jobs[job]?.pending?.ref, "q2")
        let replaced = await h.waitFor(5) { h.decisionFrame != nil && h.decisionFrame != stale }
        XCTAssertTrue(replaced, "q2's card goes up as a new frame, the old one gone: \(String(describing: h.decisionFrame))")
        XCTAssertTrue(h.records("lens_note_flash").contains { $0.data["frame_id"]?.stringValue == stale },
                      "the old card said why it left")
        let fresh = try XCTUnwrap(h.decisionFrame)
        await h.settle(1.1)                                          // the pinch guard arms 1.0 s after the send
        h.tap(.choiceB, fresh)
        let answered = await h.waitFor { h.lane.decided == ["\(job):q2:2"] }
        XCTAssertTrue(answered, "\(h.lane.decided)")

        // Cleared: q3 was answered elsewhere and its resolved event lost; the snapshot shows no item.
        h.event(job, .question(Harness.question("q3")))
        let third = await h.waitFor(5) { h.decisionFrame != nil && h.decisionFrame != fresh }
        XCTAssertTrue(third, "q3's card")
        try snapshot { view in
            view.pending = nil
            view.state = .running
        }
        let gone = await h.waitFor(3) { h.decisionFrame == nil }
        XCTAssertTrue(gone, "q3's card leaves: \(String(describing: h.decisionFrame))")
        XCTAssertEqual(h.lane.decided, ["\(job):q2:2"], "nothing posted for a moot card")
    }
}

// MARK: - Machine fixes, second round (26 Oct): the "Lens shows" line names a machine card, never its words

extension HandsCoordinatorHostTests {
    /// The privacy skeptic's P6 (crit B7): the context block's "Lens shows" line, which goes into the session
    /// instructions, quoted the machine result card on the lens, hero and label. A job asked off the record whose card
    /// went up in a later conversation on the record (its delivery, the conversation-start re-show, task_result's own
    /// re-show) so gave that conversation's model its words, right after task_result told it to say only where it is,
    /// and Aster could read them out into that conversation's History, journal and archive. The card is now named there,
    /// never quoted, as a decision card is, also after "show that again".
    func testAnOffTheRecordJobsCardGivesALaterConversationNoneOfItsWordsThroughLensShows() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        h.conversation.setOffRecord(true)
        let job = try await h.newJob("check the overdraft fee on the joint account at the bank", kind: "lookup",
                                     label: "Bank fee")
        h.event(job, .progress(HandsProgress(step: "Example Bank \u{00B7} reading the overdraft page",
                                             found: ["Overdraft fee £35 a month"], slot: .running)))
        h.endConversation()
        h.tools.applyTask(.reset)
        await h.startConversation()                                  // the next conversation, on the record, lens up
        h.conversation.resetMemoryConversation()
        XCTAssertFalse(h.conversation.offRecord)
        let mark = h.conversation.realtime.debugSentEventsForTests?.count ?? 0
        h.event(job, .result(HandsResult(hero: "£35", label: "Overdraft fee a month",
                                         rows: [HandsResultRow(label: "Joint account", value: "£35 a month")],
                                         summary: "Synthetic summary that stays on the phone.", sources: [], checkedAt: Date(),
                                         confidence: .checked, isPrivate: false, stoppedAt: nil)))
        let carded = await h.waitFor { h.cards(.result).contains { $0.data["sent"]?.boolValue == true } }
        XCTAssertTrue(carded, "its card is on the lens")
        let number = try XCTUnwrap(h.boardItem("call_job_1")?.number)
        let words = ["overdraft", "joint", "example bank", "£35", "bank"]
        func leaks(_ text: String) -> [String] { words.filter { text.lowercased().contains($0) } }
        let shows = h.lens.lensShowsSummary ?? ""
        XCTAssertTrue(shows.hasPrefix("Lens shows: a result from your machine (task \(number))."), shows)
        XCTAssertEqual(leaks(shows), [], shows)
        let done = try await h.taskResult(number, id: "call_result_named")
        XCTAssertEqual(leaks(done.encodedString()), [], "\(done)")
        // The context goes out 1 s after its last change (scheduleContextUpdate's debounce), later on a loaded Mac: wait
        // until it names the card, up to 10 s, then check everything this conversation's model was sent until then.
        func sentSinceMark() -> String {
            (h.conversation.realtime.debugSentEventsForTests ?? []).dropFirst(mark).map { String(describing: $0) }
                .joined(separator: "\n")
        }
        let named = "Lens shows: a result from your machine (task \(number))."
        _ = await h.waitFor(10) { sentSinceMark().contains(named) }
        let sent = sentSinceMark()
        XCTAssertTrue(sent.contains(named), "the context names it")
        XCTAssertEqual(leaks(sent), [], "what this conversation's model was sent")
        let again = await h.lens.showAgain()
        XCTAssertTrue(again, "show that again")
        XCTAssertTrue((h.lens.lensShowsSummary ?? "").hasPrefix("Lens shows: a result from your machine"),
                      h.lens.lensShowsSummary ?? "nil")
        XCTAssertEqual(leaks(h.lens.lensShowsSummary ?? ""), [], "show that again keeps it named")
    }

    /// Crit B7 for every machine card: a result card (L5) and a failure card (L6, which carries the bridge's own text)
    /// are named in the "Lens shows" line, never quoted, in the job's own conversation too. Their words reach the model
    /// only in the quoted result note and task_result (machine text never gets the instructions' authority).
    func testTheLensShowsLineNamesAMachineResultOrFailureCardNeverItsWords() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob()
        h.finish(job)
        let up = await h.waitFor { h.cards(.result).contains { $0.data["sent"]?.boolValue == true } }
        XCTAssertTrue(up, "the result card")
        let shows = h.lens.lensShowsSummary ?? ""
        XCTAssertTrue(shows.hasPrefix("Lens shows: a result from your machine (task 1)."), shows)
        for word in ["£84", "Ryanair", "easyJet", "£91", "Google Flights", "Flights WAW"] {
            XCTAssertFalse(shows.contains(word), "\(word) in \(shows)")
        }

        let f = Harness()
        defer { f.cleanUp() }
        await f.startConversation()
        let failing = try await f.newJob()
        f.event(failing, .failed(HandsJobError(code: "blocked", text: "Kensington Library blocked it")))
        let failed = await f.waitFor { f.cards(.failed).contains { $0.data["sent"]?.boolValue == true } }
        XCTAssertTrue(failed, "the failure card")
        XCTAssertTrue(f.lensLines.joined(separator: " ").contains("Kensington"), "the lens shows the bridge's text")
        let named = f.lens.lensShowsSummary ?? ""
        XCTAssertTrue(named.hasPrefix("Lens shows: a job your machine couldn't finish (task 1)."), named)
        for word in ["Kensington", "Library", "blocked", "Flights WAW"] {
            XCTAssertFalse(named.contains(word), "\(word) in \(named)")
        }
    }
}

// MARK: - Machine fixes, second round (26 Oct): a private result's fields never reach the model

extension HandsCoordinatorHostTests {
    /// The privacy skeptic's P3 (design §9 case 18: a private result goes to the lens only, and "the model says 'It's on
    /// your lens.' only if asked"): a private result (its own flag, or a sealed span such as a door code) kept only its
    /// label in History, RECENT CONVERSATION, the archive and the journal, but the model still got its fields: the
    /// lens-only delivery note quoted the card and asked for the hero "exactly as given", and task_result quoted the
    /// result with "Give the answer in one sentence", so "what did my machine find?" had Aster say them aloud, into that
    /// conversation's History, journal and archive. The model now hears only that it is private and where it is (the lens
    /// or the phone), lens up or not; a plain result beside it is quoted as before.
    func testAPrivateResultsFieldsNeverReachTheModel() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let secrets = ["1,240", "Kowalski", "Landlord", "Due 1 Nov"]
        func leaks(_ text: String) -> [String] { secrets.filter { text.contains($0) } }
        func sent(_ h: Harness, from mark: Int) -> String {
            (h.conversation.realtime.debugSentEventsForTests ?? []).dropFirst(mark).map { String(describing: $0) }
                .joined(separator: "\n")
        }
        let mark = h.conversation.realtime.debugSentEventsForTests?.count ?? 0
        let rent = try await h.newJob("check when my rent is due and how much it is", kind: "lookup", label: "Rent due")
        h.event(rent, .result(HandsResult(hero: "£1,240", label: "Due 1 Nov to Mr Kowalski",
                                          rows: [HandsResultRow(label: "Landlord", value: "Kowalski")],
                                          summary: "Synthetic summary that stays on the phone.", sources: [],
                                          checkedAt: Date(), confidence: .checked, isPrivate: true, stoppedAt: nil)))
        let carded = await h.waitFor { h.cards(.result).contains { $0.data["sent"]?.boolValue == true } }
        XCTAssertTrue(carded, "its card is on the lens")
        XCTAssertTrue(h.lensLines.joined(separator: " ").contains("1,240"), "the lens shows it: \(h.lensLines)")
        let noted = await h.waitFor { sent(h, from: mark).contains("machine_result for task 1") }
        XCTAssertTrue(noted, "the lens-only note")
        _ = await h.waitFor(0.5) { false }
        XCTAssertEqual(leaks(sent(h, from: mark)), [], "the delivery: what the model was sent")
        let out = try await h.taskResult(1, id: "call_result_rent")
        XCTAssertEqual(out["status"]?.stringValue, "done", "\(out)")
        XCTAssertEqual(out["reason"]?.stringValue, "private", "\(out)")
        XCTAssertNil(out["quoted_result"], "\(out)")
        XCTAssertTrue(out["note"]?.stringValue?.contains("on the lens") == true, "\(out)")
        XCTAssertEqual(leaks(out.encodedString()), [], "\(out)")
        _ = await h.waitFor(0.5) { false }
        XCTAssertEqual(leaks(sent(h, from: mark)), [], "everything the model was sent")
        XCTAssertEqual(h.asked(HandsReason.result), 0, "never spoken: \(h.createReasons)")

        // A sealed span without the flag (a door code) with the lens off: on the phone, none of its fields either.
        let f = Harness()
        defer { f.cleanUp() }
        await f.startConversation(lensUp: false)
        let codes = ["4471", "Door code", "Booked", "Viewing on Saturday"]
        func codeLeaks(_ text: String) -> [String] { codes.filter { text.contains($0) } }
        let start = f.conversation.realtime.debugSentEventsForTests?.count ?? 0
        let code = try await f.newJob("find the access details for the flat viewing on Saturday", kind: "lookup",
                                      label: "Viewing access")
        f.event(code, .result(HandsResult(hero: "Booked", label: "Viewing on Saturday",
                                          rows: [HandsResultRow(label: "Door code", value: "4471")],
                                          summary: "Synthetic summary that stays on the phone.", sources: [],
                                          checkedAt: Date(), confidence: .checked, isPrivate: false, stoppedAt: nil)))
        let told = await f.waitFor { sent(f, from: start).contains("machine_result for task 1") }
        XCTAssertTrue(told, "the lens-only note")
        _ = await f.waitFor(0.5) { false }
        XCTAssertEqual(codeLeaks(sent(f, from: start)), [], "the delivery with the lens off")
        let codeOut = try await f.taskResult(1, id: "call_result_code")
        XCTAssertEqual(codeOut["reason"]?.stringValue, "private", "\(codeOut)")
        XCTAssertTrue(codeOut["note"]?.stringValue?.contains("on the phone") == true, "\(codeOut)")
        XCTAssertEqual(codeLeaks(codeOut.encodedString()), [], "\(codeOut)")
        // A plain result beside it is quoted as before.
        let fares = try await f.newJob(id: "call_job_2")
        f.finish(fares)
        let plain = try await f.taskResult(2, id: "call_result_fares")
        XCTAssertEqual(plain["quoted_result"]?.stringValue?.contains("£84"), true, "\(plain)")
        _ = await f.waitFor(0.5) { false }
        XCTAssertEqual(codeLeaks(sent(f, from: start)), [], "everything the model was sent")
    }
}

// MARK: - Machine fixes, second round (26 Oct): a late refusal of an off-the-record ask says nothing on the record

extension HandsCoordinatorHostTests {
    /// The privacy skeptic's P7: a job asked off the record whose create failed only after that conversation ended and a
    /// conversation on the record began (the phone's 15 s create timeout spanning the change) had its refusal told
    /// there: a note naming the ask ("Bank fee") with a quick_search for it instead, and a spoken notice. Aster would
    /// name the off-the-record ask aloud and might search for it on the record, into that conversation's History,
    /// journal and archive. Off the record stays off the record: no note and no response there; its line fails as
    /// before. The same refusal of a job asked on the record is told as before.
    func testALateRefusalOfAnOffTheRecordAskSaysNothingInALaterConversation() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        _ = await h.waitFor(0.3) { false }
        h.conversation.setOffRecord(true)
        h.lane.loseCreateReplies = true
        h.lane.createReplyDelay = 1.5                               // the timeout lands in the next conversation
        let ask = #"{"request":"check the overdraft fee on the joint account at the bank","label":"Bank fee","understood":"overdraft fee, joint account","kind":"lookup"}"#
        h.tools.handleCompleted([h.call("do_task", ask, id: "call_job_late")], responseHadAudio: true)
        let made = await h.waitWithoutTicks(1) { h.lane.madeJobs.count == 1 }
        XCTAssertTrue(made, "the create is on its way")
        XCTAssertEqual(h.lane.createRequests.map(\.offRecord), [true])
        h.endConversation()
        h.tools.applyTask(.reset)
        await h.startConversation(lensUp: false)                    // the next conversation, on the record
        h.conversation.resetMemoryConversation()
        XCTAssertFalse(h.conversation.offRecord)
        let mark = h.conversation.realtime.debugSentEventsForTests?.count ?? 0
        let failed = await h.waitFor(4) {
            if case .failed? = h.boardItem("call_job_late")?.state { return true }
            return false
        }
        XCTAssertTrue(failed, "its line fails: \(String(describing: h.boardItem("call_job_late")?.state))")
        _ = await h.waitFor(1) { false }
        func sent() -> String {
            (h.conversation.realtime.debugSentEventsForTests ?? []).dropFirst(mark).map { String(describing: $0) }
                .joined(separator: "\n")
        }
        let words = ["overdraft", "joint", "bank"]
        XCTAssertEqual(words.filter { sent().lowercased().contains($0) }, [], "what this conversation's model was sent")
        XCTAssertFalse(sent().contains("could not start"), "no refusal note")
        XCTAssertEqual(h.asked(HandsReason.notice), 0, "no spoken notice: \(h.createReasons)")

        // A job asked on the record here whose create is refused: told as before.
        h.lane.createReplyDelay = 0
        let own = #"{"request":"find the cheapest train to Bristol tomorrow morning","label":"Trains BRS","understood":"synthetic","kind":"prices"}"#
        h.tools.handleCompleted([h.call("do_task", own, id: "call_job_own")], responseHadAudio: true)
        let told = await h.waitFor(3) { sent().contains("Trains BRS") && sent().contains("could not start") }
        XCTAssertTrue(told, "its refusal note")
        XCTAssertEqual(h.asked(HandsReason.notice), 1, "its spoken notice: \(h.createReasons)")
    }
}

// MARK: - Machine fixes, second round (26 Oct): a live decision card is never retired

extension HandsCoordinatorHostTests {
    /// The behaviour skeptic's gap in 89420e9: nothing pinned that only a card whose item moved on is retired. Without
    /// the check that a card's item is not the job's open one, every undecided card of a job leaves on its next progress
    /// event or snapshot ("Already answered", and his pinch does nothing), and all hosted tests still passed. A live
    /// question card stays through a progress event and through a snapshot that keeps its item, with no note, and his
    /// pinch on it answers.
    func testALiveQuestionCardStaysThroughProgressAndASnapshotThatKeepsItsItem() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let job = try await h.newJob()
        h.event(job, .question(Harness.question("q1")))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up, "q1's card")
        let live = try XCTUnwrap(h.decisionFrame)
        h.event(job, .progress(HandsProgress(step: "Google Flights \u{00B7} reading fares", found: [], slot: .running)))
        await h.settle(0.8)
        XCTAssertEqual(h.decisionFrame, live, "a progress event leaves the live card")
        var view = try XCTUnwrap(h.store.state.jobs[job])
        view.lastStep = "Google Flights \u{00B7} step 2"
        h.hands.handle(h.store.applySnapshot(HandsJobsReply(jobs: [view], upSeq: h.store.state.cursor, skippedJobIds: []),
                                             includesClosed: true, requestedAt: Date()))
        XCTAssertEqual(h.store.state.jobs[job]?.pending?.ref, "q1", "the snapshot keeps the item")
        await h.settle(0.8)
        XCTAssertEqual(h.decisionFrame, live, "a snapshot that keeps its item leaves its card")
        XCTAssertFalse(h.records("lens_note_flash").contains { $0.data["frame_id"]?.stringValue == live }, "no note on it")
        XCTAssertFalse(h.records("hands_card").contains { $0.data["why"]?.stringValue == "moved_on" }, "nothing retired")
        await h.settle(1.1)                                          // the pinch guard arms 1.0 s after the send
        h.tap(.choiceA, live)
        let answered = await h.waitFor { h.lane.decided == ["\(job):q1:1"] }
        XCTAssertTrue(answered, "\(h.lane.decided)")
    }

    /// The same for an OK card: its own progress event, and another job's snapshot that clears that job's question (a
    /// real snapshot lists every open job), leave it up; Decline on it is posted.
    func testALiveOKCardStaysThroughProgressAndAnotherJobsSnapshot() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation()
        let a = try await h.newJob()
        let b = try await h.newJob("find the opening hours of the Science Museum this Saturday", kind: "lookup",
                                   label: "Museum hours", id: "call_job_2")
        h.event(a, .confirm(Harness.confirm("c1")))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up, "c1's card")
        let live = try XCTUnwrap(h.decisionFrame)
        h.event(a, .progress(HandsProgress(step: "Gmail \u{00B7} draft", found: [], slot: .running)))
        h.event(b, .question(Harness.question("q9")))
        await h.settle(0.5)
        XCTAssertEqual(h.decisionFrame, live, "b's question waits behind a's card")
        let viewA = try XCTUnwrap(h.store.state.jobs[a])
        var viewB = try XCTUnwrap(h.store.state.jobs[b])
        viewB.pending = nil
        viewB.state = .running
        h.hands.handle(h.store.applySnapshot(HandsJobsReply(jobs: [viewA, viewB], upSeq: h.store.state.cursor,
                                                            skippedJobIds: []),
                                             includesClosed: true, requestedAt: Date()))
        XCTAssertEqual(h.store.state.jobs[a]?.pending?.ref, "c1", "a still holds its OK")
        await h.settle(0.8)
        XCTAssertEqual(h.decisionFrame, live, "another job's snapshot leaves a's live card")
        XCTAssertFalse(h.records("lens_note_flash").contains { $0.data["frame_id"]?.stringValue == live }, "no note on it")
        await h.settle(1.1)
        h.tap(.decline, live)
        let answered = await h.waitFor { h.lane.decided == ["\(a):c1:deny"] }
        XCTAssertTrue(answered, "\(h.lane.decided)")
    }
}

// MARK: - Machine fixes, second round (26 Oct): a slow create reply leaves its job one line

extension HandsCoordinatorHostTests {
    /// The privacy skeptic's P4c (a nit): a create whose reply is slower than the end of the conversation that asked. The
    /// pump's snapshot brought the job first (kept off the record until its reply, c2799ef); the next conversation's
    /// first tick re-seeded it as a job of an earlier run ("hands_<id>", off the record), then the reply attached the
    /// same job to its own line: two lines, the second named "asked off the record" and running for good once the job
    /// closed. The re-seed now waits while a create of this phone is on its way, so the reply's line is the job's only
    /// one and the result closes it; another job no line tracks (one the snapshot also listed) is re-seeded at the first
    /// tick after the create answered.
    func testASlowCreateReplyAcrossAConversationsEndLeavesItsJobOneLine() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        _ = await h.waitFor(0.3) { false }                          // A's first ticks: its re-seed is done
        h.lane.createReplyDelay = 2
        let args = #"{"request":"find the cheapest train to Bristol tomorrow morning","label":"Trains BRS","understood":"synthetic","kind":"prices"}"#
        h.tools.handleCompleted([h.call("do_task", args, id: "call_job_1")], responseHadAudio: true)
        let made = await h.waitWithoutTicks(1) { h.lane.madeJobs.count == 1 }
        XCTAssertTrue(made, "the lane made the job")
        let view = try XCTUnwrap(h.lane.madeJobs.first)
        // The pump's snapshot comes first. It lists every open job: this one, and one no line of this app run tracks
        // (its memo kept, on the record).
        let earlier = Lane.jobId(0x51)
        var other = HandsJob(jobId: earlier, no: 81, state: .running, kind: .lookup, label: "Museum hours",
                             understood: "Science Museum, Saturday", createdAt: Date().addingTimeInterval(-300),
                             startedAt: Date().addingTimeInterval(-290), limits: HandsKindLimits.of(.lookup).limits)
        other.request = "find the opening hours of the Science Museum this Saturday"
        h.hands.handle(h.store.applySnapshot(HandsJobsReply(jobs: [other, view], upSeq: h.store.state.cursor,
                                                            skippedJobIds: []),
                                             includesClosed: true, requestedAt: Date()))
        h.store.setMemo(HandsJobMemo(offRecord: false), for: earlier)
        h.endConversation()                                          // A ends with the reply on its way
        h.tools.applyTask(.reset)
        await h.startConversation(lensUp: false)                     // B, on the record
        h.conversation.resetMemoryConversation()
        _ = await h.waitFor(0.3) { false }                          // B's first ticks
        let replied = await h.waitFor(4) { h.hands.jobId(forBoardItem: "call_job_1") != nil }
        XCTAssertTrue(replied, "the reply landed")
        _ = await h.waitFor(0.5) { false }                          // the ticks after it
        let lines = h.tools.board.items.filter { $0.kind == .job }.map(\.id)
        XCTAssertEqual(Set(lines), ["call_job_1", HandsCoordinator.seedPrefix + earlier],
                       "one line for the slow job, and the other job re-seeded once the create answered")
        XCTAssertFalse(h.tasksLines.contains("asked off the record"), h.tasksLines)
        XCTAssertTrue(h.tasksLines.contains("Bristol"), h.tasksLines)
        XCTAssertTrue(h.tasksLines.contains("Science Museum"), h.tasksLines)
        h.finish(view.jobId)
        let spoken = await h.waitFor(4) { h.asked(HandsReason.result) >= 1 }
        XCTAssertTrue(spoken, "the result is given: \(h.createReasons)")
        XCTAssertEqual(h.tools.board.items.filter { $0.kind == .job && $0.isRunning }.map(\.id),
                       [HandsCoordinator.seedPrefix + earlier],
                       "only the other job still runs: \(h.tools.board.items.map { "\($0.id) \($0.state)" })")
    }
}

// MARK: - W2 cloud-bridge phone landing: a private result is said to be on the lens only while the glasses show its card

extension HandsCoordinatorHostTests {
    /// The landing merge, main's lens truth meeting the private result (design §9 case 18): main tells the model a card is
    /// on the lens only once the glasses took it (s1025 r2's "Lens shows" rule; decisionShown for an open item's card),
    /// while task_result said "Say only that it is on the lens" of a private result whenever the lens was up. Asked once
    /// its card had left the lens, the card task_result puts up again was still on its way (or might never land), so
    /// Aster would say it was on the lens before it was. It names the lens only while the job's own result card is the
    /// frame the glasses took, else the phone, which always holds it; never a field either way.
    func testAPrivateResultIsSaidToBeOnTheLensOnlyWhileTheGlassesShowItsCard() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: true)
        let fields = ["1,240", "Due 1 Nov", "Payee", "Flat 4 landlord", "Synthetic summary"]
        func leaks(_ output: JSONValue?) -> [String] { fields.filter { (output?.encodedString() ?? "").contains($0) } }
        func named(_ task: Int) -> Bool {
            h.lens.lensShowsSummary?.hasPrefix("Lens shows: a result from your machine (task \(task)).") == true
        }
        let rent = try await h.newJob("check when my rent is due and how much it is", kind: "lookup", label: "Rent due")
        h.event(rent, .result(HandsResult(hero: "£1,240", label: "Due 1 Nov",
                                          rows: [HandsResultRow(label: "Payee", value: "Flat 4 landlord")],
                                          summary: "Synthetic summary that stays on the phone.", sources: [],
                                          checkedAt: Date(), confidence: .checked, isPrivate: true, stoppedAt: nil)))
        let up = await h.waitFor { named(1) }
        XCTAssertTrue(up, "its card is the frame the glasses took: \(h.lens.lensShowsSummary ?? "nil")")

        // 1. Its card on the lens: the lens.
        let shown = h.hands.taskResult(boardId: "call_job_1", number: 1)
        XCTAssertEqual(shown?["reason"]?.stringValue, "private", "\(String(describing: shown))")
        XCTAssertEqual(shown?["note"]?.stringValue, HandsToolOutput.privateResultOnLensNote, "its card on the lens")
        XCTAssertEqual(leaks(shown), [])
        // task_result put its card up again: that lands before the next card covers it.
        let again = await h.waitFor { h.cards(.result).filter { $0.data["sent"]?.boolValue == true }.count >= 2 && named(1) }
        XCTAssertTrue(again, "the card task_result put up again landed: \(h.lens.lensShowsSummary ?? "nil")")

        // 2. Another job's result card over it: the phone (that card is not this job's).
        let fares = try await h.newJob(id: "call_job_2")
        h.finish(fares)
        let covered = await h.waitFor { named(2) }
        XCTAssertTrue(covered, "the other job's card is the frame the glasses took: \(h.lens.lensShowsSummary ?? "nil")")
        let underneath = h.hands.taskResult(boardId: "call_job_1", number: 1)
        XCTAssertEqual(underneath?["reason"]?.stringValue, "private", "\(String(describing: underneath))")
        XCTAssertEqual(underneath?["note"]?.stringValue, HandsToolOutput.privateResultOnPhoneNote, "another card over it")
        XCTAssertEqual(leaks(underneath), [])
        let back = await h.waitFor { named(1) }
        XCTAssertTrue(back, "task_result put its card up again: \(h.lens.lensShowsSummary ?? "nil")")

        // 3. Another card's send on its way to replace it (the glasses still show it, but it is about to go): the phone.
        h.display.debugHoldCardSendsForTests = true
        let lens = h.lens
        let replacing = Task { @MainActor in
            await lens.presentAppCard(.answer(hero: "£3.95", lines: ["Pret flat white"], provenance: nil), rail: nil)
        }
        let onItsWay = await h.waitFor { h.display.debugHeldSendCountForTests > 0 }
        XCTAssertTrue(onItsWay, "the replacement's send is on its way")
        XCTAssertNil(h.lens.lensShowsSummary, "the model's Lens shows line already names none")
        let during = h.hands.taskResult(boardId: "call_job_1", number: 1)
        XCTAssertEqual(during?["note"]?.stringValue, HandsToolOutput.privateResultOnPhoneNote, "a card on its way over it")
        XCTAssertEqual(leaks(during), [])
        // task_result put its card up again too: both sends wait, then the glasses take them in order.
        let both = await h.waitFor { h.display.debugHeldSendCountForTests >= 2 }
        XCTAssertTrue(both, "the card task_result put up again is on its way too")
        h.display.debugAnswerHeldSendsForTests(ok: true)
        h.display.debugHoldCardSendsForTests = false
        _ = await replacing.value
        let landed = await h.waitFor { named(1) }
        XCTAssertTrue(landed, "its card is back: \(h.lens.lensShowsSummary ?? "nil")")

        // 4. Its card the frame the glasses took again: the lens.
        let last = h.hands.taskResult(boardId: "call_job_1", number: 1)
        XCTAssertEqual(last?["note"]?.stringValue, HandsToolOutput.privateResultOnLensNote, "its card back on the lens")
        XCTAssertEqual(leaks(last), [])
    }
}

// MARK: - W2 cloud-bridge phone landing fix-up: a machine result is journaled only in the conversation it was asked in

extension HandsCoordinatorHostTests {
    /// The development journal (Documents/conversations), wired as AppModel+Journal wires it.
    private func wireJournal(_ h: Harness) throws -> (ConversationJournal, URL) {
        let dir = h.dir.appendingPathComponent("journal")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let journal = ConversationJournal(directory: dir)
        journal.enabled = true
        h.history.journal = journal
        h.tools.journal = journal
        return (journal, dir)
    }

    /// The memory archive with the vault on; History's deletes reach it and the conversation as AppModel+Memory and
    /// AppModel wire them.
    private func wireArchive(_ h: Harness, keys: HostKeys) -> (MemoryTranscriptArchive, MemoryAutoLearner) {
        let archive = MemoryTranscriptArchive(directory: h.dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: keys)
        archive.unlock()
        h.enableMemoryVault()
        let learner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        h.conversation.memoryLearner = learner
        h.history.onForgotten = { [weak learner] ids in learner?.forgetConversations(ids) }
        h.history.onDeleted = { [weak c = h.conversation] ids in c?.historyDeleted(ids: ids) }
        h.history.onOffRecord = { [weak learner] id in learner?.offRecord(id) }
        XCTAssertTrue(learner.isActive)
        return (archive, learner)
    }

    /// do_task as a response's completed call (the history track logs the ask first, as ConversationController+Events);
    /// the server job id once the create answered.
    private func ask(_ h: Harness, _ request: String, label: String, kind: String = "lookup", id: String) async throws -> String {
        let args = #"{"request":"\#(request)","label":"\#(label)","understood":"synthetic","kind":"\#(kind)"}"#
        let call = h.call("do_task", args, id: id)
        h.conversation.recentNoteAsks([call])
        h.tools.handleCompleted([call], responseHadAudio: true)
        _ = await h.waitFor { h.hands.jobId(forBoardItem: id) != nil }
        return try XCTUnwrap(h.hands.jobId(forBoardItem: id), "no create reply for \(id)")
    }

    /// The ask's aside in the archive, as the history track writes it once its hold is over (a real conversation has lines
    /// of its own; the harness has none).
    private func archiveAsk(_ h: Harness, _ learner: MemoryAutoLearner, callId: String, text: String) throws {
        let id = try XCTUnwrap(h.history.currentId)
        let started = try XCTUnwrap(h.history.current?.startedAt)
        let line = MemoryTranscriptLine(id: UUID(), speaker: .aster, text: text, at: Date(), aside: "ask", tool: "do_task")
        XCTAssertTrue(learner.asideAppended(conversation: id, startedAt: started, line: line, after: nil))
        h.conversation.recentContext.askLines[callId] = line.id
    }

    /// The journal file of one conversation once the writer drained (waiting up to 2 s for `until`).
    private func journalText(_ journal: ConversationJournal, _ dir: URL, _ id: UUID,
                             until: (String) -> Bool = { _ in false }) async -> String {
        var text = ""
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            journal.store.drain()
            text = HandsRouterHostTests.journalText(dir, id)
            if until(text) { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return text
    }

    /// The journal's result records of one conversation, by call id.
    private func journalResultCalls(_ dir: URL, _ id: UUID) -> [String] {
        HandsRouterHostTests.journalRecords(dir, id).filter { $0["t"]?.stringValue == "result" }
            .compactMap { $0["call"]?.stringValue }
    }

    /// The landing's privacy check, issue 1 (design S9: late journal entries never go to the next conversation; crit
    /// C11: a result goes to the conversation that made the call, or nowhere). closed() journaled every result asked on
    /// the record and not private, under its board id, and the journal sends a call id it never saw to the conversation
    /// open now. After a relaunch a job of the earlier run is tracked again as "hands_<jobId>", an id no journal saw: a
    /// job he asked in A, which he then deleted from History, wrote his request and its result into C's journal when it
    /// closed there. A result is now journaled only in the conversation it was asked in. A job asked in A2 of the same
    /// run stays out of C as before, and History and the archive keep A deleted.
    func testALateResultAfterARelaunchIsNeverJournaledInALaterConversation() async throws {
        let keys = HostKeys()
        let first = Harness()
        let (firstJournal, journalDir) = try wireJournal(first)
        let (firstArchive, firstLearner) = wireArchive(first, keys: keys)
        await first.startConversation(lensUp: false)
        let a = try XCTUnwrap(first.history.currentId)
        let permit = try await ask(first, "renew the resident parking permit for Example Street", label: "Parking permit",
                                   id: "call_permit")
        try archiveAsk(first, firstLearner, callId: "call_permit", text: "renew the resident parking permit for Example Street")
        first.endConversation()
        firstArchive.end(a, at: Date())
        firstJournal.store.drain()
        XCTAssertTrue(HandsRouterHostTests.journalText(journalDir, a).contains("parking permit"), "A journaled its ask")
        XCTAssertNotNil(firstArchive.transcript(a), "A is archived")
        first.history.delete(a)                                      // he deletes A while the job is still open
        firstJournal.store.drain()
        XCTAssertNil(HandsRouterHostTests.journalFile(journalDir, a), "A's journal file is gone")
        XCTAssertNil(firstArchive.transcript(a), "A's archive is gone")
        first.store.saveNow()
        firstJournal.store.flush()
        first.shutDown()

        // The relaunch: the same files, a new coordinator, journal, History and archive.
        let h = Harness(relaunching: first.dir)
        defer { h.cleanUp() }
        h.lane.jobCounter = 100
        let (journal, _) = try wireJournal(h)
        let (archive, learner) = wireArchive(h, keys: keys)
        XCTAssertEqual(h.store.state.jobs[permit]?.isOpen, true, "the job is open in the relaunched store")
        XCTAssertFalse(h.history.conversations.contains { $0.id == a }, "A stays deleted after the relaunch")
        await h.startConversation(lensUp: false)                     // A2: another job asked and left open
        let a2 = try XCTUnwrap(h.history.currentId)
        let plumber = try await ask(h, "find a plumber free on Saturday near Example Square", label: "Plumber Sat",
                                    id: "call_plumber")
        try archiveAsk(h, learner, callId: "call_plumber", text: "find a plumber free on Saturday near Example Square")
        h.endConversation()
        archive.end(a2, at: Date())
        h.tools.applyTask(.reset)

        await h.startConversation(lensUp: false)                     // C, on the record
        h.conversation.resetMemoryConversation()
        let c = try XCTUnwrap(h.history.currentId)
        let permitLine = HandsCoordinator.seedPrefix + permit
        let seeded = await h.waitFor(3) { h.boardItem(permitLine) != nil }
        XCTAssertTrue(seeded, "the earlier run's job is re-seeded: \(h.tools.board.items.map(\.id))")
        h.finish(permit, hero: "£45")
        h.finish(plumber, hero: "£60")
        _ = await h.waitFor(5) { h.asked(HandsReason.result) >= 2 }
        XCTAssertEqual(h.asked(HandsReason.result), 2, "both are given in C (crit S10): \(h.createReasons)")
        h.endConversation()

        let cText = await journalText(journal, journalDir, c) { $0.contains("£45") }
        let cResults = journalResultCalls(journalDir, c)
        XCTAssertFalse(cResults.contains("call_plumber"), "A2's job is never journaled in C: \(cResults)")
        XCTAssertFalse(cResults.contains(permitLine), "the earlier run's job is journaled in C: \(cResults)")
        XCTAssertFalse(cText.lowercased().contains("plumber"), "A2's request in C's journal")
        XCTAssertFalse(cText.contains("parking permit"), "the deleted conversation's request in C's journal")
        XCTAssertFalse(cText.contains("£45"), "the earlier run's result in C's journal")
        XCTAssertFalse(cText.contains("£60"), "A2's result in C's journal")
        // The archive and History, as before: A stays deleted; A2's late aside goes to A2.
        XCTAssertNil(archive.transcript(a), "A never comes back in the archive")
        XCTAssertFalse(archive.transcripts.flatMap(\.lines).contains { $0.text.contains("£45") },
                       "the deleted conversation's result is nowhere in the archive")
        XCTAssertTrue(archive.transcript(a2)?.lines.contains { $0.aside == "result" && $0.text.contains("£60") } == true,
                      "A2's late aside: \(archive.transcript(a2)?.lines.map { $0.aside ?? $0.text } ?? [])")
        XCTAssertFalse(h.history.conversations.contains { $0.id == a }, "A stays deleted from History")
        XCTAssertFalse(h.history.conversations.contains { $0.cards.contains { $0.summary.contains("Parking") } },
                       "no History card outside its conversation")
    }

    /// The same rule for a job made again (P9: Try again, Run again), whose board id ("retry_<id>") no journal saw: a Try
    /// again in C that closes in C is journaled there; one whose result closes in D is not, and neither is a Run again
    /// from the phone between conversations (no conversation asked it), whose result closes in E. Before, both late ones
    /// wrote his request and their result into the conversation open when they closed.
    func testAJobMadeAgainIsJournaledOnlyInTheConversationItWasAskedIn() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (journal, journalDir) = try wireJournal(h)
        func failed(_ boardId: String) -> Bool {
            if case .failed? = h.boardItem(boardId)?.state { return true }
            return false
        }
        func again(after lines: Set<String>) async -> (String, String)? {
            _ = await h.waitWithoutTicks(3) {
                h.tools.board.items.contains { !lines.contains($0.id) && $0.id.hasPrefix("retry_")
                    && h.hands.jobId(forBoardItem: $0.id) != nil }
            }
            guard let line = h.tools.board.items.first(where: { !lines.contains($0.id) && $0.id.hasPrefix("retry_") })?.id,
                  let job = h.hands.jobId(forBoardItem: line) else { return nil }
            return (line, job)
        }
        await h.startConversation(lensUp: false)                     // C
        let c = try XCTUnwrap(h.history.currentId)
        // Try again in C, closed in C.
        let library = try await ask(h, "find the opening hours of Example Library this Saturday", label: "Library hours",
                                    id: "call_library")
        h.event(library, .failed(HandsJobError(code: "machine_offline", text: "Example Library was not reachable")))
        _ = await h.waitFor(2) { failed("call_library") }
        let beforeLibrary = Set(h.tools.board.items.map(\.id))
        XCTAssertTrue(h.hands.retryJob(boardId: "call_library"), "Try again")
        let libraryMade = await again(after: beforeLibrary)
        let (libraryAgainLine, libraryAgain) = try XCTUnwrap(libraryMade, "the new job")
        let given = h.asked(HandsReason.result)
        h.event(libraryAgain, .result(HandsResult(hero: "09:00", label: "Opens Saturday", rows: [],
                                                  summary: "Synthetic summary.", sources: [], checkedAt: Date(),
                                                  confidence: .checked, isPrivate: false, stoppedAt: nil)))
        _ = await h.waitFor(4) { h.asked(HandsReason.result) > given }
        // Try again in C, closed in D.
        let mot = try await ask(h, "book the cheapest MOT slot at Example Garage next week", label: "MOT slot",
                                kind: "errand", id: "call_mot")
        h.event(mot, .failed(HandsJobError(code: "machine_offline", text: "Example Garage was not reachable")))
        _ = await h.waitFor(2) { failed("call_mot") }
        let before = Set(h.tools.board.items.map(\.id))
        XCTAssertTrue(h.hands.retryJob(boardId: "call_mot"), "Try again")
        let motMade = await again(after: before)
        let (motAgainLine, motAgain) = try XCTUnwrap(motMade, "the new job")
        h.endConversation()
        h.tools.applyTask(.reset)
        await h.startConversation(lensUp: false)                     // D
        h.conversation.resetMemoryConversation()
        let d = try XCTUnwrap(h.history.currentId)
        let inD = h.asked(HandsReason.result)
        h.event(motAgain, .result(HandsResult(hero: "£35", label: "Tue 09:40", rows: [], summary: "Synthetic summary.",
                                              sources: [], checkedAt: Date(), confidence: .checked, isPrivate: false,
                                              stoppedAt: nil)))
        _ = await h.waitFor(4) { h.asked(HandsReason.result) > inD }
        XCTAssertGreaterThan(h.asked(HandsReason.result), inD, "it is given in D (crit S10): \(h.createReasons)")
        h.endConversation()
        // Run again from the phone, between conversations; closed in E.
        let between = Set(h.tools.board.items.map(\.id))
        XCTAssertTrue(h.hands.runAgain(jobId: motAgain), "Run again")
        let runMade = await again(after: between)
        let (runAgainLine, runAgain) = try XCTUnwrap(runMade, "the job Run again made")
        h.tools.applyTask(.reset)
        await h.startConversation(lensUp: false)                     // E
        h.conversation.resetMemoryConversation()
        let e = try XCTUnwrap(h.history.currentId)
        let inE = h.asked(HandsReason.result)
        h.event(runAgain, .result(HandsResult(hero: "£33", label: "Wed 08:20", rows: [], summary: "Synthetic summary.",
                                              sources: [], checkedAt: Date(), confidence: .checked, isPrivate: false,
                                              stoppedAt: nil)))
        _ = await h.waitFor(4) { h.asked(HandsReason.result) > inE }
        h.endConversation()

        let cText = await journalText(journal, journalDir, c) { $0.contains("Opens Saturday") }
        XCTAssertTrue(journalResultCalls(journalDir, c).contains(libraryAgainLine),
                      "a Try again closed in its own conversation is journaled there: \(journalResultCalls(journalDir, c))")
        XCTAssertTrue(cText.contains("Opens Saturday"), "its result in C's journal")
        let dText = await journalText(journal, journalDir, d) { $0.contains("£35") }
        XCTAssertFalse(journalResultCalls(journalDir, d).contains(motAgainLine),
                       "C's Try again journaled in D: \(journalResultCalls(journalDir, d))")
        XCTAssertFalse(dText.contains("MOT slot at Example Garage"), "C's request in D's journal")
        XCTAssertFalse(dText.contains("£35"), "C's Try again's result in D's journal")
        let eText = await journalText(journal, journalDir, e) { $0.contains("£33") }
        XCTAssertFalse(journalResultCalls(journalDir, e).contains(runAgainLine),
                       "the Run again journaled in E: \(journalResultCalls(journalDir, e))")
        XCTAssertFalse(eText.contains("MOT slot at Example Garage"), "the Run again's request in E's journal")
        XCTAssertFalse(eText.contains("£33"), "the Run again's result in E's journal")
    }
}

// MARK: - W2 cloud-bridge phone landing fix-up: "off the record" said after the ask covers that job too

extension HandsCoordinatorHostTests {
    /// The landing's privacy check, issue 2 (design §5.10): "off the record" covers the whole conversation. History drops
    /// its lines and cards, the journal rewrites its file to the header, the archive forgets it. But the coordinator
    /// decided a job's off the record once, at do_task, so a job he asked just before he said it stayed on the record: a
    /// later conversation on the record quoted his ask in its Tasks lines, spoke its result there (its note quoting the
    /// result), task_result quoted it with "Give the answer in one sentence", and jobs.json kept its words for 30 days.
    /// The jobs asked in the conversation so far now go off the record with it, a create still on its way too (its reply
    /// cannot set the job back on the record): the same answers as a job asked off the record.
    func testAJobAskedBeforeHeWentOffTheRecordGoesOffTheRecordWithIt() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (journal, journalDir) = try wireJournal(h)
        let (archive, learner) = wireArchive(h, keys: HostKeys())
        let words = ["tenancy", "deposit scheme", "example lettings", "1,450", "parcel", "example couriers"]
        func leaks(_ text: String) -> [String] { words.filter { text.lowercased().contains($0) } }
        // P, an earlier conversation on the record: its job still runs when A goes off the record, and stays on it.
        await h.startConversation(lensUp: false)
        let trains = try await ask(h, "find the cheapest train to Bristol tomorrow morning", label: "Trains BRS",
                                   id: "call_ask_p")
        h.endConversation()
        h.tools.applyTask(.reset)
        await h.startConversation(lensUp: false)                     // A
        let a = try XCTUnwrap(h.history.currentId)
        let tenancy = try await ask(h, "check which deposit scheme holds my tenancy deposit with Example Lettings",
                                    label: "Tenancy deposit", id: "call_ask_a")
        try archiveAsk(h, learner, callId: "call_ask_a",
                       text: "check which deposit scheme holds my tenancy deposit with Example Lettings")
        // A second ask whose create reply is still on its way when he says it.
        h.lane.createReplyDelay = 1
        let args = #"{"request":"rebook the parcel collection with Example Couriers for Friday","label":"Parcel pickup","understood":"synthetic","kind":"errand"}"#
        h.tools.handleCompleted([h.call("do_task", args, id: "call_ask_b")], responseHadAudio: true)
        let sentCreate = await h.waitFor { h.lane.createRequests.count == 3 }
        XCTAssertTrue(sentCreate, "setup: its create went out")
        journal.store.drain()
        XCTAssertTrue(HandsRouterHostTests.journalText(journalDir, a).lowercased().contains("tenancy"), "journaled first")
        XCTAssertNil(h.hands.jobId(forBoardItem: "call_ask_b"), "setup: its create reply is on its way")
        h.conversation.setOffRecord(true)                            // "Aster, off the record."
        let replied = await h.waitFor(4) { h.hands.jobId(forBoardItem: "call_ask_b") != nil }
        XCTAssertTrue(replied, "the create reply landed")
        h.lane.createReplyDelay = 0
        let parcel = try XCTUnwrap(h.hands.jobId(forBoardItem: "call_ask_b"))
        XCTAssertEqual(h.lane.createRequests.map(\.offRecord), [false, false, false], "all were asked on the record")
        XCTAssertEqual(h.store.snapshot.memos[tenancy]?.offRecord, true, "the job asked before he said it")
        XCTAssertEqual(h.store.snapshot.memos[parcel]?.offRecord, true, "the create that answered after he said it")
        XCTAssertEqual(h.store.snapshot.memos[trains]?.offRecord, false, "P's job stays on the record")
        journal.store.drain()
        XCTAssertFalse(HandsRouterHostTests.journalText(journalDir, a).lowercased().contains("tenancy"), "the journal forgot A")
        XCTAssertNil(archive.transcript(a)?.lines.first { $0.text.lowercased().contains("tenancy") }, "the archive forgot A")
        h.endConversation()
        h.tools.applyTask(.reset)

        await h.startConversation(lensUp: false)                     // C, on the record
        h.conversation.resetMemoryConversation()
        XCTAssertFalse(h.conversation.offRecord)
        let c = try XCTUnwrap(h.history.currentId)
        let mark = h.conversation.realtime.debugSentEventsForTests?.count ?? 0
        let tenancyNumber = try XCTUnwrap(h.boardItem("call_ask_a")?.number)
        let parcelNumber = try XCTUnwrap(h.boardItem("call_ask_b")?.number)
        XCTAssertTrue(h.tasksLines.contains(TaskLines.offRecordQuery), h.tasksLines)
        XCTAssertEqual(leaks(h.tasksLines), [], "C's Tasks lines: \(h.tasksLines)")
        XCTAssertTrue(h.tasksLines.contains("Bristol"), "P's job keeps its words: \(h.tasksLines)")
        h.event(tenancy, .result(HandsResult(hero: "£1,450", label: "Held by Example Deposit Scheme",
                                             rows: [HandsResultRow(label: "Agent", value: "Example Lettings")],
                                             summary: "Synthetic summary that stays on the phone.", sources: [],
                                             checkedAt: Date(), confidence: .checked, isPrivate: false, stoppedAt: nil)))
        h.event(parcel, .result(HandsResult(hero: "Fri 10:00", label: "Collection with Example Couriers", rows: [],
                                            summary: "Synthetic summary that stays on the phone.", sources: [],
                                            checkedAt: Date(), confidence: .checked, isPrivate: false, stoppedAt: nil)))
        let delivered = await h.waitFor {
            h.records("hands_delivery").filter { $0.data["kind"]?.stringValue == "result" }.count >= 2
        }
        XCTAssertTrue(delivered, "both deliveries")
        _ = await h.waitFor(1) { false }
        XCTAssertEqual(h.asked(HandsReason.result), 0, "nothing of either is spoken in C: \(h.createReasons)")
        for (number, id) in [(tenancyNumber, "call_result_a"), (parcelNumber, "call_result_b")] {
            let out = try await h.taskResult(number, id: id)
            XCTAssertEqual(out["off_record"], true, "\(out)")
            XCTAssertNil(out["quoted_result"], "\(out)")
            XCTAssertEqual(leaks(out.encodedString()), [], "task_result in C: \(out)")
        }
        _ = await h.waitFor(0.5) { false }
        let sent = (h.conversation.realtime.debugSentEventsForTests ?? []).dropFirst(mark).map { String(describing: $0) }
            .joined(separator: "\n")
        XCTAssertEqual(leaks(sent), [], "what C's model was sent")
        XCTAssertFalse(h.historyCards.contains { $0.kind == "job" }, "\(h.historyCards.map(\.summary))")
        h.endConversation()
        let cText = await journalText(journal, journalDir, c) { $0.contains("1,450") }
        XCTAssertEqual(leaks(cText), [], "C's journal")
        XCTAssertEqual(journalResultCalls(journalDir, c), [], "no result record in C")
        XCTAssertEqual(leaks(archive.transcripts.flatMap(\.lines).map(\.text).joined(separator: " ")), [], "the archive")
        h.store.saveNow()
        let file = try String(contentsOf: h.dir.appendingPathComponent("hands/jobs.json"), encoding: .utf8)
        XCTAssertEqual(leaks(file), [], "jobs.json once they closed")
    }
}

// MARK: - W2 cloud-bridge phone landing fix-up: an off-the-record job is said to need the lens only while its card is there

extension HandsCoordinatorHostTests {
    /// The landing's merge check, its should-fix (its P2 and P2b): task_result for a job asked off the record, from a
    /// later conversation on the record, said "on the lens or the phone" whatever the lens showed, against main's
    /// lens-truth rule. With the job's OK card up he pinched Approve, the undo card (its one button Cancel) came up and
    /// task_result still sent him to the lens, where a pinch cancels the send he just approved; with the lens off it
    /// named the lens too. It now says the lens only while the job's own card there is the frame the glasses took, else
    /// the phone, as task_reply and the job's on-the-record answers do; never its words either way.
    func testAnOffTheRecordJobIsSaidToNeedTheLensOnlyWhileItsCardIsThere() async throws {
        let lensNeed = "It was asked off the record: it needs the user on the lens. Say only that, in a few words."
        let phoneNeed = "It was asked off the record: it needs the user on the phone. Say only that, in a few words."
        let lensResult = "It was asked off the record: its result is on the lens. Say only that, in a few words."
        let phoneResult = "It was asked off the record: its result is on the phone. Say only that, in a few words."
        let words = ["sam", "running late", "gmail", "airport", "heathrow", "£84", "ryanair", "overdraft", "£35"]
        func leaks(_ value: JSONValue?) -> [String] { words.filter { (value?.encodedString() ?? "").lowercased().contains($0) } }
        func note(_ value: JSONValue?) -> String { value?["note"]?.stringValue ?? "<nil>" }
        /// A job asked off the record in A, and B, a later conversation on the record.
        func offRecordJob(_ h: Harness, lensUp: Bool, _ request: String, kind: String, label: String) async throws -> String {
            await h.startConversation(lensUp: lensUp)
            h.conversation.setOffRecord(true)
            let job = try await h.newJob(request, kind: kind, label: label)
            h.endConversation()
            h.tools.applyTask(.reset)
            await h.startConversation(lensUp: lensUp)
            h.conversation.resetMemoryConversation()
            XCTAssertFalse(h.conversation.offRecord, "setup: the later conversation is on the record")
            return job
        }

        // Its OK card on the lens, then the undo window after Approve.
        let h = Harness(undoSeconds: 10)
        defer { h.cleanUp() }
        let send = try await offRecordJob(h, lensUp: true, "email Sam that I'm running late", kind: "errand",
                                          label: "Email Sam")
        let number = try XCTUnwrap(h.boardItem("call_job_1")?.number)
        h.event(send, .confirm(Harness.confirm("c_off")))
        let up = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(up, "its OK card goes up: \(h.lensLines)")
        let okFrame = try XCTUnwrap(h.decisionFrame)
        await h.settle(0.2)
        let shown = h.hands.taskResult(boardId: "call_job_1", number: number)
        XCTAssertEqual(shown?["off_record"], true, "\(String(describing: shown))")
        XCTAssertEqual(note(shown), lensNeed, "its OK card is the frame the glasses took")
        XCTAssertEqual(leaks(shown), [])
        await h.settle(1.5)                                          // past the pinch guard's 1.0 s
        h.tap(.approve, okFrame)
        let undo = await h.waitFor { h.decisionFrame != nil && h.decisionFrame != okFrame }
        XCTAssertTrue(undo, "the undo card: \(h.lensLines)")
        XCTAssertEqual(h.frameOnLens?.rail?.primary, .cancel, "its one button is Cancel")
        XCTAssertNil(h.frameOnLens?.rail?.secondary, "no Approve on it")
        XCTAssertTrue(h.hands.undoWindowOpen)
        let during = h.hands.taskResult(boardId: "call_job_1", number: number)
        XCTAssertEqual(note(during), phoneNeed, "the undo window: never the lens")
        XCTAssertEqual(leaks(during), [])
        h.send(.speechStarted(itemId: "item_yes", audioStartMs: 0))
        h.send(.inputTranscriptCompleted(itemId: "item_yes", transcript: "yes send it"))
        await h.settle(0.2)
        let reply = await h.hands.taskReply(h.call("task_reply", #"{"task":\#(number),"text":"yes send it"}"#, id: "call_yes"),
                                            refusal: nil, origin: nil)
        XCTAssertEqual(reply.output["reason"]?.stringValue, "needs_phone", "task_reply says the phone too: \(reply.output)")
        XCTAssertTrue(h.lane.decided.isEmpty, "the send still waits for its undo window")

        // Its result card on the lens, then another job's card over it.
        let r = Harness()
        defer { r.cleanUp() }
        let fee = try await offRecordJob(r, lensUp: true, "check the overdraft fee on the joint account", kind: "lookup",
                                         label: "Fee check")
        func named(_ task: Int) -> Bool {
            r.lens.lensShowsSummary?.hasPrefix("Lens shows: a result from your machine (task \(task)).") == true
        }
        r.event(fee, .result(HandsResult(hero: "£35", label: "Overdraft fee a month", rows: [],
                                         summary: "Synthetic summary that stays on the phone.", sources: [],
                                         checkedAt: Date(), confidence: .checked, isPrivate: false, stoppedAt: nil)))
        let carded = await r.waitFor { named(1) }
        XCTAssertTrue(carded, "its card is the frame the glasses took: \(r.lens.lensShowsSummary ?? "nil")")
        let onLens = r.hands.taskResult(boardId: "call_job_1", number: 1)
        XCTAssertEqual(note(onLens), lensResult, "its card on the lens")
        XCTAssertEqual(leaks(onLens), [])
        // task_result put its card up again: that lands before the next card covers it.
        let again = await r.waitFor { r.cards(.result).filter { $0.data["sent"]?.boolValue == true }.count >= 2 && named(1) }
        XCTAssertTrue(again, "the card task_result put up again landed: \(r.lens.lensShowsSummary ?? "nil")")
        let fares = try await r.newJob(id: "call_job_2")             // asked on the record
        r.finish(fares)
        let covered = await r.waitFor { named(2) }
        XCTAssertTrue(covered, "the other job's card is the frame the glasses took: \(r.lens.lensShowsSummary ?? "nil")")
        let underneath = r.hands.taskResult(boardId: "call_job_1", number: 1)
        XCTAssertEqual(note(underneath), phoneResult, "another card over it")
        XCTAssertEqual(leaks(underneath), [])

        // The lens off: a question and a result are the phone's.
        let f = Harness()
        defer { f.cleanUp() }
        let quiet = try await offRecordJob(f, lensUp: false, "find the cheapest direct flight to Warsaw on the 2nd",
                                           kind: "prices", label: "Flights WAW")
        f.event(quiet, .question(Harness.question("q_off")))
        await f.settle(0.3)
        let asking = f.hands.taskResult(boardId: "call_job_1", number: 1)
        XCTAssertEqual(note(asking), phoneNeed, "the lens off, a question")
        XCTAssertEqual(leaks(asking), [])
        f.finish(quiet)
        await f.settle(0.3)
        let done = f.hands.taskResult(boardId: "call_job_1", number: 1)
        XCTAssertEqual(note(done), phoneResult, "the lens off, a result")
        XCTAssertEqual(leaks(done), [])
    }
}

// MARK: - W2 cloud-bridge phone landing fix-up: a test pins the private question against main's lens truth

extension HandsCoordinatorHostTests {
    /// The landing's merge check, a nit (its P1): the merge resolved the branch's private question against main's lens
    /// truth (task_result names the lens for an open item only while its card is the frame the glasses took), and no
    /// committed test pinned it: the branch's own test runs with the card taken as shown. While the question's card is
    /// on its way, task_result says the phone and the "Lens shows" line names nothing; once the glasses took it, the lens,
    /// and "Lens shows" names it as a question from the machine. Never its words or options (synthetic door codes).
    func testAPrivateQuestionIsOnTheLensOnlyOnceTheGlassesTookItsCard() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: true)
        let job = try await h.newJob("sort out the parcel delivery for tomorrow", kind: "errand", label: "Parcel")
        let code = HandsQuestion(ref: "q_code", header: "Door", question: "Which door code should I give the courier?",
                                 options: ["Code 4471", "Code 5582"], multi: false, other: false,
                                 expiresAt: Date().addingTimeInterval(600))
        XCTAssertTrue(HandsDeliveryPolicy.isPrivate(code), "setup: private")
        XCTAssertNotNil(HandsLensCopy.questionCard(code), "setup: it has a lens card")
        let words = ["4471", "5582", "door", "courier"]
        func leaks(_ text: String) -> [String] { words.filter { text.lowercased().contains($0) } }
        h.display.debugHoldCardSendsForTests = true
        h.event(job, .question(code))
        let onItsWay = await h.waitFor { h.display.debugHeldSendCountForTests > 0 }
        XCTAssertTrue(onItsWay, "the private question's card is on its way")
        let early = h.hands.taskResult(boardId: "call_job_1", number: 1)
        XCTAssertEqual(early?["reason"]?.stringValue, "private", "\(String(describing: early))")
        XCTAssertEqual(early?["note"]?.stringValue, HandsToolOutput.privateQuestionOnPhoneNote, "on its way: the phone")
        XCTAssertNil(h.lens.lensShowsSummary, "not named before the glasses took it")
        XCTAssertEqual(leaks(early?.encodedString() ?? ""), [])
        h.display.debugAnswerHeldSendsForTests(ok: true)
        h.display.debugHoldCardSendsForTests = false
        let taken = await h.waitFor { h.decisionFrame != nil }
        XCTAssertTrue(taken, "the glasses took it")
        await h.settle(0.2)
        let late = h.hands.taskResult(boardId: "call_job_1", number: 1)
        let shows = h.lens.lensShowsSummary ?? ""
        XCTAssertEqual(late?["note"]?.stringValue, HandsToolOutput.privateQuestionOnLensNote, "taken: the lens")
        XCTAssertEqual(leaks(late?.encodedString() ?? ""), [])
        XCTAssertTrue(shows.hasPrefix("Lens shows: a question from your machine (task 1)."), shows)
        XCTAssertEqual(leaks(shows), [], shows)
    }
}

// MARK: - W2 cloud-bridge phone landing fix-up: "off the record" after History lost the live conversation

/// The vault's rows in RAM (Forget everything from the phone, below).
private final class HistoryLossVaultStore: MemoryBlobStore {
    private var rows: [UUID: MemoryBlobRow] = [:]
    func allRows() throws -> [MemoryBlobRow] { Array(rows.values) }
    func upsert(_ row: MemoryBlobRow) throws { rows[row.id] = row }
    func delete(id: UUID) throws { rows[id] = nil }
    func destroy() throws { rows = [:] }
}

extension HandsCoordinatorHostTests {
    /// How History loses the conversation that is still live.
    private enum HistoryLoss: String, CaseIterable {
        /// Settings › Memory › Forget everything with "Also delete History", from the phone while the call goes on
        /// (MemoryVaultView.startForgetAll's commit: the vault's wipe, then History's Clear all).
        case forgetEverythingWithHistory = "Forget everything with History"
        /// History › the live conversation › Delete (HistoryView: `delete(_:)`).
        case deleteFromHistory = "delete from History"
        /// "Forget this conversation" (ConversationController.forgetThisConversation): its record goes, a new one
        /// opens.
        case forgetThisConversation = "forget this conversation"
    }

    /// The final merge round's skeptic, its should-fix (design §5.10): "off the record" said after History lost the
    /// conversation that is still live took none of its jobs off the record. Forget everything with "Also delete
    /// History" from the phone and History's delete of that conversation leave History with no current record while the
    /// call goes on, and "forget this conversation" opens a new one. The coordinator found a conversation's jobs by its
    /// History record only, so conversationWentOffRecord marked nothing (or only the jobs asked after the new record
    /// opened): a job he asked just before stayed on the record, and a later conversation on the record quoted his ask
    /// in its Tasks lines, spoke its result there and sent its words to the model. "Off the record" now takes every job
    /// started in the conversation so far, the ones asked before History lost it and after it alike, and still none of
    /// an earlier conversation's.
    func testOffTheRecordAfterHistoryLostTheLiveConversationStillTakesItsJobs() async throws {
        for loss in HistoryLoss.allCases { try await offTheRecord(after: loss) }
    }

    private func offTheRecord(after loss: HistoryLoss) async throws {
        let p = loss.rawValue
        let h = Harness()
        defer { h.cleanUp() }
        let (journal, journalDir) = try wireJournal(h)
        // The vault, the archive and History's hooks, as AppModel+M5 and AppModel+Memory wire them.
        let keys = HostKeys()
        let suite = "hands-history-loss-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let vault = MemoryVault()
        vault.configure(MemoryVault.Dependencies(keys: keys, store: HistoryLossVaultStore(), backup: nil,
                                                 workspaceBinding: "ws",
                                                 defaults: try XCTUnwrap(UserDefaults(suiteName: suite))))
        await vault.unlock()
        XCTAssertEqual(vault.state, .ready, p)
        let archive = MemoryTranscriptArchive(directory: h.dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: keys)
        archive.unlock()
        h.enableMemoryVault()
        h.conversation.vault = vault
        let learner = MemoryAutoLearner(archive: archive, vault: vault)
        h.conversation.memoryLearner = learner
        XCTAssertTrue(learner.isActive, p)
        h.history.onForgotten = { [weak learner] ids in learner?.forgetConversations(ids) }
        h.history.onDeleted = { [weak c = h.conversation] ids in c?.historyDeleted(ids: ids) }
        h.history.onOffRecord = { [weak learner] id in learner?.offRecord(id) }
        vault.onWipe.append { [weak c = h.conversation] in c?.scheduleContextUpdate() }
        vault.onWipe.append { [weak lens = h.lens] in lens?.forgetEverything() }
        let words = ["tenancy", "deposit scheme", "example lettings", "1,450",
                     "parcel", "example couriers", "fri 10:00"]
        func leaks(_ text: String) -> [String] { words.filter { text.lowercased().contains($0) } }

        // P, an earlier conversation on the record: its job still runs through A, and stays on the record.
        await h.startConversation(lensUp: false)
        let trains = try await ask(h, "find the cheapest train to Bristol tomorrow morning", label: "Trains BRS",
                                   id: "call_loss_p")
        h.endConversation()
        h.tools.applyTask(.reset)

        // A: an ask on the record, then History loses A while the call goes on, another ask, then "off the record".
        await h.startConversation(lensUp: false)
        let a = try XCTUnwrap(h.history.currentId, p)
        let tenancy = try await ask(h, "check which deposit scheme holds my tenancy deposit with Example Lettings",
                                    label: "Tenancy deposit", id: "call_loss_a")
        switch loss {
        case .forgetEverythingWithHistory:
            XCTAssertTrue(vault.beginForgetEverything(), "\(p): the window opens")
            try await vault.forgetEverything()
            h.history.deleteAll()
        case .deleteFromHistory:
            h.history.delete(a)
        case .forgetThisConversation:
            // As ConversationJournalHostTests and Quality25OctCrashHuntHostTests drive it: the conversation open (the
            // harness opens History itself) and no channel while it runs (the fresh call it asks for is not tested).
            h.conversation.conversationOpen = true
            h.conversation.channelOpen = false
            h.conversation.forgetThisConversation()
            h.conversation.channelOpen = true
            h.conversation.conversationOpen = false
        }
        XCTAssertNotEqual(h.history.currentId, a, "\(p): History no longer holds A as the live conversation")
        XCTAssertFalse(h.history.conversations.contains { $0.id == a }, "\(p): A is gone from History")
        let parcel = try await ask(h, "rebook the parcel collection with Example Couriers for Friday",
                                   label: "Parcel pickup", kind: "errand", id: "call_loss_b")
        h.conversation.setOffRecord(true)                            // "Aster, off the record."
        XCTAssertEqual(h.lane.createRequests.map(\.offRecord), [false, false, false], "\(p): all asked on the record")
        XCTAssertEqual(h.store.snapshot.memos[tenancy]?.offRecord, true, "\(p): the job asked before History lost A")
        XCTAssertEqual(h.store.snapshot.memos[parcel]?.offRecord, true, "\(p): the job asked after it")
        XCTAssertEqual(h.store.snapshot.memos[trains]?.offRecord, false, "\(p): P's job stays on the record")
        h.endConversation()
        h.tools.applyTask(.reset)

        // C, a later conversation on the record.
        await h.startConversation(lensUp: false)
        h.conversation.resetMemoryConversation()
        XCTAssertFalse(h.conversation.offRecord, p)
        let c = try XCTUnwrap(h.history.currentId, p)
        let mark = h.conversation.realtime.debugSentEventsForTests?.count ?? 0
        let seeded = await h.waitFor { h.boardItem("call_loss_a") != nil && h.boardItem("call_loss_b") != nil }
        XCTAssertTrue(seeded, "\(p): both open jobs are on C's board: \(h.tools.board.items.map(\.id))")
        let tenancyNumber = try XCTUnwrap(h.boardItem("call_loss_a")?.number, p)
        let parcelNumber = try XCTUnwrap(h.boardItem("call_loss_b")?.number, p)
        XCTAssertTrue(h.tasksLines.contains(TaskLines.offRecordQuery), "\(p): \(h.tasksLines)")
        XCTAssertEqual(leaks(h.tasksLines), [], "\(p): C's Tasks lines: \(h.tasksLines)")
        XCTAssertTrue(h.tasksLines.contains("Bristol"), "\(p): P's job keeps its words: \(h.tasksLines)")
        h.event(tenancy, .result(HandsResult(hero: "£1,450", label: "Held by Example Deposit Scheme",
                                             rows: [HandsResultRow(label: "Agent", value: "Example Lettings")],
                                             summary: "Synthetic summary that stays on the phone.", sources: [],
                                             checkedAt: Date(), confidence: .checked, isPrivate: false, stoppedAt: nil)))
        h.event(parcel, .result(HandsResult(hero: "Fri 10:00", label: "Collection with Example Couriers", rows: [],
                                            summary: "Synthetic summary that stays on the phone.", sources: [],
                                            checkedAt: Date(), confidence: .checked, isPrivate: false, stoppedAt: nil)))
        let delivered = await h.waitFor {
            h.records("hands_delivery").filter { $0.data["kind"]?.stringValue == "result" }.count >= 2
        }
        XCTAssertTrue(delivered, "\(p): both deliveries")
        _ = await h.waitFor(1) { false }
        XCTAssertEqual(h.asked(HandsReason.result), 0, "\(p): nothing of either is spoken in C: \(h.createReasons)")
        for (number, id) in [(tenancyNumber, "call_loss_result_a"), (parcelNumber, "call_loss_result_b")] {
            let out = try await h.taskResult(number, id: id)
            XCTAssertEqual(out["off_record"], true, "\(p): \(out)")
            XCTAssertNil(out["quoted_result"], "\(p): \(out)")
            XCTAssertEqual(leaks(out.encodedString()), [], "\(p): task_result in C: \(out)")
        }
        _ = await h.waitFor(0.5) { false }
        let sent = (h.conversation.realtime.debugSentEventsForTests ?? []).dropFirst(mark).map { String(describing: $0) }
            .joined(separator: "\n")
        XCTAssertEqual(leaks(sent), [], "\(p): what C's model was sent")
        XCTAssertFalse(h.historyCards.contains { $0.kind == "job" }, "\(p): \(h.historyCards.map(\.summary))")
        h.endConversation()
        let cText = await journalText(journal, journalDir, c) { $0.contains("1,450") }
        XCTAssertEqual(leaks(cText), [], "\(p): C's journal")
        XCTAssertEqual(journalResultCalls(journalDir, c), [], "\(p): no result record in C")
        XCTAssertEqual(leaks(archive.transcripts.flatMap(\.lines).map(\.text).joined(separator: " ")), [],
                       "\(p): the archive")
        h.store.saveNow()
        let file = try String(contentsOf: h.dir.appendingPathComponent("hands/jobs.json"), encoding: .utf8)
        XCTAssertEqual(leaks(file), [], "\(p): jobs.json once they closed")
        XCTAssertTrue(file.contains(trains), "\(p): P's open job is still listed")
    }
}

// MARK: - Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 3): a machine job asked in a private turn

extension HandsCoordinatorHostTests {
    /// A wearer turn in the conversation's own log (RECENT CONVERSATION's RecentTurnLog, which the coordinator reads),
    /// and the do_task its response made; returns the job id once the create answered.
    private func privacyTurn(_ h: Harness, _ text: String, item: String, response: String) {
        h.conversation.recentTurnBegan(item)
        h.conversation.recentResponseCreated(response)
        h.history.append(.you, text, addressed: true)
        h.conversation.recentNoteWearer(text, itemId: item)
    }

    private func privacyJob(_ h: Harness, _ request: String, id: String, response: String) async -> String? {
        let args = #"{"request":"\#(request)","label":"Synthetic job","understood":"synthetic job","kind":"prices"}"#
        let call = h.call("do_task", args, id: id, response: response)
        h.conversation.recentNoteAsks([call])
        h.tools.handleCompleted([call], responseHadAudio: true)
        _ = await h.waitFor { h.hands.jobId(forBoardItem: id) != nil }
        return h.hands.jobId(forBoardItem: id)
    }

    /// The job memo knew only off the record: a job asked in a private turn was stored as an ordinary one. Now a do_task
    /// in a private turn ("Privately, ask the machine to …") is remembered private, and so is one whose turn a later
    /// "Keep that private." means (the coordinator is told when its turn becomes private); a clear turn's job is not,
    /// and stays clear after a request that means another turn. Counts only (`hands_job_private {jobs}`).
    func testAJobAskedInAPrivateTurnIsRememberedPrivate() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        privacyTurn(h, "Privately, ask the machine to find the Harbour Road clinic's Sunday hours.", item: "i1", response: "r1")
        let quietJob = await privacyJob(h, "find the Harbour Road clinic Sunday hours", id: "call_job_1", response: "r1")
        let quiet = try XCTUnwrap(quietJob)
        XCTAssertEqual(h.store.snapshot.memos[quiet]?.isPrivate, true, "asked in a private turn")
        privacyTurn(h, "Ask the machine to find the cheapest direct flight to Warsaw on the 2nd.", item: "i2", response: "r2")
        let plainJob = await privacyJob(h, "find the cheapest direct flight to Warsaw on the 2nd", id: "call_job_2",
                                        response: "r2")
        let plain = try XCTUnwrap(plainJob)
        XCTAssertEqual(h.store.snapshot.memos[plain]?.isPrivate, false, "a clear turn's job")
        privacyTurn(h, "Keep that private.", item: "i3", response: "r3")
        XCTAssertEqual(h.store.snapshot.memos[plain]?.isPrivate, true, "the request means the turn whose job it was")
        privacyTurn(h, "Ask the machine to check when the Brannock Street bakery opens.", item: "i4", response: "r4")
        let laterJob = await privacyJob(h, "check when the Brannock Street bakery opens", id: "call_job_3", response: "r4")
        let later = try XCTUnwrap(laterJob)
        XCTAssertEqual(h.store.snapshot.memos[later]?.isPrivate, false, "a later clear turn's job")
        XCTAssertEqual(h.store.snapshot.memos[quiet]?.isPrivate, true)
        XCTAssertEqual(h.store.snapshot.memos[plain]?.isPrivate, true, "and it stays private")
        XCTAssertEqual(h.records("hands_job_private").map(\.data), [["jobs": .int(1)]], "the request's job, once")
    }

    /// At the next conversation's start an open private job, and a private result that closed within the window and
    /// was never given, are re-seeded: their Tasks lines put the job's request words into the model's context, and the
    /// result (re-seeded, or landing now) went into the new conversation's journal in clear, as `hands_<jobId>` with the
    /// request as its query. A private job is treated as an off-the-record one for that journal, and its Tasks line
    /// holds no word of it ("(private)"). A plain job's line is as before. Quality 25 Oct r3 final merge, with main's
    /// a5d9c20 and f10dd10 (design S9, crit C11): no re-seeded result is journaled in the conversation that re-seeds it,
    /// plain or private, nor one that closes there of a job asked in another; a job asked and finished in this
    /// conversation still is (the positive control that keeps the absences meaningful).
    func testAPrivateJobsWordsAndResultStayOutOfTheNextConversation() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let journalDir = h.dir.appendingPathComponent("journal")
        try FileManager.default.createDirectory(at: journalDir, withIntermediateDirectories: true)
        let journal = ConversationJournal(directory: journalDir)
        journal.enabled = true
        h.history.journal = journal
        h.tools.journal = journal
        func earlier(_ n: Int, label: String, result: (hero: String, says: String)?, isPrivate: Bool) -> String {
            let jobId = String(format: "j_%016x", 0xc000 + n)
            var job = HandsJob(jobId: jobId, no: n, state: .running, kind: .lookup, label: label, understood: "",
                               createdAt: Date().addingTimeInterval(-600), startedAt: Date().addingTimeInterval(-590),
                               limits: HandsKindLimits.of(.lookup).limits)
            job.request = "Synthetic machine request number \(n)"
            h.hands.handle(h.store.apply(.created(job)))
            var memo = HandsJobMemo(offRecord: false)
            memo.isPrivate = isPrivate
            h.store.setMemo(memo, for: jobId)
            if let result {
                h.event(jobId, .result(HandsResult(hero: result.hero, label: result.says, rows: [], summary: "Synthetic summary.",
                                                   sources: [], checkedAt: Date(), confidence: .checked, isPrivate: false,
                                                   stoppedAt: nil)))
            }
            return jobId
        }
        let quiet = earlier(1, label: "Clinic hours", result: ("10:00", "Harbour Road walk-in clinic"), isPrivate: true)
        let plain = earlier(2, label: "Flights WAW", result: ("£84", "Ryanair 07:10 STN"), isPrivate: false)
        let open = earlier(3, label: "Ring sizes", result: nil, isPrivate: true)
        XCTAssertEqual(h.store.state.jobs[quiet]?.state, .done)
        await h.startConversation(lensUp: false)
        h.conversation.resetMemoryConversation()
        let current = try XCTUnwrap(h.history.currentId)
        let ids = [quiet, plain, open].map { HandsCoordinator.seedPrefix + $0 }
        let seeded = await h.waitFor { ids.allSatisfy { h.boardItem($0) != nil } }
        XCTAssertTrue(seeded, "all three re-seeded: \(h.tools.board.items.map(\.id))")
        let line = { (id: String) -> String in h.boardItem(id).flatMap { TaskLines.line($0, now: h.tools.now) } ?? "" }
        for (id, n) in [(ids[0], 1), (ids[2], 3)] {
            XCTAssertFalse(line(id).contains("number \(n)"), "a private job's Tasks line: \(line(id))")
            XCTAssertTrue(line(id).contains("\"(private)\""), line(id))
        }
        XCTAssertTrue(line(ids[1]).contains("Synthetic machine request number 2"), "a plain job's line: \(line(ids[1]))")
        // The open private job's result lands in this conversation.
        h.event(open, .result(HandsResult(hero: "Size L", label: "Halloway ring sizes", rows: [], summary: "Synthetic summary.",
                                          sources: [], checkedAt: Date(), confidence: .checked, isPrivate: false,
                                          stoppedAt: nil)))
        XCTAssertEqual(h.store.state.jobs[open]?.state, .done, "setup: the open job closed")
        // A job asked and finished in this conversation: its result is journaled here.
        let own = try await h.newJob("find the cheapest Eurostar to Paris on Friday", label: "Eurostar PAR",
                                     id: "call_job_own")
        h.event(own, .result(HandsResult(hero: "£42", label: "Eurostar 08:01 STP", rows: [], summary: "Synthetic summary.",
                                         sources: [], checkedAt: Date(), confidence: .checked, isPrivate: false,
                                         stoppedAt: nil)))
        h.endConversation()
        var text = ""
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            journal.store.drain()
            text = HandsRouterHostTests.journalText(journalDir, current)
            if text.contains("Eurostar 08:01") { break }
            await h.settle(0.05)
        }
        XCTAssertTrue(text.contains("Eurostar 08:01"), "a result of this conversation is journaled here")
        for word in ["Harbour Road walk-in clinic", "Halloway ring sizes", "Size L", "Synthetic machine request number 1",
                     "Synthetic machine request number 3", ids[0], ids[2]] {
            XCTAssertFalse(text.contains(word), "\(word) in the journal")
        }
        // The plain job's re-seeded result is not journaled here either (main's a5d9c20: never in the conversation that
        // re-seeds it), its words and its id.
        for word in ["Ryanair", "£84", "Synthetic machine request number 2", ids[1]] {
            XCTAssertFalse(text.contains(word), "\(word) in the journal")
        }
    }

    /// Quality 25 Oct r3 final merge: the board keeps a running job, and a result not opened yet, at a conversation's end
    /// (TaskBoard.keptAtReset), so the next conversation's re-seed never touches it and its Tasks line there kept the
    /// request's words: a private turn's ask still reached the later conversation's context. Its line there now reads
    /// "(private)", as a re-seeded one does: the Tasks lines read the coordinator's private jobs as they read its
    /// off-the-record ones (main's ToolRouter.pendingLine). In its own conversation, and for a plain job, the line is as
    /// before.
    func testAPrivateJobTheResetKeepsShowsNoneOfItsWordsInTheNextConversation() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        privacyTurn(h, "Privately, ask the machine to find the Harbour Road clinic's Sunday hours.", item: "i1", response: "r1")
        let quietJob = await privacyJob(h, "find the Harbour Road clinic Sunday hours", id: "call_job_1", response: "r1")
        let quiet = try XCTUnwrap(quietJob)
        XCTAssertEqual(h.store.snapshot.memos[quiet]?.isPrivate, true, "setup: remembered private")
        privacyTurn(h, "Ask the machine to find the cheapest direct flight to Warsaw on the 2nd.", item: "i2", response: "r2")
        let plainJob = await privacyJob(h, "find the cheapest direct flight to Warsaw on the 2nd", id: "call_job_2",
                                        response: "r2")
        _ = try XCTUnwrap(plainJob)
        XCTAssertTrue(h.tasksLines.contains("Task 1 machine job \"find the Harbour Road clinic Sunday hours\""),
                      "its own conversation: \(h.tasksLines)")
        h.endConversation()
        h.tools.cancelAll()   // teardownConversation's reset: the board keeps both running jobs
        XCTAssertEqual(h.boardItem("call_job_1")?.query, "find the Harbour Road clinic Sunday hours", "setup: kept")
        await h.startConversation(lensUp: false)
        h.conversation.resetMemoryConversation()
        _ = await h.waitFor(0.5) { false }
        XCTAssertNil(h.boardItem(HandsCoordinator.seedPrefix + quiet), "setup: never re-seeded")
        let lines = h.tasksLines
        XCTAssertFalse(lines.contains("Harbour Road"), "the next conversation's Tasks lines: \(lines)")
        XCTAssertTrue(lines.contains("Task 1 machine job \"\(HandsCoordinator.privateQuery)\""), lines)
        XCTAssertTrue(lines.contains("Task 2 machine job \"find the cheapest direct flight to Warsaw on the 2nd\""),
                      "a plain job's line: \(lines)")
    }
}

// MARK: - Quality 25 Oct r3 final fix-up: a private turn's machine job's History cards are private in the journal

extension HandsCoordinatorHostTests {
    /// A wearer turn as the controller tells it: the journal's wearer line (ConversationController+Events), then the
    /// conversation's own log (`privacyTurn`).
    private func journaledTurn(_ h: Harness, _ journal: ConversationJournal, _ text: String, item: String,
                               response: String) {
        journal.wearer(text, item: item, current: true, turnAddressed: true, answered: true, sideTalk: false, memo: false)
        privacyTurn(h, text, item: item, response: response)
    }

    private func failedOnBoard(_ h: Harness, _ boardId: String) -> Bool {
        if case .failed? = h.boardItem(boardId)?.state { return true }
        return false
    }

    private static func found(_ hero: String, _ label: String) -> HandsResult {
        HandsResult(hero: hero, label: label, rows: [], summary: "Synthetic summary.", sources: [], checkedAt: Date(),
                    confidence: .checked, isPrivate: false, stoppedAt: nil)
    }

    /// The reply the phone asked for to give a job's news: its response, created and done (the router's DeliveryBook
    /// pairs it with the oldest create it sent). Returns the calls it delivers, read while it runs.
    @discardableResult
    private func answerDelivery(_ h: Harness, _ responseId: String, saying text: String? = nil) -> [String]? {
        h.send(.responseCreated(responseId: responseId))
        let delivers = h.tools.deliveries.byResponse[responseId]?.map(\.callId)
        if let text {
            h.send(.outputTranscriptDelta(responseId: responseId, delta: text))
            h.send(.outputTranscriptDone(responseId: responseId, transcript: text))
        }
        h.send(.responseDone(responseId: responseId, status: "completed", functionCalls: []))
        return delivers
    }

    /// Jobs asked in a private turn ("Keep that private." after each ask), in their own conversation: their History cards
    /// went into the journal in clear. The journal makes a card private when it names a private result's words
    /// (`JournalPrivateResult.delivers`), but a machine card names the job too ("Machine: <label> → <hero> · <label>"), so
    /// a result's card missed that rule, and a failure's card has no result to match. The coordinator now says so with
    /// the card: the journal keeps it private, History keeps it as it is. A clear turn's job's card stays clear.
    func testAPrivateTurnsJobsHistoryCardsArePrivateInTheJournal() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (journal, journalDir) = try wireJournal(h)
        await h.startConversation(lensUp: false)
        let a = try XCTUnwrap(h.history.currentId)
        journaledTurn(h, journal, "Ask the machine to find the Example Dental Practice's Saturday slots.", item: "i1",
                      response: "r1")
        let dentalMade = await privacyJob(h, "find the Example Dental Practice Saturday slots", id: "call_job_1",
                                          response: "r1")
        let dental = try XCTUnwrap(dentalMade)
        journaledTurn(h, journal, "Keep that private.", item: "i2", response: "r2")
        journaledTurn(h, journal, "Ask the machine to check the Example Pharmacy's Sunday opening.", item: "i3",
                      response: "r3")
        let pharmacyMade = await privacyJob(h, "check the Example Pharmacy Sunday opening", id: "call_job_2",
                                            response: "r3")
        let pharmacy = try XCTUnwrap(pharmacyMade)
        journaledTurn(h, journal, "Keep that private.", item: "i4", response: "r4")
        journaledTurn(h, journal, "Ask the machine to find the Example Garage's MOT slots.", item: "i5", response: "r5")
        let garageMade = await privacyJob(h, "find the Example Garage MOT slots", id: "call_job_3", response: "r5")
        let garage = try XCTUnwrap(garageMade)
        XCTAssertEqual([dental, pharmacy, garage].map { h.store.snapshot.memos[$0]?.isPrivate }, [true, true, false],
                       "setup: two private turns' jobs and a clear one")
        // Each job's news in turn: its delivery's reply runs, so the next one can go.
        let news: [(String, HandsUpPayload)] = [
            (dental, .result(Self.found("Thu 6pm", "Example Dental evening slot"))),
            (pharmacy, .failed(HandsJobError(code: "machine_offline", text: "Synthetic pharmacy was not reachable"))),
            (garage, .result(Self.found("£35", "Example Garage Tue 09:40"))),
        ]
        for (n, (job, payload)) in news.enumerated() {
            let told = h.asked(HandsReason.result)
            h.event(job, payload)
            let asked = await h.waitFor(4) { h.asked(HandsReason.result) > told }
            XCTAssertTrue(asked, "setup: news \(n) is told: \(h.createReasons)")
            answerDelivery(h, "r_news_\(n)")
        }
        let shown = h.historyCards.map(\.summary)
        XCTAssertEqual(shown.count, 3, "setup: History keeps the three cards: \(shown)")
        XCTAssertTrue(shown.contains { $0.contains("Example Dental evening slot") }, "History keeps them as they are")
        h.endConversation()
        let text = await journalText(journal, journalDir, a) { $0.contains("Example Garage Tue") }
        let cards = HandsRouterHostTests.journalRecords(journalDir, a).filter { $0["t"] == "card" }
        XCTAssertEqual(cards.count, 3, "setup: the three cards are journaled: \(cards)")
        XCTAssertEqual(cards.filter { $0["private"] == .bool(true) }.count, 2, "the private turns' jobs' cards: \(cards)")
        XCTAssertTrue(cards.contains { $0["summary"]?.stringValue?.contains("Example Garage Tue 09:40") == true },
                      "a clear turn's job's card stays clear: \(cards)")
        for words in ["Example Dental", "Thu 6pm", "Example Pharmacy"] {
            XCTAssertFalse(text.contains(words), "\(words) in the journal")
        }
    }
}

// MARK: - Quality 25 Oct r3 final fix-up (the final skeptic's nit): a private turn's late result is marked private itself

extension HandsCoordinatorHostTests {
    /// A private turn's job whose result lands after its conversation ended goes into that conversation's archive, right
    /// behind its ask, and it counted as private only by that place (the archive reads a line by its turn). With no ask
    /// line kept (its aside never archived: the archive was not open then, or the ask was still held when the call
    /// ended), the line went at the end of the transcript, into whatever turn came last, unmarked, so it read as clear
    /// there. It is now marked private itself, as a private result's is. A plain job's late result is as before.
    func testAPrivateTurnsLateResultIsMarkedPrivateWithNoAskLineKept() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        let a = try XCTUnwrap(h.history.currentId)
        let started = try XCTUnwrap(h.history.current?.startedAt)
        let privately = "Privately, ask the machine to find the Example Clinic's Sunday hours."
        privacyTurn(h, privately, item: "i1", response: "r1")
        let quietMade = await privacyJob(h, "find the Example Clinic Sunday hours", id: "call_job_1", response: "r1")
        let quiet = try XCTUnwrap(quietMade)
        XCTAssertEqual(h.store.snapshot.memos[quiet]?.isPrivate, true, "setup: asked in a private turn")
        let plainly = "Ask the machine to find the Example Garage's MOT slots."
        privacyTurn(h, plainly, item: "i2", response: "r2")
        let plainMade = await privacyJob(h, "find the Example Garage MOT slots", id: "call_job_2", response: "r2")
        let plain = try XCTUnwrap(plainMade)
        // The archive opens only now: neither ask's aside was archived, so no ask line is kept. A's transcript holds the
        // two turns, the clear one last.
        let (archive, learner) = wireArchive(h, keys: HostKeys())
        for text in [privately, plainly] {
            learner.lineAppended(conversation: a, startedAt: started,
                                 line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: text, at: Date()), addressed: true)
        }
        XCTAssertEqual(archive.transcript(a)?.lines.map { $0.isPrivate == true }, [true, false],
                       "setup: the private turn, then the clear one")
        XCTAssertNil(h.conversation.handsAskLineId(callId: "call_job_1"), "setup: no ask line kept")
        h.endConversation()
        archive.end(a, at: Date())
        h.event(quiet, .result(Self.found("Walk-ins", "Example Clinic walk-in")))
        h.event(plain, .result(Self.found("£35", "Example Garage Tue 09:40")))
        let late = await h.waitWithoutTicks {
            (archive.transcript(a)?.lines.filter { $0.aside == "result" }.count ?? 0) >= 2
        }
        let lines = archive.transcript(a)?.lines ?? []
        let shape = lines.map { "\($0.aside ?? "line"):\($0.isPrivate.map(String.init) ?? "nil")" }
        XCTAssertTrue(late, "setup: both late results are archived: \(shape)")
        XCTAssertEqual(lines.last?.aside, "result", "setup: at the end of the transcript: \(shape)")
        XCTAssertEqual(lines.last { $0.text.contains("Example Clinic walk-in") }?.isPrivate, true,
                       "the private turn's late result: \(shape)")
        XCTAssertNotNil(lines.last { $0.text.contains("Example Garage") }, "setup: \(shape)")
        XCTAssertNotEqual(lines.last { $0.text.contains("Example Garage") }?.isPrivate, true, "a plain job's late result")
    }
}

// MARK: - Quality 25 Oct r3 final fix-up (the final skeptic's should-fix 1): a job made again of a private turn's job

extension HandsCoordinatorHostTests {
    /// The job made again (Try again, Run again) since `before`: its board line and its server job, once its create
    /// answered.
    private func madeAgain(_ h: Harness, after before: Set<String>) async -> (line: String, job: String)? {
        _ = await h.waitWithoutTicks(3) {
            h.tools.board.items.contains { !before.contains($0.id) && h.hands.jobId(forBoardItem: $0.id) != nil }
        }
        guard let line = h.tools.board.items.first(where: { !before.contains($0.id) })?.id,
              let job = h.hands.jobId(forBoardItem: line) else { return nil }
        return (line, job)
    }

    /// The final skeptic's S3a: a Try again of a private turn's failed job ("Keep that private." after the ask), in that
    /// same conversation. The job made again is private (8e65342), but its board line ("retry_<id>") is no call of the
    /// private turn, so neither the journal nor RECENT CONVERSATION's log took it as private: its result record went into
    /// the journal in clear (his request as its query, the result as its answer), and the reply that delivered it, made
    /// in a clear turn, was a clear line in the log (and so in the archive). A private job's line is now a private call
    /// in its own conversation's log and journal, as the original's do_task is: those records come out private. The
    /// clear turn's own lines stay clear.
    func testATryAgainOfAPrivateTurnsJobIsPrivateInThatConversationAsItsOriginalIs() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (journal, journalDir) = try wireJournal(h)
        await h.startConversation(lensUp: false)
        let a = try XCTUnwrap(h.history.currentId)
        journaledTurn(h, journal, "Ask the machine to find the Example Physio clinic's evening slots.", item: "i1",
                      response: "r1")
        let made = await privacyJob(h, "find the Example Physio clinic evening slots", id: "call_job_1", response: "r1")
        let job = try XCTUnwrap(made)
        journaledTurn(h, journal, "Keep that private.", item: "i2", response: "r2")
        XCTAssertEqual(h.store.snapshot.memos[job]?.isPrivate, true, "setup: its turn made private")
        let told = h.asked(HandsReason.result)
        h.event(job, .failed(HandsJobError(code: "machine_offline", text: "Synthetic site was not reachable")))
        let failureTold = await h.waitFor(4) { self.failedOnBoard(h, "call_job_1") && h.asked(HandsReason.result) > told }
        XCTAssertTrue(failureTold, "setup: its failure is told: \(h.createReasons)")
        XCTAssertEqual(answerDelivery(h, "r_f"), ["call_job_1"], "setup: the reply that tells its failure")
        let before = Set(h.tools.board.items.map(\.id))
        XCTAssertTrue(h.hands.retryJob(boardId: "call_job_1"), "Try again")
        let again = await madeAgain(h, after: before)
        let (line, retried) = try XCTUnwrap(again, "the job made again")
        XCTAssertEqual(h.store.snapshot.memos[retried]?.isPrivate, true, "setup: the job made again is private")
        XCTAssertTrue(h.tasksLines.contains("find the Example Physio clinic evening slots"),
                      "its own conversation keeps its words: \(h.tasksLines)")
        // A clear turn, then its result: the reply that delivers it is made in the clear turn.
        journaledTurn(h, journal, "What's the weather in Harrogate this weekend?", item: "i3", response: "r3")
        let given = h.asked(HandsReason.result)
        h.event(retried, .result(Self.found("Thu 6pm", "Example Physio evening slot")))
        let asked = await h.waitFor(4) { h.asked(HandsReason.result) > given }
        XCTAssertTrue(asked, "setup: its delivery asks for a reply: \(h.createReasons)")
        let answer = "The Example Physio clinic has an evening slot on Thursday at 6pm."
        XCTAssertEqual(answerDelivery(h, "r_d", saying: answer), [line], "setup: the reply that gives its result")
        XCTAssertTrue(h.historyCards.contains { $0.summary.contains("Example Physio") },
                      "setup: its History card, in its own conversation: \(h.historyCards.map(\.summary))")
        // RECENT CONVERSATION's log: the delivery's line is private, as a private ask's delivery is; the clear turn's is not.
        let entries = h.conversation.recentContext.log.entries
        let reply = entries.first { $0.kind == .aster && $0.text.contains("Example Physio") }
        XCTAssertNotNil(reply, "setup: the reply is logged: \(entries.map(\.text))")
        XCTAssertEqual(reply?.isPrivate, true, "the reply that delivers its result, in the log")
        XCTAssertEqual(entries.first { $0.kind == .wearer && $0.text.contains("Harrogate") }?.isPrivate, false,
                       "the clear turn stays clear")
        h.endConversation()
        // The journal: its result record is private, as the original's records are; the clear turn is in clear.
        let text = await journalText(journal, journalDir, a) { $0.contains(line) && $0.contains("Harrogate") }
        let records = HandsRouterHostTests.journalRecords(journalDir, a)
        let result = records.first { $0["t"] == "result" && $0["call"]?.stringValue == line }
        XCTAssertNotNil(result, "setup: its result record: \(journalResultCalls(journalDir, a))")
        XCTAssertEqual(result?["private"], .bool(true), "its result record")
        XCTAssertGreaterThanOrEqual(records.filter { $0["t"] == "card" }.count, 2,
                                    "setup: the History cards of its failure and of its result are journaled")
        for words in ["Example Physio", "Thu 6pm"] {
            XCTAssertFalse(text.contains(words), "\(words) in the journal")
        }
        XCTAssertTrue(text.contains("Harrogate"), "the clear turn is journaled in clear")
    }

    /// The final skeptic's S3b: a Run again from the phone, during a later conversation B, of a private turn's job that
    /// failed in A. The job made again was B's by its History record: B's Tasks lines put his private request into the
    /// model's context, and its result went into B's journal in clear (his request as its query) and its History card
    /// into B. A job made again of a private turn's job now belongs to that turn's conversation, as its original does:
    /// B's Tasks line reads "(private)", and B's journal and History get nothing of it. A plain job's Run again in B is
    /// B's, as before (main's rule: journaled in the conversation it was made in).
    func testARunAgainInALaterConversationGivesItNoneOfAPrivateTurnsJob() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (journal, journalDir) = try wireJournal(h)
        await h.startConversation(lensUp: false)                     // A
        privacyTurn(h, "Privately, ask the machine to find the Example Clinic's Sunday hours.", item: "i1", response: "r1")
        let quietMade = await privacyJob(h, "find the Example Clinic Sunday hours", id: "call_job_1", response: "r1")
        let quiet = try XCTUnwrap(quietMade)
        XCTAssertEqual(h.store.snapshot.memos[quiet]?.isPrivate, true, "setup: asked in a private turn")
        privacyTurn(h, "Ask the machine to find the Example Garage's MOT slots.", item: "i2", response: "r2")
        let plainMade = await privacyJob(h, "find the Example Garage MOT slots", id: "call_job_2", response: "r2")
        let plain = try XCTUnwrap(plainMade)
        XCTAssertEqual(h.store.snapshot.memos[plain]?.isPrivate, false, "setup: a clear turn's job")
        h.event(quiet, .failed(HandsJobError(code: "machine_offline", text: "Synthetic clinic was not reachable")))
        h.event(plain, .failed(HandsJobError(code: "machine_offline", text: "Synthetic garage was not reachable")))
        _ = await h.waitFor(2) { self.failedOnBoard(h, "call_job_1") && self.failedOnBoard(h, "call_job_2") }
        h.endConversation()
        h.tools.applyTask(.reset)
        await h.startConversation(lensUp: false)                     // B
        h.conversation.resetMemoryConversation()
        let b = try XCTUnwrap(h.history.currentId)
        var before = Set(h.tools.board.items.map(\.id))
        XCTAssertTrue(h.hands.runAgain(jobId: quiet), "Run again from the phone during B")
        let quietAgainMade = await madeAgain(h, after: before)
        let (quietLine, quietAgain) = try XCTUnwrap(quietAgainMade, "the private job made again")
        before = Set(h.tools.board.items.map(\.id))
        XCTAssertTrue(h.hands.runAgain(jobId: plain), "Run again from the phone during B")
        let plainAgainMade = await madeAgain(h, after: before)
        let (plainLine, plainAgain) = try XCTUnwrap(plainAgainMade, "the plain job made again")
        XCTAssertEqual(h.store.snapshot.memos[quietAgain]?.isPrivate, true, "setup: the job made again is private")
        let lines = h.tasksLines
        XCTAssertFalse(lines.contains("Example Clinic"), "B's Tasks lines: \(lines)")
        XCTAssertTrue(lines.contains("machine job \"\(HandsCoordinator.privateQuery)\""), lines)
        XCTAssertTrue(lines.contains("find the Example Garage MOT slots"), "a plain job's Run again keeps its words: \(lines)")
        let given = h.asked(HandsReason.result)
        h.event(quietAgain, .result(Self.found("Walk-ins", "Example Clinic walk-in")))
        h.event(plainAgain, .result(Self.found("£35", "Example Garage Tue 09:40")))
        let both = await h.waitFor(6) { h.asked(HandsReason.result) >= given + 2 }
        XCTAssertTrue(both, "setup: both are given in B: \(h.createReasons)")
        let cards = h.historyCards.map(\.summary)
        XCTAssertFalse(cards.contains { $0.contains("Example Clinic") }, "B's History: \(cards)")
        XCTAssertTrue(cards.contains { $0.contains("Example Garage") }, "a plain job's Run again is B's: \(cards)")
        h.endConversation()
        let text = await journalText(journal, journalDir, b) { $0.contains(plainLine) }
        let results = journalResultCalls(journalDir, b)
        XCTAssertTrue(results.contains(plainLine), "a plain job's Run again is journaled in B: \(results)")
        XCTAssertFalse(results.contains(quietLine), "the private job's Run again journaled in B: \(results)")
        for words in ["Example Clinic", "Sunday hours", "Walk-ins"] {
            XCTAssertFalse(text.contains(words), "\(words) in B's journal")
        }
    }

    /// He asks, the job fails, he taps Try again (and again), and only then says "Keep that private.": the request
    /// marked the turn's own job (its do_task is the turn's call) and none of the jobs made again of it, which stayed
    /// clear: the last one's result went into the journal in clear, and a later conversation's Tasks lines would take
    /// his words. A job made again is now marked with the job it was made of, however many times over, and its line is
    /// a private call of its conversation from then on.
    func testAJobMadeAgainBeforeItsTurnWasMadePrivateIsPrivateToo() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (journal, journalDir) = try wireJournal(h)
        await h.startConversation(lensUp: false)
        let a = try XCTUnwrap(h.history.currentId)
        journaledTurn(h, journal, "Ask the machine to find the Example Lido's Sunday opening times.", item: "i1",
                      response: "r1")
        let made = await privacyJob(h, "find the Example Lido Sunday opening times", id: "call_job_1", response: "r1")
        let lido = try XCTUnwrap(made)
        h.event(lido, .failed(HandsJobError(code: "machine_offline", text: "Synthetic lido was not reachable")))
        _ = await h.waitFor(2) { self.failedOnBoard(h, "call_job_1") }
        var before = Set(h.tools.board.items.map(\.id))
        XCTAssertTrue(h.hands.retryJob(boardId: "call_job_1"), "Try again")
        let firstAgain = await madeAgain(h, after: before)
        let (line1, again1) = try XCTUnwrap(firstAgain, "the job made again")
        h.event(again1, .failed(HandsJobError(code: "machine_offline", text: "Synthetic lido was not reachable")))
        _ = await h.waitFor(2) { self.failedOnBoard(h, line1) }
        before = Set(h.tools.board.items.map(\.id))
        XCTAssertTrue(h.hands.retryJob(boardId: line1), "Try again, of the job made again")
        let secondAgain = await madeAgain(h, after: before)
        let (line2, again2) = try XCTUnwrap(secondAgain, "the job made again of that")
        XCTAssertEqual(h.store.snapshot.memos[again2]?.isPrivate, false, "setup: a clear turn's job")
        XCTAssertFalse(h.conversation.handsCallIsPrivate(line2), "setup")
        journaledTurn(h, journal, "Keep that private.", item: "i2", response: "r2")
        XCTAssertEqual(h.store.snapshot.memos[lido]?.isPrivate, true, "setup: the request marks the turn's own job")
        XCTAssertEqual(h.store.snapshot.memos[again1]?.isPrivate, true, "and the job made again of it")
        XCTAssertEqual(h.store.snapshot.memos[again2]?.isPrivate, true, "and the one made again of that")
        XCTAssertTrue(h.conversation.handsCallIsPrivate(line2), "a private ask of this conversation's log")
        h.event(again2, .result(Self.found("Opens 8am", "Example Lido opens Sunday")))
        _ = await h.waitFor(2) { h.boardItem(line2)?.state == .done }
        h.endConversation()
        let text = await journalText(journal, journalDir, a) { $0.contains(line2) }
        let result = HandsRouterHostTests.journalRecords(journalDir, a)
            .first { $0["t"] == "result" && $0["call"]?.stringValue == line2 }
        XCTAssertNotNil(result, "setup: its result record: \(journalResultCalls(journalDir, a))")
        XCTAssertEqual(result?["private"], .bool(true), "its result record")
        for words in ["Example Lido", "Opens 8am"] {
            XCTAssertFalse(text.contains(words), "\(words) in the journal")
        }
    }
}

// MARK: - Responsive round, fast-reply (27 Oct): the machine reaches what the model reads only while it can take jobs

extension HandsCoordinatorHostTests {
    /// The context block the conversation sends now (a system item here: this harness has no server instructions).
    private func contextSent(_ h: Harness) -> String {
        h.conversation.lastContextKey = nil
        h.conversation.sendContextNow()
        for event in (h.conversation.realtime.debugSentEventsForTests ?? []).reversed() {
            if case .systemText(let text) = event, text.hasPrefix("## Context") { return text }
        }
        return ""
    }

    /// 27 Oct: replies started later than before. Nothing about the machine rides in what the
    /// model reads while it cannot take jobs: with the switch off, or no machine paired, the context has no machine line
    /// and the next call asks the server for no machine block (`hands` stays off, so the session has no # Machine and no
    /// do_task); with the switch on, the lane up and a machine paired, both are there. A pin: this held before.
    func testTheMachineReachesTheModelOnlyWhileItCanTakeJobs() async {
        for (flag, paired) in [(false, true), (true, false)] {
            let h = Harness(flagHands: flag, paired: paired, laneUnpaired: !paired)
            await h.startConversation(lensUp: false)
            if flag { _ = await h.waitFor { h.lane.statusCalls >= 1 } }   // the lane answered: no machine
            await h.settle(0.4)
            XCTAssertTrue(contextSent(h).hasPrefix("## Context"), "setup: the context went")
            XCTAssertFalse(contextSent(h).contains("Machine:"), "switch \(flag), paired \(paired): no machine line")
            XCTAssertFalse(h.hands.voiceCallWantsHands(tasks: true), "switch \(flag), paired \(paired): no machine block")
            h.cleanUp()
        }
        let h = Harness()
        defer { h.cleanUp() }
        await h.startConversation(lensUp: false)
        _ = await h.waitFor { h.pump.laneAvailable }
        XCTAssertTrue(contextSent(h).contains("Machine: online."), "the switch on, the lane up, a machine paired")
        XCTAssertTrue(h.hands.voiceCallWantsHands(tasks: true))
    }
}
