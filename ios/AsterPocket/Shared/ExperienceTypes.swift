// Lens-experience shared vocabulary (LENS_EXPERIENCE.md §1-§12). Owner: coordinator (frozen).
//
// PURE FILE: Foundation only. It is compiled into the app AND the hostless
// AsterPocketTests bundle, so it must never import MWDAT*, WebRTC, SwiftUI,
// UIKit or ActivityKit, and must never reference app-only types (ProbeLog,
// AppModel, LensDisplay, ...). A change to any shape here needs the
// coordinator and an update to docs/EXPERIENCE_IMPL_PLAN.md §3 in the same change.
//
// Nothing here is hardware-verified. Constants tagged [HW Hn] stay provisional
// until test Hn in LENS_EXPERIENCE.md §13 has run on the founder's glasses.

import Foundation

// MARK: - Voice / mic state (§4.1)

/// Why the mic closed into PAUSED (§4.1 PAUSED row). The mic never reopens by itself.
enum PauseCause: String, Codable, Sendable, CaseIterable {
    case userPinch          // lens Pause
    case userVoice          // "pause" / "stop listening" / "mute"
    case phone              // phone app button
    case liveActivity       // Live Activity Pause
    case intent             // Shortcut / Siri "Pause Aster"
    case call               // phone call interruption
    case siri               // Siri interruption
    case audioInterruption  // other AVAudioSession interruption
    case systemSession      // DeviceSessionState .paused (temple tap) [HW H8]
    case doff               // DonState .doffed for < 2 min
    case routeLost          // the verified audio route went away
    case micLost            // mic frame clock stale > 2 s (degraded channel)
}

/// Why a conversation ended (ENDED / OFF rows).
enum EndCause: String, Codable, Sendable, CaseIterable {
    case userPhone          // End on the phone / Live Activity End
    case userVoice          // "end Aster"
    /// DeviceSessionState .stopped with a signature proven to be the wearer's own gesture.
    /// Was `glassesTapHold` (renamed BIG_ROUND_PLAN §3, FIX_PLAN §3.3): an unrequested stop is
    /// NOT assumed to be a gesture. Used only if hardware run R6 proves a distinct signature.
    case glassesStopped
    case folded             // HingeState .closed
    case doffLong           // doffed for >= 2 min
    case warmTimeout        // voice warm time passed in STANDBY / PAUSED (-> OFF, not ENDED)
    case sessionLimit       // Realtime session cap reached (rotation failed)
    case deviceError        // fatal DeviceSessionError (§4.4 table)
    case thermal            // thermal critical / emergency / peak power
    case battery            // battery critical
    case offlineGaveUp      // OFFLINE and the wearer chose Done
}

/// The conversation side of the lens state model (§4.1). The lens side
/// (dismissed / hidden / lost) is `LensAvailability`, orthogonal to this.
enum VoiceState: Equatable, Sendable {
    /// No voice session (OFF). Nothing on the lens.
    case off
    /// Session being created (cold Talk) or replaced (rotation with the mic open). Plan D7: the
    /// cold call has no buffered start, so the gate (and its mic-open earcon) opens only once the
    /// call is connected; the word is "Connecting", never "Listening" (T2).
    case connecting
    /// MicGate open AND mic frames < 2 s old (T2).
    case listening
    /// speech_started (side-talk quiet rules apply to whether the lens shows it).
    case hearing
    /// speech_stopped and still no audio 400 ms later.
    case thinking
    /// An async tool has been pending > 0.7 s.
    case working(topic: String)
    /// The glasses camera is taking the one still the wearer asked for (FAST_SEARCH_AND_VISION_SPEC
    /// §9.5): from the end of the preamble until the photo is sent or the look ends.
    case looking(topic: String)
    /// Player queue has audible samples (never from network events, PM 3).
    case speaking
    /// Mic closed, place kept.
    case paused(PauseCause)
    /// Conversation window expired / "that's all"; mic closed, session warm.
    case standby
    /// Transport lost; the mic gate stays open, frames discarded locally.
    case reconnecting(attempt: Int, of: Int)
    /// 3 failed reconnects within 60 s, or no network. Mic closed (micLost).
    case offline
    /// Session ended (terminal until the next Talk).
    case ended(EndCause)

    /// Mic gate open in this state (drives T2 words and the Live Activity).
    var micOpen: Bool {
        switch self {
        case .connecting, .listening, .hearing, .thinking, .working, .looking, .speaking, .reconnecting: return true
        case .off, .paused, .standby, .offline, .ended: return false
        }
    }

    /// The single state word shown on lens, phone and Live Activity (§2.6). nil = nothing shown.
    var stateWord: StateWord? {
        switch self {
        case .off, .ended: return nil
        case .connecting: return .connecting
        case .listening: return .listening
        case .hearing: return .hearing
        case .thinking: return .thinking
        case .working: return .working
        case .looking: return .looking
        case .speaking: return .speaking
        case .paused, .standby: return .micOff
        case .reconnecting: return .reconnecting
        case .offline: return .offline
        }
    }

    /// Stable short name for logs.
    var logName: String {
        switch self {
        case .off: return "off"
        case .connecting: return "connecting"
        case .listening: return "listening"
        case .hearing: return "hearing"
        case .thinking: return "thinking"
        case .working: return "working"
        case .looking: return "looking"
        case .speaking: return "speaking"
        case .paused(let c): return "paused(\(c.rawValue))"
        case .standby: return "standby"
        case .reconnecting(let a, let n): return "reconnecting(\(a)/\(n))"
        case .offline: return "offline"
        case .ended(let c): return "ended(\(c.rawValue))"
        }
    }
}

/// Lens availability, independent of the voice state (§4.1 LENS rows, §4.4).
enum LensAvailability: Equatable, Sendable {
    /// No conversation yet (display not started; held per wear, started per conversation [HW H12]).
    case idle
    /// `display.start()` issued, waiting for `.started`.
    case starting
    case available
    /// Back ended the display session; restarted for the next asked-for card or Talk (>= 10 s apart) [HW H11].
    case dismissed
    /// "hide the lens" / phone Hide lens: sticky until "show it", Show lens, or Talk from mic-closed.
    case hidden
    /// send threw, display stopped without user cause, call screen, thermal >= severe, display-only error.
    case lost(LensNotSentReason)
    /// Settings "Show cards: Off" (voice only). Rail frames are still sent; cards are not.
    case cardsOff
}

/// `show_card` result `reason` values (§8.5). Raw values are the wire strings.
enum LensNotSentReason: String, Codable, Sendable, CaseIterable {
    case lensOff = "lens_off"
    case userHidLens = "user_hid_lens"
    case userDismissedRestarting = "user_dismissed_restarting"
    case callScreen = "call_screen"
    case thermal = "thermal"
    case invalid = "invalid"
    case duplicate = "duplicate"
}

/// Why `MicGate` opened or closed (§10.1). `open` accepts only `.userTalk` (T1).
enum MicReason: String, Codable, Sendable, CaseIterable {
    case userTalk, userPause, voicePause, windowExpired, interruption, systemPause, doff, ended, micLost
}

/// Where a deliberate Talk came from (§6.4). Every one of these maps to `MicReason.userTalk`.
enum TalkSource: String, Codable, Sendable, CaseIterable {
    case lensPinch, actionButton, siri, shortcut, liveActivity, phoneApp, voiceInvocation, retryMic, tryAgain, bandTalk
}

/// Where a control action came from (logs; §6.1-§6.3).
enum ActionSource: String, Codable, Sendable, CaseIterable {
    case lens, band, voice, phone, liveActivity, intent, timer, system
}

// MARK: - Lens vocabulary (§2.5, §2.6)

/// Pure mirror of the DAT `IconName` cases Aster uses (checked against the 1.0.0 enum in the spec).
/// Mapped to `IconName` only inside Glasses/LensCards*.swift (P1).
enum LensGlyph: String, Codable, Sendable, CaseIterable {
    case speechBubble, threeDotSpeechBubble, threeDotsHorizontal, speakerWithTwoArcs, speechBubbleOff
    case twoArrowsClockwise, iCircle, x, arrowULeft, globeWesternHemisphere, pencil
    case checkmarkCircle, checkmark, starFilled, starOutline, exclamationTriangle, exclamationCircle
    case twoLinesParallel, arrowRight, caretDown
    /// Looking (vision spec §9.5): DAT 1.0.0 `IconName.eye` (MWDATDisplay.swiftinterface:547).
    case eye
    /// Quiet mode as an icon after the state word (STABILITY_SPEC §4.2): DAT 1.0.0 `IconName.speakerOff`.
    case speakerOff
}

