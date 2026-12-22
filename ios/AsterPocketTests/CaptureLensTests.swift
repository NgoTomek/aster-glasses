// Wave 2 capture C5 (docs/wave2/capture-design.md §2.4 and §2.6 with its Critique B3, B4, M9, M11 and M15; the build
// plan's C5): the capture card on the lens. The builder's exact copy with 24 h and 12 h clocks; the target calendar row;
// every card fits Still and Moving at the conservative widths with whatever rides on a card in the app, at both lens
// positions; the compact hero (the date and time) and the notice are never dropped or cut, and walking keeps the label
// too (the plan's testHeroNeverDroppedOrCut: a hero that would leave it no room gives way to a shorter whole form, never
// the label: c5c6 skeptic, should-fix 1); the rows are chosen once with
// the tallest (stacked) rail and one note row, so neither a rail change (Listening · Add · Cancel, Mic off · Add · Cancel,
// Speaking · Stop) nor the note the voice state puts on the card re-lays it out (the lens-glasses#1 lesson); the rails,
// lifetimes and keep-alive per stage; the v1 shapes and the summaries; and the card is never Recent, Last card or Kept.
// Nothing in the app presents the card yet (C8). "Now" is Sat 24 Oct 2026 14:02 BST (Europe/London), as the design.
// Synthetic events only. Nothing here is hardware-verified.

import XCTest

final class CaptureLensTests: XCTestCase {
    private let zone = TimeZone(identifier: "Europe/London")!
    private let wall0 = LensV2Samples.wall0
    private var savedTable = LensWidthTable.conservative

    override func setUp() {
        super.setUp()
        savedTable = LensWidthTable.current
        LensWidthTable.current = .conservative
    }

    override func tearDown() {
        LensWidthTable.current = savedTable
        super.tearDown()
    }

    // MARK: Events and cards

    /// Sat 24 Oct 2026 14:02 BST.
    private var now: Date { LocalDay(year: 2026, month: 10, day: 24).at(hour: 14, minute: 2, in: zone) }

    private func ctx(_ h24: Bool = true) -> CaptureCard.Context { CaptureCard.Context(now: now, zone: zone, uses24h: h24) }

    private func day(_ y: Int, _ m: Int, _ d: Int) -> LocalDay { LocalDay(year: y, month: m, day: d) }

    /// A resolved event (times in minutes after midnight), as CaptureDateResolver gives it.
    private func event(_ title: String = "Northbridge Hackathon", _ on: LocalDay? = LocalDay(year: 2026, month: 10, day: 31),
                       start: Int? = 600, end: Int? = 1080, kind: CaptureKind = .event, place: String? = "Shoreditch Town Hall",
                       hedges: [CaptureHedge] = [], relative: String? = nil) -> CaptureEvent {
        CaptureEvent(index: 0, title: title, kind: kind, day: on, start: start, end: end, place: place,
                     hedges: CaptureHedge.ordered(hedges), relativeWord: relative)
    }

    /// 60 characters.
    private let longTitle = "The Northbridge Community Hackathon and Winter Robotics Fair"
    private let longPlace = "Shoreditch Town Hall, 380 Old Street, London"

    /// The heaviest Add card: a 60-character title, a long place, another year (so the year is on the hero).
    private func heavy(hedges: [CaptureHedge] = [], relative: String? = nil) -> CaptureEvent {
        event(longTitle, day(2027, 1, 14), place: longPlace, hedges: hedges, relative: relative)
    }

    /// Three upcoming events for the pick card, soonest first (CapturePlanner's order).
    private func three(long: Bool = false) -> [CaptureEvent] {
        [event(long ? longTitle : "Hackathon", day(2026, 10, 31), start: 600, end: 1080),
         event(long ? "Demo day for the spring robotics society" : "Demo day", day(2026, 11, 1), start: 840, end: nil),
         event(long ? "Social and quiz night at the student union" : "Social", day(2026, 11, 2), start: 1110, end: nil)]
    }

    private let manyCalendars = CaptureTarget(name: "Home", writable: 2)

    /// Every card the builders make, with both clocks: each stage, the heaviest Add card with each notice, the design's
    /// variants (start only, all day, next year, deadlines, reminders), a pick card with 3 rows + more, several added.
    private func everyCard() -> [(name: String, card: CaptureCard)] {
        var out: [(String, CaptureCard)] = []
        for h24 in [true, false] {
            let c = ctx(h24)
            let clock = h24 ? "24h" : "12h"
            func add(_ name: String, _ card: CaptureCard) { out.append((name + "/" + clock, card)) }
            add("reading", .reading(want: .calendar, since: now, in: c))
            add("still-reading", .reading(want: .reminder, since: now, slow: true, in: c))
            add("add", .confirm(event(), want: .calendar, in: c))
            add("add-target", .confirm(event(), want: .calendar, in: c, target: manyCalendars))
            add("add-heavy", .confirm(heavy(), want: .calendar, in: c,
                                      target: CaptureTarget(name: "Family and friends shared", writable: 3)))
            for hedge in CaptureHedge.allCases where hedge.isNotice {
                add("add-heavy-" + hedge.rawValue, .confirm(heavy(hedges: [hedge], relative: "this weekend"), want: .calendar,
                                                            in: c, target: manyCalendars))
                add("add-" + hedge.rawValue, .confirm(event(hedges: [hedge], relative: "tomorrow"), want: .calendar, in: c))
            }
            add("start-only", .confirm(event("Kite Collective", day(2026, 11, 13), start: 1140, end: nil), want: .calendar, in: c))
            add("all-day", .confirm(event("Winter craft fair", day(2026, 11, 7), start: nil, end: nil), want: .calendar, in: c))
            add("next-year", .confirm(event("Robotics society talk", day(2027, 1, 14), start: 1170, end: nil, hedges: [.noYear]),
                                      want: .calendar, in: c))
            add("deadline", .confirm(event("Applications close", day(2026, 11, 6), start: 1020, end: nil, kind: .deadline,
                                           place: nil), want: .calendar, in: c))
            add("deadline-dated", .confirm(event("Applications close", day(2026, 11, 6), start: nil, end: nil, kind: .deadline,
                                                 place: nil), want: .calendar, in: c))
            // Another year with the time in doubt: the hero's shortest walking form (12 h: the time without "By").
            add("deadline-next-year", .confirm(event("Applications close", day(2027, 1, 14), start: 1020, end: nil,
                                                     kind: .deadline, place: nil, hedges: [.noYear, .timeUnclear]),
                                               want: .calendar, in: c))
            add("reminder-timed", .confirm(event("Hackathon", place: "Shoreditch"), want: .reminder, in: c))
            add("reminder-heavy", .confirm(heavy(hedges: [.timeUnclear]), want: .reminder, in: c,
                                           target: CaptureTarget(name: "Personal", writable: 2)))
            add("reminder-dated", .confirm(event("Applications close", day(2026, 11, 6), start: nil, end: nil, kind: .deadline,
                                                 place: nil), want: .reminder, in: c))
            add("reminder-undated", .confirm(event("Buy printer ink", nil, start: nil, end: nil, kind: .task, place: nil),
                                             want: .reminder, in: c))
            add("pick-3", .choose(three(), more: 0, want: .calendar, in: c))
            add("pick-2", .choose(Array(three().prefix(2)), more: 0, want: .calendar, in: c))
            add("pick-3-more-long", .choose(three(long: true), more: 4, want: .calendar, in: c))
            add("pick-hedged", .choose([event("Hackathon", day(2027, 1, 14), hedges: [.weekdayMismatch, .timeUnclear]),
                                        event("Demo day", day(2027, 1, 15), start: 840, end: nil, hedges: [.dateUnclear])],
                                       more: 0, want: .reminder, in: c))
            add("added", .added([event()], want: .calendar, in: c))
            add("added-heavy", .added([heavy()], want: .calendar, in: c,
                                      target: CaptureTarget(name: "Family and friends shared", writable: 3)))
            add("added-3", .added(three(long: true), want: .calendar, in: c, target: manyCalendars))
            add("reminder-set", .added([event("Hackathon", place: "Shoreditch")], want: .reminder, in: c))
            add("removed", .removed([heavy()], want: .calendar, in: c))
            add("removed-3", .removed(three(), want: .calendar, in: c))
            add("deferred", .deferred([heavy()], want: .calendar, in: c, target: manyCalendars))
        }
        return out
    }

    // MARK: Lens harness (as LeaveLensComposerTests)

    /// What rides on a card in the app (LensStateModel.cardFrame, recordingFrame): nothing; while listening the route
    /// qualifier (the screen may drop it) or the task board's summary (status channel: never dropped); while Aster speaks
    /// on a half-duplex route "Pinch to stop" (degraded: never dropped); during a memo the REC row.
    private enum Extra: String, CaseIterable { case none, route, summary, pinch, rec }

