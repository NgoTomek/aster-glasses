// Wave 2 leave-now (docs/wave2/leave-now-design.md §2.3, §6.6 with its Critique A5, B8, C1, C3): the leave card's words.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). `LeaveCardBuilder` turns a plan into a `LensLeave` at a
// given moment. Times follow the phone's 12 / 24 h rule (`LensV2Context.clock`). N = ceil((leave time - now) / 60).
// The hero is at most 15 characters in either clock; the sub line comes as forms, longest first, and the screen shows the
// first that fits one body line. The card keeps the title and place (lens only); the summaries never do (A5).
// L11 adds `LeaveSettingsCopy` (design §8 with critique A5, B14, F3, G): the words of Settings › Personal › Time to leave,
// Developer › Leave-now and the Diagnostics row, on the phone only (never the lens, the model or a log).

import Foundation

enum LeaveCopy {
    /// The hero is at most this long (design §2.1).
    static let heroMaxCharacters = 15
    /// "Leave in N min" up to this N ("Leave in 15 min" is 15 characters); beyond it the clock.
    static let relativeMaxMinutes = 15
    /// Places and stop names are cut at a word to this many characters (design §2.3).
    static let shortNameMax = 14
    /// A TfL severity description is cut at a word to this many characters (design §6.6).
    static let statusMax = 24

    /// "09:41" (24 h) or "9:41am" (12 h), on the phone's zone.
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

    /// "Leave by 09:41", or "Leave 10:41am" when "Leave by …" would pass 15 characters (12 h, 10:00-12:59).
    static func absoluteHero(clock: String) -> String {
        let by = "Leave by " + clock
        return LensText.visibleLength(by) <= heroMaxCharacters ? by : "Leave " + clock
    }

    /// "Leave in N min" for N from 1 to 15, "Leave now" at or past the leave time, else the clock.
    static func leaveHero(minutes n: Int, clock: String) -> String {
        if n <= 0 { return "Leave now" }
        if n <= relativeMaxMinutes { return "Leave in \(n) min" }
        return absoluteHero(clock: clock)
    }

    /// The no-travel-time line (the asked card's sub).
    static func reasonText(_ reason: LeaveUnavailable) -> String {
        switch reason {
        case .locationOff: return "Location off for Aster"
        case .preciseOff: return "Precise location off"
        case .locationNotReady: return "Location not ready"
        case .placeNotFound: return "Place not found"
        case .noRoute: return "No route found"
        }
    }

