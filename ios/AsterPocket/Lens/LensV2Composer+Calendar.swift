// Track cal (s1023 C1): the Lens v2 "calendar" screen (docs/s1023/cal-design.md §2.2 with its Critique M14).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// Layout (Jarvis balance, AGENTS.md 2 Oct: the hero prominent, the list below, breathing room, no cramming):
// - `label` above: the range ("Today · Thu 22 Oct"); while walking it carries " · N more" instead of a row;
// - `hero`: Still, three centred rows: "Next 14:00" (the time in heading style, never cut), the title (body, two
//   lines, the reader's short title when the full one does not fit) and the place (meta, dropped first). Walking and
//   the week view: one row ("Next Fri 09:00" + the title). An empty answer is one body line ("Nothing else today");
// - `rows` below: as many as stay within the comfort numbers (Still fill <= 85 % and <= 220 characters, walking
//   <= 5 rows and <= 120 characters), at least 2 (walking 1), then "+N more" (Critique M14: the comfort level, not
//   the ceiling). The count is decided with the strip assumed present, so a strip that comes or goes never re-lays
//   the card out (no flicker), and with the tallest rail the card can get (review section 6, lens-glasses#1: the
//   stacked Mic off · Talk | Done once the mic closes), so the mic closing or reopening never re-lays it out either.
//   When even the fewest rows do not fit with that rail, the fitter's own order decides once which stay; the rows shown
//   are never dropped after;
// - the week: seven day rows (today on the plate), required; the strip is left off for them. The far days that do not
//   fit with the stacked rail are left out once and the rest never dropped, so the days stay with either rail;
// - rows and days are chosen with what `compose` adds after this screen with either rail and never drops: the REC line
//   and a status note (the board's "1 running" / "1 ready", read from the board). A note that comes only with a one-row
//   rail is left out, as it fits in the room the stacked rail takes: the route qualifier ("Earbud mic", Listening; it may
//   drop here) and "Pinch to stop" while Aster speaks (while walking the hard fit counts it);
// - `free` (largest free hour) and the look-ahead are context: offered only while the frame is sparse;
// - `notice` footer, never dropped: calendar access, a locked phone, no end date.
// The strip keeps weather and tasks and skips the next event (the frame is the events). No tasks group (m15).

import Foundation

extension LensV2Composer {
    /// Rows a day frame may show (Still, walking) and the rows it always offers (when there are that many).
    static let agendaMaxRows: (still: Int, moving: Int) = (6, 2)
    static let agendaMinRows: (still: Int, moving: Int) = (2, 1)
    /// Day rows the walking week shows (today first).
    static let agendaMovingDays = 2

