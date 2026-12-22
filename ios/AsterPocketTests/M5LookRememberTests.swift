// Patch M5 P5 look-remember tests (docs/memory-import-m5/SPEC.md rev 2 §3.3; T16 look part): `saved` only after the
// commit returned; a capture that never arrives fails at the deadline with "Couldn't take the photo" and commits
// nothing; memory off / full / busy give their fixed lines. The deictic `remember("this")` refusal is P3's.
// S1023 fix backend-compat#0 (docs/s1023/REVIEW_FINDINGS.md §2): with the camera on and "Send things to memory" off
// (import "on" for the calendar alone), "save that" after a card saves that card's text (remember path C) through
// `look(purpose: remember)` or a bare-"that" remember, and the controller routes the look there. The skeptic's
// should-fix (coordinator decisions): that save is not refused by the camera rules (LookRememberHostTests, hosted), any
// save request pointing at the card with a deictic and an optional noun saves it, and the use_remember note says why
// nothing was saved without claiming no card was shown when one was. Synthetic text only.

import XCTest

@MainActor
final class M5LookRememberTests: XCTestCase {
    private let photo = Data([0xFF, 0xD8, 0xFF, 0xE0])

    func testSavedOnlyAfterTheCommit() async {
        var events: [String] = []
        let result = await LookRemember.run(deadline: 1, capture: {
            events.append("capture")
            return self.photo
        }, commit: { data in
            events.append("commit:\(data.count)")
            return .accepted(documentIds: [UUID()])
        })
        XCTAssertEqual(events, ["capture", "commit:4"])
        XCTAssertEqual(result.output, ["status": "saved"])
        XCTAssertEqual(LookRemember.deadlineSeconds, 8)
    }

    func testCaptureTimeoutFailsAndCommitsNothing() async {
        var committed = false
        let started = Date()
        let result = await LookRemember.run(deadline: 0.05, capture: {
            try await Task.sleep(nanoseconds: 3_000_000_000)
            return self.photo
        }, commit: { _ in
            committed = true
            return .accepted(documentIds: [UUID()])
        })
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertFalse(committed)
        XCTAssertEqual(result.output, LookRemember.failedOutput("Couldn't take the photo"))
        XCTAssertNil(result.accept)
    }

    func testRefusalsGiveTheirLines() async {
        func run(_ accept: ImportAccept) async -> JSONValue {
            await LookRemember.run(deadline: 1, capture: { self.photo }, commit: { _ in accept }).output
        }
        let off = await run(.refused(.memoryOff))
        XCTAssertEqual(off, ["status": "failed", "line": "Memory is off"])
        let full = await run(.refused(.documentsFull))
        XCTAssertEqual(full, ["status": "failed", "line": "Memory full · Tidy up on phone"])
        let failed = await run(.refused(.failed))
        XCTAssertEqual(failed["status"]?.stringValue, "failed")
        // The same photo bytes already stored is still a save the wearer can rely on.
        let again = await run(.alreadySaved(documentId: UUID()))
        XCTAssertEqual(again, LookRemember.savedOutput)
    }

    func testCaptureErrorsKeepTheirLine() async {
        let busy = await LookRemember.run(deadline: 1, capture: { throw LookRememberCaptureError(line: LookRememberLine.cameraBusy) },
                                          commit: { _ in .accepted(documentIds: []) })
        XCTAssertEqual(busy.output, LookRemember.failedOutput("Camera's busy, try again"))
        struct Other: Error {}
        let other = await LookRemember.run(deadline: 1, capture: { throw Other() }, commit: { _ in .accepted(documentIds: []) })
        XCTAssertEqual(other.output, LookRemember.failedOutput("Couldn't take the photo"))
        let empty = await LookRemember.run(deadline: 1, capture: { Data() }, commit: { _ in .accepted(documentIds: []) })
        XCTAssertEqual(empty.output["status"]?.stringValue, "failed")
    }

    func testPurposeParsing() {
        XCTAssertEqual(LookPurpose.parse("remember"), .remember)
        XCTAssertEqual(LookPurpose.parse("ask"), .ask)
        XCTAssertEqual(LookPurpose.parse(nil), .ask)
        XCTAssertEqual(LookPurpose.parse("save"), .ask)
        XCTAssertEqual(LookRememberLine.cameraOff, "Camera's off here, share it from your phone.")
    }

