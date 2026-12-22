// ProbeRunner: scripted hardware-proof steps and operator verdicts. Owner: P6
// (was G5). Two scripts: the original PLAN.md §3b items 1-8 (`ProbeScript`), and
// the lens-experience tests H0-H15 plus release gates G1-G10 from
// LENS_EXPERIENCE.md §13 (`HardwareProbeScript`, Probe/HardwareProbe.swift).
//
// Contract (INTERFACES.md "Probe"):
// - `beginRun()` writes a header via host.probeStartRun(), resets steps, logs
//   "probe_run_begin" and starts the lifecycle heartbeat.
// - `select(index:)` / `next()` move through steps; each move logs
//   "probe_step" {step, title, item, route} and sets ProbeLog context (cfg,
//   item, step). `endRun()` logs "probe_run_end" and clears the context.
// - `record(_:_:)` logs "verdict" {verdict, value, step, target_step}; the
//   target step defaults to the current step and can be set explicitly
//   (`verdictTarget`), so item-7 verdicts tapped after unlocking land on the
//   right time mark. `note(_:)` logs "operator_note" {text}.
// - Item 7: entering any item-7 step asks the host to suspend idle auto-pause
//   (`probeSetIdleOverride`). When the phone locks during 7w0/7c0, a timer on
//   CLOCK_MONOTONIC_RAW (keeps counting while asleep) advances to the 1/5/10
//   min steps of the same series by itself ("probe_step" with auto:true and
//   minutes_since_lock), so the operator never has to unlock to tap Next. The
//   timer cannot run while iOS suspends the app; the analyzer therefore also
//   re-buckets 7w0/7c0 records by minutes since the lock event.
// - `selectConfig(_:)` asks the host to switch C1/C2/C4/C5 and logs
//   "probe_config" {requested, applied, effective}.
// - `playMarkerChirp()` plays a 1 kHz marker ("marker_chirp", ProbeChirp).
// - Item 6 helper `runCardBurst(interval:duration:)` pushes a test card every
//   3 s for 30 s through host.probeShowTestCard and logs
//   "probe_card_burst_begin", one "probe_card_result" per card {index, nonce,
//   ok, error?, superseded, send_ms} and "probe_card_burst_end" {sent, ok,
//   nonces[]}. Whether each card was *seen* is decided only by a matching
//   "card_seen_click" (logged by LensDisplay) — `send()` success is not proof.
//   During the burst (and `burstSeenHoldSeconds` after its last card) the host
//   holds conversation cards off the lens (`probeHoldLens`), so reply/thinking
//   cards cannot replace a burst card before its Seen pinch.
// - Verdicts are human observations; they are evidence only together with the
//   matching software events. Nothing here asserts hardware behaviour.

import Combine
import Foundation
import UIKit

/// What the probe needs from the app (AppModel conforms).
@MainActor
protocol ProbeHost: AnyObject {
    var probeAudioConfig: AudioConfig { get }
    func probeRouteSnapshot() -> RouteSnapshot
    func probeShowTestCard(index: Int) async -> LensSendResult
    /// Starts a ProbeLog run with the current header; returns the run id.
    func probeStartRun() -> String
    /// Switches the app's audio configuration (persisting it in settings).
    /// Returns false if the host cannot switch now (default implementation).
    func probeSetAudioConfig(_ config: AudioConfig) -> Bool
    /// Item 6: keep conversation cards off the lens while true.
    func probeHoldLens(_ hold: Bool)
    /// Item 7: suspend idle auto-pause / idle close while true.
    func probeSetIdleOverride(_ on: Bool)

    // Lens-experience probe (H0-H15, G1-G10). Every one has a default below that
    // reports "unsupported", so AppModel keeps compiling; P5 overrides them.

    /// Sends one frame-model frame through the lens send path (LensDisplay.submit).
    /// nil = this build cannot send frames from the probe (logged as unsupported).
    func probeSendFrame(_ frame: LensFrame) async -> LensSendResult?
    /// Clears the lens (G8 1-second glance). false = unsupported.
    func probeClearLens() async -> Bool
    /// Plays one earcon through the app's cue player (H6/H7). false = unsupported.
    func probePlayEarcon(_ earcon: Earcon) -> Bool
    /// H12: `display.start()` and then send nothing. false = unsupported.
    func probeStartDisplayIdle() async -> Bool
    /// H12: `clearDisplay()` + `display.stop()` after the idle test.
    func probeStopDisplay() async
    /// Glasses battery in percent from the device state, nil if unknown (H13).
    var probeGlassesBatteryPercent: Int? { get }
}

