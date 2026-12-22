// Cloud bridge P3 (docs/wave2/cloud-bridge-design.md §5.1, §5.3, §5.10; crits B8, S12; wave-2 build plan step P3): a
// machine job's result as a quick result, so the router's taskResults, History's RECENT CONVERSATION
// (RecentLookup.summary), the journal's searchResult and the card evidence take it unchanged. The answer is built from
// the validated fields only, never the 300-character summary; the fact fits QuickFact; an unsure result has no fact;
// sources are https. Synthetic data only (the shared Fixtures/hands-wire-v1.json): nothing here has run against the
// bridge, the phone or the glasses.

import XCTest

final class HandsResultBridgeTests: XCTestCase {

    static func flights() throws -> HandsResult {
        let event = try HandsWireTests.up(try HandsWireTests.loadFixture(), seq: 8)
        guard case .result(let result) = event.payload else { throw Missing() }
        return result
    }

    struct Missing: Error {}

    static func result(hero: String = "£84", label: String = "Ryanair · Mon 2 Nov 07:10 STN",
                       rows: [HandsResultRow] = [HandsResultRow(label: "easyJet 9:40 LGW", value: "£91")],
                       summary: String = "", sources: [HandsSource] = [], confidence: HandsConfidence = .checked) -> HandsResult {
        HandsResult(hero: hero, label: label, rows: rows, summary: summary, sources: sources,
                    checkedAt: HandsWireTests.iso("2026-10-24T08:12:37.900Z"), confidence: confidence, isPrivate: false,
                    stoppedAt: nil)
    }

    func testBridgedResultFeedsRecentLookupSummary() throws {
        let bridged = try XCTUnwrap(HandsResultBridge.quickResult(try Self.flights(), elapsedMs: 32_600))
        let summary = RecentLookup.summary(bridged)
        // History's RECENT CONVERSATION logs "Found: £84 · Ryanair · Mon 2 Nov 07:10 STN · …" under the ask.
        XCTAssertEqual(summary.text, "£84 · Ryanair · Mon 2 Nov 07:10 STN · easyJet 9:40 LGW £91 · Ryanair 18:25 £99")
        XCTAssertTrue(summary.text.hasPrefix("£84 · Ryanair · Mon 2 Nov 07:10 STN · "))
        XCTAssertFalse(summary.unsure)
        XCTAssertEqual(bridged.visual, VisualAnswer(kind: .fact, hero: "£84",
                                                    rows: [VisualRow(label: "Ryanair · Mon 2 Nov 07:10 STN"),
                                                           VisualRow(label: "easyJet 9:40 LGW", value: "£91"),
                                                           VisualRow(label: "Ryanair 18:25", value: "£99")],
                                                    sourceIds: ["m1"]))
        // The evidence holds the hero, so a card's number can be checked against it.
        XCTAssertTrue(bridged.evidenceTexts.contains("£84"))
        XCTAssertTrue(CardEvidence(texts: bridged.evidenceTexts).numbers.contains(84))
        XCTAssertEqual(bridged.provider, "machine")
        XCTAssertEqual(bridged.elapsedMs, 32_600)
        XCTAssertTrue(bridged.live)
        XCTAssertTrue(bridged.searched, "the delivery path treats it as an answer")
        XCTAssertFalse(bridged.viaResearchFallback)

        // A result whose hero moved into the summary: the label and rows still give the log line.
        let noHero = try XCTUnwrap(HandsResultBridge.quickResult(Self.result(hero: "")))
        XCTAssertNil(noHero.visual)
        XCTAssertNil(noHero.fact)
        XCTAssertEqual(RecentLookup.summary(noHero).text, "Ryanair · Mon 2 Nov 07:10 STN · easyJet 9:40 LGW · £91")
    }

