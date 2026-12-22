// Patch M5 review fixes (27 findings, 2 Oct). One test (or more) per fix:
// - wire contract: the server's real response shapes (Fixtures/m5-server-import-ab.json, regenerated and checked by
//   backend/tests/test_m5_import.py WireContractTests) through the parser, the guards and the resolver; the phone's
//   request (Fixtures/m5-phone-import-request.json, validated by the same backend test); text caps in code points;
//   at most 8 text parts; the M4 server's 403 `device_scope` waits for the update;
// - importer races: a read in flight while Undo, Delete or Forget everything runs writes nothing;
// - vault: restore refuses to drop imports; facts and sets never name a deleted document; multi-document facts;
//   the latest-note relink keeps the set older than the note;
// - inbox: a job leaves only when its bytes are held; dropped jobs are counted;
// - resolver / iCal / merge / tool: 24:00 and overnight ends, UTC series across the clock change, open-ended feeds
//   (cap), one-line titles, the Now hero's +10 min wake, "next class", "next Monday", room-only hedge, zone tag, a later
//   version hands over without a gap;
// - look remember and the schedule tool refuse off the record / memory off before anything runs.
// Synthetic data only. Nothing here is a phone or glasses measurement.

import CryptoKit
import XCTest

@MainActor
final class M5ReviewFixTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    private let paris = TimeZone(identifier: "Europe/Paris")!
    private var defaults: UserDefaults!
    private var suiteName = ""
    private let clock = MemoryTestClock()
    private var tempDirs: [URL] = []

    override func setUp() async throws {
        suiteName = "m5-reviewfix-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
    }

    // MARK: Helpers

    private func at(_ iso: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: iso)!
    }

    private func fixture(_ name: String) throws -> JSONValue {
        let url = try XCTUnwrap(Bundle(for: M5ReviewFixTests.self).url(forResource: name, withExtension: "json"), name)
        return try XCTUnwrap(JSONValue.decode(Data(contentsOf: url)))
    }

    private func entry(_ weekday: Int?, _ start: String, _ end: String, _ title: String, room: String? = nil,
                       kind: String? = "Lecture", dates: [String]? = nil) -> ScheduleEntry {
        ScheduleEntry(id: UUID(), weekday: weekday, start: start, end: end, title: title, shortTitle: nil, kind: kind,
                      location: room, notes: nil, group: nil, weeks: nil, weeksText: nil, cycleSlot: nil, dateRanges: nil,
                      dates: dates, timePrinted: true, check: false, checkReason: nil, latestNoteId: nil, edited: false,
                      agreement: .both)
    }

    private func set(_ id: UUID = UUID(), label: String = "Autumn timetable", from: String? = "2026-09-28",
                     to: String? = "2026-12-11", zone: String = "Europe/London", coverage: [Int] = [],
                     docs: [UUID] = [], created: Date? = nil) -> ScheduleSet {
        ScheduleSet(id: id, label: label, kind: .classes, timezone: zone, validFrom: from, validTo: to, validToSource: .printed,
                    week1Monday: nil, anchored: false, cycle: nil, exceptDates: [], hasParallel: false, hiddenGroups: [],
                    documentIds: docs, importOrigin: ImportOrigin.share, status: .active, replacedBy: nil, replacedAt: nil,
                    weekdayCoverage: coverage, truncated: false, createdAt: created ?? clock.now,
                    updatedAt: created ?? clock.now, version: 1)
    }

    private func makeVault(keys: FakeMemoryKeys = FakeMemoryKeys(), server: FakeMemoryServer? = nil,
                           defaults custom: UserDefaults? = nil) -> MemoryVault {
        let vault = MemoryVault()
        let clock = self.clock
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = london
        vault.configure(MemoryVault.Dependencies(keys: keys, store: FakeMemoryStore(), backup: server, workspaceBinding: "ws-1",
                                                 defaults: custom ?? defaults, calendar: calendar, now: { clock.now },
                                                 importStore: FakeMemoryStore()))
        return vault
    }

    private func document(_ sha: String = UUID().uuidString, status: DocStatus = .reading) -> MemoryDocument {
        MemoryDocument(id: UUID(), importOrigin: ImportOrigin.share, kind: .text, title: "Text", kindGuess: nil, summary: nil,
                       createdAt: clock.now, updatedAt: clock.now, mime: "text/plain", pageCount: nil, sha256: sha,
                       thumbId: nil, textPartIds: [], scheduleSetId: nil, factIds: [], status: status, statusLine: nil,
                       attempts: 0, lastAttemptAt: nil, originalStored: true, url: nil)
    }

    private func fact(_ text: String) -> MemorySaveRequest {
        MemorySaveRequest(text: text, kindHint: .fact, source: .autoLearned, surface: .phone)
    }

    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("m5rf-\(UUID().uuidString)", isDirectory: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: Wire contract (server -> phone)

    func testServerResponseCycleLabelsAlternativesAndChecksReachTheResolver() throws {
        let result = try XCTUnwrap(ImportResponseParser.parse(try fixture("m5-server-import-ab")))
        let read = try XCTUnwrap(result.schedule)
        XCTAssertEqual(read.cycle?.labels, ["A", "B"])
        let byTitle = Dictionary(uniqueKeysWithValues: read.entries.map { ($0.title, $0) })
        XCTAssertEqual(byTitle["Algorithms"]?.cycleSlot, 0, "label A -> slot 0")
        XCTAssertEqual(byTitle["Databases"]?.cycleSlot, 1, "label B -> slot 1")
        XCTAssertEqual(byTitle["Algorithms"]?.alternatives, [ImportReadAlternative(title: nil, location: "S2.11")],
                       "the server's alternatives OBJECT is read")
        XCTAssertEqual(byTitle["Networks Lab"]?.serverCheck, "weeks")
        XCTAssertEqual(byTitle["Networks Lab"]?.weeksText, "Wks 1-5 & 7-11")
        XCTAssertNil(byTitle["Statistics"]?.cycleSlot)
        XCTAssertEqual(byTitle["Statistics"]?.serverCheck, "cycle", "a slot the cycle does not name is hedged")

        let guarded = MemoryImportGuards.accept(read.entries, ocrText: "")
        let kept = Dictionary(uniqueKeysWithValues: guarded.kept.map { ($0.title, $0) })
        XCTAssertEqual(kept["Algorithms"]?.check, true, "room disagreement, neither grounded -> hedged")
        XCTAssertEqual(kept["Networks Lab"]?.checkReason, .weeks)
        XCTAssertEqual(kept["Networks Lab"]?.weeksText, "Wks 1-5 & 7-11")
        XCTAssertEqual(kept["Statistics"]?.checkReason, .cycle)

        let built = ImportScheduleBuilder.set(from: read, kept: guarded.kept, setId: UUID(), documentId: UUID(),
                                              origin: ImportOrigin.share, requestTimezone: "Europe/London",
                                              importedAt: at("2026-10-02T12:00:00Z"))
        XCTAssertEqual(built.entries.first { $0.title == "Databases" }?.checkReason, .cycle, "unanchored cycle -> hedged")
        // "This is Week A" on Mon 28 Sep: the slots now pick the weeks.
        var anchored = built.set
        anchored.cycle?.anchorMonday = "2026-09-28"
        anchored.cycle?.anchorSlot = 0
        let r = ScheduleResolver(snapshot: ScheduleSnapshot(sets: [anchored], entries: [anchored.id: built.entries]), zone: london)
        let weekB = r.day(LocalDay(year: 2026, month: 10, day: 5)).map(\.title)
        let weekA = r.day(LocalDay(year: 2026, month: 10, day: 12)).map(\.title)
        XCTAssertEqual(weekB, ["Databases"])
        XCTAssertEqual(weekA, ["Algorithms"])
    }

    func testCycleAnchorLabelsBecomeIndexes() throws {
        let json = try XCTUnwrap(JSONValue.decode(Data(#"""
        {"document": {"quality": "ok"}, "schedule": {"label": "T", "kind": "classes",
         "cycle": {"length": 2, "labels": ["odd", "even"], "anchor_monday": "2026-09-28", "anchor_slot": "odd"},
         "entries": [{"weekday": 1, "start": "09:00", "end": "10:00", "title": "Lab", "cycle_slot": "even",
                      "time_printed": true, "agreement": "both"},
                     {"weekday": 2, "start": "09:00", "end": "10:00", "title": "Lab 2", "cycle_slot": 1,
                      "time_printed": true, "agreement": "both"}]}}
        """#.utf8)))
        let read = try XCTUnwrap(ImportResponseParser.parse(json)?.schedule)
        XCTAssertEqual(read.cycle?.anchorMonday, "2026-09-28")
        XCTAssertEqual(read.cycle?.anchorSlot, 0)
        XCTAssertEqual(read.entries.map(\.cycleSlot), [1, 1], "a label and an index both work")
        XCTAssertEqual(read.entries.map(\.serverCheck), [nil, nil])
    }

    // MARK: Wire contract (phone -> server)

    func testPhoneRequestMatchesTheValidatedFixture() throws {
        var s = set(label: "My\nCal", from: nil, to: "2027-01-25", coverage: [1, 3])
        s.kind = .classes
        let refs = ImportRequestBuilder.scheduleRefs([(set: s, titles: ["Lab\nGroup A", "  ", "Lab Group A"])])
        let context = ImportRequestContext(jobId: UUID(uuidString: "4F9C2E1A-7B3D-4C8E-9A10-2B3C4D5E6F70")!, origin: "share",
                                           timezone: "Europe/London", at: at("2026-10-05T08:00:00Z"), hintTimetable: false,
                                           notes: ["Seminar moved\nto Harland"])
        let parts = ImportRequestBuilder.batches([.textPart("Line one\r\nLine two \u{1F600}", title: nil)])
        XCTAssertEqual(parts.count, 1)
        let body = ImportRequestBuilder.body(parts: parts[0], context: context, scheduleWire: refs.wire)
        XCTAssertEqual(JSONValue.object(body), try fixture("m5-phone-import-request"))
        // Both dates are always sent (null when unknown): the server needs the exact key set.
        XCTAssertEqual(refs.wire[0]["valid_from"], .null)
    }

    func testTextIsCappedInCodePointsAndAtEightParts() {
        // CRLF folds to LF; the cap counts Unicode scalars (the server's len), never Swift Characters.
        let crlf = ImportRequestBuilder.batches([.textPart(String(repeating: "a\r\n", count: 25_000), title: nil)])
        let crlfText = crlf[0][0].text ?? ""
        XCTAssertFalse(crlfText.contains("\r"))
        XCTAssertEqual(crlfText.unicodeScalars.count, ImportRequestBuilder.maxTextChars)
        let thumbs = ImportRequestBuilder.batches([.textPart(String(repeating: "\u{1F44D}\u{1F3FD}", count: 30_000), title: nil)])
        XCTAssertLessThanOrEqual(thumbs[0][0].text?.unicodeScalars.count ?? 0, ImportRequestBuilder.maxTextChars)

        let nine = (1...9).map { ImportRequestPart.textPart("Part \($0) text", title: nil) }
        let batch = ImportRequestBuilder.batches(nine)
        XCTAssertEqual(batch.count, 1)
        XCTAssertEqual(batch[0].filter { $0.kind == .text }.count, ImportRequestBuilder.maxTextParts)
        XCTAssertTrue(batch[0].last?.text?.contains("Part 9 text") == true, "the overflow joins the 8th part")
        let total = batch[0].compactMap(\.text).reduce(0) { $0 + $1.unicodeScalars.count }
        XCTAssertLessThanOrEqual(total, ImportRequestBuilder.maxTextChars)
    }

    func testM4ServerDeviceScopeAnswerWaitsForTheUpdate() {
        XCTAssertTrue(MemoryImporter.routeMissing("device_scope"), "the live M4 server answers 403 device_scope")
        XCTAssertTrue(MemoryImporter.routeMissing("not_found"))
        XCTAssertFalse(MemoryImporter.routeMissing("invalid_request"))
        XCTAssertFalse(MemoryImporter.routeMissing("import_busy"))
    }

    // MARK: iCal

    private func ics(_ body: String, name: String? = nil) -> String {
        var lines = ["BEGIN:VCALENDAR", "VERSION:2.0"]
        if let name { lines.append("X-WR-CALNAME:" + name) }
        lines.append(body)
        lines.append("END:VCALENDAR")
        return lines.joined(separator: "\r\n")
    }

    func testICalNewlinesBecomeOneLine() throws {
        let text = ics("""
        BEGIN:VEVENT\r
        UID:1\r
        DTSTART;TZID=Europe/London:20261005T090000\r
        DTEND;TZID=Europe/London:20261005T100000\r
        SUMMARY:Lab\\nGroup A\r
        LOCATION:Room\\n1.12\r
        END:VEVENT
        """, name: "My\\nCal")
        let parsed = try XCTUnwrap(ICalParser.importSet(text: text, setId: UUID(), documentId: UUID(), origin: ImportOrigin.ical,
                                                        defaultTimezone: "Europe/London", importedAt: at("2026-10-01T12:00:00Z")))
        XCTAssertEqual(parsed.set.label, "My Cal")
        XCTAssertEqual(parsed.entries.first?.title, "Lab Group A")
        XCTAssertEqual(parsed.entries.first?.location, "Room 1.12")
        // And the request built from it passes the server's one-line rule.
        let refs = ImportRequestBuilder.scheduleRefs([(set: parsed.set, titles: parsed.entries.map(\.title))])
        XCTAssertEqual(refs.wire[0]["label"]?.stringValue, "My Cal")
        XCTAssertEqual(refs.wire[0]["titles"]?.arrayValue?.compactMap(\.stringValue), ["Lab Group A"])
    }

    func testUTCWeeklySeriesKeepsItsUTCTimeAcrossTheClockChange() throws {
        let text = ics("""
        BEGIN:VEVENT\r
        UID:utc\r
        DTSTART:20261005T090000Z\r
        DTEND:20261005T100000Z\r
        RRULE:FREQ=WEEKLY;COUNT=6\r
        SUMMARY:Standup\r
        END:VEVENT
        """)
        let parsed = try XCTUnwrap(ICalParser.importSet(text: text, setId: UUID(), documentId: UUID(), origin: ImportOrigin.ical,
                                                        defaultTimezone: "Europe/London", importedAt: at("2026-10-01T12:00:00Z")))
        let r = ScheduleResolver(snapshot: ScheduleSnapshot(sets: [parsed.set], entries: [parsed.set.id: parsed.entries]), zone: london)
        let before = r.day(LocalDay(year: 2026, month: 10, day: 19)).first
        let after = r.day(LocalDay(year: 2026, month: 10, day: 26)).first
        XCTAssertEqual(before?.start, at("2026-10-19T09:00:00Z"), "10:00 BST")
        XCTAssertEqual(after?.start, at("2026-10-26T09:00:00Z"), "09:00 GMT: the same UTC time after 25 Oct")
        XCTAssertEqual(parsed.set.validToSource, .ical, "COUNT is a real end")
    }

    func testOpenEndedRuleIsCappedNotIcal() throws {
        let text = ics("""
        BEGIN:VEVENT\r
        UID:open\r
        DTSTART;TZID=Europe/London:20261005T090000\r
        DTEND;TZID=Europe/London:20261005T100000\r
        RRULE:FREQ=WEEKLY\r
        SUMMARY:Choir\r
        END:VEVENT
        """)
        let importedAt = at("2026-10-01T12:00:00Z")
        let parsed = try XCTUnwrap(ICalParser.importSet(text: text, setId: UUID(), documentId: UUID(), origin: ImportOrigin.ical,
                                                        defaultTimezone: "Europe/London", importedAt: importedAt))
        XCTAssertEqual(parsed.set.validToSource, .cap)
        XCTAssertEqual(parsed.set.validTo, "2027-01-21", "import day + 16 weeks")
        let r = ScheduleResolver(snapshot: ScheduleSnapshot(sets: [parsed.set], entries: [parsed.set.id: parsed.entries]), zone: london)
        XCTAssertFalse(r.termOver(on: LocalDay(year: 2027, month: 1, day: 20)))
    }

    func testMidnightAndOvernightEndsAreKept() throws {
        let text = ics("""
        BEGIN:VEVENT\r
        UID:late\r
        DTSTART;TZID=Europe/London:20261007T220000\r
        DTEND;TZID=Europe/London:20261008T000000\r
        SUMMARY:Late session\r
        END:VEVENT\r
        BEGIN:VEVENT\r
        UID:night\r
        DTSTART;TZID=Europe/London:20261009T220000\r
        DTEND;TZID=Europe/London:20261010T020000\r
        SUMMARY:Night shift\r
        END:VEVENT
        """)
        let parsed = try XCTUnwrap(ICalParser.importSet(text: text, setId: UUID(), documentId: UUID(), origin: ImportOrigin.ical,
                                                        defaultTimezone: "Europe/London", importedAt: at("2026-10-01T12:00:00Z")))
        let ends = Dictionary(uniqueKeysWithValues: parsed.entries.map { ($0.title, $0.end) })
        XCTAssertEqual(ends["Late session"], "24:00")
        XCTAssertEqual(ends["Night shift"], "02:00")
        let r = ScheduleResolver(snapshot: ScheduleSnapshot(sets: [parsed.set], entries: [parsed.set.id: parsed.entries]), zone: london)
        let late = r.day(LocalDay(year: 2026, month: 10, day: 7))
        XCTAssertEqual(late.map(\.title), ["Late session"], "a 24:00 end is not dropped")
        XCTAssertEqual(late.first?.end, at("2026-10-07T23:00:00Z"))
        let night = r.day(LocalDay(year: 2026, month: 10, day: 9))
        XCTAssertEqual(night.first?.end, at("2026-10-10T01:00:00Z"), "an overnight shift ends the next morning")
        XCTAssertEqual(LocalDay(year: 2026, month: 10, day: 7).at("24:00", in: london), at("2026-10-07T23:00:00Z"))
    }

    // MARK: Resolver and tool

    func testRelinkedNoteResolvesAfterTheSetWasRewritten() {
        let noteId = UUID()
        var e = entry(4, "12:00", "13:00", "Discrete Mathematics Seminar", room: "N0.01")
        e.latestNoteId = noteId
        e.check = true
        e.checkReason = .note
        // The set row was rewritten after the note (the old relink bumped it): the stored link still resolves.
        var s = set(created: at("2026-10-01T09:00:00Z"))
        s.updatedAt = at("2026-10-06T12:00:00Z")
        let note = ScheduleNote(id: noteId, text: "My seminar moved to 1.12", createdAt: at("2026-10-05T18:00:00Z"))
        let r = ScheduleResolver(snapshot: ScheduleSnapshot(sets: [s], entries: [s.id: [e]]), notes: [note], zone: london)
        let o = r.day(LocalDay(year: 2026, month: 10, day: 8)).first
        XCTAssertEqual(o?.note?.room, "1.12")
        XCTAssertEqual(o?.timeHedged, false, "a room-only note is not a time hedge")
        XCTAssertEqual(o?.lensEvent(zone: london).hedged, false)
        // Its note forgotten: the hedge goes too.
        let gone = ScheduleResolver(snapshot: ScheduleSnapshot(sets: [s], entries: [s.id: [e]]), notes: [], zone: london)
        XCTAssertEqual(gone.day(LocalDay(year: 2026, month: 10, day: 8)).first?.hedged, false)
        let relinked = ScheduleNoteLink.link(entries: [e], setUpdatedAt: s.updatedAt, notes: [])
        XCTAssertNil(relinked[0].latestNoteId)
        XCTAssertFalse(relinked[0].check)
    }

    func testToolItemHedgeMatchesTheLensForARoomOnlyNote() {
        let o = ScheduleOccurrence(start: at("2026-10-08T11:00:00Z"), end: at("2026-10-08T12:00:00Z"), title: "Seminar",
                                   location: "N0.01", source: .timetable, hedged: true, checkReason: .note,
                                   note: ScheduleNoteValue(id: UUID(), room: "1.12", time: nil))
        XCTAssertEqual(ScheduleTool.itemJSON(o, zone: london)["hedged"]?.boolValue, false)
        var timed = o
        timed.note = ScheduleNoteValue(id: UUID(), room: nil, time: "13:00")
        XCTAssertEqual(ScheduleTool.itemJSON(timed, zone: london)["hedged"]?.boolValue, true)
    }

    func testHeroWakeTenMinutesAfterTheStart() {
        let start = at("2026-10-08T11:00:00Z")
        let o = ScheduleOccurrence(start: start, end: start.addingTimeInterval(3600), title: "Seminar", source: .timetable)
        let wakes = ScheduleResolver.wakeTimes([o], now: start.addingTimeInterval(-3600))
        XCTAssertTrue(wakes.contains(start.addingTimeInterval(600)), "the Now hero hands over at +10 min")
        let ev = LV2Event(title: "Seminar", start: start, end: start.addingTimeInterval(3600), source: .timetable)
        XCTAssertEqual(UpcomingPlan.nextWake([ev], now: start.addingTimeInterval(1)), start.addingTimeInterval(600))
    }

    func testNextClassSkipsCalendarEvents() {
        let s = set(coverage: [5])
        let lab = entry(5, "10:00", "12:00", "Machine Learning Lab", kind: "Lab")
        let dentist = ScheduleCalendarEvent(title: "Dentist", start: at("2026-10-08T15:30:00Z"), end: at("2026-10-08T16:00:00Z"))
        let input = ScheduleToolInput(snapshot: ScheduleSnapshot(sets: [s], entries: [s.id: [lab]]), calendar: [dentist], zone: london)
        let now = at("2026-10-08T14:00:00Z")   // Thu 15:00
        let classOut = ScheduleTool.run(ScheduleToolArgs(ask: .next, query: "class"), input: input, now: now)
        XCTAssertEqual(classOut.items.first?.title, "Machine Learning Lab")
        let lecture = ScheduleTool.run(ScheduleToolArgs(ask: .next, query: "next lecture"), input: input, now: now)
        XCTAssertEqual(lecture.items.first?.title, "Machine Learning Lab", "a kind word no entry carries: any class")
        let anything = ScheduleTool.run(ScheduleToolArgs(ask: .next), input: input, now: now)
        XCTAssertEqual(anything.items.first?.title, "Dentist", "without a class word the calendar still counts")
    }

    func testNextMondayOnAMondayIsAWeekAhead() {
        let monday = at("2026-10-05T09:00:00Z")
        guard case .success(let q) = ScheduleQueryParser.resolve(ScheduleToolArgs(ask: .day, day: "next Monday"), now: monday, zone: london)
        else { return XCTFail("resolved") }
        XCTAssertEqual(q.day, LocalDay(year: 2026, month: 10, day: 12))
        guard case .success(let plain) = ScheduleQueryParser.resolve(ScheduleToolArgs(ask: .day, day: "Monday"), now: monday, zone: london)
        else { return XCTFail("resolved") }
        XCTAssertEqual(plain.day, LocalDay(year: 2026, month: 10, day: 5))
        guard case .success(let free) = ScheduleQueryParser.resolve(ScheduleToolArgs(ask: .free, day: "next Monday", time: "9am"),
                                                                    now: at("2026-10-05T07:00:00Z"), zone: london)
        else { return XCTFail("resolved") }
        XCTAssertEqual(free.start, at("2026-10-12T08:00:00Z"))
    }

    func testOtherZoneShowsAZoneTag() {
        let s = set(coverage: [4])
        let e = entry(4, "09:00", "10:00", "Algorithms")
        let r = ScheduleResolver(snapshot: ScheduleSnapshot(sets: [s], entries: [s.id: [e]]), zone: paris)
        let o = r.day(LocalDay(year: 2026, month: 10, day: 8)).first
        XCTAssertEqual(o?.zoneTag(phone: paris), "UK")
        XCTAssertEqual(o?.lensEvent(zone: paris).zoneTag, "UK")
        XCTAssertEqual(o?.clockText(o!.start, phone: paris), "09:00 UK")
        XCTAssertNil(o?.zoneTag(phone: london))
        let line = ScheduleContextLine.line([o!], now: at("2026-10-08T06:00:00Z"), zone: paris)
        XCTAssertTrue(line?.contains("09:00-10:00 UK") == true, line ?? "nil")
    }

    // MARK: Merge

    func testLaterVersionHandsOverWithoutAGap() {
        let old = set(label: "Autumn timetable", from: "2026-09-28", to: "2026-12-11", coverage: [1, 3])
        let oldEntries = [entry(1, "09:00", "10:00", "Algorithms"), entry(3, "09:00", "10:00", "Databases")]
        let snapshot = ScheduleSnapshot(sets: [old], entries: [old.id: oldEntries])
        var v2 = set(label: "Autumn timetable", from: "2026-11-02", to: "2026-12-11")
        v2.weekdayCoverage = []
        let v2Entries = [entry(1, "10:00", "11:00", "Algorithms"), entry(3, "10:00", "11:00", "Databases"),
                         entry(5, "10:00", "11:00", "Statistics")]
        let result = ScheduleMerge.apply(ScheduleImport(set: v2, entries: v2Entries, replacesSetId: nil, weeklyPattern: true,
                                                        importedAt: at("2026-10-20T12:00:00Z"), joinSetId: nil), to: snapshot)
        let oldAfter = result.snapshot.sets.first { $0.id == old.id }
        XCTAssertEqual(oldAfter?.status, .active)
        XCTAssertEqual(oldAfter?.validTo, "2026-11-01")
        let r = ScheduleResolver(snapshot: result.snapshot, zone: london)
        XCTAssertEqual(r.day(LocalDay(year: 2026, month: 10, day: 21)).map(\.title), ["Databases"], "no gap before 2 Nov")
        XCTAssertEqual(r.day(LocalDay(year: 2026, month: 11, day: 4)).first?.start, at("2026-11-04T10:00:00Z"))
        XCTAssertEqual(r.day(LocalDay(year: 2026, month: 11, day: 4)).count, 1, "the old version ended")
    }

    // MARK: Vault

    func testRestoreRefusesToDropImportsOnAPhoneWithNoNotes() async throws {
        let server = FakeMemoryServer()
        let keys = FakeMemoryKeys()
        let phone1 = makeVault(keys: keys, server: server)
        await phone1.unlock()
        try await phone1.runMigration(MemoryMigrationPlan(), backup: .iCloudKeychain)
        _ = await phone1.save(fact("Bin day is Thursday"))
        await phone1.sync()

        // phone2 minted its own key before the synced copy arrived, then imported a timetable (no notes).
        let keys2 = FakeMemoryKeys(key: Data((0..<32).map { UInt8($0) }))
        let phone2 = makeVault(keys: keys2, server: server, defaults: UserDefaults(suiteName: suiteName + "-2"))
        defer { UserDefaults().removePersistentDomain(forName: suiteName + "-2") }
        await phone2.unlock()
        let doc = try phone2.commitDocument(document())
        keys2.synced = keys.synced
        do {
            _ = try await phone2.restoreFromBackup(recoveryKey: nil)
            XCTFail("the restore must not adopt the synced key over imports")
        } catch {}
        XCTAssertNotNil(phone2.document(id: doc.id), "the imported document survives")
        XCTAssertEqual(phone2.documentCount, 1)
    }

    func testFactsAndSetsNeverNameADeletedDocument() async throws {
        let vault = makeVault()
        await vault.unlock()
        let doc = try vault.commitDocument(document())
        try vault.deleteDocument(id: doc.id, alsoDerived: true)
        let refused = await vault.saveImported(fact("Locker code is 4471"), importOrigin: ImportOrigin.share, documentId: doc.id)
        XCTAssertEqual(refused, .refused(.failed))
        XCTAssertTrue(vault.records.isEmpty)
        XCTAssertThrowsError(try vault.saveSchedule(set(docs: [doc.id]), entries: [entry(1, "09:00", "10:00", "Algorithms")]))
        XCTAssertTrue(vault.scheduleSnapshot.sets.isEmpty)
        // A live document is fine.
        let live = try vault.commitDocument(document())
        XCTAssertNoThrow(try vault.saveSchedule(set(docs: [live.id]), entries: [entry(1, "09:00", "10:00", "Algorithms")]))
    }

    func testMultiDocumentFactGoesWithItsLastDocument() async throws {
        let vault = makeVault()
        await vault.unlock()
        let d1 = try vault.commitDocument(document())
        let d2 = try vault.commitDocument(document())
        guard case .saved(let shared, _) = await vault.saveImported(fact("Term starts on 28 September"), importOrigin: ImportOrigin.share,
                                                                    documentId: d1.id, linkedDocumentIds: [d1.id, d2.id]),
              case .saved(let own, _) = await vault.saveImported(fact("Locker code is 4471"), importOrigin: ImportOrigin.share,
                                                                 documentId: d1.id)
        else { return XCTFail("saved") }
        try vault.deleteDocument(id: d1.id, alsoDerived: true)
        XCTAssertNil(vault.record(id: own.id), "a fact only screenshot 1 grounds goes with it")
        XCTAssertEqual(vault.record(id: shared.id)?.documentId, d2.id, "a shared fact stays with screenshot 2")
        XCTAssertEqual(vault.importedFacts(documentId: d2.id).map(\.id), [shared.id])
        try vault.deleteDocument(id: d2.id, alsoDerived: true)
        XCTAssertNil(vault.record(id: shared.id))
    }

    func testFactOwnersAttributeByGroundingText() {
        let a = UUID(), b = UUID()
        let f = ImportReadFact(text: "Locker code is 4471", kind: "fact")
        XCTAssertEqual(MemoryImportGuards.factOwners(f, documents: [(a, "Gym locker code is 4471"), (b, "Room S2.01 on Monday")]), [a])
        XCTAssertEqual(MemoryImportGuards.factOwners(f, documents: [(a, "nothing"), (b, "nothing either")]), [])
    }

    func testRelinkDoesNotMakeTheSetNewerThanTheNote() async throws {
        let vault = makeVault()
        await vault.unlock()
        let doc = try vault.commitDocument(document())
        let s = set(docs: [doc.id])
        try vault.saveSchedule(s, entries: [entry(4, "12:00", "13:00", "Discrete Mathematics Seminar", room: "N0.01")])
        clock.now = clock.now.addingTimeInterval(3600)
        _ = await vault.save(fact("My seminar moved to 1.12"))
        clock.now = clock.now.addingTimeInterval(3600)
        vault.relinkScheduleNotes { entries, updatedAt, records in
            ScheduleNoteLink.link(entries: entries, setUpdatedAt: updatedAt,
                                  notes: records.map { ScheduleNote(id: $0.id, text: $0.maskedText, createdAt: $0.createdAt,
                                                                    autoLearned: $0.source == .autoLearned) })
        }
        let saved = try XCTUnwrap(vault.scheduleSnapshot.sets.first)
        let note = try XCTUnwrap(vault.records.first)
        XCTAssertLessThan(saved.updatedAt, note.createdAt, "a link-only write keeps the set's updatedAt")
        XCTAssertEqual(vault.scheduleSnapshot.entries[saved.id]?.first?.latestNoteId, note.id)
    }

    // MARK: Importer races (a read in flight)

    private final class Gate {
        var continuation: CheckedContinuation<JSONValue, Error>?
        var calls = 0
    }

    private static let readAnswer: JSONValue = JSONValue.decode(Data(#"""
    {"document": {"title": "Notes", "quality": "ok", "kind_guess": "timetable"},
     "facts": [{"text": "Gym locker code is 4471", "kind": "fact"}],
     "schedule": {"label": "Timetable", "kind": "classes", "valid_from": "2026-09-28", "valid_to": "2026-12-11",
                  "weekly_pattern": true,
                  "entries": [{"weekday": 1, "start": "09:00", "end": "10:00", "title": "Algorithms",
                               "time_printed": true, "agreement": "both"}]}}
    """#.utf8))!

    private func importer(vault: MemoryVault, gate: Gate, docsKey: (@MainActor () -> SymmetricKey?)? = nil) -> MemoryImporter {
        let importer = MemoryImporter()
        let docs = MemoryDocStore(directory: tempDir(), key: { [weak vault] in docsKey.map { $0() } ?? vault?.docsKey })
        var env = MemoryImporter.Environment(vault: vault, docs: docs, memoryPathIsVault: { true }, flagOn: { true })
        env.read = { _ in
            gate.calls += 1
            return try await withCheckedThrowingContinuation { gate.continuation = $0 }
        }
        importer.configure(env)
        vault.onWipe.append { [weak importer] in importer?.reset() }
        return importer
    }

    private func textJob(_ text: String) -> ImportJob {
        ImportJob(id: UUID(), origin: ImportOrigin.paste, createdAt: Date(), timezone: "Europe/London",
                  items: [ImportJobItem(kind: .text, uti: "public.plain-text", text: text)])
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    private func runInterrupted(_ interrupt: (MemoryVault, MemoryImporter, UUID) async throws -> Void) async throws
        -> (MemoryVault, MemoryImporter, UUID) {
        let vault = makeVault()
        await vault.unlock()
        let gate = Gate()
        let importer = importer(vault: vault, gate: gate)
        let accept = await importer.submit(textJob("Gym locker code is 4471. Monday 09:00-10:00 Algorithms"))
        guard case .accepted(let ids) = accept, let id = ids.first else { throw XCTSkip("not accepted: \(accept)") }
        await waitFor { gate.continuation != nil }
        XCTAssertNotNil(gate.continuation, "the read is in flight")
        try await interrupt(vault, importer, id)
        gate.continuation?.resume(returning: Self.readAnswer)
        gate.continuation = nil
        await waitFor { importer.isIdle }
        return (vault, importer, id)
    }

    func testUninterruptedReadSavesTheFactAndTheSet() async throws {
        let (vault, _, id) = try await runInterrupted { _, _, _ in }
        XCTAssertEqual(vault.records.map(\.text), ["Gym locker code is 4471"])
        XCTAssertEqual(vault.records.first?.documentId, id)
        XCTAssertEqual(vault.scheduleSnapshot.activeSets.count, 1)
    }

    func testUndoDuringTheReadWritesNothing() async throws {
        // The glasses card's Undo (vault delete, not through the importer).
        let (vault, _, _) = try await runInterrupted { vault, _, id in try vault.deleteDocument(id: id, alsoDerived: true) }
        XCTAssertTrue(vault.records.isEmpty)
        XCTAssertTrue(vault.scheduleSnapshot.sets.isEmpty)
        XCTAssertEqual(vault.documentCount, 0)
    }

    func testDeleteDuringTheReadWritesNothing() async throws {
        let (vault, importer, id) = try await runInterrupted { _, importer, id in
            XCTAssertTrue(importer.deleteDocument(documentId: id, alsoDerived: true))
        }
        XCTAssertTrue(vault.records.isEmpty)
        XCTAssertTrue(vault.scheduleSnapshot.sets.isEmpty)
        XCTAssertNil(importer.original(documentId: id))
    }

    func testForgetEverythingDuringTheReadWritesNothing() async throws {
        let (vault, importer, id) = try await runInterrupted { vault, _, _ in try await vault.forgetEverything() }
        XCTAssertEqual(vault.state, .ready, "the fresh vault is open again")
        XCTAssertTrue(vault.records.isEmpty)
        XCTAssertTrue(vault.scheduleSnapshot.sets.isEmpty)
        XCTAssertEqual(vault.documentCount, 0)
        XCTAssertNil(importer.original(documentId: id), "the decrypted original went with the wipe")
    }

    // MARK: Inbox durability

    func testAcceptedJobStaysInTheInboxUntilItsBytesAreHeld() {
        let id = UUID()
        XCTAssertEqual(InboxDrainRule.disposition(.accepted(documentIds: [id]), durable: false), .keep)
        XCTAssertEqual(InboxDrainRule.disposition(.accepted(documentIds: [id]), durable: true), .delete)
        XCTAssertEqual(InboxDrainRule.disposition(.rereading(documentId: id), durable: false), .keep)
        XCTAssertEqual(InboxDrainRule.disposition(.refused(.tooMany), durable: false), .delete)
        XCTAssertEqual(InboxDrainRule.disposition(.refused(.memoryOff), durable: true), .keep)
    }

    func testSubmitIsNotDurableWhenTheOriginalCouldNotBeStored() async throws {
        let vault = makeVault()
        await vault.unlock()
        let gate = Gate()
        var keyAvailable = false
        let importer = importer(vault: vault, gate: gate, docsKey: { keyAvailable ? SymmetricKey(size: .bits256) : nil })
        // No key for the originals: committed, but only in RAM.
        var docsKeyMissing = await importer.submitDetailed(textJob("Gym locker code is 4471"))
        if case .accepted = docsKeyMissing.accept {} else { XCTFail("accepted") }
        XCTAssertFalse(docsKeyMissing.durable)
        // Two items, the second unreadable: accepted for the first, but the job must stay.
        let twoItems = ImportJob(id: UUID(), origin: ImportOrigin.share, createdAt: Date(), timezone: "Europe/London",
                                 items: [ImportJobItem(kind: .text, uti: "public.plain-text", text: "Another note 1"),
                                         ImportJobItem(kind: .url, uti: "public.url")])
        keyAvailable = true
        docsKeyMissing = await importer.submitDetailed(twoItems)
        if case .accepted = docsKeyMissing.accept {} else { XCTFail("accepted") }
        XCTAssertFalse(docsKeyMissing.durable, "a failed item keeps the job")
        // Sharing the first again once the key is back: the re-read document takes the bytes as its original.
        let first = try XCTUnwrap(vault.documents.first { !$0.originalStored })
        _ = try vault.updateDocument(id: first.id) { $0.status = .failed }
        let again = await importer.submitDetailed(textJob("Gym locker code is 4471"))
        XCTAssertEqual(again.accept, .rereading(documentId: first.id))
        XCTAssertTrue(again.durable)
        XCTAssertEqual(vault.document(id: first.id)?.originalStored, true)
        gate.continuation?.resume(throwing: URLError(.notConnectedToInternet))
        gate.continuation = nil
    }

    func testDroppedShareLine() {
        XCTAssertNil(MemoryImportCopy.droppedLine(count: 0))
        XCTAssertEqual(MemoryImportCopy.droppedLine(count: 1), "1 shared item couldn\u{2019}t be opened \u{00B7} Share it again")
        XCTAssertEqual(MemoryImportCopy.droppedLine(count: 2), "2 shared items couldn\u{2019}t be opened \u{00B7} Share it again")
        XCTAssertEqual(InboxFormatError.fileTooLarge.line, InboxShareLine.fileTooLarge)
    }

    func testKeyIdIsStableAndWrittenIntoJobFiles() throws {
        let key = P256.KeyAgreement.PrivateKey()
        XCTAssertEqual(InboxFormat.keyId(key.publicKey), InboxFormat.keyId(key.publicKey))
        XCTAssertNotEqual(InboxFormat.keyId(key.publicKey), InboxFormat.keyId(P256.KeyAgreement.PrivateKey().publicKey))
        let container = tempDir()
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let writer = try InboxJobWriter(container: container, recipient: key.publicKey)
        try writer.addData(Data("hello".utf8), kind: "text", uti: "public.plain-text", name: nil)
        let dir = try writer.commit(timezone: "Europe/London", textTruncated: false)
        XCTAssertEqual(InboxOpener.jobKeyId(at: dir), InboxFormat.keyId(key.publicKey))
        // Too large for the app to open: refused before sealing.
        let big = try InboxJobWriter(container: container, recipient: key.publicKey)
        XCTAssertThrowsError(try big.addData(Data(count: InboxFormat.maxPDFBytes + 1), kind: "image", uti: "public.jpeg", name: nil)) {
            XCTAssertEqual($0 as? InboxFormatError, .fileTooLarge)
        }
        big.abandon()
    }

    // MARK: Off the record / memory off

    func testLookRememberRefusesOffTheRecordAndMemoryOff() {
        XCTAssertEqual(LookRemember.modeRefusal(offRecord: true, memoryRefusal: nil)?["line"]?.stringValue, LookRememberLine.offRecord)
        XCTAssertEqual(LookRemember.modeRefusal(offRecord: false, memoryRefusal: .memoryOff)?["line"]?.stringValue,
                       LookRememberLine.memoryOff)
        XCTAssertEqual(LookRemember.modeRefusal(offRecord: false, memoryRefusal: .memoryLocked)?["status"]?.stringValue, "failed")
        XCTAssertNil(LookRemember.modeRefusal(offRecord: false, memoryRefusal: nil))
    }

    func testScheduleToolReturnsNothingOffTheRecordOrWithMemoryOff() async {
        let e = MemoryConversation(vault: FakeMemoryVault())
        let host = FakeMemoryHost()
        e.host = host
        defer { withExtendedLifetime(host) {} }
        var asked = 0
        e.scheduleInput = { _ in
            asked += 1
            return ScheduleToolInput(snapshot: .empty, zone: TimeZone(identifier: "Europe/London")!)
        }
        e.settings.offRecord = true
        let off = await e.schedule(arguments: #"{"ask":"next"}"#)
        XCTAssertEqual(off["error"]?.stringValue, "off_record")
        e.settings.offRecord = false
        e.settings.memoryEnabled = false
        let disabled = await e.schedule(arguments: #"{"ask":"next"}"#)
        XCTAssertEqual(disabled["error"]?.stringValue, "memory_off")
        XCTAssertEqual(asked, 0, "no timetable, calendar or note data was read")
        XCTAssertNil(off["items"])
    }

    // MARK: Round-2 review fixes (2 Oct, 6 findings)

    private let newYork = TimeZone(identifier: "America/New_York")!
    private let tokyo = TimeZone(identifier: "Asia/Tokyo")!

    private func cardValue(_ card: LensContent) -> String? {
        if case .fact(let value, _, _, _) = card { return value }
        return nil
    }

    func testTimeNoteIsReadInTheTimetablesZone() {
        // Set London, phone New York, note "moved to 14:00": everywhere reads 14:00 UK, never 19:00.
        let o = ScheduleOccurrence(start: at("2026-10-08T10:00:00Z"), end: at("2026-10-08T11:00:00Z"), title: "Physics",
                                   source: .timetable, hedged: true, checkReason: .note,
                                   note: ScheduleNoteValue(id: UUID(), room: nil, time: "14:00"), zoneId: "Europe/London")
        let ev = o.lensEvent(zone: newYork)
        XCTAssertEqual(ev.start, at("2026-10-08T13:00:00Z"), "14:00 London")
        XCTAssertEqual(ev.zoneTag, "UK")
        let now = at("2026-10-08T12:00:00Z")
        XCTAssertEqual(cardValue(ScheduleTool.timeCard(o, label: nil, zone: newYork, now: now)), "14:00? UK")
        let line = ScheduleContextLine.line([o], now: at("2026-10-08T09:00:00Z"), zone: newYork) ?? "nil"
        XCTAssertTrue(line.contains("next 14:00-"), line)
        XCTAssertTrue(line.contains(" UK "), line)
        XCTAssertFalse(line.contains("19:00"), line)
        var c = LensV2Context()
        c.timeZone = newYork
        c.uses24HourClock = true
        XCTAssertEqual(c.eventClock(ev, hedged: ev.hedged), "14:00? UK")
        XCTAssertEqual(c.eventClock(ev), "14:00 UK")
    }

    func testZoneTaggedTimesTakeTheirWeekdayFromTheTimetablesZone() {
        // Phone London (winter), set Tokyo: Tuesday 08:00 JST is Monday 23:00 in London. Asked on Sunday.
        let o = ScheduleOccurrence(start: at("2026-11-16T23:00:00Z"), end: at("2026-11-17T00:00:00Z"), title: "Lecture",
                                   source: .timetable, zoneId: "Asia/Tokyo")
        XCTAssertEqual(o.zoneTag(phone: london), "JP")
        let sunday = at("2026-11-15T12:00:00Z")
        XCTAssertEqual(cardValue(ScheduleTool.timeCard(o, label: nil, zone: london, now: sunday)), "Tue 08:00 JP")
        let line = ScheduleContextLine.line([o], now: sunday, zone: london) ?? "nil"
        XCTAssertTrue(line.contains("Tue 08:00-09:00 JP"), line)
        if case .list(_, _, let items)? = ScheduleTool.listCard([o], topic: "Found", zone: london, withDay: true) {
            XCTAssertEqual(items.first?.hasPrefix("Tue 08:00 JP"), true, items.first ?? "")
        } else {
            XCTFail("list card")
        }
        // The same instant on a Tokyo phone: no tag, the phone's own day.
        XCTAssertEqual(o.shownZone(phone: tokyo).identifier, tokyo.identifier)
        XCTAssertEqual(o.shownZone(phone: london).identifier, "Asia/Tokyo")
    }

    func testImportedFactNeverReplacesTheWearersNoteAndUndoKeepsIt() async throws {
        // Control: these two texts conflict, and a change-worded save does hide the old note.
        let control = makeVault(defaults: UserDefaults(suiteName: suiteName + "-c"))
        defer { UserDefaults().removePersistentDomain(forName: suiteName + "-c") }
        await control.unlock()
        _ = await control.save(MemorySaveRequest(text: "Gym locker code is 4471", kindHint: .fact, source: .phoneTyped, surface: .phone))
        var change = fact("Gym locker code is 5582")
        change.signalsChange = true
        if case .saved(_, let replaced) = await control.save(change) {
            XCTAssertNotNil(replaced, "the control conflict replaces")
        } else {
            XCTFail("control saved")
        }

        let vault = makeVault()
        await vault.unlock()
        guard case .saved(let typed, _) = await vault.save(MemorySaveRequest(text: "Gym locker code is 4471", kindHint: .fact,
                                                                              source: .phoneTyped, surface: .phone))
        else { return XCTFail("typed note saved") }
        let gate = Gate()
        let importer = importer(vault: vault, gate: gate)
        guard case .accepted(let ids) = await importer.submit(textJob("Gym locker code is 5582")), let docId = ids.first
        else { return XCTFail("accepted") }
        await waitFor { gate.continuation != nil }
        let answer = JSONValue.decode(Data(#"""
        {"document": {"title": "Note", "quality": "ok", "kind_guess": "note"},
         "facts": [{"text": "Gym locker code is 5582", "kind": "fact", "replaces_text": "Gym locker code is 4471"}]}
        """#.utf8))!
        gate.continuation?.resume(returning: answer)
        gate.continuation = nil
        await waitFor { importer.isIdle }
        XCTAssertTrue(vault.records.contains { $0.id == typed.id }, "the typed note stays visible")
        XCTAssertTrue(vault.records.contains { $0.text == "Gym locker code is 5582" }, "the imported fact is saved beside it")
        // Document Undo, then the forget commit (as at the end of the Undo window or the next launch).
        try vault.deleteDocument(id: docId, alsoDerived: true)
        await vault.commitPendingForgets(undoWindow: 0)
        XCTAssertTrue(vault.records.contains { $0.id == typed.id }, "Undo never loses the wearer's note")
        XCTAssertFalse(vault.records.contains { $0.text == "Gym locker code is 5582" })
    }

    func testAlreadySavedDocumentWithoutItsOriginalTakesTheInboxBytes() async throws {
        let vault = makeVault()
        await vault.unlock()
        let gate = Gate()
        var keyAvailable = false
        let importer = importer(vault: vault, gate: gate, docsKey: { keyAvailable ? SymmetricKey(size: .bits256) : nil })
        let first = await importer.submitDetailed(textJob("Gym locker code is 4471. Monday 09:00-10:00 Algorithms"))
        guard case .accepted(let ids) = first.accept, let id = ids.first else { return XCTFail("accepted") }
        XCTAssertFalse(first.durable, "the original could not be stored")
        await waitFor { gate.continuation != nil }
        gate.continuation?.resume(returning: Self.readAnswer)
        gate.continuation = nil
        await waitFor { importer.isIdle }
        XCTAssertEqual(vault.document(id: id)?.status, .done)
        XCTAssertEqual(vault.document(id: id)?.originalStored, false)
        // The next drain, key still missing: already saved, but the job must stay in the inbox.
        let stillMissing = await importer.submitDetailed(textJob("Gym locker code is 4471. Monday 09:00-10:00 Algorithms"))
        XCTAssertEqual(stillMissing.accept, .alreadySaved(documentId: id))
        XCTAssertFalse(stillMissing.durable)
        XCTAssertEqual(InboxDrainRule.disposition(stillMissing.accept, durable: stillMissing.durable), .keep)
        // Key back: the done document takes the inbox's bytes as its original; only then may the job go.
        keyAvailable = true
        let stored = await importer.submitDetailed(textJob("Gym locker code is 4471. Monday 09:00-10:00 Algorithms"))
        XCTAssertEqual(stored.accept, .alreadySaved(documentId: id))
        XCTAssertTrue(stored.durable)
        XCTAssertEqual(vault.document(id: id)?.originalStored, true)
        XCTAssertEqual(gate.calls, 1, "nothing was read again")
    }

    func testFlagOffStopsQueuedReads() async throws {
        let vault = makeVault()
        await vault.unlock()
        let gate = Gate()
        var flag = true
        let importer = MemoryImporter()
        let docs = MemoryDocStore(directory: tempDir(), key: { [weak vault] in vault?.docsKey })
        var env = MemoryImporter.Environment(vault: vault, docs: docs, memoryPathIsVault: { true }, flagOn: { flag })
        env.read = { _ in
            gate.calls += 1
            return try await withCheckedThrowingContinuation { gate.continuation = $0 }
        }
        importer.configure(env)
        guard case .accepted(let ids) = await importer.submit(textJob("Gym locker code is 4471. Monday 09:00-10:00 Algorithms")),
              let id = ids.first else { return XCTFail("accepted") }
        await waitFor { gate.continuation != nil }
        // The flag goes off while the read is in flight: its answer writes nothing.
        flag = false
        gate.continuation?.resume(returning: Self.readAnswer)
        gate.continuation = nil
        await waitFor { importer.isIdle }
        XCTAssertTrue(vault.records.isEmpty)
        XCTAssertTrue(vault.scheduleSnapshot.sets.isEmpty)
        XCTAssertEqual(vault.document(id: id)?.status, .reading, "the document waits")
        // Resume with the flag off: nothing is uploaded.
        _ = try vault.updateDocument(id: id) { $0.attempts = 0 }
        importer.resume()
        await waitFor { importer.isIdle }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(gate.calls, 1, "no upload with the flag off")
        // Flag back on: the queued document is read.
        flag = true
        importer.resume()
        await waitFor { gate.continuation != nil }
        XCTAssertEqual(gate.calls, 2)
        gate.continuation?.resume(returning: Self.readAnswer)
        gate.continuation = nil
        await waitFor { importer.isIdle }
        XCTAssertEqual(vault.records.map(\.text), ["Gym locker code is 4471"])
    }

    func testLookRememberRechecksBeforeTheCommit() async {
        var commits = 0
        let refused = await LookRemember.run(capture: { Data("jpeg".utf8) },
                                             recheck: { LookRemember.failedOutput(LookRememberLine.offRecord) },
                                             commit: { _ in commits += 1; return .accepted(documentIds: [UUID()]) })
        XCTAssertEqual(refused.output["line"]?.stringValue, LookRememberLine.offRecord)
        XCTAssertEqual(refused.accept, .refused(.memoryOff))
        XCTAssertEqual(commits, 0, "off the record during the capture: nothing is committed")
        let saved = await LookRemember.run(capture: { Data("jpeg".utf8) }, recheck: { nil },
                                           commit: { _ in commits += 1; return .accepted(documentIds: [UUID()]) })
        XCTAssertEqual(saved.output["status"]?.stringValue, "saved")
        XCTAssertEqual(commits, 1)
    }
}
