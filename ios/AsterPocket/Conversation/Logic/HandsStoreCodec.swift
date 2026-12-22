// Cloud bridge (docs/wave2/cloud-bridge-design.md §3.3, §5.4, §5.10, §5.11; crits S9, S19; wave-2 build plan step P7):
// the phone's own copy of its machine jobs, as one file (`Application Support/Hands/jobs.json`, written by HandsStore).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
// - HandsStoreSnapshot: the reducer's HandsState (jobs, cursor, machine, halt) plus what only this phone keeps beside
//   it: a memo per job (off the record; the conversation it was asked in and the ask line's id, crit S9), the last
//   lane answer (crit S19), whether a machine was ever paired, and when the machine was last heard.
// - HandsStoreCodec: the file format. A job is stored as its JobView (WIRE §6) plus the phone's own fields, and read
//   back through HandsWire.job, so a stored job passes the same checks as one from the server.
//   - At most 200 jobs and 30 days (design §3.3: the phone keeps its own copy for 30 days). Open jobs come first; the
//     oldest closed jobs go first.
//   - A closed off-the-record job keeps its shape and times but none of its words (design §5.10): no label, request,
//     heard words, steps, found lines, result, log, error text or secret name; its memo forgets the conversation.
//     Open off-the-record jobs keep their text until they close, and the in-memory state keeps it for delivery. A job
//     only a snapshot brought (its create reply was lost) has no memo of its own and is kept as off the record.
//   - Tolerant: unknown keys are ignored, a record that doesn't read is skipped, a missing key takes its default.
//   - Jobs removed from the phone (P9) keep their ids for 48 h, so the server's 24 h copy never comes back.
// Nothing here is deployed, and nothing has run against aster-api, the bridge or the glasses.

import Foundation

/// What only this phone knows about a machine job (design §5.10). The coordinator (P8) sets it at create.
struct HandsJobMemo: Equatable, Sendable {
    /// Asked off the record: no History card, no archive aside, and its text leaves the file when it closes.
    var offRecord = false
    /// The conversation the job was asked in, and its start: late History cards and asides go there (crit S9).
    var conversationId: UUID?
    var conversationStartedAt: Date?
    /// The ask line's id in the memory archive (the do_task aside), so a late result lands under it (crit S9).
    var askLineId: UUID?
    /// Crit S10 (P8c): its result was given (spoken, or its card went up): a later conversation does not re-seed it.
    var given = false
    /// Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 3): asked in a turn the wearer asked to keep
    /// private ("Privately, ask the machine to …", or "Keep that private." after it). A later conversation's re-seed
    /// writes no journal record of its result and puts none of its words in the Tasks line (HandsCoordinator.reseed).
    /// Not off the record: the job keeps its words in this phone's file, open or closed.
    var isPrivate = false
}

/// The last answer to "does aster-api have the lane?" (crit S19), so a cold start's first voice call can decide on
/// `hands` before the probe answers.
struct HandsRememberedLane: Equatable, Sendable {
    var available: Bool
    var at: Date
}

/// Everything HandsStore keeps.
struct HandsStoreSnapshot: Equatable, Sendable {
    var state = HandsState()
    /// By job id; a memo without its job is not kept.
    var memos: [String: HandsJobMemo] = [:]
    var lane: HandsRememberedLane?
    /// A machine was paired on this phone at some point (HandsPhoneState.everPaired; sticky after a revoke).
    var everPaired = false
    /// When the phone last heard the machine's state (HandsPhoneState.checkedAt).
    var machineCheckedAt: Date?
}

extension HandsStoreSnapshot {
    /// A page of the events long-poll (HandsState.apply); its machine record counts as hearing from the machine.
    @discardableResult
    mutating func apply(_ page: HandsEventsPage, now: Date) -> [HandsChange] {
        let changes = state.apply(page, now: now)
        if let machine = page.machine { heard(machine, at: now) }
        return changes
    }

    /// The status reply: the machine and the halt.
    @discardableResult
    mutating func applyStatus(_ reply: HandsStatusReply, now: Date) -> [HandsChange] {
        let changes = state.applyStatus(reply, now: now)
        heard(reply.machine, at: now)
        return changes
    }

