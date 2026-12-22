// SpeechPathAudioDevice: the app's own WebRTC audio device (`RTCAudioDevice`), so that
// earcons, Aster's speech and the mic share ONE output path (LENS_EXPERIENCE.md §7
// "Path", T2, T3, PM 3-6). Owner: P4.
//
// Why a custom device: the stock WebRTC iOS audio device (WebRTC 154, stasel build)
// exposes no hook to inject PCM into its playout and no per-frame capture or playout
// callback (the build has no `RTCAudioCustomProcessingDelegate`). `RTCAudioDevice` is
// the documented injection point (`RTCPeerConnectionFactory(encoderFactory:
// decoderFactory:audioDevice:)`). This device:
// - runs ONE Apple IO unit: VoiceProcessingIO (Apple's echo canceller) while the mic is
//   open, RemoteIO (output only) while it is closed, so the iOS mic indicator is off
//   whenever Aster's mic is off (§10.1 "stops local capture"; §10.2 rule 2);
// - pulls Aster's speech from WebRTC (`getPlayoutData`) and mixes rendered earcons into
//   the same buffer before it reaches the output unit, so the echo canceller has the
//   earcons as reference [HW H6];
// - measures playout activity from the samples it actually hands to the output unit
//   (SPEAKING evidence, never `output_audio_buffer.*`, PM 3);
// - stamps every captured mic frame (T2 "Listening only while frames arrive");
// - can capture before WebRTC starts recording and hand that backlog over afterwards
//   (cold-start pre-roll, D7; off by default);
// - Build A voice memos (BUILD_A_PLAN D7, owner M): while a memo tap is set, the captured
//   glasses HFP frames go to the memo recorder and WebRTC receives SILENCE, so the model hears
//   nothing; the input unit stays up while the tap is set even with the gate closed (the wearer
//   deliberately started the memo; the iOS mic indicator shows it). Unproven on HFP [HW H0].
// - Patch M2 K6 (audit E2): `setReleaseInputWhenGateClosed(false)` is now called by the conversation
//   whenever the app leaves the foreground mid-conversation (`BackgroundMicPolicy`): iOS refused to
//   start the VPIO input again from the background ('what'), so the input stays up while paused there
//   (samples are still dropped by the gate). `audio_device start_failed` logs `app_state`.
// - Patch M2 K5 (audit C7, E10): route-rate rebuilds are limited to one per 2 s
//   (`AudioRebuildDebounce`); later changes inside the window coalesce into one reconcile.
//
// RISK (documented, not resolved without hardware): this replaces WebRTC's stock
// `RTCAudioSession` handling. Route behaviour on glasses HFP, VPIO's echo cancellation
// on each route, the cost of switching VPIO <-> RemoteIO when the mic opens or closes
// (it may re-trigger the glasses' call screen, PM 1) and onset clipping are all
// untested [HW H0, H6, H7]. `RealtimeClient.audioDeviceMode = .stock` restores WebRTC's
// own device (then earcons cannot reach the speech path and are logged as not played).
//
// Threading: WebRTC calls the `RTCAudioDevice` members on its ADM thread. Every IO-unit
// mutation runs on `queue` (a private serial queue); app threads use `queue.async`.
// Foundation patch F2-10: the main actor no longer waits on `queue.sync` behind a VPIO rebuild
// (rebuild p50 453 ms, p90 ~4.1 s, max 5.6 s over 42 runN5 Talk pairs): `captureRunning`,
// `retryCaptureStart` and `setSuspended` enqueue on `queue` at once (so their order against every
// other queued change is kept) and resume their caller through a continuation when the queue has
// run them. Callers `await` them; `enqueueSuspended` is the non-waiting form for sync callers.
// `notify…` calls to WebRTC are posted with `delegate.dispatchAsync`, never waited on, so no
// thread waits on another. (WebRTC's own ADM-thread calls still use `queue.sync`: that thread
// is WebRTC's, not the main actor.)
// Render threads touch only `RenderContext` and only ever `tryLock`.

import AVFoundation
import AudioToolbox
import Foundation
import WebRTC

/// Evidence snapshot read by `RealtimeClient` (main actor).
struct SpeechPathEvidence: Sendable, Equatable {
    var running = false
    var inputActive = false
    var sampleRate: Double = 0
    /// Mono ns of the last captured mic frame (0 = none since the device was created).
    var lastCaptureFrameNs: UInt64 = 0
    var playout = PlayoutActivity()
    /// Frames handed to WebRTC since the device was created.
    var deliveredFrames: UInt64 = 0
    /// Pre-roll frames discarded by the 5 s cap.
    var preRollOverflow = 0
    var preRollBacklog = 0
    /// s1025 quality (A1): mono ns of the last captured buffer with any non-zero sample (0 = none). On 25 Oct the
    /// glasses' input delivered digital zeros for minutes while `lastCaptureFrameNs` kept advancing.
    var lastNonZeroCaptureNs: UInt64 = 0
    /// s1025 quality (A1): when the last unit with input reported started, and how long `AudioOutputUnitStart` took
    /// (ms; about 4 s on 25 Oct). A start of a unit with input still running since (0 = none).
    var inputStartedNs: UInt64 = 0
    var lastInputStartMs: Double = 0
    var inputStartPendingSinceNs: UInt64 = 0
}

