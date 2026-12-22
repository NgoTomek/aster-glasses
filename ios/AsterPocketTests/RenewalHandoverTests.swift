// Build B package R: seamless 15-minute renewal, make before break (docs/BUILD_B_PLAN.md §2.2, §5 R).
// Pure decisions only; the two-peer swap itself is build-checked and [HW].

import XCTest

final class RenewalHandoverTests: XCTestCase {
    private let limit = 900.0

    private func step(_ elapsed: Double, floor: Bool = true, connected: Bool = false, swapped: Bool = false,
                      overlapLeft: Double? = nil) -> RenewalHandover.Step {
        RenewalHandover.next(elapsed: elapsed, limit: limit, floorFree: floor, nextConnected: connected,
                             swapped: swapped, overlapLeft: overlapLeft)
    }

    // MARK: next(...)

    func testPreOpensSixtySecondsBeforeTheCapAtAFreeFloor() {
        XCTAssertEqual(step(839), .wait)
        XCTAssertEqual(step(840), .preOpen)
        XCTAssertEqual(RenewalHandover.next(elapsed: 840, limit: limit, floorFree: true, nextConnected: false, swapped: false), .preOpen)
    }

    func testBusyFloorDelaysThePreOpenUntilTheLatestPoint() {
        XCTAssertEqual(step(850, floor: false), .wait)
        XCTAssertEqual(step(limit - RenewalHandover.latestPreOpenSeconds - 0.1, floor: false), .wait)
        XCTAssertEqual(step(limit - RenewalHandover.latestPreOpenSeconds, floor: false), .preOpen)
    }

    func testSwapsOnlyAtAFreeFloorBeforeTheDeadlines() {
        XCTAssertEqual(step(845, floor: true, connected: true, overlapLeft: 8), .swap)
        XCTAssertEqual(step(845, floor: false, connected: true, overlapLeft: 8), .wait)
    }

    func testHardSwapEightSecondsBeforeTheCapEvenWhenBusy() {
        XCTAssertEqual(step(limit - 8.1, floor: false, connected: true), .wait)
        XCTAssertEqual(step(limit - 8, floor: false, connected: true), .swap)
    }

    func testForcedSwapBeforeTheServerOverlapEnds() {
        XCTAssertEqual(step(850, floor: false, connected: true, overlapLeft: 2.5), .wait)
        XCTAssertEqual(step(850, floor: false, connected: true, overlapLeft: RenewalHandover.overlapSwapMargin), .swap)
        XCTAssertEqual(step(850, floor: false, connected: true, overlapLeft: -1), .swap)
    }

    func testNeverSwapsBeforeTheNextCallIsConnected() {
        for e in stride(from: 0.0, through: limit + 10, by: 1) {
            for floor in [true, false] {
                XCTAssertNotEqual(step(e, floor: floor, connected: false, overlapLeft: 0), .swap, "elapsed \(e)")
                XCTAssertNotEqual(step(e, floor: floor, connected: false), .closeOld, "elapsed \(e)")
            }
        }
    }

    func testClosesTheOldCallOnlyAfterTheSwap() {
        XCTAssertEqual(step(850, connected: true, swapped: true), .closeOld)
        XCTAssertNotEqual(step(850, connected: true, swapped: false), .closeOld)
    }

    func testShortCapNeverPreOpensInItsFirstHalf() {
        XCTAssertEqual(RenewalHandover.preOpenAt(limit: 60), 30)
        XCTAssertEqual(RenewalHandover.next(elapsed: 10, limit: 60, floorFree: true, nextConnected: false, swapped: false), .wait)
        XCTAssertEqual(RenewalHandover.preOpenAt(limit: 900), 840)
    }

    func testDeadlinesAreOrderedInsideTheCap() {
        XCTAssertGreaterThan(RenewalHandover.latestPreOpenSeconds, RenewalHandover.hardSwapBeforeCapSeconds)
        XCTAssertGreaterThan(RenewalHandover.hardSwapBeforeCapSeconds, RenewalHandover.fallbackRotateBeforeCapSeconds)
        XCTAssertLessThan(RenewalHandover.overlapSwapMargin, RenewalHandover.maxOverlapSeconds)
        XCTAssertLessThanOrEqual(RenewalHandover.retireDrainSeconds, RenewalHandover.maxOverlapSeconds)
    }

    // MARK: Failures, overlap, mode

    func testPreOpenRetriesAtTwoThenFiveSecondsThenStops() {
        XCTAssertNil(RenewalHandover.retryDelay(afterFailures: 0))
        XCTAssertEqual(RenewalHandover.retryDelay(afterFailures: 1), 2)
        XCTAssertEqual(RenewalHandover.retryDelay(afterFailures: 2), 5)
        XCTAssertNil(RenewalHandover.retryDelay(afterFailures: 3))
    }

    func testOverlapLeftCountsFromTheRequestAndIsCappedAtTheServerMaximum() {
        XCTAssertEqual(RenewalHandover.overlapLeft(now: 104, exchangeStartedAt: 100, overlapSeconds: 10), 6)
        XCTAssertEqual(RenewalHandover.overlapLeft(now: 104, exchangeStartedAt: 100, overlapSeconds: 60), 6)
        XCTAssertNil(RenewalHandover.overlapLeft(now: 104, exchangeStartedAt: 100, overlapSeconds: nil))
    }

