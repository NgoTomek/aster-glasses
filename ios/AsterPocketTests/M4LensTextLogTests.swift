// Patch M4 package P1: the local lens text log (docs/visuals-m4/SPEC.md §7; BUILD_PLAN P1 item 7).
// Round trip through AES-GCM, nothing in the clear on disk, nothing written with the toggle off, 7-day retention,
// plain JSONL export, and the visible strings / origin of a frame. Pure (a temporary directory, an injected key).

import CryptoKit
import XCTest

final class M4LensTextLogTests: XCTestCase {
    private var dir: URL!
    private let key = SymmetricKey(size: .bits256)

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("m4-lens-text-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func entry(_ strings: [String], at: Date, origin: LensOrigin = .tool, id: String = "a_1") -> LensTextLogEntry {
        LensTextLogEntry(wall: at, frameId: id, kind: "fact", screen: "answer", origin: origin, strings: strings,
                         imagePx: [264, 180], imageBytes: 9_000, why: "content")
    }

    private func rawText() -> String {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.compactMap { try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }.joined()
    }

    func testRoundTripIsEncryptedOnDisk() throws {
        let log = LensTextLog(directory: dir, key: key)
        let now = Date()
        XCTAssertTrue(log.append(entry(["Pret flat white", "£4.05", "pret.co.uk"], at: now)))
        XCTAssertTrue(log.append(entry(["Pacing a 10K", "First 5K", "steady", "Aster"], at: now.addingTimeInterval(1), origin: .points,
                                       id: "c_2")))
        let back = log.entries()
        XCTAssertEqual(back.count, 2)
        XCTAssertEqual(back[0].strings, ["Pret flat white", "£4.05", "pret.co.uk"])
        XCTAssertEqual(back[1].origin, .points)
        XCTAssertEqual(back[0].imagePx, [264, 180])
        let raw = rawText()
        XCTAssertFalse(raw.isEmpty)
        XCTAssertFalse(raw.contains("Pret"), "no plaintext on disk")
        XCTAssertFalse(raw.contains("£4.05"))
        // Another key opens nothing.
        XCTAssertTrue(LensTextLog(directory: dir, key: SymmetricKey(size: .bits256)).entries().isEmpty)
        // The app key is derived from the memory master key with its own label (deterministic).
        let master = Data(repeating: 7, count: 32)
        let k1 = LensTextLog.deriveKey(masterKey: master).withUnsafeBytes { Data($0) }
        let k2 = LensTextLog.deriveKey(masterKey: master).withUnsafeBytes { Data($0) }
        XCTAssertEqual(k1, k2)
        XCTAssertNotEqual(k1, master)
    }

