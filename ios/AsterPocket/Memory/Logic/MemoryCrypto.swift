// Memory item encryption (MEMORY_SPEC §3.2, P3). Owner: M1. Pure (Foundation + CryptoKit).
//
// - DK = HKDF-SHA256(MK, info "aster-memory-v1"), 32 bytes. MK never leaves the Keychain except
//   into RAM; DK is derived at unlock and dropped with the plaintext.
// - Each row: AES.GCM.seal(json(envelope), key: DK, nonce: random,
//   authenticating: id ‖ version ‖ workspaceBinding). Opening checks the AAD, so a blob that was
//   swapped to another id, replayed at another version or moved to another workspace fails.
// - The sealed form is `nonce || ciphertext || tag` (CryptoKit `combined`); framed with the 16-byte id it is ≤ 8 KB
//   (`MemoryLimits.backupBlobBytes`). The same bytes go to the backup (iCloud Keychain mode);
//   recovery-key mode re-seals them under a key derived from the recovery key.
// - The recovery key is 26 Base32 characters (16 random bytes = 128 bits of entropy in a
//   130-bit field), shown once.
// Nothing here logs or returns plaintext outside the decoded envelope.

import CryptoKit
import Foundation

/// What one encrypted row holds. Records, persons and voice memos sync; `meta` stays on this phone.
struct MemoryEnvelope: Codable, Equatable, Sendable {
    var record: MemoryRecord?
    var person: MemoryPerson?
    var meta: MemoryVaultMeta?
    /// Build A voice memo head (title, summary, to-dos; no transcript) (owner M).
    var memo: MemoStoredHead?
    /// One slice of a memo transcript (a row is at most 8 KB, a transcript up to 40,000 characters).
    var memoPart: MemoTranscriptPart?

    init(record: MemoryRecord) { self.record = record }
    init(person: MemoryPerson) { self.person = person }
    init(meta: MemoryVaultMeta) { self.meta = meta }
    init(memo: MemoStoredHead) { self.memo = memo }
    init(memoPart: MemoTranscriptPart) { self.memoPart = memoPart }

    /// The id the row must carry (checked after decrypting).
    var id: UUID? {
        record?.id ?? person?.id ?? memo?.rowId ?? memoPart?.id ?? (meta != nil ? MemoryVaultMeta.rowId : nil)
    }

    /// The time a remote copy competes with (newest wins).
    var updatedAt: Date? { record?.updatedAt ?? person?.updatedAt ?? memo?.updatedAt ?? memoPart?.updatedAt }
}

/// A stored voice memo without its transcript (Build A, owner M). The transcript is split over
/// `partIds` rows, in order.
struct MemoStoredHead: Codable, Equatable, Sendable {
    var memo: VoiceMemo
    var partIds: [UUID]
    var updatedAt: Date

    /// The row id: the memo id (a UUID string, `MemoryVault.saveMemo` checks it).
    var rowId: UUID? { UUID(uuidString: memo.id) }
}

/// One transcript slice of a stored memo.
struct MemoTranscriptPart: Codable, Equatable, Sendable {
    let id: UUID
    let memoId: String
    let index: Int
    let text: String
    var updatedAt: Date

    /// Text budget per slice in JSON-escaped UTF-8 bytes: the sealed row (envelope + JSON keys +
    /// AES-GCM overhead) stays under `MemoryLimits.backupBlobBytes` with the 16-byte frame.
    static let textBudgetBytes = 6_000

    /// Splits a transcript on character boundaries so each slice's escaped size fits the budget.
    static func slices(_ text: String, budget: Int = textBudgetBytes) -> [String] {
        var out: [String] = []
        var current = ""
        var size = 0
        for ch in text {
            let cost = escapedSize(ch)
            if size + cost > budget, !current.isEmpty {
                out.append(current)
                current = ""
                size = 0
            }
            current.append(ch)
            size += cost
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    /// Worst case of the character inside a JSON string (`\uXXXX` for controls, 2 for quote and
    /// backslash and `/`, else its UTF-8 bytes).
    static func escapedSize(_ ch: Character) -> Int {
        if ch == "\"" || ch == "\\" || ch == "/" { return 2 }
        var size = 0
        for scalar in ch.unicodeScalars {
            if scalar.value < 0x20 { size += 6 } else { size += String(scalar).utf8.count }
        }
        return size
    }
}

/// Phone-local vault secrets, encrypted like any row and never pushed to the backup.
struct MemoryVaultMeta: Codable, Equatable, Sendable {
    static let rowId = UUID(uuidString: "00000000-0000-4000-8000-00000000a57e")!
    /// Base32 recovery key, when that backup mode was chosen.
    var recoveryKey: String?
}

enum MemoryCrypto {
    static let info = Data("aster-memory-v1".utf8)
    static let recoveryInfo = Data("aster-memory-recovery-v1".utf8)

    /// DK from the 256-bit master key.
    static func dataKey(masterKey: Data) throws -> SymmetricKey {
        guard masterKey.count == 32 else { throw MemoryVaultError.decryptFailed }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: masterKey), info: info, outputByteCount: 32)
    }

