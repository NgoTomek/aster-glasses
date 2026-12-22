// RealtimeClient: WebRTC peer to OpenAI Realtime via aster-api's unified
// interface (the phone never holds an OpenAI key). Owner: G2; lens-experience
// changes (speech path, evidence, capture gate) by P4.
//
// Contract (INTERFACES.md "Realtime"):
// - `connect(sdpExchange:)`: create RTCPeerConnection (RTCAudioSession
//   useManualAudio = true; AudioRoute must already be configured), add one
//   local audio track (enabled iff the config uses the WebRTC mic), create data
//   channel "oai-events", create the offer, wait for ICE gathering (bounded),
//   call `sdpExchange(offerSDP)` (-> aster-api POST /api/device/voice/call),
//   apply the answer, then wait for the data channel to open. Returns the
//   answer. Throws RealtimeClientError. Never retries automatically (a call
//   is a paid action).
// - `updates` is a single-consumer stream of connection + server events, in
//   arrival order. Every server event is also logged to ProbeLog as
//   "rt_server" with its type, content-free fields and arrival mono_ns
//   (`rx_ns`); every sent event as "rt_send". Consumers should NOT log
//   "rt_server" again.
// - `interrupt()`: sends `response.cancel` then `output_audio_buffer.clear`
//   (manual interrupt per realtime-conversations "Push-to-talk", WebRTC).
// - Capture gate (lens experience, §10.1): `setCaptureEnabled(_:)` (the
//   `CaptureTrackControl` conformance, called only by MicGate) is the switch for
//   the mic. It starts CLOSED. The local track carries audio only while the gate
//   is open and the config uses the WebRTC mic (`micTrackWanted`, false for C2, set
//   before `connect`); with the speech-path device the mic samples are otherwise not
//   even read (`SpeechPathAudioDevice`).
// - Audio device (`audioDeviceMode`, P4): `.speechPath` (default) runs the app's
//   own `RTCAudioDevice` so earcons share the speech output path (§7) and the
//   evidence clocks come from real frames; `.stock` keeps WebRTC's own iOS device
//   (no earcons on the speech path; evidence falls back to coarser stats).
// - Pause is the capture gate closing (MicGate): no `create_response:false` session
//   update (§10.1). The model is never gated while it speaks: input stays live
//   (barge-in) whenever the gate is open.
// - `close()`: closes data channel + peer (and a standby / retiring peer), disables WebRTC audio;
//   idempotent.
// - Build B renewal (owner R, docs/BUILD_B_PLAN.md §5 R): `preconnect(sdpExchange:)` opens a
//   STANDBY peer connection on the same factory (the same audio device) while the current one
//   keeps talking. Its mic track stays disabled and its server events are logged by the proxy but
//   not delivered. `withSendsToStandby` sends the hand-over / session updates to it before use;
//   `promoteStandby()` swaps peer, data channel and mic track in one main-actor step (the capture
//   gate is carried, never opened), and the old peer is kept as RETIRING until `closeRetired()`.
//   Two peer connections on one custom audio device at once is untested on the phone [HW].
//
// Audio session handling (`.stock` mode only; the speech-path device never
// changes the session, AudioRoute owns it): WebRTC's iOS audio device (re)configures the
// AVAudioSession from `RTCAudioSessionConfiguration.webRTCConfiguration` when
// audio starts (default: playAndRecord/voiceChat). To keep the route AudioRoute
// selected, `connect` copies the CURRENT session category/mode/options into
// that configuration before enabling audio. The default audio device always
// uses Apple's VoiceProcessingIO unit; `voiceProcessingEnabled` only toggles
// WebRTC's audio-processing constraints (AEC/NS/AGC/high-pass), not VPIO.
// Copying the mode into the configuration does NOT guarantee the mode in
// effect: Apple documents that a session using VPIO without a chat mode is
// implicitly set to voice chat, which enables the Bluetooth HFP option. So the
// "audio_enabled" record logs `requested_mode` (what was copied) next to
// `effective_mode` / `effective_options` (what AVAudioSession reports), and
// ConversationController re-checks the config's route after connect, on the
// first inbound audio and on route changes (C4 ends with
// `route_changed_by_voice_processing` if its A2DP-only route is lost).
//
// Nothing here is hardware-verified: whether VPIO keeps the HFP route (PLAN.md
// §1b item 7; the speech-path device runs VPIO too), whether the speech-path
// device behaves on glasses HFP at all [HW H0, H6] (PLAN.md
// §1b item 7), whether `output_audio_buffer.*` events arrive on this transport,
// and whether stats `audioLevel` is populated on iOS are all open.

import AVFoundation
import Foundation
import WebRTC

/// The SDP answer and call metadata returned by the backend.
struct SDPAnswer: Sendable, Equatable {
    let sdp: String
    /// OpenAI call id ("rtc_..."); nil when the backend could not read it from
    /// OpenAI's Location header (the call still exists and is usable).
    let callId: String?
    let model: String?
    let maxSessionSeconds: Int?
}

/// Exchanges a local SDP offer for the server's SDP answer (aster-api voice/call).
typealias SDPExchange = @Sendable (_ offerSDP: String) async throws -> SDPAnswer

enum RealtimeConnectionState: Sendable, Equatable {
    case idle
    case connecting
    case connected
    case disconnected(reason: String)
    case failed(reason: String)
    case closed
}

enum RealtimeUpdate: Sendable {
    case state(RealtimeConnectionState)
    case iceConnectionState(String)
    case peerConnectionState(String)
    case dataChannelOpen
    case dataChannelClosed
    case server(RealtimeServerEvent, receivedMonoNs: UInt64)
    /// Audio levels (0...1) from WebRTC stats, sampled every `statsInterval`
    /// (default 50 ms, INTERFACES/PLAN): input = local media-source audioLevel, output =
    /// inbound-rtp audioLevel. Either may be 0 if WebRTC does not populate it.
    case audioLevels(input: Float, output: Float)
}

/// Which WebRTC audio device the next connect uses (applies when no peer exists).
enum AudioDeviceMode: String, Codable, Sendable, CaseIterable {
    /// The app's `SpeechPathAudioDevice`: earcons mixed into the speech playout,
    /// frame-based evidence, capture really stopped while the gate is closed. [HW H6]
    case speechPath
    /// WebRTC's stock iOS device: earcons cannot reach the speech path.
    case stock
}

enum RealtimeClientError: Error, Sendable {
    case alreadyConnected
    case notConnected
    case dataChannelNotOpen
    case offerFailed(String)
    case exchangeFailed(String)
    case answerRejected(String)
    case timeout(String)
}

@MainActor
final class RealtimeClient {
    /// Single-consumer stream; ConversationController reads it.
    let updates: AsyncStream<RealtimeUpdate>
    private let continuation: AsyncStream<RealtimeUpdate>.Continuation

