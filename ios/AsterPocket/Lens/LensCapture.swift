// Wave 2 capture C5 (docs/wave2/capture-design.md §2.4 and §2.6 with its Critique B3, B4, M9, M11 and M15; the build
// plan's C5): the capture card on the lens.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests and by the macOS lens preview tool). Built by the builders
// below from the resolved events (Memory/Logic/CaptureResolver.swift); drawn by `LensV2Composer.capture` (the Lens v2
// "capture" screen, LensV2Composer+Capture.swift); v1 renderers and the estimators draw `legacy`. Nothing presents it yet:
// the capture run (C8) will, with origin `.provider` and an `e_` id.
//
// - Stages: reading (the read runs; Hide · Cancel), confirm ("Add to calendar?"; Add · Cancel), choose ("Add which? · 3
//   found"; 1 · 2), added ("Added to calendar"; Done · Undo), removed ("Removed"; Done) and deferred ("Adds when you
//   unlock", critique M11; Done). At most one notice row, the highest-priority hedge (design §2.4): the honesty row,
//   never dropped.
// - Critique M15 over §2.4: one compact hero row ("Sat 31 Oct · 10:00–18:00": the date and the time, never cut or
//   dropped), the title (two lines), one meta row for the place, the target calendar only when more than one is
//   writable, no "From photo" row, and the Saved card's checkmarkCircle glyph on Added, Reminder set and Adds when you
//   unlock (never a literal check mark). A reminder shows when it is due (1 hour before a timed event, 09:00 on a date:
//   CaptureWritePlan), with the event itself below it. Walking keeps the label too (the plan's testHeroNeverDroppedOrCut),
//   so each event also carries its hero's shorter whole forms (`Item.walking`: "Sat 31 Oct · 10:00", "31 Oct · 10:00")
//   for a walking frame the whole hero leaves no room on.
// - Lifetimes (critique B3, CaptureTiming): confirm and choose 18 s from the send, before the display dims; added the
//   Undo window; removed and deferred 6 s; reading none (the run ends it).
// - What the model and History get: `modelSummary` never names the title or the place (M9); `historySummary` keeps the
//   title unless the event is private (MemorySealer, the model note's own rule). The card is never Recent, Last card or
//   Kept (`LensMemoryGate.mayKeep`): its Add would come back on a card nobody decides on any more.
// - `pinchRule`: Add and the picks count only 0.8 s after each transmit, once per card (DecisionPinchGuard; C6 adds it to
//   LensController's one guard).
// Everything is decided when the card is built: nothing ticks. Nothing here is hardware-verified.

import Foundation

/// Where an add goes, and how many calendars (or reminders lists) the phone can write to: the card names it only when
/// there is more than one (critique M15: a shared or work default calendar is outward).
struct CaptureTarget: Equatable, Sendable {
    var name: String
    var writable: Int
}

struct CaptureCard: Equatable, Sendable {
    enum Stage: String, Equatable, Sendable, CaseIterable {
        /// The photo is being read (the design's F2 with an `e_` id, critique B4): Hide hides the card and the read goes
        /// on; Cancel stops it.
        case reading
        /// One upcoming event, or an undated reminder: Add · Cancel (F3).
        case confirm
        /// Two or three upcoming events: 1 · 2, say 3 or "all" (F4).
        case choose
        /// Written: Done · Undo for the Undo window (F5).
        case added
        /// Undone: Done (F6).
        case removed
        /// Pinched while the phone was locked: written when it unlocks (critique M11): Done.
        case deferred
    }

    /// One event as the card shows it.
    struct Item: Equatable, Sendable {
        /// "Sat 31 Oct", "Thu 14 Jan 2027" (another year), "1 Nov?" (the date is in doubt: no weekday), "No date".
        var date: String
        /// "10:00–18:00", "19:00", "All day", "By 17:00" (a deadline), "10:00?" (in doubt); a reminder's due time; nil for
        /// an undated reminder.
        var time: String?
        /// The pick rows' time: the start ("10:00", "10:00?"), "All day" or "By 17:00"; a reminder's due time.
        var start: String?
        var title: String
        /// The meta row under the title: the place; for a reminder of a timed event the event itself ("Event 10:00 ·
        /// Shoreditch"), of a deadline when it is due ("Due 17:00"). nil when there is none.
        var detail: String?
        /// Walking (the plan's testHeroNeverDroppedOrCut: the label, the hero, a one-line title and the notice all stay):
        /// the hero's shorter whole forms, fullest first, for a walking frame the whole hero leaves no room on: the start
        /// without the end ("Sat 31 Oct · 10:00"; the end stays on the Still card and goes into the calendar), then without
        /// the weekday ("31 Oct · 10:00", "14 Jan 2027 · 10:00am"), then a deadline's time without "By" ("14 Jan 2027 ·
        /// 5:00pm?": the label says "Add deadline?"). Never a cut, and a "?" stays with its field.
        /// `LensV2Composer.captureWalkingGroups` takes the first that fits.
        var walking: [String]

