// Send only on a real change (STABILITY_SPEC §1, §2.2-§2.3; Build A A13, A20). Owner: L.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). No timers: the caller (LensController)
// owns the timer and re-derives the frame when it fires (latest wins).
//
// Rules, in short:
// - Compare with the frame the lens ends on if nothing new is sent: `waiting ?? inFlight ?? shown`.
// - Identical frames are never re-sent (an explicit re-send is, and LensDisplay still merges an
//   identical in-flight / waiting frame).
// - Content, mic truth (T2) and Stop entry (T4) go at once. So does a rail change that leaves the
//   speaking rail because the speaking hold was RELEASED (Stop, barge-in), and (A13) the entry into
//   Thinking: entries are not debounced, exits are.
// - Hearing / Listening / Thinking swaps go only after lasting 0.7 s, and any rail-only repaint at
//   most once per 1.5 s.
// - Patch M2 V10 (audit-lens-ui L5a: 12 of 47 sub-second frames were a ~0.6 s "Thinking" flash before every
//   reply): the entry into Thinking is no longer sent at once; it goes only once Thinking has lasted
//   `thinkingMinDuration` (1.2 s; the plan said 0.8 s, but the fac0e3b5 and run 3 replays show Thinking phases of
//   0.9-1.0 s, which 0.8 s turned into a late ~0.15 s flash). A reply whose audio starts sooner replaces it
//   before it was ever sent.
// Nothing here is hardware-verified [HW H4: whether a repaint resets focus and the dim timer].

import Foundation

/// What changed between the frame the lens will end on (`effective`) and the newly derived frame.
enum LensChange: String, Equatable, Sendable {
    /// Same look (LensFrame equality ignoring `cls`).
    case identical
    /// Content or lift differs, a card / banner appears or disappears, or a card / banner id differs
    /// (NOT a `state:<word>` id change and NOT `stackedRail`: both follow the rail).
    case content
    /// `MicTruthKey` differs.
    case micTruth
    /// T4: Aster's audio is playing or held and `effective` does not already show this speaking rail.
    case stopEntry
    /// Both words in {listening, hearing, thinking}, same mic truth, Aster not speaking (buttons may
    /// differ); or only a caption / chip note changed.
    case railCosmetic
    /// Anything else on the rail or note: Speaking -> Listening, Stop -> Done, status note, quiet toggle.
    case railOther
    /// A13 (BACKLOG): the entry into Thinking, sent at once (entries are not debounced, exits are).
    /// A cosmetic frame for focus safety; excluded from the short-frame metric like mic truth.
    case thinkingEntry
    /// Build B (BUILD_B_PLAN §3.4): only the Activity panel's task lines changed (panel to panel, same mic
    /// truth): at most one send per `TaskLimits.panelMinInterval`, latest wins. Cosmetic for focus safety.
    case panel
    /// Patch A1: on the rail-only REC frame only the `● REC m:ss` time changed. Sent at most once per
    /// `LensRepaintGovernor.recTickInterval` (not the 1.5 s rail interval), so the time moves each
    /// second without a skipped or doubled step; never coalesced into another change.
    case recTick
    /// Patch A2 P4: the work banner's own words changed (progress phase, "So far" lines) on the same
    /// banner, rail, note and lift. Sent at most once per `LensRepaintGovernor.phaseInterval` (latest
    /// wins): no frame for a phase that did not happen, no flicker from a fast stream.
    case phase
    // Lens v2 (design/lens-v2/LENS_V2_SPEC.md §7): the v1 frames look the same and only the v2 layer
    // differs (context the v2 screens add around the v1 content). `LV2ZoneDiff` picks the case.
    /// Moving <-> Still: the top band must clear at once (the classifier already held it).
    case v2Mode
    /// Live captions / your words: finalised lines only, at most one repaint per 1.5 s [HW H5].
    case liveText
    /// The idle dashboard (weather, today, recent): at most one repaint per 60 s.
    case ambient
    /// A frame with a picture: at most one repaint per 3 s.
    case image
    /// Progress / activity rows that changed outside the v1 panel: at most one repaint per 5 s.
    case zonePanel
    /// Only the strip changed: never sent alone; rides on the next send, or goes after 60 s.
    case strip

