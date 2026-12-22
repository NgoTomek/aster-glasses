// InterruptionResume: what the conversation does when an iOS audio interruption ends
// (docs/lens-fix/FIX_PLAN.md §10 item 2, RUN2_FINDINGS item 1; BIG_ROUND_PLAN requirement 1).
// Owner: R.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// Seen on 2026-10-01 (run 2): three interruptions closed the mic while listening; two ended with
// `shouldResume`, yet the conversation stayed paused(call) and the warm clock ended it 120 s
// later. Rule: when the interruption (not the wearer) closed the mic and iOS says it may resume,
// reopen it on the GLASSES route (C1 / C2 only, never the phone mic) with the mic-open earcon
// (T1/T3: the wearer's Talk is still in force, and the earcon tells them). Without
// `shouldResume`, stay paused and let Talk resume. A wearer pause is never auto-resumed.
// While an interruption holds the mic, the warm clock does not run (bounded).

import Foundation

enum InterruptionResume {
    enum Decision: Equatable, Sendable {
        case resume
        /// "no_should_resume", "wearer_paused", "not_interruption", "route" (not a glasses route).
        case stayPaused(reason: String)
    }

    /// Pause causes an interruption produces (they hold results, §5.10).
    static let interruptionCauses: Set<PauseCause> = [.call, .siri, .audioInterruption]

    /// An interruption that never reports `.ended` stops holding the warm clock after this. [HW]
    static let holdMax: Double = 600

    /// - Parameters:
    ///   - pausedBy: the conversation's current pause cause (nil = not paused).
    ///   - shouldResume: `AVAudioSession.InterruptionOptions.shouldResume` on `.ended`.
    ///   - wearerPaused: the mic was already closed when the interruption began, or the wearer
    ///     paused during it (phone, lens, voice, Live Activity, intent).
    static func decide(pausedBy: PauseCause?, shouldResume: Bool, wearerPaused: Bool) -> Decision {
        guard let pausedBy, interruptionCauses.contains(pausedBy) else { return .stayPaused(reason: "not_interruption") }
        if wearerPaused { return .stayPaused(reason: "wearer_paused") }
        guard shouldResume else { return .stayPaused(reason: "no_should_resume") }
        return .resume
    }

    /// Episode bookkeeping on `.interruptionBegan`. iOS can send several `began` events before
    /// one `ended` (run 2 log: began at 13:36:54 while listening, then again at :56 and 13:37:00
    /// while already paused by the interruption). Only the first began of an episode starts the
    /// clock and decides whether a resume is armed; later ones change nothing (a second began
    /// would otherwise see the mic the interruption itself closed and disarm the resume).
    /// - Returns: the new `(since, armed)` pair.
    static func began(since: Double?, armed: Bool, now: Double, tracked: Bool, micOpen: Bool, live: Bool)
        -> (since: Double?, armed: Bool) {
        guard tracked, since == nil else { return (since, armed) }
        return (now, micOpen && live)
    }

    /// Glasses-only (AGENTS.md): an automatic resume re-verifies only a glasses route.
    static func routeAllowsResume(_ config: String) -> Bool { config == "C1" || config == "C2" }

    /// The warm clock is held while an interruption has the mic (`began` seen, `ended` not yet),
    /// at most `holdMax` seconds.
    static func warmClockHeld(interruptionSince: Double?, now: Double) -> Bool {
        guard let since = interruptionSince else { return false }
        return now - since < holdMax
    }
}

// MARK: - Patch M2 review: the episode bookkeeping (pure, so the K7 sequence is testable)

/// The conversation's interruption bookkeeping: the open episode (`since`, warm clock held), whether
/// the wearer's Talk is still in force (`armed`), and the K7 slow reclaim that continues after an
/// `ended` without `shouldResume` (`trickleSince`). The trickle is kept apart from `since` so an
/// `ended` always closes the episode: the next `began` starts a fresh one and the warm clock is not
/// held by a finished interruption. Talk, a successful resume, the reclaim stopping or giving up, a
/// new `began` and teardown close the trickle.
struct InterruptionEpisodeBook: Equatable, Sendable {
    var since: Double?
    var armed = false
    var trickleSince: Double?

    /// An episode or the trickle is open (the reclaim's `episodeOpen`).
    var reclaimEpisodeOpen: Bool { since != nil || trickleSince != nil }

