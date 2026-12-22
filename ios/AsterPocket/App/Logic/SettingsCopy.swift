// Settings explanations and section visibility (LENS_EXPERIENCE.md §11.5; UI_SPEC §6.10, §6.11).
// Owner: U (BIG_ROUND_PLAN §4).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
// - Every listening setting gets one plain line, so "Mic stays open" and "Keep voice ready"
//   can't be mistaken for each other.
// - Diagnostics (with Developer settings and the Probe) is for the founder and support (§11.6).
//   It stays compiled in every build, so hardware tests can run from a release build, but it
//   is shown only after the owner deliberately turns on Developer mode: a 2 s long-press on
//   the Version line, then a confirm (UI_SPEC §6.11). There is no visible switch.
// - Big round: sections follow UI_SPEC §6.10 (Glasses & pairing, Listening, Sound, Privacy,
//   Help) plus the existing Discretion and Lens settings, each behind one row so Settings stays
//   within 2 screens at the default text size. Preferred mic offers Glasses and Earbuds only
//   (D3: no phone mic; a stored "phone" decodes and maps to the glasses).

import Foundation

enum SettingsSection: String, CaseIterable, Sendable {
    case pairing, listening, discretion, lens, sound, privacy, setup, developerMode, diagnostics

    /// Sentence-case section headers (no uppercase labels).
    var title: String {
        switch self {
        case .pairing: return "Glasses & pairing"
        case .listening: return "Listening"
        case .discretion: return "Discretion"
        case .lens: return "Lens"
        case .sound: return "Sound"
        case .privacy: return "Privacy"
        case .setup: return "Help"
        case .developerMode: return "Version"
        case .diagnostics: return "Developer"
        }
    }
}

enum SettingsCopy {
    /// UserDefaults key of the Developer mode switch (off by default).
    static let developerModeKey = "aster.developerMode"

    /// Sections in order. Diagnostics appears only with Developer mode on.
    static func sections(developerMode: Bool) -> [SettingsSection] {
        SettingsSection.allCases.filter { $0 != .diagnostics || developerMode }
    }

    static let micStaysOpen = "How long Aster keeps listening after you press Talk. \u{201C}Until I pause\u{201D} keeps the mic open until you pause or end."
    static let answerOnlyWhenNamed = "Aster answers only when you say \u{201C}Aster\u{201D}. Useful around other people."
    static let keepVoiceReady = "After you pause, keeps the connection warm so Aster answers faster. The mic stays closed."
    static let preferredMic = "The mic Aster uses when a conversation starts."
    static let preferredMicLive = "Preferred mic applies to your next conversation."

    /// Preferred mic choices (D3: no phone mic). A stored `.phone` is shown as Glasses.
    static let micOptions: [PreferredMic] = [.glasses, .earbuds]
    static func shownMic(_ mic: PreferredMic) -> PreferredMic { mic == .phone ? .glasses : mic }

    // Glasses & pairing (UI_SPEC §6.10)
    static let openMetaAIDetail = "Your glasses' settings and Aster's permission live there."
    static let forgetPairingTitle = "Forget pairing?"
    static let forgetPairingMessage = "This phone stops using Aster until you pair again on your glasses. Saved notes stay on Aster's server."
    /// "…a41f": the last 4 characters of the glasses' id, or "—" without evidence (never a name
    /// Aster made up).
    static func glassesShortId(_ identifier: String?) -> String {
        guard let id = identifier?.trimmingCharacters(in: .whitespaces), !id.isEmpty else { return "\u{2014}" }
        let clean = id.filter { $0.isLetter || $0.isNumber }
        guard clean.count >= 4 else { return "\u{2014}" }
        return "\u{2026}" + String(clean.suffix(4)).lowercased()
    }

    // Developer mode (UI_SPEC §6.11)
    static let developerLongPressSeconds: Double = 2
    static let developerConfirmTitle = "Turn on Developer mode?"
    static let developerConfirmMessage = "It shows diagnostics and test tools. Nothing changes how Aster talks to you."
    static let developerTurnOn = "Turn on"
    static let developerTurnOff = "Turn off Developer mode"
    /// Developer rows, in order.
    static let developerRows = ["Diagnostics", "Developer settings", "Probe", "Last on lens", "Device facts"]

