// Track cal (s1023 C1, C4): the Lens v2 "calendar" screen: every layout fits both modes at the conservative widths,
// the rows stay within the comfort numbers (Critique M14), the hero is never dropped and sits nearest the rail while
// walking, upcoming rows win over past ones, the frame is stable (nothing ticks, a strip change never re-lays it out, nor
// does the mic closing or reopening: review section 6), the strip skips the next event and the notice is never dropped.
// Sample words only. Nothing here is hardware-verified.

import XCTest

final class CalendarLensComposerTests: XCTestCase {
    private let wall0: Double = 1_790_949_720

    private func ctx(_ mode: LV2Mode, weather: Bool = true) -> LensV2Context {
        var c = LensV2Context()
        c.mode = mode
        c.now = 1000
        c.wallOffset = wall0 - 1000
        c.timeZone = TimeZone(identifier: "UTC")!
        if weather { c.weather = LV2Weather(temperature: "14°", condition: "light rain", outlook: nil) }
        c.events = [LV2Event(title: "Dentist", start: Date(timeIntervalSince1970: wall0 + 1200), end: nil, location: "Harley St")]
        return c
    }

    private func frame(_ a: LensAgenda) -> LensFrame {
        LensFrames.card(id: "a_cal", .agenda(a), rail: LensRail(.listening, primary: .done))
    }

    private func compose(_ a: LensAgenda, _ c: LensV2Context) -> LV2Frame {
        LensV2Composer.compose(frame(a), c)!
    }

    private func assertFits(_ f: LV2Frame, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let r = LV2Check.run(f)
        XCTAssertFalse(r.overflow, "\(name)/\(f.mode): \(r.problems)", file: file, line: line)
        XCTAssertLessThanOrEqual(r.chars, LV2Budget.caps(f.mode).chars, name, file: file, line: line)
        XCTAssertLessThanOrEqual(r.headings, 1, name, file: file, line: line)
        XCTAssertLessThanOrEqual(r.bodies, 2, name, file: file, line: line)
        XCTAssertLessThanOrEqual(r.plates, 1, name, file: file, line: line)
    }

    private func texts(_ f: LV2Frame) -> [String] {
        f.main.flatMap { g in g.blocks.compactMap { b in b.line.map { ([$0.lead?.text, $0.main.text, $0.trailing?.text].compactMap { $0 })
            .joined(separator: " ") } } }
    }

    private static let longTitle = "Quarterly planning review with the whole team"

    /// A busy day: 12 rows with 40+ character titles and long places, a running task, the access notice.
    private func busyDay(notice: Bool = true) -> LensAgenda {
        var a = LensAgenda(layout: .day, title: "Today · Thu 22 Oct", signature: "day:2026-10-22")
        a.hero = LensAgenda.Hero(kind: .next, label: "Next", heading: "14:00", title: Self.longTitle, shortTitle: "Planning review",
                                 detail: "Harland Building, Room 4.04, second floor", time: nil)
        a.rows = (0..<12).map { i in
            LensAgenda.Row(lead: String(format: "%02d:00", 8 + i), title: Self.longTitle + " \(i)", shortTitle: "Review \(i)",
                           trailing: "Harland Bu…", past: i < 4)
        }
        a.freeLine = "Free 17:00-19:00"
        if notice { a.notice = CalendarAgendaBuilder.undeterminedNotice }
        a.counts.items = 13
        return a
    }

    private func week() -> LensAgenda {
        var a = LensAgenda(layout: .week, title: "This week · 19-25 Oct", signature: "week:2026-10-19")
        a.hero = LensAgenda.Hero(kind: .next, label: "Next", heading: "Fri 09:00", title: "Team standup", time: nil)
        let names = ["Mon 19", "Tue 20", "Wed 21", "Thu 22", "Fri 23", "Sat 24", "Sun 25"]
        a.days = names.enumerated().map { i, n in
            LensAgenda.Day(label: n, first: i == 5 ? "Free" : Self.longTitle, trailing: i == 5 ? nil : "09:00 +3",
                           today: i == 3, past: i < 3, free: i == 5)
        }
        a.notice = CalendarAgendaBuilder.lockedNotice
        return a
    }

