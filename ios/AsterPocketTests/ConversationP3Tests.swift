// P3 unit tests for the conversation's pure logic beyond P6's spec tests:
// VoiceStateDeriver (§4.1 evidence rows, T2), RememberGuard (§8.2 basis guard, T6),
// the async search timeline (§5.10), the extended §8.4 ordering, summaries, the
// card-read-aloud metric and MicGate.syncTrack. Owner: P3.
//
// Hostless: pure sources only. Times are plain seconds. Nothing here says anything about
// the glasses or audio hardware [HW].

import XCTest

final class P3VoiceStateDeriverTests: XCTestCase {
    private func live(_ change: (inout VoiceEvidence) -> Void = { _ in }) -> VoiceEvidence {
        var e = VoiceEvidence()
        e.phase = .live
        e.micGateOpen = true
        e.gateOpenedAt = 100
        e.lastFrameAt = 109.5
        e.channelOpen = true
        e.now = 110
        change(&e)
        return e
    }

    func testOffEndedOfflineReconnecting() {
        XCTAssertEqual(VoiceStateDeriver.derive(VoiceEvidence()).state, .off)
        XCTAssertEqual(VoiceStateDeriver.derive(live { $0.phase = .ended(.folded) }).state, .ended(.folded))
        XCTAssertEqual(VoiceStateDeriver.derive(live { $0.phase = .offline }).state, .offline)
        XCTAssertEqual(VoiceStateDeriver.derive(live { $0.phase = .reconnecting(attempt: 2, of: 3) }).state,
                       .reconnecting(attempt: 2, of: 3))
    }

    func testListeningNeedsFreshFrames() {
        XCTAssertEqual(VoiceStateDeriver.derive(live()).state, .listening)
        let stale = VoiceStateDeriver.derive(live { $0.lastFrameAt = 107.9 })
        XCTAssertTrue(stale.micFrameStale, "T2: no frame for > 2 s is Mic lost, never Listening")
        // Before the first frame, the 5 s buffer applies from the gate opening.
        XCTAssertFalse(VoiceStateDeriver.derive(live { $0.lastFrameAt = nil; $0.now = 104 }).micFrameStale)
        XCTAssertTrue(VoiceStateDeriver.derive(live { $0.lastFrameAt = nil; $0.now = 105.1 }).micFrameStale)
        // A frame from before this opening does not count.
        XCTAssertTrue(VoiceStateDeriver.derive(live { $0.lastFrameAt = 50; $0.now = 106 }).micFrameStale)
        // C2 (glasses Speech text) has no frame clock.
        XCTAssertFalse(VoiceStateDeriver.derive(live { $0.frameClockApplies = false; $0.lastFrameAt = nil; $0.now = 500 }).micFrameStale)
    }

    func testMicClosedIsPausedOrStandby() {
        let paused = live { $0.micGateOpen = false; $0.closedAs = .paused(.userPinch); $0.asterSpeaking = true }
        XCTAssertEqual(VoiceStateDeriver.derive(paused).state, .paused(.userPinch),
                       "a late result spoken with the mic closed keeps Mic off")
        XCTAssertEqual(VoiceStateDeriver.derive(live { $0.micGateOpen = false; $0.closedAs = .standby }).state, .standby)
    }

    func testSpeakingComesFromThePlayerQueue() {
        XCTAssertEqual(VoiceStateDeriver.derive(live { $0.asterSpeaking = true; $0.wearerSpeaking = true }).state, .speaking)
    }

    func testThinkingHysteresisAndWithdrawal() {
        XCTAssertEqual(VoiceStateDeriver.derive(live { $0.awaitingReplySince = 109.7 }).state, .listening, "< 400 ms: no flicker")
        XCTAssertEqual(VoiceStateDeriver.derive(live { $0.awaitingReplySince = 109.6 }).state, .thinking)
        XCTAssertEqual(VoiceStateDeriver.derive(live { $0.awaitingReplySince = 100; $0.thinkingWithdrawn = true }).state,
                       .listening, "wait_for_user withdraws THINKING")
        XCTAssertEqual(VoiceStateDeriver.derive(live { $0.wearerSpeaking = true }).state, .hearing)
    }

