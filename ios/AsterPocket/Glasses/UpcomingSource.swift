// Patch M5 UpcomingSource (docs/memory-import-m5/SPEC.md rev 2 §5.2; BUILD_PLAN P3, owner R). App-only.
//
// - Takes the today feed of `LensCalendarSource` (unchanged; `setCalendarToday`) and keeps a SEPARATE 14-day EventKit
//   query for the `schedule` tool's day / week / free / find (the lens feed reads today only).
// - Publishes today's remaining MERGED occurrences (timetable + calendar, duplicates folded, timetable first on
//   weekdays) to `onEvents` (-> `lensController.setV2Events`). The cap of 6 is applied AFTER the merge
//   (`UpcomingPlan.lensEvents`); `LensCalendarSource.maxEvents` applies to its own feed only.
// - Calendar denied or off: timetable occurrences still flow (the calendar feed is just empty).
// - Wakes at every start, every end and 5 minutes before each start: each wake republishes and calls `onWake`
//   (the integrator wires it to `conversation.scheduleContextUpdate()`, so at 12:01 the context line already names the
//   next class). A 5-minute safety refresh runs while started; nothing ticks on the lens (only changed lists publish).
// - `scheduleInput(at:)` and `contextLine(at:)` feed the `schedule` tool and `ConversationContext.scheduleLine`.
// Titles stay on the phone except in the voice context and tool results the wearer asks for (D3). Logs carry counts
// only. Nothing here is hardware-verified.

import EventKit
import Foundation
import UIKit

@MainActor
final class UpcomingSource {
    /// Today's remaining merged occurrences, soonest first, capped at `maxEvents` (-> `lensController.setV2Events`).
    var onEvents: (([LV2Event]) -> Void)?
    /// Called at every occurrence start, end and 5 minutes before each start, after `onEvents`
    /// (the integrator wires it to `conversation.scheduleContextUpdate()`).
    var onWake: (() -> Void)?
    /// Review fix: every boundary wake (start, start + 10 min, end, start − 5 min), even when the merged list did not
    /// change: the lens recomposes so its hero flips Next -> Now -> the next class on a resting dashboard.
    var onBoundary: (() -> Void)?
    /// The import store's schedule (P5); nil = no timetable yet.
    weak var store: ScheduleStoreReading?
    /// `.autoLearned` notes for the latest-note values (SPEC §5.6); nil = none.
    var notes: (() -> [ScheduleNote])?
    /// The phone zone (tests and previews may pin it).
    var zone: () -> TimeZone = { TimeZone.current }
    var now: () -> Date = { Date() }

    static let maxEvents = 6
    static let preStartWakeSeconds: Double = 5 * 60
    static let queryDays = 14
    /// Safety refresh while started (a schedule edit or a missed notification still lands).
    static let safetyRefreshSeconds: Double = 300

    /// Wave 2 leave-now L10 (critique B14): internal, so leave-now's calendar reader reads through it (no third EKEventStore).
    let eventStore = EKEventStore()
    private let log: ProbeLog
    private var calendarToday: [LV2Event] = []
    private(set) var published: [LV2Event]?
    private(set) var running = false
    private var wakeTask: Task<Void, Never>?

    init(log: ProbeLog = .shared) {
        self.log = log
    }

    /// The lens wants events (call regardless of the calendar setting: the timetable flows without it).
    func start() {
        guard !running else { return }
        running = true
        refresh()
    }

    func stop() {
        guard running else { return }
        running = false
        wakeTask?.cancel()
        wakeTask = nil
        published = nil
        onEvents?([])
    }

    /// `LensCalendarSource.onEvents` lands here (today's calendar feed; empty when denied or off).
    func setCalendarToday(_ events: [LV2Event]) {
        calendarToday = events
        refresh()
    }

    /// Recompute and republish now (a schedule import finished, settings changed, the calendar changed).
    func refresh() {
        publish(reason: "refresh", wake: false)
    }

    private var snapshot: ScheduleSnapshot { store?.scheduleSnapshot ?? .empty }

    private func noteList() -> [ScheduleNote] { notes?() ?? [] }

    /// Wave 2 leave-now L10: the timetable's occurrences overlapping [from, to), with the spoken notes and no calendar of
    /// their own (leave-now merges its own calendar read, LeaveTrips).
    func timetableOccurrences(from: Date, to: Date) -> [ScheduleOccurrence] {
        ScheduleResolver(snapshot: snapshot, calendar: [], notes: noteList(), zone: zone()).occurrences(from: from, to: to)
    }

    private func publish(reason: String, wake: Bool) {
        guard running else { return }
        let at = now()
        let events = UpcomingPlan.lensEvents(snapshot: snapshot, calendarToday: calendarToday, notes: noteList(), now: at,
                                             zone: zone(), cap: Self.maxEvents)
        if events != published {
            published = events
            onEvents?(events)
            log.log("upcoming_events", data: ["count": .int(events.count),
                                               "timetable": .int(events.filter { $0.source != .calendar }.count),
                                               "reason": .string(reason)])
        }
        if wake {
            onBoundary?()
            onWake?()
        }
        scheduleWake(events, now: at)
    }

