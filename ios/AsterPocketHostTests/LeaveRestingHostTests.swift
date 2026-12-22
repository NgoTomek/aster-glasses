// Wave 2 leave-now L14 (docs/wave2/leave-now-design.md §6.8, §6.9 with its critique A1, A2, B8, B10, C4, E): the leave
// card as the resting `Mic off · Talk` frame's variant, HOSTED. The REAL LensController on LensDisplay's Debug stand-in for
// an attached display (the S1023LensGateHostTests harness, so display starts are counted) and a LeaveNowController on stub
// sources with a hand-moved clock (LeaveNowHostTests' ManualLeaveClock), wired the way AppModel and AppModel+Leave wire
// them: AppModel's idle-start reading and its refreshIdleStart (`refresh` here), its $mirror re-ask, the provider, the two
// hook lists, the lens-event loop's tap line (a tap leave-now keeps stops there; every other event goes on to where the
// conversation would get it), and the surface read from the live objects. No conversation runs unless a test starts one.
// The phone's gate reading and the notification center are test doubles. Synthetic trips and public-landmark coordinates
// only. Nothing here is hardware-verified.

import Combine
import XCTest
@testable import AsterPocket

// MARK: - Leave-now's stub sources

@MainActor
private final class OneEventCalendar: LeaveCalendarReading {
    var events: [LeaveCalendarEvent]
    var access: CalendarAccess = .full
    var onChange: (() -> Void)?
    init(_ events: [LeaveCalendarEvent]) { self.events = events }
    func read(now: Date) -> LeaveCalendarRead { LeaveCalendarRead(events: events, access: .full, protectedData: true) }
}

@MainActor
private final class HomeLocation: LeaveLocating {
    var authorization: LocationAuth = .whenInUse
    var precise = true
    var onAuthorizationChange: (() -> Void)?
    let at: LeaveCoordinate
    let clock: ManualLeaveClock
    /// The motion coprocessor's last minutes (critique C4 reads them for the layout).
    var motion: [LeaveActivity] = []
    /// Clock seconds the motion query takes: every tick asks for it first, so a tick waits this long (in flight).
    var motionDelay: Double = 0
    init(_ at: LeaveCoordinate, clock: ManualLeaveClock) {
        self.at = at
        self.clock = clock
    }
    func requestFix() async -> LeaveFix? { LeaveFix(coordinate: at, accuracy: 25, at: clock.now) }
    func recentMotion(now: Date) async -> [LeaveActivity] {
        if motionDelay > 0 { await clock.sleep(motionDelay) }
        return motion
    }
    func requestWhenInUse() {}
    func requestAlways() {}
    func requestTemporaryPrecise() {}
}

@MainActor
private final class FourteenMinuteWalk: LeaveRouting {
    func walk(from: LeaveCoordinate, to: LeaveCoordinate) async -> LeaveFetch<LeaveETA> {
        .ok(LeaveETA(travelSeconds: 14 * 60, distance: 1_100))
    }
    func transit(from: LeaveCoordinate, to: LeaveCoordinate, arriveBy: Date) async -> LeaveFetch<LeaveETA> { .failed("mk_5") }
    func search(_ text: String, near center: LeaveCoordinate, spanDegrees: Double) async -> LeaveFetch<[LeavePlaceCandidate]> {
        .ok([])
    }
    func geocode(_ text: String) async -> LeaveFetch<[LeavePlaceCandidate]> { .ok([]) }
}

/// The controller's alert changes, as they reach a notifier.
@MainActor
private final class AlertLog: LeaveNotifying {
    private(set) var applied: [LeaveNoticeChanges] = []
    func apply(_ changes: LeaveNoticeChanges) { applied.append(changes) }
    var removed: [String] { applied.flatMap(\.remove) }
    var pending: [String] { (applied.last?.pending ?? []).map(\.id) }
}

// MARK: - Harness

@MainActor
private final class RestingHarness {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("leave-resting-\(UUID().uuidString)")
    let log: ProbeLog
    let display: LensDisplay
    let lens: LensController
    let conversation: ConversationController
    let tools: ToolRouter
    let clock: ManualLeaveClock
    let location: HomeLocation
    let leaveNow: LeaveNowController
    let notifier = AlertLog()
    let suite = "leave-resting-\(UUID().uuidString)"
    let defaults: UserDefaults
    let zone: TimeZone
    /// What the lens's foreground gate reads (S1023 L2): Aster in front by default.
    var gate = LensGateReading.open
    /// The glasses' reports, as AppModel's idle-start reading and the surface closure read them.
    var don = "donned"
    var hinge = "open"
    /// A voice session exists (AppModel's `!isVoiceCold`): the conversation owns the display.
    var voiceLive = false
    /// What AppModel's lens-event loop handed on (to the conversation) after the leave-now line.
    private(set) var passedOn: [LensControllerEvent] = []
    private var pump: Task<Void, Never>?
    private var mirrorSink: AnyCancellable?

