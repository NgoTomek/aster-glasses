// Cold Talk wait: the glasses session create raced against a deadline (Build A A7). Owner: C.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). The earlier code awaited a task group
// whose children awaited UNSTRUCTURED tasks: `group.cancelAll()` cannot cancel an `await task.value`,
// and `withTaskGroup` waits for every child before it returns, so the cold Talk always waited the
// full 2.5 s deadline (run 6: `conv_talk_session_wait` 2,511 ms while DAT was ready at 184 ms).
// This race resumes the caller as soon as either side finishes; the slower work keeps running in
// the background and is never awaited. Nothing here is hardware-verified.

import Foundation

enum ColdTalkRace {
    enum Outcome: String, Sendable {
        /// The work finished first.
        case finished
        /// The deadline passed first; the work goes on in the background.
        case deadline
    }

    /// Starts `work` and returns when it finishes or after `deadline` seconds, whichever is first.
    /// The caller's cancellation also returns at once (`.deadline`). `work` is never cancelled here.
    static func run(deadline seconds: Double, _ work: @escaping @Sendable () async -> Void) async -> Outcome {
        let gate = OnceGate()
        let workTask = Task { await work() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
                gate.install(continuation)
                Task {
                    await workTask.value
                    gate.resume(.finished)
                }
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                    gate.resume(.deadline)
                }
            }
        } onCancel: {
            gate.resume(.deadline)
        }
    }

    /// Resumes one continuation exactly once, whichever side gets there first (thread-safe).
    private final class OnceGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Outcome, Never>?
        private var early: Outcome?
        private var done = false

        func install(_ c: CheckedContinuation<Outcome, Never>) {
            lock.lock()
            if let early, !done {
                done = true
                lock.unlock()
                c.resume(returning: early)
                return
            }
            continuation = c
            lock.unlock()
        }

        func resume(_ outcome: Outcome) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            guard let c = continuation else {
                // Cancelled before the continuation was installed: remember the outcome.
                if early == nil { early = outcome }
                lock.unlock()
                return
            }
            done = true
            continuation = nil
            lock.unlock()
            c.resume(returning: outcome)
        }
    }
}

// MARK: - Patch M2 K8: the hedged voice connect (audit C6, E3)

/// 8ce8e89e t=9.9: the cold call hung 25 s on the server (`504 upstream_slow`), its automatic retry
/// hung too, and a manual "Try again" at t=51.1 connected in 1.6 s: the hang is per
/// request. The connect is hedged: if the first `voice/call` has not answered after `hedgeAfter`
/// seconds (and the caller still wants the call), a second one is sent with the same SDP offer; the
/// first answer wins and the other request is cancelled. A failure before the hedge starts is
/// returned at once (the existing retry rules handle it); after it, the other request still may
/// win; when both fail, the last failure is returned. Budget is not a constraint (AGENTS.md).
/// Two calls created from one offer: only the winner's answer is applied to the peer. The loser's
/// paid call is hung up by the server when the phone abandons it [server side: see PATCH_M2 notes].
/// Nothing here is hardware-verified.
enum ConnectHedge {
    /// Seconds before the second request. [HW] (healthy exchanges take 0.6-1.6 s in every boot.)
    static let hedgeAfter: Double = 6

    struct Won<T: Sendable>: Sendable {
        let value: T
        /// 0 = the first request, 1 = the hedge.
        let index: Int
        let hedged: Bool
    }

