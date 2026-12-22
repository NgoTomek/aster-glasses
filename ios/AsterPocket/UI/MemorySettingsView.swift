// Settings → Memory (docs/memory/MEMORY_SPEC.md §7.1 "Settings → Memory", §3.3, D1, D6; BUILD_PLAN
// §6 M4 item 3). Owner: M4. Shown once the switch-over flag is on; before that Settings keeps the
// single "Saved notes" switch of the 5-note path.
// - Memory on/off, "Aster may suggest saving", "Confirm every save on the lens", "Read saves back
//   when the lens is off" (D6: opt-in, off), "Private things on the lens" (existing), Backup.
// - A recovery key is shown ONCE, when it is made (§3.3). The vault cannot show it again.
// Nothing is hardware-verified.

import SwiftUI
import UIKit

struct MemorySettingsScreen: View {
    @Binding var experience: ExperienceSettings
    let backup: MemoryBackupStatus
    var vaultAuthoritative = true
    var now = Date()
    /// Changes the backup mode; returns the recovery key to show once, or throws.
    var setBackup: (MemoryBackupMode) async throws -> String? = { _ in nil }

    @State private var choosing: MemoryBackupMode?
    @State private var recoveryKey: String?
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        Form {
            Section {
                Toggle("Memory", isOn: $experience.memoryEnabled)
            } footer: {
                Text(experience.memoryEnabled ? SettingsCopy.memoryOn : SettingsCopy.memoryOff)
            }
            // Patch A2: "remembers everything" (Personal use). Suggestions and confirm-every-save do not
            // apply while it is on (nothing is offered or confirmed), so they are shown only when it is off.
            if experience.personalUse {
                Section {
                    Toggle(SettingsCopy.memoryRememberEverythingTitle, isOn: $experience.memoryRemembersEverything)
                } footer: {
                    Text(SettingsCopy.memoryRememberEverything(experience.memoryRemembersEverything))
                }
                .disabled(!experience.memoryEnabled)
            }
            if !experience.memoryAutoActive {
                Section {
                    Toggle(SettingsCopy.memorySuggestionsTitle, isOn: $experience.memorySuggestions)
                } footer: {
                    Text(SettingsCopy.memorySuggestions)
                }
                .disabled(!experience.memoryEnabled)
                Section {
                    Toggle(SettingsCopy.memoryConfirmEverySaveTitle, isOn: $experience.memoryConfirmEverySave)
                } footer: {
                    Text(SettingsCopy.memoryConfirmEverySave)
                }
                .disabled(!experience.memoryEnabled)
            }
            Section {
                Toggle(SettingsCopy.memoryReadBackTitle, isOn: $experience.memoryReadBackWhenLensOff)
            } footer: {
                Text(SettingsCopy.memoryReadBack)
            }
            .disabled(!experience.memoryEnabled)
            Section {
                Toggle("Private things on the lens", isOn: $experience.privateToLens)
            } footer: {
                Text(SettingsCopy.privateToLens)
            }
            if vaultAuthoritative {
                backupSection
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle(SettingsCopy.memoryRowTitle)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(choosing.map(MemoryPhoneCopy.backupTitle) ?? "", isPresented: Binding(get: { choosing != nil }, set: { if !$0 { choosing = nil } }),
                            titleVisibility: .visible) {
            Button(choosing == .phoneOnly ? "Keep on this phone only" : "Use this") {
                guard let mode = choosing else { return }
                choosing = nil
                apply(mode)
            }
        } message: {
            Text(choosing.map(MemoryPhoneCopy.backupDetail) ?? "")
        }
        .sheet(isPresented: Binding(get: { recoveryKey != nil }, set: { if !$0 { recoveryKey = nil } })) {
            if let key = recoveryKey {
                MemoryRecoveryKeySheet(key: key, done: { recoveryKey = nil })
            }
        }
    }

    @ViewBuilder private var backupSection: some View {
        Section {
            LabeledContent(SettingsCopy.memoryBackupTitle, value: MemoryPhoneCopy.backupStatus(backup, now: now))
            ForEach(MemoryPhoneCopy.backupChoices, id: \.self) { mode in
                Button {
                    if mode != backup.mode { choosing = mode }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(MemoryPhoneCopy.backupTitle(mode)).foregroundStyle(AsterPalette.ink)
                            Text(MemoryPhoneCopy.backupDetail(mode)).font(.footnote).foregroundStyle(AsterPalette.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if mode == backup.mode {
                            Image(systemName: "checkmark").foregroundStyle(AsterPalette.accent).accessibilityLabel("Chosen")
                        }
                    }
                }
                .disabled(busy)
            }
            if let message {
                Text(message).font(.footnote).foregroundStyle(AsterPalette.failed)
            }
        } header: {
            Text(SettingsCopy.memoryBackupTitle)
        } footer: {
            Text(backup.serverMissing ? MemoryPhoneCopy.serverMissing
                 : backup.mode == .recoveryKey ? "Your recovery key was shown once, when you chose it. Choosing a recovery key again makes a new key."
                 : "")
        }
    }

    private func apply(_ mode: MemoryBackupMode) {
        busy = true
        Task {
            do {
                let key = try await setBackup(mode)
                message = nil
                if mode == .recoveryKey, let key { recoveryKey = key }
            } catch {
                message = "Couldn\u{2019}t change the backup. Nothing changed."
            }
            busy = false
        }
    }
}

/// The recovery key, shown once (§3.3: 26-character Base32, about 130 bits).
struct MemoryRecoveryKeySheet: View {
    let key: String
    var done: () -> Void
    @State private var saved = false
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(MemoryPhoneCopy.groupedRecoveryKey(key))
                        .font(.title3.monospaced())
                        .textSelection(.enabled)
                        .accessibilityLabel("Recovery key " + key.map(String.init).joined(separator: " "))
                } footer: {
                    Text(MemoryPhoneCopy.recoveryKeyOnce)
                }
                Section {
                    ShareLink(item: key, subject: Text("Aster recovery key")) {
                        Label("Save to Files or share", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        // Local only and short-lived: never synced to other devices' clipboards.
                        UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: key]],
                                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                        copied = true
                    } label: {
                        Label(copied ? "Copied for 2 minutes" : "Copy", systemImage: "doc.on.doc")
                    }
                    Toggle("I saved my recovery key", isOn: $saved)
                }
            }
            .scrollContentBackground(.hidden)
            .asterScreen()
            .navigationTitle("Recovery key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: done).disabled(!saved) } }
            .interactiveDismissDisabled(!saved)
        }
    }
}

/// Binds the Memory settings to AppModel and the vault.
struct MemorySettingsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        MemorySettingsBody(vault: model.vault)
    }
}

private struct MemorySettingsBody: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var vault: MemoryVault

    var body: some View {
        MemorySettingsScreen(experience: $model.settings.experience, backup: vault.backup,
                             vaultAuthoritative: model.vaultAuthoritative,
                             setBackup: { mode in try await vault.setBackup(mode) })
    }
}