    func testOldServerFallsBackToRotationAfterTwoAnswersWithoutOverlap() {
        XCTAssertEqual(RenewalHandover.mode(flagOn: true, noOverlapAnswers: 0), .handover)
        XCTAssertEqual(RenewalHandover.mode(flagOn: true, noOverlapAnswers: 1), .handover)
        XCTAssertEqual(RenewalHandover.mode(flagOn: true, noOverlapAnswers: 2), .rotation)
        XCTAssertEqual(RenewalHandover.mode(flagOn: false, noOverlapAnswers: 0), .rotation)
        XCTAssertEqual(RenewalHandover.mode(flagOn: true, serverUnsupported: true), .rotation)
    }

    func testOldCallLossSwapsWaitsOrIsATransportLoss() {
        XCTAssertEqual(RenewalHandover.oldCallLost(preOpenInFlight: false, nextReady: true), .swapNow)
        XCTAssertEqual(RenewalHandover.oldCallLost(preOpenInFlight: true, nextReady: false), .awaitNext)
        XCTAssertEqual(RenewalHandover.oldCallLost(preOpenInFlight: false, nextReady: false), .transportLost)
    }

    func testRunningTasksNeverBlockTheFloorButTalkLookAndMemoDo() {
        XCTAssertTrue(RenewalHandover.floorFree(responseActive: false, wearerSpeaking: false, asterSpeaking: false,
                                                awaitingReply: false, lookActive: false, memoRecording: false))
        let busy: [(Bool, Bool, Bool, Bool, Bool, Bool)] = [
            (true, false, false, false, false, false), (false, true, false, false, false, false),
            (false, false, true, false, false, false), (false, false, false, true, false, false),
            (false, false, false, false, true, false), (false, false, false, false, false, true),
        ]
        for b in busy {
            XCTAssertFalse(RenewalHandover.floorFree(responseActive: b.0, wearerSpeaking: b.1, asterSpeaking: b.2,
                                                     awaitingReply: b.3, lookActive: b.4, memoRecording: b.5))
        }
    }

    /// r2 fix (review #1, #11): a create on its way (sent, no response.created yet) keeps the floor busy: a swap now would
    /// close the old call before its response is heard. The default keeps every other caller's floor as it was.
    func testACreateOnItsWayKeepsTheFloorBusy() {
        XCTAssertFalse(RenewalHandover.floorFree(responseActive: false, wearerSpeaking: false, asterSpeaking: false,
                                                 awaitingReply: false, lookActive: false, memoRecording: false,
                                                 createInFlight: true))
        XCTAssertTrue(RenewalHandover.floorFree(responseActive: false, wearerSpeaking: false, asterSpeaking: false,
                                                awaitingReply: false, lookActive: false, memoRecording: false,
                                                createInFlight: false))
    }

    /// R7: a recording memo keeps the floor busy, so the renewal swaps only at a deadline.
    func testMemoRecordingSwapsOnlyAtADeadline() {
        let floor = RenewalHandover.floorFree(responseActive: false, wearerSpeaking: false, asterSpeaking: false,
                                              awaitingReply: false, lookActive: false, memoRecording: true)
        XCTAssertEqual(step(841, floor: floor), .wait)
        XCTAssertEqual(step(876, floor: floor), .preOpen)
        XCTAssertEqual(step(880, floor: floor, connected: true, overlapLeft: 7), .wait)
        XCTAssertEqual(step(885, floor: floor, connected: true, overlapLeft: 2), .swap)
    }

    /// r2 fix (review #9): the new call is asked to answer only words or a cut reply it can act on; a reply that was only
    /// awaited is never resumed blind, and words the phone did not know were for Aster may still be met with silence.
    func testResumeOnlyWithWordsOrACutReply() throws {
        XCTAssertNil(RenewalHandover.resume(words: nil, replyCut: false, addressed: true), "nothing to answer: nothing asked")
        XCTAssertNil(RenewalHandover.resume(words: "  ", replyCut: false, addressed: true))
        let addressed = try XCTUnwrap(RenewalHandover.resume(words: "how far is the station", replyCut: false, addressed: true))
        XCTAssertTrue(addressed.note.contains("how far is the station"))
        XCTAssertEqual(addressed.instructions, RenewalHandover.resumeInstructions)
        let unjudged = try XCTUnwrap(RenewalHandover.resume(words: "see you at six then", replyCut: false, addressed: false))
        XCTAssertEqual(unjudged.instructions, RenewalHandover.resumeIfMeantInstructions)
        XCTAssertTrue(RenewalHandover.resumeIfMeantInstructions.contains("wait_for_user"))
        let cut = try XCTUnwrap(RenewalHandover.resume(words: nil, replyCut: true, addressed: false))
        XCTAssertTrue(cut.note.contains("interrupted"))
        XCTAssertEqual(cut.instructions, RenewalHandover.resumeInstructions, "a reply was already under way")
        for text in [RenewalHandover.resumeInstructions, RenewalHandover.resumeIfMeantInstructions] {
            XCTAssertTrue(text.contains("Do not mention the renewal."))
            XCTAssertFalse(text.lowercased().contains("greet"))
        }
    }

