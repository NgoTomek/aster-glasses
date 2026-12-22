// Responsive round, fast-reply (27 Oct: replies started later than before): the context block's
// lines in the order a prompt cache keeps best. Every context change re-sends the session instructions, and the next
// reply reads them again uncached from the first changed byte on. The lines that rarely change within a conversation
// now come first, the ones that change with every card, task and minute last ("Lens shows", the Tasks lines, "Now:"),
// and "Mode:" stays the block's last line, right before the addressing rules it opens. Fix-up (the fast-reply skeptic's
// should-fix 4): the lines the budget drops (the memory notes, the schedule, Background, the leave line) sit after the
// ones it never drops, the last-dropped first. Every line's words are as they were; only their place moved. The gain is
// small: a change still re-reads the addressing rules and the whole conversation after the block. Pure render tests;
// synthetic text only.

import XCTest

final class FastReplyContextOrderTests: XCTestCase {
    private let zone = TimeZone(identifier: "Europe/London")!
    /// Mon 21 Sep 2026, 15:13:20 in London.
    private let at = Date(timeIntervalSince1970: 1_790_000_000)

    /// A block with every kind of line, each short enough that the 150-token budget drops none (synthetic).
    private func block(now: Date? = nil, shows: String? = "Lens shows: answer \"Closes 20:00\". Sent 15:12.",
                       tasks: String? = "Tasks (oldest first):\nTask 1 quick check \"cafe\" — running 3 s.") -> ConversationContext {
        var c = ConversationContext(now: now ?? at, timeZone: zone, unitsLine: "Units: °C, £, miles, 24 h.", nearCity: "York",
                                    lensLine: "Lens: on.", micLine: "Mic: glasses.", lensShows: shows, pending: tasks,
                                    memoryLines: ["m_1 \"Flat 4B\""], background: "trains",
                                    modeLine: "a question or request to you? If not, wait_for_user")
        c.profileLines = ["User: Sam."]
        c.historyLine = "History: every conversation is kept except off the record; recall finds older ones."
        c.discretionLines = ["Private details: may be said aloud."]
        c.scheduleLine = "Schedule: next 16:00 Call."
        c.leaveLine = "Leave: by 15:40 for your 16:00."
        c.deviceLines = ["Weather: 12°C."]
        return c
    }

    private static let lines = [
        "## Context",
        "User: Sam.",
        "History: every conversation is kept except off the record; recall finds older ones.",
        "Private details: may be said aloud.",
        "Near: York.",
        "Weather: 12°C.",
        "Lens: on. Mic: glasses.",
        "MEMORY (relevant): m_1 \"Flat 4B\"",
        "Schedule: next 16:00 Call.",
        "Background (may be stale): trains",
        "Leave: by 15:40 for your 16:00.",
        "Lens shows: answer \"Closes 20:00\". Sent 15:12.",
        "Pending: Tasks (oldest first):",
        "Task 1 quick check \"cafe\" — running 3 s.",
        "Now: Mon 21 Sep 15:13, Europe/London. Units: °C, £, miles, 24 h.",
        "Mode: a question or request to you? If not, wait_for_user",
    ]

    /// The lines that rarely change first, the ones the budget drops after them (the last-dropped first); the card, the
    /// Tasks lines and the time last; Mode closes the block. The words of every line are the ones the block always had.
    func testTheLinesThatRarelyChangeComeFirstAndTheCardTheTasksAndTheTimeLast() {
        let rendered = block().render()
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(rendered.replacingOccurrences(of: Self.lines[2] + "\n", with: "")),
                                 ConversationContext.tokenBudget, "setup: nothing dropped")
        XCTAssertEqual(rendered.components(separatedBy: "\n"), Self.lines)
    }

    /// A minute later only the "Now:" line differs, and only Mode follows it: the rest of the block stays cached.
    func testAMinuteLaterOnlyTheNowLineDiffersAndOnlyModeFollowsIt() {
        let a = block().render().components(separatedBy: "\n")
        let b = block(now: at.addingTimeInterval(60)).render().components(separatedBy: "\n")
        let changed = a.indices.filter { a[$0] != b[$0] }
        XCTAssertEqual(changed.map { a[$0] }, [Self.lines[14]])
        XCTAssertEqual(changed.first, a.count - 2)
    }

    /// A new card or a task's new state changes only its own lines and the ones after it (the Tasks lines and the time),
    /// never a line above.
    func testACardOrTaskChangeKeepsEveryLineAboveIt() {
        let base = block().render()
        let card = block(shows: "Lens shows: answer \"Open till 22:00\". Sent 15:13.").render()
        let task = block(tasks: "Tasks (oldest first):\nTask 1 quick check \"cafe\" — done, not yet given.").render()
        let common = { (x: String, y: String) in String(x.commonPrefix(with: y)) }
        for line in Self.lines[0...10] {
            XCTAssertTrue(common(base, card).contains(line + "\n"), "card change: \(line)")
            XCTAssertTrue(common(base, task).contains(line + "\n"), "task change: \(line)")
        }
        XCTAssertTrue(common(base, task).contains(Self.lines[11] + "\n"), "a task change keeps the card's line too")
    }
}