    private func free() -> LensAgenda {
        var a = LensAgenda(layout: .free, title: "Today · 15:00", signature: "free:1/60")
        a.hero = LensAgenda.Hero(kind: .busy, label: "", heading: "Busy", title: "Dentist appointment at the clinic",
                                 detail: "14:00-15:30 · Harley St", time: nil)
        a.rows = [LensAgenda.Row(lead: "13:00", title: "Lunch", past: true), LensAgenda.Row(lead: "16:00", title: "Lab", trailing: "1.12?")]
        return a
    }

    private func emptyEvening() -> LensAgenda {
        var a = LensAgenda(layout: .day, title: "Today · Thu 22 Oct", emptyLine: "Nothing else today", signature: "day:x")
        a.aheadTitle = "Tomorrow · Fri 23 Oct"
        a.ahead = [LensAgenda.Row(lead: "09:00", title: "Team standup"), LensAgenda.Row(lead: "12:30", title: "Lunch with Sam"),
                   LensAgenda.Row(lead: "15:00", title: Self.longTitle)]
        return a
    }

    // MARK: Fit

    func testEveryCalendarLayoutFitsInBothModesAtConservativeWidths() {
        XCTAssertEqual(LensWidthTable.current, .conservative)
        for (name, a) in [("day", busyDay()), ("week", week()), ("free", free()), ("empty", emptyEvening()),
                          ("day-no-notice", busyDay(notice: false))] {
            for mode in LV2Mode.allCases {
                let f = compose(a, ctx(mode))
                XCTAssertEqual(f.screen, "calendar")
                assertFits(f, name)
                XCTAssertTrue(f.main.contains { $0.tag == "hero" }, "\(name)/\(mode): the hero")
            }
        }
    }

    /// Critique M14: the rows stop at the comfort level, never the ceiling; "+N more" closes the list.
    func testRowsStayWithinComfortAndSayHowManyMore() {
        let still = compose(busyDay(), ctx(.still))
        let r = LV2Check.run(still)
        XCTAssertLessThanOrEqual(r.chars, LV2Budget.comfortChars + 40, "comfort, with the strip it may drop")
        let rows = still.main.first { $0.tag == "rows" }?.blocks ?? []
        let more = rows.compactMap { $0.line?.main.text }.first { $0.hasPrefix("+") }
        XCTAssertNotNil(more, "hidden rows are counted")
        XCTAssertGreaterThanOrEqual(rows.count, 3, "at least two rows and the +N row")
        // Walking: the count is in the label; at most two rows.
        let moving = compose(busyDay(), ctx(.moving))
        let label = moving.main.first { $0.tag == "label" }?.blocks.first?.line?.main.text ?? ""
        XCTAssertTrue(label.hasSuffix("more"), label)
        XCTAssertLessThanOrEqual(moving.main.first { $0.tag == "rows" }?.blocks.count ?? 0, LensV2Composer.agendaMaxRows.moving)
        // A light day shows everything, in order. Review section 6: the rows are chosen for the stacked Mic off rail, so
        // under the heavy hero above (a two-line title and its place) three rows are past the comfort level and the latest
        // two stay; under a one-row title without a place all three do.
        var light = busyDay(notice: false)
        light.rows = Array(light.rows.prefix(3))
        XCTAssertEqual(compose(light, ctx(.still)).main.first { $0.tag == "rows" }?.blocks.compactMap { $0.line?.lead?.text },
                       ["09:00", "10:00"])
        light.hero = LensAgenda.Hero(kind: .next, label: "Next", heading: "14:00", title: "Planning review", time: nil)
        let all = compose(light, ctx(.still))
        XCTAssertEqual(all.main.first { $0.tag == "rows" }?.blocks.count, 3)
    }

    func testUpcomingRowsWinOverPastOnes() {
        let f = compose(busyDay(), ctx(.still))
        let rows = (f.main.first { $0.tag == "rows" }?.blocks ?? []).compactMap(\.line)
        let leads = rows.compactMap { $0.lead?.text }
        XCTAssertFalse(leads.contains("08:00"), "a past row never pushes out what is next: \(leads)")
        XCTAssertEqual(leads.first, "12:00", "the first row still ahead")
        XCTAssertEqual(rows.first?.drop, .never)
        // A list that is all over keeps its latest rows.
        let choice = LensV2Composer.agendaRowChoice((0..<9).map { LensAgenda.Row(lead: "0\($0):00", title: "x", past: true) },
                                                    mode: .still) { _, _ in false }
        XCTAssertEqual(choice.rows.last?.lead, "08:00")
        XCTAssertEqual(choice.hidden, 0)
    }

