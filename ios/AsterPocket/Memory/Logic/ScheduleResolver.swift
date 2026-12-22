// Patch M5 schedule resolver (docs/memory-import-m5/SPEC.md rev 2 §2.4, §4.4, §5.1, §5.3; BUILD_PLAN P3, owner R).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Answers next / now / day / free / week / find over the
// active schedule sets plus the phone calendar, and builds the lens event list. It matches
// `docs/memory-import-m5/fixtures/reference_resolver.py` on `scenarios.json` (T1, `M5ScheduleResolverTests`).
//
// Rules (SPEC §5.1):
// - expansion in each set's own zone: wall-clock "HH:MM" on each local date -> an instant with the Gregorian calendar of
//   that zone, so DST is right (T3);
// - validity `validFrom`…`validTo` inclusive; `exceptDates` remove whole days;
// - weeks through `week1Monday` when anchored; unanchored -> every week, hedged (`check: weeks`);
// - `dateRanges` restrict an entry to those ranges; `dates` make an entry occur on those dates only;
// - cycles: with `anchorMonday`, slot = (weeks since the anchor + anchorSlot) mod length; without, every slot occurs,
//   hedged (`check: cycle`);
// - hidden groups are skipped; a week-only override set (validity <= 7 days) replaces the regular sets' entries with
//   the same weekday and title inside its range (SPEC §4.6 rule 6);
// - calendar merge: an event within ±5 min of a timetable occurrence with title Jaccard >= 0.6 is that occurrence (the
//   timetable copy is kept, `inCalendar`); all-day events head a day list and never become "next";
// - ranking (the reference's sort key): all-day first, then start, then source (timetable / booking before calendar on
//   weekdays, calendar first at weekends), then title, then location;
// - hedge precedence: the entry's own `check` reason, then a linked newer note (`ScheduleNoteLink`), then unanchored
//   weeks, then an unanchored cycle; the dashboard keeps "Now" for the first 10 minutes and caps after the merge.
//
// Titles, rooms and notes never leave this file except as values for the lens and the masked voice context.
// Nothing here logs. Nothing here is hardware-verified.

import Foundation

// MARK: - Local days (zone-free Gregorian dates)

/// One local calendar date, independent of any zone ("2026-10-08"). Arithmetic is on the Julian day number, so it is
/// exact and DST-free; a zone is only needed to turn a wall-clock time on this day into an instant.
struct LocalDay: Hashable, Comparable, Sendable, CustomStringConvertible {
    let year: Int
    let month: Int
    let day: Int

    init(year: Int, month: Int, day: Int) {
        self.year = year; self.month = month; self.day = day
    }

    /// "YYYY-MM-DD" (strict), else nil.
    init?(iso: String?) {
        guard let iso else { return nil }
        let parts = iso.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              (1...12).contains(m), d >= 1, d <= LocalDay.daysIn(month: m, year: y) else { return nil }
        self.init(year: y, month: m, day: d)
    }

    init(julian j: Int) {
        // Richards' algorithm (Gregorian).
        let f = j + 1401 + (((4 * j + 274_277) / 146_097) * 3) / 4 - 38
        let e = 4 * f + 3
        let g = (e % 1461) / 4
        let h = 5 * g + 2
        let d = (h % 153) / 5 + 1
        let m = ((h / 153 + 2) % 12) + 1
        let y = e / 1461 - 4716 + (12 + 2 - m) / 12
        self.init(year: y, month: m, day: d)
    }

    static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    /// Julian day number (noon-based integer).
    var julian: Int {
        let a = (14 - month) / 12
        let y = year + 4800 - a
        let m = month + 12 * a - 3
        return day + (153 * m + 2) / 5 + 365 * y + y / 4 - y / 100 + y / 400 - 32045
    }

    var iso: String { String(format: "%04d-%02d-%02d", year, month, day) }
    var description: String { iso }

    /// ISO weekday 1 (Mon) … 7 (Sun).
    var isoWeekday: Int { (julian % 7) + 1 }
    var isWeekend: Bool { isoWeekday >= 6 }

    func adding(days: Int) -> LocalDay { LocalDay(julian: julian + days) }
    /// The Monday of this ISO week.
    var monday: LocalDay { adding(days: -(isoWeekday - 1)) }
    /// Whole days from `self` to `other` (negative when `other` is earlier).
    func days(to other: LocalDay) -> Int { other.julian - julian }

    static func < (a: LocalDay, b: LocalDay) -> Bool { a.julian < b.julian }

