// App Intents: Talk / Stop / Pause for the Action Button, Siri and Shortcuts
// (LENS_EXPERIENCE.md §6.4 path 1). Owner: U. Glasses only: "Talk to Aster" starts the
// conversation on the glasses' audio ("Start on glasses"); it never uses the phone's mic. App target only. iPhones without an Action
// Button can bind Back Tap (Settings › Accessibility › Touch › Back Tap) to the
// "Talk to Aster" shortcut; the setup screen says so.
//
// Cold-start strategy (decision D3; the deployment target stays iOS 17.2):
// - WARM (a voice session is alive, mic closed, audio session still held): Talk re-enables
//   capture from the background. No foreground hop.
// - WARM but RELEASED (the audio session was given back to the wearer's music while the app
//   was in the foreground): retaking it from the background is the same non-mixable record
//   activation that is documented to fail, so it also continues in the foreground on every
//   version until H10 is proven [HW H10].
// - COLD from the foreground: ordinary start.
// - COLD from the background on iOS 17: the intent asks iOS to continue in the foreground
//   (`ForegroundContinuableIntent.requestToContinueInForeground`), because activating a
//   non-mixable record session from the background is documented to fail.
// - COLD from the background on iOS 18+: TalkToAsterIntent is also an `AudioRecordingIntent`.
//   iOS requires a running Live Activity for that, so the handler starts the Live Activity
//   first, then opens the session in the background.
// None of these paths has been tried on a locked phone [HW H10]. If H10 shows the iOS 18
// background path fails, the foreground hop is used on every version.

import AppIntents
import Foundation

struct TalkToAsterIntent: AppIntent, ForegroundContinuableIntent {
    static let title: LocalizedStringResource = "Talk to Aster"
    static let description = IntentDescription("Starts a conversation on your glasses. Nothing is heard before this.")
    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let handler = AsterIntentBridge.handler else { return .result() }
        // Cold on iOS 17, or a released audio session on any version [HW H10]: continue in the
        // foreground. The start is awaited inside `perform` (no fire-and-forget).
        if handler.intentTalkNeedsForeground() {
            try await requestToContinueInForeground("Open Aster to start on your glasses?")
        }
        _ = await handler.intentTalk(source: .actionButton)
        return .result()
    }
}

/// iOS 18+: background recording start is allowed for an AudioRecordingIntent while a Live
/// Activity runs (the handler starts one before opening the mic) [HW H10].
@available(iOS 18.0, *)
extension TalkToAsterIntent: AudioRecordingIntent {}

struct StopAsterIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Aster talking"
    static let description = IntentDescription("Stops Aster's current answer. Running work continues.")
    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        await AsterIntentBridge.handler?.intentStop()
        return .result()
    }
}

struct PauseAsterIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause Aster"
    static let description = IntentDescription("Closes Aster's glasses mic. Your place is kept.")
    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        await AsterIntentBridge.handler?.intentPause()
        return .result()
    }
}

/// Patch A2 R4: "Resume on glasses" for Shortcuts and the Action Button. Re-creates the glasses
/// session only (deliberate; skips the automatic budget, never the safety rules). It never opens
/// the mic or a call.
struct ResumeOnGlassesIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume Aster on glasses"
    static let description = IntentDescription("Brings Aster back on your glasses' display. The mic stays as it is.")
    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = await AsterIntentBridge.handler?.intentResumeOnGlasses()
        return .result()
    }
}

struct AsterShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: TalkToAsterIntent(), phrases: ["Talk to \(.applicationName)", "Ask \(.applicationName)"],
                    shortTitle: "Start on glasses", systemImageName: "waveform")
        AppShortcut(intent: StopAsterIntent(), phrases: ["Stop \(.applicationName)"],
                    shortTitle: "Stop", systemImageName: "stop.circle")
        AppShortcut(intent: PauseAsterIntent(), phrases: ["Pause \(.applicationName)"],
                    shortTitle: "Pause", systemImageName: "pause.circle")
        AppShortcut(intent: ResumeOnGlassesIntent(), phrases: ["Resume \(.applicationName) on glasses"],
                    shortTitle: "Resume on glasses", systemImageName: "eyeglasses")
    }

    static var shortcutTileColor: ShortcutTileColor { .grayGreen }
}