/// One word per state, identical on lens, phone and Live Activity (§2.6). <= 14 characters.
enum StateWord: String, Codable, Sendable, CaseIterable {
    case listening, hearing, thinking, working, speaking, micOff, reconnecting, offline
    /// Cold start before the mic is really open (plan D7; not in the spec's §2.6 table).
    case connecting
    /// The glasses camera is taking one still (FAST_SEARCH_AND_VISION_SPEC §9.5).
    case looking
    /// Build A voice memo (docs/BUILD_A_PLAN.md §3.1): the glasses HFP mic is recording a memo and
    /// Aster is not listening. Mic truth (T2): the mic IS open, but only for the memo.
    case recording

    /// The words live in `LensCopy.stateWord` (Lens/LensCopy.swift, owner L, BUILD_A_PLAN §4) so the
    /// STABILITY_SPEC §4.1 copy can change without touching this frozen file.
    var text: String { LensCopy.stateWord(self) }

    var glyph: LensGlyph {
        switch self {
        case .connecting: return .twoArrowsClockwise
        case .looking: return .eye
        case .listening: return .speechBubble
        case .hearing: return .threeDotSpeechBubble
        case .thinking: return .threeDotsHorizontal
        // Patch M2 I-V5 (FIX_PLAN rank 22): no globe on the lens; Working is a plain "…".
        case .working: return .threeDotsHorizontal
        case .speaking: return .speakerWithTwoArcs
        case .micOff: return .speechBubbleOff
        case .reconnecting: return .twoArrowsClockwise
        case .offline: return .exclamationTriangle
        case .recording: return .speechBubble
        }
    }
}

/// Every lens button verb (§2.6, §6.2). Labels are <= 10 characters, verb first, English-only in v1.
enum LensAction: String, Codable, Sendable, CaseIterable {
    case talk, pause, stop, done, hide, cancel, next, more, gotIt, endList, sources, lastCard
    case save, notNow, undo, forget, tryAgain, retryMic
    /// Memory v2 "Update this?" card (MEMORY_SPEC §5.3-§5.4): Not now (focus) · Update.
    case update
    /// Lens self-test / setup nonce card ("I see it"). Passing needs this click (PM 2, PM 28).
    case confirmSeen
    /// Quiet mode on / off (docs/DISCRETION_SPEC.md §1): the secondary of the rail-only Listening
    /// frame, reached with a band swipe then a pinch. No icon, so both rails fit 552 px.
    case goQuiet, speak
    /// Pairing on the glasses (BIG_ROUND_PLAN §3, G): the owner typed the lens code on the web
    /// page; the wearer pinches Approve (or Decline) on the lens. Setup frames only.
    case approve, decline
    /// Build A voice memo (BUILD_A_PLAN §3.1): start a memo from the lens (owner M handles it).
    case record
    /// Build A choice buttons (BUILD_A_PLAN §3.1): the first / second option of the `choices` card
    /// page on screen. The renderer draws the option text from the card, not `label` (owner L).
    case choiceA, choiceB
    /// Build B Activity panel (BUILD_B_PLAN §3.1): open the newest done, unopened task's result card.
    /// A rail secondary only, never inside a task line (TASKS spec §2.3).
    case open
    /// Patch M4 (docs/visuals-m4/SPEC.md §4.5, BUILD_PLAN Step 0): picture and zoom rail buttons. The phone
    /// voice parser (owner V) maps the same words; the lens (owner L) draws them only on picture views.
    case zoomIn, zoomOut, bigger, close, prev
    /// Wave 2 capture (docs/wave2/capture-design.md §2.6): the capture card's primary, "Add" (CaptureCard's Add stage).
    /// Nothing puts it on a rail before C8's capture run.
    case add

    /// The labels live in `LensCopy.action` (Lens/LensCopy.swift, owner L): STABILITY_SPEC §4.3.
    var label: String { LensCopy.action(self) }

    /// Button icon (§2.5). Lens polish (docs/DISCRETION_SPEC.md §5, CRITIQUE-lens 2, 10, 15):
    /// Talk has none (the speech bubble is the Listening glyph and made Mic off look like
    /// Listening), Stop has none (✕ read as "close card", but the card survives Stop), ✓ only
    /// on Done and Got it, Save carries the memory pencil. Hide, Not now, Forget, Last card,
    /// I see it, Go quiet and Speak carry none.
    var glyph: LensGlyph? {
        switch self {
        case .pause: return .twoLinesParallel
        case .cancel, .endList: return .x
        case .done, .gotIt: return .checkmark
        case .save, .update: return .pencil
        case .next: return .arrowRight
        case .more: return .caretDown
        case .undo: return .arrowULeft
        case .tryAgain, .retryMic: return .twoArrowsClockwise
        // Patch M2 I-V5: Sources has no glyph (plain text, no globe).
        case .sources, .talk, .stop, .hide, .notNow, .forget, .lastCard, .confirmSeen, .goQuiet, .speak, .approve, .decline: return nil
        case .record, .choiceA, .choiceB: return nil
        // Patch M4: plain-text picture buttons (Prev mirrors Next's arrow only if owner L asks; none for now).
        case .zoomIn, .zoomOut, .bigger, .close, .prev: return nil
        // Wave 2 capture: plain text, as Approve (✓ stays on Done and Got it).
        case .add: return nil
        case .open: return .checkmarkCircle
        }
    }
}

/// Why a frame is sent (§3.3, §9.2). Only `.cosmetic` frames may be held back while a
/// 2-button card is up; `.micTruth` and SPEAKING entry always go (T2, T4).
enum FrameClass: String, Codable, Sendable {
    case content
    case micTruth
    case cosmetic
}

/// The three problem channels plus plain notes (§5.11, T8).
enum NoteChannel: String, Codable, Sendable {
    case status, degraded, failed, info, caption, chip
}

// MARK: - Big round shared seams (docs/BIG_ROUND_PLAN.md §3; coordinator-frozen shapes)

/// Why the lens is lost, next to `LensAvailability.lost` (FIX_PLAN §4.1). The model only ever
/// sees `lens_off`; the phone shows the cause in plain words (NowPresentation, owner U).
/// Producer: GlassesSession / LensController (owner R). Nothing here is hardware-verified.
enum LensLossCause: String, Codable, Sendable, Equatable, CaseIterable {
    /// The glasses ended the DAT session; a new one is created on the next trigger.
    case glassesEnded
    /// A new session is deferred while the glasses audio (HFP) is up; it comes back on a pause.
    case waitingForPause
    case disconnected
    /// The glasses' display app (DWA) is not responding; one recovery attempt is pending.
    case glassesAppNotResponding
    /// The recovery failed too: the power-switch fix (How to fix) is needed.
    case glassesAppStuck
    /// The automatic re-create budget is spent: the wearer taps Reconnect lens.
    case reconnectPaused
    /// display.start() did not reach `.started` (not a DWA fault); the next Talk retries.
    case displayDidNotStart
    /// The glasses are off the face (doffed); the session is re-created when they go back on.
    case doffed
    case thermal
    case callScreen
}

/// What a cold voice start is doing while `VoiceState.connecting` (FIX_PLAN §5.3). Producer:
/// ConversationController (owner R); shown on the phone and Live Activity (owner U). The lens
/// keeps its plain Connecting frame (discreet).
enum VoiceConnectStage: String, Codable, Sendable, Equatable, CaseIterable {
    /// 0-5 s after the call request: "Connecting".
    case connecting
    /// > 5 s: "Still connecting…".
    case stillConnecting
    /// The one automatic retry after a slow / failed upstream: "Voice service is slow. Trying again…".
    case retrying

    var phoneText: String {
        switch self {
        case .connecting: return "Connecting"
        case .stillConnecting: return "Still connecting\u{2026}"
        case .retrying: return "Voice service is slow. Trying again\u{2026}"
        }
    }
}

/// The one honest status line for background work (BIG_ROUND_PLAN requirement 4).
enum TaskStatusKind: String, Codable, Sendable, Equatable, CaseIterable {
    case search     // quick_search lane
    case research   // research / search_web lane
    case look       // glasses camera look
}

