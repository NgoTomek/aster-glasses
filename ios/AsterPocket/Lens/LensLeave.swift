// Wave 2 leave-now (docs/wave2/leave-now-design.md §2 with its Critique A5, B8, B9, C1, C3, C6): the leave card.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Built by `LeaveCardBuilder` (LeaveNow/Logic/LeaveCopy.swift)
// from a plan; drawn by `LensV2Composer.leave` (the Lens v2 "leave" screen, LensV2Composer+Leave.swift); v1 renderers and
// the estimators draw `legacyAnswer`. It depends on nothing in LeaveNow/, so every Lens/ consumer compiles without it.
//
// Everything is decided when the card is built: nothing ticks. The relative hero ("Leave in 6 min") holds for the card's
// fixed 60 s life (`LensFrameDeriver.cardDeadline`, C6) and the absolute leave time is always on the card; a re-show sends
// `reshowed`, the absolute form (B8). The title and the place are the REAL text (the lens shows real values, cal M7);
// model-facing text and History use `lensShowsSummary` / `historySummary`, which carry no title, no place and no origin
// station (A5).
// W2 leave-now L14: outside a conversation the card goes up as the resting frame's leave variant (`RestingLeave`,
// `IdleStartPolicy.leaveFrame`; the shared mechanism is Glasses/Logic/RestingVariants.swift, which the preview tool compiles
// too).

import Foundation

struct LensLeave: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable, CaseIterable {
        /// The heads-up a few minutes before the leave time (unprompted).
        case headsUp = "heads_up"
        /// "Leave now" at the leave time (unprompted; behind "Remind me again", critique D1).
        case now
        /// "Running late" (unprompted; behind "Remind me again").
        case late
        /// The one follow-up: the leave time moved 3 min or more earlier, or a route line turned to an alert (unprompted).
        case change
        /// He asked ("When should I leave?"): never counted in a budget, never "mention it only if asked".
        case asked
    }

    var kind: Kind
    /// "Leave in 6 min", "Leave by 09:41", "Leave now", "Running late", "Arrive 09:58", "You're there", "No travel time".
    /// At most 15 characters; never cut.
    var hero: String
    /// The sub line's forms, longest first: the screen shows the first that fits one body line, else the last.
    var sub: [String]
    /// "10:00", "10:00?" (a hedged timetable time), "10:00 UK" (the timetable's own zone).
    var eventTime: String
    var title: String
    /// The short place (at most 14 characters, cut at a word); nil when unknown.
    var place: String? = nil
    /// "Piccadilly: severe delays +1"; nil while every line is on good service (critique C1).
    var status: String? = nil
    /// The status is an alert: drawn with the warning glyph and never dropped.
    var statusAlert = false
    /// "Platform 6 · King's Cross 09:35", "Stop F · 09:43" (critique C2: only with `flagLeavePlatform`).
    var platform: String? = nil
    /// "Apple Maps · 09:35", "TfL · 09:23": the oldest checked time of everything on the card (critique C3); nil when there
    /// is no route.
    var source: String? = nil
    /// The leave time on the phone's clock ("09:41", "9:41am"); nil for cards whose answer is not a leave time (late, on the
    /// way, there, no travel time). The Kept row reads "Leave 09:41".
    var leaveClock: String? = nil
    /// The leave time itself (critique B8: leave-now can rebuild the card instead of replaying it).
    var leaveAt: Date? = nil
    /// Critique B8: the absolute form a re-show sends ("Leave by 09:41" over "14 min walk"; on the way "Arrive 09:58" over
    /// "for 10:00" instead of the minutes left); nil = the card's own hero / sub.
    var reshowHero: String? = nil
    var reshowSub: [String]? = nil
    /// What follows the hero in the model-facing summary ("by 09:41", "arrive 10:06", "14 min walk"). Never a title, a
    /// place or an origin.
    var summaryTail = ""

    // MARK: Text that is not the frame

    /// The sub form a v1 plate shows: the first that fits one body line of the plate (v1 wraps body text), else the last.
    var legacySub: String? {
        let table = LensWidthTable.current
        return sub.first { table.fits($0, .body, in: LensWidthTable.plateWidth) } ?? sub.last
    }

    /// "10:00 ML lecture · Bush House" (v1 and the walking layout read the trip as one line).
    var tripLine: String {
        eventTime + " " + title + (place.map { " · " + $0 } ?? "")
    }

    /// The v1 form (renderers, estimators, an overflowing v2 frame): the hero, the sub and the trip, with the source. An
    /// alert status takes the trip's line: the v1 plate draws two lines and an alert is never dropped (design §2.1), so a
    /// v1 fallback never loses it.
    var legacyAnswer: LensContent {
        let second = statusAlert ? (status ?? tripLine) : tripLine
        return .answer(hero: hero, lines: [legacySub, second].compactMap { $0 },
                       provenance: source.map { LensProvenance(glyph: .checkmarkCircle, text: $0, isMemoryDisclosure: false) })
    }

    /// The "Lens shows" line the model gets (critique B9: a card he did not ask for is mentioned only if he asks).
    var lensShowsSummary: String {
        (kind == .asked ? "leave card from the phone: " : "leave card from the phone (mention it only if asked): ")
            + "\"" + hero + "\"" + (summaryTail.isEmpty ? "" : " — " + summaryTail)
    }

    /// The History card ("Leave in 5 min · by 09:41 · 14 min walk").
    var historySummary: String {
        ([hero] + sub.prefix(1)).joined(separator: " · ")
    }

    /// Every string the card can show (the local lens text log).
    var visibleStrings: [String] {
        ([hero, sub.first, eventTime, title, place, status, platform, source] as [String?]).compactMap { $0 }
    }

    /// The card's words (the TTL input; its life is fixed at 60 s anyway).
    var weightText: String { visibleStrings.joined(separator: " ") }

    /// Critique B8: the card a re-show sends: nothing relative that may be minutes old (the clock in place of "Leave in 5
    /// min", the event time in place of "6 min left").
    var reshowed: LensLeave {
        guard reshowHero != nil || reshowSub != nil else { return self }
        var out = self
        out.hero = reshowHero ?? hero
        out.sub = reshowSub ?? sub
        out.reshowHero = nil
        out.reshowSub = nil
        return out
    }
}

// MARK: - W2 leave-now L14: the resting frame's leave variant (design §6.9 with critique B8, B10, C4)

/// The leave card as leave-now offers it to the resting `Mic off · Talk` frame (LensController.restingLeave).
struct RestingLeave: Equatable, Sendable {
    var card: LensLeave
    /// The trip's hashed key (never a title): with the card's kind, the variant's id.
    var tripKey: String
    /// Critique C4: leave-now's own motion query says he is still. No motion source runs on the resting frame, so otherwise
    /// the card is laid out Moving.
    var still = false
}

extension IdleStartPolicy {
    /// `idle:leave:<tripKey>:<kind>`. No clock in it, so a re-decision with the same card never re-sends.
    static func leaveFrameId(tripKey: String, kind: LensLeave.Kind) -> String {
        RestingVariantKind.leave.idPrefix + tripKey + ":" + kind.rawValue
    }

    /// The leave variant (design §6.9 with critique B10): the card, no note, Talk primary and Done secondary.
    static func leaveFrame(_ leave: RestingLeave, lift: Double) -> LensFrame {
        variantFrame(id: leaveFrameId(tripKey: leave.tripKey, kind: leave.card.kind), content: .leave(leave.card), lift: lift,
                     rail: variantRail(.leave))
    }
}
