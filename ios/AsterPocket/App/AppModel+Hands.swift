// Wave 2 cloud bridge (docs/wave2/cloud-bridge-design.md §5.5, §5.9, §5.11; crits S10, S17, S19, S20, S27; wave-2 build
// plan step P8c): Aster's machine wired into the app. AppModel.swift gets one-line calls only (inside its existing
// closures and functions); the logic is HandsCoordinator's.
//
// - wireHands() once at init: the event pump, the conversation (lens, memory, readings), the wear readings, the local
//   notifier.
// - handleHandsLensTap(_:frameId:source:) in the lens-event loop after the pairing line: only frames the coordinator put
//   up are consumed, and only their decision buttons (and Retry on a failed job); Stop, Done and the rest go on.
// - The probes (launch, foreground, conversation start; crit S19), the pump (crit S20; the scene phase too: a screen
//   left open in a backgrounded app keeps nobody looking), the settings (crit S27), the
//   conversation's start and end (the re-seed and re-show of crit S10, the ask lines of crit S9), the lens coming back,
//   the phone paired again (a pump stopped by a repair code runs again), and the asterpocket://jobs/<id> route a
//   notification tap opens (crit S17).
// With `flagHands` off (the default) none of it reaches the network: no probe, no pump, no `hands` on the voice call.
// Nothing here has run against aster-api with the lane, the bridge, the phone or the glasses [HW].

import Foundation
import UIKit
import UserNotifications

extension AppModel {
    func wireHands() {
        let pump = HandsEventPump(api: api, store: hands.store, log: log)
        hands.pump = pump
        pump.onChanges = { [weak self] changes in self?.hands.handle(changes) }
        hands.notifier = HandsLocalNotifier(log: log)
        conversation.handsConnect(hands)
        // The conversation's readings plus the wear (design §5.6: doffed or folded means the phone).
        hands.readings = { [weak self] in
            guard let self else { return HandsConversationReadings() }
            var r = self.conversation.handsReadings()
            r.don = self.glasses.wearPolicy.don
            r.hinge = self.glasses.wearPolicy.hinge
            return r
        }
        hands.applySettings(settings.experience)
    }

    /// AppModel's lens-event loop, after the pairing line: a machine frame's decision buttons are the coordinator's.
    func handleHandsLensTap(_ action: LensAction, frameId: String, source: ActionSource) -> Bool {
        hands.handleLensTap(action, frameId: frameId, source: source)
    }

    /// applyConversationSettings: the switch and its options (crit S27: off answers pending OKs "Don't").
    func applyHandsSettings() {
        hands.applySettings(settings.experience)
    }

    /// onLaunch: the lane probe (crit S19) and the pump decision.
    func handsLaunched() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.hands.probe(.launch)
        }
        hands.updatePump()
    }

    /// sceneDidChange("active"): a morning deploy shows without a relaunch (crit S19).
    func handsForeground() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.hands.probe(.foreground)
        }
    }

    /// sceneDidChange (every phase): a Jobs or Machine screen left open counts for the pump only with the app in front
    /// (crit S20; SwiftUI sends no onDisappear when the app goes to the background).
    func handsSceneChanged(_ phase: String) {
        hands.appActive = phase == "active"
    }

    /// voiceStateChanged, cold to live: re-seed and re-show (crit S10), the probe, the pump.
    func handsConversationStarted() {
        hands.conversationStarted()
    }

    /// voiceStateChanged, live to cold: the ask lines are kept for late results (crit S9); deliveries go to the phone.
    func handsConversationEnded() {
        hands.conversationEnded()
    }

    /// The lens availability observer: a pending decision card or the undo window is shown again (design §5.5).
    func handsLensAvailabilityChanged() {
        hands.lensAvailabilityChanged()
    }

    /// publishPairing, the phone paired with Aster: a pump stopped by a repair code ("Pair again") runs again.
    func handsDevicePaired() {
        hands.devicePaired()
    }

    /// handleOpenURL: asterpocket://jobs and asterpocket://jobs/<id> (a hands notification tap) open the Jobs screen.
    func handleHandsURL(_ url: URL) -> Bool {
        hands.openJobs(from: url)
    }
}

/// Local notifications for machine jobs while the lens is away (design §5.9, crit S17): generic words only
/// (HandsPresentation.notification), needs-you time-sensitive with the default sound, done and failed passive and silent.
/// iOS shows them only when the user allowed notifications (asked once, with Aster in front, at a pairing: P9),
/// and a suspended app cannot post them (design §1.6).
@MainActor
final class HandsLocalNotifier: HandsNotifying {
    private let log: ProbeLog

    init(log: ProbeLog) { self.log = log }

    func post(_ content: HandsNotificationContent) {
        let note = UNMutableNotificationContent()
        note.title = content.title
        note.body = content.body
        note.userInfo = ["url": content.url]
        switch content.sound {
        case .standard: note.sound = .default
        case .silent: note.sound = nil
        }
        switch content.level {
        case .timeSensitive: note.interruptionLevel = .timeSensitive
        case .passive: note.interruptionLevel = .passive
        }
        let request = UNNotificationRequest(identifier: content.id, content: note, trigger: nil)
        let log = self.log
        UNUserNotificationCenter.current().add(request) { error in
            guard error != nil else { return }
            Task { @MainActor in log.log("hands_notify", data: ["op": "post_error"]) }
        }
    }

    func withdraw(ids: [String]) {
        guard !ids.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    /// P9 (design §5.9): at a pairing, with Aster in front, iOS asks once; once he has answered (or the camera notice
    /// asked first) nothing more is asked.
    func askPermissionOnce() async {
        let center = UNUserNotificationCenter.current()
        guard UIApplication.shared.applicationState == .active,
              await center.notificationSettings().authorizationStatus == .notDetermined else { return }
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        log.log("hands_notify", data: ["op": "authorization", "granted": .bool(granted)])
    }
}
