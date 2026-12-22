// GlassesCamera: one still on request through DAT 1.0.0 (FAST_SEARCH_AND_VISION_SPEC §9.3 step 4,
// §10.3, §10.4, §11). Owner: IOS. No SwiftUI.
//
// Capture (camera-research §1, the CameraAccess sample's non-experimental path):
// - Only on the EXISTING started `GlassesSession.deviceSession`; never creates a session of its own. s1023 CR-5: a lens
//   create the foreground gate holds (Aster in the background on an unlocked phone) is the wearer's look's to release:
//   `GlassesSession.sessionForLook` lets it go and the capture waits up to 3 s for it to start (its display stays gated).
// - `addCamera(StreamConfiguration(.hvc1, .medium, 15 fps))`; state / frame / photo / error
//   listeners are registered BEFORE `stream.start()`. W2 capture C7: `.medium` and 15 fps are captureOnce's defaults, so
//   every look sends exactly that; only a capture's still passes Developer › Capture stream's resolution and frame rate
//   (AppModel+Capture), and `cam_add` logs the config asked for. An addCamera refusal says so (`addCameraRefused`), so the
//   capture can try the look's own stream once. DAT 1.0's StreamingResolution has high, medium and low; which ones the
//   glasses accept is not known here (P-C2).
// - `.waitingForDevice` for >= 5 s -> `.deviceWait`. On the first `.streaming`, ONE
//   `stream.capturePhoto(format: .jpeg)`; the compressed frames since the last keyframe are kept.
// - First of: the JPEG | 2.5 s after `.streaming` -> the latest frame (§10.3) | 6 s -> `.timeout`.
//   The fallback never ends the capture early: with no keyframe group yet, or a group that does
//   not decode, the camera keeps running and the still (or the next keyframe group) can still
//   win until the 6 s deadline. The camera stops once a frame decoded (finish) or on any end.
//   `.paused` (temple tap) -> `.paused`, never retried into.
//   In this repository the frame fallback is a stand-in (StreamFrameFallback.swift): only the JPEG or the deadline ends it.
// - `camera.stop()` on EVERY path (result, failure, cancel) before the caller speaks, and the
//   stop time is kept for the 2 s gap (#231). An unsolicited photo (the wearer's own shutter
//   press) is dropped.
// Audio (§10.4): this file never touches AVAudioSession; the conversation's route was configured
// and verified when the call started.
// Privacy (§9.4, §13): the bytes live only in memory, are handed to the caller once and never
// logged (events carry sizes and ms only). Nothing is written, cached or shown.
// HARDWARE: none of this has run on the founder's glasses [HW V1, V2, V5, V6, V7].

import CoreGraphics
import CoreMedia
import Foundation
import MWDATCamera
import MWDATCore

/// The one still a look produced. In memory only.
struct CapturedStill: @unchecked Sendable {
    enum Source: String, Sendable { case photo, frame }
    let source: Source
    /// The glasses JPEG (photo path).
    let jpeg: Data?
    /// The decoded fallback frame (frame path).
    let image: CGImage?
    let streamingMs: Double?
    let totalMs: Double
}

@MainActor
final class GlassesCamera {
    private let glasses: GlassesSession
    private let log: ProbeLog
    /// Monotonic seconds of the last `camera.stop()` (LookGuard rule 7: >= 2 s gap, #231).
    private(set) var lastStopAt: Double?
    private(set) var inFlight = false
    private var active: Capture?
    /// s1023 CR-5: a cancel arrived while the capture waited for its session (no camera to stop yet).
    private var sessionWaitCancelled = false
    /// Patch M3 review: the one pending Meta AI permission request (joined, never duplicated).
    private let permissionRequest = SingleFlightRequest<CameraPermission>()

    init(glasses: GlassesSession, log: ProbeLog = .shared) {
        self.glasses = glasses
        self.log = log
    }

    private static func now() -> Double { Double(ProbeClock.monoNs()) / 1e9 }

    // MARK: Permission (§11): checked silently at each look; requested only from Settings.

