// Memory v2, package M2: the vault path of the memory tools through fakes (docs/memory/
// MEMORY_SPEC.md §4.4, §5.2-§5.5, §6.4-§6.6, §10.1; MG2, MG3, MG7; BUILD_PLAN §6-§7 "a test run of
// the vault path through fakes"). The fake vault stands in for M1's MemoryVault; the fake host
// stands in for the lens and the model. Synthetic text only. Nothing here is hardware-verified.

import XCTest

@MainActor
final class FakeMemoryVault: MemoryVaultAccess {
    var state: MemoryVaultState = .ready
    var records: [MemoryRecord] = []
    var persons: [MemoryPerson] = []
    var ids = MemoryShortIds()
    var saved: [MemorySaveRequest] = []
    /// Scripted outcome for the next save; nil = commit a plain fact.
    var nextOutcome: MemorySaveOutcome?
    var recallResult = MemoryRecallResult()
    var lastQuery: MemoryRecallQuery?
    var confirmed: [(UUID, UUID)] = []
    var undone: [UUID] = []
    var forgotten: [UUID] = []
    var uses: [[UUID]] = []
    var pending: [UUID: MemoryRecord] = [:]

    func record(id: UUID) -> MemoryRecord? { records.first { $0.id == id } }
    func record(alias: String) -> MemoryRecord? { ids.id(for: alias).flatMap(record(id:)) }
    func alias(for id: UUID) -> String { ids.alias(for: id) }
    func recall(_ query: MemoryRecallQuery) -> MemoryRecallResult { lastQuery = query; return recallResult }
    func pinned() -> [MemoryRecord] { records.filter(\.pinned) }
    func lensItem(_ record: MemoryRecord) -> MemoryItem {
        MemoryItem(id: alias(for: record.id), fact: record.text, savedAt: record.dateUnknown ? nil : record.createdAt)
    }

    func save(_ request: MemorySaveRequest) async -> MemorySaveOutcome {
        saved.append(request)
        if let next = nextOutcome {
            nextOutcome = nil
            if case .saved(let r, let replaced) = next {
                records.removeAll { $0.id == replaced?.id }
                records.append(r)
            }
            return next
        }
        let r = Self.make(request.text, kind: request.kindHint ?? .fact)
        records.append(r)
        return .saved(r, replaced: nil)
    }

    func confirmUpdate(proposed: MemoryRecord, replacing existingId: UUID) async -> MemorySaveOutcome {
        confirmed.append((proposed.id, existingId))
        let old = record(id: existingId)
        records.removeAll { $0.id == existingId }
        records.append(proposed)
        return .saved(proposed, replaced: old)
    }

    var keptBoth: [UUID] = []
    func commitAsNew(_ proposed: MemoryRecord) async -> MemorySaveOutcome {
        keptBoth.append(proposed.id)
        records.append(proposed)
        return .saved(proposed, replaced: nil)
    }

    func undoSave(id: UUID) async -> Bool {
        undone.append(id)
        records.removeAll { $0.id == id }
        return true
    }

    func forget(id: UUID) -> MemoryPendingForget? {
        guard let r = record(id: id) else { return nil }
        forgotten.append(id)
        records.removeAll { $0.id == id }
        let token = UUID()
        pending[token] = r
        return MemoryPendingForget(token: token, record: r, at: Date())
    }

    func undoForget(_ token: UUID) -> Bool {
        guard let r = pending.removeValue(forKey: token) else { return false }
        records.append(r)
        return true
    }

    func commitPendingForgets(undoWindow: Double) async {}
    func noteUse(ids: [UUID], conversationId: UUID?) { uses.append(ids) }

    static func make(_ text: String, kind: MemoryKind = .fact, sealed: [SealedSpan] = [], isPrivate: Bool = false,
                     pinned: Bool = false, created: Date = Date(timeIntervalSince1970: 1_790_000_000)) -> MemoryRecord {
        MemoryRecord(id: UUID(), kind: kind, text: text, subject: nil, sealedSpans: sealed, isPrivate: isPrivate || !sealed.isEmpty,
                     pinned: pinned, personId: nil, place: nil, createdAt: created, updatedAt: created, dateUnknown: false,
                     timeZone: "UTC", expiresAt: nil, source: .voiceAsked, consentSurface: .lens, version: 1)
    }
}

@MainActor
final class FakeMemoryHost: MemoryConversationHost {
    var t: Double = 1000
    var memoryNow: Double { t }
    var memoryDate = Date(timeIntervalSince1970: 1_790_000_000)
    var memoryCalendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    var memoryGeneration = 0
    var ctx = MemoryTurnContext()
    var lensSends = true
    var cards: [(content: LensContent, primary: LensAction, secondary: LensAction?)] = []
    var cleared: [String] = []
    var injected: [String] = []
    var phonePending: [String] = []
    var notices: [String] = []
    var changes: [(String?, String?)] = []
    var logs: [String] = []
    var limits: MemoryOfferLimits?
    private var cardCount = 0

