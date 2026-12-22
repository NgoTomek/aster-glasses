// Voice memos on the phone (Build A, docs/BUILD_A_PLAN.md §5 U item 3). Owner: U.
//
// Memory › Voice memos: the list (title, date, duration, to-do count), newest first as the vault
// keeps them, and the detail (summary, to-dos, the transcript behind a disclosure, Delete with a
// confirmation). Memos are recorded on the glasses (lens Record or "Aster, record"; owner M) and
// stored encrypted in the memory vault; the phone only reads and deletes them. Words come from
// `MemoPhoneCopy`. Transcript text is never logged. Nothing here is hardware-verified.
// Build B (O): an iOS 26 section offers the on-device speech model (`MemoLocalTranscriber`).

import SwiftUI

struct MemosScreen<Detail: View>: View {
    let rows: [MemoListRow]
    var message: String?
    /// Build B (O): the on-device transcription asset row (iOS 26 only), below the list.
    var localTranscription: AnyView?
    @ViewBuilder var detail: (String) -> Detail

    var body: some View {
        List {
            if let message {
                Section { AsterBannerView(channel: .degraded, text: message) }
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            }
            Section {
                if rows.isEmpty {
                    Text(MemoPhoneCopy.emptyLine).font(.callout).foregroundStyle(AsterPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(rows) { row in
                    NavigationLink { detail(row.id) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.title).foregroundStyle(AsterPalette.ink).lineLimit(2)
                            Text(row.detail).font(.footnote.monospacedDigit()).foregroundStyle(AsterPalette.muted)
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                    }
                }
            } footer: {
                Text(MemoPhoneCopy.footer)
            }
            if let localTranscription { localTranscription }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle(MemoPhoneCopy.listTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct MemoDetailScreen: View {
    let memo: VoiceMemo
    let dateLine: String
    var readOnly = false
    var delete: () -> Void = {}

    @State private var confirmDelete = false
    @State private var showTranscript = false

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(memo.title.isEmpty ? MemoPhoneCopy.untitled : memo.title)
                        .font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(dateLine + " \u{00B7} " + MemoPhoneCopy.elapsed(memo.durationSeconds))
                        .font(.footnote.monospacedDigit()).foregroundStyle(AsterPalette.muted)
                }
                .accessibilityElement(children: .combine)
            }
            if !memo.summary.isEmpty {
                Section(MemoPhoneCopy.summaryTitle) {
                    Text(memo.summary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            Section(MemoPhoneCopy.todosTitle) {
                if memo.todos.isEmpty {
                    Text(MemoPhoneCopy.todoCount(0)).foregroundStyle(AsterPalette.muted)
                }
                ForEach(Array(memo.todos.enumerated()), id: \.offset) { _, todo in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\u{2022}").foregroundStyle(AsterPalette.muted).accessibilityHidden(true)
                        Text(todo).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Section {
                DisclosureGroup(isExpanded: $showTranscript) {
                    Text(memo.transcript.isEmpty ? "No words were transcribed." : memo.transcript)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } label: {
                    Text(MemoPhoneCopy.transcriptTitle)
                }
            }
            Section {
                Button(MemoPhoneCopy.deleteButton, role: .destructive) { confirmDelete = true }
                    .foregroundStyle(AsterPalette.failed)
                    .disabled(readOnly)
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Memo")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(MemoPhoneCopy.deleteTitle, isPresented: $confirmDelete, titleVisibility: .visible) {
            Button(MemoPhoneCopy.deleteButton, role: .destructive, action: delete)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(MemoPhoneCopy.deleteMessage)
        }
    }
}

/// Binds the Memos screens to the vault (owner M stores the memos).
struct MemosView: View {
    @ObservedObject var vault: MemoryVault
    @State private var message: String?

    var body: some View {
        let now = Date()
        MemosScreen(rows: vault.memos.map { MemoPhoneCopy.row($0, now: now) }, message: message,
                    localTranscription: MemoLocalTranscriber.isAvailable ? AnyView(MemoLocalAssetSection()) : nil) { id in
            MemoDetailHost(vault: vault, id: id, onDeleteFailed: { message = MemoPhoneCopy.deleteFailed })
        }
    }
}

/// Build B (O, F-B4): offers the en-GB speech model for on-device memo transcription. Downloading it
/// is the wearer's deliberate act; transcription on the phone is used only while Developer ›
/// "Memos: transcribe on this phone" is on, and any segment it cannot do goes to aster-api as before.
private struct MemoLocalAssetSection: View {
    @State private var state: MemoLocalTranscriber.AssetState?
    @State private var working = false

    var body: some View {
        Section {
            HStack {
                Text("Speech model (English, UK)").foregroundStyle(AsterPalette.ink)
                Spacer()
                if working || state == .downloading {
                    ProgressView()
                } else if state == .installed {
                    Text("On this iPhone").font(.footnote).foregroundStyle(AsterPalette.muted)
                } else if state == .notInstalled {
                    Button("Download") {
                        working = true
                        Task { @MainActor in
                            state = await MemoLocalTranscriber.installAsset()
                            working = false
                        }
                    }
                } else if state == .unsupported {
                    Text("Not available").font(.footnote).foregroundStyle(AsterPalette.muted)
                }
            }
        } header: {
            Text("Transcribe on this iPhone")
        } footer: {
            Text("Lets memos be transcribed on this iPhone instead of by Aster's server. Used only when it is turned on in Developer settings; anything it can't transcribe still goes to the server. The transcript is still summarised by Aster's server. Not yet tested with the glasses microphone.")
        }
        .task { state = await MemoLocalTranscriber.assetState() }
    }
}

/// One memo, looked up by id each time so a deleted memo leaves the screen.
private struct MemoDetailHost: View {
    @ObservedObject var vault: MemoryVault
    let id: String
    var onDeleteFailed: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let memo = vault.memos.first(where: { $0.id == id }) {
            MemoDetailScreen(memo: memo, dateLine: MemoPhoneCopy.dateLine(memo.createdAt, now: Date()),
                             readOnly: vault.readOnly,
                             delete: {
                                 do {
                                     try vault.deleteMemo(id: id)
                                     dismiss()
                                 } catch {
                                     onDeleteFailed()
                                     dismiss()
                                 }
                             })
        } else {
            Text("This memo was deleted.").foregroundStyle(AsterPalette.muted)
                .asterScreen()
        }
    }
}

#Preview("Memos") {
    NavigationStack {
        MemosScreen(rows: PreviewData.memos.map { MemoPhoneCopy.row($0, now: Date()) }) { id in
            MemoDetailScreen(memo: PreviewData.memos.first { $0.id == id }!, dateLine: "Today 14:02")
        }
    }
}
