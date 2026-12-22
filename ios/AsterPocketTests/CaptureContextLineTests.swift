// Wave 2 capture C10 (docs/wave2/capture-design.md Critique M6; the build plan's C10; schedule.json's ConversationPolicy
// row): the capability line in the context block. While Add from camera and Seeing are on, and until the session pins
// capture_event (the server's own line takes over then), the block carries CaptureMessage.capabilityLine, so the live
// model never refuses the phone's own capture, keeps off look and remember for it, teaches the phrase for a paraphrase the
// parser missed and says it can't add something said in the conversation yet. It sits right after the device lines and
// OUTSIDE the 150-token budget, as the History line does: it never pushes another line out and is never dropped, and the
// change key covers it. With no line the block is byte-identical to today's (M5ContextLineTests and LeaveContextLineTests
// run unchanged). Pure; synthetic values. Nothing here is hardware-verified.

import XCTest

final class CaptureContextLineTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Fri 20 Nov 2026 18:00 in London.
    private let now = Date(timeIntervalSince1970: 1_795_197_600)
    private let device = "Weather: 12°C, light rain; dry from 16:00."
    private let urgent = "Leave: by 09:41 for 10:00 Seminar, Bush House. Mention only if asked."

    private func context(memory: [String] = ["m_1 \"Sam's flat is 4B\""], background: String? = nil,
                         schedule: String? = nil) -> ConversationContext {
        var c = ConversationContext(now: now, timeZone: london, unitsLine: "Units: °C, £, miles, 24 h.", nearCity: "London",
                                    lensLine: "Lens: on. Mic: glasses.", micLine: nil, lensShows: nil, pending: nil,
                                    memoryLines: memory, background: background, modeLine: "answer what is for you")
        c.deviceLines = [device]
        c.scheduleLine = schedule
        return c
    }

    private var line: String { CaptureMessage.capabilityLine(captureOn: true, seeingOn: true, capturePinned: false) ?? "" }

    /// Right after the device lines, once; every other line as it was. A block at the budget loses nothing to it and keeps
    /// it (it is left out of the 150-token estimate), also beside the History line and an urgent leave line, the two other
    /// lines outside the budget. The change key moves with it, so the block is sent again when it comes or goes.
    func testCapabilityLineOutsideTheBudget() throws {
        XCTAssertFalse(line.isEmpty)
        var c = context()
        let without = c.render()
        c.capabilityLines = [line]
        let with = c.render()
        let lines = with.components(separatedBy: "\n")
        let deviceAt = try XCTUnwrap(lines.firstIndex(of: device))
        XCTAssertEqual(lines.firstIndex(of: line), deviceAt + 1, "right after the device lines: \(with)")
        XCTAssertEqual(lines.filter { $0 == line }.count, 1)
        XCTAssertEqual(with.replacingOccurrences(of: "\n" + line, with: ""), without, "every other line stays exactly as it was")
        XCTAssertNotEqual(c.changeKey(), context().changeKey(), "the change key covers it")

        let full = (1...12).map { "m_\($0) \"A longer remembered note number \($0) about something\"" }
        var big = context(memory: full, background: "talked about trains", schedule: "Schedule: next 12:00-13:00 Seminar.")
        let bigWithout = big.render()
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(bigWithout), ConversationContext.tokenBudget)
        XCTAssertFalse(bigWithout.contains("m_12 "), "the budget dropped memory lines")
        big.capabilityLines = [line]
        let bigWith = big.render()
        XCTAssertTrue(bigWith.contains("\n" + line + "\n"), "never dropped: \(bigWith)")
        XCTAssertEqual(bigWith.replacingOccurrences(of: "\n" + line, with: ""), bigWithout, "it pushes nothing out")
        XCTAssertGreaterThan(ConversationContext.estimateTokens(bigWith), ConversationContext.tokenBudget, "outside the budget")

        big.historyLine = RecentHistoryLine.kept
        big.leaveLine = urgent
        big.leaveUrgent = true
        let all = big.render()
        for outside in [line, RecentHistoryLine.kept, urgent] { XCTAssertTrue(all.contains(outside), outside) }
        XCTAssertEqual(all.replacingOccurrences(of: "\n" + line, with: "").replacingOccurrences(of: "\n" + RecentHistoryLine.kept, with: "")
                          .replacingOccurrences(of: "\n" + urgent, with: ""), bigWithout, "the three together push nothing out")
        let ordered = all.components(separatedBy: "\n")
        // The responsive landing (fast-reply's order, 5f14351 and 8ae2f2b): the leave line sits with the lines the budget
        // drops, after the lens line, so an urgent one (outside the budget, at the same place) follows the capability line.
        XCTAssertGreaterThan(try XCTUnwrap(ordered.firstIndex(of: urgent)), try XCTUnwrap(ordered.firstIndex(of: line)),
                             "the urgent leave line at the leave line's place, after the capability line")
        XCTAssertGreaterThan(try XCTUnwrap(ordered.firstIndex(of: urgent)),
                             try XCTUnwrap(ordered.firstIndex(of: "Lens: on. Mic: glasses.")), "and after the lens line")
        XCTAssertEqual(ordered.firstIndex(of: line), try XCTUnwrap(ordered.firstIndex(of: device)) + 1)
    }

    /// No line (the default, Add from camera off, Seeing off, or capture_event pinned): today's block, byte for byte; an
    /// empty line is no line.
    func testNoCapabilityLineIsTodaysBlock() {
        let today = context().render()
        XCTAssertEqual(context().capabilityLines, [], "none by default")
        var empty = context()
        empty.capabilityLines = []
        XCTAssertEqual(empty.render(), today)
        empty.capabilityLines = [""]
        XCTAssertEqual(empty.render(), today, "an empty line is no line")
        XCTAssertEqual(empty.changeKey(), context().changeKey())
        for (on, seeing, pinned) in [(false, true, false), (true, false, false), (true, true, true)] {
            XCTAssertNil(CaptureMessage.capabilityLine(captureOn: on, seeingOn: seeing, capturePinned: pinned))
        }
    }
}
