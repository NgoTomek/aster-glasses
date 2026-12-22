// IdleStartPolicy: lens pinch-to-start while the app runs (docs/BUILD_B_PLAN.md §2.3 G5). Owner: G.
// Pure logic only; battery and display behaviour of holding the frame are [HW H12, H13].

import XCTest

final class IdleStartPolicyTests: XCTestCase {
    private func ready() -> IdleStartInputs {
        var i = IdleStartInputs()
        i.flagOn = true
        i.lensAttached = true
        i.sessionStarted = true
        i.don = "donned"
        i.hinge = "open"
        i.thermal = "nominal"
        i.battery = 80
        return i
    }

    func testWantedOnlyWhenEverythingAllows() {
        XCTAssertEqual(IdleStartPolicy.wanted(ready()).wanted, true)
        var i = ready(); i.flagOn = false
        XCTAssertEqual(IdleStartPolicy.wanted(i).reason, "flag_off")
        i = ready(); i.conversationLive = true
        XCTAssertEqual(IdleStartPolicy.wanted(i).reason, "conversation")
        i = ready(); i.sessionStarted = false
        XCTAssertEqual(IdleStartPolicy.wanted(i).reason, "no_session", "never creates a device session")
        i = ready(); i.lensAttached = false
        XCTAssertEqual(IdleStartPolicy.wanted(i).reason, "no_lens")
        i = ready(); i.lensHidden = true
        XCTAssertEqual(IdleStartPolicy.wanted(i).reason, "lens_hidden")
        i = ready(); i.otherFrameUp = true
        XCTAssertEqual(IdleStartPolicy.wanted(i).reason, "phone_frame", "never covers a pairing code")
        i = ready(); i.hinge = "closed"
        XCTAssertEqual(IdleStartPolicy.wanted(i).reason, "folded")
        i = ready(); i.don = "doffed"
        XCTAssertEqual(IdleStartPolicy.wanted(i).reason, "doffed")
        i = ready(); i.thermal = "critical"
        XCTAssertEqual(IdleStartPolicy.wanted(i).reason, "thermal")
        i = ready(); i.battery = 19
        XCTAssertEqual(IdleStartPolicy.wanted(i).reason, "battery")
    }

    func testUnknownWearNeverGates() {
        var i = ready()
        i.don = "unknown"; i.hinge = "unknown"; i.thermal = "unknown"; i.battery = nil
        XCTAssertTrue(IdleStartPolicy.wanted(i).wanted)
    }

    func testDisplayStartBudgetSlides() {
        var p = IdleStartPolicy()
        for t in [0.0, 10, 20, 30] {
            XCTAssertTrue(p.mayStart(now: t))
            p.noteStart(now: t)
        }
        XCTAssertFalse(p.mayStart(now: 100), "4 starts per 10 min")
        XCTAssertTrue(p.mayStart(now: 601), "the window slides")
    }

    func testFrameIsMicOffWithTalkOnly() {
        let f = IdleStartPolicy.frame()
        XCTAssertEqual(f.id, IdleStartPolicy.frameId)
        XCTAssertEqual(f.rail?.word, .micOff, "the mic IS off")
        XCTAssertEqual(f.rail?.primary, .talk)
        XCTAssertNil(f.rail?.secondary)
        XCTAssertNil(f.content)
        XCTAssertLessThanOrEqual(f.note?.text.count ?? 0, 34)
        XCTAssertFalse(f.id.hasPrefix("nonce:") || f.id.hasPrefix("selftest:") || PairingLensFrames.isPairingFrameId(f.id),
                       "its Talk is not swallowed by the setup / pairing tap handlers")
    }

    // MARK: S1023 fix lens-glasses#0 (review section 5): the wearer's dismiss of the idle frame is sticky

    /// Between two of AppModel's readings, only a don, an unfold, a device session that started or the lens attaching
    /// ends the dismiss (link back and the wearer's Talk come in through their own calls). The conversation's end, a doff,
    /// a fold, thermal, battery, the flag, Hide and a phone frame never do.
    func testOnlyADonUnfoldSessionStartOrLensAttachEndsADismiss() {
        let r = ready()
        XCTAssertNil(IdleStartPolicy.dismissEndingEdge(from: nil, to: r), "the first reading is no edge")
        XCTAssertNil(IdleStartPolicy.dismissEndingEdge(from: r, to: r))
        var doffed = r; doffed.don = "doffed"
        XCTAssertEqual(IdleStartPolicy.dismissEndingEdge(from: doffed, to: r), "don")
        var folded = r; folded.hinge = "closed"
        XCTAssertEqual(IdleStartPolicy.dismissEndingEdge(from: folded, to: r), "unfold")
        var noSession = r; noSession.sessionStarted = false
        XCTAssertEqual(IdleStartPolicy.dismissEndingEdge(from: noSession, to: r), "session_started")
        var noLens = r; noLens.lensAttached = false
        XCTAssertEqual(IdleStartPolicy.dismissEndingEdge(from: noLens, to: r), "lens_attached")
        var live = r; live.conversationLive = true
        XCTAssertNil(IdleStartPolicy.dismissEndingEdge(from: live, to: r), "the conversation's end never ends it")
        XCTAssertNil(IdleStartPolicy.dismissEndingEdge(from: r, to: doffed))
        XCTAssertNil(IdleStartPolicy.dismissEndingEdge(from: r, to: folded))
        XCTAssertNil(IdleStartPolicy.dismissEndingEdge(from: r, to: noSession))
        XCTAssertNil(IdleStartPolicy.dismissEndingEdge(from: r, to: noLens))
        var unknown = r; unknown.don = "unknown"; unknown.hinge = "unknown"
        XCTAssertNil(IdleStartPolicy.dismissEndingEdge(from: unknown, to: r), "a first wear report is not a don")
        var other = r
        other.thermal = "critical"; other.battery = 10; other.flagOn = false; other.lensHidden = true; other.otherFrameUp = true
        XCTAssertNil(IdleStartPolicy.dismissEndingEdge(from: other, to: r))
        XCTAssertNil(IdleStartPolicy.dismissEndingEdge(from: r, to: other))
    }

    private func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    /// The text from `marker` up to the next line that closes a block at `indent`.
    private func body(_ marker: String, in text: String, indent: String = "    ") throws -> String {
        let start = try XCTUnwrap(text.range(of: marker), "missing \(marker)")
        let rest = text[start.lowerBound...]
        let end = rest.range(of: "\n" + indent + "}\n")?.upperBound ?? rest.endIndex
        return String(rest[..<end])
    }

    /// AppModel's wiring (source pins: AppModel is not built into the unit tests): every idle-start reading reaches the
    /// lens before the decision (the don / unfold / session start / lens attach edges), and the link coming back ends
    /// the dismiss and re-decides.
    func testAppModelFeedsTheDismissEdgesToTheLens() throws {
        let model = try source("AsterPocket/App/AppModel.swift")
        let refresh = try body("func refreshIdleStart(reason: String", in: model)
        let note = try XCTUnwrap(refresh.range(of: "lensController.noteIdleStartInputs(i)"), "every reading reaches the lens")
        let decide = try XCTUnwrap(refresh.range(of: "IdleStartPolicy.wanted(i)"))
        XCTAssertLessThan(note.lowerBound, decide.lowerBound, "the edge clears the dismiss before the decision")
        let link = try body("glasses.onLinkConnected = {", in: model, indent: "        ")
        XCTAssertTrue(link.contains("lensController.clearIdleDismiss(reason: \"link_back\")"), link)
        XCTAssertTrue(link.contains("refreshIdleStart(reason: \"link_back\")"), link)
    }
}
