// Wave 2 leave-now L9 follow-up (schedule.json shared infra #5 and its +Events / +ToolDelegate rows): the ordered
// phone-intent chain, pure.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests and the macOS lens preview tool, so it names nothing from
// LeaveNow/Logic: each entry's parser comes in as a closure).
//
// Some of his asks the phone answers itself as the reply starts: the calendar frame (track cal), the leave card (leave-now)
// and the weather and time card (Patch M4); wave 2's meeting brief, day brief and capture join them. One chain decides
// them all, in one order, so a feature adds one entry instead of editing three call sites:
// - The order (`PhoneIntentEntry`, declaration order): meeting brief, day brief, calendar, capture, leave, phone intent card.
//   Voice commands run before it (each entry's parser refuses an utterance a voice command claims, critique m17).
//   Today calendar, capture (Wave 2 capture C10), leave and the phone intent card are wired; the two briefs are slots
//   their features fill.
// - Three trigger points (+Events), one call each: a real tool call streamed, the reply's first words (after r2's
//   scripted-line guard) and the turn's transcript. The calendar's pattern decides at all three; the leave card and the
//   weather and time card need the reply's audio, so a tool call is not their trigger.
// - One claim per turn: the first entry that claims a wearer turn (ToolRouter.notePhoneIntent) is its only one; the
//   entries after it, at that trigger and the turn's later ones, are not asked.
// - The claim query (`claimant`): would any entry claim these words? A voice command first, then the entries in order, by
//   each entry's parser. fast-answers uses it as its exclusion list (it covers capture once capture fills its slot).
// - The responseDone fallback skips: one OR in the same order (`fallbackReason` is the `card_fallback.reason` code).
// Nothing here logs. Nothing here is hardware-verified.

import Foundation

/// Where the chain is asked (+Events): the raw values are the trigger codes the entries log (`calendar_intent.trigger`,
/// `leave_voice.trigger`).
enum PhoneIntentTrigger: String, CaseIterable, Sendable {
    /// A real (not wait_for_user) tool call streamed (`functionCallArgumentsDone`).
    case toolCall = "tool_call"
    /// The reply's first words (the first output transcript delta, after r2's `checkScriptedReply`).
    case reply
    /// The turn's own transcript landed (`handleWearerTranscript`).
    case transcript
}

/// One entry of the chain; the declaration order is the chain's order (pinned by PhoneIntentChainTests).
enum PhoneIntentEntry: String, CaseIterable, Sendable {
    /// Wave 2 meeting brief (slot).
    case meetingBrief = "meeting_brief"
    /// Wave 2 day brief (slot).
    case dayBrief = "day_brief"
    /// Track cal: "pull up my calendar" and calendar questions (ConversationController+Calendar).
    case calendar
    /// Wave 2 capture (slot).
    case capture
    /// Wave 2 leave-now: "When should I leave?" (ConversationController+Leave).
    case leave
    /// Patch M4: weather here, the time and the date (+ToolDelegate `maybePresentPhoneIntentCard`).
    case phoneIntentCard = "phone_intent_card"

    /// The trigger points the entry is asked at.
    var triggers: Set<PhoneIntentTrigger> {
        switch self {
        case .meetingBrief, .dayBrief, .calendar, .capture: return Set(PhoneIntentTrigger.allCases)
        case .leave, .phoneIntentCard: return [.reply, .transcript]
        }
    }

    /// `card_fallback.reason` when this entry's card holds the turn (the calendar's code is its frame's, "agenda").
    var fallbackReason: String { self == .calendar ? "agenda" : rawValue }
}

/// Who would claim an utterance (the claim query).
enum PhoneIntentClaimant: Equatable, Sendable {
    /// A voice command (VoiceCommandParser): it runs before the chain.
    case voiceCommand
    case entry(PhoneIntentEntry)
}

enum PhoneIntentChain {
    /// The chain's order.
    static let order: [PhoneIntentEntry] = PhoneIntentEntry.allCases

    /// The entries asked at `trigger`, in order.
    static func entries(at trigger: PhoneIntentTrigger) -> [PhoneIntentEntry] {
        order.filter { $0.triggers.contains(trigger) }
    }

    /// One trigger point's run: the entries asked in order while the turn is unclaimed. `claimed` is read before each
    /// entry, so the entry that claims the turn (here or at an earlier trigger) is the turn's only claim.
    static func run(at trigger: PhoneIntentTrigger, claimed: () -> Bool, ask: (PhoneIntentEntry) -> Void) {
        for entry in entries(at: trigger) {
            if claimed() { return }
            ask(entry)
        }
    }

    /// The claim query: a voice command first, then the first entry, in order, whose parser matches the words. nil: the
    /// model answers them.
    static func claimant(of utterance: String, voiceCommand: (String) -> Bool,
                         matches: (PhoneIntentEntry, String) -> Bool) -> PhoneIntentClaimant? {
        if voiceCommand(utterance) { return .voiceCommand }
        return order.first { matches($0, utterance) }.map { .entry($0) }
    }

    /// The responseDone fallback skips, one OR in the chain's order: the first entry whose card holds this turn.
    static func fallbackHold(_ holds: (PhoneIntentEntry) -> Bool) -> PhoneIntentEntry? {
        order.first(where: holds)
    }
}
