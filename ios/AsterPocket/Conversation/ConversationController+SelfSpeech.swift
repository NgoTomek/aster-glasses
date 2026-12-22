// ConversationController: s1025 r2 (25 Oct glasses test, boot 7f97f8c2) Aster's own speech coming back as a turn.
//
// - Item 1, the phantom speech_stopped: a server VAD segment open when the mic gate closed, then a speech_stopped with
//   no speech_started after the reopen (`ServerSpeechWindow`). The response the server creates for it is cancelled
//   quietly before a word, unless the server committed audio in between (the wearer may have kept talking across the
//   reopen). Logged `phantom_speech_stopped {phase: stopped | cancelled | kept}`.
// - Item 1, a reply that repeats a phone line whose cause is gone (11:54:13: "Lens is off for now; I'll keep talking."
//   with the lens back for 9 s): cut quietly as it streams (`ScriptedLineGuard.repeats`, ToolRouter's said lines).
//   Logged `stale_line_repeat {origin, words, acted}`.
// - Item 2, Aster's own speech heard back (`EchoGuard`); s1025 r2 fix-up: only speech that starts while the reply is
//   audible, within a second of it becoming audible, in its opening words (the wearer's answer right after Aster's
//   question is answered). s1025 r2 re-check: never words that follow the wearer's own previous line at least as closely
//   (the wearer asking again as the reply starts; logged `echo_asked_again`), once running. s1025 r2 re-check 2: that
//   previous line counts only from the last `EchoGuard.previousWithin` seconds and never for a phone line with fixed
//   words (the 25 Oct lens line), whose echo is caught whatever the wearer said before. int-next-2b check: an echo's
//   reply cut while another reply still plays has the audio it queued behind that reply cleared at the next drain
//   (`echo_reply_cleared`), never with the reply the wearer is hearing. The w2-cloud-bridge merge: a phone line too
//   short for the opening rule (the machine's "On it.") is its echo when heard back whole; int-next-3 fix-up: so is the
//   model's own "On it." before do_task. int-next-4 fix-up: a reply the guard cuts as the echo's before any of its audio
//   was audible may be a result's (booked with the echo's item too): a result it carries is owed again. s1025 r3: the
//   question of the wearer's turn right before counts for `EchoGuard.previousTurnWithin` (a slow lookup's answer).
//   s1025 r3 (T5): a model reply the server cut at the echo (its interrupt was on) is said once more, once, as a phone
//   line with exact words (`EchoResay`), when every guard holds. Logged `echo_resay {phase: owed | said | dropped |
//   cut_at_creation | skipped, why, words, sentences}`.
// Logs carry ids, counts and booleans, never words. Nothing here is hardware-verified.

import Foundation

extension ConversationController {
    // MARK: Item 1: the phantom speech_stopped

    /// speech_started, whatever the gate: the server's segment is open (ServerSpeechWindow), and an earlier phantom is
    /// no longer waiting for its response.
    func selfSpeechSpeechStarted() {
        addOns.speechWindow.speechStarted(gateOpen: gate.isOpen)
        addOns.phantomStop = nil
    }

    /// speech_stopped, whatever the gate. True when it is a phantom (the gate is open, or S1034: still closed by the
    /// wearer's own pause, `wearerPauseHolds`): it is logged and its response is awaited.
    @discardableResult
    func selfSpeechSpeechStopped(itemId: String?, at t: Double) -> Bool {
        let paused = wearerPauseHolds
        let phantom = addOns.speechWindow.speechStopped(gateOpen: gate.isOpen, wearerPaused: paused)
        guard phantom, gate.isOpen || paused else { return false }
        addOns.phantomStop = ServerSpeechWindow.Phantom(at: t, committed: false)
        log.log("phantom_speech_stopped", data: ["phase": "stopped", "item": itemId.map { .string($0) } ?? .null,
                                                 "mic": .string(gate.isOpen ? "open" : "paused")])
        return true
    }

    /// `input_audio_buffer.committed`: the server turned audio into an item (a phantom's response is then kept).
    func selfSpeechCommitted() {
        addOns.phantomStop?.committed = true
    }

    /// The mic gate opened or closed (ConversationController.gateChanged).
    func selfSpeechGateChanged(open: Bool) {
        if open { addOns.speechWindow.gateOpened() } else { addOns.speechWindow.gateClosed() }
    }