    private(set) var state: RealtimeConnectionState = .idle
    private(set) var callId: String?
    /// VAD preset of the current call.
    var vadPreset: VADPreset = .recommended
    /// Whether the local WebRTC mic track should carry audio (false for C2).
    var micTrackWanted = true
    /// Toggle for the probe's echo-processing comparison (applies at next connect):
    /// WebRTC AEC/NS/AGC constraints on the local audio source. With the speech-path
    /// device, false also bypasses VPIO's own processing (no echo cancellation at all;
    /// for the H6 comparison only). See file header.
    var voiceProcessingEnabled = true
    /// Bounded wait for ICE gathering before sending the offer (docs: "wait for ICE candidate gathering").
    var iceGatherTimeout: TimeInterval = 2
    /// Bounded wait for the data channel to open after the answer is applied.
    var dataChannelOpenTimeout: TimeInterval = 10
    /// Stats / audio-level sampling interval. 0 disables sampling.
    var statsInterval: TimeInterval = 0.05
    /// Audio device for the next connect (see `AudioDeviceMode`).
    var audioDeviceMode: AudioDeviceMode = .speechPath
    /// D7 cold-start pre-roll: capture from the start of `connect` (gate open only) and
    /// hand the backlog to WebRTC at up to 2x speed once it records. Experimental, off:
    /// it adds latency to the first turn while the backlog drains, and whether the
    /// server accepts the catch-up burst is untested [HW H5].
    var coldPreRollEnabled = false
    /// Pinch Stop silences locally buffered remote audio for at most this long, or
    /// until the next `response.created`. [HW H6]
    var stopFlushSeconds: Double = 1.5
    /// Evidence poll (playout edges, watchdog). 0 disables the poll.
    var evidenceInterval: TimeInterval = 0.03
    /// Called on every playout edge: (audible, mono ns of the first audible sample or of the drain).
    var onPlayoutChange: ((_ active: Bool, _ monoNs: UInt64) -> Void)?

    /// The capture gate (MicGate). Starts closed (T1).
    private(set) var captureGateOpen = false
    /// The speech-path device (created with the first speech-path factory; kept for the process).
    private(set) var speechPath: SpeechPathAudioDevice?
    /// Mono ns of the last pinch/voice barge-in seen by this client (0 = none).
    private(set) var lastBargeInNs: UInt64 = 0
    /// Last drain of the player queue (end of Aster's speech), from the evidence poll.
    private(set) var lastDrainNs: UInt64 = 0
    /// Device mode of the current factory (the one in use), nil before the first connect.
    private(set) var factoryMode: AudioDeviceMode?
    private var evidenceTask: Task<Void, Never>?
    private var lastPlayoutActive = false
    private var watchdog = PlaybackWatchdog()
    /// `.stock` fallback evidence from stats (coarser than frames; 50 ms granularity).
    private var stockLastCaptureNs: UInt64 = 0
    private var stockLastAudibleNs: UInt64 = 0
    private var stockInputDuration: Double = 0

    private let log: ProbeLog
    private var factory: RTCPeerConnectionFactory?
    private var peer: RTCPeerConnection?
    private var dataChannel: RTCDataChannel?
    private var localAudioTrack: RTCAudioTrack?
    private var delegateProxy: PeerDelegateProxy?
    private var statsTask: Task<Void, Never>?
    private var iceGatheringComplete = false
    private var connectStartNs: UInt64 = 0
    private var firstRemoteAudioLogged = false
    /// Bumped by every `connect` and `close`: a superseded attempt that fails late never tears
    /// down the newer peer connection or reports `.failed` for it.
    private var connectAttempt = 0

    // Build B renewal (owner R): the standby (next call) and the retiring (old call) peers.
    private var standbyPeer: RTCPeerConnection?
    private var standbyChannel: RTCDataChannel?
    private var standbyTrack: RTCAudioTrack?
    private var standbyProxy: PeerDelegateProxy?
    /// Patch M2 review: the standby call's own `session.created` tool definitions (nil until it arrives). They
    /// become the catalog when the standby is promoted, and are what the hand-over's lens honesty uses.
    private(set) var standbyToolDefinitions: [JSONValue]?
    private var standbyCallId: String?
    private var standbyIceComplete = false
    private var standbyAnswered = false
    /// Bumped by every `preconnect`, `discardStandby` and `close`.
    private var standbyAttempt = 0
    private var retiringPeer: RTCPeerConnection?
    private var retiringChannel: RTCDataChannel?
    private var retiringProxy: PeerDelegateProxy?
    /// While true (inside `withSendsToStandby`), sends go to the standby data channel.
    private var sendsToStandby = false

    private static var sslInitialized = false

    init(log: ProbeLog = .shared) {
        self.log = log
        var captured: AsyncStream<RealtimeUpdate>.Continuation!
        self.updates = AsyncStream(bufferingPolicy: .unbounded) { captured = $0 }
        self.continuation = captured
    }

    // MARK: - Connect

    /// See contract in the file header.
    func connect(sdpExchange: @escaping SDPExchange) async throws -> SDPAnswer {
        guard peer == nil else { throw RealtimeClientError.alreadyConnected }
        connectAttempt += 1
        let attempt = connectAttempt
        setState(.connecting)
        connectStartNs = ProbeClock.monoNs()
        iceGatheringComplete = false
        firstRemoteAudioLogged = false
        log.log("rt_connect_begin", data: ["vad": .string(vadPreset.rawValue), "mic": .bool(micTrackWanted),
                                           "voice_processing": .bool(voiceProcessingEnabled)])
        do {
            let answer = try await connectBody(sdpExchange: sdpExchange)
            setState(.connected)
            log.log("rt_pc_state", data: ["kind": "connect_complete",
                                          "ms": .double(ProbeClock.ms(from: connectStartNs, to: ProbeClock.monoNs()))])
            startStats()
            startEvidence()
            return answer
        } catch {
            let reason = String(describing: error)
            let current = attempt == connectAttempt
            log.log("rt_connect_error", data: ["error": .string(String(reason.prefix(300))),
                                               "ms": .double(ProbeClock.ms(from: connectStartNs, to: ProbeClock.monoNs())),
                                               "superseded": .bool(!current)])
            if current {
                teardown()
                setState(.failed(reason: reason))
            }
            // A superseded attempt: its peer was already closed by `close()`; the newer
            // connection (if any) is left alone.
            throw error
        }
    }

