// Pure frame builders: one function per frame in LENS_EXPERIENCE.md §4.5 and §5
// (mirrors `specExamples()` in design/typecheck-final/AsterLens.swift). Owner: P1.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Builders set the
// frame class (§3.3) and the rail; the lens state model (P2) decides WHICH frame
// is sent and WHEN. Rendering to DAT is Glasses/LensCardsRenderer.swift.
//
// Frame classes (§3.3, §9.2):
//   .micTruth  Listening / Mic off / Reconnecting / Offline rails, SPEAKING entry, and the
//              problem cards that change the mic word (Offline, Mic lost)
//   .cosmetic  Hearing you, Thinking, chip expiry
//   .content   every card, and a card's rail changing (Stop -> Done)

import Foundation

enum LensFrames {
    // MARK: Rails (§4.1 table, §6.2)

    static let listeningRail = LensRail(.listening, primary: .pause)
    /// Rail-only Listening with the quiet toggle as the secondary (docs/DISCRETION_SPEC.md §1):
    /// focus stays on Pause; a band swipe reaches `Go quiet` / `Speak`.
    /// Patch A1 (founder, 1 Oct): with voice memos on, the live Listening rail is `Pause · Record`, so
    /// a memo starts from the lens with the band (focus stays on Pause; `Record` is the secondary).
    /// `Go quiet` / `Speak` then stay available by voice ("go quiet", "speak again") and on the phone.
    static func listeningRail(quietToggle: Bool, quiet: Bool, record: Bool = false) -> LensRail {
        guard quietToggle else { return LensRail(.listening, primary: .pause, quiet: quiet) }
        if record { return listeningRecordRail(quiet: quiet) }
        return LensRail(.listening, primary: .pause, secondary: quiet ? .speak : .goQuiet, quiet: quiet)
    }
    /// Patch A1: `Listening · Pause · Record` (voice memos on, live session, lens available).
    static func listeningRecordRail(quiet: Bool) -> LensRail {
        LensRail(.listening, primary: .pause, secondary: .record, quiet: quiet)
    }
    static let hearingRail = LensRail(.hearing, primary: .pause)
    static let thinkingRail = LensRail(.thinking, primary: .stop)
    static let speakingRail = LensRail(.speaking, primary: .stop)
    static let pausedRail = LensRail(.micOff, primary: .talk)
    static func standbyRail(lastCard: Bool) -> LensRail { LensRail(.micOff, primary: .talk, secondary: lastCard ? .lastCard : nil) }
    static let reconnectingRail = LensRail(.reconnecting, primary: .cancel)
    static let offlineRail = LensRail(.offline, primary: .tryAgain, secondary: .done)
    static let workingRail = LensRail(.working, primary: .hide, secondary: .cancel)
    /// Cold start before the mic is open (plan D7): Pause withdraws the Talk.
    static let connectingRail = LensRail(.connecting, primary: .pause)
    /// Mic lost (degraded, §5.11): the mic is closed, Retry mic reopens it through MicGate.
    static let micLostRail = LensRail(.micOff, primary: .retryMic)
    /// Aster speaks while the mic is closed (late result, notice): the word stays "Mic off",
    /// Stop is the primary (T4).
    static let micOffStopRail = LensRail(.micOff, primary: .stop)
    /// The work banner while the mic is closed (STABILITY_SPEC §3.1): a fixed `Working` word over a
    /// closed mic would break T2.
    static let bannerMicOffRail = LensRail(.micOff, primary: .hide, secondary: .cancel)
    /// Build A voice memo: the glasses mic records the memo only; Stop ends the memo.
    static let recordingRail = LensRail(.recording, primary: .stop)
    /// Build A voice memo: `Record` is the secondary of the rail-only `Mic off · Talk` frame, and
    /// nowhere else (BUILD_A_PLAN §4 M -> L).
    static let pausedRecordRail = LensRail(.micOff, primary: .talk, secondary: .record)

    /// `● REC m:ss` (BUILD_A_PLAN §5 L item 8). Patch A1: on the rail-only REC frame the time moves in
    /// 1 s steps (`LensTiming.recNoteStep`); over a card plate in 5 s steps [HW H4]. Degraded channel:
    /// the height fit never drops it. The `●` glyph is unproven on DAT [HW H1];
    /// `recNoteText(…, dot: false)` is the fallback.
    static func recNote(elapsed: Double, step: Double = LensTiming.recNoteStep) -> LensNote {
        LensNote(nil, recNoteText(elapsed: elapsed, dot: true, step: step), channel: .degraded)
    }

    /// True for a `● REC m:ss` / `REC m:ss` note.
    static func isRecNote(_ note: LensNote?) -> Bool {
        guard let t = note?.text else { return false }
        return t.hasPrefix("\u{25CF} REC ") || t.hasPrefix("REC ")
    }

