// ConversationController: the leave-now voice path (Wave 2 leave-now L9; docs/wave2/leave-now-design.md §4.1-§4.3 with its
// Critique A5, B11, B12, G and the cal critique's B1). App-only.
//
// "When should I leave?" in a glasses conversation, against today's server (no new wire field, route or tool):
// - The context block carries the latched "Leave:" line (buildContext in +Controls, from `addOns.leaveLine`), so the
//   model answers from it, with no search.
// - The card he asked for goes up as the reply starts (`maybePresentLeaveIntentCard`, the leave entry of the phone-intent
//   chain, +IntentChain): at the same two trigger points and under the same guards as the phone's weather and time card
//   (the reply's audio, an addressed turn, this turn's own words, a wearer reply, once per turn), after the calendar intent
//   and before the weather and time card. His words are matched against the trip ahead (`LeaveVoice.intent`); the
//   chain's claim query matches them the same way through a read-only hook (`leaveIntentAhead`). The turn is claimed
//   before any await, so a model `show_card`, the card
//   fallback and the weather and time card arriving meanwhile see it. The card is the plan the model was given (critique
//   B11), in the line's own clock, a phone card (origin provider, Done) like the agenda; History gets its title-free
//   summary. A refresh follows for a plan more than 3 min old (bounded at 3.5 s by LeaveNowController); a move of 2 min
//   or more updates the card in place, once, and only while it is still the lens's card.
// - The model's `quick_search` for the trip is answered by the phone's maps (`toolRouterLeaveAnswer`, asked first in
//   ToolRouter.startQuick, critique B12): no 4-9 s web search without an origin. When the model searched before saying a
//   word, the card goes up from here (design §4.3), claimed with the answer.
// - Quiet mode: the reply is text, so the phone puts no card up (as for weather); it still answers the search.
// - L12, the card he did not ask for (design §6.9 with critique A1-A3, B9, B13): `leaveSurfaceParts` is the conversation's
//   half of the surface (the floor counts a create owed, a phone line on its way and a running result delivery, B13), and
//   `presentLeaveCard` puts LeaveNowController's proactive card up. In the same main-actor turn as the lens's own checks
//   it refuses the probe's hold, a memo and a busy floor (unless the floor's 30 s hold ran out: the card is silent, A3);
//   the lens's proactive path never restarts a dismissed lens (A2). It says nothing, plays no earcon and asks for no
//   reply; History gets the title-free summary and the model the "mention it only if asked" Lens shows line (B9).
// Nothing here speaks. Logs carry codes only (`leave_voice`, `leave_card`; ToolRouter's `leave_search_shortcut`): never a
// title, a place or his words. With every hook nil (leave-now not wired, L11) nothing here runs. Nothing here is
// hardware-verified.

import Foundation

/// A leave question in this turn's words, with the card he asked for and the phone's time at the ask.
private struct LeaveAsk: Sendable {
    let intent: LeaveIntent
    let card: LeaveAskedCard
    /// When the ask was matched (the update's relative hero is worked out from it at its own send).
    let at: Date
}

extension ConversationController {
    // MARK: The card he asked for (design §4.2)

    /// Called where this turn's transcript lands and at the reply's first words (whichever comes second has both).
    func maybePresentLeaveIntentCard(trigger: String) {
        guard addOns.leaveAskedCard != nil, responseHadAudio, turnAddressed, !tools.phoneIntentDone(turn: wearerTurnCount),
              Self.isWearerOrigin(tools.origins.origin(of: currentResponseId)),
              let ask = leaveQuestion(at: Date()) else { return }
        claimLeaveAsk(ask, trigger: trigger)
    }

    // MARK: The quick_search shortcut (design §4.3, critique B12)

