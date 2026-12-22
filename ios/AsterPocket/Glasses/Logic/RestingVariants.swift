// Wave 2 shared: the resting frame's variants, built once by leave-now L14 (docs/wave2/leave-now-design.md §6.9 with its
// critique B10, C4, E; brief-design.md §17 with its critique A4, A5; schedule.json shared infra #4 and its conflict-matrix
// rows for LensController, LensController+IdleStart, VoiceInvocationPolicy, AppModel and the new shared files).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests and by the macOS lens preview tool, so it names nothing from
// LeaveNow/Logic). Outside a conversation the lens rests on the `Mic off · Talk` frame (IdleStartPolicy, owner G). Leave-now
// now, and the cloud bridge, the meeting brief and the morning brief later, put a silent card on that frame instead: a
// variant. The mechanism is built once, here and in LensController+IdleStart; each later feature adds its provider, its
// frame builder (in its own file: leaveFrame lives in Lens/LensLeave.swift) and its tap handler, and nothing else.
// - `RestingVariantKind`: all four kinds from day one, in priority order: leave (time-critical), the cloud bridge's job
//   card, the meeting brief, the morning brief. Ids are `idle:<kind>:…`; the plain frame stays `idle:start`.
// - The `idle:` helpers on IdleStartPolicy: the family (`isIdleFrameId`: the plain frame and every variant are the resting
//   frame, for "is it up" and "is another phone frame up"), the kind of an id, a variant's frame, and its rail. One rail per
//   variant, and today all four are the same: Talk primary as on the plain frame, Done secondary (critique B10, brief A5: a
//   pinch meant for the plain frame's Talk that lands just after the swap still starts a conversation; Done is a swipe
//   away; expiry ends a variant too).
// - `restingChoice`: the first variant an owner offers, in priority order. None: the plain frame, byte for byte as before.
//   With Settings "Show cards: Off" (voice only) there is no variant at all: rail frames are still sent, cards are not
//   (ExperienceTypes' cardsOff), so the plain frame goes, `LensController.restingFrameUp` is false and an owner's card goes
//   to the phone, as in a conversation (L14 follow-up; meeting-brief's edge table: "Cards off: no proactive brief").
// - `restingShow` (critique E): a variant only ever swaps content on a display that is already started. It never starts the
//   display, and a variant's own refresh (its offer, its end) never starts it for the plain frame either: the phone alert
//   covers a card that could not go up. Any other edge (a don, an unfold, the link coming back, the gate) still starts
//   the display for the plain frame under that frame's own rules (the settle, the foreground gate, 4 starts per 10 min),
//   and a variant still offered then follows as a content swap.
//
// Nothing here is hardware-verified.

import Foundation

/// The resting frame's variants, highest priority first (schedule.json: leave > job > meeting > morning > the plain frame).
enum RestingVariantKind: String, CaseIterable, Sendable {
    /// Leave-now's heads-up or follow-up card (time-critical).
    case leave
    /// The cloud bridge's "needs you" job card (deferred).
    case job
    /// The meeting brief.
    case meeting
    /// The morning brief.
    case morning

    /// `idle:<kind>:`, the start of every id of this kind.
    var idPrefix: String { IdleStartPolicy.idPrefix + rawValue + ":" }

    /// A refresh reason of this variant's own (`leave`, `leave_done`, `leave_expired`, …): a content swap only.
    func owns(reason: String) -> Bool { reason == rawValue || reason.hasPrefix(rawValue + "_") }
}

/// One variant as its owner offers it to the resting frame (LensController's providers).
struct RestingVariant: Equatable, Sendable {
    var kind: RestingVariantKind
    var frame: LensFrame
    /// Its v2 layout (critique C4): no motion source runs outside a conversation, so the owner says which.
    var mode: LV2Mode
}

/// What the resting frame's show does with the frame it chose (critique E).
enum RestingShow: Equatable, Sendable {
    /// Send the chosen frame on the started display: a content swap (no settle, no gate ask, no budget used).
    case swap
    /// The display needs a start: the plain frame starts it under its own rules (the settle, the gate, the budget). A variant
    /// offered meanwhile is not shown (`variant_no_start`); it follows as a swap once the plain frame is up.
    case startPlain
    /// Nothing now, and why (`lens_idle_start {phase: skipped, why}`).
    case skip(String)
}

extension IdleStartPolicy {
    /// Every resting-frame id starts with it: the plain `idle:start` and `idle:<kind>:…` for each variant.
    static let idPrefix = "idle:"
    /// `lens_idle_start {why}`: a variant would need a display start, which it never asks for (critique E).
    static let variantNoStart = "variant_no_start"

    /// The resting family: the plain frame and every variant.
    static func isIdleFrameId(_ id: String?) -> Bool { id?.hasPrefix(idPrefix) == true }

    /// `idle:<kind>:…` -> its kind; the plain frame and every other id -> nil.
    static func variantKind(ofFrameId id: String?) -> RestingVariantKind? {
        guard let id else { return nil }
        return RestingVariantKind.allCases.first { id.hasPrefix($0.idPrefix) }
    }

    /// One rail per variant (critique B10, brief A5): the mic truth word, Talk primary as on the plain frame, Done secondary.
    static func variantRail(_ kind: RestingVariantKind) -> LensRail {
        switch kind {
        case .leave, .job, .meeting, .morning: return LensRail(.micOff, primary: .talk, secondary: .done)
        }
    }

    /// A variant's frame: its content, no note, its kind's rail (each feature's builder calls it with its own id).
    static func variantFrame(id: String, content: LensContent, lift: Double, rail: LensRail) -> LensFrame {
        LensFrame(id: id, cls: .content, content: content, note: nil, rail: rail, lift: lift)
    }

    /// A refresh reason that is a variant's own (its offer, Done, expiry, withdrawal): it never starts the display.
    static func isVariantReason(_ reason: String) -> Bool {
        RestingVariantKind.allCases.contains { $0.owns(reason: reason) }
    }

    /// LensController.restingFrame()'s choice: the first variant offered, in priority order; nil: the plain frame. With
    /// Settings "Show cards: Off" (`cardsShown` false) none, whatever is offered: the plain rail frame still goes.
    static func restingChoice(cardsShown: Bool, _ offered: (RestingVariantKind) -> RestingVariant?) -> RestingVariant? {
        guard cardsShown else { return nil }
        for kind in RestingVariantKind.allCases {
            if let variant = offered(kind) { return variant }
        }
        return nil
    }

    /// The frame the resting frame sends: the chosen variant's, else the plain frame exactly as it was before variants.
    static func restingFrame(_ choice: RestingVariant?, lift: Double) -> LensFrame {
        choice?.frame ?? frame(lift: lift)
    }

    /// What the show does (critique E). A started display takes whatever the choice is (a swap). Without one, a variant's
    /// own refresh starts nothing at all, and any other edge starts the display for the plain frame only.
    static func restingShow(reason: String, displayStarted: Bool) -> RestingShow {
        if displayStarted { return .swap }
        return isVariantReason(reason) ? .skip(variantNoStart) : .startPlain
    }
}
