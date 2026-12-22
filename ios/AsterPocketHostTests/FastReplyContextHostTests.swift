// Responsive round, fast-reply (27 Oct: slower replies): every context change
// re-sends the session instructions with the context block in them, and every change breaks the prompt cache from the
// changed line on. On S1031 (27 Oct 13:18-13:29) the phone sent 51 context session.updates in 11 minutes, 35 of them while
// he or Aster was speaking; a reply that followed one had a median of about a third of its input cached, against nearly
// all of it otherwise, and the first audio after he stopped came later than on 25 Oct. These tests drive the REAL
// ConversationController, ToolRouter and LensController (R2BHarness) through synthetic turns, cards and searches (the
// held quick route of QuickSearchBackgroundHostTests). Synthetic words, values and timings only; no words from any log.
// Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class FastReplyContextHostTests: XCTestCase {
    /// A server prompt in the live shape (synthetic): its sections, then its own "# Addressing" section last.
    static let base = "# Role and Objective\nYou are Aster, a voice assistant in glasses (a synthetic test prompt).\n\n"
        + "# Tasks\n- Searches run in the background as numbered tasks.\n\n"
        + "# Addressing\nRespond when the user says \"Aster\"."

    private var route: HeldQuickRoute.Script { HeldQuickRoute.script }

    /// The harness with the server's instructions in hand (so every context goes as the session's instructions), the
    /// lens up and its events routed, after the call's first context went. `setUp` runs before the conversation starts.
    private func harness(_ setUp: (R2BHarness) -> Void = { _ in }) async -> R2BHarness {
        HeldQuickRoute.script.reset()
        let h = R2BHarness(quickStub: HeldQuickRoute.self)
        h.conversation.baseInstructions = Self.base
        h.conversation.enforceFrameClock = false   // real seconds pass, and the harness has no mic frames
        setUp(h)
        await h.start()
        h.pumpLensEvents()
        // The call's first context (and the one that drops the ask-the-name line) go before the conversation starts.
        await quiet(h, for: 1.6)
        return h
    }

    /// Waits until no context went for `seconds` (at most 6 s), the router ticking.
    private func quiet(_ h: R2BHarness, for seconds: Double) async {
        let deadline = Date().addingTimeInterval(6)
        var count = contexts(h).count
        var since = Date()
        while Date() < deadline, Date().timeIntervalSince(since) < seconds {
            h.tools.tick()
            try? await Task.sleep(nanoseconds: 50_000_000)
            if contexts(h).count != count { count = contexts(h).count; since = Date() }
        }
    }

    /// Every context the conversation sent: the session instructions that carry it.
    private func contexts(_ h: R2BHarness) -> [String] {
        h.sent.compactMap { event in
            guard case .sessionUpdate(let session) = event else { return nil }
            return session["instructions"]?.stringValue
        }
    }

    /// Where each context and each create went, in the order sent.
    private func order(_ h: R2BHarness) -> [String] {
        h.sent.compactMap { event in
            switch event {
            case .sessionUpdate(let session): return session["instructions"] == nil ? nil : "context"
            case .responseCreate, .responseCreateBody: return "create"
            default: return nil
            }
        }
    }

    // MARK: His turns and Aster's replies, as the server and the player report them

    private func hearing(_ h: R2BHarness, _ item: String) {
        h.server(.speechStarted(itemId: item, audioStartMs: nil))
    }

    /// His turn ends: the server's reply to it starts and his words land.
    private func turnEnds(_ h: R2BHarness, _ item: String, _ words: String, response: String) {
        h.server(.speechStopped(itemId: item, audioEndMs: nil))
        h.server(.responseCreated(responseId: response))
        h.server(.inputTranscriptCompleted(itemId: item, transcript: words))
    }

    /// Aster's reply is heard: the server's buffer and the phone's player start.
    private func audible(_ h: R2BHarness, _ response: String, says words: String) {
        h.server(.outputAudioBufferStarted(responseId: response))
        h.realtime.debugPlayoutActiveForTests = true
        h.conversation.playoutChanged(active: true, monoNs: 0)
        h.server(.outputTranscriptDelta(responseId: response, delta: words))
    }

    /// Aster's reply has played out: the player drains and the server's buffer stops (the speaking hold ends 0.3 s later).
    private func playedOut(_ h: R2BHarness, _ response: String) {
        h.realtime.debugPlayoutActiveForTests = false
        h.conversation.playoutChanged(active: false, monoNs: 0)
        h.server(.outputAudioBufferStopped(responseId: response))
    }

    private func search(_ id: String, _ query: String, in response: String) -> RealtimeFunctionCall {
        RealtimeFunctionCall(callId: id, name: AsterTool.quickSearch.rawValue,
                             arguments: #"{"query":"\#(query)","label":"Coffee prices"}"#, itemId: nil, responseId: response)
    }

    private func card(_ id: String, _ title: String, in response: String) -> RealtimeFunctionCall {
        RealtimeFunctionCall(callId: id, name: AsterTool.showCard.rawValue,
                             arguments: #"{"kind":"answer","title":"\#(title)","lines":["Central Library","Synthetic Street"]}"#,
                             itemId: nil, responseId: response)
    }

    /// The creates the router sent to say a result.
    private func resultCreates(_ h: R2BHarness) -> [ProbeRecord] {
        h.records("tool_create_sent").filter { $0.data["origin"]?.stringValue == "quick_result" }
    }

    /// The router's replies to every create it sent since `handled`, each said and played out as the server would.
    private func answerCreates(_ h: R2BHarness, after handled: inout Int, tag: String) async {
        while h.creates.count > handled {
            handled += 1
            let response = "resp_\(tag)_\(handled)"
            h.server(.responseCreated(responseId: response))
            audible(h, response, says: "On the coffee prices: it's three ninety-five.")
            h.server(.responseDone(responseId: response, status: "completed", functionCalls: []))
            await h.settle(0.6)
            playedOut(h, response)
            await h.settle(0.1)
        }
    }

    /// The floor stays free for `seconds` of real time while the router ticks (what is owed may go).
    private func idle(_ h: R2BHarness, _ seconds: Double) async {
        await h.wait(seconds: seconds) { false }
    }

    // MARK: Never while anyone speaks, and nothing new held from his next reply

    /// The searches of the odd turns (synthetic): one held at the route at a time, each released by its own words.
    private static let searches = ["Pret flat white price", "Costa flat white price", "Pret latte price",
                                   "Costa latte price", "Pret mocha price"]

    /// A scripted ten-turn conversation, five searches and five cards, in S1031's shape: he asks for a price, Aster says
    /// "Checking." and searches; in his next turn the result lands while he talks, Aster answers that turn with a card,
    /// then says the result when the floor frees (its own card goes up with it). No context goes while he or Aster
    /// speaks: the turn's goes at the free floor after Aster's reply, the result's task goes done and given right before
    /// the create that says it, and the result's card (which goes up with that reply) at the free floor after it, so he
    /// never starts a turn with news held from the model. Before this round every change went 1 s after it: while he
    /// talked (the result landing), while Aster talked (the card, the search starting) and again after the result was
    /// said. Fix-up (the fast-reply skeptic's must-fix 1): this test pinned "at most one context per turn of his" (the
    /// result's card and its task given held for the next turn's), which made every reply after a result read the
    /// result's search still running and no card; it now pins what each reply reads, and at most two contexts a turn.
    func testATenTurnConversationWithSearchesAndCardsNeverSendsWhileAnyoneSpeaksAndHoldsNoNews() async {
        let h = await harness()
        defer { h.cleanUp() }
        let mark = contexts(h).count
        let bucket = Int(h.conversation.now / 600)
        var handled = h.creates.count
        for n in 1...10 {
            let item = "item_\(n)", response = "resp_\(n)"
            let before = contexts(h).count
            XCTAssertFalse(newsOwed(h), "turn \(n): no card or task news is held from the reply to his words")
            hearing(h, item)
            if n % 2 == 1 {
                await h.settle(0.8)
                turnEnds(h, item, "Aster, how much is a coffee there?", response: response)
                let call = search("call_q\(n)", Self.searches[n / 2], in: response)
                h.server(.functionCallArgumentsDone(call))
                audible(h, response, says: "Checking.")
                h.server(.responseDone(responseId: response, status: "completed", functionCalls: [call]))
                await h.wait { self.route.heldCount == 1 }
                XCTAssertEqual(route.heldCount, 1, "turn \(n): the search is out")
            } else {
                // The previous turn's search lands while he talks (S1031: every late result did).
                await h.settle(0.3)
                route.release(Self.searches[(n - 2) / 2])
                await h.wait { !h.records("quick_result").filter { $0.data["call_id"] == .string("call_q\(n - 1)") }.isEmpty }
                await h.settle(1.3)
                XCTAssertEqual(contexts(h).count, before, "turn \(n): no context while he talks (the result landed)")
                turnEnds(h, item, "Aster, when does the library close today?", response: response)
                let call = card("call_c\(n)", "Closes 20:0\(n / 2)", in: response)
                h.server(.functionCallArgumentsDone(call))
                audible(h, response, says: "It closes at eight tonight.")
                h.server(.responseDone(responseId: response, status: "completed", functionCalls: [call]))
            }
            await h.settle(1.3)   // Aster still talking
            playedOut(h, response)
            XCTAssertEqual(contexts(h).count, before, "turn \(n): no context while he or Aster speaks")
            if n % 2 == 0 {
                // The floor frees: the turn's context, then the result's create (it is said now, with a lead-in).
                await h.wait { self.resultCreates(h).count == n / 2 }
                XCTAssertEqual(resultCreates(h).count, n / 2, "turn \(n): the result is said once the floor frees")
                XCTAssertEqual(order(h).suffix(2), ["context", "create"],
                               "turn \(n): the turn's context goes before the create that says the result")
                let turns = contexts(h).last ?? ""
                XCTAssertTrue(turns.contains("\"\(Self.searches[n / 2 - 1])\" \u{2014} done, given."),
                              "turn \(n): the context the result's reply reads has the result that landed while he "
                                + "talked, done and given as it is said")
                // The 150-token budget drops "Lens shows" last, once four task lines fill the block.
                XCTAssertTrue(!turns.contains("Lens shows") || turns.contains("Closes 20:0\(n / 2)"),
                              "turn \(n): and names the card Aster answered with")
                if n <= 4 {
                    XCTAssertTrue(turns.contains("Lens shows: answer \"Closes 20:0\(n / 2)\""), "turn \(n): room for it")
                }
                await answerCreates(h, after: &handled, tag: "\(n)")
            }
            await idle(h, 1.6)
            await answerCreates(h, after: &handled, tag: "\(n)x")
            if n % 2 == 1 {
                let latest = contexts(h).last ?? ""
                XCTAssertTrue(latest.contains("\"\(Self.searches[n / 2])\" \u{2014} running"),
                              "turn \(n): the turn's context names the search it started")
                if n >= 3 {
                    // The previous search was said (done and given right before the create that said it).
                    XCTAssertTrue(latest.contains("\"\(Self.searches[n / 2 - 1])\" \u{2014} done, given."),
                                  "turn \(n): the search said in the last turn is done and given in this one")
                }
            }
        }
        let sent = contexts(h).count - mark
        // A 10-minute refresh of the "Now:" line is a change of its own (at most one more per 10 minutes).
        let refreshes = Int(h.conversation.now / 600) - bucket
        print("fast-reply: \(sent) context sends in 10 turns (\(refreshes) 10-minute refreshes); in order: "
              + order(h).joined(separator: ","))
        // One at the free floor after each of his turns; a turn whose result is said adds at most one right before its
        // create (its task given) and one after its reply (its card, which goes up with the reply under personal quiet).
        XCTAssertLessThanOrEqual(sent, 20 + refreshes, "at most two contexts a turn of his")
    }

    /// News in the card or the Tasks lines not yet sent (what the reply to his next words would read stale); a change
    /// that only ended something (`ContextSendRule.onlyEnded`) may wait for his next turn's context.
    private func newsOwed(_ h: R2BHarness) -> Bool {
        let c = h.conversation
        guard let last = c.contextBook.lastCard else { return false }
        let now = c.contextKeys(c.buildContext()).card
        return now != last && !ContextSendRule.onlyEnded(from: last, to: now)
    }

    /// "Before the next response needs it": a change still settling when the phone creates a reply goes first, so that
    /// reply reads it. Before, the create went at once and the context 1 s after it, read only by the reply after that.
    func testAnOwedContextGoesBeforeThePhonesCreate() async {
        let h = await harness()
        defer { h.cleanUp() }
        let before = order(h).count
        // The model's search starts on a free floor (its call's batch), and the router asks for its next words at once.
        h.tools.handleCompleted([search("call_q1", "Pret flat white price", in: "resp_1")], responseHadAudio: true)
        await h.wait(seconds: 0.6) { !h.records("task_board").isEmpty }
        XCTAssertFalse(h.records("task_board").isEmpty, "setup: the board has the search")
        XCTAssertEqual(order(h).count, before, "setup: inside the 1 s the change settles for")
        h.tools.requestResponse(reason: "tools", instructions: nil)
        XCTAssertEqual(Array(order(h).dropFirst(before)), ["context", "create"],
                       "the owed context goes right before the create that reads it")
        XCTAssertTrue(contexts(h).last?.contains("\"Pret flat white price\" \u{2014} running") ?? false,
                      "with the search the reply is about")
    }

    /// The 10-minute refresh of the "Now:" line goes on the ticker's own path. Before, once 10 minutes had passed since the
    /// last context, every 0.1 s tick restarted the 1 s settle, so no context went at all (this one or any other change)
    /// until a lens or quiet change forced one.
    func testTheTenMinuteRefreshGoesFromTheTicker() async {
        let h = await harness()
        defer { h.cleanUp() }
        let before = contexts(h).count
        h.conversation.lastContextSentAt = h.conversation.now - 601
        h.conversation.lastContextKey = "the block as it was ten minutes ago"
        for _ in 0..<25 {
            h.conversation.debugTickForTests()
            await h.settle(0.1)
        }
        XCTAssertEqual(contexts(h).count, before + 1, "the refresh went, once")
    }

    /// Each line is still sent when it matters: a change that is not the card or a task's state (here strict mode, which
    /// changes the Mode line and the addressing rules) goes at the next free floor even after the turn's context went.
    func testAChangeOtherThanTheCardOrATaskGoesAtTheNextFreeFloorEvenAfterTheTurnsContext() async {
        let h = await harness()
        defer { h.cleanUp() }
        hearing(h, "item_1")
        turnEnds(h, "item_1", "Aster, when does the library close today?", response: "resp_1")
        let call = card("call_c1", "Closes 20:00", in: "resp_1")
        h.server(.functionCallArgumentsDone(call))
        h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: [call]))
        await quiet(h, for: 1.6)
        XCTAssertTrue(contexts(h).last?.contains("Closes 20:00") ?? false, "setup: the turn's context named the card")
        let before = contexts(h).count
        var x = h.conversation.experience
        x.strictMode = true
        h.conversation.experience = x
        await h.wait(seconds: 4) { self.contexts(h).count > before }
        XCTAssertEqual(contexts(h).count, before + 1, "the strict rules go at the next free floor")
        XCTAssertTrue(contexts(h).last?.contains("Mode: " + AddressingRules.modeLine(strict: true)) ?? false)
        XCTAssertTrue(contexts(h).last?.hasSuffix(AddressingRules.block(strict: true, precedence: false)) ?? false)
    }

    // MARK: Nothing inert in what the model reads

    /// Fast answers (Settings › Listening, off by default) adds nothing to what the model reads: the instructions the
    /// conversation sends are the same with it off and on (its speculative searches never touch them). The machine and
    /// leave-now lines have their own pins (HandsCoordinatorHostTests, LeaveVoiceHostTests). A pin: this held before.
    func testFastAnswersAddNothingToTheInstructionsOffOrOn() async {
        var sent: [Bool: String] = [:]
        for on in [false, true] {
            let h = await harness { h in
                var x = h.conversation.experience
                x.fastAnswers = on
                h.conversation.experience = x
            }
            XCTAssertEqual(h.conversation.experience.fastAnswers, on, "setup")
            // The minute the "Now:" line names is not the switch's.
            sent[on] = contexts(h).last?.replacingOccurrences(of: #"Now: [^\n]*"#, with: "Now:", options: .regularExpression)
            h.cleanUp()
        }
        XCTAssertNotNil(sent[false], "setup: the context went")
        XCTAssertEqual(sent[false], sent[true])
    }

    // MARK: The fixed text first, what changes with every card, task and minute last

    /// Through the controller, as the turns change the card and then the tasks: the session instructions stay byte for
    /// byte the same up to the first changed line, which is "Lens shows", a Tasks line or "Now:", so the server's prompt
    /// and every context line that stays put within a conversation (his name, Background, the private-details line, Near,
    /// the lens line) stay in the cached prefix. Before, "Now:" opened the block (the minute moves between sends) and
    /// Background, the discretion lines and MEMORY came after "Lens shows" and the Tasks lines. The phone's addressing
    /// rules stay the very last text (they are read last, as on the server: R2AddressingTests).
    func testTheInstructionsKeepTheirStablePrefixAcrossContextChanges() async {
        let h = await harness { h in
            var x = h.conversation.experience
            x.profileName = "Sam"
            x.location = .cityOnly
            x.privateToLens = false
            h.conversation.experience = x
            h.conversation.nearCity = "York"
            h.conversation.backgroundSummary = "trains to York"
        }
        defer { h.cleanUp() }
        let stable = ["User: Sam.", "Background (may be stale): trains to York", "Private details: may be said aloud.",
                      "Near: York.", "Lens: on. Mic: glasses."]
        var sends: [String] = []
        for n in 1...3 {
            let item = "item_\(n)", response = "resp_\(n)"
            hearing(h, item)
            turnEnds(h, item, n < 3 ? "Aster, when does the library close?" : "Aster, how much is a coffee there?",
                     response: response)
            let call = n < 3 ? card("call_c\(n)", "Closes 2\(n):00", in: response)
                             : search("call_q\(n)", "Pret flat white price", in: response)
            h.server(.functionCallArgumentsDone(call))
            h.server(.responseDone(responseId: response, status: "completed", functionCalls: [call]))
            let before = contexts(h).count
            await h.wait(seconds: 4) { self.contexts(h).count > before }
            guard let sent = contexts(h).last, contexts(h).count > before else { return XCTFail("turn \(n)'s context") }
            sends.append(sent)
        }
        XCTAssertTrue(sends[0].contains("Closes 21:00") && sends[1].contains("Closes 22:00"), "setup: the cards")
        XCTAssertTrue(sends[2].contains("\"Pret flat white price\" \u{2014} running"), "setup: the search")
        let server = Self.base.components(separatedBy: "\n\n# Addressing\n").first ?? ""
        let rules = AddressingRules.block(strict: false, precedence: false)
        for (a, b) in [(sends[0], sends[1]), (sends[1], sends[2])] {
            let same = String(a.commonPrefix(with: b))
            XCTAssertTrue(same.hasPrefix(server + "\n\n## Context\n"), "the server's prompt, then the block")
            for line in stable { XCTAssertTrue(same.contains("\n" + line + "\n"), "\(line) is in the prefix that stays") }
            let firstChanged = String(a.dropFirst(same.count)).components(separatedBy: "\n").first ?? ""
            let changedLine = same.components(separatedBy: "\n").last.map { $0 + firstChanged } ?? firstChanged
            XCTAssertTrue(["Lens shows:", "Pending:", "Task ", "Now:"].contains { changedLine.hasPrefix($0) },
                          "the first changed line: \(changedLine)")
            XCTAssertTrue(a.hasSuffix("\n\n" + rules) && b.hasSuffix("\n\n" + rules), "the addressing rules stay last")
        }
    }
}

