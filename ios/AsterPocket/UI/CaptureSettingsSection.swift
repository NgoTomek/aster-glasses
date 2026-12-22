// Wave 2 capture C9 (docs/wave2/capture-design.md §6 and §2.8; the build plan's C9): Settings › Personal › Add from camera
// and Developer › Capture. Owner: capture (this file; SettingsView and DeveloperSettingsView get one call each,
// schedule.json).
//
// - `CaptureSettingsSection`, in PersonalSettingsScreen right after the camera section (the morning brief's section goes
//   before it when that lands): the Add from camera switch (off in this build), and while it is on, "Ask before adding"
//   (CAP-1's Only when unsure kept), the alert for new events (CAP-4's 1 hour before kept), and the Calendar and Reminders
//   access rows. The words are App/Logic/CaptureSettingsCopy.swift's.
// - The access rows read C7's writer when the screen appears and when Aster comes back to the front; Allow asks iOS only
//   on his tap, with Aster in front, through C7's writer (AppModel.captureAllow); Off opens iPhone Settings. Nothing here
//   asks when it appears.
// - `CaptureDeveloperSection`, Developer › Capture (after leave-now's): Capture reader (Auto / Import route only) and
//   Capture stream (High · 7 / High · 15 / Medium · 15); both count as developer settings (AppModel.developerOverrides).
// Nothing here logs, and nothing here has run on the phone or the glasses.

import SwiftUI

/// What the section asks of the app: the access now, Allow (C7's writer), iPhone Settings.
struct CaptureSettingsActions {
    var access: @MainActor (CaptureWant) -> CalendarAccess = { _ in .undetermined }
    var allow: @MainActor (CaptureWant) async -> CalendarAccess = { _ in .undetermined }
    var openSettings: @MainActor () -> Void = {}
}

/// Settings › Personal › Add from camera (design §6).
struct CaptureSettingsSection: View {
    @Binding var experience: ExperienceSettings
    /// Seeing (Camera look) is on: the footer says "Needs Camera look." while it is off.
    var cameraLookOn: Bool
    var actions = CaptureSettingsActions()
    @Environment(\.scenePhase) private var scenePhase
    @State private var calendar: CalendarAccess = .undetermined
    @State private var reminders: CalendarAccess = .undetermined
    @State private var asking = false

    var body: some View {
        Section {
            Toggle(CaptureSettingsCopy.toggleTitle, isOn: $experience.captureCalendar)
            if experience.captureCalendar {
                Picker(CaptureSettingsCopy.askFirstTitle, selection: $experience.captureAskFirst) {
                    ForEach(CaptureSettingsCopy.askFirstOptions, id: \.self) { Text($0.title).tag($0) }
                }
                Picker(CaptureSettingsCopy.alertTitle, selection: $experience.captureAlert) {
                    ForEach(CaptureSettingsCopy.alertOptions, id: \.self) { Text($0.title).tag($0) }
                }
            }
        } footer: {
            Text(CaptureSettingsCopy.footer(askFirst: experience.captureAskFirst, cameraLookOn: cameraLookOn))
        }
        if experience.captureCalendar {
            Section {
                ForEach([CaptureSettingsCopy.accessRow(.calendar, calendar), CaptureSettingsCopy.accessRow(.reminder, reminders)]) { row in
                    accessRow(row)
                }
            } footer: {
                Text(CaptureSettingsCopy.accessFooter)
            }
            .task { refresh() }
            .onChange(of: scenePhase) { _, phase in if phase == .active { refresh() } }
        }
    }

    @ViewBuilder private func accessRow(_ row: CaptureAccessRow) -> some View {
        LabeledContent(row.title) {
            Text(row.value).foregroundStyle(row.ok ? AsterPalette.ink : AsterPalette.degraded)
        }
        if let action = row.action {
            // The one ask: on his tap, with Aster in front (C7's writer asks from nowhere else).
            Button(CaptureSettingsCopy.actionTitle(action)) {
                switch action {
                case .allow:
                    Task { @MainActor in
                        asking = true
                        _ = await actions.allow(row.want)
                        asking = false
                        refresh()
                    }
                case .openSettings:
                    actions.openSettings()
                }
            }
            .disabled(asking)
        }
    }

    /// Reads the access again (it never asks).
    private func refresh() {
        calendar = actions.access(.calendar)
        reminders = actions.access(.reminder)
    }
}

/// Developer › Capture (design §6 with its critique M16 and M18).
struct CaptureDeveloperSection: View {
    @Binding var experience: ExperienceSettings

    var body: some View {
        Section {
            Picker(CaptureSettingsCopy.readerTitle, selection: $experience.captureReader) {
                ForEach(CaptureReaderRoute.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker(CaptureSettingsCopy.streamTitle, selection: $experience.captureStream) {
                ForEach(CaptureStream.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        } header: {
            Text(CaptureSettingsCopy.developerTitle)
        } footer: {
            Text(CaptureSettingsCopy.developerFooter)
        }
    }
}

#Preview("Add from camera") {
    struct Host: View {
        @State var e: ExperienceSettings = {
            var x = ExperienceSettings()
            x.captureCalendar = true
            return x
        }()
        var body: some View {
            NavigationStack {
                Form {
                    CaptureSettingsSection(experience: $e, cameraLookOn: false)
                    CaptureDeveloperSection(experience: $e)
                }
            }
        }
    }
    return Host()
}
