// Remember-everything review fixes (2 Oct): private past lines follow lens-first delivery; forgetting a note
// reaches the archive (recall, re-learning, rewording, day summaries); "remember privately" lines never reach
// the extractor; History deletes while the archive is closed are replayed; the archive re-seals when the
// master key changes; Clear all drops the day summaries; forgetting a conversation reaches expired notes and
// notes inside Forget everything's Undo window; tolerant decoding. Synthetic text only; stub extractor.

import XCTest

private let london: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Europe/London")!
    return c
}()

private func line(_ speaker: MemoryTranscriptLine.Speaker, _ text: String, _ minute: Int = 0) -> MemoryTranscriptLine {
    MemoryTranscriptLine(id: UUID(), speaker: speaker, text: text, at: Date(timeIntervalSince1970: 1_790_000_000 + Double(minute) * 60))
}

@MainActor
final class MemoryReviewFixLearnerTests: XCTestCase {
    private var dir: URL!
    private var defaults: UserDefaults!
    private var suite = ""
    private let clock = MemoryTestClock()
    private var keys: FakeMemoryKeys!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("mrf-\(UUID().uuidString)")
        suite = "mrf-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
        defaults.removePersistentDomain(forName: suite)
    }

    private func make(_ extractor: StubExtractor) async throws -> MemoryAutoLearner {
        let keys = FakeMemoryKeys()
        self.keys = keys
        let vault = MemoryVault()
        let clock = self.clock
        vault.configure(MemoryVault.Dependencies(keys: keys, store: FakeMemoryStore(), backup: FakeMemoryServer(), workspaceBinding: "ws",
                                                 defaults: defaults, calendar: london, now: { clock.now }))
        await vault.unlock()
        try await vault.runMigration(MemoryMigrationPlan(), backup: .phoneOnly)
        let archive = MemoryTranscriptArchive(directory: dir, flushDelay: 0.01)
        archive.configure(keys: keys)
        archive.unlock()
        let learner = MemoryAutoLearner(archive: archive, vault: vault)
        learner.server = extractor
        learner.calendar = london
        learner.now = { clock.now }
        learner.undoSeconds = 0
        return learner
    }

    private func talk(_ learner: MemoryAutoLearner, _ id: UUID, _ lines: [(MemoryTranscriptLine.Speaker, String)]) {
        for (speaker, text) in lines {
            learner.lineAppended(conversation: id, startedAt: Date(timeIntervalSince1970: 1_790_000_000), line: line(speaker, text),
                                 addressed: speaker == .you ? true : nil)
        }
    }

    /// Every wearer line becomes one item; a line about "city" is reworded by the extractor.
    private func echo() -> StubExtractor {
        StubExtractor { r in
            MemoryExtractResult(items: r.lines.filter { $0.speaker == "user" }.map {
                MemoryExtractItem(text: $0.text.contains("city") ? "Sister lives in Leeds city" : $0.text, kind: "fact", lineIds: [$0.id])
            }, daySummary: "Talked about family.")
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<50 where !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    func testAForgottenNoteLeavesTheArchiveAndIsNotRelearnedReworded() async throws {
        let learner = try await make(echo())
        let first = UUID()
        talk(learner, first, [(.you, "My sister lives in Leeds"), (.aster, "Your sister lives in Leeds, noted.")])
        await learner.runBatches(first, reason: .conversationEnd)
        let note = try XCTUnwrap(learner.vault.records.first)
        XCTAssertFalse(learner.searchConversations(MemoryTranscriptQuery(text: "sister Leeds")).isEmpty)
        XCTAssertFalse(learner.archive.meta.summaries.isEmpty)
        _ = learner.vault.forget(id: note.id)
        await learner.vault.commitPendingForgets(undoWindow: 0)
        // (c) recall no longer finds the line that grounded it, and that day's summary is gone.
        XCTAssertTrue(learner.searchConversations(MemoryTranscriptQuery(text: "sister Leeds")).isEmpty)
        XCTAssertTrue(learner.archive.meta.summaries.isEmpty)
        // (a/b) a reworded copy from a later conversation is not learned again.
        let second = UUID()
        talk(learner, second, [(.you, "My sister lives in Leeds city centre"), (.you, "I like flat whites")])
        await learner.runBatches(second, reason: .conversationEnd)
        XCTAssertEqual(learner.vault.records.map(\.text), ["I like flat whites"])
    }

    func testUndoOfAForgetBringsTheLinesBack() async throws {
        let learner = try await make(echo())
        let id = UUID()
        talk(learner, id, [(.you, "My sister lives in Leeds")])
        await learner.runBatches(id, reason: .conversationEnd)
        let note = try XCTUnwrap(learner.vault.records.first)
        let pending = try XCTUnwrap(learner.vault.forget(id: note.id))
        XCTAssertTrue(learner.searchConversations(MemoryTranscriptQuery(text: "sister Leeds")).isEmpty)
        XCTAssertTrue(learner.vault.undoForget(pending.token))
        XCTAssertFalse(learner.searchConversations(MemoryTranscriptQuery(text: "sister Leeds")).isEmpty)
        XCTAssertTrue(learner.archive.forgottenShapes.isEmpty)
    }

    func testRememberPrivatelyLinesNeverReachTheExtractor() async throws {
        let stub = echo()
        let learner = try await make(stub)
        let id = UUID()
        talk(learner, id, [(.you, "Remember privately that I'm planning to quit my job"),
                           (.aster, "Saved. Your plan to quit stays private."),
                           (.you, "Remember something privately"),
                           (.you, "I have an interview at Monzo on Friday"),
                           (.you, "I like flat whites")])
        await learner.runBatches(id, reason: .conversationEnd)
        let sent = stub.requests.flatMap(\.lines).map(\.text).joined(separator: " | ")
        XCTAssertFalse(sent.contains("quit"), sent)
        XCTAssertFalse(sent.contains("Monzo"), sent)
        XCTAssertTrue(sent.contains("flat whites"))
        XCTAssertEqual(learner.vault.records.map(\.text), ["I like flat whites"])
        XCTAssertFalse(learner.archive.meta.summaries.contains { $0.text.contains("quit") })
        // Recall sees them as private lines.
        let hits = learner.searchConversations(MemoryTranscriptQuery(text: "quit job"))
        XCTAssertTrue(hits.contains { $0.isPrivate && $0.speaker == .you })
        XCTAssertEqual(MemoryTranscriptSearch.json(hits[0], calendar: london, pointerOnly: true)["text"]?.stringValue,
                       MemoryTranscriptSearch.privatePointer)
    }

    func testHistoryDeletesWhileTheArchiveIsClosedAreReplayed() async throws {
        let learner = try await make(echo())
        let a = UUID(), b = UUID(), c = UUID()
        talk(learner, a, [(.you, "I park on level 3")])
        talk(learner, b, [(.you, "I like oat milk")])
        talk(learner, c, [(.you, "Bins go out on Tuesday")])
        await learner.runBatches(a, reason: .conversationEnd)
        XCTAssertEqual(learner.vault.records.count, 1)
        learner.archive.end(c, at: Date())
        learner.archive.lockDown()                       // Memory turned off
        learner.forgetConversations([a])
        learner.offRecord(b)
        XCTAssertEqual(learner.archive.state, .off)
        learner.archive.unlock()                         // Memory back on
        XCTAssertNotNil(learner.archive.transcript(a), "still on disk until the replay")
        learner.replayPending()
        XCTAssertNil(learner.archive.transcript(a))
        XCTAssertNil(learner.archive.transcript(b))
        XCTAssertNotNil(learner.archive.transcript(c))
        try await waitUntil { learner.vault.records.isEmpty }
        XCTAssertTrue(learner.vault.records.isEmpty, "the note learned from the forgotten conversation goes too")
        // Nothing left to replay.
        XCTAssertTrue(learner.archive.takePending().isEmpty)
    }

    func testClearAllWhileClosedAndOpenDropsTheDaySummaries() async throws {
        let learner = try await make(echo())
        let a = UUID()
        talk(learner, a, [(.you, "I like oat milk")])
        await learner.runBatches(a, reason: .conversationEnd)
        XCTAssertFalse(learner.archive.meta.summaries.isEmpty)
        learner.forgetConversations(nil)
        XCTAssertTrue(learner.archive.transcripts.isEmpty)
        XCTAssertTrue(learner.archive.meta.summaries.isEmpty, "Clear all drops the day summaries")
        XCTAssertEqual(learner.vault.records.count, 1, "notes stay")
        XCTAssertNil(learner.contextItem()?.range(of: "Recent days"))
    }

    func testForgettingAConversationInsideForgetEverythingsUndoWindowSticks() async throws {
        let learner = try await make(echo())
        let id = UUID()
        talk(learner, id, [(.you, "I like oat milk")])
        await learner.runBatches(id, reason: .conversationEnd)
        XCTAssertEqual(learner.vault.records.count, 1)
        XCTAssertTrue(learner.vault.beginForgetEverything())
        XCTAssertTrue(learner.vault.records.isEmpty)
        learner.forgetConversations([id])
        try await waitUntil { learner.vault.allRecords { _ in true }.isEmpty }
        XCTAssertTrue(learner.vault.undoForgetEverything())
        XCTAssertTrue(learner.vault.records.isEmpty, "Undo does not bring back a forgotten conversation's note")
    }

    func testForgettingAConversationReachesAnExpiredAutoNote() async throws {
        let stub = StubExtractor { r in
            MemoryExtractResult(items: [MemoryExtractItem(text: "Dentist on 3 October", kind: "plan", when: "2026-10-03",
                                                          lineIds: [r.lines[0].id])], daySummary: "")
        }
        let learner = try await make(stub)
        clock.now = Date(timeIntervalSince1970: 1_790_949_720)   // 2 Oct 2026 14:02 UTC
        let id = UUID()
        learner.lineAppended(conversation: id, startedAt: clock.now,
                             line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: "Dentist on 3 October", at: clock.now),
                             addressed: true)
        await learner.runBatches(id, reason: .conversationEnd)
        let plan = try XCTUnwrap(learner.vault.records.first)
        XCTAssertNotNil(plan.expiresAt)
        clock.now = (plan.expiresAt ?? clock.now).addingTimeInterval(60)  // expired, inside the grace period
        learner.forgetConversations([id])
        try await waitUntil { learner.vault.allRecords { $0.source == .autoLearned }.isEmpty }
        XCTAssertTrue(learner.vault.allRecords { $0.source == .autoLearned }.isEmpty)
        XCTAssertTrue(learner.vault.expired.isEmpty)
    }

    func testTheArchiveReSealsWhenTheMasterKeyChanges() async throws {
        let learner = try await make(echo())
        let id = UUID()
        talk(learner, id, [(.you, "I like oat milk")])
        learner.archive.addTombstone("abc")
        learner.archive.flushNow()
        // Restore adopted the iCloud Keychain copy of the master key.
        keys.key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        for hook in learner.vault.onKeyChanged { hook() }
        let reopened = MemoryTranscriptArchive(directory: dir, flushDelay: 0.01)
        reopened.configure(keys: keys)
        reopened.unlock()
        XCTAssertEqual(reopened.transcript(id)?.lines.map(\.text), ["I like oat milk"])
        XCTAssertTrue(reopened.tombstones.contains("abc"), "the tombstones survive")
    }
}

