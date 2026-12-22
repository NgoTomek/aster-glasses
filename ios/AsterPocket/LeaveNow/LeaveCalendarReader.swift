// Wave 2 leave-now L10 (docs/wave2/leave-now-design.md §6.3, §7.2, critique B14): the phone calendar for leave-now.
//
// App-only. Reads through UpcomingSource's EKEventStore (no third store, B14), from now − 1 h to now + 12 h, only with full
// calendar access, cached for 5 minutes and dropped when the calendar database changes (EKEventStoreChanged, which also
// calls `onChange`: the controller re-reads and ticks). Each event goes through `UpcomingSource.keeps(_:)` (cancelled and
// declined events are not on his calendar; one rule) and becomes a plain `LeaveCalendarEvent`. The notes are read in
// memory only, for `hasMeetingLink`, and never kept. Titles and places stay on the phone; nothing is logged from here.
// Nothing here is hardware-verified.

import CoreLocation
import EventKit
import Foundation
import UIKit

@MainActor
final class LeaveCalendarReader: LeaveCalendarReading {
    var onChange: (() -> Void)?
    private let upcoming: UpcomingSource
    private var cache: (at: Date, read: LeaveCalendarRead)?
    private var observer: NSObjectProtocol?

    init(upcoming: UpcomingSource) {
        self.upcoming = upcoming
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: upcoming.eventStore,
                                                          queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cache = nil
                self?.onChange?()
            }
        }
    }

    /// The store the read goes through: UpcomingSource's.
    var store: EKEventStore { upcoming.eventStore }

    var access: CalendarAccess { CalendarAccess.current() }

    func read(now: Date) -> LeaveCalendarRead {
        let access = CalendarAccess.current()
        let unlocked = UIApplication.shared.isProtectedDataAvailable
        if let cache, cache.read.access == access, cache.read.protectedData == unlocked, now >= cache.at,
           now.timeIntervalSince(cache.at) < LeaveTiming.calendarCacheAge {
            return cache.read
        }
        var read = LeaveCalendarRead(events: [], access: access, protectedData: unlocked)
        if access == .full {
            let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-LeaveTiming.calendarReadBefore),
                                                     end: now.addingTimeInterval(LeaveTiming.calendarReadAfter), calendars: nil)
            read.events = store.events(matching: predicate).filter(UpcomingSource.keeps).map(Self.mirror)
        }
        cache = (now, read)
        return read
    }

    /// The fields leave-now needs, as plain values. The notes only say whether they hold a call link.
    static func mirror(_ e: EKEvent) -> LeaveCalendarEvent {
        let start: Date = e.startDate
        let structured = e.structuredLocation
        let geo = structured?.geoLocation.map { LeaveCoordinate($0.coordinate.latitude, $0.coordinate.longitude) }
        let me = e.attendees?.first(where: \.isCurrentUser)
        let calendar = e.calendar
        return LeaveCalendarEvent(
            id: e.eventIdentifier ?? e.calendarItemIdentifier,
            title: e.title ?? "",
            start: start,
            end: e.endDate ?? start.addingTimeInterval(1800),
            allDay: e.isAllDay,
            location: e.location,
            placeTitle: LeaveShell.firstLine(structured?.title),
            geo: geo,
            urlHost: e.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.host },
            hasMeetingLink: LeaveCalendarEvent.meetingLink(inNotes: e.notes),
            status: status(e.status),
            myParticipantStatus: me.map { participation($0.participantStatus) },
            availabilityFree: e.availability == .free,
            calendarId: calendar?.calendarIdentifier ?? "",
            isBirthday: calendar?.type == .birthday,
            isHolidaySubscription: LeaveShell.isHolidayCalendar(title: calendar?.title, subscribed: calendar?.type == .subscription))
    }

    private static func status(_ s: EKEventStatus) -> LeaveCalendarEvent.Status {
        switch s {
        case .confirmed: return .confirmed
        case .tentative: return .tentative
        case .canceled: return .canceled
        case .none: return .none
        @unknown default: return .none
        }
    }

    private static func participation(_ s: EKParticipantStatus) -> LeaveCalendarEvent.Participation {
        switch s {
        case .pending: return .pending
        case .accepted: return .accepted
        case .declined: return .declined
        case .tentative: return .tentative
        case .delegated: return .delegated
        case .completed: return .completed
        case .inProcess: return .inProcess
        case .unknown: return .unknown
        @unknown default: return .unknown
        }
    }
}