    private func summaryNote(_ tasks: [TaskItem], now: Double) -> LensNote? {
        TaskCopy.summaryNote(tasks, now: now).map { LensNote(TaskCopy.summaryGlyph(tasks), $0, channel: .status) }
    }

    private func apply(_ extra: Extra, _ f: inout LensFrame, _ c: inout LensV2Context) {
        switch extra {
        case .none: break
        case .route: f.note = LensFrames.routeNote("Earbud mic")
        case .summary:
            let tasks = [LensV2Samples.task(1, "Pret prices"), LensV2Samples.task(2, "Leeds trains", .done, finished: 995)]
            c.tasks = tasks
            f.note = summaryNote(tasks, now: c.now)
        case .pinch: f.note = LensFrames.pinchToStopNote
        case .rec:
            c.memo = MemoLensState(since: c.now - 65)
            f.note = LensFrames.recNote(elapsed: 65, step: LensTiming.recNoteStepOverCard)
        }
    }

    /// The rails a capture card can have (LensStateModel.cardFrame; it keeps its own rail under Mic off): its own with
    /// Listening and with Mic off, Speaking · Stop, and Mic off · Stop; the route qualifier rides only the Listening and
    /// Speaking rails; during a memo also Recording · Stop.
    private func rails(_ card: CaptureCard, _ extra: Extra) -> [LensRail] {
        switch extra {
        case .route: return [card.rail(.listening), LensFrames.speakingRail]
        case .rec: return [card.rail(.listening), card.rail(.micOff), LensFrames.recordingRail]
        case .none, .summary, .pinch: return [card.rail(.listening), card.rail(.micOff), LensFrames.speakingRail,
                                             LensFrames.micOffStopRail]
        }
    }

    /// Every (rail, note) pair LensStateModel.cardFrame gives a capture card with `board` on the task board.
    private func cardStates(_ card: CaptureCard, board: [TaskItem]) -> [(name: String, rail: LensRail, note: LensNote?)] {
        let summary = summaryNote(board, now: 1000)
        let route = LensFrames.routeNote("Earbud mic")
        let speaking = LensFrames.speakingRail
        let own = card.rail(.listening)
        return [
            ("listening", own, summary),
            ("listening, earbud mic", own, route),
            ("speaking", speaking, nil),
            ("speaking, half duplex", speaking, LensFrames.pinchToStopNote),
            ("speaking, captions", speaking, LensFrames.captionNote("It's on Saturday, so pinch Add if you want it in")),
            ("speaking, earbud mic", speaking, route),
            ("mic off", card.rail(.micOff), summary),
            ("mic off, a result ready", card.rail(.micOff), LensFrames.resultReadyNote(topic: "Pret prices")),
            ("mic off, Aster speaking", LensFrames.micOffStopRail, summary),
            ("connecting", LensRail(.connecting, primary: own.primary, secondary: own.secondary), route),
            ("working", LensRail(.working, primary: own.primary, secondary: own.secondary), route),
            ("looking", LensFrames.lookingRail, route),
        ]
    }

    private func lensContext(_ mode: LV2Mode, weather: Bool = true) -> LensV2Context {
        var c = LensV2Context()
        c.mode = mode
        c.now = 1000
        c.wallOffset = wall0 - 1000
        c.timeZone = zone
        if weather { c.weather = LV2Weather(temperature: "14°", condition: "light rain", outlook: nil) }
        c.events = [LV2Event(title: "ML lecture", start: Date(timeIntervalSince1970: wall0 + 1680), end: nil, location: "Bush House")]
        return c
    }

    private func frame(_ card: CaptureCard, rail: LensRail? = nil, lift: Double = 0) -> LensFrame {
        LensFrames.card(id: CaptureCard.idPrefix + "test", .capture(card), rail: rail ?? card.rail(.listening), lift: lift)
    }

    private func compose(_ card: CaptureCard, _ c: LensV2Context, rail: LensRail? = nil, lift: Double = 0,
                         extra: Extra = .none) -> LV2Frame {
        var f = frame(card, rail: rail, lift: lift)
        var c = c
        apply(extra, &f, &c)
        return LensV2Composer.compose(f, c)!
    }

    private func lines(_ f: LV2Frame, _ tag: String) -> [LV2Line] {
        f.main.first { $0.tag == tag }?.blocks.compactMap(\.line) ?? []
    }

    private func allLines(_ f: LV2Frame) -> [LV2Line] { f.main.flatMap { $0.blocks.compactMap(\.line) } }

    private func assertFits(_ f: LV2Frame, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let r = LV2Check.run(f)
        XCTAssertFalse(r.overflow, "\(name): \(r.problems)", file: file, line: line)
        XCTAssertLessThanOrEqual(r.chars, f.mode == .still ? 280 : 160, name, file: file, line: line)
        XCTAssertLessThanOrEqual(r.headings, 1, name, file: file, line: line)
        XCTAssertLessThanOrEqual(r.bodies, 2, name, file: file, line: line)
        XCTAssertLessThanOrEqual(r.plates, 1, name, file: file, line: line)
        XCTAssertEqual(f.screen, "capture", name, file: file, line: line)
    }

    /// The rows that never go (critique M15 with the plan's testHeroNeverDroppedOrCut): the label (walking too), the compact
    /// hero (one row, never cut: walking the whole hero or one of its shorter whole forms, on one line beside a notice), the
    /// title (one line while walking), the notice (walking right under the hero, in its group); a pick card's first two rows
    /// with their date and time whole; the reading card's line; and what rides on the card (the note or the REC row).
    private func assertKeepsTheCard(_ f: LV2Frame, _ card: CaptureCard, extra: Extra, _ name: String,
                                    file: StaticString = #filePath, line: UInt = #line) {
        let moving = f.mode == .moving
        let label = lines(f, "label").first
        if card.stage == .reading {
            XCTAssertEqual(lines(f, "current").first?.main.text, card.label, "\(name): the reading line", file: file, line: line)
        } else if card.stage == .choose || card.items.count > 1 {
            XCTAssertEqual(label?.main.text, card.label, "\(name): the label", file: file, line: line)
            let rows = lines(f, "rows")
            for (i, item) in card.items.prefix(2).enumerated() {
                XCTAssertTrue(rows.indices.contains(i), "\(name): row \(i + 1)", file: file, line: line)
                guard rows.indices.contains(i) else { continue }
                XCTAssertEqual(rows[i].lead?.text, item.date, "\(name): row \(i + 1) date whole", file: file, line: line)
                XCTAssertEqual(rows[i].trailing?.text, item.start, "\(name): row \(i + 1) time whole", file: file, line: line)
                XCTAssertEqual(rows[i].mark, card.stage == .choose ? "\(i + 1)" : nil, name, file: file, line: line)
            }
        } else {
            let item = card.items[0]
            let hero = lines(f, "hero")
            // The label, walking too: it says what Add does ("Add deadline?"; "Remind you?", whose hero is when the reminder
            // is due, not the event).
            XCTAssertEqual(label?.main.text, card.label, "\(name): the label", file: file, line: line)
            // The hero: one never-cut row, whole and never dropped: Still the whole hero, walking the whole hero or one of
            // its shorter whole forms.
            let heroRows = hero.filter(\.neverCut)
            XCTAssertEqual(heroRows.count, 1, "\(name): one hero row", file: file, line: line)
            let shown = heroRows.first?.main.text ?? ""
            XCTAssertTrue(shown == item.hero || (moving && item.walking.contains(shown)), "\(name): the hero, whole: \(shown)",
                          file: file, line: line)
            XCTAssertEqual(heroRows.first?.drop, .never, "\(name): the hero never drops", file: file, line: line)
            let title = hero.first { !$0.neverCut && $0.main.style == .body }
            XCTAssertNotNil(title, "\(name): the title", file: file, line: line)
            XCTAssertEqual(title?.maxLines, moving ? 1 : 2, "\(name): the title's lines", file: file, line: line)
            if let notice = card.notice {
                // Still the footer; walking the row right under the hero it qualifies, in the hero group.
                let row = (moving ? hero : lines(f, "notice")).first { $0.main.text == notice }
                XCTAssertNotNil(row, "\(name): the notice", file: file, line: line)
                XCTAssertEqual(row?.drop, .never, "\(name): the notice never drops", file: file, line: line)
                XCTAssertEqual(row?.glyph, .info, "\(name): the notice's glyph", file: file, line: line)
                if moving {
                    XCTAssertEqual(Array(hero.map(\.main.text).suffix(2)), [shown, notice], "\(name): the notice under the hero",
                                   file: file, line: line)
                    XCTAssertEqual(heroRows.first?.maxLines, 1, "\(name): the hero on one line beside a notice",
                                   file: file, line: line)
                }
            }
        }
        switch extra {
        case .none: break
        case .rec: XCTAssertNotNil(f.main.first { $0.tag == "rec" }, "\(name): the REC row", file: file, line: line)
        // The route qualifier may drop on this screen, but it fits in the room kept for a note.
        case .route, .summary, .pinch: XCTAssertNotNil(f.main.first { $0.tag == "note" }, "\(name): the note", file: file, line: line)
        }
    }

