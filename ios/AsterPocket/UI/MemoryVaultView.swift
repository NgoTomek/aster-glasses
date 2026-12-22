// Memory tab on the phone vault (docs/memory/MEMORY_SPEC.md §7.1, §7.3, §7.4, §9, §10;
// BUILD_PLAN §6 M4 item 1). Owner: M4. Shown only when the vault is authoritative
// (`AppModel.vaultAuthoritative`); until then MemoryView shows the 5 server notes, unchanged.
//
// Clean UI_SPEC §6.9 style: one List, sentence-case sections, no sci-fi styling.
// - Count line, search (the vault's ranker, the same one voice uses), Always used (pins, ≤ 3),
//   People, Recent (sealed spans "••••" until opened and tapped), Expired (Keep · Delete),
//   Saved answers ("On Aster's server"), switches, Backup, Export, Forget everything.
// - "Saved" only after the vault committed; Forget hides at once and deletes after the Undo window.
// - D7: nothing here says History is scrubbed.
// Nothing is hardware-verified. Note text is never logged.
//
// Patch M5 (docs/memory-import-m5/SPEC.md rev 2 §3.2, §6; BUILD_PLAN P2, owner U): Add becomes a menu (Photo, File,
// Paste, Type); Waiting, Timetable and Documents sections; origin chips on Recent; the "Backup full" line; Export adds
// documents, schedules, an `.ics` of 16 weeks and, when asked, a zip of the originals. "Saved" only for
// `ImportAccept.accepted`. Import data and actions come from `MemoryImportPage.shared` (wired in Step 6).

import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct MemoryVaultActions {
    var add: (String) async -> MemorySaveOutcome = { _ in .refused(.memoryOff) }
    var search: (String) -> [MemoryRow] = { _ in [] }
    var forget: (UUID) -> Void = { _ in }
    var keepExpired: (UUID) async -> Void = { _ in }
    var deleteExpired: (UUID) async -> Void = { _ in }
    var setEnabled: (Bool) -> Void = { _ in }
    var setSuggestions: (Bool) -> Void = { _ in }
    var export: () -> Void = {}
    var forgetEverything: () -> Void = {}
    var refresh: () async -> Void = {}
    /// Patch M5: hand an Add-menu job to the importer; the binding view shows the result line.
    var submit: (ImportJob) async -> Void = { _ in }
    /// Patch M5: a line the Add menu decided itself (too many, too large, couldn't read the file).
    var notify: (String) -> Void = { _ in }
}

/// A note that names a first name more than one known person shares (§9): the phone asks which.
struct MemoryPersonFixup: Identifiable, Equatable {
    struct Choice: Identifiable, Equatable {
        let id: UUID
        let name: String
    }
    let id: UUID
    let text: String
    let choices: [Choice]
}

struct MemoryVaultScreen<Detail: View, People: View, Answers: View, Backup: View, Imports: View>: View {
    let model: MemoryTabModel
    let headerLine: String
    let location: String
    let limits: [String]
    let stateLine: String?
    let enabled: Bool
    let suggestions: Bool
    let backupValue: String
    var message: String?
    var undo: (text: String, action: () -> Void)?
    var actions = MemoryVaultActions()
    /// A phone restored from the backup is read-only until it is made the main phone (§3.3).
    var readOnly = false
    var makePrimary: () -> Void = {}
    var fixups: [MemoryPersonFixup] = []
    var link: (UUID, UUID) -> Void = { _, _ in }
    /// Review fix: "Leave unlinked" on a "Which person?" row.
    var leaveUnlinked: (UUID) -> Void = { _ in }
    /// Build A: the Voice memos row detail; nil = no row.
    var memosDetail: String? = nil
    /// Patch M5: Photo, File and Paste in the Add menu (`flagMemoryImport`; Type is always there).
    var importsOn = false
    /// Patch M5: documents or schedules exist (Export stays available without notes).
    var hasImports = false
    /// Patch M5: "Backup full · N items only on this phone" (SPEC §2.5), nil when it does not apply.
    var backupFullLine: String? = nil
    @ViewBuilder var detail: (UUID) -> Detail
    @ViewBuilder var person: (MemoryPersonRow) -> People
    @ViewBuilder var answers: () -> Answers
    @ViewBuilder var backup: () -> Backup
    /// Patch M5: Waiting, Timetable and Documents sections (top of the list, hidden while searching).
    @ViewBuilder var imports: () -> Imports

    @State private var query = ""
    @State private var adding = false
    @State private var showLimits = false
    @State private var showPhotos = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFiles = false

