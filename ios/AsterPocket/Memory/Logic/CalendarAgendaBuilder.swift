// Track cal (s1023 C1): the calendar frame's builder (docs/s1023/cal-design.md §2.2, §4 with its Critique).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// One `CalendarRequest` (what was asked, resolved by `ScheduleQueryParser.resolve`: the ONE date parser, Critique M11)
// + the `schedule` tool's input (timetable snapshot, EventKit events, notes) -> one `LensAgenda`. The merge, ranking,
// hedges, zone tags and DST are the resolver's (ScheduleResolver); this file only decides what the frame shows:
// - the hero: today "Now" during an item's first 10 minutes, else "Next"; another day "First"; free / busy;
// - rows: everything else, in the resolver's order (all-day items collapse into one row, Critique m16), past rows
//   marked; the builder never caps (the composer fits the frame, Critique m21, so a phone screen can reuse it);
// - an empty rest-of-today looks ahead to tomorrow; the largest free hour of a day is offered;
// - honesty: a day nobody read (outside the read window, Critique B4) or an empty read while the phone is locked
//   (Critique B5) never reads as free; calendar access that is not full says so in the notice.
// Titles here are the real text (the lens shows real values, Critique M7). Nothing here logs.
// Nothing here is hardware-verified.

import Foundation

/// The phone calendar permission (EventKit), as the frame and the tool output name it.
enum CalendarAccess: String, Equatable, Sendable {
    case full, undetermined, denied, restricted
    case writeOnly = "write_only"
}

/// What one calendar read could see (Critique B5): the access, whether the phone was unlocked (protected data), and the
/// EventKit events read before any filter (logs only).
struct CalendarRead: Equatable, Sendable {
    var access: CalendarAccess = .full
    var protectedData = true
    var rawCount = 0
}

/// What the wearer (or the `schedule` tool) asked for, in local days and instants.
struct CalendarRequest: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case day(LocalDay)
        /// Several days in one batch (Critique M10), sorted, unique.
        case days([LocalDay])
        /// The week holding this day (stored as its Monday).
        case week(LocalDay)
        case next(query: String?, classesOnly: Bool)
        case now
        case free(start: Date, minutes: Int)
    }

    var kind: Kind

    init(_ kind: Kind) {
        switch kind {
        case .week(let d): self.kind = .week(d.monday)
        case .days(let ds): self.kind = .days(Array(Set(ds)).sorted())
        default: self.kind = kind
        }
    }

    /// The resolver's question as a frame request; nil for `find` (its list card stays the M5 card).
    static func from(_ q: ScheduleQuery) -> CalendarRequest? {
        switch q.ask {
        case .day: return q.day.map { CalendarRequest(.day($0)) }
        case .week: return q.day.map { CalendarRequest(.week($0)) }
        case .next: return CalendarRequest(.next(query: q.query, classesOnly: q.classesOnly))
        case .now: return CalendarRequest(.now)
        case .free: return q.start.map { CalendarRequest(.free(start: $0, minutes: q.minutes)) }
        case .find: return nil
        }
    }

    /// One frame per request per wearer turn (`CalendarTurnBook`): the same ask is never sent twice.
    var signature: String {
        switch kind {
        case .day(let d): return "day:" + d.iso
        case .days(let ds): return "days:" + ds.map(\.iso).joined(separator: ",")
        case .week(let m): return "week:" + m.iso
        case .next(let q, let classes): return "next:" + (classes ? "class" : (q ?? "").lowercased())
        case .now: return "now"
        case .free(let start, let minutes): return "free:\(Int(start.timeIntervalSince1970 / 60))/\(minutes)"
        }
    }

    /// Log code (`calendar_agenda.ask`).
    var ask: String {
        switch kind {
        case .day: return "day"
        case .days: return "span"
        case .week: return "week"
        case .next: return "next"
        case .now: return "now"
        case .free: return "free"
        }
    }

    /// The local days whose calendar the answer needs (Critique B4: the input must have read them). The reader starts at
    /// the week's Monday, so the resolver's few hours of look-back are always read too.
    func window(now: Date, zone: TimeZone) -> ClosedRange<LocalDay> {
        let today = LocalDay.of(now, in: zone)
        switch kind {
        case .day(let d): return d...d
        case .days(let ds): return (ds.first ?? today)...(ds.last ?? today)
        case .week(let m): return m...m.adding(days: 6)
        case .next, .now: return today...today.adding(days: ScheduleResolver.findDays)
        case .free(let start, _):
            let d = LocalDay.of(start, in: zone)
            return d...d
        }
    }

    /// The local days one calendar read covers for `window`: from the Monday before the day ahead of it (the resolver
    /// looks a few hours back, a free ask at 00:30) to a week after it. Review fix: never from today to a far date, so
    /// a date months away reads a few weeks, not every day in between (`UpcomingSource.scheduleInput(at:covering:)`).
    static func readSpan(for window: ClosedRange<LocalDay>) -> ClosedRange<LocalDay> {
        window.lowerBound.adding(days: -1).monday...window.upperBound.adding(days: 7)
    }
}

