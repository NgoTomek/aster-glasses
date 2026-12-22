// r2 (s1023, docs/s1023/r2-design.md §1.7, §2.7 and its Critique T1-T6): phone lines, the guard, the bare name and
// declined turns through the REAL ToolRouter, ConversationController and LensController (hosted, Debug). The realtime
// client records what the app sends instead of using a data channel (`debugSentEventsForTests`), and the router's
// clock is moved by `debugClockOffsetForTests`. Server events are synthetic; the loss timelines are the probe logs'
// times. No wearer or Aster words from any log. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

private final class SilentTrack: CaptureTrackControl {
    var captureEnabled = false
    func setCaptureEnabled(_ enabled: Bool) { captureEnabled = enabled }
}

private final class CountingEarcons: EarconPlaying {
    private(set) var played: [Earcon] = []
    func play(_ earcon: Earcon) { played.append(earcon) }
    func playFaultClose() {}
    var acks: Int { played.filter { $0 == .ack }.count }
}

/// Review #13: what LensController's foreground gate reads (S1023 L2), changed by the test.
@MainActor
private final class GateReadingBox {
    var reading = LensGateReading.open
}

/// MG2 (s1025 r3): a vault holding one synthetic note whose code is sealed, so the router's send audit has a value to
/// redact.
@MainActor
private final class SealedNoteVault: MemoryVaultAccess {
    static let text = "Gym locker code 4471"
    let note: MemoryRecord = {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        return MemoryRecord(id: UUID(), kind: .fact, text: SealedNoteVault.text, subject: nil,
                            sealedSpans: [SealedSpan(start: 16, end: 20, rule: "S-code")], isPrivate: true,
                            pinned: false, personId: nil, place: nil, createdAt: date, updatedAt: date,
                            dateUnknown: false, timeZone: "UTC", expiresAt: nil, source: .voiceAsked,
                            consentSurface: .lens, version: 1)
    }()
    var state: MemoryVaultState { .ready }
    var records: [MemoryRecord] { [note] }
    var persons: [MemoryPerson] { [] }
    func record(id: UUID) -> MemoryRecord? { id == note.id ? note : nil }
    func record(alias: String) -> MemoryRecord? { nil }
    func alias(for id: UUID) -> String { "m1" }
    func recall(_ query: MemoryRecallQuery) -> MemoryRecallResult { MemoryRecallResult() }
    func pinned() -> [MemoryRecord] { [] }
    func lensItem(_ record: MemoryRecord) -> MemoryItem { MemoryItem(id: "m1", fact: record.text, savedAt: nil) }
    func save(_ request: MemorySaveRequest) async -> MemorySaveOutcome { .saved(note, replaced: nil) }
    func confirmUpdate(proposed: MemoryRecord, replacing existingId: UUID) async -> MemorySaveOutcome {
        .saved(proposed, replaced: nil)
    }
    func commitAsNew(_ proposed: MemoryRecord) async -> MemorySaveOutcome { .saved(proposed, replaced: nil) }
    func undoSave(id: UUID) async -> Bool { false }
    func forget(id: UUID) -> MemoryPendingForget? { nil }
    func undoForget(_ token: UUID) -> Bool { false }
    func commitPendingForgets(undoWindow: Double) async {}
    func noteUse(ids: [UUID], conversationId: UUID?) {}
}

@MainActor
private final class R2Harness {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-host-\(UUID().uuidString)")
    let log: ProbeLog
    let realtime = RealtimeClient()
    let tools: ToolRouter
    let lens: LensController
    /// The lens's display: not attached unless a test attaches S1023's Debug stand-in (`debugAttachForTests`).
    let display: LensDisplay
    let conversation: ConversationController
    let earcons = CountingEarcons()
    /// Review #13: what LensController raised, in order, once `pumpLensEvents()` runs.
    private(set) var lensEvents: [LensControllerEvent] = []
    private var lensPump: Task<Void, Never>?

    /// `quickStub`: a quick search is answered at once with M4's canned Pret body (`StubQuickURLProtocol`, no network).
    init(quickStub: Bool = false) {
        log = ProbeLog(directory: dir)
        let base = URL(string: "https://stub.aster.invalid/")!
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: base.absoluteString)
        let config = URLSessionConfiguration.ephemeral
        if quickStub { config.protocolClasses = [StubQuickURLProtocol.self] }
        let api = AsterAPI(baseURL: base, testDevice: device, session: URLSession(configuration: config))
        let display = LensDisplay()
        display.debugAcceptSendsForTests = true
        self.display = display
        lens = LensController(display: display)
        tools = ToolRouter(api: api, log: log)
        conversation = ConversationController(realtime: realtime, audio: AudioRoute(), lens: LensDisplay(), tools: tools,
                                              speech: SpeechSource(), api: api, log: log)
        realtime.debugSentEventsForTests = []
        conversation.earcons = earcons
        conversation.micGate = MicGate(track: SilentTrack(), earcons: earcons)
        conversation.lensController = lens
        // A live call (the channel itself is the Debug recorder).
        conversation.phase = .live
        conversation.channelOpen = true
    }

    /// The display up, as a started conversation has it, and the mic open by a deliberate Talk.
    func start(talkWindow: Bool = false) async {
        var v = VoiceLensSnapshot()
        v.voice = .listening
        lens.voiceChanged(v)
        try? await Task.sleep(nanoseconds: 150_000_000)
        lens.debugForceAvailableForTests()
        conversation.gate.open(.userTalk)
        // Aster has spoken since the Talk unless the test wants the Talk window (the follow-up window stays open).
        if !talkWindow { conversation.addressing.asterFinishedSpeaking(at: conversation.now) }
        EarconMixer.shared.clearBargeIn()
    }

    func cleanUp() {
        lensPump?.cancel()
        try? FileManager.default.removeItem(at: dir)
    }

    /// Review #13: LensController's events reach the conversation as AppModel routes them (every event, in order), so a
    /// loss is announced only through the lens's own once-per-wear gate, never by a test calling `handle(lensEvent:)`.
    func pumpLensEvents() {
        let events = lens.events
        lensPump = Task { @MainActor [weak self] in
            for await event in events {
                guard let self else { return }
                self.lensEvents.append(event)
                self.conversation.handle(lensEvent: event)
            }
        }
    }

    /// How many times the lens raised its once-per-wear loss event.
    var firstLosses: Int { lensEvents.filter { $0 == .firstLossThisWear }.count }

    func server(_ event: RealtimeServerEvent) {
        conversation.handle(update: .server(event, receivedMonoNs: ProbeClock.monoNs()))
    }

    /// Any server event of the current call (a live link sends them: rate limits, VAD, other responses).
    func serverHeard() {
        server(.other(type: "rate_limits.updated", raw: .object([:])))
    }

    /// The body of the last create, if it was a tagged / no-context body (nil: today's untagged create, or none).
    var lastBody: [String: JSONValue]? {
        if case .responseCreateBody(let body)? = creates.last { return body }
        return nil
    }

    /// One wearer turn as server VAD sends it.
    func wearerTurn(item: String, response: String?, metadata: [String: String] = [:], transcript: String?) {
        server(.speechStarted(itemId: item, audioStartMs: nil))
        server(.speechStopped(itemId: item, audioEndMs: nil))
        if let response { server(.responseCreated(responseId: response, metadata: metadata)) }
        if let transcript { server(.inputTranscriptCompleted(itemId: item, transcript: transcript)) }
    }

    func declined(response: String) {
        let call = RealtimeFunctionCall(callId: "call_" + response, name: "wait_for_user", arguments: "{}", itemId: nil,
                                        responseId: response)
        server(.responseDone(responseId: response, status: "completed", functionCalls: [call]))
    }

    var sent: [RealtimeClientEvent] { realtime.debugSentEventsForTests ?? [] }
    var creates: [RealtimeClientEvent] { sent.filter { $0.type == "response.create" } }
    var cancels: [RealtimeClientEvent] { sent.filter { $0.type == "response.cancel" } }
    /// The event id the recorder gave the last event sent.
    var lastEventId: String { "evt_test_\(sent.count)" }

    func records(_ ev: String) -> [ProbeRecord] { log.tail(limit: 500).filter { $0.ev == ev } }

    func tick(advancing seconds: Double = 0.1) {
        tools.debugClockOffsetForTests += seconds
        tools.tick()
    }

    /// The 0.6 s speech grace after the wearer's last end of speech has passed (the floor reads the controller's clock,
    /// real time, which `tick(advancing:)` does not move).
    func passSpeechGrace() {
        conversation.turnSpeechEndedAt = conversation.now - ResultFloor.speechGrace - 0.1
    }

    func instructions(_ event: RealtimeClientEvent?) -> String? {
        switch event {
        case .responseCreateBody(let body)?: return body["instructions"]?.stringValue
        case .responseCreate(let i)?: return i
        default: return nil
        }
    }
}

@MainActor
final class R2CreateGateHostTests: XCTestCase {
    // MARK: Item A through the real call sites (Critique T1)