    func memoryTurnContext() -> MemoryTurnContext { ctx }
    func memoryPresentCard(_ content: LensContent, primary: LensAction, secondary: LensAction?) async -> LensToolResult {
        cards.append((content, primary, secondary))
        guard lensSends else { return .notSent(.lensOff) }
        cardCount += 1
        return LensToolResult(sent: true, cardId: "card\(cardCount)")
    }
    func memoryClearCard(_ cardId: String) { cleared.append(cardId) }
    func memoryPlay(_ earcon: Earcon) {}
    func memoryInject(_ text: String) { injected.append(text) }
    func memoryPendingOnPhone(text: String) { phonePending.append(text) }
    var phoneUpdates: [(text: String, old: String)] = []
    func memoryPendingUpdateOnPhone(text: String, oldText: String) { phoneUpdates.append((text, oldText)) }
    func memoryPhoneNotice(id: String, text: String) { notices.append(id) }
    var wiped = 0
    func memoryWiped() { wiped += 1 }
    func memoryChanged(saved: String?, removed: String?) { changes.append((saved, removed)) }
    func memoryLog(_ event: String, _ data: [String: JSONValue]) { logs.append(event) }
    func memorySubjectHash(_ subject: String) -> String { "h:" + subject }
    func memoryOfferLimitsChanged(_ limits: MemoryOfferLimits) { self.limits = limits }
    /// Real time: the 8-10 s card timers never fire inside a test.
    func memorySleep(seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    func say(_ text: String) {
        t += 1
        ctx.addressedUtterances.append(MemoryUtterance(text: text, at: t))
    }
}

@MainActor
final class MemoryConversationEngineTests: XCTestCase {
    var vault: FakeMemoryVault!
    var host: FakeMemoryHost!
    var engine: MemoryConversation!

    override func setUp() async throws {
        vault = FakeMemoryVault()
        host = FakeMemoryHost()
        engine = MemoryConversation(vault: vault)
        engine.host = host
        engine.intentWaitSeconds = 0
        // M1's rules are injected so these tests pin M2's behaviour, not the sealer's.
        engine.classifier = MemoryClassifier(
            seal: { text, asked in
                if asked { return [SealedSpan(start: 0, end: text.count, rule: "S-asked")] }
                guard let r = text.range(of: "code ") else { return [] }
                let start = text.distance(from: text.startIndex, to: r.upperBound)
                return [SealedSpan(start: start, end: min(text.count, start + 4), rule: "S-code")]
            },
            isPrivate: { _, spans, hint, _ in !spans.isEmpty || hint },
            isNeverOffered: { text, spans, person in !spans.isEmpty || person || text.lowercased().contains("allergic") },
            subject: { text, _ in text.lowercased().split(separator: " ").first.map(String.init) ?? "" })
    }

    private func args(_ object: [String: JSONValue]) -> String { JSONValue.object(object).encodedString() }

    // MARK: remember: path A (§5.2)

    func testAskedAndGroundedSavesAfterTheLocalCommit() async {
        host.say("remember my gym locker is one hundred and eight")
        let out = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        XCTAssertEqual(out["saved"]?.boolValue, true)
        XCTAssertEqual(out["updated"]?.boolValue, false)
        XCTAssertTrue(out["memory_id"]?.stringValue?.hasPrefix("m_") == true)
        XCTAssertEqual(vault.saved.first?.text, "Gym locker 108")
        XCTAssertEqual(vault.saved.first?.source, .voiceAsked)
        guard case .memory(.saved, let fact, let meta)? = host.cards.last?.content else { return XCTFail("no Saved card") }
        XCTAssertEqual(fact, "Gym locker 108")
        XCTAssertEqual(meta, "Undo for 8 s")
        XCTAssertEqual(host.cards.last?.secondary, .undo)
        XCTAssertEqual(engine.drainResponseAliases(), [out["memory_id"]!.stringValue!])
    }

    func testUngroundedNumberBecomesAnOfferNeverASave() async {
        host.say("remember my gym locker")
        let out = await engine.remember(arguments: args(["fact": "Gym locker 214", "basis": "user_asked"]))
        XCTAssertEqual(out["pending_confirmation"]?.boolValue, true)
        XCTAssertNotNil(out["offer_id"]?.stringValue)
        XCTAssertTrue(vault.saved.isEmpty)
        guard case .memory(.offer, let fact, _)? = host.cards.last?.content else { return XCTFail("no offer card") }
        XCTAssertEqual(fact, "Gym locker 214")
        XCTAssertEqual(host.cards.last?.primary, .notNow)   // focus on the safe choice
        XCTAssertTrue(host.logs.contains("memory_grounding"))
    }

