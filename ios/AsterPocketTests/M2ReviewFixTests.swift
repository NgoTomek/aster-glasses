// Patch M2 review fixes (verified findings on the integrated Patch M2 tree). Pure logic only; nothing here
// is hardware-verified. The interruption bookkeeping tests live in InterruptionResumeTests.swift
// (M2ReviewInterruptionBookTests); the server hedge race tests in backend/tests/test_voice_session.py.

import XCTest

final class M2ReviewFixTests: XCTestCase {
    private var savedTable = LensWidthTable.conservative

    override func setUp() {
        super.setUp()
        savedTable = LensWidthTable.current
        LensWidthTable.current = .conservative
    }

    override func tearDown() {
        LensWidthTable.current = savedTable
        super.tearDown()
    }

    private let wall0: Double = 1_790_949_720
    private func ctx() -> LensV2Context {
        var c = LensV2Context()
        c.mode = .still
        c.now = 1000
        c.wallOffset = wall0 - 1000
        c.timeZone = TimeZone(identifier: "UTC")!
        c.uses24HourClock = true
        return c
    }

    private func texts(_ f: LV2Frame?) -> [String] {
        f?.main.flatMap { $0.blocks.compactMap { $0.line?.main.text } } ?? []
    }

    // MARK: Deliberate reconnect guard (voice "show it" must not bypass flapping / wedged / budget)

    func testDeliberateReconnectOnlyThePhonePushesThroughFlappingOrWedged() {
        XCTAssertNil(DeliberateReconnectGuard.refusal(source: .phone, flapping: true, wedged: true, lastAt: 0, now: 1))
        XCTAssertEqual(DeliberateReconnectGuard.refusal(source: .voice, flapping: true, wedged: false, lastAt: nil, now: 0),
                       "flapping")
        XCTAssertEqual(DeliberateReconnectGuard.refusal(source: .lens, flapping: false, wedged: true, lastAt: nil, now: 0),
                       "dwa_wedged")
        XCTAssertEqual(DeliberateReconnectGuard.refusal(source: .voice, flapping: false, wedged: false, lastAt: 100, now: 120),
                       "cooldown")
        XCTAssertNil(DeliberateReconnectGuard.refusal(source: .voice, flapping: false, wedged: false, lastAt: 100,
                                                      now: 100 + DeliberateReconnectGuard.cooldown))
    }

    func testOnlyTheExplicitLensOnWordingsAreDeliberate() {
        for said in ["turn the lens on", "Aster, lens on", "turn on the lens please"] {
            XCTAssertTrue(VoiceCommandParser.isExplicitLensOn(said), said)
        }
        for said in ["show it", "bring it back", "Aster, show it"] {
            XCTAssertEqual(VoiceCommandParser.parse(said), .showLens, said)
            XCTAssertFalse(VoiceCommandParser.isExplicitLensOn(said), said)
        }
    }

    // MARK: K6 input policy: release only after the app settles, never over playout

    func testPolicyRebuildWaitsForPlayout() {
        XCTAssertTrue(BackgroundMicPolicy.mayRebuildNow(remotePlayout: false, waitedSeconds: 0))
        XCTAssertFalse(BackgroundMicPolicy.mayRebuildNow(remotePlayout: true, waitedSeconds: 5))
        XCTAssertTrue(BackgroundMicPolicy.mayRebuildNow(remotePlayout: true, waitedSeconds: BackgroundMicPolicy.playoutWaitMax))
        XCTAssertGreaterThanOrEqual(BackgroundMicPolicy.releaseSettle, 3)
        XCTAssertLessThanOrEqual(BackgroundMicPolicy.releaseSettle, 5)
    }

    // MARK: Pictures: size on the longer side

