// Wave 2 leave-now L5 (docs/wave2/leave-now-design.md §3, §6.9, critique A1, A3, B6, B7): the phone notices, pure.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). No UserNotifications here (plan issue 13): `LeaveNotice` is
// a plain value and L12's LeaveNotifier maps it to a UNNotificationRequest (`.timeSensitive`, thread "leave", category
// LEAVE, `userInfo` never holding the title); `presentsInForeground(id:)` is a Bool that L12 maps to presentation options.
//
// - `plan` is the set of alerts wanted now. The heads-up is scheduled ahead at the heads-up time + 20 s, so an engaged lens
//   card can claim it (A1); one that first becomes due after that moment (a re-plan pulled the leave time in) waits 20 s
//   from when it became due while the lens or the resting frame can show the card, and is posted at once only when the
//   phone alone has it. A follow-up's alert fires 20 s after it became due when the lens has it, at once when only the
//   phone does (late and change, "only when the app is awake to know"). While a hold runs the alert moves to the hold's
//   end + 5 s under the same id (A3), and a heads-up still owed at the leave time keeps that alert. Silent during a memo
//   (B7) and inside another located event (B6), or with the Sound setting off. Within 2 alerts per event and 6 a day.
// - The title carries the clock ("Leave by 09:41"); the relative form goes in the body only, and a body built from a fix
//   older than 15 min when it fires ends "· from 08:19" (B7). The body holds the event's title: it is his phone.
// - `diff` turns what is pending and what is wanted into adds and removals: replaced only when it moves 1 min or more, its
//   words or sound change, or a hold pushes it later; never cancelled by a locked, empty calendar read (cal critique B5)
//   or while only the plan, not the trip, is missing.
// - L12, the notifier's rules: `leaveOnly` (only `leave.` ids are ever touched), `triggerComponents` (the calendar
//   trigger's wall time, to the second), `asksAuthorization` (once a launch, in front, Time to leave on, never asked) and
//   `stale` (alerts left from before a relaunch that nothing wants any more, settled only on a read that can be trusted).
//
// Nothing here logs. Nothing here is hardware-verified.

import Foundation

/// One leave alert, as the notifier schedules it.
struct LeaveNotice: Equatable, Sendable {
    /// `leave.<tripKey>.<kind>`: the same id replaces the pending request.
    var id: String
    var tripKey: String
    var kind: LeaveCardKind
    /// When it fires: at or before now means post it at once (no trigger).
    var fireAt: Date
    var title: String
    var body: String
    /// The default sound (it vibrates when the phone is on silent); false: none.
    var sound: Bool
    /// The plan's leave time, line alert and event start when it was built: the ledger reads them once it is delivered.
    var leaveAt: Date
    var lineAlert: Bool
    var tripStart: Date
    /// Moved past a hold (critique A3): the move is applied even when it is under a minute.
    var held = false

    /// The notification's userInfo: codes only, never the title.
    var userInfo: [String: String] { ["leave": kind.rawValue, "trip": tripKey] }

    func immediate(now: Date) -> Bool { fireAt <= now }
}

/// What the notifier does with the pending alerts.
struct LeaveNoticeChanges: Equatable, Sendable {
    /// New, or replacing the pending one with the same id (`leave_notice` schedule / update / post).
    var add: [LeaveNotice] = []
    /// Pending ids to cancel (`cancel`).
    var remove: [String] = []
    /// Delivered ids to take out of Notification Center (`remove_delivered`, the re-send on don).
    var removeDelivered: [String] = []
    /// What is pending once these are applied.
    var pending: [LeaveNotice] = []

    var isEmpty: Bool { add.isEmpty && remove.isEmpty && removeDelivered.isEmpty }

    /// L12: the same changes with every id outside `leave.` left out, so whatever is passed in, the notifier never touches
    /// the camera notice or any other notification of the app.
    var leaveOnly: LeaveNoticeChanges {
        LeaveNoticeChanges(add: add.filter { LeaveNotices.isLeave($0.id) }, remove: remove.filter(LeaveNotices.isLeave),
                           removeDelivered: removeDelivered.filter(LeaveNotices.isLeave), pending: pending)
    }
}

enum LeaveNotices {
    static let idPrefix = "leave."
    /// A pending alert is replaced when its time moves by this much (or its words or sound change).
    static let replaceMove: TimeInterval = 60
    /// Design §3: every leave alert is in the LEAVE category (no actions) and the "leave" thread.
    static let categoryId = "LEAVE"
    static let threadId = "leave"

