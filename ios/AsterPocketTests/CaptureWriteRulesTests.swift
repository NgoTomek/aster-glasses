// Wave 2 capture C7 (docs/wave2/capture-design.md §1.3 and §2.8 with its Critique M11; the build plan's C7): what an EventKit
// write and its Undo come to. Hostless: CaptureWriteRules (App/Logic) is pure; App/CaptureCalendarWriter.swift asks iOS
// and acts on these decisions, and no test reaches EventKit (C8's host tests inject a fake writer). Synthetic identifiers
// only. Nothing here is proven on the phone (probes P-C8, P-C14).

import XCTest

final class CaptureWriteRulesTests: XCTestCase {
    private typealias R = CaptureWriteRules

    /// Design §2.8: a calendar add needs full or write-only access, a reminder full access (Reminders has no write-only
    /// level); only full access can read an item back.
    func testWhichAccessWrites() {
        XCTAssertTrue(R.mayWrite(.calendar, access: .full))
        XCTAssertTrue(R.mayWrite(.calendar, access: .writeOnly))
        XCTAssertTrue(R.mayWrite(.reminder, access: .full))
        XCTAssertFalse(R.mayWrite(.reminder, access: .writeOnly))
        for access in [CalendarAccess.undetermined, .denied, .restricted] {
            XCTAssertFalse(R.mayWrite(.calendar, access: access), access.rawValue)
            XCTAssertFalse(R.mayWrite(.reminder, access: access), access.rawValue)
        }
        XCTAssertEqual([CalendarAccess.full, .writeOnly, .undetermined, .denied, .restricted].filter(R.canVerify), [.full])
    }

    /// Critique M11 with the phone unlocked: a save counts once it is found again by its identifier; write-only access
    /// cannot read it back, so its returned identifier counts, unverified. Anything else is a failure with a code.
    func testAnUnlockedSaveCountsOnceItIsFoundByItsIdentifier() {
        func outcome(_ save: CaptureSaveResult, _ verify: CaptureVerify, _ want: CaptureWant = .calendar) -> CaptureWriteOutcome {
            R.outcome(want: want, protectedData: true, save: save, verify: verify)
        }
        XCTAssertEqual(outcome(.saved(identifier: "ek-1"), .found),
                       .written(CaptureWriteRef(want: .calendar, identifier: "ek-1", verified: true)))
        XCTAssertEqual(outcome(.saved(identifier: "ek-2"), .found, .reminder),
                       .written(CaptureWriteRef(want: .reminder, identifier: "ek-2", verified: true)))
        XCTAssertEqual(outcome(.saved(identifier: "ek-3"), .notAllowed),
                       .written(CaptureWriteRef(want: .calendar, identifier: "ek-3", verified: false)), "write-only")
        XCTAssertEqual(outcome(.saved(identifier: "ek-4"), .notFound), .failed(code: "not_found"))
        XCTAssertEqual(outcome(.saved(identifier: nil), .found), .failed(code: "no_identifier"))
        XCTAssertEqual(outcome(.saved(identifier: ""), .notAllowed), .failed(code: "no_identifier"))
        XCTAssertEqual(outcome(.failed(code: "save_failed"), .notAllowed), .failed(code: "save_failed"))
        XCTAssertEqual(outcome(.failed(code: "no_calendar"), .notAllowed), .failed(code: "no_calendar"))
    }

    /// Critique M11 with the phone locked: a save that throws, returns no identifier or cannot be found is the "Adds when
    /// you unlock" deferral (his pinch stays the consent), carrying the identifier the save returned, if any, so the write
    /// at the unlock can look for it first. A locked save that is found (or write-only and returned) went in.
    func testALockedPhonesFailureIsTheUnlockDeferral() {
        func outcome(_ save: CaptureSaveResult, _ verify: CaptureVerify) -> CaptureWriteOutcome {
            R.outcome(want: .calendar, protectedData: false, save: save, verify: verify)
        }
        XCTAssertEqual(outcome(.failed(code: "save_failed"), .notAllowed), .deferred(identifier: nil))
        XCTAssertEqual(outcome(.failed(code: "no_calendar"), .notAllowed), .deferred(identifier: nil))
        XCTAssertEqual(outcome(.saved(identifier: nil), .notAllowed), .deferred(identifier: nil))
        XCTAssertEqual(outcome(.saved(identifier: "ek-5"), .notFound), .deferred(identifier: "ek-5"))
        XCTAssertEqual(outcome(.saved(identifier: "ek-6"), .found),
                       .written(CaptureWriteRef(want: .calendar, identifier: "ek-6", verified: true)))
        XCTAssertEqual(outcome(.saved(identifier: "ek-7"), .notAllowed),
                       .written(CaptureWriteRef(want: .calendar, identifier: "ek-7", verified: false)))
    }