    func testHeroNeverDroppedAndNearestTheRailWhileWalking() {
        let f = compose(busyDay(), ctx(.moving))
        let tags = f.main.map(\.tag)
        XCTAssertEqual(tags.last, "notice", "the notice is the footer")
        XCTAssertEqual(tags.dropLast().last, "hero", "walking: the hero nearest the rail")
        XCTAssertEqual(f.main.first { $0.tag == "hero" }?.blocks.count, 1, "walking: one compact row")
        let still = compose(busyDay(), ctx(.still))
        XCTAssertEqual(still.main.map(\.tag).prefix(2), ["label", "hero"], "Still: the hero under the label")
        let hero = still.main.first { $0.tag == "hero" }?.blocks.compactMap(\.line) ?? []
        XCTAssertEqual(hero.first?.main.text, "14:00")
        XCTAssertEqual(hero.first?.main.style, .heading)
        XCTAssertTrue(hero.first?.neverCut == true)
    }

    func testNoticeRowIsNeverDropped() {
        for mode in LV2Mode.allCases {
            let f = compose(busyDay(), ctx(mode))
            XCTAssertTrue(texts(f).contains(CalendarAgendaBuilder.undeterminedNotice), "\(mode)")
            XCTAssertEqual(f.main.first { $0.tag == "notice" }?.blocks.first?.line?.drop, .never)
        }
    }

    func testWeekShowsSevenDaysWithTodayOnThePlate() {
        var open = week()
        open.notice = nil
        let f = compose(open, ctx(.still))
        let days = f.main.first { $0.tag == "days" }?.blocks.compactMap(\.line) ?? []
        XCTAssertEqual(days.count, 7)
        XCTAssertEqual(days.filter(\.plate).count, 1)
        XCTAssertEqual(days.first { $0.plate }?.lead?.text, "Thu 22")
        XCTAssertTrue(f.strip.isEmpty, "the week leaves the strip off")
        // Review section 6: with the locked notice the far Sunday does not fit with the stacked Mic off rail, so it is left
        // out with either rail; today and the next two days always stay.
        let locked = compose(week(), ctx(.still)).main.first { $0.tag == "days" }?.blocks.compactMap { $0.line?.lead?.text }
        XCTAssertEqual(locked, ["Mon 19", "Tue 20", "Wed 21", "Thu 22", "Fri 23", "Sat 24"])
        let walking = compose(week(), ctx(.moving))
        let shown = walking.main.first { $0.tag == "days" }?.blocks.compactMap { $0.line?.lead?.text } ?? []
        XCTAssertEqual(shown, ["Thu 22", "Fri 23"], "walking: today and tomorrow")
    }

    /// Nothing ticks: the same agenda composes to the same frame later, and a strip that comes or goes never changes the
    /// rows shown (no flicker).
    func testRecomposeIsStable() {
        let a = busyDay()
        var later = ctx(.still)
        later.now += 30
        XCTAssertEqual(compose(a, ctx(.still)).main, compose(a, later).main)
        let noStrip = compose(a, ctx(.still, weather: false))
        XCTAssertEqual(noStrip.main.first { $0.tag == "rows" }, compose(a, ctx(.still)).main.first { $0.tag == "rows" })
    }

    /// "What's on today?" with five items left and the next one's place on the hero (review section 6).
    private func fiveRowDay() -> LensAgenda {
        var a = LensAgenda(layout: .day, title: "Today · Thu 22 Oct", signature: "day:five")
        a.hero = LensAgenda.Hero(kind: .next, label: "Next", heading: "14:00", title: "Dentist", detail: "Harley St", time: nil)
        a.rows = [LensAgenda.Row(lead: "15:30", title: "Lab session", trailing: "1.12?"),
                  LensAgenda.Row(lead: "16:30", title: "Coffee with Sam"),
                  LensAgenda.Row(lead: "18:00", title: "Gym"),
                  LensAgenda.Row(lead: "19:30", title: "Dinner with Sam", trailing: "Dishoom"),
                  LensAgenda.Row(lead: "21:00", title: "Call home")]
        a.counts.items = 6
        return a
    }

