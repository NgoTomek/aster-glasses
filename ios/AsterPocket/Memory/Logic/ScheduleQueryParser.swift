// Patch M5 `schedule` tool, phone side (docs/memory-import-m5/SPEC.md rev 2 §5.5; BUILD_PLAN P3, owner R).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). A port of `parse_time`, `parse_day`, `resolve_args` and
// `schedule_tool` in `docs/memory-import-m5/fixtures/reference_resolver.py` (T15 replays its `parser`, `times` and tool
// scenarios). The model passes the wearer's own words for `day` and `time`; the phone does the date arithmetic:
// - a weekday means the next such day; for `free` today counts only when the time is still ahead ("Thursday 2pm"
//   asked on Thursday at 15:00 is next Thursday); for `day` / `week` today counts (the day has not ended);
// - a bare hour from 1 to 6 (no am/pm, not zero-padded) is pm ("half four" -> 16:30, "2" -> 14:00, "06:30" stays);
// - no day with a time: today when the time is ahead, else tomorrow;
// - anything unparseable -> `{error: "which_day"}`, and the model asks in five words or fewer.
// `ScheduleTool.run` answers from `ScheduleResolver` (local, no network) with at most 8 items and builds the lens card
// (M4 rule 1: next/now -> time, day/week -> list, free -> fact). The caller masks every string. Nothing here logs.

import Foundation

enum ScheduleAsk: String, Equatable, Sendable, CaseIterable {
    case next, now, day, free, week, find
}

struct ScheduleToolArgs: Equatable, Sendable {
    var ask: ScheduleAsk
    var day: String?
    var time: String?
    var minutes: Int?
    var query: String?

    /// The tool's JSON arguments (SPEC §5.5 schema); nil when `ask` is missing or unknown.
    static func parse(_ arguments: String) -> ScheduleToolArgs? {
        guard let a = JSONValue.decode(Data(arguments.utf8)) else { return nil }
        return from(a)
    }

    /// Track cal (s1023): the same with the words a model may use for `ask` ("today", "tomorrow", "show", "calendar",
    /// "agenda", "list" -> day; "busy", "availability" -> free; "next_event", "upcoming" -> next; any case) and
    /// `minutes` as text. A day word given as the ask becomes the day. `{}` and a non-text ask stay invalid.
    /// Review fix: "this week" / "next week" as the day of a day or week ask is the week ask (this week, or "next monday",
    /// the voice path's words), and a day next / now / find cannot read is dropped (they never use it): the reference
    /// parser reads weekdays and dates only, so "what's on next week?" got "which day?".
    static func lenient(_ arguments: String) -> ScheduleToolArgs? {
        guard case .object(var o)? = JSONValue.decode(Data(arguments.utf8)),
              let raw = o["ask"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        let synonyms: [String: ScheduleAsk] = [
            "today": .day, "tomorrow": .day, "tonight": .day, "show": .day, "calendar": .day, "agenda": .day,
            "diary": .day, "list": .day, "schedule": .day, "busy": .free, "availability": .free, "available": .free,
            "next_event": .next, "upcoming": .next,
        ]
        guard var ask = ScheduleAsk(rawValue: raw) ?? synonyms[raw] else { return nil }
        if ["today", "tomorrow", "tonight"].contains(raw), (o["day"]?.stringValue ?? "").isEmpty { o["day"] = .string(raw) }
        if let day = o["day"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if ask == .day || ask == .week, Self.thisWeekWords.contains(day) {
                ask = .week
                o["day"] = nil
            } else if ask == .day || ask == .week, Self.nextWeekWords.contains(day) {
                ask = .week
                o["day"] = .string("next monday")
            } else if [.next, .now, .find].contains(ask), ScheduleQueryParser.day(day) == nil {
                o["day"] = nil
            }
        }
        o["ask"] = .string(ask.rawValue)
        if let m = o["minutes"]?.stringValue, let n = Int(m.trimmingCharacters(in: .whitespaces)) { o["minutes"] = .int(n) }
        return from(.object(o))
    }

    static let thisWeekWords: Set<String> = ["week", "this week", "the week", "current week", "this week's"]
    static let nextWeekWords: Set<String> = ["next week", "the next week", "following week", "the following week"]

    static func from(_ a: JSONValue) -> ScheduleToolArgs? {
        guard let ask = a["ask"]?.stringValue.flatMap(ScheduleAsk.init(rawValue:)) else { return nil }
        func text(_ k: String, _ cap: Int) -> String? {
            guard let s = a[k]?.stringValue else { return nil }
            return String(s.prefix(cap))
        }
        var minutes = a["minutes"]?.intValue
        // Crash fix (24 Oct): `Int(v)` traps beyond Int's range (a model can send 1e300). A number that is not a whole Int
        // is clamped into the free ask's 5-600 minute window first, the window `ScheduleQueryParser.resolve` applies
        // anyway (the reference's `max(5, min(600, int(minutes)))`, so a huge number is the longest window, as there); a
        // fraction inside it truncates as before (59.5 -> 59). JSON carries no NaN or infinity; one would be ignored.
        if minutes == nil, let d = a["minutes"], case .double(let v) = d, v.isFinite { minutes = Int(min(max(v, 5), 600)) }
        return ScheduleToolArgs(ask: ask, day: text("day", 40), time: text("time", 40), minutes: minutes, query: text("query", 80))
    }
}

/// What the parser resolved the wearer's words to (the reference's question).
struct ScheduleQuery: Equatable, Sendable {
    var ask: ScheduleAsk
    /// `day` / `week`: the local day asked about.
    var day: LocalDay?
    /// `free`: the start asked about.
    var start: Date?
    var minutes: Int = 60
    var query: String?
    /// "Thu 8 Oct 14:00" / "Thu 8 Oct" / "week of Mon 5 Oct": the model says the date it answered for.
    var resolved: String
    /// Review fix: the wearer asked about a class (class, lecture, lab, seminar, tutorial): timetable entries only,
    /// never a calendar event (the reference's `filter: class`).
    var classesOnly = false
}

enum ScheduleQueryParser {
    static let weekdays: [String: Int] = [
        "mon": 1, "monday": 1, "tue": 2, "tues": 2, "tuesday": 2, "wed": 3, "weds": 3, "wednesday": 3,
        "thu": 4, "thur": 4, "thurs": 4, "thursday": 4, "fri": 5, "friday": 5, "sat": 6, "saturday": 6,
        "sun": 7, "sunday": 7,
    ]
    static let numberWords: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "eleven": 11, "twelve": 12,
    ]

