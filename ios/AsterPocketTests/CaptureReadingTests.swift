// Wave 2 capture (C4): reading the photo (docs/wave2/capture-design.md §4.1-§4.3 and §10.4, with its Critique M10, M16
// and m20 and the build plan's corrections): the two request bodies, the capture-route parser, the live import route's
// mapping (dated entries, the readers' disagreement as one hedged event, plan facts date-only, a single weekday entry as
// the next occurrence, a weekly grid as a timetable) and the route choice without a probe. Synthetic fixtures only.
// Nothing here is hardware-verified or calls a server.

import XCTest

final class CaptureReadingTests: XCTestCase {
    private let zone = TimeZone(identifier: "Europe/London")!
    /// Sat 24 Oct 2026 14:02 BST.
    private var now: Date { LocalDay(year: 2026, month: 10, day: 24).at(hour: 14, minute: 2, in: zone) }
    private let job = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
    /// A synthetic base64 string (never decoded).
    private let image = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8U"

    private func json(_ text: String) -> JSONValue {
        guard let value = JSONValue.decode(Data(text.utf8)) else {
            XCTFail("fixture is not JSON")
            return .null
        }
        return value
    }

    private func day(_ y: Int, _ m: Int, _ d: Int) -> LocalDay { LocalDay(year: y, month: m, day: d) }

    // MARK: Request bodies

    func testRequestBodies() {
        // The live import route: exactly M5's body, origin glasses, nothing from memory.
        let importBody = CaptureRequestBuilder.importBody(imageBase64: image, jobId: job, timezone: "Europe/London", at: now)
        let m5 = ImportRequestBuilder.body(
            parts: [.image(base64: image)],
            context: ImportRequestContext(jobId: job, origin: ImportOrigin.glasses, timezone: "Europe/London", at: now,
                                          hintTimetable: false),
            scheduleWire: [])
        XCTAssertEqual(importBody, m5)
        XCTAssertEqual(Set(importBody.keys), ["job", "origin", "timezone", "at", "parts", "hint", "notes", "schedules"])
        XCTAssertEqual(importBody["origin"], "glasses")
        XCTAssertEqual(importBody["hint"], .null)
        XCTAssertEqual(importBody["notes"], .array([]))
        XCTAssertEqual(importBody["schedules"], .array([]))
        XCTAssertEqual(importBody["parts"], .array([["type": "image", "mime": "image/jpeg", "data": .string(image)]]))
        XCTAssertEqual(importBody["job"], .string(job.uuidString.lowercased()))
        XCTAssertEqual(importBody["timezone"], "Europe/London")
        XCTAssertEqual(importBody["at"], "2026-10-24T14:02:00+01:00")
        // The capture route (after the deploy): its exact allowlist.
        let capture = CaptureRequestBuilder.captureBody(imageBase64: image, jobId: job, timezone: "Europe/London", at: now,
                                                        want: .reminder)
        XCTAssertEqual(Set(capture.keys), ["job", "timezone", "at", "want", "image"])
        XCTAssertEqual(capture["job"], .string(job.uuidString.lowercased()))
        XCTAssertEqual(capture["timezone"], "Europe/London")
        XCTAssertEqual(capture["at"], "2026-10-24T14:02:00+01:00")
        XCTAssertEqual(capture["want"], "reminder")
        XCTAssertEqual(capture["image"], ["mime": "image/jpeg", "data": .string(image)])
        let png = CaptureRequestBuilder.captureBody(imageBase64: image, mime: "image/png", jobId: job,
                                                    timezone: "Europe/London", at: now, want: .calendar)
        XCTAssertEqual(png["want"], "calendar")
        XCTAssertEqual(png["image"]?["mime"], "image/png")
        // Never a probe body (Critique M16).
        XCTAssertNil(capture["probe"])
    }

    // MARK: The capture route's answer (design §4.3)

    private let designResponse = """
    {"document": {"kind": "poster", "quality": "ok"},
     "events": [{"title": "Northbridge Hackathon", "kind": "event",
                 "date": {"y": null, "m": 10, "d": 31, "wd": 6, "rel": null}, "iso": "2026-10-31",
                 "start": "10:00", "end": "18:00", "all_day": false, "place": "Shoreditch Town Hall",
                 "evidence": "SAT 31 OCT · 10AM–6PM", "confidence": "high"}],
     "more": 0, "reader": {"model": "gemini-3.8-flash", "ms": 2140}}
    """

