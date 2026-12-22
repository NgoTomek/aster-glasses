// SetupCoordinator: runs the setup rows' fixes and the phone self-tests, and records only
// observed evidence (LENS_EXPERIENCE.md §11.2, §11.6; PM 2, PM 23, PM 28). Owner: P5.
//
// - Test the lens: sends a nonce frame ("Lens test K7"); passes ONLY when that frame's
//   "I see it" click comes back. `send()` success never passes it.
// - Lens self-test (Diagnostics): 8 card kinds, each with an "I see it" button; reports
//   "sent N · confirmed N". Runs only with no voice session (its rail says "Mic off", T2).
// - Test your voice: passes when Aster's answer is actually playing (voice state SPEAKING,
//   which P3 derives from the player queue) after the wearer spoke. The latency shown is
//   end of speech (speech_stopped) to SPEAKING, an approximation of §9.4's measure.
// - Test stopping: Δt from the Stop request to the player queue draining, read from the
//   audio evidence clock (P4). If this build cannot observe the drain, nothing is recorded
//   and the row says so; it never passes on a guess.
// - A test is not the wearer choosing an until-pause session: when the voice or stop test
//   ends (passed, measured or given up), the mic is paused.
// - An attempt that fails at once (send refused, start refused) shows its exact fix at once
//   instead of waiting out the timeout.
// Per-card wait and the self-test length are design estimates [INF; HW H3, H4].
// - Big round (UI_SPEC §6.3, owner U): the Meta AI hand-off reports a `registrationOutcome`.
//   After Open Meta AI the app watches for the scene to become active again; if no
//   asterpocket:// callback registered Aster within `SetupFlow.callbackGraceSeconds`, the
//   outcome is `noCallbackOnReturn` and setup asks What happened? (it never guesses which app
//   opened). The 90 s `allowInMetaAI` timeout gives `timedOut` (computed by `SetupFlow`).
//   `openMetaAIApp()` is the plain "open Meta AI" used by P2-R and Settings: no Meta AI URL
//   scheme is documented (D11), so it uses the SDK's own deep link into Meta AI.

import AVFoundation
import Combine
import Foundation
import UIKit

@MainActor
final class SetupCoordinator: ObservableObject {
    /// Evidence that survives relaunch (tests and acknowledgements).
    struct Stored: Codable, Equatable {
        var lensNonceConfirmed = false
        var lensSkipped = false
        var voiceHeard = false
        var voiceLatencyMs: Double?
        var stopSilenceMs: Double?
        var cantDoAcknowledged = false
        var locationDecided = false
        var locationAllowed = false
        /// The wearer chose "Finish later": Now is shown even though setup is incomplete.
        var deferred = false
        /// Setup was complete once. Live rows (glasses connected) can drop later; that must
        /// not throw the wearer back into setup.
        var completed = false
    }

    static let storageKey = "aster.setup.v1"
    /// Seconds to wait for one self-test card's click [INF; HW H3].
    static let selfTestCardWaitSeconds: Double = 7
    /// Longest wait for the player queue to drain after Stop before giving up [INF].
    static let stopMeasureWindowSeconds: Double = 2

    @Published private(set) var stored: Stored {
        didSet { if let data = try? JSONEncoder().encode(stored) { UserDefaults.standard.set(data, forKey: Self.storageKey) } }
    }
    @Published private(set) var attempt: SetupAttempt?
    /// The code on the lens test card, while it runs.
    @Published private(set) var lensTestCode: String?
    @Published private(set) var selfTest: LensSelfTestRun?
    @Published private(set) var selfTestRunning = false
    /// Exact message for the last stop measurement that could not be made.
    @Published private(set) var stopTestNote: String?
    /// Last measured stop silence (also outside setup, for Diagnostics).
    @Published private(set) var lastStopSilenceMs: Double?
    @Published private(set) var micPermission: AVAudioApplication.recordPermission = AVAudioApplication.shared.recordPermission
    /// The Meta AI hand-off came back without Aster being allowed (P2-R trigger), until the next try.
    @Published private(set) var registrationOutcome: RegistrationOutcome?
    /// Hand-offs that came back without the callback (after 2: "Still stuck?").
    @Published private(set) var failedAllowTries = 0
    /// The app left the foreground after Open Meta AI (Meta AI or a browser opened).
    private var leftForHandOff = false
    /// The 90 s `allowInMetaAI` window (review fix): reports `.timedOut` by itself, so What
    /// happened? opens even when the app never left the foreground.
    private var allowTimeoutTask: Task<Void, Never>?
    private var sceneObservers: [AnyCancellable] = []

