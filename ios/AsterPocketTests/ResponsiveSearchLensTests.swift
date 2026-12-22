// Responsive round 2, search-lens (the review of his 27 Oct session, S1031): the lens cards a lookup's answer goes up as,
// pure (CardValidator, CompareRowValue, QuickGroupCard). Synthetic text only; no words from any log. The router's side
// runs in ResponsiveSearchLensHostTests. Nothing here is hardware-verified.

import XCTest

final class ResponsiveSearchLensTests: XCTestCase {
    private let context = CardValidationContext()
    private let sources = [QuickSource(id: "s1", title: "Menu", url: "https://example.com/menu", feed: nil)]

    private func validation(_ args: ShowCardArgs) -> CardValidation {
        CardValidator.validateDetailed(args, context: context, evidence: nil, reply: nil)
    }

    private func result(_ answer: String, facts: [String], fact: QuickFact? = nil, unsure: Bool = false) -> QuickSearchResult {
        var r = QuickSearchResult(answer: answer, facts: facts, unsure: unsure, sources: sources, live: false, searched: true,
                                  model: "stub", serviceTier: nil, elapsedMs: 900)
        r.fact = fact
        return r
    }

    // MARK: Finding 3: a compare card keeps its values

    /// S1031 13:28:56: the model's compare card had two values of about 20 characters; both rows were dropped (no cut
    /// keeps every number) and the card fell back to an answer card whose lines went too: a heading and sources, none of
    /// the values. Now each value is shortened at a word or number boundary and both rows stay, every number whole.
    func testTwoTwentyCharacterValuesAreShortenedAndBothRowsStay() throws {
        let pret = "£3.95 for small ones", costa = "About £3.40 to £3.80"
        XCTAssertEqual([pret, costa].map(LensText.visibleLength), [20, 20], "setup: two 20-character values")
        let v = validation(ShowCardArgs(kind: "compare", title: "Flat white", rows: [CompareRow(label: "Pret", value: pret),
                                                                                    CompareRow(label: "Costa", value: costa)]))
        guard case .valid(let card) = v.outcome else { return XCTFail("refused: \(String(describing: v.refusal))") }
        XCTAssertEqual(card.kind, .compare, "still a compare card")
        guard case .compare(_, let rows, _, _) = card.content else { return XCTFail("\(card.content)") }
        XCTAssertEqual(rows, [CompareRow(label: "Pret", value: "£3.95…"), CompareRow(label: "Costa", value: "£3.40-£3.80")])
        for r in rows {
            XCTAssertLessThanOrEqual(LensText.visibleLength(r.value), LensBudget.rowValue, r.value)
            XCTAssertLessThanOrEqual(LensText.visibleLength(r.label) + LensText.visibleLength(r.value), LensBudget.rowTotal)
        }
        XCTAssertFalse(card.trimmed.contains("rows[0]") || card.trimmed.contains("rows[1]"), "no row dropped: \(card.trimmed)")
        XCTAssertTrue(card.trimmed.contains("rows[0].value") && card.trimmed.contains("rows[1].value"), "\(card.trimmed)")
    }