        init(date: String, time: String? = nil, start: String? = nil, title: String, detail: String? = nil,
             walking: [String] = []) {
            self.date = date
            self.time = time
            self.start = start
            self.title = title
            self.detail = detail
            self.walking = walking
        }

        /// The compact hero (M15): "Sat 31 Oct · 10:00–18:00", "No date". Never cut.
        var hero: String { time.map { date + " · " + $0 } ?? date }

        /// A pick or several-events row in one line ("Sat 31 Oct 10:00 Hackathon"): the v1 list and History.
        var rowText: String { [date, start, title].compactMap { $0 }.joined(separator: " ") }
    }

    var stage: Stage
    var want: CaptureWant
    /// "Add to calendar?", "Add deadline?", "Remind you?", "Add which? · 3 found", "Added to calendar", "Reminder set",
    /// "Added 3 events", "3 reminders set", "Adds when you unlock", "Removed", "Reading the date", "Still reading".
    var label: String
    var items: [Item] = []
    /// Upcoming events the pick card leaves to the phone ("+4 more on your phone").
    var more = 0
    /// The one notice (honesty) row, never dropped: the highest-priority hedge, or "Reminder without a date".
    var notice: String? = nil
    /// "Calendar · Home": where it goes, only when more than one calendar (or list) is writable.
    var target: String? = nil
    /// Reading: "since 14:02", the ask on the phone's clock.
    var since: String? = nil
}

// MARK: - Lens rules

extension CaptureCard {
    /// Every capture card's frame id starts with this (LensController.idPrefix): the pinch rule and the lens-tap routing
    /// (C8) know capture's frames by it (the machine's are `h_`).
    static let idPrefix = "e_"

    /// Critique B3: Add and the pick card's 1 and 2 count only CaptureTiming.armDelay (0.8 s) after each transmit of a
    /// capture card, and once per card (DecisionPinchGuard, LensController.handleTap). Hide, Cancel, Done and Undo are never
    /// held back. Defined here like HandsLensCopy.decisionPinchRule, so a hostless test pins it.
    static let pinchRule = DecisionPinchGuard.Rule(actions: [.add, .choiceA, .choiceB], framePrefix: idPrefix,
                                                   armDelay: CaptureTiming.armDelay)

    /// The card asks for his decision: Add, or a pick.
    var asks: Bool { stage == .confirm || stage == .choose }

    /// `content` is a capture card that asks (keep-alive skips it, critique B3).
    static func asks(_ content: LensContent?) -> Bool {
        guard case .capture(let card)? = content else { return false }
        return card.asks
    }

    /// M15: the Saved card's checkmarkCircle on the label of a card that confirms an add; never a literal check mark.
    var labelGlyph: LensGlyph? { stage == .added || stage == .deferred ? .checkmarkCircle : nil }

    /// The card's own rail (LensFrames.restingRail), with the voice state's word: Add first (the ask is his, so Add takes
    /// the focus, decision D6), the picks, Done before Undo, Hide before Cancel.
    func rail(_ word: StateWord) -> LensRail {
        switch stage {
        case .reading: return LensRail(word, primary: .hide, secondary: .cancel)
        case .confirm: return LensRail(word, primary: .add, secondary: .cancel)
        case .choose: return LensRail(word, primary: .choiceA, secondary: .choiceB)
        case .added: return LensRail(word, primary: .done, secondary: .undo)
        case .removed, .deferred: return LensRail(word, primary: .done)
        }
    }

    /// When the card leaves the lens (LensFrameDeriver.cardDeadline), counted from its send: the asking cards before the
    /// display dims (then the item waits on the phone), Added the Undo window (`undo` seconds), the rest 6 s; reading has
    /// no clock of its own (the run ends it).
    func deadline(sentAt: Double, undo: Double) -> Double? {
        switch stage {
        case .reading: return nil
        case .confirm, .choose: return sentAt + CaptureTiming.confirmSeconds
        case .added: return sentAt + undo
        case .removed, .deferred: return sentAt + CaptureTiming.removedSeconds
        }
    }

