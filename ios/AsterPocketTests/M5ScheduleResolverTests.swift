// Patch M5 P3 (docs/memory-import-m5/BUILD_PLAN.md, owner R): T1 (resolver replays every scenario of
// `fixtures/scenarios.json` from `fixtures/reference_resolver.py`, instants included), T2 (weeks normalisation), T3 (DST),
// T7 (week-only override). Fixture: Fixtures/m5-scenarios.json, a byte copy of
// docs/memory-import-m5/fixtures/scenarios.json (the live docs copy is preferred when the test can read it, so the replay
// follows P6's reference). Every fixture is synthetic. Nothing here is hardware-verified.

import XCTest

/// Loads `scenarios.json` and turns its JSON into the resolver's inputs (shared by the P3 test files).
enum M5Scenarios {
    static func data() throws -> Data {
        let here = URL(fileURLWithPath: #filePath)
        let docs = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/memory-import-m5/fixtures/scenarios.json")
        if let d = try? Data(contentsOf: docs) { return d }
        let url = try XCTUnwrap(Bundle(for: M5ScheduleResolverTests.self).url(forResource: "m5-scenarios", withExtension: "json"))
        return try Data(contentsOf: url)
    }

    static func root() throws -> JSONValue { try XCTUnwrap(JSONValue.decode(try data())) }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// `set_library[name]` -> (set, entries).
    static func set(_ name: String, in root: JSONValue) throws -> (ScheduleSet, [ScheduleEntry]) {
        let item = try XCTUnwrap(root["set_library"]?[name], name)
        let set = try decoder().decode(ScheduleSet.self, from: try XCTUnwrap(item["set"]).encodedData())
        let entries = try decoder().decode([ScheduleEntry].self, from: try XCTUnwrap(item["entries"]).encodedData())
        return (set, entries)
    }

    static func snapshot(_ names: [String], in root: JSONValue) throws -> ScheduleSnapshot {
        var snap = ScheduleSnapshot()
        for n in names {
            let (s, e) = try set(n, in: root)
            snap.sets.append(s)
            snap.entries[s.id] = e
        }
        return snap
    }

    static func instant(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    static func calendar(_ v: JSONValue?) -> [ScheduleCalendarEvent] {
        (v?.arrayValue ?? []).compactMap { c in
            guard let title = c["title"]?.stringValue, let s = instant(c["start"]?.stringValue), let e = instant(c["end"]?.stringValue)
            else { return nil }
            return ScheduleCalendarEvent(title: title, start: s, end: e, location: c["location"]?.stringValue,
                                         allDay: c["allDay"]?.boolValue == true)
        }
    }

    static func notes(_ v: JSONValue?) -> [ScheduleNote] {
        (v?.arrayValue ?? []).compactMap { n in
            guard let id = n["id"]?.stringValue.flatMap(UUID.init(uuidString:)), let text = n["text"]?.stringValue,
                  let at = instant(n["createdAt"]?.stringValue) else { return nil }
            return ScheduleNote(id: id, text: text, createdAt: at, autoLearned: n["source"]?.stringValue == "autoLearned")
        }
    }

    static let london = TimeZone(identifier: "Europe/London")!

    static func resolver(for scenario: JSONValue, root: JSONValue) throws -> ScheduleResolver {
        let names = (scenario["sets"]?.arrayValue ?? []).compactMap(\.stringValue)
        let snap = try snapshot(names, in: root)
        let zone = scenario["question"]?["timezone"]?.stringValue.flatMap(TimeZone.init(identifier:))
            ?? snap.activeSets.first.flatMap { TimeZone(identifier: $0.timezone) } ?? london
        return ScheduleResolver(snapshot: snap, calendar: calendar(scenario["calendar"]), notes: notes(scenario["notes"]), zone: zone)
    }

    // MARK: Comparison

    static func reasonName(_ r: CheckReason?) -> String? { r?.rawValue }

    /// Compare one occurrence with the reference's `_fmt` dict (instants, not strings).
    static func assertOccurrence(_ o: ScheduleOccurrence?, _ e: JSONValue?, _ ctx: String,
                                 file: StaticString = #filePath, line: UInt = #line) {
        guard let e, e != .null else { return XCTAssertNil(o, ctx, file: file, line: line) }
        guard let o else { return XCTFail("\(ctx): missing \(e["title"]?.stringValue ?? "")", file: file, line: line) }
        XCTAssertEqual(o.start, instant(e["start"]?.stringValue), "\(ctx) start \(o.title)", file: file, line: line)
        XCTAssertEqual(o.end, instant(e["end"]?.stringValue), "\(ctx) end \(o.title)", file: file, line: line)
        XCTAssertEqual(o.title, e["title"]?.stringValue, ctx, file: file, line: line)
        XCTAssertEqual(o.location, e["location"]?.stringValue, "\(ctx) location", file: file, line: line)
        XCTAssertEqual(o.source.rawValue, e["source"]?.stringValue, "\(ctx) source", file: file, line: line)
        XCTAssertEqual(o.hedged, e["hedged"]?.boolValue, "\(ctx) hedged \(o.title)", file: file, line: line)
        if let short = e["short_title"] { XCTAssertEqual(o.shortTitle, short.stringValue, "\(ctx) short", file: file, line: line) }
        if let reason = e["reason"] { XCTAssertEqual(reasonName(o.checkReason), reason.stringValue, "\(ctx) reason \(o.title)", file: file, line: line) }
        if let inCal = e["in_calendar"]?.boolValue { XCTAssertEqual(o.inCalendar, inCal, "\(ctx) in_calendar", file: file, line: line) }
        if let allDay = e["all_day"]?.boolValue { XCTAssertEqual(o.allDay, allDay, "\(ctx) all_day", file: file, line: line) }
        assertNote(o.note, e["note"], ctx, file: file, line: line)
    }

    static func assertNote(_ n: ScheduleNoteValue?, _ e: JSONValue?, _ ctx: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let e, e != .null else { return XCTAssertNil(n, "\(ctx) note", file: file, line: line) }
        XCTAssertEqual(n?.room, e["room"]?.stringValue, "\(ctx) note room", file: file, line: line)
        XCTAssertEqual(n?.time, e["time"]?.stringValue, "\(ctx) note time", file: file, line: line)
        if let id = e["id"]?.stringValue { XCTAssertEqual(n?.id?.uuidString.lowercased(), id, "\(ctx) note id", file: file, line: line) }
    }

    static func assertList(_ got: [ScheduleOccurrence], _ e: JSONValue?, _ ctx: String, file: StaticString = #filePath, line: UInt = #line) {
        let want = e?.arrayValue ?? []
        XCTAssertEqual(got.count, want.count, "\(ctx) count: \(got.map(\.title)) vs \(want.compactMap { $0["title"]?.stringValue })",
                       file: file, line: line)
        for (i, w) in want.enumerated() where i < got.count { assertOccurrence(got[i], w, "\(ctx)[\(i)]", file: file, line: line) }
    }
}

final class M5ScheduleResolverTests: XCTestCase {
    private let london = M5Scenarios.london

    // MARK: T1: every scenario of the reference

    func testReplaysEveryReferenceScenario() throws {
        let root = try M5Scenarios.root()
        let scenarios = try XCTUnwrap(root["scenarios"]?.arrayValue)
        XCTAssertGreaterThanOrEqual(scenarios.count, 20, "S1-S20 at least")
        var kinds = Set<String>()
        for s in scenarios {
            let id = s["id"]?.stringValue ?? "?"
            let q = try XCTUnwrap(s["question"])
            let kind = try XCTUnwrap(q["kind"]?.stringValue)
            kinds.insert(kind)
            let r = try M5Scenarios.resolver(for: s, root: root)
            let e = try XCTUnwrap(s["expected"])
            let now = M5Scenarios.instant(q["now"]?.stringValue ?? q["start"]?.stringValue)
            switch kind {
            case "next":
                let a = r.next(try XCTUnwrap(now), classesOnly: q["filter"]?.stringValue == "class", query: q["query"]?.stringValue)
                M5Scenarios.assertOccurrence(a.next, e["next"], id)
                XCTAssertEqual(a.termOver, e["term_over"]?.boolValue, "\(id) term_over")
            case "now":
                let a = r.now(try XCTUnwrap(now))
                M5Scenarios.assertList(a.now, e["now"], id)
                M5Scenarios.assertOccurrence(a.next, e["next"], "\(id) next")
            case "day":
                let day = try XCTUnwrap(LocalDay(iso: q["date"]?.stringValue))
                M5Scenarios.assertList(r.day(day), e["items"], id)
            case "week":
                let day = try XCTUnwrap(LocalDay(iso: q["date"]?.stringValue))
                XCTAssertEqual(day.monday.iso, e["week_of"]?.stringValue, id)
                M5Scenarios.assertList(r.week(of: day), e["items"], id)
            case "find":
                M5Scenarios.assertList(r.find(q["query"]?.stringValue, now: try XCTUnwrap(now)), e["items"], id)
            case "free":
                let start = try XCTUnwrap(M5Scenarios.instant(q["start"]?.stringValue))
                let a = r.free(start, minutes: q["minutes"]?.intValue ?? 60)
                XCTAssertEqual(a.free, e["free"]?.boolValue, id)
                M5Scenarios.assertList(a.conflicts, e["conflicts"], id)
                XCTAssertEqual(a.freeFrom, e["free_from"]?.stringValue, "\(id) free_from")
                XCTAssertEqual(a.freeUntil, e["free_until"]?.stringValue, "\(id) free_until")
            case "dashboard":
                let d = r.dashboard(try XCTUnwrap(now))
                XCTAssertEqual(d.label, e["label"]?.stringValue, "\(id) label")
                M5Scenarios.assertOccurrence(d.hero, e["hero"], "\(id) hero")
                XCTAssertEqual(d.running?.title, e["running"]?["title"]?.stringValue, "\(id) running")
                XCTAssertEqual(d.running?.until, e["running"]?["until"]?.stringValue, "\(id) running until")
                M5Scenarios.assertList(d.events, e["events"], "\(id) events")
                let sum = e["day_summary"]
                XCTAssertEqual(d.summary?.count, sum?["count"]?.intValue, "\(id) summary count")
                XCTAssertEqual(d.summary?.ends, sum?["ends"]?.stringValue, "\(id) summary ends")
                XCTAssertEqual(d.summary?.free, sum?["free"]?.arrayValue?.compactMap(\.stringValue), "\(id) summary free")
            case "tool":
                M5ScheduleToolTests.assertTool(s, root: root, r: r)
            default:
                XCTFail("\(id): unknown kind \(kind)")
            }
            if kind != "tool", kind != "dashboard", let want = e["no_end_date"]?.boolValue, let now {
                XCTAssertEqual(r.noEndDate(on: LocalDay.of(now, in: r.zone)), want, "\(id) no_end_date")
            }
        }
        XCTAssertTrue(kinds.isSuperset(of: ["next", "now", "day", "free", "dashboard", "tool"]), "\(kinds)")
    }

    func testBundledFixtureMatchesTheDocsCopyWhenReadable() throws {
        let here = URL(fileURLWithPath: #filePath)
        let docs = here.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/memory-import-m5/fixtures/scenarios.json")
        guard let live = try? Data(contentsOf: docs) else { throw XCTSkip("docs copy not readable from the simulator") }
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "m5-scenarios", withExtension: "json"))
        // The replay above reads the docs copy when it can; a stale bundled copy is reported, not failed (P6 may still
        // be regenerating the reference while this runs). Re-copy it at integration.
        guard try Data(contentsOf: url) == live else {
            throw XCTSkip("Fixtures/m5-scenarios.json differs from fixtures/scenarios.json: re-copy it")
        }
    }

    // MARK: T2: weeks normalisation

    func testWeeksNormalisation() {
        XCTAssertEqual(ScheduleWeeks.normalise("1-5, 7-11"), .ranges([1...5, 7...11]))
        XCTAssertEqual(ScheduleWeeks.normalise("Wks 1\u{2013}5,7\u{2013}11"), .ranges([1...5, 7...11]))
        XCTAssertEqual(ScheduleWeeks.normalise("Weeks 2 - 11"), .ranges([2...11]))
        XCTAssertEqual(ScheduleWeeks.normalise("Wk 9"), .ranges([9...9]))
        XCTAssertEqual(ScheduleWeeks.normalise("odd"), .cycle(slot: 0))
        XCTAssertEqual(ScheduleWeeks.normalise("even"), .cycle(slot: 1))
        XCTAssertEqual(ScheduleWeeks.normalise("29/9-27/10, 10/11-8/12", year: 2026),
                       .dateRanges([DateRange(from: "2026-09-29", to: "2026-10-27"), DateRange(from: "2026-11-10", to: "2026-12-08")]))
        // A range that runs into the new year.
        XCTAssertEqual(ScheduleWeeks.normalise("30/11-11/12, 4/1-29/1", year: 2026),
                       .dateRanges([DateRange(from: "2026-11-30", to: "2026-12-11"), DateRange(from: "2027-01-04", to: "2027-01-29")]))
        XCTAssertEqual(ScheduleWeeks.normalise(nil), .every)
        XCTAssertEqual(ScheduleWeeks.normalise(""), .every)
        for malformed in ["most weeks", "1-", "5-2", "weeks 1 to 5", "29/9-27/10", "0"] {
            let year: Int? = malformed.contains("/") ? nil : 2026
            XCTAssertEqual(ScheduleWeeks.normalise(malformed, year: year), .unknown, malformed)
        }
    }

    // MARK: T3: DST

    func testDSTKeepsWallTimesAndShiftsInstants() throws {
        let root = try M5Scenarios.root()
        let snap = try M5Scenarios.snapshot(["v1"], in: root)
        let r = ScheduleResolver(snapshot: snap, zone: london)
        // Monday 19 Oct (BST) and Monday 26 Oct (GMT, the day after the change): both 09:00 local.
        let before = try XCTUnwrap(r.day(LocalDay(year: 2026, month: 10, day: 19)).first)
        let after = try XCTUnwrap(r.day(LocalDay(year: 2026, month: 10, day: 26)).first)
        XCTAssertEqual(ScheduleClock.hhmm(before.start, in: london), "09:00")
        XCTAssertEqual(ScheduleClock.hhmm(after.start, in: london), "09:00")
        XCTAssertEqual(after.start.timeIntervalSince(before.start), 7 * 86_400 + 3600, "the instant moves by one hour")
        // 29 Mar 2027: the spring change. A weekly entry keeps 09:00 local on both sides.
        var set = snap.sets[0]
        set.validTo = "2027-04-30"
        var entry = try XCTUnwrap(snap.entries[set.id]?.first)
        entry.weeks = nil
        let spring = ScheduleResolver(snapshot: ScheduleSnapshot(sets: [set], entries: [set.id: [entry]]), zone: london)
        let mar22 = try XCTUnwrap(spring.day(LocalDay(year: 2027, month: 3, day: 22)).first)
        let mar29 = try XCTUnwrap(spring.day(LocalDay(year: 2027, month: 3, day: 29)).first)
        XCTAssertEqual(ScheduleClock.hhmm(mar22.start, in: london), "09:00")
        XCTAssertEqual(ScheduleClock.hhmm(mar29.start, in: london), "09:00")
        XCTAssertEqual(mar29.start.timeIntervalSince(mar22.start), 7 * 86_400 - 3600)
    }

    func testLocalDayArithmeticAndFloorDivision() {
        let d = LocalDay(year: 2026, month: 10, day: 8)
        XCTAssertEqual(d.isoWeekday, 4)
        XCTAssertEqual(d.monday.iso, "2026-10-05")
        XCTAssertEqual(d.adding(days: 30).iso, "2026-11-07")
        XCTAssertEqual(LocalDay(julian: d.julian).iso, d.iso)
        XCTAssertEqual(LocalDay(year: 2028, month: 2, day: 29).adding(days: 1).iso, "2028-03-01")
        XCTAssertNil(LocalDay(iso: "2026-02-30"))
        XCTAssertEqual(scheduleFloorDiv(-1, 7), -1)
        XCTAssertEqual(scheduleFloorDiv(-7, 7), -1)
        XCTAssertEqual(scheduleFloorDiv(-8, 7), -2)
        XCTAssertEqual(scheduleFloorDiv(13, 7), 1)
    }

    // MARK: T7: week-only override

    func testWeekOnlyOverrideAppliesOnlyInsideItsRange() throws {
        let root = try M5Scenarios.root()
        let (regular, entries) = try M5Scenarios.set("v1", in: root)
        // "Week 3 changes": Friday's Machine Learning Lab moves to 15:00 in another room, 12-16 Oct only.
        let lab = try XCTUnwrap(entries.first { $0.title == "Machine Learning Lab" })
        let moved = ScheduleEntry(id: UUID(), weekday: 5, start: "15:00", end: "16:00", title: lab.title, kind: lab.kind,
                              location: "Quay Building 3.02", timePrinted: true, check: false, agreement: .both)
        let override = ScheduleSet(id: UUID(), label: "Week 3 changes", kind: .classes, timezone: "Europe/London",
                                   validFrom: "2026-10-12", validTo: "2026-10-16", validToSource: .printed, anchored: false,
                                   importOrigin: ImportOrigin.share, status: .active, createdAt: Date(), updatedAt: Date())
        XCTAssertTrue(ScheduleResolver.isOverride(override))
        XCTAssertFalse(ScheduleResolver.isOverride(regular))
        let r = ScheduleResolver(snapshot: ScheduleSnapshot(sets: [regular, override], entries: [regular.id: entries, override.id: [moved]]),
                                 zone: london)
        let inside = r.day(LocalDay(year: 2026, month: 10, day: 16)).filter { $0.title == lab.title }
        XCTAssertEqual(inside.count, 1)
        XCTAssertEqual(ScheduleClock.hhmm(try XCTUnwrap(inside.first).start, in: london), "15:00")
        XCTAssertEqual(inside.first?.location, "Quay Building 3.02")
        let outside = r.day(LocalDay(year: 2026, month: 10, day: 23)).filter { $0.title == lab.title }
        XCTAssertEqual(outside.count, 1)
        XCTAssertEqual(ScheduleClock.hhmm(try XCTUnwrap(outside.first).start, in: london), "10:00", "the regular set rules outside")
        // Other Friday classes are untouched inside the range (Ethics runs weeks 1-5; 16 Oct is week 3).
        XCTAssertTrue(r.day(LocalDay(year: 2026, month: 10, day: 16)).contains { $0.title == "Ethics in Computing" })
    }

    // MARK: Calendar merge and ranking

    func testCalendarDuplicateFoldsAndWeekdayRankingPutsTheTimetableFirst() throws {
        let root = try M5Scenarios.root()
        let snap = try M5Scenarios.snapshot(["v1"], in: root)
        let at = { (s: String) in M5Scenarios.instant(s)! }
        let cal = [
            ScheduleCalendarEvent(title: "Discrete Mathematics Seminar", start: at("2026-10-08T12:03:00+01:00"),
                                  end: at("2026-10-08T13:00:00+01:00")),
            ScheduleCalendarEvent(title: "Call Mum", start: at("2026-10-08T15:00:00+01:00"), end: at("2026-10-08T15:20:00+01:00")),
            ScheduleCalendarEvent(title: "Open day", start: at("2026-10-08T00:00:00+01:00"), end: at("2026-10-09T00:00:00+01:00"),
                                  allDay: true),
        ]
        let r = ScheduleResolver(snapshot: snap, calendar: cal, zone: london)
        let day = r.day(LocalDay(year: 2026, month: 10, day: 8))
        XCTAssertEqual(day.map(\.title), ["Open day", "Discrete Mathematics Seminar", "Software Engineering Group Project", "Call Mum"])
        XCTAssertTrue(day[1].inCalendar)
        XCTAssertEqual(r.next(at("2026-10-08T00:30:00+01:00")).next?.title, "Discrete Mathematics Seminar", "all-day never next")
    }
}