extension ProbeHost {
    /// Default: not supported — the operator changes the config in Settings.
    func probeSetAudioConfig(_ config: AudioConfig) -> Bool { false }
    func probeHoldLens(_ hold: Bool) {}
    func probeSetIdleOverride(_ on: Bool) {}
    func probeSendFrame(_ frame: LensFrame) async -> LensSendResult? { nil }
    func probeClearLens() async -> Bool { false }
    func probePlayEarcon(_ earcon: Earcon) -> Bool { false }
    func probeStartDisplayIdle() async -> Bool { false }
    func probeStopDisplay() async {}
    var probeGlassesBatteryPercent: Int? { nil }
}

enum ProbeVerdict: String, CaseIterable, Codable, Sendable {
    case heardInGlasses = "heard_in_glasses"
    case cardVisible = "card_visible"
    case callScreenVisible = "call_screen_visible"
    case heardFromPhoneSpeaker = "heard_from_phone_speaker"
    case captureLEDOn = "capture_led_on"
    /// Item 1b: the operator confirms the phone's own mic was covered.
    case phoneMicCovered = "phone_mic_covered"
    /// Item 5c: a spoken reply was heard while paused (expected N).
    case repliedWhilePaused = "replied_while_paused"
    /// Item 5a/5b: the reply audibly stopped (operator's ear, not RMS).
    case replyStopped = "reply_stopped"

    // Lens-experience tests (LENS_EXPERIENCE.md §13). Each is a human observation;
    // the analyzer combines it with the matching software events.
    case rootBottomAnchored = "root_bottom_anchored"           // H1
    case rulerFitsOneLine = "ruler_fits_one_line"              // H1
    case plateVisible = "plate_visible"                        // H1
    case railFitsOneRow = "rail_fits_one_row"                  // H1
    case nothingInUpperZone = "nothing_in_upper_zone"          // H1/H2: zone A stays black
    case allRowsVisible = "all_rows_visible"                   // H2
    case focusOnPrimaryAtRender = "focus_on_primary_at_render" // H3
    case swipeMovesFocus = "swipe_moves_focus"                 // H3
    case focusRingVisible = "focus_ring_visible"               // H3
    case focusResetAfterSend = "focus_reset_after_send"        // H3
    case doubleTapSelects = "double_tap_selects"               // H3
    case dimmedBy25s = "dimmed_by_25s"                         // H4
    case resendKeptLit = "resend_kept_lit"                     // H4
    case pinchWokeAndHit = "pinch_woke_and_hit"                // H4
    case wearerSilent = "wearer_silent"                        // H6 / G6
    case asterSelfInterrupted = "aster_self_interrupted"       // H6 / G6
    case halfDuplexLabelled = "half_duplex_labelled"           // G6
    case earconsAudible = "earcons_audible"                    // H7
    case earconOnsetClipped = "earcon_onset_clipped"           // H7
    case tapPausedSession = "tap_paused_session"               // H8
    case notificationPausedSession = "notification_paused_session" // H8
    case heyMetaPausedSession = "hey_meta_paused_session"      // H8
    case starColourVisible = "star_colour_visible"             // H9
    case intentStartedLocked = "intent_started_locked"         // H10
    case backClearedLens = "back_cleared_lens"                 // H11
    case startLineReplayed = "start_line_replayed"             // H11/H12
    case systemUIReachedDisplay = "system_ui_reached_display"  // H12
    case ledOnDuringMic = "led_on_during_mic"                  // H14
    case metaAIHandOffHeard = "meta_ai_hand_off_heard"         // H15
    case micOpenedAfterLaunch = "mic_opened_after_launch"      // H15
    case micCloseHeard = "mic_close_heard"                     // G2
    case resumedIntoPaused = "resumed_into_paused"             // G2
    case indicatorsAgree = "indicators_agree"                  // G2 rail / phone / Live Activity
    case cardSurvived = "card_survived"                        // G3
    case storedTextMatchesLens = "stored_text_matches_lens"    // G7
    case strayPinchSavedNothing = "stray_pinch_saved_nothing"  // G7
    case ambiguousForgetAsked = "ambiguous_forget_asked"       // G7
    case memoryOffRemovedTools = "memory_off_removed_tools"    // G7
    case lensStayedBlack = "lens_stayed_black"                 // G9
    case doffPausedNotEnded = "doff_paused_not_ended"          // G9
    case asterSpokeUnprompted = "aster_spoke_unprompted"       // G10
    case lensChangedDuringSideTalk = "lens_changed_during_side_talk" // G10