    static func recNoteText(elapsed: Double, dot: Bool, step: Double = LensTiming.recNoteStep) -> String {
        let step = max(1, step)
        let shown = max(0, Int((max(0, elapsed) / step).rounded(.down) * step))
        let time = "\(shown / 60):" + String(format: "%02d", shown % 60)
        return (dot ? "\u{25CF} REC " : "REC ") + time
    }

    // MARK: State frames (§4.5)

    /// A rail-only frame. `cls` per §3.3: micTruth for Listening/Mic off/Reconnecting/Offline and
    /// SPEAKING entry; cosmetic for Hearing you/Thinking/chip expiry.
    static func state(_ rail: LensRail, note: LensNote? = nil, cls: FrameClass, lift: Double = 0) -> LensFrame {
        LensFrame(id: "state:\(rail.word.rawValue)", cls: cls, content: nil, note: note.map(fittedNote), rail: rail, lift: lift)
    }

    static func listening(note: LensNote? = nil, lift: Double = 0) -> LensFrame { state(listeningRail, note: note, cls: .micTruth, lift: lift) }
    static func hearing(lift: Double = 0) -> LensFrame { state(hearingRail, cls: .cosmetic, lift: lift) }
    static func thinking(lift: Double = 0) -> LensFrame { state(thinkingRail, cls: .cosmetic, lift: lift) }
    /// SPEAKING entry always goes (T4), so it is mic-truth class.
    static func speaking(halfDuplex: Bool = false, lift: Double = 0) -> LensFrame {
        state(speakingRail, note: halfDuplex ? pinchToStopNote : nil, cls: .micTruth, lift: lift)
    }
    static func paused(lift: Double = 0) -> LensFrame { state(pausedRail, note: pausedNote, cls: .micTruth, lift: lift) }
    static func standby(lastCard: Bool, lift: Double = 0) -> LensFrame { state(standbyRail(lastCard: lastCard), cls: .micTruth, lift: lift) }
    static func reconnecting(attempt: Int, of total: Int, lift: Double = 0) -> LensFrame {
        state(reconnectingRail, note: reconnectingNote(attempt: attempt, of: total), cls: .micTruth, lift: lift)
    }
    /// RESUMED: `↻ Continuing · <topic>` for 3 s, then the plain Listening rail (§5.9).
    static func resumed(topic: String, lift: Double = 0) -> LensFrame {
        state(listeningRail, note: resumedChip(topic: topic), cls: .micTruth, lift: lift)
    }
    /// Result ready while the mic is closed (§5.10): Mic off · Talk with `⊕ Result ready · <topic>`.
    static func resultReady(topic: String, lift: Double = 0) -> LensFrame {
        state(pausedRail, note: resultReadyNote(topic: topic), cls: .micTruth, lift: lift)
    }

    // MARK: Notes (§5.9), each <= 34 characters (`.meta`)

    /// Lens polish (docs/DISCRETION_SPEC.md §5, CRITIQUE-lens 16): no trailing period, shorter.
    static let pausedNote = LensNote(nil, "Paused · place kept", channel: .info)
    /// CRITIQUE-lens 7: the privacy fact while the gate stays open, not a retry counter ("nothing
    /// sent" read as "my message didn't send"). The count lives in the log; the last try says so.
    static func reconnectingNote(attempt: Int, of total: Int) -> LensNote {
        LensNote(nil, attempt >= total && total > 1 ? "Last try · audio stays on phone" : "Audio stays on phone",
                 channel: .status)
    }
    /// "↻ Continuing" for 3 s (§5.9). Patch M4 review fix: the topic is NOT drawn. It comes from the History title,
    /// whose first value is the wearer's own first line, and SPEC §5 says the raw query is never on the lens. The
    /// parameter is kept so callers still gate the chip on a known conversation.
    static func resumedChip(topic: String) -> LensNote {
        LensNote(.twoArrowsClockwise, "Continuing", channel: .chip)
    }
    static func routeNote(_ qualifier: String) -> LensNote { LensNote(.iCircle, qualifier, channel: .status) }
    /// True for a mic-route qualifier note (`ⓘ Earbud mic`, `ⓘ Phone mic`).
    static func isRouteNote(_ note: LensNote?) -> Bool {
        guard let note, note.channel == .status else { return false }
        return PreferredMic.allCases.contains { $0.qualifier == note.text }
    }
    /// Memory v2 "Off the record" (MEMORY_SPEC §5.6): this conversation only, <= 34 characters.
    static let offRecordNote = LensNote(.iCircle, "Off record", channel: .status)
    /// Half-duplex route (§5, G6): degraded channel, because voice barge-in is off there. The
    /// height fit never drops a degraded note (§2.4 step 0 drops only status / chip / info).
    static let pinchToStopNote = LensNote(.iCircle, "Pinch to stop", channel: .degraded)
    static func resultReadyNote(topic: String) -> LensNote {
        // Patch M2 review: a ready result is done, not running: a check mark (never the globe, which v2 drew as ▶).
        // Patch M4 review fix: a tool without a label gives "" (never "Result ready · " with a dangling separator).
        let fragment = topicFragment(topic, limit: LensBudget.meta - 15)
        if fragment.trimmingCharacters(in: .whitespaces).isEmpty {
            return LensNote(.checkmarkCircle, "Result ready", channel: .info)
        }
        return LensNote(.checkmarkCircle, "Result ready · \(fragment)", channel: .info)
    }
    /// Unclear audio twice (§5.11): `ⓘ Try: "weather tomorrow"` (status channel).
    static func tryPhrasingNote(_ example: String) -> LensNote {
        LensNote(.iCircle, "Try: \(topicFragment(example, limit: LensBudget.meta - 7))", channel: .status)
    }
    /// Caption Aster (§12): one meta line, only during SPEAKING.
    static func captionNote(_ text: String) -> LensNote {
        LensNote(nil, LensText.cutAtWord(text, limit: LensBudget.meta).text, channel: .caption)
    }

