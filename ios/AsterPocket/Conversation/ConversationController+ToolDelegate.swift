// ConversationController as the ToolRouter delegate (lens cards, search lanes, memory). Owner: V
// (BIG_ROUND_PLAN §4). Moved verbatim out of ConversationController+Controls.swift by the
// coordinator (2026-10-01) so search / fact / chart / status-line work does not share a file with
// the lifecycle work in +Controls (owner R). `taskStatus` (ConversationController.swift) is the
// seam V sets for the status line.

import Foundation

// MARK: - ToolRouterDelegate

extension ConversationController: ToolRouterDelegate {
    func toolRouterPresentCard(_ args: ShowCardArgs, callId: String) async -> LensToolResult {
        await toolRouterPresentCard(args, callId: callId, unsureEvidence: [])
    }

    /// Track cal (C3): `unsureEvidence` = the texts of the unsure result a V9 guide card was built from.
    func toolRouterPresentCard(_ args: ShowCardArgs, callId: String, unsureEvidence: [String]) async -> LensToolResult {
        guard let lc = lensController, !lensHeldByProbe else { return .notSent(.lensOff) }
        let wipes = wipeMark
        // Track cal (Critique B2): this wearer turn's calendar frame is up; a model card for the same answer (a "14:00"
        // fact, points) would replace it. Nothing is sent; the model is told the agenda is up. Choices still go.
        if addOns.calendar.keepsAgenda(againstCardKind: args.kind, turn: wearerTurnCount, onLens: calendarAgendaOnLens) {
            log.log("calendar_kept", data: ["call_id": .string(callId), "kind": .string(args.kind)])
            var kept = LensToolResult.notSent(.duplicate)
            kept.note = CalendarSpeech.keptNote
            return kept
        }
        // Wave 2 capture C10 (design §5.3 and §8, cal B2's analogue): this wearer turn is the capture's and its card is on
        // its way or up; a model card of any kind would replace it. Nothing is sent; the model is told. A later turn's card
        // replaces it (the item waits on the phone).
        if captureCardThisTurn {
            log.log("capture_kept", data: ["call_id": .string(callId), "kind": .string(args.kind)])
            var kept = LensToolResult.notSent(.duplicate)
            kept.note = CaptureMessage.keptNote
            return kept
        }
        // W2 leave-now L9 (docs/wave2/leave-now-design.md §4.2): the leave card he asked for this wearer turn is up (or on
        // its way); the model's fact / answer / figure / points for the same answer would replace it. Nothing is sent; the
        // model is told the card is up.
        if tools.leaveIntentUp(turn: wearerTurnCount), LeaveVoice.modelCardKindsKept.contains(args.kind) {
            log.log("leave_kept", data: ["call_id": .string(callId), "kind": .string(args.kind)])
            var kept = LensToolResult.notSent(.duplicate)
            kept.note = LeaveVoice.keptNote
            return kept
        }
        // Review fix (SPEC §3.1 rule 5): the phone's weather / time card for this wearer turn is already up (or on its
        // way); the model's fact / answer / figure for the same answer would be a second send and would replace the
        // richer provider card. Nothing is sent; the model is told the card is up.
        if tools.phoneIntentCardUp(turn: wearerTurnCount), PhoneIntentCards.modelCardKindsKept.contains(args.kind) {
            log.log("phone_intent_kept", data: ["call_id": .string(callId), "kind": .string(args.kind)])
            var kept = LensToolResult.notSent(.duplicate)
            kept.note = PhoneIntentCards.keptNote
            return kept
        }
        var context = lc.validationContext(now: now)
        // Memory v2: on the vault path the ids are aliases and the items the vault's lens projection.
        context.injectedMemoryIds = tools.injectedMemoryIds
        context.memory = memoryLensItems()
        if context.sources.isEmpty { context.sources = tools.sources }
        // A fact card's numbers must come from a result or the wearer's own words (never invented).
        var evidence = tools.cardEvidence(utterance: toolRouterCurrentTurnUtterance() ?? lastUserUtterance?.text)
        evidence.unsureTexts += unsureEvidence
        // Patch M4 (SPEC §3.2): a `points` row that captions this response's own speech is refused; the reply is
        // the output transcript so far (show_card renders early, so it may still be partial).
        let validation = CardValidator.validateDetailed(args, context: context, evidence: evidence, reply: replyText)
        var outcome = validation.outcome
        // Track cal (C3): what was refused and why, or what was normalised (codes and lengths only, never the text).
        logCardShape(args, callId: callId, validation: validation, evidence: evidence)
        // Patch M4 (SPEC §6.4): "who is / what is" -> the picture lookup starts now, in parallel, never awaited.
        var entityStarted: String?
        if let entity = ShowCardEntity.clean(args.entity) {
            let started = experience.flagLensImages
            if started { PictureLookup.shared.prefetchEntity(entity); entityStarted = entity }
            log.log("entity_prefetch", data: ["call_id": .string(callId), "started": .bool(started), "len": .int(entity.count)])
        }
        var visual: HistoryVisual?
        if case .valid(let card) = outcome {
            let prepared = await prepareVisual(card, args: args, context: context)
            outcome = .valid(prepared.card)
            visual = prepared.visual
            if prepared.shownAsText { tools.shownAsTextCalls.insert(callId) }
        }
        var result = await lc.present(outcome)
        // Track cal (C3): the model hears why ("fact needs the value only…") instead of a bare "invalid".
        if !result.sent, result.reason == .invalid, let note = validation.refusal?.note { result.note = note }
        switch outcome {
        case .valid(let card):
            let lines = CardText.lines(of: card.content)
            if result.sent {
                lastCardLines = lines
                if card.kind != .memory { keepForSaveThat(lines, sentSince: wipes) }
                history?.setTopic(args.title)
                if card.kind == .memory, let cardId = result.cardId, let memoryId = args.memoryIds?.first {
                    tools.noteMemoryCard(cardId: cardId, memoryId: memoryId)
                }
            }
            // A visual is kept even when the lens was off: the phone history shows it (CHART_SPEC §7).
            history?.appendCard(kind: card.kind.rawValue,
                                summary: tools.historySafeSummary(card.content, summary: lines.joined(separator: " · ")),
                                sent: result.sent, visual: visual)
        case .notSent:
            break
        }
        if !result.trimmed.isEmpty {
            // §3.4 step 6 prompt-regression metric: the model wrote more than the lens holds.
            log.log("card_overflow", data: ["call_id": .string(callId), "stage": "result", "kind": .string(args.kind),
                                            "dropped": .array(result.trimmed.map { .string($0) })])
        }
        var fields: [String: JSONValue] = ["call_id": .string(callId), "kind": .string(args.kind), "sent": .bool(result.sent),
                                           "reason": result.reason.map { .string($0.rawValue) } ?? .null,
                                           "trimmed": .int(result.trimmed.count), "corrected": .bool(result.correctedHero != nil)]
        if case .valid(let card) = outcome {
            fields["shown_kind"] = .string(card.content.kindName)
            if case .fact(_, _, _, let image) = card.content { fields["image"] = .bool(image != nil) }
        }
        if tools.shownAsTextCalls.contains(callId) { fields["shown_as_text"] = true }
        log.log("conv_card", data: fields)
        if let entity = entityStarted, result.sent, let cardId = result.cardId, case .valid(let card) = outcome {
            attachEntityPicture(entity: entity, cardId: cardId, card: card)
        }
        scheduleContextUpdate()
        return result
    }

