// ConversationController: the voice conversation (LENS_EXPERIENCE.md §4, §6.2-§6.4, §8,
// §10.1; plan P3, D1, D4, D7, D11). Owner: P3.
//
// Files: this one (state, evidence, ticker), +Session (Talk, calls, reconnect,
// rotation, end), +Events (Realtime events, turns, C2, audio route), +Controls (lens
// actions, voice commands, directives, ToolRouterDelegate, context block).
//
// State (§4.1) is DERIVED from evidence on every tick (0.1 s) and every event, by the pure
// `VoiceStateDeriver`: the MicGate, the mic frame clock and the player queue (P4
// AudioEvidence), the data channel, and turn bookkeeping. A generation counter guards every
// async callback (PM 6). `voiceState` is the single source for lens (pushed to
// LensController as a `VoiceLensSnapshot` on every change), phone and Live Activity.
//
// Trust invariants handled here:
// - T1: the mic opens only through `MicGate.open(.userTalk)` from `talk(source:)` (every start
//   path) or a deliberate phone Start. A paused mic never resumes by voice. Interruptions
//   resume into PAUSED. Nothing opens on don.
// - T2: Listening only while frames < 2 s old; a stale clock fault-closes the gate (Mic lost).
// - T3: earcons are played by the gate on every open/close.
// - T4: Stop flushes speech only; the card survives and running work continues.
// - T5/T7/T8 via ToolRouter results, terminal states and three problem channels.
// D7: on a COLD Talk the gate (and the mic-open earcon) opens only once the call is connected,
// so the first words may be clipped; a warm Talk has no gap.
// FOUNDER OVERRIDE (D1): the default mic window is Until I pause, with a phone reminder
// every 30 min.
// Reconnects (plan P3-9) open a new paid voice/call only within RECONNECTING after the
// wearer's earlier Talk, or when the wearer starts one (Try again); at most 3 per 60 s.
// Nothing here is hardware-verified.

import AVFoundation
import Combine
import Foundation
import UIKit

/// Software timing for one user turn (all CLOCK_UPTIME_RAW ns; nil = not observed).
struct TurnTiming: Codable, Sendable, Equatable {
    let index: Int
    var speechStartedNs: UInt64?
    var speechStoppedNs: UInt64?
    /// C2: arrival of the Speech isFinal transcript (replaces speech_stopped).
    var finalTranscriptNs: UInt64?
    var inputTranscriptNs: UInt64?
    var responseCreatedNs: UInt64?
    var firstAudioNs: UInt64?
    /// "playout" (P4 player-queue evidence) or "output_audio_buffer.started" (network, fallback).
    var firstAudioSource: String?
    var firstTranscriptDeltaNs: UInt64?
    var responseDoneNs: UInt64?
    /// A16: the phone's own end of speech (last voiced mic-stats sample before speech_stopped;
    /// 50 ms grain, threshold unmeasured [M]). nil = the stats did not see the speech.
    var localEosNs: UInt64?
    var interrupted = false
    /// Probe context and route when the turn began (logged as probe_item/probe_step/route).
    var probeItem: Int? = nil
    var probeStep: String? = nil
    var route: RouteSnapshot? = nil

    enum CodingKeys: String, CodingKey {
        case index, speechStartedNs, speechStoppedNs, finalTranscriptNs, inputTranscriptNs, responseCreatedNs,
             firstAudioNs, firstAudioSource, firstTranscriptDeltaNs, responseDoneNs, localEosNs, interrupted
    }

    init(index: Int) { self.index = index }

    /// End-of-speech (speech_stopped or isFinal) -> first audio, in ms.
    var endOfSpeechToFirstAudioMs: Double? {
        guard let end = speechStoppedNs ?? finalTranscriptNs, let first = firstAudioNs else { return nil }
        return ProbeClock.ms(from: end, to: first)
    }

    /// A16 G14: the phone's end of speech -> first audio, in ms (independent of the server VAD).
    var localEndOfSpeechToFirstAudioMs: Double? {
        guard let end = localEosNs, let first = firstAudioNs, first >= end else { return nil }
        return ProbeClock.ms(from: end, to: first)
    }

    func asJSON() -> JSONValue {
        guard let data = try? JSONEncoder().encode(self), let value = JSONValue.decode(data) else { return .null }
        return value
    }
}

/// Captures the backend answer / error from inside the @Sendable SDP exchange closure.
final class CallOutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _error: AsterAPIError?
    private var _exchangeMs: Double?
    private var _instructions: String?
    private var _exchangeStartNs: UInt64?
    private var _handoverOverlap: Int?

    var error: AsterAPIError? { lock.withLock { _error } }
    /// When the SDP exchange request was started (nil = it never went out).
    var exchangeStartNs: UInt64? { lock.withLock { _exchangeStartNs } }
    func set(exchangeStartNs: UInt64) { lock.withLock { _exchangeStartNs = exchangeStartNs } }
    var exchangeMs: Double? { lock.withLock { _exchangeMs } }
    var instructions: String? { lock.withLock { _instructions } }
    func set(error: AsterAPIError) { lock.withLock { _error = error } }
    func set(exchangeMs: Double) { lock.withLock { _exchangeMs = exchangeMs } }
    func set(instructions: String?) { lock.withLock { _instructions = instructions } }
    /// Build B renewal: the answer's `handoverOverlapSeconds` (nil = the old call was hung up at once).
    var handoverOverlap: Int? { lock.withLock { _handoverOverlap } }
    func set(handoverOverlap: Int?) { lock.withLock { _handoverOverlap = handoverOverlap } }
    /// Patch A2: the options the server accepted (after its free 400 fallbacks).
    private var _applied: VoiceCallOptions?
    var applied: VoiceCallOptions? { lock.withLock { _applied } }
    func set(applied: VoiceCallOptions?) { lock.withLock { _applied = applied } }
}

/// Build B make-before-break renewal state (docs/BUILD_B_PLAN.md §5 R; owner R). One per call.
struct RenewalRun {
    /// A pre-open (the next call) is connecting.
    var preOpenInFlight = false
    /// When the current pre-open started (controller clock).
    var preOpenStartedAt: Double?
    /// The next call is connected and waits for the swap.
    var ready: ReadyCall?
    /// Failed pre-opens for this call (R5: retried at 2 s and 5 s).
    var failures = 0
    /// No pre-open before this time (retry backoff).
    var retryAt: Double = 0
    /// The old call died while the next one was connecting: swap the moment it connects.
    var oldLost = false
    /// Review fix: a hand-over exchange the server accepted, whose next call then failed: the server hangs
    /// the old call up at this time (controller clock). Kept across failed retries; cleared by a swap.
    var doomedDeadline: Double?

