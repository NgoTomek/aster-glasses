// Patch M5 P5 iCal tests (docs/memory-import-m5/SPEC.md rev 2 §3.4; T18). The v1 timetable (fixtures/
// timetable_v1.truth.json, invented) exported as iCal with RRULE / EXDATE (reading week) / COUNT / UNTIL must give
// exactly the truth's occurrences for its 11 weeks, including across the 25 Oct 2026 clock change. Plus the rule
// subset: DAILY, INTERVAL, RDATE, RECURRENCE-ID overrides, UTC times, folding, escapes, all-day and unsupported rules.

import XCTest

final class M5ICalParserTests: XCTestCase {
    private struct TruthEntry {
        let weekday: Int, start: String, end: String, title: String, location: String, weeks: String
    }

    /// timetable_v1.truth.json `schedule.entries` (copied; week 1 = 2026-09-28, valid to 2026-12-11).
    private let v1: [TruthEntry] = [
        .init(weekday: 1, start: "09:00", end: "11:00", title: "Algorithms and Data Structures", location: "Harland Building S2.01", weeks: "1-5, 7-11"),
        .init(weekday: 1, start: "14:00", end: "15:00", title: "Algorithms Tutorial", location: "Quay Building K0.18", weeks: "2-5, 7-11"),
        .init(weekday: 2, start: "10:00", end: "12:00", title: "Computer Systems", location: "Mercer Hall 1.70", weeks: "1-11"),
        .init(weekday: 2, start: "13:00", end: "15:00", title: "Computer Systems Lab", location: "Harland Building 6.01", weeks: "1-5, 7-11"),
        .init(weekday: 3, start: "09:00", end: "10:00", title: "Discrete Mathematics", location: "Quay Building S-2.18", weeks: "1-11"),
        .init(weekday: 3, start: "11:00", end: "13:00", title: "Machine Learning", location: "Harland Building N0.01", weeks: "1-5, 7-11"),
        .init(weekday: 4, start: "12:00", end: "13:00", title: "Discrete Mathematics Seminar", location: "Mercer Hall 2.40", weeks: "2-11"),
        .init(weekday: 4, start: "15:00", end: "17:00", title: "Software Engineering Group Project", location: "Harland Building 4.04", weeks: "1-5, 7-11"),
        .init(weekday: 5, start: "10:00", end: "11:00", title: "Machine Learning Lab", location: "Harland Building 6.01", weeks: "3-5, 7-11"),
        .init(weekday: 5, start: "14:00", end: "16:00", title: "Ethics in Computing", location: "Quay Building S0.13", weeks: "1-5"),
    ]

    private let zone = "Europe/London"
    private var calendar: Calendar { ImportDates.calendar(zone) }
    /// Imported the week before term (22 Sep 2026 12:00 UTC).
    private let importedAt = Date(timeIntervalSince1970: 1_790_078_400)

    private func dateOf(week: Int, weekday: Int) -> String {
        ImportDates.addDays("2026-09-28", (week - 1) * 7 + weekday - 1, in: calendar)!
    }

    private func truthOccurrences() -> Set<ICalParser.Occurrence> {
        var out = Set<ICalParser.Occurrence>()
        for e in v1 {
            for range in ImportWeeks.parse(e.weeks)! {
                for week in range {
                    out.insert(.init(date: dateOf(week: week, weekday: e.weekday), start: e.start, end: e.end, title: e.title,
                                     location: e.location))
                }
            }
        }
        return out
    }

    private func compact(_ date: String, _ time: String) -> String {
        date.replacingOccurrences(of: "-", with: "") + "T" + time.replacingOccurrences(of: ":", with: "") + "00"
    }

