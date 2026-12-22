// Wave 2 leave-now L5 (docs/wave2/leave-now-design.md §6.8, Appendix B, critique A1-A3, B3, B4, B6, D1, D2): the push
// policy and the per-event ledger.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). No UserNotifications, CoreLocation or Lens type here: the
// shell (L10/L12) presents the card, schedules the notices and reports back through the ledger's `record…` calls.
//
// - `LeavePushPolicy.decide` turns a plan into one decision: none, lens(kind), resting(kind), hold(kind, until, why) or
//   phone(kind). One heads-up per event, then at most one follow-up: the change (the leave time 3 min or more earlier, or
//   a route line turned to an alert) by default; "Running late" and "Leave now" only with "Remind me again at leave time"
//   (D1). The hold table of A3: a busy floor waits up to 30 s, then the lens; a busy lens up to 60 s, then the phone; a
//   recording memo goes to the phone at once (silently: LeaveNotices). A heads-up that became due is still owed at the
//   leave time itself, so a wait that runs past it ends the same way. Not worn, no lens, cards off: the phone.
// - `cancelsAlert` is A1: a lens card replaces the phone alert only when he is clearly engaged (donned, the lens
//   available, he spoke, pinched or donned in the last 20 s or the mic is open with keep-awake), and only with
//   flagLeaveLensReplacesAlert on. Otherwise the card goes up AND the alert still fires. L14: `restingCancelsAlert` is
//   the same rule for the resting frame's card, where no conversation's lens or mic can be read: donned, and he donned,
//   pinched or spoke in the last 20 s.
// - `LeaveLedger` is what has gone out, per event (hashed trip keys) and per local day: lens cards 2 per event and 6 a day,
//   alerts 2 per event and 6 a day; cards he asks for are never counted. Only "done" dismisses (A2, plan issue 12). The
//   shared ProactiveLedger (Glasses/Logic) is asked too: 8 unprompted cards a day across the features.
//
// No title, place or coordinate is kept or logged here. Every constant is [HW]-unmeasured. Nothing here is
// hardware-verified.

import Foundation

/// A leave card's kind. It mirrors the lens card's `LensLeave.Kind` raw value for raw value, so the policy and the notices
/// need no Lens type; the shell maps one to the other by raw value.
enum LeaveCardKind: String, Codable, CaseIterable, Sendable {
    /// A few minutes before the leave time.
    case headsUp = "heads_up"
    /// "Leave now" at the leave time (behind "Remind me again at leave time", D1).
    case now
    /// "Running late" (behind "Remind me again at leave time", D1).
    case late
    /// The leave time moved 3 min or more earlier, or a route line turned to an alert.
    case change
    /// He asked ("When should I leave?"): never pushed, never counted.
    case asked

    /// Pushed unprompted, so counted and alerted. `asked` never is.
    var proactive: Bool { self != .asked }
    /// One of the follow-ups: at most one per event.
    var followUp: Bool { self == .change || self == .late || self == .now }
}

/// Why a card waits (critique A3), for `leave_card.why`.
enum LeaveHoldReason: String, Equatable, Sendable {
    /// Hearing, thinking, speaking, connecting, looking, a pending create, a delivery or an active response (B13).
    case floor
    /// Another card went up less than 15 s ago.
    case freshCard = "fresh_card"
    /// Steps, a checklist, a paged list, a picture, choices, an offer, the work banner, a look, a setup frame.
    case lensBusy = "lens_busy"
}

/// Why nothing goes out, for `leave_card.why`.
enum LeaveQuiet: String, Equatable, Sendable {
    /// Time to leave (or the kill switch) is off.
    case off
    /// No located trip ahead.
    case noTrip = "no_trip"
    /// No travel time (no plan).
    case unavailable
    /// Critique B4: an occurrence in doubt is answered when asked, never pushed.
    case askOnly = "ask_only"
    /// No card is due now.
    case notDue = "not_due"
    /// No lens for it, and the phone alert is off or not allowed.
    case alertsOff = "alerts_off"
    /// No lens for it, and the alert budget is spent.
    case budget
}

