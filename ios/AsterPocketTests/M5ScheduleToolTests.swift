// Patch M5 P3 (docs/memory-import-m5/BUILD_PLAN.md, owner R): T15 (`schedule` tool: each ask, `ScheduleQueryParser`
// on the reference's parser and time cases, <= 8 items, lens card kind), T17 (latest note: a newer auto note hedges the
// entry with its room; an older one is ignored), the deictic part of T16 ("remember this" with no camera is refused with
// the camera line and saves nothing) and `recall scope: documents`. Synthetic text only. Nothing here is
// hardware-verified.

import XCTest

@MainActor
final class M5ScheduleToolTests: XCTestCase {
    private let london = M5Scenarios.london

    /// One `kind: tool` scenario against the reference's `schedule_tool` output.
    nonisolated static func assertTool(_ s: JSONValue, root: JSONValue, r: ScheduleResolver,
                                       file: StaticString = #filePath, line: UInt = #line) {
        let id = s["id"]?.stringValue ?? "?"
        guard let q = s["question"], let args = q["args"].flatMap(ScheduleToolArgs.from),
              let now = M5Scenarios.instant(q["now"]?.stringValue), let e = s["expected"] else {
            return XCTFail("\(id): bad tool scenario", file: file, line: line)
        }
        let input = ScheduleToolInput(snapshot: r.snapshot, calendar: r.calendar, notes: r.notes, zone: r.zone)
        let out = ScheduleTool.run(args, input: input, now: now).output
        if let err = e["error"]?.stringValue {
            XCTAssertEqual(out["error"]?.stringValue, err, id, file: file, line: line)
            return
        }
        XCTAssertNil(out["error"], id, file: file, line: line)
        for key in ["resolved", "free_from", "free_until", "none_reason"] where e[key] != nil {
            XCTAssertEqual(out[key]?.stringValue, e[key]?.stringValue, "\(id) \(key)", file: file, line: line)
            if e[key] == .null { XCTAssertEqual(out[key], .null, "\(id) \(key) null", file: file, line: line) }
        }
        for key in ["free", "term_over", "no_end_date"] where e[key] != nil {
            XCTAssertEqual(out[key]?.boolValue, e[key]?.boolValue, "\(id) \(key)", file: file, line: line)
        }
        let got = out["items"]?.arrayValue ?? []
        let want = e["items"]?.arrayValue ?? []
        XCTAssertEqual(got.count, want.count, "\(id) items", file: file, line: line)
        for (g, w) in zip(got, want) {
            XCTAssertEqual(M5Scenarios.instant(g["start"]?.stringValue), M5Scenarios.instant(w["start"]?.stringValue), "\(id) start",
                           file: file, line: line)
            XCTAssertEqual(M5Scenarios.instant(g["end"]?.stringValue), M5Scenarios.instant(w["end"]?.stringValue), "\(id) end",
                           file: file, line: line)
            XCTAssertEqual(g["start"]?.stringValue, w["start"]?.stringValue, "\(id) start text", file: file, line: line)
            for key in ["title", "location", "source"] {
                XCTAssertEqual(g[key]?.stringValue, w[key]?.stringValue, "\(id) \(key)", file: file, line: line)
            }
            XCTAssertEqual(g["hedged"]?.boolValue, w["hedged"]?.boolValue, "\(id) hedged", file: file, line: line)
            if let wn = w["note"], wn != .null {
                XCTAssertEqual(g["note"]?["room"], wn["room"], "\(id) note room", file: file, line: line)
                XCTAssertEqual(g["note"]?["time"], wn["time"], "\(id) note time", file: file, line: line)
                XCTAssertEqual(g["note"]?["id"], wn["id"], "\(id) note id", file: file, line: line)
            } else {
                XCTAssertEqual(g["note"], .null, "\(id) note", file: file, line: line)
            }
        }
    }

    private func at(_ s: String) -> Date { M5Scenarios.instant(s)! }

