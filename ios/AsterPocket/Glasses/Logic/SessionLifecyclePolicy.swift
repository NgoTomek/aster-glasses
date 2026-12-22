// SessionLifecyclePolicy: when the app may create (or stop) a DAT device session
// (docs/lens-fix/FIX_PLAN.md §1.2, §2.2, §10 item 1; BIG_ROUND_PLAN requirement 1). Owner: R.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Times are monotonic seconds
// supplied by the caller (ProbeClock in the app, literals in tests). GlassesSession asks
// `decide(_:conversationLive:now:)` before every create and logs the answer
// (`dat_create_decision`).
//
// Why: on 2026-10-01 the app re-created the session 2.5 s after every device end (5 sessions in
// 266 s, one 2.4 s after HFP went down) and the 5th session wedged the glasses' display app
// (DIAGNOSIS §2). One session per wear: re-create only on a trigger, never from a polling loop;
// at least 10 s after an end; at most 3 automatic creates per 10 min (a success does NOT reset
// the count); never while HFP is up or within 3 s of an HFP change; never while doffed.
//
// Nothing here is hardware-verified. Every constant tagged [HW] is a starting value that the
// founder's re-test (FIX_PLAN §8, R1-R9) confirms or changes. `hfpQuiet = 3 s` in particular has
// no evidence behind it (FIX_PLAN §1.4, R7).
//
// Patch M1 (hardware run M1, 2 Oct 03:24, boot c0580d97): the glasses ended the session
// ("Session ended by device", t=101.1, 99.6 s old, link up, donned, hinge open) while HFP had
// been up and unchanged for 92 s, and the old rule 3 refused every re-create with `hfp_active`
// for the rest of the conversation: voice went on, the lens never came back. Rule 3 now has ONE
// narrow exception, the HFP recovery (`hfpRecoveryDecision`): with a conversation live and the
// last end a device end (`glassesEnded`), a create may run while HFP is up once HFP has been
// unchanged for `hfpSteadyFor`, after a gap that backs off 10 -> 30 -> 90 s while recovery
// sessions keep ending young, at most `hfpRecoveryBudget` automatic recoveries per 10 min.
// A recovery create that fails changes the last end to `stoppedNoReason`, so no further HFP-up
// create is tried until HFP drops (meta-wearables-dat-ios #292: HFP use around session cycling
// can leave the glasses needing a power cycle; #231: no rapid cycling, >= 2 s between sessions).
// Every create still passes rules 1, 2, 2b and 4-7. Not hardware-verified [HW].
//
// Patch M2 (audit-connection C2, C3, C5, C7; FIX_PLAN M2-C; PATCH_M2_PLAN K1-K5):
// - K1: a `.disconnected` end is HFP-recoverable too (7724108a: the link dropped with the session at
//   t=26.6, came back steady at t=36.0 with HFP up, and the lens stayed off until the conversation
//   ended at t=133.6). Every automatic HFP-up recovery now also needs the link steady for
//   `linkSteadyFor` (15 s). A deliberate Reconnect lens / Resume on glasses may create with HFP up
//   after ANY end kind (or none) once HFP has been steady for `hfpSteadyFor`; rules 1, 2, 2b, 4, 5
//   still apply.
// - K3: once `hfpRecoveryBudget` is spent, one more HFP-up recovery is allowed every
//   `budgetTrickleInterval` (5 min); the general 3-per-10-min budget trickles the same way for the
//   HFP recovery only (94d1acfc had 4 device ends in 39 min). `CreateTrigger.sessionEnded` names the
//   end-recovery trigger in the logs (it was logged as `conversationPaused`).
// - K5: `flapDrops` (3) link drops inside `flapWindow` (60 s) pause automatic creates (Talk's lens
//   create too) for `flapHold` (60 s) from the last drop: `refused(flapping)`. Deliberate acts still
//   pass (the wearer asked). c0580d97 t=362-440 and 7724108a t=11-27 show the link flapping around
//   HFP bring-up; every create in it died within a second.
// - K2: `SelectorRebuildPolicy` and `DeviceReadiness` (bottom of this file): after Meta re-registration
//   the app's one AutoDeviceSelector never reported a device again (c0580d97 t=265-440).
// Nothing of this is hardware-verified [HW].
//
// Patch M3 (hardware run N1, 2 Oct 09:54, boot df751234): the app launched in the background, the first
// create (link back, t=0.38) failed at `start()` ("No eligible device available"), and the min gap moved the
// retry to t=10.4. The wearer pressed Talk at t=6.7: Talk did not wait (0.35 ms, no session), HFP came up, and
// every later create was refused `hfp_active` because the last end (`stoppedNoReason`, a failed create) is not
// a device end. The lens appeared only after the Bluetooth link bounced at t=152-161. Two changes:
// - M3a: a Talk's first create after launch / link back (no session started since, the last end a create that
//   never started) waits only `talkFirstCreateGap` (3 s, above Meta's 2 s floor) instead of the 10 s min gap.
//   GlassesSession waits for it inline (TalkLensWait), at most ~4 s, before voice opens HFP.
// - M3b: a conversation whose lens has NOT been up yet (no session started since the conversation began; the
//   last end a failed / never-started create or `stoppedNoReason`, or no end at all) gets the same paced HFP-up
//   recovery as a device end: HFP steady, link steady, the backed-off gap, the recovery budget, the floor wait.
//   Every wedge guard stays: DWA down, flapping, and a create that failed WHILE HFP was up still stops HFP-up
//   creates until HFP drops (`lastCreateFailedWithHFP`).
// Nothing of this is hardware-verified [HW].
//
// Foundation patch F2-1 (docs/FOUNDATION.md §6; hardware run N1, boot df751234, 13:03-13:26 UTC): ordinary
// fold / unfold link-back creates filled the 3-per-10-min budget (13:03:34, 13:07:37, 13:11:27, 13:14:18), so the
// mid-conversation lens loss at 13:14:58 was refused `budget_spent` at 13:15:09 and again at 13:18:01, and nothing
// asked again until a don at 13:26:10. Three changes:
// - F2-1a: a counted automatic create whose session lived `healthyResetAfter` (60 s) or ended folded / doffed (the
//   wearer folded or took the glasses off: not a wedge symptom) is refunded from the budget (`sessionEnded`). A fold
//   no longer raises the A2 R2 backoff streak either (the wearer's act, not a session the glasses killed).
// - F2-1b: the wearer's own Talk / pinch (`.talk`) is exempt from rule 6 and is not counted (like a deliberate act);
//   every safety rule (DWA, doffed override, flapping, HFP, gaps, backoff) still applies.
// - F2-1c: GlassesSession asks again when the budget frees (`BudgetRetry`) while a conversation is live, instead of
//   waiting for the next trigger.
// Not hardware-verified [HW].
//
// s1023 lens track (docs/s1023/lens-design.md §2 and its Critique; boots b79d3088 3 Oct, 28e1db9f 23 Oct): every
// lens-down stretch during talk on the F2 build began with the glasses ending a session themselves ("Session ended by
// device", link up, donned, hinge open), so the app can only come back faster:
// - L1a: after a HEALTHY device end (`healthyDeviceEnd`: the session lived `healthyResetAfter`) with HFP up, the
//   recovery waits `healthyEndRecoveryGap` (5 s) instead of 10 s (rule 4 and `hfpRecoveryGap`). One strike (critique
//   CR-2; DIAGNOSIS W1 wedged the display app with a re-create 2.6 s after such an end): a session created on that fast
//   path whose first display start fails, that a DWA fault follows, or that ends before `healthyResetAfter` (not by the
//   app's own stop or a fold; s1025 r3: nor the glasses coming off) turns the fast path off for the rest of the run
//   (`fastRecoveryDisarmed`). HFP down keeps every 10 s rule; the streak back-off (30 / 90 s), the budgets (no
//   HFP-budget refund: CR-3), DWA, flapping, doffed and PAUSED handling are unchanged.
// - L1b: `ConversationFloor` (the mapping AppModel inlined) and `HFPRecoveryFloorWait.floorFreed()`: GlassesSession asks
//   a floor-busy recovery again on the first free moment instead of the next 2 s re-check (free windows last 0.6-2 s).
// Not hardware-verified [HW]: no HFP-up create has ever run sooner than 10.3 s after its end.
//
// s1025 r3 (T1; 25 Oct, boots 7f97f8c2 and 89ce5b9e): both take-offs dropped the link, and the stop classifier checks the
// link before the don, so both ended as `disconnected` with the don reading `doffed` (3.9 s and 0.6 s before each drop).
// Taking the glasses off and putting them back on within a minute then counted as a flap:
// - A take-off drop (`LinkDrop.takeOff`: the don already read doffed at the drop, or the stop that came with it within
//   `cleanReturnEndWithDrop` carried the doff) never counts toward the clean return's one-drop rule (`cleanLinkReturn`),
//   however long the link stayed down: a take-off put back on after more than a minute gets the 3 s settle too, where a
//   drop with the glasses on that long before the return still gets the M2 waits (G1, as before). K5's flap count skips
//   a drop whose don already read doffed; one that only its stop marks still counts there (the safe side).
// - A take-off end (`takenOff`: kind `doffed`, or a stop whose don read doffed; never a display-app fault) is the wearer's
//   act, like a fold: it never trips the CR-2 fast-recovery breaker (as it already never tripped the clean return's),
//   never raises `hfpRecoveryStreak` (a session that lived still resets it), and gives its automatic budget entry back
//   (`refundsBudget`; the HFP recovery budget keeps it, CR-3). A fold does all of this too, whatever the don read (before,
//   a fold whose don read donned raised `hfpRecoveryStreak`). Unlike a fold, a young take-off end still raises the A2 R2
//   streak (`shortEndStreak`, 10 / 20 / 40 s): the wear sensor has read doffed while worn (runN5), and with the refund and
//   K5's skip that back-off is the brake left on a lens the glasses end on such a reading (25 Oct's put-back: a streak of
//   1 still allows 10 s). Every other rule stays: 2b, Talk's doff override, hfpQuiet, the clean return's 5 s down / 2 s
//   pairing / 3 s settle, the minimum gap, DWA, the budgets and every backoff for the other ends. Not hardware-verified
//   [HW].