    /// The create reply's machine record (the job itself goes through `apply(.created(_:))`).
    @discardableResult
    mutating func noteMachine(_ machine: HandsMachine, now: Date) -> [HandsChange] {
        let changes = state.noteMachine(machine, now: now)
        heard(machine, at: now)
        return changes
    }

    /// GET jobs. Fail closed (design §5.10): a job the phone learned only from a snapshot (its create reply was lost after
    /// the server made it) has no memo, and a JobView says nothing of off the record (WIRE §6). It is kept as off the
    /// record (its words leave the file when it closes; no History card, aside or journal record of it) until a create
    /// reply sets the job's own memo.
    @discardableResult
    mutating func applySnapshot(_ reply: HandsJobsReply, includesClosed: Bool, requestedAt: Date,
                                now: Date) -> [HandsChange] {
        let changes = state.applySnapshot(reply, includesClosed: includesClosed, requestedAt: requestedAt, now: now)
        for case .added(let jobId) in changes where memos[jobId] == nil { memos[jobId] = HandsJobMemo(offRecord: true) }
        return changes
    }

    @discardableResult
    mutating func apply(_ action: HandsLocalAction, now: Date) -> [HandsChange] {
        state.apply(action, now: now)
    }

    mutating func setMemo(_ memo: HandsJobMemo, for jobId: String) { memos[jobId] = memo }

    mutating func noteLane(available: Bool, at: Date) { lane = HandsRememberedLane(available: available, at: at) }

    /// The remembered lane while it may stand in for a probe (HandsPumpPolicy.rememberedLaneLifetime), else nil.
    func rememberedLane(now: Date) -> HandsRememberedLane? {
        guard let lane, HandsPumpPolicy.rememberedLaneUsable(savedAt: lane.at, now: now) else { return nil }
        return lane
    }

    private mutating func heard(_ machine: HandsMachine, at: Date) {
        machineCheckedAt = at
        if machine.state != .never { everPaired = true }
    }
}

enum HandsStoreCodec {
    static let version = 1
    static let maxJobs = 200
    static let maxAge: TimeInterval = 30 * 86_400
    /// A removed job's id is kept this long (P9): the server deletes a closed job 24 h after it closes.
    static let removedKeep: TimeInterval = 2 * 86_400

    // MARK: Retention and redaction

    /// The caps alone, for the in-memory copy: at most 200 jobs (open first, then the newest closed) within 30 days of
    /// their close (or of their creation while open). Memos go with their jobs. Text stays: the coordinator may still
    /// be delivering a closed job.
    static func retained(_ snapshot: HandsStoreSnapshot, now: Date) -> HandsStoreSnapshot {
        var out = snapshot
        let cutoff = now.addingTimeInterval(-maxAge)
        let fresh = snapshot.state.jobs.values.filter { reference($0) >= cutoff }
        let open = fresh.filter(\.isOpen).sorted(by: newerFirst)
        let closed = fresh.filter { !$0.isOpen }.sorted(by: newerFirst)
        let kept = Array((open + closed).prefix(maxJobs))
        out.state.jobs = Dictionary(uniqueKeysWithValues: kept.map { ($0.jobId, $0) })
        out.memos = snapshot.memos.filter { out.state.jobs[$0.key] != nil }
        out.state.removed = snapshot.state.removed.filter { now.timeIntervalSince($0.value) <= removedKeep }
        return out
    }

    /// What the file holds, and so what a reload gives: the caps, a closed off-the-record job without its words, and
    /// no halt notice (the "Stopped" card's moment).
    static func stored(_ snapshot: HandsStoreSnapshot, now: Date) -> HandsStoreSnapshot {
        var out = retained(snapshot, now: now)
        out.state.haltNotice = nil
        for (id, job) in out.state.jobs where !job.isOpen && out.memos[id]?.offRecord == true {
            out.state.jobs[id] = redacted(job)
            out.memos[id] = HandsJobMemo(offRecord: true)
        }
        return out
    }

    /// A closed off-the-record job as the file keeps it: state, kind, number, times, deadlines, codes and flags.
    static func redacted(_ job: HandsJob) -> HandsJob {
        var out = job
        out.label = ""
        out.understood = ""
        out.lastStep = nil
        out.found = []
        out.pending = nil
        out.result = nil
        out.error = job.error.map { HandsJobError(code: $0.code, text: "") }
        out.request = nil
        out.heard = []
        out.steps = []
        out.logs = []
        out.notices = job.notices.map { HandsJobNotice(at: $0.at, code: $0.code, header: nil) }
        return out
    }

