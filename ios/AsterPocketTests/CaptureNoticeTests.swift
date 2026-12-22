// Wave 2 capture C7 (docs/wave2/capture-design.md §2.8-§2.9; founder decision CAP-3; the build plan's C7, moved here from
// C9): the one phone notice a capture posts, when Calendar or Reminders access is needed and Aster cannot ask. Hostless:
// CaptureNotice (App/Logic) is pure. Its URL is asterpocket://capture, never the camera notice's asterpocket://allow-camera,
// and its words are generic (the Lock Screen shows them): never a title, a date, a time or a place. Synthetic values only.

import XCTest

final class CaptureNoticeTests: XCTestCase {
    func testRecognisesTheCaptureURLAndNeverTheAllowCameraURL() throws {
        XCTAssertEqual(CaptureNotice.urlString, "asterpocket://capture")
        let capture = try XCTUnwrap(URL(string: CaptureNotice.urlString))
        XCTAssertTrue(CaptureNotice.isCaptureURL(capture))
        XCTAssertTrue(CaptureNotice.isCaptureURL(try XCTUnwrap(URL(string: "AsterPocket://Capture"))), "scheme and host ignore case")
        // The camera notice's URL is never a capture's, and the camera notice never takes the capture's.
        let allowCamera = try XCTUnwrap(URL(string: CameraNotice.urlString))
        XCTAssertFalse(CaptureNotice.isCaptureURL(allowCamera))
        XCTAssertTrue(CameraNotice.isAllowCameraURL(allowCamera))
        XCTAssertFalse(CameraNotice.isAllowCameraURL(capture))
        for other in ["asterpocket://talk", "asterpocket://jobs/j_1", "asterpocket://captures", "asterpocket://allow-capture",
                      "https://capture", "capture://asterpocket", "asterpocket:capture"] {
            XCTAssertFalse(CaptureNotice.isCaptureURL(try XCTUnwrap(URL(string: other))), other)
        }
    }

    func testTheNoticeIsGenericAndItsIdIsCapturesOwn() {
        // One notice, `capture.permission`: never the camera notice's id or a machine `hands.` one (C9 adds its branch to
        // CameraNoticeController, which routes only those two today).
        XCTAssertEqual(CaptureNotice.idPrefix, "capture.")
        XCTAssertEqual(CaptureNotice.permissionId, "capture.permission")
        XCTAssertTrue(CaptureNotice.isCapture(notificationId: CaptureNotice.permissionId))
        for other in [CameraNotice.notificationId, "leave.k1.leaveNow", "hands.j_1.needsYou", "capture.", "capture", "xcapture.permission"] {
            XCTAssertFalse(CaptureNotice.isCapture(notificationId: other), other)
        }
        XCTAssertFalse(LeaveNotices.isLeave(CaptureNotice.permissionId))
        XCTAssertFalse(CaptureNotice.permissionId.hasPrefix(HandsPresentation.notificationPrefix))
        // The design's words (§2.8: "Finish adding — allow Aster to add to your calendar.").
        XCTAssertEqual(CaptureNotice.title, "Finish adding")
        XCTAssertEqual(CaptureNotice.body(.calendar), "Allow Aster to add to your calendar.")
        XCTAssertEqual(CaptureNotice.body(.reminder), "Allow Aster to add to your reminders.")
        // No title, date, time or place: no digit, no day or month name, nothing of a synthetic capture.
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_GB")
        let names = calendar.monthSymbols + calendar.shortMonthSymbols + calendar.weekdaySymbols + calendar.shortWeekdaySymbols
        for text in [CaptureNotice.title, CaptureNotice.body(.calendar), CaptureNotice.body(.reminder)] {
            XCTAssertNil(text.rangeOfCharacter(from: .decimalDigits), text)
            for word in names + ["Northbridge", "Hackathon", "Shoreditch", "Town Hall", "today", "tomorrow", "tonight", ":", "·"] {
                XCTAssertFalse(text.localizedCaseInsensitiveContains(word), "\(word) in \(text)")
            }
        }
    }
}
