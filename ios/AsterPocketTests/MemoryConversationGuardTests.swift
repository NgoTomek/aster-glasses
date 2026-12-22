// Memory v2, package M2: the pure conversation guards (docs/memory/MEMORY_SPEC.md §11.1 rows
// Intent, Grounding, Offer limits, Reveal, Masking; MG3; docs/memory/BUILD_PLAN.md §6 M2).
// Synthetic text only. Nothing here is hardware-verified.

import XCTest

final class MemoryConversationGuardTests: XCTestCase {
    // MARK: Intent (§11.1 Intent)

    func testRecallQuestionsAreNeverSaveIntent() {
        for notSave in ["remember when we went to Lisbon?", "Do you remember my locker?", "what do you remember about Sam",
                        "remember that time at the gym", "Aster, remember when the train was late"] {
            XCTAssertFalse(MemorySaveIntent.isSaveRequest(notSave), notSave)
        }
    }

    func testDeliberateSaveRequestsPass() {
        for save in ["don't let me forget the bins go out Thursday", "remember my locker is 108", "save that",
                     "make a note: dentist on the 4th", "Aster, note that the wifi code is 4471"] {
            XCTAssertTrue(MemorySaveIntent.isSaveRequest(save), save)
        }
    }

    func testSaveThatPrivateAndChangeWording() {
        XCTAssertTrue(MemorySaveIntent.isSaveThat("Save that please"))
        XCTAssertTrue(MemorySaveIntent.isSaveThat("remember that"))
        XCTAssertFalse(MemorySaveIntent.isSaveThat("remember that my car is on level 3"))
        XCTAssertTrue(MemorySaveIntent.asksPrivate("remember privately my PIN is 1234"))
        XCTAssertTrue(MemorySaveIntent.asksPrivate("keep this private: Sam is pregnant"))
        XCTAssertFalse(MemorySaveIntent.asksPrivate("remember the gym locker"))
        XCTAssertTrue(MemorySaveIntent.signalsChange("my locker is 108 now"))
        XCTAssertTrue(MemorySaveIntent.signalsChange("actually it moved to 2C"))
        XCTAssertFalse(MemorySaveIntent.signalsChange("my locker is 108"))
    }

    /// s1023 merge: the archive and RECENT CONVERSATION share one "the fact is the next line" rule.
    func testPrivateRequestWithoutAFactCarriesToTheNextLine() {
        for bare in ["remember something privately", "Keep the next thing secret please", "privately"] {
            XCTAssertTrue(MemorySaveIntent.asksPrivateWithoutFact(bare), bare)
        }
        for notBare in ["remember privately my PIN is 1234", "keep this private: Sam is pregnant", "remember something",
                        "what time is it"] {
            XCTAssertFalse(MemorySaveIntent.asksPrivateWithoutFact(notBare), notBare)
        }
    }

    // MARK: Grounding (§11.1 Grounding, MG3)

    func testSpokenDigitsGroundAWrittenCode() {
        let v = MemoryGrounding.check(fact: "Gym locker code 4471",
                                      sources: ["remember my gym locker code is four four seven one"])
        XCTAssertTrue(v.grounded)
        XCTAssertTrue(v.hardRuleOK)
    }

    func testCompoundNumberWordsAndTimes() {
        XCTAssertEqual(MemoryGrounding.tokens("one hundred and eight"), ["108"])
        XCTAssertEqual(MemoryGrounding.tokens("twenty one"), ["21"])
        XCTAssertTrue(MemoryGrounding.check(fact: "Dentist at 6pm", sources: ["remember the dentist at six pm"]).grounded)
        XCTAssertTrue(MemoryGrounding.check(fact: "Sam's flat is 4B", sources: ["remember Sam's flat is four b"]).grounded)
    }

    func testParaphraseWithAnAddedDigitBecomesAnOffer() {
        let v = MemoryGrounding.check(fact: "Gym locker 214", sources: ["remember my gym locker number"])
        XCTAssertFalse(v.hardRuleOK)
        XCTAssertFalse(v.grounded)
    }