    func testFactFitsQuickFactLimits() throws {
        // Crit S12: QuickFact is value <= 12 and label <= 26, so both are fitted before bridging.
        let bridged = try XCTUnwrap(HandsResultBridge.quickResult(try Self.flights()))
        let fact = try XCTUnwrap(bridged.fact)
        XCTAssertEqual(fact, QuickFact(value: "£84", label: "Ryanair · Mon 2 Nov 07:10…"))
        XCTAssertLessThanOrEqual(LensText.visibleLength(fact.value), CardValidator.factValueLimit)
        XCTAssertLessThanOrEqual(LensText.visibleLength(fact.label), CardValidator.factLabelLimit)
        // The quick fact card accepts it as is.
        let built = try XCTUnwrap(QuickAnswerCard.buildFact(fact, sources: bridged.sources, evidence: bridged.evidenceTexts,
                                                            context: CardValidationContext()))
        XCTAssertEqual(built.content, .fact(value: "£84", label: "Ryanair · Mon 2 Nov 07:10…",
                                            provenance: .sources("Google Flights", more: 0), image: nil))
        XCTAssertEqual(HandsResultBridge.quickResult(Self.result(hero: "Sent", label: "Email to Sam Patel", rows: []))?.fact,
                       QuickFact(value: "Sent", label: "Email to Sam Patel"))

        // The value is never cut: a 13- or 14-character hero gives no fact (it stays the visual's hero).
        let wide = try XCTUnwrap(HandsResultBridge.quickResult(Self.result(hero: "£1,234,567.89")))
        XCTAssertNil(wide.fact)
        XCTAssertEqual(wide.visual?.hero, "£1,234,567.89")
        // A label whose cut would lose a number, or no label at all, gives no fact.
        XCTAssertNil(HandsResultBridge.quickResult(Self.result(label: "Cheapest fare from Stansted on Mon 2 Nov"))?.fact)
        XCTAssertNil(HandsResultBridge.quickResult(Self.result(label: ""))?.fact)
        for label in ["Ryanair · Mon 2 Nov 07:10 STN", "Cheapest gym near Islington", "Email to Sam Patel"] {
            if let fact = HandsResultBridge.quickResult(Self.result(label: label))?.fact {
                XCTAssertLessThanOrEqual(LensText.visibleLength(fact.value), 12, label)
                XCTAssertLessThanOrEqual(LensText.visibleLength(fact.label), 26, label)
            }
        }
    }

    func testAnswerIsTheValidatedFieldsNotTheSummary() throws {
        // B8: answer = hero · label · rows; the 300-character summary stays on the phone (the Jobs detail).
        let flights = try Self.flights()
        XCTAssertFalse(flights.summary.isEmpty)
        let bridged = try XCTUnwrap(HandsResultBridge.quickResult(flights))
        XCTAssertEqual(bridged.answer, "£84 · Ryanair · Mon 2 Nov 07:10 STN · easyJet 9:40 LGW · £91 · Ryanair 18:25 · £99")
        XCTAssertEqual(HandsResultBridge.answer(flights), bridged.answer)
        XCTAssertFalse(bridged.answer.contains("Cheapest direct"))
        XCTAssertEqual(bridged.facts, ["£84 · Ryanair · Mon 2 Nov 07:10 STN", "easyJet 9:40 LGW · £91", "Ryanair 18:25 · £99"])
        XCTAssertFalse(bridged.evidenceTexts.contains { $0.contains("Assumed one adult") })

        // A number that is only in the summary never becomes evidence for a card.
        let long = String(repeating: "word ", count: 50) + "and the return is £12"
        let summaryOnly = try XCTUnwrap(HandsResultBridge.quickResult(Self.result(summary: long)))
        let numbers = CardEvidence(texts: summaryOnly.evidenceTexts).numbers
        XCTAssertTrue(numbers.contains(84))
        XCTAssertFalse(numbers.contains(12))
        // The journal's searchResult records the same validated answer.
        let record = JournalRecord.result(call: "job:j_3f9a2c7b1d4e5f60", query: "Flights WAW", result: summaryOnly, sealed: [])
        XCTAssertEqual(record["answer"]?.stringValue?.contains("£84"), true)
        XCTAssertEqual(record["answer"]?.stringValue?.contains("return is"), false)

        // Nothing validated left (no hero, no label, no rows): nothing to bridge.
        XCTAssertNil(HandsResultBridge.quickResult(Self.result(hero: "", label: "", rows: [], summary: "All done.")))
        // A row without a label still gives its value.
        XCTAssertEqual(HandsResultBridge.quickResult(Self.result(rows: [HandsResultRow(label: "", value: "£91")]))?.answer,
                       "£84 · Ryanair · Mon 2 Nov 07:10 STN · £91")
    }

