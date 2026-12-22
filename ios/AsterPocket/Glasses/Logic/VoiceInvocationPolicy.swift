// Build B "Hey Meta, start Aster" (DAT 1.0.0 VoiceInvocationsStream, experimental) rules
// (docs/BUILD_B_PLAN.md §3.2, §5 G; docs/GLASSES_START.md). Owner: G.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). The phrase works only once the app's
// invocation is configured and approved in the Meta Wearables Developer Center (founder action
// F-B1); nothing here claims it works. Every constant is [HW H15] until the founder's glasses run it.
//
// - Stream: runs only with the setting on, the Developer Center step confirmed, the SDK configured
//   and a known glasses device (`streamTarget`). A channel-level error or a failed start re-arms it
//   with backoff 2 s, 5 s, 15 s, 30 s, then stops until a device / setting change (gap K5).
// - Hand-off: the invocation is answered once; after `micWaitSeconds` without an open mic it is
//   answered with failure AND the Talk it requested is withdrawn (`withdrawal`), so the mic can
//   never open afterwards (gap K6).

import Foundation

enum VoiceInvocationPolicy {
    /// How long a voice-invocation Talk may take to open the mic before `sendFailure` and the Talk is
    /// withdrawn (`GlassesDirective.talkWithdrawn`) [HW H15].
    static let micWaitSeconds: Double = 8

    /// Re-arm backoff (seconds) by consecutive failure count [HW H15].
    static let rearmDelays: [Double] = [2, 5, 15, 30]

    /// Delay before re-arming the stream after a channel error or a failed start, by consecutive
    /// failure count (1-based); nil = stop retrying until the next device / flag change.
    static func rearmDelay(afterFailures failures: Int) -> Double? {
        guard failures >= 1, failures <= rearmDelays.count else { return nil }
        return rearmDelays[failures - 1]
    }

    /// The device the stream should listen on, or nil (stream stopped). The stream runs only when
    /// the wearer turned the setting on AND confirmed the Developer Center set-up: until then
    /// saying the phrase does nothing, and the app does not pretend otherwise (gap K4).
    /// `activeDevice` (the display-capable selector) wins; at a cold launch the first known
    /// device is used until the selector reports one.
    static func streamTarget(enabled: Bool, configured: Bool, sdkConfigured: Bool,
                             activeDevice: String?, knownDevices: [String]) -> String? {
        guard enabled, configured, sdkConfigured else { return nil }
        return activeDevice ?? knownDevices.first
    }

    /// DAT `VoiceInvocationError` case names (as `String(describing:)` gives them) that mean the
    /// channel itself is down, so the stream must be re-armed. Message-level errors (a malformed
    /// action, a failed send of one answer) leave the stream running.
    static let channelErrors: Set<String> = [
        "deviceNotFound", "channelNotConnected", "channelError", "failToSendInitRequest",
        "initRequestError", "invalidSessionState", "invalidWearablesInterface",
    ]

    static func rearms(afterError name: String) -> Bool { channelErrors.contains(name) }

    /// Review fix: a started stream counts as healthy (the failure count resets) only after this long
    /// with no channel error, or at its first LaunchApp. `start()` returning is not proof: DAT reports
    /// later channel failures through `errorPublisher` [HW H15].
    static let settleSeconds: Double = 60

    /// Review fix: the glasses link came back (disconnected -> connected) for the stream's device or its
    /// target: restart the stream with a fresh backoff (a power cycle keeps the same ids, so no
    /// device-list change fires). `previousLink` nil = first sighting (the device list handles it).
    static func rearmsOnLinkBack(previousLink: String?, link: String, device: String,
                                 streamDevice: String?, target: String?) -> Bool {
        guard let previousLink, previousLink != "connected", link == "connected" else { return false }
        return device == streamDevice || device == target
    }

    /// The copy state of the Settings toggle (G writes the words in SettingsCopy).
    enum SetupState: Equatable, Sendable {
        /// Flag off.
        case off
        /// Flag on, but the founder has not confirmed the Developer Center configuration.
        case needsDeveloperCenter
        /// Flag on and configured: listening when the glasses are connected (unverified [HW H15]).
        case listening
        /// Flag on and configured, but the stream could not start (retrying or stopped).
        case unavailable
    }

    /// `.off` / `.needsDeveloperCenter` / `.listening` / `.unavailable` from the inputs alone.
    static func setupState(enabled: Bool, configured: Bool, streamRunning: Bool) -> SetupState {
        guard enabled else { return .off }
        guard configured else { return .needsDeveloperCenter }
        return streamRunning ? .listening : .unavailable
    }

    // MARK: Withdrawing a timed-out Talk (gap K6)

