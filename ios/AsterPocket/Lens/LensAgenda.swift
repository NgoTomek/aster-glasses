// Track cal (s1023 C1): the calendar frame's content (docs/s1023/cal-design.md §2.2 with its Critique).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// One value per ask ("pull up my calendar", "what's on tomorrow", a `schedule` answer): the asked day, week or time with
// the calendar, the timetable and bookings merged and sorted (ScheduleResolver), a Now / Next hero, and the rows below.
// Built by `CalendarAgendaBuilder` (Memory/Logic); drawn by `LensV2Composer.agenda` (Lens v2 "calendar" screen); v1
// renderers draw `legacyItems` as a short list. Everything is decided when the agenda is built: nothing ticks, a card
// shown seconds before a boundary may say "Next" for its 60 s life.
//
// Critique M7: titles and places here are the REAL text (the lens shows real values, MEMORY_SPEC §1 rule 4).
// Everything model-facing, History and the logs use `summary` (range and counts, never a title).
// Founder's "Aster tasks" (dated things Aster owes) do not exist as data yet; the frame shows none (Critique m15).

import Foundation

struct LensAgenda: Equatable, Sendable {
    enum Layout: String, Equatable, Sendable {
        /// One day: hero + the day's rows (+ the look-ahead when the rest of today is empty).
        case day
        /// Several days asked in one batch (Critique M10): rows with a weekday in the lead.
        case span
        /// Monday-Sunday: one row per day.
        case week
        /// "Am I free at 3": Free / Busy + the day's other rows.
        case free
        /// "What's my next class" / "where am I meant to be": the next (or running) item + what follows it.
        case next
    }

    enum HeroKind: String, Equatable, Sendable {
        case now, next, first, allDay = "all_day", free, busy, unknown, none
    }

    struct Hero: Equatable, Sendable {
        var kind: HeroKind
        /// The quiet label over the heading: "Now", "Next", "First", "All day" ("" for free / busy).
        var label: String
        /// The never-cut heading: "14:00", "12:00?", "09:00 UK", "Fri 09:00", "Free", "Busy".
        var heading: String
        var title: String?
        /// The reader's short title (<= 18), used when the title does not fit two body lines.
        var shortTitle: String?
        /// The room / place ("1.12?" after a room note), "until 16:00", "14:00-15:30".
        var detail: String?
        /// For the spoken line ("Next at 14:00"); nil for free / busy without an item.
        var time: Date?
        /// The time is hedged ("12:00?"): said with "I think".
        var hedged = false
        /// The spoken when ("at 14:00", "on Friday at 09:00", "tomorrow at 10:00", "at 12:00, I think"); nil without an item.
        var spokenWhen: String? = nil
        /// The same without the day ("at 09:00"): the day view already said which day.
        var spokenAt: String? = nil
        /// The spoken end of a running item or of a free time ("until 15:00"); nil when unknown.
        var spokenUntil: String? = nil
    }

    struct Row: Equatable, Sendable {
        /// "09:00", "09:00?", "09:00 UK", "Now", "All day", "Until 10:00", "Sat 10:00".
        var lead: String
        var title: String
        var shortTitle: String?
        /// The place, cut to 12 ("1.12?" after a room note).
        var trailing: String?
        /// Already over: drawn secondary and dropped first (`.old`).
        var past = false
    }

    struct Day: Equatable, Sendable {
        /// "Mon 19"
        var label: String
        /// The day's first title, or "Free" (or "—" when the read cannot be trusted).
        var first: String
        /// "09:00 +2": the first time and how many more.
        var trailing: String?
        var today = false
        var past = false
        var free = false
    }

    struct Counts: Equatable, Sendable {
        var items = 0
        var calendar = 0
        var timetable = 0
        var booking = 0
        var allDay = 0
    }

    var layout: Layout
    /// "Today · Thu 22 Oct", "Tomorrow · Fri 23 Oct", "Mon 26 Oct", "This week · 19-25 Oct", "Today · 15:00".
    var title: String
    var hero: Hero?
    /// Shown in place of a hero ("Nothing else today", "No classes coming up", "Free all day").
    var emptyLine: String?
    var rows: [Row] = []
    var days: [Day] = []
    /// "Free 15:00-16:00": the largest gap of an hour or more (day layouts).
    var freeLine: String?
    /// The rest of today is empty: "Tomorrow · Fri 23 Oct" and its first rows.
    var aheadTitle: String?
    var ahead: [Row] = []
    /// One footer line that is never dropped: calendar access, a locked phone, "No end date on this timetable".
    var notice: String?
    var counts = Counts()
    /// What was asked ("day:2026-10-22", "week:2026-10-19", "free:2026-10-22T15:00/60"): one frame per request per
    /// wearer turn (`CalendarTurnBook`).
    var signature: String
    /// For the spoken line: "today", "tomorrow", "Friday", "this week", "next week", "those days", "" (next / free).
    var rangeWord: String = ""
    /// The ask was about classes ("next class"): the empty line says "No classes coming up".
    var classesOnly = false
    /// Critique B5: the calendar read came back empty while the phone was locked; never say "free" or "nothing".
    var unverified = false

    // MARK: Text that is not the frame

    /// The v1 list (<= 3 rows): the hero first, then the rows ("14:00 Dentist").
    var legacyItems: [String] {
        var out: [String] = []
        if let h = hero {
            let text = [h.heading, h.title].compactMap { $0 }.joined(separator: " ")
            out.append(text)
        } else if let e = emptyLine {
            out.append(e)
        }
        for r in rows where out.count < 3 { out.append(r.lead + " " + (r.shortTitle ?? r.title)) }
        for d in days where out.count < 3 { out.append(d.label + " " + d.first) }
        for r in ahead where out.count < 3 { out.append(r.lead + " " + (r.shortTitle ?? r.title)) }
        return out.map { LensText.cutAtWord($0, limit: VisualLimits.listItem).text }
    }

    /// The model-facing and History summary: the range, the counts and the hero's time, never a title or a place
    /// ("calendar \"Today · Thu 22 Oct\" — 4 items, next 14:00").
    var summary: String {
        var parts = ["\(counts.items) item" + (counts.items == 1 ? "" : "s")]
        if let h = hero, let word = Self.heroWord(h.kind) {
            // s1025 quality (C1): an all-day hero's heading is "All day" itself (never "all day All day").
            parts.append(word + ([.free, .busy, .allDay].contains(h.kind) ? "" : " " + h.heading))
        }
        if unverified { parts.append("calendar unverified") }
        return "calendar \"\(title)\" — " + parts.joined(separator: ", ")
    }

    static func heroWord(_ kind: HeroKind) -> String? {
        switch kind {
        case .now: return "now"
        case .next: return "next"
        case .first: return "first"
        case .allDay: return "all day"
        case .free: return "free"
        case .busy: return "busy"
        case .unknown, .none: return nil
        }
    }
}