    /// Cut at a word to `limit` characters, with no ellipsis ("King's Cross St. Pancras" -> "King's Cross"). A first word
    /// longer than the limit is cut with "…".
    static func shortName(_ text: String, limit: Int = shortNameMax) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let clean = words.joined(separator: " ")
        guard LensText.visibleLength(clean) > limit else { return clean }
        var kept = ""
        for w in words {
            let candidate = kept.isEmpty ? w : kept + " " + w
            guard LensText.visibleLength(candidate) <= limit else { break }
            kept = candidate
        }
        let dangling = CharacterSet(charactersIn: ",;:-–—·&/").union(.whitespaces)
        kept = kept.trimmingCharacters(in: dangling)
        return kept.isEmpty ? LensText.cutAtWord(clean, limit: limit).text : kept
    }

    /// The card's place: the first line, before the first comma, cut at a word to 14.
    static func placeName(_ name: String) -> String? {
        let firstLine = name.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let head = firstLine.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let short = shortName(head)
        return short.isEmpty ? nil : short
    }

    /// A stop as the card names it: " Underground Station" and " Rail Station" removed, cut at a word to 14.
    static func shortStop(_ name: String) -> String {
        var s = name.trimmingCharacters(in: .whitespaces)
        for suffix in [" Underground Station", " Rail Station", " DLR Station"]
        where s.lowercased().hasSuffix(suffix.lowercased()) {
            s = String(s.dropLast(suffix.count))
        }
        return shortName(s)
    }

    /// "Piccadilly", "Bus 26", "Elizabeth" (TfL's "Elizabeth line").
    static func lineName(_ name: String, mode: TransitMode) -> String {
        let n = name.trimmingCharacters(in: .whitespaces)
        if mode == .bus { return n.lowercased().hasPrefix("bus") ? n : "Bus " + n }
        if n.lowercased().hasSuffix(" line") { return String(n.dropLast(5)) }
        return n
    }

    /// The status row (critique C1): only when a route line is not on good service; the worst line, then "+N" for the
    /// others that are not. `shown` are the lines the row stands for (their checked times count, critique C3).
    static func statusRow(_ statuses: [LineStatus]) -> (text: String, alert: Bool, reason: String, shown: [LineStatus])? {
        let off = statuses.enumerated().filter { $0.element.level != .good }
        func rank(_ s: (offset: Int, element: LineStatus)) -> (LineStatus.Level, Int, Int) {
            (s.element.level, LineStatus.badness(s.element.severity), s.offset)
        }
        guard let worst = off.min(by: { rank($0) < rank($1) })?.element else { return nil }
        let reason = shortName(worst.description.lowercased(), limit: statusMax)
        var text = lineName(worst.lineName, mode: worst.mode) + ": " + reason
        if off.count > 1 { text += " +\(off.count - 1)" }
        return (text, worst.level == .alert, reason, off.map { $0.element })
    }

    /// "Platform 6 · King's Cross 09:35" (tube), "Stop F · 09:43" (bus), "Platform 2 · 09:37" (rail).
    static func platformRow(_ p: PlatformInfo, zone: TimeZone, uses24h: Bool) -> String {
        let time = clock(p.at, zone: zone, uses24h: uses24h)
        switch p.kind {
        case .tube:
            guard let stop = p.stopName.map(shortStop), !stop.isEmpty else { return p.platform + " · " + time }
            return p.platform + " · " + stop + " " + time
        case .bus:
            return "Stop " + p.platform + " · " + time
        case .rail:
            return p.platform + " · " + time
        }
    }

    /// The source row's name.
    static func providerName(_ provider: LeaveRoute.Provider) -> String {
        provider == .tfl ? "TfL" : "Apple Maps"
    }

    /// The travel phrases: the long form ("14 min walk", "Piccadilly 26 min", "Bus 26 · 18 min"), the short one ("14 min")
    /// and the forms that follow an absolute hero ("14 min walk" / "26 min · Piccadilly", then "14 min").
    static func travel(_ route: LeaveRoute) -> (long: String, short: String, far: [String]) {
        let mins = "\(route.travelMinutes) min"
        if route.kind == .walk { return (mins + " walk", mins, [mins + " walk", mins]) }
        guard let leg = route.legs.first(where: { $0.mode != .walking }), let name = leg.lineName, !name.isEmpty else {
            return (mins, mins, [mins])
        }
        let line = lineName(name, mode: leg.mode)
        let long = leg.mode == .bus ? line + " · " + mins : line + " " + mins
        return (long, mins, [mins + " · " + line, mins])
    }

    /// Forms without blanks or repeats, in order.
    static func forms(_ candidates: [String?]) -> [String] {
        var out: [String] = []
        for c in candidates {
            guard let c, !c.isEmpty, !out.contains(c) else { continue }
            out.append(c)
        }
        return out
    }
}

// MARK: - TfL severities (design §6.6, `/Line/Meta/Severity`)

extension LineStatus {
    enum Level: Int, Comparable, Sendable {
        /// Drawn with the warning glyph and never dropped.
        case alert = 0
        /// Shown without the glyph.
        case info
        /// Good service: no status row (critique C1).
        case good

        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    /// Alert: 1-7, 9, 11, 15-17, 20. Good: 10, 18. Information: 0, 8, 12-14, 19 and any code TfL adds later.
    static func level(_ severity: Int) -> Level {
        switch severity {
        case 1...7, 9, 11, 15...17, 20: return .alert
        case 10, 18: return .good
        default: return .info
        }
    }

    var level: Level { Self.level(severity) }