    struct ReadyCall {
        let answer: SDPAnswer
        let instructions: String?
        /// Server overlap in seconds; nil = the server did not keep the old call.
        let overlapSeconds: Double?
        /// Controller-clock time the next call's request went out.
        let exchangeStartedAt: Double
        let connectedAt: Double
    }

    var active: Bool { preOpenInFlight || ready != nil }
}

/// Plays nothing (used only when no earcon player was injected).
@MainActor
private final class SilentEarcons: EarconPlaying {
    func play(_ earcon: Earcon) {}
    func playFaultClose() {}
}

@MainActor
final class ConversationController: ObservableObject {
    // MARK: Published (phone UI, Live Activity, AppModel)
    // Read-only for other packages: only the controller's own files assign these.

    /// The spec's voice state (§4.1): single source for lens, phone and Live Activity.
    @Published private(set) var voiceState: VoiceState = .off
    /// Mic gate state as the phone / Live Activity show it.
    @Published private(set) var micOpen = false
    @Published var turns: [TurnTiming] = []
    /// Rolling user/assistant transcript lines for the phone UI (addressed turns only).
    @Published var transcript: [String] = []
    @Published var callId: String?
    /// Why the last session ended ("user_stop", "warm_timeout", ...).
    @Published var lastEndReason: String?
    /// Phone banner (§5.11 channels, §4.4 notices, Result ready). nil = none.
    @Published var notice: PhoneNotice?
    /// A search result is held during a call / Siri (§5.10): the phone shows "Result ready".
    @Published var resultReadyTopic: String?
    /// Aster's audio session paused the wearer's own audio (D1(d): the phone says so).
    @Published private(set) var wearerAudioPaused = false
    /// Aster is speaking (player queue audible) while the mic is closed: a late result, a
    /// notice or "I lost the mic." T4: Stop must stay reachable on lens, phone and Live Activity.
    @Published private(set) var speakingWithMicClosed = false
    /// A save offer the lens could not show (T6): its exact text, for the phone's Save / Not now.
    @Published var phoneOfferFact: String?
    /// Review fix: set when the pending save would change an older note (its text, phone only):
    /// Home shows Cancel · Keep both · Update instead of Save / Not now.
    @Published var phoneOfferOldText: String?
    /// Cold-start progress while `voiceState == .connecting` (FIX_PLAN §5.3, BIG_ROUND_PLAN §3):
    /// "Connecting" -> "Still connecting…" after 5 s -> "Voice service is slow. Trying again…"
    /// during the one automatic retry. nil outside a cold start.
    @Published var connectStage: VoiceConnectStage?
    /// The one status line for search / research / look (requirement 4). Seam: set by package V
    /// (ToolRouter delegate, look path); read by the lens note row (V) and the phone (U).
    @Published var taskStatus: TaskStatusLine?
    /// Build B task board (docs/BUILD_B_PLAN.md §3.2). Seam: set only by package T (ToolRouter delegate,
    /// look path, memo hook in ConversationController+Tasks.swift); read by the lens Activity panel
    /// (`VoiceLensSnapshot.tasks`) and the phone Now list (`NowInput.tasks`). Start order. Empty until T.
    @Published var tasks: [TaskItem] = []
    /// Memory v2 "Off the record" (MEMORY_SPEC §5.6): this conversation only, never sticky. The
    /// phone toggle (M4) calls `setOffRecord(_:)`; only the controller's files assign it.
    @Published var offRecord = false
    /// Build A voice memo (BUILD_A_PLAN §3.2): set only by the memo files (owner M); the lens shows
    /// the REC dot through `pushSnapshot`. nil = no memo recording.
    @Published var memo: MemoLensState? {
        didSet {
            guard memo != oldValue else { return }
            // Build A D7 (package M request): the mic-window and warm clocks hold while a memo records;
            // when it ends they restart from now, so a long memo never ends the conversation at stop.
            if memo == nil, oldValue != nil {
                windowClock.noteAddressedTurn(at: now)
                warmClock.restart(at: now)
                // Review fix: what waited for the memo (owed creates, held results) goes out now.
                tools.resumed()
            }
            pushSnapshot()
        }
    }

    /// STABILITY_SPEC §2.1: Aster's turn is not over yet: the player queue is audible, or the
    /// speaking hold still covers the end of the answer (drain + 1.2 s, 0.3 s once the server
    /// confirmed it, the open server buffer up to 4 s). Floor and turn logic (ToolRouter delegate,
    /// owner Q; the deriver; mic-closed speaking) read this. Audio and echo decisions keep the raw
    /// `realtime.playoutActive`. `flagSpeakingHold` off = the raw player queue (old 350 ms drain).
    var asterSpeaking: Bool {
        let raw = realtime.playoutActive
        guard experience.flagSpeakingHold else { return raw }
        return speakingHold.isSpeaking(playoutActive: raw, responseActive: responseActive, now: now)
    }

    // MARK: Wiring (AppModel)

    var lensController: LensController?
    var earcons: EarconPlaying?
    /// The only owner of the capture track (§10.1). Created on demand if AppModel did not set one.
    var micGate: MicGate? { didSet { attachGate() } }
    var history: HistoryStore?
    var memory: MemoryStore? { didSet { tools.memory = memory } }
    /// Memory v2 vault (docs/memory/BUILD_PLAN.md §3). Set by AppModel; owner of its use: M2.
    var vault: MemoryVault? { didSet { tools.vault = vault } }
    /// Patch A2 "remembers everything": the encrypted conversation archive and the automatic extraction.
    /// Set by AppModel+Memory (owner X1); nil until the vault is configured.
    var memoryLearner: MemoryAutoLearner? { didSet { applyMemorySettings() } }
    /// Patch A2: the addressed line a pause trigger already ran for (monotonic time).
    var memoryPauseTriggeredAt: Double?
    /// Experience settings (mic window, strict mode, warm time, sounds, ...). Set by AppModel.
    var experience = ExperienceSettings() {
        didSet { applyExperience(privacyChanged: experience.privateToLens != oldValue.privateToLens) }
    }
    /// "Until I pause" reminder for the phone (§4.3). Set by AppModel (local notification / banner).
    var onUntilPauseReminder: (() -> Void)?
    /// Quiet mode changed by voice or the lens rail (AppModel persists it in Settings).
    var onQuietChanged: ((Bool) -> Void)?
    /// Called when the backend says the device token is no longer valid (re-pair).
    var onDeviceAuthInvalid: (() -> Void)?
    /// Called when a cold Talk needs a new session (AppModel.startVoice prepares audio + options).
    /// Awaited by `talk(source:)`, so an intent's `perform` returns only once the start finished.
    var onStartRequested: (() async -> Void)?
    /// Lens self-test / setup nonce click arrived (frame id) (§11.2, PM 2).
    var onConfirmSeen: ((String) -> Void)?
    /// Patch M4 wear fix: the wearer spoke ("speech"), pressed Talk ("talk_<source>") or pinched ("pinch_<action>").
    /// `warmTalk` is a Talk into a live conversation (a cold Talk asks for the lens itself). AppModel forwards it
    /// to `GlassesSession.wearerActivity` (restarts the doff clock; a doffed reading never blocks the lens).
    var onWearerActivity: ((_ kind: String, _ warmTalk: Bool) -> Void)?
    /// F2-5: the glasses mic carried voice energy (`VoiceEnergy.isVoice`; at most one per stats sample).
    var onVoiceEnergy: (() -> Void)?
    /// FIX_PLAN §1.4: awaited before the audio session (HFP) comes up on a Talk, so HFP never
    /// comes up within 3 s of a DAT session create / stop. Returns the ms waited (bounded 3 s).
    var glassesGate: (@MainActor () async -> Double)?
    /// BIG_ROUND_PLAN D3: attach glasses speech for the C2 fallback without opening Meta AI
    /// (only if the DAT microphone permission is already granted). Returns true when attached.
    var attachGlassesSpeechSilently: (@MainActor () async -> Bool)?
    /// Coarse city for the context block ("Near:"), only with Location on (P5 sets it).
    var nearCity: String?
    /// ISO country of that city (quick search `place`, FAST_SEARCH_AND_VISION_SPEC §3.7).
    var nearCountry: String?

