// Lens v2 composer: one v1 `LensFrame` (what the state model chose) + `LensV2Context` -> one `LV2Frame`
// (design/lens-v2/LENS_V2_SPEC.md §8, adjusted by AGENTS.md "Lens v2 balance", founder 2 Oct).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// Jarvis layout, every screen:
// - the HERO (the answer, the current step, the newest caption, the error) is prominent: heading or body,
//   centred when it is a short value or title, and it is never dropped;
// - supporting details sit around it: a quiet label above, facts / steps / sources below;
// - context (today, recent, other tasks, kept results) is OPTIONAL: added only while a Still frame is below
//   the fill target and stays comfortable (LV2Fit), so the lens is used but never crammed;
// - the strip (weather, next event, tasks) is thin and secondary; the rail is v1's, unchanged.
//
// Which frame and when is still the v1 state model's job (LensFrameDeriver), so mic truth (T2), Stop (T4)
// and the repaint governor's rules are untouched. Setup frames (pairing, the nonce test) and Lens ruler
// pages have no v2 form (nil): they stay v1.
//
// Patch M2 (package V):
// - V5 no globe anywhere on the lens (audit-images F10, lens L7: it read as "the Wikipedia picture"): source
//   rows, the Sources screen and the picture's source line are plain meta text; a running task's mark is ▶;
// - V10 `allowedOptional`: the controller freezes a card's optional groups once it went up (no re-layout);
// - V11 the resting screen is never empty: the last answer with its time, else the time;
// - V12 `kept`: a card that was not seen yet sits in a "Kept" row below the current screen.
//
// Patch M4 (package L, docs/visuals-m4/SPEC.md; AGENTS.md "Visuals, not captions"):
// - the working state names the task (its label or the tool verb), never the query: no `ask` row; done phases are
//   marks with an absolute "since" time; grouped searches' partial rows land under the banner (SPEC §5);
// - the `tasks` group shows only RUNNING tasks on answer and listening screens: a done task never repeats its query;
// - new layouts: `points` (title + 2-4 rows, source "Aster"), `place`, `score` (a `.fact` whose visual is `.score`: one
//   heading-style line), and the full-screen / zoom picture views (the whole MAIN box, no caption or source);
// - rows are measured with the active width table: the label is shortened before any value is cut (SPEC §3.3);
// - the resting "Last answer" hero shows only while it is fresh (60 s, SPEC §3.1 rule 3); else the dashboard;
// - the Kept row shows the kept card's hero value ("Kept · £4.05", SPEC §3.7 S4).

import Foundation

enum LensV2Composer {
    /// The v2 frame for `f`, or nil when `f` stays a v1 frame (no rail, setup frames, ruler pages).
    static func compose(_ f: LensFrame, _ c: LensV2Context, table: LensWidthTable = LensWidthTable.current,
                        allowedOptional: Set<String>? = nil, kept: (text: String, at: Date)? = nil) -> LV2Frame? {
        guard let rail = f.rail, LensRuler.page(of: f.id) == nil else { return nil }
        switch f.content {
        case .nonceTest?, .pairingCode?, .pairingApprove?: return nil
        default: break
        }
        var d = Draft(mode: c.mode)
        d.lift = max(0, f.lift)
        let v2rail = LV2Rail(rail: rail, stacked: f.stackedRail || rail.secondary != nil,
                             labels: LensChoices.buttonLabels(for: f))
        if f.id == LensFrames.workingCardId || f.content.map(isWorking) == true {
            progress(f, c, &d)
        } else if let content = f.content {
            card(content, f, c, &d)
        } else {
            resting(f, c, &d, kept: kept?.text)
        }
        recording(f, c, &d)
        // Patch M2 review: one answer takes one row: no Kept row repeating the resting hero.
        if let kept, d.screen != "recording", kept.text != d.heroText { d.add(keptGroup(kept.text, at: kept.at, c)) }
        note(f, &d)
        if let allowedOptional { d.optional.removeAll { !allowedOptional.contains($0.tag) } }
        let strip = stripItems(c, skip: d.stripSkip)
        return LV2Fit.layout(screen: d.screen, mode: c.mode, strip: strip, required: d.required, optional: d.optional,
                             rail: v2rail, sendClass: d.sendClass, lift: d.lift, table: table)
    }

    /// The one-line "Recent" text for a card the wearer saw (nil = not listed: memory notes are private and
    /// stay out of the Recent list; app cards like progress, errors and pictures are not answers). Patch M4: the
    /// caller gates on the card's origin first (`LensMemoryGate`); `points` are the voice model's own words and are
    /// never listed.
    static func recentText(_ content: LensContent) -> String? {
        let text: String
        switch content {
        case .place(let place, _): text = place.name
        case .points, .pictureView: return nil
        // Wave 2 leave-now: a leave card is never an answer in Recent or the resting Last answer (its hero ticks).
        case .leave: return nil
        case .answer(let hero, _, _): text = hero
        case .figure(let value, let caption, _): text = caption + " " + value
        case .fact(let value, let label, _, _): text = label + " " + value
        case .compare(let topic, let rows, let pick, _):
            if let pick, rows.indices.contains(pick) { text = topic + ": " + rows[pick].label } else { text = topic }
        case .list(let topic, _, _): text = topic
        case .chart(let spec): text = spec.title + ": " + spec.takeaway
        case .step(_, _, let item): text = item.doText
        default: return nil
        }
        let t = text.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t
    }

    /// Patch M4 (SPEC §3.7 S4): the card's hero VALUE for the Kept row ("£4.05"), nil when it has none.
    static func heroValue(_ content: LensContent) -> String? {
        let text: String
        switch content {
        case .fact(let value, _, _, _): text = value
        case .figure(let value, _, _): text = value
        case .answer(let hero, _, _): text = hero
        case .compare(let topic, let rows, let pick, _):
            if let pick, rows.indices.contains(pick) { text = rows[pick].label + " " + rows[pick].value } else { text = topic }
        case .list(let topic, _, _): text = topic
        case .chart(let spec): text = spec.takeaway
        case .place(let place, _): text = place.name
        case .picture(let caption, _, _, _, _): text = caption
        // Wave 2 leave-now: the absolute time ("Kept · Leave 09:41"), never the relative hero.
        case .leave(let l): text = l.leaveClock.map { "Leave " + $0 } ?? l.hero
        default: return nil
        }
        let t = text.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t
    }

    // MARK: Draft

    struct Draft {
        var mode: LV2Mode
        var screen = "resting"
        var required: [LV2Group] = []
        var optional: [LV2Group] = []
        var sendClass: LV2SendClass = .content
        /// Strip items already shown as content (never twice on one frame).
        var stripSkip: Set<String> = []
        /// Settings › Lens position (v1 `LensFrame.lift`): the layout sits this much higher.
        var lift: Double = 0
        /// The resting screen already drew the Caption Aster note as the newest caption.
        var captionShown = false
        /// Patch M2 review: the answer text the resting hero shows (never repeated in Recent or Kept).
        var heroText: String?
        /// Review section 6 (lens-glasses#1): the calendar screen lets the route qualifier note drop (`note`).
        var routeNoteDrops = false

        mutating func add(_ g: LV2Group) { if !g.blocks.isEmpty { required.append(g) } }
        mutating func offer(_ g: LV2Group) { if !g.blocks.isEmpty { optional.append(g) } }
    }

    /// Patch M2 V12: the card that was kept (not seen yet) as one row below the screen; the first to go when
    /// the frame is full. "show that again" brings it back.
    static func keptGroup(_ text: String, at: Date, _ c: LensV2Context) -> LV2Group {
        LV2Group("kept", .below, drop: .context, [.r(.ms(text), .arrowULeft, lead: .ms("Kept"), trailing: .ms(c.clock(at)),
                                                     drop: .old)])
    }

