// Wave 2 capture C7 fix-up (docs/wave2/capture-design.md §1.3 and §2.8 with its Critique M11; the skeptic's should-fix): the
// REAL CaptureCalendarWriter's write and Undo, driven through its injected store and lock read. The stand-in store saves
// nothing anywhere: no event or reminder reaches the simulator's Calendar or Reminders, nothing asks for access, and its
// items are EventKit objects made in memory with a store that has none. What it pins is the writer's own M11 steps: it
// reads protected data before the save, looks the item up by its identifier only with full access, hands the result to
// CaptureWriteRules (a locked phone's failure is the "Adds when you unlock" deferral), keeps the saved object, and Undo
// removes that object first. Synthetic titles and identifiers only. Nothing here has run on the phone (probes P-C8, P-C14).

import EventKit
import XCTest
@testable import AsterPocket

@MainActor
final class CaptureCalendarWriterHostTests: XCTestCase {
    private struct StandInError: Error {}

    /// EventKit as the writer sees it, saving nothing: what it was asked, in order (the lock read included).
    @MainActor
    private final class StandInStore: CaptureEventStoring {
        /// EventKit objects are made with a store; this one is never asked for access and never saves.
        let store = EKEventStore()
        var statuses: [CaptureWant: EKAuthorizationStatus] = [.calendar: .fullAccess, .reminder: .fullAccess]
        var unlocked = true
        /// What each save returns, in order (nil: no identifier).
        var identifiers: [String?] = ["ek-1"]
        var saveError: Error?
        var removeError: Error?
        /// A saved item can be found again by its identifier.
        var findable = true
        var hasDefault = true
        private(set) var steps: [String] = []
        private(set) var saved: [EKCalendarItem] = []
        private(set) var removed: [EKCalendarItem] = []
        var byId: [String: EKCalendarItem] = [:]
        lazy var calendar: EKCalendar = {
            let calendar = EKCalendar(for: .event, eventStore: store)
            calendar.title = "Home"
            return calendar
        }()
        lazy var list: EKCalendar = {
            let list = EKCalendar(for: .reminder, eventStore: store)
            list.title = "Reminders"
            return list
        }()

        func readLock() -> Bool {
            steps.append("unlocked?")
            return unlocked
        }

        func clearSteps() { steps = [] }

        func status(_ want: CaptureWant) -> EKAuthorizationStatus { statuses[want] ?? .notDetermined }

        func defaultCalendar(_ want: CaptureWant) -> EKCalendar? {
            guard hasDefault else { return nil }
            return want == .reminder ? list : calendar
        }

        func save(_ item: EKCalendarItem) throws -> String? {
            steps.append("save")
            if let saveError { throw saveError }
            saved.append(item)
            let identifier = identifiers.isEmpty ? nil : identifiers.removeFirst()
            if let identifier, findable { byId[identifier] = item }
            return identifier
        }

        func remove(_ item: EKCalendarItem) throws {
            steps.append("remove")
            if let removeError { throw removeError }
            removed.append(item)
            byId = byId.filter { $0.value !== item }
        }

        func item(withIdentifier identifier: String, want: CaptureWant) -> EKCalendarItem? {
            steps.append("find " + identifier)
            return byId[identifier]
        }

        func writableCount(_ want: CaptureWant) -> Int { want == .reminder ? 1 : 2 }
    }

    private let zone = TimeZone(identifier: "Europe/London")!
    private var folders: [URL] = []

    override func tearDown() async throws {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
    }

    private func probe() -> ProbeLog {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("capture-writer-host-\(UUID().uuidString)",
                                                                               isDirectory: true)
        folders.append(url)
        return ProbeLog(directory: url)
    }

    private func make(_ store: StandInStore, log: ProbeLog? = nil) -> CaptureCalendarWriter {
        let zone = self.zone
        return CaptureCalendarWriter(events: store, log: log ?? probe(), zone: { zone },
                                     protectedData: { [unowned store] in store.readLock() })
    }

