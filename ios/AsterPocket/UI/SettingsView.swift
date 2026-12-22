// Settings (UI_SPEC §6.10, §6.11; LENS_EXPERIENCE.md §11.5). Owner: U (BIG_ROUND_PLAN §4).
//
// A sheet of at most 2 screens at the default text size: Glasses & pairing · Listening ·
// Discretion · Lens · Sound · Privacy · Help · Version. Settings with long explanations sit one
// row deep ("More discretion", "Lens and cards"), so nothing was removed, only folded.
// - Glasses & pairing: the glasses' short id or "—" (never a made-up name), "Paired since …"
//   (no expiry is claimed, D5), Open Meta AI (the only Meta AI entry outside setup) and Forget
//   pairing (red, confirmed).
// - Preferred mic: Glasses or Earbuds (D3: no phone mic).
// - Sounds Off asks for confirmation; only "Turn off all sounds" silences the mic cues (T3).
// - Developer mode has no visible switch: touch and hold Version for 2 s, then confirm (§6.11).
//   It only hides the tools; while a developer setting differs from its default, a line says so.
// - Build A (U): a Personal section (Personal use, Camera look, Weather in answers, Quiet personal
//   mode, Voice memos). The camera's capture-light sentence follows probe V2; nothing is claimed.
//   The settings the personal profile itself turned on are not listed as developer overrides.
// - Wave 2 cloud bridge (P9): Personal › Aster's machine (its switch, status, pairing and options; MachineSettingsView).
// - Wave 2 capture C9: Personal › Add from camera, right after the camera section (UI/CaptureSettingsSection.swift; off in
//   this build). Its access rows read C7's writer and ask iOS only on his tap (`SettingsActions.capture`).

import SwiftUI

struct SettingsActions {
    var pair: () -> Void = {}
    var forgetPairing: () -> Void = {}
    var openMetaAI: () -> Void = {}
    var locationChange: (LocationMode) -> Void = { _ in }
    var runSetupAgain: () -> Void = {}
    var resetDeveloper: () -> Void = {}
    /// Build A: ask Meta AI for the glasses camera permission (Personal › Camera look).
    var allowCamera: () -> Void = {}
    /// W2 capture C9: Personal › Add from camera's access rows (C7's writer: read, and asked only on a tap).
    var capture = CaptureSettingsActions()
}

struct SettingsScreen<Destinations: View>: View {
    @Binding var experience: ExperienceSettings
    @Binding var developerMode: Bool
    let glassesId: String
    let pairedSince: Date?
    /// H4 proven: send() resets the dim timer, so the indicator can be kept visible [HW H4].
    let keepAliveProven: Bool
    let conversationLive: Bool
    let locationDenied: Bool
    var developerOverrides: [String] = []
    /// Patch A2: Settings › Listening › "Waiting for you" (Patient / Snappy), bound to AppSettings.vad.
    var turnDetection: Binding<VADPreset>? = nil
    /// Memory v2 switch-over flag on: "Saved notes" becomes the Settings → Memory screen (§7.1).
    var memoryV2 = false
    /// The vault is authoritative: notes live on this phone, not on Aster's server.
    var memoryOnPhone = false
    /// Build A: probe V2 (capture light and sound during a look) from the device-facts ledger.
    var captureLight: FactStatus = .notRun
    /// Build A: Meta AI's camera permission for Aster ("Allowed", "Not allowed", "Unknown").
    var cameraPermission: CameraPermission = .unknown
    /// Build B (G): the "Hey Meta, start Aster" stream is running (not proof the phrase works).
    var voiceInvocationListening = false
    var version = "Version 0.1.0 (1)"
    var shareLogURL: URL? = nil
    var actions = SettingsActions()
    /// Pushed screens by name (What leaves your phone, Try it out, Developer tools, …).
    @ViewBuilder var destination: (SettingsDestination) -> Destinations

    @State private var confirmSoundsOff = false
    @State private var confirmRunAgain = false
    @State private var confirmForget = false
    @State private var confirmDeveloper = false
    @State private var confirmResetDeveloper = false