/// What to do with the plan's card right now (design §6.8).
enum LeavePushDecision: Equatable, Sendable {
    case none(LeaveQuiet)
    /// Put the card on the conversation's lens now (the proactive path: never restarts a dismissed lens, A2).
    case lens(LeaveCardKind)
    /// Show it as the resting frame's variant (L14). It counts only once the mirror confirms the send.
    case resting(LeaveCardKind)
    /// Wait until `until` (the floor, a fresh card, a busy lens); the pending alert moves past it (A3).
    case hold(LeaveCardKind, until: Date, why: LeaveHoldReason)
    /// The phone alert (the scheduled one fires, or one posts now).
    case phone(LeaveCardKind)

    var kind: LeaveCardKind? {
        switch self {
        case .none: return nil
        case .lens(let k), .resting(let k), .hold(let k, _, _), .phone(let k): return k
        }
    }

    /// `leave_card.decision`.
    var code: String {
        switch self {
        case .none: return "none"
        case .lens: return "lens"
        case .resting: return "resting"
        case .hold: return "hold"
        case .phone: return "phone"
        }
    }

    /// `leave_card.why` (codes only).
    var why: String? {
        switch self {
        case .none(let q): return q.rawValue
        case .hold(_, _, let w): return w.rawValue
        default: return nil
        }
    }
}

// MARK: - What the send did (L12)

/// Why a proactive leave card did not go up (`leave_card.reason`, codes only).
enum LeaveNotPresented: String, Equatable, Sendable {
    /// Critique A2: the wearer dismissed the lens. It is never restarted for a card he did not ask for, and the stage is
    /// declined: the rest of it is the phone's.
    case dismissed
    /// "Hide the lens", sticky until he shows it.
    case hidden
    /// Settings "Show cards: Off" (voice only): no card.
    case cardsOff = "cards_off"
    /// Lost, idle or starting: no display that takes it now.
    case lensOff = "lens_off"
    /// No conversation on the lens, or one whose voice state takes no card.
    case noConversation = "no_conversation"
    /// Probe item 6 holds the lens.
    case probe
    /// A memo records: the phone, at once and silently (critique A3).
    case memo
    /// The caller's own last check at the send said no (the lens path's `stillWanted`). Leave-now passes none, so its
    /// cards never end here; the mapping is total for the briefs that will.
    case notWanted = "not_wanted"
    /// The send itself failed.
    case failed
}

/// What the conversation did with a proactive leave card (critique A2, B13).
enum LeavePresentResult: Equatable, Sendable {
    /// On the lens (a good send, not a seen card: critique A1).
    case sent(cardId: String)
    /// The floor or the lens was busy at the send: it waits as the hold table says.
    case held(LeaveHoldReason)
    case notSent(LeaveNotPresented)

    /// The lens's proactive send path, as the controller acts on it.
    init(_ outcome: LensProactiveOutcome) {
        switch outcome {
        case .sent(let id): self = .sent(cardId: id)
        case .busy: self = .held(.lensBusy)
        case .noConversation: self = .notSent(.noConversation)
        case .notWanted: self = .notSent(.notWanted)
        case .failed: self = .notSent(.failed)
        case .notAvailable(.dismissed): self = .notSent(.dismissed)
        case .notAvailable(.hidden): self = .notSent(.hidden)
        case .notAvailable(.cardsOff): self = .notSent(.cardsOff)
        case .notAvailable: self = .notSent(.lensOff)
        }
    }

    var sent: Bool {
        if case .sent = self { return true }
        return false
    }

    /// `leave_card.reason`: why it did not go up (nil when it did).
    var reason: String? {
        switch self {
        case .sent: return nil
        case .held(let why): return why.rawValue
        case .notSent(let why): return why.rawValue
        }
    }
}