    /// Silent check. An unasked permission reads as denied (DAT has no not-determined state).
    func checkPermission() async -> CameraPermission {
        do {
            let status = try await Wearables.shared.checkPermissionStatus(.camera)
            let granted = status == .granted
            log.log("dat_permission", data: ["permission": "camera", "phase": "check", "granted": .bool(granted)])
            return granted ? .granted : .denied
        } catch {
            // Usually "nothing connected", not a denial.
            log.log("dat_permission_error", data: ["permission": "camera", "phase": "check", "error": .string(error.description)])
            return .unknown
        }
    }

    /// Opens Meta AI to ask (allow once / always / deny). Patch M2 C12 (founder item c): asked from Settings, or
    /// from the conversation's camera flow (the first "what am I looking at" without permission), which
    /// parks the conversation first and resumes it when this returns (CameraPermissionFlow).
    /// Patch M3 review: one request at a time (`SingleFlightRequest`); a caller arriving while one is pending
    /// joins it instead of starting a second one (which the SDK refuses with `requestInProgress`).
    func requestPermission() async -> CameraPermission {
        let (permission, joined) = await permissionRequest.run { [weak self] in
            await self?.requestPermissionOnce() ?? .unknown
        }
        if joined {
            log.log("dat_permission", data: ["permission": "camera", "phase": "request_joined",
                                             "granted": .bool(permission == .granted)])
        }
        return permission
    }

    private func requestPermissionOnce() async -> CameraPermission {
        if await checkPermission() == .granted { return .granted }
        do {
            let status = try await Wearables.shared.requestPermission(.camera)
            let granted = status == .granted
            log.log("dat_permission", data: ["permission": "camera", "phase": "request", "granted": .bool(granted)])
            return granted ? .granted : .denied
        } catch {
            // `requestInProgress` (a request from elsewhere is pending) and `requestTimeout` are "not answered",
            // never a denial (Patch M3).
            log.log("dat_permission_error", data: ["permission": "camera", "phase": "request", "error": .string(error.description),
                                                   "in_progress": .bool(error == .requestInProgress)])
            return .unknown
        }
    }

    // MARK: Capture

    /// One still, or a `CameraFailure`. Cancelling the calling task stops the camera at once. The look's stream is the
    /// default (.hvc1, .medium, 15 fps); W2 capture C7: a capture passes its own resolution and frame rate.
    func captureOnce(deadline: Double = LookTimeline.captureDeadline, resolution: StreamingResolution = .medium,
                     frameRate: UInt = 15) async throws -> CapturedStill {
        guard !inFlight else { throw LookCaptureError(.internalError) }
        inFlight = true
        defer { inFlight = false }
        sessionWaitCancelled = false
        let found = await startedSession()
        if sessionWaitCancelled || Task.isCancelled { throw LookCaptureError(.cancelled) }
        guard let session = found else {
            log.log("cam_error", data: ["code": "no_session"])
            throw LookCaptureError(.noSession)
        }
        let config = StreamConfiguration(videoCodec: .hvc1, resolution: resolution, frameRate: frameRate)
        let camera: Camera
        do {
            guard let c = try session.addCamera(config: config) else {
                log.log("cam_error", data: ["code": "add_camera_nil"])
                throw LookCaptureError(.noSession, addCameraRefused: true)
            }
            camera = c
        } catch let error as LookCaptureError {
            throw error
        } catch {
            log.log("cam_error", data: ["code": "add_camera", "error": .string(String(describing: error).prefix(120).description)])
            throw LookCaptureError(.internalError, addCameraRefused: true)
        }
        log.log("cam_add", data: ["codec": "hvc1", "resolution": .string(Self.resolutionName(resolution)),
                                  "fps": .int(Int(frameRate))])
        let capture = Capture(camera: camera, log: log, deadline: deadline)
        active = capture
        defer {
            active = nil
            stop(capture)
        }
        return try await withTaskCancellationHandler {
            try await capture.run()
        } onCancel: {
            Task { @MainActor in capture.finish(.failure(LookCaptureError(.cancelled))) }
        }
    }

