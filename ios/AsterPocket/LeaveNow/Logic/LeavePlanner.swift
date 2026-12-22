// Wave 2 leave-now L4 (docs/wave2/leave-now-design.md §6.2, §6.5, §6.7, Appendix B, critique B3, B6, F1): the planner
// and the stages.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). MapKit, TfL and CoreLocation arrive as plain values from
// LeaveTypes (`LeaveRoute`, `TransitJourney`, `LeaveFix`), so the planner needs no TfL code: L13 only produces the
// journeys, L10 the walk, the MapKit transit time and the fixes.
//
// - `plan` makes one `LeavePlan` for a trip: the route (walk, or the one transit source: TfL in London, MapKit transit
//   elsewhere or when TfL gave nothing, critique F1), the leave time rounded down to the minute, the arrival, the
//   lateness and the stage. A leave time inside another located event he is attending uses 0 early minutes and waits
//   for that event's end, with no ride that leaves before it (critique B6). The engine passes the trips read's
//   `located` as `others`, so the lecture he is sitting in counts though it is no longer a trip.
// - `stage` holds the edges of design §6.7 with critique B3: walking alone never makes him underway; riding, a
//   start-region exit or a fix 200 m away (accuracy counted against it) does; "there" needs distance + accuracy ≤ 150 m.
//   `headsUpAt` is when the heads-up starts (back-to-back: not before the other event ends).
// - `nextCheck`, `needsFix`, `needsRoute`, `needsStatus` and `needsArrivals` tell the engine when to wake and what to
//   fetch. Every age and radius is a `LeaveTiming` constant, [HW]-unmeasured.
//
// No title, place or coordinate is logged from here. Nothing here is hardware-verified.

import Foundation

// MARK: - Inputs

/// The motion coprocessor's main activity for one minute (the shell maps `CMMotionActivity`).
enum LeaveActivity: String, Equatable, Sendable, CaseIterable {
    case stationary, walking, running, cycling, automotive, unknown
}

/// TfL's answer for one trip (L13 maps the wire into it).
struct LeaveJourneys: Equatable, Sendable {
    var journeys: [TransitJourney]
    /// When TfL answered: the route's own checked time.
    var checkedAt: Date
}

/// Everything the planner reads for one trip. Plain values; the engine keeps them between ticks.
struct LeavePlanInputs: Equatable, Sendable {
    var trip: LeaveTrip
    var place: LeavePlace
    /// The latest fix (nil: none yet).
    var fix: LeaveFix?
    /// Where the trip's plan started (the underway rule's origin; critique B3). nil: the latest fix.
    var origin: LeaveFix?
    /// MapKit walking (always asked for).
    var walk: LeaveRoute?
    /// TfL journeys (nil: not asked, failed or backed off; empty: TfL found nothing to ride).
    var tfl: LeaveJourneys?
    /// MapKit transit (outside London, or when TfL gave nothing).
    var mapkitTransit: LeaveRoute?
    /// Line statuses at their own checked times (the journey's lines, later the status poll).
    var statuses: [LineStatus] = []
    /// Behind `flagLeavePlatform` (critique C2).
    var platform: PlatformInfo?
    /// The last minutes' main activity, oldest first; the last 3 count.
    var motion: [LeaveActivity] = []
    /// A start-region exit or a destination-region entry was reported for this plan (L16; false until then).
    var regionExit = false
    var regionEnter = false
    /// Every located event of the same trips read, `LeaveTripsRead.located`: the ones he is already at (`earlier`) and
    /// the trips. The back-to-back rule (critique B6) looks among them for the event the leave time falls inside; the
    /// trips alone would lose the lecture he is sitting in 10 min after it starts. The trip itself may be among them.
    var others: [LeaveTrip] = []
}

/// A plan, or why there is no travel time.
enum LeavePlanResult: Equatable, Sendable {
    case plan(LeavePlan)
    case unavailable(LeaveUnavailable)

    var plan: LeavePlan? {
        if case .plan(let p) = self { return p }
        return nil
    }
}