    /// `.interruptionBegan`. Returns true for the first `began` of an episode.
    @discardableResult
    mutating func began(now: Double, tracked: Bool, micOpen: Bool, live: Bool) -> Bool {
        let first = since == nil
        // The Talk a trickle was still honouring stays in force for the new episode (the mic is closed by
        // then, so `began` alone would disarm it).
        let trickleArmed = first && trickleSince != nil && armed
        if first { trickleSince = nil }
        let episode = InterruptionResume.began(since: since, armed: armed, now: now, tracked: tracked,
                                               micOpen: micOpen, live: live)
        since = episode.since
        armed = episode.armed || trickleArmed
        return first
    }

    /// `.interruptionEnded`: closes the episode and returns its start.
    mutating func endEpisode() -> Double? {
        defer { since = nil }
        return since
    }

    /// The `ended` decision; disarms (a resume or a trickle re-arms explicitly).
    mutating func decide(pausedBy: PauseCause?, shouldResume: Bool) -> (decision: InterruptionResume.Decision, wasArmed: Bool) {
        let wasArmed = armed
        let decision = InterruptionResume.decide(pausedBy: pausedBy, shouldResume: shouldResume, wearerPaused: !armed)
        armed = false
        return (decision, wasArmed)
    }

    /// K7: keep reclaiming slowly after an `ended` without `shouldResume` (the episode itself stays closed).
    mutating func startTrickle(episodeStart: Double?, now: Double) {
        trickleSince = episodeStart ?? now
        armed = true
    }

    /// The wearer's Talk: no automatic resume on top of it. Returns true when a trickle was closed.
    @discardableResult
    mutating func talk() -> Bool {
        armed = false
        guard trickleSince != nil else { return false }
        trickleSince = nil
        return true
    }

    mutating func closeTrickle() { trickleSince = nil }

    /// A successful resume, or teardown.
    mutating func reset() { self = InterruptionEpisodeBook() }
}

// MARK: - Patch A1 (runA3, 1 Oct): interruptions with no `ended`, and a steady lens

/// iOS often sends `began` and never `ended` (runA3: ten `began` events from t=315 s, three
/// `ended`). While the wearer's Talk is in force (the interruption closed an OPEN mic, no pause
/// since), the conversation retries taking the mic back on a bounded backoff (2 / 4 / 8 s, at most
/// `maxPerWindow` attempts per `windowSeconds`), skipping a step while other audio is playing and
/// stopping for a phone call. A Talk, a wearer pause, an `ended` or a successful resume ends it.
///
/// Patch M2 K7 (audit C4; fac0e3b5 t=494-496: `gave_up` twice, back only because iOS sent `ended`;
/// 94d1acfc: 9 interruptions in 36 s, then the app was suspended for 571 s): once the fast steps of an
/// episode are spent, the reclaim keeps trickling one attempt every `trickleDelay` (15 s) until
/// `trickleMax` (5 min) after the episode's first ask, instead of giving up. Each attempt still
/// passes `step` (Talk in force, live, no call, glasses route), so a pause or a call stops it. An ask
/// more than `episodeGap` after the previous one starts a new episode (the scheduler re-asks every
/// <= 15 s plus one attempt while an episode lasts).
struct InterruptionReclaim: Equatable, Sendable {
    static let delays: [Double] = [2, 4, 8]
    static let maxPerWindow = 3
    static let windowSeconds: Double = 60
    /// Patch M2 K7. [HW]
    static let trickleDelay: Double = 15
    static let trickleMax: Double = 300
    static let episodeGap: Double = 60

    enum Step: Equatable, Sendable {
        case attempt
        /// Try again at the next delay ("other_audio").
        case wait(String)
        /// Stop retrying ("ended", "wearer_paused", "not_live", "mic_open", "call", "route").
        case stop(String)
    }

    private(set) var attempts: [Double] = []
    /// Patch M2 K7: the current episode (first ask, last ask, fast steps used in it).
    private(set) var episodeStartedAt: Double?
    private(set) var lastAskAt: Double?
    private(set) var fastInEpisode = 0

    init() {}

    /// The delay before the next attempt, or nil when the episode is over (5 min of trickle spent).
    /// Fast steps first (2 / 4 / 8 s while the 60 s window allows), then one every 15 s.
    mutating func nextDelay(now: Double) -> Double? {
        if let last = lastAskAt, now - last > Self.episodeGap {
            episodeStartedAt = nil
            fastInEpisode = 0
        }
        lastAskAt = now
        let start = episodeStartedAt ?? now
        episodeStartedAt = start
        attempts.removeAll { now - $0 >= Self.windowSeconds }
        if fastInEpisode < Self.delays.count, attempts.count < Self.maxPerWindow {
            let delay = Self.delays[min(attempts.count, Self.delays.count - 1)]
            attempts.append(now)
            fastInEpisode += 1
            return delay
        }
        guard now + Self.trickleDelay - start <= Self.trickleMax else { return nil }
        return Self.trickleDelay
    }

