// AudioRoute: AVAudioSession configuration per audio config + route snapshots.
// Owner: G2.
//
// Contract (INTERFACES.md "Audio"):
// - `configure(for:)` sets category/mode/options for the config, activates the
//   session, selects the preferred input, waits up to `settleTimeout` for the
//   route to settle and returns the verified RouteSnapshot. It throws
//   `AudioRouteError.routeNotVerified` when the expected route never appears.
//   Configure BEFORE RealtimeClient.connect (RTCAudioSession.useManualAudio).
// - Every route change, interruption and media-services reset is logged to
//   ProbeLog ("audio_route_change", "audio_interruption", ...) and yielded on
//   `events`. Recovery attempts are logged as "audio_recover".
// - `deactivate()` cancels a `configure` in flight: configure re-checks a token
//   after every await and before activating/selecting, and throws
//   `AudioRouteError.cancelled` (deactivating again if it had activated), so a
//   late configure can never re-activate the session after a voice session ended.
//   A media-services reset is only reported; the consumer ends the session.
// - `expectedRouteHolds(for:_:)` is the per-config route predicate used by
//   `configure`'s settle step and re-checked by ConversationController after
//   WebRTC enables audio, on the first inbound audio and on route changes.
// - C4 always uses mode `.default`: Apple documents that `.voiceChat` enables
//   the Bluetooth HFP option, which would break C4's A2DP-only output. The
//   stock WebRTC audio device still runs VoiceProcessingIO, which Apple
//   documents can implicitly switch a session to voice chat, so the effective
//   mode is logged ("effective_mode") next to the requested one
//   ("requested_mode"). A real A2DP-only C4 would need a custom RTCAudioDevice
//   (RemoteIO / AVAudioEngine without VPIO), and C4 would then have no OS echo
//   cancellation; that is not built.
// - Documented (Meta microphones-and-speakers page), NOT hardware-verified:
//   glasses HFP is 8 kHz mono and HFP/A2DP are mutually exclusive. Nothing in
//   this file has been run against real glasses; the verification step only
//   proves what AVAudioSession *reports*, not what is audible.
//
// Lens-experience changes (P4; LENS_EXPERIENCE.md §4.3, PM 5, PM 17):
// - The route is chosen ONCE per conversation, after `routeQuiet` (600 ms) without
//   route changes [HW H0]. A later `configure` in the same conversation keeps the
//   chosen input when iOS still lists it. `setPreferredInput` is never called
//   mid-call: the old re-selection on route changes only logs now
//   (`audio_recover step:"reselect_suppressed"`); a lost route is the consumer's call.
// - `pausedOtherAudio` records `isOtherAudioPlaying` just before Aster activates the
//   session (the §4.3 music rule).
// - `yieldToOtherAudio()` / `reclaim()` release and retake the session while the
//   Realtime session stays open, so the wearer's audio resumes while the mic is closed.
//   Stop audio IO first (`RealtimeClient.setAudioSuspended(true)`).
// - After an interruption (call, Siri) the session is NOT re-activated automatically
//   (`reactivateAfterInterruption`, default false): Aster resumes into PAUSED and the
//   wearer's audio is restored (PM 17); the next Talk calls `reclaim()`.
// - `isHalfDuplex(for:)` per route from G6 echo verdicts (`echoVerdicts`) [HW H6].
//
// Big round (owner R; docs/lens-fix/FIX_PLAN.md §1.4, §10 item 2):
// - `hfpActive` / `lastHFPChangeMonoNs`: true while Aster's session is active AND the route has a
//   Bluetooth HFP port. Every flip yields `.hfpChanged(active:)` and logs `audio_hfp`. The DAT
//   session lifecycle never creates or stops a session while HFP is up or within 3 s of a flip
//   (SessionLifecyclePolicy). What AVAudioSession reports is not proof of what the glasses do.
// - Interruptions log `reason` and `secondary_silenced` (AVAudioSession's
//   `secondaryAudioShouldBeSilencedHint`) to find the interrupting source; `.interruptionEnded`
//   carries `shouldResume` for ConversationController's auto-resume (InterruptionResume).
//
// Portions adapted from:
//   hermes-glasses, HermesGlasses/Services/HermesAudioManager.swift (commit cc6b31af):
//     the glasses-name markers, the "glasses HFP first / headset = HFP that is
//     NOT the glasses" port choice, `.default` mode for HFP, and the bounded
//     3 s route wait.
//     MIT License. Copyright (c) 2026 Prasanth Sasikumar.
//   OpenVision, OpenVision/Services/Audio/AudioSessionManager.swift (commit 1e88c3f2):
//     "set the category with .allowBluetoothHFP and activate the session first;
//     only then does iOS list the HFP input in availableInputs".
//     MIT License. Copyright (c) 2026 OpenVision Contributors.
//   (OpenVision's `!isModelSpeaking` input gate and device-held key are NOT used.)
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy
//   of this software and associated documentation files (the "Software"), to deal
//   in the Software without restriction, including without limitation the rights
//   to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//   copies of the Software, and to permit persons to whom the Software is
//   furnished to do so, subject to the following conditions:
//
//   The above copyright notice and this permission notice shall be included in all
//   copies or substantial portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//   IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//   FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//   AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//   LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//   OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//   SOFTWARE.