    private var day: LocalDay { LocalDay(year: 2026, month: 10, day: 31) }
    private var start: Date { day.at(hour: 10, minute: 0, in: zone) }
    private var end: Date { day.at(hour: 18, minute: 0, in: zone) }
    private var dueAt: Date { day.at(hour: 9, minute: 0, in: zone) }

    /// A timed event as C3 plans it: 1 hour before.
    private func eventPlan() -> CaptureWritePlan {
        CaptureWritePlan(want: .calendar, title: "Northbridge Hackathon", place: "Shoreditch Town Hall",
                         notes: "Added by Aster from a photo, Sat 24 Oct 14:02.", day: day, allDay: false, start: start,
                         end: end, alarm: .relative(-3_600))
    }

    /// A date-only reminder as C3 plans it: due 09:00, alarm at the due time.
    private func reminderPlan() -> CaptureWritePlan {
        CaptureWritePlan(want: .reminder, title: "Return the library books", place: nil,
                         notes: "Added by Aster from a photo, Sat 24 Oct 14:02.", day: day, allDay: true, alarm: .absolute(dueAt),
                         due: CaptureDue(day: day, minutes: 540, instant: dueAt))
    }

    // MARK: - Critique M11: the lock, the save, the look-up

    /// The phone locked when the write began: a save that throws, or that full access cannot find again, is the "Adds
    /// when you unlock" deferral (the latter carries the identifier the save returned); one that is found went in. Protected
    /// data is read before the save, every time.
    func testALockedPhonesFailedSaveIsTheUnlockDeferral() async {
        let store = StandInStore()
        store.unlocked = false
        store.saveError = StandInError()
        let writer = make(store)
        let thrown = await writer.write(eventPlan())
        XCTAssertEqual(thrown, .deferred(identifier: nil), "a locked save that throws")
        XCTAssertEqual(store.steps, ["unlocked?", "save"], "the lock is read before the save")

        store.saveError = nil
        store.identifiers = ["ek-2"]
        store.findable = false
        store.clearSteps()
        let lost = await writer.write(eventPlan())
        XCTAssertEqual(lost, .deferred(identifier: "ek-2"), "saved but not found again, locked")
        XCTAssertEqual(store.steps, ["unlocked?", "save", "find ek-2"])

        store.identifiers = ["ek-3"]
        store.findable = true
        store.clearSteps()
        let found = await writer.write(eventPlan())
        XCTAssertEqual(found, .written(CaptureWriteRef(want: .calendar, identifier: "ek-3", verified: true)))
        XCTAssertEqual(store.steps, ["unlocked?", "save", "find ek-3"])

        // The same failures with the phone unlocked are failures, with their codes.
        store.unlocked = true
        store.saveError = StandInError()
        let unlockedThrow = await writer.write(eventPlan())
        XCTAssertEqual(unlockedThrow, .failed(code: "save_failed"))
        store.saveError = nil
        store.identifiers = ["ek-4"]
        store.findable = false
        let unlockedLost = await writer.write(eventPlan())
        XCTAssertEqual(unlockedLost, .failed(code: "not_found"))
    }