    /// Worse first within a level (the status row shows the worst line).
    static func badness(_ severity: Int) -> Int {
        let order = [20, 1, 16, 2, 4, 11, 5, 3, 6, 7, 15, 9, 17, 0, 8, 14, 12, 13, 19, 10, 18]
        return order.firstIndex(of: severity) ?? order.count
    }
}

// MARK: - The card

enum LeaveCardBuilder {
    /// The card for `kind` from `plan` at `now`. An asked card reads the plan's stage: on the way, there, late, now, more
    /// than 15 min away (the clock), else the heads-up copy. `movedFrom` is the leave time the heads-up showed (a change
    /// card says how much earlier).
    static func card(_ kind: LensLeave.Kind, plan: LeavePlan, now: Date, zone: TimeZone, uses24h: Bool,
                     movedFrom: Date? = nil) -> LensLeave {
        func t(_ d: Date) -> String { LeaveCopy.clock(d, zone: zone, uses24h: uses24h) }
        let leaveClock = t(plan.leaveAt)
        let by = "by " + leaveClock
        let n = Int((plan.leaveAt.timeIntervalSince(now) / 60).rounded(.up))
        let travel = LeaveCopy.travel(plan.route)
        let eventTime = LeaveCopy.eventTime(plan.trip, zone: zone, uses24h: uses24h)
        let status = LeaveCopy.statusRow(plan.statuses)
        let reason = status?.alert == true ? status?.reason : nil
        // Critique C3: the oldest checked time of everything the card shows.
        let checked = [plan.checkedAt, plan.route.checkedAt] + (status?.shown.map(\.checkedAt) ?? [])
            + [plan.platform?.checkedAt].compactMap { $0 }
        var card = LensLeave(kind: kind, hero: "", sub: [], eventTime: eventTime, title: plan.trip.title,
                             place: LeaveCopy.placeName(plan.place.name), status: status?.text, statusAlert: status?.alert ?? false,
                             platform: plan.platform.map { LeaveCopy.platformRow($0, zone: zone, uses24h: uses24h) },
                             source: LeaveCopy.providerName(plan.route.provider) + " · " + t(checked.min() ?? plan.checkedAt),
                             leaveClock: leaveClock, leaveAt: plan.leaveAt, summaryTail: by)
        let absolute = LeaveCopy.absoluteHero(clock: leaveClock)
        let shape = form(kind, stage: plan.stage, minutes: n)

        switch shape {
        case .headsUp:
            card.hero = LeaveCopy.leaveHero(minutes: n, clock: leaveClock)
            card.sub = card.hero == absolute ? travel.far
                : LeaveCopy.forms([by + " · " + travel.long, by + " · " + travel.short, by])
            if card.hero == absolute { card.summaryTail = travel.far.first ?? by }
        case .now:
            card.hero = "Leave now"
            let target = "for " + eventTime
            card.sub = LeaveCopy.forms([target + " · " + travel.long, target + " · " + travel.short, target])
        case .late:
            let arrive = "arrive " + t(plan.etaArrive)
            let lateBy = plan.lateMinutes > 0 ? plan.lateMinutes
                : max(0, Int((plan.etaArrive.timeIntervalSince(plan.trip.start) / 60).rounded(.up)))
            let late = lateBy > 0 ? "\(lateBy) min late" : nil
            card.hero = "Running late"
            card.sub = LeaveCopy.forms([late.flatMap { l in reason.map { l + " · " + $0 } }, late.map { arrive + " · " + $0 },
                                        arrive, late])
            card.leaveClock = nil
            card.summaryTail = arrive
        case .change:
            let moved = movedFrom.map { Int(($0.timeIntervalSince(plan.leaveAt) / 60).rounded()) } ?? 0
            let earlier = moved >= 1 ? "\(moved) min earlier" : nil
            card.hero = LeaveCopy.leaveHero(minutes: n, clock: leaveClock)
            card.sub = LeaveCopy.forms([earlier.flatMap { e in reason.map { e + " · " + $0 } },
                                        reason.map { $0 + " · " + by } ?? earlier.map { $0 + " · " + by },
                                        reason.map { $0 + " · " + leaveClock } ?? earlier.map { $0 + " · " + leaveClock }, by])
            let why = LeaveCopy.forms([earlier.flatMap { e in reason.map { e + " · " + $0 } }, reason ?? earlier])
            card.reshowSub = why.isEmpty ? travel.far : why
        case .far:
            card.hero = absolute
            card.sub = travel.far
            card.summaryTail = travel.far.first ?? by
        case .underway:
            let left = Int((plan.etaArrive.timeIntervalSince(now) / 60).rounded(.up))
            card.hero = "Arrive " + t(plan.etaArrive)
            card.sub = [left >= 1 ? "\(left) min left" : "arriving now"]
            card.leaveClock = nil
            card.summaryTail = "arrive " + t(plan.etaArrive)
        case .there:
            card.hero = "You're there"
            card.sub = ["for " + eventTime]
            card.leaveClock = nil
            card.summaryTail = "for " + eventTime
        }

        // Critique B8: a relative hero ("Leave in 5 min", "Leave now") is rebuilt as the clock for a re-show; on the way the
        // minutes left are ("6 min left" comes back as "for 10:00").
        if card.leaveClock != nil, card.hero != absolute {
            card.reshowHero = absolute
            card.reshowSub = card.reshowSub ?? travel.far
        } else if shape == .underway {
            card.reshowSub = ["for " + eventTime]
        } else {
            card.reshowSub = nil
        }
        return card
    }

