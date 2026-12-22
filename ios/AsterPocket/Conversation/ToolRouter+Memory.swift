// ToolRouter memory tools: remember, propose_memory, recall, forget, and the lens actions on
// memory cards (LENS_EXPERIENCE.md §5.8, §8.2, T6; plan D2). Owner: P3.
//
// - remember needs the basis guard (`RememberGuard`): `user_asked` needs save intent in the
//   wearer's latest transcript (newer than any injected text); `user_agreed` needs an open
//   offer (<= 30 s) and a yes. Otherwise it is downgraded to an Offer card and returns
//   {"saved":false,"pending_confirmation":true,"offer_id"}.
// - The stored text is exactly what the offer / saved card showed; the lens shows at most
//   78 characters at a word boundary and the phone has the rest ("Full text on phone").
// - "Saved" only after the store returns the new id. Saved / Forgotten cards carry Undo for
//   the Undo window; Undo of a save deletes, Undo of a forget restores (server-limited, D2).
// - An ambiguous forget never guesses: it asks by voice and on the phone.
// - The offer card focuses Not now, clears after 10 s of silence; a spoken yes stays valid 30 s.
// - T6: an offer exists only once its card was SENT to the lens with the exact text. When the
//   lens cannot take it (off, hidden, dismissed, cards off, lost, paused for mic loss, probe),
//   no offer is opened: the tool returns `lens_unavailable`, a spoken yes can never save it,
//   and the phone shows the exact text with Save / Not now instead.
// No automatic retries; note text is never logged. Nothing here is hardware-verified.
//
// Memory v2 (docs/memory/BUILD_PLAN.md §6 M2): when the session runs on the phone vault
// (`memoryPath == .vault`), every memory tool and lens act goes to `MemoryConversation`
// (Conversation/Logic) instead; this router is its host (cards, injections, logs, the keyed hash
// and the offer book's persistence). The legacy path above is unchanged.

import CryptoKit
import Foundation
import Security

extension ToolRouter {
    /// A recalled memory card (show_card kind memory) went to the lens: lens Forget targets it.
    func noteMemoryCard(cardId: String, memoryId: String) {
        if let engine = vaultEngine { engine.noteRecalledCard(cardId: cardId, alias: memoryId); return }
        memoryCards[cardId] = memoryId
    }

    /// Lens Save on an offer card (a deliberate swipe + pinch, §5.8).
    func saveOffer(cardId: String?) async {
        if let engine = vaultEngine { await engine.lensSave(cardId: cardId); return }
        let id = cardId.flatMap { offerCards[$0] } ?? offers.latestId
        guard let id, let fact = offers.acceptable(id: id, now: now) else { return }
        offers.consume(id: id)
        let outcome = await save(fact: fact)
        if case .saved(let item) = outcome {
            // The model did not see this happen: tell it, without asking for speech.
            inject("[Note from the Aster phone app: the wearer pinched Save on the lens. Saved note "
                   + "\(item.id): \"\(String(item.fact.prefix(200)))\". Do not repeat it.]")
        }
    }

    /// Lens Not now on an offer card.
    func declineOffer(cardId: String?) {
        if let engine = vaultEngine { Task { @MainActor in await engine.lensNotNow(cardId: cardId) }; return }
        let id = cardId.flatMap { offerCards[$0] } ?? offers.latestId
        guard let id else { return }
        offers.consume(id: id)
        if let cardId { delegate?.toolRouterClearCard(cardId) }
    }

    /// Lens Forget on a recalled card.
    func forgetShown(cardId: String) async {
        if let engine = vaultEngine { _ = await engine.lensForget(cardId: cardId); return }
        guard let memoryId = memoryCards[cardId], let item = memory?.item(id: memoryId) else { return }
        _ = await forgetItem(item)
    }

