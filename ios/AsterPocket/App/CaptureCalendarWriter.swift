// Wave 2 capture C7 (docs/wave2/capture-design.md §1.3 and §2.8 with its Critique M11 and M15; the build plan's C7): the one
// EventKit writer for a capture. Owner: capture. App-only (EventKit, UIKit).
//
// - One store (critique M11): AppModel's `upcoming.eventStore`, UpcomingSource's (internal since leave-now L10), which
//   leave-now reads too. No third EKEventStore.
// - `access` / `requestAccess` for events and reminders. Callers ask only with Aster in front and the phone unlocked; the
//   writer also refuses to ask from anywhere else, where iOS shows no prompt. Nothing calls them yet (C8, C9).
// - `write` takes C3's CaptureWritePlan as it is (the title, place, notes "Added by Aster from a photo, …", the start and
//   end or the due date, the one alarm): it reads protected data, saves (an event in the default calendar for new events,
//   this event only; a reminder in the default list), then looks the item up by its identifier when the access lets it
//   (critique M11). CaptureWriteRules decides: written, the "Adds when you unlock" deferral, not allowed, or failed.
// - `remove` (Undo) removes the object the save kept (write-only access cannot fetch it back), or fetches it with full
//   access; a failure is "Remove it in Calendar" / "Remove it in Reminders".
// - `target`: the default calendar's (list's) name and how many can take an add, for the card's "Calendar · Home" row
//   (C5, critique M15); nil without full access. The name goes to the lens only.
// - The store seam (C7 fix-up): CaptureEventStoring is all the writer asks of EventKit (the access, the default calendar
//   or list, save, remove, the look-up by identifier, the writable count), and the lock read (`protectedData`) is
//   injected too. The app's is CaptureLiveEventStore over UpcomingSource's store; CaptureCalendarWriterHostTests drives
//   this writer's own write and Undo through a stand-in that saves nothing (nothing reaches Calendar or Reminders).
// Logs codes and counts only (`capture_write`, `capture_remove`, `capture_access`): never a title, a place, a note, a date
// or an identifier. C8's capture-run host tests inject a fake CaptureWriting. Nothing here has run on the phone (probes
// P-C8, P-C14).

import EventKit
import Foundation
import UIKit

/// What C8's capture run needs from EventKit (its host tests inject a fake).
@MainActor
protocol CaptureWriting: AnyObject {
    /// The permission now: events for a calendar add, reminders for a reminder.
    func access(_ want: CaptureWant) -> CalendarAccess
    /// Asks iOS once, with Aster in front and the phone unlocked; from anywhere else it asks nothing. The access after.
    func requestAccess(_ want: CaptureWant) async -> CalendarAccess
    /// Writes one plan (C3): checks protected data, saves, then finds it again by its identifier.
    func write(_ plan: CaptureWritePlan) async -> CaptureWriteOutcome
    /// Undo of a write.
    func remove(_ ref: CaptureWriteRef) async -> CaptureRemoveOutcome
    /// Where an add goes and how many calendars (lists) can take one; nil without full access.
    func target(_ want: CaptureWant) -> CaptureTarget?
    /// C8 (critique M11): a deferred write's earlier save, looked up at the unlock by the identifier it returned, so an item
    /// that went in while the phone was locked is never written twice. nil when it is not there, or the access cannot
    /// read it back (only full access can).
    func find(_ want: CaptureWant, identifier: String) -> CaptureWriteRef?
}

/// All the writer asks of EventKit (C7 fix-up), so its host tests drive the real write and Undo through a stand-in.
@MainActor
protocol CaptureEventStoring: AnyObject {
    /// The store new events and reminders are made with, and the one access is asked of.
    var store: EKEventStore { get }
    /// EventKit's permission: events for a calendar add, reminders for a reminder.
    func status(_ want: CaptureWant) -> EKAuthorizationStatus
    /// The default calendar for new events, or the default reminders list.
    func defaultCalendar(_ want: CaptureWant) -> EKCalendar?
    /// Saves one new item, committed (an event: this event only). EventKit's identifier for it (eventIdentifier, or a
    /// reminder's calendarItemIdentifier); nil when it gave none.
    func save(_ item: EKCalendarItem) throws -> String?
    /// Removes one item, committed (an event: this event only).
    func remove(_ item: EKCalendarItem) throws
    /// The item by its identifier (it takes full access).
    func item(withIdentifier identifier: String, want: CaptureWant) -> EKCalendarItem?
    /// How many calendars (lists) can take an add.
    func writableCount(_ want: CaptureWant) -> Int
}

/// The app's: UpcomingSource's EKEventStore (one store, critique M11). It never makes one.
@MainActor
final class CaptureLiveEventStore: CaptureEventStoring {
    let store: EKEventStore

    init(store: EKEventStore) { self.store = store }

    func status(_ want: CaptureWant) -> EKAuthorizationStatus {
        EKEventStore.authorizationStatus(for: want == .reminder ? .reminder : .event)
    }

