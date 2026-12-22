// ConversationController: Talk, calls, reconnect, rotation, pause, end (LENS_EXPERIENCE.md
// §4.1-§4.4, §6.4, §10.1; plan P3-2, P3-3, P3-9, D3, D7). Owner: P3.
//
// - Every start path calls `talk(source:)`. A cold Talk asks AppModel for a session
//   (`onStartRequested` -> AppModel.startVoice -> `start(options:)`); the gate opens when the
//   call is connected (D7). A warm Talk re-opens the gate at once (mic-open earcon).
// - A paused mic never resumes by voice; interruptions resume into PAUSED.
// - Transport loss -> RECONNECTING with the gate open and frames discarded; RetryBackoff
//   2/4/8/16 s, at most 3 per 60 s; then OFFLINE (`MicGate.close(.micLost)`). A new paid call
//   opens only within RECONNECTING after the wearer's Talk, or when the wearer starts one.
//   A pending search is never replayed into the new call.
// - aster-api accepts one voice/call per device every 20 s (`voice_too_soon`, 429). Every
//   reconnect / rotation waits at least until that interval has passed since the last
//   accepted attempt, and a `voice_too_soon` / `voice_busy` refusal is retried, not fatal.
// - A Pause during Connecting / Reconnecting withdraws the Talk (T1): an in-flight call is
//   superseded and closed, and nothing re-arms the gate; the warm clock starts.
// - 55-min silent rotation (or a minute or so before the server's shorter cap) carries a
//   structured summary into the new call.
// - Build B seamless renewal (owner R, docs/BUILD_B_PLAN.md §2.2, §5 R; gap K3): make before
//   break. `RenewalHandover` decides; ~60 s before the cap, at a free floor, the next call is
//   opened in the background (`renewal:"handover"`, a standby peer in RealtimeClient) while the old
//   one keeps talking; at the next free floor (or forced before the server's 10 s overlap or the
//   hard limit ends) the hand-over item + discretion + context + memory go to the new call, the
//   peer / data channel / mic track are swapped in one main-actor step, tasks are handed over
//   (`tools.handOverToRenewedCall()`, never cancelled), and the old call is closed after its
//   playout drained. The mic gate is carried untouched (no earcon, never opened, T1). A failed
//   pre-open is retried at 2 s and 5 s; then today's close-then-open rotation runs (tasks kept);
//   `end(.sessionLimit)` only if that fails too. A server that answers without an overlap (older
//   than Build B) gets the rotation from then on. Logs `conv_renew {phase: preopen | connected |
//   preopen_failed | swap | close | fallback}`. Two peer connections on one audio device is
//   untested on the glasses [HW].
// - r2 fix (review #9): a decline that stands owes no reply, so declined side talk never holds the floor
//   or forces the swap; a decline still being decided holds it and is decided at a forced swap; the new
//   call is asked to answer an unfinished turn only with its words or a cut reply (never blind).
// - Warm time passes with the mic closed -> OFF (call closed, summary kept, lens released).
// - Audio (P4): the call is closed only after the closing earcons are mixed (`drained`, T3).
//   With the mic closed and the wearer's own audio paused by Aster, the audio session is
//   released (`setAudioSuspended(true)` + `yieldToOtherAudio()`, D1(d)) unless a search is
//   pending; an interruption leaves it released (PM 17). The next Talk retakes it
//   (`reclaim()` + `setAudioSuspended(false)`) before the gate opens.
// Big round (owner R; docs/lens-fix/FIX_PLAN.md §1.4, §5.3; BIG_ROUND_PLAN D1-D3):
// - Glasses only: `start` refuses C4 (`phone_mic_not_allowed`); the only automatic cold-start
//   fallback is the one `GlassesOnlyRoute` (owner G) picks, C2 DAT Speech, and only with glasses
//   speech attached (attached silently for it, never by opening Meta AI).
// - HFP comes up only after `glassesGate()` (>= 3 s after a DAT session create / stop, bounded).
// - Voice start: one automatic retry per Talk on a slow / failed upstream (at most 2 attempts),
//   cancelled by a Pause (T1); `connectStage` drives the phone's honest progress words; pacing
//   mirrors the server (`VoicePacing`: only a successful call sets the 20 s interval); failure
//   copy never shows the server's detail.
// Patch M2 (owner K; PATCH_M2_PLAN K6-K9, I-K2, I-K3):
// - K6 (audit E2): the speech-path input unit is kept while paused whenever the app is not active
//   (`BackgroundMicPolicy`), set from the app-lifecycle hook (`appLifecycleChanged`, I-K3). A warm
//   Talk proves capture started (`mic_capture_check`); in the background a failed start closes the
//   gate again quietly with the lens note "Mic needs the phone". "I lost the mic." is spoken once per
//   episode (`MicLostEpisode`).
// - K7 (audit C4): a background task covers an audio session that went inactive mid-conversation
//   (an interruption, or the app leaving the foreground), so the slow reclaim can run.
// - K8 (audit C6, E3): the voice/call exchange is hedged (`ConnectHedge`: a second request after 6 s
//   with the same offer; the first answer wins). `renewCall(reason:cameraEnabled:)` (I-K2) renews the
//   call with new options through the make-before-break hand-over (camera grant, C12).
// - K9 (audit V3): no "Lost you" create after the call was down more than 60 s (`ReconnectLine`).
// Nothing here is hardware-verified.

import AVFoundation
import CallKit
import Foundation
import UIKit

extension ConversationController {
    enum CallKind: String { case cold, reconnect, rotation, fresh }

    enum CallResult: Equatable {
        case ok
        case failed(code: String, retryable: Bool)
    }

    // MARK: Talk (every start path, §6.4)

    /// Deliberate Talk from any start path. Opens the mic only through `MicGate.open(.userTalk)`
    /// (T1). Returns true when the mic is open on return (a cold Talk opens it once connected).
    @discardableResult
    func talk(source: TalkSource) async -> Bool {
        let appState = AppModelAppState.current()
        log.log("conv_talk", data: ["source": .string(source.rawValue), "state": .string(voiceState.logName),
                                    "app_state": .string(appState)])
        addOns.wearerPause = nil   // Quality 25 Oct r3 follow-up (gone): a Talk ends the wearer's own pause
        talkWithdrawn = false
        talkSourceInForce = source
        // Patch M4 wear fix: a Talk is wearer activity; into a live conversation it may also ask for the lens.
        onWearerActivity?("talk_" + source.rawValue, phase != .off && !Self.isEnded(phase))
        // The wearer acts: no automatic resume on top of it. Patch M2 review (K7): Talk also closes a
        // post-`ended` reclaim trickle, so it never lingers into the next interruption.
        if interruptionBook.talk() {
            interruptionReclaimTask?.cancel()
            interruptionReclaimTask = nil
        }
        if lensController?.availability == .hidden {
            // LENS HIDDEN is sticky until the next Talk from a mic-closed state (§4.1).
            lensController?.showLens(source: Self.actionSource(for: source))
        }
        if phase != .off, !Self.isEnded(phase), audio.isYielded {
            // The session was released for the wearer's audio (pause or interruption): retake it.
            // From the background this needs a non-mixable record session to activate, which is
            // documented to fail; until H10 proves otherwise, ask the wearer to open Aster [HW H10].
            if appState != "active", !backgroundReclaimProven {
                log.log("conv_audio_reclaimed", data: ["ok": false, "reason": "background_unproven",
                                                        "source": .string(source.rawValue)])
                earcons?.play(.problem)
                notice = PhoneNotice(id: "open_to_talk", channel: .degraded,
                                     phoneText: "Open Aster on your phone to talk again.", spoken: nil)
                return false
            }
            await waitForGlassesGate(stage: "warm_talk")
            guard await reclaimAudio() else { return false }
            // Build B K6: the "Hey Meta" hand-off timed out while this warm Talk waited for the
            // glasses gate / audio reclaim; the withdrawn Talk never opens the mic.
            if talkWithdrawn {
                talkWithdrawn = false
                log.log("conv_start_withdrawn", data: ["stage": "warm_talk", "source": .string(source.rawValue)])
                return false
            }
        }
        switch phase {
        case .off, .ended:
            pendingTalk = source
            lastStartError = nil
            if let onStartRequested {
                await onStartRequested()
            } else if let lastOptions {
                await start(options: lastOptions)
            }
            return gate.isOpen
        case .offline:
            // Try again / Talk after OFFLINE: a reconnect the wearer started.
            reconnectBackoff.reset()
            problemPlayedForDrop = false
            openGateOnConnect = true
            closedAs = .standby
            await attemptReconnect(userStarted: true)
            return gate.isOpen
        case .connecting:
            openGateOnConnect = true
            closedAs = .standby
            return gate.isOpen
        case .reconnecting:
            // The earlier Talk still stands. A Talk while a cold start is retrying (the gate has
            // never opened) re-arms the open-on-connect instead of opening a mic with no call.
            if !gate.isOpen {
                if channelOpen {
                    guard await ensureGlassesRouteForTalk(stage: "talk_reconnecting") else { return false }
                    gate.open(.userTalk)
                    guard await verifyCaptureAfterTalk(stage: "talk_reconnecting", source: source) else { return false }
                } else { openGateOnConnect = true; closedAs = .standby }
            }
            return gate.isOpen
        case .live:
            if gate.isOpen { return true }
            if callDead {
                // The call dropped while paused: this Talk is the wearer starting a reconnect.
                openGateOnConnect = true
                reconnectBackoff.reset()
                await attemptReconnect(userStarted: true)
                return gate.isOpen
            }
            if let topic = history?.current?.topic, !topic.isEmpty {
                resumedChip = (LensText.cutAtWord(topic, limit: LensBudget.chipTopic).text, now + LensTiming.resumedChip)
            }
            guard await ensureGlassesRouteForTalk(stage: "talk_live") else { return false }
            closedAs = .standby
            gate.open(.userTalk)
            // Patch M2 K6: the mic is open only once capture really started (E2: background starts fail).
            guard await verifyCaptureAfterTalk(stage: "talk_live", source: source) else { return false }
            return gate.isOpen
        }
    }

    /// Foundation patch F2-2: a Talk whose glasses route does not hold first tries ONE guarded re-selection of the
    /// glasses input (mic closed, capture stopped, verified; then the cold-start route path once), and only then
    /// refuses with the route-lost card (`micRouteAllowsOpen`). Logged `conv_route_reselect`.
    func ensureGlassesRouteForTalk(stage: String) async -> Bool {
        let config = options?.audioConfig
        let holds = config.map { audio.expectedRouteHolds(for: $0, audio.snapshot()) } ?? false
        if GlassesOnlyRoute.micMayOpen(config: config?.rawValue, routeHolds: holds) { return true }
        if await recoverGlassesRoute(trigger: stage) { return true }
        return micRouteAllowsOpen(stage: stage)
    }