extension LeavePushPolicy {
    /// L12, critique A2 ("a dismiss counts as declined for that stage"): the card that comes due while he has the
    /// conversation's lens dismissed. Its stage is then declined (`LeaveLedger.lensDismissed`): no lens card for it in this
    /// stage, the re-send on don included, whatever the lens does next; its alert stays. nil: the lens is not dismissed,
    /// nothing is due, or that stage is declined already.
    static func declinedByDismissedLens(_ plan: LeavePlan, trip t: LeaveLedger.Trip, surface s: LeaveSurface,
                                        settings: LeaveSettings, walking: Bool, now: Date) -> LeaveCardKind? {
        guard s.lensDismissed, settings.active, !plan.trip.askOnly,
              let kind = due(plan, trip: t, settings: settings, walking: walking, now: now), !t.declined.contains(kind) else {
            return nil
        }
        return kind
    }
}

extension LeaveLedger {
    /// What a proactive send did (L12). A card that went up is counted (`recordLens`), and with `engaged` (critique A1:
    /// `LeavePushPolicy.cancelsAlert` at the send) its stage is seen, so its alert goes. A lens the wearer dismissed
    /// declines the stage (A2: the rest of it is the phone's, the alert stays). Anything else changes nothing: the next
    /// decision sees the lens and the floor as they are then.
    mutating func record(_ result: LeavePresentResult, kind: LeaveCardKind, plan: LeavePlan, at now: Date, engaged: Bool) {
        switch result {
        case .sent: recordLens(kind, plan: plan, at: now, engaged: engaged)
        case .notSent(.dismissed): lensDismissed(kind, plan: plan)
        case .held, .notSent: break
        }
    }
}

// MARK: - The ledger

/// What went out, per event and per local day (design §6.11: `aster.leave.ledger.v1`, hashed trip keys and counts, today
/// and tomorrow only).
struct LeaveLedger: Codable, Equatable, Sendable {
    static let defaultsKey = "aster.leave.ledger.v1"
    /// The only lens clear that dismisses (LensController's `.cardCleared` reasons; plan issue 12).
    static let doneReason = "done"

    /// One event (keyed by its trip key, a hash; never a title).
    struct Trip: Codable, Equatable, Sendable {
        /// The local day of the event's start: the ledger keeps today's and tomorrow's.
        var day = ""
        /// Proactive lens cards sent for it.
        var lensCards = 0
        /// Alerts delivered for it.
        var alerts = 0
        /// Kinds that went up on the lens.
        var shown: Set<LeaveCardKind> = []
        /// Kinds delivered to the phone.
        var notified: Set<LeaveCardKind> = []
        /// Kinds he has seen: sent while he was engaged (A1), or Done. Their alerts are not needed.
        var seen: Set<LeaveCardKind> = []
        /// Kinds the lens may not show again in their stage: Done, or the wearer dismissed the lens (A2).
        var declined: Set<LeaveCardKind> = []
        /// Done on one of its cards: no "Leave now".
        var dismissed = false
        /// The leave time the heads-up showed (the change rule compares with it).
        var headsUpLeaveAt: Date?
        /// A route line was already on an alert at the heads-up (so it cannot "turn").
        var headsUpLineAlert = false
        /// The last card for it, lens or phone, asked included (the 90 s gap before "Leave now").
        var lastCardAt: Date?
        /// A card went up on the lens after its own alert: the re-send on don (design §1.3), once per card.
        var refired = false
        /// When each kind first became due (kind raw value): holds are timed from it, and a follow-up's alert fires 20 s
        /// after it.
        var due: [String: Date] = [:]
        /// When each kind was first offered to the resting frame: unconfirmed after 20 s, it is the phone's.
        var restingSince: [String: Date] = [:]

        /// Kinds that went out, on the lens or the phone.
        var delivered: Set<LeaveCardKind> { shown.union(notified) }
    }

    /// The local day of the day counts.
    private(set) var day: String?
    private(set) var lensToday = 0
    private(set) var alertsToday = 0
    private(set) var trips: [String: Trip] = [:]
    /// The phone's zone: days are local and reset at midnight. Not persisted.
    var zone: TimeZone = .current

    private enum CodingKeys: String, CodingKey {
        case day, lensToday, alertsToday, trips
    }

    init(zone: TimeZone = .current) {
        self.zone = zone
    }

    /// The event's entry (an empty one when nothing went out for it).
    func trip(_ key: String) -> Trip { trips[key] ?? Trip() }

    var tripKeys: [String] { trips.keys.sorted() }

