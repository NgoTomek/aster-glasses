// Patch M5 share inbox, READ side (docs/memory-import-m5/SPEC.md rev 2 §2.6, §3.1). Owner P1. Pure: Foundation,
// CryptoKit, Security constants and POSIX file calls. App and AsterPocketTests only: AsterShareExtension never
// compiles this file, so nothing the extension runs can open an item (T11 scans the extension's sources).
//
// - `InboxOpener`: opens an item file or the sealed meta with the app's inbox private key, in memory.
// - `InboxFolderRules`: which folders are drainable (`<UUID>/` with `job.json`), which are stale (`.tmp-` or no
//   `job.json`, older than 1 hour), and the `O_EXCL` claim marker.
// - `InboxDrainRule`: what happens to a job after `MemoryImporter.submit` answers.
// - `InboxJobMapping`: an opened job as an `ImportJob`.
// - `KeychainGroupRule`: the app-only Keychain access group pin (SPEC §2.6, T10).

import CryptoKit
import Foundation
import Security

enum InboxOpenError: Error, Equatable, Sendable {
    /// Wrong magic, bad framing, too large, or the ciphertext hash does not match the meta.
    case badFile
    /// HPKE / AES-GCM authentication failed (wrong key, swapped, truncated or corrupt). Never retried.
    case authentication
    case missingJobFile
    case badJobFile
}

struct InboxOpenedJob: Equatable, Sendable {
    var jobId: String
    var createdAt: Date
    var meta: InboxJobMeta
    /// Plaintext per item, in RAM only.
    var payloads: [Data]
}

enum InboxOpener {
    static func openItem(_ file: Data, key: P256.KeyAgreement.PrivateKey, jobId: String, itemIndex: Int) throws -> Data {
        guard file.count <= InboxFormat.maxItemFileBytes else { throw InboxOpenError.badFile }
        let bytes = [UInt8](file)
        let magic = [UInt8](InboxFormat.magic)
        guard bytes.count >= magic.count + 2, Array(bytes[0..<magic.count]) == magic else { throw InboxOpenError.badFile }
        var p = magic.count
        let encLen = Int(bytes[p]) << 8 | Int(bytes[p + 1])
        p += 2
        guard encLen > 0, bytes.count >= p + encLen else { throw InboxOpenError.badFile }
        let enc = Data(bytes[p..<(p + encLen)])
        p += encLen
        var recipient: HPKE.Recipient
        do {
            recipient = try HPKE.Recipient(privateKey: key, ciphersuite: InboxFormat.suite, info: InboxFormat.info,
                                           encapsulatedKey: enc)
        } catch { throw InboxOpenError.authentication }
        var out = Data()
        var chunk = 0
        var sawFinal = false
        while p < bytes.count {
            guard !sawFinal, bytes.count >= p + 4 else { throw InboxOpenError.badFile }
            let len = Int(bytes[p]) << 24 | Int(bytes[p + 1]) << 16 | Int(bytes[p + 2]) << 8 | Int(bytes[p + 3])
            p += 4
            guard len > 0, len <= InboxFormat.chunkBytes + 64, bytes.count >= p + len else { throw InboxOpenError.badFile }
            let ct = Data(bytes[p..<(p + len)])
            p += len
            let final = p == bytes.count
            do {
                out.append(try recipient.open(ct, authenticating: InboxFormat.chunkAAD(jobId: jobId, item: itemIndex,
                                                                                       chunk: chunk, final: final)))
            } catch { throw InboxOpenError.authentication }
            sawFinal = final
            chunk += 1
        }
        // An item always ends with a chunk sealed as final (an empty file is one empty final chunk).
        guard sawFinal else { throw InboxOpenError.badFile }
        return out
    }