    /// The phone's answer to the model's `quick_search`, asked first in ToolRouter.startQuick. nil: leave-now is not wired
    /// (the search runs as today, nothing is logged).
    func toolRouterLeaveAnswer(query: String) -> LeaveSearchAnswer? {
        guard let answer = addOns.leaveSearchAnswer else { return nil }
        let turn = wearerTurnCount
        // This turn's leave question: decided as the reply started, or matched now (the model searched first).
        let asked = addOns.leave.asked(turn: turn)
        let ask = asked ? nil : leaveQuestion(at: Date())
        let result = answer(query, asked || ask != nil, addOns.leave.onLens(currentCardId: toolRouterCurrentCard()?.id))
        // Design §4.3: the phone answered, so the card goes up now if it is not up yet. Quiet mode: no phone card.
        if result.output != nil, let ask, turnAddressed, !quietTarget, !tools.phoneIntentDone(turn: turn) {
            claimLeaveAsk(ask, trigger: "search")
        }
        return result
    }

    // MARK: The card he did not ask for (design §6.9, critique A1-A3, B13; L12)

    /// The conversation's half of the leave surface (AppModel's surface closure), read in one main-actor turn. The floor is
    /// busy while somebody holds it, while a result could not be delivered, and while a send is about to happen: a create
    /// owed, a phone line on its way or a result delivery running (critique B13).
    func leaveSurfaceParts() -> LeaveConversationParts {
        LeaveConversationParts(
            voice: voiceState,
            floorBusy: LeaveSurface.floorBusy(voice: voiceState, resultFloorFree: toolRouterFloorIsFree(), createOwed: tools.createOwed,
                                              phoneLineInFlight: tools.phoneLineInFlight, deliveryRunning: tools.deliveryRunning),
            memoRecording: memo != nil, heldByProbe: lensHeldByProbe, micOpen: micOpen)
    }

    /// LeaveNowController's proactive card on this conversation's lens (AppModel's `presentCard` hook). Before any await,
    /// in the turn the controller decided in: the probe's hold, a memo (the phone has it, A3) and the floor
    /// (`floorMayBeBusy`: its 30 s hold ran out, so it goes up anyway, silently); then the lens's proactive path checks the
    /// lens itself (only `.available`, nothing it would cover, never a restart, A2). Silent: no speech, no earcon, no reply.
    /// A card that went up goes to History with its title-free summary, and the model's Lens shows line follows.
    func presentLeaveCard(_ card: LensLeave, floorMayBeBusy: Bool) async -> LeavePresentResult {
        guard let lc = lensController else { return .notSent(.lensOff) }
        let parts = leaveSurfaceParts()
        if parts.heldByProbe { return .notSent(.probe) }
        if parts.memoRecording { return .notSent(.memo) }
        if parts.floorBusy, !floorMayBeBusy { return .held(.floor) }
        let content = LensContent.leave(card)
        let rail = LensRail(voiceState.stateWord ?? .micOff, primary: .done)
        let result = LeavePresentResult(await lc.presentProactiveCard(content, rail: rail, origin: .provider))
        guard result.sent else { return result }
        lastCardLines = CardText.lines(of: content)
        history?.appendCard(kind: "leave", summary: card.historySummary, sent: true)
        scheduleContextUpdate()
        return result
    }

    // MARK: The claim query's parser (+IntentChain)

    /// `utterance` as a leave question about the trip ahead, for the phone-intent chain's claim query. The trip comes from
    /// the read-only hook, so his ask and its in-place update are never touched. nil: nothing ahead, leave-now off or not
    /// wired, or not a leave question.
    func leaveIntentAhead(in utterance: String, at now: Date) -> LeaveIntent? {
        guard let card = addOns.leaveLatchedCard?(now) else { return nil }
        return LeaveVoice.intent(utterance, trip: card.trip, place: card.plan?.place, picture: pictureCommandContext)
    }

    // MARK: Shared

    /// This turn's words as a leave question about the trip ahead, with the card he asks for. nil: nothing ahead (or
    /// leave-now off), no words for this turn yet, or not a leave question.
    private func leaveQuestion(at now: Date) -> LeaveAsk? {
        guard let askedCard = addOns.leaveAskedCard, let utterance = currentTurnUtterance,
              utterance.itemId == nil || utterance.itemId == currentInputItemId,
              let card = askedCard(now),
              let intent = LeaveVoice.intent(utterance.text, trip: card.trip, place: card.plan?.place,
                                             picture: pictureCommandContext) else { return nil }
        return LeaveAsk(intent: intent, card: card, at: now)
    }

