// AppModel: the single @MainActor owner of every service. Owner: P5 (G4 before the lens
// experience); cross-package wiring is the coordinator's.
//
// Contract (INTERFACES.md "App"):
// - Constructed once by AsterPocketApp; injected as an EnvironmentObject.
// - Owns settings (persisted in UserDefaults; never secrets), pairing flow,
//   glasses lifecycle and the ConversationController.
// - Single consumer of GlassesSession.events / .directives, AudioRoute.events and
//   LensController.events (ConversationController consumes the realtime and speech
//   streams). GlassesInputs handles band Talk itself (flag) and only logs otherwise.
// - Pairing lives in AppModel+Pairing.swift (owner G, BIG_ROUND_PLAN §4): the code goes on
//   the lens only; approval is a pinch on the lens.
// - File split (BIG_ROUND_PLAN §4): this core file is owned by R (glasses / audio lifecycle);
//   AppModel+Pairing.swift by G; AppModel+Phone.swift (NowInput, phone controls) by U.
// - Changing baseURL while no session is live rebuilds AsterAPI; a token
//   issued by another base URL is treated as absent.
// - Scene phase changes are logged. Nothing is torn down in the background (the audio
//   background mode is meant to keep the session; that is NOT hardware-verified, PLAN §3b item 7).
// - Big round (owner R; docs/lens-fix/FIX_PLAN.md §1.5, §2, §5.3): the DAT session is created
//   only on triggers through `GlassesSession.requestCreate` (a cold Talk waits <= 2.5 s for it;
//   app foreground after 2 s active; a paused conversation with no session; Reconnect lens), HFP
//   flips are forwarded to the lifecycle policy, the lens never starts the display while the
//   glasses' display app is down, and `GET /api/health` warms the server on foreground / don (at
//   most once per 4 min, only when paired). None of this has run on the founder's glasses.
// - Lens experience (P5, LENS_EXPERIENCE.md §6.4, §11): AsterIntentBridge handler (set at
//   init, so an intent that launches the app in the background finds it), Live Activity
//   from `conversation.voiceState`, setup checklist evidence and self-tests, device-facts
//   ledger, city-only location, privacy facts. Lens clicks on setup / self-test frames are
//   consumed here and never reach the conversation.

import Combine
import Foundation
import MWDATCore
import UIKit
import UserNotifications

struct AppSettings: Codable, Equatable, Sendable {
    var audioConfig: AudioConfig = .c1
    var model: RealtimeModelChoice = .recommended
    /// New installs only: stored settings keep their saved preset (tolerant decoding below).
    var vad: VADPreset = .recommended
    var baseURL: String = AsterAPI.defaultBaseURL.absoluteString
    /// Probe toggle for WebRTC's echo/noise processing (AEC/NS/AGC/high-pass
    /// constraints). It does NOT bypass Apple's VoiceProcessingIO unit, which
    /// the stock WebRTC audio device always uses (see RealtimeClient header).
    var voiceProcessing: Bool = true
    /// AVAudioSession mode for HFP configs: false = `.default` (PLAN), true =
    /// `.voiceChat`. Separate from `voiceProcessing` on purpose: Hermes reports
    /// `.voiceChat` can gate HFP speech; unverified on this hardware.
    var voiceChatMode: Bool = false
    /// Probe toggle (P4): WebRTC's stock audio device instead of the app's speech-path device.
    /// With the stock device earcons cannot share the speech path and are logged as not played.
    var stockAudioDevice: Bool = false
    /// G6 echo test failed on these routes (`AudioRouteKind` raw values): voice barge-in is
    /// treated as off there and SPEAKING says "Pinch to stop" [HW H6].
    var echoFailedRoutes: [String] = []
    /// Operator-entered versions for the probe header.
    var metaAIAppVersion: String = ""
    var glassesFirmware: String = ""
    var datGlassesAppVersion: String = ""
    /// Lens-experience settings (LENS_EXPERIENCE.md §11.5). Default mic window: Until I pause.
    var experience = ExperienceSettings()

    static let storageKey = "aster.settings.v1"

    init() {}

    // Tolerant decoding: missing keys (older stored settings) keep defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        audioConfig = (try? c.decodeIfPresent(AudioConfig.self, forKey: .audioConfig)) ?? d.audioConfig
        model = (try? c.decodeIfPresent(RealtimeModelChoice.self, forKey: .model)) ?? d.model
        vad = (try? c.decodeIfPresent(VADPreset.self, forKey: .vad)) ?? d.vad
        baseURL = (try? c.decodeIfPresent(String.self, forKey: .baseURL)) ?? d.baseURL
        voiceProcessing = (try? c.decodeIfPresent(Bool.self, forKey: .voiceProcessing)) ?? d.voiceProcessing
        voiceChatMode = (try? c.decodeIfPresent(Bool.self, forKey: .voiceChatMode)) ?? d.voiceChatMode
        stockAudioDevice = (try? c.decodeIfPresent(Bool.self, forKey: .stockAudioDevice)) ?? d.stockAudioDevice
        echoFailedRoutes = (try? c.decodeIfPresent([String].self, forKey: .echoFailedRoutes)) ?? d.echoFailedRoutes
        metaAIAppVersion = (try? c.decodeIfPresent(String.self, forKey: .metaAIAppVersion)) ?? d.metaAIAppVersion
        glassesFirmware = (try? c.decodeIfPresent(String.self, forKey: .glassesFirmware)) ?? d.glassesFirmware
        datGlassesAppVersion = (try? c.decodeIfPresent(String.self, forKey: .datGlassesAppVersion)) ?? d.datGlassesAppVersion
        experience = (try? c.decodeIfPresent(ExperienceSettings.self, forKey: .experience)) ?? d.experience
    }

    static func load() -> AppSettings {
        var settings = AppSettings()
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let stored = try? JSONDecoder().decode(AppSettings.self, from: data) {
            settings = stored
        }
        // Build A personal build (docs/BUILD_A_PLAN.md §1): turn on the founder's settings once per
        // profile version; a later change in Settings sticks.
        let profiled = PersonalProfile.applyIfNeeded(&settings.experience)
        // Foundation patch F2-4: move the installed warm time / resting frame once.
        let migrated = LensLifecycleMigration.applyIfNeeded(&settings.experience)
        // s1023 J4: Personal use keeps every conversation (History Keep all + the conversation journal), once.
        let journaled = ConversationJournalMigration.applyIfNeeded(&settings.experience)
        if profiled || migrated || journaled { settings.save() }
        return settings
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.storageKey) }
    }

    /// Parsed base URL, or the default if invalid. Only https, or http to a
    /// LAN / local host (ATS allows only local networking over http).
    var resolvedBaseURL: URL { Self.validatedBaseURL(baseURL) ?? AsterAPI.defaultBaseURL }

    static func validatedBaseURL(_ string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), !host.isEmpty else { return nil }
        components.path = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.query = nil
        components.fragment = nil
        switch scheme {
        case "https":
            return components.url
        case "http":
            return isLocalHost(host) ? components.url : nil
        default:
            return nil
        }
    }

    static func isLocalHost(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        switch (parts[0], parts[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): return true
        case (172, let b) where (16...31).contains(b): return true
        default: return false
        }
    }
}

/// Pairing as the phone UI sees it (BIG_ROUND_PLAN §3, coordinator-frozen shape). The code is
/// deliberately NOT part of this state: it is shown only on the lens, never on the phone
/// (AGENTS.md "Glasses only"). The code itself lives in `AppModel.pairingCode` (owner G).
enum PairingState: Equatable, Sendable {
    case unpaired
    case starting
    /// A code is on its way to / on the lens. `lensShown` false: the lens did not show it
    /// (the phone says "Your lens didn't show the code" and offers Show code again).
    case showingCode(expiresIn: Int, lensShown: Bool)
    /// The owner typed the code on the web page; the wearer approves on the glasses.
    case awaitingApproval(assistant: Bool, expiresIn: Int)
    case approving
    /// Paired since `pairedAt` (no expiry is claimed: the server keeps a pairing until it is
    /// revoked or unused for 30 days, BIG_ROUND_PLAN requirement 5).
    case paired(deviceId: String, pairedAt: Date)
    case failed(code: String, message: String)
}

@MainActor
final class AppModel: ObservableObject, ProbeHost {
    @Published var settings: AppSettings {
        didSet {
            // Preferred mic is chosen per conversation (§11.5): it maps onto the audio config
            // used by the NEXT session, never mid-call.
            if settings.experience.preferredMic != oldValue.experience.preferredMic {
                settings.audioConfig = AudioConfig(preferredMic: settings.experience.preferredMic)
            }
            settings.save()
            applyConversationSettings()
            let x = settings.experience, o = oldValue.experience
            if x.flagGlassesCamera != o.flagGlassesCamera || x.glassesCamera != o.glassesCamera {
                Task { await self.refreshCameraPermission() }
            }
        }
    }
    /// Set only by AppModel+Pairing.swift (owner G).
    @Published var pairing: PairingState = .unpaired
    @Published private(set) var glassesRegistration: GlassesRegistration = .unavailable
    @Published private(set) var glassesStatus: GlassesSessionStatus = .none
    @Published private(set) var glassesDevice: GlassesDeviceInfo?
    @Published private(set) var glassesMessage: String?
    /// The DAT app on the glasses must be updated (offer `openGlassesAppUpdate`).
    @Published private(set) var glassesNeedsAppUpdate = false
    /// The glasses reported `compatibility() == .deviceUpdateRequired` (offer `openGlassesFirmwareUpdate`).
    @Published private(set) var glassesNeedsFirmwareUpdate = false
    /// A Connect glasses attempt is in flight (the button is disabled meanwhile).
    @Published private(set) var isConnectingGlasses = false
    /// s1023 L2: the lens foreground gate's phone inputs (lock notice, Aster in front); replaces the 3 Oct foreground
    /// observer (AppModel+LensGate.swift).
    let lensGate = LensGateWiring()
    @Published private(set) var lensAttached = false {
        didSet { if lensAttached != oldValue { refreshIdleStart(reason: "lens_attached") } }
    }
    /// Build B (G): the "Hey Meta, start Aster" stream started and has not failed since. Started is
    /// not proof that Meta AI routes the phrase here [HW H15].
    @Published private(set) var voiceInvocationListening = false
    @Published private(set) var lastRoute: RouteSnapshot = .empty
    /// Why the lens is lost, for the phone (FIX_PLAN §4.2; nil = not lost or no cause known).
    /// The lens's own cause while it is lost, else a glasses display app known to be down.
    @Published private(set) var lensLossCause: LensLossCause?
    /// Why the last Reconnect lens did not reconnect (plain words; nil = it did, or none yet).
    @Published private(set) var lastReconnectRefusal: String?
    /// A Reconnect lens is in flight.
    @Published private(set) var isReconnectingLens = false
    /// Device-facts ledger (§11.6): each [HW Hn] item with its status. Edited in Diagnostics.
    @Published var deviceFacts: DeviceFactLedger {
        didSet {
            if let data = try? JSONEncoder().encode(deviceFacts) { UserDefaults.standard.set(data, forKey: Self.deviceFactsKey) }
            lensController.keepAliveProven = deviceFacts.status(.h4) != .refuted
            conversation.backgroundReclaimProven = deviceFacts.status(.h10) == .proven
        }
    }
    /// The §4.3 "Until I pause" reminder is showing (cleared when the mic closes or on dismiss).
    @Published var reminderDue = false
    /// Patch M4 wear fix: the phone's last Talk tap (ProbeClock ns), for the Pause double-tap guard.
    var lastPhoneTalkTapNs: UInt64?
    /// When the mic last opened (Live Activity "open N min"); nil while closed.
    @Published private(set) var micOpenedAt: Date?
    /// Last lens self-test (Diagnostics).
    @Published var lastSelfTest: LensSelfTestRun?