// MARK: - Fix-up (the fast-reply skeptic, 27 Oct): what the model reads is never behind what he sees or chose

extension FastReplyContextHostTests {
    /// The context in force when the phone's latest create went: the last session instructions sent before it.
    private func contextBeforeLastCreate(_ h: R2BHarness) -> String? {
        var last: String?
        var atCreate: String?
        for event in h.sent {
            switch event {
            case .sessionUpdate(let session): if let i = session["instructions"]?.stringValue { last = i }
            case .responseCreate, .responseCreateBody: atCreate = last
            default: break
            }
        }
        return atCreate
    }

    /// He asks; Aster says "Checking." and calls `calls`; her words play out, then the floor stays free for 2.5 s (the
    /// turn's context goes in it, naming the searches running).
    private func askAndWait(_ h: R2BHarness, _ words: String, calls: [RealtimeFunctionCall], says: String) async {
        hearing(h, "item_1")
        await h.settle(0.8)
        turnEnds(h, "item_1", words, response: "resp_1")
        for call in calls { h.server(.functionCallArgumentsDone(call)) }
        audible(h, "resp_1", says: says)
        h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: calls))
        await h.wait { self.route.heldCount == calls.count }
        await h.settle(1.0)
        playedOut(h, "resp_1")
        await idle(h, 2.5)
    }

    /// His follow-up 2 s after Aster's last words: the context his reply reads (the last one sent before he spoke).
    private func followUpReads(_ h: R2BHarness, _ words: String) async -> String {
        await idle(h, 2.0)
        hearing(h, "item_2")
        await h.settle(0.6)
        let read = contexts(h).last ?? ""
        turnEnds(h, "item_2", words, response: "resp_2")
        return read
    }

    /// The skeptic's must-fix 1: a result said on a free floor (the same turn of his as its "Checking."), then his
    /// follow-up 2 s after the result's reply. His reply must read the result's card in "Lens shows" and its task done
    /// and given. At af8107a the once-per-turn hold kept both out (it read no "Lens shows" line and "running 1 s"), so
    /// the follow-up read a stale prompt; on 4e8fe42's send code it read both.
    func testAResultSaidOnAFreeFloorIsInWhatHisNextReplyReads() async {
        let h = await harness()
        defer { h.cleanUp() }
        var handled = h.creates.count
        await askAndWait(h, "Aster, how much is a flat white at Greggs?",
                         calls: [search("call_q1", "Greggs flat white price", in: "resp_1")], says: "Checking.")
        XCTAssertTrue(contexts(h).last?.contains("\"Greggs flat white price\" \u{2014} running") ?? false,
                      "setup: the turn's context named the search running")
        route.release("Greggs")
        await h.wait { self.resultCreates(h).count == 1 }
        XCTAssertEqual(resultCreates(h).count, 1, "setup: the result is said")
        await answerCreates(h, after: &handled, tag: "r1")
        let shows = h.lens.lensShowsSummary
        let read = await followUpReads(h, "Aster, and with oat milk?")
        XCTAssertNotNil(shows, "setup: the result's card is on the lens")
        if let shows { XCTAssertTrue(read.contains(shows), "his follow-up's reply reads the card he is looking at") }
        XCTAssertTrue(read.contains("\"Greggs flat white price\" \u{2014} done, given."), "and the search done and given")
    }

    /// The same for a comparison: both searches in one response, both land on a free floor and are said together. His
    /// follow-up's reply reads the comparison's card and both tasks done and given. At af8107a both still read "running"
    /// and there was no comparison card.
    func testAComparisonSaidOnAFreeFloorIsInWhatHisNextReplyReads() async {
        let h = await harness()
        defer { h.cleanUp() }
        var handled = h.creates.count
        let options = ["Pret", "Costa"].map { name in
            RealtimeFunctionCall(callId: "call_\(name.lowercased())", name: AsterTool.quickSearch.rawValue,
                                 arguments: #"{"query":"\#(name) latte price","label":"\#(name)"}"#, itemId: nil,
                                 responseId: "resp_1")
        }
        await askAndWait(h, "Aster, is a latte cheaper at Pret or at Costa?", calls: options, says: "Checking both.")
        route.release("Pret")
        route.release("Costa")
        await h.wait { self.resultCreates(h).count == 1 }
        XCTAssertEqual(resultCreates(h).count, 1, "setup: the comparison is said in one reply")
        await answerCreates(h, after: &handled, tag: "r1")
        let shows = h.lens.lensShowsSummary
        let read = await followUpReads(h, "Aster, by how much?")
        XCTAssertNotNil(shows, "setup: the comparison's card is on the lens")
        if let shows { XCTAssertTrue(read.contains(shows), "his follow-up's reply reads the comparison's card") }
        for query in ["Pret latte price", "Costa latte price"] {
            XCTAssertTrue(read.contains("\"\(query)\" \u{2014} done, given."), "\(query): done and given")
        }
    }

    /// The skeptic's nit: the result's own reply (the phone's create) reads its search done and given, with its card
    /// when the card went first. With personal quiet (the default: the card and the reply start together) the create was
    /// asked before the task was marked; with the card first, the once-per-turn hold kept the change from the create. On
    /// 4e8fe42 and at af8107a alike the reply read "running".
    func testAResultsOwnReplyReadsItsSearchDone() async {
        for personalQuiet in [true, false] {
            let h = await harness { h in
                var x = h.conversation.experience
                x.personalQuiet = personalQuiet
                h.conversation.experience = x
            }
            await askAndWait(h, "Aster, how much is a flat white at Greggs?",
                             calls: [search("call_q1", "Greggs flat white price", in: "resp_1")], says: "Checking.")
            route.release("Greggs")
            await h.wait { self.resultCreates(h).count == 1 }
            XCTAssertEqual(resultCreates(h).count, 1, "setup (personal quiet \(personalQuiet)): the result is said")
            let read = contextBeforeLastCreate(h) ?? ""
            XCTAssertTrue(read.contains("\"Greggs flat white price\" \u{2014} done, given."),
                          "personal quiet \(personalQuiet): the result's reply reads its search done and given")
            if !personalQuiet {
                // Lens-first: the card is acknowledged before the create.
                let shows = h.lens.lensShowsSummary
                XCTAssertNotNil(shows, "setup: the card went first")
                if let shows { XCTAssertTrue(read.contains(shows), "and the card it is about") }
            }
            h.cleanUp()
        }
    }

    /// What still waits for his next turn: a change that only ends something (here the card leaving the lens after the
    /// turn's context went) brings the model nothing new, so it goes with his next turn's context (or after 8 s of a quiet
    /// floor), and the reply in between reads the cached prompt. A pin: at af8107a this held for every card change.
    func testACardLeavingTheLensAfterTheTurnsContextWaitsForHisNextTurn() async {
        let h = await harness()
        defer { h.cleanUp() }
        hearing(h, "item_1")
        await h.settle(0.5)
        turnEnds(h, "item_1", "Aster, when does the library close today?", response: "resp_1")
        let call = card("call_c1", "Closes 20:00", in: "resp_1")
        h.server(.functionCallArgumentsDone(call))
        audible(h, "resp_1", says: "At eight tonight.")
        h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: [call]))
        await h.settle(0.8)
        playedOut(h, "resp_1")
        await quiet(h, for: 1.6)
        XCTAssertTrue(contexts(h).last?.contains("Closes 20:00") ?? false, "setup: the turn's context named the card")
        let before = contexts(h).count
        h.lens.clearCard(id: nil, reason: "ttl")
        await idle(h, 3)
        XCTAssertNil(h.lens.lensShowsSummary, "setup: the card left")
        XCTAssertEqual(contexts(h).count, before, "a card leaving waits for his next turn")
        hearing(h, "item_2")
        await h.settle(0.5)
        turnEnds(h, "item_2", "Aster, and what about tomorrow?", response: "resp_2")
        audible(h, "resp_2", says: "Also at eight.")
        h.server(.responseDone(responseId: "resp_2", status: "completed", functionCalls: []))
        await h.settle(0.6)
        playedOut(h, "resp_2")
        await h.wait(seconds: 3) { self.contexts(h).count > before }
        XCTAssertEqual(contexts(h).count, before + 1, "it goes with his next turn's context")
        XCTAssertFalse(contexts(h).last?.contains("Lens shows") ?? true, "without the card")
    }

    /// What ended goes right before the phone's own create too (a tool's continuation here): that reply reads the card
    /// gone, and his next reply then reads the same prompt, cached. At af8107a the once-per-turn hold kept it from the
    /// create as well, so the phone's reply read a card that had left the lens.
    func testWhatEndedGoesRightBeforeThePhonesOwnCreate() async {
        let h = await harness()
        defer { h.cleanUp() }
        hearing(h, "item_1")
        await h.settle(0.5)
        turnEnds(h, "item_1", "Aster, when does the library close today?", response: "resp_1")
        let call = card("call_c1", "Closes 20:00", in: "resp_1")
        h.server(.functionCallArgumentsDone(call))
        audible(h, "resp_1", says: "At eight tonight.")
        h.server(.responseDone(responseId: "resp_1", status: "completed", functionCalls: [call]))
        await h.settle(0.8)
        playedOut(h, "resp_1")
        await quiet(h, for: 1.6)
        XCTAssertTrue(contexts(h).last?.contains("Closes 20:00") ?? false, "setup: the turn's context named the card")
        h.lens.clearCard(id: nil, reason: "ttl")
        await idle(h, 1.5)
        let before = order(h).count
        XCTAssertTrue(contexts(h).last?.contains("Closes 20:00") ?? false, "setup: the card leaving is still held")
        h.tools.requestResponse(reason: "tools", instructions: nil)
        XCTAssertEqual(Array(order(h).dropFirst(before)), ["context", "create"], "it goes right before the create")
        XCTAssertFalse(contexts(h).last?.contains("Lens shows") ?? true, "the reply reads the card gone")
    }

    /// The skeptic's must-fix 2: he switches "private details: lens only" on (the line that allowed them aloud goes) on
    /// the phone while Aster speaks, then talks over the end of her reply: the reply to him reads the change. At af8107a
    /// the change waited for a free floor that never came before his barge-in.
    func testAPrivacyChangeWhileAsterSpeaksReachesTheReplyToHisBargeIn() async {
        let h = await harness { h in
            var x = h.conversation.experience
            x.privateToLens = false
            h.conversation.experience = x
        }
        defer { h.cleanUp() }
        XCTAssertTrue(contexts(h).last?.contains(DiscretionPolicy.privateAloudContextLine) ?? false, "setup: aloud allowed")
        hearing(h, "item_1")
        await h.settle(0.8)
        turnEnds(h, "item_1", "Aster, how tall is the cathedral?", response: "resp_1")
        audible(h, "resp_1", says: "About seventy metres to the top of its central tower, one of the tallest in the north.")
        await h.settle(0.3)
        var x = h.conversation.experience
        x.privateToLens = true
        h.conversation.experience = x
        XCTAssertFalse(contexts(h).last?.contains(DiscretionPolicy.privateAloudContextLine) ?? true,
                       "at once, while Aster speaks")
        await h.settle(1.6)
        hearing(h, "item_2")   // he talks over her, 1.6 s after the switch
        await h.settle(1.0)
        let read = contexts(h).last ?? ""
        h.server(.speechStopped(itemId: "item_2", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_2"))
        XCTAssertFalse(read.contains(DiscretionPolicy.privateAloudContextLine),
                       "the reply to his barge-in reads private details as lens only")
    }

    /// The same switch flipped while he is talking (1.5 s before he stops): his reply reads it.
    func testAPrivacyChangeWhileHeTalksReachesHisReply() async {
        let h = await harness { h in
            var x = h.conversation.experience
            x.privateToLens = false
            h.conversation.experience = x
        }
        defer { h.cleanUp() }
        XCTAssertTrue(contexts(h).last?.contains(DiscretionPolicy.privateAloudContextLine) ?? false, "setup: aloud allowed")
        hearing(h, "item_1")
        await h.settle(0.3)
        var x = h.conversation.experience
        x.privateToLens = true
        h.conversation.experience = x
        await h.settle(1.5)
        let read = contexts(h).last ?? ""
        turnEnds(h, "item_1", "Aster, what's my locker number?", response: "resp_1")
        XCTAssertFalse(read.contains(DiscretionPolicy.privateAloudContextLine), "his reply reads private details as lens only")
    }

    /// Quiet mode switched on while Aster speaks: its context goes at once, with its own session.update. A pin: this held
    /// before and at af8107a.
    func testQuietGoesAtOnceEvenWhileAsterSpeaks() async {
        let h = await harness { h in
            // The call's options (quiet changes the session's output modalities, which need them).
            h.conversation.options = VoiceCallOptions(model: .mini, vad: .server500, audioConfig: .c1)
        }
        defer { h.cleanUp() }
        hearing(h, "item_1")
        await h.settle(0.8)
        turnEnds(h, "item_1", "Aster, how tall is the cathedral?", response: "resp_1")
        audible(h, "resp_1", says: "About seventy metres.")
        let before = contexts(h).count
        h.conversation.setQuiet(true, source: .phone)
        XCTAssertEqual(contexts(h).count, before + 1, "at once")
        XCTAssertTrue(contexts(h).last?.contains(DiscretionPolicy.quietContextLine) ?? false)
    }

    /// The skeptic's should-fix 3: he moves the card himself (the lens's Next, `cardChanged`) while Aster speaks, then
    /// talks over her end: the reply to him reads the page he is on ("the second one", "save that"). Before this round the
    /// context went at once; at af8107a it waited for a free floor that never came before his barge-in.
    func testAPageTurnWhileAsterSpeaksReachesTheReplyToHisBargeIn() async {
        let h = await harness()
        defer { h.cleanUp() }
        hearing(h, "item_1")
        await h.settle(0.8)
        turnEnds(h, "item_1", "Aster, how tall is the cathedral?", response: "resp_1")
        audible(h, "resp_1", says: "About seventy metres to the top of its central tower, one of the tallest in the north.")
        // A new page reaches the lens (it stands in for Next on a two-page card), and the lens reports the move.
        let sent = await h.lens.presentAppCard(.answer(hero: "Opens 09:00", lines: ["Synthetic Street"], provenance: nil),
                                               rail: LensRail(.speaking, primary: .done))
        XCTAssertTrue(sent.sent, "setup: the page is on the lens")
        await h.settle(0.3)
        let shows = h.lens.lensShowsSummary ?? ""
        XCTAssertFalse(shows.isEmpty, "setup: the lens names the page")
        h.conversation.handle(lensEvent: .cardChanged(frameId: sent.cardId ?? "f", reason: "next"))
        XCTAssertTrue(contexts(h).last?.contains(shows) ?? false, "at once, while Aster speaks")
        await h.settle(0.6)
        hearing(h, "item_2")
        await h.settle(0.8)
        let read = contexts(h).last ?? ""
        h.server(.speechStopped(itemId: "item_2", audioEndMs: nil))
        h.server(.responseCreated(responseId: "resp_2"))
        XCTAssertTrue(read.contains(shows), "the reply to his barge-in reads the page he is looking at")
    }

    /// The skeptic's should-fix 5: "go off the record" on the phone reaches the model at once, whatever the floor (here
    /// while Aster speaks): the schedule line, which Memory off the record removes, is gone from the context. Before (at
    /// 4e8fe42 too) the phone's toggle asked for no context at all.
    func testOffTheRecordFromThePhoneReachesTheModelAtOnce() async {
        let h = await harness { h in
            h.conversation.addOns.scheduleLine = { _ in "Schedule: next 10:00 ML lecture." }
        }
        defer { h.cleanUp() }
        XCTAssertTrue(contexts(h).last?.contains("Schedule: next 10:00") ?? false, "setup: the schedule line is there")
        hearing(h, "item_1")
        await h.settle(0.5)
        turnEnds(h, "item_1", "Aster, how tall is the cathedral?", response: "resp_1")
        audible(h, "resp_1", says: "About seventy metres.")
        h.conversation.setOffRecord(true)
        XCTAssertFalse(contexts(h).last?.contains("Schedule: next 10:00") ?? true, "at once, while Aster speaks")
    }

    /// The same said to Aster ("Aster, off the record." on the vault path): its words land as the reply to them starts,
    /// and the context goes at once, whatever the floor. At af8107a it waited for a free floor (on 4e8fe42, 1 s).
    func testOffTheRecordByVoiceReachesTheModelAtOnce() async {
        let h = await harness { h in
            h.conversation.addOns.scheduleLine = { _ in "Schedule: next 10:00 ML lecture." }
            h.tools.memoryPath = .vault
        }
        defer { h.cleanUp() }
        XCTAssertTrue(contexts(h).last?.contains("Schedule: next 10:00") ?? false, "setup: the schedule line is there")
        hearing(h, "item_1")
        await h.settle(0.5)
        turnEnds(h, "item_1", "Aster, off the record.", response: "resp_1")
        XCTAssertTrue(h.conversation.offRecord, "setup: the voice act ran")
        XCTAssertFalse(contexts(h).last?.contains("Schedule: next 10:00") ?? true, "at once, while the reply runs")
    }

    /// The skeptic's nit: typed text (and C2's recognised text) creates its reply on the phone; an owed change goes right
    /// before that create, as before the router's. Before, the create went first and the change after it.
    func testTypedTextReadsTheContextOwedBeforeItsCreate() async {
        let h = await harness()
        defer { h.cleanUp() }
        let before = order(h).count
        h.tools.handleCompleted([search("call_q1", "Pret flat white price", in: "resp_0")], responseHadAudio: true)
        await h.wait(seconds: 0.6) { !h.records("task_board").isEmpty }
        XCTAssertFalse(h.records("task_board").isEmpty, "setup: the board has the search")
        XCTAssertEqual(order(h).count, before, "setup: inside the 1 s the change settles for")
        h.conversation.submitText("Aster, and how much is a latte there?")
        XCTAssertEqual(Array(order(h).dropFirst(before)), ["context", "create"],
                       "the owed context goes right before the typed turn's create")
        XCTAssertTrue(contexts(h).last?.contains("\"Pret flat white price\" \u{2014} running") ?? false,
                      "with the search the reply may be asked about")
    }
}

// MARK: - S1034 (findings #7, #8 of the 27 Oct review): how long Aster talks, and the search before any words

extension FastReplyContextHostTests {
    /// Finding #7 (27 Oct: 12 of 46 replies ran 150 characters or more and the wearer talked over Aster 13 times in 11
    /// minutes): through the controller, every context the model reads asks for short spoken answers, in the default mode
    /// and after a switch to strict, in the phone's block (after the bare-name rule, before the quiet rule), once.
    /// Instruction text only; what it does to reply lengths is measured on the glasses, not here.
    func testWhatTheModelReadsAsksForShortSpokenAnswersInBothModes() async throws {
        let rule = "Keep spoken answers short: about two sentences, unless the user asks for more detail. Never read out a "
            + "list: give the one or two that matter most and ask \"Want more?\" (results you are told to give each of, "
            + "and options the user asked to compare, are not a list). If you are still unsure after looking it up, or "
            + "it cannot be looked up, say so in one sentence."
        let h = await harness()
        defer { h.cleanUp() }
        func check(_ text: String, _ tag: String) throws {
            XCTAssertEqual(text.components(separatedBy: rule).count - 1, 1, tag)
            let length = try XCTUnwrap(text.range(of: "\n" + rule + "\n"), tag)
            let bare = try XCTUnwrap(text.range(of: "If the user says only your name", options: .backwards), tag)
            let quiet = try XCTUnwrap(text.range(of: "If the user only asks you to stop", options: .backwards), tag)
            XCTAssertTrue(bare.upperBound <= length.lowerBound && length.upperBound <= quiet.lowerBound, tag)
            XCTAssertFalse(text.contains("Respond when the user says \"Aster\"."), "\(tag): the server's own block is cut")
            // S1034 fix-up: unsure only after a lookup, or when it cannot be looked up; never instead of a search.
            XCTAssertFalse(text.contains("If you are unsure of an answer"), "\(tag): never unsure before a lookup")
        }
        let first = try XCTUnwrap(contexts(h).last, "setup: the call's first context went")
        try check(first, "default")
        let before = contexts(h).count
        var x = h.conversation.experience
        x.strictMode = true
        h.conversation.experience = x
        await h.wait(seconds: 4) { self.contexts(h).count > before }
        let strict = try XCTUnwrap(contexts(h).last, "setup: the strict rules went")
        XCTAssertTrue(strict.contains("Mode: " + AddressingRules.modeLine(strict: true)), "setup: strict")
        try check(strict, "strict")
    }
}

extension FastReplyContextHostTests {
    /// Finding #8 (27 Oct: on every lookup the search started 0.9-2.0 s after the wearer stopped talking, after the
    /// model's spoken preamble): through the controller, the lookup rules the model reads open with the search before any
    /// words, once, after the addressing check. Instruction text only; the time from the wearer's last word to the search
    /// starting is measured on the glasses, not here.
    func testWhatTheModelReadsAsksForTheSearchBeforeAnyWords() async throws {
        let rule = "- When you search, call quick_search (or research) before any spoken words, then say at most one "
            + "short line (\"Checking.\"). Recall first, asking for a missing name, and saying the part a result already "
            + "covers still follow the rules below."
        let h = await harness()
        defer { h.cleanUp() }
        let text = try XCTUnwrap(contexts(h).last, "setup: the call's first context went")
        XCTAssertEqual(text.components(separatedBy: rule).count - 1, 1)
        XCTAssertTrue(text.contains("\n# Lookups\n" + rule + "\n"), "it opens the lookup rules")
        let check = try XCTUnwrap(text.range(of: "Before every reply, check silently"))
        let lookup = try XCTUnwrap(text.range(of: rule))
        XCTAssertTrue(check.upperBound <= lookup.lowerBound, "the addressing check is read first")
        // S1034 fix-up: never an unconditional search before recall or the name; those rules still follow it.
        XCTAssertFalse(text.contains("before you say anything"))
        let never = try XCTUnwrap(text.range(of: "Never search without it.", options: .backwards))
        XCTAssertTrue(lookup.upperBound <= never.lowerBound, "the recall and name rules follow it")
    }
}
