// Cloud bridge (docs/wave2/cloud-bridge-design.md §5.4, §5.11, §8; WIRE §1, §4; crits S18, S19, S20; wave-2 build plan
// step P7): the phone's hands I/O loop.
//
// - probe(_:flagHands:) asks GET status at launch, at every foreground, at every conversation start, when the Jobs
//   screen opens, when the switch goes on and after pairing (HandsPumpPolicy.shouldProbe: probes within 30 s share
//   one answer). A 404 or a lane-less 403 marks the lane missing for now and is remembered with its time; the next
//   trigger asks again, so a morning deploy shows without a relaunch (crit S19). `laneAvailable` reads this run's
//   answer, else the remembered one while it is under a day old, so a cold start's first voice call needs no probe.
// - update(_:) starts or stops the events long-poll as HandsPumpPolicy.shouldRun says (crit S20: a live
//   conversation, an open job or the Jobs or Machine screen; never just the app in front; never with the switch off,
//   the lane missing or after a repair code).
// - The loop: GET events?after=<cursor>&wait=20, applied through HandsStore (HandsReducer), the cursor saved with the
//   jobs, then the next poll. resync, a gap or an event for an unknown job: GET jobs?open=0 first. The events poll has
//   a rate bucket of its own (WIRE §3: 60 a minute), so every page that came back in under a second waits a second
//   before the next poll, whatever it held, and one with retryAfterMs waits that long (at most 30 s). Errors back off
//   2, 4, 8, 15 and 30 s, reset by any answer; a 429 waits at least the Retry-After or retryAfterMs it carries (at most
//   60 s; WIRE §2: Retry-After 60). A repair code (401, or 403 device_required / assistant_pair_required) stops it
//   ("Pair again") until the phone is paired again (clearRepairStop, through the coordinator) or a status probe answers
//   2xx with its device token; the lane going missing stops it until a probe finds the lane again.
// - Logs (design §8), codes, counts and ms only: hands_status, hands_pump {phase, reason, delay_s}, and hands_poll for
//   pages with events and for errors, never for an empty page (the poll itself is quiet in sendJSON, crit S18).
// Nothing here has run against a server with the lane, on the phone in a pocket, or with the glasses. With `flagHands`
// off (the default) nothing calls it: no probe, no poll, no log line.

import Foundation

enum HandsPumpStopReason: String, Sendable {
    /// HandsPumpPolicy said no (the switch off, no conversation, no open job, no screen) or the caller stopped it.
    case policy
    /// The server has no hands lane (WIRE §1).
    case laneMissing = "lane_missing"
    /// A repair code: the device must be paired again.
    case repair
}

enum HandsProbeOutcome: Equatable, Sendable {
    /// Not asked: the switch is off, a probe answered less than 30 s ago, or one is in flight.
    case skipped
    case available
    case laneMissing
    /// The probe failed some other way (offline, 5xx, a repair code); the remembered lane is left as it was.
    case failed(String)
}

@MainActor
final class HandsEventPump {
    /// Error backoff in seconds (design §5.4), the last step repeated.
    static let backoff: [Double] = [2, 4, 8, 15, 30]
    static let pollWait = HandsLimits.Poll.deviceWaitMaxSec
    /// A page that came back faster than this waits this long before the next poll, whatever it held: the events poll
    /// has a rate bucket of its own (WIRE §3, 60 a minute), and a server that answers at once, with events or without,
    /// must not turn the long-poll into a busy loop.
    static let pollFloor: Double = 1
    /// The longest `retryAfterMs` the phone honours on a page.
    static let maxRetryAfter: Double = 30
    /// The longest wait the phone honours on a 429 (WIRE §2: a 429 carries Retry-After: 60).
    static let maxRateLimitWait: Double = 60

    let store: HandsStore
    private var api: any HandsAPIClient
    private let log: ProbeLog
    private let sleep: @Sendable (Double) async throws -> Void
    private let uptime: () -> Double

    /// Every change the reducer made (board, lens, phone); the coordinator (P8b) listens.
    var onChanges: (([HandsChange]) -> Void)?
    /// The loop stopped, and why.
    var onStop: ((HandsPumpStopReason) -> Void)?

    private var task: Task<Void, Never>?
    /// Bumped by every start and stop, so a loop that was stopped never touches the state again.
    private var generation = 0
    private var lastInput: HandsPumpInput?
    private var lastProbeAt: Double?
    private var probing = false
    /// A hands route answered this app run (the lane exists, unless a later answer says otherwise).
    private var laneConfirmed = false
    private(set) var repairStopped = false

