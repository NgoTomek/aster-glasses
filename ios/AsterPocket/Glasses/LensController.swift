// LensController: the lens side of the experience (LENS_EXPERIENCE.md §3.3, §4, §5, §9).
// Owner: P2. Imports no SwiftUI and no MWDAT (it drives LensDisplay, which owns DAT).
//
// Owns: the current card slot (TTL / pinned / paging), Last card, keep-alive, lens
// availability (dismissed / hidden / lost / cards off), the derived state frame, the
// display lifecycle per conversation (D10) and the §8.5 tool result. The conversation
// (P3) pushes `VoiceLensSnapshot`s and card requests; lens-local actions (Done, Hide,
// Next, More, Got it, End list, Sources, Last card) are handled here; every other
// action is forwarded on `events`.
//
// Contract:
// - `voiceChanged(_:)` on every voice-state change; the controller re-derives and submits
//   the frame the CURRENT state calls for (never replays an expired card, PM 8).
// - `present(_:)` sends a validated model card and returns the §8.5 result. `sent` is
//   Display.send success, never "seen" (PM 2).
// - `conversationWillBegin()` at the first Talk (display.start), `conversationDidEnd()` at
//   OFF / ENDED (clearDisplay, then display.stop), §4.4.
// - `events` is single-consumer (AppModel -> ConversationController).
// - `mirror` is the phone's copy of the last frame SENT (§11.3, PM 26).
// Build A (package L, docs/BUILD_A_PLAN.md §5 L; STABILITY_SPEC §1-§6):
// - every derived frame goes through the repaint governor (`LensRepaintGovernor`): identical frames
//   are never re-sent, mic truth / Stop entry / content go at once, cosmetic swaps wait 0.7 s and
//   rail-only repaints are at most one per 1.5 s (`flagSteadyLens` off = the old path);
// - the work banner is the tool router's work slot (`setWork` / `endWork`, `flagWorkSlot`), replaced
//   by its result card in one send (`presentAppCard(…replacingWork:expectSpeech:)`);
// - text is fitted with the width table (Lens/LensWidth.swift), the Lens ruler calibrates it;
// - choices cards, definition pictures (through the show_card path), the REC frame of a voice memo,
//   cards until the topic changes (A15), the pinch grace (A20) and `lens_metrics` (§6).
// Patch M2 (package V, docs/audit-hw/FIX_PLAN.md M2-A/B/D/E/G):
// - V4 a picture ask shows "Finding a picture · X" at once (a lens-owned work slot fed by PictureLookup.progress)
//   and "No picture found" for 3 s on a miss;
// - V9 a card belongs to its task: a new task's start or Try again replaces a stale problem card with progress
//   (`replaceTaskCard`), a later result for the task clears its problem card (`taskResultArrived`);
// - V10 the rail is fixed for a card's life (mic truth and Stop only), the panel is skipped for a single running
//   task, Thinking is sent only after 1.2 s (governor), and a card's v2 optional groups are frozen once sent;
// - V12 the new-topic clear asks C's `CardRetention.shouldClear` (I-C1): an unheard or young card is demoted to a
//   v2 "Kept" row instead of being wiped, and `reshowLastKept()` (I-V3) brings it back;
// - V13 "turn the lens on" with the display lost or unavailable asks for K's deliberate Reconnect (I-K1) through
//   `onDeliberateReconnect`;
// - V11 the resting v2 frame is never empty; V14 `lens_text_cut` for v2 frames and the v2 `card_sent` fields
//   (`LV2Frame.logFields`).
// Patch M4 (package L, docs/visuals-m4/SPEC.md; BUILD_PLAN P1):
// - every card carries its origin (`ValidatedCard.origin`, or the app card's own): Recent, the resting Last answer,
//   Last card and the Kept row keep only tool, provider and picture content (`LensMemoryGate`); Kept shows the hero value;
// - staleness: a card older than 60 s gives way to the dashboard with one send; a re-created lens session shows the card
//   only while it is fresh (`LensStalenessClock`);
// - picture views freeze the rail (LensFrameDeriver), every image send is counted per view and logged as
//   `picture_view {level, index, of, px, bytes, ms, image_sends}`;
// - the local lens text log (Probe/LensTextLog.swift, Developer toggle, Diagnostics export);
// - Developer › Lens ruler › Picture sizes (16 / 32 / 64 KB full-screen bitmaps, 5 sends each).
// s1023 L2 (HANDOFF open bug 2; docs/s1023/lens-design.md §3 and its Critique CR-4, CR-5, CR-8, CR-11): a display start
// the lens makes on its own (a recovery's attach, `restored`, a retry, a model card after a dismiss, the idle frame)
// waits for `displayStartGate` while Aster is in the background on an unlocked phone: logged `lens_display_start_held`,
// the lens stays lost quietly (no spoken line, no retry), a card answers `lens_off`, and `foregroundGateOpened` starts
// it. The wearer's own asks start at once: a Talk (`noteWearerTalk`), show / turn the lens on, the first Talk of a
// conversation, and the attach of a session the wearer's act created (`attachWearerAsked`).
// s1025 r3 (T6; 25 Oct 11:54:36.8-11:54:51.2: both sends of a card timed out after the lens came back and the phone dropped
// it at the first, 3.5 s before sends recovered): a card whose send times out while the display is started
// (LensSendHealth's slow verdict, not a loss) stays installed for `LensTiming.slowCardGrace` from its install, so the
// latest-wins resend can bring it up. The tool answer stays "not sent"; a later ack inside the grace names it in "Lens
// shows" (`card_late_ok`, and `cardChanged` "late_ok" so the conversation sends its context then). It goes as a failed
// send goes (PM 8; `card_slow_dropped`) when the grace passes, another card goes in, a clear (new topic, Looking, Done,
// Hide, ...) or a demotion would take it, the lens is lost, or a send of it fails another way. To pin the glasses-side
// cause next time, `lens_slow` logs since_available_s, mic_open, voice, waiting and kind at a timeout, and slow_s at the
// recovery.
// Nothing here is hardware-verified: dim, wake, focus, Back and display start/stop
// behaviour are [HW H1/H3/H4/H11/H12] until measured on the founder's glasses.

import Combine
import CryptoKit
import Foundation

/// What the phone mirror shows (§11.3 "On your lens · sent 14:02").
struct LensMirror: Equatable, Sendable {
    let frame: LensFrame
    let sentAt: Date
    let ok: Bool
}

enum LensControllerEvent: Sendable, Equatable {
    /// A non-lens-local action (Talk, Pause, Stop, Cancel, Save, Not now, Undo, Forget,
    /// Try again, Retry mic, confirmSeen) for the conversation / setup to perform.
    case action(LensAction, frameId: String, source: ActionSource)
    case availabilityChanged(LensAvailability)
    /// A card left the lens (TTL, Done, Hide, new topic); its id stays resolvable for "save that".
    case cardCleared(frameId: String, reason: String)
    /// The card on the lens moved (Next, More, Got it, back, skip, list done), or a card whose send had timed out reached
    /// the lens late (s1025 r3 T6, "late_ok"): the model's "Lens shows" context must be refreshed now.
    case cardChanged(frameId: String, reason: String)
    /// First lens loss this wear: the conversation speaks "Lens is off for now; I'll keep talking." once.
    case firstLossThisWear
}

@MainActor
final class LensController: ObservableObject {
    @Published private(set) var mirror: LensMirror?
    @Published private(set) var availability: LensAvailability = .idle
    /// Why the lens is lost (FIX_PLAN §4.1), set next to `.lost`, cleared on available / idle.
    /// Set by GlassesSession through AppModel (`setLossCause`) for session / DWA causes, and here
    /// for the lens's own causes (thermal, call screen, a display start that failed). Read by U
    /// through `AppModel.lensLossCause` / `NowInput.lensCause`.
    @Published var lossCause: LensLossCause?
    /// A card cleared < 2 min ago can be brought back (`[Last card]`, "show that again").
    @Published private(set) var lastCardAvailable = false

    let events: AsyncStream<LensControllerEvent>
    private let eventContinuation: AsyncStream<LensControllerEvent>.Continuation

    var settings = ExperienceSettings() {
        didSet { settingsChanged(from: oldValue) }
    }
    /// Device-facts ledger: H4 showed send() resets the dim timer (keep-alive allowed) [HW H4].
    var keepAliveProven = false {
        didSet { updateKeepAlive() }
    }
    /// Latest glasses battery percentage (keep-alive off <= 15 %) [HW H13].
    var glassesBattery: Int? {
        didSet { updateKeepAlive() }
    }
    /// After an unrequested display stop with the device session still attached, wait this
    /// long before calling it LENS DISMISSED (a disconnect reports itself as a detach) [HW H11].
    var dismissGraceSeconds: Double = 1.0
    /// FIX_PLAN §2.4: false while the glasses' display app is unreachable or wedged (AppModel:
    /// `glasses.lifecycle.displayStartAllowed`). No `display.start()` is issued then.
    var displayStartAllowed: @MainActor () -> Bool = { true }
    /// Two starts in a row got no `.started` (FIX_PLAN §2.3): AppModel forwards it to
    /// `GlassesSession.displayUnresponsive()`.
    var onDisplayUnresponsive: (@MainActor () -> Void)?
    /// Patch M2 V13 (I-K1): "turn the lens on" while the display is lost or unavailable. AppModel wires it to
    /// `GlassesSession.deliberateReconnect(source:)`, which returns whether a create was scheduled.
    var onDeliberateReconnect: (@MainActor (ActionSource) -> Bool)?
    /// Patch M2 review: an automatic (non-deliberate) create request for a voice "show it" on a lost lens.
    var onAutomaticReask: (@MainActor () -> Void)?
    /// s1023 L2: the foreground gate's reading of the phone (AppModel). The display starts the lens makes on its own
    /// (a recovery's attach, `restored`, a retry, a model card after a dismiss, the idle frame) wait while Aster is in
    /// the background on an unlocked phone. Default: open (tests, previews).
    var displayStartGate: @MainActor () -> LensGateReading = { .open }
    /// s1023 CR-8: the current device session was created by the wearer's act (GlassesSession
    /// `sessionCreateWearerAsked`): its display start on attach is the wearer's, however long the create took.
    var attachWearerAsked: @MainActor () -> Bool = { false }
    /// s1023 CR-5: the wearer asked for the lens; AppModel lets a create GlassesSession holds go
    /// (`GlassesSession.foregroundGateOpened(by: .wearer)`).
    var onWearerAskedForLens: (@MainActor () -> Void)?
    /// s1023 L2c: when HFP last changed (monotonic seconds; AppModel: the lifecycle policy), for the idle frame's settle.
    var lastHFPChangeAt: @MainActor () -> Double? = { nil }
    /// The idle frame's state (LensController+IdleStart.swift), owned by this controller so that it ends with it. Kept in a
    /// static table keyed by ObjectIdentifier, it outlived its controller, and a later controller at the same address
    /// inherited its spent start budget, its dismiss and its pending show (test runs; the app has one LensController).
    let idleStartState = LensIdleStartState()
    /// s1023 L2c: the clock the idle frame's settle is read on (monotonic seconds, as `display.lastStopAt` and
    /// `lastHFPChangeAt`) and its wait. The app keeps these; hosted tests move both by hand, so a busy Mac can neither
    /// stretch nor end the 3 s settle.
    var settleNow: @MainActor () -> Double = { Double(ProbeClock.monoNs()) / 1_000_000_000 }
    var settleWait: @MainActor (Double) async -> Void = { seconds in
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    let display: LensDisplay
    private let log: ProbeLog
    private var snapshot = LensStateSnapshot()
    private var sources: [SearchSourceRef] = []
    private var sourcesCheckedAt: Date?
    private var memory: [MemoryItem] = []
    private var pump: Task<Void, Never>?

    // Card slot bookkeeping (the slot itself lives in `snapshot.card`).
    private var pages: [LensContent] = []
    private var cardSignature: String?
    private var cardSentWall: Date?
    /// s1025 r2 (item 3): the card slot whose send the glasses acknowledged (card_send_ok); "Lens shows" names only it.
    private var ackedCardId: String?
    /// s1025 r3 (T6): when the installed card went in (monotonic seconds); a kept card's grace counts from it.
    private var cardInstalledAt: Double?
    /// s1025 r3 (T6): the installed card whose send timed out on a started display, kept until its grace ends or a later
    /// send of it is acknowledged (then it is an ordinary card). Only ever the installed card: `dropSlot` ends it.
    private struct SlowCard {
        let id: String
        let installedAt: Double
        let deadline: Double
    }
    private var slowCard: SlowCard?
    private var slowCardTimer: Task<Void, Never>?
    private var cardSpeechEndedAt: Double?
    private var cardLastInputAt: Double = 0
    /// F2-6: the current unpinned card's own clear deadline (nil: no card, pinned, or cleared by state).
    private var cardDeadlineAt: Double?
    /// The wearer started speaking after the card went up: the next answer's audio is a new topic (§9.1).
    private var heardSinceCard = false
    private var checklistDone = 0
    // Wave 2 cloud bridge (P8a): the machine's decision cards (`presentDecisionCard`).
    /// One pinch guard for every decision card (crits B3, B14): fed every transmit, asked in `handleTap`. Wave 2 capture C6:
    /// capture's Add and picks (`e_` frames, 0.8 s) beside the machine's rule (`h_` frames, 1.0 s).
    private var decisionGuard = DecisionPinchGuard(rules: [HandsLensCopy.decisionPinchRule, CaptureCard.pinchRule])
    /// Decision cards whose guarded button was already forwarded: a second pinch would be a second decision (dropped).
    private var decidedFrames: [String] = []
    /// The decision card last put up, with its board number for the model's "Lens shows" line (crit B7).
    private var decisionCard: (id: String, task: Int?)?
    /// Crit B7: what the model's "Lens shows" line says of a machine result or failure card (by frame id) instead of
    /// its words ("a result from your machine (task 3)"). A re-show keeps the frame id ("show that again", Kept, Last
    /// card), so it stays named; only the frames a re-show can bring back are kept.
    private var namedCards: [String: String] = [:]

    private struct SavedCard {
        var slot: LensCardSlot
        var pages: [LensContent]
        var signature: String?
        var checklistDone: Int
    }
    private var lastCard: SavedCard?

    // Patch M2 V12 (I-C1, I-V3): card retention. The installed card's reply was never heard (its expected speech
    // ended with `cancel`), how long it has been up while nobody spoke, and the card demoted to the Kept row.
    private var seen = CardSeenClock()
    private var kept: SavedCard?
    private var keptAt: Date?
    private var keptTimer: Task<Void, Never>?
    /// Patch M2 review: the Kept ROW's deadline (monotonic; `cardUntilTopicChange` after the demotion) and the
    /// repaint that takes the row off at that time (before, nothing repainted a quiet resting screen).
    private var keptRowUntil: Double?
    private var keptRowTimer: Task<Void, Never>?
    /// Patch M2 V9: the task a card belongs to (the work slot it replaced, or the task a problem card reported).
    private var cardTaskId: String?
    /// Patch M2 V10: a content card's v2 optional groups, frozen once composed (per card id and mode).
    private var frozenV2: (cardId: String, mode: LV2Mode, tags: Set<String>)?
    /// Patch M2 V4: the lens-owned picture work slot id and its safety timer.
    private var pictureWorkId: String?
    /// Patch M2 review: the tool router's own work slot (its last report; nil when it has none). The lens-owned
    /// "Finding a picture" row and the router's banner share `snapshot.work`: a router report never ends or
    /// replaces the picture row, and the router's slot comes back when the picture row ends.
    private var routerWork: LensWorkSlot?
    private var pictureWorkTimer: Task<Void, Never>?

    private var lastSubmitted: LensFrame?
    /// Content fields the send-time height fit dropped, per frame id (§2.4: reported in `trimmed`).
    private var sendDrops: [String: [String]] = [:]
    private var loggedOverflow: Set<String> = []
    private var railCache = RailWidthCache()
    private var chipTopic: String?
    /// Build B seam (BUILD_B_PLAN §3.2): readable by the idle-start extension (owner G); written only here.
    private(set) var conversationActive = false {
        didSet { if oldValue != conversationActive { updateV2Sources() } }
    }
    /// Lens v2: AppModel starts / stops the context sources the lens needs now (motion for Auto layout,
    /// the calendar for the strip and the idle screen). Called on conversation start / end and settings.
    var onV2SourcesWanted: (@MainActor (_ motion: Bool, _ calendar: Bool) -> Void)? {
        didSet { updateV2Sources() }
    }
    /// Patch M5 Step 6: AppModel starts / stops `UpcomingSource` (timetable + calendar). Wanted whenever the v2 lens is
    /// up for a conversation, even with Calendar off (the timetable still flows; calendar events are filtered out).
    var onUpcomingWanted: (@MainActor (Bool) -> Void)? {
        didSet { updateV2Sources() }
    }
    /// Patch M5 (SPEC §5.3): today's day summary for the first dashboard of the day (`UpcomingSource.daySummary`).
    var daySummaryProvider: (@MainActor (Date) -> LensDaySummary?)?
    /// W2 leave-now L14 (Glasses/Logic/RestingVariants.swift): the resting frame's variants. Each owner offers its card
    /// through a provider, a pure read that the idle-start guards call (LensController+IdleStart: `restingFrame()`);
    /// the job, meeting and morning providers join it there. Each owner appends its own hooks, never reassigns them.
    var restingLeave: (@MainActor () -> RestingLeave?)?
    /// Every resting-frame send (a variant or the plain frame) and whether it went; each owner checks its own id's kind.
    var onRestingFrameSent: [@MainActor (_ frameId: String, _ ok: Bool) -> Void] = []
    /// The wearer's dismiss (two-finger Back, confirmed after the dismiss grace) of the resting frame that was up.
    var onRestingFrameDismissed: [@MainActor (_ frameId: String) -> Void] = []
    /// Once-a-day gate for the day summary, persisted per install; marked only after a send that carried it.
    private var daySummaryGate: LensDaySummaryGate = {
        guard let data = UserDefaults.standard.data(forKey: LensController.daySummaryGateKey),
              let gate = try? JSONDecoder().decode(LensDaySummaryGate.self, from: data) else { return LensDaySummaryGate() }
        return gate
    }()
    static let daySummaryGateKey = "aster.lens.daySummaryGate.v1"
    private var selfTestActive = false
    private var lossAnnounced = false
    private var displayBackoff = RetryBackoff()
    /// Patch A1: send timeouts on a started display are "slow", not "lost" (LensSendHealth).
    private var sendHealth = LensSendHealth()
    /// s1025 r3 (T6 logging): when the lens last became available (monotonic seconds; `lens_slow.since_available_s`).
    private var availableSince: Double?
    /// Patch A1: a loss declared for a slow-but-started display is silent (no once-per-wear line).
    private var suppressLossLine = false
    private var lastDisplayRestartAt: Double?
    /// s1023 L2: the display start the gate holds (its reason), until the gate opens or the wearer asks.
    private var startHold = LensStartHold()
    /// s1023: the wearer's own Talk arrived (AppModel, `noteWearerTalk`): the next mic-closed -> open edge is theirs.
    /// Cleared when used, when the mic closes and at the conversation's end. An automatic resume after an audio
    /// interruption reopens the mic too, and is not the wearer's ask.
    private var wearerTalkPending = false

    // Build A: the repaint governor (STABILITY_SPEC §1) and its one timer.
    private var governor = LensRepaintGovernor()
    private var repaintTimer: Task<Void, Never>?
    /// The change the armed timer will send (for `lens_send_skipped cosmetic_short / coalesced`).
    private var pendingChange: LensChange?
    /// A speaking-hold release asked by the lens itself (Stop on an `expectSpeech` card).
    private var localRelease = false
    // Work slot (STABILITY_SPEC §3), metrics (§6), pinch grace (A20), memo REC (Build A).
    private var workTimer: Task<Void, Never>?
    /// STABILITY_SPEC §3.2: a no-card result's banner that ends when the answer's audio starts.
    private var deferredWorkEnd: DeferredWorkEnd?
    private var deferredWorkTimer: Task<Void, Never>?
    private var expectSpeechTimer: Task<Void, Never>?
    private var memoTimer: Task<Void, Never>?
    private var metricsTask: Task<Void, Never>?
    private var metrics = LensMetricsAccumulator()
    private var loggedCuts: Set<String> = []
    /// The frame shown before the current one and when the current one landed (pinch grace, A20).
    private var previousShown: LensFrame?
    private var shownChangedAt: Double?
    /// The last frame the governor decided on (skip logs only on a real change).
    private var lastDerived: LensFrame?
    private var memoTimerSince: Double?

    // Lens v2 (design/lens-v2/LENS_V2_SPEC.md; AGENTS.md "Lens v2 balance"). Context the v2 screens add
    // around the v1 frame; composed in `prepare` (Lens/LensV2Composer.swift).
    /// The density mode the lens uses now (Moving / Still), for the phone and the Developer screen.
    @Published private(set) var lensMode: LV2Mode = LensMotionClassifier.initialMode
    private var motion = LensMotionClassifier()
    /// Patch M1: at most one mode-switch re-send per content card.
    private var modeRepaintGate = LensModeRepaintGate()
    /// Patch M1: whether the motion source is currently wanted (to reset the classifier when it stops).
    private var motionWanted = false
    private var motionTimer: Task<Void, Never>?
    private var v2Events: [LV2Event] = []
    /// Patch M4: Recent / Last answer, fed only through `LensMemoryGate` (no speech, no points).
    private var recentBook = LV2RecentBook()
    /// Patch M4 (SPEC §3.1 rule 3): the card's staleness clock and its one expiry timer.
    private var staleness = LensStalenessClock()
    private var stalenessTimer: Task<Void, Never>?
    /// Patch M4 review fix: the one refresh when the resting "Last answer" hero turns stale, and its deadline.
    private var lastAnswerTimer: Task<Void, Never>?
    private var lastAnswerStaleAt: Date?
    /// Patch M4 review fix: the transport time of the newest `sendNow` (submit to completion).
    private var lastSendSeconds: Double?
    /// Patch M4 review fix: the lift last handed to PictureLookup (nil = not yet).
    private var pictureLift: Double?
    /// Patch M4 review fix: a transient note on the card frame (the refused command's "When you stop"), its card and
    /// end time; at most once per card, because on a picture each send carries the bitmap.
    private var flashedNote: (note: LensNote, cardId: String, until: Double)?
    private var flashedCardIds: Set<String> = []
    private var flashTimer: Task<Void, Never>?
    /// Patch M4 (SPEC §4.2): image sends per picture view, and when each frame was handed to the display.
    private var pictureSends = PictureSendCounter()
    private var submittedAt: [String: Double] = [:]
    /// Patch M4 (SPEC §7): the local lens text log (created on first use while `lensTextLog` is on).
    private var textLog: LensTextLog?
    /// Where the log is kept, and the memory master key its own key is derived from: Application Support/LensTextLog and
    /// the Keychain in the app. Hosted tests use a temporary folder and a test key store.
    var textLogDirectory: URL? = LensTextLog.defaultDirectory
    var textLogMasterKey: () throws -> Data = { try KeychainMemoryKeyStore().loadOrCreateMasterKey() }
    /// Where Diagnostics › Export writes the log's plain copy (the temporary folder; hosted tests use their own).
    var textLogExportDirectory: URL = FileManager.default.temporaryDirectory
    /// The Keychain was not readable (before first unlock): try again after this time (monotonic), never write in the clear.
    private var textLogRetryAt: Double?
    /// The last entry's frame and a hash of its strings, so an identical re-send is not logged twice. Never the words: the
    /// controller keeps no copy of what it logged (wipe fixes, item 1).
    private var lastTextLogged: (frameId: String, digest: Int)?
    /// Wipe fixes (the skeptic's should-fix): the frames that were on the lens or on their way to it when Forget everything
    /// ran (each frame's id and a hash of its strings, never the words), and until when (monotonic) a transmit of one of
    /// them is kept out of the new log: a send still in flight at the wipe lands after it.
    private var textLogFence: (marks: Set<TextLogMark>, until: Double)?
    private struct TextLogMark: Hashable {
        let frameId: String
        let digest: Int
    }
    static let textLogFenceSeconds: Double = 30
    private var phaseLog: [LV2PhaseEntry] = []
    private var phaseTaskId: String?
    private var loggedV2Overflow: Set<String> = []
    /// Wall-clock epoch seconds = monotonic seconds + this. Kept while it agrees with `Date()` (no minute
    /// flicker) and re-anchored after a sleep, when the monotonic clock fell behind (`LensWallClock`).
    private var wallOffset: Double?
    private let uses24HourClock = !(DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current) ?? "").contains("a")

