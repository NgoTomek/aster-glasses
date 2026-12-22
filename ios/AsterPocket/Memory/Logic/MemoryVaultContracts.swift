// Memory vault seams (MEMORY_SPEC §3; BUILD_PLAN §3.2). Signatures: coordinator (frozen).
// Owner of every implementation: M1. Pure: `Memory/Logic/` may import Foundation, Combine,
// CryptoKit and SQLite3 only (BUILD_PLAN §4 rule), and never app-only types (AsterAPI, ProbeLog,
// AppModel). It compiles into the hostless test bundle.

import Foundation

enum MemoryVaultError: Error, Equatable, Sendable {
    /// MK unreadable (phone not unlocked since boot).
    case locked
    /// A blob failed AES-GCM authentication (swapped, replayed or corrupt). Nothing is deleted.
    case decryptFailed
    case storeUnavailable
    case tooLarge
    case server(code: String)
}

/// The 256-bit master key (MK) and its optional synced copy (§3.2-§3.3).
/// App implementation: `Memory/MemoryKeychain.swift` (Keychain, `AfterFirstUnlockThisDeviceOnly`;
/// synced copy `kSecAttrSynchronizable` + `AfterFirstUnlock` for D1). Tests use an in-memory one.
protocol MemoryKeyStore: AnyObject, Sendable {
    /// The key, creating it on first use. Throws `.locked` before first unlock.
    func loadOrCreateMasterKey() throws -> Data
    /// The synced copy exists (iCloud Keychain backup chosen).
    func hasSyncedCopy() -> Bool
    func setSyncedCopy(_ enabled: Bool) throws
    /// Restore path on a new phone: read the synced copy into the device-only slot.
    func adoptSyncedCopyIfPresent() throws -> Bool
    /// Destroys MK and its synced copy (Forget everything, §7.3 step 2).
    func destroy() throws
}

/// One encrypted row on disk (§3.2): no plaintext, no full-text index.
struct MemoryBlobRow: Equatable, Sendable {
    let id: UUID
    var version: Int
    var updatedAt: Date
    /// `nonce || ciphertext || tag` (AES-GCM, AAD = id ‖ version ‖ wsHash).
    var blob: Data
    /// Random backup document id (never derived from the item id); nil until first push.
    var backupDoc: String?
    /// Needs a backup push (queued, never on the turn path).
    var dirty: Bool
}

/// Local encrypted store (`memory.sqlite` through the system sqlite3, file protection
/// `completeUntilFirstUserAuthentication`). Implementation: `MemorySQLiteStore` (M1).
protocol MemoryBlobStore: AnyObject {
    func allRows() throws -> [MemoryBlobRow]
    func upsert(_ row: MemoryBlobRow) throws
    func delete(id: UUID) throws
    /// Deletes the store files (Forget everything, §7.3 step 1).
    func destroy() throws
}

/// The server side of the backup (§3.5). App implementation wraps `AsterAPI+Memory.swift`
/// (`Memory/MemoryBackupClient.swift`); tests use a fake.
protocol MemoryBackupTransport: AnyObject, Sendable {
    func page(since: Date?, cursor: String?) async throws -> MemoryBackupPage
    func put(doc: String, blob: Data, version: Int, ifVersion: Int?) async throws -> MemoryBackupPutResult
    func delete(doc: String) async throws
    /// Forget everything: every item, tombstone and saved answer; writes `wipedAt`.
    func wipe() async throws -> Date?
    /// Backup turned off (review fix): items and tombstones only; saved answers stay, no `wipedAt`.
    func clearBackup() async throws
    func migrateOut(noteIds: [String]) async throws
}

/// A legacy server note as migration input (pure copy of `SavedNote` + the phone date table).
struct LegacyNote: Equatable, Sendable {
    let id: String
    let text: String
    /// From the phone's `aster.memory.savedDates.v1` table or the server `savedAt`; nil = unknown.
    let savedAt: Date?
}

/// What migration will do, shown before anything moves (§12 step 2-3).
struct MemoryMigrationPlan: Equatable, Sendable {
    /// Notes that become `.fact` records, text byte for byte, `source = .migrated`.
    var records: [LegacyNote] = []
    /// Notes beginning "AI answer saved by you." become clips (they stay on the server shelf).
    var clips: [LegacyNote] = []
    /// Exactly the ids `migrate-out` will send after verification.
    var verifiedNoteIds: [String] { records.map(\.id) + clips.map(\.id) }
}

/// A forget waiting for its Undo window (§10.1). Held in RAM only: if the app dies during the
/// window, the forget goes ahead.
struct MemoryPendingForget: Equatable, Sendable {
    let token: UUID
    let record: MemoryRecord
    let at: Date
}

/// The export bundle (§7.4), built on the phone with no server round trip.
struct MemoryExportBundle: Equatable, Sendable {
    /// `aster-memory-YYYY-MM-DD.json`: every field except derived data.
    let json: Data
    let jsonFileName: String
    /// Readable `.txt`.
    let text: String
    /// Show "Includes exact locations" first.
    let includesPlaces: Bool
}
