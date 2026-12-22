// Track cal (s1023 C1, C4): the calendar frame's builder (merge, hero, rows, look-ahead, week, free / busy, honesty)
// and the `schedule` tool's phone side with an agenda presenter (Critique B1(c), B3, B4, B5, M6, M7, M9, M10, D7).
// Synthetic calendar events and the M5 fixture timetable only. Nothing here is hardware-verified.

import XCTest

/// A memory host whose agenda presenter runs the same pure decisions as the conversation controller (turn book,
/// `CalendarShown`), with the real builder.
@MainActor
final class AgendaHost: MemoryConversationHost {
    var memoryNow: Double = 1000
    var memoryDate = Date(timeIntervalSince1970: 1_790_000_000)
    var memoryCalendar = Calendar(identifier: .gregorian)
    var memoryGeneration = 0
    var cards: [LensContent] = []
    var requests: [CalendarAgendaRequest] = []
    var built: [LensAgenda] = []
    var book = CalendarTurnBook()
    var turn = 1
    var quiet = false
    var lensSends = true
    /// s1025 r2 re-check 2: why the lens could not take the frame (the controller's `LensToolResult.reason`).
    var notSentReason: LensNotSentReason?
    /// s1025 r2 fix-up: the lens could not take the frame because it is off (the controller's `.lensOff` reason).
    var lensOff: Bool {
        get { notSentReason == .lensOff }
        set { notSentReason = newValue ? .lensOff : nil }
    }
    /// A calendar frame is the lens's card (the controller reads it from the lens).
    var agendaOnLens = true
    /// s1025 r2 re-check 2: the lens is available (the controller's `lensController.availability == .available`).
    var lensAvailable = true
    /// s1025 r3: the lens is starting (the controller's `lensController.availability == .starting`).
    var lensStarting = false
    /// false = no agenda presenter (the switch off): the M5 card.
    var presenter = true

    func memoryPresentAgenda(_ r: CalendarAgendaRequest) async -> CalendarShown? {
        guard presenter else { return nil }
        requests.append(r)
        let access = r.input.calendarRead?.access ?? .full
        let step = book.toolStep(turn: turn, signature: r.request.signature, onLens: agendaOnLens, lensAvailable: lensAvailable,
                                 lensStarting: lensStarting)
        if let skipped = CalendarShown.skipped(step, quiet: quiet, access: access) { return skipped }
        let a = CalendarAgendaBuilder.build(r.request, input: r.input, now: r.now)
        built.append(a)
        book.noteSent(turn: turn, lensSends)
        return CalendarShown.presented(sent: lensSends, quiet: quiet, access: access, unverified: a.unverified,
                                       lensOff: !lensSends && CalendarShown.nothingOnLens(notSentReason))
    }

    func memoryTurnContext() -> MemoryTurnContext { MemoryTurnContext() }
    func memoryPresentCard(_ content: LensContent, primary: LensAction, secondary: LensAction?) async -> LensToolResult {
        cards.append(content)
        return lensSends ? LensToolResult(sent: true, cardId: "c\(cards.count)") : .notSent(.lensOff)
    }
    func memoryClearCard(_ cardId: String) {}
    func memoryPlay(_ earcon: Earcon) {}
    func memoryInject(_ text: String) {}
    func memoryPendingOnPhone(text: String) {}
    func memoryPhoneNotice(id: String, text: String) {}
    func memoryChanged(saved: String?, removed: String?) {}
    func memoryLog(_ event: String, _ data: [String: JSONValue]) {}
    func memorySubjectHash(_ subject: String) -> String { subject }
    func memoryOfferLimitsChanged(_ limits: MemoryOfferLimits) {}
    func memorySleep(seconds: Double) async {}
}