    private func connectBody(sdpExchange: @escaping SDPExchange) async throws -> SDPAnswer {
        // 1. Audio. `.stock`: manual mode, mirror the AudioRoute-configured session into
        //    WebRTC's config. `.speechPath`: the app's device never touches the session.
        let rtcSession = RTCAudioSession.sharedInstance()
        let avSession = AVAudioSession.sharedInstance()
        let mode = audioDeviceMode
        var requestedMode = avSession.mode.rawValue
        if mode == .stock {
            rtcSession.useManualAudio = true
            rtcSession.isAudioEnabled = false
            let webRTCConfig = RTCAudioSessionConfiguration()
            webRTCConfig.category = avSession.category.rawValue
            webRTCConfig.categoryOptions = avSession.categoryOptions
            webRTCConfig.mode = avSession.mode.rawValue
            if avSession.sampleRate > 0 { webRTCConfig.sampleRate = avSession.sampleRate }
            if avSession.ioBufferDuration > 0 { webRTCConfig.ioBufferDuration = avSession.ioBufferDuration }
            webRTCConfig.inputNumberOfChannels = 1
            webRTCConfig.outputNumberOfChannels = 1
            RTCAudioSessionConfiguration.setWebRTC(webRTCConfig)
            requestedMode = webRTCConfig.mode
            log.log("rt_pc_state", data: ["kind": "webrtc_audio_config", "category": .string(webRTCConfig.category),
                                          "requested_mode": .string(webRTCConfig.mode),
                                          "options": .int(Int(webRTCConfig.categoryOptions.rawValue)),
                                          "sample_rate": .double(webRTCConfig.sampleRate), "device": "stock"])
        }

        // 2. Factory + peer. The factory is rebuilt only when the device mode changed.
        if !Self.sslInitialized { _ = RTCInitializeSSL(); Self.sslInitialized = true }
        if factory == nil || factoryMode != mode {
            factory = nil
            switch mode {
            case .stock:
                factory = RTCPeerConnectionFactory()
            case .speechPath:
                let device = speechPath ?? SpeechPathAudioDevice(log: log)
                speechPath = device
                device.setPhoneSpeakerMute(remotePlayoutMuted)   // s1025 r2 (item 4): a new device keeps the rule
                factory = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: nil, audioDevice: device)
            }
            factoryMode = mode
        }
        guard let factory else { throw RealtimeClientError.offerFailed("no peer connection factory") }
        if mode == .speechPath, let device = speechPath {
            device.setExpectsRecording(micTrackWanted)
            device.setBypassVoiceProcessing(!voiceProcessingEnabled)
            device.setCaptureGate(effectiveCapture)
            if coldPreRollEnabled && effectiveCapture {
                device.beginPreRoll()
                log.log("rt_capture", data: ["kind": "preroll_begin"])
            }
            log.log("rt_pc_state", data: ["kind": "webrtc_audio_config", "device": "speech_path",
                                          "category": .string(avSession.category.rawValue),
                                          "requested_mode": .string(requestedMode),
                                          "sample_rate": .double(avSession.sampleRate)])
        }

        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.continualGatheringPolicy = .gatherOnce
        config.iceServers = []   // OpenAI's answer carries its candidates; host candidates suffice for the offer.
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil,
                                              optionalConstraints: ["DtlsSrtpKeyAgreement": kRTCMediaConstraintsValueTrue])
        let proxy = PeerDelegateProxy(owner: self)
        guard let peer = factory.peerConnection(with: config, constraints: constraints, delegate: proxy) else {
            throw RealtimeClientError.offerFailed("peerConnection returned nil")
        }
        self.peer = peer
        self.delegateProxy = proxy
        // Patch M2 review: a new call has no tool catalog until ITS session.created arrives.
        SessionToolCatalog.shared.record([])
        standbyToolDefinitions = nil

        // 3. Audio transceiver. C2 (no WebRTC mic) is receive-only so WebRTC never opens the recorder.
        if micTrackWanted {
            let flag = voiceProcessingEnabled ? kRTCMediaConstraintsValueTrue : kRTCMediaConstraintsValueFalse
            let audioConstraints = RTCMediaConstraints(mandatoryConstraints: [
                "googEchoCancellation": flag, "googNoiseSuppression": flag,
                "googAutoGainControl": flag, "googHighpassFilter": flag,
            ], optionalConstraints: nil)
            let source = factory.audioSource(with: audioConstraints)
            let track = factory.audioTrack(with: source, trackId: "aster-mic")
            track.isEnabled = effectiveCapture
            let initParams = RTCRtpTransceiverInit()
            initParams.direction = .sendRecv
            initParams.streamIds = ["aster"]
            guard peer.addTransceiver(with: track, init: initParams) != nil else {
                throw RealtimeClientError.offerFailed("addTransceiver(track) failed")
            }
            localAudioTrack = track
        } else {
            let initParams = RTCRtpTransceiverInit()
            initParams.direction = .recvOnly
            guard peer.addTransceiver(of: .audio, init: initParams) != nil else {
                throw RealtimeClientError.offerFailed("addTransceiver(recvOnly) failed")
            }
        }

        // 4. Data channel "oai-events".
        let dcConfig = RTCDataChannelConfiguration()
        dcConfig.isOrdered = true
        guard let channel = peer.dataChannel(forLabel: "oai-events", configuration: dcConfig) else {
            throw RealtimeClientError.offerFailed("dataChannel returned nil")
        }
        channel.delegate = proxy
        dataChannel = channel

        // 5. Offer -> local description -> bounded ICE gathering.
        let offerConstraints = RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": kRTCMediaConstraintsValueTrue],
                                                   optionalConstraints: nil)
        let offer = try await createOffer(peer, constraints: offerConstraints)
        try await setLocal(peer, offer)
        let gatherStart = ProbeClock.monoNs()
        let gatherDeadline = gatherStart + UInt64(iceGatherTimeout * 1_000_000_000)
        while !iceGatheringComplete && ProbeClock.monoNs() < gatherDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        // Closed (or replaced) while gathering: never create a paid call for a dead attempt.
        guard peer === self.peer else { throw RealtimeClientError.notConnected }
        let offerSDP = peer.localDescription?.sdp ?? offer.sdp
        log.log("rt_offer", data: [
            "len": .int(offerSDP.utf8.count),
            "candidates": .int(offerSDP.components(separatedBy: "a=candidate:").count - 1),
            "gather_complete": .bool(iceGatheringComplete),
            "gather_ms": .double(ProbeClock.ms(from: gatherStart, to: ProbeClock.monoNs())),
        ])

        // 6. Exchange through aster-api (no retry: it creates a paid call).
        let exchangeStart = ProbeClock.monoNs()
        let answer: SDPAnswer
        do {
            answer = try await sdpExchange(offerSDP)
        } catch let error as AsterAPIError {
            throw error   // unchanged: callers map status/code (re-pair, refusals)
        } catch {
            throw RealtimeClientError.exchangeFailed(String(describing: error))
        }
        guard peer === self.peer else { throw RealtimeClientError.notConnected }   // closed while waiting
        callId = answer.callId
        log.log("rt_answer", data: [
            "len": .int(answer.sdp.utf8.count),
            "call_id": answer.callId.map(JSONValue.string) ?? .null,
            "model": answer.model.map(JSONValue.string) ?? .null,
            "max_session_seconds": answer.maxSessionSeconds.map(JSONValue.int) ?? .null,
            "exchange_ms": .double(ProbeClock.ms(from: exchangeStart, to: ProbeClock.monoNs())),
        ])

        // 7. Remote description.
        do {
            try await setRemote(peer, RTCSessionDescription(type: .answer, sdp: answer.sdp))
        } catch {
            throw RealtimeClientError.answerRejected(String(describing: error))
        }

        // 8. Start the audio unit now that media is negotiated (stock device only; the
        //    speech-path device is started by WebRTC's ADM on its own).
        if mode == .stock { rtcSession.isAudioEnabled = true }
        // May run before the audio unit has actually started: the controller
        // re-checks the route again later (first inbound audio, route changes).
        log.log("rt_pc_state", data: ["kind": "audio_enabled", "route_category": .string(avSession.category.rawValue),
                                      "device": .string(mode.rawValue),
                                      "requested_mode": .string(requestedMode),
                                      "effective_mode": .string(avSession.mode.rawValue),
                                      "effective_options": .int(Int(avSession.categoryOptions.rawValue))])

        // 9. Wait for the data channel.
        let openDeadline = ProbeClock.monoNs() + UInt64(dataChannelOpenTimeout * 1_000_000_000)
        while dataChannel?.readyState != .open {
            if ProbeClock.monoNs() >= openDeadline { throw RealtimeClientError.timeout("data channel did not open") }
            if peer !== self.peer { throw RealtimeClientError.notConnected }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        localAudioTrack?.isEnabled = effectiveCapture
        return answer
    }

    // MARK: - Build B renewal: standby peer (make before break, owner R)

    /// A standby peer exists (connecting or ready).
    var hasStandby: Bool {
        #if DEBUG
        if debugStandbyReadyForTests { return true }
        #endif
        return standbyPeer != nil
    }
    /// The standby call is answered and its data channel is open: it can be promoted.
    var standbyReady: Bool {
        #if DEBUG
        if debugStandbyReadyForTests { return true }
        #endif
        return standbyAnswered && standbyChannel?.readyState == .open
    }
    /// The old peer is still open after a promotion (closed by `closeRetired`).
    var hasRetiring: Bool { retiringPeer != nil }

    /// Opens the next call on the SAME factory and audio device while the current call keeps
    /// talking. Needs a current peer. Its mic track is created disabled and stays so until
    /// `promoteStandby()`. Throws like `connect`; never retries (a paid call).
    func preconnect(sdpExchange: @escaping SDPExchange) async throws -> SDPAnswer {
        guard peer != nil, standbyPeer == nil else { throw RealtimeClientError.alreadyConnected }
        guard let factory, factoryMode == audioDeviceMode else {
            throw RealtimeClientError.offerFailed("standby needs the current factory")
        }
        standbyAttempt += 1
        let attempt = standbyAttempt
        let startNs = ProbeClock.monoNs()
        standbyIceComplete = false
        standbyAnswered = false
        log.log("rt_standby_begin", data: ["vad": .string(vadPreset.rawValue), "mic": .bool(micTrackWanted)])
        do {
            let answer = try await standbyBody(factory: factory, attempt: attempt, sdpExchange: sdpExchange)
            log.log("rt_standby_ready", data: ["ms": .double(ProbeClock.ms(from: startNs, to: ProbeClock.monoNs())),
                                               "call_id": answer.callId.map(JSONValue.string) ?? .null])
            return answer
        } catch {
            let current = attempt == standbyAttempt
            log.log("rt_standby_error", data: ["error": .string(String(String(describing: error).prefix(300))),
                                               "ms": .double(ProbeClock.ms(from: startNs, to: ProbeClock.monoNs())),
                                               "superseded": .bool(!current)])
            if current { discardStandby(reason: "error") }
            throw error
        }
    }

    private func standbyBody(factory: RTCPeerConnectionFactory, attempt: Int,
                             sdpExchange: @escaping SDPExchange) async throws -> SDPAnswer {
        func stillCurrent(_ p: RTCPeerConnection) -> Bool { attempt == standbyAttempt && p === standbyPeer }
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.continualGatheringPolicy = .gatherOnce
        config.iceServers = []
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil,
                                              optionalConstraints: ["DtlsSrtpKeyAgreement": kRTCMediaConstraintsValueTrue])
        let proxy = PeerDelegateProxy(owner: self)
        guard let next = factory.peerConnection(with: config, constraints: constraints, delegate: proxy) else {
            throw RealtimeClientError.offerFailed("standby peerConnection returned nil")
        }
        standbyPeer = next
        standbyProxy = proxy
        standbyToolDefinitions = nil
        if micTrackWanted {
            let flag = voiceProcessingEnabled ? kRTCMediaConstraintsValueTrue : kRTCMediaConstraintsValueFalse
            let audioConstraints = RTCMediaConstraints(mandatoryConstraints: [
                "googEchoCancellation": flag, "googNoiseSuppression": flag,
                "googAutoGainControl": flag, "googHighpassFilter": flag,
            ], optionalConstraints: nil)
            let source = factory.audioSource(with: audioConstraints)
            let track = factory.audioTrack(with: source, trackId: "aster-mic-next")
            track.isEnabled = false   // never carries audio before the promotion (T1)
            let initParams = RTCRtpTransceiverInit()
            initParams.direction = .sendRecv
            initParams.streamIds = ["aster"]
            guard next.addTransceiver(with: track, init: initParams) != nil else {
                throw RealtimeClientError.offerFailed("standby addTransceiver(track) failed")
            }
            standbyTrack = track
        } else {
            let initParams = RTCRtpTransceiverInit()
            initParams.direction = .recvOnly
            guard next.addTransceiver(of: .audio, init: initParams) != nil else {
                throw RealtimeClientError.offerFailed("standby addTransceiver(recvOnly) failed")
            }
        }
        let dcConfig = RTCDataChannelConfiguration()
        dcConfig.isOrdered = true
        guard let channel = next.dataChannel(forLabel: "oai-events", configuration: dcConfig) else {
            throw RealtimeClientError.offerFailed("standby dataChannel returned nil")
        }
        channel.delegate = proxy
        standbyChannel = channel

        let offerConstraints = RTCMediaConstraints(mandatoryConstraints: ["OfferToReceiveAudio": kRTCMediaConstraintsValueTrue],
                                                   optionalConstraints: nil)
        let offer = try await createOffer(next, constraints: offerConstraints)
        try await setLocal(next, offer)
        let gatherDeadline = ProbeClock.monoNs() + UInt64(iceGatherTimeout * 1_000_000_000)
        while !standbyIceComplete && ProbeClock.monoNs() < gatherDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard stillCurrent(next) else { throw RealtimeClientError.notConnected }
        let offerSDP = next.localDescription?.sdp ?? offer.sdp
        let answer: SDPAnswer
        do {
            answer = try await sdpExchange(offerSDP)
        } catch let error as AsterAPIError {
            throw error
        } catch {
            throw RealtimeClientError.exchangeFailed(String(describing: error))
        }
        guard stillCurrent(next) else { throw RealtimeClientError.notConnected }
        standbyCallId = answer.callId
        do {
            try await setRemote(next, RTCSessionDescription(type: .answer, sdp: answer.sdp))
        } catch {
            throw RealtimeClientError.answerRejected(String(describing: error))
        }
        let openDeadline = ProbeClock.monoNs() + UInt64(dataChannelOpenTimeout * 1_000_000_000)
        while standbyChannel?.readyState != .open {
            if ProbeClock.monoNs() >= openDeadline { throw RealtimeClientError.timeout("standby data channel did not open") }
            if !stillCurrent(next) { throw RealtimeClientError.notConnected }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard stillCurrent(next) else { throw RealtimeClientError.notConnected }
        standbyAnswered = true
        return answer
    }

    /// Runs `body` with every `sendEvent` / `sendLargeEvent` going to the standby call (the
    /// hand-over item and session updates before the swap). Synchronous on the main actor, so no
    /// other send interleaves. Returns false (body not run) when the standby is not ready.
    @discardableResult
    func withSendsToStandby(_ body: () -> Void) -> Bool {
        guard standbyReady else { return false }
        sendsToStandby = true
        defer { sendsToStandby = false }
        body()
        return true
    }

    /// The swap: the standby becomes the current call (events, sends, stats, mic track); the old
    /// one becomes RETIRING (its remote audio may finish playing; its events are no longer
    /// delivered). The capture gate is carried as it is: the renewal never opens the mic (T1).
    @discardableResult
    func promoteStandby() -> Bool {
        #if DEBUG
        if debugStandbyReadyForTests {
            debugStandbyReadyForTests = false
            log.log("rt_standby_promoted", data: ["call_id": .null, "debug": true])
            return true
        }
        #endif
        guard standbyReady, let next = standbyPeer, let channel = standbyChannel, let proxy = standbyProxy else { return false }
        closeRetired()   // at most one retiring peer
        retiringPeer = peer
        retiringChannel = dataChannel
        retiringProxy = delegateProxy
        localAudioTrack?.isEnabled = false
        peer = next
        dataChannel = channel
        delegateProxy = proxy
        localAudioTrack = standbyTrack
        callId = standbyCallId
        standbyPeer = nil
        standbyChannel = nil
        standbyTrack = nil
        standbyProxy = nil
        standbyCallId = nil
        standbyAnswered = false
        standbyAttempt += 1
        // Patch M2 review: the promoted call's own catalog (empty when its session.created has not come yet;
        // it is recorded when it does, since the call is now current).
        SessionToolCatalog.shared.record(standbyToolDefinitions ?? [])
        standbyToolDefinitions = nil
        applyCapture()
        startStats()
        if state != .connected { setState(.connected) }
        log.log("rt_standby_promoted", data: ["call_id": callId.map(JSONValue.string) ?? .null,
                                              "track_enabled": .bool(localAudioTrack?.isEnabled ?? false)])
        return true
    }

    /// Closes the old call kept after a promotion. Idempotent.
    func closeRetired() {
        guard retiringPeer != nil || retiringChannel != nil else { return }
        retiringChannel?.delegate = nil
        retiringChannel?.close()
        retiringPeer?.delegate = nil
        retiringPeer?.close()
        retiringChannel = nil
        retiringPeer = nil
        retiringProxy = nil
        log.log("rt_retired_closed")
    }

    /// Drops a standby call that will not be used (failed, superseded, conversation ended).
    func discardStandby(reason: String) {
        standbyAttempt += 1
        #if DEBUG
        debugStandbyReadyForTests = false
        #endif
        guard standbyPeer != nil || standbyChannel != nil else { return }
        standbyChannel?.delegate = nil
        standbyChannel?.close()
        standbyPeer?.delegate = nil
        standbyPeer?.close()
        standbyChannel = nil
        standbyPeer = nil
        standbyTrack = nil
        standbyProxy = nil
        standbyCallId = nil
        standbyAnswered = false
        standbyIceComplete = false
        standbyToolDefinitions = nil
        log.log("rt_standby_discarded", data: ["reason": .string(reason)])
    }

    // MARK: - Sending

    #if DEBUG
    /// r2 test seam (Debug only): when set, hosted tests record what the app sends instead of needing a data channel.
    var debugSentEventsForTests: [RealtimeClientEvent]?
    /// r2 fix test seam (Debug only): a next call that is connected without a peer, so hosted tests drive the renewal
    /// swap through the real controller. Promoting it only clears the flag (no retiring peer); sends stay recorded above.
    var debugStandbyReadyForTests = false
    /// s1025 r2 test seam (Debug only): the player queue's audible evidence as the test sets it (nil = the device's).
    var debugPlayoutActiveForTests: Bool?
    /// s1025 r2 test seam (Debug only): the speech-path device's evidence (frames, input start, last non-zero sample)
    /// as the test sets it (nil = the device's).
    var debugSpeechPathEvidenceForTests: SpeechPathEvidence?

    /// s1025 r2 fix-up test seam (Debug only): hands `onServerEvent` a decoded event as the current call's data channel
    /// (or, with `standby`, the standby call's) delivers it, so hosted tests reach the client's own catalog wiring.
    /// Stand-in delegate proxies are made for calls a hosted test never connected.
    func debugReceiveServerEventForTests(_ event: RealtimeServerEvent, standby: Bool = false) {
        let proxy: PeerDelegateProxy
        if standby {
            let made = standbyProxy ?? PeerDelegateProxy(owner: self, log: log)
            standbyProxy = made
            proxy = made
        } else {
            let made = delegateProxy ?? PeerDelegateProxy(owner: self, log: log)
            delegateProxy = made
            proxy = made
        }
        onServerEvent(event, receivedMonoNs: ProbeClock.monoNs(), from: proxy)
    }
    #endif

    /// s1025 r2 (item 4): Aster's speech is muted on the speech-path device (the output is the phone's own speaker).
    private(set) var remotePlayoutMuted = false

    /// s1025 r2 (item 4): mutes (or unmutes) Aster's speech on the phone's own receiver or speaker. The speech-path
    /// device zeroes it at render; the stock device has no such hook (the conversation still cuts and holds replies).
    func setRemotePlayoutMuted(_ muted: Bool) {
        guard muted != remotePlayoutMuted else { return }
        remotePlayoutMuted = muted
        speechPath?.setPhoneSpeakerMute(muted)
        log.log("rt_phone_speaker_mute", data: ["muted": .bool(muted),
                                                "device": .string(factoryMode?.rawValue ?? "none")])
    }

    /// s1025 r2 (item 4): drops the audio already on its way (the server's buffer and the phone's) without a response
    /// cancel and without a barge-in mark (the response that made it is already done).
    func clearPlayoutQuietly() {
        let now = ProbeClock.monoNs()
        let wasAudible = playoutActive
        speechPath?.flushRemotePlayout(nowNs: now, maxNs: UInt64(max(0, stopFlushSeconds) * 1_000_000_000))
        watchdog.disarm()
        log.log("rt_clear_quiet", data: ["playout_active": .bool(wasAudible)])
        try? sendEvent(.outputAudioBufferClear)
    }

    /// Sends one client event on the data channel. Throws if the channel is not open.
    func sendEvent(_ event: RealtimeClientEvent) throws {
        _ = try sendEventReturningId(event)
    }

    /// `sendEvent`, returning the `event_id` the event carried (r2: a server `error` names it, so the phone can tell
    /// which create was refused).
    func sendEventReturningId(_ event: RealtimeClientEvent) throws -> String {
        #if DEBUG
        if debugSentEventsForTests != nil {
            debugSentEventsForTests?.append(event)
            return "evt_test_\(debugSentEventsForTests?.count ?? 0)"
        }
        #endif
        guard let channel = sendChannel, channel.readyState == .open else {
            log.log("rt_send_error", data: ["type": .string(event.type), "error": "data_channel_not_open"])
            throw RealtimeClientError.dataChannelNotOpen
        }
        let eventId = "evt_" + UUID().uuidString.prefix(12).lowercased()
        let payload = event.encoded(eventId: eventId)
        let sent = channel.sendData(RTCDataBuffer(data: payload, isBinary: false))
        var fields: [String: JSONValue] = ["type": .string(event.type), "event_id": .string(eventId),
                                           "ok": .bool(sent), "bytes": .int(payload.count)]
        if sendsToStandby { fields["standby"] = true }
        log.log("rt_send", data: fields)
        return eventId
    }

    /// The channel sends go to: the standby one inside `withSendsToStandby`, else the current one.
    private var sendChannel: RTCDataChannel? { sendsToStandby ? standbyChannel : dataChannel }

    /// Sends one large client event (the look image, vision spec §10.2). Refuses above `maxBytes`
    /// (an oversized event silently broke the session in the Mac bench), and returns the
    /// `sendData:` BOOL (false = not queued). Logs type, bytes, ok and the buffered amount only,
    /// never content. [HW T1]
    func sendLargeEvent(_ event: RealtimeClientEvent, maxBytes: Int) -> Bool {
        guard let channel = sendChannel, channel.readyState == .open else {
            log.log("rt_send", data: ["type": .string(event.type), "ok": false, "error": "data_channel_not_open"])
            return false
        }
        let eventId = "evt_" + UUID().uuidString.prefix(12).lowercased()
        let payload = event.encoded(eventId: eventId)
        guard payload.count <= maxBytes else {
            log.log("rt_send", data: ["type": .string(event.type), "bytes": .int(payload.count), "ok": false,
                                      "error": "too_large", "max": .int(maxBytes)])
            return false
        }
        let sent = channel.sendData(RTCDataBuffer(data: payload, isBinary: false))
        log.log("rt_send", data: ["type": .string(event.type), "event_id": .string(eventId), "bytes": .int(payload.count),
                                  "ok": .bool(sent), "buffered": .int(Int(channel.bufferedAmount))])
        return sent
    }

    /// Manual barge-in: `response.cancel` + `output_audio_buffer.clear`. No-op if not connected.
    /// (A `response.cancel` with no active response returns a server `error` event; that is expected and logged.)
    /// Also (P4, T4/PM 3): silences remote audio already buffered on the phone at once,
    /// and drops queued non-privacy earcons (§7: no earcon after a barge-in). On WebRTC
    /// the server truncates the unplayed audio itself; `output_audio_buffer.clear` also
    /// truncates the conversation (raw/realtime-conversations.md "Push-to-talk"). The
    /// server's cut can be later than what the wearer heard by the local jitter buffer
    /// and output latency; no local `conversation.item.truncate` is sent (no per-item
    /// sample position is available on this transport). [HW H6]
    ///
    /// Build A A22: `cancelResponse` is false when no response is active, so the server never
    /// answers `response_cancel_not_active`; `output_audio_buffer.clear` is always sent.
    func interrupt(cancelResponse: Bool = true) {
        let now = ProbeClock.monoNs()
        let wasAudible = playoutActive
        lastBargeInNs = now
        speechPath?.flushRemotePlayout(nowNs: now, maxNs: UInt64(max(0, stopFlushSeconds) * 1_000_000_000))
        EarconMixer.shared.noteBargeIn(nowNs: now)
        EarconMixer.shared.dropNonPrivacy()
        watchdog.disarm()
        log.log("rt_interrupt", data: ["connected": .bool(dataChannel?.readyState == .open),
                                       "playout_active": .bool(wasAudible),
                                       "local_flush": .bool(speechPath != nil && factoryMode == .speechPath),
                                       "cancel": .bool(cancelResponse)])
        if cancelResponse { try? sendEvent(.responseCancel(responseId: nil)) }
        try? sendEvent(.outputAudioBufferClear)
    }

    /// r2 (Critique MUST-8, point 11): cancels one response the phone does not want heard (the model's reply to a bare
    /// "Aster", a phone line that went off script) and drops its audio already on the phone, WITHOUT a barge-in mark:
    /// the ack earcon that answers a bare "Aster" must still play. `response.cancel` names the response, so a newer
    /// one is never cut.
    func cancelQuietly(responseId: String) {
        let now = ProbeClock.monoNs()
        let wasAudible = playoutActive
        speechPath?.flushRemotePlayout(nowNs: now, maxNs: UInt64(max(0, stopFlushSeconds) * 1_000_000_000))
        watchdog.disarm()
        log.log("rt_cancel_quiet", data: ["playout_active": .bool(wasAudible),
                                          "local_flush": .bool(speechPath != nil && factoryMode == .speechPath),
                                          "clear": true])
        try? sendEvent(.responseCancel(responseId: responseId))
        try? sendEvent(.outputAudioBufferClear)
    }

    /// r2 follow-up (review #0's skeptic): cancels one response by id and nothing else: no local flush, no
    /// `output_audio_buffer.clear`, no barge-in mark. For a response cut as it is created while an earlier reply still
    /// plays: it has played nothing, and the playing reply keeps its end.
    func cancelResponse(responseId: String) {
        log.log("rt_cancel_quiet", data: ["playout_active": .bool(playoutActive), "local_flush": false, "clear": false])
        try? sendEvent(.responseCancel(responseId: responseId))
    }

    /// Gate open and the config carries a mic.
    var effectiveCapture: Bool { captureGateOpen && micTrackWanted }

    /// Applies the capture gate to the WebRTC track and the speech-path device.
    func setCaptureGate(_ open: Bool) {
        captureGateOpen = open
        if !open { speechPath?.endPreRoll(discard: true) }
        // Patch A1 review fix: the wearer's / resume's gate OPEN clears a held interruption even when
        // the config has no WebRTC mic (C2), where the device only ever sees a closed gate.
        if open, factoryMode == .speechPath { speechPath?.clearInterruption(reason: "conversation_gate_open") }
        applyCapture()
        log.log("rt_capture", data: ["gate": .bool(open), "track_enabled": .bool(localAudioTrack?.isEnabled ?? false),
                                     "effective": .bool(effectiveCapture), "device": .string(audioDeviceMode.rawValue)])
    }

    private func applyCapture() {
        let on = effectiveCapture
        localAudioTrack?.isEnabled = on
        if factoryMode == .speechPath { speechPath?.setCaptureGate(on) }
    }

    /// Stops (true) or restarts (false) all audio IO while the Realtime session stays open,
    /// so AudioRoute can release the session and the wearer's own audio resumes (§4.3).
    /// Order: `setAudioSuspended(true)` then `AudioRoute.yieldToOtherAudio()`; to come back,
    /// `AudioRoute.reclaim()` then `setAudioSuspended(false)`. Speech-path device only; with
    /// the stock device this toggles `RTCAudioSession.isAudioEnabled`. Not hardware-verified.
    /// F2-10: awaited; the speech-path change is queued at once and the main actor is never held.
    func setAudioSuspended(_ suspended: Bool) async {
        if factoryMode == .speechPath, let speechPath {
            await speechPath.setSuspended(suspended)   // main-actor wait: enqueued at once, the thread is not held
        } else if peer != nil {
            RTCAudioSession.sharedInstance().isAudioEnabled = !suspended
        }
        log.log("rt_audio_suspended", data: ["suspended": .bool(suspended), "device": .string(audioDeviceMode.rawValue)])
    }

    /// F2-10: the non-waiting form for synchronous callers (queued in order; nothing waits).
    func enqueueAudioSuspended(_ suspended: Bool) {
        if factoryMode == .speechPath, let speechPath {
            speechPath.enqueueSuspended(suspended)
        } else if peer != nil {
            RTCAudioSession.sharedInstance().isAudioEnabled = !suspended
        }
        log.log("rt_audio_suspended", data: ["suspended": .bool(suspended), "device": .string(audioDeviceMode.rawValue),
                                             "waited": false])
    }

    /// Tears everything down (current, standby and retiring peers). Idempotent.
    func close() {
        connectAttempt += 1
        let wasActive = peer != nil
        discardStandby(reason: "close")
        closeRetired()
        teardown()
        if state != .closed && state != .idle { setState(.closed) }
        if wasActive { log.log("rt_closed") }
    }

    private func teardown() {
        statsTask?.cancel()
        statsTask = nil
        evidenceTask?.cancel()
        evidenceTask = nil
        watchdog.disarm()
        speechPath?.endPreRoll(discard: true)
        speechPath?.endRemoteMute()
        if lastPlayoutActive {
            lastPlayoutActive = false
            onPlayoutChange?(false, ProbeClock.monoNs())
        }
        dataChannel?.delegate = nil
        dataChannel?.close()
        peer?.delegate = nil
        peer?.close()
        dataChannel = nil
        peer = nil
        localAudioTrack = nil
        delegateProxy = nil
        callId = nil
        if factoryMode != .speechPath { RTCAudioSession.sharedInstance().isAudioEnabled = false }
    }

    private func setState(_ newState: RealtimeConnectionState) {
        state = newState
        continuation.yield(.state(newState))
    }

    // MARK: - Delegate callbacks (main actor; delivered in arrival order)

    fileprivate func onIceConnectionState(_ name: String, from proxy: PeerDelegateProxy) {
        guard proxy === delegateProxy else { return }
        log.log("rt_ice", data: ["state": .string(name)])
        continuation.yield(.iceConnectionState(name))
    }

    fileprivate func onIceGathering(_ name: String, from proxy: PeerDelegateProxy) {
        if proxy === standbyProxy {
            log.log("rt_ice", data: ["gathering": .string(name), "standby": true])
            if name == "complete" { standbyIceComplete = true }
            return
        }
        guard proxy === delegateProxy else { return }
        log.log("rt_ice", data: ["gathering": .string(name)])
        if name == "complete" { iceGatheringComplete = true }
    }

    fileprivate func onPeerConnectionState(_ name: String, from proxy: PeerDelegateProxy) {
        if proxy === standbyProxy || proxy === retiringProxy {
            log.log("rt_pc_state", data: ["kind": "connection", "state": .string(name),
                                          "peer": .string(proxy === standbyProxy ? "standby" : "retiring")])
            return
        }
        guard proxy === delegateProxy else { return }
        log.log("rt_pc_state", data: ["kind": "connection", "state": .string(name)])
        continuation.yield(.peerConnectionState(name))
        switch name {
        case "failed":
            if state == .connected { setState(.failed(reason: "peer connection failed")) }
        case "disconnected":
            if state == .connected { setState(.disconnected(reason: "peer connection disconnected")) }
        case "connected":
            if case .disconnected = state { setState(.connected) }
        default: break
        }
    }

    fileprivate func onRemoteTrack(kind: String, trackId: String, from proxy: PeerDelegateProxy) {
        guard proxy === delegateProxy else { return }
        log.log("rt_remote_track", data: ["kind": .string(kind), "track_id": .string(trackId)])
    }

    fileprivate func onDataChannelState(_ name: String, from proxy: PeerDelegateProxy) {
        if proxy === standbyProxy || proxy === retiringProxy {
            log.log("rt_pc_state", data: ["kind": "data_channel", "state": .string(name),
                                          "peer": .string(proxy === standbyProxy ? "standby" : "retiring")])
            return
        }
        guard proxy === delegateProxy else { return }
        switch name {
        case "open":
            log.log("rt_dc_open", data: ["ms_since_connect": .double(ProbeClock.ms(from: connectStartNs, to: ProbeClock.monoNs()))])
            continuation.yield(.dataChannelOpen)
        case "closed":
            log.log("rt_dc_closed")
            continuation.yield(.dataChannelClosed)
        default:
            log.log("rt_pc_state", data: ["kind": "data_channel", "state": .string(name)])
        }
    }

    fileprivate func onServerEvent(_ event: RealtimeServerEvent, receivedMonoNs: UInt64, from proxy: PeerDelegateProxy) {
        // Patch M2 review: each call's tool catalog comes only from its own session events. s1025 r2: session.created
        // sets it; each session.updated adds the tools it lists that the catalog lacks (25 Oct: a stub session.created
        // with no tools, then a session.updated with all of them) and never removes one.
        switch event {
        case .sessionCreated(_, _, _, let definitions):
            if proxy === delegateProxy {
                SessionToolCatalog.shared.record(definitions)
            } else if proxy === standbyProxy {
                standbyToolDefinitions = definitions
            }
        case .sessionUpdated(let definitions?):
            if proxy === delegateProxy {
                SessionToolCatalog.shared.merge(definitions)
            } else if proxy === standbyProxy {
                standbyToolDefinitions = SessionToolCatalog.merged(standbyToolDefinitions ?? [], adding: definitions)
            }
        default:
            break
        }
        guard proxy === delegateProxy else { return }
        observeForSpeechPath(event, at: receivedMonoNs)
        continuation.yield(.server(event, receivedMonoNs: receivedMonoNs))
    }

    /// Speech-path bookkeeping driven by server events. These never decide SPEAKING
    /// (that comes from the player queue, PM 3); they only lift the Stop flush, arm the
    /// playback watchdog and mark a voice barge-in for the earcon rule.
    private func observeForSpeechPath(_ event: RealtimeServerEvent, at ns: UInt64) {
        switch event {
        case .responseCreated:
            speechPath?.endRemoteMute()
            watchdog.serverAudioStarted()
        case .outputAudioBufferStarted:
            watchdog.serverAudioStarted()
        case .outputAudioBufferStopped, .outputAudioBufferCleared:
            watchdog.serverAudioEnded(at: ns)
        case .speechStarted:
            if effectiveCapture && playoutActive {
                lastBargeInNs = ns
                EarconMixer.shared.noteBargeIn(nowNs: ns)
                EarconMixer.shared.dropNonPrivacy()
            }
        default:
            break
        }
    }

    // MARK: - Evidence poll (P4)

    private func startEvidence() {
        evidenceTask?.cancel()
        guard evidenceInterval > 0 else { return }
        let intervalNs = UInt64(evidenceInterval * 1_000_000_000)
        evidenceTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNs)
                guard let self, !Task.isCancelled else { return }
                self.pollEvidence()
            }
        }
    }

    private func pollEvidence() {
        let now = ProbeClock.monoNs()
        let active = playoutActive
        if active != lastPlayoutActive {
            lastPlayoutActive = active
            if active {
                // Aster is audible again: the barge-in episode is over (§7 earcon rule).
                EarconMixer.shared.clearBargeIn()
                let first = factoryMode == .speechPath ? (speechPath?.evidence().playout.runStartNs ?? now) : now
                log.log("playout_audible", data: ["first_ns": .int(Int(clamping: first)),
                                                  "device": .string(factoryMode?.rawValue ?? "none")])
                onPlayoutChange?(true, first)
            } else {
                let drained = lastPlayoutDrainedMonoNs
                lastDrainNs = drained
                log.log("playout_drained", data: ["drained_ns": .int(Int(clamping: drained)),
                                                  "device": .string(factoryMode?.rawValue ?? "none")])
                onPlayoutChange?(false, drained)
            }
        }
        if watchdog.shouldFire(at: now, playoutActive: active) {
            speechPath?.flushRemotePlayout(nowNs: now, maxNs: UInt64(max(0, stopFlushSeconds) * 1_000_000_000))
            log.log("playout_watchdog", data: ["grace_ms": .double(Double(watchdog.graceNs) / 1_000_000)])
        }
    }

    /// `.stock` fallback evidence (stats). Frame-level evidence needs `.speechPath`.
    fileprivate func noteStockStats(inputDuration: Double, outputLevel: Float, at now: UInt64) {
        if inputDuration > stockInputDuration, effectiveCapture { stockLastCaptureNs = now }
        stockInputDuration = inputDuration
        if outputLevel > 0.01 { stockLastAudibleNs = now }
    }

    var stockEvidence: (lastCaptureNs: UInt64, lastAudibleNs: UInt64) { (stockLastCaptureNs, stockLastAudibleNs) }

    // MARK: - Stats / levels

    private func startStats() {
        statsTask?.cancel()
        guard statsInterval > 0 else { return }
        let intervalNs = UInt64(statsInterval * 1_000_000_000)
        statsTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNs)
                guard let self, let peer = self.peer, !Task.isCancelled else { return }
                let sample = await Self.collectStats(peer)
                guard peer === self.peer else { return }
                self.publish(sample)
            }
        }
    }

    private func publish(_ sample: StatsSample) {
        if factoryMode == .stock {
            noteStockStats(inputDuration: sample.inputSamplesDuration, outputLevel: sample.outputLevel, at: ProbeClock.monoNs())
        }
        if !firstRemoteAudioLogged, sample.outputLevel > 0.01 || sample.inboundSamplesReceived > 0 {
            firstRemoteAudioLogged = true
            log.log("rt_remote_track", data: ["kind": "first_inbound_audio_stats",
                                              "ms_since_connect": .double(ProbeClock.ms(from: connectStartNs, to: ProbeClock.monoNs()))])
        }
        log.log("audio_levels", data: [
            "in": .double(Double(sample.inputLevel)), "out": .double(Double(sample.outputLevel)),
            "in_energy": .double(sample.inputEnergy), "out_energy": .double(sample.outputEnergy),
            "out_samples": .int(sample.inboundSamplesReceived), "out_concealed": .int(sample.inboundConcealed),
            "rtt_ms": sample.rttMs.map(JSONValue.double) ?? .null,
            "mic_enabled": .bool(localAudioTrack?.isEnabled ?? false),
        ])
        continuation.yield(.audioLevels(input: sample.inputLevel, output: sample.outputLevel))
    }

    private static func collectStats(_ peer: RTCPeerConnection) async -> StatsSample {
        await withCheckedContinuation { (cont: CheckedContinuation<StatsSample, Never>) in
            peer.statistics { report in
                cont.resume(returning: StatsSample(report))
            }
        }
    }

    // MARK: - Async wrappers (WebRTC completion handlers run on its signaling thread)

    private func createOffer(_ peer: RTCPeerConnection, constraints: RTCMediaConstraints) async throws -> RTCSessionDescription {
        let box: SendableBox<RTCSessionDescription> = try await withCheckedThrowingContinuation { cont in
            peer.offer(for: constraints) { sdp, error in
                if let sdp { cont.resume(returning: SendableBox(sdp)) }
                else { cont.resume(throwing: RealtimeClientError.offerFailed(error.map { String(describing: $0) } ?? "nil offer")) }
            }
        }
        return box.value
    }

    private func setLocal(_ peer: RTCPeerConnection, _ sdp: RTCSessionDescription) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            peer.setLocalDescription(sdp) { error in
                if let error { cont.resume(throwing: RealtimeClientError.offerFailed("setLocalDescription: \(error)")) }
                else { cont.resume() }
            }
        }
    }

    private func setRemote(_ peer: RTCPeerConnection, _ sdp: RTCSessionDescription) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            peer.setRemoteDescription(sdp) { error in
                if let error { cont.resume(throwing: RealtimeClientError.answerRejected("setRemoteDescription: \(error)")) }
                else { cont.resume() }
            }
        }
    }
}