    /// Full access: the save counts once it is found by its identifier. Write-only access cannot read it back, so the item
    /// is never looked up and its returned identifier counts, unverified. A reminder needs full access; a calendar add with
    /// no access, no dates or no default calendar saves nothing.
    func testAnUnlockedSaveIsFoundByItsIdentifierOnlyWithFullAccess() async {
        let store = StandInStore()
        let writer = make(store)
        let full = await writer.write(eventPlan())
        XCTAssertEqual(full, .written(CaptureWriteRef(want: .calendar, identifier: "ek-1", verified: true)))
        XCTAssertEqual(store.steps, ["unlocked?", "save", "find ek-1"])

        store.statuses[.calendar] = .writeOnly
        store.identifiers = ["ek-5"]
        store.clearSteps()
        let writeOnly = await writer.write(eventPlan())
        XCTAssertEqual(writeOnly, .written(CaptureWriteRef(want: .calendar, identifier: "ek-5", verified: false)))
        XCTAssertEqual(store.steps, ["unlocked?", "save"], "write-only access never looks it up")

        store.statuses[.reminder] = .writeOnly
        store.clearSteps()
        let reminderWriteOnly = await writer.write(reminderPlan())
        XCTAssertEqual(reminderWriteOnly, .notAllowed(.writeOnly))
        store.statuses[.calendar] = .denied
        let denied = await writer.write(eventPlan())
        XCTAssertEqual(denied, .notAllowed(.denied))
        store.statuses[.calendar] = .notDetermined
        let undetermined = await writer.write(eventPlan())
        XCTAssertEqual(undetermined, .notAllowed(.undetermined))
        XCTAssertEqual(store.steps, [], "nothing read or saved without the access")

        store.statuses[.calendar] = .fullAccess
        var undated = eventPlan()
        undated.end = nil
        let noDates = await writer.write(undated)
        XCTAssertEqual(noDates, .failed(code: "no_dates"))
        store.hasDefault = false
        store.statuses[.reminder] = .fullAccess
        let noCalendar = await writer.write(eventPlan())
        XCTAssertEqual(noCalendar, .failed(code: "no_calendar"))
        let noList = await writer.write(reminderPlan())
        XCTAssertEqual(noList, .failed(code: "no_list"))
        XCTAssertEqual(store.steps, ["unlocked?", "unlocked?"], "no default calendar or list: nothing saved")

        store.hasDefault = true
        store.identifiers = [nil]
        store.clearSteps()
        let noIdentifier = await writer.write(eventPlan())
        XCTAssertEqual(noIdentifier, .failed(code: "no_identifier"))
        XCTAssertEqual(store.steps, ["unlocked?", "save"], "nothing to look up")
        XCTAssertEqual(store.saved.count, 3)
    }

    /// The item saved is C3's plan as it is: the default calendar (list), the title, the place, the notes, the times or
    /// the due date in the phone's zone, and the one alarm.
    func testTheSavedItemIsThePlanAsItIs() async throws {
        let store = StandInStore()
        store.identifiers = ["ek-6", "ek-7"]
        let writer = make(store)
        _ = await writer.write(eventPlan())
        let event = try XCTUnwrap(store.saved.first as? EKEvent)
        XCTAssertTrue(event.calendar === store.calendar)
        XCTAssertEqual(event.title, "Northbridge Hackathon")
        XCTAssertEqual(event.location, "Shoreditch Town Hall")
        XCTAssertEqual(event.notes, "Added by Aster from a photo, Sat 24 Oct 14:02.")
        XCTAssertFalse(event.isAllDay)
        XCTAssertEqual(event.startDate, start)
        XCTAssertEqual(event.endDate, end)
        XCTAssertEqual(event.alarms?.map(\.relativeOffset), [-3_600])

        _ = await writer.write(reminderPlan())
        let reminder = try XCTUnwrap(store.saved.last as? EKReminder)
        XCTAssertTrue(reminder.calendar === store.list)
        XCTAssertEqual(reminder.title, "Return the library books")
        XCTAssertNil(reminder.location)
        XCTAssertEqual(reminder.notes, "Added by Aster from a photo, Sat 24 Oct 14:02.")
        let due = try XCTUnwrap(reminder.dueDateComponents)
        XCTAssertEqual([due.year, due.month, due.day, due.hour, due.minute], [2026, 10, 31, 9, 0])
        XCTAssertEqual(due.timeZone, zone)
        XCTAssertEqual(reminder.alarms?.compactMap(\.absoluteDate), [dueAt])
    }

    // MARK: - Undo (critique M11)