    // MARK: Copy (M15 over §2.4)

    func testCardCopyExactStrings() {
        // The Add card: one compact hero row, the title, the place; no "From photo" row, no notice, no target.
        let add = CaptureCard.confirm(event(), want: .calendar, in: ctx())
        XCTAssertEqual(add.stage, .confirm)
        XCTAssertEqual(add.want, .calendar)
        XCTAssertEqual(add.label, "Add to calendar?")
        XCTAssertNil(add.labelGlyph)
        XCTAssertEqual(add.items, [CaptureCard.Item(date: "Sat 31 Oct", time: "10:00–18:00", start: "10:00",
                                                    title: "Northbridge Hackathon", detail: "Shoreditch Town Hall",
                                                    walking: ["Sat 31 Oct · 10:00", "31 Oct · 10:00"])])
        XCTAssertEqual(add.items.first?.hero, "Sat 31 Oct · 10:00–18:00")
        XCTAssertNil(add.notice)
        XCTAssertNil(add.target)
        XCTAssertFalse(add.visibleStrings.contains { $0.contains("From photo") })
        let add12 = CaptureCard.confirm(event(), want: .calendar, in: ctx(false))
        XCTAssertEqual(add12.items.first?.hero, "Sat 31 Oct · 10:00am–6:00pm")
        XCTAssertEqual(add12.items.first?.start, "10:00am")

        // Walking (the plan's testHeroNeverDroppedOrCut: the label, the hero, a one-line title and the notice all stay):
        // the hero's shorter whole forms, fullest first, for a frame where the whole hero leaves no room: the start without
        // the end, then without the weekday, then a deadline's time without "By" (the label says "Add deadline?"). Never a
        // cut; a "?" stays with its field.
        func walking(_ e: CaptureEvent, _ want: CaptureWant = .calendar, h24: Bool = true) -> [String]? {
            CaptureCard.confirm(e, want: want, in: ctx(h24)).items.first?.walking
        }
        XCTAssertEqual(add12.items.first?.walking, ["Sat 31 Oct · 10:00am", "31 Oct · 10:00am"])
        XCTAssertEqual(walking(event("Kite Collective", day(2026, 11, 13), start: 1140, end: nil)), ["13 Nov · 19:00"])
        XCTAssertEqual(walking(event("Winter craft fair", day(2026, 11, 7), start: nil, end: nil)), ["7 Nov · All day"])
        XCTAssertEqual(walking(event("Robotics society talk", day(2027, 1, 14), start: 1170, end: nil, hedges: [.noYear])),
                       ["14 Jan 2027 · 19:30"])
        XCTAssertEqual(walking(event(hedges: [.timeUnclear])), ["Sat 31 Oct · 10:00?", "31 Oct · 10:00?"])
        XCTAssertEqual(walking(event(hedges: [.weekdayMismatch])), ["31 Oct? · 10:00"])
        XCTAssertEqual(walking(event("Open day", day(2027, 1, 14), hedges: [.readerDisagree]), h24: false), ["14 Jan 2027? · 10:00am"])
        XCTAssertEqual(walking(event("Applications close", day(2026, 11, 6), start: 1020, end: nil, kind: .deadline, place: nil)),
                       ["6 Nov · By 17:00", "6 Nov · 17:00"])
        XCTAssertEqual(walking(event("Applications close", day(2027, 1, 14), start: 1020, end: nil, kind: .deadline, place: nil,
                                     hedges: [.timeUnclear]), h24: false),
                       ["14 Jan 2027 · By 5:00pm?", "14 Jan 2027 · 5:00pm?"])
        XCTAssertEqual(walking(event("Applications close", day(2026, 11, 6), start: nil, end: nil, kind: .deadline, place: nil)),
                       ["6 Nov · All day"])
        XCTAssertEqual(walking(event("Hackathon", place: "Shoreditch"), .reminder), ["31 Oct · 09:00"])
        XCTAssertEqual(walking(heavy(hedges: [.timeUnclear]), .reminder), ["14 Jan 2027 · 09:00?"])
        XCTAssertEqual(walking(heavy(hedges: [.timeUnclear]), .reminder, h24: false), ["14 Jan 2027 · 9:00am?"])
        XCTAssertEqual(walking(event("Buy printer ink", nil, start: nil, end: nil, kind: .task, place: nil), .reminder), [])
        for (name, card) in everyCard() {
            for item in card.items {
                XCTAssertFalse(item.walking.contains(item.hero), "\(name): a walking form is shorter than the hero")
                XCTAssertEqual(Set(item.walking).count, item.walking.count, "\(name): no form twice")
                for form in item.walking {
                    XCTAssertLessThan(form.count, item.hero.count, "\(name): \(form)")
                    XCTAssertFalse(form.contains("…"), "\(name): never a cut")
                    if item.hero.contains("?") { XCTAssertTrue(form.contains("?"), "\(name): the hedge mark stays: \(form)") }
                }
            }
        }

        // The design's variants, 24 h then 12 h.
        func hero(_ e: CaptureEvent, _ want: CaptureWant = .calendar, h24: Bool = true) -> String? {
            CaptureCard.confirm(e, want: want, in: ctx(h24)).items.first?.hero
        }
        let startOnly = event("Kite Collective", day(2026, 11, 13), start: 1140, end: nil)
        XCTAssertEqual(hero(startOnly), "Fri 13 Nov · 19:00")
        XCTAssertEqual(hero(startOnly, h24: false), "Fri 13 Nov · 7:00pm")
        XCTAssertEqual(hero(event("Winter craft fair", day(2026, 11, 7), start: nil, end: nil)), "Sat 7 Nov · All day")
        let nextYear = CaptureCard.confirm(event("Robotics society talk", day(2027, 1, 14), start: 1170, end: nil, hedges: [.noYear]),
                                           want: .calendar, in: ctx())
        XCTAssertEqual(nextYear.items.first?.hero, "Thu 14 Jan 2027 · 19:30")
        XCTAssertEqual(nextYear.notice, "Year not on the photo")
        let midnight = event("Late show", day(2026, 10, 31), start: 1320, end: 1440)
        XCTAssertEqual(hero(midnight), "Sat 31 Oct · 22:00–00:00")
        XCTAssertEqual(hero(midnight, h24: false), "Sat 31 Oct · 10:00pm–12:00am")
        // M15: "Add deadline?"; a timed deadline is "By 17:00", a dated one all day.
        let deadline = CaptureCard.confirm(event("Applications close", day(2026, 11, 6), start: 1020, end: nil, kind: .deadline,
                                                 place: nil), want: .calendar, in: ctx())
        XCTAssertEqual(deadline.label, "Add deadline?")
        XCTAssertEqual(deadline.items.first?.hero, "Fri 6 Nov · By 17:00")
        XCTAssertEqual(hero(event("Applications close", day(2026, 11, 6), start: 1020, end: nil, kind: .deadline), h24: false),
                       "Fri 6 Nov · By 5:00pm")
        XCTAssertEqual(hero(event("Applications close", day(2026, 11, 6), start: nil, end: nil, kind: .deadline)), "Fri 6 Nov · All day")
        // M15: "Remind you?"; the time is when it is due (1 h before a timed event, 09:00 on a date), the event below it.
        let remind = CaptureCard.confirm(event("Hackathon", place: "Shoreditch"), want: .reminder, in: ctx())
        XCTAssertEqual(remind.label, "Remind you?")
        XCTAssertEqual(remind.items.first?.hero, "Sat 31 Oct · 09:00")
        XCTAssertEqual(remind.items.first?.detail, "Event 10:00 · Shoreditch")
        let remind12 = CaptureCard.confirm(event("Hackathon", place: "Shoreditch"), want: .reminder, in: ctx(false))
        XCTAssertEqual(remind12.items.first?.hero, "Sat 31 Oct · 9:00am")
        XCTAssertEqual(remind12.items.first?.detail, "Event 10:00am · Shoreditch")
        XCTAssertEqual(hero(event("Applications close", day(2026, 11, 6), start: nil, end: nil, kind: .deadline, place: nil), .reminder),
                       "Fri 6 Nov · 09:00")
        XCTAssertEqual(CaptureCard.confirm(event("Applications close", day(2026, 11, 6), start: 1020, end: nil, kind: .deadline,
                                                 place: nil), want: .reminder, in: ctx()).items.first?.detail, "Due 17:00")
        let undated = CaptureCard.confirm(event("Buy printer ink", nil, start: nil, end: nil, kind: .task, place: nil),
                                          want: .reminder, in: ctx())
        XCTAssertEqual(undated.items.first?.hero, "No date")
        XCTAssertNil(undated.items.first?.time)
        XCTAssertEqual(undated.notice, "Reminder without a date")

        // M15: the pick card's label, its rows (lead date, title, start), the hint and "+N more on your phone".
        let pick = CaptureCard.choose(three(), more: 0, want: .calendar, in: ctx())
        XCTAssertEqual(pick.label, "Add which? · 3 found")
        XCTAssertEqual(pick.items.map(\.date), ["Sat 31 Oct", "Sun 1 Nov", "Mon 2 Nov"])
        XCTAssertEqual(pick.items.map(\.start), ["10:00", "14:00", "18:30"])
        XCTAssertEqual(pick.items.map(\.title), ["Hackathon", "Demo day", "Social"])
        XCTAssertEqual(pick.pickHint, "Pinch 1 or 2 · say 3 or “all”")
        XCTAssertNil(pick.moreRow)
        XCTAssertEqual(CaptureCard.choose(three(), more: 0, want: .calendar, in: ctx(false)).items.map(\.start),
                       ["10:00am", "2:00pm", "6:30pm"])
        let seven = CaptureCard.choose(three(), more: 4, want: .calendar, in: ctx())
        XCTAssertEqual(seven.label, "Add which? · 7 found")
        XCTAssertEqual(seven.moreRow, "+4 more on your phone")
        let two = CaptureCard.choose(Array(three().prefix(2)), more: 0, want: .calendar, in: ctx())
        XCTAssertEqual(two.label, "Add which? · 2 found")
        XCTAssertEqual(two.pickHint, "Pinch 1 or 2 · say “both”")

        // M15: Added / Reminder set / Adds when you unlock carry the Saved card's checkmarkCircle glyph, never a literal
        // check mark; Removed carries none.
        let added = CaptureCard.added([event()], want: .calendar, in: ctx())
        XCTAssertEqual(added.label, "Added to calendar")
        XCTAssertEqual(added.labelGlyph, .checkmarkCircle)
        XCTAssertEqual(added.labelGlyph, MemoryCardHeader.saved.glyph, "the Saved card's glyph")
        XCTAssertEqual(CaptureCard.added([event()], want: .reminder, in: ctx()).label, "Reminder set")
        XCTAssertEqual(CaptureCard.added(three(), want: .calendar, in: ctx()).label, "Added 3 events")
        XCTAssertEqual(CaptureCard.added(three(), want: .reminder, in: ctx()).label, "3 reminders set")
        let deferred = CaptureCard.deferred([event()], want: .calendar, in: ctx())
        XCTAssertEqual(deferred.label, "Adds when you unlock")
        XCTAssertEqual(deferred.labelGlyph, .checkmarkCircle)
        let removed = CaptureCard.removed([event()], want: .calendar, in: ctx())
        XCTAssertEqual(removed.label, "Removed")
        XCTAssertNil(removed.labelGlyph)
        XCTAssertEqual(removed.items.first?.hero, "Sat 31 Oct · 10:00–18:00")
        // The lens draws the glyph on the label row (Still and Moving).
        for mode in LV2Mode.allCases {
            for card in [added, deferred, CaptureCard.added([event()], want: .reminder, in: ctx())] {
                let label = lines(compose(card, lensContext(mode)), "label").first
                XCTAssertEqual(label?.main.text, card.label, "\(card.label)/\(mode)")
                XCTAssertEqual(label?.glyph, .checkmarkCircle, "\(card.label)/\(mode)")
            }
            XCTAssertNil(lines(compose(removed, lensContext(mode)), "label").first?.glyph)
        }

        // The reading card: "Reading the date", "Still reading" from 8 s, and when it was asked.
        let reading = CaptureCard.reading(want: .calendar, since: now, in: ctx())
        XCTAssertEqual(reading.label, "Reading the date")
        XCTAssertEqual(reading.since, "since 14:02")
        XCTAssertEqual(CaptureCard.reading(want: .calendar, since: now, slow: true, in: ctx(false)).label, "Still reading")
        XCTAssertEqual(CaptureCard.reading(want: .calendar, since: now, in: ctx(false)).since, "since 2:02pm")

        // Each notice (M15: the honesty row); a missing end is never one. Hedged fields carry "?" in their own place, and
        // a date in doubt drops its weekday.
        let notices: [CaptureHedge: String] = [
            .weekdayMismatch: "Day and date disagree", .readerDisagree: "Date read two ways · check",
            .dateUnclear: "Date not clear · check", .timeUnclear: "Time not clear · check", .relative: "Photo said “tomorrow”",
            .weekdayOnly: "Only the day was on it", .noYear: "Year not on the photo", .titleUnclear: "Title read two ways · check",
            .placeUnclear: "Place read two ways · check",
        ]
        for hedge in CaptureHedge.allCases {
            let card = CaptureCard.confirm(event(hedges: [hedge], relative: "tomorrow"), want: .calendar, in: ctx())
            XCTAssertEqual(card.notice, notices[hedge], hedge.rawValue)
        }
        XCTAssertNil(notices[.endMissing])
        XCTAssertEqual(CaptureCard.confirm(event(hedges: [.relative], relative: "this weekend"), want: .calendar, in: ctx()).notice,
                       "Photo said “this weekend”")
        XCTAssertEqual(CaptureCard.confirm(event(hedges: [.noYear, .weekdayMismatch]), want: .calendar, in: ctx()).notice,
                       "Day and date disagree", "only the highest-priority notice shows")
        XCTAssertEqual(hero(event("Open day", day(2026, 11, 1), hedges: [.weekdayMismatch])), "1 Nov? · 10:00–18:00")
        XCTAssertEqual(hero(event(hedges: [.dateUnclear])), "31 Oct? · 10:00–18:00")
        XCTAssertEqual(hero(event("Open day", day(2027, 1, 14), hedges: [.readerDisagree])), "14 Jan 2027? · 10:00–18:00")
        XCTAssertEqual(hero(event(start: 600, end: nil, hedges: [.timeUnclear])), "Sat 31 Oct · 10:00?")
        XCTAssertEqual(hero(event(start: 600, end: nil, hedges: [.timeUnclear]), .reminder), "Sat 31 Oct · 09:00?")
        XCTAssertEqual(CaptureCard.choose(three(), more: 0, want: .calendar, in: ctx()).items.first?.start, "10:00")
        XCTAssertEqual(CaptureCard.choose([event(hedges: [.timeUnclear]), event("Demo day", day(2026, 11, 1))], more: 0,
                                          want: .calendar, in: ctx()).items.first?.start, "10:00?")

        // Never a literal check mark anywhere on a capture card.
        for (name, card) in everyCard() {
            XCTAssertFalse(card.visibleStrings.contains { $0.contains("\u{2713}") || $0.contains("\u{2714}") }, name)
        }
    }