    func testWorkingBetween700msAndHandBack() {
        func at(_ age: Double) -> VoiceState {
            VoiceStateDeriver.derive(live { $0.toolPendingSince = 110 - age; $0.toolTopic = "train times" }).state
        }
        XCTAssertEqual(at(0.5), .listening)
        XCTAssertEqual(at(0.7), .working(topic: "train times"))
        XCTAssertEqual(at(9.9), .working(topic: "train times"))
        XCTAssertEqual(at(10), .listening, "the 10 s hand-back replaces the card with the rail")
    }

    func testColdStartBufferThenReconnecting() {
        var e = VoiceEvidence()
        e.phase = .connecting(startedAt: 0)
        e.closedAs = .paused(.userPinch)
        XCTAssertEqual(VoiceStateDeriver.derive(e).state, .paused(.userPinch), "rotation while paused stays PAUSED")
        e.gateOpensOnConnect = true
        e.now = 4.9
        XCTAssertEqual(VoiceStateDeriver.derive(e).state, .connecting)
        e.now = 5
        let late = VoiceStateDeriver.derive(e)
        // Patch M2 K8 (audit C6): a slow cold start stays Connecting (it never connected); late is flagged.
        XCTAssertEqual(late.state, .connecting)
        XCTAssertTrue(late.coldStartLate)
        // Warm Talk with the channel not yet open: same 5 s buffer.
        XCTAssertEqual(VoiceStateDeriver.derive(live { $0.channelOpen = false; $0.now = 103 }).state, .connecting)
        XCTAssertEqual(VoiceStateDeriver.derive(live { $0.channelOpen = false; $0.now = 106; $0.lastFrameAt = 105.9 }).state,
                       .reconnecting(attempt: 1, of: 3))
    }
}

final class P3RememberGuardTests: XCTestCase {
    func testUserAskedNeedsSaveIntentInAFreshUtterance() {
        let book = OfferBook()
        XCTAssertEqual(RememberGuard.evaluate(fact: "Locker 214", basis: "user_asked", offerId: nil,
                                              latestUtterance: "remember my locker is 214", utteranceIsFresh: true,
                                              offers: book, now: 0),
                       .save(fact: "Locker 214", consumedOfferId: nil))
        XCTAssertEqual(RememberGuard.evaluate(fact: "Locker 214", basis: "user_asked", offerId: nil,
                                              latestUtterance: "my locker is 214", utteranceIsFresh: true, offers: book, now: 0),
                       .offer(fact: "Locker 214"), "no save intent: downgraded to an offer")
        XCTAssertEqual(RememberGuard.evaluate(fact: "Locker 214", basis: "user_asked", offerId: nil,
                                              latestUtterance: "remember my locker is 214", utteranceIsFresh: false,
                                              offers: book, now: 0),
                       .offer(fact: "Locker 214"), "an utterance older than injected text does not count")
        XCTAssertEqual(RememberGuard.evaluate(fact: "x", basis: nil, offerId: nil, latestUtterance: "save it",
                                              utteranceIsFresh: true, offers: book, now: 0), .offer(fact: "x"))
    }

    func testUserAgreedStoresTheOfferedTextNotTheModelsWording() {
        var book = OfferBook()
        book.open(id: "o1", fact: "Sam's flat is 4B", now: 0)
        XCTAssertEqual(RememberGuard.evaluate(fact: "Sam lives in flat 4B", basis: "user_agreed", offerId: "o1",
                                              latestUtterance: "yes", utteranceIsFresh: true, offers: book, now: 12),
                       .save(fact: "Sam's flat is 4B", consumedOfferId: "o1"), "T6: the exact text the wearer saw")
        XCTAssertEqual(RememberGuard.evaluate(fact: "Sam's flat is 4B", basis: "user_agreed", offerId: "o1",
                                              latestUtterance: "yes", utteranceIsFresh: true, offers: book, now: 31),
                       .offer(fact: "Sam's flat is 4B"), "the spoken yes is valid for 30 s")
        XCTAssertEqual(RememberGuard.evaluate(fact: "Sam's flat is 4B", basis: "user_agreed", offerId: "o1",
                                              latestUtterance: "no thanks", utteranceIsFresh: true, offers: book, now: 3),
                       .offer(fact: "Sam's flat is 4B"))
        XCTAssertEqual(RememberGuard.evaluate(fact: "Sam's flat is 4B", basis: "user_agreed", offerId: "o9",
                                              latestUtterance: "yes", utteranceIsFresh: true, offers: book, now: 3),
                       .offer(fact: "Sam's flat is 4B"), "unknown offer id")
    }

