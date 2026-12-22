// Build B review fixes (2 October 2026): the pure halves of the verified findings. The router, the
// controller and GlassesSession are app-only (not in the hostless bundle); their wiring is build-checked
// and these tests pin the rules they call. Synthetic text only.

import XCTest

@MainActor
final class BuildBReviewFixTests: XCTestCase {
    // MARK: Open / cards for the old-server longer look (findings 1, 2)

    private func result(answer: String = "The Shard is 310 metres tall and opened in 2012.", unsure: Bool = false,
                        research: Bool = false) -> QuickSearchResult {
        var q = QuickSearchResult(answer: answer, facts: research ? [] : ["The Shard is 310 m tall"], unsure: unsure,
                                  sources: [QuickSource(id: "s1", title: "Wikipedia", url: "https://en.wikipedia.org/wiki/The_Shard", feed: nil)],
                                  live: false, searched: true, model: "m", serviceTier: nil, elapsedMs: 900)
        q.viaResearchFallback = research
        return q
    }

    func testFallbackResultGetsTheResearchCard() throws {
        let fallback = QuickSearchParser.fromResearch(answer: "The Shard is 310 metres tall. It opened in 2012.",
                                                      sources: [("Wikipedia", "https://en.wikipedia.org/wiki/The_Shard")],
                                                      model: "m", elapsedMs: 21000)
        XCTAssertNil(QuickAnswerCard.build(for: fallback, context: CardValidationContext()), "the quick card refuses it (unchanged)")
        let built = try XCTUnwrap(QuickAnswerCard.buildAny(for: fallback, query: "how tall is the Shard", context: CardValidationContext()))
        let research = ResearchCard.build(query: "how tall is the Shard", answer: fallback.answer,
                                          sources: [("Wikipedia", "https://en.wikipedia.org/wiki/The_Shard")],
                                          context: CardValidationContext())
        XCTAssertEqual(built, research, "the same card Build A's deliverSearch puts up")
        XCTAssertTrue(built.hasSources)
    }

    func testUnsureResultHasNoCardEitherWay() {
        XCTAssertNil(QuickAnswerCard.buildAny(for: result(unsure: true), query: "x y", context: CardValidationContext()))
        XCTAssertNil(QuickAnswerCard.buildAny(for: result(unsure: true, research: true), query: "x y", context: CardValidationContext()))
    }

    func testOpenIsOfferedOnlyForShowableResults() {
        var b = TaskBoard()
        b = b.apply(.started(id: "a", kind: .longerLook, query: "unsure thing", at: 0, promotedFrom: nil))
        b = b.apply(.finished(id: "a", result: TaskResultRef(key: "a", showable: false), at: 3))
        XCTAssertNil(LensFrameDeriver.panelSecondTarget(b.items), "no Open for a result with no card")
        XCTAssertNil(b.newestOpenable)
        XCTAssertEqual(b.newestUnopened?.id, "a", "still unopened (askable by voice)")
        XCTAssertEqual(TaskCopy.phoneRows(b.items, now: 4).first?.actions, [])
        b = b.apply(.started(id: "b", kind: .quick, query: "shard height", at: 4, promotedFrom: nil))
        b = b.apply(.finished(id: "b", result: TaskResultRef(key: "b"), at: 5))
        XCTAssertEqual(LensFrameDeriver.panelSecondTarget(b.items), .open)
        XCTAssertEqual(b.newestOpenable?.id, "b")
        XCTAssertEqual(TaskResultRef(key: "z").showable, true, "default stays showable")
    }

    // MARK: Longer-look fallback budget (finding 5)

    func testFallbackBudgetCountsThe404RoundTrip() {
        XCTAssertEqual(TaskLimits.longerFallbackBudget(elapsed: 0), 25)
        XCTAssertEqual(TaskLimits.longerFallbackBudget(elapsed: 1.8), 23.2, accuracy: 1e-9)
        XCTAssertEqual(TaskLimits.longerFallbackBudget(elapsed: 30), 1, "never zero")
        XCTAssertEqual(TaskLimits.longerFallbackBudget(elapsed: -2), 25)
        // The router's backstop (26 s from the start) is past the whole budget.
        XCTAssertLessThan(TaskLimits.longerFallbackSeconds, max(TaskLimits.longerLookPhoneDeadline, TaskLimits.longerFallbackSeconds) + 1)
    }

    // MARK: Renewal after an accepted exchange whose next call failed (finding 6)

