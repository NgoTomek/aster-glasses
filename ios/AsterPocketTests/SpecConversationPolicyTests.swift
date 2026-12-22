// Spec-driven tests for the P3 conversation policy (LENS_EXPERIENCE.md §4.3, §5.8, §6.3,
// §8.4, §8.6, §10.1) with the founder override D1: the default mic window is
// "Until I pause". Owner: P6.
//
// Written from the spec; failures against P3 stubs are expected until P3 lands. Times are
// plain seconds. None of this says anything about audio on the glasses [HW].

import XCTest

@MainActor
final class SpecMicGateTests: XCTestCase {
    func testOnlyUserTalkOpensAndEveryCloseSounds() {
        let track = GateTrack(), cues = GateCues()
        let gate = MicGate(track: track, earcons: cues)
        var changes: [(Bool, MicReason)] = []
        gate.onChange = { changes.append(($0, $1)) }
        XCTAssertFalse(gate.open(.windowExpired))
        XCTAssertFalse(gate.open(.interruption))
        XCTAssertFalse(gate.isOpen, "T1")
        XCTAssertTrue(gate.open(.userTalk))
        XCTAssertTrue(gate.open(.userTalk), "already open: no second earcon")
        XCTAssertEqual(cues.played, [.micOpen])
        gate.close(.systemPause)
        gate.close(.systemPause)
        XCTAssertEqual(cues.played, [.micOpen, .micClose], "closing a closed gate plays nothing")
        XCTAssertEqual(changes.map(\.0), [true, false])
    }

    func testFaultClosePlaysCloseThenProblem() {
        let track = GateTrack(), cues = GateCues()
        let gate = MicGate(track: track, earcons: cues)
        gate.open(.userTalk)
        gate.close(.micLost)
        XCTAssertEqual(cues.played, [.micOpen, .micClose, .problem], "§4.1 fault close")
        XCTAssertFalse(track.captureEnabled, "§10.1: the capture track is disabled, not create_response:false")
    }
}

final class SpecMicWindowClockTests: XCTestCase {
    func testFounderDefaultUntilIPauseNeverClosesByTimer() {
        var clock = MicWindowClock(mode: ExperienceSettings().micWindow, now: 0)
        XCTAssertEqual(clock.mode, .untilPause)
        XCTAssertNil(clock.effectiveSeconds)
        XCTAssertFalse(clock.shouldClose(now: 10 * 3600))
        clock.pausedOtherAudio = true
        XCTAssertFalse(clock.shouldClose(now: 10 * 3600), "D1(d): the 15 s music rule applies only to timed windows")
    }

    func testTimedWindowsClose() {
        for (mode, seconds) in [(MicWindow.s30, 30.0), (.s60, 60), (.m2, 120), (.m10, 600)] {
            var clock = MicWindowClock(mode: mode, now: 0)
            clock.noteAddressedTurn(at: 10)
            XCTAssertFalse(clock.shouldClose(now: 10 + seconds - 0.1), "\(mode)")
            XCTAssertTrue(clock.shouldClose(now: 10 + seconds), "\(mode)")
        }
    }

    func testAsterSpeechAlsoKeepsTheWindowOpen() {
        var clock = MicWindowClock(mode: .s60, now: 0)
        clock.noteAsterSpoke(at: 50)
        XCTAssertFalse(clock.shouldClose(now: 100))
        XCTAssertTrue(clock.shouldClose(now: 110))
    }

    func testPendingToolSuspendsTheWindow() {
        var clock = MicWindowClock(mode: .s30, now: 0)
        clock.setToolPending(true, now: 5)
        XCTAssertFalse(clock.shouldClose(now: 500), "a long search never closes the mic before its answer")
        clock.setToolPending(false, now: 500)
        XCTAssertFalse(clock.shouldClose(now: 529))
        XCTAssertTrue(clock.shouldClose(now: 530))
    }

