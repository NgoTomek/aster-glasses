// ConversationController: lens actions, voice commands, glasses directives, lens events,
// the ToolRouter host and the §8.6 context block (LENS_EXPERIENCE.md §6.2, §6.3, §4.2,
// §4.4, §8.3-§8.6; plan P3-5, P3-7, P3-8, D4). Owner: P3.
//
// "Pinch makes Aster quieter" (§6.2): one pinch is one action; lens-local actions (Done,
// Hide, Next, More, Got it, End list, Sources, Last card) are LensController's (P2); the
// rest arrive here. Voice equivalents (§6.3) come from the wearer's own transcript
// (VoiceCommandParser, whole utterances only); the model also answers them per its prompt.
// Context (§8.6, D4): `session.update{instructions: base + "## Context…"}` when the context
// changes (<= 150 tokens). Without base instructions (older server) one system-role context
// item is sent per change instead. Responsive round (fast-reply, 27 Oct): a change goes at the
// first free floor once it has settled (1 s, or at once when it came with his turn or a reply
// that is over), or right before the phone's own create; a change that only ended something
// (the card leaving, a task given) goes once per turn of his (`ContextSendRule`).
// Patch M4 (docs/visuals-m4/SPEC.md §4.5, §4.6; BUILD_PLAN P3, owner V): picture commands by voice and by the
// lens buttons (Zoom · Smaller · Bigger · Close · Prev): the zoom ladder (Visual/PictureZoom.swift), next / prev
// through the picture set, a text card made "bigger" (hero only), the magnifier behind `flagMagnifier`, and the
// double-next guard (`PictureLookup.notePhonePictureCommand` / `phoneMayRun`). Each view logs
// `picture_view {level, index, of, w, h, ms, sent}`; a refusal logs `picture_view {refused}`.
// Nothing here is hardware-verified.

import CoreGraphics
import Foundation

extension ConversationController {
    // MARK: The wearer's Stop

    /// Quality 25 Oct r3 landing fix-up (the turn-taking check's should-fix): the wearer's Stop, whichever way he gives it:
    /// a pinch or the band (`handle(lensAction: .stop)`), a spoken "stop" (`perform(voiceCommand: .stop)`), the Home
    /// screen's Stop (`AppModel.stopFromPhone`), and the Live Activity's Stop or the Shortcut "Stop Aster talking"
    /// (`AppModel.intentStop`). One step for all four: an owed result reply or phone line goes before it can speak, or one
    /// sent within the expect-speech window is cancelled (Build A, STABILITY_SPEC §3.3, T4; not gated on the channel:
    /// `ToolRouter.cancelPendingDelivery`), and so does what an echo would owe again, a model reply the server cut at
    /// Aster's own echo and a result the echo guard cut (seam 4's rule: `wearerStoppedAt`); then the speech stops. The
    /// phone's and the Lock Screen's Stops called `stopSpeaking` alone, so the cut answer, or the result, still came back
    /// 1-3 s after them. A memo recording is the lens and voice paths' own first step (the phone has its own memo Stop).
    func wearerStop(source: ActionSource) {
        tools.cancelPendingDelivery(reason: source.rawValue)
        addOns.wearerStoppedAt = now   // Quality 25 Oct r3 landing: never a reply cut at its echo after it
        stopSpeaking(source: source)
    }

    // MARK: Lens actions (forwarded by LensController through AppModel)

    /// Non-lens-local actions forwarded by LensController (Talk, Pause, Stop, Cancel, Save,
    /// Not now, Undo, Forget, Try again, Retry mic, I see it).
    func handle(lensAction action: LensAction, frameId: String, source: ActionSource) {
        log.log("conv_lens_action", data: ["action": .string(action.rawValue), "frame_id": .string(frameId),
                                           "source": .string(source.rawValue), "state": .string(voiceState.logName)])
        // Patch M4 wear fix: a pinch (lens or band) is the wearer wearing the glasses (Talk reports itself in talk()).
        if source == .lens || source == .band, action != .talk { onWearerActivity?("pinch_" + action.rawValue, false) }
        // Wave 2 capture C8 (critique B4): a capture card's Add, Cancel, picks and Undo (its `e_` frames), and the Looking
        // card's Cancel in the capture's camera stage, are the capture's, by frame id, before the look, search and memory
        // paths below (+Capture `routeCaptureLensAction`).
        if routeCaptureLensAction(action, frameId: frameId, source: source) { return }
        switch action {
        case .talk:
            Task { @MainActor in await self.talk(source: Self.talkSource(for: source)) }
        case .retryMic:
            Task { @MainActor in await self.talk(source: .retryMic) }
        case .tryAgain:
            if phase == .offline || callDead || phase == .off {
                Task { @MainActor in await self.talk(source: .tryAgain) }
            } else if !tools.retryFailed(frameId: frameId) {
                // Not the failed card's own Try again (or it expired): a plain Talk.
                Task { @MainActor in await self.talk(source: .tryAgain) }
            }
        case .pause:
            pauseMic(cause: Self.pauseCause(for: source))
        case .stop:
            // Build A D7: Stop while a voice memo records ends the memo (Aster is silent then).
            if memoStopIfRecording(.lensStop) { return }
            // Build A (STABILITY_SPEC §3.3, T4) and seam 4: what Aster was about to say goes too (`wearerStop`).
            wearerStop(source: source)
        case .cancel:
            // Routed by what the wearer SEES: Reconnecting (a warm Talk whose channel is late, or a real
            // reconnect), where Cancel must withdraw the pending mic open (T1). Since Patch M2 K8 a slow cold
            // start shows Connecting, whose Pause withdraws the Talk.
            if case .reconnecting = voiceState {
                cancelConnecting()
            } else if lookActive {
                // Cancel on the Looking card (primary): the camera stops at once (vision spec §9.4).
                cancelLook(source: source.rawValue)
            } else {
                tools.cancelSearch(source: source.rawValue)
            }
        case .save:
            Task { @MainActor in await self.tools.saveOffer(cardId: frameId) }
        case .notNow:
            tools.declineOffer(cardId: frameId)
        case .undo:
            Task { @MainActor in await self.tools.undoLast() }
        case .forget:
            Task { @MainActor in await self.tools.forgetShown(cardId: frameId) }
        case .done:
            // Done on the OFFLINE problem card: the wearer gives up (§4.1 OFFLINE · Done).
            if phase == .offline { end(cause: .offlineGaveUp) }
        case .confirmSeen:
            onConfirmSeen?(frameId)
        case .goQuiet:
            setQuiet(true, source: source)
            // From the soft-speech suggestion card: the card has done its job.
            if frameId.hasPrefix("a_") { lensController?.clearCard(id: frameId, reason: "go_quiet") }
        case .speak:
            setQuiet(false, source: source)
        case .hide, .next, .more, .gotIt, .endList, .sources, .lastCard:
            break   // lens-local (P2)
        case .approve, .decline:
            break   // pairing setup frames and hands cards only; AppModel+Pairing and AppModel+Hands consume them
        case .update:
            // Memory v2 "Update this?" card (MEMORY_SPEC §5.4): replace the old note (Undo restores it).
            Task { @MainActor in _ = await self.tools.vaultLensAction(.update, frameId: frameId) }
        case .record:
            // Build A voice memo (owner M, ConversationController+Memo.swift).
            memoLensRecord(frameId: frameId, source: source)
        case .choiceA, .choiceB:
            // Build A choice buttons (owner L, ConversationController+Choices.swift).
            choicePicked(action == .choiceA ? 0 : 1, frameId: frameId, source: source)
        case .open:
            // Build B Activity panel (owner T, ConversationController+Tasks.swift).
            openNewestTask(frameId: frameId, source: source)
        case .zoomIn:
            Task { @MainActor in await self.runPictureCommand(.zoomIn, source: source) }
        case .zoomOut:
            Task { @MainActor in await self.runPictureCommand(.zoomOut, source: source) }
        case .bigger:
            Task { @MainActor in await self.runPictureCommand(.bigger, source: source) }
        case .close:
            Task { @MainActor in await self.runPictureCommand(.close, source: source) }
        case .prev:
            Task { @MainActor in _ = await self.pictureStep(-1, source: source) }
        case .add:
            break   // Wave 2 capture: routed to the capture run above (C8); only a capture card carries Add
        }
    }

