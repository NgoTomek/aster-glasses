// Wave 2 capture (C3): dates, times, the plan and what gets written (docs/wave2/capture-design.md §2.7-§2.8, with its
// Critique and the build plan's corrections).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). The reader returns what is printed; the phone decides the
// date. Nothing calls this yet (C8 does).
//
// - The input, `CaptureRawEvent` / `CapturePrintedDate`: the date parts exactly as printed (year, month, day, weekday,
//   a relative word), 24 h times, the reader's own full-date guess (a cross-check only) and the hedges the reading
//   route already knows. C4's capture-route parser and import-route mapping build it (it lives here because C3 comes
//   first and resolves it).
// - `CaptureDateResolver` (design §2.7): a full date as printed; a day and month with no year: this year when it is today
//   or later, this year and passed within 31 days in the past, else next year (no_year); a printed weekday picks the year
//   (neither year matches: the rule above plus weekday_mismatch); a weekday alone is the next such day, today only when
//   the start is at least 30 min ahead (weekday_only); today, tonight, tomorrow and this weekend count from now, and "this
//   weekend" read on a Saturday or Sunday is today (the plan's fix; relative); a weekday and a day of the month with no
//   month ("Mon 9th") is the next date that is both, within about 14 months, with the weekday's 30 min rule for today
//   (date_unclear; none: the day-of-month rule plus weekday_mismatch); the day of the month alone is the next such day
//   (date_unclear). The wearer's own day or time words win for that field, with no hedge (he said it); a time he said
//   with no date anywhere is today when still ahead, else tomorrow. The reader's c: low marks the time (the date when
//   there is no time); a phone date that differs from the reader's guess is reader_disagree. Times: end < start ends
//   the next day, end == start is no end, an event with no end lasts 60 min (end_missing; a deadline is a moment, a
//   to-do's time is when it is due). A lone time in the end field is a deadline's or a to-do's time ("by 17:00"); an
//   event's is when it ends ("open until 18:00"), never its start: the event is all day and its notes keep that end.
// - `CaptureClock.instant`: wall clock -> instant from the zone's own offsets: the first occurrence of a repeated time
//   (summer time ends) and a forward shift over a skipped one (it starts), in any zone (Auckland's +13 included),
//   whatever Foundation's default is.
// - `CapturePlanner`: one upcoming event -> the Add card; 2-3 -> the pick card; more -> the first 3 + "more"; nothing
//   upcoming -> "That date has passed" (the latest date); nothing dated -> "No date found", or an undated reminder; the
//   same event read twice (same day and start, title Jaccard >= 0.5) is one, its doubts joined.
// - `CaptureWritePlan` (design §2.8): what EventKit gets (C7 writes it), with no EventKit types: instants, a due date as
//   components, an alarm as an offset or an instant, and the notes ("Added by Aster from a photo, ..." plus one
//   sentence per hedge). Never an alarm or a due time that has already passed: too late for the planned one, 1 hour
//   before and then at the time (a date-only deadline: 09:00 on the day; a reminder: due at the start), else none.
// - `CaptureText` (titles: tidied, ALL CAPS -> title case past 4 letters, cut at a word to 60), `CaptureMemoryNote` (the
//   vault note, <= 300 characters; the vault seals it with the imported-text rules) and the model note's item (C2).
// - C11: an event carries its source (a photo, or his words through capture_event's source words): its notes say "from
//   what you said" and none of a photo's doubts, its vault note "(from what you said)", and a reminder from his words is
//   due at the time he said (a photo's, 1 hour before its event, CAP-4).
// P0 keeps the reader's own hedges; OCR grounding and the duplicate check against the calendar are P1. Every value here
// is a design value [M]; nothing here logs or is hardware-verified.

import Foundation

// MARK: - What the reader printed (the resolver's input)

/// What the printed item is (the capture route's `kind`; the import route's items are events).
enum CaptureKind: String, Equatable, Sendable, CaseIterable {
    case event
    /// A due, closing, expiry or last date.
    case deadline
    /// A to-do with no date (reminders).
    case task
}

/// The reader's own confidence: high when every date and time character was clearly legible.
enum CaptureConfidence: String, Equatable, Sendable, CaseIterable {
    case high, low
}

/// The date exactly as printed; a part is nil when it was not printed.
struct CapturePrintedDate: Equatable, Sendable {
    var year: Int?
    var month: Int?
    var day: Int?
    /// ISO weekday 1 (Mon) … 7 (Sun), only when a weekday is printed.
    var weekday: Int?
    /// A printed relative word: today, tonight, tomorrow, this weekend.
    var relative: String?

    init(year: Int? = nil, month: Int? = nil, day: Int? = nil, weekday: Int? = nil, relative: String? = nil) {
        self.year = year
        self.month = month
        self.day = day
        self.weekday = weekday
        self.relative = relative
    }

    var isEmpty: Bool { year == nil && month == nil && day == nil && weekday == nil && relative == nil }
}

