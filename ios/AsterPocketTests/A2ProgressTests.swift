// Patch A2 X2 visible progress (PATCH_A2_PLAN P4).
// Pure: the phase words, the "So far" block, the several-search group rules, the work banner frames
// and the repaint governor's phase class, including a replay of a research stream. Times are literals.
// Nothing here is a hardware claim (cadence on the glasses is [HW H4]).

import XCTest

final class A2ProgressTests: XCTestCase {
    // MARK: Phase words (facts only)

    func testPhaseWords() {
        // The words themselves (a 24-character row); the active width table may drop the topic further.
        let wide: (String) -> Bool = { $0.count <= 24 }
        XCTAssertEqual(ProgressCopy.line("Searching", topic: "Pret menu", tail: nil, fits: wide), "Searching · Pret menu")
        XCTAssertEqual(ProgressCopy.line("Searching", topic: "Costa", tail: "2 in", fits: wide), "Searching · Costa · 2 in")
        XCTAssertEqual(ProgressCopy.line("Still checking", topic: "Pret menu", tail: nil, fits: wide), "Still checking · Pret",
                       "the topic is cut at a word")
        XCTAssertEqual(ProgressCopy.line("Reading sources", topic: "Supercalifragilistic", tail: nil, fits: wide), "Reading sources",
                       "a topic that does not fit is dropped, never cut mid-word")
        XCTAssertEqual(ProgressPhase.searching(topic: "Pret", inHand: 0).text, "Searching · Pret")
        XCTAssertEqual(ProgressPhase.working(topic: "trains").text, "Working · trains")
        XCTAssertEqual(ProgressPhase.comparing(count: 3).text, "Comparing 3 results")
        XCTAssertEqual(ProgressPhase.checkingMaths.text, "Checking the maths")
    }

    func testPhaseWordsFitTheBannerRowAndNeverCutTheCount() {
        let topics = ["", "x", "Pret menu", "trains to Leeds tomorrow morning", "Supercalifragilisticexpialidocious"]
        for t in topics {
            let phases: [ProgressPhase] = [.searching(topic: t, inHand: 0), .searching(topic: t, inHand: 3), .stillChecking(topic: t),
                                           .working(topic: t), .readingSources(topic: t), .comparing(count: 3), .checkingMaths]
            for p in phases {
                XCTAssertTrue(ProgressCopy.bannerFits(p.text), "\(p.text) must fit one banner row")
                XCTAssertEqual(LensFrames.iconBodyFitted(p.text), p.text, "the phone never ellipsizes the phase words")
                XCTAssertFalse(p.text.hasSuffix("·"), p.text)
            }
            XCTAssertTrue(ProgressPhase.searching(topic: t, inHand: 3).text.hasSuffix("3 in"))
            XCTAssertTrue(ProgressPhase.readingSources(topic: t).text.hasPrefix("Reading sources"))
        }
    }

    func testResearchStages() {
        XCTAssertEqual(ProgressPhase.research(stage: "thinking", topic: "t"), .working(topic: "t"))
        XCTAssertEqual(ProgressPhase.research(stage: "searching", topic: "t"), .readingSources(topic: "t"))
        XCTAssertEqual(ProgressPhase.research(stage: "calculating", topic: "t"), .checkingMaths)
        XCTAssertNil(ProgressPhase.research(stage: "percent_42", topic: "t"), "an unknown stage invents nothing")
    }

    func testQuickPhase() {
        XCTAssertEqual(ProgressPhase.quick(topic: "Pret", elapsed: 2, inHand: 0, total: 1), .searching(topic: "Pret", inHand: 0))
        XCTAssertEqual(ProgressCopy.stillCheckingAfter, QuickDeadline.stillCheckingAfter, "one 8 s mark for voice and lens")
        XCTAssertEqual(ProgressPhase.quick(topic: "Pret", elapsed: 8, inHand: 0, total: 1), .stillChecking(topic: "Pret"))
        XCTAssertEqual(ProgressPhase.quick(topic: "Pret", elapsed: 3, inHand: 1, total: 1), .searching(topic: "Pret", inHand: 0),
                       "a single check never shows a count")
        XCTAssertEqual(ProgressPhase.quick(topic: "Costa", elapsed: 3, inHand: 2, total: 3), .searching(topic: "Costa", inHand: 2))
        XCTAssertEqual(ProgressPhase.quick(topic: "Costa", elapsed: 9, inHand: 0, total: 3), .stillChecking(topic: "Costa"))
    }

    func testComparingNeedsTwoResultsInHand() {
        XCTAssertNil(ProgressPhase.comparing(resultsInHand: 0))
        XCTAssertNil(ProgressPhase.comparing(resultsInHand: 1))
        XCTAssertEqual(ProgressPhase.comparing(resultsInHand: 3), .comparing(count: 3))
    }

