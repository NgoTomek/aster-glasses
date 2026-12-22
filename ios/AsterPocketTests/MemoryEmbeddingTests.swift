// Build B package O: the pure parts of on-device memory embeddings (docs/BUILD_B_PLAN.md §5 O items
// 1-2; MemoryEmbedding.swift): cosine / hybrid score, the WordPiece tokenizer on hand-checked cases,
// the hybrid ranking with a fake embedder, the vault's vector cache (maskedText only, RAM only,
// rebuilt on change, dropped on lock-down) and the keyword fallback. Synthetic text only; timings are
// simulator time, never a phone claim.

import XCTest

/// A deterministic "embedder": one dimension per concept word group, L2-normalised.
final class FakeConceptEmbedder: MemoryTextEmbedder, @unchecked Sendable {
    let dimension = 6
    static let concepts: [[String]] = [
        ["amoxicillin", "penicillin", "antibiotic"],
        ["locker", "gym"],
        ["wifi", "password", "internet"],
        ["park", "car", "parked"],
        ["birthday", "born"],
    ]
    private let lock = NSLock()
    private(set) var texts: [String] = []
    var failQuery = false

    var calls: Int { lock.withLock { texts.count } }

    func embed(_ text: String, asQuery: Bool) -> [Float]? {
        lock.withLock { texts.append(text) }
        if asQuery, failQuery { return nil }
        let words = text.lowercased().split { !$0.isLetter }.map(String.init)
        var v = [Float](repeating: 0, count: dimension)
        for (i, group) in Self.concepts.enumerated() { v[i] = Float(words.filter { group.contains($0) }.count) }
        v[dimension - 1] = 0.1
        return MemoryHybrid.normalised(v)
    }
}

@MainActor
final class MemoryEmbeddingTests: XCTestCase {
    // MARK: Score

    func testCosineAndHybridScore() {
        XCTAssertEqual(MemoryHybrid.cosine([1, 0], [1, 0]), 1, accuracy: 1e-9)
        XCTAssertEqual(MemoryHybrid.cosine([1, 0], [0, 1]), 0, accuracy: 1e-9)
        XCTAssertEqual(MemoryHybrid.cosine([2, 0], [3, 0]), 1, accuracy: 1e-9, "not just a dot product")
        XCTAssertEqual(MemoryHybrid.cosine([1, 0], [1, 0, 0]), 0, "dimension mismatch")
        XCTAssertEqual(MemoryHybrid.cosine([0, 0], [1, 0]), 0, "zero vector")
        XCTAssertEqual(MemoryHybrid.score(keywordNormalised: 0.5, cosine: nil, boost: 0.15), 0.65, accuracy: 1e-12,
                       "no cosine: today's keyword score exactly")
        XCTAssertEqual(MemoryHybrid.score(keywordNormalised: 0.5, cosine: 0.8, boost: 0.15), 0.55 * 0.5 + 0.35 * 0.8 + 0.15,
                       accuracy: 1e-12)
        XCTAssertNil(MemoryHybrid.normalised([0, 0]))
        XCTAssertNil(MemoryHybrid.normalised([.nan, 1]))
        XCTAssertEqual(MemoryHybrid.normalised([3, 4])!, [0.6, 0.8])
    }

    // MARK: Tokenizer (hand-built vocab; exact parity with bge's vocab is MemoryEmbeddingGateTests)

    private func tinyTokenizer() -> MemoryWordPiece {
        var lines = [String](repeating: "", count: 110)
        lines[0] = "[PAD]"; lines[100] = "[UNK]"; lines[101] = "[CLS]"; lines[102] = "[SEP]"
        lines += ["gym", "locker", "is", "10", "##8", ",", "code", "cafe", "un", "##want", "##ed", "'", "s", "mum", ".", "£", "##4"]
        return MemoryWordPiece(vocabLines: lines)
    }

    func testWordPieceBasics() {
        let t = tinyTokenizer()
        let id = { (s: String) in t.vocab[s]! }
        let enc = t.encode("Gym locker is 108, code", length: 12)
        XCTAssertEqual(enc.ids, [101, id("gym"), id("locker"), id("is"), id("10"), id("##8"), id(","), id("code"), 102, 0, 0, 0])
        XCTAssertEqual(enc.mask, [1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0])
        // Lower case + accent strip ("Café" -> cafe), greedy longest match, [UNK] for an unsplittable word.
        XCTAssertEqual(t.encode("CAFÉ unwanted xyz", length: 8).ids, [101, id("cafe"), id("un"), id("##want"), id("##ed"), 100, 102, 0])
        // Punctuation splits ("Mum's" -> mum ' s); control characters vanish; tabs are spaces.
        XCTAssertEqual(MemoryWordPiece.basicTokens("Mum's\u{0007}\tcafe."), ["mum", "'", "s", "cafe", "."])
        // Truncation keeps [CLS] … [SEP] in `length`.
        let cut = t.encode("gym gym gym gym gym gym", length: 5)
        XCTAssertEqual(cut.ids, [101, id("gym"), id("gym"), id("gym"), 102])
        XCTAssertEqual(cut.mask, [1, 1, 1, 1, 1])
        XCTAssertEqual(MemoryWordPiece.basicTokens("a\u{4E2D}b"), ["a", "\u{4E2D}", "b"], "CJK characters stand alone")
        XCTAssertEqual(t.wordPiece(String(repeating: "a", count: 101)), [100], "over 100 characters is [UNK]")
    }