final class SpeechPathAudioDevice: NSObject, RTCAudioDevice, @unchecked Sendable {
    private let log: ProbeLog
    let mixer: EarconMixer
    private let queue = DispatchQueue(label: "app.aster.pocket.speechpath", qos: .userInteractive)
    private let render: RenderContext

    // Guarded by `paramLock` (read by the ADM thread through the protocol getters).
    private let paramLock = RTLock()
    private var pInitialized = false
    private var pPlayoutInitialized = false
    private var pPlaying = false
    private var pRecordingInitialized = false
    private var pRecording = false
    private var pSampleRate: Double = 48_000
    private var pIOBuffer: TimeInterval = 0.02
    private var pInputLatency: TimeInterval = 0
    private var pOutputLatency: TimeInterval = 0

    // Queue-confined state.
    private var delegate: RTCAudioDeviceDelegate?
    private var unit: AudioUnit?
    private var unitHasInput = false
    private var unitRate: Double = 0
    private var unitRunning = false
    private var gateOpen = false
    private var expectsRecording = true
    private var bypassVoiceProcessing = false
    private var releaseInputWhenGateClosed = true
    private var suspended = false
    private var preRoll = false
    private var interrupted = false
    /// A voice memo tap is set (owner M): keeps the input unit while the gate is closed.
    private var memoTapActive = false
    private var observers: [NSObjectProtocol] = []
    /// Patch M2 K5: the last route-rate rebuild (seconds) and whether a coalesced one is queued.
    private var lastRouteRebuildAt: Double?
    private var routeRebuildQueued = false
    /// Patch M2 K6: the app's state for `start_failed` logs (set from the main actor; read on `queue`).
    private let appStateLock = RTLock()
    private var appStateValue = "unknown"

    init(log: ProbeLog = .shared, mixer: EarconMixer = .shared) {
        self.log = log
        self.mixer = mixer
        self.render = RenderContext(mixer: mixer)
        super.init()
        startObserving()
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        if let unit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
    }

    // MARK: - App controls (any thread)

    /// The capture gate (MicGate → RealtimeClient.setCaptureEnabled). Closed = no mic
    /// samples are read or delivered, and (by default) the input unit is released.
    func setCaptureGate(_ open: Bool) {
        render.withShared { $0.gateOpen = open }
        queue.async { [self] in
            gateOpen = open
            // Patch A1: only an opening gate (the wearer's Talk / an interruption resume) clears it.
            if interrupted, SpeechPathUnitPolicy.gateClearsInterruption(open: open) {
                interrupted = false
                log.log("audio_device", data: ["phase": "interruption_cleared", "reason": "gate_open"])
            }
            reconcile(reason: open ? "gate_open" : "gate_closed")
        }
    }

    /// Patch A1 review fix: the conversation's gate OPENED (the wearer's Talk / an interruption
    /// resume) even when this call carries no WebRTC mic (C2: `setCaptureGate` then only ever gets
    /// `false`, so without this the unit would stay held for the rest of the call and reply audio
    /// would never play again). Clears the flag only; the `setCaptureGate` that follows reconciles.
    func clearInterruption(reason: String) {
        queue.async { [self] in
            guard interrupted else { return }
            interrupted = false
            log.log("audio_device", data: ["phase": "interruption_cleared", "reason": .string(reason)])
        }
    }