    /// Patch M2 V5: the lens glyph for a model / app glyph; the web globe is never drawn (a source is plain text).
    static func glyph(_ g: LensGlyph?) -> LV2Glyph? {
        guard let g, g != .globeWesternHemisphere else { return nil }
        return LV2Glyph.from(g)
    }

    /// Patch M2 V5: a task line's mark: the globe of a running web task becomes ▶ (the progress mark).
    static func taskGlyph(_ g: LensGlyph) -> LV2Glyph {
        g == .globeWesternHemisphere ? .triangleRight : LV2Glyph.from(g)
    }

    private static func isWorking(_ c: LensContent) -> Bool {
        if case .working = c { return true }
        return false
    }

    // MARK: Resting frames: conversation captions, else the idle dashboard (spec §8.1, §8.2, §8.12)

    static func resting(_ f: LensFrame, _ c: LensV2Context, _ d: inout Draft, kept: String? = nil) {
        let word = f.rail?.word ?? .listening
        let captionNote = f.note?.channel == .caption ? f.note?.text : nil
        // Spec §8.1 / §8.2: idle (Mic off) is the dashboard, and the listening screen shows the conversation
        // only while it is fresh; stale lines never replace the dashboard.
        var lines = word == .micOff ? [] : freshCaptions(c)
        if let live = captionNote, lines.last?.text != live {
            // Caption Aster (§12): the line being spoken is the newest caption.
            lines.append(LensCaptionLine(speaker: .aster, text: live))
        }
        if !lines.isEmpty {
            d.screen = "captions"
            d.sendClass = .liveText
            d.captionShown = captionNote != nil
            d.add(captionGroup(lines, mode: c.mode))
        } else {
            d.screen = word == .micOff ? "idle" : "listening"
            d.sendClass = .ambient
            if let hero = dashboardHero(c) {
                d.add(hero.group)
                d.stripSkip.insert(hero.skip)
            } else {
                // Patch M2 V11 (audit-lens-ui L6: 2 min of frames with 0 characters but the rail): never an empty
                // resting screen. The last answer with the time it was given, else a static invitation.
                d.add(lastAnswerHero(c))
                d.heroText = freshLast(c)?.text
            }
        }
        d.offer(todayGroup(c, skipNext: d.stripSkip.contains("event"), daySummary: c.daySummary))
        d.offer(tasksGroup(c, limit: 2))
        // Patch M2 review: the hero's answer and the Kept card are not listed again under Recent.
        d.offer(recentGroup(c, excludingAll: Set([d.heroText, kept].compactMap { $0 })))
    }

    /// How long a finalised caption stays on the resting screens (spec §8.2: the conversation, not a log).
    /// Evaluated when a frame is composed; nothing ticks.
    static let captionFreshSeconds: Double = 45

    /// Captions finalised within `captionFreshSeconds` (lines with no time, as in the samples, count as fresh).
    /// The whole group goes together once the newest line is stale, so older lines never outlive it.
    static func freshCaptions(_ c: LensV2Context) -> [LensCaptionLine] {
        guard let newest = c.captions.last else { return [] }
        if let at = newest.at, c.now - at > captionFreshSeconds { return [] }
        return c.captions.filter { l in l.at.map { c.now - $0 <= captionFreshSeconds } ?? true }
    }

    /// Newest caption in body (<= 2 lines, never dropped), older ones in meta secondary above it, oldest
    /// dropped first. Speaker labels as the lead ("You", "Aster").
    static func captionGroup(_ lines: [LensCaptionLine], mode: LV2Mode) -> LV2Group {
        let shown = Array(lines.suffix(mode == .still ? 4 : 2))
        var blocks: [LV2Block] = []
        for (i, l) in shown.enumerated() {
            let speaker = l.speaker == .you ? "You" : "Aster"
            if i == shown.count - 1 {
                blocks.append(.r(.b(l.text), lead: .bs(speaker), lines: 2))
            } else {
                blocks.append(.r(.ms(l.text), lead: .ms(speaker), drop: .old))
            }
        }
        return LV2Group("captions", .hero, blocks)
    }

    /// Idle hero: the next event when it is today, else the weather; nothing when neither is known.
    ///
    /// Patch M5 (docs/memory-import-m5/SPEC.md §5.3, owner R): "Now" only during the first 10 minutes of a running
    /// event, then the hero is the next one (the running one stays in Today as "Now · until 13:00"); the TIME leads in
    /// heading style ("12:00", hedged "12:00?"), the title has its own body row on up to 2 lines (the reader's
    /// `shortTitle` when the title does not fit two lines under the ACTIVE width table), and the room is a meta row
    /// (a room a later note changed already reads "1.12?"). No source suffix in the hero.
    static func dashboardHero(_ c: LensV2Context, table: LensWidthTable = LensWidthTable.current) -> (group: LV2Group, skip: String)? {
        if let (e, isNow) = heroEvent(c) {
            var blocks: [LV2Block] = [.r(.ms(isNow ? "Now" : "Next"), align: .center)]
            blocks.append(.r(.h(c.eventClock(e, hedged: e.hedged)), neverCut: true, align: .center))
            blocks.append(.r(.b(heroTitle(e, table: table)), lines: 2, align: .center))
            if let loc = e.location, !loc.isEmpty { blocks.append(.r(.ms(loc), align: .center, drop: .detail)) }
            return (LV2Group("next", .hero, blocks), "event")
        }
        if let w = c.weather {
            var blocks: [LV2Block] = [.r(.h(w.temperature), neverCut: true, align: .center)]
            blocks.append(.r(.m(w.condition), align: .center))
            if let o = w.outlook, !o.isEmpty { blocks.append(.r(.ms(o), align: .center, drop: .detail)) }
            return (LV2Group("weather", .hero, blocks), "weather")
        }
        return nil
    }

    /// Patch M5: how long a running event stays the "Now" hero (SPEC §5.3).
    static let nowHeroSeconds: Double = 600

    /// Patch M5: the hero's event: a running one during its first 10 minutes ("Now"), else the next to start ("Next").
    static func heroEvent(_ c: LensV2Context) -> (event: LV2Event, isNow: Bool)? {
        let now = c.wallNow
        let live = c.events.filter { !$0.allDay && ($0.end ?? $0.start.addingTimeInterval(1800)) > now }
        if let running = live.first(where: { $0.start <= now }), now.timeIntervalSince(running.start) < nowHeroSeconds {
            return (running, true)
        }
        if let next = live.first(where: { $0.start > now }) { return (next, false) }
        return nil
    }

    /// Patch M5: the full title when it wraps into two body lines across the lens, else the reader's short title.
    static func heroTitle(_ e: LV2Event, table: LensWidthTable) -> String {
        guard let short = e.shortTitle, !short.isEmpty, !fitsLines(e.title, .body, lines: 2, width: LV2.inner, table: table)
        else { return e.title }
        return short
    }

    /// Greedy word wrap of `text` in `style` within `lines` rows of `width` (the active table's margin applied).
    static func fitsLines(_ text: String, _ style: LensTextStyle, lines: Int, width: Double, table: LensWidthTable) -> Bool {
        var used = 1
        var current = ""
        for word in text.split(whereSeparator: \.isWhitespace).map(String.init) {
            let candidate = current.isEmpty ? word : current + " " + word
            if table.fits(candidate, style, in: width) { current = candidate; continue }
            guard table.fits(word, style, in: width) else { return false }
            used += 1
            current = word
            if used > lines { return false }
        }
        return true
    }

    /// Patch M2 V11: "Last answer · 14:42" over the newest Recent text. Absolute times only: nothing ticks (spec §7
    /// rule 2). Patch M2 review: before the first answer the hero is a static invitation, never the current time
    /// (nothing repaints a resting frame by default, so a clock went minutes stale).
    static let restingInvitation = "Ask me anything"

