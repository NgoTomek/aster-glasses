// ClipStore: the "Saved answers" shelf (D9, founder 1 Oct: separate labelled shelf on the server;
// MEMORY_SPEC §2.1, §5.1 path E). Plaintext on Aster's server, cap 50, deletable from the phone
// and the web. NOT memory: never injected, never in recall unless the wearer asks for "saved
// answers". App-only. Owner: M1 (data); M4 renders it. Text is never logged.

import Combine
import Foundation

@MainActor
final class ClipStore: ObservableObject {
    @Published private(set) var items: [ClipItem] = []
    @Published private(set) var limit = MemoryLimits.clips
    @Published private(set) var lastRefreshed: Date?
    /// The server has no clip route yet (404 `not_found`): the phone hides the shelf.
    @Published private(set) var unsupported = false
    var api: AsterAPI

    init(api: AsterAPI) {
        self.api = api
    }

    func refresh() async {
        do {
            let result = try await api.clips()
            items = result.items
            limit = result.limit
            unsupported = false
            lastRefreshed = Date()
        } catch let error as AsterAPIError where error.status == 404 {
            unsupported = true
        } catch {
            // One attempt; the screen shows the last list.
        }
    }

    func delete(id: String) async throws {
        try await api.deleteClip(id: id)
        items.removeAll { $0.id == id }
    }

    /// Wipe fixes (the skeptic's must-fix): a Forget everything that Aster's closing cut short, finished at a later launch
    /// (`MemoryForgetAllController.resumeUnfinished`). Every saved answer saved before `date` (or with no date) goes from
    /// Aster's server. True once none of them is left, or when the server keeps no saved answers; false when the list or a
    /// delete fails (offline, not paired), and the caller tries again at the next launch.
    func deleteAll(savedBefore date: Date) async -> Bool {
        let listed: [ClipItem]
        do {
            let result = try await api.clips()
            items = result.items
            limit = result.limit
            unsupported = false
            lastRefreshed = Date()
            listed = result.items
        } catch let error as AsterAPIError where error.status == 404 {
            unsupported = true
            return true
        } catch {
            return false
        }
        for clip in listed where (clip.savedAt ?? .distantPast) <= date {
            do { try await delete(id: clip.id) } catch { return false }
        }
        return true
    }
}
