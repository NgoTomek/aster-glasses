// CameraNoticeController: camera access when Aster cannot ask Meta AI itself (visuals-m4 SPEC §8.3,
// BUILD_PLAN P5). Owner: P5 (owner C).
//
// - A look without camera permission while Aster is in the background or the phone is locked
//   (`UIApplication.isProtectedDataAvailable == false`) never calls `requestPermission(.camera)`: iOS does not let a
//   backgrounded app bring Meta AI forward (runN2 df751234: both requests hit the SDK's time limit). Instead this
//   posts a time-sensitive notification and shows the Live Activity "Allow camera" button, both opening
//   `asterpocket://allow-camera`.
// - `asterpocket://allow-camera` (AsterPocketApp's onOpenURL route, or a tap on the notification) brings Aster
//   forward; once Aster is active AND the phone unlocked, Meta AI is asked ONCE: through the live conversation's
//   camera flow (park, ask, resume, renew, ask the model) or, with no conversation, directly.
// - The decisions are pure (`CameraRequestGate`, `CameraNoticeBook`, `CameraNotice` in LookPolicy.swift,
//   M4CameraNoticeTests); this file only acts on them.
// - Notification permission is asked only with Aster in front and only while Camera look is on and the camera
//   is not allowed yet. Time-sensitive delivery needs the Time Sensitive Notifications entitlement
//   (AsterPocket.entitlements); without it iOS delivers the notice at normal level.
// - It is the UNUserNotificationCenter delegate (nothing else in the app sets one). Other notifications keep
//   their pre-M4 behaviour: not shown while Aster is in front, and a tap only opens Aster. W2 leave-now L12 (design
//   §3): a leave alert (`leave.` id, `LeaveNotices.presentsInForeground`) shows as a banner with its sound in front.
// - W2 capture C9 (design §2.8): a tap on the capture notice (`capture.permission`, "Finish adding") goes to
//   AppModel.captureOpenedFromNotice, after the camera branch and before the machine's. In front it is still not shown.
// HARDWARE: nothing here has run on the founder's iPhone [HW] (SPEC test 19).

import Foundation
import UIKit
import UserNotifications

@MainActor
final class CameraNoticeController: NSObject {
    static let shared = CameraNoticeController()

    private weak var model: AppModel?
    private var log: ProbeLog = .shared
    private var book = CameraNoticeBook()
    private var observers: [NSObjectProtocol] = []
    private var pollTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    /// Last known notification authorization (refreshed at attach and every foreground).
    private var authorization: UNAuthorizationStatus = .notDetermined
    private var authorizationAsked = false

    private override init() { super.init() }