import Foundation

/// How a device session ended (the stop classification, FIX_PLAN §3.2, plus app-side ends).
enum SessionEndKind: String, Sendable, Equatable, CaseIterable {
    case requested          // the app called stop()
    case folded             // hinge closed
    case disconnected       // link went away with the stop
    case doffed             // glasses were off the face when it stopped (FIX_PLAN §10 item 1)
    case glassesEnded       // an SDK error came with the stop ("Session ended by device")
    case stoppedNoReason    // no reason at all (candidate tap-and-hold; R6 decides)
    case dwaUnavailable     // the dead session was stopped after a DWA fault (§2)
}

/// Why the app wants a session now (FIX_PLAN §1.3, §1.5, §2.2, §10 item 1).
enum CreateTrigger: String, Sendable, Equatable, CaseIterable {
    case connect            // the setup / Developer Connect button (deliberate)
    case manualReconnect    // the phone's Reconnect lens (deliberate)
    case talk               // a cold Talk with no session
    case appForeground      // the app has been active for 2 s or more
    case linkBack           // the glasses' link came back (what a power cycle looks like)
    case conversationPaused // the conversation paused / went to standby / off with no session
    case dwaRecovery        // one fresh session >= 30 s after a DWA fault
    case donned             // the glasses went back on (re-decides a create refused while doffed)
    // Patch A2 X3 (auto-return on wake, PATCH_A2_PLAN §2 R1-R4):
    case deviceReady        // the device turned ready (link connected, hinge not closed, compatible)
    case hingeOpened        // the hinge went closed -> open with no session
    case resumeOnGlasses    // the Lock Screen / Shortcuts "Resume on glasses" (deliberate)
    // Patch M2 K3 (audit C10): the re-ask after an unrequested end while a conversation is live (was
    // logged as `conversationPaused`, which hid it among real pauses).
    case sessionEnded

    /// Deliberate acts skip the automatic budget (rule 6), never the safety rules.
    var isDeliberate: Bool { self == .connect || self == .manualReconnect || self == .resumeOnGlasses }
}

/// Health of the glasses' display app (DWA) as the phone can infer it (FIX_PLAN §2).
enum DWAHealth: Equatable, Sendable {
    case unknown
    case ok
    /// A fault was seen (`dwaUnavailable`, or two display starts without `.started`).
    case unreachable(since: Double)
    /// A fresh session was created after a fault; the next display start decides (FIX_PLAN §2.2
    /// step 2 "pendingVerify": no display is started just to test it).
    case pendingVerify(since: Double)
    /// The recovery session faulted too: power-switch fix (FIX_PLAN §2.5).
    case wedged(since: Double)

    var logName: String {
        switch self {
        case .unknown: return "unknown"
        case .ok: return "ok"
        case .unreachable: return "unreachable"
        case .pendingVerify: return "pending_verify"
        case .wedged: return "wedged"
        }
    }
}

enum SessionCreateDecision: Equatable, Sendable {
    case createNow
    /// Ask again after `seconds` ("min_gap", "hfp_quiet", "dwa_recovery").
    case after(seconds: Double, reason: String)
    /// Lazy: nothing to do until a trigger arrives.
    case waitForTrigger
    /// "blocking_error", "dwa_wedged", "doffed", "hfp_active", "budget_spent".
    case refused(reason: String)

    var logName: String {
        switch self {
        case .createNow: return "create_now"
        case .after: return "after"
        case .waitForTrigger: return "wait_for_trigger"
        case .refused: return "refused"
        }
    }

    var reason: String? {
        switch self {
        case .after(_, let r), .refused(let r): return r
        case .createNow, .waitForTrigger: return nil
        }
    }
}

struct SessionLifecyclePolicy: Equatable, Sendable {
    /// Seconds after any end before the next create. [HW] Meta's floor is 2 s; we wedged at 2.6 s.
    static let minGapAfterEnd: Double = 10
    /// Automatic creates allowed per window; a successful start does NOT reset the count.
    static let autoCreateBudget = 3
    static let autoCreateWindow: Double = 600
    /// No create or stop while HFP is up or within this many seconds of an HFP change. [HW] (R7)
    static let hfpQuiet: Double = 3
    /// Wait this long after a DWA fault before one fresh session. [HW]
    static let dwaRecoveryDelay: Double = 30
    /// A first display start within this window of a create may still find the DWA launching. [HW]
    static let dwaProbeWindow: Double = 20
    /// Patch A2 R2: the gap before an AUTOMATIC create grows 10 -> 20 -> 40 s while sessions keep
    /// ending young (or never start); a session that lived `healthyResetAfter` resets it to 10 s
    /// (the budget is not reset). Deliberate acts and the DWA recovery keep `minGapAfterEnd`. [HW]
    static let backoffGaps: [Double] = [10, 20, 40]
    static let healthyResetAfter: Double = 60
    /// Patch M1 HFP recovery: HFP must have been unchanged this long before a create while it is
    /// up (no create close to an HFP configure / route change). [HW]
    static let hfpSteadyFor: Double = 8
    /// Patch M1: the gap after a device end before an HFP-up recovery create, indexed by
    /// `hfpRecoveryStreak` (recovery sessions that ended young or failed). [HW]
    static let hfpRecoveryGaps: [Double] = [10, 30, 90]
    /// Patch M1: automatic HFP-up creates allowed per `autoCreateWindow` (deliberate acts are not
    /// counted). The general automatic budget (3 per 10 min) applies as well. [HW]
    static let hfpRecoveryBudget = 2
    /// Patch M2 K1/K5: an automatic HFP-up recovery needs the link connected without a drop this long. [HW]
    static let linkSteadyFor: Double = 15
    /// Patch M2 K3: once a budget is spent, one more HFP-up recovery per this interval. [HW]
    static let budgetTrickleInterval: Double = 300
    /// Patch M2 K5: this many link drops inside `flapWindow` is flapping; automatic creates pause for
    /// `flapHold` after the last drop. [HW]
    static let flapDrops = 3
    static let flapWindow: Double = 60
    static let flapHold: Double = 60
    /// End kinds an automatic HFP-up recovery may follow (M1: device end; M2 K1: link drop).
    static let hfpRecoverableEnds: Set<SessionEndKind> = [.glassesEnded, .disconnected]
    /// Patch M3a: the gap a Talk's first create after launch / link back waits after a create that never
    /// started (Meta's floor is 2 s, #231). [HW]
    static let talkFirstCreateGap: Double = 3
    /// s1023 L1a: the gap after a healthy device end with HFP up (`fastRecoveryArmed`). [HW] 2.5x Meta's 2 s floor (#231)
    /// and about 2x the 2.6 s re-create of the only logged wedge (critique CR-2; the design's 3 s was raised to 5 s).
    static let healthyEndRecoveryGap: Double = 5
    /// s1025 quality (G1): a clean link return. 25 Oct (89ce5b9e): the device ended a 61.5 s session with one link drop;
    /// 14.3 s later the glasses came back with their audio (HFP 55 ms before the link) and the HFP-up recovery still
    /// waited HFP steady 8 s and the link steady 15 s, so the lens was back 16.6 s after the glasses. Those waits are
    /// for links that flap around HFP bring-up (M2 K1/K5); a single drop of at least `cleanReturnMinDown`, the only one
    /// in `flapWindow`, that ended the session, with HFP back within `cleanReturnPairWindow` of the link, waits
    /// `cleanReturnSettle` (the 3 s HFP rule) after the later edge instead. One strike (as CR-2) turns it off. [HW]
    /// s1025 r2 (item 5), the trade-off in plain words: after a clean return the flap protection is this 3 s settle (HFP
    /// unchanged through it), where the M2 waits gave about 15 s. A link that drops again 3-15 s after coming back gets
    /// one create into the flap; that session ends young, the breaker turns the clean return off for the run and the M2
    /// waits apply again. The only logged flap (7724108a) dropped again 0.76 s after its return, inside the settle. [HW]
    /// s1025 r3 (T1): a drop that was the glasses coming off is not counted in "the only one in `flapWindow`".
    static let cleanReturnMinDown: Double = 5
    static let cleanReturnPairWindow: Double = 2
    static let cleanReturnEndWithDrop: Double = 1
    static let cleanReturnSettle: Double = hfpQuiet

