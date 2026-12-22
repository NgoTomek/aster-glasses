// Wave 2 fast answers (docs/wave2/fast-answers-design.md §5.3 and §5.6, critique A13, A14, D4 and E; plan steps FA0-2 and
// FA1-6). Owner: fast-answers.
//
// The controller side of fast answers. FA0-2 puts FA0-1's pure fast_turn meter (`Conversation/Logic/
// FastAnswerMetrics.swift`) on today's path: one `fast_turn` per lookup turn, so today's builds log the baseline in the
// format the speculative paths use. The meter's hooks only note times: the answer's audio, the 30 s timeout and the
// conversation's end write the records.
// - State lives beside the controller in a weak-keyed table (as `RecentContextState`), so ConversationController.swift
//   gets no stored property.
// - Hooks, one statement at each site: speech stopped with the mic open (S, after r2's bare-name release), the input
//   transcription's delta (timing only, D4: nothing fires on a delta) and its completion (after handleWearerTranscript,
//   so the addressing decision stays first), the model's quick_search call (its arguments done), the router's search
//   for it (`toolRouterQuickSearchStarted`, its quick_start: a call answered without a search, such as leave-now's phone
//   answer, is no lookup turn and writes nothing), the result card (`toolRouterResultCardShown`), the answer's audio (a
//   response that delivers the call, `tools.deliveries`), the ticker, a new call (openCall) and the conversation's end
//   (after the router's cancelAll).
// - TF-1 follow-up (critique A8): the model's quick_search call is also noted for the thinking ack, with its response
//   and time (`lookupCall`), and `fastLookupCallPending` tells the ack's rule (`LookupEarcons`) that this turn's lookup
//   call is not run yet. That is the one thing here an earcon reads; it sends and shows nothing. A skipped ack is
//   logged once per turn (`fastAckSkipped`: `fast_ack_skipped`, its `why` a code).
// - FA1-6 (§5.3 with critique A1, A5, A13, B and C; trigger (a) only, the server's transcript of his words): with
//   Settings › Listening › Fast answers on (`experience.fastAnswers`, default OFF), the completed transcript, classified
//   with the phone-intent chain's claim query as the exclusion list, may fire a speculative quick search
//   (`api.quickSearch(..., speculative: true)` with the model path's context). The pure book
//   (`Conversation/Logic/SpeculativeLookup.swift`) decides; this file only executes its actions. Fired only for the
//   current item, with the mic open and no memo, never for an item r2 still holds as side talk, and in strict mode only
//   for a line that names Aster. The router's seams (+ToolDelegate): the claim (the item the call's response answers, r2's
//   addressing book), the adoption (an answer in hand, or the spec's own task still running) and the cancels. The specs
//   end with the router's tasks (the end, a reconnect, a fresh call, offline, the background park: its cancelAll); only
//   the renewal hand-over keeps them. The ticker ends a spec at its TTL. An answer in hand's fact image is fetched early
//   only for a high spec of an addressed turn (critique C). Off, every path is today's: nothing fires, nothing is asked.
//   Its follow-up (the FA1-6 skeptic's nit): turned off mid-conversation, the specs no call has adopted end at once
//   (`fastAnswersSettingsApplied`, from applyExperience: fast_cancel off).
// - His words stay in RAM inside the book (the match needs them) and are never logged or stored. Every fast_* event goes
//   through FastProbe (A13): numbers, bools, codes and ids only; a skip is logged once per item.
// Times are the controller's monotonic seconds: the server events' receive times and `now`. Nothing here is
// hardware-verified.

import Foundation

/// Per-controller fast-answers state, beside the controller (a weak-keyed table, as `RecentContextState`).
@MainActor
final class FastAnswersState {
    /// The rules file, read once: A7's freshness classes for fast_turn, and FA1-6's detector and match. nil when it is
    /// missing or malformed, which leaves `freshness` null and fast answers off (no book).
    nonisolated static let rules: FastAnswerRules? = FastAnswerRules.load()
    /// One fast_turn per lookup turn (FA0-1).
    var meter = FastTurnMeter(rules: FastAnswersState.rules)
    /// TF-1 follow-up: the latest quick_search call, noted when its arguments are done (`fastModelCall`): the response
    /// that carries it and when. `fastLookupCallPending` reads it for the thinking ack.
    var lookupCall: (responseId: String?, at: Double)?
    /// TF-1 follow-up: the end of speech of the turn whose skipped ack was logged (once per turn).
    var ackSkipLoggedFor: Double?
    /// FA1-6: the speculative book (his words stay in it, RAM only); nil without the rules file.
    var book: SpeculativeBook? = FastAnswersState.rules.map { SpeculativeBook(rules: $0) }
    /// FA1-6: each spec's request while it runs, by book id (an adopted one is the router's to await).
    var tasks: [Int: Task<SpecOutcome, Never>] = [:]
    /// FA1-6 (critique C): the specs whose sure answer in hand has a fact image, by book id: whether the phone fetched it
    /// early. fast_image is written when that answer is adopted (used) or ends unused.
    var images: [Int: Bool] = [:]

