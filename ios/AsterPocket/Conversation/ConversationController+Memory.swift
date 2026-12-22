// ConversationController: memory v2 in the conversation (docs/memory/MEMORY_SPEC.md §2.5, §4.5,
// §5.6, §6.3, §7.3, §13 F8; docs/memory/BUILD_PLAN.md §6 M2). Owner: M2.
//
// - Addressed lines: only lines the wearer addressed to Aster feed memory (grounding, intent,
//   offers, layer R). `HistoryLine.addressed` is written true on them; nil stays "not addressed".
// - Context: PREFERENCES (pins, `flagMemoryPins`) once at call start and once after a reconnect /
//   rotation; the used notes are re-sent once after a new session inside the same conversation
//   (MG7): as a MEMORY item when `flagMemoryContextItems` is on, else through the context block
//   (today's mechanism, which a reconnect re-sends). Memory never rewrites instructions by itself.
// - "Off the record" (voice or phone; this conversation only): memory tools refuse `off_record`,
//   nothing is injected, History does not keep the conversation, the rail note says `Off record`.
// - Voice "forget everything" never wipes: the lens says `Confirm on your phone`.
// - Layer R (`flagMemoryProactive`) asks the engine, which never fires while tau_inject is unset [M4].
// - S2 (dev logs, counts / ms only): the transcript -> response.created gap (M2). The cache-bust
//   measurement (M1) reads `input_tokens` / `cached_tokens`, which the `response.done` event log
//   now carries, against the `conv_context` updates in the same log.
// Voice acts and layer R run only on the vault path (`memoryPath == .vault`); the legacy 5-note
// path is unchanged. Nothing here logs note text. Nothing here is hardware-verified.

import Foundation

extension ConversationController {
    /// The session's memory path (set from the options at every call).
    var memoryOnVault: Bool { tools.memoryPath == .vault }

    func applyMemorySettings() {
        var m = tools.memorySettings
        m.memoryEnabled = experience.memoryEnabled
        m.suggestions = experience.memorySuggestions
        m.confirmEverySave = experience.memoryConfirmEverySave
        m.readBackWhenLensOff = experience.memoryReadBackWhenLensOff
        m.privateToLens = experience.privateToLens
        m.undoSeconds = experience.undoWindow.seconds
        m.recallCardAtCall = experience.flagRecallCardAtCall
        m.offRecord = offRecord
        // The session's applied options decide: after an old server refused memory:"auto" (the free
        // fallback to v2-nooffer), the engine leaves auto mode too, so phone and server modes match.
        m.autoMode = experience.memoryAutoActive && (options.map { $0.memoryAuto && $0.memoryV2 } ?? true)
        // Patch M5 Step 6 (SPEC §3.3): `look` is in this session (the call was minted with the camera on, which needs
        // the setting, the permission and the route); decides the deictic "remember this" line.
        m.lookInSession = options?.cameraEnabled ?? false
        // Track cal (Critique M6): import may be on for the calendar alone; documents are only there with the importer.
        m.documentImport = experience.flagMemoryImport
        // Track cal: the `schedule` answer goes up as the calendar frame.
        m.calendarFrame = experience.flagCalendarVoice
        tools.memorySettings = m
        if let learner = memoryLearner {
            learner.enabled = experience.memoryAutoActive && experience.flagMemoryVault
            learner.preferOnDevice = experience.flagMemoryExtractOnDevice
            learner.undoSeconds = experience.undoWindow.seconds
        }
        recentContextWatch()
    }

    // MARK: Patch A2 (owner X1)