    /// The web companion (`PairingCopy.companionURL`, aster.example). Not the `Origin` header the API
    /// client sends (`AsterAPI.defaultCompanionOrigin`).
    static let companionURL = PairingCopy.companionURL

    let log: ProbeLog
    let tokenStore: DeviceTokenStore
    private(set) var api: AsterAPI
    let glasses: GlassesSession
    let lens: LensDisplay
    let inputs: GlassesInputs
    let speech: SpeechSource
    let audio: AudioRoute
    let realtime: RealtimeClient
    let tools: ToolRouter
    let conversation: ConversationController
    /// Wave 2 cloud bridge (P8c): Aster's machine (AppModel+Hands). Inert with `flagHands` off, the default.
    let hands: HandsCoordinator
    let probe: ProbeRunner
    // Experience services (docs/EXPERIENCE_IMPL_PLAN.md §3). Owners: lensController P2,
    // cues P4, history/memory P3, liveActivity P5. Wiring here is the coordinator's.
    let lensController: LensController
    /// Lens v2 context sources (design/lens-v2/LENS_V2_SPEC.md): motion for the Still / Moving layout,
    /// today's calendar for the strip and the idle screen. Started only while the lens needs them.
    let lensMotion = LensMotionSource()
    let lensCalendar = LensCalendarSource()
    /// Patch M5 (P3): today's merged timetable + calendar for the lens, the voice context line and the `schedule` tool.
    let upcoming = UpcomingSource()
    /// W2 leave-now L11: Time to leave (`AppModel+Leave.swift`); its calendar reads go through `upcoming`'s store.
    let leaveNow: LeaveNowController
    /// W2 capture C7: the phone's capture services (`AppModel+Capture.swift`), built once by `wireCapture()`; C8's capture
    /// run gets them through the conversation. Nothing uses them yet.
    var captureServices: CaptureServices?
    /// Patch M5 Step 6: the Memory page's import observers (`AppModel+M5.swift`).
    var extraM5Observers: [AnyCancellable] = []
    let cues: AudioCuePlayer
    let history: HistoryStore
    let memory: MemoryStore
    /// Memory v2 (docs/memory/BUILD_PLAN.md): the encrypted phone vault (M1) and the saved-answers
    /// shelf (D9). Dark unless `flagMemoryVault`; authoritative only when `memoryPath == .vault`.
    let vault: MemoryVault
    let clips: ClipStore
    let liveActivity: LiveActivityController
    let setup: SetupCoordinator
    let location: LocationProvider
    /// The glasses camera for `look` (FAST_SEARCH_AND_VISION_SPEC §9; behind `flagGlassesCamera`).
    let camera: GlassesCamera
    /// Build A voice memos (owner M): the recorder; the phone (owner U) reads its phase.
    let memo: MemoController
    /// Last silent DAT camera permission check (Settings → Glasses camera, §11).
    @Published private(set) var cameraPermission: CameraPermission = .unknown
    /// Developer camera test result (sizes and ms only; the photo is never shown or kept).
    @Published private(set) var cameraTestResult: String?
    /// Patch M2 C12 (errors E13): the silent camera check waits until the glasses session starts (a check
    /// with nothing connected only logs an error).
    private var cameraCheckDeferred = false
    static let deviceFactsKey = "aster.devicefacts.v1"
    private var voiceObserver: AnyCancellable?
    private var extraObservers: [AnyCancellable] = []
    private var previousVoice: VoiceState = .off
    /// The mic route the CURRENT conversation started with (Preferred mic never changes mid-call).
    var sessionMicRoute: String?

    private var tasks: [Task<Void, Never>] = []
    // Pairing state (owner G, AppModel+Pairing.swift). Stored here: extensions cannot store.
    var pairingTask: Task<Void, Never>?
    var pairingSecret: String?
    /// The current code; only ever sent to the lens and never published to the phone UI.
    var pairingCode: String?
    private var inputsAttached = false
    /// The pairing code is on the lens (a setup frame outside any conversation).
    var pairingOnLens = false
    private var speechAttached = false
    private var launched = false
    /// Serialises attachCapabilities (connect, auto-restart and `.started` may all ask).
    private var attachInFlight: Task<Void, Never>?
    /// Bounded retry for addDisplay (BirdSpotter: a capability asked for while the
    /// device is still arriving fails once and quietly). Estimates, not measured.
    var lensAttachRetrySeconds: Double = 10
    var lensAttachRetryInterval: Double = 0.85
    /// Probe item 7: idle auto-pause / idle close overridden while true.
    private var probeIdleOverride = false
    /// Warm-up ping throttle (FIX_PLAN §5.3).
    private var warmUp = WarmUpThrottle()
    /// The app's latest foreground (ProbeClock seconds); the foreground create waits 2 s of it.
    private var activeSince: Double?
    private var foregroundCreateTask: Task<Void, Never>?
    /// The glasses-only pairing flow (owner G, pure `PairingFlow`). Never published: it holds the code.
    var pairingFlowState = PairingFlow()

    #if DEBUG
    /// s1025 r2 fix-up test seam (Debug only): the app's own model (the one AsterPocketApp made), so hosted tests reach
    /// its event pumps and wiring.
    static weak var debugLiveForTests: AppModel?
    #endif