    static func gregorian(_ zone: TimeZone) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        return cal
    }

    /// The local date of `date` in `zone`.
    static func of(_ date: Date, in zone: TimeZone) -> LocalDay {
        let c = gregorian(zone).dateComponents([.year, .month, .day], from: date)
        return LocalDay(year: c.year ?? 1970, month: c.month ?? 1, day: c.day ?? 1)
    }

    /// The instant of wall-clock `hour:minute` on this day in `zone` (a time inside a DST gap moves forward).
    func at(hour: Int, minute: Int, in zone: TimeZone) -> Date {
        let comps = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
        return LocalDay.gregorian(zone).date(from: comps) ?? Date(timeIntervalSince1970: 0)
    }

    /// "HH:MM" on this day in `zone`; nil when the time is malformed. Review fix: "24:00" (an iCal event ending at
    /// midnight) is the next day's 00:00, never dropped.
    func at(_ hhmm: String, in zone: TimeZone) -> Date? {
        if ScheduleClock.isEndOfDay(hhmm) { return adding(days: 1).at(hour: 0, minute: 0, in: zone) }
        guard let t = ScheduleClock.parse(hhmm) else { return nil }
        return at(hour: t.hour, minute: t.minute, in: zone)
    }

    func startOfDay(in zone: TimeZone) -> Date { at(hour: 0, minute: 0, in: zone) }
}

/// Python's `//` (floor division) for negative numerators.
func scheduleFloorDiv(_ a: Int, _ b: Int) -> Int {
    let q = a / b
    return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q
}

/// "HH:MM" helpers (24 h, wall clock).
enum ScheduleClock {
    static func parse(_ hhmm: String) -> (hour: Int, minute: Int)? {
        let parts = hhmm.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...2).contains(parts[0].count), parts[1].count == 2,
              let h = Int(parts[0]), let m = Int(parts[1]), (0...23).contains(h), (0...59).contains(m) else { return nil }
        return (h, m)
    }

    static func minutes(_ hhmm: String) -> Int? { parse(hhmm).map { $0.hour * 60 + $0.minute } }

    /// "24:00": the end of the day (only as an end time).
    static func isEndOfDay(_ hhmm: String) -> Bool { hhmm.trimmingCharacters(in: .whitespaces) == "24:00" }

    /// "14:05" of `date` in `zone`.
    static func hhmm(_ date: Date, in zone: TimeZone) -> String {
        let c = LocalDay.gregorian(zone).dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    /// "Thu 8 Oct" (English, as the reference's strftime) of `date` in `zone`.
    static func dayLabel(_ date: Date, in zone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "EEE d MMM"
        return f.string(from: date)
    }

    /// "Thu" (English) of `date` in `zone`.
    static func weekdayLabel(_ date: Date, in zone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "EEE"
        return f.string(from: date)
    }
}

// MARK: - Weeks text (SPEC §4.4; T2)

/// The phone's copy of the weeks normalisation (the server's `normalise_weeks` does the same before validation; the
/// phone uses it for edited entries and tests). Never guesses: anything it cannot read is `.unknown` -> `check: weeks`.
enum ScheduleWeeks {
    enum Normalised: Equatable, Sendable {
        /// Every week inside validity (empty text).
        case every
        case ranges([ClosedRange<Int>])
        /// "odd" / "even": a 2-cycle; slot 0 = odd weeks, slot 1 = even weeks.
        case cycle(slot: Int)
        case dateRanges([DateRange])
        /// Kept with weeks unknown and `check: weeks`.
        case unknown
    }