    /// Patch A1: whether the unit runs, with its input when a mic is expected and the gate is
    /// open (the resume path opens the mic only on this evidence). Queued after any gate change
    /// already issued. F2-10: the completion form (never `queue.sync`), enqueued before it
    /// returns; `done` runs on the device queue. `retry`: one more start attempt first (after a
    /// VPIO `start_failed`). The main-actor `captureRunning()` / `retryCaptureStart()` await it.
    func queryCaptureRunning(retry: Bool, done: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            if retry { reconcile(reason: "start_retry") }
            done(captureRunningLocked())
        }
    }

    private func captureRunningLocked() -> Bool {
        guard !interrupted, unit != nil, unitRunning else { return false }
        if expectsRecording && gateOpen && sessionAllowsInput() { return unitHasInput }
        return true
    }

    /// Set before connect: whether this call carries a WebRTC mic (false for C2).
    func setExpectsRecording(_ expects: Bool) {
        queue.async { [self] in
            expectsRecording = expects
            reconcile(reason: "expects_recording")
        }
    }

    /// Probe comparison switch: true bypasses VPIO's processing (echo cancellation off). [HW H6]
    func setBypassVoiceProcessing(_ bypass: Bool) {
        queue.async { [self] in
            guard bypass != bypassVoiceProcessing else { return }
            bypassVoiceProcessing = bypass
            if unit != nil && unitHasInput { rebuild(reason: "bypass_changed") }
        }
    }

    /// When false the VPIO input unit keeps running while the gate is closed (no samples
    /// are read). Exists for the H0 outcome: if releasing the input re-triggers the
    /// glasses call screen, keeping it may be the lesser harm. [HW H0]
    /// Patch M2 K6: called by the conversation on every app-state change mid-conversation.
    func setReleaseInputWhenGateClosed(_ release: Bool) {
        queue.async { [self] in
            guard release != releaseInputWhenGateClosed else { return }
            releaseInputWhenGateClosed = release
            reconcile(reason: "release_input_policy")
        }
    }

    /// Patch M2 K6: the app state named in `start_failed` logs (E2: every failure was in the background).
    func noteAppState(_ state: String) {
        appStateLock.withLock { appStateValue = state }
    }

    /// Stops all IO so the audio session can be deactivated and the wearer's own audio
    /// resumes (§4.3). F2-10: enqueued on `queue` before this returns, so the order against every
    /// other queued change is the call order; `done` runs on `queue` once applied (the main-actor
    /// `setSuspended(_:) async` below waits for it without holding the main thread).
    func enqueueSuspended(_ value: Bool, done: (@Sendable () -> Void)? = nil) {
        queue.async { [self] in
            suspended = value
            reconcile(reason: value ? "suspend" : "resume")
            done?()
        }
    }

    #if DEBUG
    /// F2-10 tests only: occupies the device queue for `seconds` (stands in for a slow VPIO rebuild).
    func debugOccupyQueue(seconds: Double) {
        queue.async { Thread.sleep(forTimeInterval: seconds) }
    }
    #endif

    /// Starts capture into the pre-roll ring before WebRTC records (D7). Only captures
    /// while the gate is open. `endPreRoll` discards anything not yet delivered.
    func beginPreRoll() {
        render.withShared { $0.preRollCapture = true }
        queue.async { [self] in
            preRoll = true
            reconcile(reason: "preroll_begin")
        }
    }

    func endPreRoll(discard: Bool) {
        render.withShared {
            $0.preRollCapture = false
            if discard { $0.clearRing = true }
        }
        queue.async { [self] in
            guard preRoll else { return }
            preRoll = false
            reconcile(reason: "preroll_end")
        }
    }

    /// Pinch Stop (T4, PM 3): silence the remote audio still buffered locally right away.
    /// Lifted by `endRemoteMute()` (next response) or after `maxNs`.
    func flushRemotePlayout(nowNs: UInt64, maxNs: UInt64) {
        render.withShared {
            $0.muteUntilNs = nowNs &+ maxNs
            $0.resetActivity = true
        }
    }

    func endRemoteMute() {
        render.withShared { $0.muteUntilNs = 0 }
    }

    /// s1025 r2 (item 4): Aster's speech is never played on the phone's own receiver or speaker (glasses only). While
    /// set, remote speech is zeroed (WebRTC's playout is still pulled, so nothing builds up); queued earcons still mix
    /// in, as under a memo tap, but s1025 r3 (T3) AudioCuePlayer queues none while the output is the phone's and drops
    /// what the mixer holds. Not lifted by a new response (unlike the Stop flush): only the conversation clears it.
    func setPhoneSpeakerMute(_ muted: Bool) {
        render.withShared {
            $0.phoneSpeakerMute = muted
            if muted { $0.resetActivity = true }
        }
    }

    func evidence() -> SpeechPathEvidence {
        render.withShared { $0.published }
    }

    /// Build A voice memo (owner M): from the next capture callback, mic frames go to `buffer`
    /// and WebRTC gets silence (D7). The input unit is kept (or brought up) while the tap is set,
    /// whatever the gate says. `nil` ends the tap; normal capture resumes at the next callback.
    func setMemoTap(_ buffer: MemoTapBuffer?) {
        render.withShared { $0.memoTap = buffer }
        queue.async { [self] in
            memoTapActive = buffer != nil
            reconcile(reason: buffer != nil ? "memo_tap_on" : "memo_tap_off")
        }
        log.log("audio_device", data: ["phase": buffer != nil ? "memo_tap_on" : "memo_tap_off"])
    }

    // MARK: - RTCAudioDevice: parameters

    var deviceInputSampleRate: Double { paramLock.withLock { pSampleRate } }
    var inputIOBufferDuration: TimeInterval { paramLock.withLock { pIOBuffer } }
    var inputNumberOfChannels: Int { 1 }
    var inputLatency: TimeInterval { paramLock.withLock { pInputLatency } }
    var deviceOutputSampleRate: Double { paramLock.withLock { pSampleRate } }
    var outputIOBufferDuration: TimeInterval { paramLock.withLock { pIOBuffer } }
    var outputNumberOfChannels: Int { 1 }
    var outputLatency: TimeInterval { paramLock.withLock { pOutputLatency } }
    var isInitialized: Bool { paramLock.withLock { pInitialized } }
    var isPlayoutInitialized: Bool { paramLock.withLock { pPlayoutInitialized } }
    var isPlaying: Bool { paramLock.withLock { pPlaying } }
    var isRecordingInitialized: Bool { paramLock.withLock { pRecordingInitialized } }
    var isRecording: Bool { paramLock.withLock { pRecording } }

    // MARK: - RTCAudioDevice: lifecycle (ADM thread)

    func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
        queue.sync {
            self.delegate = delegate
            let getPlayout = delegate.getPlayoutData
            let deliver = delegate.deliverRecordedData
            render.withShared {
                $0.getPlayout = getPlayout
                $0.deliver = deliver
            }
            readSessionParameters()
            paramLock.withLock { pInitialized = true }
            log.log("audio_device", data: ["phase": "initialize", "rate": .double(paramLock.withLock { pSampleRate })])
        }
        return true
    }

    func terminateDevice() -> Bool {
        queue.sync {
            paramLock.withLock {
                pPlaying = false; pRecording = false
                pPlayoutInitialized = false; pRecordingInitialized = false
                pInitialized = false
            }
            render.withShared {
                $0.admPlaying = false
                $0.admRecording = false
                $0.preRollCapture = false
                $0.clearRing = true
            }
            preRoll = false
            reconcile(reason: "terminate")
            render.withShared {
                $0.getPlayout = nil
                $0.deliver = nil
            }
            delegate = nil
            log.log("audio_device", data: ["phase": "terminate"])
        }
        return true
    }

    func initializePlayout() -> Bool {
        queue.sync { readSessionParameters() }
        paramLock.withLock { pPlayoutInitialized = true }
        return true
    }

    func startPlayout() -> Bool {
        queue.sync {
            paramLock.withLock { pPlaying = true }
            render.withShared { $0.admPlaying = true }
            reconcile(reason: "start_playout")
            return unitRunning
        }
    }

    func stopPlayout() -> Bool {
        queue.sync {
            paramLock.withLock { pPlaying = false }
            render.withShared { $0.admPlaying = false }
            reconcile(reason: "stop_playout")
        }
        return true
    }

    func initializeRecording() -> Bool {
        queue.sync { readSessionParameters() }
        paramLock.withLock { pRecordingInitialized = true }
        return true
    }

    func startRecording() -> Bool {
        queue.sync {
            paramLock.withLock { pRecording = true }
            render.withShared {
                $0.admRecording = true
                $0.preRollCapture = false
            }
            preRoll = false   // the ring (if any) is now drained into WebRTC
            reconcile(reason: "start_recording")
            return true
        }
    }

    func stopRecording() -> Bool {
        queue.sync {
            paramLock.withLock { pRecording = false }
            render.withShared {
                $0.admRecording = false
                $0.clearRing = true
            }
            reconcile(reason: "stop_recording")
        }
        return true
    }

    // MARK: - Unit management (queue)

    private func sessionAllowsInput() -> Bool {
        let category = AVAudioSession.sharedInstance().category
        return category == .playAndRecord || category == .record
    }

    private func readSessionParameters() {
        let s = AVAudioSession.sharedInstance()
        let rate = s.sampleRate > 0 ? s.sampleRate : 48_000
        paramLock.withLock {
            pSampleRate = rate
            pIOBuffer = s.ioBufferDuration > 0 ? s.ioBufferDuration : 0.02
            pInputLatency = s.inputLatency
            pOutputLatency = s.outputLatency
        }
    }

    /// Brings the unit to the state the flags call for.
    private func reconcile(reason: String) {
        let (playing, recording) = paramLock.withLock { (pPlaying, pRecording) }
        let wantRun = !suspended && (playing || recording || preRoll)
        let wantInput = expectsRecording && sessionAllowsInput() && (gateOpen || memoTapActive || !releaseInputWhenGateClosed)
        let rate = AVAudioSession.sharedInstance().sampleRate > 0 ? AVAudioSession.sharedInstance().sampleRate : 48_000
        let plan = SpeechPathUnitPolicy.plan(wantRun: wantRun, interrupted: interrupted, hasUnit: unit != nil,
                                             unitMatches: unitHasInput == wantInput && unitRate == rate,
                                             unitRunning: unitRunning)
        switch plan {
        case .teardown, .holdInterrupted:
            // Patch A1: while interrupted no unit is built or started (a start would re-activate the
            // session implicitly and take the route back from the app that interrupted us).
            if unit != nil { teardownUnit(reason: plan == .holdInterrupted ? "interrupted:\(reason)" : reason) }
            if plan == .holdInterrupted, reason != "interrupted" {
                log.log("audio_device", data: ["phase": "held_interrupted", "reason": .string(reason)])
            }
            mixer.deviceStopped(nowNs: ProbeClock.monoNs())
            render.withShared { $0.running = false; $0.inputActive = false }
        case .keep:
            return
        case .start:
            if startUnit(reason: reason) { return }
            build(input: wantInput, rate: rate, reason: reason)
        case .build:
            build(input: wantInput, rate: rate, reason: reason)
        }
    }

    private func rebuild(reason: String) {
        // Patch A1: no unit is built inside an interruption (the next reconcile after it clears does).
        guard !interrupted else { return }
        let input = unitHasInput
        let rate = AVAudioSession.sharedInstance().sampleRate > 0 ? AVAudioSession.sharedInstance().sampleRate : 48_000
        build(input: input, rate: rate, reason: reason)
    }

    private func teardownUnit(reason: String) {
        guard let u = unit else { return }
        AudioOutputUnitStop(u)
        AudioUnitUninitialize(u)
        AudioComponentInstanceDispose(u)
        unit = nil
        unitRunning = false
        unitHasInput = false
        render.withShared { $0.unit = nil; $0.running = false; $0.inputActive = false }
        render.syncWhileStopped()
        log.log("audio_device", data: ["phase": "stopped", "reason": .string(reason)])
    }

    private func build(input: Bool, rate: Double, reason: String) {
        let previousRate = unitRate
        teardownUnit(reason: "rebuild:\(reason)")
        readSessionParameters()
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: input ? kAudioUnitSubType_VoiceProcessingIO : kAudioUnitSubType_RemoteIO,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else {
            fail("component_not_found", status: -1, reason: reason)
            return
        }
        var newUnit: AudioUnit?
        var status = AudioComponentInstanceNew(component, &newUnit)
        guard status == noErr, let u = newUnit else { fail("instance_new", status: status, reason: reason); return }

        func set<T>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ element: AudioUnitElement, _ value: T) -> OSStatus {
            withUnsafeBytes(of: value) { raw in
                AudioUnitSetProperty(u, property, scope, element, raw.baseAddress, UInt32(MemoryLayout<T>.size))
            }
        }

        var format = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
            mBitsPerChannel: 16, mReserved: 0)
        let ctx = Unmanaged.passUnretained(render).toOpaque()

        status = set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(1))
        if status == noErr { status = set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(input ? 1 : 0)) }
        if status == noErr { status = AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                                           &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) }
        if status == noErr, input {
            status = AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                          &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        }
        if status == noErr {
            var cb = AURenderCallbackStruct(inputProc: speechPathOutputCallback, inputProcRefCon: ctx)
            status = AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                          &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        }
        if status == noErr, input {
            var cb = AURenderCallbackStruct(inputProc: speechPathInputCallback, inputProcRefCon: ctx)
            status = AudioUnitSetProperty(u, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 1,
                                          &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
            // Recorded samples go to our own buffer (AudioUnitRender in the callback).
            if status == noErr { status = set(kAudioUnitProperty_ShouldAllocateBuffer, kAudioUnitScope_Output, 1, UInt32(0)) }
            if status == noErr { status = set(kAUVoiceIOProperty_BypassVoiceProcessing, kAudioUnitScope_Global, 0,
                                              UInt32(bypassVoiceProcessing ? 1 : 0)) }
        }
        if status == noErr { status = AudioUnitInitialize(u) }
        guard status == noErr else {
            AudioComponentInstanceDispose(u)
            fail("configure", status: status, reason: reason)
            return
        }
        unit = u
        unitHasInput = input
        unitRate = rate
        let latencyNs = UInt64(max(0, paramLock.withLock { pOutputLatency }) * 1_000_000_000)
        render.withShared {
            $0.unit = u
            $0.sampleRate = rate
            $0.outputLatencyNs = latencyNs
            $0.inputActive = input
        }
        // The new unit's first input callback can run before its first output callback:
        // hand it the current unit and flags now, while no IO runs.
        render.syncWhileStopped()
        // Thread and rate may change with a new unit: tell WebRTC before audio flows.
        if let delegate {
            let rateChanged = previousRate != 0 && previousRate != rate
            delegate.dispatchAsync {
                delegate.notifyAudioOutputInterrupted()
                delegate.notifyAudioInputInterrupted()
                if rateChanged {
                    delegate.notifyAudioOutputParametersChange()
                    delegate.notifyAudioInputParametersChange()
                }
            }
        }
        mixer.setOutputRate(rate)
        log.log("audio_device", data: ["phase": "built", "reason": .string(reason),
                                       "unit": .string(input ? "vpio" : "remoteio"), "input": .bool(input),
                                       "bypass_vp": .bool(input && bypassVoiceProcessing),
                                       "rate": .double(rate), "previous_rate": .double(previousRate)])
        _ = startUnit(reason: reason)
    }

    @discardableResult
    private func startUnit(reason: String) -> Bool {
        guard let u = unit else { return false }
        // Patch A1: never start while interrupted (`audio_device start_while_interrupted` must stay 0).
        guard !interrupted else {
            log.log("audio_device", data: ["phase": "start_while_interrupted", "reason": .string(reason), "refused": true])
            return false
        }
        // s1025 quality (A1): a start of a unit with input is timed (25 Oct: about 4 s while the glasses' mic was
        // silent) and, while it runs, holds the frame clock's cold-start buffer.
        let input = unitHasInput
        let began = ProbeClock.monoNs()
        if input { render.withShared { $0.published.inputStartPendingSinceNs = began } }
        let status = AudioOutputUnitStart(u)
        let ended = ProbeClock.monoNs()
        let startMs = Double(ended &- began) / 1_000_000
        unitRunning = status == noErr
        let running = unitRunning
        render.withShared {
            $0.running = running
            $0.published.inputStartPendingSinceNs = 0
            if input, running {
                $0.published.inputStartedNs = ended
                $0.published.lastInputStartMs = startMs
            }
        }
        log.log("audio_device", data: ["phase": unitRunning ? "started" : "start_failed", "reason": .string(reason),
                                       "status": .int(Int(status)), "start_ms": .int(Int(startMs.rounded())),
                                       "input": .bool(input),
                                       "app_state": .string(appStateLock.withLock { appStateValue })])
        return unitRunning
    }

    private func fail(_ step: String, status: OSStatus, reason: String) {
        unit = nil
        unitRunning = false
        unitHasInput = false
        render.withShared { $0.unit = nil; $0.running = false; $0.inputActive = false }
        render.syncWhileStopped()
        log.log("audio_device", data: ["phase": "error", "step": .string(step), "status": .int(Int(status)),
                                       "reason": .string(reason)])
    }

    /// Patch M2 K5: at most one route-rate rebuild per `AudioRebuildDebounce.interval`; a change
    /// inside the window queues ONE reconcile at its end (which rebuilds only if still needed).
    private func debouncedRouteRebuild() {
        let now = Double(ProbeClock.monoNs()) / 1e9
        let wait = AudioRebuildDebounce.delay(lastRebuildAt: lastRouteRebuildAt, now: now)
        guard wait > 0 else {
            lastRouteRebuildAt = now
            rebuild(reason: "route_rate_change")
            return
        }
        guard !routeRebuildQueued else { return }
        routeRebuildQueued = true
        log.log("audio_device", data: ["phase": "route_rebuild_debounced", "wait_ms": .double((wait * 1000).rounded())])
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.routeRebuildQueued = false
            self.lastRouteRebuildAt = Double(ProbeClock.monoNs()) / 1e9
            self.reconcile(reason: "route_rate_change_debounced")
        }
    }

    // MARK: - Session notifications (PM 5: rebuild on every configuration change)

    private func startObserving() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session,
                                            queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self else { return }
                let rate = AVAudioSession.sharedInstance().sampleRate
                let action = SpeechPathUnitPolicy.routeChange(
                    hasUnit: self.unit != nil, interrupted: self.interrupted, suspended: self.suspended,
                    rateChanged: rate > 0 && rate != self.unitRate,
                    inputNoLongerAllowed: !self.sessionAllowsInput() && self.unitHasInput)
                switch action {
                case .ignore: break
                case .deferred:
                    // Patch A1: no rebuild (= implicit re-activation) inside an interruption.
                    self.log.log("audio_device", data: ["phase": "route_change_deferred", "rate": .double(rate),
                                                        "interrupted": .bool(self.interrupted)])
                case .rebuild: self.debouncedRouteRebuild()
                case .reconcile: self.reconcile(reason: "category_change")
                }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session,
                                            queue: nil) { [weak self] note in
            let raw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            self?.queue.async { [weak self] in
                guard let self, let raw, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                switch type {
                case .began:
                    let again = self.interrupted
                    self.interrupted = true
                    self.unitRunning = false
                    self.render.withShared { $0.running = false }
                    self.log.log("audio_device", data: ["phase": "interrupted", "again": .bool(again)])
                    // Patch A1: the unit is torn down and held until the interruption is cleared.
                    self.reconcile(reason: "interrupted")
                case .ended:
                    // Patch A1: the unit stays down. AudioRoute leaves the session released (PM 17);
                    // the conversation reclaims it and opens the gate (which clears the interruption)
                    // when it resumes, or the wearer's next Talk does.
                    // Review fix: a voice memo the wearer started (possibly with the conversation mic
                    // closed, so no conversation resume is armed) comes back on an explicit `ended`, as
                    // before Patch A1; otherwise it would starve and stop after `silentCaptureTimeout`.
                    if self.memoTapActive {
                        self.log.log("audio_device", data: ["phase": "interruption_ended_memo"])
                        self.queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                            guard let self, self.interrupted, self.memoTapActive else { return }
                            self.interrupted = false
                            self.log.log("audio_device", data: ["phase": "interruption_cleared", "reason": "ended_memo"])
                            self.reconcile(reason: "interruption_ended_memo")
                        }
                    } else {
                        self.log.log("audio_device", data: ["phase": "interruption_ended_held"])
                    }
                @unknown default: break
                }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session,
                                            queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self else { return }
                // Every audio object is invalid. The conversation ends (ConversationController);
                // a new connect after the reset starts clean.
                self.unit = nil
                self.unitRunning = false
                self.unitHasInput = false
                self.render.withShared { $0.unit = nil; $0.running = false; $0.inputActive = false }
                self.render.syncWhileStopped()
                self.mixer.deviceStopped(nowNs: ProbeClock.monoNs())
                self.log.log("audio_device", data: ["phase": "media_reset"])
            }
        })
    }
}

