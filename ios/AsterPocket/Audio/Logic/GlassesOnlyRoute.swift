// Glasses-only audio route selection (AGENTS.md "Glasses only (must)"; BIG_ROUND_PLAN D3,
// requirement 2). Owner: G. The route choice lives in this one pure place instead of three call
// sites (AppModel.effectiveAudioConfig, AudioConfig(preferredMic:), ConversationController's
// cold-start fallback).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Configs are raw values
// ("C1" glasses HFP, "C2" DAT Speech, "C4" phone mic + A2DP, "C5" earbuds), as in LookRoute.
//
// RULES (D3)
// - No conversation path ever uses C4 (the phone mic). No function here returns "C4".
// - `PreferredMic.phone` still decodes from stored settings, but maps to C1. A stored
//   `audioConfig` of C4 (older builds, or the Developer route picker) is treated as C1.
// - With H0 refuted (the call screen covers the lens) C1 stays C1: the lens yields to the call
//   screen, which is an honest degraded state. The phone mic is never the answer.
// - The only automatic fallback from C1 is C2 (DAT Speech, the glasses' own speech input), and
//   only while glasses speech is attached. Otherwise the start fails honestly.
// - C4 survives only as a developer MEASUREMENT config inside Probe (H0 / echo reference). It
//   never starts a conversation.
//
// WIRING SPEC FOR R (R owns ConversationController+Session.swift; G owns this policy and its tests)
//
// 1. C4 refusal (defence in depth). At the top of `ConversationController.start(options:)`,
//    before any audio is configured or any call is requested:
//
//        guard GlassesOnlyRoute.isConversationRoute(options.audioConfig.rawValue) else {
//            log.log("conv_start_error", data: ["stage": "route", "code": "phone_mic_not_allowed"])
//            return failStart(code: "phone_mic_not_allowed", detail: "Aster talks only through your glasses")
//        }
//
//    The same guard applies to any path that swaps `options.audioConfig` mid-session (the
//    fallback below, a resume, a reconnect). Probe's C4 measurement never goes through `start`.
//
// 2. C2 fallback at a cold start. When `audio.configure(for: .c1)` throws with
//    `no_glasses_mic` or `route_not_verified`, call
//    `coldStartFallback(from: "C1", code:, glassesSpeechAttached: speech.isAttached)`.
//    - nil: fail the start with the original code (no fallback).
//    - "C2": `speech.isAttached` is guaranteed true by this policy. R must then:
//      a. configure audio for .c2 (A2DP out, no HFP mic) and set `options.audioConfig = .c2`;
//      b. run the existing C2 start path (the same code `speechReattached()` runs: start the DAT
//         Speech session, apply the mute gate) BEFORE the call request goes out, so the first
//         turn is heard;
//      c. post `fallbackNotice(to: "C2")` as a status PhoneNotice (id "route_fallback_c2") and log
//         `conv_route_fallback {from:"C1", to:"C2", code}`;
//      d. on any failure in a–b, fail the start with the ORIGINAL code (never try C4).
//    Because speech is attached only when `settings.audioConfig == .c2` today, AppModel must
//    attach Speech (`attachSpeechIfNeeded`) whenever the glasses session is started and
//    `ExperienceSettings` allows C2 as a fallback, or the fallback will (honestly) never fire.
//    That attach is R's choice; this policy only reads `glassesSpeechAttached`. Whether DAT
//    Speech attached beside a C1 HFP attempt works at all is NOT tested on glasses [HW V3/V8].

import Foundation

enum GlassesOnlyRoute {
    /// Configs a conversation may run on: glasses HFP, glasses speech (DAT Speech), earbuds
    /// (the glasses stay the lens). Never "C4".
    static let conversationRoutes: Set<String> = ["C1", "C2", "C5"]

    /// Cold-start error codes that mean "the glasses mic did not come up" (the only ones that
    /// trigger the C2 fallback).
    static let fallbackCodes: Set<String> = ["no_glasses_mic", "route_not_verified"]