    /// A new call: its server starts with no VAD segment.
    func selfSpeechNewSession() {
        addOns.speechWindow = ServerSpeechWindow()
        addOns.phantomStop = nil
    }

    /// response.created: the server's own response to a phantom speech_stopped is cancelled quietly (a phone create is
    /// never the phantom's).
    func selfSpeechResponseCreated(_ responseId: String?, at t: Double) {
        guard let phantom = addOns.phantomStop else { return }
        addOns.phantomStop = nil
        guard let id = responseId, Self.isWearerOrigin(tools.origins.origin(of: id)) else { return }
        let cancel = ServerSpeechWindow.cancelsResponse(stoppedAt: phantom.at, committed: phantom.committed, now: t)
        var data: [String: JSONValue] = ["phase": .string(cancel ? "cancelled" : "kept"), "response_id": .string(id),
                                         "after_ms": .int(Int(((t - phantom.at) * 1000).rounded()))]
        if !cancel { data["why"] = .string(phantom.committed ? "committed" : "late") }
        log.log("phantom_speech_stopped", data: data)
        guard cancel else { return }
        // Next phone build (merge check, seam 3): cut as it is created, so a reply still playing keeps playing.
        _ = toolRouterCancelAtCreation(responseId: id)
        awaitingReplySince = nil
        thinkingWithdrawn = true
        refreshVoiceState()
    }

    // MARK: Item 1: a reply that repeats a stale phone line

    /// Every reply's words so far, as they stream: a reply (not a phone line itself) that says again a phone line said
    /// in this conversation whose cause is gone is cut quietly, once.
    func checkStaleLineRepeat(responseId: String?, spoken: String) {
        guard let id = responseId, tools.scriptedLine(forResponse: id) == nil, !addressingBook.wasCut(id),
              let line = tools.staleLineRepeated(by: spoken) else { return }
        toolRouterCancelQuietly(responseId: id)
        log.log("stale_line_repeat", data: ["origin": .string(line.reason), "words": .int(spoken.split(separator: " ").count),
                                            "acted": .bool(phase == .live && channelOpen)])
    }

    // MARK: Item 2: Aster's own speech heard back

    /// The player's queue became audible: the first audible edge of the reply whose words `replyText` holds starts its
    /// clock (s1025 r2 fix-up: an echo starts within `EchoGuard.onsetWithin` of it). A later edge of the same reply (a
    /// gap in its audio) keeps the first.
    func noteReplyAudible(at t: Double) {
        guard let id = addOns.replyResponseId, addOns.replyAudibleSince?.responseId != id else { return }
        addOns.replyAudibleSince = (id, t)
    }

    /// speech_started with the mic open: the facts the turn's words are judged by once they land (`EchoGuard`). s1025 r2
    /// fix-up: Aster audible means the player's playout signal now (it keeps a 350 ms tail after the last sample, 400 ms on
    /// the stock device; nothing is added after it), and how long this reply has been.
    func noteEchoStart(itemId: String?, at t: Double, audible: Bool) {
        guard let itemId else { return }
        var audibleFor: Double?
        if audible, let since = addOns.replyAudibleSince, since.responseId == addOns.replyResponseId { audibleFor = t - since.at }
        let start = EchoGuard.Start(at: t, asterAudible: audible, audibleFor: audibleFor, playing: replyText,
                                    responseId: addOns.replyResponseId, halfDuplex: halfDuplexNow)
        addOns.echoStarts.removeAll { $0.item == itemId }
        addOns.echoStarts.append((itemId, start))
        if addOns.echoStarts.count > 4 { addOns.echoStarts.removeFirst(addOns.echoStarts.count - 4) }
    }