    /// s1025 r3 (T1): a link drop. A take-off (the wearer took the glasses off) is not a flap.
    struct LinkDrop: Equatable, Sendable {
        let at: Double
        /// The policy's don reading was already doffed at the drop (25 Oct: 3.9 s and 0.6 s before it).
        let doffedAtEdge: Bool
        /// The stop that came with the drop (within `cleanReturnEndWithDrop`) carried the doff. `publish(device:)` handles
        /// the link before the don, so a doff that drops the link in one device event reaches the policy only this way.
        var doffedAtStop = false
        var takeOff: Bool { doffedAtEdge || doffedAtStop }
    }

    private(set) var lastEndAt: Double?
    private(set) var lastEndKind: SessionEndKind?
    /// Automatic creates inside the sliding window (times).
    private(set) var autoCreates: [Double] = []
    private(set) var hfpActive = false
    private(set) var lastHFPChangeAt: Double?
    private(set) var dwa: DWAHealth = .unknown
    /// The one recovery session after a fault was already used (cleared by a link drop + back).
    private(set) var dwaRecoveryUsed = false
    private(set) var doffed = false
    /// Patch M4 wear-fix review: a Talk already went past the current "doffed" reading with a create. One per doff
    /// reading: a create the device then ends young (as it ends a session on a doffed face) must not spend the
    /// automatic budget the auto-return on don needs. Cleared by a don, a new doff, or an override session that lived.
    private(set) var doffOverrideUsed = false
    private(set) var linkConnected = true
    /// The last time the link went disconnected -> connected (power cycle evidence).
    private(set) var lastLinkBackAt: Double?
    /// A real disconnected -> connected transition cleared a down DWA (unreachable,
    /// pendingVerify or wedged): the next `.linkBack` create is exempt from the automatic budget
    /// (rule 6), once. Without it a wedge (2 counted creates) plus one more automatic create
    /// spends the budget and the promised automatic resume after a power cycle is refused
    /// (review fix; FIX_PLAN §2.2 step 4).
    private(set) var linkBackRecoveryArmed = false
    private(set) var lastStartAt: Double?
    /// Patch A2 R2: consecutive ends of sessions that lived < `healthyResetAfter` (or never
    /// started). Drives `automaticGap`.
    private(set) var shortEndStreak = 0
    /// The running session's start (nil between an end and the next start).
    private(set) var currentStartAt: Double?
    /// Thermal / battery / update-required: no automatic create until it clears.
    var blockingError: String?
    /// Patch M1: automatic creates made while HFP was up (times; the recovery budget).
    private(set) var hfpRecoveryCreates: [Double] = []
    /// Patch M1: consecutive HFP-up recovery sessions that ended young (< `healthyResetAfter`) or
    /// never started. Drives `hfpRecoveryGap`; a healthy recovery session resets it.
    private(set) var hfpRecoveryStreak = 0
    /// Patch M1: the current (or starting) session was created while HFP was up.
    private(set) var currentCreatedWithHFP = false
    /// Patch M2 K5: recent link drops and the end of the flapping hold. s1025 r3 (T1): each drop says whether it was the
    /// glasses coming off.
    private(set) var drops: [LinkDrop] = []
    private(set) var flappingUntil: Double?
    /// Patch M2 K5: the recent drops' times.
    var linkDrops: [Double] { drops.map(\.at) }
    /// Patch M2 K5, s1025 r3 (T1): the recent drops K5 counts toward `flapDrops`: not those whose don already read doffed
    /// at the drop (`dat_flapping` logs these and the take-offs apart).
    var flapCountedDrops: Int { drops.filter { !$0.doffedAtEdge }.count }
    /// Patch M3: a create was counted and its session has not started or ended yet.
    private(set) var createPending = false
    /// Patch M3: the last end was a create that never reached `.started` (start failed / timed out).
    private(set) var lastEndNeverStarted = false
    /// Patch M3b: a create made while HFP was up ended without starting: no HFP-up create until HFP drops (or a
    /// session starts). Keeps M1's "a failed recovery create waits for HFP to drop" for the new path too.
    private(set) var lastCreateFailedWithHFP = false
    /// Patch M3b: a conversation is live (GlassesSession tells the policy at its start and end).
    private(set) var conversationActive = false
    /// Patch M3b: a session was up at some point during the current conversation.
    private(set) var lensUpThisConversation = false
    /// F2-1a: the `autoCreates` entry the current (or starting) session spent (nil = not counted).
    private(set) var currentCountedCreateAt: Double?
    /// F2-1a: automatic creates refunded so far (Diagnostics / logs).
    private(set) var budgetRefunds = 0
    /// s1023 L1a: how long the session that ended last had been started (nil: it never started).
    private(set) var lastEndedLifetime: Double?
    /// s1023 CR-2: the current (or starting) session was created while the fast path was armed.
    private(set) var currentFastRecovery = false
    /// s1023 CR-2: the current session's first finished display start was seen (only that one counts).
    private(set) var currentFirstDisplayStartSeen = false
    /// s1023 CR-2: the one-strike breaker tripped; the fast gap stays off for the rest of the run.
    private(set) var fastRecoveryDisarmed = false
    /// Why it tripped ("display_start_failed", "dwa_unreachable", "ended_young"); GlassesSession logs it once.
    private(set) var fastRecoveryDisarmedWhy: String?
    /// s1025 quality (G1): the current (or starting) session was created on a clean link return.
    private(set) var currentCleanReturn = false
    /// s1025 quality (G1): the clean return's one-strike breaker tripped; the M2 waits apply for the rest of the run.
    private(set) var cleanReturnDisarmed = false
    private(set) var cleanReturnDisarmedWhy: String?

    init() {}

    // MARK: Inputs

    mutating func sessionEnded(_ kind: SessionEndKind, now: Double, doffedAtStop: Bool = false) {
        // s1025 r2 (item 5): "the glasses coming off" is also a stop whose don read `doffed` at the stop, whatever the
        // classification says: the classifier checks the link before the don, so a doff that drops the link is
        // `disconnected` (89ce5b9e 11:59:08, 4 s after the clean return). s1025 r3 (T1): the wearer's act, like a fold,
        // for the breakers, the HFP recovery's streak and the budget refund (not for the A2 R2 streak, below).
        let takenOff = Self.takenOff(kind: kind, doffedAtStop: doffedAtStop)
        // s1025 r3 (T1): the drop this stop came with was the glasses coming off.
        if takenOff, let i = drops.indices.last, now - drops[i].at <= Self.cleanReturnEndWithDrop {
            drops[i].doffedAtStop = true
        }
        // s1023 L1a: the next decision's fast gap looks at how long this session lived. CR-2: a fast-recovery session
        // that ended young (or never started) turns the fast path off, unless the app stopped it, the wearer folded or
        // (s1025 r3) took the glasses off.
        lastEndedLifetime = currentStartAt.map { now - $0 }
        if currentFastRecovery, kind != .requested, kind != .folded, !takenOff,
           (lastEndedLifetime ?? 0) < Self.healthyResetAfter {
            disarmFastRecovery("ended_young")
        }
        currentFastRecovery = false
        // s1025 quality (G1): a clean-return session that ended young (not the app, a fold or the glasses coming off).
        if currentCleanReturn, kind != .requested, kind != .folded, !takenOff,
           (lastEndedLifetime ?? 0) < Self.healthyResetAfter {
            disarmCleanReturn("ended_young")
        }
        currentCleanReturn = false
        // Patch M3: a counted create that ends before `.started` is a failed create; one made with HFP up blocks
        // further HFP-up creates until HFP drops.
        let neverStarted = createPending && currentStartAt == nil
        lastEndNeverStarted = neverStarted && kind != .requested
        if neverStarted, currentCreatedWithHFP, kind != .requested { lastCreateFailedWithHFP = true }
        createPending = false
        // Patch M1: a recovery session made with HFP up that ended young (or never started) backs
        // the next HFP-up recovery off; one that lived resets it. s1025 r3 (T1): the glasses coming off leaves it as it
        // was (89ce5b9e 11:59:08 raised it to 1: the next HFP-up recovery would wait 30 s after that end), and so does a
        // fold, whatever the don read (a fold whose don read donned raised it before).
        if currentCreatedWithHFP {
            if let started = currentStartAt, now - started >= Self.healthyResetAfter {
                hfpRecoveryStreak = 0
            } else if kind != .requested, kind != .folded, !takenOff {
                hfpRecoveryStreak += 1
            }
            currentCreatedWithHFP = false
        } else if let started = currentStartAt, now - started >= Self.healthyResetAfter {
            hfpRecoveryStreak = 0   // any session that lived shows the glasses healthy again
        }
        // Patch M4 wear-fix review: an override session that lived shows the device keeps sessions on this
        // "doffed" reading (the sensor is wrong), so the next Talk may override again.
        if doffOverrideUsed, let started = currentStartAt, now - started >= Self.doffOverrideProvenAfter {
            doffOverrideUsed = false
        }
        lastEndAt = now
        lastEndKind = kind
        // F2-1a: refund the budget entry of a session that lived, or that the wearer ended by folding / taking the
        // glasses off (s1025 r3: a stop whose don read doffed too). Only the entry this session spent, once.
        if let counted = currentCountedCreateAt {
            let lived = currentStartAt.map { now - $0 >= Self.healthyResetAfter } ?? false
            if Self.refundsBudget(kind: kind, lived: lived, doffedAtStop: doffedAtStop),
               let i = autoCreates.firstIndex(of: counted) {   // s1025 r3: a display-app fault keeps its entry
                autoCreates.remove(at: i)
                budgetRefunds += 1
            }
            currentCountedCreateAt = nil
        }
        // Patch A2 R2 backoff: a requested stop or a healthy session resets; a young end raises. F2-1a: a fold is
        // the wearer's act and leaves the streak as it was. s1025 r3 (T1): a young take-off end still raises it, unlike
        // a fold: the wear sensor has read doffed while worn (runN5), and with the refund and K5 skipping a drop whose
        // don read doffed, this back-off is the brake left on a lens the glasses end on such a reading.
        if kind == .requested {
            shortEndStreak = 0
        } else if let started = currentStartAt, now - started >= Self.healthyResetAfter {
            shortEndStreak = 0
        } else if kind != .folded {
            shortEndStreak += 1
        }
        currentStartAt = nil
    }

