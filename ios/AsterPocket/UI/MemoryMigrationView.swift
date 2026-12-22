// Migration screen, once (docs/memory/MEMORY_SPEC.md §7.2, §12; D1; BUILD_PLAN §6 M4 item 2).
// Owner: M4 (screen); the runner is M1's (`MemoryVault.planMigration` / `runMigration`).
// - D1 (founder 1 Oct): "Back up, encrypted (iCloud Keychain)" is preselected; one tap confirms.
// - Nothing on Aster's server is deleted until every note is written, read back and compared on
//   this phone, and the backup (if chosen) acknowledged (§12 steps 2-5). That is the runner's job;
//   this screen never deletes anything itself.
// - A recovery key is shown once, before the move, and must be acknowledged.
// - Then an optional sort screen. Nothing changes without a tap.
// Order of calls (hand-off contract): `setBackup(mode)` first (it returns the recovery key to
// show), then `AppModel.runMemoryMigration(backup:)`, which fetches the server notes fresh (with
// their dates), runs `MemoryVault.runMigration` and retries once on `notes_changed`.
// Nothing is hardware-verified. Note text is never logged.

import SwiftUI

enum MemoryMigrationPhase: Equatable {
    case choose
    case showKey(String)
    case moving
    case done
    case failed(String)
}

struct MemoryMigrationScreen: View {
    let count: Int
    let clips: Int
    @Binding var choice: MemoryBackupMode
    let phase: MemoryMigrationPhase
    var move: () -> Void = {}
    var keySaved: () -> Void = {}
    var sort: () -> Void = {}
    var close: () -> Void = {}

    @State private var savedKey = false