    func testDoomedDeadlineAndRetryPlan() {
        XCTAssertEqual(RenewalHandover.doomedDeadline(exchangeStartedAt: 100, overlapSeconds: 10), 110)
        XCTAssertEqual(RenewalHandover.doomedDeadline(exchangeStartedAt: 100, overlapSeconds: 30), 110, "capped at the overlap")
        XCTAssertEqual(RenewalHandover.doomedDeadline(exchangeStartedAt: 100, overlapSeconds: nil), 100, "no overlap: hung up now")
        // Exchange at 100 (deadline 110), standby fails at 103: retry at 105 is in time -> wait, then pre-open.
        XCTAssertEqual(RenewalHandover.doomedStep(now: 103, deadline: 110, retryAt: 105), .wait)
        XCTAssertEqual(RenewalHandover.doomedStep(now: 105, deadline: 110, retryAt: 105), .preOpenNow)
        // A retry scheduled too close to the deadline is pulled forward.
        XCTAssertEqual(RenewalHandover.doomedStep(now: 104, deadline: 110, retryAt: 109), .preOpenNow)
        // No retry left: the close-then-open runs at once (not at cap - 5, not after the 20 s interval).
        XCTAssertEqual(RenewalHandover.doomedStep(now: 104, deadline: 110, retryAt: .infinity), .rotateNow)
    }

    // MARK: Forced swap with an unfinished turn (finding 7)

    func testUnfinishedTurnIsHandedOverAndResumedOnce() throws {
        XCTAssertTrue(RenewalHandover.turnUnfinished(awaitingReply: true, responseActive: false, pendingWearerLine: false))
        XCTAssertTrue(RenewalHandover.turnUnfinished(awaitingReply: false, responseActive: true, pendingWearerLine: false))
        XCTAssertTrue(RenewalHandover.turnUnfinished(awaitingReply: false, responseActive: false, pendingWearerLine: true))
        XCTAssertFalse(RenewalHandover.turnUnfinished(awaitingReply: false, responseActive: false, pendingWearerLine: false))
        let note = try XCTUnwrap(RenewalHandover.unfinishedNote(pendingWearerLine: "what time does Pret close", replyInterrupted: true))
        XCTAssertTrue(note.contains("what time does Pret close"))
        XCTAssertTrue(note.contains("interrupted"))
        XCTAssertNil(RenewalHandover.unfinishedNote(pendingWearerLine: "  ", replyInterrupted: false))
        XCTAssertEqual(RenewalHandover.resumeReason, "renewal_resume")
        XCTAssertFalse(RenewalHandover.resumeInstructions.lowercased().contains("greet"))
    }

    // MARK: Voice invocation re-arm (findings 8, 9) and the K6 source (finding 10)

    func testRearmEscalatesWhenStartSucceedsButTheChannelFailsLater() {
        // start() succeeds each time, then an async channelError: the count must climb, not reset.
        var book = VoiceInvocationRearmBook()
        var delays: [Double?] = []
        for _ in 0..<5 {
            // (a successful start does nothing to the book)
            XCTAssertTrue(VoiceInvocationPolicy.rearms(afterError: "channelError"))
            delays.append(book.failed())
        }
        XCTAssertEqual(delays, [2, 5, 15, 30, nil], "then rearm_stopped")
        book.healthy()
        XCTAssertEqual(book.failed(), 2, "a settled stream / LaunchApp starts the backoff over")
        XCTAssertEqual(VoiceInvocationPolicy.settleSeconds, 60)
    }

    func testLinkBackRearmsTheStreamsDevice() {
        XCTAssertTrue(VoiceInvocationPolicy.rearmsOnLinkBack(previousLink: "disconnected", link: "connected", device: "g1",
                                                             streamDevice: "g1", target: "g1"))
        XCTAssertTrue(VoiceInvocationPolicy.rearmsOnLinkBack(previousLink: "disconnected", link: "connected", device: "g1",
                                                             streamDevice: nil, target: "g1"), "a stopped stream re-arms")
        XCTAssertFalse(VoiceInvocationPolicy.rearmsOnLinkBack(previousLink: nil, link: "connected", device: "g1",
                                                              streamDevice: "g1", target: "g1"), "first sighting: the device list handles it")
        XCTAssertFalse(VoiceInvocationPolicy.rearmsOnLinkBack(previousLink: "connected", link: "connected", device: "g1",
                                                              streamDevice: "g1", target: "g1"))
        XCTAssertFalse(VoiceInvocationPolicy.rearmsOnLinkBack(previousLink: "disconnected", link: "connected", device: "g2",
                                                              streamDevice: "g1", target: "g1"))
        XCTAssertFalse(VoiceInvocationPolicy.rearmsOnLinkBack(previousLink: "connected", link: "disconnected", device: "g1",
                                                              streamDevice: "g1", target: "g1"))
    }