    func testRecallQuestionIsNotSaveIntent() async {
        host.say("do you remember my gym locker 108")
        let out = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        XCTAssertEqual(out["pending_confirmation"]?.boolValue, true)
        XCTAssertTrue(vault.saved.isEmpty)
    }

    func testStaleUtteranceBeforeAnInjectionIsNotFresh() async {
        host.say("remember my gym locker is 108")
        host.ctx.lastInjectionAt = host.t + 0.5
        let out = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        XCTAssertEqual(out["pending_confirmation"]?.boolValue, true)
        XCTAssertTrue(vault.saved.isEmpty)
    }

    func testConfirmEverySaveTurnsPathAIntoAnOffer() async {
        engine.settings.confirmEverySave = true
        host.say("remember my gym locker is 108")
        let out = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        XCTAssertEqual(out["pending_confirmation"]?.boolValue, true)
        XCTAssertTrue(vault.saved.isEmpty)
    }

    func testLensOffGoesToThePhoneAndSavesNothing() async {
        host.ctx.lensAvailable = false
        host.say("remember my gym locker is 108")
        let out = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        XCTAssertEqual(out["error"]?.stringValue, "lens_unavailable")
        XCTAssertEqual(host.phonePending, ["Gym locker 108"])
        XCTAssertTrue(vault.saved.isEmpty)
        // Phone Save commits the exact text.
        await engine.phoneSave()
        XCTAssertEqual(vault.saved.first?.text, "Gym locker 108")
        XCTAssertEqual(vault.saved.first?.surface, .phone)
    }

    func testReadBackOptInSavesNonPrivateOnly() async {
        engine.settings.readBackWhenLensOff = true
        host.ctx.lensAvailable = false
        host.say("remember the bins go out on Thursday")
        let out = await engine.remember(arguments: args(["fact": "Bins go out on Thursday", "basis": "user_asked"]))
        XCTAssertEqual(out["saved"]?.boolValue, true)
        XCTAssertEqual(out["read_back"]?.boolValue, true)
        XCTAssertEqual(vault.saved.last?.surface, .voiceReadback)
        // A private item (sealed code) is never read back: it waits on the phone.
        host.say("remember the door code 4471")
        let priv = await engine.remember(arguments: args(["fact": "Door code 4471", "basis": "user_asked"]))
        XCTAssertEqual(priv["error"]?.stringValue, "lens_unavailable")
        XCTAssertEqual(vault.saved.count, 1)
        // "undo that" works inside the window.
        let undone = await engine.undo()
        XCTAssertTrue(undone)
        XCTAssertEqual(vault.undone.count, 1)
    }

    // MARK: Modes (§5.2 step 1, §5.6, F2)

    func testOffRecordLockedAndOffRefuse() async {
        host.say("remember my gym locker is 108")
        engine.settings.offRecord = true
        var out = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        XCTAssertEqual(out["error"]?.stringValue, "off_record")
        engine.settings.offRecord = false
        vault.state = .locked
        out = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        XCTAssertEqual(out["error"]?.stringValue, "memory_locked")
        guard case .problem(_, let fact, _)? = host.cards.last?.content else { return XCTFail("no locked card") }
        XCTAssertEqual(fact, "Unlock your phone once to use memory")
        vault.state = .ready
        engine.settings.memoryEnabled = false
        out = await engine.recall(arguments: args(["query": "locker"]))
        XCTAssertEqual(out["error"]?.stringValue, "memory_off")
        XCTAssertTrue(vault.saved.isEmpty)
        XCTAssertNil(engine.preferencesItem())
    }

    // MARK: Path B: agreed offer (T6)

    func testAgreedSaveStoresTheOffersExactText() async {
        host.say("remember my gym locker")
        let offer = await engine.remember(arguments: args(["fact": "Gym locker 214", "basis": "user_asked"]))
        let offerId = offer["offer_id"]!.stringValue!
        host.say("yes")
        let out = await engine.remember(arguments: args(["fact": "Gym locker two-one-four on floor 2", "basis": "user_agreed",
                                                         "offer_id": .string(offerId)]))
        XCTAssertEqual(out["saved"]?.boolValue, true)
        XCTAssertEqual(vault.saved.first?.text, "Gym locker 214")
        XCTAssertEqual(vault.saved.first?.source, .voiceAgreed)
    }

