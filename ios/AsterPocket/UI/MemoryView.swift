// Saved notes (UI_SPEC §6.9; LENS_EXPERIENCE.md §11.4, §5.8, §10.3, T6). Owner: U (UI);
// MemoryStore is unchanged this round (no memory redesign). Pushed from Home. Count line
// "2 of 5 · on Aster's server".
//
// - The list shows the EXACT stored text (T6). "Saved notes on Aster's server" links to the
//   generated privacy fact; nothing here says "on this phone".
// - Forget has an Undo for the Undo-window setting (8 / 15 / 30 s). The server can restore
//   only the latest deletion (D2), so an older Undo says so instead of pretending.
// - "Saved" is never shown before the store returned success. No automatic retries.
// - "+ Add" saves exactly what the wearer typed. There is no edit on the server, so the
//   detail offers Forget, not Edit (reported as a deviation).
// - Memory v2 (docs/memory/BUILD_PLAN.md §6 M4, owner M4): `MemoryView` shows the phone vault
//   (MemoryVaultView) once it is authoritative (both flags on AND migration done). Until then this
//   5-note list keeps working unchanged; with the switch-over flag on it carries one banner that
//   opens the migration screen (MemoryMigrationView). S0 copy: "Deleted from Aster's server within
//   a minute" (true once the founder deploys S0).

import SwiftUI

struct MemoryUndo: Equatable {
    let id: String
    let fact: String
    let until: Date
}

struct MemoryActions {
    var refresh: () async -> Void = {}
    var add: (String) async -> Void = { _ in }
    var forget: (MemoryItem) async -> Void = { _ in }
    var undo: (MemoryUndo) async -> Void = { _ in }
    var setEnabled: (Bool) -> Void = { _ in }
    var deleteAll: () async -> Void = {}
    /// Unpaired: open the pairing panel.
    var pair: () -> Void = {}
    /// Memory v2 switch-over: open the migration screen.
    var migrate: () -> Void = {}
}

/// The one switch-over banner on the 5-note list (MEMORY_SPEC §7.2, §12 steps 7-8).
struct MemoryMigrationBanner: Equatable {
    let text: String
    var detail: String?
    let actionTitle: String
    /// true: the action pairs again; false: it opens the migration screen.
    var pairs = false
}

struct MemoryScreen: View {
    let items: [MemoryItem]
    let limit: Int
    let enabled: Bool
    /// Notes live on Aster's server: without a pairing nothing can be added or listed.
    var paired = true
    /// Unpaired, but this phone was paired before (the pairing was revoked or unused for 30 days) or
    /// notes were already listed: never "Nothing saved yet" then, which could be false.
    var repairNeeded = false
    let memoryLocation: String
    let message: String?
    let undo: MemoryUndo?
    var now = Date()
    var migration: MemoryMigrationBanner? = nil
    /// Build A: the Voice memos row detail ("2 memos"); nil = no row (memos off and none stored).
    var memosDetail: String? = nil
    var actions = MemoryActions()

    @State private var adding = false
    @State private var draft = ""
    @State private var confirmDeleteAll = false
    @State private var showLocation = false

