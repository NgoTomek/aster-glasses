// VoicePacing: when the phone may ask aster-api for another voice/call, whether a failed start
// is retried, the connect-stage words, and the start-failure copy (docs/lens-fix/FIX_PLAN.md
// §5.3, BIG_ROUND_PLAN D1, D2). Owner: R.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// D1: the backend waits up to 25 s for OpenAI's /v1/realtime/calls (504 `upstream_slow` after
// that) and the phone's client deadline is 32 s, which must exceed the server's budget.
// D2: only a SUCCESSFUL call sets the server's 20 s per-device interval. Failed and cancelled
// attempts (5xx, upstream_slow, upstream_no_call_id, client gone before the 200) do not; they
// still count toward the hourly and daily caps. The phone mirrors that here. One automatic retry
// per Talk (at most 2 attempts), and a Pause cancels it (T1).
// An older server (before the big-round backend is deployed) still sets the interval after a
// failure: its 429 `voice_too_soon` is then waited out like any pacing refusal.

import Foundation

struct VoicePacing: Equatable, Sendable {
    /// Server: VOICE_DEVICE_INTERVAL_SECONDS (since the last SUCCESSFUL call).
    static let successInterval: Double = 20
    /// Network margin between the phone's clock and the server's acceptance time.
    static let margin: Double = 1.5
    /// D2: a failed attempt sets no interval. (FIX_PLAN §5.2 proposed a 5 s floor; superseded.)
    static let failureFloor: Double = 0
    /// Phone client deadline for `POST /api/device/voice/call` (D1). Must exceed the server's 25 s.
    static let clientDeadline: Double = 32
    /// The server's upstream budget (D1), for copy and logs only.
    static let serverUpstreamBudget: Double = 25
    /// Attempts per Talk: the first plus one automatic retry (D2).
    static let maxAttemptsPerTalk = 2
    /// Pause before the automatic retry (lets a transient upstream hiccup pass). [HW]
    static let retryDelay: Double = 1.5
    /// "Connecting" becomes "Still connecting…" after this long (FIX_PLAN §5.3).
    static let stillConnectingAfter: Double = 5

    private(set) var lastSuccessAt: Double?
    private(set) var lastFailureAt: Double?
    /// A `voice_too_soon` told us the server holds an interval we did not know about.
    private(set) var serverIntervalSince: Double?

    init() {}

    /// The server accepted a call (200 with an SDP answer).
    mutating func noteSuccess(at t: Double) {
        lastSuccessAt = t
    }

    /// A call attempt failed after the request went out.
    mutating func noteFailure(code: String, status: Int, at t: Double) {
        if code == "voice_too_soon" {
            // The server saw an accepted call this app does not know about (a relaunch, or an
            // older server that still counts failures): wait a full interval from now, once.
            if remaining(at: t) == 0 { serverIntervalSince = t }
            return
        }
        if Self.refusedBeforeAccept(code: code, status: status) { return }
        lastFailureAt = t
    }

    /// Seconds until the server accepts another voice/call from this device (0 = now).
    func remaining(at t: Double) -> Double {
        var wait: Double = 0
        if let s = lastSuccessAt { wait = max(wait, Self.successInterval + Self.margin - (t - s)) }
        if let f = lastFailureAt, Self.failureFloor > 0 { wait = max(wait, Self.failureFloor + Self.margin - (t - f)) }
        if let k = serverIntervalSince { wait = max(wait, Self.successInterval + Self.margin - (t - k)) }
        return max(0, wait)
    }

    /// Refusals that happen before the server would accept anything (no cost, no pacing).
    static func refusedBeforeAccept(code: String, status: Int) -> Bool {
        [400, 401, 403, 409, 413, 415].contains(status)
            || ["not_configured", "voice_disabled", "invalid_request", "invalid_input", "not_paired"].contains(code)
    }