    static func agenda(_ a: LensAgenda, _ f: LensFrame, _ c: LensV2Context, _ d: inout Draft,
                       table: LensWidthTable = LensWidthTable.current) {
        d.screen = "calendar"
        d.sendClass = .content
        d.stripSkip.insert("event")
        d.routeNoteDrops = true
        let moving = c.mode == .moving
        let notice = a.notice.map { LV2Group("notice", .footer, [.r(.ms($0), .info, lines: 2, align: .center)]) }
        // Review section 6 (lens-glasses#1): rows and days are chosen with the tallest rail the card can get in its 60 s
        // (the stacked Mic off · Talk | Done once the mic closes), whichever rail it has now, and with what `compose` adds
        // after this screen with either rail and never drops (`fixed`: the REC line, a status note). The hard fit also
        // counts a never-drop note this frame carries that does not sit beside its rail (`fixedFit`).
        let tallest = LV2Rail(rail: f.rail ?? LensFrames.listeningRail, stacked: true)
        let fixed = agendaFixedGroups(f, c, row: agendaStatusNote(f, c))
        let fixedFit = agendaFixedGroups(f, c, row: agendaFitNote(f, c))

        if a.layout == .week {
            d.stripSkip.formUnion(["weather", "tasks"])
            var days = a.days
            var hidden = 0
            if moving {
                let start = days.firstIndex(where: \.today) ?? days.firstIndex(where: { !$0.past }) ?? 0
                let shown = Array(days.dropFirst(start).prefix(agendaMovingDays))
                hidden = days.count - shown.count
                days = shown
            }
            let label = agendaLabel(a.title, hidden: moving ? hidden : 0)
            let hero = agendaHeroGroup(a, compact: true, table: table)
            d.add(label)
            if let hero { d.add(hero) }
            let todayAt = days.firstIndex(where: \.today)
            let ranked = days.enumerated().map { i, day in
                let near = todayAt.map { i >= $0 && i <= $0 + 2 } ?? (i < 3 && !day.past)
                return agendaDayRow(day, drop: near ? .never : (day.past ? .old : .detail))
            }
            // The days never drop, so the trial carries what `compose` adds after this screen and never drops either
            // (`fixedFit`): with it a day goes instead of the frame falling back to v1.
            let others = [label] + (hero.map { [$0] } ?? []) + (notice.map { [$0] } ?? []) + fixedFit
            let kept = agendaKeptRows(ranked, tag: "days", with: others, mode: c.mode, rail: tallest, lift: d.lift,
                                      table: table)
            d.add(LV2Group("days", .below, kept.map { agendaDayRow(days[$0], drop: .never) }))
            if let notice { d.add(notice) }
            return
        }

        // Day-style layouts: the list is the day's rows, or tomorrow's when nothing is left today.
        let showAhead = a.hero == nil && !a.ahead.isEmpty
        let list = showAhead ? a.ahead : a.rows
        let hero = agendaHeroGroup(a, compact: moving, table: table)
        // Walking, "Tomorrow" alone heads the look-ahead (the glance needs no date).
        let head: [LV2Block] = showAhead ? [.r(.ms(moving ? "Tomorrow" : (a.aheadTitle ?? "Tomorrow")))] : []
        let choice = agendaRowChoice(list, mode: c.mode) { rows, hidden in
            var trial = [agendaLabel(a.title, hidden: moving ? hidden : 0)] + (hero.map { [$0] } ?? [])
            trial.append(agendaRowsGroup(rows, hidden: hidden, head: head, moreRow: !moving, table: table))
            if let notice { trial.append(notice) }
            return agendaComfortable(trial + fixed, mode: c.mode, rail: tallest, lift: d.lift, table: table)
        }
        let label = agendaLabel(a.title, hidden: moving ? choice.hidden : 0)
        d.add(label)
        if let hero { d.add(hero) }
        if !choice.rows.isEmpty || !head.isEmpty {
            // When even the fewest rows are past the comfort level, the fitter's own order decides once, with the tallest
            // rail, which of them stay; they never drop after, so they stay with either rail.
            let rows = agendaRowsGroup(choice.rows, hidden: choice.hidden, head: head, moreRow: !moving, table: table).blocks
            let others = [label] + (hero.map { [$0] } ?? []) + (notice.map { [$0] } ?? []) + fixedFit
            let kept = agendaKeptRows(rows, tag: "rows", with: others, mode: c.mode, rail: tallest, lift: d.lift, table: table)
            d.add(LV2Group("rows", .below, kept.map { agendaNeverDropped(rows[$0]) }))
        }
        if let notice { d.add(notice) }
        if let free = a.freeLine, !showAhead {
            d.offer(LV2Group("free", .below, drop: .context, [.r(.ms(free), .clock, drop: .detail)]))
        }
    }

    /// Which rows the frame shows: the whole list in order when it fits the comfort numbers, else the rows that are not
    /// over yet (soonest first) as far as they fit, at least 2 (walking 1); "+N more" counts the hidden ones that are
    /// still ahead. A list that is all over keeps its latest rows.
    static func agendaRowChoice(_ list: [LensAgenda.Row], mode: LV2Mode,
                                fits: ([LensAgenda.Row], Int) -> Bool) -> (rows: [LensAgenda.Row], hidden: Int) {
        let maxRows = mode == .moving ? agendaMaxRows.moving : agendaMaxRows.still
        let minRows = mode == .moving ? agendaMinRows.moving : agendaMinRows.still
        var options: [(rows: [LensAgenda.Row], hidden: Int)] = []
        if list.count <= maxRows { options.append((list, 0)) }
        let live = list.filter { !$0.past }
        let pool = live.isEmpty ? Array(list.reversed()) : live
        for k in stride(from: min(pool.count, maxRows), through: min(pool.count, minRows), by: -1) where k > 0 {
            let rows = live.isEmpty ? Array(pool.prefix(k).reversed()) : Array(pool.prefix(k))
            options.append((rows, live.isEmpty ? 0 : live.count - k))
        }
        guard let last = options.last else { return ([], 0) }
        return options.first { fits($0.rows, $0.hidden) } ?? last
    }

