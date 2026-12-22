// Build A, BACKLOG A1 (docs/BUILD_A_PLAN.md §5 package M item 2): a save intent carried one
// addressed turn ("Remember something" -> "What should I remember?" -> "My locker code is 1968"),
// a fact-less propose_memory that arms it, and the lens-off spoken confirm whose question never
// carries a sealed value. Fakes for the vault and the lens/model host; the real M1 sealer.
// Synthetic text only; nothing here is hardware-verified.

import XCTest

@MainActor
final class MemoryCrossTurnTests: XCTestCase {
    var vault: FakeMemoryVault!
    var host: FakeMemoryHost!
    var engine: MemoryConversation!

    override func setUp() async throws {
        vault = FakeMemoryVault()
        host = FakeMemoryHost()
        engine = MemoryConversation(vault: vault)
        engine.host = host
        engine.intentWaitSeconds = 0
    }

    private func args(_ object: [String: JSONValue]) -> String { JSONValue.object(object).encodedString() }

    // MARK: Carried intent

    func testIntentCarriesFromThePreviousTurnOnFirstTry() async {
        host.say("Remember something")
        host.say("My locker code is 1968")
        let out = await engine.remember(arguments: args(["fact": "Locker code is 1968", "basis": "user_asked"]))
        XCTAssertEqual(out["saved"]?.boolValue, true, "\(out)")
        XCTAssertEqual(vault.saved.first?.text, "Locker code is 1968")
        XCTAssertEqual(vault.saved.first?.source, .voiceAsked)
        XCTAssertTrue(host.logs.contains("memory_intent_carried"))
    }

    func testIntentCarriesOneTurnOnly() async {
        host.say("Remember something")
        host.say("Actually what's the weather")
        host.say("My locker code is 1968")
        let out = await engine.remember(arguments: args(["fact": "Locker code is 1968", "basis": "user_asked"]))
        XCTAssertNotEqual(out["saved"]?.boolValue, true)
        XCTAssertTrue(vault.saved.isEmpty)
        XCTAssertFalse(host.logs.contains("memory_intent_carried"))
    }

    func testIntentExpiresAfterTheCarryWindow() async {
        host.say("Remember something")
        host.t += MemorySaveIntent.carryWindowSeconds + 5
        host.say("My locker code is 1968")
        _ = await engine.remember(arguments: args(["fact": "Locker code is 1968", "basis": "user_asked"]))
        XCTAssertTrue(vault.saved.isEmpty)
    }

    func testSaveThatIsNeverCarried() async {
        host.say("save that")
        host.say("My locker code is 1968")
        _ = await engine.remember(arguments: args(["fact": "Locker code is 1968", "basis": "user_asked"]))
        XCTAssertTrue(vault.saved.isEmpty)
    }

    func testCarriedFactMustStillBeGrounded() async {
        host.say("Remember something")
        host.say("My locker code is 1968")
        let out = await engine.remember(arguments: args(["fact": "Locker code is 2041", "basis": "user_asked"]))
        XCTAssertEqual(out["pending_confirmation"]?.boolValue, true, "an ungrounded number becomes an offer")
        XCTAssertTrue(vault.saved.isEmpty)
    }

    func testFactlessProposeArmsTheNextTurn() async {
        host.say("can you keep something for me")
        let armed = await engine.proposeMemory(arguments: "{}")
        XCTAssertEqual(armed["awaiting_fact"]?.boolValue, true, "\(armed)")
        XCTAssertNotNil(engine.saveIntentArmedAt)
        XCTAssertTrue(host.cards.isEmpty, "nothing on the lens yet")
        host.say("The spare key is under the blue pot")
        let out = await engine.remember(arguments: args(["fact": "Spare key is under the blue pot", "basis": "user_asked"]))
        XCTAssertEqual(out["saved"]?.boolValue, true, "\(out)")
        XCTAssertNil(engine.saveIntentArmedAt, "used once")
        XCTAssertEqual(MemoryConversation.rememberArgs("{}"), nil)
        let bad = await engine.proposeMemory(arguments: "not json")
        XCTAssertEqual(bad["error"]?.stringValue, "invalid_arguments")
    }