    func testYesAndSaveIntentHeuristics() {
        for yes in ["yes", "Yeah.", "sure", "yes please", "go ahead", "save it", "OK"] {
            XCTAssertTrue(VoiceCommandParser.isYes(yes), yes)
        }
        for notYes in ["no", "yes but not now", "not really", "don't", "yesterday was nice"] {
            XCTAssertFalse(VoiceCommandParser.isYes(notYes), notYes)
        }
        for save in ["remember my locker is 214", "save that", "make a note: milk", "don't let me forget the keys",
                     "note that down", "keep that in mind"] {
            XCTAssertTrue(VoiceCommandParser.looksLikeSaveRequest(save), save)
        }
        for notSave in ["do you remember my locker?", "what do you remember about Sam", "what time is it"] {
            XCTAssertFalse(VoiceCommandParser.looksLikeSaveRequest(notSave), notSave)
        }
    }

    func testOfferBookLatestAndExpiry() {
        var book = OfferBook()
        book.open(id: "o1", fact: "a", now: 0)
        book.open(id: "o2", fact: "b", now: 5)
        XCTAssertEqual(book.latestId, "o2")
        book.expire(now: 31)
        XCTAssertNil(book.acceptable(id: "o1", now: 31))
        XCTAssertEqual(book.acceptable(id: "o2", now: 31), "b")
        book.consume(id: "o2")
        XCTAssertNil(book.latestId)
    }
}

final class P3OrderingAndTimelineTests: XCTestCase {
    private let sent = LensToolResult(sent: true, cardId: "c", trimmed: [], correctedHero: nil, reason: nil)

    func testAsyncSearchBranch() {
        XCTAssertEqual(ResponseOrdering.decide(responseHadAudio: true, onlyWaitForUser: false, cardResults: [],
                                               searchStarted: true, otherToolNeedsAnswer: false), .silent,
                       "the preamble was already spoken")
        XCTAssertEqual(ResponseOrdering.decide(responseHadAudio: false, onlyWaitForUser: false, cardResults: [],
                                               searchStarted: true, otherToolNeedsAnswer: false), .create,
                       "no audio: create so a preamble gets spoken")
    }

    func testMemoryToolsNeedAnAnswerAndDuplicatesNeedNoRepair() {
        XCTAssertEqual(ResponseOrdering.decide(responseHadAudio: true, onlyWaitForUser: false, cardResults: [],
                                               searchStarted: false, otherToolNeedsAnswer: true), .create,
                       "remember/recall/forget results must be spoken (\"Saved.\")")
        XCTAssertEqual(ResponseOrdering.decide(responseHadAudio: true, onlyWaitForUser: false,
                                               cardResults: [.notSent(.duplicate)]), .silent,
                       "a duplicate card is already on the lens")
        let decision = ResponseOrdering.decide(responseHadAudio: false, onlyWaitForUser: false, cardResults: [sent])
        XCTAssertTrue(ResponseOrdering.isCardOnly(decision, responseHadAudio: false, cardResults: [sent], otherToolNeedsAnswer: false))
        XCTAssertFalse(ResponseOrdering.isCardOnly(.silent, responseHadAudio: true, cardResults: [sent], otherToolNeedsAnswer: false))
    }

    func testSearchTimeline() {
        var t = SearchTimeline(startedAt: 0)
        XCTAssertFalse(t.isWorking(now: 0.6))
        XCTAssertTrue(t.isWorking(now: 0.7))
        XCTAssertEqual(t.due(now: 9.9), .none)
        XCTAssertEqual(t.due(now: 10), .handBack)
        XCTAssertEqual(t.due(now: 11), .none, "the hand-back is said once")
        XCTAssertFalse(t.isWorking(now: 10))
        XCTAssertEqual(t.due(now: 54.9), .none)
        XCTAssertEqual(t.due(now: 55), .timeout, "T7: every search reaches a terminal state")
        XCTAssertEqual(t.due(now: 60), .none)
    }
}

final class P3ContextAndSummaryTests: XCTestCase {
    func testUnitsAndTimeLines() {
        XCTAssertEqual(ConversationContext.unitsLine(locale: Locale(identifier: "en_GB"), uses24Hour: true),
                       "Units: °C, £, miles, 24 h.")
        XCTAssertEqual(ConversationContext.unitsLine(locale: Locale(identifier: "en_US"), uses24Hour: false),
                       "Units: °F, $, miles, 12 h.")
        XCTAssertEqual(ConversationContext.unitsLine(locale: Locale(identifier: "de_DE"), uses24Hour: true),
                       "Units: °C, €, km, 24 h.")
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        XCTAssertEqual(ConversationContext.timeLine(date, timeZone: TimeZone(identifier: "UTC")!), "Mon 21 Sep 14:13")
    }

