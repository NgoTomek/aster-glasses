// Wave 2 leave-now L12 (docs/wave2/leave-now-design.md §3, §6.9, §7.2 with its Critique A1, A3, B7): the phone alerts.
// App-only.
//
// LeaveNowController hands the engine's alert changes to `apply`; here they become UNNotificationRequests:
// - the id `leave.<tripKey>.<kind>`, so a new request replaces the pending one (a hold moves the alert to the hold's end
//   + 5 s under the same id, critique A3); title "Leave by 09:41", the body with the event (it is his phone); Time
//   Sensitive, relevance 1, thread "leave", category LEAVE (no actions, added to the app's other categories); the default
//   sound only when the notice has one (none with Sound off, during a memo or inside another located event); userInfo
//   codes only (kind and trip key, never the title);
// - the trigger: the calendar's wall time to the second, so it fires with Aster suspended; one due within a second posts
//   at once;
// - only `leave.` ids are ever added, cancelled or taken out of Notification Center (`LeaveNoticeChanges.leaveOnly`): the
//   camera notice and anything added later are never touched.
// The permission is read at start and whenever Aster comes to the front, and asked ([.alert, .sound]) once a launch, with
// Aster in front, Time to leave on and only while never asked (`LeaveNotices.asksAuthorization`); never from the
// background, and not in the XCTest host app. Logs: `leave_notice` and `leave_state` codes only (op, kind, lead_s, auth,
// sound), never a title, a body or a place. Nothing here is hardware-verified: Time Sensitive delivery, Focus, the Lock
// Screen and whether the glasses mirror the alert (LN-H5) are his phone's to show.

import Foundation
import UserNotifications

/// What the notifier needs from UNUserNotificationCenter: the system's in the app, a stub in the host tests.
@MainActor
protocol LeaveNotificationCentering: AnyObject {
    /// Schedules the request (or posts it, with no trigger), replacing a pending one with the same id.
    func add(_ request: UNNotificationRequest)
    func removePending(_ ids: [String])
    func removeDelivered(_ ids: [String])
    /// Adds the category to the app's categories and keeps every other one (`LeaveNotificationRequests.merged`).
    func registerCategory(_ identifier: String)
    /// Every request pending now, any app id.
    func pendingIds() async -> [String]
    /// Every notification delivered and still in Notification Center now, any app id.
    func deliveredIds() async -> [String]
    func access() async -> LeaveNotificationAccess
    func requestAuthorization(options: UNAuthorizationOptions) async -> Bool
}

/// The UserNotifications side of a leave alert (design §3). Nonisolated: the system center's completion handlers use it.
enum LeaveNotificationRequests {
    static func request(_ notice: LeaveNotice, now: Date, calendar: Calendar) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = notice.sound ? .default : nil
        content.interruptionLevel = .timeSensitive
        content.relevanceScore = 1
        content.threadIdentifier = LeaveNotices.threadId
        content.categoryIdentifier = LeaveNotices.categoryId
        content.userInfo = notice.userInfo
        let trigger = LeaveNotices.triggerComponents(fireAt: notice.fireAt, now: now, calendar: calendar)
            .map { UNCalendarNotificationTrigger(dateMatching: $0, repeats: false) }
        return UNNotificationRequest(identifier: notice.id, content: content, trigger: trigger)
    }

    /// The app's categories with `identifier` added (no actions); every other category is kept as it is.
    static func merged(_ categories: Set<UNNotificationCategory>, adding identifier: String) -> Set<UNNotificationCategory> {
        guard !categories.contains(where: { $0.identifier == identifier }) else { return categories }
        return categories.union([UNNotificationCategory(identifier: identifier, actions: [], intentIdentifiers: [], options: [])])
    }

    /// The permission as Time to leave reads it: provisional and ephemeral count as allowed.
    static func access(_ status: UNAuthorizationStatus, timeSensitive: Bool) -> LeaveNotificationAccess {
        switch status {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        default: return .allowed(timeSensitive: timeSensitive)
        }
    }
}

/// UNUserNotificationCenter.current(), as the notifier uses it.
@MainActor
final class SystemLeaveNotificationCenter: LeaveNotificationCentering {
    private let log: ProbeLog

    init(log: ProbeLog = .shared) {
        self.log = log
    }

    func add(_ request: UNNotificationRequest) {
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            guard let error else { return }
            let code = (error as NSError).code
            Task { @MainActor in self?.log.log("leave_notice", data: ["op": "add_failed", "code": .int(code)]) }
        }
    }

    func removePending(_ ids: [String]) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }

    func removeDelivered(_ ids: [String]) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }

    func registerCategory(_ identifier: String) {
        UNUserNotificationCenter.current().getNotificationCategories { existing in
            let merged = LeaveNotificationRequests.merged(existing, adding: identifier)
            guard merged != existing else { return }
            UNUserNotificationCenter.current().setNotificationCategories(merged)
        }
    }

    func pendingIds() async -> [String] {
        await withCheckedContinuation { (done: CheckedContinuation<[String], Never>) in
            UNUserNotificationCenter.current().getPendingNotificationRequests { requests in
                done.resume(returning: requests.map(\.identifier))
            }
        }
    }

    func deliveredIds() async -> [String] {
        await withCheckedContinuation { (done: CheckedContinuation<[String], Never>) in
            UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
                done.resume(returning: notifications.map(\.request.identifier))
            }
        }
    }

    func access() async -> LeaveNotificationAccess {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return LeaveNotificationRequests.access(settings.authorizationStatus,
                                                timeSensitive: settings.timeSensitiveSetting == .enabled)
    }

    func requestAuthorization(options: UNAuthorizationOptions) async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: options)) ?? false
    }
}

