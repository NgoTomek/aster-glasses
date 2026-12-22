// Glasses-only pairing: the pure flow and the lens frames (BIG_ROUND_PLAN D4, §5 G). Owner: G.

import XCTest

final class GlassesOnlyPairingTests: XCTestCase {
    private let code = "482913"
    private let attempt = "a1b2c3d4"
    private let host = "aster.example"

    /// A flow showing the code on the lens at t = 100 with 60 s left.
    private func codeOnLens() -> PairingFlow {
        var f = PairingFlow()
        XCTAssertEqual(f.handle(.begin), [])
        XCTAssertEqual(f.handle(.started(code: code, attempt: attempt, expiresIn: 60, now: 100)), [.show(.code)])
        return f
    }

    private func approveOnLens() -> PairingFlow {
        var f = codeOnLens()
        XCTAssertEqual(f.handle(.poll(.awaitingApproval(assistant: true, expiresIn: 50), now: 110)), [.show(.approve)])
        return f
    }

    private var approveId: String { PairingLensFrames.approveFrameId(attempt: attempt) }
    private var codeId: String { PairingLensFrames.codeFrameId(attempt: attempt) }

    // MARK: Happy path

    func testCodeThenApproveThenPaired() {
        var f = codeOnLens()
        XCTAssertEqual(f.view(now: 100), .starting, "no 'lens didn't show' before the send result")
        XCTAssertEqual(f.handle(.lensSent(frameId: codeId, ok: true)), [])
        XCTAssertEqual(f.view(now: 110), .showingCode(expiresIn: 50, lensShown: true))
        XCTAssertEqual(f.handle(.poll(.waiting(expiresIn: 45), now: 112)), [])
        XCTAssertEqual(f.handle(.poll(.awaitingApproval(assistant: true, expiresIn: 40), now: 115)), [.show(.approve)])
        XCTAssertEqual(f.expectedFrameId, approveId)
        XCTAssertEqual(f.view(now: 115), .awaitingApproval(assistant: true, expiresIn: 40, lensShown: true))
        XCTAssertEqual(f.handle(.lensTap(.approve, frameId: approveId, now: 120)), [.approve(true)])
        XCTAssertEqual(f.phase, .approving)
        XCTAssertNil(f.expectedFrameId)
        XCTAssertEqual(f.handle(.approveResult(.paired)), [.clearLens])
        XCTAssertEqual(f.phase, .paired)
        XCTAssertNil(f.code, "the code is forgotten once pairing ends")
    }

    func testDeclineSendsApproveFalseAndFailsAsDeclined() {
        var f = approveOnLens()
        XCTAssertEqual(f.handle(.lensTap(.decline, frameId: approveId, now: 120)), [.approve(false)])
        XCTAssertEqual(f.handle(.approveResult(.rejected)), [.clearLens])
        XCTAssertEqual(f.phase, .failed(code: PairingFlow.declinedCode))
    }

    // MARK: Taps

    func testApproveIsSentExactlyOnce() {
        var f = approveOnLens()
        XCTAssertEqual(f.handle(.lensTap(.approve, frameId: approveId, now: 120)), [.approve(true)])
        XCTAssertEqual(f.handle(.lensTap(.approve, frameId: approveId, now: 121)), [])
        XCTAssertEqual(f.handle(.lensTap(.decline, frameId: approveId, now: 121)), [])
        XCTAssertEqual(f.handle(.lensAttached), [], "no re-show once answered")
    }

    func testApproveFromAStaleFrameIdIsIgnored() {
        var f = approveOnLens()
        let older = PairingLensFrames.approveFrameId(attempt: "00000000")
        XCTAssertEqual(f.handle(.lensTap(.approve, frameId: older, now: 120)), [])
        XCTAssertEqual(f.handle(.lensTap(.approve, frameId: codeId, now: 120)), [], "the code frame has no Approve")
        XCTAssertEqual(f.handle(.lensTap(.approve, frameId: "pairing:" + code, now: 120)), [])
        XCTAssertEqual(f.handle(.lensTap(.done, frameId: approveId, now: 120)), [], "only Approve / Decline count")
        if case .approveOnLens = f.phase {} else { XCTFail("still waiting: \(f)") }
    }

    func testApproveBeforeTheClaimIsIgnored() {
        var f = codeOnLens()
        XCTAssertEqual(f.handle(.lensTap(.approve, frameId: approveId, now: 101)), [])
        if case .codeOnLens = f.phase {} else { XCTFail("\(f)") }
    }

