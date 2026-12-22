// Build A A7: the cold Talk wait returns when the glasses session create finishes, not after the
// full 2.5 s deadline (run 6: `conv_talk_session_wait` 2,511 ms with DAT ready at 184 ms). Owner: C.
//
// Hostless, real clock (short sleeps). Says nothing about DAT on hardware [HW].

import XCTest

final class ColdTalkRaceTests: XCTestCase {
    private func ms(since t0: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6 }

    /// The audit's acceptance test: a 100 ms fake create returns in under 300 ms.
    func testFastCreateReturnsInUnder300ms() async {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let outcome = await ColdTalkRace.run(deadline: 2.5) {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(outcome, .finished)
        XCTAssertLessThan(ms(since: t0), 300)
    }

    func testSlowCreateReturnsAtTheDeadlineAndKeepsRunning() async {
        let done = Flag()
        let t0 = DispatchTime.now().uptimeNanoseconds
        let outcome = await ColdTalkRace.run(deadline: 0.2) {
            try? await Task.sleep(nanoseconds: 600_000_000)
            done.set()
        }
        let waited = ms(since: t0)
        XCTAssertEqual(outcome, .deadline)
        XCTAssertGreaterThanOrEqual(waited, 190)
        XCTAssertLessThan(waited, 500, "the slow create is never awaited")
        XCTAssertFalse(done.value)
        try? await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(done.value, "the create keeps running in the background")
    }

    func testInstantWorkFinishes() async {
        let outcome = await ColdTalkRace.run(deadline: 1) {}
        XCTAssertEqual(outcome, .finished)
    }

    func testCallerCancellationReturnsAtOnce() async {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let task = Task { await ColdTalkRace.run(deadline: 5) { try? await Task.sleep(nanoseconds: 3_000_000_000) } }
        try? await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .deadline)
        XCTAssertLessThan(ms(since: t0), 1000)
    }

    /// The old shape (a task group whose children await unstructured tasks) is what A7 fixed:
    /// documented here so a revert is caught by the fast-create test above, not by hardware.
    func testOldTaskGroupShapeWaitedForTheDeadline() async {
        let created = Task { try? await Task.sleep(nanoseconds: 50_000_000) }
        let deadline = Task { try? await Task.sleep(nanoseconds: 400_000_000) }
        let t0 = DispatchTime.now().uptimeNanoseconds
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = await created.value }
            group.addTask { await deadline.value }
            await group.next()
            group.cancelAll()
        }
        XCTAssertGreaterThanOrEqual(ms(since: t0), 380, "cancelAll cannot cancel an awaited unstructured task")
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool { lock.withLock { _value } }
    func set() { lock.withLock { _value = true } }
}