    private var resettableOverrides: [String] { developerOverrides.filter { $0 != SettingsCopy.developerServerName } }

    var body: some View {
        Form {
            pairingSection
            profileSection
            personalSection
            listeningSection
            discretionSection
            lensSection
            soundSection
            privacySection
            helpSection
            developerSection
            versionSection
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Turn sounds off?", isPresented: $confirmSoundsOff, titleVisibility: .visible) {
            Button("Keep mic open and close sounds") {
                experience.sounds = .off
                experience.soundsOffConfirmed = false
            }
            Button("Turn off all sounds", role: .destructive) {
                experience.sounds = .off
                experience.soundsOffConfirmed = true
            }
        } message: {
            Text(SettingsCopy.soundsOffMessage)
        }
        .confirmationDialog(SettingsCopy.forgetPairingTitle, isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget pairing", role: .destructive, action: actions.forgetPairing)
        } message: {
            Text(SettingsCopy.forgetPairingMessage(memoryOnPhone: memoryOnPhone))
        }
        .confirmationDialog(SettingsCopy.developerConfirmTitle, isPresented: $confirmDeveloper, titleVisibility: .visible) {
            Button(SettingsCopy.developerTurnOn) { developerMode = true }
        } message: {
            Text(SettingsCopy.developerConfirmMessage)
        }
        .confirmationDialog("Reset developer settings?", isPresented: $confirmResetDeveloper, titleVisibility: .visible) {
            Button("Reset to defaults", action: actions.resetDeveloper)
            Button("Keep them", role: .cancel) {}
        } message: {
            Text(SettingsCopy.developerResetMessage)
        }
        .confirmationDialog("Run setup again?", isPresented: $confirmRunAgain, titleVisibility: .visible) {
            Button("Run setup again", action: actions.runSetupAgain)
        } message: {
            Text("The steps run again. Pairing and your settings stay.")
        }
    }

    @ViewBuilder private var pairingSection: some View {
        Section {
            LabeledContent("Glasses", value: glassesId)
            if let pairedSince {
                LabeledContent("Paired", value: PairingCopy.shortDateTime(pairedSince))
            } else {
                Button("Pair glasses", action: actions.pair)
            }
            Button(action: actions.openMetaAI) {
                AsterRowLabel(title: "Open Meta AI", livesIn: SettingsCopy.openMetaAIDetail, chevron: true)
            }
            .buttonStyle(.plain)
            NavigationLink {
                GlassesStartSettingsScreen(experience: $experience, voiceListening: voiceInvocationListening)
            } label: {
                AsterRowLabel(title: GlassesStartCopy.rowTitle,
                              value: GlassesStartCopy.rowValue(
                                VoiceInvocationPolicy.setupState(enabled: experience.flagVoiceInvocation,
                                                                 configured: experience.voiceInvocationConfigured,
                                                                 streamRunning: voiceInvocationListening),
                                pinch: experience.flagLensIdleStart))
            }
            if pairedSince != nil {
                Button("Forget pairing", role: .destructive) { confirmForget = true }
                    .foregroundStyle(AsterPalette.failed)
            }
        } header: {
            Text(SettingsSection.pairing.title)
        } footer: {
            Text(pairedSince == nil ? PairingCopy.notPaired : PairingCopy.keptUntil)
        }
    }

    // MARK: You (Patch M2 C13, founder item b): name, city, home, sent with every conversation.

