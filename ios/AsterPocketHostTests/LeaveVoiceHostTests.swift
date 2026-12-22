// Wave 2 leave-now L9 (docs/wave2/leave-now-design.md §4.1-§4.3, critique A5, B11, B12, G; the cal critique's B1): the
// conversation voice path through the REAL ToolRouter, ConversationController and LensController (hosted, Debug), with a
// LeaveNowController on stub sources and a hand-moved clock (LeaveNowHostTests' ManualLeaveClock) behind the leave hooks,
// set the way AppModel will set them (L11). The realtime client records what the app sends (`debugSentEventsForTests`);
// quick searches go to a URLProtocol that counts them per test. Server events are synthetic; synthetic trips and
// public-landmark coordinates only. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

/// Counts each host's requests (every harness has its own host) and answers M4's canned quick body, or never answers.
final class LeaveCountingURLProtocol: URLProtocol {
    private static let lock = NSLock()
    /// Guarded by `lock` (URLProtocol runs off the main actor).
    nonisolated(unsafe) private static var counts: [String: Int] = [:]
    nonisolated(unsafe) private static var hanging: Set<String> = []
    nonisolated(unsafe) private static var failing: Set<String> = []

    static func requests(host: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counts[host] ?? 0
    }

    static func hang(host: String) {
        lock.lock(); defer { lock.unlock() }
        hanging.insert(host)
    }

    /// The host's searches fail busy (HTTP 503 `quick_busy`: a failure whose problem card offers Try again).
    static func fail(host: String) {
        lock.lock(); defer { lock.unlock() }
        failing.insert(host)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url?.host ?? ""
        Self.lock.lock()
        Self.counts[host, default: 0] += 1
        let hangs = Self.hanging.contains(host)
        let fails = Self.failing.contains(host)
        Self.lock.unlock()
        guard !hangs, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: fails ? 503 : 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: fails ? Data("{\"code\":\"quick_busy\"}".utf8) : StubQuickURLProtocol.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class SilentTrack: CaptureTrackControl {
    var captureEnabled = false
    func setCaptureEnabled(_ enabled: Bool) { captureEnabled = enabled }
}

private final class SilentEarcons: EarconPlaying {
    func play(_ earcon: Earcon) {}
    func playFaultClose() {}
}

// MARK: - Leave-now's stub sources

@MainActor
private final class OneEventCalendar: LeaveCalendarReading {
    let events: [LeaveCalendarEvent]
    var access: CalendarAccess = .full
    var onChange: (() -> Void)?
    init(_ events: [LeaveCalendarEvent]) { self.events = events }
    func read(now: Date) -> LeaveCalendarRead { LeaveCalendarRead(events: events, access: .full, protectedData: true) }
}

@MainActor
private final class FixedLocation: LeaveLocating {
    var authorization: LocationAuth = .whenInUse
    var precise = true
    var onAuthorizationChange: (() -> Void)?
    let at: LeaveCoordinate
    let clock: ManualLeaveClock
    init(_ at: LeaveCoordinate, clock: ManualLeaveClock) {
        self.at = at
        self.clock = clock
    }
    func requestFix() async -> LeaveFix? { LeaveFix(coordinate: at, accuracy: 25, at: clock.now) }
    func recentMotion(now: Date) async -> [LeaveActivity] { [] }
    func requestWhenInUse() {}
    func requestAlways() {}
    func requestTemporaryPrecise() {}
}

@MainActor
private final class WalkRouting: LeaveRouting {
    /// Walking minutes by call.
    var walkMinutes: (Int) -> Double = { _ in 14 }
    private(set) var walkCalls = 0
    func walk(from: LeaveCoordinate, to: LeaveCoordinate) async -> LeaveFetch<LeaveETA> {
        walkCalls += 1
        let minutes = walkMinutes(walkCalls)
        return .ok(LeaveETA(travelSeconds: minutes * 60, distance: minutes * 80))
    }
    func transit(from: LeaveCoordinate, to: LeaveCoordinate, arriveBy: Date) async -> LeaveFetch<LeaveETA> { .failed("mk_5") }
    func search(_ text: String, near center: LeaveCoordinate, spanDegrees: Double) async -> LeaveFetch<[LeavePlaceCandidate]> {
        .ok([])
    }
    func geocode(_ text: String) async -> LeaveFetch<[LeavePlaceCandidate]> { .ok([]) }
}

// MARK: - Harness

@MainActor
private final class LeaveVoiceHarness {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("leave-voice-\(UUID().uuidString)")
    let host = "leave-\(UUID().uuidString.prefix(8).lowercased()).aster.invalid"
    let log: ProbeLog
    let realtime = RealtimeClient()
    let tools: ToolRouter
    let lens: LensController
    let conversation: ConversationController
    let clock: ManualLeaveClock
    let routing = WalkRouting()
    let leaveNow: LeaveNowController
    let suite = "leave-voice-\(UUID().uuidString)"
    let defaults: UserDefaults

    init(at start: Date, events: [LeaveCalendarEvent], from home: LeaveCoordinate, zone: TimeZone, hangingSearches: Bool,
         failingSearches: Bool) {
        let dir = self.dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = ProbeLog(directory: dir.appendingPathComponent("probe"))
        self.log = log
        let base = URL(string: "https://\(host)/")!
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: base.absoluteString)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LeaveCountingURLProtocol.self]
        let api = AsterAPI(baseURL: base, testDevice: device, session: URLSession(configuration: config))
        let display = LensDisplay()
        display.debugAcceptSendsForTests = true
        lens = LensController(display: display)
        let tools = ToolRouter(api: api, log: log)
        self.tools = tools
        conversation = ConversationController(realtime: realtime, audio: AudioRoute(), lens: LensDisplay(), tools: tools,
                                              speech: SpeechSource(), api: api, log: log)
        // Leave-now with stub sources, TfL off (MapKit only), on London time and the 24 h clock.
        let clock = ManualLeaveClock(start)
        self.clock = clock
        let defaults = UserDefaults(suiteName: suite)!
        self.defaults = defaults
        var x = ExperienceSettings()
        x.leaveTfL = false
        leaveNow = LeaveNowController(calendar: OneEventCalendar(events), location: FixedLocation(home, clock: clock),
                                      routing: routing, places: LeavePlaceCache(directory: dir.appendingPathComponent("LeaveNow")),
                                      clock: clock, log: log, defaults: defaults, settings: LeaveSettings(x))
        leaveNow.zone = { zone }
        leaveNow.uses24h = { true }
        if hangingSearches { LeaveCountingURLProtocol.hang(host: host) }
        if failingSearches { LeaveCountingURLProtocol.fail(host: host) }
        realtime.debugSentEventsForTests = []
        conversation.earcons = SilentEarcons()
        conversation.micGate = MicGate(track: SilentTrack(), earcons: SilentEarcons())
        conversation.lensController = lens
        // A live call (the channel itself is the Debug recorder).
        conversation.phase = .live
        conversation.channelOpen = true
    }

    /// The display up, as a started conversation has it, and the mic open by a deliberate Talk (Aster has spoken since).
    func start() async {
        var v = VoiceLensSnapshot()
        v.voice = .listening
        lens.voiceChanged(v)
        try? await Task.sleep(nanoseconds: 150_000_000)
        lens.debugForceAvailableForTests()
        conversation.gate.open(.userTalk)
        conversation.addressing.asterFinishedSpeaking(at: conversation.now)
        EarconMixer.shared.clearBargeIn()
    }