    /// F2-1a: an end that gives the automatic budget its entry back. s1025 r3 (T1): a stop whose don read doffed
    /// (`doffedAtStop`) is the glasses coming off too, whatever the classification (`takenOff`).
    static func refundsBudget(kind: SessionEndKind, lived: Bool, doffedAtStop: Bool = false) -> Bool {
        lived || kind == .folded || takenOff(kind: kind, doffedAtStop: doffedAtStop)
    }

    /// s1025 r3 (T1): the glasses came off: kind `doffed`, or a stop whose don read doffed whatever the classification
    /// (the classifier checks the link before the don). Never a display-app fault: a dead session the device stops while
    /// the don reads doffed is still a fault (GlassesSession passes `dwaUnavailable` with that don), as before r3.
    static func takenOff(kind: SessionEndKind, doffedAtStop: Bool) -> Bool {
        kind != .dwaUnavailable && (kind == .doffed || doffedAtStop)
    }

    /// F2-1b: triggers that never spend nor meet the automatic budget (rule 6): deliberate acts and the wearer's
    /// own Talk / pinch.
    static func exemptFromBudget(_ trigger: CreateTrigger) -> Bool { trigger.isDeliberate || trigger == .talk }

    mutating func sessionStarted(now: Double) {
        lastStartAt = now
        currentStartAt = now
        createPending = false
        lastCreateFailedWithHFP = false
        if conversationActive { lensUpThisConversation = true }
    }

    /// Patch M3b: a conversation began. A session already running counts as the lens being up.
    mutating func conversationBegan() {
        guard !conversationActive else { return }
        conversationActive = true
        lensUpThisConversation = currentStartAt != nil
    }

    /// Patch M3b: the conversation ended (OFF / ENDED).
    mutating func conversationFinished() {
        conversationActive = false
        lensUpThisConversation = false
    }

    /// Patch M3b: a conversation is live and no session has been up during it.
    var lensNeverUpThisConversation: Bool { conversationActive && !lensUpThisConversation && currentStartAt == nil }

    /// Patch M3a: no session reached `.started` since launch or since the link last came back.
    var noSessionSinceLinkBack: Bool {
        guard let started = lastStartAt else { return true }
        guard let back = lastLinkBackAt else { return false }
        return started < back
    }

    /// Patch M3a: this Talk is the first create after launch / link back, following a create that never started.
    func talkFirstCreate(_ trigger: CreateTrigger) -> Bool {
        trigger == .talk && !hfpActive && lastEndNeverStarted && noSessionSinceLinkBack && currentStartAt == nil
    }

    /// s1023 L1a: the glasses ended a session that lived `healthyResetAfter` (not the wearer, the link, the app, a
    /// failed create or a DWA fault).
    var healthyDeviceEnd: Bool { lastEndKind == .glassesEnded && (lastEndedLifetime ?? 0) >= Self.healthyResetAfter }

    /// s1023 L1a: the fast gap applies now: HFP up after a healthy device end, and the breaker has not tripped.
    var fastRecoveryArmed: Bool { hfpActive && healthyDeviceEnd && !fastRecoveryDisarmed }

    /// s1023 CR-2: a finished display start in the current session. A failed FIRST start of a fast-recovery session
    /// turns the fast path off. Returns the reason when this call tripped the breaker.
    @discardableResult
    mutating func displayStartFinished(ok: Bool) -> String? {
        guard !currentFirstDisplayStartSeen else { return nil }
        currentFirstDisplayStartSeen = true
        guard !ok else { return nil }
        // s1025 quality (G1): the clean return's breaker too.
        let clean = currentCleanReturn ? disarmCleanReturn("display_start_failed") : nil
        let fast = currentFastRecovery ? disarmFastRecovery("display_start_failed") : nil
        return fast ?? clean
    }

    /// Patch A2 R2: the gap an automatic create waits after the last end (10, 20 or 40 s).
    var automaticGap: Double {
        let i = min(max(shortEndStreak - 1, 0), Self.backoffGaps.count - 1)
        return max(Self.minGapAfterEnd, Self.backoffGaps[i])
    }

    /// The gap this trigger waits after the last end: deliberate acts and the one DWA recovery
    /// keep Meta's floor plus margin (10 s); automatic triggers back off.
    func gapAfterEnd(for trigger: CreateTrigger) -> Double {
        (trigger.isDeliberate || trigger == .dwaRecovery || trigger == .talk) ? Self.minGapAfterEnd : automaticGap
    }

    mutating func hfpChanged(active: Bool, now: Double) {
        guard active != hfpActive else { return }
        hfpActive = active
        lastHFPChangeAt = now
        if !active { lastCreateFailedWithHFP = false }
    }

    mutating func donChanged(doffed newValue: Bool) {
        if newValue != doffed { doffOverrideUsed = false }
        doffed = newValue
    }

    /// `healthy == false`: `dwaUnavailable` or an unresponsive display. `true`: a display start
    /// reached `.started`.
    mutating func dwaReported(_ healthy: Bool, now: Double) {
        if healthy {
            dwa = .ok
            dwaRecoveryUsed = false
            return
        }
        // s1023 CR-2: a DWA fault in a fast-recovery session turns the fast path off.
        if currentFastRecovery { disarmFastRecovery("dwa_unreachable") }
        if currentCleanReturn { disarmCleanReturn("dwa_unreachable") }
        switch dwa {
        case .wedged:
            break
        case .pendingVerify:
            dwa = .wedged(since: now)
        case .unreachable:
            // A second fault before any recovery session: still unreachable (keep the first time).
            if dwaRecoveryUsed { dwa = .wedged(since: now) }
        case .unknown, .ok:
            dwa = dwaRecoveryUsed ? .wedged(since: now) : .unreachable(since: now)
        }
    }

    /// Link changes of the session's device. disconnected -> connected re-arms a wedged DWA: a
    /// power cycle shows up as the link dropping and coming back (FIX_PLAN §2.2 step 4).
    /// Patch M2 K5: a connected -> disconnected edge counts as a drop; returns true when this drop
    /// STARTED a flapping hold (GlassesSession logs `dat_flapping` once per hold).
    @discardableResult
    mutating func linkChanged(connected: Bool, now: Double) -> Bool {
        let wasConnected = linkConnected
        linkConnected = connected
        if !connected, wasConnected {
            drops.removeAll { now - $0.at >= Self.flapWindow }
            drops.append(LinkDrop(at: now, doffedAtEdge: doffed))
            // s1025 r3 (T1): a drop whose don already read doffed is the glasses coming off, not a flap. A drop that only
            // its stop marks still counts here (the safe side).
            guard flapCountedDrops >= Self.flapDrops else { return false }
            let started = !isFlapping(now: now)
            flappingUntil = now + Self.flapHold
            return started
        }
        guard connected, !wasConnected else { return false }
        lastLinkBackAt = now
        switch dwa {
        case .unreachable, .wedged, .pendingVerify:
            dwa = .unknown
            dwaRecoveryUsed = false
            linkBackRecoveryArmed = true
        case .unknown, .ok:
            break
        }
        return false
    }

    /// Patch M2 K5: the link is flapping (automatic creates are paused until `flappingUntil`).
    func isFlapping(now: Double) -> Bool { flappingUntil.map { now < $0 } ?? false }

    /// Patch M2 K5: seconds until the flapping hold ends (nil when not flapping).
    func flapHoldRemaining(now: Double) -> Double? {
        guard let until = flappingUntil, now < until else { return nil }
        return until - now
    }

    /// Patch M2 K1: how long the link has been connected without a drop (nil while it is down;
    /// `.infinity` when it never came back during this run, i.e. it was up from the start).
    func linkSteadySeconds(now: Double) -> Double? {
        guard linkConnected else { return nil }
        return lastLinkBackAt.map { now - $0 } ?? .infinity
    }

    /// Records a create that reached the glasses (`createSession` succeeded). Counts toward the
    /// budget unless deliberate or the one budget-exempt link-back recovery.
    mutating func noteCreate(_ trigger: CreateTrigger, now: Double) {
        prune(now: now)
        createPending = true
        if doffed, Self.overridesDoffed(trigger) { doffOverrideUsed = true }
        currentCountedCreateAt = nil
        if trigger == .linkBack, linkBackRecoveryArmed {
            linkBackRecoveryArmed = false
        } else if !Self.exemptFromBudget(trigger) {
            autoCreates.append(now)
            currentCountedCreateAt = now
        }
        if trigger == .dwaRecovery { dwaRecoveryUsed = true }
        // s1023 CR-2: a create while the fast path is armed is watched by the one-strike breaker (deliberate ones too:
        // the same shape on the glasses).
        currentFastRecovery = fastRecoveryArmed
        currentCleanReturn = cleanLinkReturn
        currentFirstDisplayStartSeen = false
        // Patch M1: a create with HFP up is an HFP recovery (counted unless deliberate).
        currentCreatedWithHFP = hfpActive
        if hfpActive, !trigger.isDeliberate { hfpRecoveryCreates.append(now) }
        // A fresh session after a fault is not proven healthy until its first display start
        // (§2.2 step 2): one start may try, and its outcome decides.
        switch dwa {
        case .unreachable:
            dwa = .pendingVerify(since: now)
        case .wedged where trigger == .manualReconnect || trigger == .linkBack:
            dwa = .pendingVerify(since: now)
        default:
            break
        }
    }