    /// Patch M2 K7: the next ask is a slow trickle step (logging).
    var trickling: Bool { fastInEpisode >= Self.delays.count || attempts.count >= Self.maxPerWindow }

    mutating func reset() {
        attempts.removeAll()
        episodeStartedAt = nil
        lastAskAt = nil
        fastInEpisode = 0
    }

    static func step(episodeOpen: Bool, armed: Bool, live: Bool, gateOpen: Bool, callActive: Bool,
                     otherAudioPlaying: Bool, routeAllows: Bool) -> Step {
        guard episodeOpen else { return .stop("ended") }
        guard armed else { return .stop("wearer_paused") }
        guard live else { return .stop("not_live") }
        guard !gateOpen else { return .stop("mic_open") }
        guard !callActive else { return .stop("call") }
        guard routeAllows else { return .stop("route") }
        if otherAudioPlaying { return .wait("other_audio") }
        return .attempt
    }
}

/// A short interruption (a system sound, a notification) must not flap the lens between Listening
/// and Mic off (runA3: `card_sent state:micOff` / `state:listening` every few seconds). For up to
/// `holdSeconds` after the FIRST `began` of an episode that closed an open mic, the lens keeps the
/// Listening / Hearing word it showed; if the interruption lasts, Mic off is shown at the end of
/// the hold. Calls and every other pause cause are shown at once.
enum InterruptionLensHold {
    static let holdSeconds: Double = 1.5

    static func shown(actual: VoiceState, lastShown: VoiceState?, interruptionSince: Double?, armed: Bool,
                      now: Double) -> VoiceState {
        guard case .paused(.audioInterruption) = actual, armed, let since = interruptionSince,
              now - since < holdSeconds, let last = lastShown else { return actual }
        switch last {
        case .listening, .hearing: return last
        default: return actual
        }
    }

    /// When a held frame must be re-derived (nil = nothing held).
    static func holdEnds(actual: VoiceState, shown: VoiceState, interruptionSince: Double?) -> Double? {
        guard actual != shown, let since = interruptionSince else { return nil }
        return since + holdSeconds
    }
}

// MARK: - Patch M2 K6 / K7: background mic, mic_lost once, double chirp, rebuild debounce

/// Patch M2 K6 (audit E2): every `audio_device start_failed` in the 8 hardware boots happened with
/// the app in the background, on a Talk after a pause: `releaseInputWhenGateClosed` tore the VPIO
/// input down on every pause and iOS refused to start recording again from the background
/// ('what'). Rules (PURE):
/// - the input unit is kept while the gate is closed whenever the app is not active (it is
///   released again in the foreground, where restarting it works and the mic indicator goes off);
///   the gate still drops every sample, so nothing is heard while paused;
/// - after the gate opens on a Talk path, capture must be proven running (one retry after 300 ms);
///   otherwise the gate closes again quietly and the lens says "Mic needs the phone";
/// - "I lost the mic." is spoken at most once per episode: losses less than `episodeGap` apart are
///   one episode (94d1acfc: three in 21 s). Later ones go to the lens only.
enum BackgroundMicPolicy {
    /// `releaseInputWhenGateClosed` for an app state ("active" / "inactive" / "background").
    static func releaseInputWhenGateClosed(appState: String, conversationLive: Bool) -> Bool {
        guard conversationLive else { return true }
        return appState == "active"
    }

    /// Patch M2 review: seconds the app must stay active before the kept input is released (a Notification
    /// Center pull, Face ID or Control Center sends inactive -> active within a second or two). [HW]
    static let releaseSettle: Double = 4
    /// A rebuild never cuts Aster's speech; after this long it goes anyway (a stuck playout flag). [HW]
    static let playoutWaitMax: Double = 30

    /// Whether a policy-driven rebuild may run now.
    static func mayRebuildNow(remotePlayout: Bool, waitedSeconds: Double) -> Bool {
        !remotePlayout || waitedSeconds >= playoutWaitMax
    }

