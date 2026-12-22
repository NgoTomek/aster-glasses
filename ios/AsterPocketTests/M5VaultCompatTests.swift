// Patch M5 P5 vault tests (docs/memory-import-m5/SPEC.md rev 2 §2.1-§2.5; T9, T9b, T20 and the import store):
// - T9: every import row type seals under 8 KB at its worst case; a thumb over 3 KB is re-encoded or dropped.
// - T9b: a test-only copy of the M4 `MemoryEnvelope` / `MemoryRecord` decoder opens an M5 fact row; an M4-style unlock
//   over a main store written by M5 succeeds; an M5 unlock with an authenticated unknown-member row is ready with one
//   opaque row; an M4 key never opens an import row.
// - T20: `409 memory_full` marks the row refused, no retry loop, cleared once something is deleted.
// - Import store: commit, schedule chunks, delete with derived data, pull routing, Forget everything.
// Fakes (`FakeMemoryKeys`, `FakeMemoryStore`, `FakeMemoryServer`) come from MemoryCoreVaultTests.swift.
// Nothing here is a phone or hardware measurement.

import CryptoKit
import XCTest

// MARK: - M4 decoder snapshot (test-only copy, patch-m4 Shared/MemoryTypes.swift + MemoryCrypto.swift)

/// M4's `MemoryRecord` exactly: no `importOrigin`, no `documentId` (synthesized Codable ignores unknown keys).
private struct M4Record: Codable, Equatable {
    let id: UUID
    var kind: MemoryKind
    var text: String
    var subject: String?
    var sealedSpans: [SealedSpan]
    var isPrivate: Bool
    var pinned: Bool
    var personId: UUID?
    var place: PlaceFix?
    let createdAt: Date
    var updatedAt: Date
    var dateUnknown: Bool
    var timeZone: String
    var expiresAt: Date?
    var source: MemorySource
    var consentSurface: MemoryConsentSurface
    var version: Int
    var sourceConversation: UUID? = nil
}

/// M4's `MemoryEnvelope` members (memo types are unchanged in M5 and reused).
private struct M4Envelope: Codable {
    var record: M4Record?
    var person: MemoryPerson?
    var meta: MemoryVaultMeta?
    var memo: MemoStoredHead?
    var memoPart: MemoTranscriptPart?

    var id: UUID? { record?.id ?? person?.id ?? memo?.rowId ?? memoPart?.id ?? (meta != nil ? MemoryVaultMeta.rowId : nil) }
}

/// M4's `MemoryCrypto.open`: any error (GCM, JSON, id) is `decryptFailed`.
private func m4Open(_ blob: Data, id: UUID, version: Int, binding: String, key: SymmetricKey) throws -> M4Envelope {
    do {
        let box = try AES.GCM.SealedBox(combined: blob)
        let plain = try AES.GCM.open(box, using: key, authenticating: MemoryCrypto.aad(id: id, version: version, binding: binding))
        let envelope = try JSONDecoder().decode(M4Envelope.self, from: plain)
        guard envelope.id == id else { throw MemoryVaultError.decryptFailed }
        if let record = envelope.record, record.version != version { throw MemoryVaultError.decryptFailed }
        return envelope
    } catch {
        throw MemoryVaultError.decryptFailed
    }
}

/// A server that refuses NEW documents past `cap` with `409 memory_full` (pairing.py semantics).
private final class CappedMemoryServer: FakeMemoryServer, @unchecked Sendable {
    var cap = 1
    var refusals = 0
    override func put(doc: String, blob: Data, version: Int, ifVersion: Int?) async throws -> MemoryBackupPutResult {
        let live = docs.values.filter { $0.deletedAt == nil }.count
        if docs[doc]?.deletedAt != nil || docs[doc] == nil, live >= cap {
            calls.append("put_refused")
            refusals += 1
            throw MemoryVaultError.server(code: "memory_full")
        }
        return try await super.put(doc: doc, blob: blob, version: version, ifVersion: ifVersion)
    }
}

