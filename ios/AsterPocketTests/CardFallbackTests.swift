// STABILITY_SPEC §5.2-§5.3 and §9 "CardFallbackTests" (Build A A2, package L). The fallback never
// invents, rounds or reformats a value; its card still goes through CardValidator.

import XCTest

final class CardFallbackTests: XCTestCase {
    private func input(reply: String, quick: QuickSearchResult? = nil, showCard: Bool = false, appCard: Bool = false,
                       addressed: Bool = true, lens: Bool = true) -> CardFallback.Input {
        // Patch M4: the spoken-number path (S8) runs only behind `flagSpokenCards` (default off, M4NoSpeechTests);
        // these tests exercise that path as it behaves when the flag is on.
        CardFallback.Input(replyText: reply, responseHadShowCard: showCard, appCardSentForResponse: appCard, quick: quick,
                           evidence: quick?.evidenceTexts ?? [], addressed: addressed, lensAcceptsCards: lens,
                           spokenNumbers: true)
    }

    private func quick(answer: String = "A flat white at Pret costs £3.95.", facts: [String] = ["£3.95 flat white at Pret"],
                       fact: QuickFact? = QuickFact(value: "£3.95", label: "Flat white · Pret"), unsure: Bool = false,
                       research: Bool = false) -> QuickSearchResult {
        var q = QuickSearchResult(answer: answer, facts: facts, unsure: unsure,
                                  sources: [QuickSource(id: "s1", title: "Pret menu", url: "https://pret.co.uk", feed: nil)],
                                  live: false, searched: true, model: "m", serviceTier: nil, elapsedMs: 900)
        q.fact = fact
        q.viaResearchFallback = research
        return q
    }

    private func card(_ o: CardFallback.Outcome) -> (ShowCardArgs, CardFallback.Source)? {
        if case .card(let a, let s) = o { return (a, s) }
        return nil
    }

    // MARK: Quick path

    func testQuickFactValueMustAppearInReplyAndEvidence() {
        let q = quick()
        let ok = card(CardFallback.decide(input(reply: "It's £3.95 at Pret.", quick: q)))
        XCTAssertEqual(ok?.0.title, "£3.95")
        XCTAssertEqual(ok?.0.label, "Flat white · Pret")
        XCTAssertEqual(ok?.0.sourceIds, ["s1"])
        XCTAssertEqual(ok?.1, .quickResult)
        // Aster said another number: the result's value is not what was spoken.
        XCTAssertEqual(CardFallback.decide(input(reply: "It's about four pounds.", quick: q)), .none(reason: "no_number"))
    }

    func testQuickPathBeforeSpeechNeedsOnlyEvidence() {
        let out = card(CardFallback.decide(input(reply: "", quick: quick())))
        XCTAssertEqual(out?.0.title, "£3.95")
    }

    func testQuickFactsTokenWithLabelFromFact() {
        let q = quick(answer: "Trains leave at 07:40.", facts: ["Next fast train to Leeds 07:40"], fact: nil)
        let out = card(CardFallback.decide(input(reply: "The next one is at 07:40.", quick: q)))
        XCTAssertEqual(out?.0.title, "07:40")
        XCTAssertEqual(out?.0.label, "Next fast train to Leeds")
    }

    /// Patch M2 V9: an unsure result with a number gets a card marked as a guide; one without stays none.
    func testQuickUnsureIsAGuideCard() {
        let out = card(CardFallback.decide(input(reply: "£3.95", quick: quick(unsure: true))))
        XCTAssertEqual(out?.0.title, "≈£3.95")
        XCTAssertEqual(out?.0.label, "Flat white · Pret · guide")
        XCTAssertEqual(CardFallback.decide(input(reply: "", quick: quick(answer: "Prices vary.", facts: [], fact: nil, unsure: true))),
                       .none(reason: "unsure"))
    }

    func testResearchFallbackNoCard() {
        XCTAssertEqual(CardFallback.decide(input(reply: "£3.95", quick: quick(research: true))), .none(reason: "research_fallback"))
    }