enum CalendarAgendaBuilder {
    struct Options: Equatable, Sendable {
        var uses24Hour = true
        /// "No end date on this timetable" (the tool path decides it once a day).
        var noEndDateNotice = false
    }

    /// One meta line with its icon at the conservative widths (<= 27 characters): the notice is never dropped, so it
    /// must never cost the walking frame a second row. The phone's spoken line says what to do.
    static let lockedNotice = "Locked · calendar unread"
    static let undeterminedNotice = "Calendar not allowed yet"
    static let offNotice = "Calendar off in Settings"
    static let noEndDateNotice = "Timetable has no end date"
    /// A place on a row is cut to this (the title gets the room).
    static let placeLimit = 12
    /// The free line needs a gap of at least this long between two busy items.
    static let freeGapSeconds: Double = 3600

    static func build(_ request: CalendarRequest, input: ScheduleToolInput, now: Date,
                      options: Options = Options()) -> LensAgenda {
        var b = Builder(input: input, now: now, options: options)
        var a: LensAgenda
        switch request.kind {
        case .day(let d): a = b.day(d)
        case .days(let ds): a = b.span(ds)
        case .week(let m): a = b.week(m)
        case .next(let query, let classes): a = b.next(query: query, classesOnly: classes)
        case .now: a = b.nowAsk()
        case .free(let start, let minutes): a = b.free(start, minutes: minutes)
        }
        a.signature = request.signature
        a.unverified = b.unverified
        a.notice = b.notice
        return a
    }

    /// The access line for the frame's footer, or nil when the calendar was readable.
    static func notice(read: CalendarRead?, unverified: Bool, noEndDate: Bool) -> String? {
        switch read?.access ?? .full {
        case .undetermined: return undeterminedNotice
        case .denied, .restricted, .writeOnly: return offNotice
        case .full: break
        }
        if unverified { return lockedNotice }
        return noEndDate ? noEndDateNotice : nil
    }

    // MARK: Builder

    private struct Builder {
        let input: ScheduleToolInput
        let now: Date
        let zone: TimeZone
        let today: LocalDay
        let r: ScheduleResolver
        let clock: LensV2Context
        let unverified: Bool
        /// An empty answer can be said as "free" / "nothing": the calendar was fully readable.
        let trustEmpty: Bool
        let notice: String?
        private(set) var counts = LensAgenda.Counts()

        init(input: ScheduleToolInput, now: Date, options: Options) {
            self.input = input
            self.now = now
            zone = input.zone
            today = LocalDay.of(now, in: input.zone)
            r = input.resolver
            var c = LensV2Context()
            c.timeZone = input.zone
            c.uses24HourClock = options.uses24Hour
            clock = c
            let read = input.calendarRead
            let access = read?.access ?? .full
            unverified = access == .full && read?.protectedData == false && input.calendar.isEmpty
            trustEmpty = access == .full && !unverified
            notice = CalendarAgendaBuilder.notice(read: read, unverified: unverified, noEndDate: options.noEndDateNotice)
        }

        // MARK: Text

        func time(_ d: Date) -> String { clock.clock(d) }