    func testNothingIsWrittenWhileOff() {
        let log = LensTextLog(directory: dir, key: key, enabled: false)
        XCTAssertFalse(log.append(entry(["£4.05"], at: Date())))
        XCTAssertTrue(log.entries().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path), "not even the folder")
        log.enabled = true
        XCTAssertTrue(log.append(entry(["£4.05"], at: Date())))
        XCTAssertEqual(log.entries().count, 1)
    }

    func testEntriesOlderThanSevenDaysArePruned() {
        let log = LensTextLog(directory: dir, key: key)
        let now = Date(timeIntervalSince1970: 1_790_949_720)
        let old = now.addingTimeInterval(-8 * 86_400)
        let boundaryOld = now.addingTimeInterval(-7 * 86_400 - 60)
        let boundaryNew = now.addingTimeInterval(-7 * 86_400 + 60)
        // Written with the log's own clock at the time (each day prunes once on its first write).
        XCTAssertTrue(log.append(entry(["old"], at: old)))
        XCTAssertTrue(log.append(entry(["boundary old"], at: boundaryOld)))
        XCTAssertTrue(log.append(entry(["boundary new"], at: boundaryNew)))
        XCTAssertTrue(log.append(entry(["today"], at: now)))
        log.prune(now: now)
        XCTAssertEqual(log.entries().map { $0.strings[0] }, ["boundary new", "today"])
        log.deleteAll()
        XCTAssertTrue(log.entries().isEmpty)
    }

    /// Wipe fixes (item 1): Forget everything deletes the log with no key. The master key its key came from is destroyed by
    /// then, and the Keychain may not be readable, so every day's file goes by name; other files in the folder stay.
    func testDeleteAllInAFolderNeedsNoKey() throws {
        let log = LensTextLog(directory: dir, key: key)
        let now = Date(timeIntervalSince1970: 1_790_949_720)
        XCTAssertTrue(log.append(entry(["Pret flat white", "£4.05"], at: now.addingTimeInterval(-86_400))))
        XCTAssertTrue(log.append(entry(["13°", "London · cloudy"], at: now)))
        let other = dir.appendingPathComponent("notes.txt")
        try Data("not the log".utf8).write(to: other)
        func logFiles() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix(LensTextLog.filePrefix) }
        }
        XCTAssertEqual(logFiles().count, 2, "one file per UTC day")
        LensTextLog.deleteAll(in: dir)
        XCTAssertEqual(logFiles(), [])
        XCTAssertTrue(log.entries().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "only the log's own files")
    }

    func testExportIsPlainJSONL() throws {
        let log = LensTextLog(directory: dir, key: key)
        log.append(entry(["Brighton 3–0 Arsenal", "Premier League · 19 Sep"], at: Date(timeIntervalSince1970: 1_790_949_720)))
        log.append(entry(["13°", "London · cloudy"], at: Date(timeIntervalSince1970: 1_790_949_780), origin: .provider))
        let data = log.exportJSONL()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        XCTAssertEqual(first["origin"] as? String, "tool")
        XCTAssertEqual(first["frame_id"] as? String, "a_1")
        XCTAssertEqual(first["strings"] as? [String], ["Brighton 3–0 Arsenal", "Premier League · 19 Sep"])
        XCTAssertEqual(first["image_px"] as? [Int], [264, 180])
        let url = try XCTUnwrap(log.exportURL(temporaryDirectory: dir))
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertNil(LensTextLog(directory: dir.appendingPathComponent("empty"), key: key).exportURL(temporaryDirectory: dir))
    }

    /// Wipe fixes (audit): the export is the log's words in plain text, and nothing removed it after the share sheet, so
    /// Forget everything and Developer › Delete remove every day's export from the temporary folder; other files stay.
    func testDeleteExportsRemovesThePlainCopies() throws {
        let tmp = dir.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let log = LensTextLog(directory: dir, key: key)
        XCTAssertTrue(log.append(entry(["Pret flat white", "£4.05"], at: Date())))
        let url = try XCTUnwrap(log.exportURL(temporaryDirectory: tmp))
        XCTAssertTrue(url.lastPathComponent.hasPrefix(LensTextLog.exportPrefix) && url.lastPathComponent.hasSuffix(LensTextLog.exportSuffix))
        XCTAssertTrue(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("Pret flat white"), "plain words")
        let older = tmp.appendingPathComponent(LensTextLog.exportPrefix + "2026-10-20" + LensTextLog.exportSuffix)
        try Data("{}\n".utf8).write(to: older)
        let other = tmp.appendingPathComponent("aster-export-notes.txt")
        try Data("not the export".utf8).write(to: other)
        LensTextLog.deleteExports(in: tmp)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "today's export")
        XCTAssertFalse(FileManager.default.fileExists(atPath: older.path), "an earlier day's export")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "only the log's exports")
    }

    func testVisibleStringsOfAV2FrameAndAV1Frame() {
        var f = LensFrames.card(id: "c_p", .points(title: "Pacing a 10K", rows: [VisualRow(label: "First 5K", value: "steady"),
                                                                                  VisualRow(label: "Last 2K", value: "all out")]),
                                rail: LensRail(.listening, primary: .done))
        // v1 (no v2 layer): the plate, then the rail.
        XCTAssertEqual(LensTextLog.visibleStrings(f), ["Pacing a 10K", "First 5K", "steady", "Last 2K", "all out", "Listening", "Done"])
        var c = LensV2Context()
        c.mode = .still
        f.v2 = LensV2Composer.compose(f, c)
        let v2 = LensTextLog.visibleStrings(f)
        for s in ["Pacing a 10K", "First 5K", "steady", "all out", "Aster", "Listening", "Done"] { XCTAssertTrue(v2.contains(s), s) }
        // A picture frame records its size.
        let image = LensImageRef(key: "k", sourceURL: "https://upload.wikimedia.org/a.jpg", width: 480, height: 320)
        XCTAssertEqual(LensTextLog.image(of: .picture(caption: "The Shard", source: "Wikipedia", image: image, index: 1, of: 3))?.width, 480)
        XCTAssertTrue(LensTextLog.strings(of: .pictureView(PictureViewState(level: .full, index: 1, of: 1), image: image)).isEmpty)
    }
}
