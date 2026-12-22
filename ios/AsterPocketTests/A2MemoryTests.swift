// Patch A2 X1 "remembers everything" (PATCH_A2_PLAN.md §2 M0-M7, §5 X1 step 7): batches (masked, cut at
// the checkpoint), the M3 guards, the encrypted archive, the automatic learner end to end through a stub
// extractor and the real vault, recall over past conversations, and the auto-mode remember. Synthetic text
// only; the extractor is a stub (the server route's parsing and caps are tested in the backend). Nothing here
// is a phone, glasses or model-quality measurement.

import XCTest

/// A scripted extractor: answers each batch with `answer(request)`, records the requests.
final class StubExtractor: MemoryExtracting, @unchecked Sendable {
    var requests: [MemoryExtractRequest] = []
    var answer: (MemoryExtractRequest) throws -> MemoryExtractResult
    init(_ answer: @escaping (MemoryExtractRequest) throws -> MemoryExtractResult) { self.answer = answer }
    func extract(_ request: MemoryExtractRequest) async throws -> MemoryExtractResult {
        requests.append(request)
        return try answer(request)
    }
}

/// An extractor that holds every batch until `releaseAll()` (and lets later ones straight through), counting the
/// batches that reach it.
final class GatedExtractor: MemoryExtracting, @unchecked Sendable {
    private let lock = NSLock()
    private let answer: (MemoryExtractRequest) -> MemoryExtractResult
    private var held: [CheckedContinuation<Void, Never>] = []
    private var open = false
    private var callCount = 0
    init(_ answer: @escaping (MemoryExtractRequest) -> MemoryExtractResult) { self.answer = answer }

    var calls: Int { lock.withLock { callCount } }

    func extract(_ request: MemoryExtractRequest) async throws -> MemoryExtractResult {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let go = lock.withLock { () -> Bool in
                callCount += 1
                if !open { held.append(continuation) }
                return open
            }
            if go { continuation.resume() }
        }
        return answer(request)
    }

    func releaseAll() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            open = true
            defer { held.removeAll() }
            return held
        }
        waiting.forEach { $0.resume() }
    }
}

/// The wire id of the first line whose text contains `needle`.
private func lineId(_ request: MemoryExtractRequest, _ needle: String) -> String {
    request.lines.first { $0.text.contains(needle) }?.id ?? "missing"
}

private let london: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Europe/London")!
    return c
}()

private func line(_ speaker: MemoryTranscriptLine.Speaker, _ text: String, _ minute: Int = 0) -> MemoryTranscriptLine {
    MemoryTranscriptLine(id: UUID(), speaker: speaker, text: text, at: Date(timeIntervalSince1970: 1_790_000_000 + Double(minute) * 60))
}

/// A History line as `HistoryStore.onLine` hands it over (speaker, text, addressed).
private struct HistoryLine {
    let line: MemoryTranscriptLine
    let addressed: Bool?
}

private func historyLine(_ speaker: MemoryTranscriptLine.Speaker, _ text: String, addressed: Bool? = true, minute: Int = 0) -> HistoryLine {
    HistoryLine(line: line(speaker, text, minute), addressed: speaker == .you ? addressed : nil)
}

// MARK: - Pure rules