    private func item(_ changes: [String: JSONValue] = [:], date: [String: JSONValue] = [:]) -> JSONValue {
        var printed: [String: JSONValue] = ["y": nil, "m": 11, "d": 3, "wd": nil, "rel": nil]
        for (key, value) in date { printed[key] = value }
        var object: [String: JSONValue] = [
            "title": "Robotics talk", "kind": "event", "date": .object(printed), "iso": nil, "start": "19:00",
            "end": "20:30", "all_day": false, "place": nil, "evidence": nil, "confidence": "high",
        ]
        for (key, value) in changes { object[key] = value }
        return .object(object)
    }

    private func response(_ events: [JSONValue], quality: JSONValue = "ok", kind: JSONValue = "flyer",
                          more: JSONValue = 0) -> JSONValue {
        ["document": ["kind": kind, "quality": quality], "events": .array(events), "more": more,
         "reader": ["model": "gemini-3.8-flash", "ms": 1800]]
    }

    func testCaptureResponseParse() {
        guard let read = CaptureResponseParser.parse(json(designResponse)) else { return XCTFail("the design's answer") }
        XCTAssertEqual(read.route, .capture)
        XCTAssertEqual(read.quality, "ok")
        XCTAssertEqual(read.docKind, "poster")
        XCTAssertEqual(read.more, 0)
        XCTAssertEqual(read.readerModel, "gemini-3.8-flash")
        XCTAssertEqual(read.readerMs, 2140)
        XCTAssertNil(read.problem)
        XCTAssertEqual(read.events, [CaptureRawEvent(
            title: "Northbridge Hackathon", kind: .event, date: CapturePrintedDate(month: 10, day: 31, weekday: 6),
            iso: "2026-10-31", start: "10:00", end: "18:00", allDay: false, place: "Shoreditch Town Hall",
            evidence: "SAT 31 OCT · 10AM–6PM", confidence: .high, hedges: [])])
        // It resolves to the design's Add card: Sat 31 Oct, 10:00-18:00, nothing to check.
        guard let first = read.events.first else { return XCTFail("one item") }
        let event = CaptureDateResolver.resolve(first, now: now, zone: zone)
        XCTAssertEqual(event.day, day(2026, 10, 31))
        XCTAssertEqual(event.hedges, [])

        // Strict: an impossible date, a bad time, an unknown kind or relative word, a bad weekday or no title drops the
        // item; unknown keys are ignored.
        let strict = CaptureResponseParser.parse(response([
            item(date: ["m": 2, "d": 31]),
            item(date: ["y": 2026, "m": 2, "d": 29]),
            item(date: ["m": 13, "d": 1]),
            item(date: ["d": 0]),
            item(date: ["wd": 8]),
            item(date: ["rel": "next week"]),
            item(date: ["y": 3000]),
            item(["start": "25:00"]),
            item(["start": "7pm"]),
            item(["end": "18:5"]),
            item(["kind": "party"]),
            item(["title": "   "]),
            item(["title": nil]),
            item(["extra": "ignored", "date": ["m": 11, "d": 3, "unknown": 1]]),
            item(["title": "Leap day social"], date: ["m": 2, "d": 29]),
        ]))
        XCTAssertEqual(strict?.events.map(\.title), ["Robotics talk", "Leap day social"])
        XCTAssertEqual(strict?.events.first?.date, CapturePrintedDate(month: 11, day: 3))
        XCTAssertEqual(strict?.events.last?.date, CapturePrintedDate(month: 2, day: 29), "a leap year has it")

        // Bounded: at most 5 items; more is 0-50.
        let seven = CaptureResponseParser.parse(response((1...7).map { item(["title": .string("Talk \($0)")]) }, more: 99))
        XCTAssertEqual(seven?.events.map(\.title), ["Talk 1", "Talk 2", "Talk 3", "Talk 4", "Talk 5"])
        XCTAssertEqual(seven?.more, 50)
        XCTAssertEqual(CaptureResponseParser.parse(response([item()], more: -3))?.more, 0)
        XCTAssertEqual(CaptureResponseParser.parse(["document": ["kind": "poster", "quality": "ok"], "events": []])?.more, 0)

        // Field by field: a bad guess is dropped but the item kept; an unknown confidence is low; text is trimmed.
        let fields = CaptureResponseParser.parse(response([
            item(["iso": "2026-02-31", "place": "  ", "evidence": .string(String(repeating: "e", count: 90))]),
            item(["confidence": "maybe", "kind": "deadline", "start": nil, "end": nil, "all_day": true]),
            item(["kind": "task", "date": nil, "start": nil, "end": nil, "confidence": nil, "title": "  Buy  printer ink "]),
            item(["start": "09:30", "end": nil], date: ["rel": "Tomorrow", "m": nil, "d": nil]),
        ]))
        guard let kept = fields?.events, kept.count == 4 else { return XCTFail("all four items are kept") }
        XCTAssertNil(kept[0].iso)
        XCTAssertNil(kept[0].place)
        XCTAssertEqual(kept[0].evidence?.count, 60)
        XCTAssertEqual(kept[1].confidence, .low)
        XCTAssertEqual(kept[1].kind, .deadline)
        XCTAssertTrue(kept[1].allDay)
        XCTAssertNil(kept[1].start)
        XCTAssertEqual(kept[2].kind, .task)
        XCTAssertEqual(kept[2].date, CapturePrintedDate())
        XCTAssertEqual(kept[2].confidence, .low)
        XCTAssertEqual(kept[2].title, "Buy  printer ink", "trimmed; tidied later by CaptureText")
        XCTAssertEqual(kept[3].date, CapturePrintedDate(relative: "tomorrow"))
        // A missing or null kind is an event.
        XCTAssertEqual(CaptureResponseParser.parse(response([item(["kind": nil])]))?.events.map(\.kind), [.event])
        let noKind = #"{"document": {"kind": "flyer", "quality": "ok"}, "events": [{"title": "Robotics talk", "date": {"m": 11, "d": 3}, "start": "19:00"}]}"#
        XCTAssertEqual(CaptureResponseParser.parse(json(noKind))?.events.map(\.kind), [.event])

        // The document: unknown kinds are "other", unknown quality "partial"; unreadable with nothing -> the problem.
        let odd = CaptureResponseParser.parse(response([item()], quality: "blurry", kind: "billboard"))
        XCTAssertEqual(odd?.docKind, "other")
        XCTAssertEqual(odd?.quality, "partial")
        XCTAssertEqual(CaptureResponseParser.parse(response([], quality: "unreadable"))?.problem, .unreadable)
        XCTAssertEqual(CaptureResponseParser.parse(response([], quality: "ok"))?.problem, .noDate)
        XCTAssertNil(CaptureResponseParser.parse(response([item()], quality: "unreadable"))?.problem, "items read are used")
        // Not a capture answer at all.
        XCTAssertNil(CaptureResponseParser.parse(["events": []]))
        XCTAssertNil(CaptureResponseParser.parse(["document": ["kind": "poster"], "events": "none"]))
        XCTAssertNil(CaptureResponseParser.parse("text"))
    }

