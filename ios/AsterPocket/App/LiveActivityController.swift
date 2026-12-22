// LiveActivityController: starts / updates / ends the Aster Live Activity from the
// voice state (LENS_EXPERIENCE.md §11.3). Owner: P5.
//
// - Start on the first Talk; update with the same word as the lens rail; end at OFF / ENDED
//   (`LiveActivityPolicy`). Updates are coalesced (latest state wins, ≥ 0.5 s apart).
// - The Live Activity is one of the authoritative mic indicators while the lens sleeps
//   (§9.3, T3). Whether ActivityKit starts or updates it from a locked phone or a
//   background launch is not hardware-verified [HW H10]; failures are logged, never hidden.
// - Activities left over from an earlier run are ended at launch: a stale "Listening" on
//   the Lock Screen would be a lie (T2).
// - Big round (UI_SPEC §6.12, owner U): the state word only, plus Pause · End or Resume · End
//   (`LiveActivityPolicy.controls`); no answer content.
// - Build A (owner U; BUILD_A_PLAN §5 U item 4, BACKLOG A14): `attach(memo:quiet:refresh:)` mirrors
//   the voice memo (Recording + timer + Stop) and personal quiet's throttle (coarse phases, at most
//   one update per 5 s; the mic opening and a memo starting go out at once). The memo phase's
//   change time is kept here for Home's "Memo saved" line (`memoPhaseChangedAt`).

import ActivityKit
import Combine
import Foundation

@MainActor
final class LiveActivityController {
    private let log: ProbeLog
    private var activity: Activity<AsterActivityAttributes>?
    private var lastSent: LiveActivitySnapshot?
    private var pending: LiveActivitySnapshot?
    private var pendingAlert: String?
    private var lastUpdateMonoNs: UInt64 = 0
    private var flushTask: Task<Void, Never>?
    /// A start failed in this conversation (disabled, or not foreground): do not retry on
    /// every state change; the next conversation tries again.
    private var startFailed = false
    // Build A feed (attach)
    private var memoObserver: AnyCancellable?
    private var quietSource: () -> Bool = { false }
    private var refreshSource: () -> Void = {}
    /// The memo's recording start as a wall-clock date (nil = not recording).
    private(set) var memoRecordingSince: Date?
    /// The last memo phase seen and when (ProbeClock seconds), for Home's lingering lines.
    private(set) var memoPhase: MemoPhase = .idle
    private(set) var memoPhaseChangedAt: Double?
    /// Updates sent in this activity (log only; A14 measure: <= 12 per minute).
    private var updatesSent = 0
    /// Patch M4 P5: the "Allow camera" button's URL while a camera notice is up (CameraNoticeController).
    private(set) var cameraAllowURL: String?

    init(log: ProbeLog = .shared) { self.log = log }

    /// Build A: mirror the voice memo and personal quiet. Idempotent (a second call replaces the
    /// first). `quiet` is read at every update; `refresh` re-applies the current voice state.
    func attach(memo: MemoController, quiet: @escaping () -> Bool, refresh: @escaping () -> Void) {
        quietSource = quiet
        refreshSource = refresh
        memoObserver = memo.$phase.removeDuplicates().sink { [weak self] phase in
            // @Published delivers the new value before it is stored: use the value, then hop.
            Task { @MainActor in self?.memoChanged(phase) }
        }
    }

    private func memoChanged(_ phase: MemoPhase) {
        let nowMono = Double(ProbeClock.monoNs()) / 1_000_000_000
        if phase != memoPhase {
            memoPhase = phase
            memoPhaseChangedAt = nowMono
        }
        if case .recording(let since) = phase {
            memoRecordingSince = LiveActivityPolicy.wallClock(monotonicSince: since, monotonicNow: nowMono, now: Date())
        } else {
            memoRecordingSince = nil
        }
        refreshSource()
    }