    /// Every LensController event (AppModel should route them all here; see the P3 hand-off).
    func handle(lensEvent: LensControllerEvent) {
        switch lensEvent {
        case .action(let action, let frameId, let source):
            handle(lensAction: action, frameId: frameId, source: source)
        case .availabilityChanged:
            // Quiet needs the lens: it falls back to voice while the lens is away (DISCRETION_SPEC §1).
            applyDiscretion(reason: "lens_availability")
            pushSnapshot()
            // FIX_PLAN §4.3 item 1: tell the model before it decides ("Lens: off. Put key items in
            // your spoken answer; do not call show_card."), without the 1 s debounce.
            contextTask?.cancel()
            contextTask = nil
            sendContextNow()
            // Patch M2 C7 (I-C2): no card tools while the display is lost; back when it returns.
            applyLensHonesty(reason: "availability")
            // Wave 2 capture C8 (critique M12; CAP-3): a result held for the lens's return goes up, or a parked item comes
            // back once.
            captureLensAvailable()
        case .cardCleared(let frameId, let reason):
            lastCardLines = []
            log.log("conv_card_cleared", data: ["frame_id": .string(frameId), "reason": .string(reason)])
            // A failed search / look card that leaves the lens takes its Try again with it.
            tools.retryCardCleared(frameId)
            // Wave 2 capture C8: an undecided capture card that left waits on the phone (Forget everything drops it); the
            // reading card's Hide keeps the read going.
            captureCardCleared(frameId: frameId, reason: reason)
            if reason == "new_topic" { lookTopicChanged() }
            // Done is lens-local (P2); on the OFFLINE problem card it means the wearer gives up.
            if phase == .offline, reason == "done" { end(cause: .offlineGaveUp) }
            scheduleContextUpdate()
        case .cardChanged(let frameId, let reason):
            // Next / More / Got it / back / skip moved the card, or a card whose send had timed out
            // reached the lens late (s1025 r3 T6, "late_ok"): the model's "Lens shows" must
            // match before the wearer's next words ("the second one", "save that"), so the
            // context goes now, without the 1 s debounce and whatever the floor (the fast-reply
            // fix-up: he may say them over Aster).
            log.log("conv_card_changed", data: ["frame_id": .string(frameId), "reason": .string(reason)])
            sendUrgentContext()
        case .firstLossThisWear:
            // Once per wear: "Lens is off for now; I'll keep talking." Later losses are silent.
            // With the mic closed nothing is spoken (G2): the line waits for the next Talk.
            // r2 (Critique MUST-9): said only while the lens is still down, once the loss has lasted 3 s; a line dropped
            // before it was said does not use up the wear's announcement (+Addressing `toolRouterScriptedLineDropped`).
            guard !lensLossSpoken, phase == .live || isConnectingOrReconnecting else { return }
            lensLossSpoken = true
            if gate.isOpen, phase == .live, channelOpen {
                sayLensLossLine(reason: "lens_lost")
            } else {
                lensLossLineHeld = true
            }
            scheduleContextUpdate()
        }
    }

    /// Lines held while the mic was closed, said after the wearer's next Talk (like held results).
    func speakHeldLines() {
        guard phase == .live, channelOpen else { return }
        if lensLossLineHeld {
            lensLossLineHeld = false
            if LensLineCause.state(lensController?.availability ?? .idle) == .holds {
                sayLensLossLine(reason: "lens_lost_held")
            } else {
                rearmLensLossLine(why: "held_cause_gone")
            }
        }
        if let n = heldSpokenNotice, let spoken = n.spoken {
            heldSpokenNotice = nil
            sayNotice(spoken, id: n.id, reason: "notice_held:" + n.id)
        }
    }

    /// A new wear began (glasses donned): once-per-wear lines may be spoken again (§4.4).
    func resetWear() {
        softSpeech.resetWear()
        lensLossSpoken = false
        lensLossLineHeld = false
        heldSpokenNotice = nil
        noticesSpoken.removeAll()
    }

    static func talkSource(for source: ActionSource) -> TalkSource {
        switch source {
        case .lens: return .lensPinch
        case .band: return .bandTalk
        case .phone: return .phoneApp
        case .liveActivity: return .liveActivity
        case .intent: return .shortcut
        case .voice, .timer, .system: return .lensPinch
        }
    }

    static func pauseCause(for source: ActionSource) -> PauseCause {
        switch source {
        case .lens, .band: return .userPinch
        case .voice: return .userVoice
        case .phone: return .phone
        case .liveActivity: return .liveActivity
        case .intent: return .intent
        case .timer, .system: return .systemSession
        }
    }

    // MARK: Voice commands (§6.3)