    /// The v1 timetable as a Scientia-style export: one weekly series per entry, reading week as EXDATE; some series
    /// end by COUNT, others by UNTIL (UTC); one SUMMARY folded over two lines; commas escaped.
    private func v1ICS() -> String {
        var lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Invented//Northbridge//EN", "X-WR-CALNAME:Autumn term 2026",
                     "BEGIN:VTIMEZONE", "TZID:Europe/London", "BEGIN:STANDARD", "DTSTART:19701025T020000", "TZOFFSETFROM:+0100",
                     "TZOFFSETTO:+0000", "END:STANDARD", "END:VTIMEZONE"]
        for (i, e) in v1.enumerated() {
            let ranges = ImportWeeks.parse(e.weeks)!
            let firstWeek = ranges.first!.lowerBound, lastWeek = ranges.last!.upperBound
            let first = dateOf(week: firstWeek, weekday: e.weekday)
            let byday = ["MO", "TU", "WE", "TH", "FR"][e.weekday - 1]
            lines += ["BEGIN:VEVENT", "UID:v1-\(i)@northbridge.invalid",
                      "DTSTART;TZID=Europe/London:\(compact(first, e.start))",
                      "DTEND;TZID=Europe/London:\(compact(first, e.end))"]
            if i % 2 == 0 {
                lines.append("RRULE:FREQ=WEEKLY;BYDAY=\(byday);COUNT=\(lastWeek - firstWeek + 1)")
            } else {
                lines.append("RRULE:FREQ=WEEKLY;BYDAY=\(byday);UNTIL=\(compact(dateOf(week: lastWeek, weekday: e.weekday), "23:59"))Z")
            }
            for week in firstWeek...lastWeek where !ranges.contains(where: { $0.contains(week) }) {
                lines.append("EXDATE;TZID=Europe/London:\(compact(dateOf(week: week, weekday: e.weekday), e.start))")
            }
            if i == 7 {
                lines += ["SUMMARY:Software Engineering ", " Group Project"]
            } else {
                lines.append("SUMMARY:\(e.title)")
            }
            lines.append("LOCATION:\(e.location.replacingOccurrences(of: ",", with: "\\,"))")
            lines.append("END:VEVENT")
        }
        lines.append("END:VCALENDAR")
        return lines.joined(separator: "\r\n")
    }

    // MARK: T18

    func testT18V1ICSGivesExactlyTheTruthOccurrences() throws {
        let imported = try XCTUnwrap(ICalParser.importSet(text: v1ICS(), setId: UUID(), documentId: UUID(), origin: ImportOrigin.ical,
                                                          defaultTimezone: "UTC", importedAt: importedAt))
        let got = Set(ICalParser.expandEntries(imported.entries, calendar: calendar))
        let want = truthOccurrences()
        XCTAssertEqual(got.count, want.count)
        XCTAssertEqual(got.subtracting(want), [])
        XCTAssertEqual(want.subtracting(got), [])
        // One set, iCal validity, classes, never hedged.
        XCTAssertEqual(imported.set.kind, .classes)
        XCTAssertEqual(imported.set.validToSource, .ical)
        XCTAssertEqual(imported.set.timezone, zone)
        XCTAssertEqual(imported.set.label, "Autumn term 2026")
        XCTAssertEqual(imported.set.validFrom, "2026-09-28")
        XCTAssertEqual(imported.set.validTo, "2026-12-11")
        XCTAssertEqual(imported.set.weekdayCoverage, [1, 2, 3, 4, 5])
        for e in imported.entries {
            XCTAssertFalse(e.check)
            XCTAssertTrue(e.timePrinted)
            XCTAssertEqual(e.agreement, .both)
        }
        // Reading week (week 6, 2-6 Nov) has only the "1-11" classes.
        let readingWeek = got.filter { $0.date >= "2026-11-02" && $0.date <= "2026-11-06" }.map(\.title).sorted()
        XCTAssertEqual(readingWeek, ["Computer Systems", "Discrete Mathematics", "Discrete Mathematics Seminar"])
        // Wall times hold across the clock change (Mon 26 Oct is GMT).
        XCTAssertTrue(got.contains(.init(date: "2026-10-26", start: "09:00", end: "11:00", title: "Algorithms and Data Structures",
                                         location: "Harland Building S2.01")))
        // Weekly runs fold into ranges (two runs around reading week), not 100 dated rows.
        let alg = imported.entries.filter { $0.title == "Algorithms and Data Structures" }
        XCTAssertEqual(alg.count, 1)
        XCTAssertEqual(alg.first?.dateRanges, [DateRange(from: "2026-09-28", to: "2026-10-26"), DateRange(from: "2026-11-09", to: "2026-12-07")])
    }

    func testUnfoldEscapesAndParams() {
        XCTAssertEqual(ICalParser.unfold("SUMMARY:Long\r\n  title\r\nLOCATION:A"), ["SUMMARY:Long title", "LOCATION:A"])
        XCTAssertEqual(ICalParser.unescape(#"Room 1\, Floor 2\nEast\;West"#), "Room 1, Floor 2\nEast;West")
        let split = ICalParser.split(#"DTSTART;TZID="Europe/London":20261001T090000"#)
        XCTAssertEqual(split?.name, "DTSTART")
        XCTAssertEqual(split?.params["TZID"], "Europe/London")
        XCTAssertEqual(split?.value, "20261001T090000")
        XCTAssertEqual(ICalParser.parseDuration("PT1H30M"), 5_400)
        XCTAssertEqual(ICalParser.parseDuration("P1D"), 86_400)
        XCTAssertEqual(ICalParser.zone("/mozilla.org/20070129_1/Europe/London", fallback: .gmt).identifier, "Europe/London")
    }

    private func wrap(_ events: [String]) -> String {
        (["BEGIN:VCALENDAR"] + events + ["END:VCALENDAR"]).joined(separator: "\n")
    }

    private func occurrences(_ ics: String, tz: String = "Europe/London") -> [ICalParser.Occurrence] {
        guard let imp = ICalParser.importSet(text: ics, setId: UUID(), documentId: UUID(), origin: ImportOrigin.ical,
                                             defaultTimezone: tz, importedAt: importedAt) else { return [] }
        return ICalParser.expandEntries(imp.entries, calendar: ImportDates.calendar(imp.set.timezone)).sorted { $0.date < $1.date }
    }

    func testOverrideRDateAndUTC() {
        let ics = wrap([
            "BEGIN:VEVENT", "UID:sem", "DTSTART;TZID=Europe/London:20261001T120000", "DTEND;TZID=Europe/London:20261001T130000",
            "RRULE:FREQ=WEEKLY;COUNT=3", "RDATE;TZID=Europe/London:20261005T120000", "SUMMARY:Seminar", "LOCATION:Mercer Hall 2.40",
            "END:VEVENT",
            // The 8 Oct seminar moved to 13:00 in 1.12 (an override, written in UTC).
            "BEGIN:VEVENT", "UID:sem", "RECURRENCE-ID;TZID=Europe/London:20261008T120000", "DTSTART:20261008T120000Z",
            "DTEND:20261008T130000Z", "SUMMARY:Seminar", "LOCATION:1.12", "END:VEVENT",
        ])
        let got = occurrences(ics)
        XCTAssertEqual(got.map(\.date), ["2026-10-01", "2026-10-05", "2026-10-08", "2026-10-15"])
        XCTAssertEqual(got.first { $0.date == "2026-10-08" }?.start, "13:00")
        XCTAssertEqual(got.first { $0.date == "2026-10-08" }?.location, "1.12")
        XCTAssertEqual(got.first { $0.date == "2026-10-15" }?.start, "12:00")
    }

    func testDailyIntervalAndCancelled() {
        let ics = wrap([
            "BEGIN:VEVENT", "DTSTART;TZID=Europe/London:20261001T080000", "DURATION:PT30M", "RRULE:FREQ=DAILY;INTERVAL=2;COUNT=3",
            "SUMMARY:Run", "END:VEVENT",
            "BEGIN:VEVENT", "DTSTART;TZID=Europe/London:20261001T100000", "DTEND;TZID=Europe/London:20261001T110000",
            "RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=TH;UNTIL=20261101", "SUMMARY:Fortnightly", "END:VEVENT",
            "BEGIN:VEVENT", "DTSTART;TZID=Europe/London:20261002T100000", "DTEND;TZID=Europe/London:20261002T110000",
            "STATUS:CANCELLED", "SUMMARY:Gone", "END:VEVENT",
        ])
        let got = occurrences(ics)
        XCTAssertEqual(got.filter { $0.title == "Run" }.map(\.date), ["2026-10-01", "2026-10-03", "2026-10-05"])
        XCTAssertEqual(got.filter { $0.title == "Run" }.first?.end, "08:30")
        XCTAssertEqual(got.filter { $0.title == "Fortnightly" }.map(\.date), ["2026-10-01", "2026-10-15", "2026-10-29"])
        XCTAssertFalse(got.contains { $0.title == "Gone" })
    }

    func testOpenEndedStopsAtSixteenWeeksAndAllDayIsSkipped() throws {
        let ics = wrap([
            "BEGIN:VEVENT", "DTSTART;TZID=Europe/London:20261001T090000", "DTEND;TZID=Europe/London:20261001T100000",
            "RRULE:FREQ=WEEKLY", "SUMMARY:Forever", "END:VEVENT",
            "BEGIN:VEVENT", "DTSTART;VALUE=DATE:20261003", "SUMMARY:Holiday", "END:VEVENT",
        ])
        let imp = try XCTUnwrap(ICalParser.importSet(text: ics, setId: UUID(), documentId: UUID(), origin: ImportOrigin.ical,
                                                     defaultTimezone: zone, importedAt: importedAt))
        XCTAssertEqual(imp.skippedAllDay, 1)
        let dates = ICalParser.expandEntries(imp.entries, calendar: calendar).map(\.date).sorted()
        let horizon = ImportDates.string(importedAt.addingTimeInterval(16 * 7 * 86_400), in: calendar)
        XCTAssertEqual(dates.first, "2026-10-01")
        XCTAssertLessThanOrEqual(dates.last ?? "", horizon)
        XCTAssertEqual(dates.count, 15)
        XCTAssertEqual(imp.set.kind, .other)
    }

    func testUnsupportedMonthlyKeptAsDates() throws {
        let ics = wrap([
            "BEGIN:VEVENT", "DTSTART;TZID=Europe/London:20261005T183000", "DTEND;TZID=Europe/London:20261005T200000",
            "RRULE:FREQ=MONTHLY", "SUMMARY:Book club", "END:VEVENT",
            "BEGIN:VEVENT", "DTSTART;TZID=Europe/London:20261006T183000", "DTEND;TZID=Europe/London:20261006T200000",
            "RRULE:FREQ=MONTHLY;BYDAY=1TU;BYSETPOS=1", "SUMMARY:Committee", "END:VEVENT",
        ])
        let imp = try XCTUnwrap(ICalParser.importSet(text: ics, setId: UUID(), documentId: UUID(), origin: ImportOrigin.ical,
                                                     defaultTimezone: zone, importedAt: importedAt))
        XCTAssertEqual(imp.unsupportedRules, 2)
        let got = ICalParser.expandEntries(imp.entries, calendar: calendar)
        XCTAssertEqual(got.filter { $0.title == "Book club" }.map(\.date).sorted(), ["2026-10-05", "2026-11-05", "2026-12-05", "2027-01-05"])
        XCTAssertEqual(got.filter { $0.title == "Committee" }.map(\.date), ["2026-10-06"])
        XCTAssertTrue(imp.entries.allSatisfy { $0.weekday == nil || $0.dateRanges != nil })
    }

    func testNoTimedEventIsNil() {
        XCTAssertNil(ICalParser.importSet(text: wrap(["BEGIN:VEVENT", "DTSTART;VALUE=DATE:20261003", "SUMMARY:x", "END:VEVENT"]),
                                          setId: UUID(), documentId: UUID(), origin: ImportOrigin.ical, defaultTimezone: zone,
                                          importedAt: importedAt))
        XCTAssertNil(ICalParser.importSet(text: "not a calendar", setId: UUID(), documentId: UUID(), origin: ImportOrigin.ical,
                                          defaultTimezone: zone, importedAt: importedAt))
    }

    // MARK: Crash fix (24 Oct): DURATION numbers that do not fit

    /// One event at 09:00 on Thu 1 Oct 2026 with `lines` (DURATION or DTEND, RRULE), as "date start-end" rows.
    private func rows(_ lines: [String]) -> [String] {
        occurrences(wrap(["BEGIN:VEVENT", "DTSTART;TZID=Europe/London:20261001T090000"] + lines + ["SUMMARY:Lecture", "END:VEVENT"]))
            .map { "\($0.date) \($0.start)-\($0.end)" }
    }

    /// Crash fix (24 Oct): `parseDuration` added up digits and multiplied with no check, so a DURATION that does not fit
    /// an Int trapped the import: 20 nines of hours; 14 nines of weeks (they fit, "× 7 × 86,400" does not); a sum past
    /// Int.max. It also took any Unicode numeral as a digit: "京" is 10^16, so "PT京H" overflowed at the multiply and
    /// four of them at the digits ("兆" is 10^12 in macOS 27's Unicode data, where eight overflowed, but 10^6 in iOS
    /// 26.2's). Only ASCII 0-9 are digits now (RFC 5545's DIGIT), every step is checked, and a duration that does not fit
    /// or is over 366 days is nil, like any other unreadable DURATION. Synthetic values.
    func testDurationThatDoesNotFitOrIsNotDigitsIsNilNeverATrap() {
        for value in ["PT99999999999999999999H", "P99999999999999W", "PT京H", "PT京京京京H", "PT兆兆兆兆兆兆兆兆H",
                      "P9223372036854775807D", "P1DT9223372036854775807S", "P106751991167300DT1000000H",
                      "PT9223372036854775807S", "P367D", "P53W", "PT8785H", "P366DT1S", "-P367D"] {
            XCTAssertNil(ICalParser.parseDuration(value), value)
        }
        // Other numerals are not digits (before, "PT١H" was an hour and "P２D" two days).
        for value in ["PT١H", "P２D", "PT兆H", "PT½H"] {
            XCTAssertNil(ICalParser.parseDuration(value), value)
        }
    }

    /// Crash fix (24 Oct), the app's path: an event whose DURATION does not fit imports like one with any other unreadable
    /// DURATION (no DTEND: the default hour) instead of trapping the whole import.
    func testEventWithADurationThatDoesNotFitImportsNeverATrap() {
        for value in ["PT99999999999999999999H", "P99999999999999W", "PT京H", "PT兆兆兆兆兆兆兆兆H", "P400D"] {
            XCTAssertEqual(rows(["DURATION:\(value)"]), ["2026-10-01 09:00-10:00"], value)
        }
    }

    /// The control for the two tests above (passes on the code before the fix): ordinary and large in-range durations
    /// read exactly as before, up to 366 days, malformed ones stay nil, and events end as before.
    func testDurationsInRangeReadAsBefore() {
        let cases: [(String, Int?)] = [
            ("PT1H30M", 5_400), ("P1D", 86_400), ("-PT15M", -900), ("P2W", 1_209_600), ("PT0S", 0), ("P0D", 0),
            ("P1DT2H3M4S", 93_784), ("+PT1H", 3_600), ("pt45m", 2_700), ("PT90M", 5_400), ("PT36H", 129_600),
            ("PT000000000000000000000001H", 3_600),
            // Large but in range (366 days at most).
            ("P366D", 31_622_400), ("PT8784H", 31_622_400), ("PT527040M", 31_622_400), ("PT31622400S", 31_622_400),
            ("P52W", 31_449_600), ("P52W2D", 31_622_400), ("P365DT23H59M59S", 31_622_399), ("-P366D", -31_622_400),
            // Malformed: nil, as before.
            ("", nil), ("P", nil), ("PT", nil), ("1D", nil), ("P1H", nil), ("P1.5D", nil), ("P1Y", nil), ("PXD", nil),
        ]
        for (value, seconds) in cases {
            XCTAssertEqual(ICalParser.parseDuration(value), seconds, value)
        }
        XCTAssertEqual(rows(["DURATION:PT1H30M"]), ["2026-10-01 09:00-10:30"])
        XCTAssertEqual(rows(["DURATION:P1D"]), ["2026-10-01 09:00-24:00"])
        XCTAssertEqual(rows(["DURATION:PT8784H"]), ["2026-10-01 09:00-24:00"])
        XCTAssertEqual(rows(["DURATION:-PT15M"]), ["2026-10-01 09:00-10:00"])
    }

    // MARK: Crash fix (24 Oct): an RRULE INTERVAL near Int.max

    /// Crash fix (24 Oct): `expand` multiplied the series step (`week * 7 * interval` days; `i * interval` days, months or
    /// years) with no check, so an INTERVAL near Int.max trapped the import once a step passed Int.max (a step of exactly
    /// Int.max is Foundation's "undefined" and moves nothing, so DAILY, MONTHLY and YEARLY reached the next one). Each step
    /// is checked now; a series whose next step does not fit ends there, far past any date a calendar holds. Synthetic.
    func testHugeIntervalEndsTheSeriesNeverATrap() {
        let first = ["2026-10-01 09:00-10:00"]
        let cases: [(String, [String])] = [
            ("FREQ=WEEKLY;INTERVAL=2000000000000000000", first),
            ("FREQ=WEEKLY;INTERVAL=1317624576693539401", first),   // 7 × this is exactly Int.max
            ("FREQ=WEEKLY;BYDAY=TH,FR;INTERVAL=9223372036854775807", first + ["2026-10-02 09:00-10:00"]),
            ("FREQ=DAILY;INTERVAL=9223372036854775807", first),
            ("FREQ=MONTHLY;INTERVAL=9223372036854775807", first),
            ("FREQ=YEARLY;INTERVAL=9223372036854775807", first),
        ]
        for (rule, want) in cases {
            XCTAssertEqual(rows(["DTEND;TZID=Europe/London:20261001T100000", "RRULE:\(rule)"]), want, rule)
        }
    }

    /// The control for the test above (passes on the code before the fix): ordinary intervals, huge ones whose step still
    /// fits (up to the largest that does), and one that is not an Int at all (read as 1) expand exactly as before.
    func testIntervalsThatFitExpandAsBefore() {
        let weekly = (0..<15).map { ImportDates.addDays("2026-10-01", $0 * 7, in: calendar) ?? "" }
        let cases: [(String, [String])] = [
            ("FREQ=WEEKLY;INTERVAL=3;COUNT=3", ["2026-10-01", "2026-10-22", "2026-11-12"]),
            ("FREQ=DAILY;INTERVAL=10;COUNT=3", ["2026-10-01", "2026-10-11", "2026-10-21"]),
            ("FREQ=MONTHLY;INTERVAL=2;COUNT=2", ["2026-10-01", "2026-12-01"]),
            ("FREQ=YEARLY", ["2026-10-01"]),
            ("FREQ=WEEKLY;INTERVAL=1000000000000", ["2026-10-01"]),
            ("FREQ=DAILY;INTERVAL=4611686018427387904", ["2026-10-01"]),
            ("FREQ=MONTHLY;INTERVAL=1000000000000", ["2026-10-01"]),
            // The largest steps that fit: 7 × 1317624576693539400 is Int.max - 7; the others step Int.max - 1.
            ("FREQ=WEEKLY;INTERVAL=1317624576693539400", ["2026-10-01"]),
            ("FREQ=DAILY;INTERVAL=9223372036854775806", ["2026-10-01"]),
            ("FREQ=MONTHLY;INTERVAL=9223372036854775806", ["2026-10-01"]),
            ("FREQ=YEARLY;INTERVAL=9223372036854775806", ["2026-10-01"]),
            ("FREQ=WEEKLY;INTERVAL=99999999999999999999", weekly),
        ]
        for (rule, dates) in cases {
            XCTAssertEqual(rows(["DTEND;TZID=Europe/London:20261001T100000", "RRULE:\(rule)"]), dates.map { $0 + " 09:00-10:00" }, rule)
        }
    }
}