    /// The code `ConversationController.start` fails with when asked to start on C4.
    static let refusalCode = "phone_mic_not_allowed"

    /// True when a conversation may start (or continue) on `config`. False for C4 and for any
    /// unknown value.
    static func isConversationRoute(_ config: String) -> Bool {
        conversationRoutes.contains(config)
    }

    /// The config a preferred-mic setting maps to ("glasses" / "phone" / "earbuds").
    /// glasses -> C1, earbuds -> C5, phone (kept only so stored settings decode) -> C1.
    static func config(forPreferredMic mic: String) -> String {
        switch mic {
        case "earbuds": return "C5"
        default: return "C1"
        }
    }

    /// The config the next conversation uses. A stored C4 (or anything unknown) becomes C1.
    /// With H0 refuted, C1 stays C1 (the lens yields to the call screen; never the phone mic).
    static func effective(configured: String, h0Refuted: Bool) -> String {
        isConversationRoute(configured) ? configured : "C1"
    }

    /// The one automatic fallback when the configured route fails at a cold start, or nil (fail
    /// the start honestly). Only C1 -> C2, only for the "glasses mic did not come up" codes, and
    /// only while glasses speech is attached.
    static func coldStartFallback(from configured: String, code: String, glassesSpeechAttached: Bool) -> String? {
        guard configured == "C1", fallbackCodes.contains(code), glassesSpeechAttached else { return nil }
        return "C2"
    }

    /// Phone notice for a fallback (nil = say nothing).
    static func fallbackNotice(to config: String) -> String? {
        config == "C2" ? "Using the glasses' speech input. The glasses mic didn't connect." : nil
    }

    // MARK: Review fixes (big round)

    /// An HFP port whose name looks like Meta glasses. The founder's glasses report
    /// "Meta RB Display 0000" (run-2 log). Marker list adapted from Hermes (MIT).
    static func looksLikeGlasses(_ portName: String) -> Bool {
        let name = portName.lowercased()
        return ["ray-ban", "rayban", "meta", "oakley", "glasses", "rb display"].contains { name.contains($0) }
    }

    /// Which HFP input a configure picks (index into `hfpPortNames`, or nil = none fits).
    /// C1 (`wantGlasses`) takes ONLY a glasses-named port: another Bluetooth headset (AirPods, a
    /// car) is never the conversation mic. No match → the configure fails with `no_glasses_mic`,
    /// so the C2 fallback (or an honest failure) follows. C5 takes only a non-glasses port.
    static func pickHFPInput(_ hfpPortNames: [String], wantGlasses: Bool) -> Int? {
        if wantGlasses { return hfpPortNames.firstIndex(where: looksLikeGlasses) }
        return hfpPortNames.firstIndex { !looksLikeGlasses($0) }
    }

    /// s1025 r2 (item 4): the output route is the phone's own receiver or speaker (AVAudioSession port types
    /// "Receiver" / "Speaker"): nothing Aster says may play there. 25 Oct (89ce5b9e, 11:58:35-45): the glasses' HFP
    /// dropped and a phone line played 8 s on the receiver. No output at all is not the phone (nothing plays).
    static let phoneSpeakerTypes: Set<String> = ["Receiver", "Speaker"]

    static func phoneSpeaker(outputTypes: [String]) -> Bool {
        outputTypes.contains { phoneSpeakerTypes.contains($0) }
    }

    /// Before a Talk (or the open-on-connect) reopens the mic. C2 has no WebRTC mic (its words
    /// come from DAT Speech) and may open; C1 / C5 open only while their expected route holds,
    /// so a dropped glasses HFP input that fell back to the built-in mic is never streamed.
    static func micMayOpen(config: String?, routeHolds: Bool) -> Bool {
        guard let config, isConversationRoute(config) else { return false }
        return config == "C2" || routeHolds
    }
}

// MARK: - Foundation patch F2-2: one guarded re-selection of the glasses input

