// SpeechSource: C2 input path - on-glasses ASR text via MWDATSpeech
// (EXPERIMENTAL in DAT 1.0.0; dev/beta channels only). Owner: G1.
//
// Contract (INTERFACES.md "Glasses"):
// - `attach(to:)` adds Speech (stopped); `start()` must be called explicitly.
//   Docs: Speech may stop on inactivity/timeouts/performance constraints.
//   With `autoRevive` on, an unrequested stop after the recogniser had
//   started is answered with `start()` again (bounded attempts), the pattern
//   in Meta's BirdSpotter sample. `revive()` does the same on request.
// - Requires the DAT `.microphone` permission
//   (GlassesSession.requestMicrophonePermission) and Speech enabled for the app
//   in the Wearables Developer Center.
// - Only `isFinal == true` transcripts are acted on. `TranscriptionResult` has
//   no timing: `receivedMonoNs` (phone clock at arrival) is the only clock, and
//   it understates true latency by the glasses' endpoint delay.
// - The recogniser can hear the app's own reply audio (BirdSpotter comments).
//   C2 is therefore half-duplex: the controller calls `setMuted(true)` while
//   the model speaks; transcripts are dropped while muted and for
//   `deafTailSeconds` after unmuting, and finals that `isLikelyEcho(_:)` (or the
//   optional `echoFilter` hook) match against recent assistant text are dropped.
//   Dropped transcripts are logged with the reason, never yielded.
// - Logs "speech_state", "speech_partial", "speech_final", "speech_error"
//   (text lengths only, not text). Nothing here has been observed on hardware.

import Foundation
import MWDATCore
import MWDATSpeech

struct SpeechTranscript: Sendable, Equatable {
    let text: String
    let isFinal: Bool
    /// -1 when the SDK does not provide confidence.
    let confidence: Float
    let receivedMonoNs: UInt64
}

enum SpeechSourceEvent: Sendable {
    case state(String)
    case transcript(SpeechTranscript)
    case error(String)
    case locale(String)
}

enum SpeechSourceError: Error, Sendable {
    case unavailable
    case sdk(String)
}

@MainActor
final class SpeechSource {
    let events: AsyncStream<SpeechSourceEvent>
    private let continuation: AsyncStream<SpeechSourceEvent>.Continuation

    /// When true, transcripts are dropped (half-duplex while the model speaks).
    private(set) var isMuted = false
    /// Silence after the assistant stops speaking during which transcripts are dropped.
    var deafTailSeconds: Double = 0.6
    /// How long assistant text is remembered for echo matching.
    var echoMemorySeconds: Double = 30
    /// Restart the recogniser after an unrequested stop.
    var autoRevive = true
    var reviveAttempts = 3
    var reviveDelaySeconds: Double = 0.75
    /// Extra echo test (returns true = drop). Runs after the built-in matcher.
    var echoFilter: (@MainActor (String) -> Bool)?

    private(set) var isAttached = false
    private(set) var stateName = "detached"
    private(set) var locale: String?

    private let log: ProbeLog
    private var speech: Speech?
    private var tokens: [any AnyListenerToken] = []
    private var generation = 0
    private var wantsRunning = false
    private var hasStarted = false
    private var restartWhenStopped = false
    private var reviveTask: Task<Void, Never>?
    private var unmutedAtNs: UInt64 = 0
    private var recentAssistantText: [(text: String, monoNs: UInt64)] = []

