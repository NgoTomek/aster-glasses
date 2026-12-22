// What the phone shows about the conversation, derived from the same evidence as the lens rail
// (LENS_EXPERIENCE.md §2.6: one word per state on lens, phone and Live Activity). Owner: U
// (BIG_ROUND_PLAN §4).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). SwiftUI only lays this out.
// - `NowPresentation`: the state word, the blocker and the banners (each with a channel, so state
//   never depends on colour alone). Home reuses its banners, stop and quiet rules.
// - `HomePresentation` (UI_SPEC §6.7, big round): the pocket status Home. One state word, one
//   fact line, the privacy fact ("Camera —" without evidence), the lens line (FIX_PLAN §4.2), the
//   status line (`TaskStatusCopy`) and ONE contextual primary that always acts on the glasses'
//   audio (glasses only: there is no phone talk).
// - Founder override D1: in "Until I pause" mode the mic stays open until the wearer pauses or
//   leaves; the phone says so and, when Aster paused the wearer's own audio, says that too.

import Foundation

/// The large button's action. Exactly one primary on the screen (§12 cognitive).
/// While voice is not ready, the big button is the fix for the real blocker (pairing, then the
/// microphone) instead of a disabled Talk (simulator critique round, 2026-10-01).
enum NowPrimaryAction: Equatable, Sendable {
    case talk
    /// Also while Connecting: Pause withdraws the Talk (the call connects with the mic closed),
    /// the same control the lens rail and the Live Activity offer.
    case pause
    /// OFFLINE: a deliberate retry (counts as Talk, T1).
    case tryAgain
    /// Blocker: this phone is not paired (or the pairing expired).
    case pair
    case pairAgain
    /// Blocker: the microphone permission was never asked.
    case allowMicrophone
    /// Blocker: the microphone permission was denied (only iOS Settings can change it).
    case openSystemSettings
    /// Blocker: something else in setup (not expected with today's rows; kept for safety).
    case finishSetup

    var title: String {
        switch self {
        case .talk: return "Talk"
        case .pause: return "Pause mic"
        case .tryAgain: return "Try again"
        case .pair: return "Pair glasses"
        case .pairAgain: return "Pair again"
        case .allowMicrophone: return "Allow microphone"
        case .openSystemSettings: return "Open iOS Settings"
        case .finishSetup: return "Finish setup"
        }
    }

    /// True for the setup fixes that replace Talk while voice is not ready.
    var isSetupFix: Bool {
        switch self {
        case .pair, .pairAgain, .allowMicrophone, .openSystemSettings, .finishSetup: return true
        case .talk, .pause, .tryAgain: return false
        }
    }
}

/// Banner actions; the screen maps each to one call.
enum NowBannerAction: String, Equatable, Sendable {
    case showLens, talk, pause, dismissReminder, openSetup, dismissNotice
    /// iOS Settings (microphone permission denied).
    case openSystemSettings
    /// The pairing panel (not paired, pairing expired or about to).
    case pair
    /// Connect the glasses (glasses speech unavailable).
    case connectGlasses
    /// The §10.2 rule 7 "Good to know" sheet (bystander and mic facts), with Got it.
    case goodToKnow
    /// The lens is stuck (DWA wedged): the How to fix sheet (FIX_PLAN §2.5).
    case howToFix
    /// The automatic lens reconnects are spent: Reconnect lens (`AppModel.reconnectLens`).
    case reconnectLens

    /// The button title where a banner or line offers this action on its own.
    var title: String {
        switch self {
        case .showLens: return "Show lens"
        case .talk: return "Talk"
        case .pause: return "Pause mic"
        case .dismissReminder, .dismissNotice: return "OK"
        case .openSetup: return "Continue setup"
        case .openSystemSettings: return "Open Settings"
        case .pair: return "Pair"
        case .connectGlasses: return "Connect glasses"
        case .goodToKnow: return "Read"
        case .howToFix: return "How to fix"
        case .reconnectLens: return "Reconnect lens"
        }
    }
}

struct NowBanner: Equatable, Sendable, Identifiable {
    let id: String
    /// `.status` (ⓘ), `.degraded` (!) or `.failed` (⚠).
    let channel: NoteChannel
    let text: String
    let action: NowBannerAction?
    let actionTitle: String?
}

