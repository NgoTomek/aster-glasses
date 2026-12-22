// s1023 journal J1/J2/J7, HOSTED: the real HistoryStore, ConversationController, ToolRouter and a temporary ProbeLog drive
// the journal (Conversation/ConversationJournal.swift) into a temporary folder. Critique C5, C12, C16 and C19 are pinned
// here. The realtime call is not connected; server events are fed to the controller directly. Synthetic text only;
// nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

private final class JournalSilentTrack: CaptureTrackControl {
    var captureEnabled = false
    func setCaptureEnabled(_ enabled: Bool) { captureEnabled = enabled }
}

private final class JournalSilentEarcons: EarconPlaying {
    func play(_ earcon: Earcon) {}
    func playFaultClose() {}
}

@MainActor
final class ConversationJournalHostTests: XCTestCase {
    private func tempDir(_ name: String) -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("journal-host-\(name)-\(UUID().uuidString)",
                                                                                isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeJournal(log: ProbeLog? = nil) -> (ConversationJournal, URL) {
        let dir = tempDir("conversations")
        let journal = ConversationJournal(directory: dir, log: log)
        journal.enabled = true
        return (journal, dir)
    }

    private func makeHistory(_ journal: ConversationJournal) -> HistoryStore {
        let history = HistoryStore(directory: tempDir("history"), retention: .all)
        history.journal = journal
        return history
    }

    private func makeConversation(history: HistoryStore, tools: ToolRouter? = nil) -> ConversationController {
        let api = AsterAPI(tokenStore: DeviceTokenStore(service: "app.aster.pocket.hosttests", account: "journal"))
        let conversation = ConversationController(realtime: RealtimeClient(), audio: AudioRoute(), lens: LensDisplay(),
                                                  tools: tools ?? ToolRouter(api: api), speech: SpeechSource(), api: api)
        conversation.micGate = MicGate(track: JournalSilentTrack(), earcons: JournalSilentEarcons())
        conversation.history = history
        return conversation
    }

    private func files(_ dir: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { JournalFileName.parse($0.lastPathComponent) != nil }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func file(_ dir: URL, _ id: UUID) -> URL? {
        files(dir).first { $0.lastPathComponent.hasSuffix(JournalFileName.id8(id) + ".jsonl") }
    }

    private func records(_ url: URL?) -> [JournalFields] {
        guard let url, let data = try? Data(contentsOf: url) else { return [] }
        return data.split(separator: 0x0A).compactMap { JSONValue.decode(Data($0))?.objectValue }
    }

    private func text(_ url: URL?) -> String {
        guard let url, let data = try? Data(contentsOf: url) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private func types(_ url: URL?) -> [String] { records(url).compactMap { $0["t"]?.stringValue } }

    private func send(_ conversation: ConversationController, _ event: RealtimeServerEvent) {
        conversation.handle(update: .server(event, receivedMonoNs: ProbeClock.monoNs()))
    }

    // MARK: History drives the journal

    func testHistoryLifecycleDrivesTheJournal() throws {
        let (journal, dir) = makeJournal()
        let history = makeHistory(journal)
        history.begin()
        let id = try XCTUnwrap(history.currentId)
        history.appendCard(kind: "fact", summary: "1.2 km · Station", sent: true)
        history.appendSources([HistorySourceLink(title: "Maps", url: "https://maps.example.com/route")])
        history.end()
        journal.store.drain()
        XCTAssertEqual(types(file(dir, id)), ["header", "card", "sources", "end"])
        XCTAssertEqual(records(file(dir, id)).first?["conversation"]?.stringValue, id.uuidString, "the History id")
        history.delete(id)
        journal.store.drain()
        XCTAssertNil(file(dir, id), "History delete removes the journal file")
        history.begin()
        history.end()
        history.begin()
        history.end()
        journal.store.drain()
        XCTAssertEqual(files(dir).count, 2)
        history.deleteAll()
        journal.store.drain()
        XCTAssertTrue(files(dir).isEmpty, "Clear all")
    }

    func testForgetThisConversationStartsANewFile() throws {
        let (journal, dir) = makeJournal()
        let history = makeHistory(journal)
        let conversation = makeConversation(history: history)
        conversation.conversationOpen = true
        history.begin()
        let first = try XCTUnwrap(history.currentId)
        journal.wearer("the first conversation's line", item: nil, current: true, turnAddressed: true, answered: false,
                       sideTalk: false, memo: false)
        conversation.forgetThisConversation()
        let second = try XCTUnwrap(history.currentId)
        XCTAssertNotEqual(first, second)
        journal.wearer("a line after the forget", item: nil, current: true, turnAddressed: true, answered: false,
                       sideTalk: false, memo: false)
        history.end()
        journal.store.drain()
        XCTAssertNil(file(dir, first))
        let recs = records(file(dir, second))
        XCTAssertEqual(recs.first?["after"], "forget_conversation")
        XCTAssertEqual(recs.compactMap { $0["text"]?.stringValue }, ["a line after the forget"])
    }

    /// Critique C12: "forget this conversation" while off the record keeps the new History id off the record.
    func testForgetThisConversationWhileOffTheRecordKeepsTheNewOneOff() throws {
        let (journal, dir) = makeJournal()
        let history = makeHistory(journal)
        let conversation = makeConversation(history: history)
        journal.offRecordNow = { [weak conversation] in conversation?.offRecord ?? false }
        conversation.conversationOpen = true
        history.begin()
        conversation.setOffRecord(true)
        conversation.forgetThisConversation()
        let second = try XCTUnwrap(history.currentId)
        journal.wearer("still off the record", item: nil, current: true, turnAddressed: true, answered: false,
                       sideTalk: false, memo: false)
        history.end()
        journal.store.drain()
        XCTAssertEqual(types(file(dir, second)), ["header", "off_record", "end"])
        XCTAssertFalse(text(file(dir, second)).contains("still off"))
    }

    func testAnEmptyAbandonedConversationLeavesNoFile() async throws {
        let (journal, dir) = makeJournal()
        let history = makeHistory(journal)
        history.begin()
        let id = try XCTUnwrap(history.currentId)
        // abandonStart / failStart: an empty conversation is deleted, nothing begins in its place.
        history.delete(id)
        journal.store.drain()
        XCTAssertTrue(files(dir).isEmpty)
        // The next conversation is a new Talk: always a later main-actor turn than the delete (only "forget this
        // conversation" deletes and begins in one turn, testForgetThisConversationStartsANewFile).
        try await Task.sleep(nanoseconds: 50_000_000)
        history.begin()
        let next = try XCTUnwrap(history.currentId)
        history.end()
        journal.store.drain()
        XCTAssertNil(records(file(dir, next)).first?["after"], "a later conversation is not a continuation")
    }

    // MARK: Probe observer (critique C16)

    func testProbeObserverMirrorsSessionEventsInOrder() throws {
        let probe = ProbeLog(directory: tempDir("probe"))
        // In the app the shared log has its boot run long before the journal is wired (AppModel.init).
        probe.log("app_launch")
        let (journal, dir) = makeJournal(log: probe)
        journal.attach(to: probe)
        let history = makeHistory(journal)
        history.begin()
        let id = try XCTUnwrap(history.currentId)
        probe.log("conv_session_start", data: ["cfg": "C1", "model": "mini", "vad": "semanticAuto", "source": "phoneApp"])
        probe.log("conv_connected", data: ["kind": "cold", "limit_s": 900, "call_id": "rtc_fx", "route": ["mode": "x"]])
        journal.aster("Hello.", response: "resp_1", textOnly: false)
        probe.log("audio_levels", data: ["in": 0.2])
        probe.log("conv_session_end", data: ["reason": "userVoice", "duration_s": 12.0, "turns": 2])
        history.end()
        journal.store.drain()
        let recs = records(file(dir, id))
        XCTAssertEqual(recs.map { ($0["t"]?.stringValue ?? "") + ":" + ($0["ev"]?.stringValue ?? "") },
                       ["header:", "event:conv_session_start", "event:conv_connected", "aster:", "event:conv_session_end", "end:"])
        let connected = recs.first { $0["ev"] == "conv_connected" }
        XCTAssertNil(connected?["data"]?["call_id"])
        XCTAssertNil(connected?["data"]?["route"])
        XCTAssertNotNil(connected?["pseq"]?.intValue, "a pointer back to the probe record")
        XCTAssertEqual(recs.first?["run"]?.stringValue, probe.currentRunId)
        // The journal's own probe events went to the probe log (no deadlock, critique C16a) and never into the journal.
        XCTAssertFalse(text(file(dir, id)).contains("journal_"))
        probe.flush()
        let probeText = try String(contentsOf: XCTUnwrap(probe.exportURL()), encoding: .utf8)
        XCTAssertTrue(probeText.contains("\"journal_begin\""))
        XCTAssertTrue(probeText.contains("\"journal_end\""))
    }

    // MARK: Turns, tools, results

    func testControllerTurnEventsReachTheJournal() async throws {
        let (journal, dir) = makeJournal()
        let history = makeHistory(journal)
        let conversation = makeConversation(history: history)
        conversation.phase = .live
        conversation.channelOpen = true
        _ = conversation.gate.open(.userTalk)
        history.begin()
        let id = try XCTUnwrap(history.currentId)
        send(conversation, .speechStarted(itemId: "item_1", audioStartMs: 0))
        send(conversation, .speechStopped(itemId: "item_1", audioEndMs: 900))
        send(conversation, .inputTranscriptCompleted(itemId: "item_1", transcript: "how much is a flat white"))
        send(conversation, .responseCreated(responseId: "resp_1"))
        send(conversation, .outputTranscriptDelta(responseId: "resp_1", delta: "About four pounds."))
        send(conversation, .outputTranscriptDone(responseId: "resp_1", transcript: "About four pounds."))
        send(conversation, .responseDone(responseId: "resp_1", status: "completed", functionCalls: []))
        // Side talk: answered with wait_for_user; its transcript lands after response.done.
        send(conversation, .speechStarted(itemId: "item_2", audioStartMs: 2_000))
        send(conversation, .speechStopped(itemId: "item_2", audioEndMs: 2_900))
        send(conversation, .responseCreated(responseId: "resp_2"))
        send(conversation, .responseDone(responseId: "resp_2", status: "completed", functionCalls: [
            RealtimeFunctionCall(callId: "call_w", name: "wait_for_user", arguments: "{}", itemId: nil, responseId: "resp_2"),
        ]))
        send(conversation, .inputTranscriptCompleted(itemId: "item_2", transcript: "sorry, I was talking to my friend"))
        try? await Task.sleep(nanoseconds: 200_000_000)
        history.end()
        journal.store.drain()
        let recs = records(file(dir, id))
        let you = recs.filter { $0["t"] == "you" }
        XCTAssertEqual(you.map { $0["item"] }, ["item_1", "item_2"])
        XCTAssertEqual(you.last?["side_talk"], .bool(true), "kept (History drops it), flagged")
        XCTAssertEqual(recs.first { $0["t"] == "aster" }?["text"], "About four pounds.")
        let responses = recs.filter { $0["t"] == "response" }
        XCTAssertEqual(responses.first?["answered"], .bool(true))
        XCTAssertEqual(responses.last?["side_talk"], .bool(true))
        XCTAssertEqual(history.conversations.first?.lines.filter { $0.speaker == .you }.count, 1,
                       "History keeps only the answered line")
    }

    /// Critique C5: off the vault path the controller ignores "off the record"; the journal does not.
    func testVoiceOffTheRecordOffTheVaultPathTakesTheJournalOffTheRecord() throws {
        let (journal, dir) = makeJournal()
        let history = makeHistory(journal)
        let conversation = makeConversation(history: history)
        journal.memoryOnVault = { [weak conversation] in conversation?.memoryOnVault ?? false }
        XCTAssertFalse(conversation.memoryOnVault)
        conversation.phase = .live
        conversation.channelOpen = true
        _ = conversation.gate.open(.userTalk)
        history.begin()
        let id = try XCTUnwrap(history.currentId)
        send(conversation, .speechStarted(itemId: "item_1", audioStartMs: 0))
        send(conversation, .inputTranscriptCompleted(itemId: "item_1", transcript: "Aster, off the record"))
        send(conversation, .speechStarted(itemId: "item_2", audioStartMs: 3_000))
        send(conversation, .inputTranscriptCompleted(itemId: "item_2", transcript: "my plans for the weekend"))
        history.end()
        journal.store.drain()
        XCTAssertEqual(types(file(dir, id)), ["header", "off_record", "end"])
        XCTAssertEqual(records(file(dir, id)).first { $0["t"] == "off_record" }?["source"], "voice_no_vault")
        XCTAssertFalse(text(file(dir, id)).contains("weekend"))
    }

    func testQuickSearchCallAndResultAreJournaled() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubQuickURLProtocol.self]
        let baseURL = URL(string: "https://stub.aster.invalid/")!
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: baseURL.absoluteString)
        let api = AsterAPI(baseURL: baseURL, testDevice: device, session: URLSession(configuration: config))
        let tools = ToolRouter(api: api)
        let (journal, dir) = makeJournal()
        tools.journal = journal
        let history = makeHistory(journal)
        let conversation = makeConversation(history: history, tools: tools)
        let display = LensDisplay()
        display.debugAcceptSendsForTests = true
        conversation.lensController = LensController(display: display)
        conversation.phase = .live
        conversation.channelOpen = true
        history.begin()
        let id = try XCTUnwrap(history.currentId)
        tools.handleCompleted([RealtimeFunctionCall(callId: "call_quick_j", name: "quick_search",
                                                    arguments: #"{"query":"price of a Pret flat white","label":"Pret prices"}"#,
                                                    itemId: nil, responseId: "resp_q")],
                              responseHadAudio: false)
        let deadline = Date().addingTimeInterval(8)
        while !records(file(dir, id)).contains(where: { $0["t"] == "result" }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
            journal.store.drain()
        }
        let recs = records(file(dir, id))
        let tool = try XCTUnwrap(recs.first { $0["t"] == "tool" })
        XCTAssertEqual(tool["name"], "quick_search")
        XCTAssertEqual(tool["args"]?["query"], "price of a Pret flat white")
        XCTAssertEqual(tool["out"]?["status"], "started")
        let result = try XCTUnwrap(recs.first { $0["t"] == "result" })
        XCTAssertEqual(result["call"], "call_quick_j")
        XCTAssertEqual(result["answer"], "A Pret flat white is £3.95 in London.")
        XCTAssertEqual(result["fact"]?["value"], "£3.95")
        history.end()
        journal.store.drain()
    }