enum TaskStatusPhase: Equatable, Sendable {
    case running
    case done
    /// `retryable`: Try again is offered (only where a retry can help, SearchFailureCopy).
    case failed(retryable: Bool)
}

/// One status line, identical in meaning on lens and phone. Producer: ToolRouter / the look
/// path (owner V) through `ConversationController.taskStatus`; consumers: the lens note row
/// (owner V) and the phone Home fact line (owner U, via `NowInput.taskStatus`). The words come
/// only from `TaskStatusCopy` (Conversation/Logic/TaskStatusPolicy.swift, owner V).
struct TaskStatusLine: Equatable, Sendable {
    /// The tool call id (or look id) the line belongs to; a newer line replaces an older one.
    let id: String
    let kind: TaskStatusKind
    var phase: TaskStatusPhase
    /// Short topic, already cut for the lens (<= 20 visible characters); may be empty.
    let topic: String
    /// Monotonic seconds (ProbeClock) when the work started / reached a terminal phase.
    let startedAt: Double
    var endedAt: Double?

    var isTerminal: Bool { phase != .running }
}

// MARK: - Settings (§4.3, §11.5)

/// Conversation window. FOUNDER OVERRIDE (2026-10-01): the default is `.untilPause`:
/// Aster stays available during an explicitly started session until the wearer
/// pauses or leaves. The shorter windows remain options.
enum MicWindow: String, Codable, Sendable, CaseIterable {
    case s30, s60, m2, m10, untilPause

    /// Seconds without addressed speech before the mic closes; nil = never by timer.
    var seconds: Double? {
        switch self {
        case .s30: return 30
        case .s60: return 60
        case .m2: return 120
        case .m10: return 600
        case .untilPause: return nil
        }
    }

    var title: String {
        switch self {
        case .s30: return "30 s"
        case .s60: return "60 s"
        case .m2: return "2 min"
        case .m10: return "10 min"
        case .untilPause: return "Until I pause"
        }
    }
}

/// Voice warm time after the mic closes (§4.3).
enum WarmTime: String, Codable, Sendable, CaseIterable {
    case m1, m2, m5
    var seconds: Double { self == .m1 ? 60 : self == .m2 ? 120 : 300 }
    var title: String { self == .m1 ? "1 min" : self == .m2 ? "2 min" : "5 min" }
}

/// Sounds setting (§7). `.off` keeps mic-open/close unless the wearer confirmed on the phone.
enum SoundsMode: String, Codable, Sendable, CaseIterable {
    case all, micOnly, off
    var title: String { self == .all ? "All" : self == .micOnly ? "Mic only" : "Off" }
}

/// Lens position (§12): Middle lifts the stack by 48 px. [HW H1]
/// Earcon rendering (docs/DISCRETION_SPEC.md §4). Subtle (default): −6 dB and 60 % length,
/// same contours and rhythm. Standard: the LENS_EXPERIENCE.md §7 set. Audibility of both [HW H7].
enum EarconStyle: String, Codable, Sendable, CaseIterable {
    case subtle, standard
    var title: String { self == .subtle ? "Subtle" : "Standard" }
}

enum LensPosition: String, Codable, Sendable, CaseIterable {
    case low, middle
    var lift: Double { self == .low ? 0 : 48 }
    var title: String { self == .low ? "Low" : "Middle" }
}

/// Card time (§9.1): scales the first TTL term only.
enum CardTimeScale: String, Codable, Sendable, CaseIterable {
    case shorter, standard, longer
    var factor: Double { self == .shorter ? 0.7 : self == .standard ? 1.0 : 1.5 }
    var title: String { self == .shorter ? "Shorter" : self == .standard ? "Standard" : "Longer" }
}

/// Undo window for Saved / Forgotten cards (§5.8).
enum UndoWindow: String, Codable, Sendable, CaseIterable {
    case s8, s15, s30
    var seconds: Double { self == .s8 ? 8 : self == .s15 ? 15 : 30 }
    var title: String { self == .s8 ? "8 s" : self == .s15 ? "15 s" : "30 s" }
}

/// History retention on this phone (§10.3). s1023 J4: `all` ("Keep all") never reaches a cutoff; its `days` is
/// `keepAllDays` so every `days == nil` check keeps meaning Off. An older build decodes "all" as the default (7 days).
enum HistoryRetention: String, Codable, Sendable, CaseIterable {
    case off, d1, d7, d30, all
    static let keepAllDays = 36_500
    var days: Int? {
        switch self {
        case .off: return nil
        case .d1: return 1
        case .d7: return 7
        case .d30: return 30
        case .all: return Self.keepAllDays
        }
    }
    var title: String {
        switch self {
        case .off: return "Off"
        case .d1: return "1 day"
        case .d7: return "7 days"
        case .d30: return "30 days"
        case .all: return "Keep all"
        }
    }
}

/// Location context (§8.6, §10.3): city name only, reduced accuracy.
enum LocationMode: String, Codable, Sendable, CaseIterable {
    case off, cityOnly
    var title: String { self == .off ? "Off" : "City only" }
}

/// Wave 2 leave-now (docs/wave2/leave-now-design.md §6.5, §8): "How you travel" on the Time to leave screen. Auto walks
/// up to the walk limit and takes transit only when it is clearly faster; Walk always walks (up to 60 min); Public
/// transport takes transit, else walks.
enum LeaveMode: String, Codable, Sendable, CaseIterable {
    case auto, walk, transit
    var title: String {
        switch self {
        case .auto: return "Auto"
        case .walk: return "Walk"
        case .transit: return "Public transport"
        }
    }
}

/// Wave 2 capture (docs/wave2/capture-design.md §6 with its Critique M18): Developer › "Capture stream", the glasses camera
/// stream a capture's one still comes from. High at 7 fps (D9 as revised: one sharper keyframe and less Bluetooth load next
/// to HFP); High · 15 and Medium · 15 are for the P-C2 A/B. C7: a capture's still asks for it (AppModel+Capture maps it to
/// DAT's stream configuration); nothing takes one yet (C8). The other capture settings reuse C2-C4's enums: CaptureAskFirst,
/// CaptureAlert and CaptureReaderRoute.
enum CaptureStream: String, Codable, Sendable, CaseIterable {
    case high7, high15, medium15
    var title: String {
        switch self {
        case .high7: return "High · 7 fps"
        case .high15: return "High · 15 fps"
        case .medium15: return "Medium · 15 fps"
        }
    }
    /// DAT's StreamingResolution name and the frame rate, as `cam_add` logs them.
    var resolution: String { self == .medium15 ? "medium" : "high" }
    var frameRate: Int { self == .high7 ? 7 : 15 }
    /// C7: what a capture tries once more when addCamera refuses this stream: the look's own (Medium · 15, today's
    /// .medium at 15 fps), and nothing after it. Nothing here says which stream the glasses accept (P-C2).
    var fallbackAfterRefusal: CaptureStream? { self == .medium15 ? nil : .medium15 }
}

/// Patch M2 C14 (FIX_PLAN rank 15; audit voice V6): CoreLocation's authorization, as plain values.
enum LocationAuth: String, Sendable, CaseIterable {
    case notDetermined = "not_determined", denied, restricted, whenInUse = "when_in_use", always
    var allowed: Bool { self == .whenInUse || self == .always }
}

/// Patch M2 C14: City only must actually ask. Across all 8 hardware boots there were 0 `location_city`
/// events: the personal profile set City only, but permission was only ever requested from the Settings
/// setter, so a `notDetermined` install never asked and never had a city.
enum LocationPermissionPolicy {
    /// Ask now: City only, never asked, and the app is in front (iOS shows the prompt only then).
    static func shouldRequest(mode: LocationMode, auth: LocationAuth, appActive: Bool) -> Bool {
        mode == .cityOnly && auth == .notDetermined && appActive
    }

    /// The city kept from the last fix may be used while no fresh one exists (a background start), only in
    /// City only with permission; it is never logged.
    static func usableStoredCity(mode: LocationMode, auth: LocationAuth, stored: String?) -> String? {
        guard mode == .cityOnly, auth.allowed, let city = stored?.trimmingCharacters(in: .whitespacesAndNewlines),
              !city.isEmpty, city.count <= 80 else { return nil }
        return city
    }

