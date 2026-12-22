// Speaking hold (STABILITY_SPEC §2.1; Build A package C). Owner: C.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). When Aster's turn is over, as
// opposed to when the player queue last had audible samples. Entry is still local playout
// evidence (PM 3); only the END is held:
// - drained + 1.2 s (`afterDrain`) when no server audio events are known;
// - drained + 0.3 s (`serverConfirmedTail`) once the server said `output_audio_buffer.stopped`
//   and no response is active (the drain is the real end);
// - while the server buffer is still open (started, not stopped / cleared), the hold lasts until
//   it closes, capped at 4 s of silence (`maxSilentWhileServerOpen`), so it is never stuck.
// `release()` ends the hold at once (buffer cleared, Stop, interrupt, addressed barge-in, session
// rotation). Mic close is NOT a release (a late result is spoken with the mic closed).
// The 1.2 / 0.3 / 4 s values are the spec's choices, unmeasured on the glasses [M].
// Times are seconds on the caller's monotonic clock. Nothing here is hardware-verified.

import Foundation

struct SpeakingHold: Equatable, Sendable {
    static let afterDrain: Double = 1.2           // founder ask: hold until drained + 1.2 s [M]
    static let serverConfirmedTail: Double = 0.3  // early release once the server confirmed the end [M]
    static let maxSilentWhileServerOpen: Double = 4.0  // never stuck: cap a silent open buffer [M]

    /// Why the hold was released early (the `speaking_hold` end log's `cause`).
    enum ReleaseCause: String, Sendable {
        case bargeIn = "barge_in"
        case stop
        case cleared
        case interrupt
        case rotation
    }

    /// Playout went inactive (end of last audible + hangover). nil while audible or before any audio.
    private(set) var drainedAt: Double?
    private(set) var lastAudibleEnd: Double?
    /// `output_audio_buffer.started` without `.stopped` / `.cleared`.
    private(set) var serverBufferOpen = false
    /// Any `output_audio_buffer.*` since the last playout start (the transport sends them).
    private(set) var serverEventsSeenThisResponse = false
    /// Stop, interrupt(), buffer cleared, addressed barge-in; reset on the next audible start.
    private(set) var released = false
    private(set) var releaseCause: ReleaseCause?
    /// Patch M2 C4 (FIX_PLAN rank 10; audit concurrency F3): audible playout was fed since the last
    /// release / reset. Between the raw playout going inactive and the 30 ms poll feeding `drainedAt`, the
    /// answer is still Aster's turn ("just drained", which the next poll confirms): 14 `drain_tail` ends
    /// in three boots fell in that window with the server buffer open, and a redelivery create went out
    /// with 3.1 s of the previous reply still to play.
    private(set) var audibleFed = false

    init() {}

    /// Local playout evidence. `active = true` clears `released` and `drainedAt` (a release in one
    /// answer never shortens the next answer's hold).
    mutating func playout(active: Bool, at t: Double, lastAudibleEnd: Double?) {
        if active {
            released = false
            releaseCause = nil
            drainedAt = nil
            audibleFed = true
            // An open server buffer (started before the local audio began) still counts.
            serverEventsSeenThisResponse = serverBufferOpen
        } else {
            drainedAt = t
            self.lastAudibleEnd = lastAudibleEnd ?? t
        }
    }

    /// `started = true` on `output_audio_buffer.started`; false on `.stopped` (and `.cleared`).
    mutating func serverBuffer(started: Bool) {
        serverBufferOpen = started
        serverEventsSeenThisResponse = true
    }

    /// Ends the hold now (`.cleared`, interrupt(), Stop, addressed speech while playout is inactive).
    mutating func release(_ cause: ReleaseCause) {
        released = true
        releaseCause = cause
        serverBufferOpen = false
        audibleFed = false
    }

    /// Back to the initial state (a new call: nothing of the old one may hold the new one).
    mutating func reset() { self = SpeakingHold() }