    /// The shortening, case by case, through the validator (each value beside a row that fits): the value as it is when
    /// it fits; ranges, hedges and unit words written short; the value side of "label · value"; whole words with every
    /// number; whole words through the first number. A word or a number is never cut; when nothing fits, the row goes
    /// and the comparison, left with one row, is refused.
    func testARowValueIsShortenedAtAWordOrNumberBoundary() {
        let cases: [(String, String?)] = [
            ("£3.95", "£3.95"),
            ("£4.20 to £4.60", "£4.20-£4.60"),
            ("between 31 and 35 degrees", "31-35°"),
            ("about £4 a cup", "≈£4 a cup"),
            ("From £3.95 a cup", "From £3.95…"),
            ("£3.95 for small ones", "£3.95…"),
            ("£3.40 small, £3.95 large", "£3.40…"),
            ("£1,299 to £1,499", "£1,299…"),
            ("Flat white · £3.95", "£3.95"),
            ("Pret: £3.95 regular size", "£3.95…"),
            ("£1,299.99-£1,499.99", nil),
            // Fix-up (the skeptic, finding 3): a first part that is itself a value is never dropped for the second one
            // without a mark (a different number for the comparison): only a label with no number goes.
            ("Small £3.40 · Large £3.95", "Small £3.40…"),
            ("4.5 · 2,345 reviews", "4.5 · 2,345…"),
            ("Mon: 9-5, Sat: 10-4", "Mon: 9-5…"),
            // Fix-up (the skeptic, finding 3): label words before the number with no separator go, marked "…" in front
            // (the card does not show them); a bound before the number ("from", "up to") never goes: the row does.
            ("Flat white £3.95", "…£3.95"),
            ("Return £124.50 off-peak", "…£124.50…"),
            ("Prices from £3.95 a cup", nil),
            ("Save up to £3.95", nil),
        ]
        for (raw, want) in cases {
            let v = validation(ShowCardArgs(kind: "compare", title: "Prices", rows: [CompareRow(label: "Here", value: raw),
                                                                                  CompareRow(label: "There", value: "£2.10")]))
            guard let want else {
                XCTAssertEqual(v.refusal, .compareRows, "\(raw): no boundary fits, so the comparison is refused")
                continue
            }
            guard case .valid(let card) = v.outcome, case .compare(_, let rows, _, _) = card.content else {
                XCTFail("\(raw): not a compare card (\(String(describing: v.refusal)))")
                continue
            }
            XCTAssertEqual(rows.first?.value, want, raw)
            XCTAssertEqual(rows.count, 2, raw)
            let got = rows.first?.value ?? ""
            XCTAssertLessThanOrEqual(LensText.visibleLength(got), LensBudget.rowValue, raw)
            // Every number shown is a whole number of the value (never cut mid-number).
            let shown = CardFallback.numericTokens(in: got).map { NumberFirst.digits($0.text) }
            let all = Set(CardFallback.numericTokens(in: raw).map { NumberFirst.digits($0.text) })
            XCTAssertTrue(shown.allSatisfy(all.contains), "\(raw) -> \(got)")
        }
    }

    /// A comparison left with fewer than 2 rows (no boundary fits its values) is refused with a note giving the limits, so
    /// the model says the values (or sends shorter ones) instead of the lens showing a card with none. Before, it went up
    /// as an answer card whose value lines were cut away.
    func testACompareCardLeftWithFewerThanTwoRowsIsRefusedWithItsLimits() {
        let v = validation(ShowCardArgs(kind: "compare", title: "Laptops", rows: [
            CompareRow(label: "Model A", value: "£1,299.99-£1,499.99"), CompareRow(label: "Model B", value: "£1,099.99-£1,199.99")]))
        XCTAssertEqual(v.outcome, .notSent(.invalid))
        XCTAssertEqual(v.refusal, .compareRows)
        let note = CardRefusal.compareRows.note ?? ""
        XCTAssertTrue(note.hasPrefix("Not shown:"), note)
        XCTAssertTrue(note.contains("10 characters") && note.contains("12"), "the limits: \(note)")
        XCTAssertTrue(note.contains("2 or 3 rows"), note)
    }

    /// The boundary (a pin of the downgrade the round keeps): one row sent is an answer card with its "label · value"
    /// line; when that line cannot be shown either, it is refused like a comparison with no values.
    func testOneRowIsAnAnswerCardWithItsValueOrRefused() throws {
        let one = validation(ShowCardArgs(kind: "compare", title: "Trains", rows: [CompareRow(label: "09:10", value: "£24")]))
        guard case .valid(let card) = one.outcome, case .answer(_, let lines, _) = card.content else { return XCTFail() }
        XCTAssertEqual(lines, ["09:10 · £24"])
        let none = validation(ShowCardArgs(kind: "compare", title: "Trains", rows: [
            CompareRow(label: "Next fast train", value: "£124.50 return, 2h05 via York")]))
        XCTAssertEqual(none.refusal, .compareRows, "no value would show")
    }