    enum Failure: String, Error, Equatable, Sendable { case whichDay = "which_day" }

    // MARK: Time

    private static func hourWord(_ t: String) -> Int? {
        if !t.isEmpty, t.allSatisfy({ $0.isASCII && $0.isNumber }) { return Int(t) }
        return numberWords[t]
    }

    /// A bare hour from 1 to 6 is afternoon.
    static func pmRule(_ h: Int) -> Int { (1...6).contains(h) ? h + 12 : h }

    private static func fullMatch(_ pattern: String, _ text: String) -> [String?]? {
        guard let re = try? NSRegularExpression(pattern: "^(?:" + pattern + ")$") else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
    }

    /// The reference's `parse_time`: "HH:MM" (zero-padded hours are 24 h as written), "2pm", "1.30pm", "9am", "2",
    /// "half four", "quarter past three", "quarter to five", "noon", "midday", "midnight"; nil when unparseable.
    static func time(_ text: String?) -> (hour: Int, minute: Int)? {
        guard let text else { return nil }
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "o'clock", with: "").replacingOccurrences(of: "at ", with: "")
        t = t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if t == "noon" || t == "midday" { return (12, 0) }
        if t == "midnight" { return (0, 0) }
        if let m = fullMatch(#"half (?:past )?(\w+)"#, t), let w = m[1], let h = hourWord(w) {
            return (1...12).contains(h) ? (pmRule(h), 30) : nil
        }
        if let m = fullMatch(#"quarter (past|to) (\w+)"#, t), let w = m[2], let h = hourWord(w) {
            guard (1...12).contains(h) else { return nil }
            return m[1] == "past" ? (pmRule(h), 15) : (pmRule(h > 1 ? h - 1 : 12), 45)
        }
        if let m = fullMatch(#"(\d{1,2})(?:[:.](\d{2}))? ?(am|pm)?"#, t), let hs = m[1], var h = Int(hs) {
            let mi = Int(m[2] ?? "0") ?? 99
            guard mi <= 59 else { return nil }
            if let suffix = m[3] {
                guard (1...12).contains(h) else { return nil }
                h = suffix == "am" ? (h == 12 ? 0 : h) : (h == 12 ? 12 : h + 12)
            } else if !hs.hasPrefix("0") {
                h = pmRule(h)
            }
            return h <= 23 ? (h, mi) : nil
        }
        if let h = numberWords[t] { return (pmRule(h), 0) }
        return nil
    }

    // MARK: Day

    enum DaySpec: Equatable, Sendable {
        case none
        case offset(Int)
        case date(LocalDay)
        case weekday(Int)
        /// "next Monday": a weekday that is never today (review fix: asked on a Monday it is a week ahead).
        case nextWeekday(Int)
    }

    /// The reference's `parse_day`; nil when unparseable.
    static func day(_ text: String?) -> DaySpec? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return DaySpec.none }
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var next = false
        for prefix in ["on ", "this ", "next "] where t.hasPrefix(prefix) {
            t = String(t.dropFirst(prefix.count))
            next = prefix == "next "
            break
        }
        if t == "today" || t == "tonight" { return .offset(0) }
        if t == "tomorrow" { return .offset(1) }
        if let w = weekdays[t] { return next ? .nextWeekday(w) : .weekday(w) }
        if fullMatch(#"\d{4}-\d{2}-\d{2}"#, t) != nil { return LocalDay(iso: t).map { .date($0) } }
        return nil
    }

    /// Words that ask for a class (singular or plural).
    static let classKinds: Set<String> = ["class", "lecture", "lab", "seminar", "tutorial", "practical", "workshop"]

    static func classWords(_ query: String?) -> Bool {
        ScheduleText.words(query).contains { classKinds.contains(ScheduleText.rstripS($0)) || classKinds.contains($0) }
    }

    /// The query without the class words ("next lab" -> nil): used when the kind word matches no title or kind.
    static func strippingClassWords(_ query: String?) -> String? {
        let rest = ScheduleText.words(query).filter { !(classKinds.contains(ScheduleText.rstripS($0)) || classKinds.contains($0)) }
        return rest.isEmpty ? nil : rest.joined(separator: " ")
    }

    // MARK: Resolve

    static func dayLabel(_ d: LocalDay, zone: TimeZone) -> String {
        ScheduleClock.dayLabel(d.at(hour: 12, minute: 0, in: zone), in: zone)
    }

    /// The reference's `resolve_args`: the wearer's words -> a question in `zone`.
    static func resolve(_ args: ScheduleToolArgs, now: Date, zone: TimeZone) -> Result<ScheduleQuery, Failure> {
        let daySpec = day(args.day)
        let timeGiven = !(args.time ?? "").isEmpty
        let hm = timeGiven ? time(args.time) : nil
        guard let daySpec, !timeGiven || hm != nil else { return .failure(.whichDay) }
        let today = LocalDay.of(now, in: zone)
        switch args.ask {
        case .next, .now, .find:
            let resolved = dayLabel(today, zone: zone) + " " + ScheduleClock.hhmm(now, in: zone)
            var q = ScheduleQuery(ask: args.ask, query: (args.query ?? "").isEmpty ? nil : args.query, resolved: resolved)
            q.classesOnly = args.ask == .next && classWords(args.query)
            return .success(q)
        case .day, .week:
            let d: LocalDay
            switch daySpec {
            case .none: d = today
            case .offset(let n): d = today.adding(days: n)
            case .date(let x): d = x
            case .weekday(let w): d = today.adding(days: ((w - today.isoWeekday) % 7 + 7) % 7)
            case .nextWeekday(let w):
                let ahead = ((w - today.isoWeekday) % 7 + 7) % 7
                d = today.adding(days: ahead == 0 ? 7 : ahead)
            }
            let resolved = args.ask == .week ? "week of " + dayLabel(d.monday, zone: zone) : dayLabel(d, zone: zone)
            return .success(ScheduleQuery(ask: args.ask, day: d, resolved: resolved))
        case .free:
            let minutes = max(5, min(600, args.minutes ?? 60))
            let start: Date
            if let hm {
                func at(_ d: LocalDay) -> Date { d.at(hour: hm.hour, minute: hm.minute, in: zone) }
                switch daySpec {
                case .none:
                    start = at(today) <= now ? at(today.adding(days: 1)) : at(today)
                case .offset(let n): start = at(today.adding(days: n))
                case .date(let x): start = at(x)
                case .weekday(let w):
                    let ahead = ((w - today.isoWeekday) % 7 + 7) % 7
                    start = at(today.adding(days: ahead)) <= now ? at(today.adding(days: ahead + 7)) : at(today.adding(days: ahead))
                case .nextWeekday(let w):
                    let ahead = ((w - today.isoWeekday) % 7 + 7) % 7
                    start = at(today.adding(days: ahead == 0 ? 7 : ahead))
                }
            } else {
                guard daySpec == .none else { return .failure(.whichDay) }
                start = now
            }
            let resolved = dayLabel(LocalDay.of(start, in: zone), zone: zone) + " " + ScheduleClock.hhmm(start, in: zone)
            return .success(ScheduleQuery(ask: .free, start: start, minutes: minutes, resolved: resolved))
        }
    }
}