    init(log: ProbeLog = .shared) {
        self.log = log
        var captured: AsyncStream<SpeechSourceEvent>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .unbounded) { captured = $0 }
        self.continuation = captured
    }

    /// Adds Speech to a started session (stopped state). Listeners are
    /// registered before any `start()` so early events are not missed.
    func attach(to session: DeviceSession) throws {
        if speech != nil { detach(from: session) }
        let attached: Speech?
        do {
            attached = try session.addSpeech()
        } catch {
            log.log("speech_attach", data: ["ok": false, "error": .string(error.description)])
            throw SpeechSourceError.sdk(error.description)
        }
        guard let speech = attached else {
            log.log("speech_attach", data: ["ok": false, "error": "unavailable"])
            throw SpeechSourceError.unavailable
        }
        generation += 1
        let gen = generation
        self.speech = speech
        isAttached = true
        hasStarted = false
        wantsRunning = false
        restartWhenStopped = false
        stateName = String(describing: speech.state)
        locale = speech.locale

        tokens.append(speech.statePublisher.listen { [weak self] state in
            Task { @MainActor in self?.handleState(state, generation: gen) }
        })
        tokens.append(speech.transcriptionPublisher.listen { [weak self] result in
            let received = ProbeClock.monoNs()
            Task { @MainActor in self?.handleTranscription(result, receivedMonoNs: received, generation: gen) }
        })
        tokens.append(speech.errorPublisher.listen { [weak self] error in
            Task { @MainActor in self?.handleError(error, generation: gen) }
        })
        tokens.append(speech.localePublisher.listen { [weak self] locale in
            Task { @MainActor in self?.handleLocale(locale, generation: gen) }
        })
        var data: [String: JSONValue] = ["ok": true, "state": .string(stateName)]
        if let locale { data["locale"] = .string(locale) }
        log.log("speech_attach", data: data)
    }

    func start() {
        wantsRunning = true
        restartWhenStopped = false
        guard let speech else {
            log.log("speech_start", data: ["ok": false, "error": "not_attached"])
            return
        }
        speech.start()
        log.log("speech_start", data: ["state": .string(String(describing: speech.state))])
    }

    func stop() {
        wantsRunning = false
        restartWhenStopped = false
        reviveTask?.cancel()
        reviveTask = nil
        speech?.stop()
        log.log("speech_stop")
    }

    /// Restarts Speech after the SDK stopped it (inactivity, photo, etc.).
    /// `start()` is honoured only on a stopped recogniser (BirdSpotter), so a
    /// running one is stopped first and started again when `.stopped` arrives.
    func revive() {
        guard let speech else {
            log.log("speech_revive", data: ["ok": false, "error": "not_attached"])
            return
        }
        wantsRunning = true
        let state = speech.state
        log.log("speech_revive", data: ["state": .string(String(describing: state))])
        switch state {
        case .stopped:
            speech.start()
        case .stopping:
            restartWhenStopped = true
        case .started, .starting:
            restartWhenStopped = true
            speech.stop()
        }
    }

    func detach(from session: DeviceSession?) {
        generation += 1
        wantsRunning = false
        restartWhenStopped = false
        reviveTask?.cancel()
        reviveTask = nil
        speech?.stop()
        // Skill: cancel listener tokens before removeSpeech (removal is terminal).
        tokens.removeAll()
        var removeError: String?
        if speech != nil, let session {
            do { try session.removeSpeech() } catch { removeError = error.description }
        }
        speech = nil
        isAttached = false
        stateName = "detached"
        var data: [String: JSONValue] = [:]
        if let removeError { data["remove_error"] = .string(removeError) }
        log.log("speech_detach", data: data)
    }

    // MARK: - Half-duplex + echo

    /// Half-duplex gate (C2 only).
    func setMuted(_ muted: Bool) {
        guard muted != isMuted else { return }
        isMuted = muted
        if !muted { unmutedAtNs = ProbeClock.monoNs() }
        log.log("speech_muted", data: ["muted": .bool(muted)])
    }

    /// Remember assistant text so its echo can be recognised.
    func noteAssistantSpoke(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pruneAssistantText()
        recentAssistantText.append((trimmed, ProbeClock.monoNs()))
        if recentAssistantText.count > 8 { recentAssistantText.removeFirst() }
    }

    /// True when `text` looks like the assistant's own recent speech:
    /// either it is a substring of recent assistant text (needle > 8 chars), or
    /// at least 70% of its words (3+ words) occur in it. Heuristic, untested on
    /// real glasses audio.
    func isLikelyEcho(_ text: String) -> Bool {
        pruneAssistantText()
        let needleWords = Self.words(text)
        guard !needleWords.isEmpty else { return false }
        let needle = needleWords.joined(separator: " ")
        for entry in recentAssistantText {
            let hayWords = Self.words(entry.text)
            let hay = hayWords.joined(separator: " ")
            if needle.count > 8 && hay.contains(needle) { return true }
            if needleWords.count >= 3 {
                let haySet = Set(hayWords)
                let hits = needleWords.filter { haySet.contains($0) }.count
                if Double(hits) / Double(needleWords.count) >= 0.7 { return true }
            }
        }
        return false
    }

    private func pruneAssistantText() {
        let now = ProbeClock.monoNs()
        let keepNs = UInt64(echoMemorySeconds * 1_000_000_000)
        recentAssistantText.removeAll { now > $0.monoNs && now - $0.monoNs > keepNs }
    }

    private static func words(_ s: String) -> [String] {
        s.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Reason a transcript would be dropped right now, or nil.
    private func dropReason(for text: String, isFinal: Bool) -> String? {
        if isMuted { return "muted" }
        let sinceUnmuteMs = ProbeClock.ms(from: unmutedAtNs, to: ProbeClock.monoNs())
        if unmutedAtNs != 0 && sinceUnmuteMs < deafTailSeconds * 1000 { return "deaf_tail" }
        if isFinal {
            if isLikelyEcho(text) { return "echo" }
            if let echoFilter, echoFilter(text) { return "echo_hook" }
        }
        return nil
    }

    // MARK: - SDK callbacks (main actor)

    private func handleState(_ state: SpeechState, generation gen: Int) {
        guard gen == generation else { return }
        stateName = state.description
        log.log("speech_state", data: ["state": .string(stateName)])
        continuation.yield(.state(stateName))
        switch state {
        case .started:
            hasStarted = true
        case .stopped:
            if restartWhenStopped {
                restartWhenStopped = false
                speech?.start()
            } else if wantsRunning && hasStarted && autoRevive {
                // Only a recogniser that was listening and then stopped unasked
                // is restarted (`stopped` is also its initial state).
                scheduleRevive()
            }
        case .starting, .stopping:
            break
        }
    }

    private func scheduleRevive() {
        guard reviveTask == nil else { return }
        let gen = generation
        reviveTask = Task { [weak self] in
            await self?.runRevive(generation: gen)
            self?.reviveTask = nil
        }
    }

    private func runRevive(generation gen: Int) async {
        for attempt in 1...max(reviveAttempts, 1) {
            try? await Task.sleep(nanoseconds: UInt64(reviveDelaySeconds * 1_000_000_000))
            guard !Task.isCancelled, gen == generation, wantsRunning, let speech else { return }
            guard speech.state == .stopped else { return }
            log.log("speech_revive", data: ["auto": true, "attempt": .int(attempt)])
            speech.start()
            try? await Task.sleep(nanoseconds: UInt64(reviveDelaySeconds * 1_000_000_000))
            guard !Task.isCancelled, gen == generation else { return }
            if speech.state != .stopped { return }
        }
        log.log("speech_error", data: ["error": "revive_failed", "attempts": .int(reviveAttempts)])
        continuation.yield(.error("revive_failed"))
    }

    private func handleTranscription(_ result: TranscriptionResult, receivedMonoNs: UInt64, generation gen: Int) {
        guard gen == generation else { return }
        let drop = dropReason(for: result.text, isFinal: result.isFinal)
        var data: [String: JSONValue] = [
            "len": .int(result.text.count),
            "words": .int(Self.words(result.text).count),
            "confidence": .double(Double(result.confidence)),
        ]
        if let drop { data["dropped"] = .string(drop) }
        log.log(result.isFinal ? "speech_final" : "speech_partial", data: data)
        guard drop == nil else { return }
        continuation.yield(.transcript(SpeechTranscript(text: result.text, isFinal: result.isFinal,
                                                        confidence: result.confidence,
                                                        receivedMonoNs: receivedMonoNs)))
    }

    private func handleError(_ error: SpeechError, generation gen: Int) {
        guard gen == generation else { return }
        log.log("speech_error", data: ["error": .string(error.description)])
        continuation.yield(.error(error.description))
    }

    private func handleLocale(_ value: String, generation gen: Int) {
        guard gen == generation else { return }
        locale = value
        log.log("speech_locale", data: ["locale": .string(value)])
        continuation.yield(.locale(value))
    }
}