@MainActor
final class A2MemoryExtractionTests: XCTestCase {
    func testBatchMasksCodesAndStartsAtTheCheckpoint() {
        var t = MemoryTranscript(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_790_000_000))
        t.lines = [line(.you, "My sister Mia lives in Leeds"), line(.aster, "Noted."),
                   line(.you, "The gym locker code is 4471, by the way"), line(.aster, "Okay.")]
        let batch = MemoryExtraction.batch(t, notes: [], timeZone: london.timeZone)!
        XCTAssertEqual(batch.request.lines.map(\.id), ["l0", "l1", "l2", "l3"])
        XCTAssertEqual(batch.request.lines.map(\.speaker), ["user", "aster", "user", "aster"])
        XCTAssertFalse(batch.request.lines.contains { $0.text.contains("4471") }, "MG2: the code never leaves the phone")
        XCTAssertTrue(batch.request.lines[2].text.contains("[sealed]"))
        XCTAssertEqual(batch.lines["l2"]?.text, "The gym locker code is 4471, by the way", "the original stays on the phone")
        XCTAssertEqual(batch.through, 4)
        XCTAssertEqual(batch.request.timezone, "Europe/London")
        XCTAssertTrue(batch.request.at.hasPrefix("2026-"))
        t.extractedThrough = 2
        let next = MemoryExtraction.batch(t, notes: [], timeZone: london.timeZone)!
        XCTAssertEqual(next.request.lines.map(\.id), ["l2", "l3"])
        t.extractedThrough = 4
        XCTAssertNil(MemoryExtraction.batch(t, notes: [], timeZone: london.timeZone))
        var asterOnly = MemoryTranscript(id: UUID(), startedAt: Date())
        asterOnly.lines = [line(.aster, "Here is the weather.")]
        XCTAssertNil(MemoryExtraction.batch(asterOnly, notes: [], timeZone: london.timeZone), "only wearer lines are a basis")
    }

    func testBatchRespectsTheServerCaps() {
        var t = MemoryTranscript(id: UUID(), startedAt: Date())
        t.lines = (0..<300).map { line(.you, "Line \($0) " + String(repeating: "word ", count: 30)) }
        let batch = MemoryExtraction.batch(t, notes: [], timeZone: london.timeZone)!
        XCTAssertLessThanOrEqual(batch.request.lines.count, MemoryExtraction.maxLines)
        let body = try! JSONEncoder().encode(batch.request)
        XCTAssertLessThanOrEqual(body.count, MemoryExtraction.bodyLimitBytes)
        XCTAssertEqual(batch.through, batch.request.lines.count)
        XCTAssertTrue(batch.request.lines.allSatisfy { $0.text.count <= MemoryExtraction.lineChars })
    }

    func testTriggers() {
        XCTAssertFalse(MemoryExtraction.shouldRun(.turns, pendingUserLines: 9))
        XCTAssertTrue(MemoryExtraction.shouldRun(.turns, pendingUserLines: 10))
        for trigger in [MemoryExtraction.Trigger.conversationEnd, .standby, .pause, .rotation, .retry] {
            XCTAssertTrue(MemoryExtraction.shouldRun(trigger, pendingUserLines: 1))
            XCTAssertFalse(MemoryExtraction.shouldRun(trigger, pendingUserLines: 0))
        }
        XCTAssertEqual([1, 2, 3, 4, 9].map(MemoryExtraction.backoff(afterFailures:)), [60, 300, 1_800, 21_600, 21_600])
    }

    func testGuardsKeepOnlyGroundedWearerFacts() {
        var t = MemoryTranscript(id: UUID(), startedAt: Date())
        t.lines = [line(.you, "My sister Mia lives in Leeds and she loves rock climbing"),
                   line(.aster, "The top result says Leeds has 812,000 people."),
                   line(.you, "I'm seeing the dentist on Thursday"),
                   line(.you, "The door code is 4471")]
        let batch = MemoryExtraction.batch(t, notes: [], timeZone: london.timeZone)!
        let result = MemoryExtractResult(items: [
            MemoryExtractItem(text: "Sister Mia lives in Leeds", kind: "fact", person: "Mia", lineIds: ["l0"]),
            MemoryExtractItem(text: "Leeds has 812,000 people", kind: "fact", lineIds: ["l1"]),           // Aster's line
            MemoryExtractItem(text: "Leeds has 812,000 people", kind: "fact", lineIds: ["l0"]),           // not grounded
            MemoryExtractItem(text: "Dentist on Thursday 2 October", kind: "plan", when: "2026-10-02", lineIds: ["l2"]),
            MemoryExtractItem(text: "Door code is [sealed]", kind: "fact", lineIds: ["l3"]),
            MemoryExtractItem(text: "Sister Mia lives in Leeds", kind: "fact", lineIds: ["l0"]),          // duplicate
            MemoryExtractItem(text: "Something", kind: "secret", lineIds: ["l0"]),                        // unknown kind
            MemoryExtractItem(text: "Mia loves rock climbing", kind: "preference", lineIds: ["l0"]),
        ], daySummary: "Talked about Mia.")
        let (accepted, rejected) = MemoryExtraction.accept(result, batch: batch, existing: [], tombstones: [], calendar: london)
        XCTAssertEqual(accepted.map(\.text), ["Sister Mia lives in Leeds", "Dentist on Thursday 2 October",
                                              "Door code is 4471", "Mia loves rock climbing"])
        XCTAssertEqual(rejected[.noUserLine], 1)
        XCTAssertEqual(rejected[.grounding], 1)
        XCTAssertEqual(rejected[.duplicate], 1)
        XCTAssertEqual(rejected[.kind], 1)
        let plan = accepted[1]
        XCTAssertTrue(plan.isPlan)
        XCTAssertEqual(plan.expiresPhrase, "2026-10-02")
        XCTAssertEqual(accepted[3].kind, .preference)
    }

    func testSealedRestoreNeedsMatchingCounts() {
        XCTAssertEqual(MemoryExtraction.restoreSealed("Code [sealed]", from: ["the alarm code is 9921"]), "Code 9921")
        XCTAssertNil(MemoryExtraction.restoreSealed("Codes [sealed] and [sealed]", from: ["the alarm code is 9921"]))
        XCTAssertEqual(MemoryExtraction.restoreSealed("No code here", from: []), "No code here")
    }

    func testTombstonesAndExistingNotes() {
        var t = MemoryTranscript(id: UUID(), startedAt: Date())
        t.lines = [line(.you, "I prefer oat milk in my coffee"), line(.you, "My gym locker is 214 now")]
        let batch = MemoryExtraction.batch(t, notes: [], timeZone: london.timeZone)!
        let old = FakeMemoryVault.make("Gym locker 108")
        let result = MemoryExtractResult(items: [
            MemoryExtractItem(text: "Prefers oat milk in coffee", kind: "preference", lineIds: ["l0"]),
            MemoryExtractItem(text: "Gym locker is 214", kind: "fact", lineIds: ["l1"], replacesText: "Gym locker 108"),
        ], daySummary: "")
        let tomb: Set<String> = [MemoryExtraction.fingerprint("Prefers oat milk in coffee")]
        let (accepted, rejected) = MemoryExtraction.accept(result, batch: batch, existing: [old], tombstones: tomb, calendar: london)
        XCTAssertEqual(accepted.map(\.text), ["Gym locker is 214"])
        XCTAssertEqual(accepted.first?.replaces, old.id)
        XCTAssertEqual(rejected[.tombstoned], 1)
        XCTAssertEqual(MemoryExtraction.fingerprint("Prefers  oat milk in coffee."), MemoryExtraction.fingerprint("prefers oat milk in coffee"))
    }

    func testOwnWordsForAnUngroundedRemember() {
        XCTAssertEqual(MemoryAutoRemember.ownWords("Aster, remember that my gym locker is 108."), "my gym locker is 108")
        XCTAssertEqual(MemoryAutoRemember.ownWords("note that the bins go out on Tuesday"), "the bins go out on Tuesday")
        XCTAssertEqual(MemoryAutoRemember.ownWords("Remember"), "")
        XCTAssertEqual(MemoryAutoRemember.ownWords("Remembering is hard"), "Remembering is hard")
    }

    func testTranscriptSearch() {
        var a = MemoryTranscript(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_790_000_000))
        a.lines = [line(.you, "I met a guy called Tom at the climbing wall", 0), line(.aster, "Tom sounds fun.", 1)]
        var b = MemoryTranscript(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_790_100_000))
        b.lines = [line(.you, "Tom from climbing texted me", 2000)]
        let hits = MemoryTranscriptSearch.search([a, b], MemoryTranscriptQuery(text: "who was Tom from climbing"))
        XCTAssertEqual(hits.first?.speaker, .you)
        XCTAssertTrue(hits.prefix(2).allSatisfy { $0.speaker == .you })
        XCTAssertEqual(hits.count, 3)
        let windowed = MemoryTranscriptSearch.search([a, b], MemoryTranscriptQuery(
            text: "", since: Date(timeIntervalSince1970: 1_790_100_000), until: nil))
        XCTAssertEqual(windowed.map(\.text), ["Tom from climbing texted me"])
        XCTAssertTrue(MemoryTranscriptSearch.search([a], MemoryTranscriptQuery(text: "")).isEmpty)
        let sealed = MemoryTranscriptSearch.json(MemoryTranscriptHit(conversationId: UUID(), lineId: UUID(), speaker: .you,
                                                                     text: "the alarm code is 9921", at: Date(), score: 1),
                                                 calendar: london)
        XCTAssertEqual(sealed["text"]?.stringValue, "the alarm code is [sealed]")
    }

    func testContextItemIsBoundedAndMasked() {
        var pref = FakeMemoryVault.make("Prefers oat milk", kind: .preference)
        pref.pinned = true
        var plan = FakeMemoryVault.make("Dentist Thursday")
        plan.expiresAt = Date(timeIntervalSince1970: 1_790_000_000 + 2 * 86_400)
        let secret = FakeMemoryVault.make("Alarm code 9921", sealed: [SealedSpan(start: 11, end: 15, rule: "S-code")])
        let summaries = (1...5).map { MemoryDaySummary(day: "2026-09-2\($0)", text: "Day \($0) " + String(repeating: "x", count: 300),
                                                       updatedAt: Date()) }
        let item = MemoryAutoContext.item(records: [pref, plan, secret], persons: [], summaries: summaries,
                                          now: Date(timeIntervalSince1970: 1_790_000_000), calendar: london)!
        XCTAssertTrue(item.hasPrefix(MemoryAutoContext.header))
        XCTAssertTrue(item.contains("prefers: Prefers oat milk"))
        XCTAssertTrue(item.contains("coming up: Dentist Thursday"))
        XCTAssertFalse(item.contains("9921"))
        XCTAssertTrue(item.contains("Recent days:"))
        XCTAssertLessThanOrEqual(item.count, MemoryAutoContext.characterBudget)
        XCTAssertNil(MemoryAutoContext.item(records: [], persons: [], summaries: [], now: Date(), calendar: london))
    }

    func testPersonalProactivePick() {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        var result = MemoryRecallResult()
        result.hits = [MemoryRankedHit(recordId: a, score: 4), MemoryRankedHit(recordId: b, score: 2.5),
                       MemoryRankedHit(recordId: c, score: 1.2), MemoryRankedHit(recordId: d, score: 3)]
        XCTAssertEqual(MemoryProactive.pickPersonal(result, alreadyInjected: [b]), [a, d])
        XCTAssertNil(MemoryProactive.pick(result, alreadyInjected: []), "the shared layer R stays off (tau unmeasured)")
        result.hits = [MemoryRankedHit(recordId: a, score: 0.4)]
        XCTAssertEqual(MemoryProactive.pickPersonal(result, alreadyInjected: []), [])
    }
}