    // MARK: S1023 fix backend-compat#0: "save that" with the camera on and the importer off

    private let shownCard = "Flat white 3.40 at Kiln Coffee"

    /// The memory engine as the look reaches it in a camera-on session with "Send things to memory" off: automatic
    /// memory (import "on" goes out with memory auto only), look in the session, no document import.
    private func importerOffEngine() -> (MemoryConversation, FakeMemoryVault, FakeMemoryHost) {
        let vault = FakeMemoryVault()
        let host = FakeMemoryHost()
        let engine = MemoryConversation(vault: vault)
        engine.host = host
        engine.intentWaitSeconds = 0
        engine.settings.autoMode = true
        engine.settings.lookInSession = true
        engine.settings.documentImport = false
        return (engine, vault, host)
    }

    func testImporterOffLookRememberSavesTheCardShownUnder30SecondsAgo() async {
        let (engine, vault, host) = importerOffEngine()
        host.ctx.lastShownCard = MemoryUtterance(text: shownCard, at: host.t)
        host.say("Aster, save that")
        host.t += 20   // the card went up 21 s ago; the model then calls look(purpose: remember)
        let out = await engine.lookRememberWithoutImporter()
        XCTAssertEqual(out["status"]?.stringValue, "saved")
        XCTAssertEqual(vault.saved.map(\.text), [shownCard], "the card's exact text; no photo")
        XCTAssertEqual(vault.saved.first?.source, .saveThat)
        guard case .memory(.saved, let fact, _)? = host.cards.last?.content else { return XCTFail("no Saved card") }
        XCTAssertEqual(fact, shownCard)
        XCTAssertEqual(host.cards.last?.secondary, .undo)
        // Outside automatic memory the same path C commit runs (the lens takes the Saved card).
        engine.settings.autoMode = false
        host.ctx.lastShownCard = MemoryUtterance(text: "Kiln Coffee opens 7:30", at: host.t)
        host.say("remember that")
        let manual = await engine.lookRememberWithoutImporter()
        XCTAssertEqual(manual["status"]?.stringValue, "saved")
        XCTAssertEqual(vault.saved.map(\.text), [shownCard, "Kiln Coffee opens 7:30"])
    }

    func testImporterOffLookRememberWithoutARecentCardSendsTheModelToRemember() async {
        let (engine, vault, host) = importerOffEngine()
        func assertSentToRemember(_ out: JSONValue, _ why: String, line: UInt = #line) {
            XCTAssertEqual(out["status"]?.stringValue, "failed", why, line: line)
            XCTAssertEqual(out["error"]?.stringValue, "use_remember", why, line: line)
            XCTAssertEqual(out["line"]?.stringValue, LookRememberLine.importOff, why, line: line)
            XCTAssertTrue(out["note"]?.stringValue?.contains("call remember with their own words") == true, why, line: line)
        }
        // No card at all.
        host.say("save that")
        assertSentToRemember(await engine.lookRememberWithoutImporter(), "no card")
        // A card shown 32 s ago is past the 30 s window.
        host.ctx.lastShownCard = MemoryUtterance(text: shownCard, at: host.t)
        host.t += 31
        host.say("save that")
        assertSentToRemember(await engine.lookRememberWithoutImporter(), "card too old")
        // A recent card, but the wearer's words are not a "save that".
        host.ctx.lastShownCard = MemoryUtterance(text: shownCard, at: host.t)
        host.say("keep what I'm looking at")
        assertSentToRemember(await engine.lookRememberWithoutImporter(), "no save that")
        XCTAssertTrue(vault.saved.isEmpty, "nothing is saved")
        XCTAssertTrue(host.cards.isEmpty, "no card goes up")
    }