    func testWideWikimediaThumbnailsPassAndTinyImagesFail() throws {
        XCTAssertNil(PictureSanity.rule(data: try XCTUnwrap(M2PictureTests.png(330, 186, pattern: .noise))), "16:9 at 330 px")
        XCTAssertNil(PictureSanity.rule(data: try XCTUnwrap(M2PictureTests.png(500, 200, pattern: .noise))), "5:2 panorama")
        XCTAssertNil(PictureSanity.rule(data: try XCTUnwrap(M2PictureTests.png(186, 330, pattern: .noise))), "portrait")
        XCTAssertEqual(PictureSanity.rule(data: try XCTUnwrap(M2PictureTests.png(120, 120, pattern: .noise))), "small")
        XCTAssertEqual(PictureSanity.rule(data: try XCTUnwrap(M2PictureTests.png(290, 200, pattern: .noise))), "small")
        XCTAssertEqual(PictureSanity.rule(data: try XCTUnwrap(M2PictureTests.png(960, 240, pattern: .noise))), "aspect")
    }

    // MARK: Lens v2 resting screen

    func testRestingHeroBeforeTheFirstAnswerIsNotAClock() {
        let listening = LensFrames.state(LensFrames.listeningRail, cls: .micTruth)
        let f = LensV2Composer.compose(listening, ctx())
        let t = texts(f)
        XCTAssertTrue(t.contains(LensV2Composer.restingInvitation))
        XCTAssertFalse(t.contains { $0.range(of: #"^\d{1,2}:\d{2}$"#, options: .regularExpression) != nil },
                       "no live clock that goes stale: \(t)")
    }

    func testOneAnswerTakesOneRowOnTheRestingScreen() {
        let listening = LensFrames.state(LensFrames.listeningRail, cls: .micTruth)
        var c = ctx()
        let answer = "Pret flat white £4.05-£4.20"
        c.recent = [LV2Recent(text: "Tokyo 14.1M people", at: Date(timeIntervalSince1970: wall0 - 120)),
                    LV2Recent(text: answer, at: Date(timeIntervalSince1970: wall0 - 60))]
        let f = LensV2Composer.compose(listening, c, kept: (answer, Date(timeIntervalSince1970: wall0 - 60)))
        XCTAssertEqual(texts(f).filter { $0 == answer }.count, 1, "hero only, not Recent nor Kept: \(texts(f))")
        XCTAssertFalse(f?.main.contains { $0.tag == "kept" } ?? true)
        if let recent = f?.main.first(where: { $0.tag == "recent" }) {
            let rows = recent.blocks.compactMap { $0.line?.main.text }
            XCTAssertFalse(rows.contains(answer))
        }
        // A different kept card still gets its row.
        let other = LensV2Composer.compose(listening, c, kept: ("Tokyo 14.1M people", Date(timeIntervalSince1970: wall0 - 120)))
        XCTAssertTrue(other?.main.contains { $0.tag == "kept" } ?? false)
    }

    // MARK: Glyphs: a ready result is not "in progress", and no globe on notes

    func testResultReadyIsACheckNotTheRunningMark() {
        XCTAssertEqual(LensFrames.resultReadyNote(topic: "Leeds trains").glyph, .checkmarkCircle)
        XCTAssertNil(PairingLensFrames.hostNote("aster.example").glyph)
        let f = LensV2Composer.compose(LensFrames.resultReady(topic: "Leeds trains"), ctx())
        let note = f?.main.first { $0.tag == "note" }?.blocks.first?.line
        XCTAssertNotEqual(note?.glyph, .triangleRight)
        XCTAssertNotEqual(note?.glyph, .globe)
    }

    // MARK: Name capture

    func testCommandsAndFillerAreNeverANameAnswer() {
        for said in ["never mind", "stop", "Never mind.", "cancel", "wait", "maybe", "bye"] {
            XCTAssertNil(ProfileCapture.capture(said, afterNameQuestion: true), said)
        }
        XCTAssertNil(ProfileCapture.capture("call me crazy, but is it going to rain", afterNameQuestion: false))
        XCTAssertNil(ProfileCapture.capture("call me maybe", afterNameQuestion: false))
        XCTAssertEqual(ProfileCapture.capture("Tom", afterNameQuestion: true)?.name, "Tom")
        XCTAssertEqual(ProfileCapture.capture("my name is Dara", afterNameQuestion: false)?.name, "Dara")
    }

    func testOnlyAWholeNameStatementReplacesASavedName() {
        let partial = ProfileCapture.Capture(name: "Sam", wholeUtterance: false)
        let whole = ProfileCapture.Capture(name: "Sam", wholeUtterance: true)
        XCTAssertFalse(ProfileCapture.mayOverwrite(partial, existing: "Dara"))
        XCTAssertTrue(ProfileCapture.mayOverwrite(whole, existing: "Dara"))
        XCTAssertTrue(ProfileCapture.mayOverwrite(partial, existing: nil))
    }

    // MARK: A cut-off lookup the wearer called off is not re-run

    func testCalledOffLookupIsNotRerun() {
        for said in ["never mind", "stop", "cancel that", "pause", "that's all", "Aster, never mind"] {
            XCTAssertFalse(DroppedToolRerun.rerunAfter(cuttingTurn: said), said)
        }
        XCTAssertTrue(DroppedToolRerun.rerunAfter(cuttingTurn: "and what about Tokyo"))
        XCTAssertTrue(DroppedToolRerun.rerunAfter(cuttingTurn: "Aster"), "a bare Aster never cancels")
        XCTAssertTrue(DroppedToolRerun.rerunAfter(cuttingTurn: nil), "no transcript in time: re-run")
    }

    // MARK: Redelivery coverage: whole tokens only

    private func result(_ value: String) -> QuickSearchResult {
        var r = QuickSearchResult(answer: value, facts: [], unsure: false, sources: [], live: false, searched: true,
                                  model: "m", serviceTier: nil, elapsedMs: 1000)
        r.fact = QuickFact(value: value, label: "x")
        return r
    }

    func testCoverageNeedsTheWholeNumber() {
        XCTAssertFalse(RedeliveryCoverage.covered(reply: "It's 14 degrees in London.", result: result("Open until 4")))
        XCTAssertTrue(RedeliveryCoverage.covered(reply: "A flat white is £4.50 there.", result: result("£4.50")))
        XCTAssertTrue(RedeliveryCoverage.covered(reply: "About 4.50 pounds.", result: result("£4.50")))
        XCTAssertFalse(RedeliveryCoverage.covered(reply: "It costs £14.50.", result: result("£4.50")))
        XCTAssertTrue(RedeliveryCoverage.covered(reply: "It's closed on Sunday.", result: result("Closed")))
        XCTAssertFalse(RedeliveryCoverage.covered(reply: "Disclosed later.", result: result("Closed")), "not inside a word")
    }

    // MARK: Record needs the name or a deliberate Talk

    func testRecordInTheFollowUpWindowNeedsTheNameOrATalk() {
        var a = AddressingPolicy(strict: false)
        a.asterFinishedSpeaking(at: 100)
        XCTAssertTrue(a.inFollowUpWindow(now: 101))
        XCTAssertFalse(a.commandAllowed(.record, addressed: true, text: "can you record this", now: 101),
                       "side talk to a companion right after Aster spoke")
        XCTAssertTrue(a.commandAllowed(.record, addressed: true, text: "Aster, record this", now: 101))
        a.wearerPressedTalk(at: 200)
        XCTAssertTrue(a.commandAllowed(.record, addressed: true, text: "start recording", now: 201), "a deliberate Talk")
        a.asterFinishedSpeaking(at: 205)
        XCTAssertFalse(a.commandAllowed(.record, addressed: true, text: "record this", now: 206))
        XCTAssertTrue(a.commandAllowed(.stopRecording, addressed: true, text: "stop recording", now: 206))
    }

    // MARK: Camera flow on a route that never allows a look

    func testCameraAskOnABlockedRouteIsSaidNotSilent() {
        var flow = CameraPermissionFlow()
        XCTAssertEqual(flow.start(question: "what am I looking at", cameraWanted: true, permission: .granted,
                                  routeAllowed: false, now: 0), .routeBlocked)
        XCTAssertEqual(flow.phase, .idle, "nothing started")
        XCTAssertEqual(flow.start(question: nil, cameraWanted: true, permission: .unknown, routeAllowed: false, now: 0),
                       .modelHandles, "the Settings button is not a wearer's ask")
        XCTAssertEqual(flow.start(question: "what is this", cameraWanted: true, permission: .unknown, routeAllowed: true,
                                  now: 0), .begin)
        XCTAssertFalse(LookProblems.forRefusal(.cameraRoute).line?.isEmpty ?? true)
        XCTAssertFalse(CameraPermissionFlow.renewFailedLine.isEmpty)
    }
}