    weak var model: AppModel?
    private let log: ProbeLog
    private var confirmedFrames: Set<String> = []
    private var speechStoppedMonoNs: UInt64?
    private var heardSpeech = false

    init(log: ProbeLog = .shared) {
        self.log = log
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let s = try? JSONDecoder().decode(Stored.self, from: data) {
            stored = s
        } else {
            stored = Stored()
        }
        let center = NotificationCenter.default
        sceneObservers.append(center.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in Task { @MainActor in self?.sceneLeft() } })
        sceneObservers.append(center.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in Task { @MainActor in self?.sceneReturned() } })
    }

    // MARK: Meta AI hand-off (P2-R)

    /// Step 2's Open Meta AI (registration). Resets the outcome and starts watching the return.
    func beginAllowInMetaAI() {
        registrationOutcome = nil
        leftForHandOff = false
        begin(.allowInMetaAI)
        allowTimeoutTask?.cancel()
        let limit = SetupStep.allowInMetaAI.timeoutSeconds ?? 90
        allowTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            guard !Task.isCancelled, let self, self.attempt?.step == .allowInMetaAI,
                  self.model?.glassesRegistration != .registered, self.registrationOutcome == nil else { return }
            self.registrationOutcome = .timedOut
            self.failedAllowTries += 1
            self.log.log("setup_meta_ai_timeout", data: ["tries": .int(self.failedAllowTries)])
        }
        Task { await model?.registerGlasses() }
    }

    /// Plain "open Meta AI" (P2-R "Meta AI opened, but didn't ask", Settings › Glasses & pairing).
    /// No documented Meta AI URL scheme exists (D11): the SDK's deep link into Meta AI is used.
    func openMetaAIApp() {
        log.log("setup_open_meta_ai", data: ["via": "dat_app_update_link"])
        Task { await model?.openGlassesAppUpdate() }
    }

    /// The owner picked an answer in What happened?; the next try starts clean.
    func clearRegistrationOutcome() { registrationOutcome = nil }

    private func sceneLeft() {
        guard attempt?.step == .allowInMetaAI else { return }
        leftForHandOff = true
    }

    private func sceneReturned() {
        guard attempt?.step == .allowInMetaAI, leftForHandOff else { return }
        leftForHandOff = false
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(SetupFlow.callbackGraceSeconds * 1_000_000_000))
            guard let self, self.attempt?.step == .allowInMetaAI else { return }
            guard self.model?.glassesRegistration != .registered else {
                self.clearAttempt(.allowInMetaAI)
                return
            }
            // Already reported (the 90 s timeout): one failed try, counted once.
            guard self.registrationOutcome == nil else { return }
            self.registrationOutcome = .noCallbackOnReturn
            self.failedAllowTries += 1
            self.log.log("setup_meta_ai_return", data: ["callback": false, "tries": .int(self.failedAllowTries)])
        }
    }

    // MARK: Evidence

    /// Combines stored evidence with the live app state. `now` is seconds on ProbeClock.
    func evidence(now: Double) -> SetupEvidence {
        var e = SetupEvidence()
        if let model {
            e.metaAIInstalled = model.glassesRegistration != .unavailable
            let v = model.settings.metaAIAppVersion.trimmingCharacters(in: .whitespaces)
            e.metaAIVersion = v.isEmpty ? nil : v
            e.registered = model.glassesRegistration == .registered
            e.glassesConnected = model.glassesDevice?.link == "connected" || model.glassesStatus == .started
            e.compatibilityFix = model.glassesCompatibilityFix
            e.paired = model.isPaired
        }
        e.micGranted = micPermission == .granted
        e.micDenied = micPermission == .denied
        e.lensNonceConfirmed = stored.lensNonceConfirmed
        e.lensSkipped = stored.lensSkipped
        e.voiceHeard = stored.voiceHeard
        e.voiceLatencyMs = stored.voiceLatencyMs
        e.stopSilenceMs = stored.stopSilenceMs
        e.cantDoAcknowledged = stored.cantDoAcknowledged
        e.locationDecided = stored.locationDecided
        e.locationAllowed = stored.locationAllowed
        e.attempt = attempt
        e.now = now
        return e
    }

    func rows(now: Double = SetupCoordinator.nowSeconds()) -> [(SetupStep, SetupRowStatus)] {
        SetupChecklist.rows(evidence(now: now))
    }

    var isComplete: Bool { SetupChecklist.isComplete(rows()) }

    func noteCompletedIfNeeded() {
        if !stored.completed && isComplete { stored.completed = true }
    }

    static func nowSeconds() -> Double { Double(ProbeClock.monoNs()) / 1_000_000_000 }

    func refreshMicPermission() { micPermission = AVAudioApplication.shared.recordPermission }

    func finishLater() { stored.deferred = true }

    /// First run (5 steps + Done) is shown until Done or "Set up later".
    var needsFirstRun: Bool { !stored.completed && !stored.deferred }

    /// Done: the "Before you use Aster around people" lines were on screen (§10.2 rule 7).
    func finishFirstRun() {
        stored.cantDoAcknowledged = true
        stored.completed = true
        log.log("setup_done")
    }
    func reopen() { stored.deferred = false; stored.completed = false }

    // MARK: Row fixes

    func begin(_ step: SetupStep) {
        attempt = SetupAttempt(step: step, startedAt: Self.nowSeconds())
        log.log("setup_attempt", data: ["step": .string(step.rawValue)])
    }

    func clearAttempt(_ step: SetupStep) { if attempt?.step == step { attempt = nil } }

    /// The attempt for `step` failed at once: the row turns red with this exact fix.
    func fail(_ step: SetupStep, _ fix: String) {
        var a = (attempt?.step == step ? attempt : nil) ?? SetupAttempt(step: step, startedAt: Self.nowSeconds())
        a.failure = fix
        attempt = a
        log.log("setup_attempt", data: ["step": .string(step.rawValue), "failed": true])
    }

    func requestMicrophone() async {
        guard let model else { return }
        _ = await model.audio.requestRecordPermission()
        refreshMicPermission()
    }

    func acknowledgeCantDo() { stored.cantDoAcknowledged = true }

    func decideLocation(allow: Bool) {
        stored.locationDecided = true
        stored.locationAllowed = allow
        model?.setLocationMode(allow ? .cityOnly : .off)
    }

    func skipLensTest() {
        stored.lensSkipped = true
        clearAttempt(.testLens)
    }

    /// Forget every test result (Settings › Run setup again). `completed` / `deferred` are kept
    /// (review fix): clearing them swapped the app's root to first run behind the open Settings
    /// sheet and lost Home's place, and made a revoked Meta AI permission read as unknown. The
    /// caller opens the setup sheet at step 1 instead.
    func resetTests() {
        stored = Stored(cantDoAcknowledged: stored.cantDoAcknowledged, locationDecided: stored.locationDecided,
                        locationAllowed: stored.locationAllowed, deferred: stored.deferred, completed: stored.completed)
        attempt = nil
    }

    // MARK: Lens taps (forwarded by AppModel before the conversation sees them)

    /// Returns true when the tap belonged to a setup / self-test frame (it is consumed).
    func handleLensTap(_ action: LensAction, frameId: String) -> Bool {
        let ours = frameId.hasPrefix("nonce:") || frameId.hasPrefix("selftest:")
        guard ours else { return false }
        if action == .confirmSeen {
            confirmedFrames.insert(frameId)
            log.log("setup_lens_confirm", data: ["frame_id": .string(frameId)])
        }
        return true
    }

    // MARK: Test the lens (§11.2)

    func runLensTest() async {
        guard let model else { return }
        begin(.testLens)
        let code = LensSelfTestRun.makeCode()
        lensTestCode = code
        let frame = LensFrames.nonceTest(code: code)
        // Every exit (confirmed, timed out, send refused) gives the display back.
        defer { Task { await model.finishSetupFrames() } }
        let ok = await model.sendSetupFrame(frame)
        log.log("setup_lens_test", data: ["sent": .bool(ok), "frame_id": .string(frame.id)])
        guard ok else {
            // Refused at once ("sent" proves nothing either way, but a refusal is a fact).
            lensTestCode = nil
            fail(.testLens, model.lensAttached ? "The test card couldn't be sent. Wake the glasses and try again."
                                               : "The lens isn't attached. Connect your glasses first.")
            return
        }
        let limit = SetupStep.testLens.timeoutSeconds ?? 30
        if await waitForConfirm(frame.id, seconds: limit) {
            stored.lensNonceConfirmed = true
            stored.lensSkipped = false
            clearAttempt(.testLens)
            lensTestCode = nil
        }
    }

    // MARK: Lens self-test (§11.6, G5)

    func runLensSelfTest() async {
        guard let model, !selfTestRunning else { return }
        guard !model.conversationLive else {
            log.log("lens_self_test", data: ["outcome": "refused_voice_live"])
            return
        }
        selfTestRunning = true
        defer { selfTestRunning = false }
        let code = LensSelfTestRun.makeCode()
        let plan = LensSelfTestRun.plan(code: code, lift: model.settings.experience.lensPosition.lift)
        var run = LensSelfTestRun(items: plan.map(\.0))
        selfTest = run
        for (index, entry) in plan.enumerated() {
            guard !model.conversationLive else { break }
            run.items[index].sent = await model.sendSetupFrame(entry.1)
            selfTest = run
            if run.items[index].sent {
                run.items[index].confirmed = await waitForConfirm(entry.1.id, seconds: Self.selfTestCardWaitSeconds)
                selfTest = run
            }
        }
        run.finished = true
        selfTest = run
        await model.finishSetupFrames()
        log.log("lens_self_test", data: ["sent": .int(run.sentCount), "confirmed": .int(run.confirmedCount),
                                         "total": .int(run.items.count)])
        model.recordSelfTest(run)
    }

    private func waitForConfirm(_ frameId: String, seconds: Double) async -> Bool {
        let deadline = ProbeClock.monoNs() + UInt64(seconds * 1_000_000_000)
        while ProbeClock.monoNs() < deadline {
            if confirmedFrames.contains(frameId) { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return confirmedFrames.contains(frameId)
    }

    // MARK: Test your voice (§11.2)

    func runVoiceTest() async {
        guard let model else { return }
        begin(.testVoice)
        heardSpeech = false
        speechStoppedMonoNs = nil
        let open = await model.talkFromPhone()
        failIfStartRefused(.testVoice, micOpen: open)
    }

    /// The start was refused (pairing, network, rate limit): show its exact message now.
    private func failIfStartRefused(_ step: SetupStep, micOpen: Bool) {
        guard let model, attempt?.step == step, !micOpen, let code = model.conversation.lastStartError else { return }
        fail(step, ConversationController.startFailureText(code, detail: "Couldn't start"))
    }

    /// Voice-state stream from AppModel (every change).
    func voiceChanged(_ v: VoiceState) {
        guard attempt?.step == .testVoice else { return }
        switch v {
        case .hearing:
            heardSpeech = true
            speechStoppedMonoNs = nil
        case .thinking, .working:
            if heardSpeech && speechStoppedMonoNs == nil { speechStoppedMonoNs = ProbeClock.monoNs() }
        case .speaking:
            guard heardSpeech else { return }
            if let t0 = speechStoppedMonoNs {
                stored.voiceLatencyMs = ProbeClock.ms(from: t0, to: ProbeClock.monoNs())
            }
            stored.voiceHeard = true
            clearAttempt(.testVoice)
            log.log("setup_voice_test", data: ["heard": true, "latency_ms": stored.voiceLatencyMs.map { .double($0) } ?? .null])
            // The test is not an until-pause session: close the mic (Aster's answer still plays).
            model?.pauseFromPhone(trigger: .setupVoiceTest)
        default:
            break
        }
    }

    // MARK: Test stopping (§11.2, §11.6 Stop Δt)

    func beginStopTest() async {
        guard let model else { return }
        begin(.testStopping)
        stopTestNote = nil
        // The wearer must be able to ask: open the mic if it is not open (the voice test paused it).
        if !model.conversation.voiceState.micOpen {
            let open = await model.talkFromPhone()
            failIfStartRefused(.testStopping, micOpen: open)
        }
    }

    /// Called by AppModel whenever a Stop is requested (lens, phone, intent), BEFORE the stop
    /// is forwarded. Measures only while Aster is actually speaking.
    func noteStopRequested(evidence: AudioEvidence, speaking: Bool) {
        guard speaking else { return }
        let t0 = ProbeClock.monoNs()
        Task { [weak self] in
            let deadline = t0 + UInt64(Self.stopMeasureWindowSeconds * 1_000_000_000)
            while ProbeClock.monoNs() < deadline {
                if !evidence.playoutActive, evidence.lastPlayoutDrainedMonoNs >= t0 {
                    let ms = ProbeClock.ms(from: t0, to: evidence.lastPlayoutDrainedMonoNs)
                    self?.recordStop(ms: ms)
                    return
                }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            self?.stopNotMeasured()
        }
    }

    private func recordStop(ms: Double) {
        lastStopSilenceMs = ms
        log.log("setup_stop_test", data: ["silence_ms": .double(ms), "in_setup": .bool(attempt?.step == .testStopping)])
        guard attempt?.step == .testStopping else { return }
        stored.stopSilenceMs = ms
        stopTestNote = nil
        clearAttempt(.testStopping)
        model?.pauseFromPhone(trigger: .setupStopTest)
    }

    private func stopNotMeasured() {
        log.log("setup_stop_test", data: ["silence_ms": .null, "reason": "no_drain_evidence"])
        guard attempt?.step == .testStopping else { return }
        stopTestNote = "Aster's playback end couldn't be observed on this build, so nothing was recorded."
        model?.pauseFromPhone(trigger: .setupStopUnmeasured)
    }
}