    /// The asked card when there is no travel time ("No travel time" / "Location off for Aster" / "10:00 ML lecture").
    static func unknownCard(reason: LeaveUnavailable, trip: LeaveTrip, zone: TimeZone, uses24h: Bool) -> LensLeave {
        let text = LeaveCopy.reasonText(reason)
        return LensLeave(kind: .asked, hero: "No travel time", sub: [text],
                         eventTime: LeaveCopy.eventTime(trip, zone: zone, uses24h: uses24h), title: trip.title, summaryTail: text)
    }

    private enum Form { case headsUp, now, late, change, far, underway, there }

    private static func form(_ kind: LensLeave.Kind, stage: LeaveStage, minutes n: Int) -> Form {
        switch kind {
        case .headsUp: return .headsUp
        case .now: return .now
        case .late: return .late
        case .change: return .change
        case .asked:
            switch stage {
            case .underway: return .underway
            case .there: return .there
            case .late, .gone: return .late
            case .now: return .now
            case .later, .soon, .headsUp: return n > LeaveCopy.relativeMaxMinutes ? .far : .headsUp
            }
        }
    }
}

// MARK: - Time to leave's phone screens (L11; design §8 with critique A5, B14, F3, G)

/// The notification permission as the status rows show it (AppModel reads UNUserNotificationCenter's settings).
enum LeaveNotificationAccess: Equatable, Sendable {
    case notDetermined
    case denied
    /// Allowed (or provisional). `timeSensitive`: Time Sensitive is on for Aster, so a Focus lets a leave alert through.
    case allowed(timeSensitive: Bool)
}

/// What a status row offers. Each is a tap on the screen, so the app is in front; AppModel.leaveAsk checks it again.
enum LeaveStatusAction: String, Equatable, Sendable, CaseIterable {
    /// Location never asked: While using.
    case allowLocation = "allow_location"
    /// While using: the upgrade to Always (iOS shows it once).
    case allowAlways = "allow_always"
    /// Critique G: precise off, the one-time full accuracy before iOS Settings.
    case allowPreciseOnce = "allow_precise_once"
    /// Calendar never asked: the calendar card's own ask (LensCalendarSource.requestAccessForAsk).
    case allowCalendar = "allow_calendar"
    /// Notifications never asked.
    case allowNotifications = "allow_notifications"
    case openSettings = "open_settings"
}

/// One row of the status section: what it is, its value, whether that is as it should be, and what the row offers.
struct LeaveStatusRow: Equatable, Sendable {
    var title: String
    var value: String
    var ok: Bool
    var actions: [LeaveStatusAction]
}

/// One of the phone's calendars, as EventKit gives it (AppModel maps the EKCalendar). Titles stay on the phone.
struct LeaveCalendarInfo: Equatable, Sendable {
    var id: String
    var title: String
    var isBirthday: Bool
    var isSubscribed: Bool
}

/// One switch in the Calendars picker (critique B14).
struct LeaveCalendarChoice: Equatable, Sendable, Identifiable {
    var id: String
    var title: String
    var included: Bool
}

/// What saving the pasted TfL key did (Developer › Leave-now).
enum LeaveKeyOutcome: Equatable, Sendable {
    case saved, removed, malformed, failed
}

/// Every phone string of Time to leave: Settings › Personal › Time to leave (design §8, with critique F3: Heads-up and Walk
/// up to are Developer's), Developer › Leave-now and the Diagnostics row. On the phone only: none of it reaches the lens, the
/// model or a log. The Developer and Diagnostics lines carry codes, numbers and times, never a title, a place or where he is.
enum LeaveSettingsCopy {
    // MARK: Settings › Personal