    init(log: ProbeLog = .shared) {
        let settings = AppSettings.load()
        let tokenStore = DeviceTokenStore()
        let api = AsterAPI(baseURL: settings.resolvedBaseURL, tokenStore: tokenStore, log: log)
        let lens = LensDisplay(log: log)
        let speech = SpeechSource(log: log)
        let audio = AudioRoute(log: log)
        let realtime = RealtimeClient(log: log)
        let tools = ToolRouter(api: api, log: log)
        self.settings = settings
        self.log = log
        self.tokenStore = tokenStore
        self.api = api
        self.glasses = GlassesSession(log: log)
        self.lens = lens
        self.inputs = GlassesInputs(log: log)
        self.speech = speech
        self.audio = audio
        self.realtime = realtime
        self.tools = tools
        self.conversation = ConversationController(realtime: realtime, audio: audio, lens: lens, tools: tools,
                                                   speech: speech, api: api, log: log)
        self.hands = HandsCoordinator(router: tools, api: api, store: HandsStore(log: log), log: log)
        self.probe = ProbeRunner(log: log)
        self.lensController = LensController(display: lens, log: log)
        self.cues = AudioCuePlayer(log: log)
        self.history = HistoryStore(retention: settings.experience.historyRetention)  // s1023 J4: purge with the stored choice
        self.memory = MemoryStore(api: api)
        self.vault = MemoryVault()
        self.clips = ClipStore(api: api)
        self.liveActivity = LiveActivityController(log: log)
        self.setup = SetupCoordinator(log: log)
        self.location = LocationProvider(log: log)
        self.camera = GlassesCamera(glasses: glasses, log: log)
        self.memo = MemoController(log: log)
        self.leaveNow = LeaveNowController(calendar: LeaveCalendarReader(upcoming: upcoming), location: LeaveLocation(),
                                           routing: LeaveMapKit(), tfl: TfLClient(log: log), log: log,
                                           settings: LeaveSettings(settings.experience))
        if let data = UserDefaults.standard.data(forKey: Self.deviceFactsKey),
           let ledger = try? JSONDecoder().decode(DeviceFactLedger.self, from: data) {
            self.deviceFacts = ledger
        } else {
            self.deviceFacts = DeviceFactLedger()
        }
        self.probe.host = self
        setup.model = self
        lensController.keepAliveProven = deviceFacts.status(.h4) != .refuted
        conversation.backgroundReclaimProven = deviceFacts.status(.h10) == .proven
        // A conversation deleted from History must not linger in the next session's context.
        history.onDeleted = { [weak self] ids in self?.conversation.historyDeleted(ids: ids) }
        // Set before any scene exists: iOS may launch the app in the background for an intent.
        AsterIntentBridge.handler = self
        conversation.onUntilPauseReminder = { [weak self] in self?.untilPauseReminderFired() }
        // s1025 r2 (item 7): the glasses did not come back: one Live Activity line (the phone notice is the conversation's).
        conversation.addOns.onGlassesGone = { [weak self] text in self?.glassesGoneAlert(text) }
        // Belt and braces: a confirm click the conversation sees still reaches setup.
        conversation.onConfirmSeen = { [weak self] frameId in _ = self?.setup.handleLensTap(.confirmSeen, frameId: frameId) }
        conversation.lensController = lensController
        lensMotion.onSignal = { [weak self] signal in self?.lensController.setMotion(signal) }
        // Patch M5 Step 6: `lensCalendar.onEvents` -> `upcoming` -> `setV2Events` (`wirePatchM5`).
        lensController.onV2SourcesWanted = { [weak self] motion, calendar in
            guard let self else { return }
            if motion { self.lensMotion.start() } else { self.lensMotion.stop() }
            if calendar { self.lensCalendar.start() } else { self.lensCalendar.stop() }
        }
        conversation.earcons = cues
        conversation.micGate = MicGate(track: realtime, earcons: cues)
        conversation.history = history
        conversation.memory = memory
        conversation.vault = vault
        conversation.camera = camera
        conversation.lookDeviceState = { [weak self] in self?.lookDeviceSnapshot() ?? LookDeviceSnapshot() }
        conversation.lookRouteAllowed = { [weak self] config in self?.lookRouteAllowed(config) ?? false }
        wirePatchM2Conversation()
        wirePatchM5()
        wireJournal()
        wireHands()
        wireLeaveNow()
        wireCapture()
        // A voice session exists (PAUSED / STANDBY count): a 2-min doff still ends it (§4.4).
        glasses.conversationLive = { [weak self] in self?.conversationLive ?? false }
        // The real gate (voice-invocation hand-off answers sendSuccess only once the mic is open).
        glasses.micIsOpen = { [weak self] in self?.conversation.micOpen ?? false }
        // Patch M4 wear fix: wearer speech / Talk / pinch restarts the doff clock; a warm Talk may ask for the lens.
        // s1023 L2: the wearer's own Talk is their ask for the lens (past the foreground gate).
        conversation.onWearerActivity = { [weak self] kind, warmTalk in
            self?.glasses.wearerActivity(kind: kind, warmTalk: warmTalk)
            if kind.hasPrefix("talk_") { self?.lensController.noteWearerTalk() }
            self?.leaveNow.noteWearerActivity()   // W2 leave-now L11: engaged (critique A1); a stale plan is checked again
        }
        // F2-5: voice energy on the glasses mic keeps a misread doff from pausing a wearer who is talking.
        conversation.onVoiceEnergy = { [weak self] in self?.glasses.voiceEnergy() }
        glasses.onWearBegan = { [weak self] in
            self?.lensController.resetWear()
            self?.conversation.resetWear()
            // F2-2: a don after an HFP override re-selects the glasses input (mic stays closed).
            self?.conversation.glassesDonnedRouteCheck()
            self?.warmUpServer(reason: "wear_began")
            self?.leaveNow.noteWearerActivity()   // W2 leave-now L12: a don is his activity (critique A1's engaged rule)
            self?.leaveNow.poke(.wearBegan)   // W2 leave-now L11: a don checks the trip ahead again
        }
        // Build A A12: the glasses' link came back (unfold / power on): wake the server before Talk.
        // S1023 fix lens-glasses#0: it also ends the wearer's dismiss of the idle frame (then re-decides).
        glasses.onLinkConnected = { [weak self] in
            guard let self else { return }
            self.warmUpServer(reason: "dat_link")
            if self.lensController.clearIdleDismiss(reason: "link_back") { self.refreshIdleStart(reason: "link_back") }
        }
        // Build B (G): Settings › Start from the glasses shows whether the stream runs.
        glasses.onVoiceInvocationListeningChanged = { [weak self] on in self?.voiceInvocationListening = on }
        // Build B (G): the lens idle start follows wear, fold, thermal and battery.
        glasses.onWearStateChanged = { [weak self] in self?.refreshIdleStart(reason: "wear") }
        // s1023 L2: the app's own lens starts wait for the foreground gate (Aster in front, or the phone locked); the
        // gate's edges re-ask the held create, the held display start and the idle frame.
        wireLensGate()
        // Band Talk (flag, PM 29): a band pinch on a blank lens is a deliberate Talk (T1).
        inputs.lensIsBlank = { [weak self] in self?.lensController.mirror == nil }
        inputs.onBandTalk = { [weak self] in self?.glasses.emit(.talkRequested(.bandTalk)) }
        refreshPairingFromStore()
        applyConversationSettings()
        conversation.onDeviceAuthInvalid = { [weak self] in self?.deviceAuthInvalid() }
        // Quiet mode toggled by voice or the lens rail is the same Settings value (DISCRETION_SPEC §1).
        conversation.onQuietChanged = { [weak self] on in
            guard let self, self.settings.experience.quietMode != on else { return }
            self.settings.experience.quietMode = on
        }
        glasses.onSessionRecreated = { [weak self] session in
            guard let self else { return }
            // Capabilities attach only to a `.started` session; a session first
            // reached as `.paused` is attached by the `.started` event instead.
            self.log.log("app_glasses_reattach", data: ["reason": "session_recreated",
                                                        "status": .string(self.glasses.status.rawValue)])
            guard self.glasses.status == .started else { return }
            Task { await self.attachCapabilities(to: session) }
        }
        wireLifecycle()
        // Awaited by `talk(source:)`: a cold Talk (intent, lens, phone) returns only once the
        // start has finished (mic open, connecting with a retry scheduled, or failed).
        conversation.onStartRequested = { [weak self] in
            await self?.startVoice()
        }
        #if DEBUG
        if Self.debugLiveForTests == nil { Self.debugLiveForTests = self }
        #endif
    }