    /// Track cal (C3): `card_refused_detail` (the refusal code, the argument keys present, the title's length / digits /
    /// words, the label length, whether its number was only in an unsure result) and `card_normalised` (the lenient
    /// decoder's and the validator's change codes). Never the text.
    private func logCardShape(_ args: ShowCardArgs, callId: String, validation: CardValidation, evidence: CardEvidence) {
        let changes = args.lenientChanges + validation.normalised
        if !changes.isEmpty {
            var kind: String?
            if case .valid(let card) = validation.outcome { kind = card.kind.rawValue }
            log.log("card_normalised", data: ["call_id": .string(callId), "kind": .string(args.kind),
                                              "to_kind": kind.map { .string($0) } ?? .null,
                                              "changes": .array(changes.map { .string($0) })])
        }
        guard let refusal = validation.refusal else { return }
        var keys: [String] = ["title"]
        if args.lines != nil { keys.append("lines") }
        if args.rows != nil { keys.append("rows") }
        if args.items != nil { keys.append("items") }
        if args.label != nil { keys.append("label") }
        if args.sourceIds != nil { keys.append("source_ids") }
        if args.options != nil { keys.append("options") }
        if args.entity != nil { keys.append("entity") }
        if args.series != nil { keys.append("series") }
        let numbers = CardEvidence.numbers(in: [args.title])
        let unsureMatch = !numbers.isEmpty && numbers.allSatisfy { evidence.unsureNumbers.contains($0) }
            && !numbers.allSatisfy { evidence.numbers.contains($0) }
        log.log("card_refused_detail", data: [
            "call_id": .string(callId), "kind": .string(args.kind), "detail": .string(refusal.rawValue),
            "keys": .array(keys.map { .string($0) }), "title_len": .int(args.title.count),
            "title_digits": .bool(args.title.contains { $0.isNumber }),
            "title_words": .int(args.title.split(whereSeparator: \.isWhitespace).count),
            "label_len": .int(args.label?.count ?? 0), "unsure_match": .bool(unsureMatch),
        ])
    }

    /// Patch M4 Step 6 (SPEC §6.4): the entity picture is added when it arrives, never awaited. Only a `.fact` card
    /// has a picture slot (the fact layout); it is re-sent once with the picture while it is still the card on the
    /// lens. Other kinds (points, steps, answer) have no picture slot in M4: the picture is kept for the conversation
    /// (`PictureLookup.entityPicture(for:)`) and nothing is sent. Logs `entity_picture` (never the entity).
    private func attachEntityPicture(entity: String, cardId: String, card: ValidatedCard) {
        let lookup = PictureLookup.shared
        guard case .fact(_, _, _, nil) = card.content else {
            log.log("entity_picture", data: ["attached": false, "why": "no_slot", "kind": .string(card.content.kindName)])
            return
        }
        let gen = generation
        let apply: @MainActor @Sendable (PictureItem) -> Void = { [weak self] item in
            guard let self, gen == self.generation, self.experience.flagLensImages, !self.lensHeldByProbe,
                  let lc = self.lensController, self.toolRouterCurrentCard()?.id == cardId,
                  case .fact(let value, let label, let prov, nil) = card.content else {
                self?.log.log("entity_picture", data: ["attached": false, "why": "card_gone"])
                return
            }
            // Review fix (SPEC line 337): the fact card gets a <= 264 px copy, never the 480 px / 64 KB picture.
            guard let cardImage = PictureLookup.shared.cardSizedCopy(of: item.image) else {
                self.log.log("entity_picture", data: ["attached": false, "why": "downscale"])
                return
            }
            let content = LensContent.fact(value: value, label: label, provenance: prov, image: cardImage)
            var next = ValidatedCard(kind: card.kind, content: content, pages: [], trimmed: card.trimmed,
                                     sourceTextRemoved: card.sourceTextRemoved, correctedHero: nil,
                                     signature: card.signature + "|entity",
                                     visibleCharacters: card.visibleCharacters)
            next.origin = card.origin
            next.visual = card.visual
            Task { @MainActor [weak self] in
                let result = await lc.present(.valid(next))
                self?.log.log("entity_picture", data: ["attached": .bool(result.sent),
                                                       "reason": result.reason.map { .string($0.rawValue) } ?? .null])
            }
        }
        lookup.entityPictureSink = { arrived, item in
            guard PictureLookup.entityKey(arrived) == PictureLookup.entityKey(entity) else { return }
            Task { @MainActor in apply(item) }
        }
        // Already in hand (the lookup won the race against the card): attach now; the sink then has nothing to do.
        if let item = lookup.entityPicture(for: entity) {
            lookup.entityPictureSink = nil
            apply(item)
        }
    }