    private static func reference(_ job: HandsJob) -> Date { job.closedAt ?? job.createdAt }

    private static func newerFirst(_ a: HandsJob, _ b: HandsJob) -> Bool {
        let (ra, rb) = (reference(a), reference(b))
        return ra != rb ? ra > rb : a.no > b.no
    }

    // MARK: Encode

    static func encode(_ snapshot: HandsStoreSnapshot, now: Date) -> Data {
        let clock = Clock()
        let s = stored(snapshot, now: now)
        let jobs = s.state.orderedJobs.map { job -> JSONValue in
            .object(["view": view(job, clock), "phone": phone(job, clock), "memo": memo(s.memos[job.jobId], clock)])
        }
        var file: [String: JSONValue] = [
            "version": .int(version),
            "cursor": .int(s.state.cursor),
            "needsSnapshot": .bool(s.state.needsSnapshot),
            "halted": .bool(s.state.halted),
            "everPaired": .bool(s.everPaired),
            "machine": s.state.machine.map { machine($0, clock) } ?? .null,
            "machineCheckedAt": clock.text(s.machineCheckedAt),
            "jobs": .array(jobs),
            "removed": .object(s.state.removed.mapValues { clock.text($0) }),
        ]
        if let lane = s.lane {
            file["lane"] = .object(["available": .bool(lane.available), "at": clock.text(lane.at)])
        } else {
            file["lane"] = .null
        }
        return JSONValue.object(file).encodedData()
    }

    /// The job as a JobView (WIRE §6), read back by HandsWire.job.
    private static func view(_ job: HandsJob, _ clock: Clock) -> JSONValue {
        .object([
            "jobId": .string(job.jobId),
            "no": .int(job.no),
            "state": .string(job.state.rawValue),
            "kind": .string(job.kind.rawValue),
            "label": .string(job.label),
            "understood": .string(job.understood),
            "createdAt": clock.text(job.createdAt),
            "startedAt": clock.text(job.startedAt),
            "closedAt": clock.text(job.closedAt),
            "lastStep": job.lastStep.map { .string($0) } ?? .null,
            "found": .array(job.found.map { .string($0) }),
            "pending": job.pending.map { pending($0, clock) } ?? .null,
            "result": job.result.map { result($0, clock) } ?? .null,
            "error": job.error.map { .object(["code": .string($0.code), "text": .string($0.text)]) } ?? .null,
            "limits": .object([
                "softSec": job.limits.softSec.map { .int($0) } ?? .null,
                "wrapSec": .int(job.limits.wrapSec),
                "hardSec": .int(job.limits.hardSec),
                "extended": .bool(job.limits.extended),
            ]),
        ])
    }

    private static func pending(_ pending: HandsPending, _ clock: Clock) -> JSONValue {
        switch pending.item {
        case .question(let q):
            return .object([
                "kind": "question", "decided": .bool(pending.decided), "ref": .string(q.ref), "header": .string(q.header),
                "question": .string(q.question), "options": .array(q.options.map { .string($0) }),
                "multi": .bool(q.multi), "other": .bool(q.other), "expiresAt": clock.text(q.expiresAt),
            ])
        case .confirm(let c):
            return .object([
                "kind": "confirm", "decided": .bool(pending.decided), "ref": .string(c.ref), "verb": .string(c.verb.rawValue),
                "title": .string(c.title), "target": .string(c.target), "recipients": .array(c.recipients.map { .string($0) }),
                "preview": .string(c.preview), "risk": .string(c.risk.rawValue), "source": .string(c.source),
                "expiresAt": clock.text(c.expiresAt),
            ])
        }
    }

    private static func result(_ result: HandsResult, _ clock: Clock) -> JSONValue {
        .object([
            "hero": .string(result.hero),
            "label": .string(result.label),
            "rows": .array(result.rows.map { .object(["label": .string($0.label), "value": .string($0.value)]) }),
            "summary": .string(result.summary),
            "sources": .array(result.sources.map { .object(["name": .string($0.name), "url": .string($0.url.absoluteString)]) }),
            "checkedAt": clock.text(result.checkedAt),
            "confidence": .string(result.confidence.rawValue),
            "private": .bool(result.isPrivate),
            "stoppedAt": result.stoppedAt.map { .int($0) } ?? .null,
        ])
    }

