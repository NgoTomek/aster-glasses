// Wipe fixes (26 Oct), audit: Forget everything empties the lens's own lists. The memory engine's cards come in as tool
// results (ToolRouter.memoryPresentCard: no origin, so LensMemoryGate's default `.tool`), so a timetable answer, a memo or
// a recalled line enters Recent (the resting screen's "Recent" rows and its Last answer), Last card ("show that again")
// and the Kept row, and Recent lives for the whole run. Through the REAL LensController and a real MemoryVault, with the
// hook AppModel+M5 registers (pinned in ForgetEverythingWiringTests). Synthetic words only. Nothing here is
// hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class LensListsWipeHostTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() async throws {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    }

    /// A LensController whose stand-in display accepts every send, in a live conversation (Listening), with no text log.
    private func makeLens() async -> LensController {
        let display = LensDisplay()
        display.debugAcceptSendsForTests = true
        let lens = LensController(display: display)
        lens.textLogDirectory = nil
        var v = VoiceLensSnapshot()
        v.voice = .listening
        lens.voiceChanged(v)
        // The defensive display bring-up for a voice session runs on the lifecycle queue; let it settle first.
        try? await Task.sleep(nanoseconds: 150_000_000)
        lens.debugForceAvailableForTests()
        return lens
    }

    private func makeVault() async throws -> MemoryVault {
        let suite = "lens-lists-wipe-\(UUID().uuidString)"
        suites.append(suite)
        let vault = MemoryVault()
        vault.configure(MemoryVault.Dependencies(keys: ListsWipeKeys(), store: ListsWipeStore(), backup: nil, workspaceBinding: "ws",
                                                 defaults: try XCTUnwrap(UserDefaults(suiteName: suite))))
        await vault.unlock()
        XCTAssertEqual(vault.state, .ready)
        return vault
    }

    /// Every string the frame last sent to the lens draws.
    private func onLens(_ lens: LensController) -> [String] {
        lens.mirror.map { LensTextLog.visibleStrings($0.frame) } ?? []
    }

    private func waitFor(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    /// A timetable answer and a memo's card, as the memory engine puts them up, then a new task: the memo's card becomes the
    /// Kept row and Last card. Forget everything, run as Settings › Memory runs it, takes all of it off the lens's lists at
    /// once, and the resting frame comes back without the class.
    func testForgetEverythingEmptiesRecentLastCardAndKept() async throws {
        let lens = await makeLens()
        let vault = try await makeVault()
        vault.onWipe.append { [weak lens] in lens?.forgetEverything() }   // AppModel+M5's hook
        let rail = LensRail(.listening, primary: .done)
        let schedule = LensContent.fact(value: "10:00", label: "Next · Algorithms · Bush House (S) 2.01", provenance: nil, image: nil)
        let sentSchedule = await lens.presentAppCard(schedule, rail: rail)
        XCTAssertTrue(sentSchedule.sent)
        let memo = LensContent.answer(hero: "Physio exercises", lines: ["Heel raises, 3 sets"], provenance: nil)
        let sentMemo = await lens.presentAppCard(memo, rail: rail)
        XCTAssertTrue(sentMemo.sent)
        lens.setWork(LensWorkSlot(taskId: "q_2", lane: .search, topic: "Opening times", since: lens.debugNowForTests - 1))
        lens.endWork("q_2", reason: "no_card")
        XCTAssertEqual(lens.debugRecentTextsForTests, ["Next · Algorithms · Bush House (S) 2.01 10:00", "Physio exercises"])
        XCTAssertTrue(lens.lastCardAvailable, "show that again would bring the memo back")
        XCTAssertNotNil(lens.debugKeptCardIdForTests, "the memo's card is the Kept row")
        await waitFor { onLens(lens).contains { $0.contains("Algorithms") } }
        XCTAssertTrue(onLens(lens).contains { $0.contains("Algorithms") }, "the resting frame lists the class: \(onLens(lens))")

        XCTAssertTrue(vault.beginForgetEverything())
        try await vault.forgetEverything()
        XCTAssertEqual(lens.debugRecentTextsForTests, [], "Recent and the resting Last answer")
        XCTAssertFalse(lens.lastCardAvailable, "nothing for show that again")
        XCTAssertNil(lens.debugKeptCardIdForTests, "no Kept row")
        XCTAssertFalse(lens.reshowLastKept())
        let shownAgain = await lens.showAgain()
        XCTAssertFalse(shownAgain)
        await waitFor { !onLens(lens).contains { $0.contains("Algorithms") || $0.contains("Physio") } }
        XCTAssertFalse(onLens(lens).contains { $0.contains("Algorithms") || $0.contains("Physio") },
                       "the lens is sent the resting frame without them: \(onLens(lens))")
    }

    /// The skeptic's should-fix: the lens keeps its own projection of the notes in use (the validator's `context.memory`,
    /// which the conversation's refreshLensMemory sets: each note's exact text, sealed values included). Forget everything
    /// empties it at once, through the same hook. Before, it stayed in RAM until the next call connected or a note changed.
    /// Memory off empties it too (AppModel.memorySettingsChanged, pinned in ForgetEverythingWiringTests).
    func testForgetEverythingEmptiesTheLensMemoryList() async throws {
        let lens = await makeLens()
        let vault = try await makeVault()
        vault.onWipe.append { [weak lens] in lens?.forgetEverything() }   // AppModel+M5's hook
        guard case .saved = await vault.save(MemorySaveRequest(text: "My gym locker is 214", kindHint: .fact,
                                                               source: .phoneTyped, surface: .phone)) else { return XCTFail("note") }
        lens.updateMemory(vault.records.map { vault.lensItem($0) })   // ConversationController.refreshLensMemory's projection
        XCTAssertEqual(lens.validationContext(now: 0).memory.map(\.fact), ["My gym locker is 214"], "precondition")

        XCTAssertTrue(vault.beginForgetEverything())
        try await vault.forgetEverything()
        XCTAssertEqual(lens.validationContext(now: 0).memory.map(\.fact), [], "no note's text left in the lens's RAM")
    }
}

/// A memory key store for these tests: `destroy` drops the key and the next load makes a new one, as the Keychain does.
private final class ListsWipeKeys: MemoryKeyStore, @unchecked Sendable {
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
private final class ListsWipeStore: MemoryBlobStore {
    private var rows: [UUID: MemoryBlobRow] = [:]
    func allRows() throws -> [MemoryBlobRow] { Array(rows.values) }
    func upsert(_ row: MemoryBlobRow) throws { rows[row.id] = row }
    func delete(id: UUID) throws { rows[id] = nil }
    func destroy() throws { rows = [:] }
}
