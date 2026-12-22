// s1025 r2 (item 3) through the REAL ToolRouter, ConversationController and LensController: with personal quiet on
// (the founder's default) the quick result and its card start together; the model must not hear "the card is already
// on the lens" before the glasses acknowledged the card, and the "Lens shows" context line must not name it either.
// 25 Oct (boot 7f97f8c2, 11:54:36-11:54:47): the compare card's sends timed out twice and it never reached the lens.
// The display is LensDisplay's Debug stand-in with card sends held until the test answers them. Nothing here is
// hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class Quality25OctR2CardHostTests: XCTestCase {
    private func deliverQuick(_ h: R2BHarness) async -> String? {
        h.wearerSaid("How much is a flat white at Pret", item: "item_q")
        h.tools.handleCompleted([RealtimeFunctionCall(callId: "call_q", name: "quick_search",
                                                      arguments: #"{"query":"Pret flat white price","label":"Pret prices"}"#,
                                                      itemId: nil, responseId: "resp_q")],
                                responseHadAudio: true)
        await h.wait { h.injected.contains { $0.contains("quick_result call_q") } }
        return h.injected.first { $0.contains("quick_result call_q") }
    }

    /// The card goes up in parallel with the reply: the quoted result names it as on its way; the model's context
    /// names it only once the glasses acknowledged it.
    func testAParallelQuickCardIsNamedOnlyAfterTheGlassesAcknowledgeIt() async {
        let h = R2BHarness(quickStub: StubQuickURLProtocol.self)
        await h.start()
        defer { h.cleanUp() }
        XCTAssertTrue(h.conversation.experience.personalQuietActive, "the founder's default: card and reply together")
        h.display.debugHoldCardSendsForTests = true
        guard let message = await deliverQuick(h) else { return XCTFail("the quick result was delivered") }
        XCTAssertFalse(message.contains("already on the lens"), message)
        XCTAssertTrue(message.contains("being sent to the lens"), message)
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        XCTAssertNotNil(h.lens.debugCardIdForTests, "the card is installed")
        XCTAssertNil(h.lens.lensShowsSummary, "installed but not acknowledged: the context does not name it")
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await h.settle()
        XCTAssertTrue(h.lens.lensShowsSummary?.contains("3.95") ?? false, h.lens.lensShowsSummary ?? "nil")
        XCTAssertEqual(h.records("quick_delivered").last?.data["parallel"], .bool(true))
        XCTAssertEqual(h.records("quick_delivered").last?.data["card"], .bool(true))
    }

    /// 25 Oct: the card's send times out. Nothing ever told the model it was on the lens, and the context never names it.
    func testACardWhoseSendTimesOutIsNeverNamed() async {
        let h = R2BHarness(quickStub: StubQuickURLProtocol.self)
        await h.start()
        defer { h.cleanUp() }
        h.display.debugHoldCardSendsForTests = true
        guard let message = await deliverQuick(h) else { return XCTFail("the quick result was delivered") }
        XCTAssertFalse(message.contains("already on the lens"), message)
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        XCTAssertNil(h.lens.lensShowsSummary)
        h.display.debugAnswerHeldSendsForTests(ok: false)
        await h.settle()
        XCTAssertNil(h.lens.lensShowsSummary, "a card that never arrived is never named")
        XCTAssertEqual(h.records("quick_delivered").last?.data["card"], .bool(false))
    }

    // MARK: s1025 r3 (T6): the card that never reached the lens
    //
    // 25 Oct (boot 7f97f8c2): the lens came back at 11:54:04.6; between 11:54:20 and 11:54:51, 5 of the 10 completed sends
    // timed out at the SDK's 5 s, in two runs. The compare card went in at 11:54:36.8; both its sends timed out
    // (11:54:42.7, 11:54:47.7) and the phone dropped it at the first; sends recovered at 11:54:51.2, 14.5 s after its
    // install, with only state frames left to send. Since r3 a card whose send times out while the display is started
    // (LensSendHealth's slow verdict, not a loss) stays installed for `LensTiming.slowCardGrace` from its install, so the
    // latest-wins resend can bring it up. The stand-in display reads started here (attached, then started), so a timeout
    // is slow, not a loss. Synthetic values only.

    /// The harness with LensController on the harness's log and the stand-in display attached and started.
    private func startedLens() async -> R2BHarness {
        let h = R2BHarness(quickStub: StubQuickURLProtocol.self, lensLog: true)
        await h.start()
        h.display.debugStartResultForTests = true
        h.display.debugAttachForTests()
        _ = await h.display.startDisplay()
        await h.wait { h.display.state == .started && h.lens.availability == .available }
        await h.settle()
        return h
    }

    /// The quick card goes in, its first send is held and then answered with the SDK's display timeout. Returns the
    /// card's id once the tool answer is back (`quick_delivered`).
    private func quickCardTimesOut(_ h: R2BHarness) async -> String? {
        h.display.debugHoldCardSendsForTests = true
        guard await deliverQuick(h) != nil else { return nil }
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        guard let id = h.lens.debugCardIdForTests else { return nil }
        h.display.debugAnswerHeldSendsForTests(ok: false)
        await h.wait { !h.records("quick_delivered").isEmpty }
        return id
    }

    private func records(_ h: R2BHarness, _ ev: String, frame id: String) -> [ProbeRecord] {
        h.records(ev).filter { $0.data["frame_id"] == .string(id) }
    }

    /// What the conversation sent the model as its context (the context block, or the instructions that carry it).
    private func contexts(_ h: R2BHarness) -> [String] {
        h.sent.compactMap { event in
            switch event {
            case .systemText(let text): return text
            case .sessionUpdate(let session): return session["instructions"]?.stringValue
            default: return nil
            }
        }
    }

    /// T6 (1): the quick card's first send times out on the started display and its resend is acknowledged inside the
    /// grace: the card is the lens's current frame, "Lens shows" names it, the conversation sends its context at that
    /// ack, `card_late_ok` is logged once, and the tool answer stays "not sent".
    func testACardWhoseFirstSendTimedOutIsNamedOnceItsResendIsAcknowledgedInsideTheGrace() async {
        let h = await startedLens()
        defer { h.cleanUp() }
        h.pumpLensEvents()
        guard let id = await quickCardTimesOut(h) else { return XCTFail("the quick card went in and its send timed out") }
        XCTAssertEqual(h.records("quick_delivered").last?.data["card"], .bool(false), "the tool answer: not sent")
        XCTAssertEqual(h.lens.availability, .available, "a timeout on a started display is slow, not a loss")
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "kept inside its grace")
        XCTAssertNil(h.lens.lensShowsSummary, "not named before the glasses acknowledge it")
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        XCTAssertGreaterThan(h.display.debugHeldSendCountForTests, 0, "the latest-wins resend carries the card")
        let contextsBefore = contexts(h).count
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await h.settle()
        XCTAssertEqual(h.display.currentFrame?.id, id, "the card is the lens's current frame")
        XCTAssertEqual(h.lens.debugCardIdForTests, id)
        XCTAssertTrue(h.lens.lensShowsSummary?.contains("3.95") ?? false, h.lens.lensShowsSummary ?? "nil")
        let late = h.records("card_late_ok")
        XCTAssertEqual(late.count, 1, "logged once")
        XCTAssertEqual(late.first?.data["frame_id"], .string(id))
        if case .double(let after)? = late.first?.data["after_s"] {
            XCTAssertTrue(after >= 0 && after < LensTiming.slowCardGrace, "after_s \(after)")
        } else {
            XCTFail("after_s: \(String(describing: late.first?.data["after_s"]))")
        }
        XCTAssertEqual(records(h, "conv_card_changed", frame: id).last?.data["reason"], .string("late_ok"))
        XCTAssertTrue(contexts(h).dropFirst(contextsBefore).contains { $0.contains("Lens shows") && $0.contains("3.95") },
                      "the conversation's context names the card from that ack")
        XCTAssertEqual(h.records("quick_delivered").count, 1)
        XCTAssertEqual(h.records("quick_delivered").last?.data["card"], .bool(false), "the tool answer is unchanged")
        XCTAssertTrue(h.records("card_slow_dropped").isEmpty)
    }

    /// T6 (3): past the grace (the Debug seam shortens it) the card goes as a failed send goes (PM 8), and nothing of it
    /// comes back when sends recover.
    func testACardStillUnacknowledgedPastItsGraceIsDroppedAndNothingOfItComesBack() async {
        let h = await startedLens()
        defer { h.cleanUp() }
        h.pumpLensEvents()
        h.lens.debugSlowCardGraceForTests = 2
        guard let id = await quickCardTimesOut(h) else { return XCTFail("the quick card went in and its send timed out") }
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "kept inside its grace")
        await h.wait { h.lens.debugCardIdForTests == nil }
        XCTAssertNil(h.lens.debugCardIdForTests, "dropped once its grace passed")
        let dropped = records(h, "card_slow_dropped", frame: id)
        XCTAssertEqual(dropped.count, 1)
        XCTAssertEqual(dropped.first?.data["why"], .string("grace"))
        XCTAssertTrue(records(h, "lens_card_cleared", frame: id).isEmpty, "it never reached the lens: nothing to clear")
        // Sends recover: the card's resends still out are acknowledged now.
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await h.settle()
        XCTAssertNil(h.lens.debugCardIdForTests)
        XCTAssertNil(h.lens.lensShowsSummary, "never named")
        XCTAssertTrue(h.records("card_late_ok").isEmpty)
        XCTAssertTrue(records(h, "conv_card_changed", frame: id).isEmpty)
        XCTAssertFalse(h.lens.lastCardAvailable)
        XCTAssertNil(h.lens.keptCard)
        // The next frame the state calls for is a state frame: the card is never sent again.
        var v = VoiceLensSnapshot()
        v.voice = .hearing
        h.lens.voiceChanged(v)
        await h.settle()
        XCTAssertEqual(h.display.debugHeldSendCountForTests, 0, "no send of the card after the drop")
        XCTAssertTrue(h.display.currentFrame?.id.hasPrefix("state:") ?? false, h.display.currentFrame?.id ?? "nil")
    }

    /// T6 (4): a newer card goes in while the first is kept: the old one goes as a failed send goes and never comes back.
    /// Its resend landing afterwards is not its arrival; it is never named, never Last card or Kept, and its grace never
    /// drops the newer card.
    func testANewerCardInstalledMeanwhileMeansTheOldOneNeverComesBack() async {
        let h = await startedLens()
        defer { h.cleanUp() }
        h.pumpLensEvents()
        h.lens.debugSlowCardGraceForTests = 2
        guard let old = await quickCardTimesOut(h) else { return XCTFail("the quick card went in and its send timed out") }
        XCTAssertEqual(h.lens.debugCardIdForTests, old, "kept inside its grace")
        let newer = Task { @MainActor in
            await h.lens.presentAppCard(.fact(value: "£4.20", label: "Latte", provenance: nil, image: nil),
                                        rail: LensRail(.listening, primary: .done))
        }
        await h.wait { (h.lens.debugCardIdForTests ?? old) != old }
        guard let newId = h.lens.debugCardIdForTests, newId != old else { return XCTFail("the newer card went in") }
        // Sends recover: the old card's resends, then the newer card's send, are acknowledged.
        h.display.debugAnswerHeldSendsForTests(ok: true)
        let result = await newer.value
        await h.settle()
        XCTAssertTrue(result.sent)
        XCTAssertEqual(h.lens.debugCardIdForTests, newId)
        let shows = h.lens.lensShowsSummary ?? "nil"
        XCTAssertTrue(shows.contains("4.20"), shows)
        XCTAssertFalse(shows.contains("3.95"), shows)
        XCTAssertTrue(h.records("card_late_ok").isEmpty, "the old card landing afterwards is not its arrival")
        let dropped = records(h, "card_slow_dropped", frame: old)
        XCTAssertEqual(dropped.count, 1)
        XCTAssertEqual(dropped.first?.data["why"], .string("replaced"))
        XCTAssertTrue(records(h, "lens_card_cleared", frame: old).isEmpty, "it never reached the lens: nothing to clear")
        XCTAssertTrue(records(h, "conv_card_cleared", frame: old).isEmpty)
        XCTAssertTrue(records(h, "conv_card_changed", frame: old).isEmpty)
        XCTAssertFalse(h.lens.lastCardAvailable)
        XCTAssertNil(h.lens.keptCard)
        // Past the old card's grace the newer card is still up and still named.
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertEqual(h.lens.debugCardIdForTests, newId, "the old card's grace never drops the newer card")
        XCTAssertTrue(h.lens.lensShowsSummary?.contains("4.20") ?? false, h.lens.lensShowsSummary ?? "nil")
        XCTAssertEqual(records(h, "card_slow_dropped", frame: old).count, 1)
    }

    /// T6 (5): a send error that is not the display timeout ("Channel disconnected") is the lens's loss: the card goes at
    /// once, as before, and nothing of it comes back when the lens does.
    func testACardWhoseSendFailsWithAnotherErrorIsDroppedAtOnce() async {
        let h = await startedLens()
        defer { h.cleanUp() }
        h.display.debugHoldCardSendsForTests = true
        guard await deliverQuick(h) != nil else { return XCTFail("the quick result was delivered") }
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        guard let id = h.lens.debugCardIdForTests else { return XCTFail("the quick card went in") }
        h.display.debugAnswerHeldSendsForTests(ok: false, error: "Display error: Channel disconnected")
        await h.wait { !h.records("quick_delivered").isEmpty }
        XCTAssertEqual(h.records("quick_delivered").last?.data["card"], .bool(false))
        XCTAssertNil(h.lens.debugCardIdForTests, "dropped at once")
        let dropped = records(h, "card_slow_dropped", frame: id)
        XCTAssertEqual(dropped.count, 1)
        XCTAssertEqual(dropped.first?.data["why"], .string("not_timeout"))
        XCTAssertEqual(h.display.debugHeldSendCountForTests, 0, "no resend of the card")
        // The display retry brings the lens back: the state frame, never the card.
        await h.wait { h.lens.availability == .available }
        await h.settle()
        XCTAssertEqual(h.lens.availability, .available)
        XCTAssertNil(h.lens.debugCardIdForTests)
        XCTAssertNil(h.lens.lensShowsSummary)
        XCTAssertEqual(h.display.debugHeldSendCountForTests, 0)
        XCTAssertTrue(h.records("card_late_ok").isEmpty)
    }

    /// T6: a new topic while the card is kept: it goes as a failed send goes, never demoted to the Kept row (the
    /// retention rule keeps a young card the wearer saw; this one never reached the lens).
    func testANewTopicWhileTheCardIsKeptDropsItInsteadOfKeepingIt() async {
        let h = await startedLens()
        defer { h.cleanUp() }
        guard let id = await quickCardTimesOut(h) else { return XCTFail("the quick card went in and its send timed out") }
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "kept inside its grace")
        var v = VoiceLensSnapshot()
        v.voice = .hearing
        h.lens.voiceChanged(v)
        v.voice = .speaking
        h.lens.voiceChanged(v)
        await h.settle()
        XCTAssertNil(h.lens.debugCardIdForTests, "dropped at the new topic")
        let dropped = records(h, "card_slow_dropped", frame: id)
        XCTAssertEqual(dropped.count, 1)
        XCTAssertEqual(dropped.first?.data["why"], .string("new_topic"))
        XCTAssertNil(h.lens.keptCard, "never the Kept row")
        XCTAssertTrue(records(h, "lens_card_kept", frame: id).isEmpty)
        XCTAssertFalse(h.lens.lastCardAvailable)
        XCTAssertFalse(h.lens.reshowLastKept(), "\"show that again\" has nothing of it")
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await h.settle()
        XCTAssertNil(h.lens.lensShowsSummary)
        XCTAssertTrue(h.records("card_late_ok").isEmpty)
    }

    /// T6: the lens is lost while the card is kept: it goes as a failed send goes, and nothing of it is back with the lens.
    func testTheLensLostWhileTheCardIsKeptDropsIt() async {
        let h = await startedLens()
        defer { h.cleanUp() }
        guard let id = await quickCardTimesOut(h) else { return XCTFail("the quick card went in and its send timed out") }
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "kept inside its grace")
        h.lens.debugForceLostForTests()
        XCTAssertNil(h.lens.debugCardIdForTests, "dropped with the lens")
        let dropped = records(h, "card_slow_dropped", frame: id)
        XCTAssertEqual(dropped.count, 1)
        XCTAssertEqual(dropped.first?.data["why"], .string("lens_lost"))
        h.lens.debugForceAvailableForTests()
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await h.settle()
        XCTAssertNil(h.lens.debugCardIdForTests)
        XCTAssertNil(h.lens.lensShowsSummary)
        XCTAssertTrue(h.records("card_late_ok").isEmpty)
    }

    /// T6 logging, to pin the glasses-side cause next time (counts, booleans and state names only): `lens_slow` at a
    /// timeout says how long the lens had been available, whether the mic was open, the voice state, whether a frame
    /// waited behind the one that timed out (the stand-in queues none) and the frame's kind; at the recovery it says how
    /// long the lens stayed slow after the streak's first timeout.
    func testTheSlowLinesSayHowLongTheLensHadBeenUpWhatItWasDoingAndHowLongItStayedSlow() async {
        let h = await startedLens()
        defer { h.cleanUp() }
        try? await Task.sleep(nanoseconds: 500_000_000)   // the lens has been available a while
        h.display.debugHoldCardSendsForTests = true
        guard await deliverQuick(h) != nil else { return XCTFail("the quick result was delivered") }
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        var v = VoiceLensSnapshot()
        v.voice = .standby   // the mic is closed when the send times out
        h.lens.voiceChanged(v)
        h.display.debugAnswerHeldSendsForTests(ok: false)
        await h.wait { !h.records("quick_delivered").isEmpty }
        guard let timeout = h.records("lens_slow").first(where: { $0.data["phase"] == .string("timeout") }) else {
            return XCTFail("lens_slow timeout")
        }
        if case .double(let s)? = timeout.data["since_available_s"] {
            XCTAssertTrue(s >= 0.4 && s < 30, "since_available_s \(s)")
        } else {
            XCTFail("since_available_s: \(String(describing: timeout.data["since_available_s"]))")
        }
        XCTAssertEqual(timeout.data["mic_open"], .bool(false))
        XCTAssertEqual(timeout.data["voice"], .string("standby"))
        XCTAssertEqual(timeout.data["waiting"], .bool(false), "nothing queued behind it (the stand-in has no queue)")
        XCTAssertEqual(timeout.data["kind"], .string("fact"))
        try? await Task.sleep(nanoseconds: 500_000_000)   // slow a while longer
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await h.settle()
        guard let recovered = h.records("lens_slow").first(where: { $0.data["phase"] == .string("recovered") }) else {
            return XCTFail("lens_slow recovered")
        }
        XCTAssertNotNil(recovered.data["timeouts"]?.intValue)
        if case .double(let s)? = recovered.data["slow_s"] {
            XCTAssertTrue(s >= 0.4 && s < 30, "slow_s \(s)")
        } else {
            XCTFail("slow_s: \(String(describing: recovered.data["slow_s"]))")
        }
    }

    /// The quick card reached the lens, then a new topic came while it was young: the retention rule moved it to the Kept
    /// row (and Last card). Every send still held is answered, so the next held send is the card brought back. Returns
    /// the card's id.
    private func keptQuickCard(_ h: R2BHarness) async -> String? {
        h.display.debugHoldCardSendsForTests = true
        guard await deliverQuick(h) != nil else { return nil }
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        guard let id = h.lens.debugCardIdForTests else { return nil }
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await h.wait { !h.records("quick_delivered").isEmpty }
        guard h.lens.lensShowsSummary != nil else { return nil }
        var v = VoiceLensSnapshot()
        v.voice = .hearing
        h.lens.voiceChanged(v)
        v.voice = .speaking
        h.lens.voiceChanged(v)
        await h.settle()
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await h.settle()
        guard h.lens.debugCardIdForTests == nil, h.lens.keptCard != nil, h.lens.lastCardAvailable else { return nil }
        return id
    }

    /// T6: a card brought back from the Kept row ("show that again") is a new send: it is named only once that send lands,
    /// and a timeout of that send on the started display gets the same grace. Before, the acknowledgement of its first
    /// showing named it at once, and its first timeout dropped it.
    func testACardBroughtBackFromTheKeptRowIsNamedOnlyOnceItsSendLandsAndGetsTheGrace() async {
        let h = await startedLens()
        defer { h.cleanUp() }
        guard let id = await keptQuickCard(h) else { return XCTFail("the quick card reached the lens and went to Kept") }
        XCTAssertTrue(h.lens.reshowLastKept())
        await h.wait { h.lens.debugCardIdForTests == id && h.display.debugHeldSendCountForTests > 0 }
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "brought back")
        XCTAssertNil(h.lens.lensShowsSummary, "named only once this send lands")
        h.display.debugAnswerHeldSendsForTests(ok: false)
        await h.settle()
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "a timeout on the started display: kept for its grace")
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await h.settle()
        XCTAssertTrue(h.lens.lensShowsSummary?.contains("3.95") ?? false, h.lens.lensShowsSummary ?? "nil")
        XCTAssertEqual(records(h, "card_late_ok", frame: id).count, 1)
        XCTAssertTrue(records(h, "card_slow_dropped", frame: id).isEmpty)
    }

    /// T6: the same for Last card ("show that again" with no card up): named only once its send lands, and a timeout of
    /// that send gets the grace.
    func testALastCardBroughtBackIsNamedOnlyOnceItsSendLandsAndGetsTheGrace() async {
        let h = await startedLens()
        defer { h.cleanUp() }
        guard let id = await keptQuickCard(h) else { return XCTFail("the quick card reached the lens and went to Kept") }
        let again = Task { @MainActor in await h.lens.showAgain() }
        await h.wait { h.lens.debugCardIdForTests == id && h.display.debugHeldSendCountForTests > 0 }
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "brought back")
        XCTAssertNil(h.lens.lensShowsSummary, "named only once this send lands")
        h.display.debugAnswerHeldSendsForTests(ok: false)
        let shown = await again.value
        XCTAssertFalse(shown, "the answer: not sent")
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "a timeout on the started display: kept for its grace")
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await h.settle()
        XCTAssertTrue(h.lens.lensShowsSummary?.contains("3.95") ?? false, h.lens.lensShowsSummary ?? "nil")
        XCTAssertEqual(records(h, "card_late_ok", frame: id).count, 1)
        XCTAssertTrue(records(h, "card_slow_dropped", frame: id).isEmpty)
    }

    /// Quality 25 Oct r3 landing (the late card meets the hands lane's decision cards): a machine decision card (an OK
    /// before a send, a question, the undo window) whose send times out on the started display goes at once, as before
    /// the late card. Its coordinator owns a decision card only when `presentDecisionCard` answers sent, and gives the item
    /// to the phone otherwise, so a resend landing inside the grace put Approve on the lens with nothing to answer the
    /// pinch. Never kept for the grace, never named, never sent again.
    func testAMachineDecisionCardWhoseSendTimesOutGoesAtOnce() async {
        let h = await startedLens()
        defer { h.cleanUp() }
        h.pumpLensEvents()
        h.display.debugHoldCardSendsForTests = true
        let lens = h.lens
        let content = LensContent.answer(hero: "Send this?", lines: ["To Ana Reyes \u{00B7} example.com", "\"On my way\""],
                                         provenance: LensProvenance(glyph: .iCircle, text: "From your machine",
                                                                    isMemoryDisclosure: false))
        let shown = Task { @MainActor in
            await lens.presentDecisionCard(content, rail: LensRail(.listening, primary: .decline, secondary: .approve),
                                           until: nil, task: 2)
        }
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        guard let id = h.lens.debugCardIdForTests, id.hasPrefix(HandsLensCopy.decisionFramePrefix) else {
            return XCTFail("the decision card went in: \(h.lens.debugCardIdForTests ?? "nil")")
        }
        h.display.debugAnswerHeldSendsForTests(ok: false)   // the glasses' display timeout, on the started display
        let result = await shown.value
        XCTAssertFalse(result.sent, "not sent: the coordinator gives the item to the phone")
        XCTAssertEqual(h.lens.availability, .available, "a timeout on a started display is slow, not a loss")
        XCTAssertNil(h.lens.debugCardIdForTests, "gone at once, never kept for the grace")
        XCTAssertFalse(h.lens.decisionCardUp)
        XCTAssertEqual(records(h, "card_slow_dropped", frame: id).map { $0.data["why"] }, [.string("machine")])
        // Sends recover: whatever is still out is acknowledged (the stand-in shows a resend already on its way).
        await h.settle()
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await h.settle()
        XCTAssertNil(h.lens.debugCardIdForTests)
        XCTAssertNil(h.lens.acknowledgedCardId, "never the slot's card the glasses took")
        XCTAssertNil(h.lens.lensShowsSummary, "never named")
        XCTAssertTrue(records(h, "card_late_ok", frame: id).isEmpty)
        // The next frame the state calls for is a state frame: the decision card is never sent again.
        var v = VoiceLensSnapshot()
        v.voice = .hearing
        h.lens.voiceChanged(v)
        await h.settle()
        XCTAssertEqual(h.display.debugHeldSendCountForTests, 0, "no send of the card after the drop")
        XCTAssertTrue(h.display.currentFrame?.id.hasPrefix("state:") ?? false, h.display.currentFrame?.id ?? "nil")
    }

    // MARK: Quality 25 Oct r3 follow-ups (the latecard check's should-fixes)

    /// A model card of two synthetic pages (Next moves to the second).
    private func pagedModelCard() -> ValidatedCard {
        let p1 = LensContent.fact(value: "£7.10", label: "Synthetic fare A", provenance: nil, image: nil)
        let p2 = LensContent.fact(value: "£8.40", label: "Synthetic fare B", provenance: nil, image: nil)
        return ValidatedCard(kind: .fact, content: p1, pages: [p1, p2], trimmed: [], sourceTextRemoved: false,
                             correctedHero: nil, signature: "followup-paged", visibleCharacters: 20)
    }

    /// Should-fix 0: only a card no send of which was acknowledged is kept (`cardSendTimedOut`'s guard), and that was
    /// unpinned. A card the glasses took whose page send then times out is on the lens: with the guard gone it was
    /// marked slow, its resend's ack was skipped (it was already acknowledged), and the grace timer dropped a card that was
    /// up. Here, past the (shortened) grace it is still installed: no card_slow_dropped, no card_late_ok.
    func testACardTheGlassesTookWhosePageSendTimesOutIsNeverDroppedByAGrace() async {
        let h = await startedLens()
        defer { h.cleanUp() }
        h.pumpLensEvents()
        h.lens.debugSlowCardGraceForTests = 1.5
        h.display.debugHoldCardSendsForTests = true
        let card = pagedModelCard()
        let first = Task { @MainActor in await h.lens.present(.valid(card)) }
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        guard let id = h.lens.debugCardIdForTests else { return XCTFail("the card went in") }
        h.display.debugAnswerHeldSendsForTests(ok: true)
        let sent = await first.value
        XCTAssertTrue(sent.sent, "the glasses took it")
        XCTAssertNotNil(h.lens.lensShowsSummary)
        h.lens.perform(.next, source: .voice)
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        XCTAssertGreaterThan(h.display.debugHeldSendCountForTests, 0, "page 2 is sent")
        h.display.debugAnswerHeldSendsForTests(ok: false)   // the display timeout, on the started display
        await h.settle()
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "the card on the lens stays")
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await h.settle()
        try? await Task.sleep(nanoseconds: 1_800_000_000)
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "never dropped by a grace it never needed")
        XCTAssertTrue(records(h, "card_slow_dropped", frame: id).isEmpty)
        XCTAssertTrue(records(h, "card_late_ok", frame: id).isEmpty, "it had already landed")
    }

    /// Should-fix 1: a kept card whose resend lands is an ordinary card from then on (`cardArrivedLate` ends the slow
    /// card), and that was unpinned: test 1 runs on the real 20 s grace and is over in a second. With the grace shortened,
    /// past it the card is still up and named, never dropped; Done then clears it as a card that reached the lens.
    func testACardThatLandedLateIsAnOrdinaryCardFromThen() async {
        let h = await startedLens()
        defer { h.cleanUp() }
        h.pumpLensEvents()
        h.lens.debugSlowCardGraceForTests = 1.5
        guard let id = await quickCardTimesOut(h) else { return XCTFail("the quick card went in and its send timed out") }
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        h.display.debugAnswerHeldSendsForTests(ok: true)
        await h.settle()
        XCTAssertEqual(records(h, "card_late_ok", frame: id).count, 1, "it landed inside the grace")
        try? await Task.sleep(nanoseconds: 1_800_000_000)
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "a card that landed is never dropped by its grace")
        XCTAssertTrue(h.lens.lensShowsSummary?.contains("3.95") ?? false, h.lens.lensShowsSummary ?? "nil")
        XCTAssertTrue(h.records("card_slow_dropped").isEmpty)
        h.lens.perform(.done, source: .voice)
        await h.settle()
        XCTAssertNil(h.lens.debugCardIdForTests)
        XCTAssertEqual(records(h, "lens_card_cleared", frame: id).last?.data["reason"], .string("done"))
        XCTAssertEqual(records(h, "conv_card_cleared", frame: id).count, 1, "cleared as a card that reached the lens")
        XCTAssertTrue(h.records("card_slow_dropped").isEmpty)
    }

    // MARK: Quality 25 Oct r3 follow-ups (the latecard check's nits 2, 3 and 6)

    private func modelCard(_ value: String, _ label: String) -> ValidatedCard {
        let c = LensContent.fact(value: value, label: label, provenance: nil, image: nil)
        return ValidatedCard(kind: .fact, content: c, pages: [c], trimmed: [], sourceTextRemoved: false,
                             correctedHero: nil, signature: "followup-" + label, visibleCharacters: 20)
    }

    /// Nit 2: test 4's old card is a quick card (never Last card), so the newer-card rule was pinned only through log
    /// lines. A MODEL card (Last-card eligible) kept for its grace, then a newer card: the old one never becomes Last card,
    /// and "show that again" once the newer card is done brings nothing of it back.
    func testAModelCardReplacedWhileKeptNeverComesBackAsLastCard() async {
        let h = await startedLens()
        defer { h.cleanUp() }
        h.pumpLensEvents()
        h.display.debugHoldCardSendsForTests = true
        let card = modelCard("£7.10", "Synthetic fare")
        let first = Task { @MainActor in await h.lens.present(.valid(card)) }
        await h.wait { h.display.debugHeldSendCountForTests > 0 }
        guard let old = h.lens.debugCardIdForTests, old.hasPrefix("c_") else { return XCTFail("the model card went in") }
        h.display.debugAnswerHeldSendsForTests(ok: false)
        let firstResult = await first.value
        XCTAssertFalse(firstResult.sent, "the tool answer: not sent")
        XCTAssertEqual(h.lens.debugCardIdForTests, old, "kept inside its grace")
        let newer = Task { @MainActor in
            await h.lens.presentAppCard(.fact(value: "£2.30", label: "Synthetic toll", provenance: nil, image: nil),
                                        rail: LensRail(.listening, primary: .done))
        }
        await h.wait { (h.lens.debugCardIdForTests ?? old) != old }
        XCTAssertFalse(h.lens.lastCardAvailable, "the old model card is never Last card")
        h.display.debugAnswerHeldSendsForTests(ok: true)
        _ = await newer.value
        await h.settle()
        XCTAssertTrue(h.records("card_late_ok").isEmpty)
        XCTAssertFalse(h.lens.lensShowsSummary?.contains("7.10") ?? false)
        h.lens.perform(.done, source: .voice)
        await h.settle()
        XCTAssertFalse(h.lens.lastCardAvailable)
        h.display.debugHoldCardSendsForTests = false
        let again = await h.lens.showAgain()
        await h.settle()
        XCTAssertFalse(again, "nothing to bring back")
        XCTAssertNotEqual(h.lens.debugCardIdForTests, old, "the old card never comes back")
    }

    /// Nit 6: the conversation ends while the card is kept: it goes as a failed send goes (card_slow_dropped
    /// conversation_ended), never with a conv_card_cleared (it never reached the lens).
    func testTheConversationEndingWhileACardIsKeptDropsItWithoutACardCleared() async {
        let h = await startedLens()
        defer { h.cleanUp() }
        h.pumpLensEvents()
        guard let id = await quickCardTimesOut(h) else { return XCTFail("the quick card went in and its send timed out") }
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "kept inside its grace")
        let ended = Task { @MainActor in await h.lens.conversationDidEnd() }
        await h.wait { h.lens.debugCardIdForTests == nil }
        _ = ended
        await h.settle()
        XCTAssertNil(h.lens.debugCardIdForTests)
        XCTAssertEqual(records(h, "card_slow_dropped", frame: id).map { $0.data["why"] }, [.string("conversation_ended")])
        XCTAssertTrue(records(h, "conv_card_cleared", frame: id).isEmpty)
    }

    /// Nit 3: card_slow_dropped said "not_timeout" for the SDK's display timeout while the display was not started (the
    /// path of `testACardWhoseSendTimesOutIsNeverNamed`), and "grace" for a card the glasses had taken whose re-send
    /// ("show that again" with it up) timed out, where no grace was involved. They say "not_started" and "acked_resend"
    /// now; another error still says "not_timeout" (test 5).
    func testACardThatGoesWithoutItsGraceSaysWhy() async {
        do {
            let h = R2BHarness(quickStub: StubQuickURLProtocol.self, lensLog: true)
            await h.start()
            h.display.debugHoldCardSendsForTests = true
            guard await deliverQuick(h) != nil else { h.cleanUp(); return XCTFail("the quick result was delivered") }
            await h.wait { h.display.debugHeldSendCountForTests > 0 }
            guard let id = h.lens.debugCardIdForTests else { h.cleanUp(); return XCTFail("the quick card went in") }
            XCTAssertNotEqual(h.display.state, .started, "the stand-in display is not started here")
            h.display.debugAnswerHeldSendsForTests(ok: false)
            await h.wait { !h.records("quick_delivered").isEmpty }
            XCTAssertNil(h.lens.debugCardIdForTests, "never kept")
            XCTAssertEqual(records(h, "card_slow_dropped", frame: id).map { $0.data["why"] }, [.string("not_started")])
            h.cleanUp()
        }
        do {
            let h = await startedLens()
            h.display.debugHoldCardSendsForTests = true
            guard await deliverQuick(h) != nil else { h.cleanUp(); return XCTFail("the quick result was delivered") }
            await h.wait { h.display.debugHeldSendCountForTests > 0 }
            guard let id = h.lens.debugCardIdForTests else { h.cleanUp(); return XCTFail("the quick card went in") }
            h.display.debugAnswerHeldSendsForTests(ok: true)
            await h.wait { !h.records("quick_delivered").isEmpty }
            XCTAssertNotNil(h.lens.lensShowsSummary, "the glasses took it")
            let again = Task { @MainActor in await h.lens.showAgain() }
            await h.wait { h.display.debugHeldSendCountForTests > 0 }
            h.display.debugAnswerHeldSendsForTests(ok: false)
            let shown = await again.value
            XCTAssertFalse(shown, "its re-send timed out")
            XCTAssertNil(h.lens.debugCardIdForTests, "a card the glasses took is never kept for the grace")
            XCTAssertEqual(records(h, "card_slow_dropped", frame: id).map { $0.data["why"] }, [.string("acked_resend")])
            h.cleanUp()
        }
    }
}
