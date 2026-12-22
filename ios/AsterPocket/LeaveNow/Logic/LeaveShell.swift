// Wave 2 leave-now L10 (docs/wave2/leave-now-design.md §6.1, §6.2, §6.4, §6.10, §6.11, §8, critique B5, B14, G): the
// shell's own rules, pure.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). LeaveNowController (LeaveNow/, app-only) is the imperative
// shell around LeaveEngine; the decisions it makes by itself live here, so they are tested hostless:
// - `LeaveStatusSnapshot` and `LeaveShell.statusLines`: what Settings › Time to leave and Diagnostics show (design §8:
//   "10:00 ML lecture · leave 09:41 · 14 min walk · checked 09:35", or "Nothing with a place in the next 4 hours"). The
//   phone's own screens only; never logged.
// - `LeaveConversationGate` (critique G): a conversation start is latency-critical, so no leave network tick runs while
//   it connects; ticks wait for the first audio or 3 s after the connection. A start owes a tick only when the plan is
//   more than 5 min old (design §6.2). The 3 s lift opens the gate only for its own connection.
// - Places (design §6.4, critique B5): the search region, a result's acceptance (the token overlap and 10 km from the fix
//   or the campus, never beyond 30 km of the region's centre), and the cache's key and its 30-day, 200-place book.
// - Location (design §6.10, §6.11): the access the engine reads, the asks (When In Use first, then Always), the last fix
//   kept 30 min at most, the motion minutes, the accuracy bucket the probe log gets.
// - The calendar mirror's small rules (critique B14): holiday subscriptions, a structured location's first line.
//
// No title, place or coordinate is logged from here. Nothing here is hardware-verified.

import Foundation

// MARK: - Status (design §8)

/// What Settings › Personal › Time to leave and Diagnostics show. On the phone only; never logged.
struct LeaveStatusSnapshot: Equatable, Sendable {
    /// Time to leave and the developer kill switch are both on.
    var active = false
    var location: LocationAuth = .notDetermined
    var precise = false
    var calendar: CalendarAccess = .undetermined
    /// "10:00 ML lecture · leave 09:41 · 14 min walk · checked 09:35"; "Nothing with a place in the next 4 hours".
    var next: String?
    /// The plan part alone: "leave 09:41 · 14 min walk · checked 09:35"; nil without a plan.
    var plan: String?
    var stage: LeaveStage?
    var unavailable: LeaveUnavailable?
    /// The oldest check of what the plan states (critique C3).
    var checkedAt: Date?
    /// When the engine last ran.
    var evaluatedAt: Date?
    /// Alerts scheduled and not yet fired (L12's notifier).
    var pendingAlerts = 0
}

// MARK: - Critique G: the conversation gate