// MARK: - Fix-up (the fast-reply skeptic, 27 Oct): the order holds at the 150-token budget too

/// The founder's block is often at the budget (S1031: 29 of 51 sends were 150 tokens or more with the lines outside it),
/// and there one more task line makes `render` drop the non-urgent leave line, then Background, then the schedule, then
/// the memory notes. Those lines now sit after every line the budget never drops, in the reverse of that order, right
/// above "Lens shows", so a drop never breaks the cached prefix above them. Pure render tests; synthetic text only.
final class FastReplyContextBudgetOrderTests: XCTestCase {
    private let zone = TimeZone(identifier: "Europe/London")!
    private let at = Date(timeIntervalSince1970: 1_790_000_000)

    /// A block in S1031's shape (synthetic words) with `tasks` running searches.
    private func block(tasks: Int) -> ConversationContext {
        let lines = ["Tasks (oldest first):"]
            + (0..<tasks).map { "Task \($0 + 1) quick check \"option \($0 + 1) latte price\" \u{2014} running \($0 + 1) s." }
        var c = ConversationContext(now: at, timeZone: zone, unitsLine: "Units: °C, £, miles, 24 h.", nearCity: "York",
                                    lensLine: "Lens: on.", micLine: "Mic: glasses.",
                                    lensShows: "Lens shows: answer \"Closes 20:00\". Sent 15:12.",
                                    pending: tasks == 0 ? nil : lines.joined(separator: "\n"),
                                    memoryLines: [], background: "trains to York",
                                    modeLine: AddressingRules.modeLine(strict: false))
        c.profileLines = ["User: Sam."]
        c.historyLine = "History: every conversation is kept except off the record; recall finds older ones."
        c.scheduleLine = "Schedule: next 16:00 Lecture."
        c.leaveLine = "Leave: by 15:40 for your 16:00."
        c.deviceLines = ["Weather: 12°C, light rain until 15:00."]
        return c
    }

    /// One task more at a time, 0 to 4: the budget drops the leave line, then Background, then the schedule (then cuts
    /// the card's line), and every time the first changed line is "Lens shows", a Tasks line or "Now:", with every line
    /// the budget never drops (his name, History, Near, the weather, the lens line) in the prefix that stays. At af8107a
    /// the leave line sat above the weather and Background under History, so these drops broke the prefix there.
    func testATaskMoreAtTheBudgetKeepsEveryLineAboveTheCardInThePrefix() {
        let steady = ["User: Sam.", "History: every conversation is kept except off the record; recall finds older ones.",
                      "Near: York.", "Weather: 12°C, light rain until 15:00.", "Lens: on. Mic: glasses."]
        var dropped: [String] = []
        for n in 0..<4 {
            let a = block(tasks: n).render(), b = block(tasks: n + 1).render()
            let same = String(a.commonPrefix(with: b))
            let line = (same.components(separatedBy: "\n").last ?? "")
                + (String(b.dropFirst(same.count)).components(separatedBy: "\n").first ?? "")
            XCTAssertTrue(["Lens shows", "Pending", "Task ", "Now:"].contains(where: line.hasPrefix),
                          "\(n) -> \(n + 1) tasks: the first changed line is \(line.prefix(30))")
            for s in steady { XCTAssertTrue(same.contains(s + "\n"), "\(n) -> \(n + 1) tasks: \(s) stays") }
            let gone = a.components(separatedBy: "\n").filter { !b.components(separatedBy: "\n").contains($0) }
            dropped += gone.filter { !$0.hasPrefix("Task ") && !$0.hasPrefix("Pending") }
        }
        XCTAssertEqual(dropped.map { String($0.prefix(8)) }, ["Leave: b", "Backgrou", "Schedule", "Lens sho"],
                       "setup: at the budget, one more task drops the leave line, then Background, then the schedule, "
                       + "then cuts the card's line")
    }