    /// Big round V: a chart becomes its text fallback unless `flagLensCharts` is on and its bitmap
    /// rendered within the caps (CHART_SPEC §7 cases 2-4); a fact card gets its source image only
    /// with `flagLensImages`, the model not opting out (`image: false`), and the image fetched within
    /// 600 ms. Returns the card to send, whether a chart went up as text, and the history visual.
    private func prepareVisual(_ card: ValidatedCard, args: ShowCardArgs,
                               context: CardValidationContext) async -> (card: ValidatedCard, shownAsText: Bool, visual: HistoryVisual?) {
        func replacing(_ content: LensContent) -> ValidatedCard {
            ValidatedCard(kind: card.kind, content: content, pages: [content], trimmed: card.trimmed,
                          sourceTextRemoved: card.sourceTextRemoved, correctedHero: card.correctedHero,
                          signature: card.signature, visibleCharacters: CardValidator.visibleCharacters(content))
        }
        switch card.content {
        case .chart(let spec):
            let fits = LensChartFrameFit.fit(lift: context.lensPosition.lift, noteRows: 0) != nil
            if experience.flagLensCharts, fits, LensChartRenderer.prepare(spec) {
                return (card, false, .chart(HistoryChart(spec: spec, shownAsText: false)))
            }
            return (replacing(LensChartFallback.content(for: spec)), true, .chart(HistoryChart(spec: spec, shownAsText: true)))
        case .fact(let value, let label, let prov, _):
            var ref: LensImageRef?
            if args.image != false, let url = factImageURL(args.sourceIds ?? [], context: context) {
                ref = await toolRouterFactImage(url: url, wait: LensImagePolicy.cardWait)
            }
            var shown = LensContent.fact(value: value, label: label, provenance: prov, image: ref)
            // Build A A21 (D10): "what is X" -> a small Wikipedia picture named by the model's article
            // title, only when the card has no source image of its own. Waits at most 1 s; never a URL
            // from the model. The picture always carries its "Wikipedia" source line.
            if ref == nil, args.image != false,
               DefinitionImage.wanted(picture: args.picture, flagDefinitionImages: experience.flagDefinitionImages,
                                      flagLensImages: experience.flagLensImages),
               let title = args.picture,
               let picture = await DefinitionImageStore.shared.ref(title: title, turn: wearerRequestCount) {
                ref = picture
                shown = DefinitionImage.content(card.content, image: picture)
            }
            let source: String? = {
                if case .fact(_, _, let shownProv, _) = shown { return shownProv?.text }
                return prov?.text
            }()
            let visual = HistoryVisual.fact(HistoryFact(value: value, label: label, source: source,
                                                        imageJPEG: ref.flatMap { LensImageStore.shared.jpeg(forKey: $0.key) }))
            return (ref == nil ? card : replacing(shown), false, visual)
        default:
            return (card, false, nil)
        }
    }

    /// The image of the source the card NAMES (`CardValidator.factSourceId`), never another cited
    /// source's (review fix: the picture and the source line always come from the same site).
    /// Search results only, never model text.
    private func factImageURL(_ sourceIds: [String], context: CardValidationContext) -> String? {
        guard let id = CardValidator.factSourceId(sourceIds, context: context) else { return nil }
        return tools.sourceImages[id]
    }

    /// Build A seam (STABILITY_SPEC §3.2): the work slot goes straight to the lens (owner L).
    func toolRouterWorkChanged(_ slot: LensWorkSlot?) {
        lensController?.setWork(slot)
    }

    /// STABILITY_SPEC §3.2: a task's banner ends without a card (owner L draws the state frame once).
    func toolRouterEndWork(_ taskId: String, reason: String) {
        lensController?.endWork(taskId, reason: reason)
    }

    func toolRouterEndWorkAtSpeakingStart(_ taskId: String) {
        lensController?.endWorkAtSpeakingStart(taskId)
    }

    /// Build A switches, read fresh on every router decision. W2 fast answers FA1-6: Settings › Listening › Fast answers
    /// (default off) lets a quick_search call adopt a speculative search.
    func toolRouterFlags() -> ToolRouterFlags {
        ToolRouterFlags(workSlot: experience.flagWorkSlot, cardFallback: experience.flagCardFallback,
                        personalQuiet: experience.personalQuietActive, taskBoard: experience.flagTaskBoard,
                        longerLook: experience.flagLongerLook, fastAnswers: experience.fastAnswers)
    }

    // MARK: Build B task board (BUILD_B_PLAN §3.2, owner T)

    /// The board changed: the lens panel / summary note (`VoiceLensSnapshot.tasks`), the phone Now list
    /// (`NowInput.tasks`) and the Tasks context lines all follow `tasks`.
    func toolRouterTasksChanged(_ items: [TaskItem]) {
        guard items != tasks else { return }
        tasks = items
        recentNoteTasks(items)
        log.log("task_board", data: ["running": .int(items.filter(\.isRunning).count),
                                     "ready": .int(items.filter { $0.state == .done && !$0.opened }.count),
                                     "lines": .int(items.count)])
        pushSnapshot()
        scheduleContextUpdate()
    }