    /// Called once from the App's first `.task`. Starts observers and the
    /// single-consumer pumps for glasses, audio and inputs events.
    func onLaunch() {
        guard !launched else { return }
        launched = true
        log.log("app_launch", data: ["cfg": .string(settings.audioConfig.rawValue),
                                     "paired": .bool(api.hasValidDevice)])
        let glassesEvents = glasses.events
        let audioEvents = audio.events
        tasks.append(Task { [weak self] in
            for await event in glassesEvents {
                guard let self else { return }
                self.handle(glassesEvent: event)
            }
        })
        tasks.append(Task { [weak self] in
            for await event in audioEvents {
                guard let self else { return }
                self.handle(audioEvent: event)
            }
        })
        let directives = glasses.directives
        tasks.append(Task { [weak self] in
            for await directive in directives {
                guard let self else { return }
                self.lensController.handle(directive: directive)
                self.conversation.handle(directive: directive)
            }
        })
        let lensEvents = lensController.events
        tasks.append(Task { [weak self] in
            for await event in lensEvents {
                guard let self else { return }
                if case .action(let action, let frameId, let source) = event {
                    // Setup / self-test / pairing frames are the phone's own; their clicks stop here.
                    if self.setup.handleLensTap(action, frameId: frameId) { continue }
                    // Pairing frames (code / Approve · Decline) belong to AppModel+Pairing (owner G).
                    if self.handlePairingLensTap(action, frameId: frameId) { continue }
                    if self.handleLeaveLensTap(action, frameId: frameId) { continue }   // W2 leave-now L14: resting card's Done
                    // Wave 2 cloud bridge: the decision buttons of the machine's own frames (AppModel+Hands).
                    if self.handleHandsLensTap(action, frameId: frameId, source: source) { continue }
                    if action == .stop { self.noteStopRequested() }
                }
                // W2 leave-now L12: a leave card that left the lens (only "done" counts as dismissed); it still reaches the
                // conversation below. The lens back up re-sends a card that went to the phone meanwhile (design §6.2, §1.3).
                if case .cardCleared(let frameId, let reason) = event { self.leaveNow.cardCleared(frameId: frameId, reason: reason) }
                if case .availabilityChanged(.available) = event { self.leaveNow.poke(.lensAvailable) }
                // Every event (actions, card cleared, first lens loss, availability) reaches the conversation.
                self.conversation.handle(lensEvent: event)
            }
        })
        voiceObserver = conversation.$voiceState.removeDuplicates().sink { [weak self] voice in
            // @Published fires before the value is stored: hop so readers see the new value.
            Task { @MainActor in self?.voiceStateChanged(voice) }
        }
        // The Live Activity also mirrors a held result and the wearer's paused audio.
        extraObservers.append(conversation.$resultReadyTopic.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in self?.refreshLiveActivity() }
        })
        extraObservers.append(conversation.$wearerAudioPaused.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in self?.refreshLiveActivity() }
        })
        // T4: the Live Activity offers Stop while Aster speaks with the mic closed.
        extraObservers.append(conversation.$speakingWithMicClosed.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in self?.refreshLiveActivity() }
        })
        // City-only location feeds the §8.6 context block (P3 reads `nearCity`).
        extraObservers.append(location.$city.sink { [weak self] city in
            Task { @MainActor in self?.conversation.nearCity = city }
        })
        extraObservers.append(location.$countryCode.sink { [weak self] code in
            Task { @MainActor in self?.conversation.nearCountry = code }
        })
        liveActivity.endStaleActivities()
        // Build A A14: the Live Activity follows the voice memo and personal quiet from launch (also in
        // the background, before any view appears).
        attachPhoneFeeds()
        history.purgeExpired()
        // Wipe fixes (the skeptic's must-fix): a Forget everything an earlier run left unfinished (the app died inside its
        // 30 s window) deletes History now when he asked, then the saved answers; the vault finishes its half at unlock.
        MemoryForgetAllController.shared.resumeUnfinished(history: history, clips: clips, log: log)
        if isPaired { Task { try? await memory.refresh() } }
        startMemoryVault()
        // Patch M5 Step 6: the import store attaches before the unlock task runs (the first unlock reads both stores).
        startMemoryImport()
        resumeMemoryImport()
        // Patch M2 C14: the personal profile's City only asks for location once the app is in front.
        requestLocationIfNeeded(reason: "launch")
        glasses.startObserving()
        audio.startObserving()
        lastRoute = audio.snapshot()
        extraObservers.append(lensController.$lossCause.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in self?.refreshLensLossCause() }
        })
        extraObservers.append(lensController.$availability.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in self?.refreshLensLossCause() }
        })
        // Build B (G): a phone frame (setup, pairing) leaving the lens, or the lens hidden / shown,
        // re-decides the idle start.
        extraObservers.append(lensController.$availability.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in
                self?.refreshIdleStart(reason: "availability")
                self?.handsLensAvailabilityChanged()   // wave 2 cloud bridge: re-show a pending machine card
            }
        })
        extraObservers.append(lensController.$mirror.map { $0?.frame.id }.removeDuplicates().sink { [weak self] _ in
            Task { @MainActor in self?.refreshIdleStart(reason: "mirror") }
        })
        handsLaunched()   // wave 2 cloud bridge: the lane probe and the pump (nothing with the switch off)
    }

    /// asterpocket:// callbacks from the Meta AI app, and `asterpocket://talk` from the Live
    /// Activity when a Talk needs the app in the foreground (released audio session, cold start).
    func handleOpenURL(_ url: URL) async {
        if url.scheme == "asterpocket", url.host == "talk" {
            log.log("app_intent", data: ["intent": "talk_url", "app_state": .string(AppModelAppState.current())])
            _ = await conversation.talk(source: .liveActivity)
            return
        }
        // Wave 2 cloud bridge: asterpocket://jobs/<id>, from a machine job's notification (AppModel+Hands).
        if handleHandsURL(url) { return }
        _ = await glasses.handleOpenURL(url)
    }

    /// Scene phase from the App ("active", "inactive", "background"). Logged
    /// only: the voice session and DAT session are deliberately kept alive.
    func sceneDidChange(_ phase: String) {
        if phase == "active", settings.experience.flagLensV2 {
            // Lens v2 permissions are asked only with the app in front (founder: calendar yes; motion for Auto).
            if settings.experience.lensCalendar { lensCalendar.requestAccessIfNeeded() }
            if settings.experience.lensDensity == .auto { lensMotion.requestAccessIfNeeded() }
        }
        let app = UIApplication.shared
        var data: [String: JSONValue] = ["phase": .string(phase),
                                         "conv_state": .string(conversation.voiceState.logName),
                                         "glasses": .string(glassesStatus.rawValue)]
        switch app.applicationState {
        case .active: data["app_state"] = "active"
        case .inactive: data["app_state"] = "inactive"
        case .background: data["app_state"] = "background"
        @unknown default: data["app_state"] = "unknown"
        }
        let remaining = app.backgroundTimeRemaining
        data["bg_time_remaining_s"] = remaining.isFinite && remaining < 1e6 ? .double(remaining) : .string("unbounded")
        log.log("app_lifecycle", data: data)
        handsSceneChanged(phase)   // wave 2 cloud bridge: the Jobs and Machine screens count for the pump only in front
        if phase == "active" {
            lastRoute = audio.snapshot()
            setup.refreshMicPermission()
            // Returning from Meta AI after the camera request, or a lapsed "allow once" (§11). Patch M2 C12:
            // a parked camera request that never called back is resolved by this check.
            Task {
                await self.refreshCameraPermission()
                self.conversation.cameraFlowForeground(self.cameraPermission)
            }
            // Patch M2 C14: City only asks for location (the prompt needs the app in front).
            requestLocationIfNeeded(reason: "foreground")
            // W2 leave-now L11: Time to leave's location asks (When In Use, then Always), only from here, then a check.
            leaveNow.appBecameActive()
            captureAppBecameActive()   // W2 capture C10 (CAP-5): Reminders asked once while Add from camera is on
            conversation.appBecameActive()
            handsForeground()   // wave 2 cloud bridge: a morning deploy shows without a relaunch
            if case .paired = pairing { refreshPairingFromStore() }
            warmUpServer(reason: "foreground")
            scheduleForegroundCreate()
        } else {
            activeSince = nil
            foregroundCreateTask?.cancel()
            foregroundCreateTask = nil
        }
    }

    // MARK: Settings

    /// Applies a base URL change (only when no voice session is live).
    /// Returns false (and changes nothing) if the URL is rejected or a session is live.
    @discardableResult
    func applyBaseURL(_ string: String) -> Bool {
        guard !conversationLive else { return false }
        guard let url = AppSettings.validatedBaseURL(string) else { return false }
        cancelPairing()
        settings.baseURL = url.absoluteString
        api = AsterAPI(baseURL: url, tokenStore: tokenStore, log: log)
        conversation.setAPI(api)
        hands.setAPI(api)
        memory.api = api
        clips.api = api
        log.log("settings_base_url", data: ["host": .string(url.host ?? "?"), "scheme": .string(url.scheme ?? "?")])
        refreshPairingFromStore()
        return true
    }

    private func applyConversationSettings() {
        conversation.experience = settings.experience
        location.mode = settings.experience.location
        lensController.settings = settings.experience
        cues.sounds = settings.experience.sounds
        cues.soundsOffConfirmed = settings.experience.soundsOffConfirmed
        cues.style = settings.experience.cueStyle
        history.retention = settings.experience.historyRetention
        applyJournalSettings()
        applyHandsSettings()
        memory.enabled = settings.experience.memoryEnabled
        memorySettingsChanged()
        leaveNow.settings = LeaveSettings(settings.experience)   // W2 leave-now L11 (a change checks again)
        // Probe item 7 runs turns up to 10 min after locking: the mic window and warm clocks must
        // not fire inside that window (the session cap still applies).
        conversation.clocksSuspendedByProbe = probeIdleOverride
        glasses.voiceInvocationEnabled = settings.experience.flagVoiceInvocation
        glasses.voiceInvocationConfigured = settings.experience.voiceInvocationConfigured
        refreshIdleStart(reason: "settings")
        glasses.wearPolicy.notificationsPauseSession = settings.experience.notificationsPauseSession
        inputs.bandTalkEnabled = settings.experience.flagExperimentalBandTalk
        realtime.audioDeviceMode = settings.stockAudioDevice ? .stock : .speechPath
        var verdicts: [AudioRouteKind: EchoVerdict] = [:]
        for raw in settings.echoFailedRoutes { if let kind = AudioRouteKind(rawValue: raw) { verdicts[kind] = .failed } }
        audio.echoVerdicts = verdicts
    }

    // MARK: Developer settings
    /// Developer settings that differ from their defaults, in plain short names (Settings shows
    /// them while Developer mode is off: hiding Diagnostics never resets them). Echo-test results
    /// are measurements, not overrides, and are not listed.
    var developerOverrides: [String] {
        let s = settings
        let x = s.experience
        let d = ExperienceSettings()
        var out: [String] = []
        if s.audioConfig != AudioConfig(preferredMic: x.preferredMic) { out.append("Config \(s.audioConfig.rawValue)") }
        if s.model != .recommended { out.append("model \(s.model.title)") }
        if s.vad != .recommended { out.append("turn detection \(s.vad.rawValue)") }
        if !s.voiceProcessing { out.append("echo/noise processing off") }
        if s.voiceChatMode { out.append("voice-chat mode") }
        if s.stockAudioDevice { out.append("stock audio device") }
        if x.flagExperimentalBandTalk { out.append("Band Talk") }
        if x.flagBitmapHero { out.append("bitmap hero") }
        if x.holdDisplayForWear { out.append("hold display") }
        if x.notificationsPauseSession { out.append("notifications pause") }
        if x.flagGlassesCamera { out.append("glasses camera flag") }
        if x.quickSearchPlace { out.append("city with quick search") }
        if x.lookCreateWithoutAck { out.append("image without ack") }
        if x.keepGlassesAudioWhilePaused { out.append("glasses audio kept while paused") }
        if x.flagLensImages { out.append("lens images") }
        if x.flagLensCharts { out.append("lens charts") }
        if x.untilPauseReminderMinutes != d.untilPauseReminderMinutes {
            out.append("reminder every \(x.untilPauseReminderMinutes) min")
        }
        out += LeaveSettingsCopy.developerOverrides(x)   // W2 leave-now (L11 review): Developer › Leave-now
        out += CaptureSettingsCopy.developerOverrides(x)   // W2 capture C9: Developer › Capture
        let defaultServer = AppSettings.validatedBaseURL(AsterAPI.defaultBaseURL.absoluteString)?.absoluteString
        if (AppSettings.validatedBaseURL(s.baseURL)?.absoluteString ?? s.baseURL) != (defaultServer ?? AsterAPI.defaultBaseURL.absoluteString) {
            out.append(SettingsCopy.developerServerName)
        }
        return out
    }

    /// Developer settings back to their defaults in one write (applies to the next session). The
    /// server is kept (changing it needs pairing again); echo-test results are kept.
    func resetDeveloperSettings() {
        var s = settings
        let d = AppSettings()
        let x = ExperienceSettings()
        s.audioConfig = AudioConfig(preferredMic: s.experience.preferredMic)
        s.model = d.model
        s.vad = d.vad
        s.voiceProcessing = d.voiceProcessing
        s.voiceChatMode = d.voiceChatMode
        s.stockAudioDevice = d.stockAudioDevice
        s.experience.flagExperimentalBandTalk = x.flagExperimentalBandTalk
        s.experience.flagBitmapHero = x.flagBitmapHero
        s.experience.holdDisplayForWear = x.holdDisplayForWear
        s.experience.notificationsPauseSession = x.notificationsPauseSession
        s.experience.flagGlassesCamera = x.flagGlassesCamera
        s.experience.glassesCamera = x.glassesCamera
        s.experience.quickSearchPlace = x.quickSearchPlace
        s.experience.lookCreateWithoutAck = x.lookCreateWithoutAck
        s.experience.keepGlassesAudioWhilePaused = x.keepGlassesAudioWhilePaused
        s.experience.flagLensImages = x.flagLensImages
        s.experience.flagLensCharts = x.flagLensCharts
        s.experience.untilPauseReminderMinutes = x.untilPauseReminderMinutes
        LeaveSettingsCopy.resetDeveloper(&s.experience)   // W2 leave-now (L11 review): Developer › Leave-now
        CaptureSettingsCopy.resetDeveloper(&s.experience)   // W2 capture C9: Developer › Capture
        // Build A D1: with Personal use on, the personal profile's developer-side settings (camera look,
        // city with quick search, lens images, reminder off) are the founder's defaults, not overrides.
        PersonalSettingsCopy.restorePersonalDeveloperDefaults(&s.experience)
        settings = s
        log.log("settings_developer_reset", data: ["personal": .bool(s.experience.personalUse)])
    }

    // MARK: Glasses

    func registerGlasses() async {
        do { try await glasses.startRegistration() } catch {
            glassesMessage = "Registration failed: \(error)"
            log.log("dat_register_error", data: ["error": .string(String(describing: error))])
            setup.fail(.allowInMetaAI, "Meta AI didn't open for Aster. Check Meta AI is installed and updated, then try again.")
        }
    }

    /// Starts the DAT session and attaches Display (+ Inputs/Speech per settings).
    /// Not re-entrant: a second tap while a connect is in flight is ignored.
    func connectGlasses() async {
        guard !isConnectingGlasses else {
            log.log("app_glasses_connect", data: ["outcome": "ignored_in_flight"])
            return
        }
        isConnectingGlasses = true
        defer { isConnectingGlasses = false }
        glassesMessage = nil
        do {
            // GlassesSession.start() joins an in-flight start (manual or automatic)
            // and skips when a session is already starting/started/paused.
            try await glasses.start()
            glassesNeedsFirmwareUpdate = false
            guard let session = glasses.deviceSession else {
                glassesMessage = "No glasses session"
                return
            }
            guard glasses.status == .started else {
                // Skills: add Display/Inputs/Speech only once the session is `.started`.
                // handle(glassesEvent:) attaches when `.started` arrives.
                glassesMessage = "Glasses session is \(glasses.status.rawValue); the lens attaches when it starts."
                log.log("app_glasses_connect", data: ["outcome": "waiting_for_started",
                                                      "status": .string(glasses.status.rawValue)])
                return
            }
            await attachCapabilities(to: session)
        } catch {
            glassesNeedsAppUpdate = glasses.needsGlassesAppUpdate
            glassesNeedsFirmwareUpdate = glasses.needsFirmwareUpdate
            if case GlassesSessionError.firmwareUpdateRequired = error {
                glassesMessage = "The glasses need a firmware update (Meta AI app)."
            } else if case GlassesSessionError.sdkUpdateRequired = error {
                glassesMessage = "This app's glasses SDK is too old for these glasses. Update Aster Pocket."
            } else if case GlassesSessionError.deferred(let reason) = error {
                // SessionLifecyclePolicy said not now (audio up, too soon after an end, …).
                let text = LensReconnectCopy.refusal(reason)
                glassesMessage = text
                setup.fail(.glassesConnected, text)
            } else {
                glassesMessage = "Could not connect glasses: \(error)"
                if case GlassesSessionError.deviceNotConnected = error {
                    setup.fail(.glassesConnected, "The glasses aren't connected to this phone. Unfold them near the phone, then try again.")
                } else {
                    setup.fail(.glassesConnected, "The glasses didn't connect. Check Bluetooth and that Meta AI sees them, then try again.")
                }
            }
            log.log("conv_glasses_connect_error", data: ["error": .string(String(describing: error))])
        }
    }

    /// Attaches Display (+ Inputs / Speech per settings) to a `.started` DAT
    /// session and shows the right lens card. Used by connectGlasses, after
    /// GlassesSession's automatic restart and on every `.started` event (old
    /// capabilities die with the old session). Idempotent and serialised.
    private func attachCapabilities(to session: DeviceSession) async {
        while let running = attachInFlight { await running.value }
        guard session === glasses.deviceSession, glasses.status == .started else {
            log.log("app_glasses_attach", data: ["outcome": "skipped", "status": .string(glasses.status.rawValue),
                                                 "current": .bool(session === glasses.deviceSession)])
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.attachCapabilitiesBody(session)
            self.attachInFlight = nil   // cleared before completion so waiters never spin
        }
        attachInFlight = task
        await task.value
    }

    private func attachCapabilitiesBody(_ session: DeviceSession) async {
        if !lensAttached { await attachLensWithRetry(session) }
        // A Display failure does not skip Inputs or Speech.
        guard session === glasses.deviceSession, glasses.status == .started else { return }
        // Band Talk is the only use of Inputs: attach (and take over the band swipe) only with the flag.
        if settings.experience.flagExperimentalBandTalk && !inputsAttached {
            do {
                try inputs.attach(to: session, includeNeuralBand: true)
                inputsAttached = true
            } catch {
                glassesMessage = "Inputs unavailable: \(error)"
            }
        }
        // A conversation that fell back to C2 (BIG_ROUND_PLAN D3) needs speech on the new session too.
        let needsSpeech = settings.audioConfig == .c2 || conversation.options?.audioConfig == .c2
        if needsSpeech, await attachSpeechIfNeeded(session) {
            // Speech is added stopped. If a C2 voice session is already live (glasses
            // restarted, or connected after Start), start it and apply the mute gate.
            conversation.speechReattached()
        }
        // Nothing is sent on attach (T1, G9): the lens lights only for a conversation, which
        // LensController re-derives after `.started`. A pairing code in progress is re-shown.
        guard lensAttached else { return }
        await reshowPairingOnLens()
    }

    /// Opens Meta AI to update the DAT app on the glasses (user action).
    func openGlassesAppUpdate() async {
        await glasses.openGlassesAppUpdate()
    }

    /// Opens Meta AI for a glasses firmware update (compatibility == deviceUpdateRequired; user action).
    func openGlassesFirmwareUpdate() async {
        await glasses.openFirmwareUpdate()
    }

    /// addDisplay with a bounded retry while this session stays current and `.started`.
    private func attachLensWithRetry(_ session: DeviceSession) async {
        let deadline = ProbeClock.monoNs() + UInt64(lensAttachRetrySeconds * 1_000_000_000)
        var attempt = 0
        while !lensAttached {
            guard session === glasses.deviceSession, glasses.status == .started else {
                log.log("app_lens_attach", data: ["outcome": "abandoned", "attempt": .int(attempt),
                                                  "status": .string(glasses.status.rawValue)])
                return
            }
            attempt += 1
            do {
                try lens.attach(to: session)
                lensAttached = true
                log.log("app_lens_attach", data: ["outcome": "ok", "attempt": .int(attempt)])
                // Build A A7: a cold Talk already connecting shows "Connecting" as soon as the
                // display is attached, not at the next voice-state change.
                if conversation.isConnectingOrReconnecting { conversation.pushSnapshot(force: true) }
                if glassesMessage?.hasPrefix("Lens unavailable") == true { glassesMessage = nil }
                return
            } catch {
                log.log("app_lens_attach", data: ["outcome": "error", "attempt": .int(attempt),
                                                  "error": .string(String(describing: error))])
                if ProbeClock.monoNs() >= deadline {
                    glassesMessage = "Lens unavailable: \(error)"
                    log.log("conv_glasses_connect_error", data: ["stage": "display", "attempts": .int(attempt),
                                                                 "error": .string(String(describing: error))])
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(lensAttachRetryInterval * 1_000_000_000))
            }
        }
    }

    /// Returns true only when Speech was newly attached by this call.
    @discardableResult
    private func attachSpeechIfNeeded(_ session: DeviceSession) async -> Bool {
        guard !speechAttached else { return false }
        do {
            guard try await glasses.requestMicrophonePermission() else {
                glassesMessage = "Glasses microphone permission was not granted (needed for C2)."
                return false
            }
            guard session === glasses.deviceSession, !speechAttached else { return false }
            try speech.attach(to: session)
            speechAttached = true
            return true
        } catch {
            glassesMessage = "Speech unavailable: \(error)"
            return false
        }
    }

    func disconnectGlasses() {
        detachCapabilities()
        glasses.stop()
    }

    private func detachCapabilities() {
        let session = glasses.deviceSession
        if inputsAttached { inputs.detach(from: session); inputsAttached = false }
        if speechAttached { speech.detach(from: session); speechAttached = false }
        if lensAttached { lens.detach(); lensAttached = false }
    }

    private func handle(glassesEvent: GlassesEvent) {
        switch glassesEvent {
        case .registration(let registration):
            glassesRegistration = registration
        case .devices:
            break
        case .sessionState(let status):
            glassesStatus = status
            refreshIdleStart(reason: "session_" + status.rawValue)
            // Patch A2 R4: the Lock Screen's "Resume on glasses" follows the session.
            refreshLiveActivity()
            if status == .started {
                glassesNeedsAppUpdate = false
                glassesNeedsFirmwareUpdate = false
                // Covers a session first reached as `.paused` and a resume after a
                // pause: capabilities attach only once `.started` (idempotent).
                if let session = glasses.deviceSession {
                    Task { await self.attachCapabilities(to: session) }
                }
                // Patch M2 C12: the launch camera check that waited for the glasses.
                if cameraCheckDeferred {
                    cameraCheckDeferred = false
                    Task { await self.refreshCameraPermission() }
                }
            }
            // `.paused` = keep everything and wait (touchpad tap); never restart.
            if status == .stopped && (lensAttached || inputsAttached || speechAttached) {
                // Capabilities die with the DAT session; the voice session keeps running.
                if inputsAttached { inputs.detach(from: nil); inputsAttached = false }
                if speechAttached { speech.detach(from: nil); speechAttached = false }
                if lensAttached { lens.detach(); lensAttached = false }
            }
        case .sessionError(let message):
            glassesMessage = message
            glassesNeedsAppUpdate = glasses.needsGlassesAppUpdate
            glassesNeedsFirmwareUpdate = glasses.needsFirmwareUpdate
        case .deviceState(let info):
            glassesDevice = info
            lensController.glassesBattery = info.batteryLevel
            // s1025 r2 (item 7): glasses that disconnect and stay away are told on the phone once (never spoken).
            // s1025 r3 (T2): with the don, so the wearer taking them off is never told as glasses gone.
            conversation.glassesLinkChanged(connected: info.link == "connected", don: info.don)
        }
    }

    private func handle(audioEvent: AudioRouteEvent) {
        if case .routeChanged(_, let snapshot) = audioEvent { lastRoute = snapshot }
        if case .hfpChanged(let active) = audioEvent {
            // FIX_PLAN §1.4: no DAT session create / stop while HFP is up or just changed.
            glasses.hfpChanged(active: active)
            // F2-5: the glasses HFP went away while Aster's audio session is still up (not Aster's own yield, pause or
            // end): that corroborates a running hinge-open doff reading. F2 review fix: only when iOS removed the
            // glasses device and no longer lists its HFP input; an override to the iPhone mic or Aster's own
            // re-selection / reclaim failing does not.
            if !active, RouteReselectPolicy.hfpDropCorroboratesDoff(
                reason: audio.lastHFPChangeReason, sessionActive: audio.sessionActive, audioYielded: audio.isYielded,
                glassesInputListed: audio.listedGlassesInput(for: .c1) != nil) {
                glasses.doffCorroborated(reason: "hfp_dropped")
            }
            return
        }
        conversation.handle(audioEvent: audioEvent)
    }

    // MARK: Voice

    /// Which memory serves the next call (docs/memory/BUILD_PLAN.md §2): the 5 server notes until
    /// the v2 flags are on AND migration completed.
    var memoryPath: MemoryPath {
        MemoryPath.resolve(memoryEnabled: settings.experience.memoryEnabled,
                           flagVault: settings.experience.flagMemoryVault,
                           flagV2: settings.experience.flagMemoryV2, migration: vault.migration)
    }

    var voiceOptions: VoiceCallOptions {
        var options = VoiceCallOptions(model: settings.model, vad: settings.vad, audioConfig: effectiveAudioConfig,
                         addressing: settings.experience.strictMode ? .strict : .standard,
                         memoryEnabled: settings.experience.memoryEnabled,
                         cameraEnabled: cameraForNextCall,
                         memoryV2: memoryPath == .vault,
                         memorySuggestions: settings.experience.memorySuggestions,
                         // Patch M2 C8 (FIX_PLAN rank 8): `record` is pinned whenever voice memos are on, so the
                         // model can always route "record" to the phone; with memory off the tool answers an
                         // honest `memory_off` (memos are stored only in the vault).
                         voiceMemos: settings.experience.voiceMemos)
        // Build B task board (BUILD_B_PLAN §3.3.3): `tasks:"on"` pins cancel_task / task_result.
        options.tasks = settings.experience.flagTaskBoard
        // Wave 2 cloud bridge (design §10): `hands:"on"` only with the switch, the task board, the lane and a paired machine.
        options.hands = hands.voiceCallWantsHands(tasks: options.tasks)
        return options
    }

    // MARK: Glasses camera (FAST_SEARCH_AND_VISION_SPEC §9-§11)

    /// `camera:"on"` goes to voice/call only when the setting, the dev flag, the DAT permission
    /// and the route ledger all allow a look (§11). Otherwise the session has no `look` tool.
    var cameraForNextCall: Bool {
        let x = settings.experience
        return x.glassesCamera && x.flagGlassesCamera && cameraPermission == .granted && lookRouteAllowed(effectiveAudioConfig)
    }

    /// §10.4: C1 needs V6 proven; C2 needs V3 and V8; C4 (phone mic) and C5 never.
    /// Build A A11: the founder's personal build (`cameraOverrideActive`) lifts the V6 gate on C1;
    /// the glasses capture light is the indicator. Not hardware-verified.
    func lookRouteAllowed(_ config: AudioConfig) -> Bool {
        LookRoute.allowed(config: config.rawValue, v3: deviceFacts.status(.v3), v6: deviceFacts.status(.v6),
                          v8: deviceFacts.status(.v8), personalOverride: settings.experience.cameraOverrideActive,
                          v2: deviceFacts.status(.v2))
    }

    func lookDeviceSnapshot() -> LookDeviceSnapshot {
        var s = LookDeviceSnapshot()
        s.don = glasses.wearPolicy.don
        s.hinge = glasses.wearPolicy.hinge
        s.thermal = glasses.wearPolicy.thermal
        if let id = glasses.deviceSession?.deviceId ?? glasses.activeDeviceId { s.battery = glasses.deviceInfo[id]?.batteryLevel }
        s.systemPaused = glasses.status == .paused
        return s
    }

    /// Silent re-check (app start, foreground, the setting turned on). Never opens Meta AI. Patch M2 C12
    /// (errors E13): deferred until a glasses session exists (the check fails with nothing connected).
    func refreshCameraPermission() async {
        guard settings.experience.flagGlassesCamera else { return }
        guard glasses.deviceSession != nil || glassesStatus == .started else {
            if !cameraCheckDeferred { log.log("camera_perm_flow", data: ["phase": "check_deferred"]) }
            cameraCheckDeferred = true
            return
        }
        cameraPermission = await camera.checkPermission()
    }

    /// Settings → Glasses camera → Allow in Meta AI: switches to Meta AI. Patch M2 C12 (founder item c): never
    /// refused. While a conversation is live it runs the conversation's park → request → resume flow (the
    /// call is renewed with the camera on when it is granted); otherwise it asks directly.
    @discardableResult
    func requestCameraPermission(parked: Bool = true) async -> Bool {
        if conversationLive, parked {
            conversation.startCameraFlow(question: nil, announce: false, source: "settings")
            return cameraPermission == .granted
        }
        return await requestCameraPermissionNow() == .granted
    }

    /// The DAT request itself (switches to Meta AI; returns through the app's URL callback).
    func requestCameraPermissionNow() async -> CameraPermission {
        log.log("camera_perm_flow", data: ["phase": "meta_ai"])
        cameraPermission = await camera.requestPermission()
        return cameraPermission
    }

    /// Patch M2 package C hooks on the conversation (camera flow, profile).
    private func wirePatchM2Conversation() {
        let addOns = conversation.addOns
        addOns.cameraWanted = { [weak self] in
            guard let self else { return false }
            return PersonalSettingsCopy.cameraLookOn(self.settings.experience)
                || (self.settings.experience.glassesCamera && self.settings.experience.flagGlassesCamera)
        }
        addOns.cameraPermission = { [weak self] in self?.cameraPermission ?? .unknown }
        addOns.requestCameraPermission = { [weak self] in await self?.requestCameraPermissionNow() ?? .unknown }
        // Patch M3: the next look re-checks silently; the request only runs with Aster in the front.
        addOns.recheckCameraPermission = { [weak self] in
            guard let self else { return .unknown }
            await self.refreshCameraPermission()
            return self.cameraPermission
        }
        addOns.appIsActive = { AppModelAppState.current() != "background" }
        addOns.cameraForNextCall = { [weak self] in self?.cameraForNextCall ?? false }
        addOns.saveProfileName = { [weak self] name in
            guard let self, let clean = ProfileSettingsCopy.stored(name) else { return }
            self.settings.experience.profileName = clean
        }
        addOns.markProfileNameAsked = { [weak self] in
            guard let self, !self.settings.experience.profileNameAsked else { return }
            self.settings.experience.profileNameAsked = true
        }
    }

    /// Patch M2 C14 (FIX_PLAN rank 15; audit voice V6): City only asks for location when it was never asked
    /// (at launch / foreground, and when the personal profile set City only), not only from the Settings setter.
    func requestLocationIfNeeded(reason: String) {
        let active = UIApplication.shared.applicationState == .active
        guard LocationPermissionPolicy.shouldRequest(mode: settings.experience.location, auth: location.auth,
                                                     appActive: active) else { return }
        log.log("location_request", data: ["reason": .string(reason)])
        location.requestPermission()
    }

    /// Developer test capture (probes V1, V2, T2): one still through the same path a look uses,
    /// encoded with the same ladder; reports sizes and ms only. Nothing is shown, sent or kept.
    func testCameraCapture() async {
        guard settings.experience.flagGlassesCamera, !conversation.lookActive else { return }
        cameraTestResult = "Taking one photo\u{2026}"
        log.log("cam_test_begin")
        do {
            let still = try await camera.captureOnce()
            let encoded = await Task.detached(priority: .userInitiated) {
                LookImageEncoder.encodeForEvent(jpeg: still.jpeg, image: still.image) { url in
                    RealtimeClientEvent.imageItem(itemId: LookMessage.makeItemId(), text: LookMessage.imageText(question: "test"),
                                                  jpegDataURL: url).encoded().count + 40
                }
            }.value
            switch encoded {
            case .success(let e):
                cameraTestResult = "\(still.source.rawValue) in \(Int(still.totalMs)) ms · sent size \(e.width)×\(e.height), "
                    + "\(e.dataURL.utf8.count / 1024) KB (not kept)"
            case .failure(let f):
                cameraTestResult = "\(still.source.rawValue) in \(Int(still.totalMs)) ms · encode failed: \(f.rawValue)"
            }
        } catch let error as LookCaptureError {
            cameraTestResult = "No photo: \(error.failure.rawValue)"
        } catch {
            cameraTestResult = "No photo: internal_error"
        }
        log.log("cam_test_end")
    }

    /// §13 H0 and glasses-only (BIG_ROUND_PLAN D3): the next conversation's config, as the pure
    /// `GlassesOnlyRoute` (owner G) decides. It never returns the phone mic.
    var effectiveAudioConfig: AudioConfig {
        let raw = GlassesOnlyRoute.effective(configured: settings.audioConfig.rawValue,
                                             h0Refuted: deviceFacts.status(.h0) == .refuted)
        return AudioConfig(rawValue: raw) ?? settings.audioConfig
    }

    func startVoice() async {
        guard isVoiceCold else { return }
        realtime.voiceProcessingEnabled = settings.voiceProcessing
        audio.voiceChatMode = settings.voiceChatMode   // must be set before audio.configure
        log.log("app_voice_start", data: ["app_state": .string(AppModelAppState.current()),
                                          "cfg": .string(settings.audioConfig.rawValue)])
        if settings.audioConfig == .c2 {
            if let session = glasses.deviceSession, glasses.status == .started {
                await attachSpeechIfNeeded(session)
            }
            if !speech.isAttached {
                // C2's only input is glasses Speech: never open a paid call without it.
                // ConversationController.start refuses too (code no_glasses_speech).
                glassesMessage = "Glasses speech unavailable: connect glasses and grant the glasses microphone."
            }
        }
        if effectiveAudioConfig != settings.audioConfig {
            log.log("conv_route_fallback", data: ["from": .string(settings.audioConfig.rawValue),
                                                  "to": .string(effectiveAudioConfig.rawValue), "code": "h0_refuted"])
        }
        // Patch M3 review: ONE budget from this Talk to HFP opening (lens race + HFP gate), at most
        // ColdTalkHold.budget (7 s); `conv_cold_talk_hold` logs what it took.
        let holdStart = ProbeClock.monoNs()
        coldTalkHoldUntilNs = holdStart + UInt64(ColdTalkHold.budget * 1_000_000_000)
        defer { coldTalkHoldUntilNs = nil }
        await createSessionForColdTalk()
        // Patch M3b: the conversation begins before voice opens HFP, so a lens that is not up yet can be
        // recovered (paced, budgeted) while HFP is up instead of waiting for HFP to drop.
        glasses.conversationStarted()
        await conversation.start(options: voiceOptions)
        // A start that failed (still cold) ends the lifecycle's conversation again.
        if isVoiceCold { glasses.conversationEnded() }
        lastRoute = audio.snapshot()
    }

    /// FIX_PLAN §1.5: a cold Talk with no DAT session asks for one (`.talk`), waiting at most
    /// 2.5 s; voice never waits on the lens beyond that. HFP is still down here, which is the
    /// moment a create is allowed.
    /// Build A A7: the old task group always waited the full 2.5 s (its children awaited unstructured
    /// tasks, which `cancelAll()` cannot cancel); `ColdTalkRace` returns when the create finishes.
    /// Patch M3a (N1 df751234): up to ~4 s, and a short deferred create (min gap after a failed first
    /// create, HFP quiet) is waited out inside it (`GlassesSession.requestCreateForTalk`, TalkLensWait).
    static let coldTalkCreateDeadline: Double = TalkLensWait.maxWait
    /// Patch M3 review: while a cold Talk starts, the end of its `ColdTalkHold` budget (ProbeClock ns).
    private var coldTalkHoldUntilNs: UInt64?

    private func createSessionForColdTalk() async {
        guard glasses.deviceSession == nil || glasses.sessionIsDead, glassesRegistration == .registered else { return }
        let t0 = ProbeClock.monoNs()
        let glasses = self.glasses
        // Whichever finishes first; the create keeps running in the background if slower.
        let outcome = await ColdTalkRace.run(deadline: Self.coldTalkCreateDeadline) { @MainActor in
            _ = await glasses.requestCreateForTalk(maxWait: TalkLensWait.maxWait)
        }
        log.log("conv_talk_session_wait", data: ["ms": .double(ProbeClock.ms(from: t0, to: ProbeClock.monoNs())),
                                                 "session": .bool(glasses.deviceSession != nil),
                                                 "outcome": .string(outcome.rawValue)])
    }


    // MARK: Probe header

    func makeProbeHeader(notes: String = "") -> ProbeHeader {
        var header = ProbeHeader.current(model: settings.model.rawValue, vad: settings.vad.rawValue,
                                         audioConfig: settings.audioConfig.rawValue, baseURLHost: api.baseURL.host ?? "?",
                                         voiceProcessing: settings.voiceProcessing, metaAIAppVersion: settings.metaAIAppVersion,
                                         glassesFirmware: settings.glassesFirmware,
                                         datGlassesAppVersion: settings.datGlassesAppVersion, notes: notes)
        // FIX_PLAN §6: the lifecycle constants and the HFP strategy under test (R7 / R7b).
        header.policy = ProbeLifecyclePolicyHeader.current
        header.keepHFPWhilePaused = settings.experience.keepGlassesAudioWhilePaused
        return header
    }

    // MARK: ProbeHost

    var probeAudioConfig: AudioConfig { settings.audioConfig }

    func probeRouteSnapshot() -> RouteSnapshot {
        let snap = audio.snapshot()
        lastRoute = snap
        return snap
    }

    /// Item 6 / H0 burst card: a nonce frame ("I see it"); its click is logged as card_seen_click.
    func probeShowTestCard(index: Int) async -> LensSendResult {
        let frame = LensFrames.nonceTest(code: "P\(index)" + LensDisplay.makeNonce().prefix(2).uppercased())
        return await probeSubmit(frame)
    }

    /// Probe frames go straight to the display; outside a conversation it is started for them.
    private func probeSubmit(_ frame: LensFrame) async -> LensSendResult {
        if !conversationLive, lensAttached { _ = await lens.startDisplay() }
        return await lens.submit(frame)
    }

    func probeSendFrame(_ frame: LensFrame) async -> LensSendResult? {
        guard lensAttached else { return nil }
        return await probeSubmit(frame)
    }

    func probeClearLens() async -> Bool {
        guard lensAttached else { return false }
        await lens.clear()
        return true
    }

    func probePlayEarcon(_ earcon: Earcon) -> Bool {
        cues.play(earcon)
        return true
    }

    func probeStartDisplayIdle() async -> Bool {
        guard lensAttached else { return false }
        return await lens.startDisplay()
    }

    func probeStopDisplay() async {
        guard lensAttached, !conversationLive else { return }
        await lens.clear()
        await lens.stopDisplay()
    }

    var probeGlassesBatteryPercent: Int? { glassesDevice?.batteryLevel }

    /// Item 6: while held, conversation cards do not replace the burst cards on the lens.
    func probeHoldLens(_ hold: Bool) {
        conversation.setLensHeldByProbe(hold)
    }

    /// Item 7: suspend idle auto-pause / idle close while the locked-phone steps run.
    func probeSetIdleOverride(_ on: Bool) {
        guard probeIdleOverride != on else { return }
        probeIdleOverride = on
        applyConversationSettings()
        log.log("probe_idle_override", data: ["on": .bool(on), "clocks_suspended": .bool(conversation.clocksSuspendedByProbe)])
    }

    func probeStartRun() -> String { log.startRun(header: makeProbeHeader()) }

    /// Switches the audio config from the Probe tab. Refused while a voice
    /// session is open or connecting (the route is fixed per call).
    func probeSetAudioConfig(_ config: AudioConfig) -> Bool {
        guard !conversationLive else { return false }
        if settings.audioConfig != config { settings.audioConfig = config }
        return true
    }
}