    /// Undo removes the object the save kept, first, with any access (write-only access cannot fetch it back by its
    /// identifier); with nothing kept (a relaunch) full access fetches it, and write-only access cannot. When it cannot be
    /// removed, the line says where he can: "Remove it in Calendar", "Remove it in Reminders".
    func testUndoRemovesTheKeptObjectFirst() async throws {
        let store = StandInStore()
        store.identifiers = ["ek-8", "ek-9"]
        let writer = make(store)
        _ = await writer.write(eventPlan())
        store.clearSteps()
        let undoFull = await writer.remove(CaptureWriteRef(want: .calendar, identifier: "ek-8", verified: true))
        XCTAssertEqual(undoFull, .removed)
        XCTAssertEqual(store.steps, ["remove"], "the kept object, not a look-up")
        XCTAssertTrue(store.removed.last === store.saved.first)

        store.statuses[.calendar] = .writeOnly
        _ = await writer.write(eventPlan())
        store.clearSteps()
        let undoWriteOnly = await writer.remove(CaptureWriteRef(want: .calendar, identifier: "ek-9", verified: false))
        XCTAssertEqual(undoWriteOnly, .removed)
        XCTAssertEqual(store.steps, ["remove"])
        XCTAssertTrue(store.removed.last === store.saved.last)

        // Nothing kept (a new writer after a relaunch): full access fetches it by its identifier; write-only cannot.
        let relaunched = make(store)
        let other = EKEvent(eventStore: store.store)
        store.byId["ek-10"] = other
        store.statuses[.calendar] = .fullAccess
        store.clearSteps()
        let fetched = await relaunched.remove(CaptureWriteRef(want: .calendar, identifier: "ek-10", verified: true))
        XCTAssertEqual(fetched, .removed)
        XCTAssertEqual(store.steps, ["find ek-10", "remove"])
        XCTAssertTrue(store.removed.last === other)
        store.statuses[.calendar] = .writeOnly
        store.clearSteps()
        let unreachable = await relaunched.remove(CaptureWriteRef(want: .calendar, identifier: "ek-11", verified: false))
        XCTAssertEqual(unreachable, .failed(line: "Remove it in Calendar"))
        XCTAssertEqual(store.steps, [], "write-only access never looks it up")
        store.statuses[.reminder] = .fullAccess
        let missing = await relaunched.remove(CaptureWriteRef(want: .reminder, identifier: "ek-12", verified: true))
        XCTAssertEqual(missing, .failed(line: "Remove it in Reminders"))

        // The remove itself fails: the same line, and the object stays kept for another try.
        store.statuses[.calendar] = .writeOnly
        store.identifiers = ["ek-13"]
        _ = await writer.write(eventPlan())
        store.removeError = StandInError()
        let refused = await writer.remove(CaptureWriteRef(want: .calendar, identifier: "ek-13", verified: false))
        XCTAssertEqual(refused, .failed(line: "Remove it in Calendar"))
        store.removeError = nil
        store.clearSteps()
        let retried = await writer.remove(CaptureWriteRef(want: .calendar, identifier: "ek-13", verified: false))
        XCTAssertEqual(retried, .removed)
        XCTAssertEqual(store.steps, ["remove"])
    }

    // MARK: - Logs and the card's target

    /// `capture_write` and `capture_remove` carry codes only: never a title, a place, a note, a date or an identifier.
    /// The card's "Calendar · Home" row reads the default calendar's name and the writable count, with full access only.
    func testTheLogsCarryCodesOnlyAndTheTargetNeedsFullAccess() async {
        let store = StandInStore()
        store.identifiers = ["ek-14", "ek-15"]
        let log = probe()
        let writer = make(store, log: log)
        _ = await writer.write(eventPlan())
        _ = await writer.write(reminderPlan())
        _ = await writer.remove(CaptureWriteRef(want: .calendar, identifier: "ek-14", verified: true))
        let lines = log.tail(limit: 1000).filter { ["capture_write", "capture_remove"].contains($0.ev) }
        XCTAssertEqual(lines.map(\.ev), ["capture_write", "capture_write", "capture_remove"])
        for line in lines {
            let text = String(describing: line.data)
            for word in ["Northbridge", "Hackathon", "Shoreditch", "library", "Added by Aster", "2026-10-31", "31 Oct", "ek-1"] {
                XCTAssertFalse(text.contains(word), "\(word) in \(line.ev): \(text)")
            }
        }
        XCTAssertEqual(writer.target(.calendar), CaptureTarget(name: "Home", writable: 2))
        XCTAssertEqual(writer.target(.reminder), CaptureTarget(name: "Reminders", writable: 1))
        store.statuses[.calendar] = .writeOnly
        XCTAssertNil(writer.target(.calendar), "write-only access cannot read the calendar's name")
    }