    func testMusicRuleShortensTimedWindowsTo15s() {
        var clock = MicWindowClock(mode: .s60, now: 0)
        clock.pausedOtherAudio = true
        clock.noteAsterSpoke(at: 10)
        XCTAssertEqual(clock.effectiveSeconds, 15)
        XCTAssertFalse(clock.shouldClose(now: 24.9))
        XCTAssertTrue(clock.shouldClose(now: 25))
        var short = MicWindowClock(mode: .s30, now: 0)
        short.pausedOtherAudio = true
        XCTAssertEqual(short.effectiveSeconds, 15)
    }

    func testUntilIPauseReminderEvery30Minutes() {
        var clock = MicWindowClock(mode: .untilPause, now: 0)
        XCTAssertFalse(clock.reminderDue(now: 29 * 60, everyMinutes: 30))
        XCTAssertTrue(clock.reminderDue(now: 30 * 60, everyMinutes: 30))
        XCTAssertFalse(clock.reminderDue(now: 31 * 60, everyMinutes: 30), "once per interval")
        XCTAssertTrue(clock.reminderDue(now: 60 * 60, everyMinutes: 30))
        var timed = MicWindowClock(mode: .s60, now: 0)
        XCTAssertFalse(timed.reminderDue(now: 3600, everyMinutes: 30), "timed windows close by themselves")
    }
}

final class SpecWarmClockTests: XCTestCase {
    func testWarmTimeExpiresToOff() {
        var clock = WarmClock(warm: .m2)
        XCTAssertFalse(clock.expired(now: 1000), "mic open: nothing to expire")
        clock.micClosed(at: 0)
        XCTAssertFalse(clock.expired(now: 119.9))
        XCTAssertTrue(clock.expired(now: 120))
        clock.micOpened()
        XCTAssertFalse(clock.expired(now: 1000))
    }

    func testPendingToolSuspendsTheWarmTime() {
        var clock = WarmClock(warm: .m1)
        clock.micClosed(at: 0)
        clock.toolPending = true
        XCTAssertFalse(clock.expired(now: 300), "the answer can still be spoken")
    }

    func testOptions() {
        XCTAssertEqual(WarmTime.allCases.map(\.seconds), [60, 120, 300])
        XCTAssertEqual(ExperienceSettings().warmTime, .m5, "Foundation patch F2-4 (was 2 min)")
    }
}

final class SpecAddressingPolicyTests: XCTestCase {
    func testEightSecondFollowUpWindow() {
        var p = AddressingPolicy(strict: false)
        XCTAssertFalse(p.inFollowUpWindow(now: 0), "nothing said yet")
        p.asterFinishedSpeaking(at: 100)
        XCTAssertTrue(p.inFollowUpWindow(now: 108))
        XCTAssertFalse(p.inFollowUpWindow(now: 108.1))
        XCTAssertTrue(p.lensMayReact(now: 104, transcriptSoFar: nil))
    }

    func testSideTalkQuietOutsideTheWindow() {
        var p = AddressingPolicy(strict: false)
        p.asterFinishedSpeaking(at: 0)
        XCTAssertFalse(p.lensMayReact(now: 60, transcriptSoFar: "so I told him the train was late"))
        XCTAssertTrue(p.lensMayReact(now: 60, transcriptSoFar: "Aster, what time is it?"))
    }

    func testStrictModeNeedsTheName() {
        var p = AddressingPolicy(strict: true)
        p.asterFinishedSpeaking(at: 100)
        XCTAssertFalse(p.inFollowUpWindow(now: 101), "strict: no follow-up window")
        XCTAssertFalse(p.lensMayReact(now: 101, transcriptSoFar: "and tomorrow?"))
        XCTAssertTrue(p.lensMayReact(now: 101, transcriptSoFar: "aster and tomorrow?"))
        XCTAssertFalse(AddressingPolicy.containsName("disaster recovery"), "a word containing 'aster' is not the name")
        XCTAssertTrue(AddressingPolicy.containsName("Ok Aster."))
    }
}