    var body: some View {
        List {
            headerSection
            if let stateLine {
                Section { AsterBannerView(channel: .degraded, text: stateLine) }
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            }
            if let message {
                Section { AsterBannerView(channel: .info, text: message) }
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            }
            if let undo {
                Section { MemoryUndoBanner(text: undo.text, action: undo.action) }
            }
            if readOnly {
                Section {
                    Text(MemoryPhoneCopy.readOnlyLine).fixedSize(horizontal: false, vertical: true)
                    Button(MemoryPhoneCopy.makePrimary, action: makePrimary)
                } footer: {
                    Text(MemoryPhoneCopy.makePrimaryDetail)
                }
            }
            if !fixups.isEmpty, query.trimmingCharacters(in: .whitespaces).isEmpty {
                Section {
                    ForEach(fixups) { f in
                        Menu {
                            ForEach(f.choices) { c in Button(c.name) { link(f.id, c.id) } }
                            Divider()
                            Button(MemoryPhoneCopy.leaveUnlinked) { leaveUnlinked(f.id) }
                        } label: {
                            HStack(alignment: .firstTextBaseline) {
                                Text(f.text).lineLimit(2).foregroundStyle(AsterPalette.ink)
                                Spacer(minLength: 12)
                                Text("Choose").font(.footnote).foregroundStyle(AsterPalette.muted)
                                Image(systemName: "chevron.up.chevron.down").font(.footnote).foregroundStyle(AsterPalette.muted)
                                    .accessibilityHidden(true)
                            }
                        }
                        .disabled(readOnly)
                    }
                } header: {
                    Text(MemoryPhoneCopy.whichPersonTitle)
                } footer: {
                    Text(MemoryPhoneCopy.whichPersonFooter)
                }
            }
            if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                searchSection
            } else {
                listSections
            }
            if let memosDetail { MemosRowSection(detail: memosDetail) }
            switchesSection
            dataSection
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Memory")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Search memory")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { addMenu }
        }
        .refreshable { await actions.refresh() }
        .sheet(isPresented: $adding) {
            MemoryEditSheet(title: "Add to memory", initial: "", save: { text in await addFlow(text) })
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: ImportJob.maxImages, matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            Task { await importPhotos(items) }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: MemoryAddLoader.fileTypes, allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result, !urls.isEmpty else { return }
            Task { await importFiles(urls) }
        }
        .sheet(isPresented: $showLimits) {
            MemoryLimitsSheet(location: location, lines: limits, close: { showLimits = false })
        }
    }

    /// Patch M5 (SPEC §3.2): Photo, File, Paste, Type. Type keeps M4's rules; the import items hand a job to the
    /// importer, which refuses honestly when memory is off ("Couldn't save · Memory is off").
    @ViewBuilder private var addMenu: some View {
        let typeOff = !enabled || stateLine != nil || readOnly
        if importsOn, !readOnly {
            Menu {
                Button { showPhotos = true } label: { Label("Photo", systemImage: "photo") }
                Button { showFiles = true } label: { Label("File", systemImage: "doc") }
                PasteButton(supportedContentTypes: MemoryAddLoader.pasteTypes) { providers in
                    Task { await importPasted(providers) }
                }
                Button { adding = true } label: { Label("Type", systemImage: "square.and.pencil") }
                    .disabled(typeOff)
            } label: {
                Label("Add", systemImage: "plus")
            }
        } else {
            Button { adding = true } label: { Label("Add", systemImage: "plus") }
                .disabled(typeOff)
        }
    }

    private func importPhotos(_ items: [PhotosPickerItem]) async {
        var out: [ImportJobItem] = []
        for item in items.prefix(ImportJob.maxImages) {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            if data.count > MemoryImportCopy.maxFileBytes { actions.notify(MemoryImportCopy.pdfTooLarge); return }
            let uti = item.supportedContentTypes.first(where: { $0.conforms(to: .image) })?.identifier ?? UTType.image.identifier
            out.append(ImportJobItem(kind: .image, uti: uti, data: data))
        }
        guard !out.isEmpty else { actions.notify(MemoryImportCopy.couldntSave); return }
        await actions.submit(MemoryAddJobs.job(origin: ImportOrigin.photos, items: out, now: Date(), timeZone: TimeZone.current.identifier))
    }

    private func importFiles(_ urls: [URL]) async {
        do {
            let items = try urls.map(MemoryAddLoader.fileItem)
            if let refusal = MemoryAddJobs.countRefusal(items) { actions.notify(MemoryImportCopy.refusalLine(refusal)); return }
            await actions.submit(MemoryAddJobs.job(origin: MemoryAddJobs.fileOrigin(items), items: items, now: Date(),
                                                   timeZone: TimeZone.current.identifier))
        } catch MemoryAddLoader.Failure.refused(let refusal) {
            actions.notify(MemoryImportCopy.refusalLine(refusal))
        } catch {
            actions.notify(MemoryImportCopy.couldntSave)
        }
    }

    private func importPasted(_ providers: [NSItemProvider]) async {
        var items: [ImportJobItem] = []
        for p in providers {
            if let item = await MemoryAddLoader.pastedItem(p) { items.append(item) }
        }
        guard !items.isEmpty else { actions.notify(MemoryImportCopy.couldntSave); return }
        if let refusal = MemoryAddJobs.countRefusal(items) { actions.notify(MemoryImportCopy.refusalLine(refusal)); return }
        await actions.submit(MemoryAddJobs.job(origin: ImportOrigin.paste, items: items, now: Date(), timeZone: TimeZone.current.identifier))
    }

    @ViewBuilder private var headerSection: some View {
        Section {
            Button { showLimits = true } label: {
                AsterRowLabel(title: headerLine, chevron: true)
            }
            .buttonStyle(.plain)
            Text(model.countLine).font(.callout).foregroundStyle(AsterPalette.muted)
            if let notice = model.capacityNotice {
                Text(notice).font(.footnote).foregroundStyle(AsterPalette.degraded)
            }
        }
    }

    @ViewBuilder private var searchSection: some View {
        let rows = actions.search(query)
        Section("Results") {
            if rows.isEmpty {
                Text("Nothing saved about that").foregroundStyle(AsterPalette.muted)
            }
            ForEach(rows) { rowLink($0) }
        }
    }

    @ViewBuilder private var listSections: some View {
        imports()
        if model.isEmpty, !hasImports {
            Section {
                Text("Ask Aster on your glasses to remember something, or tap + to add it here.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        if !model.pinned.isEmpty {
            Section {
                ForEach(model.pinned) { rowLink($0) }
            } header: {
                Text("Always used")
            } footer: {
                Text("Pinned preferences go into every conversation. Up to \(MemoryLimits.pinned).")
            }
        }
        if !model.people.isEmpty {
            Section("People") {
                ForEach(model.people) { p in
                    NavigationLink { person(p) } label: { Text(p.title) }
                }
            }
        }
        if !model.recent.isEmpty {
            Section("Recent") {
                ForEach(model.recent) { rowLink($0) }
                    .onDelete(perform: readOnly ? nil : { offsets in
                        for i in offsets { actions.forget(model.recent[i].id) }
                    })
            }
        }
        if !model.expired.isEmpty {
            Section {
                ForEach(model.expired) { e in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(e.text).lineLimit(2)
                        HStack {
                            Text(e.deletesIn).font(.footnote).foregroundStyle(AsterPalette.muted)
                            Spacer()
                            Button("Keep") { Task { await actions.keepExpired(e.id) } }
                                .buttonStyle(.borderless)
                                .disabled(readOnly)
                            Button("Delete", role: .destructive) { Task { await actions.deleteExpired(e.id) } }
                                .buttonStyle(.borderless)
                                .foregroundStyle(AsterPalette.failed)
                                .disabled(readOnly)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Expired")
            } footer: {
                Text("Aster no longer uses these. Each is deleted 24 hours after it expired unless you keep it.")
            }
        }
        if let title = model.savedAnswersTitle {
            Section {
                NavigationLink { answers() } label: {
                    AsterRowLabel(title: title, livesIn: MemoryPhoneCopy.savedAnswersLives)
                }
            }
        }
    }

    @ViewBuilder private var switchesSection: some View {
        Section {
            Toggle("Memory", isOn: Binding(get: { enabled }, set: { actions.setEnabled($0) }))
            Toggle(SettingsCopy.memorySuggestionsTitle, isOn: Binding(get: { suggestions }, set: { actions.setSuggestions($0) }))
                .disabled(!enabled)
            NavigationLink { backup() } label: {
                AsterRowLabel(title: SettingsCopy.memoryBackupTitle, value: backupValue)
            }
            if let backupFullLine {
                Text(backupFullLine).font(.footnote).foregroundStyle(AsterPalette.degraded)
            }
        } footer: {
            Text(enabled ? SettingsCopy.memoryOn : SettingsCopy.memoryOff)
        }
    }

    @ViewBuilder private var dataSection: some View {
        Section {
            Button { actions.export() } label: { Label("Export", systemImage: "square.and.arrow.up") }
                .disabled(model.isEmpty && !hasImports)
            Button(MemoryPhoneCopy.forgetAllConfirm, role: .destructive) { actions.forgetEverything() }
                .foregroundStyle(AsterPalette.failed)
                .disabled(readOnly)
        } footer: {
            Text("Export makes a .json and a readable .txt file on this phone. Nothing goes through Aster\u{2019}s server.")
        }
    }

    private func rowLink(_ row: MemoryRow) -> some View {
        NavigationLink { detail(row.id) } label: { MemoryRowLabel(row: row) }
    }

    /// A typed note that conflicts comes back as `.needsUpdateConfirmation`: the binding view asks
    /// "Update this?" (§5.4), so the sheet just closes.
    private func addFlow(_ text: String) async -> String? {
        MemoryPresentation.saveMessage(await actions.add(text))
    }
}

struct MemoryRowLabel: View {
    let row: MemoryRow

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.text).lineLimit(2)
                if let name = row.personName {
                    Text(name).font(.footnote).foregroundStyle(AsterPalette.muted)
                }
                if !row.origin.isEmpty {
                    Text(row.origin).font(.caption2).foregroundStyle(AsterPalette.muted)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .overlay(Capsule().strokeBorder(AsterPalette.muted.opacity(0.4)))
                        .accessibilityLabel("From \(row.origin)")
                }
            }
            Spacer(minLength: 12)
            if row.isPrivate {
                Image(systemName: "lock").font(.footnote).foregroundStyle(AsterPalette.muted)
                    .accessibilityLabel("Private")
            }
            Text(row.dateLabel).font(.footnote).foregroundStyle(AsterPalette.muted)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Add or edit: exactly what the wearer types (≤ 2,000 characters, §2.3). `save` returns a
/// message to show, or nil when done.
struct MemoryEditSheet: View {
    let title: String
    let initial: String
    var save: (String) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var message: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Exact words to save", text: $draft, axis: .vertical)
                        .lineLimit(3...10)
                } footer: {
                    Text(message ?? "Aster stores exactly what you type. Codes and account numbers are hidden from Aster\u{2019}s model.")
                }
            }
            .scrollContentBackground(.hidden)
            .asterScreen()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { return }
                        busy = true
                        Task {
                            let m = await save(text)
                            busy = false
                            if let m { message = m } else { dismiss() }
                        }
                    }
                    .disabled(busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.count > MemoryLimits.typedText)
                }
            }
            .onAppear { draft = initial }
        }
    }
}

