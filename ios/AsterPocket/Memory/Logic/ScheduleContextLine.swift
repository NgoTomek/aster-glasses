// Patch M5 schedule context line, first-dashboard day summary and the pure half of `UpcomingSource`
// (docs/memory-import-m5/SPEC.md rev 2 §5.2-§5.4; BUILD_PLAN P3, owner R).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// Context line (zero added latency), rendered after "Near:" by `ConversationContext.render()`:
//   "Schedule: now Machine Learning till 13:00, Harland N0.01; next Thu 12:00-13:00 Discrete Mathematics Seminar,
//    Mercer Hall 2.40 (time unclear)."
// At most 2 occurrences and <= 30 tokens (the context budget's own estimate): rooms, end times and long titles are
// shortened before the second occurrence goes. Hedged entries carry "(time unclear)" or "(room may have changed)".
// The caller masks it (`redactSealed`). "What's my next class" is answered from this line with no tool call.
//
// Day summary (no morning card, no timer, no extra send): the first dashboard of a local day between 05:00 and 12:00
// with >= 1 occurrence gets "Today · 3 classes · ends 17:00" and, with a free gap >= 60 min, "Free 11:00-14:00". The
// gate is marked done only after `lensSendOK` for a frame that carried it, so a failed send retries. Nothing logs.

import Foundation

enum ScheduleContextLine {
    static let maxTokens = 30
    static let maxOccurrences = 2
    static let timeUnclear = "(time unclear)"
    static let roomChanged = "(room may have changed)"

    struct Part: Equatable {
        var occurrence: ScheduleOccurrence
        var isNow: Bool
    }

    /// The line for `now`, or nil when nothing is running and nothing is coming.
    /// `occurrences` should cover now - 12 h … now + 14 days (`ScheduleResolver.occurrences`).
    static func line(_ occurrences: [ScheduleOccurrence], now: Date, zone: TimeZone, mask: (String) -> String = { $0 }) -> String? {
        let timed = occurrences.filter { !$0.allDay }
        var parts: [Part] = []
        if let running = timed.first(where: { $0.start <= now && now < $0.end }) { parts.append(Part(occurrence: running, isNow: true)) }
        if let next = timed.first(where: { $0.start > now }) { parts.append(Part(occurrence: next, isNow: false)) }
        guard !parts.isEmpty else { return nil }
        parts = Array(parts.prefix(maxOccurrences))
        for level in 0...6 {
            let text = render(parts, level: level, now: now, zone: zone, mask: mask)
            if ConversationContext.estimateTokens(text) <= maxTokens { return text }
        }
        // Last resort: the first occurrence only, its title cut until the line fits.
        var one = [parts[0]]
        while one[0].occurrence.title.count > 8 {
            one[0].occurrence.title = String(one[0].occurrence.title.dropLast(4))
            one[0].occurrence.shortTitle = nil
            let text = render(one, level: 6, now: now, zone: zone, mask: mask)
            if ConversationContext.estimateTokens(text) <= maxTokens { return text }
        }
        return nil
    }