    /// The frame class this change is sent with (logs and the focus-safety rule).
    var frameClass: FrameClass {
        switch self {
        case .railCosmetic, .thinkingEntry, .panel: return .cosmetic
        case .liveText, .ambient, .image, .zonePanel, .strip: return .cosmetic
        case .micTruth, .stopEntry: return .micTruth
        case .identical, .content, .railOther, .recTick, .phase, .v2Mode: return .content
        }
    }

    /// `card_sent.why` (STABILITY_SPEC §6.1).
    var why: String {
        switch self {
        case .identical: return "resend"
        case .content: return "content"
        case .micTruth: return "mic"
        case .stopEntry: return "stop_entry"
        case .railCosmetic: return "cosmetic"
        case .railOther: return "rail"
        case .thinkingEntry: return "entry"
        case .panel: return "panel"
        case .recTick: return "rec_tick"
        case .phase: return "phase"
        case .v2Mode: return "mode"
        case .liveText: return "live_text"
        case .ambient: return "ambient"
        case .image: return "image"
        case .zonePanel: return "zone_panel"
        case .strip: return "strip"
        }
    }

    /// Classifies in the spec's order; the first match wins (STABILITY_SPEC §1.1).
    static func classify(from effective: LensFrame?, to next: LensFrame, asterAudio: Bool) -> LensChange {
        guard let old = effective else { return .content }
        if LensRepaintGovernor.sameLook(old, next) { return .identical }
        // Lens v2: the v1 frames are the same and only the v2 layer differs (context around the content).
        if old.v2 != next.v2, LensRepaintGovernor.sameLook(old.withoutV2, next.withoutV2), let v2 = next.v2 {
            return v2Change(from: old.v2, to: v2)
        }
        // Lens v2 -> v1 fallback of the same frame (the v2 layout overflowed): the whole screen changes, so it
        // is content (a Still layout also uncovers the top band: the mode change).
        if old.v2 != nil, next.v2 == nil, LensRepaintGovernor.sameLook(old.withoutV2, next.withoutV2) {
            return old.v2?.mode == .still ? .v2Mode : .content
        }
        // Lens v2 draws only its layout: when both frames carry the same layout and the v1 frames differ only
        // by a Caption Aster note (dropped by the v2 fitter), the lens would show exactly the same picture.
        if let a = old.v2, a == next.v2,
           LensRepaintGovernor.sameLook(withoutCaption(old.withoutV2), withoutCaption(next.withoutV2)) {
            return .identical
        }
        // Build B: panel to panel with the same lift and mic truth: the lines (and a cosmetic rail change
        // that comes with them) wait for the panel window.
        if case .activity? = old.content, case .activity? = next.content, old.content != next.content,
           old.lift == next.lift, MicTruthKey.of(old) == MicTruthKey.of(next),
           !(asterAudio && next.rail?.primary == .stop && old.rail?.primary != .stop) {
            return .panel
        }
        if isBannerPhaseChange(old, next) { return .phase }
        if old.content != next.content || old.lift != next.lift || (old.rail == nil) != (next.rail == nil) {
            return .content
        }
        if next.content != nil, old.id != next.id { return .content }
        if MicTruthKey.of(old) != MicTruthKey.of(next) { return .micTruth }
        if asterAudio, let rail = next.rail, rail.primary == .stop,
           !(old.rail?.primary == .stop && old.rail?.word == rail.word) {
            return .stopEntry
        }
        let cosmeticWords: Set<StateWord> = [.listening, .hearing, .thinking]
        if let a = old.rail, let b = next.rail {
            if !asterAudio, cosmeticWords.contains(a.word), cosmeticWords.contains(b.word), a.quiet == b.quiet {
                // Buttons may differ; the note may differ only by a caption / chip.
                if old.note == next.note || noteIsCosmetic(old.note) || noteIsCosmetic(next.note) { return .railCosmetic }
            }
            if a == b, old.note != next.note, noteIsCosmetic(old.note) || noteIsCosmetic(next.note) {
                return .railCosmetic
            }
            // Patch A1: the rail-only REC frame whose only change is the REC time.
            if a == b, a.word == .recording, old.content == nil, next.content == nil, old.id == next.id,
               LensFrames.isRecNote(old.note), LensFrames.isRecNote(next.note) {
                return .recTick
            }
        }
        return .railOther
    }

