// Wave 2 leave-now L12 (docs/wave2/leave-now-design.md §3, §6.8, §6.9 with its Critique A1-A3, B9, B13): the proactive
// card in a conversation and the scheduled phone alert, HOSTED. The REAL LensController (on LensDisplay's Debug stand-in
// for an attached display, the S1023LensGateHostTests harness, so display starts are counted), ConversationController and
// ToolRouter, and a LeaveNowController on stub sources with a hand-moved clock (LeaveNowHostTests' ManualLeaveClock), wired
// the way AppModel+Leave wires them: the surface from the live objects (`LeaveSurface.live`), the card through
// `conversation.presentLeaveCard`, card clears from the lens's event stream into `leaveNow.cardCleared`. The phone's gate
// reading and the notification center are test doubles. Synthetic trips and public-landmark coordinates only. Nothing here
// is hardware-verified.

import UserNotifications
import XCTest
@testable import AsterPocket

private final class SilentTrack: CaptureTrackControl {
    var captureEnabled = false
    func setCaptureEnabled(_ enabled: Bool) { captureEnabled = enabled }
}

private final class CountingEarcons: EarconPlaying {
    private(set) var played: [Earcon] = []
    private(set) var faultCloses = 0
    func play(_ earcon: Earcon) { played.append(earcon) }
    func playFaultClose() { faultCloses += 1 }
}

// MARK: - Leave-now's stub sources

@MainActor
private final class StubCalendar: LeaveCalendarReading {
    var events: [LeaveCalendarEvent]
    var access: CalendarAccess = .full
    var protectedData = true
    var onChange: (() -> Void)?
    init(_ events: [LeaveCalendarEvent]) { self.events = events }
    func read(now: Date) -> LeaveCalendarRead {
        LeaveCalendarRead(events: protectedData ? events : [], access: .full, protectedData: protectedData)
    }
}

@MainActor
private final class FixedLocation: LeaveLocating {
    var authorization: LocationAuth = .whenInUse
    var precise = true
    var onAuthorizationChange: (() -> Void)?
    let at: LeaveCoordinate
    let clock: ManualLeaveClock
    /// Clock seconds the motion query takes: every tick asks for it first, so a tick waits this long (in flight).
    var motionDelay: Double = 0
    /// Clock seconds a fix request takes, and how old the fix it gives back already is.
    var fixDelay: Double = 0
    var fixAge: Double = 0
    /// Fix requests made so far.
    private(set) var fixCalls = 0
    init(_ at: LeaveCoordinate, clock: ManualLeaveClock) {
        self.at = at
        self.clock = clock
    }
    func requestFix() async -> LeaveFix? {
        fixCalls += 1
        if fixDelay > 0 { await clock.sleep(fixDelay) }
        return LeaveFix(coordinate: at, accuracy: 25, at: clock.now.addingTimeInterval(-fixAge))
    }
    func recentMotion(now: Date) async -> [LeaveActivity] {
        if motionDelay > 0 { await clock.sleep(motionDelay) }
        return []
    }
    func requestWhenInUse() {}
    func requestAlways() {}
    func requestTemporaryPrecise() {}
}

@MainActor
private final class WalkRouting: LeaveRouting {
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
private final class RecordingNotifier: LeaveNotifying {
    private(set) var applied: [LeaveNoticeChanges] = []
    func apply(_ changes: LeaveNoticeChanges) { applied.append(changes) }
    /// Every id cancelled so far.
    var removed: [String] { applied.flatMap(\.remove) }
    /// What is pending after the last change.
    var pending: [LeaveNotice] { applied.last?.pending ?? [] }
}

/// UNUserNotificationCenter as the notifier sees it, holding the camera notice and a category of its own beforehand.
@MainActor
private final class StubCenter: LeaveNotificationCentering {
    var pending: [String: UNNotificationRequest] = [:]
    var delivered: Set<String> = []
    var categories: Set<UNNotificationCategory> = []
    var status: LeaveNotificationAccess = .notDetermined
    var grants = true
    private(set) var added: [UNNotificationRequest] = []
    private(set) var removedPending: [String] = []
    private(set) var removedDelivered: [String] = []
    private(set) var asks: [UNAuthorizationOptions] = []

    func add(_ request: UNNotificationRequest) {
        added.append(request)
        if request.trigger == nil {
            pending[request.identifier] = nil
            delivered.insert(request.identifier)
        } else {
            pending[request.identifier] = request
        }
    }
    func removePending(_ ids: [String]) {
        removedPending += ids
        for id in ids { pending[id] = nil }
    }
    func removeDelivered(_ ids: [String]) {
        removedDelivered += ids
        delivered.subtract(ids)
    }
    func registerCategory(_ identifier: String) { categories = LeaveNotificationRequests.merged(categories, adding: identifier) }
    func pendingIds() async -> [String] { pending.keys.sorted() }
    func deliveredIds() async -> [String] { delivered.sorted() }
    func access() async -> LeaveNotificationAccess { status }
    func requestAuthorization(options: UNAuthorizationOptions) async -> Bool {
        asks.append(options)
        status = grants ? .allowed(timeSensitive: true) : .denied
        return grants
    }

    /// The camera notice pending and delivered, and its own category, as the app may hold them.
    func holdTheCameraNotice() {
        let content = UNMutableNotificationContent()
        content.title = CameraNotice.title
        pending[CameraNotice.notificationId] = UNNotificationRequest(identifier: CameraNotice.notificationId, content: content,
                                                                     trigger: UNTimeIntervalNotificationTrigger(timeInterval: 600, repeats: false))
        delivered.insert(CameraNotice.notificationId)
        categories = [UNNotificationCategory(identifier: "CAMERA", actions: [], intentIdentifiers: [], options: [])]
    }
}

// MARK: - Harness

@MainActor
private final class ProactiveHarness {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("leave-proactive-\(UUID().uuidString)")
    let log: ProbeLog
    let display: LensDisplay
    let lens: LensController
    let realtime = RealtimeClient()
    let tools: ToolRouter
    let conversation: ConversationController
    let earcons = CountingEarcons()
    let history: HistoryStore
    let clock: ManualLeaveClock
    let calendar: StubCalendar
    let location: FixedLocation
    let leaveNow: LeaveNowController
    let notifier = RecordingNotifier()
    let suite = "leave-proactive-\(UUID().uuidString)"
    let defaults: UserDefaults
    let zone: TimeZone
    /// What the lens's foreground gate reads (S1023 L2).
    var gate = LensGateReading.open
    /// The glasses' reports and the phone's permission, as AppModel's surface closure reads them.
    var don = "donned"
    var hinge = "open"
    var notificationsAllowed = true
    private(set) var lensEvents: [LensControllerEvent] = []
    private var pump: Task<Void, Never>?

    init(at start: Date, events: [LeaveCalendarEvent], from home: LeaveCoordinate, zone: TimeZone) {
        let dir = self.dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = ProbeLog(directory: dir.appendingPathComponent("probe"))
        self.log = log
        self.zone = zone
        let base = URL(string: "https://stub.aster.invalid/")!
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: base.absoluteString)
        let api = AsterAPI(baseURL: base, testDevice: device, session: URLSession(configuration: .ephemeral))
        let display = LensDisplay(log: log)
        display.debugAcceptSendsForTests = true
        self.display = display
        lens = LensController(display: display, log: log)
        lens.dismissGraceSeconds = 0.05
        let tools = ToolRouter(api: api, log: log)
        self.tools = tools
        conversation = ConversationController(realtime: realtime, audio: AudioRoute(), lens: LensDisplay(), tools: tools,
                                              speech: SpeechSource(), api: api, log: log)
        history = HistoryStore(directory: dir.appendingPathComponent("history"), retention: .d7)
        let clock = ManualLeaveClock(start)
        self.clock = clock
        let calendar = StubCalendar(events)
        self.calendar = calendar
        let location = FixedLocation(home, clock: clock)
        self.location = location
        let defaults = UserDefaults(suiteName: suite)!
        self.defaults = defaults
        var x = ExperienceSettings()
        x.leaveTfL = false
        leaveNow = LeaveNowController(calendar: calendar, location: location, routing: WalkRouting(),
                                      places: LeavePlaceCache(directory: dir.appendingPathComponent("LeaveNow")), clock: clock,
                                      log: log, defaults: defaults, settings: LeaveSettings(x))
        realtime.debugSentEventsForTests = []
        lens.displayStartGate = { [unowned self] in self.gate }
        conversation.earcons = earcons
        conversation.micGate = MicGate(track: SilentTrack(), earcons: earcons)
        conversation.lensController = lens
        conversation.history = history
        // No microphone here: the frame clock would fault-close the mic after 5 s (a bench without a mic, its own switch).
        conversation.enforceFrameClock = false
        // A live call (the channel itself is the Debug recorder).
        conversation.phase = .live
        conversation.channelOpen = true
        // As AppModel+Leave wires them (L12).
        leaveNow.zone = { zone }
        leaveNow.uses24h = { true }
        leaveNow.notifier = notifier
        leaveNow.surface = { [unowned self] in
            LeaveSurface.live(conversation: self.conversation, lens: self.lens, don: self.don, hinge: self.hinge,
                              notificationsAllowed: self.notificationsAllowed, appActive: true)
        }
        leaveNow.presentCard = { [unowned self] card, floorMayBeBusy in
            await self.conversation.presentLeaveCard(card, floorMayBeBusy: floorMayBeBusy)
        }
    }