    var title: String {
        switch self {
        case .heardInGlasses: return "Heard in glasses"
        case .cardVisible: return "Card visible"
        case .callScreenVisible: return "Call screen visible"
        case .heardFromPhoneSpeaker: return "Heard from phone speaker"
        case .captureLEDOn: return "Capture LED on"
        case .phoneMicCovered: return "Phone mic was covered"
        case .repliedWhilePaused: return "Reply heard while paused"
        case .replyStopped: return "Reply stopped"
        case .rootBottomAnchored: return "Content sits at the bottom"
        case .rulerFitsOneLine: return "Each ruler line fits one line"
        case .plateVisible: return "Card plate visible"
        case .railFitsOneRow: return "Rail fits one row"
        case .nothingInUpperZone: return "Upper 40% stays black"
        case .allRowsVisible: return "All rows visible"
        case .focusOnPrimaryAtRender: return "Focus on the first button"
        case .swipeMovesFocus: return "Swipe moves focus"
        case .focusRingVisible: return "Focus ring visible (daylight)"
        case .focusResetAfterSend: return "Focus jumps back after a resend"
        case .doubleTapSelects: return "Touchpad double tap selects"
        case .dimmedBy25s: return "Lens dimmed or slept by 25 s"
        case .resendKeptLit: return "Resend every 15 s kept it lit"
        case .pinchWokeAndHit: return "Pinch woke the lens and hit the button"
        case .wearerSilent: return "I stayed silent"
        case .asterSelfInterrupted: return "Aster cut itself off"
        case .halfDuplexLabelled: return "Pinch to stop shown on this route"
        case .earconsAudible: return "All sounds audible"
        case .earconOnsetClipped: return "Start of a sound clipped"
        case .tapPausedSession: return "Temple tap paused the session"
        case .notificationPausedSession: return "A notification paused the session"
        case .heyMetaPausedSession: return "Hey Meta paused the session"
        case .starColourVisible: return "Star shows colour"
        case .intentStartedLocked: return "Talk started from the lock screen"
        case .backClearedLens: return "Back cleared the lens"
        case .startLineReplayed: return "\"Experience started\" heard again"
        case .systemUIReachedDisplay: return "Glasses' own UI still appeared"
        case .ledOnDuringMic: return "A glasses LED lit with the mic open"
        case .metaAIHandOffHeard: return "Meta AI said something at hand-off"
        case .micOpenedAfterLaunch: return "Aster's mic opened after launch"
        case .micCloseHeard: return "Mic-close sound heard every time"
        case .resumedIntoPaused: return "Resumed into Mic off (not Listening)"
        case .indicatorsAgree: return "Lens, phone and Live Activity agree"
        case .cardSurvived: return "Card stayed after Stop"
        case .storedTextMatchesLens: return "Stored text matches the lens"
        case .strayPinchSavedNothing: return "Stray pinch saved nothing"
        case .ambiguousForgetAsked: return "Ambiguous forget asked which one"
        case .memoryOffRemovedTools: return "Memory off: nothing remembered"
        case .lensStayedBlack: return "Lens stayed black on don"
        case .doffPausedNotEnded: return "Brief doff paused (not ended)"
        case .asterSpokeUnprompted: return "Aster spoke unprompted"
        case .lensChangedDuringSideTalk: return "Lens changed during side talk"
        }
    }
}

struct ProbeStep: Identifiable, Sendable, Equatable {
    let id: String
    let item: Int
    let title: String
    let instructions: String
    /// Verdicts the operator should answer for this step (shown first).
    var verdicts: [ProbeVerdict] = []
    /// True when the step uses the item-6 card burst.
    var usesCardBurst = false
    /// For timed steps (item 7): minutes after locking at which to run the turn.
    var atMinute: Int?
    /// Lens-experience steps: the §13.1 test or §13.2 gate this step evidences ("H4", "G2").
    var test: String?
    /// Lens-experience steps: the phone-side tool shown for this step (HardwareProbe).
    var tool: HardwareProbeTool?
}