    static let rowTitle = "Time to leave"

    /// The row's value (design §8): "On · walk ≤ 20 min · TfL", "On · walk", "Off" (the developer switch off is off too).
    static func summary(_ x: ExperienceSettings) -> String {
        let s = LeaveSettings(x)
        guard s.active else { return "Off" }
        let tfl = s.tfl ? " · TfL" : ""
        switch s.mode {
        case .walk: return "On · walk"
        case .auto: return "On · walk \u{2264} \(s.walkMaxMinutes) min" + tfl
        case .transit: return "On · public transport" + tfl
        }
    }

    // MARK: The screen

    static let toggleTitle = "Time to leave"
    /// LN-4 as built (landing, 26 Oct): the change follow-up is the one second card or alert for an event, so the two
    /// footers name it (§8's text said "one card" and "one alert"). LN-5 (the final check): the card replaces the phone's
    /// alert only while he is clearly using the glasses, so the alert is not "instead" (§8's word).
    static let toggleFooter = "Aster checks travel time to your next event with a place and puts one card on the lens a few "
        + "minutes before you need to go, and " + secondCard + ". If the glasses aren\u{2019}t showing Aster, or you "
        + "aren\u{2019}t using them, your phone gets the alert. You can also ask \u{201C}When should I leave?\u{201D}"
    /// When a second card, or a second alert, comes for the same event (LeavePushPolicy.due's change follow-up): any TfL
    /// alert on a route line (a closure, a suspension or reduced service as much as a delay), or a leave time 3 or more
    /// minutes earlier.
    static let secondCard = "a second only if your line is disrupted or you need to leave 3 or more minutes earlier"
    static let developerSwitchOff = "It is off in Developer settings for now."
    static let modeTitle = "How you travel"
    /// Founder decision LN-1 is this one switch: off, Apple Maps only.
    static let tflTitle = "Tube and bus times (TfL)"
    static let tflFooter = "In London, routes and line status come from TfL. Your location goes to TfL rounded to about 100 m, "
        + "with your next event\u{2019}s place and when you need to be there. Off: Apple Maps only."
    static let earlyTitle = "Arrive early by"
    static let earlyChoices = [0, 2, 5, 10]
    static let campusTitle = "Campus or workplace"
    static let campusPlaceholder = "e.g. your university"
    static let campusFooter = "Helps find timetable rooms like \u{201C}Bush House 2.01\u{201D}."
    static let calendarsTitle = "Calendars"
    /// The timetable counts only while Memory is on: Memory off empties its reader (MemoryVault.lockDown).
    static let calendarsFooter = "Events in the calendars left on can get a leave card. Birthdays and holiday calendars never "
        + "do; your timetable in Memory counts while Memory is on."
    static let calendarsNeedAccess = "Allow calendar access under Status to choose calendars."
    /// LN-5: the alert comes unless he is clearly wearing and using the glasses, in the toggle footer's words.
    static let phoneAlertTitle = "Phone alert when the glasses aren\u{2019}t showing Aster or you aren\u{2019}t using them"
    static let soundTitle = "Sound"
    static let alertFooter = "One Time Sensitive alert, and " + secondCard + ". It makes no sound with Sound off, while you "
        + "record a memo or while you\u{2019}re in another event."
    static let statusTitle = "Status"
    static let nextTitle = "Next"
    static let clearPlaces = "Clear saved places"
    static let placesCleared = "Saved places cleared"
    /// TfL's open-data terms ask for this attribution (critique G; THIRD_PARTY_NOTICES.md).
    static let attribution = "Powered by TfL Open Data"

    /// "None", "5 min".
    static func early(_ minutes: Int) -> String { minutes == 0 ? "None" : "\(minutes) min" }