    /// What `ConversationController.withdrawTalk` does to the conversation's start state.
    struct Withdrawal: Equatable, Sendable {
        /// Set `talkWithdrawn`: every cold-start checkpoint abandons before a paid call, no paid
        /// retry follows, and a call already requested connects with the mic closed.
        var markWithdrawn = false
        /// Clear `openGateOnConnect`: nothing opens the mic when a call connects.
        var clearOpenOnConnect = false
        /// The mic is already open (the wearer is talking): it is never closed by a timeout.
        var micAlreadyOpen = false
        /// Log stage.
        var stage = "nothing_pending"

        /// After this withdrawal, the connect handler's open rule
        /// (`openGateOnConnect && !gate.isOpen && !talkWithdrawn`) can no longer open the mic.
        func blocksOpenOnConnect(openGateOnConnect: Bool, talkWithdrawn: Bool) -> Bool {
            let open = clearOpenOnConnect ? false : openGateOnConnect
            let withdrawn = markWithdrawn || talkWithdrawn
            return !(open && !withdrawn)
        }
    }

    /// The withdrawal for the conversation's current state. Pure: the caller applies it.
    /// `talkSource`: the Talk in force (nil = unknown). Review fix: a Talk from any other source made
    /// after the invocation (lens pinch, Action Button, phone) is the wearer's own and is never withdrawn.
    static func withdrawal(phase: VoiceSessionPhase, gateOpen: Bool, pendingTalk: Bool,
                           talkSource: TalkSource? = nil) -> Withdrawal {
        if gateOpen { return Withdrawal(micAlreadyOpen: true, stage: "mic_open") }
        if let talkSource, talkSource != .voiceInvocation { return Withdrawal(stage: "superseded") }
        switch phase {
        case .off, .ended:
            // AppModel is still preparing the start: `start` abandons at its first checkpoint.
            guard pendingTalk else { return Withdrawal(stage: "nothing_pending") }
            return Withdrawal(markWithdrawn: true, clearOpenOnConnect: true, stage: "before_start")
        case .connecting:
            return Withdrawal(markWithdrawn: true, clearOpenOnConnect: true, stage: "connecting")
        case .reconnecting, .offline:
            return Withdrawal(markWithdrawn: true, clearOpenOnConnect: true, stage: "reconnecting")
        case .live:
            // A paused call reconnecting for this Talk (callDead) connects with the mic closed; a
            // warm Talk still waiting for the glasses gate / audio reclaim sees `talkWithdrawn` right
            // after the reclaim and returns without opening (the next Talk clears it).
            return Withdrawal(markWithdrawn: true, clearOpenOnConnect: true, stage: "live")
        }
    }
}

/// Review fix: the stream's consecutive-failure count. A successful `start()` does NOT reset it (later
/// channel errors arrive asynchronously); only proof of health does (`healthy`: the first LaunchApp or
/// `VoiceInvocationPolicy.settleSeconds` without an error) or an input change (`reset`).
struct VoiceInvocationRearmBook: Equatable, Sendable {
    private(set) var failures = 0

    /// One more failure: the re-arm delay, or nil = stop until the next input change / link back.
    mutating func failed() -> Double? {
        failures += 1
        return VoiceInvocationPolicy.rearmDelay(afterFailures: failures)
    }

    mutating func healthy() { failures = 0 }
    mutating func reset() { failures = 0 }
}

// MARK: - Lens pinch-to-start while the app runs (B-D7, flag `flagLensIdleStart`)

/// When the lens may show the resting `Mic off · Talk` frame with no conversation live, so a pinch
/// on Talk starts one (`TalkSource.lensPinch`). It never creates a DAT device session (the session
/// lifecycle budget is untouched); it only starts the display on a session that already runs, at
/// most `startBudget` times per `budgetWindow` [HW H12]. Nothing is sent or opened on don (T1, G9).
struct IdleStartInputs: Equatable, Sendable {
    var flagOn = false
    /// The display capability is attached to a started device session.
    var lensAttached = false
    var sessionStarted = false
    /// A voice session exists (any state but OFF / ENDED): the conversation owns the display.
    var conversationLive = false
    /// The wearer hid the lens (sticky until their next Talk).
    var lensHidden = false
    /// A phone-owned frame (setup test, pairing code, ruler) is on the lens.
    var otherFrameUp = false
    /// DAT case names ("unknown" never gates anything except as noted).
    var don = "unknown"
    var hinge = "unknown"
    var thermal = "unknown"
    var battery: Int?
}