    private func v1() throws -> ScheduleSnapshot { try M5Scenarios.snapshot(["v1"], in: try M5Scenarios.root()) }

    // MARK: T15: parser (the reference's cases)

    func testParserMatchesTheReferenceCases() throws {
        let root = try M5Scenarios.root()
        let cases = try XCTUnwrap(root["parser"]?.arrayValue)
        XCTAssertGreaterThanOrEqual(cases.count, 10)
        for c in cases {
            let args = try XCTUnwrap(c["args"].flatMap(ScheduleToolArgs.from))
            let now = at(try XCTUnwrap(c["now"]?.stringValue))
            let e = try XCTUnwrap(c["expected"])
            let label = c["args"]?.encodedString() ?? ""
            switch ScheduleQueryParser.resolve(args, now: now, zone: london) {
            case .failure(let f):
                XCTAssertEqual(f.rawValue, e["error"]?.stringValue, label)
            case .success(let q):
                XCTAssertNil(e["error"], label)
                XCTAssertEqual(q.ask.rawValue, e["kind"]?.stringValue, label)
                XCTAssertEqual(q.resolved, e["resolved"]?.stringValue, label)
                if let start = e["start"]?.stringValue { XCTAssertEqual(q.start, at(start), label) }
                if let minutes = e["minutes"]?.intValue { XCTAssertEqual(q.minutes, minutes, label) }
                if let date = e["date"]?.stringValue { XCTAssertEqual(q.day?.iso, date, label) }
            }
        }
    }

    func testTimeWordsMatchTheReference() throws {
        let root = try M5Scenarios.root()
        for c in try XCTUnwrap(root["times"]?.arrayValue) {
            let text = c["text"]?.stringValue ?? ""
            let got = ScheduleQueryParser.time(text)
            if let want = c["expected"]?.arrayValue?.compactMap(\.intValue) {
                XCTAssertEqual(got.map { [$0.hour, $0.minute] }, want, text)
            } else {
                XCTAssertNil(got.map { [$0.hour, $0.minute] }, text)
            }
        }
    }

    func testThursdayTwoPmAskedOnThursdayAtThreeIsNextThursday() {
        let args = ScheduleToolArgs(ask: .free, day: "Thursday", time: "2pm")
        guard case .success(let q) = ScheduleQueryParser.resolve(args, now: at("2026-10-08T15:00:00+01:00"), zone: london) else {
            return XCTFail()
        }
        XCTAssertEqual(q.start, at("2026-10-15T14:00:00+01:00"))
        XCTAssertEqual(q.resolved, "Thu 15 Oct 14:00")
        guard case .success(let half) = ScheduleQueryParser.resolve(ScheduleToolArgs(ask: .free, time: "half four"),
                                                                   now: at("2026-10-08T10:00:00+01:00"), zone: london) else {
            return XCTFail()
        }
        XCTAssertEqual(half.start, at("2026-10-08T16:30:00+01:00"))
        guard case .success(let tomorrow) = ScheduleQueryParser.resolve(ScheduleToolArgs(ask: .day, day: "tomorrow"),
                                                                       now: at("2026-10-08T20:00:00+01:00"), zone: london) else {
            return XCTFail()
        }
        XCTAssertEqual(tomorrow.day?.iso, "2026-10-09")
        for garbage in [ScheduleToolArgs(ask: .day, day: "blursday"), ScheduleToolArgs(ask: .free, time: "teatime"),
                        ScheduleToolArgs(ask: .free, day: "friday")] {
            if case .success = ScheduleQueryParser.resolve(garbage, now: at("2026-10-08T10:00:00+01:00"), zone: london) {
                XCTFail("\(garbage) should be which_day")
            }
        }
    }

