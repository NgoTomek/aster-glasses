// Patch M5 Memory page: imported documents (docs/memory-import-m5/SPEC.md rev 2 §6 item 4, §8; BUILD_PLAN P2,
// owner U). App-only (SwiftUI, PDFKit).
//
// - `MemoryImportPage` is the page's read model and action set. P5 (import store, importer), P1 (inbox) and P3
//   (resolver) fill it; the Step 6 integrator wires it (see `MemoryImportPage` below). Every default refuses or shows
//   nothing, so an unwired page never says "Saved".
// - Document detail: the original (zoomable image, `PDFView`), "What Aster took from this", the read text
//   (collapsed), the row's one action (Re-read / Unlock), feed links (Import now / Subscribe in Calendar), and Delete
//   with "Also delete what came from it" on by default.
// All wording comes from `MemoryImportCopy`. Nothing here logs titles, text or URLs. Nothing is hardware-verified.

import PDFKit
import SwiftUI
import UIKit

// MARK: - Read model and actions (filled by P5 / P1 / P3 through the integrator)

/// Everything the Memory page reads or asks of the import side. Defaults are honest no-ops.
struct MemoryImportActions {
    /// `MemoryImporter.submit` (P5). Default: the Step 0 stub's refusal.
    var submit: (ImportJob) async -> ImportAccept = { _ in .refused(.memoryOff) }
    /// `InboxDrain.drain(reason: .manual)` (P1), for "Read now" on the Waiting row.
    var drainInbox: () async -> Void = {}
    /// Review fix: the wearer dismissed "N shared items couldn't be opened".
    var clearDroppedInbox: () -> Void = {}
    /// The local thumbnail JPEG of a document (≤ 3 KB), nil = show the kind icon.
    var thumb: (UUID) -> Data? = { _ in nil }
    /// The decrypted original (from `MemoryDocStore`), held in memory only. nil = not stored.
    var original: (UUID) async -> Data? = { _ in nil }
    /// The read text of a document (its text parts joined, sealed spans already applied by P5). nil = none.
    var text: (UUID) async -> String? = { _ in nil }
    /// Re-read a failed / unreadable / partial document (SPEC §3.5). Returns false when it could not start.
    var reread: (UUID) async -> Bool = { _ in false }
    /// Unlock a locked PDF with the wearer's password, then read it (SPEC §4.3). false = the password did not open it.
    var unlock: (UUID, String) async -> Bool = { _, _ in false }
    /// Fetch a feed link once and import the snapshot (SPEC §3.4 "Import now").
    var importFeedNow: (UUID) async -> Bool = { _ in false }
    /// Delete a document; `alsoDerived` also deletes its facts and schedule set (on by default, SPEC §6 item 4).
    var deleteDocument: (UUID, Bool) async -> Bool = { _, _ in false }

    // Schedule writes (P5 owns the store; the values come from `MemoryScheduleEdits`).
    var saveSet: (ScheduleSet) async -> Bool = { _ in false }
    /// Replace these entries (matched by id) inside the set.
    var saveEntries: (UUID, [ScheduleEntry]) async -> Bool = { _, _ in false }
    var deleteEntry: (UUID, UUID) async -> Bool = { _, _ in false }
    var deleteSet: (UUID) async -> Bool = { _ in false }
    var restoreSet: (UUID) async -> Bool = { _ in false }
    var rereadSet: (UUID) async -> Bool = { _ in false }

    /// P3's `ScheduleResolver.week` for the week starting on the given Monday (set's zone), mapped to grid items.
    /// nil = not wired: the timetable shows the stored weekly pattern and says weeks are not applied.
    var week: ((ScheduleSnapshot, UUID, Date) -> [MemoryWeekItem])? = nil
    /// Occurrences of the active sets from `start` for `MemoryImportCopy.exportWeeks` weeks, for the `.ics` export.
    /// nil = not wired: the export has no `.ics`.
    var exportEvents: ((ScheduleSnapshot, Date) -> [MemoryICSEvent])? = nil
}

/// The Memory page's import model. One shared instance, like `MemoryForgetAllController.shared`; the Step 6
/// integrator assigns `actions` and keeps the published values current from the import store and the inbox.
@MainActor
final class MemoryImportPage: ObservableObject {
    static let shared = MemoryImportPage()

    /// Live documents (import store).
    @Published var documents: [MemoryDocument] = []
    /// Active and replaced schedule sets with their entries (`ScheduleStoreReading.scheduleSnapshot`).
    @Published var schedule: ScheduleSnapshot = .empty
    /// Inbox jobs committed by the Share Extension and not yet drained (SPEC §3.1).
    @Published var waitingInboxJobs = 0
    /// Review fix: shared jobs the inbox deleted unsaved (older key, corrupt, refused for good) since last dismissed.
    @Published var droppedInboxJobs = 0
    /// Rows refused by the backup with `409 memory_full` (both stores, SPEC §2.5).
    @Published var backupRefused = 0
    var actions = MemoryImportActions()