    var body: some View {
        List {
            if paired { pairedContent } else { unpairedContent }
            if let memosDetail { MemosRowSection(detail: memosDetail) }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Saved notes")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Unpaired: no + at all (nothing can be added), instead of a disabled one.
            if paired {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { adding = true } label: { Label("Add", systemImage: "plus") }
                        .disabled(!enabled || items.count >= limit)
                }
            }
        }
        .refreshable { await actions.refresh() }
        .alert("Add a saved note", isPresented: $adding) {
            TextField("Exact words to save", text: $draft)
            Button("Save") {
                let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                draft = ""
                if !text.isEmpty { Task { await actions.add(text) } }
            }
            Button("Cancel", role: .cancel) { draft = "" }
        } message: {
            Text("Aster stores exactly what you type.")
        }
        .confirmationDialog("Forget all \(items.count) notes?", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
            Button("Forget all (\(items.count))", role: .destructive) { Task { await actions.deleteAll() } }
        } message: {
            Text(MemoryPhoneCopy.legacyDeleted + ". Only the last one can be undone.")
        }
        .sheet(isPresented: $showLocation) {
            NavigationStack {
                ScrollView {
                    Text(memoryLocation + ". Relevant notes are sent to OpenAI as context when Aster uses them.")
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                }
                .navigationTitle("Where saved notes live")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { showLocation = false } }
                .asterScreen()
            }
            .presentationDetents([.fraction(0.35), .large])
        }
    }

    /// One clear state while unpaired: what Memory is (or that the pairing ended), and the one
    /// action that unlocks it.
    @ViewBuilder private var unpairedContent: some View {
        Section {
            VStack(alignment: .leading, spacing: 14) {
                if repairNeeded {
                    Label("Pair again to see your notes", systemImage: "bookmark")
                        .font(.headline)
                    Text("This phone's pairing ended, so it can't show your notes. Saved notes stay on Aster's server, not on this phone. Pair again on your glasses to see them.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Pair again", action: actions.pair)
                        .buttonStyle(AsterPrimaryButtonStyle())
                } else {
                    Label("Nothing saved yet", systemImage: "bookmark")
                        .font(.headline)
                    Text("Aster can remember up to \(limit) things you ask it to, like a locker number or a door code. Pair on your glasses to start.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Pair glasses", action: actions.pair)
                        .buttonStyle(AsterPrimaryButtonStyle())
                }
                // An explicit style: a default-style button would make the whole Form row one
                // button (tapping anywhere in the row would open this sheet, not Pair).
                Button { showLocation = true } label: {
                    Label("Where saved notes live", systemImage: "server.rack").font(.footnote)
                }
                .buttonStyle(.borderless)
                .frame(minHeight: 44)
            }
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder private var pairedContent: some View {
            if let migration {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(migration.text, systemImage: "iphone").font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                        if let detail = migration.detail {
                            Text(detail).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                        Button(migration.actionTitle, action: migration.pairs ? actions.pair : actions.migrate)
                            .buttonStyle(AsterPrimaryButtonStyle())
                    }
                    .padding(.vertical, 6)
                }
            }
            Section {
                Button { showLocation = true } label: {
                    HStack {
                        Label("Saved notes on Aster's server", systemImage: "server.rack")
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote).foregroundStyle(AsterPalette.muted)
                    }
                }
                .foregroundStyle(AsterPalette.ink)
                Text(countLine).font(.callout).foregroundStyle(AsterPalette.muted)
            }
            if let message {
                Section { AsterBannerView(channel: .failed, text: message) }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
            }
            if let undo, undo.until > now {
                Section {
                    HStack {
                        Label("Forgotten: \(undo.fact)", systemImage: "checkmark.circle").lineLimit(2)
                        Spacer()
                        Button("Undo") { Task { await actions.undo(undo) } }.font(.callout.weight(.semibold))
                    }
                }
            }
            Section {
                ForEach(items) { item in
                    NavigationLink {
                        MemoryDetailScreen(item: item, now: now, onForget: { await actions.forget(item) })
                    } label: {
                        HStack(alignment: .firstTextBaseline) {
                            Text(item.fact).lineLimit(2)
                            Spacer(minLength: 12)
                            Text(DayLabel.memoryLabel(for: item.savedAt, now: now)).font(.footnote)
                                .foregroundStyle(AsterPalette.muted)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .onDelete { offsets in
                    let targets = offsets.map { items[$0] }
                    Task { for t in targets { await actions.forget(t) } }
                }
            }
            Section {
                Toggle("Saved notes", isOn: Binding(get: { enabled }, set: { actions.setEnabled($0) }))
            } footer: {
                Text(enabled ? "Aster can offer to remember things and recall them. Nothing is saved unless you see the exact words and accept."
                             : "Saved notes are off: Aster can't save, recall or forget notes in conversations. Your saved notes stay until you forget them.")
            }
            if !items.isEmpty {
                Section {
                    ShareLink(item: exportText) { Label("Export", systemImage: "square.and.arrow.up") }
                    Button("Delete all (\(items.count))", role: .destructive) { confirmDeleteAll = true }
                        .foregroundStyle(AsterPalette.failed)
                }
            }
    }

    /// "2 of 5 · on Aster's server" (UI_SPEC §6.9).
    private var countLine: String { "\(items.count) of \(limit) \u{00B7} on Aster's server" }

    private var exportText: String {
        items.map { "\u{2022} \($0.fact)" }.joined(separator: "\n")
    }
}

struct MemoryDetailScreen: View {
    let item: MemoryItem
    var now = Date()
    var onForget: () async -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var confirm = false

    var body: some View {
        List {
            Section {
                Text(item.fact).font(.title3).textSelection(.enabled)
            } footer: {
                Text(item.savedAt == nil ? "Saved earlier" : "Saved \(DayLabel.memoryLabel(for: item.savedAt, now: now))")
            }
            Section {
                Button("Forget", role: .destructive) { confirm = true }
                    .foregroundStyle(AsterPalette.failed)
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Note")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Forget this note?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Forget", role: .destructive) { Task { await onForget(); dismiss() } }
        } message: {
            Text("You can undo for a few seconds afterwards.")
        }
    }
}

/// The Memory destination: the phone vault once it is authoritative, else the 5 server notes.
struct MemoryView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var memory: MemoryStore
    var openPairing: () -> Void = {}

    var body: some View {
        MemoryRouteView(memory: memory, vault: model.vault, openPairing: openPairing)
    }
}

/// Build A: Memory › Voice memos (pushes `HomeRoute.memos` in Home's navigation stack).
struct MemosRowSection: View {
    let detail: String

    /// The row shows while Voice memos is on, or while memos are stored (they stay reachable).
    static func detail(memos: Int, on: Bool) -> String? {
        on || memos > 0 ? MemoPhoneCopy.rowDetail(count: memos) : nil
    }

    var body: some View {
        Section {
            NavigationLink(value: HomeRoute.memos) {
                AsterRowLabel(title: MemoPhoneCopy.listTitle, value: detail)
            }
        }
    }
}

private struct MemoryRouteView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var memory: MemoryStore
    @ObservedObject var vault: MemoryVault
    var openPairing: () -> Void

    var body: some View {
        if model.vaultAuthoritative {
            MemoryVaultView(vault: vault, clips: model.clips)
        } else {
            LegacyMemoryView(memory: memory, vault: vault, openPairing: openPairing)
        }
    }
}

