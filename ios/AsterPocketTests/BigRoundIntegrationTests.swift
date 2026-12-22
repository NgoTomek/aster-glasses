// Coordinator integration of the big round (B, R, V, G, U): the seams wired at integration.
// Hostless: pure files only. Nothing here is hardware-verified.

import XCTest

final class BigRoundIntegrationTests: XCTestCase {
    // MARK: LensToolResult (R: voice continues when the lens drops; V: shown_as_text)

    func testNotSentCarriesTheSayHintAndNoErrorKey() {
        let json = LensToolResult.notSent(.lensOff).json
        XCTAssertEqual(json, LensOffSpeech.notSentJSON(.lensOff))
        XCTAssertEqual(json["lens"]?.stringValue, "not_sent")
        XCTAssertEqual(json["reason"]?.stringValue, "lens_off")
        XCTAssertNotNil(json["say"]?.stringValue)
        XCTAssertNil(json["error"])
    }

    func testNotSentInvalidHasNoSayHint() {
        let json = LensToolResult.notSent(.invalid).json
        XCTAssertNil(json["say"])
        XCTAssertEqual(json["reason"]?.stringValue, "invalid")
    }

    func testShownAsTextOnlyWhenSentAndSet() {
        var r = LensToolResult(sent: true, cardId: "c1", trimmed: [], correctedHero: nil, reason: nil)
        XCTAssertNil(r.json["shown_as_text"])
        r.shownAsText = true
        XCTAssertEqual(r.json["shown_as_text"], .bool(true))
        XCTAssertEqual(r.json["lens"]?.stringValue, "sent")
        var n = LensToolResult.notSent(.lensOff)
        n.shownAsText = true
        XCTAssertNil(n.json["shown_as_text"])
    }

    // MARK: Status line on the lens (V request 1)

    private func snapshot(_ voice: VoiceState, status: TaskStatusLine?, card: LensCardSlot? = nil) -> LensStateSnapshot {
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = voice
        s.voice.taskStatus = status
        s.card = card
        s.now = 1
        return s
    }

    private let running = TaskStatusLine(id: "c1", kind: .search, phase: .running, topic: "trains", startedAt: 0, endedAt: nil)

    func testStatusLineShowsOnRailOnlyFrames() {
        let expected = LensFrames.taskStatusNote(running, now: 1)
        XCTAssertNotNil(expected)
        for v: VoiceState in [.listening, .connecting, .standby] {
            XCTAssertEqual(LensFrameDeriver.frame(for: snapshot(v, status: running))?.note, expected, "\(v)")
        }
    }

    func testStatusLineNeverOnACardAndNeverReplacesMicTruthNotes() {
        let card = LensCardSlot(card: LensFrames.working(id: "card:1", text: "Checking trains"), sentAt: 0, pinned: false)
        let onCard = LensFrameDeriver.frame(for: snapshot(.listening, status: running, card: card))
        XCTAssertNotEqual(onCard?.note, LensFrames.taskStatusNote(running, now: 1))
        let paused = LensFrameDeriver.frame(for: snapshot(.paused(.userPinch), status: running))
        XCTAssertEqual(paused?.note, LensFrames.pausedNote)
    }

    func testResumedChipKeepsPriorityOverTheStatusLine() {
        var s = snapshot(.listening, status: running)
        s.voice.resumedTopic = "trains"
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.note, LensFrames.resumedChip(topic: "trains"))
    }

    func testFinishedStatusLineLeavesTheLensAfterItsLinger() {
        let done = TaskStatusLine(id: "c1", kind: .search, phase: .done, topic: "trains", startedAt: 0, endedAt: 0)
        var s = snapshot(.listening, status: done)
        s.now = TaskStatusCopy.terminalLinger + 1
        XCTAssertNil(LensFrameDeriver.frame(for: s)?.note)
    }

    // MARK: Home: Reconnect lens feedback (R -> U)

    private func home(_ edit: (inout NowInput) -> Void) -> HomePresentation {
        var i = NowInput(voice: .listening)
        i.glassesConnected = true
        i.lens = .lost(.lensOff)
        i.lensCause = .reconnectPaused
        edit(&i)
        return HomePresentation.make(i)
    }

    func testReconnectRefusalShowsUnderTheLensLine() {
        let p = home { $0.lensReconnectRefusal = "Aster is talking. Try again when it stops." }
        XCTAssertEqual(p.notes.first?.id, "lens_reconnect")
        XCTAssertEqual(p.notes.first?.text, "Aster is talking. Try again when it stops.")
        XCTAssertEqual(home { $0.lensReconnecting = true }.notes.first?.text, "Reconnecting lens\u{2026}")
        XCTAssertFalse(home { _ in }.notes.contains { $0.id == "lens_reconnect" })
    }

    func testReconnectRefusalIsNotShownUnderAnUnrelatedLensLine() {
        let p = home { $0.lens = .hidden; $0.lensCause = nil; $0.lensReconnectRefusal = "Refused" }
        XCTAssertFalse(p.notes.contains { $0.id == "lens_reconnect" })
    }

    // MARK: Pairing (G -> U): the approve frame did not reach the lens

    func testApproveMissedSaysTheLensDidNotShowApprove() {
        let p = PairingCopy.page(.approveMissed(expiresIn: 30), host: "example.web.app")
        XCTAssertEqual(p.message, PairingCopy.approveMissed)
        XCTAssertEqual(p.primary, .showCodeAgain)
        XCTAssertTrue(p.steps.isEmpty, "the code is never repeated on the phone")
    }

    func testPairingFramesAreNeverMirroredOnThePhone() {
        // The phone mirror check lives in LensController (app target); the content kinds it keys on:
        XCTAssertEqual(LensContent.pairingCode("123456").kindName, "pairing")
        XCTAssertEqual(LensContent.pairingApprove(code: "123456").kindName, "pairing_approve")
    }

    // MARK: Glasses only

    func testNoConversationRouteIsThePhoneMic() {
        XCTAssertFalse(GlassesOnlyRoute.isConversationRoute("C4"))
        for mic in ["glasses", "phone", "earbuds", "other"] {
            XCTAssertNotEqual(GlassesOnlyRoute.config(forPreferredMic: mic), "C4")
        }
    }
}