    /// A wearer transcript that is Aster's own speech heard back (25 Oct 11:53:30): it is never answered (its reply is
    /// cancelled now, or at its creation), never the wearer's line (History, commands, addressing), voice barge-in goes
    /// off for `echoHalfDuplexHold` so the echo cannot cut Aster again, and a phone line the echo cut is said once more
    /// while it is still true. The journal keeps the words as side talk. True when handled (the caller stops).
    /// s1025 r2 re-check (must-fix): words that follow the wearer's own previous line at least as closely as the reply's
    /// opening are the wearer asking again (`EchoGuard.Verdict.askedAgain`): kept and answered as any turn. Never twice
    /// running: the line after one let through that way is judged without it (an echo of a reply that restates the
    /// wearer's words cannot loop).
    /// s1025 r2 re-check 2 (should-fix): with "The lens is off again." as the wearer's previous line, the lens line's
    /// echo ("Lens is off") was let through as the wearer asking again, so the model answered Aster's own line, as on 25
    /// Oct. A phone line with fixed words (`ToolRouter.scriptedLine`) never restates the wearer: its echo is judged
    /// without the previous line. Model replies, a delivered result included, keep the exemption: a re-ask wrongly
    /// dropped there loses its answer (a reply cut by an echo is said once more only when `EchoResay`'s guards hold, and
    /// as the reply's own words, never as an answer to the re-ask). And the previous line counts only from the last
    /// `EchoGuard.previousWithin` seconds.
    /// s1025 r3 (re-check 3, should-fix): or from the last `EchoGuard.previousTurnWithin` seconds when it is the transcript
    /// of the wearer's turn right before this one (`addOns.lastWearerLine`'s item is the speech start before this item):
    /// a re-ask as a slow lookup's answer starts comes 15 s or more after its question.
    /// Next phone build (w2-cloud-bridge merge): a phone line too short for the opening rule (the machine's "On it.",
    /// "Stopped everything.") is its echo when heard back whole (`EchoGuard.shortLineHeardBack`). int-next-3 fix-up
    /// (skeptic should-fix): so is the model's own "On it." before do_task, the usual one (`EchoGuard.modelAckHeardBack`);
    /// other short words over a model reply are still the wearer's.
    func handleEchoTranscript(_ text: String, itemId: String?, at t: Double) -> Bool {
        guard let itemId, let start = addOns.echoStarts.last(where: { $0.item == itemId })?.start else { return false }
        let spokenLine = tools.scriptedLine(forResponse: start.responseId)?.line
        let phoneLine = spokenLine != nil
        let startBefore = addOns.echoStarts.lastIndex { $0.item == itemId }.flatMap { $0 > 0 ? addOns.echoStarts[$0 - 1].item : nil }
        let previous = phoneLine ? nil : lastUserUtterance.flatMap { line -> String? in
            guard line.at != addOns.echoAskedAgainAt else { return nil }
            let turnBefore = startBefore != nil && addOns.lastWearerLine.map { $0.at == line.at && $0.item == startBefore } == true
            return EchoGuard.previousCounts(age: t - line.at, turnBefore: turnBefore) ? line.text : nil
        }
        let shortLine = spokenLine.map {
            EchoGuard.shortLineHeardBack(transcript: text, line: $0.words, start: start)
        } ?? EchoGuard.modelAckHeardBack(transcript: text, start: start)
        let verdict: EchoGuard.Verdict = shortLine ? .echo
            : EchoGuard.verdict(transcript: text, start: start, previousWearer: previous)
        switch verdict {
        case .wearer:
            return false
        case .askedAgain:
            addOns.echoAskedAgainAt = t
            log.log("echo_asked_again", data: ["words": .int(text.split(separator: " ").count),
                                               "after_s": .double(((t - start.at) * 10).rounded() / 10)])
            return false
        case .echo:
            break
        }
        let current = itemId == currentInputItemId
        history?.journal?.wearer(text, item: itemId, current: current, turnAddressed: false, answered: false, sideTalk: true,
                                 memo: memo != nil)
        var cancelled = false
        var clearAtDrain = false
        // int-next-2b check (seam 2 here too): a phone line names itself by its own tag and is never the echo's reply
        // (it is booked with the echo's item, as every response is until the next speech_stopped).
        if responseActive, let rid = currentResponseId, addressingBook.item(ofResponse: rid) == itemId,
           tools.scriptedLine(forResponse: rid)?.tagged != true {
            // int-next-4 fix-up (the turn-taking check's should-fix): a result's reply created after the echo's own is
            // booked with the echo's item too (25 Oct's order: the echo's short reply done, then a result at the free
            // floor), so this may be it. Cut before any of its audio was audible (its own audible edge, as
            // `anotherReplyAudible` reads it), a result it carries is owed again, never noted as spoken over.
            let unheardSoFar = addOns.replyAudibleSince?.responseId != rid
            // Next phone build (merge check, seam 3): its own audio on its way is cleared with it; before any, it is cut as
            // at its creation, so the reply still playing (in the hold the server no longer cuts it) plays on.
            // int-next-2b check: audio it made while another reply still plays is queued by the server behind that reply,
            // unheard (made is not audible): it is cut by id now, and what it queued is cleared once that reply has played
            // (`echoReplyDrained`).
            let cleared: Bool
            if responseHadAudio, !anotherReplyAudible(than: rid) {
                toolRouterCancelQuietly(responseId: rid)
                cleared = true
            } else {
                cleared = toolRouterCancelAtCreation(responseId: rid)
                if responseHadAudio {
                    addOns.echoClearAtDrain = rid
                    clearAtDrain = true
                }
            }
            // s1026 landing fix-up: whether the output buffer went with the cut (`ToolRouter.noteCutForEcho`).
            if unheardSoFar { tools.noteCutForEcho(responseId: rid, cleared: cleared) }
            cancelled = true
        } else if addressingBook.responseItem?.item != itemId, !addOns.echoItems.contains(itemId) {
            // Next phone build (merge check, seam 2): kept only while its reply is still to come. When the last response
            // created is booked with this item (every response is booked with the last speech item), that reply came and
            // is done; an item kept then gave its cut to the next create (the line said again, a result).
            addOns.echoItems.append(itemId)
            if addOns.echoItems.count > 4 { addOns.echoItems.removeFirst(addOns.echoItems.count - 4) }
        }
        if !sideTalkItemIds.contains(itemId) {
            sideTalkItemIds.append(itemId)
            if sideTalkItemIds.count > 32 { sideTalkItemIds.removeFirst() }
        }
        // Next phone build (int-next-2 merge check, seam 1): never answered, so its decline is decided here and stands.
        // Its reply is cut, so the router never reports a decline for it: left undecided, a renewal swap settled it as a
        // decline that only lacked its words (one begun in a Talk window: "Sorry, say that again?" to a wearer who had
        // said nothing) and kept the line it talked over as a cut reply.
        _ = addressingBook.decide(itemId)
        if current {
            pendingWearerLine = nil
            thinkingWithdrawn = true
            awaitingReplySince = nil
            turnAddressed = false
        }
        let held = startEchoHalfDuplex()
        // The server cut the line only when its interrupt was on (no hold yet) and the line was audible.
        let respoken = !start.halfDuplex && tools.respeakAfterEcho(responseId: start.responseId)
        // s1025 r3 (T5): a model reply the server cut at this echo is said once more (`EchoResay`).
        resayCutReply(start: start, itemId: itemId, current: current, echoReplyCancelled: cancelled, at: t)
        log.log("echo_heard", data: ["words": .int(text.split(separator: " ").count), "cancelled": .bool(cancelled),
                                     "clear_at_drain": .bool(clearAtDrain), "half_duplex": .bool(held),
                                     "respoken": .bool(respoken), "after_s": .double(((t - start.at) * 10).rounded() / 10)])
        refreshVoiceState()
        return true
    }

