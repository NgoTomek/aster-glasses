// LensForegroundGate: the app never starts the glasses display (or re-creates the lens session in a conversation)
// from the background while the phone is in use (s1023 L2, HANDOFF open bug 2; docs/s1023/lens-design.md §3 and its
// Critique CR-1, CR-4 to CR-6, CR-8, CR-11, CR-12). Owner: lens.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). AppModel reads the phone (app state, protected data,
// the lock notice) into a `LensGateReading`; GlassesSession (`CreateGateStep`) and LensController ask it before a
// start they make on their own.
//
// Why: starting the glasses display can bring Aster to the front. The 3 Oct fix kept the idle frame from doing it, but
// a lens recovery during a conversation still re-created the session and started the display from the background.
// Saved pulls (1-23 Oct): with the phone unlocked, 2 of 5 background starts were followed by Aster in front within
// 0.25 s (each with a confound: a phone Talk 0.92 s later; an audio interruption that ended 1 s before); with the phone
// locked, 0 of 4 (iOS does not bring an app over the Lock Screen; one more is ambiguous: an unlock 2 ms after it).
// No log proves a background start harmless on an unlocked phone, so the app's OWN starts wait for:
// - Aster in front ("active") -> start;
// - the phone locked (protected data gone, or a lock notice younger than `lockNoticeGrace`) -> start (the pocket);
// - the wearer's ask (a Talk, "show it" / "turn the lens on", Resume on glasses, Reconnect lens, or a session the
//   wearer's own act created) -> start;
// - otherwise -> wait: "phone_in_use" ("app_inactive" while iOS shows a system sheet over Aster).
// iOS posts protectedDataWillBecomeUnavailable at the lock but keeps protected data readable ~10 s longer, so the
// notice counts for `lockNoticeGrace`. Only protectedDataDidBecomeAvailable clears it: every lock made with Aster in
// front posts a stray didBecomeActive 0.9-1.5 s after the notice, before the background (23 of 24 logged, CR-1).
// Nothing here is hardware-verified [HW]; docs/s1023/lens-findings.md lists the checks.

import Foundation

enum LensForegroundGate {
    /// A lock notice counts this long while protected data is still readable (the keys go ~10 s after the lock). [HW]
    static let lockNoticeGrace: Double = 12
    /// CR-6: holds are asked again this long after the lock notice, not in the lock transition itself (4 logged device
    /// ends came within 3.1 s of Aster going to the background). An unlock in between cancels it. [HW]
    static let lockSettle: Double = 4
    /// CR-5: a look waits this long for a held (or starting) lens create to reach `.started` (logged: 0.2-2.9 s). [HW]
    static let lookSessionWait: Double = 3

    enum Decision: Equatable, Sendable {
        /// "active", "locked", "wearer".
        case start(by: String)
        /// "phone_in_use", "app_inactive".
        case wait(why: String)
    }

    static func phoneLocked(protectedDataAvailable: Bool, lockNoticeAge: Double?) -> Bool {
        if !protectedDataAvailable { return true }
        guard let age = lockNoticeAge else { return false }
        return age >= 0 && age < lockNoticeGrace
    }

    static func decide(appState: String, protectedDataAvailable: Bool, lockNoticeAge: Double?,
                       wearerAsked: Bool) -> Decision {
        if appState == "active" { return .start(by: "active") }
        if phoneLocked(protectedDataAvailable: protectedDataAvailable, lockNoticeAge: lockNoticeAge) {
            return .start(by: "locked")
        }
        if wearerAsked { return .start(by: "wearer") }
        return .wait(why: appState == "inactive" ? "app_inactive" : "phone_in_use")
    }

    /// L2a: GlassesSession holds the CREATE (not only the display start) of an automatic trigger in a live conversation:
    /// a session attached but never started is what the glasses reaped after ~25-60 s, and a held create cannot cycle
    /// against the budgets with HFP up (#292). A Talk and the deliberate acts are never held.
    static func holdsCreate(_ trigger: CreateTrigger, conversationLive: Bool) -> Bool {
        conversationLive && !trigger.isDeliberate && trigger != .talk
    }

    /// CR-8: the display start on attach is the wearer's when the create that produced the session was (a Talk, a
    /// deliberate act, or a create the wearer's own ask let through), however long the create took.
    static func createIsWearerAsked(_ trigger: CreateTrigger, wearerReleased: Bool) -> Bool {
        trigger == .talk || trigger.isDeliberate || wearerReleased
    }
}

/// What AppModel read from the phone for one gate decision. Logged with every hold (codes and times only), so a hold
/// logged while the phone was locked shows up as a wrong one (CR-9).
struct LensGateReading: Equatable, Sendable {
    var appState: String
    var protectedDataAvailable: Bool
    var lockNoticeAge: Double?

    /// Aster in front: the default before AppModel wires the gate (tests, previews).
    static let open = LensGateReading(appState: "active", protectedDataAvailable: true, lockNoticeAge: nil)

    func decision(wearerAsked: Bool) -> LensForegroundGate.Decision {
        LensForegroundGate.decide(appState: appState, protectedDataAvailable: protectedDataAvailable,
                                  lockNoticeAge: lockNoticeAge, wearerAsked: wearerAsked)
    }

    var logFields: [String: JSONValue] {
        ["app_state": .string(appState), "protected_data": .bool(protectedDataAvailable),
         "lock_notice_age_s": lockNoticeAge.map { .double(($0 * 10).rounded() / 10) } ?? .null]
    }
}