    func toolRouterMemoPhase() -> MemoPhase { MemoController.current?.phase ?? .idle }

    func toolRouterWearerSpeaking() -> Bool { wearerSpeaking }

    func toolRouterAsterSpeaking() -> Bool { asterSpeaking }

    func toolRouterPresentAppCard(_ content: LensContent, primary: LensAction, secondary: LensAction?) async -> LensToolResult {
        await presentRouterAppCard(content, primary: primary, secondary: secondary, replacingWork: nil, expectSpeech: false)
    }

    /// Patch M4 Step 6: an app card with its typed answer (`.score` on a `.fact`).
    func toolRouterPresentAppCard(_ content: LensContent, primary: LensAction, secondary: LensAction?,
                                  visual: VisualKind?) async -> LensToolResult {
        await presentRouterAppCard(content, primary: primary, secondary: secondary, replacingWork: nil, expectSpeech: false,
                                   visual: visual)
    }

    /// STABILITY_SPEC §3.3: an app result card installed over its task's banner in one send.
    func toolRouterPresentResultCard(_ content: LensContent, primary: LensAction, secondary: LensAction?,
                                     replacingWork: String?, expectSpeech: Bool) async -> LensToolResult {
        await presentRouterAppCard(content, primary: primary, secondary: secondary, replacingWork: replacingWork,
                                   expectSpeech: expectSpeech)
    }

    /// Patch M4 Step 6: the same with the card's typed answer.
    func toolRouterPresentResultCard(_ content: LensContent, primary: LensAction, secondary: LensAction?,
                                     replacingWork: String?, expectSpeech: Bool, visual: VisualKind?) async -> LensToolResult {
        await presentRouterAppCard(content, primary: primary, secondary: secondary, replacingWork: replacingWork,
                                   expectSpeech: expectSpeech, visual: visual)
    }

    /// Patch M4 Step 6: an app card made from Aster's own words (S7 remainder, behind `flagSpokenCards`): origin
    /// `.speech`, so it never enters Recent, Last or Kept (SPEC §3.7).
    func presentSpeechAppCard(_ content: LensContent, primary: LensAction, secondary: LensAction?) async -> LensToolResult {
        await presentRouterAppCard(content, primary: primary, secondary: secondary, replacingWork: nil, expectSpeech: false,
                                   origin: .speech)
    }

    /// Router cards are tool results (`LensOrigin.tool`, or `.problem`/`.picture` by content; LensMemoryGate).
    private func presentRouterAppCard(_ content: LensContent, primary: LensAction, secondary: LensAction?,
                                      replacingWork: String?, expectSpeech: Bool,
                                      visual: VisualKind? = nil, origin: LensOrigin? = nil) async -> LensToolResult {
        guard let lc = lensController, !lensHeldByProbe else { return .notSent(.lensOff) }
        let wipes = wipeMark
        let rail = LensRail(voiceState.stateWord ?? .micOff, primary: primary, secondary: secondary)
        let result = replacingWork == nil && !expectSpeech
            ? await lc.presentAppCard(content, rail: rail, origin: origin, visual: visual)
            : await lc.presentAppCard(content, rail: rail, replacingWork: replacingWork, expectSpeech: expectSpeech,
                                      origin: origin, visual: visual)
        switch content {
        case .memory, .problem: break
        default:
            // "Save that" (memory v2 path C) grounds on the card the wearer actually saw.
            if result.sent { keepForSaveThat(CardText.lines(of: content), sentSince: wipes) }
        }
        var visual: HistoryVisual?
        if case .fact(let value, let label, let prov, let image) = content {
            visual = .fact(HistoryFact(value: value, label: label, source: prov?.text,
                                       imageJPEG: image.flatMap { LensImageStore.shared.jpeg(forKey: $0.key) }))
        }
        history?.appendCard(kind: content.kindName,
                            summary: tools.historySafeSummary(content, summary: CardText.lines(of: content).joined(separator: " · ")),
                            sent: result.sent, visual: visual)
        return result
    }

    // MARK: Status line and images (big round V)