    // MARK: s1025 r3 (T5): a model reply the server cut at Aster's own echo

    /// Every `response.done`, before the delivery record goes (`resultResponseDone`): what a resay needs of the reply
    /// (`EchoResay.Reply`): its words so far (while `replyText` holds them), whether it had been generated to its end,
    /// carried a delivered result or a function call, and when the server's VAD cancelled it (`turn_detected`). On 25 Oct
    /// a reply already generated got a second response.done at the cut, so the facts of the first are kept.
    func noteEchoReplyDone(responseId: String?, status: String?, reason: String?, calls: [RealtimeFunctionCall],
                           delivered: Bool, madeOutput: Bool = false, at t: Double) {
        guard let id = responseId else { return }
        var reply = addOns.echoReplies.last { $0.responseId == id } ?? EchoResay.Reply(responseId: id)
        if addOns.replyResponseId == id, EchoResay.wordCount(replyText) >= EchoResay.wordCount(reply.transcript) {
            reply.transcript = replyText
        }
        if status == "completed" { reply.completed = true }
        if delivered { reply.delivered = true }
        if !calls.isEmpty { reply.hadCall = true }
        if madeOutput { reply.madeOutput = true }
        if status == "cancelled", reason == "turn_detected", reply.cutAt == nil { reply.cutAt = t }
        addOns.echoReplies.removeAll { $0.responseId == id }
        addOns.echoReplies.append(reply)
        if addOns.echoReplies.count > 4 { addOns.echoReplies.removeFirst(addOns.echoReplies.count - 4) }
    }