    func testApproveAfterExpiryFailsInsteadOfApproving() {
        var f = approveOnLens()   // expires at 160
        XCTAssertEqual(f.handle(.lensTap(.approve, frameId: approveId, now: 161)), [.clearLens])
        XCTAssertEqual(f.phase, .failed(code: PairingFlow.expiredCode))
    }

    // MARK: Expiry

    func testClockExpiryClearsTheLens() {
        var f = codeOnLens()
        XCTAssertEqual(f.handle(.tick(now: 159)), [])
        XCTAssertEqual(f.handle(.tick(now: 160)), [.clearLens])
        XCTAssertEqual(f.phase, .failed(code: "pairing_expired"))
        XCTAssertEqual(f.view(now: 170), .failed(code: "pairing_expired"))
    }

    func testPollExpiryClearsTheLensInBothStages() {
        var a = codeOnLens()
        XCTAssertEqual(a.handle(.poll(.waiting(expiresIn: 0), now: 120)), [.clearLens])
        XCTAssertEqual(a.phase, .failed(code: "pairing_expired"))
        var b = approveOnLens()
        XCTAssertEqual(b.handle(.poll(.awaitingApproval(assistant: true, expiresIn: 0), now: 130)), [.clearLens])
        XCTAssertEqual(b.phase, .failed(code: "pairing_expired"))
        var c = approveOnLens()
        XCTAssertEqual(c.handle(.tick(now: 160)), [.clearLens], "a shown-and-unanswered approve frame expires with the code")
    }

    // MARK: Lens attach / send results

    func testLensReattachReshowsTheCurrentFrame() {
        var f = codeOnLens()
        XCTAssertEqual(f.handle(.lensAttached), [.show(.code)])
        _ = f.handle(.poll(.awaitingApproval(assistant: false, expiresIn: 30), now: 110))
        XCTAssertEqual(f.handle(.lensAttached), [.show(.approve)])
        var idle = PairingFlow()
        XCTAssertEqual(idle.handle(.lensAttached), [])
    }

    func testLensDidNotShowTheCode() {
        var f = codeOnLens()
        XCTAssertEqual(f.handle(.lensSent(frameId: codeId, ok: false)), [])
        XCTAssertEqual(f.view(now: 100), .showingCode(expiresIn: 60, lensShown: false))
        // A send result for another frame id never changes the verdict.
        _ = f.handle(.lensSent(frameId: PairingLensFrames.codeFrameId(attempt: "ffffffff"), ok: true))
        XCTAssertEqual(f.lensShown, false)
        // Show code again succeeds.
        XCTAssertEqual(f.handle(.lensAttached), [.show(.code)])
        _ = f.handle(.lensSent(frameId: codeId, ok: true))
        XCTAssertEqual(f.view(now: 100), .showingCode(expiresIn: 60, lensShown: true))
    }

    func testApproveFrameNotShownIsVisible() {
        var f = approveOnLens()
        _ = f.handle(.lensSent(frameId: approveId, ok: false))
        XCTAssertEqual(f.view(now: 110), .awaitingApproval(assistant: true, expiresIn: 50, lensShown: false))
    }

    // MARK: Start, poll, cancel

    func testStartFailureAndCancelledStart() {
        var f = PairingFlow()
        _ = f.handle(.begin)
        XCTAssertEqual(f.handle(.startFailed(code: "transport")), [.clearLens])
        XCTAssertEqual(f.phase, .failed(code: "transport"))
        var g = PairingFlow()
        _ = g.handle(.begin)
        XCTAssertEqual(g.handle(.cancel), [.clearLens])
        XCTAssertEqual(g.handle(.started(code: code, attempt: attempt, expiresIn: 60, now: 0)), [], "a late start result is dropped")
        XCTAssertEqual(g.phase, .idle)
        XCTAssertNil(g.code)
    }

    func testBeginWhileInProgressIsIgnored() {
        var f = codeOnLens()
        XCTAssertEqual(f.handle(.begin), [])
        if case .codeOnLens = f.phase {} else { XCTFail("\(f)") }
    }

    func testPairedByPollAndRejectedByPoll() {
        var f = approveOnLens()
        XCTAssertEqual(f.handle(.poll(.paired, now: 120)), [.clearLens])
        XCTAssertEqual(f.phase, .paired)
        var g = codeOnLens()
        XCTAssertEqual(g.handle(.poll(.rejected, now: 120)), [.clearLens])
        XCTAssertEqual(g.phase, .failed(code: PairingFlow.rejectedCode))
        var h = codeOnLens()
        XCTAssertEqual(h.handle(.pollFailed(code: "transport")), [.clearLens])
        XCTAssertEqual(h.phase, .failed(code: "transport"))
    }

