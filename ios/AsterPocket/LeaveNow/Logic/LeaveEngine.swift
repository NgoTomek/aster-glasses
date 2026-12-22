// Wave 2 leave-now L6 (docs/wave2/leave-now-design.md §6.1, §6.2, critique A1, A3, A4, B2, B3, B4, F1): the engine's
// step, pure.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). `LeaveEngine.step` is the whole decision for one moment:
// from the trips read, the fix, the place, the routes and the statuses the shell has, the surface and the two ledgers, it
// gives the plan (or why there is none), what to fetch next, the push decision, the notices to apply, when to check
// again, and the ledger to keep. LeaveNowController (L10, app-only) is the imperative shell around it:
//
//   1. each tick: round = 0, attempted = [] (and the read, the surface, the motion of now);
//   2. step; while `needs` is not empty, fetch them in parallel (6 s each), put the answers in the inputs, carry the
//      output's ledger and origin over, add the needs to `attempted`, round += 1, and step again. A need is asked at most
//      once per tick and there are at most 4 rounds (8 s in all is the shell's own bound). Only a step that needs nothing
//      more notes its decision in the ledger; a tick that stops fetching early (its 8 s, a call connecting) steps once
//      more at round 4, which asks for nothing, so the decision it acts on is noted too;
//   3. act on the last output: apply `notices` (then pass `notices.pending` back next time). A `.lens` decision is first
//      stepped again with the surface as it is now (L12), then the card goes up through the proactive path and what the
//      send did goes in the ledger (`LeaveLedger.record`: `recordLens` with `LeavePushPolicy.cancelsAlert`, or a dismissed
//      lens declining the stage) and in the shared ProactiveLedger; then one more step with round = 4 (no rounds left, so
//      it asks for nothing and its decision is noted whatever the clock did during the async send), and only that step's
//      `notices` are applied, so a claimed alert is cancelled at once and never posted; keep `ledger` and `origin`;
//   4. sleep until `nextCheck` or a trigger.
//
// The engine plans the first trip that is not ask-only (critique B4). Its origin for the underway rule (critique B3) is
// the first fix inside the active window, kept in memory only. One transit source (critique F1) comes from the planner. A
// route line on an alert in a status newer than the journey has the journey re-planned in the same tick (§1.2). A pending
// alert whose time has come has fired, even with the app asleep: the ledger counts it then. L12, critique A2: a card that
// comes due while he has the conversation's lens dismissed declines its stage (no lens card in it; its alert stays).
//
// No title, place or coordinate is logged from here. Nothing here is hardware-verified.

import Foundation

/// What the engine asks the shell to fetch (design §6.1 step 3). One round's needs run in parallel.
enum LeaveNeed: Equatable, Sendable {
    /// A one-shot location fix.
    case fix
    /// The trip's place (structured geo, the cache, MKLocalSearch, CLGeocoder, the campus).
    case place(LeavePlaceQuery)
    /// MapKit walking time.
    case walk
    /// TfL journeys (with their line statuses).
    case tfl
    /// MapKit transit time (outside London, TfL off, or TfL had nothing to ride).
    case mapkitTransit
    /// TfL line statuses for these line ids.
    case status([String])
    /// TfL arrivals for the platform row (behind flagLeavePlatform).
    case arrivals

    enum Kind: String, CaseIterable, Sendable {
        case fix, place, walk, tfl
        case mapkitTransit = "mapkit_transit"
        case status, arrivals
    }

    var kind: Kind {
        switch self {
        case .fix: return .fix
        case .place: return .place
        case .walk: return .walk
        case .tfl: return .tfl
        case .mapkitTransit: return .mapkitTransit
        case .status: return .status
        case .arrivals: return .arrivals
        }
    }
}

/// Location as the engine needs it (the shell maps the authorization and the accuracy authorization).
enum LeaveLocationAccess: String, Equatable, Sendable {
    case allowed
    /// Never asked, denied or restricted.
    case off
    /// Precise location off: no walking plan (design §6.10).
    case preciseOff = "precise_off"
}

/// The trip's place as the shell last found it (design §6.4). No entry: not looked up yet.
enum LeavePlaceLookup: Equatable, Sendable {
    case found(LeavePlace)
    case notFound