    func testEightyPercentSavesAndSeventyNineOffers() {
        // 5 content words, 4 in the source: exactly 80 %.
        let eighty = MemoryGrounding.check(fact: "blue umbrella behind kitchen radiator",
                                           sources: ["remember the blue umbrella behind the kitchen"])
        XCTAssertEqual(eighty.contentWords, 5)
        XCTAssertEqual(eighty.contentShare, 0.8, accuracy: 0.0001)
        XCTAssertTrue(eighty.grounded)
        // 19 content words, 15 in the source: 78.9 %.
        let fact = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november oscar papa quebec romeo sierra"
        let source = "remember alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november oscar"
        let below = MemoryGrounding.check(fact: fact, sources: [source])
        XCTAssertEqual(below.contentWords, 19)
        XCTAssertLessThan(below.contentShare, 0.8)
        XCTAssertFalse(below.grounded)
    }

    func testPronounSwapsAndStemming() {
        XCTAssertTrue(MemoryGrounding.check(fact: "Your car is parked on level 3",
                                            sources: ["remember my car is parked on level three"]).grounded)
        XCTAssertTrue(MemoryGrounding.check(fact: "You're allergic to penicillin",
                                            sources: ["save that I'm allergic to penicillin"]).grounded)
    }

    func testASearchResultPhraseIsNotTheWearersWords() {
        let v = MemoryGrounding.check(fact: "The museum opens at 10 on Sundays",
                                      sources: ["remember that"])
        XCTAssertFalse(v.grounded)
        // Proper nouns must be the wearer's too.
        XCTAssertFalse(MemoryGrounding.check(fact: "Dentist is Dr Okafor", sources: ["remember my dentist"]).grounded)
        XCTAssertTrue(MemoryGrounding.check(fact: "Dentist is Dr Okafor", sources: ["remember my dentist is doctor Okafor dr"]).grounded)
    }

    func testEmptySourceNeverGrounds() {
        XCTAssertFalse(MemoryGrounding.check(fact: "anything", sources: []).grounded)
    }

    // MARK: Offer limits (§11.1 Offer limits)

    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    func testOneUnpromptedOfferPerConversationAndThreePerDay() {
        let day = Date(timeIntervalSince1970: 1_790_000_000)
        var book = MemoryOfferLimits()
        XCTAssertNil(book.refusal(subjectHash: "a", now: day, calendar: utc))
        book.noteShown(now: day, calendar: utc)
        XCTAssertEqual(book.refusal(subjectHash: "b", now: day, calendar: utc), .perConversation)
        book.newConversation()
        book.noteShown(now: day, calendar: utc)
        book.newConversation()
        book.noteShown(now: day, calendar: utc)
        book.newConversation()
        XCTAssertEqual(book.refusal(subjectHash: "c", now: day, calendar: utc), .perDay)
        // The next day counts again.
        XCTAssertNil(book.refusal(subjectHash: "c", now: day.addingTimeInterval(86_400), calendar: utc))
    }

