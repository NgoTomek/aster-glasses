// Cloud bridge (docs/cloud-bridge/WIRE.md §4, §8, §10; wave-2 build plan step P1): the phone's machine-job reducer.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
// HandsState holds the machine jobs the phone knows, the up-stream cursor, the machine record and the halt. It applies
// - the events long-poll's pages: in seq order and once; a gap or `resync` asks for a GET jobs?open=0 snapshot, and
//   the snapshot sets the cursor (WIRE §4 Events);
// - the job states of WIRE §10, mirroring the server's own rules: a cancelling or stopping job takes only resolved,
//   log, result, failed and cancelled; closed is final; a rejected answer re-opens its item (crit S24); a job with no
//   heartbeat for 90 s while the server calls the machine offline is stalled;
// - the jobs snapshot, keeping what only the phone has (its request and heard copy, the step log, decisions);
// - the phone's own optimistic moves: decide, cancel, stop everything and resume;
// - Remove from phone (P9): a closed job leaves this phone for good. The server keeps a closed job 24 h, so its id is kept
//   (`removed`, for HandsStoreCodec.removedKeep) and neither the snapshot nor a late event brings it back.
// Each apply says what changed, so the coordinator can update the task board, the lens and the phone.
// Nothing here is deployed, and nothing has run against aster-api, the bridge or the glasses.

import Foundation

enum HandsLocalDecision: Equatable, Sendable {
    case answer
    case approve
    case deny
}

/// The phone's own moves, applied before the server confirms them (WIRE §4: decide moves the job on at once).
enum HandsLocalAction: Equatable, Sendable {
    /// From the create reply: the JobView plus the phone's copy (clientJobId, request, heard).
    case created(HandsJob)
    case decided(jobId: String, ref: String, decision: HandsLocalDecision)
    /// From the cancel reply's state: cancelling, cancelled (a queued job) or stopping.
    case cancelRequested(jobId: String, state: HandsJobState)
    case stopAllRequested
    case resumeRequested
    /// Remove from phone (P9; design §1.8): a closed job only. No change is reported: the job is simply gone.
    case removed(jobId: String)
}

/// The bridge's acknowledgement of stop everything (`notice halted`), with its counts (B6).
struct HandsHaltNotice: Equatable, Sendable {
    var at: Date
    var aborted: Int?
    var cronPaused: Int?
}

enum HandsChange: Equatable, Sendable {
    case added(String)
    /// State, step, found lines, slot, log or limits changed.
    case updated(String)
    /// A question or confirm opened, or a rejected answer re-opened it.
    case needsYou(String)
    case resolved(String, HandsResolution)
    /// done, failed, cancelled or stopped.
    case closed(String)
    case notice(String, HandsNotice)
    case haltAcknowledged(HandsHaltNotice)
    case resumeAcknowledged
    /// The machine record or the halt changed.
    case machine
}

struct HandsState: Equatable, Sendable {
    var jobs: [String: HandsJob] = [:]
    /// The last up seq applied; the events poll asks for `after=cursor`.
    var cursor = 0
    var machine: HandsMachine?
    var halted = false
    var haltNotice: HandsHaltNotice?
    /// Set by a gap, a `resync` or an event the phone can't place; cleared by `applySnapshot`.
    var needsSnapshot = false
    /// Jobs removed from this phone (P9), with when: the server's copy never comes back (HandsStoreCodec keeps 48 h).
    var removed: [String: Date] = [:]

    /// Oldest first.
    var orderedJobs: [HandsJob] {
        jobs.values.sorted { ($0.createdAt, $0.no) < ($1.createdAt, $1.no) }
    }

    var openJobs: [HandsJob] { orderedJobs.filter(\.isOpen) }

    /// One decision card at a time, the oldest item first (design §5.5), whatever the job order.
    var needsYouQueue: [HandsJob] {
        jobs.values.filter(\.needsDecision)
            .sorted { ($0.pendingOrder ?? Int.max, $0.no) < ($1.pendingOrder ?? Int.max, $1.no) }
    }

    // MARK: The events poll

    /// A page of the events long-poll. `resync` asks for a snapshot and leaves the cursor; events apply in seq order
    /// up to the first gap. `halted` and the machine are the server's truth at reply time.
    @discardableResult
    mutating func apply(_ page: HandsEventsPage, now: Date) -> [HandsChange] {
        var changes: [HandsChange] = []
        if page.resync {
            needsSnapshot = true
        } else {
            // apply(_:) skips a duplicate, and at a gap applies nothing more and asks for the snapshot.
            for event in page.events.sorted(by: { $0.seq < $1.seq }) { changes += apply(event) }
        }
        Self.combine(noteHalted(page.halted), into: &changes)
        if let machine = page.machine { Self.combine(noteMachine(machine, now: now), into: &changes) }
        return changes
    }