    /// Level 0 full; 1 compact rooms ("Building" dropped); 2 no room on "next"; 3 no end on "next"; 4 short titles;
    /// 5 no room at all; 6 only the first occurrence.
    static func render(_ parts: [Part], level: Int, now: Date, zone: TimeZone, mask: (String) -> String) -> String {
        let shown = level >= 6 ? Array(parts.prefix(1)) : parts
        let pieces = shown.map { p -> String in
            let o = p.occurrence
            let ev = o.lensEvent(zone: zone)
            let title = level >= 4 ? (o.shortTitle ?? o.title) : o.title
            var room = o.note?.room ?? o.location
            if level >= 1 { room = room.map(compactRoom) }
            if level >= 5 || (level >= 2 && !p.isNow) { room = nil }
            var s: String
            if p.isNow {
                s = "now " + title + " till " + o.clockText(o.end, phone: zone)
            } else {
                // Round-2 review fix: the day (and "today") in the zone the clock text is shown in.
                let dz = o.shownZone(phone: zone)
                let shownToday = LocalDay.of(now, in: dz)
                let day = LocalDay.of(ev.start, in: dz)
                var when = o.plainClock(ev.start, phone: zone)
                if level < 3 { when += "-" + o.plainClock(o.end, phone: zone) }
                // Review fix (SPEC §5.1): a timetable in another zone says so ("09:00-10:00 UK").
                if let tag = o.zoneTag(phone: zone) { when += " " + tag }
                if day != shownToday {
                    when = (shownToday.days(to: day) < 7 ? ScheduleClock.weekdayLabel(ev.start, in: dz)
                                                          : ScheduleClock.dayLabel(ev.start, in: dz)) + " " + when
                }
                s = "next " + when + " " + title
            }
            if let room, !room.isEmpty { s += ", " + room }
            if ev.hedged { s += " " + timeUnclear } else if o.note?.room != nil { s += " " + roomChanged }
            return s
        }
        return mask("Schedule: " + pieces.joined(separator: "; ") + ".")
    }

    /// "Harland Building N0.01" -> "Harland N0.01".
    static func compactRoom(_ room: String) -> String {
        room.split(separator: " ").filter { $0.lowercased() != "building" }.joined(separator: " ")
    }
}

// MARK: - First dashboard of the day (SPEC §5.3)

/// The Today header for the first dashboard of a day (the reference's `day_summary`).
struct LensDaySummary: Equatable, Sendable {
    var count: Int
    /// "HH:MM" of the latest end.
    var ends: String
    /// The first gap >= 60 min between occurrences: ["11:00", "14:00"].
    var free: [String]?
    /// Every occurrence is from a timetable ("classes"), else "events".
    var classes: Bool

    static let minimumGapSeconds: Double = 3600

    /// "3 classes · ends 17:00"
    var header: String {
        let noun = classes ? (count == 1 ? "class" : "classes") : (count == 1 ? "event" : "events")
        return "\(count) \(noun) · ends \(ends)"
    }

    /// "Free 11:00-14:00"
    var freeLine: String? { free.map { "Free " + $0.joined(separator: "-") } }

    /// From today's timed occurrences (all of today, ended ones too), sorted by start; nil on an empty day.
    static func build(_ timed: [ScheduleOccurrence], zone: TimeZone) -> LensDaySummary? {
        build(spans: timed.map { ($0.start, $0.end, $0.source != .calendar) }, zone: zone)
    }

    /// The same from lens events (an open end counts 30 minutes, as on the lens).
    static func build(events: [LV2Event], zone: TimeZone) -> LensDaySummary? {
        build(spans: events.filter { !$0.allDay }.map { ($0.start, $0.end ?? $0.start.addingTimeInterval(1800), $0.source != .calendar) },
              zone: zone)
    }

    private static func build(spans: [(start: Date, end: Date, timetable: Bool)], zone: TimeZone) -> LensDaySummary? {
        let s = spans.sorted { $0.start < $1.start }
        guard let first = s.first else { return nil }
        var free: [String]?
        var cursor = first.end
        for o in s.dropFirst() {
            if o.start.timeIntervalSince(cursor) >= minimumGapSeconds {
                free = [ScheduleClock.hhmm(cursor, in: zone), ScheduleClock.hhmm(o.start, in: zone)]
                break
            }
            cursor = max(cursor, o.end)
        }
        let ends = s.map(\.end).max() ?? first.end
        return LensDaySummary(count: s.count, ends: ScheduleClock.hhmm(ends, in: zone), free: free,
                              classes: s.allSatisfy(\.timetable))
    }

    /// The summary header made it into `frame` (the fitter may drop the Today group): only then may the gate be
    /// marked sent after `lensSendOK`.
    static func shown(in frame: LV2Frame) -> Bool {
        frame.main.contains { g in
            g.tag == "today" && g.blocks.first?.line?.main.text.hasPrefix("Today · ") == true
        }
    }
}