    /// A picker's choices with the stored value kept among them, so the picker always shows what is in effect.
    static func choices(_ base: [Int], keeping current: Int) -> [Int] { Array(Set(base + [current])).sorted() }

    // MARK: Status (design §8)

    /// Location: "Always · Precise"; While using offers Always once (iOS shows the upgrade once, then only iOS Settings
    /// can change it); precise off offers the one-time full accuracy before iOS Settings (critique G).
    static func locationRow(auth: LocationAuth, precise: Bool, alwaysAsked: Bool) -> LeaveStatusRow {
        let title = "Location"
        switch auth {
        case .notDetermined:
            return LeaveStatusRow(title: title, value: "Not asked yet", ok: false, actions: [.allowLocation])
        case .denied, .restricted:
            return LeaveStatusRow(title: title, value: "Off", ok: false, actions: [.openSettings])
        case .whenInUse, .always:
            guard precise else {
                return LeaveStatusRow(title: title, value: "Precise off", ok: false, actions: [.allowPreciseOnce, .openSettings])
            }
            guard auth == .whenInUse else { return LeaveStatusRow(title: title, value: "Always · Precise", ok: true, actions: []) }
            return LeaveStatusRow(title: title, value: "While using: alerts may use an older travel time", ok: false,
                                  actions: [alwaysAsked ? .openSettings : .allowAlways])
        }
    }

    /// Calendar, read through UpcomingSource's store (critique B14).
    static func calendarRow(_ access: CalendarAccess) -> LeaveStatusRow {
        let title = "Calendar"
        switch access {
        case .full: return LeaveStatusRow(title: title, value: "Allowed", ok: true, actions: [])
        case .undetermined: return LeaveStatusRow(title: title, value: "Not asked yet", ok: false, actions: [.allowCalendar])
        case .denied, .restricted, .writeOnly:
            return LeaveStatusRow(title: title, value: "Not allowed", ok: false, actions: [.openSettings])
        }
    }

    /// Notifications (nil: not read yet).
    static func notificationsRow(_ access: LeaveNotificationAccess?) -> LeaveStatusRow {
        let title = "Notifications"
        switch access {
        case nil:
            return LeaveStatusRow(title: title, value: "Checking\u{2026}", ok: true, actions: [])
        case .allowed(true)?:
            return LeaveStatusRow(title: title, value: "Allowed · Time Sensitive", ok: true, actions: [])
        case .allowed(false)?:
            return LeaveStatusRow(title: title, value: "Allowed, not Time Sensitive", ok: false, actions: [.openSettings])
        case .denied?:
            return LeaveStatusRow(title: title, value: "Off", ok: false, actions: [.openSettings])
        case .notDetermined?:
            return LeaveStatusRow(title: title, value: "Not asked yet", ok: false, actions: [.allowNotifications])
        }
    }

    static func actionTitle(_ action: LeaveStatusAction) -> String {
        switch action {
        case .allowLocation: return "Allow location"
        case .allowAlways: return "Allow always"
        case .allowPreciseOnce: return "Allow precise location once"
        case .allowCalendar: return "Allow calendar"
        case .allowNotifications: return "Allow notifications"
        case .openSettings: return "Open iOS Settings"
        }
    }

    /// "10:00 ML lecture · leave 09:41 · 14 min walk · checked 09:35", "Nothing with a place in the next 4 hours".
    static func nextLine(_ status: LeaveStatusSnapshot) -> String {
        guard status.active else { return "Time to leave is off" }
        if let next = status.next { return next }
        return status.evaluatedAt == nil ? "Not checked yet" : LeaveShell.nothingAhead
    }

    // MARK: Calendars (critique B14)

    /// Every calendar but Birthdays and holiday subscriptions (those never count), sorted by title; a subscribed timetable
    /// stays in.
    static func calendarChoices(_ calendars: [LeaveCalendarInfo], excluded: [String]) -> [LeaveCalendarChoice] {
        calendars
            .filter { !$0.isBirthday && !LeaveShell.isHolidayCalendar(title: $0.title, subscribed: $0.isSubscribed) }
            .sorted { a, b in
                let order = a.title.localizedCaseInsensitiveCompare(b.title)
                return order == .orderedSame ? a.id < b.id : order == .orderedAscending
            }
            .map { LeaveCalendarChoice(id: $0.id, title: $0.title.isEmpty ? "Calendar" : $0.title, included: !excluded.contains($0.id)) }
    }