    /// Quality 25 Oct r3 follow-up (the privacy check's should-fix 1), through the REAL router and controller: the
    /// response the router asks for to deliver a result is tied to that result's call in the journal
    /// (`ToolRouter.noteResponseCreated` → `responseDelivers`), so the model's show_card in the delivery of a search that
    /// "Keep that private." made private is written [private], where it went in clear (the response answers no item).
    func testTheRouterTiesTheResponseThatDeliversAResultToItsCall() async throws {
        let h = R2BHarness()
        await h.start()
        defer { h.cleanUp() }
        let (journal, dir) = makeJournal()
        h.tools.journal = journal
        let id = UUID()
        journal.historyBegan(id, at: Date())
        func said(_ text: String, item: String) {
            journal.wearer(text, item: item, current: true, turnAddressed: true, answered: true, sideTalk: false, memo: false)
        }
        func called(_ name: String, _ callId: String, _ arguments: String, response: String) {
            journal.tool(RealtimeFunctionCall(callId: callId, name: name, arguments: arguments, itemId: nil,
                                              responseId: response), output: ["status": "started"], ms: 2, muted: false)
        }
        said("Is the walk-in clinic on Harbour Road open on Sundays?", item: "item_c")
        called("quick_search", "call_c", #"{"query":"walk-in clinic Harbour Road Sunday opening hours"}"#, response: "resp_c")
        said("Keep that private.", item: "item_k")
        h.tools.requestResponse(reason: "quick_result", instructions: nil,
                                delivery: ResultDelivery(kind: .quick, callId: "call_c", query: "walk-in clinic Harbour Road"))
        XCTAssertEqual(h.creates.count, 1, "the delivery's create")
        h.server(.responseCreated(responseId: "resp_d"))
        called("show_card", "call_s", #"{"kind":"fact","value":"10:00–16:00","label":"Harbour Road walk-in clinic"}"#,
               response: "resp_d")
        journal.historyEnded(id, at: Date())
        journal.store.drain()
        let card = try XCTUnwrap(records(file(dir, id)).first { $0["call"] == "call_s" })
        XCTAssertEqual(card["private"], .bool(true), "the delivery's own call")
        let body = text(file(dir, id))
        for gone in ["Harbour", "clinic", "10:00"] { XCTAssertFalse(body.contains(gone), gone) }
    }

    /// Off the record the glue still claims the response, so a slow call of it (here a picture) that finishes after the
    /// next conversation began is not written into that one.
    func testASlowCallOfAnOffTheRecordConversationStaysOutOfTheNextFile() throws {
        let (journal, dir) = makeJournal()
        let history = makeHistory(journal)
        history.begin()
        history.setOffRecord()
        let slow = RealtimeFunctionCall(callId: "call_pic", name: "show_image", arguments: #"{"query":"the old harbour wall"}"#,
                                        itemId: nil, responseId: "resp_off")
        journal.responseDone(id: "resp_off", status: "completed", reason: nil, origin: "voice", item: nil, answered: true,
                             sideTalk: false, hadAudio: false, calls: [slow], replyText: "")
        history.end()
        history.begin()
        let next = try XCTUnwrap(history.currentId)
        journal.tool(slow, output: ["shown": true], ms: 2_400, muted: true)
        history.end()
        journal.store.drain()
        XCTAssertFalse(text(file(dir, next)).contains("harbour"))
        XCTAssertEqual(types(file(dir, next)), ["header", "end"])
    }

    // MARK: Backfill (J3)

    /// The pass follows the vault's unlock at once, before the debounced vault snapshot: it masks with the vault's sealed
    /// values as they are when it starts (this value has no trigger word, so only the vault knows it).
    func testBackfillMasksWithTheVaultsSealedValues() throws {
        let (journal, dir) = makeJournal()
        let now = Date()
        let note = MemoryRecord(id: UUID(), kind: .fact, text: "Bike lock code is Q7-Kestrel", subject: nil,
                                sealedSpans: [SealedSpan(start: 18, end: 28, rule: "S-code")], isPrivate: true, pinned: false,
                                personId: nil, place: nil, createdAt: now, updatedAt: now, dateUnknown: false,
                                timeZone: "UTC", expiresAt: nil, source: .voiceAsked, consentSurface: .lens, version: 1)
        journal.sealedSources = { JournalSealedSources(records: [note]) }
        // History is not wired to the journal here: its conversation exists only for the backfill to find.
        let history = HistoryStore(directory: tempDir("history"), retention: .all)
        history.begin()
        let id = try XCTUnwrap(history.currentId)
        history.append(.you, "is it Q7-Kestrel or the old one", addressed: true)
        history.end()
        journal.backfill(archive: nil, history: history)
        var url: URL?
        for _ in 0..<50 where url == nil {
            journal.store.drain()
            url = file(dir, id)
        }
        let body = text(try XCTUnwrap(url))
        XCTAssertFalse(body.contains("Kestrel"))
        XCTAssertTrue(body.contains(MemoryMasking.sealedToken))
    }

    /// A History that exists but could not be read yet (before the first unlock) is not an empty History: the History-only
    /// pass waits instead of finishing for good with nothing.
    func testBackfillWaitsWhileHistoryCannotBeRead() throws {
        let (journal, _) = makeJournal()
        let historyDir = tempDir("history")
        // A folder where the file should be: it exists and cannot be read, the shape of a launch before the first unlock.
        try FileManager.default.createDirectory(at: historyDir.appendingPathComponent("history.json"),
                                                withIntermediateDirectories: true)
        let history = HistoryStore(directory: historyDir, retention: .all)
        XCTAssertEqual(history.block, .readFailed)
        journal.backfill(archive: nil, history: history)
        journal.store.drain()
        journal.store.drain()
        XCTAssertFalse(journal.store.loadedState().backfill.historyDone)
    }

    /// The Privacy row and the Developer section read the count through AppModel, which re-renders on `onCountChanged`
    /// (a Developer delete must not keep showing the old count).
    func testCountChangesReachTheObserver() async throws {
        let (journal, _) = makeJournal()
        var notified = 0
        journal.onCountChanged = { notified += 1 }
        let history = makeHistory(journal)
        history.begin()
        history.end()
        journal.store.drain()
        var deadline = Date().addingTimeInterval(3)
        while journal.conversationCount != 1, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(journal.conversationCount, 1)
        XCTAssertGreaterThan(notified, 0)
        let before = notified
        journal.deleteAll()
        journal.store.drain()
        deadline = Date().addingTimeInterval(3)
        while journal.conversationCount != 0, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(journal.conversationCount, 0)
        XCTAssertGreaterThan(notified, before)
    }

    /// Critique C19: the app's own journal is never wired inside the test host.
    func testTheTestHostNeverWiresTheAppsJournal() {
        XCTAssertTrue(ConversationJournal.runningUnderTests)
    }
}