    /// Patch M4 (SPEC §3.1 rule 3): the last answer is the resting hero only while it is fresh; an older answer is an
    /// old unrelated fact, so the invitation (or the dashboard above) takes its place.
    static func freshLast(_ c: LensV2Context) -> LV2Recent? {
        guard let last = c.recent.last, c.wallNow.timeIntervalSince(last.at) <= LensStaleness.freshSeconds else { return nil }
        return last
    }

    /// Patch M4 review fix: when `frame` (composed from `c`) shows the fresh last answer as its resting hero, the
    /// wall time it turns stale (the caller recomposes then); nil otherwise.
    static func lastAnswerExpiry(_ frame: LV2Frame, _ c: LensV2Context) -> Date? {
        guard let last = freshLast(c), frame.main.contains(where: { $0.tag == "last" }) else { return nil }
        return last.at.addingTimeInterval(LensStaleness.freshSeconds)
    }

    static func lastAnswerHero(_ c: LensV2Context) -> LV2Group {
        if let last = freshLast(c) {
            return LV2Group("last", .hero, [.r(.ms("Last answer · " + c.clock(last.at)), align: .center),
                                            .r(.b(last.text), lines: 2, align: .center)])
        }
        return LV2Group("last", .hero, [.r(.b(restingInvitation), neverCut: true, align: .center)])
    }

    /// Today (3 rows) from the merged, ranked list. Patch M5 (SPEC §5.3, owner R): the hero's event is skipped (it may be
    /// the second one after a running class); a running event past its "Now" minutes reads "Now · until 13:00"; hedged
    /// times read "12:00?"; timetable rows carry "timetable" only in the expanded (Still) group, never in the hero.
    /// `daySummary`: the first dashboard of the day adds "Today · 3 classes · ends 17:00" and "Free 11:00-14:00" (the
    /// caller builds it with `UpcomingPlan.dashboard` when `LensDaySummaryGate.isDue`, and marks the gate after
    /// `lensSendOK` when `LensDaySummary.shown` holds for the sent frame).
    static func todayGroup(_ c: LensV2Context, skipNext: Bool, daySummary: LensDaySummary? = nil) -> LV2Group {
        let now = c.wallNow
        let all = c.events.filter { !$0.allDay && ($0.end ?? $0.start.addingTimeInterval(1800)) > now }
        var events = all
        if skipNext, let hero = heroEvent(c), let i = events.firstIndex(of: hero.event) { events.remove(at: i) }
        let rows = events.prefix(3).map { e -> LV2Block in
            let time = c.eventClock(e, hedged: e.hedged)
            if e.start <= now, now.timeIntervalSince(e.start) >= nowHeroSeconds {
                let until = e.end.map { "Now · until " + c.clock($0) } ?? "Now"
                return .r(.m(e.title), .calendar, lead: .ms(until), drop: .old)
            }
            let suffix: LV2Text? = c.mode == .still && e.source == .timetable ? .ms("timetable") : nil
            return .r(.m(e.title), .calendar, lead: .ms(time), trailing: suffix, drop: .old)
        }
        var head: [LV2Block] = [.r(.ms("Today"))]
        var summarised = false
        if let summary = daySummary {
            head = [.r(.ms("Today · " + summary.header))]
            if let free = summary.freeLine { head.append(.r(.ms(free), drop: .detail)) }
            summarised = true
        }
        guard !rows.isEmpty || summarised else { return LV2Group("today", .below, drop: .context, []) }
        return LV2Group("today", .below, drop: .context, head + rows)
    }

    /// Earlier answers, newest first; never the card that is on the lens now.
    static func recentGroup(_ c: LensV2Context, excluding current: String?) -> LV2Group {
        recentGroup(c, excludingAll: Set([current].compactMap { $0 }))
    }

    /// Patch M2 review: Recent without any of `texts` (the resting hero's answer, the Kept card).
    static func recentGroup(_ c: LensV2Context, excludingAll texts: Set<String>) -> LV2Group {
        let rows = c.recent.filter { !texts.contains($0.text) }.suffix(3).reversed().map { r -> LV2Block in
            .r(.ms(r.text), .arrowULeft, trailing: .ms(c.clock(r.at)), drop: .old)
        }
        guard !rows.isEmpty else { return LV2Group("recent", .below, drop: .context, []) }
        return LV2Group("recent", .below, drop: .context, [.r(.ms("Recent"))] + rows)
    }

    // MARK: Tasks (Build B board) with absolute times (spec §8.10)

    static func taskRow(_ t: TaskItem, _ c: LensV2Context) -> LV2Block {
        let title = TaskCopy.title(t)
        let glyph = taskGlyph(TaskCopy.glyph(t))
        let tail: String
        switch t.state {
        case .running:
            switch t.hint {
            case .stillChecking: tail = "still checking"
            case .writingNotes: tail = "writing notes"
            // Wave 2 cloud bridge (design §5.3): a machine job's own tail ("£84 so far") when the coordinator set one.
            default: tail = (t.kind == .job ? t.detail : nil) ?? "since " + c.clock(mono: t.startedAt)
            }
        case .done: tail = "done " + c.clock(mono: t.finishedAt ?? t.startedAt)
        case .failed(let code, _): tail = TaskCopy.failureWords(code).lowercased()
        case .cancelled: tail = "cancelled"
        }
        return .r(.m(title), glyph, trailing: .ms(tail))
    }

    /// Patch M4 (SPEC §3.7 W4): only RUNNING tasks, and only while they run: a done task never repeats its title on an
    /// answer, listening or progress screen (the Activity panel still lists every task).
    static func tasksGroup(_ c: LensV2Context, limit: Int, excluding: String? = nil) -> LV2Group {
        let items = TaskCopy.ordered(c.tasks).filter { $0.id != excluding && $0.isRunning }
        guard !items.isEmpty else { return LV2Group("tasks", .below, drop: .context, []) }
        var rows = items.prefix(limit).map { taskRow($0, c) }
        if items.count > limit { rows.append(.r(.ms("+\(items.count - limit) more"), drop: .detail)) }
        return LV2Group("tasks", .below, drop: .context, rows)
    }

    // MARK: Live progress: A2 phases + the Build B board (spec §8.3)

    static func progress(_ f: LensFrame, _ c: LensV2Context, _ d: inout Draft) {
        d.screen = "progress"
        d.sendClass = .panel
        // Patch M4: the work slot's own words when known (the v1 banner text was cut for the v1 plate's one row; the v2
        // banner wraps to 2 lines, so "Searching · Pret prices" stays whole).
        let current: String
        switch f.content {
        case .working(let text)?: current = c.work.map { $0.bannerText } ?? text
        default: current = c.work?.bannerText ?? "Working"
        }
        // Patch M4 (SPEC §5, §3.7 W3): no `ask` row (it was the query with a speech bubble). The steps so far are marks
        // ("● ● ○") with the absolute start time, then the earlier phases' own words (labels, never the query).
        var above: [LV2Block] = []
        if let w = c.work {
            let done = c.phaseLog.dropLast().filter { $0.text != current }
            above.append(.r(.ms(progressMarks(done: done.count)), trailing: .ms("since " + c.clock(mono: w.since)), drop: .detail))
            for p in done.suffix(2) {
                above.append(.r(.ms(p.text), .checkmark, trailing: .ms(c.clock(mono: p.at)), drop: .old))
            }
        }
        if !above.isEmpty { d.add(LV2Group("steps", .above, above)) }
        d.add(LV2Group("current", .hero, [.r(.b(current), .triangleRight, plate: true, lines: 2)]))
        let soFar = c.work?.soFar ?? []
        let partial = c.work?.partialRows ?? []
        if !partial.isEmpty {
            // Partial results (SPEC §5): one sibling's row under the banner as it lands; label shortened, value intact.
            let rows = fitRows(Array(partial.prefix(VisualLimits.pointsMaxRows)))
            d.add(LV2Group("partial", .below, rows.enumerated().map { i, r in rowBlock(r, drop: i == 0 ? .never : .detail) }))
        } else if !soFar.isEmpty {
            d.add(LV2Group("sofar", .below, [.r(.ms(ProgressCopy.soFarHeading))] + soFar.prefix(3).map { .r(.m($0), lines: 2, drop: .detail) }))
        } else if case .answer(_, let lines, _)? = f.content, !lines.isEmpty {
            d.add(LV2Group("sofar", .below, [.r(.ms(ProgressCopy.soFarHeading))] + lines.map { .r(.m($0), lines: 2, drop: .detail) }))
        }
        d.offer(tasksGroup(c, limit: 2, excluding: c.work?.taskId))
        d.stripSkip.insert("tasks")
    }

