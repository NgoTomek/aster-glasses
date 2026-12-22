// App entry point. Owner: P5 (G4 before the lens experience).
// Configures the Meta DAT SDK once at launch, creates the single AppModel EAGERLY and starts
// its pumps in `init`, so an App Intent that launches the app in the background (Action
// Button, Siri, Live Activity) finds `AsterIntentBridge.handler` set before any scene exists
// (LENS_EXPERIENCE.md §6.4, D3). Routes asterpocket:// URLs and reports scene-phase changes
// (logged only; nothing is torn down in the background). Background behaviour is [HW H10].
// Patch M5 P1: starts the share inbox (`AppModel+Inbox`) and drains it on `scenePhase == .active`.
// W2 capture C9: `asterpocket://capture` ("Finish adding") goes to AppModel.captureOpenedFromNotice, after the camera's
// allow URL and before handleOpenURL.

import SwiftUI

@main
struct AsterPocketApp: App {
    @StateObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        GlassesSession.configureSDK()
        let model = AppModel()
        model.onLaunch()
        // Patch M4 P5: the camera notice (notification delegate set before any scene, for a cold-launch tap).
        CameraNoticeController.shared.attach(model)
        // Patch M5 P1 (memory-import-m5 SPEC §3.1): share inbox key, Darwin observer and the launch drain.
        model.startInbox()
        _model = StateObject(wrappedValue: model)
    }

    var body: some Scene {
        WindowGroup {
            ContentView(setup: model.setup)
                .environmentObject(model)
                .onOpenURL { url in
                    // Patch M4 P5 (visuals-m4 SPEC §8.3): the camera notice / Live Activity "Allow camera" URL brings
                    // Aster forward; Meta AI is asked once when Aster is active and the phone unlocked. It is not a
                    // Meta AI callback, so it never reaches the DAT handler.
                    if CameraNotice.isAllowCameraURL(url) {
                        CameraNoticeController.shared.urlOpened(source: "url")
                        return
                    }
                    // W2 capture C9: the capture notice's URL is never a Meta AI callback either.
                    if CaptureNotice.isCaptureURL(url) {
                        model.captureOpenedFromNotice(source: "url")
                        return
                    }
                    Task { await model.handleOpenURL(url) }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            model.sceneDidChange(Self.name(of: phase))
            // Patch M5 P1: a suspended app gets no Darwin notification; coming forward drains the share inbox.
            if phase == .active { Task { await model.inboxDrain.drain(reason: .active) } }
        }
    }

    private static func name(of phase: ScenePhase) -> String {
        switch phase {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }
}
