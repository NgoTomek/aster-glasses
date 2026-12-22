// Build A package Q (docs/BUILD_A_PLAN.md §5 Q): the phone side of the quick race, the deadline mapping,
// "Still checking", promotion, the result floor, re-delivery and the injected lines. Pure logic only:
// nothing here touches the network or the glasses, and nothing here says anything about hardware.

import XCTest

final class QuickRaceParseTests: XCTestCase {
    private func json(_ s: String) -> JSONValue { JSONValue.decode(Data(s.utf8))! }

    func testProviderAndArmsAreDecodedTolerantly() {
        let r = QuickSearchParser.parse(json("""
        {"answer":"Dry until 4 pm.","facts":["Dry until 4 pm"],"unsure":false,"searched":true,"model":"claude-haiku-4-5",
         "provider":"anthropic","sources":[{"id":"s1","title":"Met Office","url":"https://www.metoffice.gov.uk/x"}],
         "arms":[{"arm":"openai","ms":3120,"gate":"abandoned"},{"arm":"anthropic","ms":2980,"gate":"pass"},
                 {"arm":"gemini","ms":null,"gate":"skipped"},{"arm":"mystery","ms":1,"gate":"pass"},
                 {"arm":"openai","ms":-5,"gate":"weird"}]}
        """))
        XCTAssertEqual(r?.provider, "anthropic")
        XCTAssertEqual(r?.arms, [QuickArm(arm: "openai", ms: 3120, gate: "abandoned"),
                                 QuickArm(arm: "anthropic", ms: 2980, gate: "pass"),
                                 QuickArm(arm: "gemini", ms: nil, gate: "skipped")])
    }