    /// "● ● ○": one filled mark per phase done plus the current one, and an open mark for what is still to come.
    static func progressMarks(done: Int) -> String {
        Array(repeating: "\u{25CF}", count: min(4, done + 1)).joined(separator: " ") + " \u{25CB}"
    }

    // MARK: Cards

    static func card(_ content: LensContent, _ f: LensFrame, _ c: LensV2Context, _ d: inout Draft) {
        d.sendClass = .content
        switch content {
        case .points(let title, let rows):
            points(title: title, rows: rows, c, &d)
        case .place(let place, let prov):
            self.place(place, prov: prov, c, &d)
        case .pictureView(let view, let image):
            pictureView(view, key: image.key, c, &d)
        case .fact(let value, let label, let prov, nil) where c.cardVisual == .score:
            score(value: value, label: label, prov: prov, c, &d)
        case .answer(let hero, let lines, let prov):
            d.screen = "answer"
            d.add(LV2Group("hero", .hero, [heroRow(hero)]))
            var below: [LV2Block] = lines.enumerated().map { i, l in .r(.m(l), lines: 2, align: .center, drop: i == 0 ? .never : .detail) }
            if let p = prov { below.append(provRow(p)) }
            d.add(LV2Group("details", .below, below))
            d.offer(sourcesGroup(c, excludingFirst: prov?.text))
            d.offer(tasksGroup(c, limit: 2))
            d.offer(recentGroup(c, excluding: recentText(content)))
        case .figure(let value, let caption, let prov):
            d.screen = "answer"
            d.add(LV2Group("label", .above, [.r(.ms(caption), align: .center)]))
            d.add(LV2Group("hero", .hero, [.r(.h(value), neverCut: true, align: .center)]))
            d.add(LV2Group("source", .below, [provRow(prov)]))
            d.offer(sourcesGroup(c, excludingFirst: prov.text))
            d.offer(tasksGroup(c, limit: 2))
        case .fact(let value, let label, let prov, let image):
            d.screen = "answer"
            let heroBlocks: [LV2Block] = [.r(.ms(label), align: .center), .r(.h(value), neverCut: true, align: .center)]
            let src: [LV2Block] = prov.map { [provRow($0)] } ?? []
            if let image, photoAllowed(image.key, c) {
                d.screen = "answer_picture"
                d.sendClass = .image
                let beside: [LV2Block] = [.r(.ms(label)), .r(.h(value), neverCut: true)] + src
                d.add(LV2Group("hero", .hero, [.photo(LV2Photo(key: image.key, full: false, height: LV2.photoSide,
                                                               beside: beside, twin: heroBlocks + src))]))
            } else {
                d.add(LV2Group("hero", .hero, heroBlocks))
                d.add(LV2Group("source", .below, src))
            }
            d.offer(sourcesGroup(c, excludingFirst: prov?.text))
            d.offer(tasksGroup(c, limit: 2))
        case .compare(let topic, let rows, let pick, let prov):
            compare(topic: topic, rows: rows, pick: pick, prov: prov, c, &d)
        case .list(let topic, _, let items):
            list(topic: topic, current: items, c, &d)
        case .checklist(let current, let next, let done, let total):
            checklist(current: current, next: next, done: done, total: total, c, &d)
        case .step(let n, let of, let item):
            steps(n: n, of: of, item: item, c, &d)
        case .sources(let domains, let checkedAt):
            d.screen = "sources"
            d.add(LV2Group("label", .above, [.r(.ms("Sources · checked " + checkedAt))]))
            d.add(LV2Group("hero", .hero, domains.map { .r(.m($0)) }))
        case .memory(let header, let fact, let meta):
            memory(header: header, fact: fact, meta: meta, c, &d)
        case .chart(let spec):
            chart(spec, c, &d)
        case .working(let text):
            d.screen = "progress"
            d.add(LV2Group("current", .hero, [.r(.b(text), .triangleRight, plate: true)]))
        case .looking(let text):
            d.screen = "looking"
            d.add(LV2Group("hero", .hero, [.r(.b(text), .eye, align: .center)]))
            d.add(LV2Group("note", .below, [.r(.ms("One photo · glasses camera"), .info, align: .center, drop: .detail)]))
        case .problem(let glyph, let fact, let wayOut):
            error(glyph: glyph, fact: fact, wayOut: wayOut, rail: f.rail, c, &d)
        case .choices(let prompt, let options, let page):
            d.screen = "choices"
            d.add(LV2Group("hero", .hero, [.r(.b(prompt), lines: 2, align: .center)]))
            let onPage = Set([page * 2, page * 2 + 1])
            d.add(LV2Group("options", .below, options.enumerated().map { i, o in
                .r(onPage.contains(i) ? .m(o) : .ms(o), mark: "\(i + 1)", align: .center)
            }))
        case .activity(let lines):
            activity(lines, c, &d)
        case .picture(let caption, let source, let image, let index, let of):
            picture(caption: caption, source: source, key: image.key, index: index, of: of, c, &d)
        // Track cal (s1023): the calendar frame (LensV2Composer+Calendar.swift).
        case .agenda(let a):
            agenda(a, f, c, &d)
        // Wave 2 leave-now: the leave card (LensV2Composer+Leave.swift).
        case .leave(let l):
            leave(l, f, c, &d)
        // Wave 2 capture: the capture card (LensV2Composer+Capture.swift).
        case .capture(let card):
            capture(card, f, c, &d)
        case .nonceTest, .pairingCode, .pairingApprove:
            break
        }
    }

    /// The hero answer: a heading when it is a short value on one line, else body on <= 2 lines; centred.
    static func heroRow(_ text: String) -> LV2Block {
        let heading = LV2Line(main: .h(text), align: .center)
        if LV2Measure.lines(heading, in: LV2.inner) == 1 { return .row(heading) }
        // Patch M4 (SPEC §3.3): a definition (<= 54) takes 2 body lines on the calibrated table; when 2 body lines do
        // not hold it on the active table, 2 meta lines do before any text is cut.
        let body = LV2Line(main: .b(text), maxLines: 2, align: .center)
        if LV2Measure.lines(body, in: LV2.inner) <= 2 { return .row(body) }
        let meta = LV2Line(main: .m(text), maxLines: 2, align: .center)
        if LV2Measure.lines(meta, in: LV2.inner) <= 2 { return .row(meta) }
        return .row(body)
    }

    /// One form a never-cut value may take: its style, how many lines it may wrap to, and whether it keeps
    /// its glyph / plate.
    struct ValueForm {
        var style: LV2Style
        var lines: Int
        var decor = true
        init(_ style: LV2Style, _ lines: Int, decor: Bool = true) { self.style = style; self.lines = lines; self.decor = decor }
    }