    /// One up event: a seq at or below the cursor is a duplicate; a seq past cursor + 1 is a gap.
    @discardableResult
    mutating func apply(_ event: HandsUpEvent) -> [HandsChange] {
        guard event.seq > cursor else { return [] }
        guard event.seq == cursor + 1 else {
            needsSnapshot = true
            return []
        }
        cursor = event.seq
        return applyInOrder(event)
    }

    /// The status reply: the machine and the halt.
    @discardableResult
    mutating func applyStatus(_ reply: HandsStatusReply, now: Date) -> [HandsChange] {
        var changes = noteHalted(reply.halted)
        Self.combine(noteMachine(reply.machine, now: now), into: &changes)
        return changes
    }

    /// A machine record (status, create or events reply), and WIRE §10's stalled rule mirrored: running or needs_you
    /// with no heartbeat for 90 s goes stalled, and a fresh heartbeat brings it back. The phone stalls a job only while
    /// the server also calls the machine offline, so a fast phone clock never stalls a live machine.
    @discardableResult
    mutating func noteMachine(_ value: HandsMachine, now: Date) -> [HandsChange] {
        var changes: [HandsChange] = []
        if machine != value {
            machine = value
            changes.append(.machine)
        }
        guard value.state != .never, let seen = value.lastSeen else { return changes }
        let quiet = value.state == .offline && now.timeIntervalSince(seen) >= Double(HandsLimits.Clocks.stalledAfterSec)
        for job in orderedJobs {
            var next = job
            if quiet, job.state == .running || job.state == .needsYou {
                next.state = .stalled
            } else if !quiet, job.state == .stalled {
                next.state = job.hasOpenItem ? .needsYou : .running
            }
            if next != job {
                jobs[job.jobId] = next
                changes.append(.updated(job.jobId))
            }
        }
        return changes
    }

    // MARK: The phone's own moves

    @discardableResult
    mutating func apply(_ action: HandsLocalAction, now: Date) -> [HandsChange] {
        switch action {
        case .created(let job):
            return insert(job, now: now)

        case .decided(let jobId, let ref, let decision):
            guard var job = jobs[jobId], job.isOpen, let pending = job.pending, pending.ref == ref, !pending.decided else {
                return []
            }
            job.pending?.decided = true
            if job.state == .needsYou { job.state = .running }
            if decision == .approve, pending.confirm?.verb.actsAsHim == true { job.approvedAct = true }
            job.localChangeAt = now
            jobs[jobId] = job
            return [.updated(jobId)]

        case .cancelRequested(let jobId, let state):
            guard var job = jobs[jobId], job.isOpen,
                  state == .cancelling || state == .cancelled || state == .stopping else { return [] }
            job.localChangeAt = now
            if state == .cancelled {
                Self.close(&job, as: .cancelled, at: now)
                jobs[jobId] = job
                return [.closed(jobId)]
            }
            job.state = state
            jobs[jobId] = job
            return [.updated(jobId)]

        case .stopAllRequested:
            // A new stop waits for its own acknowledgement; stopping again while halted changes nothing (WIRE §4).
            if !halted { haltNotice = nil }
            var changes = noteHalted(true)
            for job in orderedJobs where job.isOpen && job.state != .stopping {
                var next = job
                next.localChangeAt = now
                if job.state == .queued {
                    Self.close(&next, as: .stopped, at: now)
                    changes.append(.closed(job.jobId))
                } else {
                    next.state = .stopping
                    changes.append(.updated(job.jobId))
                }
                jobs[job.jobId] = next
            }
            return changes

        case .resumeRequested:
            return noteHalted(false)

        case .removed(let jobId):
            guard let job = jobs[jobId], !job.isOpen else { return [] }
            jobs[jobId] = nil
            removed[jobId] = now
            return []
        }
    }

    // MARK: The jobs snapshot

