// Developer settings (moved out of the user Settings, which now hold exactly the §11.5
// list). Owner: R (big round). Audio config, model, turn detection, server and internal flags.
// Settings apply to the NEXT session; a running session keeps its call config.
// Glasses only (BIG_ROUND_PLAN D3): the conversation config picker offers glasses routes and
// earbuds only; C4 (phone mic) exists only inside the Probe, as a measurement config.
// Memory v2 (M4): the six memory flags and the S4a preview live in MemoryDeveloperSection.
// Build A (U): the "Lens stability" switches (STABILITY_SPEC §7 and the Build A switches, all on
// by default), and the Until-I-pause reminder stepper with 0 = Off.
// Wave 2 cloud bridge (P9; design §7): Aster's machine's developer switches (the send undo window, job progress on the
// lens, "stop everything" by voice on the phone).
// Wave 2 capture C9: Developer › Capture (Capture reader, Capture stream; UI/CaptureSettingsSection.swift), after
// leave-now's section.

import SwiftUI

struct DeveloperSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var baseURLDraft = ""
    @State private var baseURLMessage: String?
    @State private var confirmJournalDelete = false

    var body: some View {
        Form {
            Section {
                Picker("Config", selection: $model.settings.audioConfig) {
                    ForEach(Self.conversationConfigs) { Text($0.title).tag($0) }
                    if model.settings.audioConfig == .c4 {
                        // Left over from a Probe measurement: shown so the picker has a value,
                        // but a conversation refuses it (phone_mic_not_allowed).
                        Text("C4 phone mic (Probe only)").tag(AudioConfig.c4)
                    }
                }
                .pickerStyle(.navigationLink)
                if model.settings.audioConfig == .c4 {
                    Text("C4 is a Probe measurement config: Talk refuses it. Choose C1.")
                        .font(.caption).foregroundStyle(AsterPalette.failed)
                }
                if model.settings.audioConfig.isExperimental {
                    Text("Uses experimental DAT Speech: half-duplex, interrupt with the lens Stop button.")
                        .font(.caption).foregroundStyle(AsterPalette.muted)
                }
                Toggle("WebRTC echo/noise processing", isOn: $model.settings.voiceProcessing)
                Toggle("Voice-chat session mode (HFP)", isOn: $model.settings.voiceChatMode)
                Toggle("WebRTC stock audio device", isOn: $model.settings.stockAudioDevice)
            } header: {
                Text("Audio")
            } footer: {
                Text("Applies to the next session. Preferred mic in Settings also sets the config. Voice-chat mode may silence the glasses mic (unverified). The stock device cannot mix earcons into Aster's speech: they are logged as not played.")
            }
            Section {
                ForEach([AudioRouteKind.glassesHFP, .phoneMicA2DP, .earbudsHFP], id: \.self) { kind in
                    Toggle(Self.routeTitle(kind), isOn: echoFailedBinding(kind))
                }
            } header: {
                Text("Echo test (G6) failed on")
            } footer: {
                Text("Set from the Probe's echo test. On a failed route Aster shows \u{201C}Pinch to stop\u{201D} while speaking. Untested routes are treated as passing.")
            }
            Section("Model") {
                Picker("Model", selection: $model.settings.model) {
                    ForEach(RealtimeModelChoice.allCases) { Text($0.title).tag($0) }
                }
                Picker("Turn detection", selection: $model.settings.vad) {
                    ForEach(VADPreset.allCases) { Text($0.title).tag($0) }
                }
            }
            Section {
                TextField("Base URL", text: $baseURLDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Button("Apply") { apply(baseURLDraft) }
                Button("Reset to default") { apply(AsterAPI.defaultBaseURL.absoluteString) }
                if let baseURLMessage {
                    Text(baseURLMessage).font(.caption).foregroundStyle(AsterPalette.muted)
                }
            } header: {
                Text("Server")
            } footer: {
                Text("https only, or http to a local network dev server. Changing the server requires pairing again.")
            }
            Section {
                Toggle("Band Talk (experimental Inputs)", isOn: $model.settings.experience.flagExperimentalBandTalk)
                Toggle("Bitmap hero (K9)", isOn: $model.settings.experience.flagBitmapHero)
                Toggle("Hold display for the whole wear", isOn: $model.settings.experience.holdDisplayForWear)
                Toggle("Notifications pause the glasses session", isOn: $model.settings.experience.notificationsPauseSession)
                Toggle("Keep glasses audio up while paused", isOn: $model.settings.experience.keepGlassesAudioWhilePaused)
                Stepper(LensStabilityCopy.reminder(model.settings.experience.untilPauseReminderMinutes),
                        value: $model.settings.experience.untilPauseReminderMinutes, in: 0...120, step: 5)
            } header: {
                Text("Internal flags")
            } footer: {
                Text(GlassesStartCopy.developerFooter)
            }
            Section {
                Toggle("Task board and Activity panel", isOn: $model.settings.experience.flagTaskBoard)
                Toggle("Longer look (10\u{2013}20 s)", isOn: $model.settings.experience.flagLongerLook)
                Toggle("Renewal: open the next call first", isOn: $model.settings.experience.flagRenewalHandover)
                Toggle("Memory: on-device embeddings", isOn: $model.settings.experience.flagMemoryEmbeddings)
                Toggle("Memos: transcribe on this phone", isOn: $model.settings.experience.flagMemoLocalTranscription)
            } header: {
                Text("Build B")
            } footer: {
                Text("Build B switches (docs/BUILD_B_PLAN.md). None has run on glasses. Pinch Talk on the lens and \u{201C}Hey Meta, start Aster\u{201D} are in Settings \u{203A} Start from the glasses. On-device memory embeddings are on (prototype gate passed; not measured on the phone). On-device memo transcription stays off until its glasses check passes.")
            }
            Section {
                Toggle("Conversation history at session start", isOn: $model.settings.experience.flagRecentContext)
            } header: {
                Text("Conversation history")
            } footer: {
                Text("Every new voice session starts with this conversation so far and the last day's conversations, with what Aster looked up (masked; private lines as pointers). Off: the old hand-over with the last 6 lines. Not tested on glasses.")
            }
            // Wave 2 fast answers FA1-7 (design §3.4): one row to Developer › Fast answers (FastAnswersDeveloperView).
            Section {
                NavigationLink(FastAnswersSettingsCopy.developerTitle) { FastAnswersDeveloperView(api: model.api) }
            }
            Section {
                Toggle("Send things to memory", isOn: $model.settings.experience.flagMemoryImport)
                Toggle("Calendar by voice", isOn: $model.settings.experience.flagCalendarVoice)
            } header: {
                Text("Patch M5")
            } footer: {
                Text("Share sheet, Memory \u{203A} Add, \u{201C}remember this\u{201D} with the glasses camera, timetables and the schedule tool. Off by default: 5 of the reader bench gates fail. Turn it on to test your own timetable; turning it off stops reads, including ones already waiting. Calendar by voice (on): \u{201C}pull up my calendar\u{201D} and calendar questions show the calendar on the lens, and calls carry the schedule tool; off restores the earlier session exactly. Not tested on glasses.")
            }
            Section {
                Toggle("Lens v2 layout", isOn: $model.settings.experience.flagLensV2)
                Toggle("Images on the lens", isOn: $model.settings.experience.flagLensImages)
                Toggle("Charts on the lens", isOn: $model.settings.experience.flagLensCharts)
            } header: {
                Text("Visual answers")
            } footer: {
                Text("Off by default until your glasses show that a phone-drawn image renders on the lens (CHART_SPEC C1). Off: charts go up as text and fact cards without their image. Not tested on glasses.")
            }
            Section {
                Toggle("Lens text log", isOn: $model.settings.experience.lensTextLog)
                Button("Delete the lens text log", role: .destructive) { model.lensController.deleteLensTextLog() }
            } header: {
                Text("Lens text log")
            } footer: {
                Text("Keeps every string sent to the lens, with where it came from, for \(VisualLimits.textLogRetentionDays) days, encrypted on this phone and never uploaded. Export it from Diagnostics. The probe log stays text-free.")
            }
            // s1023 journal (docs/s1023/journal-design.md §10).
            Section {
                Toggle(ConversationJournalCopy.toggle, isOn: $model.settings.experience.conversationJournal)
                LabeledContent("On this phone", value: ConversationJournalCopy.status(
                    conversations: model.journalPrivacy.conversations, on: model.journalPrivacy.on))
                Button(ConversationJournalCopy.deleteButton, role: .destructive) { confirmJournalDelete = true }
            } header: {
                Text(ConversationJournalCopy.sectionTitle)
            } footer: {
                Text(ConversationJournalCopy.footer)
            }
            .confirmationDialog(ConversationJournalCopy.deleteConfirm, isPresented: $confirmJournalDelete,
                                titleVisibility: .visible) {
                Button(ConversationJournalCopy.deleteButton, role: .destructive) { model.deleteConversationJournal() }
            }
            Section {
                ForEach(LensStabilityCopy.switches, id: \.title) { item in
                    Toggle(item.title, isOn: $model.settings.experience[dynamicMember: item.key])
                }
                LabeledContent(LensStabilityCopy.calibrationTitle,
                               value: LensStabilityCopy.calibration(model.settings.experience.lensCalibration))
                NavigationLink(LensStabilityCopy.rulerTitle) { LensRulerView().environmentObject(model) }
            } header: {
                Text(LensStabilityCopy.sectionTitle)
            } footer: {
                Text(LensStabilityCopy.footer)
            }
            MemoryDeveloperSection(experience: $model.settings.experience, vault: model.vault)
            Section {
                Toggle("Glasses camera (look) flag", isOn: $model.settings.experience.flagGlassesCamera)
                if model.settings.experience.flagGlassesCamera {
                    Toggle("Glasses camera", isOn: $model.settings.experience.glassesCamera)
                    Text(SettingsCopy.glassesCamera).font(.caption).foregroundStyle(AsterPalette.muted)
                    LabeledContent("Meta AI permission", value: Self.permissionText(model.cameraPermission))
                    Button("Allow in Meta AI") { Task { await model.requestCameraPermission() } }
                        .disabled(model.conversationLive)
                    if model.conversationLive {
                        Text("End the conversation first.").font(.caption).foregroundStyle(AsterPalette.muted)
                    }
                    LabeledContent("Look on this setup", value: model.lookRouteAllowed(model.effectiveAudioConfig)
                                   ? "allowed" : "off until its probe passes")
                    LabeledContent("Next call", value: model.cameraForNextCall ? "camera on" : "camera off")
                    Toggle("Send image before the server ack (T4)", isOn: $model.settings.experience.lookCreateWithoutAck)
                    Button("Test capture (one photo, not kept)") { Task { await model.testCameraCapture() } }
                        .disabled(model.conversation.lookActive)
                    if let result = model.cameraTestResult {
                        Text(result).font(.caption).foregroundStyle(AsterPalette.muted)
                    }
                }
            } header: {
                Text("Glasses camera")
            } footer: {
                Text("Off until the vision probes (V1-V8, T1-T4) pass on your glasses. Look is refused on C1 until V6 is proven, on C2 until V3 and V8 are, and never on the phone mic. Settings \u{203A} Personal \u{203A} Camera look lifts the C1 wait for your own build (the capture light is the indicator; not checked on glasses). Camera on needs the new backend: the deployed server refuses the camera field.")
            }
            Section {
                Toggle("Send my city with quick searches (F2)", isOn: $model.settings.experience.quickSearchPlace)
            } header: {
                Text("Quick search")
            } footer: {
                Text("Only with Location set to City only. Off until you confirm the City-only consent covers aster-api as a recipient. Without it, Aster asks for a place when it needs one.")
            }
            Section {
                Stepper(HandsDeveloperCopy.undo(model.settings.experience.handsSendUndoSeconds),
                        value: $model.settings.experience.handsSendUndoSeconds, in: 0...30, step: 5)
                Toggle("Job progress on the lens", isOn: $model.settings.experience.flagHandsLensProgress)
                Toggle("\u{201C}Stop everything\u{201D} by voice on the phone",
                       isOn: $model.settings.experience.flagHandsVoiceStop)
            } header: {
                Text("Aster's machine")
            } footer: {
                Text(HandsDeveloperCopy.footer)
            }
            Section("Pairing") {
                if case .paired(let deviceId, let pairedAt) = model.pairing {
                    Text("Paired · \(String(deviceId.prefix(6))) · since \(pairedAt.formatted(date: .abbreviated, time: .shortened))")
                    Button("Forget this phone", role: .destructive) { model.forgetDevice() }
                } else {
                    Text("Not paired. Pair from Setup: the code shows on your glasses.")
                        .font(.footnote).foregroundStyle(AsterPalette.muted)
                }
            }
            Section("Glasses") {
                LabeledContent("Registration", value: model.glassesRegistration.rawValue)
                LabeledContent("Session", value: model.glassesStatus.rawValue)
                // Patch A2 X3 (R5): read-only auto-return status; no new setting.
                LabeledContent("Auto-return", value: model.glasses.autoRestart ? model.glasses.autoReturnStatus : "off")
                LabeledContent("Lens", value: model.lensAttached ? "attached" : "not attached")
                if let device = model.glassesDevice {
                    LabeledContent("Device", value: device.name)
                    LabeledContent("Compatibility", value: device.compatibility)
                }
                if let message = model.glassesMessage {
                    Text(message).font(.caption).foregroundStyle(AsterPalette.failed)
                }
                if model.glassesRegistration != .registered {
                    Button("Register with Meta AI") { Task { await model.registerGlasses() } }
                }
                if model.lensAttached {
                    Button("Disconnect glasses") { model.disconnectGlasses() }
                } else {
                    Button(model.isConnectingGlasses ? "Connecting glasses\u{2026}" : "Connect glasses") {
                        Task { await model.connectGlasses() }
                    }
                    .disabled(model.isConnectingGlasses)
                }
            }
            // W2 leave-now L11: Developer › Leave-now (UI/LeaveNowSettingsView.swift; the TfL key field lives there).
            LeaveNowDeveloperSection(leaveNow: model.leaveNow)
            // W2 capture C9: Developer › Capture (UI/CaptureSettingsSection.swift).
            CaptureDeveloperSection(experience: $model.settings.experience)
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Developer")
        .onAppear { baseURLDraft = model.settings.baseURL }
    }

    /// Conversation configs (no C4: glasses only, BIG_ROUND_PLAN D3).
    static let conversationConfigs: [AudioConfig] = AudioConfig.allCases.filter { $0 != .c4 }

    /// Wave 2 cloud bridge (P9; design §7): the words of Aster's machine's developer section.
    enum HandsDeveloperCopy {
        static func undo(_ seconds: Int) -> String {
            seconds <= 0 ? "Send undo window: off" : "Send undo window: \(seconds) s"
        }

        static let footer = "Sends and posts wait this long with Cancel, and saying \u{201C}cancel\u{201D} still stops "
            + "them; off approves at once. Job progress shows a job's first seconds on the lens; off leaves only the task "
            + "line. \u{201C}Stop everything\u{201D} by voice lets the phone itself catch the words; off leaves the model's "
            + "tool and the Jobs screen's button. Not tested on glasses."
    }

    private static func permissionText(_ p: CameraPermission) -> String {
        switch p {
        case .granted: return "allowed"
        case .denied: return "not allowed"
        case .unknown: return "unknown"
        }
    }

    private static func routeTitle(_ kind: AudioRouteKind) -> String {
        switch kind {
        case .glassesHFP: return "Glasses mic"
        case .phoneMicA2DP: return "Phone mic"
        case .earbudsHFP: return "Earbud mic"
        case .glassesASRText: return "Glasses speech (C2)"
        }
    }

    private func echoFailedBinding(_ kind: AudioRouteKind) -> Binding<Bool> {
        Binding(get: { model.settings.echoFailedRoutes.contains(kind.rawValue) },
                set: { failed in
                    var routes = model.settings.echoFailedRoutes.filter { $0 != kind.rawValue }
                    if failed { routes.append(kind.rawValue) }
                    model.settings.echoFailedRoutes = routes
                })
    }

    private func apply(_ string: String) {
        if model.applyBaseURL(string) {
            baseURLDraft = model.settings.baseURL
            baseURLMessage = "Using \(model.settings.baseURL)"
        } else {
            baseURLMessage = "Not applied: end the session first, and use https (or http to a LAN address)."
        }
    }
}