    /// A never-cut value row (memory fact, chart takeaway, comparison pick) that adapts instead of failing
    /// the v2 check at the validator's maximum lengths: the first form whose text fits wins. When none
    /// fits, the last form is returned and the checker refuses the frame (v1 fallback, as before).
    static func adaptiveRow(_ text: String, _ forms: [ValueForm], glyph: LV2Glyph? = nil, filled: Bool = false,
                            plate: Bool = false, align: LV2Align = .center,
                            table: LensWidthTable = LensWidthTable.current) -> LV2Block {
        var last = LV2Line(main: LV2Text(text, .body, .primary), neverCut: true, align: align)
        for f in forms {
            let l = LV2Line(glyph: f.decor ? glyph : nil, filled: f.decor && filled, main: LV2Text(text, f.style, .primary),
                            plate: f.decor && plate, maxLines: f.lines, neverCut: true, align: align)
            if LV2Measure.lines(l, in: LV2.inner, table: table) <= f.lines { return .row(l) }
            last = l
        }
        return .row(last)
    }

    static func provRow(_ p: LensProvenance) -> LV2Block {
        .r(.ms(p.text), glyph(p.glyph), align: .center, drop: p.isMemoryDisclosure ? .never : .source)
    }

    /// The other sources of the latest search (the first is already the provenance row).
    static func sourcesGroup(_ c: LensV2Context, excludingFirst: String?) -> LV2Group {
        var domains: [String] = []
        for s in c.sources where !domains.contains(s.domain) && s.domain != excludingFirst { domains.append(s.domain) }
        guard !domains.isEmpty else { return LV2Group("sources", .below, drop: .context, []) }
        var text = "Also " + domains.prefix(2).joined(separator: ", ")
        if let at = c.sourcesCheckedAt { text += " · " + c.clock(at) }
        return LV2Group("sources", .below, drop: .context, [.r(.ms(text), align: .center, drop: .source)])
    }

    static func photoAllowed(_ key: String, _ c: LensV2Context) -> Bool {
        c.mode == .still && c.imagesAllowed && c.readyPictures.contains(key)
    }

    // MARK: Comparison (spec §8.5): the pick as the hero, the table below

    static func compare(topic: String, rows: [CompareRow], pick: Int?, prov: LensProvenance?, _ c: LensV2Context, _ d: inout Draft) {
        d.screen = "compare"
        if !topic.trimmingCharacters(in: .whitespaces).isEmpty {
            d.add(LV2Group("label", .above, [.r(.ms(topic), align: .center)]))
        }
        let shown = c.mode == .moving ? Array(rows.prefix(3)) : rows
        let labels = shown.enumerated().map { i, r in i == pick ? LV2Text.m(r.label) : .ms(r.label) }
        let values = shown.enumerated().map { i, r in i == pick ? LV2Text.m(r.value) : .ms(r.value) }
        let icons: [LV2Glyph?] = shown.indices.map { $0 == pick ? .star : nil }
        let cols = [LV2Column(nil, labels, icons: pick == nil ? [] : icons, grow: 1), LV2Column(nil, values)]
        let tableBlock: [LV2Block] = LV2Measure.tableFits(cols)
            ? [.table(cols)]
            : shown.enumerated().map { i, r in .r(i == pick ? .m(r.label) : .ms(r.label), trailing: i == pick ? .m(r.value) : .ms(r.value)) }
        if let pick, rows.indices.contains(pick) {
            let r = rows[pick]
            // The pick may wrap to 2 lines (LensBudget allows a 10-character label + 12-character value).
            d.add(LV2Group("hero", .hero, [adaptiveRow(r.label + " " + r.value, [ValueForm(.body, 1), ValueForm(.body, 2),
                                                                                  ValueForm(.meta, 2)],
                                                       glyph: .star, filled: true, plate: true)]))
            d.add(LV2Group("table", .below, tableBlock))
        } else {
            d.add(LV2Group("table", .hero, tableBlock))
        }
        if let prov { d.add(LV2Group("source", .below, [provRow(prov)])) }
        d.offer(tasksGroup(c, limit: 2))
    }

    // MARK: Lists, checklists and steps (spec §8.6, §8.6b)

    static func list(topic: String, current: [String], _ c: LensV2Context, _ d: inout Draft) {
        d.screen = "list"
        var items: [String] = []
        for p in c.cardPages { if case .list(_, _, let its) = p { items += its } }
        if items.isEmpty || c.mode == .moving { items = current }
        d.add(LV2Group("label", .above, [.r(.ms(topic + (items.count > 3 ? " · \(items.count)" : "")), align: .center)]))
        let currentSet = Set(current)
        let rows: [LV2Block] = items.enumerated().map { i, it in
            .r(currentSet.contains(it) ? .m(it) : .ms(it), mark: "\(i + 1)")
        }
        if rows.count > 5 {
            let half = (rows.count + 1) / 2
            d.add(LV2Group("items", .hero, [.panes([LV2Pane(1, Array(rows.prefix(half))), LV2Pane(1, Array(rows.dropFirst(half)))])]))
        } else {
            d.add(LV2Group("items", .hero, rows))
        }
    }

    static func checklist(current: String, next: String?, done: Int, total: Int, _ c: LensV2Context, _ d: inout Draft) {
        d.screen = "checklist"
        var items: [String] = []
        for p in c.cardPages { if case .checklist(let cur, _, _, _) = p { items.append(cur) } }
        let pos = items.firstIndex(of: current) ?? c.cardPosition
        d.add(LV2Group("label", .above, [.r(.ms("\(done) of \(total) done"), align: .center)]))
        if !items.isEmpty {
            let done = items.prefix(pos).suffix(c.mode == .still ? 3 : 1).map { LV2Block.r(.ms($0), .checkmark, drop: .old) }
            d.add(LV2Group("done", .above, done))
        }
        d.add(LV2Group("hero", .hero, [.r(.b(current), .triangleRight, plate: true, lines: 2)]))
        let upcoming = items.isEmpty ? (next.map { [$0] } ?? []) : Array(items.dropFirst(pos + 1))
        let shownUpcoming = upcoming.prefix(c.mode == .still ? 4 : 1)
        if !shownUpcoming.isEmpty {
            d.add(LV2Group("next", .below, shownUpcoming.enumerated().map { i, it in
                .r(.m(it), .plus, drop: i == 0 ? .never : .detail)
            }))
        }
    }

    static func steps(n: Int, of: Int, item: StepItem, _ c: LensV2Context, _ d: inout Draft) {
        d.screen = "steps"
        var all: [StepItem] = []
        for p in c.cardPages { if case .step(_, _, let it) = p { all.append(it) } }
        d.add(LV2Group("label", .above, [.r(.ms("Step \(n) of \(of)"), align: .center)]))
        if all.count >= n, n > 1 {
            let done = all.prefix(n - 1).enumerated().suffix(c.mode == .still ? 2 : 1).map { i, s in
                LV2Block.r(.ms(s.doText), .checkmark, lead: .ms("\(i + 1)"), drop: .old)
            }
            d.add(LV2Group("done", .above, Array(done)))
        }
        // Patch M4 (SPEC §3.3): a step (<= 52) keeps 2 lines: body when it fits, else meta; never cut while one fits.
        var rows: [LV2Block] = [stepRow(item.doText, n: n)]
        if let e = item.expect, !e.isEmpty { rows.append(.r(.ms(e), indent: true, drop: .detail)) }
        d.add(LV2Group("hero", .hero, rows))
        if all.count > n {
            let after = all.dropFirst(n).prefix(c.mode == .still ? 3 : 1)
            d.add(LV2Group("then", .below, after.enumerated().map { i, s in
                .r(i == 0 ? .m("Then: " + s.doText) : .ms(s.doText), lead: i == 0 ? nil : .ms("\(n + i + 1)"),
                   drop: i == 0 ? .never : .detail)
            }))
        }
    }

    static func stepRow(_ text: String, n: Int, table: LensWidthTable = LensWidthTable.current) -> LV2Block {
        for style in [LV2Style.body, .meta] {
            let l = LV2Line(mark: "\(n)", main: LV2Text(text, style, .primary), plate: true, maxLines: 2)
            if LV2Measure.lines(l, in: LV2.inner, table: table) <= 2 { return .row(l) }
        }
        return .r(.b(text), mark: "\(n)", plate: true, lines: 2)
    }

