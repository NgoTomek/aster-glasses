// s1025 r2 (item 7): the glasses disconnected during a conversation and did not come back. 25 Oct (boot 89ce5b9e):
// the link dropped at 11:59:08 (4 s after the lens came back) and never returned; the wearer put the phone away 13 s
// later and nothing told him. The phone now says so once per disconnect: a phone notice and a Live Activity line,
// never a spoken line (with the glasses gone, the only speaker is the phone's).
//
// s1025 r3 (T2): only when the glasses are really gone. The DAT link alone said so too often: by 05e26eb's rule the
// notice became due about 20 s after both 25 Oct take-offs (link down 11:53:25.4 and 11:59:08.3, the don read doffed
// 3.9 s and 0.6 s before each), and whenever only the lens link was down while the glasses' own audio stayed up. Now it
// is due only when the link is down AND the glasses' own audio is gone too (`glassesAudioUp`; earbuds do not count),
// `noticeAfter` counted from the later of the two edges; never when the don read doffed at the drop (the wearer took
// them off), never while the wearer's own pause holds (`wearerPauses`). Each disconnect logs at most one skip. A fold
// needs nothing here: the hinge reads closed about 0.5 s before the link drops, and the fold ends the conversation.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). ConversationController drives it from the glasses'
// link and don (AppModel forwards GlassesSession's device state), the live route and its own tick. The wait is a
// design value [M]: longer than the 14.3 s clean return in the same log (link down 11:58:34.5, back 11:58:48.8).
// Not hardware-verified.

import Foundation

struct GlassesGoneWatch: Equatable, Sendable {
    /// The link stayed down this long: say so [M].
    static let noticeAfter: Double = 20
    static let noticeId = "glasses_gone"
    static let phoneText = "Glasses disconnected. Fold and unfold them to reconnect."

    /// s1025 r3 (T2): why a disconnect is not told (`glasses_gone {phase: skipped, why}`, once per disconnect).
    enum Skip: String, Equatable, Sendable {
        /// The glasses' own audio is still up: only the lens link is down.
        case audioUp = "audio_up"
        /// The don read doffed when the link dropped: the wearer took them off.
        case doffed
        /// The wearer's own pause holds.
        case paused
    }

    /// s1025 r3 (T2): what the phone does for the current disconnect.
    enum Verdict: Equatable, Sendable {
        /// Nothing to say (yet, or any more).
        case wait
        /// Say so now.
        case notice
        /// 05e26eb's rule (the link alone) would have said so by now; this says why not.
        case skip(Skip)
    }

    /// s1025 r3 (T2): the wearer's own pauses: pinch, voice, phone, Live Activity, Shortcut, a temple tap, the doff
    /// pause. A call, Siri, other audio, a lost route or a lost mic is not one.
    static let wearerPauses: Set<PauseCause> = [.userPinch, .userVoice, .phone, .liveActivity, .intent, .systemSession,
                                                .doff]

    /// s1025 r3 (T2): "the glasses' audio" is up: a Bluetooth HFP port of the live route (input or output) whose name
    /// passes `GlassesOnlyRoute.looksLikeGlasses`. Earbuds (C5) and the phone's own ports do not count.
    static func glassesAudioUp(ports: [(type: String, name: String)]) -> Bool {
        ports.contains { $0.type == "BluetoothHFP" && GlassesOnlyRoute.looksLikeGlasses($0.name) }
    }

    /// When the link went down (nil = connected).
    private(set) var downSince: Double?
    /// The phone already said so for this disconnect.
    private(set) var noticed = false
    /// s1025 r3 (T2): the don of the last link report, and whether it read doffed when this disconnect began.
    private(set) var don = "unknown"
    private(set) var doffedAtDrop = false
    /// s1025 r3 (T2): the glasses' own audio as last read, and when it last went (nil = not seen going).
    private(set) var audioUp = false
    private(set) var audioGoneAt: Double?
    /// s1025 r3 (T2): this disconnect's skip was logged.
    private(set) var skipLogged = false

    init() {}

    /// Connected ends the episode; the first "down" of an episode starts its clock (repeated reports keep it) and keeps
    /// whether the don read doffed then. `don`: the report's don reading (nil = none came with it: the last one
    /// counts).
    mutating func linkChanged(connected: Bool, now: Double, don: String? = nil) {
        if let don { self.don = don }
        if connected {
            downSince = nil
            noticed = false
            doffedAtDrop = false
            skipLogged = false
        } else if downSince == nil {
            downSince = now
            doffedAtDrop = self.don == "doffed"
        }
    }

    /// s1025 r3 (T2): the glasses' own audio read up or gone; its going is an edge the wait counts from.
    mutating func audioChanged(up: Bool, now: Double) {
        if audioUp, !up { audioGoneAt = now }
        audioUp = up
    }

    /// What to do now for this disconnect. `paused`: the wearer's own pause holds.
    func verdict(now: Double, after: Double = noticeAfter, paused: Bool = false) -> Verdict {
        guard let since = downSince, !noticed, now - since >= after else { return .wait }
        if doffedAtDrop { return .skip(.doffed) }
        if paused { return .skip(.paused) }
        if audioUp { return .skip(.audioUp) }
        // Counted from the later of the two edges: the glasses' audio went after the link did.
        if let gone = audioGoneAt, gone > since, now - gone < after { return .wait }
        return .notice
    }

    /// The link has been down `after` seconds, the glasses' own audio gone that long too, and nothing was said for this
    /// disconnect yet.
    func due(now: Double, after: Double = noticeAfter, paused: Bool = false) -> Bool {
        verdict(now: now, after: after, paused: paused) == .notice
    }

    mutating func noteNoticed() {
        noticed = true
    }

    mutating func noteSkipLogged() {
        skipLogged = true
    }
}