    /// The backup key in recovery-key mode (derived from the key the wearer keeps).
    static func recoveryBackupKey(_ recoveryKey: String) -> SymmetricKey? {
        guard let raw = Base32.decode(recoveryKey), raw.count == 16 else { return nil }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: raw), info: recoveryInfo, outputByteCount: 32)
    }

    static func newRecoveryKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        return Base32.encode(Data(bytes))
    }

    /// id (16 bytes) ‖ version (8 bytes big endian) ‖ workspace binding (UTF-8).
    static func aad(id: UUID, version: Int, binding: String) -> Data {
        var data = withUnsafeBytes(of: id.uuid) { Data($0) }
        var v = UInt64(bitPattern: Int64(version)).bigEndian
        data.append(Data(bytes: &v, count: 8))
        data.append(Data(binding.utf8))
        return data
    }

    static var encoder: JSONEncoder {
        let e = JSONEncoder()
        // Patch M5 (P5): no `\/` escaping. Decoding is unchanged (an M4 build reads both forms); a thumbnail's base64
        // (`/`-heavy at worst) would otherwise double past the 8 KB row (T9).
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }

    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        return d
    }

    static func seal(_ envelope: MemoryEnvelope, id: UUID, version: Int, binding: String, key: SymmetricKey) throws -> Data {
        let plain = try encoder.encode(envelope)
        let box = try AES.GCM.seal(plain, using: key, nonce: AES.GCM.Nonce(), authenticating: aad(id: id, version: version, binding: binding))
        guard let combined = box.combined else { throw MemoryVaultError.decryptFailed }
        guard combined.count + 16 <= MemoryLimits.backupBlobBytes else { throw MemoryVaultError.tooLarge }
        return combined
    }

    static func open(_ blob: Data, id: UUID, version: Int, binding: String, key: SymmetricKey) throws -> MemoryEnvelope {
        do {
            let box = try AES.GCM.SealedBox(combined: blob)
            let plain = try AES.GCM.open(box, using: key, authenticating: aad(id: id, version: version, binding: binding))
            let envelope = try decoder.decode(MemoryEnvelope.self, from: plain)
            guard envelope.id == id else { throw MemoryVaultError.decryptFailed }
            if let record = envelope.record, record.version != version { throw MemoryVaultError.decryptFailed }
            return envelope
        } catch {
            throw MemoryVaultError.decryptFailed
        }
    }
}

// MARK: - Patch M5 import store (SPEC §2.1 rule 2-3; Step 0 signatures, bodies P5)

extension MemoryCrypto {
    /// Label of the import store's data key. Frozen: changing it orphans every import row.
    static let importInfo = Data("aster-memory-import-v1".utf8)
    /// Originals (`Application Support/MemoryDocs/<docId>.bin`, SPEC §2.3): local only.
    static let docsInfo = Data("aster-memory-docs-v1".utf8)
    /// Recovery-key mode: import rows go to the backup under their own key derived from the recovery key, so an M4
    /// build in recovery-key mode also fails AES-GCM on them (skipped, never applied). P5 decision (M5 notes).
    static let recoveryImportInfo = Data("aster-memory-recovery-import-v1".utf8)