    @ViewBuilder private var profileSection: some View {
        Section {
            LabeledContent(ProfileSettingsCopy.nameTitle) {
                TextField(ProfileSettingsCopy.namePlaceholder, text: Self.text($experience.profileName))
                    .multilineTextAlignment(.trailing)
                    .textContentType(.givenName)
                    .autocorrectionDisabled()
            }
            LabeledContent(ProfileSettingsCopy.cityTitle) {
                TextField(ProfileSettingsCopy.cityPlaceholder, text: Self.text($experience.profileCity))
                    .multilineTextAlignment(.trailing)
                    .textContentType(.addressCity)
            }
            LabeledContent(ProfileSettingsCopy.homeTitle) {
                TextField(ProfileSettingsCopy.homePlaceholder, text: Self.text($experience.profileHome))
                    .multilineTextAlignment(.trailing)
            }
        } header: {
            Text(ProfileSettingsCopy.sectionTitle)
        } footer: {
            Text(ProfileSettingsCopy.footer)
        }
    }

    /// An optional profile string as a text field (stored as typed, at most 40 characters; trimmed on use).
    static func text(_ value: Binding<String?>) -> Binding<String> {
        Binding(get: { value.wrappedValue ?? "" },
                set: { value.wrappedValue = $0.isEmpty ? nil : String($0.prefix(40)) })
    }

    // MARK: Personal (Build A): one row deep, like "More discretion", so Settings stays short.

    @ViewBuilder private var personalSection: some View {
        Section {
            Toggle(PersonalSettingsCopy.personalUseTitle, isOn: $experience.personalUse)
            NavigationLink {
                PersonalSettingsScreen(experience: $experience, captureLight: captureLight,
                                       cameraPermission: cameraPermission, conversationLive: conversationLive,
                                       allowCamera: actions.allowCamera, capture: actions.capture)
            } label: {
                AsterRowLabel(title: PersonalSettingsCopy.moreTitle, value: PersonalSettingsCopy.summary(experience))
            }
            // W2 leave-now L11 (design §8): Settings › Personal › Time to leave.
            NavigationLink { destination(.leaveNow) } label: {
                AsterRowLabel(title: LeaveSettingsCopy.rowTitle, value: LeaveSettingsCopy.summary(experience))
            }
            // Wave 2 cloud bridge (P9; design §1.8): the machine's own screen (off in the build, CB2).
            NavigationLink { destination(.machine) } label: {
                AsterRowLabel(title: HandsPresentation.machineTitle, value: experience.flagHands ? "On" : "Off")
            }
        } header: {
            Text(PersonalSettingsCopy.sectionTitle)
        } footer: {
            Text(PersonalSettingsCopy.personalUse)
        }
    }