import AVFoundation
import Foundation

/// Mic/output configurations from PLAN.md §3c. C3 (camera in-stream audio) is deferred.
enum AudioConfig: String, CaseIterable, Codable, Sendable, Identifiable {
    /// Glasses HFP mic + HFP output (8 kHz). WebRTC mic track = glasses.
    case c1 = "C1"
    /// DAT Speech on-glasses ASR text -> Realtime text items; reply audio over A2DP; half-duplex. Experimental (Speech).
    case c2 = "C2"
    /// Phone built-in mic + A2DP output to the glasses.
    case c4 = "C4"
    /// Earbuds HFP mic + earbuds output; glasses used only as the lens.
    case c5 = "C5"

    var id: String { rawValue }
    /// Value sent in `POST /api/device/voice/call` body field `audioConfig`.
    var wireValue: String { rawValue }

    var title: String {
        switch self {
        case .c1: return "C1 glasses mic (HFP)"
        case .c2: return "C2 glasses ASR text (Speech)"
        case .c4: return "C4 phone mic + A2DP"
        case .c5: return "C5 earbuds HFP"
        }
    }

    /// The config the wearer's mic preference asks for (§11.5 "Mic"). The mapping lives in the
    /// pure `GlassesOnlyRoute` (owner G, BIG_ROUND_PLAN requirement 2). C2 is never a preference.
    init(preferredMic: PreferredMic) {
        self = AudioConfig(rawValue: GlassesOnlyRoute.config(forPreferredMic: preferredMic.rawValue)) ?? .c1
    }

    /// Route kind for the duplex table and logs.
    var routeKind: AudioRouteKind {
        switch self {
        case .c1: return .glassesHFP
        case .c2: return .glassesASRText
        case .c4: return .phoneMicA2DP
        case .c5: return .earbudsHFP
        }
    }

    /// True when the WebRTC mic track carries audio (false for C2: text input only).
    var usesWebRTCMic: Bool { self != .c2 }
    /// True when the config relies on DAT features Meta labels experimental.
    var isExperimental: Bool { self == .c2 }
}

/// One audio port as seen by AVAudioSession.
struct PortSnapshot: Codable, Sendable, Equatable {
    let portType: String
    let portName: String
    let uid: String
}

/// Route state at one instant. Logged on route changes, configure, route checks,
/// probe steps, and inside every `turn_timing` record (captured when the turn began).
struct RouteSnapshot: Codable, Sendable, Equatable {
    let monoNs: UInt64
    let category: String
    let mode: String
    let inputs: [PortSnapshot]
    let outputs: [PortSnapshot]
    let sampleRate: Double
    let ioBufferDuration: Double
    let inputNumberOfChannels: Int
    let outputNumberOfChannels: Int

    var inputIsBluetoothHFP: Bool { inputs.contains { $0.portType == AVAudioSession.Port.bluetoothHFP.rawValue } }
    var outputIsBluetoothA2DP: Bool { outputs.contains { $0.portType == AVAudioSession.Port.bluetoothA2DP.rawValue } }

    func asJSON() -> JSONValue {
        guard let data = try? JSONEncoder().encode(self), let value = JSONValue.decode(data) else { return .null }
        return value
    }

    static let empty = RouteSnapshot(monoNs: 0, category: "", mode: "", inputs: [], outputs: [], sampleRate: 0,
                                     ioBufferDuration: 0, inputNumberOfChannels: 0, outputNumberOfChannels: 0)
}

enum AudioRouteEvent: Sendable {
    case routeChanged(reason: String, snapshot: RouteSnapshot)
    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    case mediaServicesReset
    /// Aster's session holds (or released) a Bluetooth HFP route (FIX_PLAN §1.4).
    case hfpChanged(active: Bool)
}

enum AudioRouteError: Error, Sendable {
    case microphonePermissionDenied
    case noGlassesHFPInput(available: [PortSnapshot])
    case noEarbudsHFPInput(available: [PortSnapshot])
    case routeNotVerified(RouteSnapshot)
    case session(String)
    /// `deactivate()` ran while this configure was in flight.
    case cancelled
}

