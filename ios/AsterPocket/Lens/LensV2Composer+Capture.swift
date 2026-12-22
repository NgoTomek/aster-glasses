// Wave 2 capture C5 (docs/wave2/capture-design.md §2.4 with its Critique M15): the Lens v2 "capture" screen.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests and by the macOS lens preview tool).
//
// One decision per card, no optional context groups (Jarvis balance, AGENTS.md 2 Oct):
// - one event (Add, Added, Removed, Adds when you unlock): the label above ("Add to calendar?", with the Saved card's
//   checkmarkCircle once it is in); the compact hero ("Sat 31 Oct · 10:00–18:00": a heading when it fits one heading
//   line, else body, never cut or dropped) and the title (body, two lines; one while walking); Still, the target calendar
//   (only with more than one writable) and the place (Add only) as meta rows, each only while the frame stays within the
//   comfort numbers; the notice as the footer, never dropped (M15: body size in Still when the hero is a heading, since a
//   frame holds two body texts at most; else meta). Walking keeps the label, the hero, a one-line title and the notice
//   (the plan's testHeroNeverDroppedOrCut) and leaves the place and the target to the phone: the title above the hero, so
//   the hero sits nearest the rail with only its notice under it, in its group; a hero that would leave no room for them
//   all gives way to a shorter whole form (`CaptureCard.Item.walking`: "Sat 31 Oct · 10:00"), never the label
//   (`captureWalkingGroups`);
// - the pick card and several events: the label, then one row per event (the mark 1 / 2 / 3 on the pick card, the date as
//   the lead and the time trailing, both never cut; the title is what is cut), the first two never dropped; "+N more on
//   your phone" and the hint ("Pinch 1 or 2 · say 3 or “all”") are details;
// - reading: "Reading the date" as the plate line (the progress screen's look), with "● ○ since 14:02" above it.
// The strip keeps the weather and the tasks and skips the next event (the card is an event). W2-RAIL (the Wave 2
// schedule's convention, as the leave and calendar screens): which droppable rows stay is decided once with the tallest
// rail the card can get (the stacked one: every two-button rail is stacked in v2) and with what `compose` adds after the
// screen and never drops (the REC line, else one note row: `leaveNoteRow`), and the rows kept are never dropped after. So
// Listening · Add · Cancel, Mic off · Add · Cancel, Speaking · Stop and the note changing with the voice state never re-lay
// the card out.

import Foundation

extension LensV2Composer {
    static func capture(_ card: CaptureCard, _ f: LensFrame, _ c: LensV2Context, _ d: inout Draft,
                        table: LensWidthTable = LensWidthTable.current) {
        d.screen = "capture"
        d.sendClass = .content
        d.stripSkip.insert("event")
        d.routeNoteDrops = true
        let tallest = LV2Rail(rail: f.rail ?? LensFrames.listeningRail, stacked: true)
        let fixed = captureFixedGroups(f, c)
        let groups: [LV2Group]
        switch card.stage {
        case .reading:
            groups = captureReadingGroups(card)
        case .choose:
            groups = captureRowGroups(card)
        case .confirm, .added, .removed, .deferred:
            groups = card.items.count == 1
                ? captureEventGroups(card, mode: c.mode, fixed: fixed, rail: tallest, lift: d.lift, table: table)
                : captureRowGroups(card)
        }
        for g in leaveKept(groups, with: fixed, mode: c.mode, rail: tallest, lift: d.lift, table: table) { d.add(g) }
    }

    /// What `compose` adds after this screen and never drops, the same whichever rail and note the voice state gives the
    /// card now: the REC line, else one note row (`leaveNoteRow`, the rule the leave card's rows are chosen with).
    static func captureFixedGroups(_ f: LensFrame, _ c: LensV2Context) -> [LV2Group] {
        agendaFixedGroups(f, c, row: leaveNoteRow(f, c)).compactMap { g -> LV2Group? in
            let kept = g.blocks.filter { $0.line.map { $0.drop == .never } ?? true }
            return kept.isEmpty ? nil : LV2Group(g.tag, g.placement, drop: g.drop, kept)
        }
    }

    static func captureLabel(_ card: CaptureCard, drop: LV2Drop) -> LV2Group {
        LV2Group("label", .above, [.r(.ms(card.label), glyph(card.labelGlyph), align: .center, drop: drop)])
    }

    /// One event: the label, the hero and the title, Still's detail rows (comfort only), the notice.
    static func captureEventGroups(_ card: CaptureCard, mode: LV2Mode, fixed: [LV2Group], rail: LV2Rail, lift: Double,
                                   table: LensWidthTable) -> [LV2Group] {
        guard let item = card.items.first else { return [captureLabel(card, drop: .never)] }
        if mode == .moving { return captureWalkingGroups(card, item, fixed: fixed, rail: rail, lift: lift, table: table) }
        let hero = adaptiveRow(item.hero, heroForms, table: table)
        let heroIsHeading = hero.line?.main.style == .heading
        var groups = [captureLabel(card, drop: .never),
                      LV2Group("hero", .hero, [hero, .r(.b(item.title), lines: 2, align: .center)])]
        if let notice = card.notice {
            let text: LV2Text = heroIsHeading ? .b(notice) : .m(notice)
            groups.append(LV2Group("notice", .footer, [.r(text, .info, lines: 2, align: .center)]))
        }
        // Still: the target calendar first (M15: where it goes), then the place, each kept only while the frame stays
        // comfortable with the tallest rail and the fixed rows; shown place first.
        let place = card.stage == .confirm ? item.detail.map { LV2Block.r(.ms($0), align: .center, drop: .detail) } : nil
        let target = card.target.map { LV2Block.r(.ms($0), align: .center, drop: .detail) }
        var showPlace = false
        var showTarget = false
        func details() -> [LV2Block] { [showPlace ? place : nil, showTarget ? target : nil].compactMap { $0 } }
        func comfortable() -> Bool {
            agendaComfortable(groups + [LV2Group("details", .below, details())] + fixed, mode: mode, rail: rail, lift: lift,
                              table: table)
        }
        if target != nil {
            showTarget = true
            showTarget = comfortable()
        }
        if place != nil {
            showPlace = true
            showPlace = comfortable()
        }
        if !details().isEmpty { groups.append(LV2Group("details", .below, details())) }
        return groups
    }