    /// "Version 0.1.0 (1)".
    static func version(_ short: String, build: String) -> String { "Version \(short) (\(build))" }

    // Help
    static let helpRunSetupAgain = "Run setup again"
    static let helpTryItOut = "Try it out"
    static let helpCantDo = "What Aster can't do"
    static let helpShareLog = "Share a log for support"
    static let helpShareLogDetail = "Events and timings only: no audio, transcripts or notes. Nothing is sent unless you share it."

    static func lensPosition(_ p: LensPosition) -> String {
        switch p {
        case .low: return "Low keeps cards at the bottom of the lens. Choose Middle if they sit too low for you."
        case .middle: return "Middle lifts cards higher in your view. Choose Low to put them back at the bottom."
        }
    }

    static let captionAster = "Caption Aster shows Aster's words on the lens while it speaks."
    static let cardTimeLabel = "How long cards stay"
    static let undoLabel = "Time to undo"
    static let undo = "How long you have to undo saving or forgetting a note."
    static let soundsOffMessage = "Without them, the lens word (Listening or Mic off) and your Lock Screen show when Aster can hear."

    // Discretion (docs/DISCRETION_SPEC.md)
    static let answersLabel = "Answers"
    static func answers(quiet: Bool) -> String {
        quiet ? "Aster writes answers on the lens and doesn't speak. If the lens is off, it speaks. Say \u{201C}speak again\u{201D} to switch back."
              : "Aster speaks its answers. Say \u{201C}go quiet\u{201D} to get them on the lens only."
    }
    static let privateToLens = "Saved notes and personal details go on the lens, not out loud, unless you ask Aster to say them."
    static let suggestQuiet = "If you speak softly a few times, the lens offers quiet mode. It never switches by itself."
    static let whisperListening = "While quiet, Aster also hears whispers. It waits a little longer before answering and may pick up more background noise."
    static let soundStyleLabel = "Sound style"
    static func soundStyle(_ s: EarconStyle) -> String {
        s == .subtle ? "Shorter, softer sounds." : "The full-length sounds."
    }
    /// Glasses camera setting (FAST_SEARCH_AND_VISION_SPEC §11). The capture-light line is added
    /// only after probe V2 records what lights and when (F4).
    static let glassesCamera = "Aster takes one photo only when you ask, like \u{201C}what am I looking at?\u{201D}. Photos aren't saved."
    static let developerMode = "Shows Diagnostics, Developer settings and hardware tests. Meant for support and testing; changing them can stop voice from working."
    static let developerModeHint = "Touch and hold the version for 2 seconds to turn on Developer mode."

    /// Developer mode only hides Diagnostics; it never resets what was changed there. While any
    /// developer setting differs from its default, Settings says so in one line (nil: none).
    static func developerOverridesNote(_ names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        return "Developer settings changed: \(names.joined(separator: ", ")). They still apply with Developer mode off."
    }

    /// The custom server is not reset with the others: changing it needs pairing again.
    static let developerServerName = "custom server"
    static let developerServerKept = "The server is changed only in Developer settings, because it needs pairing again."
    static let developerResetTitle = "Reset developer settings"
    static let developerResetMessage = "Puts the audio config, model, turn detection, audio switches and internal flags back to their defaults. The server, pairing and your settings stay."

    // Memory v2 (docs/memory/MEMORY_SPEC.md §7.1 "Settings → Memory"; BUILD_PLAN §6 M4 item 3)

    /// "Forget pairing" message for the live memory path: after the switch-over, notes are on the phone.
    static func forgetPairingMessage(memoryOnPhone: Bool) -> String {
        memoryOnPhone ? "This phone stops using Aster until you pair again on your glasses. Your memory stays on this phone."
                      : forgetPairingMessage
    }