// MARK: - Intents (Action Button, Siri, Shortcuts, Live Activity; §6.4, D3)

extension AppModel: AsterIntentHandling {
    func intentTalk(source: TalkSourceName) async -> Bool {
        let mapped: TalkSource
        switch source {
        case .actionButton: mapped = .actionButton
        case .siri: mapped = .siri
        case .shortcut: mapped = .shortcut
        case .liveActivity: mapped = .liveActivity
        }
        let cold = isVoiceCold
        let background = UIApplication.shared.applicationState != .active
        if #available(iOS 18.0, *), cold, background {
            // AudioRecordingIntent needs a running Live Activity before the mic opens [HW H10].
            liveActivity.apply(voice: .connecting, snapshot: liveSnapshot(for: .connecting))
        }
        log.log("app_intent", data: ["intent": "talk", "source": .string(source.rawValue),
                                     "app_state": .string(AppModelAppState.current()),
                                     "cold": .bool(cold), "yielded": .bool(audio.isYielded)])
        // Awaited end to end: a cold start finishes inside `perform` (no fire-and-forget).
        let open = await conversation.talk(source: mapped)
        log.log("app_intent_result", data: ["intent": "talk", "mic_open": .bool(open),
                                            "state": .string(conversation.voiceState.logName),
                                            "error": conversation.lastStartError.map { .string($0) } ?? .null])
        return open
    }

    /// The Live Activity's Stop and the Shortcut "Stop Aster talking". Quality 25 Oct r3 landing fix-up: the wearer's one
    /// Stop step (`wearerStop`), as a pinch: what Aster was about to say goes too, never the speech alone.
    func intentStop() async {
        noteStopRequested()
        conversation.wearerStop(source: .intent)
    }

    func intentPause() async { conversation.pauseMic(cause: .intent) }

    func intentEnd() async { conversation.end(cause: .userPhone) }

    /// Patch A2 R4: Lock Screen / Shortcuts "Resume on glasses". A deliberate glasses-session
    /// create; the voice state and the mic are not touched (D-X3-1). The lens comes back on the
    /// conversation's resting frame through the normal attach path.
    func intentResumeOnGlasses() async -> Bool {
        // s1023 L2: the wearer's ask: a display start or a create held by the foreground gate goes now.
        lensController.noteWearerAskedForLens()
        let refusal = await glasses.resumeOnGlasses()
        log.log("app_intent", data: ["intent": "resume_on_glasses", "app_state": .string(AppModelAppState.current()),
                                     "outcome": .string(refusal == nil ? "ok" : "refused"),
                                     "reason": refusal.map { .string($0) } ?? .null])
        refreshLiveActivity()
        return refusal == nil
    }

    /// D3: true when a Talk must run with the app in the foreground on this OS:
    /// - a released (yielded) audio session: retaking a non-mixable record session from the
    ///   background is documented to fail, on every version, until H10 proves otherwise;
    /// - a cold start on iOS 17 (iOS 18+ uses AudioRecordingIntent with a Live Activity).
    /// None of this has been tried on a locked phone [HW H10].
    func intentTalkNeedsForeground() -> Bool {
        guard UIApplication.shared.applicationState != .active else { return false }
        if audio.isYielded, !conversation.backgroundReclaimProven { return true }
        guard isVoiceCold else { return false }
        if #available(iOS 18.0, *) { return false }
        return true
    }

    /// A Live Activity Talk that cannot run from the background: say so on the phone and on the
    /// Lock Screen instead of trying a start that is documented to fail [HW H10].
    func intentTalkRefusedInBackground() {
        log.log("app_intent", data: ["intent": "talk", "outcome": "needs_foreground",
                                     "cold": .bool(isVoiceCold), "yielded": .bool(audio.isYielded)])
        conversation.notice = PhoneNotice(id: "open_to_talk", channel: .degraded,
                                          phoneText: "Open Aster on your phone to talk again.", spoken: nil)
        let voice = conversation.voiceState
        liveActivity.apply(voice: voice, snapshot: liveSnapshot(for: voice), alert: "Open Aster to talk again.")
    }

    /// No voice session to re-enable: a Talk now opens a new session.
    var isVoiceCold: Bool {
        switch conversation.voiceState {
        case .off, .ended: return true
        default: return false
        }
    }
}