    func testLensSaveOnAnOfferCard() async {
        host.say("remember my gym locker")
        _ = await engine.remember(arguments: args(["fact": "Gym locker 214", "basis": "user_asked"]))
        await engine.lensSave(cardId: "card1")
        XCTAssertEqual(vault.saved.first?.source, .lensSave)
        XCTAssertTrue(host.injected.last?.contains("pinched Save") == true)
    }

    // MARK: Path C: "save that"

    func testSaveThatGroundsOnTheShownCardOnly() async {
        host.ctx.lastShownCard = MemoryUtterance(text: "Museum opens 10:00 Sundays", at: host.t)
        host.say("save that")
        var out = await engine.remember(arguments: args(["fact": "Museum opens 10:00 Sundays", "basis": "user_asked"]))
        XCTAssertEqual(out["saved"]?.boolValue, true)
        XCTAssertEqual(vault.saved.last?.source, .saveThat)
        // A fact that is not on the card becomes an offer.
        host.say("save that")
        out = await engine.remember(arguments: args(["fact": "Museum opens 9:00 Mondays", "basis": "user_asked"]))
        XCTAssertEqual(out["pending_confirmation"]?.boolValue, true)
        XCTAssertEqual(vault.saved.count, 1)
    }

    // MARK: Conflicts (§5.4, D10)

    func testChangeSignalledUpdatesWithWasLine() async {
        let old = FakeMemoryVault.make("Gym locker 214")
        vault.records = [old]
        let new = FakeMemoryVault.make("Gym locker 108")
        vault.nextOutcome = .saved(new, replaced: old)
        host.say("remember my gym locker is 108 now")
        let out = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        XCTAssertEqual(out["updated"]?.boolValue, true)
        XCTAssertEqual(out["replaced"]?.stringValue, vault.alias(for: old.id))
        XCTAssertTrue(vault.saved.first?.signalsChange == true)
        guard case .memory(.updated, _, let meta)? = host.cards.last?.content else { return XCTFail("no Updated card") }
        XCTAssertEqual(meta, "Was: 214 · Undo 8 s")
        // Undo restores in one step (vault side).
        let ok = await engine.undo()
        XCTAssertTrue(ok)
        XCTAssertEqual(vault.undone, [new.id])
    }

    func testOldNoteHeldMoreShowsUpdateCardAndUpdateReplaces() async {
        let old = FakeMemoryVault.make("Gym locker 214, code 9911")
        vault.records = [old]
        let proposed = FakeMemoryVault.make("Gym locker 108")
        vault.nextOutcome = .needsUpdateConfirmation(proposed: proposed,
                                                     conflict: MemoryConflict(existingId: old.id, reason: .oldHeldMore(note: "Old note also had a code")))
        host.say("remember my gym locker is 108")
        let out = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        XCTAssertEqual(out["pending_confirmation"]?.boolValue, true)
        guard case .memory(.updateOffer, _, let meta)? = host.cards.last?.content else { return XCTFail("no Update? card") }
        XCTAssertEqual(meta, "Old note also had a code")
        XCTAssertEqual(host.cards.last?.primary, .notNow)
        XCTAssertEqual(host.cards.last?.secondary, .update)
        await engine.lensUpdate(cardId: "card1")
        XCTAssertEqual(vault.confirmed.first?.1, old.id)
        guard case .memory(.updated, _, _)? = host.cards.last?.content else { return XCTFail("no Updated card") }
    }

    func testNotNowOnUpdateKeepsBothNotes() async {
        let old = FakeMemoryVault.make("Gym locker 214")
        vault.records = [old]
        let proposed = FakeMemoryVault.make("Gym locker 108")
        vault.nextOutcome = .needsUpdateConfirmation(proposed: proposed, conflict: MemoryConflict(existingId: old.id, reason: .other))
        host.say("remember my gym locker is 108")
        _ = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        await engine.lensNotNow(cardId: "card1")
        XCTAssertEqual(vault.keptBoth, [proposed.id])
        XCTAssertTrue(vault.confirmed.isEmpty, "Not now never replaces the old note")
        XCTAssertEqual(Set(vault.records.map(\.id)), [old.id, proposed.id])
        guard case .memory(.saved, _, _)? = host.cards.last?.content else { return XCTFail("no Saved card") }
        XCTAssertTrue(host.injected.last?.contains("Both notes are kept") == true)
    }

    func testDuplicateShowsAlreadySaved() async {
        let existing = FakeMemoryVault.make("Gym locker 108")
        vault.records = [existing]
        vault.nextOutcome = .duplicate(existing)
        host.say("remember my gym locker is 108")
        let out = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        XCTAssertEqual(out["error"]?.stringValue, "duplicate")
        guard case .memory(.recalled, _, let meta)? = host.cards.last?.content else { return XCTFail("no card") }
        XCTAssertEqual(meta, "Already saved")
    }