    // MARK: Decisions

    /// Patch M4 wear fix: a wearer Talk or pinch (both arrive as `.talk`) creates even while the sensor says
    /// doffed. Automatic triggers, Reconnect lens and Resume on glasses still wait for the glasses to be on.
    static func overridesDoffed(_ trigger: CreateTrigger) -> Bool { trigger == .talk }

    /// Patch M4 wear-fix review: an override session that lived this long proves the device keeps sessions on the
    /// current "doffed" reading (the device ended a really-doffed one after 3.9 s). [HW]
    static let doffOverrideProvenAfter: Double = 10

    /// Patch M4 wear-fix review: this trigger goes past the current "doffed" reading now (one override create per
    /// doff reading unless an override session lived).
    func overridesDoffedNow(_ trigger: CreateTrigger) -> Bool { Self.overridesDoffed(trigger) && !doffOverrideUsed }

    /// The decision rules (FIX_PLAN §1.2 rules 1-7, plus rule 2b for doffed).
    func decide(_ trigger: CreateTrigger, conversationLive: Bool, now: Double) -> SessionCreateDecision {
        // 1. Thermal, battery, update required.
        if blockingError != nil { return .refused(reason: "blocking_error") }
        // 2. A wedged DWA: only a deliberate reconnect or the link coming back may try again.
        if case .wedged = dwa, trigger != .manualReconnect, trigger != .linkBack {
            return .refused(reason: "dwa_wedged")
        }
        // 2b. Never create while the glasses are off the face (the device ended one after 3.9 s). Patch M4 wear
        //     fix: the wear sensor reports doffed while worn (runN5), so the wearer's own Talk / pinch (`.talk`)
        //     overrides it; every later rule (flapping, HFP, gaps, DWA, budget, backoff) still applies.
        //     Review: once per doff reading (`doffOverrideUsed`), so Talks on glasses that are really off never spend
        //     the automatic budget the auto-return on don needs.
        if doffed, !overridesDoffedNow(trigger) { return .refused(reason: "doffed") }
        // 2c. Patch M2 K5: the link is flapping: no automatic create (nor Talk's) until the hold ends.
        if !trigger.isDeliberate, isFlapping(now: now) { return .refused(reason: "flapping") }
        // 3. HFP up, or changed less than `hfpQuiet` ago. Patch M1: while HFP is up, only the
        //    narrow HFP recovery may continue to rules 4-7 (`hfpRecoveryDecision`).
        if hfpActive {
            guard let recovery = hfpRecoveryDecision(trigger, conversationLive: conversationLive, now: now) else {
                return .refused(reason: "hfp_active")
            }
            if recovery != .createNow { return recovery }
        } else if let changed = lastHFPChangeAt, now - changed < Self.hfpQuiet {
            return .after(seconds: Self.hfpQuiet - (now - changed), reason: "hfp_quiet")
        }
        // 4. At least `minGapAfterEnd` since the last end. Patch M3a: a Talk's first create after launch / link
        //    back, after a create that never started, waits only `talkFirstCreateGap`. s1023 L1a: HFP up after a
        //    healthy device end, `healthyEndRecoveryGap` (rule 3 already required HFP steady 8 s and the link 15 s).
        if let end = lastEndAt {
            let gap = talkFirstCreate(trigger) ? Self.talkFirstCreateGap
                : (fastRecoveryArmed ? Self.healthyEndRecoveryGap : Self.minGapAfterEnd)
            if now - end < gap { return .after(seconds: gap - (now - end), reason: "min_gap") }
        }
        // 5. A fresh fault: wait out the recovery delay (deliberate acts too: the DWA needs time).
        if case .unreachable(let since) = dwa, now - since < Self.dwaRecoveryDelay {
            return .after(seconds: Self.dwaRecoveryDelay - (now - since), reason: "dwa_recovery")
        }
        // 6. The automatic budget. Exempt: the first `.linkBack` after a link drop that cleared
        //    a down DWA (the power-cycle recovery the phone promises).
        let linkBackRecovery = trigger == .linkBack && linkBackRecoveryArmed
        // Patch M2 K3: past rule 3 with HFP up means the HFP recovery: it trickles (one per 5 min).
        let hfpTrickle = hfpActive && trickleAllowed(now: now)
        if !Self.exemptFromBudget(trigger), !linkBackRecovery, !hfpTrickle, budgetUsed(now: now) >= Self.autoCreateBudget {
            return .refused(reason: "budget_spent")
        }
        // 7. Patch A2 R2: automatic creates back off 20 / 40 s while sessions keep ending young
        //    (the power-cycle link-back recovery is exempt, like rule 6).
        if !linkBackRecovery, let end = lastEndAt {
            let gap = gapAfterEnd(for: trigger)
            if gap > Self.minGapAfterEnd, now - end < gap {
                return .after(seconds: gap - (now - end), reason: "backoff")
            }
        }
        return .createNow
    }

    /// A non-trigger moment (a session ended, nothing asked): always lazy.
    func decideWithoutTrigger() -> SessionCreateDecision { .waitForTrigger }

    /// Patch M1: the HFP recovery (rule 3's one exception). nil = not eligible (the caller
    /// refuses `hfp_active` and waits for HFP to drop, as before).
    /// - Deliberate (Patch M2 K1): Reconnect lens / Resume on glasses after ANY end kind (or none):
    ///   `.after(hfp_steady)` until HFP has been unchanged for `hfpSteadyFor`, then `.createNow`
    ///   (rules 4-7 follow: min gap, DWA delay).
    /// - Automatic: only while a conversation is live, the last end was a device end or a link drop
    ///   (`hfpRecoverableEnds`; not a fold, doff, tap-and-hold candidate, failed create or DWA fault), or
    ///   (Patch M3b) the lens has not been up in this conversation (`hfpRecoveryEligibleEnd`), and the display
    ///   app is not known to be down. Then:
    ///   - `hfp_recovery_spent` (refused) when the recovery budget is used up and the last automatic
    ///     create is younger than `budgetTrickleInterval` (Patch M2 K3);
    ///   - `.after(hfp_steady)` until HFP has been unchanged for `hfpSteadyFor`;
    ///   - `.after(link_steady)` until the link has been up without a drop for `linkSteadyFor` (M2);
    ///   - `.after(hfp_recovery_gap)` until the backed-off gap after the end has passed;
    ///   - `.createNow`: the caller continues with rules 4-7 (min gap, DWA, budget, backoff).
    func hfpRecoveryDecision(_ trigger: CreateTrigger, conversationLive: Bool, now: Double) -> SessionCreateDecision? {
        guard hfpActive else { return nil }
        if trigger.isDeliberate {
            if let changed = lastHFPChangeAt, now - changed < Self.hfpSteadyFor {
                return .after(seconds: Self.hfpSteadyFor - (now - changed), reason: "hfp_steady")
            }
            return .createNow
        }
        guard conversationLive, linkConnected, hfpRecoveryEligibleEnd else { return nil }
        switch dwa {
        case .unknown, .ok: break
        case .unreachable, .pendingVerify, .wedged: return nil
        }
        if hfpRecoveriesUsed(now: now) >= Self.hfpRecoveryBudget, !trickleAllowed(now: now) {
            return .refused(reason: "hfp_recovery_spent")
        }
        if cleanLinkReturn, let back = lastLinkBackAt {
            // s1025 quality (G1): the glasses came back with their audio after one clean drop: the 3 s HFP rule from the
            // later edge, not the 8 s + 15 s made for flapping links.
            let settledAt = max(back, lastHFPChangeAt ?? back) + Self.cleanReturnSettle
            if now < settledAt { return .after(seconds: settledAt - now, reason: "clean_return_settle") }
        } else {
            if let changed = lastHFPChangeAt, now - changed < Self.hfpSteadyFor {
                return .after(seconds: Self.hfpSteadyFor - (now - changed), reason: "hfp_steady")
            }
            if let steady = linkSteadySeconds(now: now), steady < Self.linkSteadyFor {
                return .after(seconds: Self.linkSteadyFor - steady, reason: "link_steady")
            }
        }
        if let end = lastEndAt, now - end < hfpRecoveryGap {
            return .after(seconds: hfpRecoveryGap - (now - end), reason: "hfp_recovery_gap")
        }
        return .createNow
    }

    /// The last end allows an automatic HFP-up recovery: a device end or a link drop (M1, M2 K1), or (Patch M3b)
    /// a lens that has not been up in this conversation after a failed / never-started create, a no-reason
    /// stop, or no end at all. Never after a create that failed while HFP was up.
    var hfpRecoveryEligibleEnd: Bool {
        if let kind = lastEndKind, Self.hfpRecoverableEnds.contains(kind), lastEndAt != nil { return true }
        guard lensNeverUpThisConversation, !lastCreateFailedWithHFP else { return false }
        return lastEndKind == nil || lastEndKind == .stoppedNoReason
    }