/// No leave network tick while a conversation connects; then none until the first audio or 3 s after the connection. A
/// cold start whose plan is more than 5 min old owes one tick, which runs when the gate lifts (design §6.2).
struct LeaveConversationGate: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case none
        /// Run a tick now.
        case tick(LeaveTrigger)
        /// Lift the gate at this time (`release`), unless the first audio comes sooner.
        case tickAt(Date)
    }

    /// A call is being set up (cold Talk or a rotation).
    private(set) var connecting = false
    /// When the call connected; the gate lifts 3 s later or at the first audio.
    private(set) var connectedAt: Date?
    /// The start's tick is owed.
    private(set) var owed = false
    /// A tick that came due while the gate was down (the first one is kept).
    private(set) var held: LeaveTrigger?

    init() {}

    /// No leave network tick may run at `now`.
    func blocks(at now: Date) -> Bool {
        if connecting { return true }
        guard let connectedAt else { return false }
        return now < connectedAt.addingTimeInterval(LeaveTiming.afterConnect)
    }

    /// When the gate lifts by itself (nil while connecting, or when it is up).
    var liftsAt: Date? { connectedAt.map { $0.addingTimeInterval(LeaveTiming.afterConnect) } }

    /// The voice state changed. `wasCold`: AppModel's (the previous state was off or ended). `planAge`: seconds since the
    /// engine last ran (nil: never).
    mutating func voiceChanged(_ voice: VoiceState, wasCold: Bool, now: Date, planAge: Double?) -> Action {
        let stale = planAge.map { $0 > LeaveTiming.conversationPlanAge } ?? true
        switch voice {
        case .connecting:
            if wasCold && stale { owed = true }
            connecting = true
            connectedAt = nil
            return .none
        case .off, .ended, .offline:
            // No call to protect: whatever waited runs now.
            guard connecting || connectedAt != nil || owed || held != nil else { return .none }
            return release(now: now)
        default:
            if connecting || (wasCold && connectedAt == nil) {
                // Connected (or a start that never showed Connecting).
                if !connecting && wasCold && stale { owed = true }
                connecting = false
                connectedAt = now
                if case .speaking = voice { return release(now: now) }   // the first audio
                return owed || held != nil ? .tickAt(now.addingTimeInterval(LeaveTiming.afterConnect)) : .none
            }
            if connectedAt != nil, case .speaking = voice { return release(now: now) }
            return .none
        }
    }

    /// A tick asked for while the gate is down waits for it to lift; returns when that will be, once known.
    mutating func hold(_ trigger: LeaveTrigger, now: Date) -> Action {
        if held == nil { held = trigger }
        guard !connecting, let lifts = liftsAt, lifts > now else { return .none }
        return .tickAt(lifts)
    }

    /// The gate lifts (3 s after the connection, the first audio, or no call after all): the owed or held tick runs once.
    mutating func release(now: Date) -> Action {
        let action: Action = owed ? .tick(.conversationStarted) : (held.map { .tick($0) } ?? .none)
        connecting = false
        connectedAt = nil
        owed = false
        held = nil
        return action
    }

    /// The 3 s lift's timer came due (`tickAt`): the gate lifts only when no call is connecting and this connection's 3 s
    /// have passed. A timer left from an earlier connection (a rotation that starts connecting within its 3 s) does nothing.
    mutating func lift(now: Date) -> Action {
        guard !connecting, let lifts = liftsAt, now >= lifts else { return .none }
        return release(now: now)
    }
}

// MARK: - Places (design §6.4, critique B5)

/// One MKLocalSearch or CLGeocoder answer as plain values (the shell maps the map items).
struct LeavePlaceCandidate: Equatable, Sendable {
    var name: String?
    /// The address in one line, as the map item gives it.
    var address: String?
    var coordinate: LeaveCoordinate
}

/// The place cache's contents (design §6.11): the normalised query to the place, 30 days and 200 places at most. The
/// shell keeps it in Application Support/LeaveNow/places.json.
struct LeavePlaceBook: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var place: LeavePlace
        var savedAt: Date
    }

    static let maxAge = Double(LeaveTiming.placeCacheDays) * 86_400
    static let capacity = LeaveTiming.placeCacheMax

    private(set) var entries: [String: Entry] = [:]

    init() {}

    var count: Int { entries.count }

    /// The place found for `query` within the last 30 days.
    func place(for query: String, now: Date) -> LeavePlace? {
        guard let entry = entries[LeaveShell.placeKey(query)], now.timeIntervalSince(entry.savedAt) <= Self.maxAge else { return nil }
        return entry.place
    }

    /// Keeps `place` for `query`: expired places go first, then the oldest past 200.
    mutating func save(_ place: LeavePlace, for query: String, now: Date) {
        let key = LeaveShell.placeKey(query)
        guard !key.isEmpty else { return }
        entries = entries.filter { now.timeIntervalSince($0.value.savedAt) <= Self.maxAge }
        entries[key] = Entry(place: place, savedAt: now)
        while entries.count > Self.capacity,
              let oldest = entries.min(by: { ($0.value.savedAt, $0.key) < ($1.value.savedAt, $1.key) })?.key {
            entries[oldest] = nil
        }
    }
}