    func testFullMemoryKeepsTheFactAsAPhoneOffer() async {
        vault.nextOutcome = .refused(.full)
        host.say("remember my gym locker is 108")
        let out = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        XCTAssertEqual(out["error"]?.stringValue, "full")
        XCTAssertEqual(host.phonePending, ["Gym locker 108"])
    }

    // MARK: propose_memory (§5.5)

    func testOneUnpromptedOfferPerConversation() async {
        host.say("I'm vegetarian these days")
        var out = await engine.proposeMemory(arguments: args(["fact": "I'm vegetarian"]))
        XCTAssertNotNil(out["offer_id"]?.stringValue)
        host.say("and I take the train to work")
        out = await engine.proposeMemory(arguments: args(["fact": "Takes the train to work"]))
        XCTAssertEqual(out["error"]?.stringValue, "offer_limit")
        XCTAssertEqual(host.cards.count, 1)   // nothing shown for a refused offer
    }

    func testOffersRespectSuggestionsGroundingAndNeverOfferedClasses() async {
        engine.settings.suggestions = false
        host.say("I'm vegetarian")
        var out = await engine.proposeMemory(arguments: args(["fact": "I'm vegetarian"]))
        XCTAssertEqual(out["error"]?.stringValue, "offer_limit")
        engine.settings.suggestions = true
        // Health is never offered.
        host.say("I'm allergic to penicillin")
        out = await engine.proposeMemory(arguments: args(["fact": "I'm allergic to penicillin"]))
        XCTAssertEqual(out["error"]?.stringValue, "offer_limit")
        // Another person's facts are never offered.
        host.say("Sam Patel's partner is Alex")
        out = await engine.proposeMemory(arguments: args(["fact": "Sam Patel's partner is Alex"]))
        XCTAssertEqual(out["error"]?.stringValue, "offer_limit")
        // Not from the wearer's own words (a search result).
        out = await engine.proposeMemory(arguments: args(["fact": "The museum opens at 10 on Sundays"]))
        XCTAssertEqual(out["error"]?.stringValue, "offer_limit")
        // Busy (a search running).
        host.ctx.busy = true
        host.say("I take the train to work")
        out = await engine.proposeMemory(arguments: args(["fact": "Takes the train to work"]))
        XCTAssertEqual(out["error"]?.stringValue, "offer_limit")
        XCTAssertTrue(host.cards.isEmpty)
    }

    func testDeclinedSubjectIsNotOfferedAgain() async {
        host.say("I'm vegetarian")
        _ = await engine.proposeMemory(arguments: args(["fact": "Vegetarian"]))
        await engine.lensNotNow(cardId: "card1")
        XCTAssertEqual(host.limits?.declines.keys.first, "h:vegetarian")
        engine.sessionRenewed(keepUsed: false)   // a new conversation
        host.say("I'm vegetarian")
        let out = await engine.proposeMemory(arguments: args(["fact": "Vegetarian"]))
        XCTAssertEqual(out["error"]?.stringValue, "offer_limit")
        // Forget everything wipes the book.
        engine.wipe()
        XCTAssertEqual(engine.offerLimits, MemoryOfferLimits())
    }

    /// Wipe fixes (audit): Forget everything (the vault's onWipe runs `wipe`) tells the phone that what it shows of memory
    /// is gone, so the Save the lens could not take (its exact text) leaves the phone's screen with the engine's own
    /// pending item. ToolRouter forwards it to ConversationController (PhoneOfferWipeHostTests).
    func testWipeTellsThePhoneToDropWhatItShowsOfMemory() async {
        host.lensSends = false
        host.say("I'm vegetarian these days")
        let out = await engine.proposeMemory(arguments: args(["fact": "I'm vegetarian"]))
        XCTAssertEqual(out["pending"]?.stringValue, "phone")
        XCTAssertEqual(host.phonePending, ["I'm vegetarian"])
        XCTAssertNotNil(engine.phonePending)
        engine.wipe()
        XCTAssertNil(engine.phonePending)
        XCTAssertEqual(host.wiped, 1, "the phone drops its pending Save and a notice that quotes notes")
    }

    // MARK: Review fixes (memory v2 review, 1 Oct)

    func testUnpromptedOffersOnThePhoneCountAgainstTheLimits() async {
        host.lensSends = false
        host.say("I'm vegetarian these days")
        var out = await engine.proposeMemory(arguments: args(["fact": "I'm vegetarian"]))
        XCTAssertEqual(out["pending"]?.stringValue, "phone")
        host.say("and I take the train to work")
        out = await engine.proposeMemory(arguments: args(["fact": "Takes the train to work"]))
        XCTAssertEqual(out["error"]?.stringValue, "offer_limit", "1 unprompted offer per conversation, lens or phone")
        XCTAssertEqual(host.phonePending, ["I'm vegetarian"])
    }