// MARK: - Item detail (§7.1)

struct MemoryItemDetailScreen: View {
    @ObservedObject var vault: MemoryVault
    let id: UUID
    var undoWindow: Double
    var history: HistoryStore?
    var onForget: (UUID) -> Void = { _ in }
    /// Review fix: a restored read-only phone shows the note but offers no change (§3.3).
    var readOnly = false
    @Environment(\.dismiss) private var dismiss
    @State private var revealed = false
    @State private var editing = false
    @State private var message: String?
    @State private var confirmForget = false

    var body: some View {
        Group {
            if let r = vault.record(id: id) ?? vault.expired.first(where: { $0.id == id }) {
                content(r)
            } else {
                Text("This note is gone.").foregroundStyle(AsterPalette.muted)
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Note")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func content(_ r: MemoryRecord) -> some View {
        let now = Date()
        let pinnedCount = vault.pinned().count
        let uses = vault.uses(of: r.id)
        return List {
            Section {
                Text(MemoryPresentation.displayText(r, revealed: revealed))
                    .font(.title3)
                    .textSelection(.enabled)
                    .onTapGesture { if r.hasSealedSpan { revealed.toggle() } }
                    .accessibilityHint(r.hasSealedSpan ? (revealed ? "Hides the code" : "Shows the code") : "")
                if r.hasSealedSpan {
                    Button(revealed ? "Hide" : "Show hidden part") { revealed.toggle() }
                        .buttonStyle(.borderless)
                }
                Button("Edit") { editing = true }
                    .disabled(readOnly)
            } footer: {
                Text(readOnly ? MemoryPhoneCopy.readOnlyLine : MemoryPresentation.provenance(r))
            }
            if let message {
                Section { AsterBannerView(channel: .degraded, text: message) }
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            }
            Section {
                Picker("Kind", selection: Binding(get: { r.kind }, set: { k in run { try await vault.setKind(id: r.id, k) } })) {
                    ForEach(MemoryKind.allCases, id: \.self) { Text(MemoryPresentation.kindTitle($0)).tag($0) }
                }
                .disabled(readOnly)
                // Review fix: Private is locked only by a rule seal (a code, an account number); the
                // wearer's own "Hide it all" can be turned off again.
                Toggle("Private", isOn: Binding(get: { r.isPrivate }, set: { v in run { try await vault.setPrivate(id: r.id, v, sealWhole: false) } }))
                    .disabled(readOnly || r.hasSealedSpan)
                Toggle("Hide it all from Aster\u{2019}s model", isOn: Binding(get: { r.sealedSpans.contains { $0.rule == "S-asked" } },
                                                                           set: { v in run { try await vault.setHiddenFromModel(id: r.id, v) } }))
                    .disabled(readOnly)
                if r.kind == .preference {
                    Toggle("Pin", isOn: Binding(get: { r.pinned }, set: { v in
                        if v, let why = MemoryPresentation.pinRefusal(r, pinnedCount: pinnedCount) { message = why; return }
                        run { try await vault.setPinned(id: r.id, v) }
                    }))
                    .disabled(readOnly)
                }
            } footer: {
                Text(r.hasSealedSpan
                     ? "It holds a code or number, so it stays private: shown on the lens, never said out loud unless you ask."
                     : "Private notes go on the lens, not out loud, and Aster never brings them up unasked.")
            }
            Section {
                expiryRow(r, now: now)
                if let place = MemoryPresentation.placeLine(r) { Text(place) }
                if !vault.persons.isEmpty {
                    Picker("About", selection: Binding(get: { r.personId }, set: { pid in run { try await vault.setPerson(id: r.id, personId: pid) } })) {
                        Text("Nobody").tag(UUID?.none)
                        ForEach(vault.persons) { Text($0.name).tag(UUID?.some($0.id)) }
                    }
                    .disabled(readOnly)
                }
                if let used = MemoryPresentation.usedLine(uses.count) {
                    NavigationLink { MemoryUsesScreen(uses: uses, history: history) } label: { Text(used) }
                }
            }
            if !readOnly {
                Section {
                    Button("Forget", role: .destructive) { confirmForget = true }
                        .foregroundStyle(AsterPalette.failed)
                }
            }
        }
        .sheet(isPresented: $editing) {
            MemoryEditSheet(title: "Edit note", initial: r.text) { text in
                do {
                    _ = try await vault.edit(id: r.id, text: text)
                    return nil
                } catch {
                    return "Couldn\u{2019}t change that. Nothing changed."
                }
            }
        }
        .confirmationDialog("Forget this note?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget", role: .destructive) { onForget(r.id); dismiss() }
        } message: {
            Text("You can undo for \(Int(undoWindow)) seconds afterwards.")
        }
    }

    @ViewBuilder private func expiryRow(_ r: MemoryRecord, now: Date) -> some View {
        Toggle("Expires", isOn: Binding(get: { r.expiresAt != nil }, set: { on in
            let date: Date? = on ? Calendar.current.date(byAdding: .day, value: 1, to: now) : nil
            run { try await vault.setExpiry(id: r.id, date) }
        }))
        .disabled(readOnly)
        if let at = r.expiresAt {
            DatePicker("Ends", selection: Binding(get: { at }, set: { d in run { try await vault.setExpiry(id: r.id, d) } }),
                       in: now..., displayedComponents: [.date, .hourAndMinute])
                .disabled(readOnly)
            Text(MemoryPresentation.expiryLine(r, now: now)).font(.footnote).foregroundStyle(AsterPalette.muted)
        }
    }

    private func run(_ op: @escaping () async throws -> Void) {
        Task {
            do {
                try await op()
                message = nil
            } catch {
                message = "Couldn\u{2019}t change that. Nothing changed."
            }
        }
    }
}

/// "Used 3 times ›": when, and the History entry if it still exists (§2.2 UsesLog).
struct MemoryUsesScreen: View {
    let uses: [MemoryUse]
    var history: HistoryStore?