    static let memoryRowTitle = "Memory"
    static let memoryOn = "Aster can save what you ask it to and recall it. Nothing is saved unless you see the exact words and accept."
    static let memoryOff = "Memory is off: Aster can\u{2019}t save, recall or forget anything in conversations. What you saved stays until you forget it."
    static let memorySuggestionsTitle = "Aster may suggest saving"
    // Patch A2 (founder, 1 Oct night).
    static let memoryRememberEverythingTitle = "Remember conversations"
    static func memoryRememberEverything(_ on: Bool) -> String {
        on ? "Aster keeps what you talk about, encrypted on this phone, and learns facts, plans, people and preferences "
            + "from it by itself. Nothing asks first. Ask \u{201C}what did I say about…\u{201D} any time; forget a note or a "
            + "conversation to remove it."
           : "Aster keeps only what you ask it to remember."
    }
    /// Patch A2 M9: Settings › Listening.
    static let waitingForYouLabel = "Waiting for you"
    static func waitingForYou(_ preset: VADPreset) -> String {
        switch TurnTaking(preset: preset) {
        case .patient?: return "Patient: Aster waits when you pause mid-sentence."
        case .snappy?: return "Snappy: Aster answers sooner and may cut in on a long pause."
        case nil: return "Turn detection is set in Developer settings (\(preset.title))."
        }
    }
    /// The Listening footer: the plain line of each row that has one, in the rows' order. Wave 2 fast answers FA1-7:
    /// the Fast answers line follows "Waiting for you", as its switch does (`turnDetection` nil: that row is not shown).
    static func listeningFooter(turnDetection: VADPreset?, conversationLive: Bool) -> String {
        var parts: [String] = [micStaysOpen]
        if let turnDetection { parts.append(waitingForYou(turnDetection)) }
        parts.append(FastAnswersSettingsCopy.footer)
        parts.append(conversationLive ? preferredMicLive : preferredMic)
        parts.append(locationCityName)
        return parts.joined(separator: " ")
    }
    static let locationCityName = "Location sends your city name only."
    static let memorySuggestions = "Aster may offer to save something useful, at most once a conversation and three times a day. Off: it never offers; you can still ask."
    static let memoryConfirmEverySaveTitle = "Confirm every save on the lens"
    static let memoryConfirmEverySave = "Even when you say \u{201C}remember\u{2026}\u{201D}, Aster shows the note and waits for you to pinch Save."
    static let memoryReadBackTitle = "Read saves back when the lens is off"
    static let memoryReadBack = "When the lens is off, Aster reads a new note back quietly so you can say \u{201C}undo that\u{201D}. Private notes are never read out. Off: confirm on your phone."
    static let memoryBackupTitle = "Backup"

    /// Developer flags (BUILD_PLAN §2). Each title, then an honest note on what it needs.
    static let memoryFlags: [(title: String, note: String)] = [
        ("Phone memory, dark (S4a)", "Encrypted vault on this phone with a read-only copy of the server notes. Server notes are untouched."),
        ("Memory switch-over (S4c)", "Shows the migration screen. Needs the phone memory flag and the new server (S4b). Your own phone first."),
        ("Proactive notes (S5)", "Never fires yet: its threshold needs 100 real questions (M4), which haven\u{2019}t been measured."),
        ("Pinned preferences (S5)", "Up to 3 pinned preferences go into every call."),
        ("Card when recall is called (S3)", "Lens timing not tested on glasses (M7)."),
        ("Memory as conversation items (S3)", "Only if the prompt cache measurement (M1) shows a rewrite costs the cache. Not measured."),
    ]
    static let memoryFlagsFooter = "Dev builds only. None of these has run on glasses or a phone in a pocket. Each applies at the next conversation."
}

// MARK: - Build A: Settings › Personal and Developer › Lens stability (BUILD_A_PLAN §5 U items 1-2)

