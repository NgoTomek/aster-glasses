// Lens state model: which frame the CURRENT state calls for, card dwell/TTL, the
// send policy, and the wear policy (LENS_EXPERIENCE.md §3.3, §4, §9). Owner: P2.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Times are seconds
// on a monotonic clock supplied by the caller (ProbeClock in the app, literals in
// tests). Nothing here talks to DAT; Glasses/LensController.swift drives it.
//
// Nothing here is hardware-verified. Every constant tagged [HW Hn] stays
// provisional until test Hn (§13.1) has run on the founder's glasses.

import Foundation

/// What the conversation (P3) tells the lens about itself. Pushed on every change.
struct VoiceLensSnapshot: Equatable, Sendable {
    var voice: VoiceState = .off
    /// Route qualifier ("Phone mic" / "Earbud mic") when the mic is not the glasses mic (§4.1).
    var routeQualifier: String?
    /// Echo cancellation failed on this route (G6): SPEAKING note "Pinch to stop" (§4.1).
    var halfDuplex = false
    /// Inside the 8 s follow-up window or strict-mode name heard: Hearing/Thinking may show (§4.3).
    var addressedTurn = false
    /// RESUMED chip topic for 3 s (§5.9).
    var resumedTopic: String?
    /// A late tool result is ready while the mic is closed / during a call (§5.10).
    var resultReadyTopic: String?
    /// Caption Aster: current caption line paced by played audio (§12). nil when off / not speaking.
    var caption: String?
    /// The current speaking turn has ended (player drained) at this time; drives TTL (§9.1).
    var speechEndedAt: Double?
    /// Aster is speaking while the mic is closed (a late result, a notice): the word stays the
    /// truthful "Mic off" but Stop is the primary (T4).
    var speakingWithMicClosed = false
    /// Count of the wearer's turns (speech_started, addressed or not). A change since a card went
    /// up means a new question was asked (§9.1 new-topic clearing).
    var wearerTurns = 0
    /// Quiet mode is in effect: every rail word reads "<Word> · Quiet" (docs/DISCRETION_SPEC.md §1).
    var quiet = false
    /// Offer the quiet toggle (Go quiet / Speak) as the rail-only Listening frame's secondary.
    var quietToggle = false
    /// The one search / research / look status line (big round requirement 4). Shown as the note
    /// row on rail-only frames only: never on a card, and never in place of the chip or a
    /// mic-truth note (paused, reconnecting, "Pinch to stop").
    var taskStatus: TaskStatusLine?
    /// Build B (BUILD_B_PLAN §3.2-§3.4, owner T): the task board, start order. With
    /// `LensStateSnapshot.taskBoardEnabled` the Activity panel (resting frames, no card) and the card
    /// frames' summary note are derived from it, replacing the single `taskStatus` line.
    var tasks: [TaskItem] = []
    /// "Off the record" for this conversation (MEMORY_SPEC §5.6): the rail note says `Off record`
    /// on rail-only frames, after the chip and the status line.
    var offRecord = false
    // Build A seams (docs/BUILD_A_PLAN.md §3.2). Producer: ConversationController.pushSnapshot (C).
    /// STABILITY_SPEC §1.2/§2.1: true for the snapshot pushed by a speaking-hold `release()` (Stop,
    /// buffer cleared, interrupt, addressed barge-in), so the governor sends the exit at once.
    var speakingReleased = false
    /// STABILITY_SPEC §3.3: addressed wearer speech starts (not raw `speech_started`); drives the
    /// new-topic card rule (A15).
    var addressedTurns = 0
    /// A voice memo is recording (owner M via C): the lens shows the REC dot and `Recording · Stop`.
    var memo: MemoLensState?
    /// Lens v2 live captions (founder 2 Oct): the conversation's finalised lines, newest last (C). Shown on
    /// resting v2 frames only while `lensCaptions` is on; v1 frames ignore them.
    var captions: [LensCaptionLine] = []
    /// s1025 r2 (item 6): why the mic is lost when it is not stale frames (the silent glasses mic): the fault frame
    /// that owns the lens says it. nil = the generic "Mic stopped".
    var micFault: LensMicFault?
}

/// s1025 r2 (item 6): the words of a mic fault the phone diagnosed (fact <= the icon line, way out <= the meta line).
struct LensMicFault: Equatable, Sendable {
    let fact: String
    let wayOut: String
}

/// STABILITY_SPEC §3.1 work slot: a running quick search or research, owned by the tool router
/// (owner Q) and drawn by the lens (owner L). Its life is the task's, not the voice state's.
struct LensWorkSlot: Equatable, Sendable {
    /// quick call_id or research call_id
    var taskId: String
    var lane: TaskStatusKind
    var topic: String
    /// Tool start (monotonic seconds).
    var since: Double
    /// Hide pinched for THIS task (sticky until the task ends).
    var hidden = false
    /// The banner has been on the lens for this task (set by LensController). A new banner waits for
    /// the speaking hold to end (§3.1); once up, talking only changes its rail.
    var bannerShown = false
    /// Patch A2 P4: what the task is doing now ("Searching · Pret menu", "Reading sources · …"); nil =
    /// the old "Checking <topic>" words. Facts only (TaskStatusPolicy.swift `ProgressPhase`).
    var phase: ProgressPhase?
    /// Patch A2 P4: the latest finished sentence of a research answer, <= 2 lines ("So far"); replaced,
    /// never appended. Drawn only once the banner is up (`bannerShown`).
    var soFar: [String] = []
    /// Patch M2 V4: the app's own banner words for a lens-owned task ("Finding a picture · Lisbon"); wins over
    /// the phase and "Checking <topic>".
    var label: String?
    /// Patch M4 (SPEC §3.5, §5): the tool's own `label` argument (`quick_search.label` / `research.label`, <= 20
    /// characters, "Pret prices"), set by the tool router (owner R). nil = the verb alone.
    var taskLabel: String?
    /// Patch M4 (SPEC §5 "Partial results"): rows that already landed for a grouped search ("Costa · £3.10"), drawn
    /// under the banner as they arrive (owner R fills them from the sibling results; values never invented here).
    var partialRows: [VisualRow] = []

    init(taskId: String, lane: TaskStatusKind, topic: String, since: Double, hidden: Bool = false, bannerShown: Bool = false,
         phase: ProgressPhase? = nil, soFar: [String] = [], label: String? = nil, taskLabel: String? = nil) {
        self.taskId = taskId
        self.lane = lane
        self.topic = topic
        self.since = since
        self.hidden = hidden
        self.bannerShown = bannerShown
        self.phase = phase
        self.soFar = soFar
        self.label = label
        self.taskLabel = taskLabel
    }

    /// The banner's one row: the app's label, else the progress phase, else "Checking <topic>".
    /// Patch M4 (SPEC §5): the app's label, else the phase words with the task label, else the tool verb with the task
    /// label. `topic` (the model's query) is never drawn: "Searching · Pret prices" or "Searching".
    var bannerText: String {
        label ?? phase?.lensText(label: taskLabel) ?? LensFrames.workingText(label: taskLabel, lane: lane)
    }
}

/// Patch M2 V12 (I-C1): how long the card on the lens has been up while nobody was speaking, and whether its own
/// reply was heard. LensController feeds it every voice change; `CardRetention.shouldClear` (owner C) decides.
/// Pure, so the fac0e3b5 replay can be run without the lens.
struct CardSeenClock: Equatable, Sendable {
    private(set) var heard = true
    private(set) var quietSeconds: Double = 0
    private(set) var quietSince: Double?

    init() {}

    /// Nobody is speaking: not Aster (speaking, or speaking with the mic closed) and not the wearer (hearing).
    static func isQuiet(_ v: VoiceState, speakingWithMicClosed: Bool) -> Bool {
        if speakingWithMicClosed { return false }
        switch v {
        case .speaking, .hearing: return false
        default: return true
        }
    }

    /// A card went up (or came back on request) at `now` with the voice in `quiet`.
    mutating func install(quiet: Bool, now: Double) {
        heard = true
        quietSeconds = 0
        quietSince = quiet ? now : nil
    }

    /// The voice changed at `now` (called before the new state applies).
    mutating func voice(quiet: Bool, now: Double) {
        if let since = quietSince, !quiet {
            quietSeconds += max(0, now - since)
            quietSince = nil
        } else if quiet, quietSince == nil {
            quietSince = now
        }
    }

    /// The card's expected reply ended with `cause` ("cancel" = the wearer spoke over it: never heard).
    mutating func expectationEnded(cause: String) {
        if CardRetention.unheard(expectSpeechCause: cause) { heard = false }
    }

    mutating func clear() { self = CardSeenClock() }

    /// Seconds up while nobody was speaking, until `now`.
    func seconds(at now: Double) -> Double { quietSeconds + (quietSince.map { max(0, now - $0) } ?? 0) }
}

