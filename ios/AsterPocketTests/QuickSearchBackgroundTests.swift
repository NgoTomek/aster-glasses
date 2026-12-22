// Responsive round, bg-search (27 Oct): the words the model hears for a search that finished in the background. Pure (QuickSearchPolicy);
// synthetic answers only. The router's side runs in QuickSearchBackgroundHostTests. Nothing here is hardware-verified.

import XCTest

final class QuickSearchBackgroundTests: XCTestCase {
    private func result(_ answer: String) -> QuickSearchResult {
        QuickSearchResult(answer: answer, facts: [], unsure: false,
                          sources: [QuickSource(id: "s1", title: "Pret menu", url: "https://www.pret.co.uk/menu", feed: nil)],
                          live: false, searched: true, model: "stub", serviceTier: nil, elapsedMs: 900)
    }

    /// Asked before his latest words: said anyway, led in by a few words that name what it answers, the rest of his
    /// request still finished, and a number still put on a card. Asked as his latest request: no lead-in.
    func testAResultAskedBeforeHisLatestWordsIsSaidWithALeadIn() {
        let m = QuickMessage.result(callId: "c1", query: "Pret flat white price", result: result("£3.95 at Pret."),
                                    cardText: nil, movedOn: true, noCardHint: true)
        XCTAssertTrue(m.contains(QuickMessage.spokenSinceLine + "\n" + QuickMessage.continuationLine + "\n"), m)
        XCTAssertTrue(m.contains(CardFallback.noCardLine), "said, so its number still goes on a card")
        XCTAssertFalse(m.contains("do not mention"), m)
        XCTAssertFalse(m.contains("moved on"), "never the old silent instruction")
        for words in ["has said other things since asking", "Say it now anyway", "a few words that name what it answers",
                      "(for example \"On <the topic>:\")"] {
            XCTAssertTrue(QuickMessage.spokenSinceLine.contains(words), words)
        }
        // Fix-up (the skeptic's nit): the example is a placeholder, never a real topic the model could copy word for word.
        XCTAssertFalse(QuickMessage.spokenSinceLine.contains("ticket prices"), QuickMessage.spokenSinceLine)
        let latest = QuickMessage.result(callId: "c1", query: "q", result: result("£3.95."), cardText: nil, movedOn: false)
        XCTAssertFalse(latest.contains(QuickMessage.spokenSinceLine), "his latest request: no lead-in")
        XCTAssertTrue(latest.contains(QuickMessage.continuationLine))
    }

    /// Several results in one reply: only an item asked before his latest words is led in, under its own heading.
    func testACombinedReplyLeadsInOnlyTheItemsAskedBefore() throws {
        let earlier = QuickMessage.CombinedItem(callId: "c1", query: "Pret flat white price", result: result("£3.95."),
                                                label: "quick_result", number: 1, redelivery: false, leadIn: true)
        let latest = QuickMessage.CombinedItem(callId: "c2", query: "weather Leeds", result: result("Dry."),
                                               label: "quick_result", number: 2, redelivery: false)
        let text = QuickMessage.combined([earlier, latest], cardText: nil)
        XCTAssertEqual(text.components(separatedBy: QuickMessage.combinedSpokenSinceLine).count - 1, 1, text)
        let first = try XCTUnwrap(text.range(of: "1) quick_result c1"))
        let lead = try XCTUnwrap(text.range(of: QuickMessage.combinedSpokenSinceLine))
        let second = try XCTUnwrap(text.range(of: "2) quick_result c2"))
        XCTAssertTrue(first.upperBound <= lead.lowerBound && lead.upperBound <= second.lowerBound, text)
        XCTAssertFalse(text.contains("moved on"), text)
        var plain = earlier
        plain.leadIn = false
        XCTAssertFalse(QuickMessage.combined([plain, latest], cardText: nil).contains(QuickMessage.combinedSpokenSinceLine))
    }

    /// A comparison asked before his latest words: one lead-in, in its note; the note without it is today's.
    func testAComparisonIsLedInOnceInItsNote() {
        XCTAssertEqual(QuickGroup.compareNote(count: 2), "[Note from the Aster phone app: these 2 quick results answer one "
                       + "question together. Compare them in one short reply; a compare card fits when there are 2-3 values.]")
        let led = QuickGroup.compareNote(count: 2, spokenSince: true)
        XCTAssertTrue(led.hasPrefix(String(QuickGroup.compareNote(count: 2).dropLast())), led)
        XCTAssertTrue(led.hasSuffix("(for example \"On <the topic>:\").]"), led)
        XCTAssertTrue(led.contains("a few words that name what they answer"), led)
    }