struct IdleStartPolicy: Equatable, Sendable {
    /// Display starts for the idle frame per window [HW H12: battery and DWA load unmeasured].
    static let startBudget = 4
    static let budgetWindow: Double = 600
    /// Glasses battery below this: no idle frame [HW H13].
    static let minBattery = 20
    /// After a conversation ends (its display is stopped) wait this long before the idle frame. s1023 L2c: 3 s (the
    /// lifecycle's `hfpQuiet`; was 2 s), and every display start for the idle frame waits it out from the later of the
    /// display's last stop and the last HFP change (`settleRemaining`), whatever asked: 3 Oct 11:10:59 the idle frame
    /// started the display 78 ms after the conversation's end stopped it (88 ms after HFP went down) and the glasses
    /// ended that session 3.1 s later. [HW]
    static let settleAfterConversation: Double = 3
    /// s1023 CR-12: the idle frame may start the display with the phone LOCKED (in the pocket after a don, unfold or
    /// link back). A founder-visible change from the 3 Oct fix, which showed it only with Aster in front; logged
    /// `lens_idle_start {gate: "locked"}`. Set to false to revert it on its own.
    static let startsOnLockedPhone = true
    static let hotThermal: Set<String> = ["severe", "critical", "emergency", "shutdown"]

    static let frameId = "idle:start"

    /// Display starts made for the idle frame (monotonic seconds).
    private(set) var starts: [Double] = []

    init() {}

    /// Whether the idle frame is wanted now, with the reason it is not ("" when wanted).
    static func wanted(_ i: IdleStartInputs) -> (wanted: Bool, reason: String) {
        if !i.flagOn { return (false, "flag_off") }
        if i.conversationLive { return (false, "conversation") }
        if !i.sessionStarted { return (false, "no_session") }
        if !i.lensAttached { return (false, "no_lens") }
        if i.lensHidden { return (false, "lens_hidden") }
        if i.otherFrameUp { return (false, "phone_frame") }
        if i.hinge == "closed" { return (false, "folded") }
        if i.don == "doffed" { return (false, "doffed") }
        if hotThermal.contains(i.thermal) { return (false, "thermal") }
        if let b = i.battery, b < minBattery { return (false, "battery") }
        return (true, "")
    }

    /// S1023 fix lens-glasses#0 (review section 5): the edge between two of AppModel's readings that ends the wearer's
    /// dismiss of the idle frame (`LensController.noteIdleStartInputs`), nil when there is none: a don (doffed -> donned),
    /// an unfold (closed -> open), a device session that started, or the lens attaching. A link back and the wearer's
    /// Talk end it through their own calls; the conversation's end, the phone's gate, a doff, a fold, thermal and battery
    /// never do.
    static func dismissEndingEdge(from old: IdleStartInputs?, to new: IdleStartInputs) -> String? {
        guard let old else { return nil }
        if old.don == "doffed", new.don == "donned" { return "don" }
        if old.hinge == "closed", new.hinge == "open" { return "unfold" }
        if !old.sessionStarted, new.sessionStarted { return "session_started" }
        if !old.lensAttached, new.lensAttached { return "lens_attached" }
        return nil
    }

    /// A display start for the idle frame is within the budget at `now`.
    func mayStart(now: Double) -> Bool {
        starts.filter { now - $0 < Self.budgetWindow }.count < Self.startBudget
    }

    /// Records a display start (call only after `mayStart`).
    mutating func noteStart(now: Double) {
        starts = starts.filter { now - $0 < Self.budgetWindow } + [now]
    }

    /// s1023 L2c: seconds a display start for the idle frame still waits (0 = go), from the later of the display's last
    /// stop and the last HFP change (CR-12).
    static func settleRemaining(now: Double, lastStopAt: Double?, lastHFPChangeAt: Double?) -> Double {
        guard let last = [lastStopAt, lastHFPChangeAt].compactMap({ $0 }).max() else { return 0 }
        return max(0, settleAfterConversation - (now - last))
    }

    /// s1023 L2: the foreground gate's answer for the idle frame's own display start (it is never the wearer's ask).
    static func gateAllowsStart(_ decision: LensForegroundGate.Decision) -> Bool {
        switch decision {
        case .start(let by): return by != "locked" || startsOnLockedPhone
        case .wait: return false
        }
    }

    /// The resting frame: the mic-off word (the mic IS off) with Talk as the only button, and a
    /// note that names the app so the wearer knows whose Talk it is.
    static func frame(lift: Double = 0) -> LensFrame {
        LensFrame(id: frameId, cls: .micTruth, content: nil,
                  note: LensNote(nil, "Aster \u{00B7} pinch Talk to start", channel: .info),
                  rail: LensRail(.micOff, primary: .talk), lift: lift)
    }
}
