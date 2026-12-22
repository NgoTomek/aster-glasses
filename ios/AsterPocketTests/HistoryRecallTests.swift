// s1023 history track (docs/s1023/history-design.md §4.9 and the critique, points 8, 13, 14): recall over past
// conversations. `tool_result` ok for an answered recall / schedule (RC4), archived lookup lines ("asides"): decoding
// both ways, never extracted, put behind their ask, searchable and marked; what followed a question (`then`),
// back-reference and time-window modes, the current-turn guard, plurals, forgotten lookups, the learner's gating, and
// the engine's output and log. Synthetic text only. Nothing here is a phone, glasses or model measurement.

import XCTest

private let base = Date(timeIntervalSince1970: 1_795_197_600)   // Fri 20 Nov 2026 18:00 London

private func when(_ minutes: Double) -> Date { base.addingTimeInterval(minutes * 60) }

private func line(_ speaker: MemoryTranscriptLine.Speaker, _ text: String, _ minutes: Double, aside: String? = nil,
                  tool: String? = nil, isPrivate: Bool? = nil) -> MemoryTranscriptLine {
    MemoryTranscriptLine(id: UUID(), speaker: speaker, text: text, at: when(minutes), isPrivate: isPrivate, aside: aside, tool: tool)
}

private func talk(_ lines: [MemoryTranscriptLine]) -> MemoryTranscript {
    var t = MemoryTranscript(id: UUID(), startedAt: lines.first?.at ?? base)
    t.lines = lines
    return t
}

private let utc: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}()

/// Today's `MemoryTranscriptLine` as an older build has it (no aside / tool): a newer file must still decode there.
private struct OlderLine: Codable {
    enum Speaker: String, Codable { case you, aster }
    let id: UUID
    let speaker: Speaker
    let text: String
    let at: Date
    var isPrivate: Bool? = nil
    var forgottenBy: String? = nil
}

/// A memory host that keeps every log event with its data.
@MainActor
private final class LoggingHost: MemoryConversationHost {
    var memoryNow: Double = 1000
    var memoryDate = base
    var memoryCalendar = utc
    var memoryGeneration = 0
    var ctx = MemoryTurnContext()
    var events: [(String, [String: JSONValue])] = []
    func memoryTurnContext() -> MemoryTurnContext { ctx }
    func memoryPresentCard(_ content: LensContent, primary: LensAction, secondary: LensAction?) async -> LensToolResult {
        LensToolResult(sent: true, cardId: "card1")
    }
    func memoryClearCard(_ cardId: String) {}
    func memoryPlay(_ earcon: Earcon) {}
    func memoryInject(_ text: String) {}
    func memoryPendingOnPhone(text: String) {}
    func memoryPhoneNotice(id: String, text: String) {}
    func memoryChanged(saved: String?, removed: String?) {}
    func memoryLog(_ event: String, _ data: [String: JSONValue]) { events.append((event, data)) }
    func memorySubjectHash(_ subject: String) -> String { subject }
    func memoryOfferLimitsChanged(_ limits: MemoryOfferLimits) {}
    func memorySleep(seconds: Double) async {}
}