    static func id(trip key: String, kind: LeaveCardKind) -> String { idPrefix + key + "." + kind.rawValue }

    /// One of leave-now's own alerts.
    static func isLeave(_ id: String) -> Bool { id.hasPrefix(idPrefix) && id.count > idPrefix.count }

    /// Leave alerts show as a banner with sound while Aster is in front; every other id keeps today's behaviour.
    static func presentsInForeground(id: String) -> Bool { isLeave(id) }

    /// L12: notification permission is asked once a launch, with Aster in front, while Time to leave is on and only when
    /// it was never asked (iOS shows its prompt once in any case).
    static func asksAuthorization(leaveNowOn: Bool, appActive: Bool, access: LeaveNotificationAccess?,
                                  askedThisLaunch: Bool) -> Bool {
        leaveNowOn && appActive && access == .notDetermined && !askedThisLaunch
    }

    /// L12: when the alert fires, as the calendar trigger matches it: the wall time to the second (rounded up, so it never
    /// lands before its time) with the zone, so it fires when its time comes even with Aster suspended. nil when it is due
    /// within a second: it posts at once, with no trigger.
    static func triggerComponents(fireAt: Date, now: Date, calendar: Calendar) -> DateComponents? {
        guard fireAt.timeIntervalSince(now) >= 1 else { return nil }
        let at = Date(timeIntervalSinceReferenceDate: fireAt.timeIntervalSinceReferenceDate.rounded(.up))
        var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: at)
        components.timeZone = calendar.timeZone
        return components
    }

    /// L12: leave alerts Notification Center still holds from before this launch (`systemIds`) that nothing wants any
    /// more: an event that moved or was cancelled while Aster was not running. With Time to leave off every one goes. A
    /// read that cannot be trusted (none yet, or a locked phone's empty one: design §6.3) settles nothing: nil, ask again
    /// next time. Otherwise every one the engine does not have pending goes, except the alerts of a trip still in the read
    /// whose plan is missing for now (`keptTrip`), as `diff` keeps them.
    static func stale(systemIds: Set<String>, pending: [LeaveNotice], active: Bool, trusted: Bool,
                      keptTrip: String?) -> [String]? {
        let ours = systemIds.filter(isLeave)
        guard active else { return ours.sorted() }
        guard trusted else { return nil }
        let wanted = Set(pending.map(\.id))
        let kept = keptTrip.map { idPrefix + $0 + "." }
        return ours.filter { id in !wanted.contains(id) && !(kept.map { id.hasPrefix($0) } ?? false) }.sorted()
    }

    /// The alerts wanted for `plan` at `now`, after `decision` (and `LeaveLedger.note` of it). `fixAt` is the latest fix
    /// (default: the plan's own).
    static func plan(_ plan: LeavePlan?, ledger: LeaveLedger, decision: LeavePushDecision, surface: LeaveSurface,
                     settings: LeaveSettings, now: Date, zone: TimeZone, uses24h: Bool, fixAt: Date? = nil) -> [LeaveNotice] {
        guard let plan, settings.active, settings.phoneAlert, surface.notificationsAllowed, !plan.trip.askOnly else { return [] }
        let t = ledger.trip(plan.trip.key)
        let allowance = min(LeaveTiming.alertsPerEvent - t.alerts, LeaveTiming.alertsPerDay - ledger.alertCount(at: now))
        guard allowance > 0 else { return [] }
        let sound = settings.phoneAlertSound && !surface.memoRecording && !plan.backToBack
        let fix = fixAt ?? plan.origin?.at
        var out: [LeaveNotice] = []

        // The follow-up (first: the newer word gets the last of the allowance). The one that went out, else the one the
        // policy routes now.
        let sent = [LeaveCardKind.change, .late, .now].first { t.delivered.contains($0) }
        if let k = sent ?? (decision.kind?.followUp == true ? decision.kind : nil), wanted(k, trip: t, stage: plan.stage) {
            let due = t.due[k.rawValue] ?? now
            var fire = due.addingTimeInterval(LeaveTiming.alertGrace)
            var held = false
            switch decision {
            case .phone(let d) where d == k:
                fire = now
            case .hold(let d, let until, _) where d == k:
                fire = max(fire, until.addingTimeInterval(LeaveTiming.alertAfterHold))
                held = true
            default:
                break
            }
            out.append(notice(k, plan: plan, trip: t, fireAt: max(fire, now), sound: sound, held: held, fixAt: fix, zone: zone,
                              uses24h: uses24h))
        }

        // The heads-up: scheduled ahead while the leave time is ahead, until delivered or seen. It waits the grace from the
        // heads-up time, or from when it first became due if that came later (a re-plan pulled the leave time in, the
        // first plan came late), so a card the lens or the resting frame can show still has the 20 s to claim it (A1).
        if wanted(.headsUp, trip: t, stage: plan.stage) {
            let headsUpAt = LeavePlanner.headsUpAt(plan, settings: settings)
            // The engine notes when it first became due before asking; a decision for it now is that moment otherwise.
            let due = t.due[LeaveCardKind.headsUp.rawValue] ?? (decision.kind == .headsUp ? now : headsUpAt)
            var fire = max(headsUpAt, due).addingTimeInterval(LeaveTiming.alertGrace)
            var held = false
            switch decision {
            case .hold(.headsUp, let until, _):
                fire = max(fire, until.addingTimeInterval(LeaveTiming.alertAfterHold))
                held = true
            case .phone(.headsUp):
                // The phone's own (no lens or resting frame to show the card): posted once the heads-up time + 20 s has
                // come, at once when it is already past; during a memo at once.
                fire = surface.memoRecording ? now : headsUpAt.addingTimeInterval(LeaveTiming.alertGrace)
            default:
                break
            }
            out.append(notice(.headsUp, plan: plan, trip: t, fireAt: max(fire, now), sound: sound, held: held, fixAt: fix,
                              zone: zone, uses24h: uses24h))
        }
        return Array(out.prefix(allowance))
    }

    /// A kind's alert is still wanted: its stage is current (for the heads-up: the leave time is ahead, or it is still owed
    /// at the leave time, critique A3), and it was neither delivered nor seen.
    private static func wanted(_ kind: LeaveCardKind, trip t: LeaveLedger.Trip, stage: LeaveStage) -> Bool {
        let current = kind == .headsUp
            ? (stage == .later || stage == .soon || stage == .headsUp || LeavePushPolicy.headsUpOwed(stage, trip: t))
            : LeavePushPolicy.stageAllows(kind, stage)
        return current && !t.notified.contains(kind) && !t.seen.contains(kind)
    }

    /// Delivered notifications to take out of Notification Center: the re-send on don puts that card on the lens (design
    /// §1.3).
    static func removeDelivered(for decision: LeavePushDecision, plan: LeavePlan, ledger: LeaveLedger) -> [String] {
        guard case .lens(let kind) = decision, ledger.trip(plan.trip.key).notified.contains(kind) else { return [] }
        return [id(trip: plan.trip.key, kind: kind)]
    }

    /// Adds and removals from `current` (pending, as the notifier left it) to `desired`. A current alert whose time has
    /// come has fired: it is no longer pending. `lockedEmpty`: the calendar read was a locked phone's empty one, so nothing
    /// is cancelled. `keepTrips`: trips still in the read whose plan is missing for now (no fix, no route); their alerts
    /// stay as they are.
    static func diff(current: [LeaveNotice], desired: [LeaveNotice], now: Date, lockedEmpty: Bool = false,
                     keepTrips: Set<String> = []) -> LeaveNoticeChanges {
        let live = current.filter { $0.fireAt > now }
        let wantedIds = Set(desired.map(\.id))
        var changes = LeaveNoticeChanges()
        for c in live where !wantedIds.contains(c.id) {
            if lockedEmpty || keepTrips.contains(c.tripKey) {
                changes.pending.append(c)
            } else {
                changes.remove.append(c.id)
            }
        }
        for d in desired {
            if let c = live.first(where: { $0.id == d.id }), !replaces(c, with: d) {
                changes.pending.append(c)
            } else {
                changes.add.append(d)
                changes.pending.append(d)
            }
        }
        return changes
    }

    /// A real change: new words or sound, a move of 1 min or more, or a hold pushing it later.
    private static func replaces(_ c: LeaveNotice, with d: LeaveNotice) -> Bool {
        if c.title != d.title || c.body != d.body || c.sound != d.sound || c.kind != d.kind { return true }
        if abs(d.fireAt.timeIntervalSince(c.fireAt)) >= replaceMove { return true }
        return d.held && d.fireAt > c.fireAt
    }

    // MARK: Words

    private static func notice(_ kind: LeaveCardKind, plan: LeavePlan, trip t: LeaveLedger.Trip, fireAt: Date, sound: Bool,
                               held: Bool, fixAt: Date?, zone: TimeZone, uses24h: Bool) -> LeaveNotice {
        LeaveNotice(id: id(trip: plan.trip.key, kind: kind), tripKey: plan.trip.key, kind: kind, fireAt: fireAt,
                    title: title(kind, plan: plan, zone: zone, uses24h: uses24h),
                    body: body(kind, plan: plan, trip: t, fireAt: fireAt, fixAt: fixAt, zone: zone, uses24h: uses24h),
                    sound: sound, leaveAt: plan.leaveAt, lineAlert: LeavePushPolicy.lineAlert(plan.statuses),
                    tripStart: plan.trip.start, held: held)
    }

    /// "Leave by 09:41" (critique B7: the clock, never only "in 5 min"); "Running late" once the leave time has gone.
    static func title(_ kind: LeaveCardKind, plan: LeavePlan, zone: TimeZone, uses24h: Bool) -> String {
        kind == .late ? "Running late" : "Leave by " + clock(plan.leaveAt, zone: zone, uses24h: uses24h)
    }

    /// "in 5 min · 10:00 ML lecture · 14 min walk", "Next: 10:00 Seminar · 10 min walk" (back-to-back), "4 min earlier ·
    /// Piccadilly: severe delays · 10:00 Seminar", "Arrive 10:06 for 10:00 ML lecture"; "· from 08:19" when the fix is
    /// older than 15 min when it fires.
    static func body(_ kind: LeaveCardKind, plan: LeavePlan, trip t: LeaveLedger.Trip, fireAt: Date, fixAt: Date?,
                     zone: TimeZone, uses24h: Bool) -> String {
        let event = eventTime(plan.trip, zone: zone, uses24h: uses24h) + " " + plan.trip.title
        let travel = travelPhrase(plan.route)
        let alert = LeavePushPolicy.firstAlert(plan.statuses)
        var parts: [String]
        switch kind {
        case .late:
            parts = ["Arrive " + clock(plan.etaArrive, zone: zone, uses24h: uses24h) + " for " + event]
        case .change:
            var reason: [String] = []
            if let shown = t.headsUpLeaveAt {
                let minutes = Int((shown.timeIntervalSince(plan.leaveAt) / 60).rounded())
                if minutes >= 1 { reason.append("\(minutes) min earlier") }
            }
            if let alert { reason.append(alert.lineName + ": " + alert.description.lowercased()) }
            parts = reason.isEmpty ? [event, travel] : reason + [event]
        case .now:
            parts = ["now", event, travel] + (alert.map { [$0.description.lowercased()] } ?? [])
        case .headsUp, .asked:
            if plan.backToBack {
                parts = ["Next: " + event, travel]
            } else {
                let minutes = Int((plan.leaveAt.timeIntervalSince(fireAt) / 60).rounded(.up))
                parts = [minutes >= 1 ? "in \(minutes) min" : "now", event, travel]
            }
            if let alert { parts.append(alert.description.lowercased()) }
        }
        if let fixAt, fireAt.timeIntervalSince(fixAt) > LeaveTiming.alertFixAgeShown {
            parts.append("from " + clock(fixAt, zone: zone, uses24h: uses24h))
        }
        return parts.joined(separator: " · ")
    }

    /// "14 min walk", "Piccadilly 26 min", "Bus 26, 18 min", "26 min by transit" (MapKit gives no legs).
    static func travelPhrase(_ route: LeaveRoute) -> String {
        let minutes = "\(route.travelMinutes) min"
        guard route.kind == .transit else { return minutes + " walk" }
        guard let ride = route.legs.first(where: { $0.mode != .walking }),
              let name = ride.lineName?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return minutes + " by transit" }
        if ride.mode == .bus { return (name.lowercased().hasPrefix("bus") ? name : "Bus " + name) + ", " + minutes }
        return name + " " + minutes
    }

    /// The phone's clock: "09:41" or "9:41am" (the lens's own formatter, so the alert and the card agree).
    static func clock(_ date: Date, zone: TimeZone, uses24h: Bool) -> String {
        context(zone: zone, uses24h: uses24h).clock(date)
    }

    /// The event's start as the lens shows it: "10:00", "10:00?" (hedged), "10:00 UK" (the timetable's own zone).
    static func eventTime(_ trip: LeaveTrip, zone: TimeZone, uses24h: Bool) -> String {
        context(zone: zone, uses24h: uses24h)
            .eventClock(LV2Event(title: "", start: trip.start, zoneId: trip.zoneId, zoneTag: trip.zoneTag), hedged: trip.hedged)
    }

    private static func context(zone: TimeZone, uses24h: Bool) -> LensV2Context {
        var c = LensV2Context()
        c.timeZone = zone
        c.uses24HourClock = uses24h
        return c
    }
}