// MARK: - F2-10: main-actor waits that never hold the main thread

/// The awaited forms. Main-actor isolated on purpose: the continuation's body runs synchronously on the caller, so each
/// request is enqueued on the device queue at the call site (the order against every other queued change is the call
/// order, as with the old `queue.sync`), and the main actor is free while the queue works (a VPIO rebuild can take
/// seconds).
@MainActor
extension SpeechPathAudioDevice {
    /// Patch A1: true when the unit runs, with its input when a mic is expected and the gate is open.
    func captureRunning() async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            queryCaptureRunning(retry: false) { cont.resume(returning: $0) }
        }
    }

    /// Patch A1: one more start attempt (after a VPIO `start_failed`); returns `captureRunning()`.
    func retryCaptureStart() async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            queryCaptureRunning(retry: true) { cont.resume(returning: $0) }
        }
    }

    /// Stops (true) / restarts (false) all IO; when this returns, the change has been applied.
    func setSuspended(_ value: Bool) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            enqueueSuspended(value) { cont.resume() }
        }
    }
}

// MARK: - Render context (render threads)

/// State shared between the app side and the IO thread. The IO thread copies the shared
/// half into its own fields at the start of each cycle (under `tryLock`) and publishes
/// its evidence back the same way.
final class RenderContext: @unchecked Sendable {
    struct Shared {
        var gateOpen = false
        var admPlaying = false
        var admRecording = false
        var muteUntilNs: UInt64 = 0
        /// s1025 r2 (item 4): the output is the phone's own speaker: remote speech is zeroed.
        var phoneSpeakerMute = false
        var resetActivity = false
        var clearRing = false
        var preRollCapture = false
        var unit: AudioUnit?
        var running = false
        var inputActive = false
        var sampleRate: Double = 48_000
        var outputLatencyNs: UInt64 = 0
        var getPlayout: RTCAudioDeviceGetPlayoutDataBlock?
        var deliver: RTCAudioDeviceDeliverRecordedDataBlock?
        var published = SpeechPathEvidence()
        /// Build A voice memo tap (owner M): nil = no memo recording.
        var memoTap: MemoTapBuffer?
    }

