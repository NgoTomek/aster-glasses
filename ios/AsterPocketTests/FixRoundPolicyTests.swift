// Tests for the 2026-10-01 fix round (verified review findings) over the pure logic:
// warm clock reset, side-talk command gating, the memory disclosure on every card kind.
// Hostless; nothing here says anything about what the glasses or a real call do.

import XCTest

final class FixRoundWarmClockTests: XCTestCase {
    func testResetDropsTheLastConversationsCloseTime() {
        var w = WarmClock(warm: .m2)
        w.micClosed(at: 10)
        XCTAssertTrue(w.expired(now: 200), "a stale close time would end a fresh conversation at once")
        w.reset()
        XCTAssertFalse(w.expired(now: 200))
        w.micClosed(at: 200)
        XCTAssertFalse(w.expired(now: 300))
        XCTAssertTrue(w.expired(now: 320))
    }

    func testResetClearsAPendingTool() {
        var w = WarmClock(warm: .m1)
        w.toolPending = true
        w.micClosed(at: 0)
        w.reset()
        w.micClosed(at: 0)
        XCTAssertTrue(w.expired(now: 60))
    }
}

final class FixRoundCommandGatingTests: XCTestCase {
    func testUnaddressedSpeechNeverRunsStateChangingCommands() {
        let open = AddressingPolicy(strict: false)
        for command in [VoiceCommand.done, .next, .back, .repeatStep, .cancelTool, .thatsAll, .endAster,
                        .forgetConversation, .hideLens] {
            XCTAssertFalse(open.commandAllowed(command, addressed: false, text: "done"), "\(command)")
            XCTAssertTrue(open.commandAllowed(command, addressed: true, text: "done"), "\(command)")
        }
    }

    func testPauseAndStopAlwaysWork() {
        let strict = AddressingPolicy(strict: true)
        XCTAssertTrue(strict.commandAllowed(.pause, addressed: false, text: "pause"))
        XCTAssertTrue(strict.commandAllowed(.stop, addressed: false, text: "stop"))
    }

    func testStrictModeNeedsTheName() {
        let strict = AddressingPolicy(strict: true)
        XCTAssertFalse(strict.commandAllowed(.next, addressed: true, text: "next"))
        XCTAssertTrue(strict.commandAllowed(.next, addressed: false, text: "Aster, next"))
        XCTAssertFalse(strict.commandAllowed(.endAster, addressed: true, text: "end session"))
    }
}

final class FixRoundMemoryDisclosureTests: XCTestCase {
    private var context: CardValidationContext {
        var c = CardValidationContext()
        c.memory = [MemoryItem(id: "m1", fact: "Sam's flat is 4B", savedAt: Date(timeIntervalSince1970: 1_789_000_000)),
                    MemoryItem(id: "m2", fact: "Gate code 4471 then press bell", savedAt: nil)]
        c.now = 1000
        c.locale = Locale(identifier: "en_GB")
        c.timeZone = TimeZone(identifier: "Europe/London")!
        return c
    }

    private func card(_ args: ShowCardArgs) -> ValidatedCard? {
        if case .valid(let c) = CardValidator.validate(args, context: context) { return c }
        return nil
    }

    func testFigureFromANoteCarriesTheDisclosure() throws {
        let c = try XCTUnwrap(card(ShowCardArgs(kind: "figure", title: "4471", lines: ["Gate code"], memoryIds: ["m2"])))
        guard case .figure(_, _, let p) = c.content else { return XCTFail("figure expected") }
        XCTAssertTrue(p.isMemoryDisclosure, "T6: recalled memory is always labelled")
    }

    func testListChecklistAndStepsFromANoteBecomeLabelledAnswers() throws {
        let kinds: [ShowCardArgs] = [
            ShowCardArgs(kind: "list", title: "Sam", items: ["Flat 4B", "Second floor", "Blue door"], memoryIds: ["m1"]),
            ShowCardArgs(kind: "checklist", title: "Visit Sam", items: ["Go to flat 4B", "Ring twice"], memoryIds: ["m1"]),
            ShowCardArgs(kind: "steps", title: "Get in", steps: [.init(do: "Enter 4471", expect: nil), .init(do: "Press bell", expect: nil)],
                         memoryIds: ["m2"]),
        ]
        for args in kinds {
            let c = try XCTUnwrap(card(args), args.kind)
            guard case .answer(_, let lines, let p) = c.content else { return XCTFail("\(args.kind) should be an answer") }
            XCTAssertEqual(p?.isMemoryDisclosure, true, args.kind)
            XCTAssertLessThanOrEqual(lines.count, LensBudget.maxLines)
            XCTAssertEqual(c.kind, .answer)
        }
    }

    func testAListWithoutMemoryStaysAList() throws {
        let c = try XCTUnwrap(card(ShowCardArgs(kind: "list", title: "Trains", items: ["08:10", "08:40", "09:10"])))
        guard case .list = c.content else { return XCTFail("list expected") }
    }
}