    // MARK: Look wiring (FAST_SEARCH_AND_VISION_SPEC §9; AppModel sets these)

    /// The glasses camera (nil: no camera path; every look is refused `camera_off`).
    var camera: GlassesCamera?
    /// Wear / thermal / battery / system pause of the session's glasses (LookGuard rules 6, 8).
    var lookDeviceState: (() -> LookDeviceSnapshot)?
    /// The device-facts ledger allows look on this audio config (LookGuard rule 2, §10.4).
    var lookRouteAllowed: ((AudioConfig) -> Bool)?
    /// Build A (STABILITY_SPEC §5.3 wiring): the transcript-card contingency (`transcriptCardsFallback`)
    /// is gone; `CardFallback` (owner L) builds the phone's fallback card behind `flagCardFallback`.
    /// Stop while a voice memo records ends the memo (Build A D7): `memoStopIfRecording` (+Memo).
    /// T2 frame clock. Must stay true in shipping builds (P4's capture clock is real now);
    /// false only for a bench test without a microphone.
    var enforceFrameClock = true
    /// Probe item 7 (locked-phone steps): the mic window and warm clocks are suspended while set.
    var clocksSuspendedByProbe = false
    /// Device-facts ledger H10 proven: retaking a released audio session from the background
    /// works. Until then a background Talk on a released session asks the wearer to open Aster
    /// instead of trying (activating a record session from the background is documented to fail).
    var backgroundReclaimProven = false
    /// Seconds after end of speech with no response before the turn is given up.
    var turnTimeoutSeconds: Double = 20
    /// C2 half-duplex tail after output audio.
    var outputTailSeconds: Double = 0.6
    /// Never keep a call open longer than this, whatever the server says (60-min Realtime limit).
    let hardSessionCapSeconds: Double = 3540
    /// Rotate silently this long before the session cap (§4.4: 55 of 60 min).
    var rotationLeadSeconds: Double = 300
    /// A failed route check is re-checked after this delay before acting.
    var routeDebounceSeconds: Double = 1.0
    /// aster-api refuses a second voice/call from one device within this many seconds of its
    /// last accepted attempt (`voice_too_soon`, backend VOICE_DEVICE_INTERVAL_SECONDS = 20).
    /// Every reconnect / rotation waits at least this long after the last accepted attempt.
    var voiceCallMinIntervalSeconds: Double = 20
    /// Margin added to the interval for network latency between the phone's clock and the
    /// server's acceptance time.
    var voiceCallIntervalMarginSeconds: Double = 1.5

    let realtime: RealtimeClient
    let audio: AudioRoute
    let lens: LensDisplay
    let tools: ToolRouter
    let speech: SpeechSource
    private(set) var api: AsterAPI
    let log: ProbeLog

    // MARK: Internal state (shared with the extension files)