    init(api: any HandsAPIClient, store: HandsStore, log: ProbeLog = .shared,
         sleep: @escaping @Sendable (Double) async throws -> Void = { seconds in
             try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
         },
         uptime: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.api = api
        self.store = store
        self.log = log
        self.sleep = sleep
        self.uptime = uptime
    }

    var isRunning: Bool { task != nil }

    /// A new base URL (Developer): the next calls go to the new server (P8c).
    func setAPI(_ api: any HandsAPIClient) { self.api = api }

    /// The server has the lane, as far as the phone knows: this run's answers first, else the remembered one (crit S19).
    var laneAvailable: Bool {
        if api.handsLaneMissing { return false }
        if laneConfirmed { return true }
        return store.rememberedLane()?.available == true
    }

    /// The last machine record names a paired machine.
    var machinePaired: Bool { (store.state.machine?.state ?? .never) != .never }

    // MARK: Start and stop

    /// Starts or stops the loop as HandsPumpPolicy says; the pump's own stops (repair, lane missing) count too.
    func update(_ input: HandsPumpInput) {
        lastInput = input
        var effective = input
        effective.repairStopped = input.repairStopped || repairStopped
        effective.laneMissing = input.laneMissing || api.handsLaneMissing
        if HandsPumpPolicy.shouldRun(effective) {
            start()
        } else {
            stop(effective.laneMissing ? .laneMissing : effective.repairStopped ? .repair : .policy)
        }
    }

    func stop() { stop(.policy) }

    /// After the device is paired again (HandsCoordinator.devicePaired).
    func clearRepairStop() { repairStopped = false }

    private func start() {
        guard task == nil else { return }
        generation += 1
        let run = generation
        log.log("hands_pump", data: ["phase": "start", "cursor": .int(store.state.cursor)])
        task = Task { [weak self] in await self?.loop(run) }
    }

    private func stop(_ reason: HandsPumpStopReason) {
        guard let task else { return }
        task.cancel()
        finish(reason)
    }

    private func finish(_ reason: HandsPumpStopReason) {
        task = nil
        generation += 1
        log.log("hands_pump", data: ["phase": "stop", "reason": .string(reason.rawValue)])
        onStop?(reason)
    }

    // MARK: The lane probe (crit S19)

    func probe(_ trigger: HandsProbeTrigger, flagHands: Bool) async -> HandsProbeOutcome {
        guard !probing, HandsPumpPolicy.shouldProbe(trigger, flagHands: flagHands, lastProbeAt: lastProbeAt, now: uptime())
        else { return .skipped }
        probing = true
        defer { probing = false }
        let started = ProbeClock.monoNs()
        func ms() -> JSONValue { .double((ProbeClock.ms(from: started, to: ProbeClock.monoNs()) * 10).rounded() / 10) }
        do {
            let reply = try await api.handsStatus()
            lastProbeAt = uptime()
            laneConfirmed = true
            let changes = store.applyStatus(reply)
            store.noteLane(available: true)
            log.log("hands_status", data: [
                "lane": "ok", "machine": .string(reply.machine.state.rawValue), "halted": .bool(reply.halted),
                "open": .int(reply.open), "admin": reply.machine.admin.map { .bool($0) } ?? .null,
                "update": reply.machine.update.map { .string($0.rawValue) } ?? .null, "ms": ms(),
                "trigger": .string(trigger.rawValue),
            ])
            emit(changes)
            // A 2xx with this phone's device token: the repair is over (it was paired again), so the next update runs
            // the loop again; until now nothing ever cleared a repair stop for the rest of the app run.
            repairStopped = false
            if let lastInput { update(lastInput) }
            return .available
        } catch {
            let code = (error as? AsterAPIError)?.code ?? "error"
            if api.handsLaneMissing {
                lastProbeAt = uptime()
                laneConfirmed = false
                store.noteLane(available: false)
                log.log("hands_status", data: ["lane": "missing", "ms": ms(), "trigger": .string(trigger.rawValue)])
                if let lastInput { update(lastInput) }
                return .laneMissing
            }
            log.log("hands_status", data: ["lane": "error", "code": .string(code), "ms": ms(),
                                           "trigger": .string(trigger.rawValue)])
            return .failed(code)
        }
    }

    // MARK: The loop