    // MARK: Spoken path

    func testSpokenSingleNumberBuildsFact() {
        let out = card(CardFallback.decide(input(reply: "A flat white at Pret is £3.95.")))
        XCTAssertEqual(out?.0.kind, "fact")
        XCTAssertEqual(out?.0.title, "£3.95")
        XCTAssertEqual(out?.0.label, "Flat white at Pret")
        XCTAssertNil(out?.0.sourceIds)
        XCTAssertEqual(out?.1, .spokenNumber)
    }

    func testTwoNumbersAmbiguousNoCard() {
        XCTAssertEqual(CardFallback.decide(input(reply: "It's £3.95 here and £4.10 at the station.")), .none(reason: "ambiguous"))
    }

    func testYearAloneNotANumber() {
        XCTAssertEqual(CardFallback.decide(input(reply: "Canberra became the capital in 1913.")), .none(reason: "no_number"))
        let out = card(CardFallback.decide(input(reply: "In 2024 the fare is £3.95 off peak.")))
        XCTAssertEqual(out?.0.title, "£3.95", "a year next to a value does not make it ambiguous")
    }

    func testQuestionReplyNoCard() {
        XCTAssertEqual(CardFallback.decide(input(reply: "The 3 o'clock one?")), .none(reason: "question"))
    }

    /// Patch M2 V8: an approximation is a "≈" value; a bound ("up to", "over") is still no card.
    func testHedgedNumberIsATildeAndABoundIsNoCard() {
        XCTAssertEqual(card(CardFallback.decide(input(reply: "It takes about 20 min on foot.")))?.0.title, "≈20 min")
        XCTAssertEqual(card(CardFallback.decide(input(reply: "Roughly 14°C in London today.")))?.0.title, "≈14°C")
        XCTAssertEqual(CardFallback.decide(input(reply: "It takes up to 20 min on foot.")), .none(reason: "hedged"))
        XCTAssertEqual(CardFallback.decide(input(reply: "It's over 90,000 seats.")), .none(reason: "hedged"))
    }

    func testNegatedNumberNoCard() {
        XCTAssertEqual(CardFallback.decide(input(reply: "I couldn't find today's price; it was £3 last year.")),
                       .none(reason: "negated"))
    }

    func testNoCardWhenModelCalledShowCard() {
        XCTAssertEqual(CardFallback.decide(input(reply: "£3.95", showCard: true)), .none(reason: "model_card"))
    }

    func testNoCardWhenAppCardAlreadySent() {
        XCTAssertEqual(CardFallback.decide(input(reply: "£3.95", appCard: true)), .none(reason: "app_card"))
    }

    func testNotAddressedOrLensOffNoCard() {
        XCTAssertEqual(CardFallback.decide(input(reply: "It's £3.95 at Pret.", addressed: false)), .none(reason: "not_addressed"))
        XCTAssertEqual(CardFallback.decide(input(reply: "It's £3.95 at Pret.", lens: false)), .none(reason: "lens"))
    }

    func testValueVerbatimNeverReformatted() {
        let out = card(CardFallback.decide(input(reply: "The bus fare is 3.50 today.")))
        XCTAssertEqual(out?.0.title, "3.50", "never 3.5")
        let units = card(CardFallback.decide(input(reply: "The walk to the station is 12 min.")))
        XCTAssertEqual(units?.0.title, "12 min")
    }

    func testNoLabelWhenNothingLeft() {
        XCTAssertEqual(CardFallback.decide(input(reply: "£3.95.")), .none(reason: "no_label"))
    }

