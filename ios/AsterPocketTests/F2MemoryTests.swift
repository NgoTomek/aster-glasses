// Foundation patch F2-3 (the backup pull never passes over a skipped item) and F2-8 (a deleted note never comes
// back from a pull). docs/FOUNDATION.md §6. The vault is the real one; the server and the Keychain are the fakes of
// MemoryCoreVaultTests. Nothing here is a phone measurement.

import XCTest

/// Records every `since` the vault asks for; can fail deletes.
class F2RecordingServer: FakeMemoryServer, @unchecked Sendable {
    var sinces: [Date?] = []
    var failDeletes = false

    override func page(since: Date?, cursor: String?) async throws -> MemoryBackupPage {
        sinces.append(since)
        return try await super.page(since: since, cursor: cursor)
    }

    override func delete(doc: String) async throws {
        if failDeletes {
            calls.append("delete_failed")
            throw MemoryVaultError.server(code: "transport")
        }
        try await super.delete(doc: doc)
    }
}

/// F2 review fix: refuses NEW documents past `cap` with `409 memory_full` (as `M5VaultCompatTests`' capped server).
final class F2CappedServer: F2RecordingServer, @unchecked Sendable {
    var cap: Int?
    var refusals = 0
    override func put(doc: String, blob: Data, version: Int, ifVersion: Int?) async throws -> MemoryBackupPutResult {
        let live = docs.values.filter { $0.deletedAt == nil }.count
        if let cap, docs[doc]?.deletedAt != nil || docs[doc] == nil, live >= cap {
            calls.append("put_refused")
            refusals += 1
            throw MemoryVaultError.server(code: "memory_full")
        }
        return try await super.put(doc: doc, blob: blob, version: version, ifVersion: ifVersion)
    }
}

@MainActor
final class F2MemoryTests: XCTestCase {
    private var suites: [String] = []
    private let clock = MemoryTestClock()

    override func tearDown() async throws {
        for name in suites { UserDefaults().removePersistentDomain(forName: name) }
    }

    private func defaults() -> UserDefaults {
        let name = "f2-memory-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    private func makeVault(keys: FakeMemoryKeys, server: FakeMemoryServer) -> MemoryVault {
        let vault = MemoryVault()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        let clock = self.clock
        vault.configure(MemoryVault.Dependencies(keys: keys, store: FakeMemoryStore(), backup: server, workspaceBinding: "ws-1",
                                                 defaults: defaults(), calendar: calendar, now: { clock.now }))
        return vault
    }

    private func primary(keys: FakeMemoryKeys, server: FakeMemoryServer) async throws -> MemoryVault {
        let vault = makeVault(keys: keys, server: server)
        await vault.unlock()
        try await vault.runMigration(MemoryMigrationPlan(), backup: .iCloudKeychain)
        return vault
    }

    /// A second phone with the same key, restored and made primary.
    private func secondPhone(keys: FakeMemoryKeys, server: FakeMemoryServer) async throws -> MemoryVault {
        let other = makeVault(keys: keys, server: server)
        await other.unlock()
        _ = try await other.restoreFromBackup(recoveryKey: nil)
        other.makePrimary()
        return other
    }

    private func ask(_ text: String) -> MemorySaveRequest {
        MemorySaveRequest(text: text, kindHint: nil, expiresPhrase: nil, replacesAlias: nil, askedPrivate: false,
                          signalsChange: false, source: .voiceAsked, surface: .lens)
    }

    private func saved(_ outcome: MemorySaveOutcome) throws -> MemoryRecord {
        guard case .saved(let record, _) = outcome else { throw XCTSkip("not saved: \(outcome)") }
        return record
    }

    // MARK: F2-3

    func testPullCursorStopsBeforeTheFirstSkippedItem() {
        let t = { (s: Double) in Date(timeIntervalSince1970: 1_900_000_000 + s) }
        // pages [skip@5, ok@6] -> the next `since` is before 5 (FOUNDATION F2-3).
        let cursor = MemoryVault.pullCursor(previous: t(1), newest: t(6), skipFloor: t(5), skipWithoutTime: false)
        XCTAssertNotNil(cursor)
        XCTAssertLessThan(cursor!, t(5))
        XCTAssertGreaterThanOrEqual(cursor!, t(1), "never behind where the pull started")
        XCTAssertEqual(MemoryVault.pullCursor(previous: t(1), newest: t(6), skipFloor: nil, skipWithoutTime: false), t(6),
                       "nothing skipped: as before")
        XCTAssertEqual(MemoryVault.pullCursor(previous: t(1), newest: t(6), skipFloor: t(5), skipWithoutTime: true), t(1),
                       "a skipped item with no time freezes the cursor")
        XCTAssertEqual(MemoryVault.pullCursor(previous: nil, newest: nil, skipFloor: t(5), skipWithoutTime: false),
                       t(5).addingTimeInterval(-MemoryVault.skipEpsilon), "first pull, only a skip")
        XCTAssertEqual(MemoryVault.pullCursor(previous: t(5).addingTimeInterval(-0.0001), newest: t(6), skipFloor: t(5),
                                              skipWithoutTime: false), t(5).addingTimeInterval(-0.0001))
    }