struct NowInput: Equatable, Sendable {
    var voice: VoiceState = .off
    /// "glasses mic" / "phone mic" / "earbud mic" / "glasses speech".
    var micRoute = "glasses mic"
    var lens: LensAvailability = .idle
    var glassesConnected = false
    var micWindow: MicWindow = .untilPause
    /// Aster's audio session paused the wearer's music or podcast.
    var pausedOtherAudio = false
    var glassesBattery: Int?
    var resultReadyTopic: String?
    /// The §4.3 "Until I pause" reminder is due and not yet dismissed.
    var reminderDue = false
    var reminderMinutes = 30
    /// Setup is not complete (pairing / mic missing blocks voice; tests do not).
    var setupIncomplete = false
    var voiceReady = true
    /// The conversation's current phone notice (§5.11 channel, §4.4 notices), if any.
    var notice: PhoneNotice?
    /// The microphone permission was denied (Talk would fail).
    var micDenied = false
    /// The microphone permission was never granted (not asked yet, or denied). C2 needs no phone
    /// mic, so the app leaves this false there.
    var micMissing = false
    var paired = true
    /// The server ended this phone's pairing (revoked, or 30 days unused): Talk needs a new one.
    /// Pairing has no daily expiry (D5).
    var pairingExpired = false
    /// Aster is speaking while the mic is closed (T4: Stop stays reachable).
    var speakingWithMicClosed = false
    /// A save offer the lens could not show: its exact text, for Save / Not now (T6).
    var offerFact: String?
    /// The §10.2 rule 7 onboarding statement ("Good to know") was shown and read. Default true
    /// so a plain input shows no banner; the app passes the stored acknowledgement.
    var cantDoAcknowledged = true
    /// Quiet mode (docs/DISCRETION_SPEC.md §1): the wearer's choice, and whether the live session is quiet.
    var quietRequested = false
    var quietInEffect = false
    // Big round seams (BIG_ROUND_PLAN §3; filled by AppModel+Phone.nowInput)
    /// Why the lens is lost (producer R). nil = not lost / unknown.
    var lensCause: LensLossCause?
    /// Cold-start progress while connecting (producer R).
    var connectStage: VoiceConnectStage?
    /// Search / research / look status line (producer V); words from `TaskStatusCopy`.
    var taskStatus: TaskStatusLine?
    /// Build B (BUILD_B_PLAN §3.2, owner T): every visible task for the Now list (no 3-line limit).
    var tasks: [TaskItem] = []
    /// Reconnect lens is running (producer R, `AppModel.isReconnectingLens`).
    var lensReconnecting = false
    /// Why the last Reconnect lens was refused, in plain words (producer R).
    var lensReconnectRefusal: String?
    // Home (UI_SPEC §6.7; package U). Every value is evidence the app has, or nil / false.
    /// Aster's permission in Meta AI: true = registered, false = Meta AI is there but Aster is
    /// not allowed (removed), nil = unknown (no claim is made).
    var metaAIAllowed: Bool?
    /// The glasses were seen and their link is down now (not "never connected").
    var glassesLinkLost = false
    /// The exact update fix when the glasses or their Aster app need an update (nil = none).
    var compatibilityFix: String?
    /// Monotonic seconds now (ProbeClock), for how long a finished status line stays.
    var now: Double = 0
    /// Saved notes on Aster's server (nil = not listed yet) and the server's limit.
    var savedNotesCount: Int?
    var savedNotesLimit = 5
    /// Memory v2: the phone vault is the source of truth (MemoryPath `.vault`); its live note count.
    /// nil = the 5-note server path.
    var vaultNotesCount: Int?
    /// "Off the record" (MEMORY_SPEC §5.6) is offered only during a conversation on the vault path.
    var offRecordAvailable = false
    var offRecord = false
    /// Review fix: the vault's encrypted backup is on (iCloud Keychain or recovery key), so Home's
    /// Memory row does not say "On this phone" alone. Ignored on the 5-note path.
    var vaultBackedUp = false
    /// Review fix: the pending save would change this older note (phone: Cancel · Keep both · Update).
    var offerOldText: String?
    /// Conversation history retention in days (nil = history off).
    var historyDays: Int? = 7
    // Build A (BUILD_A_PLAN §5 U item 3; producer M through AppModel+Phone)
    /// The voice memo recorder's phase.
    var memoPhase: MemoPhase = .idle
    /// When that phase was first seen (ProbeClock seconds, same clock as `now`); nil = unknown.
    var memoPhaseChangedAt: Double?
    /// Settings › Personal › Voice memos.
    var voiceMemosOn = true
    // Patch M2 K5 (audit C7): the glasses' Bluetooth link dropped 3+ times in 60 s
    // (`GlassesSession.linkFlapping`; producer AppModel+Phone.nowInput). False = no claim.
    var glassesLinkUnstable = false
    // Wave 2 cloud bridge (P9; design §1.8): the machine jobs on this phone and the machine's state, for Home's
    // `Jobs ›` row (HomeView fills it from HandsCoordinator.phoneState). The default shows no row.
    var hands = HandsPhoneState()
}

struct NowPresentation: Equatable, Sendable {
    /// The large state word ("Listening", "Mic off", "Off").
    let word: String
    /// The shared state word, nil for OFF / ENDED (the lens shows nothing then).
    let stateWord: StateWord?
    let micOpen: Bool
    /// "glasses mic · lens on".
    let detail: String
    let primary: NowPrimaryAction
    /// False while connecting, or when voice is not set up yet (pairing / microphone).
    let primaryEnabled: Bool
    /// A Stop button while Aster speaks or thinks (every lens gesture also works from the phone, §12).
    let showStop: Bool
    /// Cancel while the glasses camera is taking the asked-for photo (vision spec §9.5).
    var showCancelLook = false
    /// End session is offered whenever a conversation exists.
    let showEnd: Bool
    /// D1(d): "Your audio is paused…" line in Until-I-pause mode.
    let audioNote: String?
    let banners: [NowBanner]
    /// Spoken-language hint under the button.
    let hint: String?
    /// Why the primary is disabled (VoiceOver hint), nil when enabled.
    let disabledReason: String?
    /// A save offer to decide on the phone (exact text), nil when none.
    let offerFact: String?
    /// "Quiet: answers on the lens" / why quiet is paused; nil when answers are spoken.
    var quietNote: String? = nil
    var quietOn = false

