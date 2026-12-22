// Patch M5 iCal import (docs/memory-import-m5/SPEC.md rev 2 §3.4). Owner P5. Pure (Foundation), compiled into
// AsterPocketTests.
//
// `.ics` files (share, Files, Paste) and feed snapshots are parsed ON THE PHONE with no model: VEVENT with
// DTSTART / DTEND (TZID, UTC or floating), DURATION, SUMMARY, LOCATION, RRULE (FREQ=WEEKLY with BYDAY, INTERVAL,
// UNTIL, COUNT; FREQ=DAILY with INTERVAL, COUNT / UNTIL), EXDATE, RDATE and RECURRENCE-ID overrides. The events
// become ONE set (`kind: classes` when >= 3 weekly events, else `other`) with `validToSource: ical`; entries are
// `agreement: both`, `timePrinted: true`, never `check`. Unsupported rules (FREQ=MONTHLY, BYSETPOS, BYMONTHDAY…) keep
// those events as `dates`, expanded for 16 weeks (a plain monthly/yearly repeat is expanded; anything else keeps its
// first date and RDATEs).
//
// Every event is expanded to concrete occurrences in its own zone (wall clock, so DST is right), converted to the
// set's zone, then folded back: occurrences on the same weekday, time, title and room one week apart become an entry
// with `dateRanges`; isolated ones become a dated entry. So EXDATE (reading week) and overrides are exact.
// Open-ended rules stop 16 weeks after import; past occurrences older than 28 days are dropped.
// All-day events are not schedule entries (they head the day list from the calendar, SPEC §5.1) and are skipped.
// Nothing here logs titles, rooms or URLs.

import Foundation

struct ICalDateTime: Equatable, Sendable {
    var year: Int, month: Int, day: Int
    var hour: Int = 0, minute: Int = 0, second: Int = 0
    var dateOnly = false
    var utc = false
    var tzid: String?
}

struct ICalEvent: Equatable, Sendable {
    var uid: String?
    var summary: String = ""
    var location: String?
    var start: ICalDateTime?
    var end: ICalDateTime?
    var durationSeconds: Int?
    var rrule: [String: String]?
    var exdates: [ICalDateTime] = []
    var rdates: [ICalDateTime] = []
    var recurrenceId: ICalDateTime?
    var cancelled = false
}

struct ICalImport: Equatable, Sendable {
    var set: ScheduleSet
    var entries: [ScheduleEntry]
    /// Counts only (for the log): all-day events skipped, events whose rule was not fully supported.
    var skippedAllDay: Int
    var unsupportedRules: Int
}

enum ICalParser {
    static let pastDays = 28
    static let maxOccurrencesPerEvent = 400
    static let maxEvents = 2_000
    /// The longest DURATION read (366 days); a longer one is unreadable, like a malformed one.
    static let maxDurationSeconds = 366 * 86_400

    // MARK: Lexing

