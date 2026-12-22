// Wave 2 leave-now L11 (docs/wave2/leave-now-design.md §8 with critique B14, F3, G; plan L11): Time to leave's phone
// screens. Owner: leave-now (this file only; SettingsView, DeveloperSettingsView and DiagnosticsView get one line each,
// schedule.json).
//
// - `LeaveNowSettingsView`, Settings › Personal › Time to leave: the switch; How you travel with the TfL switch (the one
//   switch founder decision LN-1 needs: off means Apple Maps only); Arrive early by; Campus or workplace; Calendars
//   (critique B14); Phone alert and Sound (critique F3); the status section (location, calendar, notifications, the next
//   trip, Clear saved places) and its footer "Powered by TfL Open Data" (TfL's open-data terms, critique G).
// - `LeaveNowDeveloperSection`, Developer › Leave-now: the switches in effect, Heads-up and Walk up to (moved here by
//   critique F3), the optional TfL key (founder decision LN-7) in a SecureField whose text goes straight into TfLKeyStore
//   (the Keychain, this device only, the app-only pin) and is never shown again, logged or printed; Check now (codes only),
//   Reset today's budget, Clear saved places.
// - `LeaveNowDiagnosticsSection`: one row (on or off, location, notifications, the plan's time, mode and check, pending
//   alerts), with no title or place.
// Every permission button goes through AppModel.leaveAsk, which asks only with the app in front. Nothing here logs.
// Nothing here is hardware-verified.

import SwiftUI

/// Binds Settings › Personal › Time to leave to AppModel.
struct LeaveNowSettingsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        LeaveNowSettingsScreen(model: model, leaveNow: model.leaveNow)
    }
}

/// Settings › Personal › Time to leave (design §8, critique F3).
struct LeaveNowSettingsScreen: View {
    @ObservedObject var model: AppModel
    @ObservedObject var leaveNow: LeaveNowController
    @Environment(\.scenePhase) private var scenePhase
    @State private var notifications: LeaveNotificationAccess?
    @State private var calendars: [LeaveCalendarInfo] = []
    @State private var placesCleared = false

    private var x: ExperienceSettings { model.settings.experience }