    /// `location_state {mode, auth, has_city}` at every call start (codes only).
    static func logFields(mode: LocationMode, auth: LocationAuth, hasCity: Bool) -> [String: JSONValue] {
        ["mode": .string(mode.rawValue), "auth": .string(auth.rawValue), "has_city": .bool(hasCity)]
    }
}

/// Preferred mic, chosen once per conversation (§11.5, PM 5). Maps to the existing AudioConfig.
enum PreferredMic: String, Codable, Sendable, CaseIterable {
    case glasses, phone, earbuds
    var title: String { self == .glasses ? "Glasses" : self == .phone ? "Phone" : "Earbuds" }
    /// Route-qualifier note shown when the mic is not the glasses mic (§4.1). nil for glasses.
    var qualifier: String? { self == .glasses ? nil : self == .phone ? "Phone mic" : "Earbud mic" }
}

/// Every user-facing experience setting (§11.5) plus internal flags (§6.1, §5.13).
/// Persisted inside `AppSettings.experience`. Tolerant decoding keeps defaults for missing keys.
struct ExperienceSettings: Codable, Equatable, Sendable {
    // Listening
    var micWindow: MicWindow = .untilPause
    var strictMode = false
    /// Foundation patch F2-4: 5 min (was
    /// 2 min). Installed values move once (`LensLifecycleMigration`).
    var warmTime: WarmTime = .m5
    var preferredMic: PreferredMic = .glasses
    /// "Until I pause" phone reminder interval (§4.3: every 30 min).
    var untilPauseReminderMinutes = 30
    // Lens
    var showCards = true
    var lensPosition: LensPosition = .low
    /// Shown only if H4 shows send() resets the dim timer [HW H4].
    var keepMicIndicatorVisible = true
    var captionAster = false
    var cardTime: CardTimeScale = .standard
    // Sound
    var sounds: SoundsMode = .all
    /// The wearer confirmed "Sounds: Off" on the phone; only then do mic earcons stop (§7).
    var soundsOffConfirmed = false
    var cueStyle: EarconStyle = .subtle
    // Discretion (docs/DISCRETION_SPEC.md)
    /// Answers: Lens only (quiet). Toggled by voice, the lens rail and the phone; persists.
    var quietMode = false
    /// Saved notes and personal details go on the lens, not out loud, unless asked (§3).
    var privateToLens = true
    /// Offer quiet once per wear after two soft turns (§1). Never switches by itself.
    var suggestQuiet = true
    /// While quiet: hear whispers (lower VAD threshold, no noise reduction, 700 ms silence) (§2).
    var whisperListening = true
    // Privacy
    var historyRetention: HistoryRetention = .d7
    var undoWindow: UndoWindow = .s8
    var memoryEnabled = true
    var location: LocationMode = .off
    // Internal flags (not user-facing in shipping builds)
    var flagVoiceInvocation = false        // asterVoiceInvocation (§6.1, H15)
    var flagExperimentalBandTalk = false   // asterExperimentalBandTalk (§6.1, PM 29)
    var flagBitmapHero = false             // asterBitmapHero (§5.13, K9)
    /// H12 outcome: hold the display started for the whole wear instead of per conversation (§4.4).
    var holdDisplayForWear = false
    /// H8 outcome: notifications also report the device session `.paused`, so a system pause
    /// closes the mic only after 3 s (§4.2). Off until H8 runs [HW H8].
    var notificationsPauseSession = false
    // Fast answers and vision (FAST_SEARCH_AND_VISION_SPEC §3.7, §11)
    /// F2: send the City-only city (and its country) to aster-api with a quick search. Off until
    /// the founder confirms the City-only consent covers that recipient.
    var quickSearchPlace = false
    /// Settings → Glasses camera (§11): one photo per ask. Off by default.
    var glassesCamera = false
    /// Dev flag gating every camera path until the vision probes pass (§14, GV1-GV6). Off.
    var flagGlassesCamera = false
    /// Test T4 only: send `response.create` right after the image item instead of waiting for
    /// `conversation.item.added` (§10.2). Off.
    var lookCreateWithoutAck = false
    // Big round (docs/BIG_ROUND_PLAN.md)
    /// CHART_SPEC `asterLensCharts`: send chart bitmaps (`Image(image:)`, unproven, C1-C4) to the
    /// lens. Off: charts go up as the text fallback; the phone history still draws them.
    var flagLensCharts = false
    /// Source images on fact cards (phone-fetched, downscaled, https only). Off until C1 passes.
    var flagLensImages = false
    /// FIX_PLAN §1.4 R7b: keep the glasses audio (HFP) up while the mic is paused. Off.
    var keepGlassesAudioWhilePaused = false
    // Memory v2 (docs/memory/MEMORY_SPEC.md §14 rollout; docs/memory/BUILD_PLAN.md §2). Flags live in
    // Developer settings until each step's exit check passes. None is hardware-verified.
    /// S4a: the encrypted phone vault runs dark against a READ-ONLY import copy of the server
    /// notes (server notes untouched). Off.
    var flagMemoryVault = false
    /// S4c: switch-over. Shows the migration screen; after `migrate-out` the vault is the source
    /// of truth and calls mint `memory:"v2"`. Needs `flagMemoryVault`. Off (founder's workspace first).
    var flagMemoryV2 = false
    /// S5 layer R: proactive MEMORY items when the ranker is confident (tau from M4, unmeasured). Off.
    var flagMemoryProactive = false
    /// S5 layer P: pinned preferences (D2: up to 3) sent once at call start and after a reconnect. Off.
    var flagMemoryPins = false
    /// S3 §6.4: draw the recalled card when `recall` is called (M7 on glasses unmeasured [HW]). Off.
    var flagRecallCardAtCall = false
    /// S3 §4.5: memory as appended conversation items instead of the instructions rewrite. Only
    /// if M1 shows the rewrite busts the Realtime cache (unmeasured). Off.
    var flagMemoryContextItems = false
    // Memory v2 user settings (§7.1; used only once v2 is on)
    /// "Aster may suggest saving" (§5.5). On by default; off removes propose_memory at next mint.
    var memorySuggestions = true
    /// "Confirm every save on the lens" (§5.2 step 5). Off.
    var memoryConfirmEverySave = false
    /// "Read saves back when the lens is off" (D6, founder 1 Oct: opt-in; non-private only). Off.
    var memoryReadBackWhenLensOff = false
    // Build A (docs/BUILD_A_PLAN.md §3.1). New keys: tolerant decoding gives existing installs these
    // defaults. Existing keys the personal build turns on go through `PersonalProfile` (once).
    /// "Personal use": one wearer's own copy of Aster. Umbrella for the personal
    /// overrides below and for applying `PersonalProfile` once. On.
    var personalUse = true
    /// The `PersonalProfile.version` already applied to this install (0 = never).
    var personalProfileApplied = 0
    /// A14 personal quiet mode: no spoken research hand-back, no chime or spoken failure for a slow
    /// quick check promoted to research, Live Activity throttled. Amends STABILITY_SPEC §3.2. On.
    var personalQuiet = true
    /// A11: `look` on the glasses mic route (C1) without the V6 probe gate; the glasses capture
    /// light is the indicator. Read with `personalUse`. On. Nothing about the camera is hardware-verified.
    var cameraPersonalOverride = true
    /// A8: a "Weather:" line in the session context (needs Location City only). On.
    var deviceWeather = true
    /// A15: content cards stay until the next addressed topic, Done, or 60 s. On.
    var cardsUntilTopicChange = true
    /// STABILITY_SPEC §7 kill switches (default on).
    var flagSteadyLens = true
    var flagSpeakingHold = true
    var flagWorkSlot = true
    /// STABILITY_SPEC §5.2-§5.3 phone card fallback. Founder approved the card rule (Build A). On.
    var flagCardFallback = true
    var useConservativeWidths = true
    /// STABILITY_SPEC §4.6 Lens ruler result; nil = the conservative width table.
    var lensCalibration: LensCalibration?
    /// A21: `show_card` kind choices as pinchable options. On.
    var flagChoiceButtons = true
    /// A21: a small Wikipedia/Wikimedia picture for "what is X" (needs `flagLensImages`). On.
    var flagDefinitionImages = true
    /// Voice memos (founder, 1 Oct): lens Record / "Aster, record", glasses HFP mic only. On.
    var voiceMemos = true
    // Build B (docs/BUILD_B_PLAN.md §3.1). Tolerant decoding gives existing installs these defaults.
    /// T: the task board (up to 3 at once, no task cancels another), the lens Activity panel, the
    /// phone Now list, `cancel_task` / `task_result`. Off = the Build A single status line. On.
    var flagTaskBoard = true
    /// T: the `research` tool is a "longer look" (POST /api/device/search/longer, 10-20 s, one concise
    /// answer). Off = the old research stream. On (falls back by itself on a server without the route).
    var flagLongerLook = true
    /// R: the 15-minute Realtime renewal opens the next call before closing the old one and hands the
    /// conversation over (summary + last turns). Off = today's close-then-open. On.
    var flagRenewalHandover = true
    /// G: while the app runs and the glasses are connected but no conversation is live, the lens
    /// shows a resting "Aster · Talk" frame so a pinch starts a conversation. Holds a display
    /// session while idle (battery, DAT session rules unmeasured [HW H12]). Foundation patch F2-4: ON (auto-return
    /// otherwise creates a session and draws nothing); installed values move once (`LensLifecycleMigration`).
    var flagLensIdleStart = true
    /// G: the wearer confirmed that the "start Aster" phrase is configured for this app in the Meta
    /// Wearables Developer Center. Until then the voice-invocation copy states the prerequisite and
    /// never claims the phrase works. Off.
    var voiceInvocationConfigured = false
    /// O: on-device bge-small embeddings (Core ML) hybrid with the keyword ranker for `recall`
    /// (docs/open-models/RECOMMENDATIONS.md A1). On: O's B-D8 gate passed at integration (tokenizer
    /// parity exact; prototype recall@3 0.951 vs keyword 0.927, hit@1 0.902 vs 0.878). Phone latency,
    /// load time and RAM are unmeasured [M].
    var flagMemoryEmbeddings = true
    /// O: transcribe voice memo segments on the phone with Apple SpeechTranscriber (iOS 26), falling
    /// back per segment to aster-api (RECOMMENDATIONS.md A2). Off until the HFP memo check (O6).
    var flagMemoLocalTranscription = false
    // Patch A2 (docs: PATCH_A2_PLAN.md §2 X1). New keys: tolerant decoding gives existing installs these defaults.
    /// "Remember conversations" : with
    /// Personal use and the phone vault live, every conversation is kept encrypted on this phone and
    /// facts are learned from it automatically, with no save confirmations (`memory:"auto"`). On.
    var memoryRemembersEverything = true
    /// Dev flag: extract with Apple's on-device model first (Foundation Models, iOS 26) instead of
    /// aster-api. Off: the server route is the default extractor (D-X1-1); the on-device model is
    /// only the fallback when the route is missing or failed twice. Quality unmeasured.
    var flagMemoryExtractOnDevice = false
    /// Patch A2: the one-time move of an install still on `server300` to Patient was done.
    var turnTakingMigrated = false
    // Lens v2 (design/lens-v2/LENS_V2_SPEC.md; 2 Oct). New keys:
    // tolerant decoding gives existing installs these defaults. Nothing here is hardware-verified [HW H1].
    /// The dense, Jarvis-style lens layout (hero centred, details around it, the whole lens when still).
    /// Off = the v1 single-plate cards. On (founder: yes to the whole lens, no 110-character cap).
    var flagLensV2 = true
    /// Lens layout: follow motion (Still uses the whole lens, walking keeps the top clear), or pin one.
    var lensDensity: LensDensitySetting = .auto
    /// Live captions of the conversation (your words and Aster's) on the resting lens. Patch M4 (SPEC §3.7 S5,
    /// 2 Oct): default OFF. Tolerant decoding keeps a stored value.
    var lensCaptions = false
    /// Today's calendar events in the lens strip and the idle screen (EventKit; titles stay on the phone).
    /// On (founder: yes to calendar); asks for calendar access the first time it is needed.
    var lensCalendar = true
    // Patch M2 C13 (founder item b): Settings › You. Sent as "User: <name>." / "Home: <city>." with every
    // session. Optional; tolerant decoding gives existing installs empty values.
    var profileName: String?
    var profileCity: String?
    var profileHome: String?
    /// The "ask the wearer's name once" line has gone out on this install (set once it was sent).
    var profileNameAsked = false
    // Patch M4 (docs/visuals-m4/SPEC.md, BUILD_PLAN Step 0). Tolerant decoding gives existing installs these defaults.
    /// S1 spoken answer card (a reply with no card turned into hero + rows), plus S7 remainder and S8 spoken-number
    /// cards. OFF: the reply transcript never becomes lens text (SPEC §3.1 rule 1, §3.7). Owner R reads it.
    var flagSpokenCards = false
    /// "Zoom in" with no picture up = one glasses photo, saliency crop 2x, full screen (SPEC §4.6). OFF until the
    /// founder says which zoom he meant. Owner V reads it.
    var flagMagnifier = false
    /// Local lens text log (SPEC §7): every content send's visible strings, encrypted with the History key, 7 days,
    /// phone only. ON in this personal build; Developer toggle (owner L).
    var lensTextLog = true
    // Patch M5 (docs/memory-import-m5/SPEC.md rev 2, BUILD_PLAN Step 0). Tolerant decoding gives existing installs
    // these defaults. Nothing here is hardware-verified.
    /// Send things to memory (Share Extension inbox drain, Add menu, look remember, schedule tool, `import: "on"`).
    /// OFF: turned on in `PersonalProfile` only after the Step 6 gates and the founder's own timetable gate
    /// (BUILD_PLAN §5). While off, a drained share shows "Couldn't save · Memory is off", never "Saved".
    var flagMemoryImport = false
    /// Optional third opinion on `notPrinted` timetable entries (SPEC §4.5): rectangle/luma geometry. Bench only. OFF.
    var flagImportGeometry = false
    /// Settings › Lens "Day summary on the first dashboard" (SPEC §5.3). ON.
    var lensDaySummary = true
    /// Track cal (s1023 C1): "pull up my calendar" and calendar questions put the calendar frame on the lens, and
    /// calls carry `import:"on"` for the `schedule` tool even with "Send things to memory" off. ON. Off: the F2 session
    /// byte for byte (no calendar voice path, the M5 card).
    var flagCalendarVoice = true
    /// Foundation patch F2-4: the one-time move of an installed warm time / resting frame to the F2 defaults was done.
    var lensLifecycleMigrated = false
    // s1023 history (docs/s1023/history-design.md). Tolerant decoding gives existing installs this default.
    /// Every new voice session starts with RECENT CONVERSATION (this conversation so far, the last day's conversations
    /// and what Aster looked up), and the context block says every conversation is kept. Off = the old hand-over (the
    /// last 6 lines) and no archived lookups. ON (founder 23 Oct, top-priority bug). Developer › Conversation history.
    var flagRecentContext = true
    /// s1023 J1: the conversation journal (Documents/conversations, plaintext, phone only; Developer section). OFF by
    /// default; `ConversationJournalMigration` turns it on once for Personal use. Records only while History is on.
    var conversationJournal = false
    /// s1023 J4: the one-time move to Keep all + journal on was applied.
    var journalMigrated = false
    // MARK: Wave 2 cloud-bridge (docs/wave2/cloud-bridge-design.md §7; build plan step P7). Tolerant decoding gives
    // existing installs these defaults. Nothing here is hardware-verified, and today's server has no hands lane.
    /// Settings › Personal › Aster's machine. OFF (founder default CB2: he switches it on himself when he pairs the
    /// machine; the design said on). Off: no status probe, no event pump, no `hands:"on"`, no do_task; jobs already on
    /// the server are left alone (the Jobs screen shows them read-only).
    var flagHands = false
    /// "Say results out loud": one spoken sentence when a conversation is live and not quiet, private or in side talk.
    /// Off: results are lens-only, with a chime.
    var handsSpeakResults = true
    /// "Check live prices on the machine" (critique B10): an unsure quick result with no usable figure for a live price,
    /// availability or opening hours hands the check to the machine. Works only with `flagHands` on.
    var flagHandsAutoLive = true
    /// "Notify me on the phone": local notifications while the lens is away, with generic lock-screen words (crit S17).
    var handsPhoneNotices = true
    /// Developer: a send or post waits this many seconds with Cancel (PLAN §3.7); 0 approves at once.
    var handsSendUndoSeconds = 10
    /// Developer: the L1 progress banner for a job's first 10 s (and 8 s after "how's it going?"). Off: the task line only.
    var flagHandsLensProgress = true
    /// Developer: the phone itself catches "stop everything" and "resume the machine". Off: only the model's tool and the
    /// phone button.
    var flagHandsVoiceStop = true
    // MARK: Wave 2 leave-now
    // docs/wave2/leave-now-design.md §8 with its critique (A1, B1, C2, D1, F3). Tolerant decoding gives existing installs
    // these defaults; `PersonalProfile` is not bumped. Read through `LeaveSettings` (LeaveNow/Logic/LeaveTypes.swift).
    // Nothing here is hardware-verified.
    /// Settings › Personal › Time to leave: one silent lens card (or one phone alert) a few minutes before he needs to set
    /// off for his next event with a place. On.
    var leaveNow = true
    /// "How you travel". Auto.
    var leaveMode: LeaveMode = .auto
    /// "Walk up to" (Auto only; Developer › Leave-now, critique F3). 20 min.
    var leaveWalkMaxMinutes = 20
    /// "Arrive early by". 5 min.
    var leaveEarlyMinutes = 5
    /// "Heads-up": the card goes up this long before the leave time (Developer › Leave-now, critique F3). 5 min.
    var leaveHeadsUpMinutes = 5
    /// "Tube and bus times (TfL)": phone-direct, anonymous, the origin rounded to about 100 m (design D2, D12; LN-1
    /// confirms). Off = Apple Maps only. On.
    var leaveTfL = true
    /// "Phone alert when the glasses aren't showing Aster or you aren't using them" and its "Sound". On / on.
    var leavePhoneAlert = true
    var leavePhoneAlertSound = true
    /// Critique D1: "Remind me again at leave time" ("Leave now", "Running late"). Off: only the change follow-up runs.
    var leaveRemindAtLeaveTime = false
    /// "Campus or workplace" (60 characters at most): helps find timetable rooms like "Bush House 2.01". None.
    var leaveCampus: String?
    /// Critique B14: calendars left out of leave-now (EventKit calendar identifiers). None.
    var leaveExcludedCalendarIds: [String] = []
    /// Developer kill switch for the whole feature. On.
    var flagLeaveNow = true
    /// Developer: the phone answers a leave turn's `quick_search` from the plan (no 4-9 s origin-less web search). On.
    var flagLeaveSearchShortcut = true
    /// Developer: the leave card as the resting "Mic off · Talk" frame's content (L14: a content swap on a display that is
    /// already on; it never starts the display). On.
    var flagLeaveIdleCards = true
    /// Developer (critique B1): background wakes (significant moves, places). Off until the LaunchCause guard and LN-H11.
    var flagLeaveBackground = false
    /// Developer (P2): background location for 30 min before each leave time (battery, LN-H9). Off.
    var flagLeaveWindowTracking = false
    /// Developer (critique A1): a lens card cancels the phone alert only when he is clearly engaged. On.
    var flagLeaveLensReplacesAlert = true
    /// Developer (critique C2): the platform row, after LN-H8's daytime captures. Off.
    var flagLeavePlatform = false
    // MARK: Wave 2 capture
    // docs/wave2/capture-design.md §6 with its critique (M18) and the founder decisions CAP-1 and CAP-4. Tolerant decoding
    // gives existing installs these defaults; `PersonalProfile` is not bumped. The capture run (C8), the phone screens (C9)
    // and the voice path (C10) read them. Nothing here is hardware-verified.
    /// Settings › Personal › "Add from camera". OFF in this build: the design and the build plan say on, but capture stays
    /// off by default until the founder turns it on (founder rule for this lane).
    var captureCalendar = false
    /// "Ask before adding" (CAP-1): only when unsure. A clear single event adds at once with Undo; anything unsure asks.
    var captureAskFirst: CaptureAskFirst = .whenUnsure
    /// "Alert" for an added event (CAP-4, D7): 1 hour before.
    var captureAlert: CaptureAlert = .hourBefore
    /// Developer › "Capture reader": Auto (the import route now; the capture route once the session pins capture_event).
    var captureReader: CaptureReaderRoute = .auto
    /// Developer › "Capture stream": High at 7 fps (M18).
    var captureStream: CaptureStream = .high7
    // MARK: Wave 2 fast-answers
    // docs/wave2/fast-answers-design.md §5.10 and §7. Plan step FA1-7 adds this key (the plan had it in FA1-6) because
    // its Settings switch needs it. Tolerant decoding gives existing installs the default; `PersonalProfile` is not bumped.
    /// Settings › Listening › Fast answers: the master switch for early lookups from his own words. OFF: the plan turns it
    /// on only after R-I passes on his journal ("otherwise OFF, and he is told"), and R-I has not run. Nothing reads it
    /// until FA1-6 passes it to the router (`toolRouterFlags()`), so either way the session is today's.
    var fastAnswers = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ExperienceSettings()
        func v<T: Decodable>(_ k: CodingKeys, _ fallback: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? fallback }
        micWindow = v(.micWindow, d.micWindow)
        strictMode = v(.strictMode, d.strictMode)
        warmTime = v(.warmTime, d.warmTime)
        preferredMic = v(.preferredMic, d.preferredMic)
        untilPauseReminderMinutes = v(.untilPauseReminderMinutes, d.untilPauseReminderMinutes)
        showCards = v(.showCards, d.showCards)
        lensPosition = v(.lensPosition, d.lensPosition)
        keepMicIndicatorVisible = v(.keepMicIndicatorVisible, d.keepMicIndicatorVisible)
        captionAster = v(.captionAster, d.captionAster)
        cardTime = v(.cardTime, d.cardTime)
        sounds = v(.sounds, d.sounds)
        soundsOffConfirmed = v(.soundsOffConfirmed, d.soundsOffConfirmed)
        cueStyle = v(.cueStyle, d.cueStyle)
        quietMode = v(.quietMode, d.quietMode)
        privateToLens = v(.privateToLens, d.privateToLens)
        suggestQuiet = v(.suggestQuiet, d.suggestQuiet)
        whisperListening = v(.whisperListening, d.whisperListening)
        historyRetention = v(.historyRetention, d.historyRetention)
        undoWindow = v(.undoWindow, d.undoWindow)
        memoryEnabled = v(.memoryEnabled, d.memoryEnabled)
        location = v(.location, d.location)
        flagVoiceInvocation = v(.flagVoiceInvocation, d.flagVoiceInvocation)
        flagExperimentalBandTalk = v(.flagExperimentalBandTalk, d.flagExperimentalBandTalk)
        flagBitmapHero = v(.flagBitmapHero, d.flagBitmapHero)
        holdDisplayForWear = v(.holdDisplayForWear, d.holdDisplayForWear)
        notificationsPauseSession = v(.notificationsPauseSession, d.notificationsPauseSession)
        quickSearchPlace = v(.quickSearchPlace, d.quickSearchPlace)
        glassesCamera = v(.glassesCamera, d.glassesCamera)
        flagGlassesCamera = v(.flagGlassesCamera, d.flagGlassesCamera)
        lookCreateWithoutAck = v(.lookCreateWithoutAck, d.lookCreateWithoutAck)
        flagLensCharts = v(.flagLensCharts, d.flagLensCharts)
        flagLensImages = v(.flagLensImages, d.flagLensImages)
        keepGlassesAudioWhilePaused = v(.keepGlassesAudioWhilePaused, d.keepGlassesAudioWhilePaused)
        flagMemoryVault = v(.flagMemoryVault, d.flagMemoryVault)
        flagMemoryV2 = v(.flagMemoryV2, d.flagMemoryV2)
        flagMemoryProactive = v(.flagMemoryProactive, d.flagMemoryProactive)
        flagMemoryPins = v(.flagMemoryPins, d.flagMemoryPins)
        flagRecallCardAtCall = v(.flagRecallCardAtCall, d.flagRecallCardAtCall)
        flagMemoryContextItems = v(.flagMemoryContextItems, d.flagMemoryContextItems)
        memorySuggestions = v(.memorySuggestions, d.memorySuggestions)
        memoryConfirmEverySave = v(.memoryConfirmEverySave, d.memoryConfirmEverySave)
        memoryReadBackWhenLensOff = v(.memoryReadBackWhenLensOff, d.memoryReadBackWhenLensOff)
        personalUse = v(.personalUse, d.personalUse)
        personalProfileApplied = v(.personalProfileApplied, d.personalProfileApplied)
        personalQuiet = v(.personalQuiet, d.personalQuiet)
        cameraPersonalOverride = v(.cameraPersonalOverride, d.cameraPersonalOverride)
        deviceWeather = v(.deviceWeather, d.deviceWeather)
        cardsUntilTopicChange = v(.cardsUntilTopicChange, d.cardsUntilTopicChange)
        flagSteadyLens = v(.flagSteadyLens, d.flagSteadyLens)
        flagSpeakingHold = v(.flagSpeakingHold, d.flagSpeakingHold)
        flagWorkSlot = v(.flagWorkSlot, d.flagWorkSlot)
        flagCardFallback = v(.flagCardFallback, d.flagCardFallback)
        useConservativeWidths = v(.useConservativeWidths, d.useConservativeWidths)
        lensCalibration = v(.lensCalibration, d.lensCalibration)
        flagChoiceButtons = v(.flagChoiceButtons, d.flagChoiceButtons)
        flagDefinitionImages = v(.flagDefinitionImages, d.flagDefinitionImages)
        voiceMemos = v(.voiceMemos, d.voiceMemos)
        flagTaskBoard = v(.flagTaskBoard, d.flagTaskBoard)
        flagLongerLook = v(.flagLongerLook, d.flagLongerLook)
        flagRenewalHandover = v(.flagRenewalHandover, d.flagRenewalHandover)
        flagLensIdleStart = v(.flagLensIdleStart, d.flagLensIdleStart)
        voiceInvocationConfigured = v(.voiceInvocationConfigured, d.voiceInvocationConfigured)
        flagMemoryEmbeddings = v(.flagMemoryEmbeddings, d.flagMemoryEmbeddings)
        flagMemoLocalTranscription = v(.flagMemoLocalTranscription, d.flagMemoLocalTranscription)
        memoryRemembersEverything = v(.memoryRemembersEverything, d.memoryRemembersEverything)
        flagMemoryExtractOnDevice = v(.flagMemoryExtractOnDevice, d.flagMemoryExtractOnDevice)
        turnTakingMigrated = v(.turnTakingMigrated, d.turnTakingMigrated)
        flagLensV2 = v(.flagLensV2, d.flagLensV2)
        lensDensity = v(.lensDensity, d.lensDensity)
        lensCaptions = v(.lensCaptions, d.lensCaptions)
        lensCalendar = v(.lensCalendar, d.lensCalendar)
        profileName = (try? c.decodeIfPresent(String.self, forKey: .profileName)) ?? nil
        profileCity = (try? c.decodeIfPresent(String.self, forKey: .profileCity)) ?? nil
        profileHome = (try? c.decodeIfPresent(String.self, forKey: .profileHome)) ?? nil
        profileNameAsked = v(.profileNameAsked, d.profileNameAsked)
        flagSpokenCards = v(.flagSpokenCards, d.flagSpokenCards)
        flagMagnifier = v(.flagMagnifier, d.flagMagnifier)
        lensTextLog = v(.lensTextLog, d.lensTextLog)
        flagMemoryImport = v(.flagMemoryImport, d.flagMemoryImport)
        flagImportGeometry = v(.flagImportGeometry, d.flagImportGeometry)
        lensDaySummary = v(.lensDaySummary, d.lensDaySummary)
        flagCalendarVoice = v(.flagCalendarVoice, d.flagCalendarVoice)
        lensLifecycleMigrated = v(.lensLifecycleMigrated, d.lensLifecycleMigrated)
        flagRecentContext = v(.flagRecentContext, d.flagRecentContext)
        conversationJournal = v(.conversationJournal, d.conversationJournal)
        journalMigrated = v(.journalMigrated, d.journalMigrated)
        // MARK: Wave 2 cloud-bridge
        flagHands = v(.flagHands, d.flagHands)
        handsSpeakResults = v(.handsSpeakResults, d.handsSpeakResults)
        flagHandsAutoLive = v(.flagHandsAutoLive, d.flagHandsAutoLive)
        handsPhoneNotices = v(.handsPhoneNotices, d.handsPhoneNotices)
        handsSendUndoSeconds = v(.handsSendUndoSeconds, d.handsSendUndoSeconds)
        flagHandsLensProgress = v(.flagHandsLensProgress, d.flagHandsLensProgress)
        flagHandsVoiceStop = v(.flagHandsVoiceStop, d.flagHandsVoiceStop)
        // MARK: Wave 2 leave-now
        leaveNow = v(.leaveNow, d.leaveNow)
        leaveMode = v(.leaveMode, d.leaveMode)
        leaveWalkMaxMinutes = v(.leaveWalkMaxMinutes, d.leaveWalkMaxMinutes)
        leaveEarlyMinutes = v(.leaveEarlyMinutes, d.leaveEarlyMinutes)
        leaveHeadsUpMinutes = v(.leaveHeadsUpMinutes, d.leaveHeadsUpMinutes)
        leaveTfL = v(.leaveTfL, d.leaveTfL)
        leavePhoneAlert = v(.leavePhoneAlert, d.leavePhoneAlert)
        leavePhoneAlertSound = v(.leavePhoneAlertSound, d.leavePhoneAlertSound)
        leaveRemindAtLeaveTime = v(.leaveRemindAtLeaveTime, d.leaveRemindAtLeaveTime)
        leaveCampus = (try? c.decodeIfPresent(String.self, forKey: .leaveCampus)) ?? nil
        leaveExcludedCalendarIds = v(.leaveExcludedCalendarIds, d.leaveExcludedCalendarIds)
        flagLeaveNow = v(.flagLeaveNow, d.flagLeaveNow)
        flagLeaveSearchShortcut = v(.flagLeaveSearchShortcut, d.flagLeaveSearchShortcut)
        flagLeaveIdleCards = v(.flagLeaveIdleCards, d.flagLeaveIdleCards)
        flagLeaveBackground = v(.flagLeaveBackground, d.flagLeaveBackground)
        flagLeaveWindowTracking = v(.flagLeaveWindowTracking, d.flagLeaveWindowTracking)
        flagLeaveLensReplacesAlert = v(.flagLeaveLensReplacesAlert, d.flagLeaveLensReplacesAlert)
        flagLeavePlatform = v(.flagLeavePlatform, d.flagLeavePlatform)
        // MARK: Wave 2 capture
        captureCalendar = v(.captureCalendar, d.captureCalendar)
        captureAskFirst = v(.captureAskFirst, d.captureAskFirst)
        captureAlert = v(.captureAlert, d.captureAlert)
        captureReader = v(.captureReader, d.captureReader)
        captureStream = v(.captureStream, d.captureStream)
        // MARK: Wave 2 fast-answers
        fastAnswers = v(.fastAnswers, d.fastAnswers)
    }

    /// The personal overrides are in effect (umbrella AND the specific switch).
    var cameraOverrideActive: Bool { personalUse && cameraPersonalOverride }
    var personalQuietActive: Bool { personalUse && personalQuiet }
    /// Patch A2: automatic memory is wanted (Personal use AND "Remember conversations" AND memory on).
    /// The session uses it only once the phone vault is the source of truth (`MemoryPath.vault`).
    var memoryAutoActive: Bool { personalUse && memoryRemembersEverything && memoryEnabled }
}