    /// A topic is a fragment: cut at a word boundary, never dropped (it is app text, not a number).
    static func topicFragment(_ topic: String, limit: Int) -> String {
        LensText.fit(topic, limit: limit)?.text ?? LensText.cutAtWord(topic, limit: limit).text
    }

    /// A body line after an icon (working / looking text), ellipsized by the phone to one row of
    /// the active width table (STABILITY_SPEC §4.4: the topic is cut, never the lens).
    static func iconBodyFitted(_ text: String) -> String {
        let table = LensWidthTable.current
        return table.ellipsized(text, .body, in: LensWidthTable.noteWidth) ?? text
    }

    /// Every note is measured against the width table in its row (STABILITY_SPEC §4.4: meta in
    /// 512 px less the glyph) and ellipsized by the phone at a word boundary, never by the lens.
    /// Status, degraded and failed notes carry a privacy or mic fact and are never cut (§4.5, T8):
    /// they keep their own row and wrap there (the height estimator counts the lines).
    static func fittedNote(_ note: LensNote) -> LensNote {
        let table = LensWidthTable.current
        let available = note.glyph == nil ? LensWidthTable.plateWidth : LensWidthTable.noteWidth
        guard !table.fits(note.text, .meta, in: available) else { return note }
        switch note.channel {
        case .status, .degraded, .failed:
            return note
        case .info, .caption, .chip:
            var n = note
            n.text = table.ellipsized(note.text, .meta, in: available)
                ?? LensText.cutAtWord(note.text, limit: table.cpl(.meta, in: available)).text
            return n
        }
    }

    // MARK: Cards (§5). `id` is the logical card id (stable across re-sends).

    static func card(id: String, _ content: LensContent, rail: LensRail, note: LensNote? = nil, lift: Double = 0) -> LensFrame {
        let cls: FrameClass
        switch content {
        case .problem(let glyph, _, _) where glyph == .exclamationCircle || rail.word == .offline:
            cls = .micTruth   // Mic lost / Offline change what the mic word says (T2)
        default:
            cls = .content
        }
        return LensFrame(id: id, cls: cls, content: content, note: note.map(fittedNote), rail: rail, lift: lift)
    }

    /// K1 answer.
    static func answer(id: String, hero: String, lines: [String] = [], provenance: LensProvenance? = nil,
                       hasSources: Bool = false, word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        let c = LensContent.answer(hero: hero, lines: Array(lines.prefix(LensBudget.maxLines)), provenance: provenance)
        return card(id: id, c, rail: restingRail(for: c, hasSources: hasSources, word: word), lift: lift)
    }

    /// K2 figure (value already checked by the validator, §5.2).
    static func figure(id: String, value: String, caption: String, provenance: LensProvenance,
                       hasSources: Bool = false, word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        let c = LensContent.figure(value: value, caption: caption, provenance: provenance)
        return card(id: id, c, rail: restingRail(for: c, hasSources: hasSources, word: word), lift: lift)
    }

    /// K3 compare: 2-3 rows, the pick carries a filled star.
    static func compare(id: String, topic: String, rows: [CompareRow], pick: Int?, provenance: LensProvenance? = nil,
                        hasSources: Bool = false, word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        let c = LensContent.compare(topic: topic, rows: Array(rows.prefix(LensBudget.maxRows)), pick: pick, provenance: provenance)
        return card(id: id, c, rail: restingRail(for: c, hasSources: hasSources, word: word), lift: lift)
    }

    /// K4 list: one page of <= 3 items. `page` is "k / N" only when there is more than one page.
    static func list(id: String, topic: String, items: [String], pageIndex: Int = 0, pageCount: Int = 1,
                     word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        let page = pageCount > 1 ? "\(pageIndex + 1) / \(pageCount)" : nil
        let c = LensContent.list(topic: topic, page: page, items: Array(items.prefix(LensBudget.listPageSize)))
        return card(id: id, c, rail: restingRail(for: c, hasSources: false, word: word), lift: lift)
    }

    /// K5 checklist: one item at a time.
    static func checklist(id: String, current: String, next: String?, done: Int, total: Int,
                          word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        let c = LensContent.checklist(current: current, next: next, done: done, total: total)
        return card(id: id, c, rail: restingRail(for: c, hasSources: false, word: word), lift: lift)
    }