@MainActor
final class AudioRoute {
    /// How long to wait for the route to settle after selecting an input (Meta docs suggest ~2 s).
    var settleTimeout: TimeInterval = 3
    /// Echo-cancellation experiment switch for the playAndRecord configs (C1/C4/C5):
    /// false = mode `.default` (plan default; Hermes reports `.voiceChat` DSP gating
    /// HFP speech), true = mode `.voiceChat`. Applies at the next `configure`.
    /// NOTE: WebRTC's iOS audio device always uses the VoiceProcessingIO unit;
    /// this flag changes only the AVAudioSession mode, not whether VPIO runs.
    var voiceChatMode = false
    /// True when activating Aster's session paused the wearer's own audio (music, podcast)
    /// (LENS_EXPERIENCE.md §4.3 music rule): `isOtherAudioPlaying` read just before the
    /// first activation of a conversation, and again before each `reclaim()`.
    private(set) var pausedOtherAudio = false
    #if DEBUG
    /// Quality 25 Oct r3 follow-up: hosted tests stand in for a session that paused the wearer's own audio (the simulator
    /// has none to pause).
    func debugSetPausedOtherAudioForTests(_ paused: Bool) { pausedOtherAudio = paused }
    #endif
    /// The input was chosen for this conversation (reset by `deactivate()`).
    private(set) var routeChosen = false
    /// The session was released with `yieldToOtherAudio()` (or by an interruption) and
    /// not yet retaken with `reclaim()`.
    private(set) var isYielded = false
    /// Re-activate the session when an interruption ends (old behaviour). Default false:
    /// Aster resumes into PAUSED and gives the wearer's audio back (§4.2, PM 17).
    var reactivateAfterInterruption = false
    /// Route changes must stop for this long before the input is chosen (PM 5). [HW H0]
    var routeQuiet = RouteQuietTracker()
    /// G6 echo test results per route; untested routes stay full duplex (§4.1). [HW H6]
    var echoVerdicts: [AudioRouteKind: EchoVerdict] = [:]
    private(set) var currentConfig: AudioConfig?
    /// The input port `configure` selected (nil for C2 / when none was chosen).
    private(set) var selectedInput: PortSnapshot?
    /// Aster's audio session is active (set on configure / reclaim / re-activation; cleared on
    /// deactivate / yield / interruption). Not read back from iOS (no API for it).
    private(set) var sessionActive = false
    /// True while the session is active AND the route has a Bluetooth HFP port (FIX_PLAN §1.4).
    private(set) var hfpActive = false
    /// An HFP configure / reclaim is between `setActive(true)` and its end (review fix): HFP is
    /// reported up meanwhile (`SessionLifecyclePolicy.hfpReportedActive`).
    private var hfpTransitioning = false
    /// When `hfpActive` last flipped (ProbeClock ns); nil = never this run.
    private(set) var lastHFPChangeMonoNs: UInt64?
    /// F2 review fix: the `refreshHFP` reason of the last flip ("route_change:<iOS reason>", "reselect_failed", ...).
    private(set) var lastHFPChangeReason: String?
    private let log: ProbeLog
    private var continuation: AsyncStream<AudioRouteEvent>.Continuation?
    private var observers: [NSObjectProtocol] = []
    private var lastRecoveryNs: UInt64 = 0
    private var configureInFlight = false
    /// Bumped by `deactivate()`; a configure that sees a different value stops.
    private var configureToken = 0

    /// Route / interruption events. Single consumer (ConversationController).
    let events: AsyncStream<AudioRouteEvent>

    init(log: ProbeLog = .shared) {
        self.log = log
        var captured: AsyncStream<AudioRouteEvent>.Continuation?
        self.events = AsyncStream { captured = $0 }
        self.continuation = captured
    }

    /// Heuristic: an HFP/A2DP port whose name looks like Meta glasses
    /// (e.g. contains "Ray-Ban", "Meta", "Oakley"). Tunable; logged with every decision.
    /// Marker list adapted from Hermes (MIT, see header). The real port name of the
    /// founder's glasses is not yet known; the probe log records it.
    nonisolated static func looksLikeGlasses(_ portName: String) -> Bool {
        GlassesOnlyRoute.looksLikeGlasses(portName)
    }

    /// Requests iOS record permission (needed for C1/C4/C5; HFP uses the iOS mic permission).
    func requestRecordPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    // MARK: - Configure

    /// Configures and activates AVAudioSession for `config`. See file header contract.
    /// - C1: .playAndRecord, .default (or .voiceChat), [.allowBluetoothHFP]; preferred input = glasses HFP port.
    /// - C2: .playback / .spokenAudio (A2DP output only; text comes from DAT Speech).
    /// - C4: .playAndRecord, [.allowBluetoothA2DP]; preferred input = built-in mic; output must be A2DP.
    /// - C5: .playAndRecord, [.allowBluetoothHFP]; preferred input = HFP port that does NOT look like glasses.
    func configure(for config: AudioConfig) async throws -> RouteSnapshot {
        if currentConfig != config { routeChosen = false }
        currentConfig = config
        if !routeChosen { selectedInput = nil }
        configureInFlight = true
        defer { configureInFlight = false }
        let token = configureToken
        let beginNs = ProbeClock.monoNs()
        log.log("audio_configure_begin", data: ["config": .string(config.rawValue),
                                                "voice_chat_mode": .bool(voiceChatMode),
                                                "requested_mode": .string(requestedMode(for: config).rawValue),
                                                "route": snapshot().asJSON()])
        do {
            let snap = try await configureBody(config, token: token)
            hfpTransitioning = false
            setSessionActive(true, reason: "configure")
            log.log("audio_configure_end", data: [
                "config": .string(config.rawValue), "ok": true,
                "ms": .double(ProbeClock.ms(from: beginNs, to: ProbeClock.monoNs())),
                "selected_input": selectedInput.map(Self.portJSON) ?? .null,
                "requested_mode": .string(requestedMode(for: config).rawValue),
                "effective_mode": .string(AVAudioSession.sharedInstance().mode.rawValue),
                "route": snap.asJSON(),
            ])
            return snap
        } catch {
            // A failed / cancelled configure: reconcile, so a flip back down refreshes the HFP
            // change time (the 3 s quiet rule then starts from now).
            if hfpTransitioning {
                hfpTransitioning = false
                refreshHFP(reason: "configure_failed", snap: snapshot())
            }
            log.log("audio_configure_end", data: [
                "config": .string(config.rawValue), "ok": false,
                "ms": .double(ProbeClock.ms(from: beginNs, to: ProbeClock.monoNs())),
                "error": .string(String(describing: error)),
                "route": snapshot().asJSON(),
            ])
            throw error
        }
    }

