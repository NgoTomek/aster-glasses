// Memory v2 Developer settings (docs/memory/BUILD_PLAN.md §2 rollout, §6 M4 items 1 and 3). Owner: M4.
// - The six `flag*` switches, each with an honest "not tested" note. All default off.
// - "Phone memory (preview)": the S4a read-only import copy, so the founder can check it before
//   switching over. Read-only: nothing here writes memory or touches the server notes.
// Nothing is hardware-verified. Note text is shown only on this screen, never logged.

import SwiftUI

struct MemoryDeveloperSection: View {
    @Binding var experience: ExperienceSettings
    let vault: MemoryVault

    private static let keys: [WritableKeyPath<ExperienceSettings, Bool>] = [
        \.flagMemoryVault, \.flagMemoryV2, \.flagMemoryProactive, \.flagMemoryPins, \.flagRecallCardAtCall, \.flagMemoryContextItems,
    ]

    var body: some View {
        Section {
            ForEach(Array(zip(Self.keys.indices, SettingsCopy.memoryFlags)), id: \.0) { index, flag in
                Toggle(isOn: binding(Self.keys[index])) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(flag.title)
                        Text(flag.note).font(.caption).foregroundStyle(AsterPalette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .disabled(index == 1 && !experience.flagMemoryVault)
            }
            NavigationLink("Phone memory (preview)") { MemoryVaultPreviewScreen(vault: vault) }
                .disabled(!experience.flagMemoryVault)
        } header: {
            Text("Memory v2")
        } footer: {
            Text(SettingsCopy.memoryFlagsFooter)
        }
    }

    private func binding(_ key: WritableKeyPath<ExperienceSettings, Bool>) -> Binding<Bool> {
        Binding(get: { experience[keyPath: key] }, set: { on in
            experience[keyPath: key] = on
            // The switch-over needs the vault; turning the vault off turns it off too.
            if key == \ExperienceSettings.flagMemoryVault, !on { experience.flagMemoryV2 = false }
        })
    }
}

/// S4a: what the vault holds, read-only (state, migration, backup, records with codes hidden).
struct MemoryVaultPreviewScreen: View {
    @ObservedObject var vault: MemoryVault

    var body: some View {
        List {
            Section {
                LabeledContent("Vault", value: vault.state.rawValue)
                LabeledContent("Migration", value: Self.migration(vault.migration))
                LabeledContent("Backup", value: MemoryPhoneCopy.backupTitle(vault.backup.mode))
                LabeledContent("Items", value: "\(vault.records.count) live \u{00B7} \(vault.expired.count) expired \u{00B7} \(vault.persons.count) people")
            } footer: {
                Text("A read-only copy of the server notes. Server notes are untouched until the switch-over.")
            }
            Section("Records") {
                if vault.records.isEmpty { Text("None").foregroundStyle(AsterPalette.muted) }
                ForEach(vault.records) { r in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(MemoryPresentation.displayText(r, revealed: false))
                        Text("\(MemoryPresentation.kindTitle(r.kind)) \u{00B7} \(MemoryPresentation.provenance(r))\(r.isPrivate ? " \u{00B7} private" : "")")
                            .font(.caption).foregroundStyle(AsterPalette.muted)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Phone memory (preview)")
        .navigationBarTitleDisplayMode(.inline)
    }

    static func migration(_ m: MemoryMigrationState) -> String {
        switch m {
        case .notStarted: return "not started"
        case .importedCopy(let n): return "read-only copy (\(n))"
        case .awaitingChoice(let n): return "waiting for a backup choice (\(n))"
        case .done(let at): return "done \(at.formatted(date: .abbreviated, time: .shortened))"
        case .failed(let code): return "failed: \(code)"
        case .needsPairing: return "needs pairing"
        }
    }
}
