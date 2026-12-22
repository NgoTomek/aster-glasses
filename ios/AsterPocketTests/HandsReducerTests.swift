// Cloud bridge P1 (docs/cloud-bridge/WIRE.md §4, §8, §10; wave-2 build plan step P1): the phone's job reducer.
// Up events apply in seq order, once; a gap or a resync asks for a snapshot, which sets the cursor; the job states
// follow WIRE §10, including stalled, stopping and a rejected answer that re-opens its item (crit S24); a job lost after
// an approved send is Interrupted and offers no Try again (crit S15); the needs-you queue is oldest item first; the step
// log keeps 50 lines and found the 3 newest distinct lines. The whole fixture day replays to the server's own JobViews.
// Synthetic data only; nothing here has run against aster-api, the bridge, the phone or the glasses.

import XCTest

final class HandsReducerTests: XCTestCase {

    // MARK: Helpers

    static let base = HandsWireTests.iso("2026-10-24T08:00:00.000Z")

    static func t(_ seconds: Int) -> Date { base.addingTimeInterval(TimeInterval(seconds)) }

    static func at(_ seconds: Int) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: t(seconds))
    }

    static func view(_ id: String, no: Int, state: String = "queued", kind: String = "prices",
                     created: String = "2026-10-24T08:00:00.000Z", started: String? = nil, closed: String? = nil,
                     lastStep: String? = nil, found: [String] = [], pending: JSONValue = .null,
                     result: JSONValue = .null, error: JSONValue = .null) -> JSONValue {
        .object([
            "jobId": .string(id), "no": .int(no), "state": .string(state), "kind": .string(kind),
            "label": "Flights WAW", "understood": "LON → WAW · Mon 2 Nov · direct", "createdAt": .string(created),
            "startedAt": started.map { .string($0) } ?? .null, "closedAt": closed.map { .string($0) } ?? .null,
            "lastStep": lastStep.map { .string($0) } ?? .null, "found": .array(found.map { .string($0) }),
            "pending": pending, "result": result, "error": error,
            "limits": ["softSec": 20, "wrapSec": 45, "hardSec": 60, "extended": false],
        ])
    }

    static func job(_ id: String, no: Int, state: String = "queued", kind: String = "prices",
                    created: String = "2026-10-24T08:00:00.000Z", started: String? = nil, closed: String? = nil,
                    lastStep: String? = nil, pending: JSONValue = .null, result: JSONValue = .null,
                    file: StaticString = #filePath, line: UInt = #line) -> HandsJob {
        let raw = view(id, no: no, state: state, kind: kind, created: created, started: started, closed: closed,
                       lastStep: lastStep, pending: pending, result: result)
        if let job = HandsWire.job(raw) { return job }
        XCTFail("test job \(id) did not decode", file: file, line: line)
        return HandsJob(jobId: id, no: no, state: .queued, kind: .prices, label: "", understood: "", createdAt: base,
                        limits: HandsJobLimits(softSec: 20, wrapSec: 45, hardSec: 60, extended: false))
    }

    /// An up event at 08:00:00 + seq seconds, decoded through the wire.
    static func ev(_ seq: Int, _ jobId: String?, _ type: String, _ body: JSONValue,
                   file: StaticString = #filePath, line: UInt = #line) -> HandsUpEvent {
        let raw: JSONValue = .object([
            "seq": .int(seq), "jobId": jobId.map { .string($0) } ?? .null, "type": .string(type),
            "at": .string(at(seq)), "bridgeAt": .null, "body": body,
        ])
        if let event = HandsWire.upEvent(raw) { return event }
        XCTFail("test event \(seq) did not decode", file: file, line: line)
        return HandsUpEvent(seq: seq, jobId: jobId, at: t(seq), bridgeAt: nil, payload: .malformed(type))
    }

    static func page(_ events: [HandsUpEvent], halted: Bool = false, machine: HandsMachine? = nil) -> HandsEventsPage {
        HandsEventsPage(events: events, next: events.map(\.seq).max() ?? 0, resync: false, halted: halted,
                        machine: machine, retryAfterMs: nil)
    }

    static func startedBody() -> JSONValue { ["runtime": "openclaw", "sessionLabel": "Aster · test job"] }

    static func progressBody(_ step: String, found: [String] = []) -> JSONValue {
        .object(["step": .string(step), "found": .array(found.map { .string($0) }), "slot": "running"])
    }

    static func questionBody(_ ref: String, options: [String] = ["Any", "Heathrow only"]) -> JSONValue {
        .object([
            "ref": .string(ref), "header": "Airports", "question": "Which London airports are OK?",
            "options": .array(options.map { .string($0) }), "multi": false, "other": true,
            "expiresAt": "2026-10-24T08:15:00.000Z",
        ])
    }

    static func pendingQuestion(_ ref: String, decided: Bool = false) -> JSONValue {
        guard case .object(var object) = questionBody(ref) else { return .null }
        object["kind"] = "question"
        object["decided"] = .bool(decided)
        return .object(object)
    }

    static func confirmBody(_ ref: String, verb: String = "send") -> JSONValue {
        let risk = ["send": "external", "post": "public", "delete": "destructive"][verb] ?? "other"
        return .object([
            "ref": .string(ref), "verb": .string(verb), "title": "Send email?", "target": "Sam Patel · gmail.com",
            "recipients": ["Sam Patel"], "preview": "Running 10 min late, sorry!", "risk": .string(risk),
            "source": "ask_user", "expiresAt": "2026-10-24T08:02:00.000Z",
        ])
    }

    static func resolvedBody(_ ref: String, _ outcome: String, by: String = "aster") -> JSONValue {
        .object(["ref": .string(ref), "outcome": .string(outcome), "by": .string(by)])
    }

    static func resultBody(hero: String = "£84") -> JSONValue {
        .object([
            "hero": .string(hero), "label": "Ryanair · Mon 2 Nov 07:10 STN", "rows": [], "summary": "Cheapest direct.",
            "sources": [], "checkedAt": "2026-10-24T08:00:30.000Z", "confidence": "checked", "private": false,
            "stoppedAt": .null,
        ])
    }

    static func failedBody(_ code: String, _ text: String = "") -> JSONValue {
        .object(["code": .string(code), "text": .string(text)])
    }

    static func cancelledBody(_ by: String) -> JSONValue { .object(["by": .string(by)]) }

    static func noticeBody(_ code: String, aborted: Int? = nil, cronPaused: Int? = nil) -> JSONValue {
        .object([
            "code": .string(code), "header": .null, "aborted": aborted.map { .int($0) } ?? .null,
            "cronPaused": cronPaused.map { .int($0) } ?? .null,
        ])
    }

    static func machine(_ state: String, lastSeen: String?) -> HandsMachine {
        let raw: JSONValue = .object([
            "state": .string(state), "bridgeId": "b_6a1c9e3f0d27", "name": "aster-machine", "runtime": "openclaw",
            "version": "1.0.0", "runtimeVersion": "2026.10.6", "gateway": "up", "admin": true, "update": "ok",
            "updateAt": .null, "lastSeen": lastSeen.map { .string($0) } ?? .null,
        ])
        guard let machine = HandsWire.machine(raw) else {
            XCTFail("test machine did not decode")
            return .never
        }
        return machine
    }

    static func assertSameStory(_ mine: HandsJob, _ view: HandsJob, file: StaticString = #filePath, line: UInt = #line) {
        let id = mine.jobId
        XCTAssertEqual(mine.state, view.state, id, file: file, line: line)
        XCTAssertEqual(mine.startedAt, view.startedAt, id, file: file, line: line)
        XCTAssertEqual(mine.closedAt, view.closedAt, id, file: file, line: line)
        XCTAssertEqual(mine.lastStep, view.lastStep, id, file: file, line: line)
        XCTAssertEqual(mine.found, view.found, id, file: file, line: line)
        XCTAssertEqual(mine.pending, view.pending, id, file: file, line: line)
        XCTAssertEqual(mine.result, view.result, id, file: file, line: line)
        XCTAssertEqual(mine.error, view.error, id, file: file, line: line)
    }

    // MARK: Seq order, dedupe, gap and resync

    func testSeqOrderDedupeAndGapResync() throws {
        let a = "j_aaaaaaaaaaaaaaa1", b = "j_bbbbbbbbbbbbbbb2", c = "j_ccccccccccccccc3"
        var s = HandsState()
        s.apply(.created(Self.job(a, no: 1)), now: Self.t(0))
        s.apply(.created(Self.job(b, no: 2, created: Self.at(1))), now: Self.t(1))
        XCTAssertEqual(s.cursor, 0)

        // Out of order inside a page: applied in seq order.
        s.apply(Self.page([Self.ev(2, a, "progress", Self.progressBody("Google Flights · reading fares")),
                           Self.ev(1, a, "started", Self.startedBody())]), now: Self.t(5))
        XCTAssertEqual(s.cursor, 2)
        XCTAssertEqual(s.jobs[a]?.state, .running)
        XCTAssertEqual(s.jobs[a]?.startedAt, Self.t(1))
        XCTAssertEqual(s.jobs[a]?.lastStep, "Google Flights · reading fares")

        // Duplicates, older ones or the same seq again, are skipped.
        let before = s
        s.apply(Self.page([Self.ev(1, a, "started", Self.startedBody()),
                           Self.ev(2, a, "progress", Self.progressBody("Skyscanner · reading fares"))]), now: Self.t(6))
        XCTAssertEqual(s, before)

        // A type the phone doesn't know moves the cursor on and changes nothing else.
        let changes = s.apply(Self.page([Self.ev(3, a, "screenshot", ["blobId": "s_1d2c3b4a5f6e"])]), now: Self.t(7))
        XCTAssertEqual(s.cursor, 3)
        XCTAssertEqual(s.jobs, before.jobs)
        XCTAssertEqual(changes, [])

        // A gap (5 after 3): nothing past it applies, the cursor stays, and a snapshot is asked for.
        s.apply(Self.page([Self.ev(5, b, "started", Self.startedBody()),
                           Self.ev(6, b, "progress", Self.progressBody("Comparing gym prices"))]), now: Self.t(8))
        XCTAssertEqual(s.cursor, 3)
        XCTAssertTrue(s.needsSnapshot)
        XCTAssertEqual(s.jobs[b]?.state, .queued)

        // resync: true asks for a snapshot too and leaves the cursor for the snapshot to set.
        var r = HandsState()
        r.cursor = 120
        r.apply(HandsEventsPage(events: [], next: 42, resync: true, halted: false, machine: nil, retryAfterMs: nil), now: Self.t(8))
        XCTAssertTrue(r.needsSnapshot)
        XCTAssertEqual(r.cursor, 120)

        // The snapshot (jobs?open=0) sets the cursor to its upSeq, even below the old cursor, and clears the flag.
        let snapshot = HandsJobsReply(jobs: [
            Self.job(a, no: 1, state: "running", started: Self.at(1), lastStep: "Google Flights · reading fares"),
            Self.job(b, no: 2, state: "running", created: Self.at(1), started: Self.at(5), lastStep: "Comparing gym prices"),
        ], upSeq: 6, skippedJobIds: [])
        s.applySnapshot(snapshot, includesClosed: true, requestedAt: Self.t(9), now: Self.t(9))
        XCTAssertEqual(s.cursor, 6)
        XCTAssertFalse(s.needsSnapshot)
        XCTAssertEqual(s.jobs[b]?.state, .running)
        XCTAssertEqual(s.jobs[b]?.lastStep, "Comparing gym prices")
        r.applySnapshot(HandsJobsReply(jobs: [], upSeq: 42, skippedJobIds: []), includesClosed: true,
                        requestedAt: Self.t(9), now: Self.t(9))
        XCTAssertEqual(r.cursor, 42)
        XCTAssertFalse(r.needsSnapshot)

        // Polling goes on from there.
        s.apply(Self.page([Self.ev(7, b, "progress", Self.progressBody("Reading prices", found: ["£24 a month"]))]), now: Self.t(10))
        XCTAssertEqual(s.cursor, 7)
        XCTAssertEqual(s.jobs[b]?.found, ["£24 a month"])

        // An event for a job the phone has never seen moves the cursor on and asks for a snapshot.
        s.apply(Self.page([Self.ev(8, c, "started", Self.startedBody())]), now: Self.t(11))
        XCTAssertEqual(s.cursor, 8)
        XCTAssertTrue(s.needsSnapshot)
        XCTAssertNil(s.jobs[c])
    }

    // MARK: Job states (WIRE §10)

    func testStateTransitions() throws {
        // queued → running → needs_you → (his decision) running → (resolved) running → done. Closed is final.
        let j = "j_aaaaaaaaaaaaaaa1"
        var s = HandsState()
        var changes = s.apply(.created(Self.job(j, no: 1)), now: Self.t(0))
        XCTAssertEqual(changes, [.added(j)])
        XCTAssertEqual(s.jobs[j]?.state, .queued)
        changes = s.apply(Self.page([Self.ev(1, j, "started", Self.startedBody()),
                                     Self.ev(2, j, "question", Self.questionBody("q_aaaaaaaaaaa1"))]), now: Self.t(2))
        XCTAssertEqual(changes, [.updated(j), .needsYou(j)])
        XCTAssertEqual(s.jobs[j]?.state, .needsYou)
        XCTAssertEqual(s.jobs[j]?.pending?.ref, "q_aaaaaaaaaaa1")
        XCTAssertEqual(s.jobs[j]?.pending?.decided, false)
        XCTAssertEqual(s.needsYouQueue.map(\.jobId), [j])

        s.apply(.decided(jobId: j, ref: "q_aaaaaaaaaaa1", decision: .answer), now: Self.t(3))
        XCTAssertEqual(s.jobs[j]?.state, .running, "a decision moves the job on at once")
        XCTAssertEqual(s.jobs[j]?.pending?.decided, true, "the item stays until the bridge resolves it")
        XCTAssertEqual(s.needsYouQueue.map(\.jobId), [])

        changes = s.apply(Self.page([Self.ev(3, j, "resolved", Self.resolvedBody("q_aaaaaaaaaaa1", "answered"))]), now: Self.t(4))
        XCTAssertEqual(s.jobs[j]?.state, .running)
        XCTAssertNil(s.jobs[j]?.pending)
        let resolution = try XCTUnwrap(s.jobs[j]?.lastResolution)
        XCTAssertEqual(resolution, HandsResolution(ref: "q_aaaaaaaaaaa1", kind: .question, outcome: .answered, by: .aster,
                                                   verb: nil, at: Self.t(3)))
        XCTAssertEqual(changes, [.resolved(j, resolution)])

        changes = s.apply(Self.page([Self.ev(4, j, "result", Self.resultBody())]), now: Self.t(5))
        XCTAssertEqual(changes, [.closed(j)])
        XCTAssertEqual(s.jobs[j]?.state, .done)
        XCTAssertEqual(s.jobs[j]?.closedAt, Self.t(4))
        XCTAssertEqual(s.jobs[j]?.result?.hero, "£84")
        let done = s.jobs[j]
        s.apply(Self.page([Self.ev(5, j, "progress", Self.progressBody("A late step")),
                           Self.ev(6, j, "failed", Self.failedBody("error"))]), now: Self.t(7))
        XCTAssertEqual(s.jobs[j], done, "closed is final")
        XCTAssertEqual(s.cursor, 6)

        // Stalled: the server's rule (no heartbeat for 90 s), mirrored only while the server also says offline.
        let k = "j_bbbbbbbbbbbbbbb2"
        var st = HandsState()
        st.apply(.created(Self.job(k, no: 1)), now: Self.t(0))
        st.apply(Self.page([Self.ev(1, k, "started", Self.startedBody())], machine: Self.machine("online", lastSeen: Self.at(1))),
                 now: Self.t(2))
        XCTAssertEqual(st.jobs[k]?.state, .running)
        st.apply(Self.page([], machine: Self.machine("offline", lastSeen: Self.at(1))), now: Self.t(80))
        XCTAssertEqual(st.jobs[k]?.state, .running, "under 90 s without a heartbeat")
        changes = st.apply(Self.page([], machine: Self.machine("offline", lastSeen: Self.at(1))), now: Self.t(91))
        XCTAssertEqual(st.jobs[k]?.state, .stalled)
        XCTAssertEqual(changes, [.updated(k)], "the machine record itself did not change")
        st.apply(Self.page([], machine: Self.machine("online", lastSeen: Self.at(120))), now: Self.t(121))
        XCTAssertEqual(st.jobs[k]?.state, .running, "a fresh heartbeat")
        st.apply(Self.page([], machine: Self.machine("online", lastSeen: Self.at(120))), now: Self.t(400))
        XCTAssertEqual(st.jobs[k]?.state, .running, "the phone's clock never stalls a machine the server calls online")
        // The status reply carries the same truth (machine and halted).
        let status = HandsStatusReply(lane: 1, halted: true, open: 1, upSeq: 1,
                                      machine: Self.machine("offline", lastSeen: Self.at(120)), maxOpen: 5, maxRunning: 3)
        st.applyStatus(status, now: Self.t(300))
        XCTAssertTrue(st.halted)
        XCTAssertEqual(st.jobs[k]?.state, .stalled)
        // A snapshot can say stalled too; the job's next event ends it (needs_you while an item is open).
        st.applySnapshot(HandsJobsReply(jobs: [Self.job(k, no: 1, state: "stalled", started: Self.at(1),
                                                        pending: Self.pendingQuestion("q_bbbbbbbbbbb2"))],
                                        upSeq: 1, skippedJobIds: []),
                         includesClosed: true, requestedAt: Self.t(401), now: Self.t(401))
        XCTAssertEqual(st.jobs[k]?.state, .stalled)
        st.apply(Self.page([Self.ev(2, k, "progress", Self.progressBody("Back on Google Flights"))]), now: Self.t(402))
        XCTAssertEqual(st.jobs[k]?.state, .needsYou)

        // Stop everything: open jobs go stopping (queued ones stop at once), then stopped by the bridge's cancelled.
        let r = "j_ccccccccccccccc3", q = "j_ddddddddddddddd4", d = "j_eeeeeeeeeeeeeee5"
        var so = HandsState()
        so.apply(.created(Self.job(r, no: 1)), now: Self.t(0))
        so.apply(.created(Self.job(q, no: 2, created: Self.at(1))), now: Self.t(1))
        so.apply(.created(Self.job(d, no: 3, created: Self.at(2))), now: Self.t(2))
        so.apply(Self.page([Self.ev(1, r, "started", Self.startedBody()), Self.ev(2, d, "started", Self.startedBody()),
                            Self.ev(3, d, "result", Self.resultBody())]), now: Self.t(4))
        changes = so.apply(.stopAllRequested, now: Self.t(5))
        XCTAssertTrue(so.halted)
        XCTAssertEqual(so.jobs[r]?.state, .stopping)
        XCTAssertEqual(so.jobs[q]?.state, .stopped)
        XCTAssertEqual(so.jobs[q]?.closedAt, Self.t(5))
        XCTAssertEqual(so.jobs[d]?.state, .done, "a closed job stays closed")
        XCTAssertEqual(changes, [.machine, .updated(r), .closed(q)])
        // A stopping job takes only resolved, log, result, failed and cancelled.
        so.apply(Self.page([Self.ev(4, r, "progress", Self.progressBody("Still going"))], halted: true), now: Self.t(6))
        XCTAssertNil(so.jobs[r]?.lastStep)
        XCTAssertEqual(so.jobs[r]?.state, .stopping)
        changes = so.apply(Self.page([Self.ev(5, r, "cancelled", Self.cancelledBody("stop_all")),
                                      Self.ev(6, nil, "notice", Self.noticeBody("halted", aborted: 1, cronPaused: 0))],
                                     halted: true), now: Self.t(7))
        XCTAssertEqual(so.jobs[r]?.state, .stopped)
        XCTAssertEqual(so.jobs[r]?.closedAt, Self.t(5))
        let ack = HandsHaltNotice(at: Self.t(6), aborted: 1, cronPaused: 0)
        XCTAssertEqual(so.haltNotice, ack, "the bridge's acknowledgement, with its counts")
        XCTAssertEqual(changes, [.closed(r), .haltAcknowledged(ack)])
        // Resume: the page's halted is the truth, and the bridge's resumed notice clears the acknowledgement.
        so.apply(.resumeRequested, now: Self.t(8))
        XCTAssertFalse(so.halted)
        changes = so.apply(Self.page([Self.ev(7, nil, "notice", Self.noticeBody("resumed"))]), now: Self.t(9))
        XCTAssertNil(so.haltNotice)
        XCTAssertFalse(so.halted)
        XCTAssertEqual(changes, [.resumeAcknowledged])

        // Cancel: running → cancelling → cancelled by the bridge; a queued job's cancel closes it at once.
        let x = "j_fffffffffffffff6", y = "j_0000000000000007"
        var ca = HandsState()
        ca.apply(.created(Self.job(x, no: 1)), now: Self.t(0))
        ca.apply(.created(Self.job(y, no: 2, created: Self.at(1))), now: Self.t(1))
        ca.apply(Self.page([Self.ev(1, x, "started", Self.startedBody())]), now: Self.t(2))
        ca.apply(.cancelRequested(jobId: x, state: .cancelling), now: Self.t(3))
        XCTAssertEqual(ca.jobs[x]?.state, .cancelling)
        ca.apply(Self.page([Self.ev(2, x, "cancelled", Self.cancelledBody("aster"))]), now: Self.t(4))
        XCTAssertEqual(ca.jobs[x]?.state, .cancelled)
        changes = ca.apply(.cancelRequested(jobId: y, state: .cancelled), now: Self.t(5))
        XCTAssertEqual(changes, [.closed(y)])
        XCTAssertEqual(ca.jobs[y]?.state, .cancelled)
        XCTAssertEqual(ca.jobs[y]?.closedAt, Self.t(5))

        // Crit S24: a rejected answer re-opens the same item.
        let g = "j_1111111111111118"
        var rj = HandsState()
        rj.apply(.created(Self.job(g, no: 1, kind: "lookup")), now: Self.t(0))
        rj.apply(Self.page([Self.ev(1, g, "started", Self.startedBody()),
                            Self.ev(2, g, "question", Self.questionBody("q_111111111118", options: ["Within 1 mile"]))]),
                 now: Self.t(2))
        rj.apply(.decided(jobId: g, ref: "q_111111111118", decision: .answer), now: Self.t(3))
        XCTAssertEqual(rj.jobs[g]?.state, .running)
        changes = rj.apply(Self.page([Self.ev(3, g, "resolved", Self.resolvedBody("q_111111111118", "rejected"))]), now: Self.t(4))
        XCTAssertEqual(rj.jobs[g]?.state, .needsYou)
        XCTAssertEqual(rj.jobs[g]?.pending?.ref, "q_111111111118")
        XCTAssertEqual(rj.jobs[g]?.pending?.decided, false)
        XCTAssertEqual(rj.needsYouQueue.map(\.jobId), [g])
        XCTAssertEqual(changes.count, 2)
        XCTAssertEqual(changes.last, .needsYou(g))
        rj.apply(.decided(jobId: g, ref: "q_111111111118", decision: .answer), now: Self.t(5))
        rj.apply(Self.page([Self.ev(4, g, "resolved", Self.resolvedBody("q_111111111118", "answered"))]), now: Self.t(6))
        XCTAssertEqual(rj.jobs[g]?.state, .running)
        XCTAssertNil(rj.jobs[g]?.pending)
        // A rejection for an item the phone no longer holds can't be rebuilt from the event: it asks for a snapshot.
        XCTAssertFalse(rj.needsSnapshot)
        rj.apply(Self.page([Self.ev(5, g, "resolved", Self.resolvedBody("q_111111111118", "rejected"))]), now: Self.t(7))
        XCTAssertTrue(rj.needsSnapshot)

        // Crit S15: after lost, a job with an approved send is Interrupted and offers no Try again.
        func lostJob(verb: String, decision: HandsLocalDecision?, outcome: String?, failure: String = "lost") -> HandsJob? {
            let m = "j_2222222222222229", ref = "c_222222222229"
            var lo = HandsState()
            lo.apply(.created(Self.job(m, no: 1, kind: "errand")), now: Self.t(0))
            lo.apply(Self.page([Self.ev(1, m, "started", Self.startedBody()),
                                Self.ev(2, m, "confirm", Self.confirmBody(ref, verb: verb))]), now: Self.t(2))
            if let decision { lo.apply(.decided(jobId: m, ref: ref, decision: decision), now: Self.t(3)) }
            var ending: [HandsUpEvent] = []
            if let outcome { ending.append(Self.ev(3, m, "resolved", Self.resolvedBody(ref, outcome))) }
            ending.append(Self.ev(ending.count + 3, m, "failed", Self.failedBody(failure, "The session vanished")))
            lo.apply(Self.page(ending), now: Self.t(5))
            return lo.jobs[m]
        }
        let interrupted = try XCTUnwrap(lostJob(verb: "send", decision: .approve, outcome: "approved"))
        XCTAssertEqual(interrupted.state, .failed)
        XCTAssertTrue(interrupted.approvedAct)
        XCTAssertTrue(interrupted.interrupted)
        XCTAssertFalse(interrupted.canRetry)
        // Lost after his pinch but before the bridge confirmed it: the phone's own approval counts.
        let lostAfterPinch = try XCTUnwrap(lostJob(verb: "send", decision: .approve, outcome: nil))
        XCTAssertEqual(lostAfterPinch.state, .failed)
        XCTAssertTrue(lostAfterPinch.interrupted)
        XCTAssertFalse(lostAfterPinch.canRetry)
        // An approval seen only in the stream counts the same; so does a post.
        let posted = try XCTUnwrap(lostJob(verb: "post", decision: nil, outcome: "approved"))
        XCTAssertTrue(posted.interrupted)
        XCTAssertFalse(posted.canRetry)
        // After an approved act no failure offers Try again: the act may already have happened (PLAN §11.4).
        let blockedAfterSend = try XCTUnwrap(lostJob(verb: "send", decision: .approve, outcome: "approved", failure: "blocked"))
        XCTAssertFalse(blockedAfterSend.interrupted)
        XCTAssertFalse(blockedAfterSend.canRetry)
        // A denied send, or an approved plain command or plugin ("allow"), is no act as him: lost can be tried again.
        let denied = try XCTUnwrap(lostJob(verb: "send", decision: .deny, outcome: "denied"))
        XCTAssertFalse(denied.approvedAct)
        XCTAssertFalse(denied.interrupted)
        XCTAssertTrue(denied.canRetry)
        let allowed = try XCTUnwrap(lostJob(verb: "allow", decision: .approve, outcome: "approved"))
        XCTAssertFalse(allowed.interrupted)
        XCTAssertTrue(allowed.canRetry)
    }

    // MARK: The needs-you queue and the caps

    func testNeedsYouQueueOldestFirstAndCaps() throws {
        let a = "j_aaaaaaaaaaaaaaa1", b = "j_bbbbbbbbbbbbbbb2", c = "j_ccccccccccccccc3"
        var s = HandsState()
        s.apply(.created(Self.job(a, no: 1)), now: Self.t(0))
        s.apply(.created(Self.job(b, no: 2, created: Self.at(1))), now: Self.t(1))
        s.apply(.created(Self.job(c, no: 3, created: Self.at(2))), now: Self.t(2))
        // b asks first, then a, then c: the oldest item first, whatever the job order.
        s.apply(Self.page([Self.ev(1, a, "started", Self.startedBody()), Self.ev(2, b, "started", Self.startedBody()),
                           Self.ev(3, c, "started", Self.startedBody()),
                           Self.ev(4, b, "question", Self.questionBody("q_bbbbbbbbbbb2")),
                           Self.ev(5, a, "confirm", Self.confirmBody("c_aaaaaaaaaaa1")),
                           Self.ev(6, c, "question", Self.questionBody("q_ccccccccccc3"))]), now: Self.t(7))
        XCTAssertEqual(s.needsYouQueue.map(\.jobId), [b, a, c])
        // b answered: a is next. b's answer rejected: b's item is the oldest, so it is first again.
        s.apply(.decided(jobId: b, ref: "q_bbbbbbbbbbb2", decision: .answer), now: Self.t(8))
        XCTAssertEqual(s.needsYouQueue.map(\.jobId), [a, c])
        s.apply(Self.page([Self.ev(7, b, "resolved", Self.resolvedBody("q_bbbbbbbbbbb2", "rejected"))]), now: Self.t(9))
        XCTAssertEqual(s.needsYouQueue.map(\.jobId), [b, a, c])
        // Answered elsewhere (OpenClaw's own UI): the item leaves the queue.
        s.apply(Self.page([Self.ev(8, a, "resolved", Self.resolvedBody("c_aaaaaaaaaaa1", "approved", by: "elsewhere"))]),
                now: Self.t(10))
        XCTAssertEqual(s.needsYouQueue.map(\.jobId), [b, c])
        XCTAssertEqual(s.jobs[a]?.lastResolution?.by, .elsewhere)
        XCTAssertEqual(s.jobs[a]?.lastResolution?.verb, .send)

        // The step log keeps the newest 50 steps with their times; the same step again adds no line.
        var seq = 8
        var events: [HandsUpEvent] = []
        for i in 0..<60 {
            seq += 1
            events.append(Self.ev(seq, a, "progress", Self.progressBody("Step \(i) · reading fares")))
        }
        s.apply(Self.page(events), now: Self.t(200))
        let steps = try XCTUnwrap(s.jobs[a]?.steps)
        XCTAssertEqual(steps.count, 50)
        XCTAssertEqual(steps.first?.text, "Step 10 · reading fares")
        XCTAssertEqual(steps.last?.text, "Step 59 · reading fares")
        XCTAssertEqual(steps.last?.at, Self.t(seq))
        seq += 1
        s.apply(Self.page([Self.ev(seq, a, "progress", Self.progressBody("Step 59 · reading fares", found: ["£84 Ryanair"]))]),
                now: Self.t(201))
        XCTAssertEqual(s.jobs[a]?.steps.count, 50)
        XCTAssertEqual(s.jobs[a]?.steps.last?.at, Self.t(seq - 1), "the same step again is not a new line")
        XCTAssertEqual(s.jobs[a]?.found, ["£84 Ryanair"])

        // found: the newest 3 distinct lines, newest last.
        seq += 1
        s.apply(Self.page([Self.ev(seq, a, "progress", Self.progressBody("Comparing fares", found: [
            "£84 Ryanair", "£91 easyJet", "£84 Ryanair", "£99 Wizz", "£105 BA",
        ]))]), now: Self.t(202))
        XCTAssertEqual(s.jobs[a]?.found, ["£84 Ryanair", "£99 Wizz", "£105 BA"])

        // The log keeps its newest 50 lines too.
        events = []
        for i in 0..<55 {
            seq += 1
            events.append(Self.ev(seq, a, "log", .object(["text": .string("Opened page \(i)")])))
        }
        s.apply(Self.page(events), now: Self.t(300))
        XCTAssertEqual(s.jobs[a]?.logs.count, 50)
        XCTAssertEqual(s.jobs[a]?.logs.first?.text, "Opened page 5")
        XCTAssertEqual(s.jobs[a]?.logs.last?.text, "Opened page 54")
    }

    // MARK: Snapshots

    func testSnapshotKeepsPhoneCopiesAndClosesOnlyJobsTheServerLost() throws {
        let a = "j_aaaaaaaaaaaaaaa1", b = "j_bbbbbbbbbbbbbbb2", c = "j_ccccccccccccccc3", e = "j_ddddddddddddddd4"
        var s = HandsState()
        var mine = Self.job(a, no: 1)
        mine.clientJobId = "6f1c2a4e-9b3d-4c7e-8a15-2d4f6b8e0c13"
        mine.request = "Find the cheapest direct flight from London to Warsaw on Monday 2 November."
        mine.heard = ["find me the cheapest direct flight to Warsaw on the 2nd"]
        s.apply(.created(mine), now: Self.t(0))
        s.apply(.created(Self.job(b, no: 2, created: Self.at(1))), now: Self.t(1))
        s.apply(Self.page([Self.ev(1, a, "started", Self.startedBody()),
                           Self.ev(2, a, "progress", Self.progressBody("Google Flights · reading fares"))]), now: Self.t(3))

        // The server's view wins for its own fields; the phone's copies and step log stay.
        s.applySnapshot(HandsJobsReply(jobs: [Self.job(a, no: 1, state: "running", started: Self.at(1),
                                                       lastStep: "Google Flights · comparing fares")],
                                       upSeq: 2, skippedJobIds: []),
                        includesClosed: false, requestedAt: Self.t(4), now: Self.t(4))
        let kept = try XCTUnwrap(s.jobs[a])
        XCTAssertEqual(kept.lastStep, "Google Flights · comparing fares")
        XCTAssertEqual(kept.clientJobId, mine.clientJobId)
        XCTAssertEqual(kept.request, mine.request)
        XCTAssertEqual(kept.heard, mine.heard)
        XCTAssertEqual(kept.steps.map(\.text), ["Google Flights · reading fares"])
        // An open-only snapshot says nothing about a job it leaves out (it may have closed).
        XCTAssertEqual(s.jobs[b]?.state, .queued)

        // With closed jobs included: a job created after the snapshot was asked for stays; an older open job the
        // server no longer has is closed as gone; a job the server sent but the phone couldn't read is left alone.
        s.apply(.created(Self.job(c, no: 3, created: Self.at(5))), now: Self.t(6))
        s.apply(.created(Self.job(e, no: 4, created: Self.at(2))), now: Self.t(2))
        let changes = s.applySnapshot(HandsJobsReply(jobs: [Self.job(a, no: 1, state: "running", started: Self.at(1))],
                                                     upSeq: 3, skippedJobIds: [e]),
                                      includesClosed: true, requestedAt: Self.t(5), now: Self.t(7))
        XCTAssertEqual(s.jobs[c]?.state, .queued)
        XCTAssertEqual(s.jobs[e]?.state, .queued)
        XCTAssertEqual(s.jobs[b]?.state, .failed)
        XCTAssertEqual(s.jobs[b]?.error?.code, HandsJobError.goneCode)
        XCTAssertEqual(s.jobs[b]?.closedAt, Self.t(7))
        XCTAssertTrue(changes.contains(.closed(b)))
        XCTAssertFalse(changes.contains(.closed(c)))

        // A decision made after the snapshot was asked for beats that snapshot; a closed server view always wins.
        var d = HandsState()
        d.apply(.created(Self.job(a, no: 1)), now: Self.t(0))
        d.apply(Self.page([Self.ev(1, a, "started", Self.startedBody()),
                           Self.ev(2, a, "question", Self.questionBody("q_aaaaaaaaaaa1"))]), now: Self.t(2))
        d.apply(.decided(jobId: a, ref: "q_aaaaaaaaaaa1", decision: .answer), now: Self.t(4))
        d.applySnapshot(HandsJobsReply(jobs: [Self.job(a, no: 1, state: "needs_you", started: Self.at(1),
                                                       pending: Self.pendingQuestion("q_aaaaaaaaaaa1"))],
                                       upSeq: 2, skippedJobIds: []),
                        includesClosed: true, requestedAt: Self.t(3), now: Self.t(5))
        XCTAssertEqual(d.jobs[a]?.state, .running)
        XCTAssertEqual(d.jobs[a]?.pending?.decided, true)
        d.applySnapshot(HandsJobsReply(jobs: [Self.job(a, no: 1, state: "done", started: Self.at(1), closed: Self.at(6),
                                                       result: Self.resultBody())],
                                       upSeq: 4, skippedJobIds: []),
                        includesClosed: true, requestedAt: Self.t(3), now: Self.t(7))
        XCTAssertEqual(d.jobs[a]?.state, .done)
        XCTAssertNil(d.jobs[a]?.pending)
        XCTAssertEqual(d.jobs[a]?.result?.hero, "£84")
    }

    // MARK: The fixture's day replays to the server's own JobViews

    func testFixtureReplayAgreesWithTheJobsSnapshots() throws {
        let fx = try HandsWireTests.loadFixture()
        var s = HandsState()
        // The jobs as their create replies return them (queued), built from the down stream's job events.
        for down in fx["down"]?.arrayValue ?? [] where down["type"]?.stringValue == "job" {
            let body = try XCTUnwrap(down["body"])
            let view: JSONValue = .object([
                "jobId": try XCTUnwrap(down["jobId"]), "no": try XCTUnwrap(body["no"]), "state": "queued",
                "kind": try XCTUnwrap(body["kind"]), "label": try XCTUnwrap(body["label"]),
                "understood": try XCTUnwrap(body["understood"]), "createdAt": try XCTUnwrap(down["at"]),
                "startedAt": .null, "closedAt": .null, "lastStep": .null, "found": [], "pending": .null,
                "result": .null, "error": .null, "limits": try XCTUnwrap(body["limits"]),
            ])
            let job = try XCTUnwrap(HandsWire.job(view))
            s.apply(.created(job), now: job.createdAt)
        }
        XCTAssertEqual(s.jobs.count, 8)
        let events = try HandsWireTests.upEvents(fx).map { try XCTUnwrap(HandsWire.upEvent($0)) }
        let evening = HandsWireTests.iso("2026-10-24T19:00:01.000Z")
        let snapshots = try HandsWireTests.replies(fx, "jobs").map { try XCTUnwrap(HandsWire.jobsReply($0)) }
        XCTAssertEqual(snapshots.count, 2)

        // Events 1-3, then the open=1 snapshot taken at upSeq 3.
        s.apply(HandsEventsPage(events: Array(events.prefix(3)), next: 3, resync: false, halted: false, machine: nil,
                                retryAfterMs: nil), now: evening)
        XCTAssertEqual(s.cursor, snapshots[0].upSeq)
        for view in snapshots[0].jobs { Self.assertSameStory(try XCTUnwrap(s.jobs[view.jobId]), view) }

        // The rest of the day, then the open=0 snapshot taken at upSeq 42.
        s.apply(HandsEventsPage(events: Array(events.dropFirst(3)), next: 42, resync: false, halted: false, machine: nil,
                                retryAfterMs: nil), now: evening)
        XCTAssertFalse(s.needsSnapshot)
        XCTAssertEqual(s.cursor, snapshots[1].upSeq)
        XCTAssertEqual(snapshots[1].jobs.count, 8)
        for view in snapshots[1].jobs { Self.assertSameStory(try XCTUnwrap(s.jobs[view.jobId]), view) }

        // Applying that snapshot over the replay changes none of it, and keeps the phone's own lines.
        var t = s
        t.applySnapshot(snapshots[1], includesClosed: true, requestedAt: evening, now: evening)
        XCTAssertEqual(t.cursor, 42)
        for view in snapshots[1].jobs {
            let replayed = try XCTUnwrap(t.jobs[view.jobId])
            Self.assertSameStory(replayed, view)
            XCTAssertEqual(replayed.steps, s.jobs[view.jobId]?.steps)
            XCTAssertEqual(replayed.logs, s.jobs[view.jobId]?.logs)
            XCTAssertEqual(replayed.notices, s.jobs[view.jobId]?.notices)
        }

        let flights = try XCTUnwrap(s.jobs["j_3f9a2c7b1d4e5f60"])
        XCTAssertEqual(flights.steps.map(\.text), ["Google Flights · opening search", "Google Flights · reading fares",
                                                   "Google Flights · comparing fares"])
        XCTAssertEqual(flights.logs.map(\.text), ["Opened google.com/travel/flights"])
        XCTAssertEqual(s.jobs["j_5b7e19c3a8d2f041"]?.approvedAct, true, "Email Sam: the send was approved")
        XCTAssertEqual(s.jobs["j_9d04a6e2c1b8f357"]?.approvedAct, false, "Pret review: no OK in time")
        XCTAssertEqual(s.jobs["j_c3e8f10a7b6d2945"]?.approvedAct, false, "Tidy promotions: the delete was denied")
        XCTAssertEqual(s.jobs["j_0a4d7c2e9b5f1368"]?.notices.map(\.code), ["payment_denied"])
        XCTAssertEqual(s.jobs["j_71b3e6f0c8a2d495"]?.notices.map(\.header), ["GITHUB_TOKEN"])
        XCTAssertEqual(s.jobs["j_71b3e6f0c8a2d495"]?.canRetry, true)
        XCTAssertEqual(s.jobs["j_e7a2b5d9c0f41863"]?.lastResolution?.outcome, .answered,
                       "Gym prices: rejected once, then answered")
        XCTAssertNil(s.haltNotice, "stopped at 11:30, resumed at 11:35")
        XCTAssertEqual(s.needsYouQueue.map(\.jobId), [])
        XCTAssertEqual(s.orderedJobs.map(\.no), [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(s.openJobs.map(\.jobId), [])
    }
}

extension HandsReducerTests {
    // MARK: Remove from phone (wave-2 build plan P9; design §1.8)

    /// "Remove from phone" takes a closed job off this phone for good: the server keeps a closed job for 24 h, so its
    /// jobs snapshot and a late event for it must not bring it back, and neither may ask for a snapshot. An open job is
    /// cancelled, never removed.
    func testRemoveFromPhoneKeepsAClosedJobOff() throws {
        let a = "j_aaaaaaaaaaaaaaa1", b = "j_bbbbbbbbbbbbbbb2", c = "j_ccccccccccccccc3"
        var s = HandsState()
        s.apply(.created(Self.job(a, no: 1)), now: Self.t(0))
        s.apply(.created(Self.job(b, no: 2, created: Self.at(1))), now: Self.t(1))
        s.apply(Self.page([Self.ev(1, a, "started", Self.startedBody()), Self.ev(2, a, "result", Self.resultBody())]),
                now: Self.t(3))
        XCTAssertEqual(s.jobs[a]?.state, .done)

        XCTAssertEqual(s.apply(.removed(jobId: b), now: Self.t(4)), [])
        XCTAssertNotNil(s.jobs[b], "an open job stays")
        XCTAssertNil(s.removed[b])

        XCTAssertEqual(s.apply(.removed(jobId: a), now: Self.t(5)), [])
        XCTAssertNil(s.jobs[a])
        XCTAssertEqual(s.removed[a], Self.t(5))

        s.applySnapshot(HandsJobsReply(jobs: [Self.job(a, no: 1, state: "done", started: Self.at(1), closed: Self.at(2),
                                                       result: Self.resultBody()),
                                              Self.job(b, no: 2, created: Self.at(1))],
                                       upSeq: 2, skippedJobIds: []),
                        includesClosed: true, requestedAt: Self.t(6), now: Self.t(6))
        XCTAssertNil(s.jobs[a], "the server's 24 h copy does not come back")
        XCTAssertNotNil(s.jobs[b])

        let late = s.apply(Self.page([Self.ev(3, a, "progress", Self.progressBody("Google Flights \u{00B7} reading fares"))]),
                           now: Self.t(7))
        XCTAssertEqual(late, [])
        XCTAssertFalse(s.needsSnapshot, "an event for a removed job asks for no snapshot")
        XCTAssertEqual(s.cursor, 3, "it is consumed in order")
        XCTAssertNil(s.jobs[a])

        s.apply(Self.page([Self.ev(4, c, "progress", Self.progressBody("Somewhere else"))]), now: Self.t(8))
        XCTAssertTrue(s.needsSnapshot, "a job the phone never saw still asks for the snapshot")
    }
}