/// Restore on another phone (§3.3): the typed recovery key opens the encrypted backup. The phone
/// is then read-only until it is made the main phone (Memory tab). Nothing is hardware-verified.
struct MemoryRestoreView: View {
    @EnvironmentObject private var model: AppModel
    var close: () -> Void
    @State private var key = ""
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Recovery key", text: $key)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                } footer: {
                    Text(message ?? MemoryPhoneCopy.restoreKeyFooter)
                }
                Section {
                    Text(MemoryPhoneCopy.restoreNotTested).font(.footnote).foregroundStyle(AsterPalette.muted)
                }
            }
            .scrollContentBackground(.hidden)
            .asterScreen()
            .navigationTitle(MemoryPhoneCopy.restoreTitle)
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(busy)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close).disabled(busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(MemoryPhoneCopy.restoreAction) { restore() }
                        .disabled(busy || key.filter { $0.isLetter || $0.isNumber }.count < 26)
                }
            }
        }
    }

    private func restore() {
        busy = true
        Task {
            do {
                _ = try await model.restoreMemory(recoveryKey: key)
                busy = false
                close()
            } catch {
                busy = false
                let code: String
                if case MemoryVaultError.decryptFailed? = error as? MemoryVaultError { code = "decryptFailed" } else { code = "failed" }
                message = MemoryPhoneCopy.restoreFailed(code)
            }
        }
    }
}