    /// Lens Undo / "undo that" inside the Undo window (§5.8). Returns true when undone.
    @discardableResult
    func undoLast() async -> Bool {
        if let engine = vaultEngine { return await engine.undo() }
        guard let last = lastUndoable, now - last.at <= undoWindow.seconds, let memory else { return false }
        lastUndoable = nil
        do {
            switch last.action {
            case .saved(let item):
                try await memory.forget(id: item.id)
                delegate?.toolRouterMemoryRemoved(item.id)
                inject("[Note from the Aster phone app: the wearer undid saving note \(item.id). It is no longer saved.]")
            case .forgotten(let item):
                try await memory.restore(id: item.id)
                delegate?.toolRouterMemorySaved(memory.item(id: item.id) ?? item)
                inject("[Note from the Aster phone app: the wearer undid forgetting note \(item.id). It is saved again.]")
            }
            if let cardId = last.cardId { delegate?.toolRouterClearCard(cardId) }
            log.log("memory_undo", data: ["ok": true])
            return true
        } catch {
            log.log("memory_undo", data: ["ok": false, "error": .string(Self.code(error))])
            _ = await delegate?.toolRouterPresentAppCard(.problem(glyph: .exclamationTriangle, fact: "Can't undo",
                                                                  wayOut: "Change it on the phone"),
                                                         primary: .done, secondary: nil)
            delegate?.toolRouterPlay(.problem)
            return false
        }
    }

    /// MEMORY lines for the context block (recalled items only: relevant, never the whole store).
    func memoryContextLines(timeZone: TimeZone) -> [String] {
        guard let memory else { return [] }
        return recalledIds.suffix(3).compactMap { id in
            memory.item(id: id).map { ConversationContext.memoryLine(id: $0.id, fact: $0.fact, savedAt: $0.savedAt, timeZone: timeZone) }
        }
    }


    // MARK: - Memory tools

    enum SaveOutcome { case saved(MemoryItem), full(Int), failed(String) }