    /// GET jobs (`includesClosed` for open=0, as a resync needs). The server's fields win, except that a move this
    /// phone made after the snapshot was requested stays while the server still calls the job open. A full snapshot
    /// closes, as gone, an open job it no longer lists, unless the phone added it after the request. The cursor moves
    /// to the snapshot's upSeq, even backwards (a workspace that was reset).
    @discardableResult
    mutating func applySnapshot(_ reply: HandsJobsReply, includesClosed: Bool, requestedAt: Date,
                                now: Date) -> [HandsChange] {
        var changes: [HandsChange] = []
        for view in reply.jobs where removed[view.jobId] == nil {
            guard let local = jobs[view.jobId] else {
                var job = view
                job.addedAt = now
                if job.pending != nil { job.pendingOrder = reply.upSeq }
                jobs[view.jobId] = job
                changes.append(.added(view.jobId))
                continue
            }
            let keepLocal = (local.localChangeAt ?? .distantPast) > requestedAt
            let merged = Self.merge(view, into: local, keepLocalState: keepLocal, newItemOrder: reply.upSeq)
            if merged != local {
                jobs[view.jobId] = merged
                changes.append(Self.change(from: local, to: merged))
            }
        }
        if includesClosed {
            let listed = Set(reply.jobs.map(\.jobId)).union(reply.skippedJobIds)
            for job in orderedJobs where job.isOpen && !listed.contains(job.jobId)
                && (job.addedAt ?? .distantPast) <= requestedAt {
                var gone = job
                gone.error = HandsJobError(code: HandsJobError.goneCode, text: "")
                Self.close(&gone, as: .failed, at: now)
                jobs[job.jobId] = gone
                changes.append(.closed(job.jobId))
            }
        }
        cursor = reply.upSeq
        needsSnapshot = false
        return changes
    }

    // MARK: Internals

    private mutating func insert(_ incoming: HandsJob, now: Date) -> [HandsChange] {
        guard let existing = jobs[incoming.jobId] else {
            var job = incoming
            job.addedAt = now
            if job.pending != nil { job.pendingOrder = cursor }
            jobs[job.jobId] = job
            return [.added(job.jobId)]
        }
        // A create retry answers the job as it is now: the server's fields, plus any copy the phone sent.
        var merged = Self.merge(incoming, into: existing, keepLocalState: false, newItemOrder: cursor)
        if let clientJobId = incoming.clientJobId { merged.clientJobId = clientJobId }
        if let request = incoming.request { merged.request = request }
        if !incoming.heard.isEmpty { merged.heard = incoming.heard }
        guard merged != existing else { return [] }
        jobs[incoming.jobId] = merged
        return [Self.change(from: existing, to: merged)]
    }

    private mutating func applyInOrder(_ event: HandsUpEvent) -> [HandsChange] {
        switch event.payload {
        case .unknown, .malformed: return []
        default: break
        }
        guard let jobId = event.jobId else { return applyWorkspace(event) }
        guard let original = jobs[jobId] else {
            // Removed from this phone (P9): nothing to place, nothing to ask for.
            if removed[jobId] != nil { return [] }
            // A job this phone never saw (a lost create reply): the snapshot brings it.
            needsSnapshot = true
            return []
        }
        guard original.isOpen else { return [] }    // closed is final (WIRE §10)

        var job = original
        var specific: [HandsChange] = []
        // Any event ends a stall: needs_you while an item is open, else running (WIRE §10).
        if job.state == .stalled { job.state = job.hasOpenItem ? .needsYou : .running }
        switch event.payload {
        case .started(let started):
            if job.state == .queued {
                job.state = .running
                job.startedAt = event.at
                job.runtime = started.runtime
                job.waitingForSlot = false
            }
        case .progress(let progress):
            if job.state.takesProgress { Self.applyProgress(progress, at: event.at, to: &job) }
        case .question(let question):
            if Self.takesNewItem(job) {
                Self.open(.question(question), seq: event.seq, in: &job)
                specific.append(.needsYou(jobId))
            }
        case .confirm(let confirm):
            if Self.takesNewItem(job) {
                Self.open(.confirm(confirm), seq: event.seq, in: &job)
                specific.append(.needsYou(jobId))
            }
        case .resolved(let resolved):
            specific += resolve(resolved, at: event.at, jobId: jobId, in: &job)
        case .result(let result):
            job.result = result
            Self.close(&job, as: .done, at: event.at)
        case .failed(let error):
            job.error = error
            Self.close(&job, as: .failed, at: event.at)
        case .cancelled(let cancelled):
            Self.close(&job, as: cancelled.by == .stopAll ? .stopped : .cancelled, at: event.at)
        case .notice(let notice):
            if job.state.takesProgress {
                job.notices.append(HandsJobNotice(at: event.at, code: notice.code, header: notice.header))
                Self.trim(&job.notices, to: HandsLimits.notices)
                specific.append(.notice(jobId, notice))
            }
        case .log(let log):
            job.logs.append(HandsLogLine(at: event.at, text: log.text))
            Self.trim(&job.logs, to: HandsLimits.Log.perJob)
        case .unknown, .malformed:
            break
        }
        guard job != original else { return specific }
        jobs[jobId] = job
        if !job.isOpen { return [.closed(jobId)] }
        return specific.isEmpty ? [.updated(jobId)] : specific
    }