/// The card currently owned by the lens controller (one at a time).
struct LensCardSlot: Equatable, Sendable {
    /// The card frame. Its rail is re-derived on every send: Stop while Aster speaks, else the
    /// resting rail (§6.2) under the current state word.
    let card: LensFrame
    let sentAt: Double
    /// Pinned kinds (steps, checklist, paged list) are exempt from TTL (§9.1).
    let pinned: Bool
    /// Paging position (list page / step index / checklist item).
    var position: Int = 0
    var total: Int = 1
    /// App-fixed lifetime (e.g. the 4 s "All N done" card, §5.5); overrides the TTL rule.
    var fixedDeadline: Double?
    /// App-chosen resting rail (app-owned cards); nil = the catalogue's rail for the content.
    var restingRail: LensRail?
    /// STABILITY_SPEC §3.3 `expectSpeech`: the card went up with `Speaking · Stop` before the reply's
    /// audio; until this time the rail derives as if Aster were speaking. nil = not expecting speech.
    var expectSpeechUntil: Double?
    /// Patch M4 (SPEC §3.1 rule 1, §3.7): where the card came from. `recent` / `last` / `kept` keep only
    /// `origin.mayBeRemembered` (tool, provider, picture). Set by LensController from `ValidatedCard.origin` or the
    /// app card's own origin.
    var origin: LensOrigin = .tool
    /// Patch M4: the answer type when known (`.score` rides on `.fact` with a heading-style hero, SPEC §3.4).
    var visual: VisualKind?
    /// Patch M4 (SPEC §4.2 rule 1): the rail word a picture view froze at install (mic open = Listening, else Mic
    /// off). nil = Listening. Only read for picture, full-screen and zoom views.
    var frozenWord: StateWord?
}

/// Everything the deriver needs at one instant.
struct LensStateSnapshot: Equatable, Sendable {
    var voice = VoiceLensSnapshot()
    var availability: LensAvailability = .idle
    var card: LensCardSlot?
    /// A card cleared < 2 min ago (STANDBY `[Last card]`).
    var lastCardClearedAt: Double?
    var lensPosition: LensPosition = .low
    var now: Double = 0
    /// The RESUMED chip shows until this time (3 s after the topic first appeared, §5.9).
    /// nil = no expiry known (the chip shows while `voice.resumedTopic` is set).
    var chipUntil: Double?
    /// The wearer pinched Hide on the WORKING card: only the rail shows until WORKING ends (§5.10).
    var workingCardHidden = false
    /// STABILITY_SPEC §3.1: the running task's banner slot (owner L). With `workSlotEnabled` the
    /// banner comes from this slot only; `workingCardHidden` is the old voice-state path's Hide.
    var work: LensWorkSlot?
    // Build A switches and inputs (LensController sets them from ExperienceSettings). Defaults keep
    // the pre-Build A behaviour so a bare snapshot derives today's frames.
    /// `flagWorkSlot`: the banner is the work slot; the voice state `.working` no longer draws it.
    var workSlotEnabled = false
    /// A15 `cardsUntilTopicChange`: `Listening · Pause · Again` while a cleared card can come back.
    var cardsUntilTopicChange = false
    /// Voice memos on: `Record` is the secondary of the rail-only `Mic off · Talk` frame.
    var recordOffered = false
    /// Tasks whose result card was installed: their "Search done" status note is not drawn (§3.2).
    var cardDeliveredTaskIds: [String] = []
    /// Build B `flagTaskBoard`: the Activity panel and the summary note replace the status line. Default
    /// off so a bare snapshot derives Build A's frames.
    var taskBoardEnabled = false
}

enum LensFrameDeriver {
    /// The frame the current state calls for (§4.1 "Lens frame" column), or nil when nothing
    /// should be on the lens (OFF, ENDED, dismissed, hidden, lost, display not started).
    /// An expired card is never revived (PM 8): the caller removes the slot at its deadline.
    static func frame(for s: LensStateSnapshot) -> LensFrame? {
        guard var f = baseFrame(for: s) else { return nil }
        // Quiet mode tag (docs/DISCRETION_SPEC.md §1) on whatever rail the state calls for. Patch M4: not on a frozen
        // picture rail (SPEC §4.2 rule 1: a rail change there would re-send the whole picture).
        let frozen = s.card.map { $0.card.id == f.id && freezesRail($0.card.content) } ?? false
        if s.voice.quiet, f.rail != nil, !frozen { f.rail?.quiet = true }
        return f
    }

    private static func baseFrame(for s: LensStateSnapshot) -> LensFrame? {
        switch s.availability {
        case .available, .cardsOff: break
        default: return nil
        }
        let voice = s.voice.voice
        let lift = s.lensPosition.lift

        // Fault states own the whole lens: a stale card over a dead channel would hide T2/T8.
        switch voice {
        case .off, .ended:
            return nil
        case .reconnecting(let attempt, let total):
            // Review fix (Build A): a memo keeps recording through a reconnect (memoSessionAlive), so the
            // lens keeps the honest REC note and its Stop (routed to the memo) instead of Retrying · Cancel.
            if let memo = s.voice.memo { return recordingFrame(nil, memo: memo, s, lift: lift) }
            return LensFrames.state(LensFrames.reconnectingRail,
                                    note: LensFrames.reconnectingNote(attempt: attempt, of: total),
                                    cls: .micTruth, lift: lift)
        case .offline:
            // §5.11 failed channel: "⚠ Can't reach Aster / Check phone signal" · Try again · Done.
            // App-owned problem frame: shown even with "Show cards: Off" (it is the state).
            var f = LensFrames.offline(lift: lift)
            f.cls = .micTruth
            return f
        case .paused(.micLost):
            // §5.11 degraded channel: "! Mic lost / Nothing heard for 2 s" · Retry mic.
            // s1025 r2 (item 6): a fault the phone diagnosed (the silent glasses mic) says its own words.
            var f = s.voice.micFault.map {
                LensFrames.problem(id: LensFrames.micLost().id, glyph: .exclamationCircle, fact: $0.fact, wayOut: $0.wayOut,
                                   rail: LensFrames.micLostRail, lift: lift)
            } ?? LensFrames.micLost(lift: lift)
            f.cls = .micTruth
            return f
        default:
            break
        }

        // Precedence (STABILITY_SPEC §3.1, BUILD_A_PLAN §4 M -> L): faults (above) > a recording
        // memo > Looking > card > work banner > state.
        let base: LensFrame?
        if case .looking = voice {
            // Looking (vision spec §9.5) owns the lens while the camera runs: the Looking card with
            // Cancel primary, whatever card was up (the controller clears that card on entry).
            base = stateFrame(s, lift: lift)
        } else if let slot = s.card, s.availability == .available {
            base = cardFrame(slot, s, lift: lift)
        } else if s.workSlotEnabled, let banner = bannerFrame(s, lift: lift) {
            base = banner
        } else {
            base = stateFrame(s, lift: lift)
        }
        if let memo = s.voice.memo { return recordingFrame(base, memo: memo, s, lift: lift) }
        return base
    }

    // MARK: Voice memo (Build A, BUILD_A_PLAN §5 L item 8)

    /// While a memo records: `Recording · Stop` and the note `● REC m:ss` on every frame; a card or
    /// banner under it keeps its plate. Stop on this rail stops the memo (routed by C). Patch A1: on the
    /// rail-only REC frame the time moves in 1 s steps (one REC-note-only repaint per second, see
    /// `LensChange.recTick`); over a card or banner plate it stays at 5 s steps [HW H4]. The `●` glyph is
    /// unproven on DAT [HW H1].
    static func recordingFrame(_ base: LensFrame?, memo: MemoLensState, _ s: LensStateSnapshot, lift: Double) -> LensFrame {
        var f = base ?? LensFrames.state(LensFrames.recordingRail, cls: .micTruth, lift: lift)
        if f.content == nil { f.id = "state:\(StateWord.recording.rawValue)" }
        f.rail = LensFrames.recordingRail
        let step = f.content == nil ? LensTiming.recNoteStep : LensTiming.recNoteStepOverCard
        f.note = LensFrames.recNote(elapsed: s.now - memo.since, step: step)
        f.cls = .micTruth
        f.lift = lift
        return f
    }

    // MARK: Work banner (STABILITY_SPEC §3.1)

    /// The banner for the running task, or nil. It shows 0.7 s after the tool start, and a new banner
    /// waits for the speaking hold to end (the preamble). Its rail follows the voice and mic truth:
    /// Speaking · Stop, Mic off · Stop (Aster speaks with the mic closed), Mic off · Hide · Cancel (mic
    /// closed), else Working · Hide · Cancel. A hidden banner is the rail-only `Working · Hide ·
    /// Cancel` frame with the status note, while the mic is open and Aster is not speaking.
    static func bannerFrame(_ s: LensStateSnapshot, lift: Double) -> LensFrame? {
        guard let w = s.work, s.now - w.since >= LensTiming.workingCardDelay - 1e-9 else { return nil }
        let v = s.voice
        let asterSpeaking = v.voice == .speaking || v.speakingWithMicClosed
        if w.hidden {
            switch v.voice {
            case .listening, .hearing, .thinking, .working:
                return LensFrames.state(LensFrames.workingRail, note: statusNote(s) ?? routeNote(v), cls: .content, lift: lift)
            default:
                return nil
            }
        }
        if !w.bannerShown && asterSpeaking { return nil }
        // Patch A2 P4: the phase words; once the banner is up, a research "So far" block may replace
        // the one-row plate (same card id, same rail, so the governor rate-limits it as a phase change).
        var f = w.bannerShown && !w.soFar.isEmpty
            ? LensFrames.workingSoFar(id: LensFrames.workingCardId, phase: w.bannerText, lines: w.soFar, lift: lift)
            : LensFrames.working(id: LensFrames.workingCardId, text: w.bannerText, lift: lift)
        switch v.voice {
        case .speaking:
            f.rail = LensFrames.speakingRail
            f.note = speakingNote(v, status: nil)
            f.cls = .micTruth
        case .paused, .standby:
            f.rail = v.speakingWithMicClosed ? LensFrames.micOffStopRail : LensFrames.bannerMicOffRail
            f.note = routeNote(v)
            f.cls = .micTruth
        case .connecting:
            f.rail = LensRail(.connecting, primary: .hide, secondary: .cancel)
            f.note = routeNote(v)
            f.cls = .micTruth
        default:
            f.rail = LensFrames.workingRail
            f.note = routeNote(v)
            f.cls = .content
        }
        return f
    }