/// One item the reader found, as printed.
struct CaptureRawEvent: Equatable, Sendable {
    var title: String
    var kind: CaptureKind = .event
    var date = CapturePrintedDate()
    /// The reader's own full-date guess ("YYYY-MM-DD"), for the cross-check only.
    var iso: String?
    /// Printed times, "HH:MM" 24 h ("24:00" only as an end).
    var start: String?
    var end: String?
    /// No time printed for it.
    var allDay = false
    var place: String?
    /// The printed date and time words (the import route reads the year from them).
    var evidence: String?
    var confidence: CaptureConfidence = .high
    /// What the reading route already knows (the import route: a time it did not see printed, a plan fact's date, two
    /// readers that disagree on the title or the place).
    var hedges: [CaptureHedge] = []
    /// C11: a photo, or his words (capture_event's source words): the resolved event keeps it.
    var source: CaptureSource = .camera
}

// MARK: - Hedges

/// Why a field needs a look. `allCases` order is the notice priority (design §2.4: mismatch > date unclear > time
/// unclear > relative > weekday only > no year), with the reader disagreeing on the date beside the mismatch, the title
/// and the place after the year, and a missing end never a notice.
enum CaptureHedge: String, Equatable, Sendable, CaseIterable {
    case weekdayMismatch = "weekday_mismatch"
    case readerDisagree = "reader_disagree"
    case dateUnclear = "date_unclear"
    case timeUnclear = "time_unclear"
    case relative
    case weekdayOnly = "weekday_only"
    case noYear = "no_year"
    case titleUnclear = "title_unclear"
    case placeUnclear = "place_unclear"
    case endMissing = "end_missing"

    /// Keeps the event from going in without a pinch (CAP-1: "anything unsure asks"): every hedge but a missing end,
    /// which only means the event lasts the default hour.
    var needsCheck: Bool { self != .endMissing }
    /// May be the card's notice row (the first one in `allCases` order shows).
    var isNotice: Bool { self != .endMissing }
    /// Puts "?" on the date row.
    var marksDate: Bool { self == .weekdayMismatch || self == .readerDisagree || self == .dateUnclear }
    /// Puts "?" on the time row.
    var marksTime: Bool { self == .timeUnclear }
    /// About the date: cleared when the wearer names the day, and meaningless with no day.
    var aboutDate: Bool {
        switch self {
        case .weekdayMismatch, .readerDisagree, .dateUnclear, .relative, .weekdayOnly, .noYear: return true
        case .timeUnclear, .titleUnclear, .placeUnclear, .endMissing: return false
        }
    }

    /// One sentence for the event's notes.
    func noteSentence(relativeWord: String?) -> String {
        switch self {
        case .weekdayMismatch: return "The day and date on the photo disagree; check the date."
        case .readerDisagree: return "The date was read two ways; check it."
        case .dateUnclear: return "The date wasn't clear on the photo; check it."
        case .timeUnclear: return "The time wasn't clear on the photo; check it."
        case .relative:
            guard let word = relativeWord, !word.isEmpty else { return "The photo gave the day in words." }
            return "The photo said \"" + word + "\"."
        case .weekdayOnly: return "Only the day was on the photo."
        case .noYear: return "Year not on the photo."
        case .titleUnclear: return "The title was read two ways; check it."
        case .placeUnclear: return "The place was read two ways; check it."
        case .endMissing: return "End time not on the photo."
        }
    }

    /// The set in notice order, no repeats.
    static func ordered<S: Sequence>(_ hedges: S) -> [CaptureHedge] where S.Element == CaptureHedge {
        let set = Set(hedges)
        return allCases.filter { set.contains($0) }
    }
}

// MARK: - The resolved event

struct CaptureEvent: Equatable, Sendable {
    /// The reader's order (0-based): logs and a stable tie-break.
    var index: Int
    /// The display title (`CaptureText.display`).
    var title: String
    var kind: CaptureKind
    /// The local day; nil = no date (a calendar event can't be added; a reminder is undated).
    var day: LocalDay?
    /// Minutes after midnight on `day`; nil = no time.
    var start: Int?
    /// Minutes after midnight, on the next day when `endNextDay` (1440 = midnight); nil = no end.
    var end: Int?
    var endNextDay = false
    /// As printed (tidied).
    var place: String?
    /// In notice order, no repeats.
    var hedges: [CaptureHedge] = []
    /// It ended before now (a past day, or today and over): never on the Add or pick card.
    var passed = false
    /// The printed relative word ("tomorrow"), for the notice and the notes.
    var relativeWord: String?
    /// An event's printed end when no start was printed ("open until 18:00"), minutes after midnight (1440 = midnight):
    /// the event is all day and its notes keep this end. nil otherwise (never with a start).
    var until: Int?
    /// C11: a photo, or his words (capture_event's source words): the notes, the vault note and the model's notes say which,
    /// and a reminder from his words is due at the time he said.
    var source: CaptureSource = .camera

    var allDay: Bool { day != nil && start == nil }
    /// Anything marked: the pinch is asked for (CAP-1).
    var unsure: Bool { hedges.contains { $0.needsCheck } }
    /// The one notice the card shows.
    var notice: CaptureHedge? { hedges.first { $0.isNotice } }
    var dateQuestioned: Bool { hedges.contains { $0.marksDate } }
    var timeQuestioned: Bool { hedges.contains { $0.marksTime } }
    /// Health, money, an address or phone number, or sealed digits: never named to the model and kept off the History
    /// summary (the model note's own rule, `CaptureMessage.isPrivate`, so there is one rule).
    var isPrivate: Bool { CaptureMessage.isPrivate(title: title, place: place) }