/// The phone's last lock notice (AppModel: protectedDataWillBecomeUnavailable). PURE.
struct PhoneLockClock: Equatable, Sendable {
    private(set) var noticeAt: Double?

    init() {}

    mutating func lockNoticed(now: Double) { noticeAt = now }

    /// protectedDataDidBecomeAvailable (it arrives in pairs; idempotent): the only thing that clears the notice. A
    /// didBecomeActive does not (CR-1: the stray activation of every lock from the front).
    mutating func unlocked() { noticeAt = nil }

    func age(now: Double) -> Double? { noticeAt.map { max(0, now - $0) } }
}

/// What may have opened the gate, or the wearer's ask that goes past it.
enum GateRelease: String, Sendable, CaseIterable {
    /// Aster came to the front (at once).
    case appActive = "app_active"
    /// The phone locked (`lockSettle` after the notice).
    case phoneLocked = "phone_locked"
    /// The wearer asked for the lens: a Talk, "show it", "turn the lens on", Resume on glasses, Reconnect lens.
    case wearer
    /// The wearer asked for a look: the camera needs a session, so the create goes; its display start stays gated (CR-5).
    case look

    /// A create re-asked for this release goes past the gate (the edges re-read the gate instead).
    var passesGate: Bool { self == .wearer || self == .look }
    /// A look's create also skips the floor wait: the look cannot run without a session, and its preamble has drained.
    var passesFloor: Bool { self == .look }
}

/// One held start (GlassesSession: the create's trigger; LensController: the display start's reason). PURE.
struct LensStartHold: Equatable, Sendable {
    private(set) var reason: String?
    private(set) var why: String?
    private(set) var since: Double?

    init() {}

    var isHeld: Bool { reason != nil }

    /// Holds `reason`. True for a new hold (logged once); a repeat keeps the first `since` and the newer reason.
    @discardableResult
    mutating func hold(_ reason: String, why: String, now: Double) -> Bool {
        let fresh = self.reason == nil
        self.reason = reason
        self.why = why
        if fresh { since = now }
        return fresh
    }

    /// The held reason and how long it was held, once. Cleared BEFORE the caller asks again (CR-11), so a second gate
    /// edge (protected-data notices come in pairs) finds nothing.
    mutating func release(now: Double) -> (reason: String, heldFor: Double)? {
        guard let reason else { return nil }
        let heldFor = since.map { max(0, now - $0) } ?? 0
        clear()
        return (reason, heldFor)
    }

    mutating func clear() {
        reason = nil
        why = nil
        since = nil
    }
}

/// CR-5: the wearer's ask for the lens (or a look) lets the recovery of ONE end past the gate: a held create at once, a
/// pending one when it comes. Keyed to the end the recovery is for (`SessionLifecyclePolicy.lastEndAt`), not to a time
/// window. PURE.
struct CreateGateBypass: Equatable, Sendable {
    private(set) var active = false
    private(set) var endAt: Double?
    private(set) var wearer = false
    private(set) var look = false

    init() {}

    mutating func note(_ release: GateRelease, endAt: Double?) {
        guard release.passesGate else { return }
        if !active || self.endAt != endAt {
            self = CreateGateBypass()
            active = true
            self.endAt = endAt
        }
        if release == .wearer { wearer = true } else { look = true }
    }

    /// The bypass applies to a create recovering from `endAt`.
    func applies(toEndAt endAt: Double?) -> Bool { active && self.endAt == endAt }

    /// A look's create skips the floor wait.
    var passesFloor: Bool { look }

    /// The session it creates is the wearer's (its display start goes on attach); a look's alone is not.
    var wearerAsked: Bool { wearer }

    /// Review fix: the look got no session within its wait (GlassesSession `sessionForLook`): its pass past the floor
    /// wait and the gate ends with it; the wearer's own ask for the same end stays.
    mutating func lookEnded() {
        guard look else { return }
        look = false
        if !wearer { self = CreateGateBypass() }
    }

    mutating func clear() { self = CreateGateBypass() }
}

/// GlassesSession's step once the lifecycle policy answered `.createNow` (PURE; `requestCreate` acts on it), in order:
/// - Patch M1: an automatic HFP-up recovery waits for a free floor, unless a look lets this end's create skip it (CR-5);
/// - L2a: an automatic create in a live conversation waits for the gate, unless the wearer's ask or a look let this
///   end's recovery past it (CR-5);
/// - the create: the wearer's own when its trigger was, or the wearer's ask let it go (CR-8).
enum CreateGateStep: Equatable, Sendable {
    case floorWait
    case hold(why: String)
    case create(wearerAsked: Bool)

    /// `bypass`: the wearer's ask or a look for the end this create recovers from (nil: none applies). `gate`: the
    /// phone's reading (nil: no gate wired, open).
    static func decide(_ trigger: CreateTrigger, hfpActive: Bool, floorFree: Bool, conversationLive: Bool,
                       bypass: CreateGateBypass?, gate: LensGateReading?) -> CreateGateStep {
        if hfpActive, !trigger.isDeliberate, !(bypass?.passesFloor ?? false), !floorFree { return .floorWait }
        if bypass == nil, LensForegroundGate.holdsCreate(trigger, conversationLive: conversationLive),
           let gate, case .wait(let why) = gate.decision(wearerAsked: false) {
            return .hold(why: why)
        }
        return .create(wearerAsked: LensForegroundGate.createIsWearerAsked(trigger, wearerReleased: bypass?.wearerAsked ?? false))
    }
}