/// Once-a-day gate for the day summary. The lens controller keeps it (persisted per install), asks `isDue` when it
/// composes a resting dashboard, and calls `markSent` only after `lensSendOK` for a frame that carried the summary
/// (`LensDaySummary.shown`). A failed send leaves it due.
struct LensDaySummaryGate: Codable, Equatable, Sendable {
    /// ISO local day the summary went up.
    var doneDay: String?

    static let windowStartHour = 5
    static let windowEndHour = 12

    /// Due: the setting is on, local time 05:00-11:59, not yet sent today, and today has >= 1 occurrence.
    func isDue(now: Date, zone: TimeZone, enabled: Bool, hasOccurrences: Bool) -> Bool {
        guard enabled, hasOccurrences else { return false }
        let hour = LocalDay.gregorian(zone).component(.hour, from: now)
        guard hour >= Self.windowStartHour, hour < Self.windowEndHour else { return false }
        return doneDay != LocalDay.of(now, in: zone).iso
    }

    mutating func markSent(now: Date, zone: TimeZone) {
        doneDay = LocalDay.of(now, in: zone).iso
    }
}

// MARK: - Upcoming plan (pure half of `UpcomingSource`, SPEC §5.2; T13)

enum UpcomingPlan {
    /// The dashboard from the snapshot, today's calendar feed and the notes (the reference's `dashboard`).
    static func dashboard(snapshot: ScheduleSnapshot, calendarToday: [LV2Event], notes: [ScheduleNote], now: Date,
                          zone: TimeZone, cap: Int = ScheduleResolver.lensCap) -> ScheduleResolver.Dashboard {
        ScheduleResolver(snapshot: snapshot, calendar: calendarToday.map(calendarEvent), notes: notes, zone: zone)
            .dashboard(now, cap: cap)
    }

    /// Today's lens list (-> `setV2Events`): merged, ranked, capped AFTER the merge (timetable kept first on weekdays).
    static func lensEvents(snapshot: ScheduleSnapshot, calendarToday: [LV2Event], notes: [ScheduleNote], now: Date,
                           zone: TimeZone, cap: Int = ScheduleResolver.lensCap) -> [LV2Event] {
        dashboard(snapshot: snapshot, calendarToday: calendarToday, notes: notes, now: now, zone: zone, cap: cap)
            .events.map { $0.lensEvent(zone: zone) }
    }

    /// One `LV2Event` from the calendar feed as a resolver input (an open end counts 30 minutes, as on the lens).
    static func calendarEvent(_ e: LV2Event) -> ScheduleCalendarEvent {
        ScheduleCalendarEvent(title: e.title, start: e.start, end: e.end ?? e.start.addingTimeInterval(1800), location: e.location,
                              allDay: e.allDay)
    }

    /// The next wake-up after `now` (every start, end and start - 5 min of the events), nil when none.
    static func nextWake(_ events: [LV2Event], now: Date, preStart: Double = 300) -> Date? {
        var times: [Date] = []
        for e in events where !e.allDay {
            let end = e.end ?? e.start.addingTimeInterval(1800)
            times += [e.start, end, e.start.addingTimeInterval(-preStart)]
            // Review fix: the "Now" hero hands over to the next class 10 minutes after the start.
            let heroEnd = e.start.addingTimeInterval(ScheduleResolver.nowHeroSeconds)
            if heroEnd < end { times.append(heroEnd) }
        }
        return times.filter { $0 > now }.min()
    }

    /// The context line from the snapshot, calendar and notes (`ConversationContext.scheduleLine`).
    static func contextLine(snapshot: ScheduleSnapshot, calendar: [ScheduleCalendarEvent], notes: [ScheduleNote],
                            now: Date, zone: TimeZone, mask: (String) -> String = { $0 }) -> String? {
        let r = ScheduleResolver(snapshot: snapshot, calendar: calendar, notes: notes, zone: zone)
        let occ = r.occurrences(from: now.addingTimeInterval(-12 * 3600), to: now.addingTimeInterval(Double(ScheduleResolver.findDays) * 86_400))
        return ScheduleContextLine.line(occ, now: now, zone: zone, mask: mask)
    }
}