    /// Glasses battery at or below this shows a banner (§4.4) [INF].
    static let lowBatteryPercent = 15

    /// Patch M2 K8 (audit C6, E3): a cold start that is taking long is still a first connect. The
    /// deriver reports it as RECONNECTING "try 1 of 3" after 5 s; the phone says Connecting (with
    /// the connect stage's words) while `connectStage` shows a cold start is running.
    static func shownVoice(_ i: NowInput) -> VoiceState {
        if case .reconnecting = i.voice, i.connectStage != nil { return .connecting }
        return i.voice
    }

    static func make(_ input: NowInput) -> NowPresentation {
        var i = input
        i.voice = shownVoice(input)
        let live: Bool
        switch i.voice {
        case .off, .ended: live = false
        default: live = true
        }
        let word: String
        switch i.voice {
        case .off: word = "Off"
        case .ended: word = "Ended"
        default: word = i.voice.stateWord?.text ?? "Off"
        }

        // The real blocker replaces Talk (never while the mic is open: Pause always wins).
        let block = i.voice.micOpen ? nil : blocker(i)
        let primary: NowPrimaryAction
        if let block {
            primary = block.action
        } else {
            switch i.voice {
            case .offline: primary = .tryAgain
            default: primary = i.voice.micOpen ? .pause : .talk
            }
        }

        // T4: Stop whenever Aster talks (also with the mic closed) or a reply is pending.
        let showStop: Bool
        switch i.voice {
        case .speaking, .thinking: showStop = true
        default: showStop = i.speakingWithMicClosed
        }

        var detailParts: [String]
        if let block {
            // One message: the blocker. Glasses are never named as the blocker (voice works
            // without them), so their state waits until voice is ready.
            detailParts = [block.reason]
        } else {
            detailParts = [live ? i.micRoute : "Ready to talk"]
            if !i.glassesConnected {
                detailParts.append("glasses not connected")
            } else if let lensWord = lensWord(i.lens, cause: i.lensCause) {
                detailParts.append(lensWord)
            }
        }

        var audioNote: String?
        if i.micWindow == .untilPause && i.voice.micOpen {
            audioNote = i.pausedOtherAudio
                ? "Your audio is paused while the mic is open. It resumes when you pause."
                : "The mic stays open until you pause."
        }

        let hint: String?
        if block != nil {
            hint = nil
        } else if !i.voiceReady {
            hint = "Finish setup to talk to Aster."
        } else {
            switch i.voice {
            case .off, .ended: hint = "Talk opens the mic. Nothing is heard before that."
            case .paused, .standby: hint = "Mic closed. Your place is kept."
            default: hint = nil
            }
        }

        let enabled = primary == .pause || primary.isSetupFix || i.voiceReady
        let disabledReason: String?
        if enabled {
            disabledReason = nil
        } else if !i.paired {
            disabledReason = "Pair on your glasses first."
        } else if i.micDenied {
            disabledReason = "Allow the microphone for Aster in iOS Settings."
        } else {
            disabledReason = "Finish setup to talk to Aster."
        }
        let looking: Bool = { if case .looking = i.voice { return true }; return false }()
        var p = NowPresentation(word: word, stateWord: i.voice.stateWord, micOpen: i.voice.micOpen,
                               detail: detailParts.joined(separator: " · "), primary: primary,
                               primaryEnabled: enabled, showStop: showStop, showCancelLook: looking, showEnd: live,
                               audioNote: audioNote,
                               banners: banners(i, blocker: block?.action), hint: hint, disabledReason: disabledReason,
                               offerFact: i.offerFact)
        p.quietOn = i.quietRequested
        p.quietNote = quietNote(i, live: live)
        return p
    }

    /// The quiet state in plain words (docs/DISCRETION_SPEC.md §1, §6).
    static func quietNote(_ i: NowInput, live: Bool) -> String? {
        guard i.quietRequested else { return nil }
        if !live || i.quietInEffect { return "Quiet: answers on the lens" }
        return "Quiet paused: the lens is off, so Aster speaks"
    }

    /// What stops Talk, in plain words, with its one fix. nil when voice is ready.
    struct Blocker: Equatable, Sendable {
        let action: NowPrimaryAction
        let reason: String
    }

    static func blocker(_ i: NowInput) -> Blocker? {
        guard !i.voiceReady else { return nil }
        if !i.paired {
            return i.pairingExpired
                ? Blocker(action: .pairAgain, reason: "This phone's pairing ended. Pair again on your glasses.")
                : Blocker(action: .pair, reason: "Pair on your glasses to start.")
        }
        if i.micDenied {
            return Blocker(action: .openSystemSettings, reason: "The microphone is off for Aster in iOS Settings.")
        }
        if i.micMissing {
            return Blocker(action: .allowMicrophone, reason: "Aster needs the microphone to hear you.")
        }
        return Blocker(action: .finishSetup, reason: "Finish setup to start talking.")
    }

    static func lensWord(_ a: LensAvailability, cause: LensLossCause? = nil) -> String? {
        switch a {
        case .idle: return nil
        case .starting: return "lens starting"
        case .available: return "lens on"
        case .dismissed: return "lens dismissed"
        case .hidden: return "lens hidden"
        case .lost(let reason): return LensCauseCopy.word(cause, reason: reason)
        case .cardsOff: return "cards off"
        }
    }

