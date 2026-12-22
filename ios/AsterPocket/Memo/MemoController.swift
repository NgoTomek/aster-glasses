// Voice memo recorder (Build A, docs/BUILD_A_PLAN.md §5 package M, D7, D8). Owner: M. App-only.
//
// The glasses HFP mic only (no phone mic; no camera, so the capture LED stays off);
// a lens Record button or "Aster, record" starts it; a small REC dot on the lens only; Aster stays
// silent while recording; stop by pinch, by voice, by the phone, at the 30-minute cap, or when the
// glasses route goes away (what was captured is kept); transcribed and summarised by aster-api;
// stored encrypted in the memory vault; askable later. It mainly captures the wearer's own voice:
// how loud other people are is MEASURED (`memo_levels`), never claimed.
//
// Flow: `start` checks the route (a live or warm conversation on C1 with the speech-path device),
// sets the device's memo tap (WebRTC gets silence from then on), and shows the REC state
// (`ConversationController.memo`, drawn by the lens package). The capture worker encodes 60 s AAC
// segments that upload while recording. `stop` removes the tap, uploads the last segment, asks for
// the title / summary / to-dos and saves the memo in the vault; the lens gets a quiet
// "Memo saved · N to-dos" card (no speech, no earcon).
// Build B (O): with `flagMemoLocalTranscription` on iOS 26, segments are transcribed on the phone
// first (`MemoLocalTranscriber`); a segment with no local text is uploaded as before.
// Events: memo_start {trigger, local}, memo_stop {trigger, seconds}, memo_segment {seq, bytes, ms, ok},
// memo_summary {ms, todos}, memo_saved, memo_refused {reason}, memo_levels {…}. Counts, codes, ms
// and dB only. Nothing here is hardware-verified.

import Foundation

@MainActor
final class MemoController: ObservableObject {
    /// Read by the phone (owner U) and mirrored to the lens through ConversationController.memo.
    @Published private(set) var phase: MemoPhase = .idle

    /// The app's one recorder (one AppModel per process), for the conversation's memo entry points
    /// (`ConversationController+Memo.swift`), which have no AppModel reference.
    private(set) static weak var current: MemoController?

    private let log: ProbeLog

    // MARK: Wiring (AppModel+Memory)

    weak var conversation: ConversationController?
    var vault: MemoryVault?
    var transport: MemoTransport?
    var isPaired: () -> Bool = { false }
    var timeZone: () -> TimeZone = { .current }

    // MARK: Recording state

    private var worker: MemoCaptureWorker?
    private var session: MemoSession?
    /// Wipe fixes (the skeptic's nit): the vault's wipe fence, taken when the memo starts (it finishes into it).
    private var wipeFence: MemoWipeFence?
    private var startedAt: Double = 0
    private var trigger: MemoTrigger = .phone
    private var ticker: Task<Void, Never>?
    private var nearLimitShown = false
    /// The speech-path device the tap is set on (a rotation may replace it; the tick moves the tap).
    private weak var tappedDevice: SpeechPathAudioDevice?

    init(log: ProbeLog = .shared) {
        self.log = log
        MemoController.current = self
        // Review fix: raw segments a crash or jetsam left in tmp/memo never linger.
        let removed = MemoSegmentEncoder.sweepLeftovers()
        if removed > 0 { log.log("memo_sweep", data: ["files": .int(removed)]) }
    }

    private var now: Double { Double(ProbeClock.monoNs()) / 1e9 }

    var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    // MARK: Start

