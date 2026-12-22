// Wave 2 capture C7 (docs/wave2/capture-design.md §1.3, §2.8, §2.9 and §3 with its Critique M11 and M12; the build plan's
// C7): the phone's capture services. Owner: capture (this file; AppModel.swift gets one-line hooks only: the
// `captureServices` property and the `wireCapture()` call in init, right after wireLeaveNow()).
//
// `wireCapture()` builds them once and hands them to the conversation's capture run (C8: CaptureState's hooks). Nothing
// here starts a capture (the conversation's voice path does, C10, and its capture_event answer, C11), Add from camera stays off, and
// nothing here asks for a permission, runs the camera or posts a notice at launch.
// - takeStill: one glasses still through `camera.captureOnce` with Developer › Capture stream's resolution and frame rate
//   (High · 7 by default, M18), and once more with the look's own stream (Medium · 15) when addCamera refuses that config
//   (`cam_config_fallback`). The photo stays in memory, as the look's does: nothing here writes it anywhere.
// - read: the live import route. G1's CaptureRequestBuilder import body (origin glasses, one image, no hint, notes or
//   schedules) goes straight to `api.memoryImport`, read from the model's current client at each call: never through
//   MemoryImporter (which keeps the original as a MemoryDoc), and not behind flagMemoryImport (a capture is not a memory
//   import). C11's readCapture: the capture route (C4's capture body to `api.captureRead`), which the run tries only while
//   the session pins capture_event, falling back to `read` on a 403 or 404.
// - writer: CaptureCalendarWriter over `upcoming.eventStore` (one store, critique M11).
// - inbox: CaptureInbox (sealed, at most 5, 24 h). Forget everything deletes it (`vault.onWipe`); a master key change
//   seals it again (`vault.onKeyChanged`).
// - saveNote / undoNote: the vault note after an add (design §2.8): `vault.saveImported` as a lens save from the lens,
//   import origin glasses, no document; `vault.undoSave` for Undo.
// - postNotice / withdrawNotice: the one generic notice (CaptureNotice: `capture.permission`, no title, date or place),
//   which reaches him only if notifications are already allowed: this file never asks.
// - The protectedDataDidBecomeAvailable observer calls `onUnlock`: C8's run finishes a write the locked phone deferred
//   (critique M11). The c8 fix-up: so does coming to the front with protected data available (an unlock while Aster was
//   suspended, or a relaunch, brings no notification; the write waits in the inbox meanwhile). Forget everything also
//   drops the run (`captureForgetEverything`).
// - C9, the phone: Settings' access rows read the writer (`captureAccess`) and its Allow asks iOS once on his tap
//   (`captureAllow`); Home's "To add" list adds, Dismisses and Undoes through C8's run (`captureAddFromPhone`,
//   `captureDismissFromPhone`, `captureUndoFromPhone`), one tap at a time, and keeps the add's Undo and the last line in
//   `phone` (RAM; Forget everything clears it with the inbox). A tap on the notice, or asterpocket://capture, waits for Aster
//   in front with the phone unlocked, then the run asks once and adds what waited for the access
//   (`captureOpenedFromNotice`). Nothing asks at launch; at an activation C10 asks for Reminders once while Add from
//   camera is on (CAP-5, `captureAppBecameActive`: AppModel's one line in sceneDidChange).
// - The c9 fix-up: while Add from camera is off, none of that shows, asks or writes (Home draws no list; the notice's open
//   and asterpocket://capture stop at once), and switching it off takes the notice back (`switchedOff`). What waits on
//   the phone is kept, sealed and hidden, for the rest of its 24 h. The notice also goes once nothing waits for an access
//   it asks for (`withdrawNoticeIfDone`: at every change to the inbox, and after Settings' Allow) and at Forget everything.
// Logs codes, counts and sizes only. Nothing here has run on the phone or the glasses.

import Combine
import Foundation
import MWDATCamera
import UIKit
import UserNotifications

