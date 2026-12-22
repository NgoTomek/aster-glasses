// Wave 2 capture (C3): dates, times, the plan and what gets written (docs/wave2/capture-design.md §2.7-§2.8 and §10.3,
// with its Critique and the build plan's corrections: "this weekend" read on a weekend is today, the CAP-1 default, the
// reader's own hedges in P0). "Now" is Sat 24 Oct 2026 14:02 BST (Europe/London); UK summer time ends Sun 25 Oct 2026.
// Synthetic values only. Nothing here is hardware-verified.

import XCTest

final class CaptureResolverTests: XCTestCase {
    private let zone = TimeZone(identifier: "Europe/London")!

    private func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) -> Date {
        LocalDay(year: y, month: m, day: d).at(hour: h, minute: min, in: zone)
    }

    /// Sat 24 Oct 2026 14:02 BST.
    private var now: Date { at(2026, 10, 24, 14, 2) }

    private func day(_ y: Int, _ m: Int, _ d: Int) -> LocalDay { LocalDay(year: y, month: m, day: d) }

    private func utc(_ iso: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: iso)!
    }

    private func raw(_ title: String = "Northbridge Hackathon", y: Int? = nil, m: Int? = nil, d: Int? = nil,
                     wd: Int? = nil, rel: String? = nil, iso: String? = nil, start: String? = nil, end: String? = nil,
                     allDay: Bool = false, kind: CaptureKind = .event, place: String? = nil,
                     confidence: CaptureConfidence = .high, hedges: [CaptureHedge] = []) -> CaptureRawEvent {
        CaptureRawEvent(title: title, kind: kind,
                        date: CapturePrintedDate(year: y, month: m, day: d, weekday: wd, relative: rel),
                        iso: iso, start: start, end: end, allDay: allDay, place: place, evidence: nil,
                        confidence: confidence, hedges: hedges)
    }

    private func resolve(_ r: CaptureRawEvent, now: Date? = nil, wearerDay: String? = nil,
                         wearerTime: String? = nil) -> CaptureEvent {
        CaptureDateResolver.resolve(r, now: now ?? self.now, zone: zone, wearerDay: wearerDay, wearerTime: wearerTime)
    }

    private func make(_ e: CaptureEvent, want: CaptureWant = .calendar, alert: CaptureAlert = .hourBefore) -> CaptureWritePlan? {
        CaptureWritePlan.make(e, want: want, now: now, zone: zone, alert: alert)
    }

    // MARK: Dates (design §2.7)

    func testFullDate() {
        let e = resolve(raw(y: 2026, m: 11, d: 11, start: "10:30", end: "12:00"))
        XCTAssertEqual(e.day, day(2026, 11, 11))
        XCTAssertEqual(e.day?.isoWeekday, 3, "Wednesday")
        XCTAssertEqual(e.start, 630)
        XCTAssertEqual(e.end, 720)
        XCTAssertFalse(e.endNextDay)
        XCTAssertFalse(e.allDay)
        XCTAssertEqual(e.hedges, [])
        XCTAssertFalse(e.unsure)
        XCTAssertNil(e.notice)
        XCTAssertFalse(e.passed)
        XCTAssertEqual(e.title, "Northbridge Hackathon")
        XCTAssertEqual(CaptureText.when(e, now: now, zone: zone), "Wed 11 Nov 10:30")
        // A printed weekday that matches changes nothing.
        XCTAssertEqual(resolve(raw(y: 2026, m: 11, d: 11, wd: 3, start: "10:30", end: "12:00")).hedges, [])
        // Start only: the end is missing, a note in the event, never a "?".
        let startOnly = resolve(raw(y: 2026, m: 11, d: 11, start: "10:30"))
        XCTAssertEqual(startOnly.hedges, [.endMissing])
        XCTAssertFalse(startOnly.unsure)
        XCTAssertNil(startOnly.notice)
    }

    func testNoYearThisYearNextYearAndPassed() {
        func noYear(_ m: Int, _ d: Int) -> CaptureEvent { resolve(raw(m: m, d: d)) }
        // Today or later: this year.
        XCTAssertEqual(noYear(10, 31).day, day(2026, 10, 31))
        XCTAssertEqual(noYear(10, 31).hedges, [])
        XCTAssertFalse(noYear(10, 31).passed)
        XCTAssertTrue(noYear(10, 31).allDay)
        XCTAssertEqual(noYear(10, 24).day, day(2026, 10, 24))
        XCTAssertFalse(noYear(10, 24).passed, "today, all day")
        // Earlier than 31 days ago: next year, and the year shows.
        XCTAssertEqual(noYear(1, 14).day, day(2027, 1, 14))
        XCTAssertEqual(noYear(1, 14).hedges, [.noYear])
        XCTAssertEqual(noYear(1, 14).notice, .noYear)
        XCTAssertTrue(noYear(1, 14).unsure)
        XCTAssertFalse(noYear(1, 14).dateQuestioned, "no_year is a notice, not a '?' on the date")
        XCTAssertEqual(CaptureText.when(noYear(1, 14), now: now, zone: zone), "Thu 14 Jan 2027")
        XCTAssertEqual(noYear(9, 2).day, day(2027, 9, 2))
        XCTAssertEqual(noYear(9, 2).hedges, [.noYear])
        XCTAssertFalse(noYear(9, 2).passed)
        // Within 31 days in the past: this year, passed.
        XCTAssertEqual(noYear(10, 16).day, day(2026, 10, 16))
        XCTAssertTrue(noYear(10, 16).passed)
        XCTAssertEqual(noYear(10, 16).hedges, [])
        XCTAssertEqual(noYear(9, 23).day, day(2026, 9, 23), "31 days ago")
        XCTAssertTrue(noYear(9, 23).passed)
        XCTAssertEqual(noYear(9, 22).day, day(2027, 9, 22), "32 days ago")
        XCTAssertEqual(noYear(9, 22).hedges, [.noYear])
    }

    func testPrintedWeekdayPicksTheYear() {
        // "Thursday 14 January": 14 Jan 2027 is a Thursday.
        let thursday = resolve(raw("Robotics society talk", m: 1, d: 14, wd: 4, start: "19:30"))
        XCTAssertEqual(thursday.day, day(2027, 1, 14))
        XCTAssertEqual(thursday.day?.isoWeekday, 4)
        XCTAssertEqual(thursday.hedges, [.noYear, .endMissing])
        XCTAssertFalse(thursday.dateQuestioned)
        XCTAssertEqual(CaptureText.when(thursday, now: now, zone: zone), "Thu 14 Jan 2027 at 19:30")
        // "Saturday 1 November": neither year's 1 Nov is a Saturday -> the usual rule (2026), date marked.
        let saturday = resolve(raw("Open day", m: 11, d: 1, wd: 6, start: "10:00", end: "16:00"))
        XCTAssertEqual(saturday.day, day(2026, 11, 1))
        XCTAssertEqual(saturday.hedges, [.weekdayMismatch])
        XCTAssertTrue(saturday.dateQuestioned)
        XCTAssertFalse(saturday.timeQuestioned)
        XCTAssertEqual(saturday.notice, .weekdayMismatch)
        // "Friday 16 October": the weekday names this year's date, which has passed.
        let friday = resolve(raw(m: 10, d: 16, wd: 5))
        XCTAssertEqual(friday.day, day(2026, 10, 16))
        XCTAssertTrue(friday.passed)
        XCTAssertEqual(friday.hedges, [])
        // A full date with the wrong weekday: the printed date is kept, marked.
        let full = resolve(raw(y: 2026, m: 11, d: 11, wd: 5, start: "10:30", end: "12:00"))
        XCTAssertEqual(full.day, day(2026, 11, 11))
        XCTAssertEqual(full.hedges, [.weekdayMismatch])
    }

    func testWeekdayOnly() {
        // "Saturday 10:00" read on Saturday at 14:02: today's has passed.
        let ten = resolve(raw("Hackathon", wd: 6, start: "10:00"))
        XCTAssertEqual(ten.day, day(2026, 10, 31))
        XCTAssertEqual(ten.hedges, [.weekdayOnly, .endMissing])
        XCTAssertEqual(ten.notice, .weekdayOnly)
        XCTAssertTrue(ten.unsure)
        XCTAssertFalse(ten.passed)
        let six = resolve(raw(wd: 6, start: "18:00", end: "20:00"))
        XCTAssertEqual(six.day, day(2026, 10, 24))
        XCTAssertEqual(six.hedges, [.weekdayOnly])
        // Today counts only when the start is at least 30 minutes ahead.
        XCTAssertEqual(resolve(raw(wd: 6, start: "14:31")).day, day(2026, 10, 31))
        XCTAssertEqual(resolve(raw(wd: 6, start: "14:32")).day, day(2026, 10, 24))
        // No time: today counts (the day has not ended).
        XCTAssertEqual(resolve(raw(wd: 6)).day, day(2026, 10, 24))
        XCTAssertEqual(resolve(raw(wd: 1, start: "09:00", end: "10:00")).day, day(2026, 10, 26))
        XCTAssertEqual(resolve(raw(wd: 5)).day, day(2026, 10, 30))
    }

    func testWeekdayWithADayOfTheMonthButNoMonth() {
        // "Mon 9th": the next date that is both a Monday and the 9th (Mon 9 Nov), marked because the month wasn't printed.
        let ninth = resolve(raw("Robotics talk", d: 9, wd: 1, start: "19:00", end: "20:30"))
        XCTAssertEqual(ninth.day, day(2026, 11, 9))
        XCTAssertEqual(ninth.hedges, [.dateUnclear])
        XCTAssertEqual(ninth.notice, .dateUnclear)
        XCTAssertTrue(ninth.dateQuestioned)
        XCTAssertTrue(ninth.unsure)
        // "Sat 7th" read on Saturday 24 Oct: Sat 7 Nov, not today.
        XCTAssertEqual(resolve(raw(d: 7, wd: 6)).day, day(2026, 11, 7))
        XCTAssertEqual(resolve(raw(d: 7, wd: 6)).hedges, [.dateUnclear])
        // Today counts when it is both, with the weekday's rule: the start at least 30 minutes ahead (no time: today).
        XCTAssertEqual(resolve(raw(d: 24, wd: 6, start: "18:00", end: "20:00")).day, day(2026, 10, 24))
        XCTAssertEqual(resolve(raw(d: 24, wd: 6)).day, day(2026, 10, 24))
        XCTAssertEqual(resolve(raw(d: 24, wd: 6, start: "14:20")).day, day(2027, 4, 24), "the next Saturday the 24th")
        // No such date within about 14 months: the day-of-month rule, and the day and date disagree.
        let thirtyFirst = resolve(raw(d: 31, wd: 4), now: at(2027, 1, 1, 10, 0))
        XCTAssertEqual(thirtyFirst.day, day(2027, 1, 31))
        XCTAssertEqual(thirtyFirst.hedges, [.weekdayMismatch, .dateUnclear])
        // His day still wins, with no hedge.
        XCTAssertEqual(resolve(raw(d: 9, wd: 1, start: "19:00", end: "20:30"), wearerDay: "friday").day, day(2026, 10, 30))
        XCTAssertEqual(resolve(raw(d: 9, wd: 1, start: "19:00", end: "20:30"), wearerDay: "friday").hedges, [])
    }

    func testRelativeWords() {
        let tomorrow = resolve(raw("Standup", rel: "tomorrow", start: "09:30", end: "09:45"))
        XCTAssertEqual(tomorrow.day, day(2026, 10, 25))
        XCTAssertEqual(tomorrow.hedges, [.relative])
        XCTAssertEqual(tomorrow.relativeWord, "tomorrow")
        XCTAssertEqual(tomorrow.notice, .relative)
        XCTAssertEqual(resolve(raw(rel: "tonight", start: "20:00", end: "23:00")).day, day(2026, 10, 24))
        XCTAssertEqual(resolve(raw(rel: "Today")).day, day(2026, 10, 24))
        XCTAssertEqual(resolve(raw(rel: "today")).relativeWord, "today")
        // "This weekend" read on a Saturday or a Sunday is today; read Monday to Friday, the coming Saturday.
        XCTAssertEqual(resolve(raw(rel: "this weekend")).day, day(2026, 10, 24), "Sat 24 Oct, not 31 Oct")
        XCTAssertEqual(resolve(raw(rel: "this weekend"), now: at(2026, 10, 25, 11, 0)).day, day(2026, 10, 25))
        XCTAssertEqual(resolve(raw(rel: "this weekend"), now: at(2026, 10, 21, 14, 2)).day, day(2026, 10, 24))
        XCTAssertEqual(resolve(raw(rel: "this weekend"), now: at(2026, 10, 26, 9, 0)).day, day(2026, 10, 31))
        XCTAssertEqual(resolve(raw(rel: "this weekend")).hedges, [.relative])
        // A printed weekday that disagrees with the word.
        XCTAssertEqual(resolve(raw(wd: 1, rel: "tomorrow")).hedges, [.weekdayMismatch, .relative])
    }

    // MARK: Times

    func testTimes() {
        // 22:00-02:00 ends the next day.
        let late = resolve(raw("Late show", y: 2026, m: 10, d: 31, start: "22:00", end: "02:00"))
        XCTAssertTrue(late.endNextDay)
        XCTAssertEqual(late.start, 1320)
        XCTAssertEqual(late.end, 120)
        XCTAssertEqual(late.hedges, [])
        let latePlan = make(late)
        XCTAssertEqual(latePlan?.start, utc("2026-10-31T22:00:00Z"))
        XCTAssertEqual(latePlan?.end, utc("2026-11-01T02:00:00Z"))
        // End == start: no end.
        let same = resolve(raw(y: 2026, m: 10, d: 31, start: "10:00", end: "10:00"))
        XCTAssertNil(same.end)
        XCTAssertFalse(same.endNextDay)
        XCTAssertEqual(same.hedges, [.endMissing])
        // Start only: 60 minutes, end_missing.
        let startOnly = resolve(raw("Kite Collective", y: 2026, m: 10, d: 31, start: "19:00"))
        XCTAssertNil(startOnly.end)
        XCTAssertEqual(startOnly.hedges, [.endMissing])
        XCTAssertEqual(make(startOnly)?.start, utc("2026-10-31T19:00:00Z"))
        XCTAssertEqual(make(startOnly)?.end, utc("2026-10-31T20:00:00Z"))
        // All day.
        let fair = resolve(raw("Winter craft fair", y: 2026, m: 11, d: 7, allDay: true))
        XCTAssertTrue(fair.allDay)
        XCTAssertNil(fair.start)
        XCTAssertNil(fair.end)
        XCTAssertEqual(fair.hedges, [])
        // One printed time in the end field is a deadline's or a to-do's time ("by 17:00"); a deadline has no missing end.
        let close = resolve(raw("Applications close", y: 2026, m: 11, d: 6, end: "17:00", kind: .deadline))
        XCTAssertEqual(close.start, 1020)
        XCTAssertNil(close.end)
        XCTAssertNil(close.until)
        XCTAssertEqual(close.hedges, [])
        let call = resolve(raw("Call the garage", y: 2026, m: 10, d: 26, end: "17:00", kind: .task))
        XCTAssertEqual(call.start, 1020)
        XCTAssertNil(call.end)
        XCTAssertNil(call.until)
        XCTAssertEqual(make(call, want: .reminder)?.notes, "Due 17:00. Added by Aster from a photo, Sat 24 Oct 14:02.")
        XCTAssertEqual(CaptureMemoryNote.text(call, want: .reminder),
                       "Added to reminders: Call the garage, Mon 26 Oct 2026 by 17:00 (from a photo).")
        // An event's lone end ("open until 18:00") is never its start: the event is all day, nothing to check, and the
        // printed end goes in the notes.
        let open = resolve(raw("Exhibition", y: 2026, m: 10, d: 31, end: "18:00", place: "Tate Modern"))
        XCTAssertNil(open.start)
        XCTAssertNil(open.end)
        XCTAssertEqual(open.until, 1080)
        XCTAssertTrue(open.allDay)
        XCTAssertEqual(open.hedges, [])
        XCTAssertFalse(open.unsure)
        XCTAssertFalse(open.passed)
        XCTAssertNil(CaptureText.timeRange(open))
        XCTAssertEqual(CapturePlanner.plan([open], want: .calendar), .confirm(open))
        let openPlan = make(open)
        XCTAssertEqual(openPlan?.allDay, true)
        XCTAssertEqual(openPlan?.start, utc("2026-10-31T00:00:00Z"))
        XCTAssertEqual(openPlan?.end, utc("2026-10-31T00:00:00Z"))
        XCTAssertNil(openPlan?.alarm)
        XCTAssertEqual(openPlan?.notes, "Added by Aster from a photo, Sat 24 Oct 14:02. Until 18:00 on the photo.")
        XCTAssertEqual(make(open, want: .reminder)?.notes,
                       "Until 18:00 · Tate Modern. Added by Aster from a photo, Sat 24 Oct 14:02.")
        let openNote = CaptureMemoryNote.text(open, want: .calendar)
        XCTAssertEqual(openNote, "Added to calendar: Exhibition, Sat 31 Oct 2026 until 18:00, Tate Modern (from a photo).")
        XCTAssertEqual(MemorySealer.sealImported(openNote), [])
        XCTAssertEqual(make(resolve(raw("Late opening", y: 2026, m: 10, d: 31, end: "24:00")))?.notes,
                       "Added by Aster from a photo, Sat 24 Oct 14:02. Until 24:00 on the photo.")
        // His start with it: the printed end is kept when it is later; otherwise the default hour.
        let openAt = resolve(raw("Exhibition", y: 2026, m: 10, d: 31, end: "18:00"), wearerTime: "4pm")
        XCTAssertEqual(openAt.start, 960)
        XCTAssertEqual(openAt.end, 1080)
        XCTAssertNil(openAt.until)
        XCTAssertEqual(openAt.hedges, [])
        let openLate = resolve(raw("Exhibition", y: 2026, m: 10, d: 31, end: "18:00"), wearerTime: "7pm")
        XCTAssertEqual(openLate.start, 1140)
        XCTAssertNil(openLate.end)
        XCTAssertNil(openLate.until)
        XCTAssertEqual(openLate.hedges, [.endMissing])
        // "24:00" as an end is midnight.
        let midnight = resolve(raw(y: 2026, m: 10, d: 31, start: "20:00", end: "24:00"))
        XCTAssertFalse(midnight.endNextDay)
        XCTAssertEqual(make(midnight)?.end, utc("2026-11-01T00:00:00Z"))
        XCTAssertEqual(CaptureText.timeRange(late), "22:00–02:00")
        XCTAssertEqual(CaptureText.timeRange(startOnly), "19:00")
        XCTAssertNil(CaptureText.timeRange(fair))
    }

    func testDSTEnd() {
        // Sun 25 Oct 01:30 happens twice in London: the first (BST) one.
        let bus = resolve(raw("Night bus", m: 10, d: 25, start: "01:30"))
        XCTAssertEqual(bus.day, day(2026, 10, 25))
        XCTAssertFalse(bus.passed)
        XCTAssertEqual(make(bus)?.start, utc("2026-10-25T00:30:00Z"))
        XCTAssertEqual(make(bus)?.end, utc("2026-10-25T01:30:00Z"), "60 minutes later")
        XCTAssertEqual(CaptureClock.instant(day(2026, 10, 25), minutes: 90, zone: zone), utc("2026-10-25T00:30:00Z"))
        XCTAssertEqual(CaptureClock.instant(day(2026, 10, 25), minutes: 570, zone: zone), utc("2026-10-25T09:30:00Z"))
        // Spring forward (Sun 28 Mar 2027): 01:30 does not exist and moves forward to 02:30 BST.
        XCTAssertEqual(CaptureClock.instant(day(2027, 3, 28), minutes: 90, zone: zone), utc("2027-03-28T01:30:00Z"))
        XCTAssertEqual(CaptureClock.instant(day(2027, 3, 28), minutes: 150, zone: zone), utc("2027-03-28T01:30:00Z"))
        XCTAssertEqual(CaptureClock.instant(day(2027, 3, 28), minutes: 30, zone: zone), utc("2027-03-28T00:30:00Z"))
        // The same rule in another zone: New York's autumn 01:30 (Sun 1 Nov 2026) is the EDT one.
        let ny = TimeZone(identifier: "America/New_York")!
        XCTAssertEqual(CaptureClock.instant(day(2026, 11, 1), minutes: 90, zone: ny), utc("2026-11-01T05:30:00Z"))
        XCTAssertEqual(CaptureClock.instant(day(2026, 3, 8), minutes: 150, zone: ny), utc("2026-03-08T07:30:00Z"))
        // Far from UTC (Auckland is UTC+13 in its summer): Sun 4 Apr 2027 02:30 happens twice, the first (NZDT) one;
        // Sun 26 Sep 2027 02:30 does not exist and moves forward to 03:30 NZDT.
        let auckland = TimeZone(identifier: "Pacific/Auckland")!
        XCTAssertEqual(CaptureClock.instant(day(2027, 4, 4), minutes: 150, zone: auckland), utc("2027-04-03T13:30:00Z"))
        XCTAssertEqual(CaptureClock.instant(day(2027, 9, 26), minutes: 150, zone: auckland), utc("2027-09-25T14:30:00Z"))
        XCTAssertEqual(CaptureClock.instant(day(2027, 1, 14), minutes: 600, zone: auckland), utc("2027-01-13T21:00:00Z"))
    }

    // MARK: Whose words win, and the reader's own doubts

    func testWearerWordsWin() {
        let printed = raw("Open day", m: 10, d: 31, wd: 6, start: "10:00", end: "18:00")
        let friday = resolve(printed, wearerDay: "friday")
        XCTAssertEqual(friday.day, day(2026, 10, 30))
        XCTAssertEqual(friday.start, 600, "the photo's time is kept")
        XCTAssertEqual(friday.end, 1080)
        XCTAssertEqual(friday.hedges, [])
        let nine = resolve(printed, wearerTime: "9am")
        XCTAssertEqual(nine.day, day(2026, 10, 31))
        XCTAssertEqual(nine.start, 540)
        XCTAssertEqual(nine.end, 1020, "the printed length is kept")
        XCTAssertEqual(nine.hedges, [])
        // His words clear the photo's doubts about that field only.
        let doubtful = raw(m: 11, d: 1, wd: 6, start: "10:00", confidence: .low)
        XCTAssertEqual(resolve(doubtful).hedges, [.weekdayMismatch, .timeUnclear, .endMissing])
        XCTAssertEqual(resolve(doubtful, wearerDay: "tomorrow").day, day(2026, 10, 25))
        XCTAssertEqual(resolve(doubtful, wearerDay: "tomorrow").hedges, [.timeUnclear, .endMissing])
        XCTAssertEqual(resolve(doubtful, wearerTime: "half four").start, 990)
        XCTAssertEqual(resolve(doubtful, wearerTime: "half four").hedges, [.weekdayMismatch, .endMissing])
        // "next saturday" said on a Saturday is a week ahead; "saturday" follows the printed-weekday rule.
        XCTAssertEqual(resolve(raw(start: "10:00"), wearerDay: "next saturday").day, day(2026, 10, 31))
        XCTAssertEqual(resolve(raw(start: "18:00"), wearerDay: "saturday").day, day(2026, 10, 24))
        XCTAssertEqual(resolve(printed, wearerDay: "2026-11-06").day, day(2026, 11, 6))
        // A time he said with no date anywhere: today when it is still ahead, else tomorrow.
        XCTAssertEqual(resolve(raw("Call the garage", kind: .task), wearerTime: "5pm").day, day(2026, 10, 24))
        XCTAssertEqual(resolve(raw("Call the garage", kind: .task), wearerTime: "9am").day, day(2026, 10, 25))
        // Words the parser can't read change nothing.
        XCTAssertEqual(resolve(printed, wearerDay: "someday", wearerTime: "soonish"), resolve(printed))
    }

    func testReaderDisagreeHedges() {
        let disagree = resolve(raw(m: 1, d: 14, iso: "2026-01-14"))
        XCTAssertEqual(disagree.day, day(2027, 1, 14))
        XCTAssertEqual(disagree.hedges, [.readerDisagree, .noYear])
        XCTAssertTrue(disagree.dateQuestioned)
        XCTAssertEqual(disagree.notice, .readerDisagree)
        XCTAssertEqual(resolve(raw(m: 1, d: 14, iso: "2027-01-14")).hedges, [.noYear])
        XCTAssertEqual(resolve(raw(y: 2026, m: 11, d: 11, iso: "2026-11-12", start: "10:30", end: "12:00")).hedges,
                       [.readerDisagree])
        XCTAssertEqual(resolve(raw(y: 2026, m: 11, d: 11, iso: "2026-11-11", start: "10:30", end: "12:00")).hedges, [])
        XCTAssertEqual(resolve(raw(y: 2026, m: 11, d: 11, iso: "2026-13-45", start: "10:30", end: "12:00")).hedges, [],
                       "an unreadable guess is ignored")
        // His day: no cross-check.
        XCTAssertEqual(resolve(raw(m: 1, d: 14, iso: "2026-01-14"), wearerDay: "friday").hedges, [])
        // No printed date parts, only the reader's guess: used, marked.
        let guess = resolve(raw(iso: "2026-11-03", start: "10:00", end: "11:00"))
        XCTAssertEqual(guess.day, day(2026, 11, 3))
        XCTAssertEqual(guess.hedges, [.dateUnclear])
    }

    func testReaderConfidenceAndRouteHedges() {
        // c: low marks the time when there is one, else the date.
        let lowTime = resolve(raw(y: 2026, m: 10, d: 31, start: "10:00", end: "12:00", confidence: .low))
        XCTAssertEqual(lowTime.hedges, [.timeUnclear])
        XCTAssertTrue(lowTime.timeQuestioned)
        XCTAssertFalse(lowTime.dateQuestioned)
        XCTAssertEqual(resolve(raw(y: 2026, m: 10, d: 31, confidence: .low)).hedges, [.dateUnclear])
        // The route's own hedges are kept, in the notice order.
        let route = resolve(raw(y: 2026, m: 10, d: 31, start: "10:00", end: "12:00",
                                hedges: [.placeUnclear, .timeUnclear, .titleUnclear]))
        XCTAssertEqual(route.hedges, [.timeUnclear, .titleUnclear, .placeUnclear])
        XCTAssertEqual(route.notice, .timeUnclear)
        // The day of the month only: the next such day, marked.
        let fifth = resolve(raw(d: 5))
        XCTAssertEqual(fifth.day, day(2026, 11, 5))
        XCTAssertEqual(fifth.hedges, [.dateUnclear])
        XCTAssertEqual(resolve(raw(d: 24)).day, day(2026, 10, 24), "today counts")
        XCTAssertEqual(resolve(raw(d: 31), now: at(2026, 11, 2, 9, 0)).day, day(2026, 12, 31), "November has no 31st")
        // Nothing dated: no day, and no date doubts.
        let ink = resolve(raw("Buy printer ink", kind: .task, confidence: .low))
        XCTAssertNil(ink.day)
        XCTAssertFalse(ink.allDay)
        XCTAssertEqual(ink.hedges, [])
        XCTAssertFalse(ink.passed)
        XCTAssertNil(resolve(raw(m: 11)).day, "a month alone is no date")
        XCTAssertNil(resolve(raw(m: 2, d: 30)).day, "never a real date")
        // Titles and places are cleaned (places as printed).
        let messy = resolve(raw("  KITE   COLLECTIVE\n", y: 2026, m: 11, d: 13, start: "19:00", place: "  THE   LEXINGTON "))
        XCTAssertEqual(messy.title, "Kite Collective")
        XCTAssertEqual(messy.place, "THE LEXINGTON")
        XCTAssertNil(resolve(raw(place: "   ")).place)
    }

    // MARK: The plan

    func testPlanner() {
        let a = resolve(raw("Hackathon", m: 10, d: 31, start: "10:00", end: "18:00"))
        let b = resolve(raw("Demo day", m: 11, d: 1, start: "14:00", end: "16:00"))
        let c = resolve(raw("Social", m: 11, d: 2, start: "18:30", end: "21:00"))
        let d = resolve(raw("Workshop", m: 11, d: 3, start: "09:00", end: "12:00"))
        let e = resolve(raw("Closing party", m: 11, d: 4, start: "20:00", end: "23:00"))
        XCTAssertEqual(CapturePlanner.plan([], want: .calendar), .problem(.noDate))
        XCTAssertEqual(CapturePlanner.plan([a], want: .calendar), .confirm(a))
        XCTAssertEqual(CapturePlanner.plan([c, a, b], want: .calendar), .choose([a, b, c], more: 0))
        XCTAssertEqual(CapturePlanner.plan([e, d, c, b, a], want: .calendar), .choose([a, b, c], more: 2))
        // Same day: all day first, then by start.
        let morning = resolve(raw("Breakfast talk", m: 10, d: 31, start: "08:00", end: "09:00"))
        let allDay = resolve(raw("Craft fair", m: 10, d: 31))
        XCTAssertEqual(CapturePlanner.plan([a, morning, allDay], want: .calendar), .choose([allDay, morning, a], more: 0))
        // Passed events never appear; with nothing upcoming, the latest passed date.
        let old1 = resolve(raw("Open day", m: 10, d: 16))
        let old2 = resolve(raw("Talk", m: 10, d: 20, start: "19:00", end: "20:00"))
        XCTAssertEqual(CapturePlanner.plan([old1, old2], want: .calendar), .problem(.passed(latest: day(2026, 10, 20))))
        XCTAssertEqual(CapturePlanner.plan([old1, a], want: .calendar), .confirm(a))
        let ended = resolve(raw("Brunch", rel: "today", start: "10:00", end: "12:00"))
        XCTAssertTrue(ended.passed, "today's event that already ended")
        XCTAssertFalse(resolve(raw("Late lunch", rel: "today", start: "13:30", end: "15:00")).passed, "still on")
        XCTAssertEqual(CapturePlanner.plan([ended], want: .reminder), .problem(.passed(latest: day(2026, 10, 24))))
        // Duplicates (same day and start, title Jaccard >= 0.5) merge into the first; their doubts join.
        let first = resolve(raw("Northbridge Hackathon", m: 10, d: 31, start: "10:00", end: "18:00"))
        let again = resolve(raw("NORTHBRIDGE HACKATHON 2026", m: 10, d: 31, start: "10:00", end: "17:00",
                                place: "Shoreditch Town Hall"))
        guard case .confirm(let one) = CapturePlanner.plan([first, again], want: .calendar) else {
            return XCTFail("duplicates merge into one")
        }
        XCTAssertEqual(one.title, "Northbridge Hackathon")
        XCTAssertEqual(one.end, 1080)
        XCTAssertEqual(one.place, "Shoreditch Town Hall", "a missing place is filled from the duplicate")
        XCTAssertEqual(one.hedges, [.timeUnclear], "the two ends disagree")
        // An all-day copy's printed end ("until 16:00") fills the first copy's too.
        let fair = resolve(raw("Craft fair", m: 10, d: 31))
        let fairUntil = resolve(raw("Craft fair", m: 10, d: 31, end: "16:00"))
        guard case .confirm(let fairOne) = CapturePlanner.plan([fair, fairUntil], want: .calendar) else {
            return XCTFail("one fair")
        }
        XCTAssertEqual(fairOne.until, 960)
        XCTAssertEqual(fairOne.hedges, [])
        // Different titles at the same time stay apart.
        let other = resolve(raw("Robotics talk", m: 10, d: 31, start: "10:00", end: "11:00"))
        XCTAssertEqual(CapturePlanner.plan([first, other], want: .calendar), .choose([first, other], more: 0))
        // Reminders: nothing dated -> an undated reminder; a calendar can't take one.
        let ink = resolve(raw("Buy printer ink", kind: .task))
        XCTAssertEqual(CapturePlanner.plan([ink], want: .reminder), .undated(ink))
        XCTAssertEqual(CapturePlanner.plan([ink], want: .calendar), .problem(.noDate))
        XCTAssertEqual(CapturePlanner.plan([ink, a], want: .reminder), .confirm(a), "a dated item comes first")
    }

    func testPlanFeedsAskOrAdd() {
        let clear = CapturePlanner.plan([resolve(raw("Hackathon", m: 10, d: 31, start: "10:00", end: "18:00"))], want: .calendar)
        XCTAssertEqual(clear.upcoming, 1)
        XCTAssertFalse(clear.hedged)
        XCTAssertTrue(clear.hasDate)
        XCTAssertEqual(clear.events.count, 1)
        XCTAssertEqual(CaptureAskOrAdd.decide(CaptureAskOrAddInput(upcoming: clear.upcoming, hedged: clear.hedged,
                                                                   hasDate: clear.hasDate)), .addNow)
        // A start-only poster still goes in at once: a missing end is not a doubt.
        let startOnly = CapturePlanner.plan([resolve(raw("Kite Collective", m: 11, d: 13, start: "19:00"))], want: .calendar)
        XCTAssertFalse(startOnly.hedged)
        let hedged = CapturePlanner.plan([resolve(raw("Talk", m: 1, d: 14, start: "19:30"))], want: .calendar)
        XCTAssertTrue(hedged.hedged)
        XCTAssertEqual(CaptureAskOrAdd.decide(CaptureAskOrAddInput(upcoming: hedged.upcoming, hedged: hedged.hedged,
                                                                   hasDate: hedged.hasDate)), .ask)
        let several = CapturePlanner.plan([resolve(raw("A", m: 10, d: 31)), resolve(raw("B c", m: 11, d: 1)),
                                           resolve(raw("C d", m: 11, d: 2)), resolve(raw("D e", m: 11, d: 3))],
                                          want: .calendar)
        XCTAssertEqual(several.upcoming, 4)
        XCTAssertEqual(several.events.count, 3)
        let undated = CapturePlanner.plan([resolve(raw("Buy printer ink", kind: .task))], want: .reminder)
        XCTAssertFalse(undated.hasDate)
        XCTAssertEqual(undated.upcoming, 0)
        XCTAssertEqual(CapturePlanner.plan([], want: .calendar).events, [])
    }

    // MARK: What gets written (design §2.8)

    func testWritePlans() {
        let event = resolve(raw("NORTHBRIDGE HACKATHON", m: 10, d: 31, start: "10:00", end: "18:00",
                                place: "Shoreditch Town Hall"))
        XCTAssertEqual(event.title, "Northbridge Hackathon")
        guard let cal = make(event) else { return XCTFail("a dated event is written") }
        XCTAssertEqual(cal.want, .calendar)
        XCTAssertEqual(cal.title, "Northbridge Hackathon")
        XCTAssertEqual(cal.place, "Shoreditch Town Hall")
        XCTAssertEqual(cal.day, day(2026, 10, 31))
        XCTAssertFalse(cal.allDay)
        XCTAssertEqual(cal.start, utc("2026-10-31T10:00:00Z"))
        XCTAssertEqual(cal.end, utc("2026-10-31T18:00:00Z"))
        XCTAssertEqual(cal.alarm, .relative(-3600))
        XCTAssertNil(cal.due)
        XCTAssertEqual(cal.notes, "Added by Aster from a photo, Sat 24 Oct 14:02.")
        // The alert setting (Settings › Personal, D7).
        XCTAssertEqual(make(event, alert: .atTime)?.alarm, .relative(0))
        XCTAssertEqual(make(event, alert: .dayBefore)?.alarm, .relative(-86_400))
        XCTAssertNil(make(event, alert: .off)?.alarm)
        // All day: no alarm.
        let fair = resolve(raw("Winter craft fair", m: 11, d: 7, allDay: true))
        XCTAssertEqual(make(fair)?.allDay, true)
        XCTAssertNil(make(fair)?.alarm)
        XCTAssertEqual(make(fair)?.start, utc("2026-11-07T00:00:00Z"))
        XCTAssertEqual(make(fair)?.end, utc("2026-11-07T00:00:00Z"))
        // A deadline alerts at 09:00 the day before, timed or not.
        let close = resolve(raw("Applications close", m: 11, d: 6, allDay: true, kind: .deadline))
        XCTAssertEqual(make(close)?.alarm, .absolute(utc("2026-11-05T09:00:00Z")))
        let closeAt = resolve(raw("Applications close", m: 11, d: 6, start: "17:00", kind: .deadline))
        XCTAssertEqual(make(closeAt)?.start, utc("2026-11-06T17:00:00Z"))
        XCTAssertEqual(make(closeAt)?.end, utc("2026-11-06T17:00:00Z"), "a deadline is a moment")
        XCTAssertEqual(make(closeAt)?.alarm, .absolute(utc("2026-11-05T09:00:00Z")))
        XCTAssertNil(make(close, alert: .off)?.alarm)
        // Reminders: due 1 h before a timed event, 09:00 on a date, none undated; one alarm at the due time.
        guard let remind = make(event, want: .reminder) else { return XCTFail("a reminder is written") }
        XCTAssertEqual(remind.want, .reminder)
        XCTAssertEqual(remind.due?.day, day(2026, 10, 31))
        XCTAssertEqual(remind.due?.minutes, 540)
        XCTAssertEqual(remind.due?.instant, utc("2026-10-31T09:00:00Z"))
        XCTAssertEqual(remind.alarm, .absolute(utc("2026-10-31T09:00:00Z")))
        XCTAssertNil(remind.start)
        XCTAssertNil(remind.end)
        XCTAssertEqual(remind.notes, "Event 10:00–18:00 · Shoreditch Town Hall. Added by Aster from a photo, Sat 24 Oct 14:02.")
        let dueComponents = remind.due?.components
        XCTAssertEqual(dueComponents?.year, 2026)
        XCTAssertEqual(dueComponents?.month, 10)
        XCTAssertEqual(dueComponents?.day, 31)
        XCTAssertEqual(dueComponents?.hour, 9)
        XCTAssertEqual(dueComponents?.minute, 0)
        let remindClose = make(close, want: .reminder)
        XCTAssertEqual(remindClose?.due?.day, day(2026, 11, 6))
        XCTAssertEqual(remindClose?.due?.minutes, 540)
        XCTAssertEqual(remindClose?.due?.instant, utc("2026-11-06T09:00:00Z"))
        let early = make(resolve(raw("Early train", m: 10, d: 31, start: "00:30", end: "01:30")), want: .reminder)
        XCTAssertEqual(early?.due?.day, day(2026, 10, 30), "1 h before crosses midnight")
        XCTAssertEqual(early?.due?.minutes, 1410)
        XCTAssertEqual(early?.due?.instant, utc("2026-10-30T23:30:00Z"))
        let ink = resolve(raw("Buy printer ink", kind: .task))
        let remindInk = make(ink, want: .reminder)
        XCTAssertNotNil(remindInk)
        XCTAssertNil(remindInk?.due)
        XCTAssertNil(remindInk?.alarm)
        XCTAssertNil(remindInk?.due?.components)
        XCTAssertEqual(remindInk?.notes, "Added by Aster from a photo, Sat 24 Oct 14:02.")
        XCTAssertNil(make(ink, want: .calendar), "a calendar event needs a date")
        // The notes carry the hedge sentences after the provenance.
        let talk = resolve(raw("Robotics society talk", m: 1, d: 14, start: "19:30"))
        XCTAssertEqual(make(talk)?.notes,
                       "Added by Aster from a photo, Sat 24 Oct 14:02. Year not on the photo. End time not on the photo.")
        let standup = resolve(raw("Standup", rel: "tomorrow", start: "09:30", end: "09:45"))
        XCTAssertEqual(make(standup)?.notes, "Added by Aster from a photo, Sat 24 Oct 14:02. The photo said \"tomorrow\".")
        for hedge in CaptureHedge.allCases {
            let sentence = hedge.noteSentence(relativeWord: "tomorrow")
            XCTAssertTrue(sentence.hasSuffix("."), hedge.rawValue)
            XCTAssertFalse(sentence.isEmpty, hedge.rawValue)
        }
        // Titles: ALL CAPS -> title case only past 4 letters; cut at a word to 60 characters.
        XCTAssertEqual(CaptureText.display("  NORTHBRIDGE   HACKATHON \n"), "Northbridge Hackathon")
        XCTAssertEqual(CaptureText.display("BBQ"), "BBQ")
        XCTAssertEqual(CaptureText.display("Kite Collective"), "Kite Collective")
        XCTAssertEqual(CaptureText.display("DON'T MISS: ST. MARY'S FAIR"), "Don't Miss: St. Mary's Fair")
        let long = "The Annual Northbridge Community Hackathon and Maker Fair Weekend Edition"
        XCTAssertEqual(CaptureText.display(long), "The Annual Northbridge Community Hackathon and Maker Fair")
        XCTAssertEqual(CaptureText.display(String(repeating: "x", count: 70)), String(repeating: "x", count: 60))
        XCTAssertEqual(make(resolve(raw(long, m: 10, d: 31)))?.title, "The Annual Northbridge Community Hackathon and Maker Fair")
    }

    func testAlarmsAndDueTimesAreNeverInThePast() {
        func plan(_ e: CaptureEvent, want: CaptureWant = .calendar, alert: CaptureAlert = .hourBefore,
                  now: Date) -> CaptureWritePlan? {
            CaptureWritePlan.make(e, want: want, now: now, zone: zone, alert: alert)
        }
        // A deadline captured after 09:00 the day before (Thu 5 Nov 14:00): 1 hour before its time, or 09:00 on the day.
        let thursday = at(2026, 11, 5, 14, 0)
        let closeAt = resolve(raw("Applications close", y: 2026, m: 11, d: 6, start: "17:00", kind: .deadline), now: thursday)
        XCTAssertEqual(plan(closeAt, now: thursday)?.alarm, .absolute(utc("2026-11-06T16:00:00Z")))
        let close = resolve(raw("Applications close", y: 2026, m: 11, d: 6, allDay: true, kind: .deadline), now: thursday)
        XCTAssertEqual(plan(close, now: thursday)?.alarm, .absolute(utc("2026-11-06T09:00:00Z")))
        XCTAssertNil(plan(close, alert: .off, now: thursday)?.alarm, "None stays none")
        XCTAssertNil(plan(closeAt, alert: .off, now: thursday)?.alarm)
        // On the day at 16:30: the timed one alerts at its time; the all-day one has nothing left to alert.
        let friday = at(2026, 11, 6, 16, 30)
        XCTAssertEqual(plan(closeAt, now: friday)?.alarm, .absolute(utc("2026-11-06T17:00:00Z")))
        XCTAssertNil(plan(close, now: friday)?.alarm)
        // A timed event too soon for its alert: 1 hour before, else at the time.
        let soon = resolve(raw("Talk", rel: "today", start: "14:45", end: "15:30"))
        XCTAssertEqual(make(soon)?.alarm, .relative(0), "13:45 has passed")
        XCTAssertEqual(make(soon, alert: .atTime)?.alarm, .relative(0))
        XCTAssertNil(make(soon, alert: .off)?.alarm)
        let standup = resolve(raw("Standup", rel: "tomorrow", start: "09:30", end: "09:45"))
        XCTAssertEqual(make(standup, alert: .dayBefore)?.alarm, .relative(-3_600), "a day before has passed")
        XCTAssertEqual(make(standup)?.alarm, .relative(-3_600))
        // A reminder: due 1 hour before while that is ahead, else at the start; a due time that has passed rings nothing.
        guard let remindSoon = make(soon, want: .reminder) else { return XCTFail("a reminder is written") }
        XCTAssertEqual(remindSoon.due?.day, day(2026, 10, 24))
        XCTAssertEqual(remindSoon.due?.minutes, 885)
        XCTAssertEqual(remindSoon.due?.instant, at(2026, 10, 24, 14, 45))
        XCTAssertEqual(remindSoon.alarm, .absolute(at(2026, 10, 24, 14, 45)))
        let fairToday = make(resolve(raw("Craft fair", rel: "today")), want: .reminder)
        XCTAssertEqual(fairToday?.due?.minutes, 540)
        XCTAssertNil(fairToday?.alarm, "09:00 today has passed")
    }

    func testMemoryNoteText() {
        let event = resolve(raw("Northbridge Hackathon", m: 10, d: 31, start: "10:00", end: "18:00",
                                place: "Shoreditch Town Hall"))
        // "at" keeps the year and the time apart: "2026 10" would read as an account number to the vault's sealer.
        let plain = CaptureMemoryNote.text(event, want: .calendar)
        XCTAssertEqual(plain,
                       "Added to calendar: Northbridge Hackathon, Sat 31 Oct 2026 at 10:00–18:00, Shoreditch Town Hall (from a photo).")
        XCTAssertEqual(MemorySealer.sealImported(plain), [], "nothing in a plain note is sealed")
        XCTAssertEqual(CaptureMemoryNote.text(event, want: .reminder),
                       "Added to reminders: Northbridge Hackathon, Sat 31 Oct 2026 at 10:00–18:00, Shoreditch Town Hall (from a photo).")
        XCTAssertEqual(CaptureMemoryNote.text(resolve(raw("Winter craft fair", m: 11, d: 7, allDay: true)), want: .calendar),
                       "Added to calendar: Winter craft fair, Sat 7 Nov 2026 (from a photo).")
        XCTAssertEqual(CaptureMemoryNote.text(resolve(raw("Kite Collective", m: 11, d: 13, start: "19:00")), want: .calendar),
                       "Added to calendar: Kite Collective, Fri 13 Nov 2026 at 19:00 (from a photo).")
        XCTAssertEqual(CaptureMemoryNote.text(resolve(raw("Applications close", m: 11, d: 6, start: "17:00", kind: .deadline)),
                                              want: .calendar),
                       "Added to calendar: Applications close, Fri 6 Nov 2026 by 17:00 (from a photo).")
        XCTAssertEqual(CaptureMemoryNote.text(resolve(raw("Buy printer ink", kind: .task)), want: .reminder),
                       "Added to reminders: Buy printer ink (from a photo).")
        // Bounded by the vault's voice limit.
        let longest = resolve(raw(String(repeating: "Word ", count: 20), m: 10, d: 31, start: "22:00", end: "02:00",
                                  place: String(repeating: "Hall ", count: 20)))
        XCTAssertLessThanOrEqual(CaptureMemoryNote.text(longest, want: .reminder).count, MemoryLimits.voiceText)
        // A 9-digit reference stays whole, so the vault's imported-text sealer seals it.
        let ticket = resolve(raw("Eurostar booking ref 482913765", y: 2026, m: 11, d: 20, start: "08:01", end: "10:30"))
        let note = CaptureMemoryNote.text(ticket, want: .calendar)
        XCTAssertTrue(note.contains("482913765"))
        let spans = MemorySealer.sealImported(note)
        XCTAssertFalse(spans.isEmpty)
        let chars = Array(note)
        XCTAssertTrue(spans.contains { String(chars[$0.start..<$0.end]).contains("482913765") })
    }

    func testPrivacyClass() {
        // Health, an address or sealed digits: private (MemorySealer.isPrivate, the model note's own rule).
        XCTAssertTrue(resolve(raw("Dentist check-up", m: 11, d: 3, start: "10:00", end: "10:30")).isPrivate)
        XCTAssertTrue(resolve(raw("Flat viewing", m: 11, d: 3, start: "10:00", end: "10:30", place: "12 Baker Street")).isPrivate)
        XCTAssertTrue(resolve(raw("Eurostar booking ref 482913765", m: 11, d: 20)).isPrivate)
        XCTAssertFalse(resolve(raw("Northbridge Hackathon", m: 10, d: 31, place: "Shoreditch Town Hall")).isPrivate)
        let event = resolve(raw("Flat viewing", m: 11, d: 3, place: "12 Baker Street"))
        XCTAssertEqual(event.isPrivate, CaptureMessage.isPrivate(title: event.title, place: event.place))
    }

    func testNoteItemForTheModelNote() {
        let event = resolve(raw("Northbridge Hackathon", m: 10, d: 31, start: "10:00", end: "18:00",
                                place: "Shoreditch Town Hall"))
        XCTAssertEqual(event.noteItem(now: now, zone: zone),
                       CaptureNoteItem(title: "Northbridge Hackathon", when: "Sat 31 Oct 10:00", place: "Shoreditch Town Hall"))
        XCTAssertEqual(resolve(raw("Applications close", m: 11, d: 6, allDay: true, kind: .deadline)).noteItem(now: now, zone: zone).when,
                       "Fri 6 Nov")
        XCTAssertEqual(resolve(raw("Buy printer ink", kind: .task)).noteItem(now: now, zone: zone).when, "")
        // The note the model gets names the title and when, never the place (C2's rule).
        let note = CaptureMessage.addedNote([event.noteItem(now: now, zone: zone)], want: .calendar, offRecord: false)
        XCTAssertTrue(note.contains("\"Northbridge Hackathon\" on Sat 31 Oct 10:00"))
        XCTAssertFalse(note.contains("Shoreditch"))
    }
}