    /// 3,000 blocks (a fixed seed; budget-bound ones included): the render has exactly the lines the pre-round render
    /// (4e8fe42) had, word for word and with the same budget drops, only in another order, and "Mode:" stays last.
    func testTheOrderChangesNoLinesWordsNorWhatTheBudgetDrops() {
        var rng = SeededGenerator(seed: 1027)
        var overBudget = 0
        for _ in 0..<3000 {
            var c = ConversationContext(
                now: at.addingTimeInterval(Double(Int.random(in: 0...86_400, using: &rng))), timeZone: zone,
                unitsLine: "Units: °C, £, miles, 24 h.",
                nearCity: [nil, "York", ""].randomElement(using: &rng)!,
                lensLine: ["Lens: on.", "Lens: off. Put key items in your spoken answer; do not call show_card."]
                    .randomElement(using: &rng)!,
                micLine: [nil, "Mic: glasses."].randomElement(using: &rng)!,
                lensShows: [nil, "Lens shows: answer \"Closes 20:00\". Sent 15:12.",
                            "Lens shows: list \"Cafes near the station: Pret, Costa, Greggs, Caffe Nero\". Sent 15:12.",
                            "a card"].randomElement(using: &rng)!,
                pending: [nil, "Tasks (oldest first):\nTask 1 quick check \"cafe\" \u{2014} running 3 s.",
                          "Tasks (oldest first):\nTask 1 quick check \"cafe\" \u{2014} done, not yet given.\n"
                            + "Task 2 quick check \"Costa latte price\" \u{2014} running 1 s."].randomElement(using: &rng)!,
                memoryLines: [[], ["m_1 \"Flat 4B\""],
                              ["m_1 \"Flat 4B\"", "m_2 \"Locker 12 at the gym on Synthetic Street\"", "m_3 \"Sister Ana\""]]
                    .randomElement(using: &rng)!,
                background: [nil, "trains", "trains to York and the ML lecture notes from last week"].randomElement(using: &rng)!,
                modeLine: [AddressingRules.modeLine(strict: false), AddressingRules.modeLine(strict: true)]
                    .randomElement(using: &rng)!)
            c.profileLines = [[], ["User: Sam."], ["User: Sam.", "Home: York."],
                              ["Wearer's name unknown: ask it once, briefly, at a natural moment."]].randomElement(using: &rng)!
            c.historyLine = [nil, "History: every conversation is kept except off the record; recall finds older ones."]
                .randomElement(using: &rng)!
            c.discretionLines = [[], [DiscretionPolicy.privateAloudContextLine],
                                 [DiscretionPolicy.quietContextLine, DiscretionPolicy.privateAloudContextLine]]
                .randomElement(using: &rng)!
            c.scheduleLine = [nil, "", "Schedule: now Lecture till 13:00; next Thu 12:00-13:00 Lab."].randomElement(using: &rng)!
            c.leaveLine = [nil, "Leave: by 15:40 for your 16:00.",
                           "Leave: by 15:40 for your 16:00 Lecture at Bush House; a 14-minute walk. Mention only if asked."]
                .randomElement(using: &rng)!
            c.leaveUrgent = Bool.random(using: &rng)
            c.deviceLines = [[], ["Weather: 12°C, light rain until 15:00."]].randomElement(using: &rng)!
            let new = c.render(), old = Self.renderBeforeTheRound(c)
            if old.dropped { overBudget += 1 }
            let a = new.components(separatedBy: "\n"), b = old.text.components(separatedBy: "\n")
            XCTAssertEqual(a.sorted(), b.sorted(), "the same lines")
            XCTAssertEqual(a.last, b.last, "Mode last")
        }
        XCTAssertGreaterThan(overBudget, 300, "setup: the budget dropped a line in many of the blocks")
    }