    /// The item of the note to the model after an add (C2's `CaptureMessage.addedNote`).
    func noteItem(now: Date, zone: TimeZone) -> CaptureNoteItem {
        CaptureNoteItem(title: title, when: CaptureText.when(self, now: now, zone: zone), place: place)
    }
}

extension CaptureSource {
    /// C11: where what a decision wrote or offers came from (his words when any of its events came from them).
    static func of(_ events: [CaptureEvent]) -> CaptureSource {
        events.contains { $0.source == .words } ? .words : .camera
    }
}

// MARK: - Wall clock and instants

enum CaptureClock {
    /// `LocalDay.julian` of 1970-01-01.
    static let epochJulian = 2_440_588
    /// How far either side of a wall time `instant` reads the zone's offsets: no zone is more than 14 h from UTC, so
    /// 26 h brackets any change near the real instant (12 h missed Auckland's at UTC+13).
    static let offsetSpan: Double = 26 * 3_600

    /// The instant of wall-clock `minutes` after midnight on `day` in `zone` (1440 = the next midnight). A repeated time
    /// (summer time ends) is its first occurrence; a skipped one (it starts) moves forward by the gap.
    static func instant(_ day: LocalDay, minutes: Int, zone: TimeZone) -> Date {
        // The wall time read as if it were UTC, then each offset the zone has around it.
        let wall = Double((day.julian - epochJulian) * 86_400 + minutes * 60)
        let before = zone.secondsFromGMT(for: Date(timeIntervalSince1970: wall - offsetSpan))
        let after = zone.secondsFromGMT(for: Date(timeIntervalSince1970: wall + offsetSpan))
        for offset in Set([before, after]).sorted(by: >) {
            // The larger offset gives the earlier instant: the first one that really shows this wall time wins.
            let t = wall - Double(offset)
            if t + Double(zone.secondsFromGMT(for: Date(timeIntervalSince1970: t))) == wall {
                return Date(timeIntervalSince1970: t)
            }
        }
        // Inside a gap: read with the offset before it, which lands after the gap (01:30 -> 02:30).
        return Date(timeIntervalSince1970: wall - Double(before))
    }

    /// The local day and minutes after midnight of `date` in `zone`.
    static func wall(_ date: Date, zone: TimeZone) -> (day: LocalDay, minutes: Int) {
        let t = date.timeIntervalSince1970 + Double(zone.secondsFromGMT(for: date))
        let days = Int((t / 86_400).rounded(.down))
        let minutes = Int(((t - Double(days) * 86_400) / 60).rounded(.down))
        return (LocalDay(julian: epochJulian + days), minutes)
    }

    /// "09:30" (24 h; 1440 is "00:00").
    static func hhmm(_ minutes: Int) -> String {
        let m = (minutes % 1440 + 1440) % 1440
        return String(format: "%02d:%02d", m / 60, m % 60)
    }

    static let weekdayNames = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    static let monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    /// "Sat 31 Oct" (English, as the lens's other cards), or "Sat 31 Oct 2026".
    static func dayLabel(_ day: LocalDay, year: Bool = false) -> String {
        let label = weekdayNames[day.isoWeekday - 1] + " \(day.day) " + monthNames[day.month - 1]
        return year ? label + " \(day.year)" : label
    }
}

// MARK: - Dates (design §2.7)

enum CaptureDateResolver {
    /// A printed weekday (or his "saturday") names today only when the start is at least this far ahead.
    static let todayLeadSeconds: Double = 30 * 60
    /// A day and month with no year up to this many days ago is this year's (passed); earlier is next year's.
    static let passedWindowDays = 31
    /// The relative words the reader prints (design §4.3, CAPTURE_RELATIVE).
    static let relativeWords: Set<String> = ["today", "tonight", "tomorrow", "this weekend"]

    static func resolve(_ raws: [CaptureRawEvent], now: Date, zone: TimeZone, wearerDay: String? = nil,
                        wearerTime: String? = nil) -> [CaptureEvent] {
        raws.enumerated().map { index, raw in
            resolve(raw, index: index, now: now, zone: zone, wearerDay: wearerDay, wearerTime: wearerTime)
        }
    }