    /// s1025 quality (G1): HFP is up after one clean drop that ended the session: the link was down at least
    /// `cleanReturnMinDown`, it is the only drop in `flapWindow`, and HFP came back within `cleanReturnPairWindow` of the
    /// link (the glasses' own Bluetooth return). Off once its breaker tripped.
    /// s1025 r3 (T1): a take-off drop never counts toward the one-drop rule. When the glasses coming off ended the session,
    /// at most one other drop may be in `flapWindow` (25 Oct: the clean return's own drop, 33.7 s before), however long
    /// the link stayed down; a drop with the glasses on that ended it must still be the only counted one, as before (so it
    /// must be inside the minute before the return).
    var cleanLinkReturn: Bool {
        guard !cleanReturnDisarmed, hfpActive, linkConnected, lastEndKind == .disconnected, let end = lastEndAt,
              let back = lastLinkBackAt, let drop = drops.last, back > drop.at, let hfpAt = lastHFPChangeAt else {
            return false
        }
        let counted = drops.filter { back - $0.at < Self.flapWindow && !$0.takeOff }.count
        return abs(end - drop.at) <= Self.cleanReturnEndWithDrop
            && back - drop.at >= Self.cleanReturnMinDown
            && (drop.takeOff ? counted <= 1 : counted == 1)
            && abs(hfpAt - back) <= Self.cleanReturnPairWindow
    }

    /// s1025 quality (G1): the lens cause when HFP comes up with no lens session. While the link is still down (HFP
    /// came back 55 ms before it on 25 Oct) there is none yet: the link's own edge decides, so the phone never says
    /// "Lens paused after several drops" after one drop.
    static func hfpUpCause(linkConnected: Bool, decision: SessionCreateDecision?) -> LensLossCause? {
        guard linkConnected else { return nil }
        switch decision {
        case .createNow?, .after?: return .waitingForPause
        case .refused?, .waitForTrigger?, nil: return .reconnectPaused
        }
    }

    /// Patch M2 K3: no automatic create (counted in either budget) for `budgetTrickleInterval`.
    func trickleAllowed(now: Double) -> Bool {
        guard let last = (autoCreates + hfpRecoveryCreates).max() else { return true }
        return now - last >= Self.budgetTrickleInterval
    }

    /// Patch M2 K3: when the next trickled HFP recovery is allowed (nil when it already is).
    func trickleFreesAt(now: Double) -> Double? {
        guard let last = (autoCreates + hfpRecoveryCreates).max(), now - last < Self.budgetTrickleInterval else { return nil }
        return last + Self.budgetTrickleInterval
    }

    /// Patch M1: the gap an automatic HFP-up recovery waits after the last end (10, 30 or 90 s). s1023 L1a: 5 s after a
    /// healthy device end while the fast path is armed (a lived session always leaves the streak at 0).
    var hfpRecoveryGap: Double {
        if fastRecoveryArmed { return Self.healthyEndRecoveryGap }
        return Self.hfpRecoveryGaps[min(hfpRecoveryStreak, Self.hfpRecoveryGaps.count - 1)]
    }

    /// Patch M1: automatic HFP-up creates inside the window ending at `now`.
    func hfpRecoveriesUsed(now: Double) -> Int {
        hfpRecoveryCreates.filter { now - $0 < Self.autoCreateWindow }.count
    }

    /// A session may be stopped only with HFP quiet (the same rule 3 as creates).
    func mayStopSession(now: Double) -> Bool {
        if hfpActive { return false }
        if let changed = lastHFPChangeAt, now - changed < Self.hfpQuiet { return false }
        return true
    }

    /// Seconds until `mayStopSession` becomes true while HFP is down (nil while HFP is up).
    func stopQuietRemaining(now: Double) -> Double? {
        guard !hfpActive else { return nil }
        guard let changed = lastHFPChangeAt else { return 0 }
        return max(0, Self.hfpQuiet - (now - changed))
    }

    /// Automatic creates inside the window ending at `now`.
    func budgetUsed(now: Double) -> Int {
        autoCreates.filter { now - $0 < Self.autoCreateWindow }.count
    }

    /// When the oldest counted automatic create leaves the window (nil when the budget is free).
    func budgetFreesAt(now: Double) -> Double? {
        let inWindow = autoCreates.filter { now - $0 < Self.autoCreateWindow }
        guard inWindow.count >= Self.autoCreateBudget, let oldest = inWindow.min() else { return nil }
        return oldest + Self.autoCreateWindow
    }

    /// The display may be started (FIX_PLAN §2.4): not while the DWA is known to be down. A fresh
    /// session after a fault may try once (pendingVerify): that start decides.
    var displayStartAllowed: Bool { LensSendPolicy.displayStartAllowed(dwa: dwa) }

    /// The DWA is unreachable or wedged (no display calls; the phone shows the cause).
    var dwaIsDown: Bool {
        switch dwa {
        case .unreachable, .wedged: return true
        case .unknown, .ok, .pendingVerify: return false
        }
    }

    /// Patch M2 review: the DWA is wedged (only the phone's Reconnect may push through, see DeliberateReconnectGuard).
    var dwaIsWedged: Bool { if case .wedged = dwa { return true }; return false }

    /// The phone's loss cause for the current DWA state (nil when the DWA is not the problem).
    var dwaLossCause: LensLossCause? {
        switch dwa {
        case .unreachable, .pendingVerify: return .glassesAppNotResponding
        case .wedged: return .glassesAppStuck
        case .unknown, .ok: return nil
        }
    }

    /// Developer Diagnostics "Next create" line (FIX_PLAN §6): plain words, no codes.
    func nextCreateText(conversationLive: Bool, now: Double, clock: (Double) -> String) -> String {
        switch decide(.talk, conversationLive: conversationLive, now: now) {
        case .createNow:
            // F2-1b: a Talk is never refused by the budget, so say when automatic creates are held by it.
            if budgetUsed(now: now) >= Self.autoCreateBudget {
                let frees = budgetFreesAt(now: now).map { ", frees at \(clock($0))" } ?? ""
                return "lazy: next Talk (automatic budget \(budgetUsed(now: now))/\(Self.autoCreateBudget)\(frees))"
            }
            return "lazy: next Talk or foreground"
        case .waitForTrigger: return "lazy: next Talk"
        case .after(let s, let reason):
            switch reason {
            case "hfp_quiet": return "in \(Int(s.rounded(.up))) s (audio settling)"
            case "min_gap": return "in \(Int(s.rounded(.up))) s (min gap)"
            case "backoff": return "in \(Int(s.rounded(.up))) s (backing off)"
            case "dwa_recovery": return "in \(Int(s.rounded(.up))) s (display app recovery)"
            case "hfp_steady": return "in \(Int(s.rounded(.up))) s (audio settling)"
            case "hfp_recovery_gap": return "in \(Int(s.rounded(.up))) s (lens coming back)"
            case "link_steady": return "in \(Int(s.rounded(.up))) s (lens coming back)"
            case "clean_return_settle": return "in \(Int(s.rounded(.up))) s (lens coming back)"
            default: return "in \(Int(s.rounded(.up))) s"
            }
        case .refused(let reason):
            switch reason {
            case "hfp_active": return "waiting: glasses audio up"
            case "hfp_recovery_spent":
                let frees = trickleFreesAt(now: now).map { ", next try \(clock($0))" } ?? ""
                return "waiting: lens retries used\(frees)"
            case "flapping": return "waiting: glasses Bluetooth unstable"
            case "doffed": return "waiting: glasses off"
            case "dwa_wedged": return "stuck: power-cycle the glasses or Reconnect lens"
            case "blocking_error": return "blocked: \(blockingError ?? "glasses error")"
            case "budget_spent":
                let frees = budgetFreesAt(now: now).map { " frees at \(clock($0))" } ?? ""
                return "budget \(budgetUsed(now: now))/\(Self.autoCreateBudget),\(frees)"
            default: return "refused: \(reason)"
            }
        }
    }

    // MARK: Helpers

    private mutating func prune(now: Double) {
        autoCreates.removeAll { now - $0 >= Self.autoCreateWindow }
        hfpRecoveryCreates.removeAll { now - $0 >= Self.autoCreateWindow }
    }

    /// s1023 CR-2: trips the one-strike breaker (once). Returns the reason when this call tripped it.
    @discardableResult
    private mutating func disarmFastRecovery(_ why: String) -> String? {
        guard !fastRecoveryDisarmed else { return nil }
        fastRecoveryDisarmed = true
        fastRecoveryDisarmedWhy = why
        return why
    }

    @discardableResult
    private mutating func disarmCleanReturn(_ why: String) -> String? {
        guard !cleanReturnDisarmed else { return nil }
        cleanReturnDisarmed = true
        cleanReturnDisarmedWhy = why
        return why
    }
}

extension SessionLifecyclePolicy {
    /// What AudioRoute reports as "HFP up" to this policy (review fix). An HFP configure (C1 / C5)
    /// counts as up from just before `setActive(true)` until it ends (`transitioning`), so no
    /// create runs while HFP is coming up; a configure that fails flips it back down, which
    /// starts the `hfpQuiet` rule from that moment.
    static func hfpReportedActive(sessionActive: Bool, routeHasHFP: Bool, transitioning: Bool) -> Bool {
        transitioning || (sessionActive && routeHasHFP)
    }
}