    /// Import data key `HKDF-SHA256(MK, "aster-memory-import-v1")`, 32 bytes. Distinct from `dataKey`, so an M4 build
    /// (main key only) fails AES-GCM on an import row and skips it on pull, never applies it.
    static func importDataKey(masterKey: Data) throws -> SymmetricKey {
        guard masterKey.count == 32 else { throw MemoryVaultError.decryptFailed }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: masterKey), info: importInfo, outputByteCount: 32)
    }

    /// Key of the encrypted originals, `HKDF-SHA256(MK, "aster-memory-docs-v1")`.
    static func docsDataKey(masterKey: Data) throws -> SymmetricKey {
        guard masterKey.count == 32 else { throw MemoryVaultError.decryptFailed }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: masterKey), info: docsInfo, outputByteCount: 32)
    }

    /// The backup key of import rows in recovery-key mode.
    static func recoveryImportBackupKey(_ recoveryKey: String) -> SymmetricKey? {
        guard let raw = Base32.decode(recoveryKey), raw.count == 16 else { return nil }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: raw), info: recoveryImportInfo, outputByteCount: 32)
    }

    /// Seals one import-store row; same AAD shape and 8 KB ceiling as `seal`.
    static func sealImport(_ envelope: ImportEnvelope, id: UUID, version: Int, binding: String, key: SymmetricKey) throws -> Data {
        guard envelope.id == id else { throw MemoryVaultError.decryptFailed }
        return try sealRaw(try encoder.encode(envelope), id: id, version: version, binding: binding, key: key)
    }

    /// Opens one import-store row. Authentication failure (or `envelope.id != id` on a known member) throws
    /// `decryptFailed`; an authenticated row with no member this build knows returns `.opaque` (SPEC §2.1 rule 3).
    static func openImport(_ blob: Data, id: UUID, version: Int, binding: String, key: SymmetricKey) throws -> MemoryOpenResult<ImportEnvelope> {
        let plain = try openRaw(blob, id: id, version: version, binding: binding, key: key)
        guard let envelope = try? decoder.decode(ImportEnvelope.self, from: plain), let known = envelope.id else { return .opaque }
        guard known == id else { throw MemoryVaultError.decryptFailed }
        if let document = envelope.document, document.version != version { throw MemoryVaultError.decryptFailed }
        if let set = envelope.scheduleSet, set.version != version { throw MemoryVaultError.decryptFailed }
        return .envelope(envelope)
    }

    /// M5 tolerant open of a MAIN-store row (SPEC §2.1 rule 3): authentication failures, a swapped id and a version
    /// mismatch still throw `decryptFailed` (the vault stops); a row that authenticates but has no member this build
    /// knows, or a value it cannot decode (a future enum value), is `.opaque`.
    static func openTolerant(_ blob: Data, id: UUID, version: Int, binding: String, key: SymmetricKey) throws -> MemoryOpenResult<MemoryEnvelope> {
        let plain = try openRaw(blob, id: id, version: version, binding: binding, key: key)
        guard let envelope = try? decoder.decode(MemoryEnvelope.self, from: plain), let known = envelope.id else { return .opaque }
        guard known == id else { throw MemoryVaultError.decryptFailed }
        if let record = envelope.record, record.version != version { throw MemoryVaultError.decryptFailed }
        return .envelope(envelope)
    }

    /// AES-GCM open with the row AAD; any failure is `decryptFailed`.
    static func openRaw(_ blob: Data, id: UUID, version: Int, binding: String, key: SymmetricKey) throws -> Data {
        do {
            let box = try AES.GCM.SealedBox(combined: blob)
            return try AES.GCM.open(box, using: key, authenticating: aad(id: id, version: version, binding: binding))
        } catch {
            throw MemoryVaultError.decryptFailed
        }
    }

    /// AES-GCM seal of already-encoded plaintext (an opaque row re-sealed under another key keeps its bytes).
    static func sealRaw(_ plain: Data, id: UUID, version: Int, binding: String, key: SymmetricKey) throws -> Data {
        let box = try AES.GCM.seal(plain, using: key, nonce: AES.GCM.Nonce(), authenticating: aad(id: id, version: version, binding: binding))
        guard let combined = box.combined else { throw MemoryVaultError.decryptFailed }
        guard combined.count + 16 <= MemoryLimits.backupBlobBytes else { throw MemoryVaultError.tooLarge }
        return combined
    }

    /// Sealed size of an import envelope (T9 worst-case checks), without needing a key.
    static func sealedImportSize(_ envelope: ImportEnvelope) throws -> Int {
        // nonce 12 + ciphertext (= plaintext) + tag 16, framed with the 16-byte id.
        try encoder.encode(envelope).count + 12 + 16 + 16
    }
}

// MARK: - Backup framing

/// A backup blob is `id (16 bytes, clear) || nonce || ciphertext || tag`. The item id is a
/// random UUID (not content-derived, P3), and the server already stores it only inside a
/// document whose own id is random; the clear id lets a new phone build the AAD. The AAD still
/// binds id, version and workspace, so a swapped prefix fails to open.
enum MemoryBackupFraming {
    static func frame(id: UUID, sealed: Data) -> Data {
        withUnsafeBytes(of: id.uuid) { Data($0) } + sealed
    }

    static func unframe(_ blob: Data) -> (id: UUID, sealed: Data)? {
        guard blob.count > 16 else { return nil }
        let bytes = [UInt8](blob.prefix(16))
        let id = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                             bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        return (id, Data(blob.dropFirst(16)))
    }
}

// MARK: - Base32 (RFC 4648 alphabet, no padding)

enum Base32 {
    static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    static func encode(_ data: Data) -> String {
        var out = ""
        var buffer = 0, bits = 0
        for byte in data {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                out.append(alphabet[(buffer >> (bits - 5)) & 31])
                bits -= 5
            }
        }
        if bits > 0 { out.append(alphabet[(buffer << (5 - bits)) & 31]) }
        return out
    }

    /// Case-insensitive; spaces and dashes ignored (the key may be shown in groups).
    static func decode(_ text: String) -> Data? {
        var buffer = 0, bits = 0
        var out = Data()
        for ch in text.uppercased() where ch != " " && ch != "-" {
            guard let value = alphabet.firstIndex(of: ch) else { return nil }
            buffer = (buffer << 5) | value
            bits += 5
            if bits >= 8 {
                out.append(UInt8((buffer >> (bits - 8)) & 0xFF))
                bits -= 8
            }
            buffer &= (1 << bits) - 1
        }
        return out
    }
}
