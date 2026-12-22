// MemorySQLiteStore: ciphertext rows in `Application Support/Memory/memory.sqlite` through the
// system sqlite3 (MEMORY_SPEC §3.2). File protection `completeUntilFirstUserAuthentication`,
// excluded from device backups (the backup is the encrypted server copy, D1). No plaintext,
// no full-text index on disk. Signatures: coordinator. Body: M1. Pure (SQLite3 allowed).
//
// One table, `rows(id, version, updated_at, blob, backup_doc, dirty)`. Rollback journal (no WAL),
// so `destroy()` removes every file. Called on the main actor only (the vault); not thread-safe.
//
// Patch M5 (SPEC §2.1 rule 2, owner P5): the same class serves the second file, the import store
// `import.sqlite`, in the same directory with the same protection and backup exclusion. The main store's
// `destroy()` still removes the whole directory (both files); the import store's removes only its own files.

import Foundation
import SQLite3

final class MemorySQLiteStore: MemoryBlobStore {
    let directory: URL
    private var db: OpaquePointer?

    static let fileName = "memory.sqlite"
    /// Patch M5: the import store (documents, thumbnails, document text, schedules).
    static let importFileName = "import.sqlite"
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    /// This store's file name inside `directory`.
    let name: String

    init(directory: URL, fileName: String = MemorySQLiteStore.fileName) {
        self.directory = directory
        self.name = fileName
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    var fileURL: URL { directory.appendingPathComponent(name) }

    func allRows() throws -> [MemoryBlobRow] {
        let db = try open()
        let stmt = try prepare(db, "SELECT id, version, updated_at, blob, backup_doc, dirty FROM rows ORDER BY updated_at")
        defer { sqlite3_finalize(stmt) }
        var out: [MemoryBlobRow] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw MemoryVaultError.storeUnavailable }
            guard let idText = sqlite3_column_text(stmt, 0), let id = UUID(uuidString: String(cString: idText)) else { continue }
            let count = Int(sqlite3_column_bytes(stmt, 3))
            let blob = count > 0 ? Data(bytes: sqlite3_column_blob(stmt, 3), count: count) : Data()
            let doc = sqlite3_column_text(stmt, 4).map { String(cString: $0) }
            out.append(MemoryBlobRow(id: id, version: Int(sqlite3_column_int64(stmt, 1)),
                                     updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                                     blob: blob, backupDoc: doc, dirty: sqlite3_column_int(stmt, 5) != 0))
        }
        return out
    }

    func upsert(_ row: MemoryBlobRow) throws {
        let db = try open()
        let stmt = try prepare(db, """
            INSERT INTO rows (id, version, updated_at, blob, backup_doc, dirty) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET version = excluded.version, updated_at = excluded.updated_at,
            blob = excluded.blob, backup_doc = excluded.backup_doc, dirty = excluded.dirty
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, row.id.uuidString, -1, Self.transient)
        sqlite3_bind_int64(stmt, 2, Int64(row.version))
        sqlite3_bind_double(stmt, 3, row.updatedAt.timeIntervalSince1970)
        _ = row.blob.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, 4, raw.baseAddress, Int32(row.blob.count), Self.transient)
        }
        if let doc = row.backupDoc {
            sqlite3_bind_text(stmt, 5, doc, -1, Self.transient)
        } else {
            sqlite3_bind_null(stmt, 5)
        }
        sqlite3_bind_int(stmt, 6, row.dirty ? 1 : 0)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MemoryVaultError.storeUnavailable }
    }

    func delete(id: UUID) throws {
        let db = try open()
        let stmt = try prepare(db, "DELETE FROM rows WHERE id = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, Self.transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw MemoryVaultError.storeUnavailable }
    }

    /// Closes the database and deletes the directory with every store file (§7.3 step 1).
    func destroy() throws {
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        if name != Self.fileName {
            // A second file: only its own database and journal go; the main store stays.
            for suffix in ["", "-journal", "-wal", "-shm"] {
                let url = directory.appendingPathComponent(name + suffix)
                guard fm.fileExists(atPath: url.path) else { continue }
                do { try fm.removeItem(at: url) } catch { throw MemoryVaultError.storeUnavailable }
            }
            return
        }
        do {
            try fm.removeItem(at: directory)
        } catch {
            throw MemoryVaultError.storeUnavailable
        }
    }

    /// Patch M5: closes the handle without deleting anything (the directory was removed by the main store's
    /// `destroy()`; the next call reopens and recreates the file).
    func close() {
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
    }

    // MARK: Private

    private func open() throws -> OpaquePointer {
        if let db { return db }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw MemoryVaultError.storeUnavailable
        }
        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
        var dirURL = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dirURL.setResourceValues(values)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(fileURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw MemoryVaultError.storeUnavailable
        }
        // Applies on iOS; ignored where data protection does not exist (simulator, tests).
        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: fileURL.path)
        let schema = """
            PRAGMA journal_mode = DELETE;
            PRAGMA secure_delete = ON;
            CREATE TABLE IF NOT EXISTS rows (
              id TEXT PRIMARY KEY NOT NULL, version INTEGER NOT NULL, updated_at REAL NOT NULL,
              blob BLOB NOT NULL, backup_doc TEXT, dirty INTEGER NOT NULL DEFAULT 0);
            """
        guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            throw MemoryVaultError.storeUnavailable
        }
        db = handle
        return handle
    }

    private func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw MemoryVaultError.storeUnavailable
        }
        return stmt
    }
}