    /// LENS_V2_SPEC §7 zone diff -> the governor's change. A frame that gains or loses its v2 layer is content.
    static func v2Change(from old: LV2Frame?, to new: LV2Frame) -> LensChange {
        guard let old else { return .content }
        if old.mode != new.mode { return .v2Mode }
        switch LV2ZoneDiff.decide(from: old, to: new) {
        case .skip: return .identical
        case .now: return .content
        case .piggyback: return .strip
        case .notBefore:
            if old.main == new.main, old.screen == new.screen { return .railOther }
            switch new.sendClass {
            case .content: return .content
            case .image: return .image
            case .liveText: return .liveText
            case .panel: return .zonePanel
            case .ambient: return .ambient
            }
        }
    }

    /// Same work banner (id), same rail, note and lift; only the banner plate's words differ.
    static func isBannerPhaseChange(_ old: LensFrame, _ next: LensFrame) -> Bool {
        guard old.id == LensFrames.workingCardId, next.id == LensFrames.workingCardId,
              old.rail == next.rail, old.note == next.note, old.lift == next.lift, old.stackedRail == next.stackedRail,
              isBannerPlate(old.content), isBannerPlate(next.content) else { return false }
        return old.content != next.content
    }

    private static func isBannerPlate(_ c: LensContent?) -> Bool {
        switch c {
        case .working?, .answer?: return true
        default: return false
        }
    }

    private static func withoutCaption(_ f: LensFrame) -> LensFrame {
        var out = f
        if out.note?.channel == .caption { out.note = nil }
        return out
    }

    private static func noteIsCosmetic(_ n: LensNote?) -> Bool {
        n?.channel == .caption || n?.channel == .chip
    }
}

/// Mic truth (T2) as the lens shows it. Any change in this key is sent at once.
enum MicKey: String, Equatable, Sendable {
    /// listening, hearing, thinking, speaking, working, looking
    case open
    /// micOff (paused, standby, mic lost, and Aster speaking with the mic closed)
    case closed
    /// starting (cold start before the mic opens)
    case connecting
    /// retrying (reconnecting), offline
    case fault
    /// A voice memo records (Build A): the glasses mic is open for the memo only, Aster hears nothing.
    case recording

    static func of(_ word: StateWord) -> MicKey {
        switch word {
        case .listening, .hearing, .thinking, .speaking, .working, .looking: return .open
        case .micOff: return .closed
        case .connecting: return .connecting
        case .reconnecting, .offline: return .fault
        case .recording: return .recording
        }
    }
}

/// Everything on the lens that states mic truth: the key, the mic-route qualifier ("Earbud mic",
/// PM 1) and the half-duplex "Pinch to stop" note (T4 cue).
struct MicTruthKey: Equatable, Sendable {
    var mic: MicKey?
    var route: String?
    var pinchToStop: Bool

    static let routeQualifiers: Set<String> = Set(PreferredMic.allCases.compactMap(\.qualifier))

    static func of(_ frame: LensFrame) -> MicTruthKey {
        let route = frame.note.flatMap { routeQualifiers.contains($0.text) ? $0.text : nil }
        return MicTruthKey(mic: frame.rail.map { MicKey.of($0.word) }, route: route,
                           pinchToStop: frame.note == LensFrames.pinchToStopNote)
    }
}