    /// F2-2: the guarded re-selection (Talk or a `donned` reading). Never opens the mic. Returns whether the glasses
    /// route holds afterwards; clears `pausedForRouteLoss` when it does.
    @discardableResult
    func recoverGlassesRoute(trigger: String) async -> Bool {
        if let running = routeReselectTask { return await running.value }
        guard phase == .live, let config = options?.audioConfig else { return false }
        // F2 review fix: never take the session back from the wearer's audio here (the Talk path reclaims first).
        if audio.isYielded {
            log.log("conv_route_reselect", data: ["trigger": .string(trigger), "step": "refuse", "why": "audio_yielded",
                                                  "cfg": .string(config.rawValue)])
            return false
        }
        let holds = audio.expectedRouteHolds(for: config, audio.snapshot())
        let decision = RouteReselectPolicy.step(config: config.rawValue, routeHolds: holds, micOpen: gate.isOpen,
                                                glassesInputListed: audio.listedGlassesInput(for: config) != nil,
                                                lastAttemptAt: routeReselectAt, now: now)
        log.log("conv_route_reselect", data: ["trigger": .string(trigger), "step": .string(decision.step.rawValue),
                                              "why": .string(decision.why), "cfg": .string(config.rawValue)])
        switch decision.step {
        case .none:
            noteGlassesRouteBack(trigger: trigger)
            return true
        case .refuse:
            return false
        case .reselect:
            break
        }
        routeReselectAt = now
        let gen = generation
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            // F2 review fix (FIX_PLAN §1.4): the re-selection raises HFP, so it waits for the glasses gate first (a lens
            // create in flight, `talkLensCreatePending`, or a DAT transition < 3 s ago), like the warm Talk does.
            await self.waitForGlassesGate(stage: "route_reselect")
            guard gen == self.generation, self.phase == .live, !self.gate.isOpen, !self.audio.isYielded else {
                self.log.log("conv_route_reselect", data: ["trigger": .string(trigger), "step": "result", "branch": "abandoned",
                                                           "ok": false])
                return false
            }
            // Capture stopped while the input changes (PM 5: never re-select under a running capture).
            let wasSuspended = self.audioIOSuspended
            if !wasSuspended { await self.suspendAudioIO(true) }
            var branch = "reselect"
            var ok = await self.audio.reselectGlassesInput(for: config)
            if !ok, gen == self.generation, self.phase == .live, !self.gate.isOpen {
                branch = "cold_path"
                ok = await self.audio.reconfigureFresh(for: config)
            }
            if !wasSuspended { await self.suspendAudioIO(false) }
            ok = ok && self.audio.expectedRouteHolds(for: config, self.audio.snapshot())
            self.log.log("conv_route_reselect", data: ["trigger": .string(trigger), "step": "result",
                                                       "branch": .string(branch), "ok": .bool(ok),
                                                       "route": self.audio.snapshot().asJSON()])
            if ok { self.noteGlassesRouteBack(trigger: trigger) }
            return ok
        }
        routeReselectTask = task
        let ok = await task.value
        routeReselectTask = nil
        return ok && gen == generation
    }

    /// F2-2: the glasses route holds again: the route-loss pause no longer blocks the next Talk.
    private func noteGlassesRouteBack(trigger: String) {
        routeSettledFrom = now
        guard pausedForRouteLoss else { return }
        pausedForRouteLoss = false
        log.log("conv_route_restored", data: ["trigger": .string(trigger)])
        refreshVoiceState()
    }

    /// F2-2: the glasses read `donned` again: with the mic closed after a route loss, re-select the glasses input now so
    /// the next Talk opens at once. Never opens the mic (T1).
    func glassesDonnedRouteCheck() {
        // F2 review fix: not while the session is yielded to the wearer's audio, and not from the background until a
        // background activation is proven [HW H10] (the same rule as Talk and `releaseAudioForWearer`).
        guard RouteReselectPolicy.donMayReselect(phaseLive: phase == .live, micOpen: gate.isOpen,
                                                 pausedForRouteLoss: pausedForRouteLoss, audioYielded: audio.isYielded,
                                                 appActive: AppModelAppState.current() == "active",
                                                 backgroundReclaimProven: backgroundReclaimProven) else { return }
        Task { @MainActor [weak self] in _ = await self?.recoverGlassesRoute(trigger: "donned") }
    }

    /// Glasses only (AGENTS.md; review fix): before the WebRTC mic reopens, the configured
    /// glasses route must still hold. If the glasses' HFP input dropped while paused and the
    /// `.playAndRecord` session fell back to the built-in mic, the mic stays closed: paused for
    /// route loss, with the route-lost card and notice. C2 has no WebRTC mic and passes.
    func micRouteAllowsOpen(stage: String) -> Bool {
        let config = options?.audioConfig
        let holds = config.map { audio.expectedRouteHolds(for: $0, audio.snapshot()) } ?? false
        if GlassesOnlyRoute.micMayOpen(config: config?.rawValue, routeHolds: holds) { return true }
        log.log("conv_mic_open_refused", data: ["stage": .string(stage), "why": "route_check",
                                                "cfg": .string(config?.rawValue ?? "-"), "route": audio.snapshot().asJSON()])
        pausedForRouteLoss = true
        memoStopIfRecording(.interrupted)   // glasses only: never the fallback mic (review fix)
        if gate.isOpen {
            pauseMic(cause: .routeLost)
        } else {
            closedAs = .paused(.routeLost)
            refreshVoiceState()
        }
        presentRouteLost()
        return false
    }

    /// The route-lost lens card and phone notice (shared by the live route check and Talk).
    func presentRouteLost() {
        Task { @MainActor [weak self] in
            _ = await self?.lensController?.presentAppCard(
                .problem(glyph: .exclamationCircle, fact: "Mic route lost", wayOut: "Pinch Talk when it's back"),
                rail: LensRail(.micOff, primary: .talk))
        }
        notice = PhoneNotice(id: "route_lost", channel: .degraded, phoneText: "Audio route lost. Talk again when it is back.", spoken: nil)
    }

    static func actionSource(for source: TalkSource) -> ActionSource {
        switch source {
        case .lensPinch, .retryMic, .tryAgain: return .lens
        case .actionButton, .siri, .shortcut: return .intent
        case .liveActivity: return .liveActivity
        case .phoneApp: return .phone
        case .voiceInvocation: return .system
        case .bandTalk: return .band
        }
    }

    // MARK: Cold start (AppModel.startVoice)

    /// Starts a conversation: configure audio -> connect via aster-api -> open the gate (D7).
    /// One call to `voice/call` per invocation; a failed cold call is retried only through the
    /// RECONNECTING rules (it follows the wearer's Talk).
    func start(options: VoiceCallOptions) async {
        guard phase == .off || isEndedPhase else { return }
        if talkWithdrawn { return abandonStart(stage: "before_start") }
        if let closing = pendingClose {
            // The previous call is still playing its closing earcons (T3); wait (bounded) for it.
            // A Pause in this window withdraws the Talk (pauseMic clears openGateOnConnect).
            phase = .connecting(startedAt: now)
            openGateOnConnect = true
            closedAs = .standby
            refreshVoiceState()
            await closing.value
            guard case .connecting = phase else { return }   // ended while waiting
            if talkWithdrawn || !openGateOnConnect { return abandonStart(stage: "pending_close") }
        }
        let source = pendingTalk ?? .phoneApp
        pendingTalk = nil
        lastStartError = nil
        lastEndReason = nil
        // Patch A2: memory auto, pictures and the VAD preset ride on the options (owner X1).
        let options = a2Options(options)
        self.options = options
        lastOptions = options
        // Memory v2 (BUILD_PLAN §2): the path is fixed for the conversation's calls at the cold start;
        // a v1 retry on an older server keeps the vault as the store (§4.1).
        tools.memoryPath = Self.memoryPath(for: options)
        beginConversationIfNeeded()
        phase = .connecting(startedAt: now)
        openGateOnConnect = true
        closedAs = .standby
        startTicker()
        refreshVoiceState()
        log.log("conv_session_start", data: ["cfg": .string(options.audioConfig.rawValue), "model": .string(options.model.wireValue),
                                             "vad": .string(options.vad.wireValue), "source": .string(source.rawValue)])
        coldAttempts = 0
        coldRetrying = false
        coldStartBeganAt = now
        // Glasses only (AGENTS.md; BIG_ROUND_PLAN D3): a conversation never runs on the phone mic.
        // C4 stays a Probe measurement config only.
        guard GlassesOnlyRoute.isConversationRoute(options.audioConfig.rawValue) else {
            log.log("conv_start_error", data: ["stage": "route", "code": .string(GlassesOnlyRoute.refusalCode)])
            return failStart(code: GlassesOnlyRoute.refusalCode, detail: "Aster talks only through your glasses")
        }
        guard api.hasValidDevice else { return failStart(code: "not_paired", detail: "Pair this phone first") }
        if options.audioConfig == .c2 && !speech.isAttached {
            log.log("conv_start_error", data: ["stage": "speech", "error": "no_glasses_speech"])
            return failStart(code: "no_glasses_speech", detail: "Glasses speech unavailable")
        }
        let gen = generation
        if options.audioConfig.usesWebRTCMic {
            let granted = await audio.requestRecordPermission()
            guard gen == generation else { return }
            guard granted else { return failStart(code: "mic_permission", detail: "Allow microphone access") }
        }
        // FIX_PLAN §1.4: HFP must not come up within 3 s of a DAT session create / stop.
        await waitForGlassesGate(stage: "cold_talk")
        guard gen == generation else { return }
        if talkWithdrawn { return abandonStart(stage: "glasses_gate") }
        do {
            _ = try await audio.configure(for: options.audioConfig)
            routeSettledFrom = now
        } catch {
            guard gen == generation else { return }
            let appState = AppModelAppState.current()
            var code = Self.audioErrorCode(error)
            if appState != "active", case AudioRouteError.session = error { code = "background_activation" }
            log.log("conv_start_error", data: ["stage": "audio", "error": .string(String(describing: error)),
                                               "app_state": .string(appState), "code": .string(code)])
            // G1 / PM 1: the configured route did not come up. Fall back once, automatically, to the
            // route `GlassesOnlyRoute` picks (owner G: glasses paths only, C2 DAT Speech when
            // glasses speech is attached), and say so [HW H0, V3].
            var speechReady = speech.isAttached
            if !speechReady,
               GlassesOnlyRoute.coldStartFallback(from: options.audioConfig.rawValue, code: code, glassesSpeechAttached: true)
                == AudioConfig.c2.rawValue {
                speechReady = await attachGlassesSpeechSilently?() ?? false
                guard gen == generation else { return }
            }
            guard let target = GlassesOnlyRoute.coldStartFallback(from: options.audioConfig.rawValue, code: code,
                                                                  glassesSpeechAttached: speechReady)
                    .flatMap(AudioConfig.init(rawValue:)),
                  await fallBackToRoute(target, from: options, code: code, gen: gen) else {
                guard gen == generation else { return }
                return failStart(code: code, detail: "Audio route not ready")
            }
        }
        guard gen == generation else { return }
        // A Pause before the call request went out withdraws the Talk: no paid call.
        if talkWithdrawn { return abandonStart(stage: "before_call") }
        var result = await openCall(kind: .cold)
        coldAttempts = 1
        // D2: one automatic retry per Talk on a slow / failed upstream (or a pacing refusal),
        // only while the wearer's Talk is still in force. A Pause or Cancel stops it (T1).
        while case .failed(let code, _) = result, code != "superseded",
              VoicePacing.shouldRetry(code: code, status: lastCallErrorStatus, attemptsSoFar: coldAttempts,
                                      talkInForce: coldTalkInForce) {
            let wait = max(VoicePacing.retryDelay, voiceCallIntervalRemaining())
            guard wait <= VoicePacing.successInterval + VoicePacing.margin else { break }
            coldRetrying = true
            refreshVoiceState()
            log.log("conv_call_retry", data: ["code": .string(code), "attempt": .int(coldAttempts + 1),
                                              "wait_s": .double(wait)])
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard coldTalkInForce else { break }
            realtime.close()
            result = await openCall(kind: .cold)
            coldAttempts += 1
        }
        coldRetrying = false
        switch result {
        case .ok:
            scheduleRouteCheck(trigger: "post_connect")
        case .failed(let code, let retryable):
            if code == "superseded" { return }
            // A Cancel / End during the retry wait already moved the session on.
            guard case .connecting = phase else { refreshVoiceState(); return }
            if talkWithdrawn, retryable, phase != .off {
                // Paused while the first call was connecting: no paid retries. The session stays
                // PAUSED (warm clock running); the next Talk reconnects.
                log.log("conv_start_error", data: ["stage": "connect_after_pause", "code": .string(code)])
                callDead = true
                channelOpen = false
                phase = .live
                refreshVoiceState()
                return
            }
            if retryable, phase != .off {
                // D2: the attempts for this Talk are spent. OFFLINE with Try again on the lens
                // (a wearer's Talk starts the next attempt); the phone says what happened.
                carryOver = nil
                coldStartBeganAt = nil
                goOffline(code: code)
            } else {
                failStart(code: code, detail: code == "mic_permission" ? "Allow microphone access" : "Could not connect")
            }
        }
    }

    /// The wearer's cold Talk still stands: not withdrawn by a Pause, still connecting.
    var coldTalkInForce: Bool {
        guard case .connecting = phase else { return false }
        return !talkWithdrawn && openGateOnConnect
    }

    /// FIX_PLAN §1.4: waits (<= 3 s) until the last DAT session create / stop is 3 s old before
    /// HFP comes up. Logs `conv_hfp_gate_wait_ms`.
    func waitForGlassesGate(stage: String) async {
        guard let gate = glassesGate else { return }
        let waited = await gate()
        if waited > 0 { log.log("conv_hfp_gate_wait_ms", data: ["ms": .double(waited), "stage": .string(stage)]) }
    }

    /// The configured route failed at a cold start: configure `target` (chosen by the pure
    /// `GlassesOnlyRoute`, owner G) instead, once. Returns true when the session now uses it.
    /// Coordinator seam (BIG_ROUND_PLAN §3): G decides the target; R owns this file.
    private func fallBackToRoute(_ target: AudioConfig, from options: VoiceCallOptions, code: String, gen: Int) async -> Bool {
        guard gen == generation else { return false }
        // Glasses only (D3): never the phone mic, whatever a policy returns; C2 needs speech.
        guard GlassesOnlyRoute.isConversationRoute(target.rawValue) else {
            log.log("conv_route_fallback", data: ["to": .string(target.rawValue), "refused": .string(GlassesOnlyRoute.refusalCode)])
            return false
        }
        if target == .c2, !speech.isAttached {
            log.log("conv_route_fallback", data: ["to": "C2", "refused": "no_glasses_speech"])
            return false
        }
        // Every option survives the route change (BUILD_PLAN decision 10): camera and memory v2 too.
        // Patch A2: a copy, so memory auto, images and the VAD preset survive too; Build B: the task board
        // session survives the route change, but a route fallback is never a renewal.
        var fallback = options.with(audioConfig: target)
        fallback.renewalHandover = false
        log.log("conv_route_fallback", data: ["from": .string(options.audioConfig.rawValue), "to": .string(target.rawValue),
                                              "code": .string(code)])
        do {
            _ = try await audio.configure(for: target)
            routeSettledFrom = now
        } catch {
            log.log("conv_start_error", data: ["stage": "audio_fallback", "error": .string(String(describing: error)),
                                               "code": .string(Self.audioErrorCode(error))])
            return false
        }
        guard gen == generation else { return false }
        self.options = fallback
        if let text = GlassesOnlyRoute.fallbackNotice(to: target.rawValue) {
            notice = PhoneNotice(id: "route_fallback_\(target.rawValue.lowercased())", channel: .status,
                                 phoneText: text, spoken: nil)
        }
        refreshVoiceState()
        return true
    }

    /// The wearer withdrew a cold Talk before any call request was sent: back to OFF quietly
    /// (no problem earcon: nothing failed).
    private func abandonStart(stage: String) {
        log.log("conv_start_withdrawn", data: ["stage": .string(stage)])
        generation += 1
        callInFlight = false
        talkWithdrawn = false
        talkSourceInForce = nil
        pendingTalk = nil
        openGateOnConnect = false
        if options != nil { audio.deactivate() }
        options = nil
        channelOpen = false
        if let h = history, let cur = h.current, cur.lines.isEmpty { h.delete(cur.id) } else if conversationOpen { history?.end() }
        conversationOpen = false
        phase = .off
        closedAs = .standby
        stopTicker()
        Task { @MainActor [weak self] in await self?.lensController?.conversationDidEnd() }
        refreshVoiceState()
    }

    func beginConversationIfNeeded() {
        guard !conversationOpen else { return }
        conversationOpen = true
        // Each conversation counts its own warm and window time: nothing carries over from the last.
        warmClock.reset()
        windowClock.micOpened(at: now)
        sideTalkItemIds.removeAll()
        answeredItemIds.removeAll()
        // Next phone build (early crash hunt, addressing-1): the addressing book is this conversation's too (its turns and
        // the words they carried, its declines, its bare name): nothing of the last one is decided or said in this one.
        addressingBook = AddressingTurnBook()
        currentInputItemId = nil
        lensLossLineHeld = false
        heldSpokenNotice = nil
        history?.begin()
        recentContextReset()
        resetMemoryConversation()
        transcript.removeAll()
        lensCaptions.removeAll()
        turns.removeAll()
        loggedTurnIndex = 0
        lastSnapshot = nil
        reconnectBackoff.reset()
        tools.sessionRenewed(keepMemoryContext: false)
        // Patch M2 K6/K7/K9: per-conversation bookkeeping and the app-lifecycle hook.
        sessionM2.micLost.reset()
        sessionM2.callLostAt = nil
        // Wave 2 capture C8 (critique B1): a capture belongs to its conversation, never to one call: a result read for the
        // last one waits on the phone instead of going up in this one.
        addOns.capture.conversationEpoch += 1
        installAppLifecycleHook()
        Task { @MainActor [weak self] in await self?.lensController?.conversationWillBegin() }
    }

    // MARK: Calls

    /// Opens a new Realtime call (cold, reconnect, rotation, fresh). Closes the previous one first.
    func openCall(kind: CallKind, memoryV2Retried: Bool = false, handover: Bool = false) async -> CallResult {
        guard var callOptions = options else { return .failed(code: "no_options", retryable: false) }
        // Review fix: a close-then-open that replaces a call the server is already hanging up after an
        // accepted hand-over is itself a hand-over call (the server exempts it from the 20 s interval).
        if handover { callOptions.renewalHandover = true }
        let options = callOptions
        generation += 1
        let gen = generation
        callInFlight = true
        defer { if gen == generation { callInFlight = false } }
        discardRenewal(reason: "open_call_" + kind.rawValue)
        if kind != .cold {
            // The old call must not answer anything any more (and is never replayed into the new one).
            // Build B (B-D5, R4): a renewal keeps the tasks (phone-side HTTP work) and their numbers;
            // a reconnect or a fresh call still ends them.
            if kind == .rotation { tools.handOverToRenewedCall() } else { tools.cancelAll() }
            realtime.close()
        }
        channelOpen = false
        resetResponseBookkeeping()
        realtime.vadPreset = options.vad
        // The capture track is created with the call; the gate is re-applied right after connect.
        realtime.micTrackWanted = options.audioConfig.usesWebRTCMic
        let api = self.api
        let outcome = CallOutcomeBox()
        let log = self.log
        // Patch M2 K8: hedge only while this attempt is still the one the conversation wants.
        let stillWanted: @MainActor @Sendable () -> Bool = { [weak self] in self?.hedgeStillWanted(generation: gen) ?? false }
        let mayHedge: @Sendable () async -> Bool = { await stillWanted() }
        // Patch M2 review (hedge race): one id for this connect, shared by both hedge legs, so the server never
        // lets the slower leg replace the call this phone is about to use.
        let connectAttempt = "c" + UUID().uuidString
        let exchange: SDPExchange = { offer in
            let t0 = ProbeClock.monoNs()
            outcome.set(exchangeStartNs: t0)
            do {
                let won = try await ConnectHedge.run(after: ConnectHedge.hedgeAfter, mayHedge: mayHedge, onHedge: {
                    log.log("conv_call_hedge", data: ["phase": "started", "kind": .string(kind.rawValue),
                                                      "after_s": .double(ConnectHedge.hedgeAfter)])
                }, attempt: { _ in try await api.voiceCall(sdpOffer: offer, options: options, connectAttempt: connectAttempt) })
                let answer = won.value
                outcome.set(exchangeMs: ProbeClock.ms(from: t0, to: ProbeClock.monoNs()))
                outcome.set(instructions: answer.instructions)
                outcome.set(applied: answer.applied)
                if won.hedged {
                    log.log("conv_call_hedge", data: ["phase": "won", "kind": .string(kind.rawValue),
                                                      "winner": .string(won.index == 0 ? "first" : "hedge"),
                                                      "ms": .double(ProbeClock.ms(from: t0, to: ProbeClock.monoNs()))])
                }
                return answer.sdpAnswer
            } catch let error as AsterAPIError {
                outcome.set(error: error)
                outcome.set(exchangeMs: ProbeClock.ms(from: t0, to: ProbeClock.monoNs()))
                throw error
            }
        }
        log.log("conv_call_begin", data: ["kind": .string(kind.rawValue)])
        let answer: SDPAnswer
        do {
            answer = try await realtime.connect(sdpExchange: exchange)
        } catch {
            noteVoiceCallExchange(outcome)
            guard gen == generation else { return .failed(code: "superseded", retryable: false) }
            let apiError = outcome.error
            var data: [String: JSONValue] = ["stage": "connect", "kind": .string(kind.rawValue),
                                             "error": .string(String(describing: error))]
            if let apiError { data["status"] = .int(apiError.status); data["code"] = .string(apiError.code) }
            if let ms = outcome.exchangeMs { data["exchange_ms"] = .double(ms) }
            log.log("conv_start_error", data: data)
            if apiError == nil { lastCallErrorStatus = 0 }
        if let apiError, [401, 403].contains(apiError.status),
               ["assistant_pair_required", "device_required"].contains(apiError.code) {
                onDeviceAuthInvalid?()
            }
            if let apiError, !memoryV2Retried, Self.isMemoryV2Refusal(apiError, options: options) {
                // MEMORY_SPEC §4.1: an older server refuses memory:"v2" -> one retry without it. The
                // vault stays the store; the session gets today's tools and prompt.
                self.options?.memoryV2 = false
                lastOptions?.memoryV2 = false
                log.log("memory_v2_refused", data: ["kind": .string(kind.rawValue)])
                return await openCall(kind: kind, memoryV2Retried: true, handover: handover)
            }
            let code = apiError?.code ?? Self.realtimeErrorCode(error)
            return .failed(code: code, retryable: Self.isRetryable(apiError))
        }
        noteVoiceCallExchange(outcome)
        guard gen == generation else {
            realtime.close()
            return .failed(code: "superseded", retryable: false)
        }
        callId = answer.callId
        sessionStart = now
        sessionM2.callLostAt = nil
        applyBackgroundMicPolicy(reason: "connected")
        let serverLimit = Double(answer.maxSessionSeconds ?? 900)
        sessionLimitSeconds = min(max(serverLimit, 60), hardSessionCapSeconds)
        baseInstructions = outcome.instructions
        // Patch A2 (M10): an old server's free fallback (VAD preset, memory mode, images) is what this session
        // runs with; later session.updates use it too.
        // Merge A1/A2: `renewal` is per call (a hand-over call), never a session option, so it is not adopted;
        // a dropped `tasks` (an A2-only server) is (the refusal is also remembered for this app run).
        if var applied = outcome.applied {
            applied.renewalHandover = self.options?.renewalHandover ?? false
            if applied != self.options {
                self.options = applied
                lastOptions = applied
                realtime.vadPreset = applied.vad
            }
        }
        channelOpen = true
        callDead = false
        phase = .live
        startTicker()
        firstInboundRouteChecked = false
        // Quiet mode (docs/DISCRETION_SPEC.md §1): the session.update goes before the mic opens,
        // so the first answer of a quiet session is already text-only.
        resetAppliedDiscretion()
        applyDiscretion(reason: "connect")
        // Patch M2 review (C7): session.created may have arrived while connecting (applyLensHonesty needs .live):
        // re-apply the lens-down tool removal now. Without a catalog yet, its session.created will.
        addOns.lensToolsRemoved = false
        applyLensHonesty(reason: "connect")
        deliverPendingQuietCard()
        if openGateOnConnect, !gate.isOpen, !talkWithdrawn {
            openGateOnConnect = false
            if micRouteAllowsOpen(stage: "open_on_connect") { gate.open(.userTalk) }
        }
        openGateOnConnect = false
        gate.syncTrack()
        if !gate.isOpen {
            // Connected with the mic closed (a Pause during Connecting, or a rotation while
            // paused): the warm time counts from here unless it already runs.
            warmClock.micClosed(at: now)
        }
        applyHalfDuplexTurnDetection()
        if options.audioConfig == .c2 {
            speech.setMuted(!gate.isOpen)
            if gate.isOpen { speech.start() }
        }
        if let carryOver, kind != .fresh { tools.inject(carryOver) }
        carryOver = nil
        lastContextKey = nil
        sendContextNow()
        memoryAfterConnect(kind: kind)
        sendRecentContext(kind: RecentContextKind(kind))
        fastAnswersConnected(kind: kind)   // W2 fast answers FA1-6: a new call (not a renewal's) starts with no spec
        log.log("conv_connected", data: ["kind": .string(kind.rawValue), "call_id": answer.callId.map { .string($0) } ?? .null,
                                         "limit_s": .double(sessionLimitSeconds), "instructions": .bool(baseInstructions != nil),
                                         "instructions_sha": InstructionsDigest.sha12(baseInstructions).map { .string($0) } ?? .null,
                                         "exchange_ms": outcome.exchangeMs.map { .double($0) } ?? .null,
                                         "route": audio.snapshot().asJSON()])
        refreshVoiceState()
        if !gate.isOpen { releaseAudioForWearer(reason: "connected_mic_closed") }
        return .ok
    }

    /// §5 / G6: on a route whose echo test failed, voice barge-in is off: the server's VAD
    /// must not cancel Aster's reply because it hears Aster's own voice. Pinch Stop still works.
    /// s1025 r2 (item 2): a new call during the hold after Aster's own echo was heard keeps it off too.
    func applyHalfDuplexTurnDetection() {
        guard let options, channelOpen, halfDuplexNow else { return }
        let detection = DiscretionPolicy.turnDetection(preset: options.vad, whisper: appliedWhisper, interruptResponse: false)
        let session: [String: JSONValue] = ["audio": ["input": ["turn_detection": detection]]]
        do {
            try realtime.sendEvent(.sessionUpdate(session: session))
            log.log("conv_half_duplex", data: ["interrupt_response": false, "cfg": .string(options.audioConfig.rawValue)])
        } catch {
            log.log("rt_send_error", data: ["type": "session.update", "error": .string(String(describing: error))])
        }
    }

    /// Mirrors the server's pacing (BIG_ROUND_PLAN D2): a successful exchange sets the 20 s
    /// interval (from when the request went out); a failed or cancelled attempt does not; a
    /// `voice_too_soon` waits one full interval from now.
    private func noteVoiceCallExchange(_ outcome: CallOutcomeBox) {
        guard let startNs = outcome.exchangeStartNs else { return }   // the request never went out
        if let e = outcome.error {
            lastCallErrorStatus = e.status
            voicePacing.noteFailure(code: e.code, status: e.status, at: now)
            return
        }
        lastCallErrorStatus = 0
        voicePacing.noteSuccess(at: Double(startNs) / 1e9)
    }

    /// Seconds until aster-api accepts another voice/call from this device (0 = now).
    func voiceCallIntervalRemaining(at t: Double? = nil) -> Double {
        voicePacing.remaining(at: t ?? now)
    }

    /// Transport errors and 502/503/504 are retryable; so are the server's pacing refusals
    /// (`voice_too_soon`, `voice_busy`), which the reconnect schedule waits out.
    static func isRetryable(_ apiError: AsterAPIError?) -> Bool {
        guard let apiError else { return true }
        if [0, 502, 503, 504].contains(apiError.status) { return true }
        return pacingRefusals.contains(apiError.code)
    }

    static let pacingRefusals: Set<String> = ["voice_too_soon", "voice_busy"]

    /// The server refused the call body and memory v2 was asked for (an older server, §4.1).
    static func isMemoryV2Refusal(_ error: AsterAPIError, options: VoiceCallOptions) -> Bool {
        MemorySessionPolicy.retryWithoutV2(status: error.status, code: error.code, memoryV2: options.memoryV2,
                                           alreadyRetried: false)
    }

    private func failStart(code: String, detail: String) {
        coldStartBeganAt = nil
        coldRetrying = false
        generation += 1
        realtime.close()
        audio.deactivate()
        options = nil
        channelOpen = false
        openGateOnConnect = false
        lastStartError = code
        lastEndReason = "start_failed:" + code
        if let h = history, let cur = h.current, cur.lines.isEmpty { h.delete(cur.id) } else { history?.end() }
        conversationOpen = false
        phase = .off
        stopTicker()
        earcons?.play(.problem)
        notice = PhoneNotice(id: "start_failed:" + code, channel: .failed,
                             phoneText: Self.startFailureText(code, detail: detail), spoken: nil)
        Task { @MainActor [weak self] in await self?.lensController?.conversationDidEnd() }
        refreshVoiceState()
    }

    /// Phone copy for a failed start (FIX_PLAN §4.4, §5.3): the pure `VoiceStartCopy`. The
    /// server's `detail` is never shown (it can carry upstream wording).
    static func startFailureText(_ code: String, detail: String) -> String {
        VoiceStartCopy.failureText(code)
    }

    /// OFFLINE wording: names the actual cause, never "check signal" for a server refusal.
    static func offlineText(_ code: String) -> (phone: String, fact: String, wayOut: String) {
        switch code {
        case "cancelled_by_wearer": return ("Stopped connecting. Try again when you're ready.", "Stopped connecting", "Try again when ready")
        case "voice_too_soon", "voice_busy": return ("Aster needs a few seconds. Try again shortly.", "Aster needs a moment", "Try again shortly")
        case "voice_hourly_limit": return ("You've reached this hour's voice limit. Try again later.", "Hourly limit reached", "Try again later")
        case "voice_daily_limit": return ("Voice has reached today's limit. Try again tomorrow.", "Daily limit reached", "Try again tomorrow")
        case "voice_disabled", "not_configured": return ("Voice is turned off on Aster's server.", "Voice is off", "Server setting")
        case "assistant_pair_required", "device_required": return ("This phone needs to be paired again.", "Pairing needed", "Pair on the phone")
        case "upstream_slow", "upstream_timeout", "timeout":
            return ("The voice service is slow right now. Talk to try again.", "Voice is slow", "Try again shortly")
        case "upstream_error", "internal_error", "upstream_no_call_id":
            return ("The voice service had a problem. Talk to try again.", "Voice didn't start", "Try again shortly")
        default: return ("Can't reach Aster. Check phone signal.", "Can't reach Aster", "Check phone signal")
        }
    }

    // MARK: Reconnect (§4.1 RECONNECTING / OFFLINE, §4.4, §9.4)

    /// The voice transport dropped (data channel / ICE / peer connection).
    func transportLost(reason: String, mayRecover: Bool) {
        guard phase == .live, !callDead else { return }
        // Build B renewal: the old call may end (server overlap, its cap) while the next one exists.
        switch RenewalHandover.oldCallLost(preOpenInFlight: renewal.preOpenInFlight,
                                           nextReady: renewal.ready != nil && realtime.standbyReady) {
        case .swapNow:
            log.log("conv_renew", data: ["phase": "old_lost", "reason": .string(reason), "next": "ready"])
            swapToRenewedCall(at: now, forced: true, why: "old_lost")
            return
        case .awaitNext:
            if !renewal.oldLost {
                log.log("conv_renew", data: ["phase": "old_lost", "reason": .string(reason), "next": "connecting"])
            }
            renewal.oldLost = true
            channelOpen = false   // owed work is held (toolRouterIsHeld) until the next call is in
            refreshVoiceState()
            return
        case .transportLost:
            // Review fix: the old call a failed hand-over doomed is gone; this is the renewal, not a drop:
            // close-then-open as a hand-over call with the tasks kept (never `cancelAll`).
            if renewal.doomedDeadline != nil, gate.isOpen || !warmClock.expired(now: now), !callInFlight {
                log.log("conv_renew", data: ["phase": "fallback", "why": "doomed_lost", "reason": .string(reason)])
                renewal.doomedDeadline = nil
                channelOpen = false
                refreshVoiceState()
                Task { @MainActor [weak self] in await self?.rotate(kind: .rotation, handover: true) }
                return
            }
            discardRenewal(reason: "transport_lost")
        }
        log.log("conv_transport_lost", data: ["reason": .string(reason), "mic_open": .bool(gate.isOpen)])
        if sessionM2.callLostAt == nil { sessionM2.callLostAt = now }
        channelOpen = false
        if !gate.isOpen {
            // No Talk is in force: no paid reconnect until the wearer's next Talk.
            callDead = true
            carryOver = buildCarryOver(cancelledSearch: tools.searchPending ? tools.searchQuery : nil)
            tools.cancelAll()
            realtime.close()
            refreshVoiceState()
            return
        }
        if !problemPlayedForDrop {
            problemPlayedForDrop = true
            earcons?.play(.problem)
        }
        if carryOver == nil { carryOver = buildCarryOver(cancelledSearch: tools.searchPending ? tools.searchQuery : nil) }
        phase = .reconnecting(attempt: 1, of: reconnectBackoff.maxPerWindow)
        refreshVoiceState()
        scheduleReconnect(afterFailure: nil, naturalRecovery: mayRecover)
    }

    /// Schedules the next attempt with the backoff, or gives up (OFFLINE). Never earlier than
    /// the server's per-device interval since the last accepted attempt.
    func scheduleReconnect(afterFailure code: String?, naturalRecovery: Bool = false) {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectTimerPending = false
        guard let backoff = reconnectBackoff.nextDelay(now: now) else {
            goOffline(code: code ?? "reconnect_exhausted")
            return
        }
        let attempt = reconnectBackoff.attempts.count
        let delay = max(backoff, voiceCallIntervalRemaining())   // VoicePacing (D2)
        scheduleAttempt(attempt: attempt, delay: delay, naturalRecovery: naturalRecovery)
    }

    /// Runs `runReconnect(attempt:)` after `delay` (the slot was already taken).
    private func scheduleAttempt(attempt: Int, delay: Double, naturalRecovery: Bool) {
        phase = .reconnecting(attempt: attempt, of: reconnectBackoff.maxPerWindow)
        refreshVoiceState()
        let gen = generation
        log.log("conv_reconnect_scheduled", data: ["attempt": .int(attempt), "delay_s": .double(delay),
                                                   "natural_recovery": .bool(naturalRecovery),
                                                   "interval_wait_s": .double(voiceCallIntervalRemaining())])
        reconnectTimerPending = true
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, gen == self.generation else { return }
            self.reconnectTimerPending = false
            if case .reconnecting = self.phase { await self.runReconnect(attempt: attempt) }
        }
    }

    /// Wearer-started reconnect (Try again, Talk after a dead call). Runs at once unless the
    /// server's per-device interval has not passed yet; it counts toward 3 per minute.
    func attemptReconnect(userStarted: Bool) async {
        guard reconnectBackoff.nextDelay(now: now) != nil else {
            goOffline(code: "reconnect_exhausted")
            return
        }
        let attempt = reconnectBackoff.attempts.count
        let wait = voiceCallIntervalRemaining()
        if wait > 0 {
            reconnectTask?.cancel()
            scheduleAttempt(attempt: attempt, delay: wait, naturalRecovery: false)
            return
        }
        await runReconnect(attempt: attempt)
    }

    private func runReconnect(attempt: Int) async {
        guard options != nil else { return goOffline(code: "no_options") }
        phase = .reconnecting(attempt: attempt, of: reconnectBackoff.maxPerWindow)
        refreshVoiceState()
        // A cold start that is retrying has never had a live call: nothing was "lost".
        let hadLiveCall = sessionStart > 0
        let lostAt = sessionM2.callLostAt
        switch await openCall(kind: .reconnect) {
        case .ok:
            log.log("conv_reconnected", data: ["attempt": .int(attempt)])
            reconnectBackoff.reset()
            problemPlayedForDrop = false
            if let topic = history?.current?.topic, !topic.isEmpty {
                resumedChip = (LensText.cutAtWord(topic, limit: LensBudget.chipTopic).text, now + LensTiming.resumedChip)
            }
            // Only into an open mic: a reconnect that lands with the mic closed says nothing (G2).
            // Patch M2 K9: and only after a short drop; a call down for minutes is a fresh start.
            let downFor = lostAt.map { now - $0 }
            if ReconnectLine.saysLostYou(gateOpen: gate.isOpen, hadLiveCall: hadLiveCall, downFor: downFor) {
                // s1023 history (critique point 10): it names RECENT CONVERSATION when that item carried this conversation.
                // r2 (Critique point 12): a phone line like the others; the guard holds the reply to the line plus at
                // most five more words (the optional question needs the conversation, so this one is never no-context).
                tools.speak("Lost you for a second.", reason: "reconnected",
                            instructions: RecentContextPolicy.reconnectInstructions(covered: recentContext.last?.coversCurrent == true))
            } else if gate.isOpen, hadLiveCall {
                log.log("conv_reconnect_line_skipped", data: ["down_s": downFor.map { .double(($0 * 10).rounded() / 10) } ?? .null])
            }
            refreshVoiceState()
        case .failed(let code, let retryable):
            if code == "superseded" { return }
            // A Pause or End while the attempt ran: stop here, never re-arm the retries.
            guard case .reconnecting = phase else { return }
            if retryable { scheduleReconnect(afterFailure: code) } else { goOffline(code: code) }
        }
    }

    /// 3 failed reconnects within 60 s, or a refusal: OFFLINE (§4.1). The mic fault-closes (T3).
    /// `wearerCancelled`: the wearer pressed Cancel; the mic closes as a pause, not a fault.
    func goOffline(code: String, wearerCancelled: Bool = false) {
        discardRenewal(reason: "offline")
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectTimerPending = false
        generation += 1
        callInFlight = false
        openGateOnConnect = false
        tools.cancelAll()
        channelOpen = false
        log.log("conv_offline", data: ["code": .string(code)])
        phase = .offline
        if gate.isOpen {
            if wearerCancelled {
                closedAs = .paused(.userPinch)
                gate.close(.userPause)
            } else {
                closedAs = .paused(.micLost)
                gate.close(.micLost)
            }
        } else if !problemPlayedForDrop, !wearerCancelled {
            earcons?.play(.problem)
        }
        problemPlayedForDrop = true
        // OFFLINE has a warm time like PAUSED: when it passes, the session goes OFF (tick).
        warmClock.micClosed(at: now)
        // The fault close (mic-close, then problem) plays on the call's audio path: close after
        // it, then give the wearer's own audio back; Try again retakes it (`talk`).
        closeCallAfterEarcons(deactivateAudio: false, yieldAudio: true)
        let copy = Self.offlineText(code)
        notice = PhoneNotice(id: "offline", channel: .failed, phoneText: copy.phone, spoken: nil)
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.lensController?.presentAppCard(
                .problem(glyph: .exclamationTriangle, fact: copy.fact, wayOut: copy.wayOut),
                rail: LensRail(.offline, primary: .tryAgain, secondary: .done))
        }
        refreshVoiceState()
    }

    /// Lens / phone Cancel while the derived state is RECONNECTING: a real reconnect, a cold
    /// start that is taking long (the deriver shows "Try 1 of 3" after 5 s) or a slow rotation.
    /// The pending open is withdrawn (T1), the in-flight call is closed, and the session goes
    /// OFFLINE with Try again / Done.
    func cancelConnecting() {
        switch phase {
        case .reconnecting, .connecting, .live:
            log.log("conv_cancel_connecting", data: ["state": .string(voiceState.logName)])
            openGateOnConnect = false
            talkWithdrawn = true
            realtime.close()
            goOffline(code: "cancelled_by_wearer", wearerCancelled: true)
            talkWithdrawn = false
        default:
            return
        }
    }

    /// Lens Cancel while RECONNECTING: stop retrying -> OFFLINE.
    func cancelReconnect() {
        guard case .reconnecting = phase else { return }
        cancelConnecting()
    }

    // MARK: Rotation (§4.4)

    func checkRotation(at t: Double) {
        guard phase == .live, !callDead, sessionStart > 0 else { return }
        // Build B: a renewal in flight runs to its swap (or its failure) on every tick.
        if renewal.active { return stepRenewal(at: t) }
        guard !callInFlight else { return }
        // A warm-out is due: never pay for a new call nobody will use.
        if !gate.isOpen, warmClock.expired(now: t) { return }
        // Review fix: the server accepted a hand-over and will hang the old call up at the deadline. A
        // retry (a hand-over call, exempt from the 20 s interval server-side) must land before it; with
        // no retry left the close-then-open (also a hand-over call) runs now, not at cap - 5.
        if let deadline = renewal.doomedDeadline {
            switch RenewalHandover.doomedStep(now: t, deadline: deadline, retryAt: renewal.retryAt) {
            case .wait:
                return
            case .preOpenNow:
                startRenewalPreOpen(at: t)
            case .rotateNow:
                log.log("conv_renew", data: ["phase": "fallback", "why": "doomed_no_retry", "failures": .int(renewal.failures)])
                renewal.doomedDeadline = nil
                Task { @MainActor [weak self] in await self?.rotate(kind: .rotation, handover: true) }
            }
            return
        }
        // The server would refuse a new call inside its per-device interval.
        guard voiceCallIntervalRemaining(at: t) == 0 else { return }
        let elapsed = t - sessionStart
        if RenewalHandover.mode(flagOn: experience.flagRenewalHandover, noOverlapAnswers: renewalNoOverlapAnswers) == .handover {
            if elapsed >= sessionLimitSeconds - RenewalHandover.fallbackRotateBeforeCapSeconds {
                // No next call came up in time (R5): today's close-then-open, tasks kept.
                log.log("conv_renew", data: ["phase": "fallback", "why": "no_next_call", "failures": .int(renewal.failures)])
                Task { @MainActor [weak self] in await self?.rotate(kind: .rotation) }
                return
            }
            guard t >= renewal.retryAt else { return }
            let step = RenewalHandover.next(elapsed: elapsed, limit: sessionLimitSeconds, floorFree: renewalFloorFree,
                                            nextConnected: false, swapped: false)
            if step == .preOpen { startRenewalPreOpen(at: t) }
            return
        }
        let lead = min(rotationLeadSeconds, max(30, sessionLimitSeconds * 0.1))
        let rotateAt = max(60, sessionLimitSeconds - lead)
        // A recording memo defers the soft rotation (review fix); the hard limit still swaps, and the
        // memo rides through it (`memoSessionAlive` accepts the swap). Build B: running tasks do not
        // defer it any more (they survive the rotation).
        let floorFree = !responseActive && !wearerSpeaking && !asterSpeaking && memo == nil
        guard (elapsed >= rotateAt && floorFree) || elapsed >= sessionLimitSeconds - 5 else { return }
        Task { @MainActor [weak self] in await self?.rotate(kind: .rotation) }
    }

    /// Replaces the call by closing it first, then opening the next (a reconnect-style swap). Used
    /// for a fresh call (Forget) and as the renewal fallback. The gate state is kept; frames are
    /// discarded during the swap. Build B (R4): a renewal keeps every task and shows no
    /// "Search stopped" card; a fresh call still cancels its work.
    func rotate(kind: CallKind, handover: Bool = false) async {
        guard phase == .live, !callInFlight else { return }
        let cancelledSearch = kind == .fresh && tools.searchPending ? tools.searchQuery : nil
        if kind == .rotation { carryOver = buildHandover() }
        memoRotationInFlight = true
        defer { memoRotationInFlight = false }
        let closedAt = now
        phase = .connecting(startedAt: now)
        log.log("conv_rotate", data: ["kind": .string(kind.rawValue), "elapsed_s": .double(now - sessionStart),
                                      "search_cancelled": .bool(cancelledSearch != nil)])
        let result = await openCall(kind: kind, handover: handover)
        if let cancelledSearch, result != .failed(code: "superseded", retryable: false) {
            showSearchCancelledBySwap(cancelledSearch)
        }
        switch result {
        case .ok:
            if kind == .fresh { tools.sessionRenewed(keepMemoryContext: false) }
            if kind == .rotation {
                log.log("conv_renew", data: ["phase": "swap", "mode": "rotation", "handover": .bool(handover),
                                             "gap_ms": .double(((now - closedAt) * 1000).rounded()), "forced": false])
            }
        case .failed(let code, let retryable):
            if code == "superseded" { return }
            phase = .live
            channelOpen = false
            if retryable {
                // Gate open: RECONNECTING; gate closed: the next Talk reconnects (callDead).
                transportLost(reason: "rotation_failed:" + code, mayRecover: false)
            } else if kind == .rotation {
                end(cause: .sessionLimit)
            } else {
                goOffline(code: code)
            }
        }
    }

    // MARK: Seamless renewal (Build B, owner R)

    /// The floor is free for a renewal swap (`RenewalHandover.floorFree`). Running tasks never block it.
    /// r2 fix (review #1, #11): a create on its way (a phone line, a result) keeps it: the tick sends owed creates before
    /// `checkRotation`, and `responseActive` is false until response.created, so the swap used to lose its response.
    /// Wave 2 capture C8 (critique B1): a capture's camera stage keeps it as a look does; its reading and deciding stages do
    /// not (the run lives by its id and the conversation's epoch, so it straddles the swap).
    var renewalFloorFree: Bool {
        RenewalHandover.floorFree(responseActive: responseActive, wearerSpeaking: wearerSpeaking, asterSpeaking: asterSpeaking,
                                  awaitingReply: renewalReplyOwed, lookActive: lookActive || addOns.capture.blocksRenewal,
                                  memoRecording: memo != nil, createInFlight: tools.createInFlight)
    }

    /// r2 fix (review #9): a reply is owed to the wearer's last turn (its speech ended, no reply yet). A turn the model
    /// declined as side talk is owed nothing once that decline is decided and stands; while it is still being decided (a
    /// late transcript can still make it a request), it is.
    var renewalReplyOwed: Bool {
        guard awaitingReplySince != nil else { return false }
        guard let item = turnSpeechItemId, sideTalkItemIds.contains(item) else { return true }
        return !addressingBook.isDecided(item)
    }

    /// r2 fix (review #9): the words of the turn a reply is still owed to, when the phone has them: the line still waiting
    /// for the model's verdict, or the turn's own transcript once kept as addressed (never side talk or an answered turn).
    var owedTurnWords: String? {
        if let line = pendingWearerLine { return line }
        guard turnAddressed || turnAddressedByPolicy, let u = currentTurnUtterance, let item = u.itemId,
              item == turnSpeechItemId, item == currentInputItemId,
              !sideTalkItemIds.contains(item), !answeredItemIds.contains(item) else { return nil }
        return u.text
    }

    /// The hand-over text for the next call: topic, the last lines, what the lens shows and the
    /// Tasks lines (MG2-redacted). Also the carry-over of the close-then-open fallback.
    /// s1023 history (critique point 10): no lines when RECENT CONVERSATION will carry them.
    func buildHandover() -> String {
        let covered = recentCoversCurrentConversation
        let lines = covered ? [] : (history?.current?.lines ?? []).map { ConversationSummary.Line(fromWearer: $0.speaker == .you, text: $0.text) }
        let text = RenewalHandover.context(topic: history?.current?.topic, lines: lines,
                                           lensShows: lensController?.lensShowsSummary,
                                           taskLines: RenewalHandover.taskLines(fromPending: tools.pendingLine(now: now)),
                                           recentItem: covered)
        return tools.redactSealed(text, path: "handover")
    }

    /// Opens the next call in the background while the current one keeps talking.
    private func startRenewalPreOpen(at t: Double) {
        guard var nextOptions = options, !renewal.active, !realtime.hasStandby else { return }
        nextOptions.renewalHandover = true
        let next = nextOptions
        renewal.preOpenInFlight = true
        renewal.preOpenStartedAt = t
        renewal.oldLost = false
        let gen = generation
        let api = self.api
        let outcome = CallOutcomeBox()
        let exchange: SDPExchange = { offer in
            let t0 = ProbeClock.monoNs()
            outcome.set(exchangeStartNs: t0)
            do {
                let answer = try await api.voiceCall(sdpOffer: offer, options: next)
                outcome.set(exchangeMs: ProbeClock.ms(from: t0, to: ProbeClock.monoNs()))
                outcome.set(instructions: answer.instructions)
                outcome.set(handoverOverlap: answer.handoverOverlapSeconds)
                return answer.sdpAnswer
            } catch let error as AsterAPIError {
                outcome.set(error: error)
                outcome.set(exchangeMs: ProbeClock.ms(from: t0, to: ProbeClock.monoNs()))
                throw error
            }
        }
        log.log("conv_renew", data: ["phase": "preopen", "elapsed_s": .double((t - sessionStart).rounded()),
                                     "limit_s": .double(sessionLimitSeconds), "attempt": .int(renewal.failures + 1),
                                     "floor_free": .bool(renewalFloorFree)])
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let answer = try await self.realtime.preconnect(sdpExchange: exchange)
                self.noteVoiceCallExchange(outcome)
                guard gen == self.generation, self.phase == .live, self.renewal.preOpenInFlight else {
                    self.realtime.discardStandby(reason: "superseded")
                    return
                }
                self.renewalPreOpenConnected(answer: answer, outcome: outcome)
            } catch {
                self.noteVoiceCallExchange(outcome)
                guard gen == self.generation, self.renewal.preOpenInFlight else { return }
                self.renewalPreOpenFailed(error: error, outcome: outcome)
            }
        }
    }

    private func renewalPreOpenConnected(answer: SDPAnswer, outcome: CallOutcomeBox) {
        let t = now
        let overlap = outcome.handoverOverlap.map(Double.init)
        let exchangeStartedAt = outcome.exchangeStartNs.map { Double($0) / 1e9 } ?? t
        renewal.preOpenInFlight = false
        renewal.ready = RenewalRun.ReadyCall(answer: answer, instructions: outcome.instructions, overlapSeconds: overlap,
                                             exchangeStartedAt: exchangeStartedAt, connectedAt: t)
        log.log("conv_renew", data: ["phase": "connected", "overlap_s": overlap.map { .double($0) } ?? .null,
                                     "exchange_ms": outcome.exchangeMs.map { .double($0) } ?? .null,
                                     "preopen_ms": .double(((t - (renewal.preOpenStartedAt ?? t)) * 1000).rounded()),
                                     "instructions_sha": InstructionsDigest.sha12(outcome.instructions).map { .string($0) } ?? .null])
        if overlap == nil {
            // The server hung the old call up at once (older than Build B, or it lost the old call).
            renewalNoOverlapAnswers += 1
            log.log("conv_renew", data: ["phase": "fallback", "why": "no_overlap", "n": .int(renewalNoOverlapAnswers)])
            return swapToRenewedCall(at: t, forced: true, why: "no_overlap")
        }
        renewalNoOverlapAnswers = 0
        if renewal.oldLost { return swapToRenewedCall(at: t, forced: true, why: "old_lost") }
        stepRenewal(at: t)
    }

    private func renewalPreOpenFailed(error: Error, outcome: CallOutcomeBox) {
        let apiError = outcome.error
        let code = apiError?.code ?? Self.realtimeErrorCode(error)
        let retryable = Self.isRetryable(apiError)
        let oldLost = renewal.oldLost
        let failures = renewal.failures + 1
        // Review fix: an exchange the server accepted (a non-API failure after it, e.g. a data channel that
        // never opened) has put the old call on the server's overlap timer.
        var doomed = renewal.doomedDeadline
        if apiError == nil, let startNs = outcome.exchangeStartNs {
            doomed = RenewalHandover.doomedDeadline(exchangeStartedAt: Double(startNs) / 1e9,
                                                    overlapSeconds: outcome.handoverOverlap.map(Double.init))
        }
        realtime.discardStandby(reason: "preopen_failed")
        renewal = RenewalRun()
        renewal.failures = failures
        renewal.doomedDeadline = doomed
        let delay = retryable ? RenewalHandover.retryDelay(afterFailures: failures) : nil
        renewal.retryAt = delay.map { now + $0 } ?? .infinity
        var data: [String: JSONValue] = ["phase": "preopen_failed", "code": .string(code), "n": .int(failures),
                                         "retry_s": delay.map { .double($0) } ?? .null, "old_lost": .bool(oldLost),
                                         "doomed_in_s": doomed.map { .double((($0 - now) * 10).rounded() / 10) } ?? .null]
        if let apiError { data["status"] = .int(apiError.status) }
        log.log("conv_renew", data: data)
        if let apiError, [401, 403].contains(apiError.status),
           ["assistant_pair_required", "device_required"].contains(apiError.code) {
            onDeviceAuthInvalid?()
        }
        if oldLost {
            // The old call is gone and no next one came up: an ordinary transport loss now.
            channelOpen = true
            transportLost(reason: "renewal_failed:" + code, mayRecover: false)
        }
    }

    /// One renewal tick: swap when `RenewalHandover` says so; a next call whose channel died is
    /// dropped (and counts as a failed pre-open).
    func stepRenewal(at t: Double) {
        guard let ready = renewal.ready else { return }   // still connecting
        guard realtime.standbyReady else {
            log.log("conv_renew", data: ["phase": "preopen_failed", "code": "standby_lost", "n": .int(renewal.failures + 1)])
            realtime.discardStandby(reason: "standby_lost")
            let failures = renewal.failures + 1
            renewal = RenewalRun()
            renewal.failures = failures
            renewal.retryAt = RenewalHandover.retryDelay(afterFailures: failures).map { t + $0 } ?? .infinity
            renewal.doomedDeadline = RenewalHandover.doomedDeadline(exchangeStartedAt: ready.exchangeStartedAt,
                                                                    overlapSeconds: ready.overlapSeconds)
            return
        }
        let floorFree = renewalFloorFree
        let step = RenewalHandover.next(elapsed: t - sessionStart, limit: sessionLimitSeconds, floorFree: floorFree,
                                        nextConnected: true, swapped: false,
                                        overlapLeft: RenewalHandover.overlapLeft(now: t, exchangeStartedAt: ready.exchangeStartedAt,
                                                                                 overlapSeconds: ready.overlapSeconds))
        if step == .swap { swapToRenewedCall(at: t, forced: !floorFree, why: floorFree ? "floor_free" : "deadline") }
    }

    /// The swap (make before break): prepare the next call, promote it, hand the tasks over, retire
    /// the old call after its playout drained. The mic gate is not touched (T1, no earcon).
    func swapToRenewedCall(at t: Double, forced: Bool, why: String) {
        guard phase == .live, let ready = renewal.ready, realtime.standbyReady, options != nil else { return }
        renewalSwapInProgress = true
        defer { renewalSwapInProgress = false }
        // r2 fix (review #9): a decline still being decided is decided now; a note it adds goes to the next call.
        // r2 follow-up (renewal skeptic): one that stood only for want of words a Talk window or a bare "Aster" made a
        // request is asked again on the new call (`askAgain` below).
        var declineAskAgain = false
        realtime.withSendsToStandby { declineAskAgain = settleDeclinesForRenewal() }
        // Review fix: a forced swap can cut an open turn (the old call's events stop at promotion). Its
        // pending wearer line goes into the hand-over and the new call is asked to answer it once.
        // r2 fix (review #9): only a turn that is really unfinished, and only with something to answer: a declined
        // side-talk turn is owed nothing, and a reply that was only awaited is no request the new call can see.
        // r2 follow-up (renewal skeptic): a phone line speaking at the swap (a notice, the lens line, a phone answer) is no
        // reply to the wearer's turn cut short: it plays on to its end on the retiring call. Counted as one, it made the
        // new call answer an older request again, unprompted.
        let replyActive = responseActive && !isPhoneLineResponse(currentResponseId)
        let unfinished = RenewalHandover.turnUnfinished(awaitingReply: renewalReplyOwed, responseActive: replyActive,
                                                        pendingWearerLine: pendingWearerLine != nil)
        let resume = unfinished
            ? RenewalHandover.resume(words: owedTurnWords, replyCut: replyActive && (responseHadAudio || responseHadText),
                                     addressed: turnAddressed || turnAddressedByPolicy)
            : nil
        // r2 follow-up (renewal skeptic): a request the phone itself took as for Aster (the follow-up window, a Talk, the
        // name) that the swap cut before any of its words reached the phone: they went with the old call, so the new call
        // cannot answer them, and silence would leave a real request unanswered. The new call asks once, briefly, and only
        // while the mic is open: nothing is spoken into a paused conversation (G2), and the wearer's next Talk is theirs.
        // r2 follow-up (review #9's follow-up skeptic): never for a turn the model already answered (a sound, words or a
        // real tool call). A silent lookup keeps the reply wait set while it runs, and its answer is still said, on the new
        // call (`ToolRouter.handOverToRenewedCall`): asked again as well, the wearer heard "Sorry, say that again?" first.
        let turnAnswered = turnSpeechItemId.map(answeredItemIds.contains) ?? false
        let askAgain = gate.isOpen && resume == nil
            && ((unfinished && turnAddressedByPolicy && !turnAnswered) || declineAskAgain)
        var handover = buildHandover()
        if let resume { handover += "\n" + tools.redactSealed(resume.note, path: "handover") }
        // s1023 history (critique point 9): RECENT CONVERSATION is built here and only sent inside the block.
        let recent = recentContextPrepare(kind: .renewal)
        let oldCallId = callId
        let oldStart = sessionStart
        // The next call gets the hand-over, discretion, turn detection, the context block and the
        // memory items BEFORE it is used (sends go to the standby channel inside this block).
        channelOpen = true
        let lensToolsRemovedBefore = addOns.lensToolsRemoved
        let prepared = realtime.withSendsToStandby {
            if let instructions = ready.instructions { baseInstructions = instructions }
            resetAppliedDiscretion()
            applyDiscretion(reason: "renewal")
            // Patch M2 review (C7): the next call starts with every tool: re-apply the lens-down removal to it,
            // from ITS own tool list (its session.created was not delivered; RealtimeClient kept it).
            addOns.lensToolsRemoved = false
            applyLensHonesty(reason: "renewal", catalog: realtime.standbyToolDefinitions ?? [])
            applyHalfDuplexTurnDetection()
            tools.inject(handover)
            lastContextKey = nil
            sendContextNow()
            memoryAfterConnect(kind: .rotation)
            recentContextSend(recent)
        }
        guard prepared, realtime.promoteStandby() else {
            addOns.lensToolsRemoved = lensToolsRemovedBefore   // the old call keeps its own tool state
            if prepared { recentContextRestorePrevious() }
            log.log("conv_renew", data: ["phase": "preopen_failed", "code": "promote_failed", "n": .int(renewal.failures + 1)])
            realtime.discardStandby(reason: "promote_failed")
            let failures = renewal.failures + 1
            let oldLost = renewal.oldLost
            renewal = RenewalRun()
            renewal.failures = failures
            renewal.retryAt = RenewalHandover.retryDelay(afterFailures: failures).map { t + $0 } ?? .infinity
            renewal.doomedDeadline = RenewalHandover.doomedDeadline(exchangeStartedAt: ready.exchangeStartedAt,
                                                                    overlapSeconds: ready.overlapSeconds)
            if oldLost { transportLost(reason: "renewal_promote_failed", mayRecover: false) }
            return
        }
        generation += 1
        callId = ready.answer.callId
        // The next call's own server cap started when it was created (during its exchange).
        sessionStart = ready.exchangeStartedAt
        let serverLimit = Double(ready.answer.maxSessionSeconds ?? 900)
        sessionLimitSeconds = min(max(serverLimit, 60), hardSessionCapSeconds)
        resetResponseBookkeeping()
        callDead = false
        channelOpen = true
        firstInboundRouteChecked = false
        gate.syncTrack()
        carryOver = nil
        renewal = RenewalRun()
        // Tasks and their numbers survive; owed deliveries go to the new channel (T's body).
        // r2 fix (review #1, #11): a phone line still on its way to the old call is owed again on this one, unless the old
        // call is still playing (it stays open until it drains and may still say it).
        tools.handOverToRenewedCall(oldCallMaySpeak: realtime.playoutActive)
        if let resume { tools.respond(instructions: resume.instructions, reason: RenewalHandover.resumeReason) }
        if askAgain { tools.speak(RenewalHandover.askAgainLine, reason: RenewalHandover.askAgainReason) }
        var swapData: [String: JSONValue] = [
            "phase": "swap", "mode": "handover", "forced": .bool(forced), "why": .string(why),
            "floor_wait_ms": .double(((t - ready.connectedAt) * 1000).rounded()),
            "gap_ms": 0, "old_elapsed_s": .double((t - oldStart).rounded()),
            "had_old_call_id": .bool(oldCallId != nil), "mic_open": .bool(gate.isOpen),
            "resumed_turn": .bool(resume != nil),
        ]
        // r2 fix (review #9): an unfinished turn with nothing to answer is not resumed blind.
        if unfinished, resume == nil { swapData["resume_skipped"] = "no_words" }
        if askAgain { swapData["ask_again"] = true }
        log.log("conv_renew", data: swapData)
        log.log("conv_connected", data: ["kind": "renewal", "call_id": ready.answer.callId.map { .string($0) } ?? .null,
                                         "limit_s": .double(sessionLimitSeconds), "instructions": .bool(baseInstructions != nil),
                                         "instructions_sha": InstructionsDigest.sha12(baseInstructions).map { .string($0) } ?? .null,
                                         "route": audio.snapshot().asJSON()])
        refreshVoiceState()
        retireOldCall(swappedAt: t, overlapLeft: RenewalHandover.overlapLeft(now: t, exchangeStartedAt: ready.exchangeStartedAt,
                                                                             overlapSeconds: ready.overlapSeconds))
    }

    /// Closes the old call once its remaining playout drained (bounded; never past the server's overlap).
    private func retireOldCall(swappedAt t: Double, overlapLeft: Double?) {
        let limit = max(RenewalHandover.retireDrainSeconds, min(overlapLeft ?? 0, RenewalHandover.maxOverlapSeconds))
        Task { @MainActor [weak self] in
            guard let self else { return }
            let deadline = t + limit
            while self.realtime.playoutActive, self.now < deadline, self.realtime.hasRetiring {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard self.realtime.hasRetiring else { return }
            self.realtime.closeRetired()
            self.log.log("conv_renew", data: ["phase": "close", "overlap_ms": .double(((self.now - t) * 1000).rounded())])
        }
    }

    /// Drops a renewal in flight (the call is replaced another way, or the conversation ends).
    func discardRenewal(reason: String) {
        let wasActive = renewal.active || realtime.hasStandby
        if realtime.hasStandby { realtime.discardStandby(reason: reason) }
        renewal = RenewalRun()
        if wasActive { log.log("conv_renew", data: ["phase": "discarded", "reason": .string(reason)]) }
    }

    /// T7: a search cancelled by a call swap reaches a visible end state.
    private func showSearchCancelledBySwap(_ query: String) {
        log.log("tool_cancel", data: ["name": "search_web", "reason": "call_swap"])
        Task { @MainActor [weak self] in
            _ = await self?.lensController?.presentAppCard(
                .problem(glyph: .exclamationTriangle, fact: "Search stopped", wayOut: "The connection was renewed"),
                rail: LensRail(.micOff, primary: .tryAgain, secondary: .done))
        }
        notice = PhoneNotice(id: "search_cancelled_swap", channel: .degraded,
                             phoneText: "The search for \"\(String(query.prefix(60)))\" stopped when the connection was renewed. Ask again.",
                             spoken: nil)
    }

    func buildCarryOver(cancelledSearch: String?) -> String {
        // s1023 history (critique point 10): no lines when RECENT CONVERSATION will carry them.
        let covered = recentCoversCurrentConversation
        let lines = covered ? [] : (history?.current?.lines ?? []).map { ConversationSummary.Line(fromWearer: $0.speaker == .you, text: $0.text) }
        let text = ConversationSummary.carryOver(topic: history?.current?.topic, lines: lines,
                                                 lensShows: lensController?.lensShowsSummary, cancelledSearch: cancelledSearch,
                                                 recentItem: covered)
        // MG2 (review fix): History lines may hold a value the wearer had read out; never re-sent.
        return tools.redactSealed(text, path: "carry_over")
    }

    // MARK: Pause / standby / stop (§4.1, §6.2)

    /// Closes the mic into PAUSED (§4.1). The mic never reopens by voice.
    /// `trigger` (Patch M4 wear fix) names the exact phone-side source in `conv_pause` (PhonePauseTrigger).
    func pauseMic(cause: PauseCause, trigger: String? = nil) {
        let held = Self.isHoldCause(cause)
        // A wearer (or system) pause during an interruption: never auto-resume on top of it.
        if !held { interruptionResumeArmed = false }
        // Quality 25 Oct r3 follow-up (gone): the wearer's own pause, open mic or not, kept apart from `closedAs`, which a
        // call, Siri or other audio on top of it takes below (`wearerPauseHolds`).
        if GlassesGoneWatch.wearerPauses.contains(cause) { addOns.wearerPause = cause }
        switch phase {
        case .off, .ended:
            // A Talk that has not reached `start` yet (AppModel is preparing it): withdraw it.
            if pendingTalk != nil { talkWithdrawn = true }
            return
        case .offline:
            return
        case .connecting:
            if !gate.isOpen {
                // Cold start: the call (if its request already went out) connects with the mic
                // closed; a start that has not sent its request yet is abandoned (T1). The warm
                // time starts now (the Pause is the close).
                openGateOnConnect = false
                talkWithdrawn = true
                closedAs = .paused(cause)
                warmClock.micClosed(at: now)
                log.log("conv_pause", data: ["cause": .string(cause.rawValue), "phase": "connecting",
                                             "trigger": trigger.map { .string($0) } ?? .null])
                refreshVoiceState()
                return
            }
            // A rotation with the mic open: close it like any live pause (below).
        case .reconnecting:
            // The wearer withdrew their Talk (T1): stop paying for retries, supersede the attempt
            // in flight (it closes what it connected) and never open on connect. Their next
            // Talk reconnects (callDead).
            reconnectTask?.cancel()
            reconnectTask = nil
            reconnectTimerPending = false
            openGateOnConnect = false
            generation += 1
            callInFlight = false
            realtime.close()
            channelOpen = false
            callDead = true
            phase = .live
            if !gate.isOpen {
                closedAs = .paused(cause)
                warmClock.micClosed(at: now)
                log.log("conv_pause", data: ["cause": .string(cause.rawValue), "phase": "reconnecting",
                                             "trigger": trigger.map { .string($0) } ?? .null])
                refreshVoiceState()
                return
            }
        case .live:
            break
        }
        guard gate.isOpen else {
            // Already closed: a call / Siri on top of a pause still holds results (§5.10).
            if held { closedAs = .paused(cause) }
            refreshVoiceState()
            return
        }
        closedAs = .paused(cause)
        gate.close(Self.micReason(for: cause))
        if channelOpen { try? realtime.sendEvent(.inputAudioBufferClear) }
        resumedChip = nil
        log.log("conv_pause", data: ["cause": .string(cause.rawValue), "trigger": trigger.map { .string($0) } ?? .null])
        refreshVoiceState()
        if !held { releaseAudioForWearer(reason: "pause") }
    }

    /// Conversation window expired / "that's all" -> STANDBY (mic-close; session stays warm).
    func enterStandby(reason: MicReason) {
        guard phase == .live, gate.isOpen else { return }
        closedAs = .standby
        gate.close(reason)
        if channelOpen { try? realtime.sendEvent(.inputAudioBufferClear) }
        refreshVoiceState()
        releaseAudioForWearer(reason: "standby")
        memoryAutoTrigger(.standby)
    }

    // MARK: Audio session release / retake (D1(d), PM 17; P4 API)

    /// With the mic closed, gives the wearer's own audio back when Aster's session paused it.
    /// Not while a search is pending (its result chime and sentence were promised, §5.10).
    /// Only while the app is in the foreground: from the background, retaking the session for
    /// the next lens / band Talk is documented to fail [HW H10], so a backgrounded session is
    /// kept until the warm time ends (OFF deactivates it and the wearer's audio resumes).
    func releaseAudioForWearer(reason: String) {
        guard phase == .live, !gate.isOpen, audio.pausedOtherAudio, !audio.isYielded, !tools.searchPending,
              !asterSpeaking, !responseActive else { return }
        // Developer "Keep glasses audio up while paused" (FIX_PLAN §1.4, re-test R7b): HFP stays up.
        if experience.keepGlassesAudioWhilePaused {
            log.log("conv_audio_release_skipped", data: ["reason": .string(reason), "why": "keep_glasses_audio"])
            return
        }
        guard AppModelAppState.current() == "active" || backgroundReclaimProven else {
            log.log("conv_audio_release_skipped", data: ["reason": .string(reason), "why": "background"])
            return
        }
        let gen = generation
        Task { @MainActor [weak self] in
            guard let self, let earcons = self.earcons else { return }
            await earcons.drained(timeout: 0.8)   // the mic-close earcon first (T3)
            guard gen == self.generation, self.phase == .live, !self.gate.isOpen, !self.tools.searchPending,
                  !self.audio.isYielded, !self.asterSpeaking, !self.responseActive else { return }
            // F2-10: awaited (the main actor is free while the device queue stops IO). Re-checked afterwards: a Talk
            // or a reply may have come in meanwhile, and then IO comes straight back instead of yielding.
            await self.suspendAudioIO(true)
            guard gen == self.generation, self.phase == .live, !self.gate.isOpen, !self.tools.searchPending,
                  !self.audio.isYielded, !self.asterSpeaking, !self.responseActive else {
                self.log.log("conv_audio_release_skipped", data: ["reason": .string(reason), "why": "changed_while_suspending"])
                await self.suspendAudioIO(false)
                return
            }
            if self.audio.yieldToOtherAudio() {
                self.log.log("conv_audio_released", data: ["reason": .string(reason)])
            } else {
                await self.suspendAudioIO(false)
            }
            self.refreshVoiceState()
        }
    }

    /// Retakes a released audio session before the mic opens or Aster speaks again.
    /// Returns false (with a problem notice) when the route does not come back.
    func reclaimAudio() async -> Bool {
        guard audio.isYielded else { return true }
        do {
            _ = try await audio.reclaim()
            routeSettledFrom = now
            await suspendAudioIO(false)
            log.log("conv_audio_reclaimed", data: ["ok": true])
            return true
        } catch {
            log.log("conv_audio_reclaimed", data: ["ok": false, "error": .string(String(describing: error))])
            // F2-2: the session came back but on the iPhone mic (an HFP override while yielded): one guarded re-selection
            // of the still-listed glasses input before giving up.
            if let routeError = error as? AudioRouteError, case .routeNotVerified = routeError, !audio.isYielded,
               await recoverGlassesRoute(trigger: "reclaim") {
                routeSettledFrom = now
                await suspendAudioIO(false)
                log.log("conv_audio_reclaimed", data: ["ok": true, "via": "reselect"])
                return true
            }
            earcons?.play(.problem)
            notice = PhoneNotice(id: "audio_reclaim_failed", channel: .degraded,
                                 phoneText: "Couldn't get the audio back. Try Talk again.", spoken: nil)
            return false
        }
    }

    /// Closes the current call once queued earcons are mixed (bounded), unless a newer call
    /// replaced it meanwhile. `start` waits for this before opening a cold call.
    func closeCallAfterEarcons(deactivateAudio: Bool, yieldAudio: Bool = false) {
        let gen = generation
        let previous = pendingClose
        pendingCloseToken += 1
        let token = pendingCloseToken
        pendingClose = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            await self.earcons?.drained(timeout: 0.8)
            if gen == self.generation {
                self.realtime.close()
                // The speech-path device keeps its suspended flag across calls: clear it for the next.
                await self.suspendAudioIO(false)
                if deactivateAudio {
                    self.audio.deactivate()
                } else if yieldAudio, self.audio.pausedOtherAudio, !self.audio.isYielded,
                          AppModelAppState.current() == "active" || self.backgroundReclaimProven {
                    // OFFLINE: no call is left; give the wearer's own audio back until Try again.
                    if self.audio.yieldToOtherAudio() { self.log.log("conv_audio_released", data: ["reason": "offline"]) }
                }
            }
            if self.pendingCloseToken == token { self.pendingClose = nil }
        }
    }

    /// Stops / restarts audio IO (speech-path device) while the call stays open. Idempotent. F2-10: awaited; the
    /// request is queued at once (call order kept) and the main actor is not held while a VPIO rebuild runs.
    func suspendAudioIO(_ suspended: Bool) async {
        guard audioIOSuspended != suspended else { return }
        audioIOSuspended = suspended
        await realtime.setAudioSuspended(suspended)
    }

    /// F2-10: the non-waiting form for synchronous handlers (queued in call order; nothing waits for it).
    func suspendAudioIONoWait(_ suspended: Bool) {
        guard audioIOSuspended != suspended else { return }
        audioIOSuspended = suspended
        realtime.enqueueAudioSuspended(suspended)
    }

    static func isHoldCause(_ cause: PauseCause) -> Bool {
        cause == .call || cause == .siri || cause == .audioInterruption
    }

    static func micReason(for cause: PauseCause) -> MicReason {
        switch cause {
        case .userPinch, .phone, .liveActivity, .intent: return .userPause
        case .userVoice: return .voicePause
        case .call, .siri, .audioInterruption, .routeLost: return .interruption
        case .systemSession: return .systemPause
        case .doff: return .doff
        case .micLost: return .micLost
        }
    }

    /// T2 fault: the mic frame clock is stale (> 2 s): degraded channel (§5.11).
    func micLost() {
        guard gate.isOpen else { return }
        // Patch M2 K6: spoken once per episode (94d1acfc: three times in 21 s); later ones: lens only.
        let speak = sessionM2.micLost.noteLost(now: now)
        log.log("conv_mic_lost", data: ["spoken": .bool(speak), "in_episode": .int(sessionM2.micLost.count),
                                        "app_state": .string(AppModelAppState.current())])
        closedAs = .paused(.micLost)
        gate.close(.micLost)
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.lensController?.presentAppCard(
                .problem(glyph: .exclamationCircle, fact: "Mic lost", wayOut: "Nothing heard for 2 s"),
                rail: LensRail(.micOff, primary: .retryMic))
        }
        notice = PhoneNotice(id: "mic_lost", channel: .degraded, phoneText: "Mic lost. Nothing heard for 2 s.",
                             spoken: speak ? "I lost the mic." : nil)
        if channelOpen, speak {
            // The audio is given back once this line drains (trackPlayout / response.done).
            // r2: only while the mic is still lost (a Talk since then reopened it).
            tools.speak("I lost the mic.", reason: "mic_lost", stillValid: { [weak self] in
                guard let self else { return .gone }
                return !self.gate.isOpen && self.closedAs == .paused(.micLost) ? .holds : .gone
            })
        } else {
            releaseAudioForWearer(reason: "mic_lost")
        }
        refreshVoiceState()
    }

    /// s1025 quality (A1): the watch's evidence from the speech-path device (nil with the stock device). The route is
    /// read only once the rest already says silent (`bluetoothInput` is provisional here).
    func micSilenceEvidence(at t: Double, voice: VoiceEvidence) -> MicSilenceEvidence? {
        guard let input = realtime.speechPathEvidence else { return nil }
        func seconds(_ ns: UInt64) -> Double? { ns == 0 ? nil : Double(ns) / 1e9 }
        var w = MicSilenceEvidence()
        w.gateOpen = gate.isOpen
        w.applies = voice.frameClockApplies
        w.bluetoothInput = true
        w.inputStartedAt = seconds(input.inputStartedNs)
        w.lastInputStartMs = input.inputStartedNs == 0 ? nil : input.lastInputStartMs
        w.lastFrameAt = voice.lastFrameAt
        w.lastNonZeroAt = seconds(input.lastNonZeroCaptureNs)
        w.asterSpeaking = asterSpeaking || realtime.playoutActive
        w.lastAudibleAt = seconds(realtime.lastPlayoutDrainedMonoNs)
        w.now = t
        return w
    }

    /// s1025 quality (A1): acts once per episode when the open mic on the glasses' Bluetooth input has delivered only
    /// digital zeros since a slow start. True when it acted (the mic was closed).
    func checkMicSilence(at t: Double, evidence voice: VoiceEvidence) -> Bool {
        guard gate.isOpen, let w = micSilenceEvidence(at: t, voice: voice) else { return false }
        // s1025 r2 (item 6): every refresh with the mic open feeds this gate-open's counts (logged as the gate closes).
        addOns.micSilenceWindow.observe(w)
        guard MicSilenceWatch.silent(w) else { return false }
        let route = micInputRoute()
        guard route.current?.type == AVAudioSession.Port.bluetoothHFP.rawValue else { return false }
        micSilent(w, otherHeadsets: MicSilenceWatch.otherHeadsets(route.available, currentUID: route.current?.uid),
                  outputRunning: realtime.speechPathEvidence?.running ?? false)
        return true
    }

    /// s1025 r2 (item 6): the current input port and the inputs the session lists (AVAudioSession's own, unless a hosted
    /// test stands in for the glasses' route).
    func micInputRoute() -> (current: MicSilenceWatch.Input?, available: [MicSilenceWatch.Input]) {
        if let reader = addOns.micInputRoute { return reader() }
        let session = AVAudioSession.sharedInstance()
        let current = session.currentRoute.inputs.first.map {
            MicSilenceWatch.Input(name: $0.portName, type: $0.portType.rawValue, uid: $0.uid)
        }
        let inputs = (session.availableInputs ?? []).map {
            MicSilenceWatch.Input(name: $0.portName, type: $0.portType.rawValue, uid: $0.uid)
        }
        return (current, inputs)
    }

    /// s1025 r2 (item 6): the mic gate opened (a new window of counts) or closed (`mic_silence_window` with this window's
    /// counts: the longest zero stretch, the input start, whether the watch would have fired without its slow-start
    /// condition, whether it fired, and the route as counts; never a device name). Validates the alert on the glasses.
    func micSilenceGateChanged(open: Bool) {
        defer { addOns.micSilenceWindow = MicSilenceWindow() }
        guard !open else {
            addOns.micFault = nil   // the mic is open again: the fault frame (and its words) are gone
            return
        }
        let w = addOns.micSilenceWindow
        guard w.samples > 0 else { return }
        let route = micInputRoute()
        let bluetooth = route.current?.type == AVAudioSession.Port.bluetoothHFP.rawValue
        log.log("mic_silence_window", data: [
            "samples": .int(w.samples), "longest_zero_s": .double((w.longestZero * 10).rounded() / 10),
            "start_ms": w.startMs.map { .int(Int($0.rounded())) } ?? .null,
            "would_fire_without_slow_start": .bool(w.wouldFireWithoutSlowStart), "fired": .bool(w.fired),
            "bluetooth_input": .bool(bluetooth),
            "other_hfp": .int(MicSilenceWatch.otherHeadsets(route.available, currentUID: route.current?.uid).count),
        ])
    }

    /// s1025 quality (A1): the mic is open but Aster hears nothing (digital zeros after a slow start): the mic closes as
    /// a fault (Retry mic on the lens, Talk on the phone), the lens says Aster cannot hear and to check other Bluetooth
    /// headsets, the phone names the other headsets it lists, and the line is spoken once per conversation, only while
    /// output plays (98d5cf5d: nothing went out either). The logs count headsets, never name them.
    func micSilent(_ e: MicSilenceEvidence, otherHeadsets: [String], outputRunning: Bool) {
        guard gate.isOpen else { return }
        let speak = outputRunning && !addOns.micSilenceSpoken
        if speak { addOns.micSilenceSpoken = true }
        let silentFor = e.inputStartedAt.map { now - max($0, e.lastNonZeroAt ?? $0) } ?? 0
        log.log("mic_silent", data: ["phase": "alert", "other_hfp": .int(otherHeadsets.count),
                                     "start_ms": .int(Int((e.lastInputStartMs ?? 0).rounded())),
                                     "silent_s": .double((silentFor * 10).rounded() / 10), "spoken": .bool(speak),
                                     "output": .bool(outputRunning),
                                     "app_state": .string(AppModelAppState.current())])
        // s1025 r2 (item 6): "Check other Bluetooth headsets" only when one is listed; else fold and unfold the glasses.
        // The fault frame that owns the lens while the mic is lost says it (round 1's card never showed under it).
        let wayOut = MicSilenceWatch.wayOut(otherHeadsets: otherHeadsets)
        let line = MicSilenceWatch.spokenLine(otherHeadsets: otherHeadsets)
        addOns.micFault = LensMicFault(fact: MicSilenceWatch.lensFact, wayOut: wayOut)   // before the close repaints
        closedAs = .paused(.micLost)
        gate.close(.micLost)
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.lensController?.presentAppCard(
                .problem(glyph: .exclamationCircle, fact: MicSilenceWatch.lensFact, wayOut: wayOut),
                rail: LensRail(.micOff, primary: .retryMic))
        }
        notice = PhoneNotice(id: "mic_silent", channel: .degraded,
                             phoneText: MicSilenceWatch.phoneText(otherHeadsets: otherHeadsets),
                             spoken: speak ? line : nil)
        if channelOpen, speak {
            tools.speak(line, reason: "mic_lost:silent", stillValid: { [weak self] in
                guard let self else { return .gone }
                return !self.gate.isOpen && self.closedAs == .paused(.micLost) ? .holds : .gone
            })
        } else {
            releaseAudioForWearer(reason: "mic_silent")
        }
        refreshVoiceState()
    }

    /// Stop (§6.2, T4): flush speech, cancel the response. The card survives; running work continues.
    /// Build A A22: `response.cancel` only while a response is active; the buffer clear always goes.
    /// The speaking hold is released at once (STABILITY_SPEC §2.1), so the rail exits Stop now.
    /// `why` (Wave 2 capture C10, critique m20): the phone claimed the turn ("phone_claim": cal's and the capture's), so
    /// the scorecard can tell it from a barge-in; nil logs as before.
    func stopSpeaking(source: ActionSource, why: String? = nil) {
        guard phase == .live, channelOpen else { return }
        if asterSpeaking { pendingSpeakingReleased = true }
        realtime.interrupt(cancelResponse: ResponseCancelRule.sendCancel(responseActive: responseActive))
        addOns.echoClearAtDrain = nil   // int-next-2b check: the interrupt's clear took what an echo's reply queued
        speakingHold.release(.stop)
        bargedIn = true
        awaitingReplySince = nil
        markInterrupted()
        var data: [String: JSONValue] = ["source": .string(source.rawValue), "state": .string(voiceState.logName)]
        if let why { data["why"] = .string(why) }
        log.log("conv_interrupt", data: data)
        refreshVoiceState()
    }

    // MARK: End / OFF

    /// Ends the conversation (ENDED). Mic-close plays if the mic was open (T3).
    func end(cause: EndCause) {
        guard phase != .off, !Self.isEnded(phase) else { return }
        log.log("conv_session_end", data: ["reason": .string(cause.rawValue), "duration_s": .double(sessionStart == 0 ? 0 : now - sessionStart),
                                           "turns": .int(turns.count), "call_id": callId.map { .string($0) } ?? .null])
        closedAs = .standby
        gate.close(.ended)
        teardownConversation(reason: cause.rawValue)
        phase = cause == .warmTimeout ? .off : .ended(cause)
        refreshVoiceState()
    }

    /// Warm time passed with the mic closed: OFF (call closed, summary kept, lens released).
    func goOff(reason: String) {
        guard phase != .off else { return }
        log.log("conv_session_end", data: ["reason": .string(reason), "duration_s": .double(sessionStart == 0 ? 0 : now - sessionStart),
                                           "turns": .int(turns.count)])
        gate.close(.ended)
        teardownConversation(reason: reason)
        phase = .off
        refreshVoiceState()
    }

    static func isEnded(_ p: VoiceSessionPhase) -> Bool { if case .ended = p { return true }; return false }

    private func teardownConversation(reason: String) {
        discardRenewal(reason: "end")
        coldStartBeganAt = nil
        coldRetrying = false
        interruptionBook.reset()
        clearDroppedReruns()   // Patch M2 review: a cut-off lookup never carries into another conversation
        generation += 1
        callInFlight = false
        openGateOnConnect = false
        talkWithdrawn = false
        talkSourceInForce = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectTimerPending = false
        routeCheckTask?.cancel()
        routeCheckTask = nil
        contextTask?.cancel()
        contextTask = nil
        pendingQuietCard = nil
        quietSpeechUntilNextTurn = false
        finalizeTurn()
        tools.cancelAll()
        fastAnswersStop(reason: "end")   // W2 fast answers FA0-2: open lookup turns are written now
        resetSpeechOutput()   // s1025 r2 (item 4): the next conversation's route decides the speaker rule
        // Ending silences Aster at once (local playout flushed); only the mic earcons still play.
        if asterSpeaking || responseActive {
            realtime.interrupt(cancelResponse: ResponseCancelRule.sendCancel(responseActive: responseActive))
        }
        // The mic-close earcon (gate closed by the caller) plays on this call's path: close after it (T3).
        closeCallAfterEarcons(deactivateAudio: true)
        if options?.audioConfig == .c2 {
            speech.setMuted(true)
            speech.stop()
        }
        let lines = (history?.current?.lines ?? []).map { ConversationSummary.Line(fromWearer: $0.speaker == .you, text: $0.text) }
        if history?.retention.days == nil {
            // History Off: nothing about this conversation outlives it, not even in memory.
            backgroundSummary = nil
            backgroundSourceId = nil
        } else if let summary = ConversationSummary.background(topic: history?.current?.topic, lines: lines) {
            backgroundSummary = summary
            backgroundSourceId = history?.currentId
        }
        history?.end()
        conversationOpen = false
        resetMemoryConversation()
        callId = nil
        channelOpen = false
        callDead = false
        carryOver = nil
        baseInstructions = nil
        sessionStart = 0
        options = nil
        resultReadyTopic = nil
        resumedChip = nil
        lastEndReason = reason
        resetResponseBookkeeping()
        stopTicker()
        // Patch M2 K6/K7: no conversation, no kept input and no background task.
        sessionM2.callLostAt = nil
        applyBackgroundMicPolicy(reason: "ended", live: false)
        endConversationBackgroundTask(reason: "ended")
        Task { @MainActor [weak self] in await self?.lensController?.conversationDidEnd() }
    }

    func resetResponseBookkeeping() {
        responseActive = false
        responseHadAudio = false
        sawNonWaitTool = false
        wearerSpeaking = false
        awaitingReplySince = nil
        thinkingWithdrawn = false
        handledCallIds = []
        replyText = ""
        pendingWearerLine = nil
        lastPlayout = false
        bargedIn = false
        // A new call (or the end): nothing of the old call's speech may hold the new one.
        speakingHold.reset()
        holdLog = SpeakingHoldLog()
        pendingSpeakingReleased = false
        vadSplit.reset()
        localEos.reset()
        // int-next-2b check: what an echo's reply queued on the old call is not the new call's to clear.
        addOns.echoClearAtDrain = nil
        currentResponseId = nil
        responseHadShowCard = false
    }

    // MARK: Forget this conversation (§6.3)

    /// Deletes this conversation's transcript and card log from this phone and starts a fresh
    /// Realtime session; saved notes are kept (they live on aster-api). Returns how many notes
    /// were kept. OpenAI's own retention is not affected, and nothing here says otherwise.
    @discardableResult
    func forgetThisConversation() -> Int {
        var kept = 0
        if let h = history, let id = h.currentId { kept = h.delete(id) }
        transcript.removeAll()
        lensCaptions.removeAll()
        backgroundSummary = nil
        backgroundSourceId = nil
        carryOver = nil
        lastUserUtterance = nil
        currentTurnUtterance = nil
        // Next phone build (early crash hunt, addressing-1): and the addressing book's words, so a decline decided after
        // this never brings the forgotten answer back as a card or a note.
        addressingBook.forgetWords()
        log.log("conv_forget_conversation", data: ["kept_notes": .int(kept)])
        if conversationOpen {
            history?.begin()
            // S1023 fix privacy#4: the conversation is still off the record (the controller, the rail and the context
            // block say so), so the new record is too: History keeps nothing of it, the archive never opens it
            // (`onOffRecord`) and a later session's RECENT CONVERSATION never carries it. The journal is already off.
            if offRecord { history?.setOffRecord() }
        }
        tools.sessionRenewed(keepMemoryContext: false)
        let line: String
        switch kept {
        case 0: line = "Deleted from this phone."
        case 1: line = "Deleted from this phone. Your one saved note is kept."
        default: line = "Deleted from this phone. Your \(kept) saved notes are kept."
        }
        notice = PhoneNotice(id: "forgot_conversation", channel: .info, phoneText: line, spoken: line)
        if phase == .live, !callDead, channelOpen {
            // The server refuses a new call within its per-device interval: wait it out first,
            // keeping the current call meanwhile (the transcript is already gone from this phone).
            let wait = voiceCallIntervalRemaining()
            Task { @MainActor [weak self] in
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                guard let self, self.phase == .live, !self.callDead, self.channelOpen else { return }
                await self.rotate(kind: .fresh)
                if self.phase == .live, self.channelOpen, self.gate.isOpen { self.tools.speak(line, reason: "forget_conversation") }
            }
        }
        return kept
    }

    /// A conversation was deleted from History (or all were): its in-memory summary must not
    /// reach the next session's context (§10.3).
    func historyDeleted(ids: Set<UUID>?) {
        recentContextHistoryDeleted(ids)
        let affected: Bool
        if let ids { affected = backgroundSourceId.map(ids.contains) ?? false } else { affected = true }
        guard affected else { return }
        backgroundSummary = nil
        backgroundSourceId = nil
        if let ids, let current = history?.currentId, !ids.contains(current) {
            // Another conversation is live; its own carry-over stays.
        } else {
            carryOver = nil
        }
        log.log("conv_background_cleared", data: ["all": .bool(ids == nil)])
        scheduleContextUpdate()
    }

    // MARK: Error codes

    static func audioErrorCode(_ error: Error) -> String {
        guard let error = error as? AudioRouteError else { return "audio_route" }
        switch error {
        case .microphonePermissionDenied: return "mic_permission"
        case .noGlassesHFPInput: return "no_glasses_mic"
        case .noEarbudsHFPInput: return "no_earbuds_mic"
        case .routeNotVerified: return "route_not_verified"
        case .session: return "audio_session"
        case .cancelled: return "audio_cancelled"
        }
    }

    static func realtimeErrorCode(_ error: Error) -> String {
        if let error = error as? AsterAPIError { return error.code }
        guard let error = error as? RealtimeClientError else { return "connect_failed" }
        switch error {
        case .alreadyConnected: return "already_connected"
        case .notConnected: return "not_connected"
        case .dataChannelNotOpen: return "data_channel"
        case .offerFailed: return "offer_failed"
        case .exchangeFailed: return "exchange_failed"
        case .answerRejected: return "answer_rejected"
        case .timeout: return "connect_timeout"
        }
    }

    /// True while a phone call is active (to tell a call from Siri / other interruptions).
    static func phoneCallActive() -> Bool {
        CXCallObserver().calls.contains { !$0.hasEnded }
    }
}

