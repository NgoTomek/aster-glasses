// s1025 r2 Task B (25 Oct glasses test): the hosted harness for the audio, lens and phone-line fixes. The REAL
// ConversationController, ToolRouter and LensController run inside the Debug app; the realtime client records what the
// app sends (`debugSentEventsForTests`) and server events are synthetic. Synthetic text and timings only; no wearer or
// Aster words from any log. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

final class R2BSilentTrack: CaptureTrackControl {
    var captureEnabled = false
    func setCaptureEnabled(_ enabled: Bool) { captureEnabled = enabled }
}

final class R2BEarcons: EarconPlaying {
    private(set) var played: [Earcon] = []
    func play(_ earcon: Earcon) { played.append(earcon) }
    func playFaultClose() {}
}

@MainActor
final class R2BHarness {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2b-host-\(UUID().uuidString)")
    let log: ProbeLog
    let realtime = RealtimeClient()
    let tools: ToolRouter
    let display: LensDisplay
    let lens: LensController
    let conversation: ConversationController
    let earcons = R2BEarcons()
    private var lensPump: Task<Void, Never>?

    /// `lensLog`: LensController logs to this harness's log (`records`) instead of the shared one.
    init(quickStub: URLProtocol.Type? = nil, lensLog: Bool = false) {
        log = ProbeLog(directory: dir)
        let base = URL(string: "https://stub.aster.invalid/")!
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: base.absoluteString)
        let config = URLSessionConfiguration.ephemeral
        if let quickStub { config.protocolClasses = [quickStub] }
        let api = AsterAPI(baseURL: base, testDevice: device, session: URLSession(configuration: config))
        display = LensDisplay()
        display.debugAcceptSendsForTests = true
        lens = LensController(display: display, log: lensLog ? log : .shared)
        tools = ToolRouter(api: api, log: log)
        conversation = ConversationController(realtime: realtime, audio: AudioRoute(), lens: LensDisplay(), tools: tools,
                                              speech: SpeechSource(), api: api, log: log)
        realtime.debugSentEventsForTests = []
        conversation.earcons = earcons
        conversation.micGate = MicGate(track: R2BSilentTrack(), earcons: earcons)
        conversation.lensController = lens
        conversation.phase = .live
        conversation.channelOpen = true
    }

    /// The display up and the mic open by a deliberate Talk; Aster has spoken since (the follow-up window is open).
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

    func cleanUp() {
        lensPump?.cancel()
        try? FileManager.default.removeItem(at: dir)
    }

    /// LensController's events reach the conversation as AppModel routes them.
    func pumpLensEvents() {
        let events = lens.events
        lensPump = Task { @MainActor [weak self] in
            for await event in events {
                guard let self else { return }
                self.conversation.handle(lensEvent: event)
            }
        }
    }

    func server(_ event: RealtimeServerEvent) {
        conversation.handle(update: .server(event, receivedMonoNs: ProbeClock.monoNs()))
    }

    var sent: [RealtimeClientEvent] { realtime.debugSentEventsForTests ?? [] }
    var creates: [RealtimeClientEvent] { sent.filter { $0.type == "response.create" } }
    var cancels: [RealtimeClientEvent] { sent.filter { $0.type == "response.cancel" } }
    var injected: [String] {
        sent.compactMap { if case .userText(let text) = $0 { return text } else { return nil } }
    }

    func records(_ ev: String) -> [ProbeRecord] { log.tail(limit: 800).filter { $0.ev == ev } }

    /// The router's clock moves by `seconds` and it ticks once.
    func tick(advancing seconds: Double = 0.1) {
        tools.debugClockOffsetForTests += seconds
        tools.tick()
    }

    func instructions(_ event: RealtimeClientEvent?) -> String? {
        switch event {
        case .responseCreateBody(let body)?: return body["instructions"]?.stringValue
        case .responseCreate(let i)?: return i
        default: return nil
        }
    }

    /// The wearer's turn as the transcript left it: its item is the current input item and its words landed.
    func wearerSaid(_ text: String, item: String) {
        let t = conversation.now
        conversation.turnStartedAt = t - 1
        conversation.currentInputItemId = item
        conversation.currentTurnUtterance = (text, t, item)
        conversation.turnSpeechEndedAt = t - ResultFloor.speechGrace - 0.1
    }

    /// Waits (real time, at most `seconds`) until `condition` holds, ticking the router.
    func wait(seconds: Double = 8, until condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline {
            tools.tick()
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func settle(_ seconds: Double = 0.15) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}