    /// An echo (`handleEchoTranscript`, after the phone line's respeak): the model reply its start cut is owed once more
    /// when every guard of `EchoResay.decide` holds. A newer response is any created after it but the echo's own reply
    /// while it is cancelled now (`echoReplyCancelled`); a newer turn, any speech start after the echo's (`current`
    /// false). Once per response and wording (`ToolRouter.resayAfterEcho`). Logged `echo_resay {phase: owed | skipped,
    /// why, words, sentences}` (owed: why `wearer` or `result`).
    /// Quality 25 Oct r3 landing (the seam with the pre-install round): a response that ended after the reply's own cut
    /// is newer too (`echoReplies` holds the dones in order). In 25 Oct's full-duplex order the echo's short reply was
    /// created and done (heard), then a result's reply booked with the echo's item was cut now as the echo's, and its
    /// result owed again (`ToolRouter.noteCutForEcho`): only the newest response was looked at, so the cut reply was said
    /// again as well. And a Stop since the reply became audible (`wearerStoppedAt`) is seam 4's rule for it.
    /// Quality 25 Oct r3 landing fix-up (the turn-taking check's nit 1, its probe SK2): a response done with no audio, no
    /// text and no call but wait_for_user (`EchoResay.Reply.madeOutput`: the echo's own reply declined as side talk) was
    /// heard by no one, so it is not newer, as created or as ended since; the cut answer is said once more where it never
    /// came back. One still being generated counts, as before.
    private func resayCutReply(start: EchoGuard.Start, itemId: String, current: Bool, echoReplyCancelled: Bool,
                               at t: Double) {
        let id = start.responseId
        let latest = addOns.replyResponseId
        let echosOwn = echoReplyCancelled && addressingBook.item(ofResponse: latest) == itemId
        let latestSilent = latest.map { rid in
            !(responseActive && currentResponseId == rid)
                && addOns.echoReplies.last { $0.responseId == rid }.map { !$0.madeOutput } == true
        } ?? false
        let endedSince = id.flatMap { rid in addOns.echoReplies.lastIndex { $0.responseId == rid } }
            .map { i in addOns.echoReplies[(i + 1)...].contains(where: \.madeOutput) } ?? false
        let newerResponse = ((latest.map { $0 != id && !echosOwn } ?? false) && !latestSilent) || endedSince
        let origin = tools.origins.origin(of: id)
        let reply = id.flatMap { rid in addOns.echoReplies.last { $0.responseId == rid } }
        let decision = EchoResay.decide(start: start, phoneLine: tools.scriptedLine(forResponse: id) != nil, origin: origin,
                                        reply: reply, newerTurn: !current, newerResponse: newerResponse,
                                        stoppedAt: addOns.wearerStoppedAt, at: t)
        switch decision {
        case .skip(let why):
            log.log("echo_resay", data: ["phase": "skipped", "why": .string(why.rawValue)])
        case .owe(let text, let words, let sentences):
            let owed = id.map { tools.resayAfterEcho(text, responseId: $0) } ?? false
            let why = owed ? (Self.isWearerOrigin(origin) ? "wearer" : "result") : EchoResay.Why.resaid.rawValue
            log.log("echo_resay", data: ["phase": .string(owed ? "owed" : "skipped"), "why": .string(why),
                                         "words": .int(words), "sentences": .int(sentences)])
        }
    }

    /// response.created: the server's response to an item already found to be Aster's own echo is cancelled at once.
    /// Next phone build (merge check, seam 2): a phone line names itself by its own tag and is never that response (the
    /// line said again after the echo, created before the echo's own reply, took the cut). Not by origin: an untagged
    /// reply created while the line's create is on its way takes that create's place in the origin book.
    func echoResponseCreated(_ responseId: String?) {
        guard let id = responseId, tools.scriptedLine(forResponse: id)?.tagged != true,
              let item = addressingBook.item(ofResponse: id), addOns.echoItems.contains(item) else { return }
        addOns.echoItems.removeAll { $0 == item }
        // int-next-4 fix-up (the turn-taking check's should-fix): in the hold an echo may get no reply of its own, and the
        // next plain create, a result's included, is booked with its item. Nothing of it played: a result it carries is
        // owed again, never noted as spoken over (s1026 landing fix-up: with whether its output buffer went with the
        // cut).
        let cleared = toolRouterCancelAtCreation(responseId: id)   // seam 3: a reply still playing keeps playing
        tools.noteCutForEcho(responseId: id, cleared: cleared)
        log.log("echo_response_cancelled", data: ["response_id": .string(id)])
    }