// MARK: - Patch M2 (owner K): background mic, background task, hedge, renewal API

/// Per-controller bookkeeping for the Patch M2 K items. Kept beside the controller (a weak-keyed
/// table) because ConversationController.swift is outside package K's files.
@MainActor
final class SessionM2State {
    /// K6: "I lost the mic." once per episode.
    var micLost = MicLostEpisode()
    /// K9: when the current call went down (nil while it is up).
    var callLostAt: Double?
    /// K7: the background task covering an inactive audio session mid-conversation.
    var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// I-K3: the app-lifecycle / interruption observers (installed once per controller).
    var observers: [NSObjectProtocol] = []
    /// K6: the last `releaseInputWhenGateClosed` sent to the speech-path device.
    var releaseInput: Bool?
    /// Patch M2 review: the release of the kept input waits until the app has stayed active a few seconds
    /// and no remote playout is running (a Notification Center pull or Face ID must not rebuild the unit twice).
    var pendingRelease: Task<Void, Never>?
    /// Patch M2 review: policy-driven unit rebuilds this conversation (logged, for the H0 hardware check).
    var policyRebuilds = 0

    private static let table = NSMapTable<AnyObject, SessionM2State>.weakToStrongObjects()

    static func state(for owner: AnyObject) -> SessionM2State {
        if let existing = table.object(forKey: owner) { return existing }
        let created = SessionM2State()
        table.setObject(created, forKey: owner)
        return created
    }
}