    /// Starts a memo. Returns the refusal (logged as `memo_refused`), or nil when recording.
    @discardableResult
    func start(_ trigger: MemoTrigger) -> MemoPolicy.StartRefusal? {
        let conv = conversation
        let refusal = MemoPolicy.startRefusal(
            enabled: conv?.experience.voiceMemos ?? false, phase: phase,
            sessionLive: conv?.memoSessionLive ?? false, glassesHFP: conv?.memoOnGlassesHFP ?? false,
            speechPath: conv?.memoSpeechPath != nil, paired: isPaired(), vault: vault, transport: transport != nil)
        if let refusal {
            log.log("memo_refused", data: ["reason": .string(refusal.rawValue), "trigger": .string(trigger.rawValue)])
            return refusal
        }
        guard let conv, let device = conv.memoSpeechPath, let transport, let vault else { return .noSession }
        let probe = self.log
        let worker = MemoCaptureWorker(listener: MemoStopListener(),
                                       encoder: MemoSegmentEncoder(log: { event, data in probe.log(event, data: data) }))
        worker.onStopPhrase = { [weak self] in self?.stop(.voice) }
        let clock: () -> Double = { Double(ProbeClock.monoNs()) / 1e9 }
        let log = self.log
        let session = MemoSession(transport: transport, createdAt: Date(), clock: clock,
                                  log: { event, data in log.log(event, data: data) })
        // Build B (O, B-D9): on-device transcription first, per-segment fallback to aster-api.
        let localOn = conv.experience.flagMemoLocalTranscription && MemoLocalTranscriber.isAvailable
        if localOn {
            let transcriber = MemoLocalTranscriber()
            session.localTranscribe = { audio, type in await transcriber.transcribe(audio: audio, contentType: type) }
        }
        // Review fix: the session is captured, not read from `self` — a segment the worker closed just
        // before stop() is still submitted (with the worker's own number), never dropped.
        worker.onSegment = { [session] data, type, seq in session.submit(audio: data, contentType: type, seq: seq) }
        self.session = session
        self.worker = worker
        self.trigger = trigger
        // Wipe fixes (the skeptic's nit): a Forget everything that lands before this memo is saved keeps it out of the vault.
        wipeFence = MemoWipeFence(vault: vault)
        startedAt = now
        nearLimitShown = false
        // Aster stays silent (D7, review fix): a reply still running is cancelled and its buffered audio
        // cleared (the Stop path); remote audio stays muted while the tap is set (the device zeroes it),
        // and no reply is created until the memo ends (`toolRouterIsHeld`).
        if conv.responseActive || conv.asterSpeaking { conv.stopSpeaking(source: .system) }
        let t = ProbeClock.monoNs()
        device.flushRemotePlayout(nowNs: t, maxNs: 1_500_000_000)
        device.setMemoTap(worker.tap)
        tappedDevice = device
        worker.start()
        phase = .recording(since: startedAt)
        conv.memo = MemoPolicy.lensState(phase, now: startedAt)
        log.log("memo_start", data: ["trigger": .string(trigger.rawValue),
                                     "gate_open": .bool(conv.micOpen), "local": .bool(localOn)])
        startTicker()
        return nil
    }

    // MARK: Stop

    /// Stops the memo in progress and saves it (async). A no-op when nothing records.
    func stop(_ trigger: MemoTrigger) {
        guard isRecording, let worker, let session else { return }
        ticker?.cancel()
        ticker = nil
        conversation?.memoSpeechPath?.setMemoTap(nil)
        // A route loss may have replaced the device: make sure no tap stays set anywhere.
        conversation?.realtime.speechPath?.setMemoTap(nil)
        tappedDevice?.setMemoTap(nil)
        tappedDevice = nil
        conversation?.realtime.speechPath?.endRemoteMute()
        conversation?.memo = nil
        phase = .processing
        self.worker = nil
        let fence = wipeFence
        wipeFence = nil
        let elapsed = now - startedAt
        Task { @MainActor in
            let summary = await worker.finish()
            if let last = summary.lastSegment {
                session.submit(audio: last.data, contentType: last.contentType, seq: summary.lastSeq)
            }
            let seconds = max(summary.seconds, 0)
            self.log.log("memo_stop", data: ["trigger": .string(trigger.rawValue), "seconds": .double(seconds.rounded()),
                                             "wall_seconds": .double(elapsed.rounded()), "dropped_frames": .int(summary.dropped),
                                             "segments": .int(session.segmentCount)])
            self.logLevels(summary.levels)
            guard seconds >= MemoPolicy.minimumSeconds else {
                self.log.log("memo_refused", data: ["reason": "too_short"])
                self.session = nil
                self.phase = .idle
                return
            }
            // Patch A1: audio was captured but no segment could be made: say so, never "Nothing was heard".
            if summary.captureFailed, session.segmentCount == 0 {
                self.session = nil
                self.finishFailed(code: "capture_failed")
                return
            }
            guard let vault = self.vault else {
                self.finishFailed(code: "vault_unavailable")
                return
            }
            let outcome = await session.finish(durationSeconds: seconds, levels: summary.levels,
                                               timezone: self.timeZone().identifier, sink: fence ?? MemoWipeFence(vault: vault),
                                               expectedSegments: summary.segments)
            self.session = nil
            switch outcome {
            case .saved(let memo):
                self.phase = .saved(id: memo.id, todos: memo.todos.count)
                await self.showSaved(memo)
            case .failed(let code):
                self.finishFailed(code: code)
            }
        }
    }