    /// A conversation with its lens up and the mic open by a deliberate Talk. `attached`: on S1023's stand-in for an attached
    /// display, whose starts are counted (the gate decides the attach's start); otherwise the lens is simply marked available.
    func start(attached: Bool = false) async {
        _ = history.begin()
        pumpLensEvents()
        var v = VoiceLensSnapshot()
        v.voice = .listening
        lens.voiceChanged(v)
        await settle()
        if attached {
            display.debugAttachForTests()
            await settle()
        } else {
            lens.debugForceAvailableForTests()
        }
        conversation.gate.open(.userTalk)
        conversation.addressing.asterFinishedSpeaking(at: conversation.now)
        EarconMixer.shared.clearBargeIn()
        await settle()
    }

    /// The lens's events as AppModel routes them: a card clear to leave-now first, the lens back up as a poke (the re-send
    /// on don, design §6.2), then everything to the conversation.
    private func pumpLensEvents() {
        let events = lens.events
        pump = Task { @MainActor [weak self] in
            for await event in events {
                guard let self else { return }
                self.lensEvents.append(event)
                if case .cardCleared(let frameId, let reason) = event { self.leaveNow.cardCleared(frameId: frameId, reason: reason) }
                if case .availabilityChanged(.available) = event { self.leaveNow.poke(.lensAvailable) }
                self.conversation.handle(lensEvent: event)
            }
        }
    }