    private static let table = NSMapTable<AnyObject, FastAnswersState>.weakToStrongObjects()

    static func state(for owner: AnyObject) -> FastAnswersState {
        if let existing = table.object(forKey: owner) { return existing }
        let created = FastAnswersState()
        table.setObject(created, forKey: owner)
        return created
    }
}

extension ConversationController {
    var fastAnswersState: FastAnswersState { FastAnswersState.state(for: self) }

    // MARK: Hooks (one statement at each site)

    /// `speech_stopped` with the mic open: the item's S, with the phone's own end of speech that this stop's turn timing
    /// has just taken (`localEosNs`, A16).
    func fastSpeechStopped(itemId: String?, at t: Double) {
        guard let itemId else { return }
        let localEnd = turns.last?.localEosNs.map { Double($0) / 1e9 }
        fastAnswersState.meter.speechStopped(itemId: itemId, at: t, localEndOfSpeech: localEnd)
    }

    /// The input transcription's delta: timing only (D4: nothing fires on a delta). The meter keeps the item's first.
    func fastServerDelta(itemId: String?, at t: Double) {
        guard let itemId else { return }
        fastAnswersState.meter.transcriptDelta(itemId: itemId, at: t)
    }

    /// The input transcription completed (after handleWearerTranscript): fast_turn's `transcript_ms` (A14).
    func fastTranscriptTiming(itemId: String?, at t: Double) {
        guard let itemId else { return }
        fastAnswersState.meter.transcriptCompleted(itemId: itemId, at: t)
    }

    /// FA1-6, trigger (a): the input transcription completed, after handleWearerTranscript, so r2's decision on a declined
    /// item (handleDeclinedTranscript, decideDecline: its override takes the item out of sideTalkItemIds) has already run.
    /// With fast answers on, the rules file read, the mic open, no memo recording and a server with the quick route, his
    /// words are classified (the phone-intent chain's claim query is the exclusion list) and the book decides: it fires
    /// at most one spec, or logs why not once per item (fast_skip): a claimed item, a late transcript, a declined one, a
    /// detector reason, strict mode without the name, its budgets or the pacer. A line that is no lookup logs nothing.
    func fastServerText(itemId: String?, text raw: String, at t: Double) {
        guard experience.fastAnswers, let itemId, let rules = FastAnswersState.rules, fastAnswersState.book != nil,
              gate.isOpen, memo == nil, !api.quickRouteMissing else { return }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let status = SpecItemStatus(isCurrent: currentInputItemId == nil || itemId == currentInputItemId,
                                    declined: sideTalkItemIds.contains(itemId),
                                    strictNoName: addressing.strict && !FastAnswerIntent.namesAster(text, rules: rules))
        let verdict = FastAnswerIntent.classify(text, rules: rules, exclusions: .chain(phoneIntentClaimant(of: text)))
        let actions = fastAnswersState.book?.heard(itemId: itemId, utterance: text, isFinal: true, source: .serverFinal,
                                                   verdict: verdict, item: status, route: api.quickRouteStatus(),
                                                   place: toolRouterQuickContext().place, at: t) ?? []
        fastRun(actions, item: itemId)
    }

