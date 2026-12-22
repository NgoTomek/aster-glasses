// Wave 2 leave-now L3 (docs/wave2/leave-now-design.md §6.3-§6.4, critique B4, B5, B6, B14): the trips and the place
// rules. The next located event within 4 h from the calendar mirror and the timetable; every skip rule and its counter;
// pending invitations and excluded calendars; hybrid events; timetable rooms stripped to the building, then the campus;
// the timetable-calendar merge that carries the calendar's coordinate (skip first, merge second); spoken notes and hedges;
// a locked, empty read; the events he is already at (the back-to-back rule); vague places; the search overlap rule; the
// trip key. Synthetic events and public-landmark coordinates only. Nothing here is hardware-verified.

import CryptoKit
import XCTest

final class LeaveTripsTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026: the first weekday after the UK clocks went back, so London wall time is UTC.
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    private let kingsCross = LeaveCoordinate(51.5308, -0.1238)

    private func t(_ hhmm: String, on day: LocalDay? = nil) -> Date { (day ?? monday).at(hhmm, in: london)! }

    private func iso(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

    private func event(_ id: String, _ title: String, _ start: String, _ end: String? = nil, location: String? = "Bush House",
                       on day: LocalDay? = nil) -> LeaveCalendarEvent {
        let s = t(start, on: day)
        return LeaveCalendarEvent(id: id, title: title, start: s, end: end.map { t($0, on: day) } ?? s.addingTimeInterval(3600),
                                  location: location)
    }

    private func occurrence(_ title: String, _ start: String, _ end: String, location: String?, entry: UUID = UUID(),
                            reason: CheckReason? = nil, note: ScheduleNoteValue? = nil, on day: LocalDay? = nil) -> ScheduleOccurrence {
        // As ScheduleResolver builds them: any check reason (a note is `.note`) hedges the occurrence.
        let why = reason ?? (note == nil ? nil : .note)
        return ScheduleOccurrence(start: t(start, on: day), end: t(end, on: day), title: title, location: location,
                                  source: .timetable, hedged: why != nil, checkReason: why, note: note, entryId: entry,
                                  zoneId: "Europe/London")
    }

    private func read(_ calendar: [LeaveCalendarEvent] = [], timetable: [ScheduleOccurrence] = [],
                      previous: [LeaveCalendarEvent] = [], locked: Bool = false, excluded: Set<String> = [],
                      now: Date) -> LeaveTripsRead {
        LeaveTrips.trips(calendar: calendar, timetable: timetable, previousCalendar: previous, protectedDataAvailable: !locked,
                         excludedCalendarIds: excluded, now: now, zone: london)
    }

    private func count(_ r: LeaveTripsRead, _ skip: LeaveTripSkip) -> Int { r.skipped[skip, default: 0] }

    /// The trip at `index`, or a recorded failure (never a crash that would stop the whole hostless run).
    private func at(_ r: LeaveTripsRead, _ index: Int, file: StaticString = #filePath, line: UInt = #line) throws -> LeaveTrip {
        try XCTUnwrap(r.trips.indices.contains(index) ? r.trips[index] : nil, "no trip \(index) in \(r.trips.map(\.title))",
                      file: file, line: line)
    }

    // MARK: - The next trip

    func testNextLocatedEventWithinFourHours() {
        let now = t("08:00")
        let r = read([
            event("a", "ML lecture", "10:00", "11:00"),
            event("b", "Seminar", "09:30", "10:30", location: "Somerset House"),
            event("c", "Dinner", "12:01", location: "Dishoom Covent Garden"),       // 4 h 1 min away: past the horizon
            event("d", "Breakfast", "07:50", "08:30", location: "Pret, Strand"),   // started exactly 10 min ago
            event("e", "Standup", "07:51", "08:15"),                                // started 9 min ago: still a trip
            event("f", "Office hours", "12:00", location: "Strand Building"),      // exactly 4 h away: inside
            event("g", "Call", "08:30", location: "Zoom"),                         // online: never a trip
        ], now: now)
        XCTAssertEqual(r.trips.map(\.title), ["Standup", "Seminar", "ML lecture", "Office hours"])
        XCTAssertEqual(r.trips.first?.start, t("07:51"), "the first located trip by start")
        XCTAssertEqual(r.trips.first?.source, .calendar)
        XCTAssertEqual(r.trips.first?.placeText, "Bush House")
        XCTAssertFalse(r.lockedEmpty)

        // UK clocks go back on Sun 25 Oct 2026 (02:00 BST -> 01:00 GMT): the horizon is 4 h of real time, not of wall
        // clock. From 00:30 BST, 03:30 GMT is 4 h away; 04:00 GMT is 4 h 30 min away (3 h 30 min of wall clock).
        let night = iso("2026-10-24T23:30:00Z")
        let dst = read([
            LeaveCalendarEvent(id: "x", title: "Night bus", start: iso("2026-10-25T03:30:00Z"), end: iso("2026-10-25T04:00:00Z"),
                               location: "Trafalgar Square"),
            LeaveCalendarEvent(id: "y", title: "Early train", start: iso("2026-10-25T04:00:00Z"), end: iso("2026-10-25T05:00:00Z"),
                               location: "King's Cross"),
        ], now: night)
        XCTAssertEqual(dst.trips.map(\.title), ["Night bus"])

        // Same start: on a weekday the timetable copy ranks first, at the weekend the calendar's (ScheduleResolver.rank).
        let weekday = read([event("cal", "Gym class", "10:00", location: "PureGym Holborn")],
                           timetable: [occurrence("Algorithms", "10:00", "11:00", location: "Bush House (S) 2.01")], now: now)
        XCTAssertEqual(weekday.trips.map(\.source), [.timetable, .calendar])
        let saturday = LocalDay(year: 2026, month: 10, day: 31)
        let weekend = read([event("cal", "Gym class", "10:00", location: "PureGym Holborn", on: saturday)],
                           timetable: [occurrence("Algorithms", "10:00", "11:00", location: "Bush House (S) 2.01", on: saturday)],
                           now: t("08:00", on: saturday))
        XCTAssertEqual(weekend.trips.map(\.source), [.calendar, .timetable])
    }

    // MARK: - Skips

    func testSkipsOnlineAllDayDeclinedCancelledFreeAndBirthdays() {
        let now = t("08:00")
        var allDay = event("1", "Reading week", "00:00", "23:59")
        allDay.allDay = true
        var birthday = event("2", "Sam's birthday", "09:00")
        birthday.isBirthday = true
        var holiday = event("3", "Bank holiday", "09:00")
        holiday.isHolidaySubscription = true
        var cancelled = event("4", "Tutorial", "09:00")
        cancelled.status = .canceled
        var declined = event("5", "Faculty mixer", "09:00")
        declined.myParticipantStatus = .declined
        var free = event("6", "Drop-in hours", "09:00", location: "Strand Building")
        free.availabilityFree = true
        var freeWithGeo = event("7", "Open studio", "09:15", location: "Somerset House")
        freeWithGeo.availabilityFree = true
        freeWithGeo.geo = LeaveCoordinate(51.5110, -0.1174)
        let zoomNamed = event("8", "Supervision", "09:00", location: "Zoom")
        let link = event("9", "Reading group", "09:00", location: "https://uni.zoom.us/j/123456")
        var teamsHost = event("10", "Project sync", "09:00", location: "")
        teamsHost.urlHost = "teams.microsoft.com"
        let teamsNamed = event("11", "Committee", "09:00", location: "Microsoft Teams Meeting")
        let blank = event("12", "Think time", "09:00", location: "  ")
        let none = event("13", "Focus", "09:00", location: nil)
        // A university timetable ICS lives in a subscription calendar: kept.
        var timetableICS = event("14", "Algorithms", "09:30", location: "Bush House (S) 2.01")
        timetableICS.calendarId = "ics-uni-timetable"
        var tentative = event("15", "Guest lecture", "09:45", location: "Strand Building")
        tentative.myParticipantStatus = .tentative

        let r = read([allDay, birthday, holiday, cancelled, declined, free, freeWithGeo, zoomNamed, link, teamsHost, teamsNamed,
                      blank, none, timetableICS, tentative], now: now)
        XCTAssertEqual(r.trips.map(\.title), ["Open studio", "Algorithms", "Guest lecture"])
        XCTAssertEqual(r.trips.first?.geo, LeaveCoordinate(51.5110, -0.1174), "free with a structured geo is kept")
        XCTAssertEqual(count(r, .allDay), 1)
        XCTAssertEqual(count(r, .birthday), 1)
        XCTAssertEqual(count(r, .holiday), 1)
        XCTAssertEqual(count(r, .cancelled), 1)
        XCTAssertEqual(count(r, .declined), 1)
        XCTAssertEqual(count(r, .free), 1)
        XCTAssertEqual(count(r, .online), 4)
        XCTAssertEqual(count(r, .noPlace), 2)
        XCTAssertEqual(count(r, .pending), 0)
        XCTAssertEqual(count(r, .excluded), 0)

        // The probe event carries codes and counts only, under design §9's names (the engine adds `trigger`).
        let log = r.logData
        XCTAssertEqual(Set(log.keys), ["count", "calendar", "timetable", "earlier", "ask_only", "merged", "locked_empty",
                                       "skipped_all_day", "skipped_birthday", "skipped_holiday", "skipped_excluded",
                                       "skipped_cancelled", "skipped_declined", "skipped_pending", "skipped_online",
                                       "skipped_free", "skipped_no_place"])
        XCTAssertEqual(log["count"], .int(3))
        XCTAssertEqual(log["calendar"], .int(3))
        XCTAssertEqual(log["timetable"], .int(0))
        XCTAssertEqual(log["skipped_online"], .int(4))
        XCTAssertEqual(log["skipped_no_place"], .int(2))
        XCTAssertEqual(log["skipped_all_day"], .int(1))
        XCTAssertEqual(log["skipped_declined"], .int(1))
        XCTAssertEqual(log["skipped_free"], .int(1))
        XCTAssertEqual(log["skipped_pending"], .int(0))
        XCTAssertEqual(log["locked_empty"], .bool(false))
        for (key, value) in log {
            if case .string = value { XCTFail("leave_trips.\(key) must not carry text") }
        }

        XCTAssertTrue(LeaveTrips.isOnline(zoomNamed))
        XCTAssertTrue(LeaveTrips.isOnline(link))
        XCTAssertTrue(LeaveTrips.isOnline(teamsHost))
        XCTAssertTrue(LeaveTrips.isOnline(teamsNamed))
        XCTAssertFalse(LeaveTrips.isOnline(blank), "no place at all is not an online event")
        XCTAssertFalse(LeaveTrips.isOnline(timetableICS))
        for named in ["Google Meet", "Webex", "FaceTime", "Online", "Virtual", "Phone call", "www.example.com/room", "Zoom Meeting",
                      "Microsoft Teams", "Zoom Meeting ID: 812 3456 7890", "Phone: 020 7946 0000", "Call"] {
            XCTAssertTrue(LeaveTrips.isOnline(event("o", "Chat", "09:00", location: named)), named)
        }
        // A call word inside a real place is not a call: only a whole call name, a link or a call host is.
        for physical in ["Meeting Room 3, Bush House", "iPhone repair, Regent Street", "Meet at King's Cross, under the clock",
                         "Meet outside Bush House", "Virtual Reality Lab, Bush House", "Teams Room 4.01, Bush House",
                         "Meet & Greet, Somerset House", "Online Learning Centre, Strand Building", "Phone shop, Oxford Street",
                         "Zoom Room, Bush House"] {
            XCTAssertFalse(LeaveTrips.isOnline(event("p", "Chat", "09:00", location: physical)), physical)
        }
        let meet = read([event("k", "Walk", "09:00", location: "Meet at King's Cross, under the clock")], now: now)
        XCTAssertEqual(meet.trips.map(\.placeText), ["Meet at King's Cross, under the clock"], "a real place is a trip")
        XCTAssertEqual(count(meet, .online), 0)
        // A structured geo is never online, whatever the text says.
        var zoomWithGeo = event("g", "Studio session", "09:50", location: "Zoom")
        zoomWithGeo.geo = LeaveCoordinate(51.5110, -0.1174)
        XCTAssertFalse(LeaveTrips.isOnline(zoomWithGeo))
        XCTAssertEqual(read([zoomWithGeo], now: now).trips.map(\.geo), [LeaveCoordinate(51.5110, -0.1174)])
    }

    func testPendingInvitationAndExcludedCalendarSkipped() throws {
        let now = t("08:00")
        var pending = event("p", "Lab social", "09:00", location: "The Strand")
        pending.myParticipantStatus = .pending
        var shared = event("s", "Partner's dentist", "09:30", location: "Harley Street")
        shared.calendarId = "shared-partner"
        var accepted = event("a", "Lab meeting", "10:00", location: "Bush House")
        accepted.myParticipantStatus = .accepted
        var mine = event("m", "Tutorial", "10:30", location: "Strand Building")
        mine.calendarId = "personal"

        let r = read([pending, shared, accepted, mine], excluded: ["shared-partner"], now: now)
        XCTAssertEqual(r.trips.map(\.title), ["Lab meeting", "Tutorial"])
        XCTAssertEqual(count(r, .pending), 1)
        XCTAssertEqual(count(r, .excluded), 1)

        // Not excluded: the shared calendar's event is a trip again (the default is every calendar but birthdays and
        // holiday subscriptions).
        XCTAssertEqual(read([pending, shared, accepted, mine], now: now).trips.map(\.title),
                       ["Partner's dentist", "Lab meeting", "Tutorial"])

        // A pending invitation never merges into the timetable, so it never lends its place or confirms a hedge.
        var invite = event("i", "Algorithms", "11:00", "12:00", location: "Bush House")
        invite.myParticipantStatus = .pending
        invite.geo = bushHouse
        let lone = read([invite], timetable: [occurrence("Algorithms", "11:00", "12:00", location: "Bush House (S) 2.01",
                                                         reason: .weeks)], now: now)
        XCTAssertEqual(lone.trips.count, 1)
        XCTAssertNil(try at(lone, 0).geo)
        XCTAssertTrue(try at(lone, 0).askOnly)
        XCTAssertEqual(lone.merged, 0)
    }

    func testHybridEventWithAddressIsKept() {
        let now = t("08:00")
        var hybrid = event("h", "Reading group", "09:00", location: "Bush House, 30 Aldwych")
        hybrid.hasMeetingLink = true
        let both = event("b", "Supervision", "09:30", location: "Bush House (S) 2.01; Microsoft Teams Meeting")
        var hostOnly = event("z", "Lab sync", "10:00", location: "Strand Building")
        hostOnly.urlHost = "uni.zoom.us"
        var linkOnly = event("l", "Online seminar", "10:30", location: "")
        linkOnly.hasMeetingLink = true

        let r = read([hybrid, both, hostOnly, linkOnly], now: now)
        XCTAssertEqual(r.trips.map(\.title), ["Reading group", "Supervision", "Lab sync"])
        XCTAssertEqual(r.trips.map(\.placeText), ["Bush House, 30 Aldwych", "Bush House (S) 2.01", "Strand Building"],
                       "the place as written; only the call part of a two-part location goes")
        XCTAssertEqual(count(r, .online), 1)

        // The notes are never kept: only whether they hold a meeting link.
        XCTAssertTrue(LeaveCalendarEvent.meetingLink(inNotes: "Join: https://teams.microsoft.com/l/meetup-join/19%3ameeting"))
        XCTAssertTrue(LeaveCalendarEvent.meetingLink(inNotes: "https://us02web.zoom.us/j/81234567890?pwd=abc"))
        XCTAssertTrue(LeaveCalendarEvent.meetingLink(inNotes: "Google Meet: meet.google.com/abc-defg-hij"))
        XCTAssertTrue(LeaveCalendarEvent.meetingLink(inNotes: "Webex: https://uni.webex.com/meet/room"))
        XCTAssertFalse(LeaveCalendarEvent.meetingLink(inNotes: "Slides: https://example.com/notes"))
        XCTAssertFalse(LeaveCalendarEvent.meetingLink(inNotes: nil))
    }

    // MARK: - Timetable places

    func testTimetableRoomStripsToBuildingThenCampus() throws {
        XCTAssertEqual(LeaveTrips.stripRoom("Bush House (S) 2.01"), "Bush House")
        XCTAssertEqual(LeaveTrips.stripRoom("Room S2.01, Bush House"), "Bush House")
        XCTAssertEqual(LeaveTrips.stripRoom("Rm. 2.01 Strand Building"), "Strand Building")
        XCTAssertEqual(LeaveTrips.stripRoom("Strand Building S-2.18"), "Strand Building")
        XCTAssertEqual(LeaveTrips.stripRoom("Nash Lecture Theatre (K2.31)"), "Nash Lecture Theatre")
        XCTAssertEqual(LeaveTrips.stripRoom("Bush House (NE) 1.01?"), "Bush House")
        XCTAssertEqual(LeaveTrips.stripRoom("Franklin-Wilkins Building (Waterloo) 1.15"), "Franklin-Wilkins Building (Waterloo)")
        XCTAssertEqual(LeaveTrips.stripRoom("1.12"), "")

        let now = t("08:00")
        let r = read(timetable: [
            occurrence("Machine Learning", "10:00", "11:00", location: "Bush House (S) 2.01"),
            occurrence("Algorithms Tutorial", "11:00", "12:00", location: "1.12"),
            occurrence("Study block", "12:00", "13:00", location: nil),
        ], now: now)
        XCTAssertEqual(r.trips.map(\.title), ["Machine Learning", "Algorithms Tutorial"])
        XCTAssertEqual(r.trips.map(\.placeText), ["Bush House", ""])
        XCTAssertEqual(r.trips.map(\.source), [.timetable, .timetable])
        XCTAssertEqual(count(r, .noPlace), 1, "a timetable entry without a room is skipped")
        XCTAssertEqual(r.logData["timetable"], .int(2))

        let building = try at(r, 0), room = try at(r, 1)
        XCTAssertEqual(LeaveTrips.placeQuery(building, campus: nil),
                       LeavePlaceQuery(search: "Bush House", match: "Bush House", campus: false))
        XCTAssertEqual(LeaveTrips.placeQuery(building, campus: "Strand Campus"),
                       LeavePlaceQuery(search: "Bush House, Strand Campus", match: "Bush House", campus: false),
                       "the campus hint is appended for searching")
        XCTAssertEqual(LeaveTrips.placeQuery(room, campus: "Strand Campus"),
                       LeavePlaceQuery(search: "Strand Campus", match: "Strand Campus", campus: true))
        XCTAssertNil(LeaveTrips.placeQuery(room, campus: nil), "a room alone with no campus is placeUnknown")
        XCTAssertNil(LeaveTrips.placeQuery(room, campus: "   "))

        // A calendar place is searched as written, and a calendar room code never falls back to the campus.
        let viva = try at(read([event("c", "Viva", "10:00", location: "Room 2.01")], now: now), 0)
        XCTAssertEqual(viva.placeText, "Room 2.01")
        XCTAssertNil(LeaveTrips.placeQuery(viva, campus: "Strand Campus"))
        let lunch = try at(read([event("w", "Lunch", "11:30", location: "Somerset House, Strand")], now: now), 0)
        XCTAssertEqual(LeaveTrips.placeQuery(lunch, campus: "Strand Campus"),
                       LeavePlaceQuery(search: "Somerset House, Strand", match: "Somerset House, Strand", campus: false))
    }

    func testMergedTimetableCalendarCarriesTheGeo() throws {
        let now = t("08:00")
        let entry = UUID()
        let lecture = occurrence("Machine Learning", "10:00", "11:00", location: "Bush House (S) 2.01", entry: entry)
        var copy = event("cal-ml", "Machine Learning", "10:03", "11:00", location: "Bush House")
        copy.geo = bushHouse
        copy.placeTitle = "Bush House"

        let r = read([copy], timetable: [lecture], now: now)
        XCTAssertEqual(r.trips.count, 1)
        let trip = try at(r, 0)
        XCTAssertEqual(trip.source, .timetable, "the timetable copy is kept")
        XCTAssertEqual(trip.start, t("10:00"))
        XCTAssertEqual(trip.geo, bushHouse, "with the calendar's coordinate")
        XCTAssertEqual(trip.placeTitle, "Bush House")
        XCTAssertEqual(trip.placeText, "Bush House")
        XCTAssertEqual(trip.key, LeaveTrips.tripKey(sourceId: "timetable:" + entry.uuidString, start: t("10:00")))
        XCTAssertEqual(r.merged, 1)
        XCTAssertEqual(r.logData["merged"], .int(1))

        // ±5 min only.
        var late = copy
        late.start = t("10:06")
        XCTAssertEqual(read([late], timetable: [lecture], now: now).trips.count, 2)
        var early = copy
        early.start = t("09:55")
        XCTAssertEqual(read([early], timetable: [lecture], now: now).trips.count, 1, "5 min before still merges")
        // ScheduleText.calendarSame: another title never merges; a near one does.
        var other = copy
        other.title = "Lunch with Sam"
        XCTAssertEqual(read([other], timetable: [lecture], now: now).trips.count, 2)
        var near = copy
        near.title = "Machine Learning Lecture"
        XCTAssertEqual(read([near], timetable: [lecture], now: now).trips.count, 1)
        // A calendar copy he is not attending never merges.
        var cancelled = copy
        cancelled.status = .canceled
        let c = read([cancelled], timetable: [lecture], now: now)
        XCTAssertEqual(c.trips.map(\.source), [.timetable])
        XCTAssertNil(try at(c, 0).geo)
        XCTAssertEqual(c.merged, 0)
        XCTAssertEqual(count(c, .cancelled), 1)
        // The calendar's place stands in for a timetable entry without a room.
        let roomless = occurrence("Machine Learning", "10:00", "11:00", location: nil, entry: entry)
        let filled = read([copy], timetable: [roomless], now: now)
        XCTAssertEqual(filled.trips.map(\.placeText), ["Bush House"])
        XCTAssertEqual(filled.trips.first?.geo, bushHouse)
        XCTAssertEqual(count(filled, .noPlace), 0)
        // And whenever the room gives no building ("1.12"), so the search is not just the campus.
        var placeOnly = copy
        placeOnly.geo = nil
        placeOnly.placeTitle = nil
        let roomOnly = occurrence("Machine Learning", "10:00", "11:00", location: "1.12", entry: entry)
        XCTAssertEqual(read([placeOnly], timetable: [roomOnly], now: now).trips.map(\.placeText), ["Bush House"])

        // Skip first, merge second (design §6.3): a copy that is not itself a located trip never merges, so it lends
        // nothing. An online copy, one shown as free without a geo and one with no place are each counted, and the
        // timetable copy stands alone.
        var teams = copy
        teams.location = "Microsoft Teams Meeting"
        teams.geo = nil
        var free = placeOnly
        free.availabilityFree = true
        var nowhere = placeOnly
        nowhere.location = nil
        let copies: [(String, LeaveCalendarEvent, LeaveTripSkip)] = [("online", teams, .online), ("free", free, .free),
                                                                     ("no place", nowhere, .noPlace)]
        for (label, other, skip) in copies {
            let alone = read([other], timetable: [lecture], now: now)
            XCTAssertEqual(alone.merged, 0, label)
            XCTAssertEqual(count(alone, skip), 1, label)
            XCTAssertEqual(alone.trips.map(\.source), [.timetable], label)
            XCTAssertEqual(alone.trips.map(\.placeText), ["Bush House"], label)
            XCTAssertEqual(alone.trips.map(\.geo), [nil], label)
        }
    }

    func testSpokenTimeAndRoomNotesMoveTheTrip() throws {
        let now = t("08:00")
        let entry = UUID()
        let moved = occurrence("Machine Learning", "10:00", "11:00", location: "Bush House (S) 2.01", entry: entry,
                               note: ScheduleNoteValue(time: "11:00"))
        let roomNote = occurrence("Algorithms", "12:00", "13:00", location: "Bush House (S) 2.01",
                                  note: ScheduleNoteValue(room: "Strand Building S-2.18"))
        let r = read(timetable: [moved, roomNote], now: now)

        let ml = try XCTUnwrap(r.trips.first { $0.title == "Machine Learning" })
        XCTAssertEqual(ml.start, t("11:00"), "the spoken time moves the start (ScheduleOccurrence.lensEvent)")
        XCTAssertEqual(ml.end, t("12:00"), "and keeps its length")
        XCTAssertTrue(ml.hedged, "a spoken time is shown hedged, as on the dashboard")
        XCTAssertEqual(ml.key, LeaveTrips.tripKey(sourceId: "timetable:" + entry.uuidString, start: t("10:00")),
                       "the key stays the occurrence's, so the ledger knows it")

        let algorithms = try XCTUnwrap(r.trips.first { $0.title == "Algorithms" })
        XCTAssertEqual(algorithms.placeText, "Strand Building", "the spoken room replaces the room (shownLocation), '?' dropped")
        XCTAssertFalse(algorithms.hedged, "a room-only note does not hedge the time")

        // A timetable read in another zone keeps its own wall time and tag ("10:00 FR").
        let paris = TimeZone(identifier: "Europe/Paris")!
        let abroad = ScheduleOccurrence(start: monday.at("10:00", in: paris)!, end: monday.at("11:00", in: paris)!,
                                        title: "Workshop", location: "Sorbonne", source: .timetable, entryId: UUID(),
                                        zoneId: "Europe/Paris")
        let w = try XCTUnwrap(read(timetable: [abroad], now: now).trips.first)
        XCTAssertEqual(w.start, iso("2026-10-26T09:00:00Z"))
        XCTAssertEqual(w.zoneId, "Europe/Paris")
        XCTAssertEqual(w.zoneTag, "FR")
        XCTAssertNil(read(timetable: [moved], now: now).trips.first?.zoneTag, "the phone's own zone has no tag")
    }

    func testHedgedOccurrenceGetsOneCardAtMost() throws {
        let now = t("08:00")
        let single = occurrence("Statistics", "10:00", "11:00", location: "Bush House (S) 2.01", reason: .single)
        let weeks = occurrence("Lab", "11:00", "12:00", location: "Strand Building S-2.18", reason: .weeks)
        let cycle = occurrence("Seminar A", "12:00", "13:00", location: "Bush House (N) 3.01", reason: .cycle)
        let r = read(timetable: [single, weeks, cycle], now: now)
        XCTAssertEqual(r.trips.map(\.title), ["Statistics", "Lab", "Seminar A"])

        // A time hedge gets the heads-up with "10:00?"; the push policy reads `hedged` for "no follow-ups".
        let stats = try at(r, 0)
        XCTAssertTrue(stats.hedged)
        XCTAssertFalse(stats.askOnly)
        let shown = LensV2Context(timeZone: london).eventClock(
            LV2Event(title: "", start: stats.start, zoneId: stats.zoneId, zoneTag: stats.zoneTag), hedged: stats.hedged)
        XCTAssertEqual(shown, "10:00?")
        // Unanchored weeks (or an unanchored A/B cycle) with no calendar match: answered when asked, never pushed.
        XCTAssertTrue(try at(r, 1).askOnly)
        XCTAssertTrue(try at(r, 2).askOnly)
        XCTAssertEqual(r.logData["ask_only"], .int(2))

        // A calendar event confirms the week.
        let confirmed = read([event("cal-lab", "Lab", "11:00", "12:00", location: "Strand Building")], timetable: [weeks], now: now)
        XCTAssertEqual(confirmed.trips.count, 1)
        XCTAssertFalse(try at(confirmed, 0).askOnly)
        XCTAssertTrue(try at(confirmed, 0).hedged)
        // Only one he would travel to: an online copy, or one shown as free without a geo, confirms nothing.
        let onlineCopy = event("cal-lab", "Lab", "11:00", "12:00", location: "Microsoft Teams Meeting")
        XCTAssertEqual(read([onlineCopy], timetable: [weeks], now: now).trips.map(\.askOnly), [true])
        var freeCopy = event("cal-lab", "Lab", "11:00", "12:00", location: "Strand Building")
        freeCopy.availabilityFree = true
        XCTAssertEqual(read([freeCopy], timetable: [weeks], now: now).trips.map(\.askOnly), [true])

        // From the real resolver: an unanchored set with printed weeks derives `check: weeks`.
        let setId = UUID()
        let set = ScheduleSet(id: setId, label: "Term 1", kind: .classes, timezone: "Europe/London", validFrom: "2026-09-28",
                              validTo: "2026-12-11", validToSource: .printed, anchored: false, importOrigin: ImportOrigin.share,
                              status: .active, createdAt: now, updatedAt: now)
        let lab = ScheduleEntry(id: UUID(), weekday: 1, start: "11:00", end: "12:00", title: "Lab", location: "Strand Building S-2.18",
                                weeks: [1...5, 7...11], timePrinted: true, check: false, agreement: .both)
        let resolved = ScheduleResolver(snapshot: ScheduleSnapshot(sets: [set], entries: [setId: [lab]]), calendar: [], notes: [],
                                        zone: london).occurrences(from: now.addingTimeInterval(-3600), to: now.addingTimeInterval(12 * 3600))
        XCTAssertEqual(resolved.map(\.checkReason), [.weeks])
        let fromResolver = read(timetable: resolved, now: now)
        XCTAssertEqual(fromResolver.trips.map(\.askOnly), [true])
        XCTAssertEqual(fromResolver.trips.map(\.placeText), ["Strand Building"])
    }

    // MARK: - Locked phone

    func testLockedEmptyReadKeepsPreviousTrips() {
        let now = t("08:00")
        let mirror = [event("a", "ML lecture", "10:00", "11:00")]
        let algorithms = occurrence("Algorithms", "11:00", "12:00", location: "Bush House (S) 2.01")
        let first = read(mirror, timetable: [algorithms], now: now)
        XCTAssertEqual(first.trips.map(\.title), ["ML lecture", "Algorithms"])

        // Locked, EventKit reads empty: the last real read stands in for the calendar, so the trips stay (nothing is
        // cancelled), and the read says so.
        let later = t("08:30")
        let locked = read(timetable: [algorithms], previous: mirror, locked: true, now: later)
        XCTAssertEqual(locked.trips, first.trips)
        XCTAssertTrue(locked.lockedEmpty)
        XCTAssertEqual(locked.logData["locked_empty"], .bool(true))
        // The timetable is read fresh: a class that came inside the 4 h window since is a trip while locked.
        let lab = occurrence("Lab", "12:30", "13:30", location: "Strand Building S-2.18")
        XCTAssertEqual(read(timetable: [algorithms, lab], previous: mirror, locked: true, now: t("08:45")).trips.map(\.title),
                       ["ML lecture", "Algorithms", "Lab"])
        // ...and merged as usual: a calendar copy in the stand-in read still lends its coordinate.
        var copy = event("c", "Algorithms", "11:00", "12:00", location: "Bush House")
        copy.geo = bushHouse
        XCTAssertEqual(read(timetable: [algorithms], previous: [copy], locked: true, now: later).trips.map(\.geo), [bushHouse])
        // A kept trip that started more than 10 min ago drops out of the trips; he is still at it (critique B6).
        let started = read(timetable: [algorithms], previous: mirror, locked: true, now: t("10:11"))
        XCTAssertEqual(started.trips.map(\.title), ["Algorithms"])
        XCTAssertEqual(started.earlier.map(\.title), ["ML lecture"])

        // Unlocked, an empty calendar is real: the calendar trip goes.
        let unlocked = read(timetable: [algorithms], previous: mirror, now: later)
        XCTAssertEqual(unlocked.trips.map(\.title), ["Algorithms"])
        XCTAssertFalse(unlocked.lockedEmpty)
        // Locked, but EventKit answered: a normal read.
        let answered = read([event("b", "Seminar", "09:00")], previous: mirror, locked: true, now: later)
        XCTAssertEqual(answered.trips.map(\.title), ["Seminar"])
        XCTAssertFalse(answered.lockedEmpty)
        // Locked with no earlier read to stand in: nothing to keep; the timetable is read as usual.
        let timetableOnly = read(timetable: [algorithms], locked: true, now: later)
        XCTAssertEqual(timetableOnly.trips.map(\.title), ["Algorithms"])
        XCTAssertFalse(timetableOnly.lockedEmpty)
    }

    // MARK: - Earlier events (critique B6)

    func testEarlierEventsAreReadForTheBackToBackRule() throws {
        let lectureA = event("a", "Lecture A", "09:00", "10:00", location: "Somerset House")
        let seminarB = event("b", "Seminar B", "10:00", "11:00", location: "Bush House")
        // 09:05: A started 5 min ago, so it is both a trip and an earlier event; `located` holds each event once.
        let early = read([lectureA, seminarB], now: t("09:05"))
        XCTAssertEqual(early.trips.map(\.title), ["Lecture A", "Seminar B"])
        XCTAssertEqual(early.earlier.map(\.title), ["Lecture A"])
        XCTAssertEqual(early.located.map(\.title), ["Lecture A", "Seminar B"])
        // 09:40, when B's heads-up would land: A is no longer a trip (it started more than 10 min ago), but he is in it.
        let mid = read([lectureA, seminarB], now: t("09:40"))
        XCTAssertEqual(mid.trips.map(\.title), ["Seminar B"])
        XCTAssertEqual(mid.earlier.map(\.title), ["Lecture A"])
        XCTAssertEqual(mid.located.map(\.title), ["Lecture A", "Seminar B"])
        XCTAssertEqual(mid.logData["earlier"], .int(1))
        // At A's end (B has just started too) and for the read's last hour after it, so B's heads-up never turns into now
        // or late.
        XCTAssertEqual(read([lectureA, seminarB], now: t("10:00")).earlier.map(\.title), ["Lecture A", "Seminar B"])
        XCTAssertEqual(read([lectureA, seminarB], now: t("10:59")).earlier.map(\.title), ["Lecture A", "Seminar B"])
        XCTAssertEqual(read([lectureA, seminarB], now: t("11:00")).earlier.map(\.title), ["Seminar B"], "A ended an hour ago")
        XCTAssertEqual(read([lectureA, seminarB], now: t("08:59")).earlier, [], "nothing has started")

        // The same skip and merge rules: no declined, online or all-day event; the timetable copy once, with the
        // calendar's coordinate; never an ask-only occurrence (he may not be there).
        var declined = event("d", "Faculty mixer", "09:00", "10:00", location: "Somerset House")
        declined.myParticipantStatus = .declined
        let call = event("z", "Supervision", "09:00", "10:00", location: "Zoom")
        var allDay = event("w", "Reading week", "00:00", "23:59")
        allDay.allDay = true
        let doubtful = occurrence("Lab", "09:00", "10:00", location: "Strand Building S-2.18", reason: .weeks)
        let entry = UUID()
        let lecture = occurrence("Machine Learning", "09:00", "10:00", location: "Bush House (S) 2.01", entry: entry)
        var copy = event("cal-ml", "Machine Learning", "09:00", "10:00", location: "Bush House")
        copy.geo = bushHouse
        let r = read([declined, call, allDay, copy], timetable: [doubtful, lecture], now: t("09:40"))
        XCTAssertEqual(r.trips, [])
        XCTAssertEqual(r.earlier.map(\.title), ["Machine Learning"])
        let ml = try XCTUnwrap(r.earlier.first)
        XCTAssertEqual(ml.source, .timetable)
        XCTAssertEqual(ml.geo, bushHouse)
        XCTAssertEqual(ml.key, LeaveTrips.tripKey(sourceId: "timetable:" + entry.uuidString, start: t("09:00")))
    }

    // MARK: - Places (critique B5)

    func testVaguePlacesAreUnknown() throws {
        for vague in ["Home", "home", "Office", "The office", "my office", "Library", "the library", "Gym", "Uni", "Room 2.01",
                      "2.01", "S2.01", "Sarah", "Tom's", "Tom\u{2019}s flat", "Mum's", "TBC", "Caf\u{00E9}", "WC2B"] {
            XCTAssertTrue(LeaveTrips.isVaguePlace(vague), vague)
        }
        // A full UK postcode alone is a precise place, though each word has a digit (an outward code alone is an area).
        for real in ["Bush House", "Somerset House", "Harland College London", "St John's Wood", "The George, Strand", "30 Aldwych",
                     "Barbican Centre", "Victoria", "Waterloo", "PureGym Holborn", "10 Downing Street", "Sarah's Cafe, Camden",
                     "WC2B 4BG", "N1C 4QP", "SW1A 1AA", "sw1a1aa"] {
            XCTAssertFalse(LeaveTrips.isVaguePlace(real), real)
        }

        // A vague calendar place is placeUnknown ("Place not found" when asked); it never falls back to the campus.
        let now = t("08:00")
        let r = read([event("g", "Workout", "09:00", location: "Gym"), event("h", "Dinner", "11:00", location: "Sarah"),
                      event("k", "Seminar", "11:30", location: "Harland College London")], now: now)
        XCTAssertEqual(r.trips.count, 3, "still trips: the plan says why there is no time")
        XCTAssertNil(LeaveTrips.placeQuery(try at(r, 0), campus: "Strand Campus"))
        XCTAssertNil(LeaveTrips.placeQuery(try at(r, 1), campus: "Strand Campus"))
        XCTAssertEqual(LeaveTrips.placeQuery(try at(r, 2), campus: nil)?.search, "Harland College London")

        // A timetable building that is only a vague word falls back to the campus.
        let library = try at(read(timetable: [occurrence("Reading", "10:00", "11:00", location: "Library 2.01")], now: now), 0)
        XCTAssertEqual(library.placeText, "Library")
        XCTAssertEqual(LeaveTrips.placeQuery(library, campus: "Strand Campus"),
                       LeavePlaceQuery(search: "Strand Campus", match: "Strand Campus", campus: true))
        XCTAssertNil(LeaveTrips.placeQuery(library, campus: nil))
    }

    func testSearchResultNeedsTokenOverlap() {
        let near = [kingsCross]
        XCTAssertTrue(LeaveTrips.acceptsSearchResult(match: "Bush House", name: "Bush House",
                                                     address: "30 Aldwych, London WC2B 4BG, England", at: bushHouse, near: near))
        // Shares only "bush" (Jaccard 1/3), though it is 7 km away and so inside the radius.
        XCTAssertFalse(LeaveTrips.acceptsSearchResult(match: "Bush House", name: "Bush Theatre",
                                                      address: "7 Uxbridge Road, London W12 8LJ",
                                                      at: LeaveCoordinate(51.5046, -0.2237), near: near))
        // The right words 12 km from the fix: refused; within 10 km of the campus: accepted.
        let farNorth = LeaveCoordinate(kingsCross.latitude + 12_000 / 111_195.08, kingsCross.longitude)
        XCTAssertFalse(LeaveTrips.acceptsSearchResult(match: "Bush House", name: "Bush House", address: nil, at: farNorth, near: near))
        XCTAssertTrue(LeaveTrips.acceptsSearchResult(match: "Bush House", name: "Bush House", address: nil, at: farNorth,
                                                     near: [kingsCross, LeaveCoordinate(farNorth.latitude + 0.01, farNorth.longitude)]))
        // The address can carry the overlap; exactly 0.5 passes ({30, aldwych} of {30, aldwych, wc2b, 4bg}).
        XCTAssertTrue(LeaveTrips.acceptsSearchResult(match: "30 Aldwych", name: "Bush House", address: "30 Aldwych, London, WC2B 4BG",
                                                     at: bushHouse, near: near))
        // Possessives, plurals and accents fold; city and country words do not count.
        XCTAssertTrue(LeaveTrips.acceptsSearchResult(match: "King's Cross", name: "Kings Cross", address: nil, at: kingsCross, near: near))
        XCTAssertTrue(LeaveTrips.acceptsSearchResult(match: "Caf\u{00E9} Nero Strand", name: "Cafe Nero, Strand, London", address: nil,
                                                     at: bushHouse, near: near))
        XCTAssertTrue(LeaveTrips.acceptsSearchResult(match: "Barbican", name: "Barbican Centre", address: nil,
                                                     at: LeaveCoordinate(51.5200, -0.0937), near: near))
        XCTAssertFalse(LeaveTrips.acceptsSearchResult(match: "Barbican", name: "Barbican Estate Lakeside Terrace", address: nil,
                                                      at: LeaveCoordinate(51.5200, -0.0937), near: near))
        // Nothing to measure the distance from: refused.
        XCTAssertFalse(LeaveTrips.acceptsSearchResult(match: "Bush House", name: "Bush House", address: nil, at: bushHouse, near: []))
    }

    // MARK: - Keys

    func testTripKeyIsAStableHashPrefix() throws {
        let key = LeaveTrips.tripKey(sourceId: "calendar:EVT-1", start: t("10:00"))
        XCTAssertEqual(key.count, 16)
        XCTAssertTrue(key.allSatisfy { "0123456789abcdef".contains($0) })
        let digest = SHA256.hash(data: Data("calendar:EVT-1|2026-10-26T10:00:00Z".utf8))
        XCTAssertEqual(key, String(digest.map { String(format: "%02x", $0) }.joined().prefix(16)))

        // The same event re-read with an edited title keeps its key; another start is another trip.
        var e = event("EVT-1", "ML lecture", "10:00")
        let first = try at(read([e], now: t("08:00")), 0).key
        XCTAssertEqual(first, key)
        e.title = "Machine Learning (new room)"
        XCTAssertEqual(try at(read([e], now: t("08:00")), 0).key, key)
        e.start = t("10:30")
        XCTAssertNotEqual(try at(read([e], now: t("08:00")), 0).key, key)
        // The phone's zone never changes it (the start is ISO in UTC).
        let tokyo = LeaveTrips.trips(calendar: [event("EVT-1", "ML lecture", "10:00")], timetable: [], now: t("08:00"),
                                     zone: TimeZone(identifier: "Asia/Tokyo")!)
        XCTAssertEqual(tokyo.trips.first?.key, key)
    }
}