extension ConversationController {
    var sessionM2: SessionM2State { SessionM2State.state(for: self) }

    // MARK: K8 hedge

    /// The call attempt `generation` is still the one the conversation wants (no Pause, no newer call).
    func hedgeStillWanted(generation gen: Int) -> Bool {
        guard gen == generation, !talkWithdrawn else { return false }
        switch phase {
        case .connecting, .reconnecting, .live: return true
        case .off, .ended, .offline: return false
        }
    }

    // MARK: K6 background mic

    /// I-K3: the app's scene / lifecycle changed ("active", "inactive", "background"). Called by the
    /// observers `installAppLifecycleHook` sets up (and may be called by AppModel.sceneDidChange).
    func appLifecycleChanged(_ appState: String) {
        applyBackgroundMicPolicy(reason: "app_" + appState, appState: appState)
        let live = conversationOpen && phase != .off && !Self.isEnded(phase)
        if appState == "active" {
            endConversationBackgroundTask(reason: "active")
        } else if live {
            beginConversationBackgroundTask(reason: "app_" + appState)
        }
        handleBackgroundWhilePaused(appState: appState)
    }

    /// Foundation patch F2-7: paused + backgrounded. Logs `conv_background_paused {branch}` and, with the audio yielded
    /// and no proven background reclaim, parks the call cleanly (carry-over kept; the next Talk reconnects) instead of
    /// letting iOS suspend the app under a live WebRTC call (df751234: transport died 73 s after backgrounding).
    func handleBackgroundWhilePaused(appState: String) {
        let branch = BackgroundPausePolicy.branch(appState: appState, live: phase == .live, micOpen: gate.isOpen,
                                                  callDead: callDead, audioYielded: audio.isYielded,
                                                  backgroundReclaimProven: backgroundReclaimProven)
        guard branch != .none else { return }
        log.log("conv_background_paused", data: ["branch": .string(branch.rawValue),
                                                 "paused_as": .string(voiceState.logName)])
        guard branch == .parkCall else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        discardRenewal(reason: "background_park")
        callDead = true
        channelOpen = false
        if sessionM2.callLostAt == nil { sessionM2.callLostAt = now }
        carryOver = buildCarryOver(cancelledSearch: tools.searchPending ? tools.searchQuery : nil)
        tools.cancelAll()
        realtime.close()
        refreshVoiceState()
    }