    func testImporterOffLookRememberStillRefusesOffTheRecordAndMemoryOff() async {
        let (engine, vault, host) = importerOffEngine()
        engine.settings.offRecord = true
        host.ctx.lastShownCard = MemoryUtterance(text: shownCard, at: host.t)
        host.say("save that")
        let offRecord = await engine.lookRememberWithoutImporter()
        XCTAssertEqual(offRecord, LookRemember.failedOutput(LookRememberLine.offRecord))
        engine.settings.offRecord = false
        engine.settings.memoryEnabled = false
        let memoryOff = await engine.lookRememberWithoutImporter()
        XCTAssertEqual(memoryOff, LookRemember.failedOutput(LookRememberLine.memoryOff))
        XCTAssertTrue(vault.saved.isEmpty)
    }

    func testImporterOffDeicticRememberGoesOnToPathCNotToLook() async {
        let (engine, vault, host) = importerOffEngine()
        host.ctx.lastShownCard = MemoryUtterance(text: shownCard, at: host.t)
        host.say("save that")
        let out = await engine.remember(arguments: #"{"fact":"that","basis":"user_asked"}"#)
        XCTAssertNotEqual(out["error"]?.stringValue, "use_look", "the look cannot keep a photo with the importer off")
        XCTAssertEqual(out["saved"]?.boolValue, true)
        XCTAssertEqual(vault.saved.map(\.text), [shownCard], "the card, never a \"that\" note")
        XCTAssertEqual(vault.saved.first?.source, .saveThat)
        // No card in the last 30 s: nothing is saved and the wearer is asked what to remember.
        host.t += 31
        host.say("remember this")
        let none = await engine.remember(arguments: #"{"fact":"this","basis":"user_asked"}"#)
        XCTAssertEqual(none["saved"]?.boolValue, false)
        XCTAssertEqual(none["line"]?.stringValue, LookRememberLine.importOff)
        XCTAssertEqual(vault.saved.count, 1)
        // With the importer on, the look keeps the photo: use_look as before.
        engine.settings.documentImport = true
        host.ctx.lastShownCard = MemoryUtterance(text: shownCard, at: host.t)
        host.say("save that")
        let withImporter = await engine.remember(arguments: #"{"fact":"that","basis":"user_asked"}"#)
        XCTAssertEqual(withImporter["error"]?.stringValue, "use_look")
        XCTAssertEqual(vault.saved.count, 1)
    }

    // MARK: S1023 fix backend-compat#0, skeptic's should-fix (coordinator decision b): which words save the card

    /// Within 30 s of a shown card, a save request that points at it with a deictic and at most one noun saves that card,
    /// through the look or a bare-"that" remember.
    func testImporterOffSaveRequestsThatPointAtTheCardSaveIt() async {
        for words in ["save that", "Save that price.", "remember this number", "keep that one", "add that to memory",
                      "Aster, note that down please", "put that in my notes", "yes, store this for later",
                      "can you remember this address for me", "keep that in mind"] {
            let (engine, vault, host) = importerOffEngine()
            host.ctx.lastShownCard = MemoryUtterance(text: shownCard, at: host.t)
            host.say(words)
            host.t += 5
            let out = await engine.lookRememberWithoutImporter()
            XCTAssertEqual(out["status"]?.stringValue, "saved", words)
            XCTAssertEqual(vault.saved.map(\.text), [shownCard], words)
            XCTAssertEqual(vault.saved.first?.source, .saveThat, words)
        }
        let (engine, vault, host) = importerOffEngine()
        host.ctx.lastShownCard = MemoryUtterance(text: shownCard, at: host.t)
        host.say("remember this number")
        let remembered = await engine.remember(arguments: #"{"fact":"this","basis":"user_asked"}"#)
        XCTAssertEqual(remembered["saved"]?.boolValue, true)
        XCTAssertEqual(vault.saved.map(\.text), [shownCard], "a bare-\"this\" remember takes the same words")
    }

    /// Anything else saves nothing and sends the model to `remember` with a note that says why, accurately: a card WAS
    /// shown but the words do not point at it; the wearer asked for the thing in view (a camera request, refused while
    /// the importer is off); or no card was shown in the last 30 s.
    func testImporterOffOtherWordsGetAnAccurateUseRememberNote() async {
        let (engine, vault, host) = importerOffEngine()
        func sentToRemember(_ words: String, line: UInt = #line) async -> String {
            host.say(words)
            let out = await engine.lookRememberWithoutImporter()
            XCTAssertEqual(out["status"]?.stringValue, "failed", words, line: line)
            XCTAssertEqual(out["error"]?.stringValue, "use_remember", words, line: line)
            XCTAssertEqual(out["line"]?.stringValue, LookRememberLine.importOff, words, line: line)
            let note = out["note"]?.stringValue ?? ""
            XCTAssertTrue(note.contains("call remember with their own words"), words, line: line)
            return note
        }
        host.ctx.lastShownCard = MemoryUtterance(text: shownCard, at: host.t)
        for words in ["remember that my car is on level 3", "keep it short", "remember that time", "add that",
                      "do you remember this", "save that to my calendar"] {
            let note = await sentToRemember(words)
            XCTAssertFalse(note.contains("no card"), "\(words): a card was shown seconds ago")
            XCTAssertTrue(note.contains("a card was shown in the last 30 seconds"), "\(words): \(note)")
        }
        // "Keep what I'm looking at" is a camera request: never the card on the lens.
        let camera = await sentToRemember("keep what I'm looking at")
        XCTAssertTrue(camera.contains("what they're looking at"), camera)
        XCTAssertFalse(camera.contains("no card"), camera)
        host.t += 31
        let none = await sentToRemember("save that price")
        XCTAssertTrue(none.contains("no card was shown in the last 30 seconds"), none)
        XCTAssertTrue(vault.saved.isEmpty, "nothing is saved")
        XCTAssertTrue(host.cards.isEmpty, "no card goes up")
    }

    /// Source pins: the look tool sends an importer-off `purpose: remember` to the engine before LookGuard and the camera
    /// permission check (decision a: that save takes no photo, so only the off-the-record / memory-off refusal stands in
    /// its way), and the deictic path's two settings come from the session.
    func testLookToolRoutesTheImporterOffSaveToTheShownCard() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ relative: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
        }
        func body(_ marker: String, in text: String) throws -> String {
            let start = try XCTUnwrap(text.range(of: marker), "missing \(marker)")
            let rest = text[start.lowerBound...]
            return String(rest[..<(rest.range(of: "\n    }\n")?.upperBound ?? rest.endIndex)])
        }
        func assertOrder(_ text: String, _ first: String, before second: String, line: UInt = #line) {
            guard let a = text.range(of: first), let b = text.range(of: second) else {
                return XCTFail("missing \(first) or \(second)", line: line)
            }
            XCTAssertLessThan(a.lowerBound, b.lowerBound, "\(first) must come before \(second)", line: line)
        }
        let look = try source("AsterPocket/Conversation/ConversationController+Look.swift")
        let dispatch = try body("func toolRouterLook(", in: look)
        let importerOff = "if purpose == .remember, !experience.flagMemoryImport {"
        assertOrder(dispatch, importerOff, before: "lookRememberRefusal(callId: call.callId)")
        let cardSave = "await lookRememberWithoutImporter(callId: call.callId)"
        assertOrder(dispatch, "lookRememberRefusal(callId: call.callId)", before: cardSave)
        for camera in ["lookGuardInput(origin: origin)", "LookGuard.evaluateBeforePermission(", "checkPermission()",
                       "LookGuard.evaluate(input)", "return await runLookRemember(callId:"] {
            assertOrder(dispatch, cardSave, before: camera)
        }
        assertOrder(dispatch, "LookGuard.evaluate(input)", before: "return await runLookRemember(callId:")
        XCTAssertTrue(try body("private func lookRememberWithoutImporter(", in: look).contains("engine.lookRememberWithoutImporter()"))
        // Before the camera the importer being off is no longer a refusal; a photo captured meanwhile is still dropped.
        XCTAssertTrue(try body("private func lookRememberRefusal(", in: look).contains("if afterCapture, !experience.flagMemoryImport {"))
        XCTAssertTrue(try body("private func runLookRemember(", in: look).contains("lookRememberRefusal(callId: callId, afterCapture: true)"))
        let apply = try body("func applyMemorySettings()", in: try source("AsterPocket/Conversation/ConversationController+Memory.swift"))
        XCTAssertTrue(apply.contains("m.lookInSession = options?.cameraEnabled ?? false"))
        XCTAssertTrue(apply.contains("m.documentImport = experience.flagMemoryImport"))
    }
}
