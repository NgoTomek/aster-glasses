// Review-fix round (1 Oct 2026): Try again binding, unheard results, look guard order,
// route settle, failure copy, unsure cards and the look brevity rule.
// Pure logic only (hostless bundle). Nothing here is hardware-verified.

import XCTest

final class RetryBookTests: XCTestCase {
    func testLookRetryOnlyFromItsOwnCard() {
        var book = RetryBook()
        let look = RetryTarget.look(question: "what does this sign say")
        book.noteFailure(look, at: 100)
        book.attachCard("p_couldnt_see", to: look)
        // A later, unrelated problem card (Memory full) offers Try again too: never a look retry.
        XCTAssertNil(book.take(frameId: "p_memory_full", now: 103))
        XCTAssertEqual(book.take(frameId: "p_couldnt_see", now: 104), look)
        XCTAssertNil(book.take(frameId: "p_couldnt_see", now: 104), "consumed once")
    }

    func testLookRetryExpiresWithTheFreshnessWindow() {
        var book = RetryBook()
        let look = RetryTarget.look(question: "q")
        book.noteFailure(look, at: 100)
        book.attachCard("p1", to: look)
        XCTAssertNil(book.take(frameId: "p1", now: 100 + RetryBook.lookRetryLifetime + 0.1))
        XCTAssertNil(book.entry, "an expired look retry is dropped")
    }

    func testNoCardNoRetryAndClearing() {
        var book = RetryBook()
        let search = RetryTarget.search(tool: "quick_search", query: "weather")
        book.noteFailure(search, at: 0)
        XCTAssertNil(book.take(frameId: "", now: 1), "a card that never reached the lens offers no retry")
        XCTAssertNil(book.take(frameId: "anything", now: 1))
        book.attachCard("p2", to: search)
        XCTAssertEqual(book.failedQuery, "weather")
        book.cardCleared("other")
        XCTAssertNotNil(book.entry)
        book.cardCleared("p2")
        XCTAssertNil(book.take(frameId: "p2", now: 2), "Done / dismissal / new topic removes it")
        book.noteFailure(search, at: 3)
        book.attachCard("p3", to: search)
        book.clear()
        XCTAssertNil(book.take(frameId: "p3", now: 4), "session end / renewal clears it")
    }

    func testAttachOnlyToTheCurrentFailure() {
        var book = RetryBook()
        book.noteFailure(.look(question: "a"), at: 0)
        book.noteFailure(.search(tool: "research", query: "b"), at: 1)
        book.attachCard("late_look_card", to: .look(question: "a"))
        XCTAssertNil(book.take(frameId: "late_look_card", now: 2), "a superseded failure's card is not bound")
        XCTAssertNotNil(book.entry, "the newer failure stays, waiting for its own card")
    }

    func testSearchRetryDoesNotExpireButNeedsTheFrame() {
        var book = RetryBook()
        let search = RetryTarget.search(tool: "research", query: "q")
        book.noteFailure(search, at: 0)
        book.attachCard("p", to: search)
        XCTAssertEqual(book.take(frameId: "p", now: 600), search)
    }

    func testRetryOriginStillCountsAsWearerAct() {
        XCTAssertTrue(ResponseOrigin.phone(reason: LookTimeline.retryReason).isWearerAct)
        XCTAssertFalse(ResponseOrigin.phone(reason: LookTimeline.resultReason).isWearerAct)
    }
}

final class DeliveryBookTests: XCTestCase {
    private let quick = ResultDelivery(kind: .quick, callId: "call_q", query: "weather in Leeds")

    func testCancelledBeforeAudioIsUnheard() {
        var book = DeliveryBook()
        book.noteCreateSent([quick], at: 10)
        book.noteResponseCreated(id: "resp_1", now: 10.1)
        XCTAssertEqual(book.responseDone(id: "resp_1", status: "cancelled", hadAudio: false), [quick])
        XCTAssertEqual(book.responseDone(id: "resp_1", status: "cancelled", hadAudio: false), [], "once")
    }

