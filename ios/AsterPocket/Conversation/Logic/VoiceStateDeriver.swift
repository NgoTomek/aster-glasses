// Voice state from evidence (LENS_EXPERIENCE.md §4.1, T2, PM 3, PM 6). Owner: P3.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). ConversationController
// fills `VoiceEvidence` from MicGate, the AudioEvidence frame/playout clocks (P4), the
// data channel and the turn bookkeeping, then publishes `derive(_:)`. Every state is
// entered only on its named evidence:
// - LISTENING needs the mic gate open AND a mic frame < 2 s old AND an open channel,
//   or a cold start still inside its 5 s buffer. Otherwise the frame clock is stale
//   (`micFrameStale`: the controller fault-closes with Mic lost) or the channel is late
//   (RECONNECTING, "Try 1 of 3"; a slow COLD start stays CONNECTING since Patch M2 K8).
// - SPEAKING is entered only from the player queue; it ends at the speaking hold
//   (STABILITY_SPEC §2.1): `asterSpeaking` is the held value, never network events alone.
// - THINKING appears 400 ms after speech_stopped, and is withdrawn when the response turns out
//   to be wait_for_user. Build A A13: an ADDRESSED end of speech (`thinkingAtOnce`) shows it at
//   once, so the in-between Listening is never derived.
// - WORKING appears when an async tool has been pending > 0.7 s and ends at the 10 s
//   hand-back (§5.10); a quick_search keeps it until its result or the 15 s timeout.
// - LOOKING (FAST_SEARCH_AND_VISION_SPEC §9.5) while the glasses camera takes the asked-for
//   still; speech and the wearer's own voice still win (Speaking / Hearing you).
// Times are seconds on the caller's monotonic clock. Nothing here is hardware-verified.

import Foundation

/// Where the Realtime session is (transport side). The mic side is `micGateOpen` + `closedAs`.
enum VoiceSessionPhase: Equatable, Sendable {
    /// No session (OFF).
    case off
    /// A call is being opened. `startedAt` = when the wearer's Talk opened the gate.
    case connecting(startedAt: Double)
    /// Call open (data channel may still drop).
    case live
    /// Transport lost; the gate stays open, frames are discarded locally.
    case reconnecting(attempt: Int, of: Int)
    /// Gave up reconnecting (mic fault-closed).
    case offline
    case ended(EndCause)
}

/// How the mic is closed while a session is live (only read when the gate is closed).
enum MicClosedState: Equatable, Sendable {
    case paused(PauseCause)
    case standby
}

struct VoiceEvidence: Equatable, Sendable {
    var phase: VoiceSessionPhase = .off
    var micGateOpen = false
    /// A cold call is connecting for the wearer's Talk; the gate opens when it connects (D7).
    var gateOpensOnConnect = false
    var closedAs: MicClosedState = .standby
    /// The capture path delivers frames we can clock (false for C2, whose input is glasses
    /// Speech text; its gate is the Speech mute instead).
    var frameClockApplies = true
    /// Monotonic seconds of the last captured mic frame (nil = none since the gate opened).
    var lastFrameAt: Double?
    /// When the gate last opened (cold-start / warm-resume buffer reference).
    var gateOpenedAt: Double?
    /// s1025 quality (A1): when the speech-path device's unit with input last reported started (nil = unknown, e.g.
    /// the stock device), and since when a start of one is still running (nil = none).
    var inputStartedAt: Double?
    var inputStartPendingSince: Double?
    var channelOpen = false
    /// Aster's turn is not over: the player queue has audible samples, or the speaking hold still
    /// covers its end (STABILITY_SPEC §2.1). Entry is local playout evidence only (PM 3).
    var asterSpeaking = false
    /// Build A A13: the turn that just ended was addressed by the policy (follow-up window, Talk,
    /// the name): Thinking shows at once instead of after the 400 ms hysteresis.
    var thinkingAtOnce = false
    /// speech_started seen, speech_stopped not yet.
    var wearerSpeaking = false
    /// speech_stopped time of the turn still waiting for audio (nil once audio started or withdrawn).
    var awaitingReplySince: Double?
    /// The response was wait_for_user only: THINKING is withdrawn (§8.4 item 6).
    var thinkingWithdrawn = false
    /// An async tool (search) has been pending since this time; WORKING from 0.7 s to 10 s.
    var toolPendingSince: Double?
    var toolTopic: String?
    /// How long WORKING may last from `toolPendingSince`: the 10 s hand-back for research, the
    /// 15 s quick timeout for quick_search (FAST_SEARCH_AND_VISION_SPEC §5.3: no hand-back).
    var toolWorkingWindow: Double = LensTiming.workingHandBack
    /// A look is capturing (vision spec §9.3 steps 3-8): LOOKING with this topic.
    var lookingTopic: String?
    var now: Double = 0
}