    /// Claims the turn, synchronously and before any await (the cal critique's B1): the weather and time card will not
    /// go up for it, and, when the lens takes a phone card, the leave card is this turn's (the model's own card for the
    /// same answer is kept off, no fallback card goes over it). Then the card goes up.
    private func claimLeaveAsk(_ ask: LeaveAsk, trigger: String) {
        let turn = wearerTurnCount
        tools.notePhoneIntent(turn: turn)
        addOns.leave.noteAsked(turn: turn, form: ask.intent.form)
        var fields: [String: JSONValue] = ["matched": true, "form": .string(ask.intent.form.rawValue), "trigger": .string(trigger)]
        if let plan = ask.card.plan {
            fields["plan_age_s"] = .int(max(0, Int(ask.card.askedAt.timeIntervalSince(LeaveContext.checkedAt(plan)))))
        }
        guard lensAcceptsFallbackCard, let card = ask.card.lensCard(now: ask.card.askedAt),
              addOns.leave.claimCard(turn: turn) else {
            fields["lens"] = false
            log.log("leave_voice", data: fields)
            return
        }
        tools.noteLeaveIntent(turn: turn)
        fields["lens"] = true
        log.log("leave_voice", data: fields)
        presentAskedLeaveCard(card, ask: ask, turn: turn)
    }

    /// The card he asked for, then (critique B11) the refresh's one in-place update while the card is still up.
    private func presentAskedLeaveCard(_ card: LensLeave, ask: LeaveAsk, turn: Int) {
        let gen = generation
        // Landing nit (merge skeptic, 26 Oct): the update belongs to the conversation, not to one call. A renewal swap during
        // the refresh's wait bumps `generation` and used to drop it; `conversationSeq` moves only when a conversation opens
        // or closes (as endAfterEndingNotice checks it), and `mayUpdate` still needs the card on the lens.
        let conversation = conversationSeq
        Task { @MainActor [weak self] in
            guard let self, gen == self.generation else { return }
            let first = await self.sendLeaveCard(card)
            self.addOns.leave.noteSent(turn: turn, frameId: first.cardId, sent: first.sent)
            self.logLeaveCard(first, update: false)
            // A plan more than 3 min old is refreshed for the ask; nil when it is fresh or the time did not move 2 min.
            guard first.sent, let refresh = self.addOns.leaveRefresh else { return }
            let moved = await refresh()
            guard let moved, conversation == self.conversationSeq else { return }
            // Its relative hero at its own send, on the clock the ask was made with.
            let at = moved.askedAt.addingTimeInterval(max(0, Date().timeIntervalSince(ask.at)))
            guard self.addOns.leave.mayUpdate(turn: turn, currentCardId: self.toolRouterCurrentCard()?.id),
                  let update = moved.lensCard(now: at) else {
                // Done, another card or its 60 s took it off: never brought back.
                self.log.log("leave_card", data: ["kind": "asked", "path": "asked", "update": true, "sent": false, "reason": "gone"])
                return
            }
            let result = await self.sendLeaveCard(update)
            self.addOns.leave.noteUpdated(turn: turn, frameId: result.cardId, sent: result.sent)
            self.logLeaveCard(result, update: true)
        }
    }

    /// As the agenda goes up (+Calendar `presentAgendaCard`): a phone card with Done; its titles stay on the lens and the
    /// phone, History and the model get the title-free summary.
    private func sendLeaveCard(_ card: LensLeave) async -> LensToolResult {
        guard let lc = lensController, !lensHeldByProbe else { return .notSent(.lensOff) }
        let content = LensContent.leave(card)
        let rail = LensRail(voiceState.stateWord ?? .micOff, primary: .done)
        let result = await lc.presentAppCard(content, rail: rail, origin: .provider)
        if result.sent { lastCardLines = CardText.lines(of: content) }
        history?.appendCard(kind: "leave", summary: card.historySummary, sent: result.sent)
        scheduleContextUpdate()
        return result
    }

    private func logLeaveCard(_ result: LensToolResult, update: Bool) {
        log.log("leave_card", data: ["kind": "asked", "path": "asked", "update": .bool(update), "sent": .bool(result.sent),
                                     "reason": result.reason.map { .string($0.rawValue) } ?? .null])
    }
}