@MainActor
final class MemoryReviewFixArchiveTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("mrf-archive-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testAnUnreadableFileIsQuarantinedNotDeleted() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = UUID().uuidString + ".bin"
        try Data("not sealed under this key".utf8).write(to: dir.appendingPathComponent(name))
        let a = MemoryTranscriptArchive(directory: dir, flushDelay: 0.01)
        a.configure(keys: FakeMemoryKeys())
        a.unlock()
        XCTAssertEqual(a.state, .ready)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("quarantine").appendingPathComponent(name).path))
        a.wipe()
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("quarantine").path))
    }

    func testOlderFilesDecodeWithNewFields() throws {
        let meta = try JSONDecoder().decode(MemoryTranscriptArchive.Meta.self, from: Data(#"{"summaries":[],"tombstones":["a"],"offRecord":[]}"#.utf8))
        XCTAssertEqual(meta.tombstones, ["a"])
        XCTAssertTrue(meta.forgottenShapes.isEmpty)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let id = UUID()
        let json = #"{"id":"\#(id.uuidString)","startedAt":1790000000,"lines":[{"id":"\#(UUID().uuidString)","speaker":"you","text":"hi","at":1790000000}]}"#
        let t = try decoder.decode(MemoryTranscript.self, from: Data(json.utf8))
        XCTAssertEqual(t.id, id)
        XCTAssertEqual(t.lines.first?.isPrivate, nil)
        XCTAssertEqual(t.extractedThrough, 0)
    }
}

@MainActor
final class MemoryReviewFixEngineTests: XCTestCase {
    private var vault: FakeMemoryVault!
    private var host: FakeMemoryHost!
    private var engine: MemoryConversation!

    override func setUp() async throws {
        vault = FakeMemoryVault()
        host = FakeMemoryHost()
        engine = MemoryConversation(vault: vault)
        engine.host = host
        engine.intentWaitSeconds = 0
        engine.settings.autoMode = true
    }

    private func args(_ object: [String: JSONValue]) -> String { JSONValue.object(object).encodedString() }

    private let health = MemoryTranscriptHit(conversationId: UUID(), lineId: UUID(), speaker: .you,
                                             text: "My doctor said my cholesterol is high", at: Date(), score: 1)

    func testAPrivatePastLineIsLensFirstNotReadAloud() async {
        engine.conversationSearch = { _ in [self.health] }
        host.say("what did the doctor say about my blood test")
        let out = await engine.recall(arguments: args(["query": "blood test", "scope": "conversations"]))
        XCTAssertFalse(out.encodedString().contains("cholesterol"), "the model gets a pointer, not the line")
        XCTAssertEqual(out["said"]?.arrayValue?.first?["private"]?.boolValue, true)
        XCTAssertNotEqual(out["delivery"]?.stringValue, MemoryDelivery.aloudOk.rawValue)
        XCTAssertEqual(out["shown"]?.boolValue, true)
        guard case .answer(let hero, _, _)? = host.cards.last?.content else { return XCTFail("the line goes on the lens") }
        XCTAssertTrue(hero.contains("cholesterol"))
    }

    func testAPrivatePastLineWithTheLensOffAsksFirst() async {
        engine.conversationSearch = { _ in [self.health] }
        host.ctx.lensAvailable = false
        host.say("what did the doctor say about my blood test")
        let out = await engine.recall(arguments: args(["query": "blood test"]))
        XCTAssertFalse(out.encodedString().contains("cholesterol"))
        XCTAssertEqual(out["delivery"]?.stringValue, "ask_first")
    }

    func testThePrivateLineIsSaidWhenTheWearerAsksAloud() async {
        engine.conversationSearch = { _ in [self.health] }
        host.say("say it out loud, what did my blood test show")
        let out = await engine.recall(arguments: args(["query": "blood test"]))
        XCTAssertTrue(out.encodedString().contains("cholesterol"))
        XCTAssertEqual(out["delivery"]?.stringValue, MemoryDelivery.aloudOk.rawValue)
    }

    func testAnOrdinaryPastLineStaysAloud() async {
        let hit = MemoryTranscriptHit(conversationId: UUID(), lineId: UUID(), speaker: .you,
                                      text: "Tom from climbing likes the Arch", at: Date(), score: 1)
        engine.conversationSearch = { _ in [hit] }
        host.say("who was Tom from climbing")
        let out = await engine.recall(arguments: args(["query": "Tom climbing"]))
        XCTAssertEqual(out["delivery"]?.stringValue, MemoryDelivery.aloudOk.rawValue)
        XCTAssertTrue(out.encodedString().contains("the Arch"))
        XCTAssertTrue(host.cards.isEmpty)
    }

    func testPrivateSaidLinesBesideNoteHitsAreLensFirst() async {
        let note = FakeMemoryVault.make("Doctor is Dr Patel")
        vault.records = [note]
        vault.recallResult.hits = [MemoryRankedHit(recordId: note.id, score: 3)]
        engine.conversationSearch = { _ in [self.health] }
        host.say("what did the doctor say")
        let out = await engine.recall(arguments: args(["query": "doctor"]))
        XCTAssertFalse(out.encodedString().contains("cholesterol"))
        XCTAssertNotEqual(out["delivery"]?.stringValue, MemoryDelivery.aloudOk.rawValue)
    }
}