// Patch M2 K8 (audit C6, E3): the hedged voice connect. Real clock, the hedge scaled down (0.2 s for
// the 6 s of the app); the 8ce8e89e shape is a first request that hangs and a second that answers.
final class ConnectHedgeTests: XCTestCase {
    private struct Slow: Error, Equatable { let code: String }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var started: [Int] = []
        private var cancelled: [Int] = []
        func start(_ i: Int) { lock.withLock { started.append(i) } }
        func cancel(_ i: Int) { lock.withLock { cancelled.append(i) } }
        var starts: [Int] { lock.withLock { started } }
        var cancels: [Int] { lock.withLock { cancelled } }
    }

    /// One request: `answerAfter` seconds then a value, or a failure; records a cancellation.
    private func attempt(_ log: Log, plan: [Int: (after: Double, fails: Bool)]) -> @Sendable (Int) async throws -> String {
        { i in
            log.start(i)
            let step = plan[i] ?? (after: 0, fails: false)
            do {
                try await Task.sleep(nanoseconds: UInt64(step.after * 1_000_000_000))
            } catch {
                log.cancel(i)
                throw error
            }
            if step.fails { throw Slow(code: "upstream_slow_\(i)") }
            return "answer\(i)"
        }
    }

    func testHedgeAtSixSecondsScaledAndTheLoserIsClosed() async throws {
        let log = Log()
        let won = try await ConnectHedge.run(after: 0.2, mayHedge: { true },
                                             attempt: attempt(log, plan: [0: (5, false), 1: (0.05, false)]))
        XCTAssertEqual(won.value, "answer1")
        XCTAssertEqual(won.index, 1)
        XCTAssertTrue(won.hedged)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(log.starts, [0, 1])
        XCTAssertEqual(log.cancels, [0], "the hung first request is cancelled (the server hangs its call up)")
    }

    func testAFastFirstAnswerNeverHedges() async throws {
        let log = Log()
        let won = try await ConnectHedge.run(after: 0.2, mayHedge: { true },
                                             attempt: attempt(log, plan: [0: (0.02, false)]))
        XCTAssertEqual(won.value, "answer0")
        XCTAssertFalse(won.hedged)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(log.starts, [0], "no second paid call")
    }

    func testAnEarlyFailureReturnsAtOnceForTheExistingRetryRules() async {
        let log = Log()
        do {
            _ = try await ConnectHedge.run(after: 0.2, mayHedge: { true }, attempt: attempt(log, plan: [0: (0.02, true)]))
            XCTFail("expected the failure")
        } catch {
            XCTAssertEqual(error as? Slow, Slow(code: "upstream_slow_0"))
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(log.starts, [0])
    }

    func testAfterTheHedgeTheOtherRequestMayStillWin() async throws {
        let log = Log()
        // The hedge fails fast; the first answers late: the first wins.
        let won = try await ConnectHedge.run(after: 0.1, mayHedge: { true },
                                             attempt: attempt(log, plan: [0: (0.4, false), 1: (0.02, true)]))
        XCTAssertEqual(won.value, "answer0")
        XCTAssertTrue(won.hedged)
    }

    func testBothFailingReturnsTheLastFailure() async {
        let log = Log()
        do {
            _ = try await ConnectHedge.run(after: 0.1, mayHedge: { true },
                                           attempt: attempt(log, plan: [0: (0.3, true), 1: (0.05, true)]))
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(error as? Slow, Slow(code: "upstream_slow_0"))
        }
    }

    func testAWithdrawnTalkNeverHedges() async throws {
        let log = Log()
        let won = try await ConnectHedge.run(after: 0.1, mayHedge: { false },
                                             attempt: attempt(log, plan: [0: (0.3, false)]))
        XCTAssertEqual(won.value, "answer0")
        XCTAssertFalse(won.hedged)
        XCTAssertEqual(log.starts, [0])
        do {
            _ = try await ConnectHedge.run(after: 0.1, mayHedge: { false }, attempt: attempt(log, plan: [0: (0.3, true)]))
            XCTFail("expected the failure")
        } catch {
            XCTAssertEqual(error as? Slow, Slow(code: "upstream_slow_0"))
        }
    }

    func testTheAppHedgesAtSixSeconds() {
        XCTAssertEqual(ConnectHedge.hedgeAfter, 6)
    }
}

// Patch M2 K9 (audit V3; 94d1acfc 22:09:48: an 18-minute drop replayed a 19-minute-old "record").
final class ReconnectLineTests: XCTestCase {
    func testLostYouOnlyAfterAShortDrop() {
        XCTAssertTrue(ReconnectLine.saysLostYou(gateOpen: true, hadLiveCall: true, downFor: 4))
        XCTAssertTrue(ReconnectLine.saysLostYou(gateOpen: true, hadLiveCall: true, downFor: 60))
        XCTAssertFalse(ReconnectLine.saysLostYou(gateOpen: true, hadLiveCall: true, downFor: 60.5))
        XCTAssertFalse(ReconnectLine.saysLostYou(gateOpen: true, hadLiveCall: true, downFor: 18 * 60), "94d1acfc")
        XCTAssertTrue(ReconnectLine.saysLostYou(gateOpen: true, hadLiveCall: true, downFor: nil), "unknown: as before")
        XCTAssertFalse(ReconnectLine.saysLostYou(gateOpen: false, hadLiveCall: true, downFor: 1), "G2: never into a closed mic")
        XCTAssertFalse(ReconnectLine.saysLostYou(gateOpen: true, hadLiveCall: false, downFor: 1), "a cold start lost nothing")
    }
}