    func defaultCalendar(_ want: CaptureWant) -> EKCalendar? {
        want == .reminder ? store.defaultCalendarForNewReminders() : store.defaultCalendarForNewEvents
    }

    func save(_ item: EKCalendarItem) throws -> String? {
        if let event = item as? EKEvent {
            try store.save(event, span: .thisEvent, commit: true)
            return event.eventIdentifier
        }
        guard let reminder = item as? EKReminder else { throw CaptureStoreError.notAnItem }
        try store.save(reminder, commit: true)
        return reminder.calendarItemIdentifier
    }

    func remove(_ item: EKCalendarItem) throws {
        if let event = item as? EKEvent {
            try store.remove(event, span: .thisEvent, commit: true)
            return
        }
        guard let reminder = item as? EKReminder else { throw CaptureStoreError.notAnItem }
        try store.remove(reminder, commit: true)
    }

    func item(withIdentifier identifier: String, want: CaptureWant) -> EKCalendarItem? {
        switch want {
        case .calendar: return store.event(withIdentifier: identifier)
        case .reminder: return store.calendarItem(withIdentifier: identifier) as? EKReminder
        }
    }

    func writableCount(_ want: CaptureWant) -> Int {
        store.calendars(for: want == .reminder ? .reminder : .event).filter(\.allowsContentModifications).count
    }
}

/// An item that is neither an event nor a reminder.
enum CaptureStoreError: Error {
    case notAnItem
}

@MainActor
final class CaptureCalendarWriter: CaptureWriting {
    /// Saved objects kept for Undo, newest last (write-only access cannot fetch one back by its identifier).
    static let keptMax = 8

    private let events: any CaptureEventStoring
    private let log: ProbeLog
    /// The zone a reminder's due date is given in (CaptureDue's components carry none): the phone's.
    private let zone: () -> TimeZone
    /// The phone is unlocked (protected data is available): read before every save (critique M11).
    private let protectedData: @MainActor () -> Bool
    private var kept: [(identifier: String, item: EKCalendarItem)] = []

    /// The app's writer, over UpcomingSource's store.
    convenience init(store: EKEventStore, log: ProbeLog, zone: @escaping () -> TimeZone = { TimeZone.current }) {
        self.init(events: CaptureLiveEventStore(store: store), log: log, zone: zone)
    }