    func testAnOlderServerHasNoRaceFields() {
        let r = QuickSearchParser.parse(json(#"{"answer":"x","facts":[],"searched":true,"provider":"evil"}"#))
        XCTAssertNil(r?.provider, "only the known arms")
        XCTAssertEqual(r?.arms, [])
    }

    /// Wave 2 fast answers FA1-4 (design §5.4 table, §6.4): the server's fast arm is a known arm, so `provider: "fast"`
    /// and its race row are kept (the rows follow §6.5's synthetic log line). Nothing else joins the list.
    func testFastArmKnownAndParsed() {
        XCTAssertEqual(QuickArm.knownArms, ["openai", "anthropic", "gemini", "fast"])
        let r = QuickSearchParser.parse(json("""
        {"answer":"A flat white is £3.95.","facts":["Flat white · £3.95"],"unsure":false,"searched":true,
         "model":"stub","provider":"fast",
         "sources":[{"id":"s1","title":"Bench menu","url":"https://example.com/menu"}],
         "arms":[{"arm":"openai","ms":1290,"gate":"abandoned"},{"arm":"gemini","ms":1290,"gate":"abandoned"},
                 {"arm":"anthropic","ms":null,"gate":"skipped"},{"arm":"fast","ms":1288,"gate":"pass"}]}
        """))
        XCTAssertEqual(r?.provider, "fast")
        XCTAssertEqual(r?.arms, [QuickArm(arm: "openai", ms: 1290, gate: "abandoned"),
                                 QuickArm(arm: "gemini", ms: 1290, gate: "abandoned"),
                                 QuickArm(arm: "anthropic", ms: nil, gate: "skipped"),
                                 QuickArm(arm: "fast", ms: 1288, gate: "pass")])
    }
}

final class QuickRaceDeadlineTests: XCTestCase {
    func testDeadlineMapsByQueryLength() {
        XCTAssertEqual(QuickDeadline.server(queryChars: 60), 12)
        XCTAssertEqual(QuickDeadline.server(queryChars: 61), 20)
        XCTAssertEqual(QuickDeadline.phoneTimeout(queryChars: 10), 15, "server + 3 s")
        XCTAssertEqual(QuickDeadline.phoneTimeout(queryChars: 91), 23)
        XCTAssertEqual(QuickDeadline.phoneTimeout(query: String(repeating: "é", count: 61)), 23, "counted like the server")
        XCTAssertEqual(QuickDeadline.phoneTimeout(queryChars: 10), LensTiming.quickTimeout, "short queries keep 15 s")
    }

    func testStillCheckingOnceAtEightSecondsBeforeTheDeadline() {
        var t = QuickTimeline(startedAt: 100, deadline: 23)
        XCTAssertFalse(t.stillCheckingDue(now: 107.9))
        XCTAssertTrue(t.stillCheckingDue(now: 108))
        XCTAssertFalse(t.stillCheckingDue(now: 110), "once")
        XCTAssertFalse(t.timeoutDue(now: 122.9))
        XCTAssertTrue(t.timeoutDue(now: 123), "the long deadline")
        var late = QuickTimeline(startedAt: 0, deadline: 7)
        XCTAssertTrue(late.timeoutDue(now: 7.5))
        XCTAssertFalse(late.stillCheckingDue(now: 8), "never after the timeout")
    }

    func testPromotionOncePerCallAndNeverOverARunningResearch() {
        var book = PromotionBook()
        XCTAssertTrue(book.admit(callId: "q1", code: "search_timeout", researchRunning: false, quickRouteMissing: false))
        XCTAssertFalse(book.admit(callId: "q1", code: "timeout", researchRunning: false, quickRouteMissing: false), "once")
        XCTAssertFalse(book.admit(callId: "q2", code: "search_timeout", researchRunning: true, quickRouteMissing: false),
                       "a running research is never superseded by a promotion")
        XCTAssertFalse(book.admit(callId: "q3", code: "search_timeout", researchRunning: false, quickRouteMissing: true))
        XCTAssertFalse(book.admit(callId: "q4", code: "transport", researchRunning: false, quickRouteMissing: false))
        XCTAssertTrue(book.admit(callId: "q2", code: "search_timeout", researchRunning: false, quickRouteMissing: false))
        book.reset()
        XCTAssertTrue(book.admit(callId: "q1", code: "timeout", researchRunning: false, quickRouteMissing: false))
    }

    func testHandBackIsSilentInPersonalQuietAndForPromotions() {
        XCTAssertTrue(ResearchHandBack.spoken(personalQuiet: false, promoted: false))
        XCTAssertFalse(ResearchHandBack.spoken(personalQuiet: true, promoted: false), "A14")
        XCTAssertFalse(ResearchHandBack.spoken(personalQuiet: false, promoted: true))
    }

    func testOnlyTooSlowIsPromoted() {
        XCTAssertTrue(QuickPromotion.promotes(code: "search_timeout"))
        XCTAssertTrue(QuickPromotion.promotes(code: "timeout"))
        for code in ["transport", "search_refused", "quick_rate_limited", "upstream_error", "search_not_run"] {
            XCTAssertFalse(QuickPromotion.promotes(code: code), code)
        }
    }
}

final class QuickRaceFloorTests: XCTestCase {
    private func free(wearer: Bool = false, response: Bool = false, aster: Bool = false, look: Bool = false,
                      memo: Bool = false, ended: Double? = nil, now: Double = 100, live: Bool = true) -> Bool {
        ResultFloor.isFree(live: live, wearerSpeaking: wearer, responseActive: response, asterSpeaking: aster,
                           lookActive: look, memoRecording: memo, speechEndedAt: ended, now: now)
    }

    func testFloorNeedsQuietLiveAndNoMemo() {
        XCTAssertTrue(free())
        XCTAssertFalse(free(live: false))
        XCTAssertFalse(free(wearer: true))
        XCTAssertFalse(free(response: true))
        XCTAssertFalse(free(aster: true), "Aster's held speaking state, not raw playout (A4)")
        XCTAssertFalse(free(look: true))
        XCTAssertFalse(free(memo: true), "a recording memo is a busy floor (D7)")
    }

    func testSixHundredMillisecondGraceAfterTheWearerStops() {
        XCTAssertFalse(free(ended: 99.5, now: 100))
        XCTAssertTrue(free(ended: 99.3, now: 100))
        XCTAssertTrue(free(ended: 101, now: 100), "a clock oddity never blocks forever")
    }

    func testCollisionOnlyForPhoneRepliesWhileTheWearerTalks() {
        XCTAssertTrue(CreateCollision.shouldCancel(origin: .phone(reason: "quick_result"), wearerSpeaking: true))
        XCTAssertFalse(CreateCollision.shouldCancel(origin: .phone(reason: "quick_result"), wearerSpeaking: false))
        XCTAssertFalse(CreateCollision.shouldCancel(origin: .wearerVoice, wearerSpeaking: true), "their own turn")
        XCTAssertFalse(CreateCollision.shouldCancel(origin: nil, wearerSpeaking: true))
    }

    func testRedeliveryAtMostTwicePerResult() {
        var book = RedeliveryBook()
        let quick = ResultDelivery(kind: .quick, callId: "q1", query: "weather")
        let research = ResultDelivery(kind: .research, callId: "r1", query: "trains")
        XCTAssertEqual(book.admit([quick]), [quick])
        XCTAssertEqual(book.admit([quick, research]), [quick, research])
        XCTAssertEqual(book.admit([quick, research]), [research], "q1 used its two re-queues")
        XCTAssertEqual(book.admit([quick, research]), [])
        book.reset()
        XCTAssertEqual(book.admit([quick]), [quick])
    }
}

final class QuickRaceMessageTests: XCTestCase {
    private let ok = QuickSearchResult(answer: "£4.50 at Pret.", facts: [], unsure: false,
                                       sources: [QuickSource(id: "s1", title: "Pret", url: "https://pret.co.uk", feed: nil)],
                                       live: false, searched: true, model: "m", serviceTier: nil, elapsedMs: 1)

    func testNoCardLineOnlyWithTheFlagAndASureResult() {
        let hinted = QuickMessage.result(callId: "c", query: "flat white price", result: ok, cardText: nil, movedOn: false,
                                         noCardHint: true)
        XCTAssertTrue(hinted.contains("No card is on the lens for it.\n" + CardFallback.noCardLine))
        XCTAssertFalse(QuickMessage.result(callId: "c", query: "q", result: ok, cardText: nil, movedOn: false)
                        .contains(CardFallback.noCardLine), "flag off: today's text")
        XCTAssertFalse(QuickMessage.result(callId: "c", query: "q", result: ok, cardText: "£4.50 · Pret", movedOn: false,
                                           noCardHint: true).contains(CardFallback.noCardLine), "a card is up")
        let unsure = QuickSearchResult(answer: ok.answer, facts: [], unsure: true, sources: [], live: false, searched: true,
                                   model: "m", serviceTier: nil, elapsedMs: 1)
        XCTAssertFalse(QuickMessage.result(callId: "c", query: "q", result: unsure, cardText: nil, movedOn: false,
                                           noCardHint: true).contains(CardFallback.noCardLine), "never a card for an unsure result")
        // Responsive round (bg-search, 27 Oct): moved on is said now (led in), so its number goes on a card too; it was
        // "moved on: say nothing". A result his Stop came before still says nothing.
        XCTAssertTrue(QuickMessage.result(callId: "c", query: "q", result: ok, cardText: nil, movedOn: true,
                                          noCardHint: true).contains(CardFallback.noCardLine), "moved on: said, card hint")
        XCTAssertFalse(QuickMessage.result(callId: "c", query: "q", result: ok, cardText: nil, movedOn: true,
                                           noCardHint: true, stopped: true).contains(CardFallback.noCardLine),
                       "stopped: say nothing")
    }

    func testStillCheckingAndPromotionLinesAreFramedAndQuiet() {
        let still = QuickMessage.stillChecking(callId: "call_9", query: "trains to Leeds")
        XCTAssertTrue(still.hasPrefix(QuickMessage.frame))
        XCTAssertTrue(still.contains("say only \"Still checking.\" once"))
        let promoted = QuickMessage.promoted(callId: "call_9", query: "trains to Leeds tomorrow")
        XCTAssertTrue(promoted.hasPrefix(QuickMessage.frame))
        XCTAssertTrue(promoted.contains("now being researched"))
        XCTAssertTrue(promoted.contains("Say nothing about it unless asked."))
        XCTAssertFalse(promoted.contains("Couldn't"), "no spoken failure for a promoted check")
    }

    func testRedeliveryNoteNamesTheResultsAndNeverRepeats() {
        let note = QuickMessage.redeliver([ResultDelivery(kind: .quick, callId: "q1", query: "weather Leeds"),
                                           ResultDelivery(kind: .research, callId: "r1", query: "trains")])
        XCTAssertTrue(note.hasPrefix(QuickMessage.frame))
        XCTAssertTrue(note.contains("quick_result q1 (\"weather Leeds\") and search_result r1 (\"trains\")"))
        XCTAssertTrue(note.contains("if you already did, say nothing"))
    }
}