/// The repaint governor (STABILITY_SPEC §1.2). One per lens controller.
struct LensRepaintGovernor: Equatable, Sendable {
    /// Hearing / Thinking / Listening swaps must last this long.
    static let cosmeticPersist: Double = 0.7
    /// At most one rail-only repaint per 1.5 s.
    static let railInterval: Double = 1.5
    /// Patch A1: a REC-note-only repaint may follow the previous send after this long (the REC timer
    /// ticks every `LensTiming.recNoteStep` = 1 s; the slack absorbs timer jitter).
    static let recTickInterval: Double = 0.9
    /// Patch A2 P4: at most one banner phase repaint per 2 s.
    static let phaseInterval: Double = 2
    /// Patch M2 V10: Thinking must last this long before its frame is sent.
    static let thinkingMinDuration: Double = 1.2

    enum Decision: Equatable, Sendable {
        case sendNow(LensChange)
        case sendAt(Double, LensChange)
        case skip(String)
    }

    private(set) var lastSendAt: Double?
    /// The rail key (word + buttons + note) of the cosmetic candidate and when it first took this value.
    private(set) var candidateKey: String?
    private(set) var candidateSince: Double?
    /// When the change now waiting was first asked for (`card_sent.held_ms`).
    private(set) var pendingSince: Double?
    /// Build B: the last Activity panel send (the panel window counts from here).
    private(set) var lastPanelSendAt: Double?
    /// When the work banner's words last went out (its first appearance counts).
    private(set) var lastPhaseAt: Double?

    init() {}

    /// Decides what to do with a newly derived frame.
    /// - `asterAudio`: the HELD speaking value (`voice == .speaking || speakingWithMicClosed`).
    /// - `holdReleased`: this snapshot comes from a speaking-hold release (Stop, cleared, barge-in).
    /// - `explicitResend`: "show that again", the display resend after `.started`: sent ≠ seen (PM 2).
    /// - `panelUrgent` (Build B): a panel change the wearer caused (a cancelled line leaving) goes at once.
    mutating func decide(next: LensFrame, shown: LensFrame?, inFlight: LensFrame?, waiting: LensFrame?,
                         asterAudio: Bool, holdReleased: Bool, explicitResend: Bool, now: Double,
                         panelUrgent: Bool = false) -> Decision {
        let effective = waiting ?? inFlight ?? shown
        let change = LensChange.classify(from: effective, to: next, asterAudio: asterAudio)
        switch change {
        case .identical:
            resetCandidate()
            if explicitResend { return .sendNow(.identical) }
            pendingSince = nil
            if let waiting, Self.sameLook(waiting, next) { return .skip("identical_waiting") }
            if let inFlight, Self.sameLook(inFlight, next) { return .skip("identical_inflight") }
            return .skip("identical_onscreen")
        case .content, .micTruth, .stopEntry, .thinkingEntry, .v2Mode:
            resetCandidate()
            // The banner's first appearance (or any send that carries a banner plate) starts the phase clock.
            if next.id == LensFrames.workingCardId, next.content != nil { lastPhaseAt = now }
            return .sendNow(change)
        case .panel:
            resetCandidate()
            if panelUrgent || explicitResend { return .sendNow(change) }
            return schedule(at: (lastPanelSendAt ?? -.infinity) + TaskLimits.panelMinInterval, change, now: now)
        case .phase:
            resetCandidate()
            let at = (lastPhaseAt ?? -.infinity) + Self.phaseInterval
            if explicitResend || at <= now {
                lastPhaseAt = now
                pendingSince = nil
                return .sendNow(change)
            }
            return schedule(at: at, change, now: now)
        case .recTick:
            resetCandidate()
            if explicitResend { return .sendNow(change) }
            // Never stack a tick behind a frame still waiting to be sent (latest wins in LensDisplay).
            return schedule(at: (lastSendAt ?? -.infinity) + Self.recTickInterval, change, now: now)
        case .liveText, .ambient, .image, .zonePanel:
            resetCandidate()
            if explicitResend { return .sendNow(change) }
            return schedule(at: (lastSendAt ?? -.infinity) + Self.v2Interval(change), change, now: now)
        case .strip:
            resetCandidate()
            if explicitResend { return .sendNow(change) }
            // Piggyback: the strip rides on whatever goes next; alone it waits `stripMaxWait`.
            if pendingSince == nil { pendingSince = now }
            return schedule(at: (pendingSince ?? now) + LV2ZoneDiff.stripMaxWait, change, now: now)
        case .railOther:
            resetCandidate()
            if holdReleased || explicitResend { return .sendNow(change) }
            return schedule(at: (lastSendAt ?? -.infinity) + Self.railInterval, change, now: now)
        case .railCosmetic:
            if explicitResend { resetCandidate(); return .sendNow(change) }
            // A13 / Patch M2 V10: an addressed entry into Thinking goes once it has lasted 0.8 s (no flash before
            // a reply that starts sooner); not subject to the 1.5 s rail interval.
            if next.rail?.word == .thinking, effective?.rail?.word != .thinking {
                let key = Self.railKey(next)
                if key != candidateKey {
                    candidateKey = key
                    candidateSince = now
                }
                let at = (candidateSince ?? now) + Self.thinkingMinDuration
                if at <= now + 1e-9 {
                    resetCandidate()
                    return .sendNow(.thinkingEntry)
                }
                if pendingSince == nil { pendingSince = now }
                return .sendAt(at, .thinkingEntry)
            }
            let key = Self.railKey(next)
            if key != candidateKey {
                candidateKey = key
                candidateSince = now
            }
            let at = max((candidateSince ?? now) + Self.cosmeticPersist, (lastSendAt ?? -.infinity) + Self.railInterval)
            return schedule(at: at, change, now: now)
        }
    }

