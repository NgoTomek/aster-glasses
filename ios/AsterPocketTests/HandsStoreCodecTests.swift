// Wave 2 cloud bridge (design §3.3, §5.4, §5.10; crit S9, S19; build plan step P7): the phone's own copy of its machine
// jobs (Application Support/Hands/jobs.json). It keeps at most 200 jobs and 30 days, drops an off-the-record job's text
// when the job closes, keeps the ask line's id for late asides, and remembers the last lane and machine state.
// Synthetic values only.

import XCTest

final class HandsStoreCodecTests: XCTestCase {
    /// 2026-10-25T00:00:00Z: whole seconds, so times survive the file's millisecond precision exactly.
    private let t0 = Date(timeIntervalSince1970: 1_792_886_400)
    private let day: TimeInterval = 86_400

    func testRoundTripRetentionAndOffRecordRedaction() throws {
        let now = t0.addingTimeInterval(100)

        // A rich open job: everything the phone keeps of it comes back, with its memo (crit S9's ask line id).
        var asked = job(1, state: .needsYou, created: t0)
        asked.clientJobId = "8f14e45f-ceea-4e7a-9b3c-2a1d5c6e7f80"
        asked.request = "find the cheapest direct flight to Warsaw on the 2nd"
        asked.heard = ["find me the cheapest direct flight to Warsaw on the 2nd"]
        asked.steps = [HandsLogLine(at: t0.addingTimeInterval(3), text: "Google Flights · reading fares")]
        asked.logs = [HandsLogLine(at: t0.addingTimeInterval(4), text: "Opened google.com/travel/flights")]
        asked.notices = [HandsJobNotice(at: t0.addingTimeInterval(5), code: HandsNotice.secretRequested, header: "GITHUB_TOKEN")]
        asked.runtime = "openclaw"
        asked.pending = HandsPending(item: .question(HandsQuestion(
            ref: "q_0123456789ab", header: "Airports", question: "Which London airports are OK?",
            options: ["Any", "Heathrow only", "Not Luton"], multi: false, other: true,
            expiresAt: t0.addingTimeInterval(900))), decided: false)
        asked.pendingOrder = 12
        asked.addedAt = t0.addingTimeInterval(1)
        asked.localChangeAt = t0.addingTimeInterval(6)
        asked.lastResolution = HandsResolution(ref: "c_0123456789ab", kind: .confirm, outcome: .approved, by: .aster,
                                               verb: .send, at: t0.addingTimeInterval(7))
        asked.approvedAct = true
        let askedMemo = HandsJobMemo(offRecord: false, conversationId: UUID(uuidString: "6F9619FF-8B86-4D01-B42D-00C04FC964FF"),
                                     conversationStartedAt: t0.addingTimeInterval(-60),
                                     askLineId: UUID(uuidString: "0E984725-C51C-4BF4-9960-E1C80E27ABA0"))

        // A confirm waiting on the phone, and a finished job with its result.
        var confirming = job(2, state: .needsYou, kind: .errand, created: t0.addingTimeInterval(10))
        confirming.pending = HandsPending(item: .confirm(HandsConfirm(
            ref: "c_abcdef012345", verb: .send, title: "Send email?", target: "Sam Patel · gmail.com",
            recipients: ["Sam Patel"], preview: "Running 10 min late,\nsorry!", risk: .external, source: "ask_user",
            expiresAt: t0.addingTimeInterval(130))), decided: true)
        confirming.pendingOrder = 14
        var done = job(3, state: .done, created: t0.addingTimeInterval(20), closed: t0.addingTimeInterval(30))
        done.result = flightResult()
        done.lastResolution = HandsResolution(ref: "q_0123456789ab", kind: .question, outcome: .answered, by: .aster,
                                              verb: nil, at: t0.addingTimeInterval(25))

        // Off the record: an open job keeps its text; a closed one loses it on the way to the file (design §5.10).
        var secretOpen = job(4, state: .running, created: t0.addingTimeInterval(40))
        secretOpen.request = "check the price of the ring at Tiffany on Bond Street"
        secretOpen.heard = ["check the price of the ring at Tiffany"]
        var secretDone = job(5, state: .failed, created: t0.addingTimeInterval(50), closed: t0.addingTimeInterval(60))
        secretDone.request = "book the table at Dishoom for Friday"
        secretDone.heard = ["book the table at Dishoom"]
        secretDone.steps = [HandsLogLine(at: t0.addingTimeInterval(52), text: "Dishoom · booking page")]
        secretDone.logs = [HandsLogLine(at: t0.addingTimeInterval(53), text: "Opened dishoom.com")]
        secretDone.notices = [HandsJobNotice(at: t0.addingTimeInterval(54), code: HandsNotice.secretRequested,
                                             header: "OPENTABLE_PASSWORD")]
        secretDone.error = HandsJobError(code: "blocked", text: "Dishoom blocked the machine")
        secretDone.clientJobId = "1b4e28ba-2fa1-41d2-883f-0016d3cca427"
        secretDone.runtime = "openclaw"
        var secretResult = job(6, state: .done, created: t0.addingTimeInterval(55), closed: t0.addingTimeInterval(70))
        secretResult.result = flightResult()
        let secretMemo = HandsJobMemo(offRecord: true, conversationId: UUID(uuidString: "6F9619FF-8B86-4D01-B42D-00C04FC964FF"),
                                      conversationStartedAt: t0.addingTimeInterval(-60),
                                      askLineId: UUID(uuidString: "0E984725-C51C-4BF4-9960-E1C80E27ABA0"))

        var snapshot = HandsStoreSnapshot()
        for item in [asked, confirming, done, secretOpen, secretDone, secretResult] { snapshot.state.jobs[item.jobId] = item }
        snapshot.state.cursor = 57
        snapshot.state.needsSnapshot = true
        snapshot.state.halted = true
        snapshot.state.haltNotice = HandsHaltNotice(at: t0, aborted: 2, cronPaused: 1)
        snapshot.state.machine = onlineMachine()
        snapshot.memos = [asked.jobId: askedMemo, secretOpen.jobId: secretMemo, secretDone.jobId: secretMemo,
                          secretResult.jobId: secretMemo, "j_ffffffffffffffff": askedMemo]
        snapshot.lane = HandsRememberedLane(available: true, at: t0.addingTimeInterval(45))
        snapshot.everPaired = true
        snapshot.machineCheckedAt = t0.addingTimeInterval(50)

        let data = HandsStoreCodec.encode(snapshot, now: now)
        let decoded = try XCTUnwrap(HandsStoreCodec.decode(data, now: now))

        var expected = snapshot
        expected.state.haltNotice = nil                    // the card's moment, not kept
        expected.memos["j_ffffffffffffffff"] = nil         // a memo without its job goes
        expected.state.jobs[secretDone.jobId] = redacted(secretDone)
        expected.state.jobs[secretResult.jobId] = redacted(secretResult)
        let cleared = HandsJobMemo(offRecord: true, conversationId: nil, conversationStartedAt: nil, askLineId: nil)
        expected.memos[secretDone.jobId] = cleared
        expected.memos[secretResult.jobId] = cleared
        XCTAssertEqual(decoded, expected)
        XCTAssertEqual(decoded.state.jobs[asked.jobId], asked, "every field of an open job comes back")
        XCTAssertEqual(decoded.memos[asked.jobId]?.askLineId, askedMemo.askLineId, "crit S9: the ask line's id is kept")
        XCTAssertEqual(decoded.state.jobs[secretOpen.jobId]?.request, secretOpen.request, "open: still needed")

        // The file never holds a closed off-the-record job's words, even as a substring.
        let text = String(decoding: data, as: UTF8.self)
        for word in ["Dishoom", "OPENTABLE_PASSWORD", "dishoom.com"] {
            XCTAssertFalse(text.contains(word), "\(word) left in the file")
        }
        XCTAssertTrue(text.contains("Tiffany"), "an open off-the-record job keeps its text until it closes")

        // Retention: 30 days (by the close time, or the creation time while open) and at most 200 jobs, open jobs first.
        var big = HandsStoreSnapshot()
        let open1 = job(10, state: .running, created: now.addingTimeInterval(-300))
        let open2 = job(11, state: .queued, kind: .errand, created: now.addingTimeInterval(-200))
        let staleClosed = job(12, state: .done, created: now.addingTimeInterval(-31 * day - 60),
                              closed: now.addingTimeInterval(-31 * day))
        let staleOpen = job(13, state: .queued, kind: .errand, created: now.addingTimeInterval(-31 * day))
        let keptOld = job(14, state: .cancelled, created: now.addingTimeInterval(-29 * day - 60),
                          closed: now.addingTimeInterval(-29 * day))
        for item in [open1, open2, staleClosed, staleOpen, keptOld] { big.state.jobs[item.jobId] = item }
        big.memos[staleClosed.jobId] = askedMemo
        let small = try XCTUnwrap(HandsStoreCodec.decode(HandsStoreCodec.encode(big, now: now), now: now))
        XCTAssertEqual(Set(small.state.jobs.keys), [open1.jobId, open2.jobId, keptOld.jobId])
        XCTAssertNil(small.memos[staleClosed.jobId], "a dropped job's memo goes with it")

        var fillers: [HandsJob] = []
        for k in 1...205 {
            fillers.append(job(1000 + k, state: .cancelled, created: now.addingTimeInterval(Double(-k * 60 - 10)),
                               closed: now.addingTimeInterval(Double(-k * 60))))
        }
        for item in fillers { big.state.jobs[item.jobId] = item }
        let capped = try XCTUnwrap(HandsStoreCodec.decode(HandsStoreCodec.encode(big, now: now), now: now))
        XCTAssertEqual(capped.state.jobs.count, HandsStoreCodec.maxJobs)
        XCTAssertNotNil(capped.state.jobs[open1.jobId], "open jobs are never pushed out by closed ones")
        XCTAssertNotNil(capped.state.jobs[open2.jobId])
        XCTAssertNil(capped.state.jobs[keptOld.jobId], "the oldest closed jobs go first")
        XCTAssertNotNil(capped.state.jobs[fillers[197].jobId], "the 198 newest closed jobs stay")
        XCTAssertNil(capped.state.jobs[fillers[198].jobId])
        XCTAssertEqual(HandsStoreCodec.retained(big, now: now), capped, "memory keeps what the file keeps")
    }