final class SpecVoiceCommandParserTests: XCTestCase {
    func testSection6_3Table() {
        let table: [(String, VoiceCommand)] = [
            ("stop", .stop), ("quiet", .stop), ("never mind", .stop),
            ("cancel that", .cancelTool), ("forget the search", .cancelTool),
            ("undo that", .undo),
            ("pause", .pause), ("stop listening", .pause), ("mute", .pause), ("Pause.", .pause),
            ("next", .next), ("back", .back), ("repeat", .repeatStep), ("done", .done), ("skip", .skip),
            ("what's left?", .whatsLeft), ("what's next?", .whatsNext),
            ("show that again", .showAgain), ("what was that?", .showAgain),
            ("read it to me", .readIt), ("tell me more", .readIt),
            ("hide the lens", .hideLens), ("show it", .showLens),
            ("forget this conversation", .forgetConversation),
            ("that's all", .thatsAll), ("bye", .thatsAll),
            ("end aster", .endAster),
        ]
        for (said, command) in table {
            XCTAssertEqual(VoiceCommandParser.parse(said), command, said)
        }
    }

    func testConservativeMatching() {
        for said in ["stop the car at the station", "what's the weather tomorrow", "I'll pause the film later",
                     "can you tell me more about Leeds trains and prices", "remember my locker is 214",
                     "forget that", "the next train", ""] {
            XCTAssertNil(VoiceCommandParser.parse(said), said)
        }
    }
}

final class SpecOfferBookTests: XCTestCase {
    func testCardClearsAt10sButASpokenYesCountsFor30s() {
        var book = OfferBook()
        book.open(id: "o1", fact: "Sam's flat is 4B", now: 0)
        XCTAssertFalse(book.cardShouldClear(id: "o1", now: 9.9))
        XCTAssertTrue(book.cardShouldClear(id: "o1", now: 10), "10 s of silence = No")
        XCTAssertEqual(book.acceptable(id: "o1", now: 11), "Sam's flat is 4B", "a late yes still counts")
        XCTAssertEqual(book.acceptable(id: "o1", now: 30), "Sam's flat is 4B")
        XCTAssertNil(book.acceptable(id: "o1", now: 30.1))
        XCTAssertNil(book.acceptable(id: "nope", now: 1))
    }

    func testTopicChangeAndConsume() {
        var book = OfferBook()
        book.open(id: "o1", fact: "a", now: 0)
        book.open(id: "o2", fact: "b", now: 0)
        book.consume(id: "o1")
        XCTAssertNil(book.acceptable(id: "o1", now: 1), "an offer is accepted once")
        book.topicChanged()
        XCTAssertNil(book.acceptable(id: "o2", now: 1))
    }
}

final class SpecResponseOrderingTests: XCTestCase {
    private let sent = LensToolResult(sent: true, cardId: "c_1", trimmed: [], correctedHero: nil, reason: nil)
    private let corrected = LensToolResult(sent: true, cardId: "c_2", trimmed: [], correctedHero: "£32.40", reason: nil)

    func testSection8_4Table() {
        XCTAssertEqual(ResponseOrdering.decide(responseHadAudio: true, onlyWaitForUser: false, cardResults: [sent]), .silent,
                       "the card cost no extra round trip")
        XCTAssertEqual(ResponseOrdering.decide(responseHadAudio: false, onlyWaitForUser: false, cardResults: [sent]), .create,
                       "card_only_response: the turn must be spoken")
        XCTAssertEqual(ResponseOrdering.decide(responseHadAudio: true, onlyWaitForUser: false, cardResults: [corrected]),
                       .createWithInstructions(ResponseOrdering.correctFigure))
        // Patch M2 C7: the lens-off repair only when the response had no audio (after audio it produced
        // "here's a tip card on your lens" on hardware, 8ce8e89e 02:37:02).
        XCTAssertEqual(ResponseOrdering.decide(responseHadAudio: true, onlyWaitForUser: false,
                                               cardResults: [.notSent(.userHidLens)]), .silent)
        XCTAssertEqual(ResponseOrdering.decide(responseHadAudio: false, onlyWaitForUser: false,
                                               cardResults: [.notSent(.userHidLens)]),
                       .createWithInstructions(ResponseOrdering.lensOff))
    }

    func testWaitForUserNeverCreates() {
        XCTAssertEqual(ResponseOrdering.decide(responseHadAudio: false, onlyWaitForUser: true, cardResults: []), .silent,
                       "§8.4 item 6: never followed by response.create")
    }