    func testCancelClearsTheLensAndForgetsTheCode() {
        var f = approveOnLens()
        XCTAssertEqual(f.handle(.cancel), [.clearLens])
        XCTAssertEqual(f.phase, .idle)
        XCTAssertNil(f.code)
        XCTAssertNil(f.expectedFrameId)
        XCTAssertEqual(f.handle(.approveResult(.paired)), [], "a late answer after cancel is ignored")
    }

    func testFailureCopyNeverContainsTheCodeAndNamesTheGlasses() {
        for c in ["pairing_expired", "declined", "rejected", "keychain", "transport", "pair_again", "other"] {
            let m = PairingFlow.failureMessage(code: c)
            XCTAssertFalse(m.isEmpty)
            XCTAssertFalse(m.contains(code))
            XCTAssertFalse(m.contains("24"), "no 24 h claims (D5)")
        }
    }

    func testDescriptionIsRedacted() {
        let f = approveOnLens()
        XCTAssertFalse(String(describing: f).contains(code))
        XCTAssertFalse(String(reflecting: f).contains(code))
        var dumped = ""
        dump(f, to: &dumped)
        XCTAssertFalse(dumped.contains(code))
    }

    // MARK: Lens frames

    func testFrameIdsNeverCarryTheCode() {
        let codeFrame = PairingLensFrames.codeFrame(code: code, host: host, attempt: attempt)
        let approveFrame = PairingLensFrames.approveFrame(code: code, attempt: attempt)
        for frame in [codeFrame, approveFrame] {
            XCTAssertFalse(frame.id.contains(code), "frame ids are logged")
            XCTAssertTrue(frame.id.hasPrefix(PairingLensFrames.idPrefix))
            XCTAssertTrue(PairingLensFrames.isPairingFrameId(frame.id))
            XCTAssertNil(frame.rail, "setup frame outside any conversation")
        }
        XCTAssertNotEqual(codeFrame.id, approveFrame.id)
        XCTAssertEqual(PairingLensFrames.idPrefix, "pairing:")
        let a = PairingLensFrames.newAttempt(), b = PairingLensFrames.newAttempt()
        XCTAssertEqual(a.count, 8)
        XCTAssertNotEqual(a, b)
    }

    func testCodeFrameCarriesTheCodeAndTheHost() {
        let frame = PairingLensFrames.codeFrame(code: code, host: host, attempt: attempt)
        XCTAssertEqual(frame.content, .pairingCode(code))
        XCTAssertEqual(frame.note?.text, host)
        XCTAssertNil(frame.note?.glyph, "Patch M2 review (V5): no globe on the lens")
        XCTAssertEqual(frame.buttonCount, 0)
        XCTAssertEqual(PairingLensFrames.hostNote("www.Example.com").text, "example.com")
        XCTAssertEqual(PairingLensFrames.hostNote(String(repeating: "a", count: 40) + ".app").text,
                       PairingLensFrames.Copy.hostTooLong, "a host is never cut")
    }

    func testApproveFrameHasApproveAndDecline() {
        let frame = PairingLensFrames.approveFrame(code: code, attempt: attempt)
        XCTAssertEqual(frame.content, .pairingApprove(code: code))
        XCTAssertEqual(frame.buttonCount, 2)
        XCTAssertEqual(frame.kindName, "pairing_approve")
    }

    func testLensCopyFitsTheBudgets() {
        XCTAssertLessThanOrEqual(PairingLensFrames.Copy.codeHeader.count, LensBudget.meta)
        XCTAssertLessThanOrEqual(PairingLensFrames.Copy.approveHeader.count, LensBudget.meta)
        XCTAssertLessThanOrEqual(PairingLensFrames.Copy.codeHint.count, LensBudget.line)
        XCTAssertLessThanOrEqual(PairingLensFrames.Copy.approveHint.count, LensBudget.line)
        XCTAssertLessThanOrEqual(PairingLensFrames.Copy.hostTooLong.count, LensBudget.meta)
        XCTAssertLessThanOrEqual(host.count, LensBudget.meta)
    }

    func testFlowFrameIdsMatchTheFrames() {
        var f = codeOnLens()
        XCTAssertEqual(f.expectedFrameId, PairingLensFrames.codeFrame(code: code, host: host, attempt: attempt).id)
        _ = f.handle(.poll(.awaitingApproval(assistant: true, expiresIn: 30), now: 110))
        XCTAssertEqual(f.expectedFrameId, PairingLensFrames.approveFrame(code: code, attempt: attempt).id)
    }
}