    /// One status line: the reducer keeps it to the newest task; a terminal line clears itself
    /// after `TaskStatusCopy.terminalLinger`. The lens and the phone read `taskStatus`.
    func toolRouterTaskStatus(_ event: TaskStatusEvent) {
        let next = TaskStatusReducer.apply(event, to: taskStatus)
        guard next != taskStatus else { return }
        taskStatus = next
        tools.taskStatusClear?.cancel()
        tools.taskStatusClear = nil
        if let line = next {
            log.log("task_status", data: ["kind": .string(line.kind.rawValue), "phase": .string(Self.phaseName(line.phase))])
            if line.isTerminal {
                let id = line.id
                tools.taskStatusClear = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(TaskStatusCopy.terminalLinger * 1_000_000_000))
                    guard !Task.isCancelled, let self, self.taskStatus?.id == id, self.taskStatus?.isTerminal == true else { return }
                    self.taskStatus = nil
                    self.pushSnapshot()
                }
            }
        }
        pushSnapshot()
    }

    static func phaseName(_ p: TaskStatusPhase) -> String {
        switch p {
        case .running: return "running"
        case .done: return "done"
        case .failed(let retryable): return retryable ? "failed_retryable" : "failed"
        }
    }

    func toolRouterPrefetchImage(_ url: String) {
        guard experience.flagLensImages else { return }
        LensImageStore.shared.prune(currentTurn: wearerRequestCount)
        LensImageStore.shared.prefetch(url, turn: wearerRequestCount)
    }

    func toolRouterFactImage(url: String, wait: Double) async -> LensImageRef? {
        guard experience.flagLensImages else { return nil }
        LensImageStore.shared.prune(currentTurn: wearerRequestCount)
        return await LensImageStore.shared.ref(for: url, turn: wearerRequestCount, wait: wait)
    }

    func toolRouterClearCard(_ cardId: String) {
        // Only if that card is still the one up (offer silence, end of the Undo window).
        lensController?.clearCard(id: cardId, reason: "timer")
    }

    func toolRouterSend(_ event: RealtimeClientEvent) {
        guard phase == .live, channelOpen else {
            log.log("rt_send_skipped", data: ["type": .string(event.type), "reason": "no_channel"])
            return
        }
        // Responsive round (fast-reply): an owed context goes right before a create that reads the session's instructions.
        if case .responseCreate(instructions: nil) = event { flushContext(.create) }
        // MG2 on every event the router sends (review fix), not only tool outputs.
        let event = tools.redactSealed(event)
        do { try realtime.sendEvent(event) } catch {
            log.log("rt_send_error", data: ["type": .string(event.type), "error": .string(String(describing: error))])
        }
    }

    func toolRouterIsResponseActive() -> Bool { responseActive }

    func toolRouterIsHeld() -> Bool {
        guard phase == .live, channelOpen, !renewalSwapInProgress else { return true }
        // Build A D7 (review fix): no reply is created while a voice memo records; owed creates and
        // results wait ("Result ready") and go out when the memo ends (`memo` didSet -> resumed()).
        if memo != nil { return true }
        if !gate.isOpen, case .paused(let cause) = closedAs, Self.isHoldCause(cause) { return true }
        // s1025 r2 (item 4): only the phone's own receiver or speaker could play it: it waits for the glasses' audio.
        if addOns.phoneSpeakerRoute { return true }
        return false
    }

    /// A result from either search lane also waits while a look runs (vision spec §9.3). Build A A4 / D7:
    /// Aster's held speaking state (not raw playout), 600 ms after the wearer's end of speech, and no
    /// voice memo recording (results wait as "Result ready" until it stops).
    func toolRouterFloorIsFree() -> Bool {
        ResultFloor.isFree(live: phase == .live && channelOpen, wearerSpeaking: wearerSpeaking, responseActive: responseActive,
                           asterSpeaking: asterSpeaking, lookActive: lookActive, memoRecording: memo != nil,
                           speechEndedAt: turnSpeechEndedAt, now: now)
    }

    /// Responsive round 2 fix-up (the skeptic's nit, finding 1): the same floor without the wearer's speech grace.
    func toolRouterFloorBusyBeyondGrace() -> Bool {
        !ResultFloor.isFree(live: phase == .live && channelOpen, wearerSpeaking: wearerSpeaking, responseActive: responseActive,
                            asterSpeaking: asterSpeaking, lookActive: lookActive, memoRecording: memo != nil,
                            speechEndedAt: nil, now: now)
    }

    /// Patch M2 C2 (FIX_PLAN rank 9): "moved on" counts substantive turns only (a new task, or 3+ words that
    /// are not just "Aster" and fillers), never a bare wake word.
    func toolRouterWearerTurns() -> Int { tools.substantiveTurns.count }

    /// Responsive round fix-up (the bg-search skeptic's K13): a private ask's result he asked for before his latest words
    /// goes on the lens without a word (RECENT CONVERSATION's log knows which asks are private).
    func toolRouterIsPrivateAsk(callId: String) -> Bool { recentContext.log.isPrivateAsk(callId: callId) }

    // MARK: Patch M2 (package C) seams

    func toolRouterCurrentCard() -> (id: String, content: LensContent?)? {
        guard let lc = lensController, lc.hasCardUp, let frame = lc.mirror?.frame else { return nil }
        return (frame.id, frame.content)
    }

    /// I-V2 (owner V): the task's card becomes progress (a new call / Try again for it).
    func toolRouterReplaceTaskCard(taskId: String, progress: String?) {
        lensTaskCards?.replaceTaskCard(taskId: taskId, withProgress: progress)
    }

    /// I-V2 (owner V): a later result for the task: its problem card goes.
    func toolRouterTaskResultArrived(taskId: String) {
        lensTaskCards?.taskResultArrived(taskId: taskId)
    }

    /// IANA zone always (already in "Now:"); the place only with City-only AND the F2 setting.
    func toolRouterQuickContext() -> (timeZone: String, place: QuickPlace?) {
        let place = experience.location == .cityOnly && experience.quickSearchPlace
            ? QuickPlace.validated(city: nearCity, country: nearCountry) : nil
        return (TimeZone.current.identifier, place)
    }

    func toolRouterValidationContext() -> CardValidationContext? {
        guard let lc = lensController, !lensHeldByProbe else { return nil }
        return lc.validationContext(now: now)
    }

    func toolRouterLensHasCard() -> Bool { lensController?.hasCardUp ?? false }

    func toolRouterQuickRecorded(query: String, cardSent: Bool) {
        history?.appendCard(kind: "quick_check", summary: "Quick check: " + String(query.prefix(80)), sent: cardSent)
    }

    func toolRouterLatestUtterance() -> (text: String, at: Double)? { lastUserUtterance }

    func toolRouterCurrentTurnUtterance() -> String? {
        PrivateDelivery.currentTurnText(utterance: currentTurnUtterance, turnStartedAt: turnStartedAt,
                                        currentItemId: currentInputItemId, sideTalkItemIds: sideTalkItemIds)
    }

    func toolRouterDiscretionLines() -> [String] {
        DiscretionPolicy.contextLines(quiet: appliedQuiet, privateToLens: experience.privateToLens)
    }

    func toolRouterBaseInstructions() -> String? { baseInstructions }

    func toolRouterPlay(_ earcon: Earcon) {
        // Nothing after a barge-in except mic earcons (§7); no result chime while held.
        if bargedIn && !earcon.isPrivacyIndicator { return }
        // Nothing but mic earcons during a call / Siri: a held result waits for Talk (§5.10).
        if !earcon.isPrivacyIndicator, !gate.isOpen, case .paused(let cause) = closedAs, Self.isHoldCause(cause) { return }
        earcons?.play(earcon)
    }

    func toolRouterSearchChanged() {
        let pending = tools.searchPending || lookActive
        windowClock.setToolPending(pending, now: now)
        if warmClock.toolPending && !pending { warmClock.restart(at: now) }
        warmClock.toolPending = pending
        refreshVoiceState()
        scheduleContextUpdate()
    }

    func toolRouterResultReady(topic: String?) {
        guard topic != resultReadyTopic else { return }
        resultReadyTopic = topic
        if let topic {
            // Patch M4: the topic is the task label ("" without one), never the query. Responsive round 2 fix-up (the
            // skeptic, finding 1): only into an empty slot or over its own notice. The slot holds one notice, and a
            // waiting answer (set as it lands while the floor is busy, since 15894ca) replaced any other (a forget
            // question, glasses gone, the mic needing the phone) and then cleared it once said: gone for good. The phone
            // still shows "Result ready · <label>", derived from resultReadyTopic (NowPresentation).
            if notice == nil || notice?.id == "result_ready" {
                let text = topic.isEmpty ? "Result ready" : "Result ready · \(topic)"
                notice = PhoneNotice(id: "result_ready", channel: .info, phoneText: text, spoken: nil)
            }
        } else if notice?.id == "result_ready" {
            // Responsive round 2 (S1031 finding 1): a result waiting for a busy floor sets it now too; once the result is
            // given, the phone's "Result ready" banner goes with it (it stayed until dismissed).
            notice = nil
        }
        pushSnapshot()
    }

    func toolRouterSourcesUpdated(_ refs: [SearchSourceRef], links: [HistorySourceLink]) {
        lensController?.updateSources(refs, checkedAt: Date())
        history?.appendSources(links)
    }

    func toolRouterWaitForUser() {
        thinkingWithdrawn = true
        turnAddressed = false
        pendingWearerLine = nil
        noteSideTalkItem()
        refreshVoiceState()
    }

    func toolRouterMemorySaved(_ item: MemoryItem) {
        history?.noteSavedMemory(item.id)
        refreshLensMemory()
        scheduleContextUpdate()
    }

    func toolRouterMemoryRemoved(_ id: String) {
        history?.noteRemovedMemory(id)
        refreshLensMemory()
        scheduleContextUpdate()
    }

    func toolRouterOfferOnPhone(fact: String) {
        phoneOfferFact = fact
        phoneOfferOldText = nil
    }

    func toolRouterUpdateOnPhone(fact: String, oldText: String) {
        phoneOfferFact = fact
        phoneOfferOldText = oldText
    }

    /// Phone Save on an offer the lens could not show: the exact text the phone displayed.
    func savePhoneOffer() async {
        guard let fact = phoneOfferFact else { return }
        phoneOfferFact = nil
        phoneOfferOldText = nil
        await tools.saveFromPhone(fact: fact)
    }

    /// Phone Update / Keep both on a save that would change an older note (review fix).
    func updatePhoneOffer() async {
        guard phoneOfferFact != nil else { return }
        phoneOfferFact = nil
        phoneOfferOldText = nil
        await tools.updateFromPhone()
    }

    func keepBothPhoneOffer() async {
        guard phoneOfferFact != nil else { return }
        phoneOfferFact = nil
        phoneOfferOldText = nil
        await tools.keepBothFromPhone()
    }

    func declinePhoneOffer() {
        phoneOfferFact = nil
        phoneOfferOldText = nil
        tools.declineFromPhone()
    }

    func toolRouterAmbiguousForget(_ items: [MemoryItem]) {
        let list = items.map { "\"\(String($0.fact.prefix(40)))\"" }.joined(separator: " or ")
        notice = PhoneNotice(id: "forget_ambiguous", channel: .info, phoneText: "Which note should Aster forget? \(list)", spoken: nil)
    }

    // MARK: W2 fast answers FA0-2

    /// A result card went up for a call: fast_turn's card time (+FastAnswers; measurement only).
    func toolRouterResultCardShown(callId: String, frameId: String) {
        fastCardShown(callId: callId, at: now)
    }

    /// The quick lane began a search for a call: its turn is a fast_turn lookup (+FastAnswers; measurement only).
    func toolRouterQuickSearchStarted(callId: String) {
        fastSearchStarted(callId: callId)
    }

    // MARK: W2 fast answers FA1-6 (the router's spec seams; +FastAnswers)

    /// The model's quick_search call from `responseId` begins a search: the item it answers is claimed.
    func toolRouterSpecClaim(responseId: String?) {
        fastClaim(responseId: responseId)
    }

    /// The speculative search this call adopts, or nil (today's search). Asked only with fast answers on.
    func toolRouterSpecAdopt(callId: String, query: String, responseId: String?) -> SpecAdoptionHandle? {
        fastAdopt(callId: callId, query: query, responseId: responseId)
    }

    /// The speculative searches end with the router's (`.end`) or with a cancel command (`.cancelCommand`).
    func toolRouterSpecCancelAll(reason: SpecCancelReason) {
        fastEndSpecs(reason)
    }

    /// An adopted search's sources, `checkedAt` when its answer arrived (critique C): the lens's sources line says when
    /// the lookup ran. Otherwise today's call.
    func toolRouterSourcesUpdated(_ refs: [SearchSourceRef], links: [HistorySourceLink], checkedAt: Date) {
        lensController?.updateSources(refs, checkedAt: checkedAt)
        history?.appendSources(links)
    }
}