    var body: some View {
        List {
            ForEach(Array(uses.enumerated()), id: \.offset) { _, use in
                if let id = use.conversationId, let record = history?.conversations.first(where: { $0.id == id }) {
                    NavigationLink { HistoryDetailScreen(record: record) } label: { Text(label(use.at)) }
                } else {
                    Text(label(use.at))
                }
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Used")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func label(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .shortened) }
}

/// One person's notes (§9). Names come only from the wearer's words.
struct MemoryPersonScreen<Detail: View>: View {
    let person: MemoryPersonRow
    let rows: [MemoryRow]
    @ViewBuilder var detail: (UUID) -> Detail

    var body: some View {
        List {
            Section {
                ForEach(rows) { row in NavigationLink { detail(row.id) } label: { MemoryRowLabel(row: row) } }
            } footer: {
                Text("Saved from your words only. \(person.name) hasn\u{2019}t agreed to it.")
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle(person.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Binding to the vault

struct MemoryVaultView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var vault: MemoryVault
    @ObservedObject var clips: ClipStore
    @ObservedObject var forgetAll = MemoryForgetAllController.shared
    /// Patch M5: documents, schedules, inbox and backup-refused counts (filled by P5/P1/P3 via Step 6).
    @ObservedObject var importPage = MemoryImportPage.shared
    @State private var message: String?
    @State private var originalsOffer: MemoryExportBundle?
    @State private var pendingForget: (token: UUID, text: String, until: Date)?
    @State private var showForgetAll = false
    @State private var exportFiles: MemoryExportFiles?
    @State private var confirmPlaces: MemoryExportBundle?
    @State private var updateOffer: (proposed: MemoryRecord, conflict: MemoryConflict)?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            screen(now: context.date)
        }
        .task {
            await clips.refresh()
            await vault.commitPendingForgets(undoWindow: model.settings.experience.undoWindow.seconds)
        }
        .sheet(isPresented: $showForgetAll) {
            MemoryForgetEverythingSheet(
                title: MemoryPhoneCopy.forgetAllTitle(notes: vault.records.count + vault.expired.count, people: vault.persons.count,
                                                 answers: clips.unsupported ? 0 : clips.items.count),
                message: MemoryPhoneCopy.forgetAllMessage(backup: vault.backup.mode),
                onConfirm: { alsoHistory in
                    showForgetAll = false
                    startForgetAll(alsoHistory: alsoHistory)
                },
                onCancel: { showForgetAll = false })
        }
        .sheet(item: $exportFiles) { files in
            MemoryShareSheet(items: files.urls, onDone: { files.remove(); exportFiles = nil })
        }
        .confirmationDialog("Include originals?", isPresented: Binding(get: { originalsOffer != nil }, set: { if !$0 { originalsOffer = nil } }),
                            titleVisibility: .visible) {
            Button("Export without originals") { if let b = originalsOffer { Task { await write(b, originals: false) } }; originalsOffer = nil }
            Button("Export with originals") { if let b = originalsOffer { Task { await write(b, originals: true) } }; originalsOffer = nil }
        } message: {
            Text("Originals are your photos and PDFs as you added them, in a .zip.")
        }
        .confirmationDialog(MemoryPhoneCopy.exportPlacesWarning, isPresented: Binding(get: { confirmPlaces != nil }, set: { if !$0 { confirmPlaces = nil } }),
                            titleVisibility: .visible) {
            Button("Export") { if let b = confirmPlaces { share(b) }; confirmPlaces = nil }
        }
        .alert("Update this?", isPresented: Binding(get: { updateOffer != nil }, set: { if !$0 { updateOffer = nil } })) {
            Button("Cancel", role: .cancel) { updateOffer = nil }
            Button("Keep both") {
                // §5.4: Not now keeps the old note and saves the new one beside it.
                guard let offer = updateOffer else { return }
                updateOffer = nil
                Task { message = MemoryPresentation.saveMessage(await vault.commitAsNew(offer.proposed)) }
            }
            Button("Update") {
                guard let offer = updateOffer else { return }
                updateOffer = nil
                let window = model.settings.experience.undoWindow.seconds
                Task {
                    let outcome = await vault.confirmUpdate(proposed: offer.proposed, replacing: offer.conflict.existingId)
                    message = MemoryPresentation.saveMessage(outcome)
                    // The replaced note is deleted once the Undo window has passed (§5.4).
                    try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000) + 200_000_000)
                    await vault.commitPendingForgets(undoWindow: window)
                }
            }
        } message: {
            if let offer = updateOffer {
                Text(MemoryPresentation.updateMessage(offer.conflict, existing: vault.record(id: offer.conflict.existingId)))
            }
        }
    }

    private func screen(now: Date) -> some View {
        let tab = MemoryPresentation.tab(records: vault.records, expired: vault.expired,
                                         persons: vault.persons, clipsCount: clips.unsupported ? nil : clips.items.count, now: now)
        let backup = vault.backup
        return MemoryVaultScreen(
            model: tab,
            headerLine: MemoryPhoneCopy.headerLine(backup: backup.mode),
            location: model.privacyFacts.memoryLocation,
            limits: MemoryPhoneCopy.limits(openAIRetention: AsterPrivacyConfig.openAIRetention, backup: backup.mode),
            stateLine: model.settings.experience.memoryEnabled ? MemoryPresentation.vaultStateLine(vault.state) : nil,
            enabled: model.settings.experience.memoryEnabled,
            suggestions: model.settings.experience.memorySuggestions,
            backupValue: MemoryPhoneCopy.backupStatus(backup, now: now),
            message: forgetAll.result ?? message,
            undo: undoBanner(now: now),
            actions: actions,
            readOnly: vault.readOnly,
            makePrimary: { vault.makePrimary() },
            fixups: fixups,
            link: { id, pid in Task { await run { try await vault.setPerson(id: id, personId: pid) } } },
            leaveUnlinked: { vault.dismissPersonFixup(id: $0) },
            memosDetail: MemosRowSection.detail(memos: vault.memos.count, on: model.settings.experience.voiceMemos),
            importsOn: model.settings.experience.flagMemoryImport,
            hasImports: !importPage.documents.isEmpty || !importPage.schedule.sets.isEmpty,
            backupFullLine: MemoryImportCopy.backupFullLine(refused: importPage.backupRefused),
            detail: { id in
                MemoryItemDetailScreen(vault: vault, id: id, undoWindow: model.settings.experience.undoWindow.seconds,
                                       history: model.history, onForget: { forget($0) }, readOnly: vault.readOnly)
            },
            person: { p in
                MemoryPersonScreen(person: p,
                                   rows: tab.pinned.filter { $0.personName == p.name } + tab.recent.filter { $0.personName == p.name },
                                   detail: { id in
                                       MemoryItemDetailScreen(vault: vault, id: id, undoWindow: model.settings.experience.undoWindow.seconds,
                                                              history: model.history, onForget: { forget($0) }, readOnly: vault.readOnly)
                                   })
            },
            answers: { MemorySavedAnswersView(clips: clips) },
            backup: { MemorySettingsView() },
            imports: {
                MemoryImportSections(page: importPage, now: now, importAvailable: importAvailable, readOnly: vault.readOnly,
                                     facts: { docId in vault.records.filter { $0.linkedDocumentIds.contains(docId) } })
            })
    }

    /// Import can save now: the flag is on, memory is on and the vault is ready (SPEC §3.5 step 1). The importer
    /// checks again; this only decides what the Waiting row offers.
    private var importAvailable: Bool {
        model.settings.experience.flagMemoryImport && model.settings.experience.memoryEnabled && vault.state == .ready && !vault.readOnly
    }

    /// Review fix: the cached vault list (recomputed on a vault change, not every second).
    private var fixups: [MemoryPersonFixup] {
        vault.personFixups.map { item in
            MemoryPersonFixup(id: item.record.id, text: MemoryPresentation.displayText(item.record, revealed: false),
                              choices: item.candidates.map { MemoryPersonFixup.Choice(id: $0.id, name: $0.name) })
        }
    }

    private func undoBanner(now: Date) -> (text: String, action: () -> Void)? {
        if let p = forgetAll.pending, p.until > now {
            return (MemoryPhoneCopy.forgetAllPending(secondsLeft: Int(p.until.timeIntervalSince(now).rounded(.up))), {
                // Review fix: only say "undone" when the vault really undid it. Wipe fixes (fix-up): the controller puts the
                // request back before the vault's Undo runs the import owners' hooks.
                forgetAll.undo(restore: { vault.undoForgetEverything() })
            })
        }
        if let f = pendingForget, f.until > now {
            return ("Forgotten: \(f.text)", {
                if vault.undoForget(f.token) { pendingForget = nil } else { message = "Undo isn\u{2019}t available any more." }
            })
        }
        return nil
    }

    private var actions: MemoryVaultActions {
        MemoryVaultActions(
            add: { text in
                let outcome = await vault.save(MemorySaveRequest(text: text, source: .phoneTyped, surface: .phone))
                if case .needsUpdateConfirmation(let proposed, let conflict) = outcome { updateOffer = (proposed, conflict) }
                return outcome
            },
            search: { query in
                let result = vault.recall(MemoryRecallQuery(text: query))
                return MemoryPresentation.searchRows(hits: result.hits, records: vault.records, persons: vault.persons, now: Date())
            },
            forget: { forget($0) },
            keepExpired: { id in await run { try await vault.keepExpired(id: id) } },
            deleteExpired: { id in await run { try await vault.deleteExpired(id: id) } },
            setEnabled: { model.settings.experience.memoryEnabled = $0 },
            setSuggestions: { model.settings.experience.memorySuggestions = $0 },
            export: { startExport() },
            forgetEverything: { showForgetAll = true },
            refresh: {
                await vault.sync()
                await clips.refresh()
            },
            submit: { job in
                message = MemoryImportCopy.acceptLine(await importPage.actions.submit(job))
            },
            notify: { message = $0 })
    }

    private func forget(_ id: UUID) {
        let text = vault.record(id: id).map { MemoryPresentation.displayText($0, revealed: false) } ?? ""
        guard let pending = vault.forget(id: id) else {
            message = "Couldn\u{2019}t forget that. Nothing changed."
            return
        }
        let window = model.settings.experience.undoWindow.seconds
        pendingForget = (pending.token, text, Date().addingTimeInterval(window))
        Task {
            try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000) + 200_000_000)
            await vault.commitPendingForgets(undoWindow: window)
            if pendingForget?.token == pending.token { pendingForget = nil }
        }
    }

    private func startExport() {
        do {
            let bundle = try vault.export()
            if bundle.includesPlaces { confirmPlaces = bundle } else { share(bundle) }
        } catch {
            message = "Couldn\u{2019}t make the export. Nothing was shared."
        }
    }

    private func share(_ bundle: MemoryExportBundle) {
        // Patch M5: offer the originals zip only when some original is stored.
        if importPage.documents.contains(where: \.originalStored) {
            originalsOffer = bundle
        } else {
            Task { await write(bundle, originals: false) }
        }
    }

    /// The M4 files plus the M5 additions in the same private folder (removed when the share sheet closes).
    private func write(_ bundle: MemoryExportBundle, originals: Bool) async {
        do {
            let base = try MemoryExportFiles.write(bundle)
            do {
                let extra = try await MemoryImportExportWriter.write(page: importPage, into: base.urls[0].deletingLastPathComponent(),
                                                                     originals: originals)
                exportFiles = MemoryExportFiles(urls: base.urls + extra)
            } catch {
                base.remove()
                message = "Couldn\u{2019}t make the export. Nothing was shared."
            }
        } catch {
            message = "Couldn\u{2019}t make the export. Nothing was shared."
        }
    }

    private func startForgetAll(alsoHistory: Bool) {
        let vault = self.vault, clips = self.clips, history = model.history
        // The vault hides everything at once and holds it in RAM for the window (§7.3); if the app
        // dies inside it, the wipe goes ahead at the next unlock. Wipe fixes (fix-up): the controller keeps his request
        // before the vault hides anything (the vault's begin runs the import owners' hooks).
        let opened = forgetAll.begin(alsoHistory: alsoHistory, hide: { vault.beginForgetEverything() }) { alsoHistory in
            var failed: [String] = []
            do { try await vault.forgetEverything() } catch { failed.append("memory") }
            if !clips.unsupported {
                for clip in clips.items {
                    do { try await clips.delete(id: clip.id) } catch { failed.append("saved answers"); break }
                }
            }
            if alsoHistory { history.deleteAll() }
            guard failed.isEmpty else {
                return "Some things couldn\u{2019}t be forgotten (\(failed.joined(separator: ", "))). Try again."
            }
            return MemoryPhoneCopy.forgetAllDone
        }
        guard opened else {
            message = "Couldn\u{2019}t start that. Nothing was forgotten."
            return
        }
    }

    private func run(_ op: () async throws -> Void) async {
        do {
            try await op()
            message = nil
        } catch {
            message = "Couldn\u{2019}t change that. Nothing changed."
        }
    }
}

// MARK: - Forget everything confirm (§7.3)

struct MemoryForgetEverythingSheet: View {
    let title: String
    let message: String
    var onConfirm: (Bool) -> Void
    var onCancel: () -> Void
    @State private var alsoHistory = false
    @State private var armed = false
    @State private var checking = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(title).font(.headline)
                    Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    Toggle(MemoryPhoneCopy.alsoDeleteHistory, isOn: $alsoHistory)
                } footer: {
                    Text(alsoHistory ? MemoryPhoneCopy.alsoDeleteHistoryOn
                                     : MemoryPhoneCopy.alsoDeleteHistoryDetail + MemoryPhoneCopy.alsoDeleteHistoryJournal)
                }
                Section {
                    Button(role: .destructive) {
                        if !armed { armed = true; return }
                        checking = true
                        Task {
                            let ok = await MemoryDeviceAuth.confirm(reason: MemoryPhoneCopy.forgetAllAuthReason)
                            checking = false
                            if ok { onConfirm(alsoHistory) } else { armed = false }
                        }
                    } label: {
                        Text(armed ? MemoryPhoneCopy.forgetAllSecondTap : MemoryPhoneCopy.forgetAllConfirm)
                            .frame(maxWidth: .infinity)
                    }
                    .foregroundStyle(AsterPalette.failed)
                    .disabled(checking)
                }
            }
            .scrollContentBackground(.hidden)
            .asterScreen()
            .navigationTitle(MemoryPhoneCopy.forgetAllConfirm)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) } }
        }
    }
}

