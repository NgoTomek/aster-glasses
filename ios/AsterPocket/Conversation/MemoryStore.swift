// MemoryStore: the wearer's saved notes as Aster's memory (LENS_EXPERIENCE.md §5.8, §8.2,
// §10.3, T6). Owner: P3 (writes from tools); P5 reads/edits from the Memory screen.
//
// Backed by aster-api saved notes (`/api/device/assistant`, `/assistant/save`,
// `/assistant/delete`, `/assistant/restore`) per plan D2: memory is stored by aster-api,
// tied to the pairing, NOT on the phone (PrivacyFacts.memoryLocation).
// - The server keeps at most `limit` notes (5 today); a full store throws `.full`.
// - The server keeps no timestamps, so this store keeps a phone-side id -> date table
//   (UserDefaults, ids and dates only, never note text). Unknown dates stay nil and the
//   UI reads "Saved earlier".
// - The stored TEXT is the fact, exactly as the wearer saw it on the offer / saved card (T6).
//   The note title is derived from it (the server requires one).
// - Undo of a save = delete. Undo of a forget = restore, which the server allows only for
//   the latest deletion with nothing changed since (409 `undo_unavailable` otherwise).
// - "Saved" is never claimed before the server's list contains the new id. No automatic
//   retries (each call is one attempt). Note text is never logged.

import Combine
import Foundation

enum MemoryStoreError: Error, Equatable, Sendable {
    case memoryOff
    case full(limit: Int)
    case api(code: String)
}

@MainActor
final class MemoryStore: ObservableObject {
    @Published private(set) var items: [MemoryItem] = []
    @Published private(set) var limit = 5
    @Published private(set) var lastRefreshed: Date?
    /// Settings Memory switch; off removes the memory tools from the session (§10.2 rule 3).
    var enabled = true
    var api: AsterAPI

    private let defaults: UserDefaults
    private static let datesKey = "aster.memory.savedDates.v1"
    /// id -> first time this phone saw the note saved (phone-side; the server keeps none).
    private var savedDates: [String: Date]

    init(api: AsterAPI, defaults: UserDefaults = .standard) {
        self.api = api
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.datesKey),
           let table = try? JSONDecoder().decode([String: Date].self, from: data) {
            savedDates = table
        } else {
            savedDates = [:]
        }
    }

    /// Reloads the list from aster-api. One attempt.
    func refresh() async throws {
        guard enabled else { throw MemoryStoreError.memoryOff }
        do {
            let snapshot = try await api.savedList()
            limit = snapshot.limit
            apply(snapshot.saved)
            lastRefreshed = Date()
        } catch let error as AsterAPIError {
            throw MemoryStoreError.api(code: error.code)
        }
    }

    /// Refreshes only if the list was never loaded (tools call this before reading).
    func ensureLoaded() async {
        guard enabled, lastRefreshed == nil else { return }
        try? await refresh()
    }

    /// Saves the exact fact text. Returns the stored item only once the server's list holds it.
    func save(fact: String) async throws -> MemoryItem {
        guard enabled else { throw MemoryStoreError.memoryOff }
        let text = fact.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw MemoryStoreError.api(code: "invalid_saved_note") }
        if lastRefreshed != nil, items.count >= limit { throw MemoryStoreError.full(limit: limit) }
        let requestId = UUID()
        do {
            let response = try await api.saveNote(title: Self.title(for: text), text: text, requestId: requestId)
            let now = Date()
            if savedDates[response.id] == nil { savedDates[response.id] = now }
            apply(response.saved)
            lastRefreshed = now
            guard let stored = items.first(where: { $0.id == response.id }) else {
                throw MemoryStoreError.api(code: "not_kept")
            }
            return stored
        } catch let error as AsterAPIError {
            if error.code == "saved_notes_full" { throw MemoryStoreError.full(limit: limit) }
            throw MemoryStoreError.api(code: error.code)
        }
    }

    /// Deletes one item (Forget, or Undo of a save).
    func forget(id: String) async throws {
        guard enabled else { throw MemoryStoreError.memoryOff }
        do {
            let remaining = try await api.deleteNote(id: id)
            apply(remaining)
            lastRefreshed = Date()
        } catch let error as AsterAPIError {
            throw MemoryStoreError.api(code: error.code)
        }
    }

    /// Restores a just-forgotten item (Undo of a Forget). Refused by the server unless it was
    /// the latest deletion and nothing changed since.
    func restore(id: String) async throws {
        guard enabled else { throw MemoryStoreError.memoryOff }
        do {
            let restored = try await api.restoreNote(id: id)
            apply(restored)
            lastRefreshed = Date()
        } catch let error as AsterAPIError {
            if error.code == "saved_notes_full" { throw MemoryStoreError.full(limit: limit) }
            throw MemoryStoreError.api(code: error.code)
        }
    }

    func item(id: String) -> MemoryItem? { items.first { $0.id == id } }

    /// Items whose fact matches `query` (recall / ambiguous forget), best first. An empty query
    /// returns everything. Matching is by words of 3+ letters (stop words ignored); an exact
    /// substring match ranks first.
    func matches(_ query: String) -> [MemoryItem] {
        Self.rank(items, query: query)
    }

    nonisolated static func rank(_ items: [MemoryItem], query: String) -> [MemoryItem] {
        let q = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return items }
        let stop: Set<String> = ["the", "and", "for", "that", "this", "what", "about", "my", "you", "your", "with",
                                 "remember", "note", "notes", "saved", "thing", "stuff", "did", "tell", "me"]
        let qWords = Set(q.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 3 && !stop.contains($0) })
        var scored: [(MemoryItem, Int)] = []
        for item in items {
            let fact = item.fact.lowercased()
            var score = fact.contains(q) ? 100 : 0
            let fWords = Set(fact.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
            score += qWords.filter { w in fWords.contains(w) || fWords.contains { $0.hasPrefix(w) } }.count * 10
            if score > 0 { scored.append((item, score)) }
        }
        return scored.sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// Server title for a fact: its first words (the text itself is the stored fact).
    nonisolated static func title(for fact: String) -> String {
        let words = fact.split(whereSeparator: { $0 == " " || $0 == "\n" }).prefix(8).joined(separator: " ")
        let t = String(words.prefix(80))
        return t.isEmpty ? "Note" : t
    }

    private func apply(_ notes: [SavedNote]) {
        items = notes.map { MemoryItem(id: $0.id, fact: $0.text, savedAt: savedDates[$0.id]) }
        // Dates of deleted notes are kept a while (an Undo restore keeps its date); the table is
        // pruned to the live notes only when it grows past a small bound.
        if savedDates.count > 64 {
            let live = Set(notes.map(\.id))
            savedDates = savedDates.filter { live.contains($0.key) }
        }
        persistDates()
    }

    private func persistDates() {
        if let data = try? JSONEncoder().encode(savedDates) { defaults.set(data, forKey: Self.datesKey) }
    }
}
