// M1 ranker tests (MEMORY_SPEC §6.2, §11.1 "Ranker", MG8): the Swift keyword-v2 port against the
// prototype's fixtures and Python numbers (Fixtures/MemoryRankerFixture.swift). Synthetic data
// only. Timing here is simulator time, never a phone or hardware claim (MG4/M6 stay [HW]).

import XCTest

final class MemoryCoreRankerTests: XCTestCase {
    struct Built {
        let records: [MemoryRecord]
        let persons: [MemoryPerson]
        let idOf: [UUID: String]
        let uuidOf: [String: UUID]
        let now: Date
        let calendar: Calendar
    }

    static func iso(_ s: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)!
    }

    static func build() -> Built {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        var persons: [MemoryPerson] = []
        var personByName: [String: UUID] = [:]
        for (i, p) in MemoryRankerFixture.people.enumerated() {
            let id = UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", 900 + i))!
            personByName[p.name] = id
            persons.append(MemoryPerson(id: id, name: p.name, aliases: p.aliases, relation: nil,
                                        createdAt: iso("2026-01-01T00:00:00+00:00"), updatedAt: iso("2026-01-01T00:00:00+00:00")))
        }
        var records: [MemoryRecord] = []
        var idOf: [UUID: String] = [:]
        var uuidOf: [String: UUID] = [:]
        for (i, m) in MemoryRankerFixture.memories.enumerated() {
            let id = UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", i + 1))!
            idOf[id] = m.id
            uuidOf[m.id] = id
            let created = iso(m.created)
            records.append(MemoryRecord(
                id: id, kind: MemoryKind(rawValue: m.kind) ?? .fact, text: m.text, subject: nil, sealedSpans: [],
                isPrivate: m.isPrivate, pinned: false, personId: m.person.flatMap { personByName[$0] }, place: nil,
                createdAt: created, updatedAt: created, dateUnknown: false, timeZone: "Europe/London",
                expiresAt: m.expires.map(iso), source: .voiceAsked, consentSurface: .lens, version: 1))
        }
        return Built(records: records, persons: persons, idOf: idOf, uuidOf: uuidOf, now: iso(MemoryRankerFixture.now), calendar: calendar)
    }

    private func top3(_ b: Built, _ query: String) -> [String] {
        MemoryIndex(records: b.records, persons: b.persons)
            .rank(MemoryRecallQuery(text: query), now: b.now, calendar: b.calendar).hits.map { b.idOf[$0.recordId]! }
    }

    private func recall(_ top: [String], _ expect: [[String]]) -> Double {
        let groups = Array(expect.prefix(3))
        return Double(groups.filter { g in g.contains(where: top.contains) }.count) / Double(groups.count)
    }

    // MG8: same top 3 as Python, +/- 1 query per set; same recall@3 +/- 1 query; gate thresholds.
    func testMG8MatchesPythonKeywordV2() {
        let b = Self.build()
        for (name, set, gate) in [("QUERIES", MemoryRankerFixture.queries, 0.92), ("HELDOUT", MemoryRankerFixture.heldout, 0.95)] {
            var differing: [String] = []
            var swiftRecall: [Double] = []
            var pythonRecall: [Double] = []
            for q in set {
                let top = top3(b, q.q)
                if top != q.pythonTop3 { differing.append("\(q.id): swift \(top) python \(q.pythonTop3)") }
                if !q.expect.isEmpty {
                    swiftRecall.append(recall(top, q.expect))
                    pythonRecall.append(recall(q.pythonTop3, q.expect))
                }
            }
            XCTAssertLessThanOrEqual(differing.count, 1, "\(name) differs from Python: \(differing)")
            let swiftMean = swiftRecall.reduce(0, +) / Double(swiftRecall.count)
            let pythonMean = pythonRecall.reduce(0, +) / Double(pythonRecall.count)
            XCTAssertGreaterThanOrEqual(swiftMean, gate, "\(name) recall@3")
            XCTAssertLessThanOrEqual(abs(swiftMean - pythonMean), 1.0 / Double(swiftRecall.count) + 1e-9, "\(name) +/- 1 query")
        }
    }

    func testScoresMatchPythonWhereTheOrderMatches() {
        let b = Self.build()
        for q in MemoryRankerFixture.queries + MemoryRankerFixture.heldout {
            let hits = MemoryIndex(records: b.records, persons: b.persons)
                .rank(MemoryRecallQuery(text: q.q), now: b.now, calendar: b.calendar).hits
            guard hits.map({ b.idOf[$0.recordId]! }) == q.pythonTop3 else { continue }
            for (hit, expected) in zip(hits, q.pythonScores) {
                XCTAssertEqual(hit.score, expected, accuracy: 1e-4, q.id)
            }
        }
    }

    func testTimeListsAreExactAndNewestFirst() {
        let b = Self.build()
        let index = MemoryIndex(records: b.records, persons: b.persons)
        let yesterday = index.rank(MemoryRecallQuery(text: "What did I save yesterday?"), now: b.now, calendar: b.calendar)
        XCTAssertTrue(yesterday.isTimeList)
        XCTAssertEqual(yesterday.hits.map { b.idOf[$0.recordId]! }, ["m31", "m47", "m48"])
        let morning = index.rank(MemoryRecallQuery(text: "What did I save this morning?"), now: b.now, calendar: b.calendar)
        XCTAssertEqual(morning.hits.map { b.idOf[$0.recordId]! }, ["m35", "m58"])
        // An explicit window with no words is a time list too (recall{since, until}).
        let window = MemoryTimeParser.window(in: "yesterday", now: b.now, calendar: b.calendar)!
        let explicit = index.rank(MemoryRecallQuery(text: "", since: window.start, until: window.end), now: b.now, calendar: b.calendar)
        XCTAssertEqual(explicit.hits.map { b.idOf[$0.recordId]! }, ["m31", "m47", "m48"])
    }

    func testExpiredItemIsNeverReturned() {
        let b = Self.build()
        let expired = b.uuidOf["m30"]!
        let index = MemoryIndex(records: b.records, persons: b.persons)
        for q in MemoryRankerFixture.queries + MemoryRankerFixture.heldout
            + [MemoryRankerFixture.Query(id: "x", q: "Trafford Centre car park level 2 near the lifts", expect: [], cat: "", pythonTop3: [], pythonScores: [])] {
            let hits = index.rank(MemoryRecallQuery(text: q.q), now: b.now, calendar: b.calendar).hits
            XCTAssertFalse(hits.contains { $0.recordId == expired }, q.q)
        }
    }

    func testAmbiguousNameListsBothPeopleUntilSomethingNarrowsIt() {
        let b = Self.build()
        let index = MemoryIndex(records: b.records, persons: b.persons)
        let both = index.rank(MemoryRecallQuery(text: "When is Sam's birthday?"), now: b.now, calendar: b.calendar)
        XCTAssertEqual(both.ambiguousPeople, ["Sam Okafor", "Sam Patel"])
        let people = Set(both.hits.compactMap { hit in b.records.first { $0.id == hit.recordId }?.personId })
        XCTAssertEqual(people.count, 2, "the top note of each Sam")
        let narrowed = index.rank(MemoryRecallQuery(text: "When is Sam Patel's birthday?"), now: b.now, calendar: b.calendar)
        XCTAssertEqual(narrowed.ambiguousPeople, [])
        XCTAssertEqual(narrowed.hits.first.map { b.idOf[$0.recordId]! }, "m38")
        // The model's `person` argument filters to that person's notes.
        let byPerson = index.rank(MemoryRecallQuery(text: "birthday", person: "Sam Patel"), now: b.now, calendar: b.calendar)
        XCTAssertEqual(byPerson.hits.first.map { b.idOf[$0.recordId]! }, "m38")
        XCTAssertTrue(byPerson.hits.allSatisfy { hit in b.records.first(where: { $0.id == hit.recordId })?.personId == b.persons[0].id })
    }

    func testExplicitWindowWithNothingInsideReturnsLatestOutside() {
        let b = Self.build()
        let index = MemoryIndex(records: b.records, persons: b.persons)
        let weekend = MemoryTimeParser.window(in: "last weekend", now: b.now, calendar: b.calendar)!
        let result = index.rank(MemoryRecallQuery(text: "Where did I park?", kind: "place", since: weekend.start, until: weekend.end,
                                                  asksWhere: true), now: b.now, calendar: b.calendar)
        XCTAssertEqual(result.hits, [])
        XCTAssertEqual(result.latestOutsideWindow.flatMap { b.idOf[$0] }, "m29")
    }

    func testKindFilterAndConfidentStaysOffUntilMeasured() {
        let b = Self.build()
        let index = MemoryIndex(records: b.records, persons: b.persons)
        let places = index.rank(MemoryRecallQuery(text: "car", kind: "place"), now: b.now, calendar: b.calendar)
        XCTAssertFalse(places.hits.isEmpty)
        XCTAssertTrue(places.hits.allSatisfy { hit in b.records.first { $0.id == hit.recordId }?.kind == .place })
        XCTAssertNil(MemoryIndex.tauShow)
        for q in MemoryRankerFixture.queries {
            XCTAssertFalse(index.rank(MemoryRecallQuery(text: q.q), now: b.now, calendar: b.calendar).confident)
        }
    }

    func testNoAnswerQueryWithNoMatchingWordsReturnsNothing() {
        let b = Self.build()
        XCTAssertEqual(top3(b, "What's my sister's name?"), [])
        XCTAssertEqual(top3(b, "Where did I put my headphones?"), [])
    }

    /// Simulator smoke only (2,000 items). The phone number is M6/MG4 [HW], unmeasured.
    func testTwoThousandItemsRankWithoutFailing() {
        let b = Self.build()
        var big: [MemoryRecord] = []
        for k in 0..<33 {
            for r in b.records {
                big.append(MemoryRecord(id: UUID(), kind: r.kind, text: r.text + " copy\(k)", subject: nil, sealedSpans: [],
                                    isPrivate: r.isPrivate, pinned: false, personId: r.personId, place: nil, createdAt: r.createdAt,
                                    updatedAt: r.updatedAt, dateUnknown: false, timeZone: r.timeZone, expiresAt: r.expiresAt,
                                    source: r.source, consentSurface: r.consentSurface, version: 1))
            }
        }
        let index = MemoryIndex(records: Array(big.prefix(2_000)), persons: b.persons)
        let started = Date()
        let result = index.rank(MemoryRecallQuery(text: "What's my locker code?"), now: b.now, calendar: b.calendar)
        XCTAssertEqual(result.hits.count, 3)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "simulator smoke bound, not a phone measurement")
    }
}