    /// The pick card's hint (design §2.4 F4).
    var pickHint: String? { stage == .choose && items.count >= 2 ? Copy.pickHint(shown: items.count) : nil }

    /// The pick card's last row when more events are on the phone.
    var moreRow: String? { stage == .choose && more > 0 ? Copy.more(more) : nil }

    /// The v1 form (renderers, estimators, an overflowing v2 frame): the label as the plate's heading, then the hero and
    /// the title, with the notice (else the target) as the info row; the reading card as the working line; the pick card
    /// and several events as a numbered (pick) or plain list.
    var legacy: LensContent {
        switch stage {
        case .reading:
            return .working(text: label)
        case .choose:
            return .list(topic: label, page: nil, items: items.enumerated().map { "\($0.offset + 1) · " + $0.element.rowText })
        case .confirm, .added, .removed, .deferred:
            guard items.count == 1, let item = items.first else { return .list(topic: label, page: nil, items: items.map(\.rowText)) }
            return .answer(hero: label, lines: [item.hero, item.title],
                           provenance: (notice ?? target).map { LensProvenance(glyph: .iCircle, text: $0, isMemoryDisclosure: false) })
        }
    }

    /// The model's "Lens shows" line (LensController.summary): the stage's words and the date, never a title or a place
    /// (critique M9).
    var modelSummary: String {
        let head = "capture card from the phone: \"" + label + "\""
        if stage == .reading || items.isEmpty { return head }
        if items.count == 1, let item = items.first { return head + " " + item.hero + " (the title is not repeated here)" }
        return head + " (the titles are not repeated here)"
    }

    /// The History card: the stage's words, the date and the title, except a private event's title (MemorySealer, the
    /// model note's own rule `CaptureMessage.isPrivate`).
    var historySummary: String {
        func title(_ item: Item) -> String? { CaptureMessage.isPrivate(title: item.title, place: item.detail) ? nil : item.title }
        if items.count == 1, let item = items.first, stage != .choose {
            return ([label, item.hero] + [title(item)].compactMap { $0 }).joined(separator: " · ")
        }
        let rows = items.map { item in [item.date, item.start, title(item)].compactMap { $0 }.joined(separator: " ") }
        return ([label] + rows).joined(separator: " · ")
    }

    /// Every string the card can show (the local lens text log).
    var visibleStrings: [String] {
        var out = [label] + [since].compactMap { $0 }
        if stage == .choose || items.count > 1 {
            for item in items { out += [item.date, item.start, item.title].compactMap { $0 } }
        } else if let item = items.first {
            out += [item.hero, item.title] + (stage == .confirm ? [item.detail].compactMap { $0 } : [])
        }
        return out + [notice, target, moreRow, pickHint].compactMap { $0 }
    }

    /// The card's words (the TTL input; its life is fixed anyway).
    var weightText: String { visibleStrings.joined(separator: " ") }
}

// MARK: - Copy (design §2.4 with Critique M15)

extension CaptureCard {
    enum Copy {
        static let addCalendar = "Add to calendar?"
        static let addDeadline = "Add deadline?"
        static let remind = "Remind you?"
        static let addedCalendar = "Added to calendar"
        static let reminderSet = "Reminder set"
        static let deferred = "Adds when you unlock"
        static let removed = "Removed"
        static let reading = "Reading the date"
        static let stillReading = "Still reading"
        static let noDate = "No date"
        static let allDay = "All day"
        static let undatedNotice = "Reminder without a date"
        /// The target calendar's title is cut at a word to this many characters (design §2.4 F5).
        static let targetCap = 18

        static func pick(found: Int) -> String { "Add which? · \(found) found" }
        static func added(_ count: Int, want: CaptureWant) -> String {
            if count == 1 { return want == .reminder ? reminderSet : addedCalendar }
            return want == .reminder ? "\(count) reminders set" : "Added \(count) events"
        }
        static func more(_ count: Int) -> String { "+\(count) more on your phone" }
        static func pickHint(shown: Int) -> String { shown > 2 ? "Pinch 1 or 2 · say 3 or “all”" : "Pinch 1 or 2 · say “both”" }
        static func target(_ name: String, want: CaptureWant) -> String { (want == .reminder ? "Reminders · " : "Calendar · ") + name }
        static func since(_ clock: String) -> String { "since " + clock }

