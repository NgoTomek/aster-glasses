// Wipe fixes (26 Oct), the skeptic's should-fix: a card still on the lens when Forget everything's wipe lands. The audit had
// it as "stays until its timer" (founder question 1), but more happened meanwhile: the wipe's own context resend
// (AppModel+M5's onWipe hook) sent its words straight back to the model in "Lens shows", every repaint wrote them into the
// NEW lens text log under the new key (readable and exportable after the wipe), and "save that" could save them again for
// 30 s. Reproduced with the memory engine's timetable answer. Through the REAL ConversationController, ToolRouter (its memory
// engine and onWipe hook), LensController and MemoryVault (R2BHarness), with AppModel+M5's two hooks (pinned in
// ForgetEverythingWiringTests). Synthetic words only. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class LensCardWipeHostTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() async throws {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    }

    // MARK: Helpers

    /// A real vault on `keys` (the key store the lens text log's key comes from), unlocked.
    private func makeVault(keys: CardWipeKeys) async throws -> MemoryVault {
        let suite = "lens-card-wipe-\(UUID().uuidString)"
        suites.append(suite)
        let vault = MemoryVault()
        vault.configure(MemoryVault.Dependencies(keys: keys, store: CardWipeStore(), backup: nil, workspaceBinding: "ws",
                                                 defaults: try XCTUnwrap(UserDefaults(suiteName: suite))))
        await vault.unlock()
        XCTAssertEqual(vault.state, .ready)
        return vault
    }

    /// The harness's lens and conversation, with the lens text log in its folder keyed from `keys`, the vault wired as the
    /// app wires it (`conversation.vault`: the ToolRouter's memory engine and its onWipe hook) plus AppModel+M5's two hooks.
    private func wire(_ h: R2BHarness, keys: CardWipeKeys, vault: MemoryVault) -> URL {
        let logDir = h.dir.appendingPathComponent("lens-text", isDirectory: true)
        h.lens.textLogDirectory = logDir
        h.lens.textLogMasterKey = { try keys.loadOrCreateMasterKey() }
        h.lens.textLogExportDirectory = h.dir
        h.conversation.vault = vault
        vault.onWipe.append { [weak c = h.conversation] in c?.scheduleContextUpdate() }   // AppModel+M5
        vault.onWipe.append { [weak lens = h.lens] in lens?.forgetEverything() }          // AppModel+M5
        return logDir
    }

    /// A frame reached the SDK, as LensDisplay reports it to the controller (the stand-in display never calls it).
    private func transmit(_ display: LensDisplay, _ frame: LensFrame) {
        display.onTransmit?(LensTransmitRecord(frame: frame, meta: LensSendMeta(why: "content"),
                                               completedAt: Double(ProbeClock.monoNs()) / 1e9, replacedOnScreenMs: nil))
    }

    private func logged(_ dir: URL, master: Data) -> [String] {
        LensTextLog(directory: dir, key: LensTextLog.deriveKey(masterKey: master)).entries().map { $0.strings.joined(separator: " ") }
    }

    private func text(_ event: RealtimeClientEvent) -> String { String(decoding: event.encoded(), as: UTF8.self) }

    private func waitFor(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    // MARK: Tests

    /// The memory engine's timetable answer is on the lens, acknowledged, when the wipe lands. It leaves the lens at once:
    /// the model's next context names no card, nothing of it reaches the new lens text log (neither a repaint that was
    /// still on its way at the wipe nor a repaint after it), and "save that" has nothing to save.
    func testACardOnTheLensAtTheWipeLeavesAtOnceWithItsWords() async throws {
        let h = R2BHarness()
        defer { h.cleanUp() }
        await h.start()
        h.pumpLensEvents()
        let keys = CardWipeKeys()
        let vault = try await makeVault(keys: keys)
        let logDir = wire(h, keys: keys, vault: vault)
        let oldKey = try keys.loadOrCreateMasterKey()
        func onLens() -> [String] { h.lens.mirror.map { LensTextLog.visibleStrings($0.frame) } ?? [] }

        // The memory engine's timetable answer, as its schedule tool puts it up (ToolRouter.memoryPresentCard).
        let answer = LensContent.fact(value: "10:00", label: "Next · Algorithms · Bush House (S) 2.01", provenance: nil, image: nil)
        let shown = await h.tools.memoryPresentCard(answer, primary: .done, secondary: nil)
        XCTAssertTrue(shown.sent)
        let card = try XCTUnwrap(h.lens.mirror?.frame)
        transmit(h.display, card)
        XCTAssertTrue(h.lens.lensShowsSummary?.contains("Algorithms") == true, "precondition: the model is told it is up")
        XCTAssertNotNil(h.conversation.lastShownCard, "precondition: save that would ground on it")
        XCTAssertTrue(logged(logDir, master: oldKey).contains { $0.contains("Algorithms") }, "precondition: in the log")

        // A repaint (Aster starts to speak: Stop) whose send is still on its way when the wipe lands.
        var v = VoiceLensSnapshot()
        v.voice = .speaking
        h.lens.voiceChanged(v)
        await waitFor { onLens() != LensTextLog.visibleStrings(card) }
        let onItsWay = try XCTUnwrap(h.lens.mirror?.frame)
        XCTAssertNotEqual(LensTextLog.visibleStrings(onItsWay), LensTextLog.visibleStrings(card), "precondition: a new send")
        XCTAssertTrue(LensTextLog.visibleStrings(onItsWay).contains { $0.contains("Algorithms") }, "precondition: the card")
        let sentBefore = h.sent.count

        XCTAssertTrue(vault.beginForgetEverything())
        try await vault.forgetEverything()
        XCTAssertFalse(h.lens.hasCardUp, "the card leaves the lens at once")
        XCTAssertNil(h.lens.lensShowsSummary, "the model is told no card is up")
        XCTAssertNil(h.conversation.buildContext().lensShows)
        XCTAssertNil(h.conversation.lastShownCard, "save that has nothing of it to save")
        XCTAssertFalse(h.lens.lastCardAvailable, "and show that again has nothing to bring back")

        // The send that was on its way lands after the wipe; then Aster stops speaking and the lens repaints.
        transmit(h.display, onItsWay)
        let beforeListening = onLens()
        v.voice = .listening
        h.lens.voiceChanged(v)
        await waitFor { onLens() != beforeListening }
        let now = try XCTUnwrap(h.lens.mirror?.frame)
        XCTAssertFalse(LensTextLog.visibleStrings(now).contains { $0.contains("Algorithms") }, "the lens no longer shows it")
        transmit(h.display, now)
        let newKey = try keys.loadOrCreateMasterKey()
        XCTAssertNotEqual(newKey, oldKey)
        let fresh = logged(logDir, master: newKey)
        XCTAssertFalse(fresh.isEmpty, "precondition: the new log is written")
        XCTAssertFalse(fresh.contains { $0.contains("Algorithms") }, "no word of the card in the new log: \(fresh)")

        // The wipe's own context resend (AppModel+M5), within its 1 s debounce.
        let deadline = Date().addingTimeInterval(4)
        while h.sent.count == sentBefore, Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
        let after = h.sent.dropFirst(sentBefore).map(text)
        XCTAssertFalse(after.isEmpty, "the model is told the card left, within the debounce")
        XCTAssertFalse(after.contains { $0.contains("Algorithms") }, "nothing of the card reaches the model: \(after)")
    }

    /// Wipe fixes (fix-up, the skeptic's nit): a card whose send is still on its way when the wipe lands (the glasses answer
    /// after it). The wipe takes it off the lens and drops the card "save that" grounds on, but the send's return set that
    /// card again, so "save that" could save the forgotten words into the new memory for 30 s (the skeptic's probe:
    /// lastShownCard "10:00 Next · Zorblax · Bush House (S) 2.01"). Through the router's card path (the memory engine's
    /// answers) and show_card (the model's cards); a card sent with no wipe on its way is kept as before.
    func testACardStillOnItsWayAtTheWipeIsNotKeptForSaveThat() async throws {
        let h = R2BHarness()
        defer { h.cleanUp() }
        await h.start()
        h.pumpLensEvents()
        let keys = CardWipeKeys()
        let vault = try await makeVault(keys: keys)
        _ = wire(h, keys: keys, vault: vault)

        // The router's card path: the memory engine's timetable answer, its send held on its way.
        h.display.debugHoldCardSendsForTests = true
        let answer = LensContent.fact(value: "10:00", label: "Next · Zorblax · Bush House (S) 2.01", provenance: nil, image: nil)
        let presenting = Task { @MainActor in await h.tools.memoryPresentCard(answer, primary: .done, secondary: nil) }
        await waitFor { h.display.debugHeldSendCountForTests == 1 }
        XCTAssertEqual(h.display.debugHeldSendCountForTests, 1, "precondition: the card's send is on its way")
        XCTAssertTrue(vault.beginForgetEverything())
        try await vault.forgetEverything()
        XCTAssertFalse(h.lens.hasCardUp, "the card leaves at the wipe")
        XCTAssertNil(h.conversation.lastShownCard, "precondition: the wipe dropped the card save that grounds on")
        h.display.debugAnswerHeldSendsForTests(ok: true)   // the glasses answer after the wipe
        let shown = await presenting.value
        XCTAssertTrue(shown.sent, "precondition: the send itself went through")
        XCTAssertNil(h.conversation.lastShownCard?.text, "save that has nothing of the forgotten card")
        XCTAssertFalse(h.lens.hasCardUp)
        XCTAssertNil(h.lens.lensShowsSummary)

        // show_card: the model's own card, its send held on its way across a second wipe.
        let args = try XCTUnwrap(ToolRouter.decodeCard(#"{"kind":"answer","title":"Zorblax parks","lines":["Blue level, by the lifts"]}"#))
        let carding = Task { @MainActor in await h.conversation.toolRouterPresentCard(args, callId: "call_wipe") }
        await waitFor { h.display.debugHeldSendCountForTests == 1 }
        XCTAssertEqual(h.display.debugHeldSendCountForTests, 1, "precondition: the model's card is on its way")
        XCTAssertTrue(vault.beginForgetEverything())
        try await vault.forgetEverything()
        h.display.debugAnswerHeldSendsForTests(ok: true)
        let carded = await carding.value
        XCTAssertTrue(carded.sent, "precondition: the send itself went through")
        XCTAssertNil(h.conversation.lastShownCard?.text, "nor of the model's card")

        // With no wipe on its way, a card is kept for save that as before.
        h.display.debugHoldCardSendsForTests = false
        let next = LensContent.fact(value: "18:30", label: "Zorblax · gym class", provenance: nil, image: nil)
        let up = await h.tools.memoryPresentCard(next, primary: .done, secondary: nil)
        XCTAssertTrue(up.sent, "precondition")
        XCTAssertEqual(h.conversation.lastShownCard?.text, "18:30 Zorblax · gym class")
    }

    /// The one card that stays: the machine's decision card holds its own words (never memory's) and waits for his pinch,
    /// with its own expiry.
    func testTheMachinesDecisionCardStaysAtTheWipe() async throws {
        let h = R2BHarness()
        defer { h.cleanUp() }
        await h.start()
        let keys = CardWipeKeys()
        let vault = try await makeVault(keys: keys)
        _ = wire(h, keys: keys, vault: vault)
        let question = LensContent.answer(hero: "Send the draft?", lines: ["Task 3 · Reply to the agent"], provenance: nil)
        let shown = await h.lens.presentDecisionCard(question, rail: LensRail(.listening, primary: .decline, secondary: .approve),
                                                     until: nil, task: 3)
        XCTAssertTrue(shown.sent)
        XCTAssertTrue(h.lens.decisionCardUp)
        XCTAssertTrue(vault.beginForgetEverything())
        try await vault.forgetEverything()
        XCTAssertTrue(h.lens.decisionCardUp, "the machine's question stays for his pinch")
    }
}

/// A memory key store for these tests: `destroy` drops the key and the next load makes a new one, as the Keychain does.
private final class CardWipeKeys: MemoryKeyStore, @unchecked Sendable {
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
private final class CardWipeStore: MemoryBlobStore {
    private var rows: [UUID: MemoryBlobRow] = [:]
    func allRows() throws -> [MemoryBlobRow] { Array(rows.values) }
    func upsert(_ row: MemoryBlobRow) throws { rows[row.id] = row }
    func delete(id: UUID) throws { rows[id] = nil }
    func destroy() throws { rows = [:] }
}