#Preview("Memory · vault") {
    let now = Date()
    let r = MemoryRecord(id: UUID(), kind: .fact, text: "Gym locker 108, code 4471", subject: "locker",
                         sealedSpans: [SealedSpan(start: 21, end: 25, rule: "S-code")], isPrivate: true, pinned: false,
                         personId: nil, place: nil, createdAt: now, updatedAt: now, dateUnknown: false,
                         timeZone: TimeZone.current.identifier, expiresAt: nil, source: .voiceAsked, consentSurface: .lens, version: 1)
    return NavigationStack {
        MemoryVaultScreen(model: MemoryPresentation.tab(records: [r], expired: [], persons: [], clipsCount: 2, now: now),
                          headerLine: MemoryPhoneCopy.headerLine(backup: .iCloudKeychain), location: MemoryPhoneCopy.onPhoneWithBackup,
                          limits: MemoryPhoneCopy.limits(openAIRetention: AsterPrivacyConfig.openAIRetention, backup: .iCloudKeychain),
                          stateLine: nil, enabled: true, suggestions: true, backupValue: "On",
                          detail: { _ in EmptyView() }, person: { _ in EmptyView() }, answers: { EmptyView() }, backup: { EmptyView() },
                          imports: { EmptyView() })
    }
}

// MARK: - Patch M5: import sections (SPEC §6 items 2, 4, 5)

