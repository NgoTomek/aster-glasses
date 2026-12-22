// Memory v2 end to end, through the REAL vault (MemoryVault + MemorySQLiteStore in a temp dir +
// MemoryCrypto + the real M1 rules) and the REAL conversation engine (MemoryConversation), with
// fakes only for the Keychain, the server and the lens/model host (integration, BUILD_PLAN §7:
// "a test run of the vault path through fakes"). Flow: migration from the 5 server notes ->
// save -> recall (masked) -> update -> Undo window -> forget -> backup -> restore on a second
// phone (read-only until made primary) -> Forget everything with its Undo window.
// Synthetic text only. Nothing here is a phone, pocket or glasses measurement.

import XCTest

@MainActor
final class MemoryEndToEndTests: XCTestCase {
    private var defaults: UserDefaults!
    private var defaults2: UserDefaults!
    private var suites: [String] = []
    private var dirs: [URL] = []
    private let clock = MemoryTestClock()

    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/London")!
        return c
    }

    override func setUp() async throws {
        defaults = newDefaults()
        defaults2 = newDefaults()
    }

    override func tearDown() async throws {
        for s in suites { UserDefaults().removePersistentDomain(forName: s) }
        for d in dirs { try? FileManager.default.removeItem(at: d) }
    }

    private func newDefaults() -> UserDefaults {
        let name = "memory-e2e-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    private func sqlite() -> MemorySQLiteStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("memory-e2e-\(UUID().uuidString)", isDirectory: true)
        dirs.append(dir)
        return MemorySQLiteStore(directory: dir)
    }

    private func makeVault(keys: FakeMemoryKeys, store: MemoryBlobStore, server: FakeMemoryServer, defaults: UserDefaults) -> MemoryVault {
        let vault = MemoryVault()
        let clock = self.clock
        vault.configure(MemoryVault.Dependencies(keys: keys, store: store, backup: server, workspaceBinding: "ws-e2e",
                                                 defaults: defaults, calendar: calendar, now: { clock.now }))
        return vault
    }

    private func engine(for vault: MemoryVault) -> (MemoryConversation, FakeMemoryHost) {
        let host = FakeMemoryHost()
        host.memoryDate = clock.now
        let engine = MemoryConversation(vault: vault)
        engine.host = host
        engine.intentWaitSeconds = 0
        return (engine, host)
    }

    private func args(_ object: [String: JSONValue]) -> String { JSONValue.object(object).encodedString() }

    private static let legacy = [
        LegacyNote(id: "n1", text: "Gym locker 214, code 9911", savedAt: Date(timeIntervalSince1970: 1_780_000_000)),
        LegacyNote(id: "n2", text: "Bin day is Thursday", savedAt: nil),
        LegacyNote(id: "n3", text: "AI answer saved by you. Pret flat white is £3.40", savedAt: nil),
    ]

    func testSaveRecallUpdateForgetBackupRestoreAfterMigration() async throws {
        let server = FakeMemoryServer()
        let keys = FakeMemoryKeys()
        let vault = makeVault(keys: keys, store: sqlite(), server: server, defaults: defaults)
        await vault.unlock()
        XCTAssertEqual(vault.state, .ready)

        // 1. S4a: read-only import copy; nothing on the server is touched.
        await vault.importReadOnlyCopy(Self.legacy)
        XCTAssertEqual(vault.migration, .importedCopy(count: 2))
        XCTAssertNil(server.migratedIds)
        XCTAssertTrue(server.docs.isEmpty, "the import copy is never pushed")

        // 2. Migration (§12): byte-for-byte text, no invented dates, clips stay on the server shelf,
        //    backup pushed and acknowledged BEFORE migrate-out, which names every note.
        try await vault.runMigration(vault.planMigration(Self.legacy), backup: .iCloudKeychain)
        guard case .done = vault.migration else { return XCTFail("migration not done") }
        XCTAssertEqual(Set(server.migratedIds ?? []), ["n1", "n2", "n3"])
        let putIndex = server.calls.firstIndex(of: "put") ?? .max
        let outIndex = server.calls.firstIndex(of: "migrateOut") ?? -1
        XCTAssertLessThan(putIndex, outIndex, "the backup is acknowledged before migrate-out")
        XCTAssertEqual(Set(vault.records.map(\.text)), ["Gym locker 214, code 9911", "Bin day is Thursday"])
        XCTAssertEqual(vault.records.first { $0.text == "Bin day is Thursday" }?.dateUnknown, true)
        XCTAssertNotNil(keys.synced, "D1: the iCloud Keychain copy of the key exists")
        XCTAssertEqual(server.docs.count, 2)
        for blob in server.allBlobBytes {
            XCTAssertNil(String(data: blob, encoding: .utf8).flatMap { $0.contains("9911") ? $0 : nil }, "ciphertext only")
        }

        let (conv, host) = engine(for: vault)

        // 3. Save (path A, grounded): Saved only after the local commit.
        host.say("remember my car is on level 3 row F")
        let saved = await conv.remember(arguments: args(["fact": "Car is on level 3 row F", "basis": "user_asked"]))
        XCTAssertEqual(saved["saved"]?.boolValue, true, "\(saved)")
        XCTAssertEqual(vault.records.count, 3)
        guard case .memory(.saved, "Car is on level 3 row F", _)? = host.cards.last?.content else { return XCTFail("no Saved card") }

        // 4. Recall: the model sees masked text, the lens the real value.
        let recalled = await conv.recall(arguments: args(["query": "what's my gym locker code"]))
        let items = recalled["items"]?.arrayValue ?? []
        let lockerText = items.compactMap { $0["text"]?.stringValue }.first { $0.contains("locker") }
        XCTAssertNotNil(lockerText, "\(recalled)")
        XCTAssertFalse(lockerText?.contains("9911") ?? true, "a sealed value never reaches the model")
        XCTAssertTrue(lockerText?.contains("[sealed]") ?? false)

        // 5. Update with a change word: the old note held a code -> "Update this?"; Update replaces it.
        host.say("remember my gym locker is now 108")
        let update = await conv.remember(arguments: args(["fact": "Gym locker is now 108", "basis": "user_asked"]))
        if update["pending_confirmation"]?.boolValue == true {
            guard case .memory(.updateOffer, _, let meta)? = host.cards.last?.content else { return XCTFail("no Update? card") }
            XCTAssertEqual(meta, "Old note also had a code")
            await conv.lensUpdate(cardId: "card\(host.cards.count)")
        }
        XCTAssertTrue(vault.records.contains { $0.text == "Gym locker is now 108" })
        XCTAssertFalse(vault.records.contains { $0.text.contains("214") }, "the old note is hidden at once")
        // The Undo window ends: the old note is deleted for good and its backup doc tombstoned.
        clock.now = clock.now.addingTimeInterval(30)
        await vault.commitPendingForgets(undoWindow: 8)
        await vault.sync()
        XCTAssertTrue(server.docs.values.contains { $0.deletedAt != nil }, "a tombstone replaces the old note's doc")

        // 6. Forget by voice (one match) with Undo, then the window ends.
        let bin = try XCTUnwrap(vault.records.first { $0.text == "Bin day is Thursday" })
        let forgot = await conv.forget(arguments: args(["memory_id": .string(vault.alias(for: bin.id))]))
        XCTAssertEqual(forgot["forgotten"]?.boolValue, true, "\(forgot)")
        XCTAssertNil(vault.record(id: bin.id), "hidden from recall at once")
        clock.now = clock.now.addingTimeInterval(30)
        await vault.commitPendingForgets(undoWindow: 8)
        await vault.sync()
        XCTAssertEqual(Set(vault.records.map(\.text)), ["Car is on level 3 row F", "Gym locker is now 108"])
        XCTAssertEqual(server.docs.values.filter { $0.deletedAt == nil }.count, 2, "backup holds exactly the live notes")

        // 7. Restore on a second phone from the iCloud Keychain copy: same notes, read-only.
        let keys2 = FakeMemoryKeys()
        keys2.synced = keys.synced
        let phone2 = makeVault(keys: keys2, store: sqlite(), server: server, defaults: defaults2)
        await phone2.unlock()
        XCTAssertEqual(phone2.state, .ready)
        let restored = try await phone2.restoreFromBackup(recoveryKey: nil)
        XCTAssertEqual(restored, 2)
        XCTAssertEqual(Set(phone2.records.map(\.text)), Set(vault.records.map(\.text)))
        XCTAssertTrue(phone2.readOnly)
        let refused = await phone2.save(MemorySaveRequest(text: "Dentist on Friday", source: .phoneTyped, surface: .phone))
        XCTAssertEqual(refused, .refused(.failed), "a read-only phone never writes")
        phone2.makePrimary()
        let written = await phone2.save(MemorySaveRequest(text: "Dentist on Friday", source: .phoneTyped, surface: .phone))
        guard case .saved = written else { return XCTFail("the main phone writes: \(written)") }
    }

    func testRecoveryKeyBackupRestoresOnAnotherPhone() async throws {
        let server = FakeMemoryServer()
        let vault = makeVault(keys: FakeMemoryKeys(), store: sqlite(), server: server, defaults: defaults)
        await vault.unlock()
        // The migration screen's order: setBackup first (key shown once), then the run.
        let shown = try await vault.setBackup(.recoveryKey)
        let key = try XCTUnwrap(shown)
        XCTAssertEqual(key.count, 26)
        try await vault.runMigration(vault.planMigration(Self.legacy), backup: .recoveryKey)
        XCTAssertEqual(vault.currentRecoveryKey, key, "runMigration never makes a second key")

        let phone2 = makeVault(keys: FakeMemoryKeys(), store: sqlite(), server: server, defaults: defaults2)
        await phone2.unlock()
        phone2.setRestoreAvailable(true)
        XCTAssertTrue(phone2.restoreAvailable)
        do {
            _ = try await phone2.restoreFromBackup(recoveryKey: String(repeating: "A", count: 26))
            XCTFail("a wrong key must not restore")
        } catch {
            XCTAssertEqual(error as? MemoryVaultError, .decryptFailed)
        }
        let n = try await phone2.restoreFromBackup(recoveryKey: key)
        XCTAssertEqual(n, 2)
        XCTAssertFalse(phone2.restoreAvailable)
        XCTAssertEqual(Set(phone2.records.map(\.text)), ["Gym locker 214, code 9911", "Bin day is Thursday"])
    }

    func testNotNowOnUpdateKeepsBothNotesInTheRealVault() async throws {
        let vault = makeVault(keys: FakeMemoryKeys(), store: sqlite(), server: FakeMemoryServer(), defaults: defaults)
        await vault.unlock()
        try await vault.runMigration(vault.planMigration(Self.legacy), backup: .phoneOnly)
        let (conv, host) = engine(for: vault)
        host.say("remember my gym locker is 108")
        let out = await conv.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        guard out["pending_confirmation"]?.boolValue == true else {
            return XCTFail("a different locker number without a change word asks first: \(out)")
        }
        await conv.lensNotNow(cardId: "card\(host.cards.count)")
        XCTAssertTrue(vault.records.contains { $0.text == "Gym locker 108" })
        XCTAssertTrue(vault.records.contains { $0.text == "Gym locker 214, code 9911" }, "Not now never replaces")
    }

    func testForgetEverythingHoldsForTheUndoWindowThenWipes() async throws {
        let server = FakeMemoryServer()
        let keys = FakeMemoryKeys()
        let vault = makeVault(keys: keys, store: sqlite(), server: server, defaults: defaults)
        await vault.unlock()
        try await vault.runMigration(vault.planMigration(Self.legacy), backup: .iCloudKeychain)
        var wiped = 0
        vault.onWipe.append { wiped += 1 }

        XCTAssertTrue(vault.beginForgetEverything())
        XCTAssertTrue(vault.records.isEmpty, "everything is hidden at once")
        XCTAssertEqual(vault.recall(MemoryRecallQuery(text: "bin day")).hits, [])
        let during = await vault.save(MemorySaveRequest(text: "New note", source: .phoneTyped, surface: .phone))
        XCTAssertEqual(during, .refused(.failed), "no writes inside the window")
        XCTAssertTrue(vault.undoForgetEverything())
        XCTAssertEqual(vault.records.count, 2, "Undo brings everything back")
        XCTAssertEqual(wiped, 0)

        XCTAssertTrue(vault.beginForgetEverything())
        try await vault.forgetEverything()
        XCTAssertTrue(vault.records.isEmpty)
        XCTAssertEqual(wiped, 1)
        XCTAssertTrue(server.docs.isEmpty, "the backup is wiped")
        XCTAssertEqual(keys.destroyed, 1, "the old key is destroyed")
        XCTAssertFalse(vault.forgetEverythingPending)
    }

    func testForgetEverythingCutShortByTheAppDyingGoesAheadAtNextUnlock() async throws {
        let server = FakeMemoryServer()
        let keys = FakeMemoryKeys()
        let store = sqlite()
        let vault = makeVault(keys: keys, store: store, server: server, defaults: defaults)
        await vault.unlock()
        try await vault.runMigration(vault.planMigration(Self.legacy), backup: .iCloudKeychain)
        XCTAssertTrue(vault.beginForgetEverything())

        // The app dies inside the window: a new process, same files, same key, same defaults.
        let relaunched = makeVault(keys: keys, store: store, server: server, defaults: defaults)
        await relaunched.unlock()
        XCTAssertEqual(relaunched.state, .ready)
        XCTAssertTrue(relaunched.records.isEmpty, "the wipe went ahead")
        XCTAssertEqual(keys.destroyed, 1)
        await relaunched.sync()
        XCTAssertTrue(server.docs.isEmpty, "the backup wipe is sent at the next sync")
    }

    func testSetKindAndPersonLinkOnThePhone() async throws {
        let vault = makeVault(keys: FakeMemoryKeys(), store: sqlite(), server: FakeMemoryServer(), defaults: defaults)
        await vault.unlock()
        try await vault.runMigration(vault.planMigration(Self.legacy), backup: .phoneOnly)
        let bin = try XCTUnwrap(vault.records.first { $0.text == "Bin day is Thursday" })
        try await vault.setKind(id: bin.id, .preference)
        try await vault.setPinned(id: bin.id, true)
        XCTAssertEqual(vault.pinned().map(\.id), [bin.id])
        try await vault.setKind(id: bin.id, .fact)
        XCTAssertTrue(vault.pinned().isEmpty, "a note that stops being a preference loses its pin")

        // Two Sams: a note naming "Sam" stays unlinked and is listed for the phone to ask.
        _ = await vault.save(MemorySaveRequest(text: "Sam Patel's partner is Alex", source: .phoneTyped, surface: .phone))
        _ = await vault.save(MemorySaveRequest(text: "Sam Okafor's birthday is in May", source: .phoneTyped, surface: .phone))
        XCTAssertEqual(vault.persons.count, 2)
        _ = await vault.save(MemorySaveRequest(text: "Sam likes oat milk", source: .phoneTyped, surface: .phone))
        let fixups = vault.ambiguousPersonNotes()
        XCTAssertEqual(fixups.count, 1)
        XCTAssertEqual(fixups.first?.candidates.count, 2)
        let note = try XCTUnwrap(fixups.first?.record)
        try await vault.setPerson(id: note.id, personId: fixups.first?.candidates.first?.id)
        XCTAssertTrue(vault.ambiguousPersonNotes().isEmpty)
        XCTAssertNotNil(vault.record(id: note.id)?.personId)
    }
}