    @ViewBuilder private var listeningSection: some View {
        Section {
            Picker("Mic stays open", selection: $experience.micWindow) {
                ForEach(Self.micWindows, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle("Answer only when named", isOn: $experience.strictMode)
            waitingForYouRow
            // Wave 2 fast answers FA1-7 (design §3.4): the master switch, off by default; its line is in the footer.
            Toggle(FastAnswersSettingsCopy.toggleTitle, isOn: $experience.fastAnswers)
            Picker("Keep voice ready", selection: $experience.warmTime) {
                ForEach(WarmTime.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("Mic", selection: Binding(get: { SettingsCopy.shownMic(experience.preferredMic) },
                                             set: { experience.preferredMic = $0 })) {
                ForEach(SettingsCopy.micOptions, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("Location", selection: Binding(get: { experience.location }, set: { actions.locationChange($0) })) {
                ForEach(LocationMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if experience.location == .cityOnly && locationDenied {
                Text("Location is turned off for Aster in iOS Settings, so no city is sent.")
                    .font(.footnote).foregroundStyle(AsterPalette.degraded)
            }
        } header: {
            Text(SettingsSection.listening.title)
        } footer: {
            Text(listeningFooter)
        }
    }

    /// Patch A2 M9: "Waiting for you" (Patient / Snappy); server_vad presets stay in Developer settings.
    @ViewBuilder private var waitingForYouRow: some View {
        if let turnDetection {
            Picker(SettingsCopy.waitingForYouLabel, selection: Binding<TurnTaking>(
                get: { TurnTaking(preset: turnDetection.wrappedValue) ?? .patient },
                set: { turnDetection.wrappedValue = $0.preset })) {
                ForEach(TurnTaking.allCases) { choice in Text(choice.title).tag(choice) }
            }
        }
    }

    /// Wave 2 fast answers FA1-7: composed in SettingsCopy (pure), so the hostless tests pin the Fast answers line.
    private var listeningFooter: String {
        SettingsCopy.listeningFooter(turnDetection: turnDetection?.wrappedValue, conversationLive: conversationLive)
    }

    @ViewBuilder private var discretionSection: some View {
        Section {
            Picker(SettingsCopy.answersLabel, selection: $experience.quietMode) {
                Text("Spoken").tag(false)
                Text("Lens only").tag(true)
            }
            NavigationLink("More discretion") { DiscretionSettingsScreen(experience: $experience) }
        } header: {
            Text(SettingsSection.discretion.title)
        } footer: {
            Text(SettingsCopy.answers(quiet: experience.quietMode))
        }
    }

    @ViewBuilder private var lensSection: some View {
        Section(SettingsSection.lens.title) {
            NavigationLink("Lens and cards") {
                LensSettingsScreen(experience: $experience, keepAliveProven: keepAliveProven)
            }
        }
    }

    @ViewBuilder private var soundSection: some View {
        Section {
            Picker("Sounds", selection: Binding(get: { experience.sounds }, set: { setSounds($0) })) {
                ForEach(SoundsMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if experience.sounds != .off {
                Picker(SettingsCopy.soundStyleLabel, selection: $experience.cueStyle) {
                    ForEach(EarconStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
        } header: {
            Text(SettingsSection.sound.title)
        } footer: {
            if experience.sounds == .off {
                Text(experience.soundsOffConfirmed ? "All sounds off, including mic open and close. The lens word shows when Aster can hear."
                                                   : "Mic open and close sounds still play.")
            } else {
                Text(SettingsCopy.soundStyle(experience.cueStyle))
            }
        }
    }

    @ViewBuilder private var privacySection: some View {
        Section {
            NavigationLink("What leaves your phone") { destination(.whatLeaves) }
            Picker("Keep conversations", selection: $experience.historyRetention) {
                ForEach(HistoryRetention.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if memoryV2 {
                NavigationLink { destination(.memory) } label: {
                    AsterRowLabel(title: SettingsCopy.memoryRowTitle, value: experience.memoryEnabled ? "On" : "Off")
                }
            } else {
                Toggle("Saved notes", isOn: $experience.memoryEnabled)
            }
            Picker(SettingsCopy.undoLabel, selection: $experience.undoWindow) {
                ForEach(UndoWindow.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        } header: {
            Text(SettingsSection.privacy.title)
        } footer: {
            Text("Conversations stay on this phone for the days you choose. " + SettingsCopy.undo)
        }
    }

    @ViewBuilder private var helpSection: some View {
        Section(SettingsSection.setup.title) {
            Button(SettingsCopy.helpRunSetupAgain) { confirmRunAgain = true }
            NavigationLink(SettingsCopy.helpTryItOut) { destination(.tryItOut) }
            NavigationLink(SettingsCopy.helpCantDo) { destination(.cantDo) }
            if let shareLogURL {
                ShareLink(item: shareLogURL) {
                    AsterRowLabel(title: SettingsCopy.helpShareLog, livesIn: SettingsCopy.helpShareLogDetail)
                }
            }
        }
    }

    @ViewBuilder private var developerSection: some View {
        if developerMode {
            Section(SettingsSection.diagnostics.title) {
                NavigationLink("Diagnostics") { destination(.diagnostics) }
                NavigationLink("Developer settings") { destination(.developerSettings) }
                NavigationLink("Probe") { destination(.probe) }
                NavigationLink("Last on lens") { destination(.lastOnLens) }
                NavigationLink("Device facts") { destination(.deviceFacts) }
                if !resettableOverrides.isEmpty {
                    Button(SettingsCopy.developerResetTitle) { confirmResetDeveloper = true }
                }
                Button(SettingsCopy.developerTurnOff) {
                    developerMode = false
                    // Hiding the tools would hide overrides that still change voice: offer the reset.
                    if !resettableOverrides.isEmpty { confirmResetDeveloper = true }
                }
            }
        }
    }

    @ViewBuilder private var versionSection: some View {
        Section {
            if let note = SettingsCopy.developerOverridesNote(developerOverrides) {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(AsterPalette.degraded)
                    .fixedSize(horizontal: false, vertical: true)
                if developerOverrides.contains(SettingsCopy.developerServerName) {
                    Text(SettingsCopy.developerServerKept).font(.footnote).foregroundStyle(AsterPalette.muted)
                }
            }
            Text(version)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(AsterPalette.muted)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
                .onLongPressGesture(minimumDuration: SettingsCopy.developerLongPressSeconds) {
                    if !developerMode { confirmDeveloper = true }
                }
                .accessibilityHint(developerMode ? "" : SettingsCopy.developerModeHint)
                .accessibilityAction(named: "Turn on Developer mode") { if !developerMode { confirmDeveloper = true } }
        }
        .listRowBackground(Color.clear)
    }

    /// Until I pause first: the default (founder override D1).
    static var micWindows: [MicWindow] { [.untilPause, .s30, .s60, .m2, .m10] }

    private func setSounds(_ mode: SoundsMode) {
        if mode == .off {
            confirmSoundsOff = true
        } else {
            experience.sounds = mode
            experience.soundsOffConfirmed = false
        }
    }
}

enum SettingsDestination: Hashable {
    case whatLeaves, tryItOut, cantDo, diagnostics, developerSettings, probe, lastOnLens, deviceFacts, memory
    /// W2 leave-now L11: Settings › Personal › Time to leave.
    case leaveNow
    /// Wave 2 cloud bridge (P9): Personal › Aster's machine.
    case machine
}

/// Build A: Settings › Personal › Camera, weather, quiet, memos (one row deep).
struct PersonalSettingsScreen: View {
    /// " <footer>" or "" (both camera switches on).
    static func accessFooter(_ text: String) -> String { text.isEmpty ? "" : " " + text }

    @Binding var experience: ExperienceSettings
    var captureLight: FactStatus = .notRun
    var cameraPermission: CameraPermission = .unknown
    var conversationLive = false
    var allowCamera: () -> Void = {}
    /// W2 capture C9: Add from camera's access rows.
    var capture = CaptureSettingsActions()

    var body: some View {
        Form {
            Section {
                Toggle(PersonalSettingsCopy.cameraTitle,
                       isOn: Binding(get: { PersonalSettingsCopy.cameraLookOn(experience) },
                                     set: { PersonalSettingsCopy.setCameraLook(&experience, on: $0) }))
                    .disabled(!experience.personalUse)
                // Patch M4 (visuals-m4 SPEC §8.3 item 4): both switches, always shown (Meta AI first, then Aster's
                // Seeing), so the wearer sees which one is off. runN2 / runM5: the blocker was Meta AI while Aster
                // told the wearer to look in the Aster app.
                ForEach(CameraAccessCopy.rows(seeingOn: PersonalSettingsCopy.cameraLookOn(experience),
                                              permission: cameraPermission), id: \.title) { row in
                    LabeledContent(row.title, value: row.value)
                }
                if PersonalSettingsCopy.cameraLookOn(experience) && cameraPermission != .granted {
                    // F-A2: the one-time DAT camera permission, here so the founder needs no Developer screen.
                    // Patch M2 C12 (founder item c): never disabled; while a conversation is live it parks the
                    // conversation, asks Meta AI and resumes, and the caption says so.
                    Button(PersonalSettingsCopy.allowCamera, action: allowCamera)
                }
            } footer: {
                Text(PersonalSettingsCopy.camera(captureLight: captureLight)
                     + (experience.personalUse ? "" : " " + PersonalSettingsCopy.needsPersonalUse)
                     + (PersonalSettingsCopy.cameraLookOn(experience) && cameraPermission != .granted
                        ? " " + (conversationLive ? PersonalSettingsCopy.allowCameraLive : PersonalSettingsCopy.allowCameraIdle)
                        : "")
                     + Self.accessFooter(CameraAccessCopy.footer(seeingOn: PersonalSettingsCopy.cameraLookOn(experience),
                                                                 permission: cameraPermission)))
            }
            // W2 capture C9: Add from camera, right after the camera (the morning brief's section goes before it when it
            // lands; schedule.json).
            CaptureSettingsSection(experience: $experience, cameraLookOn: PersonalSettingsCopy.cameraLookOn(experience),
                                   actions: capture)
            Section {
                Toggle(PersonalSettingsCopy.weatherTitle, isOn: $experience.deviceWeather)
            } footer: {
                Text(PersonalSettingsCopy.weather
                     + (experience.location == .cityOnly ? "" : " " + PersonalSettingsCopy.weatherNeedsCity))
            }
            Section {
                Toggle(PersonalSettingsCopy.quietTitle, isOn: $experience.personalQuiet)
                    .disabled(!experience.personalUse)
            } footer: {
                Text(PersonalSettingsCopy.quiet + (experience.personalUse ? "" : " " + PersonalSettingsCopy.needsPersonalUse))
            }
            Section {
                Toggle(PersonalSettingsCopy.memosTitle, isOn: $experience.voiceMemos)
            } footer: {
                Text(PersonalSettingsCopy.memos)
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle(PersonalSettingsCopy.sectionTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Discretion details (docs/DISCRETION_SPEC.md), one row deep.
struct DiscretionSettingsScreen: View {
    @Binding var experience: ExperienceSettings

    var body: some View {
        Form {
            Section {
                Toggle("Hear whispers", isOn: $experience.whisperListening)
                    .disabled(!experience.quietMode)
            } footer: {
                Text(SettingsCopy.whisperListening + (experience.quietMode ? "" : " Only while answers are on the lens."))
            }
            Section {
                Toggle("Private things on the lens", isOn: $experience.privateToLens)
            } footer: {
                Text(SettingsCopy.privateToLens)
            }
            Section {
                Toggle("Suggest quiet when I speak softly", isOn: $experience.suggestQuiet)
            } footer: {
                Text(SettingsCopy.suggestQuiet)
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Discretion")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Lens and card settings, one row deep.
struct LensSettingsScreen: View {
    @Binding var experience: ExperienceSettings
    let keepAliveProven: Bool

    var body: some View {
        Form {
            Section {
                Toggle("Show cards", isOn: $experience.showCards)
                Picker("Lens position", selection: $experience.lensPosition) {
                    ForEach(LensPosition.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            } footer: {
                Text(SettingsCopy.lensPosition(experience.lensPosition))
            }
            if experience.flagLensV2 {
                Section {
                    Picker("Layout", selection: $experience.lensDensity) {
                        ForEach(LensDensitySetting.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Toggle("Live captions", isOn: $experience.lensCaptions)
                    Toggle("Calendar on the lens", isOn: $experience.lensCalendar)
                    // Patch M5 (SPEC §5.3, BUILD_PLAN P2): P3's first-dashboard Today header reads it.
                    Toggle(LensDaySummaryCopy.title, isOn: $experience.lensDaySummary)
                } header: {
                    Text("Layout")
                } footer: {
                    Text(experience.lensDensity.footer + " Live captions show your words and Aster's on the resting lens. Calendar shows your next events; titles stay on this iPhone. " + LensDaySummaryCopy.footer)
                }
            }
            Section {
                Toggle("Caption Aster", isOn: $experience.captionAster)
            } footer: {
                Text(SettingsCopy.captionAster)
            }
            Section {
                Picker(SettingsCopy.cardTimeLabel, selection: $experience.cardTime) {
                    ForEach(CardTimeScale.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if keepAliveProven {
                    Toggle("Keep mic indicator visible", isOn: $experience.keepMicIndicatorVisible)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Lens and cards")
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension LensDensitySetting {
    var title: String {
        switch self {
        case .auto: return "Auto"
        case .alwaysMoving: return "Keep top clear"
        case .alwaysStill: return "Whole lens"
        }
    }

    var footer: String {
        switch self {
        case .auto: return "Auto uses the whole lens when you are still and keeps the top clear while you walk (motion stays on this iPhone)."
        case .alwaysMoving: return "The top of the lens always stays clear, even when you are still."
        case .alwaysStill: return "The whole lens is used even while you walk."
        }
    }
}

/// Binds SettingsScreen to AppModel.
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var location: LocationProvider
    @AppStorage(SettingsCopy.developerModeKey) private var developerMode = false
    var openSetup: (SetupFlowStep?) -> Void = { _ in }

    var body: some View {
        SettingsScreen(experience: $model.settings.experience, developerMode: $developerMode,
                       glassesId: SettingsCopy.glassesShortId(model.glassesDevice?.identifier),
                       pairedSince: model.pairedSince,
                       keepAliveProven: model.deviceFacts.status(.h4) != .refuted,
                       conversationLive: model.conversationLive,
                       locationDenied: location.isDenied,
                       developerOverrides: PersonalSettingsCopy.shownOverrides(model.developerOverrides,
                                                                               model.settings.experience),
                       turnDetection: $model.settings.vad,
                       memoryV2: model.settings.experience.flagMemoryVault && model.settings.experience.flagMemoryV2,
                       memoryOnPhone: model.vaultAuthoritative,
                       captureLight: model.deviceFacts.status(.v2),
                       cameraPermission: model.cameraPermission,
                       voiceInvocationListening: model.voiceInvocationListening,
                       version: SettingsCopy.version(DiagnosticsView.appVersion, build: DiagnosticsView.appBuild),
                       shareLogURL: model.log.exportURL(),
                       actions: SettingsActions(
                           pair: { openSetup(.look) },
                           forgetPairing: { model.forgetDevice() },
                           openMetaAI: { model.setup.openMetaAIApp() },
                           locationChange: { model.setLocationMode($0) },
                           runSetupAgain: { model.setup.resetTests(); openSetup(.metaAI) },
                           resetDeveloper: { model.resetDeveloperSettings() },
                           allowCamera: { Task { await model.requestCameraPermission() } },
                           capture: CaptureSettingsActions(access: { model.captureAccess($0) },
                                                           allow: { await model.captureAllow($0) },
                                                           openSettings: { model.openSystemSettings() }))) { destination in
            switch destination {
            case .whatLeaves: WhatLeavesView()
            case .tryItOut: TryItOutView(setup: model.setup, conversation: model.conversation)
            case .cantDo:
                CantDoScreen(lines: SetupCopy.cantDoLines(noMicLight: model.deviceFacts.status(.h14),
                                                          micWindow: model.settings.experience.micWindow)
                                    + SetupFlow.beforeAroundPeople.suffix(1),
                             buttonTitle: nil)
            case .diagnostics: DiagnosticsView(conversation: model.conversation, setup: model.setup)
            case .developerSettings: DeveloperSettingsView()
            case .probe: ProbeView(runner: model.probe, log: model.log)
            case .lastOnLens: LastOnLensView(lens: model.lensController)
            case .deviceFacts: DeviceFactsView()
            case .memory: MemorySettingsView()
            case .leaveNow: LeaveNowSettingsView()
            case .machine: MachineSettingsView(hands: model.hands, store: model.hands.store)
            }
        }
    }
}

#Preview("Settings") {
    struct Host: View {
        @State var e = ExperienceSettings()
        @State var dev = true
        var body: some View {
            NavigationStack {
                SettingsScreen(experience: $e, developerMode: $dev, glassesId: "\u{2026}a41f",
                               pairedSince: Date(timeIntervalSinceNow: -3600), keepAliveProven: false,
                               conversationLive: false, locationDenied: false) { _ in EmptyView() }
            }
        }
    }
    return Host()
}
