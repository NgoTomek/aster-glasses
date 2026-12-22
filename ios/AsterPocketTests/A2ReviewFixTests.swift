// Patch A2 review fixes (2 Oct): restored codes must come out sealed again, two codes are never swapped,
// a note with a line break cannot block every batch, private notes are not sent to the extractor, Off the
// record and Forget this conversation also remove learned notes and the day summary, and an auto-mode
// remember the wearer did not ask for saves nothing. Synthetic text; stub extractor; nothing here is
// hardware-verified.

import XCTest

private let reviewLondon: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Europe/London")!
    return c
}()

private func reviewLine(_ speaker: MemoryTranscriptLine.Speaker, _ text: String, minute: Int = 0) -> MemoryTranscriptLine {
    MemoryTranscriptLine(id: UUID(), speaker: speaker, text: text, at: Date(timeIntervalSince1970: 1_790_000_000 + Double(minute) * 60))
}

private func reviewRecord(_ text: String, isPrivate: Bool = false) -> MemoryRecord {
    let t = Date(timeIntervalSince1970: 1_790_000_000)
    return MemoryRecord(id: UUID(), kind: .fact, text: text, subject: nil, sealedSpans: [], isPrivate: isPrivate, pinned: false,
                        personId: nil, place: nil, createdAt: t, updatedAt: t, dateUnknown: false, timeZone: "Europe/London",
                        expiresAt: nil, source: .voiceAsked, consentSurface: .phone, version: 1)
}

@MainActor
final class A2ReviewFixExtractionTests: XCTestCase {
    private func batch(_ texts: [String]) -> MemoryExtractionBatch {
        var t = MemoryTranscript(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_790_000_000))
        t.lines = texts.map { reviewLine(.you, $0) }
        return MemoryExtraction.batch(t, notes: [], timeZone: reviewLondon.timeZone)!
    }

    func testARestoredCodeTheSealerWouldMissIsSavedWhollySealed() {
        let b = batch(["The wifi password is hunter2", "My bike lock code is 5512", "The door code is 4471"])
        XCTAssertFalse(b.request.lines.contains { $0.text.contains("hunter2") || $0.text.contains("5512") })
        let result = MemoryExtractResult(items: [
            MemoryExtractItem(text: "[sealed] is the wifi password", kind: "fact", lineIds: ["l0"]),
            MemoryExtractItem(text: "Uses [sealed] as bike lock code", kind: "fact", lineIds: ["l1"]),
            MemoryExtractItem(text: "Door code is [sealed]", kind: "fact", lineIds: ["l2"]),
        ], daySummary: "")
        let (accepted, _) = MemoryExtraction.accept(result, batch: b, existing: [], tombstones: [], calendar: reviewLondon)
        XCTAssertEqual(accepted.map(\.text), ["hunter2 is the wifi password", "Uses 5512 as bike lock code", "Door code is 4471"])
        XCTAssertEqual(accepted.map(\.sealWhole), [true, true, false],
                       "a value the sealer cannot find again in the new wording is sealed as a whole note")
    }

    func testTwoCodesInOneItemAreDroppedNeverSwapped() {
        let b = batch(["The gym PIN is 1111", "The bike code is 2222"])
        let result = MemoryExtractResult(items: [
            MemoryExtractItem(text: "Bike code [sealed], gym PIN [sealed]", kind: "fact", lineIds: ["l0", "l1"]),
        ], daySummary: "")
        let (accepted, rejected) = MemoryExtraction.accept(result, batch: b, existing: [], tombstones: [], calendar: reviewLondon)
        XCTAssertTrue(accepted.isEmpty)
        XCTAssertEqual(rejected[.sealedMismatch], 1)
        XCTAssertNil(MemoryExtraction.restoreSealed("Codes [sealed] and [sealed]", from: ["gym PIN is 1111", "bike code is 2222"]))
    }

    func testWireTextsAreWhatTheServerAccepts() {
        var t = MemoryTranscript(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_790_000_000))
        let decomposed = String(repeating: "e\u{0301}", count: 400)   // 400 characters, 800 code points
        t.lines = [reviewLine(.you, "Gym locker 108\nNear the pool\u{0007}"), reviewLine(.you, decomposed)]
        let notes = [reviewRecord("Gym locker 108\nNear the pool"), reviewRecord("Flat 4\r\n\tsecond floor"),
                     reviewRecord(String(repeating: "a\u{0301}", count: 200))]
        let b = try! XCTUnwrap(MemoryExtraction.batch(t, notes: notes, timeZone: reviewLondon.timeZone))
        let texts = b.request.lines.map(\.text) + b.request.notes
        for text in texts {
            XCTAssertFalse(text.unicodeScalars.contains { $0.properties.generalCategory == .control }, "no control character")
            XCTAssertEqual(text, text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        XCTAssertEqual(b.request.lines[0].text, "Gym locker 108 Near the pool")
        XCTAssertLessThanOrEqual(b.request.lines[1].text.unicodeScalars.count, MemoryExtraction.lineChars)
        XCTAssertEqual(b.request.notes[0], "Gym locker 108 Near the pool")
        XCTAssertEqual(b.request.notes[1], "Flat 4 second floor")
        XCTAssertLessThanOrEqual(b.request.notes[2].unicodeScalars.count, MemoryExtraction.noteChars)
    }

    func testPrivateNotesAreNotSentToTheExtractor() {
        var t = MemoryTranscript(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_790_000_000))
        t.lines = [reviewLine(.you, "I like flat whites")]
        let notes = [reviewRecord("Mum's address is 12 Elm Road", isPrivate: true), reviewRecord("Likes tea")]
        let b = try! XCTUnwrap(MemoryExtraction.batch(t, notes: notes, timeZone: reviewLondon.timeZone))
        XCTAssertEqual(b.request.notes, ["Likes tea"])
    }
}

