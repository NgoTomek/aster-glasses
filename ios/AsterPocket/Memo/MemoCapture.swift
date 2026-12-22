// Voice memo capture (Build A, docs/BUILD_A_PLAN.md D7, D8; owner M). App-only.
//
// `MemoCaptureWorker` drains the speech-path tap (`MemoTapBuffer`, filled by the capture
// callback with the glasses HFP frames) every 100 ms on its own serial queue, and:
// - measures levels (`MemoLevelMeter`, 1 s windows, logged as `memo_levels`);
// - resamples to 16 kHz mono and encodes 60 s AAC segments (`MemoSegmentEncoder`; WAV when the
//   AAC encoder is unavailable), handing each closed segment to the main actor for upload;
// - feeds the on-device stop listener (`MemoStopListener`, `SFSpeechRecognizer` with
//   `requiresOnDeviceRecognition`): the audio never leaves the phone for it, and its text is
//   never stored or logged. Without on-device recognition the memo stops by pinch only.
// Nothing here is hardware-verified: HFP capture while WebRTC gets silence, the HFP sample
// rate and the recognizer on the founder's phone are all open [HW H0] [M].

@preconcurrency import AVFoundation
import Foundation
import Speech

// `MemoSegmentEncoder` and `MemoCaptureWorker` moved to Memo/Logic/MemoSegmenter.swift (Patch A1,
// unit-tested there).

// MARK: - On-device stop listener

/// Listens, on the phone only, for "stop recording" / "Aster, stop" in the memo audio. Its text
/// is used only by `MemoStopDetector` and dropped. Unavailable (no permission, no on-device
/// model) = pinch stop only; logged once as `memo_stop_listener {available:false, reason}`.
final class MemoStopListener: MemoStopListening, @unchecked Sendable {
    private let lock = NSLock()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var taskStartedAt: Double = 0
    private var detector = MemoStopDetector()
    private var finalSeen = false
    private var running = false
    /// A recognition task is restarted this often (bounds its memory; a phrase across the seam
    /// is missed). [M]
    static let taskSeconds: Double = 50

    private static func monoSeconds() -> Double { Double(ProbeClock.monoNs()) / 1e9 }

    /// Starts when on-device recognition is available and allowed. Asks for permission once.
    func start() {
        lock.withLock { running = true }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            begin()
        case .notDetermined:
            SFSpeechRecognizer.requestAuthorization { [weak self] status in
                guard status == .authorized else {
                    ProbeLog.shared.log("memo_stop_listener", data: ["available": false, "reason": "not_authorized"])
                    return
                }
                self?.begin()
            }
        default:
            ProbeLog.shared.log("memo_stop_listener", data: ["available": false, "reason": "not_authorized"])
        }
    }

    private func begin() {
        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-GB")) ?? SFSpeechRecognizer()
        guard let recognizer, recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            ProbeLog.shared.log("memo_stop_listener", data: ["available": false, "reason": "no_on_device"])
            return
        }
        lock.withLock {
            guard running else { return }
            self.recognizer = recognizer
            startTaskLocked()
        }
        ProbeLog.shared.log("memo_stop_listener", data: ["available": true])
    }

    private func startTaskLocked() {
        guard let recognizer else { return }
        task?.cancel()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        self.request = request
        detector.reset()
        finalSeen = false
        taskStartedAt = Self.monoSeconds()
        task = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            guard let self, let result else { return }
            let text = result.bestTranscription.formattedString
            let now = Self.monoSeconds()
            self.lock.withLock {
                self.detector.heard(text, at: now)
                if result.isFinal { self.finalSeen = true }
            }
        }
    }

    /// Any thread: the 16 kHz memo audio.
    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard running else { return }
            request?.append(buffer)
            if request != nil, Self.monoSeconds() - taskStartedAt >= Self.taskSeconds {
                request?.endAudio()
                startTaskLocked()
            }
        }
    }

    /// True once a stop phrase settled (the caller stops the memo).
    func shouldStop() -> Bool {
        lock.withLock { detector.shouldStop(at: Self.monoSeconds(), final: finalSeen) }
    }

    func stop() {
        lock.withLock {
            running = false
            request?.endAudio()
            task?.cancel()
            task = nil
            request = nil
            recognizer = nil
        }
    }
}