    func testCarryHelper() {
        let a = MemoryUtterance(text: "take a note", at: 10)
        let b = MemoryUtterance(text: "bins are on Thursday", at: 20)
        XCTAssertTrue(MemorySaveIntent.carries(previous: a, latest: b))
        XCTAssertFalse(MemorySaveIntent.carries(previous: nil, latest: b))
        XCTAssertFalse(MemorySaveIntent.carries(previous: MemoryUtterance(text: "what's the time", at: 10), latest: b))
        XCTAssertFalse(MemorySaveIntent.carries(previous: MemoryUtterance(text: "do you remember my car", at: 10), latest: b))
        XCTAssertFalse(MemorySaveIntent.carries(previous: a, latest: MemoryUtterance(text: "bins", at: 10 + 61)))
    }

    // MARK: Lens off: the spoken confirm

    func testLensOffAsksQuietlyAndAYesSavesWithoutReadingDigits() async {
        host.ctx.lensAvailable = false
        host.lensSends = false
        host.say("Remember my locker code is 1968")
        let asked = await engine.remember(arguments: args(["fact": "Locker code is 1968", "basis": "user_asked"]))
        XCTAssertEqual(asked["confirm"]?.stringValue, "spoken", "\(asked)")
        XCTAssertEqual(asked["pending"]?.stringValue, "phone", "the phone keeps Save / Not now too")
        XCTAssertEqual(host.phonePending, ["Locker code is 1968"])
        let note = asked["note"]?.stringValue ?? ""
        XCTAssertFalse(note.contains("1968"), "the question never carries the digits")
        XCTAssertFalse(note.contains { $0.isNumber }, note)
        XCTAssertTrue(vault.saved.isEmpty, "nothing saved before the yes")
        let offerId = asked["offer_id"]?.stringValue ?? ""
        host.say("yes")
        let saved = await engine.remember(arguments: args(["fact": "Locker code is 1968", "basis": "user_agreed",
                                                           "offer_id": .string(offerId)]))
        XCTAssertEqual(saved["saved"]?.boolValue, true, "\(saved)")
        XCTAssertEqual(vault.saved.first?.text, "Locker code is 1968")
        XCTAssertEqual(vault.saved.first?.surface, .voiceReadback)
        XCTAssertEqual(vault.saved.first?.source, .voiceAgreed)
        XCTAssertFalse(saved.encodedString().contains("1968"), "the result never carries the stored text")
        XCTAssertNil(engine.phonePending, "the phone's copy is settled by the spoken yes")
        XCTAssertTrue(host.logs.contains("memory_spoken_confirm"))
    }

    func testLensOffNoMeansNothingIsSaved() async {
        host.ctx.lensAvailable = false
        host.lensSends = false
        host.say("Remember the bins go out on Thursday")
        let asked = await engine.remember(arguments: args(["fact": "Bins go out on Thursday", "basis": "user_asked"]))
        let offerId = asked["offer_id"]?.stringValue ?? ""
        host.say("no, don't")
        _ = await engine.remember(arguments: args(["fact": "Bins go out on Thursday", "basis": "user_agreed", "offer_id": .string(offerId)]))
        XCTAssertTrue(vault.saved.isEmpty)
    }

    func testSpokenConfirmCanBeTurnedOff() async {
        engine.settings.spokenConfirmWhenLensOff = false
        host.ctx.lensAvailable = false
        host.say("Remember my locker code is 1968")
        let out = await engine.remember(arguments: args(["fact": "Locker code is 1968", "basis": "user_asked"]))
        XCTAssertNil(out["offer_id"])
        XCTAssertEqual(out["error"]?.stringValue, "lens_unavailable")
    }

    func testSpokenQuestionWording() {
        XCTAssertEqual(MemorySpokenConfirm.question(masked: "Locker code is [sealed]"), "Save your locker code?")
        XCTAssertEqual(MemorySpokenConfirm.question(masked: "My bank PIN: [sealed]"), "Save your bank pin?")
        XCTAssertEqual(MemorySpokenConfirm.question(masked: "[sealed]"), "Save that note?")
        XCTAssertEqual(MemorySpokenConfirm.question(masked: "Gate 4 door at the back of the yard code [sealed]"), "Save that note?")
        XCTAssertEqual(MemorySpokenConfirm.question(masked: "Bins go out on Thursday"), "Save that?",
                       "a non-private note is not read back by default (D6)")
    }
}
