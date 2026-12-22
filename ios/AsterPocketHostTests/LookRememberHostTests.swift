// S1023 fix backend-compat#0, skeptic's should-fix (coordinator decision a), HOSTED: the look tool's dispatch in the Debug
// app. With "Send things to memory" off a `look(purpose: remember)` takes no photo (the memory engine saves the card just
// shown, remember path C), so LookGuard's camera rules (no camera, glasses doffed, thermal, six looks in 10 minutes, the
// permission check) never refuse it: only off the record and memory off do, and memory off only when memory really is
// off (the controller's refusal had turned a ready engine's "no refusal" into "Memory is off"). With the importer on the
// camera rules apply as before. The realtime call is not connected and the vault is a fake. Synthetic text only;
// nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

private final class SilentTrack: CaptureTrackControl {
    var captureEnabled = false
    func setCaptureEnabled(_ enabled: Bool) { captureEnabled = enabled }
}

private final class SilentEarcons: EarconPlaying {
    func play(_ earcon: Earcon) {}
    func playFaultClose() {}
}

/// Commits every save as a plain fact (the engine's own rules decide whether to save).
@MainActor
private final class CardVault: MemoryVaultAccess {
    var state: MemoryVaultState = .ready
    var records: [MemoryRecord] = []
    var persons: [MemoryPerson] = []
    var ids = MemoryShortIds()
    var saved: [MemorySaveRequest] = []

    func record(id: UUID) -> MemoryRecord? { records.first { $0.id == id } }
    func record(alias: String) -> MemoryRecord? { ids.id(for: alias).flatMap(record(id:)) }
    func alias(for id: UUID) -> String { ids.alias(for: id) }
    func recall(_ query: MemoryRecallQuery) -> MemoryRecallResult { MemoryRecallResult() }
    func pinned() -> [MemoryRecord] { [] }
    func lensItem(_ record: MemoryRecord) -> MemoryItem { MemoryItem(id: alias(for: record.id), fact: record.text, savedAt: nil) }
    func save(_ request: MemorySaveRequest) async -> MemorySaveOutcome {
        saved.append(request)
        let now = Date()
        let r = MemoryRecord(id: UUID(), kind: .fact, text: request.text, subject: nil, sealedSpans: [], isPrivate: false,
                             pinned: false, personId: nil, place: nil, createdAt: now, updatedAt: now, dateUnknown: false,
                             timeZone: "UTC", expiresAt: nil, source: request.source, consentSurface: .lens, version: 1)
        records.append(r)
        return .saved(r, replaced: nil)
    }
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
final class LookRememberHostTests: XCTestCase {
    private let baseURL = URL(string: "https://stub.aster.invalid/")!
    private let card = "Flat white 3.40 at Kiln Coffee"

    /// A live, camera-on session on the vault path with automatic memory, where every camera rule would refuse a look:
    /// no camera in the simulator (rule 1), glasses doffed (6), six looks in the last 10 minutes (7), thermal critical (8).
    private func conversation(importer: Bool) -> (ConversationController, CardVault) {
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: baseURL.absoluteString)
        let api = AsterAPI(baseURL: baseURL, testDevice: device, session: URLSession(configuration: .ephemeral))
        let probeDir = FileManager.default.temporaryDirectory.appendingPathComponent("look-host-\(UUID().uuidString)")
        let probe = ProbeLog(directory: probeDir)
        let c = ConversationController(realtime: RealtimeClient(), audio: AudioRoute(), lens: LensDisplay(),
                                       tools: ToolRouter(api: api), speech: SpeechSource(), api: api, log: probe)
        c.micGate = MicGate(track: SilentTrack(), earcons: SilentEarcons())
        c.phase = .live
        c.channelOpen = true
        let vault = CardVault()
        let engine = MemoryConversation(vault: vault)
        engine.host = c.tools
        engine.intentWaitSeconds = 0
        c.tools.memoryPath = .vault
        c.tools.memoryEngine = engine
        var options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1, memoryV2: true)
        options.memoryAuto = true
        options.cameraEnabled = true
        c.options = options
        var x = c.experience
        x.flagMemoryVault = true
        x.memoryEnabled = true
        x.glassesCamera = true
        x.flagGlassesCamera = true
        x.flagMemoryImport = importer
        c.experience = x   // pushes the engine's settings (auto mode, look in session, document import)
        c.lookDeviceState = { LookDeviceSnapshot(don: "doffed", hinge: "open", thermal: "critical", battery: 80) }
        let t = c.now
        c.lookStarts = (1...6).map { t - Double($0) * 30 }
        c.lastShownCard = MemoryUtterance(text: card, at: t - 12)
        c.addressedUtterances = [MemoryUtterance(text: "Aster, save that", at: t)]
        return (c, vault)
    }

    private func lookRemember(_ c: ConversationController) async -> JSONValue {
        let call = RealtimeFunctionCall(callId: "call_look_remember", name: "look",
                                        arguments: #"{"question":"save that","purpose":"remember"}"#, itemId: nil, responseId: nil)
        return await c.toolRouterLook(call, origin: .wearerVoice).output
    }

    func testImporterOffCardSaveIsNotRefusedByTheCameraRules() async {
        let (c, vault) = conversation(importer: false)
        // The session as set up: memory on, the vault path with an engine that refuses nothing, the importer off. (The
        // controller used to turn that engine's "no refusal" into "Memory is off".)
        XCTAssertTrue(c.experience.memoryEnabled)
        XCTAssertNotNil(c.tools.vaultEngine)
        XCTAssertNil(c.tools.vaultEngine?.modeRefusal())
        XCTAssertFalse(c.experience.flagMemoryImport)
        let out = await lookRemember(c)
        XCTAssertNotEqual(out["status"]?.stringValue, "refused", "a save that takes no photo met the camera rules: \(out)")
        XCTAssertEqual(out["status"]?.stringValue, "saved", "\(out)")
        XCTAssertEqual(vault.saved.map(\.text), [card], "the card's exact text")
        XCTAssertEqual(vault.saved.first?.source, .saveThat)
        XCTAssertEqual(c.lookStarts.count, 6, "no look was started or counted")
        XCTAssertNil(c.look)
    }

    func testImporterOffCardSaveStillRefusesOffTheRecordAndMemoryOff() async {
        let (offRecord, offRecordVault) = conversation(importer: false)
        offRecord.setOffRecord(true)
        let refusedOffRecord = await lookRemember(offRecord)
        XCTAssertEqual(refusedOffRecord, LookRemember.failedOutput(LookRememberLine.offRecord))
        XCTAssertTrue(offRecordVault.saved.isEmpty)

        let (memoryOff, memoryOffVault) = conversation(importer: false)
        var x = memoryOff.experience
        x.memoryEnabled = false
        memoryOff.experience = x
        let refusedMemoryOff = await lookRemember(memoryOff)
        XCTAssertEqual(refusedMemoryOff, LookRemember.failedOutput(LookRememberLine.memoryOff))
        XCTAssertTrue(memoryOffVault.saved.isEmpty)
    }

    /// With "Send things to memory" on, `purpose: remember` takes a photo: every camera rule still applies before it.
    func testWithTheImporterOnTheCameraRulesStillRefuse() async {
        let (c, vault) = conversation(importer: true)
        let out = await lookRemember(c)
        XCTAssertEqual(out["status"]?.stringValue, "refused", "\(out)")
        XCTAssertTrue(vault.saved.isEmpty)
    }
}