    var body: some View {
        Form {
            Section {
                Text(MemoryPhoneCopy.migrationHeadline(count: count))
                    .font(.headline).fixedSize(horizontal: false, vertical: true)
                if let clipsLine = MemoryPhoneCopy.migrationClips(clips) {
                    Text(clipsLine).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            } footer: {
                Text(MemoryPhoneCopy.migrationNothingDeleted)
            }
            switch phase {
            case .choose, .failed:
                chooseSection
            case .showKey(let key):
                keySection(key)
            case .moving:
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Moving your notes\u{2026}")
                    }
                } footer: {
                    Text("Keep Aster open until this finishes.")
                }
            case .done:
                Section {
                    Label(MemoryPhoneCopy.migrationDone, systemImage: "checkmark.circle")
                    Button(MemoryPhoneCopy.sortTitle, action: sort)
                    Button("Done", action: close)
                } footer: {
                    Text(MemoryPhoneCopy.sortDetail)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Memory")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(phase == .moving || isShowingKey)
        // Review fix: every key shown is a new key (a retry makes another one); the "I saved my
        // recovery key" switch starts off for each.
        .onChange(of: phase) { _, next in
            if case .showKey = next { savedKey = false }
        }
    }

    private var isShowingKey: Bool { if case .showKey = phase { return true } else { return false } }

    @ViewBuilder private var chooseSection: some View {
        Section {
            ForEach(MemoryPhoneCopy.backupChoices, id: \.self) { mode in
                Button { choice = mode } label: {
                    HStack(alignment: .top) {
                        Image(systemName: choice == mode ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(choice == mode ? AsterPalette.accent : AsterPalette.control)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(MemoryPhoneCopy.backupTitle(mode)).foregroundStyle(AsterPalette.ink)
                            Text(MemoryPhoneCopy.backupDetail(mode)).font(.footnote).foregroundStyle(AsterPalette.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .accessibilityAddTraits(choice == mode ? [.isSelected] : [])
            }
        } header: {
            Text("Backup")
        }
        if case .failed(let text) = phase {
            Section { AsterBannerView(channel: .failed, text: text) }
                .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
        }
        Section {
            Button(action: move) {
                Text(MemoryPhoneCopy.migrationMove).frame(maxWidth: .infinity)
            }
            .buttonStyle(AsterPrimaryButtonStyle())
            .listRowBackground(Color.clear)
        }
    }

    @ViewBuilder private func keySection(_ key: String) -> some View {
        Section {
            Text(MemoryPhoneCopy.groupedRecoveryKey(key)).font(.title3.monospaced()).textSelection(.enabled)
            ShareLink(item: key, subject: Text("Aster recovery key")) {
                Label("Save to Files or share", systemImage: "square.and.arrow.down")
            }
            Toggle("I saved my recovery key", isOn: $savedKey)
        } header: {
            Text("Your recovery key")
        } footer: {
            Text(MemoryPhoneCopy.recoveryKeyOnce)
        }
        Section {
            Button(action: keySaved) { Text(MemoryPhoneCopy.migrationMove).frame(maxWidth: .infinity) }
                .buttonStyle(AsterPrimaryButtonStyle())
                .disabled(!savedKey)
                .listRowBackground(Color.clear)
        }
    }
}

/// Optional sort: choose each note's kind and mark notes private (lens-first, never said out loud
/// unasked). Pins live on the item screen (preferences only, at most 3).
struct MemorySortScreen: View {
    @ObservedObject var vault: MemoryVault
    var close: () -> Void
    @State private var message: String?

    var body: some View {
        List {
            Section {
                Text(MemoryPhoneCopy.sortDetail).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if let message {
                Section { AsterBannerView(channel: .failed, text: message) }
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            }
            Section {
                ForEach(vault.records.filter { $0.source == .migrated }) { r in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(MemoryPresentation.displayText(r, revealed: false)).lineLimit(3)
                        Picker("Kind", selection: Binding(get: { r.kind }, set: { k in
                            change { try await vault.setKind(id: r.id, k) }
                        })) {
                            ForEach(MemoryKind.allCases, id: \.self) { Text(MemoryPresentation.kindTitle($0)).tag($0) }
                        }
                        Toggle("Private", isOn: Binding(get: { r.isPrivate }, set: { v in
                            change { try await vault.setPrivate(id: r.id, v, sealWhole: false) }
                        }))
                        .disabled(r.hasSealedSpan)
                    }
                    .padding(.vertical, 2)
                }
            } footer: {
                Text("Notes with a code or number are always private.")
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle(MemoryPhoneCopy.sortTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("Done", action: close) }
    }

    private func change(_ op: @escaping () async throws -> Void) {
        Task {
            do { try await op(); message = nil }
            catch { message = "Couldn\u{2019}t change that. Nothing changed." }
        }
    }
}

/// Binds the migration screen to AppModel and the vault (sheet from the Memory tab).
struct MemoryMigrationView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var vault: MemoryVault
    var close: () -> Void
    @State private var choice: MemoryBackupMode = .iCloudKeychain   // D1: preselected
    @State private var phase: MemoryMigrationPhase = .choose
    @State private var plan = MemoryMigrationPlan()
    @State private var sorting = false

    var body: some View {
        NavigationStack {
            MemoryMigrationScreen(count: plan.records.count, clips: plan.clips.count, choice: $choice, phase: phase,
                                  move: { start() }, keySaved: { run() }, sort: { sorting = true }, close: close)
                .toolbar {
                    if phase != .moving {
                        ToolbarItem(placement: .cancellationAction) { Button(phase == .done ? "Close" : "Not now", action: close) }
                    }
                }
                .navigationDestination(isPresented: $sorting) { MemorySortScreen(vault: vault, close: close) }
        }
        .task {
            if model.isPaired { try? await model.memory.refresh() }
            plan = vault.planMigration(model.legacyNotesForMigration)
        }
    }

    /// Backup first: the recovery key is shown before anything moves.
    private func start() {
        phase = .moving
        Task {
            do {
                let key = try await vault.setBackup(choice)
                if choice == .recoveryKey, let key {
                    phase = .showKey(key)
                    return
                }
                run()
            } catch {
                phase = .failed(MemoryPhoneCopy.migrationFailed(Self.code(error)))
            }
        }
    }

    private func run() {
        phase = .moving
        Task {
            do {
                // AppModel fetches the server notes fresh (a note added meanwhile is not lost) and
                // retries once on `notes_changed`.
                try await model.runMemoryMigration(backup: choice)
                phase = .done
            } catch {
                phase = .failed(MemoryPhoneCopy.migrationFailed(Self.code(error)))
            }
        }
    }

    private static func code(_ error: Error) -> String {
        if case MemoryVaultError.server(let code)? = error as? MemoryVaultError { return code }
        return "failed"
    }
}