/// Binds MemoryScreen to MemoryStore (the 5-note path, unchanged until migration completes).
struct LegacyMemoryView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var memory: MemoryStore
    @ObservedObject var vault: MemoryVault
    var openPairing: () -> Void = {}
    @State private var message: String?
    @State private var undo: MemoryUndo?
    @State private var migrating = false
    @State private var restoring = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            MemoryScreen(items: memory.items, limit: memory.limit, enabled: model.settings.experience.memoryEnabled,
                         paired: model.isPaired, repairNeeded: model.needsRepair || !memory.items.isEmpty,
                         memoryLocation: model.privacyFacts.memoryLocation, message: message,
                         undo: undo, now: context.date, migration: migrationBanner,
                         memosDetail: MemosRowSection.detail(memos: vault.memos.count,
                                                             on: model.settings.experience.voiceMemos),
                         actions: actions)
        }
        .task { await refresh() }
        .sheet(isPresented: $migrating) {
            MemoryMigrationView(vault: vault, close: { migrating = false })
                .environmentObject(model)
        }
        .sheet(isPresented: $restoring) {
            MemoryRestoreView(close: { restoring = false })
                .environmentObject(model)
        }
    }

    /// The switch-over banner (S4c, `flagMemoryV2`): only when the vault is ready to take the notes.
    private var migrationBanner: MemoryMigrationBanner? {
        guard model.memoryMigrationAvailable, model.settings.experience.memoryEnabled else { return nil }
        if !model.isPaired || vault.migration == .needsPairing {
            return MemoryMigrationBanner(text: MemoryPhoneCopy.migrationNeedsPairing, actionTitle: "Pair again", pairs: true)
        }
        if vault.restoreAvailable {
            return MemoryMigrationBanner(text: MemoryPhoneCopy.restoreBanner, detail: MemoryPhoneCopy.restoreBannerDetail,
                                         actionTitle: MemoryPhoneCopy.restoreAction)
        }
        if case .failed(let code) = vault.migration {
            return MemoryMigrationBanner(text: MemoryPhoneCopy.migrationFailed(code), actionTitle: "Try again")
        }
        switch vault.state {
        case .ready:
            return MemoryMigrationBanner(text: MemoryPhoneCopy.migrationBanner, detail: MemoryPhoneCopy.migrationBannerDetail,
                                         actionTitle: MemoryPhoneCopy.migrationMove)
        case .off, .locked, .failed:
            return nil
        }
    }

    private var actions: MemoryActions {
        MemoryActions(
            refresh: { await refresh() },
            add: { text in await run { _ = try await memory.save(fact: text) } },
            forget: { item in
                await run {
                    try await memory.forget(id: item.id)
                    undo = MemoryUndo(id: item.id, fact: item.fact,
                                      until: Date().addingTimeInterval(model.settings.experience.undoWindow.seconds))
                }
            },
            undo: { u in
                await run {
                    try await memory.restore(id: u.id)
                    undo = nil
                }
            },
            setEnabled: { model.settings.experience.memoryEnabled = $0 },
            deleteAll: {
                var last: MemoryItem?
                for item in memory.items {
                    await run { try await memory.forget(id: item.id) }
                    if message != nil { break }
                    last = item
                }
                // The server restores only the latest deletion (D2): that one gets the Undo.
                if let last {
                    undo = MemoryUndo(id: last.id, fact: last.fact,
                                      until: Date().addingTimeInterval(model.settings.experience.undoWindow.seconds))
                }
            },
            pair: openPairing,
            migrate: { if vault.restoreAvailable { restoring = true } else { migrating = true } })
    }

    /// Memory off is the wearer's choice, and an unpaired phone has nothing to list: neither is
    /// an error, so neither shows a red banner.
    private func refresh() async {
        guard model.settings.experience.memoryEnabled, model.isPaired else {
            message = nil
            return
        }
        await run { try await memory.refresh() }
    }

    private func run(_ op: () async throws -> Void) async {
        do {
            try await op()
            message = nil
        } catch let e as MemoryStoreError {
            switch e {
            case .memoryOff: message = "Saved notes are off. Turn them on to change notes."
            case .full(let limit): message = "Saved notes are full (\(limit) notes). Forget one first."
            case .api(let code):
                switch code {
                case "undo_unavailable": message = "Undo isn't available for that note any more."
                case "device_required", "assistant_pair_required", "not_paired":
                    message = "Pair again to see your notes."
                default: message = "Couldn't reach Aster's server. Nothing changed."
                }
            }
        } catch let e as AsterAPIError where AsterAPI.repairCodes.contains(e.code) {
            message = "Pair again to see your notes."
        } catch {
            message = "Couldn't reach Aster's server. Nothing changed."
        }
    }
}

#Preview("Memory") {
    NavigationStack {
        MemoryScreen(items: PreviewData.memory, limit: 5, enabled: true,
                     memoryLocation: AsterPrivacyConfig.memoryLocation, message: nil,
                     undo: MemoryUndo(id: "m9", fact: "Gate code 4471", until: Date().addingTimeInterval(8)))
    }
}

#Preview("Memory · pairing ended") {
    NavigationStack {
        MemoryScreen(items: [], limit: 5, enabled: true, paired: false, repairNeeded: true,
                     memoryLocation: AsterPrivacyConfig.memoryLocation, message: nil, undo: nil)
    }
}

#Preview("Memory · off, error") {
    NavigationStack {
        MemoryScreen(items: [], limit: 5, enabled: false, memoryLocation: AsterPrivacyConfig.memoryLocation,
                     message: "Couldn't reach Aster's server. Nothing changed.", undo: nil)
    }
}