    /// K6: keep (or release) the speech-path input unit while the gate is closed.
    func applyBackgroundMicPolicy(reason: String, appState: String? = nil, live: Bool? = nil) {
        guard let device = realtime.speechPath else { return }
        let state = appState ?? AppModelAppState.current()
        device.noteAppState(state)
        let isLive = live ?? (conversationOpen && phase != .off && !Self.isEnded(phase))
        let release = BackgroundMicPolicy.releaseInputWhenGateClosed(appState: state, conversationLive: isLive)
        // Patch M2 review: keeping the input (inactive / background) applies at once; that is what makes the
        // lock-screen Talk work. Releasing it again on "active" waits `BackgroundMicPolicy.releaseSettle` seconds of
        // staying active, and never cuts remote playout. Any other change cancels a pending release.
        if release, isLive, reason == "app_active", sessionM2.releaseInput == false {
            scheduleSettledRelease(reason: reason)
            return
        }
        sessionM2.pendingRelease?.cancel()
        sessionM2.pendingRelease = nil
        setInputPolicy(release: release, reason: reason, appState: state)
    }

    private func setInputPolicy(release: Bool, reason: String, appState: String) {
        guard let device = realtime.speechPath, sessionM2.releaseInput != release else { return }
        let first = sessionM2.releaseInput == nil
        sessionM2.releaseInput = release
        device.setReleaseInputWhenGateClosed(release)
        if !first { sessionM2.policyRebuilds += 1 }
        log.log("mic_input_policy", data: ["keep_input": .bool(!release), "reason": .string(reason),
                                           "app_state": .string(appState), "mic_open": .bool(gate.isOpen),
                                           "policy_changes": .int(sessionM2.policyRebuilds)])
    }