    /// The fields JobView leaves out, kept by this phone.
    private static func phone(_ job: HandsJob, _ clock: Clock) -> JSONValue {
        .object([
            "clientJobId": job.clientJobId.map { .string($0) } ?? .null,
            "request": job.request.map { .string($0) } ?? .null,
            "heard": .array(job.heard.map { .string($0) }),
            "steps": .array(job.steps.map { line($0, clock) }),
            "logs": .array(job.logs.map { line($0, clock) }),
            "notices": .array(job.notices.map {
                .object(["at": clock.text($0.at), "code": .string($0.code), "header": $0.header.map { .string($0) } ?? .null])
            }),
            "waitingForSlot": .bool(job.waitingForSlot),
            "runtime": job.runtime.map { .string($0) } ?? .null,
            "lastResolution": job.lastResolution.map { r -> JSONValue in
                .object(["ref": .string(r.ref), "kind": .string(r.kind.rawValue), "outcome": .string(r.outcome.rawValue),
                         "by": .string(r.by.rawValue), "verb": r.verb.map { .string($0.rawValue) } ?? .null,
                         "at": clock.text(r.at)])
            } ?? .null,
            "approvedAct": .bool(job.approvedAct),
            "pendingOrder": job.pendingOrder.map { .int($0) } ?? .null,
            // The phone cut the pending confirm to WIRE's limits: its stored text is within them, so a reload could not
            // see the cut again.
            "pendingCut": .bool(job.pending?.confirm?.cut == true),
            "addedAt": clock.text(job.addedAt),
            "localChangeAt": clock.text(job.localChangeAt),
        ])
    }

    private static func line(_ line: HandsLogLine, _ clock: Clock) -> JSONValue {
        .object(["at": clock.text(line.at), "text": .string(line.text)])
    }

    private static func memo(_ memo: HandsJobMemo?, _ clock: Clock) -> JSONValue {
        guard let memo else { return .null }
        return .object([
            "offRecord": .bool(memo.offRecord),
            "conversationId": memo.conversationId.map { .string($0.uuidString) } ?? .null,
            "conversationStartedAt": clock.text(memo.conversationStartedAt),
            "askLineId": memo.askLineId.map { .string($0.uuidString) } ?? .null,
            "given": .bool(memo.given),
            "private": .bool(memo.isPrivate),
        ])
    }

    private static func machine(_ m: HandsMachine, _ clock: Clock) -> JSONValue {
        .object([
            "state": .string(m.state.rawValue),
            "bridgeId": m.bridgeId.map { .string($0) } ?? .null,
            "name": m.name.map { .string($0) } ?? .null,
            "runtime": m.runtime.map { .string($0) } ?? .null,
            "version": m.version.map { .string($0) } ?? .null,
            "runtimeVersion": m.runtimeVersion.map { .string($0) } ?? .null,
            "gateway": .string(m.gateway.rawValue),
            "admin": m.admin.map { .bool($0) } ?? .null,
            "update": m.update.map { .string($0.rawValue) } ?? .null,
            "updateAt": clock.text(m.updateAt),
            "lastSeen": clock.text(m.lastSeen),
        ])
    }

    // MARK: Decode

    /// nil when the bytes are not a JSON object. Retention applies again (a file saved long ago may hold old jobs).
    static func decode(_ data: Data, now: Date) -> HandsStoreSnapshot? {
        guard let file = JSONValue.decode(data), file.objectValue != nil else { return nil }
        let clock = Clock()
        var s = HandsStoreSnapshot()
        s.state.cursor = max(0, file["cursor"]?.intValue ?? 0)
        s.state.needsSnapshot = file["needsSnapshot"]?.boolValue ?? false
        s.state.halted = file["halted"]?.boolValue ?? false
        s.state.machine = file["machine"].flatMap { HandsWire.machine($0, clock.parser) }
        s.everPaired = file["everPaired"]?.boolValue ?? false
        s.machineCheckedAt = clock.date(file["machineCheckedAt"])
        for (id, at) in file["removed"]?.objectValue ?? [:] {
            if let date = clock.date(at) { s.state.removed[id] = date }
        }
        if let lane = file["lane"], let available = lane["available"]?.boolValue, let at = clock.date(lane["at"]) {
            s.lane = HandsRememberedLane(available: available, at: at)
        }
        for record in file["jobs"]?.arrayValue ?? [] {
            guard let view = record["view"], var job = HandsWire.job(view, clock.parser) else { continue }
            if let phone = record["phone"] { fill(&job, from: phone, clock) }
            s.state.jobs[job.jobId] = job
            if let memo = record["memo"].flatMap({ memo($0, clock) }) { s.memos[job.jobId] = memo }
        }
        return stored(s, now: now)
    }