    /// M15: when more than one calendar (or reminders list) is writable, the Add and Added cards say where it goes; with
    /// one, nothing.
    func testTargetCalendarRow() {
        let many = CaptureTarget(name: "Home", writable: 3)
        let one = CaptureTarget(name: "Home", writable: 1)
        XCTAssertEqual(CaptureCard.confirm(event(), want: .calendar, in: ctx(), target: many).target, "Calendar · Home")
        XCTAssertEqual(CaptureCard.added([event()], want: .calendar, in: ctx(), target: many).target, "Calendar · Home")
        XCTAssertEqual(CaptureCard.deferred([event()], want: .calendar, in: ctx(), target: many).target, "Calendar · Home")
        XCTAssertEqual(CaptureCard.confirm(event(), want: .reminder, in: ctx(), target: CaptureTarget(name: "Personal", writable: 2)).target,
                       "Reminders · Personal")
        XCTAssertNil(CaptureCard.confirm(event(), want: .calendar, in: ctx(), target: one).target)
        XCTAssertNil(CaptureCard.added([event()], want: .calendar, in: ctx(), target: one).target)
        XCTAssertNil(CaptureCard.confirm(event(), want: .calendar, in: ctx()).target)
        // The calendar's title, cut at a word at 18 characters.
        XCTAssertEqual(CaptureCard.confirm(event(), want: .calendar, in: ctx(),
                                           target: CaptureTarget(name: "Family and friends shared", writable: 2)).target,
                       "Calendar · Family and friends")
        // It is on the lens as a meta row (Still), with the place; with one calendar the card has neither the row nor a gap.
        let shown = compose(CaptureCard.confirm(event(), want: .calendar, in: ctx(), target: many), lensContext(.still))
        let details = lines(shown, "details")
        XCTAssertEqual(details.map(\.main.text), ["Shoreditch Town Hall", "Calendar · Home"])
        XCTAssertTrue(details.allSatisfy { $0.main.style == .meta })
        let added = compose(CaptureCard.added([event()], want: .calendar, in: ctx(), target: many), lensContext(.still))
        XCTAssertEqual(lines(added, "details").map(\.main.text), ["Calendar · Home"], "the Added card: where it went")
        let single = compose(CaptureCard.confirm(event(), want: .calendar, in: ctx(), target: one), lensContext(.still))
        XCTAssertEqual(lines(single, "details").map(\.main.text), ["Shoreditch Town Hall"])
        XCTAssertNil(compose(CaptureCard.added([event()], want: .calendar, in: ctx(), target: one), lensContext(.still))
            .main.first { $0.tag == "details" })
    }