    /// The AVAudioSession mode `configure` asks for. C4 is always `.default`
    /// (`.voiceChat` enables HFP per Apple's docs); C1/C5 follow `voiceChatMode`.
    func requestedMode(for config: AudioConfig) -> AVAudioSession.Mode {
        switch config {
        case .c1, .c5: return voiceChatMode ? .voiceChat : .default
        case .c4: return .default
        case .c2: return .spokenAudio
        }
    }

    /// The config's expected route: C1/C5 = the selected HFP input is present;
    /// C4 = built-in mic in + A2DP out; C2 = A2DP out. Same predicates as settle.
    func expectedRouteHolds(for config: AudioConfig, _ snap: RouteSnapshot) -> Bool {
        switch config {
        case .c1, .c5:
            guard let wanted = selectedInput else {
                // No input chosen yet: C1 accepts only a glasses-named HFP input (glasses only).
                let hfp = snap.inputs.filter { $0.portType == AVAudioSession.Port.bluetoothHFP.rawValue }
                return config == .c1 ? hfp.contains { GlassesOnlyRoute.looksLikeGlasses($0.portName) } : !hfp.isEmpty
            }
            return snap.inputs.contains { $0.uid == wanted.uid && $0.portType == AVAudioSession.Port.bluetoothHFP.rawValue }
        case .c4:
            return snap.inputs.contains { $0.portType == AVAudioSession.Port.builtInMic.rawValue } && snap.outputIsBluetoothA2DP
        case .c2:
            return snap.outputIsBluetoothA2DP
        }
    }