    /// The started device session, or (s1023 CR-5) the one a held lens create brings for this look within
    /// `LensForegroundGate.lookSessionWait`. nil: no session (`no_session`, as before).
    private func startedSession() async -> DeviceSession? {
        if let session = glasses.deviceSession, glasses.status == .started { return session }
        let t0 = ProbeClock.monoNs()
        let session = await glasses.sessionForLook(maxWait: LensForegroundGate.lookSessionWait)
        log.log("cam_session_wait", data: ["ok": .bool(session != nil),
                                           "ms": .double(ProbeClock.ms(from: t0, to: ProbeClock.monoNs()))])
        return session
    }

    /// Stops a running capture now (lens / voice / phone Cancel, Pause, End, doff, fold).
    func cancel(reason: String) {
        guard let active else {
            // s1023 CR-5: still waiting for the session: the capture never starts.
            if inFlight, !sessionWaitCancelled {
                sessionWaitCancelled = true
                log.log("cam_cancel", data: ["reason": .string(reason), "phase": "session_wait"])
            }
            return
        }
        log.log("cam_cancel", data: ["reason": .string(reason)])
        active.finish(.failure(LookCaptureError(.cancelled)))
    }

    private func stop(_ capture: Capture) {
        let t0 = ProbeClock.monoNs()
        capture.stopCamera()
        lastStopAt = Self.now()
        log.log("cam_stop", data: ["ms": .double(ProbeClock.ms(from: t0, to: ProbeClock.monoNs()))])
    }

    /// `cam_add`'s resolution name (the look's own still logs "medium", as before).
    static func resolutionName(_ resolution: StreamingResolution) -> String {
        switch resolution {
        case .high: return "high"
        case .medium: return "medium"
        case .low: return "low"
        @unknown default: return "other"
        }
    }
}

/// A decoded frame handed from the decode task to the main actor (CGImage is immutable).
private struct DecodedFrame: @unchecked Sendable { let image: CGImage? }

/// A snapshot of compressed samples handed to the decode task. The buffers are immutable once
/// delivered and only read by that task.
private struct FrameGroup: @unchecked Sendable { let samples: [CMSampleBuffer] }

struct LookCaptureError: Error, Sendable {
    let failure: CameraFailure
    /// W2 capture C7: addCamera refused the stream configuration (it returned nil or threw), so no camera ran. A capture
    /// then tries the look's own stream once (AppModel+Capture); the look itself reads only `failure`. Every addCamera
    /// throw counts, DAT's device protections and session states too (DeviceSessionError: thermal, peak power, battery,
    /// an idle session), since which of DAT's errors a refused config gives is not known here (P-C2): a capture under one
    /// of those tries once more and fails the same way. The `cam_error` line logged just before each
    /// `cam_config_fallback` (add_camera_nil, or add_camera with DAT's error) tells a stream refusal from the rest.
    let addCameraRefused: Bool
    init(_ failure: CameraFailure, addCameraRefused: Bool = false) {
        self.failure = failure
        self.addCameraRefused = addCameraRefused
    }
}

/// One capture's state machine (main actor). Listener callbacks hop here from DAT's threads.
@MainActor
private final class Capture {
    private let camera: Camera
    private let log: ProbeLog
    private let deadline: Double
    private let frames = HEVCFrameBuffer()
    private var tokens: [any AnyListenerToken] = []
    private var continuation: CheckedContinuation<CapturedStill, Error>?
    private var pendingResult: Result<CapturedStill, Error>?
    private let startNs = ProbeClock.monoNs()
    private var streamingNs: UInt64?
    private var photoRequested = false
    private var waitingSince: UInt64?
    private var timers: [Task<Void, Never>] = []
    private var finished = false
    private var stopped = false
    private var firstFrameLogged = false
    /// The 2.5 s fallback (or a photo failure) fired: a decodable frame group may stand in.
    private var fallbackReason: String?
    private var decodingFallback = false
    /// The keyframe count of the group last tried, so a missed group is not decoded twice.
    private var triedKeyframe = -1
    private var fallbackWaitLogged = false

    init(camera: Camera, log: ProbeLog, deadline: Double) {
        self.camera = camera
        self.log = log
        self.deadline = deadline
    }

