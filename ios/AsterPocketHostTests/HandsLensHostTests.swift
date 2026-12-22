// Wave 2 cloud bridge (P8a; docs/wave2/cloud-bridge-design.md §5.5 and its Critique B1, B2, B3, B7, B14): the
// machine's decision cards (its question, an OK before a send, the undo window) on the REAL LensController, hosted
// (inside the Debug app: no DAT, no glasses) on LensDisplay's Debug stand-in for an attached display. The card words
// are synthetic. Nothing here says what the glasses do with focus, dimming or a pinch [HW H3, H4].

import XCTest
@testable import AsterPocket

private final class SilentTrack: CaptureTrackControl {
    var captureEnabled = false
    func setCaptureEnabled(_ enabled: Bool) { captureEnabled = enabled }
}

private final class SilentEarcons: EarconPlaying {
    func play(_ earcon: Earcon) {}
    func playFaultClose() {}
}

/// What the lens told its owner (single consumer of `LensController.events`).
@MainActor
private final class LensEvents {
    var all: [LensControllerEvent] = []

    var actions: [(LensAction, String)] {
        all.compactMap { event in
            if case .action(let action, let frameId, _) = event { return (action, frameId) }
            return nil
        }
    }
}

@MainActor
final class HandsLensHostTests: XCTestCase {
    private let locked = LensGateReading(appState: "background", protectedDataAvailable: false, lockNoticeAge: nil)
    private var dirs: [URL] = []

    override func tearDown() async throws {
        for dir in dirs { try? FileManager.default.removeItem(at: dir) }
        dirs = []
        try await super.tearDown()
    }

    private func tempLog() -> ProbeLog {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hands-lens-\(UUID().uuidString)")
        dirs.append(dir)
        return ProbeLog(directory: dir)
    }

