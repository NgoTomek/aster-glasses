// AsterMemoryBackupTransport: MemoryBackupTransport over AsterAPI+Memory.swift (BUILD_PLAN §3.4).
// App-only. Owner: M1. One attempt per call; the vault's queue decides retries.
// Server errors reach the pure vault as `MemoryVaultError.server(code:)` (`not_found` on a server
// without the routes, `notes_changed`, `stale_version`, `memory_full`, `blob_too_large`, ...);
// transport failures as `.server(code: "transport")`, `"timeout"`, `"device_required"`.

import Foundation

final class AsterMemoryBackupTransport: MemoryBackupTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _api: AsterAPI

    /// Replaced by AppModel after a base-URL change (the vault keeps this object).
    var api: AsterAPI {
        get { lock.withLock { _api } }
        set { lock.withLock { _api = newValue } }
    }

    init(api: AsterAPI) {
        self._api = api
    }

    func page(since: Date?, cursor: String?) async throws -> MemoryBackupPage {
        try await mapped { try await self.api.memoryBackupPage(since: since, cursor: cursor) }
    }

    func put(doc: String, blob: Data, version: Int, ifVersion: Int?) async throws -> MemoryBackupPutResult {
        try await mapped {
            try await self.api.memoryBackupPut(doc: doc, blob: blob.base64EncodedString(), version: version, ifVersion: ifVersion)
        }
    }

    func delete(doc: String) async throws {
        try await mapped { try await self.api.memoryBackupDelete(doc: doc) }
    }

    func wipe() async throws -> Date? {
        try await mapped { try await self.api.memoryBackupWipe() }
    }

    func clearBackup() async throws {
        try await mapped { try await self.api.memoryBackupOff() }
    }

    func migrateOut(noteIds: [String]) async throws {
        try await mapped { try await self.api.migrateOut(noteIds: noteIds) }
    }

    private func mapped<T>(_ call: () async throws -> T) async throws -> T {
        do {
            return try await call()
        } catch let error as AsterAPIError {
            throw MemoryVaultError.server(code: error.code)
        }
    }
}