    // MARK: Activity panel (Build B, BUILD_B_PLAN §3.4; TASKS spec §2)

    /// Stable id of the panel frame: a word change on its rail is a rail change, not new content.
    static let panelFrameId = "panel:activity"

    /// The idle Activity panel: a resting frame (Listening, Mic off, Standby, Paused, and Hearing /
    /// Thinking / Speaking so the lines never flap while the conversation moves) with no card up and at
    /// least one visible task line. Up to 3 lines (`TaskCopy.panelLines`) in the content area (no card
    /// plate), the rail stacked; the primary stays the state's own and one second target may join it.
    static func panelFrame(_ s: LensStateSnapshot, lift: Double) -> LensFrame? {
        guard s.taskBoardEnabled, s.card == nil else { return nil }
        let lines = TaskCopy.panelLines(s.voice.tasks, now: s.now)
        guard !lines.isEmpty else { return nil }
        // Patch M2 V10 (audit-lens-ui L5c: Speaking -> Activity panel -> Working banner drew 3 frames in 1.5 s per
        // search start): one running task with its banner coming is the banner's job, not a panel's.
        if singleRunningTask(s) { return nil }
        let v = s.voice
        var rail: LensRail
        let note: LensNote?
        var cls: FrameClass = .micTruth
        switch v.voice {
        case .listening:
            rail = LensFrames.listeningRail(quietToggle: s.voice.quietToggle, quiet: s.voice.quiet)
            note = chipNote(s) ?? offRecordNote(v) ?? routeNote(v)
        case .working where s.workSlotEnabled:
            rail = LensFrames.listeningRail(quietToggle: s.voice.quietToggle, quiet: s.voice.quiet)
            note = chipNote(s) ?? routeNote(v)
        case .hearing:
            rail = mayShowCosmetic(s) ? LensFrames.hearingRail
                                      : LensFrames.listeningRail(quietToggle: s.voice.quietToggle, quiet: s.voice.quiet)
            note = routeNote(v)
            cls = .cosmetic
        case .thinking:
            rail = mayShowCosmetic(s) ? LensFrames.thinkingRail
                                      : LensFrames.listeningRail(quietToggle: s.voice.quietToggle, quiet: s.voice.quiet)
            note = routeNote(v)
            cls = .cosmetic
        case .speaking:
            rail = LensFrames.speakingRail
            note = speakingNote(v, status: nil)
        case .paused(.micLost):
            return nil
        case .paused:
            rail = v.speakingWithMicClosed ? LensFrames.micOffStopRail : LensFrames.pausedRail
            note = v.resultReadyTopic.map(LensFrames.resultReadyNote(topic:)) ?? LensFrames.pausedNote
        case .standby:
            rail = v.speakingWithMicClosed ? LensFrames.micOffStopRail : LensFrames.standbyRail(lastCard: lastCardOffered(s))
            note = v.resultReadyTopic.map(LensFrames.resultReadyNote(topic:))
        default:
            return nil
        }
        // §3.4 rail: one second target, never a button inside a line; only beside Talk / Pause.
        if rail.primary == .talk || rail.primary == .pause {
            if let second = panelSecondTarget(s.voice.tasks) {
                rail = LensRail(rail.word, primary: rail.primary, secondary: second, quiet: rail.quiet)
            }
        }
        var f = LensFrame(id: panelFrameId, cls: cls, content: .activity(lines: lines), note: note.map(LensFrames.fittedNote),
                          rail: rail, lift: lift)
        f.stackedRail = true
        return f
    }

    /// Patch M2 V10: exactly one task on the board, it is running, and it owns the work slot (its banner follows
    /// within 0.7 s of the tool start, so a panel would only flash in between).
    static func singleRunningTask(_ s: LensStateSnapshot) -> Bool {
        let visible = s.voice.tasks.filter { $0.isRunning || ($0.state == .done && !$0.opened) }
        guard visible.count == 1, visible[0].isRunning, s.workSlotEnabled, let w = s.work, !w.hidden else { return false }
        return w.taskId == visible[0].id
    }

    /// The panel's second focus target (§3.4): `Open` when a done task is unopened; `Cancel` when exactly
    /// one cancellable task (quick check / longer look) runs and nothing is ready; else none. (`Stop`
    /// during a memo is the recording frame's own rail.)
    static func panelSecondTarget(_ tasks: [TaskItem]) -> LensAction? {
        if tasks.contains(where: { $0.state == .done && !$0.opened && $0.resultRef?.showable == true }) { return .open }
        let running = tasks.filter(\.isRunning)
        if running.count == 1, running[0].kind == .quick || running[0].kind == .longerLook { return .cancel }
        return nil
    }

    /// The card frames' one note row with the board on (§3.4): "2 running · 1 ready", or nil.
    static func summaryNote(_ s: LensStateSnapshot) -> LensNote? {
        guard s.taskBoardEnabled, let text = TaskCopy.summaryNote(s.voice.tasks, now: s.now) else { return nil }
        return LensNote(TaskCopy.summaryGlyph(s.voice.tasks), text, channel: .status)
    }

    // MARK: State frames (no card)

    private static func stateFrame(_ s: LensStateSnapshot, lift: Double) -> LensFrame? {
        let v = s.voice
        if let panel = panelFrame(s, lift: lift) { return panel }
        switch v.voice {
        case .connecting:
            // Plan D7: the mic opens only once the call is up, so the rail never says Listening yet.
            // Pause withdraws the Talk (the call connects with the mic closed).
            return LensFrames.state(LensFrames.connectingRail, note: statusNote(s) ?? routeNote(v), cls: .micTruth, lift: lift)
        case .listening:
            return listeningFrame(s, lift: lift)
        case .hearing:
            guard mayShowCosmetic(s) else { return listeningFrame(s, lift: lift) }
            return LensFrames.state(LensFrames.hearingRail, note: statusNote(s) ?? routeNote(v), cls: .cosmetic, lift: lift)
        case .thinking:
            guard mayShowCosmetic(s) else { return listeningFrame(s, lift: lift) }
            return LensFrames.state(LensFrames.thinkingRail, note: statusNote(s) ?? routeNote(v), cls: .cosmetic, lift: lift)
        case .working where s.workSlotEnabled:
            // STABILITY_SPEC §3.1: the banner is the work slot's (`bannerFrame`); the voice state only
            // says a tool runs, for the phone and the Live Activity. The status note keeps the topic.
            return listeningFrame(s, lift: lift)
        case .working(let topic):
            // §5.10 working card ("Checking <topic>", static, Hide · Cancel). WORKING lasts from
            // 0.7 s to the 10 s hand-back (P3), so the hand-back replaces the card by the rail.
            // After Hide the rail keeps saying Working with the same controls (Hide never throws
            // work away).
            if !s.workingCardHidden, !topic.isEmpty {
                // Patch M4 (SPEC §5): the voice state's topic is the query: the verb only.
                var f = LensFrames.working(id: LensFrames.workingCardId, text: LensFrames.workingText(label: nil), lift: lift)
                f.note = routeNote(v)
                return f
            }
            return LensFrames.state(LensFrames.workingRail, note: statusNote(s) ?? routeNote(v), cls: .content, lift: lift)
        case .looking:
            // The Looking card is the capture indicator on the lens: shown even with "Show cards:
            // Off" (it is the state, like the problem frames), never hidden by Hide.
            // Patch M4 Step 6 (SPEC §5): the verb alone; the topic comes from the wearer's question (never drawn).
            var f = LensFrames.looking(text: LensFrames.lookingText(topic: ""), lift: lift)
            f.note = routeNote(v)
            return f
        case .speaking:
            // A5: the task line survives Speaking (after the mic-truth "Pinch to stop" cue).
            return LensFrames.state(LensFrames.speakingRail, note: speakingNote(v, status: statusNote(s)), cls: .micTruth, lift: lift)
        case .paused:
            let note = v.resultReadyTopic.map(LensFrames.resultReadyNote(topic:)) ?? LensFrames.pausedNote
            if v.speakingWithMicClosed {
                // T4: Aster talks with the mic closed (late result, notice): the word stays the
                // truthful "Mic off", but one pinch stops it.
                return LensFrames.state(LensFrames.micOffStopRail, note: note, cls: .micTruth, lift: lift)
            }
            let rail = s.recordOffered ? LensFrames.pausedRecordRail : LensFrames.pausedRail
            return LensFrames.state(rail, note: note, cls: .micTruth, lift: lift)
        case .standby:
            let note = v.resultReadyTopic.map(LensFrames.resultReadyNote(topic:)) ?? statusNote(s)
            if v.speakingWithMicClosed {
                return LensFrames.state(LensFrames.micOffStopRail, note: note, cls: .micTruth, lift: lift)
            }
            let last = lastCardOffered(s)
            let rail = !last && s.recordOffered ? LensFrames.pausedRecordRail : LensFrames.standbyRail(lastCard: last)
            return LensFrames.state(rail, note: note, cls: .micTruth, lift: lift)
        case .off, .ended, .reconnecting, .offline:
            return nil   // handled in frame(for:)
        }
    }