// MARK: - Location (design §6.10)

/// The location permission leave-now asks for, with the app in front.
enum LeaveLocationAsk: String, Equatable, Sendable {
    case whenInUse = "when_in_use"
    case always
}

// MARK: - The rules

enum LeaveShell {
    /// "Nothing with a place in the next 4 hours" (design §8).
    static let nothingAhead = "Nothing with a place in the next 4 hours"

    /// The status lines: `next` ("10:00 ML lecture · leave 09:41 · 14 min walk · checked 09:35") and the plan part. The
    /// clock follows the phone's 12 / 24 h rule; the checked time is the oldest of what the plan states (critique C3).
    static func statusLines(plan: LeavePlan?, unavailable: LeaveUnavailable?, trip: LeaveTrip?, zone: TimeZone,
                            uses24h: Bool) -> (next: String, plan: String?) {
        guard let trip = plan?.trip ?? trip else { return (nothingAhead, nil) }
        let event = LeaveNotices.eventTime(trip, zone: zone, uses24h: uses24h) + " " + trip.title
        guard let plan else {
            let why = unavailable.map { "no travel time: " + LeaveContext.reason($0) } ?? "no travel time"
            return (event + " · " + why, nil)
        }
        func clock(_ date: Date) -> String { LeaveNotices.clock(date, zone: zone, uses24h: uses24h) }
        let travel = LeaveNotices.travelPhrase(plan.route)
        let alert = LeavePushPolicy.lineAlert(plan.statuses) ? LeaveContext.status(plan) : nil
        let checked = "checked " + clock(LeaveContext.checkedAt(plan))
        let parts: [String?]
        switch plan.stage {
        case .later, .soon, .headsUp, .now:
            parts = ["leave " + clock(plan.leaveAt), travel, alert, checked]
        case .late:
            parts = ["late", "arrive " + clock(plan.etaArrive), travel, alert, checked]
        case .underway:
            parts = ["on the way", "arrive " + clock(plan.etaArrive), alert, checked]
        case .there:
            parts = ["there"]
        case .gone:
            return (event + " · over", nil)
        }
        let line = parts.compactMap { $0 }.joined(separator: " · ")
        return (event + " · " + line, line)
    }

    // MARK: Places

    /// Central London: the search region's last resort (design §6.4).
    static let centralLondon = LeaveCoordinate(51.5074, -0.1278)
    /// The search region's span, in degrees.
    static let searchSpanDegrees = 0.25

    /// The search region's centre: the fix, else the campus, else central London.
    static func searchCenter(fix: LeaveCoordinate?, campus: LeaveCoordinate?) -> LeaveCoordinate {
        fix ?? campus ?? centralLondon
    }