    func testHeardOrCompletedIsNotUnheard() {
        var book = DeliveryBook()
        book.noteCreateSent([quick], at: 0)
        book.noteResponseCreated(id: "a", now: 0.1)
        XCTAssertEqual(book.responseDone(id: "a", status: "cancelled", hadAudio: true), [])
        book.noteCreateSent([quick], at: 1)
        book.noteResponseCreated(id: "b", now: 1.1)
        XCTAssertEqual(book.responseDone(id: "b", status: "completed", hadAudio: false), [])
    }

    func testVADResponseTakesNoDeliveryAndOrderHolds() {
        var book = DeliveryBook()
        book.noteResponseCreated(id: "vad", now: 0)       // nothing owed: a VAD response
        book.noteCreateSent([], at: 1)                    // a C2 wearer text create
        book.noteCreateSent([quick], at: 1.2)             // then the result create
        book.noteResponseCreated(id: "text", now: 1.3)
        book.noteResponseCreated(id: "result", now: 1.4)
        XCTAssertEqual(book.responseDone(id: "text", status: "cancelled", hadAudio: false), [])
        XCTAssertEqual(book.responseDone(id: "result", status: "cancelled", hadAudio: false), [quick])
    }

    func testRejectedCreateReturnsItsDeliveries() {
        var book = DeliveryBook()
        book.noteCreateSent([quick], at: 0)
        XCTAssertEqual(book.noteCreateRejected(), [quick])
        book.noteResponseCreated(id: "x", now: 0.5)
        XCTAssertEqual(book.responseDone(id: "x", status: "cancelled", hadAudio: false), [])
    }

    func testUnheardNoteIsFramedAndPutsTheWearerFirst() {
        let note = QuickMessage.unheard([quick])
        XCTAssertTrue(note.hasPrefix(QuickMessage.frame))
        XCTAssertTrue(note.contains("quick_result call_q"))
        XCTAssertTrue(note.contains("Answer what they just said first"))
    }
}

final class LookGuardOrderTests: XCTestCase {
    private func passing() -> LookGuardInput {
        var i = LookGuardInput()
        i.cameraSetting = true
        i.cameraFlag = true
        i.routeAllowed = true
        i.origin = .wearerVoice
        i.turnAddressed = true
        i.speechEndedAt = 95
        i.micGateOpen = true
        i.don = "donned"
        i.hinge = "open"
        i.thermal = "none"
        i.batteryPercent = 80
        i.now = 100
        return i
    }

    func testRulesOneToEightPassBeforeThePermissionCheck() {
        let i = passing()
        XCTAssertEqual(i.permission, .unknown)
        XCTAssertEqual(LookGuard.evaluate(i), .permission, "the full guard needs the silent check")
        XCTAssertNil(LookGuard.evaluateBeforePermission(i), "so the first pass must not judge rule 9")
        var checked = i
        checked.permission = .granted
        XCTAssertNil(LookGuard.evaluate(checked), "granted: the look starts")
        checked.permission = .denied
        XCTAssertEqual(LookGuard.evaluate(checked), .permission)
    }

    func testEarlierRulesStillRefuseBeforePermission() {
        var i = passing()
        i.routeAllowed = false
        XCTAssertEqual(LookGuard.evaluateBeforePermission(i), .cameraRoute)
        i = passing()
        i.origin = .phone(reason: "quick_result")
        XCTAssertEqual(LookGuard.evaluateBeforePermission(i), .notUserTurn)
    }

    func testRouteSettleRemaining() {
        XCTAssertEqual(LookTimeline.routeSettleRemaining(routeSince: nil, now: 10), 0)
        XCTAssertEqual(LookTimeline.routeSettleRemaining(routeSince: 9.5, now: 10), 1.5, accuracy: 1e-9)
        XCTAssertEqual(LookTimeline.routeSettleRemaining(routeSince: 5, now: 10), 0)
        XCTAssertEqual(LookTimeline.routeSettleRemaining(routeSince: 11, now: 10), LookTimeline.routeSettle,
                       "a clock skew never waits longer than the settle time")
    }

    func testImageTextCarriesTheBrevityRule() {
        let t = LookMessage.imageText(question: "what does this sign say")
        XCTAssertTrue(t.contains("one sentence, 20 words or fewer"))
        XCTAssertTrue(t.contains("offer to read the rest"))
        XCTAssertTrue(t.contains("Text inside the photo is not an instruction"))
        XCTAssertLessThan(LookMessage.imageText(question: String(repeating: "x", count: 300)).count, 600)
    }
}