    /// One item already over and four still ahead.
    private func pastAndFourDay() -> LensAgenda {
        var a = LensAgenda(layout: .day, title: "Today · Thu 22 Oct", signature: "day:past-four")
        a.hero = LensAgenda.Hero(kind: .next, label: "Next", heading: "14:00", title: "Dentist", detail: "Harley St", time: nil)
        a.rows = [LensAgenda.Row(lead: "09:00", title: "Standup", trailing: "Room 3", past: true),
                  LensAgenda.Row(lead: "15:30", title: "Lab session", trailing: "1.12?"),
                  LensAgenda.Row(lead: "17:00", title: "Coffee with Sam"),
                  LensAgenda.Row(lead: "19:30", title: "Dinner with Sam", trailing: "Dishoom"),
                  LensAgenda.Row(lead: "21:00", title: "Call home")]
        a.counts.items = 6
        return a
    }

    /// Review section 6 (lens-glasses#1): the mic closing ("pause", "that's all", Pause, a timed mic window) swaps the
    /// agenda card's rail from Listening · Done to the stacked Mic off · Talk | Done, and the next Talk swaps it back.
    /// The rows and the week's days are chosen for the tallest rail, so they never change with it, at either lens
    /// position (lift 0 and Middle 48).
    func testRowsAndDaysStayWhenTheMicClosesOrReopens() {
        let listening = LensRail(.listening, primary: .done)
        let micOff = LensRail(.micOff, primary: .talk, secondary: .done)
        for (name, agenda, tag) in [("five rows, hero place", fiveRowDay(), "rows"), ("1 past + 4 upcoming", pastAndFourDay(), "rows"),
                                    ("week, locked notice", week(), "days")] {
            for lift in [0.0, 48] {
                let open = LensV2Composer.compose(LensFrames.card(id: "a_cal", .agenda(agenda), rail: listening, lift: lift), ctx(.still))!
                let closed = LensV2Composer.compose(LensFrames.card(id: "a_cal", .agenda(agenda), rail: micOff, lift: lift), ctx(.still))!
                XCTAssertTrue(closed.rail.stacked, "the Mic off · Talk | Done rail is the stacked one")
                let a = open.main.first { $0.tag == tag }
                let b = closed.main.first { $0.tag == tag }
                XCTAssertNotNil(a, "\(name), lift \(lift)")
                XCTAssertEqual(a, b, "\(name), lift \(lift): listening \(texts(open)) vs mic off \(texts(closed))")
                assertFits(open, "\(name)/listening/\(lift)")
                assertFits(closed, "\(name)/mic off/\(lift)")
                XCTAssertFalse(closed.dropped.contains { $0.hasPrefix(tag) }, "\(name), lift \(lift): \(closed.dropped)")
            }
        }
    }

    /// The week's days are decided together with what the frame adds after the calendar screen and never drops (a status
    /// note such as the board's "1 ready", the REC line), so days that are never dropped cannot push the frame past its
    /// ceiling (it would fall back to v1); a day goes instead, the same one with either rail.
    func testTheWeekLeavesRoomForANoteAndTheRecLine() {
        var recording = ctx(.still)
        recording.memo = MemoLensState(since: recording.now - 60)
        for (c, lifts) in [(ctx(.still), [0.0, 48]), (recording, [0.0])] {
            for lift in lifts {
                let name = "week + note\(c.memo == nil ? "" : " + REC"), lift \(lift)"
                let frames = [LensRail(.listening, primary: .done), LensRail(.micOff, primary: .talk, secondary: .done)].map { rail in
                    LensV2Composer.compose(LensFrames.card(id: "a_cal", .agenda(week()), rail: rail,
                                                           note: LensNote(.checkmarkCircle, "1 ready", channel: .status), lift: lift), c)!
                }
                for f in frames { assertFits(f, name) }
                let days = frames.map { f in f.main.first { $0.tag == "days" } }
                XCTAssertNotNil(days[0], name)
                XCTAssertEqual(days[0], days[1], "\(name): \(texts(frames[0])) vs \(texts(frames[1]))")
                XCTAssertTrue(texts(frames[1]).contains { $0.hasPrefix("Thu 22") }, "today stays: \(name)")
            }
        }
    }

    // MARK: Review section 6 follow-up: the notes and the REC line (lens-glasses#1)

    /// The agendas whose rows or days the mic must not move (review section 6) and the group that holds them.
    private var micAgendas: [(name: String, agenda: LensAgenda, tag: String)] {
        [("five rows, hero place", fiveRowDay(), "rows"), ("1 past + 4 upcoming", pastAndFourDay(), "rows"),
         ("week, locked notice", week(), "days")]
    }