    /// Lens v2 zone intervals (LENS_V2_SPEC §7), counted from the last send.
    static func v2Interval(_ change: LensChange) -> Double {
        switch change {
        case .liveText: return LV2ZoneDiff.liveTextDelay
        case .ambient: return LV2ZoneDiff.ambientDelay
        case .image: return LV2ZoneDiff.imageDelay
        case .zonePanel: return LV2ZoneDiff.panelDelay
        default: return railInterval
        }
    }

    /// The controller sent an Activity panel frame (before `noteSent`): the panel window restarts.
    mutating func notePanelSent(at t: Double) { lastPanelSendAt = t }

    /// Any send repaints the rail (the controller calls this when a frame is handed to the display).
    mutating func noteSent(at t: Double) {
        lastSendAt = t
        pendingSince = nil
        resetCandidate()
    }

    /// The milliseconds the current change waited (for `card_sent.held_ms`), then forgets it.
    mutating func takeHeldMs(now: Double) -> Double {
        defer { pendingSince = nil }
        guard let since = pendingSince else { return 0 }
        return max(0, (now - since) * 1000)
    }

    /// Forget the timing (display lost, conversation ended).
    mutating func reset() { self = LensRepaintGovernor() }

    private mutating func schedule(at t: Double, _ change: LensChange, now: Double) -> Decision {
        if pendingSince == nil { pendingSince = now }
        return t <= now ? .sendNow(change) : .sendAt(t, change)
    }

    private mutating func resetCandidate() {
        candidateKey = nil
        candidateSince = nil
    }

    /// word + primary + secondary + quiet + note: a change in any restarts the 0.7 s persistence.
    static func railKey(_ f: LensFrame) -> String {
        let r = f.rail
        return [r?.word.rawValue ?? "-", r?.primary.rawValue ?? "-", r?.secondary?.rawValue ?? "-",
                r?.quiet == true ? "q" : "", f.note?.text ?? ""].joined(separator: "|")
    }