    /// The hooks as AppModel sets them (L11), with the controller's own clock standing in for the date the conversation
    /// passes (the synthetic Monday morning).
    func wire() {
        let leaveNow = self.leaveNow
        let clock = self.clock
        let addOns = conversation.addOns
        addOns.leaveLine = { _, includeTitle in leaveNow.contextLine(includeTitle: includeTitle, now: clock.now) }
        addOns.leaveAskedCard = { _ in leaveNow.askedCard(now: clock.now) }
        addOns.leaveLatchedCard = { _ in leaveNow.latchedCard(now: clock.now) }
        addOns.leaveRefresh = { await leaveNow.refreshNow(trigger: .voiceAsk) }
        addOns.leaveSearchAnswer = { query, matched, sent in leaveNow.searchAnswer(query: query, turnMatched: matched, cardSent: sent) }
    }

    func cleanUp() {
        tools.cancelAll()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    func server(_ event: RealtimeServerEvent) {
        conversation.handle(update: .server(event, receivedMonoNs: ProbeClock.monoNs()))
    }

    /// One wearer turn as server VAD sends it (the reply's response is created before the words land).
    func wearerTurn(item: String, response: String?, transcript: String?) {
        server(.speechStarted(itemId: item, audioStartMs: nil))
        server(.speechStopped(itemId: item, audioEndMs: nil))
        if let response { server(.responseCreated(responseId: response)) }
        if let transcript { server(.inputTranscriptCompleted(itemId: item, transcript: transcript)) }
    }

    func quickCall(_ id: String, _ query: String, response: String?) -> RealtimeFunctionCall {
        RealtimeFunctionCall(callId: id, name: "quick_search", arguments: "{\"query\":\"\(query)\",\"label\":\"Travel\"}",
                             itemId: nil, responseId: response)
    }

    var sent: [RealtimeClientEvent] { realtime.debugSentEventsForTests ?? [] }
    var creates: [RealtimeClientEvent] { sent.filter { $0.type == "response.create" } }
    var requests: Int { LeaveCountingURLProtocol.requests(host: host) }

    /// The context blocks sent so far (`sendContextNow`: a system item here, as the harness has no base instructions).
    var contexts: [String] {
        sent.compactMap { event -> String? in
            switch event {
            case .systemText(let text): return text.hasPrefix("## Context") ? text : nil
            case .sessionUpdate(let session):
                return session["instructions"]?.stringValue.flatMap { $0.contains("## Context") ? $0 : nil }
            default: return nil
            }
        }
    }

    /// The `metadata.aster_line` of the phone line's create sent last (r2's tag, as R2CreateGateHostTests reads it).
    var lastLineTag: String {
        guard case .responseCreateBody(let body)? = creates.last else { return "" }
        return body["metadata"]?[ScriptedLine.metadataKey]?.stringValue ?? ""
    }

    func records(_ ev: String) -> [ProbeRecord] { log.tail(limit: 800).filter { $0.ev == ev } }

    /// The asked leave cards that went up (the first and its one in-place update).
    var leaveCardsSent: Int { records("leave_card").filter { $0.data["sent"] == .bool(true) }.count }

    /// The leave card on the lens now, if the lens's card is one.
    var leaveOnLens: LensLeave? {
        guard lens.debugCardIdForTests != nil, case .leave(let card)? = lens.mirror?.frame.content else { return nil }
        return card
    }

    /// A problem card (a failed search's, with Try again) is the lens's card now.
    var problemOnLens: Bool {
        guard lens.debugCardIdForTests != nil, case .problem? = lens.mirror?.frame.content else { return false }
        return true
    }

    /// The function output sent for `callId`, decoded (waits for it, real time).
    func output(of callId: String, timeout: Double = 3) async -> JSONValue? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            for event in sent {
                if case .functionCallOutput(let id, let output) = event, id == callId { return JSONValue.decode(Data(output.utf8)) }
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    /// Polls (real time) until `condition` holds; false after `timeout` seconds.
    func eventually(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            await ManualLeaveClock.settle()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }
}

// MARK: - Tests

@MainActor
final class LeaveVoiceHostTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let home = LeaveCoordinate(51.5290, -0.1255)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)

    private func t(_ hhmm: String, _ seconds: Double = 0) -> Date {
        monday.at(hhmm, in: london)!.addingTimeInterval(seconds)
    }

    /// The 10:00 ML lecture at Bush House (a structured location: no place search).
    private var lecture: LeaveCalendarEvent {
        LeaveCalendarEvent(id: "evt-ml", title: "ML lecture", start: t("10:00"), end: t("11:00"), location: "Bush House",
                           placeTitle: "Bush House", geo: bushHouse, calendarId: "cal-1")
    }

    /// The display up, a 14 min walk planned at `planAt` (leave 09:41 for the 10:00), the hooks wired.
    private func harness(planAt: String = "09:35", wired: Bool = true, planned: Bool = true,
                         hangingSearches: Bool = false, failingSearches: Bool = false) async -> LeaveVoiceHarness {
        let h = LeaveVoiceHarness(at: t(planAt), events: [lecture], from: home, zone: london, hangingSearches: hangingSearches,
                                  failingSearches: failingSearches)
        await h.start()
        if planned { await h.leaveNow.refreshNow(trigger: .launch) }
        if wired { h.wire() }
        return h
    }

    // MARK: The quick_search shortcut (design §4.3, critique B12)

