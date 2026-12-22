// M1 vault tests (MEMORY_SPEC §3, §5.2 steps 6-9, §5.4, §7.3-§7.4, §10, §12; MG5 with fakes):
// save/duplicate/conflict/Undo, forget with RAM Undo, expiry, pins, crypto (AAD swap, replay,
// tamper), sync (LWW, tombstones, web wipe), Forget everything, migration and the import copy.
// Fakes stand in for the Keychain and the server; the SQLite store is the real one in a temp dir.
// Nothing here is a phone or hardware measurement.

import CryptoKit
import XCTest

// MARK: - Fakes

final class FakeMemoryKeys: MemoryKeyStore, @unchecked Sendable {
    var key: Data?
    var synced: Data?
    var locked = false
    var destroyed = 0

    init(key: Data? = nil) { self.key = key }

    func loadOrCreateMasterKey() throws -> Data {
        if locked { throw MemoryVaultError.locked }
        if let key { return key }
        if let synced { key = synced; return synced }
        let new = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        key = new
        return new
    }
    func hasSyncedCopy() -> Bool { synced != nil }
    func setSyncedCopy(_ enabled: Bool) throws { synced = enabled ? key : nil }
    func adoptSyncedCopyIfPresent() throws -> Bool {
        guard let synced else { return false }
        key = synced
        return true
    }
    func destroy() throws {
        key = nil
        synced = nil
        destroyed += 1
    }
}

final class FakeMemoryStore: MemoryBlobStore {
    var rows: [UUID: MemoryBlobRow] = [:]
    var destroyed = 0
    func allRows() throws -> [MemoryBlobRow] { Array(rows.values) }
    func upsert(_ row: MemoryBlobRow) throws { rows[row.id] = row }
    func delete(id: UUID) throws { rows[id] = nil }
    func destroy() throws { rows = [:]; destroyed += 1 }
}

/// An in-memory aster-api memory collection (BUILD_PLAN §3.4 semantics).
class FakeMemoryServer: MemoryBackupTransport, @unchecked Sendable {
    struct Doc { var blob: String?; var v: Int?; var updatedAt: Date; var deletedAt: Date? }
    var docs: [String: Doc] = [:]
    var wipedAt: Date?
    var clock = Date(timeIntervalSince1970: 1_900_000_000)
    var calls: [String] = []
    var failPuts = false
    var migrateOutError: MemoryVaultError?
    var migratedIds: [String]?
    /// The server commits migrate-out but the answer is lost (review fix test).
    var migrateOutCommitsThenFails = false
    /// Hold the next page (after it was read) until `held` is resumed (review fix test).
    var holdNextPage = false
    var held: CheckedContinuation<Void, Never>?

    private func tick() -> Date { clock = clock.addingTimeInterval(1); return clock }

    func page(since: Date?, cursor: String?) async throws -> MemoryBackupPage {
        calls.append("page")
        let hold = holdNextPage
        let items = docs.compactMap { doc, d -> MemoryBackupDoc? in
            let stamp = d.deletedAt ?? d.updatedAt
            if !hold, let since, stamp <= since { return nil }
            return MemoryBackupDoc(doc: doc, blob: d.blob, version: d.v, updatedAt: d.deletedAt == nil ? d.updatedAt : nil, deletedAt: d.deletedAt)
        }
        let page = MemoryBackupPage(items: items, next: nil, wipedAt: wipedAt, migratedAt: nil)
        if hold {
            holdNextPage = false
            await withCheckedContinuation { held = $0 }
        }
        return page
    }

    func put(doc: String, blob: Data, version: Int, ifVersion: Int?) async throws -> MemoryBackupPutResult {
        calls.append("put")
        if failPuts { throw MemoryVaultError.server(code: "transport") }
        let at = tick()
        docs[doc] = Doc(blob: blob.base64EncodedString(), v: version, updatedAt: at, deletedAt: nil)
        return MemoryBackupPutResult(doc: doc, version: version, updatedAt: at)
    }

    func delete(doc: String) async throws {
        calls.append("delete")
        docs[doc] = Doc(blob: nil, v: nil, updatedAt: tick(), deletedAt: clock)
    }

    func wipe() async throws -> Date? {
        calls.append("wipe")
        docs = [:]
        wipedAt = tick()
        return wipedAt
    }

    func clearBackup() async throws {
        calls.append("clearBackup")
        docs = [:]
    }

    func migrateOut(noteIds: [String]) async throws {
        calls.append("migrateOut")
        if let migrateOutError { throw migrateOutError }
        migratedIds = noteIds
        if migrateOutCommitsThenFails { throw MemoryVaultError.server(code: "transport") }
    }

    /// Every stored blob, decoded: what MG1-style checks look at.
    var allBlobBytes: [Data] { docs.values.compactMap { $0.blob.flatMap { Data(base64Encoded: $0) } } }
}

@MainActor
final class MemoryTestClock {
    var now = Date(timeIntervalSince1970: 1_790_000_000)
}

// MARK: - Tests

