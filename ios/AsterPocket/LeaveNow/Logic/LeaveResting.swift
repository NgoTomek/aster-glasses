// Wave 2 leave-now L14 (docs/wave2/leave-now-design.md §6.8, §6.9 with its critique A1, A2, B8, B10, C4, E): the leave
// card as the resting frame's variant, the shell's rules for it, pure.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). LeaveNowController keeps one `LeaveRestingSlot`, and
// LensController's `restingLeave` provider reads it (`variant(now:)`, a pure read). Outside a conversation a `.resting(kind)`
// decision offers the card to the resting `Mic off · Talk` frame, which swaps it in only on a display that is already
// started (critique E; Glasses/Logic/RestingVariants.swift). The slot:
// - counts as shown only once the lens reports a good send of its id: the controller then records the card, and its alert
//   is kept unless he is engaged (A1, `LeavePushPolicy.restingCancelsAlert`);
// - lives 60 s from that send (the conversation card's fixed life), or until Done (the tap stops there: the stage is seen
//   and declined, as Done on a card in a conversation), Talk (the tap goes on to the conversation, which takes the display
//   over; the card is never shown again, B8, and as he has just seen it, the stage is seen) or his Back on the glasses
//   (declined, A2: the alert stays);
// - is withdrawn when the decision moves on while it never went up (not confirmed within 20 s, it is the phone's), when a
//   conversation starts, when Time to leave or the resting cards are switched off, and on Forget everything;
// - goes up again only in its absolute form ("Leave by 09:41", B8): the frame can come back within its 60 s (glasses off,
//   then on), and a relative hero may be a minute old by then;
// - is laid out Moving unless leave-now's own motion query says he is still (C4).
// What it did is a `LeaveRestingRecord`, applied to the ledger at once and again at the end of a tick that began before
// it, so such a tick never writes an older ledger back (applying one twice changes nothing).
//
// Nothing here logs. Nothing here is hardware-verified.

import Foundation

/// The leave card offered to the resting frame (one at a time).
struct LeaveRestingSlot: Equatable, Sendable {
    var plan: LeavePlan
    var kind: LeaveCardKind
    var card: LensLeave
    /// Critique C4: laid out Still (else Moving).
    var still: Bool
    /// When a `.resting` decision first offered it.
    var offeredAt: Date
    /// When the lens reported a good send of its id; nil until then.
    var shownAt: Date?

    var tripKey: String { plan.trip.key }
    var frameId: String { IdleStartPolicy.leaveFrameId(tripKey: tripKey, kind: card.kind) }

    /// When it ends by itself: 60 s after its send; 20 s after the offer when it never went up.
    var endsAt: Date {
        shownAt.map { $0.addingTimeInterval(LeaveTiming.restingLife) }
            ?? offeredAt.addingTimeInterval(LeaveTiming.restingConfirm)
    }

    /// What LensController.restingLeave gives at `now`: nil once it has ended by time. A card that already went up goes
    /// again only in its absolute form (B8).
    func variant(now: Date) -> RestingLeave? {
        guard now < endsAt else { return nil }
        return RestingLeave(card: shownAt == nil ? card : card.reshowed, tripKey: tripKey, still: still)
    }
}

/// What a lens tap on a leave variant does (critique B8, B10).
enum LeaveRestingTap: Equatable, Sendable {
    /// Not a leave variant's id: the next handler's.
    case notMine
    /// Done: the variant ends and the tap stops here. `counted`: it was the card that went up (seen and declined).
    case done(counted: Bool)
    /// Talk: the variant ends (never shown again, B8) and the tap goes on to the conversation. `counted`: it was the card
    /// that went up (seen).
    case talk(counted: Bool)
    /// Any other action on a leave variant's id: it goes on as it is.
    case pass
}

/// What the resting card did, for the ledger. Applying a record twice changes nothing.
enum LeaveRestingRecord: Equatable, Sendable {
    /// A good send of the card. `engaged`: `LeavePushPolicy.restingCancelsAlert` at that moment (A1).
    case shown(plan: LeavePlan, kind: LeaveCardKind, at: Date, engaged: Bool)
    /// Done on it: seen and declined, and no "Leave now" for the event.
    case done(tripKey: String, kind: LeaveCardKind)
    /// Talk from it: seen.
    case talk(tripKey: String, kind: LeaveCardKind)
    /// His Back on the glasses while it was up (A2): declined; the alert stays.
    case back(plan: LeavePlan, kind: LeaveCardKind)
}

extension LeaveLedger {
    /// A resting card's record. A card already shown for its trip is not counted again.
    mutating func apply(_ record: LeaveRestingRecord) {
        switch record {
        case .shown(let plan, let kind, let at, let engaged):
            guard !trip(plan.trip.key).shown.contains(kind) else { return }
            recordLens(kind, plan: plan, at: at, engaged: engaged)
        case .done(let key, let kind):
            dismissed(kind, trip: key, reason: Self.doneReason)
        case .talk(let key, let kind):
            seenOnLens(kind, trip: key)
        case .back(let plan, let kind):
            lensDismissed(kind, plan: plan)
        }
    }
}

enum LeaveResting {
    /// The slot after a decision at `now`. `.resting(kind)` with its plan and card offers the card: the same trip and kind
    /// keep their offer and send times (the 20 s and the 60 s never restart), and a card not yet up takes the newer words.
    /// Another trip or kind replaces the slot. Any other decision withdraws a card that never went up and leaves one that
    /// did to its own end.
    static func after(_ decision: LeavePushDecision, plan: LeavePlan?, card: LensLeave?, still: Bool,
                      slot: LeaveRestingSlot?, now: Date) -> LeaveRestingSlot? {
        if case .resting(let kind) = decision, let plan, let card {
            if var same = slot, same.tripKey == plan.trip.key, same.kind == kind {
                if same.shownAt == nil {
                    same.plan = plan
                    same.card = card
                    same.still = still
                }
                return same
            }
            return LeaveRestingSlot(plan: plan, kind: kind, card: card, still: still, offeredAt: now)
        }
        guard let slot, slot.shownAt != nil else { return nil }
        return slot
    }

    /// Critique C4: he is still when the motion query's last minutes say so (2 of the last 3 stationary, nothing that moves).
    /// No history, or "unknown", is no signal: Moving.
    static func still(_ motion: [LeaveActivity]) -> Bool {
        let recent = motion.suffix(LeaveTiming.motionMinutesWindow)
        return recent.filter { $0 == .stationary }.count >= LeaveTiming.motionMinutesNeeded
            && !recent.contains { $0 != .stationary && $0 != .unknown }
    }

    /// A tap on the lens (AppModel's lens-event loop, through the controller).
    static func tap(_ action: LensAction, frameId: String, slot: LeaveRestingSlot?) -> LeaveRestingTap {
        guard IdleStartPolicy.variantKind(ofFrameId: frameId) == .leave else { return .notMine }
        let counted = slot.map { $0.frameId == frameId && $0.shownAt != nil } ?? false
        switch action {
        case .done: return .done(counted: counted)
        case .talk: return .talk(counted: counted)
        default: return .pass
        }
    }
}
