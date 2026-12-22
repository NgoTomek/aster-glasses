// Wave 2 leave-now L10 (docs/wave2/leave-now-design.md §6.1, §6.2, §6.4, §6.10, §6.11, §7.2, critique A4, B5, B7, B11, B12,
// B14, G): the app shell that produces plans. AppModel wires it in L11 (App/AppModel+Leave.swift), which also adds the
// Settings and Developer calls below (the asks, Forget everything, the budget reset).
//
// App-only (@MainActor), the imperative shell around the pure LeaveEngine. Each tick:
//   1. reads the trips (the calendar through UpcomingSource's store, the timetable), the motion and the surface;
//   2. steps the engine; fetches what it needs, the fix first (the place search and the routes start from it), then the
//      place, routes and line statuses in parallel; every request is bounded at 6 s, a tick at 8 s and 4 rounds (§6.1);
//   3. steps again until nothing more is needed, then acts: puts a lens card up (L12, below), applies the alert changes
//      (L12's notifier), publishes `status` for Settings and Diagnostics, and feeds the latched "Leave:" line (critique A4),
//      whose change fires `onContextLineChanged` (L11 turns it into a context send);
//   4. sleeps until the engine's next check, or a trigger (a poke, debounced 1 s).
// L12, the proactive card in a conversation (design §6.8, §6.9, critique A1-A3, B13): a `.lens` decision is made again
// with the surface as it is now, and in the same main-actor turn the conversation and the lens check everything once more
// (`presentCard`: the probe, a memo, the floor, then only an `.available` lens, never a restart of a dismissed one) before
// the silent card goes up. The ledger records what the send did: a card that went up (its alert cancelled only when he was
// clearly engaged, A1), a lens he dismissed (the stage goes to the phone, A2). Then one more step, final whatever the clock
// did (no rounds left), gives the alerts to apply, so an alert is never posted for a card that just claimed it. A hold moves
// the pending alert to its end + 5 s under the same id (the engine's notices, A3), and a card held for the floor goes up
// when the floor frees. Done on one of these cards (AppModel's lens-event loop, `cardCleared`) is the only clear that
// dismisses, and a card that comes due while he has the lens dismissed declines its stage (the engine, A2). Alerts an
// earlier run left pending that nothing wants any more are cancelled once a read can be trusted, and notification
// permission is asked once a launch with Aster in front (the notifier).
// L14, the resting frame's leave variant (design §6.9 with critique A1, A2, B8, B10, C4, E; LeaveNow/Logic/LeaveResting.swift):
// outside a conversation a `.resting` decision (made again with the surface as it is now) offers the card to the resting
// `Mic off · Talk` frame through LensController.restingLeave and re-decides that frame (`refreshResting`, AppModel's
// refreshIdleStart). The frame swaps it in only on a display that is already started, so leave-now never starts the
// display. The card counts as shown only once the lens reports a good send of its id; its alert goes only when he donned
// and was active in the last 20 s (A1). It stays 60 s, or until Done (the plain frame comes back), Talk (the conversation
// takes over and it is never re-shown, B8) or his Back on the glasses (declined, A2). Not confirmed within 20 s, the
// decision moves to the phone and the offer is withdrawn.
// No network tick runs while a conversation connects; the start's tick waits for the first audio or 3 s (critique G); a
// call that starts connecting mid-tick stops the requests not yet started, and that tick runs again once the gate lifts.
// When the fix cannot be refreshed, the last routes stand with their own checked times (critique B7): a route is never
// asked again from a stale position. Forget everything and Reset today's budget can land while a tick waits on the motion
// or a request (L11 review): that tick writes back nothing it read before (no place, route, fix, ledger, plan or line), asks
// nothing more, and runs again from what is left.
//
// TfL (L13, design §6.5, §6.6): the journey is asked only with TfL on and both the fix and the place in the London box
// (TfLClient, phone-direct). The line statuses that come with it are as old as the journey. A failed call (429 or 420,
// 300, 5xx, empty, timeout) drops TfL's older journeys for that trip, so MapKit transit stands in at once, with no TfL status
// row; after a 429 or 420 TfL is not asked for 60 s (in memory only).
//
// Privacy (design §6.11, critique A5): the fix (30 min at most) and the routes stay in memory; TfL gets the origin rounded
// to about 100 m; the probe log gets codes, counts and buckets only, never a title, a place, a query or a coordinate.
// Nothing here is hardware-verified.

import Combine
import Foundation

/// The phone's answer to a quick_search on a leave turn (design §4.3): the output, or nil and why the search runs as
/// today (`leave_search_shortcut.why`).
struct LeaveSearchAnswer: Equatable, Sendable {
    var output: JSONValue?
    var why: String
}