    /// `words`: the transcript the command came from; `sideTalk`: r2's declined path runs it (a quieting command in words
    /// the model declined). Only the capture's stop rule reads them (W2 capture C10's fix-up); a command run without words
    /// (tests) passes neither.
    func perform(voiceCommand command: VoiceCommand, words: String? = nil, sideTalk: Bool = false) {
        // Patch M2 (FIX_PLAN G; audit voice V13): every phone-handled command is counted.
        log.log("voice_cmd", data: ["command": .string(command.rawValue),
                                    "lens": .string(lensController?.availability == .available ? "on" : "off")])
        switch command {
        case .stop:
            if memoStopIfRecording(.voice) { return }
            let wasSpeaking = asterSpeaking   // W2 capture C10: read before the stop below
            wearerStop(source: .voice)
            // "never mind" / "stop" while the camera runs errs on the side of stopping it (§9.4).
            cancelLook(source: "voice_stop")
            // Responsive round (bg-search, 27 Oct): and the searches of the request he is on say nothing when they land
            // (they run on and their cards go up: a Stop is a speech stop, T4).
            tools.silenceCurrentAsk(reason: "voice_stop")
            // Wave 2 capture C10 (critique m20): a capture stops only in its camera stage, or while its own card is the lens's
            // and Aster was silent: a "stop" meant for another answer never drops the read. The c10 fix-up: and only as C2's
            // gate lets a cancel, never for side talk (the card and its item stay).
            captureVoiceStop(asterWasSpeaking: wasSpeaking, words: words, sideTalk: sideTalk)
        case .cancelTool:
            let wasSpeaking = asterSpeaking
            cancelLook(source: "voice")
            tools.cancelSearch(source: "voice")
            // W2 capture C10: as for stop (design §2.3).
            captureVoiceStop(asterWasSpeaking: wasSpeaking, words: words, sideTalk: sideTalk)
        case .undo: Task { @MainActor in await self.tools.undoLast() }
        case .pause: pauseMic(cause: .userVoice)
        case .next:
            // Patch M4: with a picture up, "next" moves through the picture set (once per turn with the model's).
            if pictureOnLensNow()?.setIndex != nil {
                Task { @MainActor in _ = await self.pictureStep(1, source: .voice) }
            } else {
                lensController?.perform(.next, source: .voice)
            }
        case .skip:
            // Checklist / steps: advance without marking done (§5.5).
            if lensController?.skipItem() != true { lensController?.perform(.next, source: .voice) }
        case .done:
            if case .checklist? = lensController?.mirror?.frame.content {
                lensController?.perform(.gotIt, source: .voice)
            } else {
                lensController?.perform(.done, source: .voice)
            }
        case .back:
            // Patch M4: with a picture up, "back" / "prev" is the previous picture.
            if pictureOnLensNow()?.setIndex != nil {
                Task { @MainActor in _ = await self.pictureStep(-1, source: .voice) }
            } else if lensController?.pageBack() != true {
                // Previous page / step of the card on the lens (§5.6: there is no Back button).
                log.log("conv_voice_command_unsupported", data: ["command": "back", "reason": "no_previous_page"])
            }
        case .repeatStep, .whatsNext, .whatsLeft:
            Task { @MainActor in _ = await self.lensController?.showAgain() }
        case .showAgain:
            // Patch M2 C5 (FIX_PLAN rank 16; audit voice V8): the kept card (I-V3), else the card cleared
            // < 2 min ago, else the newest finished task's stored result.
            showAgainOnLens()
        case .readIt:
            break   // the model reads the card; the only time card text is spoken (§6.3)
        case .hideLens:
            lensController?.hideLens(source: .voice)
            scheduleContextUpdate()
        case .showLens:
            // Patch M2 review: "show it" / "bring it back" are short and ambiguous: never the deliberate reconnect
            // (the automatic rules decide); "turn the lens on" / "lens on" are explicit and keep it.
            let explicit = VoiceCommandParser.isExplicitLensOn(currentTurnUtterance?.text ?? "")
            lensController?.showLens(source: .voice, deliberate: explicit)
            scheduleContextUpdate()
        case .lensOn:
            voiceLensOn()
        case .lensStatus:
            voiceLensStatus()
        case .record:
            voiceRecord()
        case .stopRecording:
            voiceStopRecording()
        case .attention:
            // Patch M2 C2: a bare "Aster" is a call for attention: the listening earcon; running work is never cancelled.
            // r2 contract change (Critique MUST-8, point 16): one ack per turn, and the model's own reply to the bare
            // name is cancelled when that is safe (+Addressing); otherwise its "Yes?" stands.
            answerBareName()
        case .look:
            voiceLook()
        case .forgetConversation: forgetThisConversation()
        case .thatsAll: enterStandby(reason: .voicePause)
        case .endAster: end(cause: .userVoice)
        case .goQuiet: setQuiet(true, source: .voice)
        case .speakAgain: setQuiet(false, source: .voice)
        case .zoomIn: Task { @MainActor in await self.runPictureCommand(.zoomIn, source: .voice) }
        case .zoomOut: Task { @MainActor in await self.runPictureCommand(.zoomOut, source: .voice) }
        case .bigger: Task { @MainActor in await self.runPictureCommand(.bigger, source: .voice) }
        case .closePicture: Task { @MainActor in await self.runPictureCommand(.close, source: .voice) }
        case .panLeft: Task { @MainActor in await self.runPictureCommand(.pan(.left), source: .voice) }
        case .panRight: Task { @MainActor in await self.runPictureCommand(.pan(.right), source: .voice) }
        case .panUp: Task { @MainActor in await self.runPictureCommand(.pan(.up), source: .voice) }
        case .panDown: Task { @MainActor in await self.runPictureCommand(.pan(.down), source: .voice) }
        // Wave 2 cloud bridge (design §5.7): parsed only with the coordinator's hands context (ConversationController+Hands).
        case .stopEverything, .resumeMachine: performHandsCommand(command)
        }
    }

    // MARK: Glasses directives (§4.2, §4.4)

