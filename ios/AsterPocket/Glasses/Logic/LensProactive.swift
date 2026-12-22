// W2 leave-now L12 (docs/wave2/leave-now-design.md §6.8, §6.9 with its Critique A2, A3, B13): the lens side of a card
// nobody asked for.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests and by the macOS lens preview tool, so it names nothing from
// LeaveNow/Logic). LensController.presentProactiveCard is the send path; its rules live here:
// - `takesCards`: the voice states whose conversation takes a card (the same list LensController.readyForCard refuses).
// - `busyReason`: what a proactive card must never cover (critique A3's busy lens): steps, a checklist, a paged list, a
//   picture or a picture view, choices, a save or update offer, the work banner, a look, a setup or pairing frame, and
//   (the S1026 merge: one owner of the lens at a time) the machine's decision card, which waits for his decision.
// - `LensProactiveOutcome`: what the send path did. Unlike presentAppCard it never restarts a dismissed lens (it never
//   calls readyForCard or restartAfterDismiss) and never waits on a starting one: anything but `.available` is not sent,
//   "Show cards: Off" included (A2), so the caller's policy goes to the phone. A caller's own last check at the send
//   (`stillWanted`, schedule.json's shared infra #3; leave-now passes none) that says no is `.notWanted`.
// Nothing here is hardware-verified.

import Foundation

/// What `LensController.presentProactiveCard` did (critique A2).
enum LensProactiveOutcome: Equatable, Sendable {
    /// On the lens: a good send ("sent", never "seen", PM 2).
    case sent(cardId: String)
    /// The lens takes no card now, with its availability as it was: dismissed, hidden, "Show cards: Off", lost, idle or
    /// starting. Nothing was restarted, started or waited for.
    case notAvailable(LensAvailability)
    /// No conversation on the lens, or one whose voice state takes no card.
    case noConversation
    /// It would cover something the wearer is using (`LensProactive.busyReason`).
    case busy(String)
    /// The caller's `stillWanted` answered false right before the install (its moment passed): nothing was installed.
    case notWanted
    /// The send itself failed.
    case failed
}

enum LensProactive {
    /// A conversation in this voice state takes a card: not off, ended, reconnecting, offline or paused for a lost mic
    /// (LensController.readyForCard's own list).
    static func takesCards(_ voice: VoiceState) -> Bool {
        switch voice {
        case .off, .ended, .reconnecting, .offline, .paused(.micLost): return false
        default: return true
        }
    }

    /// Why a card nobody asked for must wait now (a code for `leave_card.why`), or nil when the lens is free.
    /// - `card`: the card on the lens (nil: none); `pages`: its page or item count;
    /// - `workRunning`: the work banner's task is running (its result card is on the way);
    /// - `looking`: a look is running; `selfTest`: the lens self-test or setup holds the lens;
    /// - `shown`: what the phone mirror shows (a setup or pairing frame is the phone's own);
    /// - `machineDecision` (the S1026 merge): the card on the lens is the machine's decision card (its question, an OK
    ///   before a send, or the undo window; LensController.decisionCardUp). Its content is an `.answer` card, so only this
    ///   says it waits for him; covering it would hide what he is deciding.
    static func busyReason(card: LensContent?, pages: Int, workRunning: Bool, looking: Bool, selfTest: Bool,
                           shown: LensContent?, machineDecision: Bool = false) -> String? {
        if selfTest || shown.map(isSetup) == true { return "setup" }
        if looking { return "look" }
        if machineDecision { return "decision" }
        if let card {
            if isSetup(card) { return "setup" }
            switch card {
            case .step: return "steps"
            case .checklist: return "checklist"
            case .list(_, let page, _) where page != nil: return "paged_list"
            case .picture: return "picture"
            case .pictureView: return "picture_view"
            case .choices: return "choices"
            case .memory(let header, _, _) where header == .offer || header == .offerPrivate || header == .updateOffer:
                return "offer"
            case .looking: return "look"
            case .working: return "work"
            default: break
            }
            if pages > 1 { return "paged_list" }
        }
        return workRunning ? "work" : nil
    }

    /// A self-test, setup or pairing frame (the phone's own frames).
    static func isSetup(_ content: LensContent) -> Bool {
        switch content {
        case .nonceTest, .pairingCode, .pairingApprove: return true
        default: return false
        }
    }
}
