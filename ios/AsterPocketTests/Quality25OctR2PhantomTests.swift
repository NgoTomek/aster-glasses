// s1025 r2 (item 1): the phantom speech_stopped after the mic reopened, and a reply that repeats a stale phone line.
// Event order and gaps from boot 7f97f8c2's probe log (11:53:30-11:54:13); no ids or words from any log. Synthetic
// lines only. Nothing here is hardware-verified.

import XCTest

final class Quality25OctR2PhantomTests: XCTestCase {
    // MARK: ServerSpeechWindow

    /// 7f97f8c2: a segment opened at 11:53:30.547 never stopped before the mic closed (11:53:33.179); after the reopen
    /// (11:54:11.130) the server's speech_stopped came with no speech_started in the new window.
    func testASpeechStoppedWithItsStartBeforeTheCloseIsAPhantom() {
        var w = ServerSpeechWindow()
        w.gateOpened()
        w.speechStarted(gateOpen: true)
        w.gateClosed()
        w.gateOpened()
        XCTAssertTrue(w.speechStopped(gateOpen: true))
    }

    /// One phantom per close: the stale segment is used up.
    func testOnlyOnePhantomPerClose() {
        var w = ServerSpeechWindow()
        w.gateOpened()
        w.speechStarted(gateOpen: true)
        w.gateClosed()
        w.gateOpened()
        XCTAssertTrue(w.speechStopped(gateOpen: true))
        XCTAssertFalse(w.speechStopped(gateOpen: true))
    }

    /// Ordinary turns are never phantoms: a start in the window, a closed segment at the close, or a closed gate.
    func testOrdinaryTurnsAreNeverPhantoms() {
        var inWindow = ServerSpeechWindow()
        inWindow.gateOpened()
        inWindow.speechStarted(gateOpen: true)
        inWindow.gateClosed()
        inWindow.gateOpened()
        inWindow.speechStarted(gateOpen: true)
        XCTAssertFalse(inWindow.speechStopped(gateOpen: true), "its own start came in this window")

        var closedSegment = ServerSpeechWindow()
        closedSegment.gateOpened()
        closedSegment.speechStarted(gateOpen: true)
        XCTAssertFalse(closedSegment.speechStopped(gateOpen: true))
        closedSegment.gateClosed()
        closedSegment.gateOpened()
        XCTAssertFalse(closedSegment.speechStopped(gateOpen: true), "no segment was open at the close")

        var closedGate = ServerSpeechWindow()
        closedGate.gateOpened()
        closedGate.speechStarted(gateOpen: true)
        closedGate.gateClosed()
        XCTAssertFalse(closedGate.speechStopped(gateOpen: false), "the mic is closed: the controller ignores it anyway")
    }

    /// S1034 (27 Oct finding 2): a speech_stopped while the wearer's own pause holds the mic closed, for a segment open
    /// at the close, is a phantom (the pause cleared its audio). Once per close; never without the wearer's pause.
    func testAStopWhileTheWearersPauseHoldsIsAPhantom() {
        var w = ServerSpeechWindow()
        w.gateOpened()
        w.speechStarted(gateOpen: true)
        w.gateClosed()
        XCTAssertTrue(w.speechStopped(gateOpen: false, wearerPaused: true))
        XCTAssertFalse(w.speechStopped(gateOpen: false, wearerPaused: true), "one phantom per close")
        w.gateOpened()
        XCTAssertFalse(w.speechStopped(gateOpen: true), "the close's phantom is used up")

        var notOpen = ServerSpeechWindow()
        notOpen.gateOpened()
        notOpen.speechStarted(gateOpen: true)
        _ = notOpen.speechStopped(gateOpen: true)
        notOpen.gateClosed()
        XCTAssertFalse(notOpen.speechStopped(gateOpen: false, wearerPaused: true), "no segment was open at the close")

        var routeLost = ServerSpeechWindow()
        routeLost.gateOpened()
        routeLost.speechStarted(gateOpen: true)
        routeLost.gateClosed()
        XCTAssertFalse(routeLost.speechStopped(gateOpen: false, wearerPaused: false), "not the wearer's pause")
    }

    /// The response after a phantom is cancelled unless the server committed audio first (the wearer may have spoken
    /// across the reopen), and only when it follows the phantom closely.
    func testThePhantomsResponseIsCancelledUnlessAudioWasCommitted() {
        XCTAssertTrue(ServerSpeechWindow.cancelsResponse(stoppedAt: 10, committed: false, now: 10.005), "25 Oct: 5 ms later")
        XCTAssertFalse(ServerSpeechWindow.cancelsResponse(stoppedAt: 10, committed: true, now: 10.01))
        XCTAssertFalse(ServerSpeechWindow.cancelsResponse(stoppedAt: 10, committed: false, now: 14))
    }

    // MARK: A reply that repeats a phone line

    func testAReplyThatSaysTheLensLineAgainRepeatsIt() {
        let line = "Lens is off for now; I'll keep talking."
        XCTAssertTrue(ScriptedLineGuard.repeats(line: line, spoken: "Lens is off for now; I'll keep talking."))
        XCTAssertTrue(ScriptedLineGuard.repeats(line: line, spoken: "The lens is off for now, I'll keep talking. "))
        XCTAssertTrue(ScriptedLineGuard.repeats(line: "I lost the mic.", spoken: "I lost the mic. "))
    }

    /// Too few words to judge, a reply that only mentions the lens, or a different answer: never a repeat.
    func testOtherRepliesAreNotRepeats() {
        let line = "Lens is off for now; I'll keep talking."
        XCTAssertFalse(ScriptedLineGuard.repeats(line: line, spoken: "Lens is off"), "too few words")
        XCTAssertFalse(ScriptedLineGuard.repeats(line: line, spoken: "The lens shows the weather for this afternoon. "))
        XCTAssertFalse(ScriptedLineGuard.repeats(line: line, spoken: "Sure, I'll keep an eye on the kettle for now. "))
        XCTAssertFalse(ScriptedLineGuard.repeats(line: "I lost the mic.", spoken: "I lost the "), "a short line is said whole")
    }
}
