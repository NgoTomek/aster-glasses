// ConversationController: the ordered phone-intent chain (Wave 2 leave-now L9 follow-up; schedule.json shared infra #5 and
// the +Events / +ToolDelegate rows of its conflict matrix). App-only.
//
// Each +Events trigger point makes one call, `runPhoneIntentChain`: a real tool call streamed, the reply's first words
// (after r2's scripted-line guard) and the turn's transcript. The entries are asked in PhoneIntentChain's order (meeting
// brief, day brief, calendar, capture, leave, the weather and time card), each at its own trigger points, until one claims
// the wearer turn (ToolRouter.notePhoneIntent): one claim per turn. Each entry keeps its own guards (the turn's words,
// addressed, the reply's audio and origin, the lens). A feature that joins fills its case in the three switches below
// (ask, match, hold) instead of editing three +Events sites. Wave 2 capture C10 filled the capture entry's three cases.
// - `phoneIntentClaimant(of:)`: the claim query (fast-answers' exclusion list). It only reads: nothing is claimed, kept or
//   logged, and the leave card's trip comes from the read-only hook, so his ask's in-place update is never disturbed.
// - `phoneCardHold(responseId:)`: the responseDone fallback skips, one OR in the chain's order.
// Nothing here is hardware-verified.

import Foundation

extension ConversationController {
    // MARK: The chain

    /// The one call each +Events trigger point makes.
    func runPhoneIntentChain(_ trigger: PhoneIntentTrigger) {
        PhoneIntentChain.run(at: trigger, claimed: { tools.phoneIntentDone(turn: wearerTurnCount) },
                             ask: { askPhoneIntentEntry($0, at: trigger) })
    }

    private func askPhoneIntentEntry(_ entry: PhoneIntentEntry, at trigger: PhoneIntentTrigger) {
        switch entry {
        case .meetingBrief, .dayBrief:
            break   // slots: the feature adds its one call here
        case .calendar:
            maybeHandleCalendarIntent(trigger: trigger.rawValue)
        case .capture:
            maybeHandleCaptureIntent(trigger: trigger.rawValue)   // Wave 2 capture C10 (+Capture)
        case .leave:
            maybePresentLeaveIntentCard(trigger: trigger.rawValue)
        case .phoneIntentCard:
            maybePresentPhoneIntentCard()
        }
    }

    // MARK: The claim query

    /// Would any entry claim `utterance`? A voice command first, then the entries in the chain's order, each by the parser it
    /// matches with (the leave card's needs the trip ahead). Phrase level: a switch or the turn's state (addressed, the
    /// reply's audio, the lens) can still keep an entry from acting. nil: the model answers it.
    func phoneIntentClaimant(of utterance: String, at now: Date = Date()) -> PhoneIntentClaimant? {
        let picture = pictureCommandContext
        return PhoneIntentChain.claimant(of: utterance,
                                         voiceCommand: { VoiceCommandParser.parse($0, picture: picture) != nil },
                                         matches: { phoneIntentEntryMatches($0, $1, at: now) })
    }

    private func phoneIntentEntryMatches(_ entry: PhoneIntentEntry, _ utterance: String, at now: Date) -> Bool {
        switch entry {
        case .meetingBrief, .dayBrief:
            return false   // slots: the feature adds its parser here
        case .calendar:
            return CalendarVoice.parse(utterance) != nil
        case .capture:
            return captureClaims(utterance)   // Wave 2 capture C10: its phrase, while Add from camera is on
        case .leave:
            return leaveIntentAhead(in: utterance, at: now) != nil
        case .phoneIntentCard:
            return PhoneIntentCards.intent(utterance, city: nearCity) != nil
        }
    }

    // MARK: The fallback skips

    /// The entry whose phone card holds this turn, first in the chain's order (no spoken-number, spoken or remainder card
    /// goes over it); nil = none. responseDone logs its `fallbackReason`.
    func phoneCardHold(responseId: String?) -> PhoneIntentEntry? {
        PhoneIntentChain.fallbackHold { phoneCardHolds($0, responseId: responseId) }
    }

    private func phoneCardHolds(_ entry: PhoneIntentEntry, responseId: String?) -> Bool {
        switch entry {
        case .meetingBrief, .dayBrief:
            return false   // slots: the feature adds its hold here
        case .calendar:
            // Track cal (Critique m19): this turn's agenda is on its way or up, or the reply is the phone's calendar line.
            if calendarAgendaUpThisTurn { return true }
            if case .phone(let why)? = tools.origins.origin(of: responseId) { return CalendarSpeech.isPhoneLine(why) }
            return false
        case .capture:
            // Wave 2 capture C10 (design §5.3, cal m19's analogue): this turn's capture card, or the phone's capture line.
            return captureCardHolds(responseId: responseId)
        case .leave:
            // W2 leave-now L9 (critique G): the leave card he asked for this turn (a reply's "9:41" would cover it).
            return tools.leaveIntentUp(turn: wearerTurnCount)
        case .phoneIntentCard:
            return false   // the weather and time card holds no fallback (as before the chain)
        }
    }
}