    private static func listeningFrame(_ s: LensStateSnapshot, lift: Double) -> LensFrame {
        var rail = LensFrames.listeningRail(quietToggle: s.voice.quietToggle, quiet: s.voice.quiet,
                                            record: s.recordOffered && s.voice.memo == nil)
        // A15: while a cleared card can come back, `Again` (Last card) replaces the quiet toggle (or,
        // Patch A1, the Record button) for that short window.
        if s.cardsUntilTopicChange, lastCardOffered(s) {
            rail = LensRail(.listening, primary: .pause, secondary: .lastCard, quiet: s.voice.quiet)
        }
        return LensFrames.state(rail, note: railNote(s), cls: .micTruth, lift: lift)
    }

    // MARK: Card frames

    /// Patch M4 (SPEC §4.2 rule 1): picture, full-screen and zoom views freeze the rail. A picture send costs 1.3-2.8 s
    /// (runN2), and mic-state, rail and entry repaints re-sent the whole frame 4-5 times per picture; on these views
    /// the rail keeps the word and buttons it went up with, listen / speak changes are earcons only, and leaving the
    /// view (close, a new card, the dashboard) restores the live rail in the same send. A fault state (reconnecting,
    /// offline, mic lost) and a recording memo still own the lens (`baseFrame`).
    static func freezesRail(_ content: LensContent?) -> Bool {
        switch content {
        case .picture?: return true
        case .pictureView(let v, _)?: return v.level.freezesRail
        default: return false
        }
    }

    private static func cardFrame(_ slot: LensCardSlot, _ s: LensStateSnapshot, lift: Double) -> LensFrame {
        var f = slot.card
        f.lift = lift
        let resting = restingRail(slot)
        if freezesRail(slot.card.content) {
            f.rail = LensRail(slot.frozenWord ?? .listening, primary: resting.primary, secondary: resting.secondary)
            f.note = nil
            f.cls = .content
            return f
        }
        let v = s.voice
        // STABILITY_SPEC §3.3 `expectSpeech`: the app is about to speak this result, so the card goes
        // up with the rail `.speaking` would derive (T4 primary from the start); the frame at audio
        // start is then identical and not re-sent. Falls back at `expectSpeechUntil` (the controller).
        if v.voice != .speaking, !v.speakingWithMicClosed, let until = slot.expectSpeechUntil, s.now < until {
            switch v.voice {
            case .listening, .hearing, .thinking, .working:
                f.rail = LensFrames.speakingRail
                f.note = speakingNote(v, status: nil)
                f.cls = .micTruth
                return f
            case .paused, .standby:
                f.rail = LensFrames.micOffStopRail
                f.note = v.resultReadyTopic.map(LensFrames.resultReadyNote(topic:))
                f.cls = .micTruth
                return f
            default:
                break
            }
        }
        switch v.voice {
        case .speaking:
            // T4: Stop is the primary whenever Aster talks; the card survives (§6.2).
            f.rail = LensFrames.speakingRail
            f.note = speakingNote(v, status: nil)
            f.cls = .micTruth
        case .paused, .standby:
            if v.speakingWithMicClosed {
                // T4: Stop is the primary whenever Aster talks, also with the mic closed.
                f.rail = LensFrames.micOffStopRail
            } else if slot.pinned || keepsOwnRail(slot.card.content) {
                // §9.1: pinned cards keep their own primary (Got it / Next) under Mic off.
                f.rail = LensRail(.micOff, primary: resting.primary, secondary: resting.secondary)
            } else {
                // §5.10: a result delivered while the mic is closed sits under `Mic off · [Talk]`.
                f.rail = LensRail(.micOff, primary: .talk, secondary: .done)
            }
            f.note = v.resultReadyTopic.map(LensFrames.resultReadyNote(topic:)) ?? summaryNote(s)
            f.cls = .micTruth
        case .working where s.workSlotEnabled:
            // The work slot owns "Working"; a card over it keeps its Listening rail (mic open).
            f.rail = LensRail(.listening, primary: resting.primary, secondary: resting.secondary)
            f.note = routeNote(v) ?? summaryNote(s)
            f.cls = .micTruth
        case .working:
            f.rail = LensRail(.working, primary: resting.primary, secondary: resting.secondary)
            f.note = routeNote(v)
            f.cls = .content
        case .looking:
            f.rail = LensFrames.lookingRail
            f.note = routeNote(v)
            f.cls = .content
        case .connecting:
            f.rail = LensRail(.connecting, primary: resting.primary, secondary: resting.secondary)
            f.note = routeNote(v)
            f.cls = .micTruth
        case .listening, .hearing, .thinking:
            // Side-talk quiet and focus safety: Hearing never replaces a card's rail (§3.3, §4.3). Patch M2 V10
            // (audit-lens-ui L5b: 36 % of sends repainted a card only because the rail word changed): Thinking
            // does not either, under any card; the rail is fixed for the card's life except for mic truth and
            // Stop while Aster speaks (T2, T4). Build B: the board's summary note.
            f.rail = LensRail(.listening, primary: resting.primary, secondary: resting.secondary)
            f.note = routeNote(v) ?? summaryNote(s)
            f.cls = .micTruth
        case .off, .ended, .reconnecting, .offline:
            break   // unreachable: handled in frame(for:)
        }
        return f
    }

    /// The card's rail once speech has ended (§6.2): the app's explicit rail, else the catalogue's.
    static func restingRail(_ slot: LensCardSlot) -> LensRail {
        if let rail = slot.restingRail { return rail }
        guard let content = slot.card.content else { return LensRail(.listening, primary: .done) }
        return LensFrames.restingRail(for: content, hasSources: hasSourceProvenance(content))
    }

    /// `[Sources]` is offered only when the card's provenance came from resolved `source_ids` (§5.1).
    static func hasSourceProvenance(_ content: LensContent) -> Bool {
        switch content {
        case .answer(_, _, let p), .compare(_, _, _, let p): return p?.glyph == .globeWesternHemisphere
        case .figure(_, _, let p): return p.glyph == .globeWesternHemisphere
        default: return false
        }
    }

    /// Cards whose secondary is an outcome control (Undo / Forget / Save) or that are app work
    /// in progress keep their own rail when the mic closes.
    private static func keepsOwnRail(_ content: LensContent?) -> Bool {
        switch content {
        case .memory, .working, .looking, .problem, .nonceTest, .pairingCode, .choices: return true
        // Wave 2 capture (critique B3): Add · Cancel, the picks, Done · Undo and Hide · Cancel stay under Mic off.
        case .capture: return true
        default: return false
        }
    }

    // MARK: Notes (one row at most, §3.2)

    private static func routeNote(_ v: VoiceLensSnapshot) -> LensNote? {
        guard let q = v.routeQualifier, !q.isEmpty else { return nil }
        return LensFrames.routeNote(q)
    }

    /// On a half-duplex route (G6 echo test failed) "Pinch to stop" is the only cue that voice
    /// barge-in is off there: it wins over everything and is never dropped by the height fit.
    /// A5 (BACKLOG): on a rail-only Speaking frame the task status line comes next, so the search /
    /// research line never disappears while Aster talks; then the caption, then the route note.
    private static func speakingNote(_ v: VoiceLensSnapshot, status: LensNote?) -> LensNote? {
        if v.halfDuplex { return LensFrames.pinchToStopNote }
        if let status { return status }
        if let caption = v.caption, !caption.isEmpty { return LensFrames.captionNote(caption) }
        return routeNote(v)
    }

    /// Note row of a rail-only frame: the RESUMED chip, then the status line, then the route note
    /// (V request 1; T2 mic-truth notes are placed by their own states and never come here).
    private static func railNote(_ s: LensStateSnapshot) -> LensNote? {
        chipNote(s) ?? statusNote(s) ?? offRecordNote(s.voice) ?? routeNote(s.voice)
    }

    private static func offRecordNote(_ v: VoiceLensSnapshot) -> LensNote? {
        v.offRecord ? LensFrames.offRecordNote : nil
    }

    private static func statusNote(_ s: LensStateSnapshot) -> LensNote? {
        // Build B: the board's summary replaces the single status line (the panel shows the lines).
        if s.taskBoardEnabled { return summaryNote(s) }
        // STABILITY_SPEC §3.2: "Search done · …" is not drawn for a task whose result card was
        // installed (the card is the outcome). "Search failed" still shows: it carries information.
        if let line = s.voice.taskStatus, line.phase == .done, s.cardDeliveredTaskIds.contains(line.id) { return nil }
        return LensFrames.taskStatusNote(s.voice.taskStatus, now: s.now)
    }