    // MARK: Fit (W2-RAIL: composed for the tallest rail)

    func testEveryCaptureCardFitsBothModes() {
        for (name, card) in everyCard() {
            for mode in LV2Mode.allCases {
                var c = lensContext(mode)
                c.mode = mode
                // With what rides on a card in the app, under each rail it can have, at both lens positions: an overflow
                // would send the v1 form instead (LensController.composeV2).
                for extra in Extra.allCases {
                    for rail in rails(card, extra) {
                        for lift in [0.0, 48] {
                            let label = "\(name)/\(mode)/\(extra)/\(rail.word)·\(rail.primary)/\(lift)"
                            let f = compose(card, c, rail: rail, lift: lift, extra: extra)
                            assertFits(f, label)
                            assertKeepsTheCard(f, card, extra: extra, label)
                        }
                    }
                }
                // The comfort numbers (Jarvis balance, AGENTS.md 2 Oct: breathing room, no cramming), as the calendar's
                // samples: Still fill and characters, walking characters.
                let f = compose(card, c)
                let r = LV2Check.run(f)
                if mode == .still {
                    XCTAssertLessThanOrEqual(r.fill, LV2Budget.comfortFill + 0.001, "\(name)/still comfort")
                    XCTAssertLessThanOrEqual(r.chars, LV2Budget.comfortChars, "\(name)/still comfort")
                } else {
                    XCTAssertLessThanOrEqual(r.chars, LV2Budget.movingComfortChars, "\(name)/moving comfort")
                }
            }
        }
    }

    func testHeroNeverDroppedOrCut() {
        // The heaviest cards with the least room (walking, the stacked rail, Middle, a note): the hero stays whole and
        // never-cut, the notice stays, the title keeps one line and, walking, the label stays (the plan's list: label,
        // hero, a one-line title and the notice); the place and the target are what goes.
        for h24 in [true, false] {
            for hedge in CaptureHedge.allCases where hedge.isNotice {
                let card = CaptureCard.confirm(heavy(hedges: [hedge], relative: "this weekend"), want: .calendar, in: ctx(h24),
                                               target: manyCalendars)
                for mode in LV2Mode.allCases {
                    for extra in Extra.allCases {
                        let name = "\(hedge.rawValue)/\(h24)/\(mode)/\(extra)"
                        let f = compose(card, lensContext(mode), rail: card.rail(.micOff), lift: 48, extra: extra)
                        assertFits(f, name)
                        assertKeepsTheCard(f, card, extra: extra, name)
                        let item = card.items[0]
                        let hero = lines(f, "hero")
                        // The hero row: once, whole, never cut or dropped (walking: the whole hero or a shorter whole form).
                        let forms = [item.hero] + (mode == .moving ? item.walking : [])
                        XCTAssertEqual(hero.filter { forms.contains($0.main.text) }.count, 1, name)
                        XCTAssertTrue(hero.contains { forms.contains($0.main.text) && $0.neverCut && $0.drop == .never }, name)
                        let notice = (mode == .moving ? hero : lines(f, "notice")).first { $0.main.text == card.notice }
                        XCTAssertEqual(notice?.drop, .never, name)
                        if mode == .moving {
                            XCTAssertNil(f.main.first { $0.tag == "details" }, "\(name): walking leaves the place to the phone")
                            XCTAssertNil(f.main.first { $0.tag == "notice" }, "\(name): walking, the notice rides with the hero")
                            // The label above, then the title, the hero on one line and the notice that qualifies it: the
                            // hero nearest the rail but for its notice.
                            XCTAssertEqual(f.main.map(\.tag).filter { $0 != "rec" && $0 != "note" }, ["label", "hero"], name)
                            XCTAssertEqual(lines(f, "label").first?.main.text, card.label, name)
                            XCTAssertEqual(hero.count, 3, name)
                            XCTAssertTrue(forms.contains(hero.dropFirst().first?.main.text ?? ""), name)
                            XCTAssertEqual(hero.dropFirst().first?.maxLines, 1, name)
                            XCTAssertEqual(hero.last?.main.text, card.notice, name)
                        }
                    }
                }
            }
        }
        // The skeptic's cases (c5c6, should-fix 1), exactly: walking at both lens positions, the board's note under the
        // stacked Mic off rail. The poster with no year printed keeps "Add to calendar?" and its hero gives way to the start
        // ("Sat 31 Oct · 10:00"; the end stays on the Still card and in the calendar), a heading where the frame has room
        // (Low), else body. The reminder of a timed event in another year keeps "Remind you?" (its hero is when it is due,
        // 09:00, not the event's 10:00), the date without its weekday. The 12 h deadline in another year keeps "Add
        // deadline?", its time without "By".
        let poster = CaptureCard.confirm(event(hedges: [.noYear]), want: .calendar, in: ctx())
        let personal = CaptureTarget(name: "Personal", writable: 2)
        let reminder = CaptureCard.confirm(heavy(hedges: [.timeUnclear]), want: .reminder, in: ctx(), target: personal)
        let reminder12 = CaptureCard.confirm(heavy(hedges: [.timeUnclear]), want: .reminder, in: ctx(false), target: personal)
        let deadline12 = CaptureCard.confirm(event("Applications close", day(2027, 1, 14), start: 1020, end: nil, kind: .deadline,
                                                   place: nil, hedges: [.noYear, .timeUnclear]), want: .calendar, in: ctx(false))
        for lift in [0.0, 48] {
            func walk(_ card: CaptureCard) -> LV2Frame {
                compose(card, lensContext(.moving), rail: card.rail(.micOff), lift: lift, extra: .summary)
            }
            let p = walk(poster)
            XCTAssertEqual(lines(p, "label").first?.main.text, "Add to calendar?", "\(lift)")
            XCTAssertEqual(lines(p, "hero").map(\.main.text), ["Northbridge Hackathon", "Sat 31 Oct · 10:00", "Year not on the photo"],
                           "\(lift)")
            XCTAssertEqual(lines(p, "hero").dropFirst().first?.main.style, lift == 0 ? .heading : .body, "\(lift)")
            let r = walk(reminder)
            XCTAssertEqual(lines(r, "label").first?.main.text, "Remind you?", "\(lift)")
            XCTAssertEqual(Array(lines(r, "hero").map(\.main.text).suffix(2)), ["14 Jan 2027 · 09:00?", "Time not clear · check"],
                           "\(lift)")
            XCTAssertEqual(lines(walk(reminder12), "label").first?.main.text, "Remind you?", "\(lift)")
            XCTAssertEqual(Array(lines(walk(reminder12), "hero").map(\.main.text).suffix(2)),
                           ["14 Jan 2027 · 9:00am?", "Time not clear · check"], "\(lift)")
            let d = walk(deadline12)
            XCTAssertEqual(lines(d, "label").first?.main.text, "Add deadline?", "\(lift)")
            XCTAssertEqual(lines(d, "hero").map(\.main.text), ["Applications close", "14 Jan 2027 · 5:00pm?", "Time not clear · check"],
                           "\(lift)")
        }
        // Still keeps the poster's whole hero.
        XCTAssertEqual(lines(compose(poster, lensContext(.still)), "hero").first?.main.text, "Sat 31 Oct · 10:00–18:00")
        // Still with room: the hero first, then the title; walking without a notice keeps the label above them.
        let still = compose(CaptureCard.confirm(event(), want: .calendar, in: ctx()), lensContext(.still))
        XCTAssertEqual(lines(still, "hero").map(\.main.text), ["Sat 31 Oct · 10:00–18:00", "Northbridge Hackathon"])
        XCTAssertEqual(still.main.map(\.tag).prefix(2), ["label", "hero"])
        let walking = compose(CaptureCard.confirm(event(), want: .calendar, in: ctx()), lensContext(.moving), rail: nil, lift: 48,
                              extra: .summary)
        XCTAssertEqual(lines(walking, "label").first?.main.text, "Add to calendar?")
        XCTAssertEqual(lines(walking, "hero").map(\.main.text), ["Northbridge Hackathon", "Sat 31 Oct · 10:00–18:00"])
        // A heading when the hero fits one heading line; at the conservative widths a range steps down to body.
        let startOnly = compose(CaptureCard.confirm(event("Kite Collective", day(2026, 11, 13), start: 1140, end: nil),
                                                    want: .calendar, in: ctx()), lensContext(.still))
        XCTAssertEqual(lines(startOnly, "hero").first?.main.style, .heading)
        XCTAssertEqual(lines(still, "hero").first?.main.style, .body)
        // With a heading hero the notice takes body size in Still (M15); beside a body hero it stays meta (two body texts
        // at most); walking it is meta, the row right under the hero in its group.
        let headingNotice = compose(CaptureCard.confirm(event("Kite Collective", day(2026, 11, 13), start: 1140, end: nil,
                                                              hedges: [.weekdayOnly]), want: .calendar, in: ctx()),
                                    lensContext(.still))
        XCTAssertEqual(lines(headingNotice, "notice").first?.main.style, .body)
        XCTAssertEqual(lines(headingNotice, "notice").first?.glyph, .info)
        let bodyNotice = compose(CaptureCard.confirm(event(hedges: [.weekdayOnly]), want: .calendar, in: ctx()), lensContext(.still))
        XCTAssertEqual(lines(bodyNotice, "notice").first?.main.style, .meta)
        let walkingNotice = compose(CaptureCard.confirm(event("Kite Collective", day(2026, 11, 13), start: 1140, end: nil,
                                                              hedges: [.weekdayOnly]), want: .calendar, in: ctx()),
                                    lensContext(.moving))
        XCTAssertEqual(lines(walkingNotice, "hero").last?.main.text, "Only the day was on it")
        XCTAssertEqual(lines(walkingNotice, "hero").last?.main.style, .meta)
        XCTAssertEqual(lines(walkingNotice, "hero").last?.glyph, .info)
        XCTAssertNil(walkingNotice.main.first { $0.tag == "notice" })
        // The pick card: two rows always, the third and "+N more" while there is room.
        let pick = CaptureCard.choose(three(long: true), more: 4, want: .calendar, in: ctx())
        let pickStill = compose(pick, lensContext(.still))
        XCTAssertEqual(lines(pickStill, "rows").map(\.lead?.text), ["Sat 31 Oct", "Sun 1 Nov", "Mon 2 Nov", nil])
        XCTAssertEqual(lines(pickStill, "rows").last?.main.text, "+4 more on your phone")
        XCTAssertEqual(lines(pickStill, "hint").first?.main.text, "Pinch 1 or 2 · say 3 or “all”")
        let pickWalking = compose(pick, lensContext(.moving), rail: pick.rail(.micOff), lift: 48, extra: .summary)
        XCTAssertEqual(lines(pickWalking, "rows").map(\.mark), ["1", "2"], "walking: the third row goes (say 3)")
    }