    private func localDay(_ date: Date) -> String { LocalDay.of(date, in: zone).iso }

    /// Proactive lens cards on the local day of `now`.
    func lensCount(at now: Date) -> Int { day == localDay(now) ? lensToday : 0 }

    /// Alerts delivered on the local day of `now`.
    func alertCount(at now: Date) -> Int { day == localDay(now) ? alertsToday : 0 }

    /// A new local day resets the day counts and keeps only today's and tomorrow's events. Never goes back a day.
    mutating func roll(to now: Date) {
        let today = LocalDay.of(now, in: zone)
        if let day, today.iso < day { return }
        if day != today.iso {
            day = today.iso
            lensToday = 0
            alertsToday = 0
        }
        let tomorrow = today.adding(days: 1).iso
        trips = trips.filter { $0.value.day >= today.iso && $0.value.day <= tomorrow }
    }

    private func entry(_ key: String, start: Date) -> Trip {
        trips[key] ?? Trip(day: localDay(start))
    }

    /// A leave card reached the lens (a good send, or the resting frame's confirmed send). `engaged` is
    /// `LeavePushPolicy.cancelsAlert` at the send: the stage is then seen and its alert goes. An asked card is never
    /// counted; it only keeps "Leave now" 90 s away.
    mutating func recordLens(_ kind: LeaveCardKind, plan: LeavePlan, at now: Date, engaged: Bool) {
        roll(to: now)
        let key = plan.trip.key
        var t = entry(key, start: plan.trip.start)
        t.lastCardAt = max(t.lastCardAt ?? now, now)
        guard kind.proactive else {
            trips[key] = t
            return
        }
        if t.notified.contains(kind) { t.refired = true }
        t.shown.insert(kind)
        t.lensCards += 1
        if day == localDay(now) { lensToday += 1 }
        if engaged { t.seen.insert(kind) }
        if kind == .headsUp {
            t.headsUpLeaveAt = plan.leaveAt
            t.headsUpLineAlert = LeavePushPolicy.lineAlert(plan.statuses)
        }
        trips[key] = t
    }

    /// An alert was delivered (the engine sees a pending notice whose time has come). Counted once per kind and event, so
    /// seeing it again on a later round changes nothing.
    mutating func recordAlert(_ notice: LeaveNotice) {
        guard notice.kind.proactive else { return }
        roll(to: notice.fireAt)
        var t = entry(notice.tripKey, start: notice.tripStart)
        guard !t.notified.contains(notice.kind) else { return }
        t.notified.insert(notice.kind)
        t.alerts += 1
        if day == localDay(notice.fireAt) { alertsToday += 1 }
        t.lastCardAt = max(t.lastCardAt ?? notice.fireAt, notice.fireAt)
        if notice.kind == .headsUp, t.headsUpLeaveAt == nil {
            t.headsUpLeaveAt = notice.leaveAt
            t.headsUpLineAlert = notice.lineAlert
        }
        trips[notice.tripKey] = t
    }

    /// A leave card left the lens. Only "done" is the wearer dismissing it: the stage is seen (its alert goes) and
    /// declined (no further lens card in it), and "Leave now" is off for the event. "replaced", "stale", "new_topic" and
    /// "hide" leave everything as it was. Returns whether it counted.
    @discardableResult
    mutating func dismissed(_ kind: LeaveCardKind, trip key: String, reason: String) -> Bool {
        guard reason == Self.doneReason, kind.proactive, var t = trips[key] else { return false }
        t.dismissed = true
        t.seen.insert(kind)
        t.declined.insert(kind)
        trips[key] = t
        return true
    }

    /// L14: Talk from the resting frame's leave card. He has just seen it (critique B8), so the stage is seen and its alert
    /// goes; the stage stays open (a follow-up and "Leave now" are still allowed). Applying it again changes nothing.
    mutating func seenOnLens(_ kind: LeaveCardKind, trip key: String) {
        guard kind.proactive, var t = trips[key] else { return }
        t.seen.insert(kind)
        trips[key] = t
    }