    /// The `capture_write` codes: what happened, never what was written (no title, place, time or identifier).
    func testOutcomeCodesCarryNoContent() {
        XCTAssertEqual(CaptureWriteOutcome.written(CaptureWriteRef(want: .calendar, identifier: "ek-8", verified: true)).code, "written")
        XCTAssertEqual(CaptureWriteOutcome.written(CaptureWriteRef(want: .calendar, identifier: "ek-9", verified: false)).code,
                       "written_unverified")
        XCTAssertEqual(CaptureWriteOutcome.deferred(identifier: "ek-10").code, "locked_deferred")
        XCTAssertEqual(CaptureWriteOutcome.notAllowed(.denied).code, "not_allowed_denied")
        XCTAssertEqual(CaptureWriteOutcome.notAllowed(.writeOnly).code, "not_allowed_write_only")
        XCTAssertEqual(CaptureWriteOutcome.failed(code: "save_failed").code, "save_failed")
    }

    /// Design §7: `capture_write.alarm` is an offset code, never the moment: C3's relative alarms by the alert they come
    /// from (at the time, 1 hour before, 1 day before), any other offset in whole minutes, "absolute" for an alarm at a
    /// moment (a deadline's 09:00 the day before, a reminder's due time), "none" for no alarm.
    func testAlarmCodes() {
        XCTAssertEqual(R.alarmCode(nil), "none")
        XCTAssertEqual(R.alarmCode(.relative(0)), "at_time")
        XCTAssertEqual(R.alarmCode(.relative(-3_600)), "hour_before")
        XCTAssertEqual(R.alarmCode(.relative(-86_400)), "day_before")
        XCTAssertEqual(R.alarmCode(.relative(-1_800)), "rel_-30m")
        XCTAssertEqual(R.alarmCode(.absolute(Date(timeIntervalSince1970: 1_793_000_000))), "absolute")
        for alert in CaptureAlert.allCases {
            guard let offset = alert.offset else { continue }
            XCTAssertFalse(R.alarmCode(.relative(offset)).hasPrefix("rel_"), alert.rawValue)
        }
        for offset in CaptureWritePlan.lateAlarmOffsets { XCTAssertFalse(R.alarmCode(.relative(offset)).hasPrefix("rel_")) }
    }

    /// Undo that cannot remove what it added says where to remove it (critique M11).
    func testAnUndoThatFailsSaysWhereToRemoveIt() {
        XCTAssertEqual(R.removeFailedLine(.calendar), "Remove it in Calendar")
        XCTAssertEqual(R.removeFailedLine(.reminder), "Remove it in Reminders")
        XCTAssertEqual(CaptureRemoveOutcome.failed(line: R.removeFailedLine(.calendar)), .failed(line: "Remove it in Calendar"))
    }

    /// W2 capture C10 (founder decision CAP-5's default): Aster coming to the front with Add from camera on asks for Reminders
    /// once: only while it was never asked (never again after a No, as iOS itself asks only then), never while an ask is
    /// still on its way (two activations in a row), and never with Add from camera off.
    func testRemindersAreAskedAtActivationOnlyWhileOnAndNeverAsked() {
        XCTAssertTrue(CaptureReminderAsk.shouldAsk(captureOn: true, access: .undetermined, asking: false))
        XCTAssertFalse(CaptureReminderAsk.shouldAsk(captureOn: false, access: .undetermined, asking: false), "off: never")
        XCTAssertFalse(CaptureReminderAsk.shouldAsk(captureOn: true, access: .undetermined, asking: true), "one ask at a time")
        for access in [CalendarAccess.full, .writeOnly, .denied, .restricted] {
            XCTAssertFalse(CaptureReminderAsk.shouldAsk(captureOn: true, access: access, asking: false), access.rawValue)
        }
    }
}
