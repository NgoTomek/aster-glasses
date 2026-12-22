// Wave 2 capture C7 (docs/wave2/capture-design.md §2.8 and §2.9; founder decision CAP-3: notifications only when a
// permission is needed, with no event details on the Lock Screen; the build plan's C7): the one phone notice a capture
// posts, when Calendar or Reminders access is needed and Aster cannot ask (in the background, or with the phone locked).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
// - Its words are generic, because the Lock Screen shows them: never a title, a date, a time or a place.
// - Its id is `capture.permission`, its own beside the camera notice's and the machine's `hands.` ones. Today
//   CameraNoticeController's didReceive routes only those two; C9 adds the capture.permission branch. A newer one
//   replaces it.
// - A tap opens `asterpocket://capture`, never the camera notice's `asterpocket://allow-camera`. C9 routes the URL and the
//   tap; until then nothing posts it.
// AppModel+Capture posts it through UNUserNotificationCenter only when notifications are already allowed: it never asks.
// Nothing here is hardware-verified.

import Foundation

enum CaptureNotice {
    static let urlString = "asterpocket://capture"
    /// Every capture notification's id starts with this.
    static let idPrefix = "capture."
    /// The one notice: access is needed before an add.
    static let permissionId = idPrefix + "permission"
    /// Design §2.8: "Finish adding — allow Aster to add to your calendar."
    static let title = "Finish adding"

    static func body(_ want: CaptureWant) -> String {
        want == .reminder ? "Allow Aster to add to your reminders." : "Allow Aster to add to your calendar."
    }

    /// `asterpocket://capture` (any case), never `asterpocket://allow-camera` or another of the app's URLs.
    static func isCaptureURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "asterpocket" && url.host?.lowercased() == "capture"
    }

    /// One of capture's own notifications.
    static func isCapture(notificationId id: String) -> Bool { id.hasPrefix(idPrefix) && id.count > idPrefix.count }
}