    var place: LeavePlace? {
        if case .found(let p) = self { return p }
        return nil
    }
}

/// One trip's fetched routes; the shell keeps them per trip key, so a route is never used for another trip.
struct LeaveRoutes: Equatable, Sendable {
    var walk: LeaveRoute?
    var tfl: LeaveJourneys?
    var mapkitTransit: LeaveRoute?
}

/// Critique B3's origin: the first fix inside the trip's active window. Memory only.
struct LeaveOrigin: Equatable, Sendable {
    var tripKey: String
    var fix: LeaveFix
}

enum LeaveEngine {
    struct Inputs: Equatable, Sendable {
        var now: Date
        var settings: LeaveSettings
        var zone: TimeZone = .current
        var uses24h = true
        var location: LeaveLocationAccess = .allowed
        /// The latest trips read (nil: none yet).
        var read: LeaveTripsRead?
        var fix: LeaveFix?
        /// The previous output's origin.
        var origin: LeaveOrigin?
        /// Place lookups by trip key.
        var places: [String: LeavePlaceLookup] = [:]
        /// Routes by trip key.
        var routes: [String: LeaveRoutes] = [:]
        /// Line statuses at their own checked times (journeys and the status poll).
        var statuses: [LineStatus] = []
        var platform: PlatformInfo?
        /// The last minutes' main activity, oldest first.
        var motion: [LeaveActivity] = []
        var regionExit = false
        var regionEnter = false
        var surface = LeaveSurface()
        var ledger: LeaveLedger
        var proactive: ProactiveLedger
        /// The alerts pending as the notifier last left them (the previous output's `notices.pending`).
        var notices: [LeaveNotice] = []
        /// Fetch rounds already run in this tick, and the needs they asked for.
        var round = 0
        var attempted: Set<LeaveNeed.Kind> = []
        /// TfL is backing off (429 / 420) or its last call failed: MapKit transit stands in.
        var tflBackingOff = false
        /// TfL's own `recommendedMaxAgeMinutes`, in seconds.
        var tflMaxAge: Double?
    }

    struct Output: Equatable, Sendable {
        /// The trip planned (the shell fetches for it).
        var trip: LeaveTrip?
        var plan: LeavePlan?
        /// Why there is no plan.
        var unavailable: LeaveUnavailable?
        var needs: [LeaveNeed] = []
        var push: LeavePushDecision
        var notices: LeaveNoticeChanges
        var nextCheck: Date
        var ledger: LeaveLedger
        var origin: LeaveOrigin?
    }