    /// One item: the date from the printed parts (or his words), the times, the hedges and whether it has passed.
    /// `wearerDay` / `wearerTime` are his words (CaptureVoice's tail, or the tool's day and time), read only by
    /// `ScheduleQueryParser`; words it can't read change nothing.
    static func resolve(_ raw: CaptureRawEvent, index: Int = 0, now: Date, zone: TimeZone, wearerDay: String? = nil,
                        wearerTime: String? = nil) -> CaptureEvent {
        let today = CaptureClock.wall(now, zone: zone).day
        var hedges = Set(raw.hedges)

        // Times as printed. A lone time in the end field is a deadline's or a to-do's time ("by 17:00"); an event's is
        // when it ends ("open until 18:00"), never its start: the event stays all day and its notes keep that end.
        var start = raw.start.flatMap(ScheduleClock.minutes)
        var end = raw.end.flatMap(ImportTime.minutes)
        var until: Int?
        if start == nil, let only = end {
            end = nil
            if raw.kind == .event {
                until = only
            } else if only < 1440 {
                start = only
            }
        }
        // The reader's c: low marks the time when there is one, else the date.
        if raw.confidence == .low { hedges.insert(start != nil ? .timeUnclear : .dateUnclear) }

        // His time wins: the start he said, with the printed length kept (only an end printed: that end, when later).
        var saidTime = false
        if let words = wearerTime, let hm = ScheduleQueryParser.time(words) {
            let said = hm.hour * 60 + hm.minute
            if let s = start, let e = end, e != s {
                end = said + (e > s ? e - s : e + 1440 - s)
            } else if let u = until, u > said {
                end = u
            } else {
                end = nil
            }
            start = said
            until = nil
            saidTime = true
            hedges.remove(.timeUnclear)
        }
        // End < start ends the next day; end == start is no end.
        var endNextDay = false
        if let s = start, let e = end {
            if e == s {
                end = nil
            } else if e > 1440 {
                end = e - 1440
                endNextDay = true
            } else if e < s {
                endNextDay = true
            }
        }
        // Only an event has an end to miss: a deadline is a moment, and a to-do's time is when it is due.
        if start != nil, end == nil, raw.kind == .event { hedges.insert(.endMissing) }

        // The day.
        var day: LocalDay?
        var relativeWord: String?
        if let words = wearerDay, let spec = ScheduleQueryParser.day(words), spec != .none {
            day = wearerDayValue(spec, today: today, start: start, now: now, zone: zone)
            hedges = hedges.filter { !$0.aboutDate }
        } else {
            let printed = printedDay(raw.date, today: today, start: start, now: now, zone: zone)
            day = printed.day
            hedges.formUnion(printed.hedges)
            relativeWord = printed.relativeWord
            if let d = day, let guess = LocalDay(iso: raw.iso), guess != d { hedges.insert(.readerDisagree) }
            // Nothing printed but the reader's guess: used, marked.
            if day == nil, raw.date.isEmpty, let guess = LocalDay(iso: raw.iso) {
                day = guess
                hedges.insert(.dateUnclear)
            }
            // A time he said with no date anywhere: today when still ahead, else tomorrow.
            if day == nil, saidTime, let s = start {
                day = CaptureClock.instant(today, minutes: s, zone: zone) > now ? today : today.adding(days: 1)
            }
        }
        if day == nil {
            hedges = hedges.filter { !$0.aboutDate }
            relativeWord = nil
        }
        let passed = isPassed(day: day, start: start, end: end, endNextDay: endNextDay, deadline: raw.kind == .deadline,
                              today: today, now: now, zone: zone)
        return CaptureEvent(index: index, title: CaptureText.display(raw.title), kind: raw.kind, day: day, start: start,
                            end: end, endNextDay: endNextDay, place: CaptureText.place(raw.place),
                            hedges: CaptureHedge.ordered(hedges), passed: passed, relativeWord: relativeWord, until: until,
                            source: raw.source)
    }

    // MARK: Printed parts