    private let lock = RTLock()
    private var shared = Shared()
    let mixer: EarconMixer

    // IO-thread copies.
    private var gateOpen = false
    private var admPlaying = false
    private var admRecording = false
    private var muteUntilNs: UInt64 = 0
    private var phoneSpeakerMute = false
    private var preRollCapture = false
    private var unit: AudioUnit?
    private var sampleRate: Double = 48_000
    private var outputLatencyNs: UInt64 = 0
    private var getPlayout: RTCAudioDeviceGetPlayoutDataBlock?
    private var deliver: RTCAudioDeviceDeliverRecordedDataBlock?
    private var memoTap: MemoTapBuffer?
    private var activity = PlayoutActivity()
    private var lastCaptureNs: UInt64 = 0
    /// s1025 quality (A1): the last captured buffer with any non-zero sample.
    private var lastNonZeroCaptureNs: UInt64 = 0
    private var deliveredFrames: UInt64 = 0
    private var ring: CaptureRing
    private let maxFrames = 8192
    private let inputBuffer: UnsafeMutablePointer<Int16>
    private let deliverBuffer: UnsafeMutablePointer<Int16>
    private let inputList: UnsafeMutablePointer<AudioBufferList>
    private let deliverList: UnsafeMutablePointer<AudioBufferList>
    private let timebaseNumer: UInt64
    private let timebaseDenom: UInt64