    /// The lens-glasses#1 lesson (fix-ios-b f727fab, main's d622bff): the rows are chosen once with the tallest rail and one
    /// note row counted the same whichever note the voice state puts on the card, so Listening · Add · Cancel, Mic off ·
    /// Add · Cancel and Speaking · Stop (and every other state's rail and note) give the same main rows: no flicker and no
    /// re-lay-out when the mic closes or Aster speaks over the card.
    func testRecomposeIsStableAcrossRails() {
        var cards = everyCard().filter { $0.name.hasSuffix("24h") }
        for s in LensV2Samples.all() where s.name.contains("capture") {
            guard case .capture(let card)? = s.frame.content else { XCTFail(s.name); continue }
            cards.append((s.name, card))
        }
        for (name, card) in cards {
            for board in [[LensV2Samples.task(1, "Pret prices")], []] {
                for mode in LV2Mode.allCases {
                    for lift in [0.0, 48] {
                        var c = lensContext(mode)
                        c.tasks = board
                        var first: (state: String, rows: [LV2Group])?
                        for state in cardStates(card, board: board) {
                            var f = frame(card, rail: state.rail, lift: lift)
                            f.note = state.note
                            let label = "\(name)/\(board.isEmpty ? "no task" : "a task")/\(mode)/lift \(Int(lift))/\(state.name)"
                            guard let v2 = LensV2Composer.compose(f, c) else {
                                XCTFail("\(label): no v2 frame")
                                continue
                            }
                            assertFits(v2, label)
                            let rows = v2.main.filter { $0.tag != "note" && $0.tag != "caption" }
                            if let first {
                                XCTAssertEqual(rows, first.rows, "\(label) vs \(first.state)")
                            } else {
                                first = (state.name, rows)
                            }
                        }
                    }
                }
            }
        }
        // The three rails the build plan names, side by side; and nothing ticks (30 s later, the same frame), with or
        // without the strip.
        let card = CaptureCard.confirm(heavy(hedges: [.noYear]), want: .calendar, in: ctx(), target: manyCalendars)
        for mode in LV2Mode.allCases {
            let listening = compose(card, lensContext(mode), rail: card.rail(.listening))
            let micOff = compose(card, lensContext(mode), rail: card.rail(.micOff))
            let speaking = compose(card, lensContext(mode), rail: LensFrames.speakingRail)
            XCTAssertEqual(listening.main, micOff.main, "\(mode)")
            XCTAssertEqual(listening.main, speaking.main, "\(mode)")
            XCTAssertTrue(micOff.rail.stacked)
            var later = lensContext(mode)
            later.now += 30
            XCTAssertEqual(compose(card, later), compose(card, lensContext(mode)))
            XCTAssertEqual(compose(card, lensContext(mode, weather: false)).main, listening.main)
        }
        // The card is the event: the strip skips the next calendar event.
        XCTAssertFalse(compose(card, lensContext(.still)).strip.contains { $0.glyph == .calendar })
    }

    // MARK: Rails, lifetimes, keep-alive

    func testRailsPerStage() {
        let reading = CaptureCard.reading(want: .calendar, since: now, in: ctx())
        let confirm = CaptureCard.confirm(event(), want: .calendar, in: ctx())
        let choose = CaptureCard.choose(three(), more: 0, want: .calendar, in: ctx())
        let added = CaptureCard.added([event()], want: .calendar, in: ctx())
        let removed = CaptureCard.removed([event()], want: .calendar, in: ctx())
        let deferred = CaptureCard.deferred([event()], want: .calendar, in: ctx())
        XCTAssertEqual(reading.rail(.listening), LensRail(.listening, primary: .hide, secondary: .cancel))
        XCTAssertEqual(confirm.rail(.listening), LensRail(.listening, primary: .add, secondary: .cancel))
        XCTAssertEqual(choose.rail(.listening), LensRail(.listening, primary: .choiceA, secondary: .choiceB))
        XCTAssertEqual(added.rail(.listening), LensRail(.listening, primary: .done, secondary: .undo))
        XCTAssertEqual(removed.rail(.listening), LensRail(.listening, primary: .done))
        XCTAssertEqual(deferred.rail(.listening), LensRail(.listening, primary: .done))
        for card in [reading, confirm, choose, added, removed, deferred] {
            for word in [StateWord.listening, .micOff, .working] {
                XCTAssertEqual(LensFrames.restingRail(for: .capture(card), hasSources: true, word: word), card.rail(word),
                               "\(card.stage)/\(word)")
            }
            XCTAssertEqual(LensFrames.restingRail(for: .capture(card), hasSources: false), card.rail(.listening))
        }
        // Add: the label on the lens, no icon (only Done and Got it carry ✓, DiscretionTests.testIcons); the picks show
        // their numbers.
        XCTAssertEqual(LensAction.add.label, "Add")
        XCTAssertEqual(LensAction.add.rawValue, "add")
        XCTAssertNil(LensAction.add.glyph)
        XCTAssertLessThanOrEqual(LensAction.add.label.count, LensBudget.button)
        let pickFrame = frame(choose)
        XCTAssertEqual(LensChoices.label(.choiceA, in: pickFrame), "1")
        XCTAssertEqual(LensChoices.label(.choiceB, in: pickFrame), "2")
        // Nothing but a capture card's Add stage puts Add on a rail.
        for s in LensV2Samples.all() {
            guard let content = s.frame.content else { continue }
            let rail = LensFrames.restingRail(for: content, hasSources: true)
            if case .capture(let card) = content, card.stage == .confirm { continue }
            XCTAssertNotEqual(rail.primary, .add, s.name)
            XCTAssertNotEqual(rail.secondary, .add, s.name)
        }
        XCTAssertEqual(CaptureCard.idPrefix, "e_")
    }

    private func slot(_ card: CaptureCard, sentAt: Double = 100) -> LensCardSlot {
        LensCardSlot(card: frame(card), sentAt: sentAt, pinned: false, position: 0, total: 1, fixedDeadline: nil, restingRail: nil)
    }