/// The phone alerts (design §3, §6.9).
@MainActor
final class LeaveNotifier: LeaveNotifying {
    /// The permission as last read; nil until the first read lands.
    private(set) var access: LeaveNotificationAccess?
    /// Alerts can be shown (the surface's `notificationsAllowed`).
    var allowed: Bool {
        if case .allowed? = access { return true }
        return false
    }

    private let center: LeaveNotificationCentering
    private let log: ProbeLog
    private let now: () -> Date
    private let calendar: () -> Calendar
    /// Aster is in front (UIApplication's state in the app).
    private let appActive: () -> Bool
    /// False in the XCTest host app (AppModel+Leave), so hosted runs never see the system prompt.
    private let asksAutomatically: Bool
    private var askedThisLaunch = false
    private var categoryRegistered = false
    /// Ids this run scheduled and has not cancelled (`leave_notice.op`: a second add is an update).
    private var scheduled: Set<String> = []

    init(center: LeaveNotificationCentering, log: ProbeLog = .shared, now: @escaping () -> Date = { Date() },
         calendar: @escaping () -> Calendar = { Calendar.current }, appActive: @escaping () -> Bool,
         asksAutomatically: Bool = true) {
        self.center = center
        self.log = log
        self.now = now
        self.calendar = calendar
        self.appActive = appActive
        self.asksAutomatically = asksAutomatically
    }

    /// Reads the permission (AppModel+Leave at launch, so the surface knows it before Aster first comes to the front).
    func refresh() async {
        access = await center.access()
    }

    /// LeaveNotifying (from LeaveNowController.appBecameActive, AppModel.sceneDidChange("active")): read, then ask once.
    func appBecameActive(leaveNowOn: Bool) {
        Task { @MainActor [weak self] in await self?.readThenAsk(leaveNowOn: leaveNowOn) }
    }

    /// The permission read again, then asked once a launch with Aster in front, Time to leave on and never asked before.
    /// The front is read again after the read: a prompt never comes up behind another app.
    func readThenAsk(leaveNowOn: Bool) async {
        access = await center.access()
        guard asksAutomatically, LeaveNotices.asksAuthorization(leaveNowOn: leaveNowOn, appActive: appActive(), access: access,
                                                                askedThisLaunch: askedThisLaunch) else { return }
        askedThisLaunch = true
        let granted = await center.requestAuthorization(options: [.alert, .sound])
        access = await center.access()
        log.log("leave_state", data: ["ask": "notifications", "source": "automatic", "granted": .bool(granted)])
    }

    func pendingLeaveIds() async -> [String] {
        await center.pendingIds().filter(LeaveNotices.isLeave)
    }

    /// LeaveNotifying (Forget everything, Time to leave going off): the delivered `leave.` alerts leave Notification
    /// Center, read first, as nothing here knows what an earlier run delivered.
    func removeDeliveredLeave() {
        Task { @MainActor [weak self] in await self?.removeDeliveredLeaveNow() }
    }

    /// `removeDeliveredLeave`'s work, awaited in the host tests.
    func removeDeliveredLeaveNow() async {
        let ids = await center.deliveredIds().filter(LeaveNotices.isLeave).sorted()
        guard !ids.isEmpty else { return }
        apply(LeaveNoticeChanges(removeDelivered: ids))
    }

    /// The engine's changes, `leave.` ids only: cancellations, delivered ones taken out of Notification Center, then the
    /// adds (each replaces a pending request with the same id).
    func apply(_ changes: LeaveNoticeChanges) {
        let c = changes.leaveOnly
        let auth = authCode
        if !c.remove.isEmpty {
            center.removePending(c.remove)
            for id in c.remove {
                scheduled.remove(id)
                log.log("leave_notice", data: ["op": "cancel", "kind": .string(Self.kind(of: id)), "auth": .string(auth)])
            }
        }
        if !c.removeDelivered.isEmpty {
            center.removeDelivered(c.removeDelivered)
            for id in c.removeDelivered {
                log.log("leave_notice", data: ["op": "remove_delivered", "kind": .string(Self.kind(of: id)), "auth": .string(auth)])
            }
        }
        guard !c.add.isEmpty else { return }
        if !categoryRegistered {
            categoryRegistered = true
            center.registerCategory(LeaveNotices.categoryId)
        }
        let at = now()
        let cal = calendar()
        for notice in c.add {
            let request = LeaveNotificationRequests.request(notice, now: at, calendar: cal)
            center.add(request)
            let immediate = request.trigger == nil
            let op = immediate ? "post" : (scheduled.contains(notice.id) ? "update" : "schedule")
            if immediate { scheduled.remove(notice.id) } else { scheduled.insert(notice.id) }
            log.log("leave_notice", data: ["op": .string(op), "kind": .string(notice.kind.rawValue),
                                           "lead_s": .int(max(0, Int(notice.fireAt.timeIntervalSince(at).rounded()))),
                                           "auth": .string(auth), "sound": .bool(notice.sound)])
        }
    }

    /// `leave_notice.auth`.
    private var authCode: String {
        switch access {
        case nil: return "unknown"
        case .notDetermined?: return "not_determined"
        case .denied?: return "denied"
        case .allowed(let timeSensitive)?: return timeSensitive ? "time_sensitive" : "allowed"
        }
    }

    /// The kind code at the end of a leave id (`leave.<tripKey>.<kind>`).
    private static func kind(of id: String) -> String {
        id.split(separator: ".").last.map(String.init) ?? ""
    }
}