    init(mixer: EarconMixer) {
        self.mixer = mixer
        ring = CaptureRing(capacity: Int(48_000 * PreRollPacing.maxSeconds))
        inputBuffer = .allocate(capacity: maxFrames)
        inputBuffer.initialize(repeating: 0, count: maxFrames)
        let deliverCapacity = maxFrames * PreRollPacing.catchUp
        deliverBuffer = .allocate(capacity: deliverCapacity)
        deliverBuffer.initialize(repeating: 0, count: deliverCapacity)
        inputList = .allocate(capacity: 1)
        inputList.initialize(to: AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 1, mDataByteSize: 0, mData: UnsafeMutableRawPointer(inputBuffer))))
        deliverList = .allocate(capacity: 1)
        deliverList.initialize(to: AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 1, mDataByteSize: 0, mData: UnsafeMutableRawPointer(deliverBuffer))))
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        timebaseNumer = UInt64(max(1, info.numer))
        timebaseDenom = UInt64(max(1, info.denom))
    }

    deinit {
        inputBuffer.deallocate()
        deliverBuffer.deallocate()
        inputList.deallocate()
        deliverList.deallocate()
    }

    /// App side: mutate the shared half under the lock.
    @discardableResult
    func withShared<T>(_ body: (inout Shared) -> T) -> T {
        lock.withLock { body(&shared) }
    }

    // MARK: IO thread

    private func hostNs(_ ts: UnsafePointer<AudioTimeStamp>) -> UInt64 {
        let t = ts.pointee
        guard t.mFlags.contains(.hostTimeValid), t.mHostTime > 0 else { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
        // mach host time is the CLOCK_UPTIME_RAW base (ProbeClock.monoNs).
        return t.mHostTime / timebaseDenom * timebaseNumer + (t.mHostTime % timebaseDenom) * timebaseNumer / timebaseDenom
    }

    /// App side, only while no IO unit runs: copies the shared flags into the IO-thread
    /// fields (blocking lock is fine here; nothing renders).
    func syncWhileStopped() {
        lock.lock()
        defer { lock.unlock() }
        copySharedLocked(nowNs: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
    }

    /// Pulls app-side flags and publishes evidence; skipped when the lock is busy.
    private func sync(nowNs: UInt64) {
        guard lock.tryLock() else { return }
        defer { lock.unlock() }
        copySharedLocked(nowNs: nowNs)
    }

    private func copySharedLocked(nowNs: UInt64) {
        gateOpen = shared.gateOpen
        admPlaying = shared.admPlaying
        admRecording = shared.admRecording
        muteUntilNs = shared.muteUntilNs
        phoneSpeakerMute = shared.phoneSpeakerMute
        preRollCapture = shared.preRollCapture
        unit = shared.unit
        if sampleRate != shared.sampleRate || ring.limit != Int(shared.sampleRate * PreRollPacing.maxSeconds) {
            ring.limit = Int(shared.sampleRate * PreRollPacing.maxSeconds)
        }
        sampleRate = shared.sampleRate
        outputLatencyNs = shared.outputLatencyNs
        getPlayout = shared.getPlayout
        deliver = shared.deliver
        memoTap = shared.memoTap
        if shared.resetActivity {
            activity.reset(at: nowNs)
            shared.resetActivity = false
        }
        if shared.clearRing {
            ring.clear()
            shared.clearRing = false
        }
        shared.published.running = shared.running
        shared.published.inputActive = shared.inputActive
        shared.published.sampleRate = sampleRate
        shared.published.playout = activity
        shared.published.lastCaptureFrameNs = lastCaptureNs
        shared.published.deliveredFrames = deliveredFrames
        shared.published.preRollOverflow = ring.overflowed
        shared.published.preRollBacklog = ring.count
        shared.published.lastNonZeroCaptureNs = lastNonZeroCaptureNs
    }

    func renderOutput(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ ts: UnsafePointer<AudioTimeStamp>,
                      _ frames: UInt32, _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        sync(nowNs: now)
        guard let ioData else { return noErr }
        let list = UnsafeMutableAudioBufferListPointer(ioData)
        guard let first = list.first, let raw = first.mData else { return noErr }
        let n = Int(frames)
        let samples = raw.assumingMemoryBound(to: Int16.self)
        let capacity = Int(first.mDataByteSize) / MemoryLayout<Int16>.size
        let count = min(n, capacity)

        var pulled = false
        if admPlaying, let getPlayout {
            pulled = getPlayout(flags, ts, 0, frames, ioData) == noErr
        }
        // Build A D7 (review fix): Aster is silent for the whole memo, not only the 1.5 s Stop flush:
        // remote speech is zeroed while the memo tap is set (earcons are mixed in after this).
        // s1025 r2 (item 4): and while the output is the phone's own receiver or speaker (glasses only).
        if !pulled || now < muteUntilNs || memoTap != nil || phoneSpeakerMute {
            samples.update(repeating: 0, count: count)
        }
        let startNs = hostNs(ts) &+ outputLatencyNs
        let endNs = startNs &+ UInt64(Double(count) / max(1, sampleRate) * 1_000_000_000)
        activity.observe(peak: PCMLevel.peak(samples, count: count), startNs: startNs, endNs: endNs)
        if mixer.mix(into: samples, frames: count, channels: 1, speechPeak: activity.speechPeak(at: startNs),
                     nowNs: startNs, cycleEndNs: endNs) {
            flags.pointee.remove(.unitRenderAction_OutputIsSilence)
        }
        return noErr
    }

    func captureInput(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ ts: UnsafePointer<AudioTimeStamp>,
                      _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        sync(nowNs: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))   // a closed gate takes effect within one buffer
        let n = Int(frames)
        let tap = memoTap
        guard gateOpen || tap != nil, let unit, n > 0, n <= maxFrames else {
            if !gateOpen && ring.count > 0 { ring.clear() }   // a closed gate discards the backlog
            return noErr
        }
        inputList.pointee.mBuffers.mData = UnsafeMutableRawPointer(inputBuffer)
        inputList.pointee.mBuffers.mDataByteSize = UInt32(n * MemoryLayout<Int16>.size)
        let status = AudioUnitRender(unit, flags, ts, bus, frames, inputList)
        guard status == noErr else { return status }
        // s1025 quality (A1): any non-zero sample, before a memo tap zeroes WebRTC's copy (digital silence is the fault).
        if PCMLevel.peak(inputBuffer, count: n) > 0 { lastNonZeroCaptureNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
        if let tap {
            // Voice memo (D7): the real samples go to the recorder; WebRTC gets silence, so the
            // model hears nothing. The frame clock (T2) still runs while the gate is open.
            tap.write(inputBuffer, count: n, sampleRate: sampleRate)
            inputBuffer.update(repeating: 0, count: n)
            guard gateOpen else { return noErr }
        }
        lastCaptureNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

        guard admRecording, let deliver else {
            // Pre-roll (D7): keep frames only when asked; otherwise nothing is kept.
            if preRollCapture { ring.push(inputBuffer, count: n) }
            return noErr
        }
        if ring.count == 0 {
            deliveredFrames &+= UInt64(n)
            return deliver(flags, ts, Int(bus), frames, inputList, nil, nil)
        }
        ring.push(inputBuffer, count: n)
        let toSend = PreRollPacing.framesToDeliver(backlog: ring.count, callbackFrames: n)
        let got = ring.pop(into: deliverBuffer, max: toSend)
        deliverList.pointee.mBuffers.mDataByteSize = UInt32(got * MemoryLayout<Int16>.size)
        deliveredFrames &+= UInt64(got)
        return deliver(flags, ts, Int(bus), UInt32(got), deliverList, nil, nil)
    }
}

private let speechPathOutputCallback: AURenderCallback = { refCon, flags, ts, _, frames, ioData in
    Unmanaged<RenderContext>.fromOpaque(refCon).takeUnretainedValue().renderOutput(flags, ts, frames, ioData)
}

private let speechPathInputCallback: AURenderCallback = { refCon, flags, ts, bus, frames, _ in
    Unmanaged<RenderContext>.fromOpaque(refCon).takeUnretainedValue().captureInput(flags, ts, bus, frames)
}