    /// The whole hero's forms: a heading when it fits one heading line, else body on one line, else two.
    static let heroForms = [ValueForm(.heading, 1), ValueForm(.body, 1), ValueForm(.body, 2)]

    /// Walking (critique M15 with the plan's testHeroNeverDroppedOrCut: the label, the hero, a one-line title and the notice;
    /// c5c6 skeptic, should-fix 1): all four stay, and the place and the target are left to the phone. The title goes above
    /// the hero, so the hero sits nearest the rail, with only the notice that qualifies it under it, in its group (one group
    /// gap less: what leaves the label room on a hedged card at the Middle lens position under the stacked rail and a note).
    /// The hero takes the first of these with which all of that fits with the tallest rail and the fixed rows: the whole
    /// hero in its forms (`heroForms`), then each shorter whole form (`CaptureCard.Item.walking`) as a heading, else body,
    /// on one line. Only if none fits (a calibrated table narrower than the conservative one) does the label go, the
    /// fitter's own order deciding once: it is then the card's one droppable row.
    static func captureWalkingGroups(_ card: CaptureCard, _ item: CaptureCard.Item, fixed: [LV2Group], rail: LV2Rail,
                                     lift: Double, table: LensWidthTable) -> [LV2Group] {
        let title: LV2Block = .r(.b(item.title), lines: 1, align: .center)
        let notice: [LV2Block] = card.notice.map { [.r(.m($0), .info, lines: 2, align: .center)] } ?? []
        func groups(_ hero: LV2Block, label: LV2Drop) -> [LV2Group] {
            [captureLabel(card, drop: label), LV2Group("hero", .hero, [title, hero] + notice)]
        }
        let shorter = [ValueForm(.heading, 1), ValueForm(.body, 1)]
        let tries = heroForms.map { (item.hero, $0) } + item.walking.flatMap { text in shorter.map { (text, $0) } }
        for (text, form) in tries {
            let hero = adaptiveRow(text, [form], table: table)
            guard let line = hero.line, LV2Measure.lines(line, in: LV2.inner, table: table) <= form.lines else { continue }
            let kept = groups(hero, label: .never)
            if captureWalkingFits(kept + fixed, rail: rail, lift: lift, table: table) { return kept }
        }
        return groups(adaptiveRow(item.hero, heroForms, table: table), label: .detail)
    }

    /// The walking trial frame (the tallest rail, the fixed rows, no strip: the fitter drops the strip first) is under every
    /// ceiling with nothing dropped.
    static func captureWalkingFits(_ groups: [LV2Group], rail: LV2Rail, lift: Double, table: LensWidthTable) -> Bool {
        let trial = LV2Frame(screen: "capture", mode: .moving, strip: [],
                             main: groups.map { LV2Fit.fitText($0, mode: .moving, table: table) }, rail: rail,
                             sendClass: .content, lift: lift)
        return !LV2Check.run(LV2Fit.ordered(trial), table: table).overflow
    }

    /// The pick card, and several events added, removed or waiting for the unlock: one row per event.
    static func captureRowGroups(_ card: CaptureCard) -> [LV2Group] {
        let marks = card.stage == .choose
        var rows: [LV2Block] = card.items.enumerated().map { i, item in
            .r(.m(item.title), mark: marks ? "\(i + 1)" : nil, lead: .m(item.date), trailing: item.start.map { .m($0) },
               drop: i < 2 ? .never : .detail)
        }
        if let more = card.moreRow { rows.append(.r(.ms(more), drop: .detail)) }
        var groups = [captureLabel(card, drop: .never), LV2Group("rows", .hero, rows)]
        if let hint = card.pickHint { groups.append(LV2Group("hint", .below, [.r(.ms(hint), align: .center, drop: .detail)])) }
        if let target = card.target {
            groups.append(LV2Group("details", .below, [.r(.ms(target), align: .center, drop: .detail)]))
        }
        return groups
    }

    /// The read is running: the progress screen's look, with the ask's time.
    static func captureReadingGroups(_ card: CaptureCard) -> [LV2Group] {
        var groups: [LV2Group] = []
        if let since = card.since {
            groups.append(LV2Group("steps", .above, [.r(.ms(progressMarks(done: 0)), trailing: .ms(since), drop: .detail)]))
        }
        groups.append(LV2Group("current", .hero, [.r(.b(card.label), .triangleRight, plate: true, lines: 2)]))
        return groups
    }
}