    /// The model's quick_search call (its arguments are done) opens a lookup turn for the wearer item its response answers
    /// (r2's addressing book; nil: the latest item that stopped within 30 s). `preamble`: that response had audio before
    /// the call ("Checking."). The query is measured, never kept. An invalid query starts no search, so no turn.
    func fastModelCall(_ call: RealtimeFunctionCall, at t: Double) {
        guard call.name == AsterTool.quickSearch.rawValue,
              let raw = JSONValue.decode(Data(call.arguments.utf8))?["query"]?.stringValue,
              let query = QuickSearchRequest.cleanQuery(raw) else { return }
        fastAnswersState.lookupCall = (responseId: call.responseId ?? currentResponseId, at: t)   // TF-1 follow-up
        let ownResponse = call.responseId == nil || call.responseId == currentResponseId
        let item = addressingBook.item(ofResponse: call.responseId ?? currentResponseId)
        fastAnswersState.meter.modelCall(callId: call.callId, itemId: item, at: t, query: query,
                                         preamble: ownResponse && responseHadAudio)
    }

    /// TF-1 follow-up (the skeptic's should-fix (b)): this turn's lookup call (its arguments done at or after his end of
    /// speech, `since`) is not run yet: its response is still open, or the router is still running that response's calls
    /// (`ToolRouter.batchRunning`, which starts at its done). An answer in hand would land the moment it runs (FA1-5's
    /// ready adoption), so the thinking ack waits for it. An earlier turn's call, and any other open response, never
    /// hold it.
    func fastLookupCallPending(since: Double) -> Bool {
        guard let call = fastAnswersState.lookupCall, call.at >= since else { return false }
        return (responseActive && currentResponseId == call.responseId) || tools.batchRunning
    }

    /// TF-1 follow-up: the thinking ack was due (every other rule of `maybePlayAck` held) and `LookupEarcons` said no.
    /// When this turn's result chime or its create stopped it for good (`LookupEarcons.skip`), `fast_ack_skipped` is
    /// logged once for the turn with that code. A wait (a delivery running, the lookup call not run yet) logs nothing:
    /// the next tick asks again.
    func fastAckSkipped(since: Double) {
        guard fastAnswersState.ackSkipLoggedFor != since,
              let why = LookupEarcons.skip(endOfSpeech: since, lastResultEarconAt: tools.lastResultEarconAt,
                                           lastResultCreateAt: tools.lastResultCreateAt) else { return }
        fastAnswersState.ackSkipLoggedFor = since
        fastLog(FastProbe(.ackSkipped).with(.why, why))
    }

    /// The router began a quick search for the call (`toolRouterQuickSearchStarted`, its quick_start): the turn is a
    /// lookup. A call the router answers without one (leave-now's phone answer, a board refusal, a join of a running
    /// search of the same query) writes no fast_turn.
    func fastSearchStarted(callId: String) {
        fastAnswersState.meter.searchStarted(callId: callId)
    }

    /// A result card went up for the call (`toolRouterResultCardShown`): `s_to_card_ms`.
    func fastCardShown(callId: String, at t: Double) {
        fastNoteResult(callId)
        fastAnswersState.meter.cardShown(callId: callId, at: t)
    }

    /// The answer's audio started: the lookups this response delivers (`tools.deliveries`) are written now.
    func fastAnswerAudio(responseId: String?, at t: Double) {
        let callIds = responseId.flatMap { tools.deliveries.byResponse[$0] }?.map(\.callId) ?? []
        for callId in callIds { fastNoteResult(callId) }
        fastLog(fastAnswersState.meter.answerAudio(callIds: callIds, at: t))
    }

    /// The ticker: a spec unused at its TTL ends (FA1-6, fast_cancel ttl), and a lookup turn with no answer audio 30 s
    /// after its call is written with null answer timings.
    func fastTick(at t: Double) {
        fastRun(fastAnswersState.book?.expire(at: t) ?? [], item: nil)
        fastLog(fastAnswersState.meter.tick(at: t))
    }

    /// FA1-6: openCall connected (after the recent-context item, before conv_connected). A new call other than a renewal's
    /// close-then-open starts with no spec: one still running ends (`end`) and his words go; the minute's fire count stays
    /// (the server counted those calls). The router's cancelAll, which such a call runs first, has normally done this
    /// already. A rotation keeps the book, as the renewal hand-over does.
    func fastAnswersConnected(kind: CallKind) {
        guard kind != .rotation else { return }
        fastEndSpecs(.end)
    }

    /// FA1-6 follow-up (the skeptic's nit): the settings were applied (applyExperience, on every change). With
    /// Settings › Listening › Fast answers off, every spec no call has adopted ends now (fast_cancel off, its request
    /// cancelled), so nothing more is sent, fetched or logged for it and the model's call runs today's search; an
    /// adopted one is its call's own search and runs on. With the switch on, or no spec (it was never on), nothing.
    func fastAnswersSettingsApplied() {
        guard !experience.fastAnswers else { return }
        fastEndSpecs(.off)
    }