    init(at start: Date, event: LeaveCalendarEvent, from home: LeaveCoordinate, zone: TimeZone) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = ProbeLog(directory: dir.appendingPathComponent("probe"))
        self.log = log
        self.zone = zone
        let display = LensDisplay(log: log)
        display.debugAcceptSendsForTests = true
        self.display = display
        lens = LensController(display: display, log: log)
        lens.dismissGraceSeconds = 0.05
        let base = URL(string: "https://stub.aster.invalid/")!
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: base.absoluteString)
        let api = AsterAPI(baseURL: base, testDevice: device, session: URLSession(configuration: .ephemeral))
        let tools = ToolRouter(api: api, log: log)
        self.tools = tools
        conversation = ConversationController(realtime: RealtimeClient(), audio: AudioRoute(), lens: LensDisplay(), tools: tools,
                                              speech: SpeechSource(), api: api, log: log)
        conversation.lensController = lens
        let clock = ManualLeaveClock(start)
        self.clock = clock
        let location = HomeLocation(home, clock: clock)
        self.location = location
        let defaults = UserDefaults(suiteName: suite)!
        self.defaults = defaults
        var x = ExperienceSettings()
        x.leaveTfL = false
        leaveNow = LeaveNowController(calendar: OneEventCalendar([event]), location: location, routing: FourteenMinuteWalk(),
                                      places: LeavePlaceCache(directory: dir.appendingPathComponent("LeaveNow")), clock: clock,
                                      log: log, defaults: defaults, settings: LeaveSettings(x))
        // Weak (never unowned): an idle show still in its settle when a test ends asks after the harness is gone.
        lens.displayStartGate = { [weak self] in self?.gate ?? .open }
        // As AppModel+Leave wires them (L12, L14).
        leaveNow.zone = { zone }
        leaveNow.uses24h = { true }
        leaveNow.notifier = notifier
        leaveNow.surface = { [weak self] in
            guard let self else { return LeaveSurface() }
            return LeaveSurface.live(conversation: self.conversation, lens: self.lens, don: self.don, hinge: self.hinge,
                                     notificationsAllowed: true, appActive: false)
        }
        lens.restingLeave = { [weak leaveNow] in leaveNow?.restingVariant() }
        lens.onRestingFrameSent.append { [weak leaveNow] id, ok in leaveNow?.restingFrameSent(frameId: id, ok: ok) }
        lens.onRestingFrameDismissed.append { [weak leaveNow] id in leaveNow?.restingFrameDismissed(frameId: id) }
        leaveNow.refreshResting = { [weak self] reason in self?.refresh(reason) }
        // AppModel's lens-event loop: the leave-now line after the setup and pairing frames' (none here), then the rest.
        let events = lens.events
        pump = Task { @MainActor [weak self] in
            for await event in events {
                guard let self else { return }
                if case .action(let action, let frameId, _) = event, self.leaveNow.restingTapped(action, frameId: frameId) {
                    continue
                }
                if case .cardCleared(let frameId, let reason) = event { self.leaveNow.cardCleared(frameId: frameId, reason: reason) }
                self.passedOn.append(event)
            }
        }
        // AppModel's $mirror re-ask: a resting frame that left or came re-decides.
        mirrorSink = lens.$mirror.map { $0?.frame.id }.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in self?.refresh("mirror") }
        }
        leaveNow.start()
    }

    /// AppModel.refreshIdleStart: the reading (the flag on, the session started, the lens attached when the stand-in is),
    /// the dismiss edges first, then the decision.
    func refresh(_ reason: String) {
        var i = IdleStartInputs()
        i.flagOn = true
        i.lensAttached = display.isAttached
        i.sessionStarted = true
        i.conversationLive = voiceLive || lens.conversationActive
        i.lensHidden = lens.availability == .hidden
        i.otherFrameUp = lens.otherPhoneFrameUp
        i.don = don
        i.hinge = hinge
        i.battery = 80
        lens.noteIdleStartInputs(i)
        let decision = IdleStartPolicy.wanted(i)
        lens.setIdleStartWanted(decision.wanted, reason: decision.wanted ? reason : decision.reason)
    }

    /// The device session's display attaches (no conversation): AppModel's lens_attached refresh shows the resting frame.
    func attach() async {
        display.debugAttachForTests()
        refresh("lens_attached")
        await settle()
    }

    func cleanUp() {
        pump?.cancel()
        mirrorSink = nil
        leaveNow.stop()
        lens.setIdleStartWanted(false, reason: "test_end")   // no idle show (its settle) outlives the test
        tools.cancelAll()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    func settle(_ seconds: Double = 0.2) async {
        await ManualLeaveClock.settle()
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        await ManualLeaveClock.settle()
    }

    /// Polls (real time) until `condition` holds; false after `timeout` seconds.
    func eventually(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            await ManualLeaveClock.settle()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    var mirrorId: String? { lens.mirror?.frame.id }
    var decision: LeavePushDecision? { leaveNow.lastOutput?.push }
    var ledger: LeaveLedger { LeaveLedger.load(from: defaults, zone: zone) }
    func records(_ ev: String) -> [[String: JSONValue]] { log.tail(limit: 800).filter { $0.ev == ev }.map(\.data) }
}

// MARK: - Tests

@MainActor
final class LeaveRestingHostTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let home = LeaveCoordinate(51.5290, -0.1255)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    /// S1023 L2: the phone in use (Aster in the background, unlocked): the app's own display starts wait.
    private let inUse = LensGateReading(appState: "background", protectedDataAvailable: true, lockNoticeAge: nil)
    private let locked = LensGateReading(appState: "background", protectedDataAvailable: false, lockNoticeAge: nil)

    private func t(_ hhmm: String, _ seconds: Double = 0) -> Date {
        monday.at(hhmm, in: london)!.addingTimeInterval(seconds)
    }

    /// The 10:00 ML lecture at Bush House (a structured location): a 14 min walk, leave 09:41, the heads-up at 09:36 and
    /// its alert at 09:36:20.
    private var lecture: LeaveCalendarEvent {
        LeaveCalendarEvent(id: "evt-ml", title: "ML lecture", start: t("10:00"), end: t("11:00"), location: "Bush House",
                           placeTitle: "Bush House", geo: bushHouse, calendarId: "cal-1")
    }

    private var tripKey: String { LeaveTrips.tripKey(sourceId: "calendar:evt-ml", start: t("10:00")) }
    private var leaveId: String { "idle:leave:" + tripKey + ":heads_up" }
    private var alertId: String { LeaveNotices.id(trip: tripKey, kind: .headsUp) }

    /// The glasses on with the resting frame up (unless the gate holds it), and a plan made at 09:30 with its heads-up alert
    /// scheduled ahead.
    private func harness(gate: LensGateReading = .open) async -> RestingHarness {
        let h = RestingHarness(at: t("09:30"), event: lecture, from: home, zone: london)
        h.gate = gate
        await h.attach()
        await h.leaveNow.refreshNow(trigger: .launch)
        return h
    }

    /// The heads-up moment: the controller's 09:36 check, then the lens's swap.
    private func headsUp(_ h: RestingHarness, at seconds: Double = 0) async {
        h.clock.set(t("09:36", seconds))
        await h.leaveNow.refreshNow(trigger: .timer)
        await h.settle()
    }

    private var idleMark: UInt64 { ProbeLog.shared.tail(limit: 1).last?.seq ?? 0 }

    /// The lens's own lens_idle_start records (it logs to the shared probe log) after `seq`.
    private func idleRecords(after seq: UInt64) -> [[String: JSONValue]] {
        ProbeLog.shared.tail(limit: 800).filter { $0.seq > seq && $0.ev == "lens_idle_start" }.map(\.data)
    }

    // MARK: Critique E: a content swap on a started display only

    /// With the resting frame up (its own display start), the heads-up swaps in once: one `idle:leave:` send and no display
    /// start, laid out in v2 (Moving: no motion says still, C4) with Talk primary and Done secondary. It counts as shown only
    /// once the lens confirmed the send, and the alert stays (he was not engaged). With the display stopped (the gate holds
    /// the resting frame while the phone is in use), nothing starts and the decision is the phone; a variant's own refresh
    /// never starts the display, not even for the plain frame.
    func testRestingVariantSwapsContentOnAStartedDisplayOnly() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId, "the resting frame is up")
        XCTAssertEqual(h.display.debugStartsForTests, 1)
        XCTAssertEqual(h.notifier.pending, [alertId], "the heads-up alert is scheduled ahead")
        let mark = idleMark

        await headsUp(h)
        XCTAssertEqual(h.decision, .resting(.headsUp))
        XCTAssertEqual(h.mirrorId, leaveId)
        XCTAssertEqual(h.display.debugStartsForTests, 1, "a content swap: no display start")
        let frame = try XCTUnwrap(h.lens.mirror?.frame)
        XCTAssertEqual(frame.rail, LensRail(.micOff, primary: .talk, secondary: .done))
        XCTAssertNil(frame.note)
        guard case .leave(let card)? = frame.content else { return XCTFail("not the leave card: \(String(describing: frame.content))") }
        XCTAssertEqual(card.hero, "Leave in 5 min")
        XCTAssertEqual(frame.v2?.screen, "leave")
        XCTAssertEqual(frame.v2?.mode, .moving, "no motion source runs on the resting frame (C4)")
        // Shown once confirmed: counted here and in the shared budget; not engaged, so the alert stays.
        XCTAssertEqual(h.ledger.trip(tripKey).shown, [.headsUp])
        XCTAssertEqual(h.ledger.trip(tripKey).lensCards, 1)
        XCTAssertEqual(h.ledger.trip(tripKey).seen, [])
        XCTAssertEqual(ProactiveLedger.load(from: h.defaults, zone: london).count(.leave, at: t("09:36")), 1)
        XCTAssertEqual(h.notifier.pending, [alertId])
        XCTAssertFalse(h.notifier.removed.contains(alertId))
        let sent = h.records("leave_card").filter { $0["sent"] == true }
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?["path"], "idle")
        XCTAssertEqual(sent.first?["engaged"], false)
        XCTAssertEqual(sent.first?["alert_kept"], true)
        XCTAssertTrue(h.records("leave_card").contains { $0["path"] == "idle" && $0["decision"] == "resting" })
        let shows = idleRecords(after: mark).filter { $0["phase"] == "show" }
        XCTAssertEqual(shows.count, 1, "\(shows)")
        XCTAssertEqual(shows.first?["variant"], "leave")
        XCTAssertEqual(shows.first?["display_start"], false)
        XCTAssertEqual(shows.first?["reason"], "leave")

        // The same decision a moment later sends nothing again (the id carries no clock).
        h.clock.set(t("09:36", 5))
        await h.leaveNow.refreshNow(trigger: .timer)
        await h.settle()
        XCTAssertEqual(idleRecords(after: mark).filter { $0["phase"] == "show" }.count, 1)
        XCTAssertEqual(h.ledger.trip(tripKey).lensCards, 1)

        // The display stopped: the gate holds the resting frame while the phone is in use.
        let held = await harness(gate: inUse)
        defer { held.cleanUp() }
        XCTAssertNil(held.mirrorId)
        XCTAssertEqual(held.display.debugStartsForTests, 0)
        await headsUp(held)
        XCTAssertEqual(held.decision, .phone(.headsUp), "no resting frame up: the phone")
        XCTAssertNil(held.mirrorId)
        XCTAssertEqual(held.display.debugStartsForTests, 0)
        XCTAssertNil(held.leaveNow.restingVariant(), "nothing is offered")
        XCTAssertEqual(held.notifier.pending, [alertId], "the alert covers it")
        // A variant offered while the display is stopped: its own refresh starts nothing, not even the plain frame.
        let heldMark = idleMark
        let plan = try XCTUnwrap(held.leaveNow.lastOutput?.plan)
        let offered = LeaveCardBuilder.card(.headsUp, plan: plan, now: t("09:36"), zone: london, uses24h: true)
        held.gate = .open
        held.lens.restingLeave = { RestingLeave(card: offered, tripKey: self.tripKey) }
        held.refresh("leave")
        await held.settle()
        XCTAssertEqual(held.display.debugStartsForTests, 0, "a variant never asks for a display start")
        XCTAssertNil(held.mirrorId)
        XCTAssertTrue(idleRecords(after: heldMark).contains { $0["phase"] == "skipped" && $0["why"] == "variant_no_start"
            && $0["variant"] == "leave" && $0["reason"] == "leave" }, "\(idleRecords(after: heldMark))")
        // And the send path itself: a variant's frame never starts a stopped display (one that stopped meanwhile).
        let variant = IdleStartPolicy.leaveFrame(RestingLeave(card: offered, tripKey: tripKey), lift: 0)
        let sentToStopped = await held.lens.presentSetupFrame(variant, startAllowed: false, mode: .moving)
        XCTAssertFalse(sentToStopped)
        XCTAssertEqual(held.display.debugStartsForTests, 0)
        XCTAssertNil(held.mirrorId)
        XCTAssertTrue(held.records("lens_display_start_skipped").contains { $0["reason"] == "resting_variant" })
    }

    /// A wearer or gate edge with a variant offered and the display stopped starts the display for the plain frame only,
    /// under the plain frame's rules; the variant follows as a content swap, in its absolute form when it already went up
    /// once (B8). Here: the leave card up, the glasses off (the frame hidden, the display stopped), then on again inside its
    /// 60 s.
    func testAWearerEdgeStartsOnlyThePlainFrameAndTheVariantFollows() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        await headsUp(h)
        XCTAssertEqual(h.mirrorId, leaveId)
        XCTAssertEqual(h.display.debugStartsForTests, 1)
        // Off: AppModel's wear reading hides the resting frame (a requested stop: no dismiss).
        h.don = "doffed"
        h.refresh("wear")
        await h.settle()
        XCTAssertNil(h.mirrorId)
        XCTAssertNotNil(h.leaveNow.restingVariant(), "the card keeps its 60 s")
        let mark = idleMark
        // On again 20 s later: the plain frame's start (after the 3 s settle), then the leave card as a swap.
        h.clock.set(t("09:36", 20))
        h.don = "donned"
        h.refresh("wear")
        let back = await h.eventually(IdleStartPolicy.settleAfterConversation + 3) { h.mirrorId == self.leaveId }
        XCTAssertTrue(back, "the leave card follows the plain frame: \(String(describing: h.mirrorId))")
        XCTAssertEqual(h.display.debugStartsForTests, 2, "one start, the plain frame's")
        let records = idleRecords(after: mark)
        XCTAssertTrue(records.contains { $0["phase"] == "skipped" && $0["why"] == "variant_no_start" && $0["variant"] == "leave"
            && $0["reason"] == "wear" }, "\(records)")
        let shows = records.filter { $0["phase"] == "show" }
        XCTAssertEqual(shows.map { $0["variant"] }, ["plain", "leave"], "\(shows)")
        XCTAssertEqual(shows.map { $0["display_start"] }, [true, false], "\(shows)")
        guard case .leave(let card)? = h.lens.mirror?.frame.content else { return XCTFail("not the leave card") }
        XCTAssertEqual(card.hero, "Leave by 09:41", "the second send carries the absolute form (B8)")
        XCTAssertEqual(h.ledger.trip(tripKey).lensCards, 1, "counted once")
    }

    // MARK: A resting send that does not go (L14 follow-up)

    /// The swap's send fails (the stand-in takes no sends): the display that the plain frame started is neither stopped nor
    /// started again, and the plain frame stays what the lens shows. The card is not counted (critique A1: only a good send
    /// of its own id is the card shown) and its alert stays. The re-asks that follow only try the swap again, and when the
    /// offer's 20 s run out the heads-up is the phone's and the card is no longer offered.
    func testAFailedSwapKeepsThePlainFrameUpAndCountsNothing() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId)
        XCTAssertEqual(h.display.debugStartsForTests, 1)
        let mark = idleMark
        h.display.debugAcceptSendsForTests = false     // the swap's send does not go
        await headsUp(h)
        XCTAssertEqual(h.decision, .resting(.headsUp))
        XCTAssertNotNil(h.leaveNow.restingVariant(), "still offered")
        XCTAssertEqual(h.display.state, .started, "the display is not stopped")
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId, "the plain frame is still what the lens shows")
        XCTAssertEqual(h.display.debugStartsForTests, 1)
        let shows = idleRecords(after: mark).filter { $0["phase"] == "show" }
        XCTAssertEqual(shows.map { $0["variant"] }, ["leave"], "\(shows)")
        XCTAssertEqual(shows.first?["ok"], false)
        XCTAssertEqual(shows.first?["display_start"], false)
        // Not counted, here or in the shared budget, and not seen: the alert stays.
        func nothingCounted(_ note: String) {
            let trip = h.ledger.trip(tripKey)
            XCTAssertEqual(trip.shown, [], note)
            XCTAssertEqual(trip.lensCards, 0, note)
            XCTAssertEqual(trip.seen, [], note)
            XCTAssertEqual(ProactiveLedger.load(from: h.defaults, zone: london).count(.leave, at: t("09:36")), 0, note)
            XCTAssertFalse(h.records("leave_card").contains { $0["sent"] == true }, note)
            XCTAssertFalse(h.notifier.removed.contains(alertId), note)
        }
        nothingCounted("the failed swap")
        XCTAssertEqual(h.notifier.pending, [alertId])

        // The re-asks that are not his (the mirror, the gate's edge) try the swap again on the started display: no stop
        // and no start.
        for reason in ["mirror", GateRelease.phoneLocked.rawValue] {
            h.refresh(reason)
            await h.settle()
        }
        XCTAssertEqual(h.display.state, .started)
        XCTAssertEqual(h.display.debugStartsForTests, 1)
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId)
        let tries = idleRecords(after: mark).filter { $0["phase"] == "show" }
        XCTAssertTrue(tries.count >= 2 && tries.allSatisfy { $0["variant"] == "leave" && $0["ok"] == false }, "\(tries)")
        nothingCounted("the swap tried again")

        // Its 20 s run out: the heads-up is the phone's (its alert fires as scheduled, never cancelled) and the card is no
        // longer offered, so a later re-ask sends nothing. The plain frame and the started display stay.
        await h.clock.advance(by: LeaveTiming.restingConfirm)
        let phone = await h.eventually { h.ledger.trip(self.tripKey).notified == [.headsUp] }
        XCTAssertTrue(phone, "\(h.ledger.trip(tripKey)) \(String(describing: h.decision))")
        XCTAssertNotEqual(h.decision, .resting(.headsUp))
        XCTAssertNil(h.leaveNow.restingVariant(), "no longer offered")
        let before = idleRecords(after: mark).filter { $0["phase"] == "show" }.count
        h.refresh("mirror")
        await h.settle()
        XCTAssertEqual(idleRecords(after: mark).filter { $0["phase"] == "show" }.count, before, "nothing more is sent")
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId)
        XCTAssertEqual(h.display.state, .started)
        XCTAssertEqual(h.display.debugStartsForTests, 1)
        nothingCounted("the phone's")
    }

    /// The plain frame's swap back after Done fails: the display stays started with the card it shows, and nothing starts
    /// it again. His next Done on that card (leave-now's, though the card already ended: nothing more is recorded) asks for
    /// the plain frame again, and that send goes, still with no display start.
    func testAFailedSwapBackKeepsTheDisplayAndTheNextDoneTriesAgain() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        await headsUp(h)
        XCTAssertEqual(h.mirrorId, leaveId)
        let mark = idleMark
        h.display.debugAcceptSendsForTests = false     // the swap back does not go
        h.lens.perform(.done, source: .lens)          // his Done on the leave card
        await h.settle()
        XCTAssertNil(h.leaveNow.restingVariant(), "Done ended the card")
        XCTAssertEqual(h.display.state, .started, "the display is not stopped")
        XCTAssertEqual(h.display.debugStartsForTests, 1)
        XCTAssertEqual(h.mirrorId, leaveId, "the card is still what the lens shows")
        let shows = idleRecords(after: mark).filter { $0["phase"] == "show" }
        XCTAssertEqual(shows.map { $0["variant"] }, ["plain"], "\(shows)")
        XCTAssertEqual(shows.first?["ok"], false)
        XCTAssertEqual(shows.first?["display_start"], false)
        XCTAssertEqual(h.ledger.trip(tripKey).declined, [.headsUp])

        h.display.debugAcceptSendsForTests = true
        h.lens.perform(.done, source: .lens)          // Done again, on the card still shown
        let plain = await h.eventually { h.mirrorId == IdleStartPolicy.frameId }
        XCTAssertTrue(plain, "\(String(describing: h.mirrorId))")
        XCTAssertEqual(h.display.state, .started)
        XCTAssertEqual(h.display.debugStartsForTests, 1)
        XCTAssertFalse(h.passedOn.contains { if case .action(.done, _, _) = $0 { return true }; return false },
                       "both Dones stop at leave-now")
        let trip = h.ledger.trip(tripKey)
        XCTAssertEqual(trip.declined, [.headsUp])
        XCTAssertEqual(trip.lensCards, 1)
    }

    /// Every other phone frame keeps its rule from before L14: a ruler page that does not go gives the display back, even
    /// one the resting frame had started, so the display never stays started for a frame that is not on it.
    func testAnyOtherPhoneFrameThatFailsStillGivesTheDisplayBack() async {
        let h = await harness()
        defer { h.cleanUp() }
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId)
        XCTAssertEqual(h.display.state, .started)
        h.display.debugAcceptSendsForTests = false
        let ok = await h.lens.showRuler(page: 1)
        XCTAssertFalse(ok)
        XCTAssertNotEqual(h.display.state, .started, "given back")
        XCTAssertNil(h.mirrorId)
    }

    /// A card offered while the display is stopped (its swap did not go, then the glasses came off inside its 20 s): the
    /// don starts the display for the plain frame, and that frame's good send is not the card's. Only a good send of the
    /// card's own id counts it; here its swap after the plain frame does not go either, so it is never counted.
    func testThePlainFramesSendNeverCountsTheOfferedCard() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.display.debugAcceptSendsForTests = false
        await headsUp(h)
        XCTAssertNotNil(h.leaveNow.restingVariant())
        h.don = "doffed"
        h.refresh("wear")
        await h.settle()
        XCTAssertNil(h.mirrorId)
        XCTAssertNotEqual(h.display.state, .started)
        XCTAssertNotNil(h.leaveNow.restingVariant(), "still offered, never sent")
        let mark = idleMark
        // On again 10 s later: the plain frame's start and good send; the stand-in then takes no more sends.
        h.display.debugAcceptSendsForTests = true
        h.lens.onRestingFrameSent.append { [weak display = h.display] id, ok in
            if id == IdleStartPolicy.frameId, ok { display?.debugAcceptSendsForTests = false }
        }
        h.clock.set(t("09:36", 10))
        h.don = "donned"
        h.refresh("wear")
        let swapTried = await h.eventually(IdleStartPolicy.settleAfterConversation + 3) {
            self.idleRecords(after: mark).contains { $0["phase"] == "show" && $0["variant"] == "leave" }
        }
        XCTAssertTrue(swapTried, "\(idleRecords(after: mark))")
        let shows = idleRecords(after: mark).filter { $0["phase"] == "show" }
        XCTAssertEqual(shows.map { $0["variant"] }, ["plain", "leave"], "\(shows)")
        XCTAssertEqual(shows.map { $0["ok"] }, [true, false], "\(shows)")
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId)
        XCTAssertEqual(h.display.debugStartsForTests, 2, "one start, the plain frame's")
        let trip = h.ledger.trip(tripKey)
        XCTAssertEqual(trip.shown, [], "the plain frame's send is not the card's")
        XCTAssertEqual(trip.lensCards, 0)
        XCTAssertFalse(h.records("leave_card").contains { $0["sent"] == true })
        XCTAssertEqual(ProactiveLedger.load(from: h.defaults, zone: london).count(.leave, at: t("09:36", 10)), 0)
        XCTAssertNotNil(h.leaveNow.restingVariant(), "still offered")
    }

    // MARK: Settings "Show cards: Off" (L14 follow-up)

    /// With "Show cards: Off" (voice only) the resting frame takes no variant: the plain rail frame still goes, the leave
    /// card goes to the phone (as in a conversation, L12) and its alert stays. A card offered anyway is not sent, and
    /// switching cards off while the card is up puts the plain frame back at once, with no display start.
    func testCardsOffKeepsThePlainFrameAndTheCardGoesToThePhone() async throws {
        func cardsOff(_ h: RestingHarness) async {
            var x = h.lens.settings
            x.showCards = false
            h.lens.settings = x
            h.refresh("settings")                     // AppModel's applyConversationSettings
            await h.settle()
        }
        let h = await harness()
        defer { h.cleanUp() }
        await cardsOff(h)
        XCTAssertEqual(h.lens.availability, .idle, "outside a conversation the lens stays idle, never cardsOff")
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId, "the plain rail frame still goes")
        XCTAssertFalse(h.lens.restingFrameUp, "no variant may take it")
        let mark = idleMark
        await headsUp(h)
        XCTAssertEqual(h.decision, .phone(.headsUp), "cards off: the phone")
        XCTAssertNil(h.leaveNow.restingVariant(), "nothing is offered")
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId)
        XCTAssertFalse(h.records("lens_self_test").contains { $0["frame_id"] == JSONValue.string(leaveId) }, "no idle:leave: send")
        XCTAssertEqual(h.ledger.trip(tripKey).lensCards, 0)
        XCTAssertEqual(h.notifier.pending, [alertId], "the phone's alert")
        // A card offered anyway (a provider that ignores the setting) is not sent.
        let plan = try XCTUnwrap(h.leaveNow.lastOutput?.plan)
        let offered = LeaveCardBuilder.card(.headsUp, plan: plan, now: t("09:36"), zone: london, uses24h: true)
        h.lens.restingLeave = { RestingLeave(card: offered, tripKey: self.tripKey) }
        h.refresh("leave")
        h.refresh("mirror")
        await h.settle()
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId)
        XCTAssertFalse(h.records("lens_self_test").contains { $0["frame_id"] == JSONValue.string(leaveId) })
        XCTAssertFalse(idleRecords(after: mark).contains { $0["variant"] == "leave" }, "\(idleRecords(after: mark))")
        XCTAssertEqual(h.display.debugStartsForTests, 1)

        // Cards switched off while the leave card is up: the plain frame at once, with no display start.
        let up = await harness()
        defer { up.cleanUp() }
        await headsUp(up)
        XCTAssertEqual(up.mirrorId, leaveId)
        await cardsOff(up)
        XCTAssertEqual(up.mirrorId, IdleStartPolicy.frameId, "cards off: the plain frame at once")
        XCTAssertEqual(up.display.state, .started)
        XCTAssertEqual(up.display.debugStartsForTests, 1)
        XCTAssertFalse(up.lens.restingFrameUp)
    }

    // MARK: S1023 fix lens-glasses#0: the wearer's dismiss is sticky

    /// His two-finger Back on the leave card ends it for good: its stage is declined and the alert stays (A2). Nothing
    /// shows it again, and nothing starts the display (the mirror's re-ask, the conversation's end, the gate's edge, a wear
    /// report that is not a don, a variant's own refresh) until the next don, which brings back the plain frame only.
    func testRestingVariantRespectsTheStickyIdleDismiss() async throws {
        let h = await harness(gate: locked)
        defer { h.cleanUp() }
        XCTAssertEqual(h.display.debugStartsForTests, 1, "the phone locked in his pocket: the resting frame started")
        await headsUp(h)
        XCTAssertEqual(h.mirrorId, leaveId)
        let mark = idleMark
        h.display.debugStopByGlassesForTests()        // his two-finger Back on the leave card
        await h.settle(0.4)
        XCTAssertNil(h.mirrorId)
        XCTAssertNil(h.leaveNow.restingVariant(), "a dismiss is final for the card")
        XCTAssertEqual(h.ledger.trip(tripKey).declined, [.headsUp], "its stage is declined (A2)")
        XCTAssertEqual(h.ledger.trip(tripKey).seen, [])
        XCTAssertEqual(h.notifier.pending, [alertId], "the alert stays")
        XCTAssertTrue(idleRecords(after: mark).contains { $0["phase"] == "dismissed" })
        XCTAssertTrue(h.records("leave_card").contains { $0["path"] == "idle" && $0["cleared"] == "back" })

        for reason in ["mirror", "conversation_ended", GateRelease.phoneLocked.rawValue, "wear", "leave"] { h.refresh(reason) }
        await h.leaveNow.refreshNow(trigger: .timer)
        await h.settle(IdleStartPolicy.settleAfterConversation + 0.5)
        XCTAssertEqual(h.display.debugStartsForTests, 1, "never restarted for anything but his own edges")
        XCTAssertNil(h.mirrorId)
        XCTAssertNil(h.leaveNow.restingVariant())
        XCTAssertTrue(idleRecords(after: mark).contains { $0["phase"] == "skipped" && $0["why"] == "dismissed" })

        // The next don ends the dismiss: the plain frame comes back, never the leave card.
        h.don = "doffed"
        h.refresh("wear")
        h.don = "donned"
        h.refresh("wear")
        let back = await h.eventually(3) { h.mirrorId != nil }
        XCTAssertTrue(back)
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId)
        XCTAssertEqual(h.display.debugStartsForTests, 2)
        h.clock.set(t("09:36", 30))
        await h.leaveNow.refreshNow(trigger: .wearBegan)
        await h.settle()
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId, "the declined stage never goes up again")
        XCTAssertFalse(h.notifier.removed.contains(alertId), "the alert was never cancelled")
    }

    // MARK: Critique B8, B10: Done and Talk

    /// Done (the variant's secondary) is leave-now's: the tap stops there, the stage is seen and declined (no "Leave now"),
    /// the plain frame comes back with no display start, and the alert goes at the next check.
    func testDoneOnTheVariantRestoresThePlainFrame() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        await headsUp(h)
        XCTAssertEqual(h.mirrorId, leaveId)
        let mark = idleMark
        h.lens.perform(.done, source: .lens)          // his Done on the leave card
        await h.settle()
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId)
        let plain = try XCTUnwrap(h.lens.mirror?.frame)
        XCTAssertNil(plain.content)
        XCTAssertNil(plain.v2, "the plain frame as before")
        XCTAssertEqual(plain.rail, LensRail(.micOff, primary: .talk))
        XCTAssertEqual(h.display.debugStartsForTests, 1)
        XCTAssertFalse(h.passedOn.contains { if case .action(.done, _, _) = $0 { return true }; return false },
                       "the Done stops at leave-now")
        XCTAssertNil(h.leaveNow.restingVariant())
        let trip = h.ledger.trip(tripKey)
        XCTAssertEqual(trip.seen, [.headsUp])
        XCTAssertEqual(trip.declined, [.headsUp])
        XCTAssertTrue(trip.dismissed)
        XCTAssertTrue(h.records("leave_card").contains { $0["path"] == "idle" && $0["cleared"] == "done" && $0["dismissed"] == true })
        let shows = idleRecords(after: mark).filter { $0["phase"] == "show" }
        XCTAssertEqual(shows.map { $0["variant"] }, ["plain"])
        XCTAssertEqual(shows.first?["reason"], "leave_done")
        await h.clock.advance(by: 1)
        let gone = await h.eventually { h.notifier.removed.contains(self.alertId) }
        XCTAssertTrue(gone, "seen: the alert goes")
    }

    /// Talk (the primary) is not leave-now's to keep: it goes on to the conversation, which takes the display over. The card
    /// ends and is never shown again after that conversation (B8); he has just seen it, so its alert goes.
    func testTalkGoesOnToTheConversationAndNothingReShows() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        await headsUp(h)
        XCTAssertEqual(h.mirrorId, leaveId)
        h.lens.perform(.talk, source: .lens)          // his pinch on the leave card's Talk
        await h.settle()
        XCTAssertTrue(h.passedOn.contains(.action(.talk, frameId: leaveId, source: .lens)), "Talk reaches the conversation")
        XCTAssertNil(h.leaveNow.restingVariant(), "the card ends with Talk")
        XCTAssertEqual(h.ledger.trip(tripKey).seen, [.headsUp])
        XCTAssertEqual(h.ledger.trip(tripKey).declined, [])
        XCTAssertTrue(h.records("leave_card").contains { $0["path"] == "idle" && $0["cleared"] == "talk" })
        // The conversation that Talk starts takes the started display over, then ends.
        h.voiceLive = true
        h.leaveNow.voiceChanged(.connecting, wasCold: true)
        h.refresh("conversation")
        await h.lens.conversationWillBegin()
        await h.settle()
        await h.lens.conversationDidEnd()
        h.voiceLive = false
        h.leaveNow.voiceChanged(.off, wasCold: false)
        h.refresh("conversation_ended")
        let back = await h.eventually(IdleStartPolicy.settleAfterConversation + 3) { h.mirrorId != nil }
        XCTAssertTrue(back)
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId, "the plain frame, never the leave card again")
        await h.clock.advance(by: 1)
        let gone = await h.eventually { h.notifier.removed.contains(self.alertId) }
        XCTAssertTrue(gone, "seen by Talk: the alert goes")
    }

    // MARK: Critique A1, C4: engaged, the layout, the card's 60 s

    /// He put the glasses on 10 s before the heads-up: the resting card replaces the alert (engaged, A1). Leave-now's own
    /// motion says he is still, so the card is laid out Still (C4). 60 s after its send the plain frame comes back by itself,
    /// with no display start; a conversation that starts meanwhile ends the card too.
    func testEngagedSendCancelsTheAlertAndTheCardEndsAfterSixtySeconds() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.location.motion = [.stationary, .stationary, .stationary]
        h.clock.set(t("09:35", 50))
        h.leaveNow.noteWearerActivity()                // the don (AppModel's onWearBegan)
        await headsUp(h)
        XCTAssertEqual(h.mirrorId, leaveId)
        XCTAssertEqual(h.lens.mirror?.frame.v2?.mode, .still, "his own motion says still (C4)")
        let sent = h.records("leave_card").filter { $0["sent"] == true }
        XCTAssertEqual(sent.first?["engaged"], true)
        XCTAssertEqual(sent.first?["alert_kept"], false)
        XCTAssertEqual(h.ledger.trip(tripKey).seen, [.headsUp])
        await h.clock.advance(by: 1)
        let gone = await h.eventually { h.notifier.removed.contains(self.alertId) }
        XCTAssertTrue(gone, "engaged: the card replaces the alert")

        await h.clock.advance(by: 58)
        await h.settle()
        XCTAssertEqual(h.mirrorId, leaveId, "up for its 60 s")
        await h.clock.advance(by: 2)
        let plain = await h.eventually { h.mirrorId == IdleStartPolicy.frameId }
        XCTAssertTrue(plain, "\(String(describing: h.mirrorId))")
        XCTAssertEqual(h.display.debugStartsForTests, 1)
        XCTAssertTrue(h.records("leave_card").contains { $0["path"] == "idle" && $0["cleared"] == "expired" })

        // Another heads-up on the frame; a conversation that starts by another route ends it (no re-show after it).
        let second = await harness()
        defer { second.cleanUp() }
        await headsUp(second)
        XCTAssertEqual(second.mirrorId, leaveId)
        second.leaveNow.voiceChanged(.connecting, wasCold: true)
        XCTAssertNil(second.leaveNow.restingVariant())
        XCTAssertTrue(second.records("leave_card").contains { $0["path"] == "idle" && $0["cleared"] == "conversation" })
    }

    // MARK: Off is complete and immediate

    /// Switching the resting cards off, or Time to leave itself (the resting cards' switch still on), and Forget everything
    /// (the card holds the title), put the plain frame back at once, with no display start.
    func testOffAndForgetEverythingPutThePlainFrameBackAtOnce() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        await headsUp(h)
        XCTAssertEqual(h.mirrorId, leaveId)
        var x = ExperienceSettings()
        x.leaveTfL = false
        x.flagLeaveIdleCards = false
        h.leaveNow.settings = LeaveSettings(x)
        await h.settle()
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId, "resting cards off: the plain frame at once")
        XCTAssertNil(h.leaveNow.restingVariant())
        XCTAssertTrue(h.records("leave_card").contains { $0["path"] == "idle" && $0["cleared"] == "off" })

        let leaveOff = await harness()
        defer { leaveOff.cleanUp() }
        await headsUp(leaveOff)
        XCTAssertEqual(leaveOff.mirrorId, leaveId)
        var y = ExperienceSettings()
        y.leaveTfL = false
        y.leaveNow = false                             // Settings › Time to leave off
        XCTAssertTrue(LeaveSettings(y).idleCards, "the resting cards' own switch stays on")
        leaveOff.leaveNow.settings = LeaveSettings(y)
        await leaveOff.settle()
        XCTAssertEqual(leaveOff.mirrorId, IdleStartPolicy.frameId, "Time to leave off: the plain frame at once")
        XCTAssertNil(leaveOff.leaveNow.restingVariant())
        XCTAssertEqual(leaveOff.display.debugStartsForTests, 1)
        XCTAssertTrue(leaveOff.records("leave_card").contains { $0["path"] == "idle" && $0["cleared"] == "off" })

        let wiped = await harness()
        defer { wiped.cleanUp() }
        await headsUp(wiped)
        XCTAssertEqual(wiped.mirrorId, leaveId)
        wiped.leaveNow.forgetEverything()
        await wiped.settle()
        XCTAssertEqual(wiped.mirrorId, IdleStartPolicy.frameId, "Forget everything: the card holding the title goes at once")
        XCTAssertNil(wiped.leaveNow.restingVariant())
        XCTAssertEqual(wiped.display.debugStartsForTests, 1)
        XCTAssertTrue(wiped.records("leave_card").contains { $0["path"] == "idle" && $0["cleared"] == "forget" })
    }

    // MARK: One idle state per controller

    /// A controller made after another was freed (the allocator often hands out the same address) starts with its own idle
    /// state: no dismiss and a whole start budget. While the state sat in a table keyed by ObjectIdentifier, a new controller
    /// could take over a freed one's dismiss or spent budget, and its resting frame never came up (this suite's flake).
    func testEveryControllerStartsWithItsOwnIdleState() async {
        for round in 0..<12 {
            let display = LensDisplay()
            display.debugAcceptSendsForTests = true
            let lens = LensController(display: display)
            lens.dismissGraceSeconds = 0.01
            display.debugAttachForTests()
            lens.setIdleStartWanted(true, reason: "lens_attached")
            try? await Task.sleep(nanoseconds: 60_000_000)
            XCTAssertEqual(display.debugStartsForTests, 1, "round \(round): its own budget, no dismiss")
            XCTAssertTrue(lens.idleStartFrameShown, "round \(round)")
            display.debugStopByGlassesForTests()       // the wearer's dismiss, then this controller is freed
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
    }

    // MARK: The ledger across a check in flight

    /// His Done lands while another check is still waiting (here on the motion query). That check began from the ledger
    /// before the Done, yet its end keeps the Done (seen, declined, no "Leave now"), so the alert goes and the card never
    /// comes back.
    func testADoneWhileACheckWaitsStaysInTheLedger() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        await headsUp(h)
        XCTAssertEqual(h.mirrorId, leaveId)
        XCTAssertEqual(h.ledger.trip(tripKey).seen, [], "not engaged: the alert is kept")
        h.location.motionDelay = 0.5
        h.clock.set(t("09:36", 5))
        let waiting = Task { @MainActor in _ = await h.leaveNow.refreshNow(trigger: .timer) }   // a check that waits on the motion
        await h.settle()
        h.location.motionDelay = 0                    // only that check waits
        h.lens.perform(.done, source: .lens)          // his Done while that check waits
        await h.settle()
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId)
        XCTAssertTrue(h.ledger.trip(tripKey).dismissed)
        await h.clock.advance(by: 0.5)
        await waiting.value
        await h.settle()
        let trip = h.ledger.trip(tripKey)
        XCTAssertTrue(trip.dismissed, "the waiting check kept the Done it never saw")
        XCTAssertEqual(trip.declined, [.headsUp])
        XCTAssertEqual(trip.seen, [.headsUp])
        XCTAssertEqual(trip.lensCards, 1)
        let gone = await h.eventually { h.notifier.removed.contains(self.alertId) }
        XCTAssertTrue(gone, "seen: the alert goes")
        XCTAssertEqual(h.mirrorId, IdleStartPolicy.frameId, "the card never comes back")
    }
}