    /// The workspace notices: the bridge's acknowledgement of stop everything, and of resume.
    private mutating func applyWorkspace(_ event: HandsUpEvent) -> [HandsChange] {
        guard case .notice(let notice) = event.payload else { return [] }
        switch notice.code {
        case HandsNotice.halted:
            let ack = HandsHaltNotice(at: event.at, aborted: notice.aborted, cronPaused: notice.cronPaused)
            haltNotice = ack
            return [.haltAcknowledged(ack)]
        case HandsNotice.resumed:
            haltNotice = nil
            return [.resumeAcknowledged]
        default:
            return []
        }
    }

    private mutating func resolve(_ resolved: HandsResolved, at time: Date, jobId: String,
                                  in job: inout HandsJob) -> [HandsChange] {
        let held = job.pending.flatMap { $0.ref == resolved.ref ? $0 : nil }
        let kind: HandsPendingKind = held?.kind ?? (resolved.ref.hasPrefix("c_") ? .confirm : .question)
        let resolution = HandsResolution(ref: resolved.ref, kind: kind, outcome: resolved.outcome, by: resolved.by,
                                         verb: held?.confirm?.verb, at: time)
        job.lastResolution = resolution
        if resolved.outcome == .approved, held?.confirm?.verb.actsAsHim == true { job.approvedAct = true }
        var changes: [HandsChange] = [.resolved(jobId, resolution)]
        if held == nil {
            // A rejection can only re-open an item the phone still holds; the snapshot rebuilds it.
            if resolved.outcome == .rejected { needsSnapshot = true }
        } else if resolved.outcome == .rejected {
            job.pending?.decided = false
            if job.state == .running || job.state == .needsYou {
                job.state = .needsYou
                changes.append(.needsYou(jobId))
            }
        } else {
            job.pending = nil
            job.pendingOrder = nil
            if job.state == .needsYou { job.state = .running }
        }
        return changes
    }

    private static func takesNewItem(_ job: HandsJob) -> Bool {
        (job.state == .running || job.state == .needsYou) && !job.hasOpenItem
    }

    private static func open(_ item: HandsPending.Item, seq: Int, in job: inout HandsJob) {
        job.pending = HandsPending(item: item, decided: false)
        job.pendingOrder = seq
        job.state = .needsYou
    }

    private static func applyProgress(_ progress: HandsProgress, at time: Date, to job: inout HandsJob) {
        if let step = progress.step {
            if job.steps.last?.text != step {
                job.steps.append(HandsLogLine(at: time, text: step))
                trim(&job.steps, to: HandsLimits.stepLog)
            }
            job.lastStep = step
        }
        job.found = progress.found
        job.waitingForSlot = progress.slot == .waiting
    }

    private static func close(_ job: inout HandsJob, as state: HandsJobState, at time: Date) {
        job.state = state
        job.closedAt = time
        job.pending = nil
        job.pendingOrder = nil
        job.waitingForSlot = false
    }

    private static func trim<T>(_ list: inout [T], to limit: Int) {
        if list.count > limit { list.removeFirst(list.count - limit) }
    }

    /// The server's fields from a JobView over the phone's copy, which keeps what only the phone has.
    private static func merge(_ view: HandsJob, into local: HandsJob, keepLocalState: Bool,
                              newItemOrder: Int) -> HandsJob {
        var job = local
        job.no = view.no
        job.kind = view.kind
        job.label = view.label
        job.understood = view.understood
        job.createdAt = view.createdAt
        job.startedAt = view.startedAt
        job.lastStep = view.lastStep
        job.found = view.found
        job.limits = view.limits
        // A closed view always wins; an open one gives way to a newer move of this phone.
        guard !(keepLocalState && view.isOpen) else { return job }
        job.state = view.state
        job.closedAt = view.closedAt
        job.result = view.result
        job.error = view.error
        if view.pending?.ref != local.pending?.ref { job.pendingOrder = view.pending == nil ? nil : newItemOrder }
        job.pending = view.pending
        if !view.isOpen {
            job.pending = nil
            job.pendingOrder = nil
            job.waitingForSlot = false
        }
        return job
    }

    private static func change(from old: HandsJob, to new: HandsJob) -> HandsChange {
        if old.isOpen && !new.isOpen { return .closed(new.jobId) }
        if new.needsDecision && (!old.needsDecision || old.pending?.ref != new.pending?.ref) { return .needsYou(new.jobId) }
        return .updated(new.jobId)
    }

    private mutating func noteHalted(_ value: Bool) -> [HandsChange] {
        guard value != halted else { return [] }
        halted = value
        if !value { haltNotice = nil }
        return [.machine]
    }

    private static func combine(_ more: [HandsChange], into changes: inout [HandsChange]) {
        for change in more where !(change == .machine && changes.contains(.machine)) { changes.append(change) }
    }
}