    /// The excluded calendar ids after switching one on or off.
    static func excluded(_ current: [String], id: String, included: Bool) -> [String] {
        if included { return current.filter { $0 != id } }
        return current.contains(id) ? current : current + [id]
    }

    // MARK: Developer › Leave-now

    static let developerTitle = "Leave-now"
    static let killSwitchTitle = "Time to leave (developer switch)"
    static let searchShortcutTitle = "Answer leave searches from the phone"
    static let idleCardsTitle = "Leave cards on the resting lens frame"
    static let lensReplacesAlertTitle = "Lens card replaces the phone alert (engaged only)"
    static let remindTitle = "Remind me again at leave time"
    static let headsUpTitle = "Heads-up"
    static let headsUpChoices = [2, 5, 10]
    static let walkTitle = "Walk up to"
    static let walkChoices = [10, 15, 20, 30]
    static let keyTitle = "TfL key"
    static let keyPlaceholder = "Paste a free TfL key"
    static let keySave = "Save key"
    static let keyRemove = "Remove key"
    static let checkNow = "Check now"
    static let checking = "Checking\u{2026}"
    static let resetBudget = "Reset today\u{2019}s budget"
    static let budgetReset = "Today\u{2019}s budget starts again"
    static let developerFooter = "Heads-up and Walk up to (Auto only) apply from the next check. A TfL key from TfL\u{2019}s API "
        + "portal is kept in this iPhone\u{2019}s Keychain and goes only to TfL with its requests; it is never shown again "
        + "or logged. Without one, TfL is asked anonymously. Check now shows codes only. Reset today\u{2019}s budget lets "
        + "cards and alerts that went out today go out again. Resting-frame cards only change what a resting lens that is "
        + "already on shows. Not tested on glasses."

    static func headsUp(_ minutes: Int) -> String { "\(minutes) min before" }
    static func walk(_ minutes: Int) -> String { "\(minutes) min" }

    /// L11 review: Developer › Leave-now's switches and the leave flags that have no switch yet (L16, P1b and P2 add
    /// theirs; L14 added the resting-frame cards'), by the short name Settings' "Developer settings changed" note uses
    /// (AppModel.developerOverrides).
    static var developerFlags: [(name: String, key: WritableKeyPath<ExperienceSettings, Bool>)] { [
        ("leave developer switch", \.flagLeaveNow),
        ("leave search shortcut", \.flagLeaveSearchShortcut),
        ("lens card replaces leave alert", \.flagLeaveLensReplacesAlert),
        ("leave reminder at leave time", \.leaveRemindAtLeaveTime),
        ("leave resting cards", \.flagLeaveIdleCards),
        ("leave background checks", \.flagLeaveBackground),
        ("leave window tracking", \.flagLeaveWindowTracking),
        ("leave platforms", \.flagLeavePlatform),
    ] }

    /// The developer-side leave settings that differ from their defaults, Heads-up and Walk up to included, for
    /// AppModel.developerOverrides (Developer mode only hides them, so Settings says they still apply). Numbers only.
    /// The TfL key (LN-7) is left out on purpose, although the server, which Reset developer settings keeps too, is listed:
    /// it is a Keychain item, not a setting, so listing it would read the Keychain each time Settings draws the note; with
    /// or without it TfL gives the same answers (a key only raises TfL's limit from 50 requests a minute to 500); and
    /// Reset developer settings never removes it (Developer › Leave-now's key row shows whether one is saved and removes it).
    static func developerOverrides(_ x: ExperienceSettings) -> [String] {
        let d = ExperienceSettings()
        var out = developerFlags.filter { x[keyPath: $0.key] != d[keyPath: $0.key] }
            .map { $0.name + (x[keyPath: $0.key] ? " on" : " off") }
        if x.leaveHeadsUpMinutes != d.leaveHeadsUpMinutes { out.append("leave heads-up \(x.leaveHeadsUpMinutes) min") }
        if x.leaveWalkMaxMinutes != d.leaveWalkMaxMinutes { out.append("leave walk up to \(x.leaveWalkMaxMinutes) min") }
        return out
    }

