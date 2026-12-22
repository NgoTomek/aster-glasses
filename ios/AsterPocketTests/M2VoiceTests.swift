// Patch M2 package C (PATCH_M2_PLAN §2 C7-C15; FIX_PLAN M2-D, founder items a, b, c): commands handled on
// the phone, honest lens-down speech, scripted lines without tools, the camera permission flow, the
// wearer's name, location permission and the memory fallback. Pure logic only (hostless bundle); the
// controller wiring is exercised on the glasses by the founder (PATCH_M2_PLAN §7). Nothing here is
// hardware-verified.

import XCTest

final class M2VoiceTests: XCTestCase {
    // MARK: C7 lens-down honesty

    func testLensOffRepairIsSkippedAfterAudio() {
        let lost = LensToolResult.notSent(.lensOff)
        XCTAssertEqual(ResponseOrdering.decide(responseHadAudio: true, onlyWaitForUser: false, cardResults: [lost],
                                               searchStarted: false, otherToolNeedsAnswer: false), .silent,
                       "8ce8e89e 02:37:02: the repair after audio described a 'tip card' on a lens that was off")
        XCTAssertEqual(ResponseOrdering.decide(responseHadAudio: false, onlyWaitForUser: false, cardResults: [lost],
                                               searchStarted: false, otherToolNeedsAnswer: false),
                       .createWithInstructions(ResponseOrdering.lensOff))
        XCTAssertEqual(ResponseOrdering.decide(responseHadAudio: true, onlyWaitForUser: false, cardResults: [lost],
                                               searchStarted: false, otherToolNeedsAnswer: true), .create,
                       "another tool's answer still gets its turn")
    }

    func testToolListHasNoCardToolsWhileTheLensIsLost() {
        let catalog: [JSONValue] = ["show_card", "quick_search", "show_image", "remember", "record"].map {
            ["type": "function", "name": .string($0), "parameters": ["type": "object"]]
        }
        let lost = LensOffNotice.tools(catalog, lensLost: true).compactMap { $0["name"]?.stringValue }
        XCTAssertEqual(lost, ["quick_search", "remember", "record"])
        XCTAssertEqual(LensOffNotice.tools(catalog, lensLost: false).count, 5, "all back when the lens returns")
        XCTAssertTrue(LensOffNotice.lensLost(.lost(.lensOff)))
        XCTAssertTrue(LensOffNotice.lensLost(.dismissed))
        XCTAssertFalse(LensOffNotice.lensLost(.available))
        XCTAssertFalse(LensOffNotice.lensLost(.hidden), "the wearer's own Hide keeps the tools")
    }

    func testLensOffContextLineIsHonestAndGivesNoDirections() {
        let line = LensOffNotice.contextLine
        XCTAssertTrue(line.contains("Display dropped; the app is bringing it back."))
        XCTAssertTrue(line.contains("Never give settings directions."))
        XCTAssertTrue(line.contains("never say a card is shown"))
        XCTAssertEqual(LensOffSpeech.contextLine, line, "I-V6: LensController's line reads the same constant")
        // "Lens shows:" is never doubled when LensController's summary already carries it.
        var ctx = ConversationContext(now: Date(timeIntervalSince1970: 1_790_000_000), timeZone: TimeZone(identifier: "Europe/London")!,
                                      unitsLine: "Units: °C, £, km, 24 h.", nearCity: nil, lensLine: "Lens: on. Mic: glasses.",
                                      micLine: nil, lensShows: "Lens shows: fact £3.95.", pending: nil, modeLine: "m")
        XCTAssertFalse(ctx.render().contains("Lens shows: Lens shows:"))
        ctx.lensShows = "fact £3.95."
        XCTAssertTrue(ctx.render().contains("Lens shows: fact £3.95."))
    }

    // MARK: C8 record (founder item a)

    func testRecordPhrasesParseOnTheWholeUtterance() {
        for said in ["Aster, record.", "record", "start recording", "record this conversation", "Record the meeting",
                     "record this", "record that", "take a memo", "Take a voice memo", "voice memo", "Aster record this please",
                     "Hey Aster, can you record this conversation?"] {
            XCTAssertEqual(VoiceCommandParser.parse(said), .record, said)
        }
        for said in ["what's the world record for the mile", "did you record that score", "the record shop on Briggate",
                     "remember my locker is 214"] {
            XCTAssertNotEqual(VoiceCommandParser.parse(said), .record, said)
        }
    }