/// STABILITY_SPEC §4.6: what the founder read off the Lens ruler photos. Stored in settings;
/// `LensWidthTable.calibrated(_:)` (Lens/LensWidth.swift, owner L) turns it into widths. [HW H1]
struct LensCalibration: Codable, Equatable, Sendable {
    var headingCpl: Int
    var bodyCpl: Int
    var metaCpl: Int
    /// `RailWidthCache` key -> shown whole on the ruler page.
    var railsWhole: [String: Bool] = [:]
    var buttonMaxChars: Int
    /// ISO 8601 date of the photos (display only).
    var measuredAt: String
}

/// Build A personal build (docs/BUILD_A_PLAN.md §1, founder 1 Oct): existing settings the founder's
/// own build turns on. Applied ONCE per `version` at settings load while `personalUse` is on
/// (AppSettings.load), so a later manual change in Settings sticks. Nothing here is a hardware claim.
enum PersonalProfile {
    /// 2 = Patch A2 (founder, 1 Oct night): memory remembers everything and recalls it naturally.
    static let version = 2

    /// Every version's changes, in order (a new install gets them all).
    static func apply(to x: inout ExperienceSettings) {
        applyV1(to: &x)
        applyV2(to: &x)
    }

    /// Patch A2: automatic memory (`memory:"auto"`), relevant notes injected with each addressed turn
    /// (layer R) and as conversation items. Turn-taking "Patient" is set by AppModel+Memory (it lives
    /// in AppSettings, outside these settings). Nothing here is hardware-verified.
    static func applyV2(to x: inout ExperienceSettings) {
        x.memoryRemembersEverything = true
        x.flagMemoryVault = true
        x.flagMemoryV2 = true
        x.flagMemoryProactive = true
        x.flagMemoryContextItems = true
    }