@MainActor
final class CalendarAgendaTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!

    private func at(_ s: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)!
    }

    private func ev(_ title: String, _ start: String, _ end: String, place: String? = nil, allDay: Bool = false,
                    free: Bool = false) -> ScheduleCalendarEvent {
        ScheduleCalendarEvent(title: title, start: at(start), end: at(end), location: place, allDay: allDay, showsFree: free)
    }

    /// Thursday 22 Oct 2026 (London, BST): three calendar events around the timetable's Discrete Mathematics Seminar
    /// (12:00) and Software Engineering Group Project (15:00).
    private var thursday: [ScheduleCalendarEvent] {
        [ev("Standup", "2026-10-22T09:00:00+01:00", "2026-10-22T09:30:00+01:00", place: "Room 3"),
         ev("Dentist", "2026-10-22T14:00:00+01:00", "2026-10-22T15:00:00+01:00", place: "Harley St"),
         ev("Dinner", "2026-10-22T19:00:00+01:00", "2026-10-22T21:00:00+01:00")]
    }

    private func timetable() throws -> ScheduleSnapshot { try M5Scenarios.snapshot(["v1"], in: try M5Scenarios.root()) }

    private func input(_ events: [ScheduleCalendarEvent], snapshot: ScheduleSnapshot = .empty,
                       read: CalendarRead? = nil) -> ScheduleToolInput {
        ScheduleToolInput(snapshot: snapshot, calendar: events, zone: london, calendarRead: read)
    }

    private func build(_ kind: CalendarRequest.Kind, _ input: ScheduleToolInput, now: String,
                       options: CalendarAgendaBuilder.Options = .init()) -> LensAgenda {
        CalendarAgendaBuilder.build(CalendarRequest(kind), input: input, now: at(now), options: options)
    }

    private let thu = LocalDay(year: 2026, month: 10, day: 22)

    // MARK: Day

    func testDayMergesCalendarAndTimetableInResolverOrder() throws {
        var events = thursday
        // The calendar copy of the timetable's seminar (2 minutes off, same title) is folded into it.
        events.append(ev("Discrete Mathematics Seminar", "2026-10-22T12:02:00+01:00", "2026-10-22T13:00:00+01:00"))
        let a = build(.day(thu), input(events, snapshot: try timetable()), now: "2026-10-22T13:40:00+01:00")
        XCTAssertEqual(a.layout, .day)
        XCTAssertEqual(a.title, "Today · Thu 22 Oct")
        XCTAssertEqual(a.hero?.kind, .next)
        XCTAssertEqual(a.hero?.heading, "14:00")
        XCTAssertEqual(a.hero?.title, "Dentist")
        XCTAssertEqual(a.hero?.detail, "Harley St")
        XCTAssertEqual(a.rows.map(\.title), ["Standup", "Discrete Mathematics Seminar", "Software Engineering Group Project", "Dinner"])
        XCTAssertEqual(a.rows.map(\.lead), ["09:00", "12:00", "15:00", "19:00"])
        XCTAssertEqual(a.rows.map(\.past), [true, true, false, false])
        XCTAssertEqual(a.counts, LensAgenda.Counts(items: 5, calendar: 3, timetable: 2, booking: 0, allDay: 0))
        XCTAssertEqual(a.freeLine, "Free 17:00-19:00")
        XCTAssertEqual(a.signature, "day:2026-10-22")
        XCTAssertNil(a.notice)
    }

    func testNowHeroOnlyInTheFirstTenMinutesThenNext() throws {
        let snap = try timetable()
        let early = build(.day(thu), input(thursday, snapshot: snap), now: "2026-10-22T14:05:00+01:00")
        XCTAssertEqual(early.hero?.kind, .now)
        XCTAssertEqual(early.hero?.label, "Now")
        XCTAssertEqual(early.hero?.title, "Dentist")
        XCTAssertEqual(early.hero?.spokenUntil, "until 15:00")
        let later = build(.day(thu), input(thursday, snapshot: snap), now: "2026-10-22T14:20:00+01:00")
        XCTAssertEqual(later.hero?.kind, .next)
        XCTAssertEqual(later.hero?.title, "Software Engineering Group Project")
        XCTAssertEqual(later.rows.first { $0.title == "Dentist" }?.lead, "Now", "the running one stays as a row")
        XCTAssertFalse(later.rows.contains { $0.title == later.hero?.title }, "the hero is never repeated")
    }

    func testEmptyEveningLooksAheadToTomorrow() throws {
        let a = build(.day(thu), input(thursday, snapshot: try timetable()), now: "2026-10-22T22:30:00+01:00")
        XCTAssertNil(a.hero)
        XCTAssertEqual(a.emptyLine, "Nothing else today")
        XCTAssertEqual(a.aheadTitle, "Tomorrow · Fri 23 Oct")
        XCTAssertEqual(a.ahead.map(\.lead), ["10:00", "14:00"])
        XCTAssertEqual(a.ahead.first?.title, "Machine Learning Lab")
        XCTAssertEqual(CalendarSpeech.line(a, context: CalendarSpeech.Context()), "Nothing else today. Tomorrow starts at 10:00.")
    }

    func testOtherDayHeroIsFirstAndAllDayHeadsTheList() throws {
        let fri = thu.adding(days: 1)
        let events = [ev("Bank holiday", "2026-10-23T00:00:00+01:00", "2026-10-24T00:00:00+01:00", allDay: true),
                      ev("Birthday", "2026-10-23T00:00:00+01:00", "2026-10-24T00:00:00+01:00", allDay: true),
                      ev("Team lunch", "2026-10-23T12:30:00+01:00", "2026-10-23T13:30:00+01:00")]
        let a = build(.day(fri), input(events, snapshot: try timetable()), now: "2026-10-22T13:40:00+01:00")
        XCTAssertEqual(a.title, "Tomorrow · Fri 23 Oct")
        XCTAssertEqual(a.rangeWord, "tomorrow")
        XCTAssertEqual(a.hero?.kind, .first)
        XCTAssertEqual(a.hero?.title, "Machine Learning Lab")
        XCTAssertEqual(a.hero?.spokenWhen, "tomorrow at 10:00")
        XCTAssertEqual(a.hero?.spokenAt, "at 10:00")
        XCTAssertEqual(CalendarSpeech.line(a, context: CalendarSpeech.Context()), "Here's tomorrow: five things, first at 10:00.")
        // Critique m16: the all-day items collapse into one row, first.
        XCTAssertEqual(a.rows.first?.lead, "All day")
        XCTAssertEqual(a.rows.first?.title, "Bank holiday +1")
        XCTAssertEqual(a.rows.dropFirst().map(\.title), ["Team lunch", "Ethics in Computing"])
        XCTAssertEqual(a.counts.allDay, 2)
    }

    func testAFreeDayInTheFutureSaysSo() {
        let sat = thu.adding(days: 2)
        let a = build(.day(sat), input([]), now: "2026-10-22T13:40:00+01:00")
        XCTAssertNil(a.hero)
        XCTAssertEqual(a.emptyLine, "Free all day")
        XCTAssertEqual(a.title, "Sat 24 Oct")
    }

    // MARK: Week, span, next, now

    func testWeekHasSevenDaysWithTodayCountsAndFirstItems() throws {
        let a = build(.week(thu), input(thursday, snapshot: try timetable()), now: "2026-10-22T13:40:00+01:00")
        XCTAssertEqual(a.layout, .week)
        XCTAssertEqual(a.title, "This week · 19-25 Oct")
        XCTAssertEqual(a.days.map(\.label), ["Mon 19", "Tue 20", "Wed 21", "Thu 22", "Fri 23", "Sat 24", "Sun 25"])
        XCTAssertEqual(a.days.map(\.today), [false, false, false, true, false, false, false])
        XCTAssertEqual(a.days.map(\.past), [true, true, true, false, false, false, false])
        XCTAssertEqual(a.days[0].first, "Algorithms and Data Structures")
        XCTAssertEqual(a.days[0].trailing, "09:00 +1")
        XCTAssertEqual(a.days[3].trailing, "09:00 +4", "Thursday: Standup first, four more")
        XCTAssertEqual(a.days[5].first, "Free")
        XCTAssertTrue(a.days[5].free)
        XCTAssertEqual(a.hero?.kind, .next)
        XCTAssertEqual(a.hero?.title, "Dentist")
        XCTAssertEqual(a.signature, "week:2026-10-19")
        let next = build(.week(thu.adding(days: 7)), input([], snapshot: try timetable()), now: "2026-10-22T13:40:00+01:00")
        XCTAssertEqual(next.title, "Next week · 26 Oct-1 Nov")
        XCTAssertEqual(next.hero?.heading, "Mon 09:00", "another day's item carries its weekday")
    }

    func testSpanOfTwoDaysListsBothWithTheirWeekday() {
        let sat = thu.adding(days: 2), sun = thu.adding(days: 3)
        let events = [ev("Parkrun", "2026-10-24T09:00:00+01:00", "2026-10-24T10:00:00+01:00"),
                      ev("Brunch", "2026-10-25T11:00:00Z", "2026-10-25T12:30:00Z")]
        let a = build(.days([sat, sun]), input(events), now: "2026-10-22T13:40:00+01:00")
        XCTAssertEqual(a.layout, .span)
        XCTAssertEqual(a.title, "Sat 24-Sun 25 Oct")
        XCTAssertEqual(a.hero?.title, "Parkrun")
        XCTAssertEqual(a.hero?.heading, "Sat 09:00")
        XCTAssertEqual(a.rows.map(\.lead), ["Sun 11:00"])
    }

    func testNextClassAndNow() throws {
        let snap = try timetable()
        let next = build(.next(query: "class", classesOnly: true), input(thursday, snapshot: snap), now: "2026-10-22T13:40:00+01:00")
        XCTAssertEqual(next.hero?.title, "Software Engineering Group Project", "a class: the dentist is not one")
        XCTAssertEqual(next.hero?.heading, "15:00")
        XCTAssertEqual(CalendarSpeech.line(next, context: CalendarSpeech.Context()), "Next at 15:00.")
        let none = build(.next(query: "class", classesOnly: true), input([]), now: "2026-10-22T13:40:00+01:00")
        XCTAssertNil(none.hero)
        XCTAssertEqual(none.emptyLine, "No classes coming up")
        let now = build(.now, input(thursday, snapshot: snap), now: "2026-10-22T14:30:00+01:00")
        XCTAssertEqual(now.hero?.kind, .now)
        XCTAssertEqual(now.hero?.title, "Dentist")
        XCTAssertEqual(CalendarSpeech.line(now, context: CalendarSpeech.Context()), "Now until 15:00.")
    }

    // MARK: Free / busy and calendar correctness (Critique m16)

    func testFreeAndBusyWithConflicts() throws {
        let snap = try timetable()
        let busy = build(.free(start: at("2026-10-22T14:30:00+01:00"), minutes: 60), input(thursday, snapshot: snap),
                         now: "2026-10-22T13:40:00+01:00")
        XCTAssertEqual(busy.layout, .free)
        XCTAssertEqual(busy.title, "Today · 14:30")
        XCTAssertEqual(busy.hero?.kind, .busy)
        XCTAssertEqual(busy.hero?.heading, "Busy")
        XCTAssertEqual(busy.hero?.title, "Dentist")
        XCTAssertEqual(busy.hero?.detail, "14:00-15:00 · Harley St")
        let free = build(.free(start: at("2026-10-22T17:30:00+01:00"), minutes: 60), input(thursday, snapshot: snap),
                         now: "2026-10-22T13:40:00+01:00")
        XCTAssertEqual(free.hero?.kind, .free)
        XCTAssertEqual(free.hero?.detail, "until 19:00")
        XCTAssertEqual(CalendarSpeech.line(free, context: CalendarSpeech.Context()), "You're free then, until 19:00.")
    }

    func testEventsMarkedFreeNeverMakeTheWearerBusyNorBecomeTheHero() {
        var events = thursday
        events.append(ev("Focus block", "2026-10-22T13:45:00+01:00", "2026-10-22T14:30:00+01:00", free: true))
        let day = build(.day(thu), input(events), now: "2026-10-22T13:40:00+01:00")
        XCTAssertEqual(day.hero?.title, "Dentist", "a free-marked event is never next")
        XCTAssertTrue(day.rows.contains { $0.title == "Focus block" }, "but it is on the day")
        let free = build(.free(start: at("2026-10-22T13:50:00+01:00"), minutes: 5), input(events), now: "2026-10-22T13:40:00+01:00")
        XCTAssertEqual(free.hero?.kind, .free)
        // The resolver's own answers follow the same rule (the tool output matches the lens).
        let r = ScheduleResolver(snapshot: .empty, calendar: events, zone: london)
        XCTAssertTrue(r.free(at("2026-10-22T13:50:00+01:00"), minutes: 5).free)
        XCTAssertEqual(r.next(at("2026-10-22T13:40:00+01:00")).next?.title, "Dentist")
    }

    /// UK clocks go back at 02:00 on Sun 25 Oct 2026: the 25-hour day lists each item once.
    func testDSTEndDayNeitherDuplicatesNorDropsItems() {
        let sun = LocalDay(year: 2026, month: 10, day: 25)
        let events = [ev("Late film", "2026-10-25T00:30:00+01:00", "2026-10-25T01:30:00+01:00"),
                      ev("Night bus", "2026-10-25T01:30:00Z", "2026-10-25T02:00:00Z"),
                      ev("Brunch", "2026-10-25T11:00:00Z", "2026-10-25T12:30:00Z")]
        let a = build(.day(sun), input(events), now: "2026-10-24T20:00:00+01:00")
        XCTAssertEqual(a.hero?.title, "Late film")
        XCTAssertEqual(a.rows.map(\.title), ["Night bus", "Brunch"])
        XCTAssertEqual(a.rows.map(\.lead), ["01:30", "11:00"])
        XCTAssertEqual(a.counts.items, 3)
        let week = build(.week(sun), input(events), now: "2026-10-24T20:00:00+01:00")
        XCTAssertEqual(week.days.last?.trailing, "00:30 +2")
    }

    func testHedgedTimesNotesAndZoneTagsCarryOver() throws {
        var snap = try timetable()
        let set = try XCTUnwrap(snap.sets.first)
        snap.entries[set.id]?[6].check = true
        snap.entries[set.id]?[6].checkReason = .single
        let hedged = build(.day(thu), input([], snapshot: snap), now: "2026-10-22T09:00:00+01:00")
        XCTAssertEqual(hedged.hero?.heading, "12:00?")
        XCTAssertEqual(hedged.hero?.spokenWhen, "at 12:00, I think")
        XCTAssertTrue(hedged.hero?.hedged == true)
        // A timetable read in another zone keeps its own wall time and tag.
        var away = try timetable()
        away.sets[0].timezone = "America/New_York"
        let tagged = build(.day(thu), input([], snapshot: away), now: "2026-10-22T09:00:00+01:00")
        XCTAssertEqual(tagged.hero?.heading, "12:00 NY")
    }

    func testTwelveHourClockAndTheShortListForV1() throws {
        var options = CalendarAgendaBuilder.Options()
        options.uses24Hour = false
        let a = build(.day(thu), input(thursday, snapshot: try timetable()), now: "2026-10-22T13:40:00+01:00", options: options)
        XCTAssertEqual(a.hero?.heading, "2:00pm")
        XCTAssertEqual(a.legacyItems.count, 3)
        XCTAssertEqual(a.legacyItems.first, "2:00pm Dentist")
        guard case .list(let topic, nil, let items) = LensContent.agenda(a).legacyEquivalent else { return XCTFail("list") }
        XCTAssertEqual(topic, "Today · Thu 22 Oct")
        XCTAssertEqual(items, a.legacyItems)
        XCTAssertEqual(LensFrames.restingRail(for: .agenda(a), hasSources: true).primary, .done)
        XCTAssertNil(LensFrames.restingRail(for: .agenda(a), hasSources: true).secondary)
    }

    /// Critique M7: the lens shows the real text; the summary (History, "Lens shows", logs) never a title or a place.
    func testRealTextOnTheLensAndASummaryWithoutTitles() throws {
        let a = build(.day(thu), input(thursday, snapshot: try timetable()), now: "2026-10-22T13:40:00+01:00")
        XCTAssertTrue(a.rows.contains { $0.title == "Standup" })
        XCTAssertEqual(a.summary, "calendar \"Today · Thu 22 Oct\" — 5 items, next 14:00")
        for word in ["Dentist", "Harley", "Standup", "Dinner", "Seminar", "Room"] { XCTAssertFalse(a.summary.contains(word), word) }
        XCTAssertNil(LensV2Composer.recentText(.agenda(a)), "never a Recent / Last answer")
        XCTAssertNil(LensV2Composer.heroValue(.agenda(a)), "never a Kept row")
    }

    // MARK: Honesty: access, a locked phone (Critique B5)

    func testAccessNoticeKeepsTheTimetable() throws {
        let read = CalendarRead(access: .undetermined, protectedData: true, rawCount: 0)
        let a = build(.day(thu), input([], snapshot: try timetable(), read: read), now: "2026-10-22T09:00:00+01:00")
        XCTAssertEqual(a.notice, CalendarAgendaBuilder.undeterminedNotice)
        XCTAssertEqual(a.hero?.title, "Discrete Mathematics Seminar", "the timetable still answers")
        let sat = build(.day(thu.adding(days: 2)), input([], read: read), now: "2026-10-22T09:00:00+01:00")
        XCTAssertEqual(sat.emptyLine, "Nothing found", "an unread calendar never reads as free")
        let denied = build(.day(thu), input([], read: CalendarRead(access: .denied)), now: "2026-10-22T09:00:00+01:00")
        XCTAssertEqual(denied.notice, CalendarAgendaBuilder.offNotice)
    }

    func testAnEmptyReadWhileLockedIsUnverified() {
        let locked = CalendarRead(access: .full, protectedData: false, rawCount: 0)
        let sat = build(.day(thu.adding(days: 2)), input([], read: locked), now: "2026-10-22T09:00:00+01:00")
        XCTAssertTrue(sat.unverified)
        XCTAssertEqual(sat.notice, CalendarAgendaBuilder.lockedNotice)
        XCTAssertEqual(sat.emptyLine, "Nothing found")
        let free = build(.free(start: at("2026-10-24T15:00:00+01:00"), minutes: 60), input([], read: locked),
                         now: "2026-10-22T09:00:00+01:00")
        XCTAssertEqual(free.hero?.kind, .unknown)
        XCTAssertEqual(free.hero?.heading, "Can't check")
        let week = build(.week(thu), input([], read: locked), now: "2026-10-22T09:00:00+01:00")
        XCTAssertTrue(week.days.allSatisfy { $0.first == "—" })
        for a in [sat, free, week] {
            let line = CalendarSpeech.line(a, context: CalendarSpeech.Context())?.lowercased() ?? ""
            XCTAssertFalse(line.contains("free") || line.contains("nothing"), line)
        }
        // A read that came back with events while locked is trusted.
        let read = build(.day(thu), input(thursday, read: locked), now: "2026-10-22T09:00:00+01:00")
        XCTAssertFalse(read.unverified)
        XCTAssertNil(read.notice)
    }

    // MARK: The tool path (MemoryConversation with an agenda presenter)

    private func engine(_ snap: ScheduleSnapshot = .empty, events: [ScheduleCalendarEvent]? = nil,
                        read: CalendarRead? = nil) -> (MemoryConversation, AgendaHost, FakeMemoryVault) {
        let vault = FakeMemoryVault()
        let host = AgendaHost()
        let e = MemoryConversation(vault: vault)
        e.host = host
        e.settings.calendarFrame = true
        host.memoryDate = at("2026-10-22T13:40:00+01:00")
        let calendar = events ?? thursday
        e.scheduleInput = { [london] _ in ScheduleToolInput(snapshot: snap, calendar: calendar, zone: london, calendarRead: read) }
        return (e, host, vault)
    }

    func testScheduleToolPresentsTheAgendaWithRealTextAndMaskedOutput() async throws {
        var snap = try timetable()
        let set = try XCTUnwrap(snap.sets.first)
        snap.entries[set.id]?[7].title = "Software Engineering code 4471"
        let (e, host, _) = engine(snap)
        e.classifier = MemoryClassifier(seal: { text, _ in
            guard let r = text.range(of: "4471") else { return [] }
            let start = text.distance(from: text.startIndex, to: r.lowerBound)
            return [SealedSpan(start: start, end: start + 4, rule: "S-code")]
        })
        let (out, speak) = await e.scheduleTool(arguments: #"{"ask":"day","day":"today"}"#)
        XCTAssertTrue(speak)
        XCTAssertEqual(out["shown"]?.boolValue, true)
        XCTAssertEqual(out["note"]?.stringValue, CalendarSpeech.shownNote)
        XCTAssertTrue(host.cards.isEmpty, "the frame replaces the M5 card")
        XCTAssertEqual(host.requests.count, 1)
        XCTAssertFalse(out.encodedString().contains("4471"), "masked for the model")
        XCTAssertTrue(host.built.first?.rows.contains { $0.title.contains("4471") } == true, "real on the lens (M7)")
        // Without a presenter (the switch off) the M5 card goes up exactly as before.
        host.presenter = false
        let m5 = await e.schedule(arguments: #"{"ask":"next"}"#)
        XCTAssertEqual(m5["shown"]?.boolValue, true)
        XCTAssertEqual(host.cards.count, 1)
        XCTAssertNil(m5["note"])
    }

    /// Critique B1(c): the phone already showed this request and said its line: no second frame, no speech.
    func testThePhoneAlreadyShowedTheSameRequest() async {
        let (e, host, _) = engine()
        XCTAssertTrue(host.book.claimForPhone(turn: 1, signature: "day:2026-10-22"))
        let (out, speak) = await e.scheduleTool(arguments: #"{"ask":"day"}"#)
        XCTAssertFalse(speak)
        XCTAssertEqual(out["by"]?.stringValue, "phone")
        XCTAssertEqual(out["note"]?.stringValue, CalendarSpeech.phoneShownNote)
        XCTAssertTrue(host.built.isEmpty)
        XCTAssertNotNil(out["items"], "the model still gets the data for follow-ups")
    }

    /// s1025 r2 re-check (should-fix): the phone took the turn but its frame could not go up (the lens is off), so it said
    /// the key item aloud. A `schedule` call of the same turn answered "shown": true and "The phone already put this on
    /// the lens and said it", against 18cecb2's "never on the lens". Now nothing was shown and the note never says it is
    /// on the lens; the tool still stays silent (no second reply over the phone's line), sends no frame, and the model
    /// still gets the data for follow-ups.
    func testThePhoneSaidItAloudWhenItsFrameCouldNotGoUp() async {
        let (e, host, _) = engine()
        XCTAssertTrue(host.book.claimForPhone(turn: 1, signature: "day:2026-10-22"))
        host.book.noteSent(turn: 1, false)
        let (out, speak) = await e.scheduleTool(arguments: #"{"ask":"day"}"#)
        XCTAssertFalse(speak, "the phone already said it aloud")
        XCTAssertEqual(out["shown"]?.boolValue, false)
        XCTAssertEqual(out["by"]?.stringValue, "phone")
        XCTAssertEqual(out["note"]?.stringValue, CalendarSpeech.phoneSaidNote)
        XCTAssertFalse(out.encodedString().contains(CalendarSpeech.phoneShownNote))
        XCTAssertTrue(host.built.isEmpty, "no second send")
        XCTAssertNotNil(out["items"], "the model still gets the data for follow-ups")
        XCTAssertEqual(CalendarSpeech.phoneSaidNote,
                       "Nothing was shown on the lens; the phone already said it aloud. Say nothing more; never say it is "
                       + "on the lens.")
    }

    /// s1025 r2 re-check 2 (nit): the phone's own frame still on its way (`sent` nil) with the lens not available: the
    /// answer said "shown": true and "The phone already put this on the lens and said it." though that frame was about to
    /// fail. It is `phoneSaid` then: nothing on the lens, no second reply. With the lens available it stays phone shown.
    func testThePhoneFrameOnItsWayWithTheLensDownIsNeverOnTheLens() async {
        let (e, host, _) = engine()
        XCTAssertTrue(host.book.claimForPhone(turn: 1, signature: "day:2026-10-22"))
        host.lensAvailable = false
        let (out, speak) = await e.scheduleTool(arguments: #"{"ask":"day"}"#)
        XCTAssertFalse(speak, "the phone says it")
        XCTAssertEqual(out["shown"]?.boolValue, false)
        XCTAssertEqual(out["note"]?.stringValue, CalendarSpeech.phoneSaidNote)
        XCTAssertTrue(host.built.isEmpty, "no second send")
        var book = CalendarTurnBook()
        XCTAssertTrue(book.claimForPhone(turn: 2, signature: "day:x"))
        XCTAssertEqual(book.toolStep(turn: 2, signature: "day:x", onLens: false, lensAvailable: true), .phoneShown)
        XCTAssertEqual(book.toolStep(turn: 2, signature: "day:x", onLens: false, lensAvailable: false), .phoneSaid)
        book.noteSent(turn: 2, true)
        XCTAssertEqual(book.toolStep(turn: 2, signature: "day:x", onLens: true, lensAvailable: false), .phoneShown,
                       "a frame that went up and is still the lens's card stays phone shown")
    }

    /// s1025 r2 re-check 2 (nit): in a batch the phone's own request covers only itself. When its frame could not go up,
    /// the phone said that request aloud and its call stays silent, but a call the phone's frame does not cover is still
    /// answered (`phoneSaid = CalendarBatch.covers(frame, request)` had no test: set to true, every focused test stayed
    /// green).
    func testABatchCallThePhoneDidNotCoverIsStillAnswered() async {
        let (e, host, _) = engine()
        XCTAssertTrue(host.book.claimForPhone(turn: 1, signature: "day:2026-10-22"))
        host.book.noteSent(turn: 1, false)
        let out = await e.scheduleBatch([#"{"ask":"next"}"#, #"{"ask":"day"}"#])
        XCTAssertEqual(out.map(\.speak), [true, false], "the next item is answered; the phone said the day")
        XCTAssertEqual(out.map { $0.output["shown"]?.boolValue }, [false, false])
        XCTAssertEqual(out.last?.output["note"]?.stringValue, CalendarSpeech.phoneSaidNote)
        // s1025 r3 (re-check 3, nit): the call the phone did not cover was told to say nothing (the phone's note went to
        // every call of the batch), against its own speak flag. It gets the plain not-shown answer: no note, not "by" the
        // phone.
        XCTAssertNil(out.first?.output["note"], "the next item: \(out.first?.output["note"]?.stringValue ?? "")")
        XCTAssertNil(out.first?.output["by"])
        XCTAssertEqual(out.last?.output["by"]?.stringValue, "phone")
    }

    /// s1025 r3 (re-check 3, nit): the same batch while the phone's frame for the day is up: the next item's call was told
    /// "The phone already put this on the lens and said it. Say nothing more." though nothing of it is on the lens.
    func testABatchCallThePhoneDidNotCoverIsNeverToldThePhoneShowedIt() async {
        let (e, host, _) = engine()
        XCTAssertTrue(host.book.claimForPhone(turn: 1, signature: "day:2026-10-22"))
        host.book.noteSent(turn: 1, true)
        let out = await e.scheduleBatch([#"{"ask":"next"}"#, #"{"ask":"day"}"#])
        XCTAssertEqual(out.map(\.speak), [true, false], "the next item is answered; the phone showed the day")
        XCTAssertEqual(out.map { $0.output["shown"]?.boolValue }, [false, true])
        XCTAssertNil(out.first?.output["note"], "the next item: \(out.first?.output["note"]?.stringValue ?? "")")
        XCTAssertNil(out.first?.output["by"])
        XCTAssertEqual(out.last?.output["note"]?.stringValue, CalendarSpeech.phoneShownNote)
        XCTAssertEqual(out.last?.output["by"]?.stringValue, "phone")
        XCTAssertTrue(host.built.isEmpty, "no second send")
    }

    /// s1025 r3 (re-check 3, nit): the phone's frame on its way while the lens is starting may still go up: the answer
    /// claims neither (no "on the lens", no "never on the lens"), and the tool stays silent. The controller's real path:
    /// Quality25OctHostTests.
    func testThePhoneFrameOnItsWayWhileTheLensStartsClaimsNeither() async {
        let (e, host, _) = engine()
        XCTAssertTrue(host.book.claimForPhone(turn: 1, signature: "day:2026-10-22"))
        host.lensAvailable = false
        host.lensStarting = true
        let (out, speak) = await e.scheduleTool(arguments: #"{"ask":"day"}"#)
        XCTAssertFalse(speak, "the phone shows or says it")
        XCTAssertEqual(out["shown"]?.boolValue, false)
        XCTAssertEqual(out["note"]?.stringValue, CalendarSpeech.phonePendingNote)
        XCTAssertTrue(host.built.isEmpty, "no second send")
        var book = CalendarTurnBook()
        XCTAssertTrue(book.claimForPhone(turn: 2, signature: "day:x"))
        XCTAssertEqual(book.toolStep(turn: 2, signature: "day:x", onLens: false, lensAvailable: false, lensStarting: true),
                       .phonePending)
        XCTAssertEqual(book.toolStep(turn: 2, signature: "day:x", onLens: false, lensAvailable: true, lensStarting: true),
                       .phoneShown)
        book.noteSent(turn: 2, false)
        XCTAssertEqual(book.toolStep(turn: 2, signature: "day:x", onLens: false, lensAvailable: false, lensStarting: true),
                       .phoneSaid, "a frame that could not go up")
    }

    /// Critique B3: quiet mode keeps the frame and asks for no reply.
    func testQuietModeKeepsTheFrameAndSkipsTheReply() async {
        let (e, host, _) = engine()
        host.quiet = true
        let (out, speak) = await e.scheduleTool(arguments: #"{"ask":"tomorrow"}"#)
        XCTAssertFalse(speak)
        XCTAssertEqual(out["shown"]?.boolValue, true)
        XCTAssertEqual(out["note"]?.stringValue, CalendarSpeech.quietNote)
        // The lens could not take it: the model answers (the M5 way, no note).
        host.quiet = false
        host.lensSends = false
        host.book = CalendarTurnBook()
        let (off, offSpeak) = await e.scheduleTool(arguments: #"{"ask":"day"}"#)
        XCTAssertTrue(offSpeak)
        XCTAssertEqual(off["shown"]?.boolValue, false)
        XCTAssertNil(off["note"])
    }

    /// s1025 r2 fix-up (skeptic should-fix): the lens is off, so nothing was shown. 25 Oct shape (synthetic): after the
    /// lens dropped, "put my day back up" got "It's back up on your lens" (the server's tool text says the phone puts the
    /// agenda on the lens, and a not-shown output said nothing against it). The output now says nothing was shown and
    /// never to say it is on the lens; the items still go, so the model says what is on.
    func testTheLensOffSaysNothingWasShown() async {
        let (e, host, _) = engine()
        host.lensSends = false
        host.lensOff = true
        let (out, speak) = await e.scheduleTool(arguments: #"{"ask":"day"}"#)
        XCTAssertTrue(speak)
        XCTAssertEqual(out["shown"]?.boolValue, false)
        XCTAssertEqual(out["note"]?.stringValue, CalendarSpeech.lensOffNote)
        XCTAssertNotNil(out["items"], "the model still says what is on")
        // s1025 r2 re-check (should-fix): a true limit, so a reply on this turn that says so is never cut as a denial.
        XCTAssertTrue(CalendarDenial.honestLimit(out))
        XCTAssertEqual(CalendarSpeech.lensOffNote,
                       "The lens is off: nothing was shown. Say what is on in a few words; never say it is on the lens.",
                       "the wording measured in text (skeptic's sk_cal2, convbench)")
        // Off the record keeps its own not-shown note (no data goes back).
        e.settings.offRecord = true
        host.book = CalendarTurnBook()
        let off = await e.scheduleTool(arguments: #"{"ask":"day"}"#)
        XCTAssertEqual(off.output["note"]?.stringValue, CalendarSpeech.offRecordNotShownNote)
    }

    /// s1025 r2 re-check 2 (should-fix): every reason the lens refuses a frame that means nothing reached it (the lens
    /// off, lost to heat or a phone call's screen, hidden, dismissed) gives the `schedule` answer the lens-off note; an
    /// invalid frame or a duplicate of the one already up does not (the presenter's decision is
    /// `CalendarShown.nothingOnLens`, as the controller's). Through the real MemoryConversation.
    func testEveryReasonNothingReachedTheLensSaysNothingWasShown() async {
        for reason in LensNotSentReason.allCases {
            let (e, host, _) = engine()
            host.lensSends = false
            host.notSentReason = reason
            let (out, speak) = await e.scheduleTool(arguments: #"{"ask":"day"}"#)
            let nothing = ![LensNotSentReason.invalid, .duplicate].contains(reason)
            XCTAssertEqual(out["shown"]?.boolValue, false, reason.rawValue)
            XCTAssertEqual(out["note"]?.stringValue == CalendarSpeech.lensOffNote, nothing, reason.rawValue)
            XCTAssertTrue(speak, "the model says what is on: \(reason.rawValue)")
            XCTAssertNotNil(out["items"], reason.rawValue)
        }
    }

    /// Critique M9: off the record the frame goes up and nothing goes back to the model.
    func testOffTheRecordShowsTheFrameAndSendsNoData() async {
        let (e, host, _) = engine()
        e.settings.offRecord = true
        let (out, speak) = await e.scheduleTool(arguments: #"{"ask":"day"}"#)
        XCTAssertTrue(speak)
        XCTAssertEqual(out, ["shown": true, "off_record": true, "note": .string(CalendarSpeech.offRecordNote)])
        XCTAssertEqual(host.requests.last?.offRecord, true)
        host.presenter = false
        let refused = await e.scheduleTool(arguments: #"{"ask":"day"}"#)
        XCTAssertEqual(refused.output["error"]?.stringValue, "off_record", "no presenter: refused as before")
        // With the calendar frame off nothing is even read (the M5 review fix).
        e.settings.calendarFrame = false
        var read = 0
        e.scheduleInput = { [london] _ in read += 1; return ScheduleToolInput(snapshot: .empty, zone: london) }
        let off = await e.scheduleTool(arguments: #"{"ask":"day"}"#)
        XCTAssertEqual(off.output["error"]?.stringValue, "off_record")
        XCTAssertEqual(read, 0)
    }

    /// Critique M10: two day calls in one response give one frame of both days; a mixed batch shows the last call.
    func testBatchOfCallsGivesOneFrame() async {
        let (e, host, _) = engine(events: [ev("Parkrun", "2026-10-24T09:00:00+01:00", "2026-10-24T10:00:00+01:00")])
        let both = await e.scheduleBatch([#"{"ask":"day","day":"saturday"}"#, #"{"ask":"day","day":"sunday"}"#])
        XCTAssertEqual(host.requests.count, 1)
        XCTAssertEqual(host.requests.first?.request.ask, "span")
        XCTAssertEqual(both.map { $0.output["shown"]?.boolValue }, [true, true])
        host.book = CalendarTurnBook()
        let mixed = await e.scheduleBatch([#"{"ask":"day"}"#, #"{"ask":"free","time":"3pm"}"#])
        XCTAssertEqual(host.requests.last?.request.ask, "free")
        XCTAssertEqual(mixed.map { $0.output["shown"]?.boolValue }, [false, true])
    }

    /// Critique B4: a day past the read window is read first, or refused; never answered from nothing.
    func testADayPastTheReadWindowIsReadFirst() async {
        let (e, host, _) = engine()
        defer { withExtendedLifetime(host) {} }
        let monday = LocalDay(year: 2026, month: 10, day: 19)
        e.scheduleInput = { [london] _ in
            ScheduleToolInput(snapshot: .empty, calendar: [], zone: london, calendarWindow: monday...monday.adding(days: 20))
        }
        let refused = await e.scheduleTool(arguments: #"{"ask":"day","day":"2026-12-01"}"#)
        XCTAssertEqual(refused.output["error"]?.stringValue, "beyond_window")
        let flight = ev("Flight to Lisbon", "2026-12-01T07:00:00Z", "2026-12-01T09:30:00Z")
        e.scheduleInputFor = { [london] _, window in
            ScheduleToolInput(snapshot: .empty, calendar: [flight], zone: london, calendarWindow: window)
        }
        let read = await e.scheduleTool(arguments: #"{"ask":"day","day":"2026-12-01"}"#)
        XCTAssertNil(read.output["error"])
        XCTAssertEqual(read.output["items"]?.arrayValue?.first?["title"]?.stringValue, "Flight to Lisbon")
    }

    /// Critique D7 / B5: a locked vault answers from the calendar; an empty read while the phone is locked is unverified.
    func testLockedVaultAndLockedPhone() async {
        let (e, host, vault) = engine()
        vault.state = .locked
        let out = await e.scheduleTool(arguments: #"{"ask":"day"}"#).output
        XCTAssertNil(out["error"])
        XCTAssertEqual(out["timetable"]?.stringValue, "unavailable")
        XCTAssertEqual(host.requests.count, 1, "the frame still goes up")
        let (locked, lockedHost, _) = engine(events: [], read: CalendarRead(access: .full, protectedData: false, rawCount: 0))
        let empty = await locked.scheduleTool(arguments: #"{"ask":"day"}"#).output
        XCTAssertEqual(empty["calendar"]?.stringValue, "unverified")
        XCTAssertEqual(empty["note"]?.stringValue, CalendarSpeech.unverifiedNote)
        XCTAssertEqual(lockedHost.built.first?.notice, CalendarAgendaBuilder.lockedNotice)
        let (denied, deniedHost, _) = engine(events: [], read: CalendarRead(access: .denied))
        let off = await denied.scheduleTool(arguments: #"{"ask":"day"}"#).output
        XCTAssertEqual(deniedHost.built.first?.notice, CalendarAgendaBuilder.offNotice)
        XCTAssertEqual(off["calendar_access"]?.stringValue, "not_allowed")
        XCTAssertEqual(off["access_line"]?.stringValue, CalendarSpeech.offLine)
        XCTAssertTrue(off["note"]?.stringValue?.contains(CalendarSpeech.offLine) == true)
    }

    /// Critique M6: with the importer off, `scope: documents` searches everything, and a miss says documents are off.
    func testRecallDocumentsRunsAsAllWithTheImporterOff() async {
        let (e, host, vault) = engine()
        defer { withExtendedLifetime(host) {} }
        e.settings.documentImport = false
        var searched: [String] = []
        e.documentSearch = { q, _ in searched.append(q); return [] }
        let miss = await e.recall(arguments: #"{"query":"flight","scope":"documents"}"#)
        XCTAssertEqual(miss["count"]?.intValue, 0)
        XCTAssertEqual(miss["documents_off"]?.boolValue, true)
        XCTAssertTrue(miss["note"]?.stringValue?.contains(MemoryConversation.documentsOffNote) == true)
        XCTAssertEqual(vault.lastQuery?.text, "flight", "the notes were searched too")
        // With the importer on, documents answer alone, as before.
        e.settings.documentImport = true
        vault.lastQuery = nil
        let docsOnly = await e.recall(arguments: #"{"query":"flight","scope":"documents"}"#)
        XCTAssertNil(docsOnly["documents_off"])
        XCTAssertNil(vault.lastQuery)
        XCTAssertEqual(searched, ["flight", "flight"])
    }

    func testLenientScheduleArguments() {
        XCTAssertEqual(ScheduleToolArgs.lenient(#"{"ask":"tomorrow"}"#), ScheduleToolArgs(ask: .day, day: "tomorrow"))
        XCTAssertEqual(ScheduleToolArgs.lenient(#"{"ask":"Calendar","day":"friday"}"#), ScheduleToolArgs(ask: .day, day: "friday"))
        XCTAssertEqual(ScheduleToolArgs.lenient(#"{"ask":"busy","time":"3pm","minutes":"30"}"#),
                       ScheduleToolArgs(ask: .free, time: "3pm", minutes: 30))
        XCTAssertEqual(ScheduleToolArgs.lenient(#"{"ask":"day","day":"today"}"#), ScheduleToolArgs(ask: .day, day: "today"))
        XCTAssertNil(ScheduleToolArgs.lenient("{}"))
        XCTAssertNil(ScheduleToolArgs.lenient(#"{"ask":42}"#))
        XCTAssertNil(ScheduleToolArgs.lenient(#"{"ask":"weather"}"#))
        // Review fix: "this week" / "next week" as the day is the week ask (the voice path's words for next week).
        XCTAssertEqual(ScheduleToolArgs.lenient(#"{"ask":"week","day":"next week"}"#), ScheduleToolArgs(ask: .week, day: "next monday"))
        XCTAssertEqual(ScheduleToolArgs.lenient(#"{"ask":"day","day":"Next Week"}"#), ScheduleToolArgs(ask: .week, day: "next monday"))
        XCTAssertEqual(ScheduleToolArgs.lenient(#"{"ask":"week","day":"this week"}"#), ScheduleToolArgs(ask: .week))
        XCTAssertEqual(ScheduleToolArgs.lenient(#"{"ask":"agenda","day":"the week"}"#), ScheduleToolArgs(ask: .week))
        XCTAssertEqual(CalendarVoice.parse("what's on next week")?.args, ScheduleToolArgs.lenient(#"{"ask":"week","day":"next week"}"#),
                       "one meaning on both paths")
        // next / now / find never use the day: one they cannot read is dropped instead of "which day?".
        XCTAssertEqual(ScheduleToolArgs.lenient(#"{"ask":"next","query":"lab","day":"this week"}"#),
                       ScheduleToolArgs(ask: .next, query: "lab"))
        XCTAssertEqual(ScheduleToolArgs.lenient(#"{"ask":"next","day":"friday"}"#), ScheduleToolArgs(ask: .next, day: "friday"))
        XCTAssertEqual(ScheduleToolArgs.lenient(#"{"ask":"free","day":"next week","time":"3pm"}"#),
                       ScheduleToolArgs(ask: .free, day: "next week", time: "3pm"), "free keeps its day (and asks which day)")
        // The reference parser's own decode is unchanged (T15 parity).
        XCTAssertNil(ScheduleToolArgs.parse(#"{"ask":"tomorrow"}"#))
        XCTAssertEqual(ScheduleToolArgs.parse(#"{"ask":"week","day":"next week"}"#), ScheduleToolArgs(ask: .week, day: "next week"))
    }

    /// Review fix: "what's on next week?" through the model's `schedule` call answers next week instead of "which day?".
    func testScheduleToolAnswersThisAndNextWeekByName() async {
        let (e, host, _) = engine()
        let next = await e.scheduleTool(arguments: #"{"ask":"week","day":"next week"}"#).output
        XCTAssertNil(next["error"])
        XCTAssertEqual(host.requests.last?.request, CalendarRequest(.week(LocalDay(year: 2026, month: 10, day: 26))))
        host.book = CalendarTurnBook()
        let this = await e.scheduleTool(arguments: #"{"ask":"week","day":"this week"}"#).output
        XCTAssertNil(this["error"])
        XCTAssertEqual(host.requests.last?.request, CalendarRequest(.week(LocalDay(year: 2026, month: 10, day: 19))))
    }

    /// Review fix: one calendar read covers the asked days (from the Monday before the day ahead, to a week after),
    /// never today to a far date (EventKit reads on the main actor).
    func testReadSpanCoversTheAskedDaysOnly() {
        XCTAssertEqual(CalendarRequest.readSpan(for: thu...thu),
                       LocalDay(year: 2026, month: 10, day: 19)...LocalDay(year: 2026, month: 10, day: 29))
        // A Monday reads from the week before (a free ask at 00:30 looks back into Sunday).
        let mon = LocalDay(year: 2026, month: 10, day: 26)
        XCTAssertEqual(CalendarRequest.readSpan(for: mon...mon.adding(days: 6)).lowerBound, LocalDay(year: 2026, month: 10, day: 19))
        // A date months away reads about two weeks, not every day from today.
        let far = LocalDay(year: 2027, month: 3, day: 10)
        let span = CalendarRequest.readSpan(for: far...far)
        XCTAssertEqual(span.lowerBound, LocalDay(year: 2027, month: 3, day: 8))
        XCTAssertLessThanOrEqual(span.lowerBound.days(to: span.upperBound), 14)
        XCTAssertTrue(span.contains(far))
        // Every frame's window is inside its read (the agenda never reads a day the read missed).
        let now = at("2026-10-22T13:40:00+01:00")
        for kind: CalendarRequest.Kind in [.day(thu), .week(thu), .next(query: nil, classesOnly: false), .now,
                                           .free(start: at("2026-10-26T00:30:00+00:00"), minutes: 60),
                                           .days([thu, thu.adding(days: 2)])] {
            let window = CalendarRequest(kind).window(now: now, zone: london)
            let read = CalendarRequest.readSpan(for: window)
            XCTAssertTrue(read.contains(window.lowerBound) && read.contains(window.upperBound), "\(kind)")
        }
    }
}
