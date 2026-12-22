// s1023 history track (docs/s1023/history-design.md and its critique): RECENT CONVERSATION wired in the Debug app.
// The controller's hooks feed the RAM log, `sendRecentContext(kind:)` for every session kind (critique point 15; the
// call sites in openCall and the renewal swap are source-pinned by RecentContextWiringTests), off the record, a delete
// that removes the live item (point 3), the vault's own forget and Forget everything hooks (S1023 fix tests-tools#0),
// the hand-over without lines (point 10), the context block's History line and Background (points 4-5), and a quick
// result reaching the log end to end. The realtime call is not connected: item events go to a test sink.
// Synthetic text only. Nothing here is hardware-verified.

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

@MainActor
final class HistoryContextHostTests: XCTestCase {
    private let baseURL = URL(string: "https://stub.aster.invalid/")!
    private var dir: URL!
    private var events: [RealtimeClientEvent] = []
    private var probe: ProbeLog!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("history-host-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        probe = ProbeLog(directory: dir.appendingPathComponent("probe"))
        events = []
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func api(session: URLSession = URLSession(configuration: .ephemeral)) -> AsterAPI {
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: baseURL.absoluteString)
        return AsterAPI(baseURL: baseURL, testDevice: device, session: session)
    }

    /// A live call with the floor free; item events go to `events`.
    private func conversation(history: HistoryStore? = nil, api: AsterAPI? = nil) -> ConversationController {
        let api = api ?? self.api()
        let c = ConversationController(realtime: RealtimeClient(), audio: AudioRoute(), lens: LensDisplay(),
                                       tools: ToolRouter(api: api), speech: SpeechSource(), api: api, log: probe)
        c.micGate = MicGate(track: SilentTrack(), earcons: SilentEarcons())
        c.history = history
        c.phase = .live
        c.channelOpen = true
        c.recentContext.sendSink = { [weak self] in self?.events.append($0) }
        return c
    }

    private func say(_ c: ConversationController, _ text: String, item: String, answer: String? = nil) {
        c.recentTurnBegan(item)
        c.recentResponseCreated("r_" + item)
        c.currentResponseId = "r_" + item
        c.recentNoteWearer(text, itemId: item)
        if let answer { c.recentNoteAster(answer) }
    }

    private var itemTexts: [String] {
        events.compactMap { if case .userTextItem(_, let text, _) = $0 { return text }; return nil }
    }

    /// The `previous_item_id` of every item created (nil = appended at the end).
    private var itemPrevious: [String?] {
        events.compactMap { if case .userTextItem(_, _, let previous) = $0 { return .some(previous) }; return nil }
    }

    private var probeItems: [[String: JSONValue]] { probe.tail(limit: 500).filter { $0.ev == "recent_context_item" }.map(\.data) }

    func testRenewalItemIsBuiltFromRamWithoutAnArchive() {
        let c = conversation()
        XCTAssertNil(c.memoryLearner)
        say(c, "Which way to the botanical gardens?", item: "i1", answer: "Left at the church, then straight on.")
        c.sendRecentContext(kind: .renewal)
        let last = c.recentContext.last
        XCTAssertEqual(last?.currentTurns, 1)
        XCTAssertEqual(last?.earlier, "inactive", "no archive: this conversation only")
        XCTAssertEqual(itemTexts.count, 1)
        XCTAssertTrue(itemTexts.first?.contains("User: Which way to the botanical gardens?") == true)
        XCTAssertTrue(itemTexts.first?.contains(RecentContextPolicy.continuityLine) == true)
        // R7: the probe has counts only.
        let logged = probeItems.last
        XCTAssertEqual(logged?["kind"], .string("renewal"))
        XCTAssertEqual(logged?["sent"], .bool(true))
        XCTAssertEqual(logged?["current_turns"], .int(1))
        XCTAssertFalse(probe.tail(limit: 500).contains { r in r.data.values.contains { $0.stringValue?.contains("botanical") == true } })
    }

    func testEverySessionKindSendsOrNot() {
        let c = conversation()
        say(c, "Is the farmers market on this Sunday?", item: "i1", answer: "Yes, from nine.")
        for kind in RecentContextKind.allCases {
            events.removeAll()
            c.sendRecentContext(kind: kind)
            let last = c.recentContext.last
            switch kind {
            case .cold, .fresh:
                // No earlier conversations can travel here (no archive): nothing to send.
                XCTAssertNil(last?.text, kind.rawValue)
                XCTAssertEqual(last?.reason, "empty", kind.rawValue)
                XCTAssertTrue(itemTexts.isEmpty, kind.rawValue)
                XCTAssertNil(c.recentContext.sentItemId, kind.rawValue)
            case .reconnect, .rotation, .renewal:
                XCTAssertEqual(last?.currentTurns, 1, kind.rawValue)
                XCTAssertEqual(itemTexts.count, 1, kind.rawValue)
                XCTAssertNotNil(c.recentContext.sentItemId, kind.rawValue)
            }
            XCTAssertEqual(probeItems.last?["kind"], .string(kind.rawValue))
        }
        // No live channel: nothing goes out and the probe says why.
        c.channelOpen = false
        events.removeAll()
        c.sendRecentContext(kind: .renewal)
        XCTAssertTrue(itemTexts.isEmpty)
        XCTAssertEqual(probeItems.last?["reason"], .string("no_channel"))
        // Flag off: today's behaviour.
        c.channelOpen = true
        c.experience.flagRecentContext = false
        c.sendRecentContext(kind: .renewal)
        XCTAssertEqual(c.recentContext.last?.reason, "flag_off")
    }

    func testOffTheRecordRecordsAndSendsNothing() {
        let c = conversation()
        c.setOffRecord(true)
        say(c, "Something said off the record", item: "i1", answer: "Understood.")
        XCTAssertTrue(c.recentContext.log.isEmpty, "nothing recorded off the record")
        c.sendRecentContext(kind: .renewal)
        XCTAssertEqual(c.recentContext.last?.reason, "off_record")
        XCTAssertTrue(itemTexts.isEmpty)
        XCTAssertEqual(c.recentHistoryLine(), RecentHistoryLine.offRecord)
    }