// MARK: - Internals (core; owner R)

extension AppModel {
    // MARK: Internals

    func noteStopRequested() {
        setup.noteStopRequested(evidence: realtime, speaking: conversation.voiceState == .speaking)
    }

    /// s1025 r2 (item 7): the glasses disconnected and stayed away: the Lock Screen lights once with the phone's words
    /// (no spoken line: with the glasses gone the only speaker is the phone's).
    func glassesGoneAlert(_ text: String) {
        log.log("glasses_gone_alert", data: ["live_activity": .bool(liveActivity.isRunning)])
        liveActivity.apply(voice: conversation.voiceState, snapshot: liveSnapshot(for: conversation.voiceState), alert: text)
    }

    func untilPauseReminderFired() {
        guard conversation.voiceState.micOpen else { return }
        reminderDue = true
        let minutes = settings.experience.untilPauseReminderMinutes
        log.log("until_pause_reminder", data: ["minutes": .int(minutes)])
        liveActivity.apply(voice: conversation.voiceState, snapshot: liveSnapshot(for: conversation.voiceState),
                           alert: "Aster's mic has been open \(minutes) min. Pause?")
    }

    func liveSnapshot(for voice: VoiceState) -> LiveActivitySnapshot? {
        var snap = LiveActivityPolicy.snapshot(voice: voice, micRoute: micRouteName, resultReadyTopic: conversation.resultReadyTopic,
                                               micOpenedAt: micOpenedAt,
                                               untilPause: settings.experience.micWindow == .untilPause,
                                               audioPaused: conversation.wearerAudioPaused)
        snap?.asterSpeaking = voice == .speaking || conversation.speakingWithMicClosed
        // A released audio session cannot be retaken from the background [HW H10]: the Lock
        // Screen Talk then opens the app instead of failing silently.
        snap?.talkOpensApp = audio.isYielded && !conversation.backgroundReclaimProven
        // Patch A2 R4: the backup when Aster did not come back on the lens by itself.
        snap?.glassesResume = LiveActivityPolicy.showsGlassesResume(
            voice: voice, registered: glassesRegistration == .registered,
            sessionStatus: glasses.deviceSession == nil ? "stopped" : glasses.status.rawValue,
            sessionDead: glasses.sessionIsDead)
        return snap
    }

