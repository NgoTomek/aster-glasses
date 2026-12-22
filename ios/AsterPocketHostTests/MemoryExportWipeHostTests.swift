// Wipe fixes (26 Oct), audit: Settings › Memory › Export writes every note in plain text to a private folder in tmp
// (MemoryExportFiles, `aster-export-<UUID>`) and removes it when the share sheet closes. An app killed with the sheet open
// leaves it there. Forget everything now sweeps such folders, through the vault's onWipe hook AppModel+M5 registers
// (pinned in ForgetEverythingWiringTests). The app's own temporary folder, a real MemoryVault, synthetic notes only.
// Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class MemoryExportWipeHostTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() async throws {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    }

    private func makeVault() async throws -> MemoryVault {
        let suite = "memory-export-wipe-\(UUID().uuidString)"
        suites.append(suite)
        let vault = MemoryVault()
        vault.configure(MemoryVault.Dependencies(keys: ExportWipeKeys(), store: ExportWipeStore(), backup: nil, workspaceBinding: "ws",
                                                 defaults: try XCTUnwrap(UserDefaults(suiteName: suite))))
        await vault.unlock()
        XCTAssertEqual(vault.state, .ready)
        return vault
    }

    /// An export whose share sheet never closed is still in tmp with every note in plain text: Forget everything removes
    /// its folder, and nothing else in tmp.
    func testForgetEverythingRemovesAMemoryExportLeftInTmp() async throws {
        let bundle = MemoryExportBundle(json: Data(#"{"records":[{"text":"My gym locker is 214"}]}"#.utf8), jsonFileName: "",
                                        text: "My gym locker is 214", includesPlaces: false)
        let files = try MemoryExportFiles.write(bundle)
        let folder = try XCTUnwrap(files.urls.first?.deletingLastPathComponent())
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("not-an-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer {
            files.remove()
            try? FileManager.default.removeItem(at: other)
        }
        XCTAssertTrue(folder.lastPathComponent.hasPrefix(MemoryExportFiles.folderPrefix))
        XCTAssertTrue(String(decoding: try Data(contentsOf: files.urls[1]), as: UTF8.self).contains("My gym locker is 214"), "plain text")

        let vault = try await makeVault()
        vault.onWipe.append { MemoryExportFiles.removeLeftovers() }   // AppModel+M5's hook
        XCTAssertTrue(vault.beginForgetEverything())
        try await vault.forgetEverything()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "the plain copy of memory goes")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "only export folders")
    }
}

/// A memory key store for these tests: `destroy` drops the key and the next load makes a new one, as the Keychain does.
private final class ExportWipeKeys: MemoryKeyStore, @unchecked Sendable {
    private var key: Data?
    func loadOrCreateMasterKey() throws -> Data {
        if let key { return key }
        let new = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        key = new
        return new
    }
    func hasSyncedCopy() -> Bool { false }
    func setSyncedCopy(_ enabled: Bool) throws {}
    func adoptSyncedCopyIfPresent() throws -> Bool { false }
    func destroy() throws { key = nil }
}

/// The vault's rows in RAM for these tests.
private final class ExportWipeStore: MemoryBlobStore {
    private var rows: [UUID: MemoryBlobRow] = [:]
    func allRows() throws -> [MemoryBlobRow] { Array(rows.values) }
    func upsert(_ row: MemoryBlobRow) throws { rows[row.id] = row }
    func delete(id: UUID) throws { rows[id] = nil }
    func destroy() throws { rows = [:] }
}