    // MARK: The live import route, mapped (design §4.2; Critique M10, m20)

    private func importRead(_ text: String) -> ImportReadResult {
        guard let read = ImportResponseParser.parse(json(text)) else {
            XCTFail("fixture is not an import answer")
            return ImportReadResult(document: ImportReadDocument(quality: "ok"), facts: [], schedule: nil, agreement: nil,
                                    dropped: 0)
        }
        return read
    }

    /// The request's local day: Sat 24 Oct 2026.
    private var today: LocalDay { day(2026, 10, 24) }

    private func mapImport(_ read: ImportReadResult, want: CaptureWant) -> CaptureReadResult {
        CaptureImportMapping.result(from: read, want: want, today: today)
    }

    private func importAnswer(kindGuess: String = "other", quality: String = "ok", title: String? = "Flyer",
                              scheduleKind: String = "other", entries: [String] = [], facts: [String] = []) -> String {
        let schedule = entries.isEmpty ? "null"
            : #"{"label": "Events", "kind": ""# + scheduleKind + #"", "timezone": "Europe/London", "entries": ["#
            + entries.joined(separator: ",") + "]}"
        let titleJSON = title.map { "\"" + $0 + "\"" } ?? "null"
        return #"{"document": {"title": "# + titleJSON + #", "kind_guess": ""# + kindGuess + #"", "summary": "", "quality": ""#
            + quality + #""}, "facts": ["# + facts.joined(separator: ",") + #"], "schedule": "# + schedule
            + #", "readers": {"agreement": null, "dropped_by_validation": 0}}"#
    }