    static func openMeta(_ base64: String, key: P256.KeyAgreement.PrivateKey, jobId: String) throws -> InboxJobMeta {
        guard let data = Data(base64Encoded: base64), data.count > 2 else { throw InboxOpenError.badJobFile }
        let bytes = [UInt8](data)
        let encLen = Int(bytes[0]) << 8 | Int(bytes[1])
        guard encLen > 0, bytes.count > 2 + encLen else { throw InboxOpenError.badJobFile }
        let enc = Data(bytes[2..<(2 + encLen)])
        let ct = Data(bytes[(2 + encLen)...])
        let json: Data
        do {
            var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: InboxFormat.suite, info: InboxFormat.info,
                                               encapsulatedKey: enc)
            json = try recipient.open(ct, authenticating: InboxFormat.metaAAD(jobId: jobId))
        } catch { throw InboxOpenError.authentication }
        guard let meta = try? JSONDecoder().decode(InboxJobMeta.self, from: json) else { throw InboxOpenError.badJobFile }
        return meta
    }

    /// Opens a committed job folder entirely in memory. Item files are named by index (never by the meta), and
    /// each file's hash is checked against the sealed meta before it is opened.
    /// The recipient-key fingerprint the extension wrote into `job.json` (nil for older jobs or an unreadable file).
    static func jobKeyId(at dir: URL) -> String? {
        guard let raw = try? Data(contentsOf: dir.appendingPathComponent(InboxFormat.jobFile)),
              let job = try? JSONDecoder().decode(InboxJobFile.self, from: raw) else { return nil }
        return job.keyId
    }

    static func openJob(at dir: URL, key: P256.KeyAgreement.PrivateKey) throws -> InboxOpenedJob {
        let jobId = dir.lastPathComponent
        guard InboxFormat.isJobId(jobId) else { throw InboxOpenError.badJobFile }
        guard let raw = try? Data(contentsOf: dir.appendingPathComponent(InboxFormat.jobFile)) else {
            throw InboxOpenError.missingJobFile
        }
        guard let job = try? JSONDecoder().decode(InboxJobFile.self, from: raw), job.v == InboxFormat.version,
              job.jobId == jobId, job.items > 0, job.items <= InboxFormat.maxImages + InboxFormat.maxPDFs + 8,
              let createdAt = InboxFormat.date(fromISO: job.createdAt) else { throw InboxOpenError.badJobFile }
        let meta = try openMeta(job.sealedMeta, key: key, jobId: jobId)
        guard meta.items.count == job.items else { throw InboxOpenError.badJobFile }
        var payloads: [Data] = []
        for (index, item) in meta.items.enumerated() {
            let url = dir.appendingPathComponent(InboxFormat.itemFileName(index))
            guard let file = try? Data(contentsOf: url) else { throw InboxOpenError.badFile }
            guard InboxFormat.hex(SHA256.hash(data: file)) == item.cipherSha256 else { throw InboxOpenError.badFile }
            let plain = try openItem(file, key: key, jobId: jobId, itemIndex: index)
            guard plain.count == item.bytes, InboxFormat.hex(SHA256.hash(data: plain)) == item.sha256 else {
                throw InboxOpenError.badFile
            }
            payloads.append(plain)
        }
        return InboxOpenedJob(jobId: jobId, createdAt: createdAt, meta: meta, payloads: payloads)
    }
}

struct InboxScan: Equatable, Sendable {
    /// `<UUID>/` folders with `job.json`, oldest first. Only these are ever drained.
    var committed: [URL] = []
    /// `.tmp-…` folders, and job folders without `job.json`, older than `InboxFormat.tmpMaxAge`: removed.
    var stale: [URL] = []
    /// Not drainable yet (a `.tmp-` or a folder without `job.json` younger than an hour): left alone.
    var pending: [URL] = []
}

enum InboxFolderRules {
    static func inbox(in container: URL) -> URL {
        container.appendingPathComponent(InboxFormat.inboxFolder, isDirectory: true)
    }

    static func scan(inbox: URL, now: Date, fileManager fm: FileManager = .default) -> InboxScan {
        var scan = InboxScan()
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey]
        guard let entries = try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: keys, options: []) else {
            return scan
        }
        var committed: [(URL, Date)] = []
        for url in entries {
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isDirectory == true else { continue }
            let name = url.lastPathComponent
            let modified = values?.contentModificationDate ?? now
            let old = now.timeIntervalSince(modified) > InboxFormat.tmpMaxAge
            let hasJob = fm.fileExists(atPath: url.appendingPathComponent(InboxFormat.jobFile).path)
            if name.hasPrefix(InboxFormat.tmpPrefix) || !InboxFormat.isJobId(name) || !hasJob {
                if old && (name.hasPrefix(InboxFormat.tmpPrefix) || InboxFormat.isJobId(name)) {
                    scan.stale.append(url)
                } else {
                    scan.pending.append(url)
                }
                continue
            }
            committed.append((url, modified))
        }
        scan.committed = committed.sorted { $0.1 == $1.1 ? $0.0.lastPathComponent < $1.0.lastPathComponent : $0.1 < $1.1 }
            .map(\.0)
        return scan
    }

    /// Claims a job with an `O_EXCL` marker holding this process's token. A marker with the same token means a
    /// drain in this process holds it (refused). A marker with another token was left by a process that died
    /// mid-drain (only the app drains), so it is replaced once, again with `O_EXCL`.
    static func claim(job: URL, token: String) -> Bool {
        let marker = job.appendingPathComponent(InboxFormat.claimFile)
        if create(marker, token: token) { return true }
        guard let held = try? String(contentsOf: marker, encoding: .utf8) else { return false }
        if held == token { return false }
        try? FileManager.default.removeItem(at: marker)
        return create(marker, token: token)
    }

    static func release(job: URL) {
        try? FileManager.default.removeItem(at: job.appendingPathComponent(InboxFormat.claimFile))
    }

    private static func create(_ marker: URL, token: String) -> Bool {
        let fd = open(marker.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return false }
        let bytes = Array(token.utf8)
        let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        _ = fsync(fd)
        close(fd)
        return written == bytes.count
    }
}