    /// The conversation ended (teardownConversation, after the router's cancelAll): every spec still in the book ends
    /// (normally the router's cancelAll has ended them), every open lookup turn is written now with null answer timings,
    /// and the meter forgets the rest.
    func fastAnswersStop(reason: String) {
        fastEndSpecs(SpecCancelReason(rawValue: reason) ?? .end)
        fastLog(fastAnswersState.meter.flush())
    }

    // MARK: The router's seams (FA1-6; +ToolDelegate forwards them)

    /// The model's quick_search call from `responseId` begins a search (startQuick, after leave-now's shortcut, the
    /// same-query check and the board's admission): the item that response answers (r2's addressing book) is claimed, so a
    /// later transcript of it fires nothing (§9.11). It sends nothing, so it runs whatever the switch says.
    func fastClaim(responseId: String?) {
        guard let item = addressingBook.item(ofResponse: responseId) else { return }
        fastAnswersState.book?.claim(itemId: item)
    }

    /// The router asks (with ToolRouterFlags.fastAnswers on) whether the call adopts a spec. The newest spec the model's
    /// `query` strictly matches (SpeculativeMatch) is adopted, at most once, whichever item fired it: a follow-up such as
    /// "check online" adopts the spec of the question before (§9.4), and fast_adopt says whether the call answers the
    /// spec's own item. An answer in hand is used at once; a spec still running hands the router its own task. Logged
    /// fast_adopt (and fast_image for an answer in hand with a fact image), or fast_miss; codes only.
    func fastAdopt(callId: String, query: String, responseId: String?) -> SpecAdoptionHandle? {
        let state = fastAnswersState
        let t = now
        guard experience.fastAnswers, let adoption = state.book?.adopt(callId: callId, modelQuery: query, at: t) else {
            return nil
        }
        let call = ProbeId(callId)
        let callItem = addressingBook.item(ofResponse: responseId)
        switch adoption {
        case .ready(let entry, let reverse):
            guard case .ready(let result, let arrivedAt) = entry.state else { return nil }
            fastLog(.adopt(callId: call, spec: entry.id, state: .ready, reverse: reverse,
                           leadMs: FastProbe.ms(t - entry.firedAt), ageMs: FastProbe.ms(t - arrivedAt),
                           sameItem: callItem.map { $0 == entry.itemId }))
            if let prefetched = state.images.removeValue(forKey: entry.id) {
                fastLog(.image(spec: entry.id, prefetched: prefetched, used: true))
            }
            state.meter.adopted(callId: callId, state: .ready)
            return SpecAdoptionHandle(specId: entry.id, query: entry.query, firedAt: entry.firedAt,
                                      state: .ready(result, arrivedAt: arrivedAt))
        case .inFlight(let entry, let reverse):
            guard let task = state.tasks[entry.id] else { return nil }
            fastLog(.adopt(callId: call, spec: entry.id, state: .inflight, reverse: reverse,
                           leadMs: FastProbe.ms(t - entry.firedAt), ageMs: nil,
                           sameItem: callItem.map { $0 == entry.itemId }))
            state.meter.adopted(callId: callId, state: .inflight)
            return SpecAdoptionHandle(specId: entry.id, query: entry.query, firedAt: entry.firedAt, state: .inFlight(task))
        case .miss(let reason, let reverse):
            fastLog(.miss(callId: call, reason: reason, reverse: reverse, liveSpecs: state.book?.liveSpecs(at: t) ?? 0))
            return nil
        }
    }

    /// The router's tasks all ended (`.end`: the conversation's end, a reconnect or a fresh call, offline, the background
    /// park; never the renewal hand-over), a cancel command (`.cancelCommand`: every spec not adopted), or the switch
    /// went off (`.off`, `fastAnswersSettingsApplied`: the same). Each spec that ends has its request cancelled (the
    /// server's peer monitor then drops its race) and logs fast_cancel. The router's seam calls it whatever the switch
    /// says (it sends nothing); with the switch off, the only spec still running is one a call adopted before then.
    func fastEndSpecs(_ reason: SpecCancelReason) {
        fastRun(fastAnswersState.book?.cancelAll(reason: reason) ?? [], item: nil)
    }

    // MARK: Private