@MainActor
final class M5VaultCompatTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""
    private let clock = MemoryTestClock()
    private let masterKey = Data((0..<32).map { UInt8($0 &* 7 &+ 3) })

    override func setUp() async throws {
        suiteName = "m5-vault-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeVault(keys: FakeMemoryKeys? = nil, store: FakeMemoryStore = FakeMemoryStore(),
                           importStore: FakeMemoryStore? = FakeMemoryStore(), server: FakeMemoryServer? = nil,
                           defaults custom: UserDefaults? = nil) -> MemoryVault {
        let vault = MemoryVault()
        let clock = self.clock
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        vault.configure(MemoryVault.Dependencies(keys: keys ?? FakeMemoryKeys(key: masterKey), store: store, backup: server,
                                                 workspaceBinding: "ws-1", defaults: custom ?? defaults, calendar: calendar,
                                                 now: { clock.now }, importStore: importStore))
        return vault
    }

    private func doc(_ sha: String = "abc", status: DocStatus = .reading) -> MemoryDocument {
        MemoryDocument(id: UUID(), importOrigin: ImportOrigin.share, kind: .image, title: "Photo", kindGuess: nil, summary: nil,
                       createdAt: clock.now, updatedAt: clock.now, mime: "image/jpeg", pageCount: nil, sha256: sha, thumbId: nil,
                       textPartIds: [], scheduleSetId: nil, factIds: [], status: status, statusLine: nil, attempts: 0,
                       lastAttemptAt: nil, originalStored: true, url: nil)
    }

    private func entry(_ weekday: Int, _ start: String, _ end: String, _ title: String, room: String? = nil) -> ScheduleEntry {
        ScheduleEntry(id: UUID(), weekday: weekday, start: start, end: end, title: title, shortTitle: nil, kind: "Lecture",
                      location: room, notes: nil, group: nil, weeks: [1...5, 7...11], weeksText: "1-5, 7-11", cycleSlot: nil,
                      dateRanges: nil, dates: nil, timePrinted: true, check: false, checkReason: nil, latestNoteId: nil,
                      edited: false, agreement: .both)
    }

    private func set(_ id: UUID = UUID(), docId: UUID) -> ScheduleSet {
        ScheduleSet(id: id, label: "Autumn term 2026 timetable", kind: .classes, timezone: "Europe/London", validFrom: "2026-09-28",
                    validTo: "2026-12-11", validToSource: .printed, week1Monday: "2026-09-28", anchored: true, cycle: nil,
                    exceptDates: [], hasParallel: false, hiddenGroups: [], documentIds: [docId], importOrigin: ImportOrigin.share,
                    status: .active, replacedBy: nil, replacedAt: nil, weekdayCoverage: [], truncated: false,
                    createdAt: clock.now, updatedAt: clock.now, version: 1)
    }

    private func fact(_ text: String) -> MemorySaveRequest {
        MemorySaveRequest(text: text, kindHint: .fact, source: .autoLearned, surface: .phone)
    }

    // MARK: T9 worst-case rows

    func testT9WorstCaseRowsSealUnderTheBackupBlob() throws {
        let key = SymmetricKey(size: .bits256)
        var d = doc()
        d.title = String(repeating: "W", count: 80)
        d.summary = String(repeating: "😀", count: 280)
        d.factIds = (0..<12).map { _ in UUID() }
        d.textPartIds = (0..<8).map { _ in UUID() }
        d.url = "https://" + String(repeating: "a", count: MemoryDocument.urlChars - 8)
        d.kindGuess = "timetable"
        d.statusLine = String(repeating: "x", count: 80)
        d.thumbId = UUID()
        d.scheduleSetId = UUID()
        d.lastAttemptAt = clock.now
        let sealedDoc = try MemoryCrypto.sealImport(ImportEnvelope(document: d), id: d.id, version: 1, binding: "ws-1", key: key)
        XCTAssertLessThanOrEqual(sealedDoc.count + 16, MemoryLimits.backupBlobBytes)

        let thumb = DocThumb(id: UUID(), docId: d.id, jpeg: Data(repeating: 0xFF, count: MemoryLimits.thumbBytes))
        let sealedThumb = try MemoryCrypto.sealImport(ImportEnvelope(thumb: thumb), id: thumb.id, version: 1, binding: "ws-1", key: key)
        XCTAssertLessThanOrEqual(sealedThumb.count + 16, MemoryLimits.backupBlobBytes)

        // A 6,000-byte text part, worst-case escaping (quotes, controls, 4-byte characters).
        let nasty = String(repeating: "\"\u{1}😀/", count: 4_000)
        let slice = MemoTranscriptPart.slices(nasty)[0]
        let part = MemoryDocTextPart(id: UUID(), docId: d.id, index: 7, text: slice, updatedAt: clock.now)
        let sealedPart = try MemoryCrypto.sealImport(ImportEnvelope(textPart: part), id: part.id, version: 1, binding: "ws-1", key: key)
        XCTAssertLessThanOrEqual(sealedPart.count + 16, MemoryLimits.backupBlobBytes)

        // 40 entries with every field at its cap: packed into chunks that each seal under 8 KB.
        let maximal = (0..<40).map { i in
            ScheduleEntry(id: UUID(), weekday: 1 + i % 7, start: "09:00", end: "11:00", title: String(repeating: "T", count: 80),
                          shortTitle: String(repeating: "s", count: 18), kind: String(repeating: "k", count: 40),
                          location: String(repeating: "L", count: 80), notes: String(repeating: "n", count: 200),
                          group: String(repeating: "g", count: 80), weeks: (1...20).map { $0...$0 },
                          weeksText: String(repeating: "1", count: 80), cycleSlot: 1,
                          dateRanges: [DateRange(from: "2026-09-28", to: "2026-12-11")], dates: ["2026-10-01", "2026-10-08"],
                          timePrinted: false, check: true, checkReason: .notPrinted, latestNoteId: UUID(), edited: true,
                          agreement: .first)
        }
        let groups = try MemoryVault.packEntries(maximal.map(MemoryVault.clamped))
        XCTAssertEqual(groups.flatMap { $0 }.count, 40)
        for (i, group) in groups.enumerated() {
            XCTAssertLessThanOrEqual(group.count, MemoryLimits.entriesPerChunk)
            let chunk = ScheduleEntryChunk(id: UUID(), setId: UUID(), index: i, entries: group, updatedAt: clock.now)
            let sealed = try MemoryCrypto.sealImport(ImportEnvelope(scheduleChunk: chunk), id: chunk.id, version: 1, binding: "ws-1", key: key)
            XCTAssertLessThanOrEqual(sealed.count + 16, MemoryLimits.backupBlobBytes)
        }
        // A typical timetable entry list packs many entries per row.
        let typical = (0..<40).map { entry(1 + $0 % 5, "09:00", "11:00", "Algorithms and Data Structures \($0)", room: "Harland Building S2.01") }
        let typicalGroups = try MemoryVault.packEntries(typical)
        XCTAssertLessThanOrEqual(typicalGroups.count, 3)
    }

    func testT9ThumbOverBudgetIsReencodedOrDropped() {
        var tried: [Double] = []
        let fitted = ImportThumbBudget.fit { q in
            tried.append(q)
            return Data(count: q > 0.3 ? 5_000 : 2_000)
        }
        XCTAssertEqual(fitted?.count, 2_000)
        XCTAssertEqual(tried, [0.5, 0.4, 0.3])
        XCTAssertNil(ImportThumbBudget.fit { _ in Data(count: 4_000) })
    }

    func testThumbOverBudgetIsNotStoredOnCommit() async throws {
        let vault = makeVault()
        await vault.unlock()
        let d = try vault.commitDocument(doc(), thumbJPEG: Data(count: MemoryLimits.thumbBytes + 1))
        XCTAssertNil(d.thumbId)
        let small = try vault.commitDocument(doc("other"), thumbJPEG: Data(count: 1_000))
        XCTAssertNotNil(small.thumbId.flatMap(vault.thumb(id:)))
    }

    // MARK: T9b compatibility

    func testT9bM4DecoderOpensAnM5FactRowAndM4UnlockSucceeds() async throws {
        let store = FakeMemoryStore()
        let vault = makeVault(store: store)
        await vault.unlock()
        // Review fix: an imported fact must name a stored document.
        let docId = try vault.commitDocument(doc()).id
        guard case .saved(let saved, _) = await vault.saveImported(fact("Student at Northbridge University"),
                                                                    importOrigin: ImportOrigin.share, documentId: docId) else {
            return XCTFail("imported fact not saved")
        }
        XCTAssertEqual(saved.importOrigin, ImportOrigin.share)
        XCTAssertEqual(saved.documentId, docId)
        XCTAssertEqual(saved.source, .autoLearned)
        _ = try vault.commitDocument(doc())
        // M4-style unlock: every main-store row opens with the M4 decoder and the main key.
        let key = try MemoryCrypto.dataKey(masterKey: masterKey)
        XCTAssertFalse(store.rows.isEmpty)
        var opened = 0
        for row in store.rows.values {
            let envelope = try m4Open(row.blob, id: row.id, version: row.version, binding: "ws-1", key: key)
            if let record = envelope.record {
                XCTAssertEqual(record.id, saved.id)
                XCTAssertEqual(record.text, saved.text)
                opened += 1
            }
        }
        XCTAssertEqual(opened, 1)
    }

    func testT9bImportRowsNeverOpenUnderTheMainKey() async throws {
        let importStore = FakeMemoryStore()
        let vault = makeVault(importStore: importStore)
        await vault.unlock()
        _ = try vault.commitDocument(doc())
        let key = try MemoryCrypto.dataKey(masterKey: masterKey)
        XCTAssertFalse(importStore.rows.isEmpty)
        for row in importStore.rows.values {
            XCTAssertThrowsError(try m4Open(row.blob, id: row.id, version: row.version, binding: "ws-1", key: key))
            XCTAssertThrowsError(try MemoryCrypto.open(row.blob, id: row.id, version: row.version, binding: "ws-1", key: key))
        }
    }

    func testT9bAuthenticatedUnknownMemberRowIsKeptOpaque() async throws {
        let store = FakeMemoryStore()
        let key = try MemoryCrypto.dataKey(masterKey: masterKey)
        // A row a later build wrote: authenticates, but no member this build knows.
        let futureId = UUID()
        let plain = Data(#"{"futureThing":{"id":"\#(futureId.uuidString)","x":1}}"#.utf8)
        let blob = try MemoryCrypto.sealRaw(plain, id: futureId, version: 1, binding: "ws-1", key: key)
        store.rows[futureId] = MemoryBlobRow(id: futureId, version: 1, updatedAt: clock.now, blob: blob, backupDoc: nil, dirty: false)
        // A record with an unknown enum value (a future kind) is opaque too.
        let enumId = UUID()
        let record = #"{"record":{"id":"\#(enumId.uuidString)","kind":"event","text":"x","sealedSpans":[],"isPrivate":false,"pinned":false,"createdAt":0,"updatedAt":0,"dateUnknown":false,"timeZone":"UTC","source":"autoLearned","consentSurface":"phone","version":1}}"#
        store.rows[enumId] = MemoryBlobRow(id: enumId, version: 1, updatedAt: clock.now,
                                           blob: try MemoryCrypto.sealRaw(Data(record.utf8), id: enumId, version: 1, binding: "ws-1", key: key),
                                           backupDoc: nil, dirty: true)
        let vault = makeVault(store: store)
        await vault.unlock()
        XCTAssertEqual(vault.state, .ready)
        XCTAssertEqual(vault.opaqueRowCount, 2)
        XCTAssertTrue(vault.records.isEmpty)
        // Kept, not deleted.
        XCTAssertNotNil(store.rows[futureId])
        XCTAssertNotNil(store.rows[enumId])
        // A tampered row still stops the vault.
        var bad = store.rows[futureId]!
        bad.blob[bad.blob.count - 1] ^= 0xFF
        store.rows[futureId] = bad
        let again = makeVault(store: store)
        await again.unlock()
        XCTAssertEqual(again.state, .failed)
    }

    func testOpaqueRowsAreNeverPushed() async throws {
        let store = FakeMemoryStore()
        let key = try MemoryCrypto.dataKey(masterKey: masterKey)
        let futureId = UUID()
        let plain = Data(#"{"futureThing":{"id":"\#(futureId.uuidString)"}}"#.utf8)
        store.rows[futureId] = MemoryBlobRow(id: futureId, version: 1, updatedAt: clock.now,
                                             blob: try MemoryCrypto.sealRaw(plain, id: futureId, version: 1, binding: "ws-1", key: key),
                                             backupDoc: nil, dirty: true)
        let server = FakeMemoryServer()
        let vault = makeVault(store: store, server: server)
        await vault.unlock()
        try await vault.runMigration(MemoryMigrationPlan(), backup: .iCloudKeychain)
        await vault.sync()
        XCTAssertFalse(server.calls.contains("put"))
        XCTAssertNotNil(store.rows[futureId])
    }

    // MARK: T20 backup full

    func testT20MemoryFullMarksRowRefusedWithoutARetryLoop() async throws {
        let server = CappedMemoryServer()
        server.cap = 1
        let vault = makeVault(server: server)
        await vault.unlock()
        try await vault.runMigration(MemoryMigrationPlan(), backup: .iCloudKeychain)
        guard case .saved(let first, _) = await vault.save(fact("My locker is 108")),
              case .saved = await vault.save(fact("The gym opens at 6")) else { return XCTFail("not saved") }
        await vault.sync()
        XCTAssertEqual(vault.backupRefusedCount, 1)
        XCTAssertEqual(vault.backup.pendingPushes, 0)
        let refusalsAfterFirst = server.refusals
        // No retry loop: further syncs do not try the refused row again.
        await vault.sync()
        await vault.sync()
        XCTAssertEqual(server.refusals, refusalsAfterFirst)
        XCTAssertEqual(vault.backupRefusedCount, 1)
        // Something is deleted: the tombstone reaches the server, the refused row is tried once more and fits.
        _ = vault.forget(id: first.id)
        clock.now = clock.now.addingTimeInterval(60)
        await vault.commitPendingForgets(undoWindow: 1)
        await vault.sync()
        XCTAssertEqual(vault.backupRefusedCount, 0)
        XCTAssertEqual(server.docs.values.filter { $0.deletedAt == nil }.count, 1)
    }

    func testT20RefusedIdsSurviveARestart() async throws {
        let server = CappedMemoryServer()
        server.cap = 0
        let store = FakeMemoryStore()
        let vault = makeVault(store: store, server: server)
        await vault.unlock()
        try? await vault.runMigration(MemoryMigrationPlan(), backup: .iCloudKeychain)
        _ = await vault.save(fact("The gym opens at 6"))
        await vault.sync()
        XCTAssertEqual(vault.backupRefusedCount, 1)
        let restarted = makeVault(store: store, server: server)
        XCTAssertEqual(restarted.backupRefusedCount, 1)
    }

    // MARK: Import store

    func testCommitDocumentScheduleAndSnapshot() async throws {
        let vault = makeVault()
        await vault.unlock()
        XCTAssertTrue(vault.importReady)
        let d = try vault.commitDocument(doc("hash-1"))
        XCTAssertEqual(vault.documents.map(\.id), [d.id])
        XCTAssertEqual(vault.documents(sha256: "hash-1").map(\.id), [d.id])
        let s = set(docId: d.id)
        let entries = (0..<90).map { entry(1 + $0 % 5, "09:00", "10:00", "Class \($0)") }
        let saved = try vault.saveSchedule(s, entries: entries)
        XCTAssertEqual(saved.weekdayCoverage, [1, 2, 3, 4, 5])
        XCTAssertEqual(vault.scheduleSnapshot.activeSets.map(\.id), [s.id])
        XCTAssertEqual(vault.scheduleSnapshot.entries[s.id]?.map(\.title), entries.map(\.title))
        XCTAssertEqual(vault.scheduleReader.scheduleSnapshot, vault.scheduleSnapshot)
        // Rewriting with fewer entries removes surplus chunks; the order is kept.
        _ = try vault.saveSchedule(saved, entries: Array(entries.prefix(3)))
        XCTAssertEqual(vault.scheduleSnapshot.entries[s.id]?.count, 3)
        // A restart reads the same import store.
        let updated = try vault.updateDocument(id: d.id) { $0.status = .done; $0.scheduleSetId = s.id }
        XCTAssertEqual(updated.version, 2)
    }

    func testImportStoreSurvivesRestartAndCapsApply() async throws {
        let store = FakeMemoryStore(), importStore = FakeMemoryStore()
        let vault = makeVault(store: store, importStore: importStore)
        await vault.unlock()
        let d = try vault.commitDocument(doc())
        let s = set(docId: d.id)
        _ = try vault.saveSchedule(s, entries: [entry(1, "09:00", "11:00", "Algorithms")])
        try vault.saveDocumentText(docId: d.id, text: "Student no.\n20481234\nAlgorithms 09:00-11:00")
        let again = makeVault(store: store, importStore: importStore)
        await again.unlock()
        XCTAssertEqual(again.state, .ready)
        XCTAssertEqual(again.documents.map(\.id), [d.id])
        XCTAssertEqual(again.scheduleSnapshot.entries[s.id]?.map(\.title), ["Algorithms"])
        XCTAssertFalse(again.documentText(docId: d.id).contains("20481234"))
        XCTAssertTrue(again.documentText(docId: d.id).contains("09:00-11:00"))
        // 600 active entries at most.
        let tooMany = (0..<601).map { entry(1 + $0 % 5, "09:00", "10:00", "C\($0)") }
        XCTAssertThrowsError(try again.saveSchedule(set(docId: d.id), entries: tooMany))
    }

    func testDeleteDocumentAlsoDeletesWhatCameFromIt() async throws {
        let vault = makeVault()
        await vault.unlock()
        let d = try vault.commitDocument(doc())
        var deleted: [UUID] = []
        vault.onDocumentDeleted.append { deleted.append($0) }
        guard case .saved(let f, _) = await vault.saveImported(fact("Studies Computer Science"), importOrigin: ImportOrigin.share,
                                                              documentId: d.id) else { return XCTFail("not saved") }
        let s = set(docId: d.id)
        _ = try vault.saveSchedule(s, entries: [entry(1, "09:00", "11:00", "Algorithms")])
        XCTAssertEqual(vault.importedFacts(documentId: d.id).map(\.id), [f.id])
        try vault.deleteDocument(id: d.id, alsoDerived: true)
        XCTAssertTrue(vault.documents.isEmpty)
        XCTAssertNil(vault.record(id: f.id))
        XCTAssertTrue(vault.scheduleSnapshot.sets.isEmpty)
        XCTAssertEqual(deleted, [d.id])
    }

    func testDeleteDocumentKeepingDerivedData() async throws {
        let vault = makeVault()
        await vault.unlock()
        let d = try vault.commitDocument(doc())
        guard case .saved(let f, _) = await vault.saveImported(fact("Studies Computer Science"), importOrigin: ImportOrigin.share,
                                                              documentId: d.id) else { return XCTFail("not saved") }
        _ = try vault.saveSchedule(set(docId: d.id), entries: [entry(1, "09:00", "11:00", "Algorithms")])
        try vault.deleteDocument(id: d.id, alsoDerived: false)
        XCTAssertNotNil(vault.record(id: f.id))
        XCTAssertEqual(vault.scheduleSnapshot.sets.first?.documentIds, [])
    }

    func testForgetEverythingDestroysTheImportStore() async throws {
        let importStore = FakeMemoryStore()
        let vault = makeVault(importStore: importStore)
        await vault.unlock()
        _ = try vault.commitDocument(doc())
        var wiped = 0
        vault.onWipe.append { wiped += 1 }
        try await vault.forgetEverything()
        XCTAssertGreaterThanOrEqual(importStore.destroyed, 1)
        XCTAssertTrue(vault.documents.isEmpty)
        XCTAssertTrue(importStore.rows.isEmpty)
        XCTAssertEqual(wiped, 1)
        XCTAssertEqual(vault.state, .ready)
    }

    /// Landing fix (leave-now, 26 Oct): `scheduleReader` is the copy UpcomingSource reads (the lens's upcoming list, the
    /// schedule line and leave-now's timetable trips). Memory off and Forget everything empty it with `scheduleSnapshot`.
    /// Before, `publishImport` refreshed the box only when the snapshot changed, and `lockDown` had already emptied the
    /// snapshot, so the deleted timetable stayed in the box until a relaunch. Memory on again brings the kept timetable
    /// back to both (Memory off keeps the files).
    func testMemoryOffAndForgetEverythingEmptyTheScheduleReader() async throws {
        let vault = makeVault()
        await vault.unlock()
        let d = try vault.commitDocument(doc())
        _ = try vault.saveSchedule(set(docId: d.id), entries: [entry(1, "09:00", "11:00", "Algorithms", room: "Bush House (S) 2.01")])
        let titles: (ScheduleSnapshot) -> [String] = { $0.entries.values.flatMap { $0 }.map(\.title) }
        XCTAssertEqual(titles(vault.scheduleReader.scheduleSnapshot), ["Algorithms"])

        // Memory off: the plaintext leaves RAM, the reader's copy with it.
        vault.lockDown()
        XCTAssertEqual(vault.scheduleSnapshot, ScheduleSnapshot())
        XCTAssertEqual(vault.scheduleReader.scheduleSnapshot, ScheduleSnapshot(), "Memory off: no timetable to read")

        // Memory on again: the files stayed, so the timetable is back in both.
        await vault.unlock()
        XCTAssertEqual(titles(vault.scheduleSnapshot), ["Algorithms"])
        XCTAssertEqual(vault.scheduleReader.scheduleSnapshot, vault.scheduleSnapshot)

        // Forget everything: gone from both, with the vault ready (and empty) again.
        try await vault.forgetEverything()
        XCTAssertEqual(vault.state, .ready)
        XCTAssertEqual(vault.scheduleSnapshot, ScheduleSnapshot())
        XCTAssertEqual(vault.scheduleReader.scheduleSnapshot, ScheduleSnapshot(), "Forget everything: no timetable to read")
    }

    /// Landing fix (leave-now, 26 Oct, the final check): Memory off and Forget everything also tell the import owners
    /// (`onImportChanged`: UpcomingSource and the Memory page in AppModel+M5, Time to leave in AppModel+Leave), once each and
    /// only once the reader is empty, so the lens's upcoming list drops the classes and Time to leave checks again at once.
    /// Before, `lockDown` emptied what they read and told none of them: the list kept the deleted classes until its next
    /// publish (up to 5 min), and a class's leave alert stayed pending until the next check (up to 15 min).
    func testMemoryOffAndForgetEverythingTellTheImportOwners() async throws {
        let vault = makeVault()
        await vault.unlock()
        let d = try vault.commitDocument(doc())
        _ = try vault.saveSchedule(set(docId: d.id), entries: [entry(1, "09:00", "11:00", "Algorithms", room: "Bush House (S) 2.01")])
        // What an owner reads when it is told.
        var told: [(reader: ScheduleSnapshot, snapshot: ScheduleSnapshot, documents: Int)] = []
        vault.onImportChanged.append { [unowned vault] in
            told.append((vault.scheduleReader.scheduleSnapshot, vault.scheduleSnapshot, vault.documents.count))
        }

        // Memory off: told once, with nothing left to read.
        vault.lockDown()
        XCTAssertEqual(told.count, 1, "Memory off tells the import owners")
        XCTAssertEqual(told.last?.reader, ScheduleSnapshot(), "Memory off: the reader is already empty when they are told")
        XCTAssertEqual(told.last?.snapshot, ScheduleSnapshot())
        XCTAssertEqual(told.last?.documents, 0)

        // Memory on again: the kept timetable is back.
        await vault.unlock()
        XCTAssertEqual(vault.scheduleReader.scheduleSnapshot.entries.values.flatMap { $0 }.map(\.title), ["Algorithms"])
        let beforeWipe = told.count

        // Forget everything: told once more, again with nothing left to read.
        try await vault.forgetEverything()
        XCTAssertEqual(told.count, beforeWipe + 1, "Forget everything tells the import owners")
        XCTAssertEqual(told.last?.reader, ScheduleSnapshot(), "Forget everything: the reader is already empty when they are told")
        XCTAssertEqual(told.last?.snapshot, ScheduleSnapshot())
        XCTAssertEqual(told.last?.documents, 0)
    }

    /// Wipe fixes (the skeptic's should-fix): Forget everything's 30 s Undo window hides the import store as it hides notes,
    /// people and memos. Inside it the documents, the timetable and the readers' copy read as empty, the import owners are
    /// told once with nothing left to read (UpcomingSource, the Memory page, Time to leave), and an export is refused: it
    /// read every hidden note, and the Memory page's Export stayed on while documents were listed. Undo brings both back
    /// and tells the owners again. Before, the reader, the schedule tool, the lens list and the Schedule: line kept serving
    /// the classes inside the window.
    func testTheUndoWindowHidesTheImportStoreAndUndoBringsItBack() async throws {
        let vault = makeVault()
        await vault.unlock()
        let d = try vault.commitDocument(doc())
        _ = try vault.saveSchedule(set(docId: d.id), entries: [entry(1, "09:00", "11:00", "Algorithms", room: "Bush House (S) 2.01")])
        guard case .saved = await vault.save(fact("My gym locker is 214")) else { return XCTFail("not saved") }
        let titles: (ScheduleSnapshot) -> [String] = { $0.entries.values.flatMap { $0 }.map(\.title) }
        var told: [(reader: ScheduleSnapshot, documents: Int)] = []
        vault.onImportChanged.append { [unowned vault] in told.append((vault.scheduleReader.scheduleSnapshot, vault.documents.count)) }

        XCTAssertTrue(vault.beginForgetEverything())
        XCTAssertTrue(vault.records.isEmpty, "precondition: the notes are hidden")
        XCTAssertEqual(vault.documents, [], "the Memory page lists no document")
        XCTAssertEqual(vault.scheduleSnapshot, ScheduleSnapshot())
        XCTAssertEqual(vault.scheduleReader.scheduleSnapshot, ScheduleSnapshot(), "no timetable to read")
        XCTAssertEqual(told.count, 1, "the import owners are told once")
        XCTAssertEqual(told.last?.reader, ScheduleSnapshot(), "with nothing left to read")
        XCTAssertEqual(told.last?.documents, 0)
        XCTAssertThrowsError(try vault.export(), "nothing the window hides is exported")

        XCTAssertTrue(vault.undoForgetEverything())
        XCTAssertEqual(vault.documents.map(\.id), [d.id], "Undo brings the documents back")
        XCTAssertEqual(titles(vault.scheduleSnapshot), ["Algorithms"])
        XCTAssertEqual(vault.scheduleReader.scheduleSnapshot, vault.scheduleSnapshot)
        XCTAssertEqual(told.count, 2, "and tells the owners again")
        XCTAssertEqual(told.last.map { titles($0.reader) }, ["Algorithms"])
        XCTAssertEqual(try vault.export().text.contains("My gym locker is 214"), true, "the export works again")
    }

    func testNoImportStoreMeansImportsAreOff() async throws {
        let vault = makeVault(importStore: nil)
        await vault.unlock()
        XCTAssertEqual(vault.state, .ready)
        XCTAssertFalse(vault.importReady)
        XCTAssertThrowsError(try vault.commitDocument(doc()))
        let late = FakeMemoryStore()
        vault.attachImportStore(late)
        XCTAssertTrue(vault.importReady)
        _ = try vault.commitDocument(doc())
        XCTAssertFalse(late.rows.isEmpty)
    }

    func testPullRoutesImportRowsToTheImportStore() async throws {
        let server = FakeMemoryServer()
        let a = makeVault(server: server)
        await a.unlock()
        try await a.runMigration(MemoryMigrationPlan(), backup: .iCloudKeychain)
        let d = try a.commitDocument(doc())
        let s = set(docId: d.id)
        _ = try a.saveSchedule(s, entries: [entry(4, "12:00", "13:00", "Discrete Mathematics Seminar", room: "Mercer Hall 2.40")])
        try a.saveDocumentText(docId: d.id, text: "local only")
        _ = await a.saveImported(fact("Studies Computer Science"), importOrigin: ImportOrigin.share, documentId: d.id)
        await a.sync()
        // Thumbs and text parts never travel.
        XCTAssertEqual(server.docs.count, 4)

        // A second phone with the same key (iCloud Keychain copy), fresh stores.
        let otherDefaults = UserDefaults(suiteName: suiteName + "-b")!
        defer { otherDefaults.removePersistentDomain(forName: suiteName + "-b") }
        let bImport = FakeMemoryStore()
        let b = makeVault(importStore: bImport, server: server, defaults: otherDefaults)
        await b.unlock()
        try await b.runMigration(MemoryMigrationPlan(), backup: .iCloudKeychain)
        await b.sync()
        XCTAssertEqual(b.documents.map(\.id), [d.id])
        XCTAssertEqual(b.scheduleSnapshot.entries[s.id]?.first?.title, "Discrete Mathematics Seminar")
        XCTAssertEqual(b.records.first?.documentId, d.id)
        XCTAssertEqual(b.documentText(docId: d.id), "")
        XCTAssertEqual(bImport.rows.count, 3)
        XCTAssertEqual(b.opaqueRowCount, 0)
    }

    func testRecoveryKeyModeRoundTripsImportRows() async throws {
        let server = FakeMemoryServer()
        let a = makeVault(server: server)
        await a.unlock()
        try await a.runMigration(MemoryMigrationPlan(), backup: .recoveryKey)
        let d = try a.commitDocument(doc())
        await a.sync()
        XCTAssertEqual(server.docs.count, 1)
        // Under the recovery import key: neither the main key nor the recovery main key opens it.
        let key = try MemoryCrypto.dataKey(masterKey: masterKey)
        for blob in server.allBlobBytes {
            guard let framed = MemoryBackupFraming.unframe(blob) else { return XCTFail("frame") }
            XCTAssertThrowsError(try m4Open(framed.sealed, id: framed.id, version: 1, binding: "ws-1", key: key))
            XCTAssertEqual(framed.id, d.id)
        }
    }

    func testEntryEditsAndExport() async throws {
        let vault = makeVault()
        await vault.unlock()
        let d = try vault.commitDocument(doc())
        let s = set(docId: d.id)
        var hedged = entry(4, "12:00", "13:00", "Discrete Mathematics Seminar")
        hedged.check = true
        hedged.checkReason = .single
        let other = entry(1, "09:00", "11:00", "Algorithms")
        _ = try vault.saveSchedule(s, entries: [hedged, other])
        // "Looks right" clears the check.
        var fixed = hedged
        fixed.check = false
        fixed.checkReason = nil
        try vault.saveScheduleEntries(setId: s.id, [fixed])
        XCTAssertEqual(vault.scheduleSnapshot.entries[s.id]?.first { $0.id == hedged.id }?.check, false)
        try vault.deleteScheduleEntry(setId: s.id, entryId: other.id)
        XCTAssertEqual(vault.scheduleSnapshot.entries[s.id]?.map(\.id), [hedged.id])
        let bundle = try vault.export()
        let json = String(decoding: bundle.json, as: UTF8.self)
        XCTAssertTrue(json.contains("\"documents\""))
        XCTAssertTrue(json.contains("Discrete Mathematics Seminar"))
        XCTAssertTrue(bundle.text.contains("Timetables"))
    }

    func testPullWithoutAnImportStoreSkipsImportRows() async throws {
        let server = FakeMemoryServer()
        let a = makeVault(server: server)
        await a.unlock()
        try await a.runMigration(MemoryMigrationPlan(), backup: .iCloudKeychain)
        _ = try a.commitDocument(doc())
        await a.sync()
        let otherDefaults = UserDefaults(suiteName: suiteName + "-c")!
        defer { otherDefaults.removePersistentDomain(forName: suiteName + "-c") }
        let b = makeVault(importStore: nil, server: server, defaults: otherDefaults)
        await b.unlock()
        try await b.runMigration(MemoryMigrationPlan(), backup: .iCloudKeychain)
        await b.sync()
        XCTAssertTrue(b.documents.isEmpty)
        XCTAssertEqual(b.opaqueRowCount, 0)
    }

    func testReplacedSetsGoAfterThirtyDays() async throws {
        let store = FakeMemoryStore(), importStore = FakeMemoryStore()
        let vault = makeVault(store: store, importStore: importStore)
        await vault.unlock()
        let d = try vault.commitDocument(doc())
        var old = set(docId: d.id)
        old.status = .replaced
        old.replacedAt = clock.now
        _ = try vault.saveSchedule(old, entries: [entry(1, "09:00", "10:00", "Old")])
        clock.now = clock.now.addingTimeInterval(31 * 24 * 3600)
        let again = makeVault(store: store, importStore: importStore)
        await again.unlock()
        XCTAssertTrue(again.scheduleSnapshot.sets.isEmpty)
    }
}