    // MARK: Hybrid ranking with a fake embedder

    private func record(_ text: String, kind: MemoryKind = .fact, daysAgo: Double = 3) -> MemoryRecord {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let created = now.addingTimeInterval(-daysAgo * 86_400)
        return MemoryRecord(id: UUID(), kind: kind, text: text, subject: nil, sealedSpans: [], isPrivate: false, pinned: false,
                            personId: nil, place: nil, createdAt: created, updatedAt: created, dateUnknown: false,
                            timeZone: "Europe/London", expiresAt: nil, source: .voiceAsked, consentSurface: .lens, version: 1)
    }

    private func vectors(_ query: String, _ records: [MemoryRecord], _ e: FakeConceptEmbedder) -> MemoryRankVectors {
        var map: [UUID: [Float]] = [:]
        for r in records { map[r.id] = e.embed(r.maskedText, asQuery: false) }
        return MemoryRankVectors(query: e.embed(query, asQuery: true)!, records: map)
    }

    func testHybridFindsANoteByMeaningAndKeywordAloneDoesNot() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/London")!
        let notes = [record("I'm allergic to penicillin"), record("Gym locker is 214"), record("Office wifi password is bluefin")]
        let e = FakeConceptEmbedder()
        let q = MemoryRecallQuery(text: "Can I take amoxicillin?")
        let keyword = MemoryIndex(records: notes, persons: []).rank(q, now: now, calendar: cal)
        XCTAssertTrue(keyword.hits.isEmpty, "keyword v2 cannot know amoxicillin is a penicillin")
        let hybrid = MemoryIndex(records: notes, persons: [], vectors: vectors(q.text, notes, e)).rank(q, now: now, calendar: cal)
        XCTAssertEqual(hybrid.hits.map(\.recordId), [notes[0].id], "only the note above the cosine floor joins")
        XCTAssertFalse(hybrid.confident, "tau_show stays unmeasured")
    }

    func testHybridKeepsKeywordOrderWhenMeaningAgreesAndTimeListsAreUntouched() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/London")!
        let notes = [record("Gym locker is 214, code 1902", daysAgo: 1), record("Bin day is Thursday", daysAgo: 0.1),
                     record("Car parked on level 3", kind: .place, daysAgo: 0.2)]
        let e = FakeConceptEmbedder()
        let locker = MemoryRecallQuery(text: "What's my gym locker?")
        let hybrid = MemoryIndex(records: notes, persons: [], vectors: vectors(locker.text, notes, e)).rank(locker, now: now, calendar: cal)
        XCTAssertEqual(hybrid.hits.first?.recordId, notes[0].id)
        // Score is the hybrid formula, not keyword + boost.
        let keyword = MemoryIndex(records: notes, persons: []).rank(locker, now: now, calendar: cal)
        XCTAssertEqual(keyword.hits.first?.recordId, notes[0].id)
        XCTAssertNotEqual(keyword.hits.first!.score, hybrid.hits.first!.score)
        // A time list ignores vectors (same answer either way).
        let list = MemoryRecallQuery(text: "What did I save today?")
        let listHybrid = MemoryIndex(records: notes, persons: [], vectors: vectors(list.text, notes, e)).rank(list, now: now, calendar: cal)
        XCTAssertTrue(listHybrid.isTimeList)
        XCTAssertEqual(listHybrid, MemoryIndex(records: notes, persons: []).rank(list, now: now, calendar: cal))
    }

    func testNoVectorsIsKeywordV2Exactly() {
        let b = MemoryCoreRankerTests.build()
        for q in MemoryRankerFixture.queries + MemoryRankerFixture.heldout {
            let a = MemoryIndex(records: b.records, persons: b.persons).rank(MemoryRecallQuery(text: q.q), now: b.now, calendar: b.calendar)
            let c = MemoryIndex(records: b.records, persons: b.persons, vectors: nil).rank(MemoryRecallQuery(text: q.q), now: b.now, calendar: b.calendar)
            // Same hits; scores equal up to float summation order (bm25 iterates a dictionary).
            XCTAssertEqual(a.hits.map(\.recordId), c.hits.map(\.recordId), q.id)
            for (x, y) in zip(a.hits, c.hits) { XCTAssertEqual(x.score, y.score, accuracy: 1e-9, q.id) }
            XCTAssertEqual(a.isTimeList, c.isTimeList)
            XCTAssertEqual(a.ambiguousPeople, c.ambiguousPeople)
        }
    }

    // MARK: The vault's vector cache

    private func vault() async -> MemoryVault {
        let v = MemoryVault()
        let clock = MemoryTestClock()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/London")!
        let suite = "memory-embed-\(UUID().uuidString)"
        v.configure(MemoryVault.Dependencies(keys: FakeMemoryKeys(), store: FakeMemoryStore(), backup: nil, workspaceBinding: "ws-e",
                                             defaults: UserDefaults(suiteName: suite)!, calendar: cal, now: { clock.now }))
        v.embeddings.buildInline = true
        await v.unlock()
        return v
    }

    private func save(_ v: MemoryVault, _ text: String) async {
        _ = await v.save(MemorySaveRequest(text: text, source: .phoneTyped, surface: .phone))
    }

    func testVaultEmbedsMaskedTextOnlyAndUsesTheHybrid() async {
        let v = await vault()
        await save(v, "Gym locker 108, code 4471")
        await save(v, "I'm allergic to penicillin")
        let e = FakeConceptEmbedder()
        v.setEmbedder(e)
        XCTAssertEqual(v.embeddings.count, 2, "built straight away for the live notes")
        XCTAssertFalse(e.texts.contains { $0.contains("4471") }, "sealed values never reach the embedder")
        XCTAssertTrue(e.texts.contains { $0.contains("[sealed]") })
        let result = v.recall(MemoryRecallQuery(text: "Can I take amoxicillin?"))
        XCTAssertEqual(v.embeddings.lastMode, "hybrid")
        XCTAssertEqual(result.hits.first.flatMap { v.record(id: $0.recordId)?.text }, "I'm allergic to penicillin")
        // A new note is embedded on publish; an unchanged note is not embedded again.
        let before = e.calls
        await save(v, "Office wifi password is bluefin")
        XCTAssertEqual(v.embeddings.count, 3)
        XCTAssertEqual(e.calls, before + 1)
    }

    func testOffAndLockDownDropVectorsAndRecallFallsBackToKeyword() async {
        let v = await vault()
        await save(v, "I'm allergic to penicillin")
        v.setEmbedder(FakeConceptEmbedder())
        XCTAssertEqual(v.embeddings.count, 1)
        v.setEmbedder(nil)
        XCTAssertEqual(v.embeddings.count, 0)
        XCTAssertTrue(v.recall(MemoryRecallQuery(text: "Can I take amoxicillin?")).hits.isEmpty)
        XCTAssertEqual(v.embeddings.lastMode, "keyword_off")
        v.setEmbedder(FakeConceptEmbedder())
        v.lockDown()
        XCTAssertEqual(v.embeddings.count, 0, "RAM only: gone with the plaintext")
    }

    func testQueryFailureAndALargeBacklogRankByKeyword() async {
        let v = await vault()
        await save(v, "I'm allergic to penicillin")
        let e = FakeConceptEmbedder()
        e.failQuery = true
        v.setEmbedder(e)
        XCTAssertTrue(v.recall(MemoryRecallQuery(text: "Can I take amoxicillin?")).hits.isEmpty)
        XCTAssertEqual(v.embeddings.lastMode, "keyword_query_failed")

        // More notes missing than the inline limit (the background build has not run): keyword alone.
        let cache = MemoryEmbeddingCache()
        cache.setEmbedder(FakeConceptEmbedder())
        let many = (0...MemoryHybrid.inlineEmbedLimit).map { record("note \($0)") }
        XCTAssertNil(cache.rankVectors(query: "gym", records: many))
        XCTAssertEqual(cache.lastMode, "keyword_building")
        let few = Array(many.prefix(3))
        XCTAssertNotNil(cache.rankVectors(query: "gym", records: few), "a small gap is filled on the turn")
        XCTAssertEqual(cache.count, 3)
    }

    func testBackgroundBuildFillsTheCache() async throws {
        let cache = MemoryEmbeddingCache()
        var events: [String] = []
        cache.log = { e, _ in events.append(e) }
        cache.setEmbedder(FakeConceptEmbedder())
        let notes = (0..<40).map { record("note \($0) about the gym") }
        cache.refresh(records: notes)
        for _ in 0..<200 where cache.count < 40 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(cache.count, 40)
        XCTAssertFalse(cache.isBuilding)
        XCTAssertEqual(events, ["memory_embed_build"])
        // An edit replaces that note's vector; a removed note drops its vector.
        var edited = notes
        edited.removeLast()
        cache.refresh(records: edited)
        XCTAssertEqual(cache.count, 39)
    }
}