    /// Checklist finished (§5.5): "All N done" with Done, shown for 4 s.
    static func checklistDone(id: String, total: Int, word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        let c = LensContent.answer(hero: "All \(total) done", lines: [], provenance: nil)
        return card(id: id, c, rail: LensRail(word, primary: .done), lift: lift)
    }

    /// K6 steps: one step per card; Next is never automatic.
    static func step(id: String, n: Int, of total: Int, doText: String, expect: String?,
                     word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        let c = LensContent.step(n: n, of: total, item: StepItem(doText: doText, expect: expect))
        return card(id: id, c, rail: restingRail(for: c, hasSources: false, word: word), lift: lift)
    }

    /// K7 sources: <= 3 registrable domains resolved by the app.
    static func sources(id: String, domains: [String], checkedAt: String,
                        word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        let c = LensContent.sources(domains: Array(domains.prefix(LensBudget.maxRows)), checkedAt: checkedAt)
        return card(id: id, c, rail: restingRail(for: c, hasSources: false, word: word), lift: lift)
    }

    // MARK: K8 memory (app-rendered from the store, T6)

    /// The fact as the lens shows it: the exact stored text, or its first <= 78 characters at a
    /// word boundary with `…` (3 body lines). `cut` means the phone must say "Full text on phone".
    static func lensFact(_ fact: String) -> (text: String, cut: Bool) {
        // STABILITY_SPEC §4.4 (T6): the body cpl of the active width table (conservative: ~20), so a
        // fact that no longer fits 3 lines shows its leading lines and the meta "Full text on phone".
        let cpl = LensRowStyle.body.cpl(withIcon: false)
        var limit = min(LensBudget.fact, 3 * cpl)
        var r = LensText.cutAtWord(fact, limit: limit)
        while HeightEstimator.lines(r.text, cpl: cpl) > 3, limit > 1 {
            limit -= 1
            r = LensText.cutAtWord(fact, limit: limit)
        }
        return (r.text, r.didCut)
    }

    static func memoryCardContent(_ header: MemoryCardHeader, fact: String, meta: String?) -> LensContent {
        let f = lensFact(fact)
        let m = f.cut ? HeightEstimator.fullTextMeta(meta) : meta
        return .memory(header: header, fact: f.text, meta: m)
    }

    /// Offer: focus on *Not now*, so a stray pinch never saves (§5.8).
    static func memoryOffer(id: String, fact: String, word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        let c = memoryCardContent(.offer, fact: fact, meta: nil)
        return card(id: id, c, rail: restingRail(for: c, hasSources: false, word: word), lift: lift)
    }

    /// Saved: Done primary, Undo secondary for the Undo window.
    static func memorySaved(id: String, fact: String, undoSeconds: Double, word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        let c = memoryCardContent(.saved, fact: fact, meta: undoMeta(undoSeconds))
        return card(id: id, c, rail: restingRail(for: c, hasSources: false, word: word), lift: lift)
    }

    /// Recalled (show_card kind memory): Done primary, Forget secondary.
    static func memoryRecalled(id: String, fact: String, savedLabel: String, word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        let c = memoryCardContent(.recalled, fact: fact, meta: savedLabel)
        return card(id: id, c, rail: restingRail(for: c, hasSources: false, word: word), lift: lift)
    }

    /// Forgotten: Done primary, Undo secondary for the Undo window.
    static func memoryForgotten(id: String, fact: String, undoSeconds: Double, word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        let c = memoryCardContent(.forgotten, fact: fact, meta: undoMeta(undoSeconds))
        return card(id: id, c, rail: restingRail(for: c, hasSources: false, word: word), lift: lift)
    }

    static func undoMeta(_ seconds: Double) -> String { "Undo for \(Int(seconds.rounded())) s" }

    /// "Saved 24 Sep", or "Saved earlier" when the store has no date (EXPERIENCE_IMPL_PLAN D2).
    static func savedLabel(_ date: Date?, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let date else { return "Saved earlier" }
        return "Saved \(shortDate(date, locale: locale, timeZone: timeZone))"
    }

    static func shortDate(_ date: Date, locale: Locale, timeZone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = locale
        f.timeZone = timeZone
        f.setLocalizedDateFormatFromTemplate("dMMM")
        return f.string(from: date)
    }

    /// Retrieval time for the sources header, following the phone's 12/24-hour setting (§5.7).
    static func clockTime(_ date: Date, uses24Hour: Bool, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = locale
        f.timeZone = timeZone
        f.dateFormat = uses24Hour ? "HH:mm" : "h:mm a"
        return f.string(from: date)
    }

    // MARK: App-owned working and problem cards (§5.10, §5.11)

    /// Frame id of the derived working card (state-owned, not a model card).
    static let workingCardId = "state:working_card"

