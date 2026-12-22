// Wave 2 capture C8 (docs/wave2/capture-design.md §2.4 F8, §2.6, §2.8 and §7 with its Critique B4, M11, M12 and M14): the
// capture run's own rules, hostless (Conversation/Logic/CaptureRunRules.swift and RetryPolicy.swift's capture target).
// What the run does with them on the real ConversationController, ToolRouter and LensController is CaptureHostTests'.
// Synthetic values only. Nothing here is hardware-verified.

import XCTest

final class CaptureRunRulesTests: XCTestCase {
    // MARK: - A capture card leaving the lens (critique B4, M12)

    /// An asking card (Add, a pick) nobody decided on is never lost: it waits on the phone, for the reason it went. Forget
    /// everything drops it instead; the reading card's Hide keeps the read going; the cards after a decision decide nothing.
    func testAnUndecidedCardWaitsOnThePhoneAndForgetEverythingDropsIt() {
        for stage in [CaptureCard.Stage.confirm, .choose] {
            XCTAssertEqual(CaptureCardClear.action(reason: "ttl", stage: stage), .park(.expired), "\(stage)")
            XCTAssertEqual(CaptureCardClear.action(reason: "replaced", stage: stage), .park(.superseded))
            XCTAssertEqual(CaptureCardClear.action(reason: "looking", stage: stage), .park(.superseded), "a camera took the lens")
            XCTAssertEqual(CaptureCardClear.action(reason: "new_topic", stage: stage), .park(.newTopic))
            XCTAssertEqual(CaptureCardClear.action(reason: "new_task", stage: stage), .park(.newTopic))
            XCTAssertEqual(CaptureCardClear.action(reason: "stale_topic", stage: stage), .park(.newTopic))
            XCTAssertEqual(CaptureCardClear.action(reason: "conversation_ended", stage: stage), .park(.noConversation))
            XCTAssertEqual(CaptureCardClear.action(reason: "something_new", stage: stage), .park(.superseded), "never lost")
            XCTAssertEqual(CaptureCardClear.action(reason: CaptureCardClear.decidedReason, stage: stage), CaptureClearAction.none)
            XCTAssertEqual(CaptureCardClear.action(reason: CaptureCardClear.cancelledReason, stage: stage), CaptureClearAction.none)
        }
        for stage in CaptureCard.Stage.allCases {
            XCTAssertEqual(CaptureCardClear.action(reason: "forget_everything", stage: stage), .drop, "never parked: \(stage)")
        }
        for reason in ["hide", "replaced", "ttl", "looking"] {
            XCTAssertEqual(CaptureCardClear.action(reason: reason, stage: .reading), .readOn, reason)
        }
        for stage in [CaptureCard.Stage.added, .removed, .deferred] {
            for reason in ["ttl", "done", "replaced", "looking", "new_topic"] {
                XCTAssertEqual(CaptureCardClear.action(reason: reason, stage: stage), CaptureClearAction.none, "\(stage) \(reason)")
            }
        }
    }

    // MARK: - Problem cards (design §2.4 F8)

    func testProblemCardsSayWhatWentWrongAndOfferRetryOnlyForANewPhoto() {
        XCTAssertEqual(CaptureProblemCopy.card(.noDate, thisYear: 2026),
                       CaptureProblemCard(fact: "No date found", wayOut: "Try closer, then ask again", retry: true))
        XCTAssertEqual(CaptureProblemCopy.card(.unreadable, thisYear: 2026),
                       CaptureProblemCard(fact: "Couldn't read it", wayOut: "Move closer · Try again", retry: true))
        XCTAssertEqual(CaptureProblemCopy.card(.readFailed, thisYear: 2026),
                       CaptureProblemCard(fact: "Couldn't read it", wayOut: "No connection · Try again", retry: true))
        let past = LocalDay(year: 2026, month: 10, day: 16)
        XCTAssertEqual(CaptureProblemCopy.card(.passed(latest: past), thisYear: 2026),
                       CaptureProblemCard(fact: "That date has passed", wayOut: "Fri 16 Oct", retry: false))
        XCTAssertEqual(CaptureProblemCopy.card(.passed(latest: past), thisYear: 2027).wayOut, "Fri 16 Oct 2026", "another year")
        XCTAssertEqual(CaptureProblemCopy.card(.timetable, thisYear: 2026).retry, false, "a timetable is never retried as one event")
        XCTAssertEqual(CaptureProblemCopy.moment(.noDate), .noDate)
        XCTAssertEqual(CaptureProblemCopy.moment(.unreadable), .unreadable)
        XCTAssertEqual(CaptureProblemCopy.moment(.readFailed), .readFailed)
        XCTAssertEqual(CaptureProblemCopy.moment(.passed(latest: past)), .passed)
        XCTAssertEqual(CaptureProblemCopy.moment(.timetable), .timetable)
        // Access and the write.
        XCTAssertEqual(CaptureProblemCopy.accessOff(.calendar),
                       CaptureProblemCard(fact: "Calendar access off", wayOut: "iPhone Settings › Aster", retry: false))
        XCTAssertEqual(CaptureProblemCopy.accessOff(.reminder).fact, "Reminders access off")
        XCTAssertEqual(CaptureProblemCopy.accessOffMoment(.calendar), .calendarDenied)
        XCTAssertEqual(CaptureProblemCopy.accessOffMoment(.reminder), .remindersDenied)
        XCTAssertEqual(CaptureProblemCopy.allowOnPhone,
                       CaptureProblemCard(fact: "Allow on your phone", wayOut: "Tap the notice to finish", retry: false))
        XCTAssertEqual(CaptureProblemCopy.writeFailed.retry, false)
        XCTAssertEqual(CaptureProblemCopy.mayHaveAdded(.calendar),
                       CaptureProblemCard(fact: "Check your calendar", wayOut: "It may be there already", retry: false),
                       "never Try again: it could add it twice")
        XCTAssertEqual(CaptureProblemCopy.mayHaveAdded(.reminder).fact, "Check your reminders")
        XCTAssertEqual(CaptureProblemCopy.removeFailed(.calendar).wayOut, "Remove it in Calendar")
        XCTAssertEqual(CaptureProblemCopy.removeFailed(.reminder).wayOut, "Remove it in Reminders")
        // Fixed words (no title, place or time), short enough for the lens's error screen.
        let cards = [CaptureProblem.noDate, .unreadable, .readFailed, .timetable].map { CaptureProblemCopy.card($0, thisYear: 2026) }
            + [CaptureProblemCopy.accessOff(.calendar), CaptureProblemCopy.accessOff(.reminder), CaptureProblemCopy.allowOnPhone,
               CaptureProblemCopy.writeFailed, CaptureProblemCopy.mayHaveAdded(.calendar), CaptureProblemCopy.removeFailed(.reminder)]
        for card in cards {
            XCTAssertLessThanOrEqual(card.fact.count, 24, card.fact)
            XCTAssertLessThanOrEqual(card.wayOut.count, 30, card.wayOut)
            XCTAssertNil(card.fact.rangeOfCharacter(from: .decimalDigits), card.fact)
            XCTAssertNil(card.wayOut.rangeOfCharacter(from: .decimalDigits), card.wayOut)
        }
    }