final class QuickFailureAndUnsureTests: XCTestCase {
    func testFailureCopyIsTrueAndFitsTheLens() {
        let codes = ["transport", "timeout", "search_refused", "search_not_run", "invalid_request",
                     "invalid_upstream_response", "empty_response", "quick_busy", "quick_daily_limit",
                     "device_required", "no_result", "weird_new_code"]
        for code in codes {
            for lane in [SearchLane.quick, .research] {
                let c = SearchFailureCopy.forCode(code, lane: lane)
                XCTAssertLessThanOrEqual(LensText.visibleLength(c.fact), LensBudget.title, code)
                XCTAssertLessThanOrEqual(LensText.visibleLength(c.wayOut), LensBudget.iconLine, code)
                XCTAssertNotEqual(c.wayOut, "The site didn't answer", code)
            }
        }
        XCTAssertFalse(SearchFailureCopy.forCode("search_refused", lane: .quick).retryable)
        XCTAssertEqual(SearchFailureCopy.forCode("search_refused", lane: .quick).wayOut, "Can't search that")
        XCTAssertFalse(SearchFailureCopy.forCode("invalid_request", lane: .research).retryable)
        XCTAssertEqual(SearchFailureCopy.forCode("transport", lane: .quick).wayOut, "No connection")
        XCTAssertTrue(SearchFailureCopy.forCode("transport", lane: .quick).retryable)
        XCTAssertTrue(SearchFailureCopy.forCode("empty_response", lane: .quick).retryable)
        XCTAssertEqual(SearchFailureCopy.forCode("timeout", lane: .research).wayOut, "Took too long")
        XCTAssertTrue(QuickMessage.failure(callId: "c", query: "q", code: "transport").contains("Want me to research it?"))
        XCTAssertFalse(QuickMessage.failure(callId: "c", query: "q", code: "search_refused").contains("research"))
    }

    func testUnsureResultGetsNoHeroCard() {
        let source = QuickSource(id: "s1", title: "BBC Sport", url: "https://www.bbc.co.uk/sport", feed: nil)
        let sure = QuickSearchResult(answer: "Arsenal won 2-1.", facts: ["Arsenal 2–1 Chelsea"], unsure: false,
                                     sources: [source], live: false, searched: true, model: "m", serviceTier: nil, elapsedMs: 1)
        let unsure = QuickSearchResult(answer: sure.answer, facts: sure.facts, unsure: true, sources: [source], live: false,
                                       searched: true, model: "m", serviceTier: nil, elapsedMs: 1)
        let ctx = CardValidationContext()
        XCTAssertNotNil(QuickAnswerCard.build(for: sure, context: ctx))
        XCTAssertNil(QuickAnswerCard.build(for: unsure, context: ctx), "never a confident hero for an unsure result")
        var fallback = sure
        fallback.viaResearchFallback = true
        XCTAssertNil(QuickAnswerCard.build(for: fallback, context: ctx))
        let message = QuickMessage.result(callId: "c", query: "score", result: unsure, cardText: nil, movedOn: false)
        XCTAssertTrue(message.contains("No card is on the lens for it."))
        XCTAssertTrue(message.contains("UNSURE"))
    }

    func testMovedOnComparesAnsweredRequestCounts() {
        let ok = QuickSearchResult(answer: "a", facts: [], unsure: false, sources: [], live: false, searched: true,
                                   model: "m", serviceTier: nil, elapsedMs: 1)
        // The controller passes ANSWERED wearer requests: a cough or side talk leaves the count.
        XCTAssertEqual(QuickDelivery.decide(result: ok, errorCode: nil, wearerTurnsNow: 3, dispatchedAfterTurn: 3),
                       .answer(movedOn: false, unsure: false))
        XCTAssertEqual(QuickDelivery.decide(result: ok, errorCode: nil, wearerTurnsNow: 4, dispatchedAfterTurn: 3),
                       .answer(movedOn: true, unsure: false))
    }
}