    func testRecordWorksOrRefusesHonestlyWithMemoryOff() {
        // Memos are stored only in the vault: with memory off the vault is not ready -> an honest refusal.
        let refusal = MemoPolicy.startRefusal(enabled: true, phase: .idle, sessionLive: true, glassesHFP: true,
                                              speechPath: true, paired: true, vaultReady: false)
        XCTAssertEqual(refusal, .vaultUnavailable)
        let out = MemoPolicy.toolOutput(refusal: refusal, memoryEnabled: false)
        XCTAssertEqual(out["error"]?.stringValue, "memory_off")
        XCTAssertEqual(out["status"]?.stringValue, "refused")
        XCTAssertNotNil(out["say"]?.stringValue)
        XCTAssertFalse(ToolOutcome.ok(out), "never logged as a success (C9)")
        XCTAssertFalse(out.encodedString().contains("\"recording\""))
        // With memory on and the vault open, it records.
        let ok = MemoPolicy.startRefusal(enabled: true, phase: .idle, sessionLive: true, glassesHFP: true,
                                         speechPath: true, paired: true, vaultReady: true)
        XCTAssertNil(ok)
        let rec = MemoPolicy.toolOutput(refusal: ok, memoryEnabled: true)
        XCTAssertEqual(rec["status"]?.stringValue, "recording")
        XCTAssertTrue(ToolOutcome.ok(rec))
        // Every refusal has an honest line or none at all (already recording).
        for r in [MemoPolicy.StartRefusal.memoOff, .busy, .noSession, .noGlassesRoute, .noSpeechPath, .notPaired, .vaultUnavailable] {
            let line = MemoPolicy.spokenLine(r, memoryEnabled: true) ?? ""
            XCTAssertFalse(line.isEmpty, "\(r)")
            XCTAssertFalse(line.lowercased().contains("recording now"), "\(r)")
        }
        XCTAssertNil(MemoPolicy.spokenLine(.alreadyRecording, memoryEnabled: true))
    }

    func testStopRecordingMidConversationStops() {
        for said in ["stop recording", "Aster, stop recording.", "end the recording", "stop the memo please"] {
            XCTAssertEqual(VoiceCommandParser.parse(said), .stopRecording, said)
        }
        XCTAssertEqual(VoiceCommandParser.parse("Aster stop"), .stop, "a bare stop stays Stop (it also ends a memo)")
        // While recording, the conversation hears silence: the memo's own listener ends it.
        XCTAssertTrue(MemoPolicy.endsWithStopPhrase("and that's the plan for Monday. Aster, stop recording"))
        XCTAssertEqual(MemoPolicy.trimStopPhrase("the plan for Monday Aster stop recording"), "the plan for Monday")
    }

    // MARK: C9 ok:false

    func testRefusalsAreNotOk() {
        XCTAssertFalse(ToolOutcome.ok(["error": "lens_off"]))
        XCTAssertFalse(ToolOutcome.ok(["status": "refused", "reason": "no_glasses_route"]))
        XCTAssertFalse(ToolOutcome.ok(["shown": false, "reason": "not_found"]))
        XCTAssertFalse(ToolOutcome.ok(["lens": "not_sent", "reason": "lens_off"]))
        XCTAssertTrue(ToolOutcome.ok(["status": "started", "note": "x"]))
        XCTAssertTrue(ToolOutcome.ok(["lens": "sent", "card_id": "a_1"]))
        XCTAssertEqual(ToolOutcome.errorCode(["status": "refused"]), "refused")
        XCTAssertEqual(ToolOutcome.errorCode(["status": "refused", "reason": "memo_off"]), "memo_off")
    }

    // MARK: C10 lens on / status