    func run() async throws -> CapturedStill {
        let stream = camera.stream
        let frames = self.frames
        // Listeners BEFORE start(): the publishers do not replay.
        tokens.append(stream.statePublisher.listen { [weak self] state in
            Task { @MainActor in self?.handle(state: state) }
        })
        tokens.append(stream.videoFramePublisher.listen { [weak self] frame in
            frames.append(frame.sampleBuffer)   // compressed; decoded only if the fallback fires
            Task { @MainActor in self?.noteFrame() }
        })
        tokens.append(stream.photoDataPublisher.listen { [weak self] photo in
            let data = photo.data
            let jpeg = photo.format == .jpeg
            Task { @MainActor in self?.handlePhoto(data, jpeg: jpeg) }
        })
        tokens.append(stream.errorPublisher.listen { [weak self] error in
            Task { @MainActor in self?.handle(error: error) }
        })
        timers.append(after(deadline) { c in
            c.log.log("cam_error", data: ["code": "timeout"])
            c.finish(.failure(LookCaptureError(.timeout)))
        })
        stream.start()
        return try await withCheckedThrowingContinuation { c in
            if let pending = pendingResult {
                c.resume(with: pending)
            } else {
                continuation = c
            }
        }
    }

    private func ms(_ from: UInt64) -> Double { ProbeClock.ms(from: from, to: ProbeClock.monoNs()) }

    private func handle(state: StreamState) {
        guard !finished else { return }
        log.log("cam_state", data: ["state": .string(Self.name(state)), "ms": .double(ms(startNs))])
        switch state {
        case .waitingForDevice:
            if waitingSince == nil {
                waitingSince = ProbeClock.monoNs()
                timers.append(after(LookTimeline.deviceWait) { c in
                    guard c.streamingNs == nil else { return }
                    c.log.log("cam_error", data: ["code": "device_wait"])
                    c.finish(.failure(LookCaptureError(.deviceWait)))
                })
            }
        case .streaming:
            guard streamingNs == nil else { return }
            streamingNs = ProbeClock.monoNs()
            log.log("cam_streaming", data: ["ms": .double(ms(startNs))])
            photoRequested = true
            let dispatched = camera.stream.capturePhoto(format: .jpeg)
            log.log("cam_photo_request", data: ["dispatched": .bool(dispatched)])
            // #260: under HFP the still can be lost even when dispatched; the frame carries it.
            timers.append(after(LookTimeline.photoFallbackAfterStreaming) { c in c.useFallbackFrame(reason: "no_photo") })
        case .paused:
            log.log("cam_error", data: ["code": "paused"])
            finish(.failure(LookCaptureError(.paused)))
        case .stopped:
            log.log("cam_error", data: ["code": "stopped_early"])
            finish(.failure(LookCaptureError(streamingNs == nil ? .deviceNotConnected : .photoCaptureFailed)))
        case .starting, .stopping:
            break
        }
    }

    private func noteFrame() {
        guard !finished else { return }
        if !firstFrameLogged {
            firstFrameLogged = true
            log.log("cam_first_frame", data: ["ms": .double(ms(startNs))])
        }
        // The fallback is waiting for a (new) keyframe group.
        if fallbackReason != nil { tryFallbackDecode() }
    }

    private func handlePhoto(_ data: Data, jpeg: Bool) {
        guard photoRequested, !finished else {
            // The wearer's own shutter press arrives on the same publisher: never ours to send.
            log.log("cam_photo_unsolicited", data: ["bytes": .int(data.count)])
            return
        }
        guard jpeg else {
            log.log("cam_error", data: ["code": "photo_not_jpeg"])
            useFallbackFrame(reason: "photo_not_jpeg")
            return
        }
        log.log("cam_photo_bytes", data: ["bytes": .int(data.count), "ms": .double(ms(startNs))])
        finish(.success(CapturedStill(source: .photo, jpeg: data, image: nil,
                                      streamingMs: streamingNs.map { ProbeClock.ms(from: startNs, to: $0) },
                                      totalMs: ms(startNs))))
    }