    func testDeadlinesPerStage() {
        let reading = slot(CaptureCard.reading(want: .calendar, since: now, in: ctx()))
        let confirm = slot(CaptureCard.confirm(event(), want: .calendar, in: ctx()))
        let choose = slot(CaptureCard.choose(three(), more: 0, want: .calendar, in: ctx()))
        let added = slot(CaptureCard.added([event()], want: .calendar, in: ctx()))
        let removed = slot(CaptureCard.removed([event()], want: .calendar, in: ctx()))
        let deferred = slot(CaptureCard.deferred([event()], want: .calendar, in: ctx()))
        for untilTopicChange in [false, true] {
            for words in [3, 40] {
                for ended in [nil, 101.0] {
                    for scale in CardTimeScale.allCases {
                        func deadline(_ s: LensCardSlot, undo: UndoWindow = .s8) -> Double? {
                            LensFrameDeriver.cardDeadline(slot: s, speechEndedAt: ended, words: words, scale: scale, undo: undo,
                                                          untilTopicChange: untilTopicChange)
                        }
                        let name = "\(untilTopicChange)/\(words)/\(String(describing: ended))/\(scale)"
                        XCTAssertNil(deadline(reading), "reading: the run ends it (\(name))")
                        XCTAssertEqual(deadline(confirm), 118, name)
                        XCTAssertEqual(deadline(choose), 118, name)
                        XCTAssertEqual(deadline(added), 108, name)
                        XCTAssertEqual(deadline(added, undo: .s15), 115, name)
                        XCTAssertEqual(deadline(added, undo: .s30), 130, name)
                        XCTAssertEqual(deadline(removed), 106, name)
                        XCTAssertEqual(deadline(deferred), 106, name)
                    }
                }
            }
        }
        XCTAssertEqual(CaptureCard.confirm(event(), want: .calendar, in: ctx()).deadline(sentAt: 50, undo: 8), 50 + CaptureTiming.confirmSeconds)
        XCTAssertEqual(CaptureCard.removed([event()], want: .calendar, in: ctx()).deadline(sentAt: 50, undo: 8),
                       50 + CaptureTiming.removedSeconds)
        XCTAssertGreaterThan(LensFrameDeriver.wordCount(.capture(CaptureCard.confirm(event(), want: .calendar, in: ctx()))), 3)
    }

    /// Critique B3: the Add and pick cards end before the display dims (the content cards' 19 s cap after the send), then
    /// the item waits on the phone.
    func testConfirmLifeEndsBeforeDim() {
        XCTAssertEqual(CaptureTiming.confirmSeconds, 18)
        XCTAssertLessThan(CaptureTiming.confirmSeconds, LensTiming.ttlMaxAfterSend)
        XCTAssertLessThan(CaptureTiming.confirmSeconds, LensTiming.dimAfter)
        let confirm = slot(CaptureCard.confirm(event(), want: .calendar, in: ctx()))
        let d = LensFrameDeriver.cardDeadline(slot: confirm, speechEndedAt: 100, words: 40, scale: .longer, untilTopicChange: true)
        XCTAssertLessThan(d ?? .infinity, confirm.sentAt + LensTiming.ttlMaxAfterSend)
    }