/// The Personal section (founder 1 Oct: Aster is for the founder's own use). Plain copy, no
/// hardware claims: the capture-light sentence depends on probe V2 in the device-facts ledger.
enum PersonalSettingsCopy {
    static let sectionTitle = "Personal"
    static let personalUseTitle = "Personal use"
    static let personalUse = "Aster is set up for you alone: fewer interruptions and camera look. Off: Aster asks and confirms as it would for anyone, and the camera waits for its glasses test."
    static let cameraTitle = "Camera look"
    static let weatherTitle = "Weather in answers"
    static let weather = "Aster knows the time, date, your city and the weather, so \u{201C}what\u{2019}s the weather?\u{201D} needs no search. Your city name goes to Aster\u{2019}s server, which looks up the forecast."
    static let weatherNeedsCity = "Needs Location set to City only."
    static let quietTitle = "Quiet personal mode"
    static let quiet = "Fewer interruptions: search results go on the lens without being read out, a slow quick check moves to a longer look without a sound, and the Lock Screen updates less often."
    static let memosTitle = "Voice memos"
    static let memos = "Say \u{201C}Aster, record\u{201D} or pinch Record on the lens. Aster stays silent while it records; pinch Stop or say \u{201C}stop recording\u{201D}. Recorded with the glasses mic, which mostly picks up your own voice. OpenAI transcribes it through Aster\u{2019}s server; the memo is stored encrypted on this phone."
    static let needsPersonalUse = "Needs Personal use."
    static let moreTitle = "Camera, weather, quiet, memos"
    static let cameraPermissionLabel = "Camera in Meta AI"
    static let allowCamera = "Allow in Meta AI"
    /// Patch M2 C12 (founder item c): the Allow button is never disabled; while a conversation is live it
    /// parks the conversation, asks Meta AI and resumes, and its caption says so.
    static let allowCameraLive = "Pauses the conversation while Meta AI asks, then carries on."
    static let allowCameraIdle = "Opens Meta AI to allow the glasses camera, then comes back here."

    static func cameraPermission(_ p: CameraPermission) -> String {
        switch p {
        case .granted: return "Allowed"
        case .denied: return "Not allowed"
        case .unknown: return "Unknown"
        }
    }

    /// The row value: how many of the four are in effect ("4 on", "None on").
    static func summary(_ x: ExperienceSettings) -> String {
        let on = [cameraLookOn(x), x.deviceWeather, x.personalQuietActive, x.voiceMemos].filter { $0 }.count
        return on == 0 ? "None on" : "\(on) on"
    }

    /// Camera look footer: what it does, and the capture light only as far as probe V2 proved it.
    static func camera(captureLight: FactStatus) -> String {
        let light: String
        switch captureLight {
        case .proven: light = "The glasses capture light shows while Aster looks."
        case .refuted:
            light = "The capture light did not show in the glasses check, so camera look stays off on the glasses mic."
        case .notRun:
            light = "The glasses capture light is meant to show while Aster looks; that hasn\u{2019}t been checked on your glasses yet."
        }
        return SettingsCopy.glassesCamera + " " + light
    }

    /// Camera look is on when the personal override, the camera setting and its flag all are.
    static func cameraLookOn(_ x: ExperienceSettings) -> Bool {
        x.cameraOverrideActive && x.glassesCamera && x.flagGlassesCamera
    }

    /// Reset developer settings with Personal use on (Build A D1): the personal profile's developer-side
    /// settings come back (city with quick search, lens images, reminder off, the camera dev flag).
    /// Review fix: the camera setting follows the owner's Camera look choice (the override), so a reset
    /// never turns the camera back on after the owner switched Camera look off.
    static func restorePersonalDeveloperDefaults(_ x: inout ExperienceSettings) {
        guard x.personalUse else { return }
        x.flagGlassesCamera = true
        x.glassesCamera = x.cameraPersonalOverride
        x.quickSearchPlace = true
        x.flagLensImages = true
        x.untilPauseReminderMinutes = 0
    }

    /// One switch for the three keys. Off turns the camera setting off (no look at all); the dev
    /// flag is left as it is.
    static func setCameraLook(_ x: inout ExperienceSettings, on: Bool) {
        if on {
            x.cameraPersonalOverride = true
            x.glassesCamera = true
            x.flagGlassesCamera = true
        } else {
            x.cameraPersonalOverride = false
            x.glassesCamera = false
        }
    }

    /// Developer-override names the personal profile itself sets (`PersonalProfile.apply`). While
    /// Personal use is on they are the founder's chosen settings, not leftovers to warn about.
    /// The names match `AppModel.developerOverrides` (owner C).
    static func profileOverrideNames(_ x: ExperienceSettings) -> Set<String> {
        guard x.personalUse, x.personalProfileApplied >= PersonalProfile.version else { return [] }
        var out: Set<String> = []
        if x.flagGlassesCamera { out.insert("glasses camera flag") }
        if x.quickSearchPlace { out.insert("city with quick search") }
        if x.flagLensImages { out.insert("lens images") }
        if x.untilPauseReminderMinutes == 0 { out.insert("reminder every 0 min") }
        return out
    }