    func handle(directive: GlassesDirective) {
        switch directive {
        case .pauseConversation(let cause):
            pauseMic(cause: cause)
        case .sessionResumedShowTalk:
            // `.started` after a system pause: the PAUSED frame with Talk, never Listening (§4.2).
            pushSnapshot(force: true)
        case .endConversation(let cause):
            endAfterEndingNotice(cause: cause)
        case .lensLost, .lensRestored:
            scheduleContextUpdate()
        case .batteryLow(let percent):
            notice = PhoneNotice(id: "battery_low", channel: .status, phoneText: "Glasses battery low (\(percent) %).", spoken: nil)
        case .notice(let n):
            notice = n
            guard let spoken = n.spoken, !noticesSpoken.contains(n.id), phase == .live, channelOpen else { break }
            noticesSpoken.insert(n.id)
            if Self.endingNoticeIds.contains(n.id) {
                // The session ends right after this line (thermal / battery): it is said even with
                // the mic closed, and the end waits for it (bounded).
                endNoticeRequestedAt = now
                tools.speak(spoken, reason: "notice:" + n.id)
            } else if gate.isOpen {
                sayNotice(spoken, id: n.id, reason: "notice:" + n.id)
            } else {
                // Nothing is spoken into a paused session (G2): the line waits for the next Talk.
                heldSpokenNotice = n
            }
        case .talkRequested(let source):
            Task { @MainActor in await self.talk(source: source) }
        case .talkWithdrawn(let source):
            // Build B (owner G, ConversationController+GlassesStart.swift): the voice-invocation
            // hand-off timed out; the Talk it requested must not open the mic afterwards.
            withdrawTalk(source: source)
        }
    }

    /// Notices that are immediately followed by the end of the session (§4.4 error table).
    static let endingNoticeIds: Set<String> = ScriptedLinePolicy.endingNoticeIds

    /// Ends for a glasses directive. When its ending notice was just asked to speak (thermal,
    /// battery), the mic closes now and the end waits until that line has played (at most 6 s),
    /// so the wearer hears why Aster stopped.
    /// r2 follow-up (renewal skeptic): the wait belongs to the conversation, not to one call. A renewal swap inside it
    /// (the notice on its way is said on the new call, review #1, #11) used to skip the end: the mic was already closed,
    /// so the conversation sat in standby until the warm timeout.
    func endAfterEndingNotice(cause: EndCause) {
        guard let asked = endNoticeRequestedAt, now - asked < 2, phase == .live, channelOpen else {
            endNoticeRequestedAt = nil
            return end(cause: cause)
        }
        endNoticeRequestedAt = nil
        if gate.isOpen {
            closedAs = .standby
            gate.close(.ended)
        }
        let conversation = conversationSeq
        let started = now
        log.log("conv_end_after_notice", data: ["cause": .string(cause.rawValue)])
        Task { @MainActor [weak self] in
            while let self, conversation == self.conversationSeq, self.phase == .live, self.now - started < 6 {
                let settled = self.now - started > 0.8 && !self.responseActive && !self.asterSpeaking
                    && !self.tools.createOwed && !self.tools.phoneLineInFlight
                if settled { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard let self, conversation == self.conversationSeq else { return }
            self.end(cause: cause)
        }
    }

    // MARK: Context block (§8.6, D4)

    /// A line of the context block may have changed. Responsive round (fast-reply, 27 Oct): nothing goes from here. The
    /// change is owed; it goes at the first free floor once the changes have settled (1 s, or the floor was busy since
    /// the last one), if `ContextSendRule` lets it (only one that ended something waits for his next turn), or right
    /// before the phone's own create (`flushContext(.create)`, whatever the rule).
    func scheduleContextUpdate() {
        guard phase == .live, channelOpen else { return }
        contextBook.owed = true
        contextBook.heldTurn = nil
        contextBook.changedAt = now
        waitToSendContext()
    }

    /// Responsive round (fast-reply): a change he is looking at (his own paging, a card that reached the lens late, the
    /// `cardChanged` event). Fix-up (the fast-reply skeptic's should-fix 3): at once, whatever the floor, as before this
    /// round: "Lens shows" must match before his next words ("the second one", "save that"), and he may say them over
    /// Aster. A send costs a cache miss only to the reply that reads it, and that reply needs it.
    func sendUrgentContext() {
        guard phase == .live, channelOpen else { return }
        contextTask?.cancel()
        contextTask = nil
        contextBook.trigger = ContextTrigger.urgent.rawValue
        sendContextNow()
    }

    /// Looks again every 0.1 s until the owed context went or turned out unchanged.
    private func waitToSendContext() {
        contextTask?.cancel()
        let gen = generation
        contextTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, let waiting = self?.contextStillWaits(generation: gen), waiting else { return }
            }
        }
    }

    private func contextStillWaits(generation gen: Int) -> Bool {
        guard gen == generation else { return false }
        return flushContext(.settled)
    }

    enum ContextTrigger: String {
        /// The changes settled and the floor is free.
        case settled
        /// One he is looking at, at once whatever the floor (`sendUrgentContext`).
        case urgent
        /// Right before the phone's own create, which reads it.
        case create
    }

    /// Responsive round (fast-reply): sends the owed context if it may go now (`ContextSendRule`): never while he or Aster
    /// speaks or a reply runs. Returns true while it still waits.
    @discardableResult
    func flushContext(_ trigger: ContextTrigger) -> Bool {
        guard contextBook.owed, phase == .live, channelOpen else { return false }
        let t = now
        guard contextFloorFree(beforeCreate: trigger == .create, at: t) else {
            contextBook.busyAt = t
            return true
        }
        // The changes settle for 1 s, unless the floor was busy since the last one: then they came with his turn or a
        // reply, which is over now.
        if trigger == .settled, let changed = contextBook.changedAt,
           t - changed < ContextSendRule.settle, (contextBook.busyAt ?? 0) < changed {
            return true
        }
        let lastBusy = max(contextBook.busyAt ?? 0, turnSpeechEndedAt ?? 0, speechEndedAt ?? 0)
        let quietFor = t - lastBusy
        // A change that only ended something, held for this turn, is not built again until something could let it go.
        // Fix-up (the fast-reply skeptic's must-fix 1): the phone's own create never holds it: its reply reads what is
        // current, and his next reply the same prompt, cached.
        if trigger != .create, let held = contextBook.heldTurn, held == wearerTurnCount,
           quietFor < ContextSendRule.quietSend {
            return true
        }
        let keys = contextKeys(buildContext())
        let change = ContextSendRule.change(full: keys.full, rest: keys.rest, card: keys.card, lastFull: lastContextKey,
                                            lastRest: contextBook.lastRestKey, lastCard: contextBook.lastCard)
        guard change != .none else {
            contextBook.owed = false
            contextBook.heldTurn = nil
            return false
        }
        guard trigger == .create || lastContextKey == nil
            || ContextSendRule.mayGo(change, sentTurn: contextBook.sentTurn, turn: wearerTurnCount,
                                     quietFor: quietFor) else {
            contextBook.heldTurn = wearerTurnCount
            return true
        }
        contextBook.trigger = trigger.rawValue
        sendContextNow()
        return false
    }