/// The warm-up ping's throttle (FIX_PLAN §5.3): `GET /api/health` at most once per 4 min, only
/// when paired. Fire-and-forget; it wakes a scaled-to-zero server before the first Talk.
struct WarmUpThrottle: Equatable, Sendable {
    static let minInterval: Double = 240
    private(set) var lastPingAt: Double?

    init() {}

    func shouldPing(paired: Bool, now: Double) -> Bool {
        guard paired else { return false }
        guard let last = lastPingAt else { return true }
        return now - last >= Self.minInterval
    }

    /// Records a ping when allowed; returns whether the caller should send it.
    mutating func take(paired: Bool, now: Double) -> Bool {
        guard shouldPing(paired: paired, now: now) else { return false }
        lastPingAt = now
        return true
    }
}

/// Phone words for a Reconnect lens that did not reconnect (FIX_PLAN §2.5; plain words, no codes).
enum LensReconnectCopy {
    static func refusal(_ reason: String) -> String {
        switch reason {
        // Patch M2 K4 (audit C5): pausing almost never releases the glasses audio, so the copy never
        // says "pause". A deliberate Reconnect is allowed with the audio up once it is steady (K1).
        case "hfp_active", "hfp_recovery_spent":
            return "The glasses audio is busy. Try Reconnect lens again in a few seconds, or end the conversation."
        case "flapping": return "Glasses Bluetooth is unstable. Fold and unfold them, then try again."
        case "hfp_quiet", "min_gap", "backoff", "hfp_steady", "hfp_recovery_gap", "link_steady", "clean_return_settle":
            return "Just a moment. Tap Reconnect lens again in a few seconds."
        case "dwa_recovery": return "The glasses display is restarting. Try again in half a minute."
        case "doffed": return "Put the glasses on, then tap Reconnect lens."
        case "blocking_error": return "The glasses need attention first (too warm, battery or an update)."
        case "not_registered": return "Allow Aster in Meta AI first."
        case "no_eligible_device", "device_not_ready", "no_session", "start_failed":
            return "The glasses didn't connect. Unfold them near the phone and try again."
        default: return "The lens didn't reconnect. Try again in a moment."
        }
    }
}

// MARK: - Patch A2 X3: auto-return on wake (PATCH_A2_PLAN §1, §2 R1-R3, R6)

/// What GlassesSession knows about the session's (or selector's) device, as plain strings
/// (`GlassesDeviceInfo` spelling: link "connected", hinge "open" / "closed" / "unknown", don
/// "donned" / "doffed" / "unknown", compat "compatible" / "undefined" / ...).
struct AutoReturnDevice: Equatable, Sendable {
    var hasActiveDevice: Bool
    var link: String
    var hinge: String
    var don: String
    var compat: String

    init(hasActiveDevice: Bool, link: String, hinge: String, don: String = "unknown", compat: String) {
        self.hasActiveDevice = hasActiveDevice
        self.link = link
        self.hinge = hinge
        self.don = don
        self.compat = compat
    }
}

/// What GlassesSession does after a device change.
enum AutoReturnAction: Equatable, Sendable {
    case none
    /// Ask the lifecycle policy again after `after` seconds (the 1 s settle) with this trigger.
    /// GlassesSession keeps at most ONE pending re-decision (`pendingCreateTask`).
    case reask(CreateTrigger, after: Double)
    /// An edge arrived while the session is PAUSED: keep it and wait (never stop or recreate).
    case pausedWait
}

/// Auto-return on wake (PURE). The hardware logs (runA3/A4, boots `7724108a`, `cb15e244`,
/// `94d1acfc`) show `linkBack` refused `device_not_ready` because the link came back 20-200 ms
/// before the selector had an active device / the hinge read open / compat read compatible, and
/// nothing re-asked: Aster stayed off the lens until the wearer acted. Rules:
/// - A non-deliberate `device_not_ready` refusal ARMS its trigger (R1).
/// - A device that turns ready (not ready -> ready; the first snapshot only when armed), a hinge
///   closed -> open, or doffed -> donned,
///   with no session, re-asks after a 1 s settle: the armed trigger if any, else `.hingeOpened` /
///   `.donned` / `.deviceReady` (R1, R2). It is an edge, never a poll: the same state twice does
///   nothing.
/// - A PAUSED session is kept: an edge only logs `paused_wait` (R2).
/// - Every create still goes through `SessionLifecyclePolicy.decide` (gap / backoff, budget, HFP,
///   doffed, DWA). Auto-return never opens a call or the mic (D-X3-1).
/// Nothing here is hardware-verified [HW].
struct AutoReturnPolicy: Equatable, Sendable {
    /// Wait after the ready edge before asking (compat / hinge / don arrive 20-200 ms apart). [HW]
    static let readySettle: Double = 1

    /// The trigger refused `device_not_ready` that the next ready edge re-asks.
    private(set) var armed: CreateTrigger?
    private(set) var armedAt: Double?
    private(set) var lastDevice: AutoReturnDevice?
    /// Diagnostics: the last `auto_return` phase, its trigger and time (monotonic seconds).
    private(set) var lastPhase: String?
    private(set) var lastPhaseTrigger: CreateTrigger?
    private(set) var lastPhaseAt: Double?

    init() {}

    /// Display-access skill readiness: an active display device, link connected, hinge not closed
    /// and `compatibility() == .compatible` (an update-required or not-yet-known device is not).
    static func looksReady(_ d: AutoReturnDevice) -> Bool {
        d.hasActiveDevice && d.link == "connected" && d.hinge != "closed" && d.compat == "compatible"
    }

    /// A refused create. Returns true when it armed the trigger (non-deliberate, not a Talk,
    /// reason `device_not_ready`).
    @discardableResult
    mutating func refused(_ trigger: CreateTrigger, reason: String, now: Double) -> Bool {
        guard reason == "device_not_ready", !trigger.isDeliberate, trigger != .talk else { return false }
        armed = trigger
        armedAt = now
        note("armed", trigger, now: now)
        return true
    }

    /// A device-state (or active-device) change. `sessionMissing`: no device session (or a dead
    /// one is not counted: GlassesSession stops it first). `sessionPaused`: the session is PAUSED.
    /// `autoAllowed`: registered, `autoRestart` on, and the wearer did not disconnect on purpose.
    mutating func deviceChanged(_ device: AutoReturnDevice, sessionMissing: Bool, sessionPaused: Bool,
                                autoAllowed: Bool, now: Double) -> AutoReturnAction {
        let previous = lastDevice
        lastDevice = device
        guard Self.looksReady(device) else { return .none }
        // The first snapshot after launch is an edge only when a refused trigger is armed: the
        // launch itself keeps its old triggers (app foreground after 2 s, link back).
        let wasReady = previous.map(Self.looksReady) ?? (armed == nil)
        let hingeOpened = previous?.hinge == "closed" && device.hinge != "closed"
        let donned = previous?.don == "doffed" && device.don == "donned"
        guard !wasReady || hingeOpened || donned else { return .none }
        if sessionPaused {
            note("paused_wait", armed, now: now)
            return .pausedWait
        }
        guard sessionMissing, autoAllowed else { return .none }
        let trigger = armed ?? (hingeOpened ? .hingeOpened : (donned ? .donned : .deviceReady))
        note("reask", trigger, now: now)
        return .reask(trigger, after: Self.readySettle)
    }

    /// A create reached `.started` / `.paused`: nothing stays armed.
    mutating func created(_ trigger: CreateTrigger, now: Double) {
        armed = nil
        armedAt = nil
        note("created", trigger, now: now)
    }

    /// The wearer disconnected on purpose (or registration was lost): forget the armed trigger.
    mutating func disarm() {
        armed = nil
        armedAt = nil
    }

    /// Records a phase for Diagnostics (`budget_spent` and `paused_wait` from GlassesSession too).
    mutating func note(_ phase: String, _ trigger: CreateTrigger?, now: Double) {
        lastPhase = phase
        lastPhaseTrigger = trigger
        lastPhaseAt = now
    }

    /// Developer Diagnostics "Auto-return" row (read-only, plain words).
    func statusText(now: Double) -> String {
        guard let phase = lastPhase, let at = lastPhaseAt else {
            return armed.map { "waiting for the glasses (\($0.rawValue))" } ?? "idle"
        }
        let age = Int(max(0, now - at).rounded())
        let words: String
        switch phase {
        case "armed": words = "waiting for the glasses"
        case "reask": words = "asked again"
        case "created": words = "back on the glasses"
        case "paused_wait": words = "paused by the glasses: waiting"
        case "budget_spent": words = "paused: too many restarts"
        default: words = phase
        }
        let trigger = lastPhaseTrigger.map { " (\($0.rawValue))" } ?? ""
        return "\(words)\(trigger), \(age) s ago"
    }
}

// MARK: - Patch M2 K2: selector rebuild and the single-device fallback (audit C3, E10)