/// Which routes to fetch next (design §6.1 step 3; critique F1: one transit source).
struct LeaveRouteNeeds: Equatable, Sendable {
    var walk = false
    var tfl = false
    var mapkitTransit = false

    var any: Bool { walk || tfl || mapkitTransit }
}

// MARK: - Planner

enum LeavePlanner {
    /// The Greater London box TfL plans within (design §6.5).
    static let londonLatitudes: ClosedRange<Double> = 51.28...51.70
    static let londonLongitudes: ClosedRange<Double> = -0.52...0.34

    static func inLondon(_ c: LeaveCoordinate) -> Bool {
        londonLatitudes.contains(c.latitude) && londonLongitudes.contains(c.longitude)
    }

    /// TfL plans the transit: TfL on, and both the start and the place inside the London box.
    static func tflApplies(from start: LeaveCoordinate?, to place: LeaveCoordinate, settings: LeaveSettings) -> Bool {
        guard settings.tfl, let start else { return false }
        return inLondon(start) && inLondon(place)
    }

    static func floorMinute(_ d: Date) -> Date {
        Date(timeIntervalSince1970: (d.timeIntervalSince1970 / 60).rounded(.down) * 60)
    }

    static func ceilMinute(_ d: Date) -> Date {
        Date(timeIntervalSince1970: (d.timeIntervalSince1970 / 60).rounded(.up) * 60)
    }

    // MARK: Routes

    /// TfL's journey for an arrive-by time (design §6.5): the latest start that arrives in time, the shorter walk on a
    /// tie; with none in time, the earliest arrival (late). Walking-only journeys are the walk's business.
    static func pickJourney(_ journeys: [TransitJourney], arriveBy: Date) -> (journey: TransitJourney, late: Bool)? {
        let riding = journeys.filter { rides($0) }
        let inTime = riding.filter { $0.arriveAt <= arriveBy }
        if let best = inTime.max(by: { a, b in a.startAt != b.startAt ? a.startAt < b.startAt : a.walkSeconds > b.walkSeconds }) {
            return (best, false)
        }
        guard let first = riding.min(by: { a, b in a.arriveAt != b.arriveAt ? a.arriveAt < b.arriveAt : a.walkSeconds < b.walkSeconds })
        else { return nil }
        return (first, true)
    }

    private static func rides(_ j: TransitJourney) -> Bool { j.legs.contains { $0.mode != .walking } }

    /// A TfL journey as the plan's route.
    static func route(_ j: TransitJourney, checkedAt: Date) -> LeaveRoute {
        let firstRide = j.legs.firstIndex { $0.mode != .walking } ?? j.legs.count
        let walkBefore = j.legs.prefix(firstRide).reduce(0) { $0 + $1.durationSeconds }
        return LeaveRoute(kind: .transit, travelSeconds: j.durationSeconds, departAt: j.startAt, arriveAt: j.arriveAt, legs: j.legs,
                          walkToFirstStop: walkBefore, provider: .tfl, checkedAt: checkedAt)
    }

    /// The one transit route (critique F1): TfL's pick in London with TfL on, else MapKit transit. `notBefore` (critique
    /// B6) drops a ride that leaves before he can, TfL's journeys and MapKit's route alike.
    static func transitRoute(_ i: LeavePlanInputs, arriveBy: Date, settings: LeaveSettings, notBefore: Date? = nil) -> LeaveRoute? {
        if tflApplies(from: (i.fix ?? i.origin)?.coordinate, to: i.place.coordinate, settings: settings), let tfl = i.tfl {
            let catchable = tfl.journeys.filter { j in notBefore.map { j.startAt >= $0 } ?? true }
            if let pick = pickJourney(catchable, arriveBy: arriveBy) { return route(pick.journey, checkedAt: tfl.checkedAt) }
        }
        guard let mapkit = i.mapkitTransit else { return nil }
        if let notBefore, let departs = mapkit.departAt, departs < notBefore { return nil }
        return mapkit
    }