    /// The phone's compare card for a comparison is built from each option's hero fact, as one result's card is: the
    /// visual's hero, else the fact's value, else the first fact, shortened like a model's row. S1031's comparison results
    /// carried only facts (no fact, no visual), so the phone built no card and the model's own lost its values.
    func testAComparisonOfResultsWithFactsOnlyGetsThePhonesCompareCard() {
        let pret = result("A Pret flat white is £3.95.", facts: ["Flat white · £3.95", "Open until 7 pm"])
        let costa = result("A Costa flat white is £3.40 for small ones.", facts: ["£3.40 for small ones"])
        let built = QuickGroupCard.build([QuickGroupCard.Member(label: "Pret", result: pret),
                                          QuickGroupCard.Member(label: "Costa", result: costa)], sources: sources)
        XCTAssertEqual(built?.visual, .comparison)
        guard case .compare(_, let rows, _, _)? = built?.content else { return XCTFail("no card") }
        XCTAssertEqual(rows, [CompareRow(label: "Pret", value: "£3.95"), CompareRow(label: "Costa", value: "£3.40…")])
        XCTAssertEqual(built?.text, "Pret · £3.95 · Costa · £3.40…")
        // An unsure option still has no row (never a confident-looking value), so one row is no card (a pin).
        let unsure = result("Costa prices vary.", facts: ["£3.40 for small ones"], unsure: true)
        XCTAssertNil(QuickGroupCard.build([QuickGroupCard.Member(label: "Pret", result: pret),
                                           QuickGroupCard.Member(label: "Costa", result: unsure)], sources: sources))
    }

    /// Fix-up (the skeptic, finding 3): two ratings whose first facts read "rating · reviews" (19 and 17 characters, within
    /// the server's 20-character facts[0]): the phone's compare card shows each rating, never only its review count. Before,
    /// the value side of any separator holding a number was taken, so the rows read "2,345…" and "812 reviews".
    func testThePhonesCompareCardShowsTheRatingsNotTheReviewCounts() {
        let lumen = result("Cafe Lumen is rated 4.5 from 2,345 reviews.", facts: ["4.5 · 2,345 reviews"])
        let bean = result("Bean Street is rated 4.7 from 812 reviews.", facts: ["4.7 · 812 reviews"])
        let built = QuickGroupCard.build([QuickGroupCard.Member(label: "Lumen", result: lumen),
                                          QuickGroupCard.Member(label: "Bean St", result: bean)], sources: sources)
        guard case .compare(_, let rows, _, _)? = built?.content else { return XCTFail("no card: \(String(describing: built))") }
        XCTAssertEqual(rows, [CompareRow(label: "Lumen", value: "4.5 · 2,345…"), CompareRow(label: "Bean St", value: "4.7 · 812…")])
    }

    /// Fix-up (the skeptic, finding 3): a value whose number comes after its label words, with no separator ("Flat white
    /// £3.95", 16 characters, within the server's 20-character facts[0]) keeps its row on the model's compare card and on
    /// the phone's: the words before the number go, unmarked when the card already shows them (its title, the row's own
    /// label: nothing is lost), else marked "…" in front. Before, both rows were dropped and the comparison was refused (the
    /// phone built no card), so the lens showed none of the values: S1031's symptom, for this shape.
    func testAValueWithItsLabelWordsBeforeItsNumberKeepsItsRow() throws {
        func rows(_ title: String, _ input: [CompareRow]) -> [CompareRow]? {
            let v = validation(ShowCardArgs(kind: "compare", title: title, rows: input))
            guard case .valid(let card) = v.outcome, case .compare(_, let r, _, _) = card.content else { return nil }
            return r
        }
        XCTAssertEqual(rows("Prices", [CompareRow(label: "Pret", value: "Flat white £3.95"),
                                       CompareRow(label: "Costa", value: "Flat white £3.40")]),
                       [CompareRow(label: "Pret", value: "…£3.95"), CompareRow(label: "Costa", value: "…£3.40")])
        XCTAssertEqual(rows("Flat white", [CompareRow(label: "Pret", value: "Flat white £3.95"),
                                           CompareRow(label: "Costa", value: "Flat white £3.40")]),
                       [CompareRow(label: "Pret", value: "£3.95"), CompareRow(label: "Costa", value: "£3.40")],
                       "the title shows those words: nothing is lost")
        XCTAssertEqual(rows("Trains to York", [CompareRow(label: "Fast", value: "Return £124.50 off-peak"),
                                               CompareRow(label: "Slow", value: "Return £98.20 advance")]),
                       [CompareRow(label: "Fast", value: "…£124.50…"), CompareRow(label: "Slow", value: "…£98.20…")])
        XCTAssertEqual(rows("Saturday", [CompareRow(label: "Brighton", value: "Brighton 3–0 Arsenal"),
                                         CompareRow(label: "Spurs", value: "2–1")]),
                       [CompareRow(label: "Brighton", value: "3–0 Arsenal"), CompareRow(label: "Spurs", value: "2–1")],
                       "the row's own label shows that word")
        // The phone's compare card, from each option's first fact (its card has no title).
        let pret = result("A Pret flat white is £3.95.", facts: ["Flat white £3.95"])
        let costa = result("A Costa flat white is £3.40.", facts: ["Flat white £3.40"])
        let built = QuickGroupCard.build([QuickGroupCard.Member(label: "Pret", result: pret),
                                          QuickGroupCard.Member(label: "Costa", result: costa)], sources: sources)
        guard case .compare(_, let phone, _, _)? = built?.content else { return XCTFail("no card: \(String(describing: built))") }
        XCTAssertEqual(phone, [CompareRow(label: "Pret", value: "…£3.95"), CompareRow(label: "Costa", value: "…£3.40")])
    }

