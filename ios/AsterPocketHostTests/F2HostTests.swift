// Foundation patch F2 (docs/FOUNDATION.md §6), HOSTED tests: app-only code that the hostless bundle cannot run.
// - F2-9: HistoryStore keeps an unreadable history.json aside instead of overwriting it, and loads the readable
//   records of a partly damaged one.
// - F2-10: the speech-path device's app controls no longer hold the main thread while its queue is busy (a VPIO
//   rebuild took up to 5.6 s in runN5), and they keep their call order.
// Simulator only; no glasses, no audio hardware claims.

import XCTest
@testable import AsterPocket

@MainActor
final class F2HostTests: XCTestCase {
    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("f2-history-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func encoded(_ records: [ConversationRecord]) throws -> Data {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return try e.encode(records)
    }

    private func record(_ topic: String, at: Date = Date()) -> ConversationRecord {
        var r = ConversationRecord(id: UUID(), startedAt: at, endedAt: at.addingTimeInterval(60), topic: topic)
        r.lines = [HistoryLine(id: UUID(), speaker: .you, text: "question about \(topic)", at: at)]
        return r
    }

    // MARK: F2-9

    func testAnUnreadableFileIsMovedAsideNotOverwritten() throws {
        let dir = tempDir()
        let file = dir.appendingPathComponent("history.json")
        let garbage = Data("{\"this is\": not json".utf8)
        try garbage.write(to: file)
        let store = HistoryStore(directory: dir)
        XCTAssertTrue(store.conversations.isEmpty)
        XCTAssertEqual(store.loadIssue?.hasPrefix("unreadable kept:history.unreadable-"), true, store.loadIssue ?? "nil")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let kept = try XCTUnwrap(names.first { $0.hasPrefix("history.unreadable-") })
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(kept)), garbage, "the original bytes survive")
        // The new session writes a fresh file next to it.
        store.begin()
        store.append(.you, "hello")
        store.end()
        store.saveNow()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(kept)), garbage)
    }

    func testOneBadRecordDropsOnlyItselfAndTheOriginalIsKept() throws {
        let dir = tempDir()
        let file = dir.appendingPathComponent("history.json")
        let good = [record("Pret prices"), record("Train times")]
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: try encoded(good)) as? [[String: Any]])
        json.insert(["id": "not-a-uuid", "startedAt": 5], at: 1)
        let data = try JSONSerialization.data(withJSONObject: json)
        try data.write(to: file)
        let store = HistoryStore(directory: dir)
        XCTAssertEqual(store.conversations.map(\.topic), ["Pret prices", "Train times"])
        XCTAssertEqual(store.loadIssue?.hasPrefix("dropped:1 kept:"), true, store.loadIssue ?? "nil")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("history.unreadable-") }, "a copy of the original before any save")
    }

    func testAnUnknownVisualDropsOnlyTheVisual() throws {
        let dir = tempDir()
        let file = dir.appendingPathComponent("history.json")
        var r = record("Weather")
        r.cards = [HistoryCardEntry(id: UUID(), kind: "fact", summary: "12°C", sent: true, at: Date(),
                                    visual: .fact(HistoryFact(value: "12°C", label: "London", source: nil, imageJPEG: nil)))]
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: try encoded([r])) as? [[String: Any]])
        var cards = try XCTUnwrap(json[0]["cards"] as? [[String: Any]])
        cards[0]["visual"] = ["hologram": ["v": 1]]   // a shape from a newer build
        json[0]["cards"] = cards
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        let store = HistoryStore(directory: dir)
        XCTAssertEqual(store.conversations.count, 1)
        XCTAssertEqual(store.conversations.first?.cards.count, 1)
        XCTAssertNil(store.conversations.first?.cards.first?.visual)
        XCTAssertNil(store.loadIssue, "nothing dropped")
    }

    func testACleanFileLoadsAsBefore() throws {
        let dir = tempDir()
        try encoded([record("Lunch")]).write(to: dir.appendingPathComponent("history.json"))
        let store = HistoryStore(directory: dir)
        XCTAssertEqual(store.conversations.map(\.topic), ["Lunch"])
        XCTAssertNil(store.loadIssue)
        XCTAssertFalse(store.saveBlocked)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(names.contains { $0.hasPrefix("history.unreadable-") })
    }

    // MARK: F2-9 review fixes

    private func historyFiles(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("history") }.sorted()
    }

    private func oneDroppedRecordFile(in dir: URL) throws {
        let good = [record("Pret prices"), record("Train times")]
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: try encoded(good)) as? [[String: Any]])
        json.insert(["id": "not-a-uuid", "startedAt": 5], at: 1)
        try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent("history.json"))
    }

    /// Drop one record (the original is copied aside), then Clear all: no history file of any kind is left.
    func testClearAllRemovesTheKeptAsideCopy() throws {
        let dir = tempDir()
        try oneDroppedRecordFile(in: dir)
        let store = HistoryStore(directory: dir)
        XCTAssertTrue(historyFiles(dir).contains { $0.hasPrefix("history.unreadable-") })
        store.deleteAll()
        XCTAssertEqual(historyFiles(dir), [], "Clear all leaves no copy of the transcript on disk")
    }

    func testRetentionOffRemovesTheKeptAsideCopy() throws {
        let dir = tempDir()
        try oneDroppedRecordFile(in: dir)
        let store = HistoryStore(directory: dir)
        store.retention = .off
        XCTAssertEqual(historyFiles(dir), [])
    }

    func testRetentionPurgesAnExpiredKeptAsideCopyOnly() throws {
        let dir = tempDir()
        try encoded([record("Lunch")]).write(to: dir.appendingPathComponent("history.json"))
        let old = HistoryFileDecoding.quarantineName(at: Date().addingTimeInterval(-30 * 86_400))
        let fresh = HistoryFileDecoding.quarantineName(at: Date().addingTimeInterval(-60))
        try Data("x".utf8).write(to: dir.appendingPathComponent(old))
        try Data("y".utf8).write(to: dir.appendingPathComponent(fresh))
        XCTAssertNotNil(HistoryFileDecoding.quarantineDate(fromName: old))
        let store = HistoryStore(directory: dir)   // retention 7 days: init purges
        XCTAssertEqual(store.conversations.map(\.topic), ["Lunch"])
        let names = historyFiles(dir)
        XCTAssertFalse(names.contains(old), "older than the retention window")
        XCTAssertTrue(names.contains(fresh))
    }

    /// The file exists but cannot be read (before first unlock, an I/O error; here POSIX 000): init must not delete it,
    /// and it loads once readable again.
    func testAFileThatCannotBeReadIsNotDeleted() throws {
        let dir = tempDir()
        let file = dir.appendingPathComponent("history.json")
        let data = try encoded([record("Lunch")])
        try data.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        guard (try? Data(contentsOf: file)) == nil else { throw XCTSkip("the simulator process can read a 000 file") }
        let store = HistoryStore(directory: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "the purge at init did not delete it")
        XCTAssertEqual(store.loadIssue, "read_failed")
        XCTAssertTrue(store.saveBlocked)
        store.begin()
        store.append(.you, "new question")
        store.end()
        store.saveNow()
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: file), data, "nothing overwrote it while it could not be read")
        store.retryLoadAfterReadFailure()
        XCTAssertFalse(store.saveBlocked)
        XCTAssertEqual(Set(store.conversations.map(\.topic)), ["Lunch", ""], "the file's records join this run's")
    }

    /// The copy of a dropped record cannot be written (read-only folder): writes are held, but Clear all still reaches
    /// the disk and the conversations do not come back at the next launch.
    func testClearAllWinsWhileWritesAreHeld() throws {
        let dir = tempDir()
        try oneDroppedRecordFile(in: dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let store = HistoryStore(directory: dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        guard store.saveBlocked else { throw XCTSkip("the simulator process could write into a 555 folder") }
        XCTAssertEqual(store.conversations.count, 2)
        store.deleteAll()
        XCTAssertFalse(store.saveBlocked)
        let relaunched = HistoryStore(directory: dir)
        XCTAssertTrue(relaunched.conversations.isEmpty, "deleted conversations do not come back")
    }

    /// Same held state: deleting ONE conversation reaches the disk too (the wearer's deletion beats the original).
    func testDeleteOneWinsWhileWritesAreHeld() throws {
        let dir = tempDir()
        try oneDroppedRecordFile(in: dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let store = HistoryStore(directory: dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        guard store.saveBlocked else { throw XCTSkip("the simulator process could write into a 555 folder") }
        let target = try XCTUnwrap(store.conversations.first { $0.topic == "Train times" })
        store.delete(target.id)
        let relaunched = HistoryStore(directory: dir)
        XCTAssertEqual(relaunched.conversations.map(\.topic), ["Pret prices"])
    }

    // MARK: F2-10

    func testTheMainActorRunsWhileTheDeviceQueueIsBusy() async {
        let device = SpeechPathAudioDevice()
        device.debugOccupyQueue(seconds: 0.8)   // a slow VPIO rebuild
        var ticks = 0
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                ticks += 1
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        let start = Date()
        let running = await device.captureRunning()
        let waited = Date().timeIntervalSince(start)
        ticker.cancel()
        XCTAssertGreaterThanOrEqual(waited, 0.6, "the answer still comes after the queued rebuild")
        XCTAssertGreaterThanOrEqual(ticks, 6, "the main actor kept running meanwhile (was blocked by queue.sync)")
        XCTAssertFalse(running, "no unit in the simulator test")
    }

    func testSuspendAndRetryKeepTheirOrderAndComplete() async {
        let device = SpeechPathAudioDevice()
        device.debugOccupyQueue(seconds: 0.3)
        let start = Date()
        await device.setSuspended(true)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.25, "queued after the busy work, in order")
        let retried = await device.retryCaptureStart()
        XCTAssertFalse(retried, "suspended: nothing runs")
        await device.setSuspended(false)
        device.enqueueSuspended(true)
        let after = await device.captureRunning()
        XCTAssertFalse(after, "the non-waiting suspend was applied before the later query")
        await device.setSuspended(false)
    }
}