    private static func chipNote(_ s: LensStateSnapshot) -> LensNote? {
        guard let topic = s.voice.resumedTopic, !topic.isEmpty else { return nil }
        if let until = s.chipUntil, s.now >= until { return nil }
        return LensFrames.resumedChip(topic: topic)
    }

    static func lastCardOffered(_ s: LensStateSnapshot) -> Bool {
        guard let at = s.lastCardClearedAt else { return false }
        return s.now - at < LensTiming.lastCardOffer
    }

    // MARK: Dwell (§9.1)

    /// When should the current card clear (§9.1)? nil = pinned / no card / cleared by state.
    /// TTL = max(5, 0.35 × words + 3) × cardTime, capped at 16 s, counted from the end of
    /// speech, and never more than 19 s after the send [HW H4]. The offer card clears after
    /// 10 s; Saved / Forgotten cards after the Undo window.
    /// A15 (`untilTopicChange`): a content card stays until the next addressed topic (the controller's
    /// new-topic rule), Done, or 60 s from its send; memory cards keep their own clocks.
    static func cardDeadline(slot: LensCardSlot?, speechEndedAt: Double?, words: Int, scale: CardTimeScale,
                             undo: UndoWindow = .s8, untilTopicChange: Bool = false) -> Double? {
        guard let slot else { return nil }
        if let fixed = slot.fixedDeadline { return fixed }
        // Patch A2 P3: a picture card (one page or several) stays until Done, a newer card, or 60 s
        // from its send (A15's limit), whether or not its pages made the slot pinned.
        if case .picture = slot.card.content { return slot.sentAt + LensTiming.cardUntilTopicChange }
        // Patch M4 (SPEC §4.3): a full-screen / zoom view likewise; every zoom, pan or Next is a new send and restarts it.
        if case .pictureView = slot.card.content { return slot.sentAt + LensTiming.cardUntilTopicChange }
        // Track cal (Critique m18): the calendar frame (a day or a week to read) gets the picture rule, 60 s from its
        // send, whatever "cards until topic change" says (5-16 s is too short for a week).
        if case .agenda = slot.card.content { return slot.sentAt + LensTiming.cardUntilTopicChange }
        // Wave 2 leave-now (critique C6): the leave card lives a fixed 60 s from its send, whatever "cards until topic
        // change" says (with it off the card would get the 19 s hard stop); its relative hero is right for that long.
        if case .leave = slot.card.content { return slot.sentAt + LensTiming.cardUntilTopicChange }
        // Wave 2 capture (critique B3): the Add and pick cards end 18 s after the send, before the display dims (the item
        // then waits on the phone); Added lasts the Undo window, Removed and "Adds when you unlock" 6 s; reading has none.
        if case .capture(let card) = slot.card.content { return card.deadline(sentAt: slot.sentAt, undo: undo.seconds) }
        guard !slot.pinned else { return nil }
        switch slot.card.content {
        case .memory(.offer, _, _), .memory(.offerPrivate, _, _), .memory(.updateOffer, _, _):
            // Memory v2 (MEMORY_SPEC §5.3): every offer-shaped card clears after 10 s of silence.
            return slot.sentAt + LensTiming.offerSilence
        case .memory(.saved, _, _), .memory(.forgotten, _, _), .memory(.updated, _, _):
            // Updated carries Undo like Saved (BUILD_PLAN §6 M2 item 6).
            return slot.sentAt + undo.seconds
        case .working, .looking, .nonceTest, .pairingCode, .none:
            return nil
        default:
            break
        }
        if untilTopicChange { return slot.sentAt + LensTiming.cardUntilTopicChange }
        let ttl = min(LensTiming.ttlCap,
                      max(LensTiming.ttlFloor, LensTiming.ttlPerWord * Double(max(0, words)) + LensTiming.ttlBase) * scale.factor)
        let hardStop = slot.sentAt + LensTiming.ttlMaxAfterSend
        guard let ended = speechEndedAt else { return hardStop }
        return min(max(ended, slot.sentAt) + ttl, hardStop)
    }

    /// Pinned cards: how long the position lives on the phone (§9.1): steps and checklist
    /// 30 min, a paged list 2 min, counted from the last input. nil when not pinned.
    static func pinnedDeadline(slot: LensCardSlot?, lastInputAt: Double) -> Double? {
        guard let slot, slot.pinned else { return nil }
        switch slot.card.content {
        case .checklist, .step: return lastInputAt + LensTiming.pinnedStepsTTL
        // Patch A2 P3: paged pictures keep the 60 s card limit, counted from the last page change.
        case .picture: return lastInputAt + LensTiming.cardUntilTopicChange
        default: return lastInputAt + LensTiming.pagedListTTL
        }
    }

    /// Words on the card plate (TTL input). Rail and button labels are not counted.
    static func wordCount(_ content: LensContent?) -> Int {
        func w(_ s: String?) -> Int { s?.split(whereSeparator: { $0 == " " || $0 == "\n" }).count ?? 0 }
        switch content {
        case .none: return 0
        // Patch M4 (SPEC §3.2, §3.4): points and place are read like an answer (title / name + every row); a full-screen or
        // zoom view is looked at, like a picture.
        case .points(let title, let rows): return w(title) + rows.reduce(0) { $0 + w($1.label) + w($1.value) }
        case .place(let place, let p): return w(place.name) + place.rows.reduce(0) { $0 + w($1.label) + w($1.value) } + w(p?.text)
        case .pictureView: return 3
        case .answer(let hero, let lines, let p): return w(hero) + lines.reduce(0) { $0 + w($1) } + w(p?.text)
        case .figure(let value, let caption, let p): return w(value) + w(caption) + w(p.text)
        case .compare(let topic, let rows, _, let p):
            return w(topic) + rows.reduce(0) { $0 + w($1.label) + w($1.value) } + w(p?.text)
        case .list(let topic, _, let items): return w(topic) + items.reduce(0) { $0 + w($1) }
        case .checklist(let current, let next, _, _): return w(current) + w(next) + 3
        case .step(_, _, let item): return 3 + w(item.doText) + w(item.expect)
        case .sources(let domains, _): return 3 + domains.count
        case .memory(let header, let fact, let meta): return w(header.text) + w(fact) + w(meta)
        case .working(let text), .looking(let text): return w(text)
        case .problem(_, let fact, let wayOut): return w(fact) + w(wayOut)
        case .nonceTest: return 3
        case .pairingCode: return 2
        // Big round placeholders (coordinator): V sets the final TTL inputs (CHART_SPEC §11 item 4).
        case .fact(let value, let label, let p, _): return w(value) + w(label) + w(p?.text)
        case .chart(let spec): return w(spec.title) + w(spec.takeaway) + 3
        case .pairingApprove: return 3
        // Choices: the prompt and every option (the wearer reads them all before pinching).
        case .choices(let prompt, let options, _): return w(prompt) + options.reduce(0) { $0 + w($1) }
        // Build B Activity panel (seam; owner T): the task lines.
        case .activity(let lines): return lines.reduce(0) { $0 + w($1.text) }
        // Patch A2 P3: a picture is looked at, not read; its lifetime is fixed (`cardDeadline`).
        case .picture(let caption, let source, _, _, _): return w(caption) + w(source) + 3
        // Track cal: the calendar frame's lifetime is fixed too (`cardDeadline`); its short list for the count.
        case .agenda(let a): return w(a.title) + a.legacyItems.reduce(0) { $0 + w($1) }
        // Wave 2 leave-now: the leave card's lifetime is fixed too (`cardDeadline`); its words for the count.
        case .leave(let l): return w(l.weightText)
        // Wave 2 capture: the capture card's lifetime is fixed too (`cardDeadline`); its words for the count.
        case .capture(let card): return w(card.weightText)
        }
    }

    /// Whether a Hearing-you / Thinking rail-only frame may be sent now (side-talk quiet, §4.3;
    /// no card up §9.2). Thinking over a 1-button card is decided in `cardFrame`.
    static func mayShowCosmetic(_ s: LensStateSnapshot) -> Bool {
        s.voice.addressedTurn && s.card == nil
    }

    /// The two frames differ only in their note row and the new note is a caption or the chip
    /// expired: such a change is cosmetic (merge window, held back under 2-button cards).
    static func isCosmeticChange(from old: LensFrame?, to new: LensFrame) -> Bool {
        guard let old, old.id == new.id, old.content == new.content, old.rail == new.rail,
              old.lift == new.lift, old.note != new.note else { return false }
        func cosmetic(_ n: LensNote?) -> Bool { n?.channel == .caption || n?.channel == .chip }
        return cosmetic(old.note) || cosmetic(new.note)
    }
}

/// Send discipline (§9.2) as pure decisions; the queue lives in LensDisplay (P2).
enum LensSendPolicy {
    /// Cosmetic frames are dropped while a card with 2 buttons is up (focus safety, §3.3).
    static func shouldDrop(_ next: LensFrame, current: LensFrame?) -> Bool {
        guard next.cls == .cosmetic, let current, !current.railOnly else { return false }
        return current.buttonCount >= 2
    }

    /// A newer frame replaces a frame still waiting in the queue (latest wins), except that a
    /// cosmetic frame never displaces a waiting content / mic-truth frame: it is dropped instead.
    static func mayReplaceWaiting(_ waiting: LensFrame, with next: LensFrame) -> Bool {
        !(next.cls == .cosmetic && waiting.cls != .cosmetic)
    }