    func testDeclinedSubjectIsSuppressedForThirtyDays() {
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)
        var book = MemoryOfferLimits()
        book.noteDeclined(subjectHash: "h-locker", now: t0)
        XCTAssertEqual(book.refusal(subjectHash: "h-locker", now: t0.addingTimeInterval(29 * 86_400), calendar: utc), .declinedRecently)
        XCTAssertNil(book.refusal(subjectHash: "h-desk", now: t0, calendar: utc))
        XCTAssertNil(book.refusal(subjectHash: "h-locker", now: t0.addingTimeInterval(31 * 86_400), calendar: utc))
        book.clearDecline(subjectHash: "h-locker")
        XCTAssertNil(book.refusal(subjectHash: "h-locker", now: t0, calendar: utc))
    }

    func testOfferBookHoldsNoTextAndWipes() throws {
        var book = MemoryOfferLimits()
        book.noteDeclined(subjectHash: "k3yedHash", now: Date())
        book.noteShown(now: Date(), calendar: utc)
        let json = String(decoding: try JSONEncoder().encode(book), as: UTF8.self)
        XCTAssertFalse(json.contains("locker"))
        book.wipe()
        XCTAssertEqual(book, MemoryOfferLimits())
    }

    // MARK: Reveal (§11.1 Reveal)

    func testRevealNeedsAReadAloudPhrase() {
        XCTAssertFalse(MemoryReveal.allows(nil))
        XCTAssertFalse(MemoryReveal.allows("what's my gym locker"))
        XCTAssertFalse(MemoryReveal.allows("don't read it out"))
        XCTAssertTrue(MemoryReveal.allows("read it out"))
        XCTAssertTrue(MemoryReveal.allows("say it out loud"))
        XCTAssertTrue(MemoryReveal.allows("tell me the code"))
        XCTAssertTrue(MemoryReveal.allows("what's the PIN"))
    }

    // MARK: Voice acts

    func testOffTheRecordAndForgetEverythingAreWholeUtterances() {
        XCTAssertTrue(MemoryVoiceAct.isOffRecord("Off the record."))
        XCTAssertTrue(MemoryVoiceAct.isOffRecord("let's go off the record"))
        XCTAssertFalse(MemoryVoiceAct.isOffRecord("that was off the record, right?"))
        XCTAssertTrue(MemoryVoiceAct.isForgetEverything("Forget everything"))
        XCTAssertFalse(MemoryVoiceAct.isForgetEverything("forget everything I said about the gym"))
    }

    // MARK: People named in a fact (§9)

    func testPersonMention() {
        XCTAssertEqual(MemoryPersonMention.name(in: "Sam Patel's partner is Alex"), "Sam Patel")
        XCTAssertEqual(MemoryPersonMention.name(in: "my friend Jo likes oat milk"), "Jo")
        XCTAssertNil(MemoryPersonMention.name(in: "bins go out on Thursday"))
    }

    // MARK: Masking in context items (§11.1 Masking, MG2)

    private func record(_ text: String, sealed: [SealedSpan] = [], kind: MemoryKind = .fact, pinned: Bool = false,
                        isPrivate: Bool = false, subject: String? = nil) -> MemoryRecord {
        MemoryRecord(id: UUID(), kind: kind, text: text, subject: subject, sealedSpans: sealed, isPrivate: isPrivate,
                     pinned: pinned, personId: nil, place: nil, createdAt: Date(timeIntervalSince1970: 1_790_000_000),
                     updatedAt: Date(timeIntervalSince1970: 1_790_000_000), dateUnknown: false, timeZone: "UTC",
                     expiresAt: nil, source: .voiceAsked, consentSurface: .lens, version: 1)
    }

    func testPreferencesAndMemoryLinesNeverCarryASealedValue() {
        let text = "Door code 4471, use the side gate"
        let span = SealedSpan(start: 10, end: 14, rule: "S-code")
        let pref = record(text, sealed: [span], kind: .preference, pinned: true)
        let item = MemoryContextItems.preferences([pref, record("vegetarian", kind: .preference, pinned: true)])
        XCTAssertNotNil(item)
        XCTAssertFalse(item!.contains("4471"))
        XCTAssertTrue(item!.hasPrefix(MemoryContextItems.preferencesHeader))
        let line = MemoryContextItems.line(alias: "m_ab2c", record: pref, pointerOnly: false, calendar: utc)
        XCTAssertFalse(line.contains("4471"))
        XCTAssertTrue(line.contains("[sealed]"))
        let pointer = MemoryContextItems.line(alias: "m_31xd", record: record("Dentist at Harley St", isPrivate: true, subject: "dentist"),
                                              pointerOnly: true, calendar: utc)
        XCTAssertEqual(pointer, "m_31xd private note · subject: dentist")
        XCTAssertNil(MemoryContextItems.preferences([]))
    }

    func testSendAuditCountsSealedValues() {
        XCTAssertEqual(MemorySendAudit.leaks("{\"text\":\"code [sealed]\"}", sealedValues: ["4471"]), 0)
        XCTAssertEqual(MemorySendAudit.leaks("{\"text\":\"code 4471\"}", sealedValues: ["4471", "99"]), 1)
    }

    // MARK: Layer R and F8

    func testProactiveNeverFiresWithoutAMeasuredTau() {
        let id = UUID()
        let result = MemoryRecallResult(hits: [MemoryRankedHit(recordId: id, score: 9)])
        XCTAssertNil(MemoryProactive.tauInject)
        XCTAssertNil(MemoryProactive.pick(result, alreadyInjected: []))
        // With a tau (as M4 would set it): fires once, needs 1.5x the runner-up.
        XCTAssertEqual(MemoryProactive.pick(result, alreadyInjected: [], tau: 0.5), id)
        XCTAssertNil(MemoryProactive.pick(result, alreadyInjected: [id], tau: 0.5))
        let close = MemoryRecallResult(hits: [MemoryRankedHit(recordId: id, score: 1.0), MemoryRankedHit(recordId: UUID(), score: 0.9)])
        XCTAssertNil(MemoryProactive.pick(close, alreadyInjected: [], tau: 0.5))
    }

    func testUnbackedMemoryClaim() {
        XCTAssertTrue(MemoryClaimCheck.unbacked(spoken: "You told me your locker is 214.", usedNotes: 0))
        XCTAssertFalse(MemoryClaimCheck.unbacked(spoken: "You told me your locker is 214.", usedNotes: 1))
        XCTAssertFalse(MemoryClaimCheck.unbacked(spoken: "It's 14 degrees.", usedNotes: 0))
    }

    // MARK: Session (§4.1, decision 10, MG7)

    func testSessionPathRetryAndResend() {
        XCTAssertEqual(MemorySessionPolicy.path(memoryEnabled: false, memoryV2: true), .off)
        XCTAssertEqual(MemorySessionPolicy.path(memoryEnabled: true, memoryV2: false), .legacyNotes)
        XCTAssertEqual(MemorySessionPolicy.path(memoryEnabled: true, memoryV2: true), .vault)
        XCTAssertTrue(MemorySessionPolicy.retryWithoutV2(status: 400, code: "invalid_request", memoryV2: true, alreadyRetried: false))
        XCTAssertFalse(MemorySessionPolicy.retryWithoutV2(status: 400, code: "invalid_request", memoryV2: true, alreadyRetried: true))
        XCTAssertFalse(MemorySessionPolicy.retryWithoutV2(status: 400, code: "invalid_request", memoryV2: false, alreadyRetried: false))
        XCTAssertFalse(MemorySessionPolicy.retryWithoutV2(status: 503, code: "upstream", memoryV2: true, alreadyRetried: false))
        XCTAssertTrue(MemorySessionPolicy.resendUsedAsItem(isColdStart: false, isFreshConversation: false, contextItemsFlag: true))
        XCTAssertFalse(MemorySessionPolicy.resendUsedAsItem(isColdStart: true, isFreshConversation: false, contextItemsFlag: true))
        XCTAssertFalse(MemorySessionPolicy.resendUsedAsItem(isColdStart: false, isFreshConversation: true, contextItemsFlag: true))
        XCTAssertFalse(MemorySessionPolicy.resendUsedAsItem(isColdStart: false, isFreshConversation: false, contextItemsFlag: false))
    }

    // MARK: Lens timing of the v2 cards (BUILD_PLAN §6 M2 item 6)

    func testUpdatedCardsKeepTheUndoWindowAndOffersTheSilenceWindow() {
        func slot(_ header: MemoryCardHeader) -> LensCardSlot {
            let frame = LensFrames.card(id: "c", LensFrames.memoryCardContent(header, fact: "Gym locker 108", meta: nil),
                                        rail: LensRail(.listening, primary: .done))
            return LensCardSlot(card: frame, sentAt: 100, pinned: false)
        }
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: slot(.updated), speechEndedAt: nil, words: 3, scale: .standard, undo: .s8), 108)
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: slot(.saved), speechEndedAt: nil, words: 3, scale: .standard, undo: .s8), 108)
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: slot(.updateOffer), speechEndedAt: nil, words: 3, scale: .standard), 110)
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: slot(.offerPrivate), speechEndedAt: nil, words: 3, scale: .standard), 110)
    }

    func testOffRecordShowsOnTheRail() {
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = .listening
        s.voice.offRecord = true
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.note?.text, "Off record")
        s.voice.offRecord = false
        XCTAssertNotEqual(LensFrameDeriver.frame(for: s)?.note?.text, "Off record")
    }
}
