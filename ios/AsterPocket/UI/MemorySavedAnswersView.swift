// Saved answers shelf (D9, founder 1 Oct: a separate labelled shelf on Aster's server; MEMORY_SPEC
// §2.1, §5.1 path E). Owner: M4 (screen); ClipStore is M1's. Plainly labelled "On Aster's
// server": unlike memory, the server can read these. Not memory: never used in conversations
// unless the wearer asks for saved answers. Text is never logged.

import SwiftUI

struct MemorySavedAnswersScreen: View {
    let items: [ClipItem]
    let limit: Int
    var message: String?
    var delete: (ClipItem) async -> Void = { _ in }
    var refresh: () async -> Void = {}

    var body: some View {
        List {
            Section {
                Text(MemoryPhoneCopy.savedAnswersDetail).font(.callout).fixedSize(horizontal: false, vertical: true)
                Text("\(items.count) of \(limit) \u{00B7} \(MemoryPhoneCopy.savedAnswersLives.prefix(1).lowercased())\(MemoryPhoneCopy.savedAnswersLives.dropFirst())")
                    .font(.footnote).foregroundStyle(AsterPalette.muted)
            }
            if let message {
                Section { AsterBannerView(channel: .failed, text: message) }
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            }
            Section {
                if items.isEmpty {
                    Text("No saved answers.").foregroundStyle(AsterPalette.muted)
                }
                ForEach(items) { clip in
                    NavigationLink {
                        MemorySavedAnswerDetail(clip: clip, delete: { await delete(clip) })
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(clip.title.isEmpty ? clip.text : clip.title).lineLimit(2)
                            if let at = clip.savedAt {
                                Text(DayLabel.memoryLabel(for: at, now: Date())).font(.footnote).foregroundStyle(AsterPalette.muted)
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    let targets = offsets.map { items[$0] }
                    Task { for t in targets { await delete(t) } }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle(MemoryPhoneCopy.savedAnswersTitle)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await refresh() }
    }
}

struct MemorySavedAnswerDetail: View {
    let clip: ClipItem
    var delete: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirm = false

    var body: some View {
        List {
            Section {
                if !clip.title.isEmpty && clip.title != clip.text { Text(clip.title).font(.headline) }
                Text(clip.text).textSelection(.enabled)
            } footer: {
                Text(MemoryPhoneCopy.savedAnswersLives)
            }
            Section {
                Button("Delete", role: .destructive) { confirm = true }.foregroundStyle(AsterPalette.failed)
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Saved answer")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete this saved answer?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { Task { await delete(); dismiss() } }
        } message: {
            Text("It\u{2019}s deleted from Aster\u{2019}s server. This can\u{2019}t be undone.")
        }
    }
}

struct MemorySavedAnswersView: View {
    @ObservedObject var clips: ClipStore
    @State private var message: String?

    var body: some View {
        MemorySavedAnswersScreen(items: clips.items, limit: clips.limit, message: message,
                                 delete: { clip in
                                     do {
                                         try await clips.delete(id: clip.id)
                                         message = nil
                                     } catch {
                                         message = "Couldn\u{2019}t reach Aster\u{2019}s server. Nothing changed."
                                     }
                                 },
                                 refresh: { await clips.refresh() })
            .task { await clips.refresh() }
    }
}