    // MARK: Memory peek (spec §8.8)

    static func memory(header: MemoryCardHeader, fact: String, meta: String?, _ c: LensV2Context, _ d: inout Draft) {
        d.screen = "memory"
        d.add(LV2Group("label", .above, [.r(.ms(header.text), glyph(header.glyph), align: .center)]))
        // A 78-character fact (LensBudget.fact) needs 4 body lines on the conservative width table.
        d.add(LV2Group("hero", .hero, [adaptiveRow(fact, [ValueForm(.body, 3), ValueForm(.body, 4), ValueForm(.meta, 4),
                                                          ValueForm(.meta, 5)])]))
        if let meta, !meta.isEmpty { d.add(LV2Group("meta", .below, [.r(.ms(meta), align: .center, drop: .source)])) }
        var others: [LV2Block] = []
        for p in c.cardPages {
            if case .memory(_, let f2, _) = p, f2 != fact { others.append(.r(.m(f2), .pencil, lines: 2, neverCut: true)) }
        }
        if !others.isEmpty { d.offer(LV2Group("related", .below, drop: .context, [.r(.ms("Also in your notes"))] + others.prefix(2))) }
    }

    // MARK: Chart as native rows (CHART_SPEC fallback, now dense)

    static func chart(_ spec: LensChartSpec, _ c: LensV2Context, _ d: inout Draft) {
        d.screen = "chart"
        d.add(LV2Group("label", .above, [.r(.ms(spec.title), align: .center)]))
        // A 20-character takeaway (LensChartLimits.takeaway) is 2 heading lines: step down to body instead.
        d.add(LV2Group("hero", .hero, [adaptiveRow(spec.takeaway, [ValueForm(.heading, 1), ValueForm(.body, 2),
                                                                   ValueForm(.meta, 2)])]))
        let limit = c.mode == .still ? 6 : 3
        var idx = Array(spec.series.indices)
        if idx.count > limit {
            let lo = max(0, min(spec.highlight - limit / 2, idx.count - limit))
            idx = Array(idx[lo..<(lo + limit)])
        }
        let labels = idx.map { spec.series[$0].label }
        let decimals = LensNumber.decimals(for: spec.series.map(\.value), unit: spec.unit)
        let values = idx.map { LensNumber.format(spec.series[$0].value, unit: spec.unit, decimals: decimals) }
        let cols = [LV2Column(nil, idx.indices.map { $0 == idx.firstIndex(of: spec.highlight) ? .m(labels[$0]) : .ms(labels[$0]) }, grow: 1),
                    LV2Column(nil, idx.indices.map { $0 == idx.firstIndex(of: spec.highlight) ? .m(values[$0]) : .ms(values[$0]) })]
        if LV2Measure.tableFits(cols) { d.add(LV2Group("series", .below, drop: .never, [.table(cols)])) }
    }

    // MARK: Error with what was kept (spec §8.11)

    static func error(glyph: LensGlyph, fact: String, wayOut: String, rail: LensRail?, _ c: LensV2Context, _ d: inout Draft) {
        d.screen = "error"
        d.add(LV2Group("hero", .hero, [.r(.b(fact), Self.glyph(glyph), lines: 2, align: .center)]))
        var below: [LV2Block] = [.r(.m(wayOut), align: .center)]
        switch rail?.primary {
        case .tryAgain?: below.append(.r(.ms("Try again asks once more"), .retry, align: .center, drop: .detail))
        case .retryMic?: below.append(.r(.ms("Retry mic reopens the glasses mic"), .retry, align: .center, drop: .detail))
        default: break
        }
        d.add(LV2Group("way", .below, below))
        // What was kept: done tasks by their titles (Patch M4: the tool's label, never the query, owner R's TaskBoard).
        let kept = TaskCopy.ordered(c.tasks).filter { $0.state == .done }
        if !kept.isEmpty {
            d.offer(LV2Group("kept", .below, drop: .context, [.r(.ms("Kept"))] + kept.prefix(2).map { taskRow($0, c) }))
        }
    }

    // MARK: Activity panel (spec §8.10): every task with its state and absolute time

    static func activity(_ lines: [ActivityLine], _ c: LensV2Context, _ d: inout Draft) {
        d.screen = "activity"
        d.sendClass = .panel
        d.stripSkip.insert("tasks")
        let items = TaskCopy.ordered(c.tasks)
        guard !items.isEmpty else {
            d.add(LV2Group("tasks", .hero, lines.map { .r(.m($0.text), taskGlyph($0.glyph)) }))
            return
        }
        let running = items.filter(\.isRunning).count
        let ready = items.filter { $0.state == .done && !$0.opened }.count
        var label: [String] = ["Tasks"]
        if running > 0 { label.append("\(running) running") }
        if ready > 0 { label.append("\(ready) ready") }
        d.add(LV2Group("label", .above, [.r(.ms(label.joined(separator: " · ")))]))
        let limit = c.mode == .still ? 4 : 3
        var rows = items.prefix(limit).map { taskRow($0, c) }
        if items.count > limit { rows.append(.r(.ms("+\(items.count - limit) more"), drop: .detail)) }
        d.add(LV2Group("tasks", .hero, rows))
        d.offer(recentGroup(c, excluding: nil))
    }

    // MARK: Picture answer (spec §8.7 merged with Patch A2 "show me…")

    /// "Show me…" is an explicit ask, so the picture also goes up while walking (smaller, bottom-anchored,
    /// never above the clear band); definition thumbnails on fact cards stay Still-only (spec §6.1).
    static func picture(caption: String, source: String, key: String, index: Int, of: Int, _ c: LensV2Context, _ d: inout Draft) {
        d.screen = "picture"
        let still = c.mode == .still
        let sourceLine = PictureSources.sourceLine(source, index: index, of: of)
        let photoUp = c.imagesAllowed && c.readyPictures.contains(key)
        // Patch M3: with the photo up, the caption takes two lines only when it needs them, and there is no
        // separate "next" hint row (the source says "1 of 3" and the rail has Next), so the picture gets the room
        // (N1: pictures were tiny). A hint on the source line was cut by the conservative widths.
        let captionLines = still ? (photoUp ? PictureLensSize.captionLines(caption) : 2) : 1
        let captionRow: LV2Block = .r(.b(caption), lines: captionLines, align: .center)
        let more = of - index
        let sourceRow: LV2Block = .r(.ms(sourceLine), align: .center, drop: .source)
        let nextRow: LV2Block? = still && more > 0 && !photoUp
            ? .r(.ms("Say “next” for \(more) more"), .picture, align: .center, drop: .detail) : nil
        if photoUp {
            d.sendClass = .image
            // The picture takes what the caption and the source leave of MAIN (A2: large, never stretched).
            let rail = LV2Rail(rail: LensFrames.listeningRail, stacked: true)
            let budget = LV2Budget.mainBudget(mode: c.mode, rail: rail, strip: false, lift: d.lift)
            let textH = LV2.lineBody * Double(captionLines) + LV2.lineMeta + 2 * LV2.gapRow(c.mode) + LV2.gapGroup(c.mode)
            let height = PictureLensSize.boxHeight(still: still, room: budget - textH)
            d.add(LV2Group("hero", .hero, [.photo(LV2Photo(key: key, full: true, height: height, beside: [captionRow],
                                                           twin: [captionRow]))]))
        } else {
            d.add(LV2Group("hero", .hero, [captionRow]))
        }
        d.add(LV2Group("source", .below, [sourceRow] + (nextRow.map { [$0] } ?? [])))
        d.stripSkip.formUnion(["weather", "event", "tasks"])
    }

