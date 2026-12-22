// GlassesSession: DAT registration, device discovery and the single
// DeviceSession that Display / Inputs / Speech attach to. Owner: P2 (was G1).
//
// Contract (INTERFACES.md "Glasses"):
// - `GlassesSession.configureSDK()` is called once at launch (AsterPocketApp).
// - `handleOpenURL(_:)` must receive every asterpocket:// URL (Meta AI callbacks).
//   Only URLs carrying the `metaWearablesAction` query item are forwarded to DAT.
// - `start()` creates ONE DeviceSession with an AutoDeviceSelector filtered to
//   display-capable devices, starts it and waits (bounded) for `.started` (or
//   `.paused`). Before creating the session it waits (bounded) for the device's
//   `linkState == .connected` and refuses an incompatible device
//   (`compatibility()` `.deviceUpdateRequired` -> `needsFirmwareUpdate`,
//   `.sdkUpdateRequired` -> `needsSDKUpdate`), per the display-access skill.
//   Only ONE start runs at a time: a `start()` while a start (manual or
//   automatic) is in flight awaits that start instead of beginning another.
//   Capabilities (LensDisplay, GlassesInputs, SpeechSource) attach only once
//   the session reports `.started` (a session first reached as `.paused`
//   returns from `start()`, but callers must wait for `.started`).
// - `.paused` means keep the session and wait (docs: touchpad tap pauses/resumes;
//   tap-and-hold stops; the app never receives those gestures). Never restart
//   while paused.
// - Docs: closing the hinges forces `.stopped`; reopening them does NOT restart
//   the session; a new session must be created once the device is available
//   again.
// - Lifecycle without churn (big round, owner R; docs/lens-fix/FIX_PLAN.md §1-§3, §10):
//   ONE session per wear. A session is created only on a trigger (`requestCreate(_:)`: Connect,
//   Reconnect lens, a cold Talk, app foreground, the link coming back, a paused conversation,
//   DWA recovery, donned), never from a polling loop, and only when the pure
//   `SessionLifecyclePolicy` allows it: >= 10 s after an end, <= 3 automatic creates per 10 min
//   (a success does not reset the count), never while HFP is up or within 3 s of an HFP change,
//   never while doffed. Every decision logs `dat_create_decision`. After a create the
//   capabilities are re-attached through `onSessionRecreated`.
// - Unrequested stops are classified (`WearPolicy.classifyUnrequestedStop`, log
//   `dat_stop_classified`): folded / disconnected / doffed / glassesEnded / stoppedNoReason. Only
//   a fold (or a long doff) ends the conversation; a device end keeps voice going.
// - DWA unreachable (`dwaUnavailable`, or two display starts without `.started`): no display
//   start while it is down; the dead session is stopped at the next HFP-quiet moment
//   (`stopWhenQuiet`); one fresh session >= 30 s later; if that faults too the DWA is `wedged`
//   (power-switch fix on the phone) until the link drops and comes back (a power cycle) or the
//   wearer taps Reconnect lens. Log `dwa_unreachable`.
// - Registration falling back to `.available`/`.unavailable` ends the session
//   (DisplayAccess sample guidance).
// - All state/errors/device-state changes are logged ("dat_*") and yielded on `events`.
// - Wear directives (LENS_EXPERIENCE.md §4.2, §4.4; P2): don / hinge / thermal / battery
//   of the session's device, `DeviceSessionState` and `DeviceSessionError` go through
//   `WearPolicy` and come out on `directives` (single consumer: AppModel). Brief doff ->
//   PAUSED, doff >= 2 min / fold / tap-and-hold -> ENDED, `.unknown` never gates anything,
//   and nothing is sent or opened on don (T1, G9). Eligibility staying nil -> one notice.
// - "Hey Meta, start Aster" (`voiceInvocationEnabled`, dev flag `flagVoiceInvocation`):
//   `LaunchApp` -> `.talkRequested(.voiceInvocation)`; `sendSuccess` exactly once after the
//   mic opens, else `sendFailure` [HW H15]. Experimental in DAT 1.0.0.
//   Build B (G, docs/BUILD_B_PLAN.md §2.3): the stream runs only with the setting on AND the
//   Developer Center set-up confirmed (`voiceInvocationConfigured`, gap K4); it starts as soon as
//   the SDK is configured and any device is known (cold launch); a channel error or a failed
//   start re-arms it with backoff 2/5/15/30 s (gap K5); on the 8 s hand-off timeout the Talk is
//   withdrawn as well (`.talkWithdrawn`, gap K6). `onWearStateChanged` feeds the lens idle start.
// - Patch A2 X3 auto-return on wake (PATCH_A2_PLAN §2 R1-R6, `AutoReturnPolicy`): a non-deliberate
//   `device_not_ready` refusal arms its trigger; the device turning ready (active device, link
//   connected, hinge not closed, compatible), a hinge closed -> open or a don re-asks once after a
//   1 s settle (at most one pending re-decision; never a poll). A PAUSED session is kept
//   (`paused_wait`). Automatic creates back off 10 -> 20 -> 40 s while sessions end young.
//   "Resume on glasses" (Live Activity / Shortcuts) is a deliberate `.resumeOnGlasses` start.
//   Auto-return never opens a call or the mic. Log `auto_return {phase, trigger, after_s}`.
// - Patch M2 (PATCH_M2_PLAN K1-K5, K10, K11; audit-connection C2, C3, C5, C7, C10):
//   - K1: a link-drop end recovers with HFP up too, once the link has been steady 15 s (the link-back
//     re-ask schedules the policy's `.after(link_steady / hfp_steady)`); `deliberateReconnect(source:)`
//     (I-K1) is the deliberate Reconnect, allowed with HFP up after any end kind.
//   - K2: the AutoDeviceSelector is rebuilt when registration returns to `.registered` or the device
//     list goes from empty to non-empty (`SelectorRebuildPolicy`); a single known display-capable
//     device is accepted while the selector names none (`DeviceReadiness`, `SpecificDeviceSelector`).
//     Log `dat_selector_rebuilt`.
//   - K3: the end-recovery trigger is `.sessionEnded`; a floor-wait that gives up re-arms 30 s later.
//   - K5: 3 link drops in 60 s pause automatic creates for 60 s (`dat_flapping`, `linkFlapping`); the
//     hold's end re-asks once.
//   - K10: `display_started` is captured before teardown; the launch `device_not_ready` race that
//     auto-return will re-ask is logged as `deferred`.
// - s1023 (docs/s1023/lens-design.md and its Critique): a healthy device end with HFP up recovers after 5 s, one strike
//   (SessionLifecyclePolicy L1a, CR-2; `dat_hfp_recovery {phase: fast_disarmed}`); a floor-busy recovery asks again on
//   the first free moment (`conversationFloorFreed`, L1b); an automatic create in a live conversation is HELD while
//   Aster is in the background on an unlocked phone (`foregroundGate`, `dat_create_held`; L2a) and asked again when
//   Aster comes to the front, 4 s after the phone locks, or when the wearer asks for the lens or a look
//   (`foregroundGateOpened`, `sessionForLook`; CR-5, CR-6, CR-11).
// Behaviour on a locked phone is undocumented and unverified. None of the
// timing constants below has been measured on hardware.

import Foundation
import MWDATCore

enum GlassesRegistration: String, Sendable {
    case unavailable, available, registering, registered
}

enum GlassesSessionStatus: String, Sendable {
    case none, idle, starting, started, paused, stopping, stopped
}

/// Snapshot of a Device for UI/logging (no MWDATCore types leak to SwiftUI files).
struct GlassesDeviceInfo: Sendable, Equatable {
    let identifier: String
    let name: String
    let type: String
    let supportsDisplay: Bool
    let link: String
    let compatibility: String
    let batteryLevel: Int?
    let don: String
    let hinge: String
    let thermal: String
}

enum GlassesEvent: Sendable {
    case registration(GlassesRegistration)
    case devices([String])
    case sessionState(GlassesSessionStatus)
    case sessionError(String)
    case deviceState(GlassesDeviceInfo)
}

enum GlassesSessionError: Error, Sendable {
    case notConfigured
    case notRegistered
    case noEligibleDevice
    case startTimeout
    /// `compatibility() == .deviceUpdateRequired`: offer `openFirmwareUpdate()`.
    case firmwareUpdateRequired
    /// `compatibility() == .sdkUpdateRequired`: this app's DAT SDK is too old.
    case sdkUpdateRequired
    /// The device never reported `linkState == .connected` within the wait.
    case deviceNotConnected
    /// SessionLifecyclePolicy refused or deferred the create ("hfp_active", "min_gap", ...).
    case deferred(String)
    case sdk(String)
}

/// One DAT session of this wear (Developer Diagnostics, FIX_PLAN §6).
struct GlassesSessionRecord: Sendable, Equatable {
    let startedAt: Double
    let trigger: String
    var endedAt: Double?
    var endKind: String?
    var error: String?
    var appState: String?

    var lifetime: Double? { endedAt.map { $0 - startedAt } }
}

/// The last classified stop (Diagnostics).
struct GlassesStopRecord: Sendable, Equatable {
    let at: Double
    let kind: String
    let error: String?
    let appState: String
}

@MainActor
final class GlassesSession {
    /// Single-consumer stream of registration/session/device events.
    let events: AsyncStream<GlassesEvent>
    private let continuation: AsyncStream<GlassesEvent>.Continuation

    #if DEBUG
    /// s1025 r2 fix-up test seam (Debug only): an event on the session's own stream, as the DAT callbacks yield it (the
    /// app's pump hands it to AppModel).
    func debugYieldForTests(_ event: GlassesEvent) { continuation.yield(event) }
    #endif
    /// Single-consumer stream of wear-policy directives (LENS_EXPERIENCE.md §4.2, §4.4):
    /// doff -> pause, long doff / fold / tap-and-hold -> end, lens lost / restored,
    /// battery low, voice-invocation Talk (flag). Consumer: AppModel, which dispatches to
    /// ConversationController and LensController.
    let directives: AsyncStream<GlassesDirective>
    private let directiveContinuation: AsyncStream<GlassesDirective>.Continuation
    /// Wear policy state (doff timer, H8 system-pause rule). Fed by device/session events (P2).
    var wearPolicy = WearPolicy()
    /// Set by the conversation owner so the wear policy knows whether a conversation is live
    /// (a voice session exists: PAUSED counts, so a long doff still ends it).
    var conversationLive: (@MainActor () -> Bool)?
    /// Whether the conversation's mic gate is open (voice-invocation hand-off). Falls back to
    /// `conversationLive` when unset.
    var micIsOpen: (@MainActor () -> Bool)?
    /// Called when the glasses are donned after a doff (a new wear): once-per-wear lines re-arm.
    var onWearBegan: (@MainActor () -> Void)?
    /// Build A A12: the device link went disconnected -> connected (`dat_link`): AppModel wakes the
    /// server (warm-up ping) so the first Talk after unfolding does not pay a cold start.
    var onLinkConnected: (@MainActor () -> Void)?
    /// Dev flag `flagVoiceInvocation` (§6.1): listen for "Hey Meta, start Aster" [HW H15].
    var voiceInvocationEnabled = false {
        didSet { if voiceInvocationEnabled != oldValue { voiceInvocationInputsChanged(reason: "flag") } }
    }
    /// Build B: the wearer confirmed the Developer Center set-up (F-B1). Without it the stream
    /// stays stopped: the phrase cannot reach an unconfigured app (gap K4).
    var voiceInvocationConfigured = false {
        didSet { if voiceInvocationConfigured != oldValue { voiceInvocationInputsChanged(reason: "configured") } }
    }
    /// How long a voice-invocation Talk may take to open the mic before `sendFailure` [HW H15].
    var voiceInvocationMicWaitSeconds: Double = VoiceInvocationPolicy.micWaitSeconds
    /// The voice-invocation stream started and has not failed since (Settings state; [HW H15]:
    /// "started" is not evidence that Meta AI routes the phrase here).
    private(set) var voiceInvocationListening = false {
        didSet { if voiceInvocationListening != oldValue { onVoiceInvocationListeningChanged?(voiceInvocationListening) } }
    }
    var onVoiceInvocationListeningChanged: (@MainActor (Bool) -> Void)?
    /// Don / hinge / thermal / battery of the session's device changed (lens idle start, G).
    var onWearStateChanged: (@MainActor () -> Void)?

    private(set) var registration: GlassesRegistration = .unavailable
    private(set) var status: GlassesSessionStatus = .none
    /// The running DAT session. Capabilities attach to this (G1 files only).
    private(set) var deviceSession: DeviceSession?
    /// Display-capable device the selector currently points at (nil = none).
    private(set) var activeDeviceId: String?
    /// Latest snapshot per known device.
    private(set) var deviceInfo: [String: GlassesDeviceInfo] = [:]
    /// Last session error (DAT description), cleared on a successful start.
    private(set) var lastError: String?
    /// The last session error was `datAppOnTheGlassesUpdateRequired`: offer
    /// `openGlassesAppUpdate()` (user action). Cleared on a new start.
    private(set) var needsGlassesAppUpdate = false
    /// The device reported `compatibility() == .deviceUpdateRequired`: offer
    /// `openFirmwareUpdate()` (user action). Cleared when a compatible device starts.
    private(set) var needsFirmwareUpdate = false
    /// The device reported `compatibility() == .sdkUpdateRequired` (app update needed).
    private(set) var needsSDKUpdate = false

