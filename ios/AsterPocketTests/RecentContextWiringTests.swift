// S1023 fix tests-tools#0: source pins for the RECENT CONVERSATION call sites of the top-priority fix ("Aster can't see
// chat history"; docs/s1023/history-design.md). No test can drive `openCall` or the renewal swap (design point 15), so
// a merge that drops one of these one-line hooks would leave every behaviour test green and show only on the glasses.
// Pinned: the session start's item after the memory items, the renewal's item built before its standby block and sent
// inside it (the old call's item back when the promotion fails), the vault hooks that rebuild a live item after a
// forget or Forget everything, and the ticker's flush of a refresh that waited for a response. The hooks themselves are
// driven in HistoryContextHostTests. Same technique as ConversationJournalWiringTests (the source is read as text).

import XCTest

final class RecentContextWiringTests: XCTestCase {
    private func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    /// The body of the first `marker` (a function or a block), up to its closing brace at `indent`.
    private func body(_ marker: String, in text: String, indent: String = "    ") throws -> String {
        let start = try XCTUnwrap(text.range(of: marker), "missing \(marker)")
        let rest = text[start.lowerBound...]
        let end = rest.range(of: "\n" + indent + "}\n")?.upperBound ?? rest.endIndex
        return String(rest[..<end])
    }

    private func assertOrder(_ text: String, _ first: String, before second: String, file: StaticString = #filePath,
                             line: UInt = #line) {
        guard let a = text.range(of: first), let b = text.range(of: second) else {
            return XCTFail("missing \(first) or \(second)", file: file, line: line)
        }
        XCTAssertLessThan(a.lowerBound, b.lowerBound, "\(first) must come before \(second)", file: file, line: line)
    }

    private let session = "AsterPocket/Conversation/ConversationController+Session.swift"

    /// Every session start but the renewal: the item goes after the context block and the memory items, before the
    /// connected event the scorecard reads.
    func testSessionStartSendsTheItemAfterTheMemoryItems() throws {
        let fn = try body("func openCall(", in: try source(session))
        assertOrder(fn, "memoryAfterConnect(kind: kind)", before: "sendRecentContext(kind: RecentContextKind(kind))")
        assertOrder(fn, "sendRecentContext(kind: RecentContextKind(kind))", before: "log.log(\"conv_connected\"")
    }

    /// The 15-minute renewal (design point 9): built before the standby block, sent inside it after the memory items, and
    /// the old call's item restored when the promotion fails. The block is named by its whole line: since the r2 merge a
    /// one-line standby send (settleDeclinesForRenewal, r2 review #9) comes earlier in the same function.
    func testRenewalBuildsTheItemBeforeItsStandbyBlockAndSendsItInside() throws {
        let fn = try body("func swapToRenewedCall(", in: try source(session))
        let standbyBlock = "let prepared = realtime.withSendsToStandby {"
        assertOrder(fn, "let recent = recentContextPrepare(kind: .renewal)", before: standbyBlock)
        let block = try body(standbyBlock, in: fn, indent: "        ")
        assertOrder(block, "memoryAfterConnect(kind: .rotation)", before: "recentContextSend(recent)")
        let failed = try body("guard prepared, realtime.promoteStandby() else {", in: fn, indent: "        ")
        XCTAssertTrue(failed.contains("if prepared { recentContextRestorePrevious() }"),
                      "a failed promotion gives the old call its own item back")
    }

    /// Design point 3: forgetting a note or Forget everything rebuilds the live item from today's archive (the cached
    /// earlier conversations are dropped first).
    func testVaultForgetAndWipeHooksRebuildTheLiveItem() throws {
        let fn = try body("func recentContextWatch(", in: try source("AsterPocket/Conversation/ConversationController+History.swift"))
        let forget = try body("learner.vault.onForget.append {", in: fn, indent: "        ")
        assertOrder(forget, "earlierCache = nil", before: "recentContextRefresh(trigger: \"forget\")")
        let wipe = try body("learner.vault.onWipe.append {", in: fn, indent: "        ")
        assertOrder(wipe, "earlierCache = nil", before: "recentContextRefresh(trigger: \"wipe\")")
    }

    /// s1023 review: a refresh that waited for a response whose done never came runs once the wait cap passed.
    func testTheTickerFlushesARefreshThatWaited() throws {
        let tick = try body("private func tick()", in: try source("AsterPocket/Conversation/ConversationController.swift"))
        XCTAssertTrue(tick.contains("recentContextFlushPending()"))
    }
}
