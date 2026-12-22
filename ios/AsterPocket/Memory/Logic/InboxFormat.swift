// Patch M5 share inbox format (docs/memory-import-m5/SPEC.md rev 2 §2.6, §3.1). Owner P1. Pure: Foundation, CryptoKit
// and POSIX file calls only. Compiled into three targets: the app, AsterPocketTests and AsterShareExtension.
//
// The extension writes, the app reads. This file holds only the WRITE side and the shared constants: the extension
// gets the app's inbox PUBLIC key from the App Group and nothing else. The read side (opening, claims, drain rules)
// lives in the app-only drain logic file, which the extension never compiles (T11 scans the extension's sources).
//
// On disk (App Group container):
//   inbox-key.pub                      the app's inbox public key, X9.63 (65 bytes)
//   Inbox/.tmp-<jobId>/                being written; never read; removed after 1 hour
//   Inbox/<jobId>/item-<n>.bin         one sealed item each (below)
//   Inbox/<jobId>/job.json             written LAST, then the folder is renamed from .tmp-<jobId>
//   Inbox/<jobId>/claimed              the app's O_EXCL claim marker (app only)
//
// Item file: "AIB1" | UInt16 BE length of the HPKE encapsulated key | encapsulated key |
//            repeated { UInt32 BE length | HPKE ciphertext of <= 1 MiB plaintext }.
// One HPKE sender per item (suite P256_SHA256_AES_GCM_256), sequential seals. Each chunk's AAD binds the job id,
// item index, chunk index and a final flag, so a swapped, reordered, dropped or truncated chunk fails to open.
// Plaintext never touches disk: the extension streams 1 MiB at a time from the provider's file into the sealer.

import CryptoKit
import Foundation

enum InboxFormat {
    static let version = 1
    /// App Group shared by AsterPocket and AsterShareExtension (both entitlements files).
    static let appGroup = "group.app.aster.pocket.inbox"
    /// Darwin notification the extension posts after the atomic rename.
    static let darwinName = "app.aster.pocket.inbox"
    static let inboxFolder = "Inbox"
    static let publicKeyFile = "inbox-key.pub"
    static let jobFile = "job.json"
    static let claimFile = "claimed"
    static let tmpPrefix = ".tmp-"
    static let origin = "share"

    static let chunkBytes = 1 << 20
    static let magic = Data("AIB1".utf8)
    static let suite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256
    static let info = Data("aster-inbox-v1".utf8)

    /// `.tmp-` folders and folders without `job.json` older than this are removed by the app.
    static let tmpMaxAge: TimeInterval = 3_600
    static let maxImages = 10
    static let maxPDFs = 3
    static let maxPDFBytes = 25 * 1024 * 1024
    /// Images whose long side is over this are downscaled with ImageIO before sealing.
    static let maxImagePixels = 4_096
    /// Shared text and preprocessed page text are cut here (`textTruncated`), the JS preprocessor's own cap.
    static let maxTextChars = 200_000
    /// Upper bound of one item file the app agrees to open (largest PDF plus framing).
    static let maxItemFileBytes = maxPDFBytes + 2 * 1024 * 1024

    /// Item UTIs for a Safari page preprocessed by `AsterPreprocess.js` (the payload is `InboxWebPage` JSON).
    /// The sign-in variant marks `hasPassword` (SPEC §3.4 login detection), so it survives the `ImportJobItem` map.
    static let webPageUTI = "app.aster.web-page"
    static let webPageSignInUTI = "app.aster.web-page.sign-in"

    static func itemFileName(_ index: Int) -> String { "item-\(index).bin" }

    static func chunkAAD(jobId: String, item: Int, chunk: Int, final: Bool) -> Data {
        Data("aster-inbox-v1|\(jobId)|\(item)|\(chunk)|\(final ? 1 : 0)".utf8)
    }

    static func metaAAD(jobId: String) -> Data {
        Data("aster-inbox-v1|meta|\(jobId)".utf8)
    }

    /// A committed job folder is named by an upper-case UUID string; anything else (`.tmp-…`, stray files) is not.
    static func isJobId(_ name: String) -> Bool {
        guard let uuid = UUID(uuidString: name) else { return false }
        return uuid.uuidString == name
    }

    static func publicKey(from data: Data) throws -> P256.KeyAgreement.PublicKey {
        do { return try P256.KeyAgreement.PublicKey(x963Representation: data) } catch { throw InboxFormatError.noKey }
    }