    /// Master switch for automatic creates (Developer). Deliberate Connect / Reconnect lens and a
    /// cold Talk still create.
    var autoRestart = true
    /// Called on the main actor after `requestCreate` (or a reconnect) reached `.started`.
    /// AppModel re-attaches LensDisplay / GlassesInputs / SpeechSource here, because the
    /// capabilities of the old session died with it.
    var onSessionRecreated: (@MainActor (DeviceSession) -> Void)?
    /// The phone's lens-loss cause from the session side (FIX_PLAN §4.1). nil clears it.
    var onLensCause: (@MainActor (LensLossCause?) -> Void)?
    /// The live conversation uses DAT Speech (C2): a device end pauses it with `.micLost`.
    var usesDATSpeech: (@MainActor () -> Bool)?
    /// App state for logs ("active" / "background" ...).
    var appState: (@MainActor () -> String)?
    /// The display is started now (log field of `dat_stop_classified`).
    var displayStarted: (@MainActor () -> Bool)?
    /// Patch M1: nobody is talking right now (the wearer is not speaking and Aster is not playing
    /// audio). An automatic HFP-up recovery create waits for it so the session start never lands
    /// mid-sentence. nil = treated as free. (s1023 CR-10: it times the decision only; the create takes 0.2-2.9 s.)
    var conversationFloorFree: (@MainActor () -> Bool)?
    /// s1023 L2a: the foreground gate's reading of the phone (AppModel: app state, protected data, the lock notice).
    /// Asked before an automatic create in a live conversation (`LensForegroundGate.holdsCreate`). nil = open.
    var foregroundGate: (@MainActor () -> LensGateReading)?
    /// s1023 CR-8: the create that produced the current session was the wearer's (a Talk, a deliberate act, or a create
    /// the wearer's own ask let through): LensController starts its display on attach without the gate.
    private(set) var sessionCreateWearerAsked = false

    /// Patch M2 K5: the glasses' link is flapping (3+ drops in 60 s); automatic creates are paused.
    /// Read by AppModel for the phone's "Glasses Bluetooth unstable" banner (NowInput.glassesLinkUnstable).
    var linkFlapping: Bool { lifecycle.isFlapping(now: Self.now()) }

    /// The pure create/stop policy (FIX_PLAN §1.2). Read by AppModel and Diagnostics.
    private(set) var lifecycle = SessionLifecyclePolicy()
    /// Patch A2 X3: auto-return on wake (armed trigger, ready edges). Read by Diagnostics.
    private(set) var autoReturn = AutoReturnPolicy()
    /// The session's capabilities must not be used: the DWA faulted and the session is waiting
    /// for an HFP-quiet moment to be stopped (FIX_PLAN §2.2 step 1).
    private(set) var sessionIsDead = false
    /// Sessions of this wear (Diagnostics; reset when the glasses are donned again).
    private(set) var wearSessions: [GlassesSessionRecord] = []
    /// The last classified stop (Diagnostics).
    private(set) var lastStop: GlassesStopRecord?
    /// Last create decision (Diagnostics).
    private(set) var lastCreateDecision: String?
    /// When the session was last created or stopped (ProbeClock ns): HFP must not come up within
    /// 3 s of it (FIX_PLAN §1.4 "glassesGate").
    private(set) var lastSessionTransitionMonoNs: UInt64?

    // Bounds (estimates, not measured).
    var deviceWaitSeconds: Double = 8
    var startWaitSeconds: Double = 15
    /// A deliberate Connect / Reconnect waits out a short `.after` decision instead of refusing.
    var deliberateMaxWaitSeconds: Double = 12

    private let log: ProbeLog
    private var observing = false
    private var selector: AutoDeviceSelector?
    private var observerTasks: [Task<Void, Never>] = []
    private var deviceTokens: [String: any AnyListenerToken] = [:]
    private var sessionTasks: [Task<Void, Never>] = []
    /// The one scheduled re-decision (`.after`): cancelled by any newer request.
    private var pendingCreateTask: Task<Void, Never>?
    /// Patch M1: consecutive floor-busy waits of an HFP-up recovery create (bounded; keyed to the end
    /// it recovers from). Patch M2 K3: a give-up re-arms 30 s later (`HFPRecoveryFloorWait`).
    private var floorWait = HFPRecoveryFloorWait()
    /// s1023 L1b: the trigger of the outstanding floor-busy wait (asked again on the first free moment).
    private var floorBusyTrigger: CreateTrigger?
    /// s1023 L2a: the automatic create the foreground gate holds (its trigger) until the gate opens.
    private var createHold = LensStartHold()
    /// s1023 CR-5: the wearer's ask (or a look) that lets the recovery of the current end past the gate.
    private var createBypass = CreateGateBypass()
    /// Patch M2 K5: the one re-ask at the end of a flapping hold.
    private var flapRecheckTask: Task<Void, Never>?
    /// Patch M2 K10: the display reached `.started` in the current session (captured before teardown).
    private var displayStartedThisSession = false
    /// Patch M2 K2: the consumer of the current selector's active-device stream.
    private var selectorTask: Task<Void, Never>?
    /// A trigger refused for "hfp_active" / "doffed": re-decided when HFP drops / on don.
    private var waitingTrigger: CreateTrigger?
    /// A dead session's stop scheduled for the end of the HFP-quiet window.
    private var deadStopTask: Task<Void, Never>?
    /// The last session error case and when it arrived (classification window 200 ms).
    private var lastErrorCase: (name: String, monoNs: UInt64)?
    /// The wearer disconnected on purpose: no automatic create until a Connect or a Talk.
    private var userDisconnected = false
    /// Patch M2 review: when each source last ran a deliberate reconnect (DeliberateReconnectGuard).
    private var deliberateReconnectAt: [ActionSource: Double] = [:]
    /// When the current session reached `.started` (seconds).
    private var sessionStartedAt: Double?
    /// The one in-flight createAndStart (manual or automatic). Others await it.
    private var startTask: Task<Void, Error>?
    /// Patch M3a: a cold Talk's inline lens wait ends at this time (seconds; nil = no Talk waiting).
    private var talkWaitUntil: Double?
    /// Patch M3 review: HFP came up while a create was in flight, so the HFP-up edge asked for nothing; the
    /// create's end asks instead (`followUpAfterStart`).
    private var hfpUpSkippedForStart = false
    /// Patch M3 review: the one follow-up after a failed start was asked in this HFP-up episode.
    private var startFollowUpAsked = false

    /// True between a successful/attempted `start()` and `stop()`.
    private var wantsSession = false
    /// Set by `stop()` so the resulting `.stopped` is not treated as unrequested.
    private var stopRequested = false
    /// Errors after which an automatic restart is not attempted.
    private var blockingError: String?

    private var wearTicker: Task<Void, Never>?
    private var voiceInvocations: VoiceInvocationsStream?
    private var voiceInvocationTokens: [any AnyListenerToken] = []
    private var voiceInvocationDevice: String?
    private var pendingInvocation: (any ResponseHandle)?
    private var invocationWatch: Task<Void, Never>?
    /// Review fix: consecutive failures; reset only on proof of health (`VoiceInvocationRearmBook`).
    private var voiceInvocationBook = VoiceInvocationRearmBook()
    /// Marks the stream healthy after `VoiceInvocationPolicy.settleSeconds` with no channel error.
    private var voiceInvocationSettle: Task<Void, Never>?
    private var voiceInvocationRearm: Task<Void, Never>?
    /// Devices the SDK reports (cold launch: the stream may start before the selector picks one).
    private var knownDeviceIds: [String] = []

    private var startWaiter: CheckedContinuation<DeviceSessionState, Never>?
    private var deviceWaiter: CheckedContinuation<String?, Never>?

    private static var sdkConfigured = false

