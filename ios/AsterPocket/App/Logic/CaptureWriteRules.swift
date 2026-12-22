// Wave 2 capture C7 (docs/wave2/capture-design.md §1.3 and §2.8 with its Critique M11; the build plan's C7): what an EventKit
// write and its Undo come to, as plain decisions. App/CaptureCalendarWriter.swift asks iOS and acts on them; C8's capture
// run reads the outcomes (nothing calls the writer before it).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
// - Access (design §2.8): a calendar add needs full or write-only access, a reminder full access (Reminders has no
//   write-only level). Only full access can read an item back.
// - The write (critique M11): the writer reads protected data first, saves, then looks the item up by its identifier.
//   With full access it must be found; write-only access cannot read it back, so a save that returned an identifier
//   counts, unverified. With the phone locked, a save that throws, returns no identifier or is not found is the "Adds when
//   you unlock" deferral: his pinch stays the consent, C8 writes it at the unlock, and the deferral carries the identifier
//   the save returned, if any, so that write can look for it first. Unlocked, each is a failure with a log code.
// - Unlocked, two of those failures come after EventKit took the save: `no_identifier` (it returned none) and `not_found`
//   (full access could not find it by its identifier). The item may be in his calendar (list), so C8 reads them as "may
//   have been added": it says to check Calendar (Reminders), never a plain "Try again" that could add it twice. Only for
//   `not_found` does the writer keep the saved object (under that identifier); an Undo for it needs the identifier in the
//   outcome, which is C8's call.
// - Undo (critique M11): the writer keeps the saved object (write-only access cannot fetch it by identifier) and removes
//   it; when that fails the line is "Remove it in Calendar" ("Remove it in Reminders").
// The codes carry what happened, never what was written. Every rule here is the design's; none is proven on the phone yet
// (probes P-C8 and P-C14).

import Foundation

/// What a write saved: enough for Undo and the logs (the writer keeps the EventKit object itself).
struct CaptureWriteRef: Equatable, Sendable {
    var want: CaptureWant
    /// EventKit's eventIdentifier (calendar) or calendarItemIdentifier (reminder).
    var identifier: String
    /// Found again by its identifier after the save; false under write-only access, which cannot read it back.
    var verified: Bool
}

/// How the save itself went, before the rule decides.
enum CaptureSaveResult: Equatable, Sendable {
    /// It threw, or could not start (no default calendar or list), with a log code.
    case failed(code: String)
    /// It returned, with the identifier EventKit gave the item (nil or empty: none).
    case saved(identifier: String?)
}

/// The look-up by identifier after the save (critique M11).
enum CaptureVerify: Equatable, Sendable {
    case found, notFound
    /// Write-only access: the item cannot be read back.
    case notAllowed
}

enum CaptureWriteOutcome: Equatable, Sendable {
    case written(CaptureWriteRef)
    /// The phone was locked and the item did not go in: "Adds when you unlock" (critique M11).
    case deferred(identifier: String?)
    case notAllowed(CalendarAccess)
    case failed(code: String)

    /// `capture_write.code`.
    var code: String {
        switch self {
        case .written(let ref): return ref.verified ? "written" : "written_unverified"
        case .deferred: return "locked_deferred"
        case .notAllowed(let access): return "not_allowed_" + access.rawValue
        case .failed(let code): return code
        }
    }
}

enum CaptureRemoveOutcome: Equatable, Sendable {
    case removed
    /// What the lens and the phone say: "Remove it in Calendar", "Remove it in Reminders".
    case failed(line: String)
}

/// W2 capture C10 (founder decision CAP-5's default, design §2.8): Aster coming to the front asks for Reminders once: while
/// Add from camera is on, only while it was never asked (iOS asks only then: never again after a No) and never while an
/// ask is still on its way.
enum CaptureReminderAsk {
    static func shouldAsk(captureOn: Bool, access: CalendarAccess, asking: Bool) -> Bool {
        captureOn && access == .undetermined && !asking
    }
}

enum CaptureWriteRules {
    /// Design §2.8: calendar full or write-only; reminders full.
    static func mayWrite(_ want: CaptureWant, access: CalendarAccess) -> Bool {
        switch want {
        case .calendar: return access == .full || access == .writeOnly
        case .reminder: return access == .full
        }
    }

    /// Reading an item back (even one Aster wrote) needs full access.
    static func canVerify(_ access: CalendarAccess) -> Bool { access == .full }

    /// Critique M11. `protectedData`: the phone was unlocked when the write began.
    static func outcome(want: CaptureWant, protectedData: Bool, save: CaptureSaveResult, verify: CaptureVerify) -> CaptureWriteOutcome {
        switch save {
        case .failed(let code):
            return protectedData ? .failed(code: code) : .deferred(identifier: nil)
        case .saved(let identifier):
            guard let id = identifier, !id.isEmpty else {
                return protectedData ? .failed(code: "no_identifier") : .deferred(identifier: nil)
            }
            switch verify {
            case .found: return .written(CaptureWriteRef(want: want, identifier: id, verified: true))
            case .notAllowed: return .written(CaptureWriteRef(want: want, identifier: id, verified: false))
            case .notFound: return protectedData ? .failed(code: "not_found") : .deferred(identifier: id)
            }
        }
    }

    /// Undo could not remove it: where he can.
    static func removeFailedLine(_ want: CaptureWant) -> String {
        want == .reminder ? "Remove it in Reminders" : "Remove it in Calendar"
    }

    /// `capture_write.alarm` (design §7: an offset code, never the moment): "none"; a relative alarm by the alert it comes
    /// from ("at_time", "hour_before", "day_before"), any other offset in whole minutes ("rel_-30m"); "absolute" for one at a
    /// moment (a deadline's 09:00 the day before, a reminder's due time).
    static func alarmCode(_ alarm: CaptureAlarm?) -> String {
        switch alarm {
        case nil: return "none"
        case .absolute?: return "absolute"
        case .relative(let offset)?:
            switch offset {
            case 0: return "at_time"
            case -3_600: return "hour_before"
            case -86_400: return "day_before"
            default: return "rel_\(Int((offset / 60).rounded()))m"
            }
        }
    }
}