    func testASkippedItemIsFetchedAgainAfterALaterItemApplied() async throws {
        let server = F2RecordingServer()
        let keys = FakeMemoryKeys()
        let a = try await primary(keys: keys, server: server)
        _ = try saved(await a.save(ask("Bin day is Thursday")))
        await a.sync()
        let b = try await secondPhone(keys: keys, server: server)
        await b.sync()
        // An item this phone cannot open (a newer format, damaged on the wire) lands at t5, then a good one at t6.
        server.clock = server.clock.addingTimeInterval(1)
        let skipAt = server.clock
        server.docs["unreadable-doc"] = FakeMemoryServer.Doc(blob: "%%% not base64 %%%", v: 1, updatedAt: skipAt, deletedAt: nil)
        clock.now = clock.now.addingTimeInterval(60)
        _ = try saved(await a.save(ask("Hotel room is 512")))
        await a.sync()
        await b.sync()
        XCTAssertEqual(Set(b.records.map(\.text)), ["Bin day is Thursday", "Hotel room is 512"], "the good item applied")
        let cursor = try XCTUnwrap(b.backup.lastSync)
        XCTAssertLessThan(cursor, skipAt, "the cursor stays before the skipped item")
        await b.sync()
        let since = try XCTUnwrap(server.sinces.last ?? nil)
        XCTAssertLessThan(since, skipAt, "the next pull asks for it again")
    }

    // MARK: F2-3 review fix (a permanently unopenable item)

    func testRetirementAndTombstoneNovelty() {
        XCTAssertFalse(MemoryVault.pullSkipRetired(count: 1))
        XCTAssertFalse(MemoryVault.pullSkipRetired(count: MemoryVault.maxPullSkips - 1))
        XCTAssertTrue(MemoryVault.pullSkipRetired(count: MemoryVault.maxPullSkips))
        let t = { (s: Double) in Date(timeIntervalSince1970: 1_900_000_000 + s) }
        XCTAssertTrue(MemoryVault.tombstoneFreesRoom(deletedAt: t(5), pullSince: t(4), deletedHere: false))
        XCTAssertFalse(MemoryVault.tombstoneFreesRoom(deletedAt: t(5), pullSince: t(5), deletedHere: false), "already applied")
        XCTAssertFalse(MemoryVault.tombstoneFreesRoom(deletedAt: t(5), pullSince: t(4), deletedHere: true),
                       "this phone's own delete already cleared the refusals")
        XCTAssertTrue(MemoryVault.tombstoneFreesRoom(deletedAt: t(5), pullSince: nil, deletedHere: false), "first pull")
    }