    /// RFC 5545 unfolding: a line starting with a space or tab continues the previous one.
    static func unfold(_ text: String) -> [String] {
        var out: [String] = []
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if let first = line.first, first == " " || first == "\t", !out.isEmpty {
                out[out.count - 1] += line.dropFirst()
            } else if !line.isEmpty {
                out.append(line)
            }
        }
        return out
    }

    /// "NAME;P=V;Q=\"x:y\":VALUE" -> (NAME, [P: V], VALUE).
    static func split(_ line: String) -> (name: String, params: [String: String], value: String)? {
        var inQuote = false
        var colon: String.Index?
        for i in line.indices {
            let c = line[i]
            if c == "\"" { inQuote.toggle() }
            if c == ":", !inQuote { colon = i; break }
        }
        guard let colon else { return nil }
        let head = line[..<colon]
        let value = String(line[line.index(after: colon)...])
        var parts = head.split(separator: ";").map(String.init)
        guard !parts.isEmpty else { return nil }
        let name = parts.removeFirst().uppercased()
        var params: [String: String] = [:]
        for p in parts {
            let kv = p.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { params[kv[0].uppercased()] = kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
        }
        return (name, params, value)
    }

    static func unescape(_ text: String) -> String {
        var out = ""
        var escaping = false
        for c in text {
            if escaping {
                switch c {
                case "n", "N": out.append("\n")
                default: out.append(c)
                }
                escaping = false
            } else if c == "\\" {
                escaping = true
            } else {
                out.append(c)
            }
        }
        return out
    }

    static func parseDateTime(_ value: String, params: [String: String]) -> ICalDateTime? {
        let v = value.trimmingCharacters(in: .whitespaces)
        let digits = v.filter(\.isNumber)
        guard digits.count >= 8, let y = Int(digits.prefix(4)), let m = Int(digits.dropFirst(4).prefix(2)),
              let d = Int(digits.dropFirst(6).prefix(2)) else { return nil }
        if params["VALUE"]?.uppercased() == "DATE" || !v.contains("T") {
            return ICalDateTime(year: y, month: m, day: d, dateOnly: true)
        }
        guard digits.count >= 12, let h = Int(digits.dropFirst(8).prefix(2)), let mi = Int(digits.dropFirst(10).prefix(2)) else { return nil }
        let s = digits.count >= 14 ? Int(digits.dropFirst(12).prefix(2)) ?? 0 : 0
        return ICalDateTime(year: y, month: m, day: d, hour: h, minute: mi, second: s, dateOnly: false,
                            utc: v.hasSuffix("Z") || v.hasSuffix("z"), tzid: params["TZID"])
    }

    /// "PT1H30M", "P1D" -> seconds.
    /// Crash fix (24 Oct): the digits and the sum were not checked, so a DURATION that does not fit an Int trapped the
    /// import ("PT99999999999999999999H", "P99999999999999W"), and any Unicode numeral counted as a digit ("京" is
    /// 10^16, so "PT京H" overflowed). Only ASCII 0-9 are digits (RFC 5545's DIGIT); a number or total that does not
    /// fit, or a total over `maxDurationSeconds`, is nil like any other unreadable DURATION.
    static func parseDuration(_ value: String) -> Int? {
        var seconds = 0, number = 0
        var sawP = false, inTime = false, any = false
        var negative = false
        for c in value.uppercased() {
            if c == "-" { negative = true; continue }
            if c == "+" { continue }
            if c == "P" { sawP = true; continue }
            if c == "T" { inTime = true; continue }
            if c.isASCII, let digit = c.wholeNumberValue {
                let (tens, tensOverflow) = number.multipliedReportingOverflow(by: 10)
                let (next, nextOverflow) = tens.addingReportingOverflow(digit)
                if tensOverflow || nextOverflow { return nil }
                number = next
                continue
            }
            let unit: Int
            switch c {
            case "W": unit = 7 * 86_400
            case "D": unit = 86_400
            case "H" where inTime: unit = 3_600
            case "M" where inTime: unit = 60
            case "S" where inTime: unit = 1
            default: return nil
            }
            let (part, partOverflow) = number.multipliedReportingOverflow(by: unit)
            let (total, totalOverflow) = seconds.addingReportingOverflow(part)
            if partOverflow || totalOverflow || total > maxDurationSeconds { return nil }
            seconds = total
            number = 0
            any = true
        }
        guard sawP, any else { return nil }
        return negative ? -seconds : seconds
    }

    static func parseEvents(_ text: String) -> (events: [ICalEvent], calendarName: String?, firstTZID: String?) {
        var events: [ICalEvent] = []
        var current: ICalEvent?
        var name: String?
        var firstTZID: String?
        var depth = 0
        for line in unfold(text) {
            guard let (key, params, value) = split(line) else { continue }
            if key == "BEGIN" {
                if value.uppercased() == "VEVENT", current == nil { current = ICalEvent() } else { depth += current != nil ? 1 : 0 }
                continue
            }
            if key == "END" {
                if value.uppercased() == "VEVENT", depth == 0, let e = current {
                    if events.count < maxEvents { events.append(e) }
                    current = nil
                } else if depth > 0 {
                    depth -= 1
                }
                continue
            }
            if key == "X-WR-CALNAME", current == nil { name = unescape(value) }
            guard current != nil, depth == 0 else { continue }
            if let tz = params["TZID"], firstTZID == nil { firstTZID = tz }
            switch key {
            case "UID": current?.uid = value
            case "SUMMARY": current?.summary = unescape(value)
            case "LOCATION": current?.location = unescape(value)
            case "DTSTART": current?.start = parseDateTime(value, params: params)
            case "DTEND": current?.end = parseDateTime(value, params: params)
            case "DURATION": current?.durationSeconds = parseDuration(value)
            case "STATUS": current?.cancelled = value.uppercased() == "CANCELLED"
            case "RECURRENCE-ID": current?.recurrenceId = parseDateTime(value, params: params)
            case "RRULE":
                var rule: [String: String] = [:]
                for part in value.split(separator: ";") {
                    let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
                    if kv.count == 2 { rule[kv[0].uppercased()] = kv[1].uppercased() }
                }
                current?.rrule = rule
            case "EXDATE":
                for v in value.split(separator: ",") { if let d = parseDateTime(String(v), params: params) { current?.exdates.append(d) } }
            case "RDATE":
                for v in value.split(separator: ",") { if let d = parseDateTime(String(v), params: params) { current?.rdates.append(d) } }
            default: break
            }
        }
        return (events, name, firstTZID)
    }

    // MARK: Zones

    static func zone(_ tzid: String?, fallback: TimeZone) -> TimeZone {
        guard let tzid, !tzid.isEmpty else { return fallback }
        if let z = TimeZone(identifier: tzid) { return z }
        // "/mozilla.org/20070129_1/Europe/London" style prefixes.
        let parts = tzid.split(separator: "/")
        for n in stride(from: min(3, parts.count), through: 2, by: -1) {
            if let z = TimeZone(identifier: parts.suffix(n).joined(separator: "/")) { return z }
        }
        return fallback
    }

    /// The absolute instant of a date-time (floating times use `floating`).
    static func instant(_ dt: ICalDateTime, floating: TimeZone) -> Date? {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = dt.utc ? TimeZone(identifier: "UTC")! : zone(dt.tzid, fallback: floating)
        return c.date(from: DateComponents(year: dt.year, month: dt.month, day: dt.day, hour: dt.hour, minute: dt.minute, second: dt.second))
    }

    // MARK: Expansion

    struct Occurrence: Equatable, Hashable, Sendable {
        /// Local date in the set's zone.
        var date: String
        var start: String
        var end: String
        var title: String
        var location: String?
    }

    /// Imports a calendar file as one schedule set (nil when it holds no timed event).
    static func importSet(text: String, setId: UUID, documentId: UUID, origin: String, defaultTimezone: String,
                          importedAt: Date) -> ICalImport? {
        let parsed = parseEvents(text)
        let fallback = TimeZone(identifier: defaultTimezone) ?? .current
        let setZone = zone(parsed.firstTZID, fallback: fallback)
        var setCalendar = Calendar(identifier: .gregorian)
        setCalendar.timeZone = setZone
        let horizon = importedAt.addingTimeInterval(Double(ScheduleSet.openEndedWeeks * 7 * 86_400))
        let earliest = importedAt.addingTimeInterval(-Double(pastDays * 86_400))

        var masters: [ICalEvent] = []
        var overrides: [ICalEvent] = []
        var skippedAllDay = 0
        for e in parsed.events {
            guard let start = e.start else { continue }
            if start.dateOnly { skippedAllDay += 1; continue }
            if e.recurrenceId != nil { overrides.append(e) } else { masters.append(e) }
        }
        var occurrences: [Occurrence] = []
        var unsupported = 0
        var weeklyEvents = 0
        var openEnded = false
        for master in masters where !master.cancelled {
            guard let start = master.start, let startInstant = instant(start, floating: fallback) else { continue }
            // Review fix: a UTC DTSTART recurs at the same UTC time (RFC 5545), so its series expands in UTC; each
            // instant is converted to the set's wall clock by `occurrence` (09:00Z stays 09:00 GMT after the clocks go back).
            let eventZone = start.utc ? TimeZone(identifier: "UTC")! : zone(start.tzid, fallback: fallback)
            var eventCalendar = Calendar(identifier: .gregorian)
            eventCalendar.timeZone = eventZone
            let duration = eventDuration(master, startInstant: startInstant, floating: fallback)
            let (starts, supported) = expand(master, start: start, startInstant: startInstant, calendar: eventCalendar,
                                             horizon: horizon, floating: fallback)
            if !supported { unsupported += 1 }
            if master.rrule?["FREQ"] == "WEEKLY" { weeklyEvents += 1 }
            // Review fix: a series with no UNTIL and no COUNT has no real end: it was cut at the 16-week horizon.
            if let rule = master.rrule, rule["FREQ"] != nil, rule["UNTIL"] == nil, rule["COUNT"] == nil { openEnded = true }
            // Overrides of this series remove their original occurrence.
            let moved = overrides.filter { $0.uid != nil && $0.uid == master.uid }
                .compactMap { $0.recurrenceId.flatMap { instant($0, floating: fallback) } }
            let excluded = master.exdates.compactMap { ex -> Date? in
                if ex.dateOnly { return nil }
                return instant(ex, floating: fallback)
            }
            let excludedDays = Set(master.exdates.filter(\.dateOnly).map { String(format: "%04d-%02d-%02d", $0.year, $0.month, $0.day) })
            for s in starts {
                if excluded.contains(where: { abs($0.timeIntervalSince(s)) < 1 }) { continue }
                if moved.contains(where: { abs($0.timeIntervalSince(s)) < 1 }) { continue }
                if excludedDays.contains(ImportDates.string(s, in: eventCalendar)) { continue }
                guard s >= earliest, s <= horizon.addingTimeInterval(86_400 * 366) else { continue }
                if let occ = occurrence(start: s, duration: duration, title: master.summary, location: master.location, calendar: setCalendar) {
                    occurrences.append(occ)
                }
            }
        }
        for o in overrides where !o.cancelled {
            guard let start = o.start, let s = instant(start, floating: fallback), s >= earliest else { continue }
            let duration = eventDuration(o, startInstant: s, floating: fallback)
            if let occ = occurrence(start: s, duration: duration, title: o.summary, location: o.location, calendar: setCalendar) {
                occurrences.append(occ)
            }
        }
        let entries = fold(occurrences, calendar: setCalendar)
        guard !entries.isEmpty else { return nil }
        let dates = occurrences.map(\.date).sorted()
        // Review fix: one line (an X-WR-CALNAME may hold "\n"; the server refuses control characters in labels).
        let name = ImportWireText.line(parsed.calendarName ?? "", limit: ScheduleEntry.titleChars)
        let label = name.isEmpty ? "Calendar file" : name
        // Review fix: an open-ended series ends at the 16-week cap (`cap`: "No end date", never a false "term over");
        // `ical` only when every series has a real end.
        var validTo = dates.last
        var validToSource: ValidToSource = .ical
        if openEnded {
            let cap = ImportDates.addDays(ImportDates.string(importedAt, in: setCalendar), ScheduleSet.openEndedWeeks * 7, in: setCalendar)
            validTo = [validTo, cap].compactMap { $0 }.max()
            validToSource = .cap
        }
        let set = ScheduleSet(
            id: setId, label: label, kind: weeklyEvents >= 3 ? .classes : .other,
            timezone: setZone.identifier, validFrom: dates.first, validTo: validTo, validToSource: validToSource,
            week1Monday: nil, anchored: true, cycle: nil, exceptDates: [], hasParallel: false, hiddenGroups: [],
            documentIds: [documentId], importOrigin: origin, status: .active, replacedBy: nil, replacedAt: nil,
            weekdayCoverage: ImportScheduleBuilder.coverage(entries, calendar: setCalendar), truncated: false,
            createdAt: importedAt, updatedAt: importedAt, version: 1)
        return ICalImport(set: set, entries: entries, skippedAllDay: skippedAllDay, unsupportedRules: unsupported)
    }

    static func eventDuration(_ e: ICalEvent, startInstant: Date, floating: TimeZone) -> Double {
        if let end = e.end, let endInstant = instant(end, floating: floating), endInstant > startInstant {
            return endInstant.timeIntervalSince(startInstant)
        }
        if let d = e.durationSeconds, d > 0 { return Double(d) }
        return 3_600
    }

    /// Start instants of an event's series (wall clock in the event's zone). `supported` false = the rule was cut
    /// back to its first date (and RDATEs).
    static func expand(_ e: ICalEvent, start: ICalDateTime, startInstant: Date, calendar: Calendar, horizon: Date,
                       floating: TimeZone) -> (starts: [Date], supported: Bool) {
        var out: [Date] = [startInstant]
        var supported = true
        let rdates = e.rdates.compactMap { r -> Date? in
            if r.dateOnly {
                return calendar.date(from: DateComponents(year: r.year, month: r.month, day: r.day, hour: start.hour, minute: start.minute))
            }
            return instant(r, floating: floating)
        }
        guard let rule = e.rrule, let freq = rule["FREQ"] else { return (Array(Set(out + rdates)).sorted(), true) }
        let interval = max(1, Int(rule["INTERVAL"] ?? "1") ?? 1)
        // Crash fix (24 Oct): the n-th step (`n * interval` days, months or years) is checked; an INTERVAL near Int.max
        // overflowed it. A step that does not fit ends the series, as a step past the calendar's range already did.
        func step(_ n: Int) -> Int? {
            let (value, overflow) = n.multipliedReportingOverflow(by: interval)
            return overflow ? nil : value
        }
        let count = rule["COUNT"].flatMap(Int.init)
        let until: Date? = rule["UNTIL"].flatMap { u in
            guard let dt = parseDateTime(u, params: [:]) else { return nil }
            if dt.dateOnly {
                // Inclusive through that local day.
                return calendar.date(from: DateComponents(year: dt.year, month: dt.month, day: dt.day, hour: 23, minute: 59, second: 59))
            }
            return instant(dt, floating: calendar.timeZone)
        }
        let limit = until.map { min($0, horizon.addingTimeInterval(86_400 * 366)) } ?? horizon
        let local = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: startInstant)
        func at(_ day: Date) -> Date? {
            let c = calendar.dateComponents([.year, .month, .day], from: day)
            return calendar.date(from: DateComponents(year: c.year, month: c.month, day: c.day, hour: local.hour,
                                                      minute: local.minute, second: local.second))
        }
        let unsupportedKeys: Set<String> = ["BYSETPOS", "BYMONTHDAY", "BYYEARDAY", "BYWEEKNO", "BYMONTH", "BYHOUR", "BYMINUTE"]
        let hasUnsupported = !Set(rule.keys).isDisjoint(with: unsupportedKeys)
        out = []
        var produced = 0
        func accept(_ d: Date) -> Bool {
            if d < startInstant { return true }
            if d > limit { return false }
            if let count, produced >= count { return false }
            out.append(d)
            produced += 1
            return out.count < maxOccurrencesPerEvent
        }
        let startDay = calendar.startOfDay(for: startInstant)
        switch freq {
        case "WEEKLY" where !hasUnsupported:
            let days: [Int] = {
                let byday = rule["BYDAY"]?.split(separator: ",").compactMap { weekdayCode(String($0.suffix(2))) } ?? []
                return byday.isEmpty ? [ImportDates.isoWeekday(startInstant, in: calendar)] : byday.sorted()
            }()
            let startIso = ImportDates.isoWeekday(startInstant, in: calendar)
            guard let weekStart = calendar.date(byAdding: .day, value: -(startIso - 1), to: startDay) else { break }
            var week = 0
            outer: while week < 2_000 {
                guard let offset = step(week * 7), let monday = calendar.date(byAdding: .day, value: offset, to: weekStart) else { break }
                for d in days {
                    guard let day = calendar.date(byAdding: .day, value: d - 1, to: monday), let s = at(day) else { continue }
                    if s > limit { break outer }
                    if !accept(s) { break outer }
                }
                week += 1
            }
        case "DAILY" where !hasUnsupported && rule["BYDAY"] == nil:
            var i = 0
            while i < 5_000 {
                guard let offset = step(i), let day = calendar.date(byAdding: .day, value: offset, to: startDay), let s = at(day) else { break }
                if !accept(s) { break }
                i += 1
            }
        case "MONTHLY" where !hasUnsupported && rule["BYDAY"] == nil, "YEARLY" where !hasUnsupported && rule["BYDAY"] == nil:
            // Not in the supported subset: kept as dates for the 16-week window.
            supported = false
            let component: Calendar.Component = freq == "MONTHLY" ? .month : .year
            var i = 0
            while i < 400 {
                guard let offset = step(i),
                      let day = calendar.date(byAdding: component, value: offset, to: startDay), let s = at(day) else { break }
                if s > horizon || !accept(s) { break }
                i += 1
            }
        default:
            supported = false
            out = [startInstant]
        }
        return (Array(Set(out + rdates)).sorted(), supported)
    }

    static func weekdayCode(_ code: String) -> Int? {
        ["MO": 1, "TU": 2, "WE": 3, "TH": 4, "FR": 5, "SA": 6, "SU": 7][code.uppercased()]
    }

    static func occurrence(start: Date, duration: Double, title: String, location: String?, calendar: Calendar) -> Occurrence? {
        let end = start.addingTimeInterval(duration)
        let s = calendar.dateComponents([.hour, .minute], from: start)
        let date = ImportDates.string(start, in: calendar)
        let endsSameDay = ImportDates.string(end.addingTimeInterval(-1), in: calendar) == date
        let e = calendar.dateComponents([.hour, .minute], from: end)
        let endWall = ImportTime.format((e.hour ?? 0) * 60 + (e.minute ?? 0))
        let startText = ImportTime.format((s.hour ?? 0) * 60 + (s.minute ?? 0))
        // Review fix: an event ending at midnight ends "24:00" (the resolver reads it as the next day's 00:00); an
        // overnight event (< 24 h) keeps its real end wall time, so the resolver's end-before-start rule carries it into
        // the next day. Longer events are cut at the end of their first day.
        let finalEnd: String
        if endsSameDay {
            finalEnd = endWall == "00:00" ? "24:00" : endWall
        } else if duration < 86_400, endWall != "00:00", endWall != startText {
            finalEnd = endWall
        } else {
            finalEnd = "24:00"
        }
        // Review fix: one line each (a SUMMARY or LOCATION may hold "\n"; the server refuses control characters).
        let cleanTitle = ImportWireText.line(title, limit: ScheduleEntry.titleChars)
        guard !cleanTitle.isEmpty else { return nil }
        let room = location.map { ImportWireText.line($0, limit: ScheduleEntry.locationChars) }
        return Occurrence(date: date, start: startText, end: finalEnd, title: cleanTitle,
                          location: room?.isEmpty == false ? room : nil)
    }

    /// Weekly runs (7 days apart, same weekday/time/title/room) -> weekday + `dateRanges`; isolated -> dated entries.
    static func fold(_ occurrences: [Occurrence], calendar: Calendar) -> [ScheduleEntry] {
        struct Key: Hashable { let start: String, end: String, title: String, location: String?, weekday: Int }
        var groups: [Key: [String]] = [:]
        for o in Set(occurrences) {
            guard let d = ImportDates.date(o.date, in: calendar) else { continue }
            let key = Key(start: o.start, end: o.end, title: o.title, location: o.location,
                          weekday: ImportDates.isoWeekday(d, in: calendar))
            groups[key, default: []].append(o.date)
        }
        var entries: [ScheduleEntry] = []
        let keys = groups.keys.sorted { ($0.weekday, $0.start, $0.title) < ($1.weekday, $1.start, $1.title) }
        for key in keys {
            let dates = (groups[key] ?? []).sorted()
            var runs: [[String]] = []
            for d in dates {
                if let last = runs.last?.last, ImportDates.addDays(last, 7, in: calendar) == d {
                    runs[runs.count - 1].append(d)
                } else {
                    runs.append([d])
                }
            }
            let ranges = runs.filter { $0.count >= 2 }.map { DateRange(from: $0.first!, to: $0.last!) }
            let singles = runs.filter { $0.count == 1 }.map { $0[0] }
            func entry(weekday: Int?, ranges: [DateRange]?, dates: [String]?) -> ScheduleEntry {
                ScheduleEntry(id: UUID(), weekday: weekday, start: key.start, end: key.end, title: key.title, shortTitle: nil,
                              kind: nil, location: key.location, notes: nil, group: nil, weeks: nil, weeksText: nil,
                              cycleSlot: nil, dateRanges: ranges, dates: dates, timePrinted: true, check: false,
                              checkReason: nil, latestNoteId: nil, edited: false, agreement: .both)
            }
            // Range lists are capped per entry; extra ranges go to further entries.
            var rest = ranges[...]
            while !rest.isEmpty {
                let part = Array(rest.prefix(MemoryVault.entryRangesMax))
                rest = rest.dropFirst(part.count)
                entries.append(entry(weekday: key.weekday, ranges: part, dates: nil))
            }
            var restDates = singles[...]
            while !restDates.isEmpty {
                let part = Array(restDates.prefix(MemoryVault.entryDatesMax))
                restDates = restDates.dropFirst(part.count)
                entries.append(entry(weekday: nil, ranges: nil, dates: part))
            }
        }
        return entries
    }

    /// Every occurrence an entry list describes (used by the Memory page export check and the tests): weekday +
    /// `dateRanges` -> weekly inside the ranges; `dates` -> those dates.
    static func expandEntries(_ entries: [ScheduleEntry], calendar: Calendar) -> [Occurrence] {
        var out: [Occurrence] = []
        for e in entries {
            for d in e.dates ?? [] { out.append(Occurrence(date: d, start: e.start, end: e.end, title: e.title, location: e.location)) }
            guard let weekday = e.weekday else { continue }
            for r in e.dateRanges ?? [] {
                var day = r.from
                var guardCount = 0
                while day <= r.to, guardCount < 1_000 {
                    if let d = ImportDates.date(day, in: calendar), ImportDates.isoWeekday(d, in: calendar) == weekday {
                        out.append(Occurrence(date: day, start: e.start, end: e.end, title: e.title, location: e.location))
                    }
                    guard let next = ImportDates.addDays(day, 1, in: calendar) else { break }
                    day = next
                    guardCount += 1
                }
            }
        }
        return out
    }
}