    /// Review fix: a short fingerprint of the inbox public key, written into `job.json`, so the app can tell a job
    /// sealed to an older key (a device restore brings back `inbox-key.pub` without its private key) from corruption.
    static func keyId(_ key: P256.KeyAgreement.PublicKey) -> String {
        String(hex(SHA256.hash(data: key.x963Representation)).prefix(16))
    }

    /// Review fix: the inbox key file and the Inbox folder never go into a device backup (the private key is
    /// this-device-only, so a restored public key would seal shares nothing can open).
    static func excludeFromBackup(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try? target.setResourceValues(values)
    }

    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    static func date(fromISO string: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: string) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: string)
    }

    static func uint16BE(_ v: Int) -> Data { Data([UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]) }
    static func uint32BE(_ v: Int) -> Data {
        Data([UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)])
    }
}

/// Share sheet lines (SPEC §8). The extension shows exactly these; P2/tests pin them.
enum InboxShareLine {
    static let sent = "Sent to Aster"
    static let copyFailed = "Couldn't send · Try again"
    static let tooMany = "Too many items · Up to 10 photos"
    static let pdfTooLarge = "PDF too large · Up to 25 MB"
    static let noKey = "Open Aster once, then share again"
    /// Review fix: any item over the size the app agrees to open is refused before it is sealed.
    static let fileTooLarge = "File too large · Up to 25 MB"
}

enum InboxFormatError: Error, Equatable, Sendable {
    /// `inbox-key.pub` missing or unreadable: "Open Aster once, then share again".
    case noKey
    case tooMany
    case pdfTooLarge
    /// A non-PDF item over `InboxFormat.maxPDFBytes` (the app would refuse to open it).
    case fileTooLarge
    /// A write, fsync, re-hash or rename failed: "Couldn't send · Try again".
    case ioFailed
    case hashMismatch
    case badFile
    case nothingToSend

    var line: String {
        switch self {
        case .noKey: return InboxShareLine.noKey
        case .tooMany: return InboxShareLine.tooMany
        case .pdfTooLarge: return InboxShareLine.pdfTooLarge
        case .fileTooLarge: return InboxShareLine.fileTooLarge
        case .ioFailed, .hashMismatch, .badFile, .nothingToSend: return InboxShareLine.copyFailed
        }
    }
}

/// One item inside the sealed meta (SPEC §3.1: `{kind, uti, bytes, sha256, name}`, plus the ciphertext hash the
/// app checks before opening).
struct InboxItemMeta: Codable, Equatable, Sendable {
    /// `DocKind` raw value ("image", "pdf", "text", "url", "ical").
    var kind: String
    var uti: String
    /// Plaintext byte count.
    var bytes: Int
    /// Hex SHA-256 of the plaintext (the importer's same-bytes rule).
    var sha256: String
    var name: String?
    /// Hex SHA-256 of the item file as written (re-hashed by the extension before commit, by the app before open).
    var cipherSha256: String
}

/// Sealed inside `job.json` (`sealedMeta`): nothing about the content is readable from the App Group.
struct InboxJobMeta: Codable, Equatable, Sendable {
    var timezone: String
    var items: [InboxItemMeta]
    var origin: String
    var textTruncated: Bool
}

/// `job.json`: `{v:1, jobId, createdAt, items: n, sealedMeta}`.
struct InboxJobFile: Codable, Equatable, Sendable {
    var v: Int
    var jobId: String
    /// ISO 8601.
    var createdAt: String
    var items: Int
    /// Base64 of UInt16 BE encapsulated-key length | encapsulated key | HPKE ciphertext of `InboxJobMeta` JSON.
    var sealedMeta: String
    /// `InboxFormat.keyId` of the public key the job was sealed to (review fix; absent in older jobs).
    var keyId: String? = nil
}

/// Payload of a `webPageUTI` item: what `AsterPreprocess.js` returned from the wearer's own signed-in page.
struct InboxWebPage: Codable, Equatable, Sendable {
    var title: String
    var url: String
    var text: String
    var hasPassword: Bool
}

/// Streams one item through one HPKE sender.
struct InboxItemSealer {
    private var sender: HPKE.Sender
    let jobId: String
    let itemIndex: Int
    private(set) var chunkIndex = 0
    private(set) var finished = false

