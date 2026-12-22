// Wave 2 capture C6 (docs/wave2/capture-design.md §2.6 with its Critique B3, B4 and M13; Wave 2 schedule, shared
// infrastructure 6): capture's Add and picks in the one DecisionPinchGuard, and its decision cards holding the lens, on the
// REAL LensController, hosted (inside the Debug app: no DAT, no glasses) on LensDisplay's Debug stand-in for an attached
// display, as HandsLensHostTests does for the machine's cards. A synthetic capture card goes up through
// presentAppCard(.capture(...), rail:, origin: .provider), in these tests only: nothing in the app presents one yet (C8).
// - Add and the picks count only 0.8 s after each transmit of the card (the first send, the rail coming back after
//   Speaking · Stop) and once per card; a dropped pinch is `lens_action {guarded, since_ms}`; the machine's `h_` cards keep
//   their 1.0 s rule and their `hands_pinch_ignored` events.
// - A capture card that asks (Add, a pick) holds the lens like the machine's (`decisionCardUp`, lensBusyReason
//   "decision", so leave-now's presentProactiveCard answers busy); an Added card does not. The machine's deliveries (the
//   hands lines, ToolRouter's job delivery gate) hold for it as for the machine's own card, the control.
// - C5's wiring: the card is never Kept or Last card (a new topic clears it, reason new_topic), and Forget everything takes it.
// The pinches carry the glasses' own rendition age (`sinceSendMs`) where a test needs an exact age, so a slow simulator
// never moves a pinch across an arm delay. Nothing here says what the glasses do with focus, dimming or a pinch [HW H3, H4].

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
final class CaptureLensGateHostTests: XCTestCase {
    private var dirs: [URL] = []

    override func tearDown() async throws {
        for dir in dirs { try? FileManager.default.removeItem(at: dir) }
        dirs = []
        try await super.tearDown()
    }