    static func step(_ i: Inputs) -> Output {
        let now = i.now
        var ledger = i.ledger
        ledger.zone = i.zone
        ledger.roll(to: now)
        // Alerts whose time has come have fired, even with the app asleep: counted once each.
        for notice in i.notices where notice.fireAt <= now { ledger.recordAlert(notice) }

        // Off is complete and immediate: every leave alert goes.
        guard i.settings.active else {
            return Output(push: .none(.off), notices: LeaveNotices.diff(current: i.notices, desired: [], now: now),
                          nextCheck: now.addingTimeInterval(LeaveTiming.checkIdle), ledger: ledger)
        }
        // The first located trip that is not ask-only. Without a read, or on a locked phone's empty read, nothing is
        // cancelled.
        guard let read = i.read, let trip = read.trips.first(where: { !$0.askOnly }) else {
            let trusted = i.read.map { !$0.lockedEmpty } ?? false
            return Output(push: .none(.noTrip),
                          notices: LeaveNotices.diff(current: i.notices, desired: [], now: now, lockedEmpty: !trusted),
                          nextCheck: now.addingTimeInterval(LeaveTiming.checkIdle), ledger: ledger)
        }

        // No plan for now: its trip keeps its alerts.
        func withoutPlan(_ why: LeaveUnavailable, needs: [LeaveNeed] = []) -> Output {
            let soon = trip.start.timeIntervalSince(now) <= LeaveTiming.twoHours
            let wait = why == .locationNotReady ? LeaveTiming.checkActive
                : (soon ? LeaveTiming.checkWithinTwoHours : LeaveTiming.checkIdle)
            return Output(trip: trip, unavailable: why, needs: bounded(needs, i), push: .none(.unavailable),
                          notices: LeaveNotices.diff(current: i.notices, desired: [], now: now, lockedEmpty: read.lockedEmpty,
                                                     keepTrips: [trip.key]),
                          nextCheck: now.addingTimeInterval(wait), ledger: ledger)
        }

        switch i.location {
        case .off: return withoutPlan(.locationOff)
        case .preciseOff: return withoutPlan(.preciseOff)
        case .allowed: break
        }

        let fixNeeded = LeavePlanner.needsFix(i.fix, now: now, inWindow: false, moving: LeavePlanner.isMoving(i.motion))
        // The place: the structured geo, else what the shell found.
        let lookup = i.places[trip.key]
        guard let place = trip.geo.map({ LeavePlace(coordinate: $0, name: trip.placeTitle ?? trip.placeText, source: .geo) })
            ?? lookup?.place else {
            guard lookup == nil, let query = LeaveTrips.placeQuery(trip, campus: i.settings.campus) else {
                return withoutPlan(.placeNotFound)
            }
            return withoutPlan(.placeNotFound, needs: (fixNeeded ? [.fix] : []) + [.place(query)])
        }

        // The plan, with critique B3's origin: the first fix inside the active window (memory only).
        let routes = i.routes[trip.key] ?? LeaveRoutes()
        func inputs(origin: LeaveFix?) -> LeavePlanInputs {
            LeavePlanInputs(trip: trip, place: place, fix: i.fix, origin: origin, walk: routes.walk, tfl: routes.tfl,
                            mapkitTransit: routes.mapkitTransit, statuses: i.statuses, platform: i.platform, motion: i.motion,
                            regionExit: i.regionExit, regionEnter: i.regionEnter, others: read.located)
        }
        var origin = i.origin?.tripKey == trip.key ? i.origin?.fix : nil
        var result = LeavePlanner.plan(inputs(origin: origin), settings: i.settings, now: now)
        if let p = result.plan {
            let opened = now >= LeavePlanner.activeWindow(leaveAt: p.leaveAt, start: trip.start).lowerBound
            let kept = opened ? (origin ?? i.fix) : nil
            if kept != origin {
                origin = kept
                result = LeavePlanner.plan(inputs(origin: origin), settings: i.settings, now: now)
            }
        }
        let needs = wanted(planInputs: inputs(origin: origin), plan: result.plan, inputs: i)
        let originOut = origin.map { LeaveOrigin(tripKey: trip.key, fix: $0) }
        let plan: LeavePlan
        switch result {
        case .plan(let p):
            plan = p
        case .unavailable(let why):
            var out = withoutPlan(why, needs: needs)
            out.origin = originOut
            return out
        }

        // The decision, noted in the ledger (when each card became due, when it was offered to the resting frame) only by the
        // final round, the one with nothing left to fetch. An earlier round plans from what it is about to refresh (an old
        // fix or route) and is never acted on, so it must not start a card's wait or leave a heads-up owed at the leave time
        // (critique A3) for a plan the same tick then replaces. The shared budget counts days in the same zone.
        var proactive = i.proactive
        proactive.zone = i.zone
        let push = LeavePushPolicy.decide(plan, ledger: ledger, surface: i.surface, settings: i.settings, proactive: proactive,
                                          walking: LeavePlanner.isWalking(i.motion), now: now)
        if needs.isEmpty {
            ledger.note(push, plan: plan, at: now)
            // L12, critique A2: a card that comes due while he has the lens dismissed declines its stage (the alert stays).
            if let kind = LeavePushPolicy.declinedByDismissedLens(plan, trip: ledger.trip(plan.trip.key), surface: i.surface,
                                                                  settings: i.settings, walking: LeavePlanner.isWalking(i.motion),
                                                                  now: now) {
                ledger.lensDismissed(kind, plan: plan)
            }
        }
        let desired = LeaveNotices.plan(plan, ledger: ledger, decision: push, surface: i.surface, settings: i.settings, now: now,
                                        zone: i.zone, uses24h: i.uses24h, fixAt: i.fix?.at)
        var notices = LeaveNotices.diff(current: i.notices, desired: desired, now: now, lockedEmpty: read.lockedEmpty)
        notices.removeDelivered = LeaveNotices.removeDelivered(for: push, plan: plan, ledger: ledger)
        return Output(trip: trip, plan: plan, needs: needs, push: push, notices: notices,
                      nextCheck: nextCheck(plan, push: push, ledger: ledger, settings: i.settings, now: now), ledger: ledger,
                      origin: originOut)
    }