    func testForgetThisConversationWhileOffTheRecordKeepsWhatFollowsOutOfHistoryTheArchiveAndLaterItems() throws {
        // S1023 fix privacy#4: "off the record", then "forget this conversation". The controller stays off the record, so
        // History's new record and the archive must too: what is said next is kept nowhere and never reaches the item of
        // a later session.
        let history = HistoryStore(directory: dir.appendingPathComponent("history"))
        let c = conversation(history: history)
        let archive = MemoryTranscriptArchive(directory: dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: HostMemoryKeys())
        archive.unlock()
        var x = c.experience
        x.flagMemoryVault = true
        c.experience = x
        let learner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        // As AppModel wires them (wireMemoryLearner, and History's onDeleted to the controller).
        history.onLine = { [weak learner] id, started, line in
            learner?.lineAppended(conversation: id, startedAt: started,
                                  line: MemoryTranscriptLine(id: line.id, speaker: line.speaker == .you ? .you : .aster,
                                                             text: line.text, at: line.at),
                                  addressed: line.addressed)
        }
        history.onEnded = { [weak learner] id in learner?.conversationEnded(id) }
        history.onForgotten = { [weak learner] ids in learner?.forgetConversations(ids) }
        history.onOffRecord = { [weak learner] id in learner?.offRecord(id) }
        history.onDeleted = { [weak c] ids in c?.historyDeleted(ids: ids) }
        c.memoryLearner = learner
        var options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1, memoryV2: true)
        options.memoryAuto = true
        c.options = options
        c.tools.memoryPath = .vault
        XCTAssertTrue(learner.isActive)
        // An earlier conversation, which the next session's item carries.
        let earlier = UUID()
        let hourAgo = Date().addingTimeInterval(-3600)
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: "Which bus goes to the library?",
                                                           at: hourAgo))
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .aster, text: "The 24, every ten minutes.",
                                                           at: hourAgo.addingTimeInterval(5)))
        archive.end(earlier, at: hourAgo.addingTimeInterval(60))
        // No channel: the fresh call the forget would schedule is not under test.
        c.channelOpen = false
        c.conversationOpen = true
        history.begin()
        c.recentContextReset()
        c.setOffRecord(true)
        c.forgetThisConversation()
        let n = try XCTUnwrap(history.currentId)
        XCTAssertTrue(c.offRecord, "the controller (and the rail) stay off the record")
        // The wearer and Aster speak, through the controller's own write path (History, then the archive via onLine).
        c.turnAddressed = true
        c.handleWearerTranscript("I hid the birthday present for Sam in the garage loft", at: c.now)
        c.asterSpoke("Got it, the present is in the garage loft.")
        XCTAssertEqual(history.current?.lines.count ?? 0, 0, "History keeps nothing more")
        XCTAssertNil(archive.transcript(n), "nor does the archive")
        // The end (History's, and the controller's memory reset), then the next conversation's cold start.
        history.end()
        c.conversationOpen = false
        c.resetMemoryConversation()
        XCTAssertFalse(history.conversations.contains { $0.id == n }, "History drops the record at the end")
        XCTAssertFalse(archive.transcripts.contains { $0.id == n })
        XCTAssertTrue(archive.meta.offRecord.contains(n), "never archived again")
        c.conversationOpen = true
        history.begin()
        c.recentContextReset()
        XCTAssertFalse(c.offRecord, "the next conversation is kept again")
        let next = c.recentContextPrepare(kind: .cold)
        let text = try XCTUnwrap(next.outcome.text, "the earlier conversation still travels")
        XCTAssertTrue(text.contains("Which bus goes to the library?"), text)
        for gone in ["birthday present", "garage loft"] { XCTAssertFalse(text.contains(gone), gone) }
    }

    func testDeletingThisConversationClearsTheTurnLog() {
        let history = HistoryStore(directory: dir.appendingPathComponent("history"))
        let c = conversation(history: history)
        let id = history.begin()
        c.recentContextReset()
        say(c, "Note the tyre pressure is 2.3 bar", item: "i1")
        XCTAssertFalse(c.recentContext.log.isEmpty)
        c.historyDeleted(ids: [UUID()])
        XCTAssertFalse(c.recentContext.log.isEmpty, "another conversation's delete keeps this one")
        c.historyDeleted(ids: [id])
        XCTAssertTrue(c.recentContext.log.isEmpty)
        say(c, "And the spare wheel?", item: "i2")
        c.historyDeleted(ids: nil)
        XCTAssertTrue(c.recentContext.log.isEmpty, "Clear all")
    }

    func testADeleteRemovesTheLiveItem() async {
        // Critique point 3: the item that went out with the session is deleted when what it carried is deleted.
        let history = HistoryStore(directory: dir.appendingPathComponent("history"))
        let c = conversation(history: history)
        let id = history.begin()
        c.recentContextReset()
        say(c, "Remind me which bin goes out on Thursday", item: "i1", answer: "The blue recycling bin.")
        c.sendRecentContext(kind: .renewal)
        guard let sentId = c.recentContext.sentItemId else { return XCTFail("an item went out") }
        events.removeAll()
        c.historyDeleted(ids: [id])
        for _ in 0..<50 where events.isEmpty { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(events.first, .itemDelete(itemId: sentId))
        XCTAssertTrue(itemTexts.isEmpty, "nothing is left to carry")
        XCTAssertNil(c.recentContext.sentItemId)
        XCTAssertEqual(probeItems.last?["kind"], .string("refresh"))
        XCTAssertEqual(probeItems.last?["trigger"], .string("deleted"))
    }

    func testAForgottenNoteLeavesTheLiveItem() {
        // Critique point 3: forgetting a note whose line the item quoted rebuilds the item without it.
        let history = HistoryStore(directory: dir.appendingPathComponent("history"))
        let c = conversation(history: history)
        let archive = MemoryTranscriptArchive(directory: dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: HostMemoryKeys())
        archive.unlock()
        var x = c.experience
        x.flagMemoryVault = true
        c.experience = x
        c.memoryLearner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        var options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1, memoryV2: true)
        options.memoryAuto = true
        c.options = options
        c.tools.memoryPath = .vault
        let earlier = UUID()
        let hourAgo = Date().addingTimeInterval(-3600)
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: "My gym locker is number 214", at: hourAgo))
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: "What time does the gym shut?",
                                                           at: hourAgo.addingTimeInterval(30)))
        archive.end(earlier, at: hourAgo.addingTimeInterval(60))
        history.begin()
        c.recentContextReset()
        say(c, "Remind me to stretch later", item: "i1")
        c.sendRecentContext(kind: .renewal)
        XCTAssertEqual(c.recentContext.last?.conversations, 1)
        XCTAssertTrue(itemTexts.last?.contains("My gym locker is number 214") == true)
        guard let first = c.recentContext.sentItemId else { return XCTFail("an item went out") }
        events.removeAll()
        _ = archive.forgetLines(fingerprint: "fp-locker", text: "My gym locker is number 214", conversation: nil,
                                calendar: Calendar(identifier: .gregorian))
        c.recentContextRefresh(trigger: "forget")
        // s1023 review: the rebuilt item goes right behind the old one (its place near the start), then the old one goes.
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(itemPrevious, [first])
        XCTAssertEqual(events.last, .itemDelete(itemId: first))
        XCTAssertEqual(itemTexts.count, 1)
        XCTAssertFalse(itemTexts.last?.contains("214") == true)
        XCTAssertTrue(itemTexts.last?.contains("What time does the gym shut?") == true)
        XCTAssertTrue(itemTexts.last?.contains("Remind me to stretch later") == true, "this conversation stays")
        XCTAssertNotEqual(c.recentContext.sentItemId, first)
        // Nothing changed: no second refresh is sent.
        events.removeAll()
        c.recentContextRefresh(trigger: "forget")
        XCTAssertTrue(events.isEmpty)
    }

    func testTheVaultsForgetAndForgetEverythingHooksRebuildTheLiveItem() async throws {
        // S1023 fix tests-tools#0: the hooks `recentContextWatch` installs when the learner is set, fired by the vault
        // itself (no direct refresh). Forgetting a note whose line the item quoted, then Forget everything, each put a
        // rebuilt item in the old one's place and delete the old one.
        let history = HistoryStore(directory: dir.appendingPathComponent("history"))
        let c = conversation(history: history)
        let suite = "history-host-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let keys = HostMemoryKeys()
        let vault = MemoryVault()
        vault.configure(MemoryVault.Dependencies(keys: keys, store: HostMemoryStore(), backup: nil, workspaceBinding: "ws",
                                                 defaults: defaults))
        await vault.unlock()
        XCTAssertEqual(vault.state, .ready)
        let archive = MemoryTranscriptArchive(directory: dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: keys)
        archive.unlock()
        var x = c.experience
        x.flagMemoryVault = true
        c.experience = x
        c.memoryLearner = MemoryAutoLearner(archive: archive, vault: vault)
        var options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1, memoryV2: true)
        options.memoryAuto = true
        c.options = options
        c.tools.memoryPath = .vault
        let earlier = UUID()
        let hourAgo = Date().addingTimeInterval(-3600)
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: "My gym locker is number 214", at: hourAgo))
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: "What time does the gym shut?",
                                                           at: hourAgo.addingTimeInterval(30)))
        archive.end(earlier, at: hourAgo.addingTimeInterval(60))
        let saved = await vault.save(MemorySaveRequest(text: "My gym locker is number 214", source: .voiceAsked, surface: .lens))
        guard case .saved(let note, _) = saved else { return XCTFail("the note was saved: \(saved)") }
        history.begin()
        c.recentContextReset()
        say(c, "Remind me to stretch later", item: "i1")
        c.sendRecentContext(kind: .renewal)
        XCTAssertTrue(itemTexts.last?.contains("My gym locker is number 214") == true)
        guard let first = c.recentContext.sentItemId else { return XCTFail("an item went out") }
        events.removeAll()
        // The vault's forget runs the learner's hook (the archive marks the line), then the controller's.
        XCTAssertNotNil(vault.forget(id: note.id))
        XCTAssertEqual(events.count, 2, "a rebuilt item and the old one's delete")
        XCTAssertEqual(itemPrevious, [first], "the rebuilt item takes the old one's place")
        XCTAssertEqual(events.last, .itemDelete(itemId: first))
        XCTAssertFalse(itemTexts.last?.contains("214") == true)
        XCTAssertTrue(itemTexts.last?.contains("What time does the gym shut?") == true)
        XCTAssertEqual(probeItems.last?["kind"], .string("refresh"))
        XCTAssertEqual(probeItems.last?["trigger"], .string("forget"))
        guard let second = c.recentContext.sentItemId, second != first else { return XCTFail("rebuilt after the forget") }
        events.removeAll()
        // Forget everything: the learner wipes the archive, then the controller rebuilds without the earlier conversation.
        try await vault.forgetEverything()
        XCTAssertEqual(events.count, 2, "a rebuilt item and the old one's delete")
        XCTAssertEqual(itemPrevious, [second])
        XCTAssertEqual(events.last, .itemDelete(itemId: second))
        XCTAssertFalse(itemTexts.last?.contains("gym shut") == true, "the earlier conversation is gone")
        XCTAssertTrue(itemTexts.last?.contains("Remind me to stretch later") == true, "this conversation stays")
        XCTAssertEqual(probeItems.last?["kind"], .string("refresh"))
        XCTAssertEqual(probeItems.last?["trigger"], .string("wipe"))
    }

    /// s1025 r3 (re-check 3, should-fix): "Keep that private." said first in a new conversation, 25 s after the previous
    /// one's last line (25 Oct: new conversations 11 s and 21 s after the last, app restarts). The learner marks that
    /// conversation's search turn private, and the live item, whose 24 h block carried the search in clear, is rebuilt in
    /// its place without it (Private to lens on). The line goes through the learner as History's onLine sends it.
    func testKeepThatPrivateFirstInANewConversationRebuildsTheLiveItem() {
        let history = HistoryStore(directory: dir.appendingPathComponent("history"))
        let c = conversation(history: history)
        let archive = MemoryTranscriptArchive(directory: dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: HostMemoryKeys())
        archive.unlock()
        var x = c.experience
        x.flagMemoryVault = true
        c.experience = x
        let learner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        c.memoryLearner = learner
        var options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1, memoryV2: true)
        options.memoryAuto = true
        c.options = options
        c.tools.memoryPath = .vault
        let earlier = UUID()
        let last = Date().addingTimeInterval(-25)
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: "Find Halloway Jewellers engagement rings.",
                                                           at: last.addingTimeInterval(-10)))
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .aster, text: "Halloway Jewellers engagement rings",
                                                           at: last.addingTimeInterval(-9), aside: "ask", tool: "quick_search"))
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .aster, text: "They start at £900.", at: last))
        archive.end(earlier, at: last.addingTimeInterval(2))
        history.begin()
        c.recentContextReset()
        c.sendRecentContext(kind: .cold)
        XCTAssertTrue(itemTexts.last?.contains("Halloway") == true, itemTexts.last ?? "")
        guard let first = c.recentContext.sentItemId, let id = history.currentId else { return XCTFail("an item went out") }
        events.removeAll()
        learner.lineAppended(conversation: id, startedAt: Date(),
                             line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: "Keep that private.", at: Date()),
                             addressed: true)
        XCTAssertEqual(events.count, 2, "a rebuilt item and the old one's delete")
        XCTAssertEqual(itemPrevious, [first], "the rebuilt item takes the old one's place")
        XCTAssertEqual(events.last, .itemDelete(itemId: first))
        XCTAssertFalse(itemTexts.last?.contains("Halloway") == true, itemTexts.last ?? "")
        XCTAssertTrue(itemTexts.last?.contains(RecentContextPolicy.pointerText) == true, itemTexts.last ?? "")
        XCTAssertEqual(probeItems.last?["trigger"], .string("private"))
    }

    /// s1025 r3 fix-up (skeptic, must-fix): "Keep that private." after a camera look or a follow-up, through the
    /// controller's RAM log and the live item (Private to lens on). 9de728d skipped every voice command when it looked for
    /// the turn meant, the look and "Tell me more." too: a look's description stayed in clear (the search before it was
    /// hidden instead), and so did the details "Tell me more." brought. The look is the turn meant; a follow-up goes with
    /// the turn before it. Synthetic lines.
    func testKeepThatPrivateAfterALookOrAFollowUpThroughTheController() {
        let description = "That's a letter from Corrow Bank about an overdraft."
        let cases: [(label: String, turns: [(String, String)], hidden: [String], kept: [String])] = [
            ("look first", [("What am I looking at?", description)], ["Corrow"], []),
            ("search then look", [("When does the Brannock Street bakery open?", "It opens at nine on Saturdays."),
                                  ("What's this?", description)], ["Corrow"], ["Brannock"]),
            ("search then tell me more", [("Find Halverd Jewellers engagement rings.", "They start at nine hundred pounds."),
                                          ("Tell me more.", "Their Corrow platinum range starts at fourteen hundred.")],
             ["Halverd", "Corrow"], []),
        ]
        for c in cases {
            events.removeAll()
            let controller = conversation()
            var x = controller.experience
            x.privateToLens = true
            controller.experience = x
            for (n, turn) in c.turns.enumerated() { say(controller, turn.0, item: "i\(n)", answer: turn.1) }
            say(controller, "Keep that private.", item: "ik")
            controller.sendRecentContext(kind: .renewal)
            let text = itemTexts.last ?? ""
            for word in c.hidden { XCTAssertFalse(text.contains(word), "\(c.label): \(word): \(text)") }
            for word in c.kept { XCTAssertTrue(text.contains(word), "\(c.label): \(word) stays: \(text)") }
            XCTAssertTrue(text.contains(RecentContextPolicy.pointerText), "\(c.label): \(text)")
        }
    }

    func testARefreshWaitsForTheResponseBeingGenerated() {
        // s1023 review: a forget while a reply is being generated rebuilds the item at that response's done, in the old
        // item's place; a done that never comes holds it no longer than the wait cap.
        let history = HistoryStore(directory: dir.appendingPathComponent("history"))
        let c = conversation(history: history)
        let archive = MemoryTranscriptArchive(directory: dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: HostMemoryKeys())
        archive.unlock()
        var x = c.experience
        x.flagMemoryVault = true
        c.experience = x
        c.memoryLearner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        var options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1, memoryV2: true)
        options.memoryAuto = true
        c.options = options
        c.tools.memoryPath = .vault
        let earlier = UUID()
        let hourAgo = Date().addingTimeInterval(-3600)
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: "My gym locker is number 214", at: hourAgo))
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: "What time does the gym shut?",
                                                           at: hourAgo.addingTimeInterval(30)))
        archive.end(earlier, at: hourAgo.addingTimeInterval(60))
        history.begin()
        c.recentContextReset()
        say(c, "Remind me to stretch later", item: "i1")
        c.sendRecentContext(kind: .renewal)
        guard let first = c.recentContext.sentItemId else { return XCTFail("an item went out") }
        events.removeAll()
        let calendar = Calendar(identifier: .gregorian)
        _ = archive.forgetLines(fingerprint: "fp-locker", text: "My gym locker is number 214", conversation: nil, calendar: calendar)
        c.responseActive = true
        c.recentContextRefresh(trigger: "forget")
        XCTAssertTrue(events.isEmpty, "not while a response is being generated")
        XCTAssertEqual(c.recentContext.pendingRefresh?.trigger, "forget")
        c.recentContextFlushPending()
        XCTAssertTrue(events.isEmpty, "still generating")
        c.handle(update: .server(.responseDone(responseId: "resp_x", status: "completed", functionCalls: []),
                                 receivedMonoNs: ProbeClock.monoNs()))
        XCTAssertEqual(events.count, 2, "at the response's done")
        XCTAssertEqual(itemPrevious, [first])
        XCTAssertEqual(events.last, .itemDelete(itemId: first))
        XCTAssertFalse(itemTexts.last?.contains("214") == true)
        XCTAssertNil(c.recentContext.pendingRefresh)
        XCTAssertEqual(probeItems.last?["waited"], .bool(true))
        // A done that never comes: past the cap the refresh goes anyway.
        guard let second = c.recentContext.sentItemId else { return XCTFail("rebuilt") }
        events.removeAll()
        _ = archive.forgetLines(fingerprint: "fp-gym", text: "What time does the gym shut?", conversation: nil, calendar: calendar)
        c.responseActive = true
        c.recentContextRefresh(trigger: "forget")
        XCTAssertTrue(events.isEmpty)
        c.recentContext.pendingRefresh = ("forget", c.now - RecentContextPolicy.refreshWaitCapSeconds - 1)
        c.recentContextFlushPending()
        XCTAssertEqual(itemPrevious, [second])
        XCTAssertEqual(events.last, .itemDelete(itemId: second))
        XCTAssertFalse(itemTexts.last?.contains("gym shut") == true)
        XCTAssertNil(c.recentContext.pendingRefresh)
    }

    func testColdAndFreshStartsCarryTheEarlierConversation() {
        // The first Talk of a new conversation (and the fresh call after "forget this conversation") starts with the
        // previous conversation when the archive is open and automatic memory is on for the session.
        let history = HistoryStore(directory: dir.appendingPathComponent("history"))
        let c = conversation(history: history)
        let archive = MemoryTranscriptArchive(directory: dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: HostMemoryKeys())
        archive.unlock()
        var x = c.experience
        x.flagMemoryVault = true
        c.experience = x
        c.memoryLearner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        var options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1, memoryV2: true)
        options.memoryAuto = true
        c.options = options
        c.tools.memoryPath = .vault
        let earlier = UUID()
        let twoHoursAgo = Date().addingTimeInterval(-7200)
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: "Which day is the library book due back?",
                                                           at: twoHoursAgo))
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .aster, text: "lending period city library",
                                                           at: twoHoursAgo, aside: "ask", tool: "quick_search"))
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .aster, text: "It's due back on Thursday.",
                                                           at: twoHoursAgo.addingTimeInterval(20)))
        archive.end(earlier, at: twoHoursAgo.addingTimeInterval(30))
        history.begin()
        c.recentContextReset()
        for kind in [RecentContextKind.cold, .fresh] {
            events.removeAll()
            c.sendRecentContext(kind: kind)
            let last = c.recentContext.last
            XCTAssertEqual(last?.earlier, "ok", kind.rawValue)
            XCTAssertEqual(last?.conversations, 1, kind.rawValue)
            XCTAssertEqual(last?.currentTurns, 0, kind.rawValue)
            XCTAssertEqual(last?.asks, 1, kind.rawValue)
            let text = itemTexts.last ?? ""
            // s1025 r2 (R1): it ended two hours ago, so it keeps its day header; "Last conversation (what you just talked
            // about)" is only for one that ended within `lastLabelSeconds`.
            XCTAssertFalse(text.contains(RecentContextPolicy.lastLabel), kind.rawValue)
            XCTAssertTrue(text.contains("User: Which day is the library book due back?"), kind.rawValue)
            XCTAssertTrue(text.contains("Looked up: lending period city library"), kind.rawValue)
            XCTAssertTrue(text.contains(RecentContextPolicy.keptLine), kind.rawValue)
            XCTAssertEqual(probeItems.last?["earlier"], .string("ok"), kind.rawValue)
        }
        // Remember conversations off: no earlier conversation travels, so the cold start sends nothing.
        c.memoryLearner?.enabled = false
        events.removeAll()
        c.sendRecentContext(kind: .cold)
        XCTAssertTrue(itemTexts.isEmpty)
        XCTAssertEqual(c.recentContext.last?.earlier, "inactive")
    }

    func testTheControllersOwnEventsFeedTheTurnLog() async {
        // Review fix (test gap): the hook sites in +Events driven through the controller's own event handler instead of
        // the hooks directly: speech start, response.created, Aster's line, response.done with a lookup (started by the
        // task board), and a misheard transcript that lands after the next speech start. The lookup sits under its
        // own turn's wearer line, and the renewal item says so.
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubQuickURLProtocol.self]
        let history = HistoryStore(directory: dir.appendingPathComponent("history"))
        let c = conversation(history: history, api: self.api(session: URLSession(configuration: config)))
        history.begin()
        c.recentContextReset()
        c.enforceFrameClock = false
        XCTAssertTrue(c.gate.open(.userTalk))
        func server(_ event: RealtimeServerEvent) { c.handle(update: .server(event, receivedMonoNs: ProbeClock.monoNs())) }
        server(.speechStarted(itemId: "item_1", audioStartMs: 0))
        server(.speechStopped(itemId: "item_1", audioEndMs: 1200))
        server(.responseCreated(responseId: "resp_1"))
        server(.outputTranscriptDone(responseId: "resp_1", transcript: "Let me check the ferry."))
        let call = RealtimeFunctionCall(callId: "call_ferry", name: "quick_search",
                                        arguments: #"{"query":"ferry times to the island on Saturday morning"}"#,
                                        itemId: "fc_1", responseId: "resp_1")
        server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: [call]))
        server(.speechStarted(itemId: "item_2", audioStartMs: 3000))
        server(.inputTranscriptCompleted(itemId: "item_1", transcript: "Blue kettle."))
        let deadline = Date().addingTimeInterval(4)
        while c.recentContext.log.entries.first(where: { $0.kind == .ask })?.started != true, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let entries = c.recentContext.log.entries
        let wearer = entries.first { $0.kind == .wearer }
        let ask = entries.first { $0.kind == .ask }
        XCTAssertEqual(wearer?.text, "Blue kettle.")
        XCTAssertEqual(ask?.callId, "call_ferry")
        XCTAssertEqual(ask?.started, true, "the board started it")
        XCTAssertEqual(wearer?.turn, ask?.turn, "the late transcript keeps its own turn")
        XCTAssertEqual(entries.first { $0.kind == .aster }?.turn, ask?.turn)
        c.sendRecentContext(kind: .renewal)
        let text = itemTexts.last ?? ""
        let user = text.range(of: "User: Blue kettle.")
        let lookedUp = text.range(of: "Looked up: ferry times to the island on Saturday morning")
        XCTAssertNotNil(user, text)
        XCTAssertNotNil(lookedUp, text)
        if let user, let lookedUp { XCTAssertLessThan(user.lowerBound, lookedUp.lowerBound, "under its own question") }
        XCTAssertFalse(text.contains("Let me check the ferry"), "a filler")
    }

    func testASettingThatNarrowsTheItemRebuildsTheLiveItem() {
        // Review fix (R2): Private to lens turned on rebuilds the live item with pointers, and Memory off mid-session takes
        // the earlier conversations out of it (this conversation stays); a setting that changes neither sends nothing.
        let history = HistoryStore(directory: dir.appendingPathComponent("history"))
        let c = conversation(history: history)
        let archive = MemoryTranscriptArchive(directory: dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: HostMemoryKeys())
        archive.unlock()
        var x = c.experience
        x.flagMemoryVault = true
        x.privateToLens = false
        c.experience = x
        c.memoryLearner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        var options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1, memoryV2: true)
        options.memoryAuto = true
        c.options = options
        c.tools.memoryPath = .vault
        let earlier = UUID()
        let hourAgo = Date().addingTimeInterval(-3600)
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: "My GP appointment is on Monday",
                                                           at: hourAgo))
        archive.append(earlier, line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: "Which bus goes to the library?",
                                                           at: hourAgo.addingTimeInterval(30)))
        archive.end(earlier, at: hourAgo.addingTimeInterval(60))
        history.begin()
        c.recentContextReset()
        say(c, "Remind me to water the tomatoes", item: "i1")
        c.sendRecentContext(kind: .renewal)
        XCTAssertTrue(itemTexts.last?.contains("My GP appointment is on Monday") == true, "Private to lens is off")
        guard let first = c.recentContext.sentItemId else { return XCTFail("an item went out") }
        events.removeAll()
        x.strictMode.toggle()
        c.experience = x
        XCTAssertTrue(events.isEmpty, "nothing it carries changed")
        x.privateToLens = true
        c.experience = x
        XCTAssertEqual(events.last, .itemDelete(itemId: first))
        XCTAssertEqual(itemPrevious.last, first, "in the old item's place")
        XCTAssertFalse(itemTexts.last?.contains("GP appointment") == true)
        XCTAssertTrue(itemTexts.last?.contains("[private detail]") == true)
        guard let second = c.recentContext.sentItemId else { return XCTFail("rebuilt") }
        events.removeAll()
        x.memoryEnabled = false
        c.experience = x
        XCTAssertEqual(events.last, .itemDelete(itemId: second))
        XCTAssertEqual(itemPrevious.last, second)
        XCTAssertFalse(itemTexts.last?.contains("library") == true, "no earlier conversation with Memory off")
        XCTAssertTrue(itemTexts.last?.contains("Remind me to water the tomatoes") == true, "this conversation stays")
        XCTAssertTrue(itemTexts.last?.contains(RecentContextPolicy.continuityLine) == true)
        XCTAssertEqual(probeItems.last?["trigger"], .string("settings"))
        XCTAssertEqual(probeItems.last?["earlier"], .string("memory_off"))
    }

    func testHandoverDropsLinesWhenTheItemCoversThem() {
        let history = HistoryStore(directory: dir.appendingPathComponent("history"))
        let c = conversation(history: history)
        history.begin()
        c.recentContextReset()
        history.append(.you, "How long to roast a chicken?", addressed: true)
        history.append(.aster, "About 90 minutes for a medium one.")
        say(c, "How long to roast a chicken?", item: "i1", answer: "About 90 minutes for a medium one.")
        XCTAssertTrue(c.recentCoversCurrentConversation)
        let covered = c.buildHandover()
        XCTAssertFalse(covered.contains("Wearer:"))
        XCTAssertTrue(covered.contains("RECENT CONVERSATION"))
        XCTAssertTrue(c.buildCarryOver(cancelledSearch: nil).contains("the conversation so far is in RECENT CONVERSATION"))
        c.experience.flagRecentContext = false
        XCTAssertFalse(c.recentCoversCurrentConversation)
        XCTAssertTrue(c.buildHandover().contains("Wearer: How long to roast a chicken?"), "flag off: today's lines")
        XCTAssertTrue(c.buildCarryOver(cancelledSearch: nil).contains("Wearer: How long to roast a chicken?"))
    }

    func testContextBlockSaysEveryConversationIsKeptAndDropsBackground() {
        let c = conversation()
        let archive = MemoryTranscriptArchive(directory: dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: HostMemoryKeys())
        archive.unlock()
        XCTAssertEqual(archive.state, .ready)
        var x = c.experience
        x.flagMemoryVault = true
        c.experience = x
        c.memoryLearner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        var options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1, memoryV2: true)
        options.memoryAuto = true
        c.options = options
        c.tools.memoryPath = .vault
        c.backgroundSummary = "an old topic"
        XCTAssertEqual(c.recentEarlierAccess(), .ok)
        let context = c.buildContext()
        XCTAssertEqual(context.historyLine, RecentHistoryLine.kept)
        XCTAssertNil(context.background, "the item carries the previous conversation (critique point 5)")
        XCTAssertTrue(context.render().contains(RecentHistoryLine.kept))
        // Memory off: no cross-conversation Background either.
        x.memoryEnabled = false
        c.experience = x
        XCTAssertEqual(c.recentEarlierAccess(), .memoryOff)
        XCTAssertNil(c.buildContext().background)
        XCTAssertNil(c.buildContext().historyLine)
        // Flag off: today's block.
        x.memoryEnabled = true
        x.flagRecentContext = false
        c.experience = x
        XCTAssertEqual(c.buildContext().background, "an old topic")
        XCTAssertNil(c.buildContext().historyLine)
    }

    func testLookupsReachTheArchiveBehindTheirWearerLine() {
        // Critique point 1: an ask waits for its turn's wearer line, so "a wearer line starts a turn" holds when the
        // archive is read back; its result goes right behind it.
        let history = HistoryStore(directory: dir.appendingPathComponent("history"))
        let c = conversation(history: history)
        var x = c.experience
        x.flagMemoryVault = true
        c.experience = x
        let archive = MemoryTranscriptArchive(directory: dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: HostMemoryKeys())
        archive.unlock()
        let learner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        c.memoryLearner = learner
        history.onLine = { [weak learner] id, started, line in
            learner?.lineAppended(conversation: id, startedAt: started,
                                  line: MemoryTranscriptLine(id: line.id, speaker: line.speaker == .you ? .you : .aster,
                                                             text: line.text, at: line.at),
                                  addressed: line.addressed)
        }
        let id = history.begin()
        c.recentContextReset()
        XCTAssertTrue(learner.isActive)
        c.recentTurnBegan("i1")
        c.recentResponseCreated("r1")
        c.recentNoteAsks([RealtimeFunctionCall(callId: "c1", name: "quick_search",
                                               arguments: #"{"query":"opening hours of the corner bakery"}"#,
                                               itemId: nil, responseId: "r1")])
        c.recentNoteTasks([TaskItem(id: "c1", number: 1, kind: .quick, title: "Quick check", query: "q", startedAt: 0)])
        XCTAssertNil(archive.transcript(id), "held: the wearer line is not archived yet")
        XCTAssertEqual(probe.tail(limit: 500).last { $0.ev == "recent_ask" }?.data["archived"], .bool(true))
        // The transcript lands: History archives the wearer line, then the held ask follows it.
        history.append(.you, "When does the bakery open?", addressed: true)
        c.recentNoteWearer("When does the bakery open?", itemId: "i1")
        let result = RecentEntry(kind: .result, text: "7:00 · Corner bakery", at: Date(), turn: 1, tool: "quick_search",
                                 callId: "c1", askCallId: "c1", outcome: .found)
        XCTAssertTrue(c.recentArchiveAside(result))
        history.append(.aster, "It opens at seven.")
        XCTAssertEqual(archive.transcript(id)?.lines.map { $0.aside ?? $0.speaker.rawValue },
                       ["you", "ask", "result", "aster"])
        XCTAssertEqual(archive.transcript(id)?.lines[1].text, "opening hours of the corner bakery")
        // Off the record: nothing more is archived.
        c.setOffRecord(true)
        XCTAssertFalse(c.recentArchiveAside(result))
    }

    // MARK: s1025 r3 privacy unit (P1): a wearer line that lands after the hold wrote its turn's asks

    /// Another conversation's RECENT CONVERSATION item (a cold start) built from `archive` at `now`.
    private func recentItem(_ archive: MemoryTranscriptArchive, now: Date, privateToLens: Bool) -> String {
        let part = RecentContextPolicy.earlierPart(archive.transcripts, now: now, timeZone: .current, excluding: nil,
                                                   privateToLens: privateToLens, forgottenShapes: archive.forgottenShapes)
        return RecentContextPolicy.build(RecentContextInput(kind: .cold, now: now, timeZone: .current, flagOn: true,
                                                            offRecord: false, privateToLens: privateToLens, current: [],
                                                            currentStartedAt: nil, earlier: part, earlierAccess: .ok,
                                                            forgottenShapes: archive.forgottenShapes, owedCallIds: [])).text ?? ""
    }

    /// An ask waits at most `asideHoldSeconds` for its turn's wearer line (shortened here by the Debug seam), then goes to
    /// the archive behind the turn before. The turn's wearer line landing later went after it, so RECENT CONVERSATION
    /// filed the ask under the earlier turn and a private line never covered it (2 of the last probe's 3 privacy gaps).
    /// The line now goes in front of the first ask the hold wrote: a private one keeps the ask off the older-lookups line
    /// (Private to lens on and off) and makes it "[private detail]" in the 24 h block (Private to lens on; off, that block
    /// sends a private turn's text, as recall does, now under its own question). A late clear line: the ask still
    /// travels, under its own question. No wearer line at all: archived as before. The real controller, learner and an
    /// encrypted archive, the lines as History's onLine sends them. Synthetic lines.
    func testALateWearerLineGoesInFrontOfTheAsksTheHoldAlreadyWrote() async throws {
        let ask = "Odile Marsh Bristol tickets"
        let cases: [(label: String, line: String?, travels: Bool)] = [
            ("private", "Privately, find me Odile Marsh tickets in Bristol.", false),
            ("clear", "Find me Odile Marsh tickets in Bristol.", true),
            ("never", nil, true),
        ]
        for c in cases {
            let history = HistoryStore(directory: dir.appendingPathComponent("history-" + c.label))
            let controller = conversation(history: history)
            var x = controller.experience
            x.flagMemoryVault = true
            controller.experience = x
            let archive = MemoryTranscriptArchive(directory: dir.appendingPathComponent("archive-" + c.label), flushDelay: 0.01)
            archive.configure(keys: HostMemoryKeys())
            archive.unlock()
            let learner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
            controller.memoryLearner = learner
            history.onLine = { [weak learner] id, started, line in
                learner?.lineAppended(conversation: id, startedAt: started,
                                      line: MemoryTranscriptLine(id: line.id, speaker: line.speaker == .you ? .you : .aster,
                                                                 text: line.text, at: line.at),
                                      addressed: line.addressed)
            }
            controller.recentContext.debugHoldSecondsForTests = 0.2
            let id = history.begin()
            controller.recentContextReset()
            XCTAssertTrue(learner.isActive)
            // The turn before, in clear.
            controller.recentTurnBegan("i1")
            controller.recentResponseCreated("r1")
            history.append(.you, "What's the weather in Harrogate this weekend?", addressed: true)
            controller.recentNoteWearer("What's the weather in Harrogate this weekend?", itemId: "i1")
            history.append(.aster, "Dry and mild in Harrogate.")
            // The ticket turn: its search starts, its transcript has not landed.
            controller.recentTurnBegan("i2")
            controller.recentResponseCreated("r2")
            controller.recentNoteAsks([RealtimeFunctionCall(callId: "c2", name: "quick_search",
                                                            arguments: #"{"query":"\#(ask)"}"#, itemId: nil, responseId: "r2")])
            controller.recentNoteTasks([TaskItem(id: "c2", number: 1, kind: .quick, title: "Quick check", query: "q",
                                                 startedAt: 0)])
            let deadline = Date().addingTimeInterval(5)
            while archive.transcript(id)?.lines.contains(where: { $0.aside == "ask" }) != true, Date() < deadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertEqual(archive.transcript(id)?.lines.map { $0.aside ?? $0.speaker.rawValue }, ["you", "aster", "ask"],
                           "\(c.label): the hold ran out")
            XCTAssertTrue(controller.recentArchiveAside(RecentEntry(kind: .result, text: "From £32 · Bristol Beacon", at: Date(),
                                                                    turn: 2, tool: "quick_search", callId: "c2",
                                                                    askCallId: "c2", outcome: .found)))
            history.append(.aster, "The balcony seats are the cheapest.")
            let lateBefore = probe.tail(limit: 500).filter { $0.ev == "recent_ask_late" }.count
            if let line = c.line {
                history.append(.you, line, addressed: true)
                controller.recentNoteWearer(line, itemId: "i2")
            }
            // The next turn's line stays where it lands, whatever is late before it.
            controller.recentTurnBegan("i3")
            history.append(.you, "Which bus goes to the Bristol Beacon?", addressed: true)
            controller.recentNoteWearer("Which bus goes to the Bristol Beacon?", itemId: "i3")
            let lines = archive.transcript(id)?.lines ?? []
            XCTAssertEqual(lines.map { $0.aside ?? $0.speaker.rawValue },
                           c.line == nil ? ["you", "aster", "ask", "result", "aster", "you"]
                                         : ["you", "aster", "you", "ask", "result", "aster", "you"],
                           "\(c.label): the wearer line goes in front of the ask")
            XCTAssertEqual(lines.last?.text, "Which bus goes to the Bristol Beacon?", c.label)
            if let line = c.line { XCTAssertEqual(lines.count > 2 ? lines[2].text : nil, line, c.label) }
            // Read back as another conversation's item: two days on (the older-lookups line), and now (the 24 h block).
            for privateToLens in [true, false] {
                let text = recentItem(archive, now: Date().addingTimeInterval(2 * 86_400), privateToLens: privateToLens)
                XCTAssertEqual(text.contains(ask), c.travels, "\(c.label), older lookups, Private to lens \(privateToLens): \(text)")
            }
            let block = recentItem(archive, now: Date(), privateToLens: true)
            XCTAssertEqual(block.contains(ask), c.travels, "\(c.label), 24 h block: \(block)")
            if !c.travels { XCTAssertTrue(block.contains("Looked up: " + RecentContextPolicy.pointerText), block) }
            if let line = c.line {
                let open = recentItem(archive, now: Date(), privateToLens: false)
                let user = open.range(of: "User: " + line), looked = open.range(of: "Looked up: " + ask)
                XCTAssertTrue(user != nil && looked != nil && user!.lowerBound < looked!.lowerBound,
                              "\(c.label), Private to lens off: under its own question: \(open)")
            }
            // Counts only.
            let late = probe.tail(limit: 500).filter { $0.ev == "recent_ask_late" }
            XCTAssertEqual(late.count - lateBefore, c.line == nil ? 0 : 1, c.label)
            if c.line != nil, let data = late.last?.data {
                XCTAssertEqual(Set(data.keys), ["asks", "waited_s"], c.label)
                XCTAssertEqual(data["asks"], .int(1), c.label)
                let waited: Double? = data["waited_s"].flatMap { v in
                    if case .double(let d) = v { return d }
                    return v.intValue.map(Double.init)
                }
                XCTAssertGreaterThanOrEqual(waited ?? 0, 0.2, c.label)
            }
        }
    }

    func testAHeldLookupGoesToItsOwnConversationWhenTheNextOneBegins() {
        // A lookup still waiting for its wearer line when the next conversation begins is archived with its own
        // conversation then (not lost); one waiting for a conversation the wearer deleted is never archived.
        let history = HistoryStore(directory: dir.appendingPathComponent("history"))
        let c = conversation(history: history)
        var x = c.experience
        x.flagMemoryVault = true
        c.experience = x
        let archive = MemoryTranscriptArchive(directory: dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: HostMemoryKeys())
        archive.unlock()
        let learner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        c.memoryLearner = learner
        history.onLine = { [weak learner] id, started, line in
            learner?.lineAppended(conversation: id, startedAt: started,
                                  line: MemoryTranscriptLine(id: line.id, speaker: line.speaker == .you ? .you : .aster,
                                                             text: line.text, at: line.at),
                                  addressed: line.addressed)
        }
        // As AppModel wires them: the controller first, then the archive.
        history.onDeleted = { [weak c] ids in c?.historyDeleted(ids: ids) }
        history.onForgotten = { [weak learner] ids in learner?.forgetConversations(ids) }
        func heldAsk(_ callId: String, _ query: String, item: String) {
            c.recentTurnBegan(item)
            c.recentResponseCreated("r_" + item)
            c.recentNoteAsks([RealtimeFunctionCall(callId: callId, name: "quick_search", arguments: #"{"query":"\#(query)"}"#,
                                                   itemId: nil, responseId: "r_" + item)])
            c.recentNoteTasks([TaskItem(id: callId, number: 1, kind: .quick, title: "Quick check", query: "q", startedAt: 0)])
        }
        let first = history.begin()
        c.recentContextReset()
        history.append(.you, "Is the pottery class on tonight?", addressed: true)
        c.recentNoteWearer("Is the pottery class on tonight?", itemId: nil)
        heldAsk("c1", "pottery class evening timetable", item: "i2")
        XCTAssertEqual(archive.transcript(first)?.lines.count, 1, "held: its wearer line has not landed")
        // The conversation ends and the next one begins before the wait is over.
        history.end()
        let second = history.begin()
        c.recentContextReset()
        XCTAssertEqual(archive.transcript(first)?.lines.map { $0.aside ?? $0.speaker.rawValue }, ["you", "ask"])
        XCTAssertNil(archive.transcript(second))
        // A lookup held for a conversation that is then deleted never reopens its transcript.
        history.append(.you, "What's the weather at the coast?", addressed: true)
        c.recentNoteWearer("What's the weather at the coast?", itemId: nil)
        heldAsk("c2", "coast weather this afternoon", item: "i4")
        history.delete(second)
        c.recentContextReset()
        XCTAssertNil(archive.transcript(second), "deleted, and the held lookup with it")
    }

    func testAResultStillOwedIsLeftOutOnARenewalAndNotToldYetAfterADrop() async throws {
        // Critique point 2: a result waiting for the floor is re-delivered after a renewal (so the item leaves it
        // out); a drop's cancelAll loses it (so the reconnect's item says "not told yet"), even when the drop and
        // the reconnect each cancel.
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubQuickURLProtocol.self]
        let c = conversation(api: self.api(session: URLSession(configuration: config)))
        c.responseActive = true   // the floor is busy: the result waits
        say(c, "Price of a flat white?", item: "i1")
        let call = RealtimeFunctionCall(callId: "call_owed", name: "quick_search", arguments: #"{"query":"flat white price"}"#,
                                        itemId: nil, responseId: "r_i1")
        c.recentNoteAsks([call])
        c.tools.handleCompleted([call], responseHadAudio: true)
        let deadline = Date().addingTimeInterval(8)
        while !c.recentContext.log.entries.contains(where: { $0.kind == .result }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(c.tools.owedResultCallIds.contains("call_owed"), "arrived, not delivered")
        c.sendRecentContext(kind: .renewal)
        XCTAssertFalse(itemTexts.last?.contains("£3.95") == true, "the re-delivery brings it")
        XCTAssertTrue(itemTexts.last?.contains("Looked up: flat white price") == true)
        c.tools.cancelAll()   // the drop with the mic closed
        c.tools.cancelAll()   // the reconnect's openCall
        c.responseActive = false
        c.sendRecentContext(kind: .reconnect)
        XCTAssertTrue(itemTexts.last?.contains("Found (not told yet): \"£3.95") == true, itemTexts.last ?? "")
        XCTAssertTrue(c.tools.takeOwedDroppedByCancel().isEmpty, "taken by the session start")
    }

    func testQuickResultReachesTheTurnLog() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubQuickURLProtocol.self]
        let api = self.api(session: URLSession(configuration: config))
        let c = conversation(api: api)
        let display = LensDisplay()
        display.debugAcceptSendsForTests = true
        let lens = LensController(display: display)
        c.lensController = lens
        var v = VoiceLensSnapshot()
        v.voice = .listening
        lens.voiceChanged(v)
        try? await Task.sleep(nanoseconds: 150_000_000)
        lens.debugForceAvailableForTests()
        say(c, "How much is a flat white?", item: "i1")
        let call = RealtimeFunctionCall(callId: "call_history_quick", name: "quick_search",
                                        arguments: #"{"query":"price of a flat white","label":"Coffee prices"}"#,
                                        itemId: nil, responseId: "r_i1")
        c.recentNoteAsks([call])
        c.tools.handleCompleted([call], responseHadAudio: false)
        let deadline = Date().addingTimeInterval(8)
        while !c.recentContext.log.entries.contains(where: { $0.kind == .result }), Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let result = c.recentContext.log.entries.first { $0.kind == .result }
        XCTAssertEqual(result?.askCallId, "call_history_quick")
        XCTAssertTrue(result?.text.contains("£3.95") == true, result?.text ?? "no result")
        XCTAssertEqual(c.recentContext.log.entries.first { $0.kind == .ask }?.started, true)
        c.sendRecentContext(kind: .renewal)
        XCTAssertTrue(itemTexts.last?.contains("Looked up: price of a flat white") == true)
        XCTAssertTrue(itemTexts.last?.contains("£3.95") == true)
    }

    // MARK: Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 1): a private search answered after a clear turn

    /// A private turn's search ("Privately, …"; a turn "Keep that private." marked while its search ran is the same) is
    /// still running when the wearer asks something else, in clear: the response the phone creates to deliver its answer
    /// is created in that clear turn. Its spoken answer, and a search it chains, went in clear under the clear turn: into
    /// the renewal item with Private to lens on (the check's probe R1); into the next conversations' 24 h block, the
    /// extractor's batch and recall (A1); and onto the older-lookups line days on, with Private to lens on and off (A2).
    /// Both stores now file such a response's lines as the private ask's: RECENT CONVERSATION's log marks a response that
    /// delivers a private ask's result (the router knows the calls at the response's creation), with its Aster lines and
    /// asks; the archive marks its spoken line and the asides it makes. The clear turn keeps its own lines in clear. The
    /// real controller and router (the delivery's create and its response events), learner and an encrypted archive.
    func testAPrivateSearchsAnswerDeliveredAfterAClearTurnStaysPrivate() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HangingQuickURLProtocol.self]
        let history = HistoryStore(directory: dir.appendingPathComponent("history"))
        let c = conversation(history: history, api: api(session: URLSession(configuration: config)))
        c.realtime.debugSentEventsForTests = []
        var x = c.experience
        x.flagMemoryVault = true
        x.privateToLens = true
        c.experience = x
        let archive = MemoryTranscriptArchive(directory: dir.appendingPathComponent("archive"), flushDelay: 0.01)
        archive.configure(keys: HostMemoryKeys())
        archive.unlock()
        let learner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        c.memoryLearner = learner
        history.onLine = { [weak learner] id, started, line in
            learner?.lineAppended(conversation: id, startedAt: started,
                                  line: MemoryTranscriptLine(id: line.id, speaker: line.speaker == .you ? .you : .aster,
                                                             text: line.text, at: line.at),
                                  addressed: line.addressed)
        }
        func server(_ event: RealtimeServerEvent) { c.handle(update: .server(event, receivedMonoNs: ProbeClock.monoNs())) }
        let id = history.begin()
        c.recentContextReset()
        XCTAssertTrue(learner.isActive)
        // The private turn: its quick check starts.
        let question = "Privately, how much is a flat white at the Quay Street cafe?"
        c.recentTurnBegan("i1")
        c.recentResponseCreated("r1")
        history.append(.you, question, addressed: true)
        c.recentNoteWearer(question, itemId: "i1")
        c.recentNoteAsks([RealtimeFunctionCall(callId: "c1", name: "quick_search",
                                               arguments: #"{"query":"Quay Street cafe flat white price"}"#, itemId: nil,
                                               responseId: "r1")])
        c.recentNoteTasks([TaskItem(id: "c1", number: 1, kind: .quick, title: "Quick check", query: "q", startedAt: 0)])
        c.currentResponseId = "r1"
        c.asterSpoke("Checking quickly.")
        // A clear turn before its answer comes back.
        c.recentTurnBegan("i2")
        c.recentResponseCreated("r2")
        history.append(.you, "What's the weather in Harrogate this weekend?", addressed: true)
        c.recentNoteWearer("What's the weather in Harrogate this weekend?", itemId: "i2")
        c.currentResponseId = "r2"
        c.asterSpoke("Dry and mild in Harrogate.")
        c.currentResponseId = nil
        // The answer: the router's delivery create, then its response, its words and a search it chains "for the rest".
        c.tools.requestResponse(reason: "quick_result", instructions: nil,
                                delivery: ResultDelivery(kind: .quick, callId: "c1", query: "Quay Street cafe flat white price"))
        XCTAssertEqual(c.realtime.debugSentEventsForTests?.filter { $0.type == "response.create" }.count, 1,
                       "setup: the delivery's create went out")
        server(.responseCreated(responseId: "r_d"))
        XCTAssertEqual(c.tools.deliveries.byResponse["r_d"]?.map(\.callId), ["c1"], "setup: it delivers the private ask")
        let answer = "The Quay Street cafe's flat white is three forty."
        server(.outputTranscriptDelta(responseId: "r_d", delta: answer))
        server(.outputTranscriptDone(responseId: "r_d", transcript: answer))
        let chained = RealtimeFunctionCall(callId: "c2", name: "quick_search",
                                           arguments: #"{"query":"Quay Street cafe opening hours"}"#, itemId: nil,
                                           responseId: "r_d")
        server(.responseDone(responseId: "r_d", status: "completed", functionCalls: [chained]))
        let deadline = Date().addingTimeInterval(5)
        while archive.transcript(id)?.lines.contains(where: { $0.aside == "ask" && $0.text.contains("opening hours") }) != true,
              Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let lines = archive.transcript(id)?.lines ?? []
        XCTAssertEqual(lines.map { $0.aside ?? $0.speaker.rawValue }, ["you", "ask", "aster", "you", "aster", "aster", "ask"],
                       "setup: the delivery's answer and its chained search are archived after the clear turn")
        // R1: this conversation's renewal item (Private to lens on).
        c.sendRecentContext(kind: .renewal)
        let renewal = itemTexts.last ?? ""
        for words in ["Quay Street", "three forty", "opening hours"] {
            XCTAssertFalse(renewal.contains(words), "renewal item: \(words): \(renewal)")
        }
        XCTAssertTrue(renewal.contains("Dry and mild in Harrogate."), "the clear turn stays: \(renewal)")
        XCTAssertEqual(c.recentContext.log.entries.filter { $0.kind == .aster }.map(\.isPrivate), [true, false, true])
        XCTAssertEqual(c.recentContext.log.entries.filter { $0.kind == .ask }.map(\.isPrivate), [false, true],
                       "the chained ask is marked; the private turn's own ask is private by its turn")
        // A1: the archive, read back as the next conversation's 24 h block, the extractor's batch and recall.
        let block = recentItem(archive, now: Date(), privateToLens: true)
        for words in ["Quay Street", "three forty", "opening hours"] {
            XCTAssertFalse(block.contains(words), "24 h block: \(words): \(block)")
        }
        XCTAssertTrue(block.contains("Dry and mild in Harrogate."), "the clear turn stays: \(block)")
        let batch = archive.transcript(id).flatMap { MemoryExtraction.batch($0, notes: [], timeZone: .current) }
        XCTAssertNotNil(batch, "the clear turn is still extracted")
        XCTAssertFalse(batch?.request.lines.contains { $0.text.contains("three forty") || $0.text.contains("Quay Street") } ?? true,
                       "the extractor never reads the delivered answer")
        let hits = learner.searchConversations(MemoryTranscriptQuery(text: "Quay Street cafe flat white"))
        XCTAssertFalse(hits.isEmpty)
        for hit in hits { XCTAssertTrue(MemoryTranscriptSearch.isPrivate(hit), "recall: \(hit.text)") }
        // A2: the older-lookups line two days on, with Private to lens on and off.
        for privateToLens in [true, false] {
            let later = recentItem(archive, now: Date().addingTimeInterval(2 * 86_400), privateToLens: privateToLens)
            XCTAssertFalse(later.contains("Quay Street"), "older lookups, Private to lens \(privateToLens): \(later)")
        }
    }
}

/// A memory key store for the hosted tests (the hostless target has its own fake).
private final class HostMemoryKeys: MemoryKeyStore, @unchecked Sendable {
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

/// The vault's rows in RAM for the hosted tests (the hostless target has its own fake).
private final class HostMemoryStore: MemoryBlobStore {
    private var rows: [UUID: MemoryBlobRow] = [:]
    func allRows() throws -> [MemoryBlobRow] { Array(rows.values) }
    func upsert(_ row: MemoryBlobRow) throws { rows[row.id] = row }
    func delete(id: UUID) throws { rows[id] = nil }
    func destroy() throws { rows = [:] }
}