enum VoiceStateDeriver {
    /// Result of one derivation: the state, plus faults the controller must act on.
    struct Outcome: Equatable, Sendable {
        var state: VoiceState
        /// Gate open, frame clock applies, and no frame for > 2 s (after the 5 s buffer):
        /// the controller fault-closes the gate (Mic lost, §5.11 degraded).
        var micFrameStale = false
        /// Cold start with no channel at 5 s: show RECONNECTING "Try 1 of 3" (§4.1).
        var coldStartLate = false
    }

    static func derive(_ e: VoiceEvidence) -> Outcome {
        switch e.phase {
        case .off: return Outcome(state: .off)
        case .ended(let cause): return Outcome(state: .ended(cause))
        case .offline: return Outcome(state: .offline)
        case .reconnecting(let attempt, let total): return Outcome(state: .reconnecting(attempt: attempt, of: total))
        case .connecting(let startedAt):
            // A cold Talk shows Connecting even though the gate (and its earcon) opens only once the
            // call is up (D7). A rotation while the mic is closed keeps PAUSED / STANDBY.
            guard e.micGateOpen || e.gateOpensOnConnect else { return Outcome(state: closedState(e)) }
            // Patch M2 K8 (integration; audit C6, 8ce8e89e: "Reconnecting" for 43 s on a first connect): a slow
            // cold start is still Connecting on the lens too; `coldStartLate` stays the evidence that it is late
            // (the phone adds the connect stage's words). Nothing was connected, so nothing is "re"-connecting.
            if e.now - startedAt >= LensTiming.coldStartBuffer {
                return Outcome(state: .connecting, coldStartLate: true)
            }
            return Outcome(state: .connecting)
        case .live:
            break
        }
        guard e.micGateOpen else {
            // Mic closed while the session is warm: PAUSED / STANDBY. A late result can still be
            // spoken (output only); the rail keeps saying "Mic off" because that is true.
            return Outcome(state: closedState(e))
        }
        if frameStale(e) { return Outcome(state: .listening, micFrameStale: true) }
        if !e.channelOpen {
            // Data channel not open yet after a warm Talk: same 5 s buffer as a cold start.
            if let opened = e.gateOpenedAt, e.now - opened < LensTiming.coldStartBuffer { return Outcome(state: .connecting) }
            return Outcome(state: .reconnecting(attempt: 1, of: 3), coldStartLate: true)
        }
        if e.asterSpeaking { return Outcome(state: .speaking) }
        if e.wearerSpeaking { return Outcome(state: .hearing) }
        // The camera is running for the wearer's ask: the lens says so until the photo is sent.
        if let topic = e.lookingTopic { return Outcome(state: .looking(topic: topic)) }
        if let since = e.awaitingReplySince, !e.thinkingWithdrawn,
           e.thinkingAtOnce || e.now - since >= LensTiming.thinkingHysteresis {
            return Outcome(state: .thinking)
        }
        if let since = e.toolPendingSince {
            let age = e.now - since
            if age >= LensTiming.workingCardDelay && age < e.toolWorkingWindow {
                return Outcome(state: .working(topic: e.toolTopic ?? ""))
            }
        }
        return Outcome(state: .listening)
    }

    /// s1025 quality (A1): an input start still running holds the cold-start buffer at most this long [M].
    static let maxPendingStart: Double = 12

    /// T2: the frame clock is stale when no frame arrived for > 2 s. Before the first frame the
    /// cold-start buffer (5 s from the gate opening) applies. s1025 quality (A1): from the input unit's start when it
    /// started after the gate opened, and not at all while a start is still running (at most `maxPendingStart`):
    /// 25 Oct, "I lost the mic" fired 5.05 s after the gate opened while the glasses' input took 4 s to start.
    static func frameStale(_ e: VoiceEvidence) -> Bool {
        guard e.frameClockApplies, e.micGateOpen else { return false }
        if let last = e.lastFrameAt, let opened = e.gateOpenedAt, last >= opened {
            return e.now - last > LensTiming.micFrameStale
        }
        guard let opened = e.gateOpenedAt else { return false }
        if let pending = e.inputStartPendingSince, e.now - max(opened, pending) < maxPendingStart { return false }
        let since = max(opened, e.inputStartedAt ?? opened)
        return e.now - since > LensTiming.coldStartBuffer
    }

    private static func closedState(_ e: VoiceEvidence) -> VoiceState {
        switch e.closedAs {
        case .paused(let cause): return .paused(cause)
        case .standby: return .standby
        }
    }
}