    // MARK: A comparison is said together, or a few seconds after its first answer at most

    /// The other options get `togetherHold` after the first answer, never past the lead's deadline; with no answer in yet
    /// (or a failure only) it waits as before; once all are in it never waits.
    func testAComparisonWaitsAtMostAFewSecondsAfterItsFirstAnswer() {
        XCTAssertEqual(QuickGroup.togetherHold, 3)
        XCTAssertTrue(QuickGroup.waiting(siblingsDone: [true, false], now: 6.9, leadStartedAt: 0, leadDeadline: 15,
                                         firstAnswerAt: 4))
        XCTAssertFalse(QuickGroup.waiting(siblingsDone: [true, false], now: 7, leadStartedAt: 0, leadDeadline: 15,
                                          firstAnswerAt: 4), "the answers in hand go; the late one on its own")
        XCTAssertTrue(QuickGroup.waiting(siblingsDone: [true, false], now: 9, leadStartedAt: 0, leadDeadline: 15,
                                         firstAnswerAt: nil), "no answer in yet (a failure only): waits as before")
        XCTAssertFalse(QuickGroup.waiting(siblingsDone: [true, false], now: 15, leadStartedAt: 0, leadDeadline: 15,
                                          firstAnswerAt: 14), "never past the lead's deadline")
        XCTAssertFalse(QuickGroup.waiting(siblingsDone: [true, true], now: 5, leadStartedAt: 0, leadDeadline: 15,
                                          firstAnswerAt: 4), "all in: no wait")
    }

    // MARK: A comparison said in parts (fix-up: the skeptic's K5, K12)

    /// An option said before the rest are in names what is still coming and never asks for a search of "the rest"; one
    /// said after names what was already given; the options said together leave it to the compare note, which names
    /// what is coming. With no part, the message is today's.
    func testAComparisonSaidInPartsSaysWhatIsComingAndWhatWasGiven() {
        let first = QuickMessage.result(callId: "c1", query: "Pret flat white price", result: result("£3.95."),
                                        cardText: nil, movedOn: false,
                                        comparison: .first(coming: ["Costa flat white price"]))
        XCTAssertFalse(first.contains(QuickMessage.continuationLine), first)
        XCTAssertTrue(first.contains("The other option (\"Costa flat white price\") is still being checked and follows by "
                                     + "itself as a quoted message: do not call quick_search for it again."), first)
        let late = QuickMessage.result(callId: "c3", query: "Nero flat white price", result: result("£3.10."),
                                       cardText: nil, movedOn: true,
                                       comparison: .rest(given: ["Pret flat white price", "Costa flat white price"]))
        XCTAssertFalse(late.contains(QuickMessage.continuationLine), late)
        XCTAssertTrue(late.contains("\"Pret flat white price\" and \"Costa flat white price\" were already given"), late)
        XCTAssertTrue(late.contains(QuickMessage.spokenSinceLine), "asked before his latest words: still led in")
        let together = QuickMessage.result(callId: "c2", query: "Costa flat white price", result: result("£3.40."),
                                           cardText: nil, movedOn: false, comparison: .together(coming: ["Nero"]))
        XCTAssertFalse(together.contains(QuickMessage.continuationLine), together)
        XCTAssertFalse(together.contains("quick_search"), together)
        let note = QuickGroup.compareNote(count: 2, coming: ["Nero flat white price", "Caffe Nero flat white price"])
        XCTAssertTrue(note.hasSuffix(" The other options (\"Nero flat white price\" and \"Caffe Nero flat white price\") "
                                     + "are still being checked and follow by themselves as a quoted message: do not call "
                                     + "quick_search for them again.]"), note)
        XCTAssertEqual(QuickGroup.compareNote(count: 2, coming: []), QuickGroup.compareNote(count: 2))
        XCTAssertTrue(QuickMessage.result(callId: "c1", query: "q", result: result("£3.95."), cardText: nil, movedOn: false)
                        .contains(QuickMessage.continuationLine), "no part: today's message")
    }

    // MARK: An older question never goes to the machine (fix-up: the skeptic's nit)