    /// Crash fix (24 Oct): a model `minutes` that is not a whole number went through `Int(v)`, which traps beyond Int's
    /// range (1e300, 1e19). It is clamped into the free ask's 5-600 minute window first, the window `resolve` applies
    /// anyway (the reference's `max(5, min(600, int(minutes)))`, so a huge number is the longest window, as there).
    /// Whole numbers and fractions inside the window read as before. Synthetic arguments.
    func testHugeOrFractionalMinutesAreClampedNeverATrap() throws {
        let now = at("2026-10-08T10:00:00+01:00")
        // (minutes as the model wrote it, the decoded argument, the window asked about)
        let cases: [(String, Int?, Int)] = [
            ("1e300", 600, 600), ("-1e300", 5, 5), ("1e19", 600, 600), ("-1e19", 5, 5),
            ("59.5", 59, 59), ("30", 30, 30), ("900", 900, 600), ("2", 2, 5),
        ]
        for (raw, arg, window) in cases {
            let json = #"{"ask":"free","time":"half four","minutes":"# + raw + "}"
            let args = try XCTUnwrap(ScheduleToolArgs.parse(json), json)
            XCTAssertEqual(args.minutes, arg, json)
            XCTAssertEqual(ScheduleToolArgs.lenient(json)?.minutes, arg, "lenient (the app's path): \(json)")
            guard case .success(let q) = ScheduleQueryParser.resolve(args, now: now, zone: london) else {
                XCTFail(json)
                continue
            }
            XCTAssertEqual(q.minutes, window, json)
            XCTAssertEqual(q.start, at("2026-10-08T16:30:00+01:00"), json)
        }
        // No minutes: the default hour, as before.
        let plain = try XCTUnwrap(ScheduleToolArgs.parse(#"{"ask":"free","time":"half four"}"#))
        XCTAssertNil(plain.minutes)
        guard case .success(let q) = ScheduleQueryParser.resolve(plain, now: now, zone: london) else { return XCTFail("plain") }
        XCTAssertEqual(q.minutes, 60)
        // A number past Double's range never traps either, whatever the JSON decoder makes of it.
        if let far = ScheduleToolArgs.parse(#"{"ask":"free","time":"half four","minutes":1e400}"#), let m = far.minutes {
            XCTAssertTrue((5...600).contains(m), "\(m)")
        }
    }

    // MARK: T15: each ask, the item cap and the lens card kind

    func testEachAskAnswersWithTheRightCardKind() throws {
        let input = ScheduleToolInput(snapshot: try v1(), zone: london)
        let now = at("2026-10-08T11:20:00+01:00")
        let cases: [(ScheduleToolArgs, VisualKind?)] = [
            (ScheduleToolArgs(ask: .next), .time), (ScheduleToolArgs(ask: .now), .time),
            (ScheduleToolArgs(ask: .day, day: "tomorrow"), .list), (ScheduleToolArgs(ask: .week), .list),
            (ScheduleToolArgs(ask: .find, query: "lab"), .list), (ScheduleToolArgs(ask: .free, day: "thu", time: "2pm"), .fact),
        ]
        for (args, kind) in cases {
            let o = ScheduleTool.run(args, input: input, now: now)
            XCTAssertNil(o.output["error"], "\(args.ask)")
            XCTAssertEqual(o.visual, kind, "\(args.ask)")
            XCTAssertNotNil(o.card, "\(args.ask)")
            XCTAssertNotNil(o.output["resolved"]?.stringValue, "\(args.ask): the model says the date it answered for")
            XCTAssertLessThanOrEqual(o.output["items"]?.arrayValue?.count ?? 99, ScheduleTool.maxItems)
        }
        // next -> "12:00" over the title and room.
        if case .fact(let value, let label, _, _)? = ScheduleTool.run(ScheduleToolArgs(ask: .next), input: input, now: now).card {
            XCTAssertEqual(value, "12:00")
            XCTAssertTrue(label.hasPrefix("Discrete Mathematics"), label)
        } else { XCTFail("next card") }
        // free at 14:00 Thursday -> "Free".
        if case .fact(let value, _, _, _)? = ScheduleTool.run(ScheduleToolArgs(ask: .free, day: "thu", time: "2pm"), input: input,
                                                              now: at("2026-10-08T09:00:00+01:00")).card {
            XCTAssertEqual(value, "Free")
        } else { XCTFail("free card") }
        // A whole week has more than 8 occurrences in other timetables: the cap holds.
        let week = ScheduleTool.run(ScheduleToolArgs(ask: .week), input: input, now: at("2026-10-12T08:00:00+01:00"))
        XCTAssertEqual(week.output["items"]?.arrayValue?.count, 8, "10 classes that week, 8 items out")
        if case .list(_, _, let items)? = week.card { XCTAssertLessThanOrEqual(items.count, VisualLimits.listItems) }
    }

    func testGarbageDayAsksWhichDay() throws {
        let input = ScheduleToolInput(snapshot: try v1(), zone: london)
        let o = ScheduleTool.run(ScheduleToolArgs(ask: .day, day: "blursday"), input: input, now: at("2026-10-08T20:00:00+01:00"))
        XCTAssertEqual(o.output["error"]?.stringValue, "which_day")
        XCTAssertNil(o.card)
    }

    func testHedgedItemsAreMarkedOnTheCard() throws {
        let root = try M5Scenarios.root()
        let snap = try M5Scenarios.snapshot(["tt_gridlines_only"], in: root)
        let input = ScheduleToolInput(snapshot: snap, zone: london)
        let o = ScheduleTool.run(ScheduleToolArgs(ask: .next), input: input, now: at("2026-10-05T08:00:00+01:00"))
        XCTAssertEqual(o.output["items"]?.arrayValue?.first?["hedged"]?.boolValue, true)
        if case .fact(let value, _, _, _)? = o.card { XCTAssertTrue(value.hasSuffix("?"), value) } else { XCTFail("card") }
    }

    // MARK: T17: latest note

    func testNewerAutoNoteHedgesTheEntryAndAnOlderOneIsIgnored() throws {
        let snap = try v1()
        let set = try XCTUnwrap(snap.sets.first)
        let newer = ScheduleNote(id: UUID(), text: "My seminar moved to 1.12", createdAt: set.updatedAt.addingTimeInterval(86_400))
        let older = ScheduleNote(id: UUID(), text: "My seminar moved to 9.99", createdAt: set.updatedAt.addingTimeInterval(-86_400))
        let typed = ScheduleNote(id: UUID(), text: "Seminar now in K0.18", createdAt: set.updatedAt.addingTimeInterval(90_000),
                                 autoLearned: false)
        let r = ScheduleResolver(snapshot: snap, notes: [older, newer, typed], zone: london)
        let next = try XCTUnwrap(r.next(at("2026-10-08T11:20:00+01:00")).next)
        XCTAssertEqual(next.title, "Discrete Mathematics Seminar")
        XCTAssertTrue(next.hedged)
        XCTAssertEqual(next.checkReason, .note)
        XCTAssertEqual(next.note?.room, "1.12")
        XCTAssertEqual(next.note?.id, newer.id)
        XCTAssertEqual(next.shownLocation, "1.12?")
        XCTAssertFalse(next.timeHedged, "a room note hedges the room, not the time")
        XCTAssertEqual(next.lensEvent(zone: london).location, "1.12?")
        // Only the older note: nothing changes.
        let olderOnly = ScheduleResolver(snapshot: snap, notes: [older], zone: london).next(at("2026-10-08T11:20:00+01:00")).next
        XCTAssertEqual(olderOnly?.hedged, false)
        XCTAssertNil(olderOnly?.note)
        // The importer's write of the same link.
        let linked = ScheduleNoteLink.link(entries: snap.entries[set.id] ?? [], setUpdatedAt: set.updatedAt, notes: [older, newer])
        let seminar = try XCTUnwrap(linked.first { $0.title == "Discrete Mathematics Seminar" })
        XCTAssertEqual(seminar.latestNoteId, newer.id)
        XCTAssertEqual(seminar.checkReason, .note)
        XCTAssertEqual(linked.filter { $0.latestNoteId != nil }.count, 1)
        // The voice result carries the note's value.
        let out = ScheduleTool.run(ScheduleToolArgs(ask: .next), input: ScheduleToolInput(snapshot: snap, notes: [newer], zone: london),
                                   now: at("2026-10-08T11:20:00+01:00")).output
        XCTAssertEqual(out["items"]?.arrayValue?.first?["note"]?["said"]?.stringValue, "room 1.12, you said it moved")
    }

    func testNoteValuesMatchTheReference() throws {
        let root = try M5Scenarios.root()
        for c in try XCTUnwrap(root["note_values"]?.arrayValue) {
            let text = c["text"]?.stringValue ?? ""
            let v = ScheduleNoteLink.value(text)
            XCTAssertEqual(v.room, c["expected"]?["room"]?.stringValue, text)
            XCTAssertEqual(v.time, c["expected"]?["time"]?.stringValue, text)
        }
    }

    func testAmbiguousNoteLinksNothing() throws {
        let snap = try v1()
        let set = try XCTUnwrap(snap.sets.first)
        // "lab" matches both "Computer Systems Lab" and "Machine Learning Lab" equally: never a guess.
        let note = ScheduleNote(id: UUID(), text: "The lab moved to 2.02", createdAt: set.updatedAt.addingTimeInterval(3600))
        XCTAssertTrue(ScheduleNoteLink.links(entries: snap.entries[set.id] ?? [], setUpdatedAt: set.updatedAt, notes: [note]).isEmpty)
    }

    // MARK: The executor in the conversation (masking, card, once-a-day notice)

    private func engine() -> (MemoryConversation, FakeMemoryHost) {
        let vault = FakeMemoryVault()
        let host = FakeMemoryHost()
        let e = MemoryConversation(vault: vault)
        e.host = host
        e.intentWaitSeconds = 0
        return (e, host)
    }

    func testScheduleToolPresentsTheCardAndMasksSealedValues() async throws {
        let (e, host) = engine()
        var snap = try v1()
        let set = try XCTUnwrap(snap.sets.first)
        // A sealed value inside a title never reaches the model.
        snap.entries[set.id]?[6].title = "Discrete Mathematics Seminar code 4471"
        e.classifier = MemoryClassifier(seal: { text, _ in
            guard let r = text.range(of: "4471") else { return [] }
            let start = text.distance(from: text.startIndex, to: r.lowerBound)
            return [SealedSpan(start: start, end: start + 4, rule: "S-code")]
        })
        host.memoryDate = at("2026-10-08T11:20:00+01:00")
        e.scheduleInput = { _ in ScheduleToolInput(snapshot: snap, zone: M5Scenarios.london) }
        let out = await e.schedule(arguments: #"{"ask":"next"}"#)
        XCTAssertFalse(out.encodedString().contains("4471"), out.encodedString())
        XCTAssertEqual(out["shown"]?.boolValue, true)
        XCTAssertEqual(host.cards.count, 1)
        if case .fact(let value, let label, _, _) = host.cards[0].content {
            XCTAssertEqual(value, "12:00")
            XCTAssertFalse(label.contains("4471"))
        } else { XCTFail("time card") }
        // No input -> unavailable, nothing shown.
        e.scheduleInput = nil
        let none = await e.schedule(arguments: #"{"ask":"next"}"#)
        XCTAssertEqual(none["error"]?.stringValue, "unavailable")
        // Track cal (s1023): "tomorrow" as the ask is read as the day (lenient), so it reaches the input check; `{}` and a
        // non-text ask stay invalid.
        let lenient = await e.schedule(arguments: #"{"ask":"tomorrow"}"#)
        XCTAssertEqual(lenient["error"]?.stringValue, "unavailable")
        for bad in ["{}", #"{"ask":42}"#] {
            let out = await e.schedule(arguments: bad)
            XCTAssertEqual(out["error"]?.stringValue, "invalid_arguments", bad)
        }
    }

    func testNoEndDateNoticeOncePerDay() async throws {
        let (e, host) = engine()
        let snap = try M5Scenarios.snapshot(["v1_capped"], in: try M5Scenarios.root())
        e.scheduleInput = { _ in ScheduleToolInput(snapshot: snap, zone: M5Scenarios.london) }
        host.memoryDate = at("2026-12-15T09:00:00+00:00")
        let first = await e.schedule(arguments: #"{"ask":"next"}"#)
        XCTAssertEqual(first["no_end_date"]?.boolValue, true)
        let second = await e.schedule(arguments: #"{"ask":"day"}"#)
        XCTAssertEqual(second["no_end_date"]?.boolValue, false, "said once a day")
        host.memoryDate = at("2026-12-16T09:00:00+00:00")
        let nextDay = await e.schedule(arguments: #"{"ask":"next"}"#)
        XCTAssertEqual(nextDay["no_end_date"]?.boolValue, true)
    }

    // MARK: T16 (deictic part)

    func testDeicticRememberIsRefusedWithTheCameraLine() async {
        let (e, host) = engine()
        let vault = e.vault as! FakeMemoryVault
        e.settings.autoMode = true
        for fact in ["this", "that", "Remember this", "save that one", "what I'm looking at", "it", "keep this please"] {
            host.say("remember this")
            let out = await e.remember(arguments: JSONValue.object(["fact": .string(fact), "basis": "user_asked"]).encodedString())
            XCTAssertEqual(out["saved"]?.boolValue, false, fact)
            XCTAssertEqual(out["line"]?.stringValue, "Camera's off here, share it from your phone.", fact)
        }
        XCTAssertTrue(vault.saved.isEmpty, "no \"this\" note is ever saved")
        // With look in the session the model is told to use it; still nothing is saved.
        e.settings.lookInSession = true
        let withLook = await e.remember(arguments: #"{"fact":"this","basis":"user_asked"}"#)
        XCTAssertEqual(withLook["error"]?.stringValue, "use_look")
        XCTAssertTrue(vault.saved.isEmpty)
        // A real fact still saves.
        XCTAssertFalse(MemoryConversation.isDeicticOnly("this timetable is for the autumn term"))
        XCTAssertFalse(MemoryConversation.isDeicticOnly("my locker code is 1968"))
    }

    // MARK: recall scope documents

    func testRecallDocumentsScope() async {
        let (e, _) = engine()
        let doc = MemoryDocumentHit(docId: UUID(), title: "Autumn term timetable", kindGuess: "timetable",
                                    snippet: "Algorithms and Data Structures Monday 09:00", savedAt: Date(timeIntervalSince1970: 1_790_000_000))
        e.documentSearch = { q, _ in q.lowercased().contains("timetable") ? [doc] : [] }
        let out = await e.recall(arguments: #"{"query":"timetable","scope":"documents"}"#)
        XCTAssertEqual(out["count"]?.intValue, 1)
        XCTAssertEqual(out["documents"]?.arrayValue?.first?["title"]?.stringValue, "Autumn term timetable")
        XCTAssertEqual(out["documents"]?.arrayValue?.first?["kind_guess"]?.stringValue, "timetable")
        XCTAssertNotNil(out["documents"]?.arrayValue?.first?["doc_id"]?.stringValue)
        // `all` answers from the documents when no note matches.
        let all = await e.recall(arguments: #"{"query":"timetable"}"#)
        XCTAssertEqual(all["documents"]?.arrayValue?.count, 1)
        // Without a document search the M4 output is unchanged.
        e.documentSearch = nil
        let m4 = await e.recall(arguments: #"{"query":"timetable"}"#)
        XCTAssertNil(m4["documents"])
    }
}