    func testMemoryLineAndBudgetDropOrder() {
        let line = ConversationContext.memoryLine(id: "m_17", fact: "Sam's flat is 4B",
                                                  savedAt: Date(timeIntervalSince1970: 1_790_000_000),
                                                  timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(line, "m_17 \"Sam's flat is 4B\" (saved 2026-09-21)")
        var ctx = ConversationContext(now: Date(), timeZone: TimeZone(identifier: "UTC")!, unitsLine: "Units: °C, £, km, 24 h.",
                                      nearCity: nil, lensLine: "Lens: on.", micLine: "Mic: glasses.", lensShows: nil,
                                      pending: "search \"x\" — running 3 s.", memoryLines: [line],
                                      background: String(repeating: "long background ", count: 40), modeLine: "default")
        let text = ctx.render()
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(text), ConversationContext.tokenBudget)
        XCTAssertFalse(text.contains("Background"), "background is dropped first")
        XCTAssertTrue(text.contains("m_17"), "memory survives when the budget allows")
        XCTAssertTrue(text.contains("Pending: "))
        ctx.background = nil
        XCTAssertTrue(ctx.render().contains("Lens: on. Mic: glasses."))
    }

    func testCarryOverIsFramedBoundedAndMentionsACancelledSearch() {
        let lines = (1...40).map { ConversationSummary.Line(fromWearer: $0 % 2 == 1, text: "line \($0) " + String(repeating: "x", count: 100)) }
        let text = ConversationSummary.carryOver(topic: "Trains to Leeds", lines: lines, lensShows: nil, cancelledSearch: "trains leeds")
        XCTAssertLessThanOrEqual(text.count, ConversationSummary.maxCharacters)
        XCTAssertTrue(text.hasPrefix("[Summary of this conversation"), "framed as context, not the wearer's words")
        XCTAssertTrue(text.contains("line 40"), "the newest lines are kept")
        XCTAssertTrue(text.contains("cancelled"))
        XCTAssertEqual(ConversationSummary.background(topic: nil, lines: lines), String(lines[38].text.prefix(60)))
    }

    func testCardReadAloudMetric() {
        XCTAssertTrue(CardText.readAloud(cardLines: ["07:40 · £32 · 2h10 direct"], spoken: "The 07:40 is £32, 2h10 direct."))
        XCTAssertFalse(CardText.readAloud(cardLines: ["07:40 · £32 · 2h10 direct"], spoken: "The cheapest is the middle one."))
        XCTAssertFalse(CardText.readAloud(cardLines: ["£24"], spoken: "It's £24."), "a short hero is meant to be said")
        XCTAssertEqual(CardText.lines(of: .memory(header: .saved, fact: "Locker 214", meta: "Undo for 8 s")), ["Locker 214"])
    }
}

@MainActor
final class P3MicGateSyncTests: XCTestCase {
    func testSyncTrackReappliesWithoutEarcon() {
        let track = P3Track(), cues = P3Cues()
        let gate = MicGate(track: track, earcons: cues)
        var changes = 0
        gate.onChange = { _, _ in changes += 1 }
        track.captureEnabled = true          // a new call created an enabled track
        gate.syncTrack()
        XCTAssertFalse(track.captureEnabled, "closed gate: the new track is disabled")
        gate.open(.userTalk)
        track.captureEnabled = false         // reconnect replaced the track
        gate.syncTrack()
        XCTAssertTrue(track.captureEnabled)
        XCTAssertEqual(cues.played, [.micOpen], "no earcon for a resync")
        XCTAssertEqual(changes, 1)
    }
}

@MainActor
private final class P3Track: CaptureTrackControl {
    var captureEnabled = false
    func setCaptureEnabled(_ enabled: Bool) { captureEnabled = enabled }
}

@MainActor
private final class P3Cues: EarconPlaying {
    private(set) var played: [Earcon] = []
    func play(_ earcon: Earcon) { played.append(earcon) }
    func playFaultClose() { played.append(.micClose); played.append(.problem) }
}