    /// Crit S10 (P8c): whether a job's result was given is kept, so a later conversation (or a relaunch) re-seeds only
    /// results not given yet; a file from before has no key and reads as not given.
    func testGivenFlagRoundTrips() throws {
        let now = t0.addingTimeInterval(100)
        var snapshot = HandsStoreSnapshot()
        let given = job(1, state: .done, created: t0, closed: t0.addingTimeInterval(30))
        let waiting = job(2, state: .done, created: t0, closed: t0.addingTimeInterval(40))
        snapshot.state.jobs = [given.jobId: given, waiting.jobId: waiting]
        snapshot.memos[given.jobId] = HandsJobMemo(offRecord: false, conversationId: nil, conversationStartedAt: nil,
                                                   askLineId: nil, given: true)
        snapshot.memos[waiting.jobId] = HandsJobMemo(offRecord: false)
        let data = HandsStoreCodec.encode(snapshot, now: now)
        let decoded = try XCTUnwrap(HandsStoreCodec.decode(data, now: now))
        XCTAssertEqual(decoded.memos[given.jobId]?.given, true)
        XCTAssertEqual(decoded.memos[waiting.jobId]?.given, false)
        let older = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"given\":true", with: "\"other\":1")
        XCTAssertNotEqual(older, String(decoding: data, as: UTF8.self))
        let fromBefore = try XCTUnwrap(HandsStoreCodec.decode(Data(older.utf8), now: now))
        XCTAssertEqual(fromBefore.memos[given.jobId]?.given, false)
    }

    /// Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 3): whether a job was asked in a turn the wearer
    /// asked to keep private is kept, so a later conversation (or a relaunch) re-seeds it with none of its words; a file
    /// from before has no key and reads as not private. A private job is not off the record: it keeps its words in the
    /// file, open or closed.
    func testPrivateFlagRoundTrips() throws {
        let now = t0.addingTimeInterval(100)
        var snapshot = HandsStoreSnapshot()
        var quiet = job(1, state: .done, created: t0, closed: t0.addingTimeInterval(30))
        quiet.request = "find the Harbour Road walk-in clinic's Sunday hours"
        let plain = job(2, state: .done, created: t0, closed: t0.addingTimeInterval(40))
        snapshot.state.jobs = [quiet.jobId: quiet, plain.jobId: plain]
        var memo = HandsJobMemo(offRecord: false)
        memo.isPrivate = true
        snapshot.memos[quiet.jobId] = memo
        snapshot.memos[plain.jobId] = HandsJobMemo(offRecord: false)
        let data = HandsStoreCodec.encode(snapshot, now: now)
        let decoded = try XCTUnwrap(HandsStoreCodec.decode(data, now: now))
        XCTAssertEqual(decoded.memos[quiet.jobId]?.isPrivate, true)
        XCTAssertEqual(decoded.memos[plain.jobId]?.isPrivate, false)
        XCTAssertEqual(decoded.state.jobs[quiet.jobId]?.request, quiet.request, "a private job keeps its words on the phone")
        let older = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"private\":true", with: "\"other\":1")
        XCTAssertNotEqual(older, String(decoding: data, as: UTF8.self))
        let fromBefore = try XCTUnwrap(HandsStoreCodec.decode(Data(older.utf8), now: now))
        XCTAssertEqual(fromBefore.memos[quiet.jobId]?.isPrivate, false)
    }

    func testUnknownKeysAndBrokenRecordsAreSkipped() throws {
        let now = t0.addingTimeInterval(100)
        var snapshot = HandsStoreSnapshot()
        let kept = job(1, state: .running, created: t0)
        snapshot.state.jobs[kept.jobId] = kept
        snapshot.state.cursor = 3
        var file = try XCTUnwrap(try JSONSerialization.jsonObject(with: HandsStoreCodec.encode(snapshot, now: now))
                                 as? [String: Any])
        var jobs = try XCTUnwrap(file["jobs"] as? [Any])
        var first = try XCTUnwrap(jobs.first as? [String: Any])
        first["fromANewerBuild"] = ["x": 1]
        jobs[0] = first
        jobs.append(["view": ["jobId": "not-a-job"]])
        jobs.append(42)
        file["jobs"] = jobs
        file["fromANewerBuild"] = true
        let edited = try JSONSerialization.data(withJSONObject: file)
        let decoded = try XCTUnwrap(HandsStoreCodec.decode(edited, now: now))
        XCTAssertEqual(decoded.state.jobs, [kept.jobId: kept])
        XCTAssertEqual(decoded.state.cursor, 3)

        XCTAssertNil(HandsStoreCodec.decode(Data("not json".utf8), now: now))
        XCTAssertNil(HandsStoreCodec.decode(Data("[1,2]".utf8), now: now))
        let empty = try XCTUnwrap(HandsStoreCodec.decode(Data("{}".utf8), now: now))
        XCTAssertEqual(empty, HandsStoreSnapshot())
    }

    func testMachineAndLaneMemory() {
        var s = HandsStoreSnapshot()
        let never = HandsStatusReply(lane: 1, halted: false, open: 0, upSeq: 0, machine: .never, maxOpen: 5, maxRunning: 3)
        s.applyStatus(never, now: t0)
        XCTAssertFalse(s.everPaired)
        XCTAssertEqual(s.machineCheckedAt, t0)
        var online = never
        online.machine = onlineMachine()
        s.applyStatus(online, now: t0.addingTimeInterval(10))
        XCTAssertTrue(s.everPaired)
        XCTAssertEqual(s.machineCheckedAt, t0.addingTimeInterval(10))
        s.applyStatus(never, now: t0.addingTimeInterval(20))
        XCTAssertTrue(s.everPaired, "a machine was paired once: sticky after a revoke")
        XCTAssertEqual(s.state.machine?.state, .never)

        // An offline machine is a paired machine too; the create reply's machine record counts like a status.
        var offlineMachine = onlineMachine()
        offlineMachine.state = .offline
        var heardOffline = HandsStoreSnapshot()
        var offlineStatus = never
        offlineStatus.machine = offlineMachine
        heardOffline.applyStatus(offlineStatus, now: t0)
        XCTAssertTrue(heardOffline.everPaired)
        var created = HandsStoreSnapshot()
        created.noteMachine(onlineMachine(), now: t0.addingTimeInterval(1))
        XCTAssertEqual(created.state.machine, onlineMachine())
        XCTAssertEqual(created.machineCheckedAt, t0.addingTimeInterval(1))
        XCTAssertTrue(created.everPaired)

        // An events page carries the machine too; a page without one leaves the time alone.
        var offline = onlineMachine()
        offline.state = .offline
        s.apply(HandsEventsPage(events: [], next: 0, resync: false, halted: false, machine: offline, retryAfterMs: nil),
                now: t0.addingTimeInterval(30))
        XCTAssertEqual(s.machineCheckedAt, t0.addingTimeInterval(30))
        s.apply(HandsEventsPage(events: [], next: 0, resync: false, halted: false, machine: nil, retryAfterMs: nil),
                now: t0.addingTimeInterval(40))
        XCTAssertEqual(s.machineCheckedAt, t0.addingTimeInterval(30))

        // Crit S19: the last lane answer stands in for a probe for a day, never from the future.
        XCTAssertNil(s.rememberedLane(now: t0))
        s.noteLane(available: true, at: t0)
        XCTAssertEqual(s.rememberedLane(now: t0.addingTimeInterval(3_600))?.available, true)
        XCTAssertEqual(s.rememberedLane(now: t0.addingTimeInterval(HandsPumpPolicy.rememberedLaneLifetime))?.available, true)
        XCTAssertNil(s.rememberedLane(now: t0.addingTimeInterval(HandsPumpPolicy.rememberedLaneLifetime + 1)))
        XCTAssertNil(s.rememberedLane(now: t0.addingTimeInterval(-1)), "a clock that went back proves nothing")
        s.noteLane(available: false, at: t0.addingTimeInterval(5))
        XCTAssertEqual(s.rememberedLane(now: t0.addingTimeInterval(6))?.available, false)

        // The memo of a job is set beside it.
        let memo = HandsJobMemo(offRecord: true, conversationId: nil, conversationStartedAt: nil, askLineId: nil)
        s.setMemo(memo, for: "j_0000000000000001")
        XCTAssertEqual(s.memos["j_0000000000000001"], memo)
    }

    // MARK: Helpers

    private func job(_ n: Int, state: HandsJobState, kind: HandsJobKind = .prices, created: Date,
                     closed: Date? = nil) -> HandsJob {
        var item = HandsJob(jobId: String(format: "j_%016x", n), no: n, state: state, kind: kind, label: "Flights WAW",
                            understood: "LON → WAW · Mon 2 Nov · direct", createdAt: created,
                            startedAt: state == .queued ? nil : created.addingTimeInterval(2), closedAt: closed,
                            lastStep: state == .queued ? nil : "Google Flights · reading fares",
                            found: state == .queued ? [] : ["£84 Ryanair 07:10 STN"],
                            limits: HandsKindLimits.of(kind).limits)
        item.clientJobId = nil
        return item
    }

    private func flightResult() -> HandsResult {
        HandsResult(hero: "£84", label: "Ryanair · Mon 2 Nov 07:10 STN",
                    rows: [HandsResultRow(label: "easyJet 9:40 LGW", value: "£91")],
                    summary: "Cheapest direct: Ryanair 07:10 from Stansted, £84.",
                    sources: [HandsSource(name: "Google Flights", url: URL(string: "https://www.google.com/travel/flights")!)],
                    checkedAt: t0.addingTimeInterval(29), confidence: .checked, isPrivate: false, stoppedAt: nil)
    }

    private func onlineMachine() -> HandsMachine {
        HandsMachine(state: .online, bridgeId: "b_0123456789ab", name: "aster-machine", runtime: "openclaw",
                     version: "1.0.0", runtimeVersion: "2026.10.6", gateway: .up, admin: true, update: .ok,
                     updateAt: t0.addingTimeInterval(-3_600), lastSeen: t0.addingTimeInterval(40))
    }

    /// What the file keeps of a closed off-the-record job: its shape and times, none of its words.
    private func redacted(_ job: HandsJob) -> HandsJob {
        var r = job
        r.label = ""
        r.understood = ""
        r.lastStep = nil
        r.found = []
        r.result = nil
        r.error = job.error.map { HandsJobError(code: $0.code, text: "") }
        r.request = nil
        r.heard = []
        r.steps = []
        r.logs = []
        r.notices = job.notices.map { HandsJobNotice(at: $0.at, code: $0.code, header: nil) }
        return r
    }
}