    /// Normalise printed weeks text. `year` is the validity's start year (for "29/9-27/10" date ranges); a range whose
    /// month is earlier than the first range's month rolls into the next year.
    static func normalise(_ raw: String?, year: Int? = nil) -> Normalised {
        guard var t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return .every }
        t = t.replacingOccurrences(of: "\u{2013}", with: "-").replacingOccurrences(of: "\u{2014}", with: "-")
        let lower = t.lowercased()
        for word in ["weeks", "week", "wks", "wk"] {
            t = t.replacingOccurrences(of: word, with: "", options: [.caseInsensitive])
        }
        t = t.split(whereSeparator: \.isWhitespace).joined()
        let bare = lower.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if ["odd", "odd weeks", "weeks odd"].contains(bare) { return .cycle(slot: 0) }
        if ["even", "even weeks", "weeks even"].contains(bare) { return .cycle(slot: 1) }
        if t.contains("/") { return dateRanges(t, year: year).map { .dateRanges($0) } ?? .unknown }
        guard t.range(of: #"^\d{1,2}(-\d{1,2})?(,\d{1,2}(-\d{1,2})?)*$"#, options: .regularExpression) != nil else {
            return .unknown
        }
        var out: [ClosedRange<Int>] = []
        for part in t.split(separator: ",") {
            let ends = part.split(separator: "-").compactMap { Int($0) }
            if ends.count == 2 {
                guard ends[0] >= 1, ends[0] <= ends[1] else { return .unknown }
                out.append(ends[0]...ends[1])
            } else if ends.count == 1, ends[0] >= 1 {
                out.append(ends[0]...ends[0])
            } else {
                return .unknown
            }
        }
        return out.isEmpty ? .unknown : .ranges(out)
    }

    private static func dateRanges(_ t: String, year: Int?) -> [DateRange]? {
        guard let year else { return nil }
        var out: [DateRange] = []
        var y = year
        var firstMonth: Int?
        for part in t.split(separator: ",") {
            let ends = part.split(separator: "-")
            guard (1...2).contains(ends.count) else { return nil }
            var days: [LocalDay] = []
            for e in ends {
                let dm = e.split(separator: "/").compactMap { Int($0) }
                guard dm.count == 2 else { return nil }
                if let fm = firstMonth, dm[1] < fm, y == year { y = year + 1 }
                if firstMonth == nil { firstMonth = dm[1] }
                guard (1...12).contains(dm[1]), dm[0] >= 1, dm[0] <= LocalDay.daysIn(month: dm[1], year: y) else { return nil }
                days.append(LocalDay(year: y, month: dm[1], day: dm[0]))
            }
            let from = days[0], to = days.count == 2 ? days[1] : days[0]
            guard from <= to else { return nil }
            out.append(DateRange(from: from.iso, to: to.iso))
        }
        return out.isEmpty ? nil : out
    }
}

// MARK: - Inputs and outputs

/// One phone-calendar event (EventKit; titles stay on the phone unless the wearer asks, D3).
struct ScheduleCalendarEvent: Equatable, Sendable {
    var title: String
    var start: Date
    var end: Date
    var location: String?
    var allDay = false
    /// Track cal (Critique m16): EventKit "show as free" (`availability == .free`): never makes the wearer busy and is
    /// never the next item. Cancelled and declined events never get here (UpcomingSource filters them).
    var showsFree = false
}

/// A later spoken change attached to an entry (SPEC §5.6): the note and the room or time it gives.
struct ScheduleNoteValue: Equatable, Sendable {
    var id: UUID?
    var room: String?
    /// "HH:MM"
    var time: String?

    var isEmpty: Bool { room == nil && time == nil }

    /// What voice says: "room 1.12, you said it moved" / "13:00, you said it moved".
    var spoken: String {
        let what = [room.map { "room " + $0 }, time].compactMap { $0 }.joined(separator: ", ")
        return what + ", you said it moved"
    }
}

/// One note the resolver may link (text masked by the caller when it goes out). Only `.autoLearned` notes link.
struct ScheduleNote: Equatable, Sendable {
    var id: UUID
    var text: String
    var createdAt: Date
    var autoLearned = true
}

/// One occurrence of a timetable entry or a calendar event.
struct ScheduleOccurrence: Equatable, Sendable {
    var start: Date
    var end: Date
    var title: String
    var shortTitle: String?
    var location: String?
    var source: LV2EventSource
    var allDay = false
    /// Any `check` (the lens shows "12:00?", voice says "I think…").
    var hedged = false
    var checkReason: CheckReason?
    /// The latest spoken change (SPEC §5.6).
    var note: ScheduleNoteValue?
    /// A calendar event merged into this timetable occurrence.
    var inCalendar = false
    var setId: UUID?
    var entryId: UUID?
    var group: String?
    var kind: String?
    /// The set's zone (expansion zone); nil for calendar events (always the phone's).
    var zoneId: String? = nil
    /// Track cal (Critique m16): a calendar event marked "free" (never busy, never next).
    var showsFree = false

    /// The time hedge applies (a room-only note changes the room, not the time).
    var timeHedged: Bool {
        guard hedged else { return false }
        if checkReason == .note, let note, note.time == nil, note.room != nil { return false }
        return true
    }

    /// The room the wearer should see: a room note replaces it, with "?" (SPEC §5.3).
    var shownLocation: String? {
        if let room = note?.room { return room + "?" }
        return location
    }