    private static func printedDay(_ p: CapturePrintedDate, today: LocalDay, start: Int?, now: Date, zone: TimeZone)
        -> (day: LocalDay?, hedges: Set<CaptureHedge>, relativeWord: String?) {
        let weekday = p.weekday.flatMap { (1...7).contains($0) ? $0 : nil }
        if let m = p.month, let d = p.day {
            if let y = p.year {
                guard let day = valid(y, m, d) else { return (nil, [], nil) }
                return (day, mismatch(day, weekday), nil)
            }
            let this = valid(today.year, m, d)
            let next = valid(today.year + 1, m, d)
            if let weekday {
                // A printed weekday picks the year whose date falls on it.
                if let this, this.isoWeekday == weekday { return (this, [], nil) }
                if let next, next.isoWeekday == weekday { return (next, [.noYear], nil) }
                let rule = noYearRule(this: this, next: next, today: today)
                return (rule.day, rule.day == nil ? [] : rule.hedges.union([.weekdayMismatch]), nil)
            }
            let rule = noYearRule(this: this, next: next, today: today)
            return (rule.day, rule.hedges, nil)
        }
        if let word = p.relative?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), relativeWords.contains(word) {
            let day: LocalDay
            switch word {
            case "tomorrow": day = today.adding(days: 1)
            // The coming Saturday; read on a Saturday or a Sunday, the weekend is now.
            case "this weekend": day = today.isWeekend ? today : today.adding(days: 6 - today.isoWeekday)
            default: day = today
            }
            return (day, mismatch(day, weekday).union([.relative]), word)
        }
        if let weekday, let d = p.day, p.month == nil, (1...31).contains(d) {
            // A weekday and a day of the month with no month ("Mon 9th"): the next date that is both (today only with
            // the start at least 30 min ahead, as for a weekday), marked: the month wasn't printed. None within about 14
            // months: the day-of-month rule, and the day and date disagree.
            let todayCounts = start.map {
                CaptureClock.instant(today, minutes: $0, zone: zone).timeIntervalSince(now) >= todayLeadSeconds
            } ?? true
            if let both = nextDayOfMonth(d, today: today, where: { $0.isoWeekday == weekday && ($0 != today || todayCounts) }) {
                return (both, [.dateUnclear], nil)
            }
            guard let byDay = nextDayOfMonth(d, today: today) else { return (nil, [], nil) }
            return (byDay, [.dateUnclear, .weekdayMismatch], nil)
        }
        if let weekday {
            return (nextWeekday(weekday, today: today, start: start, now: now, zone: zone), [.weekdayOnly], nil)
        }
        if let d = p.day, p.month == nil, (1...31).contains(d), let next = nextDayOfMonth(d, today: today) {
            // The day of the month alone: the next such day (today counts).
            return (next, [.dateUnclear], nil)
        }
        return (nil, [], nil)
    }

    /// Months `nextDayOfMonth` looks through: this one and the next 14 (every weekday falls on any day up to the 28th
    /// within that).
    static let dayOfMonthSearchMonths = 15

    /// The first date from today on whose day of the month is `d` and that `accept` takes; nil when none is found.
    private static func nextDayOfMonth(_ d: Int, today: LocalDay, where accept: (LocalDay) -> Bool = { _ in true })
        -> LocalDay? {
        var y = today.year
        var m = today.month
        for _ in 0..<dayOfMonthSearchMonths {
            if let candidate = valid(y, m, d), candidate >= today, accept(candidate) { return candidate }
            m += 1
            if m > 12 {
                m = 1
                y += 1
            }
        }
        return nil
    }

    /// No year: this year when today or later, or up to 31 days ago (passed); else next year, which says so.
    private static func noYearRule(this: LocalDay?, next: LocalDay?, today: LocalDay)
        -> (day: LocalDay?, hedges: Set<CaptureHedge>) {
        if let this, this >= today || this.days(to: today) <= passedWindowDays { return (this, []) }
        if let next { return (next, [.noYear]) }
        return (nil, [])
    }

    /// The next such weekday; today only when the start is at least 30 min ahead (no time: today counts).
    private static func nextWeekday(_ weekday: Int, today: LocalDay, start: Int?, now: Date, zone: TimeZone) -> LocalDay {
        let ahead = ((weekday - today.isoWeekday) % 7 + 7) % 7
        guard ahead == 0 else { return today.adding(days: ahead) }
        if let s = start, CaptureClock.instant(today, minutes: s, zone: zone).timeIntervalSince(now) < todayLeadSeconds {
            return today.adding(days: 7)
        }
        return today
    }

    private static func wearerDayValue(_ spec: ScheduleQueryParser.DaySpec, today: LocalDay, start: Int?, now: Date,
                                       zone: TimeZone) -> LocalDay? {
        switch spec {
        case .none: return nil
        case .offset(let n): return today.adding(days: n)
        case .date(let d): return d
        case .weekday(let w): return nextWeekday(w, today: today, start: start, now: now, zone: zone)
        case .nextWeekday(let w):
            let ahead = ((w - today.isoWeekday) % 7 + 7) % 7
            return today.adding(days: ahead == 0 ? 7 : ahead)
        }
    }

    private static func valid(_ y: Int, _ m: Int, _ d: Int) -> LocalDay? {
        guard (1...12).contains(m), d >= 1, d <= LocalDay.daysIn(month: m, year: y) else { return nil }
        return LocalDay(year: y, month: m, day: d)
    }

    private static func mismatch(_ day: LocalDay, _ weekday: Int?) -> Set<CaptureHedge> {
        guard let weekday, weekday != day.isoWeekday else { return [] }
        return [.weekdayMismatch]
    }

    /// Over before now: a past day, or today and ended (no end: the default hour; a deadline: its moment).
    private static func isPassed(day: LocalDay?, start: Int?, end: Int?, endNextDay: Bool, deadline: Bool,
                                 today: LocalDay, now: Date, zone: TimeZone) -> Bool {
        guard let day else { return false }
        if day < today { return true }
        guard day == today, let s = start else { return false }
        let startAt = CaptureClock.instant(day, minutes: s, zone: zone)
        let over: Date
        if deadline {
            over = startAt
        } else if let e = end {
            over = CaptureClock.instant(endNextDay ? day.adding(days: 1) : day, minutes: e, zone: zone)
        } else {
            over = startAt.addingTimeInterval(Double(CaptureTiming.defaultDurationMinutes) * 60)
        }
        return over <= now
    }
}

// MARK: - The plan

enum CaptureProblem: Equatable, Sendable {
    /// Nothing dated (a calendar ask), or nothing read at all.
    case noDate
    /// The photo could not be read.
    case unreadable
    /// Every dated item has passed; the latest one's date is the card's way out.
    case passed(latest: LocalDay)
    /// A weekly grid (m20): adding one class is the wrong result.
    case timetable
    /// The reader failed, timed out or was offline.
    case readFailed

    /// Log code (`capture_card {reason}`).
    var code: String {
        switch self {
        case .noDate: return "no_date"
        case .unreadable: return "unreadable"
        case .passed: return "passed"
        case .timetable: return "timetable"
        case .readFailed: return "read_failed"
        }
    }
}

enum CapturePlan: Equatable, Sendable {
    /// One upcoming event: the Add card (or added at once, CAP-1).
    case confirm(CaptureEvent)
    /// 2 or more upcoming: the first 3 on the pick card; `more` = the rest (on the phone).
    case choose([CaptureEvent], more: Int)
    /// A reminder with no date.
    case undated(CaptureEvent)
    case problem(CaptureProblem)