    private func settle(_ seconds: Double = 0.15) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Waits until `condition` holds (or `timeout` passes); true when it held.
    private func waitFor(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            await settle(0.05)
        }
        return true
    }

    /// A live conversation whose stand-in display is attached and started (the lens is up), as S1023LensGateHostTests
    /// makes it.
    private func makeLens(log: ProbeLog = .shared) async -> (LensController, LensDisplay, LensEvents, Task<Void, Never>) {
        let display = LensDisplay(log: log)
        display.debugAcceptSendsForTests = true
        let lens = LensController(display: display, log: log)
        lens.displayStartGate = { .open }
        let events = LensEvents()
        let stream = lens.events
        let pump = Task { @MainActor in for await e in stream { events.all.append(e) } }
        voice(lens, .listening)
        await settle()
        display.debugAttachForTests()
        await settle()
        return (lens, display, events, pump)
    }

    private func voice(_ lens: LensController, _ state: VoiceState, addressedTurns: Int = 0) {
        var v = VoiceLensSnapshot()
        v.voice = state
        v.addressedTurns = addressedTurns
        lens.voiceChanged(v)
    }

    private func tap(_ lens: LensController, _ action: LensAction, _ frameId: String) {
        lens.debugTapForTests(LensActionTap(action: action, frameId: frameId, nonce: "n", monoNs: ProbeClock.monoNs(),
                                            sinceSendMs: nil))
    }

    private func records(_ log: ProbeLog, _ ev: String) -> [ProbeRecord] { log.tail(limit: 1000).filter { $0.ev == ev } }

    // Synthetic machine cards, as HandsLensCopy builds them (P3).
    private let confirm = LensContent.answer(hero: "Send this?", lines: ["To Sam Patel \u{00B7} gmail.com",
                                                                         "\"Running ten minutes late\""],
                                             provenance: LensProvenance(glyph: .iCircle, text: "From your machine",
                                                                        isMemoryDisclosure: false))
    private let confirmRail = LensRail(.listening, primary: .decline, secondary: .approve)
    private let question = LensContent.answer(hero: "Which airport?", lines: ["1 \u{00B7} Heathrow only",
                                                                              "2 \u{00B7} Gatwick or Luton"],
                                              provenance: nil)
    private let questionRail = LensRail(.listening, primary: .choiceA, secondary: .choiceB)

    // MARK: B1: never a display restart

    /// B1: the wearer dismissed the display and the phone is locked in his pocket, the case where the app's own card
    /// would restart it (`presentAppCard` → `restartAfterDismiss`). A machine card is not sent and starts nothing; it
    /// goes up once the lens is back.
    func testHandsCardNeverRestartsDismissedLens() async {
        let log = tempLog()
        let (lens, display, _, pump) = await makeLens(log: log)
        defer { pump.cancel() }
        lens.dismissGraceSeconds = 0.05
        XCTAssertEqual(lens.availability, .available)
        XCTAssertEqual(display.debugStartsForTests, 1)
        display.debugStopByGlassesForTests()          // the wearer's two-finger dismiss
        await settle(0.3)
        XCTAssertEqual(lens.availability, .dismissed)
        lens.displayStartGate = { self.locked }       // an app restart would go ahead now (LensForegroundGate)

        let result = await lens.presentDecisionCard(confirm, rail: confirmRail, until: nil, task: 3)
        await settle()
        XCTAssertFalse(result.sent)
        XCTAssertNil(result.cardId)
        XCTAssertEqual(display.debugStartsForTests, 1, "no display start for a machine card")
        XCTAssertEqual(lens.availability, .dismissed, "the lens stays dismissed")
        XCTAssertNil(lens.debugCardIdForTests, "no card waits in the slot")
        XCTAssertTrue(records(log, "lens_dismiss_restart").isEmpty, "no restart, not even a held one")

        // The wearer's own Talk brings the lens back (the dismissed lens restarts for him); then the card goes up.
        voice(lens, .paused(.userPinch))
        lens.noteWearerTalk()
        voice(lens, .listening)
        let back = await waitFor { lens.availability == .available }
        XCTAssertTrue(back)
        XCTAssertEqual(records(log, "lens_dismiss_restart").map { $0.data["reason"]?.stringValue }, ["talk"],
                       "the only restart is the wearer's")
        let shown = await lens.presentDecisionCard(confirm, rail: confirmRail, until: nil, task: 3)
        XCTAssertTrue(shown.sent)
        XCTAssertEqual(display.currentFrame?.id, shown.cardId)
    }

    // MARK: B2: the rail, the lifetime, the origin

    /// B2: under Mic off (paused, standby) a decision card keeps Decline and Approve; an ordinary app card gets
    /// `Mic off · Talk · Done` there.
    func testDecisionCardKeepsRailWhenPaused() async {
        let (lens, display, _, pump) = await makeLens()
        defer { pump.cancel() }
        let card = await lens.presentDecisionCard(confirm, rail: confirmRail, until: nil, task: 3)
        XCTAssertTrue(card.sent)
        for state in [VoiceState.paused(.userPinch), .standby] {
            voice(lens, state)
            let paused = await waitFor { display.currentFrame?.rail?.word == .micOff }
            XCTAssertTrue(paused, "\(state)")
            XCTAssertEqual(display.currentFrame?.id, card.cardId)
            XCTAssertEqual(display.currentFrame?.rail?.primary, .decline, "\(state)")
            XCTAssertEqual(display.currentFrame?.rail?.secondary, .approve, "\(state)")
        }
        // The same content as a plain app card loses both buttons under Mic off.
        voice(lens, .listening)
        let plain = await lens.presentAppCard(confirm, rail: confirmRail)
        XCTAssertTrue(plain.sent)
        voice(lens, .paused(.userPinch))
        let paused = await waitFor { display.currentFrame?.rail?.word == .micOff }
        XCTAssertTrue(paused)
        XCTAssertEqual(display.currentFrame?.rail?.primary, .talk)
        XCTAssertEqual(display.currentFrame?.rail?.secondary, .done)
    }

    /// B2: a decision card outlives a turn on another topic, a new quick check's banner and the next answer's audio;
    /// it ends at its own deadline: the question's expiry or 120 s after it went up, whichever comes first.
    func testDecisionCardOutlivesTopicChangeAndQuickBanner() async {
        let (lens, display, _, pump) = await makeLens()
        defer { pump.cancel() }
        let card = await lens.presentDecisionCard(question, rail: questionRail, until: Date().addingTimeInterval(900), task: 2)
        XCTAssertTrue(card.sent)
        let sentAt = lens.debugNowForTests
        XCTAssertEqual((lens.debugCardDeadlineForTests ?? 0) - sentAt, LensTiming.keepAlivePinnedMax, accuracy: 1,
                       "capped at 120 s")

        lens.wearerTurnEnded(subject: "Weather in Leeds tomorrow", hadVisual: false)
        XCTAssertEqual(lens.debugCardIdForTests, card.cardId, "a turn on another topic")
        lens.setWork(LensWorkSlot(taskId: "call_quick_1", lane: .search, topic: "Pret prices",
                                  since: lens.debugNowForTests - 1))
        XCTAssertEqual(lens.debugCardIdForTests, card.cardId, "a new quick check's banner")
        voice(lens, .hearing, addressedTurns: 1)
        voice(lens, .thinking, addressedTurns: 1)
        voice(lens, .speaking, addressedTurns: 1)
        voice(lens, .listening, addressedTurns: 1)
        XCTAssertEqual(lens.debugCardIdForTests, card.cardId, "the next answer's audio")
        let back = await waitFor { display.currentFrame?.id == card.cardId && display.currentFrame?.rail?.primary == .choiceA }
        XCTAssertTrue(back, "the card is what the lens shows after the reply")

        // An expiry sooner than 120 s ends it then (and nothing keeps it).
        let short = await lens.presentDecisionCard(confirm, rail: confirmRail, until: Date().addingTimeInterval(0.4), task: 2)
        XCTAssertTrue(short.sent)
        XCTAssertEqual((lens.debugCardDeadlineForTests ?? 0) - lens.debugNowForTests, 0.4, accuracy: 0.2)
        let gone = await waitFor(2) { lens.debugCardIdForTests == nil }
        XCTAssertTrue(gone, "it left the lens at its expiry")
        XCTAssertFalse(lens.lastCardAvailable)

        // The control: an ordinary app card goes with the turn on another topic.
        let plain = await lens.presentAppCard(question, rail: questionRail)
        XCTAssertTrue(plain.sent)
        lens.wearerTurnEnded(subject: "Weather in Leeds tomorrow", hadVisual: false)
        XCTAssertNil(lens.debugCardIdForTests)
    }

    /// B2: origin `.machine` is never Kept, Recent or Last card; "show that again" re-sends it only while it is still
    /// up (as a machine card), and never brings it back after it left.
    func testDecisionCardNeverKeptOrShownAgain() async {
        let (lens, _, _, pump) = await makeLens()
        defer { pump.cancel() }
        let card = await lens.presentDecisionCard(confirm, rail: confirmRail, until: nil, task: 4)
        XCTAssertTrue(card.sent)
        XCTAssertEqual(lens.debugCardOriginForTests, .machine)
        XCTAssertFalse(lens.debugRecentTextsForTests.contains { $0.contains("Send this") }, "never Recent")

        let again = await lens.showAgain()
        XCTAssertTrue(again, "re-sent while it is up")
        XCTAssertEqual(lens.debugCardIdForTests, card.cardId)
        XCTAssertEqual(lens.debugCardOriginForTests, .machine, "still a machine card after the re-send")

        lens.clearCard(id: card.cardId, reason: "done")
        XCTAssertNil(lens.debugCardIdForTests)
        XCTAssertFalse(lens.lastCardAvailable, "never Last card")
        XCTAssertNil(lens.keptCard, "never Kept")
        XCTAssertFalse(lens.reshowLastKept())
        let back = await lens.showAgain()
        XCTAssertFalse(back, "show that again never brings it back")
        XCTAssertNil(lens.debugCardIdForTests)
    }

    /// B2: the conversation writes no History text for a decision card (it is not a router card): no History card or
    /// line, no "save that" ground, no read-aloud lines. A router app card in the same harness is recorded.
    func testDecisionCardWritesNoHistoryText() async throws {
        let base = URL(string: "https://stub.aster.invalid/")!
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: base.absoluteString)
        let api = AsterAPI(baseURL: base, testDevice: device, session: URLSession(configuration: .ephemeral))
        let display = LensDisplay()
        display.debugAcceptSendsForTests = true
        let lens = LensController(display: display)
        let tools = ToolRouter(api: api)
        let conversation = ConversationController(realtime: RealtimeClient(), audio: AudioRoute(), lens: LensDisplay(),
                                                  tools: tools, speech: SpeechSource(), api: api)
        conversation.micGate = MicGate(track: SilentTrack(), earcons: SilentEarcons())
        conversation.lensController = lens
        conversation.phase = .live
        conversation.channelOpen = true
        let historyDir = FileManager.default.temporaryDirectory.appendingPathComponent("hands-history-\(UUID().uuidString)")
        dirs.append(historyDir)
        let history = HistoryStore(directory: historyDir, retention: .all)
        conversation.history = history
        _ = history.begin()
        let stream = lens.events
        let pump = Task { @MainActor in for await e in stream { conversation.handle(lensEvent: e) } }
        defer { pump.cancel() }
        voice(lens, .listening)
        await settle()
        lens.debugForceAvailableForTests()

        // The harness records a router card.
        let routed = await conversation.toolRouterPresentAppCard(.answer(hero: "£3.95", lines: ["Pret flat white"],
                                                                         provenance: nil),
                                                                 primary: .done, secondary: nil)
        XCTAssertTrue(routed.sent)
        let cardsBefore = history.conversations.first?.cards.count ?? 0
        XCTAssertEqual(cardsBefore, 1, "the router card is in History")

        let card = await lens.presentDecisionCard(confirm, rail: confirmRail, until: Date().addingTimeInterval(0.3), task: 5)
        XCTAssertTrue(card.sent)
        let gone = await waitFor(2) { lens.debugCardIdForTests == nil }
        XCTAssertTrue(gone)
        await settle()
        let record = try XCTUnwrap(history.conversations.first)
        XCTAssertEqual(record.cards.count, cardsBefore, "no History card for the machine card")
        let words = ["Send this", "Sam Patel", "Running ten minutes late"]
        let written = record.cards.map(\.summary) + record.lines.map(\.text)
        XCTAssertFalse(written.contains { text in words.contains { text.contains($0) } })
        XCTAssertFalse(words.contains { (conversation.lastShownCard?.text ?? "").contains($0) }, "no save-that ground")
        XCTAssertFalse(conversation.lastCardLines.contains { line in words.contains { line.contains($0) } })
    }

    // MARK: B3: no keep-alive repaint

    /// Crit B3: keep-alive repaints reset the focus, so none runs while a decision card is up (hosted); the pure rule
    /// says the same for a machine slot while a pinned tool card keeps its two minutes (hostless).
    func testDecisionCardIsNeverKeepAliveRepainted() async {
        let (lens, _, _, pump) = await makeLens()
        defer { pump.cancel() }
        lens.keepAliveProven = true                    // H4 passed: keep-alive allowed
        XCTAssertTrue(lens.debugKeepAliveRunningForTests, "the resting lens is kept awake")
        let card = await lens.presentDecisionCard(question, rail: questionRail, until: nil, task: 1)
        XCTAssertTrue(card.sent)
        XCTAssertFalse(lens.debugKeepAliveRunningForTests, "no keep-alive while the decision card is up")
        voice(lens, .paused(.userPinch))
        voice(lens, .listening)
        XCTAssertFalse(lens.debugKeepAliveRunningForTests)
        lens.clearCard(id: card.cardId, reason: "done")
        XCTAssertTrue(lens.debugKeepAliveRunningForTests, "back once it left")

        let frame = LensFrames.card(id: "h_test", question, rail: questionRail)
        var slot = LensCardSlot(card: frame, sentAt: 100, pinned: true, fixedDeadline: 220, restingRail: questionRail)
        slot.origin = .machine
        XCTAssertFalse(LensSendPolicy.keepAliveCardAllowed(slot: slot, lastInputAt: 100, now: 101, cardDeadline: nil))
        slot.origin = .tool
        XCTAssertTrue(LensSendPolicy.keepAliveCardAllowed(slot: slot, lastInputAt: 100, now: 101, cardDeadline: nil),
                      "a pinned tool card keeps its two minutes")
    }

    // MARK: B7: what the model hears

    /// B7: the context block's "Lens shows" line names a machine card, never its words.
    func testLensShowsSummaryHidesMachineCardText() async {
        let (lens, _, _, pump) = await makeLens()
        defer { pump.cancel() }
        let card = await lens.presentDecisionCard(confirm, rail: confirmRail, until: nil, task: 3)
        XCTAssertTrue(card.sent)
        let summary = lens.lensShowsSummary ?? ""
        XCTAssertTrue(summary.hasPrefix("Lens shows: a question from your machine (task 3)."), summary)
        for word in ["Send this", "Sam Patel", "gmail", "Running", "Decline", "Approve"] {
            XCTAssertFalse(summary.contains(word), word)
        }
        // An app card's summary still names its words.
        _ = await lens.presentAppCard(.answer(hero: "£3.95", lines: ["Pret flat white"], provenance: nil),
                                      rail: LensRail(.listening, primary: .done))
        XCTAssertTrue((lens.lensShowsSummary ?? "").contains("£3.95"))
    }

    // MARK: B3, B14: the pinch guard

    /// Crit B3 and B14: a decision button counts only on the frame the lens shows now, at least 1.0 s after every send
    /// of it (machine questions included), and once per card. Anything else is dropped with `hands_pinch_ignored`.
    func testGuardRearmsOnEveryTransmitAndAfterSpeech() async {
        let log = tempLog()
        let (lens, display, events, pump) = await makeLens(log: log)
        defer { pump.cancel() }

        // A machine question: 1.0 s like an OK (not 0.5 s like a model choice card).
        let ask = await lens.presentDecisionCard(question, rail: questionRail, until: nil, task: 2)
        guard let askId = ask.cardId else { return XCTFail("the question card went up") }
        XCTAssertTrue(askId.hasPrefix(HandsLensCopy.decisionFramePrefix))
        tap(lens, .choiceA, askId)
        await settle(0.6)
        tap(lens, .choiceA, askId)
        await settle()
        XCTAssertTrue(events.actions.isEmpty, "no pinch counts inside 1.0 s")
        await settle(0.5)
        tap(lens, .choiceA, askId)
        await settle()
        XCTAssertEqual(events.actions.map(\.0), [.choiceA], "armed after 1.0 s")
        tap(lens, .choiceB, askId)
        await settle()
        XCTAssertEqual(events.actions.count, 1, "a second decision on the same card is dropped")

        // An OK: armed, then Aster speaks over it (Speaking · Stop) and the rail comes back: each send re-arms it.
        let ok = await lens.presentDecisionCard(confirm, rail: confirmRail, until: nil, task: 3)
        guard let okId = ok.cardId else { return XCTFail("the OK card went up") }
        tap(lens, .approve, askId)                     // the question card left the lens: stale
        await settle(1.1)
        voice(lens, .speaking)
        let speaking = await waitFor { display.currentFrame?.id == okId && display.currentFrame?.rail?.primary == .stop }
        XCTAssertTrue(speaking)
        tap(lens, .approve, okId)                      // the lens shows Stop on it now
        tap(lens, .stop, okId)                         // Stop is not a decision: it goes on
        voice(lens, .listening)
        let back = await waitFor { display.currentFrame?.id == okId && display.currentFrame?.rail?.primary == .decline }
        XCTAssertTrue(back)
        tap(lens, .approve, okId)                      // just after the rail came back
        tap(lens, .approve, "h_unknown")               // a machine frame this lens never showed
        await settle()
        XCTAssertEqual(events.actions.map(\.0), [.choiceA, .stop])
        await settle(1.1)
        tap(lens, .approve, okId)
        await settle()
        XCTAssertEqual(events.actions.last.map { [$0.0] }, [.approve])
        XCTAssertEqual(events.actions.last?.1, okId)

        let ignored = records(log, "hands_pinch_ignored")
        XCTAssertEqual(ignored.compactMap { $0.data["why"]?.stringValue },
                       ["early", "early", "duplicate", "stale", "stale", "early", "stale"])
        XCTAssertTrue(ignored.allSatisfy { $0.data["frame_id"] != nil && $0.data["action"] != nil })
    }
}

