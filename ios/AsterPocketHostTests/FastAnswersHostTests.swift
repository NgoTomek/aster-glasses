// Wave 2 fast answers (docs/wave2/fast-answers-design.md §11.2). FA1-4 (§5.5, §5.2 "Pacer", critique A1): AsterAPI's
// speculative quick searches, the X-Aster-Spec echo and the pacing for a server without spec admission (the live
// server allows one quick-route call per device per second, specs and real calls together), through the real AsterAPI
// with a counting URLProtocol stub (no network) and a hand-moved monotonic clock whose sleeps wait for the test, so no
// pacing wait really sleeps. Nothing sends a spec in the app yet (FA1-6). Also Patch M4's group-key refusal inside that
// retry loop. FA1-7: the fast lane's last-seen stamp that Developer › Fast answers shows. FA0-2 (§5.6, critique A14, D4
// and E): the input transcription's delta event, and one fast_turn per lookup turn on today's path through the REAL
// ConversationController, ToolRouter and LensController (its own harness on r2's R2Harness pattern; the realtime client
// records what the app sends, and the quick route is this stub), written at the answer's audio, by the controller's own
// ticker 30 s after the call (its Debug seam, debugTickForTests) or at the end of the conversation (end(cause:)), with
// today's lookup recorded as the flag-off baseline for FA1-5 and FA1-6. TF-1 (critique A8): tool-first lookups (no
// "Checking." before the call) through the same harness, whose earcon player now records what played: one thinking ack
// at about 1.2 s on a miss, and none once the result chime played or a create carrying a result went out since his end
// of speech; its follow-up: none while the answer is on its way before either is noted (its lens-first card still being
// sent, or the lookup call not yet run by the router), and an earlier lookup never takes a later turn's ack. FA1-5 (§5.4,
// critique A4, A5, C and E): the router's adoption of a speculative search through the REAL ToolRouter and LensController
// and the real AsterAPI on the stub, with a stand-in owner that hands back a canned SpecAdoptionHandle (the controller's
// seams come with FA1-6): an answer in hand used at once with no banner and no status line, a spec still running awaited
// (A4's one fallback to the model's query), cancelled together with its call ("cancel that" ending the unadopted specs
// even with nothing running), the time its sources were checked, no claim and no adoption for a call that begins no
// search (leave-now's answer, a repeat, the board's refusal), and FA0-2's recording of today's lookup with the switch
// off. FA1-6 (§5.3, critique A5, A13, B, C and E): the controller's glue end to end, through FA0-2's harness with
// Settings › Listening › Fast answers on: his transcript fires one spec and the model's call adopts it (running, or in
// hand), a claimed, late, memo-time, declined or (strict mode) unnamed line fires nothing, a skip is logged once per item,
// the renewal keeps the book while the router's cancelAll ends it, leave-now's shortcut runs before any adoption, the
// switch off is FA0-2's recording exactly, and TF-1's one earcon holds for an adopted spec. Its follow-ups (the FA1-6
// skeptic's review): Aster's own words heard back (the echo guard keeps the item as side talk) fire nothing; words that
// land with the mic closed fire nothing; the early fact image is asked for only for a high spec of a turn for Aster
// with lens images on (fast_image), seen through the image store's refusal of a reserved host, so nothing goes to the
// network; and turning the switch off ends the specs no call has adopted (fast_cancel off). Synthetic queries only.
// Nothing here ran on a phone, against a real server or on the glasses.

import XCTest
@testable import AsterPocket

/// A hand-moved monotonic clock for AsterAPI's pacer. A sleep records its wake time (the clock when it began plus its
/// seconds) and waits until the test moves the clock there.
final class FakeRouteClock: @unchecked Sendable {
    private struct Sleeper {
        let id: Int
        let until: Double
        let wake: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var time: Double
    private var sleepers: [Sleeper] = []
    private var cancelledIds: Set<Int> = []
    private var nextId = 0
    private var asked: [Double] = []

    init(_ start: Double) { time = start }

    var now: Double { lock.withLock { time } }
    /// The wake times of the sleeps still waiting, oldest first.
    var waiting: [Double] { lock.withLock { sleepers.map(\.until) } }
    /// Every sleep asked for so far, as its wake time.
    var sleeps: [Double] { lock.withLock { asked } }

    func sleep(_ seconds: Double) async throws {
        let id = lock.withLock { () -> Int in
            nextId += 1
            return nextId
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wake: CheckedContinuation<Void, Error>) in
                let cancelled = lock.withLock { () -> Bool in
                    asked.append(time + seconds)
                    if cancelledIds.contains(id) { return true }
                    sleepers.append(Sleeper(id: id, until: time + seconds, wake: wake))
                    return false
                }
                if cancelled { wake.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let wake = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                guard let index = sleepers.firstIndex(where: { $0.id == id }) else {
                    cancelledIds.insert(id)
                    return nil
                }
                return sleepers.remove(at: index).wake
            }
            wake?.resume(throwing: CancellationError())
        }
    }

    /// Moves the clock to `target` (never back) and wakes every sleep due by then.
    func advance(to target: Double) {
        let due = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            time = max(time, target)
            let now = time
            let ready = sleepers.filter { $0.until <= now + 1e-9 }
            sleepers.removeAll { $0.until <= now + 1e-9 }
            return ready.map(\.wake)
        }
        due.forEach { $0.resume() }
    }

    /// Moves the clock without waking anyone: something else happens at the very instant a sleep is due.
    func move(to target: Double) { lock.withLock { time = max(time, target) } }
}

/// The quick route as a script, in M4QuickDeliveryHostTests' `StubQuickURLProtocol` pattern (no network). It records
/// each request: its path, its X-Aster-Spec header, its X-Aster-* header names, its body and the fake clock's time when
/// it arrived. Replies come from the script in order (with none left, a 200); `.refuse` answers a status with an error
/// code; `.hold` answers only when the test calls `releaseHeld(with:)` (a 200 by default); `.okWith` is a 200 with the
/// test's own body (FA1-7); `.drop` loses the connection before any reply, a transport error (FA1-5). With `echo` on, a
/// request carrying X-Aster-Spec gets it back, as a server with spec admission does.
final class FastRouteStub: URLProtocol, @unchecked Sendable {
    enum Reply: Sendable {
        case ok
        case refuse(status: Int, code: String)
        case hold
        case okWith(Data)
        case drop
    }

    struct Seen: Sendable {
        let path: String
        /// X-Aster-Spec as sent; nil when the request had none.
        let spec: String?
        /// The request's X-Aster-* header names, lowercased and sorted.
        let asterHeaders: [String]
        let body: JSONValue?
        /// The fake clock when the request reached the server.
        let at: Double
    }

    /// One test's script and record (`reset(clock:echo:)` starts a new one).
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var replies: [Reply] = []
        private var record: [Seen] = []
        private var held: [FastRouteStub] = []
        private var echo = false
        private var clock: FakeRouteClock?

        func reset(clock: FakeRouteClock, echo: Bool) {
            lock.withLock {
                replies = []
                record = []
                held = []
                self.echo = echo
                self.clock = clock
            }
        }

        func queue(_ next: Reply...) { lock.withLock { replies += next } }
        var seen: [Seen] { lock.withLock { record } }
        var heldCount: Int { lock.withLock { held.count } }
        var echoes: Bool { lock.withLock { echo } }

        /// Answers every held request with `reply` (a 200 by default).
        func releaseHeld(with reply: Reply = .ok) {
            let waiting = lock.withLock { () -> [FastRouteStub] in
                defer { held = [] }
                return held
            }
            waiting.forEach { $0.answerLater(reply) }
        }

        fileprivate func arrived(_ stub: FastRouteStub, request: URLRequest) -> Reply {
            let names = (request.allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() }
                .filter { $0.hasPrefix("x-aster") }.sorted()
            let body = FastRouteStub.bodyData(of: request).flatMap { JSONValue.decode($0) }
            return lock.withLock {
                record.append(Seen(path: request.url?.path ?? "", spec: request.value(forHTTPHeaderField: "X-Aster-Spec"),
                                   asterHeaders: names, body: body, at: clock?.now ?? -1))
                let next = replies.isEmpty ? Reply.ok : replies.removeFirst()
                if case .hold = next { held.append(stub) }
                return next
            }
        }

        fileprivate func left(_ stub: FastRouteStub) { lock.withLock { held.removeAll { $0 === stub } } }
    }

    static let script = Script()
    static let okBody = Data("""
    {"answer":"A flat white is £3.95 at the bench café.","facts":["Flat white · £3.95"],
     "sources":[{"id":"s1","url":"https://example.com/menu","title":"Bench menu"}],
     "searched":true,"model":"stub","elapsedMs":900}
    """.utf8)

    private var clientLoop: CFRunLoop?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        clientLoop = CFRunLoopGetCurrent()
        let reply = Self.script.arrived(self, request: request)
        if case .hold = reply { return }
        answer(reply)
    }

    override func stopLoading() { Self.script.left(self) }

    /// A held request is answered on its loading thread's run loop, as URLProtocol expects.
    fileprivate func answerLater(_ reply: Reply) {
        guard let loop = clientLoop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { self.answer(reply) }
        CFRunLoopWakeUp(loop)
    }

    private func answer(_ reply: Reply) {
        guard let url = request.url else { return }
        if case .drop = reply {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        var status = 200
        var body = Self.okBody
        if case .refuse(let refusal, let code) = reply {
            status = refusal
            body = Data(#"{"error":{"code":"\#(code)","message":"Synthetic refusal."}}"#.utf8)
        }
        if case .okWith(let own) = reply { body = own }
        var headers = ["Content-Type": "application/json"]
        if Self.script.echoes, request.value(forHTTPHeaderField: "X-Aster-Spec") == "1" { headers["X-Aster-Spec"] = "1" }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// The request body (URLSession hands a protocol the body as a stream).
    static func bodyData(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private final class FastTurnTrack: CaptureTrackControl {
    var captureEnabled = false
    func setCaptureEnabled(_ enabled: Bool) { captureEnabled = enabled }
}

/// Records what played, in order (TF-1 counts the thinking ack and the result chime).
private final class FastTurnEarcons: EarconPlaying {
    private(set) var played: [Earcon] = []
    func play(_ earcon: Earcon) { played.append(earcon) }
    func playFaultClose() {}
    var acks: Int { played.filter { $0 == .ack }.count }
    var chimes: Int { played.filter { $0 == .result }.count }
    /// The thinking ack and the result chime, in the order they played.
    var lookupEarcons: [Earcon] { played.filter { $0 == .ack || $0 == .result } }
}

/// FA0-2: a live call through the REAL controller, router and lens controller, on r2's R2Harness pattern (that one is
/// private to its file). The realtime client records what the app sends (`debugSentEventsForTests`); the quick route is
/// `FastRouteStub` (no network), with a fresh script and its fake clock, which also stands in for AsterAPI's pacing clock
/// (no spec goes out on today's path, so nothing waits on it). Server events carry their real receive times.
/// FA1-6: `fastAnswers` turns Settings › Listening › Fast answers on, and `strict` Answer only when named, as the app's
/// settings pass them to the controller (both default off: today's harness).
@MainActor
private final class FastTurnHarness {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fast-turn-host-\(UUID().uuidString)")
    let log: ProbeLog
    let realtime = RealtimeClient()
    let tools: ToolRouter
    let lens: LensController
    /// The lens controller's stand-in display (sends accepted at once; TF-1 follow-up: a card's send can be held).
    let display: LensDisplay
    let conversation: ConversationController
    let clock = FakeRouteClock(1000)
    let earcons = FastTurnEarcons()

    init(fastAnswers: Bool = false, strict: Bool = false) {
        log = ProbeLog(directory: dir)
        FastRouteStub.script.reset(clock: clock, echo: false)
        let base = URL(string: "https://stub.aster.invalid/")!
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: base.absoluteString)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FastRouteStub.self]
        let clock = self.clock
        let api = AsterAPI(baseURL: base, testDevice: device, session: URLSession(configuration: config), log: log,
                           clock: { clock.now }, sleep: { try await clock.sleep($0) })
        display = LensDisplay()
        display.debugAcceptSendsForTests = true
        lens = LensController(display: display)
        tools = ToolRouter(api: api, log: log)
        conversation = ConversationController(realtime: realtime, audio: AudioRoute(), lens: LensDisplay(), tools: tools,
                                              speech: SpeechSource(), api: api, log: log)
        realtime.debugSentEventsForTests = []
        conversation.earcons = earcons
        conversation.micGate = MicGate(track: FastTurnTrack(), earcons: earcons)
        conversation.lensController = lens
        // A live call (the channel itself is the Debug recorder).
        conversation.phase = .live
        conversation.channelOpen = true
        if fastAnswers || strict {
            var settings = conversation.experience
            settings.fastAnswers = fastAnswers
            settings.strictMode = strict
            conversation.experience = settings
        }
    }

    /// The display up, as a started conversation has it, and the mic open by a deliberate Talk. `lensAvailable` false:
    /// the lens is left unavailable, so no card can go up.
    func start(lensAvailable: Bool = true) async {
        var v = VoiceLensSnapshot()
        v.voice = .listening
        lens.voiceChanged(v)
        try? await Task.sleep(nanoseconds: 150_000_000)
        if lensAvailable { lens.debugForceAvailableForTests() }
        conversation.gate.open(.userTalk)
        conversation.addressing.asterFinishedSpeaking(at: conversation.now)
        EarconMixer.shared.clearBargeIn()
    }

    func cleanUp() { try? FileManager.default.removeItem(at: dir) }

    func server(_ event: RealtimeServerEvent) {
        conversation.handle(update: .server(event, receivedMonoNs: ProbeClock.monoNs()))
    }

    /// One voiced mic level while the mic is open: the phone's own end of speech (A16) for the next speech_stopped.
    func voiced() {
        conversation.handle(update: .audioLevels(input: 0.5, output: 0))
    }

    var sent: [RealtimeClientEvent] { realtime.debugSentEventsForTests ?? [] }
    var creates: [RealtimeClientEvent] { sent.filter { $0.type == "response.create" } }

    func records(_ ev: String) -> [ProbeRecord] { log.tail(limit: 500).filter { $0.ev == ev } }

    /// The router's tick, its clock moved on (r2's test seam).
    func tick(advancing seconds: Double = 0.1) {
        tools.debugClockOffsetForTests += seconds
        tools.tick()
    }

    /// The 0.6 s speech grace after the wearer's end of speech has passed (the floor reads the controller's clock).
    func passSpeechGrace() {
        conversation.turnSpeechEndedAt = conversation.now - ResultFloor.speechGrace - 0.1
    }

    /// FA1-6: he says one wearer item and stops (its S), with one voiced level for the phone's own end of speech.
    func spoke(_ item: String) {
        server(.speechStarted(itemId: item, audioStartMs: nil))
        voiced()
        server(.speechStopped(itemId: item, audioEndMs: nil))
    }

    /// FA1-6: the server's transcript of the item.
    func heard(_ item: String, _ text: String) {
        server(.inputTranscriptCompleted(itemId: item, transcript: text))
    }

    /// FA1-6: the model's quick_search for `query` in its response (created already): "Checking." first when `preamble`,
    /// then its arguments done and the response done, when the router runs it.
    @discardableResult
    func modelAsks(_ callId: String, in responseId: String, query: String, preamble: Bool = true) -> RealtimeFunctionCall {
        if preamble { server(.outputTranscriptDelta(responseId: responseId, delta: "Checking.")) }
        let call = RealtimeFunctionCall(callId: callId, name: AsterTool.quickSearch.rawValue,
                                        arguments: #"{"query":"\#(query)","label":"Bench hours"}"#, itemId: nil,
                                        responseId: responseId)
        server(.functionCallArgumentsDone(call))
        server(.responseDone(responseId: responseId, status: "completed", functionCalls: [call]))
        return call
    }

    /// FA1-6: every fast_* row but fast_turn, in order.
    var specRows: [ProbeRecord] { log.tail(limit: 500).filter { $0.ev.hasPrefix("fast_") && $0.ev != "fast_turn" } }
}

/// FA1-5: the router's owner in the adoption tests, a stand-in for the controller, whose spec seams arrive with FA1-6.
/// It hands the router a canned adoption when asked, records the spec seams the router calls and what it sends, plays
/// and reports, and puts the router's cards and banners on a REAL LensController the way the controller does
/// (`presentRouterAppCard`, `setWork`, `endWork`, `updateSources`). The floor is free unless a test says otherwise.
@MainActor
private final class SpecRouterOwner: ToolRouterDelegate {
    let lens: LensController
    var flags = ToolRouterFlags()
    var floorFree = true
    /// What a quick_search call adopts when the router asks (nil: no spec matched).
    var adoption: SpecAdoptionHandle?
    /// Leave-now's phone answer by query (L9's shortcut at the top of startQuick answers that call itself); none by default.
    var leaveAnswers: [String: LeaveSearchAnswer] = [:]
    /// The spec seams the router called, in order: "claim <response id>", "adopt <call id> <response id> <query>" (what
    /// ties the call to his item and his words: the call's response and the model's query as the router searches it),
    /// "cancel_all <reason>". A missing response id is "none".
    private(set) var seams: [String] = []
    private(set) var sent: [RealtimeClientEvent] = []
    private(set) var statuses: [TaskStatusEvent] = []
    private(set) var work: [LensWorkSlot?] = []
    private(set) var played: [Earcon] = []
    /// Every card the router put up (a `.problem` card is a failure card).
    private(set) var cards: [LensContent] = []
    /// Every sources update, with the time the router passed (nil: today's call, which passes none).
    private(set) var sourceUpdates: [Date?] = []

    init(lens: LensController) { self.lens = lens }

    var creates: [RealtimeClientEvent] { sent.filter { $0.type == "response.create" } }
    var injected: [String] { sent.compactMap { if case .userText(let text) = $0 { return text }; return nil } }
    var problemCards: Int { cards.filter { if case .problem = $0 { return true }; return false }.count }
    func started(_ callId: String) -> Bool {
        statuses.contains { if case .started(let id, _, _, _) = $0 { return id == callId }; return false }
    }

    // The FA1-5 seams.
    func toolRouterSpecClaim(responseId: String?) { seams.append("claim " + (responseId ?? "none")) }
    func toolRouterSpecAdopt(callId: String, query: String, responseId: String?) -> SpecAdoptionHandle? {
        seams.append("adopt \(callId) \(responseId ?? "none") \(query)")
        return adoption
    }
    func toolRouterSpecCancelAll(reason: SpecCancelReason) { seams.append("cancel_all " + reason.rawValue) }
    func toolRouterSourcesUpdated(_ refs: [SearchSourceRef], links: [HistorySourceLink], checkedAt: Date) {
        sourceUpdates.append(checkedAt)
        lens.updateSources(refs, checkedAt: checkedAt)
    }
    func toolRouterSourcesUpdated(_ refs: [SearchSourceRef], links: [HistorySourceLink]) {
        sourceUpdates.append(nil)
        lens.updateSources(refs, checkedAt: Date())
    }
    func toolRouterLeaveAnswer(query: String) -> LeaveSearchAnswer? { leaveAnswers[query] }

    // Cards and banners: the real lens, as the controller sends them.
    func toolRouterPresentCard(_ args: ShowCardArgs, callId: String) async -> LensToolResult { .notSent(.lensOff) }
    func toolRouterPresentAppCard(_ content: LensContent, primary: LensAction, secondary: LensAction?) async -> LensToolResult {
        await present(content, primary: primary, secondary: secondary, replacingWork: nil, expectSpeech: false, visual: nil)
    }
    func toolRouterPresentAppCard(_ content: LensContent, primary: LensAction, secondary: LensAction?,
                                  visual: VisualKind?) async -> LensToolResult {
        await present(content, primary: primary, secondary: secondary, replacingWork: nil, expectSpeech: false, visual: visual)
    }
    func toolRouterPresentResultCard(_ content: LensContent, primary: LensAction, secondary: LensAction?,
                                     replacingWork: String?, expectSpeech: Bool) async -> LensToolResult {
        await present(content, primary: primary, secondary: secondary, replacingWork: replacingWork,
                      expectSpeech: expectSpeech, visual: nil)
    }
    func toolRouterPresentResultCard(_ content: LensContent, primary: LensAction, secondary: LensAction?,
                                     replacingWork: String?, expectSpeech: Bool, visual: VisualKind?) async -> LensToolResult {
        await present(content, primary: primary, secondary: secondary, replacingWork: replacingWork,
                      expectSpeech: expectSpeech, visual: visual)
    }
    private func present(_ content: LensContent, primary: LensAction, secondary: LensAction?, replacingWork: String?,
                         expectSpeech: Bool, visual: VisualKind?) async -> LensToolResult {
        cards.append(content)
        let rail = LensRail(.listening, primary: primary, secondary: secondary)
        if replacingWork == nil && !expectSpeech { return await lens.presentAppCard(content, rail: rail, visual: visual) }
        return await lens.presentAppCard(content, rail: rail, replacingWork: replacingWork, expectSpeech: expectSpeech,
                                         visual: visual)
    }
    func toolRouterClearCard(_ cardId: String) { lens.clearCard(id: cardId, reason: "timer") }
    func toolRouterWorkChanged(_ slot: LensWorkSlot?) {
        work.append(slot)
        lens.setWork(slot)
    }
    func toolRouterEndWork(_ taskId: String, reason: String) { lens.endWork(taskId, reason: reason) }
    func toolRouterEndWorkAtSpeakingStart(_ taskId: String) { lens.endWorkAtSpeakingStart(taskId) }
    func toolRouterValidationContext() -> CardValidationContext? {
        lens.validationContext(now: Double(ProbeClock.monoNs()) / 1e9)
    }
    func toolRouterLensHasCard() -> Bool { lens.hasCardUp }
    func toolRouterCurrentCard() -> (id: String, content: LensContent?)? {
        guard lens.hasCardUp, let frame = lens.mirror?.frame else { return nil }
        return (frame.id, frame.content)
    }

    // The rest: recorded, or a quiet conversation with nothing else going on.
    func toolRouterSend(_ event: RealtimeClientEvent) { sent.append(event) }
    func toolRouterTaskStatus(_ event: TaskStatusEvent) { statuses.append(event) }
    func toolRouterPlay(_ earcon: Earcon) { played.append(earcon) }
    func toolRouterFlags() -> ToolRouterFlags { flags }
    func toolRouterFloorIsFree() -> Bool { floorFree }
    func toolRouterIsResponseActive() -> Bool { false }
    func toolRouterIsHeld() -> Bool { false }
    func toolRouterWearerSpeaking() -> Bool { false }
    func toolRouterAsterSpeaking() -> Bool { false }
    func toolRouterLatestUtterance() -> (text: String, at: Double)? { nil }
    func toolRouterCurrentTurnUtterance() -> String? { nil }
    func toolRouterDiscretionLines() -> [String] { [] }
    func toolRouterBaseInstructions() -> String? { nil }
    func toolRouterSearchChanged() {}
    func toolRouterResultReady(topic: String?) {}
    func toolRouterWearerTurns() -> Int { 0 }
    func toolRouterQuickContext() -> (timeZone: String, place: QuickPlace?) { ("Europe/London", nil) }
    func toolRouterQuickRecorded(query: String, cardSent: Bool) {}
    func toolRouterLook(_ call: RealtimeFunctionCall, origin: ResponseOrigin?) async -> LookDispatch {
        LookDispatch(output: ["status": "refused"], started: false)
    }
    func toolRouterCancelLook(reason: String) {}
    func toolRouterWaitForUser() {}
    func toolRouterMemorySaved(_ item: MemoryItem) {}
    func toolRouterMemoryRemoved(_ id: String) {}
    func toolRouterAmbiguousForget(_ items: [MemoryItem]) {}
    func toolRouterOfferOnPhone(fact: String) {}
    func toolRouterUpdateOnPhone(fact: String, oldText: String) {}
    func toolRouterPrefetchImage(_ url: String) {}
    func toolRouterFactImage(url: String, wait: Double) async -> LensImageRef? { nil }
    func toolRouterMemoryTurnContext() -> MemoryTurnContext { MemoryTurnContext() }
    func toolRouterMemoryChanged(saved: String?, removed: String?) {}
    func toolRouterMemoryNotice(id: String, text: String) {}
    func toolRouterRecord(arguments: String) async -> JSONValue { [:] }
    func toolRouterShowImage(arguments: String, callId: String) async -> (output: JSONValue, speak: Bool) { ([:], false) }
    func toolRouterTasksChanged(_ items: [TaskItem]) {}
    func toolRouterMemoPhase() -> MemoPhase { .idle }
    func toolRouterReplaceTaskCard(taskId: String, progress: String?) {}
    func toolRouterTaskResultArrived(taskId: String) {}
}

/// FA1-5: the REAL ToolRouter and LensController with `SpecRouterOwner` as the router's owner, the real AsterAPI on
/// `FastRouteStub` (no network) with its fake pacing clock, and the harness's own probe log for all three.
@MainActor
private final class SpecRouterHarness {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("spec-router-host-\(UUID().uuidString)")
    let log: ProbeLog
    let clock = FakeRouteClock(1000)
    let api: AsterAPI
    let tools: ToolRouter
    let lens: LensController
    let owner: SpecRouterOwner

    init() {
        log = ProbeLog(directory: dir)
        FastRouteStub.script.reset(clock: clock, echo: false)
        let base = URL(string: "https://stub.aster.invalid/")!
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: base.absoluteString)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FastRouteStub.self]
        let clock = self.clock
        api = AsterAPI(baseURL: base, testDevice: device, session: URLSession(configuration: config), log: log,
                       clock: { clock.now }, sleep: { try await clock.sleep($0) })
        let display = LensDisplay()
        display.debugAcceptSendsForTests = true
        lens = LensController(display: display, log: log)
        tools = ToolRouter(api: api, log: log)
        owner = SpecRouterOwner(lens: lens)
        tools.delegate = owner
    }

    /// The lens up and available, as in a started conversation.
    func start() async {
        var v = VoiceLensSnapshot()
        v.voice = .listening
        lens.voiceChanged(v)
        try? await Task.sleep(nanoseconds: 150_000_000)
        lens.debugForceAvailableForTests()
    }

    func cleanUp() { try? FileManager.default.removeItem(at: dir) }

    func records(_ ev: String) -> [ProbeRecord] { log.tail(limit: 500).filter { $0.ev == ev } }

    /// The model's quick_search call for `query` (synthetic, labelled "Bench hours") in its own response, created and
    /// completed, handed to the router as the controller hands it on at that response's done. `hadAudio`: "Checking."
    /// came before the call.
    @discardableResult
    func modelCall(_ callId: String, query: String, hadAudio: Bool = true) -> RealtimeFunctionCall {
        let call = RealtimeFunctionCall(callId: callId, name: AsterTool.quickSearch.rawValue,
                                        arguments: #"{"query":"\#(query)","label":"Bench hours"}"#, itemId: nil,
                                        responseId: "resp_" + callId)
        tools.noteResponseCreated(id: call.responseId)
        tools.handleCompleted([call], responseHadAudio: hadAudio)
        return call
    }
}