    func testPhoneNotNowOnAnUnpromptedOfferSilencesTheSubject() async {
        host.lensSends = false
        host.say("I'm vegetarian")
        _ = await engine.proposeMemory(arguments: args(["fact": "Vegetarian"]))
        engine.phoneDecline()
        XCTAssertEqual(host.limits?.declines.keys.first, "h:vegetarian")
        engine.sessionRenewed(keepUsed: false)
        host.lensSends = true
        host.say("I'm vegetarian")
        let out = await engine.proposeMemory(arguments: args(["fact": "Vegetarian"]))
        XCTAssertEqual(out["error"]?.stringValue, "offer_limit")
    }

    func testPhoneSaveOnAConflictAsksOnThePhoneAndKeepBothSavesBoth() async {
        let old = FakeMemoryVault.make("Gym locker 214")
        vault.records = [old]
        host.ctx.lensAvailable = false
        host.say("remember my gym locker is 108")
        _ = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        XCTAssertEqual(host.phonePending, ["Gym locker 108"])
        let proposed = FakeMemoryVault.make("Gym locker 108")
        vault.nextOutcome = .needsUpdateConfirmation(proposed: proposed, conflict: MemoryConflict(existingId: old.id, reason: .other))
        await engine.phoneSave()
        XCTAssertEqual(host.phoneUpdates.first?.text, "Gym locker 108")
        XCTAssertEqual(host.phoneUpdates.first?.old, "Gym locker 214")
        XCTAssertNotNil(engine.phonePendingUpdate, "the proposal is kept, not thrown away")
        XCTAssertFalse(host.notices.contains("memory_update_on_phone"))
        await engine.phoneKeepBoth()
        XCTAssertEqual(vault.keptBoth, [proposed.id])
        XCTAssertTrue(vault.confirmed.isEmpty)
        XCTAssertNil(engine.phonePendingUpdate)
    }

    func testPhoneUpdateReplacesTheOlderNote() async {
        let old = FakeMemoryVault.make("Gym locker 214")
        vault.records = [old]
        let proposed = FakeMemoryVault.make("Gym locker 108")
        vault.nextOutcome = .needsUpdateConfirmation(proposed: proposed, conflict: MemoryConflict(existingId: old.id, reason: .other))
        host.lensSends = false
        host.say("remember my gym locker is 108")
        let out = await engine.remember(arguments: args(["fact": "Gym locker 108", "basis": "user_asked"]))
        XCTAssertEqual(out["pending"]?.stringValue, "phone")
        XCTAssertEqual(host.phoneUpdates.count, 1, "an update card the lens could not show goes to the phone as an update")
        await engine.phoneUpdate()
        XCTAssertEqual(vault.confirmed.first?.1, old.id)
        XCTAssertTrue(host.injected.last?.contains("Update") == true)
    }

    func testNewPersonLineFitsTheLensMeta() {
        XCTAssertEqual(MemoryCopy.newPerson("Sam Patel", undoSeconds: 8), "New person: Sam Patel · Undo 8 s")
        let long = MemoryCopy.newPerson("Bartholomew Featherstonehaugh-Smythe", undoSeconds: 8)
        XCTAssertLessThanOrEqual(long.count, LensBudget.meta)
        XCTAssertTrue(long.hasPrefix("New person: Bartholomew"))
    }

    func testPrivateOfferShowsThePrivateChip() async {
        engine.classifier.isNeverOffered = { _, _, _ in false }
        engine.classifier.isPrivate = { _, _, _, _ in true }
        host.say("my address is 12 Elm Road")
        _ = await engine.proposeMemory(arguments: args(["fact": "Address is 12 Elm Road"]))
        guard case .memory(.offerPrivate, _, _)? = host.cards.last?.content else { return XCTFail("no private offer") }
    }

    // MARK: recall (§4.4, §6.5, §6.6) and MG2