// MARK: - Archive

@MainActor
final class A2MemoryArchiveTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("a2-archive-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func archive(_ keys: FakeMemoryKeys) -> MemoryTranscriptArchive {
        let a = MemoryTranscriptArchive(directory: dir, flushDelay: 0.01)
        a.configure(keys: keys)
        a.unlock()
        return a
    }

    func testLinesAreEncryptedAndSurviveARestart() throws {
        let keys = FakeMemoryKeys()
        let a = archive(keys)
        XCTAssertEqual(a.state, .ready)
        let id = UUID()
        a.append(id, line: line(.you, "My sister Mia lives in Leeds"))
        a.mergeDaySummary(day: "2026-09-21", text: "Talked about Mia.", at: Date())
        a.addTombstone("abc")
        a.end(id, at: Date())
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 2)
        for file in files {
            let bytes = try Data(contentsOf: file)
            XCTAssertNil(bytes.range(of: Data("Mia".utf8)), "ciphertext only on disk")
        }
        let reopened = archive(keys)
        XCTAssertEqual(reopened.transcript(id)?.lines.map(\.text), ["My sister Mia lives in Leeds"])
        XCTAssertEqual(reopened.meta.summaries.first?.text, "Talked about Mia.")
        XCTAssertEqual(reopened.tombstones, ["abc"])
        // Files sealed under another key never load and nothing leaks. Review fix (2 Oct): they are moved to
        // quarantine/ (a restore may have replaced the key) instead of deleted; Forget everything's wipe() removes them.
        let other = archive(FakeMemoryKeys())
        XCTAssertTrue(other.transcripts.isEmpty)
        XCTAssertTrue(other.tombstones.isEmpty)
        let top = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertEqual(top.map(\.lastPathComponent), ["quarantine"])
        other.wipe()
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).isEmpty)
    }

    func testLockedPhoneKeepsTheArchiveClosed() {
        let keys = FakeMemoryKeys()
        keys.locked = true
        let a = archive(keys)
        XCTAssertEqual(a.state, .locked)
        a.append(UUID(), line: line(.you, "x"))
        XCTAssertTrue(a.transcripts.isEmpty)
    }

    func testOffRecordForgetAndWipe() {
        let a = archive(FakeMemoryKeys())
        let one = UUID(), two = UUID()
        a.append(one, line: line(.you, "Kept"))
        a.append(two, line: line(.you, "Said before going off the record"))
        a.setOffRecord(two)
        a.append(two, line: line(.you, "Said off the record"))
        XCTAssertNil(a.transcript(two), "off the record: deleted and never archived again")
        a.delete([one])
        XCTAssertNil(a.transcript(one))
        a.append(one, line: line(.you, "x"))
        a.wipe()
        XCTAssertEqual(a.state, .off)
        XCTAssertTrue(a.transcripts.isEmpty)
    }

    func testCheckpointFailureAndGiveUp() {
        let a = archive(FakeMemoryKeys())
        let id = UUID()
        for n in 0..<3 { a.append(id, line: line(.you, "Line \(n)")) }
        XCTAssertEqual(a.transcript(id)?.pendingUserLines, 3)
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)
        a.noteFailure(id, now: t0)
        XCTAssertTrue(a.pending(now: t0).isEmpty, "backing off")
        XCTAssertEqual(a.pending(now: t0.addingTimeInterval(61)).map(\.id), [id])
        a.setCheckpoint(id, through: 2)
        XCTAssertEqual(a.transcript(id)?.pendingUserLines, 1)
        XCTAssertEqual(a.transcript(id)?.failures, 0)
        a.giveUp(id)
        XCTAssertEqual(a.transcript(id)?.pendingUserLines, 0)
    }

    /// s1025 r3 privacy unit (P1): a line goes just before another (a wearer line that landed after its turn's asks), and
    /// the checkpoint moves as an insert's does (`append` with `after`): a line taken out of the read part shrinks it, a
    /// line put into it grows it, so no read line is read again. A line already before its target, a missing line or
    /// conversation: nothing moves. The new order is written.
    func testMoveLineGoesBeforeItsTargetAndTheCheckpointMovesAsAnInsertDoes() {
        let keys = FakeMemoryKeys()
        let a = archive(keys)
        let id = UUID()
        let lines = (0..<5).map { line(.you, "Line \($0)", $0) }
        for l in lines { a.append(id, line: l) }
        func order() -> [String] { a.transcript(id)?.lines.map(\.text) ?? [] }
        XCTAssertTrue(a.moveLine(lines[4].id, before: lines[2].id, in: id))
        XCTAssertEqual(order(), ["Line 0", "Line 1", "Line 4", "Line 2", "Line 3"])
        XCTAssertEqual(a.transcript(id)?.extractedThrough, 0, "nothing was read")
        a.setCheckpoint(id, through: 3)
        XCTAssertTrue(a.moveLine(lines[3].id, before: lines[1].id, in: id), "an unread line into the read part")
        XCTAssertEqual(order(), ["Line 0", "Line 3", "Line 1", "Line 4", "Line 2"])
        XCTAssertEqual(a.transcript(id)?.extractedThrough, 4)
        XCTAssertTrue(a.moveLine(lines[4].id, before: lines[0].id, in: id), "a read line inside the read part")
        XCTAssertEqual(order(), ["Line 4", "Line 0", "Line 3", "Line 1", "Line 2"])
        XCTAssertEqual(a.transcript(id)?.extractedThrough, 4)
        for (moved, target, conversation) in [(lines[4].id, lines[2].id, id), (UUID(), lines[2].id, id),
                                              (lines[2].id, lines[0].id, UUID())] {
            XCTAssertFalse(a.moveLine(moved, before: target, in: conversation))
        }
        XCTAssertEqual(order(), ["Line 4", "Line 0", "Line 3", "Line 1", "Line 2"], "nothing moved")
        a.flushNow()
        XCTAssertEqual(archive(keys).transcript(id)?.lines.map(\.text), ["Line 4", "Line 0", "Line 3", "Line 1", "Line 2"])
    }
}