// MARK: - Helpers

/// Wraps a non-Sendable WebRTC object for a single hand-off across the completion-handler boundary.
private struct SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Values pulled from one RTCStatisticsReport.
private struct StatsSample: Sendable {
    var inputLevel: Float = 0
    var outputLevel: Float = 0
    var inputEnergy: Double = 0
    var inputSamplesDuration: Double = 0
    var outputEnergy: Double = 0
    var inboundSamplesReceived = 0
    var inboundConcealed = 0
    var rttMs: Double?

    init(_ report: RTCStatisticsReport) {
        for stat in report.statistics.values {
            let values = stat.values
            func number(_ key: String) -> Double? { (values[key] as? NSNumber)?.doubleValue }
            let kind = (values["kind"] as? String) ?? (values["mediaType"] as? String)
            switch stat.type {
            case "media-source" where kind == "audio":
                inputLevel = Float(number("audioLevel") ?? 0)
                inputEnergy = number("totalAudioEnergy") ?? 0
                inputSamplesDuration = number("totalSamplesDuration") ?? 0
            case "inbound-rtp" where kind == "audio":
                outputLevel = Float(number("audioLevel") ?? 0)
                outputEnergy = number("totalAudioEnergy") ?? 0
                inboundSamplesReceived = Int(number("totalSamplesReceived") ?? 0)
                inboundConcealed = Int(number("concealedSamples") ?? 0)
            case "candidate-pair":
                if (values["nominated"] as? NSNumber)?.boolValue == true, let rtt = number("currentRoundTripTime") {
                    rttMs = rtt * 1000
                }
            default:
                break
            }
        }
    }
}