extension HandsStoreCodecTests {
    // MARK: Remove from phone (wave-2 build plan P9)

    /// The removed jobs' ids survive a relaunch for 48 h (the server drops a closed job 24 h after it closes), then go.
    func testRemovedJobsRoundTripAndExpire() throws {
        XCTAssertEqual(HandsStoreCodec.removedKeep, 2 * day)
        var s = HandsStoreSnapshot()
        s.state.removed = ["j_aaaaaaaaaaaaaaa1": t0, "j_bbbbbbbbbbbbbbb2": t0.addingTimeInterval(-3 * day)]
        let now = t0.addingTimeInterval(100)
        let back = try XCTUnwrap(HandsStoreCodec.decode(HandsStoreCodec.encode(s, now: now), now: now))
        XCTAssertEqual(back.state.removed, ["j_aaaaaaaaaaaaaaa1": t0])
        XCTAssertEqual(HandsStoreCodec.retained(back, now: t0.addingTimeInterval(2 * day + 1)).state.removed, [:])
        let old = try XCTUnwrap(HandsStoreCodec.decode(Data(#"{"version":1,"jobs":[]}"#.utf8), now: now))
        XCTAssertEqual(old.state.removed, [:], "a file from before P9 reads with none")
    }
}

// MARK: - Phone review: Approve only when everything about the act is shown

extension HandsStoreCodecTests {
    /// A confirm the phone had to cut stays flagged across a relaunch (its stored text is already within the limits, so a
    /// reload could not see the cut again): it never becomes approvable.
    func testCutConfirmStaysCutAcrossARelaunch() throws {
        let now = t0.addingTimeInterval(100)
        var confirming = job(1, state: .needsYou, kind: .errand, created: t0)
        var confirm = HandsConfirm(ref: "c_abcdef012345", verb: .send, title: "Send email?", target: "Sam Patel · gmail.com",
                                   recipients: ["Sam Patel"], preview: "Running late", risk: .external, source: "ask_user",
                                   expiresAt: t0.addingTimeInterval(130))
        confirm.cut = true
        confirming.pending = HandsPending(item: .confirm(confirm), decided: false)
        var whole = job(2, state: .needsYou, kind: .errand, created: t0)
        confirm.cut = false
        confirm.ref = "c_abcdef012346"
        whole.pending = HandsPending(item: .confirm(confirm), decided: false)
        var s = HandsStoreSnapshot()
        s.state.jobs = [confirming.jobId: confirming, whole.jobId: whole]
        let back = try XCTUnwrap(HandsStoreCodec.decode(HandsStoreCodec.encode(s, now: now), now: now))
        XCTAssertEqual(back.state.jobs[confirming.jobId]?.pending?.confirm?.cut, true)
        XCTAssertEqual(back.state.jobs[whole.jobId]?.pending?.confirm?.cut, false)
        XCTAssertEqual(back.state.jobs[confirming.jobId], confirming, "everything else as it was")
    }
}

// MARK: - Machine fixes (crash hunt, 26 Oct): a job only a snapshot brought is kept off the record

extension HandsStoreCodecTests {
    /// The crash hunt's store-state-2: a job the phone learned only from a snapshot (its create reply was lost after the
    /// server made it) has no memo, and nothing in a JobView says off the record (WIRE §6). Fail closed: the snapshot
    /// keeps it as off the record, so once it closes the file holds none of its words. A job the phone knows keeps its
    /// own memo, and a create reply that lands after the snapshot still sets the job's real one.
    func testAJobOnlyASnapshotBroughtIsKeptOffTheRecord() throws {
        let now = t0.addingTimeInterval(100)
        var lost = job(1, state: .done, kind: .lookup, created: t0, closed: t0.addingTimeInterval(30))
        lost.label = "Bank fee"
        lost.understood = "overdraft fee, joint account"
        lost.result = HandsResult(hero: "£35", label: "Overdraft fee a month",
                                  rows: [HandsResultRow(label: "Joint account", value: "£35 a month")],
                                  summary: "Synthetic summary.", sources: [], checkedAt: t0.addingTimeInterval(29),
                                  confidence: .checked, isPrivate: false, stoppedAt: nil)
        var open = job(2, state: .running, created: t0.addingTimeInterval(10))
        open.label = "Trains BRS"
        open.understood = "London → Bristol tomorrow morning"
        open.lastStep = "Trainline · reading times"
        open.found = ["£31 GWR 07:30"]
        var s = HandsStoreSnapshot()
        let changes = s.applySnapshot(HandsJobsReply(jobs: [lost, open], upSeq: 9, skippedJobIds: []), includesClosed: true,
                                      requestedAt: now, now: now)
        XCTAssertEqual(changes, [.added(lost.jobId), .added(open.jobId)])
        XCTAssertEqual(s.memos[lost.jobId]?.offRecord, true, "no memo: kept as off the record")
        XCTAssertEqual(s.memos[open.jobId]?.offRecord, true)
        XCTAssertEqual(s.state.jobs[lost.jobId]?.label, "Bank fee", "memory keeps its words for delivery")
        let text = String(decoding: HandsStoreCodec.encode(s, now: now), as: UTF8.self)
        XCTAssertTrue(text.contains(lost.jobId))
        for word in ["Bank fee", "overdraft", "Overdraft", "£35", "Joint", "joint", "Google Flights", "Ryanair", "LON → WAW"] {
            XCTAssertFalse(text.contains(word), "\(word) left in the file")
        }
        XCTAssertTrue(text.contains("Trainline"), "the open one keeps its words until it closes")

        // A job this phone made keeps its own memo whatever a later snapshot says.
        var known = HandsStoreSnapshot()
        let mine = job(3, state: .running, created: t0)
        known.apply(.created(mine), now: t0)
        let memo = HandsJobMemo(offRecord: false, conversationId: UUID(), conversationStartedAt: t0, askLineId: UUID())
        known.setMemo(memo, for: mine.jobId)
        var closed = mine
        closed.state = .done
        closed.closedAt = t0.addingTimeInterval(40)
        closed.result = flightResult()
        known.applySnapshot(HandsJobsReply(jobs: [closed], upSeq: 4, skippedJobIds: []), includesClosed: true,
                            requestedAt: now, now: now)
        XCTAssertEqual(known.memos[mine.jobId], memo)
        XCTAssertTrue(String(decoding: HandsStoreCodec.encode(known, now: now), as: UTF8.self).contains("Ryanair"),
                      "an on-the-record job keeps its words")

        // The create reply that lands after the snapshot (create's setMemo) is the job's own memo.
        s.setMemo(HandsJobMemo(offRecord: false), for: open.jobId)
        XCTAssertEqual(s.memos[open.jobId]?.offRecord, false)
    }
}

// MARK: - Machine fixes (crash hunt, 26 Oct): one time parser per decode

extension HandsStoreCodecTests {
    /// The crash hunt's launch-ui-1 (store-state-1, text-logic-1): HandsStore decodes the file on the main actor at
    /// launch, before the first frame (AsterPocketApp.init, AppModel, HandsStore.load), and every stored time went
    /// through HandsWire.time, which made a new parser (two ISO8601DateFormatters, each costing about as much as a
    /// hundred parses) per time: seconds of launch stall for a month of jobs. One decode now makes one parser, whatever
    /// the file holds, and reads everything back as before.
    func testADecodeMakesOneTimeParserWhateverTheStoreHolds() throws {
        let now = t0.addingTimeInterval(100)
        var s = HandsStoreSnapshot()
        for n in 1...20 {
            let created = t0.addingTimeInterval(Double(n))
            var item = job(n, state: n % 2 == 0 ? .done : .running, created: created,
                           closed: n % 2 == 0 ? created.addingTimeInterval(30) : nil)
            item.steps = (0..<10).map { HandsLogLine(at: t0.addingTimeInterval(Double(n * 100 + $0)), text: "step \($0)") }
            item.logs = (0..<10).map { HandsLogLine(at: t0.addingTimeInterval(Double(n * 100 + 50 + $0)), text: "log \($0)") }
            item.notices = (0..<10).map { HandsJobNotice(at: t0.addingTimeInterval(Double(n * 200 + $0)), code: "slow", header: nil) }
            item.lastResolution = HandsResolution(ref: "q_0123456789ab", kind: .question, outcome: .answered, by: .aster,
                                                  verb: nil, at: created.addingTimeInterval(5))
            item.addedAt = created.addingTimeInterval(1)
            item.localChangeAt = created.addingTimeInterval(2)
            if n % 2 == 0 { item.result = flightResult() }
            s.state.jobs[item.jobId] = item
            s.memos[item.jobId] = HandsJobMemo(offRecord: false, conversationId: UUID(), conversationStartedAt: t0,
                                               askLineId: UUID())
        }
        s.state.removed = ["j_00000000000000ff": t0]
        s.state.machine = onlineMachine()
        s.lane = HandsRememberedLane(available: true, at: t0)
        s.machineCheckedAt = t0.addingTimeInterval(50)
        let data = HandsStoreCodec.encode(s, now: now)
        let before = HandsWire.TimeParser.made.value
        let decoded = try XCTUnwrap(HandsStoreCodec.decode(data, now: now))
        XCTAssertEqual(HandsWire.TimeParser.made.value - before, 1, "one parser for the whole decode")
        XCTAssertEqual(decoded.state.jobs.count, 20)
        XCTAssertEqual(decoded, HandsStoreCodec.stored(s, now: now), "everything read back")
    }

    /// Every stored time reads as HandsWire.time reads it (the rule unchanged: with a fraction first, then whole
    /// seconds, in UTC or with an offset; nothing for a time that is not RFC 3339), in every slot the file has, so a
    /// decode that shares one parser gives exactly what it gave before.
    func testEveryStoredTimeReadsAsBefore() throws {
        let nine = 1_792_918_800.0                                   // 2026-10-25T09:00:00Z
        XCTAssertEqual(try XCTUnwrap(HandsWire.time("2026-10-25T09:00:00.123Z")).timeIntervalSince1970, nine + 0.123,
                       accuracy: 0.000_5, "a fraction is never read away")
        XCTAssertEqual(HandsWire.time("2026-10-25T09:00:00Z")?.timeIntervalSince1970, nine)
        XCTAssertEqual(try XCTUnwrap(HandsWire.time("2026-10-25T10:00:00.5+01:00")).timeIntervalSince1970, nine + 0.5,
                       accuracy: 0.000_5)
        XCTAssertEqual(HandsWire.time("2026-10-25T08:00:00-01:00")?.timeIntervalSince1970, nine)
        for broken in ["2026-10-25", "yesterday", "", "2026-10-25T09:00:00.123", "2026-13-45T99:00:00Z"] {
            XCTAssertNil(HandsWire.time(broken), broken)
        }
        XCTAssertNil(HandsWire.time(nil))
        let now = Date(timeIntervalSince1970: nine + 100)
        let jobId = "j_00000000000000a1"
        for form in ["2026-10-25T09:00:00.123Z", "2026-10-25T09:00:00Z", "2026-10-25T10:00:00.5+01:00",
                     "2026-10-25T08:00:00-01:00", "2026-10-25T08:00:00.999-01:00", "2026-10-25", "yesterday", "",
                     "2026-10-25T09:00:00.123"] {
            let expected = HandsWire.time(form)
            let s = try XCTUnwrap(HandsStoreCodec.decode(Data(Self.storeFile(time: form).utf8), now: now), form)
            let job = try XCTUnwrap(s.state.jobs[jobId], form)
            let one = expected.map { [$0] } ?? []
            XCTAssertEqual(s.machineCheckedAt, expected, form)
            XCTAssertEqual(s.state.machine?.updateAt, expected, form)
            XCTAssertEqual(s.state.machine?.lastSeen, expected, form)
            XCTAssertEqual(s.state.removed["j_00000000000000ff"], expected, form)
            XCTAssertEqual(s.lane?.at, expected, form)
            XCTAssertEqual(job.createdAt, Date(timeIntervalSince1970: nine - 60), form)
            XCTAssertEqual(job.startedAt, expected, form)
            XCTAssertEqual(job.steps.map(\.at), one, form)
            XCTAssertEqual(job.logs.map(\.at), one, form)
            XCTAssertEqual(job.notices.map(\.at), one, form)
            XCTAssertEqual(job.lastResolution?.at, expected, form)
            XCTAssertEqual(job.addedAt, expected, form)
            XCTAssertEqual(job.localChangeAt, expected, form)
            XCTAssertEqual(s.memos[jobId]?.conversationStartedAt, expected, form)
        }
    }

    /// A store file with `time` in every time slot it has but the job's creation.
    private static func storeFile(time: String) -> String {
        let t = "\"" + time + "\""
        return """
        {"version":1,"cursor":3,"needsSnapshot":false,"halted":false,"everPaired":true,\
        "machine":{"state":"online","bridgeId":"b_0123456789ab","name":"aster-machine","runtime":"openclaw",\
        "version":"1.0.0","runtimeVersion":"2026.10.6","gateway":"up","admin":true,"update":"ok","updateAt":\(t),\
        "lastSeen":\(t)},"machineCheckedAt":\(t),"removed":{"j_00000000000000ff":\(t)},\
        "lane":{"available":true,"at":\(t)},"jobs":[{"view":{"jobId":"j_00000000000000a1","no":1,"state":"running",\
        "kind":"prices","label":"Flights WAW","understood":"LON → WAW","createdAt":"2026-10-25T08:59:00.000Z",\
        "startedAt":\(t),"closedAt":null,"lastStep":null,"found":[],"pending":null,"result":null,"error":null,\
        "limits":{"softSec":20,"wrapSec":45,"hardSec":60,"extended":false}},"phone":{"clientJobId":null,"request":null,\
        "heard":[],"steps":[{"at":\(t),"text":"Google Flights"}],"logs":[{"at":\(t),"text":"Opened google.com"}],\
        "notices":[{"at":\(t),"code":"secret_requested","header":null}],"waitingForSlot":false,"runtime":null,\
        "lastResolution":{"ref":"q_0123456789ab","kind":"question","outcome":"answered","by":"aster","verb":null,\
        "at":\(t)},"approvedAct":false,"pendingOrder":null,"pendingCut":false,"addedAt":\(t),"localChangeAt":\(t)},\
        "memo":{"offRecord":false,"conversationId":null,"conversationStartedAt":\(t),"askLineId":null,"given":false}}]}
        """
    }
}

// MARK: - Machine fixes, second round (26 Oct): the store keeps milliseconds

extension HandsStoreCodecTests {
    /// The behaviour skeptic's nit on 236bfc1: nothing pinned that the store writes its times with milliseconds (RFC 3339
    /// in UTC, as every time on the wire, WIRE §2), so a writer in whole seconds passed every codec test, whose times are
    /// whole seconds, and every stored step, log line and deadline would have lost its fraction at the next launch. A
    /// time with milliseconds is written with them and reads back exactly.
    func testTheStoreWritesTimesWithMilliseconds() throws {
        let at = Date(timeIntervalSince1970: 1_792_918_800.125)       // 2026-10-25T09:00:00.125Z
        let now = at.addingTimeInterval(100)
        var s = HandsStoreSnapshot()
        var item = job(1, state: .running, created: at)
        item.startedAt = at.addingTimeInterval(0.5)
        item.steps = [HandsLogLine(at: at.addingTimeInterval(1.25), text: "Google Flights")]
        s.state.jobs[item.jobId] = item
        s.machineCheckedAt = at.addingTimeInterval(2.75)
        let data = HandsStoreCodec.encode(s, now: now)
        let text = String(decoding: data, as: UTF8.self)
        for stamp in ["2026-10-25T09:00:00.125Z", "2026-10-25T09:00:00.625Z", "2026-10-25T09:00:01.375Z",
                      "2026-10-25T09:00:02.875Z"] {
            XCTAssertTrue(text.contains("\"" + stamp + "\""), "\(stamp) in \(text)")
        }
        let decoded = try XCTUnwrap(HandsStoreCodec.decode(data, now: now))
        let back = try XCTUnwrap(decoded.state.jobs[item.jobId])
        XCTAssertEqual(back.createdAt, at, "read back exactly")
        XCTAssertEqual(back.startedAt, at.addingTimeInterval(0.5))
        XCTAssertEqual(back.steps.map(\.at), [at.addingTimeInterval(1.25)])
        XCTAssertEqual(decoded.machineCheckedAt, at.addingTimeInterval(2.75))
    }
}