    // MARK: So far

    func testLatestFinishedSentence() {
        XCTAssertNil(ProgressCopy.latestFinishedSentence("The flat white is £3.40"))
        XCTAssertEqual(ProgressCopy.latestFinishedSentence("A flat white at Pret costs £3.40 today. The oat"),
                       "A flat white at Pret costs £3.40 today.", "a decimal point is not a sentence end")
        XCTAssertEqual(ProgressCopy.latestFinishedSentence("First it was cheap there. Then it costs £4.50 now.\nMore"),
                       "Then it costs £4.50 now.")
        XCTAssertNil(ProgressCopy.latestFinishedSentence("OK. Yes. "), "too short to be worth a repaint")
    }

    func testSoFarLines() {
        let lines = ProgressCopy.soFarLines("A flat white at Pret costs £3.40 in London stores and £3.20 elsewhere in the UK today.")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines.allSatisfy(ProgressCopy.plateLineFits), "\(lines)")
        XCTAssertTrue(lines[1].hasSuffix("…"), "a cut sentence says so")
        XCTAssertEqual(ProgressCopy.soFarLines("Short and done."), ["Short and done."])
        let wide = ProgressCopy.soFarLines("A flat white at Pret costs £3.40 today.", fits: { $0.count <= 26 })
        XCTAssertEqual(wide, ["A flat white at Pret costs", "£3.40 today."])
    }

    func testSoFarBookReplacesAtMostEveryThreeSeconds() {
        var book = SoFarBook()
        XCTAssertNil(book.add("Prices vary by store", now: 0), "no finished sentence yet")
        XCTAssertEqual(book.add(" and city centre. Next", now: 0.5), ProgressCopy.soFarLines("Prices vary by store and city centre."))
        XCTAssertNil(book.add(" one is the cheapest option here. And", now: 1.5), "within 3 s nothing repaints")
        XCTAssertEqual(book.add(" more", now: 3.6), ProgressCopy.soFarLines("Next one is the cheapest option here."),
                       "replaced by the latest sentence, never appended")
        XCTAssertNil(book.add(" text", now: 7), "the same sentence is not sent again")
    }

    // MARK: Several quick checks in one turn

    func testQuickGroupRules() {
        XCTAssertTrue(QuickGroup.joins(leadBatch: 4, leadRunning: true, batch: 4, members: 1, max: 3))
        XCTAssertTrue(QuickGroup.joins(leadBatch: 4, leadRunning: true, batch: 4, members: 2, max: 3))
        XCTAssertFalse(QuickGroup.joins(leadBatch: 4, leadRunning: true, batch: 4, members: 3, max: 3), "at most 3")
        XCTAssertFalse(QuickGroup.joins(leadBatch: 4, leadRunning: true, batch: 5, members: 1, max: 3), "a later turn supersedes")
        XCTAssertFalse(QuickGroup.joins(leadBatch: 4, leadRunning: false, batch: 4, members: 1, max: 3))
        XCTAssertFalse(QuickGroup.joins(leadBatch: nil, leadRunning: false, batch: 4, members: 0, max: 3))
        XCTAssertFalse(QuickGroup.joins(leadBatch: 0, leadRunning: true, batch: 0, members: 1, max: 3), "no batch, no group")
        XCTAssertTrue(QuickGroup.waiting(siblingsDone: [true, false], now: 5, leadStartedAt: 0, leadDeadline: 15))
        XCTAssertFalse(QuickGroup.waiting(siblingsDone: [true, false], now: 15, leadStartedAt: 0, leadDeadline: 15))
        XCTAssertFalse(QuickGroup.waiting(siblingsDone: [true, true], now: 5, leadStartedAt: 0, leadDeadline: 15))
    }

    func testGroupFailureLineDoesNotTakeOverTheReply() {
        let line = QuickGroup.failureMessage(callId: "c2", query: "Costa flat white", code: "timeout")
        XCTAssertTrue(line.hasPrefix(QuickMessage.frame))
        XCTAssertFalse(line.contains("Say only"))
        XCTAssertTrue(line.contains("other results"))
        XCTAssertTrue(QuickGroup.compareNote(count: 3).contains("3 quick results"))
    }

    // MARK: Banner frames

    private func snapshot(work: LensWorkSlot?, voice: VoiceState = .listening, now: Double = 5) -> LensStateSnapshot {
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = voice
        s.workSlotEnabled = true
        s.work = work
        s.now = now
        return s
    }

    private func slot(phase: ProgressPhase? = nil, soFar: [String] = [], shown: Bool = true) -> LensWorkSlot {
        LensWorkSlot(taskId: "q1", lane: .search, topic: "Pret menu", since: 0, bannerShown: shown, phase: phase, soFar: soFar)
    }

    func testBannerUsesThePhaseWords() {
        // Patch M4 (visuals-m4 SPEC §5): the query never reaches the lens: the verb alone without a task label.
        XCTAssertEqual(slot().bannerText, "Searching", "no phase: the tool verb")
        let f = LensFrameDeriver.bannerFrame(snapshot(work: slot(phase: .searching(topic: "Pret", inHand: 0))), lift: 0)
        guard case .working(let text)? = f?.content else { return XCTFail("\(String(describing: f))") }
        XCTAssertEqual(text, "Searching", "Patch M4: the phase words without the query (no task label here)")
        XCTAssertEqual(f?.id, LensFrames.workingCardId)
        XCTAssertEqual(f?.rail, LensFrames.workingRail)
    }

    func testSoFarShowsOnlyOnceTheBannerIsUp() {
        let lines = ["A flat white costs", "£3.40 at Pret."]
        let before = LensFrameDeriver.bannerFrame(snapshot(work: slot(phase: .readingSources(topic: "Pret"), soFar: lines, shown: false)), lift: 0)
        guard case .working? = before?.content else { return XCTFail("the first banner is the one-row banner") }
        let after = LensFrameDeriver.bannerFrame(snapshot(work: slot(phase: .readingSources(topic: "Pret"), soFar: lines)), lift: 0)
        guard case .answer(let hero, let body, let prov)? = after?.content else { return XCTFail() }
        XCTAssertEqual(hero, "So far")
        XCTAssertEqual(body, lines)
        XCTAssertEqual(prov?.text, ProgressPhase.readingSources(topic: "Pret").text)
        XCTAssertEqual(after?.id, LensFrames.workingCardId)
        XCTAssertEqual(after?.rail, LensFrames.workingRail, "Hide · Cancel stay")
        XCTAssertLessThanOrEqual(CardValidator.visibleCharacters(after!.content!), LensBudget.card)
    }

    func testResultCardReplacesTheBannerInOneStep() {
        var s = snapshot(work: slot(phase: .comparing(count: 3)))
        let banner = LensFrameDeriver.frame(for: s)
        let card = LensFrames.answer(id: "c_1", hero: "£3.40", lines: ["Pret is cheapest"])
        s.card = LensCardSlot(card: card, sentAt: 5, pinned: false)
        let next = LensFrameDeriver.frame(for: s)
        XCTAssertEqual(next?.id, "c_1", "a card outranks the banner")
        XCTAssertEqual(LensChange.classify(from: banner, to: next!, asterAudio: false), .content, "sent at once, no ✓ step")
    }

    // MARK: Governor phase class

    private func banner(_ text: String, rail: LensRail = LensFrames.workingRail, note: LensNote? = nil) -> LensFrame {
        var f = LensFrames.working(id: LensFrames.workingCardId, text: text)
        f.rail = rail
        f.note = note
        return f
    }

    private func decide(_ g: inout LensRepaintGovernor, _ next: LensFrame, shown: LensFrame?, at t: Double,
                        resend: Bool = false) -> LensRepaintGovernor.Decision {
        g.decide(next: next, shown: shown, inFlight: nil, waiting: nil, asterAudio: false, holdReleased: false,
                 explicitResend: resend, now: t)
    }

    func testPhaseChangeIsItsOwnClass() {
        let a = banner("Searching · Pret menu")
        let b = banner("Still checking · Pret")
        XCTAssertEqual(LensChange.classify(from: a, to: b, asterAudio: false), .phase)
        XCTAssertEqual(LensChange.phase.frameClass, .content)
        XCTAssertEqual(LensChange.phase.why, "phase")
        // A rail change with it is a real (mic / control) change: not paced as a phase.
        let speaking = banner("Still checking · Pret", rail: LensFrames.speakingRail)
        XCTAssertNotEqual(LensChange.classify(from: a, to: speaking, asterAudio: true), .phase)
        // Another frame id is never a phase change.
        XCTAssertNotEqual(LensChange.classify(from: LensFrames.answer(id: "c_1", hero: "x"), to: b, asterAudio: false), .phase)
    }

    func testPhaseChangesArePacedTwoSecondsLatestWins() {
        var g = LensRepaintGovernor()
        let state = LensFrames.state(LensFrames.listeningRail, cls: .micTruth)
        let first = banner("Working · trains")
        XCTAssertEqual(decide(&g, first, shown: state, at: 10), .sendNow(.content), "the banner appears at once")
        g.noteSent(at: 10)
        let second = banner("Reading sources · trains")
        XCTAssertEqual(decide(&g, second, shown: first, at: 10.4), .sendAt(12, .phase))
        let third = banner("Checking the maths")
        XCTAssertEqual(decide(&g, third, shown: first, at: 11), .sendAt(12, .phase), "latest wins, same slot")
        XCTAssertEqual(decide(&g, third, shown: first, at: 12), .sendNow(.phase))
        g.noteSent(at: 12)
        XCTAssertEqual(decide(&g, banner("Working · trains"), shown: third, at: 12.5), .sendAt(14, .phase))
        XCTAssertEqual(decide(&g, banner("Working · trains"), shown: third, at: 13, resend: true), .sendNow(.phase),
                       "an explicit re-send is never held")
    }

    func testMicTruthStillGoesAtOnceOverABanner() {
        var g = LensRepaintGovernor()
        let a = banner("Working · trains")
        _ = decide(&g, a, shown: nil, at: 10)
        g.noteSent(at: 10)
        var closed = banner("Reading sources · trains", rail: LensFrames.bannerMicOffRail)
        closed.cls = .micTruth
        guard case .sendNow = decide(&g, closed, shown: a, at: 10.3) else { return XCTFail("mic truth is never paced") }
    }

    /// Replay of a research stream (status / delta events at stream times) through the router's rules and
    /// the governor: every sent banner is a phase that happened, at most one phase repaint per 2 s, and
    /// the last phase is the one on the lens at the end.
    func testReplayResearchStream() {
        enum Event { case stage(String), delta(String) }
        let events: [(Double, Event)] = [
            (0.0, .stage("thinking")), (0.3, .stage("searching")), (0.9, .delta("Trains to Leeds leave King's Cross ")),
            (1.4, .delta("every 30 minutes today. The next")), (2.2, .stage("calculating")), (2.6, .delta(" one is at 14:03. ")),
            (3.1, .stage("searching")), (4.9, .delta("Fares start at £39.50 off-peak. ")), (6.0, .stage("calculating")),
        ]
        var g = LensRepaintGovernor()
        var phase: ProgressPhase?
        var book = SoFarBook()
        var soFar: [String] = []
        var shown: LensFrame? = LensFrames.state(LensFrames.listeningRail, cls: .micTruth)
        var sends: [(Double, LensFrame)] = []
        var happened: Set<String> = []
        func derive(at t: Double) -> LensFrame {
            let w = LensWorkSlot(taskId: "r1", lane: .research, topic: "trains", since: 0, bannerShown: !sends.isEmpty,
                                 phase: phase, soFar: soFar)
            var s = LensStateSnapshot()
            s.availability = .available
            s.voice.voice = .listening
            s.workSlotEnabled = true
            s.work = w
            s.now = max(t, 0.7)
            return LensFrameDeriver.frame(for: s)!
        }
        func offer(_ f: LensFrame, at t: Double) {
            switch g.decide(next: f, shown: shown, inFlight: nil, waiting: nil, asterAudio: false, holdReleased: false,
                            explicitResend: false, now: t) {
            case .sendNow:
                sends.append((t, f)); shown = f; g.noteSent(at: t)
            case .sendAt, .skip:
                break
            }
        }
        var t = 0.7
        var i = 0
        while t <= 10 {
            while i < events.count, events[i].0 <= t {
                switch events[i].1 {
                case .stage(let st):
                    if let p = ProgressPhase.research(stage: st, topic: "trains") { phase = p }
                case .delta(let d):
                    if let lines = book.add(d, now: events[i].0) { soFar = lines }
                }
                i += 1
            }
            let f = derive(at: t)
            happened.insert(Self.words(f))
            offer(f, at: t)
            t = (t * 10 + 1).rounded() / 10
        }
        XCTAssertGreaterThanOrEqual(sends.count, 3)
        let phaseSends = sends.dropFirst()
        var last: Double?
        for (at, f) in phaseSends {
            if let last { XCTAssertGreaterThanOrEqual(at - last, LensRepaintGovernor.phaseInterval - 1e-9, "≤ 1 phase repaint per 2 s") }
            last = at
            XCTAssertTrue(happened.contains(Self.words(f)), "no frame for a phase that did not happen: \(Self.words(f))")
        }
        XCTAssertEqual(Self.words(shown!), Self.words(derive(at: 10)), "the lens ends on the latest state")
    }

    private static func words(_ f: LensFrame) -> String {
        guard let c = f.content else { return "" }
        return CardText.lines(of: c).joined(separator: "|") + {
            if case .answer(_, _, let p) = c { return "|" + (p?.text ?? "") }
            return ""
        }()
    }
}
