// Live Activity buttons (LENS_EXPERIENCE.md §6.4 path 2, §11.3). Owner: P5.
//
// Compiled into BOTH targets: `LiveActivityIntent.perform()` runs in the APP process,
// where `AsterIntentBridge.handler` is set by AppModel at init (also when iOS launches
// the app in the background for an intent). In the widget process the handler is nil and
// perform is a no-op. Talk counts as `.userTalk` (T1).
// Opening the mic from a locked phone is not hardware-verified [HW H10].

import AppIntents
import Foundation

/// The app-side entry points every intent calls (AppModel conforms; P5).
@MainActor
protocol AsterIntentHandling: AnyObject {
    /// Deliberate Talk. Returns true when the mic is open afterwards.
    func intentTalk(source: TalkSourceName) async -> Bool
    /// Stop Aster talking (Action Button "Stop"), and what it was about to say (an owed reply), as a lens Stop; running work
    /// continues.
    func intentStop() async
    /// Close the mic into PAUSED.
    func intentPause() async
    /// End the conversation.
    func intentEnd() async
    /// True when a Talk now must run with the app in the foreground (D3): a cold start on
    /// iOS 17, or a released audio session on any version until H10 is proven [HW H10].
    func intentTalkNeedsForeground() -> Bool
    /// A Live Activity Talk that cannot run in the background: tell the wearer to open Aster.
    func intentTalkRefusedInBackground()
    /// Build A: stop the voice memo that is recording (the conversation continues).
    func intentStopMemo() async
    /// Patch A2 R4: bring Aster back on the glasses (a deliberate glasses-session create). Never
    /// opens the mic or a call. Returns true when a glasses session is up afterwards.
    func intentResumeOnGlasses() async -> Bool
}

/// Mirrors TalkSource raw values without depending on app-only files.
enum TalkSourceName: String, Sendable {
    case actionButton, siri, shortcut, liveActivity
}

@MainActor
enum AsterIntentBridge {
    static weak var handler: AsterIntentHandling?
}

struct LiveActivityTalkIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Resume"
    static let description = IntentDescription("Turn Aster's glasses mic back on.")
    init() {}
    @MainActor
    func perform() async throws -> some IntentResult {
        guard let handler = AsterIntentBridge.handler else { return .result() }
        // A LiveActivityIntent cannot continue in the foreground: when the start needs it (cold
        // on iOS 17, released audio session [HW H10]) the wearer is told to open Aster instead
        // of a background start that is documented to fail.
        if handler.intentTalkNeedsForeground() {
            handler.intentTalkRefusedInBackground()
            return .result()
        }
        _ = await handler.intentTalk(source: .liveActivity)
        return .result()
    }
}

struct LiveActivityStopIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop"
    static let description = IntentDescription("Stop Aster talking. Running work continues.")
    init() {}
    @MainActor
    func perform() async throws -> some IntentResult {
        await AsterIntentBridge.handler?.intentStop()
        return .result()
    }
}

struct LiveActivityPauseIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause"
    static let description = IntentDescription("Close Aster's mic. Your place is kept.")
    init() {}
    @MainActor
    func perform() async throws -> some IntentResult {
        await AsterIntentBridge.handler?.intentPause()
        return .result()
    }
}

struct LiveActivityEndIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "End"
    static let description = IntentDescription("End the Aster conversation.")
    init() {}
    @MainActor
    func perform() async throws -> some IntentResult {
        await AsterIntentBridge.handler?.intentEnd()
        return .result()
    }
}

/// Build A: the Lock Screen Stop while a voice memo records. Ends the memo only.
struct LiveActivityStopMemoIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop recording"
    static let description = IntentDescription("Stop the voice memo. The conversation continues.")
    init() {}
    @MainActor
    func perform() async throws -> some IntentResult {
        await AsterIntentBridge.handler?.intentStopMemo()
        return .result()
    }
}

/// Patch A2 R4: the Lock Screen "Resume on glasses": re-creates the glasses session (deliberate:
/// skips the automatic budget, never the safety rules). The mic stays as it is.
struct LiveActivityResumeGlassesIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Resume on glasses"
    static let description = IntentDescription("Bring Aster back on your glasses. The mic stays as it is.")
    init() {}
    @MainActor
    func perform() async throws -> some IntentResult {
        _ = await AsterIntentBridge.handler?.intentResumeOnGlasses()
        return .result()
    }
}