    var gate: MicGate!
    var options: VoiceCallOptions? {
        didSet {
            if oldValue?.memoryAuto != options?.memoryAuto || oldValue?.memoryV2 != options?.memoryV2 { applyMemorySettings() }
        }
    }
    var lastOptions: VoiceCallOptions?
    /// Bumped whenever a call is replaced or the conversation ends; async work checks it.
    var generation = 0
    var phase: VoiceSessionPhase = .off
    var closedAs: MicClosedState = .standby
    var channelOpen = false
    /// The server-pinned instructions returned by voice/call (D4); nil from older servers.
    var baseInstructions: String?
    var sessionStart: Double = 0
    var sessionLimitSeconds: Double = 900
    /// The cold Talk that is waiting for a session (source for logs; its gate opens on connect).
    var pendingTalk: TalkSource?
    var lastStartError: String?
    var reconnectBackoff = RetryBackoff()
    var reconnectTask: Task<Void, Never>?
    var problemPlayedForDrop = false
    var callInFlight = false
    /// A call swap (`rotate`) is in flight: a recording memo rides through it (review fix).
    var memoRotationInFlight = false
    /// Build B renewal (owner R): the make-before-break run of the current call.
    var renewal = RenewalRun()
    /// `renewal:"handover"` calls this app run that came back without an overlap (a server that
    /// predates Build B, or one that lost track of the old call). From
    /// `RenewalHandover.unsupportedAfterNoOverlapAnswers` on, renewals use the close-then-open
    /// rotation (tasks kept, R6).
    var renewalNoOverlapAnswers = 0
    /// Build B: the make-before-break swap is preparing / promoting the next call. The tool router is
    /// held for the whole step, so no owed delivery or create reaches either call until
    /// `handOverToRenewedCall()` has run on the new one.
    var renewalSwapInProgress = false
    /// The cold call should open the gate when it connects (D7: the earcon only when the mic is real).
    var openGateOnConnect = false
    /// The wearer withdrew a cold Talk (Pause before the call request went out): the start is
    /// abandoned before any paid call, and nothing re-arms the gate (T1).
    var talkWithdrawn = false
    /// Review fix (K6): the source of the latest Talk in force (set by `talk(source:)`, cleared by an
    /// abandoned start and a teardown). The "Hey Meta" timeout withdraws only a voice-invocation Talk.
    var talkSourceInForce: TalkSource?
    /// A reconnect attempt is scheduled (its backoff timer is running). A late `.failed` from the
    /// attempt that already failed must not consume a second backoff slot.
    var reconnectTimerPending = false
    /// The server's per-device pacing as the phone mirrors it (BIG_ROUND_PLAN D2): only a
    /// successful call sets the 20 s interval.
    var voicePacing = VoicePacing()
    /// voice/call attempts made for the current cold Talk (D2: at most 2).
    var coldAttempts = 0
    /// When the current cold start began (connect-stage words), and whether its one automatic
    /// retry is running.
    var coldStartBeganAt: Double?
    var coldRetrying = false
    /// Patch M2 review: the interruption bookkeeping (pure, `InterruptionEpisodeBook`).
    var interruptionBook = InterruptionEpisodeBook()
    /// An iOS audio interruption holds the mic since this time (warm clock held; FIX_PLAN §10 item 2).
    var interruptionSince: Double? {
        get { interruptionBook.since }
        set { interruptionBook.since = newValue }
    }
    /// The interruption closed an OPEN mic and the wearer has not paused since: an `.ended` with
    /// `shouldResume` may reopen it.
    var interruptionResumeArmed: Bool {
        get { interruptionBook.armed }
        set { interruptionBook.armed = newValue }
    }
    /// Patch A1: reclaim retries for an interruption that never reports `ended` (InterruptionReclaim).
    var interruptionReclaim = InterruptionReclaim()
    var interruptionReclaimTask: Task<Void, Never>?
    /// Patch M2 review (K7): the slow reclaim kept going after an `ended` without `shouldResume`. Kept apart
    /// from `interruptionSince` so the began/ended bookkeeping and the warm-clock hold close with `ended`;
    /// cleared by Talk, a successful resume, a new `began`, the reclaim stopping or giving up, and teardown.
    var interruptionTrickleSince: Double? {
        get { interruptionBook.trickleSince }
        set { interruptionBook.trickleSince = newValue }
    }
    /// Patch A1: the voice state the lens last got, and the re-derive at the end of a short-interruption
    /// hold (InterruptionLensHold).
    var lensShownVoice: VoiceState?
    var lensHoldTask: Task<Void, Never>?
    /// HTTP status of the last failed voice/call attempt (0 = transport / none).
    var lastCallErrorStatus = 0
    /// The call dropped while the mic was closed: no paid reconnect until the wearer's next Talk.
    var callDead = false
    /// Summary carried into the next call of this conversation (reconnect / rotation).
    var carryOver: String?
    /// Short summary kept after OFF (§4.3) for the next conversation's "Background" line.
    /// In memory only; cleared when its source conversation is deleted from History.
    var backgroundSummary: String?
    /// The History record `backgroundSummary` was built from.
    var backgroundSourceId: UUID?
    var conversationOpen = false {
        didSet { if conversationOpen != oldValue { conversationSeq += 1 } }
    }
    /// r2 follow-up (renewal skeptic): changes when a conversation opens or closes, never at a call swap. Async work that
    /// belongs to the conversation rather than to one call (the ending wait, the camera announce wait) checks it instead
    /// of `generation`, which every renewal swap bumps.
    var conversationSeq = 0
    var noticesSpoken: Set<String> = []
    var lensLossSpoken = false
    /// "Lens is off for now; I'll keep talking." waits for the next Talk when the loss happened
    /// with the mic closed (nothing is spoken into a paused session, G2).
    var lensLossLineHeld = false
    /// A spoken notice that arrived with the mic closed: said after the next Talk.
    var heldSpokenNotice: PhoneNotice?
    /// An ending notice (thermal / battery) was just asked to speak: the end waits for it.
    var endNoticeRequestedAt: Double?

    var windowClock = MicWindowClock(mode: .untilPause, now: 0)
    var warmClock = WarmClock(warm: .m2)
    var addressing = AddressingPolicy(strict: false)

    // Turn / response bookkeeping
    var wearerSpeaking = false
    var awaitingReplySince: Double?
    var thinkingWithdrawn = false
    var responseActive = false
    var responseHadAudio = false
    var sawNonWaitTool = false
    var ackPlayedThisTurn = false
    var bargedIn = false
    var turnAddressed = false
    var pendingWearerLine: String?
    /// The server's input item of the turn in progress (from speech_started).
    var currentInputItemId: String?
    /// Input items whose response was wait_for_user only (side talk): their late transcripts
    /// are never written to History.
    var sideTalkItemIds: [String] = []
    /// Wave 2 (cloud bridge P8c; shared with capture and meeting-brief): when the last side-talk turn was noted
    /// (`noteSideTalkItem`, the controller's clock). Results stay off the voice and chimes stay off within 60 s of it.
    var lastSideTalkAt: Double?
    /// Input items Aster answered: a late transcript goes straight to History.
    var answeredItemIds: [String] = []
    /// r2 (ConversationController+Addressing.swift): the turn facts the side-talk and bare-name decisions need.
    var addressingBook = AddressingTurnBook()
    /// Bumped on every speech_started (addressed or not): the lens uses it for "a new question
    /// was asked since the card went up" (§9.1), independent of the cosmetic Hearing state.
    var wearerTurnCount = 0
    /// Wearer turns (VAD or typed) whose response Aster ANSWERED with audio or a real tool: the
    /// quick lane's "moved on" signal (§5.4). A cough, side talk or a wait_for_user turn does
    /// not count.
    var wearerRequestCount = 0
    var lastUserUtterance: (text: String, at: Double)?
    /// Memory v2 (MEMORY_SPEC §2.5): the wearer's ADDRESSED lines of this conversation with their
    /// monotonic times, newest last (grounding, intent, offers). Bounded; never logged.
    var addressedUtterances: [MemoryUtterance] = []
    /// When the line in `pendingWearerLine` was heard (its addressed entry keeps that time).
    var pendingWearerLineAt: Double?
    /// The last card the wearer saw (its text, monotonic send time): path C "save that".
    var lastShownCard: MemoryUtterance?
    /// S2 / M2: the turn whose transcript gap was logged (once per turn).
    var memoryGapLoggedTurn = 0
    /// The latest transcript that belongs to the current turn (set after the side-talk and
    /// late-transcript checks), with its input item: recall's "asked aloud" reads only this.
    var currentTurnUtterance: (text: String, at: Double, itemId: String?)?
    var replyText = ""
    var handledCallIds: Set<String> = []
    var loggedTurnIndex = 0
    var lastPlayout = false
    /// STABILITY_SPEC §2.1 speaking hold, and its `speaking_hold` log tracker.
    var speakingHold = SpeakingHold()
    var holdLog = SpeakingHoldLog()
    /// The next lens snapshot is the one pushed by a hold release (Stop, cleared, interrupt,
    /// addressed barge-in): `VoiceLensSnapshot.speakingReleased` (one-shot).
    var pendingSpeakingReleased = false {
        didSet { if pendingSpeakingReleased, !oldValue { pendingSpeakingReleasedAt = now } }
    }
    var pendingSpeakingReleasedAt: Double?
    /// Addressed wearer speech starts (STABILITY_SPEC §3.3 new-topic rule; A15).
    var addressedTurnCount = 0
    /// Build A A16 measurement: the response in progress, the VAD split detector, the phone's own
    /// end of speech, the session's pinned tool names (logged once per session).
    var currentResponseId: String?
    var vadSplit = VADSplitDetector()
    var localEos = LocalEndOfSpeech()
    /// The current response called show_card (CardFallback `responseHadShowCard`).
    var responseHadShowCard = false
    /// Patch M1: the `wearerTurnCount` whose spoken answer card was sent (once per turn).
    var spokenCardTurn: Int?
    var speechEndedAt: Double?
    var resumedChip: (topic: String, until: Double)?
    var caption: String?
    var lastCaptionAt: Double = 0
    /// Lens v2 live captions (founder 2 Oct): finalised conversation lines (your addressed words, Aster's
    /// spoken replies), newest last, RAM only. Cleared with the transcript.
    var lensCaptions: [LensCaptionLine] = []
    var lastCardLines: [String] = []
    var gateOpenedAt: Double?
    var lastSnapshot: VoiceLensSnapshot?
    var lastContextKey: String?
    var lastContextSentAt: Double = 0
    var contextTask: Task<Void, Never>?
    /// Responsive round (fast-reply): a change waiting for its send, and the turn whose send went (`ContextSendRule`).
    var contextBook = ContextSendBook()
    var ticker: Task<Void, Never>?
    var routeCheckTask: Task<Void, Never>?
    var pausedForRouteLoss = false
    /// Foundation patch F2-2: when the last guarded glasses-input re-selection ran (RouteReselectPolicy cooldown).
    var routeReselectAt: Double?
    /// F2-2: a re-selection is running (a second Talk waits for its outcome instead of starting another).
    var routeReselectTask: Task<Bool, Never>?
    var firstInboundRouteChecked = false
    var recentOutputs: [(text: String, at: Double)] = []
    var lastSpeechReviveAt: Double = 0
    /// Close of the previous call deferred until its last earcons are mixed (T3); a new call waits for it.
    var pendingClose: Task<Void, Never>?
    var pendingCloseToken = 0
    /// Audio IO is suspended because the session was released for the wearer's audio / an interruption.
    var audioIOSuspended = false