    init(recipient: P256.KeyAgreement.PublicKey, jobId: String, itemIndex: Int) throws {
        sender = try HPKE.Sender(recipientKey: recipient, ciphersuite: InboxFormat.suite, info: InboxFormat.info)
        self.jobId = jobId
        self.itemIndex = itemIndex
    }

    /// Magic, encapsulated-key length and encapsulated key.
    var header: Data {
        var d = InboxFormat.magic
        d.append(InboxFormat.uint16BE(sender.encapsulatedKey.count))
        d.append(sender.encapsulatedKey)
        return d
    }

    /// Seals one chunk (<= 1 MiB) and returns it length-prefixed. The last chunk must be sealed with `final: true`.
    mutating func seal(_ plaintext: Data, final: Bool) throws -> Data {
        precondition(!finished && plaintext.count <= InboxFormat.chunkBytes)
        let aad = InboxFormat.chunkAAD(jobId: jobId, item: itemIndex, chunk: chunkIndex, final: final)
        let ct = try sender.seal(plaintext, authenticating: aad)
        chunkIndex += 1
        finished = final
        var out = InboxFormat.uint32BE(ct.count)
        out.append(ct)
        return out
    }

    /// One-shot seal of the job meta (its own sender).
    static func sealMeta(_ meta: InboxJobMeta, recipient: P256.KeyAgreement.PublicKey, jobId: String) throws -> String {
        var sender = try HPKE.Sender(recipientKey: recipient, ciphersuite: InboxFormat.suite, info: InboxFormat.info)
        let json = try JSONEncoder().encode(meta)
        let ct = try sender.seal(json, authenticating: InboxFormat.metaAAD(jobId: jobId))
        var d = InboxFormat.uint16BE(sender.encapsulatedKey.count)
        d.append(sender.encapsulatedKey)
        d.append(ct)
        return d.base64EncodedString()
    }
}

/// Writes one share job with the atomic commit of SPEC §3.1: `.tmp-<jobId>/`, each item fsynced and re-hashed,
/// `job.json` last, folder fsynced, renamed to `<jobId>/`. Not thread-safe: the extension adds items one by one.
final class InboxJobWriter: @unchecked Sendable {
    let inbox: URL
    let jobId: String
    let createdAt: Date
    let tmpDir: URL
    private let recipient: P256.KeyAgreement.PublicKey
    private(set) var items: [InboxItemMeta] = []
    private(set) var committed = false

    /// Reads the public key from `container/inbox-key.pub`. Throws `.noKey` if the app has not made one yet.
    static func publicKey(container: URL) throws -> P256.KeyAgreement.PublicKey {
        let url = container.appendingPathComponent(InboxFormat.publicKeyFile)
        guard let data = try? Data(contentsOf: url) else { throw InboxFormatError.noKey }
        return try InboxFormat.publicKey(from: data)
    }

    init(container: URL, recipient: P256.KeyAgreement.PublicKey, jobId: UUID = UUID(), now: Date = Date()) throws {
        inbox = container.appendingPathComponent(InboxFormat.inboxFolder, isDirectory: true)
        self.jobId = jobId.uuidString
        createdAt = now
        tmpDir = inbox.appendingPathComponent(InboxFormat.tmpPrefix + jobId.uuidString, isDirectory: true)
        self.recipient = recipient
        do {
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        } catch { throw InboxFormatError.ioFailed }
        InboxFormat.excludeFromBackup(inbox)
    }

    /// Streams a file (1 MiB reads, one-chunk lookahead for the final flag). Call inside the provider's handler,
    /// before the temporary URL disappears.
    func addFile(at url: URL, kind: String, uti: String, name: String?) throws {
        guard let input = try? FileHandle(forReadingFrom: url) else { throw InboxFormatError.ioFailed }
        defer { try? input.close() }
        try write(kind: kind, uti: uti, name: name) { () throws -> Data in
            do { return try input.read(upToCount: InboxFormat.chunkBytes) ?? Data() } catch { throw InboxFormatError.ioFailed }
        }
    }

    /// Seals bytes already in memory (text, a URL, a downscaled image).
    func addData(_ data: Data, kind: String, uti: String, name: String?) throws {
        var offset = 0
        try write(kind: kind, uti: uti, name: name) { () -> Data in
            guard offset < data.count else { return Data() }
            let end = min(offset + InboxFormat.chunkBytes, data.count)
            defer { offset = end }
            return data.subdata(in: offset..<end)
        }
    }