    /// Once, from AsterPocketApp.init (before any scene: a cold launch from the notification must find the
    /// delegate set).
    func attach(_ model: AppModel) {
        guard self.model == nil else { return }
        self.model = model
        log = model.log
        UNUserNotificationCenter.current().delegate = self
        let center = NotificationCenter.default
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.protectedDataDidBecomeAvailableNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let becameActive = note.name == UIApplication.didBecomeActiveNotification
                Task { @MainActor in self?.chance(becameActive: becameActive) }
            })
        }
        Task { await refreshAuthorization() }
    }

    // MARK: Gate (used by the conversation)

    var phoneUnlocked: Bool { UIApplication.shared.isProtectedDataAvailable }

    /// SPEC §8.3: Meta AI is asked only with Aster in front and the phone unlocked. `appActive` is the
    /// conversation's own front check (AppModel: anything but "background").
    func requestGate(appActive: Bool) -> CameraRequestGate {
        CameraRequestGate.decide(appActive: appActive, protectedDataAvailable: phoneUnlocked)
    }

    /// A notification or the Live Activity button can reach the wearer.
    var deliverable: Bool {
        let notifications = [.authorized, .provisional, .ephemeral].contains(authorization)
        return notifications || model?.liveActivity.isRunning == true
    }

    // MARK: Post / withdraw

    /// A look without permission while Aster cannot ask: notification + Live Activity button. Never a request.
    /// Returns whether the notice can reach the wearer (the lens card's way out depends on it).
    @discardableResult
    func post(question: String?, why: CameraRequestGate.Why) -> Bool {
        let now = Self.nowSeconds()
        guard book.post(question: question, now: now) else {
            log.log("camera_notice", data: ["op": "post", "ok": false, "why": "request_in_flight"])
            return deliverable
        }
        model?.liveActivity.setCameraNotice(url: CameraNotice.urlString)
        let content = UNMutableNotificationContent()
        content.title = CameraNotice.title
        content.body = CameraNotice.body
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.userInfo = ["url": CameraNotice.urlString]
        let request = UNNotificationRequest(identifier: CameraNotice.notificationId, content: content, trigger: nil)
        let auth = authorization
        log.log("camera_notice", data: ["op": "post", "why": .string(why.rawValue), "auth": .string(Self.name(auth)),
                                        "live_activity": .bool(model?.liveActivity.isRunning == true)])
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            guard let error else { return }
            let text = String(describing: error)
            Task { @MainActor in self?.log.log("camera_notice", data: ["op": "post_error", "error": .string(text)]) }
        }
        expiryTask?.cancel()
        expiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(CameraNoticeBook.noticeLifetimeSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.book.expired(now: Self.nowSeconds()) else { return }
            self.withdraw(reason: "expired")
        }
        return deliverable
    }

    /// The camera is allowed (or the notice is stale): the notification and the button go.
    func withdraw(reason: String) {
        let hadNotice = book.state != .idle || model?.liveActivity.cameraAllowURL != nil
        book.reset()
        expiryTask?.cancel()
        expiryTask = nil
        model?.liveActivity.setCameraNotice(url: nil)
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [CameraNotice.notificationId])
        center.removePendingNotificationRequests(withIdentifiers: [CameraNotice.notificationId])
        if hadNotice { log.log("camera_notice", data: ["op": "withdraw", "reason": .string(reason)]) }
    }

    // MARK: The URL (AsterPocketApp onOpenURL, notification tap)

    func urlOpened(source: String) {
        book.urlOpened(now: Self.nowSeconds())
        log.log("camera_notice", data: ["op": "opened", "source": .string(source),
                                        "app_state": .string(AppModelAppState.current()),
                                        "unlocked": .bool(phoneUnlocked), "state": .string(book.state.rawValue)])
        chance(becameActive: false)
        // Coming forward can take a moment (unlock, scene activation): look again briefly until it fires.
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            let t0 = Self.nowSeconds()
            while !Task.isCancelled, Self.nowSeconds() - t0 <= CameraNoticeBook.openWaitSeconds + 1 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, self.book.state == .opened else { return }
                self.chance(becameActive: false)
            }
        }
    }

    // MARK: Internals

    private func chance(becameActive: Bool) {
        if becameActive { Task { await refreshAuthorization() } }
        guard let model else { return }
        if model.cameraPermission == .granted, book.state == .posted {
            withdraw(reason: "granted")
            return
        }
        let active = UIApplication.shared.applicationState == .active
        switch book.poll(appActive: active, protectedDataAvailable: phoneUnlocked, now: Self.nowSeconds()) {
        case .none, .wait:
            return
        case .gaveUp:
            log.log("camera_notice", data: ["op": "gave_up"])
            withdraw(reason: "gave_up")
        case .request(let question):
            pollTask?.cancel()
            pollTask = nil
            fire(question: question, model: model)
        }
    }

    /// Exactly one Meta AI request per opened notice.
    private func fire(question: String?, model: AppModel) {
        expiryTask?.cancel()
        expiryTask = nil
        model.liveActivity.setCameraNotice(url: nil)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [CameraNotice.notificationId])
        let conversation = model.conversationLive && model.conversation.addOns.cameraWanted()
        log.log("camera_notice", data: ["op": "request", "path": .string(conversation ? "conversation" : "direct"),
                                        "has_question": .bool(question != nil)])
        if conversation {
            // The conversation's flow makes (at most) one request itself and keeps its own single-flight.
            model.conversation.cameraNoticeOpened(question: question)
            book.requestFinished()
            return
        }
        Task { @MainActor [weak self] in
            let permission = await model.requestCameraPermissionNow()
            guard let self else { return }
            self.book.requestFinished()
            self.log.log("camera_notice", data: ["op": "result", "granted": .bool(permission == .granted)])
            if permission == .granted { self.withdraw(reason: "granted") }
        }
    }

    private func refreshAuthorization() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorization = settings.authorizationStatus
        guard authorization == .notDetermined, !authorizationAsked, let model,
              UIApplication.shared.applicationState == .active,
              model.conversation.addOns.cameraWanted(), model.cameraPermission != .granted else { return }
        // Asked once per launch, in front, only when the notice could be needed.
        authorizationAsked = true
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        log.log("camera_notice", data: ["op": "authorization", "granted": .bool(granted)])
    }

    private static func nowSeconds() -> Double { Double(ProbeClock.monoNs()) / 1_000_000_000 }

    private static func name(_ s: UNAuthorizationStatus) -> String {
        switch s {
        case .notDetermined: return "not_determined"
        case .denied: return "denied"
        case .authorized: return "authorized"
        case .provisional: return "provisional"
        case .ephemeral: return "ephemeral"
        @unknown default: return "unknown"
        }
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension CameraNoticeController: UNUserNotificationCenterDelegate {
    /// In front, the camera notice is not needed (Aster asks directly); other notifications keep iOS's
    /// default for an app without a delegate (not shown). W2 leave-now L12: a leave alert shows as a banner with its
    /// sound (the alert itself carries none when Sound is off, during a memo or inside another located event).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(LeaveNotices.presentsInForeground(id: notification.request.identifier) ? [.banner, .list, .sound] : [])
    }

    /// A tap on the camera notice is the same as opening `asterpocket://allow-camera`. W2 capture C9: a tap on the capture
    /// notice (`capture.permission`) asks for the access once Aster is in front and adds what waited for it. Wave 2 cloud
    /// bridge (crit S17): a tap on a machine job's notification (`hands.<jobId>.<kind>`) opens `asterpocket://jobs/<jobId>`.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.identifier
        let action = response.actionIdentifier
        if id == CameraNotice.notificationId, action == UNNotificationDefaultActionIdentifier {
            Task { @MainActor in CameraNoticeController.shared.urlOpened(source: "notification") }
        } else if CaptureNotice.isCapture(notificationId: id), action == UNNotificationDefaultActionIdentifier {
            Task { @MainActor in CameraNoticeController.shared.model?.captureOpenedFromNotice(source: "notification") }
        } else if action == UNNotificationDefaultActionIdentifier,
                  let url = Self.handsURL(notificationId: id, userInfo: response.notification.request.content.userInfo) {
            Task { @MainActor in await CameraNoticeController.shared.model?.handleOpenURL(url) }
        }
        completionHandler()
    }

    /// Wave 2 cloud bridge (crit S17): the Jobs URL a machine job's notification carries; nil for any other notification.
    nonisolated static func handsURL(notificationId: String, userInfo: [AnyHashable: Any]) -> URL? {
        guard notificationId.hasPrefix(HandsPresentation.notificationPrefix), let text = userInfo["url"] as? String,
              text.hasPrefix(HandsPresentation.jobsURLPrefix), let url = URL(string: text) else { return nil }
        return url
    }
}
