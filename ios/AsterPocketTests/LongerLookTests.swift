// Build B package T (BUILD_B_PLAN §3.3.1, gap K1): the longer look's phone-side words and limits. The
// route call itself (AsterAPI.longerLook, its 22 s deadline and the 25 s old-server fallback) is app-only
// and build-checked; the backend side is tested in backend/tests/test_longer_look.py. Pure.

import XCTest

final class LongerLookTests: XCTestCase {
    private let result = QuickSearchResult(answer: "Off-peak return £28.60 on LNER.", facts: ["£28.60"], unsure: false,
                                           sources: [], live: false, searched: true, model: "gpt-6-luna", serviceTier: nil,
                                           elapsedMs: 9000)

    func testLimitsAreSecondsNeverMinutes() {
        XCTAssertEqual(TaskLimits.longerLookServerBudget, 18)
        XCTAssertEqual(TaskLimits.longerLookPhoneDeadline, 22)
        XCTAssertEqual(TaskLimits.longerLookMaxSearches, 3)
        XCTAssertLessThan(TaskLimits.longerLookPhoneDeadline, 30)
    }

    func testResultIsLabelledAndNumbered() {
        let text = QuickMessage.result(callId: "call_1", query: "trains Leeds", result: result, cardText: "£28.60",
                                       movedOn: false, label: "longer_look_result", number: 2)
        XCTAssertTrue(text.hasPrefix(QuickMessage.frame + "longer_look_result call_1 (task 2) for your search"))
        XCTAssertTrue(text.contains("<<<\nOff-peak return £28.60 on LNER.\n>>>"))
        // Build A's text is unchanged without the new arguments.
        let plain = QuickMessage.result(callId: "call_1", query: "trains Leeds", result: result, cardText: nil, movedOn: false)
        XCTAssertTrue(plain.hasPrefix(QuickMessage.frame + "quick_result call_1 for your search"))
    }

    func testFailureAndTimeoutNeverOfferResearchAgain() {
        let failure = QuickMessage.longerFailure(callId: "c", query: "q", code: "upstream_error")
        XCTAssertTrue(failure.contains("That search didn't work. Try again?"))
        XCTAssertFalse(failure.contains("research it"))
        XCTAssertFalse(QuickMessage.longerTimeoutLine.contains("research"))
        XCTAssertTrue(QuickMessage.longerTimedOut(callId: "c", query: "q").contains("did not finish in time"))
    }

    func testPromotionNoteSaysLongerLook() {
        XCTAssertTrue(QuickMessage.promoted(callId: "c", query: "q", longer: true).contains("a longer look (same task)"))
        XCTAssertTrue(QuickMessage.promoted(callId: "c", query: "q").contains("being researched"), "flag off: Build A text")
    }

    func testCancelledNoteNamesTheTask() {
        XCTAssertTrue(QuickMessage.cancelled(query: "trains", number: 3).contains("cancelled task 3, the check"))
    }
}