    // MARK: Recording view (Build A memo + Patch A1 REC tick; spec §8.9)

    /// While a memo records: the REC line first (the one ticking number allowed, Patch A1), then the privacy
    /// line. Over a card the card stays; on a rail-only frame this is the recording screen.
    static func recording(_ f: LensFrame, _ c: LensV2Context, _ d: inout Draft) {
        guard let memo = c.memo ?? (LensFrames.isRecNote(f.note) ? MemoLensState(since: c.now) : nil) else { return }
        let recText = f.note.flatMap { LensFrames.isRecNote($0) ? $0.text : nil }
            ?? LensFrames.recNoteText(elapsed: c.now - memo.since, dot: true)
        // "● REC 2:14": the dot is a text mark [HW G1]; the time is the A1 1 s tick.
        let body = recText.replacingOccurrences(of: "\u{25CF} ", with: "")
        let since = "since " + c.clock(mono: memo.since)
        if f.content == nil {
            // The recording view: REC prominent and centred, the start time and the privacy fact under it.
            d.screen = "recording"
            d.sendClass = .content
            d.required.removeAll { $0.tag == "captions" || $0.tag == "next" || $0.tag == "weather" || $0.tag == "last" }
            d.optional.removeAll()
            d.add(LV2Group("rec", .hero, [.r(.b(body), mark: "\u{25CF}", align: .center),
                                          .r(.ms(since), align: .center)]))
            var below: [LV2Block] = [.r(.ms("Aster is not listening"), .padlock, align: .center),
                                     .r(.ms("Notes stay on the phone"), align: .center)]
            if memo.nearLimit { below.insert(.r(.m("Near the length limit"), .info, align: .center), at: 0) }
            d.add(LV2Group("privacy", .below, below))
            d.offer(tasksGroup(c, limit: 2))
            d.offer(todayGroup(c, skipNext: false))
        } else {
            let rec: LV2Block = .r(.m(body), mark: "\u{25CF}", trailing: .ms(since))
            d.required.insert(LV2Group("rec", .above, [rec]), at: 0)
        }
        d.stripSkip.insert("tasks")
    }

    // MARK: The note row (route qualifier, paused, chip, status) nearest the rail

    static func note(_ f: LensFrame, _ d: inout Draft) {
        guard let n = f.note, !LensFrames.isRecNote(n) else { return }
        if n.channel == .caption {
            // Caption Aster (accessibility, §12) on a card, banner or progress screen: Aster's spoken words as
            // a caption line right above the rail. The resting screen already made it the newest caption.
            guard !d.captionShown else { return }
            d.add(LV2Group("caption", .footer, [.r(.m(n.text), lead: .ms("Aster"), lines: 2, drop: .detail)]))
            return
        }
        var drop: LV2Drop
        switch n.channel {
        case .status, .degraded, .failed: drop = .never   // mic / privacy truth (T2, T8): never dropped
        case .info, .chip, .caption: drop = .detail
        }
        let lines = drop == .never ? 2 : 1
        // Review section 6 (lens-glasses#1): the route qualifier comes only with the Listening rail, so the calendar screen
        // chooses its rows and days without it and lets it drop before any of them (LENS_EXPERIENCE §2.4 step 0: on a card
        // frame it goes first; every state frame, the phone and the Live Activity keep it). With the Listening rail it fits
        // in the room the stacked Mic off rail would take. It keeps a status note's two lines.
        if d.routeNoteDrops, LensFrames.isRouteNote(n) { drop = .detail }
        // Patch M2 review: "Result ready" now carries a check mark (LensFrames.resultReadyNote), so the globe -> ▶ map
        // below only marks a summary of RUNNING web tasks.
        d.add(LV2Group("note", .footer, [.r(.ms(n.text), n.glyph.map(taskGlyph), lines: lines, align: .center, drop: drop)]))
    }

    // MARK: Strip (spec §3.1): thin, secondary, <= 3 items Still, 1 item Moving

    static func stripItems(_ c: LensV2Context, skip: Set<String>) -> [LV2StripItem] {
        var items: [(key: String, item: LV2StripItem)] = []
        if !skip.contains("event"), let e = c.nextEvent {
            items.append(("event", LV2StripItem(glyph: .calendar, text: c.eventClock(e) + " " + e.title)))
        }
        if !skip.contains("weather"), let w = c.weather {
            let first = w.condition.split(separator: " ").last.map(String.init) ?? ""
            items.append(("weather", LV2StripItem(glyph: w.glyph, text: w.temperature + (first.isEmpty ? "" : " " + first))))
        }
        if !skip.contains("tasks") {
            let running = c.tasks.filter { $0.isRunning && $0.kind != .memo }.count
            let ready = c.tasks.filter { $0.state == .done && !$0.opened }.count
            if running > 0 { items.append(("tasks", LV2StripItem(glyph: .triangleRight, text: "\(running) running"))) }
            else if ready > 0 { items.append(("tasks", LV2StripItem(glyph: .checkmarkCircle, text: "\(ready) ready"))) }
        }
        if c.mode == .moving {
            // The sooner of the next event (within 2 h) and the weather (spec §1 "Moving mode gets more").
            if let e = c.nextEvent, e.start.timeIntervalSince(c.wallNow) < 7200, let ev = items.first(where: { $0.key == "event" }) {
                return [fitStripItem(ev.item, width: LV2.inner)]
            }
            return items.first(where: { $0.key == "weather" }).map { [fitStripItem($0.item, width: LV2.inner)] } ?? []
        }
        // Still: the items share the width; the last ones go when they do not fit.
        var out = items.map(\.item)
        while !out.isEmpty, stripWidth(out) > LV2.inner {
            if out.count == 1 { out[0] = fitStripItem(out[0], width: LV2.inner); break }
            out.removeLast()
        }
        return out
    }

    static func stripWidth(_ items: [LV2StripItem]) -> Double {
        let t = LensWidthTable.current
        return items.reduce(0) { $0 + LV2.icon + 6 + t.width($1.text, .meta) * t.margin } + Double(max(0, items.count - 1)) * LV2.gutter
    }

    static func fitStripItem(_ i: LV2StripItem, width: Double) -> LV2StripItem {
        let t = LensWidthTable.current
        var out = i
        out.text = t.ellipsized(i.text, .meta, in: width - LV2.icon - 6) ?? i.text
        return out
    }
}

// MARK: - Patch M4 layouts (docs/visuals-m4/SPEC.md §3.2-§3.4, §4.3)

extension LensV2Composer {
    /// Label/value rows fitted to the inner width with the active table (SPEC §3.3): when a row does not fit, its LABEL
    /// is shortened (cut at a word with "…", or dropped) and the value is never cut. Fragment rows (empty value) are
    /// fitted as one meta line.
    static func fitRows(_ rows: [VisualRow], width: Double = LV2.inner, table: LensWidthTable = LensWidthTable.current) -> [VisualRow] {
        rows.map { fitRow($0, width: width, table: table) }
    }

    static func fitRow(_ r: VisualRow, width: Double = LV2.inner, table: LensWidthTable = LensWidthTable.current) -> VisualRow {
        let label = r.label.trimmingCharacters(in: .whitespaces)
        let value = r.value.trimmingCharacters(in: .whitespaces)
        if value.isEmpty {
            return VisualRow(label: table.ellipsized(label, .meta, in: width) ?? label, value: "")
        }
        if rowWidth(label: label, value: value, table: table) <= width { return VisualRow(label: label, value: value) }
        let room = width - LV2Measure.width(.m(value), table: table) - LV2.gapInline
        guard room > 0, let short = table.ellipsized(label, .meta, in: room) else { return VisualRow(label: "", value: value) }
        return VisualRow(label: short, value: value)
    }