    init() {}

    func document(id: UUID) -> MemoryDocument? { documents.first { $0.id == id } }
    func set(id: UUID) -> ScheduleSet? { schedule.sets.first { $0.id == id } }
    func entries(of setId: UUID) -> [ScheduleEntry] { schedule.entries[setId] ?? [] }

    func statusLine(_ d: MemoryDocument, now: Date) -> String {
        let owner = d.scheduleSetId.flatMap { self.set(id: $0) }
        return MemoryImportCopy.documentStatus(d, entryCount: d.scheduleSetId.map { self.entries(of: $0).count }, setKind: owner?.kind, now: now)
    }
}

// MARK: - Document rows

struct MemoryDocumentRow: View {
    let document: MemoryDocument
    let status: String
    let thumb: Data?

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            MemoryDocumentThumb(kind: document.kind, jpeg: thumb)
            VStack(alignment: .leading, spacing: 2) {
                Text(MemoryImportCopy.documentTitle(document)).lineLimit(2)
                Text([MemoryImportCopy.kindTitle(document.kind), MemoryImportCopy.importChip(document.importOrigin),
                      DayLabel.memoryLabel(for: document.createdAt, now: Date())].joined(separator: " \u{00B7} "))
                    .font(.footnote).foregroundStyle(AsterPalette.muted)
                Text(status).font(.footnote)
                    .foregroundStyle(MemoryDocumentRow.isProblem(document.status) ? AsterPalette.degraded : AsterPalette.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }

    static func isProblem(_ s: DocStatus) -> Bool {
        switch s {
        case .failed, .unreadable, .locked, .needsSignIn, .partial: return true
        default: return false
        }
    }
}

struct MemoryDocumentThumb: View {
    let kind: DocKind
    let jpeg: Data?

    var body: some View {
        Group {
            if let jpeg, let image = UIImage(data: jpeg) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: MemoryDocumentThumb.symbol(kind)).font(.title3).foregroundStyle(AsterPalette.muted)
            }
        }
        .frame(width: 44, height: 44)
        .background(AsterPalette.muted.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityHidden(true)
    }

    static func symbol(_ k: DocKind) -> String {
        switch k {
        case .image: return "photo"
        case .pdf: return "doc.richtext"
        case .text: return "doc.text"
        case .url: return "link"
        case .ical: return "calendar"
        case .unknown: return "questionmark.square.dashed"
        }
    }
}

/// Every document, newest first (the Memory page shows the first 5).
struct MemoryDocumentsScreen: View {
    @ObservedObject var page: MemoryImportPage
    let facts: (UUID) -> [MemoryRecord]
    var readOnly = false