    /// One unopenable item followed by a tombstone, over several syncs: the cursor is held for `maxPullSkips` pulls, then
    /// advances; the re-fetched old tombstone never clears `backupRefused`, so the refused row is not re-put every sync.
    func testAnUnopenableItemIsRetiredAndAnOldTombstoneFreesNothing() async throws {
        XCTAssertEqual(MemoryVault.maxPullSkips, 3, "the timeline below assumes 3")
        let server = F2CappedServer()
        let keys = FakeMemoryKeys()
        let a = try await primary(keys: keys, server: server)
        _ = try saved(await a.save(ask("Bin day is Thursday")))
        await a.sync()
        let b = try await secondPhone(keys: keys, server: server)
        await b.sync()
        // An item no phone can open, then another phone's delete of some document (a tombstone after it).
        server.clock = server.clock.addingTimeInterval(1)
        let skipAt = server.clock
        server.docs["unreadable-doc"] = FakeMemoryServer.Doc(blob: "%%% not base64 %%%", v: 1, updatedAt: skipAt, deletedAt: nil)
        server.clock = server.clock.addingTimeInterval(1)
        server.docs["gone-doc"] = FakeMemoryServer.Doc(blob: nil, v: nil, updatedAt: server.clock, deletedAt: server.clock)
        // The server is full: b's next new note is refused.
        server.cap = server.docs.values.filter { $0.deletedAt == nil }.count
        clock.now = clock.now.addingTimeInterval(60)
        _ = try saved(await b.save(ask("Hotel room is 512")))

        // Sync 1: the put is refused; the pull then applies the NEW tombstone (room may be free: one more try later).
        await b.sync()
        XCTAssertEqual(server.refusals, 1)
        XCTAssertEqual(b.backupRefusedCount, 0, "a new tombstone frees room (M5 rule)")
        XCTAssertLessThan(try XCTUnwrap(b.backup.lastSync), skipAt, "skip 1 holds the cursor")
        // Sync 2: the one retry is refused again; the held cursor re-fetches the OLD tombstone, which frees nothing.
        await b.sync()
        XCTAssertEqual(server.refusals, 2)
        XCTAssertEqual(b.backupRefusedCount, 1, "an old tombstone re-applied does not clear the refusal")
        XCTAssertLessThan(try XCTUnwrap(b.backup.lastSync), skipAt, "skip 2 still holds the cursor")
        // Sync 3: no re-put; the third skip retires the item and the cursor moves past it.
        await b.sync()
        XCTAssertEqual(server.refusals, 2, "not retried until something is deleted")
        XCTAssertEqual(b.backupRefusedCount, 1)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(b.backup.lastSync), skipAt, "retired: the cursor advances")
        XCTAssertEqual(b.unopenableBackupDocs["unreadable-doc"], 3)
        // Sync 4: the next pull starts after the item; still no re-put.
        await b.sync()
        let since = try XCTUnwrap(server.sinces.last ?? nil)
        XCTAssertGreaterThanOrEqual(since, skipAt)
        XCTAssertEqual(server.refusals, 2)
        XCTAssertEqual(b.backupRefusedCount, 1)
    }

    // MARK: F2-8

    func testAFailedServerDeleteBlocksThePullThatWouldBringTheNoteBack() async throws {
        let server = F2RecordingServer()
        let keys = FakeMemoryKeys()
        let a = try await primary(keys: keys, server: server)
        let note = try saved(await a.save(ask("Bin day is Thursday")))
        await a.sync()
        // Another phone edits it (a newer version is on the server, after this phone's last pull).
        let other = try await secondPhone(keys: keys, server: server)
        clock.now = clock.now.addingTimeInterval(60)
        _ = try await other.edit(id: note.id, text: "Bin day is Friday")
        await other.sync()
        // This phone forgets it; the server delete fails (offline, 5xx).
        server.failDeletes = true
        _ = a.forget(id: note.id)
        clock.now = clock.now.addingTimeInterval(60)
        await a.commitPendingForgets(undoWindow: 8)
        let pullsBefore = server.sinces.count
        await a.sync()
        XCTAssertTrue(server.calls.contains("delete_failed"))
        XCTAssertEqual(server.sinces.count, pullsBefore, "no pull while the delete is pending")
        XCTAssertTrue(a.records.isEmpty, "the deleted note does not come back")
        // The delete goes through later: the tombstone wins everywhere.
        server.failDeletes = false
        await a.sync()
        XCTAssertTrue(a.records.isEmpty)
        await other.sync()
        XCTAssertTrue(other.records.isEmpty)
    }

    func testAPageAlreadyOnTheWireNeverResurrectsANoteDeletedMeanwhile() async throws {
        let server = F2RecordingServer()
        let keys = FakeMemoryKeys()
        let a = try await primary(keys: keys, server: server)
        let note = try saved(await a.save(ask("Gym locker 108")))
        await a.sync()
        let other = try await secondPhone(keys: keys, server: server)
        clock.now = clock.now.addingTimeInterval(60)
        _ = try await other.edit(id: note.id, text: "Gym locker 112")
        await other.sync()
        // A pull starts and its page (holding the edited note) is on the wire...
        server.holdNextPage = true
        let syncing = Task { await a.sync() }
        await waitUntil { server.held != nil }
        // ...while the wearer forgets the note and its delete reaches the server.
        _ = a.forget(id: note.id)
        clock.now = clock.now.addingTimeInterval(60)
        await a.commitPendingForgets(undoWindow: 8)
        server.held?.resume()
        await syncing.value
        XCTAssertTrue(a.records.isEmpty, "the stale page does not bring it back")
        await a.sync()
        XCTAssertTrue(a.records.isEmpty)
        XCTAssertTrue(a.docDeletedLocally("never-seen") == false)
    }
}

extension F2MemoryTests {
    /// Polls the main actor (bounded, 5 s) until `condition` holds.
    func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("condition never held", file: file, line: line)
    }
}