    /// Patch M4 (SPEC §5, W1): the app's own words: the tool's verb plus its short `label` ("Searching · Pret prices"),
    /// or the verb alone ("Searching"). Never the search query (it was "Checking <query>" before M4).
    static func workingText(label: String?, lane: TaskStatusKind? = nil) -> String {
        ProgressCopy.banner(lane: lane, label: label)
    }

    /// Working card: the app's own words (<= 24 with the icon). Hide primary, Cancel secondary.
    static func working(id: String, text: String, lift: Double = 0) -> LensFrame {
        let c = LensContent.working(text: iconBodyFitted(topicFragment(text, limit: LensBudget.workingText)))
        return card(id: id, c, rail: workingRail, lift: lift)
    }

    /// Patch A2 P4: the work banner with a partial research result. Existing styles only (Lens design v2
    /// is separate): heading "So far", <= 2 body lines, and the phase as the meta line with the globe.
    static func workingSoFar(id: String, phase: String, lines: [String], lift: Double = 0) -> LensFrame {
        // The lines were fitted by ProgressCopy.soFarLines (plate rows); anything longer is cut at a word.
        let fitted = lines.prefix(LensBudget.maxLines).map { $0.count <= LensBudget.line ? $0 : LensText.cutAtWord($0, limit: LensBudget.line).text }
        let prov = LensProvenance(glyph: .globeWesternHemisphere,
                                  text: topicFragment(phase, limit: LensBudget.meta), isMemoryDisclosure: false)
        let c = LensContent.answer(hero: ProgressCopy.soFarHeading, lines: Array(fitted), provenance: prov)
        return card(id: id, c, rail: workingRail, lift: lift)
    }

    /// Patch A2 P3: the picture card's resting rail: Done, plus Next only when more pictures are in hand.
    static func pictureRail(index: Int, of total: Int, word: StateWord = .listening) -> LensRail {
        restingRail(for: .picture(caption: "", source: "", image: LensImageRef(key: "", sourceURL: "", width: 0, height: 0),
                                  index: index, of: total), hasSources: false, word: word)
    }

    // MARK: Looking (FAST_SEARCH_AND_VISION_SPEC §9.5)

    /// Cancel is the primary, unlike Hide on the working card: for the camera a stray pinch
    /// should err on the side of stopping. Static; no countdown.
    static let lookingRail = LensRail(.looking, primary: .cancel)
    /// Frame id of the derived Looking card (state-owned, not a model card).
    static let lookingCardId = "state:looking_card"