    // MARK: Finding 5: a result with no card of its own gets the phone's, or the model is asked for words first

    private func fallback(_ q: QuickSearchResult, reply: String = "", taskLabel: String? = nil) -> CardFallback.Outcome {
        CardFallback.decide(CardFallback.Input(replyText: reply, responseHadShowCard: false, appCardSentForResponse: false,
                                               quick: q, evidence: q.evidenceTexts, addressed: true, lensAcceptsCards: true,
                                               taskLabel: taskLabel))
    }

    /// A sure result with no fact and no facts, its price only in its answer (S1031 13:20:30): the phone's own fallback card
    /// is a fact card from the answer's number, labelled by its sentence, with its source. Before, the fallback read only
    /// the fact and the facts ("no_number"), so the model was asked for a card and answered with a card-only reply.
    func testAnAnswerWithItsNumberOnlyInItsTextGetsTheFallbackFactCard() throws {
        let q = result("A Pret flat white is £3.95.", facts: [])
        guard case .card(let args, let source) = fallback(q) else { return XCTFail("\(fallback(q))") }
        XCTAssertEqual(args.kind, "fact")
        XCTAssertEqual(args.title, "£3.95")
        XCTAssertEqual(args.label, "Pret flat white")
        XCTAssertEqual(args.sourceIds, ["s1"])
        XCTAssertEqual(source, .quickResult)
        // It passes the validator against the result's own text, as the router sends it.
        guard case .valid(let card) = CardValidator.validate(args, context: context, evidence: CardEvidence(texts: q.evidenceTexts)),
              case .fact(let value, let label, _, _) = card.content else { return XCTFail("refused") }
        XCTAssertEqual([value, label], ["£3.95", "Pret flat white"])
        // A longer answer: the label comes from the value's own sentence only. Fix-up (the skeptic, finding 5): and from one
        // side of the value (the words before it), so "in London" is no longer joined on after it (it was "Pret flat
        // white in London"; the same join made "Next train leaves at from…").
        let two = result("Prices vary by shop. A Pret flat white is £3.95 in London.", facts: [])
        guard case .card(let a2, _) = fallback(two) else { return XCTFail("\(fallback(two))") }
        XCTAssertEqual(a2.title, "£3.95")
        XCTAssertEqual(a2.label, "Pret flat white")
    }