    /// The options a call is minted with, plus Patch A2's: `memory:"auto"` on the vault path with
    /// automatic memory on; `images:"on"` with lens images and Personal use (X2's tool). The VAD preset
    /// is AppSettings' (Patient by default).
    func a2Options(_ base: VoiceCallOptions) -> VoiceCallOptions {
        var o = base
        o.memoryAuto = base.memoryV2 && experience.memoryAutoActive
        o.images = experience.flagLensImages && experience.personalUse
        // Patch M4 review fix: this app draws `points` and handles `entity`; the server pins them only on request.
        o.visuals = true
        // Patch M5 Step 6: the schedule tool, look purpose and document recall (server applies them with memory:"auto").
        // Track cal (s1023 C1/C2): also for the calendar alone (`flagCalendarVoice`): the live server then pins `schedule`
        // and its "You know the user's … phone calendar" line (23 Oct: import off -> "I can't pull up your calendar").
        o.memoryImport = CalendarImportWire.on(flagMemoryImport: experience.flagMemoryImport,
                                               flagCalendarVoice: experience.flagCalendarVoice, memoryAuto: o.memoryAuto)
        return o
    }

    /// A pause of 60 s after the last addressed line extracts what is new (never on the turn path).
    func memoryAutoTick(at t: Double) {
        guard let learner = memoryLearner, learner.isActive, let last = addressedUtterances.last,
              t - last.at >= MemoryExtraction.pauseSeconds, memoryPauseTriggeredAt != last.at else { return }
        memoryPauseTriggeredAt = last.at
        memoryAutoTrigger(.pause)
    }

    func memoryAutoTrigger(_ reason: MemoryExtraction.Trigger) {
        guard let learner = memoryLearner, learner.isActive, !offRecord, let id = history?.currentId else { return }
        learner.trigger(id, reason)
    }

    /// The memory path for the options this call is minted with (BUILD_PLAN §2).
    static func memoryPath(for options: VoiceCallOptions) -> MemoryPath {
        MemorySessionPolicy.path(memoryEnabled: options.memoryEnabled, memoryV2: options.memoryV2)
    }

    // MARK: Off the record (§5.6)

    /// Voice or the phone toggle. On: memory tools refuse, History drops this conversation, the
    /// rail note shows. It ends with the conversation (never sticky). W2 cloud bridge (design §5.10):
    /// the machine jobs asked in this conversation so far go off the record with it. W2 capture (the
    /// c8 fix-up): so do its captures, those running and those it parked on the phone.
    ///
    /// Review fix: one-way for the conversation. History already deleted what it held and keeps
    /// dropping it until the conversation ends, so turning it "back on" would be a false promise.
    func setOffRecord(_ on: Bool) {
        guard on, !offRecord else { return }
        offRecord = on
        if on { history?.setOffRecord() }
        if on { tools.hands?.conversationWentOffRecord() }
        if on { captureWentOffRecord() }
        applyMemorySettings()
        log.log("memory_off_record", data: ["on": .bool(on)])
        // Responsive round fix-up (the fast-reply skeptic's should-fix 5): the model hears it at once, whatever the floor,
        // as quiet mode: the memory notes, the schedule line and the trip's title and place leave its context now. Before,
        // the phone's toggle asked for no context at all, and the voice act's waited for a free floor.
        contextTask?.cancel()
        contextTask = nil
        sendContextNow()
        pushSnapshot(force: true)
    }

    /// A new conversation: off the record and the addressed lines start fresh.
    func resetMemoryConversation() {
        if offRecord {
            offRecord = false
            applyMemorySettings()
        }
        addressedUtterances.removeAll()
        lastShownCard = nil
    }

    // MARK: Wearer lines

    /// An addressed wearer line was kept (History `addressed: true`).
    func noteAddressedUtterance(_ text: String, at t: Double) {
        addressedUtterances.append(MemoryUtterance(text: text, at: t))
        if addressedUtterances.count > 12 { addressedUtterances.removeFirst(addressedUtterances.count - 12) }
    }

    /// Phone-side memory voice acts on the vault path. True when the utterance was one.
    func handleMemoryVoiceAct(_ text: String, addressed: Bool) -> Bool {
        guard memoryOnVault, addressed else { return false }
        if MemoryVoiceAct.isOffRecord(text) {
            setOffRecord(true)
            return true
        }
        if MemoryVoiceAct.isForgetEverything(text), let engine = tools.memoryEngine {
            Task { @MainActor in await engine.forgetEverythingByVoice() }
            return true
        }
        return false
    }