    /// The way to go (design §6.5). Auto: walk when walking takes up to walkMax; else transit when it is 3 min or more
    /// faster; else walk up to 60 min; else nil (no route, no card). Walk mode: walking up to 60 min. Transit mode:
    /// transit, else walking up to 60 min.
    static func choose(walk: LeaveRoute?, transit: LeaveRoute?, settings: LeaveSettings) -> LeaveRoute? {
        let walkUpToAnHour = walk.flatMap { $0.travelSeconds <= LeaveTiming.walkFallbackMax ? $0 : nil }
        switch settings.mode {
        case .walk:
            return walkUpToAnHour
        case .transit:
            return transit ?? walkUpToAnHour
        case .auto:
            if let w = walk, w.travelSeconds <= Double(settings.walkMaxMinutes) * 60 { return w }
            if let t = transit, walk.map({ t.travelSeconds <= $0.travelSeconds - LeaveTiming.transitMustBeat }) ?? true { return t }
            return walkUpToAnHour
        }
    }

    /// The transit departure, else the arrive-by time minus the travel; rounded down to the minute.
    static func leaveTime(_ route: LeaveRoute, arriveBy: Date) -> Date {
        let byTravel = arriveBy.addingTimeInterval(-route.travelSeconds)
        return floorMinute(route.kind == .transit ? (route.departAt ?? byTravel) : byTravel)
    }

    /// Critique B6: the end of another located event he is attending that the leave time falls inside (the latest, if
    /// several). The trip itself, a later event and an ask-only occurrence (he may not be there) never count.
    static func attendingEnd(_ trip: LeaveTrip, others: [LeaveTrip], leaveAt: Date) -> Date? {
        others.compactMap { o -> Date? in
            guard o.key != trip.key, !o.askOnly, let end = o.end, o.start < trip.start, o.start <= leaveAt, leaveAt < end
            else { return nil }
            return end
        }.max()
    }

    // MARK: The plan

    static func plan(_ i: LeavePlanInputs, settings s: LeaveSettings, now: Date) -> LeavePlanResult {
        let start = i.trip.start
        var arriveBy = start.addingTimeInterval(-Double(s.earlyMinutes) * 60)
        guard var route = choose(walk: i.walk, transit: transitRoute(i, arriveBy: arriveBy, settings: s), settings: s) else {
            let nothingYet = i.walk == nil && i.mapkitTransit == nil && (i.tfl?.journeys.isEmpty ?? true)
            return .unavailable(nothingYet && i.fix == nil ? .locationNotReady : .noRoute)
        }
        var leaveAt = leaveTime(route, arriveBy: arriveBy)
        // Critique B6: inside another event he is attending, he leaves when it ends, with 0 early minutes. With no route
        // left that starts after it, the first choice stays and its arrival moves with the leave time.
        let previousEnd = attendingEnd(i.trip, others: i.others, leaveAt: leaveAt)
        if let end = previousEnd {
            arriveBy = start
            if let r = choose(walk: i.walk, transit: transitRoute(i, arriveBy: arriveBy, settings: s, notBefore: end), settings: s) {
                route = r
            }
            leaveAt = max(leaveTime(route, arriveBy: arriveBy), ceilMinute(end))
        }

        let origin = i.origin ?? i.fix
        let isThere = there(place: i.place.coordinate, fix: i.fix, regionEnter: i.regionEnter)
        let isUnderway = underway(origin: origin, fix: i.fix, motion: i.motion, regionExit: i.regionExit)
        let stage = self.stage(leaveAt: leaveAt, start: start, now: now, headsUpMinutes: s.headsUpMinutes, underway: isUnderway,
                               there: isThere, previousEventEnd: previousEnd)
        let eta = ceilMinute(arrival(route, inputs: i, leaveAt: leaveAt, stage: stage, now: now))
        let late = stage == .there ? 0 : max(0, Int((eta.timeIntervalSince(start) / 60).rounded(.up)))
        let lines = Set(route.legs.compactMap(\.lineId))
        return .plan(LeavePlan(trip: i.trip, place: i.place, route: route, leaveAt: leaveAt, arriveBy: arriveBy, etaArrive: eta,
                               statuses: route.provider == .tfl ? i.statuses.filter { lines.contains($0.lineId) } : [],
                               platform: s.platform && route.kind == .transit ? i.platform : nil, checkedAt: route.checkedAt,
                               lateMinutes: late, stage: stage, origin: origin, previousEventEnd: previousEnd))
    }