// MARK: - Patch M4 phone intent cards (SPEC §3.4 weather / time; BUILD_PLAN P2 item 7)

extension ConversationController {
    /// Weather here / now / later and time / date need no search: as the reply to an addressed wearer turn starts,
    /// the phone's own card goes up (origin `.provider`), once per wearer turn. Called when the turn's transcript
    /// lands and when the reply's first words arrive (whichever is second has both). Logs `phone_intent_card
    /// {intent, sent|why}`: codes only, never the text.
    func maybePresentPhoneIntentCard() {
        guard responseHadAudio, turnAddressed, !tools.phoneIntentDone(turn: wearerTurnCount),
              let utterance = currentTurnUtterance, utterance.itemId == nil || utterance.itemId == currentInputItemId,
              Self.isWearerOrigin(tools.origins.origin(of: currentResponseId)),
              let intent = PhoneIntentCards.intent(utterance.text, city: nearCity) else { return }
        tools.notePhoneIntent(turn: wearerTurnCount)
        let name: String = {
            switch intent {
            case .weather: return "weather"
            case .time: return "time"
            case .date: return "date"
            }
        }()
        guard lensAcceptsFallbackCard, let lc = lensController else {
            log.log("phone_intent_card", data: ["intent": .string(name), "sent": false, "why": "lens"])
            return
        }
        let reading = nearCity.flatMap { city in nearCountry.flatMap { WeatherProvider.shared.reading(city: city, country: $0) } }
        let context = lc.validationContext(now: now)
        guard let built = PhoneIntentCards.build(intent, reading: reading, city: nearCity, now: Date(), locale: context.locale,
                                                 timeZone: context.timeZone, uses24Hour: context.uses24HourClock) else {
            log.log("phone_intent_card", data: ["intent": .string(name), "sent": false, "why": "no_reading"])
            return
        }
        var card = ValidatedCard(kind: built.visual == .time ? .fact : .answer, content: built.content, pages: [built.content],
                                 trimmed: [], sourceTextRemoved: false, correctedHero: nil,
                                 signature: "phone:" + CardValidator.signatureOf(built.content),
                                 visibleCharacters: CardValidator.visibleCharacters(built.content))
        card.origin = .provider
        card.visual = built.visual
        // Review fix: claimed before the await, so a `show_card` arriving during the send is not sent too.
        tools.notePhoneIntentCard(turn: wearerTurnCount)
        let wipes = wipeMark
        Task { @MainActor [weak self] in
            guard let self, let lc = self.lensController, !self.lensHeldByProbe else { return }
            let result = await lc.present(.valid(card))
            if result.sent {
                self.lastCardLines = CardText.lines(of: built.content)
                self.keepForSaveThat(self.lastCardLines, sentSince: wipes)
            }
            self.history?.appendCard(kind: built.visual.rawValue, summary: built.text, sent: result.sent)
            self.log.log("phone_intent_card", data: ["intent": .string(name), "sent": .bool(result.sent),
                                                     "why": result.reason.map { .string($0.rawValue) } ?? .null])
        }
    }
}