// MARK: - Tool run

/// Inputs the phone gives the tool (built by `UpcomingSource.scheduleInput`).
struct ScheduleToolInput: Sendable {
    var snapshot: ScheduleSnapshot
    /// Phone-calendar events around the next 14 days (empty when denied or off).
    var calendar: [ScheduleCalendarEvent] = []
    var notes: [ScheduleNote] = []
    var zone: TimeZone
    /// Track cal (Critique B4): the local days the calendar read covers; a day outside it was never read and must not
    /// look free. nil = unknown (tests, previews): every day counts as read.
    var calendarWindow: ClosedRange<LocalDay>? = nil
    /// Track cal (Critique B5): what the calendar read could see (access, a locked phone, the raw EventKit count).
    var calendarRead: CalendarRead? = nil

    var resolver: ScheduleResolver { ScheduleResolver(snapshot: snapshot, calendar: calendar, notes: notes, zone: zone) }
}

struct ScheduleToolOutcome: Equatable, Sendable {
    /// The tool output (unmasked; the caller masks every string).
    var output: JSONValue
    /// The items behind the output (cards, tests).
    var items: [ScheduleOccurrence]
    /// The lens card (M4 rule 1), nil when there is nothing to show.
    var card: LensContent?
    /// The answer type of the card: `.time`, `.list` or `.fact`.
    var visual: VisualKind?
}