    /// When he gets there: leaving at the leave time, or now once past it; on the way, from the route left to go (the
    /// engine re-routes from the latest fix); on a missed train, the next one TfL listed, else the same ride later. A ride
    /// that leaves before the leave time (critique B6, when nothing leaves after the other event's end) is the same ride,
    /// later: it never arrives before he can leave.
    private static func arrival(_ route: LeaveRoute, inputs i: LeavePlanInputs, leaveAt: Date, stage: LeaveStage, now: Date) -> Date {
        let lag = route.departAt.map { max(0, leaveAt.timeIntervalSince($0)) } ?? 0
        let rideArrives = route.arriveAt?.addingTimeInterval(lag)
        switch stage {
        case .there:
            return now
        case .underway:
            return route.kind == .walk ? now.addingTimeInterval(route.travelSeconds)
                : (rideArrives ?? now.addingTimeInterval(route.travelSeconds))
        default:
            if route.kind == .walk { return max(leaveAt, now).addingTimeInterval(route.travelSeconds) }
            let planned = rideArrives ?? leaveAt.addingTimeInterval(route.travelSeconds)
            guard now > leaveAt.addingTimeInterval(LeaveTiming.lateAfterLeave) else { return planned }
            if route.provider == .tfl,
               let next = i.tfl?.journeys.filter({ rides($0) && $0.startAt >= now }).min(by: { $0.arriveAt < $1.arriveAt }) {
                return next.arriveAt
            }
            return planned.addingTimeInterval(now.timeIntervalSince(leaveAt))
        }
    }

    // MARK: Stages (design §6.7, critique B3, B6)

    /// leave − 30 min to min(start, leave + 15 min).
    static func activeWindow(leaveAt: Date, start: Date) -> ClosedRange<Date> {
        let lower = leaveAt.addingTimeInterval(-LeaveTiming.windowBeforeLeave)
        let upper = min(start, leaveAt.addingTimeInterval(LeaveTiming.windowAfterLeave))
        return lower...max(lower, upper)
    }

    static func inWindow(_ plan: LeavePlan, now: Date) -> Bool {
        activeWindow(leaveAt: plan.leaveAt, start: plan.trip.start).contains(now)
    }

    /// When the heads-up starts: the heads-up minutes before the leave time; back-to-back, not before the other event
    /// ends (critique B6). A `nextCheck` edge, and the notices' heads-up time.
    static func headsUpAt(_ p: LeavePlan, settings: LeaveSettings) -> Date {
        let byMinutes = p.leaveAt.addingTimeInterval(-Double(settings.headsUpMinutes) * 60)
        guard let end = p.previousEventEnd else { return byMinutes }
        return max(byMinutes, end)
    }

    /// With Δ = leave − now: later (Δ > 30 min), soon, headsUp (Δ ≤ heads-up minutes), now (Δ ≤ 0), late (Δ ≤ −3 min),
    /// gone (15 min after the start). There beats all but gone; underway counts from the active window on (an old move
    /// says nothing about this trip) and is never late. Back-to-back (`previousEventEnd`): no heads-up before that event
    /// ends, then the heads-up until gone, never now or late.
    static func stage(leaveAt: Date, start: Date, now: Date, headsUpMinutes: Int, underway: Bool, there: Bool,
                      previousEventEnd: Date? = nil) -> LeaveStage {
        if now >= start.addingTimeInterval(LeaveTiming.goneAfterStart) { return .gone }
        if there { return .there }
        if underway && now >= leaveAt.addingTimeInterval(-LeaveTiming.windowBeforeLeave) { return .underway }
        let delta = leaveAt.timeIntervalSince(now)
        let headsUp = Double(headsUpMinutes) * 60
        if delta > LeaveTiming.windowBeforeLeave { return .later }
        if let end = previousEventEnd {
            return now < end || delta > headsUp ? .soon : .headsUp
        }
        if delta > headsUp { return .soon }
        if delta > 0 { return .headsUp }
        if delta > -LeaveTiming.lateAfterLeave { return .now }
        return .late
    }