/// Which script the runner steps through.
enum ProbeScriptKind: String, CaseIterable, Sendable {
    /// PLAN.md §3b items 1-8 (voice transport proof).
    case plan
    /// LENS_EXPERIENCE.md §13: H0-H15 in order, then the release gates.
    case hardware

    var title: String { self == .plan ? "Items 1-8" : "H0-H15 · Gates" }
    var steps: [ProbeStep] { self == .plan ? ProbeScript.steps : HardwareProbeScript.steps }
}

enum ProbeScript {
    /// PLAN.md §3b, split into the sub-steps the analyzer groups by.
    /// Step ids are part of the log contract (tools/analyze_probe.py).
    static let steps: [ProbeStep] = [
        ProbeStep(id: "0", item: 0, title: "Setup + marker",
                  instructions: "Start the external recorder next to the glasses. Start voice on the Talk tab. Tap \"Play marker chirp\" and say \"marker one\".",
                  verdicts: [.heardInGlasses, .heardFromPhoneSpeaker]),
        ProbeStep(id: "1a", item: 1, title: "Glasses mic in",
                  instructions: "Say \"Aster, what time is it?\" and wait for the reply.",
                  verdicts: [.heardInGlasses, .heardFromPhoneSpeaker]),
        ProbeStep(id: "1b", item: 1, title: "Glasses mic in (phone mic covered)",
                  instructions: "Cover the phone's bottom mic firmly with a thumb and repeat \"Aster, what time is it?\".",
                  verdicts: [.phoneMicCovered, .heardInGlasses]),
        ProbeStep(id: "2", item: 2, title: "Spoken reply out",
                  instructions: "Ask \"tell me a one-sentence fact\". Listen: is the reply in the glasses and not from the phone?",
                  verdicts: [.heardInGlasses, .heardFromPhoneSpeaker]),
        ProbeStep(id: "3", item: 3, title: "Lens card",
                  instructions: "Ask \"what's 18 times 23? show it on a card\". When the card appears, pinch Seen.",
                  verdicts: [.cardVisible, .callScreenVisible]),
        ProbeStep(id: "4", item: 4, title: "Follow-up",
                  instructions: "Without touching anything, ask \"and divided by 3?\".",
                  verdicts: [.heardInGlasses]),
        ProbeStep(id: "5a", item: 5, title: "Voice barge-in",
                  instructions: "Ask \"tell me a long story about the sea\". About 2 s into the reply, say \"stop, what's 2 plus 2?\".",
                  verdicts: [.replyStopped, .heardInGlasses]),
        ProbeStep(id: "5b", item: 5, title: "Lens Stop",
                  instructions: "Ask for the long story again. While it speaks, pinch Stop on the lens.",
                  verdicts: [.replyStopped, .cardVisible]),
        ProbeStep(id: "5c", item: 5, title: "Pause / Resume",
                  instructions: "Pinch Pause. Say \"what's the weather like?\" and wait 10 s (expect no reply). Pinch Resume, then ask \"are you there?\".",
                  verdicts: [.repliedWhilePaused, .heardInGlasses]),
        ProbeStep(id: "6", item: 6, title: "Voice + display together",
                  instructions: "Ask for a long answer, then tap \"Start card burst\" (a card every 3 s for 30 s). Keep talking/listening; pinch Seen on every card you can see.",
                  verdicts: [.callScreenVisible, .cardVisible, .heardInGlasses], usesCardBurst: true),
        ProbeStep(id: "7w0", item: 7, title: "Locked, Wi-Fi, 0 min",
                  instructions: "On Wi-Fi: Stop and Start voice now (fresh 15-min session). Then lock the phone and pocket it, and run items 1-3 by voice (time, reply, card + Seen). The app moves to the 1/5/10 min steps by itself.",
                  verdicts: [.heardInGlasses, .cardVisible], atMinute: 0),
        ProbeStep(id: "7w1", item: 7, title: "Locked, Wi-Fi, 1 min",
                  instructions: "Phone still locked in the pocket. At 1 min run items 1-3 again (the step changes by itself).",
                  verdicts: [.heardInGlasses, .cardVisible], atMinute: 1),
        ProbeStep(id: "7w5", item: 7, title: "Locked, Wi-Fi, 5 min",
                  instructions: "At 5 min run items 1-3 again.",
                  verdicts: [.heardInGlasses, .cardVisible], atMinute: 5),
        ProbeStep(id: "7w10", item: 7, title: "Locked, Wi-Fi, 10 min",
                  instructions: "At 10 min run items 1-3 again. Then unlock and tap Next.",
                  verdicts: [.heardInGlasses, .cardVisible], atMinute: 10),
        ProbeStep(id: "7c0", item: 7, title: "Locked, cellular, 0 min",
                  instructions: "Turn Wi-Fi OFF (cellular only). Stop and Start voice now (fresh 15-min session). Lock, pocket, walk; run items 1-3. The app moves to the 1/5/10 min steps by itself.",
                  verdicts: [.heardInGlasses, .cardVisible], atMinute: 0),
        ProbeStep(id: "7c1", item: 7, title: "Locked, cellular, 1 min",
                  instructions: "At 1 min run items 1-3 again.",
                  verdicts: [.heardInGlasses, .cardVisible], atMinute: 1),
        ProbeStep(id: "7c5", item: 7, title: "Locked, cellular, 5 min",
                  instructions: "At 5 min run items 1-3 again.",
                  verdicts: [.heardInGlasses, .cardVisible], atMinute: 5),
        ProbeStep(id: "7c10", item: 7, title: "Locked, cellular, 10 min",
                  instructions: "At 10 min run items 1-3 again. Unlock, turn Wi-Fi back on, tap Next.",
                  verdicts: [.heardInGlasses, .cardVisible], atMinute: 10),
        ProbeStep(id: "8", item: 8, title: "End-of-speech latency",
                  instructions: "Recorder running. Play the marker chirp. Ask 20 short questions (\"what's 7 times 8?\"), waiting for each reply to finish. Repeat in a new run for each VAD setting.",
                  verdicts: [.heardInGlasses]),
    ]
}