// MARK: - "Show me…" pictures (Patch A2 X2; PATCH_A2_PLAN P1-P3)

extension ConversationController {
    /// `show_image`: find up to 3 pictures on the phone (Visual/PictureLookup.swift), put them on the lens
    /// as one paged picture card (Done · Next; the lens pages by itself), and answer the model with
    /// `{"shown":true,"index","of","caption","source"}` or `{"shown":false,"reason"}`. "next" / "again"
    /// use the pictures kept in RAM for this conversation. Quiet mode: the picture shows and the model is
    /// not asked to speak. Needs `flagLensImages` (images are unproven on the glasses [HW C1]).
    func toolRouterShowImage(arguments: String, callId: String) async -> (output: JSONValue, speak: Bool) {
        let lookup = PictureLookup.shared
        guard let request = PictureRequest.parse(arguments) else {
            log.log("picture_tool", data: ["call_id": .string(callId), "ok": false, "reason": "invalid"])
            return (PictureToolOutput.notShown(.failed), true)
        }
        guard experience.flagLensImages else {
            log.log("picture_tool", data: ["call_id": .string(callId), "ok": false, "reason": "images_off"])
            return (PictureToolOutput.notShown(.failed), true)
        }
        guard let lc = lensController, !lensHeldByProbe, PictureLensGate.mayTry(lc.availability) else {
            log.log("picture_tool", data: ["call_id": .string(callId), "ok": false, "reason": "lens_off"])
            return (PictureToolOutput.notShown(.lensOff), true)
        }
        // Patch M4 Step 6 (SPEC §4.5 "double next"): the phone already moved the picture for this turn's "next" /
        // "back": the model's next / again is not run; it is told what is on the lens (runN2 09:57:56).
        // `decideModelCommand` logs `picture_cmd_dedup` itself.
        if case .drop(let note) = lookup.decideModelCommand(request.action, turn: pictureTurnKey) {
            log.log("picture_tool", data: ["call_id": .string(callId), "action": .string(request.action.rawValue),
                                           "ok": true, "reason": "dedup"])
            return (["shown": true, "moved": false, "note": .string(note), "retry": false], !quietTarget)
        }
        let start: Int
        switch request.action {
        case .show:
            // Patch M4 (SPEC §5): the status line names the work ("Finding a picture"), never the model's query.
            toolRouterTaskStatus(.started(id: callId, kind: .search, topic: "", at: now))
            recentAskStarted(callId)
            let api = tools.api
            let context = toolRouterQuickContext()
            let items = await lookup.lookup(request) { q in
                try? await api.quickSearch(query: q, timeZone: context.timeZone, place: context.place)
            }
            toolRouterTaskStatus(.cancelled(id: callId))
            guard !items.isEmpty else {
                log.log("picture_tool", data: ["call_id": .string(callId), "action": "show", "ok": false, "reason": "not_found"])
                return (PictureToolOutput.notShown(.notFound), true)
            }
            lookup.set = PictureSet(items: items)
            start = 0
        case .next, .again:
            guard let set = lookup.set else {
                log.log("picture_tool", data: ["call_id": .string(callId), "action": .string(request.action.rawValue),
                                               "ok": false, "reason": "not_found"])
                return (PictureToolOutput.notShown(.notFound), true)
            }
            switch set.step(request.action, lensPosition: pictureOnLens(set)) {
            case .noMore:
                log.log("picture_tool", data: ["call_id": .string(callId), "action": .string(request.action.rawValue),
                                               "ok": false, "reason": "no_more"])
                return (PictureToolOutput.notShown(.notFound), true)
            case .show(let s):
                start = s
            }
        }
        return await presentPictures(from: start, callId: callId, action: request.action)
    }

