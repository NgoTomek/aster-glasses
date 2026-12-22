// Wave 2 fast answers FA1-2 (docs/wave2/fast-answers-design.md §5.2 with critique A3, A4, A5, C and r2's B notes):
// the speculative book (keyed by the server's input item id), the strict match and the in-flight rule.
// The shared fixture's match rows (tools/fixtures/fast_answer_cases.json) pin the match in both ports;
// tools/fastbench/spec_replay.py checks the same rows. FA-1 has one source, the server's final transcript (D4).
// Synthetic text, ids and results only; times are a fake monotonic clock. Nothing here is a phone, glasses or model
// measurement.

import XCTest

final class SpeculativeLookupTests: XCTestCase {
    private typealias Book = SpeculativeBook

    private static var fixtureURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("tools/fixtures/fast_answer_cases.json")
    }

    private func rules() throws -> FastAnswerRules { try XCTUnwrap(FastAnswerRules.load(), "the bundled rules") }

    private func match(_ utterance: String, _ model: String, compound: Bool = false, city: String? = nil,
                       country: String? = nil) throws -> SpeculativeMatch.Outcome {
        SpeculativeMatch.match(utterance: utterance, modelQuery: model, specQuery: nil, compound: compound, city: city,
                               country: country, rules: try rules())
    }

    private func assertAdopts(_ utterance: String, _ model: String, compound: Bool = false, city: String? = nil,
                              country: String? = nil, line: UInt = #line) throws {
        let outcome = try match(utterance, model, compound: compound, city: city, country: country)
        XCTAssertTrue(outcome.adopts, "\(utterance) <- \(model): \(outcome)", line: line)
    }

    private func assertMisses(_ utterance: String, _ model: String, _ miss: SpeculativeMatch.Miss,
                              compound: Bool = false, city: String? = nil, country: String? = nil,
                              line: UInt = #line) throws {
        let outcome = try match(utterance, model, compound: compound, city: city, country: country)
        XCTAssertEqual(outcome.miss, miss, "\(utterance) <- \(model)", line: line)
    }

    private func book() throws -> Book { Book(rules: try rules()) }

    /// The server's final transcript of one wearer item, classified as the controller will (FA1-6).
    private func hear(_ book: inout Book, _ itemId: String, _ text: String, at t: Double,
                      item: SpecItemStatus = SpecItemStatus(), route: SpecRouteStatus = SpecRouteStatus(),
                      place: QuickPlace? = nil, isFinal: Bool = true) throws -> [Book.Action] {
        let verdict = FastAnswerIntent.classify(text, rules: try rules())
        return book.heard(itemId: itemId, utterance: text, isFinal: isFinal, source: .serverFinal, verdict: verdict,
                          item: item, route: route, place: place, at: t)
    }

    private func fired(_ actions: [Book.Action], file: StaticString = #filePath, line: UInt = #line) throws -> SpecEntry {
        let entries = actions.compactMap { action -> SpecEntry? in
            if case .fire(let entry) = action { return entry }
            return nil
        }
        XCTAssertEqual(entries.count, 1, "one fire: \(actions)", file: file, line: line)
        return try XCTUnwrap(entries.first, file: file, line: line)
    }

    private func cancels(_ actions: [Book.Action]) -> [Int: SpecCancelReason] {
        var out: [Int: SpecCancelReason] = [:]
        for case .cancel(let id, let reason) in actions { out[id] = reason }
        return out
    }

    private func result(unsure: Bool = false, url: String? = "https://example.com/menu") -> QuickSearchResult {
        QuickSearchResult(answer: "A flat white is 3.95.", facts: ["3.95"], unsure: unsure,
                          sources: [QuickSource(id: "s1", title: "Menu", url: url, feed: nil)], live: true,
                          searched: true, model: "test", serviceTier: nil, elapsedMs: 3100)
    }

    private let flatWhite = "How much is a flat white at Pret?"
    private let boots = "What time does Boots close today?"
    private let arsenal = "Who won the Arsenal game last night?"
    private let line = "Is the Elizabeth line running OK?"
    private let pint = "How much is a pint at the Red Lion?"

    // MARK: The match (§5.2's examples)

    func testAdoptsKeywordRewrite() throws {
        try assertAdopts("how much is a flat white at pret", "Pret flat white price")
        try assertAdopts("how much is a flat white at pret", "flat white price")   // reverse 3 of 4
        XCTAssertEqual(try match("how much is a flat white at pret", "Pret flat white price"),
                       SpeculativeMatch.Outcome(miss: nil, reverse: 100))
        XCTAssertEqual(try match("how much is a flat white at pret", "flat white price").reverse, 75)
        try assertMisses("how much is a flat white at pret", "price", .reverse)
        // The words of his whole line count: wake word, fillers and politeness are not his content.
        try assertAdopts("Aster, um, how much is a flat white at Prêt please", "Pret flat white price")
    }

    func testAliasExplainsPretAManger() throws {
        try assertAdopts("how much is a flat white at pret", "Pret A Manger flat white price UK", city: "London",
                         country: "GB")
        try assertAdopts("did spurs win last night", "Tottenham Hotspur result")
        try assertAdopts("how much is a big mac at maccies", "McDonald's Big Mac price")
        // "UK" is neutral only when the spec request sent the country (A3).
        try assertMisses("how much is a flat white at pret", "Pret A Manger flat white price UK", .unexplained)
    }

    func testRejectsUnexplainedEntity() throws {
        try assertMisses("how much is a flat white at pret", "Costa flat white price", .unexplained)
        try assertMisses("who won the arsenal game last night", "Arsenal Chelsea result", .unexplained)
    }

    func testRejectsMissingNumber() throws {
        try assertMisses("how much is a zone travelcard", "zone 1 travelcard price", .numbers)
        try assertMisses("is the 25 bus running today", "12 bus status", .numbers)
        try assertAdopts("is the 25 bus running today", "25 bus status")
        try assertMisses("how much was a pint in 1990", "pint price 2026", .numbers)
        try assertAdopts("how much was a pint in 1990", "pint price 1990")
        try assertAdopts("how much is the iphone 17", "iPhone 17 price 2026", line: #line)   // a year he did not contradict
        // Numbers he said count in reverse coverage.
        try assertMisses("are the 25, 73 and 205 buses running today", "bus status today", .reverse)
    }

    func testDatesNeutralWithRelativeDay() throws {
        try assertAdopts("who won the arsenal game last night", "Arsenal result 23 October")
        try assertAdopts("who won the arsenal game last night", "Arsenal result October 23rd")
        // Without a relative day the month is not neutral, and a bare day number never is.
        try assertMisses("who won the arsenal game", "Arsenal result 23 October", .unexplained)
        try assertMisses("who won the arsenal game last night", "Arsenal result 23", .numbers)
        // A day he never said stays a number to explain beside a month he did say, unless he said a relative day.
        try assertMisses("is the arsenal game in october", "Arsenal match October 23", .numbers)
    }

    func testSynonymGroups() throws {
        try assertAdopts("what time does the pret on oxford street close today", "Pret Oxford Street closing time")
        try assertAdopts("is the elizabeth line running ok", "Elizabeth line status")
        try assertAdopts("is the arsenal game on tonight", "Arsenal match tonight")
        try assertAdopts("what time does boots close today", "Boots opening hours")
        try assertAdopts("are there any buses to camden", "bus to Camden")   // light stemming
    }

    func testFuzzyEditDistanceOne() throws {
        try assertAdopts("what time does selfridges close today", "Selfridge's closing time")
        try assertAdopts("what time does tesco close today", "Tesca closing time")
        try assertMisses("what time does tesco close today", "Tasca closing time", .unexplained)   // two edits
        try assertMisses("what time does lidl close today", "Lidk closing time", .unexplained)    // under 5 letters
    }

    func testCompoundNeedsReverseCoverage() throws {
        try assertMisses("weather in leeds and the next train there", "weather Leeds today", .reverse, compound: true)
        let both = "how much is a flat white at pret and what time does it close"
        try assertMisses(both, "Pret closing time", .reverse, compound: true)
        try assertAdopts(both, "Pret closing time")   // the same words from a line that was not compound
        try assertAdopts(both, "Pret flat white price closing time", compound: true)
    }

    func testCityNeutralOnlyWhenTheSpecSentIt() throws {
        try assertAdopts("is there a pharmacy near me", "pharmacy near me London", city: "London")
        try assertMisses("is there a pharmacy near me", "pharmacy near me London", .unexplained)
        try assertMisses("is there a pharmacy near me", "pharmacy near me London", .unexplained, city: "Leeds",
                         country: "GB")
        // The book adopts with the place its own request sent, and with no other place.
        var sent = try book()
        let london = try fired(try hear(&sent, "item_a", "Is there a pharmacy near me?", at: 0,
                                        place: QuickPlace(city: "London", country: "GB")))
        guard case .inFlight(let adopted, _) = sent.adopt(callId: "call_a", modelQuery: "pharmacy near me London", at: 1)
        else { return XCTFail("the city the spec sent is neutral") }
        XCTAssertEqual(adopted.id, london.id)
        var placeless = try book()
        _ = try fired(try hear(&placeless, "item_a", "Is there a pharmacy near me?", at: 0))
        guard case .miss(.unexplained, _) = placeless.adopt(callId: "call_a", modelQuery: "pharmacy near me London",
                                                            at: 1)
        else { return XCTFail("a city the spec did not send is unexplained") }
    }

    func testHomeIsNeverNeutral() throws {
        // A3: the detector already skips this line (personal); the match is the second guard. Home is never sent.
        XCTAssertEqual(FastAnswerIntent.classify("is my train delayed", rules: try rules()), .skip(.personal))
        try assertMisses("is my train delayed", "train delays Harrow", .unexplained, city: "London", country: "GB")
    }

    func testSharedFixtureMatches() throws {
        let rules = try rules()
        let fixture = try XCTUnwrap(JSONValue.decode(try Data(contentsOf: Self.fixtureURL)), "the shared fixture")
        let rows = try XCTUnwrap(fixture["match_cases"]?.arrayValue)
        XCTAssertGreaterThanOrEqual(rows.count, 30)
        for row in rows {
            let id = try XCTUnwrap(row["id"]?.stringValue)
            let outcome = SpeculativeMatch.match(
                utterance: try XCTUnwrap(row["utterance"]?.stringValue, id),
                modelQuery: try XCTUnwrap(row["model_query"]?.stringValue, id),
                specQuery: row["spec_query"]?.stringValue, compound: row["compound"]?.boolValue ?? false,
                city: row["spec_place"]?["city"]?.stringValue, country: row["spec_place"]?["country"]?.stringValue,
                rules: rules)
            let adopt = try XCTUnwrap(row["adopt"]?.boolValue, id)
            XCTAssertEqual(outcome.adopts, adopt, "\(id): \(outcome)")
            XCTAssertEqual(outcome.miss?.rawValue, row["miss"]?.stringValue, id)
        }
    }

    // MARK: Ids (A5): the server's input item

    func testClaimUsesTheResponsesItem() throws {
        var book = try book()
        // The model's quick_search answers item_a: only item_a is claimed, never "the current item".
        book.claim(itemId: "item_a")
        XCTAssertEqual(try hear(&book, "item_a", flatWhite, at: 1), [.skip(.book(.claimed))])
        let entry = try fired(try hear(&book, "item_b", boots, at: 2))
        XCTAssertEqual(entry.itemId, "item_b")
    }

    func testClaimedTurnFiresNothing() throws {
        var book = try book()
        // The model asked before the transcript landed (§9.11): its later transcript fires nothing.
        book.claim(itemId: "item_a")
        XCTAssertEqual(try hear(&book, "item_a", flatWhite, at: 1), [.skip(.book(.claimed))])
        XCTAssertEqual(try hear(&book, "item_a", boots, at: 1.2), [], "a skip is reported once per item")
        XCTAssertTrue(book.entries.isEmpty)
        // Claimed after the fire: the spec stays (the model's call may adopt it), but nothing more fires.
        let first = try fired(try hear(&book, "item_b", pint, at: 2))
        book.claim(itemId: "item_b")
        XCTAssertEqual(try hear(&book, "item_b", "How much is a pint of Guinness at the Red Lion?", at: 2.5),
                       [.skip(.book(.claimed))])
        XCTAssertEqual(book.entries.map(\.id), [first.id])
        XCTAssertEqual(book.entries.first?.state, .inFlight)
    }

    func testLateTranscriptFiresNothing() throws {
        var book = try book()
        // r2: a transcript for an item that is no longer the newest fires nothing.
        XCTAssertEqual(try hear(&book, "item_a", flatWhite, at: 1, item: SpecItemStatus(isCurrent: false)),
                       [.skip(.book(.late))])
        XCTAssertTrue(book.entries.isEmpty)
        _ = try fired(try hear(&book, "item_b", flatWhite, at: 2))
    }

    func testDeclinedItemFiresOnlyAfterOverride() throws {
        var book = try book()
        // The controller reports, at the time of the call, whether r2's decline still stands for the item.
        XCTAssertEqual(try hear(&book, "item_a", flatWhite, at: 1, item: SpecItemStatus(declined: true)),
                       [.skip(.book(.declined))])
        XCTAssertTrue(book.entries.isEmpty)
        // r2 overrode the decline (handleDeclinedTranscript): the same item fires once.
        let entry = try fired(try hear(&book, "item_a", flatWhite, at: 1.1))
        XCTAssertEqual(entry.itemId, "item_a")
        XCTAssertEqual(try hear(&book, "item_a", flatWhite, at: 1.2), [.skip(.book(.dedupe))])
    }

    // MARK: Fire timing (FA-1: the server's final only)

    func testMediumAndHighFireOnTheFinal() throws {
        var book = try book()
        let london = QuickPlace(city: "London", country: "GB")
        let high = try fired(try hear(&book, "item_a", flatWhite, at: 1, place: london))
        XCTAssertEqual(high.confidence, .high)
        XCTAssertEqual(high.query, "how much is a flat white at pret")
        XCTAssertEqual(high.key, DroppedToolRerun.key("how much is a flat white at pret"))
        XCTAssertEqual(high.cues, [.price])
        XCTAssertFalse(high.compound)
        XCTAssertEqual(high.source, .serverFinal)
        XCTAssertEqual(high.place, london, "the place the spec request sends (A3)")
        XCTAssertEqual(high.utterance, flatWhite)
        XCTAssertEqual(high.firedAt, 1)
        XCTAssertEqual(high.state, .inFlight)
        XCTAssertNil(high.adoptedBy)

        let medium = try fired(try hear(&book, "item_b", "What's the Liverpool score?", at: 5))
        XCTAssertEqual(medium.confidence, .medium)
        XCTAssertNotEqual(medium.id, high.id)
        // A partial fires nothing in FA-1, whatever its confidence (the partial rules come with FA2-2).
        XCTAssertEqual(try hear(&book, "item_c", boots, at: 9, isFinal: false), [])
        XCTAssertEqual(book.entries.count, 2)
    }

    // MARK: Budgets

    func testOneInFlightTwoPerItemFourPerMinute() throws {
        var book = try book()
        // At most one in flight: a newer item's fire cancels an older, unadopted in-flight spec.
        let a = try fired(try hear(&book, "item_a", flatWhite, at: 0))
        let toB = try hear(&book, "item_b", boots, at: 1)
        let b = try fired(toB)
        XCTAssertEqual(cancels(toB), [a.id: .newer])
        XCTAssertEqual(book.entries.first { $0.id == a.id }?.state, .cancelled(.newer))
        // A ready spec of an older item is done, so it stays adoptable.
        book.resultArrived(id: b.id, result: result(), error: nil, at: 2)
        let toC = try hear(&book, "item_c", pint, at: 3)
        let c = try fired(toC)
        XCTAssertEqual(cancels(toC), [:])
        // Two fires per item: the second needs a new content word and replaces the first.
        XCTAssertEqual(try hear(&book, "item_c", "How much is a pint at the Red Lion please?", at: 3.1),
                       [.skip(.book(.dedupe))], "no new content word")
        let refire = try hear(&book, "item_c", "How much is a pint of Guinness at the Red Lion?", at: 3.2)
        XCTAssertEqual(cancels(refire), [c.id: .refire])
        _ = try fired(refire)
        XCTAssertEqual(try hear(&book, "item_c", "How much is a pint of Guinness at the Red Lion tonight?", at: 3.3),
                       [.skip(.book(.budgetUtterance))])
        // Four per rolling minute on a server without spec admission (a, b, c and the refire so far).
        XCTAssertEqual(try hear(&book, "item_d", arsenal, at: 30), [.skip(.book(.budgetMinute))])
        XCTAssertEqual(try hear(&book, "item_e", line, at: 59.9), [.skip(.book(.budgetMinute))])
        _ = try fired(try hear(&book, "item_f", line, at: 60.0))   // a, at 0, left the minute
        // A refire also replaces the item's earlier spec once it is answered (ready and not adopted).
        var answered = try self.book()
        let first = try fired(try hear(&answered, "item_a", pint, at: 0))
        answered.resultArrived(id: first.id, result: result(), error: nil, at: 2)
        let again = try hear(&answered, "item_a", "How much is a pint of Guinness at the Red Lion?", at: 2.5)
        XCTAssertEqual(cancels(again), [first.id: .refire])
        _ = try fired(again)
        XCTAssertEqual(answered.entry(id: first.id)?.state, .cancelled(.refire))
    }

    func testPacedFireCancelsNothing() throws {
        var book = try book()
        var pacer = QuickRoutePacer()
        // The controller passes the pacer's view of the route into every fire (FA1-4, FA1-6).
        let a = try fired(try hear(&book, "item_a", flatWhite, at: 0, route: pacer.routeStatus(now: 0)))
        pacer.noteSent(speculative: true, at: 0)
        // item_b's final lands 0.6 s later. The live server refuses a second call within 1 s, so the pacer would not
        // send that spec: the book skips it before it cancels item_a's running spec or counts a fire (A1).
        let toB = try hear(&book, "item_b", boots, at: 0.6, route: pacer.routeStatus(now: 0.6))
        XCTAssertEqual(cancels(toB), [:], "a paced fire cancels nothing")
        XCTAssertFalse(toB.contains { if case .fire = $0 { return true }; return false }, "and fires nothing")
        XCTAssertEqual(toB, [.skip(.pacer(.paced))])
        XCTAssertEqual(book.entry(id: a.id)?.state, .inFlight)
        XCTAssertEqual(try hear(&book, "item_b", boots, at: 0.7, route: pacer.routeStatus(now: 0.7)), [],
                       "a skip is reported once per item")
        // item_a's own refire, paced too, does not replace its running spec.
        let refire = try hear(&book, "item_a", "How much is a flat white with oat milk at Pret?", at: 0.8,
                              route: pacer.routeStatus(now: 0.8))
        XCTAssertEqual(cancels(refire), [:])
        XCTAssertEqual(refire, [.skip(.pacer(.paced))])
        XCTAssertEqual(book.entries.map(\.id), [a.id])
        // Nothing was counted: once the pacer allows it, item_b fires (replacing item_a's running spec, as before) ...
        let later = try hear(&book, "item_b", boots, at: 1.1, route: pacer.routeStatus(now: 1.1))
        _ = try fired(later)
        XCTAssertEqual(cancels(later), [a.id: .newer])
        pacer.noteSent(speculative: true, at: 1.1)
        // ... and the minute holds only the two fires that left: two more fit (four a minute without spec admission).
        _ = try fired(try hear(&book, "item_c", pint, at: 2.2, route: pacer.routeStatus(now: 2.2)))
        pacer.noteSent(speculative: true, at: 2.2)
        _ = try fired(try hear(&book, "item_d", arsenal, at: 3.3, route: pacer.routeStatus(now: 3.3)))
        pacer.noteSent(speculative: true, at: 3.3)
        XCTAssertEqual(try hear(&book, "item_e", line, at: 4.4, route: pacer.routeStatus(now: 4.4)),
                       [.skip(.book(.budgetMinute))])
        // The pacer's other refusals reach the book the same way: here a server budget refusal stops specs.
        var refused = QuickRoutePacer()
        refused.noteRefusal(code: "quick_rate_limited", speculative: true, at: 10)
        var quiet = try self.book()
        XCTAssertEqual(try hear(&quiet, "item_a", flatWhite, at: 30, route: refused.routeStatus(now: 30)),
                       [.skip(.pacer(.serverBudget))])
        XCTAssertTrue(quiet.entries.isEmpty)
    }

    func testEightPerMinuteWithSpecAdmission() throws {
        var book = try book()
        let admitted = SpecRouteStatus(specAdmission: true, callsLastMinute: 0)
        let lines = [flatWhite, boots, arsenal, line, pint, "What's the Liverpool score?", "Is there a pharmacy near me?",
                     "What's the pound to euro exchange rate?", "Any news on the tube strike today?"]
        for (i, text) in lines.prefix(8).enumerated() {
            _ = try fired(try hear(&book, "item_\(i)", text, at: Double(i), route: admitted))
        }
        XCTAssertEqual(try hear(&book, "item_8", lines[8], at: 8, route: admitted), [.skip(.book(.budgetMinute))])
        _ = try fired(try hear(&book, "item_9", lines[8], at: 60, route: admitted))
    }

    func testRouteShareSkipAtSeven() throws {
        var book = try book()
        // The live server allows 10 quick-route calls per device per minute (specs and real calls together).
        XCTAssertEqual(try hear(&book, "item_a", flatWhite, at: 0, route: SpecRouteStatus(callsLastMinute: 7)),
                       [.skip(.book(.routeShare))])
        _ = try fired(try hear(&book, "item_b", flatWhite, at: 1, route: SpecRouteStatus(callsLastMinute: 6)))
        // With spec admission, specs have their own server bucket.
        _ = try fired(try hear(&book, "item_c", boots, at: 2,
                               route: SpecRouteStatus(specAdmission: true, callsLastMinute: 9)))
    }

    func testDedupeWithinTTL() throws {
        var book = try book()
        let first = try fired(try hear(&book, "item_a", flatWhite, at: 0))
        // The same normalised query (DroppedToolRerun.key) from a later item reuses the entry.
        XCTAssertEqual(try hear(&book, "item_b", "How much is a flat white at Pret", at: 10), [.skip(.book(.dedupe))])
        XCTAssertEqual(book.entries.map(\.id), [first.id])
        // The reused entry serves the later item's model call.
        var served = book
        guard case .inFlight(let adopted, _) = served.adopt(callId: "call_b", modelQuery: "Pret flat white price",
                                                            at: 11)
        else { return XCTFail("the reused entry is adopted") }
        XCTAssertEqual(adopted.id, first.id)
        // After the TTL it fires again.
        XCTAssertEqual(book.expire(at: 30), [.cancel(id: first.id, reason: .ttl)])
        _ = try fired(try hear(&book, "item_c", flatWhite, at: 31))
        // A refire of the same item needs a new content word, even when the words differ ("the" for "a").
        var refire = try self.book()
        _ = try fired(try hear(&refire, "item_a", pint, at: 0))
        XCTAssertEqual(try hear(&refire, "item_a", "How much is the pint at the Red Lion?", at: 0.5),
                       [.skip(.book(.dedupe))])
        XCTAssertEqual(refire.entries.count, 1)
    }

    func testExpiredAfterThirtySeconds() throws {
        var book = try book()
        let first = try fired(try hear(&book, "item_a", flatWhite, at: 0))
        guard case .inFlight(let early, _) = book.adopt(callId: "call_1", modelQuery: "Pret flat white price", at: 29.9)
        else { return XCTFail("adoptable within its TTL") }
        XCTAssertEqual(early.id, first.id)

        var other = try self.book()
        let late = try fired(try hear(&other, "item_a", flatWhite, at: 0))
        XCTAssertEqual(other.adopt(callId: "call_1", modelQuery: "Pret flat white price", at: 30),
                       .miss(.expired, reverse: 100), "never adopted at 30 s")
        XCTAssertEqual(other.expire(at: 30), [.cancel(id: late.id, reason: .ttl)], "an unused spec ends at its TTL")
        XCTAssertEqual(other.expire(at: 31), [], "once")
        XCTAssertEqual(other.adopt(callId: "call_2", modelQuery: "Pret flat white price", at: 40),
                       .miss(.expired, reverse: 100))
        // Long after the TTL the entry is gone.
        _ = other.expire(at: 61)
        XCTAssertTrue(other.entries.isEmpty)
        XCTAssertEqual(other.adopt(callId: "call_3", modelQuery: "Pret flat white price", at: 61),
                       .miss(.noSpec, reverse: nil))
    }

    // MARK: Adopted specs (A5)

    func testAdoptedSpecNotCountedInFlightCap() throws {
        var book = try book()
        let a = try fired(try hear(&book, "item_a", flatWhite, at: 0))
        guard case .inFlight = book.adopt(callId: "call_a", modelQuery: "Pret flat white price", at: 1.3)
        else { return XCTFail("adopted in flight") }
        // A newer item's fire does not cancel the adopted spec: it no longer counts toward the cap.
        let toB = try hear(&book, "item_b", boots, at: 4)
        let b = try fired(toB)
        XCTAssertEqual(cancels(toB), [:])
        let toC = try hear(&book, "item_c", pint, at: 6)
        _ = try fired(toC)
        XCTAssertEqual(cancels(toC), [b.id: .newer], "the unadopted one is replaced")
        XCTAssertEqual(book.entries.first { $0.id == a.id }?.state, .inFlight)
        XCTAssertEqual(book.entries.first { $0.id == a.id }?.adoptedBy, "call_a")
    }

    func testRefireNeverCancelsAnAdoptedSpec() throws {
        var book = try book()
        let first = try fired(try hear(&book, "item_a", pint, at: 0))
        // Adopted by a call that answered another item (no claim on item_a).
        guard case .inFlight = book.adopt(callId: "call_x", modelQuery: "Red Lion pint price", at: 1)
        else { return XCTFail("adopted in flight") }
        let refire = try hear(&book, "item_a", "How much is a pint of Guinness at the Red Lion?", at: 2)
        _ = try fired(refire)
        XCTAssertEqual(cancels(refire), [:])
        XCTAssertEqual(book.entries.first { $0.id == first.id }?.state, .inFlight)
    }

    // MARK: Adoption

    func testAdoptedOnlyOnce() throws {
        var book = try book()
        let entry = try fired(try hear(&book, "item_a", flatWhite, at: 0))
        book.resultArrived(id: entry.id, result: result(), error: nil, at: 3.5)
        guard case .ready(let adopted, let reverse) = book.adopt(callId: "call_1", modelQuery: "Pret flat white price",
                                                                 at: 4) else {
            return XCTFail("ready")
        }
        XCTAssertEqual(adopted.id, entry.id)
        XCTAssertEqual(adopted.adoptedBy, "call_1")
        XCTAssertEqual(reverse, 100)
        if case .ready(let r, let at) = adopted.state {
            XCTAssertEqual(r, result())
            XCTAssertEqual(at, 3.5)
        } else {
            XCTFail("the result in hand")
        }
        // The same question again: an entry is adopted at most once, so the second call runs its own search (§9.12).
        XCTAssertEqual(book.adopt(callId: "call_2", modelQuery: "Pret flat white price", at: 9),
                       .miss(.consumed, reverse: 100))
        // A model query that matches nothing names the newest entry's reason.
        XCTAssertEqual(book.adopt(callId: "call_3", modelQuery: "Costa flat white price", at: 9),
                       .miss(.unexplained, reverse: 75))
        var empty = try self.book()
        XCTAssertEqual(empty.adopt(callId: "call_4", modelQuery: "Pret flat white price", at: 9),
                       .miss(.noSpec, reverse: nil))
        // He asks the same thing again: a used entry does not dedupe it, so a fresh search runs and can be adopted.
        let again = try fired(try hear(&book, "item_b", flatWhite, at: 10))
        XCTAssertNotEqual(again.id, entry.id)
        guard case .inFlight(let fresh, _) = book.adopt(callId: "call_5", modelQuery: "Pret flat white price", at: 11)
        else { return XCTFail("the fresh search is adopted") }
        XCTAssertEqual(fresh.id, again.id)
    }

    func testUnsureNeverReadyAdopted() throws {
        var book = try book()
        let unsure = try fired(try hear(&book, "item_a", flatWhite, at: 0))
        book.resultArrived(id: unsure.id, result: result(unsure: true), error: nil, at: 3)
        XCTAssertEqual(book.adopt(callId: "call_1", modelQuery: "Pret flat white price", at: 4),
                       .miss(.unsure, reverse: 100))
        // A sure result needs an https source to be adopted as ready.
        var sourceless = try self.book()
        let plain = try fired(try hear(&sourceless, "item_a", flatWhite, at: 0))
        sourceless.resultArrived(id: plain.id, result: result(url: "http://example.com/menu"), error: nil, at: 3)
        XCTAssertEqual(sourceless.adopt(callId: "call_1", modelQuery: "Pret flat white price", at: 4),
                       .miss(.noSource, reverse: 100))
        // A failed spec is not adopted either.
        var failed = try self.book()
        let broken = try fired(try hear(&failed, "item_a", flatWhite, at: 0))
        failed.resultArrived(id: broken.id, result: nil, error: "transport", at: 2)
        XCTAssertEqual(failed.adopt(callId: "call_1", modelQuery: "Pret flat white price", at: 4),
                       .miss(.failed, reverse: 100))
        XCTAssertEqual(failed.entries.first?.state, .failed("transport"))
    }

    // MARK: The in-flight rule (A4)

    func testInFlightUnsureRerunsUnlessSameKey() throws {
        let spec = "how much is a flat white at pret"
        var rule = SpecInFlightRule()
        XCTAssertEqual(rule.decide(result: result(unsure: true), error: nil, specQuery: spec,
                                   modelQuery: "Pret flat white price", routerCancelled: false),
                       .fallback(why: "unsure"))
        var same = SpecInFlightRule()
        XCTAssertEqual(same.decide(result: result(unsure: true), error: nil, specQuery: spec,
                                   modelQuery: "How much is a flat white at Pret?", routerCancelled: false),
                       .deliver(result(unsure: true)), "the same key: a rerun would ask the same thing")
        var sure = SpecInFlightRule()
        XCTAssertEqual(sure.decide(result: result(), error: nil, specQuery: spec, modelQuery: "Pret flat white price",
                                   routerCancelled: false), .deliver(result()))
    }

    func testPromotableErrorIsTheCallsOutcome() throws {
        for code in ["search_timeout", "timeout"] {
            var rule = SpecInFlightRule()
            XCTAssertEqual(rule.decide(result: nil, error: code, specQuery: "a b c", modelQuery: "a b c d",
                                       routerCancelled: false), .callOutcome(code), code)
            XCTAssertFalse(rule.fellBack)
        }
        // The deadline of an adopted in-flight search: the normal one minus the spec's age, never under 2 s.
        XCTAssertEqual(SpecInFlightRule.deadline(normal: 15, specAge: 1.5), 13.5)
        XCTAssertEqual(SpecInFlightRule.deadline(normal: 15, specAge: 14), 2)
        XCTAssertEqual(SpecInFlightRule.deadline(normal: 15, specAge: -1), 15, "a clock step never lengthens it")
    }

    func testOtherErrorFallsBackOnce() throws {
        for code in ["transport", "quick_too_soon", "quick_busy", "http_503", "cancelled", "stream_incomplete"] {
            var rule = SpecInFlightRule()
            XCTAssertEqual(rule.decide(result: nil, error: code, specQuery: "a b c", modelQuery: "a b c d",
                                       routerCancelled: false), .fallback(why: code), code)
            XCTAssertTrue(rule.fellBack)
            // The fallback's own outcome is the call's: never a second fallback.
            XCTAssertEqual(rule.decide(result: nil, error: "transport", specQuery: "a b c", modelQuery: "a b c d",
                                       routerCancelled: false), .callOutcome("transport"))
            XCTAssertEqual(rule.decide(result: result(unsure: true), error: nil, specQuery: "a b c",
                                       modelQuery: "a b c d", routerCancelled: false), .deliver(result(unsure: true)))
        }
        // The router task itself was cancelled (cancelSearch, Stop): nothing more, never a fallback search (A5).
        var cancelled = SpecInFlightRule()
        XCTAssertEqual(cancelled.decide(result: nil, error: "cancelled", specQuery: "a b c", modelQuery: "a b c d",
                                        routerCancelled: true), .stop)
        XCTAssertFalse(cancelled.fellBack)
        var empty = SpecInFlightRule()
        XCTAssertEqual(empty.decide(result: nil, error: nil, specQuery: "a b c", modelQuery: "a b c d",
                                    routerCancelled: false), .fallback(why: "error"))
    }

    // MARK: Lifetime

    func testSideTalkDoesNotCancelButExpires() throws {
        var book = try book()
        let entry = try fired(try hear(&book, "item_a", flatWhite, at: 0))
        // The model declined the turn: nothing ends the spec but its TTL (r2 may override; he may say "check online").
        XCTAssertEqual(try hear(&book, "item_b", "Yeah I know, she said that", at: 2), [])
        book.resultArrived(id: entry.id, result: result(), error: nil, at: 3.4)
        XCTAssertEqual(book.expire(at: 20), [])
        XCTAssertEqual(book.entries.first?.state, .ready(result(), arrivedAt: 3.4))
        XCTAssertEqual(book.expire(at: 30), [.cancel(id: entry.id, reason: .ttl)])
        XCTAssertEqual(book.adopt(callId: "call_1", modelQuery: "Pret flat white price", at: 31),
                       .miss(.expired, reverse: 100))
    }

    func testCancelCommandCancelsAllButAdopted() throws {
        var book = try book()
        let adopted = try fired(try hear(&book, "item_a", flatWhite, at: 0))
        guard case .inFlight = book.adopt(callId: "call_a", modelQuery: "Pret flat white price", at: 1)
        else { return XCTFail("adopted") }
        let ready = try fired(try hear(&book, "item_b", boots, at: 2))
        book.resultArrived(id: ready.id, result: result(), error: nil, at: 4)
        let running = try fired(try hear(&book, "item_c", pint, at: 5))
        // "never mind", Stop, cancel_task: every unadopted spec ends; an adopted one ends with its router task.
        let actions = book.cancelAll(reason: .cancelCommand)
        XCTAssertEqual(cancels(actions), [ready.id: .cancelCommand, running.id: .cancelCommand])
        XCTAssertEqual(actions.count, 2)
        XCTAssertEqual(book.entries.first { $0.id == adopted.id }?.state, .inFlight)
        XCTAssertEqual(book.adopt(callId: "call_b", modelQuery: "Boots closing time today", at: 6),
                       .miss(.cancelled, reverse: 100))
        // A result that lands after the cancel never revives the spec.
        book.resultArrived(id: running.id, result: result(), error: nil, at: 6.5)
        XCTAssertEqual(book.entry(id: running.id)?.state, .cancelled(.cancelCommand))
        XCTAssertEqual(book.adopt(callId: "call_c", modelQuery: "Red Lion pint price", at: 7),
                       .miss(.cancelled, reverse: 100))
        XCTAssertEqual(book.cancelAll(reason: .cancelCommand), [], "nothing left to cancel")
    }

    /// FA1-6 follow-up: Settings › Listening › Fast answers turned off mid-conversation ends every spec no call has
    /// adopted, with the switch's own code (off), as a cancel command does: an adopted one is its call's own search and
    /// runs on, and the book keeps its items (a claim still holds if the switch comes back on).
    func testSwitchOffEndsAllButAdopted() throws {
        let off = try XCTUnwrap(SpecCancelReason(rawValue: "off"), "the switch's own code")
        var book = try book()
        let adopted = try fired(try hear(&book, "item_a", flatWhite, at: 0))
        guard case .inFlight = book.adopt(callId: "call_a", modelQuery: "Pret flat white price", at: 1)
        else { return XCTFail("adopted") }
        let ready = try fired(try hear(&book, "item_b", boots, at: 2))
        book.resultArrived(id: ready.id, result: result(), error: nil, at: 4)
        let running = try fired(try hear(&book, "item_c", pint, at: 5))
        book.claim(itemId: "item_d")
        let actions = book.cancelAll(reason: off)
        XCTAssertEqual(cancels(actions), [ready.id: off, running.id: off])
        XCTAssertEqual(actions.count, 2)
        XCTAssertEqual(book.entries.first { $0.id == adopted.id }?.state, .inFlight, "an adopted spec runs on")
        XCTAssertEqual(book.cancelAll(reason: off), [], "nothing left to end")
        XCTAssertEqual(try hear(&book, "item_d", arsenal, at: 6), [.skip(.book(.claimed))], "the claim stays")
    }

    func testRouterCancelAllEndsEverySpec() throws {
        var book = try book()
        let adopted = try fired(try hear(&book, "item_a", flatWhite, at: 0))
        guard case .inFlight = book.adopt(callId: "call_a", modelQuery: "Pret flat white price", at: 1)
        else { return XCTFail("adopted") }
        let ready = try fired(try hear(&book, "item_b", boots, at: 2))
        book.resultArrived(id: ready.id, result: result(), error: nil, at: 4)
        let running = try fired(try hear(&book, "item_c", pint, at: 5))
        book.claim(itemId: "item_d")
        // The router's tasks all end (end, reconnect, offline, background park): every spec ends with them, adopted
        // ones included; only the renewal hand-over keeps the book (no call here).
        let actions = book.cancelAll(reason: .end)
        XCTAssertEqual(cancels(actions), [adopted.id: .end, ready.id: .end, running.id: .end])
        XCTAssertTrue(book.entries.isEmpty)
        // The claims went with them; the minute budget did not (the server still counts those calls).
        _ = try fired(try hear(&book, "item_d", arsenal, at: 6))
        XCTAssertEqual(try hear(&book, "item_e", line, at: 7), [.skip(.book(.budgetMinute))])
    }

    // MARK: Logging (A13)

    func testSkipReasonsOncePerItemNeverNoCueOrGeneral() throws {
        var book = try book()
        XCTAssertEqual(try hear(&book, "item_a", "How do I poach an egg?", at: 0), [], "general is never logged")
        XCTAssertEqual(try hear(&book, "item_b", "What's the capital of Portugal?", at: 1), [], "no_cue is never logged")
        XCTAssertEqual(try hear(&book, "item_c", "Is my train delayed?", at: 2), [.skip(.detector(.personal))])
        XCTAssertEqual(try hear(&book, "item_c", "Is my train delayed?", at: 2.1), [], "once per item")
        XCTAssertEqual(try hear(&book, "item_d", "Is my train delayed?", at: 3), [.skip(.detector(.personal))])
        // Whatever the item's state: a declined, late or claimed line that is no lookup logs nothing either.
        let rules = try rules()
        XCTAssertEqual(FastAnswerIntent.classify("What's the capital of Portugal?", rules: rules), .skip(.noCue))
        XCTAssertEqual(FastAnswerIntent.classify("How do I poach an egg?", rules: rules), .skip(.general))
        XCTAssertEqual(try hear(&book, "item_e", "What's the capital of Portugal?", at: 4,
                                item: SpecItemStatus(declined: true)), [], "declined no_cue")
        XCTAssertEqual(try hear(&book, "item_f", "How do I poach an egg?", at: 5, item: SpecItemStatus(isCurrent: false)),
                       [], "late general")
        book.claim(itemId: "item_g")
        XCTAssertEqual(try hear(&book, "item_g", "What's the capital of Portugal?", at: 6), [], "claimed no_cue")
        // A declined lookup still logs its one skip.
        XCTAssertEqual(try hear(&book, "item_h", flatWhite, at: 7, item: SpecItemStatus(declined: true)),
                       [.skip(.book(.declined))])
        // Every reason is a code the probe builder accepts.
        for reason in Book.SkipReason.allCases { XCTAssertNotNil(reason.rawValue.range(of: "^[a-z_]+$",
                                                                                      options: .regularExpression)) }
        XCTAssertEqual(Book.MissReason.noSpec.rawValue, "none")
        XCTAssertEqual(SpecCancelReason.cancelCommand.rawValue, "cancel_cmd")
        XCTAssertEqual(SpecSource.serverFinal.rawValue, "server_final")
    }

    // MARK: FA1-6: strict mode, the live specs, the early image

    /// Strict mode ("Answer only when named"; the controller's `namesAster` said no): an unnamed lookup is skipped
    /// strict_no_name, once per item, and fires nothing. A line the detector skips keeps its own reason (the Python
    /// replay's order), one that is no lookup logs nothing, a declined item reports that first, and a named lookup fires.
    func testStrictModeSkipsAnUnnamedLookupOnce() throws {
        var book = try book()
        let unnamed = SpecItemStatus(strictNoName: true)
        XCTAssertEqual(try hear(&book, "item_a", flatWhite, at: 1, item: unnamed), [.skip(.book(.strictNoName))])
        XCTAssertEqual(try hear(&book, "item_a", flatWhite, at: 1.1, item: unnamed), [], "once per item")
        XCTAssertTrue(book.entries.isEmpty, "nothing fired")
        XCTAssertEqual(try hear(&book, "item_b", "Is my train delayed?", at: 2, item: unnamed),
                       [.skip(.detector(.personal))], "the detector's reason first")
        XCTAssertEqual(try hear(&book, "item_c", "What's the capital of Portugal?", at: 3, item: unnamed), [],
                       "no lookup: nothing logged")
        XCTAssertEqual(try hear(&book, "item_d", flatWhite, at: 4, item: SpecItemStatus(declined: true, strictNoName: true)),
                       [.skip(.book(.declined))])
        XCTAssertEqual(try fired(try hear(&book, "item_e", flatWhite, at: 5)).itemId, "item_e", "named: it fires")
        XCTAssertEqual(Book.SkipReason.strictNoName.rawValue, "strict_no_name", "the Python replay's code")
    }

    /// fast_miss's live_specs: the specs a model call could still adopt, running or in hand, not adopted, within the TTL.
    func testLiveSpecsCountsWhatACallCouldStillAdopt() throws {
        var book = try book()
        XCTAssertEqual(book.liveSpecs(at: 0), 0)
        let first = try fired(try hear(&book, "item_a", flatWhite, at: 1))
        XCTAssertEqual(book.liveSpecs(at: 1), 1, "running")
        book.resultArrived(id: first.id, result: result(), error: nil, at: 2)
        XCTAssertEqual(book.liveSpecs(at: 2), 1, "in hand")
        guard case .ready = book.adopt(callId: "call_a", modelQuery: "Pret flat white price", at: 3) else {
            return XCTFail("the answer in hand is adopted")
        }
        XCTAssertEqual(book.liveSpecs(at: 3), 0, "adopted")
        let second = try fired(try hear(&book, "item_b", boots, at: 4))
        XCTAssertEqual(book.liveSpecs(at: 4 + SpecTuning.ttl - 0.1), 1)
        XCTAssertEqual(book.liveSpecs(at: 4 + SpecTuning.ttl), 0, "past its TTL")
        book.resultArrived(id: second.id, result: nil, error: "quick_too_soon", at: 5)
        XCTAssertEqual(book.liveSpecs(at: 5), 0, "failed")
    }

    /// Critique C: an answer in hand's fact image is fetched early only for a high spec of an addressed turn with lens
    /// images on, and only for a sure answer with a fact and an image (the router's own rule for a result).
    func testEarlyImageOnlyForAHighSpecOfAnAddressedTurn() throws {
        var sure = result()
        XCTAssertNil(SpecImagePrefetch.image(of: sure), "no fact: nothing to fetch")
        sure.fact = QuickFact(value: "£3.95", label: "Flat white")
        XCTAssertNil(SpecImagePrefetch.image(of: sure), "no image")
        sure.image = QuickImage(url: "https://example.com/flat-white.jpg", sourceId: "s1", width: 120, height: 120)
        XCTAssertEqual(SpecImagePrefetch.image(of: sure), "https://example.com/flat-white.jpg")
        var unsure = result(unsure: true)
        unsure.fact = sure.fact
        unsure.image = sure.image
        XCTAssertNil(SpecImagePrefetch.image(of: unsure), "an unsure answer goes without one")

        XCTAssertTrue(SpecImagePrefetch.allowed(confidence: .high, addressed: true, imagesOn: true))
        XCTAssertFalse(SpecImagePrefetch.allowed(confidence: .medium, addressed: true, imagesOn: true), "a medium spec")
        XCTAssertFalse(SpecImagePrefetch.allowed(confidence: .high, addressed: false, imagesOn: true), "side talk")
        XCTAssertFalse(SpecImagePrefetch.allowed(confidence: .high, addressed: true, imagesOn: false), "lens images off")
    }
}