/// When GlassesSession throws its `AutoDeviceSelector` away and builds a new one (PURE).
/// c0580d97: the link dropped and Meta AI's registration was lost at t=265 (`dat_active_device`
/// null, `dat_devices` 0); the wearer re-registered at t=327.9 and the device came back at t=334-335
/// (connected, compatible, donned, hinge open), yet the selector built once in `startObserving()`
/// never named it again: `no_eligible_device` at t=338.7 and six `device_not_ready` refusals until
/// the app was relaunched (boot 8ce8e89e). Rule: registration returning to `registered` (from any other state), or
/// the device list going from empty to non-empty, rebuilds the selector while it has no active
/// device. Log `dat_selector_rebuilt {reason}`.
enum SelectorRebuildPolicy {
    enum Event: Equatable, Sendable {
        /// `GlassesRegistration` raw values ("unavailable", "available", "registering", "registered").
        case registration(from: String, to: String)
        case devices(from: Int, to: Int)
    }

    /// The rebuild reason, or nil (keep the selector).
    static func rebuildReason(_ event: Event, selectorHasDevice: Bool) -> String? {
        guard !selectorHasDevice else { return nil }
        switch event {
        case .registration(let from, let to):
            return to == "registered" && from != "registered" ? "registered" : nil
        case .devices(let from, let to):
            return from == 0 && to > 0 ? "devices_back" : nil
        }
    }
}

/// What GlassesSession knows about a discovered device, as plain strings (`GlassesDeviceInfo`).
struct KnownGlassesDevice: Equatable, Sendable {
    var id: String
    var supportsDisplay: Bool
    var link: String
    var hinge: String
    var compat: String

    init(id: String, supportsDisplay: Bool, link: String, hinge: String = "unknown", compat: String = "undefined") {
        self.id = id
        self.supportsDisplay = supportsDisplay
        self.link = link
        self.hinge = hinge
        self.compat = compat
    }
}

/// Patch M2 K2: which device an automatic create may use (PURE). The selector's active device
/// wins; while the selector names none, ONE known display-capable device is accepted as a fallback
/// (more than one: no guess). Ready = link connected and hinge not closed (as before).
enum DeviceReadiness {
    static func candidate(activeId: String?, known: [KnownGlassesDevice]) -> String? {
        if let activeId { return activeId }
        let display = known.filter(\.supportsDisplay)
        return display.count == 1 ? display[0].id : nil
    }

    /// The selector did not name it: the session is created with a selector for this one device.
    static func usesFallback(activeId: String?, known: [KnownGlassesDevice]) -> Bool {
        activeId == nil && candidate(activeId: nil, known: known) != nil
    }

    static func looksReady(activeId: String?, known: [KnownGlassesDevice]) -> Bool {
        guard let id = candidate(activeId: activeId, known: known),
              let device = known.first(where: { $0.id == id }) else { return false }
        return device.link == "connected" && device.hinge != "closed"
    }
}

// MARK: - Patch M1 floor wait, Patch M2 K3 re-arm

/// An automatic HFP-up recovery waits for a gap in the talking (PURE). Re-checked every `recheck`
/// seconds, at most `maxWaits` times per end; then (Patch M2 K3, audit C1 residual) it re-arms
/// `rearmAfter` seconds later instead of parking until HFP drops (which in a long conversation
/// never happens). A new end starts a new count.
/// s1023 L1b: the first free moment answers an outstanding wait at once (`floorFreed`, from AppModel's voice-state
/// edge); the re-check and the re-arm stay as the backstop. 3 Oct: the 2 s ticks missed free windows of 0.6-0.8 s and
/// created 5.9 s after the first free moment.
struct HFPRecoveryFloorWait: Equatable, Sendable {
    static let recheck: Double = 2
    static let maxWaits = 45
    static let rearmAfter: Double = 30

    enum Step: Equatable, Sendable {
        case recheck(after: Double, waits: Int)
        case rearm(after: Double)
    }

    private(set) var waits = 0
    private(set) var endAt: Double?
    /// s1023 L1b: a floor-busy wait is outstanding (the next free moment asks again at once).
    private(set) var outstanding = false

    init() {}

    mutating func floorBusy(endAt end: Double?) -> Step {
        if end != endAt {
            endAt = end
            waits = 0
        }
        waits += 1
        outstanding = true
        guard waits <= Self.maxWaits else {
            waits = 0
            return .rearm(after: Self.rearmAfter)
        }
        return .recheck(after: Self.recheck, waits: waits)
    }

    /// s1023 L1b: the floor became free. True once per outstanding wait: the caller asks again now (a floor that is
    /// busy again by then just counts one more wait).
    mutating func floorFreed() -> Bool {
        guard outstanding else { return false }
        outstanding = false
        return true
    }

    mutating func reset() {
        waits = 0
        outstanding = false
    }
}

/// s1023 L1b: whether nobody holds the conversation's floor (PURE; AppModel inlined this mapping before). An automatic
/// HFP-up recovery waits while the wearer speaks or Aster connects, thinks, speaks or looks. It only times the
/// decision: the create then takes 0.2-2.9 s, so it can still overlap speech (critique CR-10).
enum ConversationFloor {
    static func isFree(_ voice: VoiceState) -> Bool {
        switch voice {
        case .hearing, .thinking, .speaking, .connecting, .looking: return false
        default: return true
        }
    }
}


/// Patch M2 review: the deliberate Reconnect (skips the flapping hold, the budget and the extended backoff,
/// and is let through a wedged DWA) is a phone-button privilege. From any other source (voice "turn the lens
/// on", the lens rail, Live Activity, Shortcuts) it is refused while the link is flapping or the display app is
/// wedged, and allowed at most once per `cooldown` seconds per source. PURE.
enum DeliberateReconnectGuard {
    /// Seconds between two deliberate reconnects from the same non-phone source. [HW]
    static let cooldown: Double = 30

    /// nil = allowed; otherwise the logged refusal reason.
    static func refusal(source: ActionSource, flapping: Bool, wedged: Bool, lastAt: Double?, now: Double) -> String? {
        if source == .phone { return nil }
        if flapping { return "flapping" }
        if wedged { return "dwa_wedged" }
        if let lastAt, now - lastAt < cooldown { return "cooldown" }
        return nil
    }
}

// MARK: - Patch M3a: a cold Talk waits (briefly) for the lens

/// A cold Talk asks for the lens session BEFORE voice opens HFP (the only moment a create is allowed without
/// the HFP recovery). N1 df751234: Talk at t=6.7 got `.after(3.7 s, min_gap)`, returned in 0.35 ms without a
/// session, HFP came up and the lens stayed off for 150 s. The Talk now waits inline for a short deferred
/// create (`min_gap`, `hfp_quiet`, `backoff`) when it fits in what is left of `maxWait`, then proceeds
/// regardless (voice never waits longer). PURE. [HW]
enum TalkLensWait {
    /// The longest a cold Talk holds voice for the lens. [HW]
    static let maxWait: Double = 4
    /// Room kept after the inline wait for the create itself.
    static let createMargin: Double = 0.3
    /// Deferrals a Talk waits out inline.
    static let waitableReasons: Set<String> = ["min_gap", "hfp_quiet", "backoff"]

    /// Seconds to wait inline before asking again, or nil (go on without the lens: voice is not held).
    static func inlineWait(_ decision: SessionCreateDecision, remaining: Double, hfpActive: Bool) -> Double? {
        guard !hfpActive, case .after(let seconds, let reason) = decision, waitableReasons.contains(reason),
              seconds >= 0, seconds + createMargin <= remaining else { return nil }
        return seconds
    }
}

// MARK: - Patch M3 review: a failed start with HFP up asks the HFP-up policy once

/// The cold Talk's create can outlive the Talk's race and the HFP gate (device wait 8 s, ready check 8 s, start
/// wait 15 s). HFP then comes up while it is in flight, and the HFP-up edge asks for nothing (a start is running).
/// When that create later fails (`start_timeout`, `stopped_during_start`), nothing asked again until the wearer
/// paused: the lens stayed off while talking (N1's symptom). Now the end of a start that left no session asks the
/// paced policy ONCE per HFP-up episode (`SessionLifecyclePolicy.hfpRecoveryDecision` decides: HFP steady, link
/// steady, gap, budget, wedge guards; a create made WITH HFP up that failed still stops HFP-up creates until HFP
/// drops). PURE. [HW]
enum StartFollowUp {
    static func shouldAsk(sessionUp: Bool, hfpActive: Bool, conversationLive: Bool, autoRestart: Bool,
                          scheduled: Bool, hfpEdgeSkipped: Bool, lensNeverUp: Bool, alreadyAsked: Bool) -> Bool {
        guard !sessionUp, hfpActive, conversationLive, autoRestart, !scheduled, !alreadyAsked else { return false }
        return hfpEdgeSkipped || lensNeverUp
    }
}

// MARK: - Foundation patch F2-1c: ask again when the budget frees

/// A `budget_spent` refusal while a conversation is live schedules ONE re-ask for the moment the oldest counted
/// create leaves the window (plus a small margin), instead of leaving the lens off until the next trigger
/// (df751234: 13:15:09 refused, nothing asked again until a don at 13:26:10). PURE. [HW]
enum BudgetRetry {
    static let margin: Double = 0.5

    /// Seconds until the re-ask, or nil (no conversation live, or the budget is not what refused).
    static func retryAfter(_ decision: SessionCreateDecision, conversationLive: Bool, policy: SessionLifecyclePolicy,
                           now: Double) -> Double? {
        guard conversationLive, decision == .refused(reason: "budget_spent"),
              let frees = policy.budgetFreesAt(now: now) else { return nil }
        return max(0, frees - now) + margin
    }
}
