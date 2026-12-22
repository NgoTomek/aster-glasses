// Wipe fixes (26 Oct), the skeptic's should-fix: Forget everything's 30 s Undo window hid notes, people and memos but not the
// import store. Inside it, the timetable reader, the schedule tool, the lens's upcoming list, the Schedule: context line and
// Time to leave kept serving the classes, and the Memory page kept listing the documents: "what's my next class?" still
// answered right after he tapped Forget everything. Through a REAL MemoryVault and UpcomingSource reading
// `vault.scheduleReader` on London time, with AppModel+M5's import hook (`importStoreChanged`: `upcoming.refresh()`, pinned
// in ForgetEverythingWiringTests). The vault's own half is M5VaultCompatTests'. Synthetic classes only. Nothing here is
// hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class ImportWindowHostTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private var suites: [String] = []

    override func tearDown() async throws {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    }

    private func t(_ hhmm: String) -> Date { monday.at(hhmm, in: london)! }

    /// A real vault holding one Monday 10:00 class, "Algorithms" in "Bush House (S) 2.01", and UpcomingSource reading it
    /// through `vault.scheduleReader` (AppModel+M5's chain).
    private func algorithmsVault() async throws -> (MemoryVault, UpcomingSource) {
        let suite = "import-window-\(UUID().uuidString)"
        suites.append(suite)
        let vault = MemoryVault()
        vault.configure(MemoryVault.Dependencies(keys: WindowKeys(), store: WindowStore(), backup: nil, workspaceBinding: "ws",
                                                 defaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
                                                 importStore: WindowStore()))
        await vault.unlock()
        XCTAssertTrue(vault.importReady)
        let photo = MemoryDocument(id: UUID(), importOrigin: ImportOrigin.share, kind: .image, title: "Photo", kindGuess: nil,
                                   summary: nil, createdAt: t("08:00"), updatedAt: t("08:00"), mime: "image/jpeg",
                                   pageCount: nil, sha256: "window-sha-algorithms", thumbId: nil, textPartIds: [],
                                   scheduleSetId: nil, factIds: [], status: .reading, statusLine: nil, attempts: 0,
                                   lastAttemptAt: nil, originalStored: true, url: nil)
        let document = try vault.commitDocument(photo)
        var term = ScheduleSet(id: UUID(), label: "Term 1", kind: .classes, timezone: "Europe/London", validFrom: "2026-09-28",
                               validTo: "2026-12-11", validToSource: .printed, anchored: true,
                               importOrigin: ImportOrigin.share, status: .active, createdAt: t("08:00"), updatedAt: t("08:00"))
        term.documentIds = [document.id]
        let algorithms = ScheduleEntry(id: UUID(), weekday: 1, start: "10:00", end: "11:00", title: "Algorithms",
                                       location: "Bush House (S) 2.01", timePrinted: true, check: false, agreement: .both)
        _ = try vault.saveSchedule(term, entries: [algorithms])
        let upcoming = UpcomingSource()
        upcoming.store = vault.scheduleReader
        upcoming.zone = { [london] in london }
        return (vault, upcoming)
    }

    /// Inside the window every timetable reader is empty at once: the lens's upcoming list (and the lens is sent it), the
    /// `schedule` tool's input and the Schedule: line. Undo brings each back at once.
    func testTheUndoWindowHidesTheTimetableFromEveryReaderAndUndoBringsItBack() async throws {
        let (vault, upcoming) = try await algorithmsVault()
        var lens: [[String]] = []
        upcoming.onEvents = { events in lens.append(events.map(\.title)) }   // AppModel+M5: lensController.setV2Events
        vault.onImportChanged.append { upcoming.refresh() }                  // AppModel+M5: importStoreChanged()
        let at = t("09:30")
        upcoming.now = { at }
        upcoming.start()
        defer { upcoming.stop() }
        func tool() -> [String] { upcoming.scheduleInput(at: at)?.snapshot.entries.values.flatMap { $0 }.map(\.title) ?? [] }
        func line() -> String { upcoming.contextLine(at: at) ?? "" }
        XCTAssertEqual(upcoming.published?.map(\.title), ["Algorithms"], "precondition: the lens lists the class")
        XCTAssertEqual(tool(), ["Algorithms"], "precondition: the schedule tool reads it")
        XCTAssertTrue(line().contains("Algorithms"), "precondition: the Schedule: line names it: \(line())")

        XCTAssertTrue(vault.beginForgetEverything())
        XCTAssertEqual(upcoming.published?.map(\.title), [], "the lens's list drops the class at once")
        XCTAssertEqual(lens.last, [], "the lens is sent the list without it")
        XCTAssertEqual(tool(), [], "the schedule tool reads no timetable")
        XCTAssertFalse(line().contains("Algorithms"), "no Schedule: line names it: \(line())")

        XCTAssertTrue(vault.undoForgetEverything())
        XCTAssertEqual(upcoming.published?.map(\.title), ["Algorithms"], "Undo brings it back at once")
        XCTAssertEqual(lens.last, ["Algorithms"])
        XCTAssertEqual(tool(), ["Algorithms"])
        XCTAssertTrue(line().contains("Algorithms"))
    }
}

/// A memory key store for these tests (the key stays: nothing here is wiped).
private final class WindowKeys: MemoryKeyStore, @unchecked Sendable {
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
private final class WindowStore: MemoryBlobStore {
    private var rows: [UUID: MemoryBlobRow] = [:]
    func allRows() throws -> [MemoryBlobRow] { Array(rows.values) }
    func upsert(_ row: MemoryBlobRow) throws { rows[row.id] = row }
    func delete(id: UUID) throws { rows[id] = nil }
    func destroy() throws { rows = [:] }
}