    /// Build A (version 1).
    static func applyV1(to x: inout ExperienceSettings) {
        // Memory v2 on (needs the memory backend deploy first; HANDOFF "Founder steps (memory)").
        x.flagMemoryVault = true
        x.flagMemoryV2 = true
        x.flagMemoryPins = true
        // Camera look on (A11): the setting and the dev flag; the probe gate is lifted by
        // `cameraPersonalOverride` in LookRoute (owner C).
        x.glassesCamera = true
        x.flagGlassesCamera = true
        // Device context (A8): city-level location, also sent with quick searches (F2).
        x.location = .cityOnly
        x.quickSearchPlace = true
        // Personal quiet (A14): no 30-minute "mic is open" reminder (0 = off), no soft-speech nag.
        x.untilPauseReminderMinutes = 0
        x.suggestQuiet = false
        // Pictures on fact and definition cards (A21). CHART_SPEC C1 is still unrun [HW].
        x.flagLensImages = true
    }

    /// Applies the profile when `personalUse` is on and this version was not applied yet.
    /// Returns true when it changed the settings (the caller saves).
    @discardableResult
    static func applyIfNeeded(_ x: inout ExperienceSettings) -> Bool {
        guard x.personalUse, x.personalProfileApplied < version else { return false }
        // Only the versions this install has not had: a v1 install keeps its later manual changes.
        if x.personalProfileApplied < 1 { applyV1(to: &x) }
        if x.personalProfileApplied < 2 { applyV2(to: &x) }
        x.personalProfileApplied = version
        return true
    }
}