    var body: some View {
        Form {
            Section {
                Toggle(LeaveSettingsCopy.toggleTitle, isOn: $model.settings.experience.leaveNow)
            } footer: {
                Text(LeaveSettingsCopy.toggleFooter
                     + (x.leaveNow && !x.flagLeaveNow ? " " + LeaveSettingsCopy.developerSwitchOff : ""))
            }
            if x.leaveNow {
                Section {
                    Picker(LeaveSettingsCopy.modeTitle, selection: $model.settings.experience.leaveMode) {
                        ForEach(LeaveMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Toggle(LeaveSettingsCopy.tflTitle, isOn: $model.settings.experience.leaveTfL)
                } footer: {
                    Text(LeaveSettingsCopy.tflFooter)
                }
                Section {
                    Picker(LeaveSettingsCopy.earlyTitle, selection: $model.settings.experience.leaveEarlyMinutes) {
                        ForEach(LeaveSettingsCopy.choices(LeaveSettingsCopy.earlyChoices, keeping: x.leaveEarlyMinutes), id: \.self) {
                            Text(LeaveSettingsCopy.early($0)).tag($0)
                        }
                    }
                    LabeledContent(LeaveSettingsCopy.campusTitle) {
                        TextField(LeaveSettingsCopy.campusPlaceholder, text: campus)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                    }
                } footer: {
                    Text(LeaveSettingsCopy.campusFooter)
                }
                calendarsSection
                Section {
                    Toggle(LeaveSettingsCopy.phoneAlertTitle, isOn: $model.settings.experience.leavePhoneAlert)
                    Toggle(LeaveSettingsCopy.soundTitle, isOn: $model.settings.experience.leavePhoneAlertSound)
                        .disabled(!x.leavePhoneAlert)
                } footer: {
                    Text(LeaveSettingsCopy.alertFooter)
                }
            }
            statusSection
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle(LeaveSettingsCopy.rowTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .onChange(of: scenePhase) { _, phase in
            // Back from iOS Settings or a permission prompt: read the permissions again.
            if phase == .active { Task { await refresh() } }
        }
    }

    /// "Campus or workplace": at most 60 characters (LeaveSettings trims and cuts it again on use); empty is none.
    private var campus: Binding<String> {
        Binding(get: { model.settings.experience.leaveCampus ?? "" },
                set: { model.settings.experience.leaveCampus = $0.isEmpty ? nil : String($0.prefix(LeaveSettings.campusMaxCharacters)) })
    }

    @ViewBuilder private var calendarsSection: some View {
        let choices = LeaveSettingsCopy.calendarChoices(calendars, excluded: x.leaveExcludedCalendarIds)
        Section {
            if leaveNow.status.calendar != .full {
                Text(LeaveSettingsCopy.calendarsNeedAccess).font(.footnote).foregroundStyle(AsterPalette.muted)
            }
            ForEach(choices) { choice in
                Toggle(choice.title, isOn: Binding(
                    get: { choice.included },
                    set: { on in
                        model.settings.experience.leaveExcludedCalendarIds =
                            LeaveSettingsCopy.excluded(model.settings.experience.leaveExcludedCalendarIds, id: choice.id, included: on)
                    }))
            }
        } header: {
            Text(LeaveSettingsCopy.calendarsTitle)
        } footer: {
            Text(LeaveSettingsCopy.calendarsFooter)
        }
    }

    @ViewBuilder private var statusSection: some View {
        Section {
            if x.leaveNow {
                statusRow(LeaveSettingsCopy.locationRow(auth: leaveNow.status.location, precise: leaveNow.status.precise,
                                                        alwaysAsked: leaveNow.alwaysAsked))
                statusRow(LeaveSettingsCopy.calendarRow(leaveNow.status.calendar))
                statusRow(LeaveSettingsCopy.notificationsRow(notifications))
            }
            LabeledContent(LeaveSettingsCopy.nextTitle) {
                Text(LeaveSettingsCopy.nextLine(leaveNow.status)).multilineTextAlignment(.trailing)
            }
            Button(placesCleared ? LeaveSettingsCopy.placesCleared : LeaveSettingsCopy.clearPlaces, role: .destructive) {
                leaveNow.clearPlaces()
                placesCleared = true
            }
            .disabled(placesCleared)
        } header: {
            Text(LeaveSettingsCopy.statusTitle)
        } footer: {
            Text(LeaveSettingsCopy.attribution)
        }
    }

    @ViewBuilder private func statusRow(_ row: LeaveStatusRow) -> some View {
        LabeledContent(row.title) {
            Text(row.value)
                .multilineTextAlignment(.trailing)
                .foregroundStyle(row.ok ? AsterPalette.ink : AsterPalette.degraded)
        }
        ForEach(row.actions, id: \.self) { action in
            Button(LeaveSettingsCopy.actionTitle(action)) { model.leaveAsk(action) }
        }
    }

    private func refresh() async {
        notifications = await model.leaveNotificationAccess()
        calendars = model.leaveCalendars()
    }
}

/// Developer › Leave-now (plan L11; critique F3: Heads-up and Walk up to live here). The switches shown are the ones in
/// effect (L14 added the resting-frame cards'); background checks, platforms and the precise window add theirs when they
/// are built.
struct LeaveNowDeveloperSection: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var leaveNow: LeaveNowController
    /// The pasted key, in this view's memory only: emptied as it is saved and never shown again.
    @State private var keyDraft = ""
    @State private var keySaved = false
    @State private var keyMessage: String?
    @State private var checking = false
    @State private var budgetReset = false
    @State private var placesCleared = false

    var body: some View {
        Section {
            Toggle(LeaveSettingsCopy.killSwitchTitle, isOn: $model.settings.experience.flagLeaveNow)
            Toggle(LeaveSettingsCopy.searchShortcutTitle, isOn: $model.settings.experience.flagLeaveSearchShortcut)
            Toggle(LeaveSettingsCopy.idleCardsTitle, isOn: $model.settings.experience.flagLeaveIdleCards)
            Toggle(LeaveSettingsCopy.lensReplacesAlertTitle, isOn: $model.settings.experience.flagLeaveLensReplacesAlert)
            Toggle(LeaveSettingsCopy.remindTitle, isOn: $model.settings.experience.leaveRemindAtLeaveTime)
            Picker(LeaveSettingsCopy.headsUpTitle, selection: $model.settings.experience.leaveHeadsUpMinutes) {
                ForEach(LeaveSettingsCopy.choices(LeaveSettingsCopy.headsUpChoices,
                                                  keeping: model.settings.experience.leaveHeadsUpMinutes), id: \.self) {
                    Text(LeaveSettingsCopy.headsUp($0)).tag($0)
                }
            }
            Picker(LeaveSettingsCopy.walkTitle, selection: $model.settings.experience.leaveWalkMaxMinutes) {
                ForEach(LeaveSettingsCopy.choices(LeaveSettingsCopy.walkChoices,
                                                  keeping: model.settings.experience.leaveWalkMaxMinutes), id: \.self) {
                    Text(LeaveSettingsCopy.walk($0)).tag($0)
                }
            }
            LabeledContent(LeaveSettingsCopy.keyTitle, value: LeaveSettingsCopy.keyStatus(saved: keySaved))
            SecureField(LeaveSettingsCopy.keyPlaceholder, text: $keyDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .privacySensitive()
            Button(LeaveSettingsCopy.keySave) { saveKey() }
                .disabled(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if keySaved {
                Button(LeaveSettingsCopy.keyRemove, role: .destructive) { removeKey() }
            }
            if let keyMessage {
                Text(keyMessage).font(.caption).foregroundStyle(AsterPalette.muted)
            }
            Button(checking ? LeaveSettingsCopy.checking : LeaveSettingsCopy.checkNow) { checkNow() }
                .disabled(checking)
            Text(LeaveSettingsCopy.checkCodes(plan: leaveNow.lastOutput?.plan, unavailable: leaveNow.lastOutput?.unavailable,
                                              trip: leaveNow.lastOutput?.trip, evaluatedAt: leaveNow.evaluatedAt, now: Date()))
                .font(.caption.monospaced())
                .foregroundStyle(AsterPalette.muted)
            Button(budgetReset ? LeaveSettingsCopy.budgetReset : LeaveSettingsCopy.resetBudget) {
                leaveNow.resetBudget()
                budgetReset = true
            }
            Button(placesCleared ? LeaveSettingsCopy.placesCleared : LeaveSettingsCopy.clearPlaces, role: .destructive) {
                leaveNow.clearPlaces()
                placesCleared = true
            }
        } header: {
            Text(LeaveSettingsCopy.developerTitle)
        } footer: {
            Text(LeaveSettingsCopy.developerFooter)
        }
        .task { keySaved = TfLKeyStore().load() != nil }
    }

    /// Into the Keychain (TfLKeyStore); the draft is emptied first. Only the outcome is shown, never the key.
    private func saveKey() {
        let pasted = keyDraft
        keyDraft = ""
        let stored = TfLKeyStore().save(pasted)
        keySaved = TfLKeyStore().load() != nil
        keyMessage = LeaveSettingsCopy.keyMessage(LeaveSettingsCopy.keyOutcome(raw: pasted, stored: stored))
    }

    private func removeKey() {
        keyDraft = ""
        let removed = TfLKeyStore().clear()
        keySaved = TfLKeyStore().load() != nil
        keyMessage = LeaveSettingsCopy.keyMessage(removed ? .removed : .failed)
    }

    /// A check now (trigger "manual"); its answer shows as codes below the button.
    private func checkNow() {
        checking = true
        Task { @MainActor in
            await leaveNow.refreshNow(trigger: .manual)
            checking = false
        }
    }
}

/// Diagnostics: Time to leave in one row (design §7.3), codes and times only.
struct LeaveNowDiagnosticsSection: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var leaveNow: LeaveNowController
    @State private var notifications: LeaveNotificationAccess?

    var body: some View {
        Section(LeaveSettingsCopy.rowTitle) {
            Text(LeaveSettingsCopy.diagnostics(leaveNow.status, notifications: notifications))
                .font(.footnote.monospaced())
                .fixedSize(horizontal: false, vertical: true)
        }
        .task { notifications = await model.leaveNotificationAccess() }
    }
}