    func testFallbackGoesThroughValidator() {
        // A value over 12 characters never becomes a card (Patch M2 V8: refused before the validator, never cut);
        // the validator would refuse it too.
        XCTAssertEqual(CardFallback.decide(input(reply: "The jackpot this week is £123,456,789.00 total.")), .none(reason: "too_long"))
        let evidence = CardEvidence(texts: ["The jackpot this week is £123,456,789.00 total."])
        XCTAssertEqual(CardValidator.validate(ShowCardArgs(kind: "fact", title: "£123,456,789.00", label: "Jackpot this week"),
                                              context: CardValidationContext(), evidence: evidence), .notSent(.invalid))
        // A good one passes with the transcript as its evidence (the spoken path).
        let good = card(CardFallback.decide(input(reply: "A flat white at Pret is £3.95.")))!
        guard case .valid(let v) = CardValidator.validate(good.0, context: CardValidationContext(),
                                                          evidence: CardEvidence(texts: ["A flat white at Pret is £3.95."]))
        else { return XCTFail("valid fallback card refused") }
        if case .fact(let value, _, _, _) = v.content { XCTAssertEqual(value, "£3.95") } else { XCTFail() }
    }

    func testCardMissingLoggedWhenNumericReplyHasNoCard() {
        // The caller (C) logs `card_missing` when a reply has a numeric token and no card reached the
        // lens: the token scan it uses is this one.
        XCTAssertFalse(CardFallback.numericTokens(in: "It was £3 last year").isEmpty)
        XCTAssertTrue(CardFallback.numericTokens(in: "Canberra").isEmpty)
        XCTAssertTrue(CardFallback.numericTokens(in: "in 1913").allSatisfy(\.isYearAlone))
    }

    func testInjectedNoCardLineWhenQuickCardNil() {
        XCTAssertTrue(CardFallback.noCardLine.hasPrefix("No card is on the lens."))
        XCTAssertTrue(CardFallback.noCardLine.contains("show_card kind fact"))
    }

    func testTokenEndsOnADigit() {
        let t = CardFallback.numericTokens(in: "It's £3.95.")
        XCTAssertEqual(t.map(\.text), ["£3.95"])
        XCTAssertEqual(CardFallback.numericTokens(in: "5 minutes").map(\.text), ["5"], "a unit is a whole word")
        XCTAssertEqual(CardFallback.numericTokens(in: "14°C").map(\.text), ["14°C"])
    }

    // MARK: Patch M1 spoken answer card (the lens shows what Aster says)

    private func answer(_ reply: String) -> (hero: String, lines: [String])? {
        guard case .answer(let hero, let lines, let prov)? = SpokenAnswerCard.build(reply: reply) else { return nil }
        XCTAssertNil(prov)
        return (hero, lines)
    }