// MARK: - Next phone build: the w2-cloud-bridge merge (int-next-3 fix-up)

extension HandsLensHostTests {
    /// The merge put s1025 r2's acknowledged-card guard ahead of the machine's line (B7) in `lensShowsSummary`: the model
    /// hears that a decision card is on the lens only once the glasses took it, the same acknowledgement that arms its
    /// pinch guard. While its send is on its way it is not named; acknowledged, it is ("a question from your machine
    /// (task 3)", never its words); a send that timed out never names it. (LensDisplay's Debug hold now takes a decision
    /// card's send too.)
    func testLensShowsSummaryNamesADecisionCardOnlyOnceTheGlassesTookIt() async {
        let content = confirm
        let rail = confirmRail
        for ok in [true, false] {
            let (lens, display, _, pump) = await makeLens()
            display.debugHoldCardSendsForTests = true
            let shown = Task { @MainActor in await lens.presentDecisionCard(content, rail: rail, until: nil, task: 3) }
            let held = await waitFor { display.debugHeldSendCountForTests > 0 }
            XCTAssertTrue(held, "the card's send is on its way (ok \(ok))")
            XCTAssertNotNil(lens.debugCardIdForTests, "installed (ok \(ok))")
            XCTAssertNil(lens.lensShowsSummary, "not named before the glasses took it (ok \(ok))")
            display.debugAnswerHeldSendsForTests(ok: ok)
            let result = await shown.value
            XCTAssertEqual(result.sent, ok)
            if ok {
                let summary = lens.lensShowsSummary ?? "nil"
                XCTAssertTrue(summary.hasPrefix("Lens shows: a question from your machine (task 3)."), summary)
                XCTAssertFalse(summary.contains("Sam Patel"), summary)
            } else {
                XCTAssertNil(lens.lensShowsSummary, "a card that never arrived is never named")
            }
            pump.cancel()
        }
    }
}