@MainActor
final class A2ReviewFixLearnerTests: XCTestCase {
    private var dir: URL!
    private var defaults: UserDefaults!
    private var suite = ""
    private let clock = MemoryTestClock()

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("a2-review-\(UUID().uuidString)")
        suite = "a2-review-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
        defaults.removePersistentDomain(forName: suite)
    }

    private func make(_ extractor: StubExtractor) async throws -> MemoryAutoLearner {
        let keys = FakeMemoryKeys()
        let vault = MemoryVault()
        let clock = self.clock
        vault.configure(MemoryVault.Dependencies(keys: keys, store: FakeMemoryStore(), backup: FakeMemoryServer(), workspaceBinding: "ws",
                                                 defaults: defaults, calendar: reviewLondon, now: { clock.now }))
        await vault.unlock()
        try await vault.runMigration(MemoryMigrationPlan(), backup: .phoneOnly)
        let archive = MemoryTranscriptArchive(directory: dir, flushDelay: 0.01)
        archive.configure(keys: keys)
        archive.unlock()
        let learner = MemoryAutoLearner(archive: archive, vault: vault)
        learner.server = extractor
        learner.calendar = reviewLondon
        learner.now = { clock.now }
        learner.undoSeconds = 0
        return learner
    }

    private func talk(_ learner: MemoryAutoLearner, _ id: UUID, _ texts: [String]) {
        for text in texts {
            learner.lineAppended(conversation: id, startedAt: Date(timeIntervalSince1970: 1_790_000_000),
                                 line: reviewLine(.you, text), addressed: true)
        }
    }

    private func everyLine(summary: String) -> StubExtractor {
        StubExtractor { r in
            MemoryExtractResult(items: r.lines.filter { $0.speaker == "user" }.map {
                MemoryExtractItem(text: $0.text, kind: "fact", lineIds: [$0.id])
            }, daySummary: summary)
        }
    }

    func testARewordedCodeIsStoredSealed() async throws {
        let stub = StubExtractor { r in
            MemoryExtractResult(items: [MemoryExtractItem(text: "[sealed] is the wifi password", kind: "fact",
                                                          lineIds: [r.lines[0].id])], daySummary: "")
        }
        let learner = try await make(stub)
        let id = UUID()
        talk(learner, id, ["The wifi password is hunter2"])
        await learner.runBatches(id, reason: .conversationEnd)
        let record = try XCTUnwrap(learner.vault.records.first)
        XCTAssertEqual(record.text, "hunter2 is the wifi password", "kept on the phone")
        XCTAssertFalse(record.maskedText.contains("hunter2"), "never in plain text to the model")
        XCTAssertFalse(record.sealedSpans.isEmpty)
        // The next batch's notes do not carry it either.
        talk(learner, id, ["I like flat whites"])
        await learner.runBatches(id, reason: .conversationEnd)
        XCTAssertFalse(stub.requests.last?.notes.contains { $0.contains("hunter2") } ?? true)
    }

    func testOffTheRecordRemovesLearnedNotesAndTheDaySummary() async throws {
        let learner = try await make(everyLine(summary: "Talked about the dentist."))
        let id = UUID()
        talk(learner, id, ["I'm seeing the dentist on Thursday"])
        await learner.runBatches(id, reason: .turns)
        XCTAssertEqual(learner.vault.records.count, 1)
        XCTAssertEqual(learner.archive.meta.summaries.count, 1)
        learner.offRecord(id)
        for _ in 0..<20 where !learner.vault.records.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(learner.vault.records.isEmpty)
        XCTAssertTrue(learner.archive.meta.summaries.isEmpty)
        XCTAssertNil(learner.contextItem())
    }

    func testForgetThisConversationRemovesItsDaySummary() async throws {
        let learner = try await make(everyLine(summary: "Talked about Mia's visit."))
        let id = UUID()
        talk(learner, id, ["Mia is visiting on Saturday"])
        await learner.runBatches(id, reason: .conversationEnd)
        XCTAssertTrue(learner.contextItem()?.contains("Mia's visit") ?? false)
        learner.forgetConversations([id])
        for _ in 0..<20 where !learner.vault.records.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(learner.contextItem()?.contains("Mia's visit") ?? false)
        XCTAssertTrue(learner.archive.meta.summaries.isEmpty)
    }
}

@MainActor
final class A2ReviewFixEngineTests: XCTestCase {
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

    func testAnAutoModeRememberTheWearerDidNotAskForSavesNothing() async {
        host.say("what time does Tesco close")
        let out = await engine.remember(arguments: args(["fact": "Tesco closes at 10pm", "basis": "user_asked"]))
        XCTAssertEqual(out["saved"]?.boolValue, false)
        XCTAssertEqual(out["error"]?.stringValue, "nothing_to_save")
        XCTAssertTrue(vault.saved.isEmpty)
        host.say("remember Tesco closes at 10")
        let asked = await engine.remember(arguments: args(["fact": "Tesco closes at 10", "basis": "user_asked"]))
        XCTAssertEqual(asked["saved"]?.boolValue, true)
    }
}