    /// "Looking at <topic>" (<= 24 with the icon), or "Looking" alone when the topic does not fit.
    static func lookingText(topic: String) -> String {
        let t = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return "Looking" }
        let full = "Looking at " + t
        // STABILITY_SPEC §4.4: it must also fit one row of the active width table (after the eye icon).
        let fits = LensText.visibleLength(full) <= LensBudget.workingText
            && LensWidthTable.current.fits(full, .body, in: LensWidthTable.noteWidth)
        return fits ? full : "Looking"
    }

    static func looking(id: String = lookingCardId, text: String, lift: Double = 0) -> LensFrame {
        let c = LensContent.looking(text: iconBodyFitted(topicFragment(text, limit: LensBudget.workingText)))
        return card(id: id, c, rail: lookingRail, lift: lift)
    }

    // MARK: Discretion (docs/DISCRETION_SPEC.md §1)

    /// The soft-speech suggestion (app-owned): rail `Done` (focus, safe) · `Go quiet`.
    static let quietOffer = LensContent.answer(hero: "Speaking softly?", lines: ["Answers on lens instead"], provenance: nil)

    // MARK: Quick answer (FAST_SEARCH_AND_VISION_SPEC §6)

    /// App-owned K1 answer card built only from server-sanitised quick-search `facts` (and
    /// re-validated by `QuickAnswerCard.build`): hero <= 20, <= 2 lines <= 26, provenance in meta.
    static func quickAnswer(id: String, hero: String, lines: [String], provenance: LensProvenance?,
                            hasSources: Bool, word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        answer(id: id, hero: hero, lines: lines, provenance: provenance, hasSources: hasSources, word: word, lift: lift)
    }

    /// A problem card: fact (<= 24 with icon) and way out (<= 34).
    static func problem(id: String, glyph: LensGlyph, fact: String, wayOut: String, rail: LensRail, lift: Double = 0) -> LensFrame {
        let c = LensContent.problem(glyph: glyph,
                                    fact: topicFragment(fact, limit: LensBudget.iconLine),
                                    wayOut: topicFragment(wayOut, limit: LensBudget.meta))
        return card(id: id, c, rail: rail, lift: lift)
    }

    /// Degraded: mic frames stale > 2 s (§5.11). Mic off · Retry mic. "fact. way out."
    /// (CRITIQUE-lens 6): the fault is that mic frames stopped, not silence.
    static func micLost(lift: Double = 0) -> LensFrame {
        problem(id: "problem:mic_lost", glyph: .exclamationCircle, fact: "Mic stopped", wayOut: "Pinch to retry",
                rail: micLostRail, lift: lift)
    }

    /// Failed: OFFLINE (§4.1, §5.11). Offline · Try again · Done.
    static func offline(lift: Double = 0) -> LensFrame {
        problem(id: "problem:offline", glyph: .exclamationTriangle, fact: "Can't reach Aster", wayOut: "Check phone signal",
                rail: offlineRail, lift: lift)
    }

    /// Failed tool outcomes (T7). The rail word is the CURRENT voice state's word.
    static func searchFailed(word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        problem(id: "problem:search_failed", glyph: .exclamationTriangle, fact: "Search failed", wayOut: "The site didn't answer",
                rail: LensRail(word, primary: .tryAgain, secondary: .done), lift: lift)
    }
    static func searchTimedOut(word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        problem(id: "problem:search_timeout", glyph: .exclamationTriangle, fact: "Search timed out", wayOut: "The site was too slow",
                rail: LensRail(word, primary: .tryAgain, secondary: .done), lift: lift)
    }
    static func notSaved(word: StateWord = .listening, lift: Double = 0) -> LensFrame {
        problem(id: "problem:not_saved", glyph: .exclamationTriangle, fact: "Not saved", wayOut: "Nothing was stored",
                rail: LensRail(word, primary: .tryAgain, secondary: .done), lift: lift)
    }

    // MARK: Status line (BIG_ROUND_PLAN requirement 4)

    /// The one status line as a lens note row (<= 34, `.status` channel so the height fit drops it
    /// first under a card). The words are `TaskStatusCopy.lensText`, the same as the phone's. nil
    /// once a terminal line has lingered `TaskStatusCopy.terminalLinger` seconds. The lens state
    /// model (owner R) places it only on rail-only frames: it never covers a card, and a chip or a
    /// mic-truth note (paused, reconnecting, pinch to stop) keeps priority (T2).
    static func taskStatusNote(_ line: TaskStatusLine?, now: Double) -> LensNote? {
        guard let line, TaskStatusCopy.isVisible(line, now: now) else { return nil }
        return LensNote(TaskStatusCopy.glyph(line), TaskStatusCopy.lensText(line), channel: .status)
    }

    // MARK: Resting rails (§6.2)

    /// Rail for a card once speech has ended (§6.2): the primary is the action that makes Aster
    /// quieter or the obvious next step; the secondary is card-specific. Sources appears only when
    /// `source_ids` resolved to at least one domain (§5.1).
    static func restingRail(for content: LensContent, hasSources: Bool) -> LensRail {
        restingRail(for: content, hasSources: hasSources, word: .listening)
    }

    static func restingRail(for content: LensContent, hasSources: Bool, word: StateWord) -> LensRail {
        let sources: LensAction? = hasSources ? .sources : nil
        switch content {
        // Patch M4 (SPEC §3.2): points are the voice model's own assertion (source "Aster"): Done only, no Sources.
        case .points:
            return LensRail(word, primary: .done)
        // Patch M4 (SPEC §3.4): a place: Done · Sources when its provenance is a resolved web source.
        case .place(_, let prov):
            let web = prov.map { !$0.isMemoryDisclosure && $0.glyph == .globeWesternHemisphere } ?? false
            return LensRail(word, primary: .done, secondary: web ? .sources : nil)
        // Patch M4 (SPEC §4.3): full screen Zoom · Close; 2x / 3x Smaller · Close ("Zoom out" on the lens).
        case .pictureView(let v, _):
            return pictureViewRail(level: v.level, word: word)
        case .answer, .figure, .compare:
            return LensRail(word, primary: .done, secondary: sources)
        case .list(_, let page, _):
            if let page, !isLastPage(page) { return LensRail(word, primary: .more) }
            return LensRail(word, primary: .done)
        case .checklist:
            return LensRail(word, primary: .gotIt, secondary: .endList)
        case .step(let n, let total, _):
            return n < total ? LensRail(word, primary: .next, secondary: .done) : LensRail(word, primary: .done)
        case .sources:
            return LensRail(word, primary: .done)
        case .memory(let header, _, _):
            switch header {
            case .offer, .offerPrivate: return LensRail(word, primary: .notNow, secondary: .save)
            case .updateOffer: return LensRail(word, primary: .notNow, secondary: .update)
            case .saved, .forgotten, .updated: return LensRail(word, primary: .done, secondary: .undo)
            case .recalled: return LensRail(word, primary: .done, secondary: .forget)
            }
        case .working:
            return workingRail
        case .looking:
            return lookingRail
        case .problem(let glyph, _, _):
            return glyph == .exclamationCircle ? micLostRail : LensRail(word, primary: .tryAgain, secondary: .done)
        case .nonceTest, .pairingCode, .pairingApprove:
            return LensRail(word, primary: .done)
        // Fact: Done · Sources, Sources only when the provenance is a resolved web source (the
        // caller's `hasSources` is ignored: the lens state model does not know fact provenance).
        case .fact(_, _, let prov, _):
            let web = prov.map { !$0.isMemoryDisclosure && $0.glyph == .globeWesternHemisphere } ?? false
            return LensRail(word, primary: .done, secondary: web ? .sources : nil)
        // Chart: Done only (CHART_SPEC §2 frame: one primary next to the takeaway).
        case .chart:
            return LensRail(word, primary: .done)
        // Track cal: the calendar frame: Done.
        case .agenda:
            return LensRail(word, primary: .done)
        // Wave 2 leave-now: the leave card: Done.
        case .leave:
            return LensRail(word, primary: .done)
        // Wave 2 capture: the capture card's own rail per stage (Add · Cancel, 1 · 2, Done · Undo, Done, Hide · Cancel).
        case .capture(let card):
            return card.rail(word)
        // Build A seam (coordinator): the two options of the page as the rail buttons. Package L
        // decides paging (More), the focused primary and the stacked layout.
        case .choices:
            return LensRail(word, primary: .choiceA, secondary: .choiceB)
        // Build B seam (coordinator): the Activity panel is a resting frame. Package T decides the
        // primary (the state's own: Talk / Pause) and the second target (Stop / Open / Cancel, spec §2.3).
        case .activity:
            return LensRail(word, primary: word == .listening ? .pause : .talk)
        // Patch M4 (SPEC §4.3): Bigger · Next while more pictures follow, else Bigger · Done (one way off the lens
        // stays on the rail). Patch A2 P3 had Done · Next.
        case .picture(_, _, _, let index, let total):
            return LensRail(word, primary: .bigger, secondary: index < total ? .next : .done)
        }
    }

    /// Patch M4 (SPEC §4.3): the frozen rail of the full-screen and zoom views. `card` / `picture` keep the picture
    /// card's own rail (`pictureRail`).
    static func pictureViewRail(level: PictureViewLevel, word: StateWord = .listening) -> LensRail {
        switch level {
        case .full: return LensRail(word, primary: .zoomIn, secondary: .close)
        case .zoom2, .zoom3: return LensRail(word, primary: .zoomOut, secondary: .close)
        case .card, .picture: return LensRail(word, primary: .bigger, secondary: .close)
        }
    }

    /// "2 / 3" -> false, "3 / 3" -> true.
    static func isLastPage(_ page: String) -> Bool {
        let parts = page.split(separator: "/").map { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2, let k = parts[0], let n = parts[1] else { return true }
        return k >= n
    }

    // MARK: Test frames

    static func nonceTest(code: String) -> LensFrame {
        LensFrame(id: "nonce:\(code)", cls: .content, content: .nonceTest(code: code), note: nil, rail: nil)
    }

    #if DEBUG
    /// Every frame in `specExamples()` (AsterLens.swift) that the frame model can express, for the
    /// lens self-test and the phone mirror. The star mark (bitmap) and the `.columnReverse` anchor
    /// variant are renderer concerns and are not frames. Debug builds only.
    static func specCatalogue() -> [LensFrame] {
        [
            listening(),
            listening(note: routeNote("Earbud mic")),
            hearing(),
            thinking(),
            speaking(),
            paused(),
            standby(lastCard: true),
            reconnecting(attempt: 2, of: 3),
            resumed(topic: "Trains to Leeds"),
            answer(id: "spec:answer", hero: "Rain from 3 pm", lines: ["Dry until then · 14°"],
                   provenance: .sources("metoffice.gov.uk", more: 2), hasSources: true),
            figure(id: "spec:figure", value: "£32.40 each", caption: "£86.40 + tip, split 3", provenance: .checked),
            compare(id: "spec:compare", topic: "Trains to Leeds · Tue",
                    rows: [CompareRow(label: "07:40", value: "£32 · 2h05"), CompareRow(label: "09:10", value: "£24 · 2h10"),
                           CompareRow(label: "11:00", value: "£29 · 2h40")], pick: 1),
            list(id: "spec:list", topic: "Shopping", items: ["Milk", "Eggs", "Basil"], pageIndex: 0, pageCount: 2),
            checklist(id: "spec:checklist", current: "Rail card", next: "Umbrella", done: 2, total: 5),
            step(id: "spec:step", n: 2, of: 5, doText: "Hold reset 10 s", expect: "Light blinks blue"),
            sources(id: "spec:sources", domains: ["nationalrail.co.uk", "lner.co.uk", "bbc.co.uk"], checkedAt: "14:02"),
            memoryOffer(id: "spec:offer", fact: "Sam's flat is 4B"),
            memorySaved(id: "spec:saved", fact: "Locker 214, 2nd floor", undoSeconds: 8),
            memoryRecalled(id: "spec:recalled", fact: "Sam's flat is 4B", savedLabel: "Saved 24 Sep"),
            memoryForgotten(id: "spec:forgotten", fact: "Sam's flat is 4B", undoSeconds: 8),
            working(id: "spec:working", text: "Checking train times"),
            offline(),
            micLost(),
            nonceTest(code: "K7"),
            {
                var f = answer(id: "spec:stacked", hero: "Rain from 3 pm", hasSources: true)
                f.content = nil
                f.id = "state:stacked"
                f.stackedRail = true
                f.note = routeNote("Earbud mic")
                return f
            }(),
            listening(lift: LensPosition.middle.lift),
            checklistDone(id: "spec:all_done", total: 5),
            resultReady(topic: "Trains"),
            // Appended (frames 29-30) so the mirror tour covers the failed tool outcomes (T7);
            // earlier frame numbers are unchanged.
            searchTimedOut(),
            notSaved(),
            // Appended (frames 31-32): fast answers and vision (FAST_SEARCH_AND_VISION_SPEC §6, §9.5).
            quickAnswer(id: "spec:quick_answer", hero: "Rain from 3 pm", lines: ["14°C · wind 20 km/h"],
                        provenance: .sources("Live weather", more: 0), hasSources: true),
            looking(text: lookingText(topic: "the sign")),
            // Appended (frames 33-36): discretion (docs/DISCRETION_SPEC.md §1). Listening with the
            // Go quiet toggle, the same rail while quiet, a quiet text reply, the soft-speech offer.
            {
                var f = state(listeningRail(quietToggle: true, quiet: false), cls: .micTruth)
                f.id = "spec:listening_go_quiet"
                return f
            }(),
            {
                var f = state(listeningRail(quietToggle: true, quiet: true), cls: .micTruth)
                f.id = "spec:listening_quiet"
                return f
            }(),
            {
                var f = answer(id: "spec:quiet_reply", hero: "Canberra", lines: ["Capital since 1913"])
                f.rail?.quiet = true
                return f
            }(),
            card(id: "spec:quiet_offer", quietOffer,
                 rail: LensRail(.listening, primary: .done, secondary: .goQuiet)),
        ]
    }
    #endif
}