    // MARK: Banners (non-default states only)

    /// Notice ids from the conversation that replace the banner this file would derive itself.
    /// s1025 quality (A1): the silent-mic notice ("Aster can't hear the glasses mic…") replaces "Mic lost".
    static let noticeReplaces: [String: String] = ["offline": "voice", "mic_lost": "voice", "route_lost": "voice",
                                                   "mic_silent": "voice", "result_ready": "result", "battery_low": "battery"]

    /// `blocker`: the big button's setup fix, when voice is blocked. It already offers that fix,
    /// so the pairing / setup banners and a notice whose one-tap fix is the same (Pair, or the
    /// microphone through iOS Settings) are left out instead of repeating it under the button.
    static func banners(_ i: NowInput, blocker: NowPrimaryAction? = nil) -> [NowBanner] {
        var out = derivedBanners(i)
        if blocker != nil {
            out.removeAll { $0.id == "setup" || $0.id == "pairing" }
        } else if !i.cantDoAcknowledged {
            // Voice works but the rule 7 statement was never shown (C2, or the microphone was
            // allowed outside Aster's setup): one quiet banner until it is read.
            out.insert(NowBanner(id: "good_to_know", channel: .status,
                                 text: "Before you use Aster around people, read what it can't do.",
                                 action: .goodToKnow, actionTitle: "Read"), at: 0)
        }
        guard let n = i.notice else { return out }
        let fix = noticeAction(n.id)
        if let blocker, let fix, blockerRepeats(blocker, fix.action) { return out }
        if let replaced = noticeReplaces[n.id] { out.removeAll { $0.id == replaced } }
        out.removeAll { $0.text == n.phoneText }
        let channel: NoteChannel = n.channel == .info || n.channel == .chip || n.channel == .caption ? .status : n.channel
        if fix?.action == .pair { out.removeAll { $0.id == "pairing" } }
        let banner = NowBanner(id: "notice:" + n.id, channel: channel, text: n.phoneText,
                               action: fix?.action ?? .dismissNotice, actionTitle: fix?.title ?? "OK")
        let insertAt = out.first?.id == "setup" ? 1 : 0
        out.insert(banner, at: insertAt)
        return out
    }

    /// True when a notice's one-tap fix is what the blocker's big button already does.
    static func blockerRepeats(_ blocker: NowPrimaryAction, _ fix: NowBannerAction) -> Bool {
        switch (blocker, fix) {
        case (.pair, .pair), (.pairAgain, .pair): return true
        // A mic start failure while the permission is missing or denied: the button is the fix.
        case (.openSystemSettings, .openSystemSettings), (.allowMicrophone, .openSystemSettings): return true
        default: return false
        }
    }

    /// The one-tap fix for a notice, when there is one (a start failure names its cause in the
    /// id: `start_failed:<code>`).
    static func noticeAction(_ id: String) -> (action: NowBannerAction, title: String)? {
        let code = id.hasPrefix("start_failed:") ? String(id.dropFirst("start_failed:".count)) : id
        switch code {
        case "mic_permission": return (.openSystemSettings, "Open Settings")
        case "not_paired", "assistant_pair_required", "device_required": return (.pair, "Pair")
        case "no_glasses_speech", "no_glasses_mic": return (.connectGlasses, "Connect glasses")
        default: return nil
        }
    }

    private static func derivedBanners(_ i: NowInput) -> [NowBanner] {
        var out: [NowBanner] = []
        if i.pairingExpired {
            out.append(NowBanner(id: "pairing", channel: .degraded, text: "This phone's pairing ended. Pair again on your glasses.",
                                 action: .pair, actionTitle: "Pair again"))
        } else if i.setupIncomplete && !i.voiceReady {
            out.append(NowBanner(id: "setup", channel: .status, text: "Setup isn't finished.",
                                 action: .openSetup, actionTitle: "Continue setup"))
        }
        if let b = voiceBanner(i.voice) { out.append(b) }
        if i.glassesLinkUnstable {
            out.append(NowBanner(id: "glasses_link", channel: .degraded, text: LensCauseCopy.linkUnstable,
                                 action: nil, actionTitle: nil))
        }
        if i.reminderDue && i.voice.micOpen {
            out.append(NowBanner(id: "reminder", channel: .status,
                                 text: "Aster's mic has been open \(i.reminderMinutes) min. Pause?",
                                 action: .pause, actionTitle: "Pause mic"))
        }
        if let topic = i.resultReadyTopic, !topic.isEmpty {
            out.append(NowBanner(id: "result", channel: .status, text: "Result ready · \(topic)",
                                 action: i.voice.micOpen ? nil : .talk, actionTitle: i.voice.micOpen ? nil : "Talk"))
        }
        if let b = lensBanner(i.lens, cause: i.lensCause, micOpen: i.voice.micOpen) { out.append(b) }
        if let pct = i.glassesBattery, pct <= lowBatteryPercent {
            out.append(NowBanner(id: "battery", channel: .degraded, text: "Glasses battery low (\(pct)%). Voice is unchanged.",
                                 action: nil, actionTitle: nil))
        }
        return out
    }