/// W2 capture C7: what C8's capture run needs from the phone. Built once by `AppModel.wireCapture()`. C9: observed by
/// Home's "To add" list for `phone`.
@MainActor
final class CaptureServices: ObservableObject {
    /// The phone's "To add" inbox.
    let inbox: CaptureInbox
    /// The one EventKit writer (UpcomingSource's store).
    let writer: any CaptureWriting
    /// One glasses still with Developer › Capture stream's config (one fallback to the look's own). In memory only.
    let takeStill: @MainActor () async throws -> CapturedStill
    /// The live import route's read of one photo (a base64 JPEG): the server's answer, for C4's mapping.
    let read: @MainActor (_ imageBase64: String, _ mime: String, _ jobId: UUID, _ at: Date) async throws -> JSONValue
    /// C11: the capture route's read of the same photo (after the server update), for C4's capture-route parser.
    let readCapture: @MainActor (_ imageBase64: String, _ mime: String, _ jobId: UUID, _ at: Date,
                                 _ want: CaptureWant) async throws -> JSONValue
    /// The vault note after an add (design §2.8); `sourceConversation`: History's current conversation.
    let saveNote: @MainActor (_ text: String, _ sourceConversation: UUID?) async -> MemorySaveOutcome
    /// Undo of that note.
    let undoNote: @MainActor (_ noteId: UUID) async -> Bool
    /// The one generic notice (Calendar or Reminders access is needed), and taking it back.
    let postNotice: @MainActor (_ want: CaptureWant) -> Void
    let withdrawNotice: @MainActor () -> Void
    /// The phone was unlocked (protectedDataDidBecomeAvailable): C8's deferred write (critique M11), set by wireCapture.
    var onUnlock: @MainActor () -> Void = {}
    /// The unlock observer.
    fileprivate var observers: [NSObjectProtocol] = []
    /// C9: what Home's "To add" list keeps of the phone's last add or Undo (RAM only).
    @Published var phone = CapturePhoneState()
    /// C9: a tap on the notice waiting for Aster in front with the phone unlocked.
    var noticeTask: Task<Void, Never>?
    /// C10 (CAP-5): the Reminders ask of an activation is on its way.
    var remindersAsking = false
    /// The c9 fix-up: the inbox watch (the notice's check, set here) and the settings watch (Add from camera going off,
    /// set by wireCapture).
    fileprivate var watches: [AnyCancellable] = []

    init(inbox: CaptureInbox, writer: any CaptureWriting,
         takeStill: @escaping @MainActor () async throws -> CapturedStill,
         read: @escaping @MainActor (String, String, UUID, Date) async throws -> JSONValue,
         readCapture: @escaping @MainActor (String, String, UUID, Date, CaptureWant) async throws -> JSONValue,
         saveNote: @escaping @MainActor (String, UUID?) async -> MemorySaveOutcome,
         undoNote: @escaping @MainActor (UUID) async -> Bool,
         postNotice: @escaping @MainActor (CaptureWant) -> Void,
         withdrawNotice: @escaping @MainActor () -> Void) {
        self.inbox = inbox
        self.writer = writer
        self.takeStill = takeStill
        self.read = read
        self.readCapture = readCapture
        self.saveNote = saveNote
        self.undoNote = undoNote
        self.postNotice = postNotice
        self.withdrawNotice = withdrawNotice
        // The c9 fix-up (the skeptic's nit): every change to what waits checks the notice again (an item added on the lens
        // or the phone, dismissed, written at the unlock, past its 24 h). @Published sends on the main actor before it
        // stores the value, so the check is given the new items.
        watches.append(inbox.$items.dropFirst().sink { [weak self] items in
            MainActor.assumeIsolated { self?.withdrawNoticeIfDone(items) }
        })
    }

    /// C9, Forget everything: nothing of the phone's last add stays on Home, a notice's open still waiting stops, and (the
    /// c9 fix-up) the notice goes.
    func forgetPhone() {
        noticeTask?.cancel()
        noticeTask = nil
        phone.wipe()
        withdrawNotice()
    }

    /// The c9 fix-up: Add from camera went off (AppModel's settings watch): the one notice goes, and a notice's open still
    /// waiting for Aster in front stops. What waits on the phone is kept, sealed, for the rest of its 24 h: hidden (Home
    /// draws nothing of capture while the switch is off) and inert (no phone path asks or writes); switched back on within
    /// it, it shows again. Forget everything still wipes it.
    func switchedOff() {
        noticeTask?.cancel()
        noticeTask = nil
        withdrawNotice()
    }