    // Look state (ConversationController+Look.swift)
    var look: LookRun?
    var lookImage: LookImageItem?
    var lookStarts: [Double] = []
    var lookAckWaiter: (itemId: String, continuation: CheckedContinuation<Bool, Never>)?
    /// When the current turn's speech ended (speech_stopped / C2 final) and its input item.
    var turnSpeechEndedAt: Double?
    /// AddressingPolicy's own verdict for the current turn (follow-up window / Talk / the name),
    /// NOT raised by the model calling a tool (LookGuard rule 4).
    var turnAddressedByPolicy = false
    var turnSpeechItemId: String?
    /// The gate closed since this time (LookGuard rule 5: a Pause after the ask withdraws it).
    var gateClosedAt: Double?
    /// When the audio route was last configured, reclaimed or changed (§10.4 rule 1 settle).
    var routeSettledFrom: Double?

    // Discretion state (ConversationController+Discretion.swift, docs/DISCRETION_SPEC.md)
    /// The wearer's quiet-mode choice (Settings value; toggled by voice, lens and phone).
    var quietRequested = false
    /// What the live session was told since the pinned (spoken, preset VAD) start. Published: the
    /// phone's Now screen shows whether quiet is in effect.
    @Published var appliedQuiet = false
    var appliedWhisper = false
    /// The current response produced text (quiet mode): never audio evidence.
    var responseHadText = false
    /// When the current wearer turn began (speech_started), for "a card answered this turn".
    var turnStartedAt: Double?
    var softSpeech = SoftSpeechMonitor()
    /// A quiet answer could not reach the lens and was spoken instead: output stays audio until the
    /// wearer's next turn starts (so the fallback is not itself turned into lens text).
    var quietSpeechUntilNextTurn = false
    /// A quiet answer card that could not be sent while the channel was down (reconnecting,
    /// offline): shown once when the call is live again, if still recent.
    var pendingQuietCard: (content: LensContent, at: Double)?

    /// Probe item 6: conversation frames stay off the lens while true.
    private(set) var lensHeldByProbe = false
    private var pumps: [Task<Void, Never>] = []

    init(realtime: RealtimeClient, audio: AudioRoute, lens: LensDisplay, tools: ToolRouter,
         speech: SpeechSource, api: AsterAPI, log: ProbeLog = .shared) {
        self.realtime = realtime
        self.audio = audio
        self.lens = lens
        self.tools = tools
        self.speech = speech
        self.api = api
        self.log = log
        tools.delegate = self
        // Playout edges (P4 evidence) feed the speaking hold and re-derive at once instead of
        // waiting for the next tick.
        realtime.onPlayoutChange = { [weak self] active, monoNs in
            MainActor.assumeIsolated { self?.playoutChanged(active: active, monoNs: monoNs) }
        }
        attachGate()
        applyExperience()
        startPumps()
    }

    /// Monotonic seconds (ProbeClock, CLOCK_UPTIME_RAW).
    var now: Double { Double(ProbeClock.monoNs()) / 1e9 }

    /// Replaces the API client (base URL change / re-pair). Only while no session is live.
    func setAPI(_ api: AsterAPI) {
        guard phase == .off || isEndedPhase else { return }
        self.api = api
        tools.api = api
        memory?.api = api
    }

    var isEndedPhase: Bool { if case .ended = phase { return true }; return phase == .offline }

    private func attachGate() {
        // AppModel normally injects the gate; the fallback keeps the controller usable on its own.
        let g = micGate ?? MicGate(track: realtime, earcons: earcons ?? SilentEarcons())
        if micGate !== g { micGate = g }
        gate = g
        g.onChange = { [weak self] open, reason in self?.gateChanged(open: open, reason: reason) }
    }