    // MARK: Internals

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    private func tick() {
        guard case .recording(let since) = phase else { return }
        let t = now
        if MemoPolicy.limitReached(elapsed: t - since) {
            stop(.limit)
            return
        }
        guard let conv = conversation, conv.memoSessionAlive, conv.memoOnGlassesHFP, conv.memoSpeechPath != nil else {
            log.log("memo_route_lost", data: ["seconds": .double((t - since).rounded())])
            stop(.interrupted)
            return
        }
        // A rotation may have replaced the speech-path device: the tap follows it.
        if let worker, let device = conv.memoSpeechPath, device !== tappedDevice {
            tappedDevice?.setMemoTap(nil)
            device.setMemoTap(worker.tap)
            tappedDevice = device
            log.log("memo_tap_moved", data: [:])
        }
        if let worker, t - since > MemoPolicy.silentCaptureTimeout, worker.secondsSinceLastFrame > MemoPolicy.silentCaptureTimeout {
            log.log("memo_route_lost", data: ["reason": "no_frames", "seconds": .double((t - since).rounded())])
            stop(.interrupted)
            return
        }
        let state = MemoPolicy.lensState(phase, now: t)
        if state?.nearLimit == true, !nearLimitShown {
            nearLimitShown = true
            conv.memo = state
        } else if conv.memo == nil {
            conv.memo = state
        }
    }

    private func logLevels(_ levels: MemoLevelStats?) {
        guard let levels else {
            log.log("memo_levels", data: ["windows": 0])
            return
        }
        var data: [String: JSONValue] = ["windows": .int(levels.windows), "p10": .double(levels.p10),
                                         "p50": .double(levels.p50), "p90": .double(levels.p90)]
        if let v = levels.voicedMedian { data["voiced_median"] = .double(v) }
        if let q = levels.quietSpeechShare { data["quiet_speech_share"] = .double(q) }
        log.log("memo_levels", data: data)
    }

    private func finishFailed(code: String) {
        phase = .failed(code: code)
        log.log("memo_refused", data: ["reason": .string(code)])
        guard let conv = conversation else { return }
        Task { @MainActor in
            _ = await conv.toolRouterPresentAppCard(.problem(glyph: .exclamationTriangle, fact: "Memo not saved",
                                                             wayOut: MemoController.wayOut(code)),
                                                    primary: .done, secondary: nil)
        }
    }

    /// "Memo saved · 2 to-dos": a quiet app card, no speech and no earcon.
    private func showSaved(_ memo: VoiceMemo) async {
        guard let conv = conversation else { return }
        let count = memo.todos.count
        let meta = count == 0 ? "No to-dos" : count == 1 ? "1 to-do" : "\(count) to-dos"
        let title = LensText.cutAtWord(memo.title, limit: LensBudget.line).text
        let content = LensContent.answer(hero: "Memo saved", lines: [title],
                                         provenance: LensProvenance(glyph: .checkmarkCircle, text: meta, isMemoryDisclosure: false))
        _ = await conv.toolRouterPresentAppCard(content, primary: .done, secondary: nil)
    }

    static func wayOut(_ code: String) -> String {
        switch code {
        case "no_audio", "nothing_heard": return "Nothing was heard"
        case "transcribe_failed", "not_found": return "Couldn't transcribe it"
        case "vault_unavailable", "save_failed": return "Unlock memory on phone"
        case "capture_failed": return "Couldn't save the audio"
        case MemoWipeFence.forgottenCode: return "Forget everything ran"
        default: return "Try again"
        }
    }
}
