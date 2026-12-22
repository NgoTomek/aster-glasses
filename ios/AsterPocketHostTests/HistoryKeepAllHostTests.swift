// s1023 J4, HOSTED (docs/s1023/journal-design.md §9): History keeps everything. "Keep all" never purges, the launch
// purge uses the stored retention (root cause 2 of the one-conversation History), and `history_save` reports the file's
// size and time. Critique C15 dropped J4.4 (the background writer) from the track; S1023 fix concurrency#0
// (docs/s1023/REVIEW_FINDINGS.md §4) puts it back: the coalesced save encodes and writes on a serial writer queue,
// deletions wait for that queue so an older queued write can never bring a deleted line back, and a purge that removes
// nothing no longer rewrites the file. The skeptic's should-fix: one deletion-race test per guard (`writer.sync` in
// `saveNow`, the newest-write-wins skip), and a purge that changes nothing never waits for the writer (FOUNDATION
// F2-10's rule), while History Off still clears what is left on disk, a damaged file moved aside at launch included.
// Synthetic records only.

import XCTest
@testable import AsterPocket

/// A writer queue a test can park: `hold()` blocks it behind a semaphore, `release(after:)` frees it from another thread
/// (so a synchronous `saveNow` on the main actor can wait for it meanwhile), `drain()` waits for everything queued.
/// `released` says whether the release has happened yet. `peek(_:)` reads the file at its place in the queue's order.
/// `runningWrite(_:to:)` stands for a coalesced write already past its newest-wins check: parked mid-write until the
/// release, then it writes its (older) snapshot.
private final class ParkedWriter: @unchecked Sendable {
    let queue = DispatchQueue(label: "history-writer-under-test")
    private let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var releasedFlag = false
    private var peeked: [String] = []
    func hold() { queue.async { [gate] in gate.wait() } }
    func release(after seconds: Double = 0) {
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in
            lock.withLock { releasedFlag = true }
            gate.signal()
        }
    }
    var released: Bool { lock.withLock { releasedFlag } }
    func drain() { queue.sync {} }
    func peek(_ file: URL) {
        queue.async { [self] in
            let text = (try? Data(contentsOf: file)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            lock.withLock { peeked.append(text) }
        }
    }
    var peeks: [String] { lock.withLock { peeked } }
    func runningWrite(_ data: Data, to file: URL) {
        queue.async { [gate] in
            gate.wait()
            try? data.write(to: file, options: .atomic)
        }
    }
}

/// s1023 J4 (`history_save` measures the file) and S1023 fix concurrency#0 (the background writer, J4.4).
@MainActor
final class HistoryKeepAllHostTests: XCTestCase {
    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("history-keepall-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func write(_ records: [ConversationRecord], to dir: URL) throws {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        try e.encode(records).write(to: dir.appendingPathComponent("history.json"))
    }

    private func record(endedDaysAgo days: Double) -> ConversationRecord {
        let ended = Date().addingTimeInterval(-days * 86_400)
        var r = ConversationRecord(id: UUID(), startedAt: ended.addingTimeInterval(-60), endedAt: ended, topic: "Old question")
        r.lines = [HistoryLine(id: UUID(), speaker: .you, text: "an old question", at: ended, addressed: true)]
        return r
    }

    /// Root cause 2 of J4: the launch purge used 7 days whatever was stored.
    func testInitPurgesWithTheStoredRetentionNotTheDefault() throws {
        let kept = tempDir(), purged = tempDir()
        let old = record(endedDaysAgo: 10)
        try write([old], to: kept)
        try write([old], to: purged)
        XCTAssertEqual(HistoryStore(directory: kept, retention: .d30).conversations.map(\.id), [old.id])
        XCTAssertTrue(HistoryStore(directory: purged).conversations.isEmpty, "the default is still 7 days")
    }

    func testKeepAllKeepsAFourHundredDayOldConversation() throws {
        let dir = tempDir()
        let old = record(endedDaysAgo: 400)
        try write([old], to: dir)
        let store = HistoryStore(directory: dir, retention: .all)
        XCTAssertEqual(store.conversations.map(\.id), [old.id])
        store.purgeExpired()
        XCTAssertEqual(store.conversations.map(\.id), [old.id])
        XCTAssertEqual(HistoryStore(directory: dir, retention: .all).conversations.count, 1, "and on disk")
    }