        /// "12:00", "12:00?" (hedged), "09:00 UK" (another zone); a time note moves the shown start.
        func time(_ o: ScheduleOccurrence) -> String {
            let e = o.lensEvent(zone: zone)
            return clock.eventClock(e, hedged: e.hedged)
        }

        func dayLabel(_ d: LocalDay) -> String { ScheduleQueryParser.dayLabel(d, zone: zone) }

        func weekday(_ d: LocalDay) -> String { ScheduleClock.weekdayLabel(d.at(hour: 12, minute: 0, in: zone), in: zone) }

        /// "Today · Thu 22 Oct", "Tomorrow · Fri 23 Oct", "Yesterday · …", "Mon 26 Oct".
        func dayTitle(_ d: LocalDay) -> String {
            switch today.days(to: d) {
            case 0: return "Today · " + dayLabel(d)
            case 1: return "Tomorrow · " + dayLabel(d)
            case -1: return "Yesterday · " + dayLabel(d)
            default: return dayLabel(d)
            }
        }

        /// The spoken name of a day: "today", "tomorrow", "Friday" (this week or next), "Monday 2 November".
        func spokenDay(_ d: LocalDay) -> String {
            let ahead = today.days(to: d)
            if ahead == 0 { return "today" }
            if ahead == 1 { return "tomorrow" }
            if ahead == -1 { return "yesterday" }
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = zone
            f.dateFormat = (1...6).contains(ahead) ? "EEEE" : "EEEE d MMMM"
            return f.string(from: d.at(hour: 12, minute: 0, in: zone))
        }

        /// "19-25 Oct" / "26 Oct-1 Nov".
        func range(_ from: LocalDay, _ to: LocalDay) -> String {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = zone
            f.dateFormat = "d MMM"
            let a = f.string(from: from.at(hour: 12, minute: 0, in: zone))
            let b = f.string(from: to.at(hour: 12, minute: 0, in: zone))
            if from.month == to.month { return "\(from.day)-" + b }
            return a + "-" + b
        }

        func place(_ o: ScheduleOccurrence) -> String? {
            guard let p = o.shownLocation?.trimmingCharacters(in: .whitespaces), !p.isEmpty else { return nil }
            return LensText.cutAtWord(p, limit: CalendarAgendaBuilder.placeLimit).text
        }

        func shownDay(_ o: ScheduleOccurrence) -> LocalDay { LocalDay.of(o.start, in: o.shownZone(phone: zone)) }

        // MARK: Counting

        mutating func count(_ items: [ScheduleOccurrence]) {
            for o in items {
                counts.items += 1
                if o.allDay { counts.allDay += 1 }
                switch o.source {
                case .calendar: counts.calendar += 1
                case .timetable: counts.timetable += 1
                case .booking: counts.booking += 1
                }
            }
        }

        // MARK: Rows

        /// One timed row on `day` (a running one reads "Now", one that began on an earlier day "Until 10:00").
        func row(_ o: ScheduleOccurrence, on day: LocalDay, weekdayLead: Bool = false) -> LensAgenda.Row {
            let start = day.startOfDay(in: zone)
            let end = day.adding(days: 1).startOfDay(in: zone)
            var lead: String
            if o.allDay || (o.start < start && o.end >= end) {
                lead = "All day"
            } else if day == today, o.start <= now, now < o.end {
                lead = "Now"
            } else if o.start < start {
                lead = "Until " + time(o.end)
            } else {
                lead = time(o)
            }
            if weekdayLead { lead = weekday(day) + (lead == "All day" ? " · All day" : " " + lead) }
            let past = day < today || (day == today && o.end <= now)
            return LensAgenda.Row(lead: lead, title: o.title, shortTitle: o.shortTitle, trailing: place(o), past: past)
        }

        /// All-day items collapse into one row ("All day · Bank holiday +1"), first in the list.
        func allDayRow(_ items: [ScheduleOccurrence], day: LocalDay, weekdayLead: Bool = false) -> LensAgenda.Row? {
            guard let first = items.first else { return nil }
            let more = items.count > 1 ? " +\(items.count - 1)" : ""
            let lead = weekdayLead ? weekday(day) + " · All day" : "All day"
            return LensAgenda.Row(lead: lead, title: first.title + more, shortTitle: first.shortTitle.map { $0 + more },
                                  trailing: nil, past: day < today)
        }

