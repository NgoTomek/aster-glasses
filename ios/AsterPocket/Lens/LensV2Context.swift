// Lens v2 context: everything around the current frame that the v2 screens may show (the strip, the
// conversation captions, today's events, recent answers, the task board, the progress steps, the pages of
// the current card). Built by LensController from its own state plus the app-side sources (motion,
// weather, calendar); composed by Lens/LensV2Composer.swift.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Times are absolute wall-clock times
// ("since 14:02", "done 13:41"): nothing on the lens ticks except the 1 s REC timer of Patch A1
// (spec §7 rule 2). Monotonic task times are turned into wall times with one offset (`wallOffset`) that
// LensController keeps fixed while it agrees with the real clock and re-anchors (`LensWallClock`) when it
// drifts by more than a second: the monotonic clock (CLOCK_UPTIME_RAW) stops while the phone sleeps, so a
// fixed per-run offset would put "Now / Next" and event times behind real time after a sleep.

import Foundation

/// One finalised conversation line for live captions.
/// Finalised only: a partial hypothesis is never drawn, and lines only move up.
struct LensCaptionLine: Equatable, Sendable {
    enum Speaker: String, Equatable, Sendable { case you, aster }
    var speaker: Speaker
    var text: String
    /// Monotonic seconds (ProbeClock) when the line was finalised; nil = unknown (samples, previews). The
    /// resting screens show captions only while they are fresh (`LensV2Composer.captionFreshSeconds`).
    var at: Double? = nil

    /// Conversation captions kept for the lens (the composer shows at most 4 in Still, 2 in Moving).
    static let keep = 6

    static func appending(_ line: LensCaptionLine, to lines: [LensCaptionLine]) -> [LensCaptionLine] {
        let text = line.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty else { return lines }
        var out = lines
        if out.last?.speaker == line.speaker, out.last?.text == text { return out }
        out.append(LensCaptionLine(speaker: line.speaker, text: text, at: line.at))
        if out.count > keep { out.removeFirst(out.count - keep) }
        return out
    }
}

/// The weather reading as the strip shows it (city-level, from WeatherProvider; never coordinates).
struct LV2Weather: Equatable, Sendable {
    /// "14°"
    var temperature: String
    /// "light rain"
    var condition: String
    /// "rain from 15:00" (optional)
    var outlook: String?

    var glyph: LV2Glyph {
        let c = condition.lowercased()
        if c.contains("rain") || c.contains("drizzle") || c.contains("shower") || c.contains("storm") || c.contains("snow") {
            return .cloudRain
        }
        if c.contains("cloud") || c.contains("overcast") || c.contains("fog") || c.contains("mist") { return .cloud }
        return .sun
    }
}

/// One calendar event (EventKit; titles stay on the phone, founder decision F3 = yes).
struct LV2Event: Equatable, Sendable {
    var title: String
    var start: Date
    var end: Date?
    var location: String?
    var allDay = false
    /// Patch M5 (SPEC §5.3): where the occurrence came from. Defaults keep every M4 call site compiling.
    var source: LV2EventSource = .calendar
    /// Reader-derived short title (<= 18 chars), lens only; used when `title` does not fit two lines.
    var shortTitle: String? = nil
    /// Any `check` on the timetable entry: the lens shows "12:00?" and a hedged room.
    var hedged: Bool = false
    /// Review fix (SPEC §5.1): a timetable whose zone is not the phone's at that moment shows its own wall time with a
    /// short tag ("09:00 UK"). nil = the phone's zone, no tag.
    var zoneId: String? = nil
    var zoneTag: String? = nil
}

/// Patch M5: the origin of one event row. Named to avoid confusion with M4's `LensOrigin` (a whole send).
enum LV2EventSource: String, Equatable, Sendable {
    case calendar, timetable, booking
}

/// A recent answer the wearer saw (Last card / "show that again" keeps the newest one).
struct LV2Recent: Equatable, Sendable {
    var text: String
    var at: Date
}

/// One progress step of the running task, for the progress screen (merged from Patch A2's phases).
struct LV2PhaseEntry: Equatable, Sendable {
    var text: String
    /// Monotonic seconds when this phase started.
    var at: Double
}

struct LensV2Context: Equatable, Sendable {
    var mode: LV2Mode = .moving
    /// Monotonic seconds (ProbeClock) of this composition.
    var now: Double = 0
    /// Wall-clock epoch seconds = monotonic seconds + this (re-anchored after a sleep: `LensWallClock`).
    var wallOffset: Double = 0
    var timeZone: TimeZone = .current
    var uses24HourClock = true
    var weather: LV2Weather?
    /// Today's events that have not ended, soonest first.
    var events: [LV2Event] = []
    var tasks: [TaskItem] = []
    /// Newest last.
    var recent: [LV2Recent] = []
    /// Live captions (finalised lines, newest last). Empty when the setting is off.
    var captions: [LensCaptionLine] = []
    /// Every page of the card on the lens (list pages, steps, checklist items, memory hits) and the position.
    var cardPages: [LensContent] = []
    var cardPosition = 0
    var work: LensWorkSlot?
    /// The running task's progress steps, oldest first (the last one is the current phase).
    var phaseLog: [LV2PhaseEntry] = []
    var sources: [SearchSourceRef] = []
    var sourcesCheckedAt: Date?
    var memo: MemoLensState?
    /// `flagLensImages`: phone-fetched pictures may go on the lens (Still only) [HW C1].
    var imagesAllowed = false
    /// Picture keys the phone holds now (PictureLookup / LensImageStore).
    var readyPictures: Set<String> = []
    /// Patch M4: the answer type of the card on the lens (`.score` rides on `.fact`, SPEC §3.4); nil = from the content.
    var cardVisual: VisualKind?
    /// Patch M4: where the card on the lens came from (SPEC §3.1 rule 1).
    var cardOrigin: LensOrigin?
    /// Patch M5 (SPEC §5.3): the day summary for the first dashboard of the day; nil = not due or an empty day.
    var daySummary: LensDaySummary?