    func testRecallSendsMaskedTextAndNoSealedValue() async {
        let r = FakeMemoryVault.make("Gym locker 108, code 4471", sealed: [SealedSpan(start: 21, end: 25, rule: "S-code")])
        vault.records = [r]
        vault.recallResult = MemoryRecallResult(hits: [MemoryRankedHit(recordId: r.id, score: 3)])
        host.say("what's my gym locker")
        let out = await engine.recall(arguments: args(["query": "gym locker"]))
        let encoded = out.encodedString()
        XCTAssertFalse(encoded.contains("4471"))
        XCTAssertTrue(encoded.contains("[sealed]"))
        XCTAssertEqual(out["count"]?.intValue, 1)
        XCTAssertEqual(out["delivery"]?.stringValue, "lens_first")
        XCTAssertEqual(out["items"]?.arrayValue?.first?["saved"]?.stringValue, "2026-09-21")
        XCTAssertEqual(MemorySendAudit.leaks(encoded, sealedValues: engine.sealedValues()), 0)
        XCTAssertEqual(vault.uses.count, 1)
        XCTAssertEqual(engine.usedAliases, [vault.alias(for: r.id)])
    }

    func testRevealNeedsAFreshReadAloudPhrase() async {
        let r = FakeMemoryVault.make("Door code 4471", sealed: [SealedSpan(start: 10, end: 14, rule: "S-code")])
        vault.records = [r]
        let alias = vault.alias(for: r.id)
        host.say("what's the door code")
        var out = await engine.recall(arguments: args(["memory_id": .string(alias), "reveal": true]))
        XCTAssertEqual(out["error"]?.stringValue, "ask_to_hear")
        XCTAssertFalse(out.encodedString().contains("4471"))
        host.say("read it out")
        out = await engine.recall(arguments: args(["memory_id": .string(alias), "reveal": true]))
        XCTAssertEqual(out["revealed"]?.boolValue, true)
        XCTAssertTrue(out.encodedString().contains("4471"))
        XCTAssertEqual(engine.revealedValues(), ["4471"])
        engine.clearReveal()
        XCTAssertEqual(engine.revealedValues(), [])
    }

    func testTimeListShowsPrivateItemsAsPointers() async {
        let a = FakeMemoryVault.make("Parked on level 3", kind: .place)
        let b = FakeMemoryVault.make("Dentist on Harley St", isPrivate: true)
        vault.records = [a, b]
        vault.recallResult = MemoryRecallResult(hits: [MemoryRankedHit(recordId: a.id, score: 1),
                                                       MemoryRankedHit(recordId: b.id, score: 1)], isTimeList: true)
        host.say("what did I save yesterday")
        let out = await engine.recall(arguments: args(["query": "what did I save yesterday", "since": "2026-09-30",
                                                       "until": "2026-09-30"]))
        XCTAssertEqual(out["list"]?.boolValue, true)
        let items = out["items"]?.arrayValue ?? []
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[1]["text"]?.stringValue, "private note")
        XCTAssertFalse(out.encodedString().contains("Harley"))
        XCTAssertNotNil(vault.lastQuery?.since)
        XCTAssertNotNil(vault.lastQuery?.until)
    }

    func testAmbiguousPersonAsksWhichOne() async {
        vault.recallResult = MemoryRecallResult(ambiguousPeople: ["Sam Patel", "Sam Okafor"])
        host.say("what do I know about Sam")
        let out = await engine.recall(arguments: args(["query": "Sam"]))
        XCTAssertEqual(out["people"]?.arrayValue?.count, 2)
        guard case .list(let topic, _, let items)? = host.cards.last?.content else { return XCTFail("no people card") }
        XCTAssertEqual(topic, "Which Sam?")
        XCTAssertEqual(items, ["Sam Patel", "Sam Okafor"])
    }

    func testNothingSavedAndLatestOutsideTheWindow() async {
        host.say("where did I park last weekend")
        var out = await engine.recall(arguments: args(["query": "where did I park"]))
        XCTAssertEqual(out["count"]?.intValue, 0)
        XCTAssertTrue(vault.lastQuery?.asksWhere == true)
        guard case .answer(let hero, _, _)? = host.cards.last?.content else { return XCTFail("no Nothing saved card") }
        XCTAssertEqual(hero, "Nothing saved about that")
        let today = FakeMemoryVault.make("Parked on level 3", kind: .place)
        vault.records = [today]
        vault.recallResult = MemoryRecallResult(latestOutsideWindow: today.id)
        out = await engine.recall(arguments: args(["query": "where did I park"]))
        XCTAssertNotNil(out["latest_outside_window"]?["memory_id"]?.stringValue)
    }

    func testCardAtToolCallIsBehindItsFlag() async {
        let r = FakeMemoryVault.make("Bins go out on Thursday")
        vault.records = [r]
        vault.recallResult = MemoryRecallResult(hits: [MemoryRankedHit(recordId: r.id, score: 3)], confident: true)
        host.say("when are the bins")
        var out = await engine.recall(arguments: args(["query": "bins"]))
        XCTAssertEqual(out["shown"]?.boolValue, false)
        XCTAssertTrue(host.cards.isEmpty)
        engine.settings.recallCardAtCall = true
        out = await engine.recall(arguments: args(["query": "bins"]))
        XCTAssertEqual(out["shown"]?.boolValue, true)
        guard case .memory(.recalled, let fact, _)? = host.cards.last?.content else { return XCTFail("no recalled card") }
        XCTAssertEqual(fact, "Bins go out on Thursday")
        XCTAssertEqual(out["delivery"]?.stringValue, "aloud_ok")
    }