    /// The first candidate within 30 km of the region's centre that passes critique B5 (its name or address shares the
    /// place's tokens, Jaccard 0.5 or more, and it lies within 10 km of the fix or the campus). Its own name is the place's
    /// name; without one, the query's words. nil: none (the caller says "not found" only when it had anchors to judge by).
    static func pick(_ candidates: [LeavePlaceCandidate], query: LeavePlaceQuery, center: LeaveCoordinate,
                     anchors: [LeaveCoordinate], source: LeavePlace.Source) -> LeavePlace? {
        for c in candidates where c.coordinate.distance(to: center) <= LeaveTiming.placeSanityRadius {
            guard LeaveTrips.acceptsSearchResult(match: query.match, name: c.name, address: c.address, at: c.coordinate,
                                                 near: anchors) else { continue }
            let name = (c.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return LeavePlace(coordinate: c.coordinate, name: name.isEmpty ? query.match : name, source: source)
        }
        return nil
    }

    /// The place cache's key: lower case, accents folded, every run of other characters one space.
    static func placeKey(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
                                  locale: Locale(identifier: "en_GB"))
        var words: [String] = []
        var current = ""
        for ch in folded {
            if ch.isLetter || ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty { words.append(current) }
        return words.joined(separator: " ")
    }

    // MARK: Location

    /// The engine's view of location: precise off means no walking plan (design §6.10).
    static func locationAccess(auth: LocationAuth, precise: Bool) -> LeaveLocationAccess {
        guard auth.allowed else { return .off }
        return precise ? .allowed : .preciseOff
    }

    /// What to ask with the app in front (design §6.10): When In Use first, then Always (once a launch; iOS shows the
    /// upgrade on its own timing). Nothing while Time to leave is off, and never over a refusal (Settings links iOS
    /// Settings instead).
    static func locationAsk(active: Bool, auth: LocationAuth, askedAlways: Bool) -> LeaveLocationAsk? {
        guard active else { return nil }
        switch auth {
        case .notDetermined: return .whenInUse
        case .whenInUse: return askedAlways ? nil : .always
        case .always, .denied, .restricted: return nil
        }
    }

    /// Design §6.11: his location stays in memory only as the last fix, 30 min or younger.
    static let fixKeptFor: Double = 30 * 60

    /// The last fix while it may be kept at `now`; nil once it is older than 30 min.
    static func keptFix(_ fix: LeaveFix?, now: Date) -> LeaveFix? {
        guard let fix, now.timeIntervalSince(fix.at) <= fixKeptFor else { return nil }
        return fix
    }

    /// One CoreLocation reading as a fix: nil when its horizontal accuracy is negative (not valid) or it is off the globe.
    static func fix(latitude: Double, longitude: Double, accuracy: Double, at: Date) -> LeaveFix? {
        guard accuracy >= 0, (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        return LeaveFix(coordinate: LeaveCoordinate(latitude, longitude), accuracy: accuracy, at: at)
    }

    /// `leave_fix.acc`: ≤ 50, ≤ 100, ≤ 300 or more metres (design §9), never the fix.
    static func accuracyBucket(_ metres: Double) -> String {
        if metres <= 50 { return "50" }
        if metres <= 100 { return "100" }
        if metres <= 300 { return "300" }
        return "more"
    }

    /// One motion coprocessor reading as the planner's activity: driving, then cycling, running, walking, still.
    static func activity(stationary: Bool, walking: Bool, running: Bool, cycling: Bool, automotive: Bool) -> LeaveActivity {
        if automotive { return .automotive }
        if cycling { return .cycling }
        if running { return .running }
        if walking { return .walking }
        if stationary { return .stationary }
        return .unknown
    }

    /// The last minutes' main activity, oldest first: the reading in effect in the middle of each minute (`unknown` before
    /// the first one).
    static func motionMinutes(_ samples: [(start: Date, activity: LeaveActivity)], now: Date,
                              minutes: Int = LeaveTiming.motionMinutesWindow) -> [LeaveActivity] {
        let sorted = samples.sorted { $0.start < $1.start }
        return (0..<max(0, minutes)).reversed().map { k in
            let middle = now.addingTimeInterval(-(Double(k) + 0.5) * 60)
            return sorted.last(where: { $0.start <= middle })?.activity ?? .unknown
        }
    }

    // MARK: The calendar mirror (critique B14)

    /// A subscribed holiday calendar ("UK Holidays"): left out by default. Other subscriptions (a timetable ICS) stay in.
    static func isHolidayCalendar(title: String?, subscribed: Bool) -> Bool {
        subscribed && (title ?? "").lowercased().contains("holiday")
    }

    /// A structured location title's first line, trimmed; nil when empty.
    static func firstLine(_ text: String?) -> String? {
        guard let line = text?.split(whereSeparator: \.isNewline).first else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - The card he asks for

extension LeaveAskedCard {
    /// The lens card's kind for an ask (critique B11): never pushed, never counted, never "mention it only if asked". It
    /// mirrors `LensLeave.Kind.asked` by raw value, like LeaveCardKind; the conversation maps it when it builds the card.
    var kind: LeaveCardKind { .asked }
}