    // MARK: Pieces

    static func agendaLabel(_ title: String, hidden: Int) -> LV2Group {
        let text = hidden > 0 ? title + " · \(hidden) more" : title
        return LV2Group("label", .above, [.r(.ms(text), align: .center)])
    }

    /// The hero: Still three centred rows; `compact` (walking, the week) one row. nil when the agenda has neither a hero
    /// nor an empty line.
    static func agendaHeroGroup(_ a: LensAgenda, compact: Bool, table: LensWidthTable) -> LV2Group? {
        guard let h = a.hero else {
            guard let empty = a.emptyLine else { return nil }
            return LV2Group("hero", .hero, [.r(.b(empty), lines: 2, align: .center)])
        }
        let lead = [h.label, h.heading].filter { !$0.isEmpty }.joined(separator: " ")
        let title = agendaHeroTitle(h, table: table)
        if compact {
            let main = title ?? h.detail
            guard let main, !main.isEmpty else { return LV2Group("hero", .hero, [.r(.b(lead), neverCut: true, align: .center)]) }
            return LV2Group("hero", .hero, [.r(.b(main), lead: .m(lead), lines: 1)])
        }
        var blocks: [LV2Block] = [.r(.h(h.heading), lead: h.label.isEmpty ? nil : .ms(h.label), neverCut: true, align: .center)]
        if let title { blocks.append(.r(.b(title), lines: 2, align: .center)) }
        if let detail = h.detail, !detail.isEmpty {
            // Free / busy: the detail is the answer's second line ("until 16:00"), kept; a place goes first.
            let keep = title == nil
            blocks.append(.r(keep ? .b(detail) : .ms(detail), align: .center, drop: keep ? .never : .detail))
        }
        return LV2Group("hero", .hero, blocks)
    }

    /// The full title when it fits two body lines across the lens, else the reader's short title (as the dashboard).
    static func agendaHeroTitle(_ h: LensAgenda.Hero, table: LensWidthTable) -> String? {
        guard let title = h.title, !title.isEmpty else { return nil }
        guard let short = h.shortTitle, !short.isEmpty, !fitsLines(title, .body, lines: 2, width: LV2.inner, table: table)
        else { return title }
        return short
    }

    /// The list rows: the first one that is not over is never dropped, past rows go first (`.old`), the rest are
    /// details; "+N more" closes the list.
    static func agendaRowsGroup(_ shown: [LensAgenda.Row], hidden: Int, head: [LV2Block], moreRow: Bool,
                                table: LensWidthTable) -> LV2Group {
        let firstLive = shown.firstIndex { !$0.past }
        var blocks = head
        for (i, r) in shown.enumerated() {
            blocks.append(agendaRow(r, drop: i == firstLive ? .never : (r.past ? .old : .detail), table: table))
        }
        if moreRow, hidden > 0 { blocks.append(.r(.ms("+\(hidden) more"), drop: .detail)) }
        return LV2Group("rows", .below, blocks)
    }

    static func agendaRow(_ r: LensAgenda.Row, drop: LV2Drop, table: LensWidthTable) -> LV2Block {
        var line = LV2Line(lead: .ms(r.lead), main: r.past ? .ms(r.title) : .m(r.title), trailing: r.trailing.map { .ms($0) },
                           drop: drop)
        if let short = r.shortTitle, !short.isEmpty, LV2Measure.lines(line, in: LV2.inner, table: table) > 1 {
            line.main.text = short
        }
        return .row(line)
    }

    static func agendaDayRow(_ day: LensAgenda.Day, drop: LV2Drop) -> LV2Block {
        let quiet = day.past || day.free
        return .r(quiet ? .ms(day.first) : .m(day.first), lead: .ms(day.label), trailing: day.trailing.map { .ms($0) },
                  plate: day.today, drop: drop)
    }