    /// With "Check live prices on the machine" on, an UNSURE result asked before his latest words gets the plain line,
    /// alone or in a combined reply; the one he is on keeps the machine's line.
    func testAnUnsureResultAskedBeforeHisLatestWordsGetsThePlainLine() {
        let unsure = QuickSearchResult(answer: "Prices vary.", facts: [], unsure: true, sources: [], live: false,
                                       searched: true, model: "stub", serviceTier: nil, elapsedMs: 900)
        let led = QuickMessage.result(callId: "c1", query: "Pret flat white price", result: unsure, cardText: nil,
                                      movedOn: true, machineEscalation: true)
        XCTAssertFalse(led.contains(QuickMessage.machineUnsureLine), led)
        XCTAssertTrue(led.contains("The result is UNSURE: say so in one sentence and offer to research it."), led)
        XCTAssertTrue(QuickMessage.result(callId: "c1", query: "q", result: unsure, cardText: nil, movedOn: false,
                                          machineEscalation: true).contains(QuickMessage.machineUnsureLine))
        let earlier = QuickMessage.CombinedItem(callId: "c1", query: "q1", result: unsure, label: "quick_result", number: 1,
                                                redelivery: false, leadIn: true)
        let latest = QuickMessage.CombinedItem(callId: "c2", query: "q2", result: unsure, label: "quick_result", number: 2,
                                               redelivery: false)
        let text = QuickMessage.combined([earlier, latest], cardText: nil, machineEscalation: true)
        XCTAssertEqual(text.components(separatedBy: QuickMessage.combinedMachineUnsureLine).count - 1, 1, text)
        XCTAssertTrue(text.contains(QuickMessage.combinedSpokenSinceLine + "\nThis one is UNSURE: say so.\n"), text)
    }

    // MARK: The same question in other words is one task (fix-up: the skeptic's K4)

    /// The words that tell a search apart decide, in any order: the price words, articles and question words never
    /// do; a place, a day, a date, a thing or the way of a trip always does.
    func testTheSameQuestionInOtherWordsIsOneTask() {
        XCTAssertTrue(QuickReask.sameAsk("Pret flat white price", "price of a flat white at Pret"))
        XCTAssertTrue(QuickReask.sameAsk("Pret flat white price", "how much is a flat white at Pret"))
        XCTAssertTrue(QuickReask.sameAsk("Costa flat white price", "Costa flat white cost"))
        XCTAssertTrue(QuickReask.sameAsk("Leeds United tickets", "tickets for Leeds United"), "a plural, a preposition")
        XCTAssertTrue(QuickReask.sameAsk("trains Leeds to York", "the trains Leeds to York, please"), "a trip the same way")
        XCTAssertFalse(QuickReask.sameAsk("Pret flat white price", "Costa flat white price"), "another place")
        XCTAssertFalse(QuickReask.sameAsk("weather Leeds today", "weather Leeds tomorrow"), "another day")
        XCTAssertFalse(QuickReask.sameAsk("flights to Paris on 12 March", "flights to Paris on 14 March"), "another date")
        XCTAssertFalse(QuickReask.sameAsk("Pret flat white price", "Pret flat white calories"), "another thing")
        XCTAssertFalse(QuickReask.sameAsk("Pret flat white price", "Pret flat white price near me"), "a word more")
        XCTAssertFalse(QuickReask.sameAsk("trains Leeds to York", "trains York to Leeds"), "the other way")
        XCTAssertFalse(QuickReask.sameAsk("10 dollars in pounds", "10 pounds in dollars"), "the other way round")
        XCTAssertFalse(QuickReask.sameAsk("price", "how much does it cost"), "no telling word left")
    }

    /// One status line per request: an option whose sibling already asked for it never asks again.
    func testAnOptionWhoseSiblingSaidStillCheckingNeverSaysItAgain() {
        var t = QuickTimeline(startedAt: 0)
        t.noteStillCheckingSaid()
        XCTAssertFalse(t.stillCheckingDue(now: QuickDeadline.stillCheckingAfter + 1))
        var own = QuickTimeline(startedAt: 0)
        XCTAssertTrue(own.stillCheckingDue(now: QuickDeadline.stillCheckingAfter + 1), "a lone check still gets its one line")
        XCTAssertFalse(own.stillCheckingDue(now: QuickDeadline.stillCheckingAfter + 2), "once")
    }
}