    func testALaterDeliberateTalkIsNeverWithdrawn() {
        for later in [TalkSource.lensPinch, .actionButton, .phoneApp, .bandTalk] {
            let plan = VoiceInvocationPolicy.withdrawal(phase: .connecting(startedAt: 0), gateOpen: false, pendingTalk: false,
                                                        talkSource: later)
            XCTAssertEqual(plan.stage, "superseded", later.rawValue)
            XCTAssertFalse(plan.markWithdrawn)
            XCTAssertFalse(plan.clearOpenOnConnect)
            XCTAssertTrue(plan.blocksOpenOnConnect(openGateOnConnect: true, talkWithdrawn: false) == false,
                          "the wearer's own Talk still opens the mic on connect")
        }
        let own = VoiceInvocationPolicy.withdrawal(phase: .connecting(startedAt: 0), gateOpen: false, pendingTalk: false,
                                                   talkSource: .voiceInvocation)
        XCTAssertEqual(own.stage, "connecting")
        XCTAssertTrue(own.markWithdrawn)
    }

    // MARK: Memory (findings 11, 12, 16)

    private func record(_ text: String) -> MemoryRecord {
        let created = Date(timeIntervalSince1970: 1_790_000_000)
        return MemoryRecord(id: UUID(), kind: .fact, text: text, subject: nil, sealedSpans: [], isPrivate: false, pinned: false,
                            personId: nil, place: nil, createdAt: created, updatedAt: created, dateUnknown: false,
                            timeZone: "Europe/London", expiresAt: nil, source: .voiceAsked, consentSurface: .lens, version: 1)
    }

    func testForgetQueryIsKeywordOnly() async {
        let v = MemoryVault()
        let clock = MemoryTestClock()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/London")!
        v.configure(MemoryVault.Dependencies(keys: FakeMemoryKeys(), store: FakeMemoryStore(), backup: nil, workspaceBinding: "ws-r",
                                             defaults: UserDefaults(suiteName: "review-\(UUID().uuidString)")!, calendar: cal,
                                             now: { clock.now }))
        v.embeddings.buildInline = true
        await v.unlock()
        _ = await v.save(MemorySaveRequest(text: "I'm allergic to penicillin", source: .phoneTyped, surface: .phone))
        v.setEmbedder(FakeConceptEmbedder())
        XCTAssertFalse(v.recall(MemoryRecallQuery(text: "amoxicillin")).hits.isEmpty, "the hybrid finds a meaning-only match")
        var forget = MemoryRecallQuery(text: "amoxicillin")
        forget.useEmbeddings = false
        XCTAssertTrue(v.recall(forget).hits.isEmpty, "forget never deletes on a meaning-only guess")
    }

    func testRecallNeverLoadsTheModelOnTheMainActor() {
        final class SlowLoader: MemoryTextEmbedder, @unchecked Sendable {
            let dimension = 6
            var ready = false
            var embeds = 0
            var isReady: Bool { ready }
            func warmUp() {}
            func embed(_ text: String, asQuery: Bool) -> [Float]? { embeds += 1; return MemoryHybrid.normalised([1, 0, 0, 0, 0, 0]) }
        }
        let cache = MemoryEmbeddingCache()
        let e = SlowLoader()
        cache.setEmbedder(e)
        XCTAssertNil(cache.rankVectors(query: "gym", records: []))
        XCTAssertEqual(cache.lastMode, "keyword_empty")
        XCTAssertNil(cache.rankVectors(query: "gym", records: [record("gym locker")]))
        XCTAssertEqual(cache.lastMode, "keyword_loading")
        XCTAssertEqual(e.embeds, 0, "nothing embedded (no load) on the caller's turn")
        e.ready = true
        XCTAssertNotNil(cache.rankVectors(query: "gym", records: [record("gym locker")]))
        XCTAssertEqual(cache.lastMode, "hybrid")
    }

    func testSupersededBatchKeepsStillWantedVectors() {
        let cache = MemoryEmbeddingCache()
        cache.buildInline = true
        cache.setEmbedder(FakeConceptEmbedder())
        let a = record("gym locker"), b = record("wifi password")
        cache.refresh(records: [a, b])
        XCTAssertEqual(cache.count, 2)
        // A late batch from an older generation: vectors whose text is still wanted are kept.
        let c = record("car parked level 3")
        cache.store([(c.id, c.maskedText, [1, 0, 0, 0, 0, 0])], generation: -1, epoch: cache.epoch, missing: 1, ms: 0)
        XCTAssertEqual(cache.count, 2, "not wanted by the latest refresh: dropped")
        cache.refresh(records: [a, b, c])
        XCTAssertEqual(cache.count, 3)
        let before = cache.epoch
        cache.clear()
        cache.refresh(records: [])
        cache.store([(a.id, a.maskedText, [1, 0, 0, 0, 0, 0])], generation: 0, epoch: before, missing: 1, ms: 0)
        XCTAssertEqual(cache.count, 0, "a clear() (lock-down) discards every older batch")
    }
}