    private static func voiceBanner(_ v: VoiceState) -> NowBanner? {
        func b(_ id: String, _ ch: NoteChannel, _ text: String, _ action: NowBannerAction? = nil, _ title: String? = nil) -> NowBanner {
            NowBanner(id: id, channel: ch, text: text, action: action, actionTitle: title)
        }
        switch v {
        case .reconnecting(let attempt, let total):
            return b("voice", .status, "Reconnecting · try \(attempt) of \(total) · nothing sent")
        case .offline:
            return b("voice", .failed, "Can't reach Aster. Check phone signal.")
        case .paused(let cause):
            switch cause {
            case .micLost: return b("voice", .degraded, "Mic lost. Talk to retry the mic.")
            case .routeLost: return b("voice", .degraded, "The audio route changed. Talk to continue.")
            case .systemSession: return b("voice", .status, "Paused from glasses.")
            case .call: return b("voice", .status, "Paused for a call. Talk when you're ready.")
            case .siri, .audioInterruption: return b("voice", .status, "Paused by another app's audio. Talk when you're ready.")
            case .doff: return b("voice", .status, "Paused: glasses off.")
            case .userPinch, .userVoice, .phone, .liveActivity, .intent: return nil
            }
        case .ended(let cause):
            switch cause {
            case .glassesStopped: return b("voice", .status, "Ended from glasses.")
            case .folded: return b("voice", .status, "Ended: glasses folded.")
            case .doffLong: return b("voice", .status, "Ended: glasses off for 2 minutes.")
            case .sessionLimit: return b("voice", .status, "Session limit reached. Talk to start a new one.")
            case .thermal: return b("voice", .failed, "The glasses are too warm. Stopped for now.")
            case .battery: return b("voice", .failed, "Your glasses battery is nearly flat.")
            case .deviceError: return b("voice", .failed, "The glasses stopped the session. Talk to start again.")
            case .offlineGaveUp: return b("voice", .failed, "Stopped: no connection.")
            case .userPhone, .userVoice, .warmTimeout: return nil
            }
        default:
            return nil
        }
    }

    static func lensBanner(_ a: LensAvailability, cause: LensLossCause? = nil, micOpen: Bool = true) -> NowBanner? {
        switch a {
        case .lost(let reason):
            let line = LensCauseCopy.line(cause, reason: reason, micOpen: micOpen)
            return NowBanner(id: "lens", channel: line.channel, text: line.text, action: line.action,
                             actionTitle: line.action?.title)
        case .hidden:
            return NowBanner(id: "lens", channel: .status, text: "Lens hidden.", action: .showLens, actionTitle: "Show lens")
        default:
            return nil
        }
    }
}

// MARK: - Lens loss wording (FIX_PLAN §4.2)

/// What the phone says about a lost lens, per cause: what happened and what happens next. No
/// codes and no internal names. `doffed` is added beside the FIX_PLAN table (§10 item 1).
enum LensCauseCopy {
    /// Patch M2 K5: the Bluetooth link keeps dropping (phone banner; never spoken).
    static let linkUnstable = "Glasses Bluetooth unstable: fold and unfold them."

    struct Line: Equatable, Sendable {
        let text: String
        let channel: NoteChannel
        let action: NowBannerAction?
    }

    /// The lower-case words on the detail line ("glasses mic · lens reconnecting").
    static func word(_ cause: LensLossCause?, reason: LensNotSentReason? = nil) -> String {
        switch cause {
        case .glassesEnded: return "lens reconnecting"
        // Patch M2 K4 (audit C5): pausing almost never released the glasses audio (1 of 8 boots), so
        // the copy no longer promises "after you pause": the app brings the lens back by itself.
        case .waitingForPause: return "lens coming back"
        case .disconnected: return "glasses disconnected"
        case .glassesAppNotResponding: return "lens not responding"
        case .glassesAppStuck: return "lens stuck"
        case .reconnectPaused: return "lens paused"
        case .displayDidNotStart: return "lens didn't start"
        case .doffed: return "glasses off"
        case .thermal: return "lens off: glasses warm"
        case .callScreen: return "lens covered by a call"
        case nil:
            switch reason {
            case .callScreen: return "lens covered by a call"
            case .thermal: return "lens off: glasses warm"
            default: return "lens off"
            }
        }
    }

    /// The banner or Home line, with its one action where the wearer can help. s1025 quality (G1): `micOpen` false (the
    /// conversation paused, as after 25 Oct's route loss) says how to continue instead of "Voice continues".
    static func line(_ cause: LensLossCause?, reason: LensNotSentReason? = nil, micOpen: Bool = true) -> Line {
        let voice = micOpen ? "Voice continues." : "Talk to continue."
        switch cause {
        case .glassesEnded:
            return Line(text: "Lens reconnecting. " + voice, channel: .degraded, action: nil)
        case .waitingForPause:
            return Line(text: "Lens coming back\u{2026} " + voice, channel: .status, action: nil)
        case .disconnected:
            return Line(text: "Glasses disconnected. Aster reconnects when they're back.", channel: .degraded, action: nil)
        case .glassesAppNotResponding:
            return Line(text: "Glasses display not responding. Voice continues. Retrying shortly.", channel: .degraded, action: nil)
        case .glassesAppStuck:
            return Line(text: "Glasses display is stuck. Voice continues.", channel: .failed, action: .howToFix)
        case .reconnectPaused:
            // Patch M2 K4: only when the automatic retries are spent. Reconnect lens works with the
            // glasses audio up (M2 K1); ending the conversation releases that audio.
            return Line(text: "Lens paused after several drops. Tap Reconnect lens, or end the conversation to bring it back.",
                        channel: .degraded, action: .reconnectLens)
        case .displayDidNotStart:
            return Line(text: "Lens didn't start. It tries again when you next talk.", channel: .degraded, action: nil)
        case .doffed:
            return Line(text: "Lens comes back when you put your glasses on.", channel: .status, action: nil)
        case .thermal:
            return Line(text: "Lens off: the glasses are warm. Voice continues.", channel: .degraded, action: nil)
        case .callScreen:
            return Line(text: "Lens covered by the call screen. Voice continues.", channel: .degraded, action: nil)
        case nil:
            switch reason {
            case .callScreen: return line(.callScreen)
            case .thermal: return line(.thermal)
            default: return Line(text: "Lens off. Voice continues.", channel: .degraded, action: nil)
            }
        }
    }
}