/// Waiting, Timetable (active sets, then Replaced with Restore) and Documents (first 5, then "Show all").
struct MemoryImportSections: View {
    @ObservedObject var page: MemoryImportPage
    let now: Date
    let importAvailable: Bool
    var readOnly = false
    let facts: (UUID) -> [MemoryRecord]
    @State private var draining = false

    var body: some View {
        if let line = MemoryImportCopy.waitingLine(count: page.waitingInboxJobs, importAvailable: importAvailable) {
            Section {
                Button {
                    draining = true
                    Task { await page.actions.drainInbox(); draining = false }
                } label: {
                    HStack {
                        Label(line, systemImage: "tray.and.arrow.down").foregroundStyle(AsterPalette.ink)
                        if draining { Spacer(); ProgressView() }
                    }
                }
                .disabled(!importAvailable || draining)
            } footer: {
                Text("Shared to Aster and kept encrypted until Aster reads it.")
            }
        }
        if let dropped = MemoryImportCopy.droppedLine(count: page.droppedInboxJobs) {
            Section {
                Label(dropped, systemImage: "exclamationmark.triangle").foregroundStyle(AsterPalette.ink)
                Button("OK") { page.actions.clearDroppedInbox() }
            }
        }
        let active = page.schedule.activeSets.sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
        let restorable = page.schedule.replacedSets.filter { MemoryImportCopy.canRestore($0, now: now) }
        if !active.isEmpty || !restorable.isEmpty {
            Section("Timetable") {
                ForEach(active) { s in
                    NavigationLink { MemoryTimetableScreen(page: page, setId: s.id, readOnly: readOnly) } label: {
                        setLabel(s)
                    }
                }
                if !restorable.isEmpty {
                    DisclosureGroup("Replaced") {
                        ForEach(restorable) { s in
                            NavigationLink { MemoryTimetableScreen(page: page, setId: s.id, readOnly: readOnly) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(MemoryImportCopy.setTitle(s, entryCount: page.entries(of: s.id).count)).lineLimit(2)
                                    Text(MemoryImportCopy.replacedLine(s)).font(.footnote).foregroundStyle(AsterPalette.muted)
                                }
                            }
                        }
                    }
                }
            }
        }
        let docs = MemoryImportCopy.sortedDocuments(page.documents)
        if !docs.isEmpty {
            Section("Documents") {
                ForEach(docs.prefix(MemoryImportCopy.collapsedDocuments)) { d in
                    NavigationLink { MemoryDocumentScreen(page: page, id: d.id, facts: facts, readOnly: readOnly) } label: {
                        MemoryDocumentRow(document: d, status: page.statusLine(d, now: now), thumb: page.actions.thumb(d.id))
                    }
                }
                if docs.count > MemoryImportCopy.collapsedDocuments {
                    NavigationLink { MemoryDocumentsScreen(page: page, facts: facts, readOnly: readOnly) } label: {
                        Text("Show all (\(docs.count))")
                    }
                }
            }
        }
    }

    private func setLabel(_ s: ScheduleSet) -> some View {
        let entries = page.entries(of: s.id)
        return VStack(alignment: .leading, spacing: 2) {
            Text(MemoryImportCopy.setTitle(s, entryCount: entries.count)).lineLimit(2)
            ForEach(MemoryImportCopy.setNotices(s, entries: entries), id: \.self) { line in
                Text(line).font(.footnote).foregroundStyle(AsterPalette.degraded)
            }
        }
    }
}