    /// Nobody is speaking and no reply runs, 600 ms after his end of speech (`ResultFloor`'s rule without the look and the
    /// memo). Right before the phone's own create the router already waited for the rest; his grace does not apply.
    func contextFloorFree(beforeCreate: Bool, at t: Double) -> Bool {
        guard phase == .live, channelOpen, !wearerSpeaking, !responseActive, !asterSpeaking else { return false }
        if beforeCreate { return true }
        if let ended = turnSpeechEndedAt, t - ended >= 0, t - ended < ResultFloor.speechGrace { return false }
        return true
    }

    /// The change keys of a context block: the whole block (`full`), the same without "Lens shows" and the Tasks lines
    /// (`rest`), and those lines' parts (`card`: what ended since the last send, and what is news).
    func contextKeys(_ context: ConversationContext) -> (full: String, rest: String, card: ContextCardPart) {
        var key = context
        // Change detection ignores the running seconds and the minute; time refreshes every 10 min.
        key.now = Date(timeIntervalSince1970: (now / 600).rounded(.down) * 600)
        // Build B: the task board's ids / states / opened flags too, so a newer task finishing while an
        // older one runs still refreshes the model's Tasks lines (the running seconds stay out).
        key.pending = (tools.searchQuery ?? "") + "|" + tools.taskSignature
        // Patch M5 (SPEC §5.4): the key holds the schedule line even when the budget dropped it from the block.
        let full = key.changeKey()
        key.lensShows = nil
        key.pending = nil
        let card = ContextCardPart(lensShows: context.lensShows, tasks: tools.taskStateCodes,
                                   other: (tools.searchQuery ?? "") + "|" + tools.machineSignature)
        return (full, key.changeKey(), card)
    }

    /// Patch M2 C5: "show that again" (pure order in `ShowAgainPlan`).
    func showAgainOnLens() {
        let kept = lensTaskCards?.reshowLastKept() ?? false
        Task { @MainActor in
            var lastShown = false
            if !kept { lastShown = await self.lensController?.showAgain() ?? false }
            let newest = (kept || lastShown) ? nil : (self.tools.reshowNewestResult() ? "stored" : nil)
            let plan = ShowAgainPlan.decide(keptReshown: kept, lastCardShown: lastShown, newestResultTaskId: newest)
            self.log.log("show_again", data: ["plan": .string(Self.planName(plan))])
        }
    }

    static func planName(_ plan: ShowAgainPlan) -> String {
        switch plan {
        case .keptCard: return "kept"
        case .lastCard: return "last_card"
        case .storedResult: return "stored_result"
        case .nothing: return "nothing"
        }
    }

    /// Patch M2 C13 (founder item b): "User: <name>." / "Home: <city>." in every context, and the ask-once
    /// line while the name is unknown (marked as asked once it has gone out).
    func profileContextLines() -> [String] {
        let x = experience
        let ask = ProfileContext.shouldAsk(name: x.profileName, askedBefore: x.profileNameAsked,
                                           askedThisConversation: addOns.profileAskedThisConversation)
        return ProfileContext.lines(name: x.profileName, city: x.profileCity, home: x.profileHome, askName: ask)
    }

    func buildContext() -> ConversationContext {
        let tz = TimeZone.current
        let uses24 = !(DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current) ?? "H").contains("a")
        // LensController's line already carries the mic route ("Lens: on. Mic: glasses.").
        let micLine: String?
        switch (lensController, options?.audioConfig) {
        case (.some, _), (nil, nil), (nil, .c4?): micLine = nil   // C4 never runs a conversation (D3)
        case (nil, .c1?), (nil, .c2?): micLine = "Mic: glasses."
        case (nil, .c5?): micLine = "Mic: earbuds."
        }
        // W2 leave-now L9 (docs/wave2/leave-now-design.md §4.1, critique A4): the latched "Leave:" line, with its title and
        // place only with Memory on and on the record (the schedule line's gate); masked with the block in `sendContextNow`.
        let leave = addOns.leaveLine?(Date(), experience.memoryEnabled && !offRecord)
        return ConversationContext(
            now: Date(), timeZone: tz, unitsLine: ConversationContext.unitsLine(locale: .current, uses24Hour: uses24),
            nearCity: experience.location == .cityOnly ? nearCity : nil,
            lensLine: lensController?.lensContextLine ?? LensOffSpeech.contextLine,
            micLine: micLine,
            lensShows: lensController?.lensShowsSummary,
            pending: tools.pendingLine(now: now),
            // Memory v2: masked lines on the vault path; nothing while off the record (§5.6). With
            // `flagMemoryContextItems` the used notes travel as appended items instead (§4.5).
            memoryLines: experience.memoryEnabled && !offRecord && !(memoryOnVault && experience.flagMemoryContextItems)
                ? tools.memoryLines(timeZone: tz) : [],
            // s1023 history (critique point 5): no Background when RECENT CONVERSATION carries earlier conversations.
            background: recentBackground(),
            modeLine: AddressingRules.modeLine(strict: experience.strictMode),
            discretionLines: DiscretionPolicy.contextLines(quiet: appliedQuiet, privateToLens: experience.privateToLens),
            // Build A device context (owner Q, ConversationController+DeviceContext.swift).
            deviceLines: deviceContextLines(),
            profileLines: profileContextLines(),
            // Patch M5 Step 6: the timetable / calendar line (masked with the whole block in `sendContextNow`).
            scheduleLine: experience.memoryEnabled && !offRecord ? addOns.scheduleLine?(Date()) : nil,
            // s1023 history (R6): "History: every conversation is kept…" (outside the budget).
            historyLine: recentHistoryLine(),
            // Not urgent, the first line the budget drops; urgent, outside the budget (ConversationContext.render).
            leaveLine: leave?.text, leaveUrgent: leave?.urgent ?? false,
            // Wave 2 capture C10 (critique M6): the phone's capture, while Add from camera and Seeing are on (outside the
            // budget).
            capabilityLines: captureCapabilityLines())
    }

    /// The context now, only when what the model sees changed. Called directly whatever the floor and the turn (a new
    /// call's first, quiet mode with its modality change, the lens going on or off with its tools), and by
    /// `flushContext` once the rule lets an owed change go.
    func sendContextNow() {
        guard phase == .live, channelOpen else { return }
        let context = buildContext()
        let keys = contextKeys(context)
        let why = contextBook.trigger ?? "now"
        contextBook.trigger = nil
        guard keys.full != lastContextKey else {
            contextBook.owed = false
            contextBook.heldTurn = nil
            return
        }
        let change = ContextSendRule.change(full: keys.full, rest: keys.rest, card: keys.card, lastFull: lastContextKey,
                                            lastRest: contextBook.lastRestKey, lastCard: contextBook.lastCard)
        // MG2 (review fix): no sealed value in the context block (e.g. a memory card's text).
        let text = tools.redactSealed(context.render(), path: "context")
        // r2: every new call (cold, reconnect, rotation, the renewal's standby) resets the key before its first send.
        let firstOfCall = lastContextKey == nil
        lastContextKey = keys.full
        lastContextSentAt = now
        // Responsive round (fast-reply): nothing is owed any more; the call's first context is no turn's send.
        contextBook = ContextSendBook(lastRestKey: keys.rest, lastCard: keys.card, busyAt: contextBook.busyAt)
        if !firstOfCall { contextBook.sentTurn = wearerTurnCount }
        let event: RealtimeClientEvent
        if let base = baseInstructions, !base.isEmpty {
            // r2 (Critique MUST-6): the phone's addressing block replaces the server's trailing one.
            event = .sessionUpdate(session: ["instructions": .string(
                AddressingRules.sessionInstructions(base: base, context: text, strict: experience.strictMode))])
        } else {
            event = .systemText(text)
        }
        do { try realtime.sendEvent(event) } catch {
            log.log("rt_send_error", data: ["type": .string(event.type), "error": .string(String(describing: error))])
            return
        }
        // Responsive round (fast-reply): why it went now, what changed (card: only "Lens shows" or the Tasks lines), and
        // the turn of his it went in (codes and counts only).
        log.log("conv_context", data: ["tokens": .int(ConversationContext.estimateTokens(text)),
                                       "mode": .string(baseInstructions == nil ? "system_item" : "instructions"),
                                       "why": .string(firstOfCall ? "first" : why), "change": .string(change.rawValue),
                                       "turn": .int(wearerTurnCount)])
        // r2 (Critique point 19): without base instructions the addressing block goes once per call, as its own item.
        if baseInstructions?.isEmpty ?? true { sendAddressingItemOncePerCall(newCall: firstOfCall) }
        // Patch M2 C13: the ask-the-name line went out: asked on this install (kept for this conversation).
        if context.profileLines.contains(ProfileContext.askNameLine), !addOns.profileAskedThisConversation {
            addOns.profileAskedThisConversation = true
            addOns.markProfileNameAsked?()
        }
    }
}