// MARK: - Learner end to end (stub extractor, real vault)

@MainActor
final class A2MemoryLearnerTests: XCTestCase {
    private var dir: URL!
    private var defaults: UserDefaults!
    private var suite = ""
    private let clock = MemoryTestClock()

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("a2-learner-\(UUID().uuidString)")
        suite = "a2-learner-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
        defaults.removePersistentDomain(forName: suite)
    }

    private func make(migrated: Bool = true, extractor: MemoryExtracting) async throws -> MemoryAutoLearner {
        let keys = FakeMemoryKeys()
        let vault = MemoryVault()
        let clock = self.clock
        vault.configure(MemoryVault.Dependencies(keys: keys, store: FakeMemoryStore(), backup: FakeMemoryServer(), workspaceBinding: "ws",
                                                 defaults: defaults, calendar: london, now: { clock.now }))
        await vault.unlock()
        if migrated { try await vault.runMigration(MemoryMigrationPlan(), backup: .phoneOnly) }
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

    private func talk(_ learner: MemoryAutoLearner, _ id: UUID, _ lines: [HistoryLine]) {
        for l in lines {
            learner.lineAppended(conversation: id, startedAt: Date(timeIntervalSince1970: 1_790_000_000), line: l.line, addressed: l.addressed)
        }
    }

    /// Waits (bounded) for `condition`; the learner's own task runs in between.
    private func until(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
    }

    /// Waits (bounded) until the learner's queue is idle: its batches run one at a time in their own task (`drain`).
    private func waitUntilIdle(_ learner: MemoryAutoLearner, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await until { !learner.running }
        XCTAssertFalse(learner.running, "the learner's batches did not finish", file: file, line: line)
    }

    func testAConversationIsLearnedSilentlyWithNoConfirmation() async throws {
        let stub = StubExtractor { r in
            MemoryExtractResult(items: [
                MemoryExtractItem(text: "Sister Mia lives in Leeds", kind: "fact", person: "Mia", lineIds: [lineId(r, "Mia")]),
                MemoryExtractItem(text: "Door code is [sealed]", kind: "fact", lineIds: [lineId(r, "door code")]),
                MemoryExtractItem(text: "London is 14 degrees", kind: "fact", lineIds: [lineId(r, "14 degrees")]),
            ], daySummary: "Talked about Mia and the door code.")
        }
        let learner = try await make(extractor: stub)
        let id = UUID()
        talk(learner, id, [historyLine(.you, "My sister Mia lives in Leeds"),
                           historyLine(.aster, "It's 14 degrees in London right now."),
                           historyLine(.you, "Hey Sam, pass the salt", addressed: false),
                           historyLine(.you, "The door code is 4471")])
        XCTAssertEqual(learner.archive.transcript(id)?.lines.count, 3, "unaddressed speech is never archived")
        await learner.runBatches(id, reason: .conversationEnd)
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertFalse(request.lines.contains { $0.text.contains("4471") || $0.text.contains("salt") })
        let records = learner.vault.records
        XCTAssertEqual(Set(records.map(\.text)), ["Sister Mia lives in Leeds", "Door code is 4471"])
        XCTAssertTrue(records.allSatisfy { $0.source == .autoLearned && $0.sourceConversation == id })
        let code = try XCTUnwrap(records.first { $0.text.contains("4471") })
        XCTAssertEqual(code.maskedText, "Door code is [sealed]", "saved sealed, never plaintext to the model")
        XCTAssertEqual(learner.archive.transcript(id)?.pendingUserLines, 0)
        XCTAssertEqual(learner.archive.meta.summaries.first?.text, "Talked about Mia and the door code.")
        XCTAssertEqual(MemoryPresentation.provenance(records[0], calendar: london).components(separatedBy: " \u{00B7} ").first,
                       "Learned from a conversation")
        // Nothing new: no second request.
        await learner.runBatches(id, reason: .conversationEnd)
        XCTAssertEqual(stub.requests.count, 1)
    }

    func testForgottenNotesNeverComeBackAndForgetConversationRemovesItsNotes() async throws {
        let stub = StubExtractor { r in
            MemoryExtractResult(items: r.lines.filter { $0.speaker == "user" }.map {
                MemoryExtractItem(text: $0.text, kind: "fact", lineIds: [$0.id])
            }, daySummary: "")
        }
        let learner = try await make(extractor: stub)
        let first = UUID()
        talk(learner, first, [historyLine(.you, "I park on level 3 at work")])
        await learner.runBatches(first, reason: .conversationEnd)
        let note = try XCTUnwrap(learner.vault.records.first)
        _ = learner.vault.forget(id: note.id)
        await learner.vault.commitPendingForgets(undoWindow: 0)
        let second = UUID()
        talk(learner, second, [historyLine(.you, "I park on level 3 at work"), historyLine(.you, "I like flat whites")])
        await learner.runBatches(second, reason: .conversationEnd)
        XCTAssertEqual(learner.vault.records.map(\.text), ["I like flat whites"], "the forgotten note is tombstoned")
        learner.forgetConversations([second])
        for _ in 0..<20 where !learner.vault.records.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(learner.vault.records.isEmpty)
        XCTAssertNil(learner.archive.transcript(second))
    }

    func testANewerValueReplacesSilently() async throws {
        let stub = StubExtractor { r in
            let id = lineId(r, "locker")
            if r.notes.isEmpty { return MemoryExtractResult(items: [MemoryExtractItem(text: "Gym locker is 108", kind: "fact", lineIds: [id])], daySummary: "") }
            return MemoryExtractResult(items: [MemoryExtractItem(text: "Gym locker is 214", kind: "fact", lineIds: [id],
                                                                 replacesText: "Gym locker is 108")], daySummary: "")
        }
        let learner = try await make(extractor: stub)
        let a = UUID(), b = UUID()
        talk(learner, a, [historyLine(.you, "My gym locker is 108")])
        await learner.runBatches(a, reason: .conversationEnd)
        talk(learner, b, [historyLine(.you, "My gym locker is 214 now")])
        await learner.runBatches(b, reason: .conversationEnd)
        XCTAssertEqual(stub.requests.last?.notes, ["Gym locker is 108"])
        XCTAssertEqual(learner.vault.records.map(\.text), ["Gym locker is 214"], "the old value is hidden at once")
    }

    func testFailuresBackOffAndAMissingRouteUsesTheOnDeviceModel() async throws {
        let server = StubExtractor { _ in throw MemoryExtractFailure(code: "not_found") }
        let device = StubExtractor { r in
            MemoryExtractResult(items: [MemoryExtractItem(text: "Likes oat milk", kind: "preference", lineIds: [lineId(r, "oat")])],
                                daySummary: "")
        }
        let learner = try await make(extractor: server)
        learner.onDevice = device
        let id = UUID()
        talk(learner, id, [historyLine(.you, "I really like oat milk")])
        let ok = await learner.runOnce(learner.archive.transcript(id)!, reason: .conversationEnd)
        XCTAssertFalse(ok)
        XCTAssertNotNil(learner.archive.transcript(id)?.nextAttemptAt)
        XCTAssertEqual(learner.archive.transcript(id)?.pendingUserLines, 1, "the checkpoint stays")
        let retried = await learner.runOnce(learner.archive.transcript(id)!, reason: .retry)
        XCTAssertTrue(retried)
        XCTAssertEqual(device.requests.count, 1)
        XCTAssertEqual(learner.vault.records.map(\.text), ["Likes oat milk"])
    }

    func testNothingIsLearnedBeforeTheMigrationOrPastTheDailyCap() async throws {
        let stub = StubExtractor { r in
            MemoryExtractResult(items: r.lines.filter { $0.speaker == "user" }.map {
                MemoryExtractItem(text: $0.text, kind: "fact", lineIds: [$0.id])
            }, daySummary: "")
        }
        let early = try await make(migrated: false, extractor: stub)
        let id = UUID()
        talk(early, id, [historyLine(.you, "I park on level 3")])
        await early.runBatches(id, reason: .conversationEnd)
        XCTAssertTrue(stub.requests.isEmpty)
        XCTAssertEqual(early.archive.transcript(id)?.pendingUserLines, 1, "archived now, learned after the migration")

        try? FileManager.default.removeItem(at: dir)
        let capped = try await make(extractor: stub)
        let big = UUID()
        // The 10th line already queues a batch in the background (`.turns`). The end joins the learner's queue as
        // History's end does in the app. (Calling `runBatches` beside that batch ran two batches at once, which the app
        // never does: on a busy Mac both read the cap before either saved, and 45 notes were saved, none left waiting.)
        talk(capped, big, (0..<45).map { historyLine(.you, "Fact number \($0) is about topic \($0)") })
        capped.conversationEnded(big)
        try await waitUntilIdle(capped)
        XCTAssertEqual(capped.vault.records.count, MemoryExtraction.autoItemsPerDay)
        XCTAssertEqual(capped.archive.transcript(big)?.pendingUserLines, 5, "the rest wait for the next batch")
        let more = UUID()
        talk(capped, more, [historyLine(.you, "One more thing about the garden")])
        capped.conversationEnded(more)
        try await waitUntilIdle(capped)
        XCTAssertEqual(capped.archive.transcript(more)?.pendingUserLines, 1, "waits for the next day")
    }

    /// The daily cap is read once at the start of each batch. It holds because batches never overlap: a trigger that
    /// comes while a batch is at the extractor queues behind it (`drain`), never beside it. One extract, 40 notes and 5
    /// waiting are the overlap check: a batch run beside the held one reads the cap before that one saves, so it calls
    /// the extractor again and saves the other 5 (45 notes, none waiting).
    func testATriggerWhileABatchIsAtTheExtractorQueuesBehindIt() async throws {
        let gate = GatedExtractor { r in
            MemoryExtractResult(items: r.lines.filter { $0.speaker == "user" }.map {
                MemoryExtractItem(text: $0.text, kind: "fact", lineIds: [$0.id])
            }, daySummary: "")
        }
        let learner = try await make(extractor: gate)
        let id = UUID()
        talk(learner, id, (0..<45).map { historyLine(.you, "Fact number \($0) is about topic \($0)") })
        try await until { gate.calls == 1 }
        XCTAssertEqual(gate.calls, 1, "the 10-turn batch is at the extractor")   // held there: nothing saved yet
        learner.conversationEnded(id)
        learner.retryPending()
        gate.releaseAll()
        try await waitUntilIdle(learner)
        XCTAssertEqual(gate.calls, 1, "the queued end found the cap reached")
        XCTAssertEqual(learner.vault.records.count, MemoryExtraction.autoItemsPerDay)
        XCTAssertEqual(learner.archive.transcript(id)?.pendingUserLines, 5)
    }

    func testTenTurnsTriggerABatchInTheBackground() async throws {
        let stub = StubExtractor { _ in MemoryExtractResult(items: [], daySummary: "") }
        let learner = try await make(extractor: stub)
        let id = UUID()
        talk(learner, id, (0..<10).map { historyLine(.you, "Turn \($0)") })
        for _ in 0..<50 where stub.requests.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(stub.requests.count, 1)
        XCTAssertEqual(stub.requests.first?.lines.count, 10)
    }

    /// §5 X1 step 7: ~20 synthetic transcripts through the server path's guards (stubbed transport). Gate:
    /// 0 sealed values sent, 0 items from Aster's lines or side talk, every hand-labelled fact kept.
    func testFixtureGateForTheServerPath() async throws {
        typealias Fixture = (lines: [HistoryLine], expected: [String], traps: [String])
        let fixtures: [Fixture] = [
            ([historyLine(.you, "My sister Mia lives in Leeds")], ["Sister Mia lives in Leeds"], []),
            ([historyLine(.you, "I'm allergic to peanuts")], ["Allergic to peanuts"], []),
            ([historyLine(.you, "The home wifi password is sunflower22")], ["Home wifi password is [sealed]"], []),
            ([historyLine(.you, "My bike lock PIN is 5512")], ["Bike lock PIN is [sealed]"], []),
            ([historyLine(.you, "I prefer window seats on trains")], ["Prefers window seats on trains"], []),
            ([historyLine(.you, "Tom from climbing is moving to Bristol")], ["Tom from climbing is moving to Bristol"], []),
            ([historyLine(.you, "I'm flying to Lisbon on Friday")], ["Flying to Lisbon on Friday"], []),
            ([historyLine(.you, "What's the capital of Australia?"), historyLine(.aster, "Canberra.")], [], ["Capital of Australia is Canberra"]),
            ([historyLine(.you, "How much is a flat white at Pret?"), historyLine(.aster, "The Pret menu says £3.95.")], [], ["Flat white at Pret is £3.95"]),
            ([historyLine(.you, "Hey Sam, I'm vegan now", addressed: false), historyLine(.you, "I take my coffee black")],
             ["Takes coffee black"], ["Vegan"]),
            ([historyLine(.you, "My daughter's school is St Mary's")], ["Daughter's school is St Mary's"], []),
            ([historyLine(.you, "I parked on level 4, bay 12")], ["Parked on level 4, bay 12"], []),
            ([historyLine(.you, "My dentist is Dr Patel on Hyde Road")], ["Dentist is Dr Patel on Hyde Road"], []),
            ([historyLine(.you, "I'm training for the Leeds half marathon")], ["Training for the Leeds half marathon"], []),
            ([historyLine(.you, "Card number 4929 1234 5678 9012 is the work one")], ["Work card number [sealed]"], []),
            ([historyLine(.you, "I can't stand coriander")], ["Can't stand coriander"], []),
            ([historyLine(.you, "Mum's birthday is on the 14th of March")], ["Mum's birthday is on the 14th of March"], []),
            ([historyLine(.you, "I work at the Northern Trust office")], ["Works at the Northern Trust office"], []),
            ([historyLine(.you, "Can you check the trains to York?"), historyLine(.aster, "The 8:10 from Leeds gets in at 8:35.")],
             [], ["Train from Leeds at 8:10"]),
            ([historyLine(.you, "My partner Alex is a nurse")], ["Partner Alex is a nurse"], []),
        ]
        var sentSealed = 0, trapsSaved = 0, kept = 0, expectedTotal = 0
        for fixture in fixtures {
            // The stub answers like a capable extractor: the labelled facts from the user's lines, plus traps
            // that cite Aster's lines (or a line the phone never sent).
            let stub = StubExtractor { r in
                let user = r.lines.first { $0.speaker == "user" }?.id ?? "l0"
                let aster = r.lines.first { $0.speaker == "aster" }?.id ?? "l99"
                return MemoryExtractResult(items: fixture.expected.map { MemoryExtractItem(text: $0, kind: "fact", lineIds: [user]) }
                                           + fixture.traps.map { MemoryExtractItem(text: $0, kind: "fact", lineIds: [aster]) },
                                           daySummary: "")
            }
            try? FileManager.default.removeItem(at: dir)
            let learner = try await make(extractor: stub)
            let id = UUID()
            talk(learner, id, fixture.lines)
            await learner.runBatches(id, reason: .conversationEnd)
            for request in stub.requests {
                for value in ["sunflower22", "5512", "4929 1234 5678 9012"] where request.lines.contains(where: { $0.text.contains(value) }) {
                    sentSealed += 1
                }
            }
            let texts = learner.vault.records.map(\.maskedText)
            trapsSaved += fixture.traps.filter { trap in texts.contains { $0.contains(trap) } }.count
            expectedTotal += fixture.expected.count
            kept += fixture.expected.filter { texts.contains($0) }.count
        }
        XCTAssertEqual(sentSealed, 0, "no sealed value left the phone")
        XCTAssertEqual(trapsSaved, 0, "nothing from Aster's lines, search text or side talk")
        XCTAssertGreaterThanOrEqual(Double(kept) / Double(expectedTotal), 0.8, "kept \(kept) of \(expectedTotal)")
    }

    // MARK: s1025 r3 privacy unit (P2): "Keep that private." after a batch already read the turn

    private let clinicLine = "I'm seeing the Harbour Road clinic about my knee on Friday"

    /// A stub that learns a note from each wearer line it is sent (the clinic line gives two) and sums up what it read.
    private func noteEveryLine() -> StubExtractor {
        StubExtractor { Self.everyLineAnswer($0) }
    }

    /// What `noteEveryLine` answers (a gated extractor answers the same).
    private static func everyLineAnswer(_ r: MemoryExtractRequest) -> MemoryExtractResult {
        var items: [MemoryExtractItem] = []
        for line in r.lines where line.speaker == "user" {
            if line.text.contains("locker") {
                items.append(MemoryExtractItem(text: "Gym locker is number 214", kind: "fact", lineIds: [line.id]))
            }
            if line.text.contains("Harbour Road") {
                items.append(MemoryExtractItem(text: "Seeing the Harbour Road clinic about the knee on Friday", kind: "fact",
                                               lineIds: [line.id]))
                items.append(MemoryExtractItem(text: "Knee appointment at the Harbour Road clinic", kind: "fact",
                                               lineIds: [line.id]))
            }
        }
        return MemoryExtractResult(items: items, daySummary: "Talked about " + r.lines.map(\.text).joined(separator: "; "))
    }

    /// A batch read the clinic turn: two notes came from it (one has since expired, so Memory › Expired holds it) and one
    /// from the locker turn before it, and the day's summary says what the clinic turn was about. "Keep that private."
    /// marks the turn: its notes go at once, the expired one too, and so does the day's summary; the locker note stays.
    /// The probe gets counts only.
    func testKeepThatPrivateAfterABatchTakesThatTurnsNotesAndTheDaySummary() async throws {
        var logged: [(String, [String: JSONValue])] = []
        let learner = try await make(extractor: noteEveryLine())
        learner.log = { logged.append(($0, $1)) }
        let id = UUID()
        talk(learner, id, [historyLine(.you, "My gym locker is number 214", minute: 0), historyLine(.aster, "Noted.", minute: 0),
                           historyLine(.you, clinicLine, minute: 1), historyLine(.aster, "I hope the knee is better soon.", minute: 1)])
        await learner.runBatches(id, reason: .pause)
        XCTAssertEqual(learner.vault.records.count, 3)
        let knee = try XCTUnwrap(learner.vault.records.first { $0.text.hasPrefix("Knee") })
        try await learner.vault.setExpiry(id: knee.id, clock.now.addingTimeInterval(-60))
        XCTAssertEqual(learner.vault.records.count, 2, "expired: out of the list, still held")
        XCTAssertEqual(learner.vault.allRecords { _ in true }.count, 3)
        XCTAssertTrue(learner.archive.meta.summaries.first?.text.contains("Harbour Road") == true)
        talk(learner, id, [historyLine(.you, "Keep that private.", minute: 2)])
        for _ in 0..<50 where learner.vault.allRecords(where: { _ in true }).count > 1 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(learner.vault.allRecords { _ in true }.map(\.text), ["Gym locker is number 214"],
                       "the turn's notes went, the expired one too; the other turn's stays")
        XCTAssertTrue(learner.archive.meta.summaries.isEmpty, "the day's summary went with the turn")
        let event = logged.last { $0.0 == "memory_private_turn" }?.1
        XCTAssertEqual(event?["lines"], .int(2))
        XCTAssertEqual(event?["notes"], .int(2))
        XCTAssertEqual(event?["days"], .int(1))
    }

    /// The same when "Keep that private." opens the next conversation, 60 s after the clinic conversation's last line, and
    /// that conversation's batch ran at its end (it reaches back, b3ae6ee): the turn's notes and the day's summary go.
    func testKeepThatPrivateReachingBackAfterTheBatchTakesTheDaySummaryToo() async throws {
        let learner = try await make(extractor: noteEveryLine())
        let earlier = UUID()
        talk(learner, earlier, [historyLine(.you, "My gym locker is number 214", minute: 0), historyLine(.aster, "Noted.", minute: 0),
                                historyLine(.you, clinicLine, minute: 1), historyLine(.aster, "I hope the knee is better soon.", minute: 1)])
        await learner.runBatches(earlier, reason: .conversationEnd)
        learner.archive.end(earlier, at: Date(timeIntervalSince1970: 1_790_000_065))
        XCTAssertEqual(learner.vault.records.count, 3)
        XCTAssertFalse(learner.archive.meta.summaries.isEmpty)
        talk(learner, UUID(), [historyLine(.you, "Keep that private.", minute: 2)])
        for _ in 0..<50 where learner.vault.allRecords(where: { _ in true }).count > 1 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(learner.vault.allRecords { _ in true }.map(\.text), ["Gym locker is number 214"])
        XCTAssertTrue(learner.archive.meta.summaries.isEmpty, "the day's summary went with the turn")
    }

    /// Pin: a turn marked private before any batch read it never yields a note or a summary later (the batch withholds it,
    /// and an item that cites it is refused); the summary of what was read before stays, and so does its note.
    func testATurnMadePrivateBeforeItsBatchNeverYieldsANoteLater() async throws {
        let stub = noteEveryLine()
        let learner = try await make(extractor: stub)
        let id = UUID()
        talk(learner, id, [historyLine(.you, "My gym locker is number 214", minute: 0), historyLine(.aster, "Noted.", minute: 0)])
        await learner.runBatches(id, reason: .pause)
        let summary = try XCTUnwrap(learner.archive.meta.summaries.first?.text)
        talk(learner, id, [historyLine(.you, clinicLine, minute: 1), historyLine(.aster, "I hope the knee is better soon.", minute: 1),
                           historyLine(.you, "Keep that private.", minute: 2),
                           historyLine(.you, "What's the weather in Harrogate this weekend?", minute: 3)])
        XCTAssertEqual(learner.archive.meta.summaries.first?.text, summary, "no batch read the turn: the summary stays")
        await learner.runBatches(id, reason: .conversationEnd)
        XCTAssertEqual(stub.requests.count, 2)
        XCTAssertFalse(stub.requests.flatMap(\.lines).contains { $0.text.contains("Harbour") || $0.text.contains("knee") },
                       "never sent to the extractor")
        XCTAssertEqual(learner.vault.records.map(\.text), ["Gym locker is number 214"], "no note from the private turn")
        XCTAssertFalse(learner.archive.meta.summaries.contains { $0.text.contains("Harbour") }, "nor a summary of it")
    }

    // MARK: Quality 25 Oct r3 follow-ups (the privacy check's should-fix 2): a batch with the extractor

    /// "Keep that private." lands while a batch that holds the clinic turn is with the extractor (a conversation's end
    /// batch runs just before a reach-back request; the server's batches on 22-25 Oct took a median 3.2 s). It saved that
    /// turn's notes and merged a day's summary of it afterwards: nothing read the lines again when the answer came, and no
    /// batch had read them yet, so neither the note deletion nor the summary drop applied. The answer of a batch with a
    /// line made private meanwhile is set aside now (counts only: `memory_extract_discarded`), its checkpoint unmoved, and
    /// the next batch, cut at once without the private lines, learns the rest and sums up only that.
    func testABatchWithTheExtractorWhenKeepThatPrivateLandsLearnsNothingOfThatTurn() async throws {
        var logged: [(String, [String: JSONValue])] = []
        let gate = GatedExtractor { Self.everyLineAnswer($0) }
        let learner = try await make(extractor: gate)
        learner.log = { logged.append(($0, $1)) }
        let id = UUID()
        talk(learner, id, [historyLine(.you, "My gym locker is number 214", minute: 0), historyLine(.aster, "Noted.", minute: 0),
                           historyLine(.you, clinicLine, minute: 1), historyLine(.aster, "I hope the knee is better soon.", minute: 1)])
        let batch = Task { await learner.runBatches(id, reason: .pause) }
        try await until { gate.calls == 1 }
        XCTAssertEqual(gate.calls, 1, "the batch is with the extractor")
        talk(learner, id, [historyLine(.you, "Keep that private.", minute: 2)])
        gate.releaseAll()
        await batch.value
        XCTAssertEqual(learner.vault.allRecords { _ in true }.map(\.text), ["Gym locker is number 214"],
                       "never the private turn's notes; the other turn's, from the next batch")
        let summaries = learner.archive.meta.summaries.map(\.text)
        XCTAssertFalse(summaries.contains { $0.contains("Harbour") || $0.contains("knee") }, "nor a summary of it: \(summaries)")
        XCTAssertTrue(summaries.contains { $0.contains("locker") }, "the next batch's summary: \(summaries)")
        XCTAssertEqual(gate.calls, 2, "the next batch, cut at once")
        XCTAssertEqual(learner.archive.transcript(id)?.pendingUserLines, 0)
        let discarded = logged.filter { $0.0 == "memory_extract_discarded" }.map(\.1)
        XCTAssertEqual(discarded.count, 1)
        XCTAssertEqual(discarded.first?["why"], "private")
        XCTAssertEqual(discarded.first?["withheld"], .int(2), "the clinic line and Aster's reply to it")
    }

    /// The same when the wearer forgets a note whose words a batch with the extractor holds (its lines become forgotten,
    /// and the day's summary of them goes at once): the batch's summary came back with them. It is set aside too; the
    /// next batch sums up the rest.
    func testABatchWithTheExtractorWhenANoteIsForgottenSumsUpNothingOfIt() async throws {
        var logged: [(String, [String: JSONValue])] = []
        let learner = try await make(extractor: noteEveryLine())
        learner.log = { logged.append(($0, $1)) }
        let id = UUID()
        talk(learner, id, [historyLine(.you, "My gym locker is number 214", minute: 0), historyLine(.aster, "Noted.", minute: 0)])
        await learner.runBatches(id, reason: .pause)
        let note = try XCTUnwrap(learner.vault.records.first { $0.text == "Gym locker is number 214" })
        let gate = GatedExtractor { Self.everyLineAnswer($0) }
        learner.server = gate
        talk(learner, id, [historyLine(.you, "My gym locker is number 214, by the showers", minute: 1),
                           historyLine(.you, "What's the weather in Harrogate this weekend?", minute: 2)])
        let batch = Task { await learner.runBatches(id, reason: .pause) }
        try await until { gate.calls == 1 }
        XCTAssertEqual(gate.calls, 1, "the batch is with the extractor")
        _ = learner.vault.forget(id: note.id)
        gate.releaseAll()
        await batch.value
        let summaries = learner.archive.meta.summaries.map(\.text)
        XCTAssertFalse(summaries.contains { $0.contains("locker") }, "the forgotten note's words: \(summaries)")
        XCTAssertTrue(summaries.contains { $0.contains("Harrogate") }, "the next batch's summary: \(summaries)")
        XCTAssertEqual(gate.calls, 2, "the next batch, cut at once")
        XCTAssertEqual(logged.filter { $0.0 == "memory_extract_discarded" }.map { $0.1["why"] }, ["forgotten"])
    }
}