@MainActor
final class ProbeRunner: ObservableObject {
    weak var host: ProbeHost?
    @Published private(set) var runId: String?
    @Published private(set) var currentIndex: Int = 0
    @Published private(set) var isBurstRunning = false
    @Published private(set) var burstSent = 0
    @Published private(set) var burstOK = 0
    /// Verdicts recorded for the current step (verdict -> value), for the UI.
    @Published private(set) var stepVerdicts: [ProbeVerdict: Bool] = [:]
    /// CLOCK_UPTIME_RAW when the current step was entered.
    @Published private(set) var stepEnteredMonoNs: UInt64 = 0
    /// Wall time when the current step was entered (for the on-screen clock only).
    @Published private(set) var stepEnteredAt = Date()
    /// Last config-change result shown in the UI.
    @Published private(set) var configMessage: String?
    /// Step id a verdict is recorded for (defaults to the current step).
    @Published var verdictTarget: String?
    /// Minutes since the phone locked in the running item-7 series (nil = no lock seen).
    @Published private(set) var minutesSinceLock: Double?
    /// Lens hold after the last burst card, so its Seen pinch can still land.
    var burstSeenHoldSeconds: Double = 10
    @Published private(set) var scriptKind: ProbeScriptKind = .plan
    @Published private(set) var steps: [ProbeStep] = ProbeScript.steps
    /// Lens-experience tools (frames, earcons, marks, glance tallies).
    let hardware: HardwareProbe

    private let log: ProbeLog
    private var burstTask: Task<Void, Never>?
    private var holdReleaseTask: Task<Void, Never>?
    private var lockTimerTask: Task<Void, Never>?
    private var lockObserver: NSObjectProtocol?
    private let lifecycle: ProbeLifecycle
    private let chirp: ProbeChirp