/// Receives WebRTC delegate callbacks on WebRTC's threads and forwards them to
/// the main actor through `DispatchQueue.main.async` (FIFO, so arrival order
/// is preserved). Server events are stamped and logged on arrival, before the hop.
private final class PeerDelegateProxy: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate, @unchecked Sendable {
    private weak var owner: RealtimeClient?
    private let log: ProbeLog

    @MainActor
    init(owner: RealtimeClient, log: ProbeLog = .shared) {
        self.owner = owner
        self.log = log
    }

    private func onMain(_ body: @escaping @Sendable @MainActor (RealtimeClient) -> Void) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let owner = self?.owner else { return }
                body(owner)
            }
        }
    }

    // RTCPeerConnectionDelegate
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {
        log.log("rt_pc_state", data: ["kind": "signaling", "state": .int(stateChanged.rawValue)])
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        let name = Self.iceName(newState)
        onMain { $0.onIceConnectionState(name, from: self) }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        let name: String
        switch newState {
        case .new: name = "new"
        case .gathering: name = "gathering"
        case .complete: name = "complete"
        @unknown default: name = "unknown"
        }
        onMain { $0.onIceGathering(name, from: self) }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        let name: String
        switch newState {
        case .new: name = "new"
        case .connecting: name = "connecting"
        case .connected: name = "connected"
        case .disconnected: name = "disconnected"
        case .failed: name = "failed"
        case .closed: name = "closed"
        @unknown default: name = "unknown"
        }
        onMain { $0.onPeerConnectionState(name, from: self) }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        let kind = rtpReceiver.track?.kind ?? "unknown"
        let trackId = rtpReceiver.track?.trackId ?? ""
        onMain { $0.onRemoteTrack(kind: kind, trackId: trackId, from: self) }
    }

    // RTCDataChannelDelegate
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        let name: String
        switch dataChannel.readyState {
        case .connecting: name = "connecting"
        case .open: name = "open"
        case .closing: name = "closing"
        case .closed: name = "closed"
        @unknown default: name = "unknown"
        }
        onMain { $0.onDataChannelState(name, from: self) }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let receivedNs = ProbeClock.monoNs()
        let event = RealtimeServerEvent.decode(buffer.data)
        var data = event.logFields
        data["type"] = .string(event.type)
        data["rx_ns"] = .int(Int(clamping: receivedNs))
        data["bytes"] = .int(buffer.data.count)
        log.log("rt_server", data: data)
        onMain { $0.onServerEvent(event, receivedMonoNs: receivedNs, from: self) }
    }

    private static func iceName(_ state: RTCIceConnectionState) -> String {
        switch state {
        case .new: return "new"
        case .checking: return "checking"
        case .connected: return "connected"
        case .completed: return "completed"
        case .failed: return "failed"
        case .disconnected: return "disconnected"
        case .closed: return "closed"
        case .count: return "count"
        @unknown default: return "unknown"
        }
    }
}