    private func handle(error: StreamError) {
        guard !finished else { return }
        let failure = Self.map(error)
        log.log("cam_error", data: ["code": .string(failure.rawValue)])
        if failure == .photoCaptureFailed, streamingNs != nil {
            // No still is coming; a frame group (now or before the deadline) stands in.
            useFallbackFrame(reason: "photo_capture_failed")
            return
        }
        finish(.failure(LookCaptureError(failure)))
    }

    /// The latest stream frame may stand in for the still (§10.3). Never ends the capture by
    /// itself: the still or a later keyframe group can still arrive before the 6 s deadline.
    private func useFallbackFrame(reason: String) {
        guard !finished else { return }
        if fallbackReason == nil { fallbackReason = reason }
        tryFallbackDecode()
    }

    /// Decodes the current keyframe group off the main actor while the camera keeps running; a
    /// decoded frame finishes the capture (which stops the camera). A group that is missing or
    /// does not decode leaves the capture waiting for the still, the next group or the deadline.
    private func tryFallbackDecode() {
        guard let reason = fallbackReason, !finished, !decodingFallback else { return }
        let keyframe = frames.keyframeCount
        let group = frames.snapshot()
        guard !group.isEmpty, keyframe != triedKeyframe else {
            if !fallbackWaitLogged {
                fallbackWaitLogged = true
                log.log("cam_fallback_wait", data: ["reason": .string(reason), "frames": .int(frames.framesSeen),
                                                    "group": .int(group.count)])
            }
            return
        }
        decodingFallback = true
        triedKeyframe = keyframe
        let t0 = ProbeClock.monoNs()
        let start = startNs
        let streaming = streamingNs
        let samples = FrameGroup(samples: group)
        let decoding = Task.detached(priority: .userInitiated) { DecodedFrame(image: HEVCFrameDecoder.decodeLatest(samples.samples)) }
        Task { @MainActor [weak self] in
            let image = await decoding.value.image
            guard let self else { return }
            self.decodingFallback = false
            self.log.log("cam_fallback_frame", data: ["decoded": .bool(image != nil), "reason": .string(reason),
                                                      "group": .int(group.count),
                                                      "ms": .double(ProbeClock.ms(from: t0, to: ProbeClock.monoNs()))])
            guard !self.finished else { return }
            guard let image else {
                self.fallbackWaitLogged = false
                return   // keep waiting: the still, the next keyframe group, or the deadline
            }
            self.finish(.success(CapturedStill(source: .frame, jpeg: nil, image: image,
                                               streamingMs: streaming.map { ProbeClock.ms(from: start, to: $0) },
                                               totalMs: ProbeClock.ms(from: start, to: ProbeClock.monoNs()))))
        }
    }

    func finish(_ result: Result<CapturedStill, Error>) {
        guard !finished else { return }
        finished = true
        for t in timers { t.cancel() }
        timers.removeAll()
        tokens.removeAll()
        frames.clear()
        stopCamera()
        if let c = continuation {
            continuation = nil
            c.resume(with: result)
        } else {
            pendingResult = result
        }
    }

    func stopCamera() {
        guard !stopped else { return }
        stopped = true
        camera.stop()
    }

    private func after(_ seconds: Double, _ body: @escaping @MainActor (Capture) -> Void) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.finished else { return }
            body(self)
        }
    }

    private static func name(_ s: StreamState) -> String {
        switch s {
        case .stopping: return "stopping"
        case .stopped: return "stopped"
        case .waitingForDevice: return "waiting_for_device"
        case .starting: return "starting"
        case .streaming: return "streaming"
        case .paused: return "paused"
        }
    }

    private static func map(_ e: StreamError) -> CameraFailure {
        switch e {
        case .internalError, .videoStreamingError, .audioStreamingError: return .internalError
        case .deviceNotFound, .deviceNotConnected: return .deviceNotConnected
        case .timeout: return .timeout
        case .permissionDenied: return .permissionDenied
        case .hingesClosed: return .hingesClosed
        case .thermalHot: return .thermalHot
        case .batteryLow: return .batteryLow
        case .peakPowerLimit: return .peakPowerLimit
        case .photoCaptureFailed: return .photoCaptureFailed
        @unknown default: return .internalError
        }
    }
}