    /// Throws `.cancelled` when `deactivate()` ran since `token` was taken. If this
    /// configure had already activated the session, it is deactivated again.
    private func ensureCurrent(_ token: Int, activated: Bool) throws {
        guard token != configureToken else { return }
        if activated {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        log.log("audio_configure_cancelled", data: ["deactivated_again": .bool(activated)])
        throw AudioRouteError.cancelled
    }

    private func configureBody(_ config: AudioConfig, token: Int) async throws -> RouteSnapshot {
        let session = AVAudioSession.sharedInstance()

        if config.usesWebRTCMic {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: break
            case .denied: throw AudioRouteError.microphonePermissionDenied
            default:
                guard await requestRecordPermission() else { throw AudioRouteError.microphonePermissionDenied }
            }
        }
        try ensureCurrent(token, activated: false)

        let recordMode = requestedMode(for: config)
        do {
            switch config {
            case .c1, .c5:
                try session.setCategory(.playAndRecord, mode: recordMode, options: [.allowBluetoothHFP])
            case .c4:
                try session.setCategory(.playAndRecord, mode: recordMode, options: [.allowBluetoothA2DP])
            case .c2:
                // A2DP is the default Bluetooth output for .playback.
                try session.setCategory(.playback, mode: .spokenAudio, options: [])
            }
            // §4.3 music rule: was the wearer's audio playing before Aster took the session?
            if !routeChosen || isYielded { pausedOtherAudio = session.isOtherAudioPlaying }
            // Activate first: only then does iOS list the HFP input (OpenVision note, MIT).
            if config == .c1 || config == .c5 { markHFPTransitioning("configure_begin") }
            try session.setActive(true)
            isYielded = false
        } catch {
            throw AudioRouteError.session(String(describing: error))
        }

        // PM 5: choose the input once per conversation; keep it when iOS still lists it.
        if routeChosen, let kept = selectedInput,
           session.availableInputs?.contains(where: { $0.uid == kept.uid }) == true || config == .c2 {
            log.log("audio_route_change", data: ["reason": "route_kept", "config": .string(config.rawValue),
                                                 "port": Self.portJSON(kept)])
        } else {
            switch config {
            case .c1, .c5:
                let port = try await waitForHFPInput(wantGlasses: config == .c1, token: token)
                try selectPreferred(port)
            case .c4:
                try await waitForQuietRoute(token: token)
                if let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                    try selectPreferred(builtIn)
                }
            case .c2:
                break
            }
            routeChosen = true
        }
        let snap = try await settle(config, token: token) { self.expectedRouteHolds(for: config, $0) }
        try ensureCurrent(token, activated: true)
        return snap
    }

    /// Polls `availableInputs` (100 ms steps, up to `settleTimeout`) for an HFP port.
    /// wantGlasses = true: only a glasses-named HFP port (`GlassesOnlyRoute.pickHFPInput`);
    /// another headset never carries the conversation (throws `noGlassesHFPInput`).
    /// wantGlasses = false (C5): only HFP ports that do NOT look like the glasses;
    /// never falls back to the glasses (that would bring back the call screen).
    private func waitForHFPInput(wantGlasses: Bool, token: Int) async throws -> AVAudioSessionPortDescription {
        let session = AVAudioSession.sharedInstance()
        let deadline = ProbeClock.monoNs() + UInt64(settleTimeout * 1_000_000_000) + routeQuiet.quietNs
        var available: [AVAudioSessionPortDescription] = []
        repeat {
            try ensureCurrent(token, activated: true)
            available = session.availableInputs ?? []
            // PM 5: wait for the route to stop changing before choosing (bounded by the deadline).
            if !routeQuiet.isQuiet(at: ProbeClock.monoNs()) && ProbeClock.monoNs() + 100_000_000 < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
                continue
            }
            let hfp = available.filter { $0.portType == .bluetoothHFP }
            // Glasses only (review fix): C1 never falls back to a non-glasses HFP port.
            let pick = GlassesOnlyRoute.pickHFPInput(hfp.map(\.portName), wantGlasses: wantGlasses).map { hfp[$0] }
            if let pick {
                log.log("audio_route_change", data: [
                    "reason": "input_selected",
                    "want_glasses": .bool(wantGlasses),
                    "glasses_name_match": .bool(Self.looksLikeGlasses(pick.portName)),
                    "port": Self.portJSON(Self.port(pick)),
                    "available": .array(available.map { Self.portJSON(Self.port($0)) }),
                ])
                return pick
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        } while ProbeClock.monoNs() < deadline
        let ports = available.map(Self.port)
        throw wantGlasses ? AudioRouteError.noGlassesHFPInput(available: ports)
                          : AudioRouteError.noEarbudsHFPInput(available: ports)
    }

    /// Waits (bounded by `settleTimeout`) until no route change happened for `routeQuiet`.
    private func waitForQuietRoute(token: Int) async throws {
        let start = ProbeClock.monoNs()
        let deadline = start + UInt64(settleTimeout * 1_000_000_000)
        while !routeQuiet.isQuiet(at: ProbeClock.monoNs()) && ProbeClock.monoNs() < deadline {
            try ensureCurrent(token, activated: true)
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        log.log("audio_route_change", data: ["reason": "quiet", "waited_ms": .double(ProbeClock.ms(from: start, to: ProbeClock.monoNs())),
                                             "quiet": .bool(routeQuiet.isQuiet(at: ProbeClock.monoNs()))])
    }

    private func selectPreferred(_ port: AVAudioSessionPortDescription) throws {
        do {
            try AVAudioSession.sharedInstance().setPreferredInput(port)
            selectedInput = Self.port(port)
        } catch {
            throw AudioRouteError.session("setPreferredInput: \(error)")
        }
    }

    /// Waits up to `settleTimeout` for `verify` to hold on the current route.
    private func settle(_ config: AudioConfig, token: Int, verify: (RouteSnapshot) -> Bool) async throws -> RouteSnapshot {
        let start = ProbeClock.monoNs()
        let deadline = start + UInt64(settleTimeout * 1_000_000_000)
        try ensureCurrent(token, activated: true)
        var snap = snapshot()
        while !verify(snap) {
            if ProbeClock.monoNs() >= deadline { throw AudioRouteError.routeNotVerified(snap) }
            try? await Task.sleep(nanoseconds: 100_000_000)
            try ensureCurrent(token, activated: true)
            snap = snapshot()
        }
        log.log("audio_route_change", data: ["reason": "verified", "config": .string(config.rawValue),
                                             "settle_ms": .double(ProbeClock.ms(from: start, to: ProbeClock.monoNs())),
                                             "route": snap.asJSON()])
        return snap
    }

    // MARK: - Snapshot

    /// Reads the current route. Cheap; call at every turn boundary.
    func snapshot() -> RouteSnapshot {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute
        return RouteSnapshot(monoNs: ProbeClock.monoNs(), category: session.category.rawValue, mode: session.mode.rawValue,
                             inputs: route.inputs.map(Self.port), outputs: route.outputs.map(Self.port),
                             sampleRate: session.sampleRate, ioBufferDuration: session.ioBufferDuration,
                             inputNumberOfChannels: session.inputNumberOfChannels,
                             outputNumberOfChannels: session.outputNumberOfChannels)
    }

    // MARK: - Observers

    /// Starts observing route-change / interruption / media-reset notifications. Idempotent.
    func startObserving() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session,
                                            queue: .main) { [weak self] note in
            let raw = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            let previous = (note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription)
            let previousInputs = previous?.inputs.map(AudioRoute.port) ?? []
            let previousOutputs = previous?.outputs.map(AudioRoute.port) ?? []
            MainActor.assumeIsolated {
                self?.handleRouteChange(rawReason: raw, previousInputs: previousInputs, previousOutputs: previousOutputs)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session,
                                            queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            let reason = (note.userInfo?[AVAudioSessionInterruptionReasonKey] as? NSNumber)?.uintValue
            MainActor.assumeIsolated {
                self?.handleInterruption(rawType: type, rawOptions: options, rawReason: reason)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaReset() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereLostNotification, object: session,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.log.log("audio_media_reset", data: ["phase": "lost"]) }
        })
    }

    func stopObserving() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    private func handleRouteChange(rawReason: UInt?, previousInputs: [PortSnapshot], previousOutputs: [PortSnapshot]) {
        let reason = Self.reasonName(rawReason)
        routeQuiet.noteChange(at: ProbeClock.monoNs())
        let snap = snapshot()
        let expectedInputPresent = selectedInput.map { sel in snap.inputs.contains { $0.uid == sel.uid } }
        log.log("audio_route_change", data: [
            "reason": .string(reason),
            "config": currentConfig.map { .string($0.rawValue) } ?? .null,
            "expected_input_present": expectedInputPresent.map(JSONValue.bool) ?? .null,
            "previous_inputs": .array(previousInputs.map(Self.portJSON)),
            "previous_outputs": .array(previousOutputs.map(Self.portJSON)),
            "route": snap.asJSON(),
        ])
        continuation?.yield(.routeChanged(reason: reason, snapshot: snap))
        refreshHFP(reason: "route_change:" + reason, snap: snap)

        // Recovery: the selected input dropped out of the route (e.g. iOS fell
        // back to the built-in mic). Re-select it if it is still available.
        // Rate-limited so our own setPreferredInput cannot loop.
        guard !configureInFlight, expectedInputPresent == false,
              ["oldDeviceUnavailable", "newDeviceAvailable", "override", "categoryChange", "routeConfigurationChange"].contains(reason)
        else { return }
        attemptRecovery(trigger: "route_change:\(reason)")
    }

    private func handleInterruption(rawType: UInt?, rawOptions: UInt, rawReason: UInt?) {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            log.log("audio_interruption", data: ["phase": "unknown"])
            return
        }
        switch type {
        case .began:
            log.log("audio_interruption", data: ["phase": "began", "reason": rawReason.map { .int(Int($0)) } ?? .null,
                                                 "reason_name": .string(Self.interruptionReasonName(rawReason)),
                                                 "secondary_silenced": .bool(AVAudioSession.sharedInstance()
                                                     .secondaryAudioShouldBeSilencedHint),
                                                 "other_audio": .bool(AVAudioSession.sharedInstance().isOtherAudioPlaying),
                                                 "route": snapshot().asJSON()])
            // The system deactivated Aster's session.
            setSessionActive(false, reason: "interruption_began")
            continuation?.yield(.interruptionBegan)
        case .ended:
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume)
            log.log("audio_interruption", data: ["phase": "ended", "should_resume": .bool(shouldResume),
                                                 "secondary_silenced": .bool(AVAudioSession.sharedInstance()
                                                     .secondaryAudioShouldBeSilencedHint),
                                                 "route": snapshot().asJSON()])
            continuation?.yield(.interruptionEnded(shouldResume: shouldResume))
            if currentConfig != nil && !reactivateAfterInterruption {
                // PM 17: resume into PAUSED and give the wearer's audio back; the next Talk
                // calls `reclaim()`. Our session was deactivated by the interruption.
                isYielded = true
                do {
                    try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                    log.log("audio_recover", data: ["trigger": "interruption_ended", "step": "left_inactive_notified_others"])
                } catch {
                    log.log("audio_recover", data: ["trigger": "interruption_ended", "step": "left_inactive",
                                                    "error": .string(String(describing: error))])
                }
            } else if currentConfig != nil {
                // Re-activate even without shouldResume: this is a voice session the
                // user started. Activation may fail while another app holds audio.
                do {
                    try AVAudioSession.sharedInstance().setActive(true)
                    setSessionActive(true, reason: "interruption_reactivated")
                    log.log("audio_recover", data: ["trigger": "interruption_ended", "step": "reactivated"])
                } catch {
                    log.log("audio_recover", data: ["trigger": "interruption_ended", "step": "reactivate_failed",
                                                    "error": .string(String(describing: error))])
                }
                attemptRecovery(trigger: "interruption_ended")
            }
        @unknown default:
            log.log("audio_interruption", data: ["phase": "unknown_type", "raw": .int(Int(rawType))])
        }
    }

    private func handleMediaReset() {
        log.log("audio_media_reset", data: ["phase": "reset", "config": currentConfig.map { .string($0.rawValue) } ?? .null])
        // After a reset every audio object is invalid. The consumer
        // (ConversationController) ends the voice session and deactivates; this
        // class does not reconfigure itself (a queued reconfigure could
        // re-activate the session after that). A new Start configures afresh.
        continuation?.yield(.mediaServicesReset)
    }

    /// Records that the chosen input left the route. PM 5: re-selecting the input
    /// mid-call made glasses go deaf, so this never calls `setPreferredInput`; the
    /// consumer sees `.routeChanged` and decides (pause with `route_lost`). Never throws.
    private func attemptRecovery(trigger: String) {
        let now = ProbeClock.monoNs()
        guard now - lastRecoveryNs > 2_000_000_000 else { return }
        lastRecoveryNs = now
        guard let wanted = selectedInput else { return }
        let listed = AVAudioSession.sharedInstance().availableInputs?.contains { $0.uid == wanted.uid } ?? false
        log.log("audio_recover", data: ["trigger": .string(trigger), "step": "reselect_suppressed",
                                        "input_still_listed": .bool(listed), "wanted": Self.portJSON(wanted)])
    }

    // MARK: - Foundation patch F2-2: guarded re-selection after an HFP override

    /// The glasses HFP input iOS still lists for `config` (the chosen one first, else a glasses-named HFP port), or nil.
    func listedGlassesInput(for config: AudioConfig) -> AVAudioSessionPortDescription? {
        guard config == .c1 else { return nil }
        let available = AVAudioSession.sharedInstance().availableInputs ?? []
        if let wanted = selectedInput,
           let port = available.first(where: { $0.uid == wanted.uid && $0.portType == .bluetoothHFP }) { return port }
        let hfp = available.filter { $0.portType == .bluetoothHFP }
        return GlassesOnlyRoute.pickHFPInput(hfp.map(\.portName), wantGlasses: true).map { hfp[$0] }
    }

    /// F2-2: ONE re-selection of the glasses input with capture stopped (the caller suspends audio IO first; PM 5: never
    /// mid-capture). Verifies the config's route within `settleTimeout`. Logs `audio_recover {step: "reselected" |
    /// "reselect_failed"}`. Returns whether the glasses route holds afterwards. [HW]
    func reselectGlassesInput(for config: AudioConfig) async -> Bool {
        guard config == .c1, currentConfig == config, !configureInFlight else {
            log.log("audio_recover", data: ["trigger": "talk_reselect", "step": "reselect_skipped",
                                            "why": .string(configureInFlight ? "configure_in_flight" : "config")])
            return false
        }
        guard let port = listedGlassesInput(for: config) else {
            log.log("audio_recover", data: ["trigger": "talk_reselect", "step": "reselect_failed", "why": "not_listed"])
            return false
        }
        let session = AVAudioSession.sharedInstance()
        markHFPTransitioning("reselect_begin")
        do {
            if isYielded || !sessionActive {
                try session.setActive(true)
                isYielded = false
            }
            try selectPreferred(port)
        } catch {
            endHFPTransition(reason: "reselect_failed")
            log.log("audio_recover", data: ["trigger": "talk_reselect", "step": "reselect_failed",
                                            "error": .string(String(describing: error))])
            return false
        }
        let token = configureToken
        do {
            let snap = try await settle(config, token: token) { self.expectedRouteHolds(for: config, $0) }
            hfpTransitioning = false
            setSessionActive(true, reason: "reselect")
            log.log("audio_recover", data: ["trigger": "talk_reselect", "step": "reselected", "route": snap.asJSON()])
            return true
        } catch {
            endHFPTransition(reason: "reselect_failed")
            log.log("audio_recover", data: ["trigger": "talk_reselect", "step": "reselect_failed",
                                            "error": .string(String(describing: error))])
            return false
        }
    }

    /// F2-2: the cold-start route path once more (forget the chosen input, `configure` afresh: activate, wait for the
    /// route to go quiet, pick the glasses HFP port, verify). Returns whether the glasses route holds.
    func reconfigureFresh(for config: AudioConfig) async -> Bool {
        guard config == .c1, !configureInFlight else { return false }
        routeChosen = false
        selectedInput = nil
        do {
            _ = try await configure(for: config)
            return expectedRouteHolds(for: config, snapshot())
        } catch {
            return false
        }
    }

    // MARK: - Yield / reclaim (§4.3: give the wearer's audio back while the mic is closed)

    /// Releases the session with `.notifyOthersOnDeactivation` but keeps the config and
    /// the chosen input, so `reclaim()` needs no new route choice. Stop audio IO first
    /// (`RealtimeClient.setAudioSuspended(true)`); with IO running iOS refuses and this
    /// returns false.
    @discardableResult
    func yieldToOtherAudio() -> Bool {
        guard currentConfig != nil else { return false }
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            isYielded = true
            setSessionActive(false, reason: "yield")
            log.log("audio_yield", data: ["ok": true, "paused_other_audio": .bool(pausedOtherAudio)])
            return true
        } catch {
            log.log("audio_yield", data: ["ok": false, "error": .string(String(describing: error))])
            return false
        }
    }

    /// Retakes the session for the current config after `yieldToOtherAudio()` or an
    /// interruption, without choosing a new input. Then `RealtimeClient.setAudioSuspended(false)`.
    /// Throws `routeNotVerified` if the config's route does not come back within `settleTimeout`.
    func reclaim() async throws -> RouteSnapshot {
        guard let config = currentConfig else { throw AudioRouteError.cancelled }
        let session = AVAudioSession.sharedInstance()
        if config == .c1 || config == .c5 { markHFPTransitioning("reclaim_begin") }
        // Patch A1: also after an interruption `began` with no `ended` (the session is inactive but
        // was never yielded): activate explicitly rather than by an implicit IO-unit start.
        if isYielded || !sessionActive {
            pausedOtherAudio = session.isOtherAudioPlaying
            do {
                try session.setActive(true)
            } catch {
                endHFPTransition(reason: "reclaim_failed")
                log.log("audio_reclaim", data: ["ok": false, "error": .string(String(describing: error))])
                throw AudioRouteError.session(String(describing: error))
            }
            isYielded = false
        }
        let token = configureToken
        let snap: RouteSnapshot
        do {
            snap = try await settle(config, token: token) { self.expectedRouteHolds(for: config, $0) }
        } catch {
            endHFPTransition(reason: "reclaim_failed")
            throw error
        }
        hfpTransitioning = false
        setSessionActive(true, reason: "reclaim")
        log.log("audio_reclaim", data: ["ok": true, "paused_other_audio": .bool(pausedOtherAudio), "route": snap.asJSON()])
        return snap
    }

    // MARK: - Duplex per route (G6)

    /// True when voice barge-in must be off on `config`'s route (`ⓘ Pinch to stop`, §4.1).
    func isHalfDuplex(for config: AudioConfig) -> Bool {
        DuplexPolicy.isHalfDuplex(config.routeKind, verdict: echoVerdicts[config.routeKind] ?? .untested)
    }

    /// Deactivates the session (notifyOthersOnDeactivation). Call only when the voice session ends.
    func deactivate() {
        configureToken += 1   // cancels any configure in flight
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            log.log("audio_deactivated")
        } catch {
            log.log("audio_deactivated", data: ["error": .string(String(describing: error))])
        }
        currentConfig = nil
        selectedInput = nil
        routeChosen = false
        isYielded = false
        pausedOtherAudio = false
        setSessionActive(false, reason: "deactivate")
    }

    // MARK: - HFP state (FIX_PLAN §1.4)

    private func markHFPTransitioning(_ reason: String) {
        hfpTransitioning = true
        refreshHFP(reason: reason, snap: snapshot())
    }

    private func endHFPTransition(reason: String) {
        guard hfpTransitioning else { return }
        hfpTransitioning = false
        refreshHFP(reason: reason, snap: snapshot())
    }

    private func setSessionActive(_ active: Bool, reason: String) {
        sessionActive = active
        refreshHFP(reason: reason, snap: snapshot())
    }

    /// Recomputes `hfpActive` and yields `.hfpChanged` on a flip.
    private func refreshHFP(reason: String, snap: RouteSnapshot) {
        let hfp = SessionLifecyclePolicy.hfpReportedActive(sessionActive: sessionActive, routeHasHFP: Self.routeHasHFP(snap),
                                                           transitioning: hfpTransitioning)
        guard hfp != hfpActive else { return }
        hfpActive = hfp
        lastHFPChangeMonoNs = ProbeClock.monoNs()
        lastHFPChangeReason = reason
        log.log("audio_hfp", data: ["active": .bool(hfp), "reason": .string(reason),
                                    "config": currentConfig.map { .string($0.rawValue) } ?? .null])
        continuation?.yield(.hfpChanged(active: hfp))
    }

    nonisolated static func routeHasHFP(_ snap: RouteSnapshot) -> Bool {
        let hfp = AVAudioSession.Port.bluetoothHFP.rawValue
        return snap.inputs.contains { $0.portType == hfp } || snap.outputs.contains { $0.portType == hfp }
    }

    nonisolated static func interruptionReasonName(_ raw: UInt?) -> String {
        guard let raw, let reason = AVAudioSession.InterruptionReason(rawValue: raw) else { return "none" }
        if reason == .default { return "default" }
        if reason == .builtInMicMuted { return "built_in_mic_muted" }
        return "raw_\(raw)"
    }

    // MARK: - Helpers

    nonisolated static func port(_ description: AVAudioSessionPortDescription) -> PortSnapshot {
        PortSnapshot(portType: description.portType.rawValue, portName: description.portName, uid: description.uid)
    }

    nonisolated static func portJSON(_ port: PortSnapshot) -> JSONValue {
        ["type": .string(port.portType), "name": .string(port.portName), "uid": .string(port.uid)]
    }

    nonisolated static func reasonName(_ raw: UInt?) -> String {
        guard let raw, let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return "unknown" }
        switch reason {
        case .unknown: return "unknown"
        case .newDeviceAvailable: return "newDeviceAvailable"
        case .oldDeviceUnavailable: return "oldDeviceUnavailable"
        case .categoryChange: return "categoryChange"
        case .override: return "override"
        case .wakeFromSleep: return "wakeFromSleep"
        case .noSuitableRouteForCategory: return "noSuitableRouteForCategory"
        case .routeConfigurationChange: return "routeConfigurationChange"
        @unknown default: return "raw_\(raw)"
        }
    }
}