    /// 28e1db9f: lost while the wearer spoke, `starting`, then back: the line is dropped through the controller's own
    /// cause check while the floor is still busy, nothing is said, and the wear's announcement is re-armed (MUST-9).
    func testLensLineIsDroppedThroughTheRealPathWhileTheFloorIsBusy() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.wearerSpeaking = true
        h.lens.handle(directive: .lensLost(.lensOff))
        h.conversation.handle(lensEvent: .firstLossThisWear)
        XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_lost"])
        for _ in 0..<35 { h.tick() }
        XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_lost"], "due, but the floor is busy")
        h.lens.handle(directive: .lensRestored)
        XCTAssertEqual(h.lens.availability, .starting)
        h.tick()
        XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_lost"], "a starting display: neither said nor dropped")
        h.lens.debugForceAvailableForTests()
        h.tick()
        XCTAssertFalse(h.tools.createOwed, "dropped as soon as the display is back")
        XCTAssertTrue(h.conversation.wearerSpeaking, "while the wearer is still speaking")
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["reason"]?.stringValue, "cause_gone")
        h.conversation.wearerSpeaking = false
        for _ in 0..<20 { h.tick() }
        XCTAssertTrue(h.creates.isEmpty, "nothing is spoken")
        XCTAssertFalse(h.conversation.lensLossSpoken, "the wear's announcement is left for a real outage")
        XCTAssertEqual(h.records("lens_line_rearmed").count, 1)
    }

    /// Critique point 9's six logged losses through the real path (the display and the floor as the logs had them).
    func testEveryLoggedLossCaseThroughTheRealPath() async {
        struct Case { let name: String; let backAt: Double?; let floorFreeFrom: Double?; let saidAt: Double? }
        let cases = [
            Case(name: "28e1db9f 21:52:12", backAt: 11.436, floorFreeFrom: 26.261, saidAt: nil),
            Case(name: "b79d3088 11:10:33", backAt: 21.0, floorFreeFrom: nil, saidAt: nil),
            Case(name: "b79d3088 11:21:58", backAt: 31.5, floorFreeFrom: 20.7, saidAt: 20.7),
            Case(name: "c0580d97 02:25:48", backAt: nil, floorFreeFrom: 6.8, saidAt: 6.8),
            Case(name: "94d1acfc 21:48:40", backAt: 2.0, floorFreeFrom: 0.6, saidAt: nil),
            Case(name: "7534460b 16:44", backAt: 22, floorFreeFrom: 1.5, saidAt: 3.0),
        ]
        for c in cases {
            let h = R2Harness()
            await h.start()
            h.conversation.wearerSpeaking = true
            h.lens.handle(directive: .lensLost(.lensOff))
            h.conversation.handle(lensEvent: .firstLossThisWear)
            var saidAt: Double?
            var back = false
            for k in 1...400 {
                let t = Double(k) * 0.1
                h.tools.debugClockOffsetForTests = t
                if let b = c.backAt, !back, t >= b {
                    h.lens.debugForceAvailableForTests()
                    back = true
                }
                if let f = c.floorFreeFrom, t >= f { h.conversation.wearerSpeaking = false }
                h.tools.tick()
                if !h.creates.isEmpty {
                    saidAt = t
                    break
                }
            }
            if let expected = c.saidAt {
                XCTAssertEqual(saidAt ?? -1, expected, accuracy: 0.11, c.name)
                XCTAssertEqual(h.instructions(h.creates.first)?.contains(ConversationController.lensLossLine), true, c.name)
            } else {
                XCTAssertNil(saidAt, c.name)
                XCTAssertFalse(h.tools.createOwed, c.name)
            }
            h.cleanUp()
        }
    }

    /// A fresh, true line goes out at once as the no-context create, tagged, exact (§1.3 item 3, point 13).
    func testAFreshLineGoesOutAsANoContextCreate() async throws {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("Camera's still off.", reason: "camera_perm")
        XCTAssertEqual(h.creates.count, 1)
        guard case .responseCreateBody(let body)? = h.creates.first else { return XCTFail("a body create") }
        XCTAssertEqual(body["input"], .array([]))
        XCTAssertEqual(body["tool_choice"]?.stringValue, "none")
        XCTAssertEqual(body["metadata"]?["aster_line"]?.stringValue, "l1")
        XCTAssertEqual(body["instructions"]?.stringValue,
                       "Say exactly the following, and nothing else, in a calm, natural voice:\nCamera's still off.")
        XCTAssertFalse(h.sent.contains { $0.type == "session.update" && $0.asJSON()["session"]?["tool_choice"] != nil },
                       "no session tool_choice switch for a no-context line")
        XCTAssertEqual(h.tools.origins.owed.map(\.key), ["l1"])
    }

    // MARK: Order (Critique MUST-2, MUST-3, T2)

    /// Thermal at critical: lensLost(.thermal), the notice, and the first-loss event handled after the notice (the two
    /// AppModel loops interleave). The notice is said; the lens line is dropped as the session ends.
    func testThermalNoticeWinsOverTheLensLine() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.wearerSpeaking = true
        h.lens.handle(directive: .lensLost(.thermal))
        h.conversation.handle(directive: .notice(PhoneNotice(id: "thermal", channel: .degraded, phoneText: "Glasses are hot.",
                                                             spoken: "The glasses are too warm, so I'm stopping.")))
        h.conversation.handle(lensEvent: .firstLossThisWear)
        XCTAssertEqual(h.tools.owedScriptedReasons, ["notice:thermal"])
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["reason"]?.stringValue, "ending")
        h.conversation.wearerSpeaking = false
        h.tick()
        XCTAssertEqual(h.creates.count, 1)
        XCTAssertEqual(h.instructions(h.creates.first)?.contains("The glasses are too warm, so I'm stopping."), true)
    }

    /// "Is the lens on?" while a quick result is owed: the phone's answer goes first; the result waits behind it.
    func testLensStatusGoesBeforeAnOwedResult() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.wearerSpeaking = true
        h.tools.requestResponse(reason: "quick_result", instructions: nil)
        h.conversation.perform(voiceCommand: .lensStatus)
        h.conversation.wearerSpeaking = false
        h.tick()
        XCTAssertEqual(h.creates.count, 1)
        XCTAssertEqual(h.instructions(h.creates.first)?.contains("The display's on."), true, "the answer first")
        XCTAssertTrue(h.tools.pendingCreate, "the result is still owed")
    }

    func testTwoNoticesAreBothKept() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.wearerSpeaking = true
        h.tools.speak("A synthetic battery line.", reason: "notice:battery_low")
        h.tools.speak("A synthetic glasses line.", reason: "notice:eligibility_nil")
        XCTAssertEqual(h.tools.owedScriptedReasons, ["notice:battery_low", "notice:eligibility_nil"])
    }

    // MARK: Attribution and refusals (Critique MUST-1, MUST-4, T3, T4)

    /// A VAD reply created while the line's create is owed takes the line's slot by position: the guard never cuts it.
    func testAVADReplyLabelledAsTheLineIsNeverCut() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("Camera's still off.", reason: "camera_perm")
        h.server(.responseCreated(responseId: "vad_1"))
        h.server(.outputTranscriptDelta(responseId: "vad_1", delta: "Sure, happy to help with that file. "))
        XCTAssertTrue(h.cancels.isEmpty, "an untagged response is only logged")
        let guardLog = h.records("scripted_line_guard").last
        XCTAssertEqual(guardLog?.data["acted"], .bool(false))
        XCTAssertEqual(guardLog?.data["verdict"]?.stringValue, "diverged")
    }

    /// The line's own response, tagged, that goes off script is cancelled (named) without a barge-in mark.
    func testATaggedLineThatGoesOffScriptIsCancelled() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("Camera's still off.", reason: "camera_perm")
        h.server(.responseCreated(responseId: "resp_l1", metadata: ["aster_line": "l1"]))
        XCTAssertEqual(h.tools.scriptedLine(forResponse: "resp_l1")?.tagged, true)
        h.server(.outputTranscriptDelta(responseId: "resp_l1", delta: "Camera's still "))
        XCTAssertTrue(h.cancels.isEmpty, "on script so far")
        h.server(.outputTranscriptDelta(responseId: "resp_l1", delta: "off. And another thing about the weather. "))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_l1")])
        XCTAssertEqual(EarconMixer.shared.lastBargeInNs, 0, "no barge-in mark: the next earcon still plays")
        h.server(.outputTranscriptDelta(responseId: "resp_l1", delta: "More words still. "))
        XCTAssertEqual(h.cancels.count, 1, "cancelled once")
    }

    /// Point 11: a tagged line whose cause went while it was being created is cut before a word.
    func testATaggedLineWhoseCauseWentIsCutAtCreation() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        var valid = ScriptedLineCause.holds
        h.tools.speak("Bringing the display back.", reason: "lens_status", stillValid: { valid })
        valid = .gone
        h.server(.responseCreated(responseId: "resp_l1", metadata: ["aster_line": "l1"]))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_l1")])
    }

    /// An error naming the create's event id (any wording) is a refusal: the owed origin leaves at once, the shape falls
    /// back, and the wearer's next reply (within 10 s) is never cut by the guard. s1025 r3: the fallback after no
    /// context is the minimal context now.
    func testARefusedLineNeverLabelsTheWearersNextReply() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("Camera's still off.", reason: "camera_perm")
        let id = h.lastEventId
        h.server(.error(code: "invalid_request_error", message: "an unexpected wording", eventId: id))
        XCTAssertTrue(h.tools.origins.owed.isEmpty, "the owed origin left at once")
        XCTAssertEqual(h.tools.owedScriptedReasons, ["camera_perm"], "owed again in the fallback shape")
        XCTAssertEqual(h.records("scripted_create_refused").last?.data["next"]?.stringValue, "minimal_context")
        h.server(.responseCreated(responseId: "vad_2"))
        XCTAssertEqual(h.tools.origins.origin(of: "vad_2"), .wearerVoice)
        h.server(.outputTranscriptDelta(responseId: "vad_2", delta: "Sure, happy to help with that file. "))
        XCTAssertTrue(h.cancels.isEmpty)
    }

    /// r2 fix (review #10, #12): no response.created for 3 s is a stalled or dropped link (libwebrtc reports a dead link
    /// only 5-7 s into a stall), not the server refusing the shape. The tools come back at once and the owed origin
    /// leaves, as for a refusal, but the shape stays: the line is owed again in the same shape, and it is not sent into
    /// the same stall again until the server is heard from. Before, the silence stepped the line down to today's
    /// untagged create (the guard can only log) for the rest of the app run. s1025 r3: an answer line reaches the whole
    /// conversation only once the minimal context was refused too (one more refusal here, the stall the same).
    func testSilenceAfterACreateIsAStallNotARefusalAndToolsComeBack() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("Camera's still off.", reason: "camera_perm")
        h.server(.error(code: nil, message: "x", eventId: h.lastEventId))   // no context refused (an error naming it)
        h.tick()
        XCTAssertEqual(h.records("tool_create_sent").last?.data["shape"]?.stringValue, "minimal_context")
        h.server(.error(code: nil, message: "x", eventId: h.lastEventId))   // the minimal context refused too
        h.tick()
        guard let body = h.lastBody else { return XCTFail("the tagged shape") }
        XCTAssertNil(body["input"], "the whole conversation now")
        XCTAssertEqual(body["metadata"]?["aster_line"]?.stringValue, "l1")
        let toolChoices = { h.sent.compactMap { $0.asJSON()["session"]?["tool_choice"]?.stringValue } }
        XCTAssertEqual(toolChoices(), ["none"], "the session's tools go off for a full-context line")
        for _ in 0..<31 { h.tick() }
        XCTAssertEqual(toolChoices(), ["none", "auto"], "restored at the stall")
        XCTAssertTrue(h.tools.origins.owed.isEmpty, "the owed origin left at once")
        XCTAssertEqual(h.records("scripted_create_refused").count, 2,
                       "silence is not a refusal: only the two errors were")
        XCTAssertEqual(h.records("scripted_create_stalled").last?.data["shape"]?.stringValue, "tagged")
        XCTAssertEqual(h.tools.owedScriptedReasons, ["camera_perm"], "owed again")
        XCTAssertEqual(h.creates.count, 3, "never sent into the same stall again")
        for _ in 0..<40 { h.tick() }
        XCTAssertEqual(h.creates.count, 3, "still held: the server was not heard from")
        h.serverHeard()
        h.tick()
        XCTAssertEqual(h.creates.count, 4, "the server was heard from: the line goes again")
        guard let again = h.lastBody else { return XCTFail("still tagged, never today's untagged create") }
        XCTAssertNil(again["input"])
        XCTAssertEqual(again["metadata"]?["aster_line"]?.stringValue, "l1")
    }

    /// The server's "active response" rejection: the line is owed again with its first request time.
    func testARejectedLineIsOwedAgainWithItsTime() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("I lost the mic.", reason: "mic_lost")
        h.server(.error(code: "conversation_already_has_active_response", message: "busy", eventId: h.lastEventId))
        XCTAssertEqual(h.tools.owedScriptedReasons, ["mic_lost"])
        XCTAssertTrue(h.tools.origins.owed.isEmpty)
        XCTAssertNil(h.records("scripted_create_refused").last, "a floor race is not a refusal")
        h.conversation.wearerSpeaking = true
        for _ in 0..<85 { h.tick() }
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["reason"]?.stringValue, "stale", "its 8 s kept counting")
    }

    /// A VAD reply took the line's slot by position (no metadata echoed), then the server rejected the line's own create.
    /// The rejection names a phone line's create, so no plain create is owed for it (that would be a create with no
    /// instructions: an unprompted reply); the line was never said, so it is owed again, fresh or nothing.
    func testAStaleRejectionOfALineNeverOwesAPlainCreate() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("I lost the mic.", reason: "mic_lost")
        let lineEvent = h.lastEventId
        h.server(.responseCreated(responseId: "vad_1"))
        XCTAssertFalse(h.tools.phoneLineInFlight, "the VAD reply took the line's slot by position")
        h.server(.error(code: "conversation_already_has_active_response", message: "busy", eventId: lineEvent))
        XCTAssertFalse(h.tools.pendingCreate, "no plain create is owed for a phone line's rejection")
        XCTAssertEqual(h.tools.owedScriptedReasons, ["mic_lost"], "never said: owed again under its own rules")
        XCTAssertNil(h.tools.scriptedLine(forResponse: "vad_1"), "the VAD reply is not the line")
        XCTAssertEqual(h.records("tool_create_deferred").last?.data["stale"], .bool(true))
        h.server(.responseDone(responseId: "vad_1", status: "completed", functionCalls: []))
        XCTAssertEqual(h.creates.count, 2, "the line goes again at the free floor, and nothing else")
        XCTAssertEqual(h.instructions(h.creates.last)?.contains("I lost the mic."), true)
    }

    /// The create had no response.created for 3 s (stalled) and went again once the server was heard from; then both
    /// went through after all (a stalled channel). The line is said once: the second tagged response is cut before a
    /// word, and a rejection of the second create owes nothing.
    func testALineIsSaidOnceWhenALateCreateAndItsResendBothGoThrough() async {
        do {
            let h = R2Harness()
            await h.start()
            h.tools.speak("I lost the mic.", reason: "mic_lost")
            for _ in 0..<31 { h.tick() }
            XCTAssertEqual(h.creates.count, 1, "stalled after 3 s: owed again, held")
            h.serverHeard()
            h.tick()
            XCTAssertEqual(h.creates.count, 2, "sent again in the same shape once the server was heard from")
            XCTAssertEqual(h.lastBody?["input"], .array([]))
            h.server(.responseCreated(responseId: "resp_late", metadata: ["aster_line": "l1"]))
            h.server(.responseDone(responseId: "resp_late", status: "completed", functionCalls: []))
            h.server(.responseCreated(responseId: "resp_again", metadata: ["aster_line": "l1"]))
            XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_again")], "said once")
            XCTAssertEqual(h.records("scripted_line_guard").last?.data["verdict"]?.stringValue, "duplicate")
            h.cleanUp()
        }
        do {
            let h = R2Harness()
            await h.start()
            h.tools.speak("I lost the mic.", reason: "mic_lost")
            for _ in 0..<31 { h.tick() }
            h.serverHeard()
            h.tick()
            XCTAssertEqual(h.creates.count, 2)
            let resend = h.lastEventId
            h.server(.responseCreated(responseId: "resp_late", metadata: ["aster_line": "l1"]))
            h.server(.error(code: "conversation_already_has_active_response", message: "busy", eventId: resend))
            XCTAssertFalse(h.tools.createOwed, "the line is being said: nothing is owed")
            XCTAssertEqual(h.records("tool_create_deferred").last?.data["requeued"], .bool(false))
            h.cleanUp()
        }
    }

    /// Point 11: the cause is checked as the line starts (response.created, the first delta), never in the middle.
    func testALineUnderWayIsNeverCutInHalf() async {
        do {
            let h = R2Harness()
            await h.start()
            var valid = ScriptedLineCause.holds
            h.tools.speak("Bringing the display back.", reason: "lens_status", stillValid: { valid })
            h.server(.responseCreated(responseId: "resp_l1", metadata: ["aster_line": "l1"]))
            h.server(.outputTranscriptDelta(responseId: "resp_l1", delta: "Bringing the "))
            valid = .gone
            h.server(.outputTranscriptDelta(responseId: "resp_l1", delta: "display back. "))
            XCTAssertTrue(h.cancels.isEmpty, "under way: said to the end")
            h.cleanUp()
        }
        do {
            let h = R2Harness()
            await h.start()
            var valid = ScriptedLineCause.holds
            h.tools.speak("Bringing the display back.", reason: "lens_status", stillValid: { valid })
            h.server(.responseCreated(responseId: "resp_l1", metadata: ["aster_line": "l1"]))
            valid = .gone
            h.server(.outputTranscriptDelta(responseId: "resp_l1", delta: "Bringing the "))
            XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_l1")], "gone before its first words: cut")
            h.cleanUp()
        }
    }

    /// Point 21: a notice is said only while it is still the phone's notice (a resolved one never is).
    func testANoticeThatResolvedIsNeverSaid() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.wearerSpeaking = true
        h.conversation.handle(directive: .notice(PhoneNotice(id: "eligibility_nil", channel: .status,
                                                             phoneText: "A synthetic notice.",
                                                             spoken: "A synthetic spoken notice.")))
        XCTAssertEqual(h.tools.owedScriptedReasons, ["notice:eligibility_nil"])
        h.conversation.notice = nil
        h.tick()
        XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty)
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["reason"]?.stringValue, "cause_gone")
        h.conversation.wearerSpeaking = false
        for _ in 0..<10 { h.tick() }
        XCTAssertTrue(h.creates.isEmpty, "nothing is spoken")
    }

    // MARK: A bare "Aster" (Critique MUST-8, T5)

    func testBareNameCancelsTheWearersSilentReplyToThatItem() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_A", response: "resp_A", transcript: "Aster.")
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_A")], "that response, by id")
        XCTAssertTrue(h.sent.contains(.outputAudioBufferClear))
        XCTAssertEqual(h.earcons.acks, 1, "exactly one ack")
        XCTAssertTrue(h.conversation.ackPlayedThisTurn, "the 1.2 s thinking ack cannot add a second")
        XCTAssertEqual(h.records("bare_name_quiet").last?.data["cancelled"], .bool(true))
        // Point 15: the phone's own creates wait for the request that usually follows.
        h.tools.speak("A synthetic battery line.", reason: "notice:battery_low")
        XCTAssertEqual(h.tools.owedScriptedReasons, ["notice:battery_low"])
        h.server(.responseDone(responseId: "resp_A", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        h.tick()
        XCTAssertEqual(h.creates.count, 0, "held after the bare name")
        h.wearerTurn(item: "item_B", response: "resp_B", transcript: nil)
        h.server(.responseDone(responseId: "resp_B", status: "completed", functionCalls: []))
        XCTAssertEqual(h.creates.count, 1, "the hold ended with the wearer's next turn; the line follows its reply")
    }

    func testBareNameLeavesEveryOtherReplyAlone() async {
        // The transcript of A lands after B started (a late transcript): no cancel.
        do {
            let h = R2Harness()
            await h.start()
            h.wearerTurn(item: "item_A", response: "resp_A", transcript: nil)
            h.server(.speechStarted(itemId: "item_B", audioStartMs: nil))
            h.server(.inputTranscriptCompleted(itemId: "item_A", transcript: "Aster."))
            XCTAssertTrue(h.cancels.isEmpty, "late transcript")
            h.cleanUp()
        }
        // Sounds off and the lens down: the wearer would get nothing, so the model's "Yes?" stands.
        do {
            let h = R2Harness()
            await h.start()
            h.conversation.experience.sounds = .off
            h.lens.handle(directive: .lensLost(.lensOff))
            h.wearerTurn(item: "item_A", response: "resp_A", transcript: "Aster.")
            XCTAssertTrue(h.cancels.isEmpty, "sounds off, lens down")
            h.cleanUp()
        }
        // The barge-in hold (the ack would be dropped) and the lens down: the model's "Yes?" stands.
        do {
            let h = R2Harness()
            await h.start()
            h.lens.handle(directive: .lensLost(.lensOff))
            EarconMixer.shared.noteBargeIn(nowNs: ProbeClock.monoNs())
            h.wearerTurn(item: "item_A", response: "resp_A", transcript: "Aster.")
            XCTAssertTrue(h.cancels.isEmpty, "barge-in hold, lens down")
            XCTAssertEqual(h.records("bare_name_quiet").last?.data["ack"], .bool(false))
            EarconMixer.shared.clearBargeIn()
            h.cleanUp()
        }
        // A phone line's own response (tagged): never cancelled.
        do {
            let h = R2Harness()
            await h.start()
            h.tools.speak("Camera's still off.", reason: "camera_perm")
            h.wearerTurn(item: "item_A", response: "resp_A", metadata: ["aster_line": "l1"], transcript: "Aster.")
            XCTAssertTrue(h.cancels.isEmpty, "a phone line")
            h.cleanUp()
        }
        // Audio already started: the model's "Yes?" stands.
        do {
            let h = R2Harness()
            await h.start()
            h.wearerTurn(item: "item_A", response: "resp_A", transcript: nil)
            h.server(.outputAudioBufferStarted(responseId: "resp_A"))
            h.server(.inputTranscriptCompleted(itemId: "item_A", transcript: "Aster."))
            XCTAssertTrue(h.cancels.isEmpty, "audio started")
            XCTAssertEqual(h.earcons.acks, 1, "the ack still plays once")
            h.cleanUp()
        }
    }

    // MARK: Declined turns (Critique MUST-7, point 14, T6)

    func testANamedTurnTheModelDeclinedIsAnsweredOnce() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_N", response: "resp_N", transcript: "Aster, how far is the station from here?")
        h.declined(response: "resp_N")
        try? await Task.sleep(nanoseconds: 100_000_000)   // the batch sends wait_for_user's output first
        XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, "named")
        let output = h.sent.firstIndex { if case .functionCallOutput = $0 { return true }; return false }
        let note = h.sent.firstIndex(of: .userText(AddressingRules.overrideNote))
        let create = h.sent.firstIndex(of: .responseCreate(instructions: nil))
        XCTAssertNotNil(output)
        XCTAssertNotNil(note)
        XCTAssertNotNil(create)
        if let output, let note, let create { XCTAssertTrue(output < note && note < create, "output, note, then the create") }
        XCTAssertFalse(h.conversation.sideTalkItemIds.contains("item_N"), "no longer side talk")
        XCTAssertEqual(h.tools.origins.owed.last?.origin, .wearerText, "the wearer's own turn, answered (LookGuard rule 3)")
        XCTAssertTrue(h.conversation.turnAddressedByPolicy)
        h.conversation.toolRouterTurnDeclined()
        XCTAssertEqual(h.records("side_talk_override").count, 1, "once per item")
    }

    /// The model spoke and then called wait_for_user: the wearer already heard a reply, so a named turn is not answered a
    /// second time.
    func testATurnTheModelSpokeToBeforeWaitingIsNeverAnsweredAgain() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_N", response: "resp_N", transcript: "Aster, how far is the station from here?")
        h.server(.outputTranscriptDelta(responseId: "resp_N", delta: "About a mile from here. "))
        h.declined(response: "resp_N")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(h.records("side_talk_override").isEmpty, "never a second answer")
        let declined = h.records("side_talk_declined").last
        XCTAssertEqual(declined?.data["spoke"], .bool(true))
        XCTAssertEqual(declined?.data["skipped"]?.stringValue, "spoke")
        XCTAssertTrue(h.creates.isEmpty)
    }

    func testADeclineInATalkWindowOrAfterABareNameIsAnswered() async {
        do {
            let h = R2Harness()
            await h.start(talkWindow: true)
            h.wearerTurn(item: "item_T", response: "resp_T", transcript: "how far is the station")
            h.declined(response: "resp_T")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, "talk_window")
            h.cleanUp()
        }
        do {
            let h = R2Harness()
            await h.start()
            h.wearerTurn(item: "item_1", response: "resp_1", transcript: "Aster.")
            h.wearerTurn(item: "item_2", response: "resp_2", transcript: "how far is the station")
            h.declined(response: "resp_2")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, "after_bare_name")
            h.cleanUp()
        }
    }

    func testPlainSideTalkStaysDeclinedAndIsLoggedWithoutWords() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_S", response: "resp_S", transcript: "see you at six then")
        h.declined(response: "resp_S")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(h.records("side_talk_override").isEmpty)
        let declined = h.records("side_talk_declined").last
        XCTAssertEqual(declined?.data["words"], .int(5))
        XCTAssertEqual(declined?.data["named"], .bool(false))
        XCTAssertEqual(declined?.data["override"], .null)
        XCTAssertFalse(declined.map { String(describing: $0.data) }?.contains("six") ?? true, "never the words")
        XCTAssertTrue(h.creates.isEmpty)
    }

    /// Point 18: side talk that talked over an answer and was declined leaves the answer recoverable (lens down: one
    /// framed note, so "go on" works).
    func testDeclinedSideTalkOverAnAnswerKeepsTheAnswer() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.lens.handle(directive: .lensLost(.lensOff))
        h.wearerTurn(item: "item_Q", response: "resp_Q", transcript: "tell me a synthetic story")
        h.server(.outputTranscriptDelta(responseId: "resp_Q", delta: "A synthetic answer that runs on for a while "))
        h.server(.speechStarted(itemId: "item_S", audioStartMs: nil))
        h.server(.responseDone(responseId: "resp_Q", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        h.server(.speechStopped(itemId: "item_S", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_S"))
        h.server(.inputTranscriptCompleted(itemId: "item_S", transcript: "see you at six then"))
        h.declined(response: "resp_S")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.records("side_talk_declined").last?.data["after_barge"], .bool(true))
        XCTAssertTrue(h.sent.contains(.userText(AddressingRules.cutReplyNote)))
        XCTAssertEqual(h.records("side_talk_cut_reply").last?.data["card"], .bool(false))
        XCTAssertTrue(h.records("side_talk_override").isEmpty)
        XCTAssertTrue(h.creates.isEmpty, "the decline stands: nothing is said")
    }

    /// Point 14: a declined turn's late "stop" still stops Aster.
    func testQuietingStillRunsForADeclinedTurn() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_Q", response: "resp_Q", transcript: nil)
        h.declined(response: "resp_Q")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(h.conversation.sideTalkItemIds.contains("item_Q"))
        let before = h.sent.count
        h.server(.inputTranscriptCompleted(itemId: "item_Q", transcript: "Stop."))
        XCTAssertEqual(h.records("side_talk_command").last?.data["command"]?.stringValue, "stop")
        XCTAssertTrue(h.sent.dropFirst(before).contains(.outputAudioBufferClear), "Stop ran")
        XCTAssertTrue(h.records("side_talk_override").isEmpty, "a phone command is never overridden")
    }

    // MARK: Review fixes (r2 independent review)

    /// A decline with no request words stands, even in a Talk window or right after a bare name: no transcript at all
    /// (noise, a cough; transcripts land ~0.5 s after response.created, p99 1.2 s), or only a hesitation ("Hmm.").
    /// Answering it "after all" would put speech into noise, the very reply the block forbids.
    func testADeclineWithoutRequestWordsStands() async {
        do {
            let h = R2Harness()
            await h.start(talkWindow: true)
            h.wearerTurn(item: "item_T", response: "resp_T", transcript: nil)
            h.declined(response: "resp_T")
            try? await Task.sleep(nanoseconds: UInt64((AddressingRules.declineTranscriptWait + 0.4) * 1_000_000_000))
            XCTAssertEqual(h.records("side_talk_declined").last?.data["late"], .bool(true), "decided by the wait")
            XCTAssertTrue(h.records("side_talk_override").isEmpty, "no words: the decline stands")
            XCTAssertTrue(h.creates.isEmpty, "nothing is said into noise")
            h.cleanUp()
        }
        do {
            let h = R2Harness()
            await h.start(talkWindow: true)
            h.wearerTurn(item: "item_T", response: "resp_T", transcript: "Hmm.")
            h.declined(response: "resp_T")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(h.records("side_talk_override").isEmpty, "a lone filler in a Talk window")
            XCTAssertTrue(h.creates.isEmpty)
            h.cleanUp()
        }
        do {
            let h = R2Harness()
            await h.start()
            h.wearerTurn(item: "item_1", response: "resp_1", transcript: "Aster.")
            h.wearerTurn(item: "item_2", response: "resp_2", transcript: "Um.")
            h.declined(response: "resp_2")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(h.records("side_talk_override").isEmpty, "a lone filler after a bare name")
            h.cleanUp()
        }
    }

    /// Strict mode ("Answer only when named"): the phone's own rule is the name (a Talk or a bare name never runs an
    /// unnamed command), so only a named decline is answered after all.
    func testStrictModeAnswersOnlyANamedDecline() async {
        do {
            let h = R2Harness()
            h.conversation.experience.strictMode = true
            await h.start(talkWindow: true)
            XCTAssertTrue(h.conversation.addressing.strict)
            h.wearerTurn(item: "item_T", response: "resp_T", transcript: "how far is the station")
            h.declined(response: "resp_T")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(h.records("side_talk_override").isEmpty, "strict: a Talk window is not the name")
            XCTAssertTrue(h.creates.isEmpty)
            h.cleanUp()
        }
        do {
            let h = R2Harness()
            h.conversation.experience.strictMode = true
            await h.start()
            h.wearerTurn(item: "item_N", response: "resp_N", transcript: "Aster, how far is the station from here?")
            h.declined(response: "resp_N")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, "named")
            h.cleanUp()
        }
    }

    /// The model declined a bare "Aster" and its transcript landed after the decline (about half the time). The wearer
    /// still gets the one ack, and the request that follows is protected like any request after a bare name.
    func testADeclinedBareNameStillGetsItsAckAndProtectsTheRequest() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_1", response: "resp_1", transcript: nil)
        h.declined(response: "resp_1")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.earcons.acks, 0)
        h.server(.inputTranscriptCompleted(itemId: "item_1", transcript: "Aster."))
        XCTAssertEqual(h.earcons.acks, 1, "the bare name's one ack")
        XCTAssertEqual(h.records("side_talk_command").last?.data["command"]?.stringValue, "attention")
        h.wearerTurn(item: "item_2", response: "resp_2", transcript: "how far is the station")
        h.declined(response: "resp_2")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, "after_bare_name")
        XCTAssertEqual(h.earcons.acks, 1, "never a second ack")
    }

    // MARK: r2 fix (review #8, #17): the name as an address, requests for quiet

    /// The model declined a turn that only mentions Aster to someone else (the block's "speech to a named person"). The
    /// override used to answer it 1.5-3 s later because any "aster" counted, keep it for History as a "You:" line and
    /// take it out of side talk, so LookGuard would take a look from it. The decline stands now: no note, no create, no
    /// line kept, and the turn stays side talk (LookGuard rule 4 refuses a look for it). Outside the follow-up window,
    /// so the window itself never keeps the line.
    func testADeclinedMentionOfAsterIsNeverAnsweredAfterAll() async {
        let mentions = ["Sam, Aster's the assistant in my glasses, it can show my calendar.", "Sam, I'll ask Aster later.",
                        "Aster can tell you what this is.", "Is that Aster?"]
        for (n, said) in mentions.enumerated() {
            let h = R2Harness()
            await h.start()
            h.conversation.addressing.reset()
            let history = HistoryStore(directory: h.dir.appendingPathComponent("history"))
            h.conversation.history = history
            history.begin()
            let item = "item_M\(n)"
            h.wearerTurn(item: item, response: "resp_M\(n)", transcript: said)
            h.declined(response: "resp_M\(n)")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(h.records("side_talk_override").isEmpty, said)
            XCTAssertFalse(h.sent.contains(.userText(AddressingRules.overrideNote)), said)
            XCTAssertTrue(h.creates.isEmpty, "nothing is said into the conversation: " + said)
            XCTAssertTrue(h.conversation.sideTalkItemIds.contains(item), "still side talk, so no look from it: " + said)
            XCTAssertNil(h.conversation.pendingWearerLine, "not kept for History: " + said)
            let declined = h.records("side_talk_declined").last
            XCTAssertEqual(declined?.data["named"], .bool(true), said)
            XCTAssertEqual(declined?.data["vocative"], .bool(false), said)
            XCTAssertEqual(declined?.data["override"], .null, said)
            XCTAssertTrue(history.current?.lines.filter { $0.speaker == .you }.isEmpty ?? true, "no You: line: " + said)
            h.cleanUp()
        }
    }

    /// The name as an address is still answered after all when the model declines it, also as a closing tag.
    func testADeclinedRequestAddressedByNameIsStillAnswered() async {
        for (n, said) in ["How far is the station from here, Aster?", "Hey Aster, what time does the pharmacy close?"]
            .enumerated() {
            let h = R2Harness()
            await h.start()
            h.wearerTurn(item: "item_V\(n)", response: "resp_V\(n)", transcript: said)
            h.declined(response: "resp_V\(n)")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, "named", said)
            XCTAssertEqual(h.records("side_talk_declined").last?.data["vocative"], .bool(true), said)
            XCTAssertEqual(h.sent.filter { $0 == .responseCreate(instructions: nil) }.count, 1, "answered once: " + said)
            h.cleanUp()
        }
    }

    /// "Aster, that's enough / shh / not now" ask for silence: named, they are the phone's Stop now (Aster stops and its
    /// "Okay" is cancelled), and the model's decline of them is never answered after all. A hold ("Aster, hold on"; "hold
    /// on" or "shh" right after a Talk) is not a Stop, and its decline stands too. The override used to answer them all.
    func testARequestForQuietIsHonouredSilently() async {
        for (n, said) in ["Aster, that's enough.", "Aster, shh.", "Aster, not now.", "Not now, Aster."].enumerated() {
            let h = R2Harness()
            await h.start()
            h.wearerTurn(item: "item_S\(n)", response: "resp_S\(n)", transcript: said)
            XCTAssertEqual(h.records("voice_cmd").last?.data["command"]?.stringValue, "stop", "the phone's Stop: " + said)
            h.declined(response: "resp_S\(n)")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(h.records("side_talk_override").isEmpty, said)
            XCTAssertFalse(h.sent.contains(.userText(AddressingRules.overrideNote)), said)
            XCTAssertTrue(h.creates.isEmpty, "silence: " + said)
            h.cleanUp()
        }
        for (n, said, talk) in [(0, "Aster, hold on.", false), (1, "hold on", true), (2, "Shh.", true),
                                (3, "Wait, hold on.", true)] {
            let h = R2Harness()
            await h.start(talkWindow: talk)
            h.wearerTurn(item: "item_H\(n)", response: "resp_H\(n)", transcript: said)
            XCTAssertNil(h.records("voice_cmd").last { $0.data["command"]?.stringValue == "stop" }, "not a Stop: " + said)
            h.declined(response: "resp_H\(n)")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(h.records("side_talk_override").isEmpty, said)
            XCTAssertTrue(h.creates.isEmpty, "silence: " + said)
            XCTAssertEqual(h.records("side_talk_declined").last?.data["asks_quiet"], .bool(true), said)
            XCTAssertEqual(h.records("side_talk_declined").last?.data["in_talk_window"], .bool(talk), said)
            h.cleanUp()
        }
    }

    /// r2 fix-up (review #8): the same requests in other words. The model obeys the quiet rule and declines; the override
    /// used to answer every rewording the fixed lists missed ("Aster, please stop", "Aster, thanks, that's enough") 1.5-3 s
    /// later, the very cut-in it was fixed for. Named requests to stop are the phone's Stop now; a hold is not a Stop;
    /// neither decline is answered after all.
    func testARewordedRequestForQuietIsHonouredSilentlyToo() async {
        let stops = ["Aster, that's enough for now.", "Aster, stop it.", "Aster, please stop.", "Aster, all right, that's enough.",
                     "Aster, thanks, that's enough.", "Aster, please be quiet.", "Aster, you can stop now."]
        let holds = ["Aster, hold on a moment.", "Hold that thought, Aster.", "Be quiet for a sec."]
        for (n, said) in (stops + holds).enumerated() {
            let h = R2Harness()
            await h.start()
            h.wearerTurn(item: "item_W\(n)", response: "resp_W\(n)", transcript: said)
            let stop = h.records("voice_cmd").last { $0.data["command"]?.stringValue == "stop" }
            if stops.contains(said) {
                XCTAssertNotNil(stop, "the phone's Stop: " + said)
            } else {
                XCTAssertNil(stop, "a hold or an unnamed request is not a Stop: " + said)
            }
            h.declined(response: "resp_W\(n)")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(h.records("side_talk_override").isEmpty, said)
            XCTAssertFalse(h.sent.contains(.userText(AddressingRules.overrideNote)), said)
            XCTAssertTrue(h.creates.isEmpty, "silence: " + said)
            if !stops.contains(said) {
                XCTAssertEqual(h.records("side_talk_declined").last?.data["asks_quiet"], .bool(true), said)
            }
            h.cleanUp()
        }
    }

    /// r2 fix-up (review #17): a request that opens with the name but no comma ("Aster is the pharmacy open?", "Aster
    /// just tell me the time") is still answered after all when the model declines it.
    func testADeclinedNamedRequestWithoutACommaIsStillAnswered() async {
        for (n, said) in ["Aster is the pharmacy open?", "Aster just tell me the time."].enumerated() {
            let h = R2Harness()
            await h.start()
            h.wearerTurn(item: "item_C\(n)", response: "resp_C\(n)", transcript: said)
            h.declined(response: "resp_C\(n)")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, "named", said)
            XCTAssertEqual(h.records("side_talk_declined").last?.data["vocative"], .bool(true), said)
            XCTAssertEqual(h.sent.filter { $0 == .responseCreate(instructions: nil) }.count, 1, "answered once: " + said)
            h.cleanUp()
        }
    }

    /// A tagged line cancelled at its creation because the wearer had just started talking (the A4 collision) was never
    /// heard: it is owed again under its own rules, not counted as said. An ending notice is still said before the end.
    func testALineCutByACollisionIsOwedAgain() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.handle(directive: .notice(PhoneNotice(id: "thermal", channel: .failed, phoneText: "Glasses are hot.",
                                                             spoken: "A synthetic ending line.")))
        XCTAssertEqual(h.creates.count, 1)
        h.conversation.wearerSpeaking = true
        h.server(.responseCreated(responseId: "resp_l1", metadata: ["aster_line": "l1"]))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_l1")], "the collision cancel")
        XCTAssertEqual(h.tools.owedScriptedReasons, ["notice:thermal"], "never heard: owed again")
        XCTAssertNil(h.tools.scriptedLine(forResponse: "resp_l1"), "not counted as said")
        h.server(.responseDone(responseId: "resp_l1", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        h.conversation.wearerSpeaking = false
        h.tick()
        XCTAssertEqual(h.creates.count, 2, "said once the floor is free")
        XCTAssertEqual(h.instructions(h.creates.last)?.contains("A synthetic ending line."), true)
        h.server(.responseCreated(responseId: "resp_l1b", metadata: ["aster_line": "l1"]))
        XCTAssertEqual(h.cancels.count, 1, "the new response is the line, not a duplicate")
        XCTAssertEqual(h.tools.scriptedLine(forResponse: "resp_l1b")?.tagged, true)
    }

    /// A lens line whose create timed out (3 s), was owed again, and then was created late after all is being said:
    /// dropping its queued copy (`created_late`) must not re-arm the wear's announcement (said twice in one wear).
    func testALensLineSaidLateKeepsTheWearsAnnouncementUsed() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.lens.handle(directive: .lensLost(.lensOff))
        h.conversation.handle(lensEvent: .firstLossThisWear)
        for _ in 0..<31 { h.tick() }
        XCTAssertEqual(h.creates.count, 1, "said once the loss lasted 3 s")
        h.conversation.responseActive = true   // the floor is busy when the 3 s stall comes
        for _ in 0..<31 { h.tick() }
        XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_lost"], "stalled (no response.created): owed again")
        h.server(.responseCreated(responseId: "resp_late", metadata: ["aster_line": "l1"]))
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["reason"]?.stringValue, "created_late")
        XCTAssertTrue(h.conversation.lensLossSpoken, "the line is being said: the wear's announcement is used")
        XCTAssertTrue(h.records("lens_line_rearmed").isEmpty)
    }

    // MARK: Addressing in the live session (Critique MUST-6, point 19)

    func testTheContextUpdateReplacesTheServerAddressingBlock() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.baseInstructions = "# Persona\nYou are Aster.\n\n# Addressing\nRespond when the user says \"Aster\", "
            + "or is clearly continuing the conversation within a few seconds of your last reply."
        h.conversation.lastContextKey = nil
        h.conversation.sendContextNow()
        let update = h.sent.last { $0.asJSON()["session"]?["instructions"] != nil }
        let text = update?.asJSON()["session"]?["instructions"]?.stringValue ?? ""
        XCTAssertFalse(text.contains("within a few seconds"))
        XCTAssertTrue(text.hasSuffix(AddressingRules.block(strict: false, precedence: false)))
        XCTAssertTrue(text.contains("Mode: " + AddressingRules.modeLine(strict: false)))
    }

    func testWithoutBaseInstructionsTheBlockGoesOncePerCall() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.baseInstructions = nil
        h.conversation.lastContextKey = nil   // a new call's first context
        h.conversation.sendContextNow()
        h.conversation.backgroundSummary = "A synthetic topic"   // a context change on the same call
        h.conversation.sendContextNow()
        let block = AddressingRules.block(strict: false, precedence: true)
        XCTAssertEqual(h.sent.filter { $0 == .systemText(block) }.count, 1, "once per call, not per context change")
        h.conversation.lastContextKey = nil   // the next call (reconnect, rotation, renewal standby)
        h.conversation.sendContextNow()
        XCTAssertEqual(h.sent.filter { $0 == .systemText(block) }.count, 2, "again on the next call")
    }

    // MARK: S1024 merge with S1023's history (handoff task 4; r2 notes point 17)

    /// S1023's History record and RECENT CONVERSATION turn log on the harness, with one answered wearer turn.
    private func withHistory(_ h: R2Harness) -> HistoryStore {
        let history = HistoryStore(directory: h.dir.appendingPathComponent("history"))
        h.conversation.history = history
        history.begin()
        h.conversation.recentContextReset()
        h.wearerTurn(item: "item_q", response: "resp_q", transcript: "Which platform does the next train leave from?")
        h.server(.outputTranscriptDelta(responseId: "resp_q", delta: "Platform four, in six minutes."))
        h.server(.outputTranscriptDone(responseId: "resp_q", transcript: "Platform four, in six minutes."))
        h.server(.responseDone(responseId: "resp_q", status: "completed", functionCalls: []))
        return history
    }

    private func asterLines(_ history: HistoryStore) -> [String] {
        history.current?.lines.filter { $0.speaker == .aster }.map(\.text) ?? []
    }

    /// The RECENT CONVERSATION item a renewal would send now.
    private func renewalItem(_ h: R2Harness) -> String {
        h.conversation.sendRecentContext(kind: .renewal)
        for event in h.sent.reversed() { if case .userTextItem(_, let text, _) = event { return text } }
        return ""
    }

    /// The `metadata.aster_line` of the phone line's create just sent.
    private func lastLineTag(_ h: R2Harness) -> String {
        guard case .responseCreateBody(let body)? = h.creates.last else { return "" }
        return body["metadata"]?[ScriptedLine.metadataKey]?.stringValue ?? ""
    }

    /// Every line the router sent as a phone line stays out of RECENT CONVERSATION by its origin, also when the model
    /// said it a little differently (the guard lets a light rephrasing through) and for lines S1023's fixed-text filter
    /// never knew; History still shows them, as before.
    func testRecentConversationLeavesOutPhoneLinesByOriginNotByText() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        let history = withHistory(h)
        h.tools.speak(ConversationController.lensLossLine, reason: "lens_lost")
        h.server(.responseCreated(responseId: "resp_l1", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
        h.server(.outputTranscriptDelta(responseId: "resp_l1", delta: "The lens is off for now, so I'll keep talking. "))
        h.server(.outputTranscriptDone(responseId: "resp_l1", transcript: "The lens is off for now, so I'll keep talking."))
        h.server(.responseDone(responseId: "resp_l1", status: "completed", functionCalls: []))
        h.tools.speak("A synthetic battery line at ten percent.", reason: "notice:battery_low")
        h.server(.responseCreated(responseId: "resp_l2", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
        h.server(.outputTranscriptDelta(responseId: "resp_l2", delta: "A synthetic battery line at ten percent. "))
        h.server(.outputTranscriptDone(responseId: "resp_l2", transcript: "A synthetic battery line at ten percent."))
        h.server(.responseDone(responseId: "resp_l2", status: "completed", functionCalls: []))
        XCTAssertTrue(h.cancels.isEmpty, "both passed the guard")
        XCTAssertEqual(asterLines(history), ["Platform four, in six minutes.", "The lens is off for now, so I'll keep talking.",
                                             "A synthetic battery line at ten percent."], "History shows them, as before")
        let item = renewalItem(h)
        XCTAssertTrue(item.contains("Platform four, in six minutes."), item)
        XCTAssertFalse(item.contains("keep talking"), item)
        XCTAssertFalse(item.contains("battery line"), item)
    }

    /// r2's stale-rejection race (r2-design "Must change" item 12): the wearer's reply took a phone line's slot by
    /// position, then the server rejected the line's own create and r2 detached the reply from the line. The origin book
    /// still labels it the phone's (a safe default for looks only); that positional label never overrides the router, so
    /// RECENT CONVERSATION keeps the wearer's answer (else the item shows the question unanswered, and the reconnect line
    /// would ask "Still want ...?" about something Aster already answered).
    func testAReplyDetachedFromALineByAStaleRejectionStaysInRecentConversation() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        let history = withHistory(h)
        h.tools.speak("I lost the mic.", reason: "mic_lost")
        let lineEvent = h.lastEventId
        h.wearerTurn(item: "item_2", response: "vad_1", transcript: "When does the next bus leave?")
        h.server(.error(code: "conversation_already_has_active_response", message: "busy", eventId: lineEvent))
        XCTAssertNil(h.tools.scriptedLine(forResponse: "vad_1"), "r2 detached the reply from the line")
        XCTAssertEqual(h.tools.origins.origin(of: "vad_1"), .phone(reason: "mic_lost"), "the origin book's positional label")
        h.server(.outputTranscriptDelta(responseId: "vad_1", delta: "The next bus leaves at nine ten. "))
        h.server(.outputTranscriptDone(responseId: "vad_1", transcript: "The next bus leaves at nine ten."))
        h.server(.responseDone(responseId: "vad_1", status: "completed", functionCalls: []))
        XCTAssertTrue(h.cancels.isEmpty, "nothing was cut")
        XCTAssertEqual(asterLines(history).last, "The next bus leaves at nine ten.", "History keeps the answer")
        XCTAssertEqual(h.conversation.recentContext.log.entries.last(where: { $0.kind == .aster })?.phoneLine, false,
                       "the wearer's answer is not a phone line")
        let item = renewalItem(h)
        XCTAssertTrue(item.contains("User: When does the next bus leave?"), item)
        XCTAssertTrue(item.contains("Aster: The next bus leaves at nine ten."), item)
    }

    /// A tagged phone line the A4 collision cut at its creation is owed again, so it is not in the router's book. Words
    /// the server made before the cancel reached it are still the line's: the origin book (its label came from the line's
    /// own tag) decides only for a response cut at its creation, which was never heard, and RECENT CONVERSATION leaves
    /// them out.
    func testALineTheCollisionCutAtItsCreationStaysOutOfRecentConversation() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        _ = withHistory(h)
        h.tools.speak("A synthetic battery line at ten percent.", reason: "notice:battery_low")
        let tag = lastLineTag(h)
        h.conversation.wearerSpeaking = true
        h.server(.responseCreated(responseId: "resp_l1", metadata: [ScriptedLine.metadataKey: tag]))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_l1")], "the collision cancel")
        XCTAssertNil(h.tools.scriptedLine(forResponse: "resp_l1"), "owed again, not in the router's book")
        h.server(.outputTranscriptDelta(responseId: "resp_l1", delta: "A synthetic battery "))
        h.server(.outputTranscriptDone(responseId: "resp_l1", transcript: "A synthetic battery"))
        h.server(.responseDone(responseId: "resp_l1", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        h.conversation.wearerSpeaking = false
        let entry = h.conversation.recentContext.log.entries.last { $0.kind == .aster }
        XCTAssertEqual(entry?.text.contains("synthetic battery"), true)
        XCTAssertEqual(entry?.phoneLine, true, "the line's words, by its origin")
        XCTAssertFalse(renewalItem(h).contains("synthetic battery"))
    }

    /// Without a metadata echo (r2 hardware check 1) the line's own response is untagged and takes the line's create by
    /// position: the router's book names it the line, so RECENT CONVERSATION still leaves it out by origin.
    func testWithoutAMetadataEchoALineTakenByPositionStaysOutOfRecentConversation() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        _ = withHistory(h)
        h.tools.speak("Camera's still off.", reason: "camera_perm")
        h.server(.responseCreated(responseId: "resp_l1"))
        XCTAssertEqual(h.tools.scriptedLine(forResponse: "resp_l1")?.tagged, false, "the line, by position")
        h.server(.outputTranscriptDelta(responseId: "resp_l1", delta: "Camera's still off. "))
        h.server(.outputTranscriptDone(responseId: "resp_l1", transcript: "Camera's still off."))
        h.server(.responseDone(responseId: "resp_l1", status: "completed", functionCalls: []))
        XCTAssertTrue(h.cancels.isEmpty)
        let item = renewalItem(h)
        XCTAssertTrue(item.contains("Platform four, in six minutes."), item)
        XCTAssertFalse(item.contains("Camera's still off"), item)
    }

    /// A phone line the guard cut (the model ran off script) is not something Aster said: neither History nor RECENT
    /// CONVERSATION keeps the off-script words (the journal still has them, under a cancelled response).
    func testALineTheGuardCutIsNotRecordedAsAstersWords() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        let history = withHistory(h)
        h.tools.speak("Camera's still off.", reason: "camera_perm")
        h.server(.responseCreated(responseId: "resp_l1", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
        h.server(.outputTranscriptDelta(responseId: "resp_l1", delta: "Sure, happy to help with that file. "))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_l1")], "the guard cut it")
        h.server(.outputTranscriptDone(responseId: "resp_l1", transcript: "Sure, happy to help with that file."))
        h.server(.responseDone(responseId: "resp_l1", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        XCTAssertEqual(asterLines(history), ["Platform four, in six minutes."], "History: only what Aster said")
        XCTAssertEqual(h.conversation.recentContext.log.entries.filter { $0.kind == .aster }.map(\.text),
                       ["Platform four, in six minutes."])
        XCTAssertFalse(renewalItem(h).contains("happy to help"))
    }

    /// The model's reply to a bare "Aster" that the phone cut before it made a sound is not something Aster said: words
    /// the server had already made before the cancel reached it never reach History or RECENT CONVERSATION.
    func testABareNameReplyCutBeforeItSpokeIsNotRecordedAsAstersWords() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        let history = withHistory(h)
        h.wearerTurn(item: "item_A", response: "resp_A", transcript: "Aster.")
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_A")], "cut before a sound")
        h.server(.outputTranscriptDelta(responseId: "resp_A", delta: "Yes? What can I do "))
        h.server(.outputTranscriptDone(responseId: "resp_A", transcript: "Yes? What can I do for you today?"))
        h.server(.responseDone(responseId: "resp_A", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        XCTAssertEqual(asterLines(history), ["Platform four, in six minutes."], "History: only what Aster said")
        XCTAssertEqual(h.conversation.recentContext.log.entries.filter { $0.kind == .aster }.map(\.text),
                       ["Platform four, in six minutes."])
        XCTAssertFalse(renewalItem(h).contains("What can I do"))
    }

    // MARK: r2 fix: the 15-minute renewal swap (review #9)

    /// The next call ready (the Debug standby: no peer), as `renewalPreOpenConnected` leaves it: this call is 850 s old,
    /// the next one connected 1 s ago (9 s of the server's 10 s overlap left), so `stepRenewal` swaps only at a free floor;
    /// `swapToRenewedCall(forced: true)` is the swap forced at the deadline.
    private func readyNextCall(_ h: R2Harness) {
        let t = h.conversation.now
        h.conversation.options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1)
        h.conversation.sessionStart = t - 850
        h.conversation.renewal.ready = RenewalRun.ReadyCall(
            answer: SDPAnswer(sdp: "", callId: "rtc_next", model: nil, maxSessionSeconds: 900), instructions: nil,
            overlapSeconds: 10, exchangeStartedAt: t - 1, connectedAt: t - 1)
        h.realtime.debugStandbyReadyForTests = true
    }

    /// The swap's `conv_renew` record (nil: no swap yet).
    private func swapRecord(_ h: R2Harness) -> ProbeRecord? {
        h.records("conv_renew").last { $0.data["phase"]?.stringValue == "swap" }
    }

    /// The new call was asked to answer the wearer's last turn (`renewal_resume`; held during the swap, sent after it).
    private func resumeAsked(_ h: R2Harness) -> Bool {
        h.records("tool_create_deferred").contains { $0.data["reason"]?.stringValue == RenewalHandover.resumeReason }
            || h.records("tool_create_sent").contains { $0.data["origin"]?.stringValue == RenewalHandover.resumeReason }
    }

    /// The resume create's instructions once the new call's floor is free (the 0.6 s speech grace runs on the real clock).
    private func resumeInstructionsSent(_ h: R2Harness) async -> String? {
        try? await Task.sleep(nanoseconds: 700_000_000)
        h.tick()
        guard h.records("tool_create_sent").last?.data["origin"]?.stringValue == RenewalHandover.resumeReason else { return nil }
        return h.instructions(h.creates.last)
    }

    /// The hand-over item the new call was given.
    private func handoverText(_ h: R2Harness) -> String? {
        for event in h.sent { if case .userText(let text) = event, text.hasPrefix("[Hand-over") { return text } }
        return nil
    }

    /// Review #9 (high): a decline that stands settles the turn. Before, the reply wait stayed set until the 20 s turn
    /// timeout, so declined side talk every 10-25 s never left a free floor, the swap was forced at the deadline, and the
    /// new call was told to answer "the last request" out loud. Now the swap waits for nothing and asks nothing.
    func testDeclinedSideTalkLeavesTheFloorFreeForTheRenewalSwap() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        readyNextCall(h)
        h.wearerTurn(item: "item_S1", response: "resp_S1", transcript: "new paragraph, the totals look fine")
        h.declined(response: "resp_S1")
        try? await Task.sleep(nanoseconds: 100_000_000)
        h.wearerTurn(item: "item_S2", response: "resp_S2", transcript: "see you at six then")
        h.declined(response: "resp_S2")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.records("side_talk_declined").count, 2)
        XCTAssertTrue(h.records("side_talk_override").isEmpty)
        XCTAssertNil(h.conversation.awaitingReplySince, "no reply is owed to side talk")
        XCTAssertTrue(h.conversation.renewalFloorFree)
        h.conversation.stepRenewal(at: h.conversation.now)
        XCTAssertEqual(swapRecord(h)?.data["why"]?.stringValue, "floor_free", "swapped at the free floor, not forced")
        XCTAssertEqual(swapRecord(h)?.data["resumed_turn"], .bool(false))
        XCTAssertFalse(resumeAsked(h), "the new call is asked nothing")
        XCTAssertTrue(h.creates.isEmpty, "nothing is said")
    }

    /// Review #9: even a swap forced at the deadline right after declined side talk asks the new call for nothing.
    func testAForcedSwapAfterDeclinedSideTalkAsksTheNewCallForNothing() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        readyNextCall(h)
        h.wearerTurn(item: "item_S", response: "resp_S", transcript: "see you at six then")
        h.declined(response: "resp_S")
        try? await Task.sleep(nanoseconds: 100_000_000)
        h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
        XCTAssertEqual(swapRecord(h)?.data["resumed_turn"], .bool(false), "a declined turn is not unfinished")
        XCTAssertFalse(resumeAsked(h))
        XCTAssertEqual(handoverText(h)?.contains("not yet answered"), false)
        try? await Task.sleep(nanoseconds: 700_000_000)
        h.tick()
        XCTAssertFalse(h.tools.createOwed)
        XCTAssertTrue(h.creates.isEmpty, "nothing is said")
    }

    /// Review #9, second guard: the renewal never counts a side-talk turn whose decline was decided as owed, even with a
    /// reply wait still set for it (the floor stays free and the swap asks nothing).
    func testTheRenewalNeverCountsADecidedSideTalkTurnAsOwed() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        readyNextCall(h)
        h.wearerTurn(item: "item_S", response: "resp_S", transcript: "see you at six then")
        h.declined(response: "resp_S")
        try? await Task.sleep(nanoseconds: 100_000_000)
        h.conversation.awaitingReplySince = h.conversation.now
        XCTAssertTrue(h.conversation.renewalFloorFree)
        h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
        XCTAssertEqual(swapRecord(h)?.data["resumed_turn"], .bool(false))
        XCTAssertFalse(resumeAsked(h))
    }

    /// Review #9: a decline still waiting for its transcript keeps the floor (a free-floor swap waits the at most 2 s for
    /// it). A swap forced meanwhile decides it there: the old call's late transcript can never arrive, and the 2 s wait
    /// would die with the call. It is logged, the decline stands (no words), and the new call is asked nothing.
    func testADeclineStillWaitingForItsTranscriptIsDecidedAtAForcedSwap() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        readyNextCall(h)
        h.wearerTurn(item: "item_P", response: "resp_P", transcript: nil)
        h.declined(response: "resp_P")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(h.conversation.addressingBook.isPending("item_P"))
        XCTAssertFalse(h.conversation.renewalFloorFree, "a decision that may still answer the turn holds the floor")
        h.conversation.stepRenewal(at: h.conversation.now)
        XCTAssertNil(swapRecord(h), "no swap at a free floor while it is decided")
        h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
        let declined = h.records("side_talk_declined").last
        XCTAssertEqual(declined?.data["late"], .bool(true))
        XCTAssertEqual(declined?.data["renewal"], .bool(true), "decided by the swap, and logged")
        XCTAssertEqual(declined?.data["override"], .null, "no words: the decline stands")
        XCTAssertFalse(h.conversation.addressingBook.isPending("item_P"))
        XCTAssertEqual(swapRecord(h)?.data["resumed_turn"], .bool(false))
        XCTAssertFalse(resumeAsked(h))
        try? await Task.sleep(nanoseconds: UInt64((AddressingRules.declineTranscriptWait + 0.3) * 1_000_000_000))
        XCTAssertEqual(h.records("side_talk_declined").count, 1, "decided once")
        XCTAssertTrue(h.creates.isEmpty, "nothing is said")
    }

    /// Review #9: "answer the last request" with no words the new call can see made it re-answer an older request. A turn
    /// a forced swap cut before its transcript or any reply is not resumed blind: no resume is asked, and the log says why.
    /// (r2 follow-up: this turn is in the follow-up window, so the new call asks the wearer to say it again instead:
    /// testAnAddressedRequestCutBeforeItsWordsIsAskedAgain.)
    func testATurnCutBeforeAnyWordsIsNotResumedBlind() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        readyNextCall(h)
        h.wearerTurn(item: "item_A", response: nil, transcript: nil)
        XCTAssertNotNil(h.conversation.awaitingReplySince)
        h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
        XCTAssertEqual(swapRecord(h)?.data["resumed_turn"], .bool(false))
        XCTAssertEqual(swapRecord(h)?.data["resume_skipped"]?.stringValue, "no_words")
        XCTAssertFalse(resumeAsked(h))
    }

    /// Review #9 (kept from Build B): an addressed reply that was audibly cut by a forced swap is still resumed once on the
    /// new call, and the hand-over names the wearer's words and the cut.
    func testAReplyCutByAForcedSwapIsStillResumedOnce() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        readyNextCall(h)
        h.wearerTurn(item: "item_R", response: "resp_R", transcript: "how far is the station from here")
        h.server(.outputTranscriptDelta(responseId: "resp_R", delta: "It's about a "))
        h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
        XCTAssertEqual(swapRecord(h)?.data["resumed_turn"], .bool(true))
        let handover = handoverText(h) ?? ""
        XCTAssertTrue(handover.contains("how far is the station from here"), "the words the new call must answer")
        XCTAssertTrue(handover.contains("interrupted"))
        let instructions = await resumeInstructionsSent(h)
        XCTAssertEqual(instructions?.contains(RenewalHandover.resumeInstructions), true)
        XCTAssertEqual(h.records("tool_create_sent").filter { $0.data["origin"]?.stringValue == RenewalHandover.resumeReason }.count,
                       1, "once")
    }

    /// Review #9: a line whose verdict was still open (not addressed by the phone's own rules, no reply yet) when a forced
    /// swap cut it may be side talk: the new call gets the words and answers only if they were meant for Aster.
    func testAnUnjudgedLineAtAForcedSwapIsAnsweredOnlyIfItWasForAster() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.addressing.reset()   // no Talk window, no follow-up window: the phone does not know whom it is for
        readyNextCall(h)
        h.wearerTurn(item: "item_U", response: "resp_U", transcript: "see you at six then")
        XCTAssertEqual(h.conversation.pendingWearerLine, "see you at six then")
        h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
        XCTAssertEqual(swapRecord(h)?.data["resumed_turn"], .bool(true))
        XCTAssertTrue(handoverText(h)?.contains("see you at six then") ?? false)
        let instructions = await resumeInstructionsSent(h)
        XCTAssertEqual(instructions?.contains(RenewalHandover.resumeInstructions), false, "never \"answer it now\"")
        XCTAssertEqual(instructions?.contains("wait_for_user"), true, "it may stay silent")
    }

    // MARK: r2 fix: a create on its way at the renewal swap (review #1, #11)

    /// Review #1/#11: the line's create went to the current call on the first free tick and `checkRotation` swapped in the
    /// same tick (`responseActive` is false until response.created), so the old call was closed before it spoke and the
    /// line was forgotten. A free-floor swap now waits for it: then the line is spoken on this call, then the swap.
    func testARenewalSwapAtAFreeFloorWaitsForAPhoneLineOnItsWay() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        readyNextCall(h)
        h.tools.speak("The lens is on.", reason: "lens_status")
        XCTAssertEqual(h.creates.count, 1, "the line's create is on its way to the current call")
        XCTAssertTrue(h.tools.phoneLineInFlight)
        XCTAssertFalse(h.conversation.renewalFloorFree)
        h.conversation.stepRenewal(at: h.conversation.now)
        XCTAssertNil(swapRecord(h), "the swap waits for the line")
        h.server(.responseCreated(responseId: "resp_l1", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
        XCTAssertFalse(h.conversation.renewalFloorFree, "then the line is spoken on this call")
        h.server(.outputTranscriptDelta(responseId: "resp_l1", delta: "The lens is on."))
        h.server(.responseDone(responseId: "resp_l1", status: "completed", functionCalls: []))
        XCTAssertTrue(h.conversation.renewalFloorFree)
        h.conversation.stepRenewal(at: h.conversation.now)
        XCTAssertEqual(swapRecord(h)?.data["why"]?.stringValue, "floor_free")
        XCTAssertEqual(h.creates.count, 1, "said once")
        XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty)
    }

    /// Review #1/#11 (the reviewers' "ideally any create"): a plain create on its way (a result, the decline override) is
    /// lost the same way, so a free-floor swap waits for its response too.
    func testARenewalSwapAtAFreeFloorWaitsForAPlainCreateOnItsWay() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        readyNextCall(h)
        h.tools.respond(instructions: "Give the synthetic result now.", reason: "tools")
        XCTAssertEqual(h.creates.count, 1)
        XCTAssertFalse(h.conversation.renewalFloorFree)
        h.conversation.stepRenewal(at: h.conversation.now)
        XCTAssertNil(swapRecord(h), "the swap waits for its response")
        h.server(.responseCreated(responseId: "resp_p"))
        h.server(.outputTranscriptDelta(responseId: "resp_p", delta: "The synthetic result."))
        h.server(.responseDone(responseId: "resp_p", status: "completed", functionCalls: []))
        XCTAssertTrue(h.conversation.renewalFloorFree)
        h.conversation.stepRenewal(at: h.conversation.now)
        XCTAssertEqual(swapRecord(h)?.data["why"]?.stringValue, "floor_free")
    }

    /// Review #1/#11: a swap forced at the deadline while an answer or ending line is on its way: the old call is closed
    /// at once (nothing plays) and its events are no longer delivered, so the line was never heard. It is owed again with
    /// its first request time, logged, and said on the new call, once.
    func testAPhoneLineOnItsWayAtAForcedSwapIsSaidOnTheNewCall() async {
        for (reason, words) in [("lens_status", "The lens is on."), ("notice:thermal", "A synthetic ending line.")] {
            let h = R2Harness()
            await h.start()
            readyNextCall(h)
            h.tools.speak(words, reason: reason)
            XCTAssertTrue(h.tools.phoneLineInFlight, reason)
            let tag = lastLineTag(h)
            h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
            XCTAssertNotNil(swapRecord(h), reason)
            XCTAssertEqual(h.tools.owedScriptedReasons, [reason], "\(reason): owed again, not forgotten")
            let deferred = h.records("tool_create_deferred").last
            XCTAssertEqual(deferred?.data["reason"]?.stringValue, "handover", reason)
            XCTAssertEqual(deferred?.data["origin"]?.stringValue, reason)
            XCTAssertEqual(deferred?.data["requeued"], .bool(true), reason)
            let before = h.creates.count
            h.tick()
            XCTAssertEqual(h.creates.count, before + 1, "\(reason): said on the new call")
            XCTAssertEqual(h.instructions(h.creates.last)?.contains(words), true, reason)
            XCTAssertEqual(lastLineTag(h), tag, "\(reason): the same line")
            h.server(.responseCreated(responseId: "resp_new", metadata: [ScriptedLine.metadataKey: tag]))
            XCTAssertEqual(h.tools.scriptedLine(forResponse: "resp_new")?.tagged, true, reason)
            XCTAssertTrue(h.cancels.isEmpty, "\(reason): not cut as a duplicate")
            h.cleanUp()
        }
    }

    /// Review #1/#11: a status line on its way at the swap belonged to the old call, like the owed status lines the
    /// hand-over drops: it goes too, but logged, never silently.
    func testAStatusLineOnItsWayAtASwapIsDroppedAndLogged() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        readyNextCall(h)
        h.tools.speak("A synthetic battery line.", reason: "notice:battery_low")
        XCTAssertTrue(h.tools.phoneLineInFlight)
        h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
        XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty)
        let dropped = h.records("tool_create_dropped").last
        XCTAssertEqual(dropped?.data["reason"]?.stringValue, "handover")
        XCTAssertEqual(dropped?.data["origin"]?.stringValue, "notice:battery_low")
        XCTAssertEqual(dropped?.data["trigger"]?.stringValue, "in_flight")
        h.tick()
        XCTAssertEqual(h.creates.count, 1, "never said on the new call")
    }

    /// Review #1/#11: while the old call is still playing it stays open until it drains, so it may still say a line that
    /// was on its way to it: the line is not owed again (never twice), and the drop is logged.
    func testALineOnItsWayWhileTheOldCallStillPlaysIsNotOwedTwice() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("The lens is on.", reason: "lens_status")
        XCTAssertTrue(h.tools.phoneLineInFlight)
        h.tools.handOverToRenewedCall(oldCallMaySpeak: true)
        XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty, "the old call may still say it")
        let dropped = h.records("tool_create_dropped").last
        XCTAssertEqual(dropped?.data["reason"]?.stringValue, "handover")
        XCTAssertEqual(dropped?.data["origin"]?.stringValue, "lens_status")
        XCTAssertEqual(dropped?.data["trigger"]?.stringValue, "in_flight_old_call")
    }

    // MARK: r2 fix: a stall is not a refusal, and a refusal lasts one call (review #10, #12)

    /// Review #12 (c), #10: a response.created 3.5 s after the create (a slow link) is the line, said once, and the next
    /// line still goes with no context, tagged. Before, the 3 s silence turned no context off for the rest of the app run
    /// and sent the line again at once in the next shape.
    func testALateResponseAfterAStallIsSaidOnceAndNothingIsDowngraded() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("Camera's still off.", reason: "camera_perm")
        for _ in 0..<35 { h.tick() }
        XCTAssertEqual(h.creates.count, 1, "not sent again into the stall")
        XCTAssertTrue(h.records("scripted_create_refused").isEmpty, "a stall is no refusal")
        h.server(.responseCreated(responseId: "resp_late", metadata: ["aster_line": "l1"]))
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["reason"]?.stringValue, "created_late", "said once")
        XCTAssertFalse(h.tools.createOwed)
        h.server(.outputTranscriptDelta(responseId: "resp_late", delta: "Camera's still off. "))
        h.server(.responseDone(responseId: "resp_late", status: "completed", functionCalls: []))
        XCTAssertTrue(h.cancels.isEmpty)
        h.tools.speak("A synthetic battery line.", reason: "notice:battery_low")
        XCTAssertEqual(h.creates.count, 2)
        XCTAssertEqual(h.lastBody?["input"], .array([]), "still no context")
        XCTAssertEqual(h.lastBody?["metadata"]?["aster_line"]?.stringValue, "l2", "still tagged")
    }

    /// Review #10 (case 2): "Lost you for a second." goes right after a reconnect, tagged over the whole conversation,
    /// when the link is least stable. A 4 s stall there is no refusal, and even an error naming its create drops only that
    /// line (its one fallback would be today's untagged create over the whole conversation): the call keeps its tags, so
    /// the guard can still cut and a duplicate is still known. Before, either one turned tagging off for the app run.
    func testTheReconnectLineNeverTurnsTaggingOff() async {
        let instructions = "Say \"Lost you for a second.\" and nothing else."
        do {
            let h = R2Harness()
            await h.start()
            h.tools.speak("Lost you for a second.", reason: "reconnected", instructions: instructions)
            XCTAssertEqual(h.lastBody?["metadata"]?["aster_line"]?.stringValue, "l1", "tagged, over the conversation")
            XCTAssertNil(h.lastBody?["input"])
            for _ in 0..<41 { h.tick() }
            XCTAssertTrue(h.records("scripted_create_refused").isEmpty, "a 4 s stall is no refusal")
            XCTAssertEqual(h.creates.count, 1, "held after the stall")
            h.serverHeard()
            h.tick()
            XCTAssertEqual(h.creates.count, 2)
            XCTAssertEqual(h.lastBody?["metadata"]?["aster_line"]?.stringValue, "l1", "still tagged")
            h.cleanUp()
        }
        do {
            let h = R2Harness()
            await h.start()
            h.tools.speak("Lost you for a second.", reason: "reconnected", instructions: instructions)
            h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
            let refused = h.records("scripted_create_refused").last
            XCTAssertEqual(refused?.data["scope"]?.stringValue, "line")
            XCTAssertEqual(refused?.data["next"], .null)
            XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty, "only that line goes")
            XCTAssertEqual(h.records("tool_create_dropped").last?.data["reason"]?.stringValue, "refused")
            h.tick()
            XCTAssertEqual(h.creates.count, 1, "never today's untagged create over the whole conversation")
            h.tools.speak("A synthetic battery line.", reason: "notice:battery_low")
            XCTAssertEqual(h.creates.count, 2)
            XCTAssertEqual(h.lastBody?["input"], .array([]))
            XCTAssertEqual(h.lastBody?["metadata"]?["aster_line"]?.stringValue, "l2", "the call keeps its tags")
            h.cleanUp()
        }
    }

    /// Review #10, #12: a shape the server does refuse (an error naming the create) falls back for the rest of that call
    /// only. A reconnect (`cancelAll` at openCall) or a renewal (the hand-over) starts the next call with no context,
    /// tagged, again: a wrong refusal costs one call, not the app run. s1025 r3: the step after no context is the
    /// minimal context, for the rest of that call.
    func testAShapeTheServerRefusesFallsBackForThatCallOnly() async {
        for newCall in ["reconnect", "renewal"] {
            let h = R2Harness()
            await h.start()
            h.tools.speak("Camera's still off.", reason: "camera_perm")
            h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
            let refused = h.records("scripted_create_refused").last
            XCTAssertEqual(refused?.data["next"]?.stringValue, "minimal_context", newCall)
            XCTAssertEqual(refused?.data["scope"]?.stringValue, "call", newCall)
            h.tick()
            XCTAssertEqual(h.lastBody?["input"]?.arrayValue?.count, 1, "\(newCall): this call: the minimal context")
            XCTAssertEqual(h.records("tool_create_sent").last?.data["shape"]?.stringValue, "minimal_context", newCall)
            if newCall == "reconnect" { h.tools.cancelAll() } else { h.tools.handOverToRenewedCall() }
            h.tools.speak("A synthetic battery line.", reason: "notice:battery_low")
            XCTAssertEqual(h.lastBody?["input"], .array([]), "\(newCall): the next call tries no context again")
            XCTAssertNotNil(h.lastBody?["metadata"]?["aster_line"], newCall)
            h.cleanUp()
        }
    }

    /// Review #12 (b): the link drops with the mic open while a line's create is on its way. transportLost only schedules
    /// a reconnect and the 3 s timer runs on (as it does while ICE still reads connected: libwebrtc needs 5-7 s to call a
    /// stalled link lost): that is no refusal. The reconnect's openCall cancels everything, and the new call's lines go
    /// with no context, tagged.
    func testALineOnItsWayWhenTheLinkDropsIsNoRefusal() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("Camera's still off.", reason: "camera_perm")
        h.conversation.transportLost(reason: "disconnected:synthetic", mayRecover: true)
        h.conversation.reconnectTask?.cancel()   // the harness opens no new call
        guard case .reconnecting = h.conversation.phase else { return XCTFail("reconnecting") }
        for _ in 0..<31 { h.tick() }
        XCTAssertTrue(h.records("scripted_create_refused").isEmpty, "a dropped link is no refusal")
        // openCall(.reconnect): everything of the old call goes, then the new call is live.
        h.tools.cancelAll()
        h.conversation.phase = .live
        h.conversation.channelOpen = true
        h.tools.speak("A synthetic battery line.", reason: "notice:battery_low")
        XCTAssertEqual(h.creates.count, 2)
        XCTAssertEqual(h.lastBody?["input"], .array([]), "the new call's line: no context")
        XCTAssertEqual(h.lastBody?["metadata"]?["aster_line"]?.stringValue, "l2", "tagged")
    }

    // MARK: s1025 r3 unit fallback (T4): the lens line on the fallback path

    /// The lens line through the real path, due once the loss lasted 3 s, sent with no context; then the server refuses
    /// that create (an error naming it).
    private func lensLineRefusedWithNoContext(_ h: R2Harness) {
        h.lens.handle(directive: .lensLost(.lensOff))
        h.conversation.handle(lensEvent: .firstLossThisWear)
        for _ in 0..<31 { h.tick() }   // the 3 s minimum loss
        XCTAssertEqual(h.creates.count, 1, "the lens line")
        XCTAssertEqual(h.lastBody?["input"], .array([]), "no context first")
        h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
    }

    /// s1025 r3: a no-context create the server refuses falls back first to the minimal context, for the rest of the
    /// call: the same exact words, an input of one system message that carries them, tool_choice none on the response
    /// and the tag. The old next step was the whole conversation with the session's tools off: on round 2's bench the
    /// lens line was said there in 1/16 and 1/24 trials (the model answered the previous ask, and the guard cut it
    /// after 3-6 words, so the loss went unannounced). The session's tools stay on; a later line takes the same shape.
    func testARefusedNoContextLensLineGoesAgainInTheMinimalContext() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        lensLineRefusedWithNoContext(h)
        let refused = h.records("scripted_create_refused").last
        XCTAssertEqual(refused?.data["origin"]?.stringValue, "lens_lost")
        XCTAssertEqual(refused?.data["shape"]?.stringValue, "no_context")
        XCTAssertEqual(refused?.data["next"]?.stringValue, "minimal_context")
        XCTAssertEqual(refused?.data["scope"]?.stringValue, "call")
        XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_lost"], "owed again")
        h.tick()
        XCTAssertEqual(h.creates.count, 2)
        guard let body = h.lastBody else { return XCTFail("a body create") }
        let text = ScriptedLine.noContextInstructions(ConversationController.lensLossLine, discretion: [])
        XCTAssertEqual(body["instructions"]?.stringValue, text, "the same exact-words instructions")
        let input = body["input"]?.arrayValue ?? []
        XCTAssertEqual(input.count, 1, "one message item")
        XCTAssertEqual(input.first?["type"]?.stringValue, "message")
        XCTAssertEqual(input.first?["role"]?.stringValue, "system")
        let parts = input.first?["content"]?.arrayValue ?? []
        XCTAssertEqual(parts.count, 1)
        XCTAssertEqual(parts.first?["type"]?.stringValue, "input_text")
        XCTAssertEqual(parts.first?["text"]?.stringValue, text, "the message carries them")
        XCTAssertEqual(body["tool_choice"]?.stringValue, "none", "tools off on the response itself")
        XCTAssertEqual(body["metadata"]?["aster_line"]?.stringValue, "l1", "the same line, tagged")
        XCTAssertFalse(h.sent.contains { $0.type == "session.update" && $0.asJSON()["session"]?["tool_choice"] != nil },
                       "no session tool_choice switch")
        let sent = h.records("tool_create_sent").last
        XCTAssertEqual(sent?.data["shape"]?.stringValue, "minimal_context")
        XCTAssertEqual(sent?.data["origin"]?.stringValue, "lens_lost")
        XCTAssertEqual(sent?.data["tagged"], .bool(true))
        // Said; a later line in the same call goes in the minimal context too.
        h.server(.responseCreated(responseId: "resp_l1", metadata: ["aster_line": "l1"]))
        XCTAssertEqual(h.tools.scriptedLine(forResponse: "resp_l1")?.tagged, true)
        h.server(.responseDone(responseId: "resp_l1", status: "completed", functionCalls: []))
        h.tools.speak("I lost the mic.", reason: "mic_lost")
        XCTAssertEqual(h.creates.count, 3)
        XCTAssertEqual(h.lastBody?["input"]?.arrayValue?.count, 1, "the rest of the call: the minimal context")
        XCTAssertEqual(h.lastBody?["metadata"]?["aster_line"]?.stringValue, "l2")
        XCTAssertEqual(h.records("scripted_create_refused").count, 1)
    }

    /// s1025 r3: silence is still never a refusal. A minimal create with no response.created for 3 s stalled: the line
    /// is owed again in the same shape once the server is heard from, and nothing steps on to the whole conversation.
    func testAStalledMinimalCreateIsOwedAgainInTheSameShape() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("I lost the mic.", reason: "mic_lost")
        h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
        h.tick()
        XCTAssertEqual(h.lastBody?["input"]?.arrayValue?.count, 1, "the minimal context")
        for _ in 0..<31 { h.tick() }
        XCTAssertEqual(h.records("scripted_create_stalled").last?.data["shape"]?.stringValue, "minimal_context")
        XCTAssertEqual(h.records("scripted_create_refused").count, 1, "a stall is no refusal")
        XCTAssertEqual(h.tools.owedScriptedReasons, ["mic_lost"], "owed again")
        XCTAssertEqual(h.creates.count, 2, "not sent into the same stall")
        h.serverHeard()
        h.tick()
        XCTAssertEqual(h.creates.count, 3)
        XCTAssertEqual(h.lastBody?["input"]?.arrayValue?.count, 1, "the same shape, never the whole conversation")
        XCTAssertEqual(h.lastBody?["metadata"]?["aster_line"]?.stringValue, "l1")
        XCTAssertFalse(h.sent.contains { $0.asJSON()["session"]?["tool_choice"] != nil },
                       "the session's tools stayed on")
    }

    /// s1025 r3: the reconnect line needs the conversation, so the minimal context is never its shape: after a refused
    /// no-context create it still goes tagged over the whole conversation with its own instructions.
    func testTheReconnectLineKeepsTheWholeConversationAfterANoContextRefusal() async {
        let instructions = "Say \"Lost you for a second.\" and nothing else."
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("A synthetic battery line.", reason: "notice:battery_low")
        h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
        XCTAssertEqual(h.records("scripted_create_refused").last?.data["next"]?.stringValue, "minimal_context")
        h.tick()   // the battery line in the minimal context, said
        h.server(.responseCreated(responseId: "resp_l1", metadata: ["aster_line": "l1"]))
        h.server(.responseDone(responseId: "resp_l1", status: "completed", functionCalls: []))
        h.tools.speak("Lost you for a second.", reason: "reconnected", instructions: instructions)
        XCTAssertEqual(h.creates.count, 3)
        guard let body = h.lastBody else { return XCTFail("tagged") }
        XCTAssertNil(body["input"], "the whole conversation")
        XCTAssertEqual(body["metadata"]?["aster_line"]?.stringValue, "l2")
        XCTAssertEqual(body["instructions"]?.stringValue, h.tools.composedInstructions(instructions))
        XCTAssertEqual(h.records("tool_create_sent").last?.data["shape"]?.stringValue, "tagged")
    }

    /// MG2 (s1025 r3): the minimal context carries the line twice, in its instructions and in its one message; the send
    /// audit redacts a sealed value in both before the create leaves the phone (a synthetic note and line).
    func testASealedValueNeverReachesTheModelThroughTheMinimalContext() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.memoryEngine = MemoryConversation(vault: SealedNoteVault())
        let redacted = ScriptedLine.noContextInstructions("Your locker code is [sealed].", discretion: [])
        h.tools.speak("Your locker code is 4471.", reason: "voice_cmd:synthetic")
        XCTAssertEqual(h.lastBody?["instructions"]?.stringValue, redacted, "no context: redacted as before")
        h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
        h.tick()
        guard let body = h.lastBody else { return XCTFail("the minimal context") }
        XCTAssertEqual(body["input"]?.arrayValue?.count, 1, "the minimal context")
        XCTAssertEqual(body["instructions"]?.stringValue, redacted)
        XCTAssertEqual(body["input"]?.arrayValue?.first?["content"]?.arrayValue?.first?["text"]?.stringValue, redacted,
                       "its message is redacted too")
        XCTAssertFalse(JSONValue.object(body).encodedString().contains("4471"))
    }

    /// s1025 r3: with the minimal context refused too, a status line with exact words is never sent over the whole
    /// conversation in that call (there the model answered the previous ask and the guard cut it; round 2's bench: the
    /// lens line said in 1/16 and 1/24 trials). The lens line is dropped (`refused`, logged) and the wear's
    /// announcement left for a later loss; the phone's own lens line still shows the state. A later status line in the
    /// call is dropped at once. An answer line (camera_perm) still goes tagged over the whole conversation with the
    /// session's tools off, as before.
    func testWithTheMinimalContextRefusedTooTheLensLineIsDroppedAndAnAnswerStillGoesOverTheConversation() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        lensLineRefusedWithNoContext(h)
        h.tick()
        XCTAssertEqual(h.records("tool_create_sent").last?.data["shape"]?.stringValue, "minimal_context")
        XCTAssertEqual(h.creates.count, 2)
        h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
        let refused = h.records("scripted_create_refused").last
        XCTAssertEqual(refused?.data["shape"]?.stringValue, "minimal_context")
        XCTAssertEqual(refused?.data["next"], .null, "no shape left for a status line")
        XCTAssertEqual(refused?.data["scope"]?.stringValue, "call")
        let dropped = h.records("tool_create_dropped").last
        XCTAssertEqual(dropped?.data["reason"]?.stringValue, "refused")
        XCTAssertEqual(dropped?.data["origin"]?.stringValue, "lens_lost")
        XCTAssertFalse(h.tools.createOwed)
        for _ in 0..<20 { h.tick() }
        XCTAssertEqual(h.creates.count, 2, "never sent over the whole conversation")
        XCTAssertFalse(h.sent.contains { $0.asJSON()["session"]?["tool_choice"] != nil }, "no full-context switch")
        XCTAssertFalse(h.conversation.lensLossSpoken, "the wear's announcement is left for a later loss")
        XCTAssertEqual(h.records("lens_line_rearmed").last?.data["why"]?.stringValue, "refused")
        // A later status line in the call: dropped at once, even while the floor is busy (never left owed).
        h.conversation.wearerSpeaking = true
        h.tools.speak("I lost the mic.", reason: "mic_lost")
        XCTAssertEqual(h.creates.count, 2)
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["origin"]?.stringValue, "mic_lost")
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["reason"]?.stringValue, "refused")
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["trigger"]?.stringValue, "mic_lost", "at the ask")
        XCTAssertFalse(h.tools.createOwed)
        h.conversation.wearerSpeaking = false
        // An answer line keeps the whole conversation, tagged, with the session's tools off.
        h.tools.speak("Camera's still off.", reason: "camera_perm")
        XCTAssertEqual(h.creates.count, 3)
        guard let body = h.lastBody else { return XCTFail("tagged") }
        XCTAssertNil(body["input"], "the whole conversation")
        XCTAssertEqual(body["metadata"]?["aster_line"]?.stringValue, "l3")
        XCTAssertEqual(body["instructions"]?.stringValue,
                       h.tools.composedInstructions(ScriptedLine.exactInstruction("Camera's still off.")))
        XCTAssertEqual(h.records("tool_create_sent").last?.data["shape"]?.stringValue, "tagged")
        XCTAssertEqual(h.sent.compactMap { $0.asJSON()["session"]?["tool_choice"]?.stringValue }, ["none"])
    }

    /// s1025 r3: the reconnect line is a status line, but it needs the conversation: with both context-free shapes
    /// refused it is never dropped with the status lines, and still goes tagged over the whole conversation with its
    /// own instructions (the guard allows its short question).
    func testTheReconnectLineIsNeverDroppedWithTheStatusLines() async {
        let instructions = "Say \"Lost you for a second.\" and nothing else."
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("A synthetic battery line.", reason: "notice:battery_low")
        h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
        h.tick()
        h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["origin"]?.stringValue, "notice:battery_low")
        XCTAssertEqual(h.creates.count, 2)
        h.tools.speak("Lost you for a second.", reason: "reconnected", instructions: instructions)
        XCTAssertEqual(h.creates.count, 3, "said, not dropped")
        guard let body = h.lastBody else { return XCTFail("tagged") }
        XCTAssertNil(body["input"], "the whole conversation")
        XCTAssertEqual(body["metadata"]?["aster_line"]?.stringValue, "l2")
        XCTAssertEqual(body["instructions"]?.stringValue, h.tools.composedInstructions(instructions))
        XCTAssertNotEqual(h.records("tool_create_dropped").last?.data["origin"]?.stringValue, "reconnected")
    }

    // MARK: Quality 25 Oct r3 follow-ups (the fallback check's should-fixes)

    /// Both context-free shapes refused in this call (a status line refused in no context, then in the minimal context):
    /// a status line is dropped from now on, never sent over the whole conversation.
    private func refuseBothContextFreeShapes(_ h: R2Harness) {
        h.tools.speak("A synthetic glasses line.", reason: "notice:eligibility_nil")
        h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
        h.tick()
        XCTAssertEqual(h.records("tool_create_sent").last?.data["shape"]?.stringValue, "minimal_context")
        h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["origin"]?.stringValue, "notice:eligibility_nil")
        XCTAssertEqual(h.creates.count, 2)
    }

    /// Should-fix 0: the mic-loss paths give the wearer's own audio back (music or a podcast Aster's session paused) once
    /// their line drains, or at once when they speak none. With both context-free shapes refused the line is dropped at
    /// the ask: no response came, so nothing gave the audio back until the wearer's next Talk, pause or end. A mic-loss
    /// line dropped before it was said asks for the release now, for the lost mic and the silent one, and the release's
    /// own rules decide. The simulator cannot yield the session, so the Developer "keep glasses audio" setting stands in:
    /// the release then logs that it was asked and kept the audio.
    func testAMicLossLineDroppedBeforeItWasSaidGivesTheWearersAudioBack() async {
        for path in ["mic_lost", "mic_silent"] {
            let h = R2Harness()
            await h.start()
            refuseBothContextFreeShapes(h)
            h.conversation.audio.debugSetPausedOtherAudioForTests(true)   // Aster's session paused the wearer's audio
            h.conversation.experience.keepGlassesAudioWhilePaused = true
            if path == "mic_lost" {
                h.conversation.micLost()
            } else {
                var e = MicSilenceEvidence()
                e.inputStartedAt = h.conversation.now - 4.2
                e.lastInputStartMs = 4036
                h.conversation.micSilent(e, otherHeadsets: [], outputRunning: true)
            }
            XCTAssertFalse(h.conversation.gate.isOpen, path)
            let dropped = h.records("tool_create_dropped").last
            XCTAssertEqual(dropped?.data["reason"]?.stringValue, "refused", "\(path): dropped at the ask")
            XCTAssertTrue(dropped?.data["origin"]?.stringValue?.hasPrefix("mic_lost") ?? false, path)
            XCTAssertEqual(h.creates.count, 2, "\(path): never said over the whole conversation")
            let release = h.records("conv_audio_release_skipped").last
            XCTAssertEqual(release?.data["reason"]?.stringValue, "mic_line_dropped", "\(path): the release was asked")
            XCTAssertEqual(release?.data["why"]?.stringValue, "keep_glasses_audio", path)
            h.cleanUp()
        }
        // An ending notice drops the mic line owed behind another line's create: its own response ends the session's
        // audio, so no release is asked for it.
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.audio.debugSetPausedOtherAudioForTests(true)
        h.conversation.experience.keepGlassesAudioWhilePaused = true
        h.tools.speak("Camera's still off.", reason: "camera_perm")
        XCTAssertEqual(h.creates.count, 1, "a line's create on its way")
        h.conversation.micLost()
        XCTAssertEqual(h.tools.owedScriptedReasons, ["mic_lost"], "owed behind it")
        h.tools.speak("A synthetic heat line.", reason: "notice:thermal")
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["reason"]?.stringValue, "ending")
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["origin"]?.stringValue, "mic_lost")
        XCTAssertFalse(h.records("conv_audio_release_skipped").contains { $0.data["reason"]?.stringValue == "mic_line_dropped" },
                       "no release before the ending notice")
    }

    /// Should-fix 1: the fallback's claim, a status line is never sent over the whole conversation however it comes back
    /// into the queue, rested on two guards that each cover the other (the flush's prune drop and `sendScripted`'s
    /// backstop), and no test pinned the pair: with both gone, all focused tests passed and a mic line that came back
    /// after both refusals went out a second time, tagged, over the whole conversation. Here it comes back through a late
    /// `conversation_already_has_active_response` rejection after an untagged reply took its slot: it is never sent again.
    func testAStatusLineBackInTheQueueAfterBothRefusalsIsNeverSentOverTheConversation() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("Camera's still off.", reason: "camera_perm")
        h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
        h.tick()
        h.server(.responseCreated(responseId: "resp_c", metadata: ["aster_line": "l1"]))
        h.server(.responseDone(responseId: "resp_c", status: "completed", functionCalls: []))
        h.tools.speak("I lost the mic.", reason: "mic_lost")
        let micEvent = h.lastEventId
        XCTAssertEqual(h.records("tool_create_sent").last?.data["shape"]?.stringValue, "minimal_context")
        XCTAssertEqual(h.creates.count, 3)
        h.server(.responseCreated(responseId: "vad_1"))   // an untagged reply takes the mic line's slot by position
        h.server(.responseDone(responseId: "vad_1", status: "completed", functionCalls: []))
        h.tools.speak("Bringing the display back.", reason: "lens_status")
        XCTAssertEqual(h.creates.count, 4)
        h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
        XCTAssertEqual(h.records("scripted_create_refused").last?.data["next"]?.stringValue, "tagged")
        // The mic line's create is rejected late: it comes back into the queue with no shape left.
        h.server(.error(code: "conversation_already_has_active_response", message: "a synthetic rejection", eventId: micEvent))
        XCTAssertEqual(h.records("tool_create_deferred").last?.data["stale"], .bool(true))
        h.tick()
        XCTAssertEqual(h.creates.count, 5)
        XCTAssertEqual(h.records("tool_create_sent").last?.data["origin"]?.stringValue, "lens_status")
        h.server(.responseCreated(responseId: "resp_ls", metadata: ["aster_line": "l3"]))
        h.server(.responseDone(responseId: "resp_ls", status: "completed", functionCalls: []))
        for _ in 0..<30 { h.tick() }
        XCTAssertEqual(h.records("tool_create_sent").filter { $0.data["origin"]?.stringValue == "mic_lost" }.count, 1,
                       "never sent again, over the whole conversation")
        XCTAssertEqual(h.creates.count, 5)
        XCTAssertEqual(h.records("tool_create_dropped").last { $0.data["origin"]?.stringValue == "mic_lost" }?
            .data["reason"]?.stringValue, "refused")
        XCTAssertFalse(h.tools.createOwed)
    }

    /// Nit 2: when an answer's minimal context is refused (the call's last context-free shape), a status line owed
    /// behind it is dropped at that refusal, as the fallback's commit says, not a tick later by the prune.
    func testAMinimalRefusalDropsTheStatusLineOwedBehindItAtOnce() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.tools.speak("Camera's still off.", reason: "camera_perm")
        h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
        h.tick()
        XCTAssertEqual(h.records("tool_create_sent").last?.data["shape"]?.stringValue, "minimal_context")
        XCTAssertEqual(h.creates.count, 2)
        h.tools.speak("A synthetic battery line.", reason: "notice:battery_low")
        XCTAssertEqual(h.tools.owedScriptedReasons, ["notice:battery_low"], "owed behind the create on its way")
        h.server(.error(code: "invalid_request_error", message: "a synthetic refusal", eventId: h.lastEventId))
        XCTAssertEqual(h.records("scripted_create_refused").last?.data["next"]?.stringValue, "tagged")
        let dropped = h.records("tool_create_dropped").last
        XCTAssertEqual(dropped?.data["origin"]?.stringValue, "notice:battery_low")
        XCTAssertEqual(dropped?.data["reason"]?.stringValue, "refused")
        XCTAssertEqual(dropped?.data["trigger"]?.stringValue, "refused", "dropped at the refusal itself")
        XCTAssertEqual(h.tools.owedScriptedReasons, ["camera_perm"])
        h.tick()
        XCTAssertEqual(h.creates.count, 3)
        XCTAssertEqual(h.records("tool_create_sent").last?.data["origin"]?.stringValue, "camera_perm")
        XCTAssertEqual(h.records("tool_create_sent").last?.data["shape"]?.stringValue, "tagged")
    }

    // MARK: r2 fix: words that land after the 2 s wait (review #6, #16)

    /// A declined turn with no transcript yet, its 2 s wait run out (decided without words, the decline stands).
    private func declinedWithoutWords(talkWindow: Bool = false) async -> R2Harness {
        let h = R2Harness()
        await h.start(talkWindow: talkWindow)
        h.wearerTurn(item: "item_L", response: "resp_L", transcript: nil)
        h.declined(response: "resp_L")
        return h
    }

    private func waitOutTheDeclineWait() async {
        try? await Task.sleep(nanoseconds: UInt64((AddressingRules.declineTranscriptWait + 0.4) * 1_000_000_000))
    }

    /// Review #6, #16: the model declined before the transcript landed and the 2 s wait decided the turn without words.
    /// The words landing later (a transcription stall, more likely with gpt-4o-transcribe) were never looked at, so a
    /// request that named Aster, or came in a deliberate Talk window, went unanswered. They are decided once more now:
    /// one note, one plain create, the line kept, once per item.
    func testARequestWhoseWordsLandAfterTheWaitIsStillAnswered() async {
        let named = await declinedWithoutWords()
        let talk = await declinedWithoutWords(talkWindow: true)
        defer { named.cleanUp(); talk.cleanUp() }
        await waitOutTheDeclineWait()
        for h in [named, talk] {
            XCTAssertEqual(h.records("side_talk_declined").last?.data["late"], .bool(true), "the wait decided it")
            XCTAssertEqual(h.records("side_talk_declined").last?.data["override"], .null, "without words it stands")
            XCTAssertTrue(h.creates.isEmpty)
        }
        let words = "Aster, how far is the station from here?"
        named.server(.inputTranscriptCompleted(itemId: "item_L", transcript: words))
        talk.server(.inputTranscriptCompleted(itemId: "item_L", transcript: "how far is the station"))
        for (h, why) in [(named, "named"), (talk, "talk_window")] {
            XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, why)
            XCTAssertEqual(h.records("side_talk_override").last?.data["recheck"]?.stringValue, "transcript", why)
            XCTAssertEqual(h.records("side_talk_recheck").last?.data["override"]?.stringValue, why)
            XCTAssertEqual(h.records("side_talk_declined").count, 1, "\(why): the first verdict is logged once")
            let note = h.sent.firstIndex(of: .userText(AddressingRules.overrideNote))
            let create = h.sent.firstIndex(of: .responseCreate(instructions: nil))
            XCTAssertNotNil(note, why)
            XCTAssertNotNil(create, why)
            if let note, let create { XCTAssertLessThan(note, create, "\(why): the note, then the create") }
            XCTAssertEqual(h.creates.count, 1, "\(why): answered once")
            XCTAssertFalse(h.conversation.sideTalkItemIds.contains("item_L"), "\(why): no longer side talk")
            XCTAssertTrue(h.conversation.turnAddressedByPolicy, why)
        }
        XCTAssertEqual(named.conversation.pendingWearerLine, words, "its line reaches History once the answer starts")
        // Once per item: the same words again change nothing.
        named.server(.inputTranscriptCompleted(itemId: "item_L", transcript: words))
        XCTAssertEqual(named.records("side_talk_override").count, 1)
        XCTAssertEqual(named.creates.count, 1)
        // Unchanged: words that land inside the wait decide the turn there.
        let inside = R2Harness()
        await inside.start()
        defer { inside.cleanUp() }
        inside.wearerTurn(item: "item_I", response: "resp_I", transcript: nil)
        inside.declined(response: "resp_I")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(inside.conversation.addressingBook.isPending("item_I"))
        inside.server(.inputTranscriptCompleted(itemId: "item_I", transcript: words))
        XCTAssertEqual(inside.records("side_talk_override").last?.data["why"]?.stringValue, "named")
        XCTAssertNil(inside.records("side_talk_override").last?.data["recheck"], "the first decision, not a recheck")
        XCTAssertEqual(inside.creates.count, 1)
    }

    /// Review #6, #16: late words are answered only for the turn still in progress, only while it is fresh, and only with
    /// request words: never once a newer turn started, never 8 s after the turn ended (a stale question out of the blue),
    /// never a lone filler. Each recheck is logged without words.
    func testLateWordsAreAnsweredOnlyForAFreshCurrentTurnWithRequestWords() async {
        let newer = await declinedWithoutWords()
        let filler = await declinedWithoutWords()
        // A turn that ended 9 s ago (the transcript stalled for longer than the cap).
        let stale = R2Harness()
        await stale.start()
        let ago = ProbeClock.monoNs() - 9_000_000_000
        stale.conversation.handle(update: .server(.speechStarted(itemId: "item_L", audioStartMs: nil),
                                                  receivedMonoNs: ago - 1_000_000_000))
        stale.conversation.handle(update: .server(.speechStopped(itemId: "item_L", audioEndMs: nil), receivedMonoNs: ago))
        stale.server(.responseCreated(responseId: "resp_L"))
        stale.declined(response: "resp_L")
        defer { newer.cleanUp(); filler.cleanUp(); stale.cleanUp() }
        await waitOutTheDeclineWait()
        newer.server(.speechStarted(itemId: "item_next", audioStartMs: nil))
        let words = "Aster, how far is the station from here?"
        newer.server(.inputTranscriptCompleted(itemId: "item_L", transcript: words))
        stale.server(.inputTranscriptCompleted(itemId: "item_L", transcript: words))
        filler.server(.inputTranscriptCompleted(itemId: "item_L", transcript: "Hmm."))
        for (h, skipped) in [(newer, "newer_turn"), (stale, "stale")] {
            let recheck = h.records("side_talk_recheck").last
            XCTAssertEqual(recheck?.data["trigger"]?.stringValue, "transcript", skipped)
            XCTAssertEqual(recheck?.data["skipped"]?.stringValue, skipped)
            XCTAssertEqual(recheck?.data["named"], .bool(true), skipped)
        }
        let recheck = filler.records("side_talk_recheck").last
        XCTAssertNotNil(recheck, "the filler's words were looked at")
        XCTAssertEqual(recheck?.data["override"], .null, "a lone filler is never a request")
        XCTAssertEqual(recheck?.data["words"], .int(1))
        XCTAssertFalse(recheck.map { String(describing: $0.data) }?.contains("station") ?? true, "never the words")
        for h in [newer, stale, filler] {
            XCTAssertTrue(h.records("side_talk_override").isEmpty)
            XCTAssertFalse(h.sent.contains(.userText(AddressingRules.overrideNote)))
            XCTAssertTrue(h.creates.isEmpty, "nothing is said")
        }
    }

    /// Review #6 (verdict): the words can land between the decline's response.done and the router's report of it (its
    /// batch runs on a later main-actor turn). A side-talk transcript never became the turn's utterance, so the report saw
    /// none, waited 2 s and decided the turn without the words it already had: a named request went unanswered.
    func testWordsThatLandBeforeTheRoutersDeclineReportDecideIt() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_G", response: "resp_G", transcript: nil)
        h.declined(response: "resp_G")
        XCTAssertTrue(h.conversation.sideTalkItemIds.contains("item_G"), "side talk from response.done")
        XCTAssertFalse(h.conversation.addressingBook.isPending("item_G"), "not reported by the router yet")
        h.server(.inputTranscriptCompleted(itemId: "item_G", transcript: "Aster, how far is the station from here?"))
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, "named")
        XCTAssertEqual(h.records("side_talk_declined").last?.data["late"], .bool(false), "decided at the report, with words")
        XCTAssertEqual(h.creates.count, 1)
        XCTAssertFalse(h.conversation.addressingBook.isPending("item_G"), "never waits for words it has")
    }

    // MARK: r2 fix: a bare "Aster" heard late (review #4)

    /// "Aster." and the request 0.2-0.8 s later, split into two turns in the order S1023 backend-design §9.1 logged from
    /// a real session: the request's speech cuts the name's reply before a sound, and the name's words land after
    /// the request started. `modelDeclinedTheName`: the model declined the name itself before its words landed.
    private func bareNameThenRequest(_ h: R2Harness, modelDeclinedTheName: Bool = false) async {
        h.server(.speechStarted(itemId: "item_A", audioStartMs: nil))
        h.server(.speechStopped(itemId: "item_A", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_A"))
        if modelDeclinedTheName {
            h.declined(response: "resp_A")
            try? await Task.sleep(nanoseconds: 100_000_000)
            h.server(.speechStarted(itemId: "item_B", audioStartMs: nil))
        } else {
            h.server(.speechStarted(itemId: "item_B", audioStartMs: nil))
            h.server(.responseDone(responseId: "resp_A", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        }
    }

    private func requestDeclined(_ h: R2Harness) async {
        h.server(.speechStopped(itemId: "item_B", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_B"))
        h.server(.inputTranscriptCompleted(itemId: "item_B", transcript: "how far is the station"))
        h.declined(response: "resp_B")
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    /// Review #4: the name's words landed after the request started, so the late-transcript branch dropped them before
    /// any parse: the "after a bare name" rescue never armed, and a declined request got silence. The name counts now,
    /// with its own start, and nothing else happens for it (no ack, no cancel, no hold: the request is under way).
    func testABareNameHeardAfterTheRequestStartedStillProtectsIt() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        await bareNameThenRequest(h)
        h.server(.inputTranscriptCompleted(itemId: "item_A", transcript: "Aster."))
        XCTAssertEqual(h.records("bare_name_late").last?.data["item"]?.stringValue, "item_A")
        await requestDeclined(h)
        XCTAssertEqual(h.records("side_talk_declined").last?.data["after_bare_name"], .bool(true))
        XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, "after_bare_name")
        XCTAssertEqual(h.creates.count, 1, "answered once")
        XCTAssertTrue(h.cancels.isEmpty, "nothing cancelled: the reply in flight is the request's")
        XCTAssertEqual(h.earcons.acks, 0, "no ack once the request started")
        XCTAssertTrue(h.records("bare_name_hold").isEmpty, "no hold")
    }

    /// Review #4, the rarer order: the name's words land only after the request's decline was decided (a slow first
    /// transcript). The decline is decided once more then, and the request is answered once; also when the model had
    /// declined the name itself.
    func testABareNameHeardAfterTheRequestsDeclineStillGetsItAnswered() async {
        for declinedName in [false, true] {
            let h = R2Harness()
            await h.start()
            await bareNameThenRequest(h, modelDeclinedTheName: declinedName)
            await requestDeclined(h)
            let first = h.records("side_talk_declined").last
            XCTAssertEqual(first?.data["after_bare_name"], .bool(false), "\(declinedName)")
            XCTAssertTrue(h.records("side_talk_override").isEmpty, "\(declinedName)")
            h.server(.inputTranscriptCompleted(itemId: "item_A", transcript: "Aster."))
            let recheck = h.records("side_talk_recheck").last
            XCTAssertEqual(recheck?.data["trigger"]?.stringValue, "bare_name", "\(declinedName)")
            XCTAssertEqual(recheck?.data["item"]?.stringValue, "item_B", "\(declinedName)")
            let override = h.records("side_talk_override").last
            XCTAssertEqual(override?.data["why"]?.stringValue, "after_bare_name", "\(declinedName)")
            XCTAssertEqual(override?.data["recheck"]?.stringValue, "bare_name", "\(declinedName)")
            XCTAssertEqual(h.creates.count, 1, "\(declinedName): answered once")
            XCTAssertEqual(h.earcons.acks, 0, "\(declinedName): no ack for a name heard late")
            XCTAssertTrue(h.cancels.isEmpty, "\(declinedName)")
            // A second copy of the name's words changes nothing.
            h.server(.inputTranscriptCompleted(itemId: "item_A", transcript: "Aster."))
            XCTAssertEqual(h.records("side_talk_override").count, 1, "\(declinedName): once")
            XCTAssertEqual(h.creates.count, 1, "\(declinedName)")
            h.cleanUp()
        }
    }

    // MARK: r2 fix: a decline decided once more never answers a memory act (review #6, #16, #4)

    /// "Off the record" and "forget everything" are the phone's own acts (point 14), not requests for the model. A decline
    /// decided once more (its words after the 2 s wait, or a bare name heard late) never answers them after all: the
    /// answer used to return before the act, so a late "Aster, off the record." got a spoken reply and the conversation
    /// stayed on the record.
    func testADeclineDecidedOnceMoreNeverAnswersAMemoryAct() async {
        let late = await declinedWithoutWords()
        defer { late.cleanUp() }
        late.tools.memoryPath = .vault
        await waitOutTheDeclineWait()
        late.server(.inputTranscriptCompleted(itemId: "item_L", transcript: "Aster, off the record."))
        XCTAssertTrue(late.conversation.offRecord, "the phone's act ran")
        XCTAssertEqual(late.records("side_talk_recheck").last?.data["command"], .bool(true), "the phone's act")
        XCTAssertEqual(late.records("side_talk_recheck").last?.data["override"], .null)
        XCTAssertTrue(late.records("side_talk_override").isEmpty)
        XCTAssertTrue(late.creates.isEmpty, "nothing is said")
        let name = R2Harness()
        await name.start()
        defer { name.cleanUp() }
        await bareNameThenRequest(name)
        name.server(.speechStopped(itemId: "item_B", audioEndMs: nil))
        name.server(.responseCreated(responseId: "resp_B"))
        name.server(.inputTranscriptCompleted(itemId: "item_B", transcript: "forget everything"))
        name.declined(response: "resp_B")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(name.records("side_talk_override").isEmpty, "no name, no Talk, no bare name heard yet: it stands")
        name.server(.inputTranscriptCompleted(itemId: "item_A", transcript: "Aster."))
        let recheck = name.records("side_talk_recheck").last
        XCTAssertEqual(recheck?.data["trigger"]?.stringValue, "bare_name")
        XCTAssertEqual(recheck?.data["command"], .bool(true))
        XCTAssertEqual(recheck?.data["after_bare_name"], .bool(true))
        XCTAssertTrue(name.records("side_talk_override").isEmpty)
        XCTAssertTrue(name.creates.isEmpty, "nothing is said")
    }

    // MARK: r2 fix: "Aster, off the record" takes effect whenever it is said to Aster (review #18)

    /// The founder's build: the vault path, History and the s1023 journal wired as the app wires them
    /// (AppModel+Journal), Aster's last words long ago (no follow-up or Talk window), and one answered exchange kept.
    private func onTheRecord(_ h: R2Harness) async -> (history: HistoryStore, journal: ConversationJournal, dir: URL) {
        await startOutsideTheWindows(h)
        h.tools.memoryPath = .vault
        let dir = h.dir.appendingPathComponent("conversations", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let journal = ConversationJournal(directory: dir)
        journal.enabled = true
        journal.offRecordNow = { [weak conversation = h.conversation] in conversation?.offRecord ?? false }
        journal.memoryOnVault = { [weak conversation = h.conversation] in conversation?.memoryOnVault ?? false }
        let history = HistoryStore(directory: h.dir.appendingPathComponent("history"), retention: .all)
        history.journal = journal
        h.conversation.history = history
        history.begin()
        h.wearerTurn(item: "item_0", response: "resp_0", transcript: "Aster, how far is the station from here?")
        h.server(.outputTranscriptDelta(responseId: "resp_0", delta: "About a mile from here."))
        h.server(.outputTranscriptDone(responseId: "resp_0", transcript: "About a mile from here."))
        h.server(.responseDone(responseId: "resp_0", status: "completed", functionCalls: []))
        XCTAssertEqual(history.current?.lines.count, 2, "the exchange is kept")
        return (history, journal, dir)
    }

    /// Conversation `id`'s journal file: its record types and its text.
    private func journalFile(_ dir: URL, _ id: UUID) -> (types: [String], text: String) {
        let url = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .first { JournalFileName.parse($0.lastPathComponent) != nil
                && $0.lastPathComponent.hasSuffix(JournalFileName.id8(id) + ".jsonl") }
        guard let url, let data = try? Data(contentsOf: url) else { return ([], "") }
        let types = data.split(separator: 0x0A).compactMap { JSONValue.decode(Data($0))?.objectValue?["t"]?.stringValue }
        return (types, String(decoding: data, as: UTF8.self))
    }

    /// Review #18: "Aster, off the record." with Aster's last words long ago (no window), its words in before the reply
    /// starts (most turns: the input transcript lands before the first output delta). The act waited for the turn to look
    /// addressed, which only the reply makes it, so it never ran: Aster said "Okay", no "Off record" note, and the
    /// conversation stayed in History and the journal. It runs at its words now (the name counts, as for the profile
    /// name), whatever the model does next; a decline of it is never answered after all (the act is the phone's).
    func testAsterOffTheRecordTakesEffectAtItsWordsOutsideAnyWindow() async throws {
        let answered = R2Harness()
        defer { answered.cleanUp() }
        let (history, journal, dir) = await onTheRecord(answered)
        let id = try XCTUnwrap(history.currentId)
        answered.wearerTurn(item: "item_X", response: "resp_X", transcript: "Aster, off the record.")
        XCTAssertTrue(answered.conversation.offRecord, "at its words, before any reply")
        answered.server(.outputTranscriptDelta(responseId: "resp_X", delta: "Okay, off the record."))
        answered.server(.outputTranscriptDone(responseId: "resp_X", transcript: "Okay, off the record."))
        answered.server(.responseDone(responseId: "resp_X", status: "completed", functionCalls: []))
        XCTAssertEqual(history.current?.lines.count, 0, "History holds nothing of this conversation")
        history.end()
        journal.store.drain()
        XCTAssertEqual(journalFile(dir, id).types, ["header", "off_record", "end"])
        XCTAssertFalse(journalFile(dir, id).text.contains("station"), "nor does the journal")
        // The model declines it: the phone's act stands, and it is never answered after all.
        let declined = R2Harness()
        defer { declined.cleanUp() }
        _ = await onTheRecord(declined)
        declined.wearerTurn(item: "item_X", response: "resp_X", transcript: "Aster, off the record.")
        declined.declined(response: "resp_X")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(declined.conversation.offRecord)
        XCTAssertEqual(declined.records("side_talk_declined").last?.data["command"], .bool(true), "the phone's act")
        XCTAssertTrue(declined.records("side_talk_override").isEmpty)
        XCTAssertTrue(declined.creates.isEmpty, "nothing is said")
    }

    /// Review #18, r2's own path: the model declined "Aster, off the record." before its words were in (a decline often
    /// comes first). The words decided the decline first, as a named request answered after all, and returned before the
    /// act: Aster said "Okay, off the record" and the conversation stayed on the record. The act runs first now, and the
    /// decline stands (the act is the phone's, as a voice command): nothing is said.
    func testADeclinedAsterOffTheRecordWhoseWordsLandLateStillTakesEffect() async {
        let h = R2Harness()
        defer { h.cleanUp() }
        let (history, _, _) = await onTheRecord(h)
        h.wearerTurn(item: "item_X", response: "resp_X", transcript: nil)
        h.declined(response: "resp_X")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(h.conversation.addressingBook.isPending("item_X"), "the decline waits for its words")
        h.server(.inputTranscriptCompleted(itemId: "item_X", transcript: "Aster, off the record."))
        XCTAssertTrue(h.conversation.offRecord)
        XCTAssertEqual(history.current?.lines.count, 0, "History holds nothing of this conversation")
        XCTAssertEqual(h.records("side_talk_declined").last?.data["command"], .bool(true), "the phone's act")
        XCTAssertTrue(h.records("side_talk_override").isEmpty)
        XCTAssertTrue(h.creates.isEmpty, "nothing is said")
    }

    /// Review #18: "Aster." and, after its ack, "off the record." as its own turn (r2's bare name: the turn that follows
    /// it is for Aster). Outside any window the act never ran when the words came first, and a decline of it was answered
    /// after all (after_bare_name) before the act. It runs either way now, and nothing is said for a decline.
    func testOffTheRecordRightAfterABareNameTakesEffect() async {
        for declined in [false, true] {
            let h = R2Harness()
            _ = await onTheRecord(h)
            h.wearerTurn(item: "item_1", response: "resp_1", transcript: "Aster.")
            h.server(.responseDone(responseId: "resp_1", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
            h.wearerTurn(item: "item_2", response: "resp_2", transcript: declined ? nil : "off the record.")
            if declined {
                h.declined(response: "resp_2")
                try? await Task.sleep(nanoseconds: 100_000_000)
                h.server(.inputTranscriptCompleted(itemId: "item_2", transcript: "off the record."))
                XCTAssertTrue(h.records("side_talk_override").isEmpty, "never answered after all")
                XCTAssertTrue(h.creates.isEmpty, "nothing is said")
            }
            XCTAssertTrue(h.conversation.offRecord, "declined: \(declined)")
            h.cleanUp()
        }
    }

    /// Review #18: he goes on at once after "Aster, off the record." (the very moment it matters): his next turn starts
    /// before its words land and cuts its reply before a sound. The late words of an earlier turn were only ever kept for
    /// History, never acted on, so what he said next stayed on the record. The act runs for them now.
    func testAsterOffTheRecordWhoseWordsLandAfterHisNextTurnStartedStillTakesEffect() async {
        let h = R2Harness()
        defer { h.cleanUp() }
        let (history, _, _) = await onTheRecord(h)
        h.server(.speechStarted(itemId: "item_X", audioStartMs: nil))
        h.server(.speechStopped(itemId: "item_X", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_X"))
        h.server(.speechStarted(itemId: "item_Y", audioStartMs: nil))
        h.server(.responseDone(responseId: "resp_X", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        h.server(.inputTranscriptCompleted(itemId: "item_X", transcript: "Aster, off the record."))
        XCTAssertTrue(h.conversation.offRecord)
        h.server(.speechStopped(itemId: "item_Y", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_Y"))
        h.server(.inputTranscriptCompleted(itemId: "item_Y", transcript: "Aster, the numbers for the deal are not final."))
        h.server(.outputTranscriptDelta(responseId: "resp_Y", delta: "Understood."))
        h.server(.outputTranscriptDone(responseId: "resp_Y", transcript: "Understood."))
        h.server(.responseDone(responseId: "resp_Y", status: "completed", functionCalls: []))
        XCTAssertEqual(history.current?.lines.count, 0, "what he said next is not kept")
    }

    // MARK: r2 fix: declined side talk never takes the conversation off the record (review #19)

    /// Review #19: a colleague says "This is off the record." as its own turn (or the wearer says it to the colleague),
    /// with no window open, and the model rightly declines it as side talk. Words that landed after the decline ran the
    /// act as if addressed (r2 hard-coded it): History deleted the conversation, one-way, the journal kept only its header
    /// and memory tools refused for the rest of it, without him asking Aster. The act runs only for words said to Aster
    /// now, from the turn's own facts, whenever they land; the decline stands and nothing is said.
    func testDeclinedSideTalkOffTheRecordLeavesTheConversationOnTheRecord() async throws {
        // Its words land while the decline waits for them, after the 2 s wait decided it without them, after the next
        // turn started, or before the decline (the first decision has them).
        let pending = R2Harness(), afterWait = R2Harness(), newer = R2Harness(), first = R2Harness()
        let all = [(pending, "pending"), (afterWait, "after_wait"), (newer, "newer_turn"), (first, "first")]
        defer { for (h, _) in all { h.cleanUp() } }
        var kept: [(history: HistoryStore, journal: ConversationJournal, dir: URL, id: UUID)] = []
        for (h, _) in all {
            let (history, journal, dir) = await onTheRecord(h)
            kept.append((history, journal, dir, try XCTUnwrap(history.currentId)))
        }
        let words = "This is off the record."
        first.wearerTurn(item: "item_S", response: "resp_S", transcript: words)
        for h in [pending, afterWait, newer] { h.wearerTurn(item: "item_S", response: "resp_S", transcript: nil) }
        for (h, _) in all { h.declined(response: "resp_S") }
        try? await Task.sleep(nanoseconds: 100_000_000)
        pending.server(.inputTranscriptCompleted(itemId: "item_S", transcript: words))
        newer.server(.speechStarted(itemId: "item_next", audioStartMs: nil))
        newer.server(.inputTranscriptCompleted(itemId: "item_S", transcript: words))
        await waitOutTheDeclineWait()
        afterWait.server(.inputTranscriptCompleted(itemId: "item_S", transcript: words))
        for ((h, name), k) in zip(all, kept) {
            XCTAssertFalse(h.conversation.offRecord, "\(name): the conversation stays on the record")
            XCTAssertEqual(k.history.current?.lines.count, 2, "\(name): History keeps it")
            XCTAssertTrue(h.records("side_talk_override").isEmpty, name)
            XCTAssertTrue(h.creates.isEmpty, "\(name): nothing is said")
            k.history.end()
            k.journal.store.drain()
            let file = journalFile(k.dir, k.id)
            XCTAssertFalse(file.types.contains("off_record"), name)
            XCTAssertTrue(file.text.contains("station"), "\(name): the journal keeps the conversation")
            XCTAssertTrue(file.text.contains(words), "\(name): the side talk too, as side talk")
        }
        for (h, name) in all.dropLast() {
            let ignored = h.records("side_talk_command_ignored").last
            XCTAssertEqual(ignored?.data["command"]?.stringValue, "memory_act", name)
            XCTAssertEqual(ignored?.data["addressed"], .bool(false), name)
            XCTAssertTrue(h.records("side_talk_command").isEmpty, name)
        }
    }

    /// Review #19's rule keeps what was said to Aster: a declined "Off the record." whose turn the phone's own rules
    /// address (the follow-up window after Aster spoke, a deliberate Talk window) still takes effect, as it does when its
    /// words come first.
    func testADeclinedOffTheRecordInTheFollowUpOrATalkWindowStillTakesEffect() async {
        for talk in [false, true] {
            let h = await declinedWithoutWords(talkWindow: talk)
            h.tools.memoryPath = .vault
            try? await Task.sleep(nanoseconds: 100_000_000)
            h.server(.inputTranscriptCompleted(itemId: "item_L", transcript: "Off the record."))
            XCTAssertTrue(h.conversation.offRecord, "talk: \(talk)")
            XCTAssertEqual(h.records("side_talk_command").last?.data["addressed"], .bool(true), "talk: \(talk)")
            XCTAssertTrue(h.records("side_talk_override").isEmpty, "talk: \(talk)")
            XCTAssertTrue(h.creates.isEmpty, "talk: \(talk): nothing is said")
            h.cleanUp()
        }
    }

    // MARK: r2 fix: "Aster?" after a request that got no answer (review #2)

    /// Aster last spoke long ago: no follow-up or Talk window, so the phone's own rules do not know whom a turn is for.
    private func startOutsideTheWindows(_ h: R2Harness) async {
        await h.start()
        h.conversation.addressing.reset()
    }

    /// A turn the model declined, then "Aster?" (the phone cuts the model's reply to the name before a sound).
    private func declinedThenName(_ h: R2Harness, said: String) async {
        h.wearerTurn(item: "item_R", response: "resp_R", transcript: said)
        h.declined(response: "resp_R")
        try? await Task.sleep(nanoseconds: 100_000_000)
        h.wearerTurn(item: "item_N", response: "resp_N", transcript: "Aster?")
        h.server(.responseDone(responseId: "resp_N", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
    }

    private func waitOutTheRescueWait() async {
        try? await Task.sleep(nanoseconds: UInt64((AddressingRules.bareNameRescueWait + 0.4) * 1_000_000_000))
    }

    /// Review #2 (a): the model declined an unnamed request; the wearer, getting nothing, says "Aster?". The phone cut the
    /// model's reply to the name and held its creates, so a beep was all he got and he had to ask again. When nothing
    /// follows the name, the request before it goes back to the model now (answer it if it asked you something): one
    /// note, one plain create, its line kept for History once the answer starts.
    func testAsterAfterADeclinedRequestAnswersThatRequest() async {
        let h = R2Harness()
        await startOutsideTheWindows(h)
        defer { h.cleanUp() }
        let history = HistoryStore(directory: h.dir.appendingPathComponent("history"))
        h.conversation.history = history
        history.begin()
        let request = "how far is the station from here"
        h.wearerTurn(item: "item_R", response: "resp_R", transcript: request)
        h.declined(response: "resp_R")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(h.records("side_talk_override").isEmpty, "the decline stands: no name, no Talk window")
        h.wearerTurn(item: "item_N", response: "resp_N", transcript: "Aster?")
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_N")], "the reply to the name is cut before a sound")
        XCTAssertEqual(h.earcons.acks, 1, "the name's one ack")
        h.server(.responseDone(responseId: "resp_N", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        XCTAssertTrue(h.creates.isEmpty, "not yet: the request that usually follows a name may still come")
        await waitOutTheRescueWait()
        let override = h.records("side_talk_override").last
        XCTAssertEqual(override?.data["why"]?.stringValue, "followed_by_bare_name")
        XCTAssertEqual(override?.data["item"]?.stringValue, "item_R", "the request before the name")
        let note = h.sent.firstIndex(of: .userText(AddressingRules.bareNameRescueNote))
        let create = h.sent.firstIndex(of: .responseCreate(instructions: nil))
        XCTAssertNotNil(note)
        XCTAssertNotNil(create)
        if let note, let create { XCTAssertLessThan(note, create, "the note, then the create") }
        XCTAssertEqual(h.creates.count, 1, "exactly one answer, never the ack alone")
        XCTAssertFalse(h.sent.contains(.userText(AddressingRules.overrideNote)), "not the note about the last words")
        XCTAssertFalse(h.conversation.sideTalkItemIds.contains("item_R"), "no longer side talk")
        XCTAssertEqual(h.tools.origins.owed.last?.origin, .wearerText, "the wearer's own request, answered")
        XCTAssertEqual(h.records("bare_name_hold").last?.data["phase"]?.stringValue, "off", "the hold ends for the answer")
        // The answer starts: the request's line reaches History, never the bare name.
        h.server(.responseCreated(responseId: "resp_X"))
        h.server(.outputTranscriptDelta(responseId: "resp_X", delta: "About a mile, fifteen minutes on foot. "))
        XCTAssertEqual(history.current?.lines.filter { $0.speaker == .you }.map(\.text), [request])
        XCTAssertEqual(h.earcons.acks, 1, "never a second ack")
        XCTAssertEqual(h.records("side_talk_override").count, 1, "once")
    }

    /// Review #2 (b): "Aster?" a second after the request: the name's own speech cut the request's reply before any sound,
    /// text or call (turn_detected), so the request was neither declined nor answered, and nothing ever answered it.
    /// S1034 (27 Oct finding 6): the name now starts a real second after the request (past `nameEndsRequestGap`); a name
    /// inside that gap ends the request instead (`testANameRightAfterARequestIsAnsweredAsThatRequest`).
    func testAsterThatCutARequestsReplyBeforeASoundAnswersThatRequest() async {
        let h = R2Harness()
        await startOutsideTheWindows(h)
        defer { h.cleanUp() }
        h.server(.speechStarted(itemId: "item_R", audioStartMs: nil))
        h.server(.speechStopped(itemId: "item_R", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_R"))
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        h.server(.speechStarted(itemId: "item_N", audioStartMs: nil))
        h.server(.responseDone(responseId: "resp_R", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        let request = "Search for cheap flights to Lisbon in March."
        h.server(.inputTranscriptCompleted(itemId: "item_R", transcript: request))
        h.server(.speechStopped(itemId: "item_N", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_N"))
        h.server(.inputTranscriptCompleted(itemId: "item_N", transcript: "Aster?"))
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_N")], "the reply to the name is cut before a sound")
        h.server(.responseDone(responseId: "resp_N", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        await waitOutTheRescueWait()
        let override = h.records("side_talk_override").last
        XCTAssertEqual(override?.data["why"]?.stringValue, "followed_by_bare_name")
        XCTAssertEqual(override?.data["item"]?.stringValue, "item_R")
        XCTAssertTrue(h.sent.contains(.userText(AddressingRules.bareNameRescueNote)))
        XCTAssertEqual(h.creates.count, 1, "answered once")
        XCTAssertEqual(h.conversation.pendingWearerLine, request, "its line reaches History once the answer starts")
    }

    /// S1034 (27 Oct finding 6, 13:19:26): a request, then "Aster." 0.4 s later (inside a VAD split gap): the name's own
    /// speech cut the request's reply before a sound, and the server's reply to the name sees both items. The name ends
    /// that request: its reply is never cancelled as a bare name, no rescue wait runs, and the phone adds no create.
    func testANameRightAfterARequestIsAnsweredAsThatRequest() async {
        let h = R2Harness()
        await startOutsideTheWindows(h)
        defer { h.cleanUp() }
        h.server(.speechStarted(itemId: "item_R", audioStartMs: nil))
        h.server(.speechStopped(itemId: "item_R", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_R"))
        try? await Task.sleep(nanoseconds: 400_000_000)
        h.server(.speechStarted(itemId: "item_N", audioStartMs: nil))
        h.server(.responseDone(responseId: "resp_R", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        h.server(.inputTranscriptCompleted(itemId: "item_R", transcript: "What time does the pharmacy on Mill Road close"))
        h.server(.speechStopped(itemId: "item_N", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_N"))
        h.server(.inputTranscriptCompleted(itemId: "item_N", transcript: "Aster."))
        XCTAssertTrue(h.cancels.isEmpty, "the reply to the name answers the request")
        XCTAssertEqual(h.records("bare_name_quiet").count, 0)
        XCTAssertEqual(h.records("bare_name_ends_request").last?.data["item"]?.stringValue, "item_R")
        XCTAssertEqual(h.earcons.acks, 0, "no call-for-attention ack ahead of the answer")
        await waitOutTheRescueWait()
        XCTAssertTrue(h.records("bare_name_rescue").isEmpty, "no 1.5 s rescue wait")
        XCTAssertTrue(h.records("side_talk_override").isEmpty)
        XCTAssertTrue(h.creates.isEmpty, "a single answer: the server's own reply")
        XCTAssertFalse(h.sent.contains(.userText(AddressingRules.bareNameRescueNote)))
        XCTAssertEqual(h.records("bare_name_hold").count, 0, "the phone's creates are not held")
    }

    /// Strict mode answers the name only: the same request and name stay a plain call for attention there. (A name a
    /// full second after the request, past the split gap, is pinned by `testAsterThatCutARequestsReplyBeforeASound...`.)
    func testANameRightAfterARequestInStrictModeStaysACallForAttention() async {
        let strict = R2Harness()
        strict.conversation.experience.strictMode = true
        await startOutsideTheWindows(strict)
        defer { strict.cleanUp() }
        strict.server(.speechStarted(itemId: "item_R", audioStartMs: nil))
        strict.server(.speechStopped(itemId: "item_R", audioEndMs: nil))
        strict.server(.responseCreated(responseId: "resp_R"))
        try? await Task.sleep(nanoseconds: 400_000_000)
        strict.server(.speechStarted(itemId: "item_N", audioStartMs: nil))
        strict.server(.responseDone(responseId: "resp_R", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        strict.server(.inputTranscriptCompleted(itemId: "item_R", transcript: "What time does the pharmacy on Mill Road close"))
        strict.server(.speechStopped(itemId: "item_N", audioEndMs: nil))
        strict.server(.responseCreated(responseId: "resp_N"))
        strict.server(.inputTranscriptCompleted(itemId: "item_N", transcript: "Aster."))
        XCTAssertEqual(strict.cancels, [.responseCancel(responseId: "resp_N")], "strict: the name only")
        XCTAssertTrue(strict.records("bare_name_ends_request").isEmpty)
    }

    /// S1034 fix-up: the 27 Oct order (a request, then "Aster." 0.4 s later, the reply to the name kept) up to that kept
    /// reply's creation and the name's words. Returns the request's words.
    @discardableResult
    private func requestThenNameInsideTheSplitGap(_ h: R2Harness) async -> String {
        let request = "What time does the pharmacy on Mill Road close"
        h.server(.speechStarted(itemId: "item_R", audioStartMs: nil))
        h.server(.speechStopped(itemId: "item_R", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_R"))
        try? await Task.sleep(nanoseconds: 400_000_000)
        h.server(.speechStarted(itemId: "item_N", audioStartMs: nil))
        h.server(.responseDone(responseId: "resp_R", status: "cancelled", functionCalls: [], reason: "turn_detected"))
        h.server(.inputTranscriptCompleted(itemId: "item_R", transcript: request))
        h.server(.speechStopped(itemId: "item_N", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_N"))
        h.server(.inputTranscriptCompleted(itemId: "item_N", transcript: "Aster."))
        return request
    }

    /// S1034 fix-up (skeptic P1): the kept reply to the name turns out to be a silent wait_for_user decline. The request
    /// before the name is not dropped: nothing answered it, so the old rescue answers it (one note, one create).
    func testANameThatEndsARequestWhoseReplyDeclinesStillAnswersTheRequest() async {
        let h = R2Harness()
        await startOutsideTheWindows(h)
        defer { h.cleanUp() }
        await requestThenNameInsideTheSplitGap(h)
        XCTAssertEqual(h.records("bare_name_ends_request").count, 1)
        XCTAssertTrue(h.cancels.isEmpty, "the reply to the name is kept")
        h.declined(response: "resp_N")
        await waitOutTheRescueWait()
        let override = h.records("side_talk_override").last
        XCTAssertEqual(override?.data["why"]?.stringValue, "followed_by_bare_name")
        XCTAssertEqual(override?.data["item"]?.stringValue, "item_R", "the request before the name")
        XCTAssertEqual(h.creates.count, 1, "exactly one answer")
        XCTAssertTrue(h.sent.contains(.userText(AddressingRules.bareNameRescueNote)))
    }

    /// S1035 (re-check of S1034's 49e8175): the wearer gives Stop (a pinch, the band, the phone's Stop) while the kept
    /// reply to the name is still thinking (before any sound). Its response.done is cancelled / client_cancelled, which
    /// answered nothing, but the wearer asked for nothing more: the request is never rescued 1.5 s later (no wait, no
    /// note, no create, no override). The wait_for_user decline of that reply still rescues
    /// (`testANameThatEndsARequestWhoseReplyDeclinesStillAnswersTheRequest`).
    func testStopOnTheKeptReplyToANameThatEndsARequestNeverAnswersItLater() async {
        for source in [ActionSource.lens, .band, .phone] {
            let h = R2Harness()
            await startOutsideTheWindows(h)
            await requestThenNameInsideTheSplitGap(h)
            XCTAssertEqual(h.records("bare_name_ends_request").count, 1, "\(source)")
            XCTAssertTrue(h.cancels.isEmpty, "\(source): the reply to the name is kept")
            if source == .phone {
                h.conversation.wearerStop(source: .phone)   // AppModel.stopFromPhone's step
            } else {
                h.conversation.handle(lensAction: .stop, frameId: "state:thinking", source: source)
            }
            XCTAssertEqual(h.cancels, [.responseCancel(responseId: nil)], "\(source): Stop cancels the kept reply")
            h.server(.responseDone(responseId: "resp_N", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
            await waitOutTheRescueWait()
            XCTAssertTrue(h.records("bare_name_rescue").isEmpty, "\(source): no rescue wait after a Stop")
            XCTAssertTrue(h.records("side_talk_override").isEmpty, "\(source): never answered after all")
            XCTAssertTrue(h.creates.isEmpty, "\(source): nothing is said after Stop")
            XCTAssertFalse(h.sent.contains(.userText(AddressingRules.bareNameRescueNote)), "\(source)")
            XCTAssertTrue(h.records("bare_name_ends_request_unanswered").isEmpty, "\(source)")
            h.cleanUp()
        }
    }

    private static func route(output type: String) -> RouteSnapshot {
        let input = type == "Receiver" ? "MicrophoneBuiltIn" : "BluetoothHFP"
        return RouteSnapshot(monoNs: ProbeClock.monoNs(), category: "AVAudioSessionCategoryPlayAndRecord",
                             mode: "AVAudioSessionModeVoiceChat",
                             inputs: [PortSnapshot(portType: input, portName: "in", uid: "in")],
                             outputs: [PortSnapshot(portType: type, portName: "out", uid: "out")],
                             sampleRate: 16_000, ioBufferDuration: 0.02, inputNumberOfChannels: 1, outputNumberOfChannels: 1)
    }

    /// S1035 fix-up (skeptic): only the wearer's Stop settles the request a trailing name ended. When the phone itself cuts
    /// the kept reply to the name before a sound (the output flipped to the phone's receiver, GlassesOnly's quiet cut) and
    /// the glasses' audio is back inside the wait, its cancelled done still goes to the rescue: the request is answered
    /// once (the wearer never stopped it). Synthetic route snapshots; nothing here is hardware-verified.
    func testAPhoneSideCutOfTheKeptReplyToANameThatEndsARequestStillAnswersIt() async {
        for stopBefore in [false, true] {   // a Stop given before the request is not a Stop of it
            let label = "stop before the request: \(stopBefore)"
            let h = R2Harness()
            await startOutsideTheWindows(h)
            if stopBefore {
                h.conversation.handle(lensAction: .stop, frameId: "state:listening", source: .lens)
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            let cancelsBefore = h.cancels.count
            await requestThenNameInsideTheSplitGap(h)
            XCTAssertEqual(h.records("bare_name_ends_request").count, 1, label)
            h.conversation.addOns.liveOutputTypes = { ["Receiver"] }
            h.conversation.handle(audioEvent: .routeChanged(reason: "oldDeviceUnavailable",
                                                            snapshot: Self.route(output: "Receiver")))
            XCTAssertEqual(Array(h.cancels.dropFirst(cancelsBefore)), [.responseCancel(responseId: "resp_N")],
                           "\(label): the phone cuts the kept reply quietly")
            h.server(.responseDone(responseId: "resp_N", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
            h.conversation.addOns.liveOutputTypes = { ["BluetoothHFP"] }
            h.conversation.handle(audioEvent: .routeChanged(reason: "newDeviceAvailable",
                                                            snapshot: Self.route(output: "BluetoothHFP")))
            await waitOutTheRescueWait()
            XCTAssertTrue(h.records("bare_name_ends_request_cancelled").isEmpty, "\(label): not the wearer's Stop")
            XCTAssertEqual(h.records("bare_name_ends_request_unanswered").count, 1, label)
            XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, "followed_by_bare_name", label)
            XCTAssertEqual(h.creates.count, 1, "\(label): answered once")
            XCTAssertTrue(h.sent.contains(.userText(AddressingRules.bareNameRescueNote)), label)
            h.cleanUp()
        }
    }

    /// S1035: a Stop (a pinch, the band, the phone's Stop) inside the rescue's 1.5 s wait cancels the pending rescue:
    /// after the classic "Aster?" (the phone cut the reply to the name) and after a name that ended a request whose kept
    /// reply declined. Logged `bare_name_rescue {phase: skipped, skipped: stopped}`; nothing is said.
    func testStopDuringTheRescueWaitCancelsTheRescue() async {
        for path in ["cut_bare_name", "name_ends_request_declined"] {
            for source in [ActionSource.lens, .phone] {
                let label = "\(path)/\(source)"
                let h = R2Harness()
                await startOutsideTheWindows(h)
                if path == "cut_bare_name" {
                    h.wearerTurn(item: "item_R", response: "resp_R", transcript: "how far is the station from here")
                    h.declined(response: "resp_R")
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    h.wearerTurn(item: "item_N", response: "resp_N", transcript: "Aster?")
                    h.server(.responseDone(responseId: "resp_N", status: "cancelled", functionCalls: [],
                                           reason: "client_cancelled"))
                } else {
                    await requestThenNameInsideTheSplitGap(h)
                    h.declined(response: "resp_N")
                }
                XCTAssertEqual(h.records("bare_name_rescue").last?.data["phase"]?.stringValue, "wait", label)
                try? await Task.sleep(nanoseconds: 300_000_000)
                if source == .phone {
                    h.conversation.wearerStop(source: .phone)
                } else {
                    h.conversation.handle(lensAction: .stop, frameId: "state:listening", source: source)
                }
                await waitOutTheRescueWait()
                XCTAssertEqual(h.records("bare_name_rescue").last?.data["phase"]?.stringValue, "skipped", label)
                XCTAssertEqual(h.records("bare_name_rescue").last?.data["skipped"]?.stringValue, "stopped", label)
                XCTAssertTrue(h.records("side_talk_override").isEmpty, "\(label): never answered after the Stop")
                XCTAssertTrue(h.creates.isEmpty, "\(label): nothing is said after Stop")
                XCTAssertFalse(h.sent.contains(.userText(AddressingRules.bareNameRescueNote)), label)
                h.cleanUp()
            }
        }
    }

    /// S1035: only a Stop since the name started cancels the rescue: a Stop given earlier (before the request) leaves
    /// "Aster?" after a declined request answered as before.
    func testAStopBeforeTheNameLeavesTheRescueAlone() async {
        let h = R2Harness()
        await startOutsideTheWindows(h)
        defer { h.cleanUp() }
        h.conversation.handle(lensAction: .stop, frameId: "state:listening", source: .lens)
        try? await Task.sleep(nanoseconds: 50_000_000)
        h.wearerTurn(item: "item_R", response: "resp_R", transcript: "how far is the station from here")
        h.declined(response: "resp_R")
        try? await Task.sleep(nanoseconds: 100_000_000)
        h.wearerTurn(item: "item_N", response: "resp_N", transcript: "Aster?")
        h.server(.responseDone(responseId: "resp_N", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        await waitOutTheRescueWait()
        XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, "followed_by_bare_name")
        XCTAssertEqual(h.creates.count, 1, "answered once")
    }

    /// S1034 fix-up (skeptic P2): a name that ends a request still counts as a bare name for the turn after it
    /// (`afterBareName`): an unnamed follow-up the model declines is answered after all, as after any bare "Aster".
    func testANameThatEndsARequestStillProtectsTheTurnAfterIt() async {
        let h = R2Harness()
        await startOutsideTheWindows(h)
        defer { h.cleanUp() }
        await requestThenNameInsideTheSplitGap(h)
        h.server(.outputTranscriptDelta(responseId: "resp_N", delta: "Yes?"))
        h.server(.responseDone(responseId: "resp_N", status: "completed", functionCalls: []))
        h.wearerTurn(item: "item_F", response: "resp_F", transcript: "how far is the station")
        h.declined(response: "resp_F")
        try? await Task.sleep(nanoseconds: 100_000_000)
        let override = h.records("side_talk_override").last
        XCTAssertEqual(override?.data["why"]?.stringValue, "after_bare_name")
        XCTAssertEqual(override?.data["item"]?.stringValue, "item_F")
        await waitOutTheRescueWait()
        XCTAssertEqual(h.records("side_talk_override").count, 1, "the request the reply answered is never answered again")
    }

    /// S1034 fix-up (skeptic P3): the request a name ended reaches History once the kept reply starts, as the rescue's
    /// answer had it (the request's words, never the bare name).
    func testANameThatEndsARequestKeepsTheRequestsLineForHistory() async {
        let h = R2Harness()
        await startOutsideTheWindows(h)
        defer { h.cleanUp() }
        let history = HistoryStore(directory: h.dir.appendingPathComponent("history"))
        h.conversation.history = history
        history.begin()
        let request = await requestThenNameInsideTheSplitGap(h)
        XCTAssertEqual(h.conversation.pendingWearerLine, request, "its line reaches History once the answer starts")
        h.server(.outputTranscriptDelta(responseId: "resp_N", delta: "It closes at seven tonight. "))
        XCTAssertEqual(history.current?.lines.filter { $0.speaker == .you }.map(\.text), [request])
    }

    /// Review #2's limits: "Aster?" points back only to a request that got no answer, only when nothing follows it, and
    /// only to words for Aster. Side talk before a name that the request follows, an answered request, a reply to the name
    /// that already made a sound, a mention of Aster, a request for quiet and strict mode stay a plain call for attention.
    func testAsterOtherwiseStaysAPlainCallForAttention() async {
        // Side talk, "Aster?", then the request follows within the wait: that request is the one.
        let follows = R2Harness()
        await startOutsideTheWindows(follows)
        await declinedThenName(follows, said: "see you at six then")
        follows.server(.speechStarted(itemId: "item_C", audioStartMs: nil))
        // An answered request, then "Aster?".
        let answered = R2Harness()
        await startOutsideTheWindows(answered)
        answered.wearerTurn(item: "item_R", response: "resp_R", transcript: "how far is the station from here")
        answered.server(.outputTranscriptDelta(responseId: "resp_R", delta: "About a mile. "))
        answered.server(.responseDone(responseId: "resp_R", status: "completed", functionCalls: []))
        answered.wearerTurn(item: "item_N", response: "resp_N", transcript: "Aster?")
        answered.server(.responseDone(responseId: "resp_N", status: "cancelled", functionCalls: [],
                                      reason: "client_cancelled"))
        // The model's reply to the name already made a sound: it stands (the block asks it to answer a request still
        // unanswered), and the phone adds nothing.
        let spoke = R2Harness()
        await startOutsideTheWindows(spoke)
        spoke.wearerTurn(item: "item_R", response: "resp_R", transcript: "how far is the station from here")
        spoke.declined(response: "resp_R")
        try? await Task.sleep(nanoseconds: 100_000_000)
        spoke.wearerTurn(item: "item_N", response: "resp_N", transcript: nil)
        spoke.server(.outputAudioBufferStarted(responseId: "resp_N"))
        spoke.server(.inputTranscriptCompleted(itemId: "item_N", transcript: "Aster?"))
        // A mention of Aster to someone else, and a request for quiet, before the name.
        let mention = R2Harness()
        await startOutsideTheWindows(mention)
        await declinedThenName(mention, said: "Sam, I'll ask Aster later.")
        let quiet = R2Harness()
        await startOutsideTheWindows(quiet)
        await declinedThenName(quiet, said: "hold on a moment")
        // Strict mode answers the name only.
        let strict = R2Harness()
        strict.conversation.experience.strictMode = true
        await startOutsideTheWindows(strict)
        await declinedThenName(strict, said: "how far is the station from here")
        let all = [follows, answered, spoke, mention, quiet, strict]
        defer { for h in all { h.cleanUp() } }
        await waitOutTheRescueWait()
        for (h, name) in zip(all, ["follows", "answered", "spoke", "mention", "quiet", "strict"]) {
            XCTAssertTrue(h.records("side_talk_override").isEmpty, name)
            XCTAssertFalse(h.sent.contains(.userText(AddressingRules.bareNameRescueNote)), name)
            XCTAssertTrue(h.creates.isEmpty, "\(name): nothing is said")
            XCTAssertEqual(h.earcons.acks, 1, "\(name): the name's one ack")
        }
        XCTAssertEqual(follows.records("bare_name_rescue").last?.data["skipped"]?.stringValue, "newer_turn")
        XCTAssertEqual(mention.records("bare_name_rescue").last?.data["skipped"]?.stringValue, "not_a_request")
        XCTAssertEqual(quiet.records("bare_name_rescue").last?.data["skipped"]?.stringValue, "not_a_request")
        for (h, name) in [(answered, "answered"), (strict, "strict")] {
            XCTAssertEqual(h.cancels.count, 1, "\(name): a plain call for attention, the reply to the name is cut")
            XCTAssertTrue(h.records("bare_name_rescue").isEmpty, "\(name): nothing to point back to")
        }
        XCTAssertTrue(spoke.cancels.isEmpty, "the reply already made a sound: it stands")
        XCTAssertTrue(spoke.records("bare_name_rescue").isEmpty)
    }

    /// The model may judge the words before the name were not for it after all (the note asks it to stay silent then):
    /// its decline of that create ends it. The name's turn is never decided again with the earlier words, so a named
    /// request whose own decline came too late (newer_turn) is never asked a second time, and its line stays out of
    /// History.
    func testAsterAfterARequestTheModelStillDeclinesSaysNothingMore() async {
        let h = R2Harness()
        await startOutsideTheWindows(h)
        defer { h.cleanUp() }
        let history = HistoryStore(directory: h.dir.appendingPathComponent("history"))
        h.conversation.history = history
        history.begin()
        h.wearerTurn(item: "item_R", response: "resp_R", transcript: nil)
        h.declined(response: "resp_R")
        try? await Task.sleep(nanoseconds: 100_000_000)
        h.server(.speechStarted(itemId: "item_N", audioStartMs: nil))
        h.server(.inputTranscriptCompleted(itemId: "item_R", transcript: "Aster, how far is the station from here?"))
        XCTAssertEqual(h.records("side_talk_declined").last?.data["skipped"]?.stringValue, "newer_turn")
        h.server(.speechStopped(itemId: "item_N", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_N"))
        h.server(.inputTranscriptCompleted(itemId: "item_N", transcript: "Aster?"))
        h.server(.responseDone(responseId: "resp_N", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        await waitOutTheRescueWait()
        XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, "followed_by_bare_name")
        XCTAssertEqual(h.creates.count, 1)
        // The model's verdict on the note: wait_for_user.
        h.server(.responseCreated(responseId: "resp_Q"))
        h.declined(response: "resp_Q")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.creates.count, 1, "never asked a second time")
        XCTAssertFalse(h.sent.contains(.userText(AddressingRules.overrideNote)))
        XCTAssertEqual(h.records("side_talk_override").count, 1)
        XCTAssertTrue(h.conversation.sideTalkItemIds.contains("item_N"), "the turn ends as side talk")
        XCTAssertNil(h.conversation.pendingWearerLine)
        XCTAssertTrue(history.current?.lines.filter { $0.speaker == .you }.isEmpty ?? true, "no You: line")
    }

    // MARK: r2 fix: the bare-name hold never sits on an answer already on its way (review #7)

    /// "Aster, how much is a flat white at Pret?": the model's quick search runs (the stub answers at once) and the
    /// wearer says "Aster?" while it does, so the result lands while it is his turn; the phone cuts the model's reply to
    /// the name before a sound, and the bare-name hold starts. Returns the router's clock at the cut.
    private func quickRunningThenBareName(_ h: R2Harness) async -> Double {
        h.wearerTurn(item: "item_Q", response: "resp_Q", transcript: "Aster, how much is a flat white at Pret?")
        let call = RealtimeFunctionCall(callId: "call_quick_r2", name: "quick_search",
                                        arguments: #"{"query":"price of a Pret flat white","label":"Pret prices"}"#,
                                        itemId: nil, responseId: "resp_Q")
        h.server(.responseDone(responseId: "resp_Q", status: "completed", functionCalls: [call]))
        h.server(.speechStarted(itemId: "item_N", audioStartMs: nil))
        let landed = await waitUntil(3) { !h.records("quick_result").isEmpty }
        XCTAssertTrue(landed, "the result is in while the founder speaks")
        h.server(.speechStopped(itemId: "item_N", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_N"))
        h.server(.inputTranscriptCompleted(itemId: "item_N", transcript: "Aster?"))
        let cutAt = h.tools.now
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_N")], "the reply to the name is cut before a sound")
        h.server(.responseDone(responseId: "resp_N", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        XCTAssertTrue(h.records("quick_delivered").isEmpty, "not delivered while it was his turn")
        return cutAt
    }

    /// Polls in real time (at most `seconds`) until `done` holds.
    private func waitUntil(_ seconds: Double = 1, _ done: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        return done()
    }

    /// Review #7: the result of "Aster, how much is a flat white at Pret?" was in when the wearer, impatient, said
    /// "Aster?". The bare-name hold kept its card, chime and spoken answer back for the hold's whole 4 s (it ends early
    /// only when his next turn ends): silence after the ack, right when he asked "are you there?". A ready answer now
    /// waits only for the request that usually follows a name (`bareNameAnswerHold`); when none starts, it goes.
    func testAResultReadyDuringTheBareNameHoldGoesWhenNoRequestFollows() async {
        let h = R2Harness(quickStub: true)
        await h.start()
        defer { h.cleanUp() }
        let cutAt = await quickRunningThenBareName(h)
        h.passSpeechGrace()
        h.tick()
        XCTAssertLessThan(h.tools.now - cutAt, AddressingRules.bareNameAnswerHold)
        XCTAssertTrue(h.conversation.toolRouterFloorIsFree(), "the floor is free: only the hold keeps the answer")
        XCTAssertTrue(h.records("quick_delivered").isEmpty, "the request that usually follows a name may still come")
        XCTAssertTrue(h.creates.isEmpty)
        h.tick(advancing: max(0, AddressingRules.bareNameAnswerHold - (h.tools.now - cutAt)) + 0.05)
        // Personal quiet (the default): the card and the reply go together, the delivery is logged once the card is up.
        let went = await waitUntil { !h.creates.isEmpty && !h.records("quick_delivered").isEmpty }
        XCTAssertTrue(went, "no request followed the name: the answer goes")
        XCTAssertLessThan(h.tools.now - cutAt, AddressingRules.bareNameHold, "well inside the old 4 s hold")
        XCTAssertEqual(h.creates.count, 1, "one answer")
        XCTAssertEqual(h.records("tool_create_sent").last?.data["reason"]?.stringValue, "quick_result")
        let delivered = h.records("quick_delivered").last
        XCTAssertEqual(delivered?.data["moved_on"], .bool(false), "spoken: \"Aster?\" moved nothing on")
        XCTAssertEqual(delivered?.data["card"], .bool(true), "its card first")
        XCTAssertTrue(h.earcons.played.contains(.result), "and the result chime")
        XCTAssertEqual(h.earcons.acks, 1, "the name's one ack")
    }

    /// Review #7 (verdict): an answer's create already owed when the bare name came (its card and chime went up while
    /// the wearer said "Aster?") waits only the answer hold, not the 4 s; a phone line owed with it still waits out the
    /// whole hold for the request that usually follows the name, and goes after the answer.
    func testAnAnswerOwedAtTheBareNameWaitsOnlyTheAnswerHoldAndAPhoneLineTheWholeHold() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.server(.speechStarted(itemId: "item_N", audioStartMs: nil))
        h.tools.requestResponse(reason: "quick_result", instructions: nil)
        h.tools.speak("A synthetic battery line.", reason: "notice:battery_low")
        XCTAssertTrue(h.creates.isEmpty, "both wait: the wearer is speaking")
        h.server(.speechStopped(itemId: "item_N", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_N"))
        h.server(.inputTranscriptCompleted(itemId: "item_N", transcript: "Aster?"))
        let cutAt = h.tools.now
        XCTAssertEqual(h.cancels, [.responseCancel(responseId: "resp_N")])
        h.server(.responseDone(responseId: "resp_N", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
        XCTAssertTrue(h.creates.isEmpty, "held: the request that usually follows a name may still come")
        h.passSpeechGrace()
        h.tick()
        XCTAssertLessThan(h.tools.now - cutAt, AddressingRules.bareNameAnswerHold)
        XCTAssertTrue(h.conversation.toolRouterFloorIsFree(), "the floor is free: only the hold keeps them")
        XCTAssertTrue(h.creates.isEmpty)
        h.tick(advancing: max(0, AddressingRules.bareNameAnswerHold - (h.tools.now - cutAt)) + 0.05)
        XCTAssertEqual(h.creates, [.responseCreate(instructions: nil)], "the answer goes, the phone line does not")
        let sent = h.records("tool_create_sent").last
        XCTAssertEqual(sent?.data["reason"]?.stringValue, "floor_free", "the tick's flush, once the answer part ended")
        XCTAssertEqual(sent?.data["origin"]?.stringValue, "quick_result")
        XCTAssertEqual(h.tools.owedScriptedReasons, ["notice:battery_low"])
        h.server(.responseCreated(responseId: "resp_P"))
        h.server(.responseDone(responseId: "resp_P", status: "completed", functionCalls: []))
        h.tick()
        XCTAssertLessThan(h.tools.now - cutAt, AddressingRules.bareNameHold)
        XCTAssertEqual(h.creates.count, 1, "a phone line waits out the whole hold")
        h.tick(advancing: AddressingRules.bareNameHold)
        XCTAssertEqual(h.creates.count, 2, "then the line")
        XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty)
    }

    /// Review #7, the protection that stays (Critique point 15): the request that follows a bare name inside the answer
    /// hold is answered first. A ready result is never said over the wearer's request nor over its reply: it waits for
    /// that turn, then is said. Responsive round (bg-search, 27 Oct): it was a silent card here (the newer request was
    /// answered, M2's "moved on"); results are said when done, so it is said once his newer
    /// answer is over, led in by a few words naming what it answers.
    func testARequestRightAfterTheBareNameIsAnsweredBeforeAReadyResult() async {
        let h = R2Harness(quickStub: true)
        await h.start()
        defer { h.cleanUp() }
        let cutAt = await quickRunningThenBareName(h)
        h.passSpeechGrace()
        h.tick(advancing: 0.5)
        h.server(.speechStarted(itemId: "item_F", audioStartMs: nil))
        XCTAssertLessThan(h.tools.now - cutAt, AddressingRules.bareNameAnswerHold, "the request starts inside it")
        h.tick(advancing: AddressingRules.bareNameAnswerHold)
        XCTAssertTrue(h.records("quick_delivered").isEmpty, "never over the wearer's request")
        h.server(.speechStopped(itemId: "item_F", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_F"))
        h.server(.inputTranscriptCompleted(itemId: "item_F", transcript: "And how much is a latte there?"))
        h.tick()
        XCTAssertTrue(h.records("quick_delivered").isEmpty, "nor over its reply")
        h.server(.outputTranscriptDelta(responseId: "resp_F", delta: "A latte is about four pounds. "))
        h.server(.responseDone(responseId: "resp_F", status: "completed", functionCalls: []))
        XCTAssertTrue(h.creates.isEmpty, "the router said nothing while the request was answered")
        h.passSpeechGrace()
        h.tick()
        let delivered = await waitUntil { !h.records("quick_delivered").isEmpty }
        XCTAssertTrue(delivered, "then the result")
        XCTAssertEqual(h.records("quick_delivered").last?.data["moved_on"], .bool(true), "the newer request was answered")
        XCTAssertEqual(h.records("quick_delivered").last?.data["lead_in"], .bool(true), "said with its lead-in")
        XCTAssertEqual(h.creates.count, 1, "said once, after the newer answer")
        XCTAssertEqual(h.records("tool_create_sent").last?.data["origin"]?.stringValue, "quick_result")
    }

    // MARK: r2 fix: the lens line's re-arm through LensController's own once-per-wear gate (review #13)
    //
    // MUST-9: a lens line dropped before it was said re-arms the wear's announcement in two places, the conversation's
    // `lensLossSpoken` and LensController's `lossAnnounced` (`rearmLensLossLine` -> `LensController.resetWear()`). The
    // tests above hand the conversation a synthetic `.firstLossThisWear`, so they stayed green without the second: the
    // next real outage of that wear then raised no event, and "Lens is off for now; I'll keep talking." was never said
    // while the wearer waited for the lens. These run LensController's own events into the conversation as AppModel
    // does: through the directive path, and through S1023's detach, recovery attach and foreground gate.

    /// Ticks the router in 100 ms steps (at most `seconds`) until a create goes out: the router time it went at.
    private func tickUntilACreate(_ h: R2Harness, within seconds: Double = 5) -> Double? {
        let before = h.creates.count
        for _ in 0..<Int(seconds * 10) {
            h.tick()
            if h.creates.count > before { return h.tools.now }
        }
        return nil
    }

    /// The lens came back before its line was said (dropped, `cause_gone`): the next loss in the same wear raises
    /// `.firstLossThisWear` again, and its line is said once that loss has lasted 3 s.
    func testADroppedLensLineLeavesTheWearsAnnouncementForTheNextLoss() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.pumpLensEvents()
        h.conversation.wearerSpeaking = true
        h.lens.handle(directive: .lensLost(.lensOff))
        let owed = await waitUntil { h.tools.owedScriptedReasons == ["lens_lost"] }
        XCTAssertTrue(owed, "the wear's first loss: the line is owed")
        XCTAssertEqual(h.firstLosses, 1)
        h.lens.debugForceAvailableForTests()
        h.tick()
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["reason"]?.stringValue, "cause_gone")
        XCTAssertEqual(h.records("lens_line_rearmed").count, 1)
        XCTAssertTrue(h.creates.isEmpty, "nothing is said for the outage that ended")
        h.conversation.wearerSpeaking = false
        let lostAt = h.tools.now
        h.lens.handle(directive: .lensLost(.lensOff))
        let announced = await waitUntil { h.firstLosses == 2 }
        XCTAssertTrue(announced, "a later outage in the same wear: the lens raises its once-per-wear event again")
        XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_lost"])
        let saidAt = tickUntilACreate(h)
        XCTAssertNotNil(saidAt, "the line is said")
        if let saidAt {
            XCTAssertGreaterThanOrEqual(saidAt - lostAt, LensLineCause.minimumLoss, "once the loss has lasted 3 s")
        }
        XCTAssertEqual(h.creates.count, 1)
        XCTAssertEqual(h.instructions(h.creates.first)?.contains(ConversationController.lensLossLine), true)
    }

    /// The control: a line that was said uses up the wear's announcement. A later loss in the same wear raises no
    /// `.firstLossThisWear` and nothing more is said (the lens's gate pinned in both directions).
    func testALensLineThatWasSaidKeepsTheWearsAnnouncementUsed() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.pumpLensEvents()
        h.lens.handle(directive: .lensLost(.lensOff))
        let owed = await waitUntil { h.tools.owedScriptedReasons == ["lens_lost"] }
        XCTAssertTrue(owed)
        XCTAssertNotNil(tickUntilACreate(h), "said once the loss has lasted 3 s")
        h.server(.responseCreated(responseId: "resp_l1", metadata: ["aster_line": "l1"]))
        h.server(.responseDone(responseId: "resp_l1", status: "completed", functionCalls: []))
        h.lens.debugForceAvailableForTests()
        h.tick()
        h.lens.handle(directive: .lensLost(.lensOff))
        let pumped = await waitUntil { h.lensEvents.filter { $0 == .availabilityChanged(.lost(.lensOff)) }.count == 2 }
        XCTAssertTrue(pumped, "the second loss reached the conversation")
        try? await Task.sleep(nanoseconds: 100_000_000)
        for _ in 0..<40 { h.tick() }
        XCTAssertEqual(h.firstLosses, 1, "once per wear: the later loss raises nothing")
        XCTAssertEqual(h.creates.count, 1, "and nothing more is said")
        XCTAssertTrue(h.records("lens_line_rearmed").isEmpty)
    }

    /// The mic was closed at the loss, so the line was held for the next Talk (G2), and the lens was back by then: the
    /// held line is dropped (`held_cause_gone`), and the next loss in the same wear is announced and said.
    func testAHeldLensLineWhoseOutageEndedLeavesTheAnnouncementForTheNextLoss() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.pumpLensEvents()
        h.conversation.gate.close(.userPause)
        h.lens.handle(directive: .lensLost(.lensOff))
        let held = await waitUntil { h.conversation.lensLossLineHeld }
        XCTAssertTrue(held, "the mic is closed: the line waits for the next Talk")
        XCTAssertEqual(h.firstLosses, 1)
        XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty)
        h.lens.debugForceAvailableForTests()
        h.conversation.gate.open(.userTalk)
        XCTAssertEqual(h.records("lens_line_rearmed").last?.data["why"]?.stringValue, "held_cause_gone")
        XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty, "nothing is said for the outage that ended")
        let lostAt = h.tools.now
        h.lens.handle(directive: .lensLost(.lensOff))
        let announced = await waitUntil { h.firstLosses == 2 }
        XCTAssertTrue(announced, "the next loss in the same wear is announced")
        let saidAt = tickUntilACreate(h)
        XCTAssertNotNil(saidAt, "the line is said")
        if let saidAt {
            XCTAssertGreaterThanOrEqual(saidAt - lostAt, LensLineCause.minimumLoss, "once the loss has lasted 3 s")
        }
        XCTAssertEqual(h.creates.count, 1)
        XCTAssertEqual(h.instructions(h.creates.first)?.contains(ConversationController.lensLossLine), true)
    }

    /// 94d1acfc 21:48: six 2 s losses in 36 s, then a long one in the same wear (audit-connection.md logs 10 s outages
    /// later in that boot; the gap is shortened here), through S1023's detach and the lens's own recovery attach
    /// (LensDisplay's Debug stand-in). Nothing is said for the short losses; each dropped line re-arms the wear's
    /// announcement, so the long loss is announced and its line said once, 3 s in.
    func testReplay94d1acfcSaysNothingForTheShortLossesAndOneLineForTheLongOne() async {
        let h = R2Harness()
        h.display.debugAttachForTests()
        await h.start()
        defer { h.cleanUp() }
        h.pumpLensEvents()
        XCTAssertEqual(h.lens.availability, .available)
        h.conversation.wearerSpeaking = true
        for k in 1...6 {
            h.display.detach()
            let owed = await waitUntil { h.firstLosses == k && h.tools.owedScriptedReasons == ["lens_lost"] }
            XCTAssertTrue(owed, "loss \(k): announced, its line owed")
            for step in 1...20 {
                h.tick()
                if k == 1, step == 6 { h.conversation.wearerSpeaking = false }   // the floor is free from +0.6 s
            }
            h.display.debugAttachForTests()   // the re-created session's display: the lens's own `attached` start
            let back = await waitUntil { h.lens.availability == .available }
            XCTAssertTrue(back, "loss \(k): back after 2 s")
            h.tick()
            XCTAssertFalse(h.tools.createOwed, "loss \(k): its line is dropped")
            XCTAssertFalse(h.conversation.lensLossSpoken, "loss \(k): the wear's announcement is left")
            for _ in 0..<39 { h.tick() }   // the next loss 6 s after this one began
        }
        XCTAssertTrue(h.creates.isEmpty, "nothing is said for six 2 s losses")
        let lostAt = h.tools.now
        h.display.detach()   // the long loss
        let announced = await waitUntil { h.firstLosses == 7 }
        XCTAssertTrue(announced, "the long loss in the same wear is announced")
        let saidAt = tickUntilACreate(h)
        XCTAssertNotNil(saidAt, "the line is said")
        if let saidAt {
            XCTAssertGreaterThanOrEqual(saidAt - lostAt, LensLineCause.minimumLoss, "once the loss has lasted 3 s")
        }
        XCTAssertEqual(h.lens.availability, .lost(.lensOff), "while the lens is still off")
        XCTAssertEqual(h.creates.count, 1, "one line")
        XCTAssertEqual(h.instructions(h.creates.first)?.contains(ConversationController.lensLossLine), true)
        XCTAssertEqual(h.display.debugStartsForTests, 7, "the conversation's start and six recoveries")
    }

    /// S1023's foreground gate with the re-arm: the display detaches (announced); the recovery's attach is held while
    /// the phone is in use (lost quietly: no second event, and the line stays owed while the wearer speaks); the gate
    /// opens, the display starts, the line is dropped and the announcement re-armed; the next detach in the same wear
    /// is announced and its line said.
    func testTheReArmHoldsThroughS1023sHeldRecoveryAndForegroundGate() async {
        let h = R2Harness()
        let phone = GateReadingBox()
        h.lens.displayStartGate = { phone.reading }
        h.display.debugAttachForTests()
        await h.start()
        defer { h.cleanUp() }
        h.pumpLensEvents()
        XCTAssertEqual(h.lens.availability, .available)
        h.conversation.wearerSpeaking = true
        h.display.detach()
        let owed = await waitUntil { h.firstLosses == 1 && h.tools.owedScriptedReasons == ["lens_lost"] }
        XCTAssertTrue(owed, "the detach is the wear's first loss")
        phone.reading = LensGateReading(appState: "background", protectedDataAvailable: true, lockNoticeAge: nil)
        let attachAt = ProbeClock.monoNs()
        h.display.debugAttachForTests()   // the re-created session's display, Aster in the background, phone unlocked
        let held = await waitUntil {
            ProbeLog.shared.tail(limit: 500).contains { $0.ev == "lens_display_start_held" && $0.mono_ns >= attachAt }
        }
        XCTAssertTrue(held, "the recovery's start is held while the phone is in use")
        XCTAssertEqual(h.display.debugStartsForTests, 1, "no display start from the background")
        XCTAssertEqual(h.lens.availability, .lost(.lensOff))
        for _ in 0..<35 { h.tick() }
        XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_lost"], "the lens is still off: the line stays owed")
        XCTAssertTrue(h.creates.isEmpty, "while the wearer speaks")
        phone.reading = .open   // Aster came to the front
        XCTAssertTrue(h.lens.foregroundGateOpened(by: .appActive), "the held start goes now")
        let back = await waitUntil { h.lens.availability == .available }
        XCTAssertTrue(back)
        XCTAssertEqual(h.firstLosses, 1, "the held start and its restart raised no second event")
        h.tick()
        XCTAssertEqual(h.records("tool_create_dropped").last?.data["reason"]?.stringValue, "cause_gone")
        XCTAssertEqual(h.records("lens_line_rearmed").count, 1)
        XCTAssertTrue(h.creates.isEmpty, "nothing is said for the outage that ended")
        h.conversation.wearerSpeaking = false
        let lostAt = h.tools.now
        h.display.detach()
        let announced = await waitUntil { h.firstLosses == 2 }
        XCTAssertTrue(announced, "the next detach in the same wear is announced")
        let saidAt = tickUntilACreate(h)
        XCTAssertNotNil(saidAt, "the line is said")
        if let saidAt {
            XCTAssertGreaterThanOrEqual(saidAt - lostAt, LensLineCause.minimumLoss, "once the loss has lasted 3 s")
        }
        XCTAssertEqual(h.creates.count, 1)
        XCTAssertEqual(h.instructions(h.creates.first)?.contains(ConversationController.lensLossLine), true)
    }

    // MARK: r2 fix: a dropped line never comes back (review #0)

    /// Review #0: a lens line's create stalled (3 s, the floor busy), so the line was owed again; then the display came
    /// back, or the wearer said Stop, and the line was dropped. The late rejection of that create, its late creation, or
    /// its late creation cut by the collision cancel must never bring the line back. Before, it was owed again with no
    /// cause check left: "Lens is off for now" with the display on, or a line after Stop, and the re-armed wear could
    /// announce the next loss twice.
    func testALineDroppedAfterAStallNeverComesBack() async {
        for drop in ["lens_back", "stop"] {
            for late in ["rejected", "created", "collision"] {
                let name = drop + "/" + late
                let h = R2Harness()
                await h.start()
                h.lens.handle(directive: .lensLost(.lensOff))
                h.conversation.handle(lensEvent: .firstLossThisWear)
                for _ in 0..<31 { h.tick() }
                XCTAssertEqual(h.creates.count, 1, "\(name): sent once the loss lasted 3 s")
                let lineEvent = h.lastEventId
                h.conversation.responseActive = true   // the floor is busy when the 3 s stall comes
                for _ in 0..<31 { h.tick() }
                XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_lost"], "\(name): owed again after the stall")
                if drop == "lens_back" {
                    h.lens.debugForceAvailableForTests()
                    h.tick()
                } else {
                    h.conversation.handle(lensAction: .stop, frameId: "state:thinking", source: .lens)
                }
                XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty, "\(name): dropped")
                XCTAssertFalse(h.conversation.lensLossSpoken, "\(name): the wear's announcement is left for a real outage")
                h.conversation.responseActive = false
                switch late {
                case "rejected":
                    h.server(.error(code: "conversation_already_has_active_response", message: "busy", eventId: lineEvent))
                    XCTAssertFalse(h.tools.createOwed, "\(name): never owed again")
                    XCTAssertEqual(h.records("tool_create_deferred").last?.data["requeued"], .bool(false), name)
                    XCTAssertEqual(h.records("tool_create_deferred").last?.data["why"]?.stringValue, "dropped", name)
                case "created":
                    h.server(.responseCreated(responseId: "resp_late", metadata: ["aster_line": "l1"]))
                    XCTAssertEqual(h.cancels.last, .responseCancel(responseId: "resp_late"), "\(name): cut before a word")
                    XCTAssertEqual(h.records("scripted_line_guard").last?.data["verdict"]?.stringValue, "dropped", name)
                    h.server(.outputTranscriptDelta(responseId: "resp_late", delta: "Lens is off for now; "))
                    h.server(.responseDone(responseId: "resp_late", status: "cancelled", functionCalls: [],
                                           reason: "client_cancelled"))
                default:
                    h.conversation.wearerSpeaking = true
                    h.server(.responseCreated(responseId: "resp_late", metadata: ["aster_line": "l1"]))
                    XCTAssertEqual(h.cancels.last, .responseCancel(responseId: "resp_late"), "\(name): the collision cancel")
                    XCTAssertFalse(h.tools.createOwed, "\(name): never owed again")
                    h.server(.responseDone(responseId: "resp_late", status: "cancelled", functionCalls: [],
                                           reason: "client_cancelled"))
                    h.conversation.wearerSpeaking = false
                }
                for _ in 0..<10 { h.tick() }
                XCTAssertEqual(h.creates.count, 1, "\(name): never said again")
                XCTAssertFalse(h.conversation.lensLossSpoken, "\(name): still left for a real outage")
                h.cleanUp()
            }
        }
    }

    // MARK: r2 fix: Stop and the phone lines (review #14)

    /// Review #14: Stop (voice or pinch) drops the phone lines still owed, through the real controller and router (only
    /// the pure queue tested it): nothing is said once the floor frees, and each drop is logged. An ending notice stays:
    /// the session ends next, and the wearer still hears why.
    func testStopDropsTheOwedPhoneLinesButNotAnEndingNotice() async {
        for source in ["voice", "lens"] {
            let h = R2Harness()
            await h.start()
            h.conversation.wearerSpeaking = true
            h.tools.speak("That took too long. Try again?", reason: "search_timeout")
            h.tools.speak("A synthetic battery line.", reason: "notice:battery_low")
            XCTAssertEqual(h.tools.owedScriptedReasons, ["search_timeout", "notice:battery_low"], source)
            if source == "voice" {
                h.conversation.perform(voiceCommand: .stop)
            } else {
                h.conversation.handle(lensAction: .stop, frameId: "state:listening", source: .lens)
            }
            XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty, "\(source): Stop drops them")
            let drops = h.records("tool_create_dropped").filter { $0.data["reason"]?.stringValue == "stop" }
            XCTAssertEqual(drops.compactMap { $0.data["origin"]?.stringValue }.sorted(),
                           ["notice:battery_low", "search_timeout"], source)
            XCTAssertEqual(drops.last?.data["trigger"]?.stringValue, source)
            h.conversation.wearerSpeaking = false
            for _ in 0..<10 { h.tick() }
            XCTAssertTrue(h.creates.isEmpty, "\(source): nothing is said after Stop")
            h.cleanUp()
        }
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.wearerSpeaking = true
        h.conversation.handle(directive: .notice(PhoneNotice(id: "thermal", channel: .failed, phoneText: "Glasses are hot.",
                                                             spoken: "A synthetic ending line.")))
        h.conversation.perform(voiceCommand: .stop)
        XCTAssertEqual(h.tools.owedScriptedReasons, ["notice:thermal"], "an ending notice survives Stop")
        h.conversation.wearerSpeaking = false
        h.tick()
        XCTAssertEqual(h.creates.count, 1)
        XCTAssertEqual(h.instructions(h.creates.last)?.contains("A synthetic ending line."), true)
    }

    /// Review #14: a pinch Stop lands while a phone line's create is on its way (sent at a free floor, no
    /// response.created yet). responseActive is still false, so stopSpeaking alone sends no response.cancel, and the line
    /// used to be said right after Stop. Now Stop stops it too: a response.cancel goes at once (the data channel is
    /// ordered, so it reaches the line's response right after its create, whether the server echoes the tag or not), a
    /// late tagged response is cut before a word, and neither a late rejection nor the 3 s stall owes it again. An ending
    /// notice on its way is still said.
    func testStopAlsoStopsAPhoneLineOnItsWay() async {
        for late in ["created", "rejected", "stalled"] {
            let h = R2Harness()
            await h.start()
            h.tools.speak("That took too long. Try again?", reason: "search_timeout")
            XCTAssertTrue(h.tools.phoneLineInFlight, late)
            let lineEvent = h.lastEventId
            h.conversation.handle(lensAction: .stop, frameId: "state:thinking", source: .lens)
            XCTAssertEqual(h.cancels, [.responseCancel(responseId: nil)], "\(late): the line's response is cancelled at once")
            XCTAssertFalse(h.tools.phoneLineInFlight, late)
            XCTAssertEqual(h.records("tool_create_dropped").last?.data["reason"]?.stringValue, "stop", late)
            XCTAssertTrue(h.tools.origins.owed.isEmpty, "\(late): its owed origin left (it labels no later reply)")
            switch late {
            case "created":
                h.server(.responseCreated(responseId: "resp_l1", metadata: ["aster_line": "l1"]))
                XCTAssertEqual(h.cancels.last, .responseCancel(responseId: "resp_l1"), "cut before a word")
            case "rejected":
                h.server(.error(code: "conversation_already_has_active_response", message: "busy", eventId: lineEvent))
                XCTAssertFalse(h.tools.createOwed, "never owed again")
            default:
                for _ in 0..<40 { h.tick() }
                XCTAssertTrue(h.records("scripted_create_stalled").isEmpty, "nothing is on its way any more")
                h.serverHeard()
                for _ in 0..<5 { h.tick() }
            }
            XCTAssertEqual(h.creates.count, 1, "\(late): never said after Stop")
            h.cleanUp()
        }
        // An ending notice on its way is not stopped (the session ends next; the wearer still hears why).
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.handle(directive: .notice(PhoneNotice(id: "thermal", channel: .failed, phoneText: "Glasses are hot.",
                                                             spoken: "A synthetic ending line.")))
        XCTAssertTrue(h.tools.phoneLineInFlight)
        h.conversation.handle(lensAction: .stop, frameId: "state:thinking", source: .lens)
        XCTAssertTrue(h.cancels.isEmpty, "the ending notice is not cancelled")
        XCTAssertTrue(h.tools.phoneLineInFlight)
    }

    // MARK: r2 fix: MUST-3 through the real responseDone (review #15)

    /// Review #15 (Critique MUST-3): a phone answer still owed when the wearer's newer turn gets its own reply is not said
    /// any more ("Is the lens on?", then "what time is it?": "The display's on." must not follow the time, up to 20 s
    /// late). One line in responseDone does this, and only the pure queue test covered it, so deleting the line kept every
    /// test green.
    func testAPhoneAnswerIsDroppedOnceTheWearersNewerTurnIsAnswered() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.wearerSpeaking = true
        h.conversation.perform(voiceCommand: .lensStatus)
        XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_status"])
        // No tick here: a tick moves only the router's clock, which would date the ask after the newer turn.
        h.wearerTurn(item: "item_B", response: "resp_B", transcript: nil)
        h.server(.outputTranscriptDelta(responseId: "resp_B", delta: "It's ten past three. "))
        h.server(.responseDone(responseId: "resp_B", status: "completed", functionCalls: []))
        let dropped = h.records("tool_create_dropped").last
        XCTAssertEqual(dropped?.data["reason"]?.stringValue, "answered")
        XCTAssertEqual(dropped?.data["origin"]?.stringValue, "lens_status")
        XCTAssertFalse(h.tools.createOwed)
        for _ in 0..<20 { h.tick() }
        XCTAssertTrue(h.creates.isEmpty, "the stale answer is never said")
    }

    /// Review #15: the gates on that line. The newer turn's reply was cut (not answered), the reply that completed was the
    /// phone's own (not the wearer's turn), or the answer was asked after the newer turn began: the answer is kept, and it
    /// is said once the floor is free.
    func testAPhoneAnswerIsKeptUnlessANewerWearerTurnWasAnswered() async {
        do {
            let h = R2Harness()
            await h.start()
            h.conversation.wearerSpeaking = true
            h.conversation.perform(voiceCommand: .lensStatus)
            h.wearerTurn(item: "item_B", response: "resp_B", transcript: nil)
            h.server(.outputTranscriptDelta(responseId: "resp_B", delta: "It's ten "))
            h.server(.responseDone(responseId: "resp_B", status: "cancelled", functionCalls: [], reason: "client_cancelled"))
            XCTAssertEqual(h.creates.count, 1, "cut, not answered: the answer is said")
            XCTAssertEqual(h.instructions(h.creates.last)?.contains("The display's on."), true)
            h.cleanUp()
        }
        do {
            let h = R2Harness()
            await h.start()
            h.tools.respond(instructions: "Give the synthetic result now.", reason: "tools")   // the phone's own create
            h.conversation.wearerSpeaking = true
            h.conversation.perform(voiceCommand: .lensStatus)
            h.server(.speechStarted(itemId: "item_B", audioStartMs: nil))   // a newer turn begins...
            h.server(.speechStopped(itemId: "item_B", audioEndMs: nil))
            h.server(.responseCreated(responseId: "resp_P"))   // ...but the reply that completes is the phone's
            XCTAssertEqual(h.tools.origins.origin(of: "resp_P"), .phone(reason: "tools"))
            h.server(.outputTranscriptDelta(responseId: "resp_P", delta: "The synthetic result. "))
            h.server(.responseDone(responseId: "resp_P", status: "completed", functionCalls: []))
            XCTAssertNotEqual(h.records("tool_create_dropped").last?.data["reason"]?.stringValue, "answered")
            XCTAssertEqual(h.creates.count, 2, "the phone's reply, then the answer")
            XCTAssertEqual(h.instructions(h.creates.last)?.contains("The display's on."), true)
            h.cleanUp()
        }
        do {
            let h = R2Harness()
            await h.start()
            h.server(.speechStarted(itemId: "item_B", audioStartMs: nil))
            h.conversation.perform(voiceCommand: .lensStatus)   // asked while the newer turn is spoken: owed behind it
            XCTAssertEqual(h.tools.owedScriptedReasons, ["lens_status"])
            h.server(.speechStopped(itemId: "item_B", audioEndMs: nil))
            h.server(.responseCreated(responseId: "resp_B"))
            h.server(.outputTranscriptDelta(responseId: "resp_B", delta: "It's ten past three. "))
            h.server(.responseDone(responseId: "resp_B", status: "completed", functionCalls: []))
            XCTAssertEqual(h.creates.count, 1, "asked after that turn began: said after its reply")
            XCTAssertEqual(h.instructions(h.creates.last)?.contains("The display's on."), true)
            h.cleanUp()
        }
    }

    // MARK: r2 follow-up: a cut at creation never takes the reply the wearer is hearing (review #0's skeptic)

    /// What the app sends while a phone line's response is created.
    private func cutAtCreation(_ h: R2Harness, response: String, metadata: [String: String]) -> [RealtimeClientEvent] {
        let before = h.sent.count
        h.server(.responseCreated(responseId: response, metadata: metadata))
        return Array(h.sent.dropFirst(before))
    }

    /// Review #0's skeptic: the guard cut a phone line's response at its creation (a dropped line's late response, a line
    /// whose cause went, a second copy of a line) with the quiet cancel, which also sent output_audio_buffer.clear and
    /// flushed the phone's playout. The server creates such a response only once the reply before it has finished
    /// GENERATING, usually seconds before that reply's audio ends (device logs: response.done 2.3 s after response.created,
    /// output_audio_buffer.stopped 8.7 s after that), so the clear cut the end of the answer the wearer was hearing, or the
    /// first copy of the same line. A response cut at its creation has played nothing: while anything is audible it is
    /// cancelled by id only, and nothing is cleared. With nothing audible, the quiet cancel still clears what may already
    /// be buffered for it.
    func testACutAtCreationNeverCutsTheReplyTheWearerIsHearing() async {
        // A dropped lens line's late response, while the wearer's reply is still coming from the server's buffer.
        do {
            let h = R2Harness()
            await h.start()
            h.lens.handle(directive: .lensLost(.lensOff))
            h.conversation.handle(lensEvent: .firstLossThisWear)
            for _ in 0..<31 { h.tick() }
            XCTAssertEqual(h.creates.count, 1, "the lens line is sent once the loss lasted 3 s")
            h.conversation.responseActive = true   // the floor is busy when the 3 s stall comes
            for _ in 0..<31 { h.tick() }
            h.lens.debugForceAvailableForTests()
            h.tick()
            XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty, "dropped: the display is back")
            h.conversation.responseActive = false
            h.server(.outputAudioBufferStarted(responseId: "resp_A"))   // the reply finished generating; it still plays
            let sent = cutAtCreation(h, response: "resp_late", metadata: ["aster_line": "l1"])
            XCTAssertEqual(sent.filter { $0.type == "response.cancel" }, [.responseCancel(responseId: "resp_late")],
                           "dropped: only the late line's response, by id")
            XCTAssertFalse(sent.contains(.outputAudioBufferClear), "dropped: the reply the wearer hears is not cleared")
            let guardLog = h.records("scripted_line_guard").last
            XCTAssertEqual(guardLog?.data["verdict"]?.stringValue, "dropped")
            XCTAssertEqual(guardLog?.data["buffer_cleared"], .bool(false), "dropped")
            h.cleanUp()
        }
        // A line whose cause went as its response was created, while Aster is still audible on the phone.
        do {
            let h = R2Harness()
            await h.start()
            var valid = ScriptedLineCause.holds
            h.tools.speak("Bringing the display back.", reason: "lens_status", stillValid: { valid })
            XCTAssertTrue(h.tools.phoneLineInFlight)
            h.conversation.playoutChanged(active: true, monoNs: 0)
            XCTAssertTrue(h.conversation.asterSpeaking)
            valid = .gone
            let sent = cutAtCreation(h, response: "resp_l1", metadata: ["aster_line": "l1"])
            XCTAssertEqual(sent.filter { $0.type == "response.cancel" }, [.responseCancel(responseId: "resp_l1")], "cause_gone")
            XCTAssertFalse(sent.contains(.outputAudioBufferClear), "cause_gone: what is playing is not cleared")
            let guardLog = h.records("scripted_line_guard").last
            XCTAssertEqual(guardLog?.data["verdict"]?.stringValue, "cause_gone")
            XCTAssertEqual(guardLog?.data["buffer_cleared"], .bool(false), "cause_gone")
            h.cleanUp()
        }
        // A second copy of a line (its create stalled and went again, and both went through) while the first copy plays.
        do {
            let h = R2Harness()
            await h.start()
            h.tools.speak("I lost the mic.", reason: "mic_lost")
            for _ in 0..<31 { h.tick() }
            h.serverHeard()
            h.tick()
            XCTAssertEqual(h.creates.count, 2, "sent again in the same shape after the stall")
            h.server(.responseCreated(responseId: "resp_late", metadata: ["aster_line": "l1"]))
            h.server(.outputAudioBufferStarted(responseId: "resp_late"))
            h.conversation.playoutChanged(active: true, monoNs: 0)
            h.server(.outputTranscriptDelta(responseId: "resp_late", delta: "I lost the mic."))
            h.server(.responseDone(responseId: "resp_late", status: "completed", functionCalls: []))
            let sent = cutAtCreation(h, response: "resp_again", metadata: ["aster_line": "l1"])
            XCTAssertEqual(sent.filter { $0.type == "response.cancel" }, [.responseCancel(responseId: "resp_again")],
                           "duplicate: said once")
            XCTAssertFalse(sent.contains(.outputAudioBufferClear), "duplicate: the first copy plays to its end")
            let guardLog = h.records("scripted_line_guard").last
            XCTAssertEqual(guardLog?.data["verdict"]?.stringValue, "duplicate")
            XCTAssertEqual(guardLog?.data["buffer_cleared"], .bool(false), "duplicate")
            h.cleanUp()
        }
        // Nothing audible: whatever may already be buffered for the cut response is cleared too.
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        var valid = ScriptedLineCause.holds
        h.tools.speak("Bringing the display back.", reason: "lens_status", stillValid: { valid })
        valid = .gone
        XCTAssertFalse(h.conversation.asterSpeaking)
        let sent = cutAtCreation(h, response: "resp_l1", metadata: ["aster_line": "l1"])
        XCTAssertEqual(sent.filter { $0.type == "response.cancel" }, [.responseCancel(responseId: "resp_l1")])
        XCTAssertTrue(sent.contains(.outputAudioBufferClear), "nothing else plays: the quiet cancel clears as before")
        XCTAssertEqual(h.records("scripted_line_guard").last?.data["buffer_cleared"], .bool(true))
    }

    // MARK: r2 follow-up: the renewal skeptic's should-fixes

    /// Renewal skeptic (its probe 7): the wearer's request was answered, then a phone line (a status line, or a phone
    /// answer) was speaking when a forced swap landed. The swap counted it as the wearer's reply cut short
    /// (`responseActive` with audio), so the new call was told "The wearer's last request was not answered before the
    /// connection was renewed; answer it now", with only "Your previous reply was interrupted by the renewal." and no
    /// words: it answered an older request again, unprompted (review #9's symptom by another path). A phone line is no
    /// reply to the wearer's turn: it plays on to its end on the retiring call, and nothing is resumed.
    func testAPhoneLineSpeakingAtAForcedSwapIsNoCutReplyToResume() async {
        for (reason, words) in [("notice:battery_low", "A synthetic battery line."), ("lens_status", "The display's on.")] {
            let h = R2Harness()
            await h.start()
            readyNextCall(h)
            h.wearerTurn(item: "item_Q", response: "resp_Q", transcript: "how far is the station from here")
            h.server(.outputTranscriptDelta(responseId: "resp_Q", delta: "About ten minutes on foot."))
            h.server(.responseDone(responseId: "resp_Q", status: "completed", functionCalls: []))
            h.conversation.awaitingReplySince = nil   // the reply's first playout ends the wait (no player in a hosted test)
            h.tools.speak(words, reason: reason)
            XCTAssertTrue(h.tools.phoneLineInFlight, reason)
            h.server(.responseCreated(responseId: "resp_line", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
            h.server(.outputTranscriptDelta(responseId: "resp_line", delta: String(words.prefix(10))))
            XCTAssertTrue(h.conversation.responseActive, "\(reason): the line is speaking")
            h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
            XCTAssertNotNil(swapRecord(h), reason)
            XCTAssertEqual(swapRecord(h)?.data["resumed_turn"], .bool(false), "\(reason): the request was answered")
            XCTAssertNil(swapRecord(h)?.data["resume_skipped"], "\(reason): no turn was left unfinished")
            XCTAssertFalse(resumeAsked(h), reason)
            XCTAssertEqual(handoverText(h)?.contains("interrupted"), false, "\(reason): no cut reply in the hand-over")
            try? await Task.sleep(nanoseconds: 700_000_000)
            h.tick()
            XCTAssertFalse(h.creates.contains { h.instructions($0)?.contains(RenewalHandover.resumeInstructions) == true },
                           "\(reason): the new call is asked nothing")
            h.cleanUp()
        }
    }

    /// Renewal skeptic: review #9 stopped the blind resume ("answer the last request" with no words the new call could
    /// see). But a request the phone itself took as for Aster (the follow-up window, a deliberate Talk, right after a bare
    /// "Aster") that a forced swap cut before any of its words reached the phone (no transcript, no reply yet) then got no
    /// answer at all: its audio went with the old call, so the new call cannot answer it. The new call now says one short
    /// phone line, "Sorry, say that again?" (a phone answer: dropped once the wearer's next turn is answered). A model
    /// decline still waiting for its words counts when the turn began in a Talk window or right after a bare "Aster"
    /// (with request words it would have been answered after all). Words the phone never took as for Aster stay unasked.
    func testAnAddressedRequestCutBeforeItsWordsIsAskedAgain() async {
        let line = "Sorry, say that again?"
        func askedAgain(_ h: R2Harness) -> Bool {
            // Creates wait out the swap (`toolRouterIsHeld`) and the 0.6 s speech grace (ResultFloor), then go on a tick.
            h.passSpeechGrace()
            h.tick()
            return h.records("tool_create_sent").contains { $0.data["origin"]?.stringValue == "renewal_reask" }
                && h.instructions(h.creates.last)?.contains(line) == true
        }
        // In the follow-up window, with the reply under way (no words yet) or only awaited.
        for reply in ["running", "awaited"] {
            let h = R2Harness()
            await h.start()
            readyNextCall(h)
            h.wearerTurn(item: "item_A", response: reply == "running" ? "resp_A" : nil, transcript: nil)
            XCTAssertTrue(h.conversation.turnAddressedByPolicy, reply)
            h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
            XCTAssertEqual(swapRecord(h)?.data["resumed_turn"], .bool(false), reply)
            XCTAssertEqual(swapRecord(h)?.data["resume_skipped"]?.stringValue, "no_words", reply)
            XCTAssertEqual(swapRecord(h)?.data["ask_again"], .bool(true), reply)
            XCTAssertFalse(resumeAsked(h), "\(reply): never a blind resume")
            XCTAssertTrue(askedAgain(h), "\(reply): the new call asks the wearer to say it again")
            XCTAssertEqual(h.lastBody?["input"], .array([]), "\(reply): exact words, as every phone line")
            h.cleanUp()
        }
        // A decline still waiting for its words, begun in a Talk window or right after a bare "Aster".
        for start in ["talk_window", "after_bare_name"] {
            let h = R2Harness()
            await h.start(talkWindow: start == "talk_window")
            readyNextCall(h)
            if start == "after_bare_name" { h.wearerTurn(item: "item_1", response: "resp_1", transcript: "Aster.") }
            h.wearerTurn(item: "item_D", response: "resp_D", transcript: nil)
            h.declined(response: "resp_D")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(h.conversation.addressingBook.isPending("item_D"), start)
            h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
            XCTAssertEqual(h.records("side_talk_declined").last?.data["renewal"], .bool(true), "\(start): decided by the swap")
            XCTAssertEqual(swapRecord(h)?.data["ask_again"], .bool(true), start)
            XCTAssertFalse(resumeAsked(h), start)
            XCTAssertTrue(askedAgain(h), "\(start): asked again")
            h.cleanUp()
        }
        // Words the phone never took as for Aster (no window, no Talk, no name): left alone, as review #9 decided.
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        h.conversation.addressing.reset()
        readyNextCall(h)
        h.wearerTurn(item: "item_U", response: "resp_U", transcript: nil)
        XCTAssertFalse(h.conversation.turnAddressedByPolicy)
        h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
        XCTAssertEqual(swapRecord(h)?.data["resume_skipped"]?.stringValue, "no_words")
        XCTAssertNil(swapRecord(h)?.data["ask_again"])
        try? await Task.sleep(nanoseconds: 700_000_000)
        h.tick()
        XCTAssertTrue(h.creates.isEmpty, "nothing is said")
    }

    /// The ask-again line is a question to the wearer: never spoken into a paused conversation (G2: nothing is spoken
    /// into a paused session; the wearer's next Talk is their turn). A wearer who paused while the reply was still due
    /// (the reply under way with no words, or a Talk-window decline waiting for its words) is not asked to say it again.
    func testNothingIsAskedAgainIntoAPausedConversation() async {
        for turn in ["reply_running", "talk_window_decline"] {
            let h = R2Harness()
            await h.start(talkWindow: turn == "talk_window_decline")
            readyNextCall(h)
            h.wearerTurn(item: "item_A", response: "resp_A", transcript: nil)
            if turn == "talk_window_decline" {
                h.declined(response: "resp_A")
                try? await Task.sleep(nanoseconds: 100_000_000)
                XCTAssertTrue(h.conversation.addressingBook.isPending("item_A"), turn)
            }
            h.conversation.pauseMic(cause: .userPinch)
            XCTAssertFalse(h.conversation.gate.isOpen, turn)
            h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
            XCTAssertNotNil(swapRecord(h), turn)
            XCTAssertNil(swapRecord(h)?.data["ask_again"], "\(turn): the mic is closed")
            h.passSpeechGrace()
            h.tick()
            XCTAssertFalse(h.records("tool_create_sent").contains { $0.data["origin"]?.stringValue == "renewal_reask" },
                           "\(turn): nothing is said into the paused conversation")
            XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty, turn)
            h.cleanUp()
        }
    }

    /// Renewal skeptic: the ending wait (thermal or battery critical: the mic closes and the end waits at most 6 s for
    /// the notice to be said) stopped when the controller's call generation changed, and every renewal swap changes it.
    /// With review #1/#11 the notice on its way is said on the new call, but a swap inside the wait skipped end(cause:):
    /// the mic was already closed, so the conversation sat in standby until the warm timeout instead of ending. The wait
    /// now belongs to the conversation: the notice is said on the new call, then the conversation ends.
    func testTheEndingWaitSurvivesARenewalSwap() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        readyNextCall(h)
        h.conversation.handle(directive: .notice(PhoneNotice(id: "thermal", channel: .failed, phoneText: "Glasses are hot.",
                                                             spoken: "A synthetic ending line.")))
        XCTAssertTrue(h.tools.phoneLineInFlight, "the ending notice is on its way")
        h.conversation.handle(directive: .endConversation(.thermal))
        XCTAssertEqual(h.records("conv_end_after_notice").count, 1, "the end waits for the notice")
        XCTAssertFalse(h.conversation.gate.isOpen)
        h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
        XCTAssertNotNil(swapRecord(h))
        XCTAssertEqual(h.tools.owedScriptedReasons, ["notice:thermal"], "owed again on the new call (review #1, #11)")
        h.tick()
        XCTAssertEqual(h.instructions(h.creates.last)?.contains("A synthetic ending line."), true, "said on the new call")
        h.server(.responseCreated(responseId: "resp_end", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
        h.server(.outputTranscriptDelta(responseId: "resp_end", delta: "A synthetic ending line."))
        h.server(.responseDone(responseId: "resp_end", status: "completed", functionCalls: []))
        try? await Task.sleep(nanoseconds: 1_300_000_000)   // the wait settles 0.8 s after it began, once nothing plays
        XCTAssertEqual(h.conversation.phase, .ended(.thermal), "the conversation ends once the notice was said")
        XCTAssertEqual(h.records("conv_session_end").last?.data["reason"]?.stringValue, "thermal")
    }

    /// Renewal skeptic: the camera announce wait ("Allow the camera on your phone, in Meta AI." plays, bounded, before
    /// Meta AI is asked) stopped on the call generation too, so a renewal swap during it reset the flow and Meta AI was
    /// never asked. It now belongs to the conversation: the ask line is said on the new call, then Meta AI is asked.
    func testTheCameraAnnounceWaitSurvivesARenewalSwap() async {
        let h = R2Harness()
        await h.start()
        defer { h.cleanUp() }
        readyNextCall(h)
        h.conversation.addOns.cameraWanted = { true }
        h.conversation.lookRouteAllowed = { _ in true }
        h.conversation.startCameraFlow(question: "what am I looking at", announce: true, source: "voice")
        XCTAssertEqual(h.conversation.addOns.camera.phase, .announcing)
        XCTAssertTrue(h.tools.phoneLineInFlight, "the ask line is on its way")
        h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
        XCTAssertEqual(h.tools.owedScriptedReasons, ["camera_perm"], "owed again on the new call (review #1, #11)")
        h.tick()
        XCTAssertEqual(h.instructions(h.creates.last)?.contains(CameraPermissionFlow.askLine), true, "said on the new call")
        h.server(.responseCreated(responseId: "resp_cam", metadata: [ScriptedLine.metadataKey: lastLineTag(h)]))
        h.server(.outputTranscriptDelta(responseId: "resp_cam", delta: CameraPermissionFlow.askLine))
        h.server(.responseDone(responseId: "resp_cam", status: "completed", functionCalls: []))
        try? await Task.sleep(nanoseconds: 900_000_000)   // the wait polls every 0.1 s after its first 0.5 s
        XCTAssertTrue(h.records("camera_perm_flow").contains { $0.data["phase"]?.stringValue == "request" },
                      "Meta AI is asked once the line has played")
    }

    // MARK: r2 follow-up: requests for quiet in other words (review #8, must-fix)

    /// Requests for quiet in the wearer's words and in the other usual ones, through the real decline path. The model
    /// obeys the block's quiet rule and declines; the override must never answer them after all (Aster used to cut in
    /// 1.5-3 s later, into the silence it was asked for), named or not, in a Talk window or not. Named requests to stop
    /// are also the phone's Stop. The same words around a real request are still answered after all, once.
    func testRequestsForQuietInOtherWordsAreHonouredSilentlyThroughTheDeclinePath() async {
        let quiet: [(said: String, talk: Bool, stop: Bool)] = [
            ("Aster, can you be quiet for a sec", false, true), ("Give me a minute.", true, false),
            ("Not right now, Aster.", false, true), ("Stop talking, please.", true, true), ("Aster, enough.", false, true),
            ("Aster, pipe down.", false, true), ("Aster, zip it.", false, true), ("Aster, enough of that.", false, true),
            ("Aster, that's enough talking.", false, true), ("Aster, I need a minute.", false, false),
            ("Aster, one minute.", false, false), ("Pipe down, please.", true, false),
        ]
        for (n, q) in quiet.enumerated() {
            let h = R2Harness()
            await h.start(talkWindow: q.talk)
            h.wearerTurn(item: "item_Q\(n)", response: "resp_Q\(n)", transcript: q.said)
            let stop = h.records("voice_cmd").last { $0.data["command"]?.stringValue == "stop" }
            XCTAssertEqual(stop != nil, q.stop, "the phone's Stop only for a request to stop: " + q.said)
            h.declined(response: "resp_Q\(n)")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(h.records("side_talk_override").isEmpty, q.said)
            XCTAssertFalse(h.sent.contains(.userText(AddressingRules.overrideNote)), q.said)
            XCTAssertTrue(h.creates.isEmpty, "silence: " + q.said)
            if !q.stop { XCTAssertEqual(h.records("side_talk_declined").last?.data["asks_quiet"], .bool(true), q.said) }
            h.cleanUp()
        }
        for (n, said) in ["Aster, enough of that, what's the weather tomorrow?", "Aster, one minute, how far is the station?"]
            .enumerated() {
            let h = R2Harness()
            await h.start()
            h.wearerTurn(item: "item_R\(n)", response: "resp_R\(n)", transcript: said)
            h.declined(response: "resp_R\(n)")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, "named", said)
            XCTAssertEqual(h.records("side_talk_declined").last?.data["asks_quiet"], .bool(false), said)
            XCTAssertEqual(h.sent.filter { $0 == .responseCreate(instructions: nil) }.count, 1, "answered once: " + said)
            h.cleanUp()
        }
    }

    // MARK: r2 follow-up: the name first, without a comma (review #17, should-fix)

    /// A request that opens with the name and no comma ("Aster is the pharmacy open?", "Aster what's the time", "Aster can
    /// you…"), declined by the model, is still answered after all, once, in strict mode too (the name is all strict mode
    /// has). A statement about Aster in the same shape is a mention: its decline stands, nothing is said, and the turn stays
    /// side talk.
    func testANameFirstRequestWithoutACommaIsAnsweredAfterAllAndAStatementAboutAsterIsNot() async {
        let requests = ["Aster is the pharmacy open?", "Aster what's the time", "Aster can you…", "Aster can you check the trains?"]
        for strict in [false, true] {
            for (n, said) in requests.enumerated() {
                let h = R2Harness()
                h.conversation.experience.strictMode = strict
                await h.start()
                h.wearerTurn(item: "item_C\(n)", response: "resp_C\(n)", transcript: said)
                h.declined(response: "resp_C\(n)")
                try? await Task.sleep(nanoseconds: 100_000_000)
                XCTAssertEqual(h.records("side_talk_override").last?.data["why"]?.stringValue, "named", "strict \(strict): " + said)
                XCTAssertEqual(h.records("side_talk_declined").last?.data["vocative"], .bool(true), "strict \(strict): " + said)
                XCTAssertEqual(h.sent.filter { $0 == .responseCreate(instructions: nil) }.count, 1,
                               "strict \(strict): answered once: " + said)
                h.cleanUp()
            }
        }
        for (n, said) in ["Aster is the assistant in my glasses.", "Aster can tell you what this is."].enumerated() {
            let h = R2Harness()
            await h.start()
            h.conversation.addressing.reset()   // no follow-up window: nothing but the words decides
            h.wearerTurn(item: "item_M\(n)", response: "resp_M\(n)", transcript: said)
            h.declined(response: "resp_M\(n)")
            try? await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertTrue(h.records("side_talk_override").isEmpty, said)
            XCTAssertEqual(h.records("side_talk_declined").last?.data["vocative"], .bool(false), said)
            XCTAssertTrue(h.creates.isEmpty, "nothing is said: " + said)
            XCTAssertTrue(h.conversation.sideTalkItemIds.contains("item_M\(n)"), "still side talk: " + said)
            h.cleanUp()
        }
    }

    // MARK: r2 follow-up: the bare-name skeptic's should-fixes (review #6, #2)

    /// Bare-name skeptic, on review #6's order gap (the router's report decides a decline from the words already in the
    /// turn book): "Aster, off the record." or "Aster, forget everything" lands between the decline's response.done and
    /// the router's report of it. The words run the phone's act at once; the report then answered the same words as a
    /// named request (the note and a plain create), so Aster spoke a reply to a privacy command, and for "forget
    /// everything" could claim it forgot while the phone asks for confirmation. A memory act is the phone's own act in
    /// every decision: never answered out loud.
    func testAMemoryActWhoseWordsLandBeforeTheDeclineReportIsNeverAnsweredOutLoud() async {
        for said in ["Aster, off the record.", "Aster, forget everything"] {
            let h = R2Harness()
            await h.start()
            h.tools.memoryPath = .vault
            h.wearerTurn(item: "item_G", response: "resp_G", transcript: nil)
            h.declined(response: "resp_G")
            XCTAssertFalse(h.conversation.addressingBook.isPending("item_G"), "not reported by the router yet: " + said)
            h.server(.inputTranscriptCompleted(itemId: "item_G", transcript: said))
            try? await Task.sleep(nanoseconds: 100_000_000)
            let declined = h.records("side_talk_declined").last
            XCTAssertEqual(declined?.data["late"], .bool(false), "decided at the report, from the book's words: " + said)
            XCTAssertEqual(declined?.data["command"], .bool(true), "the phone's act: " + said)
            XCTAssertTrue(h.records("side_talk_override").isEmpty, said)
            XCTAssertFalse(h.sent.contains(.userText(AddressingRules.overrideNote)), said)
            XCTAssertTrue(h.creates.isEmpty, "nothing is said: " + said)
            if said.contains("record") { XCTAssertTrue(h.conversation.offRecord, "the phone's act ran") }
            h.cleanUp()
        }
    }

    /// Bare-name skeptic (review #2): the model declined the bare name itself ("Aster?" after a request that got no
    /// answer), so the name's turn was marked side talk. The rescue answers the earlier request in the name's turn but
    /// cleared only the request's mark: LookGuard reads the turn's own item (rule 4, `turnIsSideTalk`) and refused as not
    /// addressed any look the rescued request needed ("can you read this sign for me"). The name's turn is no longer side
    /// talk now; the model's decline of the note marks it again, and nothing is asked a second time.
    func testARescueAfterADeclinedBareNameLeavesTheNamesTurnForAster() async {
        let h = R2Harness()
        await startOutsideTheWindows(h)
        defer { h.cleanUp() }
        h.wearerTurn(item: "item_R", response: "resp_R", transcript: "can you read this sign for me")
        h.declined(response: "resp_R")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(h.records("side_talk_override").isEmpty, "the decline stands: no name, no Talk window")
        // "Aster?": the model declines it before its words land.
        h.wearerTurn(item: "item_N", response: "resp_N", transcript: nil)
        h.declined(response: "resp_N")
        try? await Task.sleep(nanoseconds: 100_000_000)
        h.server(.inputTranscriptCompleted(itemId: "item_N", transcript: "Aster?"))
        XCTAssertEqual(h.records("side_talk_command").last?.data["command"]?.stringValue, "attention")
        XCTAssertEqual(h.earcons.acks, 1, "the name's one ack")
        XCTAssertTrue(h.conversation.sideTalkItemIds.contains("item_N"), "the model declined the name")
        await waitOutTheRescueWait()
        let override = h.records("side_talk_override").last
        XCTAssertEqual(override?.data["why"]?.stringValue, "followed_by_bare_name")
        XCTAssertEqual(override?.data["item"]?.stringValue, "item_R")
        XCTAssertEqual(h.creates.count, 1, "the request is answered once")
        XCTAssertEqual(h.conversation.turnSpeechItemId, "item_N", "the answer runs in the name's turn")
        XCTAssertFalse(h.conversation.sideTalkItemIds.contains("item_N"),
                       "the name's turn is no longer side talk: LookGuard (rule 4) lets the answer look")
        XCTAssertFalse(h.conversation.sideTalkItemIds.contains("item_R"))
        XCTAssertTrue(h.conversation.turnAddressedByPolicy)
        // The model declines the note: the turn ends as side talk again, and nothing is asked a second time.
        h.server(.responseCreated(responseId: "resp_Q"))
        h.declined(response: "resp_Q")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(h.conversation.sideTalkItemIds.contains("item_N"), "a decline of the note marks it again")
        XCTAssertEqual(h.creates.count, 1, "never asked a second time")
        XCTAssertEqual(h.records("side_talk_override").count, 1)
    }

    /// Bare-name skeptic (review #2): the live strict block told the model "if their last request is still unanswered,
    /// answer it now" while the phone itself never answers the words before a bare name in strict mode. When the phone
    /// could not cut the model's reply to the name in time (its audio had started), the model answered an unnamed turn
    /// the strict rule says to leave alone (a cashier, a friend). The strict block sent to the call keeps r2's "Yes?"
    /// rule now, and the phone still adds nothing after the name; the default block, where the phone rescues too, keeps
    /// the rescue.
    func testStrictModeNeverAsksTheModelForTheRequestBeforeTheName() async {
        let base = "# Persona\nYou are Aster.\n\n# Addressing\nRespond when the user says \"Aster\"."
        func liveInstructions(_ h: R2Harness) -> String {
            h.conversation.baseInstructions = base
            h.conversation.lastContextKey = nil
            h.conversation.sendContextNow()
            let update = h.sent.last { $0.asJSON()["session"]?["instructions"] != nil }
            return update?.asJSON()["session"]?["instructions"]?.stringValue ?? ""
        }
        let h = R2Harness()
        h.conversation.experience.strictMode = true
        await startOutsideTheWindows(h)
        defer { h.cleanUp() }
        let strict = liveInstructions(h)
        XCTAssertTrue(strict.hasSuffix(AddressingRules.block(strict: true, precedence: false)))
        XCTAssertTrue(strict.contains("\nIf the user says only your name, say \"Yes?\" and nothing else.\n"))
        XCTAssertFalse(strict.contains("still unanswered"), "never asked to answer the words before the name")
        await declinedThenName(h, said: "how far is the station from here")
        await waitOutTheRescueWait()
        XCTAssertTrue(h.records("bare_name_rescue").isEmpty, "the phone agrees: nothing to point back to")
        XCTAssertFalse(h.sent.contains(.userText(AddressingRules.bareNameRescueNote)))
        XCTAssertTrue(h.creates.isEmpty, "nothing is said")
        let open = R2Harness()
        await startOutsideTheWindows(open)
        defer { open.cleanUp() }
        XCTAssertTrue(liveInstructions(open).contains(AddressingRules.bareNameRule),
                      "the default block keeps the rescue")
    }

    // MARK: r2 follow-up: off the record with the name elsewhere (review #18)

    /// "Okay Aster, off the record", "Hey Aster, off the record", "Off the record, Aster" and "Aster, go off the record"
    /// are said to Aster as plainly as "Aster, off the record.", but the phone knew only that exact form and the unnamed
    /// ones: nothing happened while the model may have said "Okay", and a decline of them was even answered after all as
    /// a named request. They take effect now at their words, answered or declined, outside any window; nothing is said
    /// for a decline, also when the words land after it. A colleague's unnamed, declined "This is off the record,
    /// please." still leaves the conversation on the record.
    func testOffTheRecordWithTheNameElsewhereTakesEffect() async throws {
        for said in ["Okay Aster, off the record.", "Hey Aster, off the record.", "Off the record, Aster.",
                     "Aster, go off the record."] {
            for declined in [false, true] {
                let h = R2Harness()
                let (history, _, _) = await onTheRecord(h)
                h.wearerTurn(item: "item_X", response: "resp_X", transcript: said)
                XCTAssertTrue(h.conversation.offRecord, "at its words: \(said) (declined: \(declined))")
                if declined {
                    h.declined(response: "resp_X")
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    XCTAssertEqual(h.records("side_talk_declined").last?.data["command"], .bool(true),
                                   "the phone's act: " + said)
                    XCTAssertTrue(h.records("side_talk_override").isEmpty, said)
                    XCTAssertTrue(h.creates.isEmpty, "nothing is said: " + said)
                } else {
                    h.server(.outputTranscriptDelta(responseId: "resp_X", delta: "Okay, off the record."))
                    h.server(.outputTranscriptDone(responseId: "resp_X", transcript: "Okay, off the record."))
                    h.server(.responseDone(responseId: "resp_X", status: "completed", functionCalls: []))
                }
                XCTAssertEqual(history.current?.lines.count, 0, "History holds nothing of this conversation: " + said)
                h.cleanUp()
            }
        }
        // The words land after the decline (r2's own path).
        let late = R2Harness()
        defer { late.cleanUp() }
        _ = await onTheRecord(late)
        late.wearerTurn(item: "item_X", response: "resp_X", transcript: nil)
        late.declined(response: "resp_X")
        try? await Task.sleep(nanoseconds: 100_000_000)
        late.server(.inputTranscriptCompleted(itemId: "item_X", transcript: "Okay Aster, off the record."))
        XCTAssertTrue(late.conversation.offRecord)
        XCTAssertTrue(late.records("side_talk_override").isEmpty)
        XCTAssertTrue(late.creates.isEmpty, "nothing is said")
        // A colleague's unnamed, declined line in the same words, outside any window: on the record.
        let side = R2Harness()
        defer { side.cleanUp() }
        let (history, _, _) = await onTheRecord(side)
        side.wearerTurn(item: "item_S", response: "resp_S", transcript: "This is off the record, please.")
        side.declined(response: "resp_S")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(side.conversation.offRecord)
        XCTAssertEqual(history.current?.lines.count, 2, "History keeps the conversation")
        XCTAssertTrue(side.records("side_talk_override").isEmpty)
        XCTAssertTrue(side.creates.isEmpty)
    }

    // MARK: r2 follow-up: the ask-again line never asks for a request the model already answered (review #9)

    /// Follow-up skeptic (review #9, should-fix): the model answered the wearer's addressed request with a lookup and no
    /// words (a silent quick_search: the Checking card is the cue, and ResponseOrdering never forces a preamble for it).
    /// The reply wait stays set while the lookup runs, so the renewal's floor is not free then and its swap is forced at
    /// the deadline; the lookup goes on, and its answer is said on the new call (`handOverToRenewedCall`). The swap read
    /// that wait as a request cut before its words and also said "Sorry, say that again?" (7603b05, d884c3a): the wearer
    /// heard that and then the answer, and might repeat the request and get the answer twice. A turn the model already
    /// answered (a sound, words or a real tool call) is never asked again, whether its words had landed or not; only the
    /// lookup's answer is said.
    func testASilentLookupRunningAtAForcedSwapIsNotAskedAgain() async {
        for transcriptLanded in [false, true] {
            let label = "transcript landed: \(transcriptLanded)"
            let h = R2Harness(quickStub: true)
            await h.start()
            readyNextCall(h)
            h.wearerTurn(item: "item_W", response: "resp_W",
                         transcript: transcriptLanded ? "how much is a flat white at Pret" : nil)
            XCTAssertTrue(h.conversation.turnAddressedByPolicy, "\(label): the follow-up window")
            let call = RealtimeFunctionCall(callId: "call_quick_w", name: "quick_search",
                                            arguments: #"{"query":"price of a Pret flat white","label":"Pret prices"}"#,
                                            itemId: "fc_w", responseId: "resp_W")
            h.server(.responseDone(responseId: "resp_W", status: "completed", functionCalls: [call]))
            let running = await waitUntil { !h.records("quick_start").isEmpty }
            XCTAssertTrue(running, "\(label): the lookup runs")
            XCTAssertNotNil(h.conversation.awaitingReplySince, "\(label): its answer is still owed")
            XCTAssertFalse(h.conversation.renewalFloorFree, "\(label): so the renewal swap is forced at its deadline")
            h.conversation.swapToRenewedCall(at: h.conversation.now, forced: true, why: "deadline")
            XCTAssertNotNil(swapRecord(h), label)
            XCTAssertNil(swapRecord(h)?.data["ask_again"], "\(label): the request was answered (its lookup runs)")
            XCTAssertFalse(resumeAsked(h), "\(label): nor is the new call asked to answer it again")
            XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty, "\(label): no \"Sorry, say that again?\" is owed")
            // The lookup's answer is said on the new call (the stub answers at once: in before the swap or just after,
            // as a result owed again or as a fresh one), and nothing else.
            h.passSpeechGrace()
            let said = await waitUntil(3) {
                h.tick(advancing: 0)
                return !h.creates.isEmpty
            }
            XCTAssertTrue(said, "\(label): the answer is said on the new call")
            let sent = h.records("tool_create_sent").compactMap { $0.data["origin"]?.stringValue }
            XCTAssertFalse(sent.contains(RenewalHandover.askAgainReason), "\(label): never \"Sorry, say that again?\"")
            XCTAssertEqual(h.creates.count, 1, "\(label): one create")
            XCTAssertTrue(["quick_result", "result_handover"].contains(sent.last ?? ""),
                          "\(label): the lookup's answer: \(sent)")
            h.cleanUp()
        }
    }

    // MARK: Wire (§1.4)

    func testEventEncoding() {
        let body = ScriptedLine.responseBody(instructions: "Say it", noContext: true, tag: "l3")
        XCTAssertEqual(String(decoding: RealtimeClientEvent.responseCreateBody(body).encoded(eventId: "e1"), as: UTF8.self),
                       #"{"event_id":"e1","response":{"input":[],"instructions":"Say it","metadata":{"aster_line":"l3"},"tool_choice":"none"},"type":"response.create"}"#)
        XCTAssertEqual(String(decoding: RealtimeClientEvent.responseCreate(instructions: "x").encoded(eventId: "e1"), as: UTF8.self),
                       #"{"event_id":"e1","response":{"instructions":"x"},"type":"response.create"}"#, "today's create unchanged")
        let created = RealtimeServerEvent.decode(Data(#"{"type":"response.created","response":{"id":"r9","metadata":{"aster_line":"l3","n":1}}}"#.utf8))
        XCTAssertEqual(created, .responseCreated(responseId: "r9", metadata: ["aster_line": "l3"]))
        XCTAssertEqual(created.logFields["aster_line"], .string("l3"))
        let plain = RealtimeServerEvent.decode(Data(#"{"type":"response.created","response":{"id":"r8"}}"#.utf8))
        XCTAssertEqual(plain, .responseCreated(responseId: "r8"))
    }
}
