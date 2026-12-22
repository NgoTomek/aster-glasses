// Wave 2 leave-now L11 (docs/wave2/leave-now-design.md §4.1-§4.3, §6.10, §6.11, §7.2, §8; critique A4, A5, B14, G; plan L11
// and its issue 1): Time to leave turned on in the app. Owner: leave-now (this file only; AppModel.swift gets one-line
// calls inside its existing functions and closures, schedule.json's AppModel row).
//
// - `wireLeaveNow()`, once from init after wireJournal(). The controller was made in init with its sources: the calendar
//   through UpcomingSource's store (critique B14), its own CLLocationManager (one-shot fixes only), Apple Maps, and TfL
//   phone-direct (anonymous unless Developer › Leave-now holds a key). Here: the timetable through UpcomingSource; the
//   conversation's five leave hooks (L9), each one to one with the controller and given the date the conversation passes;
//   the latched line's change, which schedules a context send (the upcoming.onWake pattern, so the model has a changed
//   line within scheduleContextUpdate's 1 s debounce instead of at the next turn: plan issue 1); Forget everything
//   (`vault.onWipe`: the saved places, the plan and the ledgers); a timetable import or edit; then the start.
// - Prompts only with the app in front. AppModel.sceneDidChange("active") calls `leaveNow.appBecameActive()` (When In Use
//   first, then Always, design §6.10), and the buttons on Settings › Time to leave go through `leaveAsk(_:)`, whose first
//   line refuses unless Aster is in front. Notifications are read here for the status rows and asked from here only when
//   he taps Allow notifications; the automatic ask is the alerts' own (L12: LeaveNotifier, once a launch, from
//   appBecameActive, never in the XCTest host app).
// - L12 (design §6.8, §6.9 with critique A1-A3, B13): the alerts (`LeaveNotifier` over UNUserNotificationCenter), the
//   surface (`LeaveSurface.live`: the conversation's floor and lens, the lens's own state, the glasses' wear, the
//   notification permission, Aster in front) and the proactive card (`conversation.presentLeaveCard`: silent, never a
//   restart of a dismissed lens). AppModel's lens-event loop forwards card clears to `leaveNow.cardCleared` (only Done
//   dismisses), and a don counts as his activity for the engaged rule (A1).
// - L14 (design §6.9 with critique B8, B10, E): the leave card as the resting frame's variant. LensController's
//   `restingLeave` provider reads the controller's offer, the lens's resting sends and the wearer's dismiss reach the
//   controller through its two hook lists, and the controller re-decides the resting frame through `refreshIdleStart`
//   (its reasons start with "leave", so they never start the display). `handleLeaveLensTap` is AppModel's lens-event
//   loop's line after the pairing frames: Done on the variant stops there, Talk goes on to the conversation.
// - Nothing here logs a title, a place, a coordinate or the TfL key (the key field is Developer › Leave-now's own, in
//   UI/LeaveNowSettingsView.swift). Nothing here speaks. Nothing here is hardware-verified.

import EventKit
import Foundation
import UIKit
import UserNotifications

extension AppModel {
    /// Called once from `init`, after `wireJournal()`.
    func wireLeaveNow() {
        let leaveNow = self.leaveNow
        leaveNow.timetable = { [weak self] from, to in self?.upcoming.timetableOccurrences(from: from, to: to) ?? [] }
        // Critique A4 with plan issue 1: a changed latched line reaches the model within the 1 s debounce.
        leaveNow.onContextLineChanged = { [weak self] in self?.conversation.scheduleContextUpdate() }
        // The voice path (L9): the latched line, the card he asks for and its read-only twin, the refresh, the phone's answer
        // to a travel search.
        let addOns = conversation.addOns
        addOns.leaveLine = { now, includeTitle in leaveNow.contextLine(includeTitle: includeTitle, now: now) }
        addOns.leaveAskedCard = { now in leaveNow.askedCard(now: now) }
        addOns.leaveLatchedCard = { now in leaveNow.latchedCard(now: now) }
        addOns.leaveRefresh = { await leaveNow.refreshNow(trigger: .voiceAsk) }
        addOns.leaveSearchAnswer = { query, matched, sent in leaveNow.searchAnswer(query: query, turnMatched: matched, cardSent: sent) }
        // Forget everything: the saved places, the plan and the ledgers.
        vault.onWipe.append { [weak self] in self?.leaveNow.forgetEverything() }
        // A timetable import or edit: check again (debounced 1 s).
        vault.onImportChanged.append { [weak self] in self?.leaveNow.poke(.scheduleChanged) }
        // L12: the scheduled alerts, what the glasses and the phone can show, and the silent card in a conversation.
        let notifier = LeaveNotifier(center: SystemLeaveNotificationCenter(log: log), log: log,
                                     appActive: { UIApplication.shared.applicationState == .active },
                                     asksAutomatically: !ConversationJournal.runningUnderTests)
        leaveNow.notifier = notifier
        Task { await notifier.refresh() }
        leaveNow.surface = { [weak self, weak notifier] in
            guard let self else { return LeaveSurface() }
            return LeaveSurface.live(conversation: self.conversation, lens: self.lensController, don: self.glasses.wearPolicy.don,
                                     hinge: self.glasses.wearPolicy.hinge, notificationsAllowed: notifier?.allowed ?? false,
                                     appActive: UIApplication.shared.applicationState == .active)
        }
        leaveNow.presentCard = { [weak self] card, floorMayBeBusy in
            await self?.conversation.presentLeaveCard(card, floorMayBeBusy: floorMayBeBusy) ?? .notSent(.noConversation)
        }
        // L14: the resting frame's leave variant (the provider is a pure read; the hooks are appended, never reassigned).
        lensController.restingLeave = { [weak leaveNow] in leaveNow?.restingVariant() }
        lensController.onRestingFrameSent.append { [weak leaveNow] id, ok in leaveNow?.restingFrameSent(frameId: id, ok: ok) }
        lensController.onRestingFrameDismissed.append { [weak leaveNow] id in leaveNow?.restingFrameDismissed(frameId: id) }
        leaveNow.refreshResting = { [weak self] reason in self?.refreshIdleStart(reason: reason) }
        leaveNow.start()
    }