    /// One agenda card as LensFrameDeriver.cardFrame gives it while listening (Listening · Done, `open` as its note) and once
    /// the mic closes (the stacked Mic off · Talk | Done, `closed` as its note), at Still.
    private func micPair(_ a: LensAgenda, open: LensNote?, closed: LensNote?, _ c: LensV2Context,
                         lift: Double) -> (open: LV2Frame, closed: LV2Frame) {
        let listening = LensFrames.card(id: "a_cal", .agenda(a), rail: LensRail(.listening, primary: .done), note: open, lift: lift)
        let micOff = LensFrames.card(id: "a_cal", .agenda(a), rail: LensRail(.micOff, primary: .talk, secondary: .done),
                                     note: closed, lift: lift)
        return (LensV2Composer.compose(listening, c)!, LensV2Composer.compose(micOff, c)!)
    }

    /// The rows / days group is the same in both frames, and both fit (no v1 fallback).
    private func assertSameRowsOrDays(_ tag: String, _ pair: (open: LV2Frame, closed: LV2Frame), _ name: String,
                                      file: StaticString = #filePath, line: UInt = #line) {
        let open = pair.open.main.first { $0.tag == tag }
        XCTAssertNotNil(open, name, file: file, line: line)
        XCTAssertEqual(open, pair.closed.main.first { $0.tag == tag }, "\(name): \(texts(pair.open)) vs \(texts(pair.closed))",
                       file: file, line: line)
        assertFits(pair.open, "\(name) (\(pair.open.rail.rail.word))", file: file, line: line)
        assertFits(pair.closed, "\(name) (\(pair.closed.rail.rail.word))", file: file, line: line)
    }

    /// With the earbud mic the route note is on the card only while listening (with Mic off LensFrameDeriver gives the
    /// board's summary, a result-ready note or nothing). The rows and the week's days are chosen without it, so they stay
    /// when the mic closes or reopens, and the note still shows while listening: it sits in the room the stacked Mic off
    /// rail takes.
    func testRowsAndDaysStayWhenTheRouteNoteComesAndGoesWithTheMic() {
        for (name, agenda, tag) in micAgendas {
            for lift in [0.0, 48] {
                let pair = micPair(agenda, open: LensFrames.routeNote("Earbud mic"), closed: nil, ctx(.still), lift: lift)
                assertSameRowsOrDays(tag, pair, "\(name), route note while listening, lift \(lift)")
                XCTAssertTrue(texts(pair.open).contains("Earbud mic"), "\(name), lift \(lift): the route note shows while listening")
            }
        }
    }

    /// The board's summary ("1 running", a status note: never dropped) comes with either rail, so the rows and days are
    /// chosen with it, the day layouts as the week. While listening the route note takes its row, and with Mic off a
    /// result-ready note may: the summary still counts, read from the board.
    func testRowsAndDaysStayWithAStatusNoteWhenTheMicClosesOrReopens() {
        let task = TaskItem(id: "t1", number: 1, kind: .quick, title: "Pret prices", query: "Pret prices", startedAt: 900)
        let summary = LensNote(TaskCopy.summaryGlyph([task]), TaskCopy.summaryNote([task], now: 1000) ?? "", channel: .status)
        XCTAssertEqual(summary.text, "1 running")
        var c = ctx(.still)
        c.tasks = [task]
        let notes: [(String, LensNote?, LensNote?)] = [
            ("status note", summary, summary),
            ("route note, then the status note", LensFrames.routeNote("Earbud mic"), summary),
            ("status note, then result ready", summary, LensFrames.resultReadyNote(topic: "Pret prices"))]
        for (name, agenda, tag) in micAgendas {
            for lift in [0.0, 48] {
                for (which, open, closed) in notes {
                    let label = "\(name), \(which), lift \(lift)"
                    let pair = micPair(agenda, open: open, closed: closed, c, lift: lift)
                    assertSameRowsOrDays(tag, pair, label)
                    for (note, f) in [(open, pair.open), (closed, pair.closed)] where note == summary {
                        XCTAssertTrue(texts(f).contains("1 running"), "\(label): the status note is never dropped")
                    }
                }
            }
        }
    }