// MARK: - Patch M4 picture commands (SPEC §4.3-§4.6; BUILD_PLAN P3, owner V)

/// The picture on the lens now, as the commands see it.
struct PictureOnLens {
    /// The picture's own image (a `pic:` entry, a fact card's image or a magnifier photo).
    var base: LensImageRef
    var state: PictureViewState
    /// 0-based index into `PictureLookup.set`, when the picture belongs to it.
    var setIndex: Int?
    /// The content on the lens.
    var content: LensContent
    /// The card to restore when the wearer leaves a view that did not start from the picture set.
    var previous: LensContent?
    var magnifier = false
}

extension ConversationController {
    /// What is on the lens for `VoiceCommandParser.parse(_:picture:)` (SPEC §4.5). Owner R's transcript handler
    /// passes it (Step 6); without it no picture command parses and every utterance goes to the model as before.
    var pictureCommandContext: PictureCommandContext {
        var c = PictureCommandContext()
        c.magnifier = magnifierMayStart
        guard let lc = lensController, lc.hasCardUp, let content = lc.mirror?.frame.content else { return c }
        c.cardUp = true
        if let on = pictureOnLensNow(), on.state.level != .card {
            c.pictureUp = true
            c.zoomed = on.state.level >= .zoom2
            c.magnifier = false
        } else if let big = PictureLookup.shared.biggerCard, big.shown == content {
            // A text card made "bigger": "smaller" / "close" bring the card back.
            c.pictureUp = true
        }
        return c
    }

    /// The turn key of the double-next guard (SPEC §4.5): the realtime input item of the wearer's turn. Owner R's
    /// ToolDelegate passes the same key to `PictureLookup.decideModelCommand(_:turn:)` (Step 6).
    var pictureTurnKey: String {
        if let id = currentInputItemId ?? currentTurnUtterance?.itemId { return id }
        if let t = turnStartedAt { return "t" + String(Int(t * 1000)) }
        return ""
    }

    /// "zoom in" with no picture may start the magnifier (SPEC §4.6): flag on, a camera, look on, nothing running.
    var magnifierMayStart: Bool {
        MagnifierPolicy.mayStart(flag: experience.flagMagnifier, pictureUp: false,
                                 cameraReady: camera != nil && experience.glassesCamera && experience.flagGlassesCamera,
                                 captureBusy: look != nil || camera?.inFlight == true)
    }

    /// The picture on the lens: the picture card, a phone view (full / zoom / magnifier) or a fact card's image.
    func pictureOnLensNow() -> PictureOnLens? {
        guard let lc = lensController, lc.hasCardUp, let content = lc.mirror?.frame.content else { return nil }
        let lookup = PictureLookup.shared
        switch content {
        case .pictureView(let v, _):
            guard let s = lookup.viewSession, s.state == v else { return nil }
            return PictureOnLens(base: s.base, state: v, setIndex: s.setIndex, content: content, previous: s.previous,
                                 magnifier: s.magnifier)
        case .picture(_, _, let image, let index, let of):
            let inSet = lookup.set.map { $0.items.indices.contains(index - 1) && $0.items[index - 1].image.key == image.key } ?? false
            return PictureOnLens(base: image, state: PictureViewState(level: .picture, index: index, of: of),
                                 setIndex: inSet ? index - 1 : nil, content: content)
        case .fact(_, _, _, let image?):
            return PictureOnLens(base: image, state: PictureViewState(level: .card, index: 1, of: 1), setIndex: nil,
                                 content: content, previous: content)
        default:
            return nil
        }
    }