    /// Fix-up (the skeptic, finding 5): the fallback card's label is the words on ONE side of the answer's number, in their
    /// order, never words from both sides run together across the gap where the number was ("Flat white at Costa for a…",
    /// "Next train leaves at from…"): the words before it (an article, "is", "costs" or a preposition at either end
    /// dropped, from the start of its clause), else the words after it (a leading number), else the task's own label,
    /// else no card of the phone's (the model's line asks for words first).
    func testTheFallbackLabelIsTheWordsOnOneSideOfTheNumber() {
        let cases: [(answer: String, title: String, label: String)] = [
            ("A flat white at Costa is £3.40 for a small.", "£3.40", "Flat white at Costa"),
            ("The next train leaves at 07:40 from platform B.", "07:40", "Next train leaves"),
            ("Entry to the gallery costs £18 on weekdays.", "£18", "Entry to the gallery"),
            ("Prices vary, but a Pret flat white is £3.95.", "£3.95", "Pret flat white"),
            ("Pret flat white: £3.95.", "£3.95", "Pret flat white"),
            ("£3.95 for a regular Pret flat white.", "£3.95", "Regular Pret flat white"),
        ]
        for c in cases {
            guard case .card(let args, _) = fallback(result(c.answer, facts: []), taskLabel: "Pret prices") else {
                XCTFail("\(c.answer): \(fallback(result(c.answer, facts: [])))")
                continue
            }
            XCTAssertEqual(args.title, c.title, c.answer)
            XCTAssertEqual(args.label, c.label, c.answer)
            // Words of the answer, in their order, side by side.
            let plain = c.answer.lowercased().replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: "")
            XCTAssertTrue(plain.contains((args.label ?? "").lowercased()), "\(c.answer) -> \(args.label ?? "")")
        }
        // No side makes a label: the task's own label, else no card.
        let bare = result("It's £3.95.", facts: [])
        guard case .card(let a, _) = fallback(bare, taskLabel: "Pret prices") else { return XCTFail("\(fallback(bare))") }
        XCTAssertEqual([a.title, a.label], ["£3.95", "Pret prices"])
        XCTAssertEqual(fallback(bare), .none(reason: "no_number"), "no label: no card of the phone's")
        XCTAssertEqual(fallback(bare, taskLabel: "Pret"), .none(reason: "no_number"), "a one-word label is not a label")
    }

    /// The answer's number follows the spoken rules (NumberFirst) and one more: after speech it must be what Aster said; a
    /// bound ("from £3.50"), a question, a bare whole number (a house number, a count) or no number is no card of the
    /// phone's; two or three values are left to the model's own card (its line asks for its words first).
    func testTheAnswersOwnNumberFollowsTheNumberFirstRules() {
        let q = result("A Pret flat white is £3.95.", facts: [])
        XCTAssertEqual(fallback(q, reply: "It's about four pounds."), .none(reason: "no_number"), "after speech: what was said")
        if case .card = fallback(q, reply: "It's three ninety-five, so £3.95.") {} else { XCTFail("said: a card") }
        for answer in ["A flat white costs from £3.50 depending on size.", "Is it £3.95?", "Yes, it is open on Sundays.",
                       "The cafe is at 12 High Street.", "Pret is £3.95 and Costa is £3.40.",
                       "A Pret flat white is £3.95. A Costa one is £3.40."] {
            XCTAssertEqual(fallback(result(answer, facts: [])), .none(reason: "no_number"), answer)
        }
        if case .card(let args, _) = fallback(result("The next train leaves at 07:40 from platform B.", facts: [])) {
            XCTAssertEqual(args.title, "07:40", "a time is a value")
        } else {
            XCTFail("a time")
        }
    }

    /// With no card of its own, the result's line asks the model to say the answer first and to put a number on a card in
    /// the same response, after its words. Before, it asked only for the card; on S1031 the model answered with the card
    /// alone, and its spoken answer needed a second create (4.6 s from the result to the first audio).
    func testTheNoCardLineAsksForTheWordsFirstAndTheCardInTheSameResponse() {
        let line = CardFallback.noCardLine
        XCTAssertTrue(line.hasPrefix("No card is on the lens."), line)
        XCTAssertTrue(line.contains("Say the answer first"), line)
        XCTAssertTrue(line.contains("show_card kind fact") && line.contains("in the same response"), line)
        XCTAssertTrue(line.contains("exactly as in this result and its source_ids"), "the value rule stays: \(line)")
        let sure = QuickMessage.result(callId: "c1", query: "Pret flat white price",
                                       result: result("A flat white costs from £3.50.", facts: []),
                                       cardText: nil, movedOn: false, noCardHint: true)
        XCTAssertTrue(sure.contains("No card is on the lens for it.\n" + line + "\n"), sure)
    }
}
