// Recent conversations (UI_SPEC §6.8; LENS_EXPERIENCE.md §11.4, §10.3). Owner: U (UI);
// HistoryStore is V's. Pushed from Home; titles show only here, never on Home.
//
// "Kept on this phone · N days" (from the retention setting), grouped Today / Yesterday /
// date. Detail: You / Aster lines, the card log ("sent to glasses 14:02" — sent, never
// "seen", PM 2), source links, Delete conversation. Swipe to delete; Clear all.
// Deleting here removes the phone's copy only; notes saved during a conversation are kept
// (they live on Aster's server, see Memory).

import SwiftUI

struct HistoryScreen: View {
    let conversations: [ConversationRecord]
    let retention: HistoryRetention
    var now = Date()
    var onDelete: (UUID) -> Void = { _ in }
    var onClearAll: () -> Void = {}
    var onOpenRetention: () -> Void = {}
    @State private var confirmClear = false

    var body: some View {
        List {
            Section {
                Button(action: onOpenRetention) {
                    HStack {
                        Label(retentionLine, systemImage: "iphone")
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote).foregroundStyle(AsterPalette.muted)
                    }
                }
                .foregroundStyle(AsterPalette.ink)
                .accessibilityHint("Opens the history setting.")
            }
            if conversations.isEmpty {
                Section {
                    if retention == .off {
                        ContentUnavailableView("History is off", systemImage: "clock.badge.xmark",
                                               description: Text("Conversations are not kept on this phone."))
                    } else {
                        ContentUnavailableView("No conversations yet", systemImage: "clock",
                                               description: Text("Talk on your glasses and they show here."))
                    }
                }
                .listRowBackground(Color.clear)
            }
            ForEach(groups, id: \.label) { group in
                Section(group.label) {
                    ForEach(group.items) { record in
                        NavigationLink {
                            HistoryDetailScreen(record: record, onDelete: { onDelete(record.id) })
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(AsterTime.clock(record.startedAt)).font(.callout.monospacedDigit())
                                    .foregroundStyle(AsterPalette.muted)
                                Text(title(record)).font(.body).lineLimit(2)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .onDelete { offsets in offsets.map { group.items[$0].id }.forEach(onDelete) }
                }
            }
            if !conversations.isEmpty {
                Section {
                    Button("Delete all", role: .destructive) { confirmClear = true }
                        .foregroundStyle(AsterPalette.failed)
                } footer: {
                    Text(footer)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle("Recent conversations")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete every conversation from this phone?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Delete all (\(conversations.count))", role: .destructive, action: onClearAll)
        } message: {
            Text("Saved notes are kept. OpenAI's own retention is not affected.")
        }
    }

    /// "Kept on this phone for 7 days. Change in Settings › Privacy. OpenAI's own retention isn't affected."
    /// s1023 (critique C14c): both strings go through the one retention helper (Keep all included).
    private var footer: String {
        HistoryRetention.keptText(days: retention.days, .footer)
            + " Change in Settings \u{203A} Privacy. OpenAI's own retention isn't affected."
    }

    private var retentionLine: String { HistoryRetention.keptText(days: retention.days, .line) }

    private func title(_ r: ConversationRecord) -> String {
        if !r.topic.isEmpty { return r.topic }
        return r.lines.first?.text ?? "Conversation"
    }

    private var groups: [(label: String, items: [ConversationRecord])] {
        var out: [(label: String, items: [ConversationRecord])] = []
        for r in conversations.sorted(by: { $0.startedAt > $1.startedAt }) {
            let label = DayLabel.label(for: r.startedAt, now: now)
            if let i = out.firstIndex(where: { $0.label == label }) { out[i].items.append(r) } else { out.append((label, [r])) }
        }
        return out
    }
}

struct HistoryDetailScreen: View {
    let record: ConversationRecord
    var onDelete: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false

    var body: some View {
        List {
            Section {
                ForEach(record.lines) { line in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(line.speaker == .you ? "You" : "Aster")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(line.speaker == .you ? AsterPalette.muted : AsterPalette.accent)
                        Text(line.text).font(.body).textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text(record.startedAt.formatted(date: .abbreviated, time: .shortened))
            }
            if !record.cards.isEmpty {
                Section("Cards") {
                    ForEach(record.cards) { card in
                        VStack(alignment: .leading, spacing: 4) {
                            if let visual = card.visual {
                                // Fact and chart answers as the lens drew them (owner V's view).
                                HistoryVisualView(visual: visual, sent: card.sent)
                            } else {
                                Text(card.summary).font(.callout)
                            }
                            Label(card.sent ? "Sent to glasses \(AsterTime.clock(card.at))" : "Not sent · \(AsterTime.clock(card.at))",
                                  systemImage: card.sent ? "arrow.up.circle" : "xmark.circle")
                                .font(.caption)
                                .foregroundStyle(AsterPalette.muted)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            if !record.sources.isEmpty {
                Section("Sources") {
                    ForEach(record.sources) { s in
                        if let url = URL(string: s.url), url.scheme == "https" || url.scheme == "http" {
                            Link(destination: url) { Label(s.title, systemImage: "globe.americas") }
                        } else {
                            Label(s.title, systemImage: "globe.americas")
                        }
                    }
                }
            }
            if !record.savedMemoryIds.isEmpty {
                Section {
                    Text(record.savedMemoryIds.count == 1 ? "1 note saved in this conversation is kept in Saved notes."
                         : "\(record.savedMemoryIds.count) notes saved in this conversation are kept in Saved notes.")
                        .font(.footnote).foregroundStyle(AsterPalette.muted)
                }
            }
            Section {
                Button("Delete conversation", role: .destructive) { confirmDelete = true }
                    .foregroundStyle(AsterPalette.failed)
            } footer: {
                Text("Deletes it from this phone. OpenAI's own retention is not affected.")
            }
        }
        .scrollContentBackground(.hidden)
        .asterScreen()
        .navigationTitle(record.topic.isEmpty ? "Conversation" : record.topic)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete this conversation from this phone?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { onDelete(); dismiss() }
        }
    }
}

struct HistoryView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var history: HistoryStore
    var openRetention: () -> Void

    var body: some View {
        HistoryScreen(conversations: history.conversations, retention: model.settings.experience.historyRetention,
                      onDelete: { _ = history.delete($0) }, onClearAll: { history.deleteAll() },
                      onOpenRetention: openRetention)
            .onAppear { history.purgeExpired() }
    }
}

#Preview("History") {
    NavigationStack { HistoryScreen(conversations: PreviewData.conversations, retention: .d7) }
}

#Preview("History · detail") {
    NavigationStack { HistoryDetailScreen(record: PreviewData.conversations[0]) }
}
