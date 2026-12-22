// Wipe fixes (26 Oct), audit: Forget everything clears what the phone's Now screen shows of memory. A Save the lens could
// not show waits on the phone with its exact text, and an "Update this?" with the OLD note's text too; a forget that
// matched several notes asks "Which note should Aster forget?" and quotes them. Through the REAL ToolRouter and
// ConversationController and a real MemoryVault: the vault's wipe runs the ToolRouter's own onWipe hook (the memory
// engine's wipe), which tells the phone. Synthetic notes only. Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class PhoneOfferWipeHostTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() async throws {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    }

    private func makeConversation() -> ConversationController {
        let api = AsterAPI(tokenStore: DeviceTokenStore(service: "app.aster.pocket.hosttests", account: "wipe-fixes"))
        return ConversationController(realtime: RealtimeClient(), audio: AudioRoute(), lens: LensDisplay(),
                                      tools: ToolRouter(api: api), speech: SpeechSource(), api: api)
    }

    private func makeVault() async throws -> MemoryVault {
        let suite = "phone-offer-wipe-\(UUID().uuidString)"
        suites.append(suite)
        let vault = MemoryVault()
        vault.configure(MemoryVault.Dependencies(keys: OfferWipeKeys(), store: OfferWipeStore(), backup: nil, workspaceBinding: "ws",
                                                 defaults: try XCTUnwrap(UserDefaults(suiteName: suite))))
        await vault.unlock()
        XCTAssertEqual(vault.state, .ready)
        return vault
    }

    private func forgetEverything(_ vault: MemoryVault) async throws {
        XCTAssertTrue(vault.beginForgetEverything())
        try await vault.forgetEverything()
    }

    /// The pending "Update this?" (the new text and the old note's) and the notice that quotes notes leave the phone at
    /// Forget everything; a notice that quotes nothing stays.
    func testForgetEverythingClearsThePhonesPendingOfferAndTheNoticeThatQuotesNotes() async throws {
        let c = makeConversation()
        let vault = try await makeVault()
        c.vault = vault   // the ToolRouter makes its memory engine and registers its onWipe hook
        // The memory engine's own calls to the phone (MemoryConversation.setPhonePendingUpdate, forget's ambiguous case).
        c.tools.memoryPendingUpdateOnPhone(text: "My gym locker is 108", oldText: "My gym locker is 214")
        c.tools.memoryPhoneNotice(id: "forget_ambiguous",
                                  text: "Which note should Aster forget? \"My gym locker is 214\" or \"My bike lock is 3321\"")
        XCTAssertEqual(c.phoneOfferFact, "My gym locker is 108")
        XCTAssertEqual(c.phoneOfferOldText, "My gym locker is 214")
        XCTAssertEqual(c.notice?.id, "forget_ambiguous")

        try await forgetEverything(vault)
        XCTAssertNil(c.phoneOfferFact, "the pending Update leaves the Now screen")
        XCTAssertNil(c.phoneOfferOldText, "with the forgotten note's text")
        XCTAssertNil(c.notice, "the notice that quoted the notes goes")

        // A pending Save, and a notice that quotes nothing.
        c.tools.memoryPendingOnPhone(text: "I'm vegetarian")
        c.tools.memoryPhoneNotice(id: "memory_already_saved", text: "Already saved.")
        XCTAssertEqual(c.phoneOfferFact, "I'm vegetarian")
        try await forgetEverything(vault)
        XCTAssertNil(c.phoneOfferFact, "the pending Save leaves too")
        XCTAssertEqual(c.notice?.id, "memory_already_saved", "a notice that quotes no note stays")
    }
}

/// A memory key store for these tests: `destroy` drops the key and the next load makes a new one, as the Keychain does.
private final class OfferWipeKeys: MemoryKeyStore, @unchecked Sendable {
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
private final class OfferWipeStore: MemoryBlobStore {
    private var rows: [UUID: MemoryBlobRow] = [:]
    func allRows() throws -> [MemoryBlobRow] { Array(rows.values) }
    func upsert(_ row: MemoryBlobRow) throws { rows[row.id] = row }
    func delete(id: UUID) throws { rows[id] = nil }
    func destroy() throws { rows = [:] }
}