    private func scheduleWake(_ events: [LV2Event], now at: Date) {
        wakeTask?.cancel()
        let boundary = UpcomingPlan.nextWake(events, now: at, preStart: Self.preStartWakeSeconds)
        let untilBoundary = boundary.map { $0.timeIntervalSince(at) + 1 }
        let delay = min(untilBoundary ?? Self.safetyRefreshSeconds, Self.safetyRefreshSeconds)
        let isBoundary = untilBoundary.map { $0 <= Self.safetyRefreshSeconds } ?? false
        wakeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1, delay) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.publish(reason: isBoundary ? "boundary" : "timer", wake: isBoundary)
        }
    }

    /// Today's day summary for the first dashboard of the day (the integrator passes it to `todayGroup` while
    /// `LensDaySummaryGate.isDue`); nil on an empty day.
    func daySummary(at: Date) -> LensDaySummary? {
        UpcomingPlan.dashboard(snapshot: snapshot, calendarToday: calendarToday, notes: noteList(), now: at, zone: zone()).summary
    }

    // MARK: Voice (schedule tool, context line)

    /// Phone-calendar events from `from` for `days` (empty when access is not full).
    func calendarEvents(from: Date, days: Int = UpcomingSource.queryDays) -> [ScheduleCalendarEvent] {
        calendarRead(from: from, days: days).events
    }

    /// Track cal (Critique m16, B5): the events and what the read saw. Cancelled events and invitations the wearer
    /// declined are left out; "show as free" events are kept but never make the wearer busy. The raw EventKit count and
    /// whether the phone was unlocked go to the logs (an empty read while locked must not read as a free day).
    func calendarRead(from: Date, days: Int) -> (events: [ScheduleCalendarEvent], read: CalendarRead) {
        var read = CalendarRead(access: CalendarAccess.current(), protectedData: UIApplication.shared.isProtectedDataAvailable)
        guard read.access == .full else { return ([], read) }
        let end = from.addingTimeInterval(Double(days) * 86_400)
        let predicate = eventStore.predicateForEvents(withStart: from, end: end, calendars: nil)
        let raw = eventStore.events(matching: predicate)
        read.rawCount = raw.count
        let events = raw.filter(Self.keeps).map { e in
            let title = (e.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return ScheduleCalendarEvent(title: title.isEmpty ? "Event" : title, start: e.startDate,
                                         end: e.endDate ?? e.startDate.addingTimeInterval(1800), location: e.location,
                                         allDay: e.isAllDay, showsFree: e.availability == .free)
        }
        return (events, read)
    }

    /// Critique m16: a cancelled event, or an invitation the wearer declined, is not on their calendar.
    static func keeps(_ e: EKEvent) -> Bool {
        if e.status == .canceled { return false }
        if let me = e.attendees?.first(where: \.isCurrentUser), me.participantStatus == .declined { return false }
        return true
    }

    /// Everything the `schedule` tool needs (`MemoryConversation.scheduleInput`).
    func scheduleInput(at: Date) -> ScheduleToolInput? {
        let tz = zone()
        // From the start of last week: `week` and `day` may ask about earlier days of this week.
        let monday = LocalDay.of(at, in: tz).monday
        let days = Self.queryDays + 7
        let r = calendarRead(from: monday.startOfDay(in: tz), days: days)
        return ScheduleToolInput(snapshot: snapshot, calendar: r.events, notes: noteList(), zone: tz,
                                 calendarWindow: monday...monday.adding(days: days - 1), calendarRead: r.read)
    }

    /// Track cal (Critique B4): the same input read for `window` (from its Monday, the asked days plus a week), so a
    /// date past the default three weeks is read before anything is said about it. Review fix: the read covers the asked
    /// days only (`CalendarRequest.readSpan`), never today to a far date (EventKit reads on the main actor).
    func scheduleInput(at: Date, covering window: ClosedRange<LocalDay>) -> ScheduleToolInput? {
        let tz = zone()
        let span = CalendarRequest.readSpan(for: window)
        let r = calendarRead(from: span.lowerBound.startOfDay(in: tz), days: span.lowerBound.days(to: span.upperBound) + 1)
        return ScheduleToolInput(snapshot: snapshot, calendar: r.events, notes: noteList(), zone: tz,
                                 calendarWindow: span, calendarRead: r.read)
    }

    /// The masked-by-caller "Schedule: …" line (`ConversationContext.scheduleLine`).
    func contextLine(at: Date) -> String? {
        let tz = zone()
        return UpcomingPlan.contextLine(snapshot: snapshot, calendar: calendarEvents(from: at.addingTimeInterval(-12 * 3600)),
                                        notes: noteList(), now: at, zone: tz)
    }
}
