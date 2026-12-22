// Wave 2 leave-now (docs/wave2/leave-now-design.md §2.1-§2.2): the Lens v2 "leave" screen.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// One idea per card, no optional groups (Jarvis balance, AGENTS.md 2 Oct):
// - `hero`: the hero ("Leave in 6 min": heading, centred, never cut) and the sub ("by 09:41 · 14 min walk": body, the
//   first form that fits one line, centred). Walking puts the sub above the hero, so the hero sits nearest the rail;
// - `trip` below: Still, one row with the calendar glyph: the event time, the title (body) and the place; a place that
//   does not fit beside the title gets its own indented meta row (a detail). Walking: one meta row,
//   "10:00 ML lecture · Bush House". Walking holds the hero, the sub and two more rows (the 6-row cap), and one of them is
//   kept for the REC line or a note (the task board's summary, "Pinch to stop": whichever comes in the card's 60 s), so
//   one is left: with an alert status the trip row is the one that goes (a detail there);
// - `status` (critique C1: only when a line is off good service): an alert has the warning glyph and is never dropped;
//   information is a detail. Up to two lines, so the severity is never cut;
// - `platform` (critique C2: only with flagLeavePlatform): a detail, up to two lines, so the time is never cut;
// - `source` ("Apple Maps · 09:35", the oldest checked time on the card, C3): centred, dropped first.
// The strip keeps the weather and the tasks and skips the next event (the card is the event). Which droppable rows stay is
// decided once with the tallest rail the card can get in its 60 s (the stacked Mic off · Talk | Done, f727fab), with no
// strip and with what `compose` adds after the screen and never drops, counted the same whichever note the voice state
// puts on the card (`leaveNoteRow`, as main's d622bff does for the calendar card: the REC line, the board's summary, and
// while walking a row for any note); the route qualifier may drop here. The rows kept are never dropped afterwards. So the
// mic closing or reopening, the note changing with the voice state and the strip coming or going never re-lay the card
// out.

import Foundation

extension LensV2Composer {
    static func leave(_ l: LensLeave, _ f: LensFrame, _ c: LensV2Context, _ d: inout Draft,
                      table: LensWidthTable = LensWidthTable.current) {
        d.screen = "leave"
        d.sendClass = .content
        d.stripSkip.insert("event")
        let moving = c.mode == .moving

        let hero = adaptiveRow(l.hero, [ValueForm(.heading, 1), ValueForm(.body, 1)], table: table)
        let subText = leaveSubForm(l, table: table)
        let sub: [LV2Block] = subText.isEmpty ? [] : [.r(.b(subText), align: .center)]
        var groups = [LV2Group("hero", .hero, moving ? sub + [hero] : [hero] + sub)]
        // At most two body texts on a frame: a hero that had to step down to body leaves the title in meta.
        let heroIsHeading = hero.line?.main.style == .heading

        if moving {
            // An alert status outranks the trip while walking (design §2.1: an alert is never dropped).
            let tripDrop: LV2Drop = l.statusAlert && l.status != nil ? .detail : .never
            groups.append(LV2Group("trip", .below, [.r(.m(l.title + (l.place.map { " · " + $0 } ?? "")), lead: .ms(l.eventTime),
                                                       drop: tripDrop)]))
        } else {
            let title: LV2Text = heroIsHeading ? .b(l.title) : .m(l.title)
            let full = LV2Line(glyph: .calendar, lead: .ms(l.eventTime), main: title, trailing: l.place.map { .ms($0) })
            if let place = l.place, LV2Measure.lines(full, in: LV2.inner, table: table) > 1 {
                groups.append(LV2Group("trip", .below, [.r(title, .calendar, lead: .ms(l.eventTime)),
                                                        .r(.ms(place), indent: true, drop: .detail)]))
            } else {
                groups.append(LV2Group("trip", .below, [.row(full)]))
            }
        }
        // The status and platform rows may wrap to two lines rather than lose the severity or the time at the end
        // ("Hammersmith & City: part suspended +1", "Platform 6 · King's Cross 09:35" at the conservative widths).
        if let status = l.status {
            groups.append(LV2Group("status", .below, [.r(.m(status), l.statusAlert ? .exclamationTriangle : nil, lines: 2,
                                                         drop: l.statusAlert ? .never : .detail)]))
        }
        if let platform = l.platform { groups.append(LV2Group("platform", .below, [.r(.m(platform), lines: 2, drop: .detail)])) }
        if let source = l.source { groups.append(LV2Group("source", .below, [.r(.ms(source), align: .center, drop: .source)])) }

        // The rows that stay with the tallest rail (stacked), no strip, and what `compose` adds after this screen and never
        // drops, the same whichever note the voice state puts on the card now: the REC line, else `leaveNoteRow`. The route
        // qualifier may drop here (the calendar's rule, lens-glasses#1), so it never takes a row.
        d.routeNoteDrops = true
        let fixed = agendaFixedGroups(f, c, row: leaveNoteRow(f, c)).compactMap { g -> LV2Group? in
            let kept = g.blocks.filter { $0.line.map { $0.drop == .never } ?? true }
            return kept.isEmpty ? nil : LV2Group(g.tag, g.placement, drop: g.drop, kept)
        }
        let tallest = LV2Rail(rail: f.rail ?? LensFrames.listeningRail, stacked: true)
        for g in leaveKept(groups, with: fixed, mode: c.mode, rail: tallest, lift: d.lift, table: table) { d.add(g) }
    }