        func rows(_ items: [ScheduleOccurrence], on day: LocalDay, excluding hero: ScheduleOccurrence?,
                  weekdayLead: Bool = false) -> [LensAgenda.Row] {
            let rest = items.filter { $0 != hero }
            let whole = rest.filter { $0.allDay }
            var out: [LensAgenda.Row] = []
            if let a = allDayRow(whole, day: day, weekdayLead: weekdayLead) { out.append(a) }
            out += rest.filter { !$0.allDay }.map { row($0, on: day, weekdayLead: weekdayLead) }
            return out
        }

        // MARK: Hero

        func hero(_ o: ScheduleOccurrence, kind: LensAgenda.HeroKind, withWeekday: Bool = false) -> LensAgenda.Hero {
            let e = o.lensEvent(zone: zone)
            if o.allDay {
                return LensAgenda.Hero(kind: .allDay, label: "", heading: "All day", title: o.title, shortTitle: o.shortTitle,
                                       detail: o.shownLocation, time: nil, hedged: false)
            }
            var heading = time(o)
            if withWeekday { heading = weekday(shownDay(o)) + " " + heading }
            let label: String
            var detail = o.shownLocation
            var until: String?
            switch kind {
            case .now:
                label = "Now"
                until = "until " + time(o.end)
                detail = [until, o.shownLocation].compactMap { $0 }.joined(separator: " · ")
            case .next: label = "Next"
            case .first: label = "First"
            default: label = ""
            }
            let day = shownDay(o)
            var spokenAt = "at " + time(o).replacingOccurrences(of: "?", with: "")
            if e.hedged { spokenAt += ", I think" }
            let word = spokenDay(day)
            let dayPart = day == today ? "" : (["tomorrow", "yesterday"].contains(word) ? word + " " : "on " + word + " ")
            return LensAgenda.Hero(kind: kind, label: label, heading: heading, title: o.title, shortTitle: o.shortTitle,
                                   detail: detail, time: e.start, hedged: e.hedged, spokenWhen: dayPart + spokenAt,
                                   spokenAt: spokenAt, spokenUntil: until)
        }

        /// Today's hero: running in its first 10 minutes ("Now"), else the next to start ("Next"), else a running one.
        /// An item marked free in the calendar is never the hero (Critique m16).
        func todayHero(_ timed: [ScheduleOccurrence]) -> (ScheduleOccurrence, LensAgenda.HeroKind)? {
            let live = timed.filter { $0.end > now && !$0.showsFree }
            let running = live.first { $0.start <= now }
            if let running, now.timeIntervalSince(running.start) < ScheduleResolver.nowHeroSeconds { return (running, .now) }
            if let next = live.first(where: { $0.start > now }) { return (next, .next) }
            if let running { return (running, .now) }
            return nil
        }

        // MARK: Free hour

        /// "Free 15:00-16:00": the largest gap of an hour or more between busy timed items (today: from now on).
        func freeLine(_ timed: [ScheduleOccurrence], on day: LocalDay) -> String? {
            guard trustEmpty else { return nil }
            let busy = timed.filter { !$0.showsFree }.sorted { $0.start < $1.start }
            guard busy.count >= 2 else { return nil }
            var best: (Date, Date)?
            var end = busy[0].end
            for o in busy.dropFirst() {
                let from = day == today ? max(end, now) : end
                if o.start.timeIntervalSince(from) >= CalendarAgendaBuilder.freeGapSeconds,
                   best.map({ o.start.timeIntervalSince(from) > $0.1.timeIntervalSince($0.0) }) ?? true {
                    best = (from, o.start)
                }
                end = max(end, o.end)
            }
            guard let best else { return nil }
            return "Free " + time(best.0) + "-" + time(best.1)
        }

        // MARK: Layouts