    /// A zoom-ladder command from the voice or a lens button (SPEC §4.5).
    func runPictureCommand(_ command: PictureZoom.Command, source: ActionSource) async {
        guard let lc = lensController else { return }
        let lookup = PictureLookup.shared
        let moving = lc.lensMode == .moving
        // A text card made "bigger": smaller / close bring it back; nothing else applies.
        if let big = lookup.biggerCard, lc.hasCardUp, lc.mirror?.frame.content == big.shown {
            if command == .zoomOut || command == .close {
                lookup.biggerCard = nil
                _ = await presentPhoneCard(big.previous, origin: big.origin, signature: "bigger_back", level: "card")
            } else {
                logPictureRefused(command, reason: "max_level", source: source)
            }
            return
        }
        guard let on = pictureOnLensNow() else {
            if command == .zoomIn, magnifierMayStart {
                await magnifierZoomIn(source: source)
            } else if command == .bigger {
                await biggerTextCard(moving: moving, source: source)
            } else {
                logPictureRefused(command, reason: "no_picture", source: source)
            }
            return
        }
        // "zoom in" past full screen right after the picture went up: its larger copy may still be on its way.
        if command == .zoomIn || command == .bigger, on.state.level >= .full, !on.magnifier {
            await lookup.waitForZoomSource(on.base, seconds: 1.0)
        }
        guard let size = lookup.sourceSize(forKey: on.base.key) else {
            logPictureRefused(command, reason: "no_source", source: source)
            return
        }
        // Review fix: the crop / clamp / pan use the box the lens draws (552 × 388 under the stacked rail, less lift).
        let outcome = PictureZoom.apply(command, to: on.state, sourceWidth: size.width, sourceHeight: size.height,
                                        moving: moving, saliency: lookup.saliency(forKey: on.base.key),
                                        boxHeight: PictureLookup.viewBoxHeight(.full, lift: lookup.lensLift))
        // Patch M4 review fix (SPEC §4.5): the phone's claim on this turn is recorded before the awaited send.
        if case .view(let next) = outcome, source == .voice {
            lookup.notePhonePictureCommand(turn: pictureTurnKey, index: next.index, of: next.of)
        }
        switch outcome {
        case .refused(let reason, let note):
            logPictureRefused(command, reason: reason, source: source, note: note != nil)
        case .leave:
            await leavePicture(on, source: source)
        case .view(let next):
            if next.level <= .picture {
                if on.magnifier { await leavePicture(on, source: source) } else { await backToPicture(on) }
            } else {
                await showPictureView(next, of: on)
            }
        }
    }

    /// next (+1) / prev (-1) through the picture set (SPEC §4.5, §6.2). Returns false when no set picture is up.
    @discardableResult
    func pictureStep(_ delta: Int, source: ActionSource) async -> Bool {
        let lookup = PictureLookup.shared
        guard let lc = lensController, let on = pictureOnLensNow(), let index = on.setIndex, let set = lookup.set else {
            return false
        }
        let turn = pictureTurnKey
        if source == .voice, !lookup.phoneMayRun(turn: turn) {
            // The model's `show_image next` already moved the picture in this turn (runN2 09:57:56).
            log.log("picture_cmd_dedup", data: ["side": "phone", "action": .string(delta > 0 ? "next" : "prev")])
            return true
        }
        guard let target = set.neighbour(of: index, delta: delta) else {
            log.log("picture_view", data: ["refused": .string(delta > 0 ? "no_next" : "no_prev"), "index": .int(index + 1),
                                           "of": .int(set.items.count), "source": .string(source.rawValue)])
            if source == .voice { lookup.notePhonePictureCommand(turn: turn, index: index + 1, of: set.items.count) }
            return true
        }
        // Patch M4 review fix (SPEC §4.5): the phone claims this turn's move BEFORE any await, so a model
        // `show_image next` that runs while the lens send below is suspended is dropped, not run as well.
        if source == .voice { lookup.notePhonePictureCommand(turn: turn, index: target + 1, of: set.items.count) }
        var moved = false
        if on.state.level == .picture, let paging = lc.paging, paging.kind == "picture" {
            // The paged picture card: the lens pages by itself (the bitmap was pre-rendered when the picture went up).
            if delta > 0, paging.position + 1 < paging.total {
                lc.perform(.next, source: source)
                moved = true
            } else if delta < 0, paging.position > 0 {
                moved = lc.pageBack()
            }
            // Review fix: lens-local paging moves the set's position too (a later model next / again reads it).
            if moved, var paged = lookup.set {
                paged.position = target
                lookup.set = paged
            }
        }
        if !moved { moved = await presentPictureCard(from: target) }
        if moved {
            lookup.prepareViews(at: target)
            scheduleContextUpdate()
        }
        // The send failed: the claim is corrected to the picture still on the lens.
        if source == .voice, !moved { lookup.notePhonePictureCommand(turn: turn, index: index + 1, of: set.items.count) }
        return true
    }

    /// One send of the pre-rendered bitmap for `state` (SPEC §4.3).
    private func showPictureView(_ state: PictureViewState, of on: PictureOnLens) async {
        let lookup = PictureLookup.shared
        guard let lc = lensController, let ref = lookup.viewImage(base: on.base, state: state) else {
            log.log("picture_view", data: ["refused": "render", "level": .string(state.level.rawValue)])
            return
        }
        let content = LensContent.pictureView(state, image: ref)
        var card = ValidatedCard(kind: .fact, content: content, pages: [], trimmed: [], sourceTextRemoved: false,
                                 correctedHero: nil, signature: "picture_view:" + ref.key,
                                 visibleCharacters: CardValidator.visibleCharacters(content))
        card.origin = .picture
        card.visual = .picture
        let started = Date()
        let wasStarting = lc.availability == .starting
        let result = await lc.present(.valid(card))
        let ms = Date().timeIntervalSince(started)
        // Patch M4 review fix: only the transport time feeds the p50 step-down (not the display start-up wait).
        lookup.recordSend(sent: result.sent,
                          attempted: PictureSendAttempt.counts(sent: result.sent, lensAvailable: lc.availability == .available),
                          seconds: result.sent && !wasStarting ? result.sendSeconds : nil)
        if result.sent {
            lookup.viewSession = PictureViewSession(base: on.base, state: state, setIndex: on.setIndex,
                                                    previous: on.previous, magnifier: on.magnifier)
            lastCardLines = []
            scheduleContextUpdate()
        }
        log.log("picture_view", data: ["level": .string(state.level.rawValue), "index": .int(state.index), "of": .int(state.of),
                                       "w": .int(ref.width), "h": .int(ref.height), "ms": .double(ms * 1000),
                                       "sent": .bool(result.sent), "magnifier": .bool(on.magnifier),
                                       "reason": result.reason.map { .string($0.rawValue) } ?? .null])
    }