@MainActor
final class LeaveNowController: ObservableObject {
    /// What Settings › Time to leave and Diagnostics show.
    @Published private(set) var status = LeaveStatusSnapshot()
    /// The latched "Leave:" line changed (critique A4); L11 wires it to `conversation.scheduleContextUpdate()`.
    var onContextLineChanged: (() -> Void)?
    var settings: LeaveSettings {
        didSet { settingsChanged(from: oldValue) }
    }
    /// What the glasses and the phone can show (L12: AppModel's reading of the conversation, the lens, the wear and the
    /// notification permission). Unset, nothing is shown and no alert is allowed.
    var surface: () -> LeaveSurface = { LeaveSurface() }
    /// L12: puts a proactive card on the conversation's lens (AppModel: `conversation.presentLeaveCard`). The Bool: the
    /// floor's 30 s hold ran out, so a busy floor no longer holds it (critique A3). nil: no card ever goes up.
    var presentCard: ((LensLeave, Bool) async -> LeavePresentResult)?
    /// The timetable's occurrences in a span (L11 wires `UpcomingSource.timetableOccurrences`).
    var timetable: ((Date, Date) -> [ScheduleOccurrence])?
    var notifier: LeaveNotifying?
    var zone: () -> TimeZone = { TimeZone.current }
    /// The lens's own rule (LensController.uses24HourClock).
    var uses24h: () -> Bool = { !(DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current) ?? "").contains("a") }
    /// L14: re-decides the resting frame after the leave variant was offered or ended (AppModel: `refreshIdleStart(reason:)`).
    /// Its reasons all start with "leave", so they never start the display (Glasses/Logic/RestingVariants.swift).
    var refreshResting: ((String) -> Void)?

    /// Design §6.1: each request, and a whole tick's fetching.
    let requestTimeout = LeaveTiming.requestTimeout
    let tickBudget = LeaveTiming.roundsBudget
    /// The motion coprocessor's history query (local; not a network request).
    static let motionTimeout: Double = 1

    private let calendar: LeaveCalendarReading?
    private let location: LeaveLocating
    private let routing: LeaveRouting
    private let tfl: LeaveTfLFetching?
    private let places: LeavePlaceCache
    private let clock: LeaveClock
    private let log: ProbeLog
    private let defaults: UserDefaults

    // State, in memory only (the ledger is the one thing kept, by hashed trip key, in UserDefaults).
    private var running = false
    private var lastCalendar: [LeaveCalendarEvent] = []
    private var calendarAccess: CalendarAccess = .undetermined
    /// The last calendar read was made with the phone unlocked (L12: only then can it settle an earlier run's alerts).
    private var lastReadUnlocked = false
    private var fix: LeaveFix?
    private var origin: LeaveOrigin?
    private var placeLookups: [String: LeavePlaceLookup] = [:]
    private var placeQueries: [String: String] = [:]
    private var routes: [String: LeaveRoutes] = [:]
    private var statuses: [LineStatus] = []
    private var tflMaxAge: Double?
    /// Design §6.6: no TfL call before this, after a 429 or 420 (60 s); MapKit transit stands in meanwhile.
    private var tflBackoffUntil: Date?
    private var ledger: LeaveLedger
    private var pendingNotices: [LeaveNotice] = []
    private var latch = LeaveContextLatch()
    /// The last tick's answer and when it ran.
    private(set) var lastOutput: LeaveEngine.Output?
    private(set) var evaluatedAt: Date?
    /// Critique B11: the card he asked for, kept for its one in-place update.
    private var asked: LeaveAskedCard?
    private var gate = LeaveConversationGate()
    private var lastVoice: VoiceState?
    private var lastWearerActivity: Date?
    private var askedAlways = false
    private var tickTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var pokeTask: Task<Void, Never>?
    private var pokeTrigger: LeaveTrigger?
    private var gateTask: Task<Void, Never>?
    /// The running tick left a request unstarted because a call started connecting (critique G).
    private var cutShort = false
    /// L11 review: Forget everything and Reset today's budget bump it, and a tick takes it as it begins. A tick that one of
    /// them lands in while it waits writes back nothing it read before (runTick).
    private var wipeGeneration = 0
    private var loggedTrips: [String: JSONValue]?
    private var loggedPlan: String?
    /// L12: the proactive cards on the lens (card id, trip key, kind), newest last, for `cardCleared`. Memory only.
    private var presented: [(cardId: String, tripKey: String, kind: LeaveCardKind)] = []
    /// L12: Done on a card, not yet seen by a tick that finished: a tick that began before it would write its older ledger
    /// back, so each finish applies these again (`LeaveLedger.dismissed` is idempotent) and then forgets them.
    private var dismissals: [(tripKey: String, kind: LeaveCardKind)] = []
    /// L12: the `leave.` alerts Notification Center held at start (an earlier run's), until a trusted read settles them.
    private var launchAlerts: Set<String>?
    private var loggedCard: String?
    /// L14: the card offered to the resting frame, the records of what it did that no finished tick has seen yet (each
    /// finish applies them again, as `dismissals`), and the timer that ends it 60 s after its send. Memory only.
    private var resting: LeaveRestingSlot?
    private var restingRecords: [LeaveRestingRecord] = []
    private var restingTimer: Task<Void, Never>?

    init(calendar: LeaveCalendarReading?, location: LeaveLocating, routing: LeaveRouting, tfl: LeaveTfLFetching? = nil,
         places: LeavePlaceCache = LeavePlaceCache(), clock: LeaveClock = LeaveSystemClock(), log: ProbeLog = .shared,
         defaults: UserDefaults = .standard, settings: LeaveSettings = LeaveSettings(ExperienceSettings())) {
        self.calendar = calendar
        self.location = location
        self.routing = routing
        self.tfl = tfl
        self.places = places
        self.clock = clock
        self.log = log
        self.defaults = defaults
        self.settings = settings
        ledger = LeaveLedger.load(from: defaults)
    }

    // MARK: Lifecycle and triggers (design §6.2)

    func start() {
        guard !running else { return }
        running = true
        calendar?.onChange = { [weak self] in self?.poke(.calendarChanged) }
        location.onAuthorizationChange = { [weak self] in
            self?.logState()
            self?.publishStatus()
            self?.poke(.settingsChanged)
        }
        logState()
        // L12: what an earlier run left pending, settled at the first tick whose read can be trusted (finish).
        if let notifier {
            Task { @MainActor [weak self] in
                let ids = await notifier.pendingLeaveIds()
                guard let self, !ids.isEmpty else { return }
                self.launchAlerts = (self.launchAlerts ?? []).union(ids)
            }
        }
        poke(.launch)
    }

    func stop() {
        running = false
        for task in [timerTask, pokeTask, gateTask, restingTimer] { task?.cancel() }
        timerTask = nil
        pokeTask = nil
        pokeTrigger = nil
        gateTask = nil
        restingTimer = nil
    }

    /// A trigger: one tick a second after the first poke, whatever comes in between (1 s debounce).
    func poke(_ trigger: LeaveTrigger) {
        guard running else { return }
        pokeTrigger = trigger
        guard pokeTask == nil else { return }
        pokeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.clock.sleep(LeaveTiming.pokeDebounce)
            guard !Task.isCancelled else { return }
            self.pokeTask = nil
            guard let trigger = self.pokeTrigger else { return }
            self.pokeTrigger = nil
            await self.tick(trigger)
        }
    }

    /// The app came to the front: the location asks (When In Use, then Always; Time to leave on), the notification
    /// permission read again and asked once a launch (L12, the notifier: Time to leave on, never asked), then a tick.
    func appBecameActive() {
        if let ask = LeaveShell.locationAsk(active: settings.active, auth: location.authorization, askedAlways: askedAlways) {
            switch ask {
            case .whenInUse: location.requestWhenInUse()
            case .always:
                askedAlways = true
                location.requestAlways()
            }
            log.log("leave_state", data: ["ask": .string(ask.rawValue)])
        }
        notifier?.appBecameActive(leaveNowOn: settings.active)
        poke(.foreground)
    }

    /// AppModel.voiceStateChanged (L11): the conversation gate (critique G), and a tick when the floor frees up and the
    /// plan is more than 5 min old. L12 (design §6.2): a card held for the floor is checked again once the floor frees
    /// (debounced 1 s, so the result floor's 600 ms grace after his words has passed).
    func voiceChanged(_ voice: VoiceState, wasCold: Bool) {
        let now = clock.now
        let previous = lastVoice
        lastVoice = voice
        // L14 (B8): a conversation takes the display over; the resting card is never shown again after it.
        if wasCold, resting != nil {
            switch voice {
            case .off, .ended: break
            default: endResting(cleared: "conversation", refresh: nil)
            }
        }
        var action = gate.voiceChanged(voice, wasCold: wasCold, now: now, planAge: planAge(at: now))
        let freed = previous.map { !ConversationFloor.isFree($0) } == true && ConversationFloor.isFree(voice)
        if action == .none, freed, !gate.blocks(at: now), planStale(at: now) {
            action = .tick(.floorFreed)
        }
        perform(action)
        if freed, case .hold(_, let until, .floor)? = lastOutput?.push, until > now { poke(.floorFreed) }
    }

    /// He spoke, pinched or donned (critique A1's engaged rule); a tick when the plan is more than 5 min old.
    func noteWearerActivity() {
        let now = clock.now
        lastWearerActivity = now
        if planStale(at: now) { poke(.wearerTurn) }
    }

    // MARK: Settings › Time to leave and Developer › Leave-now (L11)

    /// The Always ask was made in this launch, here or from appBecameActive: Settings then offers iOS Settings instead (iOS
    /// shows the upgrade once).
    var alwaysAsked: Bool { askedAlways }

    /// Settings' "Allow location": While using, never asked yet. AppModel.leaveAsk lets it through only with the app in
    /// front (design §6.10). Nothing while Time to leave is off.
    func askWhileUsing() {
        guard settings.active, location.authorization == .notDetermined else { return }
        location.requestWhenInUse()
        logAsk(LeaveLocationAsk.whenInUse.rawValue)
    }

    /// Settings' "Allow always": the upgrade from While using, once a launch, as appBecameActive's.
    func askAlways() {
        guard settings.active, location.authorization == .whenInUse, !askedAlways else { return }
        askedAlways = true
        location.requestAlways()
        logAsk(LeaveLocationAsk.always.rawValue)
    }

    /// Critique G: with precise location off, one temporary full-accuracy request before Settings offers iOS Settings.
    func askPreciseOnce() {
        guard settings.active, location.authorization.allowed, !location.precise else { return }
        location.requestTemporaryPrecise()
        logAsk("precise_once")
    }

    /// Forget everything (`vault.onWipe`, wired in AppModel+Leave): the saved places, the plan and both ledgers go, an
    /// alert still pending (its words hold the title) is cancelled, whichever run scheduled it, and the delivered ones leave
    /// Notification Center. His calendar is not Aster's memory, so the next tick plans again from it (the timetable went
    /// with the vault). The model hears that the line is gone. A tick still waiting on a request writes back nothing it
    /// read before the wipe (L11 review, runTick).
    func forgetEverything() {
        wipeGeneration += 1
        let hadLine = latch.snapshot != nil
        // L14: the resting card holds the title too: the plain frame comes back.
        endResting(cleared: "forget", refresh: "leave_forget")
        clearPlaces()
        // L12: an earlier run's alerts too (their words hold titles as well).
        let alerts = Set(pendingNotices.map(\.id)).union(launchAlerts ?? [])
        if let notifier, !alerts.isEmpty { notifier.apply(LeaveNoticeChanges(remove: alerts.sorted())) }
        // Landing fix (26 Oct): and the ones already delivered, whichever run delivered them.
        notifier?.removeDeliveredLeave()
        // Landing nit (the final check): and the pending ones this run does not know, read from the system. An earlier
        // run's alert kept for a trip whose plan had not come back yet (`LeaveNotices.stale`) is in neither list above.
        cancelPendingLeaveNothingWants()
        pendingNotices = []
        launchAlerts = nil
        presented = []
        dismissals = []
        routes = [:]
        statuses = []
        tflMaxAge = nil
        fix = nil
        origin = nil
        lastCalendar = []
        lastOutput = nil
        evaluatedAt = nil
        asked = nil
        latch = LeaveContextLatch()
        loggedTrips = nil
        loggedPlan = nil
        clearLedgers()
        publishStatus()
        log.log("leave_state", data: ["op": "forget_everything"])
        if hadLine { onContextLineChanged?() }
    }

    /// Forget everything's sweep (landing nit, the final check): the `leave.` alerts the system holds pending are read, and
    /// each one nothing wants by the time the read lands is cancelled. What is wanted is read then, not at the wipe: a check
    /// that ran meanwhile may have planned his calendar's next event again under the same id, and its alert stays.
    private func cancelPendingLeaveNothingWants() {
        guard let notifier else { return }
        Task { @MainActor [weak self] in
            let ids = await notifier.pendingLeaveIds()
            guard let self else { return }
            let wanted = Set(self.pendingNotices.map(\.id))
            let unwanted = ids.filter { !wanted.contains($0) }.sorted()
            if !unwanted.isEmpty { notifier.apply(LeaveNoticeChanges(remove: unwanted)) }
        }
    }

    /// Developer › Leave-now › Reset today's budget: what went out for each event (the leave ledger) and the shared daily
    /// count of unprompted cards start again. A tick still waiting on a request writes back no ledger it read before the
    /// reset (L11 review, runTick).
    func resetBudget() {
        wipeGeneration += 1
        clearLedgers()
        log.log("leave_state", data: ["op": "reset_budget"])
    }

    private func clearLedgers() {
        restingRecords = []
        ledger = LeaveLedger(zone: zone())
        defaults.removeObject(forKey: LeaveLedger.defaultsKey)
        defaults.removeObject(forKey: ProactiveLedger.defaultsKey)
    }

    private func logAsk(_ ask: String) {
        log.log("leave_state", data: ["ask": .string(ask), "source": "settings"])
    }

    /// Clear saved places (Settings, L11): the file goes and every place is looked up again.
    func clearPlaces() {
        places.clear()
        placeLookups = [:]
        placeQueries = [:]
    }

    /// A tick now (`voiceAsk`: only when the plan is more than 3 min old, bounded at 3.5 s, critique B11). For an ask,
    /// returns the asked card when the refresh moved it in place (its one update).
    @discardableResult
    func refreshNow(trigger: LeaveTrigger) async -> LeaveAskedCard? {
        guard trigger == .voiceAsk else {
            await tick(trigger)
            return nil
        }
        guard LeaveVoice.refreshNeeded(evaluatedAt: evaluatedAt, now: clock.now) else { return nil }
        let done = await LeaveBound.run(LeaveTiming.voiceRefreshBound, clock: clock) { [weak self] () async -> Bool? in
            guard let self else { return nil }
            await self.tick(.voiceAsk)
            return true
        }
        guard done == true, var card = asked, card.refreshed(lastOutput?.plan, at: clock.now) else { return nil }
        asked = card
        return card
    }

    // MARK: The voice side (design §4.1-§4.3)

    /// The latched "Leave:" line for the context block (critique A4); with `includeTitle` false (Memory off or off the
    /// record) it names no title and no place. nil: off, nothing ahead, or the trip has gone since the last tick.
    func contextLine(includeTitle: Bool, now: Date) -> LeaveContextLine? {
        guard settings.active, let snapshot = latch.snapshot,
              now < snapshot.trip.start.addingTimeInterval(LeaveTiming.goneAfterStart) else { return nil }
        return snapshot.line(includeTitle: includeTitle)
    }

    /// Critique B11: the card he asked for at `now`, from the latched line (what the model was given), kept for one
    /// in-place update by `refreshNow(trigger: .voiceAsk)`. nil: off, nothing latched, or the trip has gone.
    func askedCard(now: Date) -> LeaveAskedCard? {
        asked = latchedCard(now: now)
        return asked
    }

    /// L9 follow-up (the conversation's phone-intent chain): the card `askedCard` would hand out at `now`, read only. Nothing
    /// is kept, so the claim query may read the trip ahead at any moment without moving which card the in-place update
    /// changes. nil: off, nothing latched, or the trip has gone.
    func latchedCard(now: Date) -> LeaveAskedCard? {
        guard settings.active, let snapshot = latch.snapshot,
              now < snapshot.trip.start.addingTimeInterval(LeaveTiming.goneAfterStart) else { return nil }
        return LeaveAskedCard(latched: snapshot, at: now)
    }

    /// The phone's answer to the model's quick_search (design §4.3, critique B12): a fresh plan, a travel query from where
    /// he is, and this turn's leave question or a query that names the trip. No origin, title or place in the output.
    func searchAnswer(query: String, turnMatched: Bool, cardSent: Bool) -> LeaveSearchAnswer {
        let now = clock.now
        let plan = settings.active ? lastOutput?.plan : nil
        let decision = LeaveVoice.shortcut(query: query, plan: plan, evaluatedAt: evaluatedAt, fix: keptFix(at: now), now: now,
                                           turnMatched: turnMatched, enabled: settings.active && settings.searchShortcut)
        guard decision == .answer, let plan else { return LeaveSearchAnswer(output: nil, why: decision.why) }
        return LeaveSearchAnswer(output: LeaveVoice.searchOutput(plan, now: now, zone: zone(), uses24h: uses24h(), cardSent: cardSent),
                                 why: decision.why)
    }

    // MARK: Ticks

    /// One tick at a time; none at all while the conversation gate is down (critique G): it runs when the gate lifts. The
    /// gate is checked after waiting for a running tick, so a queued tick never starts while a call connects.
    private func tick(_ trigger: LeaveTrigger) async {
        while let current = tickTask {
            await current.value
            if tickTask == current { tickTask = nil }
        }
        let now = clock.now
        if gate.blocks(at: now) {
            let action = gate.hold(trigger, now: now)
            if gateTask == nil { perform(action) }
            return
        }
        let task = Task { @MainActor in await self.runTick(trigger) }
        tickTask = task
        await task.value
        if tickTask == task { tickTask = nil }
    }

    private func runTick(_ trigger: LeaveTrigger) async {
        let started = clock.now
        let deadline = started.addingTimeInterval(tickBudget)
        let generation = wipeGeneration
        cutShort = false
        var inputs = LeaveEngine.Inputs(now: started, settings: settings, zone: zone(), uses24h: uses24h(),
                                        location: LeaveShell.locationAccess(auth: location.authorization, precise: location.precise),
                                        ledger: ledger, proactive: ProactiveLedger.load(from: defaults, zone: zone()))
        if settings.active {
            inputs.read = readTrips(now: started, trigger: trigger)
            // The motion history is local (the coprocessor): a second at most, so it never eats the fetch budget.
            inputs.motion = await LeaveBound.run(Self.motionTimeout, clock: clock) { [weak self] () async -> [LeaveActivity]? in
                await self?.location.recentMotion(now: started)
            } ?? []
        }
        inputs.fix = keptFix(at: started)
        inputs.origin = origin
        inputs.places = placeLookups
        inputs.routes = routes
        inputs.statuses = statuses
        inputs.surface = surfaceNow(started)
        inputs.notices = pendingNotices
        inputs.tflBackingOff = tfl == nil || tflBackingOff(at: started)
        inputs.tflMaxAge = tflMaxAge

        var out = LeaveEngine.step(inputs)
        var fixFailed = false
        var rounds = 0
        // A call that starts connecting mid-tick stops the fetching: the tick ends with what it has (critique G) and is held
        // to run again (below). A wipe stops it too (below).
        while !out.needs.isEmpty, clock.now < deadline, !gate.blocks(at: clock.now), !wiped(since: generation) {
            await fetch(out.needs, trip: out.trip, inputs: &inputs, deadline: deadline, fixFailed: &fixFailed, generation: generation)
            inputs.attempted.formUnion(out.needs.map(\.kind))
            inputs.round += 1
            rounds += 1
            inputs.ledger = out.ledger
            inputs.origin = out.origin
            inputs.now = clock.now
            out = LeaveEngine.step(inputs)
        }
        // L11 review: Forget everything or Reset today's budget landed while this tick waited (on the motion or a request).
        // Nothing it read before is written back: its place, routes, ledger, plan and line would undo the wipe. It runs
        // again from what is left (debounced 1 s), so the next check is still scheduled.
        if wiped(since: generation) {
            log.log("leave_state", data: ["op": "tick_dropped", "trigger": .string(trigger.rawValue)])
            poke(trigger)
            return
        }
        if !out.needs.isEmpty {
            // Cut short (the tick's 8 s, or a call connecting): one more step with no rounds left asks for nothing, so the
            // decision this tick acts on is a final one, and the engine notes it (it notes only a step that needs nothing).
            if gate.blocks(at: clock.now) { cutShort = true }
            inputs.round = LeaveTiming.maxRounds
            inputs.ledger = out.ledger
            inputs.origin = out.origin
            inputs.now = clock.now
            out = LeaveEngine.step(inputs)
        }
        // L12: a lens card, then the step after it. A wipe that lands during the send writes nothing back either.
        guard let acted = await act(out, inputs: &inputs, generation: generation) else {
            log.log("leave_state", data: ["op": "tick_dropped", "trigger": .string(trigger.rawValue)])
            poke(trigger)
            return
        }
        finish(acted, inputs: inputs, trigger: trigger, rounds: rounds)
        // What the call stopped is held like any tick that comes due meanwhile: it runs once the gate lifts (3 s after the
        // connection or the first audio), not at the next check minutes later.
        if cutShort {
            let action = gate.hold(trigger, now: clock.now)
            if gateTask == nil { perform(action) }
        }
    }

    /// The trips, with a locked phone's empty read standing in for the last real one (LeaveTrips). Per-trip state for
    /// trips no longer read goes, and a trip whose place changed is looked up again.
    private func readTrips(now: Date, trigger: LeaveTrigger) -> LeaveTripsRead {
        let read = calendar?.read(now: now) ?? LeaveCalendarRead(events: [], access: .undetermined, protectedData: true)
        calendarAccess = read.access
        lastReadUnlocked = read.protectedData
        let timetable = self.timetable?(now.addingTimeInterval(-LeaveTiming.calendarReadBefore),
                                        now.addingTimeInterval(LeaveTiming.calendarReadAfter)) ?? []
        let trips = LeaveTrips.trips(calendar: read.events, timetable: timetable, previousCalendar: lastCalendar,
                                     protectedDataAvailable: read.protectedData, excludedCalendarIds: settings.excludedCalendarIds,
                                     now: now, zone: zone())
        if !trips.lockedEmpty { lastCalendar = read.events }
        let keep = Set(trips.located.map(\.key))
        placeLookups = placeLookups.filter { keep.contains($0.key) }
        placeQueries = placeQueries.filter { keep.contains($0.key) }
        routes = routes.filter { keep.contains($0.key) }
        for trip in trips.located {
            let query = LeaveTrips.placeQuery(trip, campus: settings.campus)?.search
            if let known = placeQueries[trip.key], known != query {
                placeLookups[trip.key] = nil
                routes[trip.key] = nil
            }
            placeQueries[trip.key] = query
        }
        var data = trips.logData
        if data != loggedTrips || trigger != .timer {
            loggedTrips = data
            data["trigger"] = .string(trigger.rawValue)
            log.log("leave_trips", data: data)
        }
        return trips
    }

    /// L11 review: Forget everything or Reset today's budget landed since the tick that took `generation` began.
    private func wiped(since generation: Int) -> Bool { generation != wipeGeneration }

    /// The last fix, dropped once it is older than 30 min (design §6.11: his location in memory only, 30 min at most).
    private func keptFix(at now: Date) -> LeaveFix? {
        fix = LeaveShell.keptFix(fix, now: now)
        return fix
    }

    private func surfaceNow(_ now: Date) -> LeaveSurface {
        var s = surface()
        if s.lastActivityAge == nil, let at = lastWearerActivity { s.lastActivityAge = max(0, now.timeIntervalSince(at)) }
        return s
    }

    // MARK: Fetching (design §6.1 step 3)

    /// What one fetch brought back.
    private enum Answer: Sendable {
        case none
        case place(LeavePlaceLookup?)
        case walk(LeaveRoute)
        case mapkitTransit(LeaveRoute)
        case tfl(LeaveJourneys, [LineStatus], Double?)
        /// TfL failed: its code ("http_429"), "timeout" when the 6 s bound ran out first, or nil when TfL could not be asked.
        case tflFailed(String?)
        case statuses([LineStatus])
    }

    /// What every fetch of one round starts from.
    private struct Round: Sendable {
        var trip: LeaveTrip
        var place: LeavePlace?
        var fix: LeaveFix?
        /// The fix request failed this tick: a route that exists is not asked again from a stale position (critique B7).
        var fixFailed: Bool
        var routes: LeaveRoutes
        var arriveBy: Date
        var deadline: Date
        /// The wipe generation the tick began with (L11 review).
        var generation: Int
    }

    private func fetch(_ needs: [LeaveNeed], trip: LeaveTrip?, inputs: inout LeaveEngine.Inputs, deadline: Date,
                       fixFailed: inout Bool, generation: Int) async {
        var rest = needs
        if let i = rest.firstIndex(of: .fix) {
            rest.remove(at: i)
            let asked = clock.now
            let got = await LeaveBound.run(limit(deadline), clock: clock) { [weak self] () async -> LeaveFix? in
                await self?.location.requestFix()
            }
            logFix(got, asked: asked)
            // L11 review: a wipe landed meanwhile: the fix is not kept and nothing more is asked (the tick runs again).
            guard !wiped(since: generation) else { return }
            if let got {
                fix = got
                inputs.fix = got
            } else {
                fixFailed = true
            }
        }
        guard let trip, !rest.isEmpty, clock.now < deadline else { return }
        // A call that started connecting while the fix was in flight: nothing more starts (critique G). The place, which
        // shares the fix's round, waits for the tick to run again.
        guard !gate.blocks(at: clock.now) else {
            cutShort = true
            return
        }
        let place = trip.geo.map { LeavePlace(coordinate: $0, name: trip.placeTitle ?? trip.placeText, source: .geo) }
            ?? inputs.places[trip.key]?.place
        let round = Round(trip: trip, place: place, fix: inputs.fix, fixFailed: fixFailed, routes: inputs.routes[trip.key] ?? LeaveRoutes(),
                          arriveBy: trip.start.addingTimeInterval(-Double(settings.earlyMinutes) * 60), deadline: deadline,
                          generation: generation)
        // In parallel; each is bounded, so all are back by the tick's deadline.
        let tasks = rest.map { need in Task { @MainActor in await self.fetchOne(need, round) } }
        var answers: [Answer] = []
        for task in tasks { answers.append(await task.value) }
        // L11 review: a wipe landed meanwhile: nothing that came back is written (the tick runs again).
        guard !wiped(since: generation) else { return }
        for answer in answers {
            switch answer {
            case .none:
                break
            case .place(let lookup):
                if let lookup { placeLookups[trip.key] = lookup }
            case .walk(let route):
                routes[trip.key, default: LeaveRoutes()].walk = route
            case .mapkitTransit(let route):
                routes[trip.key, default: LeaveRoutes()].mapkitTransit = route
            case .tfl(let journeys, let lineStatuses, let maxAge):
                routes[trip.key, default: LeaveRoutes()].tfl = journeys
                merge(lineStatuses)
                tflMaxAge = maxAge
            case .tflFailed(let code):
                // Design §6.6: MapKit transit stands in at once (this tick's next round), and TfL's older journeys for this
                // trip are not used any more (no TfL status row). A 429 or 420 also keeps TfL quiet for 60 s.
                inputs.tflBackingOff = true
                routes[trip.key]?.tfl = nil
                if let pause = code.flatMap(TfLWire.backoff) { tflBackoffUntil = clock.now.addingTimeInterval(pause) }
            case .statuses(let lineStatuses):
                merge(lineStatuses)
            }
        }
        inputs.places = placeLookups
        inputs.routes = routes
        inputs.statuses = statuses
        inputs.tflMaxAge = tflMaxAge
    }

    private func fetchOne(_ need: LeaveNeed, _ r: Round) async -> Answer {
        switch need {
        case .fix, .arrivals:
            // The fix ran first; arrivals wait for the platform row (P1b, flagLeavePlatform).
            return .none
        case .place(let query):
            return .place(await lookUpPlace(query, trip: r.trip, fix: r.fix, deadline: r.deadline, generation: r.generation))
        case .walk:
            guard let from = r.fix?.coordinate, let to = r.place?.coordinate, !(r.fixFailed && r.routes.walk != nil) else { return .none }
            let asked = clock.now
            let got = await LeaveBound.run(limit(r.deadline), clock: clock) { [weak self] () async -> LeaveFetch<LeaveETA>? in
                await self?.routing.walk(from: from, to: to)
            }
            logETA("mapkit_walk", got, asked: asked)
            guard let eta = got?.value else { return .none }
            return .walk(LeaveRoute(kind: .walk, travelSeconds: eta.travelSeconds, distance: eta.distance, provider: .mapkitWalk,
                                    checkedAt: clock.now))
        case .mapkitTransit:
            guard let from = r.fix?.coordinate, let to = r.place?.coordinate,
                  !(r.fixFailed && r.routes.mapkitTransit != nil) else { return .none }
            let asked = clock.now
            let arriveBy = r.arriveBy
            let got = await LeaveBound.run(limit(r.deadline), clock: clock) { [weak self] () async -> LeaveFetch<LeaveETA>? in
                await self?.routing.transit(from: from, to: to, arriveBy: arriveBy)
            }
            logETA("mapkit_transit", got, asked: asked)
            guard let eta = got?.value else { return .none }
            return .mapkitTransit(LeaveRoute(kind: .transit, travelSeconds: eta.travelSeconds, departAt: eta.departAt,
                                             arriveAt: eta.arriveAt, distance: eta.distance, provider: .mapkitTransit,
                                             checkedAt: clock.now))
        case .tfl:
            guard tfl != nil, let from = r.fix?.coordinate, let to = r.place?.coordinate else { return .tflFailed(nil) }
            if r.fixFailed && r.routes.tfl != nil { return .none }
            // Design §6.5: only with TfL on and both ends in the London box (the engine asks only then; this holds it here too).
            guard LeavePlanner.tflApplies(from: from, to: to, settings: settings) else { return .tflFailed(nil) }
            // TfL gets the origin rounded to about 100 m (design D2, §6.11), and nothing else of his.
            let origin = from.rounded(LeaveTiming.originDecimals)
            let arriveBy = r.arriveBy
            let asked = clock.now
            let got = await LeaveBound.run(limit(r.deadline), clock: clock) { [weak self] () async -> LeaveFetch<LeaveTfLJourneys>? in
                await self?.tfl?.journeys(from: origin, to: to, arriveBy: arriveBy)
            }
            logTfL(got, asked: asked)
            guard let answer = got?.value else { return .tflFailed(got?.failureCode ?? "timeout") }
            // The statuses came with the journeys (`lines[].lineStatuses`): they are as old as the journeys, whatever time the
            // client put on them, so they never count as a newer status (LeaveEngine.journeyOutdatedByStatus).
            let checked = clock.now
            let statuses = answer.statuses.map { status -> LineStatus in
                var s = status
                s.checkedAt = checked
                return s
            }
            return .tfl(LeaveJourneys(journeys: answer.journeys, checkedAt: checked), statuses, answer.maxAge)
        case .status(let lineIds):
            // Landing nit (26 Oct): held here too, as the journey above is: a tick that began with TfL on asks TfL nothing
            // once it is switched off (or either end has left the London box).
            guard tfl != nil, !lineIds.isEmpty, let to = r.place?.coordinate,
                  LeavePlanner.tflApplies(from: r.fix?.coordinate, to: to, settings: settings) else { return .none }
            let got = await LeaveBound.run(limit(r.deadline), clock: clock) { [weak self] () async -> LeaveFetch<[LineStatus]>? in
                await self?.tfl?.statuses(lineIds: lineIds)
            }
            return got?.value.map { .statuses($0) } ?? .none
        }
    }

    /// Design §6.4 with critique B5: the cache (30 days); then MKLocalSearch around the fix (else the campus, else central
    /// London), then CLGeocoder, each result held to the token overlap and 10 km of the fix or the campus; a timetable room
    /// falls back to the campus. nil: nothing to judge by yet (no fix and no campus point), a request failed, or a call
    /// started connecting before the next request (critique G: none starts then), so nothing is recorded and the next tick
    /// asks again. Nor after a wipe (L11 review: nothing is saved and nothing more is asked).
    private func lookUpPlace(_ query: LeavePlaceQuery, trip: LeaveTrip, fix: LeaveFix?, deadline: Date,
                             generation: Int) async -> LeavePlaceLookup? {
        let asked = clock.now
        let campusPoint = settings.campus.flatMap { places.place(for: $0, now: asked)?.coordinate }
        let first = await resolve(query, fix: fix, campus: campusPoint, deadline: deadline, generation: generation)
        var outcome = first
        if case .missing = first, trip.source == .timetable, !query.campus, let campus = settings.campus {
            let campusQuery = LeavePlaceQuery(search: campus, match: campus, campus: true)
            outcome = await resolve(campusQuery, fix: fix, campus: campusPoint, deadline: deadline, generation: generation,
                                    source: .campus)
        }
        let lookup: LeavePlaceLookup?
        var source = "none"
        switch outcome {
        case .found(let place, let how):
            lookup = .found(place)
            source = how
        case .missing:
            lookup = .notFound
        case .unjudged:
            lookup = nil
            source = "no_anchor"
        case .failed:
            lookup = nil
            source = "failed"
        case .gated:
            lookup = nil
            source = "gated"
            cutShort = true
        case .dropped:
            lookup = nil
            source = "dropped"
        }
        log.log("leave_place", data: ["source": .string(source), "ok": .bool(lookup?.place != nil),
                                       "ms": .int(Int(clock.now.timeIntervalSince(asked) * 1000))])
        return lookup
    }

    private enum Resolution {
        case found(LeavePlace, String)
        case missing
        case unjudged
        case failed
        /// A call is connecting: the next request did not start (critique G).
        case gated
        /// L11 review: Forget everything or Reset today's budget landed while a request was out: nothing is saved and the
        /// next request does not start.
        case dropped
    }

    private func resolve(_ query: LeavePlaceQuery, fix: LeaveFix?, campus: LeaveCoordinate?, deadline: Date, generation: Int,
                         source: LeavePlace.Source? = nil) async -> Resolution {
        if let cached = places.place(for: query.search, now: clock.now) {
            return .found(LeavePlace(coordinate: cached.coordinate, name: cached.name, source: .cache), "cache")
        }
        let anchors = [fix?.coordinate, campus].compactMap { $0 }
        guard !anchors.isEmpty else { return .unjudged }
        // Critique G: no request starts while a call connects (this covers the campus fallback's search too).
        guard !gate.blocks(at: clock.now) else { return .gated }
        let center = LeaveShell.searchCenter(fix: fix?.coordinate, campus: campus)
        var failed = false
        let text = query.search
        let searched = await LeaveBound.run(limit(deadline), clock: clock) { [weak self] () async -> LeaveFetch<[LeavePlaceCandidate]>? in
            await self?.routing.search(text, near: center, spanDegrees: LeaveShell.searchSpanDegrees)
        }
        if wiped(since: generation) { return .dropped }
        if let candidates = searched?.value {
            if let place = LeaveShell.pick(candidates, query: query, center: center, anchors: anchors, source: source ?? .search) {
                places.save(place, for: query.search, now: clock.now)
                return .found(place, source?.rawValue ?? "search")
            }
        } else {
            failed = true
        }
        guard !gate.blocks(at: clock.now) else { return .gated }
        let geocoded = await LeaveBound.run(limit(deadline), clock: clock) { [weak self] () async -> LeaveFetch<[LeavePlaceCandidate]>? in
            await self?.routing.geocode(text)
        }
        if wiped(since: generation) { return .dropped }
        if let candidates = geocoded?.value {
            if let place = LeaveShell.pick(candidates, query: query, center: center, anchors: anchors, source: source ?? .geocode) {
                places.save(place, for: query.search, now: clock.now)
                return .found(place, source?.rawValue ?? "geocode")
            }
        } else {
            failed = true
        }
        return failed ? .failed : .missing
    }

    /// Line statuses at their own checked times, by line: a newer answer replaces the older one.
    private func merge(_ fresh: [LineStatus]) {
        guard !fresh.isEmpty else { return }
        let ids = Set(fresh.map(\.lineId))
        statuses = statuses.filter { !ids.contains($0.lineId) } + fresh
    }

    /// A request's limit: 6 s, or what is left of the tick's 8 s.
    private func limit(_ deadline: Date) -> Double {
        min(requestTimeout, deadline.timeIntervalSince(clock.now))
    }

    /// Design §6.6: TfL is backing off at `now` (60 s after a 429 or 420).
    private func tflBackingOff(at now: Date) -> Bool {
        guard let until = tflBackoffUntil else { return false }
        if now < until { return true }
        tflBackoffUntil = nil
        return false
    }

    // MARK: Acting

    /// L12 (design §6.1 step 5, §6.9 with critique A1-A3 and B13): what the tick's decision does on the lens. A `.lens`
    /// decision is made again with the surface as it is now (the tick's own was read before its fetches); then, in the
    /// same main-actor turn, `presentCard` (the conversation, then the lens) checks everything once more and the card goes
    /// up, silently. The ledger records what the send did (`LeaveLedger.record`: counted, and seen when he was clearly
    /// engaged; a lens he dismissed declines the stage) and the shared ProactiveLedger counts a card that went up. One more
    /// step then gives the alerts to apply; it has no rounds left, so it asks for nothing whatever the clock did. Only its
    /// notices are applied, never the decision's: an alert is never posted for a card that just claimed it. A delivered
    /// alert is taken out of Notification Center only with the card that went up (the re-send on don). One card at most
    /// a tick. Every other decision (a hold, the phone, none) is returned as it is. nil: Forget everything or Reset today's
    /// budget landed during the send, so nothing is written back.
    private func act(_ decided: LeaveEngine.Output, inputs: inout LeaveEngine.Inputs, generation: Int) async -> LeaveEngine.Output? {
        if case .resting = decided.push, decided.plan != nil { return offerResting(decided, inputs: &inputs) }
        guard case .lens = decided.push, decided.plan != nil, let present = presentCard else {
            logCard(decided, now: inputs.now)
            followResting(decided, inputs: inputs)
            return decided
        }
        let surface = surfaceNow(clock.now)
        inputs.surface = surface
        inputs.round = LeaveTiming.maxRounds
        inputs.ledger = decided.ledger
        inputs.origin = decided.origin
        inputs.now = clock.now
        let out = LeaveEngine.step(inputs)
        guard case .lens(let kind) = out.push, let plan = out.plan, let lensKind = LensLeave.Kind(rawValue: kind.rawValue) else {
            logCard(out, now: inputs.now)
            followResting(out, inputs: inputs)
            return out
        }
        let card = LeaveCardBuilder.card(lensKind, plan: plan, now: inputs.now, zone: inputs.zone, uses24h: inputs.uses24h,
                                         movedFrom: out.ledger.trip(plan.trip.key).headsUpLeaveAt)
        let engaged = LeavePushPolicy.cancelsAlert(surface, settings: inputs.settings)
        // The card's own floor wait ran out when the floor is still busy now (critique A3: then the lens, silently).
        let result = await present(card, surface.floorBusy)
        guard !wiped(since: generation) else { return nil }
        let now = clock.now
        var ledger = out.ledger
        ledger.record(result, kind: kind, plan: plan, at: now, engaged: engaged)
        if case .sent(let id) = result {
            inputs.proactive.record(kind: .leave, at: now)
            inputs.proactive.save(to: defaults)
            presented.append((id, plan.trip.key, kind))
            if presented.count > 8 { presented.removeFirst(presented.count - 8) }
        }
        logCard(out, result: result, engaged: engaged, ledger: ledger, now: now)
        inputs.ledger = ledger
        inputs.surface = surfaceNow(now)
        inputs.now = now
        var after = LeaveEngine.step(inputs)
        // The re-send on don takes its card's delivered alert out of Notification Center, only once that card is on the lens.
        // A step after a send that did not go up may decide the re-send again, but nothing acts on that decision in this
        // tick, so its alert stays where he can see it.
        after.notices.removeDelivered = result.sent ? out.notices.removeDelivered : []
        return after
    }

    /// AppModel's lens-event loop (L12): a card left the lens. For one of this controller's cards, only "done" is him
    /// dismissing it: the stage is seen and declined, so "Leave now" is off for the event and its alert goes (a tick a
    /// second later cancels it). "replaced", "stale", "new_topic", "ttl" and "hide" leave the stage as it was.
    func cardCleared(frameId: String, reason: String) {
        guard let i = presented.firstIndex(where: { $0.cardId == frameId }) else { return }
        let card = presented.remove(at: i)
        let counted = ledger.dismissed(card.kind, trip: card.tripKey, reason: reason)
        log.log("leave_card", data: ["kind": .string(card.kind.rawValue), "path": "conversation", "cleared": .string(reason),
                                     "dismissed": .bool(counted)])
        guard counted else { return }
        dismissals.append((card.tripKey, card.kind))
        ledger.save(to: defaults)
        poke(.cardDone)
    }

    /// `leave_card` (design §9 with critique A1), codes only: a decision as it changes (hold, phone), and every send with
    /// what it did. A `.none` decision is the plan's (`leave_plan`).
    private func logCard(_ out: LeaveEngine.Output, result: LeavePresentResult? = nil, engaged: Bool? = nil,
                         ledger: LeaveLedger? = nil, now: Date) {
        guard let kind = out.push.kind, let plan = out.plan else { return }
        let path: JSONValue = { if case .resting = out.push { return "idle" }; return "conversation" }()
        var data: [String: JSONValue] = ["kind": .string(kind.rawValue), "path": path, "decision": .string(out.push.code)]
        if let why = out.push.why { data["why"] = .string(why) }
        if case .hold(_, let until, _) = out.push { data["held_s"] = .int(max(0, Int(until.timeIntervalSince(now).rounded(.up)))) }
        if let result {
            data["sent"] = .bool(result.sent)
            data["reason"] = result.reason.map { .string($0) } ?? .null
            if let engaged {
                data["engaged"] = .bool(engaged)
                data["alert_kept"] = .bool(!(result.sent && engaged))
            }
            if let ledger {
                data["day_used"] = .int(ledger.lensCount(at: now))
                data["trip_used"] = .int(ledger.trip(plan.trip.key).lensCards)
            }
            loggedCard = nil
            log.log("leave_card", data: data)
            return
        }
        let key = [plan.trip.key, kind.rawValue, out.push.code, out.push.why ?? ""].joined(separator: "|")
        guard key != loggedCard else { return }
        loggedCard = key
        log.log("leave_card", data: data)
    }

    private func finish(_ out: LeaveEngine.Output, inputs: LeaveEngine.Inputs, trigger: LeaveTrigger, rounds: Int) {
        let now = clock.now
        lastOutput = out
        evaluatedAt = now
        origin = out.origin
        // L12: a Done that landed while this tick ran stays (the tick began from the ledger before it).
        var kept = out.ledger
        for d in dismissals { kept.dismissed(d.kind, trip: d.tripKey, reason: LeaveLedger.doneReason) }
        dismissals = []
        // L14: what the resting card did while this tick ran stays too.
        for r in restingRecords { kept.apply(r) }
        restingRecords = []
        if kept != ledger {
            ledger = kept
            ledger.save(to: defaults)
        }
        // The phone alerts (L12's notifier). Without one nothing is scheduled, so nothing is pending.
        if let notifier {
            if !out.notices.isEmpty { notifier.apply(out.notices) }
            pendingNotices = out.notices.pending
            settleLaunchAlerts(out, inputs: inputs, notifier: notifier)
        } else {
            pendingNotices = []
        }
        // Critique A4: the line changes only with the latch; that is when the model hears about it.
        if latch.update(plan: out.plan, unavailable: out.unavailable, trip: out.trip, now: now, zone: inputs.zone,
                        uses24h: inputs.uses24h) {
            onContextLineChanged?()
        }
        publishStatus()
        logPlan(out, trigger: trigger, rounds: rounds, now: now)
        scheduleNext(out.nextCheck)
    }

    /// L12: alerts an earlier run left pending that nothing wants any more are cancelled once a read can be trusted
    /// (`LeaveNotices.stale`): one made with the phone unlocked, while alerts are allowed. A locked phone reads its calendar
    /// as empty, and at a fresh launch no earlier read stands in for it (LeaveTrips' `lockedEmpty` needs one); before the
    /// permission is read the engine wants no alert at all. Either settles nothing: they wait for the next tick.
    private func settleLaunchAlerts(_ out: LeaveEngine.Output, inputs: LeaveEngine.Inputs, notifier: LeaveNotifying) {
        guard let ids = launchAlerts else { return }
        let trusted = lastReadUnlocked && inputs.surface.notificationsAllowed
            && (inputs.read.map { !$0.lockedEmpty } ?? false)
        guard let stale = LeaveNotices.stale(systemIds: ids, pending: out.notices.pending, active: inputs.settings.active,
                                             trusted: trusted, keptTrip: out.plan == nil ? out.trip?.key : nil) else { return }
        launchAlerts = nil
        if !stale.isEmpty { notifier.apply(LeaveNoticeChanges(remove: stale)) }
    }

    private func scheduleNext(_ at: Date) {
        timerTask?.cancel()
        timerTask = nil
        guard running, settings.active else { return }
        let delay = max(1, at.timeIntervalSince(clock.now))
        timerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.clock.sleep(delay)
            guard !Task.isCancelled else { return }
            await self.tick(.timer)
        }
    }

    private func perform(_ action: LeaveConversationGate.Action) {
        guard running else { return }
        switch action {
        case .none:
            return
        case .tick(let trigger):
            gateTask?.cancel()
            gateTask = nil
            Task { @MainActor [weak self] in await self?.tick(trigger) }
        case .tickAt(let at):
            gateTask?.cancel()
            let delay = max(0, at.timeIntervalSince(clock.now))
            gateTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.clock.sleep(delay)
                guard !Task.isCancelled else { return }
                self.gateTask = nil
                // Lifts only for its own connection: never while a newer call connects (critique G).
                self.perform(self.gate.lift(now: self.clock.now))
            }
        }
    }

    private func settingsChanged(from old: LeaveSettings) {
        guard settings != old else { return }
        // L14: Time to leave or the resting cards off: the plain frame comes back at once.
        if !(settings.active && settings.idleCards) { endResting(cleared: "off", refresh: "leave_off") }
        // Landing fix (26 Oct): off is complete and immediate (design §8). The next tick cancels what is pending; the
        // alerts already delivered leave Notification Center now, once, as it goes off.
        if old.active, !settings.active { notifier?.removeDeliveredLeave() }
        logState()
        publishStatus()
        poke(.settingsChanged)
    }

    private func planAge(at now: Date) -> Double? {
        evaluatedAt.map { now.timeIntervalSince($0) }
    }

    /// Design §6.2: a conversation or wearer trigger ticks only when the plan is more than 5 min old.
    private func planStale(at now: Date) -> Bool {
        planAge(at: now).map { $0 > LeaveTiming.conversationPlanAge } ?? true
    }

    private func publishStatus() {
        var s = LeaveStatusSnapshot()
        s.active = settings.active
        s.location = location.authorization
        s.precise = location.precise
        s.calendar = calendarAccess
        s.evaluatedAt = evaluatedAt
        s.pendingAlerts = pendingNotices.count
        if settings.active, let out = lastOutput {
            let lines = LeaveShell.statusLines(plan: out.plan, unavailable: out.unavailable, trip: out.trip, zone: zone(),
                                               uses24h: uses24h())
            s.next = lines.next
            s.plan = lines.plan
            s.stage = out.plan?.stage
            s.unavailable = out.unavailable
            s.checkedAt = out.plan.map(LeaveContext.checkedAt)
        }
        if s != status { status = s }
    }

    // MARK: The resting frame's leave variant (L14)

    /// LensController.restingLeave: the card the resting frame should show now, a pure read. nil: nothing offered, it has
    /// ended, or Time to leave or the resting cards are off.
    func restingVariant() -> RestingLeave? {
        guard settings.active, settings.idleCards else { return nil }
        return resting?.variant(now: clock.now)
    }

    /// LensController.onRestingFrameSent: a good send of the offered card's id is the card shown (critique A1: sent, not
    /// seen). It is counted, here and in the shared ProactiveLedger, and seen (its alert goes) only when he donned and was
    /// active in the last 20 s. It then stays 60 s.
    func restingFrameSent(frameId: String, ok: Bool) {
        guard ok, var slot = resting, slot.frameId == frameId, slot.shownAt == nil else { return }
        let now = clock.now
        slot.shownAt = now
        resting = slot
        let engaged = LeavePushPolicy.restingCancelsAlert(surfaceNow(now), settings: settings)
        record(.shown(plan: slot.plan, kind: slot.kind, at: now, engaged: engaged))
        var proactive = ProactiveLedger.load(from: defaults, zone: zone())
        proactive.record(kind: .leave, at: now)
        proactive.save(to: defaults)
        log.log("leave_card", data: ["kind": .string(slot.kind.rawValue), "path": "idle", "sent": true, "reason": .null,
                                     "engaged": .bool(engaged), "alert_kept": .bool(!engaged),
                                     "day_used": .int(ledger.lensCount(at: now)),
                                     "trip_used": .int(ledger.trip(slot.tripKey).lensCards)])
        scheduleRestingEnd()
        if engaged { poke(.restingSeen) }
    }

    /// LensController.onRestingFrameDismissed: his Back on the glasses while the card was up ends it for good. Its stage is
    /// declined and the alert stays (critique A2); nothing is re-shown (his dismiss holds until a don, an unfold, the link
    /// coming back or Talk).
    func restingFrameDismissed(frameId: String) {
        guard let slot = resting, slot.frameId == frameId else { return }
        if slot.shownAt != nil { record(.back(plan: slot.plan, kind: slot.kind)) }
        endResting(cleared: "back", refresh: nil)
    }

    /// AppModel's lens-event loop, after the pairing frames: a tap on a leave variant (critique B8, B10). Done ends it and
    /// stops there (true): the stage is seen and declined, and the plain frame comes back. Talk ends it and goes on to the
    /// conversation (false), which takes the display over: the card is never shown again, and as he has just seen it, its
    /// stage is seen. Anything else, or another frame, is not leave-now's (false).
    func restingTapped(_ action: LensAction, frameId: String) -> Bool {
        let slot = resting
        switch LeaveResting.tap(action, frameId: frameId, slot: slot) {
        case .notMine, .pass:
            return false
        case .done(let counted):
            if counted, let slot {
                record(.done(tripKey: slot.tripKey, kind: slot.kind))
                poke(.cardDone)
            }
            if slot?.frameId == frameId {
                endResting(cleared: "done", refresh: "leave_done", counted: counted)
            } else {
                refreshResting?("leave_done")
            }
            return true
        case .talk(let counted):
            if counted, let slot {
                record(.talk(tripKey: slot.tripKey, kind: slot.kind))
                poke(.restingSeen)
            }
            endResting(cleared: "talk", refresh: nil)
            return false
        }
    }

    /// L14: a `.resting` decision is made again with the surface as it is now (the tick's own was read before its fetches),
    /// then the card is offered (or the offer withdrawn) as that decision says.
    private func offerResting(_ decided: LeaveEngine.Output, inputs: inout LeaveEngine.Inputs) -> LeaveEngine.Output {
        inputs.surface = surfaceNow(clock.now)
        inputs.round = LeaveTiming.maxRounds
        inputs.ledger = decided.ledger
        inputs.origin = decided.origin
        inputs.now = clock.now
        let out = LeaveEngine.step(inputs)
        logCard(out, now: inputs.now)
        followResting(out, inputs: inputs)
        return out
    }

    /// The resting card follows the decision acted on (`LeaveResting.after`): `.resting(kind)` offers its card, laid out as
    /// the motion says (C4); any other decision withdraws a card that never went up. A new or withdrawn offer re-decides
    /// the resting frame.
    private func followResting(_ out: LeaveEngine.Output, inputs: LeaveEngine.Inputs) {
        var card: LensLeave?
        if case .resting(let kind) = out.push, let plan = out.plan, let lensKind = LensLeave.Kind(rawValue: kind.rawValue) {
            card = LeaveCardBuilder.card(lensKind, plan: plan, now: inputs.now, zone: inputs.zone, uses24h: inputs.uses24h,
                                         movedFrom: out.ledger.trip(plan.trip.key).headsUpLeaveAt)
        }
        let before = resting
        let next = LeaveResting.after(out.push, plan: out.plan, card: card, still: LeaveResting.still(inputs.motion),
                                      slot: before, now: inputs.now)
        guard next != before else { return }
        if let old = before, old.shownAt != nil, old.frameId != next?.frameId {
            logCleared(old, "replaced", counted: false)
        }
        resting = next
        guard before?.frameId != next?.frameId else { return }
        scheduleRestingEnd()
        refreshResting?(next == nil ? "leave_withdrawn" : "leave")
    }

    /// Ends the resting card, if one is offered, and with `refresh` re-decides the resting frame.
    private func endResting(cleared: String, refresh reason: String?, counted: Bool = false) {
        guard let slot = resting else { return }
        resting = nil
        restingTimer?.cancel()
        restingTimer = nil
        if slot.shownAt != nil { logCleared(slot, cleared, counted: counted) }
        if let reason { refreshResting?(reason) }
    }

    /// The card that went up ends by itself 60 s after its send (the plain frame comes back).
    private func scheduleRestingEnd() {
        restingTimer?.cancel()
        restingTimer = nil
        guard let slot = resting, slot.shownAt != nil else { return }
        let frameId = slot.frameId
        let delay = max(0, slot.endsAt.timeIntervalSince(clock.now))
        restingTimer = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.clock.sleep(delay)
            guard !Task.isCancelled, self.resting?.frameId == frameId else { return }
            self.restingTimer = nil
            self.endResting(cleared: "expired", refresh: "leave_expired")
        }
    }

    /// A resting card's record: in the ledger at once, and again at the next tick's finish.
    private func record(_ r: LeaveRestingRecord) {
        ledger.apply(r)
        ledger.save(to: defaults)
        restingRecords.append(r)
    }

    /// `leave_card {path: idle, cleared, dismissed}` for a card that went up and left the resting frame (codes only).
    private func logCleared(_ slot: LeaveRestingSlot, _ reason: String, counted: Bool) {
        log.log("leave_card", data: ["kind": .string(slot.kind.rawValue), "path": "idle", "cleared": .string(reason),
                                     "dismissed": .bool(counted)])
    }

    // MARK: Probe events (design §9: codes, counts and buckets only)

    private func logState() {
        log.log("leave_state", data: ["on": .bool(settings.active), "auth": .string(location.authorization.rawValue),
                                      "precise": .bool(location.precise), "calendar": .string(calendarAccess.rawValue),
                                      "tfl": .bool(settings.tfl && tfl != nil), "mode": .string(settings.mode.rawValue),
                                      "background": .bool(settings.background)])
    }

    private func logFix(_ fix: LeaveFix?, asked: Date) {
        var data: [String: JSONValue] = ["op": "request", "ok": .bool(fix != nil),
                                         "ms": .int(Int(clock.now.timeIntervalSince(asked) * 1000))]
        if let fix {
            data["acc"] = .string(LeaveShell.accuracyBucket(fix.accuracy))
            data["age_s"] = .int(max(0, Int(clock.now.timeIntervalSince(fix.at))))
        }
        log.log("leave_fix", data: data)
    }

    private func logETA(_ provider: String, _ got: LeaveFetch<LeaveETA>?, asked: Date) {
        var data: [String: JSONValue] = ["provider": .string(provider), "ok": .bool(got?.value != nil),
                                         "ms": .int(Int(clock.now.timeIntervalSince(asked) * 1000))]
        if let eta = got?.value { data["travel_min"] = .int(Int((eta.travelSeconds / 60).rounded(.up))) }
        if let code = got?.failureCode { data["error"] = .string(code) }
        if got == nil { data["error"] = "timeout" }
        log.log("leave_eta", data: data)
    }

    /// TfL's journey answer as the controller saw it (TfLClient's leave_tfl has the HTTP side).
    private func logTfL(_ got: LeaveFetch<LeaveTfLJourneys>?, asked: Date) {
        var data: [String: JSONValue] = ["provider": .string(LeaveRoute.Provider.tfl.rawValue), "ok": .bool(got?.value != nil),
                                         "ms": .int(Int(clock.now.timeIntervalSince(asked) * 1000))]
        if let code = got?.failureCode { data["error"] = .string(code) }
        if got == nil { data["error"] = "timeout" }
        log.log("leave_eta", data: data)
    }

    private func logPlan(_ out: LeaveEngine.Output, trigger: LeaveTrigger, rounds: Int, now: Date) {
        var data: [String: JSONValue] = ["trigger": .string(trigger.rawValue), "rounds": .int(rounds)]
        if let plan = out.plan {
            data["stage"] = .string(plan.stage.rawValue)
            data["mode"] = .string(plan.route.kind.rawValue)
            data["provider"] = .string(plan.route.provider.rawValue)
            data["travel_min"] = .int(plan.route.travelMinutes)
            data["leave_in_min"] = .int(Int((plan.leaveAt.timeIntervalSince(now) / 60).rounded(.up)))
            data["early_min"] = .int(Int(plan.trip.start.timeIntervalSince(plan.arriveBy) / 60))
            data["checked_age_s"] = .int(max(0, Int(now.timeIntervalSince(LeaveContext.checkedAt(plan)))))
        } else {
            data["unavailable"] = .string(out.unavailable?.rawValue ?? (out.trip == nil ? "no_trip" : "none"))
        }
        // Only when something a reader would care about moved, or on any trigger but the timer.
        let key = [data["stage"], data["mode"], data["provider"], data["travel_min"], data["unavailable"],
                   out.plan.map { .int(Int($0.leaveAt.timeIntervalSince1970 / 60)) }].map { "\($0 ?? .null)" }.joined(separator: "|")
        guard key != loggedPlan || trigger != .timer else { return }
        loggedPlan = key
        log.log("leave_plan", data: data)
    }
}