    /// Critique A2: the proactive send found the lens dismissed by the wearer and did not restart it. The rest of the
    /// stage goes to the phone; the alert stays.
    mutating func lensDismissed(_ kind: LeaveCardKind, plan: LeavePlan) {
        guard kind.proactive else { return }
        var t = entry(plan.trip.key, start: plan.trip.start)
        t.declined.insert(kind)
        trips[plan.trip.key] = t
    }

    /// The engine notes each decision: when a kind first became due, and when it was first offered to the resting frame.
    mutating func note(_ decision: LeavePushDecision, plan: LeavePlan, at now: Date) {
        guard let kind = decision.kind, kind.proactive else { return }
        var t = entry(plan.trip.key, start: plan.trip.start)
        if t.due[kind.rawValue] == nil { t.due[kind.rawValue] = now }
        if case .resting = decision, t.restingSince[kind.rawValue] == nil { t.restingSince[kind.rawValue] = now }
        trips[plan.trip.key] = t
    }

    // MARK: Persistence

    static func load(from defaults: UserDefaults, zone: TimeZone = .current) -> LeaveLedger {
        guard let data = defaults.data(forKey: defaultsKey),
              var ledger = try? JSONDecoder().decode(LeaveLedger.self, from: data) else { return LeaveLedger(zone: zone) }
        ledger.zone = zone
        return ledger
    }