    /// Same look: LensFrame equality ignoring `cls`.
    static func sameLook(_ a: LensFrame?, _ b: LensFrame?) -> Bool {
        guard var a, let b else { return a == nil && b == nil }
        a.cls = b.cls
        return a == b
    }
}

/// LensDisplay's second safety net under the governor (STABILITY_SPEC §1.3): what to do with a frame
/// payload given the queue. Compares with the LAST frame in the queue only.
enum LensQueueMerge: Equatable, Sendable {
    /// Equal to the waiting frame: its completion joins the waiting job (`identical_waiting`).
    case joinWaiting
    /// No waiting job and equal to the in-flight frame: joins the in-flight job (`identical_inflight`).
    case joinInFlight
    /// A different frame waits, and the payload equals the in-flight frame: the payload is the NEWER
    /// truth. The waiting job is superseded and the completion joins the in-flight job (T2: e.g.
    /// `Listening` in flight, `Mic off` waiting, the mic reopens).
    case supersedeWaitingJoinInFlight
    /// A new job (the existing latest-wins queue).
    case enqueue

    static func decide(_ frame: LensFrame, waiting: LensFrame?, inFlight: LensFrame?) -> LensQueueMerge {
        if let waiting {
            if LensRepaintGovernor.sameLook(waiting, frame) { return .joinWaiting }
            if let inFlight, LensRepaintGovernor.sameLook(inFlight, frame) { return .supersedeWaitingJoinInFlight }
            return .enqueue
        }
        if let inFlight, LensRepaintGovernor.sameLook(inFlight, frame) { return .joinInFlight }
        return .enqueue
    }
}

/// A20 pinch grace (pure; LensController applies it). A pinch within `LensTiming.pinchGrace` of a
/// state change that landed on the new frame's primary acts on the PREVIOUS frame's primary, but only
/// between the conversation voice controls (Pause / Stop / Talk). Review fix (Build A): never across a
/// memo frame — Stop on the REC frame must stop the recording, never become Pause or Talk.
enum PinchGrace {
    static let actions: Set<LensAction> = [.pause, .stop, .talk]

    /// The action the pinch should perform instead, or nil when grace does not apply.
    static func redirect(previous: LensRail?, current: LensRail?, tapped: LensAction,
                         sinceChange: Double) -> LensAction? {
        guard sinceChange < LensTiming.pinchGrace, let current, tapped == current.primary,
              let before = previous?.primary, before != tapped,
              actions.contains(before), actions.contains(tapped) else { return nil }
        if current.word == .recording || previous?.word == .recording { return nil }
        return before
    }
}

/// STABILITY_SPEC §3.2 (review fix): a quick / research result with no card, followed by a phone
/// `requestResponse`, keeps its "Checking …" banner until the answer's audio starts, so the banner is
/// replaced by `Speaking · Stop` directly (`end_by: speaking_start`). Backstops (`end_by: no_card`):
/// the reply ended without audio, failed or was cancelled, or `deadlineSeconds` passed.
struct DeferredWorkEnd: Equatable, Sendable {
    static let deadlineSeconds: Double = 3

    enum Outcome: String, Equatable, Sendable {
        case speakingStart = "speaking_start"
        case noCard = "no_card"
    }

    let taskId: String
    let deadline: Double

    init(taskId: String, now: Double) {
        self.taskId = taskId
        deadline = now + Self.deadlineSeconds
    }

    /// nil = keep waiting. `currentTask`: the lens's work slot now (another task = nothing to end).
    func outcome(currentTask: String?, speaking: Bool, expectationEnded: Bool, now: Double) -> Outcome? {
        guard currentTask == taskId else { return nil }
        if speaking { return .speakingStart }
        if expectationEnded || now >= deadline { return .noCard }
        return nil
    }
}