    /// Layer R (§6.3): only addressed turns, only with the flag, and never while tau is unset.
    func maybeInjectProactiveMemory(_ text: String) {
        guard memoryOnVault, experience.flagMemoryProactive, !offRecord, phase == .live, channelOpen,
              let item = tools.memoryEngine?.proactiveItem(for: text) else { return }
        tools.toolRouterSendSystemItem(item, reason: "memory_proactive")
    }

    // MARK: Aster lines

    /// The ids this answer used (History `memoryIds`), and the F8 check of an unbacked claim.
    func memoryIdsForAsterLine(_ text: String) -> [String]? {
        let ids = tools.takeResponseMemoryIds()
        let used = tools.injectedMemoryIds.count + ids.count
        if experience.memoryEnabled, MemoryClaimCheck.unbacked(spoken: text, usedNotes: used) {
            log.log("memory_claim_unbacked", data: ["len": .int(text.count)])
        }
        return ids.isEmpty ? nil : ids
    }

    // MARK: Session

    /// After a call connected: PREFERENCES (pins) at call start and after a reconnect / rotation;
    /// the used notes once after a new session in the same conversation (MG7). Vault path only.
    func memoryAfterConnect(kind: CallKind) {
        if kind == .rotation { memoryAutoTrigger(.rotation) }
        guard memoryOnVault, !offRecord, let engine = tools.memoryEngine else { return }
        refreshLensMemory()
        // Patch A2 (M4): what Aster knows about the wearer, once per new session (masked, <= 1,200 chars).
        if experience.memoryAutoActive, let item = memoryLearner?.contextItem() {
            tools.toolRouterSendSystemItem(tools.redactSealed(item, path: "memory_auto_context"), reason: "memory_auto_context")
        }
        if experience.flagMemoryPins, let prefs = engine.preferencesItem() {
            tools.toolRouterSendSystemItem(prefs, reason: "memory_preferences")
        }
        if MemorySessionPolicy.resendUsedAsItem(isColdStart: kind == .cold, isFreshConversation: kind == .fresh,
                                                contextItemsFlag: experience.flagMemoryContextItems),
           let item = engine.resendItem() {
            tools.toolRouterSendSystemItem(item, reason: "memory_resend")
        }
    }

    /// The lens projection the validator and LensController use, on either path.
    func memoryLensItems() -> [MemoryItem] {
        if let items = tools.memoryLensItems() { return items }
        return memory?.items ?? []
    }

    func refreshLensMemory() {
        lensController?.updateMemory(memoryLensItems())
    }

    /// Build A (A1): a pending save on the phone was settled by a spoken yes (lens off).
    func memoryPhoneOfferResolved() {
        phoneOfferFact = nil
        phoneOfferOldText = nil
    }

    /// Wipe fixes (audit): Forget everything ran (the ToolRouter's vault hook, through the memory engine's wipe). The Now
    /// screen's pending Save or Update goes, with the old note's text, and so does the notice that quotes notes ("Which
    /// note should Aster forget?"). Another notice stays: it quotes no note.
    /// Wipe fixes (the skeptic's should-fix): "save that" grounds on the card last shown for 30 s (`lastShownCard`); the
    /// card left the lens at the wipe (LensController.forgetEverything), so its words must not be saved again either.
    func memoryWiped() {
        phoneOfferFact = nil
        phoneOfferOldText = nil
        if notice?.id == "forget_ambiguous" { notice = nil }
        lastShownCard = nil
    }

    /// Wipe fixes (fix-up, the skeptic's nit): the vault's wipe count now (nil without a vault). A card's send takes it
    /// before it goes, and `keepForSaveThat` compares it when the send returns.
    var wipeMark: Int? { vault?.importGeneration }

    /// "Save that" grounds on the card the wearer saw (`lastShownCard`, 30 s), unless a wipe (Forget everything, or a web
    /// wipe seen at a sync) landed while the card was on its way. The wipe took the card off the lens
    /// (LensController.forgetEverything) and dropped the one before (`memoryWiped`); a send it did not stop must not keep
    /// the forgotten words afterwards. Before, the send's return set the card again, and "save that" could save its words
    /// into the new memory.
    func keepForSaveThat(_ lines: [String], sentSince mark: Int?) {
        guard wipeMark == mark else { return }
        lastShownCard = MemoryUtterance(text: lines.joined(separator: " "), at: now)
    }