    /// Patch M2 review: release the kept input once the app has stayed active and Aster is not speaking.
    private func scheduleSettledRelease(reason: String) {
        guard sessionM2.pendingRelease == nil else { return }
        let gen = generation
        sessionM2.pendingRelease = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(BackgroundMicPolicy.releaseSettle * 1_000_000_000))
            var waited = 0.0
            while let self, !Task.isCancelled, gen == self.generation {
                let state = AppModelAppState.current()
                guard state == "active" else { self.sessionM2.pendingRelease = nil; return }
                if BackgroundMicPolicy.mayRebuildNow(remotePlayout: self.realtime.playoutActive,
                                                     waitedSeconds: waited) {
                    self.sessionM2.pendingRelease = nil
                    self.setInputPolicy(release: true, reason: reason + "_settled", appState: state)
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
                waited += 0.5
            }
        }
    }

    /// K6 (audit E2): after a Talk opened the gate, capture must really run (one retry after 300 ms).
    /// Logged `mic_capture_check`. In the background a failed start closes the gate again with no
    /// speech and the lens note "Mic needs the phone"; in the foreground the old path stays (the
    /// frame clock decides). Returns false when the mic was closed again.
    func verifyCaptureAfterTalk(stage: String, source: TalkSource) async -> Bool {
        let speechPath = realtime.factoryMode == .speechPath ? realtime.speechPath : nil
        guard let device = speechPath,
              BackgroundMicPolicy.checksCapture(speechPathDevice: true,
                                                usesWebRTCMic: options?.audioConfig.usesWebRTCMic ?? false,
                                                gateOpen: gate.isOpen) else { return true }
        let gen = generation
        var ok = await device.captureRunning()
        var retried = false
        if !ok {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard gen == generation, gate.isOpen else { return gate.isOpen }
            retried = true
            ok = await device.retryCaptureStart()
        }
        let appState = AppModelAppState.current()
        log.log("mic_capture_check", data: ["stage": .string(stage), "ok": .bool(ok), "retried": .bool(retried),
                                            "source": .string(source.rawValue), "app_state": .string(appState)])
        guard !ok, appState != "active" else { return true }
        // The mic never started: close it again without a word (discretion), say why on the lens.
        closedAs = .paused(.micLost)
        gate.close(.micLost)
        notice = PhoneNotice(id: "mic_needs_phone", channel: .degraded, phoneText: BackgroundMicPolicy.phoneText, spoken: nil)
        Task { @MainActor [weak self] in
            _ = await self?.lensController?.presentAppCard(
                .problem(glyph: .exclamationCircle, fact: BackgroundMicPolicy.lensFact, wayOut: BackgroundMicPolicy.lensWayOut),
                rail: LensRail(.micOff, primary: .retryMic))
        }
        refreshVoiceState()
        return false
    }

    // MARK: K7 background task

    func beginConversationBackgroundTask(reason: String) {
        guard sessionM2.backgroundTask == .invalid else { return }
        let state = sessionM2
        let log = self.log
        let id = UIApplication.shared.beginBackgroundTask(withName: "aster.conversation") {
            // Expired: iOS may suspend the app now. End it (required) and say so in the log.
            log.log("conv_background_task", data: ["phase": "expired"])
            if state.backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(state.backgroundTask)
                state.backgroundTask = .invalid
            }
        }
        guard id != .invalid else { return }
        state.backgroundTask = id
        let remaining = UIApplication.shared.backgroundTimeRemaining
        log.log("conv_background_task", data: ["phase": "begin", "reason": .string(reason),
                                               "remaining_s": remaining.isFinite && remaining < 1e6 ? .double(remaining) : .string("unbounded")])
    }

    func endConversationBackgroundTask(reason: String) {
        guard sessionM2.backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(sessionM2.backgroundTask)
        sessionM2.backgroundTask = .invalid
        log.log("conv_background_task", data: ["phase": "end", "reason": .string(reason)])
    }

    /// I-K3: observes the app's lifecycle and audio interruptions for the K6 / K7 rules. Installed
    /// once per controller, at the first conversation.
    func installAppLifecycleHook() {
        let state = sessionM2
        guard state.observers.isEmpty else { return }
        let center = NotificationCenter.default
        let names: [(Notification.Name, String)] = [
            (UIApplication.willResignActiveNotification, "inactive"),
            (UIApplication.didEnterBackgroundNotification, "background"),
            (UIApplication.didBecomeActiveNotification, "active"),
        ]
        for (name, appState) in names {
            state.observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appLifecycleChanged(appState) }
            })
        }
        // K7: an interruption deactivates the audio session; while the app is not in front, a
        // background task buys the reclaim time before iOS suspends the app (94d1acfc: 571 s gone).
        state.observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                                  queue: .main) { [weak self] note in
            let raw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            MainActor.assumeIsolated {
                guard let self, let raw, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                let live = self.conversationOpen && self.phase != .off && !Self.isEnded(self.phase)
                if type == .began, live, AppModelAppState.current() != "active" {
                    self.beginConversationBackgroundTask(reason: "interruption")
                }
            }
        })
    }

    // MARK: I-K2 renewal with new options

    /// I-K2: renew the live call with new options (the camera grant, C12) through the Build B
    /// make-before-break hand-over: the next call is opened in the background with `cameraEnabled`
    /// and swapped in at the next free floor (tasks handed over, `tools.handOverToRenewedCall()`); the
    /// mic gate is carried untouched (no earcon, T1). Without the hand-over (flag off or an older
    /// server) it is today's close-then-open rotation. Always renews when a live call exists, even if
    /// the caller already set the option (C sets `options.cameraEnabled` first). Logs `conv_renew
    /// {phase: requested | options_only}`. Package C adopts its `CallRenewing` protocol with
    /// `extension ConversationController: CallRenewing {}` (this exact signature).
    func renewCall(reason: String, cameraEnabled: Bool) {
        options?.cameraEnabled = cameraEnabled
        lastOptions?.cameraEnabled = cameraEnabled
        guard options != nil, phase == .live, !callDead, channelOpen, !callInFlight else {
            // No live call: the next connect uses the new options.
            log.log("conv_renew", data: ["phase": "options_only", "reason": .string(reason), "camera": .bool(cameraEnabled)])
            return
        }
        if RenewalHandover.mode(flagOn: experience.flagRenewalHandover, noOverlapAnswers: renewalNoOverlapAnswers) == .handover {
            discardRenewal(reason: "renew_" + reason)
            log.log("conv_renew", data: ["phase": "requested", "reason": .string(reason), "camera": .bool(cameraEnabled),
                                         "mode": "handover"])
            startRenewalPreOpen(at: now)
            return
        }
        log.log("conv_renew", data: ["phase": "requested", "reason": .string(reason), "camera": .bool(cameraEnabled),
                                     "mode": "rotation"])
        Task { @MainActor [weak self] in await self?.rotate(kind: .rotation) }
    }
}
