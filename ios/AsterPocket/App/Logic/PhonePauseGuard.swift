// Patch M4 wear fix (runN5: the mic closed too often): every phone-side mic pause names its exact trigger in
// `conv_pause {trigger}`, and a phone "Pause mic" tap that lands right after the same button started or resumed
// the conversation (the primary button turns from Start / Resume into Pause mic under the finger) is ignored as a
// double tap (`phone_pause_ignored`). Pure; no UI.

import Foundation

/// Where a phone-side pause came from (logged as `conv_pause.trigger`).
enum PhonePauseTrigger: String, Sendable, CaseIterable {
    /// Home: the primary "Pause mic" button.
    case homePrimary = "home_primary"
    /// Home: the "until I pause" reminder line's Pause.
    case homeReminder = "home_reminder"
    /// Setup › Try it out: the Pause button.
    case tryItOut = "try_it_out"
    /// Setup voice test heard Aster answer (automatic, setup attempt only).
    case setupVoiceTest = "setup_voice_test"
    /// Setup stop test measured (automatic, setup attempt only).
    case setupStopTest = "setup_stop_test"
    /// Setup stop test could not measure (automatic, setup attempt only).
    case setupStopUnmeasured = "setup_stop_unmeasured"
    /// The camera permission flow parks the mic while Meta AI asks (automatic, after "what am I looking at").
    case cameraPermission = "camera_permission"

    /// A tap on a button that was "Start on glasses" / "Resume" a moment ago.
    var isMorphingButtonTap: Bool { self == .homePrimary || self == .tryItOut }
}

enum PhonePauseGuard {
    /// A phone Pause tap this soon after the phone's own Talk tap is the second half of a double tap.
    static let doubleTapWindow: Double = 1.5

    /// True when the pause must be ignored (`sinceTalkTap` = seconds since the last phone Talk tap; nil = none).
    static func ignore(_ trigger: PhonePauseTrigger, sinceTalkTap: Double?) -> Bool {
        guard trigger.isMorphingButtonTap, let since = sinceTalkTap else { return false }
        return since >= 0 && since < doubleTapWindow
    }
}