    func remember(_ call: RealtimeFunctionCall, legacy: Bool) async -> JSONValue {
        guard let memory, memory.enabled else { return ["saved": false, "error": "memory_off"] }
        let args = JSONValue.decode(Data(call.arguments.utf8))
        let fact = (args?["fact"]?.stringValue ?? args?["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fact.isEmpty else { return ["saved": false, "error": "invalid_arguments"] }
        let basis: String? = legacy ? (args?["user_asked_to_save"]?.boolValue == true ? RememberBasis.userAsked.rawValue : nil)
                                    : args?["basis"]?.stringValue
        let offerId = args?["offer_id"]?.stringValue
        let gen = generation
        // The transcript of the wearer's turn can land after response.done: wait briefly.
        let deadline = now + saveIntentWaitSeconds
        var verdict = evaluateRemember(fact: fact, basis: basis, offerId: offerId)
        while case .offer = verdict, now < deadline, gen == generation {
            try? await Task.sleep(nanoseconds: 200_000_000)
            verdict = evaluateRemember(fact: fact, basis: basis, offerId: offerId)
        }
        guard gen == generation else { return ["saved": false, "error": "cancelled"] }
        switch verdict {
        case .offer(let offered):
            log.log("tool_save_refused", data: ["call_id": .string(call.callId), "reason": "guard",
                                                "basis": basis.map { .string($0) } ?? .null])
            guard let id = await openOffer(fact: offered) else { return Self.lensUnavailableOutput }
            return ["saved": false, "pending_confirmation": true, "offer_id": .string(id),
                    "note": "The lens is asking the wearer. Say nothing more about it."]
        case .save(let toSave, let consumed):
            if let consumed { offers.consume(id: consumed) }
            switch await save(fact: toSave) {
            case .saved(let item):
                var out: [String: JSONValue] = ["saved": true, "memory_id": .string(item.id), "fact": .string(item.fact)]
                if let at = item.savedAt { out["saved_at"] = .string(ISO8601DateFormatter().string(from: at)) }
                return .object(out)
            case .full(let limit):
                return ["saved": false, "error": "full", "limit": .int(limit),
                        "note": "Memory is full. Tell the wearer in one sentence; they can say 'forget …' to make room."]
            case .failed(let code):
                return ["saved": false, "error": .string(code), "note": "Say: That didn't save."]
            }
        }
    }

    func evaluateRemember(fact: String, basis: String?, offerId: String?) -> RememberGuard.Verdict {
        let utterance = delegate?.toolRouterLatestUtterance()
        let verdict = RememberGuard.evaluate(fact: fact, basis: basis, offerId: offerId, latestUtterance: utterance?.text,
                                             utteranceIsFresh: (utterance?.at ?? 0) > lastInjectionAt, offers: offers, now: now)
        // Build A (BACKLOG A1): "Remember something" -> "What should I remember?" -> "My locker
        // code is 1968": the intent of the previous addressed turn carries one turn, and the fact
        // must come from the wearer's own words (the v2 grounding rule; the 5-note path has none).
        guard case .offer = verdict, basis == RememberBasis.userAsked.rawValue,
              let lines = delegate?.toolRouterMemoryTurnContext().addressedUtterances.filter({ $0.at > lastInjectionAt }),
              let latest = lines.last, MemorySaveIntent.carries(previous: lines.dropLast().last, latest: latest),
              MemoryGrounding.check(fact: fact, sources: lines.suffix(2).map(\.text)).grounded else { return verdict }
        log.log("memory_intent_carried", data: ["via": "previous_turn", "path": "legacy"])
        return .save(fact: fact.trimmingCharacters(in: .whitespacesAndNewlines), consumedOfferId: nil)
    }

    func save(fact: String) async -> SaveOutcome {
        guard let memory else { return .failed("memory_off") }
        do {
            let item = try await memory.save(fact: fact)
            let card = await delegate?.toolRouterPresentAppCard(
                .memory(header: .saved, fact: Self.lensFact(item.fact).text, meta: "Undo for \(Int(undoWindow.seconds)) s"),
                primary: .done, secondary: .undo)
            lastUndoable = (.saved(item), now, card?.cardId)
            scheduleClear(card?.cardId, after: undoWindow.seconds)
            delegate?.toolRouterMemorySaved(item)
            log.log("memory_saved", data: ["len": .int(item.fact.count)])
            return .saved(item)
        } catch MemoryStoreError.full(let limit) {
            _ = await delegate?.toolRouterPresentAppCard(.problem(glyph: .exclamationTriangle, fact: "Memory full",
                                                                  wayOut: "Forget a note to make room"),
                                                         primary: .done, secondary: nil)
            delegate?.toolRouterPlay(.problem)
            return .full(limit)
        } catch {
            let code = Self.code(error)
            _ = await delegate?.toolRouterPresentAppCard(.problem(glyph: .exclamationTriangle, fact: "Not saved", wayOut: "Try again"),
                                                         primary: .done, secondary: nil)
            delegate?.toolRouterPlay(.problem)
            log.log("memory_save_failed", data: ["error": .string(code)])
            return .failed(code)
        }
    }

    func proposeMemory(_ call: RealtimeFunctionCall) async -> JSONValue {
        guard let memory, memory.enabled else { return ["error": "memory_off"] }
        let args = JSONValue.decode(Data(call.arguments.utf8))
        let fact = (args?["fact"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fact.isEmpty else { return ["error": "invalid_arguments"] }
        guard let id = await openOffer(fact: fact) else { return Self.lensUnavailableOutput }
        return ["offer_id": .string(id), "note": "Ask 'Save that?' in 3 words or fewer."]
    }

    /// The offer could not be shown on the lens: nothing is pending, a yes cannot save it. No
    /// "error" key (FIX_PLAN §4.3 item 4): the prompt says never to mention errors, and the key
    /// invited it. The `memory_offer_not_shown` log keeps `error: lens_unavailable`.
    static let lensUnavailableOutput: JSONValue = [
        "saved": false, "pending": "phone",
        "note": .string("Say only: \"It's on your phone if you want to save it.\" Do not ask for a yes. "
            + "Do not mention the lens."),
    ]

    /// Offer card (§5.8): focus on Not now; clears after 10 s of silence; a spoken yes stays
    /// valid 30 s. The stored text will be exactly this fact. Returns the offer id only when the
    /// card was SENT (T6: the wearer can see the exact text); otherwise the exact text goes to
    /// the phone as a Save / Not now notice and no offer exists for a spoken yes.
    func openOffer(fact: String) async -> String? {
        let id = "o_" + String(UUID().uuidString.prefix(8)).lowercased()
        let lens = Self.lensFact(fact)
        let card = await delegate?.toolRouterPresentAppCard(
            .memory(header: .offer, fact: lens.text, meta: lens.didCut ? "Full text on phone" : nil),
            primary: .notNow, secondary: .save)
        guard let card, card.sent, let cardId = card.cardId else {
            log.log("memory_offer_not_shown", data: ["reason": .string(card?.reason?.rawValue ?? "no_lens"),
                                                     "error": "lens_unavailable", "len": .int(fact.count)])
            delegate?.toolRouterOfferOnPhone(fact: fact)
            return nil
        }
        offers.open(id: id, fact: fact, now: now)
        offerCards[cardId] = id
        scheduleClear(cardId, after: LensTiming.offerSilence)
        return id
    }

    /// Phone Save on an offer the lens could not show (the wearer read the exact text there).
    func saveFromPhone(fact: String) async {
        if let engine = vaultEngine { await engine.phoneSave(); return }
        let outcome = await save(fact: fact)
        if case .saved(let item) = outcome {
            inject("[Note from the Aster phone app: the wearer tapped Save on the phone. Saved note "
                   + "\(item.id): \"\(String(item.fact.prefix(200)))\". Do not repeat it.]")
        }
    }

    func recall(_ call: RealtimeFunctionCall, legacy: Bool) async -> JSONValue {
        guard let memory, memory.enabled else { return ["error": "memory_off"] }
        await memory.ensureLoaded()
        let query = legacy ? "" : (JSONValue.decode(Data(call.arguments.utf8))?["query"]?.stringValue ?? "")
        let found = Array(memory.matches(query).prefix(legacy ? memory.limit : 3))
        // Build A voice memos live in the vault even before the notes move there (owner M).
        if !legacy, let vault, vault.state == .ready {
            let memoHits = MemoSearch.matches(vault.memos, query: query)
            if !memoHits.isEmpty, MemoSearch.asksAboutMemos(query) || found.isEmpty {
                return await memoRecallOutput(memoHits, query: query)
            }
        }
        for item in found where !recalledIds.contains(item.id) { recalledIds.append(item.id) }
        for item in found where !responseMemoryIds.contains(item.id) { responseMemoryIds.append(item.id) }
        let list: [JSONValue] = found.map { item in
            var o: [String: JSONValue] = ["memory_id": .string(item.id), "fact": .string(String(item.fact.prefix(600)))]
            if let at = item.savedAt { o["saved_at"] = .string(ISO8601DateFormatter().string(from: at)) }
            return .object(o)
        }
        var out: [String: JSONValue] = ["memories": .array(list), "count": .int(memory.items.count), "limit": .int(memory.limit)]
        if found.isEmpty {
            out["note"] = "No saved note matches. Say so in a few words."
        } else {
            // Saved notes go on the lens, not out loud, unless asked (docs/DISCRETION_SPEC.md §3).
            let lensAvailable = delegate?.toolRouterValidationContext()?.availability == .available
            // Only this turn's own words count as "asked aloud": a recall can run before its
            // transcript lands, and an earlier "read it out" must not unlock this one (review fix).
            let askedAloud = PrivateDelivery.asksAloud(delegate?.toolRouterCurrentTurnUtterance())
            let hint = PrivateDelivery.recallHint(privateToLens: privateToLens, lensAvailable: lensAvailable,
                                                  wearerAskedAloud: askedAloud)
            for (k, v) in hint { out[k] = v }
            lastRecall = (now, hint["delivery"]?.stringValue == "aloud_ok")
        }
        return .object(out)
    }

    /// Memo hits on the 5-note path: items (kind memo) and the top memo's card.
    func memoRecallOutput(_ memos: [VoiceMemo], query: String) async -> JSONValue {
        let date = Date()
        let calendar = Calendar.current
        var shown = false
        if let top = memos.first {
            let card = await delegate?.toolRouterPresentAppCard(MemoRecall.card(top, query: query, now: date, calendar: calendar),
                                                                primary: .done, secondary: nil)
            shown = card?.sent == true
        }
        log.log("memory_recall", data: ["count": .int(memos.count), "memo": true, "shown": .bool(shown), "path": "legacy"])
        return ["count": .int(memos.count), "shown": .bool(shown),
                "items": .array(memos.map { MemoRecall.item($0, query: query, now: date, calendar: calendar) }),
                "note": .string(MemoRecall.note(cardShown: shown))]
    }

    func forget(_ call: RealtimeFunctionCall) async -> JSONValue {
        guard let memory, memory.enabled else { return ["forgotten": false, "error": "memory_off"] }
        await memory.ensureLoaded()
        let key = (JSONValue.decode(Data(call.arguments.utf8))?["memory_id"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return ["forgotten": false, "error": "invalid_arguments"] }
        let candidates: [MemoryItem]
        if let exact = memory.item(id: key) { candidates = [exact] } else { candidates = memory.matches(key) }
        switch candidates.count {
        case 0:
            return ["forgotten": false, "error": "not_found", "note": "No saved note matches. Say so."]
        case 1:
            return await forgetItem(candidates[0])
        default:
            // Never guess (§5.8): ask by voice and on the phone.
            delegate?.toolRouterAmbiguousForget(Array(candidates.prefix(3)))
            return ["forgotten": false,
                    "ambiguous": .array(candidates.prefix(3).map { ["memory_id": .string($0.id), "fact": .string(String($0.fact.prefix(120)))] }),
                    "note": "Ask which one, in a few words."]
        }
    }

    func forgetItem(_ item: MemoryItem) async -> JSONValue {
        guard let memory else { return ["forgotten": false, "error": "memory_off"] }
        do {
            try await memory.forget(id: item.id)
            let card = await delegate?.toolRouterPresentAppCard(
                .memory(header: .forgotten, fact: Self.lensFact(item.fact).text, meta: "Undo for \(Int(undoWindow.seconds)) s"),
                primary: .done, secondary: .undo)
            lastUndoable = (.forgotten(item), now, card?.cardId)
            scheduleClear(card?.cardId, after: undoWindow.seconds)
            recalledIds.removeAll { $0 == item.id }
            delegate?.toolRouterMemoryRemoved(item.id)
            return ["forgotten": true, "memory_id": .string(item.id)]
        } catch {
            let code = Self.code(error)
            _ = await delegate?.toolRouterPresentAppCard(.problem(glyph: .exclamationTriangle, fact: "Not forgotten",
                                                                  wayOut: "Try again on the phone"),
                                                         primary: .done, secondary: nil)
            delegate?.toolRouterPlay(.problem)
            return ["forgotten": false, "error": .string(code)]
        }
    }

    /// The memory card shows the first 78 characters at a word boundary; the phone has the rest.
    static func lensFact(_ fact: String) -> (text: String, didCut: Bool) {
        LensText.cutAtWord(fact, limit: LensBudget.fact)
    }

    func scheduleClear(_ cardId: String?, after seconds: Double) {
        guard let cardId else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self else { return }
            // An offer card clears after 10 s of silence (= No for the card); the spoken yes
            // stays valid for 30 s through the OfferBook.
            self.offerCards[cardId] = nil
            self.delegate?.toolRouterClearCard(cardId)
        }
    }
}


// MARK: - Memory v2: the vault path (BUILD_PLAN §6 M2)

extension ToolRouter: MemoryConversationHost {
    /// The engine, when this session runs on the vault.
    var vaultEngine: MemoryConversation? { memoryPath == .vault ? memoryEngine : nil }

    func vaultChanged() {
        guard let vault else { memoryEngine = nil; return }
        let engine = MemoryConversation(vault: vault, offerLimits: Self.loadOfferLimits())
        engine.host = self
        engine.settings = memorySettings
        engine.scheduleInput = memoryScheduleInput
        engine.scheduleInputFor = memoryScheduleInputFor
        engine.documentSearch = memoryDocumentSearch
        // Review fix: Undo goes through the importer, so its decrypted copy goes too and a read in flight drops it.
        engine.documentUndo = { [weak vault] id in
            if MemoryImporter.shared.isConfigured { return MemoryImporter.shared.deleteDocument(documentId: id, alsoDerived: true) }
            return (try? vault?.deleteDocument(id: id, alsoDerived: true)) != nil
        }
        engine.intentWaitSeconds = saveIntentWaitSeconds
        // Patch A2 (M4): recall also searches the encrypted conversation archive (owner X1).
        engine.conversationSearch = { [weak self] query in
            (self?.delegate as? ConversationController)?.memoryLearner?.searchConversations(query) ?? []
        }
        memoryEngine = engine
        // Forget everything (local, or a web wipe seen on next contact): the offer book, the used
        // set and the keyed-hash key go too (§7.3 step 4).
        vault.onWipe.append { [weak self] in
            self?.memoryEngine?.wipe()
            Self.destroySubjectKey()
        }
    }

    /// MG2: a vault-path output never carries a sealed value unless a reveal just passed for it.
    func audited(_ output: JSONValue) -> JSONValue {
        guard let engine = memoryEngine else { return output }
        let allowed = Set(engine.revealedValues().map { $0.lowercased() })
        engine.clearReveal()
        let values = engine.auditedSealedValues().filter { !allowed.contains($0.lowercased()) }
        let leaks = MemorySendAudit.leaks(output.encodedString(), sealedValues: values)
        guard leaks > 0 else { return output }
        log.log("memory_sealed_blocked", data: ["count": .int(leaks)])
        return ["error": "failed", "note": "Say: \"Something went wrong; check your phone.\""]
    }

    /// Review fix (MG2, §2.4 "To the model: [sealed]"): the context block, the carry-over and every
    /// injected item pass through here. Sealed values are replaced by `[sealed]` (a reveal only
    /// ever travels in its own tool output, audited above). Counts are logged, never values.
    func redactSealed(_ text: String, path: String) -> String {
        guard let engine = memoryEngine else { return text }
        let (redacted, count) = MemorySendAudit.redact(text, sealedValues: engine.auditedSealedValues())
        if count > 0 { log.log("memory_sealed_blocked", data: ["count": .int(count), "path": .string(path)]) }
        return redacted
    }

    /// Review fix (§2.4 phone row: sealed spans as `••••`): the History card log is plain JSON on
    /// the phone, so a memory card's summary never writes a sealed value there.
    func historySafeSummary(_ content: LensContent, summary: String) -> String {
        guard case .memory = content, let engine = memoryEngine else { return summary }
        var text = summary
        for value in Set(engine.sealedValues().filter { $0.count >= 3 }).sorted(by: { $0.count > $1.count }) {
            text = text.replacingOccurrences(of: value, with: "••••", options: .caseInsensitive)
        }
        return text
    }

    /// The same for an outgoing Realtime event (system/user items, instructions, image captions).
    /// Function outputs are audited (and blocked) by `audited(_:)` when they are built.
    func redactSealed(_ event: RealtimeClientEvent) -> RealtimeClientEvent {
        guard memoryEngine != nil else { return event }
        switch event {
        case .systemText(let t): return .systemText(redactSealed(t, path: "system_item"))
        case .userText(let t): return .userText(redactSealed(t, path: "user_item"))
        case .userTextItem(let id, let t, let previous):
            return .userTextItem(itemId: id, text: redactSealed(t, path: "user_item"), previousItemId: previous)
        case .responseCreate(let i?): return .responseCreate(instructions: redactSealed(i, path: "response"))
        case .responseCreateBody(let body):
            // r2: a phone line's no-context create carries its own instructions; s1025 r3: the minimal context's one
            // message carries them too.
            return .responseCreateBody(ScriptedLine.mapTexts(body) { text, path in redactSealed(text, path: path) })
        case .imageItem(let id, let t, let url): return .imageItem(itemId: id, text: redactSealed(t, path: "image_item"), jpegDataURL: url)
        case .sessionUpdate(var session):
            if case .string(let i)? = session["instructions"] {
                session["instructions"] = .string(redactSealed(i, path: "instructions"))
            }
            return .sessionUpdate(session: session)
        default: return event
        }
    }

    /// The quiet speech fallback reads `lastRecall` (DISCRETION_SPEC §3): set it from a vault recall.
    func noteVaultRecall(_ output: JSONValue) {
        guard (output["count"]?.intValue ?? 0) > 0 else { return }
        lastRecall = (now, output["delivery"]?.stringValue == MemoryDelivery.aloudOk.rawValue)
    }

    /// MEMORY lines for the context block on either path.
    func memoryLines(timeZone: TimeZone) -> [String] {
        if let engine = vaultEngine { return engine.contextLines() }
        return memoryContextLines(timeZone: timeZone)
    }

    /// The lens projection of the notes in use (validator `context.memory`, LensController).
    func memoryLensItems() -> [MemoryItem]? {
        vaultEngine?.lensItems()
    }

    /// Ids the model has seen this conversation (the >= 60 % disclosure, MG7).
    var injectedMemoryIds: [String] {
        if let engine = vaultEngine { return engine.usedAliases }
        return recalledIds
    }

    /// Ids the current response used, drained into the Aster History line (`memoryIds`).
    func takeResponseMemoryIds() -> [String] {
        var ids = responseMemoryIds
        if let engine = vaultEngine {
            for a in engine.drainResponseAliases() where !ids.contains(a) { ids.append(a) }
        }
        responseMemoryIds.removeAll()
        return ids
    }

    // MARK: Lens / phone acts on the vault path

    func vaultLensAction(_ action: LensAction, frameId: String) async -> Bool {
        guard let engine = vaultEngine else { return false }
        switch action {
        case .save: await engine.lensSave(cardId: frameId)
        case .notNow: await engine.lensNotNow(cardId: frameId)
        case .update: await engine.lensUpdate(cardId: frameId)
        case .forget: _ = await engine.lensForget(cardId: frameId)
        case .undo: await engine.undo()
        default: return false
        }
        return true
    }

    // MARK: MemoryConversationHost

    var memoryNow: Double { now }
    var memoryDate: Date { Date() }
    var memoryCalendar: Calendar { .current }
    var memoryGeneration: Int { generation }

    func memoryTurnContext() -> MemoryTurnContext {
        var ctx = delegate?.toolRouterMemoryTurnContext() ?? MemoryTurnContext()
        ctx.lastInjectionAt = lastInjectionAt
        ctx.busy = ctx.busy || searchPending
        return ctx
    }

    func memoryPresentCard(_ content: LensContent, primary: LensAction, secondary: LensAction?) async -> LensToolResult {
        await delegate?.toolRouterPresentAppCard(content, primary: primary, secondary: secondary) ?? .notSent(.lensOff)
    }

    /// Track cal (s1023 C1): the calendar frame for a `schedule` answer (nil: the M5 card).
    func memoryPresentAgenda(_ request: CalendarAgendaRequest) async -> CalendarShown? {
        await delegate?.toolRouterPresentAgenda(request)
    }

    func memoryClearCard(_ cardId: String) { delegate?.toolRouterClearCard(cardId) }
    func memoryPlay(_ earcon: Earcon) { delegate?.toolRouterPlay(earcon) }
    func memoryInject(_ text: String) { inject(text) }
    func memoryPendingOnPhone(text: String) { delegate?.toolRouterOfferOnPhone(fact: text) }
    func memoryPhonePendingResolved() { (delegate as? ConversationController)?.memoryPhoneOfferResolved() }
    func memoryPendingUpdateOnPhone(text: String, oldText: String) { delegate?.toolRouterUpdateOnPhone(fact: text, oldText: oldText) }
    func memoryPhoneNotice(id: String, text: String) { delegate?.toolRouterMemoryNotice(id: id, text: text) }
    func memoryWiped() { (delegate as? ConversationController)?.memoryWiped() }
    func memoryChanged(saved: String?, removed: String?) { delegate?.toolRouterMemoryChanged(saved: saved, removed: removed) }
    func memoryLog(_ event: String, _ data: [String: JSONValue]) { log.log(event, data: data) }

    func memorySleep(seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }

    /// HMAC-SHA256 of the subject under a random per-install key kept in the Keychain (this
    /// device only), so the offer book never holds a subject a reader could recover (§2.2).
    func memorySubjectHash(_ subject: String) -> String {
        let key = SymmetricKey(data: Self.subjectKey())
        let mac = HMAC<SHA256>.authenticationCode(for: Data(subject.utf8), using: key)
        return Data(mac).base64EncodedString()
    }

    func memoryOfferLimitsChanged(_ limits: MemoryOfferLimits) {
        if let data = try? JSONEncoder().encode(limits) { UserDefaults.standard.set(data, forKey: Self.offerLimitsKey) }
    }

    // MARK: Persistence (offer book, subject key)

    static let offerLimitsKey = "aster.memory.offerLimits.v1"
    private static let subjectKeyAccount = "aster.memory.offerSubjectKey.v1"

    static func loadOfferLimits() -> MemoryOfferLimits {
        guard let data = UserDefaults.standard.data(forKey: offerLimitsKey),
              let limits = try? JSONDecoder().decode(MemoryOfferLimits.self, from: data) else { return MemoryOfferLimits() }
        return limits
    }

    private static func keyQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "app.aster.pocket.memory",
         kSecAttrAccount as String: subjectKeyAccount]
    }

    /// The keyed-hash key; created on first use. If the Keychain cannot be read (before first
    /// unlock) a per-run key is used, so a decline is suppressed for this run only.
    static func subjectKey() -> Data {
        var query = keyQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data, data.count == 32 {
            return data
        }
        let fresh = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        var add = keyQuery()
        add[kSecValueData as String] = fresh
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        if SecItemAdd(add as CFDictionary, nil) == errSecSuccess { return fresh }
        return runKey
    }

    private static let runKey: Data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }

    static func destroySubjectKey() {
        SecItemDelete(keyQuery() as CFDictionary)
        UserDefaults.standard.removeObject(forKey: offerLimitsKey)
    }
}

extension ToolRouter {
    /// Phone Not now on a pending save (either path).
    func declineFromPhone() { vaultEngine?.phoneDecline() }
    /// Phone Update / Keep both on a pending update (vault path only).
    func updateFromPhone() async { await vaultEngine?.phoneUpdate() }
    func keepBothFromPhone() async { await vaultEngine?.phoneKeepBoth() }
}