    /// AppModel.resetDeveloperSettings: the same settings back to their defaults. His own on Settings › Time to leave (the
    /// switch, how he travels, TfL, arrive early, campus, calendars, the phone alert and its sound) stay as he set them.
    static func resetDeveloper(_ x: inout ExperienceSettings) {
        let d = ExperienceSettings()
        for flag in developerFlags { x[keyPath: flag.key] = d[keyPath: flag.key] }
        x.leaveHeadsUpMinutes = d.leaveHeadsUpMinutes
        x.leaveWalkMaxMinutes = d.leaveWalkMaxMinutes
    }

    /// Blank removes the key; a malformed one changes nothing (TfLWire.appKey's rule: 8 to 64 letters and digits).
    static func keyOutcome(raw: String, stored: Bool) -> LeaveKeyOutcome {
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return stored ? .removed : .failed }
        guard TfLWire.appKey(raw) != nil else { return .malformed }
        return stored ? .saved : .failed
    }

    /// Never the key itself.
    static func keyMessage(_ outcome: LeaveKeyOutcome) -> String {
        switch outcome {
        case .saved: return "Saved in this iPhone\u{2019}s Keychain."
        case .removed: return "Key removed: TfL is asked without one."
        case .malformed: return "That doesn\u{2019}t look like a TfL key (8 to 64 letters and digits). Nothing changed."
        case .failed: return "The Keychain didn\u{2019}t take it. Nothing changed."
        }
    }

    static func keyStatus(saved: Bool) -> String {
        saved ? "Saved: up to 500 requests a minute" : "None: anonymous, up to 50 requests a minute"
    }

    /// Check now's answer: "stage soon · mapkit_walk · 14 min · leave in 6 min · checked 12 s ago", "unavailable
    /// location_off", "no trip ahead", "not checked yet". The checked age is the oldest of what the plan states (C3).
    static func checkCodes(plan: LeavePlan?, unavailable: LeaveUnavailable?, trip: LeaveTrip?, evaluatedAt: Date?,
                           now: Date) -> String {
        guard evaluatedAt != nil else { return "not checked yet" }
        if let plan {
            let leaveIn = Int((plan.leaveAt.timeIntervalSince(now) / 60).rounded(.up))
            let age = max(0, Int(now.timeIntervalSince(LeaveContext.checkedAt(plan))))
            return "stage \(plan.stage.rawValue) · \(plan.route.provider.rawValue) · \(plan.route.travelMinutes) min · "
                + "leave in \(leaveIn) min · checked \(age) s ago"
        }
        if let unavailable { return "unavailable " + unavailable.rawValue }
        return trip == nil ? "no trip ahead" : "no plan"
    }

    // MARK: Diagnostics (design §7.3)

    /// "On · location when_in_use, precise · notifications allowed, time sensitive · leave 09:41 · 14 min walk · checked
    /// 09:35 · 1 alert pending". The plan part names no event (`LeaveStatusSnapshot.plan`, not `next`).
    static func diagnostics(_ status: LeaveStatusSnapshot, notifications: LeaveNotificationAccess?) -> String {
        var location = "location " + status.location.rawValue
        if status.location.allowed { location += status.precise ? ", precise" : ", precise off" }
        let alerts: String
        switch notifications {
        case nil: alerts = "notifications not read"
        case .allowed(true)?: alerts = "notifications allowed, time sensitive"
        case .allowed(false)?: alerts = "notifications allowed"
        case .denied?: alerts = "notifications off"
        case .notDetermined?: alerts = "notifications not asked"
        }
        let plan = status.plan ?? status.unavailable.map { "no travel time: " + $0.rawValue }
            ?? (status.evaluatedAt == nil ? "not checked yet" : "nothing ahead")
        let pending = "\(status.pendingAlerts) alert" + (status.pendingAlerts == 1 ? "" : "s") + " pending"
        return [status.active ? "On" : "Off", location, alerts, plan, pending].joined(separator: " · ")
    }
}