    /// Review section 6 (lens-glasses#1): the indices of `rows` (the week's days ranked never / detail / old, or a day's
    /// rows) that stay on a trial frame with `rail` (the stacked one: the tallest the card can get) and `others` around
    /// them (the frame's other groups and `agendaFixedGroups`), left out in the fitter's own order (the week: far days,
    /// then past days, oldest first; a day: "+N more" and the last rows, then past rows). The strip goes first, so the
    /// trial has none. The caller adds the kept rows as never-drop, so the final layout shows the same rows with either
    /// rail.
    static func agendaKeptRows(_ rows: [LV2Block], tag: String, with others: [LV2Group], mode: LV2Mode, rail: LV2Rail,
                               lift: Double, table: LensWidthTable) -> [Int] {
        let group = LV2Fit.fitText(LV2Group(tag, .below, rows), mode: mode, table: table)
        let trial = LV2Frame(screen: "calendar", mode: mode, strip: [],
                             main: others.map { LV2Fit.fitText($0, mode: mode, table: table) } + [group], rail: rail,
                             sendClass: .content, lift: lift)
        let left = LV2Fit.fitHard(LV2Fit.ordered(trial), table: table).main.first { $0.tag == tag }?.blocks ?? []
        // The fitter only removes rows: match what is left back to the rows, in order.
        var kept: [Int] = []
        for (i, row) in group.blocks.enumerated() where kept.count < left.count {
            if left[kept.count] == row { kept.append(i) }
        }
        return kept
    }

    /// A row the screen keeps with the tallest rail: never dropped after.
    static func agendaNeverDropped(_ b: LV2Block) -> LV2Block {
        guard case .row(var line) = b else { return b }
        line.drop = .never
        return .row(line)
    }

    /// Review section 6 (lens-glasses#1): what `compose` adds after this screen and never drops: the REC line while a memo
    /// records, and `row` as the note row (`agendaStatusNote` for the rows' choice, `agendaFitNote` for the hard fit).
    static func agendaFixedGroups(_ f: LensFrame, _ c: LensV2Context, row: LensNote?) -> [LV2Group] {
        var after = Draft(mode: c.mode)
        recording(f, c, &after)
        var noted = f
        noted.note = row
        note(noted, &after)
        return after.required
    }

    /// The note row the card has with either rail: the frame's own status note, else the board's summary ("1 running" /
    /// "1 ready"), which LensFrameDeriver puts on the card under either rail unless the route note (Listening) or a
    /// result-ready note (Mic off) takes the row, so it is read from the board. The route qualifier comes only with the
    /// Listening rail and may drop on this screen (`note`): it never counts.
    static func agendaStatusNote(_ f: LensFrame, _ c: LensV2Context) -> LensNote? {
        if let n = f.note, n.channel == .status, !LensFrames.isRouteNote(n) { return n }
        guard let text = TaskCopy.summaryNote(c.tasks, now: c.now) else { return nil }
        return LensNote(TaskCopy.summaryGlyph(c.tasks), text, channel: .status)
    }

    /// The note row the hard fit counts: a degraded or failed note the frame carries in place of the status note row
    /// ("Pinch to stop" while Aster speaks on a half-duplex route), else `agendaStatusNote`. "Pinch to stop" comes with the
    /// one-row Speaking · Stop rail: on a Still frame it sits in the room the stacked rail takes (50 px; a note row is 48),
    /// so it does not count; while walking the row cap, not the rail, bounds the frame, so it counts there (the comfort
    /// level leaves it a row whenever the rows were comfortable).
    static func agendaFitNote(_ f: LensFrame, _ c: LensV2Context) -> LensNote? {
        if let n = f.note, n.channel == .degraded || n.channel == .failed, !LensFrames.isRecNote(n) {
            let besideRail = n == LensFrames.pinchToStopNote && c.mode == .still && !f.stackedRail && f.rail?.secondary == nil
            if !besideRail { return n }
        }
        return agendaStatusNote(f, c)
    }

    /// The trial frame (strip assumed present; the caller passes the tallest rail and `agendaFixedGroups`) is within the
    /// comfort numbers and under every ceiling.
    static func agendaComfortable(_ groups: [LV2Group], mode: LV2Mode, rail: LV2Rail, lift: Double,
                                  table: LensWidthTable) -> Bool {
        var f = LV2Frame(screen: "calendar", mode: mode, strip: [LV2StripItem(glyph: .sun, text: "14°")],
                         main: groups.map { LV2Fit.fitText($0, mode: mode, table: table) }, rail: rail,
                         sendClass: .content, lift: lift)
        f = LV2Fit.ordered(f)
        let r = LV2Check.run(f, table: table)
        guard !r.overflow else { return false }
        if mode == .still { return r.fill <= LV2Budget.comfortFill && r.chars <= LV2Budget.comfortChars }
        return r.rows <= LV2Budget.movingComfortRows + 0.4 && r.chars <= LV2Budget.movingComfortChars
    }
}