    func refreshLiveActivity() {
        let voice = conversation.voiceState
        liveActivity.apply(voice: voice, snapshot: liveSnapshot(for: voice))
    }

    func dismissNotice() { conversation.notice = nil }

    // MARK: Lens recovery (owner R; BIG_ROUND_PLAN §3 seam for U's Home and How-to-fix sheet)

    /// Home / How-to-fix "Reconnect lens" (FIX_PLAN §2.5 step 4): one deliberate try through
    /// SessionLifecyclePolicy (`.manualReconnect`, which skips the automatic budget, never the
    /// safety rules). When refused, `lastReconnectRefusal` says why in plain words.
    func reconnectLens() async {
        guard !isReconnectingLens else { return }
        isReconnectingLens = true
        defer { isReconnectingLens = false }
        lastReconnectRefusal = nil
        log.log("app_lens_reconnect", data: ["dwa": .string(glasses.lifecycle.dwa.logName)])
        // s1023 L2: the wearer's ask: a display start or a create held by the foreground gate goes now.
        lensController.noteWearerAskedForLens()
        if let reason = await glasses.manualReconnect() {
            lastReconnectRefusal = LensReconnectCopy.refusal(reason)
            log.log("app_lens_reconnect", data: ["outcome": "refused", "reason": .string(reason)])
            return
        }
        if isVoiceCold, !lensAttached, let session = glasses.deviceSession,
           glasses.status == .started {
            await attachCapabilities(to: session)
        }
        refreshLensLossCause()
    }