    /// L14, AppModel's lens-event loop (after the pairing frames): a tap on the resting frame's leave variant. Done ends it
    /// and stops here (true); Talk ends it and goes on to the conversation (false), as does every other tap.
    func handleLeaveLensTap(_ action: LensAction, frameId: String) -> Bool {
        leaveNow.restingTapped(action, frameId: frameId)
    }

    // MARK: Settings › Time to leave, Developer › Leave-now and Diagnostics

    /// The notification permission, read for the status rows (nothing is asked here).
    func leaveNotificationAccess() async -> LeaveNotificationAccess {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return LeaveNotificationRequests.access(settings.authorizationStatus, timeSensitive: settings.timeSensitiveSetting == .enabled)
    }

    /// The status rows' buttons. iOS shows a permission prompt only with the app in front, and Aster asks only then: from
    /// the background this does nothing.
    func leaveAsk(_ action: LeaveStatusAction) {
        guard UIApplication.shared.applicationState == .active else { return }
        switch action {
        case .allowLocation:
            leaveNow.askWhileUsing()
        case .allowAlways:
            leaveNow.askAlways()
        case .allowPreciseOnce:
            leaveNow.askPreciseOnce()
        case .allowCalendar:
            Task { @MainActor [weak self] in
                guard let self else { return }
                let granted = await self.lensCalendar.requestAccessForAsk()
                self.log.log("leave_state", data: ["ask": "calendar", "source": "settings", "granted": .bool(granted)])
                self.leaveNow.poke(.calendarChanged)
            }
        case .allowNotifications:
            Task { @MainActor [weak self] in
                let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
                self?.log.log("leave_state", data: ["ask": "notifications", "source": "settings", "granted": .bool(granted)])
            }
        case .openSettings:
            openSystemSettings()
        }
    }

    /// The phone's calendars for the Calendars picker (critique B14), through UpcomingSource's store; none without full
    /// access. Titles stay on the phone.
    func leaveCalendars() -> [LeaveCalendarInfo] {
        guard CalendarAccess.current() == .full else { return [] }
        return upcoming.eventStore.calendars(for: .event).map {
            LeaveCalendarInfo(id: $0.calendarIdentifier, title: $0.title, isBirthday: $0.type == .birthday,
                              isSubscribed: $0.type == .subscription)
        }
    }
}

extension LeaveSurface {
    /// L12: the surface AppModel's closure reads, from the live objects in one main-actor turn (the host tests read it the
    /// same way): the conversation's half (its floor with critique B13's sends about to happen, a memo, the probe's hold,
    /// the mic), the lens's (in a conversation, `.available`, what it must not cover, its fresh card, keep-awake; L14: the
    /// resting frame up), the glasses' don and hinge, the notification permission and whether Aster is in front.
    @MainActor
    static func live(conversation: ConversationController, lens: LensController, don: String, hinge: String,
                     notificationsAllowed: Bool, appActive: Bool) -> LeaveSurface {
        var r = LeaveSurfaceReading()
        r.conversation = conversation.leaveSurfaceParts()
        r.lensInConversation = lens.conversationActive
        r.lensAvailable = lens.availability == .available
        r.lensDismissed = lens.availability == .dismissed
        r.lensBusy = lens.lensBusyReason
        r.freshCardAge = lens.freshCardAge
        r.keepAwake = lens.keepAwakeRunning
        r.restingUp = lens.restingFrameUp
        r.don = don
        r.hinge = hinge
        r.notificationsAllowed = notificationsAllowed
        r.appActive = appActive
        return LeaveSurface(reading: r)
    }
}
