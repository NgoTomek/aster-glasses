// ConversationController: voice memos (Build A, docs/BUILD_A_PLAN.md §5 package M, D7). Owner: M.
//
// Founder direction (AGENTS.md, 1 Oct): glasses HFP mic only, REC dot on the lens only, Aster silent
// while recording, stop by pinch or voice, transcribed + summarised by aster-api, stored encrypted in
// the memory vault, askable later. The recorder is `Memo/MemoController.swift`; this file is the
// conversation's side: the two start entry points, the route facts a start needs, and the stop the
// Stop path (owner C) calls while a memo records. Nothing here is hardware-verified.

import Foundation

extension ConversationController {
    // MARK: Route facts (MemoController reads them at start and every 0.5 s while recording)

    /// A live or warm conversation (the call is open; the mic may be paused): a memo may start.
    var memoSessionLive: Bool { phase == .live }

    /// A memo keeps recording through a reconnect (the capture tap stays on the device; frames
    /// that stop for longer than `MemoPolicy.silentCaptureTimeout` end it).
    var memoSessionAlive: Bool {
        switch phase {
        case .live: return MemoPolicy.sessionAlive(live: true, reconnecting: false, rotating: false)
        case .reconnecting: return MemoPolicy.sessionAlive(live: false, reconnecting: true, rotating: false)
        // Review fix: a silent call rotation (phase .connecting during `rotate`) must not end the memo.
        case .connecting: return MemoPolicy.sessionAlive(live: false, reconnecting: false, rotating: memoRotationInFlight)
        default: return false
        }
    }

    /// The glasses HFP route (C1): the only memo source (never the phone mic or earbuds). Review fix:
    /// read from the LIVE route, not the configuration: when the glasses' HFP input drops and the
    /// `.playAndRecord` session falls back to the built-in mic, this turns false at once.
    var memoOnGlassesHFP: Bool {
        MemoPolicy.glassesRouteHolds(currentIsC1: audio.currentConfig == .c1,
                                     configuredIsC1: options?.audioConfig == .c1,
                                     pausedForRouteLoss: pausedForRouteLoss,
                                     routeHolds: { self.audio.expectedRouteHolds(for: .c1, self.audio.snapshot()) })
    }

    /// The app's speech-path device (the memo tap lives there); nil with WebRTC's stock device.
    var memoSpeechPath: SpeechPathAudioDevice? {
        realtime.factoryMode == .speechPath ? realtime.speechPath : nil
    }

    // MARK: Entry points

    /// Lens Record (`LensAction.record`) on the rail that offers it (owner L places the button).
    func memoLensRecord(frameId: String, source: ActionSource) {
        guard let recorder = MemoController.current else {
            log.log("memo_refused", data: ["reason": "not_wired", "source": .string(source.rawValue)])
            return
        }
        if let refusal = recorder.start(.lensRecord) { showMemoRefusal(refusal) }
    }

    /// The `record` tool ("Aster, record"). No spoken answer either way (the router asks for none);
    /// a refusal shows a quiet lens card instead.
    /// Patch M2 C8: a refusal is an error the model must say honestly (`say`), never "recording"; with memory
    /// off it is `memory_off` (memos are stored only in the memory vault).
    func toolRouterRecord(arguments: String) async -> JSONValue {
        guard experience.voiceMemos else {
            return MemoPolicy.toolOutput(refusal: .memoOff, memoryEnabled: experience.memoryEnabled)
        }
        guard let recorder = MemoController.current else {
            return ["status": "refused", "error": "not_wired", "note": "The memo did not start. Never say it is recording."]
        }
        // A phone-side "Aster, record" may already have started it (the model called record too).
        if recorder.isRecording { return MemoPolicy.toolOutput(refusal: nil, memoryEnabled: experience.memoryEnabled) }
        let refusal = recorder.start(.voice)
        if let refusal { showMemoRefusal(refusal) }
        return MemoPolicy.toolOutput(refusal: refusal, memoryEnabled: experience.memoryEnabled)
    }

    /// Patch M2 C8 (founder item a; FIX_PLAN rank 8; audit voice V1): "Aster, record" / "record this
    /// conversation" is handled here from the wearer's own transcript, never left to the model (which refused
    /// it). The in-flight reply is cancelled, the ack earcon plays, the memo starts (the same path as the lens
    /// Record), and the thinking turn ends. A refusal shows its lens card and says one honest line.
    func voiceRecord() {
        stopSpeaking(source: .voice)
        // Directly (Stop marks a barge-in, which mutes the router's earcons).
        earcons?.play(.ack)
        thinkingWithdrawn = true
        defer { refreshVoiceState() }
        guard experience.voiceMemos else {
            sayPhoneLine(MemoPolicy.spokenLine(.memoOff, memoryEnabled: experience.memoryEnabled), reason: "voice_cmd:record")
            return
        }
        guard let recorder = MemoController.current else {
            log.log("memo_refused", data: ["reason": "not_wired", "source": "voice"])
            return
        }
        if recorder.isRecording { return }
        guard let refusal = recorder.start(.voice) else { return }
        showMemoRefusal(refusal)
        sayPhoneLine(MemoPolicy.spokenLine(refusal, memoryEnabled: experience.memoryEnabled), reason: "voice_cmd:record")
    }

    /// Patch M2: "stop recording" heard by the conversation (the memo listener hears it while recording).
    func voiceStopRecording() {
        if memoStopIfRecording(.voice) { return }
        // Nothing records: an ordinary Stop (the wearer wants Aster quieter).
        stopSpeaking(source: .voice)
    }

    /// For the Stop path (owner C): while a memo records, lens / voice Stop ends the memo instead
    /// of acting on the conversation. True when a memo was stopped.
    @discardableResult
    func memoStopIfRecording(_ trigger: MemoTrigger = .lensStop) -> Bool {
        guard memo != nil, let recorder = MemoController.current, recorder.isRecording else { return false }
        recorder.stop(trigger)
        return true
    }

    private func showMemoRefusal(_ refusal: MemoPolicy.StartRefusal) {
        let wayOut: String
        switch refusal {
        case .noGlassesRoute, .noSpeechPath: wayOut = "Glasses mic only"
        case .noSession: wayOut = "Start Aster first"
        case .vaultUnavailable: wayOut = "Turn on memory on phone"
        case .forgetEverythingPending: wayOut = "Forget everything is running"
        case .notPaired: wayOut = "Pair on the phone"
        case .alreadyRecording, .busy: return
        case .memoOff: wayOut = "Memos are off"
        }
        Task { @MainActor in
            _ = await toolRouterPresentAppCard(.problem(glyph: .exclamationTriangle, fact: "Can't record", wayOut: wayOut),
                                               primary: .done, secondary: nil)
        }
    }
}