    /// From a full-screen / zoom view back to the picture card (or the card the view started from).
    private func backToPicture(_ on: PictureOnLens) async {
        let lookup = PictureLookup.shared
        if let index = on.setIndex, lookup.set != nil {
            _ = await presentPictureCard(from: index)
        } else if let previous = on.previous {
            _ = await presentPhoneCard(previous, origin: .tool, signature: "picture_back", level: "card")
        } else {
            await leavePicture(on, source: .system)
        }
    }

    /// Close on the picture: the lens goes back to its resting screen (the dashboard / the state frame).
    private func leavePicture(_ on: PictureOnLens, source: ActionSource) async {
        PictureLookup.shared.viewSession = nil
        if let previous = on.previous, on.state.level >= .full, !on.magnifier {
            _ = await presentPhoneCard(previous, origin: .tool, signature: "picture_back", level: "card")
            return
        }
        lensController?.clearCard(id: nil, reason: "picture_close")
        log.log("picture_view", data: ["level": "closed", "source": .string(source.rawValue), "magnifier": .bool(on.magnifier)])
        scheduleContextUpdate()
    }

    /// The picture set as one paged picture card from `start` (as `show_image` puts it up).
    @discardableResult
    func presentPictureCard(from start: Int) async -> Bool {
        let lookup = PictureLookup.shared
        guard var set = lookup.set, let lc = lensController else { return false }
        let pages = set.contents(from: start)
        guard let first = pages.first, case .picture(_, _, let image, let index, let total) = first else { return false }
        var card = ValidatedCard(kind: .fact, content: first, pages: pages, trimmed: [], sourceTextRemoved: false,
                                 correctedHero: nil, signature: "picture:" + image.key,
                                 visibleCharacters: CardValidator.visibleCharacters(first))
        card.origin = .picture
        card.visual = .picture
        let started = Date()
        let wasStarting = lc.availability == .starting
        let result = await lc.present(.valid(card))
        let ms = Date().timeIntervalSince(started)
        // Patch M4 review fix: only the transport time feeds the p50 step-down (not the display start-up wait).
        lookup.recordSend(sent: result.sent,
                          attempted: PictureSendAttempt.counts(sent: result.sent, lensAvailable: lc.availability == .available),
                          seconds: result.sent && !wasStarting ? result.sendSeconds : nil)
        if result.sent {
            lookup.viewSession = nil
            set.position = start
            lookup.set = set
            lookup.installed = (start, lc.cardSentAt)
            lastCardLines = CardText.lines(of: first)
        }
        log.log("picture_view", data: ["level": "picture", "index": .int(index), "of": .int(total), "w": .int(image.width),
                                       "h": .int(image.height), "ms": .double(ms * 1000), "sent": .bool(result.sent)])
        return result.sent
    }

    /// A phone-built card (a restored card, a "bigger" text card) through `present`.
    private func presentPhoneCard(_ content: LensContent, origin: LensOrigin, signature: String, level: String) async -> Bool {
        guard let lc = lensController else { return false }
        var card = ValidatedCard(kind: .fact, content: content, pages: [], trimmed: [], sourceTextRemoved: false,
                                 correctedHero: nil, signature: signature,
                                 visibleCharacters: CardValidator.visibleCharacters(content))
        card.origin = origin
        let result = await lc.present(.valid(card))
        if result.sent {
            lastCardLines = CardText.lines(of: content)
            scheduleContextUpdate()
        }
        log.log("picture_view", data: ["level": .string(level), "sent": .bool(result.sent)])
        return result.sent
    }

    /// "bigger" on a text card: its hero alone (SPEC §4.5); "smaller" / "close" bring the card back.
    private func biggerTextCard(moving: Bool, source: ActionSource) async {
        guard let lc = lensController, lc.hasCardUp, let content = lc.mirror?.frame.content,
              let hero = PictureBigger.hero(of: content) else {
            logPictureRefused(.bigger, reason: "no_hero", source: source)
            return
        }
        if moving {
            logPictureRefused(.bigger, reason: "moving", source: source, note: true)
            return
        }
        let big = LensContent.answer(hero: hero, lines: [], provenance: nil)
        let lookup = PictureLookup.shared
        if await presentPhoneCard(big, origin: .tool, signature: "bigger:" + hero, level: "bigger") {
            lookup.biggerCard = BiggerCard(shown: big, previous: content, origin: .tool)
        }
    }

    /// SPEC §4.6 (behind `flagMagnifier`): one glasses photo, 2× saliency crop, tone, full screen.
    private func magnifierZoomIn(source: ActionSource) async {
        guard let lc = lensController, let camera, experience.flagMagnifier else { return }
        if lc.lensMode == .moving {
            logPictureRefused(.zoomIn, reason: "moving", source: source, note: true)
            return
        }
        // LookGuard rule 7 (#231): at least 2 s between a camera stop and the next start.
        if let stop = camera.lastStopAt, now - stop < 2 {
            logPictureRefused(.zoomIn, reason: "camera_settle", source: source)
            return
        }
        guard await camera.checkPermission() == .granted else {
            logPictureRefused(.zoomIn, reason: "camera_not_allowed", source: source)
            return
        }
        let started = Date()
        let still: CapturedStill
        do { still = try await camera.captureOnce() } catch {
            logPictureRefused(.zoomIn, reason: "capture_failed", source: source)
            return
        }
        guard let ref = await Magnifier.install(still) else {
            logPictureRefused(.zoomIn, reason: "decode", source: source)
            return
        }
        let lookup = PictureLookup.shared
        let state = MagnifierPolicy.firstView(sourceWidth: ref.width, sourceHeight: ref.height,
                                              saliency: lookup.saliency(forKey: ref.key))
        log.log("magnifier", data: ["capture_ms": .double(Date().timeIntervalSince(started) * 1000),
                                    "w": .int(ref.width), "h": .int(ref.height), "level": .string(state.level.rawValue)])
        let on = PictureOnLens(base: ref, state: state, setIndex: nil, content: .pictureView(state, image: ref),
                               previous: nil, magnifier: true)
        await showPictureView(state, of: on)
    }

    private func logPictureRefused(_ command: PictureZoom.Command, reason: String, source: ActionSource, note: Bool = false) {
        // Patch M4 review fix (SPEC §4.4): a refusal that carries a note shows it on the lens ("When you stop").
        var shown = false
        if note, let text = PictureRefusalNote.text(reason: reason) { shown = lensController?.flashCardNote(text) ?? false }
        log.log("picture_view", data: ["refused": .string(reason), "command": .string(PictureBigger.name(command)),
                                       "source": .string(source.rawValue), "note": .bool(note), "note_shown": .bool(shown)])
    }
}