/// Foundation patch F2-4 (docs/FOUNDATION.md §5-§6): the one-time move of an installed phone's stored lens-lifecycle
/// settings to the F2 defaults. Stored settings decode with what the phone saved (`.m2`, resting frame off), so the new
/// code defaults alone would not reach the founder's phone. Applied ONCE (whatever `personalUse` says): the warm time
/// goes up to 5 min (a longer stored choice is kept) and the resting "Mic off · Talk" frame turns on. A later change in
/// Settings sticks. Nothing here is a hardware claim.
enum LensLifecycleMigration {
    @discardableResult
    static func applyIfNeeded(_ x: inout ExperienceSettings) -> Bool {
        guard !x.lensLifecycleMigrated else { return false }
        if x.warmTime.seconds < WarmTime.m5.seconds { x.warmTime = .m5 }
        x.flagLensIdleStart = true
        x.lensLifecycleMigrated = true
        return true
    }
}

// MARK: - Model contract (§8)

/// Strict mode selects the server's `# Addressing` variant (§8.7). Sent to voice/call only when strict.
enum AddressingMode: String, Codable, Sendable {
    case standard = "default"
    case strict
}

/// A saved memory item as the app renders it (T6: exact stored text). Backed by aster-api saved notes.
struct MemoryItem: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let fact: String
    let savedAt: Date?
}