    /// Delay before sending `next` (<= 2 sends/s; cosmetic frames wait out a 300 ms merge window
    /// counted from when they were requested). Mic-truth and content frames are never delayed by
    /// the merge window (T2, T4), only by the 2 sends/s rate.
    static func delay(for next: LensFrame, lastSendAt: Double?, now: Double, requestedAt: Double? = nil) -> Double {
        var wait: Double = 0
        if next.cls == .cosmetic {
            wait = LensTiming.cosmeticMerge - (requestedAt.map { now - $0 } ?? 0)
        }
        if let last = lastSendAt { wait = max(wait, LensTiming.minSendInterval - (now - last)) }
        return max(0, wait)
    }

    /// Keep-alive repaint is allowed (§9.3): setting on AND H4 passed AND mic open AND
    /// glasses battery > 15 % (unknown battery does not block). [HW H4, H13]
    /// Foundation patch F2-4: also while the conversation is WARM (paused / standby, mic closed, the warm time
    /// running): the lens must not dim to blank while a conversation is live or warm unless the wearer hides it
    /// (the caller passes `conversationWarm` only for a live conversation whose lens is not hidden).
    static func keepAliveAllowed(settingOn: Bool, h4Passed: Bool, micOpen: Bool, batteryPercent: Int?,
                                 conversationWarm: Bool = false) -> Bool {
        settingOn && h4Passed && (micOpen || conversationWarm) && (batteryPercent ?? 100) > 15
    }

    /// Keep-alive and the card on the lens (§9.3): no card, or a pinned card for at most 2 min
    /// since its last input. A normal card is left to its TTL.
    /// FIX_PLAN §2.4: no `display.start()` while the glasses' display app (DWA) is unreachable or
    /// wedged. A fresh session after a fault may try once (`pendingVerify`): that start decides.
    static func displayStartAllowed(dwa: DWAHealth) -> Bool {
        switch dwa {
        case .unknown, .ok, .pendingVerify: return true
        case .unreachable, .wedged: return false
        }
    }

    /// Foundation patch F2-6: an unpinned card is no longer always left to dim. Content cards now live 60 s
    /// (`cardsUntilTopicChange`), longer than the glasses' own 20 s dim, so keep-alive runs while the card's own
    /// deadline (`cardDeadline`, from `LensFrameDeriver.cardDeadline`) is in the future; nil (no deadline known) keeps
    /// the old rule (left to its TTL). Pinned cards keep the 2-minute cap. Visible effect depends on H4 [HW H4].
    static func keepAliveCardAllowed(slot: LensCardSlot?, lastInputAt: Double?, now: Double,
                                     cardDeadline: Double? = nil) -> Bool {
        guard let slot else { return true }
        // Wave 2 cloud bridge (crit B3): every send most likely puts the focus back on the first button [HW H3], so a
        // machine decision card is never repainted to keep the display awake (it dims while it waits; the coordinator's
        // task line, earcon and phone carry it).
        if slot.origin == .machine { return false }
        // Wave 2 capture (critique B3): nor is a capture card that asks (Add, a pick); it ends at 18 s instead.
        if CaptureCard.asks(slot.card.content) { return false }
        guard slot.pinned else {
            guard let deadline = cardDeadline else { return false }
            return now < deadline
        }
        return now - (lastInputAt ?? slot.sentAt) <= LensTiming.keepAlivePinnedMax
    }
}

/// Kinds of a device-session stop the app did not request (FIX_PLAN §3.2, §10 item 1).
enum UnrequestedStopKind: String, Sendable, Equatable, CaseIterable {
    case folded, disconnected, doffed, glassesEnded, stoppedNoReason

    /// The lifecycle policy's end kind for this stop.
    var endKind: SessionEndKind {
        switch self {
        case .folded: return .folded
        case .disconnected: return .disconnected
        case .doffed: return .doffed
        case .glassesEnded: return .glassesEnded
        case .stoppedNoReason: return .stoppedNoReason
        }
    }
}

/// Patch M4 wear fix: one wear-sensor decision for the probe log (`wear_doff`). No content, states and times only.
struct WearDoffDecision: Equatable, Sendable {
    /// "doff_ignored_hinge_open", "pause_hinge_closed", "pause_sustained", "pause_ceiling", "end_sustained",
    /// "doff_clock_started", "donned",
    /// "wearer_<kind>" (speech / talk / pinch ...).
    let decision: String
    let hinge: String
    /// Seconds of quiet doff at the decision.
    let quietS: Double
    /// A sustained-doff pause had been emitted for this doff.
    var paused: Bool = false
}

/// Foundation patch F2-5: what counts as voice energy on the glasses HFP mic (PURE). The input is WebRTC's sent-track
/// `audioLevel` (0...1, after Apple's voice processing), the same number ProbeLog logs as `audio_levels.in`. In the
/// 2 Oct logs (boots fac0e3b5, df751234, 76fb6750) it was mostly 0.03-0.3 inside the server's speech_started /
/// speech_stopped and below 0.006 for 90 % of the silent samples, so 0.02 separates them [HW: measured on HFP only,
/// one wearer]. Samples while Aster's own reply plays are ignored (echo residue is not the wearer). Energy never
/// drives the voice state (T2, PM 3): it only keeps a misread doff from pausing a wearer who is talking, and it never
/// extends the privacy ceiling.
enum VoiceEnergy {
    static let threshold: Double = 0.02
    /// A `wearer_voice_energy` decision is logged only after a quiet stretch this long.
    static let logAfterQuiet: Double = 5

    static func isVoice(level: Double, micOpen: Bool, playoutActive: Bool) -> Bool {
        micOpen && !playoutActive && level.isFinite && level >= threshold
    }
}

/// Wear-session policy (§4.2, §4.4): DonState / HingeState / DeviceSessionState / errors ->
/// directives for the conversation. Inputs are the DAT case names as strings so this file
/// stays DAT-free. Device-session stops go through `classifyUnrequestedStop` and
/// `sessionStopped` (FIX_PLAN §3): only a fold or a long doff ends the conversation. `.unknown` don or hinge never gates anything, and nothing is ever sent or
/// opened on don (T1, G9).
struct WearPolicy: Equatable, Sendable {
    /// When the glasses were doffed inside a live conversation (nil = donned / unknown).
    private(set) var doffedAt: Double?
    /// When the device session reported `.paused` inside a live conversation (H8 3-second rule).
    private(set) var systemPausedAt: Double?
    /// A PAUSED directive was emitted for the current system pause (so `.started` shows Talk).
    private(set) var systemPauseEmitted = false
    /// H8 result: notifications also produce `.paused` -> close only after 3 s [HW H8].
    var notificationsPauseSession = false
    /// Last reported states ("unknown" until reported).
    private(set) var don = "unknown"
    private(set) var hinge = "unknown"
    private(set) var thermal = "unknown"
    /// Notice ids already emitted this wear (spoken at most once per wear, §4.4).
    private(set) var noticesThisWear: Set<String> = []
    private(set) var batteryLowEmitted = false
    /// Last end directive (suppresses a second end for the same event, e.g. fold + stopped).
    private(set) var lastEndAt: Double?
    /// Patch M4 wear fix: the last wearer speech / Talk / pinch (seconds). While the glasses report doffed
    /// with the hinge open, the doff clock runs from the later of the doff and this.
    private(set) var lastWearerActivityAt: Double?
    /// Patch M4 wear-fix review: the last deliberate wearer act (Talk / pinch; not speech). Speech heard through a
    /// mic left on a table (other people, a TV) also restarts the quiet clock, so speech alone may keep the mic
    /// open on a doffed reading for at most `doffSpeechCeiling` after the doff or the last deliberate act.
    private(set) var lastDeliberateActivityAt: Double?
    /// Patch M4 wear fix: the sustained-doff pause was emitted for the current doff (reset by wearer activity
    /// or a don).
    private(set) var doffPauseEmitted = false
    /// Patch M4 wear fix: decisions for the probe log (`wear_doff`), drained by `takeDecisions()`.
    private(set) var decisions: [WearDoffDecision] = []
    /// Foundation patch F2-5: the last voice energy on the glasses mic (HFP input level above
    /// `VoiceEnergy.threshold` while the mic is open and Aster is not playing). Restarts the quiet clock like speech;
    /// never restarts the `doffSpeechCeiling` clock (privacy bound).
    private(set) var lastVoiceEnergyAt: Double?
    /// F2-5: something other than the wear sensor says the glasses really are off for the current doff: a DAT stop
    /// classified doffed / disconnected, or the glasses HFP dropping while Aster's audio session is up. Only then may a
    /// hinge-open doff END the conversation (`end_sustained`). Reset by a don, a fold or a new doff.
    private(set) var doffCorroborated = false