    /// The capture check applies (speech-path device, a WebRTC mic, the gate open).
    static func checksCapture(speechPathDevice: Bool, usesWebRTCMic: Bool, gateOpen: Bool) -> Bool {
        speechPathDevice && usesWebRTCMic && gateOpen
    }

    /// Lens words when capture did not start (I-V1 note; plain, discreet).
    static let lensFact = "Mic needs the phone"
    static let lensWayOut = "Open Aster"
    static let phoneText = "The glasses mic couldn't start with the phone locked. Open Aster, then Talk."
}

struct MicLostEpisode: Equatable, Sendable {
    static let episodeGap: Double = 60
    private(set) var lastLostAt: Double?
    private(set) var count = 0

    init() {}

    /// A mic loss at `now`: true when "I lost the mic." may be spoken (the first of an episode).
    mutating func noteLost(now: Double) -> Bool {
        let speak = lastLostAt.map { now - $0 > Self.episodeGap } ?? true
        lastLostAt = now
        count = speak ? 1 : count + 1
        return speak
    }

    mutating func reset() {
        lastLostAt = nil
        count = 0
    }
}

/// Patch M2 K7 (audit C4; fac0e3b5 t=494.7 and t=499.1: `micClose` and `micOpen` were mixed at the
/// same `start_ns` on each resume, an audible double chirp). In both, the mic-close was still waiting
/// in the queue (64 ms, then 2.1 s while the speech path was down) when the resume asked for the
/// mic-open. A mic-open asked for while a mic-close is still unplayed in the queue cancels both: the
/// wearer never heard the close and the mic is open again. With the speech path running a mic-close
/// waits `window` (300 ms) before it is mixed, so a pair that close together still meets. Only
/// close -> open collapses; a mic-open alone is never hidden (T1/T3).
enum EarconPairCollapse {
    static let window: Double = 0.3

    /// `queued`: an earcon still waiting in the player's queue (not yet mixed).
    static func collapses(queued: Earcon, new: Earcon) -> Bool {
        queued == .micClose && new == .micOpen
    }

    /// Seconds a queued earcon still waits before it may be mixed (0 = now).
    static func holdRemaining(_ earcon: Earcon, age: Double) -> Double {
        earcon == .micClose ? max(0, window - age) : 0
    }
}

/// Patch M2 K5 (audit C7, E10): while the glasses link flaps, iOS changes the route rate several
/// times a second and each change rebuilt the audio unit (twice per flap). At most one rebuild per
/// `interval`: the first runs at once, later ones inside the interval coalesce into one at its end.
enum AudioRebuildDebounce {
    static let interval: Double = 2

    /// Seconds to wait before the next rebuild (0 = now).
    static func delay(lastRebuildAt: Double?, now: Double) -> Double {
        guard let last = lastRebuildAt else { return 0 }
        return max(0, interval - (now - last))
    }
}

// MARK: - Foundation patch F2-7: paused + backgrounded

/// What the conversation does when the app goes to the background while it is paused (PURE). df751234 (13:14:55-13:18:02
/// UTC): the wearer paused, Aster yielded the audio session (HFP down), the app went to the background at 13:15:21, the
/// background task expired at 13:16:01 and WebRTC died uncleanly at 13:16:34 (`peer connection disconnected`); the
/// warm time ended it at 13:18:01. With the audio yielded nothing keeps an iOS app running, so the call is parked
/// cleanly instead: carry-over built, call closed, the conversation stays warm (lens and Talk unchanged) and the next
/// Talk reconnects with the carry-over (the existing `callDead` path). With the glasses audio kept up while paused
/// (`keepGlassesAudioWhilePaused`), or a background reclaim proven (H10), the call is kept. One sample only [HW].
enum BackgroundPausePolicy {
    enum Branch: String, Equatable, Sendable {
        /// Not paused-and-warm, or the call is already down: nothing to decide.
        case none
        /// Audio yielded, no proven background reclaim: close the call now, keep the conversation warm.
        case parkCall = "park_call"
        /// The audio session is still Aster's (kept while paused): the app keeps running, the call stays.
        case audioKept = "audio_kept"
        /// Audio yielded but H10 showed the background reclaim works: keep the call.
        case reclaimProven = "reclaim_proven"
    }

    static func branch(appState: String, live: Bool, micOpen: Bool, callDead: Bool, audioYielded: Bool,
                       backgroundReclaimProven: Bool) -> Branch {
        guard appState == "background", live, !micOpen, !callDead else { return .none }
        if !audioYielded { return .audioKept }
        return backgroundReclaimProven ? .reclaimProven : .parkCall
    }
}