    /// Design §7's `capture_write`: `target` (calendar or reminder), `ok`, `code`, `alarm` (an offset code) and `ms`, with
    /// critique M11's `access`, `all_day` and `unlocked` beside them (`unlocked` once the lock was read). §7's `count` is
    /// the capture run's (C8): the writer logs one line per item.
    func testCaptureWriteLogsTheDesignsFields() async throws {
        let store = StandInStore()
        store.identifiers = ["ek-16", "ek-17"]
        let log = probe()
        let writer = make(store, log: log)
        _ = await writer.write(eventPlan())
        _ = await writer.write(reminderPlan())
        store.statuses[.calendar] = .denied
        _ = await writer.write(eventPlan())
        let lines = log.tail(limit: 1000).filter { $0.ev == "capture_write" }.map(\.data)
        XCTAssertEqual(lines.count, 3)
        let event = try XCTUnwrap(lines.first)
        XCTAssertEqual(Set(event.keys), ["target", "ok", "code", "alarm", "ms", "access", "all_day", "unlocked"])
        XCTAssertEqual(event["target"], .string("calendar"))
        XCTAssertEqual(event["ok"], .bool(true))
        XCTAssertEqual(event["code"], .string("written"))
        XCTAssertEqual(event["alarm"], .string("hour_before"))
        XCTAssertEqual(event["access"], .string("full"))
        XCTAssertEqual(event["all_day"], .bool(false))
        XCTAssertEqual(event["unlocked"], .bool(true))
        guard case .double(let ms)? = event["ms"] else { return XCTFail("ms: \(String(describing: event["ms"]))") }
        XCTAssertGreaterThanOrEqual(ms, 0)
        let reminder = try XCTUnwrap(lines.dropFirst().first)
        XCTAssertEqual(reminder["target"], .string("reminder"))
        XCTAssertEqual(reminder["ok"], .bool(true))
        XCTAssertEqual(reminder["alarm"], .string("absolute"))
        let refused = try XCTUnwrap(lines.last)
        XCTAssertEqual(Set(refused.keys), ["target", "ok", "code", "alarm", "ms", "access", "all_day"], "no lock read")
        XCTAssertEqual(refused["ok"], .bool(false))
        XCTAssertEqual(refused["code"], .string("not_allowed_denied"))
        XCTAssertEqual(refused["access"], .string("denied"))
    }

    /// Critique M11 (C8): at the unlock, a deferred write's earlier save is looked up first by the identifier it returned, so
    /// an item that went in while the phone was locked (the save gave an identifier, the locked look-up found nothing) is
    /// never written twice. Only full access can read it back: under write-only access, or with no identifier, nothing is
    /// found and the unlock writes it.
    func testADeferredSaveIsFoundAgainByItsIdentifierAtTheUnlock() async {
        let store = StandInStore()
        store.unlocked = false
        store.findable = false
        let writer = make(store)
        let deferred = await writer.write(eventPlan())
        XCTAssertEqual(deferred, .deferred(identifier: "ek-1"), "precondition: saved, not found while locked")
        // Unlocked: EventKit has it after all.
        store.unlocked = true
        store.byId["ek-1"] = store.saved.first
        store.clearSteps()
        XCTAssertEqual(writer.find(.calendar, identifier: "ek-1"), CaptureWriteRef(want: .calendar, identifier: "ek-1", verified: true))
        XCTAssertEqual(store.steps, ["find ek-1"], "a look-up only: nothing saved again")
        XCTAssertNil(writer.find(.calendar, identifier: "ek-9"), "not there")
        XCTAssertNil(writer.find(.calendar, identifier: ""), "no identifier")
        store.statuses[.calendar] = .writeOnly
        store.clearSteps()
        XCTAssertNil(writer.find(.calendar, identifier: "ek-1"), "write-only access cannot read it back")
        XCTAssertEqual(store.steps, [], "nor tries to")
    }
}