    func testHistorySaveLogsBytesAndMs() throws {
        let probe = ProbeLog(directory: tempDir())
        let store = HistoryStore(directory: tempDir(), retention: .all)
        store.probeLog = probe
        store.begin()
        store.append(.you, "how long to the station", addressed: true)
        store.saveNow()
        let save = try XCTUnwrap(probe.tail().last { $0.ev == "history_save" })
        XCTAssertGreaterThan(save.data["bytes"]?.intValue ?? 0, 0)
        XCTAssertNotNil(save.data["ms"])
        XCTAssertEqual(save.data["conversations"], .int(1))
        XCTAssertFalse(JSONValue.object(save.data).encodedString().contains("station"), "content-free")
    }

    // MARK: S1023 fix concurrency#0: the background writer (journal-design J4.4)

    /// The coalesced save (0.5 s after a kept line) leaves the main actor: with the writer parked nothing is encoded or
    /// written on the caller's thread; once the writer runs, it writes the snapshot there.
    func testTheCoalescedSaveEncodesAndWritesOnTheWriterNotTheCaller() async throws {
        let dir = tempDir()
        let probe = ProbeLog(directory: tempDir())
        let writer = ParkedWriter()
        let store = HistoryStore(directory: dir, retention: .all, writer: writer.queue)
        store.probeLog = probe
        let file = dir.appendingPathComponent("history.json")
        writer.hold()
        store.begin()
        store.append(.you, "which platform for the airport train", addressed: true)
        try await Task.sleep(nanoseconds: 900_000_000)   // the coalescing delay has run out on the main actor
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "nothing encoded or written on the caller's thread")
        XCTAssertFalse(probe.tail().contains { $0.ev == "history_save" })
        writer.release()
        writer.drain()
        let save = try XCTUnwrap(probe.tail().last { $0.ev == "history_save" })
        XCTAssertEqual(save.data["main"], .bool(false), "encoded and written on the writer queue")
        XCTAssertEqual(save.data["conversations"], .int(1))
        XCTAssertEqual(HistoryStore(directory: dir, retention: .all).conversations.first?.lines.map(\.text),
                       ["which platform for the airport train"])
    }

    /// Delete, Clear all and off the record right after a coalesced save was queued with the line in its snapshot: when
    /// the writer has drained the line is not on disk, and a relaunch does not bring it back.
    func testDeletionsWinOverAnOlderQueuedBackgroundWrite() async throws {
        let line = "the bike store door code is 4471"
        for action in ["delete", "deleteAll", "offRecord"] {
            let dir = tempDir()
            let writer = ParkedWriter()
            let store = HistoryStore(directory: dir, retention: .all, writer: writer.queue)
            let id = store.begin()
            store.append(.you, line, addressed: true)
            if action != "offRecord" { store.end() }
            writer.hold()
            try await Task.sleep(nanoseconds: 900_000_000)   // the coalesced save is queued behind the parked writer
            writer.release(after: 0.3)                        // still parked when the deletion runs
            switch action {
            case "delete": store.delete(id)
            case "deleteAll": store.deleteAll()
            default: store.setOffRecord()
            }
            writer.drain()
            let onDisk = (try? Data(contentsOf: dir.appendingPathComponent("history.json")))
                .map { String(decoding: $0, as: UTF8.self) } ?? ""
            XCTAssertFalse(onDisk.contains(line), "\(action): an older queued write brought the line back")
            let relaunched = HistoryStore(directory: dir, retention: .all)
            XCTAssertFalse(relaunched.conversations.contains { $0.lines.contains { $0.text == line } }, action)
        }
    }

    // S1023 fix concurrency#0, skeptic's should-fix: the test above fails only when BOTH of its guards are gone. Each test
    // below fails when ONE of them is: `writer.sync` in `saveNow`, then the newest-write-wins skip.

    /// One kept line; the conversation ended unless the action under test is off the record.
    private func storeWithKeptLine(_ line: String, action: String, dir: URL, writer: ParkedWriter) -> (HistoryStore, UUID) {
        let store = HistoryStore(directory: dir, retention: .all, writer: writer.queue)
        let id = store.begin()
        store.append(.you, line, addressed: true)
        if action != "offRecord" { store.end() }
        return (store, id)
    }

    private func perform(_ action: String, on store: HistoryStore, id: UUID) {
        switch action {
        case "delete": store.delete(id)
        case "deleteAll": store.deleteAll()
        default: store.setOffRecord()
        }
    }

    private func text(of file: URL) -> String {
        (try? Data(contentsOf: file)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// A coalesced write that already passed its newest-wins check is still writing when the wearer deletes (a Keep-all
    /// History takes a while to encode). `saveNow` makes its change on the writer, after that write, so the older snapshot
    /// can never land on top of the deletion. The running write is stood in for by the bytes the real coalesced save wrote
    /// for the same snapshot. Fails when `saveNow` changes the file without `writer.sync` (each action takes its own
    /// branch: removal, Clear all, write).
    func testADeletionWaitsForABackgroundWriteAlreadyRunning() async throws {
        let line = "the gym locker code is 2209"
        for action in ["delete", "deleteAll", "offRecord"] {
            let dir = tempDir()
            let file = dir.appendingPathComponent("history.json")
            let writer = ParkedWriter()
            let (store, id) = storeWithKeptLine(line, action: action, dir: dir, writer: writer)
            try await Task.sleep(nanoseconds: 900_000_000)   // the coalesced save ran on the writer
            writer.drain()
            let older = try Data(contentsOf: file)
            XCTAssertTrue(text(of: file).contains(line), action)
            writer.runningWrite(older, to: file)              // the same snapshot again, past its check, parked mid-write
            writer.release(after: 0.3)                         // still writing when the deletion runs
            perform(action, on: store, id: id)
            writer.drain()
            XCTAssertFalse(text(of: file).contains(line), "\(action): a write already running landed on top of the deletion")
            let relaunched = HistoryStore(directory: dir, retention: .all)
            XCTAssertFalse(relaunched.conversations.contains { $0.lines.contains { $0.text == line } }, action)
        }
    }

    /// A coalesced save still queued when the wearer deletes is dropped, not run: the line it holds never reaches the disk
    /// again, not even until the deletion's own change lands. The peek reads the file right after that queued save's turn.
    /// Fails without the newest-write-wins skip (or without `saveNow` superseding the queued save).
    func testADeletionDropsAnOlderQueuedBackgroundWrite() async throws {
        let line = "the bike store door code is 4471"
        for action in ["delete", "deleteAll", "offRecord"] {
            let dir = tempDir()
            let file = dir.appendingPathComponent("history.json")
            let writer = ParkedWriter()
            let (store, id) = storeWithKeptLine(line, action: action, dir: dir, writer: writer)
            writer.hold()
            try await Task.sleep(nanoseconds: 900_000_000)   // the coalesced save is queued behind the parked writer
            writer.peek(file)                                 // what that queued save leaves on disk
            writer.release(after: 0.3)
            perform(action, on: store, id: id)
            writer.drain()
            XCTAssertEqual(writer.peeks.count, 1, action)
            XCTAssertFalse(writer.peeks.first?.contains(line) ?? true,
                           "\(action): the older queued write ran and put the deleted line back on disk")
            XCTAssertFalse(text(of: file).contains(line), action)
        }
    }

    /// FOUNDATION F2-10's rule (the main actor never blocks on a queue for nothing): the purge at launch, at every
    /// conversation end and on opening History touches the writer only when it changes something on disk, so it never
    /// waits behind a long coalesced write when nothing expires (Keep all, a window with nothing expired, Off with nothing
    /// left on disk; a kept-aside copy inside the window stays). A kept-aside copy that has expired is a change: that purge
    /// still takes its turn on the writer, after the running write.
    func testAPurgeThatChangesNothingDoesNotWaitForTheWriter() throws {
        for retention in [HistoryRetention.all, .d7, .off] {
            let dir = tempDir()
            try write([record(endedDaysAgo: 1)], to: dir)
            let fresh = dir.appendingPathComponent(HistoryFileDecoding.quarantineName(at: Date().addingTimeInterval(-3_600)))
            try Data("kept aside".utf8).write(to: fresh)
            let writer = ParkedWriter()
            let store = HistoryStore(directory: dir, retention: retention, writer: writer.queue)   // Off clears it all here
            writer.hold()                // a long coalesced write is running
            writer.release(after: 1)     // a purge that waits for the writer returns only after this
            store.purgeExpired()
            XCTAssertFalse(writer.released, "\(retention): the purge waited for the writer though it changed nothing")
            writer.drain()
            XCTAssertEqual(store.conversations.count, retention == .off ? 0 : 1, "\(retention)")
            XCTAssertEqual(FileManager.default.fileExists(atPath: fresh.path), retention != .off, "\(retention)")
        }
        let dir = tempDir()
        try write([record(endedDaysAgo: 1)], to: dir)
        let writer = ParkedWriter()
        let store = HistoryStore(directory: dir, retention: .d7, writer: writer.queue)
        let expired = dir.appendingPathComponent(HistoryFileDecoding.quarantineName(at: Date().addingTimeInterval(-30 * 86_400)))
        try Data("kept aside".utf8).write(to: expired)
        writer.hold()
        writer.release(after: 0.3)
        store.purgeExpired()
        XCTAssertTrue(writer.released, "the removal took its turn on the writer, after the running write")
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path), "older than the 7-day window")
        XCTAssertEqual(store.conversations.count, 1)
    }

    /// The purge at launch, at every conversation end and on opening History rewrote the whole file even when nothing
    /// expired; now only a purge that removes something (or retention Off with something left on disk) touches it.
    func testAPurgeThatRemovesNothingDoesNotRewriteTheFile() throws {
        let dir = tempDir()
        try write([record(endedDaysAgo: 10), record(endedDaysAgo: 1)], to: dir)
        let probe = ProbeLog(directory: tempDir())
        let store = HistoryStore(directory: dir, retention: .all)
        store.probeLog = probe
        store.purgeExpired()
        store.purgeExpired()
        XCTAssertFalse(probe.tail().contains { $0.ev == "history_save" }, "nothing removed: no rewrite")
        store.retention = .d7   // the 10-day-old conversation goes, and the file is written at once
        XCTAssertEqual(probe.tail().filter { $0.ev == "history_save" }.count, 1)
        XCTAssertEqual(HistoryStore(directory: dir, retention: .all).conversations.count, 1)
    }

    /// F2-9 kept: a launch that dropped a damaged record still writes the readable ones back, so the next launch neither
    /// drops it again nor keeps another copy of the file aside.
    func testALaunchThatDroppedARecordStillWritesTheFileBack() throws {
        let dir = tempDir()
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: try e.encode([record(endedDaysAgo: 1), record(endedDaysAgo: 2)]))
            as? [[String: Any]])
        json.insert(["id": "not-a-uuid", "startedAt": 5], at: 1)
        try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent("history.json"))
        let first = HistoryStore(directory: dir, retention: .all)
        XCTAssertEqual(first.conversations.count, 2)
        XCTAssertEqual(first.loadIssue?.hasPrefix("dropped:1 kept:"), true, first.loadIssue ?? "nil")
        let second = HistoryStore(directory: dir, retention: .all)
        XCTAssertNil(second.loadIssue, "the launch purge wrote the readable records back")
        let copies = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("history.unreadable-") }
        XCTAssertEqual(copies.count, 1, "one kept-aside copy, not one per launch")
    }

    /// History Off keeps nothing on disk, kept-aside copies included. A launch with Off that finds a damaged history.json
    /// moves it aside (F2-9) and loads nothing, so the launch purge removes no conversation and nothing is stale: only the
    /// copy left on disk tells it to clear. Fails when the purge's early return ignores that under Off
    /// (`if removed.isEmpty, !diskStale { return }`).
    func testALaunchWithHistoryOffClearsTheDamagedFileItMovedAside() throws {
        let dir = tempDir()
        try Data("{\"this is\": not json".utf8).write(to: dir.appendingPathComponent("history.json"))
        let store = HistoryStore(directory: dir, retention: .off)
        XCTAssertEqual(store.loadIssue?.hasPrefix("unreadable kept:history.unreadable-"), true, store.loadIssue ?? "nil")
        XCTAssertTrue(store.conversations.isEmpty)
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("history") }
        XCTAssertEqual(left, [], "Off: neither history.json nor a history.unreadable-* copy outlives the launch purge")
    }
}