    // MARK: - One decision's writes (critique M11)

    func testEachWriteOutcomeIsOneStep() {
        let ref = CaptureWriteRef(want: .calendar, identifier: "ek-1", verified: true)
        XCTAssertEqual(CaptureWriteStep.of(.written(ref)), .next(ref))
        let unverified = CaptureWriteRef(want: .calendar, identifier: "ek-2", verified: false)
        XCTAssertEqual(CaptureWriteStep.of(.written(unverified)), .next(unverified), "write-only access: written, unverified")
        XCTAssertEqual(CaptureWriteStep.of(.deferred(identifier: nil)), .deferAll(identifier: nil))
        XCTAssertEqual(CaptureWriteStep.of(.deferred(identifier: "ek-3")), .deferAll(identifier: "ek-3"),
                       "the save's identifier goes with the deferral, so the unlock can look for it first")
        XCTAssertEqual(CaptureWriteStep.of(.notAllowed(.undetermined)), .needsAccess(.undetermined))
        XCTAssertEqual(CaptureWriteStep.of(.notAllowed(.denied)), .needsAccess(.denied))
        XCTAssertEqual(CaptureWriteStep.of(.failed(code: "no_identifier")), .mayHaveAdded)
        XCTAssertEqual(CaptureWriteStep.of(.failed(code: "not_found")), .mayHaveAdded)
        for code in ["save_failed", "no_calendar", "no_list", "no_dates"] {
            XCTAssertEqual(CaptureWriteStep.of(.failed(code: code)), .failed(code), code)
        }
    }

    func testCaptureDoneOutcomeCodes() {
        XCTAssertEqual(CaptureOutcome.allCases.map(\.rawValue), ["added", "cancelled", "pending", "failed", "refused"])
    }

    // MARK: - Retry (RetryPolicy.swift)

    /// The problem card's Retry is a new photo for the same ask: it lives 30 s (CaptureTiming.retryLifetime), only on that
    /// card, and it still leaves with its card.
    func testCaptureRetryLivesThirtySecondsOnItsOwnCard() {
        let target = RetryTarget.capture(want: .reminder, dayWords: "friday", timeWords: nil)
        XCTAssertEqual(RetryBook.captureRetryLifetime, CaptureTiming.retryLifetime)
        XCTAssertEqual(RetryBook.captureRetryLifetime, 30)
        var book = RetryBook()
        book.noteFailure(target, at: 100)
        book.attachCard("p_card", to: target)
        XCTAssertNil(book.take(frameId: "p_other", now: 101), "another card's Retry never re-asks")
        XCTAssertEqual(book.take(frameId: "p_card", now: 129.9), target, "inside 30 s")

        var late = RetryBook()
        late.noteFailure(target, at: 100)
        late.attachCard("p_card", to: target)
        XCTAssertNil(late.take(frameId: "p_card", now: 130.1), "past 30 s")
        XCTAssertNil(late.entry, "and gone")

        var cleared = RetryBook()
        cleared.noteFailure(target, at: 100)
        cleared.attachCard("p_card", to: target)
        cleared.cardCleared("p_card")
        XCTAssertNil(cleared.take(frameId: "p_card", now: 101), "it leaves with its card")
        // A look's retry keeps its own 15 s.
        var look = RetryBook()
        look.noteFailure(.look(question: "what is this"), at: 100)
        look.attachCard("p_look", to: .look(question: "what is this"))
        XCTAssertNil(look.take(frameId: "p_look", now: 116), "the look's freshness window, unchanged")
    }
}