    // MARK: Clock (absolute times only)

    func wallDate(mono: Double) -> Date { Date(timeIntervalSince1970: mono + wallOffset) }
    var wallNow: Date { wallDate(mono: now) }

    /// "14:02" (24 h) or "2:02pm" (12 h). Deterministic: no formatter state.
    func clock(_ date: Date, in zone: TimeZone? = nil) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone ?? timeZone
        let c = cal.dateComponents([.hour, .minute], from: date)
        let h = c.hour ?? 0
        let m = c.minute ?? 0
        if uses24HourClock { return String(format: "%02d:%02d", h, m) }
        let h12 = h % 12 == 0 ? 12 : h % 12
        return "\(h12):" + String(format: "%02d", m) + (h < 12 ? "am" : "pm")
    }

    func clock(mono: Double) -> String { clock(wallDate(mono: mono)) }

    /// An event's start: the phone's clock, or the timetable's own wall time + its tag ("09:00 UK").
    func eventClock(_ e: LV2Event) -> String {
        guard let id = e.zoneId, let tag = e.zoneTag, let zone = TimeZone(identifier: id) else { return clock(e.start) }
        return clock(e.start, in: zone) + " " + tag
    }

    /// Round-2 review fix: the hedge mark sits on the time, before the tag ("14:00? UK", as on the tool card).
    func eventClock(_ e: LV2Event, hedged: Bool) -> String {
        let mark = hedged ? "?" : ""
        guard let id = e.zoneId, let tag = e.zoneTag, let zone = TimeZone(identifier: id) else { return clock(e.start) + mark }
        return clock(e.start, in: zone) + mark + " " + tag
    }

    /// The next event that has not started yet, or the one running now.
    var nextEvent: LV2Event? {
        let now = wallNow
        return events.first { !$0.allDay && ($0.end ?? $0.start.addingTimeInterval(1800)) > now }
    }
}

/// Wall-clock anchoring for the lens (spec §7 rule 2: "absolute times stay true after a sleep").
/// ProbeClock (CLOCK_UPTIME_RAW) does not advance while the phone sleeps, so `wall - mono` grows by the
/// sleep. The offset is kept while it agrees with the real clock within `tolerance` (no minute flicker
/// from timer jitter) and re-anchored to it otherwise.
enum LensWallClock {
    static let tolerance: Double = 1

    /// The offset to use now: `current` when it still agrees with `wallEpoch - mono`, else the fresh one.
    static func offset(current: Double?, wallEpoch: Double, mono: Double) -> Double {
        let fresh = wallEpoch - mono
        guard let current, abs(current - fresh) <= tolerance else { return fresh }
        return current
    }
}

// MARK: - Patch M4: what the lens may remember (docs/visuals-m4/SPEC.md §3.7 S2-S4; BUILD_PLAN P1 item 2)

/// `recent`, `last` and `kept` hold only content whose origin may be remembered (tool, provider, picture). Speech,
/// `points` (the voice model's own assertion), the dashboard and problem cards never enter them, so the resting screen
/// can never replay a caption or an old spoken line (runN2: 17 listening frames showed `last` fed by spoken cards).
enum LensMemoryGate {
    static func mayRemember(_ origin: LensOrigin) -> Bool { origin.mayBeRemembered }

    /// The origin of an app card whose producer named none (SPEC §3.1 rule 1): problems are problems, pictures are
    /// pictures, points are the voice model's own; anything else came from a tool result.
    static func defaultOrigin(_ content: LensContent) -> LensOrigin {
        switch content {
        case .problem: return .problem
        case .picture, .pictureView: return .picture
        case .points: return .points
        default: return .tool
        }
    }

    /// The Recent / Last answer text for `content` from `origin`, or nil when it is not remembered.
    static func recentText(_ content: LensContent, origin: LensOrigin) -> String? {
        guard mayRemember(origin) else { return nil }
        return LensV2Composer.recentText(content)
    }

    /// The Kept row's text (SPEC §3.7 S4: "Kept · £4.05"): the card's hero VALUE, or nil when not remembered.
    static func keptText(_ content: LensContent, origin: LensOrigin) -> String? {
        guard mayRemember(origin) else { return nil }
        return LensV2Composer.heroValue(content)
    }
}

/// The Recent list (newest last, at most `limit`), fed only through `LensMemoryGate`. PURE.
struct LV2RecentBook: Equatable, Sendable {
    static let limit = 5
    private(set) var entries: [LV2Recent] = []

    init() {}

    /// Notes a card that went up. Returns false (and keeps nothing) when its origin may not be remembered.
    @discardableResult
    mutating func note(_ content: LensContent, origin: LensOrigin, at: Date) -> Bool {
        guard let text = LensMemoryGate.recentText(content, origin: origin) else { return false }
        entries.removeAll { $0.text == text }
        entries.append(LV2Recent(text: text, at: at))
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
        return true
    }

    mutating func clear() { entries = [] }
}
