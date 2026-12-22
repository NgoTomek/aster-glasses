// Build B package T (BUILD_B_PLAN §3.4; TASKS spec §2.4, §10.2 "ActivityPanelTests" / "PanelCadenceTests"):
// the idle Activity panel derived by the real LensFrameDeriver, its rail, the card-frame summary note, and
// its repaint cadence through the real LensRepaintGovernor on a virtual clock. Pure; no hardware.

import XCTest

final class PanelTests: XCTestCase {
    private func board(_ events: [TaskEvent]) -> [TaskItem] {
        events.reduce(TaskBoard()) { $0.apply($1) }.items
    }

    private func started(_ id: String, _ kind: TaskKind = .quick, _ query: String = "weather Leeds", at t: Double = 0) -> TaskEvent {
        .started(id: id, kind: kind, query: query, at: t, promotedFrom: nil)
    }

    private func snapshot(_ voice: VoiceState = .listening, tasks: [TaskItem], now: Double = 10,
                          enabled: Bool = true) -> LensStateSnapshot {
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = voice
        s.voice.tasks = tasks
        s.now = now
        s.taskBoardEnabled = enabled
        s.workSlotEnabled = true
        return s
    }

    // MARK: Derivation

    func testPanelOnRestingFramesWithLines() throws {
        let tasks = board([started("a"), started("b", .longerLook, "trains to Leeds")])
        let f = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(tasks: tasks)))
        XCTAssertEqual(f.id, LensFrameDeriver.panelFrameId)
        guard case .activity(let lines)? = f.content else { return XCTFail("no panel") }
        XCTAssertEqual(lines.map(\.taskId), ["a", "b"])
        XCTAssertTrue(f.stackedRail)
        XCTAssertEqual(f.rail?.word, .listening)
        XCTAssertEqual(f.rail?.primary, .pause, "the primary stays the state's own")
        XCTAssertNil(f.rail?.secondary, "two running: no lens Cancel (which one would be ambiguous)")
        for voice: VoiceState in [.paused(.userPinch), .standby] {
            let g = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(voice, tasks: tasks)))
            XCTAssertEqual(g.id, LensFrameDeriver.panelFrameId)
            XCTAssertEqual(g.rail?.primary, .talk)
            XCTAssertEqual(g.rail?.word, .micOff)
        }
    }

    func testNoPanelWithTheBoardOffOrNoLines() throws {
        let tasks = board([started("a")])
        XCTAssertNil(LensFrameDeriver.frame(for: snapshot(tasks: tasks, enabled: false))?.content)
        XCTAssertNil(LensFrameDeriver.frame(for: snapshot(tasks: [], enabled: true))?.content)
        let cancelled = board([started("a"), .cancelled(id: "a", reason: .wearer, at: 1)])
        XCTAssertNil(LensFrameDeriver.frame(for: snapshot(tasks: cancelled))?.content)
    }

    func testSecondTargetPriority() {
        XCTAssertEqual(LensFrameDeriver.panelSecondTarget(board([started("a")])), .cancel)
        XCTAssertNil(LensFrameDeriver.panelSecondTarget(board([started("a", .look)])), "a look's Cancel is its own card")
        XCTAssertNil(LensFrameDeriver.panelSecondTarget(board([started("a"), started("b")])))
        let ready = board([started("a"), started("b"), .finished(id: "a", result: TaskResultRef(key: "a"), at: 3)])
        XCTAssertEqual(LensFrameDeriver.panelSecondTarget(ready), .open, "Open beats Cancel")
        let opened = board([started("a"), .finished(id: "a", result: TaskResultRef(key: "a"), at: 3), .opened(id: "a")])
        XCTAssertNil(LensFrameDeriver.panelSecondTarget(opened))
    }

    func testOpenOnTheRestingRail() throws {
        let tasks = board([started("a"), .finished(id: "a", result: TaskResultRef(key: "a"), at: 3)])
        let f = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.paused(.userPinch), tasks: tasks)))
        XCTAssertEqual(f.rail?.primary, .talk)
        XCTAssertEqual(f.rail?.secondary, .open)
        guard case .activity(let lines)? = f.content else { return XCTFail("no panel") }
        XCTAssertEqual(lines.first?.glyph, .checkmarkCircle)
    }

    func testCardFramesCarryTheSummaryNoteNotThePanel() throws {
        var s = snapshot(tasks: board([started("a"), started("b"), .finished(id: "a", result: TaskResultRef(key: "a"), at: 3)]))
        let card = LensFrames.answer(id: "c_1", hero: "Rain from 3 pm")
        s.card = LensCardSlot(card: card, sentAt: 5, pinned: false)
        let f = try XCTUnwrap(LensFrameDeriver.frame(for: s))
        XCTAssertEqual(f.id, "c_1")
        XCTAssertEqual(f.note?.text, "1 running \u{00B7} 1 ready")
        XCTAssertEqual(f.note?.glyph, .globeWesternHemisphere)
    }

    func testPanelSurvivesHearingAndSpeakingWithoutFlapping() throws {
        let tasks = board([started("a")])
        var s = snapshot(.hearing, tasks: tasks)
        s.voice.addressedTurn = true
        let hearing = try XCTUnwrap(LensFrameDeriver.frame(for: s))
        let speaking = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.speaking, tasks: tasks)))
        let listening = try XCTUnwrap(LensFrameDeriver.frame(for: snapshot(.listening, tasks: tasks)))
        XCTAssertEqual(hearing.content, listening.content)
        XCTAssertEqual(speaking.content, listening.content)
        XCTAssertEqual(speaking.rail?.primary, .stop, "T4: Stop whenever Aster talks")
    }

    func testMemoRecordingFrameKeepsItsREC() throws {
        var s = snapshot(tasks: board([started("m", .memo, "voice memo")]))
        s.voice.memo = MemoLensState(since: 0)
        let f = try XCTUnwrap(LensFrameDeriver.frame(for: s))
        XCTAssertEqual(f.rail?.word, .recording)
        XCTAssertTrue(f.note?.text.contains("REC") == true)
    }

    // MARK: Cadence (governor)

    private func panel(_ tasks: [TaskItem], voice: VoiceState = .listening, now: Double) -> LensFrame {
        LensFrameDeriver.frame(for: snapshot(voice, tasks: tasks, now: now))!
    }

    func testIdenticalPanelIsNeverResent() {
        var g = LensRepaintGovernor()
        let p = panel(board([started("a")]), now: 10)
        XCTAssertEqual(g.decide(next: p, shown: p, inFlight: nil, waiting: nil, asterAudio: false, holdReleased: false,
                                explicitResend: false, now: 11), .skip("identical_onscreen"))
    }

    func testLineChangesWaitForTheFiveSecondWindow() {
        var g = LensRepaintGovernor()
        let one = panel(board([started("a")]), now: 10)
        let two = panel(board([started("a"), started("b", .longerLook, "trains")]), now: 11)
        g.notePanelSent(at: 10)
        g.noteSent(at: 10)
        XCTAssertEqual(g.decide(next: two, shown: one, inFlight: nil, waiting: nil, asterAudio: false, holdReleased: false,
                                explicitResend: false, now: 11), .sendAt(15, .panel))
        XCTAssertEqual(g.decide(next: two, shown: one, inFlight: nil, waiting: nil, asterAudio: false, holdReleased: false,
                                explicitResend: false, now: 15), .sendNow(.panel))
        XCTAssertEqual(LensChange.panel.frameClass, .cosmetic)
    }

    func testAWearerCancelGoesAtOnce() {
        var g = LensRepaintGovernor()
        let two = panel(board([started("a"), started("b")]), now: 10)
        let one = panel(board([started("a")]), now: 11)
        g.notePanelSent(at: 10)
        g.noteSent(at: 10)
        XCTAssertEqual(g.decide(next: one, shown: two, inFlight: nil, waiting: nil, asterAudio: false, holdReleased: false,
                                explicitResend: false, now: 11, panelUrgent: true), .sendNow(.panel))
    }

    func testMicTruthOnThePanelGoesAtOnce() {
        var g = LensRepaintGovernor()
        let listening = panel(board([started("a")]), now: 10)
        let micOff = panel(board([started("a"), started("b")]), voice: .paused(.userPinch), now: 11)
        g.notePanelSent(at: 10)
        g.noteSent(at: 10)
        XCTAssertEqual(g.decide(next: micOff, shown: listening, inFlight: nil, waiting: nil, asterAudio: false,
                                holdReleased: false, explicitResend: false, now: 11), .sendNow(.content))
    }

    func testPanelEntryAndExitAreContent() {
        var g = LensRepaintGovernor()
        let rail = LensFrames.state(LensFrames.listeningRail, cls: .micTruth)
        let p = panel(board([started("a")]), now: 10)
        XCTAssertEqual(g.decide(next: p, shown: rail, inFlight: nil, waiting: nil, asterAudio: false, holdReleased: false,
                                explicitResend: false, now: 10), .sendNow(.content))
    }

    /// Replay: three tasks over a minute (two quick checks 2 s apart, a longer look, results arriving while
    /// the wearer is idle), re-derived every 0.25 s like the controller's refresh. The panel is sent at most
    /// once per 5 s once it is up, never flaps back to an older look, and the lines change only on events.
    func testThreeTaskTimelineSendsAtMostOncePerFiveSeconds() {
        var g = LensRepaintGovernor()
        var b = TaskBoard()
        let events: [(Double, TaskEvent)] = [
            (1.0, started("q1", .quick, "weather Leeds", at: 1)),
            (3.0, started("q2", .quick, "score Arsenal", at: 3)),
            (4.0, started("l1", .longerLook, "trains to Leeds Friday", at: 4)),
            (5.5, .finished(id: "q1", result: TaskResultRef(key: "q1"), at: 5.5)),
            (6.0, .finished(id: "q2", result: TaskResultRef(key: "q2"), at: 6)),
            (6.2, .opened(id: "q2")),
            (11.0, .hint(id: "l1", .searching)),
            (19.0, .finished(id: "l1", result: TaskResultRef(key: "l1"), at: 19)),
            (40.0, .opened(id: "q1")),
        ]
        var shown: LensFrame?
        var sends: [(Double, LensFrame)] = []
        var pendingAt: Double?
        var t = 0.0
        var next = 0
        while t <= 60 {
            while next < events.count, events[next].0 <= t { b = b.apply(events[next].1); next += 1 }
            b = b.apply(.tick(at: t))
            guard let frame = LensFrameDeriver.frame(for: snapshot(.standby, tasks: b.items, now: t)) else { t += 0.25; continue }
            let decision = g.decide(next: frame, shown: shown, inFlight: nil, waiting: nil, asterAudio: false,
                                    holdReleased: false, explicitResend: false, now: t)
            switch decision {
            case .sendNow:
                if case .activity? = frame.content { g.notePanelSent(at: t) }
                g.noteSent(at: t)
                shown = frame
                sends.append((t, frame))
                pendingAt = nil
            case .sendAt(let at, _):
                pendingAt = at
            case .skip:
                break
            }
            XCTAssertTrue(pendingAt == nil || pendingAt! >= t)
            t += 0.25
        }
        let panelSends = sends.filter { if case .activity? = $0.1.content { return true }; return false }
        XCTAssertGreaterThanOrEqual(panelSends.count, 2)
        for (a, b) in zip(panelSends, panelSends.dropFirst()) {
            XCTAssertGreaterThanOrEqual(b.0 - a.0, TaskLimits.panelMinInterval - 1e-9,
                                        "panel sent at \(a.0) and \(b.0)")
        }
        // No flap: a look is never sent again after a different one replaced it.
        for i in sends.indices {
            for j in sends.indices where j >= i + 2 {
                XCTAssertFalse(LensRepaintGovernor.sameLook(sends[i].1, sends[j].1), "flap back at \(sends[j].0)")
            }
        }
        // The panel ends showing what the board says at the end: one ready longer look.
        guard case .activity(let lines)? = shown?.content else { return XCTFail("panel gone") }
        XCTAssertEqual(lines.map(\.taskId), ["l1"])
        XCTAssertEqual(shown?.rail?.secondary, .open)
    }
}