    /// The events on the card.
    var events: [CaptureEvent] {
        switch self {
        case .confirm(let event), .undated(let event): return [event]
        case .choose(let events, _): return events
        case .problem: return []
        }
    }

    /// Upcoming events in the read (C2's ask-or-add input).
    var upcoming: Int {
        switch self {
        case .confirm: return 1
        case .choose(let events, let more): return events.count + more
        case .undated, .problem: return 0
        }
    }

    /// Anything on the card marked "?" or noticed (C2's ask-or-add input).
    var hedged: Bool { events.contains { $0.unsure } }
    var hasDate: Bool { events.contains { $0.day != nil } }
}

enum CapturePlanner {
    static let maxChoices = 3
    /// The same event read twice: same day and start, titles at least this alike.
    static let duplicateTitleJaccard = 0.5

    static func plan(_ events: [CaptureEvent], want: CaptureWant) -> CapturePlan {
        let merged = mergeDuplicates(events)
        let dated = merged.filter { $0.day != nil }
        let upcoming = dated.filter { !$0.passed }.sorted(by: order)
        if upcoming.count == 1 { return .confirm(upcoming[0]) }
        if upcoming.count > 1 {
            return .choose(Array(upcoming.prefix(maxChoices)), more: max(0, upcoming.count - maxChoices))
        }
        if let latest = dated.compactMap(\.day).max() { return .problem(.passed(latest: latest)) }
        if want == .reminder, let undated = merged.first(where: { $0.day == nil }) { return .undated(undated) }
        return .problem(.noDate)
    }

    /// Day, then all day first, then start, then title, then the reader's order.
    static func order(_ a: CaptureEvent, _ b: CaptureEvent) -> Bool {
        if a.day != b.day {
            guard let da = a.day else { return false }
            guard let db = b.day else { return true }
            return da < db
        }
        if a.allDay != b.allDay { return a.allDay }
        if a.start != b.start { return (a.start ?? -1) < (b.start ?? -1) }
        if a.title != b.title { return a.title < b.title }
        return a.index < b.index
    }

    /// The first copy is kept: a missing place, end or printed end ("until") comes from the other, the doubts join, and
    /// two different ends make the time "?".
    static func mergeDuplicates(_ events: [CaptureEvent]) -> [CaptureEvent] {
        var out: [CaptureEvent] = []
        for event in events {
            guard let i = out.firstIndex(where: { isDuplicate($0, event) }) else {
                out.append(event)
                continue
            }
            var kept = out[i]
            var hedges = Set(kept.hedges).union(event.hedges.filter { $0 != .endMissing })
            if kept.end == nil, let end = event.end {
                kept.end = end
                kept.endNextDay = event.endNextDay
                hedges.remove(.endMissing)
            } else if let a = kept.end, let b = event.end, a != b || kept.endNextDay != event.endNextDay {
                hedges.insert(.timeUnclear)
            }
            if kept.place == nil { kept.place = event.place }
            if kept.until == nil { kept.until = event.until }
            kept.passed = kept.passed && event.passed
            kept.hedges = CaptureHedge.ordered(hedges)
            out[i] = kept
        }
        return out
    }

    static func isDuplicate(_ a: CaptureEvent, _ b: CaptureEvent) -> Bool {
        guard let day = a.day, day == b.day, a.start == b.start else { return false }
        return CaptureText.titleJaccard(a.title, b.title) >= duplicateTitleJaccard
    }
}

// MARK: - What gets written (design §2.8)

/// Settings › Personal › "Alert for new events" (D7; the setting lands with C5).
enum CaptureAlert: String, Codable, Sendable, CaseIterable {
    case off, atTime, hourBefore, dayBefore

    var title: String {
        switch self {
        case .off: return "None"
        case .atTime: return "At the time"
        case .hourBefore: return "1 hour before"
        case .dayBefore: return "1 day before"
        }
    }

    /// Seconds from a timed event's start; nil = no alarm.
    var offset: TimeInterval? {
        switch self {
        case .off: return nil
        case .atTime: return 0
        case .hourBefore: return -3_600
        case .dayBefore: return -86_400
        }
    }
}

enum CaptureAlarm: Equatable, Sendable {
    /// Seconds from the event's start (EKAlarm(relativeOffset:)).
    case relative(TimeInterval)
    /// A moment (EKAlarm(absoluteDate:)).
    case absolute(Date)
}

/// A reminder's due date: the local day and time, and the instant of its alarm.
struct CaptureDue: Equatable, Sendable {
    var day: LocalDay
    var minutes: Int
    var instant: Date

    /// For EKReminder.dueDateComponents (the writer adds the zone).
    var components: DateComponents {
        DateComponents(year: day.year, month: day.month, day: day.day, hour: minutes / 60, minute: minutes % 60)
    }
}

struct CaptureWritePlan: Equatable, Sendable {
    /// A date-only reminder is due at this hour (D7).
    static let dateDueHour = 9
    /// Too late for the planned alarm: 1 hour before, then at the time (seconds from the start).
    static let lateAlarmOffsets: [TimeInterval] = [-3_600, 0]