/// df751234 13:41:31-13:41:58 UTC (and boots 7724108a, c0580d97, a4a50978): about 1 s after a doff reading the route
/// moved from the glasses HFP to the iPhone mic (`override`) while iOS still listed the glasses input
/// (`input_still_listed: true`). Since PM 5 nothing re-selects mid-call, and `pausedForRouteLoss` was only cleared by a
/// later good route check that never came: every Talk was refused (`conv_mic_open_refused`) until the app restarted.
/// Now a Talk (or a `donned` reading) with the mic CLOSED and the glasses input still listed runs ONE guarded
/// re-selection: capture stopped, `setPreferredInput(glasses)`, verify `expectedRouteHolds`, then the Talk opens; if
/// it does not verify, the cold-start route path (forget the chosen input, configure afresh) once. Never with the mic
/// open (PM 5: re-selecting mid-call made the glasses go deaf), never the phone mic. PURE. [HW]
enum RouteReselectPolicy {
    enum Step: String, Equatable, Sendable {
        /// The glasses route holds: nothing to do.
        case none
        /// Re-select the glasses input (then, if needed, the cold-start path).
        case reselect
        /// Refuse as before (the route-lost card): `why` says which guard.
        case refuse
    }

    /// Two attempts at least this far apart (repeated Talks do not churn the route). [HW]
    static let minInterval: Double = 2

    /// `config` raw value ("C1"...). Only the glasses HFP config re-selects; C5 (earbuds) and C2 keep the old path.
    static func step(config: String?, routeHolds: Bool, micOpen: Bool, glassesInputListed: Bool,
                     lastAttemptAt: Double?, now: Double) -> (step: Step, why: String) {
        if routeHolds { return (.none, "route_holds") }
        guard config == "C1" else { return (.refuse, "not_glasses_hfp") }
        if micOpen { return (.refuse, "mic_open") }
        guard glassesInputListed else { return (.refuse, "glasses_not_listed") }
        if let last = lastAttemptAt, now - last < minInterval { return (.refuse, "cooldown") }
        return (.reselect, "glasses_listed")
    }

    /// F2 review fix: a `donned` reading may re-select only while Aster still holds the audio session. While the session
    /// is yielded to the wearer's own audio (pause with music playing), the don must not take it back: that would
    /// re-interrupt the music while Aster stays paused, raise HFP beside the lens create the same don asks for, and
    /// (from the background) needs a session activation that is unproven [HW H10]. A Talk reclaims first, then checks.
    static func donMayReselect(phaseLive: Bool, micOpen: Bool, pausedForRouteLoss: Bool, audioYielded: Bool,
                               appActive: Bool, backgroundReclaimProven: Bool) -> Bool {
        guard phaseLive, !micOpen, pausedForRouteLoss, !audioYielded else { return false }
        return appActive || backgroundReclaimProven
    }

    /// F2 review fix: a failed route check while the session is yielded is expected (the session is inactive and iOS
    /// lists whatever route it likes); it is not a route loss. The next Talk reclaims and checks the route itself.
    static func routeCheckFailureCounts(audioYielded: Bool) -> Bool { !audioYielded }

    /// F2 review fix (F2-5): an HFP-down edge corroborates a doff only when the glasses HFP input really went away:
    /// Aster's session is up and not yielded, iOS no longer lists the glasses HFP input, and the edge came from iOS
    /// removing the device (`route_change:oldDeviceUnavailable`). An `override` to the iPhone mic, a category change
    /// or Aster's own transitions (`reselect_*`, `reclaim_*`, `configure_*`, `yield`, `deactivate`) never do.
    static func hfpDropCorroboratesDoff(reason: String?, sessionActive: Bool, audioYielded: Bool,
                                        glassesInputListed: Bool) -> Bool {
        guard sessionActive, !audioYielded, !glassesInputListed else { return false }
        return reason == "route_change:oldDeviceUnavailable"
    }
}