    func testUnsureHasNoFactAndSourcesAreHttps() throws {
        let sources = [HandsSource(name: "Google Flights", url: URL(string: "https://www.google.com/travel/flights")!),
                       HandsSource(name: "Old fares", url: URL(string: "http://fares.example.com/warsaw")!),
                       HandsSource(name: "", url: URL(string: "https://www.skyscanner.net/transport/flights")!)]
        let unsure = try XCTUnwrap(HandsResultBridge.quickResult(Self.result(sources: sources, confidence: .unsure)))
        XCTAssertTrue(unsure.unsure)
        XCTAssertNil(unsure.fact)
        XCTAssertNil(unsure.visual)
        XCTAssertNil(QuickMessage.heroLine(unsure))
        XCTAssertNil(QuickAnswerCard.build(for: unsure, context: CardValidationContext()), "no confident-looking quick card")
        XCTAssertTrue(RecentLookup.summary(unsure).unsure)
        XCTAssertEqual(unsure.answer, "£84 · Ryanair · Mon 2 Nov 07:10 STN · easyJet 9:40 LGW · £91")

        // Sources: https only, ids m1, m2 …, a name or the registrable domain, never a feed.
        XCTAssertEqual(unsure.sources.map(\.id), ["m1", "m2"])
        XCTAssertEqual(unsure.sources.map(\.title), ["Google Flights", "skyscanner.net"])
        XCTAssertEqual(unsure.sources.map(\.url), ["https://www.google.com/travel/flights",
                                                   "https://www.skyscanner.net/transport/flights"])
        XCTAssertTrue(unsure.sources.allSatisfy { $0.feed == nil && ($0.url ?? "").hasPrefix("https://") })
        let checked = try XCTUnwrap(HandsResultBridge.quickResult(Self.result(sources: sources)))
        XCTAssertFalse(checked.unsure)
        XCTAssertEqual(checked.visual?.sourceIds, ["m1", "m2"])
        XCTAssertNotNil(checked.fact)
        // An estimate is not unsure (the card says "estimate").
        XCTAssertFalse(try XCTUnwrap(HandsResultBridge.quickResult(Self.result(confidence: .estimate))).unsure)
    }
}

// MARK: - Machine fixes (crash hunt, 26 Oct): a private result is kept as its label only

extension HandsResultBridgeTests {
    /// The crash hunt's text-logic-5: a private result (its own flag, or a sealed span in a lens field:
    /// HandsDeliveryPolicy.isPrivate) is kept beyond its own lens card as the job's label only, as its History card keeps
    /// it (design §9 case 18): no hero, label line, row, fact, visual or source reaches taskResults and RECENT
    /// CONVERSATION's "Found:" line, the archive or the card evidence. Any other result is kept whole, as before.
    func testAPrivateResultIsKeptAsItsLabelOnly() throws {
        let bank = HandsSource(name: "Example Bank", url: URL(string: "https://bank.example.com/statements")!)
        var rent = Self.result(hero: "£1,240", label: "Due 1 Nov to Mr Kowalski",
                               rows: [HandsResultRow(label: "Landlord", value: "Kowalski")], summary: "Synthetic summary.",
                               sources: [bank])
        rent.isPrivate = true
        let kept = try XCTUnwrap(HandsResultBridge.kept(rent, jobLabel: "Rent due", elapsedMs: 900))
        XCTAssertEqual(kept.answer, "Rent due (private result)")
        XCTAssertEqual(kept.facts, [])
        XCTAssertNil(kept.fact)
        XCTAssertNil(kept.visual)
        XCTAssertEqual(kept.sources, [])
        XCTAssertFalse(kept.unsure)
        XCTAssertEqual(kept.provider, HandsResultBridge.provider)
        XCTAssertEqual(kept.elapsedMs, 900)
        XCTAssertEqual(RecentLookup.summary(kept).text, "Rent due (private result)", "the archive's Found: line")
        let everything = ([kept.answer] + kept.facts + kept.evidenceTexts + kept.sources.map(\.title)).joined(separator: " ")
        for word in ["1,240", "Kowalski", "Landlord", "Example Bank", "1 Nov"] {
            XCTAssertFalse(everything.contains(word), "\(word) kept")
        }
        // A sealed span makes a result private with its flag off (a door code); an unusable label reads "Machine job".
        let code = Self.result(hero: "Booked", label: "Viewing on Saturday", rows: [HandsResultRow(label: "Door code", value: "4471")])
        XCTAssertTrue(HandsDeliveryPolicy.isPrivate(code))
        XCTAssertEqual(HandsResultBridge.kept(code, jobLabel: "")?.answer, "Machine job (private result)")
        XCTAssertFalse(RecentLookup.summary(try XCTUnwrap(HandsResultBridge.kept(code, jobLabel: "Viewing"))).text.contains("4471"))
        // Any other result: the quick-result form, whole.
        let fares = try Self.flights()
        XCTAssertFalse(HandsDeliveryPolicy.isPrivate(fares))
        XCTAssertEqual(HandsResultBridge.kept(fares, jobLabel: "Flights WAW", elapsedMs: 32_600),
                       HandsResultBridge.quickResult(fares, elapsedMs: 32_600))
    }
}