    /// `privacyChanged`: "private details: lens only" was switched (the fast-reply fix-up: the model hears it at once).
    private func applyExperience(privacyChanged: Bool = false) {
        windowClock.mode = experience.micWindow
        warmClock.warm = experience.warmTime
        addressing.strict = experience.strictMode
        tools.undoWindow = experience.undoWindow
        tools.privateToLens = experience.privateToLens
        fastAnswersSettingsApplied()   // W2 fast answers FA1-6 follow-up: off ends the specs no call has adopted
        applyMemorySettings()
        if !experience.captionAster { caption = nil }
        quietRequested = experience.quietMode
        applyDiscretion(reason: "settings")
        if privacyChanged {
            // Responsive round fix-up (the fast-reply skeptic's must-fix 2): a privacy change reaches the model at once,
            // whatever the floor, as quiet mode does (applyDiscretion): "Private details: may be said aloud." comes or goes
            // now, so the reply to his next words, even said over Aster, reads it. It waited for a free floor.
            contextTask?.cancel()
            contextTask = nil
            sendContextNow()
        } else {
            scheduleContextUpdate()
        }
        pushSnapshot()
    }

    // MARK: Evidence -> voice state

    /// Re-derives `voiceState` from evidence and acts on faults. Called on every tick and event.
    func refreshVoiceState() {
        let t = now
        let evidence = currentEvidence(at: t)
        let outcome = VoiceStateDeriver.derive(evidence)
        if outcome.micFrameStale, enforceFrameClock, phase == .live {
            micLost()
            return
        }
        // s1025 quality (A1): frames arrive but carry only digital zeros after a slow start on a Bluetooth input.
        if enforceFrameClock, phase == .live, checkMicSilence(at: t, evidence: evidence) { return }
        trackPlayout(at: t)
        setVoiceState(outcome.state)
        updateConnectStage(at: t)
        pushSnapshot()
    }

    /// FIX_PLAN §5.3: the phone's words while a cold start runs (the lens keeps its CONNECTING frame).
    private func updateConnectStage(at t: Double) {
        var stage: VoiceConnectStage?
        if let began = coldStartBeganAt, sessionStart == 0 {
            switch phase {
            case .connecting, .reconnecting: stage = VoicePacing.connectStage(elapsed: t - began, retrying: coldRetrying)
            default: stage = nil
            }
        }
        if stage != connectStage { connectStage = stage }
    }

    func currentEvidence(at t: Double) -> VoiceEvidence {
        var e = VoiceEvidence()
        e.phase = phase
        e.micGateOpen = gate.isOpen
        e.gateOpensOnConnect = openGateOnConnect
        e.closedAs = closedAs
        e.frameClockApplies = enforceFrameClock && (options?.audioConfig.usesWebRTCMic ?? true)
        let frameNs = realtime.lastCaptureFrameMonoNs
        e.lastFrameAt = frameNs == 0 ? nil : Double(frameNs) / 1e9
        e.gateOpenedAt = gateOpenedAt
        // s1025 quality (A1): the cold-start buffer counts from the input unit's start (speech-path device).
        if let input = realtime.speechPathEvidence {
            e.inputStartedAt = input.inputStartedNs == 0 ? nil : Double(input.inputStartedNs) / 1e9
            e.inputStartPendingSince = input.inputStartPendingSinceNs == 0 ? nil : Double(input.inputStartPendingSinceNs) / 1e9
        }
        e.channelOpen = channelOpen
        e.asterSpeaking = asterSpeaking
        // A13: an addressed end of speech shows Thinking at once (never the in-between Listening).
        e.thinkingAtOnce = turnAddressed && turnAddressedByPolicy
        e.wearerSpeaking = wearerSpeaking
        e.awaitingReplySince = awaitingReplySince
        e.thinkingWithdrawn = thinkingWithdrawn || !turnAddressed
        if let w = tools.working(now: t) {
            e.toolPendingSince = w.since
            e.toolTopic = w.topic
            e.toolWorkingWindow = w.window
        }
        e.lookingTopic = lookingTopic
        e.now = t
        // Side-talk quiet (§4.3): Hearing you is shown only for an addressed turn.
        if !turnAddressed { e.wearerSpeaking = false }
        return e
    }

    private func setVoiceState(_ next: VoiceState) {
        if next != voiceState {
            log.log("conv_state", data: ["from": .string(voiceState.logName), "to": .string(next.logName)])
            voiceState = next
        }
        if micOpen != gate.isOpen { micOpen = gate.isOpen }
        let closedSpeaking = phase == .live && !gate.isOpen && asterSpeaking
        if speakingWithMicClosed != closedSpeaking { speakingWithMicClosed = closedSpeaking }
    }