    /// Critique B3: a Pause or a standby keeps Add · Cancel (and every capture rail) under Mic off; Talk never takes the
    /// focus from Add. Aster speaking still puts Stop first (T4).
    func testPauseKeepsAddRail() {
        let cards = [CaptureCard.confirm(event(), want: .calendar, in: ctx()), CaptureCard.choose(three(), more: 0, want: .calendar, in: ctx()),
                     CaptureCard.added([event()], want: .calendar, in: ctx()), CaptureCard.reading(want: .calendar, since: now, in: ctx()),
                     CaptureCard.removed([event()], want: .calendar, in: ctx())]
        for card in cards {
            for voice in [VoiceState.paused(.userPinch), .standby] {
                var s = LensStateSnapshot()
                s.availability = .available
                s.voice.voice = voice
                s.card = LensCardSlot(card: frame(card), sentAt: 0, pinned: false)
                let f = LensFrameDeriver.frame(for: s)
                XCTAssertEqual(f?.rail, card.rail(.micOff), "\(card.stage)/\(voice)")
                XCTAssertEqual(f?.rail?.word, .micOff, "T2: the word is the truth")
            }
            var s = LensStateSnapshot()
            s.availability = .available
            s.voice.voice = .speaking
            s.card = LensCardSlot(card: frame(card), sentAt: 0, pinned: false)
            XCTAssertEqual(LensFrameDeriver.frame(for: s)?.rail, LensFrames.speakingRail, "\(card.stage): T4")
        }
        // The control: an answer card under Mic off gets Talk · Done.
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = .paused(.userPinch)
        let answer = LensContent.answer(hero: "22:00", lines: ["Lidl"], provenance: nil)
        s.card = LensCardSlot(card: LensFrames.card(id: "a_1", answer, rail: LensRail(.listening, primary: .done)), sentAt: 0, pinned: false)
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.rail, LensRail(.micOff, primary: .talk, secondary: .done))
    }

    /// Critique B3: every send most likely puts the focus back on Add, so a card that asks is never repainted to keep the
    /// display awake (it ends at 18 s instead); a card that only confirms is repainted like any content card in its life.
    func testKeepAliveSkipsDecisionCards() {
        let asks = [CaptureCard.confirm(event(), want: .calendar, in: ctx()), CaptureCard.choose(three(), more: 0, want: .calendar, in: ctx())]
        for card in asks {
            XCTAssertTrue(card.asks)
            XCTAssertTrue(CaptureCard.asks(.capture(card)))
            for origin in LensOrigin.allCases {
                var s = slot(card)
                s.origin = origin
                XCTAssertFalse(LensSendPolicy.keepAliveCardAllowed(slot: s, lastInputAt: 100, now: 101, cardDeadline: 118),
                               "\(card.stage)/\(origin)")
            }
        }
        for card in [CaptureCard.added([event()], want: .calendar, in: ctx()), CaptureCard.removed([event()], want: .calendar, in: ctx()),
                     CaptureCard.deferred([event()], want: .calendar, in: ctx())] {
            XCTAssertFalse(card.asks)
            var s = slot(card)
            s.origin = .provider
            XCTAssertTrue(LensSendPolicy.keepAliveCardAllowed(slot: s, lastInputAt: 100, now: 101, cardDeadline: 106), "\(card.stage)")
        }
        let reading = CaptureCard.reading(want: .calendar, since: now, in: ctx())
        XCTAssertFalse(reading.asks)
        XCTAssertFalse(CaptureCard.asks(.answer(hero: "x", lines: [], provenance: nil)))
        XCTAssertFalse(CaptureCard.asks(nil))
        // The control: an answer card within its deadline keeps the display awake.
        let answer = LensCardSlot(card: LensFrames.card(id: "a_1", .answer(hero: "22:00", lines: [], provenance: nil),
                                                        rail: LensRail(.listening, primary: .done)), sentAt: 100, pinned: false)
        XCTAssertTrue(LensSendPolicy.keepAliveCardAllowed(slot: answer, lastInputAt: 100, now: 101, cardDeadline: 118))
    }

    // MARK: v1 shapes, summaries, memory

    func testLegacyEquivalentAndSummaries() {
        let add = CaptureCard.confirm(event(), want: .calendar, in: ctx())
        XCTAssertEqual(add.legacy, .answer(hero: "Add to calendar?", lines: ["Sat 31 Oct · 10:00–18:00", "Northbridge Hackathon"],
                                           provenance: nil))
        let hedged = CaptureCard.confirm(event(hedges: [.noYear]), want: .calendar, in: ctx())
        XCTAssertEqual(hedged.legacy, .answer(hero: "Add to calendar?", lines: ["Sat 31 Oct · 10:00–18:00", "Northbridge Hackathon"],
                                              provenance: LensProvenance(glyph: .iCircle, text: "Year not on the photo",
                                                                         isMemoryDisclosure: false)))
        XCTAssertEqual(CaptureCard.reading(want: .calendar, since: now, in: ctx()).legacy, .working(text: "Reading the date"))
        XCTAssertEqual(CaptureCard.choose(three(), more: 4, want: .calendar, in: ctx()).legacy,
                       .list(topic: "Add which? · 7 found", page: nil,
                             items: ["1 · Sat 31 Oct 10:00 Hackathon", "2 · Sun 1 Nov 14:00 Demo day", "3 · Mon 2 Nov 18:30 Social"]))
        XCTAssertEqual(CaptureCard.added(three(), want: .calendar, in: ctx()).legacy,
                       .list(topic: "Added 3 events", page: nil,
                             items: ["Sat 31 Oct 10:00 Hackathon", "Sun 1 Nov 14:00 Demo day", "Mon 2 Nov 18:30 Social"]))
        XCTAssertEqual(CaptureCard.added([event()], want: .calendar, in: ctx(), target: manyCalendars).legacy,
                       .answer(hero: "Added to calendar", lines: ["Sat 31 Oct · 10:00–18:00", "Northbridge Hackathon"],
                               provenance: LensProvenance(glyph: .iCircle, text: "Calendar · Home", isMemoryDisclosure: false)))
        // Every card's own legacyEquivalent line: never the capture case itself, and every legacy switch site reads it.
        for (name, card) in everyCard() {
            let content = LensContent.capture(card)
            XCTAssertEqual(content.legacyEquivalent, card.legacy, name)
            XCTAssertNotEqual(content.legacyEquivalent, content, "\(name): legacyEquivalent never maps the capture case to itself")
            if case .capture = content.legacyEquivalent { XCTFail("\(name): a v1 renderer has no capture layout") }
            XCTAssertEqual(content.kindName, "capture", name)
            XCTAssertFalse(content.isPinnedKind, name)
            XCTAssertEqual(content.reshowForm, content, name)
            XCTAssertEqual(CardValidator.visibleCharacters(content), CardValidator.visibleCharacters(card.legacy), name)
            XCTAssertEqual(CardText.lines(of: content), CardText.lines(of: card.legacy), name)
            XCTAssertEqual(HeightEstimator.plateRows(content), HeightEstimator.plateRows(card.legacy), name)
            XCTAssertEqual(LensPlateLayout.rawLines(for: content), LensPlateLayout.rawLines(for: card.legacy), name)
            XCTAssertEqual(LensTextLog.strings(of: content), card.visibleStrings, name)
            XCTAssertGreaterThan(LensFrameDeriver.wordCount(content), 0, name)
        }
        XCTAssertEqual(add.visibleStrings, ["Add to calendar?", "Sat 31 Oct · 10:00–18:00", "Northbridge Hackathon", "Shoreditch Town Hall"])

        // M9: the model hears the stage and the date, never a title or a place; History keeps the title unless it is
        // private (MemorySealer, the model note's own rule).
        XCTAssertEqual(add.modelSummary,
                       "capture card from the phone: \"Add to calendar?\" Sat 31 Oct · 10:00–18:00 (the title is not repeated here)")
        XCTAssertEqual(CaptureCard.choose(three(), more: 0, want: .calendar, in: ctx()).modelSummary,
                       "capture card from the phone: \"Add which? · 3 found\" (the titles are not repeated here)")
        XCTAssertEqual(CaptureCard.reading(want: .calendar, since: now, in: ctx()).modelSummary,
                       "capture card from the phone: \"Reading the date\"")
        XCTAssertEqual(add.historySummary, "Add to calendar? · Sat 31 Oct · 10:00–18:00 · Northbridge Hackathon")
        XCTAssertEqual(CaptureCard.added([event()], want: .calendar, in: ctx()).historySummary,
                       "Added to calendar · Sat 31 Oct · 10:00–18:00 · Northbridge Hackathon")
        XCTAssertEqual(CaptureCard.choose(three(), more: 0, want: .calendar, in: ctx()).historySummary,
                       "Add which? · 3 found · Sat 31 Oct 10:00 Hackathon · Sun 1 Nov 14:00 Demo day · Mon 2 Nov 18:30 Social")
        let dentist = event("Dentist check-up", day(2026, 11, 3), start: 600, end: 630, place: nil)
        XCTAssertTrue(dentist.isPrivate)
        XCTAssertEqual(CaptureCard.confirm(dentist, want: .calendar, in: ctx()).historySummary, "Add to calendar? · Tue 3 Nov · 10:00–10:30")
        let viewing = event("Flat viewing", day(2026, 11, 3), start: 600, end: 630, place: "12 Baker Street")
        XCTAssertTrue(viewing.isPrivate)
        XCTAssertFalse(CaptureCard.added([viewing], want: .calendar, in: ctx()).historySummary.contains("Flat viewing"))
        for (name, card) in everyCard() {
            for item in card.items {
                XCTAssertFalse(card.modelSummary.contains(item.title), "\(name): no title for the model")
                if let detail = item.detail { XCTAssertFalse(card.modelSummary.contains(detail), "\(name): no place for the model") }
            }
            for secret in ["Northbridge", "Shoreditch", "Robotics", "Hackathon", "printer"] {
                XCTAssertFalse(card.modelSummary.contains(secret), "\(name): \(secret)")
            }
        }
    }

    /// Never Recent or the resting Last answer (pinned: the default `return nil`), nor Kept.
    func testNeverRemembered() {
        for (name, card) in everyCard() {
            let content = LensContent.capture(card)
            XCTAssertNil(LensV2Composer.recentText(content), name)
            XCTAssertNil(LensV2Composer.heroValue(content), name)
            for origin in LensOrigin.allCases {
                XCTAssertNil(LensMemoryGate.recentText(content, origin: origin), "\(name)/\(origin)")
                XCTAssertNil(LensMemoryGate.keptText(content, origin: origin), "\(name)/\(origin)")
            }
            var book = LV2RecentBook()
            XCTAssertFalse(book.note(content, origin: .provider, at: Date(timeIntervalSince1970: wall0)), name)
            XCTAssertTrue(book.entries.isEmpty, name)
        }
    }

    /// The card is never Kept or Last card ("show that again"): LensController's demotion and its Last card test read
    /// `LensMemoryGate.mayKeep` with the origin's rule, so a new topic clears it (reason new_topic) and C8 parks the item.
    func testNeverKeptOrLastCard() {
        for (name, card) in everyCard() {
            XCTAssertFalse(LensMemoryGate.mayKeep(.capture(card)), name)
        }
        for content in [LensContent.answer(hero: "22:00", lines: ["Lidl"], provenance: nil),
                        .leave(LensV2Samples.leaveAsked()), .agenda(LensV2Samples.calendarDay()),
                        .choices(prompt: "Which?", options: ["8:10", "8:40"], page: 0)] {
            XCTAssertTrue(LensMemoryGate.mayKeep(content), content.kindName)
        }
        XCTAssertTrue(LensMemoryGate.mayKeep(nil))
    }

    /// The pinch rule C6 adds to LensController's one DecisionPinchGuard, pinned here (like HandsLensCopy.decisionPinchRule):
    /// Add and the picks on `e_` frames, 0.8 s after each transmit; nothing else.
    func testPinchRule() {
        XCTAssertEqual(CaptureCard.pinchRule, DecisionPinchGuard.Rule(actions: [.add, .choiceA, .choiceB], framePrefix: "e_",
                                                                      armDelay: CaptureTiming.armDelay))
        XCTAssertEqual(CaptureTiming.armDelay, 0.8)
        let id = CaptureCard.idPrefix + "1a2b3c4d"
        for action in LensAction.allCases {
            XCTAssertEqual(CaptureCard.pinchRule.covers(action, frameId: id), [.add, .choiceA, .choiceB].contains(action), "\(action)")
        }
        for other in ["c_1a2b3c4d", "a_1a2b3c4d", HandsLensCopy.decisionFramePrefix + "1a2b3c4d", "state:listening"] {
            XCTAssertFalse(CaptureCard.pinchRule.covers(.add, frameId: other), other)
            XCTAssertFalse(CaptureCard.pinchRule.covers(.choiceA, frameId: other), other)
        }
        var g = DecisionPinchGuard(rules: [CaptureCard.pinchRule])
        let add = frame(CaptureCard.confirm(event(), want: .calendar, in: ctx()))
        XCTAssertTrue(add.id.hasPrefix(CaptureCard.idPrefix))
        g.noteTransmit(add, at: 100)
        XCTAssertEqual(g.verdict(for: .add, frameId: add.id, now: 100.79), .early(sinceMs: 790))
        XCTAssertEqual(g.verdict(for: .add, frameId: add.id, now: 100.8), .accepted(sinceMs: 800))
        XCTAssertEqual(g.verdict(for: .cancel, frameId: add.id, now: 100.1), .unguarded)
    }

    // MARK: Samples, staleness

    func testCaptureSamplesAndTurnVisual() {
        let samples = LensV2Samples.all().filter { $0.name.contains("capture") }
        XCTAssertEqual(samples.map(\.name), ["30-capture-reading", "31-capture-add", "32-capture-add-hedged", "33-capture-pick",
                                             "34-capture-added"])
        XCTAssertFalse(samples.contains { $0.name.contains("calendar") }, "CalendarLensComposerTests reads those as calendar frames")
        var stages: [CaptureCard.Stage] = []
        for s in samples {
            guard case .capture(let card)? = s.frame.content else { XCTFail(s.name); continue }
            stages.append(card.stage)
            XCTAssertEqual(s.frame.rail, card.rail(.listening), s.name)
            for mode in LV2Mode.allCases {
                guard let f = s.composed(mode: mode), let v2 = f.v2 else { XCTFail("\(s.name) has no v2 form"); continue }
                assertFits(v2, "\(s.name)/\(mode)")
                assertKeepsTheCard(v2, card, extra: .none, "\(s.name)/\(mode)")
            }
        }
        XCTAssertEqual(stages, [.reading, .confirm, .confirm, .choose, .added])
        // A turn whose own tool is capture_event puts its own visual up (LensStaleness keeps the card, no dashboard).
        XCTAssertTrue(LensTurnSubject.of(calls: [(name: "capture_event", arguments: "{}")], phoneCardUp: false).hadVisual)
        XCTAssertFalse(LensTurnSubject.of(calls: [(name: "quick_search", arguments: "{}")], phoneCardUp: false).hadVisual)
    }
}