    /// Executes the book's actions in order: a cancel (the spec's request too), a skip's log line, a fire.
    private func fastRun(_ actions: [SpeculativeBook.Action], item: String?) {
        let state = fastAnswersState
        for action in actions {
            switch action {
            case .fire(let entry):
                fastFire(entry)
            case .cancel(let id, let reason):
                state.tasks.removeValue(forKey: id)?.cancel()
                fastLog(.cancel(spec: id, reason: reason))
                if let prefetched = state.images.removeValue(forKey: id) {
                    fastLog(.image(spec: id, prefetched: prefetched, used: false))
                }
            case .skip(let skip):
                fastLog(.skip(skip, item: ProbeId(item)))
            }
        }
    }

    /// Sends the spec's query (his words, cleaned) as a speculative quick search, with exactly the model path's context
    /// (`toolRouterQuickContext`: the time zone, and the place only with City only and the F2 setting, which the book
    /// kept for the match). AsterAPI paces it on a server without spec admission; its answer or error code comes back to
    /// `fastSpecReturned`.
    private func fastFire(_ entry: SpecEntry) {
        let state = fastAnswersState
        let api = self.api
        let zone = toolRouterQuickContext().timeZone
        let query = entry.query
        let place = entry.place
        let task = Task {
            await SpecOutcome.of { try await api.quickSearch(query: query, timeZone: zone, place: place, speculative: true) }
        }
        state.tasks[entry.id] = task
        state.meter.specFired(itemId: entry.itemId, at: entry.firedAt)
        fastLog(.fire(entry))
        Task { @MainActor [weak self] in
            let outcome = await task.value
            self?.fastSpecReturned(entry, outcome)
        }
    }

    /// A spec's request came back. One the book cancelled meanwhile (fast_cancel said so), or forgot with the
    /// conversation, adds nothing. Otherwise the book has its answer or its error, fast_turn its round trip (a send-time
    /// skip sent nothing and has none), fast_result is logged, and a sure answer with a fact image that no call has
    /// adopted yet gets its image fetched early when `SpecImagePrefetch` allows.
    private func fastSpecReturned(_ fired: SpecEntry, _ outcome: SpecOutcome) {
        let state = fastAnswersState
        state.tasks[fired.id] = nil
        guard let entry = state.book?.entry(id: fired.id), entry.state == .inFlight else { return }
        let t = now
        state.book?.resultArrived(id: fired.id, result: outcome.result, error: outcome.error, at: t)
        let ms = FastProbe.ms(t - fired.firedAt)
        if !(outcome.error.map(AsterAPI.quickSpecSkipCodes.contains) ?? false) {
            state.meter.specReturned(itemId: fired.itemId, ms: ms, serverMs: outcome.result?.elapsedMs,
                                     provider: outcome.result?.provider.flatMap(FastProvider.init(rawValue:)))
        }
        fastLog(.result(spec: fired.id, result: outcome.result, error: ProbeCode(outcome.error), ms: ms,
                        admission: api.quickSpecAdmission))
        guard let result = outcome.result, entry.adoptedBy == nil, let url = SpecImagePrefetch.image(of: result) else {
            return
        }
        let prefetch = SpecImagePrefetch.allowed(confidence: entry.confidence, addressed: fastItemAddressed(entry.itemId),
                                                 imagesOn: experience.flagLensImages)
        if prefetch { toolRouterPrefetchImage(url) }
        state.images[entry.id] = prefetch
    }

    /// The item's turn was for Aster: not held as side talk, and either the current turn and addressed, or an earlier
    /// turn Aster answered.
    private func fastItemAddressed(_ item: String) -> Bool {
        guard !sideTalkItemIds.contains(item) else { return false }
        return item == currentInputItemId ? turnAddressed : answeredItemIds.contains(item)
    }

    /// The call's stored answer (the router's task results): its server race time and winner, for the record.
    private func fastNoteResult(_ callId: String) {
        guard case .answer(_, let result)? = tools.taskResults.get(callId, now: tools.now) else { return }
        fastAnswersState.meter.result(callId: callId, serverMs: result.elapsedMs,
                                      provider: result.provider.flatMap(FastProvider.init(rawValue:)))
    }

    private func fastLog(_ records: [FastTurnRecord]) {
        for record in records { fastLog(record.probe) }
    }

    private func fastLog(_ probe: FastProbe) {
        log.log(probe.name, data: probe.data)
    }
}