    private var cardTimer: Task<Void, Never>?
    private var chipTimer: Task<Void, Never>?
    private var lastCardTimer: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?
    /// Display start/stop/clear steps run strictly in order (hide then show must not interleave).
    private var lifecycle: Task<Void, Never>?

    init(display: LensDisplay, log: ProbeLog = .shared) {
        self.display = display
        self.log = log
        var captured: AsyncStream<LensControllerEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .unbounded) { captured = $0 }
        eventContinuation = captured
        display.startOnAttach = settings.holdDisplayForWear
        let taps = display.frameTaps
        pump = Task { [weak self] in
            for await tap in taps {
                guard let self else { return }
                self.handleTap(tap)
            }
        }
        display.onEvent = { [weak self] event in self?.handleDisplayEvent(event) }
        display.onTransmit = { [weak self] record in self?.handleTransmit(record) }
        display.onSkipped = { [weak self] why in self?.metrics.noteSkip(why) }
        applyWidthTable()
        // Patch M2 V4: picture asks show their progress on the lens.
        PictureLookup.shared.progress = { [weak self] event in
            Task { @MainActor [weak self] in self?.pictureProgress(event) }
        }
    }

    #if DEBUG
    // Patch M4 crash hunt: test seams (Debug only) so the simulator suite runs the card install paths with Swift's
    // exclusivity checks on, without a DAT display. Never compiled into a Release build.
    /// Marks the lens available as a started display would.
    func debugForceAvailableForTests() { setAvailability(.available) }
    /// s1025 r2: marks the lens lost as a dropped display would (the lens-down tool removal reads it).
    func debugForceLostForTests() { setAvailability(.lost(.lensOff)) }
    /// s1025 r3: marks the lens starting as `display.start()` issued and not yet started would.
    func debugForceStartingForTests() { setAvailability(.starting) }
    /// The installed card's id / frozen rail word (nil = no card).
    var debugCardIdForTests: String? { snapshot.card?.card.id }
    var debugFrozenWordForTests: StateWord? { snapshot.card?.frozenWord }
    /// s1025 r3 (T6): a shorter grace for a card kept after a slow send (nil = `LensTiming.slowCardGrace`).
    var debugSlowCardGraceForTests: Double?
    /// Wave 2 cloud bridge (P8a): the controller's clock, the card's fixed deadline and origin, the Recent texts, whether
    /// keep-alive runs, and a lens pinch as the glasses would report it. (W2 leave-now L9 reads the origin too: the asked
    /// leave card is the phone's, `.provider`.)
    var debugNowForTests: Double { now() }
    var debugCardDeadlineForTests: Double? { snapshot.card?.fixedDeadline }
    var debugCardOriginForTests: LensOrigin? { snapshot.card?.origin }
    var debugRecentTextsForTests: [String] { recentBook.entries.map(\.text) }
    var debugKeepAliveRunningForTests: Bool { keepAliveTask != nil }
    func debugTapForTests(_ tap: LensActionTap) { handleTap(tap) }
    /// W2 leave-now L12 follow-up: the installed card's visual kind (presentProactiveCard's `visual`).
    var debugCardVisualForTests: VisualKind? { snapshot.card?.visual }
    /// Wipe fixes: the card held as the Kept row (nil = none).
    var debugKeptCardIdForTests: String? { kept?.slot.card.id }
    #endif

    // MARK: Conversation -> lens

    /// Pushed by the conversation on every voice-state change (§4.1).
    func voiceChanged(_ incoming: VoiceLensSnapshot) {
        var v = incoming
        if !settings.captionAster { v.caption = nil }
        let old = snapshot.voice
        let t = now()

        // RESUMED chip (§5.9): 3 s from when the topic first appears.
        if let topic = v.resumedTopic, !topic.isEmpty {
            if topic != chipTopic {
                chipTopic = topic
                snapshot.chipUntil = t + LensTiming.resumedChip
                scheduleChipExpiry()
            }
        } else {
            chipTopic = nil
            snapshot.chipUntil = nil
            chipTimer?.cancel()
            chipTimer = nil
        }

        // A new ADDRESSED wearer turn since the card went up: the next answer's audio is a new topic
        // (§9.1; STABILITY_SPEC §3.3: side talk no longer clears the next answer's card). Counted from
        // the addressed speech start (`addressedTurns`, C), and from Hearing (only shown when addressed).
        if v.addressedTurns != snapshot.voice.addressedTurns, snapshot.card != nil { heardSinceCard = true }
        if !settings.flagWorkSlot, v.wearerTurns != snapshot.voice.wearerTurns, snapshot.card != nil { heardSinceCard = true }
        updateCardQuiet(voice: v.voice, speakingWithMicClosed: v.speakingWithMicClosed, now: t)
        snapshot.voice = v
        if !settings.flagWorkSlot {
            // Old path (flag off): Hide on the voice-state working card lasts while WORKING lasts.
            if case .working = v.voice {} else { snapshot.workingCardHidden = false }
        }
        // A no-card result's banner ends as its answer's audio starts (STABILITY_SPEC §3.2): the frame
        // derived below is Speaking · Stop, with no state frame in between.
        if v.voice == .speaking || v.speakingWithMicClosed {
            settleDeferredWorkEnd(speaking: true, expectationEnded: false, refreshAfter: false)
        }
        // The expected reply's audio started: the card's Stop rail is now the real speaking rail.
        if v.voice == .speaking || v.speakingWithMicClosed, snapshot.card?.expectSpeechUntil != nil {
            snapshot.card?.expectSpeechUntil = nil
            expectSpeechTimer?.cancel()
            expectSpeechTimer = nil
        }
        updateMemoTimer()
        updateMotion(signal: nil)
        if !conversationActive, isSessionVoice(v.voice) {
            // Defensive: a voice session without conversationWillBegin() still gets a display.
            conversationActive = true
            lifecycleStep { c in await c.bringUpDisplay(reason: "voice", wearerAsked: true) }
        }
        cardBookkeeping(old: old.voice, new: v.voice, speechEndedAt: v.speechEndedAt, now: t)

        // A Talk from a mic-closed state restores a hidden lens and restarts a dismissed one (§4.1).
        if conversationActive, !old.voice.micOpen, v.voice.micOpen {
            talkFromMicClosed()
        } else if old.voice.micOpen, !v.voice.micOpen {
            wearerTalkPending = false   // s1023: a Talk that never reopened the mic does not carry over
        }
        rescheduleCardTimer()
        updateKeepAlive()
        refresh(reason: "voice")
    }

    /// Sends a validated model card (§8.3 step 10 applied here) and returns the §8.5 result.
    func present(_ outcome: CardValidationOutcome) async -> LensToolResult {
        switch outcome {
        case .notSent(let reason):
            log.log("lens_card_refused", data: ["reason": .string(reason.rawValue)])
            return .notSent(reason)
        case .valid(let card):
            if case .choices = card.content, !settings.flagChoiceButtons {
                // A21 switched off: the model says the options instead.
                log.log("lens_card_refused", data: ["reason": "choices_off"])
                return .notSent(.invalid)
            }
            if let reason = await readyForCard() { return .notSent(reason) }
            let id = Self.newId("c_")
            let pages = card.pages.isEmpty ? [card.content] : card.pages
            let pinned = card.content.isPinnedKind || pages.count > 1
            install(id: id, content: card.content, pages: pages, restingRail: nil, pinned: pinned,
                    signature: card.signature, origin: card.origin, visual: card.visual)
            lastSendSeconds = nil
            guard await sendInstalled(id: id) else { return .notSent(notSentReason() ?? .lensOff) }
            // Drops made at send time (a note row, a stacked rail) are reported too (§2.4, §3.4 step 6).
            var trimmed = card.trimmed
            for path in sendDrops[id] ?? [] where !trimmed.contains(path) { trimmed.append(path) }
            var sent = LensToolResult(sent: true, cardId: id, trimmed: trimmed, correctedHero: card.correctedHero, reason: nil)
            sent.sendSeconds = lastSendSeconds
            return sent
        }
    }

    /// App-owned cards (memory offer/saved/recalled/forgotten, working, problem, sources) (§5.0).
    /// `rail` is the card's resting rail (its primary is the safe action, §3.3); nil uses the
    /// catalogue's resting rail. While Aster speaks the rail shows Stop (T4).
    /// Patch M4: `origin` says where the content came from (`.provider` for the phone's weather / clock cards,
    /// `.speech` for a spoken card behind `flagSpokenCards`); nil = inferred from the content (`defaultOrigin`).
    /// Wave 2 cloud bridge (crit B7): `named`, for a machine result or failure card, is what the model's "Lens shows"
    /// line says of it instead of its words.
    @discardableResult
    func presentAppCard(_ content: LensContent, rail: LensRail?, origin: LensOrigin? = nil,
                        visual: VisualKind? = nil, named: String? = nil) async -> LensToolResult {
        if let reason = await readyForCard() { return .notSent(reason) }
        let id = Self.newId(Self.idPrefix(for: content))
        install(id: id, content: content, pages: [content], restingRail: rail, pinned: content.isPinnedKind, signature: nil,
                origin: origin ?? Self.defaultOrigin(content), visual: visual, named: named)
        guard await sendInstalled(id: id) else { return .notSent(notSentReason() ?? .lensOff) }
        return LensToolResult(sent: true, cardId: id, reason: nil)
    }

    /// W2 leave-now L12 (docs/wave2/leave-now-design.md §6.9, critique A2, A3): a card nobody asked for (the leave card in a
    /// conversation; the briefs' and the machine's later, with the superset signature of schedule.json's shared infra #3).
    /// Unlike presentAppCard it never calls readyForCard, so it never restarts a lens the wearer dismissed
    /// (restartAfterDismiss) and never waits on a starting one: anything but `.available` is not sent, "Show cards: Off"
    /// included. Everything is checked in this main-actor turn, right before the install: the lens, the conversation's
    /// voice state (`LensProactive.takesCards`), what the card would cover (`lensBusyReason`), and last the caller's own
    /// `stillWanted` (false: nothing goes up, `.notWanted`). `visual` goes with the card, as presentAppCard's does.
    /// Leave-now passes neither: its conversation checks its own state in the same turn (presentLeaveCard).
    func presentProactiveCard(_ content: LensContent, rail: LensRail?, origin: LensOrigin? = nil, visual: VisualKind? = nil,
                              stillWanted: (() -> Bool)? = nil) async -> LensProactiveOutcome {
        guard availability == .available else { return .notAvailable(availability) }
        guard conversationActive, LensProactive.takesCards(snapshot.voice.voice) else { return .noConversation }
        if let busy = lensBusyReason { return .busy(busy) }
        if let stillWanted, !stillWanted() { return .notWanted }
        let id = Self.newId(Self.idPrefix(for: content))
        install(id: id, content: content, pages: [content], restingRail: rail, pinned: content.isPinnedKind, signature: nil,
                origin: origin ?? Self.defaultOrigin(content), visual: visual)
        guard await sendInstalled(id: id) else { return .failed }
        return .sent(cardId: id)
    }

    /// W2 leave-now L12 (critique A3): what a card nobody asked for must not cover now (`LensProactive.busyReason`): steps,
    /// a checklist, a paged list, a picture or picture view, choices, a save or update offer, the work banner, a look, a
    /// setup or pairing frame, and (the S1026 merge: one owner of the lens at a time) the machine's decision card or a
    /// capture card that asks (`decisionCardUp`). nil when the lens is free.
    var lensBusyReason: String? {
        let looking: Bool = { if case .looking = snapshot.voice.voice { return true }; return false }()
        return LensProactive.busyReason(card: snapshot.card?.card.content, pages: snapshot.card?.total ?? 0,
                                        workRunning: snapshot.work != nil, looking: looking, selfTest: selfTestActive,
                                        shown: mirror?.frame.content, machineDecision: decisionCardUp)
    }

    /// W2 leave-now L12 (the hold table's fresh card): seconds since the card on the lens went up; nil when none is up.
    var freshCardAge: Double? { snapshot.card.map { max(0, now() - $0.sentAt) } }

    /// W2 leave-now L12 (critique A1's engaged rule): the keep-awake repaint is running.
    var keepAwakeRunning: Bool { keepAliveTask != nil }

    /// STABILITY_SPEC §3.3 atomic install. When `replacingWork` names the running work slot, the slot
    /// ends and the card is installed in the same main-actor turn, so one `prepare` derives the card:
    /// no state frame in between (the banner is replaced by its result in one send). `expectSpeech`
    /// (the app is about to `requestResponse` for this result): the card goes up with `Speaking · Stop`
    /// (T4 primary from the start) and falls back to its resting rail if no audio arrives within 3 s.
    /// `named`: as in the other `presentAppCard` (crit B7).
    @discardableResult
    func presentAppCard(_ content: LensContent, rail: LensRail?, replacingWork: String?,
                        expectSpeech: Bool, origin: LensOrigin? = nil, visual: VisualKind? = nil,
                        named: String? = nil) async -> LensToolResult {
        if let reason = await readyForCard() {
            // No card can go up: the banner still must not outlive its task (T7).
            if let taskId = replacingWork { endWork(taskId, reason: "no_card") }
            return .notSent(reason)
        }
        var endedTask: String?
        if let taskId = replacingWork, snapshot.work?.taskId == taskId {
            endedTask = taskId
            let isFailure: Bool = { if case .problem = content { return true }; return false }()
            closeWork(reason: isFailure ? "failure_card" : "card")
            if !isFailure { noteCardDelivered(taskId) }
        }
        let id = Self.newId(Self.idPrefix(for: content))
        install(id: id, content: content, pages: [content], restingRail: rail, pinned: content.isPinnedKind, signature: nil,
                origin: origin ?? Self.defaultOrigin(content), visual: visual, named: named)
        cardTaskId = replacingWork
        if expectSpeech, snapshot.voice.voice != .speaking, !snapshot.voice.speakingWithMicClosed {
            let until = now() + LensTiming.expectSpeechTimeout
            snapshot.card?.expectSpeechUntil = until
            scheduleExpectSpeechTimeout(id: id, at: until)
        }
        guard await sendInstalled(id: id) else {
            if endedTask != nil { refresh(reason: "work_card_not_sent") }
            return .notSent(notSentReason() ?? .lensOff)
        }
        return LensToolResult(sent: true, cardId: id, reason: nil)
    }

    // MARK: Wave 2 cloud bridge: decision cards (P8a; design §5.5; crits B1, B2, B3, B7, B14)

    /// A machine decision card: its question, an OK before a send, or the undo window. Unlike `presentAppCard`:
    /// - B1: it goes up only while the lens is up (`.available`) in a live conversation; otherwise it answers `not_sent`
    ///   and changes nothing. It never restarts a display the wearer dismissed and never starts one at all; the
    ///   coordinator shows it again when the lens is back.
    /// - B2: pinned, so its own rail stays under Mic off, and staleness, a turn on another topic and a new task's banner
    ///   leave it up. It ends at `until` (the question's expiry) or 120 s after it went up (`keepAlivePinnedMax`),
    ///   whichever comes first. Origin `.machine`: never Recent, Last card, Kept or "show that again" once it left, no
    ///   History card (it is not a router card), and no keep-alive repaint (crit B3).
    /// - B7: `lensShowsSummary` names it ("a question from your machine (task N)"), never its words.
    /// - Crits B3, B14: its buttons count only 1.0 s after each transmit, and once (`decisionGuard`, `handleTap`).
    /// Its frame id starts with `HandsLensCopy.decisionFramePrefix`. Another card may still replace it (the coordinator
    /// keeps the item and the phone has it).
    @discardableResult
    func presentDecisionCard(_ content: LensContent, rail: LensRail, until expiresAt: Date?, task: Int?) async -> LensToolResult {
        let t = now()
        let deadline = min(expiresAt.map { t + $0.timeIntervalSinceNow } ?? .infinity, t + LensTiming.keepAlivePinnedMax)
        var refused: LensNotSentReason?
        switch snapshot.voice.voice {
        case .off, .ended, .reconnecting, .offline, .paused(.micLost): refused = .lensOff
        default: break
        }
        if !conversationActive || availability != .available {
            // Never the "restarting" reason: nothing restarts for a machine card.
            refused = availability == .dismissed ? .lensOff : (notSentReason() ?? .lensOff)
        }
        if deadline <= t { refused = .invalid }   // the question expired already
        if let refused {
            log.log("lens_decision_not_sent", data: ["reason": .string(refused.rawValue),
                                                     "availability": .string(Self.name(availability))])
            return .notSent(refused)
        }
        let id = Self.newId(HandsLensCopy.decisionFramePrefix)
        install(id: id, content: content, pages: [content], restingRail: rail, pinned: true, signature: nil,
                fixedDeadline: deadline, origin: .machine)
        decisionCard = (id, task)
        guard await sendInstalled(id: id) else { return .notSent(notSentReason() ?? .lensOff) }
        return LensToolResult(sent: true, cardId: id, reason: nil)
    }

    /// STABILITY_SPEC §3.1 work slot (the tool router, owner Q, reports it). The banner shows 0.7 s
    /// after the tool start, waits for the speaking hold, and stays until its result replaces it.
    /// Hide is sticky for the task (kept across repeated reports of the same task).
    func setWork(_ slot: LensWorkSlot?) {
        routerWork = slot
        if let current = snapshot.work, Self.isPictureWork(current.taskId), slot.map({ !Self.isPictureWork($0.taskId) }) ?? true {
            if let slot {
                log.log("lens_work", data: ["phase": "held", "task_id": .string(slot.taskId), "behind": "picture"])
            }
            return
        }
        applyWork(slot)
    }

    static func isPictureWork(_ taskId: String) -> Bool { taskId.hasPrefix("picture:") }

    private func applyWork(_ slot: LensWorkSlot?) {
        guard var slot else {
            if let current = snapshot.work { endWork(current.taskId, reason: "cancel") }
            return
        }
        if let current = snapshot.work, current.taskId == slot.taskId {
            slot.hidden = slot.hidden || current.hidden
            slot.bannerShown = slot.bannerShown || current.bannerShown
            guard slot != current else { return }
            snapshot.work = slot
        } else {
            if let current = snapshot.work {
                log.log("lens_work", data: ["phase": "end", "task_id": .string(current.taskId), "lane": .string(current.lane.rawValue),
                                            "end_by": "replaced"])
            }
            snapshot.work = slot
            log.log("lens_work", data: ["phase": "start", "task_id": .string(slot.taskId), "lane": .string(slot.lane.rawValue)])
            // Patch M2 V9 (audit-lens-ui L4): a new task's progress replaces the card of an earlier topic: a stale
            // problem card always, any other unpinned card through the retention rule (an unseen one is kept).
            clearForNewTask(slot.taskId)
        }
        notePhase(slot)
        scheduleWorkQualify()
        refresh(reason: "work")
    }

    /// Ends the work slot for `taskId` (`reason`: card / failure_card / no_card / moved_on / cancel /
    /// ready / speaking_start). Logs `lens_work phase:end` and repaints the state frame once.
    func endWork(_ taskId: String, reason: String) {
        if routerWork?.taskId == taskId { routerWork = nil }
        guard snapshot.work?.taskId == taskId else { return }
        closeWork(reason: reason)
        refresh(reason: "work_end")
    }

    /// STABILITY_SPEC §3.2 (review fix): a result with no card, followed by its spoken answer: the banner
    /// stays through the create-to-audio gap and ends when the answer's audio starts (`speaking_start`),
    /// so it is replaced by `Speaking · Stop` in one send. Backstop `no_card`: the reply ended without
    /// audio, failed or was cancelled (`speechExpectationEnded`), or 3 s passed.
    func endWorkAtSpeakingStart(_ taskId: String) {
        // Patch M2 V9 (L4/L9: "Search failed" stayed up while Aster read out the retry's answer): a result is about
        // to be spoken, so a problem card on the lens is stale.
        taskResultArrived(taskId: taskId)
        if routerWork?.taskId == taskId { routerWork = nil }
        guard snapshot.work?.taskId == taskId else { return }
        let pending = DeferredWorkEnd(taskId: taskId, now: now())
        deferredWorkEnd = pending
        deferredWorkTimer?.cancel()
        deferredWorkTimer = schedule(at: pending.deadline + 0.01) { c in
            c.deferredWorkTimer = nil
            c.settleDeferredWorkEnd(speaking: false, expectationEnded: false, refreshAfter: true)
        }
        log.log("lens_work", data: ["phase": "end_deferred", "task_id": .string(taskId)])
    }

    /// Ends the deferred banner when its moment came; `refreshAfter` repaints (the voice path repaints itself).
    private func settleDeferredWorkEnd(speaking: Bool, expectationEnded: Bool, refreshAfter: Bool) {
        guard let pending = deferredWorkEnd else { return }
        if snapshot.work?.taskId != pending.taskId {
            clearDeferredWorkEnd()
            return
        }
        guard let outcome = pending.outcome(currentTask: snapshot.work?.taskId, speaking: speaking,
                                            expectationEnded: expectationEnded, now: now()) else { return }
        closeWork(reason: outcome.rawValue)
        if refreshAfter { refresh(reason: "work_end") }
    }

    private func clearDeferredWorkEnd() {
        deferredWorkEnd = nil
        deferredWorkTimer?.cancel()
        deferredWorkTimer = nil
    }

    private func closeWork(reason: String) {
        guard let w = snapshot.work else { return }
        if deferredWorkEnd?.taskId == w.taskId { clearDeferredWorkEnd() }
        log.log("lens_work", data: ["phase": "end", "task_id": .string(w.taskId), "lane": .string(w.lane.rawValue),
                                    "end_by": .string(reason)])
        snapshot.work = nil
        workTimer?.cancel()
        workTimer = nil
        // Patch M2 review: the picture row ended: the router's banner (still running) comes back, quietly (the
        // caller repaints; no card is cleared for it, it was up before the picture).
        if Self.isPictureWork(w.taskId), let back = routerWork, !Self.isPictureWork(back.taskId) {
            snapshot.work = back
            log.log("lens_work", data: ["phase": "start", "task_id": .string(back.taskId), "lane": .string(back.lane.rawValue),
                                        "after": "picture"])
            scheduleWorkQualify()
        }
    }

    private func noteCardDelivered(_ taskId: String) {
        snapshot.cardDeliveredTaskIds.append(taskId)
        if snapshot.cardDeliveredTaskIds.count > 8 { snapshot.cardDeliveredTaskIds.removeFirst() }
    }

    /// The banner qualifies 0.7 s after the tool start: one repaint then.
    private func scheduleWorkQualify() {
        workTimer?.cancel()
        workTimer = nil
        guard let w = snapshot.work, !w.bannerShown else { return }
        let at = w.since + LensTiming.workingCardDelay
        guard at > now() else { return }
        let id = w.taskId
        workTimer = schedule(at: at + 0.01) { c in
            c.workTimer = nil
            guard c.snapshot.work?.taskId == id else { return }
            c.refresh(reason: "work_qualified")
        }
    }

    /// The expected reply did not start (STABILITY_SPEC §3.3): `response.done` without audio, a response
    /// error or cancel. The card's rail falls back to its resting rail at once. Callers: the tool
    /// router / conversation (owners Q, C).
    func speechExpectationEnded(reason: String) {
        // A no-card result's reply ended without audio, failed or was cancelled: its banner ends now.
        settleDeferredWorkEnd(speaking: false, expectationEnded: true, refreshAfter: true)
        guard let slot = snapshot.card, slot.expectSpeechUntil != nil else { return }
        snapshot.card?.expectSpeechUntil = nil
        expectSpeechTimer?.cancel()
        expectSpeechTimer = nil
        // Patch M2 V12: the card's own reply was cancelled (the wearer spoke over it): it was never heard.
        seen.expectationEnded(cause: reason)
        log.log("card_expect_speech_timeout", data: ["frame_id": .string(slot.card.id), "cause": .string(reason)])
        refresh(reason: "expect_speech_ended")
    }

    private func scheduleExpectSpeechTimeout(id: String, at deadline: Double) {
        expectSpeechTimer?.cancel()
        expectSpeechTimer = schedule(at: deadline + 0.01) { c in
            c.expectSpeechTimer = nil
            guard c.snapshot.card?.card.id == id, c.snapshot.card?.expectSpeechUntil != nil else { return }
            c.speechExpectationEnded(reason: "timeout")
        }
    }

    /// The option a choice button picks on the card `frameId` (A21), or nil when that card left the lens.
    func choicePick(frameId: String, index: Int) -> (number: Int, text: String)? {
        guard let slot = snapshot.card, slot.card.id == frameId else { return nil }
        return LensChoices.pick(index, in: slot.card.content)
    }

    /// Metrics the conversation produces (owner C): speaking-hold bridges, fallback cards and numeric
    /// answers that reached the lens without a card (STABILITY_SPEC §6.2).
    enum Metric: Sendable { case speakingBridge, cardFallback, cardMissing }

    func recordMetric(_ m: Metric) {
        switch m {
        case .speakingBridge: metrics.noteBridge()
        case .cardFallback: metrics.noteFallback()
        case .cardMissing: metrics.noteMissing()
        }
    }

    // MARK: Lens ruler (STABILITY_SPEC §4.6)

    /// Sends ruler page `page` (1-4) through the self-test display bring-up. Done clears it.
    @discardableResult
    func showRuler(page: Int) async -> Bool {
        guard LensRuler.page(of: LensRuler.idPrefix + String(page)) != nil else { return false }
        let ok = await presentSetupFrame(LensRuler.frame(page: page, lift: settings.lensPosition.lift))
        log.log("lens_ruler_sent", data: ["page": .int(page), "ok": .bool(ok)])
        return ok
    }

    /// Lens v2 H1 (LENS_V2_SPEC §10 step 1): sends one sample screen (Lens/LensV2Samples.swift) in `mode`
    /// through the self-test bring-up. Any pinch on it clears it, like a ruler page.
    @discardableResult
    func showV2Sample(_ name: String, mode: LV2Mode) async -> Bool {
        guard let sample = LensV2Samples.all().first(where: { $0.name == name }),
              let frame = sample.composed(mode: mode, lift: settings.lensPosition.lift) else { return false }
        let ok = await presentSetupFrame(frame)
        log.log("lens_v2_sample_sent", data: ["sample": .string(name), "mode": .string(mode.rawValue), "ok": .bool(ok)])
        return ok
    }

    /// Patch M4 (SPEC §4.3.1 [HW]; BUILD_PLAN P1 item 8): Developer › Lens ruler › Picture sizes. Sends a full-screen
    /// bitmap of 16, 32 and 64 KB, `LensPictureSizeProbe.repeats` times each (after one warm-up send that may start the
    /// display), logs every send as `picture_view {level:"full", probe:true, kb, bytes, ms, n, ok}` and returns the p50
    /// send time per size. Stops at the first failed send. Any pinch on a probe frame clears it.
    func runPictureSizeProbe(progress: @escaping @MainActor (String) -> Void = { _ in }) async -> [Int: Double] {
        let lift = settings.lensPosition.lift
        let height = Int(LensV2Composer.pictureViewBoxHeight(mode: .still, level: .full, lift: lift))
        let width = Int(LV2.inner)
        var results: [(kilobytes: Int, ms: Double)] = []
        var warmedUp = false
        for step in LensPictureSizeProbe.plan() {
            guard let prepared = LensPictureSizeBitmaps.shared.prepare(kilobytes: step.kilobytes, width: width, height: height) else {
                log.log("picture_view", data: ["probe": true, "kb": .int(step.kilobytes), "ok": false, "error": "no_bitmap"])
                continue
            }
            let frame = Self.pictureProbeFrame(step, key: prepared.key, width: width, height: height, lift: lift)
            if !warmedUp {
                warmedUp = true
                guard await presentSetupFrame(frame) else {
                    progress("The lens didn't take the first picture. Check the glasses are connected.")
                    break
                }
            }
            let started = now()
            let result = await display.submit(frame)
            let ms = (now() - started) * 1000
            log.log("picture_view", data: ["level": "full", "probe": true, "kb": .int(step.kilobytes), "bytes": .int(prepared.bytes),
                                           "px": .array([.int(width), .int(height)]), "n": .int(step.n),
                                           "ms": .double((ms * 10).rounded() / 10), "ok": .bool(result.ok)])
            guard result.ok else {
                progress("Send \(step.n) of \(step.kilobytes) KB failed; stopped.")
                break
            }
            if result.ok { mirror = LensMirror(frame: frame, sentAt: Date(), ok: true) }
            results.append((step.kilobytes, ms))
            progress("\(step.kilobytes) KB · send \(step.n) of \(LensPictureSizeProbe.repeats) · \(Int(ms.rounded())) ms")
        }
        let p50 = LensPictureSizeProbe.p50ByKB(results)
        var summary: [String: JSONValue] = ["sends": .int(results.count)]
        for (kb, ms) in p50 { summary["p50_ms_\(kb)"] = .double((ms * 10).rounded() / 10) }
        if let best = LensPictureSizeProbe.largestWithinBudget(p50) { summary["largest_within_1500ms_kb"] = .int(best) }
        log.log("picture_size_probe", data: summary)
        return p50
    }

    /// One Picture sizes frame: the test bitmap in the full-screen box, rail `Mic off · Done`.
    static func pictureProbeFrame(_ step: LensPictureSizeProbe.Step, key: String, width: Int, height: Int, lift: Double) -> LensFrame {
        let rail = LensRail(.micOff, primary: .done)
        let view = PictureViewState(level: .full, index: step.n, of: LensPictureSizeProbe.repeats)
        var f = LensFrame(id: step.frameId, cls: .content,
                          content: .pictureView(view, image: LensImageRef(key: key, sourceURL: "", width: width, height: height)),
                          note: nil, rail: rail, lift: lift)
        let twin: [LV2Block] = [.r(.b("\(step.kilobytes) KB · \(step.n)"), align: .center)]
        let photo = LV2Group("hero", .hero, [.photo(LV2Photo(key: key, full: true, height: Double(height), beside: [], twin: twin))])
        f.v2 = LV2Fit.layout(screen: "picture_probe", mode: .still, strip: [], required: [photo], optional: [],
                             rail: LV2Rail(rail: rail, stacked: true), sendClass: .image, lift: lift)
        return f
    }

    /// Done on a ruler page (or leaving the ruler screen): the lens goes back to the conversation's
    /// frame, or the display is released outside a conversation.
    func endRuler() async {
        if conversationActive {
            lastSubmitted = nil
            refresh(reason: "ruler_done", force: true)
        } else {
            await endSelfTest()
        }
    }

    /// Removes a card from the lens (e.g. the working card at the 10 s hand-back, §5.10, or a
    /// declined offer). nil id = whatever card is up. The lens then shows the state frame.
    func clearCard(id: String?, reason: String) {
        guard let slot = snapshot.card, id == nil || slot.card.id == id else { return }
        clearCard(reason: reason, keepAsLast: nil)
    }

    /// Voice / phone equivalents of lens buttons (§6.3). Lens-local actions run here; the rest
    /// are forwarded on `events`.
    func perform(_ action: LensAction, source: ActionSource) {
        let frameId = snapshot.card?.card.id ?? lastSubmitted?.id ?? mirror?.frame.id ?? ""
        handleAction(action, frameId: frameId, source: source)
    }

    /// Voice "back" on a paged card (§5.6: there is no Back button). Returns false when there
    /// is nothing to go back to.
    @discardableResult
    func pageBack() -> Bool {
        guard let slot = snapshot.card, slot.position > 0, slot.position - 1 < pages.count else { return false }
        movePage(to: slot.position - 1, slot: slot)
        return true
    }

    /// Voice "skip" on a checklist / steps card: advance without marking done (§5.5).
    @discardableResult
    func skipItem() -> Bool {
        guard let slot = snapshot.card, slot.total > 1 else { return false }
        advance(markDone: false)
        return true
    }

    /// Paging position of the card on the lens, for "what's left?" (nil when no paged card).
    var paging: (kind: String, position: Int, total: Int)? {
        guard let slot = snapshot.card, slot.total > 1 else { return nil }
        return (slot.card.kindName, slot.position, slot.total)
    }

    /// "show that again" / "what's next?" / phone Show again / `[Last card]` (§6.2, §6.3, §9.1).
    /// Re-sends the card that is up (restarting its dwell), or brings back a card cleared
    /// < 2 min ago. Returns true when a frame was sent ("sent", not "seen").
    @discardableResult
    func showAgain() async -> Bool {
        if let slot = snapshot.card {
            if let reason = await readyForCard() {
                log.log("lens_show_again", data: ["ok": false, "reason": .string(reason.rawValue)])
                return false
            }
            guard let current = snapshot.card, current.card.id == slot.card.id else { return false }
            let t = now()
            snapshot.card = LensCardSlot(card: Self.reshown(current.card), sentAt: t, pinned: current.pinned,
                                         position: current.position, total: current.total, fixedDeadline: current.fixedDeadline,
                                         restingRail: current.restingRail)
            // Wave 2 cloud bridge (P8a): the re-sent card keeps where it came from (a machine card stays one: never kept,
            // never keep-alive repainted) and its picture rail word.
            snapshot.card?.origin = current.origin
            snapshot.card?.visual = current.visual
            snapshot.card?.frozenWord = current.frozenWord
            pages = pages.map(\.reshowForm)
            cardLastInputAt = t
            cardSpeechEndedAt = snapshot.voice.voice == .speaking ? nil : t
            cardSentWall = Date()
            rescheduleCardTimer()
            updateKeepAlive()
            let ok = await sendInstalled(id: current.card.id)
            log.log("lens_show_again", data: ["ok": .bool(ok), "kind": .string(current.card.kindName)])
            return ok
        }
        guard lastCardAvailable, let saved = lastCard else { return false }
        if let reason = await readyForCard() {
            log.log("lens_show_again", data: ["ok": false, "reason": .string(reason.rawValue)])
            return false
        }
        guard snapshot.card == nil else { return false }
        let t = now()
        let card = Self.reshown(saved.slot.card)
        snapshot.card = LensCardSlot(card: card, sentAt: t, pinned: saved.slot.pinned, position: saved.slot.position,
                                     total: saved.slot.total, fixedDeadline: nil, restingRail: saved.slot.restingRail)
        snapshot.card?.origin = saved.slot.origin
        snapshot.card?.visual = saved.slot.visual
        cardInstalledAt = t   // s1025 r3 (T6): the grace of a card brought back counts from now
        // s1025 r3 (T6): a card brought back is a new send: "Lens shows" names it once THIS send lands, and a timeout of
        // it is kept for the grace (the mark of its first showing named it at once, and its first timeout dropped it).
        ackedCardId = nil
        // Read first: an optional-chain write holds the access to `snapshot` while the right side runs (exclusivity crash, 2 Oct).
        let frozenWord: StateWord = snapshot.voice.voice.micOpen ? .listening : .micOff
        snapshot.card?.frozenWord = frozenWord
        staleness.install(cardId: card.id, at: t, content: card.content, pinned: saved.slot.pinned,
                          subject: card.content.flatMap(LensV2Composer.recentText))
        scheduleStaleness()
        pages = saved.pages.map(\.reshowForm)
        cardSignature = saved.signature
        checklistDone = saved.checklistDone
        cardSentWall = Date()
        cardLastInputAt = t
        cardSpeechEndedAt = snapshot.voice.voice == .speaking ? nil : t
        heardSinceCard = false
        lastCard = nil
        lastCardAvailable = false
        snapshot.lastCardClearedAt = nil
        lastCardTimer?.cancel()
        rescheduleCardTimer()
        updateKeepAlive()
        let ok = await sendInstalled(id: saved.slot.card.id)
        log.log("lens_show_again", data: ["ok": .bool(ok), "kind": .string(saved.slot.card.kindName), "restored": true])
        return ok
    }

    /// Wave 2 leave-now (critique B8): a card brought back goes up in its re-show form: a leave card's relative hero
    /// ("Leave in 5 min") returns as the clock ("Leave by 09:41"). Every other card is unchanged.
    private static func reshown(_ card: LensFrame) -> LensFrame {
        var out = card
        out.content = card.content?.reshowForm
        return out
    }

    /// LENS HIDDEN (sticky until "show it", phone Show lens, or Talk from a mic-closed state, §4.1).
    func hideLens(source: ActionSource) {
        guard availability != .hidden else { return }
        log.log("lens_hidden", data: ["source": .string(source.rawValue)])
        retryTask?.cancel()
        retryTask = nil
        dismissTask?.cancel()
        dismissTask = nil
        setAvailability(.hidden)
        clearStartHold(by: "hidden")   // s1023: the wearer's Hide drops a start the gate held
        lastSubmitted = nil
        mirror = nil
        repaintTimer?.cancel()
        repaintTimer = nil
        pendingChange = nil
        lifecycleStep { c in
            guard c.availability == .hidden else { return }
            await c.display.clear()
            guard c.availability == .hidden else { return }
            await c.display.stopDisplay()
        }
    }

    /// `deliberate: false` (Patch M2 review) is the short, ambiguous voice "show it" / "bring it back": a lost
    /// lens is re-asked through the AUTOMATIC create path (flapping hold, budget and backoff apply) instead of
    /// the deliberate Reconnect, which stays for "turn the lens on" and the Reconnect buttons.
    func showLens(source: ActionSource, deliberate: Bool = true) {
        guard availability == .hidden else {
            showLensWhileUnavailable(source: source, deliberate: deliberate)
            return
        }
        log.log("lens_shown", data: ["source": .string(source.rawValue)])
        noteWearerAskedForLens()
        if conversationActive {
            setAvailability(.starting)
            lifecycleStep { c in await c.bringUpDisplay(reason: "show_lens", wearerAsked: true) }
        } else {
            setAvailability(.idle)
        }
    }

    /// Patch M2 V13 (FIX_PLAN rank 13; I-K1): "turn the lens (back) on" when the lens is not hidden but lost,
    /// dismissed or not started. A dismissed lens restarts its display; a lost one retries the display when the
    /// device session is still attached, and asks for the deliberate Reconnect of the device session (K) when
    /// it is not, or when the session ended (lost with a session cause). Returns whether anything was started.
    @discardableResult
    func showLensWhileUnavailable(source: ActionSource, deliberate: Bool = true) -> Bool {
        var action = "none"
        // s1023 CR-5: the wearer's ask lets a held display start and a held lens create go now. A released start is this
        // show's display retry (a second one would only resend the frame).
        let released = noteWearerAskedForLens()
        switch availability {
        case .available, .cardsOff, .hidden, .starting:
            action = "already"
        case .dismissed:
            restartAfterDismiss(reason: "show_lens", wearerAsked: true)
            action = "display_restart"
        case .lost(.thermal), .lost(.callScreen):
            action = "blocked"
        case .lost, .idle:
            if released {
                action = "display_retry"
            } else if display.isAttached, displayStartAllowed(), conversationActive {
                lifecycleStep { c in await c.bringUpDisplay(reason: "show_lens_retry", wearerAsked: true) }
                action = "display_retry"
            }
            // The device session is gone (or its display app is down): only a new session brings the lens back.
            if !display.isAttached || !displayStartAllowed() || lossCause != nil {
                if deliberate {
                    let scheduled = onDeliberateReconnect?(source) ?? false
                    action = scheduled ? "reconnect" : (action == "none" ? "reconnect_refused" : action)
                } else if let reask = onAutomaticReask {
                    // Patch M2 review: the lifecycle policy's automatic rules decide (it may wait or refuse).
                    reask()
                    if action == "none" { action = "auto_reask" }
                }
            }
        }
        log.log("lens_show_unavailable", data: ["source": .string(source.rawValue), "availability": .string(Self.name(availability)),
                                                 "action": .string(action)])
        return action == "display_restart" || action == "display_retry" || action == "reconnect" || action == "auto_reask"
    }

    /// First Talk of a conversation: `display.start()`; the first frame goes out at `.started` (§4.4).
    func conversationWillBegin() async {
        conversationActive = true
        // Backstop: a setup frame left behind (a test that timed out) never blocks this
        // conversation's end from clearing and stopping the display.
        selfTestActive = false
        displayBackoff.reset()
        startMetrics()
        if availability == .hidden {
            log.log("lens_shown", data: ["source": "talk"])
            setAvailability(.starting)
        }
        await lifecycleStep { c in await c.bringUpDisplay(reason: "talk", wearerAsked: true) }.value
    }

    /// OFF / ENDED: `clearDisplay()` then `display.stop()` so the glasses get their own display
    /// back (§4.4). With the H12 "hold for the wear" flag the display is cleared but kept started.
    func conversationDidEnd() async {
        conversationActive = false
        clearStartHold(by: "conversation_end")
        wearerTalkPending = false
        for task in [cardTimer, chipTimer, lastCardTimer, keepAliveTask, retryTask, dismissTask] { task?.cancel() }
        cardTimer = nil; chipTimer = nil; lastCardTimer = nil; keepAliveTask = nil; retryTask = nil; dismissTask = nil
        for task in [repaintTimer, workTimer, expectSpeechTimer, memoTimer] { task?.cancel() }
        repaintTimer = nil; workTimer = nil; expectSpeechTimer = nil; memoTimer = nil
        pendingChange = nil
        governor.reset()
        endMetrics()
        // s1025 r3 (T6): a kept card never reached the lens: it goes as a failed send goes, with no `cardCleared`.
        dropSlowCard(why: "conversation_ended", refreshNow: false)
        if let slot = snapshot.card {
            eventContinuation.yield(.cardCleared(frameId: slot.card.id, reason: "conversation_ended"))
        }
        dropSlot()
        lastCard = nil
        lastCardAvailable = false
        kept = nil
        keptAt = nil
        namedCards.removeAll()
        keptTimer?.cancel()
        keptTimer = nil
        keptRowUntil = nil
        keptRowTimer?.cancel()
        keptRowTimer = nil
        frozenV2 = nil
        stalenessTimer?.cancel()
        stalenessTimer = nil
        lastAnswerTimer?.cancel()
        lastAnswerTimer = nil
        lastAnswerStaleAt = nil
        staleness.clear()
        pictureSends = PictureSendCounter()
        submittedAt.removeAll()
        lastTextLogged = nil
        pictureWorkId = nil
        pictureWorkTimer?.cancel()
        pictureWorkTimer = nil
        decisionGuard.reset()
        decidedFrames = []
        decisionCard = nil
        chipTopic = nil
        snapshot = LensStateSnapshot()
        snapshot.lensPosition = settings.lensPosition
        lastSubmitted = nil
        previousShown = nil
        shownChangedAt = nil
        lastDerived = nil
        memoTimerSince = nil
        loggedCuts.removeAll()
        phaseLog = []
        phaseTaskId = nil
        loggedV2Overflow.removeAll()
        displayBackoff.reset()
        let hold = settings.holdDisplayForWear
        await lifecycleStep { c in
            guard !c.conversationActive, !c.selfTestActive else { return }   // a new Talk raced in
            await c.display.clear()
            if !hold { await c.display.stopDisplay() }
        }.value
        guard !conversationActive else { return }
        mirror = nil
        switch availability {
        case .lost(.thermal), .lost(.callScreen): break   // cleared by `.lensRestored`
        default: setAvailability(.idle)
        }
    }

    /// Lens-relevant glasses directives (lensLost / lensRestored / batteryLow / resumed).
    func handle(directive: GlassesDirective) {
        switch directive {
        case .lensLost(let reason):
            retryTask?.cancel()
            retryTask = nil
            lastSubmitted = nil
            mirror = nil
            if reason == .thermal {
                // Voice continues; the display is stopped to shed load (§4.2, PM 19).
                lifecycleStep { c in await c.display.stopDisplay() }
            }
            setAvailability(.lost(reason))
        case .lensRestored:
            guard case .lost = availability else { return }
            if conversationActive {
                setAvailability(.starting)
                // s1023 L2: an automatic start, gated in `bringUpDisplay` (a held one turns the lens lost again, quietly).
                lifecycleStep { c in await c.bringUpDisplay(reason: "restored") }
            } else {
                setAvailability(.idle)
            }
        case .batteryLow(let percent):
            glassesBattery = percent
        case .sessionResumedShowTalk:
            // The system paused and resumed the device session: re-send the current frame
            // (PAUSED with Talk, §4.2). It never reopens the mic.
            lastSubmitted = nil
            refresh(reason: "session_resumed", force: true)
        case .pauseConversation, .endConversation, .notice, .talkRequested, .talkWithdrawn:
            break   // conversation-side
        }
    }

    /// A new wear began (glasses donned): the "Lens is off for now" line may be spoken once again.
    func resetWear() {
        lossAnnounced = false
    }

    // MARK: Lens self-test (§11.2, §11.6)

    /// Sends a phone-owned setup frame (nonce test, Diagnostics self-test card, pairing code)
    /// outside the conversation's frame flow. A nonce frame passes only with its `confirmSeen`
    /// click, which arrives on `events` as `.action(.confirmSeen, frameId: "nonce:<code>", ...)`
    /// (PM 2, PM 28). Outside a conversation the display is started for
    /// it; call `endSelfTest()` when done. Returns Display.send success ("sent", never "seen").
    /// W2 leave-now L14: `startAllowed` false (a resting variant) sends only to a display that is already started, so one
    /// that stopped meanwhile is never started for it (critique E). An `idle:` variant with content is laid out in v2 in
    /// `mode` (critique C4), or fitted as any v1 card; the plain frame and the setup and pairing frames go as before.
    /// L14 follow-up: a resting frame (the plain frame or a variant) that does not go to a display that was already started
    /// (a variant's swap, the plain frame's swap back) leaves the display and the frame on it as they were: no stop, so no
    /// second start. Only a display this call started is given back; every other phone frame that does not go gives the
    /// display back, as before.
    func presentSetupFrame(_ setupFrame: LensFrame, startAllowed: Bool = true, mode: LV2Mode? = nil) async -> Bool {
        guard display.isAttached, availability != .hidden else { return false }
        var startsDisplay = false
        if !conversationActive, !startAllowed {
            guard display.state == .started else {
                log.log("lens_display_start_skipped", data: ["reason": "resting_variant", "why": "not_started"])
                return false
            }
            selfTestActive = true
        } else if !conversationActive {
            // FIX_PLAN §2.4: no display start while the DWA is down (the caller says the lens
            // didn't show it).
            guard displayStartAllowed() else {
                log.log("lens_display_start_skipped", data: ["reason": "setup_frame", "why": "dwa_down"])
                return false
            }
            startsDisplay = display.state != .started
            selfTestActive = true
            guard await display.startDisplay() else {
                selfTestActive = false
                return false
            }
        }
        var frame = railCache.apply(setupFrame)
        frame.lift = settings.lensPosition.lift
        if IdleStartPolicy.variantKind(ofFrameId: frame.id) != nil, frame.content != nil {
            if settings.flagLensV2, let v2 = composeV2(frame, mode: mode) {
                frame.v2 = v2
            } else {
                frame = HeightEstimator.fit(frame).frame
            }
        }
        let before = lastSubmitted
        lastSubmitted = frame
        let result = await display.submit(frame)
        // The pairing code never reaches the phone (glasses-only pairing, G): no mirror for it.
        if result.ok { mirror = Self.isPairingFrame(frame) ? nil : LensMirror(frame: frame, sentAt: Date(), ok: true) }
        log.log("lens_self_test", data: ["ok": .bool(result.ok), "in_conversation": .bool(conversationActive),
                                         "frame_id": .string(frame.id)])
        if !result.ok, selfTestActive {
            if startsDisplay || !IdleStartPolicy.isIdleFrameId(frame.id) {
                // Never leave the display started (and the flag stuck) for a frame that did not go.
                await endSelfTest()
            } else if lastSubmitted == frame {
                // A resting frame that did not go to a display already started: the frame still up is the one taps name.
                lastSubmitted = before
            }
        }
        return result.ok
    }

    /// Pairing frames carry the code: they are never mirrored on the phone.
    static func isPairingFrame(_ frame: LensFrame) -> Bool {
        switch frame.content {
        case .pairingCode?, .pairingApprove?: return true
        default: return false
        }
    }

    func endSelfTest() async {
        guard selfTestActive else { return }
        selfTestActive = false
        guard !conversationActive else { return }
        await lifecycleStep { c in
            guard !c.conversationActive, !c.selfTestActive else { return }
            await c.display.clear()
            if !c.settings.holdDisplayForWear { await c.display.stopDisplay() }
        }.value
        mirror = nil
        lastSubmitted = nil
    }

    // MARK: Context for the validator and the model (§8.3, §8.6)

    func updateSources(_ refs: [SearchSourceRef], checkedAt: Date) {
        sources = refs
        sourcesCheckedAt = checkedAt
    }

    func updateMemory(_ items: [MemoryItem]) { memory = items }

    func validationContext(now: Double) -> CardValidationContext {
        var c = CardValidationContext()
        c.sources = sources
        c.sourcesCheckedAt = sourcesCheckedAt
        c.memory = memory
        c.now = now
        c.availability = availability
        c.lensPosition = settings.lensPosition
        c.lensV2 = settings.flagLensV2
        c.noteRows = (snapshot.voice.routeQualifier != nil || settings.captionAster) ? 1 : 0
        if let slot = snapshot.card {
            c.currentCardSignature = cardSignature
            // The validator's clock is the caller's; the slot clock is ProbeClock seconds.
            c.currentCardSentAt = slot.sentAt - self.now() + now
        }
        return c
    }

    /// "Lens: ..." line for the §8.6 context block, with the mic route ("Lens: on. Mic: glasses.").
    var lensContextLine: String {
        let lens: String
        switch availability {
        case .available: lens = "Lens: on."
        case .hidden: lens = LensOffSpeech.hiddenContextLine
        default: lens = LensOffSpeech.contextLine
        }
        let mic: String
        switch snapshot.voice.routeQualifier {
        case nil: mic = "glasses"
        case "Earbud mic"?: mic = "earbuds"
        case let other?: mic = other.lowercased()
        }
        return "\(lens) Mic: \(mic)."
    }

    /// "Lens shows: ..." line for §8.6, or nil when no card is on the lens. Card text only
    /// (it is what was SENT; whether the wearer saw it is unknown, PM 2).
    /// A card (model or app) is on the lens now.
    var hasCardUp: Bool { snapshot.card != nil }
    /// When the card now on the lens was sent (ProbeClock seconds, the conversation's clock); nil = none.
    var cardSentAt: Double? { snapshot.card?.sentAt }
    /// Patch M1: a task banner (work slot) is running; its result brings its own card.
    var hasWorkSlot: Bool { snapshot.work != nil }
    /// Wave 2 cloud bridge (P8a): a machine decision card is on the lens now (job deliveries and hands lines wait, B2).
    /// Wave 2 capture C6: so is a capture card that asks (Add, a pick): `DecisionCards`, the rule ToolRouter's delivery gate
    /// reads too. So lensBusyReason says "decision" (a leave card waits) and the hands lens card age is nil.
    var decisionCardUp: Bool {
        guard let slot = snapshot.card else { return false }
        return slot.origin == .machine || DecisionCards.isDecision(frameId: slot.card.id, content: slot.card.content)
    }
    /// Wave 2 capture (the c8 fix-up): a card could go up right now: the lens is available and its conversation's voice
    /// state takes cards (readyForCard's own list, LensProactive.takesCards). The capture's CAP-1 adds at once only then.
    var takesCardNow: Bool { availability == .available && LensProactive.takesCards(snapshot.voice.voice) }
    /// int-next-4 fix-up: the card slot's id once the glasses acknowledged its send (card_send_ok), else nil: a newer
    /// card whose send is still on its way, or timed out, is not acknowledged (the "Lens shows" line's rule).
    var acknowledgedCardId: String? {
        guard let slot = snapshot.card, ackedCardId == slot.card.id else { return nil }
        return slot.card.id
    }

    var lensShowsSummary: String? {
        guard availability == .available, let slot = snapshot.card else { return nil }
        // s1025 r2 (item 3): only a card the glasses acknowledged (card_send_ok). An installed card whose send is still
        // on its way, or timed out (25 Oct 11:54:42, 11:54:47), is not on the lens as far as the model is told. A
        // machine decision card too: its pinch guard arms on that same acknowledgement (handleResult).
        guard ackedCardId == slot.card.id else { return nil }
        if slot.origin == .machine {
            // Wave 2 cloud bridge (crit B7): the machine's words reach the model only as quoted notes, never through the
            // session instructions this line goes into.
            let task = decisionCard?.id == slot.card.id ? decisionCard?.task : nil
            let sent = cardSentWall.map { " Sent \(Self.clockString($0))." } ?? ""
            return "Lens shows: a question from your machine" + (task.map { " (task \($0))" } ?? "") + ".\(sent)"
        }
        if let named = namedCards[slot.card.id] {
            // Crit B7: a machine result or failure card is named, never quoted (an off-the-record job's card in a
            // conversation on the record, a private result, any result's untrusted web text).
            let sent = cardSentWall.map { " Sent \(Self.clockString($0))." } ?? ""
            return "Lens shows: \(named).\(sent)"
        }
        // What was actually submitted (after the send-time height fit), not the slot's full content.
        let shown: LensContent?
        if let m = mirror, m.frame.id == slot.card.id, m.frame.content != nil {
            shown = m.frame.content
        } else if let l = lastSubmitted, l.id == slot.card.id, l.content != nil {
            shown = l.content
        } else {
            shown = slot.card.content
        }
        guard let content = shown else { return nil }
        var body = Self.summary(content, position: slot.position, total: slot.total)
        if body.count > 200 { body = String(body.prefix(199)) + "…" }
        let sent = cardSentWall.map { " Sent \(Self.clockString($0))." } ?? ""
        return "Lens shows: \(body).\(sent)"
    }

    // MARK: Internals: availability and display lifecycle

    private func notSentReason() -> LensNotSentReason? {
        switch availability {
        case .available: return nil
        case .hidden: return .userHidLens
        case .dismissed: return .userDismissedRestarting
        case .lost(let reason): return reason
        case .cardsOff, .idle, .starting: return .lensOff
        }
    }

    /// nil when a card can be sent now. A dismissed lens is restarted for the card the wearer
    /// asked for (at most once per 10 s) and the model is told it is restarting (§4.1).
    private func readyForCard() async -> LensNotSentReason? {
        if availability == .dismissed {
            // s1023 CR-4: the app's own restart waits for the gate; held, the card answers `lens_off` (spoken).
            if restartAfterDismiss(reason: "card", wearerAsked: false) { return .lensOff }
            return .userDismissedRestarting
        }
        if availability != .available, availability != .cardsOff, !displayStartAllowed() {
            // FIX_PLAN §2.4: the DWA is down; never wait on a start that cannot finish. The model
            // gets its result at once and speaks the item.
            return .lensOff
        }
        if availability == .starting {
            let deadline = now() + display.startWaitSeconds
            while availability == .starting, now() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        if let reason = notSentReason() { return reason }
        switch snapshot.voice.voice {
        case .off, .ended, .reconnecting, .offline, .paused(.micLost): return .lensOff
        default: return nil
        }
    }

    /// `wearerAsked`: the wearer's own ask (s1023 L2: never held). An attach counts as theirs when the session's create
    /// was (CR-8).
    private func bringUpDisplay(reason: String, wearerAsked: Bool = false) async {
        guard conversationActive || selfTestActive else { return }
        switch availability {
        case .hidden, .lost(.thermal), .lost(.callScreen): return
        default: break
        }
        guard display.isAttached else {
            if availability == .starting || availability == .idle { setAvailability(.idle) }
            return
        }
        guard displayAllowedOrLost(reason: reason) else { return }
        if display.state != .started,
           holdForForeground(reason: reason, wearerAsked: wearerAsked || (reason == "attached" && attachWearerAsked())) {
            return
        }
        if availability != .available && availability != .cardsOff { setAvailability(.starting) }
        // Patch A1: a retry that finds the display still `.started` makes no start at all.
        let wasStarted = display.state == .started
        let ok = await display.startDisplay()
        guard conversationActive || selfTestActive else { return }
        guard availability != .hidden else { return }
        if ok {
            becameAvailable(reason: reason, realStart: !wasStarted)
        } else {
            displayLost(.lensOff, cause: "start_failed_\(reason)")
        }
    }

    /// The display is started: resend the frame the CURRENT state calls for (§9.2 resend(derived)).
    /// Patch A1: the retry backoff is reset only after a real start (`realStart`) or a successful
    /// send (`handleResult`), so retries against a slow, already-started display grow 2/4/8/16 s.
    private func becameAvailable(reason: String, realStart: Bool = true) {
        retryTask?.cancel()
        retryTask = nil
        clearStartHold(by: "available")
        if LensSendHealth.resetsBackoff(wasStartedBefore: !realStart) {
            displayBackoff.reset()
            sendHealth.reset()
        } else {
            log.log("lens_display_retry", data: ["outcome": "already_started", "reason": .string(reason)])
        }
        setAvailability(settings.showCards ? .available : .cardsOff)
        lastSubmitted = nil
        // Patch M4 (SPEC §3.1 rule 3): a re-created lens session shows the card only while it is fresh, else the dashboard.
        if let slot = snapshot.card, staleness.onRecreate(cardId: slot.card.id, now: now()) == .dashboard {
            log.log("lens_stale", data: ["frame_id": .string(slot.card.id), "kind": .string(slot.card.kindName), "on": "recreate",
                                         "age_s": .double((staleness.age(at: now()) * 10).rounded() / 10)])
            clearCard(reason: "stale", keepAsLast: nil, refreshNow: false)
        }
        refresh(reason: "resend_\(reason)", force: true)
        updateKeepAlive()
    }

    private func displayLost(_ reason: LensNotSentReason, cause: String, announce: Bool = true) {
        lastSubmitted = nil
        mirror = nil
        repaintTimer?.cancel()
        repaintTimer = nil
        pendingChange = nil
        log.log("lens_lost", data: ["reason": .string(reason.rawValue), "cause": .string(cause)])
        guard conversationActive else {
            setAvailability(.idle)
            return
        }
        // A start that failed with the DWA not (yet) known to be down: "Lens didn't start. It
        // tries again when you next talk." A session / DWA cause set by GlassesSession wins.
        // Patch A1: only a failed start is "didn't start"; a send that failed or timed out on a started
        // display is plain "lens off" (runA3: the display was started and only slow).
        if reason == .lensOff, lossCause == nil, cause.hasPrefix("start_failed") { lossCause = .displayDidNotStart }
        suppressLossLine = !announce
        setAvailability(.lost(reason))
        suppressLossLine = false
        if reason == .lensOff { scheduleDisplayRetry() }
    }

    /// FIX_PLAN §2.4: when the DWA is down no display call is made; the lens is lost with its
    /// cause instead. Returns true when a start may be issued.
    private func displayAllowedOrLost(reason: String) -> Bool {
        guard !displayStartAllowed() else { return true }
        log.log("lens_display_start_skipped", data: ["reason": .string(reason), "why": "dwa_down"])
        retryTask?.cancel()
        retryTask = nil
        if conversationActive {
            setAvailability(.lost(.lensOff))
        } else if availability == .starting {
            setAvailability(.idle)
        }
        return false
    }

    /// GlassesSession's cause for a lost lens (session ended, disconnected, DWA, …). Kept while
    /// the lens stays lost; cleared when it becomes available or idle.
    func setLossCause(_ cause: LensLossCause?) {
        guard cause != lossCause else { return }
        lossCause = cause
        log.log("lens_loss_cause", data: ["cause": cause.map { .string($0.rawValue) } ?? .null])
    }

    /// Display reconnect: 2 / 4 / 8 / 16 s, at most 3 tries per minute (§4.4, §9.4).
    private func scheduleDisplayRetry() {
        guard retryTask == nil, conversationActive, display.isAttached, displayStartAllowed() else { return }
        guard let delay = displayBackoff.nextDelay(now: now()) else {
            log.log("lens_display_retry", data: ["outcome": "gave_up"])
            return
        }
        log.log("lens_display_retry", data: ["outcome": "scheduled", "delay_s": .double(delay)])
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.retryTask = nil
            guard self.conversationActive, self.availability == .lost(.lensOff) else { return }
            self.lifecycleStep { c in await c.bringUpDisplay(reason: "retry") }
        }
    }

    /// LENS DISMISSED is not sticky: restart for the next asked-for card or Talk, at most
    /// once per 10 s [HW H11].
    /// s1023 CR-4: the app's own restart (a model card, or a mic reopened without the wearer) waits for the gate: the
    /// lens stays dismissed and nothing is stamped. Returns true when the gate held it (the card answers `lens_off`).
    @discardableResult
    private func restartAfterDismiss(reason: String, wearerAsked: Bool) -> Bool {
        guard availability == .dismissed, conversationActive else { return false }
        guard displayAllowedOrLost(reason: "dismiss_" + reason) else { return false }
        if !wearerAsked {
            let reading = displayStartGate()
            if case .wait(let why) = reading.decision(wearerAsked: false) {
                var data = reading.logFields
                data["outcome"] = "held"
                data["reason"] = .string(reason)
                data["why"] = .string(why)
                log.log("lens_dismiss_restart", data: data)
                return true
            }
        }
        let t = now()
        if let last = lastDisplayRestartAt, t - last < LensTiming.displayRestartMinGap {
            log.log("lens_dismiss_restart", data: ["outcome": "too_soon", "reason": .string(reason)])
            return false
        }
        lastDisplayRestartAt = t
        log.log("lens_dismiss_restart", data: ["outcome": "starting", "reason": .string(reason)])
        setAvailability(.starting)
        lifecycleStep { c in
            guard c.availability == .starting, c.conversationActive else { return }
            let ok = await c.display.startDisplay()
            guard c.availability == .starting else { return }
            if ok { c.becameAvailable(reason: "dismiss_restart") } else { c.setAvailability(.dismissed) }
        }
        return false
    }

    /// s1023: the mic reopened. It is the wearer's ask only right after their own Talk (`noteWearerTalk`); an automatic
    /// resume after an audio interruption also reopens the mic, and its starts wait for the gate.
    private func talkFromMicClosed() {
        let asked = wearerTalkPending
        wearerTalkPending = false
        switch availability {
        case .hidden:
            // An automatic reopen while the gate is closed leaves the wearer's Hide as it is (not a held, lost lens).
            if !asked, case .wait = displayStartGate().decision(wearerAsked: false) { break }
            log.log("lens_shown", data: ["source": "talk"])
            setAvailability(.starting)
            lifecycleStep { c in await c.bringUpDisplay(reason: "talk_unhide", wearerAsked: asked) }
        case .dismissed:
            restartAfterDismiss(reason: "talk", wearerAsked: asked)
        case .lost(.lensOff) where retryTask == nil && displayStartAllowed():
            lifecycleStep { c in await c.bringUpDisplay(reason: "talk_retry", wearerAsked: asked) }
        case .idle where display.isAttached:
            lifecycleStep { c in await c.bringUpDisplay(reason: "talk", wearerAsked: asked) }
        default:
            break
        }
    }

    // MARK: s1023 L2: the foreground gate (HANDOFF open bug 2)

    /// True when the gate holds this start: logged once per hold with the phone's state (CR-9); the lens stays lost
    /// quietly (no spoken line, no retry backoff, no "didn't start" cause) until `foregroundGateOpened`.
    private func holdForForeground(reason: String, wearerAsked: Bool) -> Bool {
        guard conversationActive, !wearerAsked else { return false }
        let reading = displayStartGate()
        guard case .wait(let why) = reading.decision(wearerAsked: false) else { return false }
        if startHold.hold(reason, why: why, now: now()) {
            var data = reading.logFields
            data["reason"] = .string(reason)
            data["why"] = .string(why)
            log.log("lens_display_start_held", data: data)
        }
        retryTask?.cancel()
        retryTask = nil
        lastSubmitted = nil
        mirror = nil
        if case .lost = availability {} else {
            suppressLossLine = true
            setAvailability(.lost(.lensOff))
            suppressLossLine = false
        }
        return true
    }

    /// The gate may have opened (AppModel: Aster in front, the phone locked) or the wearer asked: a held display start
    /// is asked again once, cleared first so a repeated edge finds nothing (CR-11). The edges read the gate again.
    /// Returns true when it asked for the held start again.
    @discardableResult
    func foregroundGateOpened(by release: GateRelease) -> Bool {
        guard let held = startHold.release(now: now()) else { return false }
        log.log("lens_display_gate", data: ["phase": "open", "by": .string(release.rawValue), "reason": .string(held.reason),
                                            "held_s": .double((held.heldFor * 10).rounded() / 10)])
        guard conversationActive else { return false }
        let wearer = release == .wearer
        lifecycleStep { c in await c.bringUpDisplay(reason: "gate_" + release.rawValue, wearerAsked: wearer) }
        return true
    }

    /// The wearer asked for the lens ("show it", "turn the lens on", the phone's Show lens / Reconnect lens, Resume on
    /// glasses, a Talk): a held display start goes now, and AppModel lets a create GlassesSession holds go (CR-5).
    /// Returns true when the held display start goes now (the caller makes no second start).
    @discardableResult
    func noteWearerAskedForLens() -> Bool {
        onWearerAskedForLens?()
        return foregroundGateOpened(by: .wearer)
    }

    /// The wearer's own Talk (AppModel, from the conversation's `talk_<source>` activity): as `noteWearerAskedForLens`,
    /// and the mic-closed -> open edge that follows is theirs.
    func noteWearerTalk() {
        wearerTalkPending = true
        clearIdleDismiss(reason: "talk")   // S1023 fix lens-glasses#0: a Talk ends the wearer's dismiss of the idle frame
        noteWearerAskedForLens()
    }

    /// A held display start is dropped (the lens came up another way, or the conversation ended).
    private func clearStartHold(by: String) {
        guard let held = startHold.release(now: now()) else { return }
        log.log("lens_display_gate", data: ["phase": "cleared", "by": .string(by), "reason": .string(held.reason),
                                            "held_s": .double((held.heldFor * 10).rounded() / 10)])
    }

    private func handleDisplayEvent(_ event: LensDisplayEvent) {
        log.log("lens_display_event", data: ["event": .string(String(describing: event)),
                                             "availability": .string(Self.name(availability))])
        switch event {
        case .attached:
            guard conversationActive else { return }
            switch availability {
            case .hidden, .lost(.thermal), .lost(.callScreen): return
            default:
                guard displayAllowedOrLost(reason: "attached") else { return }
                lifecycleStep { c in await c.bringUpDisplay(reason: "attached") }
            }
        case .unresponsive:
            // FIX_PLAN §2.1: a DWA fault; GlassesSession decides recovery. No more retries here.
            retryTask?.cancel()
            retryTask = nil
            onDisplayUnresponsive?()
        case .detached:
            dismissTask?.cancel()
            dismissTask = nil
            idleDisplayDetached()   // S1023 fix lens-glasses#0: a disconnect is not the wearer's dismiss of the idle frame
            mirror = nil
            lastSubmitted = nil
            // s1023 review fix: a held start has no display left to start (the next attach decides again). Kept, it
            // labelled the session's own recovery wait as phone_in_use in the scorecard and counted as a "show it" retry.
            clearStartHold(by: "detached")
            guard conversationActive else {
                if availability != .hidden { setAvailability(.idle) }
                return
            }
            switch availability {
            case .hidden, .lost(.thermal), .lost(.callScreen): break
            default: setAvailability(.lost(.lensOff))   // re-attach brings it back (`.attached`)
            }
        case .started:
            guard conversationActive else { return }
            switch availability {
            case .dismissed, .lost(.lensOff): becameAvailable(reason: "display_started")
            default: break
            }
        case .stoppedUnrequested:
            // S1023 fix lens-glasses#0: the idle frame was up (read before the mirror is cleared): the wearer's dismiss
            // once the grace finds the display still attached (LensController+IdleStart.swift).
            let idleFrameWasUp = idleStartFrameShown
            mirror = nil
            lastSubmitted = nil
            if idleFrameWasUp {
                idleFrameStoppedByGlasses()
                return
            }
            guard conversationActive, availability == .available || availability == .cardsOff else { return }
            // Back (two-finger tap) ends the display session but not the device session; a
            // disconnect detaches the capability. Wait briefly to tell them apart [HW H11].
            dismissTask?.cancel()
            let grace = dismissGraceSeconds
            dismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.dismissTask = nil
                guard self.conversationActive, self.display.isAttached, self.display.state != .started,
                      self.availability == .available || self.availability == .cardsOff else { return }
                self.log.log("lens_dismissed")
                self.setAvailability(.dismissed)
            }
        }
    }

    private func setAvailability(_ a: LensAvailability) {
        guard a != availability else { return }
        let old = availability
        availability = a
        snapshot.availability = a
        // s1025 r3 (T6 logging): when the lens came up (available, or available with cards off).
        if a != .available && a != .cardsOff {
            availableSince = nil
        } else if old != .available && old != .cardsOff {
            availableSince = now()
        }
        // s1025 r2 (item 3): a card that left with the display is named again only once its resend is acknowledged.
        if a != .available { ackedCardId = nil }
        // s1025 r3 (T6): a kept card that never reached the lens goes with it (lost, hidden, dismissed, cards off).
        if a != .available, slowCard != nil { dropSlowCard(why: Self.slowDropWhy(a), refreshNow: false) }
        switch a {
        case .available, .cardsOff, .idle:
            if lossCause != nil { setLossCause(nil) }
        case .lost(.thermal):
            setLossCause(.thermal)
        case .lost(.callScreen):
            setLossCause(.callScreen)
        default:
            break
        }
        eventContinuation.yield(.availabilityChanged(a))
        log.log("lens_availability", data: ["state": .string(Self.name(a)), "from": .string(Self.name(old))])
        if case .lost = a, conversationActive, !lossAnnounced, !suppressLossLine {
            var wasLost = false
            if case .lost = old { wasLost = true }
            if !wasLost {
                lossAnnounced = true
                eventContinuation.yield(.firstLossThisWear)
            }
        }
        updateKeepAlive()
    }

    @discardableResult
    private func lifecycleStep(_ op: @escaping @MainActor (LensController) async -> Void) -> Task<Void, Never> {
        let previous = lifecycle
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            await op(self)
        }
        lifecycle = task
        return task
    }

    // MARK: Internals: card slot

    private func install(id: String, content: LensContent, pages: [LensContent], restingRail: LensRail?,
                         pinned: Bool, signature: String?, fixedDeadline: Double? = nil,
                         origin: LensOrigin? = nil, visual: VisualKind? = nil, named: String? = nil) {
        if snapshot.card != nil { clearCard(reason: "replaced", keepAsLast: nil, refreshNow: false) }
        // Crit B7: named before the frame can be read (the model's context goes out between the install and the send).
        let reshowable = Set([lastCard?.slot.card.id, kept?.slot.card.id].compactMap { $0 })
        namedCards = namedCards.filter { reshowable.contains($0.key) }
        if let named { namedCards[id] = named }
        let t = now()
        let rail = restingRail
            ?? LensFrames.restingRail(for: content, hasSources: LensFrameDeriver.hasSourceProvenance(content))
        let frame = LensFrames.card(id: id, content, rail: rail)
        let cardOrigin = origin ?? Self.defaultOrigin(content)
        snapshot.card = LensCardSlot(card: frame, sentAt: t, pinned: pinned, position: 0, total: max(1, pages.count),
                                     fixedDeadline: fixedDeadline, restingRail: restingRail)
        snapshot.card?.origin = cardOrigin
        snapshot.card?.visual = visual
        // Patch M4 (SPEC §4.2 rule 1): a picture view keeps the rail word it went up with.
        // Read first: an optional-chain write holds the access to `snapshot` while the right side runs (exclusivity crash, 2 Oct).
        let frozenWord: StateWord = snapshot.voice.voice.micOpen ? .listening : .micOff
        snapshot.card?.frozenWord = frozenWord
        // Wave 2 cloud bridge (P8a, crit B2): a machine decision card has no topic: it waits for its pinch, so a turn on
        // another subject never clears it.
        staleness.install(cardId: id, at: t, content: content, pinned: pinned,
                          subject: cardOrigin == .machine ? nil : LensV2Composer.recentText(content))
        scheduleStaleness()
        expectSpeechTimer?.cancel()
        expectSpeechTimer = nil
        self.pages = pages
        cardSignature = signature
        cardSentWall = Date()
        ackedCardId = nil   // s1025 r2 (item 3): named to the model once its send is acknowledged (handleResult)
        cardInstalledAt = t   // s1025 r3 (T6): a kept card's grace counts from here
        cardLastInputAt = t
        cardSpeechEndedAt = snapshot.voice.voice == .speaking ? nil : t
        heardSinceCard = false
        resetCardRetention(now: t)
        cardTaskId = nil
        // Patch M2 V4: the picture card replaces its "Finding a picture" row in the same send.
        if case .picture = content, let pid = pictureWorkId, snapshot.work?.taskId == pid {
            closeWork(reason: "card")
            pictureWorkId = nil
            pictureWorkTimer?.cancel()
            pictureWorkTimer = nil
        }
        if case .checklist(_, _, let done, _) = content { checklistDone = done } else { checklistDone = 0 }
        // Patch M4 (SPEC §3.7 S2/S3): Recent and the resting Last answer take tool, provider and picture content only.
        recentBook.note(content, origin: cardOrigin, at: Date())
        rescheduleCardTimer()
        updateKeepAlive()
        log.log("lens_card_installed", data: ["frame_id": .string(id), "kind": .string(content.kindName),
                                              "pinned": .bool(pinned), "pages": .int(pages.count),
                                              "origin": .string(cardOrigin.rawValue)])
    }

    /// Sends the frame the state calls for with the installed card; true when THAT card was sent.
    private func sendInstalled(id: String) async -> Bool {
        guard let result = await sendNow(reason: "card", cls: .content) else {
            if snapshot.card?.card.id == id { dropSlot() }
            return false
        }
        guard result.frameId == id, result.result.ok else {
            if snapshot.card?.card.id == id, !result.result.ok {
                // s1025 r3 (T6): a timeout on a started display kept the card for its grace (`cardSendTimedOut`); the
                // resend that followed carries it. The answer is still "not sent".
                if slowCard?.id == id { return false }
                // Never left as a slot the wearer did not get: a later state change must not
                // surface an old card (PM 8).
                if !result.result.isPolicyOutcome {
                    log.log("card_slow_dropped", data: ["frame_id": .string(id),
                                                        "why": .string(notKeptWhy(result.result, frameId: result.frameId, cardId: id))])
                }
                dropSlot()
                refresh(reason: "card_not_sent")
            }
            return false
        }
        return true
    }

    // MARK: s1025 r3 (T6): a card whose send timed out on a started display

    /// The grace a kept card gets from its install (a Debug seam shortens it in host tests).
    private var slowCardGrace: Double {
        #if DEBUG
        if let seconds = debugSlowCardGraceForTests { return seconds }
        #endif
        return LensTiming.slowCardGrace
    }

    /// The grace bound: a kept card counts (is kept, or named when a resend lands) only before its deadline.
    private func insideGrace(_ kept: SlowCard, at t: Double) -> Bool { t < kept.deadline }

    /// True while `id` is a kept card that has not reached the lens.
    private func isSlowCard(_ id: String) -> Bool { slowCard?.id == id }

    /// LensSendHealth's slow verdict for `frameId`: when it is the installed card and no send of it was acknowledged, it is
    /// kept inside its grace (the `slow_resend` that follows carries it); past the grace it goes.
    /// Quality 25 Oct r3 landing: never a machine decision card (`.machine`): its coordinator owns one only when
    /// `presentDecisionCard` answers sent and gives the item to the phone otherwise, so it goes at once, as before.
    /// W2 capture (the merge of main's late card): nor a capture card (`CaptureCard.idPrefix`, every stage), for the same
    /// reason: its run owns one only when presentAppCard or presentProactiveCard answers sent, and otherwise parks the
    /// item on the phone or says its line, so a late landing would put Add, a pick or Undo up with nothing to answer it.
    private func cardSendTimedOut(_ frameId: String) {
        guard let slot = snapshot.card, slot.card.id == frameId, ackedCardId != frameId, slot.origin != .machine,
              !frameId.hasPrefix(CaptureCard.idPrefix), let installedAt = cardInstalledAt else { return }
        if let kept = slowCard, kept.id == frameId {
            if !insideGrace(kept, at: now()) { dropSlowCard(why: "grace", refreshNow: false) }
            return
        }
        let kept = SlowCard(id: frameId, installedAt: installedAt, deadline: installedAt + slowCardGrace)
        // Past the grace already (it waited behind slow sends): not kept; `sendInstalled` drops it as before.
        guard insideGrace(kept, at: now()) else { return }
        slowCard = kept
        slowCardTimer?.cancel()
        slowCardTimer = schedule(at: kept.deadline + 0.01) { c in
            c.slowCardTimer = nil
            guard let kept = c.slowCard, kept.id == frameId, !c.insideGrace(kept, at: c.now()) else { return }
            c.dropSlowCard(why: "grace")
        }
    }

    /// A later send of the kept card was acknowledged. Inside the grace it is on the lens from now on: "Lens shows" names
    /// it and the conversation sends its context now (`cardChanged` "late_ok"); the tool answer stays "not sent". Past the
    /// grace it goes, as the grace timer would have taken it.
    private func cardArrivedLate(_ kept: SlowCard) {
        let t = now()
        guard insideGrace(kept, at: t) else {
            dropSlowCard(why: "grace")
            return
        }
        endSlowCard()
        ackedCardId = kept.id
        log.log("card_late_ok", data: ["frame_id": .string(kept.id),
                                       "after_s": .double(((t - kept.installedAt) * 10).rounded() / 10)])
        eventContinuation.yield(.cardChanged(frameId: kept.id, reason: "late_ok"))
    }

    /// The kept card goes as a failed send goes (PM 8): never left as a slot the wearer did not get, never Last card or
    /// Kept, no `cardCleared` (it never reached the lens). Logs `card_slow_dropped {frame_id, why}`.
    private func dropSlowCard(why: String, refreshNow: Bool = true) {
        guard let kept = slowCard else { return }
        log.log("card_slow_dropped", data: ["frame_id": .string(kept.id), "why": .string(why)])
        guard snapshot.card?.card.id == kept.id else {
            endSlowCard()
            return
        }
        dropSlot()   // ends the slow card too
        updateKeepAlive()
        if refreshNow { refresh(reason: "card_not_sent") }
    }

    private func endSlowCard() {
        slowCard = nil
        slowCardTimer?.cancel()
        slowCardTimer = nil
    }

    /// `card_slow_dropped.why` for a card whose failed send was not kept: not the display timeout, the timeout while the
    /// display is not started, the lens declared lost (LensSendHealth's 3 timeouts over 15 s), the frame sent was not the
    /// card, a re-send of a card the glasses took (only one never acknowledged is kept), or past the grace.
    /// Quality 25 Oct r3 follow-up (the latecard check's nit 3): "not_started" and "acked_resend" said "not_timeout" and
    /// "grace", which a glasses-log reading would take for a slow link and a grace that ran out.
    private func notKeptWhy(_ result: LensSendResult, frameId: String, cardId: String) -> String {
        guard LensSendHealth.isTimeout(result.error ?? "") else { return "not_timeout" }
        guard display.state == .started else { return "not_started" }
        if case .lost = availability { return "lens_lost" }
        if snapshot.card?.origin == .machine { return "machine" }   // Quality 25 Oct r3 landing: never kept (`cardSendTimedOut`)
        if cardId.hasPrefix(CaptureCard.idPrefix) { return "capture" }   // W2 capture (the merge): never kept either
        guard frameId == cardId else { return "not_card" }
        return ackedCardId == cardId ? "acked_resend" : "grace"
    }

    /// `card_slow_dropped.why` when the lens leaves `available` with a kept card.
    private static func slowDropWhy(_ a: LensAvailability) -> String {
        switch a {
        case .lost: return "lens_lost"
        case .hidden: return "lens_hidden"
        case .dismissed: return "lens_dismissed"
        case .cardsOff: return "cards_off"
        case .idle, .starting, .available: return "lens_" + name(a)
        }
    }

    /// s1025 r3 (T6 logging): seconds from `since` to `now` in tenths for the probe log (null when unknown).
    private static func tenths(since: Double?, now: Double) -> JSONValue {
        guard let since else { return .null }
        return .double(((now - since) * 10).rounded() / 10)
    }

    private func cardBookkeeping(old: VoiceState, new: VoiceState, speechEndedAt: Double?, now t: Double) {
        guard let slot = snapshot.card else { return }
        if new == .speaking, old != .speaking {
            // New topic, no card: the old card clears when the new answer's audio starts (§9.1). The
            // rule runs on the HELD Speaking entry (C's speaking hold), so a pause inside an answer
            // cannot re-run it. Barge-in alone never clears it; a card-only response's own speech
            // never clears it; side talk never clears it (addressed turns only, STABILITY_SPEC §3.3).
            if !slot.pinned, heardSinceCard {
                // Patch M2 V12 (I-C1): an unheard or young card is not wiped by the next answer; it is kept.
                let quiet = cardQuietSecondsNow(t)
                if CardRetention.shouldClear(heard: seen.heard, onScreenNonSpeech: quiet, reason: "new_topic") {
                    clearCard(reason: "new_topic", keepAsLast: nil, refreshNow: false)
                } else {
                    demoteCard(reason: "new_topic", quiet: quiet)
                }
                return
            }
            cardSpeechEndedAt = nil
        }
        if old == .speaking, new != .speaking {
            if let e = speechEndedAt, abs(e - t) < 600 { cardSpeechEndedAt = e } else { cardSpeechEndedAt = t }
        }
        if case .hearing = new, old != .hearing { heardSinceCard = true }
        if case .looking = new {
            // The Looking card owns the lens while the camera runs; the answer (or nothing) follows
            // it, never the card that was up before the ask (vision spec §9.3 step 9).
            if case .looking = old {} else {
                clearCard(reason: "looking", keepAsLast: nil, refreshNow: false)
                return
            }
        }
    }

    private func rescheduleCardTimer() {
        cardTimer?.cancel()
        cardTimer = nil
        cardDeadlineAt = nil
        guard let slot = snapshot.card else { return }
        let deadline: Double?
        if slot.pinned && slot.fixedDeadline == nil {
            deadline = LensFrameDeriver.pinnedDeadline(slot: slot, lastInputAt: cardLastInputAt)
        } else {
            deadline = LensFrameDeriver.cardDeadline(slot: slot, speechEndedAt: cardSpeechEndedAt,
                                                     words: LensFrameDeriver.wordCount(slot.card.content),
                                                     scale: settings.cardTime, undo: settings.undoWindow,
                                                     untilTopicChange: settings.cardsUntilTopicChange)
        }
        cardDeadlineAt = slot.pinned ? nil : deadline
        guard let deadline else { return }
        let id = slot.card.id
        let pinned = slot.pinned && slot.fixedDeadline == nil
        cardTimer = schedule(at: deadline) { c in
            guard c.snapshot.card?.card.id == id else { return }
            // On expiry send the current STATE frame; never clearDisplay while a voice session exists (§9.1).
            c.clearCard(reason: pinned ? "pinned_expired" : "ttl", keepAsLast: pinned ? false : nil)
        }
    }

    private func clearCard(reason: String, keepAsLast: Bool?, refreshNow: Bool = true) {
        guard let slot = snapshot.card else { return }
        // s1025 r3 (T6): a kept card never reached the lens: whatever clears it (a newer card, a new topic, Looking, Done,
        // Hide, its timer) drops it as a failed send is dropped, never as Last card, never with `cardCleared`.
        if isSlowCard(slot.card.id) {
            dropSlowCard(why: reason, refreshNow: refreshNow)
            return
        }
        // Patch M4 (SPEC §3.7): Last card ("show that again") never brings back speech or points. Wave 2 capture: nor a
        // capture card (`LensMemoryGate.mayKeep`).
        let keep = (keepAsLast ?? Self.offersLastCard(slot.card)) && LensMemoryGate.mayRemember(slot.origin)
            && LensMemoryGate.mayKeep(slot.card.content)
        if keep {
            lastCard = SavedCard(slot: slot, pages: pages, signature: cardSignature, checklistDone: checklistDone)
            let t = now()
            snapshot.lastCardClearedAt = t
            lastCardAvailable = true
            lastCardTimer?.cancel()
            lastCardTimer = schedule(at: t + LensTiming.lastCardOffer) { c in
                // Left to dim: the STANDBY frame is not re-sent just to drop [Last card] (§4.1).
                c.lastCardAvailable = false
                c.lastCard = nil
            }
        }
        eventContinuation.yield(.cardCleared(frameId: slot.card.id, reason: reason))
        log.log("lens_card_cleared", data: ["frame_id": .string(slot.card.id), "kind": .string(slot.card.kindName),
                                            "reason": .string(reason), "last_card": .bool(keep)])
        dropSlot()
        updateKeepAlive()
        if refreshNow { refresh(reason: "card_\(reason)") }
    }

    private func emitCardChanged(_ reason: String) {
        guard let id = snapshot.card?.card.id else { return }
        eventContinuation.yield(.cardChanged(frameId: id, reason: reason))
    }

    private func dropSlot() {
        snapshot.card = nil
        cardInstalledAt = nil
        endSlowCard()   // s1025 r3 (T6): a kept card is only ever the installed one
        cardTaskId = nil
        seen.clear()
        pages = []
        cardSignature = nil
        cardSentWall = nil
        cardSpeechEndedAt = nil
        heardSinceCard = false
        checklistDone = 0
        cardTimer?.cancel()
        cardTimer = nil
        cardDeadlineAt = nil
        staleness.clear()
        stalenessTimer?.cancel()
        stalenessTimer = nil
    }

    // MARK: Internals: actions and paging (§3.5, §6.2)

    private func handleTap(_ tap: LensActionTap) {
        // A20 pinch grace: a pinch within 0.7 s of a state change acts on the PREVIOUS frame's primary
        // (the wearer reacted to what was there: Pause vs Stop). Only between the voice controls, and
        // only when the pinch landed on the new frame's primary (where focus lands after a send).
        // Never across a memo (REC) frame: Stop there must stop the recording (review fix).
        if let previous = previousShown, let changedAt = shownChangedAt,
           let current = display.currentFrame, current.id == tap.frameId,
           let before = PinchGrace.redirect(previous: previous.rail, current: current.rail,
                                            tapped: tap.action, sinceChange: now() - changedAt) {
            handleAction(before, frameId: previous.id, source: .lens, grace: true)
            return
        }
        // Wave 2 cloud bridge (P8a; crits B3, B14): a decision card's button counts only on the frame the lens shows
        // now, at least its arm delay after the transmit that put it there, and once per card. Wave 2 capture C6: the same
        // for a capture card's Add and picks (its second Add would be a second write).
        let verdict = decisionGuard.verdict(for: tap.action, frameId: tap.frameId, now: now(), sinceSendMs: tap.sinceSendMs)
        if verdict != .unguarded {
            let why: String?
            switch verdict {
            case .early: why = "early"
            case .notOnLens: why = "stale"
            case .accepted where display.currentFrame?.id != tap.frameId: why = "stale"   // cleared, lost or stopped since
            case .accepted where decidedFrames.contains(tap.frameId): why = "duplicate"
            case .accepted, .unguarded: why = nil
            }
            if let why, tap.frameId.hasPrefix(CaptureCard.idPrefix) {
                // Wave 2 capture C6: a capture card's dropped pinch is a `lens_action` with its guard code: the guard's own
                // (decision_early, decision_not_on_lens), or decision_stale / decision_duplicate for the two drops here.
                var data: [String: JSONValue] = ["action": .string(tap.action.rawValue), "frame_id": .string(tap.frameId),
                                                 "source": .string(ActionSource.lens.rawValue),
                                                 "guarded": .string(verdict.logReason ?? "decision_" + why)]
                if let ms = verdict.sinceMs { data["since_ms"] = .int(ms) }
                log.log("lens_action", data: data)
                return
            }
            if let why {
                var data: [String: JSONValue] = ["why": .string(why), "action": .string(tap.action.rawValue),
                                                 "frame_id": .string(tap.frameId)]
                if let ms = verdict.sinceMs { data["since_card_ms"] = .int(ms) }
                log.log("hands_pinch_ignored", data: data)
                return
            }
            decidedFrames.append(tap.frameId)
            if decidedFrames.count > 8 { decidedFrames.removeFirst(decidedFrames.count - 8) }
        }
        handleAction(tap.action, frameId: tap.frameId, source: .lens)
    }

    private func handleAction(_ action: LensAction, frameId: String, source: ActionSource, grace: Bool = false) {
        let onCard = snapshot.card.map { $0.card.id == frameId } ?? false
        var data: [String: JSONValue] = ["action": .string(action.rawValue), "frame_id": .string(frameId),
                                         "source": .string(source.rawValue), "on_card": .bool(onCard)]
        if grace { data["grace"] = true }
        log.log("lens_action", data: data)
        if LensRuler.page(of: frameId) != nil && action == .done || LensV2Sample.isSample(frameId)
            || LensPictureSizeProbe.isProbeFrame(frameId) {
            Task { @MainActor [weak self] in await self?.endRuler() }
            return
        }
        switch action {
        case .done where onCard:
            clearCard(reason: "done", keepAsLast: nil)
        case .hide where onCard:
            clearCard(reason: "hide", keepAsLast: false)   // the work continues (§5.10)
        case .hide where frameId == LensFrames.workingCardId || (frameId == "state:working" && snapshot.work != nil):
            if settings.flagWorkSlot, let w = snapshot.work {
                // STABILITY_SPEC §3.1: Hide is sticky for THIS task; the rail stays (Working · Hide ·
                // Cancel) and the work continues.
                snapshot.work?.hidden = true
                log.log("lens_work", data: ["phase": "hidden", "task_id": .string(w.taskId), "lane": .string(w.lane.rawValue)])
            } else {
                // Old path: Hide on the derived working card lasts while WORKING lasts.
                snapshot.workingCardHidden = true
            }
            refresh(reason: "working_hidden")
        case .stop where onCard && snapshot.card?.expectSpeechUntil != nil && snapshot.voice.voice != .speaking:
            // STABILITY_SPEC §3.3 (T4): Stop on an `expectSpeech` card before any audio cancels the
            // pending reply (C routes `.stop` to `ToolRouter.cancelPendingDelivery`); the rail goes to
            // the resting rail at once.
            snapshot.card?.expectSpeechUntil = nil
            expectSpeechTimer?.cancel()
            expectSpeechTimer = nil
            localRelease = true
            refresh(reason: "expect_speech_stopped")
            localRelease = false
            forward(action, frameId: frameId, source: source)
        case .next where onCard, .more where onCard:
            advance(markDone: false)
        case .gotIt where onCard:
            advance(markDone: true)
        case .endList where onCard:
            clearCard(reason: "end_list", keepAsLast: false)
        case .notNow where onCard:
            // Declining only: the card clears and the conversation records the decline (§5.8).
            clearCard(reason: "not_now", keepAsLast: false)
            forward(action, frameId: frameId, source: source)
        case .sources:
            showSources(frameId: frameId, source: source)
        case .lastCard:
            log.log("lens_action_last_card", data: ["source": .string(source.rawValue)])
            Task { @MainActor [weak self] in _ = await self?.showAgain() }
        case .done, .hide, .next, .more, .gotIt, .endList, .notNow:
            if source == .lens, Self.isCardId(frameId) {
                // A click on a card that already left the lens: never acts on what is shown now.
                log.log("lens_action_stale", data: ["action": .string(action.rawValue), "frame_id": .string(frameId)])
            } else {
                forward(action, frameId: frameId, source: source)   // e.g. Done on OFFLINE
            }
        default:
            forward(action, frameId: frameId, source: source)
        }
    }

    private func forward(_ action: LensAction, frameId: String, source: ActionSource) {
        eventContinuation.yield(.action(action, frameId: frameId, source: source))
    }

    /// Next / More / Got it. A checklist past its last item shows "All N done" for 4 s (§5.5).
    private func advance(markDone: Bool) {
        guard let slot = snapshot.card else { return }
        let isChecklist: Bool = { if case .checklist = slot.card.content { return true }; return false }()
        if markDone && isChecklist { checklistDone += 1 }
        let next = slot.position + 1
        guard next < pages.count else {
            if isChecklist {
                let total = slot.total
                clearCard(reason: "list_done", keepAsLast: false, refreshNow: false)
                let done = LensFrames.checklistDone(id: Self.newId("a_"), total: total)
                if let content = done.content {
                    install(id: done.id, content: content, pages: [], restingRail: done.rail, pinned: false, signature: nil,
                            fixedDeadline: now() + LensTiming.checklistDoneCard)
                }
                refresh(reason: "list_done", cls: .content)
                emitCardChanged("list_done")
            } else {
                clearCard(reason: "finished", keepAsLast: false)
            }
            return
        }
        movePage(to: next, slot: slot)
    }

    private func movePage(to position: Int, slot: LensCardSlot) {
        var content = pages[position]
        if case .checklist(let current, let nextItem, _, let total) = content {
            content = .checklist(current: current, next: nextItem, done: min(checklistDone, total), total: total)
        }
        let rail = slot.restingRail
            ?? LensFrames.restingRail(for: content, hasSources: LensFrameDeriver.hasSourceProvenance(content))
        let t = now()
        snapshot.card = LensCardSlot(card: LensFrames.card(id: slot.card.id, content, rail: rail), sentAt: t,
                                     pinned: slot.pinned, position: position, total: slot.total, fixedDeadline: nil,
                                     restingRail: slot.restingRail)
        cardLastInputAt = t
        cardSpeechEndedAt = snapshot.voice.voice == .speaking ? nil : t
        heardSinceCard = false
        rescheduleCardTimer()
        updateKeepAlive()
        refresh(reason: "page", cls: .content)
        emitCardChanged(position < slot.position ? "page_back" : "page")
    }

    /// `[Sources]` / "where's that from?": the app builds the card from the resolved sources
    /// (registrable domains only, never cut mid-name, §5.7).
    private func showSources(frameId: String, source: ActionSource) {
        var seen = Set<String>()
        let domains = sources.map(\.domain).filter { d in
            guard !d.isEmpty, d.count <= LensBudget.iconLine, !seen.contains(d) else { return false }
            seen.insert(d)
            return true
        }
        guard !domains.isEmpty else {
            forward(.sources, frameId: frameId, source: source)
            return
        }
        let checked = Self.shortTime(sourcesCheckedAt ?? Date())
        let content = LensContent.sources(domains: Array(domains.prefix(LensBudget.maxRows)), checkedAt: checked)
        Task { @MainActor [weak self] in
            _ = await self?.presentAppCard(content, rail: LensRail(.listening, primary: .done))
        }
    }

    // MARK: Internals: sending

    /// Derives the frame the current state calls for and sends it through the repaint governor
    /// (STABILITY_SPEC §1.3). `force` = an explicit re-send (display `.started`, show again, session
    /// resumed): it bypasses the on-screen dedupe, never the in-flight / waiting merge (LensDisplay).
    private func refresh(reason: String, cls: FrameClass? = nil, force: Bool = false) {
        guard var frame = prepare(cls: cls, force: true) else {
            repaintTimer?.cancel()
            repaintTimer = nil
            pendingChange = nil
            return
        }
        guard settings.flagSteadyLens else {
            // Kill switch: the old send-on-every-change path (the LensDisplay identical merge stays).
            if !force, Self.sameLook(lastSubmitted, frame) { return }
            if cls == nil, LensFrameDeriver.isCosmeticChange(from: lastSubmitted, to: frame) { frame.cls = .cosmetic }
            submit(frame, meta: LensSendMeta(why: force ? "resend" : "content"), completion: nil)
            return
        }
        let t = now()
        let v = snapshot.voice
        let decision = governor.decide(next: frame, shown: display.currentFrame, inFlight: display.inFlightFrame,
                                       waiting: display.waitingFrame,
                                       asterAudio: v.voice == .speaking || v.speakingWithMicClosed,
                                       holdReleased: v.speakingReleased || localRelease, explicitResend: force, now: t,
                                       panelUrgent: panelUrgent(next: frame))
        switch decision {
        case .sendNow(let change):
            if let pending = pendingChange, pending == .railCosmetic, change != .railCosmetic {
                metricsSkip("cosmetic_short", frame)
            }
            repaintTimer?.cancel()
            repaintTimer = nil
            pendingChange = nil
            frame.cls = cls ?? change.frameClass
            let held = governor.takeHeldMs(now: t)
            lastDerived = frame
            submit(frame, meta: LensSendMeta(why: force ? "resend" : change.why, heldMs: held), completion: nil)
            return
        case .sendAt(let at, let change):
            if let pending = pendingChange, pending != change {
                metricsSkip(pending == .railCosmetic ? "cosmetic_short" : "coalesced", frame)
            }
            pendingChange = change
            repaintTimer?.cancel()
            repaintTimer = schedule(at: at + 0.005) { c in
                c.repaintTimer = nil
                c.refresh(reason: "governor")
            }
            lastDerived = frame
            return
        case .skip(let why):
            if let pending = pendingChange {
                metricsSkip(pending == .railCosmetic ? "cosmetic_short" : "coalesced", frame)
            }
            repaintTimer?.cancel()
            repaintTimer = nil
            pendingChange = nil
            // Logged and counted only when the derived frame changed since the last decision (a state
            // change that ends on the same look), not for every unrelated push.
            if !LensRepaintGovernor.sameLook(lastDerived, frame) {
                log.log("lens_send_skipped", data: ["frame_id": .string(frame.id), "why": .string(why), "reason": .string(reason)])
                metrics.noteSkip(why)
            }
        }
        lastDerived = frame
    }

    private func metricsSkip(_ why: String, _ frame: LensFrame) {
        log.log("lens_send_skipped", data: ["frame_id": .string(frame.id), "why": .string(why)])
        metrics.noteSkip(why)
    }

    private func sendNow(reason: String, cls: FrameClass?) async -> (frameId: String, result: LensSendResult)? {
        guard var frame = prepare(cls: cls, force: true) else { return nil }
        // Cards are `content` and go at once; their completion never waits on the governor timer.
        repaintTimer?.cancel()
        repaintTimer = nil
        pendingChange = nil
        if frame.cls == .cosmetic, cls == nil { frame.cls = .content }
        let held = governor.takeHeldMs(now: now())
        let submitted = Date()
        let result = await withCheckedContinuation { (c: CheckedContinuation<LensSendResult, Never>) in
            submit(frame, meta: LensSendMeta(why: "content", heldMs: held)) { c.resume(returning: $0) }
        }
        // Patch M4 review fix: the measured transport time (the picture p50 step-down reads it via LensToolResult).
        lastSendSeconds = Date().timeIntervalSince(submitted)
        return (frame.id, result)
    }

    private func prepare(cls: FrameClass?, force: Bool) -> LensFrame? {
        snapshot.availability = availability
        snapshot.lensPosition = settings.lensPosition
        // Patch M4 review fix: picture views are rendered at the composer's exact (lifted) box height.
        if pictureLift != settings.lensPosition.lift {
            pictureLift = settings.lensPosition.lift
            PictureLookup.shared.lensLift = settings.lensPosition.lift
        }
        snapshot.now = now()
        snapshot.workSlotEnabled = settings.flagWorkSlot
        snapshot.cardsUntilTopicChange = settings.cardsUntilTopicChange
        snapshot.recordOffered = settings.voiceMemos
        snapshot.taskBoardEnabled = settings.flagTaskBoard
        guard var frame = LensFrameDeriver.frame(for: snapshot) else { return nil }
        // Patch M4 review fix: a refused picture command's note ("When you stop") on the current frame, for a moment.
        if let flash = flashedNote, now() < flash.until, flash.cardId == snapshot.card?.card.id {
            frame.note = flash.note
        }
        // The banner is up for this task: talking now only changes its rail (STABILITY_SPEC §3.1).
        if frame.id == LensFrames.workingCardId, case .working? = frame.content, snapshot.work?.bannerShown == false {
            snapshot.work?.bannerShown = true
            if let w = snapshot.work {
                log.log("lens_work", data: ["phase": "shown", "task_id": .string(w.taskId), "lane": .string(w.lane.rawValue)])
            }
        }
        // P1 contract: the cached rail-width decision, then the §2.4 height fit (drop order 0-5).
        frame = railCache.apply(frame)
        if settings.flagLensV2, let v2 = composeV2(frame) {
            // Lens v2: the v2 layout replaces the v1 plate; its own fitter did the drop order (spec §5.4).
            frame.v2 = v2
        } else {
            let fit = HeightEstimator.fit(frame)
            frame = fit.frame
            noteSendDrops(frame, dropped: fit.dropped)
            noteTextCuts(frame)
        }
        if let cls {
            frame.cls = cls
        } else if !settings.flagSteadyLens, LensFrameDeriver.isCosmeticChange(from: lastSubmitted, to: frame) {
            frame.cls = .cosmetic
        }
        if !force, Self.sameLook(lastSubmitted, frame) { return nil }
        return frame
    }

    /// `lens_text_cut {frame_id, field, from_len, to_len}` once per frame and field (STABILITY_SPEC §4.5).
    private func noteTextCuts(_ frame: LensFrame) {
        guard let content = frame.content else { return }
        let cuts = LensPlateLayout.layout(for: content).cuts
        for cut in cuts {
            let key = frame.id + "|" + cut.field
            guard !loggedCuts.contains(key) else { continue }
            if loggedCuts.count > 128 { loggedCuts.removeAll() }
            loggedCuts.insert(key)
            log.log("lens_text_cut", data: ["frame_id": .string(frame.id), "field": .string(cut.field),
                                            "from_len": .int(cut.fromLength), "to_len": .int(cut.toLength)])
            metrics.noteCut()
        }
    }

    /// Keeps the content fields the send-time fit dropped for the card's tool result, and logs
    /// the §3.4 step 6 `card_overflow` prompt-regression metric once per card and drop set.
    /// Note rows (route note, caption) are the app's, not the model's: not reported.
    private func noteSendDrops(_ frame: LensFrame, dropped: [String]) {
        guard frame.content != nil, Self.isCardId(frame.id) else { return }
        let content = dropped.filter { $0 != "note" && $0 != "caption" }
        guard !content.isEmpty else { return }
        var known = sendDrops[frame.id] ?? []
        for path in content where !known.contains(path) { known.append(path) }
        if sendDrops.count > 16, sendDrops[frame.id] == nil { sendDrops.removeAll() }
        sendDrops[frame.id] = known
        let key = frame.id + "|" + content.joined(separator: ",")
        guard !loggedOverflow.contains(key) else { return }
        if loggedOverflow.count > 64 { loggedOverflow.removeAll() }
        loggedOverflow.insert(key)
        log.log("card_overflow", data: ["frame_id": .string(frame.id), "stage": "send",
                                        "kind": .string(frame.content?.kindName ?? ""),
                                        "dropped": .array(content.map { .string($0) })])
    }

    /// Build B (STABILITY_SPEC panel rule): a panel change the wearer caused goes at once: a task line
    /// leaving because it was cancelled (the wearer's own act must look done). Memo start / stop is the
    /// recording frame's mic truth and never waits.
    private func panelUrgent(next: LensFrame) -> Bool {
        guard case .activity(let newLines)? = next.content else { return false }
        let shown = display.waitingFrame ?? display.inFlightFrame ?? display.currentFrame
        guard case .activity(let oldLines)? = shown?.content else { return false }
        let remaining = Set(newLines.map(\.taskId))
        let cancelled = Set(snapshot.voice.tasks.filter { if case .cancelled = $0.state { return true }; return false }.map(\.id))
        return oldLines.contains { !remaining.contains($0.taskId) && cancelled.contains($0.taskId) }
    }

    private func submit(_ frame: LensFrame, meta: LensSendMeta = .unspecified, completion: ((LensSendResult) -> Void)?) {
        lastSubmitted = frame
        if submittedAt.count > 32 { submittedAt.removeAll() }
        submittedAt[frame.id] = now()
        if case .activity? = frame.content { governor.notePanelSent(at: now()) }
        governor.noteSent(at: now())
        display.enqueue(frame, meta: meta) { [weak self] result in
            self?.handleResult(frame, result)
            completion?(result)
        }
    }

    private func handleResult(_ frame: LensFrame, _ result: LensSendResult) {
        if result.ok, let v2 = frame.v2, LensDaySummary.shown(in: v2) {
            // Patch M5: the day summary reached the lens; not again today (a failed send leaves it due).
            daySummaryGate.markSent(now: Date(), zone: .current)
            if let data = try? JSONEncoder().encode(daySummaryGate) {
                UserDefaults.standard.set(data, forKey: Self.daySummaryGateKey)
            }
        }
        if result.ok {
            mirror = Self.isPairingFrame(frame) ? nil : LensMirror(frame: frame, sentAt: Date(), ok: true)
            // s1025 r2 (item 3): the card slot reached the lens (card_send_ok): the model's context may name it now.
            if let slot = snapshot.card, slot.card.id == frame.id, ackedCardId != frame.id {
                // s1025 r3 (T6): a kept card's resend landed: named only inside its grace (`card_late_ok`).
                if let kept = slowCard, kept.id == frame.id {
                    cardArrivedLate(kept)
                } else {
                    ackedCardId = frame.id
                }
            }
            // Wave 2 cloud bridge (P8a, crit B3): every frame the display took re-arms the decision guard (the Debug
            // stand-in display reports no transmit record, so this covers it too).
            decisionGuard.noteTransmit(frame, at: now())
            if sendHealth.consecutiveTimeouts > 0 {
                // s1025 r3 (T6 logging): `slow_s`, how long the lens stayed slow after the streak's first timeout.
                log.log("lens_slow", data: ["phase": "recovered", "timeouts": .int(sendHealth.consecutiveTimeouts),
                                            "slow_s": Self.tenths(since: sendHealth.streakStartedAt, now: now())])
            }
            sendHealth.noteSuccess()
            displayBackoff.reset()
            return
        }
        if result.isPolicyOutcome {
            if result.error == LensDisplay.heldBack, lastSubmitted == frame { lastSubmitted = display.currentFrame }
            return
        }
        if lastSubmitted == frame { lastSubmitted = nil }
        let error = result.error ?? ""
        if error.hasPrefix("display_not_started") || error == "not_attached" || error == "detached"
            || error == "display_stopped" {
            return   // lifecycle events decide availability
        }
        // Patch A1: a timeout on a started display is slow, not lost (LensSendHealth).
        switch sendHealth.noteFailure(error: error, displayStarted: display.state == .started, now: now()) {
        case .slow(let consecutive):
            // s1025 r3 (T6 logging, to pin the glasses-side cause next time; counts, booleans and state names only): how
            // long the lens had been available, the mic and voice state, whether a frame waits behind this one, its kind.
            log.log("lens_slow", data: ["phase": "timeout", "consecutive": .int(consecutive), "frame_id": .string(frame.id),
                                        "since_available_s": Self.tenths(since: availableSince, now: now()),
                                        "mic_open": .bool(snapshot.voice.voice.micOpen),
                                        "voice": .string(snapshot.voice.voice.logName),
                                        "waiting": .bool(display.waitingFrame != nil), "kind": .string(frame.kindName)])
            // s1025 r3 (T6): the installed card's send timed out: kept inside its grace; the resend below carries it.
            cardSendTimedOut(frame.id)
            // The frame did not land: re-derive (latest wins; one frame at a time on the slow link).
            refresh(reason: "slow_resend")
        case .lost(let cause, let announce):
            // s1025 r3 (T6): a send of the kept card failed another way: it goes now (any other loss takes it with the lens).
            if isSlowCard(frame.id), !(LensSendHealth.isTimeout(error) && display.state == .started) {
                dropSlowCard(why: "not_timeout", refreshNow: false)
            }
            // send threw: LENS LOST, voice continues, reconnect with backoff (§4.4).
            displayLost(.lensOff, cause: cause, announce: announce)
        }
    }

    /// A frame reached the SDK: metrics (§6.2), the pinch-grace reference (A20) and the decision guard (P8a: any frame,
    /// setup frames included, so a frame that replaced a decision card disarms it).
    private func handleTransmit(_ record: LensTransmitRecord) {
        decisionGuard.noteTransmit(record.frame, at: record.completedAt)
        if let current = mirror?.frame, current.id != record.frame.id || current.rail?.primary != record.frame.rail?.primary {
            previousShown = current
            shownChangedAt = record.completedAt
        } else if mirror == nil {
            previousShown = nil
            shownChangedAt = record.completedAt
        }
        guard LensRuler.page(of: record.frame.id) == nil, !LensV2Sample.isSample(record.frame.id),
              !LensPictureSizeProbe.isProbeFrame(record.frame.id), !Self.isPairingFrame(record.frame) else { return }
        metrics.noteSend(LensMetricsFrame(record.frame), why: record.meta.why, at: record.completedAt,
                         replacedOnScreenMs: record.replacedOnScreenMs)
        notePictureSend(record)
        appendTextLog(record)
    }

    // MARK: Patch M4: picture send cost and the lens text log

    /// SPEC §4.2 rule 2: every image send of a picture view is counted, whatever caused it.
    private func notePictureSend(_ record: LensTransmitRecord) {
        let ms = submittedAt[record.frame.id].map { max(0, record.completedAt - $0) * 1000 }
        guard let send = pictureSends.noteTransmit(record.frame, why: record.meta.why, ms: ms) else { return }
        let image = LensTextLog.image(of: record.frame.content)
        var data: [String: JSONValue] = ["frame_id": .string(record.frame.id), "level": .string(send.view.level),
                                         "index": .int(send.view.index), "of": .int(send.view.of),
                                         "image_sends": .int(send.imageSends), "why": .string(send.why)]
        if let image { data["px"] = .array([.int(image.width), .int(image.height)]) }
        if let image, let bytes = Self.imageBytes(image.key) { data["bytes"] = .int(bytes) }
        if let ms { data["ms"] = .double((ms * 10).rounded() / 10) }
        if send.overTarget { data["over_target"] = true }
        if pictureSends.suggestsStepDown { data["p50_over"] = true }
        log.log("picture_view", data: data)
    }

    private static func imageBytes(_ key: String) -> Int? {
        PictureLookup.shared.jpeg(forKey: key)?.count ?? LensImageStore.shared.jpeg(forKey: key)?.count
            ?? LensPictureSizeBitmaps.shared.bytes(forKey: key)
    }

    /// The rolling p50 of the last image sends is over 1.5 s (SPEC §4.3.1): owner V steps the picture size down.
    var pictureSendsSuggestStepDown: Bool { pictureSends.suggestsStepDown }

    /// SPEC §7: one entry per content send (identical re-sends of the same frame are not repeated).
    private func appendTextLog(_ record: LensTransmitRecord) {
        guard settings.lensTextLog, let log = lensTextLog() else { return }
        let strings = LensTextLog.visibleStrings(record.frame)
        let digest = strings.hashValue
        if let fence = textLogFence {
            if now() >= fence.until {
                textLogFence = nil
            } else if fence.marks.contains(TextLogMark(frameId: record.frame.id, digest: digest)) {
                return   // what was on the lens, or on its way, when Forget everything ran
            }
        }
        if let last = lastTextLogged, last.frameId == record.frame.id, last.digest == digest { return }
        lastTextLogged = (record.frame.id, digest)
        let image = LensTextLog.image(of: record.frame.content)
        let entry = LensTextLogEntry(wall: Date(), frameId: record.frame.id, kind: record.frame.kindName,
                                     screen: record.frame.v2?.screen, origin: textLogOrigin(record.frame), strings: strings,
                                     imagePx: image.map { [$0.width, $0.height] }, imageBytes: image.flatMap { Self.imageBytes($0.key) },
                                     why: record.meta.why)
        log.append(entry)
    }

    private func textLogOrigin(_ frame: LensFrame) -> LensOrigin {
        if let slot = snapshot.card, slot.card.id == frame.id { return slot.origin }
        switch frame.content {
        case .problem?: return .problem
        case .working?, .looking?: return .tool
        case .picture?, .pictureView?: return .picture
        case .some(let c): return Self.defaultOrigin(c)
        case nil: return frame.v2?.screen == "captions" ? .speech : .dashboard
        }
    }

    /// The log, created on first use with the key derived from the memory master key (Keychain). nil when the
    /// Keychain is not readable yet (before first unlock): nothing is written in the clear.
    private func lensTextLog() -> LensTextLog? {
        if let textLog { return textLog }
        if let at = textLogRetryAt, now() < at { return nil }
        guard let dir = textLogDirectory else { return nil }
        guard let master = try? textLogMasterKey() else {
            textLogRetryAt = now() + 60
            log.log("lens_text_log", data: ["phase": "unavailable"])
            return nil
        }
        textLogRetryAt = nil
        let made = LensTextLog(directory: dir, key: LensTextLog.deriveKey(masterKey: master), enabled: settings.lensTextLog)
        textLog = made
        return made
    }

    /// Diagnostics › Export lens text log: plain JSONL in a temporary file (nil when the log is empty or unreadable).
    func lensTextLogExportURL() -> URL? {
        textLogRetryAt = nil
        return lensTextLog()?.exportURL(temporaryDirectory: textLogExportDirectory)
    }

    /// Developer › Lens text log › Delete. The files go by name, without the key (`deleteTextLogFiles`).
    func deleteLensTextLog() {
        textLogRetryAt = nil
        deleteTextLogFiles()
        lastTextLogged = nil
    }

    /// Forget everything (`vault.onWipe`, wired in AppModel+M5): the lens text log goes at once, every day's file, not at the
    /// next launch. The files go by name, without the key, so they go even while the Keychain cannot be read. The log object
    /// goes too: its key came from the master key the wipe destroys, so the next entry is sealed under the new one. The
    /// controller keeps no copy of the words it logged (a hash of the last entry's strings), and that hash stays, so the
    /// card on the lens at this moment is not written into the new log by an identical re-send.
    /// Memory off (`MemoryVault.lockDown`) leaves the log alone: it is the lens's developer log, with its own switch and
    /// Delete, written with Memory on or off, and Memory off locks every store without deleting any.
    /// Wipe fixes (audit): the lens's own lists go too. The memory engine's cards come in as tool results (a timetable
    /// answer, a memo, a recalled line), so Recent (which lives for the whole run) and the resting Last answer, Last card
    /// ("show that again") and the Kept row could hold its words; the lens is derived again without them.
    /// Wipe fixes (the skeptic's should-fix): so does the card on the lens now. Left up, its words went back to the model in
    /// "Lens shows" (the wipe's own context resend, AppModel+M5) and into the new log at every repaint, until its timer. The
    /// lens cannot tell every card's source (the memory engine's answer, a memo, a card the model made from a recalled note,
    /// a leave card for a class), so every card goes (not kept as Last card), and the frames on the lens or on their way to
    /// it are fenced out of the new log. Only the machine's decision card stays: its words are the machine's, never
    /// memory's, and it waits for his pinch until its own expiry.
    func forgetEverything() {
        fenceTextLog()
        deleteTextLogFiles()
        textLog = nil
        textLogRetryAt = nil
        log.log("lens_text_log", data: ["phase": "forgotten"])
        if let slot = snapshot.card, slot.origin != .machine {
            clearCard(reason: "forget_everything", keepAsLast: false, refreshNow: false)
        }
        // Wipe fixes (the skeptic's should-fix): the lens's projection of the notes in use (the validator's
        // `context.memory`: each note's exact text, sealed values included) goes too; the next refresh gives the new one.
        memory = []
        recentBook.clear()
        lastCard = nil
        lastCardAvailable = false
        snapshot.lastCardClearedAt = nil
        lastCardTimer?.cancel()
        lastCardTimer = nil
        kept = nil
        keptAt = nil
        keptTimer?.cancel()
        keptTimer = nil
        keptRowUntil = nil
        keptRowTimer?.cancel()
        keptRowTimer = nil
        lastAnswerTimer?.cancel()
        lastAnswerTimer = nil
        lastAnswerStaleAt = nil
        refresh(reason: "forget_everything")
    }

    /// Wipe fixes (the skeptic's should-fix): the frames on the lens and on their way to it now (shown, last submitted, in
    /// flight, waiting), by id and a hash of their strings, for `textLogFenceSeconds`.
    private func fenceTextLog() {
        let frames = [mirror?.frame, lastSubmitted, display.inFlightFrame, display.waitingFrame].compactMap { $0 }
        let marks = Set(frames.map { TextLogMark(frameId: $0.id, digest: LensTextLog.visibleStrings($0).hashValue) })
        textLogFence = marks.isEmpty ? nil : (marks, now() + Self.textLogFenceSeconds)
    }

    /// The log's files in its folder, without opening the log (no key), and its plain exports in the temporary folder.
    private func deleteTextLogFiles() {
        textLog?.deleteAll()
        if let dir = textLogDirectory { LensTextLog.deleteAll(in: dir) }
        LensTextLog.deleteExports(in: textLogExportDirectory)
    }

    /// The origin of an app card nobody named (SPEC §3.1 rule 1).
    static func defaultOrigin(_ content: LensContent) -> LensOrigin { LensMemoryGate.defaultOrigin(content) }

    // MARK: Patch M4: refusal notes (SPEC §4.4)

    /// Patch M4 review fix (SPEC §4.4, line 377): "bigger" / "zoom in" while Moving is refused; the wearer sees why.
    /// The note goes on the current card frame for `seconds` (one send) and the frame then comes back without it (one
    /// send). Once per card. Returns false when nothing was shown (no card, or already shown on this card).
    @discardableResult
    func flashCardNote(_ text: String, seconds: Double = 2.5) -> Bool {
        guard let id = snapshot.card?.card.id, !flashedCardIds.contains(id) else { return false }
        flashedCardIds.insert(id)
        if flashedCardIds.count > 32 { flashedCardIds.removeAll() }
        let until = now() + seconds
        flashedNote = (LensNote(.iCircle, LensText.cutAtWord(text, limit: LensBudget.meta).text, channel: .status), id, until)
        refresh(reason: "flash_note", force: true)
        flashTimer?.cancel()
        flashTimer = schedule(at: until + 0.01) { c in
            c.flashTimer = nil
            guard c.flashedNote?.cardId == id else { return }
            c.flashedNote = nil
            if c.snapshot.card?.card.id == id { c.refresh(reason: "flash_note_end", force: true) }
        }
        log.log("lens_note_flash", data: ["frame_id": .string(id), "seconds": .double(seconds)])
        return true
    }

    // MARK: Patch M4: staleness (SPEC §3.1 rule 3)

    /// Patch M4 review fix (SPEC §3.1 rule 3, acceptance test 7): an addressed wearer turn ended. A turn whose tool call
    /// or `points` card has a different subject from the card, or any turn once the card is 60 s old, gives way to the
    /// dashboard (one send), unless the turn put up its own visual. Pinned and zoom cards stay unless the subject
    /// changed. Logs `lens_stale {on: "topic" | "turn"}`.
    func wearerTurnEnded(subject: String?, hadVisual: Bool) {
        guard let slot = snapshot.card else { return }
        let id = slot.card.id
        let changed = LensStaleness.topicChanged(from: staleness.subject, to: subject)
        guard staleness.turnEnded(cardId: id, now: now(), subject: subject, hadVisual: hadVisual) == .dashboard else { return }
        log.log("lens_stale", data: ["frame_id": .string(id), "kind": .string(slot.card.kindName),
                                     "on": .string(changed ? "topic" : "turn")])
        clearCard(reason: changed ? "stale_topic" : "stale", keepAsLast: nil)
    }

    private func scheduleStaleness() {
        stalenessTimer?.cancel()
        stalenessTimer = nil
        guard let id = snapshot.card?.card.id, let at = staleness.expiresAt else { return }
        stalenessTimer = schedule(at: at + 0.01) { c in
            c.stalenessTimer = nil
            guard c.snapshot.card?.card.id == id, c.staleness.expire(cardId: id, now: c.now()) else { return }
            c.log.log("lens_stale", data: ["frame_id": .string(id), "kind": .string(c.snapshot.card?.card.kindName ?? ""),
                                           "on": "expiry"])
            // One dashboard send: the resting frame the state calls for (the governor sends card -> state at once).
            c.clearCard(reason: "stale", keepAsLast: nil)
        }
    }

    /// Patch M4 review fix (SPEC §3.1 rule 3): a resting frame showing "Last answer · hh:mm" is recomposed once when
    /// that answer turns 60 s old, so it never sits on the lens (or comes back on wake) as an old fact. A newer answer
    /// moves the deadline (the timer is replaced); the refresh goes through the governor at the ambient class.
    private func scheduleLastAnswerStale(_ v2: LV2Frame, _ c: LensV2Context) {
        guard let expiry = LensV2Composer.lastAnswerExpiry(v2, c) else { return }
        guard lastAnswerStaleAt != expiry else { return }
        lastAnswerStaleAt = expiry
        lastAnswerTimer?.cancel()
        let at = now() + max(0, expiry.timeIntervalSince(c.wallNow)) + 0.05
        lastAnswerTimer = schedule(at: at) { c in
            c.lastAnswerTimer = nil
            c.log.log("lens_stale", data: ["on": "last_answer"])
            c.refresh(reason: "last_answer_stale")
        }
    }

    private func startMetrics() {
        metrics.start(at: now())
        metricsTask?.cancel()
        metricsTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(LensTiming.metricsWindow * 1_000_000_000))
                guard let self, !Task.isCancelled, self.conversationActive else { return }
                self.logMetrics(self.metrics.closeWindow(at: self.now()), cumulative: false)
            }
        }
    }

    private func endMetrics() {
        metricsTask?.cancel()
        metricsTask = nil
        let t = now()
        let window = metrics.closeWindow(at: t)
        if window.sends > 0 || window.skippedIdentical > 0 { logMetrics(window, cumulative: false) }
        logMetrics(metrics.cumulative(at: t), cumulative: true)
    }

    private func logMetrics(_ w: LensMetricsWindow, cumulative: Bool) {
        var data: [String: JSONValue] = [:]
        for (k, v) in w.fields(cumulative: cumulative) {
            if k == "cumulative" { data[k] = .bool(cumulative); continue }
            data[k] = v.map { .double($0) } ?? .null
        }
        log.log("lens_metrics", data: data)
    }

    /// While a memo records the REC note's time moves in `LensTiming.recNoteStep` (1 s) steps on the
    /// rail-only REC frame: one REC-note-only repaint per step (`LensChange.recTick`); over a card the
    /// note moves in 5 s steps and the other ticks derive an identical frame (skipped) [HW H4].
    private func updateMemoTimer() {
        guard let memo = snapshot.voice.memo else {
            memoTimer?.cancel()
            memoTimer = nil
            memoTimerSince = nil
            return
        }
        guard memoTimer == nil || memoTimerSince != memo.since else { return }
        memoTimer?.cancel()
        let since = memo.since
        memoTimerSince = since
        memoTimer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let elapsed = self.now() - since
                let step = LensTiming.recNoteStep
                let next = (elapsed / step).rounded(.down) * step + step
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, next - elapsed + 0.01) * 1_000_000_000))
                guard !Task.isCancelled, self.snapshot.voice.memo?.since == since else { return }
                self.refresh(reason: "memo_tick")
            }
        }
    }

    /// The width table from the settings (STABILITY_SPEC §4.6): a saved calibration, else conservative,
    /// else v0. A different table makes a new rail cache, so every rail is decided again.
    private func applyWidthTable() {
        let table = LensWidthTable.active(useConservative: settings.useConservativeWidths, calibration: settings.lensCalibration)
        guard table != LensWidthTable.current || railCache.version != table.version else { return }
        LensWidthTable.current = table
        railCache = RailWidthCache(widths: table)
        log.log("lens_width_table", data: ["version": .string(table.version), "margin": .double(table.margin)])
    }

    // MARK: Internals: timers and keep-alive

    private func now() -> Double { Double(ProbeClock.monoNs()) / 1_000_000_000 }

    private func schedule(at deadline: Double, _ action: @escaping @MainActor (LensController) -> Void) -> Task<Void, Never> {
        let delay = max(0, deadline - now())
        return Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            action(self)
        }
    }

    private func scheduleChipExpiry() {
        chipTimer?.cancel()
        guard let until = snapshot.chipUntil else { return }
        chipTimer = schedule(at: until + 0.01) { c in c.refresh(reason: "chip_expired") }
    }

    /// Keep-alive repaint (§9.3): every 15 s while the mic is open and no card is up (or a
    /// pinned card for at most 2 min), only if H4 showed send() resets the dim timer and the
    /// glasses battery is above 15 % [HW H4, H13].
    private func updateKeepAlive() {
        guard keepAliveAllowedNow() else {
            keepAliveTask?.cancel()
            keepAliveTask = nil
            return
        }
        guard keepAliveTask == nil else { return }
        keepAliveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(LensTiming.keepAlive * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                guard self.keepAliveAllowedNow() else {
                    self.keepAliveTask = nil
                    return
                }
                self.refresh(reason: "keep_alive", force: true)
            }
        }
    }

    private func keepAliveAllowedNow() -> Bool {
        guard conversationActive, availability == .available || availability == .cardsOff else { return false }
        // F2-4: a live or warm conversation (paused / standby) keeps the lens awake too; F2-6: an unpinned card is
        // kept awake until its own deadline.
        return LensSendPolicy.keepAliveAllowed(settingOn: settings.keepMicIndicatorVisible, h4Passed: keepAliveProven,
                                               micOpen: snapshot.voice.voice.micOpen, batteryPercent: glassesBattery,
                                               conversationWarm: isSessionVoice(snapshot.voice.voice))
            && LensSendPolicy.keepAliveCardAllowed(slot: snapshot.card, lastInputAt: cardLastInputAt, now: now(),
                                                   cardDeadline: cardDeadlineAt)
    }

    private func settingsChanged(from old: ExperienceSettings) {
        display.startOnAttach = settings.holdDisplayForWear
        if old.useConservativeWidths != settings.useConservativeWidths || old.lensCalibration != settings.lensCalibration {
            applyWidthTable()
            refresh(reason: "width_table")
        }
        if old.showCards != settings.showCards, availability == .available || availability == .cardsOff {
            setAvailability(settings.showCards ? .available : .cardsOff)
        }
        if !settings.captionAster { snapshot.voice.caption = nil }
        if old.lensTextLog != settings.lensTextLog { textLog?.enabled = settings.lensTextLog }
        updateKeepAlive()
        if old.lensPosition != settings.lensPosition || old.showCards != settings.showCards
            || old.captionAster != settings.captionAster || old.flagWorkSlot != settings.flagWorkSlot
            || old.cardsUntilTopicChange != settings.cardsUntilTopicChange || old.voiceMemos != settings.voiceMemos
            || old.flagLensV2 != settings.flagLensV2 || old.lensDensity != settings.lensDensity
            || old.lensCaptions != settings.lensCaptions || old.lensCalendar != settings.lensCalendar {
            if old.lensDensity != settings.lensDensity { updateMotion(signal: nil) }
            updateV2Sources()
            refresh(reason: "settings")
        }
    }

    // MARK: Patch M2: card ownership, retention, pictures (package V)

    /// The card demoted to the v2 Kept row, read-only (I-V3); nil when none is kept.
    var keptCard: LensContent? { kept?.slot.card.content }

    /// I-V3: "show that again" brings the kept card back as the card on the lens (replacing what is up).
    /// Returns false when nothing is kept; the send itself runs asynchronously (logged `lens_show_kept`).
    @discardableResult
    func reshowLastKept() -> Bool {
        guard let saved = kept else { return false }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ok = await self.restore(saved, reason: "kept")
            self.log.log("lens_show_kept", data: ["ok": .bool(ok), "kind": .string(saved.slot.card.kindName)])
        }
        return true
    }

    /// I-V2: a new tool call or Try again for `taskId`: a problem card (or this task's own card) leaves the lens
    /// and, with `withProgress`, the task's progress row takes its place.
    func replaceTaskCard(taskId: String, withProgress progress: String?) {
        if let slot = snapshot.card, !slot.pinned, Self.isProblem(slot.card.content) || cardTaskId == taskId {
            clearCard(reason: "task_progress", keepAsLast: false, refreshNow: false)
        }
        if let progress, !progress.isEmpty, snapshot.work?.taskId != taskId {
            setWork(LensWorkSlot(taskId: taskId, lane: .search, topic: progress, since: now() - LensTiming.workingCardDelay))
        } else {
            refresh(reason: "task_progress")
        }
    }

    /// I-V2: a result (card or not) arrived for `taskId`: that task's problem card is stale and leaves the lens.
    /// A problem card whose task is unknown is treated as this task's (it can only be the latest failure).
    func taskResultArrived(taskId: String) {
        guard let slot = snapshot.card, Self.isProblem(slot.card.content), cardTaskId == nil || cardTaskId == taskId else { return }
        clearCard(reason: "task_result", keepAsLast: false)
    }

    /// Patch M2 V9: a new task started: a problem card of another task goes; another topic's content card goes
    /// too unless the retention rule keeps it (then it is demoted to the Kept row).
    private func clearForNewTask(_ taskId: String) {
        guard let slot = snapshot.card, !slot.pinned, cardTaskId != taskId, let content = slot.card.content else { return }
        if Self.isProblem(content) {
            clearCard(reason: "new_task", keepAsLast: false, refreshNow: false)
            return
        }
        guard LensV2Composer.recentText(content) != nil || Self.isPicture(content) else { return }
        let quiet = cardQuietSecondsNow(now())
        if CardRetention.shouldClear(heard: seen.heard, onScreenNonSpeech: quiet, reason: "new_topic") {
            clearCard(reason: "new_task", keepAsLast: nil, refreshNow: false)
        } else {
            demoteCard(reason: "new_task", quiet: quiet)
        }
    }

    /// Patch M2 V12: the card leaves the main slot but stays as the v2 "Kept" row (and as Last card / "show that
    /// again") for `LensTiming.lastCardOffer`.
    private func demoteCard(reason: String, quiet: Double) {
        guard let slot = snapshot.card else { return }
        // s1025 r3 (T6): the retention rule keeps a young card the wearer saw; a kept card never reached the lens, so it
        // is never the Kept row: it goes as a failed send goes.
        if isSlowCard(slot.card.id) {
            dropSlowCard(why: reason, refreshNow: false)
            return
        }
        // Patch M4 (SPEC §3.7 S4): only remembered origins become Kept; anything else simply clears. Wave 2 capture: a
        // capture card never becomes Kept either (`LensMemoryGate.mayKeep`): a new topic clears it (C8 parks the item).
        guard LensMemoryGate.mayRemember(slot.origin), LensMemoryGate.mayKeep(slot.card.content) else {
            clearCard(reason: reason, keepAsLast: false, refreshNow: false)
            return
        }
        let saved = SavedCard(slot: slot, pages: pages, signature: cardSignature, checklistDone: checklistDone)
        log.log("lens_card_kept", data: ["frame_id": .string(slot.card.id), "kind": .string(slot.card.kindName),
                                         "heard": .bool(seen.heard), "quiet_s": .double((quiet * 10).rounded() / 10),
                                         "reason": .string(reason)])
        clearCard(reason: reason + "_kept", keepAsLast: true, refreshNow: false)
        kept = saved
        keptAt = Date()
        keptTimer?.cancel()
        keptTimer = schedule(at: now() + LensTiming.lastCardOffer) { c in
            c.kept = nil
            c.keptAt = nil
            c.keptTimer = nil
        }
        // Patch M2 review: the row goes at its own deadline with an ambient repaint (the 120 s window above is
        // for "show that again" and stays).
        let rowUntil = now() + LensTiming.cardUntilTopicChange
        keptRowUntil = rowUntil
        keptRowTimer?.cancel()
        keptRowTimer = schedule(at: rowUntil + 0.01) { c in
            c.keptRowTimer = nil
            c.refresh(reason: "kept_expired")
        }
    }

    /// Puts a saved card back on the lens as the current card (replacing what is up). True when it was sent.
    private func restore(_ saved: SavedCard, reason: String) async -> Bool {
        if let why = await readyForCard() {
            log.log("lens_show_again", data: ["ok": false, "reason": .string(why.rawValue), "from": .string(reason)])
            return false
        }
        if snapshot.card != nil { clearCard(reason: "replaced", keepAsLast: nil, refreshNow: false) }
        let t = now()
        snapshot.card = LensCardSlot(card: Self.reshown(saved.slot.card), sentAt: t, pinned: saved.slot.pinned,
                                     position: saved.slot.position, total: saved.slot.total, fixedDeadline: nil,
                                     restingRail: saved.slot.restingRail)
        cardInstalledAt = t   // s1025 r3 (T6): the grace of a card brought back counts from now
        ackedCardId = nil     // s1025 r3 (T6): a new send: named once it lands, kept for the grace if it times out
        pages = saved.pages.map(\.reshowForm)
        cardSignature = saved.signature
        checklistDone = saved.checklistDone
        cardSentWall = Date()
        cardLastInputAt = t
        cardSpeechEndedAt = snapshot.voice.voice == .speaking ? nil : t
        heardSinceCard = false
        // Brought back on request: the wearer is looking at it now.
        resetCardRetention(now: t)
        if kept?.slot.card.id == saved.slot.card.id {
            kept = nil
            keptAt = nil
            keptTimer?.cancel()
            keptTimer = nil
            keptRowUntil = nil
            keptRowTimer?.cancel()
            keptRowTimer = nil
        }
        if lastCard?.slot.card.id == saved.slot.card.id {
            lastCard = nil
            lastCardAvailable = false
            snapshot.lastCardClearedAt = nil
        }
        rescheduleCardTimer()
        updateKeepAlive()
        return await sendInstalled(id: saved.slot.card.id)
    }

    /// Retention bookkeeping for a newly installed (or restored) card.
    private func resetCardRetention(now t: Double) {
        seen.install(quiet: CardSeenClock.isQuiet(snapshot.voice.voice, speakingWithMicClosed: snapshot.voice.speakingWithMicClosed),
                     now: t)
    }

    /// Adds the quiet time that ends (or starts) with this voice change; called before the snapshot changes.
    private func updateCardQuiet(voice: VoiceState, speakingWithMicClosed: Bool, now t: Double) {
        guard snapshot.card != nil else { return }
        seen.voice(quiet: CardSeenClock.isQuiet(voice, speakingWithMicClosed: speakingWithMicClosed), now: t)
    }

    /// Seconds the card on the lens has been up while nobody was speaking, up to `t`.
    private func cardQuietSecondsNow(_ t: Double) -> Double { seen.seconds(at: t) }

    private static func isProblem(_ c: LensContent?) -> Bool {
        if case .problem? = c { return true }
        return false
    }

    private static func isPicture(_ c: LensContent?) -> Bool {
        if case .picture? = c { return true }
        return false
    }

    /// Patch M2 V4: PictureLookup's progress. "Finding a picture" goes up at once as a lens-owned work slot; the
    /// picture card replaces it; a miss shows "No picture found" for `pictureMissSeconds`.
    private func pictureProgress(_ event: PictureProgress) {
        switch event {
        case .started(let id, let query):
            guard conversationActive else { return }
            let taskId = "picture:" + id
            pictureWorkId = taskId
            // Patch M4 (SPEC §5): the verb alone; the picture query is the model's words, not a label.
            let label = Self.pictureFindingHead
            applyWork(LensWorkSlot(taskId: taskId, lane: .search, topic: query, since: now() - LensTiming.workingCardDelay,
                                   label: label))
            log.log("lens_picture", data: ["phase": "finding"])
            pictureWorkTimer?.cancel()
            pictureWorkTimer = schedule(at: now() + PictureDiscovery.totalBudget + 3) { c in
                c.pictureWorkTimer = nil
                if c.snapshot.work?.taskId == taskId { c.endWork(taskId, reason: "timeout") }
                if c.pictureWorkId == taskId { c.pictureWorkId = nil }
            }
        case .finished(let id, let found):
            let taskId = "picture:" + id
            guard pictureWorkId == taskId else { return }
            pictureWorkTimer?.cancel()
            pictureWorkTimer = nil
            if found {
                // The picture card replaces the row when it is installed; never leave the row if it is not.
                pictureWorkTimer = schedule(at: now() + 3) { c in
                    c.pictureWorkTimer = nil
                    if c.snapshot.work?.taskId == taskId { c.endWork(taskId, reason: "no_card") }
                    if c.pictureWorkId == taskId { c.pictureWorkId = nil }
                }
                return
            }
            pictureWorkId = nil
            log.log("lens_picture", data: ["phase": "not_found"])
            Task { @MainActor [weak self] in await self?.presentPictureMiss(taskId: taskId) }
        }
    }

    static let pictureFindingHead = "Finding a picture"
    static let pictureMissFact = "No picture found"
    static let pictureMissWayOut = "Say “describe it” for words"
    static let pictureMissSeconds: Double = 3

    /// "No picture found" for 3 s in place of the progress row (one send), then the state frame.
    private func presentPictureMiss(taskId: String) async {
        let content = LensContent.problem(glyph: .iCircle, fact: Self.pictureMissFact, wayOut: Self.pictureMissWayOut)
        guard await readyForCard() == nil else {
            endWork(taskId, reason: "no_card")
            return
        }
        if snapshot.work?.taskId == taskId { closeWork(reason: "failure_card") }
        let id = Self.newId("p_")
        install(id: id, content: content, pages: [content], restingRail: LensRail(.listening, primary: .done), pinned: false,
                signature: nil, fixedDeadline: now() + Self.pictureMissSeconds)
        cardTaskId = taskId
        _ = await sendInstalled(id: id)
    }

    // MARK: Lens v2 context (design/lens-v2/LENS_V2_SPEC.md)

    /// The phone's motion coprocessor reported an activity (Glasses/LensMotionSource.swift).
    func setMotion(_ signal: LensMotionSignal) { updateMotion(signal: signal) }

    /// Today's calendar events (Glasses/LensCalendarSource.swift; titles stay on the phone).
    func setV2Events(_ events: [LV2Event]) {
        guard events != v2Events else { return }
        v2Events = events
        refresh(reason: "calendar")
    }

    /// Review fix: a schedule boundary (a class starts, its "Now" window ends, it ends): recompose with the new wall
    /// clock even though the event list is the same. An unchanged frame is still not sent (content-change repaints only).
    func scheduleBoundary() {
        guard conversationActive, settings.flagLensV2 else { return }
        refresh(reason: "schedule_boundary")
    }

    private func updateV2Sources() {
        let v2 = conversationActive && settings.flagLensV2
        let wantMotion = v2 && settings.lensDensity == .auto
        if motionWanted, !wantMotion { motionSourceStopping() }
        motionWanted = wantMotion
        onV2SourcesWanted?(wantMotion, v2 && settings.lensCalendar)
        onUpcomingWanted?(v2)
    }

    /// Patch M1: the motion source is being stopped (conversation over, Lens v2 off or the layout left Auto).
    /// The classifier forgets the signal and goes back to its starting mode (Patch M2 V7: Still), so a walking
    /// layout never carries into the next conversation. Quiet: the caller's own refresh carries the mode.
    private func motionSourceStopping() {
        let t = now()
        motion.reset(memoRunning: snapshot.voice.memo != nil, now: t)
        motionTimer?.cancel()
        motionTimer = nil
        if let at = motion.nextChangeAt {
            motionTimer = schedule(at: at + 0.01) { c in c.updateMotion(signal: nil) }
        }
        let mode = LensMotionClassifier.effective(motion.mode, setting: settings.lensDensity)
        guard mode != lensMode else { return }
        lensMode = mode
        log.log("lens_mode", data: ["mode": .string(mode.rawValue), "signal": .string(motion.signal.rawValue),
                                    "memo": .bool(snapshot.voice.memo != nil), "repaint": .bool(false),
                                    "reason": .string("source_stopped")])
    }

    /// Feeds the classifier (nil = only the memo state or the setting changed) and arms the one timer
    /// for a pending mode change. A mode change repaints at once (`LensChange.v2Mode`).
    private func updateMotion(signal: LensMotionSignal?) {
        let t = now()
        motion.update(signal: signal ?? motion.signal, memoRunning: snapshot.voice.memo != nil, now: t)
        motionTimer?.cancel()
        motionTimer = nil
        if let at = motion.nextChangeAt {
            motionTimer = schedule(at: at + 0.01) { c in c.updateMotion(signal: nil) }
        }
        let mode = LensMotionClassifier.effective(motion.mode, setting: settings.lensDensity)
        guard mode != lensMode else { return }
        lensMode = mode
        // Patch M1: a switch to Moving always repaints (safety); the same content card is re-sent for a
        // switch to Still at most once (the next real change carries the new mode).
        let repaint = modeRepaintGate.allowRepaint(cardId: snapshot.card?.card.id, to: mode)
        log.log("lens_mode", data: ["mode": .string(mode.rawValue), "signal": .string(motion.signal.rawValue),
                                    "memo": .bool(snapshot.voice.memo != nil), "repaint": .bool(repaint)])
        if repaint { refresh(reason: "lens_mode") }
    }

    /// Patch A2 progress phases kept as the progress screen's steps (one entry per real phase change).
    private func notePhase(_ slot: LensWorkSlot) {
        if phaseTaskId != slot.taskId {
            phaseTaskId = slot.taskId
            phaseLog = []
        }
        let text = slot.bannerText
        guard phaseLog.last?.text != text else { return }
        phaseLog.append(LV2PhaseEntry(text: text, at: now()))
        if phaseLog.count > 6 { phaseLog.removeFirst(phaseLog.count - 6) }
    }

    /// The v2 frame for `frame`, or nil to keep v1 (no v2 form, or it overflows its ceiling). W2 leave-now L14: `mode`, a
    /// resting variant's own layout (no motion source runs outside a conversation), with the density setting applied.
    private func composeV2(_ frame: LensFrame, mode: LV2Mode? = nil) -> LV2Frame? {
        // Patch M2 V10 (audit-lens-ui L5d: the same card re-laid out 158 -> 88 characters as context groups came
        // and went): a content card's optional groups are chosen once per card and mode, then kept.
        let cardKey = Self.isCardId(frame.id) && frame.content != nil ? frame.id : nil
        var allowed: Set<String>?
        if let key = cardKey, let fz = frozenV2, fz.cardId == key, fz.mode == lensMode { allowed = fz.tags }
        let keptRow: (text: String, at: Date)? = {
            guard let k = kept, let at = keptAt, let until = keptRowUntil, now() < until,
                  k.slot.card.id != frame.id, let content = k.slot.card.content,
                  let text = LensMemoryGate.keptText(content, origin: k.slot.origin) else { return nil }
            return (text, at)
        }()
        var context = v2Context(for: frame)
        if let mode { context.mode = LensMotionClassifier.effective(mode, setting: settings.lensDensity) }
        guard let v2 = LensV2Composer.compose(frame, context, allowedOptional: allowed, kept: keptRow) else {
            return nil
        }
        scheduleLastAnswerStale(v2, context)
        if let key = cardKey, allowed == nil { frozenV2 = (key, lensMode, Set(v2.main.map(\.tag))) }
        noteV2TextCuts(frame, v2)
        let report = LV2Check.run(v2)
        if report.overflow {
            let key = frame.id + "|" + v2.screen
            if !loggedV2Overflow.contains(key) {
                if loggedV2Overflow.count > 64 { loggedV2Overflow.removeAll() }
                loggedV2Overflow.insert(key)
                log.log("lens_v2_overflow", data: ["frame_id": .string(frame.id), "screen": .string(v2.screen),
                                                   "mode": .string(v2.mode.rawValue), "problems": .int(report.problems.count)])
            }
            return nil
        }
        if !v2.dropped.isEmpty {
            let key = frame.id + "|" + v2.dropped.joined(separator: ",")
            if !loggedV2Overflow.contains(key) {
                if loggedV2Overflow.count > 64 { loggedV2Overflow.removeAll() }
                loggedV2Overflow.insert(key)
                log.log("lens_v2_dropped", data: ["frame_id": .string(frame.id), "screen": .string(v2.screen),
                                                  "dropped": .array(v2.dropped.map { .string($0) })])
            }
        }
        return v2
    }

    /// Patch M2 V14: `lens_text_cut {frame_id, field, from_len, to_len, v2:true}` once per frame and field for the
    /// rows the v2 fitter cut (shown only in the offline replay so far, audit-lens-ui L8).
    private func noteV2TextCuts(_ frame: LensFrame, _ v2: LV2Frame) {
        for cut in v2.cuts {
            let key = frame.id + "|v2|" + cut.field
            guard !loggedCuts.contains(key) else { continue }
            if loggedCuts.count > 128 { loggedCuts.removeAll() }
            loggedCuts.insert(key)
            log.log("lens_text_cut", data: ["frame_id": .string(frame.id), "field": .string(cut.field), "v2": true,
                                            "screen": .string(v2.screen), "from_len": .int(cut.fromLength),
                                            "to_len": .int(cut.toLength)])
            metrics.noteCut()
        }
    }

    private func v2Context(for frame: LensFrame) -> LensV2Context {
        var c = LensV2Context()
        c.mode = lensMode
        c.now = now()
        let offset = LensWallClock.offset(current: wallOffset, wallEpoch: Date().timeIntervalSince1970, mono: c.now)
        wallOffset = offset
        c.wallOffset = offset
        c.uses24HourClock = uses24HourClock
        if settings.deviceWeather, let r = WeatherProvider.shared.reading,
           Date().timeIntervalSince(r.fetchedAt) <= DeviceContextLines.maxAgeSeconds {
            c.weather = LV2Weather(temperature: "\(Int(r.temperature.rounded()))°", condition: r.condition, outlook: r.outlook)
        }
        // Patch M5 Step 6: the merged list (UpcomingSource); with Calendar off only timetable occurrences show.
        c.events = settings.lensCalendar ? v2Events : v2Events.filter { $0.source != .calendar }
        // Patch M5 (SPEC §5.3): the first dashboard of the day (05:00-11:59, once, setting on).
        let wall = c.wallNow
        if let provider = daySummaryProvider,
           daySummaryGate.isDue(now: wall, zone: c.timeZone, enabled: settings.lensDaySummary, hasOccurrences: true) {
            c.daySummary = provider(wall)
        }
        c.tasks = settings.flagTaskBoard ? snapshot.voice.tasks : []
        c.recent = recentBook.entries
        if let slot = snapshot.card, slot.card.id == frame.id {
            c.cardVisual = slot.visual
            c.cardOrigin = slot.origin
        }
        c.captions = settings.lensCaptions ? snapshot.voice.captions : []
        c.cardPages = snapshot.card?.card.id == frame.id ? pages : []
        c.cardPosition = snapshot.card?.position ?? 0
        c.work = snapshot.work
        c.phaseLog = phaseLog
        c.sources = sources
        c.sourcesCheckedAt = sourcesCheckedAt
        c.memo = snapshot.voice.memo
        c.imagesAllowed = settings.flagLensImages
        switch frame.content {
        case .picture(_, _, let image, _, _)?:
            if PictureLookup.shared.image(forKey: image.key) != nil { c.readyPictures.insert(image.key) }
        case .pictureView(_, let image)?:
            // Owner V pre-renders the level's bitmap (PictureLookup); the size probe draws its own.
            if PictureLookup.shared.image(forKey: image.key) != nil || LensImageStore.shared.image(forKey: image.key) != nil
                || LensPictureSizeBitmaps.shared.image(forKey: image.key) != nil {
                c.readyPictures.insert(image.key)
            }
        case .fact(_, _, _, let image?)?:
            if LensImageStore.shared.image(forKey: image.key) != nil || PictureLookup.shared.image(forKey: image.key) != nil {
                c.readyPictures.insert(image.key)
            }
        default:
            break
        }
        return c
    }

    // MARK: Helpers

    private func isSessionVoice(_ v: VoiceState) -> Bool {
        switch v {
        case .off, .ended: return false
        default: return true
        }
    }

    private static func sameLook(_ a: LensFrame?, _ b: LensFrame) -> Bool {
        guard var a else { return false }
        a.cls = b.cls
        return a == b
    }

    /// Ids of cards this controller installed (model `c_`, app `a_ w_ m_ p_ s_`, the machine's decision cards `h_`, capture
    /// cards `e_`). State and problem frames ("state:", "problem:") are not cards.
    private static func isCardId(_ id: String) -> Bool {
        ["c_", "a_", "w_", "m_", "p_", "s_", HandsLensCopy.decisionFramePrefix, CaptureCard.idPrefix].contains { id.hasPrefix($0) }
    }

    /// Model cards and app-built sources cards can come back with `[Last card]`.
    private static func offersLastCard(_ frame: LensFrame) -> Bool {
        frame.id.hasPrefix("c_") || frame.id.hasPrefix("s_")
    }

    private static func idPrefix(for content: LensContent) -> String {
        switch content {
        case .working, .looking: return "w_"
        case .memory: return "m_"
        case .problem: return "p_"
        case .sources: return "s_"
        // Wave 2 capture: every stage of the capture card (its pinch rule and the lens-tap routing know it by `e_`).
        case .capture: return CaptureCard.idPrefix
        default: return "a_"
        }
    }

    private static func newId(_ prefix: String) -> String {
        prefix + String(UUID().uuidString.prefix(8)).lowercased()
    }

    static func name(_ a: LensAvailability) -> String {
        switch a {
        case .idle: return "idle"
        case .starting: return "starting"
        case .available: return "available"
        case .dismissed: return "dismissed"
        case .hidden: return "hidden"
        case .lost(let r): return "lost(\(r.rawValue))"
        case .cardsOff: return "cards_off"
        }
    }

    /// Short time per the phone's 12/24-hour setting (sources "checked 14:02", §5.7).
    private static func shortTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = .current
        f.setLocalizedDateFormatFromTemplate("jmm")
        return f.string(from: date)
    }

    /// "14:02:11" for the §8.6 context line (model-facing, not shown on the lens).
    private static func clockString(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }

    private static func summary(_ content: LensContent, position: Int, total: Int) -> String {
        func q(_ s: String) -> String { "\"\(s)\"" }
        switch content {
        // Patch M4: the model hears what the lens shows (the points are its own words; a place; a zoom level).
        case .points(let title, let rows):
            return "points \(q(title)) — " + rows.map { $0.value.isEmpty ? $0.label : $0.label + " " + $0.value }.joined(separator: " / ")
        case .place(let place, _):
            return "place \(q(place.name))" + (place.rows.isEmpty ? "" : " — " + place.rows.map { $0.label + " " + $0.value }.joined(separator: " / "))
        case .pictureView(let v, _):
            return "picture \(v.level.rawValue) \(v.index) of \(v.of)"
        case .answer(let hero, let lines, _):
            return "answer \(q(hero))" + (lines.isEmpty ? "" : " — " + lines.joined(separator: " / "))
        case .figure(let value, let caption, _):
            return "figure \(q(value)) — \(caption)"
        case .compare(let topic, let rows, let pick, _):
            let items = rows.enumerated().map { i, r in "\(i)) \(r.label) \(r.value)" + (pick == i ? " (pick)" : "") }
            return "compare \(q(topic)) — " + items.joined(separator: " ")
        case .list(let topic, let page, let items):
            return "list \(q(topic))" + (page.map { " page \($0)" } ?? "") + " — " + items.joined(separator: ", ")
        case .checklist(let current, let next, let done, let all):
            return "checklist — now \(q(current))" + (next.map { ", then \(q($0))" } ?? "") + ", \(done) of \(all) done"
        case .step(let n, let of, let item):
            return "steps — step \(n) of \(of): \(q(item.doText))"
        case .sources(let domains, _):
            return "sources — " + domains.joined(separator: ", ")
        case .memory(let header, _, _):
            // Review fix (MG2, §2.4): the note's text is never echoed into the context block or
            // the carry-over; the model already has the masked note from its own tool result.
            return "memory \(header.rawValue) (note text not repeated)"
        case .working(let text):
            return "working \(q(text))"
        case .looking(let text):
            return "looking \(q(text))"
        case .problem(_, let fact, _):
            return "problem \(q(fact))"
        case .nonceTest:
            return "lens test"
        case .pairingCode:
            return "pairing code"
        case .pairingApprove:
            return "pairing approve"
        case .fact(let value, let label, _, let image):
            return "fact \(q(value)) — \(label)" + (image == nil ? "" : " (image)")
        case .chart(let spec):
            return "chart \(spec.type.rawValue) \(q(spec.title)) — \(spec.takeaway)"
        case .choices(let prompt, let options, _):
            return "choices \(q(prompt)) — " + options.joined(separator: " / ")
        case .activity(let lines):
            // Build B (seam; owner T): the panel's task lines are the wearer's own topics.
            return "activity " + lines.map { q($0.text) }.joined(separator: " / ")
        // Patch A2 X2 (exhaustive-switch addition only): the model hears what picture is up.
        case .picture(let caption, let source, _, let index, let total):
            return "picture \(q(caption)) — \(source), \(index) of \(total)"
        // Track cal (Critique M7): the range and the counts only; titles and places stay on the lens.
        case .agenda(let a):
            return a.summary
        // Wave 2 leave-now (critique A5, B9): no title, place or origin; an unasked card is "mention it only if asked".
        case .leave(let l):
            return l.lensShowsSummary
        // Wave 2 capture (critique M9): the stage's words and the date, never a title or a place.
        case .capture(let card):
            return card.modelSummary
        }
    }
}