enum ScheduleTool {
    static let maxItems = ScheduleResolver.toolItemCap

    /// "2026-10-08T12:00:00+01:00" in `zone` (the reference's `isoformat()`).
    static func iso(_ date: Date, zone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = zone
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"
        return f.string(from: date)
    }

    /// One result item: `{start, end, title, location, source, hedged, note}` (the reference's `_tool_item`).
    static func itemJSON(_ o: ScheduleOccurrence, zone: TimeZone) -> JSONValue {
        var note: JSONValue = .null
        if let n = o.note {
            note = .object(["id": n.id.map { .string($0.uuidString.lowercased()) } ?? .null,
                            "room": n.room.map { .string($0) } ?? .null, "time": n.time.map { .string($0) } ?? .null,
                            "said": .string(n.spoken)])
        }
        return .object(["start": .string(iso(o.start, zone: zone)), "end": .string(iso(o.end, zone: zone)),
                        "title": .string(o.title), "location": o.location.map { .string($0) } ?? .null,
                        // Review fix: the lens's hedge (a room-only note moves the room, not the time).
                        "source": .string(o.source.rawValue), "hedged": .bool(o.timeHedged || o.note?.time != nil),
                        "note": note])
    }

    /// Run one `schedule` call (the reference's `schedule_tool`, plus the lens card).
    static func run(_ args: ScheduleToolArgs, input: ScheduleToolInput, now: Date) -> ScheduleToolOutcome {
        let zone = input.zone
        let q: ScheduleQuery
        switch ScheduleQueryParser.resolve(args, now: now, zone: zone) {
        case .failure(let f):
            return ScheduleToolOutcome(output: ["error": .string(f.rawValue)], items: [], card: nil, visual: nil)
        case .success(let x): q = x
        }
        let r = input.resolver
        let today = LocalDay.of(now, in: zone)
        var out: [String: JSONValue] = ["resolved": .string(q.resolved)]
        var items: [ScheduleOccurrence]
        var card: LensContent?
        var visual: VisualKind?
        switch q.ask {
        case .next:
            var answer = r.next(now, classesOnly: q.classesOnly, query: q.query)
            if answer.next == nil, q.classesOnly {
                // "next class" / "next lecture" when no title or kind carries the word: any timetable entry.
                answer = r.next(now, classesOnly: true, query: ScheduleQueryParser.strippingClassWords(q.query))
            }
            items = answer.next.map { [$0] } ?? []
            if let o = items.first { card = timeCard(o, label: nil, zone: zone, now: now); visual = .time }
        case .now:
            let a = r.now(now)
            items = a.now.isEmpty ? (a.next.map { [$0] } ?? []) : a.now
            if let o = items.first { card = timeCard(o, label: a.now.isEmpty ? "Next" : "Now", zone: zone, now: now); visual = .time }
        case .day:
            items = r.day(q.day ?? today)
            card = listCard(items, topic: ScheduleQueryParser.dayLabel(q.day ?? today, zone: zone), zone: zone, withDay: false)
            if card != nil { visual = .list }
        case .week:
            items = r.week(of: q.day ?? today)
            card = listCard(items, topic: q.resolved.prefix(1).uppercased() + q.resolved.dropFirst(), zone: zone, withDay: true)
            if card != nil { visual = .list }
        case .find:
            items = r.find(q.query, now: now)
            card = listCard(items, topic: q.query ?? "Found", zone: zone, withDay: true)
            if card != nil { visual = .list }
        case .free:
            let a = r.free(q.start ?? now, minutes: q.minutes)
            items = a.conflicts
            out["free"] = .bool(a.free)
            out["free_from"] = a.freeFrom.map { .string($0) } ?? .null
            out["free_until"] = a.freeUntil.map { .string($0) } ?? .null
            let label = a.free ? q.resolved + (a.freeUntil.map { " · until " + $0 } ?? "") : (a.conflicts.first?.title ?? q.resolved)
            card = .fact(value: a.free ? "Free" : "Busy", label: LensText.cutAtWord(label, limit: CardValidator.factLabelLimit).text,
                         provenance: nil, image: nil)
            visual = .fact
        }
        let hasSets = !input.snapshot.activeSets.isEmpty
        let termOver = items.isEmpty && r.termOver(on: today)
        out["items"] = .array(items.prefix(maxItems).map { itemJSON($0, zone: zone) })
        out["term_over"] = .bool(termOver)
        out["no_end_date"] = .bool(r.noEndDate(on: today))
        if items.isEmpty, q.ask != .free {
            out["none_reason"] = .string(termOver ? "term_over" : (!hasSets && input.calendar.isEmpty ? "no_schedule" : "nothing_found"))
        } else {
            out["none_reason"] = .null
        }
        return ScheduleToolOutcome(output: .object(out), items: Array(items.prefix(maxItems)), card: card, visual: visual)
    }