@MainActor
final class HistoryRecallTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("history-recall-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func archive() -> MemoryTranscriptArchive {
        let a = MemoryTranscriptArchive(directory: dir, flushDelay: 0.01)
        a.configure(keys: FakeMemoryKeys())
        a.unlock()
        return a
    }

    // MARK: tool_result ok (RC4, critique point 8)

    func testRecallWithResultsButNoCardIsOk() {
        XCTAssertTrue(ToolOutcome.ok(["count": 3, "shown": false, "said": [], "delivery": "aloud_ok"]))
        XCTAssertTrue(ToolOutcome.ok(["count": 0, "shown": false, "note": "Say only: \"I don't have that.\""]))
        XCTAssertTrue(ToolOutcome.ok(["items": ["a"], "shown": false]), "schedule with no card")
    }

    func testRefusalsStayNotOk() {
        XCTAssertFalse(ToolOutcome.ok(["shown": false, "reason": "not_found"]))
        XCTAssertFalse(ToolOutcome.ok(PictureToolOutput.notShown(.notFound)))
        XCTAssertFalse(ToolOutcome.ok(PictureToolOutput.notShown(.lensOff)))
        XCTAssertFalse(ToolOutcome.ok(["error": "memory_off", "shown": false]))
        XCTAssertFalse(ToolOutcome.ok(["lens": "not_sent", "reason": "lens_off"]))
    }

    // MARK: Archive asides (critique point 14)

    func testArchiveLineWithoutAsideDecodes() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let id = UUID()
        // An older file: no aside / tool keys.
        let old = #"{"id":"\#(id.uuidString)","speaker":"you","text":"Hello","at":1795197600}"#
        let decoded = try decoder.decode(MemoryTranscriptLine.self, from: Data(old.utf8))
        XCTAssertNil(decoded.aside)
        XCTAssertNil(decoded.tool)
        // Round trip of an aside.
        let ask = line(.aster, "bike shops open late", 1, aside: "ask", tool: "quick_search")
        let back = try decoder.decode(MemoryTranscriptLine.self, from: encoder.encode(ask))
        XCTAssertEqual(back, ask)
        XCTAssertFalse(String(decoding: try encoder.encode(decoded), as: UTF8.self).contains("aside"), "a spoken line stays as before")
        // A value a later build adds still decodes (plain strings, never an enum).
        let newer = #"{"id":"\#(id.uuidString)","speaker":"aster","text":"x","at":1795197600,"aside":"plan.v9","tool":"agent"}"#
        XCTAssertEqual(try decoder.decode(MemoryTranscriptLine.self, from: Data(newer.utf8)).aside, "plan.v9")
        // And an older build (today's struct without the fields) reads a newer line as an Aster line.
        let older = try decoder.decode(OlderLine.self, from: encoder.encode(ask))
        XCTAssertEqual(older.speaker, .aster)
        XCTAssertEqual(older.text, "bike shops open late")
        // A whole newer transcript decodes in this build.
        var t = talk([line(.you, "Where can I fix a puncture?", 0), ask])
        t.endedAt = when(2)
        XCTAssertEqual(try decoder.decode(MemoryTranscript.self, from: encoder.encode(t)), t)
    }

    func testExtractionWithholdsLookupLines() {
        let t = talk([line(.you, "Where can I fix a puncture tonight?", 0),
                      line(.aster, "bike repair open late near me", 0.1, aside: "ask", tool: "quick_search"),
                      line(.aster, "Spokes · open until 20:00", 0.2, aside: "result", tool: "quick_search"),
                      line(.aster, "Spokes is open until eight.", 0.3)])
        guard let batch = MemoryExtraction.batch(t, notes: [], timeZone: TimeZone(identifier: "UTC")!) else {
            return XCTFail("a batch")
        }
        XCTAssertEqual(batch.request.lines.map(\.text), ["Where can I fix a puncture tonight?", "Spokes is open until eight."])
        XCTAssertEqual(batch.through, 4, "the checkpoint still covers the lookup lines")
    }

    func testArchiveInsertsAResultBehindItsAsk() {
        let a = archive()
        let id = UUID()
        let wearer = line(.you, "Two things: the pharmacy and the post office hours", 0)
        let ask1 = line(.aster, "pharmacy hours", 0.1, aside: "ask", tool: "quick_search")
        let ask2 = line(.aster, "post office hours", 0.1, aside: "ask", tool: "quick_search")
        for l in [wearer, ask1, ask2] { a.append(id, line: l) }
        a.setCheckpoint(id, through: 3)
        let result1 = line(.aster, "Open until 18:00", 0.3, aside: "result", tool: "quick_search")
        a.append(id, line: result1, after: ask1.id)
        XCTAssertEqual(a.transcript(id)?.lines.map(\.id), [wearer.id, ask1.id, result1.id, ask2.id])
        XCTAssertEqual(a.transcript(id)?.extractedThrough, 4, "the checkpoint moves with the inserted line")
        let lost = line(.aster, "orphan", 0.4, aside: "result")
        a.append(id, line: lost, after: UUID())
        XCTAssertEqual(a.transcript(id)?.lines.last?.id, lost.id, "no ask any more: appended")
    }

    func testAsideAppendedNeedsAnActiveLearner() {
        let a = archive()
        let learner = MemoryAutoLearner(archive: a, vault: MemoryVault())
        let id = UUID()
        XCTAssertTrue(learner.asideAppended(conversation: id, startedAt: base,
                                            line: line(.aster, "ferry times", 1, aside: "ask", tool: "quick_search"), after: nil))
        XCTAssertFalse(learner.asideAppended(conversation: id, startedAt: base, line: line(.aster, "spoken", 1), after: nil),
                       "only aside lines")
        a.setOffRecord(id)
        XCTAssertFalse(learner.asideAppended(conversation: id, startedAt: base,
                                             line: line(.aster, "after off the record", 2, aside: "ask"), after: nil))
        learner.enabled = false
        XCTAssertFalse(learner.asideAppended(conversation: UUID(), startedAt: base,
                                             line: line(.aster, "x", 3, aside: "ask"), after: nil))
    }

    // MARK: Search (R5, critique point 13)

    func testSearchFindsLookupLinesAndMarksThem() {
        let t = talk([line(.you, "Blue kettle.", 0),
                      line(.aster, "direct trains Bristol to Edinburgh on 4, 5 and 6 December", 0.1, aside: "ask", tool: "research"),
                      line(.aster, "Edinburgh is lovely in December.", 0.5)])
        let hits = MemoryTranscriptSearch.search([t], MemoryTranscriptQuery(text: "trains to Edinburgh"))
        XCTAssertEqual(hits.first?.aside, "ask", "the lookup holds the real words")
        XCTAssertGreaterThan(hits.first?.score ?? 0, hits.last?.score ?? 0, "scored like a wearer line")
        let json = MemoryTranscriptSearch.json(hits[0], calendar: utc)
        XCTAssertEqual(json["kind"]?.stringValue, "lookup")
        XCTAssertNil(MemoryTranscriptSearch.json(hits[1], calendar: utc)["kind"], "a spoken line has no kind")
    }

    func testSearchAttachesWhatFollowedAQuestion() {
        let t = talk([line(.you, "Where did I park the car?", 0),
                      line(.aster, "You said level 3, bay 12.", 0.2),
                      line(.you, "Thanks", 1)])
        let hits = MemoryTranscriptSearch.search([t], MemoryTranscriptQuery(text: "where did I park"))
        XCTAssertEqual(hits.first?.text, "Where did I park the car?")
        XCTAssertEqual(hits.first?.then.map(\.text), ["You said level 3, bay 12."])
        // Lookups and results come before Aster's words.
        let u = talk([line(.you, "Price of a ferry to Bilbao?", 0),
                      line(.aster, "Let me see.", 0.05),
                      line(.aster, "ferry Portsmouth to Bilbao price", 0.1, aside: "ask", tool: "quick_search"),
                      line(.aster, "From £89", 0.3, aside: "result", tool: "quick_search")])
        let ferry = MemoryTranscriptSearch.search([u], MemoryTranscriptQuery(text: "ferry to Bilbao")).first { $0.speaker == .you }
        XCTAssertEqual(ferry?.then.map(\.text), ["ferry Portsmouth to Bilbao price", "From £89"])
        let json = MemoryTranscriptSearch.json(ferry!, calendar: utc)
        XCTAssertEqual(json["then"]?.arrayValue?.map { $0["kind"]?.stringValue }, ["lookup", "result"])
        XCTAssertEqual(json["then"]?.arrayValue?.last?["text"]?.stringValue, "From £89")
    }

    func testBackReferenceQueryReturnsTheNewestRequests() {
        let t = talk([line(.you, "What's the weather like?", 0),
                      line(.you, "Find flights to Lisbon in March", 1),
                      line(.aster, "flights London to Lisbon March", 1.1, aside: "ask", tool: "research"),
                      line(.you, "Nice, thanks", 2),
                      line(.you, "And a hotel near the river", 3),
                      line(.aster, "hotels near the river Lisbon", 3.1, aside: "ask", tool: "quick_search"),
                      line(.you, "OK", 4),
                      line(.you, "Tell me a joke", 5)])
        let q = MemoryTranscriptQuery(text: "my previous request", excludeAfter: when(10))
        XCTAssertEqual(MemoryTranscriptSearch.mode(q), .recency)
        XCTAssertTrue(MemoryTranscriptSearch.isBackReference("what did I ask earlier"))
        let hits = MemoryTranscriptSearch.search([t], q)
        XCTAssertEqual(hits.count, MemoryTranscriptSearch.recencyLimit)
        XCTAssertEqual(hits.map(\.text), ["Tell me a joke", "OK", "And a hotel near the river", "Find flights to Lisbon in March"],
                       "newest first, the turns with a lookup kept")
        XCTAssertEqual(hits.first { $0.text.hasPrefix("Find flights") }?.then.first?.text, "flights London to Lisbon March")
        XCTAssertEqual(MemoryTranscriptSearch.mode(MemoryTranscriptQuery(text: "my previous request about the hotel")), .keyword)
        XCTAssertTrue(MemoryTranscriptSearch.search([t], MemoryTranscriptQuery(text: "")).isEmpty, "nothing asked: nothing")
    }

    func testBackReferenceSkipsTheLineBeingAskedNow() {
        let t = talk([line(.you, "Book a table for two on Friday", 0),
                      line(.aster, "table for two Friday restaurants", 0.1, aside: "ask", tool: "quick_search"),
                      line(.you, "What was my previous request?", 5)])
        let hits = MemoryTranscriptSearch.search([t], MemoryTranscriptQuery(text: "what was my previous request",
                                                                            excludeAfter: when(5).addingTimeInterval(-5)))
        XCTAssertEqual(hits.first?.text, "Book a table for two on Friday")
        XCTAssertFalse(hits.contains { $0.text.hasPrefix("What was my previous") }, "never answers itself")
    }

    func testPluralsMatch() {
        let t = talk([line(.you, "Any cheap flights to Rome?", 0), line(.you, "My cars need an MOT", 1)])
        XCTAssertEqual(MemoryTranscriptSearch.search([t], MemoryTranscriptQuery(text: "flight Rome")).first?.text, "Any cheap flights to Rome?")
        XCTAssertEqual(MemoryTranscriptSearch.search([t], MemoryTranscriptQuery(text: "car MOT")).first?.text, "My cars need an MOT")
        XCTAssertEqual(MemoryTranscriptSearch.lightStem("bags"), "bag")
        XCTAssertEqual(MemoryTranscriptSearch.lightStem("glass"), "glass")
        XCTAssertEqual(MemoryTranscriptSearch.lightStem("bus"), "bus")
    }

    func testTimeWindowReturnsOneHitPerTurnWithLookups() {
        var lines: [MemoryTranscriptLine] = []
        for n in 0..<10 {
            lines.append(line(.you, "Question \(n) about the garden", Double(n)))
            lines.append(line(.aster, "lookup \(n) for the garden", Double(n) + 0.1, aside: "ask", tool: "quick_search"))
            lines.append(line(.aster, "Answer \(n).", Double(n) + 0.2))
        }
        let t = talk(lines)
        let hits = MemoryTranscriptSearch.search([t], MemoryTranscriptQuery(text: "what did I say", since: when(-1), until: when(20)))
        XCTAssertEqual(MemoryTranscriptSearch.mode(MemoryTranscriptQuery(text: "what did I say", since: when(-1))), .window)
        XCTAssertEqual(hits.count, MemoryLimits.timeListItems, "one hit per turn, up to 8")
        XCTAssertTrue(hits.allSatisfy { $0.speaker == .you })
        XCTAssertEqual(hits.first?.text, "Question 9 about the garden", "newest first")
        XCTAssertEqual(hits.first?.then.first?.text, "lookup 9 for the garden")
        // A window whose turns only have a lookup in it still answers with the lookup.
        let lookupOnly = MemoryTranscriptSearch.search([t], MemoryTranscriptQuery(text: "", since: when(9.05), until: when(9.15)))
        XCTAssertEqual(lookupOnly.map(\.aside), ["ask"])
    }

    func testForgottenLookupLinesAreSkipped() {
        let a = archive()
        let id = UUID()
        a.append(id, line: line(.you, "Remember the spare key is under the blue flowerpot", 0))
        a.append(id, line: line(.aster, "spare key blue flowerpot", 0.1, aside: "ask", tool: "quick_search"))
        a.append(id, line: line(.you, "What's for dinner?", 1))
        _ = a.forgetLines(fingerprint: "fp", text: "The spare key is under the blue flowerpot", conversation: nil, calendar: utc)
        let hits = a.search(MemoryTranscriptQuery(text: "spare key flowerpot"))
        XCTAssertTrue(hits.isEmpty, "the ask is marked like any line")
        XCTAssertEqual(a.transcript(id)?.lines.filter(\.isForgotten).count, 2)
    }

    func testWhatFollowsAPrivateLineIsPrivateToo() {
        // Review fix: Aster's reply and the lookup in a "privately" turn are private for recall too (the extractor
        // withholds them the same way); the next turn is not.
        let t = talk([line(.you, "Privately, look up flats near the river for my sister", 0, isPrivate: true),
                      line(.aster, "one-bed flats to rent near the river", 0.1, aside: "ask", tool: "quick_search"),
                      line(.aster, "Around 900 a month near the river.", 0.3),
                      line(.you, "Is the river path open for a run?", 2),
                      line(.aster, "The river path is open until dusk.", 2.2)])
        let hits = MemoryTranscriptSearch.search([t], MemoryTranscriptQuery(text: "river", limit: 5))
        XCTAssertEqual(hits.count, 5)
        XCTAssertEqual(Set(hits.filter(\.isPrivate).map(\.text)),
                       ["Privately, look up flats near the river for my sister", "one-bed flats to rent near the river",
                        "Around 900 a month near the river."])
        XCTAssertTrue(hits.filter(\.isPrivate).allSatisfy { MemoryTranscriptSearch.isPrivate($0) })
        let wearer = hits.first { $0.text.hasPrefix("Privately") }
        XCTAssertEqual(wearer?.then.map(\.isPrivate), [true, true], "what followed it, too")
        let next = hits.first { $0.text.hasPrefix("Is the river path") }
        XCTAssertEqual(next?.then.map(\.isPrivate), [false])
    }

    func testAForgottenQuestionTakesItsTurnWithIt() {
        // Review fix: Aster's echo of a forgotten note ("Got it, number 108.") grounds too little to be marked by
        // `forgetLines`; it goes with its forgotten question, and never becomes the `then` of the question before.
        var forgotten = line(.you, "My locker at the pool is 108", 1)
        forgotten.forgottenBy = "fp-locker"
        let t = talk([line(.you, "When does the pool open?", 0),
                      line(.aster, "The pool opens at seven.", 0.2),
                      forgotten,
                      line(.aster, "Got it, number 108.", 1.2),
                      line(.you, "Thanks", 2)])
        let hit = MemoryTranscriptSearch.search([t], MemoryTranscriptQuery(text: "pool")).first { $0.speaker == .you }
        XCTAssertEqual(hit?.text, "When does the pool open?")
        XCTAssertEqual(hit?.then.map(\.text), ["The pool opens at seven."])
        XCTAssertTrue(MemoryTranscriptSearch.search([t], MemoryTranscriptQuery(text: "number 108")).isEmpty)
        XCTAssertFalse(MemoryTranscriptSearch.search([t], MemoryTranscriptQuery(text: "my previous request"))
            .contains { $0.text.contains("108") || $0.then.contains { $0.text.contains("108") } })
    }

    func testConversationSearchIsOffWithRememberConversationsOff() {
        let a = archive()
        let learner = MemoryAutoLearner(archive: a, vault: MemoryVault())
        a.append(UUID(), line: line(.you, "The boiler service is on Tuesday", 0))
        XCTAssertEqual(learner.searchConversations(MemoryTranscriptQuery(text: "boiler service")).count, 1)
        learner.enabled = false
        XCTAssertTrue(learner.searchConversations(MemoryTranscriptQuery(text: "boiler service")).isEmpty,
                      "Remember conversations off: recall never searches them (RC4)")
    }

    // MARK: The engine's recall

    func testConversationAnswerPointsAtPrivateFollowUps() async {
        let vault = FakeMemoryVault()
        let host = LoggingHost()
        let engine = MemoryConversation(vault: vault)
        engine.host = host
        engine.settings.autoMode = true
        var hit = MemoryTranscriptHit(conversationId: UUID(), lineId: UUID(), speaker: .you,
                                      text: "What did the nurse say about the dose?", at: when(-60), score: 1)
        hit.then = [MemoryTranscriptHit.Follow(speaker: .aster, text: "Two tablets a day with food.", at: when(-59))]
        var asked: MemoryTranscriptQuery?
        engine.conversationSearch = { q in asked = q; return [hit] }
        host.ctx.lensAvailable = false
        host.ctx.addressedUtterances = [MemoryUtterance(text: "what did I ask about tablets", at: 999)]
        let out = await engine.recall(arguments: #"{"query":"tablets earlier","scope":"conversations"}"#)
        let said = out["said"]?.arrayValue?.first
        XCTAssertEqual(said?["then"]?.arrayValue?.first?["private"]?.boolValue, true, "health: a pointer")
        XCTAssertFalse(out.encodedString().contains("Two tablets"))
        XCTAssertEqual(asked?.excludeAfter, base.addingTimeInterval(-5), "the current-turn guard")
        // Asked aloud: the follow-up is said.
        host.ctx.addressedUtterances = [MemoryUtterance(text: "read it out loud", at: 1000)]
        let aloud = await engine.recall(arguments: #"{"query":"tablets earlier","scope":"conversations"}"#)
        XCTAssertTrue(aloud.encodedString().contains("Two tablets a day with food."))
    }

    func testRecallLogsBackReferenceAndLookupCounts() async {
        let vault = FakeMemoryVault()
        let host = LoggingHost()
        let engine = MemoryConversation(vault: vault)
        engine.host = host
        engine.settings.autoMode = true
        var hit = MemoryTranscriptHit(conversationId: UUID(), lineId: UUID(), speaker: .aster,
                                      text: "flights London to Lisbon March", at: when(-30), score: 1, aside: "ask")
        hit.then = [MemoryTranscriptHit.Follow(speaker: .aster, text: "From £79", at: when(-29), aside: "result")]
        engine.conversationSearch = { _ in [hit] }
        let out = await engine.recall(arguments: #"{"query":"my previous request"}"#)
        XCTAssertEqual(out["count"]?.intValue, 1)
        XCTAssertTrue(ToolOutcome.ok(out), "a recall that answered is ok")
        XCTAssertTrue(out["note"]?.stringValue?.contains("kind lookup is what you searched for then; the user's words come from "
                                                          + "speech recognition and may be misheard.") == true)
        let recall = host.events.last { $0.0 == "memory_recall" }?.1
        XCTAssertEqual(recall?["back_ref"], .bool(true))
        XCTAssertEqual(recall?["asides"], .int(1))
        XCTAssertEqual(recall?["then"], .int(1))
        XCTAssertFalse(host.events.contains { $0.1.values.contains { $0.stringValue?.contains("Lisbon") == true } }, "counts only")
        let said = out["said"]?.arrayValue?.first
        XCTAssertEqual(said?["kind"]?.stringValue, "lookup")
        XCTAssertEqual(said?["then"]?.arrayValue?.first?["text"]?.stringValue, "From £79", "a price a lookup found is not private")
    }
}