    /// `ConversationContext.render` as it was at 4e8fe42 (before this round), copied with `c.` spelled out; `dropped`:
    /// whether the budget dropped or cut a line.
    private static func renderBeforeTheRound(_ c: ConversationContext) -> (text: String, dropped: Bool) {
        var memory = c.memoryLines
        var background = c.background
        var lensShows = c.lensShows
        var schedule = c.scheduleLine.flatMap { $0.isEmpty ? nil : $0 }
        let leave = c.leaveLine.flatMap { $0.isEmpty ? nil : $0 }
        var budgetedLeave = c.leaveUrgent ? nil : leave
        let urgentLeave = c.leaveUrgent ? leave.map(ConversationContext.cappedLeaveLine) : nil
        func build(outside: Bool = false) -> String {
            var out = ["## Context",
                       "Now: \(ConversationContext.timeLine(c.now, timeZone: c.timeZone)), \(c.timeZone.identifier). \(c.unitsLine)"]
            out.append(contentsOf: c.profileLines)
            if outside, let historyLine = c.historyLine, !historyLine.isEmpty { out.append(historyLine) }
            if let nearCity = c.nearCity, !nearCity.isEmpty { out.append("Near: \(nearCity).") }
            if let schedule { out.append(schedule) }
            if let budgetedLeave { out.append(budgetedLeave) }
            if outside, let urgentLeave { out.append(urgentLeave) }
            out.append(contentsOf: c.deviceLines)
            out.append([c.lensLine, c.micLine].compactMap { $0 }.joined(separator: " "))
            if let lensShows { out.append(lensShows.hasPrefix("Lens shows:") ? lensShows : "Lens shows: \(lensShows)") }
            if let pending = c.pending { out.append("Pending: \(pending)") }
            if !memory.isEmpty { out.append("MEMORY (relevant): " + memory.joined(separator: "; ")) }
            if let background { out.append("Background (may be stale): \(background)") }
            out.append(contentsOf: c.discretionLines)
            out.append("Mode: \(c.modeLine)")
            return out.joined(separator: "\n")
        }
        var text = build()
        let dropped = ConversationContext.estimateTokens(text) > ConversationContext.tokenBudget
        while ConversationContext.estimateTokens(text) > ConversationContext.tokenBudget {
            if budgetedLeave != nil { budgetedLeave = nil }
            else if background != nil { background = nil }
            else if schedule != nil { schedule = nil }
            else if !memory.isEmpty { memory.removeLast() }
            else if let shows = lensShows, shows.count > 40 { lensShows = String(shows.prefix(37)) + "…" }
            else if lensShows != nil { lensShows = nil }
            else { break }
            text = build()
        }
        return (c.historyLine == nil && urgentLeave == nil ? text : build(outside: true), dropped)
    }
}

/// SplitMix64: the same sequence on every run.
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Fix-up (the fast-reply skeptic, 27 Oct): what may wait for his next turn

/// `ContextSendRule`: only a change that ends something (the card leaving, a task given, a line that no longer ran
/// leaving the board) waits past the turn's send; news in the card or the Tasks lines goes at the next free floor.
/// Pure; synthetic text only.
final class FastReplyContextSendRuleTests: XCTestCase {
    private let card = "Lens shows: fact \"£3.95\" \u{2014} Pret flat white. Sent 15:12."

    private func part(_ shows: String?, _ tasks: [(Int, String)], other: String = "|") -> ContextCardPart {
        ContextCardPart(lensShows: shows, tasks: tasks.map { TaskStateCode(number: $0.0, code: $0.1) }, other: other)
    }

