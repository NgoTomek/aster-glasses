// Wave 2 fast answers FA0-2 (docs/wave2/fast-answers-design.md §5.3 and §5.6; plan step FA0-2): source pins for where
// the fast_turn hooks sit, an order no behaviour test sees. What the ticker and the end of the conversation write is
// driven in FastAnswersHostTests (testTimeoutWrittenByTheTicker through the controller's Debug seam debugTickForTests,
// testEndWritesTheOpenLookup through end(cause:)); these pins keep each hook after the bookkeeping it must follow. Pinned:
// - `fastTick` after the history track's `recentContextFlushPending()` in tick() (RecentContextWiringTests pins that
//   line; the fast hooks go after the pinned lines, never between them);
// - `fastAnswersStop` after `tools.cancelAll()` in teardownConversation (FA1-6 cancels its searches there, after the
//   router's own);
// - in the transcript case, every fast hook after r2's `handleWearerTranscript` (the addressing decision stays first,
//   and +Addressing is not touched);
// - in the speech-stopped case, the fast hook after `wearerSpeaking = false` and r2's bare-name release.
// TF-1 (critique A8): every result chime the router plays goes through `playResultChime()`, which notes it for the
// thinking ack first, so no delivery path plays one unnoted (FastAnswersHostTests drives deliverQuick's two branches;
// this covers deliverCombined, deliverQuickGroup and deliverSearch too). Its follow-up: the machine's result chime as
// well (HandsCoordinator's delivery calls the router's helper for `.result`; HandsCoordinatorHostTests drives it).
// FA1-5 (design §5.4, critique B, the schedule's fixed order; brought forward from FA1-6's planned pins): in startQuick
// the spec claim, then the adoption, after leave-now's phone answer, the same-query check and the board's admission
// (FastAnswersHostTests drives a call stopped at each).
// FA1-6 (plan step FA1-6): the transcript's trigger `fastServerText` after r2's handleWearerTranscript (its decline
// decision runs first) and the only one; openCall's `fastAnswersConnected` after the recent-context item and before
// conv_connected (never between RecentContextWiringTests' pinned lines), and a new call other than a renewal's ending the
// router's tasks first; the paths that end the router's tasks (the end, a drop with the mic closed, offline, the
// background park) all through cancelAll, whose seam the controller hands to the book, while the renewal hand-over keeps
// the specs.
// The event hooks are driven in FastAnswersHostTests too. Same technique as RecentContextWiringTests and
// LeaveWiringTests: the source is read as text, and comment lines and trailing comments do not count.

import XCTest

final class FastAnswersWiringTests: XCTestCase {
    private let controller = "AsterPocket/Conversation/ConversationController.swift"
    private let session = "AsterPocket/Conversation/ConversationController+Session.swift"
    private let events = "AsterPocket/Conversation/ConversationController+Events.swift"

    /// A file's code (aster-ios/ios/`relative`): comment lines and trailing comments left out, so a comment naming a hook
    /// never counts as the hook.
    private func code(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
        return text.components(separatedBy: "\n").compactMap { line -> String? in
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { return nil }
            if let range = line.range(of: " // ") { return String(line[..<range.lowerBound]) }
            return line
        }.joined(separator: "\n")
    }