/// The How to fix sheet for a stuck glasses display (FIX_PLAN §2.5): plain steps, no codes.
/// Its buttons are Open Meta AI (the SDK's own deep link) and Reconnect lens.
enum LensFixCopy {
    static let title = "Fix the glasses display"
    static let intro = "Voice keeps working while the display is stuck. Not tested on glasses yet."
    static let steps: [String] = [
        "Turn the glasses off with the power switch, not just the case. Wait 10 seconds, then turn them on.",
        "Leave Aster open. The lens should come back by itself shortly after the glasses finish starting up.",
        "Still nothing? In Meta AI, open your glasses, then App connections, and check Aster is allowed. Install any update Meta AI offers.",
        "Then tap Reconnect lens.",
    ]
}

// MARK: - Home (UI_SPEC §6.7)

/// The one contextual primary on Home. It always acts on a conversation whose audio is the
/// glasses' (there is never a phone talk). `.none`: nothing is needed, a quiet line instead.
enum HomePrimary: String, Equatable, Sendable, CaseIterable {
    case pauseMic, resumeMic, startOnGlasses, tryAgain, pairGlasses, allowAgain, openSettings, finishSetup
    case updateMetaAI, reconnectLens, howToFix, none

    var title: String? {
        switch self {
        case .pauseMic: return "Pause mic"
        case .resumeMic: return "Turn mic back on"
        case .startOnGlasses: return "Start on glasses"
        case .tryAgain: return "Try again"
        case .pairGlasses: return "Pair glasses"
        case .allowAgain: return "Allow again"
        case .openSettings: return "Open Settings"
        case .finishSetup: return "Finish setup"
        case .updateMetaAI: return "Update in Meta AI"
        case .reconnectLens: return "Reconnect lens"
        case .howToFix: return "How to fix"
        case .none: return nil
        }
    }

    /// VoiceOver hint: what the button does, in the glasses' terms.
    var hint: String {
        switch self {
        case .pauseMic: return "Closes the glasses mic. Your place is kept."
        case .resumeMic: return "Opens the glasses mic again."
        case .startOnGlasses: return "Starts a conversation on your glasses. Nothing is heard before this."
        case .tryAgain: return "Tries to reach Aster again."
        case .pairGlasses: return "Shows a code on your lens."
        case .allowAgain: return "Opens setup at Allow Aster in Meta AI."
        case .openSettings: return "Opens iOS Settings, where the microphone for Aster can be turned on."
        case .finishSetup: return "Opens setup."
        case .updateMetaAI: return "Opens Meta AI's update page."
        case .reconnectLens: return "Asks the glasses for the lens again."
        case .howToFix: return "Shows the steps to fix the glasses display."
        case .none: return ""
        }
    }
}

/// How the state word and the fact line are coloured. Never colour alone: `glyph` goes in front
/// of the fact line in the same colour.
enum HomeTone: String, Equatable, Sendable {
    case normal, degraded, failed

    var glyph: String? {
        switch self {
        case .normal: return nil
        case .degraded: return "\u{25B3}"   // △
        case .failed: return "\u{2715}"     // ✕
        }
    }
}

/// One line under the facts with at most one text action (lens cause, notices).
struct HomeLine: Equatable, Sendable, Identifiable {
    let id: String
    let text: String
    let channel: NoteChannel
    let action: NowBannerAction?
    var actionTitle: String? { action?.title }
}