    init(events: any CaptureEventStoring, log: ProbeLog, zone: @escaping () -> TimeZone = { TimeZone.current },
         protectedData: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable }) {
        self.events = events
        self.log = log
        self.zone = zone
        self.protectedData = protectedData
    }

    // MARK: Access

    func access(_ want: CaptureWant) -> CalendarAccess {
        Self.access(events.status(want))
    }

    func requestAccess(_ want: CaptureWant) async -> CalendarAccess {
        let before = access(want)
        guard before == .undetermined else { return before }
        let app = UIApplication.shared
        guard app.applicationState == .active, app.isProtectedDataAvailable else {
            log.log("capture_access", data: ["want": .string(want.rawValue), "asked": false, "why": "not_in_front"])
            return before
        }
        let store = events.store
        let granted: Bool
        switch want {
        case .calendar: granted = (try? await store.requestFullAccessToEvents()) ?? false
        case .reminder: granted = (try? await store.requestFullAccessToReminders()) ?? false
        }
        let after = access(want)
        log.log("capture_access", data: ["want": .string(want.rawValue), "asked": true, "granted": .bool(granted),
                                         "access": .string(after.rawValue)])
        return after
    }

    /// EventKit's status as plain values (as CalendarAccess.current() reads events).
    private static func access(_ status: EKAuthorizationStatus) -> CalendarAccess {
        if status == .fullAccess { return .full }
        if status == .notDetermined { return .undetermined }
        if status == .writeOnly { return .writeOnly }
        if status == .restricted { return .restricted }
        return .denied
    }

    // MARK: Write

    func write(_ plan: CaptureWritePlan) async -> CaptureWriteOutcome {
        let began = ProbeClock.monoNs()
        let access = self.access(plan.want)
        guard CaptureWriteRules.mayWrite(plan.want, access: access) else {
            return logged(.notAllowed(access), plan, access: access, unlocked: nil, began: began)
        }
        if plan.want == .calendar, plan.start == nil || plan.end == nil {
            return logged(.failed(code: "no_dates"), plan, access: access, unlocked: nil, began: began)
        }
        // Critique M11: whether the phone is unlocked is read before the save.
        let unlocked = protectedData()
        var saved: EKCalendarItem?
        let save: CaptureSaveResult
        let item: EKCalendarItem? = plan.want == .calendar ? makeEvent(plan) : makeReminder(plan)
        if let item {
            do {
                save = .saved(identifier: try events.save(item))
                saved = item
            } catch {
                save = .failed(code: "save_failed")
            }
        } else {
            save = .failed(code: plan.want == .calendar ? "no_calendar" : "no_list")
        }
        var verify = CaptureVerify.notAllowed
        if case .saved(let identifier?) = save, !identifier.isEmpty {
            // Only full access can read an item back (write-only cannot, even one Aster wrote).
            if CaptureWriteRules.canVerify(access) {
                verify = events.item(withIdentifier: identifier, want: plan.want) == nil ? .notFound : .found
            }
            if let saved { keep(saved, identifier: identifier) }
        }
        let outcome = CaptureWriteRules.outcome(want: plan.want, protectedData: unlocked, save: save, verify: verify)
        return logged(outcome, plan, access: access, unlocked: unlocked, began: began)
    }

    private func makeEvent(_ plan: CaptureWritePlan) -> EKEvent? {
        guard let start = plan.start, let end = plan.end, let calendar = events.defaultCalendar(.calendar) else { return nil }
        let event = EKEvent(eventStore: events.store)
        event.calendar = calendar
        event.title = plan.title
        event.location = plan.place
        event.notes = plan.notes
        event.isAllDay = plan.allDay
        event.startDate = start
        event.endDate = end
        if let alarm = plan.alarm { event.addAlarm(Self.alarm(alarm)) }
        return event
    }

    private func makeReminder(_ plan: CaptureWritePlan) -> EKReminder? {
        guard let list = events.defaultCalendar(.reminder) else { return nil }
        let reminder = EKReminder(eventStore: events.store)
        reminder.calendar = list
        reminder.title = plan.title
        reminder.location = plan.place
        reminder.notes = plan.notes
        if let due = plan.due {
            var parts = due.components
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone()
            parts.calendar = calendar
            parts.timeZone = calendar.timeZone
            reminder.dueDateComponents = parts
        }
        if let alarm = plan.alarm { reminder.addAlarm(Self.alarm(alarm)) }
        return reminder
    }

    private static func alarm(_ alarm: CaptureAlarm) -> EKAlarm {
        switch alarm {
        case .relative(let offset): return EKAlarm(relativeOffset: offset)
        case .absolute(let date): return EKAlarm(absoluteDate: date)
        }
    }

    // MARK: Undo

    func remove(_ ref: CaptureWriteRef) async -> CaptureRemoveOutcome {
        let failed = CaptureRemoveOutcome.failed(line: CaptureWriteRules.removeFailedLine(ref.want))
        // The object the save kept comes first: write-only access cannot fetch it back by its identifier.
        let item = kept.last(where: { $0.identifier == ref.identifier })?.item
            ?? (access(ref.want) == .full ? events.item(withIdentifier: ref.identifier, want: ref.want) : nil)
        guard let item else {
            log.log("capture_remove", data: ["want": .string(ref.want.rawValue), "code": "not_found"])
            return failed
        }
        guard item is EKEvent || item is EKReminder else {
            log.log("capture_remove", data: ["want": .string(ref.want.rawValue), "code": "not_removable"])
            return failed
        }
        do {
            try events.remove(item)
        } catch {
            log.log("capture_remove", data: ["want": .string(ref.want.rawValue), "code": "remove_failed",
                                             "unlocked": .bool(protectedData())])
            return failed
        }
        kept.removeAll { $0.identifier == ref.identifier }
        log.log("capture_remove", data: ["want": .string(ref.want.rawValue), "code": "removed"])
        return .removed
    }

    // MARK: The unlock (C8)

    func find(_ want: CaptureWant, identifier: String) -> CaptureWriteRef? {
        guard !identifier.isEmpty, CaptureWriteRules.canVerify(access(want)),
              events.item(withIdentifier: identifier, want: want) != nil else { return nil }
        return CaptureWriteRef(want: want, identifier: identifier, verified: true)
    }

    // MARK: Target

    func target(_ want: CaptureWant) -> CaptureTarget? {
        guard access(want) == .full, let calendar = events.defaultCalendar(want) else { return nil }
        return CaptureTarget(name: calendar.title, writable: events.writableCount(want))
    }

    // MARK: Internals

    private func keep(_ item: EKCalendarItem, identifier: String) {
        kept.removeAll { $0.identifier == identifier }
        kept.append((identifier, item))
        if kept.count > Self.keptMax { kept.removeFirst(kept.count - Self.keptMax) }
    }

    /// `capture_write`: design §7's target, ok, code, alarm (an offset code) and ms (§7's count is the capture run's: one
    /// line per item), with critique M11's access, all_day and, once the lock was read, unlocked.
    private func logged(_ outcome: CaptureWriteOutcome, _ plan: CaptureWritePlan, access: CalendarAccess, unlocked: Bool?,
                        began: UInt64) -> CaptureWriteOutcome {
        var ok = false
        if case .written = outcome { ok = true }
        var data: [String: JSONValue] = ["target": .string(plan.want.rawValue), "ok": .bool(ok), "code": .string(outcome.code),
                                         "alarm": .string(CaptureWriteRules.alarmCode(plan.alarm)),
                                         "ms": .double(ProbeClock.ms(from: began, to: ProbeClock.monoNs())),
                                         "access": .string(access.rawValue), "all_day": .bool(plan.allDay)]
        if let unlocked { data["unlocked"] = .bool(unlocked) }
        log.log("capture_write", data: data)
        return outcome
    }
}