    private func write(kind: String, uti: String, name: String?, next: () throws -> Data) throws {
        precondition(!committed)
        let index = items.count
        let fileURL = tmpDir.appendingPathComponent(InboxFormat.itemFileName(index))
        guard FileManager.default.createFile(atPath: fileURL.path, contents: nil),
              let out = try? FileHandle(forWritingTo: fileURL) else { throw InboxFormatError.ioFailed }
        var plainHash = SHA256()
        var cipherHash = SHA256()
        var bytes = 0
        do {
            var sealer = try InboxItemSealer(recipient: recipient, jobId: jobId, itemIndex: index)
            let header = sealer.header
            cipherHash.update(data: header)
            try out.write(contentsOf: header)
            var current = try next()
            while true {
                let following = current.isEmpty ? Data() : try next()
                let final = following.isEmpty
                plainHash.update(data: current)
                bytes += current.count
                // Review fix: never seal an item the app would refuse to open (`maxItemFileBytes`).
                if bytes > InboxFormat.maxPDFBytes { throw kind == "pdf" ? InboxFormatError.pdfTooLarge : InboxFormatError.fileTooLarge }
                let sealed = try sealer.seal(current, final: final)
                cipherHash.update(data: sealed)
                try out.write(contentsOf: sealed)
                if final { break }
                current = following
            }
            try out.synchronize()
            try out.close()
        } catch let e as InboxFormatError {
            try? out.close()
            throw e
        } catch {
            try? out.close()
            throw InboxFormatError.ioFailed
        }
        let cipherSha = InboxFormat.hex(cipherHash.finalize())
        // Re-read and re-hash what reached the disk.
        guard try Self.hashFile(fileURL) == cipherSha else { throw InboxFormatError.hashMismatch }
        items.append(InboxItemMeta(kind: kind, uti: uti, bytes: bytes, sha256: InboxFormat.hex(plainHash.finalize()),
                                   name: name, cipherSha256: cipherSha))
    }

    /// Writes `job.json` last, fsyncs the folder and renames it into place. Returns the committed folder.
    @discardableResult
    func commit(timezone: String, textTruncated: Bool) throws -> URL {
        precondition(!committed)
        guard !items.isEmpty else { throw InboxFormatError.nothingToSend }
        let meta = InboxJobMeta(timezone: timezone, items: items, origin: InboxFormat.origin, textTruncated: textTruncated)
        let job = InboxJobFile(v: InboxFormat.version, jobId: jobId, createdAt: InboxFormat.iso(createdAt),
                               items: items.count,
                               sealedMeta: try InboxItemSealer.sealMeta(meta, recipient: recipient, jobId: jobId),
                               keyId: InboxFormat.keyId(recipient))
        let dest = inbox.appendingPathComponent(jobId, isDirectory: true)
        do {
            let json = try JSONEncoder().encode(job)
            let jobURL = tmpDir.appendingPathComponent(InboxFormat.jobFile)
            guard FileManager.default.createFile(atPath: jobURL.path, contents: nil),
                  let h = try? FileHandle(forWritingTo: jobURL) else { throw InboxFormatError.ioFailed }
            try h.write(contentsOf: json)
            try h.synchronize()
            try h.close()
            guard Self.fsyncDirectory(tmpDir) else { throw InboxFormatError.ioFailed }
            try FileManager.default.moveItem(at: tmpDir, to: dest)
            _ = Self.fsyncDirectory(inbox)
        } catch let e as InboxFormatError {
            throw e
        } catch {
            throw InboxFormatError.ioFailed
        }
        committed = true
        return dest
    }

    /// Removes the temporary folder after a failure (the app would also remove it after 1 hour).
    func abandon() {
        guard !committed else { return }
        try? FileManager.default.removeItem(at: tmpDir)
    }

    static func hashFile(_ url: URL) throws -> String {
        guard let h = try? FileHandle(forReadingFrom: url) else { throw InboxFormatError.ioFailed }
        defer { try? h.close() }
        var hash = SHA256()
        while true {
            let chunk: Data
            do { chunk = try h.read(upToCount: InboxFormat.chunkBytes) ?? Data() } catch { throw InboxFormatError.ioFailed }
            if chunk.isEmpty { break }
            hash.update(data: chunk)
        }
        return InboxFormat.hex(hash.finalize())
    }

    static func fsyncDirectory(_ url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return fsync(fd) == 0
    }
}