    func cleanUp() {
        pump?.cancel()
        leaveNow.stop()
        tools.cancelAll()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    func settle(_ seconds: Double = 0.15) async {
        await ManualLeaveClock.settle()
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Polls (real time) until `condition` holds; false after `timeout` seconds.
    func eventually(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            await ManualLeaveClock.settle()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    /// The wearer starts or stops speaking (the floor: Hearing you, and the result floor taken).
    func wearerSpeaking(_ speaking: Bool) {
        conversation.wearerSpeaking = speaking
        conversation.refreshVoiceState()
    }

    /// A result's reply owed while he speaks (r2's create gate keeps it), then he stops: only the owed create holds the floor.
    func oweACreate() {
        wearerSpeaking(true)
        tools.requestResponse(reason: "quick_result", instructions: nil)
        wearerSpeaking(false)
    }

    var sent: [RealtimeClientEvent] { realtime.debugSentEventsForTests ?? [] }
    var creates: [RealtimeClientEvent] { sent.filter { $0.type == "response.create" } }

    /// The context blocks sent so far (`sendContextNow`: a system item here, as the harness has no base instructions).
    var contexts: [String] {
        sent.compactMap { event -> String? in
            switch event {
            case .systemText(let text): return text.hasPrefix("## Context") ? text : nil
            case .sessionUpdate(let session):
                return session["instructions"]?.stringValue.flatMap { $0.contains("## Context") ? $0 : nil }
            default: return nil
            }
        }
    }

    func records(_ ev: String) -> [ProbeRecord] { log.tail(limit: 800).filter { $0.ev == ev } }

    /// The leave card on the lens now, if the lens's card is one.
    var leaveOnLens: LensLeave? {
        guard lens.debugCardIdForTests != nil, case .leave(let card)? = lens.mirror?.frame.content else { return nil }
        return card
    }

    /// What the controller decided last.
    var decision: LeavePushDecision? { leaveNow.lastOutput?.push }

    /// The ledger as the controller kept it.
    var ledger: LeaveLedger { LeaveLedger.load(from: defaults, zone: zone) }
}

// MARK: - Tests

@MainActor
final class LeaveProactiveHostTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let home = LeaveCoordinate(51.5290, -0.1255)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    /// S1023: the phone locked in his pocket, where the gate lets the app's own display starts through.
    private let locked = LensGateReading(appState: "background", protectedDataAvailable: false, lockNoticeAge: nil)

    private func t(_ hhmm: String, _ seconds: Double = 0) -> Date {
        monday.at(hhmm, in: london)!.addingTimeInterval(seconds)
    }

    /// The 10:00 ML lecture at Bush House (a structured location: no place search). A 14 min walk: leave 09:41, the
    /// heads-up at 09:36, its alert at 09:36:20.
    private var lecture: LeaveCalendarEvent {
        LeaveCalendarEvent(id: "evt-ml", title: "ML lecture", start: t("10:00"), end: t("11:00"), location: "Bush House",
                           placeTitle: "Bush House", geo: bushHouse, calendarId: "cal-1")
    }

    /// The calendar event's trip key (LeaveTrips: "calendar:" + the event id, with its start).
    private var tripKey: String { LeaveTrips.tripKey(sourceId: "calendar:evt-ml", start: t("10:00")) }
    private var alertId: String { LeaveNotices.id(trip: tripKey, kind: .headsUp) }

    /// The conversation up, and a plan made at 09:30 with its heads-up alert scheduled ahead (09:36:20).
    private func harness(attached: Bool = false, gate: LensGateReading = .open) async -> ProactiveHarness {
        let h = ProactiveHarness(at: t("09:30"), events: [lecture], from: home, zone: london)
        h.gate = gate
        await h.start(attached: attached)
        await h.leaveNow.refreshNow(trigger: .launch)
        return h
    }

    /// A leave card built the way the controller builds it (the heads-up at 09:36).
    private func card(_ h: ProactiveHarness) throws -> LensLeave {
        let plan = try XCTUnwrap(h.leaveNow.lastOutput?.plan)
        return LeaveCardBuilder.card(.headsUp, plan: plan, now: t("09:36"), zone: london, uses24h: true)
    }

    /// The heads-up moment: the controller's 09:36 check.
    private func headsUp(_ h: ProactiveHarness, at seconds: Double = 0) async {
        h.clock.set(t("09:36", seconds))
        await h.leaveNow.refreshNow(trigger: .timer)
    }

    // MARK: Critique A2: a dismissed lens is never restarted for a card he did not ask for

    func testProactiveCardNeverRestartsADismissedLens() async throws {
        let h = await harness(attached: true, gate: locked)
        defer { h.cleanUp() }
        XCTAssertEqual(h.lens.availability, .available, "the phone locked in his pocket: the attach started the display")
        XCTAssertEqual(h.display.debugStartsForTests, 1)
        XCTAssertEqual(h.notifier.pending.map(\.id), [alertId], "the heads-up alert is scheduled ahead")
        h.display.debugStopByGlassesForTests()        // his two-finger dismiss
        await h.settle(0.3)
        XCTAssertEqual(h.lens.availability, .dismissed)
        let leave = try card(h)

        // The lens's proactive path: not sent, never restarted, never waited on.
        let outcome = await h.lens.presentProactiveCard(.leave(leave), rail: LensRail(.listening, primary: .done), origin: .provider)
        XCTAssertEqual(outcome, .notAvailable(.dismissed))
        // The conversation's: the same, and nothing goes to History.
        let presented = await h.conversation.presentLeaveCard(leave, floorMayBeBusy: false)
        XCTAssertEqual(presented, .notSent(.dismissed))
        await h.settle()
        XCTAssertEqual(h.lens.availability, .dismissed, "the lens stays dismissed")
        XCTAssertEqual(h.display.debugStartsForTests, 1, "no display start")
        XCTAssertNil(h.lens.debugCardIdForTests)
        XCTAssertTrue(h.records("lens_dismiss_restart").isEmpty, "no restart was even asked for")
        XCTAssertTrue(h.history.current?.cards.isEmpty ?? true)

        // Through the controller, with the surface read from the live objects: the heads-up goes to the phone.
        await headsUp(h)
        XCTAssertEqual(h.decision, .phone(.headsUp))
        XCTAssertEqual(h.display.debugStartsForTests, 1)
        XCTAssertEqual(h.lens.availability, .dismissed)
        XCTAssertTrue(h.records("lens_dismiss_restart").isEmpty)
        XCTAssertFalse(h.notifier.removed.contains(alertId), "the alert stays")
        XCTAssertEqual(h.records("leave_card").last?.data["decision"], "phone")
        XCTAssertEqual(h.ledger.trip(tripKey).declined, [.headsUp], "his dismiss declines the stage (critique A2)")

        // Control: the card path he asks for (presentAppCard) WOULD restart this lens (S1023 CR-4 lets it through with the
        // phone locked), so the proactive path's refusal above is not a quiet lens.
        _ = await h.lens.presentAppCard(.leave(leave), rail: LensRail(.listening, primary: .done), origin: .provider)
        let restarted = await h.eventually { h.display.debugStartsForTests == 2 }
        XCTAssertTrue(restarted, "presentAppCard restarts a dismissed lens with the phone locked")
        XCTAssertFalse(h.records("lens_dismiss_restart").isEmpty)
        let back = await h.eventually { h.lens.availability == .available }
        XCTAssertTrue(back)
        // The lens is back, the alert delivered (09:36:20): the declined stage gets no lens card, not even the re-send.
        await headsUp(h, at: 25)
        XCTAssertNil(h.leaveOnLens, "the stage he dismissed the lens in stays off the lens")
        XCTAssertEqual(h.decision, .none(.notDue))
    }

    /// The race critique A2 names: the decision was made while the lens looked up, and the wearer's dismiss landed before
    /// the send. The send path refuses; the stage is declined, so the rest of it is the phone's, and the alert stays.
    func testADismissThatLandsBeforeTheSendDeclinesTheStage() async throws {
        let h = await harness(attached: true, gate: locked)
        defer { h.cleanUp() }
        h.display.debugStopByGlassesForTests()
        await h.settle(0.3)
        XCTAssertEqual(h.lens.availability, .dismissed)
        // The surface as it read before the dismiss reached the lens.
        h.leaveNow.surface = { [unowned h] in
            var s = LeaveSurface.live(conversation: h.conversation, lens: h.lens, don: "donned", hinge: "open",
                                      notificationsAllowed: true, appActive: true)
            s.conversationLensUp = true
            s.lensAvailable = true
            s.lensDismissed = false
            return s
        }
        await headsUp(h)
        XCTAssertEqual(h.decision, .phone(.headsUp), "the step after the refused send: the phone")
        XCTAssertEqual(h.ledger.trip(tripKey).declined, [.headsUp], "the stage is declined (critique A2)")
        XCTAssertTrue(h.ledger.trip(tripKey).shown.isEmpty)
        XCTAssertEqual(h.display.debugStartsForTests, 1)
        XCTAssertEqual(h.lens.availability, .dismissed)
        XCTAssertTrue(h.records("lens_dismiss_restart").isEmpty)
        XCTAssertFalse(h.notifier.removed.contains(alertId), "the alert stays")
        let sent = try XCTUnwrap(h.records("leave_card").last { $0.data["sent"] != nil })
        XCTAssertEqual(sent.data["sent"], .bool(false))
        XCTAssertEqual(sent.data["reason"], "dismissed")
        // A later check keeps it on the phone.
        await headsUp(h, at: 20)
        XCTAssertNil(h.lens.debugCardIdForTests)
        XCTAssertEqual(h.display.debugStartsForTests, 1)
    }

    func testCardsOffOrHiddenGoesToThePhone() async throws {
        for hide in [false, true] {
            let h = await harness()
            defer { h.cleanUp() }
            if hide {
                h.lens.hideLens(source: .voice)
            } else {
                var x = h.lens.settings
                x.showCards = false
                h.lens.settings = x
            }
            await h.settle()
            XCTAssertEqual(h.lens.availability, hide ? .hidden : .cardsOff)
            let outcome = await h.lens.presentProactiveCard(.leave(try card(h)), rail: nil, origin: .provider)
            XCTAssertEqual(outcome, .notAvailable(hide ? .hidden : .cardsOff))
            await headsUp(h)
            XCTAssertEqual(h.decision, .phone(.headsUp), hide ? "hidden" : "cards off")
            XCTAssertNil(h.lens.debugCardIdForTests, "nothing installed")
            XCTAssertTrue(h.records("lens_card_installed").isEmpty)
            XCTAssertEqual(h.notifier.pending.map(\.id), [alertId], "the phone's alert")
        }
    }

    // MARK: The shared send path (schedule.json shared infra #3: presentProactiveCard(_:rail:origin:visual:stillWanted:))

    /// The superset signature the briefs and the machine's cards build on. Leave-now passes neither `visual` nor
    /// `stillWanted`: with the defaults the card goes up with no visual and nothing more is asked. A caller's
    /// `stillWanted` is asked once, synchronously, after the lens's own checks and right before the install: false installs
    /// nothing (`.notWanted`, the card on the lens stays); true sends, with its `visual` on the card as presentAppCard keeps
    /// it. A lens that takes no card (busy here) never asks.
    func testTheSharedSendPathAsksStillWantedLastAndKeepsTheVisual() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        let leave = try card(h)
        let rail = LensRail(.listening, primary: .done)
        // Leave-now's own call: the defaults.
        let plain = await h.lens.presentProactiveCard(.leave(leave), rail: rail, origin: .provider)
        guard case .sent(let plainId) = plain else { return XCTFail("\(plain)") }
        XCTAssertEqual(h.lens.debugCardIdForTests, plainId)
        XCTAssertNil(h.lens.debugCardVisualForTests, "no visual by default")
        // No longer wanted at the send: nothing is installed and the card on the lens stays.
        var asks = 0
        let unwanted = await h.lens.presentProactiveCard(.leave(leave), rail: rail, origin: .provider, visual: .list,
                                                         stillWanted: { asks += 1; return false })
        XCTAssertEqual(unwanted, .notWanted)
        XCTAssertEqual(asks, 1, "asked once, at the send")
        XCTAssertEqual(h.lens.debugCardIdForTests, plainId, "nothing replaced the card on the lens")
        XCTAssertEqual(h.records("lens_card_installed").count, 1)
        XCTAssertEqual(LeavePresentResult(unwanted), .notSent(.notWanted))
        // Still wanted: sent, with its visual.
        let wanted = await h.lens.presentProactiveCard(.leave(leave), rail: rail, origin: .provider, visual: .list,
                                                       stillWanted: { asks += 1; return true })
        guard case .sent(let wantedId) = wanted else { return XCTFail("\(wanted)") }
        XCTAssertEqual(asks, 2)
        XCTAssertNotEqual(wantedId, plainId)
        XCTAssertEqual(h.lens.debugCardIdForTests, wantedId)
        XCTAssertEqual(h.lens.debugCardVisualForTests, .list, "the visual goes with the card")
        // A lens that takes no card never asks: the lens's own checks come first.
        let checklist = await h.lens.presentAppCard(.checklist(current: "Passport", next: "Keys", done: 0, total: 3),
                                                    rail: rail, origin: .tool)
        let checklistId = try XCTUnwrap(checklist.cardId)
        let busy = await h.lens.presentProactiveCard(.leave(leave), rail: rail, origin: .provider, visual: .list,
                                                     stillWanted: { asks += 1; return true })
        XCTAssertEqual(busy, .busy("checklist"))
        XCTAssertEqual(asks, 2, "never asked while the lens takes no card")
        XCTAssertEqual(h.lens.debugCardIdForTests, checklistId)
    }

    /// The shared path's conversation check (the L12 check's nit: meeting-brief and cloud-bridge call the path directly,
    /// without leave-now's policy in front): with the lens `.available`, a conversation whose voice state takes no card
    /// (reconnecting, a lost mic) gets nothing installed and the caller's `stillWanted` is never asked.
    func testTheSharedSendPathNeedsAConversationThatTakesCards() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        let leave = try card(h)
        var asks = 0
        for voice: VoiceState in [.reconnecting(attempt: 1, of: 3), .paused(.micLost)] {
            var v = VoiceLensSnapshot()
            v.voice = voice
            h.lens.voiceChanged(v)
            await h.settle()
            XCTAssertEqual(h.lens.availability, .available, "\(voice)")
            XCTAssertTrue(h.lens.conversationActive, "\(voice)")
            let outcome = await h.lens.presentProactiveCard(.leave(leave), rail: nil, origin: .provider,
                                                            stillWanted: { asks += 1; return true })
            XCTAssertEqual(outcome, .noConversation, "\(voice)")
            XCTAssertNil(h.lens.debugCardIdForTests, "\(voice): nothing installed")
        }
        XCTAssertEqual(asks, 0)
        XCTAssertTrue(h.records("lens_card_installed").isEmpty)
        // Back to a voice state that takes cards: the same call sends.
        var v = VoiceLensSnapshot()
        v.voice = .listening
        h.lens.voiceChanged(v)
        await h.settle()
        let sent = await h.lens.presentProactiveCard(.leave(leave), rail: nil, origin: .provider)
        guard case .sent = sent else { return XCTFail("\(sent)") }
    }

    // MARK: Critique A3: the holds and the alert

    func testHeldCardMovesThePendingAlertToTheHoldDeadline() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        let scheduled = try XCTUnwrap(h.notifier.pending.first)
        XCTAssertEqual(scheduled.id, alertId)
        XCTAssertEqual(scheduled.fireAt, t("09:36", 20))
        h.wearerSpeaking(true)                        // he is talking at the heads-up moment
        await headsUp(h)
        XCTAssertEqual(h.decision, .hold(.headsUp, until: t("09:36", 30), why: .floor))
        XCTAssertNil(h.lens.debugCardIdForTests, "nothing goes up over a busy floor")
        let moved = try XCTUnwrap(h.notifier.applied.last?.add.first)
        XCTAssertEqual(moved.id, alertId, "the same id, so the request replaces the pending one")
        XCTAssertEqual(moved.fireAt, t("09:36", 35), "the hold's end + 5 s")
        XCTAssertTrue(moved.held)
        XCTAssertEqual(h.notifier.pending.map(\.id), [alertId])
        XCTAssertFalse(h.notifier.removed.contains(alertId))
        XCTAssertEqual(h.leaveNow.lastOutput?.nextCheck, t("09:36", 30), "checked again at the hold's end")