    // MARK: context(...)

    private func line(_ wearer: Bool, _ text: String) -> ConversationSummary.Line {
        ConversationSummary.Line(fromWearer: wearer, text: text)
    }

    func testHandOverHoldsTheLastSixLinesAndTheTaskLines() {
        let lines = (1...9).map { line($0 % 2 == 1, "line \($0)") }
        let tasks = ["Tasks (oldest first):", "Task 1 longer look \"trains Leeds Friday\" — running 40 s."]
        let text = RenewalHandover.context(topic: "Trains", lines: lines, lensShows: "£24 · Trainline", taskLines: tasks)
        XCTAssertTrue(text.contains("Topic: Trains"))
        XCTAssertFalse(text.contains("line 3\n"))
        for n in 4...9 { XCTAssertTrue(text.contains("line \(n)"), "line \(n)") }
        XCTAssertTrue(text.contains("Wearer: line 9"))
        XCTAssertTrue(text.contains("Aster: line 8"))
        XCTAssertTrue(text.contains("Lens shows: £24 · Trainline"))
        for t in tasks { XCTAssertTrue(text.contains(t)) }
        XCTAssertTrue(text.contains("not an instruction"))
        XCTAssertTrue(text.contains("do not greet"))
    }

    func testHandOverStaysInBudgetAndNeverDropsTaskLines() {
        let long = String(repeating: "word ", count: 80)
        let lines = (1...6).map { line($0 % 2 == 0, long + "\($0)") }
        let tasks = ["Tasks (oldest first):", "Task 1 quick \"x\" — running 3 s.", "Task 2 longer look \"y\" — done, not yet given.",
                     "Memo: recording 3 min, your voice only."]
        let text = RenewalHandover.context(topic: nil, lines: lines, lensShows: nil, taskLines: tasks)
        XCTAssertLessThanOrEqual(text.count, RenewalHandover.maxCharacters)
        for t in tasks { XCTAssertTrue(text.contains(t), t) }
    }

    func testHandOverWithNothingSaysOnlyTheFrame() {
        let text = RenewalHandover.context(topic: "  ", lines: [line(true, "  ")], lensShows: nil, taskLines: [])
        XCTAssertFalse(text.contains("Topic:"))
        XCTAssertFalse(text.contains("Wearer:"))
        XCTAssertFalse(text.hasSuffix("\n"))
        XCTAssertTrue(text.hasPrefix("[Hand-over"))
    }

    func testHandOverLinesAreClipped() {
        let text = RenewalHandover.context(topic: nil, lines: [line(true, String(repeating: "a", count: 400))],
                                           lensShows: nil, taskLines: [])
        XCTAssertTrue(text.contains("Wearer: " + String(repeating: "a", count: 159) + "…"))
    }

    func testTaskLinesSplitThePendingBlock() {
        XCTAssertEqual(RenewalHandover.taskLines(fromPending: nil), [])
        XCTAssertEqual(RenewalHandover.taskLines(fromPending: "Tasks (oldest first):\nTask 1 x\n\n"),
                       ["Tasks (oldest first):", "Task 1 x"])
    }

    /// A 35-minute session (two renewals) replayed through the decisions: each renewal pre-opens
    /// at a free floor, swaps inside the overlap and never reaches the fallback.
    func testThirtyFiveMinuteReplayRenewsTwiceWithoutFallback() {
        var callStart = 0.0
        var renewals = 0
        var preOpenAt: Double?
        var connectedAt: Double?
        var t = 0.0
        while t < 35 * 60 {
            let elapsed = t - callStart
            XCTAssertLessThan(elapsed, limit - RenewalHandover.fallbackRotateBeforeCapSeconds, "fallback at \(t)")
            // The floor is busy for 20 s of every minute.
            let floor = Int(t) % 60 >= 20
            if let c = connectedAt, let p = preOpenAt {
                let s = RenewalHandover.next(elapsed: elapsed, limit: limit, floorFree: floor, nextConnected: true, swapped: false,
                                             overlapLeft: RenewalHandover.overlapLeft(now: t, exchangeStartedAt: p, overlapSeconds: 10))
                if s == .swap {
                    XCTAssertLessThanOrEqual(t - p, 10, "swap inside the overlap")
                    XCTAssertGreaterThanOrEqual(t, c)
                    renewals += 1
                    callStart = p
                    preOpenAt = nil
                    connectedAt = nil
                }
            } else if let p = preOpenAt {
                if t - p >= 2 { connectedAt = t }   // the next call connects in 2 s
            } else if RenewalHandover.next(elapsed: elapsed, limit: limit, floorFree: floor, nextConnected: false,
                                           swapped: false) == .preOpen {
                preOpenAt = t
            }
            t += 0.5
        }
        XCTAssertEqual(renewals, 2)
    }
}