    /// Diagnostics Mark moment (FIX_PLAN §6 tool 1): `founder_mark {what}`; ProbeLog adds the
    /// Meta log line count next to it.
    func markMoment(_ what: String) {
        log.log("founder_mark", data: ["what": .string(String(what.prefix(40))),
                                       "app_state": .string(AppModelAppState.current())])
    }

    /// Diagnostics "Stop glasses session": goes through the policy (never while HFP is up).
    /// Returns why it did not stop, or nil.
    func stopGlassesSessionForDiagnostics() -> String? {
        guard glasses.deviceSession != nil else { return "No session." }
        guard glasses.lifecycle.mayStopSession(now: Double(ProbeClock.monoNs()) / 1e9) else {
            return "Glasses audio is up; try again when Aster is paused."
        }
        disconnectGlasses()
        return nil
    }

    /// Recomputes the published loss cause (lens cause while lost, else the DWA's own state).
    func refreshLensLossCause() {
        var cause: LensLossCause?
        if case .lost = lensController.availability { cause = lensController.lossCause }
        if cause == nil { cause = glasses.lifecycle.dwaIsDown ? glasses.lifecycle.dwaLossCause : nil }
        if lensLossCause != cause { lensLossCause = cause }
    }

    /// Lifecycle wiring (FIX_PLAN §1-§2). Called once from init.
    private func wireLifecycle() {
        glasses.onLensCause = { [weak self] cause in
            guard let self else { return }
            self.lensController.setLossCause(cause)
            self.refreshLensLossCause()
        }
        glasses.usesDATSpeech = { [weak self] in self?.conversation.options?.audioConfig == .c2 }
        glasses.appState = { AppModelAppState.current() }
        glasses.displayStarted = { [weak self] in self?.lens.state == .started }
        // Patch M1: an HFP-up lens recovery waits for a gap in the talking (s1023 L1b: the mapping is
        // `ConversationFloor`; `voiceStateChanged` reports the free edge).
        glasses.conversationFloorFree = { [weak self] in ConversationFloor.isFree(self?.conversation.voiceState ?? .off) }
        lensController.displayStartAllowed = { [weak self] in self?.glasses.lifecycle.displayStartAllowed ?? true }
        lensController.onDisplayUnresponsive = { [weak self] in self?.glasses.displayUnresponsive() }
        // Patch M2 V13 / I-K1: "turn the lens on" with the lens lost runs the deliberate Reconnect.
        lensController.onDeliberateReconnect = { [weak self] source in self?.glasses.deliberateReconnect(source: source) ?? false }
        // Patch M2 review: a voice "show it" on a lost lens asks through the automatic rules (flapping, budget, backoff).
        lensController.onAutomaticReask = { [weak self] in
            Task { @MainActor [weak self] in _ = await self?.glasses.requestCreate(.sessionEnded) }
        }
        lens.onStartResult = { [weak self] result in
            self?.glasses.displayStartResult(ok: result.ok, verdict: result.verdict)
            self?.refreshLensLossCause()
        }
        // FIX_PLAN §1.4: HFP must not come up within 3 s of a session create / stop.
        conversation.glassesGate = { [weak self] in
            guard let self else { return 0 }
            // Patch M3 review: a cold Talk's gate shares one budget with the lens race (ColdTalkHold).
            let until = self.coldTalkHoldUntilNs
            let waited = await self.glasses.waitForQuietAfterTransition(holdUntilNs: until)
            if let until {
                let start = until - UInt64(ColdTalkHold.budget * 1_000_000_000)
                self.log.log("conv_cold_talk_hold", data: ["ms": .double(ProbeClock.ms(from: start, to: ProbeClock.monoNs())),
                                                           "gate_ms": .double(waited),
                                                           "budget_ms": .double(ColdTalkHold.budget * 1000)])
            }
            return waited
        }
        // BIG_ROUND_PLAN D3: the C2 fallback needs glasses speech; attach it only if the glasses
        // mic permission is already granted (never opens Meta AI mid-start).
        conversation.attachGlassesSpeechSilently = { [weak self] in
            guard let self, let session = self.glasses.deviceSession, self.glasses.status == .started else { return false }
            return await self.attachSpeechSilently(session)
        }
    }

    /// Speech for the C2 fallback: attached only when the DAT microphone permission is already
    /// granted (silent check). Returns true when speech is attached afterwards.
    private func attachSpeechSilently(_ session: DeviceSession) async -> Bool {
        if speech.isAttached { return true }
        guard await glasses.microphonePermissionGrantedSilently(), session === glasses.deviceSession else { return false }
        do {
            try speech.attach(to: session)
            speechAttached = true
            log.log("app_speech_attach", data: ["reason": "c2_fallback", "ok": true])
            return true
        } catch {
            log.log("app_speech_attach", data: ["reason": "c2_fallback", "ok": false, "error": .string(String(describing: error))])
            return false
        }
    }

    /// FIX_PLAN §5.3: wake a scaled-to-zero server before the first Talk (fire-and-forget).
    func warmUpServer(reason: String) {
        let now = Double(ProbeClock.monoNs()) / 1e9
        guard warmUp.take(paired: api.hasValidDevice, now: now) else { return }
        let api = self.api
        let log = self.log
        Task {
            let result = await api.health()
            log.log("api_warm", data: ["ms": .double(result.ms), "status": .int(result.status), "reason": .string(reason)])
        }
    }

    /// FIX_PLAN §1.5: after 2 s in the foreground with no session and no conversation, ask once.
    private func scheduleForegroundCreate() {
        let now = Double(ProbeClock.monoNs()) / 1e9
        activeSince = now
        foregroundCreateTask?.cancel()
        foregroundCreateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled, self.activeSince != nil,
                  AppModelAppState.current() == "active", self.isVoiceCold,
                  self.glasses.deviceSession == nil, self.glassesRegistration == .registered else { return }
            self.foregroundCreateTask = nil
            await self.glasses.requestCreate(.appForeground)
        }
    }

    func voiceStateChanged(_ voice: VoiceState) {
        let wasCold: Bool
        switch previousVoice { case .off, .ended: wasCold = true; default: wasCold = false }
        previousVoice = voice
        // s1023 L1b: the first free moment answers a floor-busy lens recovery (no wait for its 2 s re-check).
        if ConversationFloor.isFree(voice) { glasses.conversationFloorFreed() }
        // W2 leave-now L11: no leave network tick while a call connects (critique G); a freed floor checks a stale plan.
        leaveNow.voiceChanged(voice, wasCold: wasCold)
        // The Live Activity's "open N min" counts from the real gate (a cold Talk opens it on connect, D7).
        if conversation.micOpen && micOpenedAt == nil { micOpenedAt = Date() }
        if !conversation.micOpen { micOpenedAt = nil }
        if !voice.micOpen { micOpenedAt = nil; reminderDue = false }
        if wasCold && !isVoiceCold {
            glasses.conversationStarted()   // Patch M3b (idempotent; startVoice told it first on a cold Talk)
            sessionMicRoute = configuredMicRoute
            location.refreshIfNeeded()
            // Patch M2 C14: `location_state` at every call start (codes only).
            log.log("location_state", data: LocationPermissionPolicy.logFields(mode: settings.experience.location,
                                                                               auth: location.auth,
                                                                               hasCity: conversation.nearCity != nil))
            if isPaired { Task { try? await memory.refresh() } }
            memoryCallStarted()
            handsConversationStarted()
        }
        if !wasCold && isVoiceCold {
            sessionMicRoute = nil
            history.purgeExpired()
            glasses.conversationEnded()
            handsConversationEnded()
        }
        // FIX_PLAN §1.5: the conversation paused / went to standby / off while the lens session is
        // missing or dead: ask for one (the policy waits until HFP has been down 3 s).
        switch voice {
        case .paused, .standby, .off, .ended:
            // Only inside / at the end of a conversation (not the initial OFF at launch).
            if !wasCold, glasses.deviceSession == nil || glasses.sessionIsDead, glassesRegistration == .registered {
                Task { await self.glasses.requestCreate(.conversationPaused) }
            }
        default:
            break
        }
        liveActivity.apply(voice: voice, snapshot: liveSnapshot(for: voice))
        setup.voiceChanged(voice)
        if wasCold != isVoiceCold {
            refreshIdleStart(reason: isVoiceCold ? "conversation_ended" : "conversation",
                             settle: isVoiceCold ? IdleStartPolicy.settleAfterConversation : 0)
        }
    }

    // MARK: Lens idle start (Build B G5, flag `flagLensIdleStart`)

    /// Re-decides the resting `Mic off · Talk` frame shown while no conversation is live.
    func refreshIdleStart(reason: String, settle: Double = 0) {
        if settle > 0 {
            // Decide after the ended conversation has given the display back (clear, stop).
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
                self?.refreshIdleStart(reason: reason)
            }
            return
        }
        var i = IdleStartInputs()
        i.flagOn = settings.experience.flagLensIdleStart
        i.lensAttached = lensAttached
        i.sessionStarted = glassesStatus == .started
        i.conversationLive = !isVoiceCold || lensController.conversationActive
        i.lensHidden = lensController.availability == .hidden
        i.otherFrameUp = lensController.otherPhoneFrameUp
        i.don = glasses.wearPolicy.don
        i.hinge = glasses.wearPolicy.hinge
        i.thermal = glasses.wearPolicy.thermal
        if let id = glasses.deviceSession?.deviceId ?? glasses.activeDeviceId { i.battery = glasses.deviceInfo[id]?.batteryLevel }
        // S1023 fix lens-glasses#0: a don, unfold, session start or lens attach since the last reading ends the wearer's
        // dismiss of the idle frame, before the decision.
        lensController.noteIdleStartInputs(i)
        let decision = IdleStartPolicy.wanted(i)
        if !decision.wanted, decision.reason == "flag_off", !lensController.idleStartFrameShown { return }
        lensController.setIdleStartWanted(decision.wanted, reason: decision.wanted ? reason : decision.reason)
    }
}