// MARK: - Patch M5: reading what the Add menu picked (app-only)

@MainActor
enum MemoryAddLoader {
    enum Failure: Error { case refused(ImportRefusal) }

    static let icsType = UTType("com.apple.ical.ics") ?? UTType(filenameExtension: "ics") ?? .calendarEvent
    static let fileTypes: [UTType] = [.pdf, .image, .plainText, icsType]
    static let pasteTypes: [UTType] = [.image, .url, .plainText]

    /// A security-scoped file read into memory (≤ 25 MB); plaintext is never copied to another file here.
    static func fileItem(_ url: URL) throws -> ImportJobItem {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try? url.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey])
        if let size = values?.fileSize, size > MemoryImportCopy.maxFileBytes { throw Failure.refused(.tooLarge) }
        let type = values?.contentType ?? UTType(filenameExtension: url.pathExtension) ?? .data
        let data = try Data(contentsOf: url)
        if data.count > MemoryImportCopy.maxFileBytes { throw Failure.refused(.tooLarge) }
        let name = url.lastPathComponent
        if type.conforms(to: icsType) || url.pathExtension.lowercased() == "ics" {
            return ImportJobItem(kind: .ical, uti: icsType.identifier, name: name, data: data)
        }
        if type.conforms(to: .pdf) { return ImportJobItem(kind: .pdf, uti: type.identifier, name: name, data: data) }
        if type.conforms(to: .image) { return ImportJobItem(kind: .image, uti: type.identifier, name: name, data: data) }
        if type.conforms(to: .text), let text = String(data: data, encoding: .utf8) {
            return ImportJobItem(kind: .text, uti: type.identifier, name: name, text: text)
        }
        throw Failure.refused(.unsupported)
    }

    /// One pasted item: an image, a link (a feed link goes to the iCal path), or text.
    static func pastedItem(_ p: NSItemProvider) async -> ImportJobItem? {
        if p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            let uti = p.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true } ?? UTType.image.identifier
            guard let data = await loadData(p, uti), data.count <= MemoryImportCopy.maxFileBytes else { return nil }
            return ImportJobItem(kind: .image, uti: uti, data: data)
        }
        if p.canLoadObject(ofClass: URL.self), let url = await loadURL(p), !url.isFileURL {
            return MemoryAddJobs.pastedTextItem(url.absoluteString)
        }
        if p.canLoadObject(ofClass: String.self), let text = await loadString(p) {
            return MemoryAddJobs.pastedTextItem(text)
        }
        return nil
    }

    private static func loadData(_ p: NSItemProvider, _ uti: String) async -> Data? {
        await withCheckedContinuation { c in
            _ = p.loadDataRepresentation(forTypeIdentifier: uti) { data, _ in c.resume(returning: data) }
        }
    }

    private static func loadURL(_ p: NSItemProvider) async -> URL? {
        await withCheckedContinuation { c in
            _ = p.loadObject(ofClass: URL.self) { url, _ in c.resume(returning: url) }
        }
    }

    private static func loadString(_ p: NSItemProvider) async -> String? {
        await withCheckedContinuation { c in
            _ = p.loadObject(ofClass: String.self) { s, _ in c.resume(returning: s) }
        }
    }
}