    func testRepairInstructionsAreTheSpecText() {
        XCTAssertEqual(ResponseOrdering.correctFigure, "Correct the figure in one short sentence: say only the corrected value.")
        // FIX_PLAN §4.3 item 2 (big round): speak the items, never talk about the lens or a failure.
        XCTAssertTrue(ResponseOrdering.lensOff.contains("Do not mention the lens"))
        XCTAssertTrue(ResponseOrdering.lensOff.contains("20 words or fewer"))
        for banned in ["error", "can't", "couldn't"] {
            XCTAssertFalse(ResponseOrdering.lensOff.lowercased().contains(banned), banned)
        }
    }

    func testLensOffToolResultSaysSpeakWithoutError() {
        for reason in [LensNotSentReason.lensOff, .thermal, .callScreen, .userHidLens] {
            let json = LensOffSpeech.notSentJSON(reason)
            guard let say = json["say"]?.stringValue else { return XCTFail("no say hint for \(reason)") }
            XCTAssertFalse(say.lowercased().contains("error"), "\(reason)")
            XCTAssertNil(json["error"], "\(reason)")
            XCTAssertEqual(json["lens"]?.stringValue, "not_sent")
        }
        XCTAssertNil(LensOffSpeech.notSentJSON(.invalid)["say"], "invalid and duplicate are unchanged")
        XCTAssertNil(LensOffSpeech.notSentJSON(.duplicate)["say"])
        XCTAssertTrue(LensOffSpeech.contextLine.contains("do not call show_card"))
    }
}

final class SpecConversationContextTests: XCTestCase {
    private func context(memory: [String] = [], lensShows: String? = nil) -> ConversationContext {
        ConversationContext(now: Date(timeIntervalSince1970: 1_790_000_000), timeZone: TimeZone(identifier: "Europe/London")!,
                            unitsLine: "Units: °C, £, km, 24 h.", nearCity: nil, lensLine: "Lens: on. Mic: glasses.",
                            lensShows: lensShows, pending: nil, memoryLines: memory, background: nil,
                            modeLine: "follow-up window open.")
    }

    /// ≈ 4 characters per token (English); conservative for the 150-token budget (§8.6).
    private func approxTokens(_ text: String) -> Int { Int((Double(text.count) / 4).rounded(.up)) }

    func testShapeAndRequiredLines() {
        let text = context().render()
        XCTAssertTrue(text.hasPrefix("## Context\n"))
        XCTAssertTrue(text.contains("Now: "))
        XCTAssertTrue(text.contains("Europe/London"))
        XCTAssertTrue(text.contains("Lens: on. Mic: glasses."))
        XCTAssertTrue(text.contains("Mode: "))
        XCTAssertFalse(text.contains("Near:"), "Near is omitted without Location")
        XCTAssertFalse(text.contains("Pending:"))
    }

    func testRenderStaysWithin150Tokens() {
        let memory = (1...12).map { "m_\($0) \"" + String(repeating: "a remembered fact ", count: 4) + "\" (saved 2026-09-24)" }
        let lens = "compare \"Trains to Leeds\" — 0) 07:40 £32 1) 09:10 £24 (pick) 2) 11:00 £29. Sent 14:02:11."
        var ctx = context(memory: memory, lensShows: lens)
        ctx.nearCity = "Manchester"
        ctx.pending = "search \"cheapest trains Leeds\" — running 18 s."
        ctx.background = String(repeating: "planning a Leeds trip Friday ", count: 10)
        let text = ctx.render()
        XCTAssertLessThanOrEqual(approxTokens(text), 150, "\(text.count) characters")
        XCTAssertTrue(text.contains("Lens: on"), "the lens line is never cut")
        XCTAssertTrue(text.contains("Now: "))
    }
}

// MARK: - Fakes

@MainActor
private final class GateTrack: CaptureTrackControl {
    private(set) var captureEnabled = false
    func setCaptureEnabled(_ enabled: Bool) { captureEnabled = enabled }
}

@MainActor
private final class GateCues: EarconPlaying {
    private(set) var played: [Earcon] = []
    func play(_ earcon: Earcon) { played.append(earcon) }
    func playFaultClose() { played.append(.micClose); played.append(.problem) }
}
