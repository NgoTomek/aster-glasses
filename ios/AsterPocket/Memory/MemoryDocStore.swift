// Patch M5 encrypted originals (docs/memory-import-m5/SPEC.md rev 2 §2.3, §7). Owner P5. App-only.
//
// `Application Support/MemoryDocs/<docId>.bin` = AES-GCM(original bytes) under `HKDF(MK, "aster-memory-docs-v1")`
// (`MemoryVault.docsKey`), AAD = the document id. Local only: excluded from device backup, never pushed. <= 25 MB each
// and 1 GB in total (the oldest are pruned; the document keeps its rows with `originalStored = false`). Forget
// everything deletes the folder (`wipe`, registered on `MemoryVault.onWipe`). No plaintext of a document waits on disk.
// Nothing here logs titles or contents (sizes and counts only).

import CryptoKit
import Foundation

@MainActor
final class MemoryDocStore {
    static let maxBytes = 25 * 1024 * 1024
    static let totalBytes = 1024 * 1024 * 1024
    static let folderName = "MemoryDocs"

    let directory: URL
    private let key: @MainActor () -> SymmetricKey?

    init(directory: URL? = nil, key: @escaping @MainActor () -> SymmetricKey?) {
        self.directory = directory ?? (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory).appendingPathComponent(Self.folderName, isDirectory: true)
        self.key = key
    }

    private func url(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString.lowercased() + ".bin") }

    private static func aad(_ id: UUID) -> Data { withUnsafeBytes(of: id.uuid) { Data($0) } }

    /// Encrypts and writes the original. False when it is too large, the key is not available, or the write failed.
    @discardableResult
    func store(_ data: Data, docId: UUID) -> Bool {
        guard data.count <= Self.maxBytes, let key = key() else { return false }
        do {
            try prepareDirectory()
            let box = try AES.GCM.seal(data, using: key, nonce: AES.GCM.Nonce(), authenticating: Self.aad(docId))
            guard let sealed = box.combined else { return false }
            try sealed.write(to: url(docId), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }

    /// The decrypted original, or nil (missing, pruned, wrong key).
    func load(docId: UUID) -> Data? {
        guard let key = key(), let sealed = try? Data(contentsOf: url(docId)),
              let box = try? AES.GCM.SealedBox(combined: sealed),
              let plain = try? AES.GCM.open(box, using: key, authenticating: Self.aad(docId)) else { return nil }
        return plain
    }

    func has(docId: UUID) -> Bool { FileManager.default.fileExists(atPath: url(docId).path) }

    func delete(docId: UUID) {
        try? FileManager.default.removeItem(at: url(docId))
    }

    /// Forget everything: the whole folder.
    func wipe() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Keeps the folder under 1 GB, oldest first. Returns the ids whose originals were removed.
    func prune(limit: Int = MemoryDocStore.totalBytes) -> [UUID] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else {
            return []
        }
        var entries: [(id: UUID, url: URL, size: Int, date: Date)] = files.compactMap { file in
            guard file.pathExtension == "bin", let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return (id, file, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.size }
        guard total > limit else { return [] }
        entries.sort { $0.date < $1.date }
        var removed: [UUID] = []
        for entry in entries where total > limit {
            try? fm.removeItem(at: entry.url)
            total -= entry.size
            removed.append(entry.id)
        }
        return removed
    }

    private func prepareDirectory() throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: directory.path) else { return }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var dir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
    }
}