        // Through the real notifier: the request with that id comes again, its trigger at 09:36:35 London time.
        let center = StubCenter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = london
        let notifier = LeaveNotifier(center: center, log: h.log, now: { [unowned h] in h.clock.now }, calendar: { calendar },
                                     appActive: { true })
        notifier.apply(LeaveNoticeChanges(add: [scheduled]))
        notifier.apply(try XCTUnwrap(h.notifier.applied.last))
        XCTAssertEqual(center.added.map(\.identifier), [alertId, alertId])
        let trigger = try XCTUnwrap(center.added.last?.trigger as? UNCalendarNotificationTrigger)
        let c = trigger.dateComponents
        XCTAssertEqual([c.year, c.month, c.day, c.hour, c.minute, c.second], [2026, 10, 26, 9, 36, 35])
        XCTAssertEqual(center.pending.keys.sorted(), [alertId], "one pending request")
    }

    func testHoldExpiryRechecksAvailabilityAndFloor() async throws {
        // An owed create holds the card; at the hold's end the lens was dismissed meanwhile: the phone, no restart.
        let h = await harness(attached: true, gate: locked)
        defer { h.cleanUp() }
        h.oweACreate()
        XCTAssertTrue(h.tools.createOwed)
        await headsUp(h)
        XCTAssertEqual(h.decision, .hold(.headsUp, until: t("09:36", 30), why: .floor), "critique B13: an owed create holds it")
        XCTAssertNil(h.lens.debugCardIdForTests)
        h.display.debugStopByGlassesForTests()
        await h.settle(0.3)
        XCTAssertEqual(h.lens.availability, .dismissed)
        await headsUp(h, at: 30)
        XCTAssertEqual(h.decision, .phone(.headsUp))
        XCTAssertEqual(h.display.debugStartsForTests, 1, "no restart at the hold's end")
        XCTAssertTrue(h.records("lens_dismiss_restart").isEmpty)
        XCTAssertNil(h.lens.debugCardIdForTests)

        // Still owed at the hold's end, the lens up: the card goes up anyway, silently (critique A3: floor, then the lens).
        let busy = await harness()
        defer { busy.cleanUp() }
        busy.oweACreate()
        await headsUp(busy)
        XCTAssertEqual(busy.decision, .hold(.headsUp, until: t("09:36", 30), why: .floor))
        await headsUp(busy, at: 30)
        XCTAssertTrue(busy.tools.createOwed, "the create is still owed")
        XCTAssertEqual(busy.leaveOnLens?.kind, .headsUp, "after its 30 s the silent card goes up over the busy floor")
        XCTAssertEqual(busy.creates.count, 0, "the card asked for no reply")

        // Freed before the end: checked again at the end, it goes up.
        let freed = await harness()
        defer { freed.cleanUp() }
        freed.oweACreate()
        await headsUp(freed)
        XCTAssertNil(freed.lens.debugCardIdForTests)
        freed.tools.tick()                            // the owed reply goes out
        XCTAssertFalse(freed.tools.createOwed)
        await headsUp(freed, at: 30)
        XCTAssertEqual(freed.leaveOnLens?.kind, .headsUp)
    }

    /// Design §6.2: a card held for the floor goes up when the floor frees, not at the hold's end.
    func testAHeldCardGoesUpWhenTheFloorFrees() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.don = "unknown"                             // worn, not clearly engaged: the alert stays (critique A1)
        h.wearerSpeaking(true)
        await headsUp(h)
        XCTAssertEqual(h.decision, .hold(.headsUp, until: t("09:36", 30), why: .floor))
        h.leaveNow.start()                            // ticks run on the controller's own clock from here
        h.wearerSpeaking(false)
        // AppModel.voiceStateChanged forwards the voice state (hearing, then listening).
        h.leaveNow.voiceChanged(.hearing, wasCold: false)
        h.leaveNow.voiceChanged(.listening, wasCold: false)
        await h.clock.advance(by: 1.1)
        let up = await h.eventually { h.leaveOnLens != nil }
        XCTAssertTrue(up, "the floor freed at 09:36: the card went up then, not at 09:36:30")
        XCTAssertEqual(h.leaveOnLens?.kind, .headsUp)
        XCTAssertLessThan(h.clock.now, t("09:36", 30))
        XCTAssertEqual(h.records("leave_plan").last?.data["trigger"], "floor_freed")
        XCTAssertFalse(h.notifier.removed.contains(alertId), "not clearly engaged: the alert stays")
    }

    /// Critique A3 with B13, at the hold's end: the floor was free when the tick read the surface, and he started talking
    /// while the tick waited on a fix. The decision is made again with the surface as it is at the send: the floor's 30 s are
    /// over, so the silent card goes up now, before its alert, not a check later.
    func testAtTheHoldsEndTheCardGoesUpEvenIfTheFloorTurnedBusyMeanwhile() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.location.fixAge = 200                       // every fix comes back stale: each check asks for one
        h.wearerSpeaking(true)
        await headsUp(h)
        XCTAssertEqual(h.decision, .hold(.headsUp, until: t("09:36", 30), why: .floor))
        h.wearerSpeaking(false)                       // free when the hold's end check reads the surface
        h.location.fixDelay = 0.5
        h.clock.set(t("09:36", 30))
        let tick = Task { @MainActor in await h.leaveNow.refreshNow(trigger: .timer) }
        await ManualLeaveClock.settle()
        h.wearerSpeaking(true)                        // he starts talking while that check waits on the fix
        await h.clock.advance(by: 0.6)
        _ = await tick.value
        XCTAssertTrue(h.conversation.wearerSpeaking)
        XCTAssertEqual(h.leaveOnLens?.kind, .headsUp, "the floor's 30 s are over: the silent card goes up at the hold's end")
        XCTAssertLessThan(h.clock.now, t("09:36", 35), "before the moved alert would fire")
        XCTAssertEqual(h.creates.count, 0, "silent")
    }

    /// The conversation's own synchronous checks before the lens: the probe's hold, a memo, the floor.
    func testPresentLeaveCardChecksTheProbeTheMemoAndTheFloorFirst() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        let leave = try card(h)
        h.conversation.setLensHeldByProbe(true)
        let probe = await h.conversation.presentLeaveCard(leave, floorMayBeBusy: true)
        XCTAssertEqual(probe, .notSent(.probe))
        h.conversation.setLensHeldByProbe(false)
        h.conversation.memo = MemoLensState(since: h.conversation.now)
        let memo = await h.conversation.presentLeaveCard(leave, floorMayBeBusy: true)
        XCTAssertEqual(memo, .notSent(.memo))
        h.conversation.memo = nil
        h.oweACreate()
        let held = await h.conversation.presentLeaveCard(leave, floorMayBeBusy: false)
        XCTAssertEqual(held, .held(.floor))
        h.tools.debugDeliveriesRunningForTests = 1
        h.tools.tick()
        XCTAssertFalse(h.tools.createOwed)
        let delivering = await h.conversation.presentLeaveCard(leave, floorMayBeBusy: false)
        XCTAssertEqual(delivering, .held(.floor), "critique B13: a running delivery holds the floor too")
        XCTAssertNil(h.lens.debugCardIdForTests, "nothing went up")
        // Its 30 s are over: the floor no longer holds it.
        let over = await h.conversation.presentLeaveCard(leave, floorMayBeBusy: true)
        guard case .sent = over else { return XCTFail("\(over)") }
        XCTAssertEqual(h.leaveOnLens?.kind, .headsUp)
        h.tools.debugDeliveriesRunningForTests = 0
    }

    /// Critique A3's busy lens: a card he is using (a checklist) is never covered. The leave card waits up to 60 s from when
    /// it became due, its alert moved past the wait, then the phone has it; the checklist stays.
    func testABusyLensHoldsTheCardThenThePhoneHasIt() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        // The work banner of a running search is busy too: its result card is on the way.
        XCTAssertNil(h.lens.lensBusyReason)
        h.lens.setWork(LensWorkSlot(taskId: "call_q1", lane: .search, topic: "Pret prices", since: 0))
        XCTAssertEqual(h.lens.lensBusyReason, "work")
        let overWork = await h.lens.presentProactiveCard(.leave(try card(h)), rail: nil, origin: .provider)
        XCTAssertEqual(overWork, .busy("work"))
        h.lens.setWork(nil)
        await h.settle()
        XCTAssertNil(h.lens.lensBusyReason)
        let checklist = await h.lens.presentAppCard(.checklist(current: "Passport", next: "Keys", done: 0, total: 3),
                                                    rail: LensRail(.listening, primary: .done), origin: .tool)
        let id = try XCTUnwrap(checklist.cardId)
        XCTAssertEqual(h.lens.lensBusyReason, "checklist")
        let direct = await h.lens.presentProactiveCard(.leave(try card(h)), rail: nil, origin: .provider)
        XCTAssertEqual(direct, .busy("checklist"))
        let viaConversation = await h.conversation.presentLeaveCard(try card(h), floorMayBeBusy: true)
        XCTAssertEqual(viaConversation, .held(.lensBusy))
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "nothing replaced the checklist")
        await headsUp(h)
        XCTAssertEqual(h.decision, .hold(.headsUp, until: t("09:37"), why: .lensBusy))
        XCTAssertEqual(h.notifier.applied.last?.add.first?.fireAt, t("09:37", 5), "the alert moved past the wait")
        await headsUp(h, at: 40)
        XCTAssertEqual(h.lens.debugCardIdForTests, id)
        h.clock.set(t("09:37"))
        await h.leaveNow.refreshNow(trigger: .timer)
        XCTAssertEqual(h.decision, .phone(.headsUp), "after 60 s the phone has it")
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "the checklist stays")
        XCTAssertNil(h.leaveOnLens)
        XCTAssertEqual(h.notifier.pending.map(\.id), [alertId])
    }

    /// The S1026 merge (one owner of the lens at a time): the machine's decision card (an OK before a send here;
    /// presentDecisionCard, origin `.machine`) waits for his decision, so the leave card never covers it. It holds as for a
    /// busy lens, up to 60 s from when it became due, then the phone has it. The decision card stays the frame the glasses
    /// took (`handsFrameShown`, what HandsCoordinator.decisionShown reads), so a pinch he means for it lands on it and no
    /// Done of a leave card is ever on the lens in its place.
    func testAMachineDecisionCardIsNeverCoveredThenThePhoneHasIt() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        let rail = LensRail(.listening, primary: .decline, secondary: .approve)
        let ok = await h.lens.presentDecisionCard(.answer(hero: "Send it?", lines: ["To Sam Patel \u{00B7} gmail.com"],
                                                          provenance: nil), rail: rail, until: nil, task: 1)
        let id = try XCTUnwrap(ok.cardId)
        XCTAssertTrue(h.lens.decisionCardUp)
        XCTAssertEqual(h.conversation.handsFrameShown, id, "the glasses took the decision card")
        XCTAssertEqual(h.lens.lensBusyReason, "decision")
        let direct = await h.lens.presentProactiveCard(.leave(try card(h)), rail: nil, origin: .provider)
        XCTAssertEqual(direct, .busy("decision"))
        let viaConversation = await h.conversation.presentLeaveCard(try card(h), floorMayBeBusy: true)
        XCTAssertEqual(viaConversation, .held(.lensBusy))
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "nothing replaced the machine's decision card")
        XCTAssertEqual(h.conversation.handsFrameShown, id)
        await headsUp(h)
        XCTAssertEqual(h.decision, .hold(.headsUp, until: t("09:37"), why: .lensBusy))
        XCTAssertEqual(h.notifier.applied.last?.add.first?.fireAt, t("09:37", 5), "the alert moved past the wait")
        h.clock.set(t("09:37"))
        await h.leaveNow.refreshNow(trigger: .timer)
        XCTAssertEqual(h.decision, .phone(.headsUp), "after 60 s the phone has it")
        XCTAssertEqual(h.lens.debugCardIdForTests, id, "the decision card stays")
        XCTAssertEqual(h.conversation.handsFrameShown, id)
        XCTAssertNil(h.leaveOnLens)
        XCTAssertEqual(h.notifier.pending.map(\.id), [alertId])
    }

    // MARK: Critique A1: the lens replaces the alert only when he is clearly engaged

    func testEngagedSendCancelsTheAlertOtherwiseKeepsIt() async throws {
        // Donned, the lens up, and he spoke 2 s before: the card claims the alert.
        let engaged = await harness()
        defer { engaged.cleanUp() }
        engaged.clock.set(t("09:35", 58))
        engaged.leaveNow.noteWearerActivity()
        await headsUp(engaged)
        XCTAssertEqual(engaged.leaveOnLens?.kind, .headsUp)
        XCTAssertEqual(engaged.notifier.applied.last?.remove, [alertId], "the scheduled alert is cancelled")
        XCTAssertTrue(engaged.notifier.pending.isEmpty)
        XCTAssertEqual(engaged.leaveNow.status.pendingAlerts, 0)
        XCTAssertEqual(engaged.ledger.trip(tripKey).seen, [.headsUp])
        let claimed = try XCTUnwrap(engaged.records("leave_card").last { $0.data["sent"] != nil })
        XCTAssertEqual(claimed.data["engaged"], .bool(true))
        XCTAssertEqual(claimed.data["alert_kept"], .bool(false))

        // The don state unknown (worn, not donned): the card goes up AND the alert stays.
        let unknown = await harness()
        defer { unknown.cleanUp() }
        unknown.don = "unknown"
        unknown.clock.set(t("09:35", 58))
        unknown.leaveNow.noteWearerActivity()
        await headsUp(unknown)
        XCTAssertEqual(unknown.leaveOnLens?.kind, .headsUp)
        XCTAssertFalse(unknown.notifier.removed.contains(alertId))
        XCTAssertEqual(unknown.notifier.pending.map(\.id), [alertId])
        XCTAssertEqual(unknown.leaveNow.status.pendingAlerts, 1)
        XCTAssertTrue(unknown.ledger.trip(tripKey).seen.isEmpty, "a sent card is not a seen card")
        XCTAssertEqual(unknown.ledger.trip(tripKey).shown, [.headsUp])

        // Donned but no activity for a minute and no keep-awake: the alert stays too.
        let quiet = await harness()
        defer { quiet.cleanUp() }
        quiet.clock.set(t("09:35"))
        quiet.leaveNow.noteWearerActivity()
        await headsUp(quiet)
        XCTAssertEqual(quiet.leaveOnLens?.kind, .headsUp)
        XCTAssertEqual(quiet.notifier.pending.map(\.id), [alertId])
        let kept = try XCTUnwrap(quiet.records("leave_card").last { $0.data["sent"] != nil })
        XCTAssertEqual(kept.data["engaged"], .bool(false))
        XCTAssertEqual(kept.data["alert_kept"], .bool(true))

        // Donned, no activity for a minute, but the mic is open with keep-awake running: engaged (critique A1).
        let awake = await harness()
        defer { awake.cleanUp() }
        awake.lens.keepAliveProven = true             // H4 passed: the keep-awake repaint runs while the mic is open
        XCTAssertTrue(awake.lens.keepAwakeRunning)
        awake.clock.set(t("09:35"))
        awake.leaveNow.noteWearerActivity()
        await headsUp(awake)
        XCTAssertEqual(awake.leaveOnLens?.kind, .headsUp)
        XCTAssertEqual(awake.notifier.applied.last?.remove, [alertId], "the mic open and kept awake: the alert is cancelled")
        XCTAssertEqual(awake.ledger.trip(tripKey).seen, [.headsUp])
    }

    // MARK: Plan issue 12: only Done dismisses

    func testOnlyDoneOnTheLeaveCardCountsAsDismissed() async throws {
        for reason in ["replaced", "stale", "new_topic"] {
            let h = await harness()
            defer { h.cleanUp() }
            h.don = "unknown"                         // not clearly engaged, so the alert stays and can be watched
            await headsUp(h)
            let id = try XCTUnwrap(h.lens.debugCardIdForTests, reason)
            h.lens.clearCard(id: id, reason: reason)
            await h.settle()
            XCTAssertTrue(h.lensEvents.contains(.cardCleared(frameId: id, reason: reason)), reason)
            let trip = h.ledger.trip(tripKey)
            XCTAssertFalse(trip.dismissed, reason)
            XCTAssertTrue(trip.declined.isEmpty, reason)
            XCTAssertTrue(trip.seen.isEmpty, reason)
            XCTAssertEqual(h.records("leave_card").last?.data["dismissed"], .bool(false), reason)
            await headsUp(h, at: 10)
            XCTAssertEqual(h.notifier.pending.map(\.id), [alertId], "\(reason): the stage is open, the alert stays")
        }
        // Done: seen and declined, so its alert goes (a tick a second later) and no "Leave now" follows.
        let h = await harness()
        defer { h.cleanUp() }
        h.don = "unknown"
        await headsUp(h)
        XCTAssertNotNil(h.lens.debugCardIdForTests)
        XCTAssertEqual(h.notifier.pending.map(\.id), [alertId])
        h.leaveNow.start()
        h.lens.perform(.done, source: .voice)
        await h.settle()
        let trip = h.ledger.trip(tripKey)
        XCTAssertTrue(trip.dismissed)
        XCTAssertEqual(trip.declined, [.headsUp])
        XCTAssertEqual(trip.seen, [.headsUp])
        XCTAssertEqual(h.records("leave_card").last?.data["cleared"], "done")
        await h.clock.advance(by: 1.1)
        let cancelled = await h.eventually { h.notifier.removed.contains(alertId) }
        XCTAssertTrue(cancelled, "Done is seen: the alert is cancelled")
        XCTAssertEqual(h.records("leave_plan").last?.data["trigger"], "card_done")
    }

    /// Done that lands while a tick waits (here on the motion query): that tick began from the ledger before it, and its
    /// write must not undo it. The alert still goes once the tick after Done runs.
    func testADoneWhileATickWaitsStaysDone() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.don = "unknown"                             // not clearly engaged: the alert stays until Done
        await headsUp(h)
        XCTAssertNotNil(h.leaveOnLens)
        h.leaveNow.start()
        h.location.motionDelay = 0.5
        h.clock.set(t("09:36", 5))
        let tick = Task { @MainActor in await h.leaveNow.refreshNow(trigger: .timer) }
        await ManualLeaveClock.settle()
        h.lens.perform(.done, source: .voice)         // while that tick waits on the motion
        await h.settle()
        XCTAssertTrue(h.ledger.trip(tripKey).dismissed)
        h.location.motionDelay = 0                    // only the tick in flight waits
        await h.clock.advance(by: 1.1)
        _ = await tick.value
        let cancelled = await h.eventually { h.notifier.removed.contains(alertId) }
        XCTAssertTrue(cancelled, "Done is seen: the alert is cancelled")
        XCTAssertTrue(h.ledger.trip(tripKey).dismissed, "the tick that began before Done did not undo it")
        XCTAssertEqual(h.ledger.trip(tripKey).seen, [.headsUp])
    }

    // MARK: The notifier (design §3)

    func testNotifierTouchesOnlyLeaveIds() async throws {
        let center = StubCenter()
        center.holdTheCameraNotice()
        center.status = .allowed(timeSensitive: true)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = london
        let now = t("09:30")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("leave-notifier-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = ProbeLog(directory: dir)
        let notifier = LeaveNotifier(center: center, log: log, now: { now }, calendar: { calendar }, appActive: { true })
        await notifier.refresh()
        XCTAssertTrue(notifier.allowed)
        let key = tripKey
        let headsUp = LeaveNotice(id: alertId, tripKey: key, kind: .headsUp, fireAt: t("09:36", 20), title: "Leave by 09:41",
                                  body: "in 5 min · 10:00 ML lecture · 14 min walk", sound: true, leaveAt: t("09:41"),
                                  lineAlert: false, tripStart: t("10:00"))
        var change = headsUp
        change.id = LeaveNotices.id(trip: key, kind: .change)
        change.kind = .change
        change.fireAt = now
        change.sound = false
        var smuggled = headsUp
        smuggled.id = CameraNotice.notificationId
        notifier.apply(LeaveNoticeChanges(add: [headsUp, change, smuggled],
                                          remove: [CameraNotice.notificationId, "leave.fedcba9876543210.heads_up"],
                                          removeDelivered: [CameraNotice.notificationId, "leave.fedcba9876543210.change"]))
        // Only leave ids are added, cancelled or taken out; the camera notice is untouched.
        XCTAssertEqual(center.added.map(\.identifier), [alertId, change.id])
        XCTAssertEqual(center.removedPending, ["leave.fedcba9876543210.heads_up"])
        XCTAssertEqual(center.removedDelivered, ["leave.fedcba9876543210.change"])
        XCTAssertNotNil(center.pending[CameraNotice.notificationId])
        XCTAssertTrue(center.delivered.contains(CameraNotice.notificationId))
        // The category is added next to the app's others.
        XCTAssertEqual(Set(center.categories.map(\.identifier)), ["CAMERA", "LEAVE"])
        XCTAssertTrue(center.categories.first { $0.identifier == "LEAVE" }?.actions.isEmpty ?? false)

        // The scheduled heads-up (design §3): Time Sensitive, relevance 1, thread and category, its sound, codes only.
        let scheduled = try XCTUnwrap(center.added.first)
        let content = scheduled.content
        XCTAssertEqual(content.title, "Leave by 09:41")
        XCTAssertEqual(content.body, "in 5 min · 10:00 ML lecture · 14 min walk")
        XCTAssertEqual(content.interruptionLevel, .timeSensitive)
        XCTAssertEqual(content.relevanceScore, 1)
        XCTAssertEqual(content.threadIdentifier, "leave")
        XCTAssertEqual(content.categoryIdentifier, "LEAVE")
        XCTAssertNotNil(content.sound)
        XCTAssertEqual(content.userInfo as? [String: String], ["leave": "heads_up", "trip": key])
        let trigger = try XCTUnwrap(scheduled.trigger as? UNCalendarNotificationTrigger)
        let c = trigger.dateComponents
        XCTAssertEqual([c.year, c.month, c.day, c.hour, c.minute, c.second], [2026, 10, 26, 9, 36, 20])
        XCTAssertEqual(c.timeZone, london)
        XCTAssertFalse(trigger.repeats)
        // The change, due now and silent: posted at once, no sound.
        let posted = try XCTUnwrap(center.added.last)
        XCTAssertNil(posted.trigger)
        XCTAssertNil(posted.content.sound)
        // The log: codes only.
        let ops = log.tail(limit: 50).filter { $0.ev == "leave_notice" }.map { $0.data["op"]?.stringValue ?? "" }
        XCTAssertEqual(ops, ["cancel", "remove_delivered", "schedule", "post"])
        for record in log.tail(limit: 50) {
            let text = String(describing: record.data)
            for secret in ["ML lecture", "Leave by", "Bush"] { XCTAssertFalse(text.contains(secret), "\(record.ev): \(text)") }
        }
        // The same id again is an update; pending ids from the notifier are leave ids only.
        notifier.apply(LeaveNoticeChanges(add: [headsUp]))
        XCTAssertEqual(log.tail(limit: 50).filter { $0.ev == "leave_notice" }.last?.data["op"], "update")
        let pending = await notifier.pendingLeaveIds()
        XCTAssertEqual(pending, [alertId])
    }

    /// Landing fix (26 Oct): Forget everything and Time to leave going off take every delivered leave alert out of
    /// Notification Center, as its words hold the event's title. Only `leave.` ids: the camera notice stays, and pending
    /// alerts are left to the controller's and the engine's own cancels. Logged as `remove_delivered`, codes only.
    func testDeliveredLeaveAlertsLeaveNotificationCenterByLeaveIdOnly() async throws {
        let center = StubCenter()
        center.holdTheCameraNotice()
        center.status = .allowed(timeSensitive: true)
        let delivered = ["leave.aaaaaaaaaaaaaaaa.heads_up", "leave.bbbbbbbbbbbbbbbb.change"]
        center.delivered.formUnion(delivered)
        let pendingId = "leave.cccccccccccccccc.heads_up"
        center.pending[pendingId] = UNNotificationRequest(identifier: pendingId, content: UNMutableNotificationContent(),
                                                          trigger: UNTimeIntervalNotificationTrigger(timeInterval: 900, repeats: false))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("leave-delivered-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = ProbeLog(directory: dir)
        let notifier = LeaveNotifier(center: center, log: log, appActive: { true })
        await notifier.refresh()
        await notifier.removeDeliveredLeaveNow()
        XCTAssertEqual(center.removedDelivered, delivered)
        XCTAssertEqual(center.delivered, [CameraNotice.notificationId], "the camera notice stays")
        XCTAssertNotNil(center.pending[CameraNotice.notificationId])
        XCTAssertNotNil(center.pending[pendingId], "pending alerts are cancelled elsewhere")
        XCTAssertEqual(center.removedPending, [])
        let notices = log.tail(limit: 20).filter { $0.ev == "leave_notice" }
        XCTAssertEqual(notices.map { $0.data["op"]?.stringValue ?? "" }, ["remove_delivered", "remove_delivered"])
        XCTAssertEqual(notices.map { $0.data["kind"]?.stringValue ?? "" }, ["heads_up", "change"])
        // Nothing of leave-now's left: nothing more is taken out or logged.
        await notifier.removeDeliveredLeaveNow()
        XCTAssertEqual(center.removedDelivered, delivered)
        XCTAssertEqual(log.tail(limit: 20).filter { $0.ev == "leave_notice" }.count, 2)

        // Through the controller, with the notifier as AppModel+Leave wires it: Forget everything, then Time to leave off.
        let h = await harness()
        defer { h.cleanUp() }
        let wired = StubCenter()
        wired.holdTheCameraNotice()
        wired.delivered.formUnion(delivered)
        h.leaveNow.notifier = LeaveNotifier(center: wired, log: h.log, appActive: { true })
        h.leaveNow.forgetEverything()
        let wiped = await h.eventually { wired.removedDelivered == delivered }
        XCTAssertTrue(wiped, "Forget everything: \(wired.removedDelivered)")
        XCTAssertEqual(wired.delivered, [CameraNotice.notificationId])
        let later = "leave.dddddddddddddddd.heads_up"
        wired.delivered.insert(later)
        var off = ExperienceSettings()
        off.leaveNow = false
        h.leaveNow.settings = LeaveSettings(off)
        let switchedOff = await h.eventually { wired.removedDelivered == delivered + [later] }
        XCTAssertTrue(switchedOff, "Time to leave off: \(wired.removedDelivered)")
        XCTAssertEqual(wired.delivered, [CameraNotice.notificationId])
    }

    /// Notification permission is asked once a launch, with Aster in front and Time to leave on (design §6.9, the plan).
    func testNotificationPermissionIsAskedOnceInFrontWithLeaveNowOn() async throws {
        let center = StubCenter()
        var front = false
        let notifier = LeaveNotifier(center: center, log: ProbeLog(directory: FileManager.default.temporaryDirectory
                                         .appendingPathComponent("leave-ask-\(UUID().uuidString)")),
                                     appActive: { front })
        await notifier.readThenAsk(leaveNowOn: true)
        XCTAssertTrue(center.asks.isEmpty, "never from the background")
        front = true
        await notifier.readThenAsk(leaveNowOn: false)
        XCTAssertTrue(center.asks.isEmpty, "never with Time to leave off")
        await notifier.readThenAsk(leaveNowOn: true)
        XCTAssertEqual(center.asks, [[.alert, .sound]])
        XCTAssertTrue(notifier.allowed, "read again after the answer")
        await notifier.readThenAsk(leaveNowOn: true)
        XCTAssertEqual(center.asks.count, 1, "once")
        // Not determined again (a new launch would ask; this launch never asks twice).
        center.status = .notDetermined
        await notifier.readThenAsk(leaveNowOn: true)
        XCTAssertEqual(center.asks.count, 1, "once a launch")
        // The XCTest host app never asks.
        let quietCenter = StubCenter()
        let hosted = LeaveNotifier(center: quietCenter, appActive: { true }, asksAutomatically: false)
        await hosted.readThenAsk(leaveNowOn: true)
        XCTAssertTrue(quietCenter.asks.isEmpty)

        // Through the controller: Aster comes to the front with Time to leave on.
        let h = await harness()
        defer { h.cleanUp() }
        let controllerCenter = StubCenter()
        h.leaveNow.notifier = LeaveNotifier(center: controllerCenter, log: h.log, appActive: { true })
        h.leaveNow.appBecameActive()
        let asked = await h.eventually { controllerCenter.asks.count == 1 }
        XCTAssertTrue(asked)
        var off = ExperienceSettings()
        off.leaveNow = false
        let offCenter = StubCenter()
        h.leaveNow.notifier = LeaveNotifier(center: offCenter, log: h.log, appActive: { true })
        h.leaveNow.settings = LeaveSettings(off)
        h.leaveNow.appBecameActive()
        await h.settle(0.3)
        XCTAssertTrue(offCenter.asks.isEmpty, "Time to leave off: never asked")
    }

    /// Alerts an earlier run left pending (an event that moved or was cancelled while Aster was not running) are
    /// cancelled once a read can be trusted; a locked phone's empty read cancels nothing; the camera notice stays.
    func testAlertsAnEarlierRunLeftAreCancelledOnceTheReadIsTrusted() async throws {
        // A relaunch: Notification Center still holds an alert the last run scheduled for an event that has since moved,
        // next to the camera notice.
        let h = ProactiveHarness(at: t("09:31"), events: [lecture], from: home, zone: london)
        defer { h.cleanUp() }
        let center = StubCenter()
        center.holdTheCameraNotice()
        center.status = .allowed(timeSensitive: true)
        let old = "leave.1111111111111111.heads_up"
        center.pending[old] = UNNotificationRequest(identifier: old, content: UNMutableNotificationContent(),
                                                    trigger: UNTimeIntervalNotificationTrigger(timeInterval: 900, repeats: false))
        h.leaveNow.notifier = LeaveNotifier(center: center, log: h.log, now: { [unowned h] in h.clock.now }, appActive: { true })
        await h.start()
        h.calendar.protectedData = false              // the phone is locked: its calendar reads empty
        h.leaveNow.start()
        await h.clock.advance(by: 1.1)
        let first = await h.eventually { h.leaveNow.evaluatedAt != nil }
        XCTAssertTrue(first, "the launch tick ran")
        XCTAssertNil(h.leaveNow.lastOutput?.trip, "nothing read")
        XCTAssertFalse(center.removedPending.contains(old), "a locked phone's empty read settles nothing")
        XCTAssertNotNil(center.pending[old])
        // Unlocked, but the permission not read yet (the engine wants no alert at all then): still nothing settled.
        h.calendar.protectedData = true
        h.notificationsAllowed = false
        h.leaveNow.poke(.calendarChanged)
        await h.clock.advance(by: 1.1)
        let second = await h.eventually { h.leaveNow.lastOutput?.trip != nil }
        XCTAssertTrue(second, "the unlocked read has the trip")
        XCTAssertFalse(center.removedPending.contains(old), "no alert is wanted before the permission is read: nothing settled")
        // Unlocked and allowed: the read can be trusted. The trip ahead gets its own alert; the old one nothing wants goes.
        h.notificationsAllowed = true
        h.leaveNow.poke(.calendarChanged)
        await h.clock.advance(by: 1.1)
        let cancelled = await h.eventually { center.removedPending.contains(old) }
        XCTAssertTrue(cancelled, "nothing wants it any more")
        XCTAssertNil(center.pending[old])
        XCTAssertNotNil(center.pending[alertId], "the trip ahead's own alert is scheduled")
        XCTAssertNotNil(center.pending[CameraNotice.notificationId], "the camera notice is never touched")
        XCTAssertFalse(center.removedPending.contains(CameraNotice.notificationId))
        XCTAssertTrue(center.removedDelivered.isEmpty)
        // Settled once: a later tick asks nothing more of it.
        let removals = center.removedPending.count
        h.clock.set(t("09:32"))
        await h.leaveNow.refreshNow(trigger: .timer)
        XCTAssertEqual(center.removedPending.count, removals)
    }

    /// Forget everything cancels an earlier run's alerts too, not only this run's (their words hold titles as well): here
    /// the phone is locked, so no read has settled them yet. Only leave ids are touched; the camera notice stays.
    func testForgetEverythingAlsoCancelsTheAlertsAnEarlierRunLeft() async throws {
        let h = ProactiveHarness(at: t("09:31"), events: [lecture], from: home, zone: london)
        defer { h.cleanUp() }
        let center = StubCenter()
        center.holdTheCameraNotice()
        center.status = .allowed(timeSensitive: true)
        let old = "leave.1111111111111111.heads_up"
        center.pending[old] = UNNotificationRequest(identifier: old, content: UNMutableNotificationContent(),
                                                    trigger: UNTimeIntervalNotificationTrigger(timeInterval: 900, repeats: false))
        h.leaveNow.notifier = LeaveNotifier(center: center, log: h.log, now: { [unowned h] in h.clock.now }, appActive: { true })
        await h.start()
        h.calendar.protectedData = false              // the phone is locked: its calendar reads empty, nothing is settled
        h.leaveNow.start()
        await h.clock.advance(by: 1.1)
        let ran = await h.eventually { h.leaveNow.evaluatedAt != nil }
        XCTAssertTrue(ran, "the launch tick ran")
        XCTAssertNil(h.leaveNow.lastOutput?.trip, "nothing read, so nothing of this run's is pending")
        XCTAssertNotNil(center.pending[old], "a locked phone's read settled nothing")
        XCTAssertTrue(center.removedPending.isEmpty)

        h.leaveNow.forgetEverything()

        XCTAssertEqual(center.removedPending, [old], "the earlier run's alert goes with Forget everything")
        XCTAssertNil(center.pending[old])
        XCTAssertNotNil(center.pending[CameraNotice.notificationId], "the camera notice is never touched")
        XCTAssertTrue(center.delivered.contains(CameraNotice.notificationId))
        XCTAssertTrue(center.removedDelivered.isEmpty)
    }

    // MARK: Design §1.3, §6.2: the re-send on don

    /// The heads-up while the lens is hidden goes to the phone, and its alert fires at 09:36:20. The lens is back inside the
    /// stage: the card goes up once, and that delivered alert is taken out of Notification Center with it, once (the L12
    /// check's should-fix: since L12 only act()'s merge does this).
    func testTheReSendTakesItsDeliveredAlertOutOnceTheCardIsUp() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.lens.hideLens(source: .voice)
        await h.settle()
        await headsUp(h)
        XCTAssertEqual(h.decision, .phone(.headsUp), "hidden: the phone has it")
        await headsUp(h, at: 25)                      // its alert fired at 09:36:20
        XCTAssertEqual(h.ledger.trip(tripKey).notified, [.headsUp])
        XCTAssertNil(h.leaveOnLens)
        XCTAssertTrue(h.notifier.applied.flatMap(\.removeDelivered).isEmpty)
        h.lens.debugForceAvailableForTests()          // the lens is back, still in the heads-up stage
        await h.settle()
        await headsUp(h, at: 40)
        XCTAssertEqual(h.leaveOnLens?.kind, .headsUp, "the re-send: the card goes up")
        XCTAssertEqual(h.notifier.applied.flatMap(\.removeDelivered), [alertId], "its delivered alert comes out with it")
        XCTAssertEqual(h.ledger.trip(tripKey).shown, [.headsUp])
        XCTAssertTrue(h.ledger.trip(tripKey).refired)
        // Once: a later check puts nothing up again and takes nothing more out.
        let cardId = h.lens.debugCardIdForTests
        await headsUp(h, at: 55)
        XCTAssertEqual(h.lens.debugCardIdForTests, cardId)
        XCTAssertEqual(h.notifier.applied.flatMap(\.removeDelivered), [alertId], "once")
        XCTAssertEqual(h.records("leave_card").filter { $0.data["sent"] == .bool(true) }.count, 1)
    }

    /// A re-send whose card does not go up (the send itself fails, the lens still `.available`) takes nothing out of
    /// Notification Center: the alert stays where he can see it. The step after the failed send would decide the re-send
    /// again, but that decision is not acted on in this tick, so its delivered alert is not taken out either.
    func testAReSendThatFailsTakesNothingOut() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.lens.hideLens(source: .voice)
        await h.settle()
        await headsUp(h)
        await headsUp(h, at: 25)
        XCTAssertEqual(h.ledger.trip(tripKey).notified, [.headsUp])
        h.lens.debugForceAvailableForTests()
        await h.settle()
        h.display.debugAcceptSendsForTests = false    // the display takes no frame: the card's send fails
        await headsUp(h, at: 40)
        let tried = try XCTUnwrap(h.records("leave_card").last { $0.data["sent"] != nil })
        XCTAssertEqual(tried.data["sent"], .bool(false))
        XCTAssertEqual(tried.data["reason"], "failed")
        XCTAssertEqual(h.lens.availability, .available)
        XCTAssertNil(h.lens.debugCardIdForTests)
        XCTAssertTrue(h.ledger.trip(tripKey).shown.isEmpty)
        XCTAssertTrue(h.notifier.applied.flatMap(\.removeDelivered).isEmpty, "nothing taken out for a card that never went up")
    }

    /// Design §6.2: the lens coming back is a trigger of its own (`.lensAvailable`, from AppModel's lens-event loop): a card
    /// that went to the phone while the lens was away is re-sent then, not at the next check.
    func testTheLensComingBackReSendsTheCardThen() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        h.lens.hideLens(source: .voice)
        await h.settle()
        await headsUp(h)
        await headsUp(h, at: 25)                      // its alert fired at 09:36:20
        XCTAssertEqual(h.ledger.trip(tripKey).notified, [.headsUp])
        h.leaveNow.start()                            // ticks run on the controller's own clock from here
        await h.clock.advance(by: 1.1)                // the launch's tick: the lens is still hidden
        let launched = await h.eventually { h.records("leave_plan").last?.data["trigger"] == "launch" }
        XCTAssertTrue(launched)
        XCTAssertNil(h.leaveOnLens)
        let next = try XCTUnwrap(h.leaveNow.lastOutput?.nextCheck)
        h.lens.debugForceAvailableForTests()          // the lens is back
        await h.clock.advance(by: 1.1)
        let up = await h.eventually { h.leaveOnLens != nil }
        XCTAssertTrue(up, "the lens came back: the card went up then")
        XCTAssertLessThan(h.clock.now, next, "before the next check")
        XCTAssertEqual(h.leaveOnLens?.kind, .headsUp)
        XCTAssertEqual(h.records("leave_plan").last?.data["trigger"], "lens_available")
        XCTAssertEqual(h.notifier.applied.flatMap(\.removeDelivered), [alertId])
    }

    // MARK: The step after the card (the L5+L6 check's nit)

    /// act()'s step after the card is final whatever the clock did during the send (`inputs.round = LeaveTiming.maxRounds`):
    /// a send slow enough for the fix to go stale asks for nothing more in that tick, and the decision that step makes is
    /// noted (here the running-late card, due by then).
    func testTheStepAfterTheCardIsFinalWhateverTheClockDidDuringTheSend() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        var x = ExperienceSettings()
        x.leaveTfL = false
        x.leaveRemindAtLeaveTime = true               // so a late card can come due after the heads-up
        h.leaveNow.settings = LeaveSettings(x)
        h.clock.set(t("09:35", 40))                   // a check before the heads-up: at 09:36 the fix and the walk are fresh
        await h.leaveNow.refreshNow(trigger: .timer)
        let fixes = h.location.fixCalls
        let present = try XCTUnwrap(h.leaveNow.presentCard)
        let late = t("09:50")
        h.leaveNow.presentCard = { [unowned h] card, floorMayBeBusy in
            let result = await present(card, floorMayBeBusy)
            h.clock.set(late)                         // the send took long: the fix is now 14 min old
            return result
        }
        await headsUp(h)
        XCTAssertEqual(h.leaveOnLens?.kind, .headsUp)
        XCTAssertEqual(h.location.fixCalls, fixes, "nothing fetched in that tick, before the card or after it")
        let acted = try XCTUnwrap(h.leaveNow.lastOutput)
        XCTAssertEqual(acted.needs, [], "the step after the card is final: no rounds left")
        XCTAssertEqual(acted.push.kind, .late, "it decided on the late card, due by then")
        XCTAssertEqual(h.ledger.trip(tripKey).due[LeaveCardKind.late.rawValue], late, "and that decision is noted")
    }

    // MARK: Critique B13

    func testNoSecondContentSendWithinOneSecondOfAQuickResult() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        // A quick result is being delivered at the heads-up moment: its card and reply are about to go out.
        h.tools.debugDeliveriesRunningForTests = 1
        await headsUp(h)
        XCTAssertEqual(h.decision, .hold(.headsUp, until: t("09:36", 30), why: .floor), "a running delivery holds the floor")
        XCTAssertNil(h.lens.debugCardIdForTests)
        // The delivery puts its card up (with Speaking · Stop until its reply) and owes the reply.
        let result = await h.lens.presentAppCard(.fact(value: "£3.95", label: "Pret flat white", provenance: nil, image: nil),
                                                 rail: LensRail(.listening, primary: .done), replacingWork: nil, expectSpeech: true,
                                                 origin: .tool)
        let resultId = try XCTUnwrap(result.cardId)
        h.tools.debugDeliveriesRunningForTests = 0
        h.oweACreate()
        await headsUp(h, at: 1)
        XCTAssertEqual(h.lens.debugCardIdForTests, resultId, "a second after the result's card, the leave card waits")
        if case .hold = h.decision {} else { XCTFail("held: \(String(describing: h.decision))") }
        // The reply goes out: the floor is free, but the result's card is still fresh.
        h.tools.tick()
        XCTAssertFalse(h.tools.createOwed)
        await headsUp(h, at: 2)
        XCTAssertEqual(h.lens.debugCardIdForTests, resultId)
        XCTAssertEqual(h.decision?.why, "fresh_card")
        // Its 15 s are over: now the leave card goes up.
        await headsUp(h, at: 16)
        XCTAssertEqual(h.leaveOnLens?.kind, .headsUp)
        XCTAssertNotEqual(h.lens.debugCardIdForTests, resultId)
    }

    // MARK: The card is silent (rules check: glasses first and discreet)

    func testTheCardIsSilentAndGoesToHistoryWithoutItsTitle() async throws {
        let h = await harness()
        defer { h.cleanUp() }
        let contextsBefore = h.contexts.count
        let earconsBefore = h.earcons.played.count    // the Talk's own mic-open earcon is the harness's
        await headsUp(h)
        let leave = try XCTUnwrap(h.leaveOnLens)
        XCTAssertEqual(leave.kind, .headsUp)
        XCTAssertEqual(leave.hero, "Leave in 5 min")
        XCTAssertEqual(h.lens.debugCardOriginForTests, .provider)
        // No speech, no earcon, no reply, no phone line.
        XCTAssertTrue(h.creates.isEmpty, "no response.create")
        XCTAssertEqual(h.earcons.played.count, earconsBefore, "no earcon")
        XCTAssertEqual(h.earcons.faultCloses, 0)
        XCTAssertTrue(h.tools.owedScriptedReasons.isEmpty, "no scripted line")
        XCTAssertFalse(h.tools.createOwed)
        // History: the title-free summary.
        let cards = try XCTUnwrap(h.history.current?.cards)
        XCTAssertEqual(cards.map(\.kind), ["leave"])
        XCTAssertEqual(cards.first?.summary, "Leave in 5 min · by 09:41 · 14 min walk")
        XCTAssertEqual(cards.first?.sent, true)
        for secret in ["ML lecture", "Bush House"] { XCTAssertFalse(cards.first?.summary.contains(secret) ?? true, secret) }
        // The model hears about it in the next context block, as a card it mentions only if asked (critique B9).
        let told = await h.eventually(4) { h.contexts.count > contextsBefore }
        XCTAssertTrue(told)
        let context = try XCTUnwrap(h.contexts.last)
        XCTAssertTrue(context.contains("leave card from the phone (mention it only if asked): \"Leave in 5 min\""), context)
        // The probe log: codes only.
        let logged = try XCTUnwrap(h.records("leave_card").last { $0.data["sent"] != nil })
        XCTAssertEqual(logged.data["sent"], .bool(true))
        XCTAssertEqual(logged.data["path"], "conversation")
        XCTAssertEqual(logged.data["kind"], "heads_up")
        XCTAssertEqual(logged.data["trip_used"], .int(1))
        for record in h.records("leave_card") + h.records("leave_notice") {
            let text = String(describing: record.data)
            for secret in ["ML lecture", "Bush", "51.5"] { XCTAssertFalse(text.contains(secret), "\(record.ev): \(text)") }
        }
        // Counted once in the shared budget of unprompted cards.
        XCTAssertEqual(ProactiveLedger.load(from: h.defaults, zone: london).used(at: t("09:36")), 1)
    }
}
