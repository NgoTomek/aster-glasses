// Patch M5 P3 (docs/memory-import-m5/BUILD_PLAN.md, owner R): T12. The Schedule context line (<= 30 tokens, at most two
// occurrences, hedge words), its place (after "Near:"; since the fast-reply fix-up after the lines the budget never
// drops), the drop order background -> schedule -> memory lines -> lens
// shows at 150 tokens, and the change key holding the line text. Synthetic text only. Nothing here is hardware-verified.

import XCTest

final class M5ContextLineTests: XCTestCase {
    private let london = M5Scenarios.london
    private func at(_ s: String) -> Date { M5Scenarios.instant(s)! }

    private func line(_ now: String, notes: [ScheduleNote] = [], sets: [String] = ["v1"]) throws -> String? {
        let snap = try M5Scenarios.snapshot(sets, in: try M5Scenarios.root())
        return UpcomingPlan.contextLine(snapshot: snap, calendar: [], notes: notes, now: at(now), zone: london)
    }

    func testLineNamesNowAndNextWithinThirtyTokens() throws {
        // Wednesday 11:40, in Machine Learning (11:00-13:00); next is Thursday's seminar.
        let l = try XCTUnwrap(try line("2026-10-07T11:40:00+01:00"))
        XCTAssertTrue(l.hasPrefix("Schedule: now Machine Learning till 13:00"), l)
        XCTAssertTrue(l.contains("next Thu 12:00"), l)
        XCTAssertTrue(l.contains("Discrete Mathematics Seminar"), l)
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(l), ScheduleContextLine.maxTokens, l)
        // Thursday 11:20: nothing running; next today has no day word.
        let n = try XCTUnwrap(try line("2026-10-08T11:20:00+01:00"))
        XCTAssertTrue(n.hasPrefix("Schedule: next 12:00-13:00 Discrete Mathematics Seminar"), n)
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(n), ScheduleContextLine.maxTokens, n)
        // After the term: no line.
        XCTAssertNil(try line("2026-12-14T09:00:00+00:00"))
    }

    func testHedgedEntriesCarryTheirWords() throws {
        let root = try M5Scenarios.root()
        let set = try M5Scenarios.set("v1", in: root).0
        let note = ScheduleNote(id: UUID(), text: "My seminar moved to 1.12", createdAt: set.updatedAt.addingTimeInterval(86_400))
        let room = try XCTUnwrap(try line("2026-10-08T11:20:00+01:00", notes: [note]))
        XCTAssertTrue(room.contains("1.12"), room)
        XCTAssertTrue(room.hasSuffix("(room may have changed)."), room)
        let unclear = try XCTUnwrap(try line("2026-10-05T08:00:00+01:00", sets: ["tt_gridlines_only"]))
        XCTAssertTrue(unclear.hasSuffix("(time unclear)."), unclear)
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(unclear), ScheduleContextLine.maxTokens, unclear)
    }

    func testAMaskIsApplied() throws {
        let snap = try M5Scenarios.snapshot(["v1"], in: try M5Scenarios.root())
        let l = UpcomingPlan.contextLine(snapshot: snap, calendar: [], notes: [], now: at("2026-10-08T11:20:00+01:00"), zone: london,
                                         mask: { $0.replacingOccurrences(of: "Mercer", with: "[sealed]") })
        XCTAssertFalse(l?.contains("Mercer") ?? true)
    }

    // MARK: T12: render, drop order, change key

    private func context(schedule: String?, memory: [String], background: String?, shows: String?) -> ConversationContext {
        var c = ConversationContext(now: Date(timeIntervalSince1970: 1_790_000_000), timeZone: london, unitsLine: "Units: °C, £, miles, 24 h.",
                                    nearCity: "Leeds", lensLine: "Lens: on.", micLine: nil, lensShows: shows, pending: nil,
                                    memoryLines: memory, background: background, modeLine: "answer when addressed")
        c.scheduleLine = schedule
        return c
    }

    func testNoScheduleLineKeepsTheM4Output() {
        var c = context(schedule: nil, memory: ["m_1 \"Sam's flat is 4B\""], background: "talked about trains", shows: "Lens shows: a card")
        let m4 = c.render()
        c.scheduleLine = ""
        XCTAssertEqual(c.render(), m4, "an empty line renders nothing")
        XCTAssertFalse(m4.contains("Schedule:"))
    }

    /// Responsive round (fast-reply fix-up, the skeptic's should-fix 4): after the lines the budget never drops ("Near:",
    /// the lens line) and the memory notes, before Background: the lines the budget drops sit together, the last-dropped
    /// first, so a drop never breaks the cached prefix above them. It sat right after "Near:".
    func testLineSitsAfterTheLinesTheBudgetNeverDrops() {
        let c = context(schedule: "Schedule: next 12:00-13:00 Seminar.", memory: [], background: "talked about trains", shows: nil)
        let lines = c.render().components(separatedBy: "\n")
        let lens = lines.firstIndex { $0.hasPrefix("Lens:") }!
        XCTAssertEqual(lines[lens + 1], "Schedule: next 12:00-13:00 Seminar.")
        XCTAssertEqual(lines[lens + 2], "Background (may be stale): talked about trains")
        XCTAssertLessThan(lines.firstIndex { $0.hasPrefix("Near:") }!, lens)
    }

    func testDropOrderBackgroundThenScheduleThenMemoryThenLensShows() {
        let schedule = "Schedule: now Machine Learning till 13:00, Harland N0.01; next Thu 12:00 Discrete Mathematics Seminar."
        let memory = (1...6).map { "m_\($0) \"A longer remembered note number \($0) about something\"" }
        let background = String(repeating: "background words ", count: 20)
        let shows = "Lens shows: " + String(repeating: "x", count: 60)
        var c = context(schedule: schedule, memory: memory, background: background, shows: shows)
        var text = c.render()
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(text), ConversationContext.tokenBudget)
        XCTAssertFalse(text.contains("Background"), "background goes first")
        XCTAssertFalse(text.contains("Schedule:"), "then the schedule line, before any memory line")
        XCTAssertTrue(text.contains("MEMORY"), "memory lines survive while the schedule line can go")
        // With fewer memory lines the schedule line fits once the background is gone.
        c.memoryLines = Array(memory.prefix(1))
        text = c.render()
        XCTAssertFalse(text.contains("Background"))
        XCTAssertTrue(text.contains("Schedule:"), text)
        XCTAssertTrue(text.contains("MEMORY"))
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(text), ConversationContext.tokenBudget)
        // Small blocks keep everything.
        let small = context(schedule: "Schedule: next 12:00 Seminar.", memory: ["m_1 \"note\""], background: "short", shows: nil)
        XCTAssertTrue(small.render().contains("Background"))
        XCTAssertTrue(small.render().contains("Schedule:"))
    }

    func testChangeKeyChangesWhenOnlyTheLineTextChanges() {
        let a = context(schedule: "Schedule: now Machine Learning till 13:00.", memory: [], background: nil, shows: nil)
        var b = a
        b.scheduleLine = "Schedule: next Thu 12:00 Discrete Mathematics Seminar."
        XCTAssertNotEqual(a.changeKey(), b.changeKey())
        XCTAssertNotEqual(a.render(), b.render(), "the rendered block (the controller's key today) changes too")
        // Even when the budget dropped the line from the block, the key still moves.
        let memory = (1...12).map { "m_\($0) \"A longer remembered note number \($0) about something\"" }
        var c = context(schedule: "Schedule: now Machine Learning till 13:00.", memory: memory, background: nil, shows: nil)
        let k1 = c.changeKey()
        let r1 = c.render()
        c.scheduleLine = "Schedule: next Thu 12:00 Discrete Mathematics Seminar."
        XCTAssertEqual(c.render(), r1, "dropped from the block")
        XCTAssertNotEqual(c.changeKey(), k1)
    }

    // MARK: s1023 history (critique points 4-5): the "History:" line

    func testHistoryLineIsOutsideTheBudgetAndPushesNothingOut() {
        let schedule = "Schedule: next 12:00-13:00 Seminar."
        let memory = (1...3).map { "m_\($0) \"A remembered note number \($0)\"" }
        var c = context(schedule: schedule, memory: memory, background: nil, shows: "Lens shows: a card")
        let without = c.render()
        c.historyLine = RecentHistoryLine.kept
        let with = c.render()
        XCTAssertEqual(with.replacingOccurrences(of: "\n" + RecentHistoryLine.kept, with: ""), without,
                       "every other line stays exactly as it was")
        let lines = with.components(separatedBy: "\n")
        XCTAssertEqual(lines[1], RecentHistoryLine.kept, "after the profile lines (none here), before Near")
        // Responsive round (fast-reply): "Now:" sits right before Mode, the block's last line (it opened the block).
        XCTAssertEqual(lines[lines.count - 2].hasPrefix("Now:"), true)
        XCTAssertNotEqual(c.changeKey(), context(schedule: schedule, memory: memory, background: nil, shows: "Lens shows: a card").changeKey(),
                          "a change of the line re-sends the block")
        // Even a block at the budget keeps its lines when the History line is added.
        let full = (1...12).map { "m_\($0) \"A longer remembered note number \($0) about something\"" }
        var big = context(schedule: nil, memory: full, background: nil, shows: nil)
        let bigWithout = big.render()
        big.historyLine = RecentHistoryLine.locked
        XCTAssertEqual(big.render().replacingOccurrences(of: "\n" + RecentHistoryLine.locked, with: ""), bigWithout)
    }

    func testMemoryOffDropsTheBackgroundWithTheFlagOn() {
        // The controller passes Background only when `RecentHistoryLine.keepsBackground` says so.
        let keep = RecentHistoryLine.keepsBackground(flagOn: true, access: .memoryOff)
        let c = context(schedule: nil, memory: [], background: keep ? "talked about trains" : nil, shows: nil)
        XCTAssertFalse(c.render().contains("Background"), "Memory off: nothing of the previous conversation")
        XCTAssertNil(RecentHistoryLine.line(flagOn: true, offRecord: false, access: .memoryOff), "and no History line")
        let flagOff = context(schedule: nil, memory: [], background: RecentHistoryLine.keepsBackground(flagOn: false, access: .memoryOff)
                              ? "talked about trains" : nil, shows: nil)
        XCTAssertTrue(flagOff.render().contains("Background (may be stale): talked about trains"), "flag off: today's block")
    }
}