    // MARK: forget (§10.1)

    func testForgetIsUndoableAndAmbiguityNeverGuesses() async {
        let a = FakeMemoryVault.make("Gym locker 108")
        let b = FakeMemoryVault.make("Office locker 12")
        vault.records = [a, b]
        var out = await engine.forget(arguments: args(["memory_id": .string(vault.alias(for: a.id))]))
        XCTAssertEqual(out["forgotten"]?.boolValue, true)
        XCTAssertEqual(out["undo_seconds"]?.intValue, 8)
        guard case .memory(.forgotten, _, _)? = host.cards.last?.content else { return XCTFail("no Forgotten card") }
        let ok = await engine.undo()
        XCTAssertTrue(ok)
        XCTAssertEqual(vault.records.count, 2)
        vault.recallResult = MemoryRecallResult(hits: [MemoryRankedHit(recordId: a.id, score: 2), MemoryRankedHit(recordId: b.id, score: 2)])
        out = await engine.forget(arguments: args(["memory_id": "locker"]))
        XCTAssertEqual(out["ambiguous"]?.arrayValue?.count, 2)
        XCTAssertEqual(vault.forgotten.count, 1)
    }

    func testVoiceForgetEverythingNeverWipes() async {
        vault.records = [FakeMemoryVault.make("Gym locker 108")]
        await engine.forgetEverythingByVoice()
        XCTAssertEqual(vault.records.count, 1)
        guard case .answer(let hero, _, _)? = host.cards.last?.content else { return XCTFail("no card") }
        XCTAssertEqual(hero, "Confirm on your phone")
        XCTAssertEqual(host.notices, ["memory_forget_everything"])
    }

    // MARK: MG7 and context items (§4.5)

    func testUsedNotesSurviveRotationAndAreResentOnce() async {
        let r = FakeMemoryVault.make("Bins go out on Thursday")
        vault.records = [r]
        vault.recallResult = MemoryRecallResult(hits: [MemoryRankedHit(recordId: r.id, score: 3)])
        host.say("when are the bins")
        _ = await engine.recall(arguments: args(["query": "bins"]))
        engine.sessionRenewed(keepUsed: true)          // rotation / reconnect
        XCTAssertEqual(engine.usedAliases.count, 1)
        let item = engine.resendItem()
        XCTAssertTrue(item?.hasPrefix(MemoryContextItems.memoryHeader) == true)
        XCTAssertTrue(item?.contains(vault.alias(for: r.id)) == true)
        XCTAssertEqual(engine.contextLines().count, 1)
        engine.sessionRenewed(keepUsed: false)         // a new conversation
        XCTAssertTrue(engine.usedAliases.isEmpty)
        XCTAssertNil(engine.resendItem())
    }

    func testPreferencesItemIsMaskedAndPinnedOnly() {
        vault.records = [FakeMemoryVault.make("Vegetarian", kind: .preference, pinned: true),
                         FakeMemoryVault.make("Call me Dan", kind: .preference, pinned: true),
                         FakeMemoryVault.make("Likes trains", kind: .preference)]
        let item = engine.preferencesItem()
        XCTAssertEqual(item, MemoryContextItems.preferencesHeader + "Vegetarian · Call me Dan")
        engine.settings.offRecord = true
        XCTAssertNil(engine.preferencesItem())
    }

    func testProactiveNeverFiresUntilTauIsMeasured() {
        let r = FakeMemoryVault.make("Vegetarian", kind: .preference)
        vault.records = [r]
        vault.recallResult = MemoryRecallResult(hits: [MemoryRankedHit(recordId: r.id, score: 50)], confident: true)
        XCTAssertNil(engine.proactiveItem(for: "find me somewhere for lunch"))
    }

    func testLegacyArgumentShapesWorkOnTheVault() async {
        host.say("remember my gym locker is 108")
        let out = await engine.remember(arguments: args(["text": "Gym locker 108", "user_asked_to_save": true]))
        XCTAssertEqual(out["saved"]?.boolValue, true)
        XCTAssertNil(MemoryConversation.rememberArgs("{}"))
        let bad = await engine.remember(arguments: "not json")
        XCTAssertEqual(bad["error"]?.stringValue, "invalid_arguments")
    }
}