    /// Pushes the lens snapshot when it changed (§4.1 "Lens frame" column is P2's).
    func pushSnapshot(force: Bool = false) {
        guard let lensController, !lensHeldByProbe else { return }
        let t = now
        var s = VoiceLensSnapshot()
        // Patch A1: a short interruption keeps the lens steady (InterruptionLensHold).
        let shownVoice = InterruptionLensHold.shown(actual: voiceState, lastShown: lensShownVoice,
                                                    interruptionSince: interruptionSince, armed: interruptionResumeArmed,
                                                    now: t)
        s.voice = shownVoice
        lensShownVoice = shownVoice
        if let until = InterruptionLensHold.holdEnds(actual: voiceState, shown: shownVoice, interruptionSince: interruptionSince) {
            if lensHoldTask == nil {
                let delay = max(0.01, until - t + 0.01)
                lensHoldTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard let self else { return }
                    self.lensHoldTask = nil
                    self.pushSnapshot()
                }
            }
        }
        s.routeQualifier = routeQualifier
        s.addressedTurn = turnAddressed
        if let chip = resumedChip, t < chip.until { s.resumedTopic = chip.topic } else { resumedChip = nil }
        s.resultReadyTopic = resultReadyTopic
        s.caption = experience.captionAster ? caption : nil
        s.speechEndedAt = speechEndedAt
        s.speakingWithMicClosed = phase == .live && !gate.isOpen && asterSpeaking
        s.wearerTurns = wearerTurnCount
        s.addressedTurns = addressedTurnCount
        s.speakingReleased = pendingSpeakingReleased
        s.quiet = appliedQuiet
        s.quietToggle = phase == .live && lensController.availability == .available
        s.taskStatus = taskStatus
        s.tasks = tasks
        s.offRecord = offRecord
        s.memo = memo
        s.captions = experience.lensCaptions ? lensCaptions : []
        // G6 echo verdict per route: SPEAKING says "Pinch to stop" where voice barge-in is off (§4.1).
        // s1025 r2 (item 2): also during the hold after Aster's own echo was heard.
        if options?.audioConfig != nil { s.halfDuplex = halfDuplexNow }
        // s1025 r2 (item 6): the silent glasses mic's own words on the fault frame while the mic stays lost.
        if !gate.isOpen, closedAs == .paused(.micLost) { s.micFault = addOns.micFault }
        guard force || s != lastSnapshot else { return }
        lensController.voiceChanged(s)
        // `speakingReleased` is latched until the lens has actually left Speaking (review fix): the
        // raw playout evidence can still say audible for a tick or two after Stop, and a release used
        // up on that still-Speaking snapshot would let the exit wait for the 1.5 s rail hold. The latch
        // ends on the first non-speaking snapshot, or after `SpeakingReleaseLatch.maxSeconds`.
        // Its reset alone never pushes another snapshot (lastSnapshot keeps the latched value).
        if SpeakingReleaseLatch.shouldClear(pending: pendingSpeakingReleased, voice: s.voice,
                                            setAt: pendingSpeakingReleasedAt, now: t) {
            pendingSpeakingReleased = false
            pendingSpeakingReleasedAt = nil
            s.speakingReleased = false
        }
        lastSnapshot = s
    }

    /// "Earbud mic" when the mic is not the glasses' own (§4.1, PM 1). A conversation never runs
    /// on the phone mic (glasses only, BIG_ROUND_PLAN D3).
    var routeQualifier: String? {
        switch options?.audioConfig {
        case .c5?: return PreferredMic.earbuds.qualifier
        default: return nil
        }
    }

    /// Player-queue edge from RealtimeClient (P4 evidence): the speaking hold's input.
    func playoutChanged(active: Bool, monoNs: UInt64) {
        let at = monoNs == 0 ? now : Double(monoNs) / 1e9
        let lastAudible = realtime.lastPlayoutDrainedMonoNs
        speakingHold.playout(active: active, at: at, lastAudibleEnd: lastAudible == 0 ? nil : Double(lastAudible) / 1e9)
        refreshVoiceState()
    }

    /// STABILITY_SPEC §2.1 split. On every REAL drain (raw player queue, as before): first audio,
    /// `speechEndedAt` (the card TTL is not stretched), the follow-up window and the mic window
    /// (a reply inside the hold tail is still addressed), the C2 mute / output tail (audio
    /// decisions). Once per answer, at the END OF THE HOLD: caption clearing, giving the wearer's
    /// audio back (mic-closed speech) and the `speaking_hold` log; the lens reads the held voice state.
    private func trackPlayout(at t: Double) {
        let playing = realtime.playoutActive
        if playing != lastPlayout {
            lastPlayout = playing
            if playing {
                awaitingReplySince = nil
                vadSplit.replyAudioStarted()
                noteReplyAudible(at: t)   // s1025 r2 fix-up: an echo starts within a second of the reply becoming audible
                noteFirstAudio(atNs: ProbeClock.monoNs(), source: "playout")
                if options?.audioConfig == .c2 { speech.setMuted(true) }
            } else {
                let drainedNs = realtime.lastPlayoutDrainedMonoNs
                let ended = drainedNs == 0 ? t : Double(drainedNs) / 1e9
                speechEndedAt = ended
                addressing.asterFinishedSpeaking(at: ended)
                windowClock.noteAsterSpoke(at: ended)
                if options?.audioConfig == .c2 { startOutputTail() }
                echoReplyDrained()   // int-next-2b check: an echo's cut reply queued behind what just played
            }
        }
        trackHold(at: t, rawActive: playing)
    }

    /// The held turn's start / bridge / end (`speaking_hold`) and its once-per-answer effects.
    private func trackHold(at t: Double, rawActive: Bool) {
        let held = asterSpeaking
        let hold = speakingHold
        let active = responseActive
        let events = holdLog.update(held: held, rawActive: rawActive, serverOpen: hold.serverBufferOpen, now: t,
                                    endCause: hold.endCause(responseActive: active, now: t))
        for event in events {
            switch event {
            case .start:
                log.log("speaking_hold", data: ["phase": "start"])
            case .bridge(let gapMs, let serverOpen):
                log.log("speaking_hold", data: ["phase": "bridge", "gap_ms": .int(gapMs), "server_open": .bool(serverOpen)])
                lensController?.recordMetric(.speakingBridge)
            case .end(let cause, let heldMs):
                log.log("speaking_hold", data: ["phase": "end", "cause": .string(cause), "held_ms": .int(heldMs)])
                caption = nil
                // A line spoken with the mic closed (late result, notice) is over: give the
                // wearer's own audio back now (D1(d)).
                if !gate.isOpen { releaseAudioForWearer(reason: "speech_drained") }
            }
        }
    }

    /// Ends the speaking hold now (Stop, buffer cleared, interrupt, addressed barge-in). The lens
    /// gets `speakingReleased` on the snapshot this pushes, so the exit is sent at once.
    func releaseSpeakingHold(_ cause: SpeakingHold.ReleaseCause) {
        let wasHeld = asterSpeaking
        speakingHold.release(cause)
        if wasHeld { pendingSpeakingReleased = true }
        refreshVoiceState()
    }

    // MARK: Ticker (0.1 s while a conversation exists)

    func startTicker() {
        guard ticker == nil else { return }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let self else { return }
                // OFFLINE keeps ticking: its warm time ends it (OFF).
                if self.phase == .off || Self.isEnded(self.phase) { self.ticker = nil; return }
                self.tick()
            }
        }
    }

    func stopTicker() {
        ticker?.cancel()
        ticker = nil
    }

    #if DEBUG
    /// s1025 r2 fix-up test seam (Debug only): one pass of the ticker's own `tick()`, so hosted tests reach what the tick
    /// calls (the echo hold, the glasses-gone notice, the phone-speaker check) through the timer's path.
    func debugTickForTests() { tick() }
    #endif

    private func tick() {
        let t = now
        tools.tick()
        lookTick(at: t)
        memoryAutoTick(at: t)
        recentContextFlushPending()
        fastTick(at: t)   // W2 fast answers FA0-2: a lookup with no answer audio 30 s after its call
        refreshVoiceState()
        guard phase == .live || phase == .offline || isConnectingOrReconnecting else { return }
        maybePlayAck(at: t)
        echoHoldTick()   // s1025 r2 (item 2): voice barge-in comes back after the echo's hold
        glassesGoneTick()   // s1025 r2 (item 7): the glasses did not come back: the phone says so once
        speechOutputTick()   // s1025 r2 (item 4): a missed route event never leaves Aster muted
        // A recording memo holds both clocks (Build A D7): the conversation stays warm until it stops.
        let suspended = clocksSuspendedByProbe || memo != nil
        wearerAudioPaused = audio.pausedOtherAudio
        windowClock.pausedOtherAudio = audio.pausedOtherAudio
        if gate.isOpen, phase == .live, !suspended {
            if windowClock.shouldClose(now: t) {
                log.log("conv_window_expired", data: ["mode": .string(windowClock.mode.rawValue)])
                enterStandby(reason: .windowExpired)
            } else if windowClock.reminderDue(now: t, everyMinutes: experience.untilPauseReminderMinutes) {
                log.log("conv_until_pause_reminder")
                notice = PhoneNotice(id: "until_pause_reminder", channel: .info,
                                     phoneText: "Aster's mic has been open \(experience.untilPauseReminderMinutes) min. Pause?",
                                     spoken: nil)
                onUntilPauseReminder?()
            }
        }
        let heldByInterruption = InterruptionResume.warmClockHeld(interruptionSince: interruptionSince, now: t)
        if !gate.isOpen, phase == .live || phase == .offline, !suspended, !heldByInterruption, warmClock.expired(now: t) {
            // OFFLINE has no other exit of its own: after the warm time the session goes OFF
            // (display released, Live Activity ended, audio deactivated).
            goOff(reason: phase == .offline ? "offline_warm_timeout" : "warm_timeout")
            return
        }
        if let since = awaitingReplySince, !responseActive, t - since >= turnTimeoutSeconds {
            log.log("conv_turn_timeout", data: ["seconds": .double(turnTimeoutSeconds)])
            awaitingReplySince = nil
        }
        if experience.captionAster, voiceState == .speaking, t - lastCaptionAt >= 1.2 { updateCaption(at: t) }
        checkRotation(at: t)
        // Responsive round (fast-reply): once, until it went. Before, every tick 10 min after the last send restarted the
        // 1 s settle, so no context went at all until a lens or quiet change forced one.
        if t - lastContextSentAt >= 600, !contextBook.owed { scheduleContextUpdate() }
    }

    var isConnectingOrReconnecting: Bool {
        switch phase {
        case .connecting, .reconnecting: return true
        default: return false
        }
    }

    /// Ack (§7): THINKING with no audio and no preamble at 1.2 s, once per turn, only when the
    /// response has started an audio item or a real tool call, never after a barge-in, never
    /// for side talk. W2 fast answers TF-1 (critique A8): never once a result chime played or a create carrying a result
    /// went out since his end of speech (`LookupEarcons`): at most one earcon per lookup before the answer. Its
    /// follow-up: not yet while a result delivery runs or the turn's lookup call is not run yet (an answer on its way),
    /// and a skipped ack is logged once per turn (`fast_ack_skipped`).
    private func maybePlayAck(at t: Double) {
        // Quiet mode: the lens says Thinking; no sound (docs/DISCRETION_SPEC.md §4).
        guard !appliedQuiet, voiceState == .thinking, turnAddressed, !ackPlayedThisTurn, !bargedIn,
              let since = awaitingReplySince, t - since >= LensTiming.ackDelay,
              !realtime.playoutActive, responseHadAudio || sawNonWaitTool else { return }
        guard LookupEarcons.ackAllowed(endOfSpeech: since, lastResultEarconAt: tools.lastResultEarconAt,
                                       lastResultCreateAt: tools.lastResultCreateAt, deliveryRunning: tools.deliveryRunning,
                                       lookupCallPending: fastLookupCallPending(since: since)) else {
            fastAckSkipped(since: since)
            return
        }
        ackPlayedThisTurn = true
        earcons?.play(.ack)
    }

    private func updateCaption(at t: Double) {
        lastCaptionAt = t
        let sentence = replyText.split(whereSeparator: { ".!?".contains($0) }).last.map(String.init) ?? replyText
        let words = sentence.split(separator: " ")
        var out: [Substring] = []
        for w in words.reversed() {
            if (out.map(\.count).reduce(0, +) + out.count + w.count) > LensBudget.meta { break }
            out.insert(w, at: 0)
        }
        let text = out.joined(separator: " ")
        caption = text.isEmpty ? nil : text
        pushSnapshot()
    }

    // MARK: Gate

    private func gateChanged(open: Bool, reason: MicReason) {
        micOpen = open
        let t = now
        selfSpeechGateChanged(open: open)   // s1025 r2 (item 1): the server's VAD segment across the gate
        micSilenceGateChanged(open: open)   // s1025 r2 (item 6): this gate-open's silent-mic counts
        if open {
            gateOpenedAt = t
            addOns.wearerPause = nil   // Quality 25 Oct r3 follow-up (gone): the wearer's own pause ends with the mic open
            windowClock.micOpened(at: t)
            warmClock.micOpened()
            addressing.wearerPressedTalk(at: t)
            turnAddressed = true
            speakHeldLines()
        } else {
            gateOpenedAt = nil
            gateClosedAt = t
            warmClock.micClosed(at: t)
            wearerSpeaking = false
            awaitingReplySince = nil
            // Pause / STANDBY / End / call / Siri / doff / fold: a look stops at once and the
            // photo leaves the conversation (vision spec §9.4).
            lookGateClosed(reason: reason)
        }
        if options?.audioConfig == .c2 {
            speech.setMuted(!open)
            if open { speech.start() }
        }
        if open { tools.resumed() }
        log.log("mic_gate", data: ["open": .bool(open), "reason": .string(reason.rawValue)])
        refreshVoiceState()
        scheduleContextUpdate()
    }

    // MARK: Probe (D9)

    /// Probe item 6: hold conversation frames off the lens (phone mirror still updates).
    func setLensHeldByProbe(_ held: Bool) {
        guard held != lensHeldByProbe else { return }
        lensHeldByProbe = held
        log.log("conv_lens_hold", data: ["held": .bool(held)])
        // Quiet needs the lens: a held lens speaks, and releasing it restores quiet (review fix).
        applyDiscretion(reason: "probe_hold")
        if !held { pushSnapshot(force: true) }
    }

    /// The app came to the foreground. Nothing to repair on the lens: frames are derived.
    func appBecameActive() {
        log.log("conv_app_active", data: ["state": .string(voiceState.logName)])
    }

    // MARK: Helpers

    func appendTranscript(_ line: String) {
        transcript.append(line)
        if transcript.count > 60 { transcript.removeFirst(transcript.count - 60) }
    }

    /// Long-lived single consumers of the realtime and speech streams.
    /// They are never cancelled: cancelling would finish the AsyncStream.
    private func startPumps() {
        let updates = realtime.updates
        let speechEvents = speech.events
        pumps.append(Task { [weak self] in
            for await update in updates {
                guard let self else { return }
                self.handle(update: update)
            }
        })
        pumps.append(Task { [weak self] in
            for await event in speechEvents {
                guard let self else { return }
                self.handleSpeech(event)
            }
        })
    }
}

/// UIApplication state as a log string (main actor).
@MainActor
enum AppModelAppState {
    static func current() -> String {
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }
}