    /// On a half-duplex route Aster's "Pinch to stop" (never dropped) is the card's note while it speaks, with the one-row
    /// Speaking · Stop rail (the card goes up with its own answer). On a Still frame it fits in the room the stacked rail
    /// takes, so the rows and days stay when the speech ends or the mic closes, and the note shows.
    func testRowsAndDaysStayWhenPinchToStopComesWithAstersSpeech() {
        for (name, agenda, tag) in micAgendas {
            for lift in [0.0, 48] {
                let label = "\(name), Pinch to stop while Aster speaks, lift \(lift)"
                let speaking = LensV2Composer.compose(LensFrames.card(id: "a_cal", .agenda(agenda), rail: LensFrames.speakingRail,
                                                                      note: LensFrames.pinchToStopNote, lift: lift), ctx(.still))!
                let pair = micPair(agenda, open: nil, closed: nil, ctx(.still), lift: lift)
                assertSameRowsOrDays(tag, (speaking, pair.open), "\(label), then listening")
                assertSameRowsOrDays(tag, (speaking, pair.closed), "\(label), then mic off")
                XCTAssertTrue(texts(speaking).contains("Pinch to stop"), "\(label): the note shows")
            }
        }
    }

    /// A memo's REC line sits on the card with either rail and is never dropped, so the rows and days are chosen with it.
    func testRowsAndDaysStayWithTheRecLineWhenTheMicClosesOrReopens() {
        var c = ctx(.still)
        c.memo = MemoLensState(since: c.now - 60)
        for (name, agenda, tag) in micAgendas {
            for lift in [0.0, 48] {
                let pair = micPair(agenda, open: nil, closed: nil, c, lift: lift)
                assertSameRowsOrDays(tag, pair, "\(name), REC line, lift \(lift)")
                XCTAssertEqual(pair.closed.main.first?.tag, "rec", "\(name), lift \(lift): the REC line stays")
            }
        }
    }

    func testStripSkipsTheNextEventAndKeepsTheWeather() {
        let f = compose(busyDay(), ctx(.still))
        XCTAssertFalse(f.strip.contains { $0.glyph == .calendar }, "the frame is the events")
        XCTAssertTrue(f.strip.contains { $0.text.hasPrefix("14°") })
    }

    func testEmptyEveningShowsTomorrow() {
        let f = compose(emptyEvening(), ctx(.still))
        let t = texts(f)
        XCTAssertTrue(t.contains("Nothing else today"))
        XCTAssertTrue(t.contains("Tomorrow · Fri 23 Oct"))
        XCTAssertTrue(t.contains { $0.hasPrefix("09:00") })
    }

    func testLegacyEquivalentIsAShortListWithDone() {
        let content = LensContent.agenda(busyDay())
        guard case .list(_, nil, let items) = content.legacyEquivalent else { return XCTFail("a list") }
        XCTAssertLessThanOrEqual(items.count, 3)
        XCTAssertEqual(content.kindName, "agenda")
        XCTAssertEqual(LensFrames.restingRail(for: content, hasSources: false).primary, .done)
        XCTAssertGreaterThan(CardValidator.visibleCharacters(content), 0)
        XCTAssertFalse(content.isPinnedKind)
        // Critique m18: 60 s from the send, whatever "cards until topic change" says.
        let slot = LensCardSlot(card: frame(busyDay()), sentAt: 100, pinned: false, position: 0, total: 1, fixedDeadline: nil,
                                restingRail: nil)
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: slot, speechEndedAt: 101, words: 30, scale: .standard, untilTopicChange: false),
                       100 + LensTiming.cardUntilTopicChange)
    }

    func testCalendarSamplesFit() {
        let samples = LensV2Samples.all().filter { $0.name.contains("calendar") }
        XCTAssertGreaterThanOrEqual(samples.count, 4)
        for s in samples {
            for mode in LV2Mode.allCases {
                guard let f = s.composed(mode: mode), let v2 = f.v2 else { return XCTFail(s.name) }
                assertFits(v2, s.name)
                // Critique M14: the comfort numbers too (the week's seven day rows are required content).
                guard !s.name.contains("week") else { continue }
                let r = LV2Check.run(v2)
                if mode == .still {
                    XCTAssertLessThanOrEqual(r.fill, LV2Budget.comfortFill + 0.001, s.name)
                    XCTAssertLessThanOrEqual(r.chars, LV2Budget.comfortChars, s.name)
                } else {
                    XCTAssertLessThanOrEqual(r.chars, LV2Budget.movingComfortChars, s.name)
                }
            }
        }
    }
}