    func testTurnTheLensOnIsContainedAndStatusIsThePhones() {
        for said in ["can you turn on the lens", "Turn the lens back on.", "Aster, can you put the display back on please",
                     "bring the lens back", "switch the screen on", "turn on my display"] {
            XCTAssertEqual(VoiceCommandParser.parse(said), .lensOn, said)
        }
        for said in ["Is the lens on?", "is the display back", "Aster, is the lens working?", "Is it on the lens? Is it on?"] {
            XCTAssertEqual(VoiceCommandParser.parse(said), .lensStatus, said)
        }
        XCTAssertEqual(VoiceCommandParser.parse("turn the lens on"), .showLens, "the §6.3 whole phrase is unchanged")
        XCTAssertEqual(VoiceCommandParser.parse("hide the lens"), .hideLens)
        XCTAssertEqual(LensStatusLine.line(.lost(.lensOff)), "The display dropped. I'm bringing it back.")
        XCTAssertEqual(LensStatusLine.line(.available), "The display's on.")
        for a in [LensAvailability.idle, .starting, .available, .dismissed, .hidden, .lost(.thermal), .cardsOff] {
            XCTAssertFalse(LensStatusLine.line(a).lowercased().contains("settings menu"))
            XCTAssertFalse(LensStatusLine.line(a).lowercased().contains("aster app"))
        }
    }

    // MARK: C11 scripted lines