    func testQuickSearchShortcutOnLeaveTurn() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        // "When should I leave?": the reply's first words put the card he asked for up.
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Let me check. "))
        let up = await h.eventually { h.leaveCardsSent == 1 }
        XCTAssertTrue(up, "the asked card went up")
        // The model still searches for the travel time in the same response: the phone's maps answer it.
        let call = h.quickCall("call_q1", "how long to walk to Bush House", response: "resp_1")
        h.server(.functionCallArgumentsDone(call))
        h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: [call]))
        let outputRaw = await h.output(of: "call_q1")
        let output = try XCTUnwrap(outputRaw)
        XCTAssertEqual(output["status"], "answered")
        XCTAssertEqual(output["source"], "phone_maps")
        XCTAssertEqual(output["answer"], "Leave by 09:41 for the 10:00: 14 min walk (Apple Maps 09:35).")
        XCTAssertEqual(output["relative"], "in 6 min")
        XCTAssertEqual(output["note"]?.stringValue,
                       "From the phone's maps. The leave card is on the lens. Say the time first in one short sentence; do not search again.")
        for secret in ["ML lecture", "Bush", "51.5"] { XCTAssertFalse(output.encodedString().contains(secret), secret) }
        XCTAssertEqual(h.requests, 0, "no web search")
        XCTAssertTrue(h.records("quick_start").isEmpty)
        XCTAssertTrue(h.tools.board.items.isEmpty, "no task started")
        let shortcut = try XCTUnwrap(h.records("leave_search_shortcut").last)
        XCTAssertEqual(shortcut.data["call_id"], "call_q1")
        XCTAssertEqual(shortcut.data["used"], .bool(true))
        XCTAssertEqual(shortcut.data["why"], "answered")
        XCTAssertFalse(String(describing: shortcut.data).contains("Bush"), "never the query")
        // The model is asked to say it: one create.
        let created = await h.eventually { h.creates.count == 1 }
        XCTAssertTrue(created)
        XCTAssertEqual(h.creates.count, 1)
    }

    func testShortcutCoversARerunDroppedTravelSearch() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        // Turn 1 calls quick_search; his next words cut the response off before it completed.
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "Aster, quick question")
        let call = h.quickCall("call_q1", "how long to walk to Bush House", response: "resp_1")
        h.server(.functionCallArgumentsDone(call))
        h.server(.speechStarted(itemId: "item_2", audioStartMs: nil))
        h.server(.responseDone(responseId: "resp_1", status: "cancelled", functionCalls: [call], reason: "turn_detected"))
        h.server(.speechStopped(itemId: "item_2", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_2"))
        h.server(.inputTranscriptCompleted(itemId: "item_2", transcript: "and is it raining"))
        // The phone re-runs the cut-off lookup (ToolRouter.rerunDropped): its own maps answer it.
        let outputRaw = await h.output(of: "call_q1")
        let output = try XCTUnwrap(outputRaw)
        XCTAssertEqual(output["status"], "answered")
        XCTAssertEqual(output["source"], "phone_maps")
        XCTAssertEqual(h.records("tool_rerun").last?.data["started"], .bool(false))
        XCTAssertEqual(h.records("leave_search_shortcut").last?.data["why"], "answered")
        XCTAssertEqual(h.requests, 0)
        XCTAssertTrue(h.records("quick_start").isEmpty)
    }

    func testShortcutSpendsNoQuickCap() async throws {
        // Searches that never answer: three running would fill the board (TaskLimits.maxRunning).
        let h = await harness(hangingSearches: true)
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        for (i, query) in ["walk to Bush House", "how long to walk to Bush House", "travel time to Bush House"].enumerated() {
            h.tools.handleCompleted([h.quickCall("call_t\(i)", query, response: "resp_1")], responseHadAudio: false)
            let output = await h.output(of: "call_t\(i)")
            XCTAssertEqual(output?["status"], "answered", query)
        }
        XCTAssertTrue(h.tools.board.items.isEmpty)
        // A real search still gets its place on the board.
        h.tools.handleCompleted([h.quickCall("call_real", "price of a Pret flat white", response: "resp_1")], responseHadAudio: false)
        let outputRaw = await h.output(of: "call_real")
        let output = try XCTUnwrap(outputRaw)
        XCTAssertEqual(output["status"], "started")
        XCTAssertTrue(h.records("task_refused").isEmpty, "the cap was never spent")
        XCTAssertEqual(h.records("quick_start").count, 1)
        let asked = await h.eventually { h.requests == 1 }
        XCTAssertTrue(asked, "only the real search went to the server")
    }

    /// Critique B12: the shortcut runs before the board's admission, so with the board full (three searches that never
    /// answer) the trip's travel search still gets the phone's answer, and nothing is refused.
    func testAFullTaskBoardStillGetsThePhonesAnswer() async throws {
        let h = await harness(hangingSearches: true)
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        for (i, query) in ["price of a Pret flat white", "Pret opening hours on the Strand", "Lisbon weather tomorrow"].enumerated() {
            h.tools.handleCompleted([h.quickCall("call_r\(i)", query, response: "resp_1")], responseHadAudio: false)
            let output = await h.output(of: "call_r\(i)")
            XCTAssertEqual(output?["status"], "started", query)
        }
        XCTAssertEqual(h.tools.board.running.count, TaskLimits.maxRunning, "the board is full")
        h.tools.handleCompleted([h.quickCall("call_t", "how long to walk to Bush House", response: "resp_1")], responseHadAudio: false)
        let outputRaw = await h.output(of: "call_t")
        let output = try XCTUnwrap(outputRaw)
        XCTAssertEqual(output["status"], "answered")
        XCTAssertEqual(output["source"], "phone_maps")
        XCTAssertTrue(h.records("task_refused").isEmpty, "the phone's answer is never refused")
        XCTAssertEqual(h.tools.board.running.count, TaskLimits.maxRunning, "and takes no place on the board")
        // The board really is full: another web search is refused.
        h.tools.handleCompleted([h.quickCall("call_x", "price of a Pret croissant", response: "resp_1")], responseHadAudio: false)
        let refused = await h.output(of: "call_x")
        XCTAssertEqual(refused?["error"], "too_many_tasks")
        XCTAssertEqual(h.records("task_refused").count, 1)
    }

    /// A Try again the phone's maps answer: the shortcut runs before claimRetry, so no new task takes the failed one over.
    /// The failed search's "Searching" row and its problem card still go, as a later result's would: the lens never keeps
    /// saying it searches while Aster speaks the phone's answer.
    func testATryAgainThePhoneAnswersLeavesNoSearchingRow() async throws {
        // No plan yet: the travel search goes to the web, which fails (busy, so Try again is offered).
        let h = await harness(planned: false, failingSearches: true)
        defer { h.cleanUp() }
        h.tools.handleCompleted([h.quickCall("call_q1", "how long to walk to Bush House", response: nil)], responseHadAudio: false)
        let started = await h.output(of: "call_q1")
        XCTAssertEqual(started?["status"], "started")
        XCTAssertEqual(h.records("leave_search_shortcut").last?.data["why"], "no_plan")
        let failed = await h.eventually { h.problemOnLens }
        XCTAssertTrue(failed, "the failed search's problem card, with Try again")
        let frame = try XCTUnwrap(h.lens.debugCardIdForTests)
        // Leave-now plans meanwhile; he pinches Try again: the problem card becomes the task's "Searching" row.
        await h.leaveNow.refreshNow(trigger: .launch)
        XCTAssertTrue(h.tools.retryFailed(frameId: frame))
        XCTAssertTrue(h.lens.hasWorkSlot, "Searching")
        XCTAssertFalse(h.problemOnLens)
        // The model asks again; the phone's maps answer it (no second web search).
        h.tools.handleCompleted([h.quickCall("call_q2", "how long to walk to Bush House", response: nil)], responseHadAudio: false)
        let answered = await h.output(of: "call_q2")
        XCTAssertEqual(answered?["status"], "answered")
        XCTAssertEqual(h.records("leave_search_shortcut").last?.data["why"], "answered")
        XCTAssertEqual(h.requests, 1, "only the first, failed search went to the server")
        // The phone's reply ends (here without audio, so no 3 s wait): the row has ended with it; no problem card is back.
        h.server(.responseCreated(responseId: "resp_a"))
        h.server(.responseDone(responseId: "resp_a", status: "completed", functionCalls: []))
        let ended = await h.eventually(4) { !h.lens.hasWorkSlot }
        XCTAssertTrue(ended, "no Searching row is left on the lens")
        XCTAssertFalse(h.problemOnLens)
    }

    func testQuickSearchRunsForNonTravelQuery() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        h.tools.handleCompleted([h.quickCall("call_q1", "price of a Pret flat white", response: "resp_1")], responseHadAudio: false)
        let outputRaw = await h.output(of: "call_q1")
        let output = try XCTUnwrap(outputRaw)
        XCTAssertEqual(output["status"], "started")
        let shortcut = try XCTUnwrap(h.records("leave_search_shortcut").last)
        XCTAssertEqual(shortcut.data["used"], .bool(false))
        XCTAssertEqual(shortcut.data["why"], "not_travel")
        XCTAssertEqual(h.records("quick_start").count, 1)
        let asked = await h.eventually { h.requests == 1 }
        XCTAssertTrue(asked)
    }

    func testStaleOrMissingPlanFallsBackToSearch() async throws {
        // A plan evaluated more than 3 min ago is not the phone's to answer from: the search runs as today.
        do {
            let h = await harness()
            h.clock.set(t("09:39"))
            h.tools.handleCompleted([h.quickCall("call_q1", "how long to walk to Bush House", response: nil)], responseHadAudio: false)
            let output = await h.output(of: "call_q1")
            XCTAssertEqual(output?["status"], "started")
            XCTAssertEqual(h.records("leave_search_shortcut").last?.data["why"], "stale")
            XCTAssertEqual(h.records("quick_start").count, 1)
            let asked = await h.eventually { h.requests == 1 }
            XCTAssertTrue(asked)
            h.cleanUp()
        }
        // No plan yet (leave-now has not run): the same.
        do {
            let h = await harness(planned: false)
            h.tools.handleCompleted([h.quickCall("call_q1", "how long to walk to Bush House", response: nil)], responseHadAudio: false)
            let output = await h.output(of: "call_q1")
            XCTAssertEqual(output?["status"], "started")
            XCTAssertEqual(h.records("leave_search_shortcut").last?.data["why"], "no_plan")
            h.cleanUp()
        }
        // Leave-now not wired (the hooks nil): exactly today, and nothing is logged.
        do {
            let h = await harness(wired: false)
            h.tools.handleCompleted([h.quickCall("call_q1", "how long to walk to Bush House", response: nil)], responseHadAudio: false)
            let output = await h.output(of: "call_q1")
            XCTAssertEqual(output?["status"], "started")
            XCTAssertTrue(h.records("leave_search_shortcut").isEmpty)
            XCTAssertEqual(h.records("quick_start").count, 1)
            h.cleanUp()
        }
    }

    func testOriginNamedFallsBackToSearch() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        // Another starting point: the plan is from where he is, so the web search runs.
        h.tools.handleCompleted([h.quickCall("call_q1", "how long to walk from Waterloo to Bush House", response: "resp_1")],
                                responseHadAudio: false)
        let other = await h.output(of: "call_q1")
        XCTAssertEqual(other?["status"], "started")
        XCTAssertEqual(h.records("leave_search_shortcut").last?.data["why"], "other_origin")
        XCTAssertEqual(h.records("quick_start").count, 1)
        // "From here" is where he is: answered.
        h.tools.handleCompleted([h.quickCall("call_q2", "how long to walk from here to Bush House", response: "resp_1")],
                                responseHadAudio: false)
        let here = await h.output(of: "call_q2")
        XCTAssertEqual(here?["status"], "answered")
        XCTAssertEqual(h.records("quick_start").count, 1)
    }

    // MARK: The card he asked for (design §4.2, critique B11)

    func testShortcutPutsTheAskedCardUpWhenTheModelSearchedFirst() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        // The words land before any reply audio (no card yet), and the model searches before saying anything.
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        XCTAssertNil(h.leaveOnLens)
        let call = h.quickCall("call_q1", "how long to walk to my lecture", response: "resp_1")
        h.server(.functionCallArgumentsDone(call))
        h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: [call]))
        let outputRaw = await h.output(of: "call_q1")
        let output = try XCTUnwrap(outputRaw)
        XCTAssertEqual(output["status"], "answered")
        // The claim was made with the answer, before the card's send: no other card can take the turn.
        XCTAssertTrue(h.tools.leaveIntentUp(turn: h.conversation.wearerTurnCount))
        XCTAssertTrue(h.tools.phoneIntentDone(turn: h.conversation.wearerTurnCount))
        XCTAssertEqual(output["note"]?.stringValue, "From the phone's maps. Say the time first in one short sentence; do not search again.",
                       "the card was not up when the answer was made")
        let up = await h.eventually { h.leaveOnLens != nil }
        XCTAssertTrue(up, "the card went up though the reply is the phone's")
        let card = try XCTUnwrap(h.leaveOnLens)
        XCTAssertEqual(card.kind, .asked)
        XCTAssertEqual(card.leaveAt, t("09:41"))
        XCTAssertEqual(card.hero, "Leave in 6 min")
        XCTAssertEqual(card.title, "ML lecture")
        XCTAssertEqual(h.lens.debugCardOriginForTests, .provider)
        // The reply to the phone's answer (phone origin) puts up nothing more, and no fallback card covers it.
        let created = await h.eventually { h.creates.count == 1 }
        XCTAssertTrue(created)
        h.server(.responseCreated(responseId: "resp_2"))
        h.server(.outputTranscriptDelta(responseId: "resp_2", delta: "Leave by 9:41; it's a fourteen-minute walk."))
        h.server(.responseDone(responseId: "resp_2", status: "completed", functionCalls: []))
        await ManualLeaveClock.settle()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(h.leaveCardsSent, 1)
        XCTAssertTrue(h.records("phone_intent_card").isEmpty)
        XCTAssertEqual(h.records("leave_voice").last?.data["trigger"], "search")
        XCTAssertEqual(h.records("leave_voice").last?.data["form"], "when")
    }

    func testModelShowCardKeptOffWhileLeaveCardUp() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Leave by 9:41. "))
        let up = await h.eventually { h.leaveOnLens != nil }
        XCTAssertTrue(up)
        let leaveId = h.lens.debugCardIdForTests
        // The model's own card for the same answer: not sent, and it is told why.
        for kind in ["fact", "answer", "figure", "points"] {
            let args = try XCTUnwrap(ToolRouter.decodeCard("{\"kind\":\"\(kind)\",\"title\":\"09:41\",\"lines\":[\"14 min walk\"]}"))
            let result = await h.conversation.toolRouterPresentCard(args, callId: "call_\(kind)")
            XCTAssertFalse(result.sent, kind)
            XCTAssertEqual(result.reason, .duplicate, kind)
            XCTAssertEqual(result.note, LeaveVoice.keptNote, kind)
        }
        XCTAssertEqual(h.lens.debugCardIdForTests, leaveId, "the leave card stays")
        XCTAssertEqual(h.records("leave_kept").count, 4)
        // Other kinds are not the leave card's to keep.
        let list = try XCTUnwrap(ToolRouter.decodeCard("{\"kind\":\"list\",\"title\":\"Pack\",\"items\":[\"Laptop\",\"Charger\"]}"))
        let listed = await h.conversation.toolRouterPresentCard(list, callId: "call_list")
        XCTAssertNotEqual(listed.note, LeaveVoice.keptNote)
        // A later turn's card is not kept by it.
        h.server(.speechStarted(itemId: "item_2", audioStartMs: nil))
        let next = try XCTUnwrap(ToolRouter.decodeCard("{\"kind\":\"answer\",\"title\":\"Sunny\",\"lines\":[\"Dry all day\"]}"))
        let later = await h.conversation.toolRouterPresentCard(next, callId: "call_next")
        XCTAssertNotEqual(later.note, LeaveVoice.keptNote)
    }

    func testAskedCardGoesUpOnceAfterTheCalendarIntent() async throws {
        do {
            let h = await harness()
            // History keeps the conversation (design §4.2: the card goes there too, title-free).
            let history = HistoryStore(directory: h.dir.appendingPathComponent("history"))
            h.conversation.history = history
            history.begin()
            // Transcript first (no audio: nothing yet), then the reply's first words: one card, the asked kind.
            h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
            XCTAssertTrue(h.records("leave_voice").isEmpty)
            // Responsive round (fast-reply): no context goes while Aster's reply runs (it could only bust the next reply's
            // prompt cache sooner); the transcript's change and the card's go together once the floor is free.
            let contextsBeforeCard = h.contexts.count
            h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Leave by 9:41; "))
            h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "it's a fourteen-minute walk."))
            let up = await h.eventually { h.leaveOnLens != nil }
            XCTAssertTrue(up)
            let card = try XCTUnwrap(h.leaveOnLens)
            XCTAssertEqual(card.kind, .asked)
            XCTAssertEqual(card.leaveAt, t("09:41"))
            // The model's line and the card read the same clock (the latched line's zone and 24 h rule).
            XCTAssertEqual(card.hero, "Leave in 6 min")
            XCTAssertEqual(card.sub.first, "by 09:41 · 14 min walk")
            XCTAssertEqual(card.source, "Apple Maps · 09:35")
            XCTAssertEqual(h.lens.debugCardOriginForTests, .provider)
            // What the card leaves behind (design §4.2): its lines for "save that", one History card with the title-free
            // summary (no title, no place), and a context update that tells the model what the lens shows.
            XCTAssertEqual(h.conversation.lastCardLines, CardText.lines(of: .leave(card)))
            let kept = history.current?.cards.filter { $0.kind == "leave" } ?? []
            XCTAssertEqual(kept.count, 1, "one History card")
            XCTAssertEqual(kept.first?.summary, card.historySummary)
            XCTAssertEqual(kept.first?.sent, true)
            for secret in ["ML lecture", "Bush House"] {
                XCTAssertFalse(kept.first?.summary.contains(secret) ?? true, "History: \(secret)")
            }
            // Longer than the 1 s settle a change used to go after, the reply still running.
            _ = await h.eventually(1.3) { h.contexts.count > contextsBeforeCard }
            XCTAssertEqual(h.contexts.count, contextsBeforeCard, "no context while the reply runs")
            // A late copy of the transcript is the same turn: nothing more.
            h.server(.inputTranscriptCompleted(itemId: "item_1", transcript: "When should I leave?"))
            h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: []))
            let told = await h.eventually(2.5) { h.contexts.count > contextsBeforeCard }
            XCTAssertTrue(told, "a context update follows the card once the reply is over")
            XCTAssertTrue(h.contexts.last?.contains(card.lensShowsSummary) == true, h.contexts.last ?? "no context")
            await ManualLeaveClock.settle()
            try? await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(h.leaveCardsSent, 1)
            XCTAssertEqual(h.records("leave_voice").count, 1)
            XCTAssertEqual(h.records("leave_voice").last?.data["trigger"], "reply")
            XCTAssertEqual(h.records("leave_voice").last?.data["form"], "when")
            XCTAssertTrue(h.records("phone_intent_card").isEmpty, "no weather or time card")
            XCTAssertEqual(h.records("leave_card").last?.data["path"], "asked")
            for record in h.records("leave_card") + h.records("leave_voice") {
                XCTAssertFalse(String(describing: record.data).contains("ML lecture"), "codes only")
            }
            h.cleanUp()
        }
        // Quiet mode: the reply is text, so the phone puts no card up (as for weather); nor does a search it answers.
        do {
            let h = await harness()
            h.conversation.setQuiet(true, source: .voice, persist: false)
            XCTAssertTrue(h.conversation.quietTarget)
            h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
            h.server(.outputTextDelta(responseId: "resp_1", delta: "Leave by 9:41."))
            let call = h.quickCall("call_q1", "how long to walk to my lecture", response: "resp_1")
            h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: [call]))
            let output = await h.output(of: "call_q1")
            XCTAssertEqual(output?["status"], "answered")
            await ManualLeaveClock.settle()
            try? await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertNil(h.leaveOnLens)
            XCTAssertTrue(h.records("leave_card").isEmpty)
            XCTAssertFalse(h.tools.leaveIntentUp(turn: h.conversation.wearerTurnCount))
            h.cleanUp()
        }
        // Leave-now not wired: the turn is today's (no card, nothing logged).
        do {
            let h = await harness(wired: false)
            h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
            h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Leave by 9:41."))
            await ManualLeaveClock.settle()
            try? await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertNil(h.leaveOnLens)
            XCTAssertTrue(h.records("leave_voice").isEmpty)
            XCTAssertFalse(h.tools.leaveIntentUp(turn: h.conversation.wearerTurnCount))
            h.cleanUp()
        }
    }

    func testNoFallbackOrSpokenCardOverTheLeaveCard() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        // Critique G: with spoken cards on, the reply's "9:41" would become a card over the leave card.
        h.conversation.experience.flagSpokenCards = true
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Leave by 9:41; it's a fourteen-minute walk."))
        let up = await h.eventually { h.leaveOnLens != nil }
        XCTAssertTrue(up)
        let leaveId = h.lens.debugCardIdForTests
        h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: []))
        await ManualLeaveClock.settle()
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(h.lens.debugCardIdForTests, leaveId, "the leave card stays")
        XCTAssertEqual(h.records("card_fallback").last?.data["reason"], "leave")
        XCTAssertEqual(h.records("card_fallback").last?.data["built"], .bool(false))
        XCTAssertTrue(h.records("spoken_card").filter { $0.data["sent"] == .bool(true) }.isEmpty)
        // A reply in the same turn cut off by its token limit gets no remainder card over it either.
        h.server(.responseCreated(responseId: "resp_2"))
        h.server(.outputTranscriptDelta(responseId: "resp_2", delta: "It's a fourteen-minute walk to Bush House, so if you leave by"))
        h.server(.responseDone(responseId: "resp_2", status: "incomplete", functionCalls: [], reason: "max_output_tokens"))
        await ManualLeaveClock.settle()
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(h.lens.debugCardIdForTests, leaveId)
        XCTAssertTrue(h.records("reply_remainder_card").filter { $0.data["sent"] == .bool(true) }.isEmpty)
    }

    func testRefreshMovesTheAskedCardInPlaceOnce() async throws {
        // Planned at 09:20 (14 min walk: leave 09:41); asked at 09:31, when the plan is 11 min old: the card shows what the
        // model was given at once, then the refresh walks 18 min (leave 09:37) and moves it in place, once.
        let h = await harness(planAt: "09:20")
        defer { h.cleanUp() }
        h.routing.walkMinutes = { call in call == 1 ? 14 : 18 }
        h.clock.set(t("09:31"))
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Leave by 9:41. "))
        let moved = await h.eventually { h.leaveCardsSent == 2 }
        XCTAssertTrue(moved, "the first card and its one update")
        let card = try XCTUnwrap(h.leaveOnLens)
        XCTAssertEqual(card.kind, .asked)
        XCTAssertEqual(card.leaveAt, t("09:37"))
        XCTAssertEqual(card.hero, "Leave in 6 min")
        let sends = h.records("leave_card")
        XCTAssertEqual(sends.map { $0.data["update"] }, [.bool(false), .bool(true)])
        XCTAssertEqual(h.routing.walkCalls, 2)
        // The model's line moved with it.
        XCTAssertTrue(h.leaveNow.contextLine(includeTitle: true, now: h.clock.now)?.text.contains("by 09:37") == true)
        XCTAssertTrue(h.conversation.buildContext().leaveLine?.contains("by 09:37") == true)
        // Nothing more for the turn: the late transcript and the reply's end change nothing.
        h.server(.inputTranscriptCompleted(itemId: "item_1", transcript: "When should I leave?"))
        h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: []))
        await ManualLeaveClock.settle()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(h.leaveCardsSent, 2)
        XCTAssertEqual(h.routing.walkCalls, 2)
    }

    func testRefreshNeverBringsBackACardThatLeft() async throws {
        let h = await harness(planAt: "09:20")
        defer { h.cleanUp() }
        h.routing.walkMinutes = { call in call == 1 ? 14 : 18 }
        h.clock.set(t("09:31"))
        // The refresh lands only when the test says.
        let release = ManualLeaveClock.Waiter()
        let leaveNow = h.leaveNow
        h.conversation.addOns.leaveRefresh = {
            await withCheckedContinuation { release.park($0) }
            return await leaveNow.refreshNow(trigger: .voiceAsk)
        }
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Leave by 9:41. "))
        let up = await h.eventually { h.leaveCardsSent == 1 }
        XCTAssertTrue(up)
        // Another card takes the lens before the refresh lands.
        let other = await h.lens.presentAppCard(.answer(hero: "Sunny", lines: ["Dry all day"], provenance: nil), rail: nil)
        XCTAssertTrue(other.sent)
        release.fire()
        let settled = await h.eventually { h.records("leave_card").count == 2 }
        XCTAssertTrue(settled)
        XCTAssertEqual(h.lens.debugCardIdForTests, other.cardId, "never brought back")
        let update = try XCTUnwrap(h.records("leave_card").last)
        XCTAssertEqual(update.data["update"], .bool(true))
        XCTAssertEqual(update.data["sent"], .bool(false))
        XCTAssertEqual(update.data["reason"], "gone")
        XCTAssertNil(h.leaveOnLens)
    }

    /// Landing nit (merge skeptic, 26 Oct): a renewal swap is no new conversation. One forced while the asked card's refresh
    /// runs bumps `generation` (the call's count); the card's one in-place update still goes up, as it checks
    /// `conversationSeq`, which only a conversation opening or closing moves (as main's endAfterEndingNotice does).
    func testARenewalSwapDuringTheRefreshStillMovesTheAskedCardOnce() async throws {
        let h = await harness(planAt: "09:20")
        defer { h.cleanUp() }
        h.routing.walkMinutes = { call in call == 1 ? 14 : 18 }
        h.clock.set(t("09:31"))
        // The refresh lands only when the test says.
        let release = ManualLeaveClock.Waiter()
        let leaveNow = h.leaveNow
        h.conversation.addOns.leaveRefresh = {
            await withCheckedContinuation { release.park($0) }
            return await leaveNow.refreshNow(trigger: .voiceAsk)
        }
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Leave by 9:41. "))
        let up = await h.eventually { h.leaveCardsSent == 1 }
        XCTAssertTrue(up)
        h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: []))
        // The next call is ready (the Debug standby, as R2CreateGateHostTests has it) and the swap is forced at the deadline.
        let generation = h.conversation.generation
        let conversation = h.conversation.conversationSeq
        h.conversation.options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1)
        let at = h.conversation.now
        h.conversation.sessionStart = at - 850
        h.conversation.renewal.ready = RenewalRun.ReadyCall(
            answer: SDPAnswer(sdp: "", callId: "rtc_next", model: nil, maxSessionSeconds: 900), instructions: nil,
            overlapSeconds: 10, exchangeStartedAt: at - 1, connectedAt: at - 1)
        h.realtime.debugStandbyReadyForTests = true
        h.conversation.swapToRenewedCall(at: at, forced: true, why: "deadline")
        XCTAssertEqual(h.records("conv_renew").last?.data["phase"], "swap", "swapped")
        XCTAssertNotEqual(h.conversation.generation, generation, "the swap moved the call's count")
        XCTAssertEqual(h.conversation.conversationSeq, conversation, "the same conversation")
        // The refresh lands: an 18 min walk now, leave 09:37.
        release.fire()
        let moved = await h.eventually { h.leaveCardsSent == 2 }
        XCTAssertTrue(moved, "the update still goes up")
        XCTAssertEqual(h.leaveOnLens?.leaveAt, t("09:37"))
        XCTAssertEqual(h.records("leave_card").map { $0.data["update"] }, [.bool(false), .bool(true)])
    }

    /// Landing nit (the final check): the update's other half. A conversation that ends, and the next one that starts,
    /// while the asked card's refresh waits get no update: the card stays on the lens and the turn book as it was, so only
    /// the update's `conversationSeq` check keeps a stale card out of the new conversation (in the app, the teardown's
    /// cancelAll also resets the turn book, so `mayUpdate` would stop it as well).
    func testANewConversationDuringTheRefreshGetsNoUpdate() async throws {
        let h = await harness(planAt: "09:20")
        defer { h.cleanUp() }
        h.routing.walkMinutes = { call in call == 1 ? 14 : 18 }
        h.clock.set(t("09:31"))
        // The refresh lands only when the test says.
        let release = ManualLeaveClock.Waiter()
        let leaveNow = h.leaveNow
        h.conversation.addOns.leaveRefresh = {
            await withCheckedContinuation { release.park($0) }
            return await leaveNow.refreshNow(trigger: .voiceAsk)
        }
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Leave by 9:41. "))
        let up = await h.eventually { h.leaveCardsSent == 1 }
        XCTAssertTrue(up, "the asked card went up")
        // `conversationSeq` moves twice, as one conversation's end and the next one's start move it; no call swaps.
        let generation = h.conversation.generation
        let conversation = h.conversation.conversationSeq
        h.conversation.conversationOpen.toggle()
        h.conversation.conversationOpen.toggle()
        XCTAssertEqual(h.conversation.conversationSeq, conversation + 2)
        XCTAssertEqual(h.conversation.generation, generation, "the same call")
        // The refresh lands (an 18 min walk now, leave 09:37): the card is not moved in the new conversation.
        release.fire()
        let moved = await h.eventually(1.5) { h.leaveCardsSent == 2 }
        XCTAssertFalse(moved, "no update in the next conversation")
        XCTAssertEqual(h.leaveOnLens?.leaveAt, t("09:41"), "the card is unchanged")
        XCTAssertEqual(h.records("leave_card").map { $0.data["update"] }, [.bool(false)], "no update logged")
    }

    // MARK: The card's guards and the server-VAD order

    /// The wearer-origin guard: r2's markAddressed runs on any reply's first words, so after the model declines a
    /// side-talk "when should I leave?", only this guard keeps a phone line's first words from putting the card up.
    func testAPhoneRepliesFirstWordsNeverPutTheAskedCardUp() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        // The model declines the turn: its response only waits.
        let wait = RealtimeFunctionCall(callId: "call_w", name: AsterTool.waitForUser.rawValue, arguments: "{}", itemId: nil,
                                        responseId: "resp_1")
        h.server(.functionCallArgumentsDone(wait))
        h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: [wait]))
        XCTAssertFalse(h.conversation.turnAddressed, "declined")
        // A phone line goes out (the phone's own create, tagged) and its first words arrive.
        let line = "A synthetic phone line at nine thirty."
        let createsBefore = h.creates.count
        h.tools.speak(line, reason: "notice:battery_low")
        let created = await h.eventually { h.creates.count > createsBefore }
        XCTAssertTrue(created, "the phone line's create")
        h.server(.responseCreated(responseId: "resp_p", metadata: [ScriptedLine.metadataKey: h.lastLineTag]))
        h.server(.outputTranscriptDelta(responseId: "resp_p", delta: line))
        XCTAssertTrue(h.conversation.turnAddressed, "the reply's first words marked the turn addressed")
        await ManualLeaveClock.settle()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(h.leaveOnLens)
        XCTAssertTrue(h.records("leave_voice").isEmpty)
        XCTAssertFalse(h.tools.leaveIntentUp(turn: h.conversation.wearerTurnCount))
        XCTAssertFalse(h.tools.phoneIntentDone(turn: h.conversation.wearerTurnCount))
    }

    /// The this-turn's-words guard: his next turn's reply starting before its own words land never takes the last turn's
    /// leave question (and so never claims the turn before its transcript is in).
    func testANewTurnNeverTakesTheLastTurnsWords() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Leave by 9:41. "))
        let up = await h.eventually { h.leaveCardsSent == 1 }
        XCTAssertTrue(up)
        h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: []))
        // His next turn: the reply's first words arrive before its transcript (server VAD).
        h.wearerTurn(item: "item_2", response: "resp_2", transcript: nil)
        h.server(.outputTranscriptDelta(responseId: "resp_2", delta: "You're welcome. "))
        await ManualLeaveClock.settle()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(h.records("leave_voice").count, 1, "the last turn's words are not this turn's")
        XCTAssertFalse(h.tools.leaveIntentUp(turn: h.conversation.wearerTurnCount))
        XCTAssertFalse(h.tools.phoneIntentDone(turn: h.conversation.wearerTurnCount), "the turn is not claimed")
        // Its own words land: not a leave question, so still nothing.
        h.server(.inputTranscriptCompleted(itemId: "item_2", transcript: "Great, thank you."))
        await ManualLeaveClock.settle()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(h.records("leave_voice").count, 1)
        XCTAssertEqual(h.leaveCardsSent, 1)
    }

    /// Server VAD's common order: the reply starts before his words land; the card goes up where they land, once.
    func testReplyAudioBeforeTheWordsGivesOneCardWhenTheyLand() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: nil)
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Leave by 9:41; "))
        await ManualLeaveClock.settle()
        XCTAssertTrue(h.records("leave_voice").isEmpty, "no words yet")
        XCTAssertNil(h.leaveOnLens)
        h.server(.inputTranscriptCompleted(itemId: "item_1", transcript: "When should I leave?"))
        let up = await h.eventually { h.leaveOnLens != nil }
        XCTAssertTrue(up, "the card goes up where the words land")
        XCTAssertEqual(h.records("leave_voice").count, 1)
        XCTAssertEqual(h.records("leave_voice").last?.data["trigger"], "transcript")
        XCTAssertEqual(h.lens.debugCardOriginForTests, .provider)
        // The rest of the reply and its end add nothing.
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "it's a fourteen-minute walk."))
        h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: []))
        await ManualLeaveClock.settle()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(h.leaveCardsSent, 1)
        XCTAssertEqual(h.records("leave_voice").count, 1)
        XCTAssertTrue(h.records("phone_intent_card").isEmpty)
    }

    /// The addressed-turn guard: reply audio can start before the reply's first words, and his words can land in between.
    /// Outside the follow-up window the turn is not addressed yet, so the card waits for the reply's words (which address
    /// it) and goes up there, once.
    func testTheAskedCardWaitsForAnAddressedTurn() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.server(.speechStarted(itemId: "item_1", audioStartMs: nil))
        h.conversation.turnAddressed = false
        h.server(.speechStopped(itemId: "item_1", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_1"))
        h.server(.outputAudioBufferStarted(responseId: "resp_1"))
        h.server(.inputTranscriptCompleted(itemId: "item_1", transcript: "When should I leave?"))
        await ManualLeaveClock.settle()
        XCTAssertFalse(h.conversation.turnAddressed)
        XCTAssertTrue(h.records("leave_voice").isEmpty, "not addressed yet: no card where the words land")
        XCTAssertNil(h.leaveOnLens)
        XCTAssertFalse(h.tools.phoneIntentDone(turn: h.conversation.wearerTurnCount), "and the turn is not claimed")
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Leave by 9:41. "))
        let up = await h.eventually { h.leaveOnLens != nil }
        XCTAssertTrue(up, "the reply's words address the turn: the card goes up there")
        XCTAssertEqual(h.records("leave_voice").count, 1)
        XCTAssertEqual(h.records("leave_voice").last?.data["trigger"], "reply")
    }

    /// The lens guard: with the lens not taking a phone card (he hid it), the leave question is noted for the turn
    /// (`leave_voice` lens false) but no card is claimed, so nothing keeps the model's own card off with "the leave card is
    /// on the lens", and no fallback is held, for a card that is not there.
    func testTheAskedCardNeedsALensThatTakesIt() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.lens.hideLens(source: .voice)
        XCTAssertFalse(h.conversation.lensAcceptsFallbackCard)
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Leave by 9:41. "))
        await ManualLeaveClock.settle()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(h.records("leave_voice").count, 1)
        XCTAssertEqual(h.records("leave_voice").last?.data["lens"], .bool(false))
        XCTAssertFalse(h.tools.leaveIntentUp(turn: h.conversation.wearerTurnCount), "no leave card claimed")
        XCTAssertTrue(h.records("leave_card").isEmpty, "nothing sent")
        // The model's own card for the answer is not kept off for a leave card that is not there.
        let args = try XCTUnwrap(ToolRouter.decodeCard("{\"kind\":\"fact\",\"title\":\"09:41\",\"lines\":[\"14 min walk\"]}"))
        let result = await h.conversation.toolRouterPresentCard(args, callId: "call_fact")
        XCTAssertNotEqual(result.note, LeaveVoice.keptNote)
        XCTAssertTrue(h.records("leave_kept").isEmpty)
        // Nor is the fallback held for it.
        h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: []))
        await ManualLeaveClock.settle()
        XCTAssertNotEqual(h.records("card_fallback").last?.data["reason"], "leave")
    }

    // MARK: The phone-intent chain (schedule.json shared infra #5)

    /// Through the chain: each entry decides at its own trigger points, once per turn. The time card goes up at the reply's
    /// first words; the calendar decides at a real tool call once that call addresses the turn; the leave card is never
    /// decided at a tool call (it needs the reply's words) and goes up at them.
    func testTheChainAsksEachEntryAtItsOwnTriggers() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        // The time: no reply audio yet, nothing; then the reply's first words put the phone's card up, once.
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "What time is it?")
        XCTAssertTrue(h.records("phone_intent_card").isEmpty, "no reply audio yet")
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Here is the time. "))
        let time = await h.eventually { h.records("phone_intent_card").count == 1 }
        XCTAssertTrue(time)
        XCTAssertEqual(h.records("phone_intent_card").last?.data["intent"], "time")
        h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: []))
        // A calendar question outside the follow-up window waits for the turn to be addressed; the model's `schedule` call
        // addresses it, and the calendar decides there (the streamed call owns the frame: route none, already shown).
        h.server(.speechStarted(itemId: "item_2", audioStartMs: nil))
        h.conversation.turnAddressed = false
        h.server(.speechStopped(itemId: "item_2", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_2"))
        h.server(.inputTranscriptCompleted(itemId: "item_2", transcript: "What does Friday look like?"))
        XCTAssertTrue(h.records("calendar_intent").isEmpty, "not addressed yet")
        h.server(.functionCallArgumentsDone(RealtimeFunctionCall(callId: "call_s", name: AsterTool.schedule.rawValue,
                                                                 arguments: "{\"ask\":\"day\",\"day\":\"friday\"}",
                                                                 itemId: nil, responseId: "resp_2")))
        XCTAssertEqual(h.records("calendar_intent").count, 1)
        XCTAssertEqual(h.records("calendar_intent").last?.data["trigger"], "tool_call")
        XCTAssertEqual(h.records("calendar_intent").last?.data["route"], "none")
        h.server(.responseDone(responseId: "resp_2", status: "completed", functionCalls: []))
        // A leave question whose reply audio starts before its first words: a real tool call addresses the turn, but the
        // leave card waits for the words.
        h.server(.speechStarted(itemId: "item_3", audioStartMs: nil))
        h.conversation.turnAddressed = false
        h.server(.speechStopped(itemId: "item_3", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_3"))
        h.server(.inputTranscriptCompleted(itemId: "item_3", transcript: "When should I leave?"))
        h.server(.outputAudioBufferStarted(responseId: "resp_3"))
        h.server(.functionCallArgumentsDone(RealtimeFunctionCall(callId: "call_r", name: AsterTool.recall.rawValue,
                                                                 arguments: "{\"query\":\"lecture\"}", itemId: nil,
                                                                 responseId: "resp_3")))
        XCTAssertTrue(h.conversation.turnAddressed, "the tool call addressed the turn")
        await ManualLeaveClock.settle()
        XCTAssertTrue(h.records("leave_voice").isEmpty, "a tool call is not the leave card's trigger")
        h.server(.outputTranscriptDelta(responseId: "resp_3", delta: "Leave by 9:41. "))
        let up = await h.eventually { h.leaveOnLens != nil }
        XCTAssertTrue(up)
        XCTAssertEqual(h.records("leave_voice").count, 1)
        XCTAssertEqual(h.records("leave_voice").last?.data["trigger"], "reply")
        // One claim per turn: nothing else decided any of the three turns.
        XCTAssertEqual(h.records("phone_intent_card").count, 1)
        XCTAssertEqual(h.records("calendar_intent").count, 1)
    }

    /// The claim query (fast-answers' exclusion list): a voice command first, then the entries in the chain's order, each by
    /// its own parser; the leave card's needs the trip ahead. It only reads: nothing is claimed or logged.
    func testTheClaimQueryNamesWhoWouldClaimTheWords() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        let c = h.conversation
        XCTAssertEqual(c.phoneIntentClaimant(of: "When should I leave?"), .entry(.leave))
        XCTAssertEqual(c.phoneIntentClaimant(of: "How long to my lecture?"), .entry(.leave))
        XCTAssertEqual(c.phoneIntentClaimant(of: "Pull up my calendar"), .entry(.calendar))
        XCTAssertEqual(c.phoneIntentClaimant(of: "What's on tomorrow?"), .entry(.calendar))
        XCTAssertEqual(c.phoneIntentClaimant(of: "What time is it?"), .entry(.phoneIntentCard))
        XCTAssertEqual(c.phoneIntentClaimant(of: "What's next?"), .voiceCommand)
        XCTAssertNil(c.phoneIntentClaimant(of: "How much is a flat white at Pret?"))
        XCTAssertNil(c.phoneIntentClaimant(of: "When should I leave for the airport?"), "another destination is the model's")
        // A read: no claim, no log.
        XCTAssertFalse(h.tools.phoneIntentDone(turn: c.wearerTurnCount))
        for ev in ["leave_voice", "leave_card", "calendar_intent", "phone_intent_card"] {
            XCTAssertTrue(h.records(ev).isEmpty, ev)
        }
        // Leave-now not wired: a leave question is nobody's (the model answers it); the other entries are unchanged.
        let bare = await harness(wired: false)
        defer { bare.cleanUp() }
        XCTAssertNil(bare.conversation.phoneIntentClaimant(of: "When should I leave?"))
        XCTAssertEqual(bare.conversation.phoneIntentClaimant(of: "What time is it?"), .entry(.phoneIntentCard))
    }

    /// The claim query reads the trip ahead through the read-only hook (+Leave `leaveIntentAhead`): asked between his ask
    /// and that ask's refresh, it never restarts the ask (LeaveNowController's askedCard keeps the card he was shown for its
    /// one in-place update, within 3.5 s of his words). Here something asks 3 s after his words and the refresh lands at
    /// 5 s: past the bound, so the card he was shown stays as it is.
    func testAClaimQueryBetweenHisAskAndItsRefreshLeavesTheAskAlone() async throws {
        let h = await harness(planAt: "09:20")
        defer { h.cleanUp() }
        h.routing.walkMinutes = { call in call == 1 ? 14 : 18 }
        h.clock.set(t("09:31"))
        // The refresh lands only when the test says.
        let release = ManualLeaveClock.Waiter()
        let leaveNow = h.leaveNow
        h.conversation.addOns.leaveRefresh = {
            await withCheckedContinuation { release.park($0) }
            return await leaveNow.refreshNow(trigger: .voiceAsk)
        }
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: "When should I leave?")
        h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Leave by 9:41. "))
        let up = await h.eventually { h.leaveCardsSent == 1 }
        XCTAssertTrue(up)
        // 3 s after his words, something asks who would claim them (fast-answers' exclusion list, say).
        h.clock.set(t("09:31", 3))
        XCTAssertEqual(h.conversation.phoneIntentClaimant(of: "When should I leave?"), .entry(.leave))
        // The refresh runs 5 s after his words (an 18 min walk now: leave 09:37), past the bound for his ask.
        h.clock.set(t("09:31", 5))
        release.fire()
        let refreshed = await h.eventually { h.routing.walkCalls == 2 }
        XCTAssertTrue(refreshed, "the refresh ran")
        await ManualLeaveClock.settle()
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(h.leaveCardsSent, 1, "and moved nothing: his ask is still the one made at 09:31")
        XCTAssertEqual(h.leaveOnLens?.leaveAt, t("09:41"), "the card he was shown")
    }

    /// The responseDone fallback skips are one OR in the chain's order (+IntentChain `phoneCardHold`), and the calendar's
    /// hold moved there from responseDone with the chain (track cal m19): while this turn's agenda is on its way, or when
    /// the reply is the phone's own calendar line, no number, spoken or remainder card goes over the frame
    /// (`card_fallback` reason "agenda").
    func testTheFallbackHoldKeepsTheCalendarsFrameAndLine() async throws {
        // This turn's agenda is on its way: the phone claimed the turn for its frame (as the calendar's voice path does
        // before its await), and the reply says numbers.
        do {
            let h = await harness()
            h.conversation.experience.flagSpokenCards = true
            h.wearerTurn(item: "item_1", response: "resp_1", transcript: "Can you check something for me?")
            XCTAssertTrue(h.conversation.addOns.calendar.claimForPhone(turn: h.conversation.wearerTurnCount, signature: "day"))
            h.server(.outputTranscriptDelta(responseId: "resp_1", delta: "Friday has three events; the first is at 10."))
            h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: []))
            await ManualLeaveClock.settle()
            try? await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(h.records("card_fallback").last?.data["reason"], "agenda")
            XCTAssertEqual(h.records("card_fallback").last?.data["built"], .bool(false))
            XCTAssertTrue(h.records("spoken_card").filter { $0.data["sent"] == .bool(true) }.isEmpty)
            h.cleanUp()
        }
        // The phone's own calendar line (voice_cmd:calendar), in a turn with no frame claimed.
        do {
            let h = await harness()
            h.conversation.experience.flagSpokenCards = true
            let line = "Friday has three events; the first is at 10."
            let createsBefore = h.creates.count
            h.tools.speak(line, reason: CalendarSpeech.lineReason)
            let created = await h.eventually { h.creates.count > createsBefore }
            XCTAssertTrue(created, "the calendar line's create")
            h.server(.responseCreated(responseId: "resp_c", metadata: [ScriptedLine.metadataKey: h.lastLineTag]))
            h.server(.outputTranscriptDelta(responseId: "resp_c", delta: line))
            h.server(.responseDone(responseId: "resp_c", status: "completed", functionCalls: []))
            await ManualLeaveClock.settle()
            try? await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(h.records("card_fallback").last?.data["reason"], "agenda")
            XCTAssertEqual(h.records("card_fallback").last?.data["built"], .bool(false))
            XCTAssertTrue(h.records("spoken_card").filter { $0.data["sent"] == .bool(true) }.isEmpty)
            h.cleanUp()
        }
    }

    // MARK: The context hook (design §4.1, critique A4)

    /// Responsive round, fast-reply (27 Oct: replies started later than before): no leave-now line
    /// rides in what the model reads while no trip is ahead; with one ahead, it is there. A pin: this held before.
    func testTheLeaveLineReachesTheModelOnlyWithATripAhead() async throws {
        let none = LeaveVoiceHarness(at: t("09:35"), events: [], from: home, zone: london, hangingSearches: false,
                                     failingSearches: false)
        defer { none.cleanUp() }
        await none.start()
        await none.leaveNow.refreshNow(trigger: .launch)
        none.wire()
        none.conversation.sendContextNow()
        XCTAssertNil(none.conversation.buildContext().leaveLine)
        let context = try XCTUnwrap(none.contexts.last, "setup: the context went")
        XCTAssertFalse(context.contains("Leave:"), context)
        let h = await harness()
        defer { h.cleanUp() }
        h.conversation.sendContextNow()
        let ahead = try XCTUnwrap(h.contexts.last)
        XCTAssertTrue(ahead.contains("\nLeave: by 09:41 for 10:00"), ahead)
    }

    func testContextCarriesTheLatchedLineTitleFreeOffTheRecord() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        let line = try XCTUnwrap(h.leaveNow.contextLine(includeTitle: true, now: h.clock.now))
        var context = h.conversation.buildContext()
        XCTAssertEqual(context.leaveLine, line.text)
        XCTAssertTrue(context.leaveUrgent, "leaving within the hour")
        XCTAssertTrue(context.render().contains("\nLeave: by 09:41 for 10:00 ML lecture, Bush House; 14 min walk"), context.render())
        // Off the record, or with Memory off: no title and no place (the schedule line's gate).
        h.conversation.offRecord = true
        context = h.conversation.buildContext()
        XCTAssertEqual(context.leaveLine, h.leaveNow.contextLine(includeTitle: false, now: h.clock.now)?.text)
        XCTAssertFalse(context.leaveLine?.contains("ML lecture") ?? true)
        XCTAssertFalse(context.leaveLine?.contains("Bush House") ?? true)
        XCTAssertTrue(context.leaveLine?.contains("for your 10:00") == true, context.leaveLine ?? "")
        h.conversation.offRecord = false
        h.conversation.experience.memoryEnabled = false
        XCTAssertFalse(h.conversation.buildContext().leaveLine?.contains("ML lecture") ?? true)
        // Not wired: no line, the block as before.
        let bare = await harness(wired: false)
        defer { bare.cleanUp() }
        XCTAssertNil(bare.conversation.buildContext().leaveLine)
        XCTAssertFalse(bare.conversation.buildContext().leaveUrgent)
    }
}