    private static func fill(_ job: inout HandsJob, from phone: JSONValue, _ clock: Clock) {
        job.clientJobId = phone["clientJobId"]?.stringValue
        job.request = phone["request"]?.stringValue
        job.heard = (phone["heard"]?.arrayValue ?? []).compactMap(\.stringValue)
        job.steps = lines(phone["steps"], clock)
        job.logs = lines(phone["logs"], clock)
        job.notices = (phone["notices"]?.arrayValue ?? []).compactMap { item in
            guard let at = clock.date(item["at"]), let code = item["code"]?.stringValue else { return nil }
            return HandsJobNotice(at: at, code: code, header: item["header"]?.stringValue)
        }
        job.waitingForSlot = phone["waitingForSlot"]?.boolValue ?? false
        job.runtime = phone["runtime"]?.stringValue
        if let r = phone["lastResolution"], let ref = r["ref"]?.stringValue,
           let kind = r["kind"]?.stringValue.flatMap(HandsPendingKind.init(rawValue:)),
           let outcome = r["outcome"]?.stringValue.flatMap(HandsOutcome.init(rawValue:)),
           let by = r["by"]?.stringValue.flatMap(HandsResolvedBy.init(rawValue:)), let at = clock.date(r["at"]) {
            job.lastResolution = HandsResolution(ref: ref, kind: kind, outcome: outcome, by: by,
                                                 verb: r["verb"]?.stringValue.flatMap(HandsConfirmVerb.init(rawValue:)), at: at)
        }
        job.approvedAct = phone["approvedAct"]?.boolValue ?? false
        // The needs-you order only matters while an item is held.
        job.pendingOrder = job.pending == nil ? nil : phone["pendingOrder"]?.intValue
        if phone["pendingCut"]?.boolValue == true, let pending = job.pending, case .confirm(var confirm) = pending.item {
            confirm.cut = true
            job.pending = HandsPending(item: .confirm(confirm), decided: pending.decided)
        }
        job.addedAt = clock.date(phone["addedAt"])
        job.localChangeAt = clock.date(phone["localChangeAt"])
    }

    private static func lines(_ value: JSONValue?, _ clock: Clock) -> [HandsLogLine] {
        (value?.arrayValue ?? []).compactMap { item in
            guard let at = clock.date(item["at"]), let text = item["text"]?.stringValue else { return nil }
            return HandsLogLine(at: at, text: text)
        }
    }

    private static func memo(_ value: JSONValue, _ clock: Clock) -> HandsJobMemo? {
        guard value.objectValue != nil else { return nil }
        return HandsJobMemo(offRecord: value["offRecord"]?.boolValue ?? false,
                            conversationId: value["conversationId"]?.stringValue.flatMap(UUID.init(uuidString:)),
                            conversationStartedAt: clock.date(value["conversationStartedAt"]),
                            askLineId: value["askLineId"]?.stringValue.flatMap(UUID.init(uuidString:)),
                            given: value["given"]?.boolValue ?? false,
                            isPrivate: value["private"]?.boolValue ?? false)
    }

    /// RFC 3339 in UTC with milliseconds, as every time on the wire (WIRE §2), written and read with one parser for the
    /// whole file (HandsWire.TimeParser, the rule unchanged: with a fraction first, then whole seconds). HandsStore decodes
    /// on the main actor at launch, before the first frame: a parser per stored time (two new formatters each) stalled
    /// it for seconds once a month of jobs was kept.
    private struct Clock {
        let parser = HandsWire.TimeParser()

        func text(_ date: Date?) -> JSONValue { date.map { .string(parser.fractional.string(from: $0)) } ?? .null }
        func date(_ value: JSONValue?) -> Date? { parser.parse(value?.stringValue) }
    }
}