struct HomePresentation: Equatable, Sendable {
    /// The state word (§4.3 list, plus "Not paired" and "Off").
    let stateWord: String
    /// `StateWord.rawValue` for the glyph, nil for Off / Not paired.
    let stateGlyph: String?
    let tone: HomeTone
    /// One fact line under the state word (without the tone glyph).
    let factLine: String
    /// The status line for search / research / look (`TaskStatusCopy`, same words as the lens). Build B:
    /// nil while the task board has rows (the Now list below says it per task).
    let statusLine: String?
    /// Build B (BUILD_B_PLAN §2.1 T7): the Now list, one row per visible task (no 3-line limit), each with
    /// its Cancel / Open / Try again. Words from `TaskCopy`, so the lens and the phone never disagree.
    var taskRows: [TaskCopy.PhoneRow] = []
    /// "Camera on" only with evidence; otherwise "Camera —" (no glyph: ○ would be a claim).
    let privacyFact: String
    let privacyAccessibility: String
    let privacyKnown: Bool
    /// The lens loss line (cause, What happens next, one action), while it matters.
    let lensLine: HomeLine?
    /// Other non-default notes (conversation notices, reminder, pause / end causes).
    let notes: [HomeLine]
    let primary: HomePrimary
    /// One meta line under the primary, or the quiet line when there is no primary.
    let underPrimary: String?
    let micOpen: Bool
    /// T4: Stop while Aster talks (a text button).
    let showStop: Bool
    /// Cancel while the glasses camera takes the asked-for photo.
    let showCancelLook: Bool
    /// A save offer the lens could not show (exact words, T6).
    let offerFact: String?
    /// "Quiet: answers on the lens" (DISCRETION_SPEC §1), nil when answers are spoken.
    let quietNote: String?
    /// Row lines: "On this phone · 7 days", "2 of 5 · On Aster's server" (or, on the phone vault,
    /// "Memory" · "143 things · On this phone").
    let conversationsRowDetail: String
    let notesRowTitle: String
    let notesRowDetail: String
    /// The phone "Off the record" switch (§5.6): nil = not offered (no conversation, or the 5-note path).
    let offRecord: Bool?
    /// Review fix: the pending save would change an older note (its text), nil = a plain save.
    var offerOldText: String? = nil
    /// Build A: the voice memo line ("Recording · 0:42" with Stop, then "Memo saved"), nil = none.
    var memoLine: HomeMemoLine? = nil
    /// Wave 2 cloud bridge (P9; design §1.8, §5.8): `Jobs ›` with its lives-in line ("2 running · 1 needs you", "All
    /// done", "Machine offline"), once a machine was ever paired or a job is on this phone (HandsPresentation.homeRow).
    /// nil = no row: Home is unchanged.
    var jobsRow: HandsHomeRow? = nil

    /// Conversation exists (any state other than OFF / ENDED).
    static func isLive(_ v: VoiceState) -> Bool {
        switch v {
        case .off, .ended: return false
        default: return true
        }
    }