@MainActor
final class MemoryCoreVaultTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""
    private let clock = MemoryTestClock()
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/London")!
        return c
    }

    override func setUp() async throws {
        suiteName = "memory-core-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeVault(keys: FakeMemoryKeys = FakeMemoryKeys(), store: MemoryBlobStore = FakeMemoryStore(),
                           server: FakeMemoryServer? = nil, binding: String = "ws-1", defaults custom: UserDefaults? = nil) -> MemoryVault {
        let vault = MemoryVault()
        let clock = self.clock
        vault.configure(MemoryVault.Dependencies(keys: keys, store: store, backup: server, workspaceBinding: binding,
                                                 defaults: custom ?? defaults, calendar: calendar, now: { clock.now }))
        return vault
    }

    private func ask(_ text: String, change: Bool = false, replaces: String? = nil, kind: MemoryKind? = nil,
                     expires: String? = nil, asked: Bool = false) -> MemorySaveRequest {
        MemorySaveRequest(text: text, kindHint: kind, expiresPhrase: expires, replacesAlias: replaces, askedPrivate: asked,
                          signalsChange: change, source: .voiceAsked, surface: .lens)
    }

    private struct NotSaved: Error {}

    private func mustSave(_ outcome: MemorySaveOutcome, file: StaticString = #filePath, line: UInt = #line) throws -> MemoryRecord {
        guard case .saved(let record, _) = outcome else {
            XCTFail("expected saved, got \(outcome)", file: file, line: line)
            throw NotSaved()
        }
        return record
    }

    /// A vault whose migration is done, so backup and sync are live.
    private func migratedVault(keys: FakeMemoryKeys = FakeMemoryKeys(), store: MemoryBlobStore = FakeMemoryStore(),
                               server: FakeMemoryServer, mode: MemoryBackupMode = .iCloudKeychain) async throws -> MemoryVault {
        let vault = makeVault(keys: keys, store: store, server: server)
        await vault.unlock()
        try await vault.runMigration(MemoryMigrationPlan(), backup: mode)
        return vault
    }

    // MARK: Save path

    func testSaveCommitsEncryptedAndSurvivesARestart() async throws {
        let keys = FakeMemoryKeys(), store = FakeMemoryStore()
        let vault = makeVault(keys: keys, store: store)
        await vault.unlock()
        XCTAssertEqual(vault.state, .ready)
        let record = try mustSave(await vault.save(ask("Gym locker 108, code 4471")))
        XCTAssertEqual(record.text, "Gym locker 108, code 4471")
        XCTAssertEqual(record.maskedText, "Gym locker 108, code [sealed]")
        XCTAssertTrue(record.isPrivate)
        XCTAssertEqual(record.subject, "locker")
        XCTAssertEqual(vault.records.map(\.id), [record.id])
        // Ciphertext only on disk.
        for row in store.rows.values {
            XCTAssertNil(row.blob.range(of: Data("4471".utf8)))
            XCTAssertNil(row.blob.range(of: Data("locker".utf8)))
        }
        // A fresh vault (app restart) decrypts the same record.
        let again = makeVault(keys: keys, store: store)
        await again.unlock()
        XCTAssertEqual(again.records, [record])
        XCTAssertTrue(again.lensItem(record).id.hasPrefix("m_"))
        XCTAssertEqual(again.lensItem(record).fact, "Gym locker 108, code 4471")
    }

    func testModeRefusalsAndLimits() async throws {
        let off = makeVault()
        let offOutcome = await off.save(ask("Bin day is Thursday"))
        XCTAssertEqual(offOutcome, .refused(.memoryOff))
        let keys = FakeMemoryKeys()
        keys.locked = true
        let locked = makeVault(keys: keys)
        await locked.unlock()
        XCTAssertEqual(locked.state, .locked)
        let lockedOutcome = await locked.save(ask("Bin day is Thursday"))
        XCTAssertEqual(lockedOutcome, .refused(.memoryLocked))
        let vault = makeVault()
        await vault.unlock()
        let tooLong = await vault.save(ask(String(repeating: "a", count: 301)))
        XCTAssertEqual(tooLong, .refused(.invalidArguments))
        let blank = await vault.save(ask("   "))
        XCTAssertEqual(blank, .refused(.invalidArguments))
        var typed = ask(String(repeating: "b", count: 1_500))
        typed.source = .phoneTyped
        typed.surface = .phone
        _ = try mustSave(await vault.save(typed))
    }

    func testDuplicateReturnsTheExistingNote() async throws {
        let vault = makeVault()
        await vault.unlock()
        let first = try mustSave(await vault.save(ask("Bike lock combination is 3719")))
        let dup = await vault.save(ask("bike lock combination is three seven one nine."))
        XCTAssertEqual(dup, .duplicate(first))
        XCTAssertEqual(vault.records.count, 1)
    }

    func testChangeWordingUpdatesAndUndoRestoresInOneStep() async throws {
        let vault = makeVault()
        await vault.unlock()
        let old = try mustSave(await vault.save(ask("Gym locker 214")))
        let outcome = await vault.save(ask("Gym locker 108 now", change: true))
        guard case .saved(let new, let replaced) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(replaced?.id, old.id)
        XCTAssertEqual(vault.records.map(\.id), [new.id], "the old note is hidden at once")
        XCTAssertTrue(vault.recall(MemoryRecallQuery(text: "locker")).hits.allSatisfy { $0.recordId == new.id })
        let undone = await vault.undoSave(id: new.id)
        XCTAssertTrue(undone)
        XCTAssertEqual(vault.records.map(\.id), [old.id])
    }

    func testOldNoteWithACodeAsksAndNotNowKeepsBoth() async throws {
        let vault = makeVault()
        await vault.unlock()
        let old = try mustSave(await vault.save(ask("Gym locker is 214, code 1902")))
        let outcome = await vault.save(ask("Gym locker 108", change: true))
        guard case .needsUpdateConfirmation(let proposed, let conflict) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(conflict, MemoryConflict(existingId: old.id, reason: .oldHeldMore(note: "Old note also had a code")))
        XCTAssertEqual(vault.records.count, 1, "nothing committed before the wearer chooses")
        _ = await vault.commitAsNew(proposed)
        XCTAssertEqual(Set(vault.records.map(\.id)), [old.id, proposed.id])
        // Update replaces, with the old held for Undo, then deleted after the window.
        let third = await vault.save(ask("Gym locker 300"))
        guard case .needsUpdateConfirmation(let p3, let c3) = third else { return XCTFail("\(third)") }
        let updated = await vault.confirmUpdate(proposed: p3, replacing: c3.existingId)
        guard case .saved(_, let replaced) = updated else { return XCTFail("\(updated)") }
        XCTAssertNotNil(replaced)
        clock.now = clock.now.addingTimeInterval(31)
        await vault.commitPendingForgets(undoWindow: 30)
        XCTAssertFalse(vault.records.contains { $0.id == c3.existingId })
    }

    func testReplacesAliasFromTheModel() async throws {
        let vault = makeVault()
        await vault.unlock()
        let bins = try mustSave(await vault.save(ask("Bin day is Thursday")))
        let alias = vault.alias(for: bins.id)
        let outcome = await vault.save(ask("Bins go out on Friday now", change: true, replaces: alias))
        guard case .saved(_, let replaced) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(replaced?.id, bins.id)
    }

    func testPersonLinkingFromTheWearersWords() async throws {
        let vault = makeVault()
        await vault.unlock()
        let partner = try mustSave(await vault.save(ask("Sam Patel's partner is Alex")))
        XCTAssertEqual(vault.persons.map(\.name), ["Sam Patel"])
        XCTAssertEqual(partner.personId, vault.persons.first?.id)
        let birthday = try mustSave(await vault.save(ask("Sam Patel's birthday is 14 November")))
        XCTAssertEqual(birthday.personId, partner.personId)
        XCTAssertEqual(vault.persons.count, 1)
        let hits = vault.recall(MemoryRecallQuery(text: "When is Sam's birthday?")).hits
        XCTAssertEqual(hits.first?.recordId, birthday.id)
        // Undo of the first save of a person removes the person only when nothing else uses it.
        let undone = await vault.undoSave(id: birthday.id)
        XCTAssertTrue(undone)
        XCTAssertEqual(vault.persons.count, 1)
    }

    // MARK: Forget, Undo, expiry, pins

    func testForgetHidesAtOnceUndoRestoresAndCommitDeletes() async throws {
        let store = FakeMemoryStore(), keys = FakeMemoryKeys()
        let vault = makeVault(keys: keys, store: store)
        await vault.unlock()
        let record = try mustSave(await vault.save(ask("Hotel room is 512")))
        let pending = try XCTUnwrap(vault.forget(id: record.id))
        XCTAssertTrue(vault.records.isEmpty)
        XCTAssertTrue(vault.recall(MemoryRecallQuery(text: "hotel room")).hits.isEmpty)
        XCTAssertTrue(vault.undoForget(pending.token))
        XCTAssertEqual(vault.records.map(\.id), [record.id])
        let again = try XCTUnwrap(vault.forget(id: record.id))
        await vault.commitPendingForgets(undoWindow: 8)
        XCTAssertNotNil(store.rows[record.id], "inside the window nothing is deleted")
        clock.now = clock.now.addingTimeInterval(9)
        await vault.commitPendingForgets(undoWindow: 8)
        XCTAssertNil(store.rows[record.id])
        XCTAssertFalse(vault.undoForget(again.token))
    }

    func testAppDyingInsideTheUndoWindowLetsTheForgetGoAhead() async throws {
        let store = FakeMemoryStore(), keys = FakeMemoryKeys()
        let vault = makeVault(keys: keys, store: store)
        await vault.unlock()
        let record = try mustSave(await vault.save(ask("Wedding table is 12")))
        _ = vault.forget(id: record.id)
        // The app dies: a new vault object at next launch.
        let next = makeVault(keys: keys, store: store)
        await next.unlock()
        XCTAssertTrue(next.records.isEmpty)
        XCTAssertNil(store.rows[record.id])
    }

    func testExpiryKeepAndDeleteAndGrace() async throws {
        let vault = makeVault()
        await vault.unlock()
        let room = try mustSave(await vault.save(ask("Hotel room is 512", expires: "for today")))
        XCTAssertNotNil(room.expiresAt)
        let spot = try mustSave(await vault.save(MemorySaveRequest(text: "Level 3, row F", saveSpot: true,
                                                                           source: .voiceAsked, surface: .lens)))
        XCTAssertEqual(spot.kind, .place)
        XCTAssertEqual(spot.expiresAt, clock.now.addingTimeInterval(MemoryLimits.placeDefaultSeconds))
        clock.now = clock.now.addingTimeInterval(25 * 3600)
        await vault.commitPendingForgets(undoWindow: 8) // republishes
        XCTAssertEqual(Set(vault.expired.map(\.id)), [room.id, spot.id])
        XCTAssertTrue(vault.records.isEmpty)
        XCTAssertTrue(vault.recall(MemoryRecallQuery(text: "hotel room")).hits.isEmpty)
        try await vault.keepExpired(id: room.id)
        XCTAssertEqual(vault.records.map(\.id), [room.id])
        try await vault.deleteExpired(id: spot.id)
        XCTAssertTrue(vault.expired.isEmpty)
        // Past the 24 h grace an expired note is deleted like a forget.
        let bike = try mustSave(await vault.save(ask("Bike at the station racks", expires: "2 hours")))
        clock.now = clock.now.addingTimeInterval(27 * 3600)
        await vault.commitPendingForgets(undoWindow: 8)
        XCTAssertFalse(vault.expired.contains { $0.id == bike.id })
    }

    func testPinsArePreferencesOnlyAndAtMostThree() async throws {
        let vault = makeVault()
        await vault.unlock()
        var prefs: [MemoryRecord] = []
        for text in ["I'm vegetarian", "Call me Dan", "I prefer aisle seats", "My usual coffee is an oat flat white"] {
            prefs.append(try mustSave(await vault.save(ask(text, kind: .preference))))
        }
        let fact = try mustSave(await vault.save(ask("Bin day is Thursday")))
        do {
            try await vault.setPinned(id: fact.id, true)
            XCTFail("a fact cannot be pinned")
        } catch {
            XCTAssertEqual(error as? MemoryVaultRuleError, .notPreference)
        }
        for p in prefs.prefix(3) { try await vault.setPinned(id: p.id, true) }
        do {
            try await vault.setPinned(id: prefs[3].id, true)
            XCTFail("a fourth pin")
        } catch {
            XCTAssertEqual(error as? MemoryVaultRuleError, .pinnedFull)
        }
        XCTAssertEqual(vault.pinned().count, 3)
    }

    func testEditAndPrivateSwitches() async throws {
        let vault = makeVault()
        await vault.unlock()
        let note = try mustSave(await vault.save(ask("Bin day is Thursday")))
        let edited = try await vault.edit(id: note.id, text: "Bin day is Thursday, gate code 2580")
        XCTAssertEqual(edited.version, 2)
        XCTAssertEqual(edited.source, .phoneEdited)
        XCTAssertEqual(edited.maskedText, "Bin day is Thursday, gate code [sealed]")
        XCTAssertTrue(edited.isPrivate)
        try await vault.setPrivate(id: note.id, true, sealWhole: true)
        XCTAssertEqual(vault.records.first?.maskedText, "[sealed]")
        try await vault.setPrivate(id: note.id, false, sealWhole: false)
        XCTAssertEqual(vault.records.first?.maskedText, "Bin day is Thursday, gate code [sealed]")
        XCTAssertTrue(vault.records.first?.isPrivate == true, "a sealed note stays private")
    }

    func testUsesLogKeepsTheLastTwenty() async throws {
        let vault = makeVault()
        await vault.unlock()
        let note = try mustSave(await vault.save(ask("Bin day is Thursday")))
        for _ in 0..<25 { vault.noteUse(ids: [note.id], conversationId: nil) }
        XCTAssertEqual(vault.uses(of: note.id).count, 20)
    }

    // MARK: Crypto (§3.2)

    func testAADSwapReplayTamperAndWrongWorkspaceAllFailWithoutDeleting() async throws {
        let keys = FakeMemoryKeys(), store = FakeMemoryStore()
        let vault = makeVault(keys: keys, store: store)
        await vault.unlock()
        let a = try mustSave(await vault.save(ask("Gym locker is 108")))
        let b = try mustSave(await vault.save(ask("Hotel room is 512")))
        let rowA = try XCTUnwrap(store.rows[a.id]), rowB = try XCTUnwrap(store.rows[b.id])

        // Swap: A's blob under B's id.
        var swapped = rowB
        swapped.blob = rowA.blob
        store.rows[b.id] = swapped
        var check = makeVault(keys: keys, store: store)
        await check.unlock()
        XCTAssertEqual(check.state, .failed)
        XCTAssertEqual(store.rows.count, 2, "nothing deleted")
        store.rows[b.id] = rowB

        // Replay: an old blob presented as a newer version.
        var replay = rowA
        replay.version = 2
        store.rows[a.id] = replay
        check = makeVault(keys: keys, store: store)
        await check.unlock()
        XCTAssertEqual(check.state, .failed)
        store.rows[a.id] = rowA

        // Tamper: one flipped bit.
        var tampered = rowA
        tampered.blob[tampered.blob.count - 1] ^= 0x01
        store.rows[a.id] = tampered
        check = makeVault(keys: keys, store: store)
        await check.unlock()
        XCTAssertEqual(check.state, .failed)
        store.rows[a.id] = rowA

        // Another workspace binding.
        check = makeVault(keys: keys, store: store, binding: "ws-2")
        await check.unlock()
        XCTAssertEqual(check.state, .failed)

        check = makeVault(keys: keys, store: store)
        await check.unlock()
        XCTAssertEqual(check.state, .ready)
        XCTAssertEqual(check.records.count, 2)
    }

    func testCryptoRoundTripAndRecoveryKeyFormat() throws {
        let mk = Data((0..<32).map { UInt8($0) })
        let key = try MemoryCrypto.dataKey(masterKey: mk)
        let person = MemoryPerson(id: UUID(), name: "Sam", aliases: ["sam"], relation: nil, createdAt: Date(), updatedAt: Date())
        let blob = try MemoryCrypto.seal(MemoryEnvelope(person: person), id: person.id, version: 3, binding: "ws", key: key)
        XCTAssertEqual(try MemoryCrypto.open(blob, id: person.id, version: 3, binding: "ws", key: key).person, person)
        XCTAssertThrowsError(try MemoryCrypto.open(blob, id: person.id, version: 4, binding: "ws", key: key))
        XCTAssertThrowsError(try MemoryCrypto.open(blob, id: UUID(), version: 3, binding: "ws", key: key))
        let rk = MemoryCrypto.newRecoveryKey()
        XCTAssertEqual(rk.count, 26)
        XCTAssertTrue(rk.allSatisfy { Base32.alphabet.contains($0) })
        XCTAssertEqual(Base32.decode(rk)?.count, 16)
        XCTAssertEqual(Base32.encode(Base32.decode(rk.lowercased())!), rk)
        XCTAssertNotNil(MemoryCrypto.recoveryBackupKey(rk))
        // Too large for the 8 KB backup limit.
        var big = MemoryCoreVaultTests.sampleRecord(text: String(repeating: "x", count: 9_000))
        big.version = 1
        XCTAssertThrowsError(try MemoryCrypto.seal(MemoryEnvelope(record: big), id: big.id, version: 1, binding: "ws", key: key))
    }

    static func sampleRecord(text: String) -> MemoryRecord {
        MemoryRecord(id: UUID(), kind: .fact, text: text, subject: nil, sealedSpans: [], isPrivate: false, pinned: false,
                     personId: nil, place: nil, createdAt: Date(), updatedAt: Date(), dateUnknown: false, timeZone: "UTC",
                     expiresAt: nil, source: .phoneTyped, consentSurface: .phone, version: 1)
    }

    func testRealSQLiteStoreRoundTripAndDestroy() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("memory-test-\(UUID().uuidString)")
        let store = MemorySQLiteStore(directory: dir)
        let row = MemoryBlobRow(id: UUID(), version: 2, updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                blob: Data([1, 2, 3, 4]), backupDoc: nil, dirty: true)
        try store.upsert(row)
        var updated = row
        updated.backupDoc = "doc_abcdefghijklmnop"
        updated.dirty = false
        try store.upsert(updated)
        XCTAssertEqual(try store.allRows(), [updated])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(MemorySQLiteStore.fileName).path))
        try store.delete(id: row.id)
        XCTAssertEqual(try store.allRows(), [])
        try store.destroy()
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        // A destroyed store reopens empty on the next use.
        XCTAssertEqual(try store.allRows(), [])
        try store.destroy()
    }

    // MARK: Backup and sync (§3.3)

    func testBackupPushesCiphertextOnlyAndANewPhoneRestores() async throws {
        let server = FakeMemoryServer()
        let keys = FakeMemoryKeys()
        let vault = try await migratedVault(keys: keys, server: server)
        XCTAssertTrue(keys.hasSyncedCopy())
        let record = try mustSave(await vault.save(ask("Bike lock combination is 3719")))
        await vault.sync()
        XCTAssertEqual(server.docs.count, 1)
        for blob in server.allBlobBytes {
            XCTAssertNil(blob.range(of: Data("3719".utf8)))
            XCTAssertNil(blob.range(of: Data("Bike".utf8)))
        }
        XCTAssertFalse(server.docs.keys.contains(record.id.uuidString), "doc ids are random")
        XCTAssertEqual(vault.backup.pendingPushes, 0)

        // A new phone: the iCloud Keychain copy is adopted, the backup restores, read-only.
        let newKeys = FakeMemoryKeys()
        newKeys.synced = keys.synced
        let phone2 = makeVault(keys: newKeys, server: server, defaults: UserDefaults(suiteName: suiteName + "-2"))
        await phone2.unlock()
        let restored = try await phone2.restoreFromBackup(recoveryKey: nil)
        XCTAssertEqual(restored, 1)
        XCTAssertEqual(phone2.records.map(\.text), ["Bike lock combination is 3719"])
        XCTAssertTrue(phone2.readOnly)
        let readOnlySave = await phone2.save(ask("Bin day is Thursday"))
        XCTAssertEqual(readOnlySave, .refused(.failed))
        phone2.makePrimary()
        _ = try mustSave(await phone2.save(ask("Bin day is Thursday")))
        UserDefaults().removePersistentDomain(forName: suiteName + "-2")
    }

    func testRecoveryKeyBackupOpensOnlyWithTheKey() async throws {
        let server = FakeMemoryServer()
        let vault = try await migratedVault(server: server, mode: .phoneOnly)
        _ = try mustSave(await vault.save(ask("Hotel room is 512")))
        let maybeKey = try await vault.setBackup(.recoveryKey)
        let rk = try XCTUnwrap(maybeKey)
        XCTAssertEqual(vault.currentRecoveryKey, rk)
        await vault.sync()
        XCTAssertEqual(server.docs.count, 1)

        let otherDefaults = UserDefaults(suiteName: suiteName + "-3")!
        let phone2 = makeVault(keys: FakeMemoryKeys(), server: server, defaults: otherDefaults)
        await phone2.unlock()
        do {
            _ = try await phone2.restoreFromBackup(recoveryKey: MemoryCrypto.newRecoveryKey())
            XCTFail("a wrong key must not open the backup")
        } catch {}
        let phone3 = makeVault(keys: FakeMemoryKeys(), server: server, defaults: UserDefaults(suiteName: suiteName + "-4")!)
        await phone3.unlock()
        let restored3 = try await phone3.restoreFromBackup(recoveryKey: rk)
        XCTAssertEqual(restored3, 1)
        XCTAssertEqual(phone3.records.map(\.text), ["Hotel room is 512"])
        for s in ["-3", "-4"] { UserDefaults().removePersistentDomain(forName: suiteName + s) }
    }

    func testLastWriterWinsByVersionAndTombstonesBeatOlderEdits() async throws {
        let server = FakeMemoryServer()
        let keys = FakeMemoryKeys()
        let vault = try await migratedVault(keys: keys, server: server)
        let note = try mustSave(await vault.save(ask("Bin day is Thursday")))
        await vault.sync()

        // Another (primary) phone with the same key edits it to version 2.
        let other = makeVault(keys: keys, store: FakeMemoryStore(), server: server, defaults: UserDefaults(suiteName: suiteName + "-5")!)
        await other.unlock()
        _ = try await other.restoreFromBackup(recoveryKey: nil)
        other.makePrimary()
        clock.now = clock.now.addingTimeInterval(60)
        _ = try await other.edit(id: note.id, text: "Bin day is Friday")
        await other.sync()

        await vault.sync()
        XCTAssertEqual(vault.records.first?.text, "Bin day is Friday", "higher version wins")

        // The other phone forgets it: the tombstone beats this phone's older copy.
        _ = other.forget(id: note.id)
        clock.now = clock.now.addingTimeInterval(60)
        await other.commitPendingForgets(undoWindow: 8)
        await other.sync()
        await vault.sync()
        XCTAssertTrue(vault.records.isEmpty)
        UserDefaults().removePersistentDomain(forName: suiteName + "-5")
    }

    func testWebWipeSeenOnNextContactForgetsEverythingLocally() async throws {
        let server = FakeMemoryServer()
        let keys = FakeMemoryKeys()
        let vault = try await migratedVault(keys: keys, server: server)
        var wiped = 0
        vault.onWipe.append { wiped += 1 }
        _ = try mustSave(await vault.save(ask("Bin day is Thursday")))
        await vault.sync()
        // The owner presses Forget everything on the web.
        _ = try await server.wipe()
        await vault.sync()
        XCTAssertTrue(vault.records.isEmpty)
        XCTAssertEqual(wiped, 1)
        XCTAssertEqual(keys.destroyed, 1)
        XCTAssertEqual(vault.state, .ready, "a fresh, empty vault")
        // The same wipe is not applied twice.
        _ = try mustSave(await vault.save(ask("Hotel room is 512")))
        await vault.sync()
        XCTAssertEqual(vault.records.count, 1)
        XCTAssertEqual(wiped, 1)
    }

    func testFailedPushesStayQueuedAndNeverBlockASave() async throws {
        let server = FakeMemoryServer()
        let vault = try await migratedVault(server: server)
        server.failPuts = true
        _ = try mustSave(await vault.save(ask("Bin day is Thursday")))
        await vault.sync()
        XCTAssertEqual(vault.backup.pendingPushes, 1)
        server.failPuts = false
        await vault.sync()
        XCTAssertEqual(vault.backup.pendingPushes, 0)
        XCTAssertEqual(server.docs.count, 1)
    }

    // MARK: Forget everything (§7.3, MG5 with fakes)

    func testForgetEverythingMG5() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("memory-mg5-\(UUID().uuidString)")
        let store = MemorySQLiteStore(directory: dir)
        let keys = FakeMemoryKeys()
        let server = FakeMemoryServer()
        let vault = try await migratedVault(keys: keys, store: store, server: server)
        var hooks = 0
        vault.onWipe.append { hooks += 1 }
        let note = try mustSave(await vault.save(ask("Gym locker 108, code 4471")))
        vault.noteUse(ids: [note.id], conversationId: nil)
        await vault.sync()
        XCTAssertEqual(server.docs.count, 1)
        let oldKey = keys.key
        let fileBefore = try Data(contentsOf: dir.appendingPathComponent(MemorySQLiteStore.fileName))

        try await vault.forgetEverything()

        XCTAssertEqual(keys.destroyed, 1, "MK and its synced copy destroyed")
        XCTAssertNotEqual(keys.key, oldKey, "a new key for the empty vault")
        XCTAssertTrue(server.docs.isEmpty, "backup wiped")
        XCTAssertNotNil(server.wipedAt)
        XCTAssertEqual(hooks, 1, "offer book and used set cleared through onWipe")
        XCTAssertTrue(vault.records.isEmpty)
        XCTAssertTrue(vault.uses(of: note.id).isEmpty)
        XCTAssertEqual(try store.allRows(), [], "store files deleted; a new empty store")
        let fileAfter = (try? Data(contentsOf: dir.appendingPathComponent(MemorySQLiteStore.fileName))) ?? Data()
        XCTAssertNotEqual(fileAfter, fileBefore)
        XCTAssertTrue(keys.hasSyncedCopy(), "iCloud Keychain backup stays chosen for the new key")
        // Our own wipe is not re-applied at the next sync.
        _ = try mustSave(await vault.save(ask("Hotel room is 512")))
        await vault.sync()
        XCTAssertEqual(vault.records.count, 1)
        try? FileManager.default.removeItem(at: dir)
    }

    func testForgetEverythingOfflineQueuesTheBackupWipe() async throws {
        final class OfflineServer: FakeMemoryServer, @unchecked Sendable {
            var offline = true
            override func wipe() async throws -> Date? {
                if offline { throw MemoryVaultError.server(code: "transport") }
                return try await super.wipe()
            }
        }
        let server = OfflineServer()
        let vault = try await migratedVault(server: server)
        _ = try mustSave(await vault.save(ask("Bin day is Thursday")))
        await vault.sync()
        try await vault.forgetEverything()
        XCTAssertTrue(vault.records.isEmpty, "local data is gone at once")
        XCTAssertEqual(server.docs.count, 1)
        server.offline = false
        await vault.sync()
        XCTAssertTrue(server.docs.isEmpty, "the queued wipe ran at the next sync")
    }

    // MARK: Migration (§12)

    func testPlanSeparatesClipsAndKeepsBytes() {
        let vault = makeVault()
        let notes = [LegacyNote(id: "n1", text: "Gym locker 108, code 4471  ", savedAt: nil),
                     LegacyNote(id: "n2", text: "AI answer saved by you.\n\nThe Pret menu lists…", savedAt: nil)]
        let plan = vault.planMigration(notes)
        XCTAssertEqual(plan.records.map(\.id), ["n1"])
        XCTAssertEqual(plan.clips.map(\.id), ["n2"])
        XCTAssertEqual(plan.verifiedNoteIds, ["n1", "n2"])
    }

    func testMigrationWritesVerifiesBacksUpThenMigratesOut() async throws {
        let server = FakeMemoryServer()
        let keys = FakeMemoryKeys()
        let store = FakeMemoryStore()
        let vault = makeVault(keys: keys, store: store, server: server)
        await vault.unlock()
        let dated = Date(timeIntervalSince1970: 1_780_000_000)
        let notes = [LegacyNote(id: "a", text: "Gym locker 108, code 4471", savedAt: dated),
                     LegacyNote(id: "b", text: "Wifi at Mum's: rosemary22 ✓ café", savedAt: nil),
                     LegacyNote(id: "c", text: "AI answer saved by you. Pret sells…", savedAt: nil)]
        try await vault.runMigration(vault.planMigration(notes), backup: .iCloudKeychain)
        guard case .done = vault.migration else { return XCTFail("\(vault.migration)") }
        XCTAssertEqual(vault.records.count, 2)
        let byText = Dictionary(uniqueKeysWithValues: vault.records.map { ($0.text, $0) })
        XCTAssertEqual(Data(byText["Wifi at Mum's: rosemary22 ✓ café"]!.text.utf8), Data("Wifi at Mum's: rosemary22 ✓ café".utf8))
        XCTAssertEqual(byText["Gym locker 108, code 4471"]?.createdAt, dated)
        XCTAssertEqual(byText["Gym locker 108, code 4471"]?.dateUnknown, false)
        XCTAssertEqual(byText["Wifi at Mum's: rosemary22 ✓ café"]?.dateUnknown, true, "no invented dates")
        XCTAssertTrue(vault.records.allSatisfy { $0.source == .migrated })
        XCTAssertEqual(server.migratedIds, ["a", "b", "c"])
        let firstMigrate = try XCTUnwrap(server.calls.firstIndex(of: "migrateOut"))
        XCTAssertEqual(server.calls.prefix(firstMigrate).filter { $0 == "put" }.count, 2, "pushed and acked before migrate-out")
        // The path flips only now, and survives a restart.
        let again = makeVault(keys: keys, store: store, server: server)
        guard case .done = again.migration else { return XCTFail("migration state not persisted") }
        XCTAssertEqual(MemoryPath.resolve(memoryEnabled: true, flagVault: true, flagV2: true, migration: again.migration), .vault)
    }

    func testMigrationFailureBeforeMigrateOutDeletesNothingOnTheServer() async throws {
        let server = FakeMemoryServer()
        server.failPuts = true
        let vault = makeVault(server: server)
        await vault.unlock()
        let plan = vault.planMigration([LegacyNote(id: "a", text: "Bin day is Thursday", savedAt: nil)])
        do {
            try await vault.runMigration(plan, backup: .iCloudKeychain)
            XCTFail("the push failed")
        } catch {}
        XCTAssertFalse(server.calls.contains("migrateOut"))
        XCTAssertEqual(vault.migration, .failed(code: "backup_failed"))
        // Retry on the next launch reuses the local copy (no duplicates).
        server.failPuts = false
        try await vault.runMigration(plan, backup: .iCloudKeychain)
        XCTAssertEqual(vault.records.count, 1)
    }

    func testNotesChangedIsReportedForTheRetry() async throws {
        let server = FakeMemoryServer()
        server.migrateOutError = .server(code: "notes_changed")
        let vault = makeVault(server: server)
        await vault.unlock()
        do {
            try await vault.runMigration(vault.planMigration([LegacyNote(id: "a", text: "Bin day", savedAt: nil)]), backup: .phoneOnly)
            XCTFail("notes changed")
        } catch MemoryVaultError.server(let code) {
            XCTAssertEqual(code, "notes_changed")
        }
        XCTAssertEqual(vault.migration, .failed(code: "notes_changed"))
        XCTAssertEqual(MemoryPath.resolve(memoryEnabled: true, flagVault: true, flagV2: true, migration: vault.migration), .legacyNotes)
    }

    func testRecoveryKeyChosenOnTheMigrationScreenIsShownOnce() async throws {
        let server = FakeMemoryServer()
        let vault = makeVault(server: server)
        await vault.unlock()
        try await vault.runMigration(vault.planMigration([LegacyNote(id: "a", text: "Bin day", savedAt: nil)]), backup: .recoveryKey)
        let shown = try XCTUnwrap(vault.recoveryKeyToShow)
        XCTAssertEqual(shown.count, 26)
        vault.recoveryKeyShown()
        XCTAssertNil(vault.recoveryKeyToShow)
        XCTAssertEqual(vault.currentRecoveryKey, shown)
    }

    func testImportCopyIsReadOnlyAndFollowsTheServer() async throws {
        let server = FakeMemoryServer()
        let vault = makeVault(server: server)
        await vault.unlock()
        let notes = [LegacyNote(id: "a", text: "Bin day is Thursday", savedAt: nil),
                     LegacyNote(id: "b", text: "Hotel room is 512", savedAt: nil),
                     LegacyNote(id: "c", text: "AI answer saved by you. x", savedAt: nil)]
        await vault.importReadOnlyCopy(notes)
        XCTAssertEqual(vault.migration, .importedCopy(count: 2))
        XCTAssertEqual(vault.records.count, 2)
        XCTAssertTrue(server.calls.isEmpty, "the server is untouched in S4a")
        await vault.importReadOnlyCopy(Array(notes.dropFirst()))
        XCTAssertEqual(vault.records.map(\.text), ["Hotel room is 512"])
        vault.setMigrationAwaitingChoice(count: 1)
        XCTAssertEqual(vault.migration, .awaitingChoice(count: 1))
        try await vault.runMigration(vault.planMigration(Array(notes.dropFirst())), backup: .phoneOnly)
        XCTAssertEqual(vault.records.map(\.text), ["Hotel room is 512"], "the copy is reused, not duplicated")
        XCTAssertEqual(server.migratedIds, ["b", "c"])
    }

    // MARK: Review fixes (memory v2 review, 1 Oct)

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    func testMigrationDropsCopiesOfNotesForgottenOrEditedSinceTheImport() async throws {
        let server = FakeMemoryServer()
        let vault = makeVault(server: server)
        await vault.unlock()
        let texts = ["Bin day is Thursday", "Hotel room is 512", "Wifi password at Mum's is rosemary22",
                     "Car parked on level 3", "Dentist is Dr Lowe"]
        let notes = texts.enumerated().map { LegacyNote(id: "n\($0.offset)", text: $0.element, savedAt: nil) }
        await vault.importReadOnlyCopy(notes)
        XCTAssertEqual(vault.records.count, 5)
        // On the 5-note path since the import: n0 forgotten, n1 edited.
        var current = Array(notes.dropFirst())
        current[0] = LegacyNote(id: "n1", text: "Hotel room is now 618", savedAt: nil)
        try await vault.runMigration(vault.planMigration(current), backup: .iCloudKeychain)
        XCTAssertEqual(Set(vault.records.map(\.text)), Set(current.map(\.text)), "forget means gone; no stale copy")
        XCTAssertEqual(vault.records.count, 4)
        XCTAssertEqual(server.docs.values.filter { $0.deletedAt == nil }.count, 4, "only the current notes are backed up")
    }

    func testImportCopyFollowsAnEditedServerNote() async throws {
        let vault = makeVault(server: FakeMemoryServer())
        await vault.unlock()
        await vault.importReadOnlyCopy([LegacyNote(id: "a", text: "Hotel room is 512", savedAt: nil)])
        await vault.importReadOnlyCopy([LegacyNote(id: "a", text: "Hotel room is 618", savedAt: nil)])
        XCTAssertEqual(vault.records.map(\.text), ["Hotel room is 618"])
    }

    func testLostMigrateOutAnswerFinishesOnTheNextLaunchAsTheMainPhone() async throws {
        let server = FakeMemoryServer()
        server.migrateOutCommitsThenFails = true
        let keys = FakeMemoryKeys(), store = FakeMemoryStore()
        let vault = makeVault(keys: keys, store: store, server: server)
        await vault.unlock()
        let notes = [LegacyNote(id: "a", text: "Bin day is Thursday", savedAt: nil)]
        do {
            try await vault.runMigration(vault.planMigration(notes), backup: .iCloudKeychain)
            XCTFail("the answer was lost")
        } catch {}
        XCTAssertEqual(server.migratedIds, ["a"], "the server committed")
        // Next launch: the server says memoryMoved; this phone sent the move.
        let again = makeVault(keys: keys, store: store, server: server)
        await again.unlock()
        XCTAssertTrue(again.migrateOutWasSent)
        let finished = await again.finishInterruptedMigration(serverSaysMoved: true)
        XCTAssertTrue(finished)
        guard case .done = again.migration else { return XCTFail("\(again.migration)") }
        XCTAssertFalse(again.readOnly, "the only phone with the notes stays the main phone")
        XCTAssertEqual(again.records.map(\.text), ["Bin day is Thursday"])
        XCTAssertFalse(again.migrateOutWasSent)
    }

    func testICloudRestoreWorksWhenTheSyncedKeyArrivesAfterTheFirstUnlock() async throws {
        let server = FakeMemoryServer()
        let keys = FakeMemoryKeys()
        let vault = try await migratedVault(keys: keys, server: server)
        _ = try mustSave(await vault.save(ask("Bike lock combination is 3719")))
        await vault.sync()
        let name = suiteName + "-late"
        let late = FakeMemoryKeys()   // no synced copy yet: the first unlock mints a key
        let phone2 = makeVault(keys: late, server: server, defaults: UserDefaults(suiteName: name)!)
        await phone2.unlock()
        XCTAssertEqual(phone2.state, .ready)
        late.synced = keys.synced     // iCloud Keychain delivers the copy later
        let restored = try await phone2.restoreFromBackup(recoveryKey: nil)
        XCTAssertEqual(restored, 1)
        XCTAssertEqual(phone2.records.map(\.text), ["Bike lock combination is 3719"])
        XCTAssertTrue(phone2.readOnly)
        UserDefaults().removePersistentDomain(forName: name)
    }

    func testAWrongRecoveryKeyLeavesNothingBehindAndAnEmptyRestoreIsNotReadOnly() async throws {
        let server = FakeMemoryServer()
        let vault = try await migratedVault(server: server, mode: .phoneOnly)
        _ = try mustSave(await vault.save(ask("Hotel room is 512")))
        _ = try await vault.setBackup(.recoveryKey)
        await vault.sync()
        let name = suiteName + "-wrong"
        let phone2 = makeVault(keys: FakeMemoryKeys(), server: server, defaults: UserDefaults(suiteName: name)!)
        await phone2.unlock()
        do {
            _ = try await phone2.restoreFromBackup(recoveryKey: MemoryCrypto.newRecoveryKey())
            XCTFail("a wrong key must not open the backup")
        } catch {
            XCTAssertEqual(error as? MemoryVaultError, .decryptFailed)
        }
        XCTAssertNil(phone2.currentRecoveryKey, "the wrong key is not kept")
        XCTAssertEqual(phone2.backup.mode, .undecided)
        UserDefaults().removePersistentDomain(forName: name)

        let emptyName = suiteName + "-empty"
        let phone3 = makeVault(keys: FakeMemoryKeys(), server: FakeMemoryServer(), defaults: UserDefaults(suiteName: emptyName)!)
        await phone3.unlock()
        let n = try await phone3.restoreFromBackup(recoveryKey: MemoryCrypto.newRecoveryKey())
        XCTAssertEqual(n, 0)
        XCTAssertFalse(phone3.readOnly, "nothing restored: the meta row alone never makes a phone read-only")
        UserDefaults().removePersistentDomain(forName: emptyName)
    }

    func testForgetEverythingFencesAPullInFlight() async throws {
        let server = FakeMemoryServer()
        let vault = try await migratedVault(server: server)
        _ = try mustSave(await vault.save(ask("Bin day is Thursday")))
        await vault.sync()
        XCTAssertEqual(server.docs.count, 1)
        server.holdNextPage = true
        let syncing = Task { await vault.sync() }
        await waitUntil { server.held != nil }
        try await vault.forgetEverything()
        server.held?.resume()
        await syncing.value
        XCTAssertTrue(vault.records.isEmpty, "the old page never lands in the fresh vault")
        XCTAssertTrue(server.docs.isEmpty)
    }

    func testBackupOffClearsTheBackupWithoutAWipe() async throws {
        let server = FakeMemoryServer()
        let vault = try await migratedVault(server: server)
        _ = try mustSave(await vault.save(ask("Bin day is Thursday")))
        await vault.sync()
        XCTAssertEqual(server.docs.count, 1)
        _ = try await vault.setBackup(.phoneOnly)
        await waitUntil { server.calls.contains("clearBackup") }
        XCTAssertFalse(server.calls.contains("wipe"), "backup off is not Forget everything (saved answers stay)")
        XCTAssertNil(server.wipedAt)
        XCTAssertTrue(server.docs.isEmpty)
        XCTAssertEqual(vault.records.count, 1)
        // On again: every note goes up under a new document.
        _ = try await vault.setBackup(.iCloudKeychain)
        await waitUntil { server.docs.count == 1 }
        XCTAssertEqual(vault.backup.pendingPushes, 0)
    }

    func testUndatedMigratedNotesAreNeverSavedToday() async throws {
        let vault = makeVault(server: FakeMemoryServer())
        await vault.unlock()
        await vault.importReadOnlyCopy(["Boiler service is due", "Spare key is with Jo", "Bins go out on Thursday",
                                        "Passport is in the desk", "Router is in the hall"]
            .enumerated().map { LegacyNote(id: "u\($0.offset)", text: $0.element, savedAt: nil) })
        let dated = try mustSave(await vault.save(ask("Dentist is on Friday at 3")))
        clock.now = clock.now.addingTimeInterval(60)
        let result = vault.recall(MemoryRecallQuery(text: "what did I save today"))
        XCTAssertTrue(result.isTimeList)
        XCTAssertEqual(result.hits.map(\.recordId), [dated.id], "no invented dates")
    }

    func testRelockInsideTheForgetEverythingWindowKeepsItsUndo() async throws {
        let vault = makeVault()
        await vault.unlock()
        _ = try mustSave(await vault.save(ask("Bin day is Thursday")))
        XCTAssertTrue(vault.beginForgetEverything())
        vault.lockDown()
        await vault.unlock()
        XCTAssertTrue(vault.records.isEmpty, "still hidden inside the window")
        XCTAssertTrue(vault.undoForgetEverything())
        XCTAssertEqual(vault.records.map(\.text), ["Bin day is Thursday"])
    }

    func testHideItAllIsReversibleAndWhichPersonCanBeLeftUnlinked() async throws {
        let vault = makeVault()
        await vault.unlock()
        let note = try mustSave(await vault.save(ask("Bin day is Thursday")))
        try await vault.setHiddenFromModel(id: note.id, true)
        XCTAssertEqual(vault.record(id: note.id)?.maskedText, "[sealed]")
        try await vault.setHiddenFromModel(id: note.id, false)
        XCTAssertEqual(vault.record(id: note.id)?.sealedSpans, [])
        XCTAssertEqual(vault.record(id: note.id)?.isPrivate, true)

        _ = try mustSave(await vault.save(ask("Sam Patel's birthday is 3 May")))
        _ = try mustSave(await vault.save(ask("Sam Okafor's flat is number 12")))
        let unlinked = try mustSave(await vault.save(ask("Sam likes jazz")))
        XCTAssertEqual(vault.personFixups.map(\.record.id), [unlinked.id])
        vault.dismissPersonFixup(id: unlinked.id)
        XCTAssertTrue(vault.personFixups.isEmpty)
        XCTAssertTrue(vault.ambiguousPersonNotes().isEmpty)
    }

    func testSendAuditRedactsSealedValuesInContextText() {
        let line = "Lens shows: memory recalled \"Gym locker 108, code 4471\""
        let (text, count) = MemorySendAudit.redact(line, sealedValues: ["4471"])
        XCTAssertEqual(count, 1)
        XCTAssertFalse(text.contains("4471"))
        XCTAssertTrue(text.contains("[sealed]"))
        XCTAssertEqual(MemorySendAudit.leaks(text, sealedValues: ["4471"]), 0)
        XCTAssertEqual(MemorySendAudit.redact("nothing here", sealedValues: ["4471"]).count, 0)
    }

    // MARK: Export (§7.4)

    func testExportHasEveryFieldAndAReadableText() async throws {
        clock.now = MemoryCoreRankerTests.iso("2026-10-01T18:00:00+01:00")
        let vault = makeVault()
        await vault.unlock()
        _ = try mustSave(await vault.save(ask("Gym locker 108, code 4471")))
        _ = try mustSave(await vault.save(ask("Sam Patel's partner is Alex")))
        let bundle = try vault.export()
        XCTAssertEqual(bundle.jsonFileName, "aster-memory-2026-10-01.json")
        XCTAssertFalse(bundle.includesPlaces)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bundle.json) as? [String: Any])
        XCTAssertEqual((json["records"] as? [Any])?.count, 2)
        XCTAssertEqual((json["persons"] as? [Any])?.count, 1)
        XCTAssertTrue(bundle.text.contains("Gym locker 108, code 4471"), "the export is the wearer's own copy, unmasked")
        XCTAssertTrue(bundle.text.contains("Sam Patel"))
    }
}