    /// Ends activities that survived an earlier run (call once at launch).
    func endStaleActivities() {
        let stale = Activity<AsterActivityAttributes>.activities
        guard !stale.isEmpty else { return }
        log.log("live_activity", data: ["op": "end_stale", "count": .int(stale.count)])
        for a in stale {
            Task { await a.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// Contract entry point (EXPERIENCE_IMPL_PLAN §3). Mirrors a voice-state change.
    func update(voice: VoiceState, micRoute: String, resultReadyTopic: String?) {
        apply(voice: voice, snapshot: LiveActivityPolicy.snapshot(voice: voice, micRoute: micRoute,
                                                                 resultReadyTopic: resultReadyTopic, micOpenedAt: nil,
                                                                 untilPause: false, audioPaused: false))
    }

    /// Full update used by AppModel. `alert` lights the Lock Screen once (Until-I-pause reminder).
    func apply(voice: VoiceState, snapshot: LiveActivitySnapshot?, alert: String? = nil) {
        if voice.stateWord == nil { startFailed = false }
        switch LiveActivityPolicy.action(running: activity != nil, voice: voice) {
        case .none:
            return
        case .end:
            end()
        case .start:
            guard let snapshot, !startFailed else { return }
            start(shown(snapshot))
        case .update:
            guard let snapshot else { return }
            schedule(shown(snapshot), alert: alert)
        }
    }

    /// Ends the activity (conversation OFF / ENDED).
    func end() {
        flushTask?.cancel()
        flushTask = nil
        pending = nil
        pendingAlert = nil
        lastSent = nil
        guard let current = activity else { return }
        activity = nil
        log.log("live_activity", data: ["op": "end"])
        Task { await current.end(nil, dismissalPolicy: .immediate) }
    }

    /// Patch M4 P5: an activity is up (the "Allow camera" button can reach the Lock Screen).
    var isRunning: Bool { activity != nil }

    /// Patch M4 P5 (visuals-m4 SPEC §8.3): show (a URL) or remove (nil) the "Allow camera" button. Goes out at
    /// once on the running activity; a later start carries it too. No activity: nothing (the notification
    /// alone carries the notice).
    func setCameraNotice(url: String?) {
        guard url != cameraAllowURL else { return }
        cameraAllowURL = url
        log.log("live_activity", data: ["op": "camera_notice", "on": .bool(url != nil), "running": .bool(activity != nil)])
        guard activity != nil, let base = pending ?? lastSent else { return }
        schedule(LiveActivityPolicy.withCameraNotice(base, url: url), alert: nil)
    }

    /// True when ActivityKit says the user allows Live Activities for Aster.
    var activitiesEnabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    // MARK: Internals

    private func shown(_ snapshot: LiveActivitySnapshot) -> LiveActivitySnapshot {
        LiveActivityPolicy.withCameraNotice(
            LiveActivityPolicy.shown(snapshot, recordingSince: memoRecordingSince, quiet: quietSource()),
            url: cameraAllowURL)
    }

    private static func state(_ s: LiveActivitySnapshot) -> AsterActivityAttributes.ContentState {
        AsterActivityAttributes.ContentState(stateWord: s.stateWord, stateText: s.stateText, micOpen: s.micOpen,
                                             micRoute: s.micRoute, resultReadyTopic: s.resultReadyTopic,
                                             micOpenedAt: s.micOpenedAt, untilPause: s.untilPause,
                                             audioPaused: s.audioPaused, asterSpeaking: s.asterSpeaking,
                                             talkOpensApp: s.talkOpensApp, controls: s.controls.rawValue,
                                             recordingSince: s.recordingSince, glassesResume: s.glassesResume,
                                             cameraAllowURL: s.cameraAllowURL)
    }

    private func start(_ snapshot: LiveActivitySnapshot) {
        let state = Self.state(snapshot)
        guard activitiesEnabled else {
            startFailed = true
            log.log("live_activity", data: ["op": "start", "ok": false, "reason": "disabled_by_user"])
            return
        }
        do {
            let content = ActivityContent(state: state, staleDate: nil, relevanceScore: 100)
            activity = try Activity.request(attributes: AsterActivityAttributes(startedAt: Date()), content: content,
                                            pushType: nil)
            lastSent = snapshot
            lastUpdateMonoNs = ProbeClock.monoNs()
            updatesSent = 0
            log.log("live_activity", data: ["op": "start", "ok": true, "state": .string(state.stateWord)])
        } catch {
            // Typically: the app is not in the foreground [HW H10]. Logged; voice is unaffected.
            startFailed = true
            log.log("live_activity", data: ["op": "start", "ok": false, "error": .string(String(describing: error))])
        }
    }

    private func schedule(_ snapshot: LiveActivitySnapshot, alert: String?) {
        if alert != nil { pendingAlert = alert }
        let elapsed = ProbeClock.ms(from: lastUpdateMonoNs, to: ProbeClock.monoNs()) / 1000
        guard let delay = LiveActivityPolicy.updateDelay(last: lastSent, next: snapshot, elapsed: elapsed,
                                                         quiet: quietSource(), alert: pendingAlert != nil) else {
            // Back to what is shown: a pending change that was undone is dropped.
            if pendingAlert == nil {
                pending = nil
                flushTask?.cancel()
                flushTask = nil
            }
            return
        }
        pending = snapshot
        if delay <= 0 {
            flushTask?.cancel()
            flushTask = nil
            flush()
        } else if flushTask == nil {
            flushTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.flushTask = nil
                self?.flush()
            }
        }
    }

    private func flush() {
        guard let activity, let snapshot = pending else { return }
        let state = Self.state(snapshot)
        pending = nil
        let alert = pendingAlert.map { AlertConfiguration(title: "Aster", body: LocalizedStringResource(stringLiteral: $0), sound: .default) }
        pendingAlert = nil
        lastSent = snapshot
        lastUpdateMonoNs = ProbeClock.monoNs()
        updatesSent += 1
        let content = ActivityContent(state: state, staleDate: nil, relevanceScore: 100)
        log.log("live_activity", data: ["op": "update", "state": .string(state.stateWord), "mic_open": .bool(state.micOpen),
                                        "alert": .bool(alert != nil), "n": .int(updatesSent),
                                        "quiet": .bool(quietSource()), "memo": .bool(snapshot.recordingSince != nil)])
        Task { await activity.update(content, alertConfiguration: alert) }
    }
}