    /// One row's width on the lens: label (meta, secondary) + gap + value (meta, primary), margin included.
    static func rowWidth(label: String, value: String, table: LensWidthTable = LensWidthTable.current) -> Double {
        let l = label.isEmpty ? 0 : LV2Measure.width(.ms(label), table: table) + LV2.gapInline
        return l + LV2Measure.width(.m(value), table: table)
    }

    /// A fitted row: the label as the lead, the value as the never-cut main text; a fragment as one meta line.
    static func rowBlock(_ r: VisualRow, drop: LV2Drop = .never) -> LV2Block {
        if r.value.isEmpty { return .r(.m(r.label), drop: drop) }
        return .r(.m(r.value), lead: r.label.isEmpty ? nil : .ms(r.label), neverCut: true, drop: drop)
    }

    /// Rows as a two-column table when it fits (labels secondary, values primary), else one row each.
    static func rowsBlocks(_ rows: [VisualRow]) -> [LV2Block] {
        let fitted = fitRows(rows)
        if fitted.allSatisfy({ !$0.value.isEmpty && !$0.label.isEmpty }) {
            let cols = [LV2Column(nil, fitted.map { LV2Text.ms($0.label) }, grow: 1), LV2Column(nil, fitted.map { LV2Text.m($0.value) })]
            if LV2Measure.tableFits(cols) { return [.table(cols)] }
        }
        return fitted.enumerated().map { i, r in rowBlock(r, drop: i < VisualLimits.pointsMinRows ? .never : .detail) }
    }

    /// SPEC §3.2 `points`: the title (heading style, centred) and 2-4 short rows; the source line is "Aster" (the
    /// voice model's own assertion, never shown as a sourced fact).
    static let pointsSource = "Aster"

    static func points(title: String, rows: [VisualRow], _ c: LensV2Context, _ d: inout Draft) {
        d.screen = "points"
        let shown = Array(rows.prefix(c.mode == .moving ? 3 : VisualLimits.pointsMaxRows))
        d.add(LV2Group("hero", .hero, [adaptiveRow(title, [ValueForm(.heading, 1), ValueForm(.body, 1), ValueForm(.body, 2)])]))
        d.add(LV2Group("rows", .below, rowsBlocks(shown)))
        d.add(LV2Group("source", .below, [.r(.ms(pointsSource), align: .center, drop: .source)]))
        d.offer(tasksGroup(c, limit: 2))
    }

    /// SPEC §3.4 `place`: the name (body, up to 2 lines) with its rows ("Open · closes 23:00", "0.4 mi · Camden High
    /// St") and the source. No map (DAT has no map component).
    static func place(_ place: VisualPlace, prov: LensProvenance?, _ c: LensV2Context, _ d: inout Draft) {
        d.screen = "place"
        d.add(LV2Group("hero", .hero, [.r(.b(place.name), lines: 2, align: .center)]))
        let rows = Array(place.rows.prefix(c.mode == .moving ? 2 : VisualLimits.pointsMaxRows))
        if !rows.isEmpty { d.add(LV2Group("rows", .below, rowsBlocks(rows))) }
        if let prov { d.add(LV2Group("source", .below, [provRow(prov)])) }
        d.offer(sourcesGroup(c, excludingFirst: prov?.text))
        d.offer(tasksGroup(c, limit: 2))
    }

    /// SPEC §3.4 `score`: the label ("Premier League · 19 Sep") above one heading-style line ("Brighton 3–0 Arsenal",
    /// <= 21). The score is a value: never cut; it steps down to body on one line when the heading does not fit.
    static func score(value: String, label: String, prov: LensProvenance?, _ c: LensV2Context, _ d: inout Draft) {
        d.screen = "score"
        if !label.trimmingCharacters(in: .whitespaces).isEmpty {
            d.add(LV2Group("label", .above, [.r(.ms(label), align: .center)]))
        }
        d.add(LV2Group("hero", .hero, [scoreRow(value)]))
        if let prov { d.add(LV2Group("source", .below, [provRow(prov)])) }
        d.offer(sourcesGroup(c, excludingFirst: prov?.text))
        d.offer(tasksGroup(c, limit: 2))
    }

    static func scoreRow(_ value: String, table: LensWidthTable = LensWidthTable.current) -> LV2Block {
        adaptiveRow(value, [ValueForm(.heading, 1), ValueForm(.body, 1), ValueForm(.body, 2)], table: table)
    }

    /// SPEC §4.3: "bigger" (full screen) and the 2x / 3x zoom crops take the whole MAIN box, with no caption and no
    /// source; the strip and every context group stay off. The bitmap for the level is pre-rendered by owner V
    /// (`image.key`); until it is held the screen shows "Picture 1 of 3" so nothing old stays up.
    static func pictureView(_ v: PictureViewState, key: String, _ c: LensV2Context, _ d: inout Draft) {
        d.screen = "picture_" + v.level.rawValue
        let label = v.of > 1 ? "Picture \(v.index) of \(v.of)" : "Picture"
        let twin: [LV2Block] = [.r(.b(v.level.zoomFactor > 1 ? label + " · \(Int(v.level.zoomFactor))×" : label), align: .center)]
        if c.imagesAllowed, c.readyPictures.contains(key) {
            d.sendClass = .image
            let rail = LV2Rail(rail: LensFrames.pictureViewRail(level: v.level), stacked: true)
            let budget = LV2Budget.mainBudget(mode: c.mode, rail: rail, strip: false, lift: d.lift)
            let height = c.mode == .still
                ? max(PictureLensSize.stillMin, min(Double(VisualLimits.fullBoxHeight), budget.rounded(.down)))
                : max(PictureLensSize.movingMin, min(PictureLensSize.movingMax, budget.rounded(.down)))
            d.add(LV2Group("hero", .hero, [.photo(LV2Photo(key: key, full: true, height: height, beside: [], twin: twin))]))
        } else {
            d.add(LV2Group("hero", .hero, twin))
        }
        d.stripSkip.formUnion(["weather", "event", "tasks"])
    }

    /// The full-screen / zoom picture box height on this lens (px): 438 with a one-row rail, 388 with the stacked rail
    /// every two-button v2 rail uses (SPEC §4.3 says 552 x 438). PURE.
    static func pictureViewBoxHeight(mode: LV2Mode, level: PictureViewLevel, lift: Double = 0) -> Double {
        let rail = LV2Rail(rail: LensFrames.pictureViewRail(level: level), stacked: true)
        let budget = LV2Budget.mainBudget(mode: mode, rail: rail, strip: false, lift: lift)
        return mode == .still ? min(Double(VisualLimits.fullBoxHeight), budget.rounded(.down)) : min(PictureLensSize.movingMax, budget.rounded(.down))
    }
}

// MARK: - Patch M3: the "show me…" picture size on Lens v2

/// N1 df751234: pictures went up 87 x 160 and 80 x 160 on a 600 x 600 lens. The Still picture box now takes up
/// to `stillMax` px of height (the photo is aspect-fitted in a 552 px wide box: a landscape photo reaches
/// ~480-550 px on its long side, a square or portrait one the box height), with a one-line caption when it
/// fits and no separate "next" row under a picture. PURE. [HW: whether the larger bitmap sends in time is unproven]
enum PictureLensSize {
    static let stillMax: Double = 400
    static let stillMin: Double = 160
    static let movingMax: Double = 200
    static let movingMin: Double = 120

    /// The box height for the room MAIN leaves after the caption and the source.
    static func boxHeight(still: Bool, room: Double) -> Double {
        still ? max(stillMin, min(stillMax, room.rounded(.down))) : max(movingMin, min(movingMax, room.rounded(.down)))
    }

    /// One caption line when it fits the full width, else two.
    static func captionLines(_ caption: String) -> Int {
        guard case .row(let line) = LV2Block.r(.b(caption), lines: 2, align: .center) else { return 2 }
        return LV2Measure.lines(line, in: LV2.inner) <= 1 ? 1 : 2
    }
}