    var want: CaptureWant
    var title: String
    var place: String?
    var notes: String
    /// The event's day; nil only for an undated reminder.
    var day: LocalDay?
    var allDay: Bool
    /// Calendar: the start and end instants (all day: the day's start for both; a deadline: its moment for both).
    var start: Date?
    var end: Date?
    /// Calendar: from the alert setting (timed), none (all day), 09:00 the day before (a deadline). Reminder: at the due
    /// time. Never one that has passed: too late for the planned one, 1 hour before and then at the time (a date-only
    /// deadline: 09:00 on the day), else none.
    var alarm: CaptureAlarm?
    /// Reminder: 1 h before a timed event (at its start when that has passed), 09:00 on a date, none undated.
    var due: CaptureDue?

    /// nil when a calendar event has no date.
    static func make(_ event: CaptureEvent, want: CaptureWant, now: Date, zone: TimeZone,
                     alert: CaptureAlert) -> CaptureWritePlan? {
        let nowWall = CaptureClock.wall(now, zone: zone)
        // C11: an event from his words says so, and carries none of a photo's doubts (its one hedge, a missing end, is
        // only the default hour).
        let provenance = (event.source == .words ? "Added by Aster from what you said, " : "Added by Aster from a photo, ")
            + CaptureClock.dayLabel(nowWall.day) + " " + CaptureClock.hhmm(nowWall.minutes) + "."
        let hedgeNotes = event.source == .words ? [] : event.hedges.map { $0.noteSentence(relativeWord: event.relativeWord) }
        let until = event.until.map(CaptureText.untilTime)
        let atPlace = event.place.map { " · " + $0 } ?? ""
        switch want {
        case .calendar:
            guard let day = event.day else { return nil }
            let untilNote = until.map { ["Until " + $0 + " on the photo."] } ?? []
            var plan = CaptureWritePlan(want: .calendar, title: event.title, place: event.place,
                                        notes: ([provenance] + untilNote + hedgeNotes).joined(separator: " "), day: day,
                                        allDay: event.allDay)
            let nine = CaptureTiming.deadlineAlertHour * 60
            // A deadline: 09:00 the day before, else the first of `later` still ahead (none with Alert set to None).
            func deadlineAlarm(later: [Date]) -> CaptureAlarm? {
                guard alert != .off else { return nil }
                let planned = CaptureClock.instant(day.adding(days: -1), minutes: nine, zone: zone)
                return ([planned] + later).first { $0 > now }.map { .absolute($0) }
            }
            guard let s = event.start else {
                let dayStart = CaptureClock.instant(day, minutes: 0, zone: zone)
                plan.start = dayStart
                plan.end = dayStart
                if event.kind == .deadline {
                    plan.alarm = deadlineAlarm(later: [CaptureClock.instant(day, minutes: nine, zone: zone)])
                }
                return plan
            }
            let startAt = CaptureClock.instant(day, minutes: s, zone: zone)
            plan.start = startAt
            if event.kind == .deadline {
                plan.end = startAt
                plan.alarm = deadlineAlarm(later: lateAlarmOffsets.map { startAt.addingTimeInterval($0) })
            } else {
                if let e = event.end {
                    plan.end = CaptureClock.instant(event.endNextDay ? day.adding(days: 1) : day, minutes: e, zone: zone)
                } else {
                    plan.end = startAt.addingTimeInterval(Double(CaptureTiming.defaultDurationMinutes) * 60)
                }
                if let offset = alert.offset {
                    let offsets = [offset] + lateAlarmOffsets.filter { $0 > offset }
                    plan.alarm = offsets.first { startAt.addingTimeInterval($0) > now }.map { .relative($0) }
                }
            }
            return plan
        case .reminder:
            var lines: [String] = []
            if let s = event.start {
                let time = event.kind == .event ? "Event " + (CaptureText.timeRange(event) ?? "") : "Due " + CaptureClock.hhmm(s)
                lines.append(time + atPlace + ".")
            } else if let until {
                lines.append("Until " + until + atPlace + ".")
            } else if let place = event.place {
                lines.append("At " + place + ".")
            }
            var plan = CaptureWritePlan(want: .reminder, title: event.title, place: event.place,
                                        notes: (lines + [provenance] + hedgeNotes).joined(separator: " "), day: event.day,
                                        allDay: event.allDay)
            guard let day = event.day else { return plan }
            let due: CaptureDue
            if let s = event.start {
                let startAt = CaptureClock.instant(day, minutes: s, zone: zone)
                // C11: his words name when it is due ("remind me to call Mum at 5": 17:00); a photo's item, 1 hour before.
                let lead = event.source == .words ? startAt
                    : startAt.addingTimeInterval(-Double(CaptureTiming.reminderLeadMinutes) * 60)
                // 1 hour before; when that has passed and the start hasn't, at the start.
                let at = lead <= now && startAt > now ? startAt : lead
                let wall = CaptureClock.wall(at, zone: zone)
                due = CaptureDue(day: wall.day, minutes: wall.minutes, instant: at)
            } else {
                let minutes = dateDueHour * 60
                due = CaptureDue(day: day, minutes: minutes, instant: CaptureClock.instant(day, minutes: minutes, zone: zone))
            }
            plan.due = due
            plan.alarm = due.instant > now ? .absolute(due.instant) : nil
            return plan
        }
    }
}