        mutating func day(_ d: LocalDay) -> LensAgenda {
            let all = r.day(d)
            count(all)
            let timed = all.filter { !$0.allDay }
            var heroItem: (ScheduleOccurrence, LensAgenda.HeroKind)?
            if d == today {
                // s1025 quality (C1): a today with nothing timed but an all-day item: it leads, as on other days. 25 Oct:
                // a today whose only item was all-day had no hero, so the lens and the phone's line both said "Nothing
                // else today" over the item's own row. s1025 r2 (review should-fix): only when nothing is timed today;
                // after timed items that are over, the evening keeps no hero, "Nothing else today" and tomorrow's start
                // (cal-design §2.3), and nothing that is over is counted.
                heroItem = todayHero(timed)
                    ?? (timed.isEmpty ? all.first(where: \.allDay).map { ($0, LensAgenda.HeroKind.allDay) } : nil)
            } else if let first = timed.first(where: { !$0.showsFree }) ?? timed.first {
                heroItem = (first, .first)
            } else if let whole = all.first(where: \.allDay) {
                heroItem = (whole, .allDay)
            }
            var a = LensAgenda(layout: .day, title: dayTitle(d), signature: "")
            a.rangeWord = spokenDay(d)
            if let (o, kind) = heroItem { a.hero = hero(o, kind: kind) }
            a.rows = rows(all, on: d, excluding: heroItem?.0)
            if heroItem == nil {
                if !trustEmpty {
                    a.emptyLine = "Nothing found"
                } else if d == today {
                    a.emptyLine = all.isEmpty ? "Nothing on today" : "Nothing else today"
                } else {
                    a.emptyLine = d < today ? "Nothing on" : "Free all day"
                }
                if d == today {
                    let tomorrow = d.adding(days: 1)
                    let next = r.day(tomorrow)
                    if !next.isEmpty {
                        a.aheadTitle = dayTitle(tomorrow)
                        a.ahead = rows(next, on: tomorrow, excluding: nil)
                    }
                }
            }
            a.freeLine = freeLine(timed, on: d)
            a.counts = counts
            return a
        }

        mutating func span(_ ds: [LocalDay]) -> LensAgenda {
            let days = ds.isEmpty ? [today] : ds
            var all: [(LocalDay, [ScheduleOccurrence])] = []
            for d in days { all.append((d, r.day(d))) }
            for (_, items) in all { count(items) }
            // The hero: the next item still ahead across the days (none when they are all over).
            let timed = all.flatMap { d, items in items.filter { !$0.allDay && !$0.showsFree }.map { (d, $0) } }
            let heroPair = timed.first { $0.1.start > now }
            let first = days[0], last = days[days.count - 1]
            var a = LensAgenda(layout: .span, title: weekday(first) + " \(first.day)-" + dayLabel(last), signature: "")
            a.rangeWord = "those days"
            if let (d, o) = heroPair { a.hero = hero(o, kind: .next, withWeekday: d != today) }
            for (d, items) in all { a.rows += rows(items, on: d, excluding: heroPair?.1, weekdayLead: true) }
            if heroPair == nil, a.rows.isEmpty { a.emptyLine = trustEmpty ? "Nothing on" : "Nothing found" }
            a.counts = counts
            return a
        }

        mutating func week(_ monday: LocalDay) -> LensAgenda {
            var a = LensAgenda(layout: .week, title: "", signature: "")
            let thisWeek = today.monday
            let span = range(monday, monday.adding(days: 6))
            switch thisWeek.days(to: monday) {
            case 0: a.title = "This week · " + span; a.rangeWord = "this week"
            case 7: a.title = "Next week · " + span; a.rangeWord = "next week"
            case -7: a.title = "Last week · " + span; a.rangeWord = "last week"
            default: a.title = "Week · " + span; a.rangeWord = "that week"
            }
            var everything: [ScheduleOccurrence] = []
            for i in 0..<7 {
                let d = monday.adding(days: i)
                let items = r.day(d)
                everything += items.filter { o in !everything.contains(o) }
                let timed = items.filter { !$0.allDay }
                let lead = timed.first(where: { !$0.showsFree }) ?? timed.first
                var day = LensAgenda.Day(label: weekday(d) + " \(d.day)", first: "", trailing: nil,
                                         today: d == today, past: d < today, free: items.isEmpty)
                if let o = lead {
                    day.first = o.shortTitle ?? o.title
                    day.trailing = time(o) + (items.count > 1 ? " +\(items.count - 1)" : "")
                } else if let whole = items.first {
                    day.first = whole.shortTitle ?? whole.title
                    day.trailing = items.count > 1 ? "+\(items.count - 1)" : nil
                } else {
                    day.first = trustEmpty ? "Free" : "—"
                }
                a.days.append(day)
            }
            count(everything)
            let timed = everything.filter { !$0.allDay && !$0.showsFree }
            if let (o, kind) = todayHero(timed.filter { shownDay($0) >= today }) {
                a.hero = hero(o, kind: kind, withWeekday: shownDay(o) != today)
            } else if monday.adding(days: 6) < today {
                // A week that is over: its days say what was on; no hero.
            } else if !trustEmpty {
                a.emptyLine = "Nothing found"
            } else {
                a.emptyLine = everything.isEmpty ? "Nothing this week" : "Nothing else this week"
            }
            a.counts = counts
            return a
        }