    /// Two end directives closer than this are one event.
    static let endDedupSeconds: Double = 5
    /// Patch M4 wear fix (runN5: the wear sensor reported doffed for minutes while the wearer talked through the
    /// glasses mic): with the hinge open a doff only pauses after this long with no wearer speech / Talk / pinch.
    static let sustainedDoffPause: Double = 45
    /// Patch M4 wear-fix review (privacy bound): on a doffed reading with the hinge open, speech alone keeps the
    /// mic open at most this long after the doff or the wearer's last Talk / pinch; then it pauses
    /// (`pause_ceiling`). A Talk or pinch restarts it.
    static let doffSpeechCeiling: Double = 300
    /// Wearer-activity kinds that restart the quiet clock but NOT the privacy ceiling (speech heard through a mic
    /// left on a table could be anyone's). F2-5 adds the HFP voice energy.
    static let nonDeliberateKinds: Set<String> = ["speech", "voice_energy"]

    /// The privacy bound's clock: the later of the doff and the last deliberate act (nil = no doff running).
    var doffDeliberateSince: Double? {
        guard let at = doffedAt else { return nil }
        return max(at, lastDeliberateActivityAt ?? at)
    }

    /// The doff clock: when the current quiet doff began (nil = not doffed in a live conversation). F2-5: voice
    /// energy on the glasses mic counts as activity too.
    var doffQuietSince: Double? {
        guard let at = doffedAt else { return nil }
        return max(at, lastWearerActivityAt ?? at, lastVoiceEnergyAt ?? at)
    }

    /// Patch M4 wear fix: hands the logged decisions to the caller (GlassesSession logs `wear_doff`).
    mutating func takeDecisions() -> [WearDoffDecision] {
        defer { decisions.removeAll() }
        return decisions
    }

    init() {}

    /// Don/hinge change. `.unknown` never gates anything (§4.1 ENDED row).
    mutating func wearChanged(don newDon: String, hinge newHinge: String, conversationLive: Bool, now: Double) -> [GlassesDirective] {
        var out: [GlassesDirective] = []
        let previousHinge = hinge
        let previousDon = don
        hinge = newHinge
        don = newDon
        if newHinge == "closed", previousHinge != "closed" {
            doffedAt = nil
            doffPauseEmitted = false
            doffCorroborated = false
            if conversationLive { out += end(.folded, now: now) }
            return out
        }
        switch newDon {
        case "doffed":
            if conversationLive, doffedAt == nil {
                doffedAt = now
                doffPauseEmitted = false
                doffCorroborated = false
                if newHinge == "closed" {
                    // Folded (hinge closed, not a new fold edge): the pre-M4-fix behaviour, an immediate pause.
                    doffPauseEmitted = true
                    out.append(.pauseConversation(.doff))
                    decisions.append(WearDoffDecision(decision: "pause_hinge_closed", hinge: newHinge, quietS: 0))
                } else {
                    // Patch M4 wear fix: the sensor flips doffed while worn; the mic stays open and the doff
                    // clock starts (only a sustained, silent doff pauses: `tick`).
                    decisions.append(WearDoffDecision(decision: "doff_ignored_hinge_open", hinge: newHinge, quietS: 0))
                }
            }
        case "donned":
            // A new wear starts: once-per-wear notices may speak again. Nothing is sent and
            // nothing opens (T1): a brief doff stays PAUSED until the wearer pinches Talk.
            if let since = doffQuietSince {
                decisions.append(WearDoffDecision(decision: "donned", hinge: newHinge, quietS: now - since,
                                                  paused: doffPauseEmitted))
            }
            doffedAt = nil
            doffPauseEmitted = false
            doffCorroborated = false
            if previousDon == "doffed" {
                noticesThisWear.removeAll()
                batteryLowEmitted = false
            }
        default:
            break   // unknown: never gates anything
        }
        return out
    }

    /// Called every second while something is timing: doffed >= 2 min -> ENDED; with the H8
    /// notifications rule, a system pause that lasts >= 3 s -> PAUSED.
    mutating func tick(now: Double) -> [GlassesDirective] {
        var out: [GlassesDirective] = []
        // Patch M4 wear fix: the doff clock restarts at every wearer speech / Talk / pinch, so a misreported
        // doff never closes the mic of someone who is talking; a silent sustained doff pauses, then ends.
        if let since = doffQuietSince {
            let quiet = now - since
            if quiet >= LensTiming.doffToEnded, mayEndOnDoff {
                decisions.append(WearDoffDecision(decision: "end_sustained", hinge: hinge, quietS: quiet,
                                                  paused: doffPauseEmitted))
                doffedAt = nil
                doffPauseEmitted = false
                doffCorroborated = false
                out += end(.doffLong, now: now)
            } else if !doffPauseEmitted, quiet >= Self.sustainedDoffPause {
                doffPauseEmitted = true
                decisions.append(WearDoffDecision(decision: "pause_sustained", hinge: hinge, quietS: quiet))
                out.append(.pauseConversation(.doff))
            } else if !doffPauseEmitted, let deliberate = doffDeliberateSince, now - deliberate >= Self.doffSpeechCeiling {
                doffPauseEmitted = true
                decisions.append(WearDoffDecision(decision: "pause_ceiling", hinge: hinge, quietS: quiet))
                out.append(.pauseConversation(.doff))
            }
        }
        if notificationsPauseSession, let at = systemPausedAt, !systemPauseEmitted,
           now - at >= LensTiming.systemPauseCloseAfter {
            systemPauseEmitted = true
            out.append(.pauseConversation(.systemSession))
        }
        return out
    }

    /// Patch M4 wear fix: the wearer spoke, pressed Talk or pinched (`kind` is logged). Restarts the doff clock;
    /// after a sustained-doff pause the next quiet stretch may pause again. Returns true when a doff was running.
    /// Review: speech does not restart the `doffSpeechCeiling` clock (only Talk / pinch do). `conversationLive`
    /// starts the doff clock when the glasses already read doffed (hinge open) as a conversation goes live (no doff
    /// edge arrives then), so that case is bounded too.
    @discardableResult
    mutating func wearerActive(kind: String, now: Double, conversationLive: Bool = false) -> Bool {
        if doffedAt == nil, conversationLive, don == "doffed", hinge != "closed" {
            doffedAt = now
            doffPauseEmitted = false
            decisions.append(WearDoffDecision(decision: "doff_clock_started", hinge: hinge, quietS: 0))
        }
        let quietBefore = doffQuietSince.map { max(0, now - $0) }
        lastWearerActivityAt = now
        if !Self.nonDeliberateKinds.contains(kind) { lastDeliberateActivityAt = now }
        guard let quiet = quietBefore else { return false }
        decisions.append(WearDoffDecision(decision: "wearer_" + kind, hinge: hinge, quietS: quiet,
                                          paused: doffPauseEmitted))
        doffPauseEmitted = false
        return true
    }

    /// F2-5: a doff may END the conversation only when the hinge is closed (the pre-M4 path) or something other
    /// than the wear sensor corroborates it (`doffCorroborated`). With the hinge open, a doff reading alone at most
    /// pauses the mic (`pause_sustained` / `pause_ceiling`); the warm time then decides.
    var mayEndOnDoff: Bool { hinge == "closed" || doffCorroborated }

    /// F2-5: voice energy on the glasses HFP mic (the caller applies `VoiceEnergy.isVoice`). Restarts the quiet clock
    /// (never the privacy ceiling). Logged only when it ends a quiet stretch of `VoiceEnergy.logAfterQuiet` or more,
    /// so a stats sample per second does not flood `wear_doff`. Returns true when a doff was running.
    @discardableResult
    mutating func voiceEnergy(now: Double) -> Bool {
        let quietBefore = doffQuietSince.map { max(0, now - $0) }
        lastVoiceEnergyAt = now
        guard let quiet = quietBefore else { return false }
        if quiet >= VoiceEnergy.logAfterQuiet {
            decisions.append(WearDoffDecision(decision: "wearer_voice_energy", hinge: hinge, quietS: quiet,
                                              paused: doffPauseEmitted))
        }
        return true
    }

    /// F2-5: a DAT stop classified doffed / disconnected, or the glasses HFP dropped while Aster's audio session was
    /// up (`reason` is logged). Only counts while a doff is running. Returns true when it newly corroborated one.
    @discardableResult
    mutating func corroborateDoff(reason: String, now: Double) -> Bool {
        guard let since = doffQuietSince, !doffCorroborated else { return false }
        doffCorroborated = true
        decisions.append(WearDoffDecision(decision: "doff_corroborated_" + reason, hinge: hinge, quietS: max(0, now - since),
                                          paused: doffPauseEmitted))
        return true
    }

    /// True while `tick` has something to time.
    var needsTicks: Bool {
        doffedAt != nil || (notificationsPauseSession && systemPausedAt != nil && !systemPauseEmitted)
    }

    /// DeviceSessionState change ("paused", "started", "stopped") [HW H8]. An unrequested
    /// "stopped" only resets the system-pause rule here: what it does to the conversation is
    /// decided by `sessionStopped(_:...)` from the classified kind (FIX_PLAN §3.3). A device end
    /// is never assumed to be a tap-and-hold (2 of 2 on 2026-10-01 were not gestures).
    mutating func sessionStateChanged(_ state: String, conversationLive: Bool, now: Double) -> [GlassesDirective] {
        switch state {
        case "paused":
            guard conversationLive, systemPausedAt == nil else { return [] }
            systemPausedAt = now
            if notificationsPauseSession { return [] }   // decided in tick() after 3 s
            systemPauseEmitted = true
            return [.pauseConversation(.systemSession)]
        case "started":
            let emitted = systemPauseEmitted
            systemPausedAt = nil
            systemPauseEmitted = false
            // §4.2: `.started` again shows the PAUSED frame with Talk; it never reopens the mic.
            return emitted ? [.sessionResumedShowTalk] : []
        case "stopped":
            systemPausedAt = nil
            systemPauseEmitted = false
            return []
        default:
            return []
        }
    }