/// An open save offer (§5.8): card clears after 10 s of silence; a spoken yes stays valid 30 s.
struct MemoryOffer: Codable, Equatable, Sendable {
    let offerId: String
    let fact: String
    let createdMonoNs: UInt64
}

/// One source from the latest search_web result; the model refers to it only by `id` (§5.7, §8.3).
struct SearchSourceRef: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let title: String
    let url: String
    /// Registrable domain shown on the lens (never cut mid-name).
    let domain: String
}

// MARK: - Wear / glasses directives (§4.2, §4.4)

/// What GlassesSession (P2) tells the conversation, already mapped through the wear policy.
enum GlassesDirective: Sendable, Equatable {
    case pauseConversation(PauseCause)
    /// `.started` after a system pause: show the PAUSED frame with [Talk]; never reopen the mic (§4.2).
    case sessionResumedShowTalk
    case endConversation(EndCause)
    case lensLost(LensNotSentReason)
    case lensRestored
    /// Glasses battery <= 15 %: keep-alive off, one phone banner (§4.4).
    case batteryLow(percent: Int)
    /// One spoken line + phone banner text, at most once per wear (§4.4 error table).
    case notice(PhoneNotice)
    /// "Hey Meta, start Aster" (flag) or band Talk (flag). Counts as `.userTalk` (§6.1).
    case talkRequested(TalkSource)
    /// Build B (BUILD_B_PLAN §3.1, owner G): the voice-invocation hand-off timed out before the mic
    /// opened, so the Talk it requested is withdrawn: the mic must not open afterwards.
    case talkWithdrawn(TalkSource)
}

/// A phone-banner / spoken notice with its channel (§5.11).
struct PhoneNotice: Codable, Equatable, Sendable {
    let id: String
    let channel: NoteChannel
    let phoneText: String
    /// Spoken once per wear when non-nil.
    let spoken: String?
}

// MARK: - Device-facts ledger (§11.6, §13)

/// Hardware tests from §13.1. Every [HW Hn] constant in code names one of these.
enum HardwareTest: String, Codable, Sendable, CaseIterable {
    case h0 = "H0", h1 = "H1", h2 = "H2", h3 = "H3", h4 = "H4", h5 = "H5", h6 = "H6", h7 = "H7"
    case h8 = "H8", h9 = "H9", h10 = "H10", h11 = "H11", h12 = "H12", h13 = "H13", h14 = "H14", h15 = "H15"
    // Vision probes (FAST_SEARCH_AND_VISION_SPEC §14). None has run.
    case v1 = "V1", v2 = "V2", v3 = "V3", v4 = "V4", v5 = "V5", v6 = "V6", v7 = "V7", v8 = "V8"
    case t1 = "T1", t2 = "T2", t3 = "T3", t4 = "T4"
}

enum FactStatus: String, Codable, Sendable { case notRun = "not_run", proven, refuted }

struct DeviceFact: Codable, Equatable, Sendable, Identifiable {
    var id: String { test.rawValue }
    let test: HardwareTest
    var status: FactStatus = .notRun
    var firmware: String?
    var datGlassesApp: String?
    var date: String?
    var note: String?
}

// MARK: - Privacy facts (§10.3)

/// "What leaves your phone" is generated from these, read from live config, never literals (PM 25).
struct PrivacyFacts: Codable, Equatable, Sendable {
    let memoryLocation: String
    let transcriptRetentionDays: Int?
    /// Must be verified before launch; "unknown" until then (never assumed).
    let openAIRetention: String
    let researchLogPolicy: String
}

// MARK: - Retry backoff (§4.4, §9.4)

/// 2 / 4 / 8 / 16 s, at most `maxPerWindow` attempts per `windowSeconds`. Pure; times in seconds.
/// Used independently by the display reconnect (P2) and the voice reconnect (P3).
struct RetryBackoff: Equatable, Sendable {
    var delays: [Double] = [2, 4, 8, 16]
    var maxPerWindow = 3
    var windowSeconds: Double = 60
    private(set) var attempts: [Double] = []

    init() {}

    /// Delay before the next attempt at time `now`, or nil when the window cap is reached.
    mutating func nextDelay(now: Double) -> Double? {
        attempts.removeAll { now - $0 >= windowSeconds }
        guard attempts.count < maxPerWindow else { return nil }
        let delay = delays[min(attempts.count, delays.count - 1)]
        attempts.append(now)
        return delay
    }

    mutating func reset() { attempts.removeAll() }
}