    var body: some View {
        List {
            ForEach(MemoryImportCopy.sortedDocuments(page.documents)) { d in
                NavigationLink {
                    MemoryDocumentScreen(page: page, id: d.id, facts: facts, readOnly: readOnly)
                } label: {
                    MemoryDocumentRow(document: d, status: page.statusLine(d, now: Date()), thumb: page.actions.thumb(d.id))
                }
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Documents")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Document detail (SPEC §6 item 4)

struct MemoryDocumentScreen: View {
    @ObservedObject var page: MemoryImportPage
    let id: UUID
    /// The vault's live facts whose `documentId` is this document.
    let facts: (UUID) -> [MemoryRecord]
    var readOnly = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var original: Data?
    @State private var loadedOriginal = false
    @State private var text: String?
    @State private var showText = false
    @State private var message: String?
    @State private var busy = false
    @State private var confirmDelete = false
    @State private var alsoDerived = true
    @State private var password = ""

    var body: some View {
        Group {
            if let d = page.document(id: id) {
                content(d)
            } else {
                Text("This document is gone.").foregroundStyle(AsterPalette.muted)
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Document")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: id) {
            original = await page.actions.original(id)
            loadedOriginal = true
            text = await page.actions.text(id)
        }
    }

    private func content(_ d: MemoryDocument) -> some View {
        let now = Date()
        let status = page.statusLine(d, now: now)
        let derived = facts(d.id)
        let set = d.scheduleSetId.flatMap { page.set(id: $0) }
        return List {
            Section {
                Text(MemoryImportCopy.documentTitle(d)).font(.title3)
                Text(status).foregroundStyle(MemoryDocumentRow.isProblem(d.status) ? AsterPalette.degraded : AsterPalette.muted)
                if let summary = d.summary, !summary.isEmpty { Text(summary).font(.callout) }
            } footer: {
                Text([MemoryImportCopy.kindTitle(d.kind), MemoryImportCopy.provenance(importOrigin: d.importOrigin),
                      d.createdAt.formatted(date: .abbreviated, time: .shortened)].joined(separator: " \u{00B7} "))
            }
            if let message {
                Section { AsterBannerView(channel: .degraded, text: message) }
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            }
            actionSection(d, now: now)
            originalSection(d)
            Section("What Aster took from this") {
                if let set {
                    NavigationLink {
                        MemoryTimetableScreen(page: page, setId: set.id, readOnly: readOnly)
                    } label: {
                        Text(MemoryImportCopy.setTitle(set, entryCount: page.entries(of: set.id).count)).lineLimit(2)
                    }
                }
                ForEach(derived) { r in
                    Text(MemoryPresentation.displayText(r, revealed: false)).lineLimit(3)
                }
                if set == nil, derived.isEmpty {
                    Text(d.status == .reading ? MemoryImportCopy.reading : "Nothing yet")
                        .foregroundStyle(AsterPalette.muted)
                }
            }
            if let text, !text.isEmpty {
                Section {
                    DisclosureGroup("Read text", isExpanded: $showText) {
                        Text(text).font(.footnote).textSelection(.enabled)
                    }
                } footer: {
                    Text("Read on this phone. It isn\u{2019}t sent to Aster\u{2019}s server.")
                }
            }
            if !readOnly {
                Section {
                    Toggle("Also delete what came from it", isOn: $alsoDerived)
                    Button("Delete", role: .destructive) { confirmDelete = true }
                        .foregroundStyle(AsterPalette.failed)
                        .disabled(busy)
                } footer: {
                    Text(alsoDerived ? "Its facts and timetable are deleted too." : "Its facts and timetable stay in memory.")
                }
            }
        }
        .confirmationDialog("Delete this document?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                run { await page.actions.deleteDocument(d.id, alsoDerived) } done: { dismiss() }
            }
        }
    }

    @ViewBuilder private func actionSection(_ d: MemoryDocument, now: Date) -> some View {
        let action = MemoryImportCopy.documentAction(d, now: now)
        let feed = MemoryImportCopy.isFeedLink(d.url)
        if !readOnly, action != .none || feed {
            Section {
                switch action {
                case .reread:
                    Button("Re-read") { run { await page.actions.reread(d.id) } }.disabled(busy)
                case .unlock:
                    SecureField("PDF password", text: $password)
                        .textContentType(.password)
                    Button("Unlock") {
                        let pw = password
                        run(failure: "That password didn\u{2019}t open it. Nothing changed.") { await page.actions.unlock(d.id, pw) } done: { password = "" }
                    }
                    .disabled(busy || password.isEmpty)
                case .none:
                    EmptyView()
                }
                if feed, let url = d.url {
                    Button("Import now") { run { await page.actions.importFeedNow(d.id) } }.disabled(busy)
                    Button("Subscribe in Calendar") {
                        if let u = URL(string: MemoryImportCopy.subscribeURL(url)) { openURL(u) }
                    }
                }
            } footer: {
                if action == .unlock { Text("The password stays on this phone.") }
            }
        }
    }

    @ViewBuilder private func originalSection(_ d: MemoryDocument) -> some View {
        if d.kind == .image || d.kind == .pdf {
            Section("Original") {
                if let original {
                    if d.kind == .pdf {
                        MemoryPDFView(data: original).frame(height: 420)
                    } else if let image = UIImage(data: original) {
                        MemoryZoomableImage(image: image).frame(height: 360)
                    }
                } else if loadedOriginal {
                    Text(d.originalStored ? "Couldn\u{2019}t open the original." : MemoryImportCopy.originalRemoved)
                        .foregroundStyle(AsterPalette.muted)
                } else {
                    ProgressView()
                }
            }
        }
    }

    private func run(failure: String = "Couldn\u{2019}t do that. Nothing changed.", _ op: @escaping () async -> Bool,
                     done: @escaping () -> Void = {}) {
        busy = true
        Task {
            let ok = await op()
            busy = false
            message = ok ? nil : failure
            if ok { done() }
        }
    }
}

// MARK: - Original viewers

/// `PDFView` for a document held in memory (never written to disk here).
struct MemoryPDFView: UIViewRepresentable {
    let data: Data

    func makeUIView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.document = PDFDocument(data: data)
        return v
    }

    func updateUIView(_ v: PDFView, context: Context) {}
}

/// A pinch-to-zoom image.
struct MemoryZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 5
        scroll.bouncesZoom = true
        scroll.delegate = context.coordinator
        let iv = UIImageView(image: image)
        iv.contentMode = .scaleAspectFit
        iv.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(iv)
        NSLayoutConstraint.activate([
            iv.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            iv.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            iv.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            iv.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            iv.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            iv.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
        ])
        context.coordinator.imageView = iv
        return scroll
    }

    func updateUIView(_ v: UIScrollView, context: Context) {}

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    }
}