enum InboxDisposition: Equatable, Sendable {
    /// The document committed (or the bytes were already saved): delete the job folder.
    case delete
    /// Keep the ciphertext for a later drain (memory off, full, a transient failure); release the claim.
    case keep
}

enum InboxDrainRule {
    static func disposition(_ result: ImportAccept) -> InboxDisposition {
        switch result {
        case .accepted, .alreadySaved, .rereading:
            return .delete
        case .refused(let why):
            switch why {
            // These can never succeed on a retry: the job would sit in the inbox forever.
            case .tooMany, .tooLarge, .unsupported: return .delete
            case .memoryOff, .documentsFull, .failed, .unknown: return .keep
            }
        }
    }

    /// Review fix: an accepted job is deleted only when the importer holds every item's bytes (`durable`); otherwise
    /// the ciphertext stays for the next drain (the same-bytes rule then finds the documents, so nothing doubles).
    static func disposition(_ result: ImportAccept, durable: Bool) -> InboxDisposition {
        let base = disposition(result)
        guard base == .delete else { return .keep }
        if case .refused = result { return .delete }
        return durable ? .delete : .keep
    }

    /// An item that fails authentication can never be opened (the key changed, or it is corrupt): delete it.
    static func disposition(_ error: InboxOpenError) -> InboxDisposition {
        switch error {
        case .authentication, .badFile, .badJobFile: return .delete
        case .missingJobFile: return .keep
        }
    }
}

enum InboxJobMapping {
    /// The opened job as an `ImportJob` (origin `share`). Text and URL items carry strings; files carry bytes.
    static func importJob(_ opened: InboxOpenedJob) -> ImportJob? {
        guard let id = UUID(uuidString: opened.jobId) else { return nil }
        var items: [ImportJobItem] = []
        for (meta, data) in zip(opened.meta.items, opened.payloads) {
            let kind = DocKind(rawValue: meta.kind) ?? .unknown
            var item = ImportJobItem(kind: kind, uti: meta.uti, name: meta.name, data: nil, fileURL: nil, text: nil,
                                     url: nil, sha256: meta.sha256)
            if meta.uti == InboxFormat.webPageUTI || meta.uti == InboxFormat.webPageSignInUTI {
                guard let page = try? JSONDecoder().decode(InboxWebPage.self, from: data) else { continue }
                item.kind = .url
                item.url = page.url
                item.text = page.text
                item.name = page.title
            } else {
                switch kind {
                case .text: item.text = String(decoding: data, as: UTF8.self)
                case .url: item.url = String(decoding: data, as: UTF8.self)
                default: item.data = data
                }
            }
            items.append(item)
        }
        guard !items.isEmpty else { return nil }
        return ImportJob(id: id, origin: opened.meta.origin.isEmpty ? InboxFormat.origin : opened.meta.origin,
                         createdAt: opened.createdAt, timezone: opened.meta.timezone, items: items,
                         textTruncated: opened.meta.textTruncated, inboxJobId: opened.jobId)
    }
}

/// SPEC §2.6: every app Keychain item this build owns is pinned to the app's own identifier group
/// (`<team>.app.aster.pocket`), never a shared group. The team prefix comes from a probe item's attributes.
enum KeychainGroupRule {
    static let appIdentifier = "app.aster.pocket"

    /// The app-only group, given the access group a probe item landed in (`TEAMID.app.aster.pocket`, or the first
    /// `keychain-access-groups` entry if one is ever added). nil if the probe's group has no team prefix.
    static func appGroup(fromProbeGroup probe: String?) -> String? {
        guard let probe, let dot = probe.firstIndex(of: "."), dot != probe.startIndex else { return nil }
        return String(probe[..<dot]) + "." + appIdentifier
    }

    /// The query with `kSecAttrAccessGroup` pinned (unchanged when the group could not be read yet).
    static func pinned(_ query: [String: Any], group: String?) -> [String: Any] {
        guard let group else { return query }
        var q = query
        q[kSecAttrAccessGroup as String] = group
        return q
    }

    /// Diagnostics: true when the master key item's reported group is the app-only group.
    static func isAppOnly(_ reported: String?) -> Bool {
        guard let reported, let expected = appGroup(fromProbeGroup: reported) else { return false }
        return reported == expected
    }

    /// The entitlements rule (T10): no `keychain-access-groups`, or the app's own group first.
    static func entitlementsAllowed(_ plist: [String: Any]) -> Bool {
        guard let groups = plist["keychain-access-groups"] else { return true }
        guard let list = groups as? [String], let first = list.first else { return false }
        return first == "$(AppIdentifierPrefix)" + appIdentifier || first.hasSuffix("." + appIdentifier)
    }
}