    /// The last minutes that count (2 of the last 3).
    private static func recent(_ motion: [LeaveActivity]) -> ArraySlice<LeaveActivity> {
        motion.suffix(LeaveTiming.motionMinutesWindow)
    }

    /// Riding, driving or running for 2 of the last 3 minutes.
    static func isRiding(_ motion: [LeaveActivity]) -> Bool {
        recent(motion).filter { $0 == .automotive || $0 == .cycling || $0 == .running }.count >= LeaveTiming.motionMinutesNeeded
    }

    /// Walking for 2 of the last 3 minutes: it holds back only the "Leave now" follow-up, never a heads-up or a change card
    /// (critique B3; the push policy reads it).
    static func isWalking(_ motion: [LeaveActivity]) -> Bool {
        recent(motion).filter { $0 == .walking }.count >= LeaveTiming.motionMinutesNeeded
    }

    /// Any motion in the last 3 minutes (a fresher fix is wanted).
    static func isMoving(_ motion: [LeaveActivity]) -> Bool {
        recent(motion).contains { $0 != .stationary && $0 != .unknown }
    }

    /// Critique B3: a start-region exit, riding for 2 of the last 3 minutes, or a fix whose distance from the origin minus
    /// its accuracy is 200 m or more. Walking alone is not underway.
    static func underway(origin: LeaveFix?, fix: LeaveFix?, motion: [LeaveActivity], regionExit: Bool) -> Bool {
        if regionExit || isRiding(motion) { return true }
        guard let origin, let fix else { return false }
        return fix.coordinate.distance(to: origin.coordinate) - fix.accuracy >= LeaveTiming.underwayMove
    }

    /// Critique B3: a destination-region entry, or a fix whose distance to the place plus its accuracy is 150 m or less.
    static func there(place: LeaveCoordinate, fix: LeaveFix?, regionEnter: Bool) -> Bool {
        if regionEnter { return true }
        guard let fix else { return false }
        return fix.coordinate.distance(to: place) + fix.accuracy <= LeaveTiming.thereRadius
    }

    // MARK: Cadence and freshness (design §6.2, §6.7, Appendix B)

    /// The next tick: every 60 s in the active window, every 5 min within 2 h of leaving, else every 15 min; never past the
    /// next stage edge (window start, heads-up (`headsUpAt`), leave, late, window end, gone).
    static func nextCheck(plan p: LeavePlan, now: Date, settings: LeaveSettings) -> Date {
        let window = activeWindow(leaveAt: p.leaveAt, start: p.trip.start)
        let cadence: Double
        if window.contains(now) {
            cadence = LeaveTiming.checkActive
        } else if p.leaveAt.timeIntervalSince(now) <= LeaveTiming.twoHours {
            cadence = LeaveTiming.checkWithinTwoHours
        } else {
            cadence = LeaveTiming.checkIdle
        }
        let edges = [window.lowerBound, headsUpAt(p, settings: settings), p.leaveAt,
                     p.leaveAt.addingTimeInterval(LeaveTiming.lateAfterLeave), window.upperBound,
                     p.trip.start.addingTimeInterval(LeaveTiming.goneAfterStart)]
        let byCadence = now.addingTimeInterval(cadence)
        guard let edge = edges.filter({ $0 > now }).min() else { return byCadence }
        return min(edge, byCadence)
    }