    func save(to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

// MARK: - The policy

enum LeavePushPolicy {
    /// TfL severities drawn as an alert (design §6.6, `/Line/Meta/Severity`): 1-7, 9, 11, 15-17, 20. Good is 10 and 18;
    /// the rest is information.
    static let alertSeverities: Set<Int> = [1, 2, 3, 4, 5, 6, 7, 9, 11, 15, 16, 17, 20]
    /// "Running late" needs the arrival 3 min or more after the start (design §6.8).
    static let lateCardMinMinutes = 3

    /// A route line is on an alert.
    static func lineAlert(_ statuses: [LineStatus]) -> Bool {
        statuses.contains { alertSeverities.contains($0.severity) }
    }

    /// The first route line on an alert (route order).
    static func firstAlert(_ statuses: [LineStatus]) -> LineStatus? {
        statuses.first { alertSeverities.contains($0.severity) }
    }

    /// Critique A1: clearly engaged. Donned (never "unknown"), the lens `.available`, and he spoke, pinched or donned in
    /// the last 20 s, or the mic is open with keep-awake running.
    static func engaged(_ s: LeaveSurface) -> Bool {
        guard s.donned, s.lensAvailable else { return false }
        if s.micOpenKeepAwake { return true }
        guard let age = s.lastActivityAge else { return false }
        return age <= LeaveTiming.engagedWindow
    }

    /// A lens card sent now replaces the phone alert (critique A1, flagLeaveLensReplacesAlert).
    static func cancelsAlert(_ s: LeaveSurface, settings: LeaveSettings) -> Bool {
        settings.lensReplacesAlert && engaged(s)
    }

    /// L14, critique A1 on the resting frame: a leave card that the resting `Mic off · Talk` frame confirmed replaces the
    /// phone alert only when he donned the glasses (never "unknown") and donned, pinched or spoke in the last 20 s. Outside
    /// a conversation there is no `.available` lens or open mic to read, and the display sleeps after about 25 s, so an
    /// older don leaves the alert to fire as well. Only with flagLeaveLensReplacesAlert.
    static func restingCancelsAlert(_ s: LeaveSurface, settings: LeaveSettings) -> Bool {
        guard settings.lensReplacesAlert, s.donned, let age = s.lastActivityAge else { return false }
        return age <= LeaveTiming.engagedWindow
    }

    /// The decision for the plan's card at `now` (design §6.8 with critique A1-A3, B3, B4, D1, D2). `walking`: walking for 2
    /// of the last 3 minutes (`LeavePlanner.isWalking`), which holds back only "Leave now".
    static func decide(_ plan: LeavePlan, ledger: LeaveLedger, surface s: LeaveSurface, settings: LeaveSettings,
                       proactive: ProactiveLedger, walking: Bool = false, now: Date) -> LeavePushDecision {
        guard settings.active else { return .none(.off) }
        guard !plan.trip.askOnly else { return .none(.askOnly) }
        let t = ledger.trip(plan.trip.key)
        if let kind = due(plan, trip: t, settings: settings, walking: walking, now: now) {
            return route(kind, plan: plan, trip: t, ledger: ledger, surface: s, settings: settings, proactive: proactive, now: now)
        }
        if let kind = refire(plan, trip: t, ledger: ledger, surface: s, proactive: proactive, now: now) {
            return .lens(kind)
        }
        return .none(.notDue)
    }

    /// The card due now, if any: the heads-up once; then at most one follow-up, change before late before now.
    static func due(_ plan: LeavePlan, trip t: LeaveLedger.Trip, settings: LeaveSettings, walking: Bool, now: Date)
        -> LeaveCardKind? {
        guard plan.stage == .headsUp || plan.stage == .now || plan.stage == .late else { return nil }
        let delivered = t.delivered
        if delivered.isEmpty {
            // First sight: the heads-up while the leave time is ahead; past it, straight to now or late (with D1's setting).
            // A heads-up still owed at the leave time keeps its turn and its wait (critique A3).
            if plan.stage == .headsUp || headsUpOwed(plan.stage, trip: t) { return .headsUp }
            return leaveTimeCard(plan, trip: t, settings: settings, walking: walking, now: now)
        }
        // Follow-ups come after a heads-up; a first card past the leave time stands alone. One per event; none for a hedged
        // timetable time (critique B4).
        guard delivered.contains(.headsUp), !delivered.contains(where: \.followUp), !plan.trip.hedged else { return nil }
        if let shown = t.headsUpLeaveAt, shown.timeIntervalSince(plan.leaveAt) >= LeaveTiming.changeMinMove { return .change }
        if !t.headsUpLineAlert, lineAlert(plan.statuses) { return .change }
        return leaveTimeCard(plan, trip: t, settings: settings, walking: walking, now: now)
    }

    /// Critique A3: a heads-up that became due before the leave time (held, offered to the resting frame or routed to the
    /// phone) is still owed at the leave time itself (`now`). So a wait that runs past the leave time ends as the hold table
    /// says, on the lens after a busy floor and on the phone after a busy lens or an unconfirmed resting card, and its alert
    /// stays wanted (LeaveNotices). Running late, on the way, there or gone, it is not.
    static func headsUpOwed(_ stage: LeaveStage, trip t: LeaveLedger.Trip) -> Bool {
        stage == .now && t.due[LeaveCardKind.headsUp.rawValue] != nil
    }

    /// "Running late" and "Leave now": only with "Remind me again at leave time" (critique D1).
    private static func leaveTimeCard(_ plan: LeavePlan, trip t: LeaveLedger.Trip, settings: LeaveSettings, walking: Bool,
                                      now: Date) -> LeaveCardKind? {
        guard settings.remindAtLeaveTime, !plan.trip.hedged else { return nil }
        switch plan.stage {
        case .late:
            return plan.lateMinutes >= lateCardMinMinutes ? .late : nil
        case .now:
            guard plan.route.travelSeconds >= LeaveTiming.nowCardMinTravel, !t.dismissed, !walking else { return nil }
            if let last = t.lastCardAt, now.timeIntervalSince(last) < LeaveTiming.followUpGap { return nil }
            return .now
        default:
            return nil
        }
    }

    /// Where the due card goes (design §6.8 order with critique A3's hold table).
    private static func route(_ kind: LeaveCardKind, plan: LeavePlan, trip t: LeaveLedger.Trip, ledger: LeaveLedger,
                              surface s: LeaveSurface, settings: LeaveSettings, proactive: ProactiveLedger,
                              now: Date) -> LeavePushDecision {
        let since = t.due[kind.rawValue] ?? now
        let phone: LeavePushDecision = alertAllowed(kind, trip: t, ledger: ledger, surface: s, settings: settings, now: now)
            ? .phone(kind) : .none(settings.phoneAlert && s.notificationsAllowed ? .budget : .alertsOff)
        // A recording memo: the phone at once, silently (A3).
        if s.memoRecording { return phone }
        let lensOK = lensAllowed(kind, trip: t, ledger: ledger, proactive: proactive, now: now)
        if s.conversationLensUp, s.worn, lensOK {
            if s.lensBusy != nil {
                let until = since.addingTimeInterval(LeaveTiming.busyLensHold)
                return now < until ? .hold(kind, until: until, why: .lensBusy) : phone
            }
            if s.floorBusy {
                let until = since.addingTimeInterval(LeaveTiming.floorHold)
                return now < until ? .hold(kind, until: until, why: .floor) : .lens(kind)
            }
            if let age = s.freshCardAge, age < LeaveTiming.freshCardHold {
                let until = min(since.addingTimeInterval(LeaveTiming.freshCardHold),
                                now.addingTimeInterval(LeaveTiming.freshCardHold - age))
                if now < until { return .hold(kind, until: until, why: .freshCard) }
            }
            return .lens(kind)
        }
        if !s.conversationLensUp, s.restingWanted, settings.idleCards, lensOK {
            let offered = t.restingSince[kind.rawValue] ?? now
            if now < offered.addingTimeInterval(LeaveTiming.restingConfirm) { return .resting(kind) }
        }
        return phone
    }

    /// The phone may take this kind: alerts on and allowed, not already delivered or seen, within 2 per event and 6 a day.
    static func alertAllowed(_ kind: LeaveCardKind, trip t: LeaveLedger.Trip, ledger: LeaveLedger, surface s: LeaveSurface,
                             settings: LeaveSettings, now: Date) -> Bool {
        settings.phoneAlert && s.notificationsAllowed && kind.proactive && !t.notified.contains(kind) && !t.seen.contains(kind)
            && t.alerts < LeaveTiming.alertsPerEvent && ledger.alertCount(at: now) < LeaveTiming.alertsPerDay
    }

    /// The lens may take this kind: not declined in its stage, within 2 per event and 6 a day, and admitted by the shared
    /// ProactiveLedger as a time-critical leave card.
    static func lensAllowed(_ kind: LeaveCardKind, trip t: LeaveLedger.Trip, ledger: LeaveLedger, proactive: ProactiveLedger,
                            now: Date) -> Bool {
        kind.proactive && !t.declined.contains(kind) && t.lensCards < LeaveTiming.lensCardsPerEvent
            && ledger.lensCount(at: now) < LeaveTiming.lensCardsPerDay
            && proactive.admit(kind: .leave, at: now, timeCritical: true) == .admitted
    }

    /// The stages a kind's card belongs to.
    static func stageAllows(_ kind: LeaveCardKind, _ stage: LeaveStage) -> Bool {
        switch kind {
        case .headsUp: return stage == .headsUp
        case .change: return stage == .headsUp || stage == .now || stage == .late
        case .now: return stage == .now
        case .late: return stage == .late
        case .asked: return false
        }
    }

    /// Design §1.3, re-send on don: the event's latest card went only to the phone, its stage is still current, and the
    /// conversation's lens is up, worn and free. Once per card (once it is on the lens it is not re-sent), within the
    /// event's 2 lens cards; never over a busy floor or lens (a later tick may try).
    private static func refire(_ plan: LeavePlan, trip t: LeaveLedger.Trip, ledger: LeaveLedger, surface s: LeaveSurface,
                               proactive: ProactiveLedger, now: Date) -> LeaveCardKind? {
        guard s.conversationLensUp, s.worn, !s.memoRecording, !s.floorBusy, s.lensBusy == nil,
              (s.freshCardAge ?? .infinity) >= LeaveTiming.freshCardHold else { return nil }
        let delivered = t.delivered
        let latest = [LeaveCardKind.change, .late, .now].first { delivered.contains($0) }
            ?? (delivered.contains(.headsUp) ? .headsUp : nil)
        guard let kind = latest, t.notified.contains(kind), !t.shown.contains(kind), !t.seen.contains(kind),
              !t.declined.contains(kind), stageAllows(kind, plan.stage),
              lensAllowed(kind, trip: t, ledger: ledger, proactive: proactive, now: now) else { return nil }
        return kind
    }
}
