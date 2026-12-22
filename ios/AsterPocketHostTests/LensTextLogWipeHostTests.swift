// Wipe fixes (26 Oct), item 1: Forget everything deletes the lens text log at once (Developer › Lens text log: every
// frame's words, sealed under a key from the memory master key, kept 7 days). Through the REAL LensController and a real
// MemoryVault: frames reach the log as LensDisplay reports a send (`onTransmit`; the stand-in display never calls it), the
// vault's wipe runs the hook AppModel+M5 registers (pinned in ForgetEverythingWiringTests), and the log's key comes from the
// key store the wipe destroys. Memory off leaves the log alone. Synthetic words only. Nothing here is hardware-verified.

import CryptoKit
import XCTest
@testable import AsterPocket

@MainActor
final class LensTextLogWipeHostTests: XCTestCase {
    private var dir: URL!
    private var suites: [String] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("lens-text-wipe-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    }

    // MARK: Helpers

    /// The log's own files in the test folder.
    private func logFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix(LensTextLog.filePrefix) }.sorted()
    }

    /// What a log opened with `master`'s key reads in the test folder.
    private func entries(master: Data) -> [LensTextLogEntry] {
        LensTextLog(directory: dir, key: LensTextLog.deriveKey(masterKey: master)).entries()
    }

    /// A LensController whose log lives in the test folder, keyed from `keys` (the app: the Keychain's master key).
    private func makeLens(keys: WipeHostKeys) -> (LensController, LensDisplay) {
        let display = LensDisplay()
        display.debugAcceptSendsForTests = true
        let lens = LensController(display: display)
        lens.textLogDirectory = dir
        lens.textLogMasterKey = { try keys.loadOrCreateMasterKey() }
        lens.textLogExportDirectory = dir.appendingPathComponent("tmp", isDirectory: true)
        try? FileManager.default.createDirectory(at: lens.textLogExportDirectory, withIntermediateDirectories: true)
        return (lens, display)
    }

    /// A real vault on `keys` (the same key store the lens text log reads), unlocked.
    private func makeVault(keys: WipeHostKeys) async throws -> MemoryVault {
        let suite = "lens-text-wipe-\(UUID().uuidString)"
        suites.append(suite)
        let vault = MemoryVault()
        vault.configure(MemoryVault.Dependencies(keys: keys, store: WipeHostStore(), backup: nil, workspaceBinding: "ws",
                                                 defaults: try XCTUnwrap(UserDefaults(suiteName: suite))))
        await vault.unlock()
        XCTAssertEqual(vault.state, .ready)
        return vault
    }

    private func card(_ id: String, value: String, label: String) -> LensFrame {
        LensFrames.card(id: id, .fact(value: value, label: label, provenance: nil, image: nil), rail: LensRail(.listening, primary: .done))
    }

    /// A frame reached the SDK, as LensDisplay reports it to the controller.
    private func transmit(_ display: LensDisplay, _ frame: LensFrame) {
        display.onTransmit?(LensTransmitRecord(frame: frame, meta: LensSendMeta(why: "content"),
                                               completedAt: Double(ProbeClock.monoNs()) / 1e9, replacedOnScreenMs: nil))
    }

    // MARK: Tests

    /// Forget everything, run as Settings › Memory runs it, deletes every day's file at once; the card on the lens at that
    /// moment is not written back by an identical re-send (the controller keeps no copy of the words it logged), and the
    /// next card is sealed under the NEW master key: the log object holding the destroyed key's key went too.
    func testForgetEverythingDeletesTheLensTextLogAtOnce() async throws {
        let keys = WipeHostKeys()
        let (lens, display) = makeLens(keys: keys)
        let vault = try await makeVault(keys: keys)
        vault.onWipe.append { [weak lens] in lens?.forgetEverything() }   // AppModel+M5's hook
        let before = try keys.loadOrCreateMasterKey()
        transmit(display, card("a_1", value: "£4.05", label: "Pret flat white"))
        transmit(display, card("a_2", value: "214", label: "Gym locker"))
        XCTAssertEqual(entries(master: before).map(\.frameId), ["a_1", "a_2"], "both cards are in the log")
        XCTAssertFalse(logFiles().isEmpty)

        XCTAssertTrue(vault.beginForgetEverything())
        try await vault.forgetEverything()
        XCTAssertEqual(logFiles(), [], "every day's file is gone at once, not at the next launch")
        XCTAssertTrue(entries(master: before).isEmpty)

        transmit(display, card("a_2", value: "214", label: "Gym locker"))   // the card still up, re-sent as it is
        XCTAssertEqual(logFiles(), [], "the card on the lens at the wipe is not written into the new log")

        let after = try keys.loadOrCreateMasterKey()
        XCTAssertNotEqual(after, before, "the wipe destroyed the master key; the vault made a new one")
        transmit(display, card("a_3", value: "13°", label: "London · cloudy"))
        XCTAssertEqual(entries(master: after).map(\.frameId), ["a_3"], "the next card is sealed under the new master key")
        XCTAssertEqual(entries(master: after).first?.strings.contains("London · cloudy"), true)
        XCTAssertTrue(entries(master: before).isEmpty, "nothing more under the destroyed key")
    }

    /// Fails closed: a log an earlier run wrote is deleted too, though this run never opened it and the Keychain cannot be
    /// read (the files go by name, without the key).
    func testForgetEverythingDeletesALogThisRunNeverOpenedWithoutTheKey() async throws {
        let earlier = LensTextLog(directory: dir, key: LensTextLog.deriveKey(masterKey: Data(repeating: 7, count: 32)))
        XCTAssertTrue(earlier.append(LensTextLogEntry(wall: Date().addingTimeInterval(-86_400), frameId: "a_9", kind: "fact",
                                                      screen: "answer", origin: .tool, strings: ["Leeds return", "£28.60"],
                                                      imagePx: nil, imageBytes: nil, why: "content")))
        XCTAssertEqual(logFiles().count, 1)
        let (lens, _) = makeLens(keys: WipeHostKeys())
        lens.textLogMasterKey = { throw MemoryVaultError.locked }
        let vault = try await makeVault(keys: WipeHostKeys())
        vault.onWipe.append { [weak lens] in lens?.forgetEverything() }
        XCTAssertTrue(vault.beginForgetEverything())
        try await vault.forgetEverything()
        XCTAssertEqual(logFiles(), [], "deleted without opening it")
    }

    /// The decision: Memory off (`MemoryVault.lockDown`, as AppModel.memorySettingsChanged runs it) leaves the lens text log
    /// alone. It is the lens's developer log, with its own switch and Delete, written with Memory on or off, and Memory off
    /// locks every store without deleting any (the archive, History and the journal stay too).
    func testMemoryOffLeavesTheLensTextLog() async throws {
        let keys = WipeHostKeys()
        let (lens, display) = makeLens(keys: keys)
        let vault = try await makeVault(keys: keys)
        vault.onWipe.append { [weak lens] in lens?.forgetEverything() }
        let master = try keys.loadOrCreateMasterKey()
        transmit(display, card("a_1", value: "£4.05", label: "Pret flat white"))
        vault.lockDown()
        XCTAssertEqual(entries(master: master).map(\.frameId), ["a_1"], "kept")
        transmit(display, card("a_2", value: "214", label: "Gym locker"))
        XCTAssertEqual(entries(master: master).map(\.frameId), ["a_1", "a_2"], "and still written")
    }

    // MARK: The plain export (wipe audit)

    /// Diagnostics › Export writes the log's words in plain JSONL to the temporary folder for the share sheet, and nothing
    /// removed that copy afterwards. Forget everything removes it with the log.
    func testForgetEverythingDeletesThePlainExportToo() async throws {
        let keys = WipeHostKeys()
        let (lens, display) = makeLens(keys: keys)
        let vault = try await makeVault(keys: keys)
        vault.onWipe.append { [weak lens] in lens?.forgetEverything() }   // AppModel+M5's hook
        transmit(display, card("a_1", value: "214", label: "Gym locker"))
        let export = try XCTUnwrap(lens.lensTextLogExportURL(), "Diagnostics › Export")
        XCTAssertTrue(String(decoding: try Data(contentsOf: export), as: UTF8.self).contains("Gym locker"), "plain words")
        XCTAssertTrue(vault.beginForgetEverything())
        try await vault.forgetEverything()
        XCTAssertFalse(FileManager.default.fileExists(atPath: export.path), "the plain copy goes with the log")
    }

    /// Developer › Lens text log › Delete removes the plain copy too.
    func testDeveloperDeleteRemovesThePlainExportToo() throws {
        let keys = WipeHostKeys()
        let (lens, display) = makeLens(keys: keys)
        transmit(display, card("a_1", value: "£4.05", label: "Pret flat white"))
        let export = try XCTUnwrap(lens.lensTextLogExportURL())
        lens.deleteLensTextLog()
        XCTAssertEqual(logFiles(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: export.path))
    }
}

/// A memory key store for these tests: `destroy` drops the key and the next load makes a new one, as the Keychain does.
private final class WipeHostKeys: MemoryKeyStore, @unchecked Sendable {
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
private final class WipeHostStore: MemoryBlobStore {
    private var rows: [UUID: MemoryBlobRow] = [:]
    func allRows() throws -> [MemoryBlobRow] { Array(rows.values) }
    func upsert(_ row: MemoryBlobRow) throws { rows[row.id] = row }
    func delete(id: UUID) throws { rows[id] = nil }
    func destroy() throws { rows = [:] }
}