    init(log: ProbeLog = .shared) {
        self.log = log
        var captured: AsyncStream<GlassesEvent>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .unbounded) { captured = $0 }
        self.continuation = captured
        var capturedDirectives: AsyncStream<GlassesDirective>.Continuation!
        self.directives = AsyncStream(bufferingPolicy: .unbounded) { capturedDirectives = $0 }
        self.directiveContinuation = capturedDirectives
    }

    /// Yields a wear directive (P2 calls this from the don/hinge/session/error observers).
    func emit(_ directive: GlassesDirective) {
        log.log("wear_directive", data: ["directive": .string(String(describing: directive))])
        directiveContinuation.yield(directive)
    }

    /// Calls `Wearables.configure()` once. Errors are logged, not thrown, so the
    /// app still launches (e.g. for pairing) without glasses.
    static func configureSDK(log: ProbeLog = .shared) {
        guard !sdkConfigured else { return }
        do {
            try Wearables.configure()
            sdkConfigured = true
            log.log("dat_configured")
        } catch {
            if error == .alreadyConfigured { sdkConfigured = true }
            log.log("dat_configure_error", data: [
                "error": .string(error.description),
                "code": .int(error.rawValue),
            ])
        }
    }

    // MARK: - URLs, registration, permission

    /// Forwards a Meta AI callback URL to the SDK. Returns true if the SDK handled it.
    func handleOpenURL(_ url: URL) async -> Bool {
        guard Self.sdkConfigured else {
            log.log("dat_handle_url_error", data: ["error": "sdk_not_configured"])
            return false
        }
        let isDAT = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
        guard isDAT else {
            log.log("dat_handle_url", data: ["handled": false, "skipped": "not_dat"])
            return false
        }
        do {
            let handled = try await Wearables.shared.handleUrl(url)
            log.log("dat_handle_url", data: ["handled": .bool(handled)])
            return handled
        } catch {
            log.log("dat_handle_url_error", data: ["error": .string(error.description)])
            return false
        }
    }

    /// Begins observing registration state, devices and the display-capable
    /// selector. Idempotent. Call once after configureSDK.
    func startObserving() {
        guard Self.sdkConfigured, !observing else {
            if !Self.sdkConfigured { log.log("dat_observe_skipped", data: ["reason": "sdk_not_configured"]) }
            return
        }
        observing = true
        let wearables = Wearables.shared
        handleRegistration(wearables.registrationState)

        buildSelector()

        observerTasks.append(Task { [weak self] in
            for await state in wearables.registrationStateStream() {
                self?.handleRegistration(state)
            }
        })
        observerTasks.append(Task { [weak self] in
            for await ids in wearables.devicesStream() {
                self?.handleDevices(ids)
            }
        })
    }

    /// Builds the display-capable AutoDeviceSelector and consumes its active-device stream. Patch M2
    /// K2: called again (`rebuildSelector`) after Meta re-registration or the device list coming back;
    /// events of a replaced selector are ignored.
    private func buildSelector() {
        selectorTask?.cancel()
        let selector = AutoDeviceSelector(wearables: Wearables.shared, filter: { $0.supportsDisplay() })
        self.selector = selector
        selectorTask = Task { [weak self] in
            for await id in selector.activeDeviceStream() {
                guard let self, self.selector === selector else { return }
                self.handleActiveDevice(id)
            }
        }
    }

    /// Patch M2 K2 (audit C3): a fresh selector, so a device that came back after re-registration is
    /// named again. Only while the old one names no device (`SelectorRebuildPolicy`).
    private func rebuildSelector(reason: String) {
        guard observing, selector != nil else { return }
        buildSelector()
        let found = selector?.activeDevice
        log.log("dat_selector_rebuilt", data: ["reason": .string(reason), "has_device": .bool(found != nil),
                                               "known_devices": .int(knownDeviceIds.count)])
        if let found { handleActiveDevice(found) }
    }

    /// Opens the Meta AI app to register this app (Developer Mode).
    func startRegistration() async throws {
        guard Self.sdkConfigured else { throw GlassesSessionError.notConfigured }
        do {
            try await Wearables.shared.startRegistration()
            log.log("dat_register_begin")
        } catch {
            log.log("dat_register_error", data: ["error": .string(error.description)])
            throw GlassesSessionError.sdk(error.description)
        }
    }

    /// DAT microphone permission (needed for C2 Speech). Checks silently first;
    /// only if not granted opens Meta AI to ask. Call from a user action.
    func requestMicrophonePermission() async throws -> Bool {
        guard Self.sdkConfigured else { throw GlassesSessionError.notConfigured }
        let wearables = Wearables.shared
        do {
            let current = try await wearables.checkPermissionStatus(.microphone)
            let granted = current == .granted
            log.log("dat_permission", data: ["permission": "microphone", "phase": "check", "granted": .bool(granted)])
            if granted { return true }
        } catch {
            // Usually "nothing connected", not a denial (BirdSpotter notes). Fall through to request.
            log.log("dat_permission_error", data: ["permission": "microphone", "phase": "check",
                                                   "error": .string(error.description)])
        }
        do {
            let result = try await wearables.requestPermission(.microphone)
            let granted = result == .granted
            log.log("dat_permission", data: ["permission": "microphone", "phase": "request", "granted": .bool(granted)])
            return granted
        } catch {
            log.log("dat_permission_error", data: ["permission": "microphone", "phase": "request",
                                                   "error": .string(error.description)])
            throw GlassesSessionError.sdk(error.description)
        }
    }

    /// Silent check only (never opens Meta AI): the DAT microphone permission is granted.
    func microphonePermissionGrantedSilently() async -> Bool {
        guard Self.sdkConfigured else { return false }
        do {
            let granted = try await Wearables.shared.checkPermissionStatus(.microphone) == .granted
            log.log("dat_permission", data: ["permission": "microphone", "phase": "silent_check", "granted": .bool(granted)])
            return granted
        } catch {
            log.log("dat_permission_error", data: ["permission": "microphone", "phase": "silent_check",
                                                   "error": .string(error.description)])
            return false
        }
    }

    /// Opens Meta AI to update the DAT app on the glasses (after
    /// `datAppOnTheGlassesUpdateRequired`). User action only.
    func openGlassesAppUpdate() async {
        guard Self.sdkConfigured else { return }
        do { try await Wearables.shared.openDATGlassesAppUpdate(); log.log("dat_open_update", data: ["kind": "dat_app"]) } catch {
            log.log("dat_open_update_error", data: ["kind": "dat_app", "error": .string(error.description)])
        }
    }

    /// Opens Meta AI for a glasses firmware update (compatibility == deviceUpdateRequired).
    func openFirmwareUpdate() async {
        guard Self.sdkConfigured else { return }
        do { try await Wearables.shared.openFirmwareUpdate(); log.log("dat_open_update", data: ["kind": "firmware"]) } catch {
            log.log("dat_open_update_error", data: ["kind": "firmware", "error": .string(error.description)])
        }
    }

    // MARK: - Session

    /// Creates and starts the DeviceSession for a deliberate act (Connect: `.connect`; the phone's
    /// Reconnect lens: `.manualReconnect`). Idempotent while a healthy session is
    /// starting/started/paused (a paused session is never restarted). Goes through
    /// SessionLifecyclePolicy like every create: a short wait ("min_gap", "hfp_quiet") is waited
    /// out (<= 12 s); a refusal throws `GlassesSessionError.deferred(reason)`.
    func start(trigger: CreateTrigger = .connect) async throws {
        guard Self.sdkConfigured else { throw GlassesSessionError.notConfigured }
        if !observing { startObserving() }
        wantsSession = true
        userDisconnected = false
        clearRecoverableBlockingError(deliberate: true)
        if let running = startTask {
            // A start is already in flight: join it, never begin a second one.
            log.log("dat_session_start_joined", data: ["status": .string(status.rawValue)])
            try await running.value
            return
        }
        if deviceSession != nil, !sessionIsDead, [.starting, .started, .paused].contains(status) {
            // A healthy-looking session whose display app is known to be down: a deliberate
            // reconnect replaces it (stopped only when HFP is quiet).
            guard trigger == .manualReconnect, lifecycle.dwaIsDown else {
                log.log("dat_session_start_skipped", data: ["status": .string(status.rawValue)])
                return
            }
            sessionIsDead = true
        }
        if sessionIsDead {
            guard lifecycle.mayStopSession(now: Self.now()) else {
                logDecision(trigger, .refused(reason: "hfp_active"))
                throw GlassesSessionError.deferred("hfp_active")
            }
            stopDeadSession(reason: "manual_reconnect", recreate: false)
        }
        pendingCreateTask?.cancel()
        pendingCreateTask = nil
        var decision = decideLogged(trigger)
        if case .after(let seconds, _) = decision, seconds <= deliberateMaxWaitSeconds {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000) + 50_000_000)
            // Something else may have created a session meanwhile.
            if let running = startTask { try await running.value; return }
            if deviceSession != nil, !sessionIsDead { return }
            decision = decideLogged(trigger)
        }
        guard decision == .createNow else {
            throw GlassesSessionError.deferred(decision.reason ?? decision.logName)
        }
        try await runStart(trigger, wearerAsked: LensForegroundGate.createIsWearerAsked(trigger, wearerReleased: false))
    }

    /// Asks the lifecycle policy for a session on a trigger (FIX_PLAN §1.3). Returns true when a
    /// healthy session exists on return. `.after` schedules ONE re-decision (cancellable) and
    /// returns false; a refusal for HFP / doffed waits for that to change. Never loops.
    @discardableResult
    func requestCreate(_ trigger: CreateTrigger) async -> Bool {
        guard (Self.sdkConfigured && registration == .registered) || debugReady else {
            logDecision(trigger, .refused(reason: "not_registered"))
            return false
        }
        if let running = startTask {
            _ = try? await running.value
            return deviceSession != nil && !sessionIsDead
        }
        if deviceSession != nil, !sessionIsDead, [.starting, .started, .paused].contains(status) {
            // A2 R2: PAUSED means keep the session and wait (never stop or recreate while paused).
            if status == .paused, !trigger.isDeliberate, trigger != .talk {
                autoReturn.note("paused_wait", trigger, now: Self.now())
                logAutoReturn("paused_wait", trigger)
            }
            return true
        }
        if sessionIsDead { return false }   // stopped first, when HFP is quiet (stopWhenQuiet)
        if !trigger.isDeliberate {
            guard autoRestart else { logDecision(trigger, .refused(reason: "auto_off")); return false }
            if userDisconnected, trigger != .talk {
                logDecision(trigger, .refused(reason: "user_disconnected"))
                return false
            }
            if trigger != .talk, !deviceLooksReady() {
                // No link (or folded, or no active device yet). A2 R1: arm the trigger so the
                // device turning ready re-asks (the link came back 20-200 ms before the device
                // was ready in runA3/A4 and nothing asked again). Patch M2 K10: an armed refusal is
                // the launch / link-up race, logged as `deferred` (the ready edge asks again).
                let armed = autoReturn.refused(trigger, reason: "device_not_ready", now: Self.now())
                logDecision(trigger, .refused(reason: "device_not_ready"), deferred: armed)
                if armed { logAutoReturn("armed", trigger) }
                return false
            }
        }
        if trigger == .talk { userDisconnected = false }
        clearRecoverableBlockingError(deliberate: trigger.isDeliberate)
        let decision = decideLogged(trigger)
        // Patch M1 review: a floor-busy wait sequence that ends without a create (a later decision is
        // .after / .refused / .waitForTrigger) must not carry its count into the next HFP recovery.
        if case .createNow = decision {} else { resetFloorWait() }
        switch decision {
        case .createNow:
            // s1023 CR-5: the wearer's ask (or a look) for this end goes past the gate; a look past the floor wait too.
            let bypass = createBypass.applies(toEndAt: lifecycle.lastEndAt) ? createBypass : nil
            let reading = foregroundGate?()
            let wearerAsked: Bool
            switch CreateGateStep.decide(trigger, hfpActive: lifecycle.hfpActive, floorFree: conversationFloorFree?() ?? true,
                                         conversationLive: isConversationLive, bypass: bypass, gate: reading) {
            case .floorWait:
                // Patch M1: an HFP-up recovery waits for a gap in the talking (re-checked every
                // 2 s, at most 45 times; then the next trigger or HFP dropping asks again).
                // Also keyed to the end it recovers from: a new end starts a new count.
                switch floorWait.floorBusy(endAt: lifecycle.lastEndAt) {
                case .recheck(let after, let waits):
                    log.log("dat_hfp_recovery", data: ["phase": "floor_busy", "trigger": .string(trigger.rawValue),
                                                       "waits": .int(waits)])
                    schedulePendingCreate(trigger, after: after)
                case .rearm(let after):
                    // Patch M2 K3: re-arm 30 s later instead of parking until HFP drops.
                    log.log("dat_hfp_recovery", data: ["phase": "floor_busy_rearm", "trigger": .string(trigger.rawValue),
                                                       "waits": .int(HFPRecoveryFloorWait.maxWaits + 1),
                                                       "after_s": .double(after)])
                    schedulePendingCreate(trigger, after: after)
                }
                // s1023 L1b: the first free moment asks again at once (`conversationFloorFreed`).
                floorBusyTrigger = trigger
                return false
            case .hold(let why):
                // s1023 L2a: an automatic create in a live conversation waits while Aster is in the background on an
                // unlocked phone (the lens start that follows can bring Aster to the front): `foregroundGateOpened`.
                holdCreate(trigger, why: why, reading: reading ?? .open)
                return false
            case .create(let asked):
                wearerAsked = asked
            }
            let hfpRecovery = lifecycle.hfpActive
            resetFloorWait()
            pendingCreateTask?.cancel()
            pendingCreateTask = nil
            waitingTrigger = nil
            if hfpRecovery {
                log.log("dat_hfp_recovery", data: ["phase": "create", "trigger": .string(trigger.rawValue),
                                                   "used": .int(lifecycle.hfpRecoveriesUsed(now: Self.now())),
                                                   "streak": .int(lifecycle.hfpRecoveryStreak),
                                                   "hfp_steady_s": lifecycle.lastHFPChangeAt.map { .double(Self.now() - $0) } ?? .null])
            }
            #if DEBUG
            if debugCreatesForTests != nil {
                debugSessionCreated(trigger)
                return true
            }
            #endif
            do {
                try await runStart(trigger, wearerAsked: wearerAsked)
            } catch {
                log.log("dat_session_create_failed", data: ["trigger": .string(trigger.rawValue),
                                                            "error": .string(String(describing: error))])
                return false
            }
            guard let session = deviceSession else { return false }
            noteAutoReturnCreated(trigger)
            onSessionRecreated?(session)
            return true
        case .after(let seconds, let reason):
            // Patch M3a: a cold Talk waits a short deferral out inline (HFP is still down), then asks again,
            // so the lens create runs before voice opens HFP. Bounded by `talkWaitUntil` (TalkLensWait).
            if trigger == .talk, let until = talkWaitUntil,
               let wait = TalkLensWait.inlineWait(decision, remaining: until - Self.now(), hfpActive: lifecycle.hfpActive) {
                log.log("dat_talk_lens_wait", data: ["after_s": .double(wait), "reason": .string(reason),
                                                     "pending": .bool(pendingCreateTask != nil)])
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000) + 50_000_000)
                return await requestCreate(.talk)
            }
            schedulePendingCreate(trigger, after: seconds)
            // Patch M2 K4: an HFP-up recovery is scheduled: "Lens coming back…" (true now).
            if lifecycle.hfpActive, isConversationLive, deviceSession == nil,
               ["hfp_steady", "link_steady", "hfp_recovery_gap", "min_gap", "backoff", "clean_return_settle"].contains(reason) {
                onLensCause?(.waitingForPause)
            }
            return false
        case .refused(let reason):
            if reason == "hfp_active" || reason == "hfp_recovery_spent" || reason == "doffed" { waitingTrigger = trigger }
            if reason == "flapping" { scheduleFlapRecheck(trigger) }
            if reason == "budget_spent" {
                autoReturn.note("budget_spent", trigger, now: Self.now())
                logAutoReturn("budget_spent", trigger)
                // F2-1c: with a conversation live, ask again when the oldest counted create leaves the window
                // (one pending re-decision; a newer request cancels it). Logged `budget_retry`.
                if pendingCreateTask == nil,
                   let after = BudgetRetry.retryAfter(decision, conversationLive: isConversationLive, policy: lifecycle,
                                                      now: Self.now()) {
                    let retry: CreateTrigger = trigger == .talk ? .sessionEnded : trigger
                    logAutoReturn("budget_retry", retry, settle: after)
                    schedulePendingCreate(retry, after: after)
                }
            }
            updateLensCauseForRefusal(reason)
            return false
        case .waitForTrigger:
            return false
        }
    }

    /// Patch M3a: a cold Talk's lens create. Waits a short deferral (min gap, HFP quiet, backoff) out inline for
    /// at most `maxWait` seconds so the create runs before voice opens HFP; then returns (voice proceeds either
    /// way). Returns true when a healthy session exists on return.
    @discardableResult
    func requestCreateForTalk(maxWait: Double = TalkLensWait.maxWait) async -> Bool {
        talkWaitUntil = Self.now() + maxWait
        defer { talkWaitUntil = nil }
        return await requestCreate(.talk)
    }

    /// The phone's Reconnect lens (FIX_PLAN §2.5 step 4). Returns nil when a session was created
    /// (or one is healthy), else the policy's refusal reason.
    func manualReconnect() async -> String? {
        do {
            try await start(trigger: .manualReconnect)
        } catch GlassesSessionError.deferred(let reason) {
            return reason
        } catch {
            return "start_failed"
        }
        guard let session = deviceSession else { return "no_session" }
        onSessionRecreated?(session)
        return nil
    }

    /// Patch A2 R4: "Resume on glasses" (Lock Screen Live Activity / Shortcuts). A deliberate
    /// start (`.resumeOnGlasses`: skips the automatic budget, never the safety rules) that also
    /// clears "disconnected on purpose". Never opens a call or the mic. Returns nil when a session
    /// was created (or one is healthy), else the refusal reason.
    func resumeOnGlasses() async -> String? {
        do {
            try await start(trigger: .resumeOnGlasses)
        } catch GlassesSessionError.deferred(let reason) {
            return reason
        } catch {
            return "start_failed"
        }
        guard let session = deviceSession else { return "no_session" }
        noteAutoReturnCreated(.resumeOnGlasses)
        onSessionRecreated?(session)
        return nil
    }

    /// Patch M2 K11 (I-K1): "turn the lens on" (voice, lens, phone) runs the deliberate Reconnect
    /// lens: allowed with HFP up after any end kind once HFP is steady (K1); never the safety rules.
    /// Returns whether a reconnect was started (false: not registered, or one is already running /
    /// a healthy session exists). The outcome is logged `dat_deliberate_reconnect`.
    @discardableResult
    func deliberateReconnect(source: ActionSource) -> Bool {
        guard Self.sdkConfigured, registration == .registered else {
            log.log("dat_deliberate_reconnect", data: ["source": .string(source.rawValue), "outcome": "refused",
                                                       "reason": "not_registered"])
            return false
        }
        if deviceSession != nil, !sessionIsDead, [.starting, .started, .paused].contains(status), !lifecycle.dwaIsDown {
            log.log("dat_deliberate_reconnect", data: ["source": .string(source.rawValue), "outcome": "healthy",
                                                       "status": .string(status.rawValue)])
            return false
        }
        // Patch M2 review: only the phone's own Reconnect may push through a flapping link or a wedged display app,
        // and each other source gets one deliberate reconnect per `DeliberateReconnectGuard.cooldown`.
        let now = Self.now()
        if let refusal = DeliberateReconnectGuard.refusal(source: source, flapping: lifecycle.isFlapping(now: now),
                                                          wedged: lifecycle.dwaIsWedged,
                                                          lastAt: deliberateReconnectAt[source], now: now) {
            log.log("dat_deliberate_reconnect", data: ["source": .string(source.rawValue), "outcome": "refused",
                                                       "reason": .string(refusal)])
            return false
        }
        deliberateReconnectAt[source] = now
        log.log("dat_deliberate_reconnect", data: ["source": .string(source.rawValue), "outcome": "started",
                                                   "hfp_active": .bool(lifecycle.hfpActive)])
        Task { @MainActor [weak self] in
            guard let self else { return }
            let refusal = await self.manualReconnect()
            self.log.log("dat_deliberate_reconnect", data: ["source": .string(source.rawValue),
                                                            "outcome": .string(refusal == nil ? "created" : "refused"),
                                                            "reason": refusal.map { .string($0) } ?? .null])
            if let refusal { self.updateLensCauseForRefusal(refusal) }
        }
        return true
    }

    private func schedulePendingCreate(_ trigger: CreateTrigger, after seconds: Double) {
        pendingCreateTask?.cancel()
        pendingCreateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000) + 50_000_000)
            guard let self, !Task.isCancelled else { return }
            self.pendingCreateTask = nil
            await self.requestCreate(trigger)
        }
    }

    // MARK: - s1023: the floor's free edge and the foreground gate

    /// s1023 L1b: a floor wait ends (a create, a decision that is not `.createNow`, a stop): no free edge asks for it.
    private func resetFloorWait() {
        floorWait.reset()
        floorBusyTrigger = nil
    }

    /// s1023 L1b: the conversation's floor became free (AppModel, on the voice-state edge). An outstanding floor-busy
    /// recovery asks again now instead of at its next 2 s re-check; the policy decides again (a floor busy again by
    /// then counts one more wait).
    func conversationFloorFreed() {
        guard let trigger = floorBusyTrigger, startTask == nil, floorWait.floorFreed() else { return }
        floorBusyTrigger = nil
        pendingCreateTask?.cancel()
        pendingCreateTask = nil
        log.log("dat_hfp_recovery", data: ["phase": "floor_free_edge", "trigger": .string(trigger.rawValue),
                                           "waits": .int(floorWait.waits)])
        Task { @MainActor [weak self] in await self?.requestCreate(trigger) }
    }

    /// s1023 L2a: holds an automatic create while the gate is closed; logged once per hold with the phone's state
    /// (CR-9). The phone keeps the cause it had ("Lens coming back…", which stays true: CR-8). Review fix: the floor
    /// wait ends here too (a floor-busy re-check that found the floor free and the gate closed left it outstanding, so
    /// the next free moment re-asked the held create for nothing); the gate's edges ask again.
    private func holdCreate(_ trigger: CreateTrigger, why: String, reading: LensGateReading) {
        pendingCreateTask?.cancel()
        pendingCreateTask = nil
        resetFloorWait()
        let now = Self.now()
        if createHold.hold(trigger.rawValue, why: why, now: now) {
            var data = reading.logFields
            data["phase"] = "held"
            data["trigger"] = .string(trigger.rawValue)
            data["why"] = .string(why)
            if let end = lifecycle.lastEndAt { data["since_last_end_s"] = .double(now - end) }
            log.log("dat_create_held", data: data)
        }
        lastCreateDecision = "\(trigger.rawValue): held (\(why))"
    }

    /// s1023: a held create is dropped without a release (a create of its own, a stop, the conversation's end).
    private func clearCreateHold(by: String) {
        createBypass.clear()
        guard let held = createHold.release(now: Self.now()) else { return }
        log.log("dat_create_held", data: ["phase": "cleared", "by": .string(by), "trigger": .string(held.reason),
                                          "held_s": .double((held.heldFor * 10).rounded() / 10)])
    }

    /// s1023 L2a / CR-5: the gate may have opened (AppModel: Aster in front at once, the phone locked after the 4 s
    /// settle) or the wearer asked (a Talk, show / turn the lens on: `.wearer`; a look: `.look`). A held create is asked
    /// again once, cleared first so a repeated edge finds nothing (CR-11): the edges read the gate again, the wearer's
    /// ask and a look go past it for this end (a look past the floor wait too). Returns whether it asked for a create.
    @discardableResult
    func foregroundGateOpened(by release: GateRelease, settle: Double? = nil) -> Bool {
        if release.passesGate, deviceSession == nil || sessionIsDead {
            createBypass.note(release, endAt: lifecycle.lastEndAt)
        }
        if let held = createHold.release(now: Self.now()) {
            let trigger = CreateTrigger(rawValue: held.reason) ?? .sessionEnded
            var data: [String: JSONValue] = ["phase": "released", "by": .string(release.rawValue),
                                             "trigger": .string(trigger.rawValue),
                                             "held_s": .double((held.heldFor * 10).rounded() / 10)]
            if let settle { data["settle_s"] = .double(settle) }
            log.log("dat_create_held", data: data)
            Task { @MainActor [weak self] in await self?.requestCreate(trigger) }
            return true
        }
        // A look also cuts a floor-busy wait short (its create skips the floor).
        if release.passesFloor, let trigger = floorBusyTrigger, startTask == nil {
            resetFloorWait()
            pendingCreateTask?.cancel()
            pendingCreateTask = nil
            log.log("dat_hfp_recovery", data: ["phase": "floor_skipped", "by": .string(release.rawValue),
                                               "trigger": .string(trigger.rawValue)])
            Task { @MainActor [weak self] in await self?.requestCreate(trigger) }
            return true
        }
        return false
    }

    /// s1023 CR-5: "what am I looking at" needs a started device session (GlassesCamera). A create the gate holds, or a
    /// floor-busy recovery, goes now as the wearer's look (its display start stays gated), and the look waits up to
    /// `maxWait` for the session to start. nil when no session is coming (the look fails as before). Review fix: a look
    /// that gets no session ends its pass (`CreateGateBypass.lookEnded`), so a later automatic recovery of the same end
    /// no longer skips the floor wait and the gate for a look that is over.
    func sessionForLook(maxWait: Double) async -> DeviceSession? {
        if let session = deviceSession, status == .started, !sessionIsDead { return session }
        let asked = foregroundGateOpened(by: .look)
        guard asked || startTask != nil else {
            createBypass.lookEnded()
            return nil
        }
        let deadline = Self.now() + maxWait
        while Self.now() < deadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if let session = deviceSession, status == .started, !sessionIsDead { return session }
        }
        createBypass.lookEnded()
        return nil
    }

    private func decideLogged(_ trigger: CreateTrigger) -> SessionCreateDecision {
        let decision = lifecycle.decide(trigger, conversationLive: isConversationLive, now: Self.now())
        logDecision(trigger, decision)
        return decision
    }

    private func logDecision(_ trigger: CreateTrigger, _ decision: SessionCreateDecision, deferred: Bool = false) {
        let now = Self.now()
        var data: [String: JSONValue] = [
            "trigger": .string(trigger.rawValue), "decision": .string(deferred ? "deferred" : decision.logName),
            "hfp_active": .bool(lifecycle.hfpActive), "budget_used": .int(lifecycle.budgetUsed(now: now)),
            "dwa": .string(lifecycle.dwa.logName), "conversation_live": .bool(isConversationLive),
        ]
        if let reason = decision.reason { data["reason"] = .string(reason) }
        if case .after(let seconds, _) = decision { data["after_s"] = .double(seconds) }
        if let end = lifecycle.lastEndAt { data["since_last_end_s"] = .double(now - end) }
        if let change = lifecycle.lastHFPChangeAt { data["hfp_change_age_s"] = .double(now - change) }
        if let kind = lifecycle.lastEndKind { data["last_end_kind"] = .string(kind.rawValue) }
        if lifecycle.isFlapping(now: now) { data["flapping"] = true }
        // Patch M4 wear fix: the wearer's Talk / pinch went past a "doffed" sensor reading.
        if lifecycle.doffed, lifecycle.overridesDoffedNow(trigger) { data["doff_override"] = true }
        if lifecycle.doffed, SessionLifecyclePolicy.overridesDoffed(trigger), lifecycle.doffOverrideUsed {
            data["doff_override_spent"] = true
        }
        if let steady = lifecycle.linkSteadySeconds(now: now), steady.isFinite { data["link_steady_s"] = .double(steady) }
        if lifecycle.hfpActive {
            data["hfp_recovery_used"] = .int(lifecycle.hfpRecoveriesUsed(now: now))
            data["hfp_recovery_streak"] = .int(lifecycle.hfpRecoveryStreak)
            data["app_state"] = .string(appState?() ?? "unknown")
            // s1023 L1a / CR-2: the 5 s gap after a healthy device end, and whether the breaker turned it off.
            if lifecycle.fastRecoveryArmed { data["fast_recovery"] = true }
            if lifecycle.fastRecoveryDisarmed { data["fast_disarmed"] = true }
            // s1025 quality (G1): the clean link return, and whether its breaker turned it off.
            if lifecycle.cleanLinkReturn { data["clean_return"] = true }
            if lifecycle.cleanReturnDisarmed { data["clean_disarmed"] = true }
        }
        if let lived = lifecycle.lastEndedLifetime { data["last_end_lifetime_s"] = .double((lived * 10).rounded() / 10) }
        log.log("dat_create_decision", data: data)
        lastCreateDecision = "\(trigger.rawValue): \(decision.logName)" + (decision.reason.map { " (\($0))" } ?? "")
    }

    /// Runs createAndStart as the single in-flight start.
    /// The create is counted (`lifecycle.noteCreate`, the automatic budget and the DWA
    /// pendingVerify step) inside `createAndStart`, only once `createSession` succeeded: a create
    /// that fails before any session exists on the glasses (not registered, no eligible device,
    /// link down, update required) spends no budget (review fix).
    /// s1023 CR-8: `wearerAsked` marks the session the wearer's own (`sessionCreateWearerAsked`).
    private func runStart(_ trigger: CreateTrigger, wearerAsked: Bool) async throws {
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            try await self.createAndStart(trigger: trigger, wearerAsked: wearerAsked)
        }
        startTask = task
        defer {
            if startTask == task { startTask = nil }
            followUpAfterStart()
        }
        try await task.value
    }

    /// Patch M3 review: a create that ends without a session while HFP is up and the conversation is live asks
    /// the paced HFP-up policy once (`StartFollowUp`): the cold Talk's create can outlive the race and the gate,
    /// HFP comes up while it is in flight (the HFP-up edge asks for nothing then), and when it later fails
    /// (start_timeout, stopped_during_start) nothing used to ask again until the wearer paused (N1's symptom).
    private func followUpAfterStart() {
        let skipped = hfpUpSkippedForStart
        if startTask == nil { hfpUpSkippedForStart = false }
        let ask = StartFollowUp.shouldAsk(sessionUp: deviceSession != nil && !sessionIsDead,
                                          hfpActive: lifecycle.hfpActive, conversationLive: isConversationLive,
                                          autoRestart: autoRestart,
                                          scheduled: pendingCreateTask != nil || waitingTrigger != nil || startTask != nil,
                                          hfpEdgeSkipped: skipped,
                                          lensNeverUp: lifecycle.lensNeverUpThisConversation,
                                          alreadyAsked: startFollowUpAsked)
        guard ask else { return }
        startFollowUpAsked = true
        log.log("dat_hfp_recovery", data: ["phase": "start_failed_follow_up", "edge_skipped": .bool(skipped),
                                           "lens_never_up": .bool(lifecycle.lensNeverUpThisConversation),
                                           "last_end_kind": lifecycle.lastEndKind.map { .string($0.rawValue) } ?? .null])
        Task { @MainActor [weak self] in await self?.requestCreate(.sessionEnded) }
    }

    /// Stops the session. Idempotent. Capabilities attached to it are dead
    /// afterwards; callers detach them (LensDisplay.detach etc.).
    func stop() {
        wantsSession = false
        userDisconnected = true
        pendingCreateTask?.cancel()
        pendingCreateTask = nil
        waitingTrigger = nil
        resetFloorWait()
        clearCreateHold(by: "stop")
        flapRecheckTask?.cancel()
        flapRecheckTask = nil
        autoReturn.disarm()
        deadStopTask?.cancel()
        deadStopTask = nil
        resumeStartWaiter(.stopped)
        log.log("dat_session_stop", data: ["had_session": .bool(deviceSession != nil)])
        guard let session = deviceSession else {
            if status != .none && status != .stopped { setStatus(.stopped) }
            return
        }
        stopRequested = true
        session.stop()
        endSession(reason: "requested")
        noteSessionEnded(.requested, error: nil, appState: appState?())
    }

    private func createAndStart(trigger: CreateTrigger, wearerAsked: Bool) async throws {
        let reason = trigger.rawValue
        let wearables = Wearables.shared
        guard wearables.registrationState == .registered else {
            log.log("dat_session_start_error", data: ["error": "not_registered", "reason": .string(reason)])
            throw GlassesSessionError.notRegistered
        }
        let t0 = ProbeClock.monoNs()
        log.log("dat_session_start_begin", data: ["reason": .string(reason)])

        // Wait (bounded) for the display-capable selector to have a device,
        // otherwise createSession throws noEligibleDevice (display-access skill).
        guard let deviceId = await waitForActiveDevice(timeout: deviceWaitSeconds), let selector else {
            log.log("dat_session_start_error", data: ["error": "no_eligible_device", "reason": .string(reason)])
            // Selector eligibility stayed nil: one notice per wear, no blind retry (§4.4).
            applyWear(wearPolicy.eligibilityNil(), cause: "eligibility_nil")
            throw GlassesSessionError.noEligibleDevice
        }
        try await checkDeviceReady(deviceId, reason: reason)
        // Patch M2 K2: the selector still names no device (c0580d97 after re-registration): the one
        // known display-capable device gets a selector of its own.
        let chosen: any DeviceSelector
        if selector.activeDevice == deviceId {
            chosen = selector
        } else {
            chosen = SpecificDeviceSelector(device: deviceId)
            log.log("dat_device_fallback", data: ["reason": .string(reason), "known_devices": .int(knownDeviceIds.count)])
        }

        let session: DeviceSession
        do {
            session = try wearables.createSession(deviceSelector: chosen)
        } catch {
            noteError(error)
            log.log("dat_session_start_error", data: ["error": .string(error.description), "phase": "create"])
            if error == .noEligibleDevice { throw GlassesSessionError.noEligibleDevice }
            throw GlassesSessionError.sdk(error.description)
        }
        lifecycle.noteCreate(trigger, now: Self.now())
        displayStartedThisSession = false
        deviceSession = session
        sessionCreateWearerAsked = wearerAsked
        stopRequested = false
        sessionIsDead = false
        lastError = nil
        lastErrorCase = nil
        needsGlassesAppUpdate = false
        blockingError = nil
        lifecycle.blockingError = nil
        log.log("dat_session_created", data: ["device": .string(session.deviceId)])

        // Subscribe before start() so no initial transition is missed.
        sessionTasks.forEach { $0.cancel() }
        sessionTasks = [
            Task { [weak self] in
                for await state in session.stateStream() {
                    self?.handleSessionState(state, session: session)
                }
            },
            Task { [weak self] in
                for await error in session.errorStream() {
                    self?.handleSessionError(error, session: session)
                }
            },
        ]

        do {
            try session.start()
        } catch {
            noteError(error)
            log.log("dat_session_start_error", data: ["error": .string(error.description), "phase": "start"])
            endSession(reason: "start_failed")
            policyEnded(.stoppedNoReason)
            throw GlassesSessionError.sdk(error.description)
        }

        let reached = await waitForStarted(session, timeout: startWaitSeconds)
        let ms = ProbeClock.ms(from: t0, to: ProbeClock.monoNs())
        switch reached {
        case .started, .paused:
            // `.paused`: started then immediately paused by the glasses: keep it (docs).
            let now = Self.now()
            var data: [String: JSONValue] = ["device": .string(session.deviceId), "ms": .double(ms),
                                             "reason": .string(reason), "trigger": .string(reason),
                                             "hfp_active": .bool(lifecycle.hfpActive),
                                             "app_state": .string(appState?() ?? "unknown"),
                                             "dwa": .string(lifecycle.dwa.logName)]
            if reached == .paused { data["paused"] = true }
            if lifecycle.currentCreatedWithHFP { data["hfp_recovery"] = true }
            if lifecycle.currentFastRecovery { data["fast_recovery"] = true }
            if sessionCreateWearerAsked { data["wearer_asked"] = true }
            if let end = lifecycle.lastEndAt { data["since_last_end_s"] = .double(now - end) }
            log.log("dat_session_started", data: data)
            lifecycle.sessionStarted(now: now)
            sessionStartedAt = now
            hfpUpSkippedForStart = false
            resetFloorWait()
            clearCreateHold(by: "create")
            lastSessionTransitionMonoNs = ProbeClock.monoNs()
            wearSessions.append(GlassesSessionRecord(startedAt: now, trigger: reason))
            if wearSessions.count > 20 { wearSessions.removeFirst(wearSessions.count - 20) }
        default:
            let timedOut = reached != .stopped
            log.log("dat_session_start_error", data: [
                "error": .string(timedOut ? "start_timeout" : (lastError ?? "stopped_during_start")),
                "state": .string(String(describing: reached)), "ms": .double(ms),
            ])
            if deviceSession === session {
                stopRequested = true
                session.stop()
                endSession(reason: timedOut ? "start_timeout" : "stopped_during_start")
            }
            // A failed create is an end too: the next create waits the minimum gap.
            policyEnded(.stoppedNoReason)
            throw timedOut ? GlassesSessionError.startTimeout
                           : GlassesSessionError.sdk(lastError ?? "stopped_during_start")
        }
    }

    /// Display-access skill: create the session only once the device reports
    /// `linkState == .connected` and `compatibility() == .compatible`. Waits
    /// (bounded) for the link; refuses an update-required device.
    private func checkDeviceReady(_ id: String, reason: String) async throws {
        let deadline = ProbeClock.monoNs() + UInt64(deviceWaitSeconds * 1_000_000_000)
        var device = Wearables.shared.deviceForIdentifier(id)
        while device?.linkState != .connected, ProbeClock.monoNs() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
            device = Wearables.shared.deviceForIdentifier(id)
        }
        guard let device else {
            log.log("dat_session_start_error", data: ["error": "device_not_found", "reason": .string(reason)])
            throw GlassesSessionError.noEligibleDevice
        }
        guard device.linkState == .connected else {
            log.log("dat_session_start_error", data: ["error": "device_not_connected", "reason": .string(reason),
                                                      "link": .string(String(describing: device.linkState))])
            throw GlassesSessionError.deviceNotConnected
        }
        let compatibility = device.compatibility()
        switch compatibility {
        case .deviceUpdateRequired:
            needsFirmwareUpdate = true
            blockingError = "deviceUpdateRequired"
            lifecycle.blockingError = blockingError
            log.log("dat_session_start_error", data: ["error": "firmware_update_required", "reason": .string(reason)])
            continuation.yield(.sessionError("Glasses firmware update required"))
            applyWear(wearPolicy.deviceError("deviceUpdateRequired", conversationLive: isConversationLive, now: Self.now()),
                      cause: "compat_device_update")
            throw GlassesSessionError.firmwareUpdateRequired
        case .sdkUpdateRequired:
            needsSDKUpdate = true
            blockingError = "sdkUpdateRequired"
            lifecycle.blockingError = blockingError
            log.log("dat_session_start_error", data: ["error": "sdk_update_required", "reason": .string(reason)])
            continuation.yield(.sessionError("This app's glasses SDK must be updated"))
            applyWear(wearPolicy.deviceError("sdkUpdateRequired", conversationLive: isConversationLive, now: Self.now()),
                      cause: "compat_sdk_update")
            throw GlassesSessionError.sdkUpdateRequired
        default:
            // `.compatible`, or `.undefined` (the SDK's default before it knows) or a
            // future case: let createSession decide.
            needsFirmwareUpdate = false
            needsSDKUpdate = false
            log.log("dat_device_ready", data: ["device": .string(id),
                                                "compat": .string(String(describing: compatibility))])
        }
    }

    // MARK: - Waits (main actor, single waiter each; only one start runs at a time)

    private func waitForActiveDevice(timeout: Double) async -> String? {
        if let id = activeDeviceId ?? selector?.activeDevice { activeDeviceId = id; return id }
        // Patch M2 K2: no active device from the selector: one known display-capable device.
        if let id = DeviceReadiness.candidate(activeId: nil, known: knownGlasses()),
           Wearables.shared.deviceForIdentifier(id)?.linkState == .connected {
            return id
        }
        resumeDeviceWaiter(nil)
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            if !Task.isCancelled { self?.resumeDeviceWaiter(nil) }
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { deviceWaiter = $0 }
    }

    private func resumeDeviceWaiter(_ id: String?) {
        guard let waiter = deviceWaiter else { return }
        deviceWaiter = nil
        waiter.resume(returning: id)
    }

    private func waitForStarted(_ session: DeviceSession, timeout: Double) async -> DeviceSessionState {
        if session.state == .started || session.state == .paused { return session.state }
        resumeStartWaiter(.idle)
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            if !Task.isCancelled { self?.resumeStartWaiter(session.state == .stopped ? .stopped : .starting) }
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { startWaiter = $0 }
    }

    private func resumeStartWaiter(_ state: DeviceSessionState) {
        guard let waiter = startWaiter else { return }
        startWaiter = nil
        waiter.resume(returning: state)
    }

    // MARK: - SDK callbacks (main actor)

    private func handleRegistration(_ state: RegistrationState) {
        let mapped: GlassesRegistration
        switch state {
        case .unavailable: mapped = .unavailable
        case .available: mapped = .available
        case .registering: mapped = .registering
        case .registered: mapped = .registered
        }
        let changed = mapped != registration
        let previous = registration
        registration = mapped
        if changed, let why = SelectorRebuildPolicy.rebuildReason(.registration(from: previous.rawValue, to: mapped.rawValue),
                                                                  selectorHasDevice: selector?.activeDevice != nil) {
            rebuildSelector(reason: why)
        }
        log.log("dat_registration", data: ["state": .string(mapped.rawValue), "changed": .bool(changed)])
        continuation.yield(.registration(mapped))
        if changed, mapped == .available || mapped == .unavailable, deviceSession != nil {
            log.log("dat_session_stop", data: ["reason": "registration_lost"])
            stop()
            userDisconnected = false   // not the wearer's choice: requestCreate checks registration anyway
        }
    }

    private func handleDevices(_ ids: [String]) {
        log.log("dat_devices", data: ["count": .int(ids.count), "ids": .array(ids.map { .string($0) })])
        continuation.yield(.devices(ids))
        let devicesChanged = ids != knownDeviceIds
        let previousCount = knownDeviceIds.count
        knownDeviceIds = ids
        if devicesChanged { voiceInvocationInputsChanged(reason: "devices") }
        let known = Set(ids)
        for id in deviceTokens.keys where !known.contains(id) {
            deviceTokens[id] = nil
            deviceInfo[id] = nil
        }
        for id in ids where deviceTokens[id] == nil {
            guard let device = Wearables.shared.deviceForIdentifier(id) else { continue }
            publish(device: device, cause: "discovered")
            deviceTokens[id] = device.addDeviceStateListener { [weak self] _ in
                Task { @MainActor in self?.publish(device: device, cause: "state") }
            }
        }
        // Patch M2 K2: the device list came back (after a link loss / re-registration).
        if let why = SelectorRebuildPolicy.rebuildReason(.devices(from: previousCount, to: ids.count),
                                                         selectorHasDevice: selector?.activeDevice != nil) {
            rebuildSelector(reason: why)
        }
    }

    private func handleActiveDevice(_ id: String?) {
        let changed = id != activeDeviceId
        activeDeviceId = id
        if changed { log.log("dat_active_device", data: ["device": id.map { .string($0) } ?? .null]) }
        if id != nil { resumeDeviceWaiter(id) }
        if changed { voiceInvocationInputsChanged(reason: "active_device") }
        // A2 R1: the selector getting its device is often the last piece of "ready".
        if changed, let id, let info = deviceInfo[id] { evaluateAutoReturn(info, cause: "active_device") }
    }

    private func publish(device: Device, cause: String) {
        let info = GlassesDeviceInfo(
            identifier: device.identifier,
            name: device.nameOrId(),
            type: device.deviceType().rawValue,
            supportsDisplay: device.supportsDisplay(),
            link: String(describing: device.linkState),
            compatibility: String(describing: device.compatibility()),
            batteryLevel: device.batteryLevel,
            don: String(describing: device.donState),
            hinge: String(describing: device.hingeState),
            thermal: String(describing: device.thermalLevel))
        let previous = deviceInfo[info.identifier]
        guard previous != info else { return }
        deviceInfo[info.identifier] = info
        let linkAsked = noteLinkChange(previous: previous, info: info)
        var data: [String: JSONValue] = [
            "device": .string(info.identifier), "type": .string(info.type), "cause": .string(cause),
            "display": .bool(info.supportsDisplay), "link": .string(info.link),
            "compat": .string(info.compatibility), "don": .string(info.don),
            "hinge": .string(info.hinge), "thermal": .string(info.thermal),
        ]
        if let battery = info.batteryLevel { data["battery"] = .int(battery) }
        if let previous, previous.hinge != info.hinge { data["hinge_changed_from"] = .string(previous.hinge) }
        log.log("dat_device_state", data: data)
        continuation.yield(.deviceState(info))
        // Patch M2 K2: a create waiting for a device (the selector still names none) takes the one known
        // display-capable device once its link is up (c0580d97: no_eligible_device 3.4 s after link-up).
        if deviceWaiter != nil, info.link == "connected", selector?.activeDevice == nil,
           DeviceReadiness.candidate(activeId: nil, known: knownGlasses()) == info.identifier {
            log.log("dat_device_fallback", data: ["phase": "waiter", "cause": .string(cause)])
            resumeDeviceWaiter(info.identifier)
        }
        let wearAsked = applyDeviceState(device: device, previous: previous)
        // A2 R1/R2: the ready / hinge-open / don edge. Skipped when this same change already asked
        // (link back, or a trigger waiting for the don): one request per change.
        evaluateAutoReturn(info, cause: cause, alreadyAsked: linkAsked || wearAsked)
    }

    /// The session's (or selector's) device link: disconnected -> connected is what a power cycle
    /// looks like; it re-arms a wedged DWA and asks for a session (FIX_PLAN §2.2 step 4).
    /// Returns true when it asked for a session (`.linkBack`).
    @discardableResult
    private func noteLinkChange(previous: GlassesDeviceInfo?, info: GlassesDeviceInfo) -> Bool {
        // Review fix: the voice-invocation stream's own device (which may be `knownDevices.first`, not the
        // relevant one) came back: restart the stream with a fresh backoff, before the relevance guard.
        if VoiceInvocationPolicy.rearmsOnLinkBack(previousLink: previous?.link, link: info.link, device: info.identifier,
                                                  streamDevice: voiceInvocationDevice, target: voiceInvocationTarget) {
            voiceInvocationBook.reset()
            voiceInvocationRearm?.cancel()
            voiceInvocationRearm = nil
            log.log("voice_invocation", data: ["phase": "link_back", "device": .string(info.identifier)])
            updateVoiceInvocations(force: true, reason: "link")
        }
        let relevant = deviceSession?.deviceId ?? activeDeviceId
        guard info.identifier == relevant || relevant == nil else { return false }
        let connected = info.link == "connected"
        let wasConnected = previous.map { $0.link == "connected" } ?? lifecycle.linkConnected
        guard connected != wasConnected else { return false }
        let flapStarted = lifecycle.linkChanged(connected: connected, now: Self.now())
        log.log("dat_link", data: ["connected": .bool(connected), "dwa": .string(lifecycle.dwa.logName)])
        if flapStarted {
            // Patch M2 K5 (audit C7): stop adding creates to a flapping link. s1025 r3: `drops` are the drops that started
            // the hold; the take-offs in the window (the don read doffed at the drop) are logged apart.
            let counted = lifecycle.flapCountedDrops
            log.log("dat_flapping", data: ["drops": .int(counted),
                                           "take_off_drops": .int(lifecycle.linkDrops.count - counted),
                                           "window_s": .double(SessionLifecyclePolicy.flapWindow),
                                           "hold_s": .double(SessionLifecyclePolicy.flapHold),
                                           "conversation_live": .bool(isConversationLive)])
        }
        if !connected {
            if deviceSession == nil, isConversationLive { onLensCause?(.disconnected) }
            return false
        }
        onLinkConnected?()
        guard deviceSession == nil || sessionIsDead else { return false }
        Task { @MainActor [weak self] in await self?.requestCreate(.linkBack) }
        return true
    }

    private func handleSessionState(_ state: DeviceSessionState, session: DeviceSession) {
        guard session === deviceSession else {
            log.log("dat_state", data: ["state": .string(String(describing: state)), "stale": true])
            return
        }
        let mapped = Self.map(state)
        log.log("dat_state", data: ["state": .string(mapped.rawValue), "device": .string(session.deviceId)])
        let previousStatus = status
        setStatus(mapped)
        switch state {
        case .started, .paused:
            resumeStartWaiter(state)
            // Only transitions of a running session are system pauses / resumes (§4.2) [HW H8].
            if previousStatus == .started || previousStatus == .paused {
                applyWear(wearPolicy.sessionStateChanged(mapped.rawValue, conversationLive: isConversationLive, now: Self.now()),
                          cause: "session_\(mapped.rawValue)")
            }
        case .stopped:
            resumeStartWaiter(.stopped)
            let unrequested = !stopRequested
            let wasDead = sessionIsDead
            // Patch M2 K10 (audit C10): read the display state BEFORE teardown changes it.
            let displayAtStop = displayStartedThisSession || (displayStarted?() ?? false)
            endSession(reason: unrequested ? "device" : "requested")
            _ = wearPolicy.sessionStateChanged("stopped", conversationLive: isConversationLive, now: Self.now())
            if unrequested {
                handleUnrequestedStop(session: session, wasDead: wasDead, displayWasStarted: displayAtStop)
            }
        case .idle, .starting, .stopping:
            break
        }
    }

    private func handleSessionError(_ error: DeviceSessionError, session: DeviceSession) {
        guard session === deviceSession else { return }
        noteError(error)
        let name = Self.caseName(error)
        lastErrorCase = (name, ProbeClock.monoNs())
        log.log("dat_error", data: ["error": .string(error.description), "case": .string(name)])
        continuation.yield(.sessionError(error.description))
        if name == "dwaUnavailable" { dwaFault(source: "sdk") }
        applyWear(wearPolicy.deviceError(name, conversationLive: isConversationLive, now: Self.now()), cause: "error_\(name)")
    }

    private func noteError(_ error: DeviceSessionError) {
        lastError = error.description
        if case .datAppOnTheGlassesUpdateRequired = error { needsGlassesAppUpdate = true }
        switch error {
        case .thermalCritical, .thermalEmergency, .peakPowerShutdown, .batteryCritical,
             .datAppOnTheGlassesUpdateRequired, .insufficientSDKVersion:
            blockingError = Self.caseName(error)
            lifecycle.blockingError = blockingError
        default:
            break
        }
    }

    // MARK: - Teardown, stop classification, DWA recovery (FIX_PLAN §1-§3)

    /// Forgets the current session (does not call `stop()` on it).
    private func endSession(reason: String) {
        sessionTasks.forEach { $0.cancel() }
        sessionTasks.removeAll()
        let had = deviceSession != nil
        deviceSession = nil
        sessionCreateWearerAsked = false
        stopRequested = false
        sessionIsDead = false
        deadStopTask?.cancel()
        deadStopTask = nil
        if status != .stopped { setStatus(.stopped) }
        if had {
            log.log("dat_session_end", data: ["reason": .string(reason)])
            lastSessionTransitionMonoNs = ProbeClock.monoNs()
        }
    }

    /// s1023 CR-2: an end in the policy; logs the one-strike breaker when this end tripped it.
    /// s1025 r2 (item 5): `doffedAtStop`: the device's don read `doffed` at the stop (the clean return's breaker counts
    /// that as the glasses coming off, whatever the classification).
    private func policyEnded(_ kind: SessionEndKind, doffedAtStop: Bool = false) {
        let was = lifecycle.fastRecoveryDisarmed
        let wasClean = lifecycle.cleanReturnDisarmed
        lifecycle.sessionEnded(kind, now: Self.now(), doffedAtStop: doffedAtStop)
        logIfFastDisarmed(wasDisarmed: was)
        logIfCleanDisarmed(wasDisarmed: wasClean)
    }

    /// s1025 quality (G1): `dat_hfp_recovery {phase: clean_disarmed, why}` once, when the clean return's breaker tripped.
    private func logIfCleanDisarmed(wasDisarmed: Bool) {
        guard !wasDisarmed, lifecycle.cleanReturnDisarmed else { return }
        log.log("dat_hfp_recovery", data: ["phase": "clean_disarmed",
                                           "why": .string(lifecycle.cleanReturnDisarmedWhy ?? "unknown")])
    }

    /// s1023 CR-2: `dat_hfp_recovery {phase: fast_disarmed, why}` once, when a policy input just tripped the breaker
    /// (the 10 / 30 / 90 s rules apply from now on).
    private func logIfFastDisarmed(wasDisarmed: Bool) {
        guard !wasDisarmed, lifecycle.fastRecoveryDisarmed else { return }
        log.log("dat_hfp_recovery", data: ["phase": "fast_disarmed",
                                           "why": .string(lifecycle.fastRecoveryDisarmedWhy ?? "unknown")])
    }

    /// Records an end in the policy and the wear's session list.
    private func noteSessionEnded(_ kind: SessionEndKind, error: String?, appState: String?, doffedAtStop: Bool = false) {
        let now = Self.now()
        policyEnded(kind, doffedAtStop: doffedAtStop)
        if let i = wearSessions.indices.last, wearSessions[i].endedAt == nil {
            wearSessions[i].endedAt = now
            wearSessions[i].endKind = kind.rawValue
            wearSessions[i].error = error
            wearSessions[i].appState = appState
        }
        sessionStartedAt = nil
    }

    /// A stop the app did not request: classify it, tell the conversation and the lens, and ask
    /// for a new session only when a conversation is live (otherwise lazy: the next trigger).
    private func handleUnrequestedStop(session: DeviceSession, wasDead: Bool, displayWasStarted: Bool) {
        let device = Wearables.shared.deviceForIdentifier(session.deviceId)
        let link = device.map { String(describing: $0.linkState) } ?? "unknown"
        let hinge = device.map { Self.name($0.hingeState) } ?? wearPolicy.hinge
        let don = device.map { Self.name($0.donState) } ?? wearPolicy.don
        unrequestedStop(link: link, hinge: hinge, don: don, wasDead: wasDead, displayWasStarted: displayWasStarted)
    }

    /// The unrequested stop from the device's link, hinge and don at the stop (s1025 r2: apart from the SDK reads, so a
    /// hosted test drives this very code).
    private func unrequestedStop(link: String, hinge: String, don: String, wasDead: Bool, displayWasStarted: Bool) {
        let now = Self.now()
        let nowNs = ProbeClock.monoNs()
        let recentError = lastErrorCase.flatMap { ProbeClock.ms(from: $0.monoNs, to: nowNs) <= 200 ? $0.name : nil }
        let kind = WearPolicy.classifyUnrequestedStop(hinge: hinge, link: link, don: don, errorCaseWithin200ms: recentError)
        let live = isConversationLive
        let app = appState?() ?? "unknown"
        var data: [String: JSONValue] = [
            "kind": .string(kind.rawValue), "error": recentError.map { .string($0) } ?? .null,
            "link": .string(link), "hinge": .string(hinge), "don": .string(don), "app_state": .string(app),
            "hfp_active": .bool(lifecycle.hfpActive), "display_started": .bool(displayWasStarted),
            "display_live_at_log": .bool(displayStarted?() ?? false),
            "conversation_live": .bool(live), "was_dead": .bool(wasDead),
        ]
        if let started = sessionStartedAt { data["lifetime_s"] = .double(now - started) }
        // Patch M1: was this an HFP-up recovery session, and how long had HFP been steady.
        data["created_with_hfp"] = .bool(lifecycle.currentCreatedWithHFP)
        if let change = lifecycle.lastHFPChangeAt { data["hfp_change_age_s"] = .double(now - change) }
        log.log("dat_stop_classified", data: data)
        lastStop = GlassesStopRecord(at: now, kind: kind.rawValue, error: recentError, appState: app)
        noteSessionEnded(wasDead ? .dwaUnavailable : kind.endKind, error: recentError, appState: app,
                         doffedAtStop: don == "doffed")   // s1025 r2 (item 5)
        if kind != .folded {
            var cause = WearPolicy.lossCause(for: kind)
            if lifecycle.dwaIsDown { cause = lifecycle.dwaLossCause }
            onLensCause?(cause)
        }
        applyWear(wearPolicy.sessionStopped(kind, conversationLive: live, usesDATSpeech: usesDATSpeech?() ?? false, now: now),
                  cause: "session_stopped_\(kind.rawValue)")
        if wasDead || lifecycle.dwaIsDown {
            Task { @MainActor [weak self] in await self?.requestCreate(.dwaRecovery) }
        } else if live, kind != .folded {
            // Patch M2 K3: its own trigger name (was `conversationPaused`).
            Task { @MainActor [weak self] in await self?.requestCreate(.sessionEnded) }
        }
    }

    /// A DWA fault (FIX_PLAN §2.1-§2.2): `dwaUnavailable` from the SDK, or two display starts
    /// without `.started` ("display_unresponsive"). No display call is made while it is down.
    private func dwaFault(source: String) {
        let now = Self.now()
        let before = lifecycle.dwa
        let wasDisarmed = lifecycle.fastRecoveryDisarmed
        lifecycle.dwaReported(false, now: now)
        logIfFastDisarmed(wasDisarmed: wasDisarmed)
        var data: [String: JSONValue] = ["source": .string(source), "hfp_active": .bool(lifecycle.hfpActive),
                                         "dwa": .string(lifecycle.dwa.logName), "before": .string(before.logName)]
        if let started = sessionStartedAt { data["session_age_s"] = .double(now - started) }
        log.log("dwa_unreachable", data: data)
        onLensCause?(lifecycle.dwaLossCause)
        if source != "sdk" { emit(.lensLost(.lensOff)) }   // the SDK path's error table emits it
        stopWhenQuiet(reason: "dwa_unavailable")
    }

    /// LensDisplay saw two starts in a row without `.started` (via LensController / AppModel).
    func displayUnresponsive() {
        guard deviceSession != nil else { return }
        dwaFault(source: "display_unresponsive")
    }

    /// Every finished `display.start()`: a start that reached `.started` proves the DWA healthy; a
    /// failed first start in a recovery session (`pendingVerify`) means it is wedged.
    /// s1023 CR-2: the first finished start of a fast-recovery session also decides whether the fast path stays on
    /// (`verdict` "cancelled" is the app's own stop, not the glasses).
    func displayStartResult(ok: Bool, verdict: String = "") {
        let now = Self.now()
        if ok, deviceSession != nil { displayStartedThisSession = true }
        if deviceSession != nil, verdict != "cancelled" {
            let wasDisarmed = lifecycle.fastRecoveryDisarmed
            let wasClean = lifecycle.cleanReturnDisarmed
            lifecycle.displayStartFinished(ok: ok)
            logIfFastDisarmed(wasDisarmed: wasDisarmed)
            logIfCleanDisarmed(wasDisarmed: wasClean)
        }
        if ok {
            guard lifecycle.dwa != .ok else { return }
            let wasDown = lifecycle.dwaIsDown || { if case .pendingVerify = lifecycle.dwa { return true }; return false }()
            lifecycle.dwaReported(true, now: now)
            log.log("dwa_healthy", data: ["was_down": .bool(wasDown)])
            if wasDown { onLensCause?(nil) }
            return
        }
        if case .pendingVerify = lifecycle.dwa { dwaFault(source: "recovery_start_failed") }
    }

    /// FIX_PLAN §2.2 step 1: mark the session dead (no capability is used) and stop it at the next
    /// HFP-quiet moment, or at conversation end. Never in the middle of HFP.
    func stopWhenQuiet(reason: String) {
        guard deviceSession != nil else { return }
        sessionIsDead = true
        let now = Self.now()
        if lifecycle.mayStopSession(now: now) {
            stopDeadSession(reason: reason, recreate: true)
            return
        }
        log.log("dat_session_stop_deferred", data: ["reason": .string(reason), "hfp_active": .bool(lifecycle.hfpActive)])
        scheduleDeadStopCheck()
    }

    private func scheduleDeadStopCheck() {
        guard sessionIsDead, let remaining = lifecycle.stopQuietRemaining(now: Self.now()) else { return }
        deadStopTask?.cancel()
        deadStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000) + 50_000_000)
            guard let self, !Task.isCancelled, self.sessionIsDead else { return }
            self.deadStopTask = nil
            if self.lifecycle.mayStopSession(now: Self.now()) {
                self.stopDeadSession(reason: "dwa_unavailable", recreate: true)
            }
        }
    }

    /// Stops the dead session now (HFP quiet). Then, unless wedged, one recovery create is asked
    /// for (the policy waits out the 30 s).
    private func stopDeadSession(reason: String, recreate: Bool) {
        guard let session = deviceSession else { sessionIsDead = false; return }
        log.log("dat_session_stop", data: ["reason": .string(reason), "dead": true])
        stopRequested = true
        session.stop()
        endSession(reason: reason)
        noteSessionEnded(.dwaUnavailable, error: "dwaUnavailable", appState: appState?())
        guard recreate else { return }
        Task { @MainActor [weak self] in await self?.requestCreate(.dwaRecovery) }
    }

    /// The conversation ended (OFF / ENDED): a dead session waiting for quiet may stop now.
    /// s1023: a create held for the conversation's lens is dropped (the next trigger asks lazily, as before).
    func conversationEnded() {
        lifecycle.conversationFinished()
        clearCreateHold(by: "conversation_end")
        if sessionIsDead { scheduleDeadStopCheck() }
    }

    /// Patch M3b: a conversation began (cold Talk, before voice opens HFP; also the voice state's cold -> live
    /// edge). Idempotent. A lens that is not up during it can be recovered with HFP up (SessionLifecyclePolicy).
    func conversationStarted() {
        guard !lifecycle.conversationActive else { return }
        lifecycle.conversationBegan()
        startFollowUpAsked = false
        log.log("dat_conversation_lens", data: ["phase": "began", "lens_up": .bool(lifecycle.lensUpThisConversation),
                                                "last_end_kind": lifecycle.lastEndKind.map { .string($0.rawValue) } ?? .null])
    }

    /// AppModel forwards `AudioRouteEvent.hfpChanged` (FIX_PLAN §1.4).
    func hfpChanged(active: Bool) {
        let now = Self.now()
        lifecycle.hfpChanged(active: active, now: now)
        // Patch M3 review: a new HFP episode gets its own follow-up; a create in flight at the up edge is asked
        // after when it ends without a session (`followUpAfterStart`).
        startFollowUpAsked = false
        hfpUpSkippedForStart = active && startTask != nil && isConversationLive
        if active {
            // Voice is live with no lens session. Patch M2 K4: "Lens coming back…" only when an HFP
            // recovery can follow (else Reconnect lens, which is allowed with HFP up, K1).
            // Patch M3b: also when the lens has not been up in this conversation (a failed first create, or none).
            if deviceSession == nil, isConversationLive, autoRestart,
               lifecycle.lastEndKind != nil || lifecycle.lensNeverUpThisConversation {
                let decision = lifecycle.hfpRecoveryDecision(.sessionEnded, conversationLive: true, now: now)
                // s1025 quality (G1): HFP up while the link is still down (55 ms before it on 25 Oct) keeps today's cause;
                // the link's own edge decides (never "Lens paused after several drops" after one drop).
                switch SessionLifecyclePolicy.hfpUpCause(linkConnected: lifecycle.linkConnected, decision: decision) {
                case .waitingForPause?:
                    onLensCause?(.waitingForPause)
                    // The recovery needs a trigger to run (an edge, not a poll): ask once unless a
                    // re-decision is already scheduled.
                    if pendingCreateTask == nil, startTask == nil {
                        startFollowUpAsked = true   // Patch M3 review: this episode's one ask
                        Task { @MainActor [weak self] in await self?.requestCreate(.sessionEnded) }
                    }
                case let cause?:
                    onLensCause?(cause)
                case nil:
                    log.log("dat_hfp_recovery", data: ["phase": "hfp_before_link"])
                }
            }
            return
        }
        if sessionIsDead { scheduleDeadStopCheck() }
        if let trigger = waitingTrigger {
            // A2 R2: an HFP-active refusal re-asks on the HFP-down edge; the policy waits out the
            // 3 s quiet with one scheduled re-decision.
            waitingTrigger = nil
            autoReturn.note("reask", trigger, now: Self.now())
            logAutoReturn("reask", trigger, cause: "hfp_down")
            Task { @MainActor [weak self] in await self?.requestCreate(trigger) }
        }
    }

    /// Waits (bounded) until the last session create / stop is at least `quiet` seconds old, so
    /// HFP does not come up right after a transition (FIX_PLAN §1.4). Returns the ms waited.
    /// A create still in flight (`startTask`, inside `waitForActiveDevice` / `checkDeviceReady` /
    /// `waitForStarted`) is a transition too (review fix): it is awaited for at most
    /// `inFlightMaxWait`, then the quiet rule applies from its completion. Logs
    /// `conv_hfp_gate_wait_ms {reason: "create_in_flight"}` for that part.
    /// Patch M3 review: `holdUntilNs` (a cold Talk's `ColdTalkHold` deadline) bounds the whole wait: the in-flight
    /// part only gets what is left after a full quiet wait, and the quiet wait is capped by what is left.
    func waitForQuietAfterTransition(quiet: Double = SessionLifecyclePolicy.hfpQuiet, maxWait: Double = 3,
                                     inFlightMaxWait: Double = 8, holdUntilNs: UInt64? = nil) async -> Double {
        func remaining() -> Double? {
            holdUntilNs.map { until in
                let now = ProbeClock.monoNs()
                return now >= until ? 0 : Double(until - now) / 1e9
            }
        }
        var waitedMs = 0.0
        if startTask != nil || talkLensCreatePending {
            // Polled, not awaited: awaiting an unstructured task's value cannot be bounded.
            let t0 = ProbeClock.monoNs()
            let cap = ColdTalkHold.inFlightCap(remaining: remaining(), inFlightMax: inFlightMaxWait, quietMax: maxWait)
            let deadline = t0 + UInt64(max(0, cap) * 1_000_000_000)
            while startTask != nil || talkLensCreatePending, ProbeClock.monoNs() < deadline, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            waitedMs = ProbeClock.ms(from: t0, to: ProbeClock.monoNs())
            log.log("conv_hfp_gate_wait_ms", data: ["ms": .double(waitedMs), "reason": "create_in_flight",
                                                    "finished": .bool(startTask == nil && !talkLensCreatePending)])
        }
        guard let last = lastSessionTransitionMonoNs else { return waitedMs }
        let age = ProbeClock.ms(from: last, to: ProbeClock.monoNs()) / 1000
        let wait = ColdTalkHold.quietWait(age: age, quiet: quiet, quietMax: maxWait, remaining: remaining())
        guard wait > 0 else { return waitedMs }
        try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        return waitedMs + wait * 1000
    }

    private func updateLensCauseForRefusal(_ reason: String) {
        switch reason {
        case "budget_spent": onLensCause?(.reconnectPaused)
        case "dwa_wedged": onLensCause?(.glassesAppStuck)
        // Patch M2 K4 (audit C5): no automatic recovery follows these while HFP stays up, and pausing
        // rarely drops it: say so, with Reconnect lens (allowed with HFP up, K1).
        case "hfp_active", "hfp_recovery_spent": if isConversationLive { onLensCause?(.reconnectPaused) }
        case "flapping": if isConversationLive { onLensCause?(.disconnected) }
        case "doffed": onLensCause?(.doffed)
        default: break
        }
    }

    /// Thermal / battery blocks clear when the device recovers; update-required blocks clear on a
    /// deliberate Connect (the wearer may have updated in Meta AI).
    private func clearRecoverableBlockingError(deliberate: Bool) {
        guard let error = blockingError else { return }
        let updateKinds: Set<String> = ["datAppOnTheGlassesUpdateRequired", "insufficientSDKVersion",
                                        "deviceUpdateRequired", "sdkUpdateRequired"]
        if deliberate, updateKinds.contains(error) {
            blockingError = nil
            lifecycle.blockingError = nil
        }
    }

    private func deviceLooksReady() -> Bool {
        // s1025 r2 (Debug only): a hosted test's stand-in glasses are ready while their link is up.
        if debugReady { return lifecycle.linkConnected }
        // Patch M2 K2: the selector's device, or the single known display-capable one.
        guard let id = DeviceReadiness.candidate(activeId: activeDeviceId ?? selector?.activeDevice, known: knownGlasses()),
              let device = Wearables.shared.deviceForIdentifier(id) else { return false }
        return device.linkState == .connected && device.hingeState != .closed
    }

    /// Patch M2 K2: the discovered devices as the pure policy sees them.
    private func knownGlasses() -> [KnownGlassesDevice] {
        knownDeviceIds.compactMap { id in
            deviceInfo[id].map { KnownGlassesDevice(id: id, supportsDisplay: $0.supportsDisplay, link: $0.link,
                                                    hinge: $0.hinge, compat: $0.compatibility) }
        }
    }

    /// Patch M2 K5: one re-ask when the flapping hold ends (never a poll).
    private func scheduleFlapRecheck(_ trigger: CreateTrigger) {
        guard let remaining = lifecycle.flapHoldRemaining(now: Self.now()) else { return }
        flapRecheckTask?.cancel()
        flapRecheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((remaining + 0.1) * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.flapRecheckTask = nil
            guard self.deviceSession == nil, self.pendingCreateTask == nil else { return }
            self.log.log("dat_flapping", data: ["phase": "hold_over", "trigger": .string(trigger.rawValue)])
            await self.requestCreate(trigger)
        }
    }

    // MARK: - Wear policy (§4.2, §4.4)

    private var isConversationLive: Bool { conversationLive?() ?? false }

    private static func now() -> Double {
        let real = Double(ProbeClock.monoNs()) / 1_000_000_000
        #if DEBUG
        return real + debugClockOffsetForTests
        #else
        return real
        #endif
    }

    // MARK: - s1025 r2 test seams (Debug only)

    /// Hosted tests (no DAT, no glasses) drive the lifecycle glue through these: a registered SDK whose stand-in glasses
    /// are ready while their link is up, creates that only record their trigger (and do the policy's bookkeeping a
    /// started session does), the link and an unrequested stop from synthetic device facts, and a clock offset so the
    /// policy's seconds pass without waiting. Release builds never have them (`debugReady` is false there).
    #if DEBUG
    static var debugClockOffsetForTests: Double = 0
    var debugReadyForTests = false
    /// Non-nil: a create records its trigger here instead of calling DAT.
    var debugCreatesForTests: [CreateTrigger]?
    private var debugReady: Bool { debugReadyForTests }

    private func debugSessionCreated(_ trigger: CreateTrigger) {
        let now = Self.now()
        lifecycle.noteCreate(trigger, now: now)
        lifecycle.sessionStarted(now: now)
        sessionStartedAt = now
        debugCreatesForTests?.append(trigger)
        log.log("dat_session_started", data: ["trigger": .string(trigger.rawValue), "debug": true])
    }

    /// The glasses' link went down or came back (as `publish(device:)` reports it).
    func debugLinkForTests(connected: Bool) {
        let info = GlassesDeviceInfo(identifier: "debug-glasses", name: "Debug", type: "rayBanDisplay", supportsDisplay: true,
                                     link: connected ? "connected" : "disconnected", compatibility: "compatible",
                                     batteryLevel: nil, don: wearPolicy.don, hinge: wearPolicy.hinge, thermal: "none")
        let previous = deviceInfo["debug-glasses"]
        deviceInfo["debug-glasses"] = info
        noteLinkChange(previous: previous, info: info)
    }

    /// The glasses ended the session themselves (as `handleSessionState(.stopped)` reports an unrequested stop).
    func debugUnrequestedStopForTests(link: String, hinge: String, don: String) {
        unrequestedStop(link: link, hinge: hinge, don: don, wasDead: false, displayWasStarted: true)
    }

    /// s1025 r3: the glasses' don (or hinge) reading changed (as `applyDeviceState` reports it for the session's device,
    /// after the link step of the same device event).
    func debugWearForTests(don: String, hinge: String = "open") {
        applyWearReading(don: don, hinge: hinge, live: isConversationLive, now: Self.now())
    }
    #else
    private var debugReady: Bool { false }
    #endif

    /// Feeds the session device's don / hinge / thermal / battery into the wear policy. Returns
    /// true when a waiting trigger was re-asked (on don).
    @discardableResult
    private func applyDeviceState(device: Device, previous: GlassesDeviceInfo?) -> Bool {
        // Only the device the session (or selector) is using drives the conversation.
        let relevant = deviceSession?.deviceId ?? activeDeviceId
        guard device.identifier == relevant else { return false }
        let now = Self.now()
        let live = isConversationLive
        let asked = applyWearReading(don: Self.name(device.donState), hinge: Self.name(device.hingeState),
                                     live: live, now: now)
        // Blocks that clear by themselves (FIX_PLAN §1.2 rule 1).
        if let error = blockingError {
            let thermalNow = Self.name(device.thermalLevel)
            let thermalOK = !["severe", "critical", "emergency", "shutdown"].contains(thermalNow)
            let batteryOK = (device.batteryLevel ?? 0) >= 20
            if (["thermalCritical", "thermalEmergency", "peakPowerShutdown"].contains(error) && thermalOK)
                || (error == "batteryCritical" && batteryOK) {
                blockingError = nil
                lifecycle.blockingError = nil
                log.log("dat_blocking_cleared", data: ["error": .string(error)])
            }
        }
        applyWear(wearPolicy.thermalChanged(Self.name(device.thermalLevel), conversationLive: live, now: now), cause: "thermal")
        applyWear(wearPolicy.batteryChanged(device.batteryLevel), cause: "battery")
        onWearStateChanged?()
        return asked
    }

    /// The don / hinge step of `applyDeviceState` (s1025 r3: apart from the SDK reads, so a hosted test drives this very
    /// code): the wear policy, the lifecycle policy's don, and on doffed -> donned the trigger a doffed refusal left
    /// waiting asks again. Returns true when it asked.
    @discardableResult
    private func applyWearReading(don: String, hinge: String, live: Bool, now: Double) -> Bool {
        let wasDoffed = wearPolicy.don == "doffed"
        guard don != wearPolicy.don || hinge != wearPolicy.hinge else { return false }
        applyWear(wearPolicy.wearChanged(don: don, hinge: hinge, conversationLive: live, now: now), cause: "wear")
        lifecycle.donChanged(doffed: don == "doffed")
        guard wasDoffed, don == "donned" else { return false }
        log.log("wear_began")
        wearSessions.removeAll { $0.endedAt != nil }
        onWearBegan?()
        guard let trigger = waitingTrigger else { return false }
        waitingTrigger = nil
        Task { @MainActor [weak self] in await self?.requestCreate(trigger == .talk ? .donned : trigger) }
        return true
    }

    // MARK: - Auto-return on wake (Patch A2 X3, PATCH_A2_PLAN §2 R1-R6)

    /// Diagnostics "Auto-return" row (read-only).
    var autoReturnStatus: String { autoReturn.statusText(now: Self.now()) }

    /// Feeds a device snapshot into `AutoReturnPolicy`; a ready / hinge-open / don edge with no
    /// session schedules ONE re-decision after the settle (never replaces one already pending).
    private func evaluateAutoReturn(_ info: GlassesDeviceInfo, cause: String, alreadyAsked: Bool = false) {
        let relevant = deviceSession?.deviceId ?? activeDeviceId
        guard info.identifier == relevant || relevant == nil else { return }
        let device = AutoReturnDevice(hasActiveDevice: DeviceReadiness.candidate(activeId: activeDeviceId, known: knownGlasses()) != nil,
                                      link: info.link, hinge: info.hinge,
                                      don: info.don, compat: info.compatibility)
        let missing = deviceSession == nil && startTask == nil
        let paused = deviceSession != nil && !sessionIsDead && status == .paused
        let allowed = Self.sdkConfigured && registration == .registered && autoRestart && !userDisconnected
        let action = autoReturn.deviceChanged(device, sessionMissing: missing, sessionPaused: paused,
                                              autoAllowed: allowed, now: Self.now())
        switch action {
        case .none:
            return
        case .pausedWait:
            logAutoReturn("paused_wait", nil, cause: cause)
        case .reask(let trigger, let after):
            guard !alreadyAsked, pendingCreateTask == nil else {
                log.log("auto_return", data: ["phase": "reask_skipped", "trigger": .string(trigger.rawValue),
                                              "cause": .string(cause),
                                              "why": .string(alreadyAsked ? "already_asked" : "pending")])
                return
            }
            logAutoReturn("reask", trigger, cause: cause, settle: after)
            schedulePendingCreate(trigger, after: after)
        }
    }

    /// A create for an automatic trigger (or Resume on glasses) reached the glasses.
    private func noteAutoReturnCreated(_ trigger: CreateTrigger) {
        guard trigger != .talk, trigger != .connect, trigger != .manualReconnect else {
            autoReturn.disarm()
            return
        }
        logAutoReturn("created", trigger)
        autoReturn.created(trigger, now: Self.now())
    }

    /// `auto_return {phase, trigger, after_s}`: counts and states only (no ids, no content).
    /// `after_s` is the time since the trigger was armed, when it was.
    private func logAutoReturn(_ phase: String, _ trigger: CreateTrigger?, cause: String? = nil, settle: Double? = nil) {
        var data: [String: JSONValue] = ["phase": .string(phase),
                                         "conversation_live": .bool(isConversationLive),
                                         "budget_used": .int(lifecycle.budgetUsed(now: Self.now())),
                                         "short_end_streak": .int(lifecycle.shortEndStreak)]
        if let trigger { data["trigger"] = .string(trigger.rawValue) }
        if let cause { data["cause"] = .string(cause) }
        if let settle { data["settle_s"] = .double(settle) }
        if let armedAt = autoReturn.armedAt { data["after_s"] = .double(Self.now() - armedAt) }
        log.log("auto_return", data: data)
    }

    /// Emits policy directives and keeps the 1 s wear ticker running while the policy times something.
    private func applyWear(_ directives: [GlassesDirective], cause: String) {
        logWearDecisions()
        for directive in directives {
            log.log("wear_policy", data: ["cause": .string(cause)])
            emit(directive)
        }
        updateWearTicker()
    }

    /// Patch M4 wear fix: `wear_doff {decision, hinge, quiet_s, paused}` for every doff decision (no content).
    private func logWearDecisions() {
        for d in wearPolicy.takeDecisions() {
            log.log("wear_doff", data: ["decision": .string(d.decision), "hinge": .string(d.hinge),
                                        "quiet_s": .double((d.quietS * 10).rounded() / 10), "paused": .bool(d.paused),
                                        "conversation_live": .bool(isConversationLive)])
        }
    }

    /// Patch M4 wear fix: the wearer spoke (`speech`), pressed Talk or pinched (`talk_<source>`). Restarts the
    /// doff clock (WearPolicy). A Talk / pinch into a live conversation with no lens session while the sensor says
    /// doffed asks for the lens (`.talk` overrides the doffed refusal; every other rule still applies).
    func wearerActivity(kind: String, warmTalk: Bool = false) {
        wearPolicy.wearerActive(kind: kind, now: Self.now(), conversationLive: isConversationLive)
        logWearDecisions()
        updateWearTicker()
        guard warmTalk, lifecycle.doffed, deviceSession == nil, startTask == nil, !talkLensCreatePending,
              Self.sdkConfigured, registration == .registered else { return }
        waitingTrigger = nil
        log.log("wear_doff", data: ["decision": "talk_lens_create", "hinge": .string(wearPolicy.hinge),
                                    "conversation_live": .bool(isConversationLive)])
        // Review fix: marked in flight BEFORE the Task runs, so the warm Talk's HFP gate (`waitForQuietAfterTransition`,
        // evaluated synchronously right after this) waits for this create instead of bringing HFP up beside it
        // (FIX_PLAN §1.4: HFP never comes up within 3 s of a DAT session create).
        talkLensCreatePending = true
        Task { @MainActor [weak self] in
            _ = await self?.requestCreate(.talk)
            self?.talkLensCreatePending = false
        }
    }

    /// F2-5: voice energy on the glasses mic (restarts a running doff's quiet clock, never the privacy ceiling).
    func voiceEnergy() {
        guard wearPolicy.voiceEnergy(now: Self.now()) else { return }
        logWearDecisions()
    }

    /// F2-5: something other than the wear sensor says the glasses are off (HFP dropped with Aster's audio up).
    func doffCorroborated(reason: String) {
        guard wearPolicy.corroborateDoff(reason: reason, now: Self.now()) else { return }
        logWearDecisions()
        updateWearTicker()
    }

    /// Review fix: a warm Talk's lens create (`wearerActivity`) was requested and has not returned yet.
    private(set) var talkLensCreatePending = false

    private func updateWearTicker() {
        guard wearPolicy.needsTicks else {
            wearTicker?.cancel()
            wearTicker = nil
            return
        }
        guard wearTicker == nil else { return }
        wearTicker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                let out = self.wearPolicy.tick(now: Self.now())
                self.logWearDecisions()
                for directive in out {
                    self.log.log("wear_policy", data: ["cause": "tick"])
                    self.emit(directive)
                }
                if !self.wearPolicy.needsTicks {
                    self.wearTicker = nil
                    return
                }
            }
        }
    }

    private static func name(_ don: DonState) -> String {
        switch don {
        case .unknown: return "unknown"
        case .doffed: return "doffed"
        case .donned: return "donned"
        }
    }

    private static func name(_ hinge: HingeState) -> String {
        switch hinge {
        case .unknown: return "unknown"
        case .closed: return "closed"
        case .open: return "open"
        }
    }

    private static func name(_ thermal: ThermalLevel) -> String {
        switch thermal {
        case .unknown: return "unknown"
        case .none: return "none"
        case .light: return "light"
        case .moderate: return "moderate"
        case .severe: return "severe"
        case .critical: return "critical"
        case .emergency: return "emergency"
        case .shutdown: return "shutdown"
        }
    }

    /// `DeviceSessionError` case name, as `WearPolicy` expects it (§4.4 table).
    static func caseName(_ error: DeviceSessionError) -> String {
        switch error {
        case .noEligibleDevice: return "noEligibleDevice"
        case .sessionAlreadyStopped: return "sessionAlreadyStopped"
        case .sessionAlreadyExists: return "sessionAlreadyExists"
        case .sessionIdle: return "sessionIdle"
        case .capabilityAlreadyActive: return "capabilityAlreadyActive"
        case .capabilityNotFound: return "capabilityNotFound"
        case .unexpectedError: return "unexpectedError"
        case .thermalCritical: return "thermalCritical"
        case .thermalEmergency: return "thermalEmergency"
        case .peakPowerShutdown: return "peakPowerShutdown"
        case .batteryCritical: return "batteryCritical"
        case .datAppOnTheGlassesUpdateRequired: return "datAppOnTheGlassesUpdateRequired"
        case .dwaUnavailable: return "dwaUnavailable"
        case .insufficientSDKVersion: return "insufficientSDKVersion"
        case .dwaOutOfStuRange: return "dwaOutOfStuRange"
        @unknown default: return "unexpectedError"
        }
    }

    // MARK: - Voice invocation (§6.1, flag `flagVoiceInvocation`) [HW H15]

    /// A setting, the device list or the active device changed: the backoff starts over (a
    /// stopped re-arm may run again) and the stream follows the new target.
    private func voiceInvocationInputsChanged(reason: String) {
        voiceInvocationBook.reset()
        voiceInvocationRearm?.cancel()
        voiceInvocationRearm = nil
        updateVoiceInvocations(force: false, reason: reason)
    }

    private var voiceInvocationTarget: String? {
        VoiceInvocationPolicy.streamTarget(enabled: voiceInvocationEnabled, configured: voiceInvocationConfigured,
                                           sdkConfigured: Self.sdkConfigured, activeDevice: activeDeviceId,
                                           knownDevices: knownDeviceIds)
    }

    /// Starts, moves or stops the stream. `force` restarts it on the same device (re-arm).
    private func updateVoiceInvocations(force: Bool, reason: String) {
        let target = voiceInvocationTarget
        guard force || target != voiceInvocationDevice || (target != nil && voiceInvocations == nil) else { return }
        stopVoiceInvocationStream(reason: reason)
        voiceInvocationDevice = target
        guard let target else { return }
        do {
            let stream = try VoiceInvocationsStream(wearables: Wearables.shared)
            // Listeners before start (an invocation that arrives at once is not missed).
            voiceInvocationTokens.append(stream.invocationsPublisher.listen { [weak self] invocation in
                guard let launch = invocation as? LaunchApp else { return }
                let handle = launch.responseHandle
                Task { @MainActor in self?.handleLaunchApp(handle) }
            })
            voiceInvocationTokens.append(stream.errorPublisher.listen { [weak self] error in
                let name = Self.invocationErrorName(error)
                Task { @MainActor in self?.voiceInvocationError(name) }
            })
            try stream.start(deviceIdentifier: target)
            voiceInvocations = stream
            voiceInvocationListening = true
            // Review fix: start() returning is not health (channel errors arrive later on errorPublisher);
            // the failure count resets only after a quiet settle window or the first LaunchApp.
            armVoiceInvocationSettle()
            log.log("voice_invocation", data: ["phase": "listening", "device": .string(target), "reason": .string(reason),
                                               "failures": .int(voiceInvocationBook.failures)])
        } catch {
            voiceInvocationTokens.removeAll()
            voiceInvocations = nil
            voiceInvocationListening = false
            let name = (error as? VoiceInvocationError).map(Self.invocationErrorName) ?? "other"
            log.log("voice_invocation", data: ["phase": "start_error", "error": .string(name)])
            scheduleVoiceInvocationRearm(after: "start_error")
        }
    }

    /// DAT case names, matched by `VoiceInvocationPolicy.channelErrors` (the SDK's `description`
    /// is prose, so the case is named here).
    nonisolated static func invocationErrorName(_ error: VoiceInvocationError) -> String {
        switch error {
        case .deviceNotFound: return "deviceNotFound"
        case .invalidWearablesInterface: return "invalidWearablesInterface"
        case .channelNotConnected: return "channelNotConnected"
        case .channelError: return "channelError"
        case .failToSendInitRequest: return "failToSendInitRequest"
        case .failToSendMessage: return "failToSendMessage"
        case .initRequestError: return "initRequestError"
        case .invalidActionMessageProto: return "invalidActionMessageProto"
        case .unknownMessageType: return "unknownMessageType"
        case .actionFailed: return "actionFailed"
        case .invalidSessionState: return "invalidSessionState"
        @unknown default: return "unknown"
        }
    }

    private func armVoiceInvocationSettle() {
        voiceInvocationSettle?.cancel()
        let wait = VoiceInvocationPolicy.settleSeconds
        voiceInvocationSettle = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled, self.voiceInvocations != nil else { return }
            self.voiceInvocationSettle = nil
            if self.voiceInvocationBook.failures > 0 {
                self.log.log("voice_invocation", data: ["phase": "settled", "after_failures": .int(self.voiceInvocationBook.failures)])
            }
            self.voiceInvocationBook.healthy()
        }
    }

    private func stopVoiceInvocationStream(reason: String) {
        voiceInvocationSettle?.cancel()
        voiceInvocationSettle = nil
        guard let stream = voiceInvocations else { voiceInvocationListening = false; return }
        stream.stop()
        voiceInvocations = nil
        voiceInvocationTokens.removeAll()
        voiceInvocationListening = false
        log.log("voice_invocation", data: ["phase": "stopped", "reason": .string(reason)])
    }

    /// An error on the stream: a channel-level one means it no longer listens; re-arm (gap K5).
    private func voiceInvocationError(_ name: String) {
        let rearm = VoiceInvocationPolicy.rearms(afterError: name)
        log.log("voice_invocation", data: ["phase": "error", "error": .string(name), "rearm": .bool(rearm)])
        guard rearm, voiceInvocations != nil else { return }
        stopVoiceInvocationStream(reason: "channel_error")
        scheduleVoiceInvocationRearm(after: "channel_error")
    }

    /// Backoff 2 s, 5 s, 15 s, 30 s, then stopped until a device / setting change.
    private func scheduleVoiceInvocationRearm(after cause: String) {
        let next = voiceInvocationBook.failed()
        voiceInvocationRearm?.cancel()
        guard voiceInvocationTarget != nil, let delay = next else {
            voiceInvocationRearm = nil
            log.log("voice_invocation", data: ["phase": "rearm_stopped", "n": .int(voiceInvocationBook.failures),
                                                "cause": .string(cause)])
            return
        }
        let n = voiceInvocationBook.failures
        log.log("voice_invocation", data: ["phase": "rearm", "n": .int(n), "delay_s": .double(delay), "cause": .string(cause)])
        voiceInvocationRearm = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.voiceInvocationRearm = nil
            self.updateVoiceInvocations(force: true, reason: "rearm")
        }
    }

    /// "Hey Meta, start Aster": a deliberate act, so it counts as `.userTalk` (T1). The hand-off
    /// is answered exactly once: success after the mic is open, failure otherwise.
    private func handleLaunchApp(_ handle: any ResponseHandle) {
        if let previous = pendingInvocation {
            pendingInvocation = nil
            invocationWatch?.cancel()
            Task { _ = await previous.sendFailure(actionOutput: nil) }
            log.log("voice_invocation", data: ["phase": "replaced"])
        }
        pendingInvocation = handle
        voiceInvocationBook.healthy()   // an invocation arrived: the stream works
        log.log("voice_invocation", data: ["phase": "launch_app"])
        emit(.talkRequested(.voiceInvocation))
        let wait = voiceInvocationMicWaitSeconds
        invocationWatch = Task { @MainActor [weak self] in
            let deadline = ProbeClock.monoNs() + UInt64(wait * 1_000_000_000)
            while ProbeClock.monoNs() < deadline {
                guard let self, !Task.isCancelled else { return }
                if self.micIsOpen?() ?? self.isConversationLive {
                    self.resolveVoiceInvocation(micOpened: true)
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            self.resolveVoiceInvocation(micOpened: false)
            // Gap K6: Meta AI was told it failed, so the Talk it asked for must not open the mic later.
            self.emit(.talkWithdrawn(.voiceInvocation))
        }
    }

    /// Answers the pending "Hey Meta" hand-off once (the conversation may call this directly).
    func resolveVoiceInvocation(micOpened: Bool) {
        guard let handle = pendingInvocation else { return }
        pendingInvocation = nil
        invocationWatch?.cancel()
        invocationWatch = nil
        let log = self.log
        Task {
            let delivered = micOpened ? await handle.sendSuccess(actionOutput: nil)
                                      : await handle.sendFailure(actionOutput: nil)
            log.log("voice_invocation", data: ["phase": micOpened ? "success" : "failure", "delivered": .bool(delivered)])
        }
    }

    // MARK: - Helpers

    private func setStatus(_ new: GlassesSessionStatus) {
        guard new != status else { return }
        status = new
        continuation.yield(.sessionState(new))
    }

    private static func map(_ state: DeviceSessionState) -> GlassesSessionStatus {
        switch state {
        case .idle: return .idle
        case .starting: return .starting
        case .started: return .started
        case .paused: return .paused
        case .stopping: return .stopping
        case .stopped: return .stopped
        }
    }
}