    /// The lens row for this occurrence (`UpcomingSource` -> `setV2Events`). A time note moves the shown start.
    func lensEvent(zone: TimeZone) -> LV2Event {
        var start = self.start
        if let t = note?.time, let hm = ScheduleClock.parse(t) {
            // Round-2 review fix: the note's HH:MM is a wall time in the timetable's own zone (the zone its clock is
            // shown in when a tag applies), not the phone's.
            let z = zoneId.flatMap(TimeZone.init(identifier:)) ?? zone
            start = LocalDay.of(self.start, in: z).at(hour: hm.hour, minute: hm.minute, in: z)
        }
        let tag = allDay ? nil : zoneTag(phone: zone)
        return LV2Event(title: title, start: start, end: allDay ? nil : end, location: shownLocation, allDay: allDay,
                        source: source, shortTitle: shortTitle, hedged: timeHedged || note?.time != nil,
                        zoneId: tag == nil ? nil : zoneId, zoneTag: tag)
    }

    /// Review fix (SPEC §5.1): the set's short zone tag when its UTC offset differs from the phone's at the start.
    func zoneTag(phone: TimeZone) -> String? {
        ScheduleZoneTag.tag(zoneId: zoneId, phone: phone, at: start)
    }

    /// "09:00" in the phone's zone, or the set's own wall time + tag ("09:00 UK") when the zones differ.
    func clockText(_ date: Date, phone: TimeZone) -> String {
        guard let tag = zoneTag(phone: phone), let id = zoneId, let setZone = TimeZone(identifier: id) else {
            return ScheduleClock.hhmm(date, in: phone)
        }
        return ScheduleClock.hhmm(date, in: setZone) + " " + tag
    }

    /// Round-2 review fix: the zone the wearer is shown this occurrence in: the set's when a tag applies, else the
    /// phone's. Weekday labels and the "is it today" test use it so the day matches the clock text.
    func shownZone(phone: TimeZone) -> TimeZone {
        guard zoneTag(phone: phone) != nil, let id = zoneId, let setZone = TimeZone(identifier: id) else { return phone }
        return setZone
    }

    /// The set's wall time without a tag (for the second time of a range), or the phone's.
    func plainClock(_ date: Date, phone: TimeZone) -> String {
        guard zoneTag(phone: phone) != nil, let id = zoneId, let setZone = TimeZone(identifier: id) else {
            return ScheduleClock.hhmm(date, in: phone)
        }
        return ScheduleClock.hhmm(date, in: setZone)
    }
}

/// Short zone tags for a timetable read in another zone ("09:00 UK").
enum ScheduleZoneTag {
    static let known: [String: String] = [
        "Europe/London": "UK", "Europe/Dublin": "IE", "Europe/Paris": "FR", "Europe/Berlin": "DE", "Europe/Madrid": "ES",
        "Europe/Rome": "IT", "Europe/Amsterdam": "NL", "America/New_York": "NY", "America/Los_Angeles": "LA",
        "America/Chicago": "CHI", "Asia/Tokyo": "JP", "Asia/Hong_Kong": "HK", "Asia/Singapore": "SG",
        "Australia/Sydney": "SYD",
    ]

    static func tag(zoneId: String?, phone: TimeZone, at date: Date) -> String? {
        guard let zoneId, let zone = TimeZone(identifier: zoneId),
              zone.secondsFromGMT(for: date) != phone.secondsFromGMT(for: date) else { return nil }
        if let tag = known[zone.identifier] { return tag }
        if let abbreviation = zone.abbreviation(for: date), !abbreviation.isEmpty { return abbreviation }
        return zone.identifier.split(separator: "/").last.map { $0.replacingOccurrences(of: "_", with: " ") }
    }
}

/// Title matching helpers shared by the resolver, the merge and the note link (the reference's regex words).
enum ScheduleText {
    /// Lowercased `[a-z0-9]+` words joined by single spaces (the reference's `_norm_title`).
    static func normalised(_ s: String) -> String { words(s).joined(separator: " ") }