    /// The body of the first `marker` (a function), up to its closing brace at four spaces.
    private func body(_ marker: String, in text: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: marker), "missing \(marker)")
        let rest = text[start.lowerBound...]
        let end = rest.range(of: "\n    }\n")?.upperBound ?? rest.endIndex
        return String(rest[..<end])
    }

    /// One case of `handle(server:)`: from `marker` up to the next case of that switch (eight spaces in).
    private func serverCase(_ marker: String, in text: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: marker), "missing \(marker)")
        let end = text.range(of: "\n        case .", range: start.upperBound..<text.endIndex)?.lowerBound ?? text.endIndex
        return String(text[start.lowerBound..<end])
    }

    private func assertOrder(_ text: String, _ first: String, before second: String, file: StaticString = #filePath,
                             line: UInt = #line) {
        guard let a = text.range(of: first), let b = text.range(of: second) else {
            return XCTFail("missing \(first) or \(second)", file: file, line: line)
        }
        XCTAssertLessThan(a.lowerBound, b.lowerBound, "\(first) must come before \(second)", file: file, line: line)
    }

    /// Where each fast-answers hook call (`fastSomething(`) starts in `text`.
    private func fastHookCalls(in text: String) -> [String.Index] {
        let regex = try? NSRegularExpression(pattern: "\\bfast[A-Z][A-Za-z]*\\(")
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return (regex?.matches(in: text, range: range) ?? []).compactMap { Range($0.range, in: text)?.lowerBound }
    }

    /// The ticker writes a lookup turn with no answer audio 30 s after its call; the teardown writes every open one. In
    /// the transcript case every fast hook comes after r2's handleWearerTranscript.
    func testTickAndTeardownHooks() throws {
        let tick = try body("private func tick()", in: try code(controller))
        assertOrder(tick, "recentContextFlushPending()", before: "fastTick(at: t)")

        let teardown = try body("private func teardownConversation(", in: try code(session))
        assertOrder(teardown, "tools.cancelAll()", before: "fastAnswersStop(reason:")

        let transcript = try serverCase("case .inputTranscriptCompleted(", in: try code(events))
        let wearer = try XCTUnwrap(transcript.range(of: "handleWearerTranscript("), "the case hands the words on")
        let hooks = fastHookCalls(in: transcript)
        XCTAssertTrue(transcript.contains("fastTranscriptTiming(itemId: itemId, at: t)"), "the transcript's timing hook")
        XCTAssertFalse(hooks.isEmpty)
        for hook in hooks {
            XCTAssertGreaterThan(hook, wearer.lowerBound, "a fast hook before handleWearerTranscript: \(transcript)")
        }
    }

    /// S for fast_turn is taken after the speech-stopped bookkeeping r2 pins: `wearerSpeaking = false`, then the
    /// bare-name release (Critique point 15). The schedule's conflict matrix names this spot for every later feature.
    func testSpeechStoppedHookFollowsTheBareNameRelease() throws {
        let stopped = try serverCase("case .speechStopped(", in: try code(events))
        assertOrder(stopped, "wearerSpeaking = false", before: "fastSpeechStopped(itemId: itemId, at: t)")
        assertOrder(stopped, "tools.releaseBareNameHold()", before: "fastSpeechStopped(itemId: itemId, at: t)")
    }

    /// TF-1: the router plays the result chime only inside `playResultChime()`, which notes the time before it plays, so
    /// a chime from any delivery path, today's or a later one, reaches the thinking ack's rule (`LookupEarcons`). Its
    /// follow-up: the machine's job delivery (HandsCoordinator) plays its result chime through the same helper, and its
    /// other chimes (the problem earcon, a question's ack) as before.
    func testEveryResultChimeIsNotedForTheAck() throws {
        let router = try code("AsterPocket/Realtime/ToolRouter.swift")
        let helper = try body("func playResultChime()", in: router)
        assertOrder(helper, "lastResultEarconAt = now", before: "toolRouterPlay(.result)")
        XCTAssertEqual(router.components(separatedBy: "toolRouterPlay(.result)").count - 1, 1,
                       "the result chime is played only inside playResultChime()")
        XCTAssertGreaterThanOrEqual(router.components(separatedBy: "playResultChime()").count - 1, 2,
                                    "and the delivery paths call it")
        let hands = try code("AsterPocket/Hands/HandsCoordinator.swift")
        let perform = try body("private func perform(", in: hands)
        XCTAssertTrue(perform.contains("if chime == .result { self.router.playResultChime() }"),
                      "the machine's result chime goes through the router's helper")
        XCTAssertEqual(hands.components(separatedBy: "playResultChime()").count - 1, 1, "once, in the job delivery")
        XCTAssertFalse(hands.contains("toolRouterPlay(.result)"), "and never straight to the delegate")
    }

    /// FA1-5 (design §5.4; critique B and leave-now's B12; the schedule's fixed order): in startQuick the claim, then the
    /// adoption, come after cleanQuery, leave-now's phone answer, the same-query check and the board's admission, and
    /// before beginQuick, which gets the adoption. So a call that leave-now answers, a repeat of a running query or a
    /// call the board refuses never spends a spec (FastAnswersHostTests.testACallThatBeginsNoSearchNeitherClaimsNorAdopts
    /// drives each). Each seam is called once there.
    func testClaimAndAdoptionFollowTheBoardsAdmission() throws {
        let start = try body("private func startQuick(_ call: RealtimeFunctionCall",
                             in: try code("AsterPocket/Realtime/ToolRouter.swift"))
        let order = ["QuickSearchRequest.cleanQuery(raw)", "delegate?.toolRouterLeaveAnswer(query: query)",
                     "DroppedToolRerun.sameQueryWindow", "admitSearch(kind: .quick)",
                     "delegate?.toolRouterSpecClaim(responseId: call.responseId)",
                     "delegate?.toolRouterSpecAdopt(callId: call.callId, query: query, responseId: call.responseId)",
                     "beginQuick(callId: call.callId"]
        for (first, second) in zip(order, order.dropFirst()) { assertOrder(start, first, before: second) }
        for seam in ["toolRouterSpecClaim(", "toolRouterSpecAdopt("] {
            XCTAssertEqual(start.components(separatedBy: seam).count - 1, 1, "\(seam) once in startQuick")
        }
        XCTAssertTrue(start.contains("adoption: adoption)"), "beginQuick gets the adoption")
    }

    /// FA1-6: his words fire a spec only after r2's handleWearerTranscript, whose decline decision (handleDeclinedTranscript,
    /// decideDecline) takes an overridden item out of sideTalkItemIds first, and from that one place: the server's final
    /// transcript (D4: nothing fires on a delta).
    func testTranscriptFiresAfterTheDeclineDecision() throws {
        let text = try code(events)
        let transcript = try serverCase("case .inputTranscriptCompleted(", in: text)
        assertOrder(transcript, "handleWearerTranscript(text, at: t, itemId: itemId)",
                    before: "fastServerText(itemId: itemId, text: text, at: t)")
        XCTAssertEqual(text.components(separatedBy: "fastServerText(").count - 1, 1, "one trigger")
        XCTAssertFalse(try serverCase("case .inputTranscriptDelta(", in: text).contains("fastServerText("),
                       "nothing fires on a delta")
    }

    /// FA1-6: openCall starts the new call's book after the recent-context item and before conv_connected, outside the lines
    /// RecentContextWiringTests pins. A new call other than a renewal's close-then-open ends the router's tasks first
    /// (cancelAll, whose seam ends every spec); a rotation hands them over, and the hook keeps the book then.
    func testOpenCallHook() throws {
        let open = try body("func openCall(kind: CallKind", in: try code(session))
        assertOrder(open, "memoryAfterConnect(kind: kind)", before: "sendRecentContext(kind: RecentContextKind(kind))")
        assertOrder(open, "sendRecentContext(kind: RecentContextKind(kind))", before: "fastAnswersConnected(kind: kind)")
        assertOrder(open, "fastAnswersConnected(kind: kind)", before: "log.log(\"conv_connected\"")
        XCTAssertTrue(open.contains("if kind == .rotation { tools.handOverToRenewedCall() } else { tools.cancelAll() }"),
                      "a reconnect or a fresh call ends the router's tasks before it connects")
        assertOrder(open, "tools.cancelAll()", before: "fastAnswersConnected(kind: kind)")
    }

    /// FA1-6: the specs end whenever the router's tasks end. Each path that ends them calls the router's cancelAll, which
    /// hands `.end` to the controller's seam, and the seam to the book (FastAnswersHostTests.testReconnectCancelsSpecs
    /// drives it): the conversation's end, a call dropped with the mic closed, offline and the background park. The
    /// renewal hand-over never ends them.
    func testSpecsEndWithTheRoutersTasks() throws {
        let text = try code(session)
        for marker in ["private func teardownConversation(", "func transportLost(", "func goOffline(",
                       "func handleBackgroundWhilePaused("] {
            XCTAssertTrue(try body(marker, in: text).contains("tools.cancelAll()"), marker)
        }
        let router = try code("AsterPocket/Realtime/ToolRouter.swift")
        XCTAssertTrue(try body("func cancelAll()", in: router).contains("delegate?.toolRouterSpecCancelAll(reason: .end)"))
        XCTAssertFalse(try body("func handOverToRenewedCall(", in: router).contains("toolRouterSpecCancelAll"),
                       "the renewal keeps the specs")
        let delegate = try code("AsterPocket/Conversation/ConversationController+ToolDelegate.swift")
        XCTAssertTrue(try body("func toolRouterSpecCancelAll(reason: SpecCancelReason)", in: delegate)
            .contains("fastEndSpecs(reason)"), "the controller's seam ends the book's specs")
    }
}