    /// Classifies a stop the app did not request (FIX_PLAN §3.2, §10 item 1). DAT 1.0.0 gives no
    /// reason for a stop; iOS reports device ends only as `unexpectedError("Session ended by
    /// device")`, delivered with the stop. Inputs are DAT case names as strings.
    static func classifyUnrequestedStop(hinge: String, link: String, don: String,
                                        errorCaseWithin200ms: String?) -> UnrequestedStopKind {
        if hinge == "closed" { return .folded }
        if link != "connected" { return .disconnected }
        if don == "doffed" { return .doffed }
        if errorCaseWithin200ms != nil { return .glassesEnded }
        return .stoppedNoReason   // candidate tap-and-hold; re-test R6 decides
    }

    /// What an unrequested stop does (FIX_PLAN §3.3 table). Only a fold ends the conversation
    /// (a long doff ends it through `tick`). A device end keeps voice going: the lens is lost and
    /// re-created per SessionLifecyclePolicy; C2 (DAT Speech) loses its input, so it pauses with
    /// `.micLost`. A stop with no reason pauses the mic (`.systemSession`): a gesture is respected
    /// and nothing is lost if it was not one.
    mutating func sessionStopped(_ kind: UnrequestedStopKind, conversationLive: Bool, usesDATSpeech: Bool,
                                 now: Double) -> [GlassesDirective] {
        systemPausedAt = nil
        systemPauseEmitted = false
        switch kind {
        case .folded:
            // The hinge path usually ended it already (5 s dedup).
            return conversationLive ? end(.folded, now: now) : []
        case .disconnected, .doffed:
            // Disconnected: if HFP went with the link, route-loss handling pauses the mic.
            // Doffed: the doff path already paused the conversation.
            // F2-5: the glasses themselves stopped the session on a doff / link loss: a running hinge-open doff is
            // corroborated (it may now end after `doffToEnded` of quiet).
            corroborateDoff(reason: kind.rawValue, now: now)
            return [.lensLost(.lensOff)]
        case .glassesEnded:
            var out: [GlassesDirective] = [.lensLost(.lensOff)]
            if conversationLive, usesDATSpeech { out.append(.pauseConversation(.micLost)) }
            return out
        case .stoppedNoReason:
            var out: [GlassesDirective] = [.lensLost(.lensOff)]
            if conversationLive { out.append(.pauseConversation(.systemSession)) }
            return out
        }
    }

    /// The phone's loss cause for a classified stop (nil: the lens is simply idle, e.g. folded).
    static func lossCause(for kind: UnrequestedStopKind) -> LensLossCause? {
        switch kind {
        case .folded: return nil
        case .disconnected: return .disconnected
        case .doffed: return .doffed
        case .glassesEnded, .stoppedNoReason: return .glassesEnded
        }
    }

    /// `DeviceSessionError` case name -> directives (§4.4 table), with the once-per-wear notice.
    /// End directives are emitted only inside a live conversation; lens loss always.
    mutating func deviceError(_ name: String, conversationLive: Bool, now: Double) -> [GlassesDirective] {
        var out: [GlassesDirective] = []
        let n = Self.notice(forDeviceError: name)
        if let d = Self.directive(forDeviceError: name) {
            if case .endConversation(let cause) = d {
                // Notice before the end directive: the ending line (battery critical, thermal)
                // is spoken first, and the conversation's end waits for it.
                if let n { out += notice(n) }
                if conversationLive { out += end(cause, now: now) }
                return out
            }
            out.append(d)
        }
        if let n { out += notice(n) }
        return out
    }

    /// ThermalLevel change: >= severe -> lens lost (voice continues); critical and above -> ENDED;
    /// back below severe -> lens restored. [PM 19]
    mutating func thermalChanged(_ name: String, conversationLive: Bool, now: Double) -> [GlassesDirective] {
        let previous = thermal
        thermal = name
        guard previous != name else { return [] }
        let wasHot = Self.directive(forThermal: previous) != nil
        var out: [GlassesDirective] = []
        switch Self.directive(forThermal: name) {
        case .some(.endConversation(let cause)):
            if !wasHot { out.append(.lensLost(.thermal)) }
            if conversationLive {
                // Notice first: the conversation speaks it, then ends (the end waits for the line).
                out += notice(Self.thermalNotice)
                out += end(cause, now: now)
            }
        case .some(let lost):
            if !wasHot { out.append(lost) }   // already lost when cooling from critical to severe
        case .none:
            if wasHot { out.append(.lensRestored) }
        }
        return out
    }

    /// Glasses battery: <= 15 % -> one `batteryLow` per wear (keep-alive off, phone banner).
    mutating func batteryChanged(_ percent: Int?) -> [GlassesDirective] {
        guard let percent else { return [] }
        if percent <= 15 {
            guard !batteryLowEmitted else { return [] }
            batteryLowEmitted = true
            return [.batteryLow(percent: percent)]
        }
        if percent >= 20 { batteryLowEmitted = false }   // hysteresis: a charge re-arms it
        return []
    }

    /// Selector eligibility stayed nil (no device to create a session on): one notice per wear,
    /// never a blind retry (§4.4, PM).
    mutating func eligibilityNil() -> [GlassesDirective] {
        notice(Self.eligibilityNotice)
    }

    // MARK: Static tables

    /// `DeviceSessionError` case name -> directive (§4.4 table).
    static func directive(forDeviceError name: String) -> GlassesDirective? {
        switch name {
        case "thermalCritical", "thermalEmergency", "peakPowerShutdown": return .endConversation(.thermal)
        case "batteryCritical": return .endConversation(.battery)
        case "datAppOnTheGlassesUpdateRequired", "insufficientSDKVersion", "deviceUpdateRequired", "sdkUpdateRequired",
             "noEligibleDevice", "dwaUnavailable", "unexpectedError", "capabilityNotFound":
            return .lensLost(.lensOff)
        // dwaOutOfStuRange is documented as non-blocking ("The session can continue … Prompt the
        // user to update occasionally", FIX_PLAN §2.1): keep using the display; a hint only.
        // sessionIdle / sessionAlreadyStopped: recreate on the next Talk, not before.
        // sessionAlreadyExists / capabilityAlreadyActive: programming error, Diagnostics only.
        default: return nil
        }
    }

    /// Phone banner / spoken line for a `DeviceSessionError` (§4.4 table). nil = Diagnostics only.
    static func notice(forDeviceError name: String) -> PhoneNotice? {
        switch name {
        case "thermalCritical", "thermalEmergency", "peakPowerShutdown":
            return thermalNotice
        case "batteryCritical":
            return PhoneNotice(id: "battery_critical", channel: .failed,
                               phoneText: "Glasses battery is nearly flat. Aster stopped.",
                               spoken: "Your glasses battery is nearly flat.")
        case "datAppOnTheGlassesUpdateRequired", "insufficientSDKVersion", "deviceUpdateRequired", "sdkUpdateRequired":
            return PhoneNotice(id: "glasses_update", channel: .degraded,
                               phoneText: "Update your glasses in Meta AI. Voice still works.", spoken: nil)
        case "noEligibleDevice", "dwaUnavailable":
            return PhoneNotice(id: "glasses_unreachable", channel: .degraded,
                               phoneText: "Glasses display not responding. Voice continues.", spoken: nil)
        case "dwaOutOfStuRange":
            return PhoneNotice(id: "glasses_app_update", channel: .info,
                               phoneText: "Update Aster's glasses app in Meta AI when you can. Voice still works.",
                               spoken: nil)
        default:
            return nil
        }
    }

    static let thermalNotice = PhoneNotice(id: "thermal", channel: .failed,
                                           phoneText: "The glasses are too warm. Aster stopped for now.",
                                           spoken: "The glasses are too warm. I'll stop for now.")
    static let eligibilityNotice = PhoneNotice(id: "eligibility_nil", channel: .degraded,
                                               phoneText: "Open Meta AI for a second, then come back.",
                                               spoken: "Open Meta AI for a second, then come back.")

    /// ThermalLevel case name -> directive: >= severe lens lost (voice continues), critical -> ENDED.
    static func directive(forThermal name: String) -> GlassesDirective? {
        switch name {
        case "severe": return .lensLost(.thermal)
        case "critical", "emergency", "shutdown": return .endConversation(.thermal)
        default: return nil
        }
    }

    // MARK: Helpers

    private mutating func end(_ cause: EndCause, now: Double) -> [GlassesDirective] {
        if let last = lastEndAt, now - last < Self.endDedupSeconds { return [] }
        lastEndAt = now
        doffedAt = nil
        doffPauseEmitted = false
        doffCorroborated = false
        systemPausedAt = nil
        systemPauseEmitted = false
        return [.endConversation(cause)]
    }

    private mutating func notice(_ n: PhoneNotice) -> [GlassesDirective] {
        guard !noticesThisWear.contains(n.id) else { return [] }
        noticesThisWear.insert(n.id)
        return [.notice(n)]
    }
}