    /// Every word on the card is a word of the reply (nothing invented, nothing reworded).
    private func assertOnlyReplyWords(_ reply: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let card = answer(reply) else { return XCTFail("no card", file: file, line: line) }
        let norm: (String) -> [String] = { text in
            text.lowercased().replacingOccurrences(of: LensText.ellipsis, with: " ")
                .split(whereSeparator: { $0.isWhitespace }).map { w in
                    String(w).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?—–\"'"))
                }.filter { !$0.isEmpty }
        }
        let source = Set(norm(reply))
        for w in norm(([card.hero] + card.lines).joined(separator: " ")) {
            XCTAssertTrue(source.contains(w), "invented word: \(w)", file: file, line: line)
        }
    }

    func testSpokenCardHeroIsTheFirstClauseAndDetailsFollow() throws {
        let reply = "Sure! The Shard is 310 metres tall, making it the tallest building in the UK. It opened in 2012 "
            + "and was designed by Renzo Piano. Want me to show you a picture?"
        let c = try XCTUnwrap(answer(reply))
        XCTAssertEqual(c.hero, "The Shard is 310 metres tall")
        XCTAssertEqual(c.lines, ["making it the tallest building in the UK", "It opened in 2012 and was designed by Renzo Piano"])
        assertOnlyReplyWords(reply)
    }

    func testSpokenCardShortSentenceIsTheWholeHero() throws {
        let c = try XCTUnwrap(answer("A flat white is £3.95 at Pret. Costa is £3.60."))
        XCTAssertEqual(c.hero, "A flat white is £3.95 at Pret", "a decimal point never splits a sentence")
        XCTAssertEqual(c.lines, ["Costa is £3.60"])
    }

    func testSpokenCardFillerAndTooShort() {
        XCTAssertNil(SpokenAnswerCard.build(reply: "Okay."))
        XCTAssertNil(SpokenAnswerCard.build(reply: "Got it, thanks."))
        XCTAssertNil(SpokenAnswerCard.build(reply: "   "))
        XCTAssertEqual(answer("Okay. It's raining in Camden right now.")?.hero, "It's raining in Camden right now")
        XCTAssertEqual(answer("So far it's dry in Camden.")?.hero, "So far it's dry in Camden", "a marker needs punctuation")
        XCTAssertEqual(answer("Right now it's 14 degrees.")?.hero, "Right now it's 14 degrees")
    }

    func testSpokenCardKeepsAQuestionThatIsTheReply() {
        XCTAssertEqual(answer("Which Pret do you mean?")?.hero, "Which Pret do you mean?")
        // A closing offer after an answer goes.
        XCTAssertEqual(answer("The museum opens at ten. Want me to check tickets?")?.lines, [])
    }

    func testSpokenCardCapsDetailsAndMarksTheRest() throws {
        let reply = "Here are your options. Bus 24 leaves in four minutes. The Northern line is part closed today. "
            + "A taxi takes about twenty minutes. Walking takes thirty five minutes. Cycling takes twelve minutes."
        let c = try XCTUnwrap(answer(reply))
        XCTAssertEqual(c.hero, "Here are your options")
        XCTAssertEqual(c.lines.count, SpokenAnswerCard.maxDetails)
        XCTAssertTrue(c.lines.last!.hasSuffix(LensText.ellipsis), "more was said than fits")
        assertOnlyReplyWords(reply)
    }

    func testSpokenCardLongFirstSentenceWithNoClauseIsCutAtAWord() throws {
        let reply = "The quickest way from King's Cross to Camden Town is the Northern line northbound towards Edgware"
        let c = try XCTUnwrap(answer(reply))
        XCTAssertLessThanOrEqual(LensText.visibleLength(c.hero), SpokenAnswerCard.heroLimit)
        XCTAssertTrue(c.hero.hasSuffix(LensText.ellipsis))
        XCTAssertEqual(c.lines.count, 1, "the rest of the sentence is the first detail, never dropped")
        assertOnlyReplyWords(reply)
        for l in c.lines { XCTAssertLessThanOrEqual(LensText.visibleLength(l), SpokenAnswerCard.detailLimit) }
    }

    func testSpokenCardNeverInventsOnLogReplies() {
        for reply in ["Taiwanese breakfast is usually soy milk, fan tuan and dan bing, often from a street stall.",
                      "I couldn't find a picture, but it's a rice roll wrapped around a fried dough stick.",
                      "Yes, it's open until 11 tonight, and the kitchen closes at 10."] {
            assertOnlyReplyWords(reply)
        }
    }

    func testSpokenCardGate() {
        func gate(_ reason: String = "too_long", tool: Bool = false, turnCard: Bool = false, work: Bool = false,
                  once: Bool = false) -> String? {
            SpokenAnswerCard.skipReason(.init(fallbackReason: reason, responseHadTool: tool, cardSentThisTurn: turnCard,
                                              workRunning: work, spokenCardSentThisTurn: once))
        }
        XCTAssertNil(gate())
        XCTAssertNil(gate("no_number"))
        XCTAssertEqual(gate("model_card"), "model_card", "the model's card is the turn's card")
        XCTAssertEqual(gate("app_card"), "app_card")
        XCTAssertEqual(gate("lens"), "lens")
        XCTAssertEqual(gate("not_addressed"), "not_addressed")
        XCTAssertEqual(gate(tool: true), "tool_pending", "a pending tool result brings its own card")
        XCTAssertEqual(gate(work: true), "work_running")
        XCTAssertEqual(gate(once: true), "once_per_turn", "one spoken card per turn: no flicker")
        XCTAssertEqual(gate(turnCard: true), "turn_card", "a card already up for this turn stays")
    }
}