    /// The c9 fix-up (the skeptic's nit): the one notice goes once nothing waits for an access it asks for: no item waits
    /// for the access, or each has it now (Settings' Allow). `items`: the inbox's, when they are about to change.
    func withdrawNoticeIfDone(_ items: [CaptureInboxItem]? = nil) {
        let waiting = (items ?? inbox.items).filter { $0.reason == .permission }
        guard waiting.allSatisfy({ CaptureWriteRules.mayWrite($0.want, access: writer.access($0.want)) }) else { return }
        withdrawNotice()
    }
}

extension AppModel {
    /// Called once from `init`, right after `wireLeaveNow()`.
    func wireCapture() {
        let log = self.log
        let inbox = CaptureInbox(log: log)
        let writer = CaptureCalendarWriter(store: upcoming.eventStore, log: log)
        let services = CaptureServices(
            inbox: inbox, writer: writer,
            takeStill: { [weak self] in
                guard let self else { throw LookCaptureError(.internalError) }
                return try await self.captureStill()
            },
            read: { [weak self] imageBase64, mime, jobId, at in
                guard let self else { throw AsterAPIError.transport("gone") }
                let body = CaptureRequestBuilder.importBody(imageBase64: imageBase64, mime: mime, jobId: jobId,
                                                            timezone: TimeZone.current.identifier, at: at)
                return try await self.api.memoryImport(body)
            },
            readCapture: { [weak self] imageBase64, mime, jobId, at, want in
                guard let self else { throw AsterAPIError.transport("gone") }
                let body = CaptureRequestBuilder.captureBody(imageBase64: imageBase64, mime: mime, jobId: jobId,
                                                             timezone: TimeZone.current.identifier, at: at, want: want)
                return try await self.api.captureRead(body)
            },
            saveNote: { [weak self] text, conversation in
                guard let self else { return .refused(.failed) }
                return await self.vault.saveImported(MemorySaveRequest(text: text, source: .lensSave, surface: .lens,
                                                                      sourceConversation: conversation),
                                                     importOrigin: ImportOrigin.glasses, documentId: nil)
            },
            undoNote: { [weak self] id in await self?.vault.undoSave(id: id) ?? false },
            postNotice: { want in Self.postCaptureNotice(want, log: log) },
            withdrawNotice: { Self.withdrawCaptureNotice() })
        captureServices = services
        // C8: the conversation's capture run gets the services (CaptureState's hooks) and the Settings it reads. Its voice
        // path (C10), its capture_event answer (C11) and its own Retry start a capture, only while Add from camera is on.
        let capture = conversation.addOns.capture
        capture.takeStill = services.takeStill
        capture.read = services.read
        // C11: the capture route, tried by the run only while the session pins capture_event (after the server update).
        capture.readCapture = services.readCapture
        capture.writer = services.writer
        capture.inbox = services.inbox
        capture.saveNote = services.saveNote
        capture.undoNote = services.undoNote
        capture.postNotice = services.postNotice
        capture.settings = { [weak self] in
            CaptureSettings(self?.settings.experience ?? ExperienceSettings(), uses24h: ConversationController.phoneUses24h,
                            zone: TimeZone.current)
        }
        // Forget everything: the inbox's items and its sealed file (by name, with no key).
        vault.onWipe.append { [weak inbox] in inbox?.wipe() }
        // C9: and Home's "To add" list's Undo and last line, and a notice's open still waiting.
        vault.onWipe.append { [weak services] in services?.forgetPhone() }
        // C8 (the 26 Oct round): and the capture run, its queue, its open Undo and a write waiting for the unlock (the card's
        // own forget_everything clear arrives after the hooks and is dropped, never parked).
        vault.onWipe.append { [weak self] in self?.conversation.captureForgetEverything() }
        // The c9 fix-up: Add from camera switched off takes the notice back and stops a notice's open still waiting (what
        // waits on the phone stays, hidden, for the rest of its 24 h). @Published sends on the main actor, before the value
        // is stored; switchedOff reads nothing of it.
        services.watches.append($settings.map(\.experience.captureCalendar).removeDuplicates().dropFirst()
            .sink { [weak services] on in if !on { MainActor.assumeIsolated { services?.switchedOff() } } })
        // A master key change (a restore adopted the iCloud Keychain copy): the inbox is sealed again under the new key.
        vault.onKeyChanged.append { [weak inbox] in inbox?.rekey() }
        // Critique M11: the unlock a deferred write waits for: C8's run finishes the write his pinch approved while locked.
        services.onUnlock = { [weak self] in self?.conversation.captureUnlocked() }
        services.observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak services] _ in
                MainActor.assumeIsolated { services?.onUnlock() }
            })
        // The c8 fix-up: an unlock while Aster was suspended, or a relaunch, brings no protectedDataDidBecomeAvailable, so
        // coming to the front with protected data available finishes what waits for the unlock too (the inbox keeps it).
        services.observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak services] _ in
                MainActor.assumeIsolated { if UIApplication.shared.isProtectedDataAvailable { services?.onUnlock() } }
            })
        // What waited on the phone before this launch (read once the key can be).
        inbox.refresh()
    }

    /// takeStill: one glasses still with Developer › Capture stream's resolution and frame rate; when addCamera refused
    /// that config, once more with the look's own (Medium · 15). In memory only, as the look's.
    private func captureStill() async throws -> CapturedStill {
        let stream = settings.experience.captureStream
        do {
            return try await camera.captureOnce(deadline: LookTimeline.captureDeadline, resolution: stream.datResolution,
                                                frameRate: stream.datFrameRate)
        } catch let error as LookCaptureError where error.addCameraRefused {
            guard let fallback = stream.fallbackAfterRefusal else { throw error }
            log.log("cam_config_fallback", data: ["from": .string(stream.rawValue), "to": .string(fallback.rawValue)])
            return try await camera.captureOnce(deadline: LookTimeline.captureDeadline, resolution: fallback.datResolution,
                                                frameRate: fallback.datFrameRate)
        }
    }

    /// The one generic notice (design §2.8; CAP-3). It reaches him only if notifications are already allowed: nothing here
    /// asks for that permission.
    static func postCaptureNotice(_ want: CaptureWant, log: ProbeLog) {
        let content = UNMutableNotificationContent()
        content.title = CaptureNotice.title
        content.body = CaptureNotice.body(want)
        content.sound = .default
        content.userInfo = ["url": CaptureNotice.urlString]
        let request = UNNotificationRequest(identifier: CaptureNotice.permissionId, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            log.log("capture_notice", data: ["op": "post", "want": .string(want.rawValue), "ok": .bool(error == nil)])
        }
    }

    /// The notice goes (the access came, or the item was added another way).
    static func withdrawCaptureNotice() {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [CaptureNotice.permissionId])
        center.removePendingNotificationRequests(withIdentifiers: [CaptureNotice.permissionId])
    }

    // MARK: - The phone (C9: Settings › Add from camera, Home's "To add" list, the notice)

    /// W2 capture C10 (founder decision CAP-5's default, design §2.8): Aster came to the front. While Add from camera is on,
    /// Reminders are asked for once, so a "remind me about this" can go straight in: through the writer (Aster in front, the
    /// phone unlocked), only while never asked (iOS never asks again after a No: then Settings' Allow, or iPhone Settings),
    /// and not while an ask is on its way. Off: nothing. The calendar is never asked here (his ask, his pinch or Allow do).
    func captureAppBecameActive() {
        guard let services = captureServices,
              CaptureReminderAsk.shouldAsk(captureOn: settings.experience.captureCalendar, access: services.writer.access(.reminder),
                                           asking: services.remindersAsking) else { return }
        services.remindersAsking = true
        Task { @MainActor [weak services] in
            guard let services else { return }
            _ = await services.writer.requestAccess(.reminder)
            services.remindersAsking = false
            services.withdrawNoticeIfDone()
        }
    }

    /// Settings' access rows and Home's list: the access now (C7's writer). Nothing is asked.
    func captureAccess(_ want: CaptureWant) -> CalendarAccess {
        captureServices?.writer.access(want) ?? .undetermined
    }

    /// The c9 fix-up: Home appeared, or Aster came to the front with Home there (HomeView): the inbox reads its sealed file
    /// if it could not before (a launch before the first unlock) and drops what is past 24 h. It never asks for anything.
    func refreshCaptureInbox() {
        captureServices?.inbox.refresh()
    }

    /// Settings › Personal › Add from camera › Allow: iOS is asked once, on his tap, with Aster in front (C7's writer asks
    /// from nowhere else, and iOS never again after a No: then only iPhone Settings turns it on).
    func captureAllow(_ want: CaptureWant) async -> CalendarAccess {
        guard let writer = captureServices?.writer else { return .undetermined }
        let access = await writer.requestAccess(want)
        // The c9 fix-up (the skeptic's nit): the notice goes once nothing waits for an access it asks for.
        captureServices?.withdrawNoticeIfDone()
        return access
    }

    /// Home's "To add" list: Add (one event of an item of several), his tap. One tap at a time; the outcome shows on the
    /// list (the add's Undo for 60 s, or one line).
    func captureAddFromPhone(id: String, eventIndex: Int?) {
        guard let services = captureServices, services.phone.beginAdd(id) else { return }
        Task { @MainActor [weak self, weak services] in
            guard let self, let services else { return }
            let outcome = await self.conversation.captureAddFromPhone(id: id, eventIndex: eventIndex)
            services.phone.finishAdd(outcome, at: Date())
            services.withdrawNoticeIfDone()
        }
    }

    /// Home's "To add" list: Dismiss. Nothing is written.
    func captureDismissFromPhone(id: String) {
        guard let services = captureServices, !services.phone.busy else { return }
        if conversation.captureDismissFromPhone(id: id) { services.phone.say(nil, at: Date()) }
        services.withdrawNoticeIfDone()
    }

    /// Home's "To add" list: Undo of the add made there, while it shows.
    func captureUndoFromPhone() {
        guard let services = captureServices, let undo = services.phone.beginUndo(now: Date()) else { return }
        Task { @MainActor [weak self, weak services] in
            guard let self, let services else { return }
            let outcome = await self.conversation.captureUndoFromPhone(runId: undo.runId)
            services.phone.finishUndo(outcome, at: Date())
        }
    }

    /// C9 (design §2.8; CAP-3): the capture notice was tapped (CameraNoticeController) or asterpocket://capture opened
    /// (AsterPocketApp). Once Aster is in front with the phone unlocked (it waits up to 30 s for both, as the camera notice
    /// does), the conversation's capture asks iOS once and adds the newest item waiting for the access, with its Undo: the
    /// Added card on the lens while its conversation is live, and Home's list either way. Codes only in the logs. The c9
    /// fix-up: with Add from camera off, a tap on an old notice, or asterpocket://capture (any app or page can open it),
    /// does nothing: no log, no wait, no ask.
    func captureOpenedFromNotice(source: String) {
        guard settings.experience.captureCalendar, let services = captureServices else { return }
        log.log("capture_notice", data: ["op": "tapped", "source": .string(source)])
        services.noticeTask?.cancel()
        services.noticeTask = Task { @MainActor [weak self, weak services] in
            let app = UIApplication.shared
            let started = Date()
            while !(app.applicationState == .active && app.isProtectedDataAvailable) {
                guard !Task.isCancelled, Date().timeIntervalSince(started) < CapturePhoneState.noticeOpenSeconds else {
                    self?.log.log("capture_notice", data: ["op": "gave_up"])
                    return
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard let self, let services, !Task.isCancelled, services.phone.beginAdd(CaptureNotice.permissionId) else { return }
            let outcome = await self.conversation.captureNoticeOpened()
            services.phone.finishAdd(outcome, at: Date())
            services.withdrawNoticeIfDone()
        }
    }
}

extension CaptureStream {
    /// DAT 1.0's stream for this choice (MWDATCamera.StreamingResolution: high, medium, low); the look's own is .medium at
    /// 15 fps (GlassesCamera.captureOnce's defaults).
    var datResolution: StreamingResolution { self == .medium15 ? .medium : .high }
    var datFrameRate: UInt { UInt(frameRate) }
}
