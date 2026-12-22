// Wave 2 cloud bridge (docs/wave2/cloud-bridge-design.md §5.5-§5.10, §9 case 31; crits B1, B2, B4, B8, S8, S9, S23;
// wave-2 build plan step P8c): the conversation's side of Aster's machine.
//
// - HandsLensHost: machine cards go up only while the lens is up (`.available`), through `presentAppCard` (results,
//   failures, Stopped, Offline) or LensController.presentDecisionCard (questions, OKs, the undo window), never through
//   presentRouterAppCard: a machine card writes no History card of its own words, sets no "save that" ground (a web
//   result never becomes a note) and never restarts a display he dismissed (crit B1). The context's "Lens shows" line
//   names a result or failure card by its board number, never its words (crit B7). The L9 note goes on the card that
//   is up (crit S8); the undo window's Cancel counts as showing only while the lens shows that card with its Cancel and
//   the mic is open (crit B2).
// - HandsConversationHost: B8's side-talk reading, the History record now and the ask lines, History cards, and the
//   late result's aside in the conversation the job was asked in (crit S9).
// - The readings the coordinator decides on (live, quiet, side talk within 60 s, off the record, the camera running);
//   AppModel+Hands adds the wear.
// - Voice: the stop and resume phrases are parsed with the coordinator's context ("stop everything" once per utterance:
//   the model's stop_everything for the same words may have stopped first); the held-approval deny check (B4) runs from
//   handleWearerTranscript before its echo and side-talk returns, so r2's declined-turn path (+Addressing
//   handleDeclinedTranscript) and Aster's own echo (+SelfSpeech, next phone build merge) are covered too; the declined
//   path keeps its parse calls without the hands context.
// Nothing here has run against aster-api with the lane, the bridge, the phone or the glasses [HW].

import Foundation

extension ConversationController: HandsLensHost {
    var handsLensAvailable: Bool {
        guard let lc = lensController, !lensHeldByProbe else { return false }
        return lc.availability == .available
    }

    /// The age of the app card on the lens (crit S2); a machine decision card is not an answer he is reading.
    var handsLensCardAge: Double? {
        guard let lc = lensController, lc.hasCardUp, !lc.decisionCardUp, let sent = lc.cardSentAt else { return nil }
        return max(0, now - sent)
    }

    var handsDecisionCardUp: Bool { lensController?.decisionCardUp ?? false }

    var handsFrameOnLens: String? {
        guard let lc = lensController, lc.hasCardUp else { return nil }
        return lc.mirror?.frame.id
    }

    /// int-next-4 fix-up (the lens check's nit): the frame on the lens only while it is the card slot's frame the glasses
    /// acknowledged (`LensController.acknowledgedCardId`), as the "Lens shows" line reads it.
    var handsFrameShown: String? {
        guard let id = handsFrameOnLens, lensController?.acknowledgedCardId == id else { return nil }
        return id
    }

    func presentHandsCard(_ card: HandsCard, replacingWork: String?, expectSpeech: Bool) async -> LensToolResult {
        await presentHandsCard(card, task: nil, replacingWork: replacingWork, expectSpeech: expectSpeech)
    }

    /// Crit B7: a result or failure card carries machine text (the result's fields, the bridge's own words), so the
    /// context's "Lens shows" line names it by its board number, never quotes it (HandsProjection.lensShows).
    func presentHandsCard(_ card: HandsCard, task: Int?, replacingWork: String?, expectSpeech: Bool) async -> LensToolResult {
        // Crit B1: only while the lens is up; presentAppCard would restart a display he dismissed.
        guard handsLensAvailable, let lc = lensController else { return .notSent(.lensOff) }
        let rail = LensRail(voiceState.stateWord ?? .micOff, primary: card.primary, secondary: card.secondary)
        let named = HandsProjection.lensShows(card.kind, task: task)
        if replacingWork == nil, !expectSpeech {
            return await lc.presentAppCard(card.content, rail: rail, visual: card.visual, named: named)
        }
        return await lc.presentAppCard(card.content, rail: rail, replacingWork: replacingWork, expectSpeech: expectSpeech,
                                       visual: card.visual, named: named)
    }

    func presentHandsDecision(_ card: HandsCard, until: Date?, task: Int?) async -> LensToolResult {
        guard let lc = lensController, !lensHeldByProbe else { return .notSent(.lensOff) }
        let rail = LensRail(voiceState.stateWord ?? .micOff, primary: card.primary, secondary: card.secondary)
        return await lc.presentDecisionCard(card.content, rail: rail, until: until, task: task)
    }

    func clearHandsCard(_ frameId: String) {
        lensController?.clearCard(id: frameId, reason: "hands")
    }

    /// Crit B2: the undo card is the frame on the lens, its rail offers Cancel (not Speaking · Stop) and the mic is open.
    func handsCancelShowing(_ frameId: String) -> Bool {
        guard handsLensAvailable, let frame = lensController?.mirror?.frame, frame.id == frameId,
              let rail = frame.rail, rail.primary == .cancel, rail.word != .micOff else { return false }
        return gate?.isOpen == true
    }

    /// Crit S8: the note goes on this card when it is the one on the lens (once per card).
    func handsFlashNote(_ text: String, on frameId: String) -> Bool {
        guard handsFrameOnLens == frameId, let lc = lensController else { return false }
        return lc.flashCardNote(text)
    }
}