    func testScriptedLinesGoOutWithToolChoiceNone() {
        for reason in ["reconnected", "lens_lost", "lens_lost_held", "notice:battery_low", "notice_held:thermal", "mic_lost",
                       "search_hand_back", "quick_timeout", "voice_cmd:record", "camera_perm", "profile_saved", "lens_status",
                       "look_line"] {
            XCTAssertTrue(ScriptedResponse.isScripted(reason: reason), reason)
        }
        for reason in ["quick_result", "result_redelivery", "tools", "repair", "look_retry", "look_result", "search_retry",
                       "quick_still_checking", "noticeboard"] {
            XCTAssertFalse(ScriptedResponse.isScripted(reason: reason), reason)
        }
        let none = JSONValue.object(ScriptedResponse.toolChoice(none: true))
        XCTAssertEqual(none.encodedString(), #"{"tool_choice":"none"}"#)
        XCTAssertEqual(ScriptedResponse.toolChoice(none: false)["tool_choice"]?.stringValue, "auto")
    }

    func testToolChoiceSwitchIsRestoredOnce() {
        var c = ScriptedToolChoice()
        XCTAssertTrue(c.willSendScripted(at: 10), "first scripted create: send none")
        XCTAssertFalse(c.willSendScripted(at: 10.5), "already none")
        XCTAssertFalse(c.restoreDue(now: 12))
        XCTAssertTrue(c.restoreDue(now: 13.6), "no response.created for 3 s: give the tools back")
        XCTAssertTrue(c.restore(), "response.created: back to auto")
        XCTAssertFalse(c.restore(), "only once")
        XCTAssertFalse(c.willSendPlain(), "a plain create needs no update when tools are on")
        _ = c.willSendScripted(at: 20)
        XCTAssertTrue(c.willSendPlain(), "a plain create right after a scripted one restores first")
    }

    // MARK: C12 camera permission flow (founder item c)

    func testWhatAmILookingAtParksAndRequestsWithoutPermission() {
        for said in ["What am I looking at?", "Aster, what is this?", "what's this", "can you see this",
                     "Aster what am I looking at right now"] {
            XCTAssertEqual(VoiceCommandParser.parse(said), .look, said)
        }
        XCTAssertNil(VoiceCommandParser.parse("what is this weather like in Leeds"))
        var flow = CameraPermissionFlow()
        XCTAssertEqual(flow.start(question: "what am I looking at", cameraWanted: true, permission: .denied, now: 0), .begin)
        XCTAssertEqual(flow.phase, .announcing)
        XCTAssertEqual(flow.start(question: "again", cameraWanted: true, permission: .denied, now: 1), .alreadyRunning)
        flow.requestStarted()
        XCTAssertEqual(flow.phase, .requesting)
        XCTAssertEqual(CameraPermissionFlow.askLine, "Allow the camera on your phone, in Meta AI.")
    }

    func testGrantedRenewsWithTheCameraThenAsksTheModelOnce() {
        var flow = CameraPermissionFlow()
        _ = flow.start(question: "what am I looking at", cameraWanted: true, permission: .unknown, now: 0)
        flow.requestStarted()
        XCTAssertEqual(flow.requestFinished(granted: true, conversationLive: true), .renew)
        XCTAssertEqual(flow.phase, .renewing)
        let q = flow.renewed()
        XCTAssertEqual(q, "what am I looking at")
        XCTAssertNil(flow.renewed(), "asked once")
        let note = CameraPermissionFlow.askNote(question: q!)
        XCTAssertTrue(note.contains("Call look now"))
        XCTAssertTrue(note.contains("what am I looking at"))
        XCTAssertTrue(ResponseOrigin.phone(reason: LookTimeline.retryReason).isWearerAct,
                      "the ask goes as the deliberate-act origin LookGuard rule 3 accepts")
        flow.finished()
        XCTAssertEqual(flow.phase, .idle)
    }

    func testDeniedSaysSoAndNeverLooks() {
        var flow = CameraPermissionFlow()
        _ = flow.start(question: "what is this", cameraWanted: true, permission: .denied, now: 0)
        flow.requestStarted()
        XCTAssertEqual(flow.requestFinished(granted: false, conversationLive: true), .denied)
        XCTAssertEqual(flow.phase, .idle)
        XCTAssertNil(flow.renewed())
        XCTAssertEqual(CameraPermissionFlow.deniedLine, "Camera's still off.")
        // The conversation ended while Meta AI asked: nothing more happens.
        var gone = CameraPermissionFlow()
        _ = gone.start(question: "x", cameraWanted: true, permission: .denied, now: 0)
        gone.requestStarted()
        XCTAssertEqual(gone.requestFinished(granted: true, conversationLive: false), .dropped)
    }

    func testModelHandlesTheAskWhenAllowedOrCameraOff() {
        var flow = CameraPermissionFlow()
        XCTAssertEqual(flow.start(question: "x", cameraWanted: true, permission: .granted, sessionHasLook: true, now: 0),
                       .modelHandles, "with permission and camera:on the session has look")
        var renew = CameraPermissionFlow()
        XCTAssertEqual(renew.start(question: "what is this", cameraWanted: true, permission: .granted, sessionHasLook: false, now: 0),
                       .renewOnly, "allowed, but this call was opened without the camera: renew, no Meta AI")
        XCTAssertEqual(renew.renewed(), "what is this")
        XCTAssertEqual(flow.start(question: "x", cameraWanted: false, permission: .denied, now: 0), .modelHandles,
                       "camera look off in Settings: never ask Meta AI")
        XCTAssertEqual(flow.phase, .idle)
    }

    func testSettingsButtonFlowRenewsWithoutAnAsk() {
        var flow = CameraPermissionFlow()
        XCTAssertEqual(flow.start(question: nil, cameraWanted: true, permission: .denied, now: 0), .begin)
        flow.requestStarted()
        XCTAssertEqual(flow.requestFinished(granted: true, conversationLive: true), .renew)
        XCTAssertNil(flow.renewed(), "no question: nothing is asked")
        XCTAssertEqual(flow.phase, .idle)
        XCTAssertFalse(PersonalSettingsCopy.allowCameraLive.isEmpty, "the live caption says it pauses the conversation")
        XCTAssertTrue(PersonalSettingsCopy.allowCameraLive.contains("Pauses the conversation"))
    }

    func testPermissionRefusalCopyNeverSendsTheWearerToTheApp() {
        let p = LookProblems.forRefusal(.permission)
        XCTAssertEqual(p.line, "I can't see yet. The app is asking for camera access.")
        XCTAssertFalse((p.line ?? "").contains("Aster app"))
        XCTAssertFalse(CameraPermissionFlow().timedOut(now: 999), "an idle flow never times out")
    }

    // MARK: C13 profile (founder item b)

    func testProfileCaptureParsesNameStatements() {
        func name(_ s: String, after: Bool = false) -> String? { ProfileCapture.capture(s, afterNameQuestion: after)?.name }
        XCTAssertEqual(name("My name is Tom."), "Tom")
        XCTAssertEqual(name("Aster, my name is tom smith"), "Tom Smith")
        XCTAssertEqual(name("call me Ishmael please"), "Ishmael")
        XCTAssertEqual(name("You can call me Mia."), "Mia")
        XCTAssertEqual(name("my name's Dara"), "Dara")
        XCTAssertNil(name("I'm Tom"), "\"I'm X\" only right after Aster asked")
        XCTAssertEqual(name("I'm Tom", after: true), "Tom")
        XCTAssertEqual(name("Tom.", after: true), "Tom")
        XCTAssertEqual(name("Yeah, it's Mina.", after: true), "Mina")
        XCTAssertNil(name("I'm tired", after: true))
        XCTAssertNil(name("call me back later"))
        XCTAssertNil(name("call me a taxi"))
        XCTAssertNil(name("my name is not important"))
        XCTAssertNil(name("Leeds", after: false))
        XCTAssertNil(name("what's my name?"))
        let whole = ProfileCapture.capture("My name is Tom.", afterNameQuestion: false)
        XCTAssertEqual(whole?.wholeUtterance, true)
        let more = ProfileCapture.capture("My name is Tom. What's the weather?", afterNameQuestion: false)
        XCTAssertEqual(more?.name, "Tom")
        XCTAssertEqual(more?.wholeUtterance, false, "the rest is the model's to answer")
        XCTAssertEqual(ProfileCapture.acknowledgement("Tom"), "Got it, Tom.")
        XCTAssertTrue(ProfileCapture.isNameQuestion("What should I call you?"))
        XCTAssertTrue(ProfileCapture.isNameQuestion("Sorry, what's your name?"))
        XCTAssertFalse(ProfileCapture.isNameQuestion("Your name is on the booking."))
    }

    func testProfileContextLineAndAskOnce() {
        XCTAssertEqual(ProfileContext.lines(name: " Tom ", city: "Leeds", home: nil, askName: true), ["User: Tom.", "Home: Leeds."])
        XCTAssertEqual(ProfileContext.lines(name: nil, city: nil, home: "Headingley", askName: false), ["Home: Headingley."])
        XCTAssertEqual(ProfileContext.lines(name: nil, city: "Leeds", home: "Headingley", askName: true),
                       [ProfileContext.askNameLine, "Home: Leeds (Headingley)."])
        XCTAssertTrue(ProfileContext.shouldAsk(name: nil, askedBefore: false, askedThisConversation: false), "never asked: ask")
        XCTAssertFalse(ProfileContext.shouldAsk(name: nil, askedBefore: true, askedThisConversation: false), "asked once per install")
        XCTAssertTrue(ProfileContext.shouldAsk(name: nil, askedBefore: true, askedThisConversation: true),
                      "the line stays for the conversation it went out in")
        XCTAssertFalse(ProfileContext.shouldAsk(name: "Tom", askedBefore: false, askedThisConversation: false))
        // Rendered first, never dropped by the budget.
        var ctx = ConversationContext(now: Date(timeIntervalSince1970: 1_790_000_000), timeZone: TimeZone(identifier: "Europe/London")!,
                                      unitsLine: "Units: °C, £, km, 24 h.", nearCity: "Leeds", lensLine: "Lens: on.",
                                      micLine: nil, lensShows: String(repeating: "x", count: 300), pending: nil,
                                      memoryLines: ["m_1 \"a\"", "m_2 \"b\""], background: "long", modeLine: "m")
        ctx.profileLines = ["User: Tom."]
        let text = ctx.render()
        XCTAssertTrue(text.contains("User: Tom."))
        XCTAssertLessThan(text.range(of: "User: Tom.")!.lowerBound, text.range(of: "Near: Leeds.")!.lowerBound)
    }

    func testNameStatementsAreSaveIntent() {
        XCTAssertTrue(MemorySaveIntent.isSaveRequest("My name is Tom"))
        XCTAssertTrue(MemorySaveIntent.isSaveRequest("call me Mia"))
        XCTAssertFalse(MemorySaveIntent.isSaveRequest("what's my name?"))
        XCTAssertFalse(MemorySaveIntent.isSaveRequest("call me a taxi"))
        XCTAssertFalse(MemorySaveIntent.isSaveRequest("call me back later"))
    }

    func testShortAnsweredFactPassesGrounding() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/London")!
        func line(_ s: MemoryTranscriptLine.Speaker, _ text: String, _ m: Int) -> MemoryTranscriptLine {
            MemoryTranscriptLine(id: UUID(), speaker: s, text: text, at: Date(timeIntervalSince1970: 1_790_000_000 + Double(m) * 60))
        }
        var t = MemoryTranscript(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_790_000_000))
        t.lines = [line(.you, "What's my name?", 0), line(.aster, "I don't have a name for you yet. What should I call you?", 0),
                   line(.you, "Dara.", 1), line(.you, "The weather is nice", 2)]
        let batch = MemoryExtraction.batch(t, notes: [], timeZone: cal.timeZone)!
        let id = batch.request.lines.first { $0.text == "Dara." }!.id
        let other = batch.request.lines.first { $0.text.contains("weather") }!.id
        let result = MemoryExtractResult(items: [
            MemoryExtractItem(text: "The user's name is Dara", kind: "fact", person: nil, when: nil, lineIds: [id]),
            MemoryExtractItem(text: "The user's name is Dara", kind: "fact", person: nil, when: nil, lineIds: [other]),
        ], daySummary: "")
        let (accepted, rejected) = MemoryExtraction.accept(result, batch: batch, existing: [], tombstones: [], calendar: cal)
        XCTAssertEqual(accepted.map(\.text), ["The user's name is Dara"], "audit V7: the one-word answer to Aster's question")
        XCTAssertEqual(rejected[.duplicate, default: 0] + rejected[.grounding, default: 0], 1)
    }

    func testProfileDecodesFromOldSettingsAndRoundTrips() throws {
        let old = try JSONDecoder().decode(ExperienceSettings.self, from: Data(#"{"memoryEnabled":true}"#.utf8))
        XCTAssertNil(old.profileName)
        XCTAssertFalse(old.profileNameAsked)
        var x = ExperienceSettings()
        x.profileName = "Tom"
        x.profileCity = "Leeds"
        x.profileNameAsked = true
        let back = try JSONDecoder().decode(ExperienceSettings.self, from: JSONEncoder().encode(x))
        XCTAssertEqual(back.profileName, "Tom")
        XCTAssertEqual(back.profileCity, "Leeds")
        XCTAssertNil(back.profileHome)
        XCTAssertTrue(back.profileNameAsked)
        XCTAssertNil(ProfileSettingsCopy.stored("   "))
        XCTAssertEqual(ProfileSettingsCopy.stored("  Tom  "), "Tom")
    }

    // MARK: I-V5 glyphs (applied by C)

    func testNoGlobeOnWorkingOrSources() {
        XCTAssertNotEqual(StateWord.working.glyph, .globeWesternHemisphere)
        XCTAssertNil(LensAction.sources.glyph)
        for w in StateWord.allCases { XCTAssertNotEqual(w.glyph, .globeWesternHemisphere, "\(w)") }
        for a in LensAction.allCases { XCTAssertNotEqual(a.glyph, .globeWesternHemisphere, "\(a)") }
    }

    // MARK: C15 memory extraction falls back to the phone after a server timeout

    func testServerTimeoutFallsBackToOnDeviceAtOnce() async throws {
        let request = MemoryExtractRequest(lines: [], timezone: "Europe/London", at: "2026-10-02T03:00:00+01:00", notes: [])
        let server = StubExtractor { _ in throw MemoryExtractFailure(code: "timeout") }
        let device = StubExtractor { _ in MemoryExtractResult(items: [], daySummary: "device") }
        let wrapped = FallbackMemoryExtractor(primary: server, fallback: device)
        let result = try await wrapped.extract(request)
        XCTAssertEqual(result.daySummary, "device")
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(device.requests.count, 1, "the same batch, on the phone")
        // A refusal is not a timeout: the learner sees the server's code.
        let refusing = FallbackMemoryExtractor(primary: StubExtractor { _ in throw MemoryExtractFailure(code: "invalid_request") },
                                               fallback: device)
        do {
            _ = try await refusing.extract(request)
            XCTFail("a refusal must not fall back")
        } catch let failure as MemoryExtractFailure {
            XCTAssertEqual(failure.code, "invalid_request")
        }
        XCTAssertTrue(FallbackMemoryExtractor.fallsBack(code: "http_504"))
        XCTAssertFalse(FallbackMemoryExtractor.fallsBack(code: "not_found"), "a missing route stays the learner's business")
    }
}