// MARK: - Rail width rule (§3.2, STABILITY_SPEC §4.4)

/// The rail width rule as one number per rail (px, margin included). A thin wrapper over
/// `LensWidthTable.railWidth` (Lens/LensWidth.swift); `measured` (keyed by `RailWidthCache.key`)
/// overrides the proxy once H1 has run. Every constant is [HW H1].
struct RailWidthTable: Equatable, Sendable {
    var base: LensWidthTable
    /// Measured total widths per rail key from H1 (px). Overrides the proxy when present.
    var measured: [String: Double] = [:]

    init(base: LensWidthTable = .current, measured: [String: Double] = [:]) {
        self.base = base
        self.measured = measured
    }

    /// The pre-Build A proxy (no margin), for the `useConservativeWidths` kill switch.
    static let v0 = RailWidthTable(base: .v0)
    static let conservative = RailWidthTable(base: .conservative)

    /// Width of the whole rail on one row, with the table's margin applied.
    func width(_ rail: LensRail, labels: [LensAction: String] = [:]) -> Double {
        if let m = measured[RailWidthCache.key(rail)] { return m }
        return base.railWidth(rail, labels: labels) * base.margin
    }

    /// The button row alone (stacked rail), margin applied.
    func buttonsRowWidth(_ rail: LensRail, labels: [LensAction: String] = [:]) -> Double {
        base.buttonsRowWidth(rail, labels: labels) * base.margin
    }
}