    func testWhatEndedAndWhatIsNews() {
        let ended: [(ContextCardPart, ContextCardPart, String)] = [
            (part(card, []), part(nil, []), "the card left the lens"),
            (part(nil, [(1, "d")]), part(nil, [(1, "g")]), "a done task turned given"),
            (part(nil, [(1, "g"), (2, "rnone")]), part(nil, [(2, "rnone")]), "a given task's line left the board"),
            (part(nil, [(1, "f")]), part(nil, []), "a failed task's line left the board"),
            (part(card, [(1, "d")]), part(nil, [(1, "g")]), "both at once"),
        ]
        for (old, new, what) in ended { XCTAssertTrue(ContextSendRule.onlyEnded(from: old, to: new), what) }
        let news: [(ContextCardPart, ContextCardPart, String)] = [
            (part(nil, []), part(card, []), "a card went up"),
            (part(card, []), part("Lens shows: answer \"Closes 20:00\". Sent 15:13.", []), "the card changed"),
            (part(nil, []), part(nil, [(1, "rnone")]), "a task started"),
            (part(nil, [(1, "rnone")]), part(nil, [(1, "d")]), "a task finished"),
            (part(nil, [(1, "rnone")]), part(nil, [(1, "g")]), "a task finished and was given"),
            (part(nil, [(1, "rnone")]), part(nil, [(1, "f")]), "a task failed"),
            (part(nil, [(1, "rnone")]), part(nil, [(1, "c")]), "a task was cancelled"),
            (part(nil, [(1, "rnone")]), part(nil, []), "a running task's line left the board"),
            (part(nil, [(1, "rnone")]), part(nil, [(1, "rslow")]), "a running task's hint changed"),
            (part(nil, [], other: "|m1"), part(nil, [], other: "|m2"), "the machine's state moved"),
            (part(nil, [], other: "|"), part(nil, [], other: "Pret latte price|"), "Build A's running search"),
            (part(card, [(1, "d")]), part(nil, [(1, "g"), (2, "rnone")]), "something ended and a task started"),
        ]
        for (old, new, what) in news { XCTAssertFalse(ContextSendRule.onlyEnded(from: old, to: new), what) }
    }

    func testOnlyAChangeThatEndedSomethingWaitsPastTheTurnsSend() {
        let a = part(card, [(1, "d")]), b = part(nil, [(1, "g")]), c = part(card, [(1, "g"), (2, "rnone")])
        XCTAssertEqual(ContextSendRule.change(full: "x", rest: "r", card: b, lastFull: "y", lastRest: "r", lastCard: a), .ended)
        XCTAssertEqual(ContextSendRule.change(full: "x", rest: "r", card: c, lastFull: "y", lastRest: "r", lastCard: a), .card)
        XCTAssertEqual(ContextSendRule.change(full: "x", rest: "s", card: b, lastFull: "y", lastRest: "r", lastCard: a), .other)
        XCTAssertEqual(ContextSendRule.change(full: "x", rest: "r", card: b, lastFull: "x", lastRest: "r", lastCard: a), .none)
        XCTAssertEqual(ContextSendRule.change(full: "x", rest: "r", card: b, lastFull: "y", lastRest: "r", lastCard: nil), .card,
                       "nothing known: news")
        // In the turn whose context went: news goes; what ended waits for his next turn or 8 s of a quiet floor.
        for change in [ContextSendRule.Change.card, .other] {
            XCTAssertTrue(ContextSendRule.mayGo(change, sentTurn: 3, turn: 3, quietFor: 0), "\(change)")
        }
        XCTAssertFalse(ContextSendRule.mayGo(.ended, sentTurn: 3, turn: 3, quietFor: 7.9))
        XCTAssertTrue(ContextSendRule.mayGo(.ended, sentTurn: 3, turn: 3, quietFor: 8))
        XCTAssertTrue(ContextSendRule.mayGo(.ended, sentTurn: 3, turn: 4, quietFor: 0))
        XCTAssertFalse(ContextSendRule.mayGo(.none, sentTurn: 2, turn: 3, quietFor: 60))
    }

    /// The board's state codes spell its signature (the context key and the phone's refresh read it unchanged).
    func testTheBoardsStateCodesSpellItsSignature() {
        var board = TaskBoard()
        board = board.apply(.started(id: "a", kind: .quick, query: "Pret latte price", at: 1, promotedFrom: nil))
        board = board.apply(.started(id: "b", kind: .quick, query: "Costa latte price", at: 2, promotedFrom: nil))
        board = board.apply(.finished(id: "a", result: nil, at: 3))
        XCTAssertEqual(board.stateCodes.map(\.number), [1, 2])
        XCTAssertEqual(board.stateCodes.first?.code, TaskStateCode.done)
        XCTAssertTrue(board.stateCodes.last?.isRunning ?? false)
        XCTAssertEqual(board.signature, board.stateCodes.map { "\($0.number)\($0.code)" }.joined(separator: ","))
        board = board.apply(.opened(id: "a"))
        XCTAssertEqual(board.stateCodes.first?.code, TaskStateCode.given)
    }
}