    private func tempLog() -> ProbeLog {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("capture-lens-\(UUID().uuidString)")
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

    /// A live conversation whose stand-in display is attached and started (the lens is up), as HandsLensHostTests makes it.
    private func makeLens(log: ProbeLog) async -> (LensController, LensDisplay, LensEvents, Task<Void, Never>) {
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

    /// A lens pinch as the glasses report it; `age` (ms) is the glasses' own rendition age when the test needs an exact one.
    private func tap(_ lens: LensController, _ action: LensAction, _ frameId: String, age: Double? = nil) {
        lens.debugTapForTests(LensActionTap(action: action, frameId: frameId, nonce: "n", monoNs: ProbeClock.monoNs(),
                                            sinceSendMs: age))
    }

    private func records(_ log: ProbeLog, _ ev: String) -> [ProbeRecord] { log.tail(limit: 1000).filter { $0.ev == ev } }

    /// The capture drops (`lens_action` with a `guarded` code), oldest first.
    private func guarded(_ log: ProbeLog) -> [ProbeRecord] { records(log, "lens_action").filter { $0.data["guarded"] != nil } }

    // Synthetic capture cards, as CaptureCard's builders make them.
    private let add = CaptureCard(stage: .confirm, want: .calendar, label: "Add to calendar?",
                                  items: [.init(date: "Sat 31 Oct", time: "10:00–18:00", start: "10:00",
                                                title: "Northbridge Hackathon", detail: "Shoreditch Town Hall")])
    private let pick = CaptureCard(stage: .choose, want: .calendar, label: "Add which? · 3 found",
                                   items: [.init(date: "Sat 31 Oct", time: "10:00–18:00", start: "10:00", title: "Hackathon"),
                                           .init(date: "Sun 1 Nov", time: "14:00", start: "14:00", title: "Demo day"),
                                           .init(date: "Mon 2 Nov", time: "18:30", start: "18:30", title: "Social")])
    private let added = CaptureCard(stage: .added, want: .calendar, label: "Added to calendar",
                                    items: [.init(date: "Sat 31 Oct", time: "10:00–18:00", start: "10:00",
                                                  title: "Northbridge Hackathon")])
    private let reading = CaptureCard(stage: .reading, want: .calendar, label: "Reading the date", since: "since 14:02")

    /// The card goes up as the capture run will put it up (C8): origin `.provider`, its own rail; the id it got.
    private func present(_ lens: LensController, _ card: CaptureCard) async -> String? {
        await lens.presentAppCard(.capture(card), rail: card.rail(.listening), origin: .provider).cardId
    }

    // MARK: The arm delay (critique B3)

    func testEarlyPinchOnAddIsDropped() async {
        let log = tempLog()
        let (lens, display, events, pump) = await makeLens(log: log)
        defer { pump.cancel() }
        guard let id = await present(lens, add) else { return XCTFail("the Add card went up") }
        XCTAssertTrue(id.hasPrefix(CaptureCard.idPrefix), id)
        XCTAssertEqual(display.currentFrame?.id, id)
        XCTAssertEqual(display.currentFrame?.rail?.primary, .add, "Add is the focused primary")
        tap(lens, .add, id)                       // as the card appears
        tap(lens, .add, id, age: 790)             // just inside the arm delay, by the glasses' own clock
        await settle()
        XCTAssertTrue(events.actions.isEmpty, "no Add counts inside 0.8 s of the transmit")
        XCTAssertEqual(lens.debugCardIdForTests, id, "the card stays")
        let drops = guarded(log)
        XCTAssertEqual(drops.compactMap { $0.data["guarded"]?.stringValue }, ["decision_early", "decision_early"])
        XCTAssertTrue(drops.allSatisfy { ($0.data["since_ms"]?.intValue ?? 9_999) < 800 })
        XCTAssertTrue(drops.allSatisfy { $0.data["frame_id"]?.stringValue == id && $0.data["action"]?.stringValue == "add" })
        XCTAssertTrue(drops.allSatisfy { $0.data["source"]?.stringValue == "lens" })
        XCTAssertTrue(records(log, "hands_pinch_ignored").isEmpty, "a capture drop is not a machine drop")
        // Cancel is never held back (the safe side), and goes on as a plain lens action.
        tap(lens, .cancel, id)
        await settle()
        XCTAssertEqual(events.actions.map(\.0), [.cancel])
        XCTAssertEqual(guarded(log).count, 2)
    }

    func testPinchAfterArmIsForwarded() async {
        let log = tempLog()
        let (lens, display, events, pump) = await makeLens(log: log)
        defer { pump.cancel() }
        guard let id = await present(lens, add) else { return XCTFail("the Add card went up") }
        await settle(0.85)
        tap(lens, .add, id, age: 800)             // exactly the arm delay
        await settle()
        XCTAssertEqual(events.actions.map(\.0), [.add], "armed 0.8 s after the transmit")
        XCTAssertEqual(events.actions.first?.1, id)
        // Once per card: a second Add on the same card would be a second write.
        await settle(0.85)
        tap(lens, .add, id)
        await settle()
        XCTAssertEqual(events.actions.count, 1)
        XCTAssertEqual(guarded(log).compactMap { $0.data["guarded"]?.stringValue }, ["decision_duplicate"])
        XCTAssertNotNil(guarded(log).last?.data["since_ms"]?.intValue)

        // The pick card: 1 and 2 arm the same way.
        guard let pickId = await present(lens, pick) else { return XCTFail("the pick card went up") }
        XCTAssertEqual(display.currentFrame?.rail, pick.rail(.listening))
        tap(lens, .choiceB, pickId, age: 500)
        tap(lens, .add, id)                       // the Add card left the lens: another frame is shown now
        await settle(0.85)
        tap(lens, .choiceA, pickId, age: 850)
        await settle()
        XCTAssertEqual(events.actions.map(\.0), [.add, .choiceA])
        XCTAssertEqual(events.actions.last?.1, pickId)
        XCTAssertEqual(guarded(log).compactMap { $0.data["guarded"]?.stringValue },
                       ["decision_duplicate", "decision_early", "decision_not_on_lens"])
        XCTAssertNil(guarded(log).last?.data["since_ms"], "nothing was compared for a frame not on the lens")

        // An armed card the display no longer shows (the wearer's dismiss, no transmit since): stale.
        guard let againId = await present(lens, add) else { return XCTFail("the Add card went up again") }
        await settle(0.85)
        display.debugStopByGlassesForTests()
        tap(lens, .add, againId, age: 900)
        await settle()
        XCTAssertEqual(events.actions.count, 2, "a pinch on a card the lens no longer shows never acts")
        XCTAssertEqual(guarded(log).last?.data["guarded"]?.stringValue, "decision_stale")
        XCTAssertTrue(records(log, "hands_pinch_ignored").isEmpty)
    }

    /// Critique B3: every transmit re-arms. Aster speaks over the card (Speaking · Stop: Add is not on the lens), the rail
    /// comes back with the focus on Add, and the 0.8 s start again from that transmit.
    func testResendRearms() async {
        let log = tempLog()
        let (lens, display, events, pump) = await makeLens(log: log)
        defer { pump.cancel() }
        guard let id = await present(lens, add) else { return XCTFail("the Add card went up") }
        await settle(0.85)
        voice(lens, .speaking)
        let speaking = await waitFor { display.currentFrame?.id == id && display.currentFrame?.rail?.primary == .stop }
        XCTAssertTrue(speaking)
        tap(lens, .add, id, age: 900)             // armed by the first send, but the lens shows Stop on it now
        tap(lens, .stop, id)                      // Stop is not a decision: it goes on
        voice(lens, .listening)
        let back = await waitFor { display.currentFrame?.id == id && display.currentFrame?.rail?.primary == .add }
        XCTAssertTrue(back, "the rail came back")
        tap(lens, .add, id)                       // just after the rail came back
        await settle()
        XCTAssertEqual(events.actions.map(\.0), [.stop])
        await settle(0.85)
        tap(lens, .add, id, age: 820)
        await settle()
        XCTAssertEqual(events.actions.map(\.0), [.stop, .add], "armed again 0.8 s after the rail came back")
        XCTAssertEqual(guarded(log).compactMap { $0.data["guarded"]?.stringValue }, ["decision_not_on_lens", "decision_early"])
        // Under Mic off the card keeps Add · Cancel (C5), and that send re-arms too.
        guard let next = await present(lens, add) else { return XCTFail("a new Add card") }
        await settle(0.85)
        voice(lens, .paused(.userPinch))
        let paused = await waitFor { display.currentFrame?.id == next && display.currentFrame?.rail?.word == .micOff }
        XCTAssertTrue(paused)
        XCTAssertEqual(display.currentFrame?.rail, add.rail(.micOff))
        tap(lens, .add, next)
        await settle()
        XCTAssertEqual(guarded(log).last?.data["guarded"]?.stringValue, "decision_early")
        XCTAssertEqual(events.actions.count, 2)
    }

    /// The machine's `h_` cards keep their 1.0 s rule and their own `hands_pinch_ignored` events (HandsLensHostTests pins
    /// the sequence): at 850 ms a capture Add counts and a machine choice does not.
    func testMachineCardKeepsItsOneSecondRule() async {
        let log = tempLog()
        let (lens, _, events, pump) = await makeLens(log: log)
        defer { pump.cancel() }
        let question = LensContent.answer(hero: "Which airport?", lines: ["1 \u{00B7} Heathrow only", "2 \u{00B7} Gatwick or Luton"],
                                          provenance: nil)
        let ask = await lens.presentDecisionCard(question, rail: LensRail(.listening, primary: .choiceA, secondary: .choiceB),
                                                 until: nil, task: 2)
        guard let askId = ask.cardId else { return XCTFail("the machine's question went up") }
        XCTAssertTrue(askId.hasPrefix(HandsLensCopy.decisionFramePrefix))
        await settle(0.9)
        tap(lens, .choiceA, askId, age: 850)
        await settle()
        XCTAssertTrue(events.actions.isEmpty, "850 ms is early for the machine's card")
        XCTAssertEqual(records(log, "hands_pinch_ignored").compactMap { $0.data["why"]?.stringValue }, ["early"])
        XCTAssertEqual(records(log, "hands_pinch_ignored").first?.data["since_card_ms"]?.intValue, 850)
        XCTAssertTrue(guarded(log).isEmpty, "a machine drop keeps its own event")
        await settle(0.2)
        tap(lens, .choiceA, askId, age: 1_000)
        await settle()
        XCTAssertEqual(events.actions.map(\.0), [.choiceA], "armed at 1.0 s")

        // The same age on a capture card counts.
        guard let id = await present(lens, add) else { return XCTFail("the Add card went up") }
        await settle(0.9)
        tap(lens, .add, id, age: 850)
        await settle()
        XCTAssertEqual(events.actions.map(\.0), [.choiceA, .add])
        XCTAssertEqual(records(log, "hands_pinch_ignored").count, 1)
    }

    // MARK: One owner of the lens (critique M13; schedule shared infra 6)

    func testCaptureConfirmCardHoldsTheLens() async throws {
        let log = tempLog()
        let (lens, _, _, pump) = await makeLens(log: log)
        defer { pump.cancel() }
        XCTAssertFalse(lens.decisionCardUp)
        let shownAdd = await present(lens, add)
        let id = try XCTUnwrap(shownAdd)
        XCTAssertTrue(lens.decisionCardUp)
        XCTAssertEqual(lens.lensBusyReason, "decision")
        let leave = await lens.presentProactiveCard(.leave(LensV2Samples.leaveAsked()), rail: LensRail(.listening, primary: .done),
                                                    origin: .provider)
        XCTAssertEqual(leave, .busy("decision"), "leave-now's card waits")
        XCTAssertEqual(lens.debugCardIdForTests, id, "nothing replaced the Add card")
        // The pick card holds it too; the model sees the stage and the date, never the title.
        let shownPick = await present(lens, pick)
        let pickId = try XCTUnwrap(shownPick)
        XCTAssertTrue(lens.decisionCardUp)
        XCTAssertEqual(lens.lensBusyReason, "decision")
        XCTAssertEqual(lens.debugCardIdForTests, pickId)
        let summary = lens.lensShowsSummary ?? "nil"
        XCTAssertTrue(summary.hasPrefix("Lens shows: capture card from the phone: \"Add which? · 3 found\""), summary)
        XCTAssertFalse(summary.contains("Hackathon"), summary)
    }

    /// The machine's side reads the same rule: with an Add card up its job deliveries hold (handsDecisionCardUp, and
    /// ToolRouter's delivery gate through toolRouterCurrentCard) and the hands lens card age is nil; an Added card is an
    /// ordinary card there. The control (c5c6 skeptic): the machine's own decision card still holds both, now that the
    /// delivery gate reads `DecisionCards` (its `h_` frame) instead of the prefix alone. A ConversationController and a
    /// ToolRouter on a stub server that is never called, as HandsLensHostTests wires them.
    func testTheMachinesDeliveriesHoldForACaptureDecisionCard() async throws {
        let base = URL(string: "https://stub.aster.invalid/")!
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: base.absoluteString)
        let api = AsterAPI(baseURL: base, testDevice: device, session: URLSession(configuration: .ephemeral))
        let log = tempLog()
        let (lens, _, _, pump) = await makeLens(log: log)
        defer { pump.cancel() }
        let tools = ToolRouter(api: api)
        let conversation = ConversationController(realtime: RealtimeClient(), audio: AudioRoute(), lens: LensDisplay(),
                                                  tools: tools, speech: SpeechSource(), api: api)
        conversation.micGate = MicGate(track: SilentTrack(), earcons: SilentEarcons())
        conversation.lensController = lens
        let shownAdd = await present(lens, add)
        let id = try XCTUnwrap(shownAdd)
        XCTAssertEqual(conversation.toolRouterCurrentCard()?.id, id)
        XCTAssertTrue(conversation.handsDecisionCardUp)
        XCTAssertNil(conversation.handsLensCardAge, "a decision card is not an answer he is reading")
        XCTAssertTrue(tools.deliveryGate.decisionCardUp, "the job delivery gate holds")
        let shownPick = await present(lens, pick)
        _ = try XCTUnwrap(shownPick)
        XCTAssertTrue(conversation.handsDecisionCardUp)
        XCTAssertTrue(tools.deliveryGate.decisionCardUp)
        let shownAdded = await present(lens, added)
        _ = try XCTUnwrap(shownAdded)
        XCTAssertFalse(conversation.handsDecisionCardUp)
        XCTAssertNotNil(conversation.handsLensCardAge)
        XCTAssertFalse(tools.deliveryGate.decisionCardUp)
        // The control: the machine's question (an h_ frame, origin .machine) holds the hands lines and the job delivery gate.
        let question = LensContent.answer(hero: "Which airport?", lines: ["1 \u{00B7} Heathrow only", "2 \u{00B7} Gatwick or Luton"],
                                          provenance: nil)
        let ask = await lens.presentDecisionCard(question, rail: LensRail(.listening, primary: .choiceA, secondary: .choiceB),
                                                 until: nil, task: 2)
        let askId = try XCTUnwrap(ask.cardId)
        XCTAssertTrue(askId.hasPrefix(HandsLensCopy.decisionFramePrefix))
        XCTAssertEqual(conversation.toolRouterCurrentCard()?.id, askId)
        XCTAssertTrue(conversation.handsDecisionCardUp, "the machine's card holds the hands lines")
        XCTAssertNil(conversation.handsLensCardAge)
        XCTAssertTrue(tools.deliveryGate.decisionCardUp, "the machine's card holds the job delivery gate")
    }

    func testAddedCardIsNotADecisionCard() async throws {
        let log = tempLog()
        let (lens, _, events, pump) = await makeLens(log: log)
        defer { pump.cancel() }
        let shownAdded = await present(lens, added)
        let id = try XCTUnwrap(shownAdded)
        XCTAssertFalse(lens.decisionCardUp)
        XCTAssertNil(lens.lensBusyReason)
        // Done and Undo are never held back.
        tap(lens, .undo, id)
        await settle()
        XCTAssertEqual(events.actions.map(\.0), [.undo])
        XCTAssertTrue(guarded(log).isEmpty)
        // A card nobody asked for may replace it.
        let leave = await lens.presentProactiveCard(.leave(LensV2Samples.leaveAsked()), rail: LensRail(.listening, primary: .done),
                                                    origin: .provider)
        guard case .sent = leave else { return XCTFail("\(leave)") }
        // Nor is the reading card a decision card.
        let shownReading = await present(lens, reading)
        _ = try XCTUnwrap(shownReading)
        XCTAssertFalse(lens.decisionCardUp)
    }

    // MARK: C5's wiring: never Kept or Last card; Forget everything

    /// A new topic's answer starts while the Add card is young and unheard: an ordinary card would be demoted to the Kept
    /// row and Last card. The capture card is cleared instead (reason new_topic; C8 parks the item), and neither "show that
    /// again" nor the Kept row ever brings it back with Add on it.
    func testCaptureCardNeverKeptOrLastCard() async throws {
        let log = tempLog()
        let (lens, _, _, pump) = await makeLens(log: log)
        defer { pump.cancel() }
        let shownAdd = await present(lens, add)
        let id = try XCTUnwrap(shownAdd)
        XCTAssertEqual(lens.debugCardOriginForTests, .provider)
        voice(lens, .hearing, addressedTurns: 1)
        voice(lens, .thinking, addressedTurns: 1)
        voice(lens, .speaking, addressedTurns: 1)
        XCTAssertNil(lens.debugCardIdForTests, "the new topic cleared it")
        XCTAssertNil(lens.keptCard, "never Kept")
        XCTAssertNil(lens.debugKeptCardIdForTests)
        XCTAssertFalse(lens.lastCardAvailable, "never Last card")
        let cleared = records(log, "lens_card_cleared").filter { $0.data["frame_id"]?.stringValue == id }
        XCTAssertEqual(cleared.compactMap { $0.data["reason"]?.stringValue }, ["new_topic"])
        XCTAssertEqual(cleared.first?.data["last_card"], .bool(false))
        XCTAssertTrue(records(log, "lens_card_kept").isEmpty)
        voice(lens, .listening, addressedTurns: 1)
        XCTAssertFalse(lens.reshowLastKept())
        let again = await lens.showAgain()
        XCTAssertFalse(again, "show that again never brings it back")
        XCTAssertFalse(lens.debugRecentTextsForTests.contains { $0.contains("Hackathon") || $0.contains("Sat 31 Oct") }, "never Recent")
        // Done on an Added card: no Last card either. The control: the same words as an answer card become Last card.
        let shownAdded = await present(lens, added)
        let addedId = try XCTUnwrap(shownAdded)
        lens.clearCard(id: addedId, reason: "done")
        XCTAssertFalse(lens.lastCardAvailable)
        // The v1 count of a capture frame is its legacy form's (LensDisplay's own line).
        let frame = LensFrames.card(id: "e_test", .capture(add), rail: add.rail(.listening))
        XCTAssertEqual(LensDisplay.visibleCharacters(frame),
                       LensDisplay.visibleCharacters(LensFrames.card(id: "e_test", add.legacy, rail: add.rail(.listening))))
    }

    func testForgetEverythingTakesTheCaptureCard() async throws {
        let log = tempLog()
        let (lens, _, _, pump) = await makeLens(log: log)
        defer { pump.cancel() }
        let shownAdd = await present(lens, add)
        _ = try XCTUnwrap(shownAdd)
        XCTAssertTrue(lens.decisionCardUp)
        lens.forgetEverything()
        XCTAssertNil(lens.debugCardIdForTests, "only the machine's decision card stays at the wipe")
        XCTAssertFalse(lens.decisionCardUp)
        XCTAssertNil(lens.lensBusyReason)
        XCTAssertFalse(lens.lastCardAvailable)
        XCTAssertNil(lens.keptCard)
    }

    // MARK: The merge of main's late card (quality round 3, s1025 r3 T6)

    /// Since main's round 3 a card whose send times out on the started display stays installed for
    /// `LensTiming.slowCardGrace`, so the latest-wins resend can bring it up (`card_late_ok`), while its sender is told
    /// "not sent". Main spares the machine's decision card: its coordinator owns one only when it was sent and gives the
    /// item to the phone otherwise. A capture card is owned the same way, at every stage: the run notes the reading card,
    /// the Add or pick card and the Added card (whose Undo the lens answers) only when presentAppCard answers sent, and
    /// otherwise parks the item on the phone ("It's on your phone to add.") or says the line itself. Kept for the grace, a
    /// resend landing late put Add, a pick or Undo on the lens with nothing to answer the pinch. So a capture card goes at
    /// once, as before the late card: never kept, never named, never sent again (`card_slow_dropped` why "capture").
    func testACaptureCardWhoseSendTimesOutGoesAtOnce() async {
        for card in [add, pick, added, reading] {
            let stage = card.stage.rawValue
            let log = tempLog()
            let (lens, display, _, pump) = await makeLens(log: log)
            defer { pump.cancel() }
            if display.state != .started { _ = await display.startDisplay() }
            let started = await waitFor { display.state == .started && lens.availability == .available }
            XCTAssertTrue(started, "\(stage): the stand-in display is started and the lens is up")
            display.debugHoldCardSendsForTests = true
            let shown = Task { @MainActor in
                await lens.presentAppCard(.capture(card), rail: card.rail(.listening), origin: .provider)
            }
            let held = await waitFor { display.debugHeldSendCountForTests > 0 }
            XCTAssertTrue(held, "\(stage): the card's send is on its way")
            guard let id = lens.debugCardIdForTests, id.hasPrefix(CaptureCard.idPrefix) else {
                display.debugAnswerHeldSendsForTests(ok: false)
                _ = await shown.value
                XCTFail("\(stage): the capture card went in: \(lens.debugCardIdForTests ?? "nil")")
                continue
            }
            display.debugAnswerHeldSendsForTests(ok: false)   // the glasses' display timeout, on the started display
            let result = await shown.value
            XCTAssertFalse(result.sent, "\(stage): not sent, so the run parks the item or says its line")
            XCTAssertEqual(lens.availability, .available, "\(stage): a timeout on a started display is slow, not a loss")
            XCTAssertNil(lens.debugCardIdForTests, "\(stage): gone at once, never kept for the grace")
            XCTAssertFalse(lens.decisionCardUp, stage)
            XCTAssertEqual(records(log, "card_slow_dropped").filter { $0.data["frame_id"] == .string(id) }.map { $0.data["why"] },
                           [.string("capture")], stage)
            // Sends recover: whatever is still out is acknowledged.
            await settle()
            display.debugAnswerHeldSendsForTests(ok: true)
            await settle()
            XCTAssertNil(lens.debugCardIdForTests, stage)
            XCTAssertNil(lens.acknowledgedCardId, "\(stage): never the slot's card the glasses took")
            XCTAssertNil(lens.lensShowsSummary, "\(stage): never named")
            XCTAssertTrue(records(log, "card_late_ok").filter { $0.data["frame_id"] == .string(id) }.isEmpty, stage)
            // The next frame the state calls for is a state frame: the capture card is never sent again.
            voice(lens, .hearing)
            await settle()
            XCTAssertEqual(display.debugHeldSendCountForTests, 0, "\(stage): no send of the card after the drop")
            XCTAssertTrue(display.currentFrame?.id.hasPrefix("state:") ?? false, "\(stage): \(display.currentFrame?.id ?? "nil")")
        }
    }
}