    /// The never-dropped note row the leave screen's rows are chosen with: the same whichever note the frame carries now
    /// (LensStateModel.cardFrame changes it with the voice state: the board's summary while listening or with the mic off
    /// but not while Aster speaks, the route qualifier only while listening, "Pinch to stop" only while Aster speaks on a
    /// half-duplex route). During a memo the REC line takes the note's place (`recording` counts it): none. Still: the
    /// board's summary ("1 running"), which the card also carries under the stacked Mic off · Talk | Done; a note that
    /// comes only with a one-row rail (the route qualifier, "Pinch to stop") sits in the room the stacked rail takes (50 px;
    /// a note row is 48). That is the calendar's `agendaFitNote`, which would also count "Pinch to stop" under a stacked
    /// rail. Walking: the 6-row cap, not the rail, bounds the frame, so a row is kept for whichever note comes in the card's
    /// 60 s: the summary or "Pinch to stop", else "Pinch to stop" standing in for any one-line note.
    static func leaveNoteRow(_ f: LensFrame, _ c: LensV2Context) -> LensNote? {
        guard c.memo == nil, !LensFrames.isRecNote(f.note) else { return nil }
        let row = agendaFitNote(f, c)
        return c.mode == .moving ? row ?? LensFrames.pinchToStopNote : row
    }

    /// The sub form the card shows: the first that fits one body line across the lens, else the last.
    static func leaveSubForm(_ l: LensLeave, table: LensWidthTable = LensWidthTable.current) -> String {
        for form in l.sub where LV2Measure.lines(LV2Line(main: .b(form), align: .center), in: LV2.inner, table: table) <= 1 {
            return form
        }
        return l.sub.last ?? ""
    }

    /// `groups` with only the rows a trial frame keeps (the fitter's own drop order: the source, then details from the
    /// bottom), each kept row marked never-drop so the live frame keeps exactly these rows with any rail and strip.
    static func leaveKept(_ groups: [LV2Group], with fixed: [LV2Group], mode: LV2Mode, rail: LV2Rail, lift: Double,
                          table: LensWidthTable) -> [LV2Group] {
        let fitted = groups.map { LV2Fit.fitText($0, mode: mode, table: table) }
        let trial = LV2Frame(screen: "leave", mode: mode, strip: [],
                             main: fitted + fixed.map { LV2Fit.fitText($0, mode: mode, table: table) }, rail: rail,
                             sendClass: .content, lift: lift)
        let left = LV2Fit.fitHard(LV2Fit.ordered(trial), table: table).main
        var out: [LV2Group] = []
        for (original, fit) in zip(groups, fitted) {
            let remaining = left.first { $0.tag == original.tag }?.blocks ?? []
            var kept: [LV2Block] = []
            // The fitter only removes rows: match what is left back to the rows, in order.
            for (i, block) in fit.blocks.enumerated() where kept.count < remaining.count && remaining[kept.count] == block {
                var row = original.blocks[i]
                if case .row(var line) = row {
                    line.drop = .never
                    row = .row(line)
                }
                kept.append(row)
            }
            if !kept.isEmpty { out.append(LV2Group(original.tag, original.placement, drop: original.drop, kept)) }
        }
        return out
    }
}