    /// A new fix is wanted: none, older than 3 min in the window or with any motion (15 min otherwise), or less accurate
    /// than 150 m in the window (300 m otherwise).
    static func needsFix(_ fix: LeaveFix?, now: Date, inWindow: Bool, moving: Bool) -> Bool {
        guard let fix else { return true }
        let maxAge = inWindow || moving ? LeaveTiming.fixMaxAgeActive : LeaveTiming.fixMaxAgeIdle
        let accuracy = inWindow ? LeaveTiming.fixAccuracyActive : LeaveTiming.fixAccuracyIdle
        return now.timeIntervalSince(fix.at) > maxAge || fix.accuracy > accuracy
    }

    /// The routes to fetch: walking when older than 10 min in the window (15 min outside); transit only when the mode
    /// could use it, from one source (critique F1), older than 3 min in the window (15 min outside; TfL also capped by
    /// its `recommendedMaxAgeMinutes`). `tflFailed`: TfL is backing off or its last call failed.
    static func needsRoute(_ i: LeavePlanInputs, settings s: LeaveSettings, now: Date, inWindow: Bool, tflFailed: Bool = false,
                           tflMaxAge: Double? = nil) -> LeaveRouteNeeds {
        var needs = LeaveRouteNeeds()
        needs.walk = stale(i.walk?.checkedAt, maxAge: inWindow ? LeaveTiming.walkRouteAgeActive : LeaveTiming.walkRouteAgeIdle,
                           now: now)
        let wantsTransit: Bool
        switch s.mode {
        case .walk: wantsTransit = false
        case .transit: wantsTransit = true
        case .auto: wantsTransit = i.walk.map { $0.travelSeconds > Double(s.walkMaxMinutes) * 60 } ?? true
        }
        guard wantsTransit else { return needs }
        let transitAge = inWindow ? LeaveTiming.transitRouteAgeActive : LeaveTiming.transitRouteAgeIdle
        if tflApplies(from: (i.fix ?? i.origin)?.coordinate, to: i.place.coordinate, settings: s), !tflFailed {
            needs.tfl = stale(i.tfl?.checkedAt, maxAge: min(transitAge, tflMaxAge ?? transitAge), now: now)
            // A fresh TfL answer with nothing to ride: MapKit transit stands in until TfL is asked again.
            if !needs.tfl, let tfl = i.tfl, !tfl.journeys.contains(where: rides) {
                needs.mapkitTransit = stale(i.mapkitTransit?.checkedAt, maxAge: transitAge, now: now)
            }
        } else {
            needs.mapkitTransit = stale(i.mapkitTransit?.checkedAt, maxAge: transitAge, now: now)
        }
        return needs
    }

    /// The route's line statuses are wanted: a TfL route, inside the active window, a line with no status or one older
    /// than 2 min.
    static func needsStatus(_ p: LeavePlan, now: Date) -> Bool {
        guard p.route.provider == .tfl, inWindow(p, now: now) else { return false }
        let lines = Set(p.route.legs.compactMap(\.lineId))
        guard !lines.isEmpty else { return false }
        let known = p.statuses.filter { lines.contains($0.lineId) }
        guard Set(known.map(\.lineId)) == lines else { return true }
        return stale(known.map(\.checkedAt).min(), maxAge: LeaveTiming.statusAge, now: now)
    }

    /// Platform arrivals are wanted (behind `flagLeavePlatform`, critique C2): a TfL ride that is not a bus (the stop
    /// letter comes with the journey), from 12 min before it leaves until it leaves, every 60 s.
    static func needsArrivals(_ p: LeavePlan, now: Date, settings: LeaveSettings) -> Bool {
        guard settings.platform, p.route.provider == .tfl,
              let ride = p.route.legs.first(where: { $0.mode != .walking }), ride.mode != .bus else { return false }
        let departs = ride.departAt ?? p.leaveAt
        guard now >= departs.addingTimeInterval(-LeaveTiming.platformFrom), now <= departs else { return false }
        return stale(p.platform?.checkedAt, maxAge: LeaveTiming.arrivalsAge, now: now)
    }

    private static func stale(_ checkedAt: Date?, maxAge: Double, now: Date) -> Bool {
        guard let checkedAt else { return true }
        return now.timeIntervalSince(checkedAt) > maxAge
    }
}