    /// The overrides Settings warns about: without the personal profile's own choices.
    static func shownOverrides(_ names: [String], _ x: ExperienceSettings) -> [String] {
        let profile = profileOverrideNames(x)
        // Patch A2: Snappy is a Settings choice ("Waiting for you"), not a developer leftover.
        return names.filter { !profile.contains($0) && $0 != "turn detection " + VADPreset.semanticHigh.rawValue }
    }
}

/// Developer › Lens stability (STABILITY_SPEC §7 kill switches and Build A switches; default on).
enum LensStabilityCopy {
    static let sectionTitle = "Lens stability"
    static let footer = "Each switch turns one Build A change off for testing. All are on by default. None has run on glasses yet."
    static let rulerTitle = "Lens ruler"
    static let calibrationTitle = "Lens calibration"

    /// "Measured 2026-10-02" or "Not measured" (then the conservative width table applies).
    static func calibration(_ c: LensCalibration?) -> String {
        guard let c else { return "Not measured" }
        return c.measuredAt.isEmpty ? "Measured" : "Measured " + c.measuredAt
    }

    /// The switches in order: title and key path.
    static var switches: [(title: String, key: WritableKeyPath<ExperienceSettings, Bool>)] { [
        ("Steady lens (repaint governor)", \.flagSteadyLens),
        ("Speaking hold", \.flagSpeakingHold),
        ("Work slot", \.flagWorkSlot),
        ("Card when the model sends none", \.flagCardFallback),
        ("Conservative text widths", \.useConservativeWidths),
        ("Cards stay until the topic changes", \.cardsUntilTopicChange),
        ("Choice buttons", \.flagChoiceButtons),
        ("Pictures for \u{201C}what is\u{201D}", \.flagDefinitionImages),
    ] }

    /// "Until-I-pause reminder: Off" / "every 30 min" (0 = off, BUILD_A_PLAN §5 U item 2).
    static func reminder(_ minutes: Int) -> String {
        minutes <= 0 ? "Until-I-pause reminder: Off" : "Until-I-pause reminder every \(minutes) min"
    }
}

/// Settings › Glasses & pairing › Start from the glasses (Build B G1, G2; docs/GLASSES_START.md).
/// Gap K4: the words never say the phrase works while the Developer Center step is not confirmed,
/// and never claim it is proven while the stream merely started [HW H15].
enum GlassesStartCopy {
    static let rowTitle = "Start from the glasses"
    static let screenTitle = "Start from the glasses"
    static let voiceToggle = "\u{201C}Hey Meta, start Aster\u{201D}"
    static let configuredToggle = "Set up in the Meta Developer Center"
    static let pinchToggle = "Pinch Talk on the lens"
    /// The guide the owner follows (F-B1), shown under the configured switch.
    static let developerCenterSteps = "In the Meta Wearables Developer Center: add the iOS app (bundle id app.aster.pocket), request the Voice Invocation permission and wait for approval, and set the app name to \u{201C}Aster\u{201D}. Turn this on only after Meta has approved it."

    /// The explanation under the voice switch, per state.
    static func voiceStatus(_ state: VoiceInvocationPolicy.SetupState) -> String {
        switch state {
        case .off:
            return "Off. Start Aster from the lens, the Action Button or this phone."
        case .needsDeveloperCenter:
            return "Needs the app name set up and approved in the Meta Wearables Developer Center. Until then, saying it does nothing."
        case .listening:
            return "Waiting for \u{201C}Hey Meta, start Aster\u{201D} while your glasses are connected. Experimental: not yet tested on your glasses."
        case .unavailable:
            return "Not listening for it right now (glasses not connected, or the glasses refused). Aster tries again a few times, and again when your glasses reconnect."
        }
    }