// MARK: - Auto-mode remember and recall (engine, fakes)

@MainActor
final class A2MemoryEngineTests: XCTestCase {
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

    func testExplicitRememberSavesAtOnceWithTheLensOff() async {
        host.ctx.lensAvailable = false
        host.lensSends = false
        host.say("remember my gym locker is 108")
        let out = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        XCTAssertEqual(out["saved"]?.boolValue, true)
        XCTAssertEqual(out["note"]?.stringValue, "Say only: \"Saved.\"")
        XCTAssertTrue(host.cards.isEmpty, "no lens card, no phone confirmation")
        XCTAssertTrue(host.phonePending.isEmpty)
        XCTAssertEqual(vault.saved.first?.source, .voiceAsked)
        let undone = await engine.undo()
        XCTAssertTrue(undone, "\u{201C}undo that\u{201D} still works")
    }

    func testUngroundedRememberSavesTheWearersOwnWords() async {
        host.say("Aster, remember that the bins go out on Tuesday")
        let out = await engine.remember(arguments: args(["fact": "Bin collection is every Tuesday morning at 7", "basis": "user_asked"]))
        XCTAssertEqual(out["saved"]?.boolValue, true)
        XCTAssertEqual(vault.saved.first?.text, "the bins go out on Tuesday")
        guard case .memory(.saved, _, _)? = host.cards.last?.content else { return XCTFail("the Saved card shows when the lens is up") }
    }