    /// The upstream was slow or failed: one automatic retry may help (D2).
    static func isUpstreamRetryable(code: String, status: Int) -> Bool {
        if ["upstream_slow", "upstream_timeout", "upstream_error", "upstream_no_call_id", "timeout", "transport"].contains(code) {
            return true
        }
        return [0, 502, 503, 504].contains(status) && !["cancelled", "superseded"].contains(code)
    }

    /// Server pacing refusals: waited out, never fatal.
    static let pacingRefusals: Set<String> = ["voice_too_soon", "voice_busy"]

    /// Whether a failed cold attempt is retried automatically (D2): the code may help on retry,
    /// this Talk has attempts left, and the wearer's Talk is still in force (not withdrawn by a
    /// Pause, T1).
    static func shouldRetry(code: String, status: Int, attemptsSoFar: Int, talkInForce: Bool) -> Bool {
        guard talkInForce, attemptsSoFar < maxAttemptsPerTalk else { return false }
        return isUpstreamRetryable(code: code, status: status) || pacingRefusals.contains(code)
    }

    /// The phone's progress words while a cold start runs (FIX_PLAN §5.3).
    static func connectStage(elapsed: Double, retrying: Bool) -> VoiceConnectStage {
        if retrying { return .retrying }
        return elapsed >= stillConnectingAfter ? .stillConnecting : .connecting
    }
}

/// `Server-Timing: upstream;dur=<ms>` from the voice route (B adds it on 200 and 504).
enum ServerTiming {
    /// The `upstream` metric's duration in ms, or nil.
    static func upstreamMs(_ header: String?) -> Double? {
        guard let header else { return nil }
        for metric in header.split(separator: ",") {
            let parts = metric.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let name = parts.first, name.lowercased() == "upstream" else { continue }
            for p in parts.dropFirst() {
                let kv = p.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if kv.count == 2, kv[0].lowercased() == "dur", let v = Double(kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))),
                   v.isFinite, v >= 0 {
                    return v
                }
            }
        }
        return nil
    }
}

/// Phone copy for a voice start that failed (FIX_PLAN §4.4, §5.3). Plain words: never the
/// server's detail, never "error", "upstream", "HTTP" or a code.
enum VoiceStartCopy {
    static let fallback = "Couldn't start voice. Try again."

    static func failureText(_ code: String) -> String {
        switch code {
        case "not_paired": return "Pair this phone with Aster first."
        case "assistant_pair_required", "device_required", "device_disconnected": return "This phone needs to be paired again."
        case "mic_permission": return "Allow microphone access in Settings."
        case "no_glasses_speech": return "Glasses speech is unavailable. Connect your glasses."
        case "phone_mic_not_allowed": return "Aster talks only through your glasses. Connect your glasses."
        case "background_activation": return "Open Aster on your phone to start."
        case "no_glasses_mic": return "The glasses mic isn't available. Check the glasses are connected, then try again."
        case "no_earbuds_mic": return "No earbud mic found. Connect your earbuds, or choose Glasses in Settings."
        case "route_not_verified": return "The glasses audio didn't settle. Try again."
        case "audio_session", "audio_route", "audio_cancelled": return "Couldn't start audio on this phone. Try again."
        case "voice_too_soon": return "Aster needs a few seconds before a new call. Try again shortly."
        case "voice_busy": return "Aster is setting up another call. Try again in a moment."
        case "voice_hourly_limit": return "You've reached this hour's voice limit. Try again later."
        case "voice_daily_limit": return "Voice has reached today's limit on this server. Try again tomorrow."
        case "voice_disabled", "not_configured": return "Voice is turned off on Aster's server."
        case "rate_limited": return "Aster is busy right now. Try again later."
        case "upstream_slow", "upstream_timeout", "timeout": return "The voice service is slow right now. Talk to try again."
        case "upstream_error", "internal_error", "upstream_no_call_id": return "The voice service had a problem. Talk to try again."
        case "transport": return "Can't reach Aster. Check phone signal, then try again."
        default: return fallback
        }
    }
}