    // MARK: Cards (M4 rule 1)

    /// `time` kind: "12:00" (hedged "12:00?"; "Tue 13:00" on another day) over "Title · Room".
    static func timeCard(_ o: ScheduleOccurrence, label: String?, zone: TimeZone, now: Date) -> LensContent {
        let ev = o.lensEvent(zone: zone)
        var value = o.plainClock(ev.start, phone: zone) + (ev.hedged ? "?" : "") + (o.zoneTag(phone: zone).map { " " + $0 } ?? "")
        let dz = o.shownZone(phone: zone)  // round-2 review fix: the weekday in the clock's own zone
        if LocalDay.of(o.start, in: dz) != LocalDay.of(now, in: dz) {
            value = ScheduleClock.weekdayLabel(o.start, in: dz) + " " + value
        }
        let parts = [label, o.title, o.shownLocation].compactMap { $0 }.filter { !$0.isEmpty }
        return .fact(value: value, label: LensText.cutAtWord(parts.joined(separator: " · "), limit: CardValidator.factLabelLimit).text,
                     provenance: nil, image: nil)
    }

    /// `list` kind: "12:00 Discrete Mathematics…" rows (<= `VisualLimits.listItems`).
    static func listCard(_ occ: [ScheduleOccurrence], topic: String, zone: TimeZone, withDay: Bool) -> LensContent? {
        guard !occ.isEmpty else { return nil }
        let rows = occ.prefix(VisualLimits.listItems).map { o -> String in
            let ev = o.lensEvent(zone: zone)
            let time = o.allDay ? "All day"
                : o.plainClock(ev.start, phone: zone) + (ev.hedged ? "?" : "") + (o.zoneTag(phone: zone).map { " " + $0 } ?? "")
            let day = withDay ? ScheduleClock.weekdayLabel(o.start, in: o.shownZone(phone: zone)) + " " : ""
            return LensText.cutAtWord(day + time + " " + (o.shortTitle ?? o.title), limit: VisualLimits.listItem).text
        }
        return .list(topic: LensText.cutAtWord(topic, limit: VisualLimits.title).text, page: nil, items: Array(rows))
    }
}
