// Wave 2 fast answers TF-1 (docs/wave2/fast-answers-design.md critique A8; plan step TF-1): the thinking ack's rule,
// hostless (`LookupEarcons`, pure). The wiring is driven in FastAnswersHostTests through the real controller and router
// (testToolFirstAckOncePerLookup, testNoAckAfterResultChime, testNoAckAfterAResultCreateWithoutAChime,
// testALaterLookupKeepsItsAck and, for the follow-up's waits, testNoAckWhileTheAnswersCardIsOnItsWay,
// testNoAckBeforeTheRouterRunsALateCall, testAnEarlierLookupNeverHoldsALaterTurnsAck and
// testTheWaitIsForTheLookupCallsOwnResponse) and pinned in FastAnswersWiringTests (every result chime the router plays
// is noted). Synthetic times only.

import XCTest

final class LookupEarconsTests: XCTestCase {
    /// His speech ended at 100 s: the ack's reference (`awaitingReplySince`).
    private let ended = 100.0

    /// The ack may play only while nothing has answered the turn: no result chime and no create carrying a result at or
    /// after his end of speech. Either one alone stops it: r2's create gate can hold the create back after the chime (a
    /// phone line in flight), and a create can carry a result with no chime of its own (a redelivery). Earlier ones were
    /// an earlier turn's.
    func testAckOnlyBeforeAResultEarconOrCreate() {
        XCTAssertTrue(allowed(earcon: nil, create: nil), "nothing has answered yet: a miss keeps its ack")
        XCTAssertTrue(allowed(earcon: 97.5, create: 97.6), "an earlier turn's chime and create")
        XCTAssertFalse(allowed(earcon: 101.05, create: 101.05), "an answer in hand: its chime and its create before 1.2 s")
        XCTAssertFalse(allowed(earcon: 101.05, create: nil), "the chime played and its create is held back")
        XCTAssertFalse(allowed(earcon: 101.05, create: 97.6), "the chime played; the create is an earlier turn's")
        XCTAssertFalse(allowed(earcon: nil, create: 101.1), "a create carrying a result with no chime of its own")
        XCTAssertFalse(allowed(earcon: 97.5, create: 101.1), "an earlier chime, its create sent after his speech ended")
        XCTAssertFalse(allowed(earcon: ended, create: nil), "a chime at his end of speech is this turn's")
        XCTAssertFalse(allowed(earcon: nil, create: ended), "so is a create")
        XCTAssertTrue(allowed(earcon: ended - 0.001, create: ended - 0.001), "just before it is not")
    }

    /// TF-1 follow-up: an answer can be on its way before its chime or its create is noted, and the ack waits meanwhile
    /// (the rule is read again at the next tick): while a result delivery runs (a lens-first card is sent before its
    /// chime), and while the turn's lookup call is not run yet (an answer in hand would land the moment it runs).
    /// Either alone is enough, an earlier turn's times change nothing, and with neither the rule is TF-1's.
    func testAckWaitsWhileAnAnswerMayBeOnItsWay() {
        XCTAssertFalse(allowed(earcon: nil, create: nil, deliveryRunning: true), "a delivery runs: its card, then its chime")
        XCTAssertFalse(allowed(earcon: nil, create: nil, lookupCallPending: true), "the lookup call is not run yet")
        XCTAssertFalse(allowed(earcon: 97.5, create: 97.6, deliveryRunning: true), "an earlier turn's times release nothing")
        XCTAssertFalse(allowed(earcon: 97.5, create: 97.6, lookupCallPending: true), "nor here")
        XCTAssertFalse(allowed(earcon: nil, create: nil, deliveryRunning: true, lookupCallPending: true), "both")
        XCTAssertTrue(allowed(earcon: 97.5, create: 97.6, deliveryRunning: false, lookupCallPending: false),
                      "with neither, a miss keeps its ack")
        XCTAssertFalse(allowed(earcon: 101.05, create: nil, deliveryRunning: false, lookupCallPending: false),
                       "and a chime noted still stops it")
    }

    /// The `fast_ack_skipped` line's code (TF-1 follow-up): this turn's result chime, else this turn's result create;
    /// nil while neither has happened (a wait is no skip) or both were an earlier turn's. The codes are pinned.
    func testSkipNamesWhatStoppedTheAck() {
        XCTAssertEqual(skip(earcon: 101.05, create: 101.05), .resultChime, "its chime and its create: the chime")
        XCTAssertEqual(skip(earcon: 101.05, create: nil), .resultChime, "the chime, its create held back")
        XCTAssertEqual(skip(earcon: 101.05, create: 97.6), .resultChime, "the chime; the create is an earlier turn's")
        XCTAssertEqual(skip(earcon: 97.5, create: 101.1), .resultCreate, "a create with no chime of its own")
        XCTAssertEqual(skip(earcon: nil, create: ended), .resultCreate, "a create at his end of speech is this turn's")
        XCTAssertNil(skip(earcon: 97.5, create: 97.6), "an earlier turn's chime and create")
        XCTAssertNil(skip(earcon: nil, create: nil), "nothing yet")
        XCTAssertEqual(LookupEarcons.Skip.allCases.map(\.rawValue), ["result_chime", "result_create"])
    }

    private func skip(earcon: Double?, create: Double?) -> LookupEarcons.Skip? {
        LookupEarcons.skip(endOfSpeech: ended, lastResultEarconAt: earcon, lastResultCreateAt: create)
    }

    private func allowed(earcon: Double?, create: Double?, deliveryRunning: Bool = false,
                         lookupCallPending: Bool = false) -> Bool {
        LookupEarcons.ackAllowed(endOfSpeech: ended, lastResultEarconAt: earcon, lastResultCreateAt: create,
                                 deliveryRunning: deliveryRunning, lookupCallPending: lookupCallPending)
    }
}