// MARK: - Text

enum CaptureText {
    static let titleCap = 60
    static let placeCap = 60
    /// Text longer than this is never read further (bounded work).
    static let inputCap = 400

    /// The display title: tidied, ALL CAPS -> title case when it has more than 4 letters ("BBQ" stays), cut at a word to
    /// 60 characters.
    static func display(_ raw: String) -> String {
        let text = clean(raw)
        let letters = text.filter(\.isLetter)
        let shouting = letters.count > 4 && letters.allSatisfy(\.isUppercase)
        return cut(shouting ? titleCase(text) : text, to: titleCap)
    }

    /// The place as printed, tidied and cut at a word; nil when empty.
    static func place(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let text = cut(clean(raw), to: placeCap)
        return text.isEmpty ? nil : text
    }

    /// Every run of whitespace or control characters -> one space, trimmed.
    static func clean(_ raw: String) -> String { ImportWireText.line(raw, limit: inputCap) }

    /// Each word: its first letter capitalised, the rest lower case ("DON'T" -> "Don't"); a word that starts with a digit
    /// is all lower case ("10AM" -> "10am").
    static func titleCase(_ text: String) -> String {
        text.split(separator: " ", omittingEmptySubsequences: false).map { word -> String in
            if word.first?.isNumber == true { return word.lowercased() }
            var out = ""
            var seenLetter = false
            for ch in word {
                guard ch.isLetter else {
                    out.append(ch)
                    continue
                }
                out += seenLetter ? ch.lowercased() : ch.uppercased()
                seenLetter = true
            }
            return out
        }.joined(separator: " ")
    }

    /// At most `limit` characters, cut at the last space inside the limit (one long word is cut hard).
    static func cut(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        let head = String(text.prefix(limit))
        let trim = CharacterSet(charactersIn: " ,;:-–—·")
        if text[text.index(text.startIndex, offsetBy: limit)] == " " { return head.trimmingCharacters(in: trim) }
        if let space = head.lastIndex(of: " ") {
            let words = String(head[..<space]).trimmingCharacters(in: trim)
            if !words.isEmpty { return words }
        }
        return head
    }

    /// Word overlap of two titles (the server's `_import_jaccard`: letters and digits, case-folded).
    static func titleJaccard(_ a: String, _ b: String) -> Double {
        let ta = tokens(a)
        let tb = tokens(b)
        if ta.isEmpty && tb.isEmpty { return 1 }
        return Double(ta.intersection(tb).count) / Double(ta.union(tb).count)
    }

    static func tokens(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    /// "10:00–18:00", "19:00" (start only), nil (no time).
    static func timeRange(_ event: CaptureEvent) -> String? {
        guard let s = event.start else { return nil }
        guard let e = event.end else { return CaptureClock.hhmm(s) }
        return CaptureClock.hhmm(s) + "–" + CaptureClock.hhmm(e)
    }

    /// A printed end on its own ("18:00"; 1440 stays "24:00" as printed).
    static func untilTime(_ minutes: Int) -> String { minutes == 1440 ? "24:00" : CaptureClock.hhmm(minutes) }

    /// For the note to the model: "Sat 31 Oct 10:00", "Fri 6 Nov", "Thu 14 Jan 2027 at 19:30" (another year), "" (no
    /// date). "at" keeps a year and a time apart (the sealer reads "2027 19" as an account number).
    static func when(_ event: CaptureEvent, now: Date, zone: TimeZone) -> String {
        guard let day = event.day else { return "" }
        let otherYear = day.year != CaptureClock.wall(now, zone: zone).day.year
        let label = CaptureClock.dayLabel(day, year: otherYear)
        guard let s = event.start else { return label }
        return label + (otherYear ? " at " : " ") + CaptureClock.hhmm(s)
    }
}

// MARK: - The vault note (design §2.8)

enum CaptureMemoryNote {
    /// "Added to calendar: Northbridge Hackathon, Sat 31 Oct 2026 at 10:00–18:00, Shoreditch Town Hall (from a photo)."
    /// At most `MemoryLimits.voiceText` characters. The text keeps sealed values whole (a booking reference): the vault
    /// seals them with the imported-text rules (`MemorySealer.sealImported`). "at" / "by" / "until" keep the year and the
    /// time apart.
    static func text(_ event: CaptureEvent, want: CaptureWant) -> String {
        var parts = [event.title]
        if let day = event.day {
            var when = CaptureClock.dayLabel(day, year: true)
            if let s = event.start {
                when += event.kind == .event ? " at " + (CaptureText.timeRange(event) ?? "") : " by " + CaptureClock.hhmm(s)
            } else if let until = event.until {
                when += " until " + CaptureText.untilTime(until)
            }
            parts.append(when)
        }
        if let place = event.place { parts.append(place) }
        let text = (want == .calendar ? "Added to calendar: " : "Added to reminders: ") + parts.joined(separator: ", ")
            + (event.source == .words ? " (from what you said)." : " (from a photo).")
        guard text.count > MemoryLimits.voiceText else { return text }
        return String(text.prefix(MemoryLimits.voiceText - 1)) + "."
    }
}