    /// The short value on the Settings row.
    static func rowValue(_ state: VoiceInvocationPolicy.SetupState, pinch: Bool) -> String {
        switch state {
        case .listening: return pinch ? "Voice, pinch" : "Voice"
        case .needsDeveloperCenter: return pinch ? "Pinch · voice needs setup" : "Voice needs setup"
        case .unavailable: return pinch ? "Pinch · voice unavailable" : "Voice unavailable"
        case .off: return pinch ? "Pinch" : "Off"
        }
    }

    static let pinchStatus = "While Aster is open and your glasses are on, the lens keeps a \u{201C}Mic off \u{00B7} Talk\u{201D} line; pinch Talk to start. Uses glasses battery (not yet measured). The mic opens only when you pinch."

    /// Developer › Internal flags footer (replaces the old "H15" wording).
    static let developerFooter = "Dev builds only. Each flag depends on a hardware test (PM 29, H5, H12, H8, R7b) that has not run. \u{201C}Hey Meta, start Aster\u{201D} lives in Settings \u{203A} Start from the glasses: it needs Meta Developer Center approval first (H15 not run). Band Talk attaches the experimental Inputs at the next glasses connection. Keep glasses audio up skips releasing the glasses audio while paused (re-test R7b; not tested on glasses)."
}

/// Patch M2 C13 (founder item b): Settings › You. Sent with every conversation; never logged.
enum ProfileSettingsCopy {
    static let sectionTitle = "You"
    static let nameTitle = "Name"
    static let namePlaceholder = "What Aster calls you"
    static let cityTitle = "City"
    static let cityPlaceholder = "Optional"
    static let homeTitle = "Home"
    static let homePlaceholder = "Optional, e.g. a neighbourhood"
    static let footer = "Aster uses your name and home city in every conversation. They are kept on this iPhone and sent to the voice model (OpenAI) with each conversation. If you leave the name empty, Aster asks for it once and saves the answer here."

    /// The value a text field stores: trimmed, one line, at most 40 characters; nil when empty.
    static func stored(_ text: String) -> String? { ProfileContext.clean(text) }
}

// MARK: - Wave 2 fast answers (FA1-7): Settings › Listening › Fast answers and Developer › Fast answers

/// Wave 2 fast answers FA1-7 (docs/wave2/fast-answers-design.md §3.4 and §5.10, critique D6): the switch's name, its line
/// in the Listening footer and the Developer status line. The footer says only what leaves the phone, in the plan's
/// words: it claims no recognition on this iPhone, because that sentence and the speech-model row come with FA2-3.
enum FastAnswersSettingsCopy {
    static let toggleTitle = "Fast answers"
    /// The switch's name, then the plan's sentence word for word (`SettingsCopy.listeningFooter` places it).
    static let footer = "Fast answers: When your question sounds like a lookup, it goes to Aster's server as a web search "
        + "a moment before Aster asks for it, the same way Aster's own searches do. If Aster asks something else, that "
        + "search is dropped."

    // Developer › Fast answers: design §3.4's status line, its FA1-7 part. The toggles come with FA1-8 and FA-2, and
    // there is no "last 20 lookups" table (D6).
    static let developerTitle = "Fast answers"
    static let developerStatusTitle = "Status"
    /// "spec admission yes · fast lane seen 14:02", or "… · fast lane not seen" until a quick answer names the server's
    /// fast lane (`FastLane.seen`). The time is on his clock, 24 h; a stamp from an earlier day carries its date.
    static func developerStatus(specAdmission: Bool, fastLaneSeen: Date?, now: Date,
                                calendar: Calendar = .current) -> String {
        let admission = "spec admission " + (specAdmission ? "yes" : "no")
        guard let seen = fastLaneSeen else { return admission + " \u{00B7} fast lane not seen" }
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = calendar.isDate(seen, inSameDayAs: now) ? "HH:mm" : "d MMM HH:mm"
        return admission + " \u{00B7} fast lane seen " + f.string(from: seen)
    }
    static let developerFooter = "A spec is an early search Fast answers sends before Aster asks. Spec admission: yes once "
        + "Aster\u{2019}s server has shown it gives specs their own budget (it echoed one, or refused one with a spec code); "
        + "until then your own searches wait up to about a second after a spec. Fast lane: when a quick answer last came "
        + "from the server\u{2019}s fast search, or raced it. Both are for this app run only. Not tested on glasses."
}