@MainActor
final class FastAnswersHostTests: XCTestCase {
    private let baseURL = URL(string: "https://stub.aster.invalid/")!
    private let zone = "Europe/London"
    /// What a spec would send (his words) and what the model asks: synthetic, never from a log.
    private let spoken = "how much is a flat white at the bench cafe"
    private let modelQuery = "bench cafe flat white price"

    // MARK: FA1-4: AsterAPI's speculative calls, the echo and the pacing

    /// The pin: until a spec goes out, a real call is exactly today's. No X-Aster-Spec, no wait, no retry (a
    /// quick_busy or quick_too_soon is the call's own outcome), today's body, and no query text in the logs.
    func testRealCallWithoutASpecIsTodays() async throws {
        let (api, clock, log) = makeAPI()
        FastRouteStub.script.queue(.ok, .refuse(status: 429, code: "quick_busy"), .refuse(status: 429, code: "quick_too_soon"))
        let result = try await api.quickSearch(query: modelQuery, timeZone: zone, place: nil)
        XCTAssertEqual(result.facts, ["Flat white · £3.95"])
        let busy = await code { try await api.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil) }
        XCTAssertEqual(busy, "quick_busy")
        let tooSoon = await code { try await api.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil) }
        XCTAssertEqual(tooSoon, "quick_too_soon")

        let seen = FastRouteStub.script.seen
        XCTAssertEqual(seen.map(\.path), Array(repeating: QuickSearchRequest.route, count: 3), "one request each")
        XCTAssertEqual(seen.map(\.spec), [nil, nil, nil], "no X-Aster-Spec")
        XCTAssertEqual(seen.map(\.asterHeaders), Array(repeating: ["x-aster-device"], count: 3))
        XCTAssertEqual(seen.first?.body,
                       QuickSearchRequest.body(query: modelQuery, timeZone: zone, place: nil).map { JSONValue.object($0) })
        XCTAssertEqual(ms(seen.map(\.at)), [1_000_000, 1_000_000, 1_000_000], "nothing waited")
        XCTAssertEqual(clock.sleeps, [], "the pacer never slept")
        XCTAssertFalse(api.quickSpecAdmission)
        // The books are kept all the same: three calls in the minute, and a spec now would be paced.
        XCTAssertEqual(api.quickRouteStatus(), SpecRouteStatus(specAdmission: false, callsLastMinute: 3, specBlocked: .paced))
        XCTAssertEqual(events(log, ["quick_paced", "quick_retry", "quick_spec_admission"]).count, 0)
        assertNoQueryText(log)
    }

    /// The live server (no echo): his real call leaves no sooner than 1.05 s after the spec, and sibling calls that
    /// asked at different moments share one release time, so the server admits them as one group.
    func testMissOnOldServerIsPaced() async throws {
        let (api, clock, log) = makeAPI()
        let answer = try await api.quickSearch(query: spoken, timeZone: zone, place: nil, speculative: true)
        XCTAssertEqual(answer.facts, ["Flat white · £3.95"])
        XCTAssertFalse(api.quickSpecAdmission, "no echo: an old server")

        clock.advance(to: 1000.2)
        let lead = Task {
            try await api.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil, groupKey: "gcall_lead")
        }
        await until("the lead waits") { clock.waiting.count == 1 }
        clock.advance(to: 1000.5)
        let sibling = Task {
            try await api.quickSearch(query: "bench cafe latte price", timeZone: self.zone, place: nil, groupKey: "gcall_lead")
        }
        await until("the sibling waits") { clock.waiting.count == 2 }
        XCTAssertEqual(ms(clock.waiting), [1_001_050, 1_001_050], "one release time, 1.05 s after the spec")
        XCTAssertEqual(FastRouteStub.script.seen.count, 1, "neither left early")
        XCTAssertEqual(api.quickRouteStatus().specBlocked, .paced)

        clock.advance(to: 1001.05)
        _ = try await lead.value
        _ = try await sibling.value
        let seen = FastRouteStub.script.seen
        XCTAssertEqual(seen.map(\.spec), ["1", nil, nil], "only the spec carries X-Aster-Spec")
        XCTAssertEqual(seen.map(\.asterHeaders), [["x-aster-device", "x-aster-spec"], ["x-aster-device"], ["x-aster-device"]])
        XCTAssertGreaterThanOrEqual(seen[1].at - seen[0].at, QuickRoutePacer.interval - 1e-9)
        XCTAssertEqual(seen[1].at, seen[2].at, "the siblings left together")
        XCTAssertEqual(seen.compactMap { $0.body?["group_key"]?.stringValue }, ["gcall_lead", "gcall_lead"])
        XCTAssertNil(seen[0].body?["group_key"], "a spec is never a sibling")
        // Logged in ms only.
        let paced = events(log, ["quick_paced"])
        XCTAssertEqual(Set(paced.compactMap { $0.data["paced_ms"]?.intValue }), [850, 550])
        XCTAssertEqual(paced.map { Set($0.data.keys) }, [["paced_ms"], ["paced_ms"]])
        assertNoQueryText(log)
    }

    /// A server with spec admission echoes X-Aster-Spec: from then on nothing waits, and a spec may follow a real
    /// call at once (specs have their own server budget). A quick_spec_* refusal proves admission just the same.
    func testEchoTurnsPacingOff() async throws {
        let (api, clock, log) = makeAPI(echo: true)
        _ = try await api.quickSearch(query: spoken, timeZone: zone, place: nil, speculative: true)
        XCTAssertTrue(api.quickSpecAdmission)
        XCTAssertTrue(api.quickRouteStatus().specAdmission)
        clock.advance(to: 1000.2)
        _ = try await api.quickSearch(query: modelQuery, timeZone: zone, place: nil)
        clock.advance(to: 1000.3)
        _ = try await api.quickSearch(query: spoken, timeZone: zone, place: nil, speculative: true)
        clock.advance(to: 1000.35)
        _ = try await api.quickSearch(query: modelQuery, timeZone: zone, place: nil)
        let seen = FastRouteStub.script.seen
        XCTAssertEqual(seen.map(\.spec), ["1", nil, "1", nil])
        XCTAssertEqual(ms(seen.map(\.at)), [1_000_000, 1_000_200, 1_000_300, 1_000_350], "nothing waited")
        XCTAssertEqual(clock.sleeps, [])
        XCTAssertEqual(events(log, ["quick_spec_admission"]).map { $0.data }, [["via": "echo"]], "logged once")

        let (refused, refusedClock, refusedLog) = makeAPI()
        FastRouteStub.script.queue(.refuse(status: 429, code: "quick_spec_too_soon"))
        let thrown = await code {
            try await refused.quickSearch(query: self.spoken, timeZone: self.zone, place: nil, speculative: true)
        }
        XCTAssertEqual(thrown, "quick_spec_too_soon")
        XCTAssertTrue(refused.quickSpecAdmission)
        refusedClock.advance(to: 1000.2)
        _ = try await refused.quickSearch(query: modelQuery, timeZone: zone, place: nil)
        XCTAssertEqual(ms(FastRouteStub.script.seen.map(\.at)), [1_000_000, 1_000_200])
        XCTAssertEqual(refusedClock.sleeps, [])
        XCTAssertEqual(events(refusedLog, ["quick_spec_admission"]).map { $0.data },
                       [["via": "refusal", "code": "quick_spec_too_soon"]])
    }

    /// A1: a real call refused with quick_busy while a spec holds a server slot is retried once, after 0.5 s. A
    /// second quick_busy is the call's outcome, and with no spec near it a quick_busy is today's failure.
    func testQuickBusyRetriedOnceNearASpec() async throws {
        let (api, clock, log) = makeAPI()
        FastRouteStub.script.queue(.hold)
        let spec = Task { try await api.quickSearch(query: self.spoken, timeZone: self.zone, place: nil, speculative: true) }
        await until("the spec is in flight") { FastRouteStub.script.heldCount == 1 }

        clock.advance(to: 1001.2)
        FastRouteStub.script.queue(.refuse(status: 429, code: "quick_busy"), .ok)
        let real = Task { try await api.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil) }
        await until("the retry waits") { clock.waiting.count == 1 }
        XCTAssertEqual(ms(clock.waiting), [1_001_700], "0.5 s after the refusal")
        clock.advance(to: 1001.7)
        let result = try await real.value
        XCTAssertEqual(result.facts, ["Flat white · £3.95"])

        FastRouteStub.script.queue(.refuse(status: 429, code: "quick_busy"), .refuse(status: 429, code: "quick_busy"))
        let twice = Task {
            await self.code { try await api.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil) }
        }
        await until("its one retry waits") { clock.waiting.count == 1 }
        clock.advance(to: 1002.2)
        let twiceCode = await twice.value
        XCTAssertEqual(twiceCode, "quick_busy", "retried once only")

        FastRouteStub.script.releaseHeld()
        _ = try await spec.value
        clock.advance(to: 1010)
        FastRouteStub.script.queue(.refuse(status: 429, code: "quick_busy"))
        let lone = await code { try await api.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil) }
        XCTAssertEqual(lone, "quick_busy")

        let seen = FastRouteStub.script.seen
        XCTAssertEqual(seen.map(\.spec), ["1", nil, nil, nil, nil, nil])
        XCTAssertEqual(ms(seen.map(\.at)), [1_000_000, 1_001_200, 1_001_700, 1_001_700, 1_002_200, 1_010_000])
        let retries = events(log, ["quick_retry"])
        XCTAssertEqual(retries.map { $0.data }, Array(repeating: ["code": "quick_busy", "wait_ms": 500], count: 2))
        assertNoQueryText(log)
    }

    /// A1: a cancelled spec may hold its slot a little longer, so a quick_busy within 2 s of a spec cancel is retried
    /// once too; later than that it is today's failure.
    func testQuickBusyRetriedOnceAfterASpecCancel() async throws {
        let (api, clock, _) = makeAPI()
        FastRouteStub.script.queue(.hold)
        let spec = Task {
            await self.code { try await api.quickSearch(query: self.spoken, timeZone: self.zone, place: nil, speculative: true) }
        }
        await until("the spec is in flight") { FastRouteStub.script.heldCount == 1 }
        clock.advance(to: 1000.5)
        spec.cancel()
        let cancelled = await spec.value
        XCTAssertEqual(cancelled, "cancelled")

        clock.advance(to: 1001.9)
        FastRouteStub.script.queue(.refuse(status: 429, code: "quick_busy"), .ok)
        let real = Task { try await api.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil) }
        await until("the retry waits") { clock.waiting.count == 1 }
        XCTAssertEqual(ms(clock.waiting), [1_002_400])
        clock.advance(to: 1002.4)
        _ = try await real.value

        clock.advance(to: 1002.6)
        FastRouteStub.script.queue(.refuse(status: 429, code: "quick_busy"))
        let late = await code { try await api.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil) }
        XCTAssertEqual(late, "quick_busy", "2.1 s after the cancel: no retry")
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1", nil, nil, nil])
        XCTAssertEqual(ms(FastRouteStub.script.seen.map(\.at)), [1_000_000, 1_001_900, 1_002_400, 1_002_600])
    }

    /// While his real call waits for its one retry, no spec goes out, so none can take the slot that retry needs. That
    /// holds with spec admission too: the server's instance slots are shared by specs and real calls.
    func testNoSpecWhileARealCallWaitsForItsRetry() async throws {
        let (api, clock, _) = makeAPI(echo: true)
        _ = try await api.quickSearch(query: spoken, timeZone: zone, place: nil, speculative: true)
        XCTAssertTrue(api.quickSpecAdmission)
        FastRouteStub.script.queue(.hold)
        let held = Task { try await api.quickSearch(query: self.spoken, timeZone: self.zone, place: nil, speculative: true) }
        await until("the second spec holds a slot") { FastRouteStub.script.heldCount == 1 }

        clock.advance(to: 1000.2)
        FastRouteStub.script.queue(.refuse(status: 429, code: "quick_busy"), .ok)
        let real = Task { try await api.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil) }
        await until("the retry waits") { clock.waiting.count == 1 }
        XCTAssertEqual(ms(clock.waiting), [1_000_700])
        XCTAssertEqual(api.quickRouteStatus().specBlocked, .paced)
        let duringRetry = await code {
            try await api.quickSearch(query: self.spoken, timeZone: self.zone, place: nil, speculative: true)
        }
        XCTAssertEqual(duringRetry, "paced", "his call's retry goes first")
        clock.advance(to: 1000.7)
        _ = try await real.value
        XCTAssertNil(api.quickRouteStatus().specBlocked, "the retry has gone: specs may go again")

        FastRouteStub.script.releaseHeld()
        _ = try await held.value
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1", "1", nil, nil])
        XCTAssertEqual(ms(FastRouteStub.script.seen.map(\.at)), [1_000_000, 1_000_000, 1_000_200, 1_000_700])
    }

    /// §5.5: a quick_too_soon that the spec still causes (cellular jitter, within 1.2 s of it) is retried once after
    /// 0.6 s; one later than 1.2 s after the spec is the call's outcome.
    func testTooSoonRightAfterASpecRetriedOnce() async throws {
        let (api, clock, log) = makeAPI()
        _ = try await api.quickSearch(query: spoken, timeZone: zone, place: nil, speculative: true)
        clock.advance(to: 1000.2)
        FastRouteStub.script.queue(.refuse(status: 429, code: "quick_too_soon"), .ok)
        let real = Task { try await api.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil) }
        await until("paced") { clock.waiting.count == 1 }
        clock.advance(to: 1001.05)
        await until("the retry waits") { clock.waiting.count == 1 && FastRouteStub.script.seen.count == 2 }
        XCTAssertEqual(ms(clock.waiting), [1_001_650])
        clock.advance(to: 1001.65)
        _ = try await real.value

        clock.advance(to: 1003)
        _ = try await api.quickSearch(query: spoken, timeZone: zone, place: nil, speculative: true)
        clock.advance(to: 1004.3)
        FastRouteStub.script.queue(.refuse(status: 429, code: "quick_too_soon"))
        let late = await code { try await api.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil) }
        XCTAssertEqual(late, "quick_too_soon")
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1", nil, nil, "1", nil])
        XCTAssertEqual(ms(FastRouteStub.script.seen.map(\.at)), [1_000_000, 1_001_050, 1_001_650, 1_003_000, 1_004_300])
        XCTAssertEqual(events(log, ["quick_retry"]).map { $0.data }, [["code": "quick_too_soon", "wait_ms": 600]])
    }

    /// A spec's 429 is its outcome, whatever the code: no second request, even for the refusals a real call retries.
    /// A 404 (a server without the quick route) is a skip, never a research call, and later specs are not sent.
    func testSpecNeverRetriedNorRoutedToResearch() async throws {
        let (api, clock, _) = makeAPI()
        for (index, refusal) in ["quick_too_soon", "quick_busy", "quick_rate_limited"].enumerated() {
            clock.advance(to: 1000 + Double(index) * 2)
            FastRouteStub.script.queue(.refuse(status: 429, code: refusal))
            let thrown = await code {
                try await api.quickSearch(query: self.spoken, timeZone: self.zone, place: nil, speculative: true)
            }
            XCTAssertEqual(thrown, refusal)
        }
        XCTAssertEqual(FastRouteStub.script.seen.count, 3, "one request each")
        XCTAssertEqual(clock.sleeps, [], "never a retry wait")
        // quick_rate_limited stops specs for the minute: the next one is skipped unsent.
        clock.advance(to: 1010)
        let stopped = await code {
            try await api.quickSearch(query: self.spoken, timeZone: self.zone, place: nil, speculative: true)
        }
        XCTAssertEqual(stopped, "server_budget")
        XCTAssertEqual(FastRouteStub.script.seen.count, 3)

        let (old, oldClock, _) = makeAPI()
        FastRouteStub.script.queue(.refuse(status: 404, code: "not_found"))
        let missing = await code {
            try await old.quickSearch(query: self.spoken, timeZone: self.zone, place: nil, speculative: true)
        }
        XCTAssertEqual(missing, "route_missing")
        XCTAssertTrue(old.quickRouteMissing, "real calls take today's research path from now on")
        oldClock.advance(to: 1005)
        let again = await code {
            try await old.quickSearch(query: self.spoken, timeZone: self.zone, place: nil, speculative: true)
        }
        XCTAssertEqual(again, "route_missing")
        XCTAssertEqual(FastRouteStub.script.seen.map(\.path), [QuickSearchRequest.route], "one request, never research")
        XCTAssertEqual(AsterAPI.quickSpecSkipCodes, ["paced", "budget_hour", "server_budget", "route_missing"])
    }

    /// A spec the pacer refuses is not sent: it throws its skip code. A spec never takes the slot of a real call that
    /// waits for its release time, even once that time has come and the call has not run yet.
    func testPacedSpecIsNotSent() async throws {
        let (api, clock, _) = makeAPI()
        _ = try await api.quickSearch(query: modelQuery, timeZone: zone, place: nil)
        clock.advance(to: 1000.5)
        XCTAssertEqual(api.quickRouteStatus().specBlocked, .paced)
        let paced = await code {
            try await api.quickSearch(query: self.spoken, timeZone: self.zone, place: nil, speculative: true)
        }
        XCTAssertEqual(paced, "paced")
        XCTAssertEqual(FastRouteStub.script.seen.count, 1, "the paced spec was not sent")

        clock.advance(to: 1001.5)
        _ = try await api.quickSearch(query: spoken, timeZone: zone, place: nil, speculative: true)
        clock.advance(to: 1002)
        let real = Task { try await api.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil) }
        await until("the real call waits") { clock.waiting.count == 1 }
        XCTAssertEqual(ms(clock.waiting), [1_002_550])
        // Past its release time (1.1 s after the spec, so the pacer alone would send a spec) but not run yet.
        clock.move(to: 1002.6)
        XCTAssertEqual(api.quickRouteStatus().specBlocked, .paced)
        let beforeIt = await code {
            try await api.quickSearch(query: self.spoken, timeZone: self.zone, place: nil, speculative: true)
        }
        XCTAssertEqual(beforeIt, "paced", "the waiting real call goes first")
        clock.advance(to: 1002.6)
        _ = try await real.value
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), [nil, "1", nil])
        XCTAssertEqual(ms(FastRouteStub.script.seen.map(\.at)), [1_000_000, 1_001_500, 1_002_600])
        XCTAssertNil(api.quickRouteStatus(now: 1003.7).specBlocked, "1.1 s after the real call")
    }

    /// His call stays counted as waiting from its retry wait until its resend is noted, so even with spec admission
    /// (where the pacer alone always sends) no spec slips in between the end of that wait and the resend. A cancelled
    /// retry wait frees specs at once. Driven on the box itself: inside AsterAPI the two steps are microseconds apart.
    func testNoSpecBetweenARetryWaitAndItsResend() async throws {
        let clock = FakeRouteClock(1000)
        let box = QuickRoutePacerBox(clock: { clock.now }, sleep: { try await clock.sleep($0) })
        box.noteEcho()
        XCTAssertEqual(box.admitSpec(), .send, "spec admission: the pacer alone sends")
        let first = try await box.releaseReal()
        XCTAssertNil(first.paced, "with spec admission his call never waits")
        let retry = Task { try await box.waitForRetry(0.5) }
        await until("the retry waits") { clock.waiting.count == 1 }
        XCTAssertEqual(box.admitSpec(), .skip(.paced), "no spec while his call waits for its retry")
        clock.advance(to: 1000.5)
        try await retry.value
        XCTAssertEqual(box.routeStatus().specBlocked, .paced, "the wait is over, but the resend is not noted yet")
        XCTAssertEqual(box.admitSpec(), .skip(.paced), "so no spec yet")
        let resend = try await box.releaseReal(afterRetry: true)
        XCTAssertEqual(resend.sentAt, 1000.5)
        XCTAssertNil(resend.paced)
        XCTAssertNil(box.routeStatus().specBlocked, "the resend is noted: specs may go again")
        XCTAssertEqual(box.admitSpec(), .send)

        let cancelled = Task { try await box.waitForRetry(0.5) }
        await until("the next retry waits") { clock.waiting.count == 1 }
        XCTAssertEqual(box.admitSpec(), .skip(.paced))
        cancelled.cancel()
        do {
            try await cancelled.value
            XCTFail("a cancelled retry wait throws")
        } catch let error as AsterAPIError {
            XCTAssertEqual(error.code, AsterAPIError.cancelled.code)
        }
        XCTAssertNil(box.routeStatus().specBlocked, "a cancelled retry wait frees specs at once")
        XCTAssertEqual(box.admitSpec(), .send)
    }

    /// A retry that must also wait for its release time (a spec went out while his first try was still in flight, on a
    /// server without spec admission) counts as one waiting call through both waits, and stops counting as it leaves.
    /// It still counts once that release time has come and its resend has not run yet, where the interval alone would
    /// let a spec go out first.
    func testARetryThatAlsoWaitsForItsReleaseTimeCountsOnce() async throws {
        let clock = FakeRouteClock(1000)
        let box = QuickRoutePacerBox(clock: { clock.now }, sleep: { try await clock.sleep($0) })
        _ = try await box.releaseReal()
        clock.advance(to: 1001.1)
        XCTAssertEqual(box.admitSpec(), .send, "1.1 s later, a spec while his first try is still in flight")
        clock.advance(to: 1001.2)
        let retry = Task { try await box.waitForRetry(0.5) }
        await until("the retry waits") { clock.waiting.count == 1 }
        clock.advance(to: 1001.7)
        try await retry.value
        let resend = Task { try await box.releaseReal(afterRetry: true) }
        await until("the resend waits for its release time") { clock.waiting.count == 1 }
        XCTAssertEqual(ms(clock.waiting), [1_002_150], "1.05 s after the spec")
        XCTAssertEqual(box.admitSpec(), .skip(.paced))
        // Past its release time and 1.1 s after the spec, so the interval alone would send a spec, but the resend has
        // not run yet. (Not at 1002.15 itself: in floating point that is just under 1.05 s after the spec.)
        clock.move(to: 1002.2)
        XCTAssertEqual(box.admitSpec(), .skip(.paced), "the retry counts as waiting until its resend is noted")
        clock.advance(to: 1002.2)
        let left = try await resend.value
        XCTAssertEqual(ms([left.sentAt]), [1_002_200])
        XCTAssertEqual(left.paced.map { ms([$0]) }, [500])
        XCTAssertNil(box.routeStatus(now: 1003.3).specBlocked, "counted once: no call is left waiting")
    }

    /// The same retry cancelled (his call cancelled or out of time) during its release wait stops counting at once.
    func testACancelledReleaseWaitAfterARetryFreesSpecs() async throws {
        let clock = FakeRouteClock(1000)
        let box = QuickRoutePacerBox(clock: { clock.now }, sleep: { try await clock.sleep($0) })
        _ = try await box.releaseReal()
        clock.advance(to: 1001.1)
        XCTAssertEqual(box.admitSpec(), .send)
        clock.advance(to: 1001.2)
        let retry = Task { try await box.waitForRetry(0.5) }
        await until("the retry waits") { clock.waiting.count == 1 }
        clock.advance(to: 1001.7)
        try await retry.value
        let resend = Task { try await box.releaseReal(afterRetry: true) }
        await until("the resend waits for its release time") { clock.waiting.count == 1 }
        resend.cancel()
        do {
            _ = try await resend.value
            XCTFail("a cancelled release wait throws")
        } catch let error as AsterAPIError {
            XCTAssertEqual(error.code, AsterAPIError.cancelled.code)
        }
        XCTAssertNil(box.routeStatus(now: 1002.2).specBlocked, "the cancelled call no longer counts as waiting")
    }

    /// Patch M4's group-key refusal inside FA1-4's retry loop, end to end: an old server (M2/M3) answers a call that
    /// carries a group key with 400 invalid_request, and the call is resent once without the key, at once (no pacing
    /// wait, no FA1-4 retry, no X-Aster-Spec). No later call sends the key, and a refusal of the resend or of a later
    /// call is that call's own outcome: nothing is sent again.
    func testGroupKeyRefusalResentOnceWithoutTheKey() async throws {
        let (api, clock, log) = makeAPI()
        FastRouteStub.script.queue(.refuse(status: 400, code: "invalid_request"), .ok)
        let result = try await api.quickSearch(query: modelQuery, timeZone: zone, place: nil, groupKey: "gcall_lead")
        XCTAssertEqual(result.facts, ["Flat white · £3.95"])
        clock.advance(to: 1001.1)
        _ = try await api.quickSearch(query: modelQuery, timeZone: zone, place: nil, groupKey: "gcall_next")
        clock.advance(to: 1002.2)
        FastRouteStub.script.queue(.refuse(status: 400, code: "invalid_request"))
        let later = await code {
            try await api.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil, groupKey: "gcall_last")
        }
        XCTAssertEqual(later, "invalid_request", "a later call's refusal is its own outcome")

        let seen = FastRouteStub.script.seen
        XCTAssertEqual(seen.map { $0.body?["group_key"]?.stringValue }, ["gcall_lead", nil, nil, nil],
                       "the key once, then never again")
        XCTAssertEqual(seen[1].body,
                       QuickSearchRequest.body(query: modelQuery, timeZone: zone, place: nil).map { JSONValue.object($0) },
                       "the resend is today's body without the key")
        XCTAssertEqual(seen.map(\.spec), [nil, nil, nil, nil], "no X-Aster-Spec")
        XCTAssertEqual(ms(seen.map(\.at)), [1_000_000, 1_000_000, 1_001_100, 1_002_200], "the resend left at once")
        XCTAssertEqual(clock.sleeps, [], "no pacing wait and no retry wait")
        XCTAssertEqual(events(log, ["quick_group_key_refused"]).map { $0.data }, [["code": "invalid_request"]])
        XCTAssertEqual(events(log, ["quick_paced", "quick_retry"]).count, 0)
        assertNoQueryText(log)

        // A new app run whose resend is refused too: that refusal is the call's outcome, with no third request.
        let (fresh, _, _) = makeAPI()
        FastRouteStub.script.queue(.refuse(status: 400, code: "invalid_request"),
                                   .refuse(status: 400, code: "invalid_request"))
        let twice = await code {
            try await fresh.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil, groupKey: "gcall_lead")
        }
        XCTAssertEqual(twice, "invalid_request")
        XCTAssertEqual(FastRouteStub.script.seen.map { $0.body?["group_key"]?.stringValue }, ["gcall_lead", nil],
                       "resent once only")
    }

    /// The same refusal on FA1-4's retry path, end to end (dead until FA1-6 sends specs): after a spec, his call that
    /// carries a group key waits for its release time and is refused 400 invalid_request. Its resend without the key
    /// goes at once and is refused quick_too_soon, which the spec caused, so FA1-4 retries it once, 0.6 s later. That
    /// retry sends today's body without the key too: the key went once, never again.
    func testRetryAfterAGroupKeyRefusalSendsNoKey() async throws {
        let (api, clock, log) = makeAPI()
        _ = try await api.quickSearch(query: spoken, timeZone: zone, place: nil, speculative: true)
        clock.advance(to: 1000.2)
        FastRouteStub.script.queue(.refuse(status: 400, code: "invalid_request"),
                                   .refuse(status: 429, code: "quick_too_soon"), .ok)
        let real = Task {
            try await api.quickSearch(query: self.modelQuery, timeZone: self.zone, place: nil, groupKey: "gcall_lead")
        }
        await until("his call waits for its release time") { clock.waiting.count == 1 }
        clock.advance(to: 1001.05)
        await until("the retry waits") { clock.waiting.count == 1 && FastRouteStub.script.seen.count == 3 }
        XCTAssertEqual(ms(clock.waiting), [1_001_650])
        clock.advance(to: 1001.65)
        let result = try await real.value
        XCTAssertEqual(result.facts, ["Flat white · £3.95"])

        let seen = FastRouteStub.script.seen
        XCTAssertEqual(seen.map { $0.body?["group_key"]?.stringValue }, [nil, "gcall_lead", nil, nil],
                       "the key once: neither the resend nor the FA1-4 retry sends it")
        XCTAssertEqual(seen.last?.body,
                       QuickSearchRequest.body(query: modelQuery, timeZone: zone, place: nil).map { JSONValue.object($0) },
                       "the retry is today's body without the key")
        XCTAssertEqual(seen.map(\.spec), ["1", nil, nil, nil])
        XCTAssertEqual(ms(seen.map(\.at)), [1_000_000, 1_001_050, 1_001_050, 1_001_650], "the resend left at once")
        XCTAssertEqual(events(log, ["quick_paced"]).map { $0.data }, [["paced_ms": 850]])
        XCTAssertEqual(events(log, ["quick_group_key_refused"]).map { $0.data }, [["code": "invalid_request"]])
        XCTAssertEqual(events(log, ["quick_retry"]).map { $0.data }, [["code": "quick_too_soon", "wait_ms": 600]])
        assertNoQueryText(log)
    }

    // MARK: FA1-7: the fast lane's last-seen stamp (Developer › Fast answers)

    /// The Developer status line's "fast lane seen": stamped when a quick answer, from his real call or from a spec,
    /// names the server's fast lane (it won, or it has a race row), and only then. Nil ("not seen") on a new app run
    /// and through today's answers; a later answer without it keeps the last time it was seen. A spec's own stamp is
    /// checked first, on an app run where that spec's answer is the only one, so nothing else can have set it.
    func testFastLaneStampedOnlyByAnAnswerThatNamesIt() async throws {
        let (specRun, _, _) = makeAPI()
        XCTAssertNil(specRun.quickFastLaneSeenAt, "not seen on a new app run")
        let beforeSpec = Date()
        FastRouteStub.script.queue(.okWith(Self.raceBody(provider: "fast", arms: [])))
        _ = try await specRun.quickSearch(query: spoken, timeZone: zone, place: nil, speculative: true)
        let specSeen = try XCTUnwrap(specRun.quickFastLaneSeenAt, "a spec's answer that the fast lane won stamps it")
        XCTAssertGreaterThanOrEqual(specSeen, beforeSpec)
        XCTAssertLessThanOrEqual(specSeen, Date())
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1"], "that spec was the only request")

        let (api, clock, _) = makeAPI()
        XCTAssertNil(api.quickFastLaneSeenAt, "not seen on a new app run")
        FastRouteStub.script.queue(.ok, .okWith(Self.raceBody(provider: "openai", arms: ["openai", "gemini"])))
        _ = try await api.quickSearch(query: modelQuery, timeZone: zone, place: nil)
        clock.advance(to: 1001.1)
        _ = try await api.quickSearch(query: modelQuery, timeZone: zone, place: nil)
        XCTAssertNil(api.quickFastLaneSeenAt, "today's answers and today's race never name it")

        let before = Date()
        FastRouteStub.script.queue(.okWith(Self.raceBody(provider: "openai", arms: ["openai", "fast"])))
        clock.advance(to: 1002.2)
        _ = try await api.quickSearch(query: modelQuery, timeZone: zone, place: nil)
        let raced = try XCTUnwrap(api.quickFastLaneSeenAt, "a race row of the fast lane")
        XCTAssertGreaterThanOrEqual(raced, before)
        XCTAssertLessThanOrEqual(raced, Date())

        FastRouteStub.script.queue(.okWith(Self.raceBody(provider: "fast", arms: [])))
        clock.advance(to: 1003.3)
        _ = try await api.quickSearch(query: spoken, timeZone: zone, place: nil, speculative: true)
        let won = try XCTUnwrap(api.quickFastLaneSeenAt)
        XCTAssertGreaterThanOrEqual(won, raced, "never moves back")

        clock.advance(to: 1004.4)
        _ = try await api.quickSearch(query: modelQuery, timeZone: zone, place: nil)
        XCTAssertEqual(api.quickFastLaneSeenAt, won, "an answer without it keeps the last time it was seen")
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), [nil, nil, nil, "1", nil], "one request each")
    }

    /// Answers can land out of order: a stamp older than the one kept never moves it back (checked on the box itself,
    /// since the stamps AsterAPI makes come from the wall clock).
    func testFastLaneStampNeverMovesBack() {
        let box = QuickRoutePacerBox()
        let earlier = Date(timeIntervalSince1970: 1_000_000), later = Date(timeIntervalSince1970: 1_000_060)
        box.noteFastLaneSeen(at: later)
        box.noteFastLaneSeen(at: earlier)
        XCTAssertEqual(box.fastLaneSeenAt, later)
    }

    // MARK: FA0-2: the transcription delta, fast_turn on today's path, the flag-off baseline

    /// The input transcription's delta event decodes to its own case, for timing only (D4: nothing fires on a delta), and
    /// it is logged by its item id and length, never its words.
    func testInputTranscriptDeltaDecodes() {
        let wire = #"""
        {"type":"conversation.item.input_audio_transcription.delta","event_id":"evt_t1","item_id":"item_fa",
         "content_index":0,"delta":"what time does the bench"}
        """#
        let event = RealtimeServerEvent.decode(Data(wire.utf8))
        XCTAssertEqual(event, .inputTranscriptDelta(itemId: "item_fa", delta: "what time does the bench"))
        XCTAssertEqual(event.type, "conversation.item.input_audio_transcription.delta")
        XCTAssertEqual(Set(event.logFields.keys), ["item_id", "len"])
        XCTAssertEqual(event.logFields, ["item_id": .string("item_fa"), "len": .int(24)])

        let bare = RealtimeServerEvent.decode(Data(#"{"type":"conversation.item.input_audio_transcription.delta","delta":"x"}"#.utf8))
        XCTAssertEqual(bare, .inputTranscriptDelta(itemId: nil, delta: "x"), "no item id: still the delta")
        XCTAssertEqual(bare.logFields, ["item_id": .null, "len": .int(1)])
    }

    /// One fast_turn for the lookup turn, path none (nothing speculative ran), written at the answer's audio: numbers,
    /// bools and codes only. Every timing the hooks feed is there: S to the card and to the answer, the phone's own end of
    /// speech to the answer, S to the transcript and the first delta's lead on it; the stored result's server race and
    /// winner; the model query's length and A7 class; and "Checking." before the call as the preamble.
    func testFastTurnEmittedForEveryLookupTurn() async throws {
        let h = FastTurnHarness()
        await h.start()
        defer { h.cleanUp() }
        await scriptLookupTurn(h)

        let turns = h.records("fast_turn")
        XCTAssertEqual(turns.count, 1, "exactly one fast_turn for the lookup turn")
        let data = try XCTUnwrap(turns.first?.data)
        XCTAssertEqual(Set(data.keys), Self.fastTurnKeys)
        XCTAssertEqual(data["path"], .string("none"), "nothing speculative ran: today's path")
        XCTAssertEqual(data["preamble"], .bool(true), "\"Checking.\" came before the call")
        XCTAssertEqual(data["query_len"], .int(Self.lookupQuery.count))
        XCTAssertEqual(data["freshness"], .string("day_relative"), "A7's class of the model's query (the app's rules file)")
        XCTAssertEqual(data["server_ms"], .int(3330), "the stored result's server race")
        XCTAssertEqual(data["provider"], .string("gemini"), "and its winner")
        XCTAssertEqual(data["fire_before_s_ms"], .null, "no spec")
        XCTAssertEqual(data["spec_ms"], .null, "no spec")
        let card = try XCTUnwrap(data["s_to_card_ms"]?.intValue, "S to the card")
        let answer = try XCTUnwrap(data["s_to_answer_ms"]?.intValue, "S to the answer's audio")
        let eos = try XCTUnwrap(data["eos_to_answer_ms"]?.intValue, "the phone's own end of speech to the answer's audio")
        let transcript = try XCTUnwrap(data["transcript_ms"]?.intValue, "S to the transcript")
        let lead = try XCTUnwrap(data["first_delta_lead_ms"]?.intValue, "the first delta's lead on the transcript")
        XCTAssertGreaterThanOrEqual(card, 0)
        XCTAssertLessThanOrEqual(card, answer, "the card went up before the answer's audio")
        XCTAssertLessThan(answer, 30_000)
        XCTAssertGreaterThanOrEqual(eos, answer, "the phone's end of speech is at or before S")
        XCTAssertGreaterThanOrEqual(transcript, 0)
        XCTAssertGreaterThanOrEqual(lead, 0)
        for (key, value) in data {
            XCTAssertTrue(Self.isNumberBoolOrCode(value), "\(key) is not a number, a bool or a code: \(value)")
        }
        let encoded = String(decoding: try JSONEncoder().encode(turns), as: UTF8.self).lowercased()
        for word in ["bench", "cafe", "closing", "what time"] {
            XCTAssertFalse(encoded.contains(word), "fast_turn carries \"\(word)\"")
        }

        // Written once: the answer's audio again, its done and the end of the conversation add nothing.
        h.server(.outputAudioBufferStarted(responseId: "resp_answer"))
        h.server(.responseDone(responseId: "resp_answer", status: "completed", functionCalls: []))
        h.conversation.fastAnswersStop(reason: "end")
        XCTAssertEqual(h.records("fast_turn").count, 1)
    }

    /// The ticker writes a lookup turn with no answer audio 30 s after its call, through the controller's own tick()
    /// (its Debug seam, as Quality25OctCrashHuntHostTests drives it): path none, null answer timings, once. The search
    /// runs and never answers (the stub holds its request). A later tick and the end of the conversation add nothing.
    func testTimeoutWrittenByTheTicker() async throws {
        let h = FastTurnHarness()
        await h.start()
        defer { h.cleanUp() }
        await startHeldLookup(h, callId: "call_to", calledSecondsAgo: 31)
        XCTAssertEqual(h.records("fast_turn").count, 0, "nothing at the call or at its search's start")

        h.conversation.debugTickForTests()
        let turns = h.records("fast_turn")
        XCTAssertEqual(turns.count, 1, "the ticker wrote the lookup 30 s after its call")
        let data = try XCTUnwrap(turns.first?.data)
        XCTAssertEqual(Set(data.keys), Self.fastTurnKeys)
        XCTAssertEqual(data["path"], .string("none"), "nothing speculative ran")
        XCTAssertEqual(data["s_to_answer_ms"], .null, "no answer audio")
        XCTAssertEqual(data["eos_to_answer_ms"], .null, "no answer audio")
        XCTAssertEqual(data["s_to_card_ms"], .null, "no card")
        XCTAssertEqual(data["server_ms"], .null, "no result")
        XCTAssertEqual(data["query_len"], .int(Self.lookupQuery.count))
        XCTAssertEqual(data["freshness"], .string("day_relative"))

        h.conversation.debugTickForTests()
        h.conversation.end(cause: .userPhone)
        XCTAssertEqual(h.records("fast_turn").count, 1, "written once: a later tick and the end add nothing")
    }

    /// The end of the conversation (end(cause:), which runs teardownConversation) writes a lookup turn that is still
    /// open: one row, with null answer timings. Before its 30 s the ticker writes nothing.
    func testEndWritesTheOpenLookup() async throws {
        let h = FastTurnHarness()
        await h.start()
        defer { h.cleanUp() }
        await startHeldLookup(h, callId: "call_end", calledSecondsAgo: 0)
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.records("fast_turn").count, 0, "still open before its 30 s")

        h.conversation.end(cause: .userPhone)
        let turns = h.records("fast_turn")
        XCTAssertEqual(turns.count, 1, "the end wrote the open lookup")
        let data = try XCTUnwrap(turns.first?.data)
        XCTAssertEqual(data["path"], .string("none"))
        XCTAssertEqual(data["s_to_answer_ms"], .null, "no answer audio")
        XCTAssertEqual(data["eos_to_answer_ms"], .null, "no answer audio")
        XCTAssertEqual(data["query_len"], .int(Self.lookupQuery.count))
    }

    /// A lookup answered with no card (the lens left unavailable): its row still has the stored result's server race
    /// and winner, which the answer's audio notes when no card hook did, and no card time.
    func testFastTurnWithoutACardKeepsTheStoredResult() async throws {
        let h = FastTurnHarness()
        await h.start(lensAvailable: false)
        defer { h.cleanUp() }
        await scriptLookupTurn(h, card: false)

        let turns = h.records("fast_turn")
        XCTAssertEqual(turns.count, 1, "written at the answer's audio")
        let data = try XCTUnwrap(turns.first?.data)
        XCTAssertEqual(data["path"], .string("none"))
        XCTAssertEqual(data["s_to_card_ms"], .null, "no card went up")
        XCTAssertNotNil(data["s_to_answer_ms"]?.intValue, "S to the answer's audio")
        XCTAssertEqual(data["server_ms"], .int(3330), "the stored result's server race, with no card")
        XCTAssertEqual(data["provider"], .string("gemini"), "and its winner")
    }

    /// A quick_search call the router answers without a search is no lookup turn. Here leave-now's phone answer
    /// (critique B12, first in startQuick); a board refusal and a join of a running search of the same query begin none
    /// either. No fast_turn at its timeout, nor at the end of the conversation: only a call whose search began
    /// (quick_start) is a lookup.
    func testCallAnsweredWithoutASearchWritesNoTurn() async throws {
        let h = FastTurnHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.addOns.leaveSearchAnswer = { _, _, _ in
            LeaveSearchAnswer(output: ["status": "answered", "source": "phone_maps",
                                       "answer": "Leave by 9:40 for the 10:00: a 20 min walk.",
                                       "note": "From the phone's maps. Say the time first in one short sentence."],
                              why: "answer")
        }
        let call = RealtimeFunctionCall(callId: "call_leave", name: AsterTool.quickSearch.rawValue,
                                        arguments: #"{"query":"when to leave for the 10:00 meeting"}"#, itemId: nil,
                                        responseId: "resp_leave")
        h.server(.responseCreated(responseId: "resp_leave"))
        let calledAt = ProbeClock.monoNs() - 31_000_000_000
        h.conversation.handle(update: .server(.functionCallArgumentsDone(call), receivedMonoNs: calledAt))
        h.server(.responseDone(responseId: "resp_leave", status: "completed", functionCalls: [call]))
        await until("the phone answered the call") { !h.records("leave_search_shortcut").isEmpty }
        XCTAssertEqual(h.records("leave_search_shortcut").last?.data["used"], .bool(true), "the phone's answer was used")
        XCTAssertTrue(h.records("quick_start").isEmpty, "no search began")

        h.conversation.debugTickForTests()
        XCTAssertEqual(h.records("fast_turn").count, 0, "no lookup turn at its timeout")
        h.conversation.end(cause: .userPhone)
        XCTAssertEqual(h.records("fast_turn").count, 0, "nor at the end of the conversation")
    }

    /// Critique E: today's lookup, recorded inline as the flag-off baseline that FA1-5 and FA1-6 require with fast answers
    /// off (`flagOffBaseline` after `scriptLookupTurn`): one request, today's body with no X-Aster-Spec and no other new
    /// header, this quick_* probe sequence, whose quick_start and quick_result say spec none, and what the app sent the
    /// model on the realtime channel: its sends in order and the quick_search call's output, word for word.
    func testFlagOffBaselineRecorded() async throws {
        let h = FastTurnHarness()
        await h.start()
        defer { h.cleanUp() }
        await scriptLookupTurn(h)

        XCTAssertEqual(lookupBaseline(h), Self.flagOffBaseline)
        let context = h.conversation.toolRouterQuickContext()
        XCTAssertEqual(FastRouteStub.script.seen.first?.body,
                       QuickSearchRequest.body(query: Self.lookupQuery, timeZone: context.timeZone, place: context.place)
                        .map { JSONValue.object($0) },
                       "today's body")
        XCTAssertEqual(h.records("fast_turn").map { $0.data["path"] }, [.string("none")])
    }

    /// What FA0-2 records of one lookup on today's path (critique E).
    struct LookupBaseline: Equatable {
        /// Quick-route requests.
        var requests: Int
        /// X-Aster-Spec as each request sent it (nil: none).
        var specHeaders: [String?]
        /// Each request's X-Aster-* header names.
        var asterHeaders: [[String]]
        /// The quick_* probe events in order; quick_start and quick_result with their `spec`.
        var quickEvents: [String]
        /// What the app sent the model on the realtime channel, in order (`sendName`). The controller's context refresh
        /// is left out: it runs on its own 1 s timer, not as a step of the lookup (`isContextRefresh`).
        var realtimeSends: [String]
        /// Every function_call_output the app sent, in order, word for word: the quick_search call's.
        var callOutputs: [String]
    }

    /// Today's lookup (FA0-2, 26 Oct; the realtime sends added in its fix-up). FA1-5 and FA1-6 require exactly this with
    /// fast answers off. With the default settings the answer takes personal quiet's branch of deliverQuick (the card
    /// and the reply together); the branch with personal quiet off is not recorded here.
    static let flagOffBaseline = LookupBaseline(
        requests: 1, specHeaders: [nil], asterHeaders: [["x-aster-device"]],
        quickEvents: ["quick_start spec=none", "quick_result spec=none", "quick_query_overlap", "quick_delivered"],
        realtimeSends: ["conversation.item.create function_call_output call_fa", "conversation.item.create user_text",
                        "response.create"],
        callOutputs: [#"{"note":"The answer arrives in a few seconds as a quoted message; its card goes on the lens by "#
                      + #"itself. Do not invent it.","status":"started","task":1}"#])

    private func lookupBaseline(_ h: FastTurnHarness) -> LookupBaseline { lookupBaseline(sends: h.sent, log: h.log) }

    /// The same record from any owner's realtime `sends` and probe `log` (FA1-5 reads its stand-in owner's).
    private func lookupBaseline(sends all: [RealtimeClientEvent], log: ProbeLog) -> LookupBaseline {
        let seen = FastRouteStub.script.seen
        let quick = log.tail(limit: 500).filter { $0.ev.hasPrefix("quick_") }.map { record -> String in
            guard ["quick_start", "quick_result"].contains(record.ev) else { return record.ev }
            return record.ev + " spec=" + (record.data["spec"]?.stringValue ?? "absent")
        }
        let sends = all.filter { !Self.isContextRefresh($0) }
        let outputs = sends.compactMap { event -> String? in
            guard case .functionCallOutput(_, let output) = event else { return nil }
            return output
        }
        return LookupBaseline(requests: seen.count, specHeaders: seen.map(\.spec), asterHeaders: seen.map(\.asterHeaders),
                              quickEvents: quick, realtimeSends: sends.map(Self.sendName), callOutputs: outputs)
    }

    /// A realtime send as the baseline names it: its type, with the kind of item a create carries (and a call output's
    /// call id), and whether a response.create carries instructions or a whole response object.
    static func sendName(_ event: RealtimeClientEvent) -> String {
        switch event {
        case .functionCallOutput(let callId, _): return event.type + " function_call_output " + callId
        case .userText: return event.type + " user_text"
        case .systemText: return event.type + " system_text"
        case .imageItem: return event.type + " image"
        case .userTextItem: return event.type + " user_text_item"
        case .responseCreate(let instructions): return event.type + (instructions == nil ? "" : " instructions")
        case .responseCreateBody: return event.type + " body"
        case .sessionUpdate(let session): return event.type + " " + session.keys.sorted().joined(separator: ",")
        default: return event.type
        }
    }

    /// The controller's context refresh (`sendContextNow`, 1 s after the last change): with no base instructions, as in
    /// this harness, the context block and, once per call, the addressing item, both system items.
    static func isContextRefresh(_ event: RealtimeClientEvent) -> Bool {
        guard case .systemText(let text) = event else { return false }
        return text.hasPrefix("## Context")
            || [false, true].contains { text == AddressingRules.block(strict: $0, precedence: true) }
    }

    /// The model's query in the scripted lookup (synthetic): A7 class day_relative.
    static let lookupQuery = "bench cafe closing time today"

    /// The stubbed answer of the scripted lookup (synthetic): a fact card, the server's race time and its winner.
    static let closingBody = Data("""
    {"answer":"The bench café closes at 5 pm today.","facts":["Closes · 5 pm"],
     "sources":[{"id":"s1","url":"https://example.com/hours","title":"Bench hours"}],
     "searched":true,"fact":{"value":"5 pm","label":"Closes today"},
     "visual":{"type":"fact","value":"5 pm","label":"Closes today","source":"Bench hours"},
     "model":"stub","elapsedMs":3330,"provider":"gemini"}
    """.utf8)

    /// The 13 fast_turn fields (FA0-1).
    static let fastTurnKeys: Set<String> = [
        "path", "preamble", "s_to_card_ms", "s_to_answer_ms", "eos_to_answer_ms", "fire_before_s_ms", "spec_ms",
        "server_ms", "provider", "transcript_ms", "first_delta_lead_ms", "query_len", "freshness",
    ]

    /// A number, a bool, null or a code (pipeline_report's CODE pattern), never text.
    static func isNumberBoolOrCode(_ value: JSONValue) -> Bool {
        switch value {
        case .null, .bool, .int, .double: return true
        case .string(let s): return s.range(of: "^[a-z0-9][a-z0-9_.:-]{0,39}$", options: .regularExpression) != nil
        case .array, .object: return false
        }
    }

    /// One lookup turn on today's path, as the server and the router run it: he speaks (one voiced mic level, so the
    /// phone has its own end of speech), the transcription's delta and its completion, Aster's "Checking." and its
    /// quick_search call, the stubbed result, its card once the floor is free, the answer's create and then the answer's
    /// audio. Reused by FA1-5 and FA1-6 with fast answers off. `card` false (the harness started with the lens
    /// unavailable): the answer goes with no card, its result_card logged without a frame.
    private func scriptLookupTurn(_ h: FastTurnHarness, card: Bool = true) async {
        FastRouteStub.script.queue(.okWith(Self.closingBody))
        h.server(.speechStarted(itemId: "item_fa", audioStartMs: nil))
        h.voiced()
        h.server(.speechStopped(itemId: "item_fa", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_fa"))
        h.server(.inputTranscriptDelta(itemId: "item_fa", delta: "Aster, what time does"))
        h.server(.inputTranscriptCompleted(itemId: "item_fa", transcript: "Aster, what time does the bench cafe close today?"))
        h.server(.outputTranscriptDelta(responseId: "resp_fa", delta: "Checking."))
        let call = RealtimeFunctionCall(callId: "call_fa", name: AsterTool.quickSearch.rawValue,
                                        arguments: #"{"query":"\#(Self.lookupQuery)","label":"Bench hours"}"#,
                                        itemId: nil, responseId: "resp_fa")
        h.server(.functionCallArgumentsDone(call))
        h.server(.responseDone(responseId: "resp_fa", status: "completed", functionCalls: [call]))
        await until("the stubbed result is in") { !h.records("quick_result").isEmpty }
        h.passSpeechGrace()
        h.tick()
        await until(card ? "the answer's create went and its card is up" : "the answer's create went, with no card") {
            !h.creates.isEmpty && !h.records("result_card").isEmpty
        }
        if card {
            XCTAssertNotNil(h.records("result_card").last?.data["frame_id"]?.stringValue, "the card was sent")
        } else {
            XCTAssertEqual(h.records("result_card").last?.data["frame_id"], .null, "no card was sent")
        }
        h.server(.responseCreated(responseId: "resp_answer"))
        h.server(.outputAudioBufferStarted(responseId: "resp_answer"))
    }

    /// A lookup whose search runs and never answers: the model's quick_search call (its arguments received
    /// `calledSecondsAgo` before now) and its response's done, which starts the search; the stub holds the request.
    private func startHeldLookup(_ h: FastTurnHarness, callId: String, calledSecondsAgo: Double) async {
        FastRouteStub.script.queue(.hold)
        let call = RealtimeFunctionCall(callId: callId, name: AsterTool.quickSearch.rawValue,
                                        arguments: #"{"query":"\#(Self.lookupQuery)"}"#, itemId: nil, responseId: "resp_held")
        h.server(.responseCreated(responseId: "resp_held"))
        let calledAt = ProbeClock.monoNs() - UInt64(calledSecondsAgo * 1_000_000_000)
        h.conversation.handle(update: .server(.functionCallArgumentsDone(call), receivedMonoNs: calledAt))
        h.server(.responseDone(responseId: "resp_held", status: "completed", functionCalls: [call]))
        await until("its search started and is held") {
            !h.records("quick_start").isEmpty && FastRouteStub.script.heldCount == 1
        }
    }

    // MARK: TF-1: at most one earcon per lookup before the answer (critique A8)

    /// A tool-first lookup (nothing before the call) whose answer is not in hand at 1.2 s, here a miss: its search still
    /// runs. The thinking ack plays exactly once, at the first tick 1.2 s after his end of speech and not at 1.0 s, and
    /// the answer comes later with today's result chime (FA-D9). An early search still running when the model asks
    /// (FA1-5's in-flight adoption) is the same wait for the ack, with no chime and no create until it lands: the router's
    /// half is pinned in testInFlightAdoptionAwaitsAndDelivers, and this case through the controller (FA1-6, whose
    /// controller is the first to hand the router an adoption) in testToolFirstAdoptionKeepsOneEarcon.
    func testToolFirstAckOncePerLookup() async throws {
        let h = FastTurnHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.enforceFrameClock = false   // real seconds pass below, and the harness has no mic frames
        FastRouteStub.script.queue(.hold)
        let ended = toolFirstLookup(h, callId: "call_tf_miss", endedSecondsAgo: 1.0)
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.conversation.voiceState, .thinking)
        XCTAssertEqual(h.earcons.acks, 0, "no ack 1.0 s after his end of speech")
        // TF-1 follow-up: that tick came before the router ran the call, which holds the ack by itself; the 1.2 s delay
        // is checked again once it has.
        await until("the router has run its call") { !h.tools.batchRunning }
        h.conversation.debugTickForTests()
        XCTAssertLessThan(h.conversation.now - ended, LensTiming.ackDelay, "this tick is still before 1.2 s")
        XCTAssertEqual(h.earcons.acks, 0, "no ack before 1.2 s once the router has run the call")
        await until("its search is in flight") { FastRouteStub.script.heldCount == 1 }
        await until("1.2 s after his end of speech") { h.conversation.now - ended >= LensTiming.ackDelay + 0.05 }
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.earcons.acks, 1, "the ack at the first tick past 1.2 s: the one earcon before the answer")
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.earcons.acks, 1, "exactly once")

        FastRouteStub.script.releaseHeld()
        await until("the answer went, with its chime") { h.earcons.chimes == 1 && !h.creates.isEmpty }
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.earcons.lookupEarcons, [.ack, .result], "one ack while it ran, then today's chime with the answer")
        XCTAssertTrue(h.records("fast_ack_skipped").isEmpty, "the ack played: no skip line")
    }

    /// A tool-first lookup whose answer is in hand before 1.2 s (the stub answers at once, as an early search that has
    /// already landed will with FA1-5): it goes with today's result chime (FA-D9) and the ack never plays, so the chime is
    /// the one earcon before the answer. Also when r2's create gate holds the answer's create back: with personal quiet
    /// off the card goes up first, a phone line goes out meanwhile, and the answer's create waits behind it (phone_line).
    /// The chime alone stops the ack.
    func testNoAckAfterResultChime() async throws {
        // The default settings (personal quiet): the chime and the answer's create go together.
        let h = FastTurnHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.enforceFrameClock = false
        FastRouteStub.script.queue(.okWith(Self.closingBody))
        let ended = toolFirstLookup(h, callId: "call_tf_ready", endedSecondsAgo: 0.7)
        await until("the answer in hand went, with its chime and its create") {
            h.earcons.chimes == 1 && !h.creates.isEmpty
        }
        await until("1.2 s after his end of speech") { h.conversation.now - ended >= LensTiming.ackDelay + 0.05 }
        h.conversation.debugTickForTests()
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.earcons.lookupEarcons, [.result], "the chime and no ack")
        XCTAssertEqual(h.records("fast_ack_skipped").map(\.data), [["why": "result_chime"]],
                       "TF-1 follow-up: one skip line for the turn (two ticks), codes only")

        // Personal quiet off: the card first, then the chime and the create. A phone line goes out while the card is on
        // its way, so the answer's create waits behind it.
        let held = FastTurnHarness()
        await held.start()
        defer { held.cleanUp() }
        held.conversation.enforceFrameClock = false
        held.conversation.experience.personalQuiet = false
        held.tools.debugDeliveriesRunningForTests = 1   // the answer waits until the test lets its delivery start
        FastRouteStub.script.queue(.okWith(Self.closingBody))
        let heldEnded = toolFirstLookup(held, callId: "call_tf_held", endedSecondsAgo: 0.7)
        await until("its answer is in hand") { !held.records("quick_result").isEmpty }
        held.tools.debugDeliveriesRunningForTests = 0
        held.tick()   // the delivery starts: its card is on its way
        held.tools.speak("Camera's still off.", reason: "camera_perm")
        XCTAssertTrue(held.tools.phoneLineInFlight, "a phone line went out while the card was on its way")
        await until("the chime played") { held.earcons.chimes == 1 }
        XCTAssertEqual(held.records("tool_create_deferred").last?.data["why"]?.stringValue, "phone_line",
                       "the answer's create waits behind the phone line")
        XCTAssertEqual(held.creates.count, 1, "only the phone line's create went")
        XCTAssertNil(held.tools.lastResultCreateAt, "no create has carried the answer yet")
        await until("1.2 s after his end of speech") { held.conversation.now - heldEnded >= LensTiming.ackDelay + 0.05 }
        held.conversation.debugTickForTests()
        held.conversation.debugTickForTests()
        XCTAssertTrue(held.tools.phoneLineInFlight, "the line is still on its way")
        XCTAssertEqual(held.earcons.lookupEarcons, [.result], "the chime and no ack")
        XCTAssertEqual(held.records("fast_ack_skipped").map(\.data), [["why": "result_chime"]],
                       "the chime skipped it, though its create waits")
    }

    /// A create that carries a result counts too, with no chime of its own: a redelivery's create (`redeliverOne` sends
    /// the result's create and plays no chime), sent after his end of speech while this turn's own search still runs, is
    /// an answer on its way, so no ack at 1.2 s. A create that carries no result (a plain one) is not noted.
    func testNoAckAfterAResultCreateWithoutAChime() async throws {
        let h = FastTurnHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.enforceFrameClock = false
        FastRouteStub.script.queue(.hold)
        let ended = toolFirstLookup(h, callId: "call_tf_running", endedSecondsAgo: 0.7)
        await until("its search is in flight") { FastRouteStub.script.heldCount == 1 }
        h.tools.respond(reason: "synthetic_plain")
        XCTAssertEqual(h.creates.count, 1, "a plain create went")
        XCTAssertNil(h.tools.lastResultCreateAt, "it carries no result, so it is not noted")
        h.tools.requestResponse(reason: "result_redelivery", instructions: nil,
                                delivery: ResultDelivery(kind: .quick, callId: "call_tf_owed", query: Self.lookupQuery))
        XCTAssertEqual(h.creates.count, 2, "the result's create went")
        let noted = try XCTUnwrap(h.tools.lastResultCreateAt, "a create that carries a result is noted")
        XCTAssertGreaterThanOrEqual(noted, ended, "after his end of speech")
        XCTAssertEqual(h.earcons.chimes, 0, "with no chime")
        await until("1.2 s after his end of speech") { h.conversation.now - ended >= LensTiming.ackDelay + 0.05 }
        h.conversation.debugTickForTests()
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.earcons.acks, 0, "an answer is on its way: no ack")
        XCTAssertEqual(h.records("fast_ack_skipped").map(\.data), [["why": "result_create"]],
                       "TF-1 follow-up: its create skipped it, logged once")
    }

    /// The rule's reference is this turn's end of speech. The router never clears its two times, so an earlier lookup's
    /// chime and create are still there when he asks again, and they never take the later lookup's ack. Lookup 1 is
    /// answered at once (its chime and its create) and its answer is spoken; about a second later he asks again (another
    /// query, its search still running), and the ack plays once past 1.2 s while the router's times are still lookup 1's.
    func testALaterLookupKeepsItsAck() async throws {
        let h = FastTurnHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.enforceFrameClock = false
        FastRouteStub.script.queue(.okWith(Self.closingBody))
        _ = toolFirstLookup(h, callId: "call_tf_first", endedSecondsAgo: 0.7)
        await until("lookup 1's answer went, with its chime and its create") { h.earcons.chimes == 1 && !h.creates.isEmpty }
        // Lookup 1's answer is spoken and done.
        h.server(.responseCreated(responseId: "resp_tf_first_answer"))
        h.server(.outputTranscriptDelta(responseId: "resp_tf_first_answer", delta: "The bench cafe closes at 5 pm today."))
        h.server(.responseDone(responseId: "resp_tf_first_answer", status: "completed", functionCalls: []))
        let firstChime = try XCTUnwrap(h.tools.lastResultEarconAt)
        let firstCreate = try XCTUnwrap(h.tools.lastResultCreateAt)
        try? await Task.sleep(nanoseconds: 1_000_000_000)

        FastRouteStub.script.queue(.hold)
        let ended = toolFirstLookup(h, callId: "call_tf_later", query: "bench cafe opening time tomorrow", endedSecondsAgo: 0.1)
        XCTAssertLessThan(max(firstChime, firstCreate), ended, "lookup 1's chime and create came before his new question ended")
        await until("the later search is in flight") { FastRouteStub.script.heldCount == 1 }
        await until("1.2 s after his later end of speech") { h.conversation.now - ended >= LensTiming.ackDelay + 0.05 }
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.tools.lastResultEarconAt, firstChime, "no new chime: the router's time is still lookup 1's")
        XCTAssertEqual(h.tools.lastResultCreateAt, firstCreate, "no new result create: still lookup 1's")
        XCTAssertEqual(h.earcons.lookupEarcons, [.result, .ack], "lookup 1's chime, then the later lookup's one ack")
        FastRouteStub.script.releaseHeld()
    }

    // MARK: TF-1 follow-up: no ack while the answer is on its way, before its chime or its create is noted

    /// Case (a) of the skeptic's should-fix. With personal quiet off an answer in hand goes lens-first: its card is sent
    /// first (an image waits up to `LensImagePolicy.cardWait`), and only then do its chime and its create go
    /// (deliverQuick's lens-first branch; deliverCombined, deliverQuickGroup's compare card and deliverSearch the same
    /// way). The answer is on its way meanwhile: no ack at the 1.2 s tick while its card is still being sent, then the
    /// chime, the one earcon before the answer.
    func testNoAckWhileTheAnswersCardIsOnItsWay() async throws {
        let h = FastTurnHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.enforceFrameClock = false
        h.conversation.experience.personalQuiet = false
        h.display.debugHoldCardSendsForTests = true   // the card's send waits for the test
        FastRouteStub.script.queue(.okWith(Self.closingBody))
        let ended = toolFirstLookup(h, callId: "call_tf_card", endedSecondsAgo: 0.7)
        await until("its answer is in hand and its card is being sent") { h.display.debugHeldSendCountForTests == 1 }
        XCTAssertTrue(h.tools.deliveryRunning, "its delivery runs while the card is sent")
        XCTAssertEqual(h.earcons.chimes, 0, "the chime waits for the card")
        XCTAssertTrue(h.creates.isEmpty, "so does the answer's create")
        await until("1.2 s after his end of speech") { h.conversation.now - ended >= LensTiming.ackDelay + 0.05 }
        h.conversation.debugTickForTests()
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.earcons.acks, 0, "the answer is on its way: no ack while its card is sent")
        XCTAssertTrue(h.records("fast_ack_skipped").isEmpty, "a wait is no skip: no line yet")
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await until("the card went up, then the chime and the answer's create") { h.earcons.chimes == 1 && !h.creates.isEmpty }
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.earcons.lookupEarcons, [.result], "the chime and no ack")
        XCTAssertEqual(h.records("fast_ack_skipped").map(\.data), [["why": "result_chime"]],
                       "then the chime skipped it, logged once")
    }

    /// Case (b) of the skeptic's should-fix. The model's call can land after 1.2 s, and the ticker can beat after its
    /// arguments are done and before the router runs it: while its response is still open, and between that response's
    /// done and the router's start of its calls. An answer in hand would land the moment the call runs (FA1-5's ready
    /// adoption; here the stub answers at once), so the ack waits until the router has run the call: then the chime with
    /// the answer, and no ack. A miss whose call lands late keeps its one ack, at the first tick once the router has
    /// started its search.
    func testNoAckBeforeTheRouterRunsALateCall() async throws {
        // The answer is in hand the moment the call runs.
        let h = FastTurnHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.enforceFrameClock = false
        FastRouteStub.script.queue(.okWith(Self.closingBody))
        let call = lookupCall("call_tf_late")
        _ = toolFirstCall(h, call, endedSecondsAgo: 1.3)
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.earcons.acks, 0, "the call's response is still open: no ack")
        h.server(.responseDone(responseId: "resp_call_tf_late", status: "completed", functionCalls: [call]))
        XCTAssertTrue(h.tools.batchRunning, "the router has not run the call yet")
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.earcons.acks, 0, "the router has not run the call yet: no ack")
        await until("the answer went, with its chime and its create") { h.earcons.chimes == 1 && !h.creates.isEmpty }
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.earcons.lookupEarcons, [.result], "the chime and no ack")

        // A miss: its search runs.
        let miss = FastTurnHarness()
        await miss.start()
        defer { miss.cleanUp() }
        miss.conversation.enforceFrameClock = false
        FastRouteStub.script.queue(.hold)
        let missed = lookupCall("call_tf_late_miss")
        _ = toolFirstCall(miss, missed, endedSecondsAgo: 1.3)
        miss.conversation.debugTickForTests()
        XCTAssertEqual(miss.earcons.acks, 0, "its response is still open: no ack yet")
        miss.server(.responseDone(responseId: "resp_call_tf_late_miss", status: "completed", functionCalls: [missed]))
        await until("its search is in flight") { FastRouteStub.script.heldCount == 1 }
        XCTAssertFalse(miss.tools.batchRunning, "the router has run the call")
        miss.conversation.debugTickForTests()
        XCTAssertEqual(miss.earcons.acks, 1, "the router has started its search: the one ack")
        FastRouteStub.script.releaseHeld()
        await until("the answer went, with its chime") { miss.earcons.chimes == 1 && !miss.creates.isEmpty }
        miss.conversation.debugTickForTests()
        XCTAssertEqual(miss.earcons.lookupEarcons, [.ack, .result], "one ack while it ran, then today's chime with the answer")
    }

    /// The wait is for this turn's lookup call only: an earlier turn's never holds a later turn's ack, even while the
    /// router is still running that later turn's own calls. Lookup 1 is answered; about a second later a show_card turn
    /// (no preamble) has its card's send still waiting at 1.2 s, so its calls are still running, and it gets today's ack.
    func testAnEarlierLookupNeverHoldsALaterTurnsAck() async throws {
        let h = FastTurnHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.enforceFrameClock = false
        FastRouteStub.script.queue(.okWith(Self.closingBody))
        _ = toolFirstLookup(h, callId: "call_tf_before", endedSecondsAgo: 0.7)
        await until("lookup 1's answer went, with its chime and its create") { h.earcons.chimes == 1 && !h.creates.isEmpty }
        h.server(.responseCreated(responseId: "resp_tf_before_answer"))
        h.server(.outputTranscriptDelta(responseId: "resp_tf_before_answer", delta: "The bench cafe closes at 5 pm today."))
        h.server(.responseDone(responseId: "resp_tf_before_answer", status: "completed", functionCalls: []))
        try? await Task.sleep(nanoseconds: 1_000_000_000)

        h.display.debugHoldCardSendsForTests = true
        let card = RealtimeFunctionCall(callId: "call_tf_card_turn", name: AsterTool.showCard.rawValue,
                                        arguments: #"{"kind":"list","title":"Packing","items":[{"text":"Passport"},{"text":"Charger"}]}"#,
                                        itemId: nil, responseId: "resp_call_tf_card_turn")
        let ended = toolFirstCall(h, card, endedSecondsAgo: 0.1)
        h.server(.responseDone(responseId: "resp_call_tf_card_turn", status: "completed", functionCalls: [card]))
        await until("its card's send waits") { h.display.debugHeldSendCountForTests == 1 }
        await until("1.2 s after his later end of speech") { h.conversation.now - ended >= LensTiming.ackDelay + 0.05 }
        XCTAssertTrue(h.tools.batchRunning, "the router is still running the show_card turn's calls")
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.earcons.lookupEarcons, [.result, .ack], "lookup 1's chime, then the later turn's one ack")
        h.display.debugAnswerHeldSendsForTests(ok: true)
    }

    /// The wait is for the lookup call's own response only. Once the router has run the call (a miss, its search
    /// running), another response open in the same turn before its first word leaves the ack to today's rule: it plays
    /// at the first tick past 1.2 s.
    func testTheWaitIsForTheLookupCallsOwnResponse() async throws {
        let h = FastTurnHarness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.enforceFrameClock = false
        FastRouteStub.script.queue(.hold)
        let ended = toolFirstLookup(h, callId: "call_tf_other", endedSecondsAgo: 0.7)
        await until("its search is in flight") { FastRouteStub.script.heldCount == 1 }
        h.server(.responseCreated(responseId: "resp_tf_other_open"))
        XCTAssertTrue(h.conversation.responseActive, "another response is open, before its first word")
        await until("1.2 s after his end of speech") { h.conversation.now - ended >= LensTiming.ackDelay + 0.05 }
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.earcons.acks, 1, "today's one ack: the lookup call's own response is done and the router ran it")
        FastRouteStub.script.releaseHeld()
    }

    /// One tool-first lookup turn (ASTER_TOOL_FIRST=quick: nothing is said before the call): he speaks and his speech
    /// ended `endedSecondsAgo` before now; the model's response, created now, is only the quick_search call (for `query`),
    /// and its done starts the search (the stub's next reply answers it). The follow-up window opened 5 s before his
    /// speech ended, so the turn is addressed with its times in the past. Returns the end of his speech (the ack's
    /// reference).
    private func toolFirstLookup(_ h: FastTurnHarness, callId: String, query: String = FastAnswersHostTests.lookupQuery,
                                 endedSecondsAgo ended: Double) -> Double {
        let call = lookupCall(callId, query: query)
        let end = toolFirstCall(h, call, endedSecondsAgo: ended)
        h.server(.responseDone(responseId: "resp_" + callId, status: "completed", functionCalls: [call]))
        return end
    }

    /// The same turn up to the call: he speaks, his speech ended `endedSecondsAgo` before now, and the model's response
    /// (created now) streams `call`, its arguments done now; the response is still open. Returns the end of his speech.
    private func toolFirstCall(_ h: FastTurnHarness, _ call: RealtimeFunctionCall, endedSecondsAgo ended: Double) -> Double {
        let nowNs = ProbeClock.monoNs()
        let ago = { (seconds: Double) -> UInt64 in nowNs - UInt64(seconds * 1_000_000_000) }
        h.conversation.addressing.asterFinishedSpeaking(at: Double(ago(ended + 5)) / 1e9)
        let item = "item_" + call.callId
        h.conversation.handle(update: .server(.speechStarted(itemId: item, audioStartMs: nil), receivedMonoNs: ago(ended + 0.7)))
        h.conversation.handle(update: .server(.speechStopped(itemId: item, audioEndMs: nil), receivedMonoNs: ago(ended)))
        h.server(.responseCreated(responseId: call.responseId ?? "resp_" + call.callId))
        h.server(.functionCallArgumentsDone(call))
        return Double(ago(ended)) / 1e9
    }

    /// The model's quick_search call for `query` (synthetic), in its response "resp_<callId>".
    private func lookupCall(_ callId: String, query: String = FastAnswersHostTests.lookupQuery) -> RealtimeFunctionCall {
        RealtimeFunctionCall(callId: callId, name: AsterTool.quickSearch.rawValue,
                             arguments: #"{"query":"\#(query)","label":"Bench hours"}"#, itemId: nil, responseId: "resp_" + callId)
    }

    // MARK: FA1-5: the router adopts a speculative search (claim, adopt, no banner for an answer in hand, cancel together)

    /// An answer in hand when the model asks: the call claims the item its response answers, then adopts the spec and uses
    /// its answer at once. The adopt seam gets the call's own response id and the model's query, which tie the adoption
    /// to his item and his words (FA1-6's match). One API call (the spec's own: the model's query is never sent),
    /// quick_start and quick_result say spec ready, no work banner on the lens and no .started status line. The answer
    /// goes out as today, with its card, today's result chime (FA-D9) and one create, and is stored under the model's
    /// query, its board line done.
    func testReadySpecAdoptedWithoutASecondCall() async throws {
        let h = SpecRouterHarness()
        await h.start()
        defer { h.cleanUp() }
        let answer = try await h.api.quickSearch(query: spoken, timeZone: zone, place: nil, speculative: true)
        h.clock.advance(to: 1002)   // past the pacer's 1.05 s: a real call now would go out at once
        h.owner.flags.fastAnswers = true
        h.owner.adoption = SpecAdoptionHandle(specId: 7, query: spoken, firedAt: h.tools.now - 1.2,
                                              state: .ready(answer, arrivedAt: h.tools.now - 0.4))
        h.modelCall("call_ready", query: modelQuery)
        await until("the answer in hand went, with its card and its create") {
            !h.owner.creates.isEmpty && !h.records("result_card").isEmpty
        }

        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1"], "one API call: the spec's own")
        XCTAssertEqual(h.owner.seams, ["claim resp_call_ready", "adopt call_ready resp_call_ready \(modelQuery)"],
                       "the item is claimed, then the call adopts with its own response and the model's query")
        XCTAssertEqual(h.records("quick_start").map { $0.data["spec"] }, [.string("ready")])
        XCTAssertEqual(h.records("quick_result").map { $0.data["spec"] }, [.string("ready")])
        XCTAssertFalse(h.owner.work.contains { $0?.taskId == "call_ready" }, "no work banner for an answer in hand")
        XCTAssertFalse(h.records("lens_work").contains { $0.data["task_id"] == .string("call_ready") }, "the lens drew none")
        XCTAssertFalse(h.lens.hasWorkSlot)
        XCTAssertFalse(h.owner.started("call_ready"), "no .started status line (nor its Live Activity)")
        XCTAssertNotNil(h.records("result_card").last?.data["frame_id"]?.stringValue, "its card went up")
        XCTAssertEqual(h.owner.injected.filter { $0.contains(Self.flatWhiteAnswer) }.count, 1, "the quoted answer is the spec's")
        XCTAssertEqual(h.owner.played.filter { $0 == .result }.count, 1, "today's result chime")
        XCTAssertEqual(h.owner.creates.count, 1)
        XCTAssertEqual(h.tools.taskResults.get("call_ready", now: h.tools.now), .answer(query: modelQuery, result: answer),
                       "stored under the model's query (task_result, Open, the journal)")
        XCTAssertEqual(h.tools.board.task(id: "call_ready")?.state, .done)
        XCTAssertTrue(h.records("fast_fallback").isEmpty)
    }

    /// A spec still running when the model asks: the call waits for it with no request of its own, under today's banner
    /// and status line, with nothing yet that would stop the thinking ack (no chime, no create, no delivery: TF-1 plays
    /// it as for a miss), and it keeps the rest of its timeline (the spec's age taken off). When the spec lands, its
    /// answer is delivered: one API call in all.
    func testInFlightAdoptionAwaitsAndDelivers() async throws {
        let h = SpecRouterHarness()
        await h.start()
        defer { h.cleanUp() }
        let spec = await heldSpec(h)
        h.clock.advance(to: 1002)
        h.owner.flags.fastAnswers = true
        h.owner.adoption = SpecAdoptionHandle(specId: 8, query: spoken, firedAt: h.tools.now - 1.0, state: .inFlight(spec))
        h.modelCall("call_wait", query: modelQuery)
        await until("the call's search began and the router has run the call") {
            !h.records("quick_start").isEmpty && !h.tools.batchRunning
        }
        XCTAssertEqual(h.records("quick_start").map { $0.data["spec"] }, [.string("inflight")])
        XCTAssertEqual(h.owner.seams, ["claim resp_call_wait", "adopt call_wait resp_call_wait \(modelQuery)"],
                       "claimed, then adopted with the call's own response and the model's query")
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(FastRouteStub.script.seen.count, 1, "only the spec's request: the call waits for it")
        XCTAssertTrue(h.owner.started("call_wait"), "today's status line while it waits")
        XCTAssertTrue(h.owner.work.contains { $0?.taskId == "call_wait" }, "and today's banner")
        XCTAssertNil(h.tools.lastResultEarconAt, "no chime yet")
        XCTAssertNil(h.tools.lastResultCreateAt, "no result create yet")
        XCTAssertFalse(h.tools.deliveryRunning)
        XCTAssertTrue(h.owner.creates.isEmpty)
        let window = try XCTUnwrap(h.tools.working(now: h.tools.now)?.window, "the call is working")
        XCTAssertEqual(window, QuickDeadline.phoneTimeout(query: modelQuery) - 1.0, accuracy: 0.5,
                       "the rest of the call's timeline: the normal deadline minus the spec's age")

        FastRouteStub.script.releaseHeld()
        await until("the spec's answer went") { !h.owner.creates.isEmpty && !h.records("result_card").isEmpty }
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1"], "one API call in all: the spec's")
        XCTAssertEqual(h.owner.injected.filter { $0.contains(Self.flatWhiteAnswer) }.count, 1, "delivered from the spec's answer")
        XCTAssertEqual(h.records("quick_result").map { $0.data["spec"] }, [.string("inflight")])
        XCTAssertEqual(h.records("quick_result").last?.data["ok"], .bool(true))
        XCTAssertTrue(h.records("fast_fallback").isEmpty)
        let landed = await spec.value
        XCTAssertNotNil(landed.result)
    }

    /// A spec still running whose request then fails (its connection is lost: transport): the model's query runs once,
    /// today's request (fast_fallback why transport), and its answer is the call's. Two calls, the second with the model's
    /// query. When that fallback fails too, its error is the call's own outcome, today's failure path, and nothing runs a
    /// third time.
    func testInFlightTransportErrorFallsBackOnce() async throws {
        let h = SpecRouterHarness()
        await h.start()
        defer { h.cleanUp() }
        let spec = await heldSpec(h)
        h.clock.advance(to: 1002)
        h.owner.flags.fastAnswers = true
        h.owner.adoption = SpecAdoptionHandle(specId: 9, query: spoken, firedAt: h.tools.now - 0.9, state: .inFlight(spec))
        h.modelCall("call_fb", query: modelQuery)
        await until("the call waits for the spec") { !h.records("quick_start").isEmpty && !h.tools.batchRunning }
        FastRouteStub.script.queue(.okWith(Self.closingBody))   // the fallback's own answer
        FastRouteStub.script.releaseHeld(with: .drop)
        await until("the fallback's answer went") { !h.owner.creates.isEmpty && !h.records("result_card").isEmpty }
        let failed = await spec.value
        XCTAssertEqual(failed.error, "transport")
        let seen = FastRouteStub.script.seen
        XCTAssertEqual(seen.map(\.spec), ["1", nil], "two calls: the spec's, then the model's own")
        XCTAssertEqual(seen.last?.body?["query"]?.stringValue, modelQuery, "the second with the model's query")
        XCTAssertEqual(seen.last?.asterHeaders, ["x-aster-device"], "today's request")
        XCTAssertEqual(h.records("fast_fallback").map(\.data), [["call_id": "call_fb", "spec": 9, "why": "transport"]])
        XCTAssertEqual(h.owner.injected.filter { $0.contains(Self.closingAnswer) }.count, 1, "delivered from the fallback")
        XCTAssertEqual(h.records("quick_result").last?.data["ok"], .bool(true))
        XCTAssertEqual(h.owner.problemCards, 0, "no failure card")

        // The fallback fails too: today's failure path, with no third request and no second fast_fallback.
        let f = SpecRouterHarness()
        await f.start()
        defer { f.cleanUp() }
        let doomed = await heldSpec(f)
        f.clock.advance(to: 1002)
        f.owner.flags.fastAnswers = true
        f.owner.adoption = SpecAdoptionHandle(specId: 10, query: spoken, firedAt: f.tools.now - 0.9, state: .inFlight(doomed))
        f.modelCall("call_fb2", query: modelQuery)
        await until("the call waits for the spec") { !f.records("quick_start").isEmpty && !f.tools.batchRunning }
        FastRouteStub.script.queue(.refuse(status: 500, code: "upstream_error"))
        FastRouteStub.script.releaseHeld(with: .drop)
        await until("the failure went") { f.owner.problemCards == 1 && !f.records("quick_delivered").isEmpty }
        _ = await doomed.value
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1", nil], "no third request")
        XCTAssertEqual(f.records("fast_fallback").map(\.data), [["call_id": "call_fb2", "spec": 10, "why": "transport"]])
        XCTAssertEqual(f.records("quick_delivered").last?.data["error"], .string("upstream_error"),
                       "the fallback's error is the call's own outcome")
        XCTAssertEqual(f.owner.played.filter { $0 == .problem }.count, 1, "today's failure earcon")
    }

    /// A4: a spec still running whose answer comes back unsure hides the model's better query, so the model's query runs
    /// once (fast_fallback why unsure) and its answer is the call's. When both queries have the same key
    /// (`DroppedToolRerun.key`), a second search would ask the same thing: the unsure answer is delivered as it is.
    func testInFlightUnsureRerunsUnlessSameKey() async throws {
        let h = SpecRouterHarness()
        await h.start()
        defer { h.cleanUp() }
        let spec = await heldSpec(h)
        h.clock.advance(to: 1002)
        h.owner.flags.fastAnswers = true
        XCTAssertNotEqual(DroppedToolRerun.key(spoken), DroppedToolRerun.key(modelQuery))
        h.owner.adoption = SpecAdoptionHandle(specId: 11, query: spoken, firedAt: h.tools.now - 0.8, state: .inFlight(spec))
        h.modelCall("call_unsure", query: modelQuery)
        await until("the call waits for the spec") { !h.records("quick_start").isEmpty && !h.tools.batchRunning }
        FastRouteStub.script.queue(.ok)   // the model's own query: a sure answer
        FastRouteStub.script.releaseHeld(with: .okWith(Self.unsureBody))
        await until("the rerun's answer went") { !h.owner.creates.isEmpty && !h.records("result_card").isEmpty }
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1", nil], "the model's query ran once")
        XCTAssertEqual(FastRouteStub.script.seen.last?.body?["query"]?.stringValue, modelQuery)
        XCTAssertEqual(h.records("fast_fallback").map(\.data), [["call_id": "call_unsure", "spec": 11, "why": "unsure"]])
        XCTAssertEqual(h.owner.injected.filter { $0.contains(Self.flatWhiteAnswer) }.count, 1, "the rerun's sure answer")
        XCTAssertFalse(h.owner.injected.contains { $0.contains(Self.unsureAnswer) }, "not the spec's unsure one")

        // The same key: delivered as it is, with no second search.
        let s = SpecRouterHarness()
        await s.start()
        defer { s.cleanUp() }
        let sameQuery = "Bench cafe, flat white price?"
        XCTAssertEqual(DroppedToolRerun.key(sameQuery), DroppedToolRerun.key(modelQuery))
        let same = await heldSpec(s, query: sameQuery)
        s.clock.advance(to: 1002)
        s.owner.flags.fastAnswers = true
        s.owner.adoption = SpecAdoptionHandle(specId: 12, query: sameQuery, firedAt: s.tools.now - 0.8, state: .inFlight(same))
        s.modelCall("call_same", query: modelQuery)
        await until("the call waits for the spec") { !s.records("quick_start").isEmpty && !s.tools.batchRunning }
        FastRouteStub.script.releaseHeld(with: .okWith(Self.unsureBody))
        await until("the unsure answer went") { !s.owner.creates.isEmpty && !s.records("quick_delivered").isEmpty }
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1"], "no second search")
        XCTAssertTrue(s.records("fast_fallback").isEmpty)
        XCTAssertEqual(s.owner.injected.filter { $0.contains(Self.unsureAnswer) }.count, 1, "the spec's unsure answer as it is")
        XCTAssertEqual(s.records("quick_result").last?.data["unsure"], .bool(true))
    }

    /// Risk 7 and A5: "cancel that" while the call waits for an adopted spec cancels the call's task, and the spec's
    /// request with it. No second request, no fast_fallback, no failure card, and every unadopted spec ends with the
    /// cancel (cancel_cmd). The router's cancelAll (a reconnect, the conversation's end) ends one the same way, and every
    /// spec with it (end).
    func testCancelledAdoptionNeverFallsBack() async throws {
        let h = SpecRouterHarness()
        await h.start()
        defer { h.cleanUp() }
        let spec = await heldSpec(h)
        h.clock.advance(to: 1002)   // a fallback search, were there one, would go out at once
        h.owner.flags.fastAnswers = true
        h.owner.adoption = SpecAdoptionHandle(specId: 13, query: spoken, firedAt: h.tools.now - 0.5, state: .inFlight(spec))
        h.modelCall("call_cancel", query: modelQuery)
        await until("the call waits for the spec") { !h.records("quick_start").isEmpty && !h.tools.batchRunning }
        XCTAssertTrue(h.tools.cancelSearch(source: "voice"), "\"cancel that\" cancels the call")
        await until("the spec's request was cancelled with it") { FastRouteStub.script.heldCount == 0 }
        FastRouteStub.script.releaseHeld()   // (nothing is held when the cancel reached it)
        let cancelled = await spec.value
        XCTAssertEqual(cancelled.error, "cancelled", "the spec's own request was cancelled")
        try? await Task.sleep(nanoseconds: 300_000_000)   // the call's task has resumed and stopped
        XCTAssertEqual(FastRouteStub.script.seen.count, 1, "no second request")
        XCTAssertEqual(h.clock.waiting, [], "and none waiting on the pacer")
        XCTAssertTrue(h.records("fast_fallback").isEmpty, "no fast_fallback")
        XCTAssertEqual(h.owner.problemCards, 0, "no failure card")
        XCTAssertFalse(h.owner.played.contains(.problem))
        XCTAssertTrue(h.records("quick_result").isEmpty, "the call took no outcome")
        XCTAssertTrue(h.owner.creates.isEmpty, "nothing asks the model to speak")
        XCTAssertEqual(h.records("quick_cancel").map { $0.data["reason"] }, [.string("voice")])
        XCTAssertEqual(h.owner.seams.last, "cancel_all cancel_cmd", "every unadopted spec ends with the cancel")

        // The router's cancelAll: the same, and every spec ends (end).
        let e = SpecRouterHarness()
        await e.start()
        defer { e.cleanUp() }
        let ended = await heldSpec(e)
        e.clock.advance(to: 1002)
        e.owner.flags.fastAnswers = true
        e.owner.adoption = SpecAdoptionHandle(specId: 14, query: spoken, firedAt: e.tools.now - 0.5, state: .inFlight(ended))
        e.modelCall("call_end", query: modelQuery)
        await until("the call waits for the spec") { !e.records("quick_start").isEmpty && !e.tools.batchRunning }
        e.tools.cancelAll()
        await until("the spec's request was cancelled with it") { FastRouteStub.script.heldCount == 0 }
        FastRouteStub.script.releaseHeld()
        let endedOutcome = await ended.value
        XCTAssertEqual(endedOutcome.error, "cancelled")
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(FastRouteStub.script.seen.count, 1, "no second request")
        XCTAssertTrue(e.records("fast_fallback").isEmpty)
        XCTAssertEqual(e.owner.problemCards, 0)
        XCTAssertEqual(e.owner.seams.last, "cancel_all end", "every spec ends with the router's tasks")
    }

    /// "Cancel that" with no lookup of the router's running still ends every unadopted spec (cancel_cmd): a spec is the
    /// phone's own search for what he has just called off. cancelSearch still reports that it cancelled nothing, and
    /// nothing is told to the model. The router passes the cancel on whatever the switch says (the controller's book,
    /// FA1-6, holds no spec with it off).
    func testCancelWithNothingRunningStillEndsUnadoptedSpecs() async throws {
        let h = SpecRouterHarness()
        await h.start()
        defer { h.cleanUp() }
        XCTAssertFalse(h.tools.cancelSearch(source: "voice"), "no lookup was running")
        XCTAssertEqual(h.owner.seams, ["cancel_all cancel_cmd"], "the unadopted specs end all the same")
        XCTAssertTrue(h.records("quick_cancel").isEmpty)
        XCTAssertTrue(h.owner.sent.isEmpty, "nothing told to the model")
    }

    /// Critique C: an adopted search's sources carry the time its answer arrived, so the sources line says when the
    /// lookup ran. An answer in hand 5 s before the call: 5 s before the delivery. One still running when the model asked,
    /// delivered 1.5 s after it landed (the floor was busy): when it landed. A call that adopted nothing keeps today's
    /// call, which stamps the delivery's own time.
    func testAdoptedSourcesCarryTheSpecArrivalTime() async throws {
        let h = SpecRouterHarness()
        await h.start()
        defer { h.cleanUp() }
        let answer = try await h.api.quickSearch(query: spoken, timeZone: zone, place: nil, speculative: true)
        h.clock.advance(to: 1002)
        h.owner.flags.fastAnswers = true
        h.owner.adoption = SpecAdoptionHandle(specId: 15, query: spoken, firedAt: h.tools.now - 8,
                                              state: .ready(answer, arrivedAt: h.tools.now - 5))
        let asked = Date()
        h.modelCall("call_src", query: modelQuery)
        await until("the answer went") { !h.owner.creates.isEmpty && !h.records("result_card").isEmpty }
        XCTAssertEqual(h.owner.sourceUpdates.count, 1)
        let checked = try XCTUnwrap(h.owner.sourceUpdates.first ?? nil, "an adopted answer's sources carry their own time")
        XCTAssertEqual(checked.timeIntervalSince(asked), -5, accuracy: 0.5, "when the spec's answer arrived")
        XCTAssertEqual(h.lens.validationContext(now: h.tools.now).sourcesCheckedAt, checked, "the lens's sources line")

        let f = SpecRouterHarness()
        await f.start()
        defer { f.cleanUp() }
        let spec = await heldSpec(f)
        f.clock.advance(to: 1002)
        f.owner.flags.fastAnswers = true
        f.owner.floorFree = false
        f.owner.adoption = SpecAdoptionHandle(specId: 16, query: spoken, firedAt: f.tools.now - 0.5, state: .inFlight(spec))
        f.modelCall("call_src_wait", query: modelQuery)
        await until("the call waits for the spec") { !f.records("quick_start").isEmpty && !f.tools.batchRunning }
        FastRouteStub.script.releaseHeld()
        await until("its answer landed") { !f.records("quick_result").isEmpty }
        let landed = Date()
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertTrue(f.owner.creates.isEmpty, "the floor is busy: not delivered yet")
        f.owner.floorFree = true
        f.tools.tick()
        await until("delivered once the floor was free") { !f.owner.creates.isEmpty && !f.records("result_card").isEmpty }
        let checkedInFlight = try XCTUnwrap(f.owner.sourceUpdates.last ?? nil)
        XCTAssertEqual(checkedInFlight.timeIntervalSince(landed), 0, accuracy: 0.5, "when it landed, not when it was delivered")

        let t = SpecRouterHarness()
        await t.start()
        defer { t.cleanUp() }
        t.owner.flags.fastAnswers = true   // on, with nothing to adopt
        t.modelCall("call_src_today", query: modelQuery)
        await until("today's answer went") { !t.owner.creates.isEmpty && !t.records("result_card").isEmpty }
        XCTAssertEqual(t.owner.sourceUpdates, [nil], "today's call")
    }

    /// Critique E, the router's half: with fast answers off the router never asks for a spec, though one is there to
    /// adopt (an answer in hand), and FA0-2's recording of today's lookup holds exactly: the quick route's request and
    /// headers, the quick_* probes, what the app sends the model and the call's output. With fast answers on and nothing
    /// to adopt (a miss) the router asks, and the lookup is today's all the same. The router's owner is the stand-in with
    /// personal quiet on, the controller's default, so the answer takes the branch FA0-2 recorded.
    func testRouterFlagOffIsTodaysPath() async throws {
        let inHand = try XCTUnwrap(JSONValue.decode(FastRouteStub.okBody).flatMap(QuickSearchParser.parse))
        for (fastAnswers, adoption) in [(false, true), (true, false)] {
            let h = SpecRouterHarness()
            await h.start()
            defer { h.cleanUp() }
            h.owner.flags.personalQuiet = true
            h.owner.flags.fastAnswers = fastAnswers
            if adoption {
                h.owner.adoption = SpecAdoptionHandle(specId: 17, query: Self.lookupQuery, firedAt: h.tools.now - 1,
                                                      state: .ready(inHand, arrivedAt: h.tools.now - 0.5))
            }
            FastRouteStub.script.queue(.okWith(Self.closingBody))
            h.modelCall("call_fa", query: Self.lookupQuery)
            await until("today's answer went, with its card") { !h.owner.creates.isEmpty && !h.records("result_card").isEmpty }
            await until("its delivery was logged") { !h.records("quick_delivered").isEmpty }
            XCTAssertEqual(h.owner.seams.contains { $0.hasPrefix("adopt ") }, fastAnswers,
                           fastAnswers ? "on: the router asks" : "off: the router never asks for a spec")
            XCTAssertEqual(lookupBaseline(sends: h.owner.sent, log: h.log), Self.flagOffBaseline,
                           fastAnswers ? "a miss is today's lookup" : "the switch off is today's lookup")
            XCTAssertEqual(h.owner.sourceUpdates, [nil], "today's sources call")
        }
    }

    /// The schedule's fixed order in startQuick (critique B and leave-now's B12: cleanQuery, leave-now's phone answer, the
    /// same-query check, the board's admission, the claim, then the adoption): a call that begins no search claims
    /// nothing and adopts nothing, so no spec is spent on a call whose answer would then be lost. With the switch on and
    /// an answer in hand each time, a call that leave-now's maps answer, a repeat of the query already running (that same
    /// task) and a call the board refuses (three running already) make no seam call, start no search and send no
    /// request. FastAnswersWiringTests pins the same order in the source.
    func testACallThatBeginsNoSearchNeitherClaimsNorAdopts() async throws {
        let h = SpecRouterHarness()
        await h.start()
        defer { h.cleanUp() }
        let inHand = try XCTUnwrap(JSONValue.decode(FastRouteStub.okBody).flatMap(QuickSearchParser.parse))
        let ready = SpecAdoptionHandle(specId: 18, query: spoken, firedAt: h.tools.now - 1,
                                       state: .ready(inHand, arrivedAt: h.tools.now - 0.5))
        h.owner.flags.fastAnswers = true

        // Leave-now's maps answer a travel question about the trip ahead (synthetic).
        let travel = "bus from the bench cafe to the station"
        h.owner.leaveAnswers[travel] = LeaveSearchAnswer(output: ["status": "answered", "answer": "Leave at 8:40."],
                                                         why: "answered")
        h.owner.adoption = ready
        h.modelCall("call_leave", query: travel)
        await until("leave-now answered the call") { !h.records("leave_search_shortcut").isEmpty && !h.tools.batchRunning }
        XCTAssertEqual(h.owner.seams, [], "leave-now's answer: no claim, no adoption")

        // A repeat of the query already running is that task.
        h.owner.adoption = nil   // the first call adopts nothing (a miss): today's search, held
        FastRouteStub.script.queue(.hold)
        h.modelCall("call_first", query: modelQuery)
        await until("the first call's request is held") { FastRouteStub.script.heldCount == 1 && !h.tools.batchRunning }
        let first = ["claim resp_call_first", "adopt call_first resp_call_first \(modelQuery)"]
        XCTAssertEqual(h.owner.seams, first, "a call that begins a search claims, then asks")
        h.owner.adoption = ready
        h.modelCall("call_again", query: modelQuery)
        await until("the repeat joined the running check") {
            !h.records("quick_same_query").isEmpty && !h.tools.batchRunning
        }
        XCTAssertEqual(h.owner.seams, first, "the same query running: no claim, no adoption")

        // Three running (the board's cap): a fourth call is refused.
        h.owner.adoption = nil
        FastRouteStub.script.queue(.hold, .hold)
        h.modelCall("call_second", query: "bench cafe opening hours today")
        h.modelCall("call_third", query: "bench cafe oat milk price")
        await until("three requests are held") { FastRouteStub.script.heldCount == 3 && !h.tools.batchRunning }
        XCTAssertEqual(h.tools.board.running.count, TaskLimits.maxRunning)
        let running = h.owner.seams
        h.owner.adoption = ready
        h.modelCall("call_refused", query: "bench cafe wifi password")
        await until("the board refused it") { !h.records("task_refused").isEmpty && !h.tools.batchRunning }
        XCTAssertEqual(h.owner.seams, running, "a call the board refuses: no claim, no adoption")

        XCTAssertEqual(h.records("quick_start").map { $0.data["call_id"] },
                       [.string("call_first"), .string("call_second"), .string("call_third")], "three searches began")
        XCTAssertEqual(FastRouteStub.script.seen.count, 3, "and only they sent a request")
        h.tools.cancelAll()
        FastRouteStub.script.releaseHeld()
    }

    /// A spec still running, as FA1-6 runs one (`SpecOutcome.of` around the speculative request): its request is held
    /// by the stub until the test answers it.
    private func heldSpec(_ h: SpecRouterHarness, query: String? = nil) async -> Task<SpecOutcome, Never> {
        FastRouteStub.script.queue(.hold)
        let api = h.api, words = query ?? spoken, zone = self.zone
        let task = Task {
            await SpecOutcome.of { try await api.quickSearch(query: words, timeZone: zone, place: nil, speculative: true) }
        }
        await until("the spec's request is in flight") { FastRouteStub.script.heldCount == 1 }
        return task
    }

    /// The stub's answers (synthetic): `FastRouteStub.okBody`'s, `closingBody`'s and an unsure one.
    static let flatWhiteAnswer = "A flat white is £3.95 at the bench café."
    static let closingAnswer = "The bench café closes at 5 pm today."
    static let unsureAnswer = "Prices at the bench café could not be confirmed."
    static let unsureBody = Data("""
    {"answer":"Prices at the bench café could not be confirmed.","facts":[],
     "sources":[{"id":"s1","url":"https://example.com/menu","title":"Bench menu"}],
     "searched":true,"unsure":true,"model":"stub","elapsedMs":900}
    """.utf8)

    // MARK: FA1-6: the controller fires from his transcript, claims, adopts and cancels

    /// His words from the server's transcript fire one speculative quick search (X-Aster-Spec: 1, the detector's query
    /// with the model path's context, no other new header), and the model's quick_search for the same thing adopts it,
    /// with no second request. Still running when the model asks, the call waits for it (quick_start spec inflight,
    /// fast_turn path inflight); in hand when the model is slow, it is used at once (spec ready, path ready), and its
    /// sources line says when it arrived. Every fast_* row is codes, ids, counts, flags and ms only.
    func testTranscriptFiresSpecAndModelCallAdoptsIt() async throws {
        // Still running when the model asks.
        let h = await fastHarness()
        defer { h.cleanUp() }
        FastRouteStub.script.queue(.hold)
        h.spoke("item_fa")
        h.server(.responseCreated(responseId: "resp_fa"))
        h.heard("item_fa", Self.spokenLookup)
        await until("the spec's request is in flight") { FastRouteStub.script.heldCount == 1 }
        let context = h.conversation.toolRouterQuickContext()
        let sent = try XCTUnwrap(FastRouteStub.script.seen.first)
        XCTAssertEqual(sent.spec, "1", "X-Aster-Spec: 1")
        XCTAssertEqual(sent.asterHeaders, ["x-aster-device", "x-aster-spec"], "no other new header")
        XCTAssertEqual(sent.body, QuickSearchRequest.body(query: Self.spokenQuery, timeZone: context.timeZone,
                                                          place: context.place).map { JSONValue.object($0) },
                       "his words, cleaned, with the model path's context")
        h.modelAsks("call_fa", in: "resp_fa", query: Self.lookupQuery)
        await until("the call adopted the running spec") { !h.records("quick_start").isEmpty && !h.tools.batchRunning }
        XCTAssertEqual(h.records("quick_start").map { $0.data["spec"] }, [.string("inflight")])
        XCTAssertEqual(FastRouteStub.script.seen.count, 1, "the call waits for the spec: no request of its own")
        FastRouteStub.script.releaseHeld(with: .okWith(Self.closingBody))
        await answerHeard(h)
        XCTAssertEqual(FastRouteStub.script.seen.count, 1, "one request in all: the spec's")
        XCTAssertEqual(h.records("quick_result").map { $0.data["spec"] }, [.string("inflight")])
        XCTAssertEqual(h.sent.filter { if case .userText(let text) = $0 { return text.contains(Self.closingAnswer) }
                                       return false }.count, 1, "the spec's answer is the call's")
        XCTAssertEqual(h.records("fast_turn").map { $0.data["path"] }, [.string("inflight")])
        XCTAssertEqual(h.specRows.map(\.ev), ["fast_fire", "fast_adopt", "fast_result"])
        let fire = try XCTUnwrap(h.records("fast_fire").first?.data)
        XCTAssertEqual(fire["item"], .string("item_fa"))
        XCTAssertEqual(fire["source"], .string("server_final"))
        XCTAssertEqual(fire["conf"], .string("high"))
        XCTAssertEqual(fire["query_len"], .int(Self.spokenQuery.count))
        let adopt = try XCTUnwrap(h.records("fast_adopt").first?.data)
        XCTAssertEqual(adopt["call_id"], .string("call_fa"))
        XCTAssertEqual(adopt["spec"], fire["spec"])
        XCTAssertEqual(adopt["state"], .string("inflight"))
        XCTAssertEqual(adopt["reverse"], .int(100))
        XCTAssertEqual(adopt["same_item"], .bool(true), "the call answers the spec's own item")
        XCTAssertEqual(adopt["age_ms"], JSONValue.null, "still running")
        XCTAssertGreaterThanOrEqual(adopt["lead_ms"]?.intValue ?? -1, 0)
        let result = try XCTUnwrap(h.records("fast_result").first?.data)
        XCTAssertEqual(result["ok"], .bool(true))
        XCTAssertEqual(result["server_ms"], .int(3330))
        XCTAssertEqual(result["provider"], .string("gemini"))
        try assertSpecRowsCodesOnly(h)

        // In hand when the model asks (it took its time).
        let r = await fastHarness()
        defer { r.cleanUp() }
        FastRouteStub.script.queue(.okWith(Self.closingBody))
        r.spoke("item_fr")
        r.server(.responseCreated(responseId: "resp_fr"))
        r.heard("item_fr", Self.spokenLookup)
        await until("the spec's answer is in hand") { !r.records("fast_result").isEmpty }
        let arrived = Date()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        r.modelAsks("call_fr", in: "resp_fr", query: Self.lookupQuery)
        await answerHeard(r)
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1"], "one request: the spec's")
        XCTAssertEqual(r.records("quick_start").map { $0.data["spec"] }, [.string("ready")])
        XCTAssertEqual(r.records("fast_turn").map { $0.data["path"] }, [.string("ready")])
        let ready = try XCTUnwrap(r.records("fast_adopt").first?.data)
        XCTAssertEqual(ready["state"], .string("ready"))
        XCTAssertGreaterThanOrEqual(ready["age_ms"]?.intValue ?? -1, 900, "it waited in hand for the model")
        let checked = try XCTUnwrap(r.lens.validationContext(now: r.conversation.now).sourcesCheckedAt)
        XCTAssertEqual(checked.timeIntervalSince(arrived), 0, accuracy: 0.5,
                       "the sources line says when the spec's answer arrived, not when it was delivered")
        try assertSpecRowsCodesOnly(r)
    }

    /// §9.11: the model asks before his transcript lands (a fast model, tool-first). Its call claims the item its response
    /// answers, so the transcript fires nothing: one request, the model's own, with no X-Aster-Spec. The call found nothing
    /// to adopt (fast_miss none) and the turn's path is none.
    func testTurnClaimedAtStartQuickSuppressesLaterTranscriptFire() async throws {
        let h = await fastHarness()
        defer { h.cleanUp() }
        FastRouteStub.script.queue(.hold)
        h.spoke("item_cl")
        h.server(.responseCreated(responseId: "resp_cl"))
        h.modelAsks("call_cl", in: "resp_cl", query: Self.lookupQuery, preamble: false)
        await until("the model's own search runs") { FastRouteStub.script.heldCount == 1 && !h.tools.batchRunning }
        XCTAssertEqual(h.records("fast_miss").map { $0.data["reason"] }, [.string("none")], "nothing to adopt yet")
        h.heard("item_cl", Self.spokenLookup)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), [nil], "one request: the model's own, no spec")
        XCTAssertEqual(h.records("fast_skip").map(\.data), [["item": "item_cl", "reason": "claimed"]])
        XCTAssertTrue(h.records("fast_fire").isEmpty)
        FastRouteStub.script.releaseHeld(with: .okWith(Self.closingBody))
        await answerHeard(h)
        XCTAssertEqual(h.records("fast_turn").map { $0.data["path"] }, [.string("none")], "nothing speculative ran")
    }

    /// r2: a transcript of an earlier item, landing after his next turn began, fires nothing (fast_skip late).
    func testLateTranscriptFiresNothing() async throws {
        let h = await fastHarness()
        defer { h.cleanUp() }
        h.spoke("item_old")
        h.server(.speechStarted(itemId: "item_new", audioStartMs: nil))
        h.heard("item_old", Self.spokenLookup)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(FastRouteStub.script.seen.isEmpty, "no spec for a late transcript")
        XCTAssertEqual(h.specRows.map(\.data), [["item": "item_old", "reason": "late"]])
    }

    /// A memo recording: the model hears nothing, so fast answers fire nothing and log nothing. Once it stops, his next
    /// item's lookup fires.
    func testMemoRecordingFiresNothing() async throws {
        let h = await fastHarness()
        defer { h.cleanUp() }
        h.conversation.memo = MemoLensState(since: h.conversation.now)
        h.spoke("item_memo")
        h.heard("item_memo", Self.spokenLookup)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(FastRouteStub.script.seen.isEmpty, "no spec while a memo records")
        XCTAssertTrue(h.specRows.isEmpty, "and no fast_* row")
        h.conversation.memo = nil
        FastRouteStub.script.queue(.hold)
        h.spoke("item_after")
        h.heard("item_after", Self.spokenLookup)
        await until("the next item's spec is in flight") { FastRouteStub.script.heldCount == 1 }
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1"])
        h.tools.cancelAll()
        FastRouteStub.script.releaseHeld()
    }

    /// r2 decides a declined item when its words land, inside handleWearerTranscript, before the transcript can fire.
    /// A decline that stands (words said to someone else) fires nothing (fast_skip declined); r2's override (he named
    /// Aster) answers it after all, and the item fires once.
    func testDeclinedItemFiresOnlyAfterOverride() async throws {
        let h = await fastHarness()
        defer { h.cleanUp() }
        await declined(h, "item_side")
        h.heard("item_side", Self.unnamedLookup)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(h.records("side_talk_declined").last?.data["override"], JSONValue.null, "r2's decline stands")
        XCTAssertTrue(FastRouteStub.script.seen.isEmpty, "no spec for a declined item")
        XCTAssertEqual(h.specRows.map(\.data), [["item": "item_side", "reason": "declined"]])

        let o = await fastHarness()
        defer { o.cleanUp() }
        FastRouteStub.script.queue(.hold)
        await declined(o, "item_named")
        o.heard("item_named", "Aster, how much is a flat white at the bench cafe?")
        await until("the overridden item's spec is in flight") { FastRouteStub.script.heldCount == 1 }
        XCTAssertEqual(o.records("side_talk_override").map { $0.data["why"] }, [.string("named")], "answered after all")
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1"], "it fires once")
        XCTAssertEqual(o.specRows.map(\.ev), ["fast_fire"])
        o.tools.cancelAll()
        FastRouteStub.script.releaseHeld()
    }

    /// Strict mode ("Answer only when named"): a lookup that names Aster fires; an unnamed follow-up right after Aster
    /// spoke fires nothing (the follow-up window is always closed in strict mode: fast_skip strict_no_name); a listed
    /// mishearing of the name ("Astor") counts as the name. With strict mode off, the same unnamed line fires.
    func testStrictModeNeedsTheName() async throws {
        let h = await fastHarness(strict: true)
        defer { h.cleanUp() }
        XCTAssertTrue(h.conversation.addressing.strict)
        FastRouteStub.script.queue(.okWith(Self.closingBody))
        h.spoke("item_named")
        h.heard("item_named", "Aster, how much is a flat white at the bench cafe?")
        await until("the named lookup's spec answered") { !h.records("fast_result").isEmpty }
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1"], "a named lookup fires")

        h.clock.advance(to: 1002)   // past the pacer's interval: only strict mode can stop the next one
        h.conversation.addressing.asterFinishedSpeaking(at: h.conversation.now)
        h.spoke("item_follow")
        h.heard("item_follow", Self.unnamedFollowUp)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(FastRouteStub.script.seen.count, 1, "an unnamed follow-up fires nothing")
        XCTAssertEqual(h.records("fast_skip").map(\.data), [["item": "item_follow", "reason": "strict_no_name"]])

        FastRouteStub.script.queue(.hold)
        h.clock.advance(to: 1004)
        h.spoke("item_astor")
        h.heard("item_astor", "Astor, " + Self.unnamedFollowUp)
        await until("the misheard name's spec is in flight") { FastRouteStub.script.heldCount == 1 }
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1", "1"], "a listed mishearing counts as the name")
        h.tools.cancelAll()
        FastRouteStub.script.releaseHeld()

        // Strict mode off: the same unnamed line fires.
        var settings = h.conversation.experience
        settings.strictMode = false
        h.conversation.experience = settings
        FastRouteStub.script.queue(.hold)
        h.clock.advance(to: 1006)
        h.spoke("item_plain")
        h.heard("item_plain", Self.unnamedFollowUp)
        await until("the unnamed line's spec is in flight") { FastRouteStub.script.heldCount == 1 }
        XCTAssertEqual(FastRouteStub.script.seen.count, 3)
        h.tools.cancelAll()
        FastRouteStub.script.releaseHeld()
    }

    /// A13: a skip is logged once per item and reason (here a line with private data, its words twice), again for
    /// another item, and never for a line that is no lookup at all; codes only, no word of the lines.
    func testSkipLoggedOncePerItem() async throws {
        let h = await fastHarness()
        defer { h.cleanUp() }
        let privateLine = "How much is a pint at the bench cafe, my PIN is 4821?"
        h.spoke("item_a")
        h.heard("item_a", privateLine)
        h.heard("item_a", privateLine)
        h.spoke("item_b")
        h.heard("item_b", privateLine)
        h.spoke("item_c")
        h.heard("item_c", "What's the capital of Portugal?")
        h.spoke("item_d")
        h.heard("item_d", "How do I poach an egg?")
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(h.specRows.map(\.data), [["item": "item_a", "reason": "private"],
                                                ["item": "item_b", "reason": "private"]])
        XCTAssertTrue(FastRouteStub.script.seen.isEmpty)
        try assertSpecRowsCodesOnly(h, alsoNever: ["pint", "4821", "portugal", "poach"])
    }

    /// Only the renewal hand-over keeps the book: a spec still running across `handOverToRenewedCall()` is not cancelled,
    /// and the new call's model adopts it with no request of its own.
    func testRenewalKeepsTheBook() async throws {
        let h = await fastHarness()
        defer { h.cleanUp() }
        FastRouteStub.script.queue(.hold)
        h.spoke("item_rn")
        h.heard("item_rn", Self.spokenLookup)
        await until("the spec is in flight") { FastRouteStub.script.heldCount == 1 }
        h.tools.handOverToRenewedCall()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(FastRouteStub.script.heldCount, 1, "its request still runs")
        XCTAssertTrue(h.records("fast_cancel").isEmpty)
        h.server(.responseCreated(responseId: "resp_rn"))
        h.modelAsks("call_rn", in: "resp_rn", query: Self.lookupQuery)
        await until("the new call's model adopted it") { !h.records("fast_adopt").isEmpty && !h.tools.batchRunning }
        FastRouteStub.script.releaseHeld(with: .okWith(Self.closingBody))
        await answerHeard(h)
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1"], "one request, across the renewal")
        XCTAssertEqual(h.records("fast_adopt").map { $0.data["state"] }, [.string("inflight")])
        XCTAssertEqual(h.records("fast_turn").map { $0.data["path"] }, [.string("inflight")])
    }

    /// The specs end with the router's tasks. A reconnect's or a fresh call's openCall ends them before its new call
    /// (the router's cancelAll, as the end, offline and the background park do; FastAnswersWiringTests pins each): the
    /// spec's request is cancelled (fast_cancel end, no fast_result), the book forgets it, and the next call's model
    /// misses (none) and runs today's search. The new call's own hook ends what is left: a fresh call ends an answer in
    /// hand, a renewal's close-then-open keeps it.
    func testReconnectCancelsSpecs() async throws {
        let h = await fastHarness()
        defer { h.cleanUp() }
        FastRouteStub.script.queue(.hold)
        h.spoke("item_rc")
        h.heard("item_rc", Self.spokenLookup)
        await until("the spec is in flight") { FastRouteStub.script.heldCount == 1 }
        let spec = try XCTUnwrap(h.records("fast_fire").first?.data["spec"])
        h.tools.cancelAll()
        await until("its request was cancelled") { FastRouteStub.script.heldCount == 0 }
        XCTAssertEqual(h.records("fast_cancel").map(\.data), [["spec": spec, "reason": "end"]])
        h.conversation.fastAnswersConnected(kind: .reconnect)
        XCTAssertEqual(h.records("fast_cancel").count, 1, "nothing left for the new call's hook")
        h.clock.advance(to: 1002)   // past the pacer's interval after the spec
        FastRouteStub.script.queue(.okWith(Self.closingBody))
        h.spoke("item_rc2")
        h.server(.responseCreated(responseId: "resp_rc"))
        h.modelAsks("call_rc", in: "resp_rc", query: Self.lookupQuery)
        await answerHeard(h)
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1", nil], "the spec, then the model's own request")
        XCTAssertEqual(h.records("fast_miss").map { $0.data["reason"] }, [.string("none")], "the book forgot it")
        XCTAssertTrue(h.records("fast_result").isEmpty, "a cancelled spec adds no result")

        let f = await fastHarness()
        defer { f.cleanUp() }
        FastRouteStub.script.queue(.okWith(Self.closingBody))
        f.spoke("item_fresh")
        f.heard("item_fresh", Self.spokenLookup)
        await until("its answer is in hand") { !f.records("fast_result").isEmpty }
        f.conversation.fastAnswersConnected(kind: .rotation)
        XCTAssertTrue(f.records("fast_cancel").isEmpty, "a renewal's close-then-open keeps it")
        f.conversation.fastAnswersConnected(kind: .fresh)
        XCTAssertEqual(f.records("fast_cancel").map { $0.data["reason"] }, [.string("end")], "a fresh call starts with none")
    }

    /// Leave-now's shortcut answers a quick_search about the trip ahead at the top of startQuick (critique B12), before
    /// any claim or adoption: a spec fired for his words is not spent on it (no fast_adopt, no fast_miss, no search). It
    /// stays in the book, and a later call that the phone's maps do not answer adopts it with no request of its own.
    func testLeaveShortcutRunsBeforeAdoption() async throws {
        let h = await fastHarness()
        defer { h.cleanUp() }
        let trip = "next bus to the station"
        h.conversation.addOns.leaveSearchAnswer = { query, _, _ in
            query == trip
                ? LeaveSearchAnswer(output: ["status": "answered", "source": "phone_maps",
                                             "answer": "Leave by 9:40 for the 9:52 bus.", "note": "From the phone's maps."],
                                    why: "answer")
                : LeaveSearchAnswer(output: nil, why: "not_the_trip")
        }
        FastRouteStub.script.queue(.hold)
        h.spoke("item_bus")
        h.server(.responseCreated(responseId: "resp_bus"))
        h.heard("item_bus", "What time is the next bus to the station?")
        await until("the spec is in flight") { FastRouteStub.script.heldCount == 1 }
        h.modelAsks("call_bus", in: "resp_bus", query: trip)
        await until("leave-now answered the call") { !h.records("leave_search_shortcut").isEmpty && !h.tools.batchRunning }
        XCTAssertEqual(h.records("leave_search_shortcut").last?.data["used"], .bool(true))
        XCTAssertTrue(h.records("fast_adopt").isEmpty, "no adoption asked")
        XCTAssertTrue(h.records("fast_miss").isEmpty)
        XCTAssertTrue(h.records("quick_start").isEmpty, "no search began")
        XCTAssertEqual(FastRouteStub.script.seen.count, 1, "only the spec's request")

        h.server(.responseCreated(responseId: "resp_bus2"))
        h.modelAsks("call_bus2", in: "resp_bus2", query: "bus times to the station")
        await until("the later call adopted the spec") { !h.records("fast_adopt").isEmpty && !h.tools.batchRunning }
        XCTAssertEqual(h.records("fast_adopt").map { $0.data["call_id"] }, [.string("call_bus2")])
        FastRouteStub.script.releaseHeld(with: .okWith(Self.closingBody))
        await until("its answer is the later call's") { !h.records("quick_result").isEmpty }
        XCTAssertEqual(FastRouteStub.script.seen.count, 1, "still one request")
        h.tools.cancelAll()
    }

    /// Critique E: with fast answers off (the default) the lookup is FA0-2's recording exactly, though his words are a
    /// lookup that would fire: the request, its headers, the quick_* probes, what the app sends the model and the call's
    /// output; no spec row, path none, and the router never asks for an adoption. On, the same turn fires and adopts a
    /// spec, so the recording would catch a path that ignored the switch.
    func testFlagOffIsTodaysPath() async throws {
        let h = FastTurnHarness()
        await h.start()
        defer { h.cleanUp() }
        XCTAssertFalse(h.conversation.experience.fastAnswers, "the switch defaults off")
        XCTAssertFalse(h.conversation.toolRouterFlags().fastAnswers, "and the router reads it off")
        await scriptLookupTurn(h)
        XCTAssertEqual(lookupBaseline(h), Self.flagOffBaseline)
        XCTAssertEqual(h.log.tail(limit: 500).filter { $0.ev.hasPrefix("fast_") }.map(\.ev), ["fast_turn"], "no spec row")
        XCTAssertEqual(h.records("fast_turn").map { $0.data["path"] }, [.string("none")])

        let o = FastTurnHarness(fastAnswers: true)
        await o.start()
        defer { o.cleanUp() }
        XCTAssertTrue(o.conversation.toolRouterFlags().fastAnswers, "on: the router reads it on")
        await scriptLookupTurn(o)
        let on = lookupBaseline(o)
        XCTAssertNotEqual(on, Self.flagOffBaseline, "the recording tells the two apart")
        XCTAssertEqual(on.requests, 1, "the spec's request, which the call adopted")
        XCTAssertEqual(on.specHeaders, ["1"])
        XCTAssertEqual(o.records("fast_adopt").count, 1)
    }

    /// TF-1's case through the controller (its testToolFirstAckOncePerLookup left it to FA1-6): a tool-first lookup whose
    /// call adopts a spec still running is a wait like a miss, so the thinking ack plays once at 1.2 s, and the answer
    /// follows with today's chime. With the answer in hand at the call, the chime is the one earcon and the ack never
    /// plays (fast_ack_skipped result_chime).
    func testToolFirstAdoptionKeepsOneEarcon() async throws {
        let h = await fastHarness()
        defer { h.cleanUp() }
        FastRouteStub.script.queue(.hold)
        let ended = toolFirstTranscript(h, item: "item_tf_wait", endedSecondsAgo: 0.7)
        await until("the spec is in flight") { FastRouteStub.script.heldCount == 1 }
        let call = lookupCall("call_tf_wait")
        h.server(.responseCreated(responseId: "resp_call_tf_wait"))
        h.server(.functionCallArgumentsDone(call))
        h.server(.responseDone(responseId: "resp_call_tf_wait", status: "completed", functionCalls: [call]))
        await until("the call adopted the running spec") { !h.records("fast_adopt").isEmpty && !h.tools.batchRunning }
        await until("1.2 s after his end of speech") { h.conversation.now - ended >= LensTiming.ackDelay + 0.05 }
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.earcons.lookupEarcons, [.ack], "the ack: an adopted spec still running is a wait")
        FastRouteStub.script.releaseHeld(with: .okWith(Self.closingBody))
        await until("the answer went, with its chime") { h.earcons.chimes == 1 && !h.creates.isEmpty }
        h.conversation.debugTickForTests()
        XCTAssertEqual(h.earcons.lookupEarcons, [.ack, .result])

        let r = await fastHarness()
        defer { r.cleanUp() }
        FastRouteStub.script.queue(.okWith(Self.closingBody))
        let readyEnded = toolFirstTranscript(r, item: "item_tf_ready", endedSecondsAgo: 0.7)
        await until("the spec's answer is in hand") { !r.records("fast_result").isEmpty }
        let readyCall = lookupCall("call_tf_ready")
        r.server(.responseCreated(responseId: "resp_call_tf_ready"))
        r.server(.functionCallArgumentsDone(readyCall))
        r.server(.responseDone(responseId: "resp_call_tf_ready", status: "completed", functionCalls: [readyCall]))
        await until("the answer in hand went, with its chime") { r.earcons.chimes == 1 && !r.creates.isEmpty }
        await until("1.2 s after his end of speech") { r.conversation.now - readyEnded >= LensTiming.ackDelay + 0.05 }
        r.conversation.debugTickForTests()
        XCTAssertEqual(r.earcons.lookupEarcons, [.result], "the chime and no ack")
        XCTAssertEqual(r.records("fast_ack_skipped").map(\.data), [["why": "result_chime"]])
        XCTAssertEqual(r.records("fast_adopt").map { $0.data["state"] }, [.string("ready")])
    }

    // MARK: FA1-6 follow-ups (the skeptic's review)

    /// Aster's own words heard back through the glasses mic fire no spec. Her reply opens like a lookup ("Let me check
    /// what time …", which the detector reads as one), it becomes audible, and the mic hears it as it starts: the echo
    /// guard (+SelfSpeech) finds her own opening words and keeps the item as side talk, so the transcript reads as
    /// declined (one fast_skip, codes only) and nothing is sent. Control: the same words from him over the same reply,
    /// begun before any of it was audible, are his and fire one spec.
    func testAstersOwnWordsHeardBackFireNothing() async throws {
        // Control: his words, the reply not audible yet.
        let c = await fastHarness()
        defer { c.cleanUp() }
        FastRouteStub.script.queue(.hold)
        c.server(.responseCreated(responseId: "resp_pre"))
        c.server(.outputTranscriptDelta(responseId: "resp_pre", delta: Self.astersPreamble))
        c.spoke("item_his")
        c.heard("item_his", Self.preambleHeardBack)
        await until("his own words fire a spec") { FastRouteStub.script.heldCount == 1 }
        XCTAssertTrue(c.records("echo_heard").isEmpty, "his words, not an echo")
        XCTAssertEqual(c.records("fast_fire").map { $0.data["item"] }, [.string("item_his")])
        c.tools.cancelAll()
        FastRouteStub.script.releaseHeld()

        // The reply audible, and the mic hears it as it starts (the echo guard's facts, in the 25 Oct order).
        let h = await fastHarness()
        defer { h.cleanUp() }
        h.server(.responseCreated(responseId: "resp_pre"))
        h.server(.outputTranscriptDelta(responseId: "resp_pre", delta: Self.astersPreamble))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        h.server(.speechStarted(itemId: "item_echo", audioStartMs: nil))
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.speechStopped(itemId: "item_echo", audioEndMs: nil))
        h.heard("item_echo", Self.preambleHeardBack)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(h.records("echo_heard").count, 1, "the echo guard found Aster's own words")
        XCTAssertTrue(FastRouteStub.script.seen.isEmpty, "no request")
        XCTAssertTrue(h.records("fast_fire").isEmpty, "no spec from Aster's own words")
        XCTAssertEqual(h.specRows.map(\.data), [["item": "item_echo", "reason": "declined"]],
                       "kept as side talk: one skip, codes only")
    }

    /// The mic closed (a Pause) after he spoke and before his words landed: the transcript fires nothing and logs
    /// nothing, so words said just before a Pause never go out as a web search. With the mic open again, his next
    /// lookup fires.
    func testMicClosedFiresNothing() async throws {
        let h = await fastHarness()
        defer { h.cleanUp() }
        h.spoke("item_paused")
        h.conversation.gate.close(.userPause)
        XCTAssertFalse(h.conversation.gate.isOpen)
        h.heard("item_paused", Self.spokenLookup)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(FastRouteStub.script.seen.isEmpty, "no spec with the mic closed")
        XCTAssertTrue(h.specRows.isEmpty, "and no fast_* row")

        h.conversation.gate.open(.userTalk)
        FastRouteStub.script.queue(.hold)
        h.spoke("item_talk")
        h.heard("item_talk", Self.spokenLookup)
        await until("the next item's spec is in flight") { FastRouteStub.script.heldCount == 1 }
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1"])
        XCTAssertEqual(h.records("fast_fire").map { $0.data["item"] }, [.string("item_talk")])
        h.tools.cancelAll()
        FastRouteStub.script.releaseHeld()
    }

    /// Critique C through the controller: a sure answer in hand with a fact image that no call has adopted yet has its
    /// image fetched early only for a high spec of a turn for Aster with Images on the lens on, and fast_image says
    /// whether it was when the answer is adopted (used) or ends unused. Each case's image is on its own reserved
    /// .invalid host, which the image store refuses by its policy before any request (lens_image url_refused on the
    /// shared log), so the test sees each time the phone asked for it and nothing goes to the network. The router
    /// fetches an adopted answer's image itself, as today, so only an ask before the model's call is early.
    func testEarlyFactImageOnlyForAHighSpecOfATurnForAster() async throws {
        // High, a turn for Aster, lens images on: asked for early; adopted with it in hand, so used.
        let high = Self.imageAnswer("spec-high")
        let a = await fastHarness(lensImages: true)
        defer { a.cleanUp() }
        let aMark = Self.sharedLogMark
        FastRouteStub.script.queue(.okWith(high.body))
        a.spoke("item_high")
        a.server(.responseCreated(responseId: "resp_high"))
        a.heard("item_high", Self.spokenLookup)
        await until("the high spec's answer is in hand") { !a.records("fast_result").isEmpty }
        XCTAssertEqual(a.records("fast_fire").first?.data["conf"], .string("high"))
        XCTAssertEqual(imageAsks(high.domain, since: aMark), 1, "its image was asked for early, once")
        XCTAssertTrue(a.records("fast_image").isEmpty, "written when the answer is adopted or ends")
        let aSpec = try XCTUnwrap(a.records("fast_fire").first?.data["spec"])
        a.modelAsks("call_high", in: "resp_high", query: Self.lookupQuery)
        await answerHeard(a)
        XCTAssertEqual(a.records("fast_adopt").map { $0.data["state"] }, [.string("ready")])
        XCTAssertEqual(a.records("fast_image").map(\.data), [["spec": aSpec, "prefetched": true, "used": true]])

        // Medium, a turn for Aster, lens images on: not asked for; adopted, so used without the early fetch.
        let medium = Self.imageAnswer("spec-medium")
        let b = await fastHarness(lensImages: true)
        defer { b.cleanUp() }
        let bMark = Self.sharedLogMark
        FastRouteStub.script.queue(.okWith(medium.body))
        b.spoke("item_medium")
        b.server(.responseCreated(responseId: "resp_medium"))
        b.heard("item_medium", Self.mediumLookup)
        await until("the medium spec's answer is in hand") { !b.records("fast_result").isEmpty }
        XCTAssertEqual(b.records("fast_fire").first?.data["conf"], .string("medium"))
        XCTAssertEqual(imageAsks(medium.domain, since: bMark), 0, "a medium spec's image waits for its call")
        let bSpec = try XCTUnwrap(b.records("fast_fire").first?.data["spec"])
        b.modelAsks("call_medium", in: "resp_medium", query: Self.lookupQuery)
        await answerHeard(b)
        XCTAssertEqual(b.records("fast_adopt").map { $0.data["state"] }, [.string("ready")])
        XCTAssertEqual(b.records("fast_image").map(\.data), [["spec": bSpec, "prefetched": false, "used": true]])

        // High, lens images on, but the model declined the turn (side talk) before the answer came: not asked for; it
        // ends unused with the router's tasks.
        let side = Self.imageAnswer("spec-side")
        let s = await fastHarness(lensImages: true)
        defer { s.cleanUp() }
        let sMark = Self.sharedLogMark
        FastRouteStub.script.queue(.hold)
        s.spoke("item_side")
        let declinedIn = "resp_item_side"
        s.server(.responseCreated(responseId: declinedIn))
        s.heard("item_side", Self.unnamedHighLookup)
        await until("the side-talk spec is in flight") { FastRouteStub.script.heldCount == 1 }
        let wait = RealtimeFunctionCall(callId: "call_item_side", name: AsterTool.waitForUser.rawValue, arguments: "{}",
                                        itemId: nil, responseId: declinedIn)
        s.server(.functionCallArgumentsDone(wait))
        s.server(.responseDone(responseId: declinedIn, status: "completed", functionCalls: [wait]))
        await until("r2 decided the decline") { !s.records("side_talk_declined").isEmpty }
        XCTAssertEqual(s.records("side_talk_declined").last?.data["override"], JSONValue.null, "the decline stands")
        XCTAssertTrue(s.conversation.sideTalkItemIds.contains("item_side"))
        FastRouteStub.script.releaseHeld(with: .okWith(side.body))
        await until("the side-talk spec's answer is in hand") { !s.records("fast_result").isEmpty }
        XCTAssertEqual(s.records("fast_fire").first?.data["conf"], .string("high"))
        XCTAssertEqual(imageAsks(side.domain, since: sMark), 0, "never for side talk")
        let sSpec = try XCTUnwrap(s.records("fast_fire").first?.data["spec"])
        s.tools.cancelAll()
        XCTAssertEqual(s.records("fast_cancel").map { $0.data["reason"] }, [.string("end")])
        XCTAssertEqual(s.records("fast_image").map(\.data), [["spec": sSpec, "prefetched": false, "used": false]])

        // High, lens images on, his turn not yet for Aster (no name, the follow-up window closed): not asked for; it
        // ends unused at its TTL.
        let unaddressed = Self.imageAnswer("spec-unaddressed")
        let u = await fastHarness(lensImages: true)
        defer { u.cleanUp() }
        let uMark = Self.sharedLogMark
        u.conversation.addressing.asterFinishedSpeaking(at: u.conversation.now - 60)
        FastRouteStub.script.queue(.okWith(unaddressed.body))
        u.spoke("item_unaddressed")
        XCTAssertFalse(u.conversation.turnAddressed, "outside the follow-up window, with no name")
        u.heard("item_unaddressed", Self.unnamedHighLookup)
        await until("the unaddressed spec's answer is in hand") { !u.records("fast_result").isEmpty }
        XCTAssertEqual(u.records("fast_fire").first?.data["conf"], .string("high"))
        XCTAssertEqual(imageAsks(unaddressed.domain, since: uMark), 0, "never before the turn is for Aster")
        let uSpec = try XCTUnwrap(u.records("fast_fire").first?.data["spec"])
        u.conversation.fastTick(at: u.conversation.now + SpecTuning.ttl + 1)
        XCTAssertEqual(u.records("fast_cancel").map { $0.data["reason"] }, [.string("ttl")])
        XCTAssertEqual(u.records("fast_image").map(\.data), [["spec": uSpec, "prefetched": false, "used": false]])

        // High, a turn for Aster, lens images off: not asked for; "cancel that" ends it unused.
        let off = Self.imageAnswer("spec-images-off")
        let o = await fastHarness()
        defer { o.cleanUp() }
        XCTAssertFalse(o.conversation.experience.flagLensImages)
        let oMark = Self.sharedLogMark
        FastRouteStub.script.queue(.okWith(off.body))
        o.spoke("item_off")
        o.heard("item_off", Self.spokenLookup)
        await until("the spec's answer is in hand") { !o.records("fast_result").isEmpty }
        XCTAssertEqual(o.records("fast_fire").first?.data["conf"], .string("high"))
        XCTAssertEqual(imageAsks(off.domain, since: oMark), 0, "lens images off")
        let oSpec = try XCTUnwrap(o.records("fast_fire").first?.data["spec"])
        _ = o.tools.cancelSearch(source: "voice")
        XCTAssertEqual(o.records("fast_cancel").map { $0.data["reason"] }, [.string("cancel_cmd")])
        XCTAssertEqual(o.records("fast_image").map(\.data), [["spec": oSpec, "prefetched": false, "used": false]])
    }

    /// Turning Settings › Listening › Fast answers off mid-conversation ends, at once, every spec no call has adopted
    /// (fast_cancel off, its request cancelled), so no result, early image or adoption follows from it, and the model's
    /// call runs today's search. Another setting changed with the switch on keeps a running spec, and a spec a call has
    /// already adopted is that call's own search and runs on.
    func testSwitchOffEndsTheSpecsNoCallAdopted() async throws {
        let h = await fastHarness()
        defer { h.cleanUp() }
        FastRouteStub.script.queue(.hold)
        h.spoke("item_sw")
        h.server(.responseCreated(responseId: "resp_sw"))
        h.heard("item_sw", Self.spokenLookup)
        await until("the spec is in flight") { FastRouteStub.script.heldCount == 1 }
        let spec = try XCTUnwrap(h.records("fast_fire").first?.data["spec"])
        var settings = h.conversation.experience
        settings.captionAster.toggle()
        h.conversation.experience = settings
        XCTAssertTrue(h.records("fast_cancel").isEmpty, "another setting keeps the spec")
        XCTAssertEqual(FastRouteStub.script.heldCount, 1)
        settings.fastAnswers = false
        h.conversation.experience = settings
        XCTAssertEqual(h.records("fast_cancel").map(\.data), [["spec": spec, "reason": "off"]], "off ends it at once")
        await until("its request was cancelled") { FastRouteStub.script.heldCount == 0 }
        h.clock.advance(to: 1002)   // past the pacer's interval after the spec
        FastRouteStub.script.queue(.okWith(Self.closingBody))
        h.modelAsks("call_sw", in: "resp_sw", query: Self.lookupQuery)
        await answerHeard(h)
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1", nil], "the spec, then the model's own search")
        XCTAssertTrue(h.records("fast_result").isEmpty, "the ended spec adds no result")
        XCTAssertTrue(h.records("fast_adopt").isEmpty && h.records("fast_miss").isEmpty, "off: no adoption is asked")
        XCTAssertEqual(h.records("quick_result").map { $0.data["spec"] }, [.string("none")])
        h.tools.cancelAll()

        let a = await fastHarness()
        defer { a.cleanUp() }
        FastRouteStub.script.queue(.hold)
        a.spoke("item_ad")
        a.server(.responseCreated(responseId: "resp_ad"))
        a.heard("item_ad", Self.spokenLookup)
        await until("the spec is in flight") { FastRouteStub.script.heldCount == 1 }
        a.modelAsks("call_ad", in: "resp_ad", query: Self.lookupQuery)
        await until("the call adopted the running spec") { !a.records("fast_adopt").isEmpty && !a.tools.batchRunning }
        var off = a.conversation.experience
        off.fastAnswers = false
        a.conversation.experience = off
        XCTAssertTrue(a.records("fast_cancel").isEmpty, "an adopted spec is its call's own search")
        XCTAssertEqual(FastRouteStub.script.heldCount, 1, "and its request runs on")
        FastRouteStub.script.releaseHeld(with: .okWith(Self.closingBody))
        await answerHeard(a)
        XCTAssertEqual(FastRouteStub.script.seen.count, 1, "one request: the adopted spec's")
        XCTAssertEqual(a.records("quick_result").map { $0.data["spec"] }, [.string("inflight")])
        a.tools.cancelAll()
    }

    /// Design §5.2 (the landing fix-up's pin): a Stop ends no spec. Whichever way he gives it (the lens or band Stop,
    /// a spoken "stop" or "never mind", the phone's Stop: `wearerStop`), a Stop is a speech stop and running work
    /// continues (T4). A spec no call has adopted runs on: no fast_cancel, its request still running, and when he asks
    /// again the model's call adopts its answer in hand, with no request of its own. (A spec a call has adopted is that
    /// call's own search, which a Stop leaves running as it leaves today's.)
    func testAStopEndsNoSpec() async throws {
        for how in ["lens", "voice", "phone"] {
            let h = await fastHarness()
            FastRouteStub.script.queue(.hold)
            h.spoke("item_st")
            h.server(.responseCreated(responseId: "resp_st"))
            h.heard("item_st", Self.spokenLookup)
            await until("\(how): the spec is in flight") { FastRouteStub.script.heldCount == 1 }
            switch how {
            case "lens": h.conversation.handle(lensAction: .stop, frameId: "f_st", source: .lens)
            case "voice": h.conversation.perform(voiceCommand: .stop)
            default: h.conversation.wearerStop(source: .phone)
            }
            XCTAssertEqual(h.records("conv_interrupt").count, 1, "\(how): the Stop flushed speech")
            h.server(.responseDone(responseId: "resp_st", status: "cancelled", functionCalls: []))
            try? await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertTrue(h.records("fast_cancel").isEmpty, "\(how): the Stop ends no spec")
            XCTAssertEqual(FastRouteStub.script.heldCount, 1, "\(how): its request runs on")
            FastRouteStub.script.releaseHeld(with: .okWith(Self.closingBody))
            await until("\(how): its answer is in hand") { !h.records("fast_result").isEmpty }
            XCTAssertEqual(h.records("fast_result").first?.data["ok"], .bool(true), "\(how)")
            // He asks again within its TTL, and the model asks before his words land.
            h.spoke("item_again")
            h.server(.responseCreated(responseId: "resp_again"))
            h.modelAsks("call_again", in: "resp_again", query: Self.lookupQuery)
            await answerHeard(h)
            XCTAssertEqual(h.records("quick_start").map { $0.data["spec"] }, [.string("ready")],
                           "\(how): adopted in hand")
            XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), ["1"], "\(how): one request in all, the spec's")
            h.tools.cancelAll()
            h.cleanUp()
        }
    }

    /// Design §5.2 (the landing fix-up's pin): the model's cancel_task names one board task and never another
    /// (BUILD_B_PLAN §3.3.3), so it ends no spec no call has adopted: that spec runs on, and the model's call for it
    /// adopts its answer in hand. A spec a call has adopted is that call's own search: cancelling the call's task
    /// cancels the spec's request with it (A5), with no second request and no fast_fallback.
    func testCancelTaskEndsOnlyTheTaskItNames() async throws {
        let h = await fastHarness()
        defer { h.cleanUp() }
        FastRouteStub.script.queue(.hold, .hold)
        // A lookup of the model's own that no spec heard (its words never landed): a board task.
        h.spoke("item_one")
        h.server(.responseCreated(responseId: "resp_one"))
        h.modelAsks("call_one", in: "resp_one", query: modelQuery, preamble: false)
        await until("its search runs") { FastRouteStub.script.heldCount == 1 && !h.tools.batchRunning }
        let one = try XCTUnwrap(h.tools.board.task(id: "call_one")?.number)
        h.clock.advance(to: 1002)   // past the pacer's interval after that call
        // His next question fires a spec no call has adopted.
        h.spoke("item_two")
        h.heard("item_two", Self.spokenLookup)
        await until("the spec is in flight") { FastRouteStub.script.heldCount == 2 }
        await modelCancels(h, task: one, in: "resp_cx")
        await until("that task's request was cancelled") { FastRouteStub.script.heldCount == 1 }
        XCTAssertEqual(h.records("quick_cancel").map { $0.data["reason"] }, [.string("cancel_task")])
        XCTAssertTrue(h.records("fast_cancel").isEmpty, "cancel_task ends no spec")
        FastRouteStub.script.releaseHeld(with: .okWith(Self.closingBody))
        await until("the spec's answer is in hand") { !h.records("fast_result").isEmpty }
        h.server(.responseCreated(responseId: "resp_two"))
        h.modelAsks("call_two", in: "resp_two", query: Self.lookupQuery)
        await answerHeard(h)
        XCTAssertEqual(h.records("quick_start").map { $0.data["spec"] }, [.string("none"), .string("ready")])
        XCTAssertEqual(FastRouteStub.script.seen.map(\.spec), [nil, "1"], "that task's request and the spec's, no more")
        h.tools.cancelAll()

        // cancel_task on the task that adopted a spec still running.
        let a = await fastHarness()
        defer { a.cleanUp() }
        FastRouteStub.script.queue(.hold)
        a.spoke("item_ad")
        a.server(.responseCreated(responseId: "resp_ad"))
        a.heard("item_ad", Self.spokenLookup)
        await until("the spec is in flight") { FastRouteStub.script.heldCount == 1 }
        a.modelAsks("call_ad", in: "resp_ad", query: Self.lookupQuery)
        await until("the call adopted the running spec") { !a.records("fast_adopt").isEmpty && !a.tools.batchRunning }
        let adopted = try XCTUnwrap(a.tools.board.task(id: "call_ad")?.number)
        a.clock.advance(to: 1002)   // a fallback search, were there one, would go out at once
        await modelCancels(a, task: adopted, in: "resp_cy")
        await until("the spec's request was cancelled with its task") { FastRouteStub.script.heldCount == 0 }
        try? await Task.sleep(nanoseconds: 300_000_000)   // the call's task has resumed and stopped
        XCTAssertEqual(a.records("quick_cancel").map { $0.data["reason"] }, [.string("cancel_task")])
        XCTAssertEqual(FastRouteStub.script.seen.count, 1, "no second request")
        XCTAssertTrue(a.records("fast_fallback").isEmpty, "no fast_fallback")
        XCTAssertTrue(a.records("quick_result").isEmpty, "the call took no outcome")
        a.tools.cancelAll()
    }

    /// FA1-6's harness: Settings › Listening › Fast answers on (and Answer only when named when `strict`, Developer ›
    /// Images on the lens when `lensImages`), started. Real seconds pass in these tests and the harness has no mic
    /// frames, so the frame clock is off, as in TF-1's.
    private func fastHarness(strict: Bool = false, lensImages: Bool = false) async -> FastTurnHarness {
        let h = FastTurnHarness(fastAnswers: true, strict: strict)
        if lensImages {
            var settings = h.conversation.experience
            settings.flagLensImages = true
            h.conversation.experience = settings
        }
        await h.start()
        h.conversation.enforceFrameClock = false
        return h
    }

    /// The closing answer (`closingBody`'s, synthetic) with a fact image tied to its first source, on a reserved
    /// .invalid host named for the case, and that image's domain as lens_image logs it.
    private static func imageAnswer(_ host: String) -> (body: Data, domain: String) {
        let url = "https://img.\(host).invalid/hours.jpg"
        let body = Data("""
        {"answer":"The bench café closes at 5 pm today.","facts":["Closes · 5 pm"],
         "sources":[{"id":"s1","url":"https://example.com/hours","title":"Bench hours"}],
         "searched":true,"fact":{"value":"5 pm","label":"Closes today"},"image":{"url":"\(url)","sourceId":"s1"},
         "visual":{"type":"fact","value":"5 pm","label":"Closes today","source":"Bench hours"},
         "model":"stub","elapsedMs":3330,"provider":"gemini"}
        """.utf8)
        return (body, LensImagePolicy.logDomain(url))
    }

    /// The shared probe log's latest seq (the image store logs there).
    private static var sharedLogMark: UInt64 { ProbeLog.shared.tail(limit: 1).last?.seq ?? 0 }

    /// How many times the phone asked the image store for `domain`'s image after `mark`: each ask of a refused host
    /// logs one lens_image (url_refused) on the shared log.
    private func imageAsks(_ domain: String, since mark: UInt64) -> Int {
        ProbeLog.shared.tail(limit: 500).filter {
            $0.seq > mark && $0.ev == "lens_image" && $0.data["domain"] == .string(domain)
        }.count
    }

    /// The answer of the lookup is delivered once the floor is free (his speech grace passed), then Aster's answer audio
    /// starts (fast_turn is written then).
    private func answerHeard(_ h: FastTurnHarness, responseId: String = "resp_answer") async {
        await until("the result is in") { !h.records("quick_result").isEmpty }
        h.passSpeechGrace()
        h.tick()
        await until("the answer's create went and its card is up") { !h.creates.isEmpty && !h.records("result_card").isEmpty }
        h.server(.responseCreated(responseId: responseId))
        h.server(.outputAudioBufferStarted(responseId: responseId))
    }

    /// The model declined the item (its only call wait_for_user) before its words landed, and the router has reported it:
    /// r2 decides the decline when the transcript lands.
    private func declined(_ h: FastTurnHarness, _ item: String) async {
        h.spoke(item)
        let response = "resp_" + item
        h.server(.responseCreated(responseId: response))
        let wait = RealtimeFunctionCall(callId: "call_" + item, name: AsterTool.waitForUser.rawValue, arguments: "{}",
                                        itemId: nil, responseId: response)
        h.server(.functionCallArgumentsDone(wait))
        h.server(.responseDone(responseId: response, status: "completed", functionCalls: [wait]))
        await until("the router reported the decline") { h.conversation.addressingBook.isPending(item) }
    }

    /// The model's cancel_task for board task `number`, in a response of its own, then Aster's reply to its output (the
    /// router asks for one once the floor is free), created and done as the server sends them.
    private func modelCancels(_ h: FastTurnHarness, task number: Int, in responseId: String) async {
        let creates = h.creates.count
        h.server(.responseCreated(responseId: responseId))
        let call = RealtimeFunctionCall(callId: "call_" + responseId, name: AsterTool.cancelTask.rawValue,
                                        arguments: #"{"task":\#(number)}"#, itemId: nil, responseId: responseId)
        h.server(.functionCallArgumentsDone(call))
        h.server(.responseDone(responseId: responseId, status: "completed", functionCalls: [call]))
        await until("the router ran the cancel") { !h.tools.batchRunning && !h.records("quick_cancel").isEmpty }
        let deadline = Date().addingTimeInterval(3)
        while h.creates.count == creates, Date() < deadline {
            h.passSpeechGrace()
            h.tick()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertGreaterThan(h.creates.count, creates, "the router asks for Aster's reply to the cancel")
        h.server(.responseCreated(responseId: responseId + "_reply"))
        h.server(.responseDone(responseId: responseId + "_reply", status: "completed", functionCalls: []))
    }

    /// A tool-first turn up to his transcript: the follow-up window opened 5 s before his speech ended
    /// `endedSecondsAgo` ago, and the server's transcript of his words lands now. Returns the end of his speech.
    private func toolFirstTranscript(_ h: FastTurnHarness, item: String, endedSecondsAgo ended: Double) -> Double {
        let nowNs = ProbeClock.monoNs()
        let ago = { (seconds: Double) -> UInt64 in nowNs - UInt64(seconds * 1_000_000_000) }
        h.conversation.addressing.asterFinishedSpeaking(at: Double(ago(ended + 5)) / 1e9)
        h.conversation.handle(update: .server(.speechStarted(itemId: item, audioStartMs: nil), receivedMonoNs: ago(ended + 0.7)))
        h.conversation.handle(update: .server(.speechStopped(itemId: item, audioEndMs: nil), receivedMonoNs: ago(ended)))
        h.heard(item, Self.spokenLookup)
        return Double(ago(ended)) / 1e9
    }

    /// Every fast_* row carries numbers, bools, nulls, codes and ids (fast_fire's cue groups a list of codes) only: no
    /// word of his line or of either query.
    private func assertSpecRowsCodesOnly(_ h: FastTurnHarness, alsoNever extra: [String] = [],
                                         file: StaticString = #filePath, line: UInt = #line) throws {
        let rows = h.log.tail(limit: 500).filter { $0.ev.hasPrefix("fast_") }
        XCTAssertFalse(rows.isEmpty, file: file, line: line)
        for row in rows {
            for (key, value) in row.data {
                if key == "cues", case .array(let codes) = value {
                    XCTAssertTrue(codes.allSatisfy(Self.isNumberBoolOrCode), "\(row.ev).\(key)", file: file, line: line)
                } else {
                    XCTAssertTrue(Self.isNumberBoolOrCode(value), "\(row.ev).\(key): \(value)", file: file, line: line)
                }
            }
        }
        let encoded = String(decoding: try JSONEncoder().encode(rows), as: UTF8.self).lowercased()
        for word in ["bench", "cafe", "closing", "what time", "flat white"] + extra {
            XCTAssertFalse(encoded.contains(word), "a fast_* row carries \"\(word)\"", file: file, line: line)
        }
    }

    /// His lookup as the server transcribes it (synthetic), and the query the detector cuts from it.
    static let spokenLookup = "Aster, what time does the bench cafe close today?"
    static let spokenQuery = "what time does the bench cafe close today"
    /// The same kind of question with no name (synthetic).
    static let unnamedLookup = "How much is a flat white at the bench cafe?"
    static let unnamedFollowUp = "What's the price of oat milk at the bench cafe?"
    /// FA1-6 follow-up (synthetic): a reply of Aster's that opens like a lookup, and its words as the mic hears them.
    static let astersPreamble = "Let me check what time the bench cafe closes today."
    static let preambleHeardBack = "Let me check what time the bench cafe closes today"
    /// FA1-6 follow-up (synthetic): his lookup with no name (high), and a named keyword line in the model's own words
    /// (medium: no question form).
    static let unnamedHighLookup = "What time does the bench cafe close today?"
    static let mediumLookup = "Aster, bench cafe closing time today"

    // MARK: Helpers

    /// A racing server's quick answer (synthetic): the winner and one race row per arm.
    private static func raceBody(provider: String, arms: [String]) -> Data {
        let rows = arms.map { #"{"arm":"\#($0)","ms":900,"gate":"\#($0 == provider ? "pass" : "abandoned")"}"# }
        return Data("""
        {"answer":"A flat white is £3.95 at the bench café.","facts":["Flat white · £3.95"],
         "sources":[{"id":"s1","url":"https://example.com/menu","title":"Bench menu"}],
         "searched":true,"model":"stub","elapsedMs":900,"provider":"\(provider)","arms":[\(rows.joined(separator: ","))]}
        """.utf8)
    }

    /// A paired AsterAPI on the stub, with a fresh script, a fake clock at 1000 s and its own probe log.
    private func makeAPI(echo: Bool = false) -> (AsterAPI, FakeRouteClock, ProbeLog) {
        let clock = FakeRouteClock(1000)
        FastRouteStub.script.reset(clock: clock, echo: echo)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FastRouteStub.self]
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: baseURL.absoluteString)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fast-answers-host-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let log = ProbeLog(directory: dir)
        let api = AsterAPI(baseURL: baseURL, testDevice: device, session: URLSession(configuration: config), log: log,
                           clock: { clock.now }, sleep: { try await clock.sleep($0) })
        return (api, clock, log)
    }

    /// The thrown AsterAPIError's code; nil when the call returned.
    private func code(_ call: () async throws -> QuickSearchResult) async -> String? {
        do {
            _ = try await call()
            return nil
        } catch let error as AsterAPIError {
            return error.code
        } catch {
            return "not_an_api_error"
        }
    }

    /// Polls in real time (bounded) while the calls under test run; their pacing waits are the fake clock's.
    private func until(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), what)
    }

    private func ms(_ times: [Double]) -> [Int] { times.map { Int(($0 * 1000).rounded()) } }

    private func events(_ log: ProbeLog, _ names: Set<String>) -> [ProbeRecord] {
        log.tail(limit: 500).filter { names.contains($0.ev) }
    }

    /// Logs carry codes, counts and ms only: no record holds a word of either query.
    private func assertNoQueryText(_ log: ProbeLog, file: StaticString = #filePath, line: UInt = #line) {
        let records = (try? JSONEncoder().encode(log.tail(limit: 500))).map { String(decoding: $0, as: UTF8.self) } ?? ""
        XCTAssertFalse(records.isEmpty, file: file, line: line)
        for word in ["flat white", "bench cafe", "latte"] {
            XCTAssertFalse(records.lowercased().contains(word), "a log record carries \"\(word)\"", file: file, line: line)
        }
    }
}