    private func entry(_ title: String, dates: [String]? = nil, weekday: Int? = nil, start: String = "10:00",
                       end: String = "18:00", location: String? = nil, timePrinted: Bool = true,
                       agreement: String = "both", evidence: String? = nil, alternatives: String? = nil) -> String {
        var fields: [String] = [
            #""title": ""# + title + "\"",
            #""start": ""# + start + "\"",
            #""end": ""# + end + "\"",
            #""time_printed": "# + (timePrinted ? "true" : "false"),
            #""agreement": ""# + agreement + "\"",
            #""weekday": "# + (weekday.map(String.init) ?? "null"),
            #""dates": "# + (dates.map { "[" + $0.map { "\"" + $0 + "\"" }.joined(separator: ",") + "]" } ?? "null"),
        ]
        if let location { fields.append(#""location": ""# + location + "\"") }
        if let evidence { fields.append(#""evidence": ""# + evidence + "\"") }
        if let alternatives { fields.append(#""alternatives": "# + alternatives) }
        return "{" + fields.joined(separator: ", ") + "}"
    }

    func testImportMappingEntriesWithDates() {
        let read = importRead(importAnswer(title: "Northbridge Hackathon", entries: [
            entry("Northbridge Hackathon", dates: ["2026-10-31"], location: "Shoreditch Town Hall",
                  evidence: "SAT 31 OCT 10AM-6PM"),
            entry("Robotics society talk", dates: ["2027-01-14"], start: "19:30", end: "21:00", timePrinted: false,
                  evidence: "THU 14 JAN 2027 7.30PM"),
        ]))
        let mapped = mapImport(read, want: .calendar)
        XCTAssertEqual(mapped.route, .import)
        XCTAssertNil(mapped.problem)
        XCTAssertEqual(mapped.mappedFrom, "entries")
        XCTAssertEqual(mapped.docKind, "other")
        XCTAssertEqual(mapped.quality, "ok")
        XCTAssertEqual(mapped.events.count, 2)
        XCTAssertEqual(mapped.events.first, CaptureRawEvent(
            title: "Northbridge Hackathon", kind: .event, date: CapturePrintedDate(month: 10, day: 31), iso: "2026-10-31",
            start: "10:00", end: "18:00", allDay: false, place: "Shoreditch Town Hall", evidence: "SAT 31 OCT 10AM-6PM",
            confidence: .high, hedges: []))
        // The year counts as printed only when the evidence shows it; time_printed false -> the time is "?".
        XCTAssertEqual(mapped.events.last?.date, CapturePrintedDate(year: 2027, month: 1, day: 14))
        XCTAssertEqual(mapped.events.last?.hedges, [.timeUnclear])
        let resolved = CaptureDateResolver.resolve(mapped.events, now: now, zone: zone)
        XCTAssertEqual(resolved.map(\.day), [day(2026, 10, 31), day(2027, 1, 14)])
        XCTAssertEqual(resolved.map(\.hedges), [[], [.timeUnclear]])
        XCTAssertNil(resolved.last?.place)
        // One event per date, at most 5 in all.
        let series = importRead(importAnswer(entries: [
            entry("Pottery class", dates: ["2026-11-02", "2026-11-09", "2026-11-16", "2026-11-23", "2026-11-30",
                                           "2026-12-07", "2026-12-14"], start: "18:00", end: "20:00"),
        ]))
        let seriesMapped = mapImport(series, want: .calendar)
        XCTAssertEqual(seriesMapped.events.map(\.iso), ["2026-11-02", "2026-11-09", "2026-11-16", "2026-11-23", "2026-11-30"])
        XCTAssertEqual(seriesMapped.more, 2)
        // A printed date range: its first day, marked when it spans several days.
        let ranged = mapImport(importRead(importAnswer(entries: [
            #"{"title": "Winter fair", "start": "10:00", "end": "16:00", "time_printed": true, "agreement": "both", "weekday": null, "dates": null, "date_ranges": [{"from": "2026-12-05", "to": "2026-12-07"}]}"#,
            #"{"title": "Carol concert", "start": "19:00", "end": "21:00", "time_printed": true, "agreement": "both", "weekday": null, "dates": null, "date_ranges": [{"from": "2026-12-12", "to": "2026-12-12"}]}"#,
        ])), want: .calendar)
        XCTAssertEqual(ranged.events.map(\.iso), ["2026-12-05", "2026-12-12"])
        XCTAssertEqual(ranged.events.map(\.hedges), [[.dateUnclear], []])
        XCTAssertEqual(CapturePlanner.plan(CaptureDateResolver.resolve(seriesMapped.events, now: now, zone: zone),
                                           want: .calendar).upcoming, 5)
    }

    func testImportSeriesKeepsTheDatesStillToCome() {
        // M5 keeps every printed date of a series, oldest first. Past dates never push the coming ones out of the 5.
        let dates = ["2026-09-26", "2026-10-03", "2026-10-10", "2026-10-17", "2026-10-24", "2026-10-31", "2026-11-07"]
        let mapped = mapImport(importRead(importAnswer(entries: [
            entry("Saturday market", dates: dates, start: "10:00", end: "12:00"),
        ])), want: .calendar)
        XCTAssertEqual(mapped.events.map(\.iso), ["2026-10-24", "2026-10-31", "2026-11-07"], "from today on")
        XCTAssertEqual(mapped.more, 4)
        XCTAssertEqual(mapped.mappedFrom, "entries")
        // Today's 10:00-12:00 is over at 14:02: the pick card offers the two still to come, never "That date has passed".
        let plan = CapturePlanner.plan(CaptureDateResolver.resolve(mapped.events, now: now, zone: zone), want: .calendar)
        guard case .choose(let shown, let more) = plan else { return XCTFail("a pick card of the coming dates, got \(plan)") }
        XCTAssertEqual(shown.map(\.day), [day(2026, 10, 31), day(2026, 11, 7)])
        XCTAssertEqual(more, 0)
        // Every date passed: the latest ones are kept (latest first), and the card says the date has passed.
        let pastDates = ["2026-09-25", "2026-09-28", "2026-10-01", "2026-10-05", "2026-10-09", "2026-10-13", "2026-10-17"]
        let past = mapImport(importRead(importAnswer(entries: [
            entry("Saturday market", dates: pastDates, start: "10:00", end: "12:00"),
        ])), want: .calendar)
        XCTAssertEqual(past.events.map(\.iso), ["2026-10-17", "2026-10-13", "2026-10-09", "2026-10-05", "2026-10-01"])
        XCTAssertEqual(past.more, 2)
        XCTAssertEqual(CapturePlanner.plan(CaptureDateResolver.resolve(past.events, now: now, zone: zone), want: .calendar),
                       .problem(.passed(latest: day(2026, 10, 17))))
        // A plan fact still to come is kept ahead of passed entry dates.
        let mixed = mapImport(importRead(importAnswer(
            entries: [entry("Saturday market", dates: pastDates, start: "10:00", end: "12:00")],
            facts: [#"{"text": "Market AGM", "kind": "plan", "when": "2026-11-03"}"#])), want: .calendar)
        XCTAssertEqual(mixed.events.map(\.iso), ["2026-11-03"])
        XCTAssertEqual(mixed.more, 7)
        XCTAssertEqual(mixed.mappedFrom, "facts")
        // Soonest first across entries and plan facts.
        let both = mapImport(importRead(importAnswer(
            entries: [entry("Pottery class", dates: ["2026-11-02", "2026-11-09", "2026-11-16", "2026-11-23", "2026-11-30"],
                            start: "18:00", end: "20:00")],
            facts: [#"{"text": "Kiln open evening", "kind": "plan", "when": "2026-10-28"}"#])), want: .calendar)
        XCTAssertEqual(both.events.map(\.iso), ["2026-10-28", "2026-11-02", "2026-11-09", "2026-11-16", "2026-11-23"])
        XCTAssertEqual(both.more, 1)
        XCTAssertEqual(both.mappedFrom, "entries")
    }

    func testImportDisagreementIsOneHedgedEvent() {
        // The two readers each kept their own version of one event (agreement first / second, same date).
        let read = importRead(importAnswer(entries: [
            entry("Northbridge Hackathon", dates: ["2026-10-31"], location: "Shoreditch Town Hall", agreement: "first"),
            entry("Northbridge Hackathon 2026", dates: ["2026-10-31"], end: "17:00", location: "Shoreditch Town Hall",
                  agreement: "second"),
        ]))
        let mapped = mapImport(read, want: .calendar)
        XCTAssertEqual(mapped.events.count, 1, "never a pick card of near-duplicates")
        XCTAssertEqual(mapped.events.first?.title, "Northbridge Hackathon", "the first reader's values")
        XCTAssertEqual(mapped.events.first?.start, "10:00")
        XCTAssertEqual(mapped.events.first?.end, "18:00")
        XCTAssertEqual(mapped.events.first?.hedges, [.timeUnclear, .titleUnclear], "the fields that differ")
        // Same title, another place.
        let place = mapImport(importRead(importAnswer(entries: [
            entry("Craft fair", dates: ["2026-11-07"], location: "Town Hall", agreement: "first"),
            entry("Craft fair", dates: ["2026-11-07"], location: "Corn Exchange", agreement: "second"),
        ])), want: .calendar)
        XCTAssertEqual(place.events.count, 1)
        XCTAssertEqual(place.events.first?.hedges, [.placeUnclear])
        // A place only the second reader saw fills the first reader's version, unmarked.
        let filled = mapImport(importRead(importAnswer(entries: [
            entry("Craft fair", dates: ["2026-11-07"], agreement: "first"),
            entry("Craft fair", dates: ["2026-11-07"], location: "Corn Exchange", agreement: "second"),
        ])), want: .calendar)
        XCTAssertEqual(filled.events.count, 1)
        XCTAssertEqual(filled.events.first?.place, "Corn Exchange")
        XCTAssertEqual(filled.events.first?.hedges, [])
        // A time only one reader saw printed is "?".
        let printed = mapImport(importRead(importAnswer(entries: [
            entry("Craft fair", dates: ["2026-11-07"], agreement: "first"),
            entry("Craft fair", dates: ["2026-11-07"], timePrinted: false, agreement: "second"),
        ])), want: .calendar)
        XCTAssertEqual(printed.events.first?.hedges, [.timeUnclear])
        // Titles too far apart (Jaccard < 0.5), or other dates: two events.
        XCTAssertEqual(mapImport(importRead(importAnswer(entries: [
            entry("Northbridge Hackathon", dates: ["2026-10-31"], agreement: "first"),
            entry("Winter craft fair", dates: ["2026-10-31"], agreement: "second"),
        ])), want: .calendar).events.count, 2)
        XCTAssertEqual(mapImport(importRead(importAnswer(entries: [
            entry("Northbridge Hackathon", dates: ["2026-10-31"], agreement: "first"),
            entry("Northbridge Hackathon", dates: ["2026-11-01"], agreement: "second"),
        ])), want: .calendar).events.count, 2)
        // A matched entry whose readers disagreed on the title or the room carries alternatives: hedged.
        let alternatives = mapImport(importRead(importAnswer(entries: [
            entry("Northbridge Hackathon", dates: ["2026-10-31"], alternatives: #"{"title": "Northbridge Hack Day"}"#),
            entry("Craft fair", dates: ["2026-11-07"], location: "Town Hall", alternatives: #"{"location": "Corn Exchange"}"#),
        ])), want: .calendar)
        XCTAssertEqual(alternatives.events.map(\.hedges), [[.titleUnclear], [.placeUnclear]])
    }

    func testImportPlanFactIsDateOnlyHedged() {
        let read = importRead(importAnswer(kindGuess: "letter", title: "Appointment letter", facts: [
            #"{"text": "Dentist appointment on 3 November at 10:00", "kind": "plan", "when": "2026-11-03", "evidence": "3 Nov 10:00"}"#,
            #"{"text": "Patient number recorded", "kind": "fact", "when": null}"#,
            #"{"text": "Bring the referral form", "kind": "plan", "when": null}"#,
        ]))
        let mapped = mapImport(read, want: .calendar)
        XCTAssertEqual(mapped.mappedFrom, "facts")
        XCTAssertNil(mapped.problem)
        XCTAssertEqual(mapped.events, [CaptureRawEvent(
            title: "Dentist appointment on 3 November at 10:00", kind: .event, date: CapturePrintedDate(month: 11, day: 3),
            iso: "2026-11-03", start: nil, end: nil, allDay: true, place: nil, evidence: "3 Nov 10:00", confidence: .high,
            hedges: [.dateUnclear])])
        // Date only, hedged: the time in the text is not searched for (M10 cut the heuristics).
        guard let fact = mapped.events.first else { return XCTFail("the plan fact is an event") }
        let event = CaptureDateResolver.resolve(fact, now: now, zone: zone)
        XCTAssertEqual(event.day, day(2026, 11, 3))
        XCTAssertTrue(event.allDay)
        XCTAssertEqual(event.hedges, [.dateUnclear])
        XCTAssertTrue(event.dateQuestioned)
        // A printed year in the evidence counts.
        let withYear = mapImport(importRead(importAnswer(facts: [
            #"{"text": "Hospital appointment", "kind": "plan", "when": "2027-02-08", "evidence": "8 Feb 2027"}"#,
        ])), want: .calendar)
        XCTAssertEqual(withYear.events.first?.date, CapturePrintedDate(year: 2027, month: 2, day: 8))
        // A plan fact on a date an entry already covers adds nothing.
        let covered = mapImport(importRead(importAnswer(
            entries: [entry("Dentist", dates: ["2026-11-03"], start: "10:00", end: "10:30")],
            facts: [#"{"text": "Dentist appointment on 3 November", "kind": "plan", "when": "2026-11-03"}"#])),
                                                  want: .calendar)
        XCTAssertEqual(covered.events.map(\.title), ["Dentist"])
        XCTAssertEqual(covered.mappedFrom, "entries")
    }

    func testImportSingleWeekdayEntryIsTheNextOccurrence() {
        // A one-off poster that prints only a weekday ("Car boot sale, Saturday 10-4") on a document that is not a
        // timetable: the next occurrence, hedged (the plan's issue 6).
        for kindGuess in ["other", "ticket", "booking", "letter"] {
            let mapped = mapImport(importRead(importAnswer(kindGuess: kindGuess, entries: [
                entry("Car boot sale", weekday: 6, start: "10:00", end: "16:00", location: "St Mary's car park",
                      agreement: "first"),
            ])), want: .calendar)
            XCTAssertNil(mapped.problem, kindGuess)
            XCTAssertEqual(mapped.events.count, 1, kindGuess)
            XCTAssertEqual(mapped.events.first?.date, CapturePrintedDate(weekday: 6), kindGuess)
            XCTAssertNil(mapped.events.first?.iso, kindGuess)
            XCTAssertEqual(mapped.events.first?.start, "10:00", kindGuess)
            XCTAssertEqual(mapped.events.first?.end, "16:00", kindGuess)
            guard let weekly = mapped.events.first else {
                XCTFail(kindGuess)
                continue
            }
            let event = CaptureDateResolver.resolve(weekly, now: now, zone: zone)
            XCTAssertEqual(event.day, day(2026, 10, 31), "today's 10:00 has passed")
            XCTAssertEqual(event.hedges, [.weekdayOnly])
        }
    }

    func testImportWeeklyGridIsATimetable() {
        // The document is a timetable.
        let byKind = mapImport(importRead(importAnswer(kindGuess: "timetable", entries: [
            entry("Maths lecture", dates: ["2026-10-26"], start: "09:00", end: "10:00"),
        ])), want: .calendar)
        XCTAssertEqual(byKind.problem, .timetable)
        XCTAssertEqual(byKind.events, [])
        // A schedule of classes, shifts or sport.
        for kind in ["classes", "work", "sport"] {
            let mapped = mapImport(importRead(importAnswer(scheduleKind: kind, entries: [
                entry("Block", weekday: 2, start: "09:00", end: "11:00"),
            ])), want: .calendar)
            XCTAssertEqual(mapped.problem, .timetable, kind)
        }
        // Two or more weekly entries.
        let grid = mapImport(importRead(importAnswer(entries: [
            entry("Lecture", weekday: 1, start: "09:00", end: "10:00"),
            entry("Lab", weekday: 3, start: "14:00", end: "16:00"),
        ])), want: .reminder)
        XCTAssertEqual(grid.problem, .timetable)
        // One weekly event that both readers kept in their own words is still one event, not a grid.
        let twice = mapImport(importRead(importAnswer(entries: [
            entry("Car boot sale", weekday: 6, start: "10:00", end: "16:00", agreement: "first"),
            entry("Car boot sale St Marys", weekday: 6, start: "10:00", end: "16:00", agreement: "second"),
        ])), want: .calendar)
        XCTAssertNil(twice.problem)
        XCTAssertEqual(twice.events.count, 1)
        XCTAssertEqual(twice.events.first?.hedges, [.titleUnclear])
    }

    func testImportUnreadableAndNoDate() {
        let unreadable = mapImport(importRead(importAnswer(quality: "unreadable", title: nil)),
                                                     want: .calendar)
        XCTAssertEqual(unreadable.problem, .unreadable)
        XCTAssertEqual(unreadable.events, [])
        XCTAssertEqual(unreadable.quality, "unreadable")
        // Readable, nothing dated: a calendar ask has no date.
        let nothing = importRead(importAnswer(kindGuess: "receipt", title: "Printer ink order", facts: [
            #"{"text": "Ordered printer ink", "kind": "fact", "when": null}"#,
        ]))
        let calendar = mapImport(nothing, want: .calendar)
        XCTAssertEqual(calendar.problem, .noDate)
        XCTAssertEqual(calendar.events, [])
        XCTAssertEqual(calendar.docKind, "receipt")
        // A reminder takes the document's title, undated.
        let reminder = mapImport(nothing, want: .reminder)
        XCTAssertNil(reminder.problem)
        XCTAssertEqual(reminder.mappedFrom, "title")
        XCTAssertEqual(reminder.events, [CaptureRawEvent(title: "Printer ink order", kind: .task, allDay: false)])
        let undated = CaptureDateResolver.resolve(reminder.events, now: now, zone: zone)
        guard let task = undated.first else { return XCTFail("an undated reminder") }
        XCTAssertEqual(CapturePlanner.plan(undated, want: .reminder), .undated(task))
        XCTAssertEqual(mapImport(importRead(importAnswer(title: nil)), want: .reminder).problem, .noDate)
        // Whatever the quality says, dated items that were read are used.
        let partial = mapImport(importRead(importAnswer(quality: "unreadable", entries: [
            entry("Open day", dates: ["2026-11-01"]),
        ])), want: .calendar)
        XCTAssertNil(partial.problem)
        XCTAssertEqual(partial.events.count, 1)
    }

    // MARK: Route choice (Critique M16: no probe)

    func testRouteChoiceWithoutAProbe() {
        // capture_event in the session's tools is the signal that the server has the capture route.
        XCTAssertEqual(CaptureReadRouting.first(capturePinned: true, reader: .auto, missingUntil: nil, now: 100), .capture)
        XCTAssertEqual(CaptureReadRouting.first(capturePinned: false, reader: .auto, missingUntil: nil, now: 100), .import)
        XCTAssertEqual(CaptureReadRouting.first(capturePinned: true, reader: .importOnly, missingUntil: nil, now: 100), .import,
                       "Developer › Capture reader › Import route only")
        XCTAssertEqual(CaptureReadRouting.first(capturePinned: true, reader: .auto, missingUntil: 1_900, now: 100), .import)
        XCTAssertEqual(CaptureReadRouting.first(capturePinned: true, reader: .auto, missingUntil: 1_900, now: 1_900), .capture)
        XCTAssertTrue(CaptureReadRouting.capturePinned([["type": "function", "name": "schedule"],
                                                        ["type": "function", "name": "capture_event"]]))
        XCTAssertFalse(CaptureReadRouting.capturePinned([["type": "function", "name": "schedule"], ["name": "look"]]))
        XCTAssertFalse(CaptureReadRouting.capturePinned([]))
        XCTAssertEqual(CaptureReaderRoute.allCases, [.auto, .importOnly])
        XCTAssertEqual(CaptureReaderRoute.importOnly.title, "Import route only")

        func after(_ route: CaptureReadRoute, _ status: Int, _ code: String = "x", repair: Bool = false,
                   remaining: Double) -> CaptureReadFallback {
            CaptureReadRouting.afterFailure(route, CaptureReadFailure(status: status, code: code, requiresRepair: repair),
                                            remaining: remaining, now: 100)
        }
        // 403 / 404: this server has no capture route. The import route now if 10 s remain; remembered for 30 min.
        XCTAssertEqual(after(.capture, 403, "device_scope", remaining: 12), CaptureReadFallback(step: .importNow, missingUntil: 1_900))
        XCTAssertEqual(after(.capture, 404, "not_found", remaining: 10), CaptureReadFallback(step: .importNow, missingUntil: 1_900))
        XCTAssertEqual(after(.capture, 404, "not_found", remaining: 9.9),
                       CaptureReadFallback(step: .problem(.readFailed), missingUntil: 1_900))
        // Busy, rate-limited, server errors, timeouts, a refused body: the import route once if time remains.
        for status in [429, 500, 502, 503, 504, 0, 400, 413] {
            XCTAssertEqual(after(.capture, status, remaining: 12), CaptureReadFallback(step: .importNow, missingUntil: nil),
                           "\(status)")
            XCTAssertEqual(after(.capture, status, remaining: 5),
                           CaptureReadFallback(step: .problem(.readFailed), missingUntil: nil), "\(status)")
        }
        // A phone that must pair again has nothing to fall back to.
        XCTAssertEqual(after(.capture, 401, "device_required", repair: true, remaining: 20),
                       CaptureReadFallback(step: .problem(.readFailed), missingUntil: nil))
        XCTAssertEqual(after(.capture, 403, "device_disconnected", repair: true, remaining: 20),
                       CaptureReadFallback(step: .problem(.readFailed), missingUntil: nil))
        // The import route is the last one: no automatic retry (speed); the card offers Retry.
        XCTAssertEqual(after(.import, 503, "import_busy", remaining: 20),
                       CaptureReadFallback(step: .problem(.readFailed), missingUntil: nil))
        XCTAssertEqual(after(.import, 403, "device_scope", remaining: 20),
                       CaptureReadFallback(step: .problem(.readFailed), missingUntil: nil))
        // Each route's deadline (the run cancels the import call at 25 s; the client allows 75 s).
        XCTAssertEqual(CaptureReadRouting.deadline(.capture), 14)
        XCTAssertEqual(CaptureReadRouting.deadline(.import), 25)
        XCTAssertEqual(CaptureReadRouting.missingMemory, 1_800)
        XCTAssertEqual(CaptureReadRouting.fallbackMinSeconds, 10)
    }
}