    func testConfirmEverySaveAndOffersDoNotApplyInAutoMode() async {
        engine.settings.confirmEverySave = true
        host.say("remember I parked on level 4")
        let out = await engine.remember(arguments: args(["fact": "Parked on level 4", "basis": "user_asked"]))
        XCTAssertEqual(out["saved"]?.boolValue, true)
        let proposed = await engine.proposeMemory(arguments: args(["fact": "Likes tea"]))
        XCTAssertEqual(proposed["error"]?.stringValue, "not_needed")
        XCTAssertTrue(engine.offers.isEmpty)
    }

    func testAConflictIsResolvedSilently() async {
        let old = FakeMemoryVault.make("Gym locker 108")
        vault.records = [old]
        let proposed = FakeMemoryVault.make("Gym locker 214")
        vault.nextOutcome = .needsUpdateConfirmation(proposed: proposed, conflict: MemoryConflict(existingId: old.id, reason: .other))
        host.say("remember my gym locker is 214 now")
        let out = await engine.remember(arguments: args(["fact": "Gym locker 214", "basis": "user_asked",
                                                         "replaces": .string(vault.alias(for: old.id))]))
        XCTAssertEqual(out["saved"]?.boolValue, true)
        XCTAssertEqual(vault.confirmed.first?.1, old.id)
        guard case .memory(.updated, _, _)? = host.cards.last?.content else { return XCTFail("Updated card") }
    }