    /// What to fetch next, in dependency order: a fresh fix first; then the routes (from that fix); then the line statuses
    /// and arrivals (for that route). A need already asked in this tick is not asked again, and there are at most 4 rounds.
    private static func wanted(planInputs: LeavePlanInputs, plan: LeavePlan?, inputs i: Inputs) -> [LeaveNeed] {
        let now = i.now
        let inWindow = plan.map { LeavePlanner.inWindow($0, now: now) } ?? false
        let fresh: (LeaveNeed) -> Bool = { !i.attempted.contains($0.kind) }
        if LeavePlanner.needsFix(i.fix, now: now, inWindow: inWindow, moving: LeavePlanner.isMoving(i.motion)), fresh(.fix) {
            return bounded([.fix], i)
        }
        guard i.fix != nil else { return [] }
        var routes: [LeaveNeed] = []
        let r = LeavePlanner.needsRoute(planInputs, settings: i.settings, now: now, inWindow: inWindow, tflFailed: i.tflBackingOff,
                                        tflMaxAge: i.tflMaxAge)
        if r.walk { routes.append(.walk) }
        let outdated = !i.tflBackingOff && (plan.map(journeyOutdatedByStatus) ?? false)
        if r.tfl || outdated { routes.append(.tfl) }
        if r.mapkitTransit { routes.append(.mapkitTransit) }
        routes = routes.filter(fresh)
        if !routes.isEmpty { return bounded(routes, i) }
        guard let plan else { return [] }
        var later: [LeaveNeed] = []
        if LeavePlanner.needsStatus(plan, now: now) {
            later.append(.status(Array(Set(plan.route.legs.compactMap(\.lineId))).sorted()))
        }
        if LeavePlanner.needsArrivals(plan, now: now, settings: i.settings) { later.append(.arrivals) }
        return bounded(later, i)
    }

    /// §1.2: a route line is on an alert in a status newer than the journey, so the journey may be out of date (a delayed
    /// line moves the leave time). It is re-planned in the same tick; while the disruption lasts, that is at each status check
    /// (every 2 min), about TfL's own refresh rate.
    static func journeyOutdatedByStatus(_ plan: LeavePlan) -> Bool {
        guard plan.route.provider == .tfl else { return false }
        return plan.statuses.contains { LeavePushPolicy.alertSeverities.contains($0.severity) && $0.checkedAt > plan.route.checkedAt }
    }

    /// No more than 4 rounds a tick (design §6.1), whatever the shell passes back.
    private static func bounded(_ needs: [LeaveNeed], _ i: Inputs) -> [LeaveNeed] {
        i.round >= LeaveTiming.maxRounds ? [] : needs.filter { !i.attempted.contains($0.kind) }
    }

    /// The planner's cadence, and sooner for a hold's end, an unconfirmed resting card's 20 s, and "Leave now"'s 90 s gap.
    private static func nextCheck(_ plan: LeavePlan, push: LeavePushDecision, ledger: LeaveLedger, settings: LeaveSettings,
                                  now: Date) -> Date {
        var next = LeavePlanner.nextCheck(plan: plan, now: now, settings: settings)
        let t = ledger.trip(plan.trip.key)
        switch push {
        case .hold(_, let until, _):
            next = min(next, until)
        case .resting(let kind):
            if let offered = t.restingSince[kind.rawValue] { next = min(next, offered.addingTimeInterval(LeaveTiming.restingConfirm)) }
        default:
            break
        }
        if settings.remindAtLeaveTime, plan.stage == .now, let last = t.lastCardAt {
            let gapEnds = last.addingTimeInterval(LeaveTiming.followUpGap)
            if gapEnds > now { next = min(next, gapEnds) }
        }
        return max(next, now.addingTimeInterval(1))
    }
}