    /// Aster's turn is not over yet.
    func isSpeaking(playoutActive: Bool, responseActive: Bool, now t: Double) -> Bool {
        if playoutActive { return true }
        guard !released else { return false }
        // Patch M2 C4: raw playout inactive, drain not fed yet: still speaking if audio was fed. Entry stays
        // local playout evidence (PM 3): an open server buffer alone never starts Speaking.
        guard let d = drainedAt else { return audibleFed }
        if serverBufferOpen { return t - d < Self.maxSilentWhileServerOpen }
        if !responseActive, serverEventsSeenThisResponse { return t - d < Self.serverConfirmedTail }
        return t - d < Self.afterDrain
    }

    /// The hold is bridging a silent gap (audio drained, Speaking kept).
    func isBridging(playoutActive: Bool, responseActive: Bool, now t: Double) -> Bool {
        !playoutActive && isSpeaking(playoutActive: false, responseActive: responseActive, now: t)
    }

    /// Why the hold ended (only meaningful once `isSpeaking` turned false).
    func endCause(responseActive: Bool, now t: Double) -> String {
        if released, let releaseCause { return releaseCause.rawValue }
        guard let d = drainedAt else { return "drain_tail" }
        if t - d >= Self.maxSilentWhileServerOpen, serverBufferOpen { return "cap" }
        if serverEventsSeenThisResponse, !serverBufferOpen, !responseActive { return "server_confirmed" }
        return "drain_tail"
    }
}

/// The `speaking_hold` log's transitions as a pure tracker (STABILITY_SPEC §2.1 "Log").
/// The controller feeds it the held value and the raw playout on every derivation.
struct SpeakingHoldLog: Equatable, Sendable {
    enum Event: Equatable, Sendable {
        case start
        /// Playout started again inside the hold: a Speaking → Listening → Speaking flap avoided.
        case bridge(gapMs: Int, serverOpen: Bool)
        case end(cause: String, heldMs: Int)
    }

    private(set) var speaking = false
    /// When the current answer's hold began (first audible start).
    private(set) var startedAt: Double?
    /// The raw playout was inactive at the last update (for bridge detection).
    private(set) var rawWasActive = false
    /// When the raw playout last drained inside the current answer.
    private(set) var lastRawDrain: Double?

    init() {}

    /// One derivation. `held` is `SpeakingHold.isSpeaking`, `rawActive` the player queue. Returns the
    /// events to log in order (at most two: a bridge never coincides with a start or an end).
    mutating func update(held: Bool, rawActive: Bool, serverOpen: Bool, now t: Double,
                         endCause: @autoclosure () -> String) -> [Event] {
        var out: [Event] = []
        if held && !speaking {
            speaking = true
            startedAt = t
            lastRawDrain = nil
            out.append(.start)
        } else if held && speaking && rawActive && !rawWasActive, let drain = lastRawDrain {
            out.append(.bridge(gapMs: Int(((t - drain) * 1000).rounded()), serverOpen: serverOpen))
            lastRawDrain = nil
        } else if !held && speaking {
            speaking = false
            let held = startedAt.map { Int(((t - $0) * 1000).rounded()) } ?? 0
            startedAt = nil
            lastRawDrain = nil
            out.append(.end(cause: endCause(), heldMs: held))
        }
        if speaking && !rawActive && rawWasActive { lastRawDrain = t }
        rawWasActive = rawActive
        return out
    }
}

/// Review fix (Build A): `VoiceLensSnapshot.speakingReleased` stays latched until the snapshot no
/// longer says Speaking, so the release reaches the frame that actually leaves the speaking rail
/// (raw playout can stay audible for a tick or two after Stop). A latch older than `maxSeconds`
/// ends anyway, so a new reply's later exit is not sent as a release.
enum SpeakingReleaseLatch {
    static let maxSeconds: Double = 2.0

    /// After a snapshot was pushed: should the pending release be cleared now?
    static func shouldClear(pending: Bool, voice: VoiceState, setAt: Double?, now: Double) -> Bool {
        guard pending else { return false }
        if voice != .speaking { return true }
        guard let setAt else { return true }
        return now - setAt > maxSeconds
    }
}