    /// int-next-2b check: the player is audible with a reply that became audible before `responseId` was created (its
    /// last audible edge was another response's): audio `responseId` made waits behind it on the server, unheard.
    func anotherReplyAudible(than responseId: String) -> Bool {
        guard realtime.playoutActive, let since = addOns.replyAudibleSince else { return false }
        return since.responseId != responseId
    }

    /// The player drained (`trackPlayout`): the reply an echo's cut reply was queued behind has played, so what it queued
    /// is cleared now, before it is heard (the speech-path device's flush also drops what reached the phone). Only a
    /// drain shows that end: queued audio that follows the reply with no gap the player sees plays first (unverified on
    /// the glasses). Never over a newer response, whose audio the clear would take too: the queued audio then plays
    /// (logged).
    func echoReplyDrained() {
        guard let rid = addOns.echoClearAtDrain else { return }
        addOns.echoClearAtDrain = nil
        guard phase == .live, channelOpen else { return }
        let newer = addOns.replyResponseId != rid
        if !newer { realtime.clearPlayoutQuietly() }
        log.log("echo_reply_cleared", data: ["response_id": .string(rid), "cleared": .bool(!newer),
                                             "why": .string(newer ? "newer_response" : "drained")])
    }

    /// Voice barge-in is off now: the route's echo verdict (G6) says so, or an echo was heard within the hold.
    var halfDuplexNow: Bool {
        if let until = addOns.echoHalfDuplexUntil, now < until { return true }
        guard let options else { return false }
        return audio.isHalfDuplex(for: options.audioConfig)
    }

    /// The echo's hold: from now, `echoHalfDuplexHold` with voice barge-in off (the server's VAD no longer cancels Aster's
    /// reply when it hears Aster; Pinch Stop still works and the lens says so). True when the hold is on.
    @discardableResult
    func startEchoHalfDuplex() -> Bool {
        let was = halfDuplexNow
        let until = now + addOns.echoHalfDuplexHold
        guard !was else {
            if let current = addOns.echoHalfDuplexUntil { addOns.echoHalfDuplexUntil = max(current, until) }
            return true
        }
        guard sendTurnDetection(interruptResponse: false) else { return false }
        addOns.echoHalfDuplexUntil = until
        log.log("echo_half_duplex", data: ["phase": "on", "hold_s": .double(addOns.echoHalfDuplexHold)])
        pushSnapshot()
        return true
    }

    /// Every tick: the hold ends by itself; voice barge-in comes back unless the route itself is half duplex.
    /// Next phone build (early crash hunt, session-audio-3): it ends only once that is sent. With the link down (the call
    /// kept while it reconnects, the tick running on) nothing can go: cleared anyway, the hold was never tried again, and
    /// a call that ICE recovered by itself (it hears no session.update then) kept voice barge-in off to its end. The tick
    /// tries again until the call is live; a new call or the conversation's end clears the hold (`cancelAll`).
    func echoHoldTick() {
        guard let until = addOns.echoHalfDuplexUntil, now >= until else { return }
        let routeHalf = options.map { audio.isHalfDuplex(for: $0.audioConfig) } ?? false
        let restored = routeHalf ? false : sendTurnDetection(interruptResponse: true)
        guard routeHalf || restored else { return }
        addOns.echoHalfDuplexUntil = nil
        log.log("echo_half_duplex", data: ["phase": "off", "restored": .bool(restored)])
        pushSnapshot()
    }

    /// One `session.update` of the turn detection (the preset's, whisper as applied) with `interrupt_response` set.
    private func sendTurnDetection(interruptResponse: Bool) -> Bool {
        guard let options, phase == .live, channelOpen else { return false }
        let detection = DiscretionPolicy.turnDetection(preset: options.vad, whisper: appliedWhisper,
                                                       interruptResponse: interruptResponse)
        let session: [String: JSONValue] = ["audio": ["input": ["turn_detection": detection]]]
        do {
            try realtime.sendEvent(.sessionUpdate(session: session))
            return true
        } catch {
            log.log("rt_send_error", data: ["type": "session.update", "error": .string(String(describing: error))])
            return false
        }
    }
}