    private func loop(_ run: Int) async {
        var failures = 0
        var snapshotReason = "stored"
        while run == generation, !Task.isCancelled {
            if store.state.needsSnapshot {
                log.log("hands_pump", data: ["phase": "resync", "reason": .string(snapshotReason)])
                let requestedAt = store.now
                do {
                    let reply = try await api.handsJobs(includeClosed: true)
                    guard run == generation, !Task.isCancelled else { return }
                    failures = 0
                    laneConfirmed = true
                    emit(store.applySnapshot(reply, includesClosed: true, requestedAt: requestedAt))
                } catch {
                    guard run == generation else { return }
                    if await failed(error, failures: &failures, poll: nil, run: run) { return }
                    continue
                }
            }
            let started = ProbeClock.monoNs()
            do {
                let page = try await api.handsEvents(after: store.state.cursor, wait: Self.pollWait)
                guard run == generation, !Task.isCancelled else { return }
                let ms = ProbeClock.ms(from: started, to: ProbeClock.monoNs())
                failures = 0
                laneConfirmed = true
                if !page.events.isEmpty { logPage(page, ms: ms) }
                emit(store.apply(page))
                if store.state.needsSnapshot { snapshotReason = page.resync ? "resync" : "gap" }
                let delay = Self.pageDelay(page, ms: ms)
                if delay > 0 {
                    do { try await sleep(delay) } catch { return }
                }
            } catch {
                guard run == generation else { return }
                let ms = ProbeClock.ms(from: started, to: ProbeClock.monoNs())
                if await failed(error, failures: &failures, poll: ms, run: run) { return }
            }
        }
    }

    /// The wait after a page before the next poll: its retryAfterMs (at most 30 s), and at least the floor when it came
    /// back in under a second, whatever it held.
    static func pageDelay(_ page: HandsEventsPage, ms: Double) -> Double {
        var delay = page.retryAfterMs.map { min(Double(max(0, $0)) / 1_000, maxRetryAfter) } ?? 0
        if ms < pollFloor * 1_000 { delay = max(delay, pollFloor) }
        return delay
    }

    /// One failed call: logged, then a stop (repair, lane missing) or the next backoff step, which for a 429 is at least
    /// the wait it asks for (at most 60 s). True: the loop ends.
    private func failed(_ error: Error, failures: inout Int, poll ms: Double?, run: Int) async -> Bool {
        if Task.isCancelled || error is CancellationError { return true }
        let apiError = error as? AsterAPIError ?? AsterAPIError.transport("error")
        if let ms {
            log.log("hands_poll", data: ["status": .int(apiError.status), "code": .string(apiError.code),
                                         "ms": .double((ms * 10).rounded() / 10), "wait_s": .int(Self.pollWait)])
        }
        if apiError.requiresRepair {
            repairStopped = true
            finish(.repair)
            return true
        }
        if api.handsLaneMissing {
            laneConfirmed = false
            store.noteLane(available: false)
            finish(.laneMissing)
            return true
        }
        var delay = Self.backoff[min(failures, Self.backoff.count - 1)]
        if apiError.status == 429, let asked = apiError.retryAfter {
            delay = max(delay, min(asked, Self.maxRateLimitWait))
        }
        failures += 1
        log.log("hands_pump", data: ["phase": "backoff", "reason": .string(apiError.code), "delay_s": .int(Int(delay))])
        do {
            try await sleep(delay)
        } catch {
            return true
        }
        return run != generation || Task.isCancelled
    }

    private func logPage(_ page: HandsEventsPage, ms: Double) {
        var types: [String: Int] = [:]
        for event in page.events { types[Self.typeName(event.payload), default: 0] += 1 }
        log.log("hands_poll", data: [
            "status": .int(200), "n": .int(page.events.count), "ms": .double((ms * 10).rounded() / 10),
            "wait_s": .int(Self.pollWait), "types": .object(types.mapValues { .int($0) }),
        ])
    }

    private func emit(_ changes: [HandsChange]) {
        if !changes.isEmpty { onChanges?(changes) }
    }

    private static func typeName(_ payload: HandsUpPayload) -> String {
        switch payload {
        case .started: return "started"
        case .progress: return "progress"
        case .question: return "question"
        case .confirm: return "confirm"
        case .resolved: return "resolved"
        case .result: return "result"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        case .notice: return "notice"
        case .log: return "log"
        case .unknown: return "unknown"
        case .malformed: return "malformed"
        }
    }
}