        /// The notice for a hedge (design §2.4's table); a missing end is never one.
        static func notice(_ hedge: CaptureHedge, relativeWord: String?) -> String? {
            switch hedge {
            case .weekdayMismatch: return "Day and date disagree"
            case .readerDisagree: return "Date read two ways · check"
            case .dateUnclear: return "Date not clear · check"
            case .timeUnclear: return "Time not clear · check"
            case .relative:
                guard let word = relativeWord?.trimmingCharacters(in: .whitespaces), !word.isEmpty else {
                    return "Day in words on the photo"
                }
                return "Photo said “" + word + "”"
            case .weekdayOnly: return "Only the day was on it"
            case .noYear: return "Year not on the photo"
            case .titleUnclear: return "Title read two ways · check"
            case .placeUnclear: return "Place read two ways · check"
            case .endMissing: return nil
            }
        }
    }
}

// MARK: - Builders (from CaptureResolver's events)

extension CaptureCard {
    /// When and where the card is built: `now` decides which year is "this" year and a reminder's due time; the phone's
    /// clock setting decides "10:00" or "10:00am".
    struct Context: Equatable, Sendable {
        var now: Date
        var zone: TimeZone
        var uses24h: Bool

        init(now: Date, zone: TimeZone, uses24h: Bool) {
            self.now = now
            self.zone = zone
            self.uses24h = uses24h
        }
    }

    /// The reading card: "Reading the date", "Still reading" once the read is slow (CaptureTiming.stillReadingAfter).
    static func reading(want: CaptureWant, since: Date, slow: Bool = false, in c: Context) -> CaptureCard {
        CaptureCard(stage: .reading, want: want, label: slow ? Copy.stillReading : Copy.reading,
                    since: Copy.since(clock(CaptureClock.wall(since, zone: c.zone).minutes, uses24h: c.uses24h)))
    }

    /// The Add card: one upcoming event (CapturePlan.confirm), or an undated reminder (CapturePlan.undated).
    static func confirm(_ event: CaptureEvent, want: CaptureWant, in c: Context, target: CaptureTarget? = nil) -> CaptureCard {
        let label = want == .reminder ? Copy.remind : (event.kind == .deadline ? Copy.addDeadline : Copy.addCalendar)
        let notice = want == .reminder && event.day == nil
            ? Copy.undatedNotice : event.notice.flatMap { Copy.notice($0, relativeWord: event.relativeWord) }
        return CaptureCard(stage: .confirm, want: want, label: label, items: [item(event, want: want, in: c)], notice: notice,
                           target: targetRow(target, want: want))
    }

    /// The pick card: the first 2-3 upcoming events (CapturePlan.choose); `more` are on the phone.
    static func choose(_ events: [CaptureEvent], more: Int, want: CaptureWant, in c: Context) -> CaptureCard {
        CaptureCard(stage: .choose, want: want, label: Copy.pick(found: events.count + max(0, more)),
                    items: events.map { item($0, want: want, in: c) }, more: max(0, more))
    }

    /// The Added card (one event, or several from a pick's "all").
    static func added(_ events: [CaptureEvent], want: CaptureWant, in c: Context, target: CaptureTarget? = nil) -> CaptureCard {
        CaptureCard(stage: .added, want: want, label: Copy.added(events.count, want: want),
                    items: events.map { item($0, want: want, in: c) }, target: targetRow(target, want: want))
    }

    /// The Removed card after an Undo.
    static func removed(_ events: [CaptureEvent], want: CaptureWant, in c: Context) -> CaptureCard {
        CaptureCard(stage: .removed, want: want, label: Copy.removed, items: events.map { item($0, want: want, in: c) })
    }

    /// Critique M11: pinched while the phone was locked; written when it unlocks.
    static func deferred(_ events: [CaptureEvent], want: CaptureWant, in c: Context, target: CaptureTarget? = nil) -> CaptureCard {
        CaptureCard(stage: .deferred, want: want, label: Copy.deferred, items: events.map { item($0, want: want, in: c) },
                    target: targetRow(target, want: want))
    }

    /// "Calendar · Home" when more than one calendar (or list) is writable, else nil.
    static func targetRow(_ target: CaptureTarget?, want: CaptureWant) -> String? {
        guard let target, target.writable > 1 else { return nil }
        let name = CaptureText.cut(CaptureText.clean(target.name), to: Copy.targetCap)
        return name.isEmpty ? nil : Copy.target(name, want: want)
    }