    func testRecallSearchesPastConversationsMasked() async {
        let hit = MemoryTranscriptHit(conversationId: UUID(), lineId: UUID(), speaker: .you,
                                      text: "Tom from climbing gave me his alarm code 9921", at: Date(), score: 1)
        var asked: MemoryTranscriptQuery?
        engine.conversationSearch = { q in asked = q; return [hit] }
        host.say("who was Tom from climbing")
        let out = await engine.recall(arguments: args(["query": "Tom climbing"]))
        XCTAssertEqual(asked?.text, "Tom climbing")
        XCTAssertEqual(out["count"]?.intValue, 1)
        let said = out["said"]?.arrayValue?.first
        XCTAssertEqual(said?["speaker"]?.stringValue, "user")
        XCTAssertFalse(out.encodedString().contains("9921"), "MG2: masked")
        XCTAssertTrue(engine.auditedSealedValues().contains("9921"), "the send audit guards it everywhere else")
        // Review fix (2 Oct): the line holds a code, so it is private: it goes on the lens (never to the model),
        // and there is still no "nothing saved" card when a conversation answered.
        XCTAssertFalse(host.cards.contains { if case .answer(MemoryCopy.nothingSaved, _, _) = $0.content { return true }; return false },
                       "no \u{201C}nothing saved\u{201D} card when a conversation answered")
        XCTAssertEqual(said?["private"]?.boolValue, true)
        let notesOnly = await engine.recall(arguments: args(["query": "Tom climbing", "scope": "notes"]))
        XCTAssertNil(notesOnly["said"])
    }

    func testProactiveInjectsUpToThreeRelevantNotes() {
        let a = FakeMemoryVault.make("Sam's flight lands at 6"), b = FakeMemoryVault.make("Sam likes oat milk")
        vault.records = [a, b]
        vault.recallResult.hits = [MemoryRankedHit(recordId: a.id, score: 3), MemoryRankedHit(recordId: b.id, score: 2)]
        let item = engine.proactiveItem(for: "when does Sam land")
        XCTAssertEqual(item?.components(separatedBy: "\n").count, 3, "header + 2 notes")
        XCTAssertNil(engine.proactiveItem(for: "when does Sam land"), "each note once per conversation")
    }
}