// MARK: - Patch M5: export additions (SPEC §6 item 7)

@MainActor
enum MemoryImportExportWriter {
    /// Writes `documents[]` + `schedules[]` (JSON), the `.ics` of the next 16 weeks (when the resolver is wired) and,
    /// when asked, the originals as a .zip, into the export's private folder. Returns the new files.
    static func write(page: MemoryImportPage, into dir: URL, originals: Bool, now: Date = Date()) async throws -> [URL] {
        guard !page.documents.isEmpty || !page.schedule.sets.isEmpty else { return [] }
        let names = MemoryImportCopy.exportNames(date: now)
        var urls: [URL] = []
        var texts: [UUID: String] = [:]
        for d in page.documents { if let t = await page.actions.text(d.id) { texts[d.id] = t } }
        let json = dir.appendingPathComponent(names.documents)
        try MemoryImportExport.json(documents: page.documents, texts: texts, snapshot: page.schedule)
            .write(to: json, options: [.completeFileProtection, .atomic])
        urls.append(json)
        if let events = page.actions.exportEvents?(page.schedule, now), !events.isEmpty {
            let ics = dir.appendingPathComponent(names.ics)
            try Data(MemoryICS.build(events: events, stamp: now).utf8).write(to: ics, options: [.completeFileProtection, .atomic])
            urls.append(ics)
        }
        if originals {
            let folder = dir.appendingPathComponent("originals", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.protectionKey: FileProtectionType.complete])
            defer { try? FileManager.default.removeItem(at: folder) }
            var wrote = 0
            for d in page.documents where d.originalStored {
                guard let data = await page.actions.original(d.id) else { continue }
                let file = folder.appendingPathComponent("\(d.id.uuidString).\(fileExtension(d))")
                try data.write(to: file, options: [.completeFileProtection, .atomic])
                wrote += 1
            }
            if wrote > 0 {
                let zip = dir.appendingPathComponent(names.originals)
                try zipFolder(folder, to: zip)
                urls.append(zip)
            }
        }
        return urls
    }

    static func fileExtension(_ d: MemoryDocument) -> String {
        switch (d.kind, d.mime?.lowercased()) {
        case (.pdf, _): return "pdf"
        case (_, "image/png"?): return "png"
        case (_, "image/heic"?): return "heic"
        case (_, "image/jpeg"?), (.image, _): return "jpg"
        case (.ical, _): return "ics"
        case (.text, _): return "txt"
        default: return "bin"
        }
    }

    /// The system zips a folder when it is read for uploading (no third-party code).
    private static func zipFolder(_ folder: URL, to dest: URL) throws {
        var coordError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordError) { zipURL in
            do { try FileManager.default.copyItem(at: zipURL, to: dest) } catch { copyError = error }
        }
        if let e = coordError ?? copyError { throw e }
    }
}