    static func run<T: Sendable>(after seconds: Double,
                                 mayHedge: @escaping @Sendable () async -> Bool,
                                 onHedge: @escaping @Sendable () -> Void = {},
                                 attempt: @escaping @Sendable (Int) async throws -> T) async throws -> Won<T> {
        let box = HedgeBox<T>()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Won<T>, Error>) in
            box.install(continuation)
            box.add(Task {
                do { box.succeed(try await attempt(0), index: 0) } catch { box.fail(error, index: 0) }
            }, index: 0)
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                guard box.hedgeDue() else { return }
                guard await mayHedge(), box.startHedge() else { box.declineHedge(); return }
                onHedge()
                box.add(Task {
                    do { box.succeed(try await attempt(1), index: 1) } catch { box.fail(error, index: 1) }
                }, index: 1)
            }
        }
    }

    /// One result, exactly once; cancels the losing request (thread-safe).
    private final class HedgeBox<T: Sendable>: @unchecked Sendable {
        private enum Hedge { case pending, started, declined }
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Won<T>, Error>?
        private var done = false
        private var hedge = Hedge.pending
        private var failed: Set<Int> = []
        private var lastError: Error?
        private var tasks: [Int: Task<Void, Never>] = [:]

        func install(_ c: CheckedContinuation<Won<T>, Error>) {
            lock.lock(); continuation = c; lock.unlock()
        }

        func add(_ task: Task<Void, Never>, index: Int) {
            lock.lock()
            if done { lock.unlock(); task.cancel(); return }
            tasks[index] = task
            lock.unlock()
        }

        /// The hedge time came and nothing has finished yet.
        func hedgeDue() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return !done && hedge == .pending
        }

        func startHedge() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !done, hedge == .pending else { return false }
            hedge = .started
            return true
        }

        func declineHedge() {
            lock.lock()
            guard hedge == .pending else { lock.unlock(); return }
            hedge = .declined
            let finish = !done && failed.contains(0)
            lock.unlock()
            if finish { resumeWithError() }
        }

        func succeed(_ value: T, index: Int) {
            lock.lock()
            guard !done, let c = continuation else { lock.unlock(); return }
            done = true
            continuation = nil
            let hedged = hedge == .started
            let others = tasks.filter { $0.key != index }.map(\.value)
            lock.unlock()
            others.forEach { $0.cancel() }
            c.resume(returning: Won(value: value, index: index, hedged: hedged))
        }

        func fail(_ error: Error, index: Int) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            failed.insert(index)
            lastError = error
            // Before the hedge started (or when it was declined) the first failure is final; after
            // it, both must fail.
            let finish: Bool
            switch hedge {
            case .pending:
                hedge = .declined
                finish = true
            case .declined: finish = true
            case .started: finish = failed.count >= 2
            }
            lock.unlock()
            if finish { resumeWithError() }
        }

        private func resumeWithError() {
            lock.lock()
            guard !done, let c = continuation else { lock.unlock(); return }
            done = true
            continuation = nil
            let error = lastError ?? CancellationError()
            lock.unlock()
            c.resume(throwing: error)
        }
    }
}

// MARK: - Patch M3 review: one budget for the whole cold-Talk hold

/// The time from a cold Talk to HFP opening (the listening sound) is bounded as ONE budget: the lens race
/// (`ColdTalkRace`, up to `TalkLensWait.maxWait` = 4 s, with the inline wait for a short deferral) plus the HFP
/// gate (`GlassesSession.waitForQuietAfterTransition`: a create still in flight, then 3 s of quiet after the last
/// session transition). Before this, the gate added up to 8 s (in flight) + 3 s (quiet) on top of the race, so a
/// Talk right after a failed create could hold voice ~15 s. Now:
/// - the in-flight wait only gets what the budget leaves after a full quiet wait (`inFlightCap`), so a create that
///   finishes in time still gets its whole 3 s of quiet (the quiet rule is never shortened for a finished create);
/// - the quiet wait is also capped by what is left (`quietWait`).
/// Worst case = `budget` (7 s). Typical when the lens has to start: the create (0.1-2 s, plus up to ~3 s of
/// inline wait after a failed create) and then 3 s of quiet. A lens already up: no hold. PURE. [HW: the 3 s
/// quiet rule and the create durations are estimates, not measured.]
enum ColdTalkHold {
    /// The longest a cold Talk holds voice before HFP opens (seconds).
    static let budget: Double = 7

    /// The longest the gate waits for a create still in flight, given `remaining` seconds of the budget.
    static func inFlightCap(remaining: Double?, inFlightMax: Double, quietMax: Double) -> Double {
        guard let remaining else { return inFlightMax }
        return max(0, min(inFlightMax, remaining - quietMax))
    }

    /// The quiet wait after the last session transition (`age` seconds ago), capped by what is left.
    static func quietWait(age: Double, quiet: Double, quietMax: Double, remaining: Double?) -> Double {
        let wait = min(quietMax, max(0, quiet - age))
        guard let remaining else { return wait }
        return max(0, min(wait, remaining))
    }
}