        mutating func free(_ start: Date, minutes: Int) -> LensAgenda {
            let answer = r.free(start, minutes: minutes)
            let d = LocalDay.of(start, in: zone)
            let items = r.day(d)
            count(items)
            let dayWord = today.days(to: d) == 0 ? "Today" : (today.days(to: d) == 1 ? "Tomorrow" : dayLabel(d))
            var a = LensAgenda(layout: .free, title: dayWord + " · " + time(start), signature: "")
            let conflict = answer.conflicts.first
            if let c = conflict {
                var h = hero(c, kind: .busy)
                h.label = ""
                h.heading = "Busy"
                h.detail = time(c) + "-" + time(c.end) + (place(c).map { " · " + $0 } ?? "")
                a.hero = h
            } else if trustEmpty {
                let until = items.filter { !$0.allDay && !$0.showsFree && $0.start >= start }.min { $0.start < $1.start }
                let line = until.map { "until " + time($0) }
                a.hero = LensAgenda.Hero(kind: .free, label: "", heading: "Free", detail: line ?? "rest of the day", time: nil,
                                         spokenUntil: line)
            } else {
                a.hero = LensAgenda.Hero(kind: .unknown, label: "", heading: "Can't check", time: nil)
            }
            a.rows = rows(items, on: d, excluding: conflict)
            a.counts = counts
            return a
        }

        mutating func next(query: String?, classesOnly: Bool) -> LensAgenda {
            var answer = r.next(now, classesOnly: classesOnly, query: query)
            if answer.next == nil, classesOnly {
                answer = r.next(now, classesOnly: true, query: ScheduleQueryParser.strippingClassWords(query))
            }
            guard let o = answer.next else {
                var a = LensAgenda(layout: .next, title: classesOnly ? "Next class" : "Next", signature: "")
                a.classesOnly = classesOnly
                a.emptyLine = !trustEmpty ? "Nothing found" : (classesOnly ? "No classes coming up" : "Nothing coming up")
                return a
            }
            let d = shownDay(o)
            var a = LensAgenda(layout: .next, title: dayTitle(d), signature: "")
            a.classesOnly = classesOnly
            a.rangeWord = spokenDay(d)
            a.hero = hero(o, kind: .next, withWeekday: d != today)
            let after = r.day(d).filter { !$0.allDay && $0 != o && $0.start >= o.start && $0.end > now }
            count([o] + after)
            a.rows = after.map { row($0, on: d) }
            a.counts = counts
            return a
        }

        mutating func nowAsk() -> LensAgenda {
            let answer = r.now(now)
            var a = LensAgenda(layout: .next, title: dayTitle(today), signature: "")
            a.rangeWord = "today"
            if let o = answer.now.first(where: { !$0.showsFree }) ?? answer.now.first {
                a.hero = hero(o, kind: .now)
                let after = r.day(today).filter { !$0.allDay && $0 != o && $0.start > now }
                count([o] + after)
                a.rows = after.map { row($0, on: today) }
            } else if let n = answer.next {
                a.hero = hero(n, kind: .next, withWeekday: shownDay(n) != today)
                count([n])
            } else {
                a.emptyLine = trustEmpty ? "Nothing right now" : "Nothing found"
            }
            a.counts = counts
            return a
        }
    }
}