    // MARK: ToolRouterDelegate (memory v2)

    func toolRouterMemoryTurnContext() -> MemoryTurnContext {
        var ctx = MemoryTurnContext()
        ctx.addressedUtterances = addressedUtterances
        ctx.lensAvailable = !lensHeldByProbe && lensController?.availability == .available
        ctx.lastShownCard = lastShownCard
        // W2 capture (the c8 fix-up): a capture's camera stage is the camera running too.
        ctx.busy = lookActive || captureCameraStage
        ctx.conversationId = history?.currentId
        return ctx
    }

    func toolRouterMemoryChanged(saved: String?, removed: String?) {
        if let saved { history?.noteSavedMemory(saved) }
        if let removed { history?.noteRemovedMemory(removed) }
        refreshLensMemory()
        scheduleContextUpdate()
    }

    func toolRouterMemoryNotice(id: String, text: String) {
        notice = PhoneNotice(id: id, channel: .info, phoneText: text, spoken: nil)
    }

    // MARK: S2 instrumentation (local log, ms only)

    /// M2: gap from the input transcript to `response.created` for the current turn (signed: the
    /// response often starts first). Logged once per turn when both are known.
    func logTranscriptGap() {
        guard let turn = turns.last, turn.index != memoryGapLoggedTurn, let tr = turn.inputTranscriptNs,
              let created = turn.responseCreatedNs else { return }
        memoryGapLoggedTurn = turn.index
        let ms = tr >= created ? ProbeClock.ms(from: created, to: tr) : -ProbeClock.ms(from: tr, to: created)
        log.log("mem_s2_transcript_gap", data: ["turn": .int(turn.index), "transcript_after_created_ms": .double(ms)])
    }
}

extension ToolRouter {
    /// One system-role context item (PREFERENCES / MEMORY, §4.5). Never `instructions`.
    func toolRouterSendSystemItem(_ text: String, reason: String) {
        delegate?.toolRouterSend(.systemText(text))
        log.log("memory_context_item", data: ["reason": .string(reason), "tokens": .int(ConversationContext.estimateTokens(text))])
    }
}

// MARK: - Patch M2 C13: the wearer's name, caught on the phone (founder item b; audit voice V7)

extension ConversationController {
    /// "my name is X" / "call me X" (always), or "I'm X" / a bare "X" right after Aster asked for the name:
    /// saved to Settings › You at once. A sentence that was only the name gets the phone's "Got it, X."
    /// (the model's own reply is cancelled); otherwise it is saved silently and the model answers the rest.
    /// The name is never logged (`profile_saved` carries booleans only).
    func captureProfileName(_ text: String) {
        // Patch M2 review: off the record means nothing said is kept, the name included.
        guard !offRecord else { return }
        let lastAster = recentOutputs.last
        let afterQuestion = lastAster.map { now - $0.at <= ProfileCapture.questionWindow && ProfileCapture.isNameQuestion($0.text) }
            ?? false
        guard let capture = ProfileCapture.capture(text, afterNameQuestion: afterQuestion) else { return }
        let existing = ProfileContext.clean(experience.profileName)
        guard ProfileCapture.mayOverwrite(capture, existing: existing) else {
            log.log("profile_saved", data: ["field": "name", "changed": false, "whole": false, "kept_existing": true,
                                            "after_question": .bool(afterQuestion)])
            return
        }
        let changed = existing != capture.name
        if changed { addOns.saveProfileName?(capture.name) }
        log.log("profile_saved", data: ["field": "name", "changed": .bool(changed), "whole": .bool(capture.wholeUtterance),
                                        "after_question": .bool(afterQuestion)])
        if capture.wholeUtterance {
            stopSpeaking(source: .voice)
            sayPhoneLine(ProfileCapture.acknowledgement(capture.name), reason: "profile_saved")
        }
        scheduleContextUpdate()
    }
}