    static func make(_ input: NowInput) -> HomePresentation {
        var i = input
        i.voice = NowPresentation.shownVoice(input)
        let now = NowPresentation.make(i)
        let live = isLive(i.voice)
        var word: String
        var glyph = i.voice.stateWord?.rawValue
        var tone = HomeTone.normal
        var fact: String
        var primary: HomePrimary
        var under: String?

        let glassesFact = i.glassesConnected ? "Glasses connected" : "Glasses not connected"
        switch i.voice {
        case .connecting:
            word = StateWord.connecting.text
            fact = connectFact(i.connectStage)
            primary = .pauseMic
        case .listening, .hearing, .thinking, .working, .looking, .speaking:
            word = i.voice.stateWord?.text ?? "Listening"
            fact = i.glassesConnected ? "Glasses connected \u{00B7} mic open" : "Mic open"
            primary = .pauseMic
        case .reconnecting:
            word = StateWord.reconnecting.text
            tone = .degraded
            fact = "Connection to Aster dropped. Reconnecting\u{2026}"
            primary = .pauseMic
        case .paused, .standby:
            word = StateWord.micOff.text
            fact = i.glassesConnected ? "Glasses connected \u{00B7} mic paused" : "Mic paused"
            primary = .resumeMic
            under = "The conversation continues on your glasses."
        case .offline:
            // The conversation does not come back by itself from OFFLINE: Try again is a
            // deliberate Talk (T1) on the glasses' audio.
            word = StateWord.offline.text
            tone = .degraded
            fact = "Can't reach Aster. Check this phone's signal."
            primary = .tryAgain
        case .off, .ended:
            glyph = nil
            word = "Off"
            if !i.paired {
                word = "Not paired"
                fact = i.pairingExpired ? "This phone's pairing ended. Pair again on your glasses."
                                        : "Pair on your glasses to start."
                primary = .pairGlasses
            } else if i.metaAIAllowed == false {
                tone = .failed
                fact = "Aster isn't allowed in Meta AI anymore."
                primary = .allowAgain
            } else if i.micDenied {
                tone = .failed
                fact = "Microphone access is off for Aster in iOS Settings."
                primary = .openSettings
            } else if i.micMissing {
                fact = "Finish setup so Aster can hear you through your glasses."
                primary = .finishSetup
            } else if let fix = i.compatibilityFix {
                tone = .failed
                fact = fix
                primary = CompatibilityFixCopy.fixedInMetaAI(fix) ? .updateMetaAI : .none
            } else if i.glassesLinkLost && !i.glassesConnected {
                word = StateWord.reconnecting.text
                glyph = StateWord.reconnecting.rawValue
                tone = .degraded
                fact = "Can't reach your glasses. Check they're on."
                primary = .none
                under = "Aster reconnects when they're back. Nothing to do here."
            } else {
                fact = glassesFact + " \u{00B7} no conversation"
                primary = .startOnGlasses
                under = "The conversation runs on your glasses. You can also start it there."
            }
        }

        // The lens line: while a conversation runs, or whenever the wearer can fix it.
        var lensLine: HomeLine?
        if let banner = NowPresentation.lensBanner(i.lens, cause: i.lensCause, micOpen: i.voice.micOpen),
           live || banner.action != nil {
            lensLine = HomeLine(id: "lens", text: banner.text, channel: banner.channel, action: banner.action)
        } else if !live, let cause = i.lensCause, cause == .glassesAppStuck || cause == .reconnectPaused {
            let l = LensCauseCopy.line(cause)
            lensLine = HomeLine(id: "lens", text: l.text, channel: l.channel, action: l.action)
        }
        // Reconnect lens feedback sits under the lens line it answers (R request to U).
        var reconnectNote: HomeLine?
        if let action = lensLine?.action, action == .reconnectLens || action == .howToFix {
            if i.lensReconnecting {
                reconnectNote = HomeLine(id: "lens_reconnect", text: "Reconnecting lens\u{2026}", channel: .status, action: nil)
            } else if let why = i.lensReconnectRefusal, !why.isEmpty {
                reconnectNote = HomeLine(id: "lens_reconnect", text: why, channel: .status, action: nil)
            }
        }

        var status: String?
        let taskRows = TaskCopy.phoneRows(i.tasks, now: i.now)
        if taskRows.isEmpty, let line = i.taskStatus, TaskStatusCopy.isVisible(line, now: i.now) {
            status = TaskStatusCopy.phoneText(line)
        }

        let camera: (String, String, Bool)
        if case .looking = i.voice {
            camera = ("\u{25CF} Camera on", "Camera on: taking the photo you asked for", true)
        } else {
            camera = ("Camera \u{2014}", "Camera state unknown", false)
        }

        // Banners Home keeps: everything except what the state, the fact line, the lens line or
        // the primary already says, and nothing about answers or battery (UI_SPEC §6.7).
        let dropped: Set<String> = ["setup", "pairing", "pairing_soon", "battery", "result", "lens"]
        var notes: [HomeLine] = reconnectNote.map { [$0] } ?? []
        for b in now.banners where !dropped.contains(b.id) {
            if b.id == "voice" {
                switch i.voice {
                case .offline, .reconnecting: continue
                default: break
                }
            }
            if case .pair? = b.action, !i.paired { continue }
            // One action, one place (UI_SPEC §1): the open-mic reminder keeps its words, but its
            // Pause mic button goes when the primary is already Pause mic (review fix).
            let action: NowBannerAction? = (b.id == "reminder" && primary == .pauseMic) ? nil : b.action
            notes.append(HomeLine(id: b.id, text: b.text, channel: b.channel, action: action))
        }

        // s1023 (critique C14c): through the one retention helper (Keep all included).
        let historyDetail = HistoryRetention.keptText(days: i.historyDays, .home)
        let notesDetail: String
        var notesTitle = "Saved notes"
        if let n = i.vaultNotesCount {
            notesTitle = "Memory"
            notesDetail = (n == 0 ? "Nothing saved" : n == 1 ? "1 thing" : "\(MemoryPhoneCopy.grouped(n)) things")
                + " \u{00B7} " + MemoryPhoneCopy.homeLocation(backedUp: i.vaultBackedUp)
        } else if let n = i.savedNotesCount, i.paired {
            notesDetail = "\(n) of \(i.savedNotesLimit) \u{00B7} On Aster's server"
        } else {
            notesDetail = "On Aster's server"
        }

        let looking: Bool = { if case .looking = i.voice { return true }; return false }()
        var home = HomePresentation(stateWord: word, stateGlyph: glyph, tone: tone, factLine: fact, statusLine: status,
                                privacyFact: camera.0, privacyAccessibility: camera.1, privacyKnown: camera.2,
                                lensLine: lensLine, notes: notes, primary: primary,
                                underPrimary: primary == .pauseMic ? now.audioNote : under,
                                micOpen: i.voice.micOpen, showStop: now.showStop, showCancelLook: looking,
                                offerFact: now.offerFact, quietNote: now.quietNote,
                                conversationsRowDetail: historyDetail, notesRowTitle: notesTitle, notesRowDetail: notesDetail,
                                offRecord: live && i.offRecordAvailable ? i.offRecord : nil,
                                offerOldText: now.offerFact == nil ? nil : i.offerOldText,
                                memoLine: MemoPhoneCopy.homeLine(phase: i.memoPhase, changedAt: i.memoPhaseChangedAt,
                                                                 now: i.now, memosOn: i.voiceMemosOn))
        // The memo has its own Recording line on Home: the Now list carries the other tasks.
        home.taskRows = taskRows.filter { row in !(i.tasks.first { $0.id == row.id }?.kind == .memo) }
        home.jobsRow = HandsPresentation.homeRow(i.hands)
        return home
    }

    /// The fact line while a cold start connects (FIX_PLAN §5.3; producer R).
    static func connectFact(_ stage: VoiceConnectStage?) -> String {
        switch stage {
        case nil, .connecting?: return "Starting on your glasses\u{2026}"
        case .stillConnecting?: return VoiceConnectStage.stillConnecting.phoneText
        case .retrying?: return VoiceConnectStage.retrying.phoneText
        }
    }

    /// Everything a screen reader says for the state block, in reading order.
    var stateAccessibilityLabel: String {
        var parts = [stateWord]
        let prefix: String
        switch tone {
        case .normal: prefix = ""
        case .degraded: prefix = "Warning: "
        case .failed: prefix = "Problem: "
        }
        parts.append(prefix + factLine)
        if let statusLine { parts.append(statusLine) }
        for row in taskRows { parts.append("Task \(row.number), \(row.title): \(row.state)") }
        parts.append(privacyAccessibility)
        return parts.joined(separator: ". ")
    }
}