    /// `[a-z0-9]+` words of the lowercased text, in order.
    static func words(_ s: String?, lettersOnly: Bool = false) -> [String] {
        guard let s else { return [] }
        var out: [String] = []
        var current = ""
        for u in s.lowercased().unicodeScalars {
            let isLetter = u.value >= 97 && u.value <= 122
            let isDigit = u.value >= 48 && u.value <= 57
            if isLetter || (!lettersOnly && isDigit) {
                current.unicodeScalars.append(u)
            } else if !current.isEmpty {
                out.append(current)
                current = ""
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    static func tokens(_ s: String?) -> Set<String> { Set(words(s)) }

    /// Word Jaccard of two titles (normalised).
    static func jaccard(_ a: String, _ b: String) -> Double {
        let ta = tokens(a), tb = tokens(b)
        guard !ta.isEmpty, !tb.isEmpty else { return 0 }
        return Double(ta.intersection(tb).count) / Double(ta.union(tb).count)
    }

    /// The reference resolver's `_similar` exactly: lowercased whitespace split, Jaccard >= 0.6.
    static func calendarSame(_ a: String, _ b: String) -> Bool {
        let ta = Set(a.lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
        let tb = Set(b.lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
        guard !ta.isEmpty, !tb.isEmpty else { return false }
        return Double(ta.intersection(tb).count) / Double(ta.union(tb).count) >= 0.6
    }

    /// Python's `str.rstrip("s")`.
    static func rstripS(_ w: String) -> String {
        var s = Substring(w)
        while s.last == "s" { s = s.dropLast() }
        return String(s)
    }
}

// MARK: - Resolver

struct ScheduleResolver: Sendable {
    var snapshot: ScheduleSnapshot
    /// Phone-calendar events in (at least) the window asked about.
    var calendar: [ScheduleCalendarEvent] = []
    /// Notes the latest-note link may use (SPEC §5.6).
    var notes: [ScheduleNote] = []
    /// The phone's zone: day words, "today", ranking and display.
    var zone: TimeZone

    /// Calendar duplicate window (seconds) and the "Now" hero window (SPEC §5.3).
    static let calendarDuplicateSeconds: Double = 300
    static let nowHeroSeconds: Double = 600
    static let findDays = 14
    static let lensCap = 6
    static let toolItemCap = 8
    /// A set whose validity spans at most this many days is a week-only override (SPEC §4.6 rule 6).
    static let overrideMaxDays = 7
    static let queryStop: Set<String> = ["a", "an", "class", "classes", "event", "my", "next", "the", "when", "where", "is"]

    init(snapshot: ScheduleSnapshot, calendar: [ScheduleCalendarEvent] = [], notes: [ScheduleNote] = [], zone: TimeZone) {
        self.snapshot = snapshot
        self.calendar = calendar
        self.notes = notes
        self.zone = zone
    }

    static func isOverride(_ set: ScheduleSet) -> Bool {
        guard let from = LocalDay(iso: set.validFrom), let to = LocalDay(iso: set.validTo) else { return false }
        return from.days(to: to) < overrideMaxDays
    }

    static func zone(of set: ScheduleSet, fallback: TimeZone) -> TimeZone {
        TimeZone(identifier: set.timezone) ?? fallback
    }

    static func valid(_ set: ScheduleSet, on day: LocalDay) -> Bool {
        if let f = LocalDay(iso: set.validFrom), day < f { return false }
        if let t = LocalDay(iso: set.validTo), day > t { return false }
        return !set.exceptDates.contains(day.iso)
    }

    // MARK: Expansion

    /// Every occurrence overlapping [from, to), merged with the calendar, ranked (the reference's `occurrences`).
    func occurrences(from: Date, to: Date) -> [ScheduleOccurrence] {
        let active = snapshot.activeSets
        let overrides = active.filter(Self.isOverride)
        var out: [ScheduleOccurrence] = []
        for set in active {
            out += expand(set, from: from, to: to, overrides: Self.isOverride(set) ? [] : overrides)
        }
        let timedCount = out.count
        for c in calendar where c.end > from && c.start < to {
            if !c.allDay, let i = out.prefix(timedCount).firstIndex(where: {
                abs($0.start.timeIntervalSince(c.start)) <= Self.calendarDuplicateSeconds && ScheduleText.calendarSame($0.title, c.title)
            }) {
                out[i].inCalendar = true
                continue
            }
            out.append(ScheduleOccurrence(start: c.start, end: c.end, title: c.title, location: c.location, source: .calendar,
                                          allDay: c.allDay, showsFree: c.showsFree))
        }
        return Self.ranked(out, zone: zone)
    }

    /// The reference's sort key: (all-day first, start, source rank, title, location). Source rank on weekdays (local
    /// Mon-Fri of the start): timetable and booking 0, calendar 1; at weekends calendar 0, others 1.
    static func ranked(_ occ: [ScheduleOccurrence], zone: TimeZone) -> [ScheduleOccurrence] {
        occ.sorted { a, b in
            if a.allDay != b.allDay { return a.allDay }
            if a.start != b.start { return a.start < b.start }
            let ra = rank(a, zone: zone), rb = rank(b, zone: zone)
            if ra != rb { return ra < rb }
            if a.title != b.title { return a.title.unicodeScalars.lexicographicallyPrecedes(b.title.unicodeScalars) }
            return (a.location ?? "").unicodeScalars.lexicographicallyPrecedes((b.location ?? "").unicodeScalars)
        }
    }

    static func rank(_ o: ScheduleOccurrence, zone: TimeZone) -> Int {
        let weekday = LocalDay.of(o.start, in: zone).isoWeekday <= 5
        let isCalendar = o.source == .calendar
        return weekday ? (isCalendar ? 1 : 0) : (isCalendar ? 0 : 1)
    }

    /// Whether `e` occurs on `day`, and the derived hedge ("weeks" / "cycle") (the reference's `entry_on`).
    static func entryOn(_ e: ScheduleEntry, set: ScheduleSet, day: LocalDay) -> (occurs: Bool, derived: CheckReason?) {
        if let g = e.group, set.hiddenGroups.contains(g) { return (false, nil) }
        if let dates = e.dates, !dates.isEmpty { return (dates.contains(day.iso), nil) }
        guard e.weekday == day.isoWeekday else { return (false, nil) }
        if let ranges = e.dateRanges, !ranges.isEmpty {
            let inside = ranges.contains { r in
                guard let f = LocalDay(iso: r.from), let t = LocalDay(iso: r.to) else { return false }
                return f <= day && day <= t
            }
            guard inside else { return (false, nil) }
        }
        var derived: CheckReason?
        if let weeks = e.weeks, !weeks.isEmpty {
            if set.anchored, let week1 = LocalDay(iso: set.week1Monday) {
                let week = scheduleFloorDiv(week1.days(to: day), 7) + 1
                guard weeks.contains(where: { $0.contains(week) }) else { return (false, nil) }
            } else {
                derived = .weeks
            }
        }
        if let cycle = set.cycle, let slot = e.cycleSlot, cycle.length >= 1 {
            if let anchor = LocalDay(iso: cycle.anchorMonday) {
                let since = scheduleFloorDiv(anchor.days(to: day.monday), 7)
                let current = (((cycle.anchorSlot ?? 0) + since) % cycle.length + cycle.length) % cycle.length
                guard current == slot else { return (false, nil) }
            } else if derived == nil {
                derived = .cycle
            }
        }
        return (true, derived)
    }

    private func overridden(_ e: ScheduleEntry, day: LocalDay, overrides: [ScheduleSet]) -> Bool {
        let title = ScheduleText.normalised(e.title)
        for o in overrides where Self.valid(o, on: day) {
            for oe in snapshot.entries[o.id] ?? [] {
                let weekday = oe.weekday ?? oe.dates?.first.flatMap { LocalDay(iso: $0)?.isoWeekday }
                if weekday == day.isoWeekday, ScheduleText.normalised(oe.title) == title { return true }
            }
        }
        return false
    }

    private func expand(_ set: ScheduleSet, from: Date, to: Date, overrides: [ScheduleSet]) -> [ScheduleOccurrence] {
        let tz = Self.zone(of: set, fallback: zone)
        let entries = snapshot.entries[set.id] ?? []
        guard !entries.isEmpty else { return [] }
        let links = ScheduleNoteLink.links(entries: entries, setUpdatedAt: set.updatedAt, notes: notes)
        // Review fix: a note already linked (`latestNoteId`, written by the relink) resolves whatever the set's
        // `updatedAt` became since; the on-the-fly link covers entries that carry none.
        var notesById: [UUID: ScheduleNote] = [:]
        for n in notes where n.autoLearned { notesById[n.id] = n }
        let source: LV2EventSource = set.kind == .other ? .booking : .timetable
        var out: [ScheduleOccurrence] = []
        var day = LocalDay.of(from, in: tz).adding(days: -1)
        let last = LocalDay.of(to, in: tz)
        while day <= last {
            defer { day = day.adding(days: 1) }
            guard Self.valid(set, on: day) else { continue }
            for e in entries {
                let on = Self.entryOn(e, set: set, day: day)
                guard on.occurs, overrides.isEmpty || !overridden(e, day: day, overrides: overrides) else { continue }
                guard let s = day.at(e.start, in: tz), var f = day.at(e.end, in: tz) else { continue }
                if f <= s { f = day.adding(days: 1).at(e.end, in: tz) ?? s }   // overnight shift (kind: work)
                guard f > from, s < to else { continue }
                var note = links[e.id]
                if note == nil, let id = e.latestNoteId, let linked = notesById[id] {
                    let value = ScheduleNoteLink.value(linked.text, id: linked.id)
                    if !value.isEmpty { note = value }
                }
                let reason: CheckReason?
                if e.check, e.checkReason == .note, note == nil {
                    // The linked note is gone: no longer a note hedge.
                    reason = on.derived
                } else if e.check { reason = e.checkReason ?? .single } else if note != nil { reason = .note } else { reason = on.derived }
                out.append(ScheduleOccurrence(start: s, end: f, title: e.title, shortTitle: e.shortTitle, location: e.location,
                                              source: source, hedged: reason != nil, checkReason: reason, note: note,
                                              setId: set.id, entryId: e.id, group: e.group, kind: e.kind,
                                              zoneId: tz.identifier))
            }
        }
        return out
    }

    // MARK: Questions (SPEC §5.1)

    struct NextAnswer: Equatable, Sendable {
        var next: ScheduleOccurrence?
        var termOver: Bool
    }

    struct NowAnswer: Equatable, Sendable {
        var now: [ScheduleOccurrence]
        var next: ScheduleOccurrence?
    }

    struct FreeAnswer: Equatable, Sendable {
        var free: Bool
        var conflicts: [ScheduleOccurrence]
        /// "HH:MM" in the resolver's zone, only when free.
        var freeFrom: String?
        var freeUntil: String?
    }

    /// Every query word (minus stop words) equals a word of the title, short title or kind, ignoring trailing s.
    static func matches(_ o: ScheduleOccurrence, query: String?) -> Bool {
        let words = Set(ScheduleText.tokens(query).subtracting(queryStop).map(ScheduleText.rstripS))
        guard !words.isEmpty else { return true }
        let tokens = Set(ScheduleText.tokens(o.title).union(ScheduleText.tokens(o.shortTitle)).union(ScheduleText.tokens(o.kind))
            .map(ScheduleText.rstripS))
        return words.isSubset(of: tokens)
    }

    private func around(_ now: Date) -> [ScheduleOccurrence] {
        occurrences(from: now.addingTimeInterval(-12 * 3600), to: now.addingTimeInterval(Double(Self.findDays) * 86_400))
    }

    /// `classesOnly`: timetable occurrences only (the reference's `filter: class`); `query`: title / kind words.
    func next(_ now: Date, classesOnly: Bool = false, query: String? = nil) -> NextAnswer {
        var upcoming = around(now).filter { !$0.allDay && !$0.showsFree && $0.start > now }
        if classesOnly { upcoming = upcoming.filter { $0.source == .timetable } }
        if let query, !query.isEmpty { upcoming = upcoming.filter { Self.matches($0, query: query) } }
        return NextAnswer(next: upcoming.first, termOver: upcoming.isEmpty && termOver(on: LocalDay.of(now, in: zone)))
    }

    /// Every active regular set has a `validTo` and `day` is after the latest one (the reference's `_term_over`).
    func termOver(on day: LocalDay) -> Bool {
        let ends = snapshot.activeSets.filter { !Self.isOverride($0) }.map { LocalDay(iso: $0.validTo) }
        guard !ends.isEmpty, ends.allSatisfy({ $0 != nil }) else { return false }
        return day > ends.compactMap { $0 }.max()!
    }

    /// An open-ended (capped) active set past its 12th week since import (SPEC §2.4, §5.5).
    func noEndDate(on day: LocalDay) -> Bool {
        snapshot.activeSets.contains { s in
            guard s.validToSource == .cap else { return false }
            let created = LocalDay.of(s.createdAt, in: Self.zone(of: s, fallback: zone))
            return scheduleFloorDiv(created.days(to: day), 7) + 1 > ScheduleSet.noEndDateNoticeWeek
        }
    }

    func now(_ now: Date) -> NowAnswer {
        let occ = around(now)
        return NowAnswer(now: occ.filter { !$0.allDay && $0.start <= now && now < $0.end },
                         next: occ.first { !$0.allDay && $0.start > now })
    }

    /// Everything on local `day` (the resolver's zone): all-day events first.
    func day(_ day: LocalDay) -> [ScheduleOccurrence] {
        occurrences(from: day.startOfDay(in: zone), to: day.adding(days: 1).startOfDay(in: zone))
    }

    /// Monday-Sunday of the week holding `day`.
    func week(of day: LocalDay) -> [ScheduleOccurrence] {
        let monday = day.monday
        return occurrences(from: monday.startOfDay(in: zone), to: monday.adding(days: 7).startOfDay(in: zone))
    }

    /// Timed occurrences matching `query` from `now` for 14 days.
    func find(_ query: String?, now: Date) -> [ScheduleOccurrence] {
        occurrences(from: now, to: now.addingTimeInterval(Double(Self.findDays) * 86_400))
            .filter { !$0.allDay && $0.end > now && Self.matches($0, query: query) }
    }

    /// The reference's `free`: clash = overlapping [start, start + minutes); free_from = the latest end before,
    /// free_until = the first start after, both only when free.
    func free(_ start: Date, minutes: Int = 60) -> FreeAnswer {
        let f = start.addingTimeInterval(Double(minutes) * 60)
        let occ = occurrences(from: start.addingTimeInterval(-12 * 3600), to: start.addingTimeInterval(24 * 3600))
            .filter { !$0.allDay && !$0.showsFree }
        let clash = occ.filter { $0.start < f && $0.end > start }
        let latestEnd = occ.filter { $0.end <= start }.map(\.end).max()
        let after = occ.filter { $0.start >= f }
        let free = clash.isEmpty
        return FreeAnswer(free: free, conflicts: clash,
                          freeFrom: free ? latestEnd.map { ScheduleClock.hhmm($0, in: zone) } : nil,
                          freeUntil: free ? after.first.map { ScheduleClock.hhmm($0.start, in: zone) } : nil)
    }

    // MARK: Lens dashboard (SPEC §5.2, §5.3; the reference's `dashboard`)

    struct Dashboard: Equatable, Sendable {
        /// Today's remaining occurrences (all-day ones too), capped at 6 after the merge, in sort order.
        var events: [ScheduleOccurrence]
        var hero: ScheduleOccurrence?
        /// "Now" / "Next", nil without a hero.
        var label: String?
        /// The running occurrence once it is no longer the "Now" hero: "Now · until 11:00" in Today.
        var running: (title: String, until: String)?
        var summary: LensDaySummary?

        static func == (a: Dashboard, b: Dashboard) -> Bool {
            a.events == b.events && a.hero == b.hero && a.label == b.label && a.running?.title == b.running?.title
                && a.running?.until == b.running?.until && a.summary == b.summary
        }
    }

    func dashboard(_ now: Date, cap: Int = ScheduleResolver.lensCap) -> Dashboard {
        let today = LocalDay.of(now, in: zone)
        let all = occurrences(from: today.startOfDay(in: zone), to: today.adding(days: 1).startOfDay(in: zone))
        let remaining = all.filter { $0.allDay || $0.end > now }
        var keep = remaining
        if today.isoWeekday <= 5 {
            keep = remaining.filter { $0.source != .calendar } + remaining.filter { $0.source == .calendar }
        }
        var kept = Array(keep.prefix(cap))
        var events: [ScheduleOccurrence] = []
        for o in remaining {
            if let i = kept.firstIndex(of: o) {
                events.append(o)
                kept.remove(at: i)
            }
        }
        let running = events.filter { !$0.allDay && $0.start <= now && now < $0.end }
        let upcoming = events.filter { !$0.allDay && $0.start > now }
        var d = Dashboard(events: events, hero: nil, label: nil, running: nil, summary: nil)
        if let r = running.first, now.timeIntervalSince(r.start) < Self.nowHeroSeconds {
            d.hero = r
            d.label = "Now"
        } else {
            if let u = upcoming.first {
                d.hero = u
                d.label = "Next"
            }
            if let r = running.first { d.running = (r.title, ScheduleClock.hhmm(r.end, in: zone)) }
        }
        d.summary = LensDaySummary.build(all.filter { !$0.allDay }, zone: zone)
        return d
    }

    /// Wake-up instants after `now`: every start, every end, 5 minutes before each start (SPEC §5.2) and the end of
    /// the "Now" hero window (start + 10 min, review fix: the hero moves on there), sorted.
    static func wakeTimes(_ occ: [ScheduleOccurrence], now: Date, preStart: Double = 300) -> [Date] {
        var out = Set<Date>()
        for o in occ where !o.allDay {
            let heroEnd = o.start.addingTimeInterval(nowHeroSeconds)
            for t in [o.start, o.end, o.start.addingTimeInterval(-preStart), heroEnd] where t > now && (t != heroEnd || heroEnd < o.end) {
                out.insert(t)
            }
        }
        return out.sorted()
    }
}