    /// One event's strings. A hedged field carries "?" in its own place: the time ("10:00?"), or the date, which then
    /// drops its weekday ("1 Nov?", it may be the part that disagrees).
    static func item(_ e: CaptureEvent, want: CaptureWant, in c: Context) -> Item {
        let thisYear = CaptureClock.wall(c.now, zone: c.zone).day.year
        let mark = e.timeQuestioned ? "?" : ""
        func t(_ minutes: Int) -> String { clock(minutes, uses24h: c.uses24h) }
        var day = e.day
        var time: String?
        var start: String?
        // The start (a reminder's due time) alone with its "?": a deadline's shortest walking form has no "By".
        var clockOnly: String?
        var detail = e.place
        if want == .reminder {
            // When it is due (CaptureWritePlan: 1 hour before a timed event, at its start when that has passed, 09:00 on a
            // date), with the event itself below it.
            if let due = CaptureWritePlan.make(e, want: .reminder, now: c.now, zone: c.zone, alert: .off)?.due {
                day = due.day
                time = t(due.minutes) + mark
                start = time
                clockOnly = time
            }
            if let s = e.start { detail = (e.kind == .event ? "Event " : "Due ") + t(s) + (e.place.map { " · " + $0 } ?? "") }
        } else if e.kind == .deadline {
            clockOnly = e.start.map { t($0) + mark }
            time = clockOnly.map { "By " + $0 } ?? Copy.allDay
            start = time
        } else if let s = e.start {
            time = t(s) + (e.end.map { "–" + t($0) } ?? "") + mark
            start = t(s) + mark
            clockOnly = start
        } else {
            time = Copy.allDay
            start = Copy.allDay
        }
        guard let shown = day else { return Item(date: Copy.noDate, title: e.title, detail: detail) }
        var item = Item(date: dateText(shown, questioned: e.dateQuestioned, thisYear: thisYear), time: time, start: start,
                        title: e.title, detail: detail)
        item.walking = walkingForms(item, bareDate: bareDate(shown, questioned: e.dateQuestioned, thisYear: thisYear),
                                    clockOnly: clockOnly)
        return item
    }

    /// `Item.walking`: the date with the start, the date without its weekday with the start, then with the start's clock
    /// alone; fullest first, never the hero itself, never twice.
    static func walkingForms(_ item: Item, bareDate: String, clockOnly: String?) -> [String] {
        func form(_ date: String, _ time: String?) -> String { time.map { date + " · " + $0 } ?? date }
        var out: [String] = []
        for f in [form(item.date, item.start), form(bareDate, item.start), form(bareDate, clockOnly ?? item.start)]
        where f != item.hero && !out.contains(f) {
            out.append(f)
        }
        return out
    }

    /// "Sat 31 Oct", "Thu 14 Jan 2027" in another year; in doubt "31 Oct?" (no weekday).
    static func dateText(_ day: LocalDay, questioned: Bool, thisYear: Int) -> String {
        guard questioned else { return CaptureClock.dayLabel(day, year: day.year != thisYear) }
        return bareDate(day, questioned: true, thisYear: thisYear)
    }

    /// The date without its weekday: "31 Oct", "14 Jan 2027" in another year; in doubt "31 Oct?".
    static func bareDate(_ day: LocalDay, questioned: Bool, thisYear: Int) -> String {
        "\(day.day) " + CaptureClock.monthNames[day.month - 1] + (day.year != thisYear ? " \(day.year)" : "")
            + (questioned ? "?" : "")
    }

    /// "09:30" (24 h) or "9:30am" (12 h), as the lens's other cards; 1440 (midnight, an end) is "00:00" or "12:00am".
    static func clock(_ minutes: Int, uses24h: Bool) -> String {
        guard !uses24h else { return CaptureClock.hhmm(minutes) }
        let m = (minutes % 1440 + 1440) % 1440
        let h = m / 60
        return "\(h % 12 == 0 ? 12 : h % 12):" + String(format: "%02d", m % 60) + (h < 12 ? "am" : "pm")
    }
}

// MARK: - Never kept

extension LensMemoryGate {
    /// Wave 2 capture C5: what may become Last card ("show that again") or the Kept row. A capture card never does: it would
    /// come back with its Add (or Undo) on a card nobody decides on any more; a new topic clears it (reason new_topic) and
    /// the run parks the item (C8). LensController's demotion and its Last card test read this beside `mayRemember`.
    static func mayKeep(_ content: LensContent?) -> Bool {
        if case .capture? = content { return false }
        return true
    }
}