extension ConversationController: HandsConversationHost {
    /// B8: a wearer-started response for the current input item, which the model already answered as side talk.
    func handsIsSideTalkResponse(_ responseId: String?) -> Bool {
        guard let item = currentInputItemId, sideTalkItemIds.contains(item) else { return false }
        return Self.isWearerOrigin(tools.origins.origin(of: responseId))
    }

    var handsConversationId: UUID? { history?.currentId }

    var handsConversationStartedAt: Date? { history?.current?.startedAt }

    /// The do_task ask's archive line (the history track's RECENT CONVERSATION), while this conversation holds it.
    func handsAskLineId(callId: String) -> UUID? { recentContext.askLines[callId] }

    func handsAppendHistoryCard(kind: String, summary: String, sent: Bool, visual: HistoryVisual?, journalPrivate: Bool) {
        guard !offRecord else { return }
        history?.appendCard(kind: kind, summary: summary, sent: sent, visual: visual, journalPrivate: journalPrivate)
    }

    /// Crit S9: a result that came after its conversation ended, as an aside in that conversation's archive (right
    /// behind its ask when its line id is known); needs the archive open, refused off the record by the archive. Only
    /// into a transcript the archive still holds: a conversation he deleted from History (or cleared, or that was never
    /// archived) has none, and an append would open it again, so recall would bring the deleted conversation back with
    /// the machine's "Found:" line (the rule the history track's held asides follow, recentDropHeld).
    func handsArchiveLateResult(conversation: UUID, startedAt: Date, line: MemoryTranscriptLine, after: UUID?) -> Bool {
        guard experience.flagRecentContext, let learner = memoryLearner, learner.isActive,
              learner.archive.transcript(conversation) != nil else { return false }
        return learner.asideAppended(conversation: conversation, startedAt: startedAt, line: line, after: after)
    }

    /// Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 3): the do_task ask is of a private turn in RECENT
    /// CONVERSATION's own log (its words: "Privately, …", a line a forward request carries; or a "Keep that private."
    /// that already means it). Later marks reach the coordinator from `recentNoteWearer` (`noteCallsPrivate`).
    func handsCallIsPrivate(_ callId: String) -> Bool { recentContext.log.isPrivateAsk(callId: callId) }

    /// Quality 25 Oct r3 final fix-up (the final skeptic's should-fix 1): a private machine job's board line is a private
    /// ask of this conversation's log and a private call of its journal, as a private turn's do_task is. A job made again
    /// ("retry_<id>") is no call of the model's, so neither knew it: its result record went into the journal in clear,
    /// with his request as its query, and the reply that gave it was a clear line in the log and the archive.
    func handsNotePrivateCall(_ callId: String) {
        recentNotePrivateCall(callId)
        history?.journal?.notePrivateCall(callId)
    }
}

extension ConversationController {
    // MARK: Wiring (AppModel+Hands; the hosted tests)

    /// The coordinator's view of this conversation: the router's hooks, the lens, the memory side and the readings
    /// (AppModel adds the wear to them).
    func handsConnect(_ hands: HandsCoordinator) {
        tools.hands = hands
        hands.lens = self
        hands.conversation = self
        hands.readings = { [weak self] in self?.handsReadings() ?? HandsConversationReadings() }
    }

    func handsReadings() -> HandsConversationReadings {
        var r = HandsConversationReadings()
        r.conversationLive = phase == .live
        r.quiet = appliedQuiet
        r.sinceSideTalk = lastSideTalkAt.map { max(0, now - $0) }
        r.offRecord = offRecord
        r.conversationStartedAt = history?.current?.startedAt
        // W2 capture (the c8 fix-up): a capture's camera stage is the camera running too.
        r.cameraBusy = lookActive || captureCameraStage
        return r
    }

    // MARK: Voice (design §5.7; crits B4, S23)

    /// The machine's stop and resume phrases, as the coordinator allows them now.
    var handsCommandContext: HandsCommandContext { tools.hands?.voiceCommandContext ?? .none }

    /// Crit B4: a whole-utterance "cancel", "stop", "no", "wait"… while a send waits in its undo window denies it on the
    /// phone. Side talk or not: a deny is the safe side.
    @discardableResult
    func handsDenyHeldApproval(_ text: String) -> Bool {
        guard let hands = tools.hands, hands.denyHeldApprovalByVoice(text) else { return false }
        log.log("conv_voice_command", data: ["command": "hands_undo_deny"])
        return true
    }

    /// "Stop everything" and "resume the machine" (parsed only with the hands context, from an addressed turn). The
    /// model's own reply to the turn is cancelled; the phone says the line.
    func performHandsCommand(_ command: VoiceCommand) {
        guard let hands = tools.hands else { return }
        switch command {
        case .stopEverything:
            // One utterance, one stop: when the model's stop_everything for these words stopped first, its "Stopped
            // everything." is neither cut nor said twice (and stopAll sends and shows nothing more).
            let again = hands.stopInFlight
            if !again { stopSpeaking(source: .voice) }
            hands.stopAll(source: .voice)
            if !again { sayPhoneLine(HandsVoice.stoppedLine, reason: HandsReason.stopAll) }
        case .resumeMachine:
            stopSpeaking(source: .voice)
            hands.resumeMachine()
            sayPhoneLine(HandsVoice.resumedLine, reason: HandsReason.resumeMachine)
        default:
            break
        }
    }
}