    /// The picture on the lens now (index into the set), when the card up is this set's picture card.
    private func pictureOnLens(_ set: PictureSet) -> Int? {
        let lookup = PictureLookup.shared
        // Patch M4 review fix: the phone's own view of the lens first. A full-screen / zoom view (`.pictureView`, no
        // paging, never `installed`) and a lens-paged card both name their set index here; the paging / sentAt
        // reading below is the fallback.
        if let index = pictureOnLensNow()?.setIndex, set.items.indices.contains(index) { return index }
        guard let lc = lensController, lc.hasCardUp, let installed = lookup.installed else { return nil }
        // A paged picture card is the only "picture" kind; a one-page card is ours when its send time matches.
        if let paging = lc.paging { return paging.kind == "picture" ? installed.start + paging.position : nil }
        return lc.cardSentAt == installed.sentAt ? installed.start : nil
    }

    private func presentPictures(from start: Int, callId: String, action: PictureAction) async -> (output: JSONValue, speak: Bool) {
        let lookup = PictureLookup.shared
        guard var set = lookup.set, let lc = lensController else { return (PictureToolOutput.notShown(.failed), true) }
        let pages = set.contents(from: start)
        guard let first = pages.first, case .picture(let caption, let source, let image, let index, let total) = first else {
            return (PictureToolOutput.notShown(.notFound), true)
        }
        var card = ValidatedCard(kind: .fact, content: first, pages: pages, trimmed: [], sourceTextRemoved: false,
                                 correctedHero: nil, signature: "picture:" + image.key,
                                 visibleCharacters: CardValidator.visibleCharacters(first))
        // Patch M4 Step 6: the same origin / visual as the phone's own picture card (Controls.presentPictureCard).
        card.origin = .picture
        card.visual = .picture
        // Patch M4 review fix: a display still starting (M3 auto-return) is not a size problem: its send is not timed.
        let wasStarting = lc.availability == .starting
        let result = await lc.present(.valid(card))
        // Patch M3: only a send the lens could take counts toward downsizing (a lens that is off is not a size
        // problem; N1 df751234 fell to 160 px after two `lens_off` refusals). Patch M4 Step 6 (SPEC §4.3.1): the
        // measured send time feeds the p50 step-down; review fix: the transport time only (`sendSeconds`), never
        // the display start-up wait or the queue before the submit.
        let attempted = PictureSendAttempt.counts(sent: result.sent, lensAvailable: lc.availability == .available)
        lookup.recordSend(sent: result.sent, attempted: attempted,
                          seconds: result.sent && !wasStarting ? result.sendSeconds : nil)
        if result.sent {
            set.position = start
            lookup.set = set
            lookup.installed = (start, lc.cardSentAt)
            lastCardLines = CardText.lines(of: first)
        }
        // The phone history keeps a small copy (<= 160 px / 16 KB), never the URL.
        let small = lookup.jpeg(forKey: image.key).flatMap {
            try? LensImageFetcher.downscale($0, maxSide: LensImagePolicy.maxOutputSide, maxBytes: LensImagePolicy.maxJPEGBytes).jpeg
        }
        history?.appendCard(kind: "picture", summary: caption, sent: result.sent,
                            visual: .fact(HistoryFact(value: caption, label: "Picture", source: source, imageJPEG: small)))
        log.log("picture_tool", data: ["call_id": .string(callId), "action": .string(action.rawValue), "ok": .bool(result.sent),
                                       "index": .int(index), "of": .int(total),
                                       "reason": result.reason.map { .string($0.rawValue) } ?? .null,
                                       "domain": .string(LensImagePolicy.logDomain(image.sourceURL))])
        if result.sent {
            log.log("picture_sent", data: ["w": .int(image.width), "h": .int(image.height),
                                           "bytes": .int(lookup.jpeg(forKey: image.key)?.count ?? 0)])
        }
        scheduleContextUpdate()
        guard result.sent else { return (PictureToolOutput.notShown(.lensOff), true) }
        // Quiet mode (DISCRETION_SPEC §1): the picture shows and nothing is spoken.
        return (PictureToolOutput.shown(index: index, of: total, caption: caption, source: source), !quietTarget)
    }
}