/// §3.2 width rule: decided once per (state word, button pair), then cached so the primary button
/// never jumps sideways between sends. The cache belongs to one table: a calibration change makes
/// a new cache (LensController), so every rail is decided again. [HW H1]
struct RailWidthCache: Equatable, Sendable {
    private(set) var stacked: [String: Bool] = [:]
    var table: RailWidthTable

    init(table: RailWidthTable = RailWidthTable()) { self.table = table }
    init(widths: LensWidthTable) { self.table = RailWidthTable(base: widths) }

    static func key(_ rail: LensRail) -> String {
        "\(rail.word.rawValue)\(rail.quiet ? "+quiet" : "")|\(rail.primary.rawValue)|\(rail.secondary?.rawValue ?? "-")"
    }

    /// The table version this cache decided against (part of the effective key).
    var version: String { table.base.version }

    /// True when the state cluster plus the buttons does not fit inside 552 px. The first answer
    /// for a key is kept for the life of the cache: it never flips frame to frame. Choice rails
    /// key on their labels too (the option text is the button label, LensChoices).
    mutating func needsStacking(_ rail: LensRail, labels: [LensAction: String] = [:]) -> Bool {
        var k = Self.key(rail)
        if !labels.isEmpty { k += "|" + labels.keys.sorted { $0.rawValue < $1.rawValue }.map { labels[$0] ?? "" }.joined(separator: "/") }
        if let cached = stacked[k] { return cached }
        let decision = table.width(rail, labels: labels) > LensMetrics.railMaxWidth
        stacked[k] = decision
        return decision
    }

    /// Applies the cached decision to a frame (sets `stackedRail`).
    mutating func apply(_ frame: LensFrame) -> LensFrame {
        guard let rail = frame.rail else { return frame }
        var f = frame
        f.stackedRail = needsStacking(rail, labels: LensChoices.buttonLabels(for: frame))
        return f
    }
}