    init(log: ProbeLog = .shared) {
        self.log = log
        self.lifecycle = ProbeLifecycle(log: log)
        self.chirp = ProbeChirp(log: log)
        self.hardware = HardwareProbe(log: log)
        lifecycle.startObserving()
        hardware.hostProvider = { [weak self] in self?.host }
        lockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.phoneLocked() }
        }
    }

    /// Item-7 step ids of one series ("7w" or "7c"), in time order.
    static func item7Series(of stepId: String) -> [String]? {
        guard stepId.hasPrefix("7w") || stepId.hasPrefix("7c") else { return nil }
        let prefix = String(stepId.prefix(2))
        return ProbeScript.steps.filter { $0.item == 7 && $0.id.hasPrefix(prefix) }.map(\.id)
    }

    var currentStep: ProbeStep? { steps.indices.contains(currentIndex) ? steps[currentIndex] : nil }
    var isLastStep: Bool { currentIndex >= steps.count - 1 }

    // MARK: Run control

    func beginRun() {
        stopCardBurst()
        cancelLockTimer()
        hardware.stopAll()
        runId = host?.probeStartRun()
        log.log("probe_run_begin", data: ["steps": .int(steps.count)])
        lifecycle.startHeartbeat()
        currentIndex = 0
        enterCurrentStep()
    }

    func endRun() {
        stopCardBurst()
        cancelLockTimer()
        hardware.stopAll()
        host?.probeSetIdleOverride(false)
        log.log("probe_run_end", data: ["last_step": .string(currentStep?.id ?? "-")])
        lifecycle.stopHeartbeat()
        log.setContext(item: .some(nil), step: .some(nil))
        log.flush()
        runId = nil
    }

    func select(index: Int) {
        guard steps.indices.contains(index) else { return }
        if isBurstRunning { stopCardBurst() }
        hardware.stopAll()
        // A manual move out of the running item-7 series stops its lock timer.
        if let current = currentStep?.id, let series = Self.item7Series(of: current),
           !series.contains(steps[index].id) {
            cancelLockTimer()
        }
        currentIndex = index
        enterCurrentStep()
    }

    func next() { select(index: currentIndex + 1) }

    /// Switches between the PLAN items 1-8 and the H0-H15 / gate script. Logged, so the
    /// analyzer can tell the scripts apart; step ids never collide (H*/G* vs digits).
    func selectScript(_ kind: ProbeScriptKind) {
        guard kind != scriptKind else { return }
        stopCardBurst()
        cancelLockTimer()
        hardware.stopAll()
        scriptKind = kind
        steps = kind.steps
        currentIndex = 0
        log.log("probe_script", data: ["script": .string(kind.rawValue), "steps": .int(steps.count)])
        if runId != nil { enterCurrentStep() }
    }

    // MARK: Verdicts and notes

    func record(_ verdict: ProbeVerdict, _ value: Bool) {
        stepVerdicts[verdict] = value
        let step = currentStep?.id ?? "-"
        log.log("verdict", data: ["verdict": .string(verdict.rawValue), "value": .bool(value),
                                  "step": .string(step), "target_step": .string(verdictTarget ?? step)])
    }

    func note(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        log.log("operator_note", data: ["text": .string(trimmed)])
    }

    // MARK: Config and marker

    var effectiveConfig: AudioConfig? { host?.probeAudioConfig }

    func selectConfig(_ config: AudioConfig) {
        let applied = host?.probeSetAudioConfig(config) ?? false
        let effective = host?.probeAudioConfig
        if let effective { log.setContext(cfg: effective.rawValue) }
        log.log("probe_config", data: ["requested": .string(config.rawValue), "applied": .bool(applied),
                                       "effective": .string(effective?.rawValue ?? "-")])
        if applied {
            configMessage = "Config \(config.rawValue) set. Restart voice for it to take effect."
        } else if effective == config {
            configMessage = nil
        } else {
            configMessage = "This build cannot switch here. Change it in Settings, then start a new run."
        }
    }

    @discardableResult
    func playMarkerChirp() -> Bool { chirp.play() }

    // MARK: Item 6 card burst

    /// Item 6: push a card every `interval` s for `duration` s.
    func runCardBurst(interval: Double = 3, duration: Double = 30) {
        burstTask?.cancel()
        let total = max(1, Int((duration / interval).rounded(.down)))
        burstSent = 0
        burstOK = 0
        isBurstRunning = true
        holdReleaseTask?.cancel()
        holdReleaseTask = nil
        host?.probeHoldLens(true)
        log.log("probe_card_burst_begin", data: ["interval_s": .double(interval), "duration_s": .double(duration),
                                                 "planned": .int(total)])
        burstTask = Task { [weak self] in
            var nonces: [JSONValue] = []
            let start = ProbeClock.monoNs()
            for index in 1...total {
                guard let self, !Task.isCancelled, let host = self.host else { break }
                // Schedule against the burst start so slow sends do not drift the cadence.
                let due = start + UInt64(Double(index - 1) * interval * 1_000_000_000)
                let now = ProbeClock.monoNs()
                if due > now { try? await Task.sleep(nanoseconds: due - now) }
                if Task.isCancelled { break }
                let result = await host.probeShowTestCard(index: index)
                self.burstSent += 1
                if result.ok { self.burstOK += 1 }
                nonces.append(.string(result.nonce))
                var data: [String: JSONValue] = [
                    "index": .int(index), "nonce": .string(result.nonce), "ok": .bool(result.ok),
                    "superseded": .bool(result.superseded),
                    "send_ms": .double(ProbeClock.ms(from: result.sentMonoNs, to: result.completedMonoNs)),
                ]
                if let error = result.error { data["error"] = .string(error) }
                self.log.log("probe_card_result", data: data)
            }
            guard let self else { return }
            self.log.log("probe_card_burst_end", data: ["sent": .int(self.burstSent), "ok": .int(self.burstOK),
                                                        "cancelled": .bool(Task.isCancelled), "nonces": .array(nonces)])
            // A cancelled burst was already reset by stopCardBurst(); a newer
            // burst may own these fields now.
            if !Task.isCancelled {
                self.isBurstRunning = false
                self.burstTask = nil
                self.scheduleHoldRelease()
            }
        }
    }

    func stopCardBurst() {
        holdReleaseTask?.cancel()
        holdReleaseTask = nil
        host?.probeHoldLens(false)
        guard burstTask != nil else { isBurstRunning = false; return }
        burstTask?.cancel()
        burstTask = nil
        isBurstRunning = false
    }

    /// Keeps the lens hold for `burstSeenHoldSeconds` after the last burst card.
    private func scheduleHoldRelease() {
        holdReleaseTask?.cancel()
        let seconds = burstSeenHoldSeconds
        holdReleaseTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.holdReleaseTask = nil
            self.host?.probeHoldLens(false)
        }
    }

    // MARK: Item 7 lock timer

    private func phoneLocked() {
        guard runId != nil, let step = currentStep, step.item == 7, step.atMinute == 0,
              lockTimerTask == nil, let series = Self.item7Series(of: step.id) else { return }
        let lockRaw = ProbeClock.monoRawNs()
        minutesSinceLock = 0
        log.log("probe_lock_timer", data: ["phase": "begin", "series": .string(String(step.id.prefix(2))),
                                           "steps": .array(series.map { .string($0) })])
        lockTimerTask = Task { [weak self] in
            // Poll on the raw clock: it keeps counting while the phone sleeps.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                let minutes = ProbeClock.ms(from: lockRaw, to: ProbeClock.monoRawNs()) / 60_000
                self.minutesSinceLock = minutes
                guard let current = self.currentStep, series.contains(current.id) else { return }
                let due = self.steps.filter { series.contains($0.id) && Double($0.atMinute ?? 0) <= minutes }.last
                if let due, due.id != current.id, (due.atMinute ?? 0) > (current.atMinute ?? 0),
                   let index = self.steps.firstIndex(where: { $0.id == due.id }) {
                    self.currentIndex = index
                    self.enterCurrentStep(auto: true, minutesSinceLock: minutes)
                }
                if (due?.atMinute ?? 0) >= 10 {
                    self.log.log("probe_lock_timer", data: ["phase": "done", "minutes": .double(minutes)])
                    self.lockTimerTask = nil
                    return
                }
            }
        }
    }

    private func cancelLockTimer() {
        lockTimerTask?.cancel()
        lockTimerTask = nil
        minutesSinceLock = nil
    }

    // MARK: Private

    private func enterCurrentStep(auto: Bool = false, minutesSinceLock: Double? = nil) {
        guard let step = currentStep else { return }
        stepVerdicts = [:]
        verdictTarget = step.id
        stepEnteredMonoNs = ProbeClock.monoNs()
        stepEnteredAt = Date()
        host?.probeSetIdleOverride(step.item == 7)
        log.setContext(cfg: host?.probeAudioConfig.rawValue, item: .some(step.item), step: .some(step.id))
        var data: [String: JSONValue] = ["step": .string(step.id), "title": .string(step.title),
                                         "item": .int(step.item)]
        if auto { data["auto"] = true }
        if let minutesSinceLock { data["minutes_since_lock"] = .double(minutesSinceLock) }
        if let minute = step.atMinute { data["at_minute"] = .int(minute) }
        if let test = step.test { data["test"] = .string(test) }
        data["script"] = .string(scriptKind.rawValue)
        if let route = host?.probeRouteSnapshot() { data["route"] = route.asJSON() }
        log.log("probe_step", data: data)
    }
}
