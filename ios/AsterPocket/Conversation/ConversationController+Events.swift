// ConversationController: Realtime events, turns, C2 speech, audio route (LENS_EXPERIENCE.md
// §4.1-§4.3, §8.4, §9.4; plan P3-1, P3-4, P3-6). Owner: P3.
//
// Server events feed turn bookkeeping only; the displayed state is re-derived from evidence
// (`refreshVoiceState`). SPEAKING is entered only from the player queue (PM 3); it ends at the
// speaking hold (STABILITY_SPEC §2.1), which `output_audio_buffer.*` may extend (buffer still
// open) or shorten (stopped / cleared). Those network events never START Speaking.
// Build A: `response.done` carries its `status_details.reason` (A3), the phone's fallback card
// (STABILITY_SPEC §5.3, owner L's `CardFallback`), and the remainder card of a reply that was cut
// off after its audio started (A3). A16 measurement: barge kind, VAD split, local end of speech.
// Side-talk quiet (§4.3): a turn outside the follow-up window (or without the name in strict
// mode) does not change the lens and plays no ack, until its response produces audio or a
// real tool call. Its wearer line is kept in History only if Aster answered it.
// Nothing here is hardware-verified.

import AVFoundation
import Foundation

extension ConversationController {
    // MARK: Realtime updates

    func handle(update: RealtimeUpdate) {
        switch update {
        case .state(let rtState):
            handleConnection(rtState)
        case .iceConnectionState, .peerConnectionState:
            break // RealtimeClient logs these.
        case .dataChannelOpen:
            if phase == .live { channelOpen = true; refreshVoiceState() }
        case .dataChannelClosed:
            if phase == .live, channelOpen { transportLost(reason: "data_channel_closed", mayRecover: false) }
        case .audioLevels(let input, _):
            // Loudness never drives state (T2, PM 3). It feeds only the soft-speech suggestion
            // (docs/DISCRETION_SPEC.md §1), while the wearer speaks with the mic open.
            if phase == .live, gate.isOpen, wearerSpeaking { softSpeech.noteLevel(input) }
            // A16: the phone's own end of speech (mic stats while the mic is open; levels only).
            if phase == .live, gate.isOpen { localEos.noteLevel(input, atNs: ProbeClock.monoNs()) }
            // F2-5: voice energy on the glasses mic restarts a hinge-open doff's quiet clock (never the state, never the
            // privacy ceiling).
            if phase == .live, VoiceEnergy.isVoice(level: Double(input), micOpen: gate.isOpen,
                                                   playoutActive: realtime.playoutActive) {
                onVoiceEnergy?()
            }
            // Used once to re-check the route after VPIO starts.
            if phase == .live, !firstInboundRouteChecked, realtime.playoutActive {
                firstInboundRouteChecked = true
                scheduleRouteCheck(trigger: "first_inbound_audio")
            }
        case .server(let event, let at):
            handle(server: event, atNs: at)
        }
    }

    private func handleConnection(_ rtState: RealtimeConnectionState) {
        switch rtState {
        case .connected:
            if case .reconnecting = phase, !callInFlight {
                // ICE recovered by itself before a new call was needed.
                reconnectTask?.cancel()
                reconnectTask = nil
                reconnectTimerPending = false
                phase = .live
                channelOpen = true
                carryOver = nil
                problemPlayedForDrop = false
                log.log("conv_reconnected_transport")
                refreshVoiceState()
            }
        case .disconnected(let reason):
            if phase == .live { transportLost(reason: "disconnected:" + reason, mayRecover: true) }
        case .failed(let reason):
            if phase == .live { transportLost(reason: "failed:" + reason, mayRecover: false) }
            // A late `.failed` of an attempt `openCall` already handled (its retry is scheduled)
            // must not take a second backoff slot.
            else if case .reconnecting = phase, !callInFlight, !reconnectTimerPending { scheduleReconnect(afterFailure: "failed") }
        case .closed:
            if phase == .live, channelOpen { transportLost(reason: "closed", mayRecover: false) }
        case .idle, .connecting:
            break
        }
    }

    // MARK: Server events

    private func handle(server event: RealtimeServerEvent, atNs: UInt64) {
        guard phase == .live || isConnectingOrReconnecting else { return }
        // r2 fix (review #10, #12): the current call's server is heard from (a phone line held after a stall may go).
        tools.noteServerHeard()
        let t = Double(atNs) / 1e9
        switch event {
        case .sessionCreated(let id, let model, let toolNames, _):
            // A16 / A1: the pinned tool NAMES and the pinned instructions' digest (never their text).
            log.log("conv_session", data: ["has_session_id": .bool(id != nil), "model": model.map { .string($0) } ?? .null,
                                           "tools": .array(toolNames.map { .string($0) }),
                                           "instructions_sha": InstructionsDigest.sha12(baseInstructions).map { .string($0) } ?? .null])
            // Patch M2 C7: a new session has every tool again; re-apply the removal while the lens is lost.
            lensHonestySessionStarted()
            selfSpeechNewSession()   // s1025 r2 (item 1): its server has no VAD segment open
        case .sessionUpdated:
            // s1025 r2: a catalog session.created left empty is filled from here (RealtimeClient recorded the tools).
            lensHonestyCatalogUpdated()
        case .speechStarted(let itemId, _):
            selfSpeechSpeechStarted()   // s1025 r2 (item 1): whatever the gate
            guard gate.isOpen else { return }
            // Patch M4 wear fix: speech through the glasses mic is the wearer wearing them (restarts the doff clock).
            onWearerActivity?("speech", false)
            let audible = realtime.playoutActive
            if responseActive || audible {
                // Server-side interrupt_response cancels the reply (barge-in). No earcon follows.
                let kind = BargeKind.classify(playoutAudible: audible, responseActive: responseActive,
                                              responseHadAudio: responseHadAudio,
                                              responseIsPhone: !Self.isWearerOrigin(tools.origins.origin(of: currentResponseId)))
                bargedIn = true
                markInterrupted()
                log.log("conv_barge_in", data: ["state": .string(voiceState.logName), "barge_kind": .string(kind.rawValue)])
            }
            let splitGapMs = vadSplit.speechStarted(at: t)
            if let gapMs = splitGapMs {
                log.log("vad_split", data: ["gap_ms": .int(gapMs)])
            }
            beginTurn()
            updateTurn { $0.speechStartedNs = atNs }
            // A new utterance: an earlier line still waiting for addressing is not this turn's.
            pendingWearerLine = nil
            currentInputItemId = itemId
            recentTurnBegan(itemId)
            wearerTurnCount += 1
            wearerSpeaking = true
            thinkingWithdrawn = false
            ackPlayedThisTurn = false
            sawNonWaitTool = false
            turnAddressed = addressing.lensMayReact(now: t, transcriptSoFar: nil)
            turnAddressedByPolicy = turnAddressed
            turnStartedAt = t
            if turnAddressed {
                addressedTurnCount += 1
                // §2.1: a reply in the hold tail shows Hearing at once. While audio is still audible
                // the barge-in path (server interrupt) ends it; a half-duplex route keeps the hold.
                if !audible, asterSpeaking { releaseSpeakingHold(.bargeIn) }
            }
            softSpeech.beginTurn()
            if quietSpeechUntilNextTurn {
                // The quiet speech fallback lasted until now: the wearer's new turn is quiet again.
                quietSpeechUntilNextTurn = false
                applyDiscretion(reason: "next_turn")
            }
            noteAddressingTurn(itemId: itemId, at: t, audible: audible, splitGapMs: splitGapMs)   // r2 (+Addressing)
            noteEchoStart(itemId: itemId, at: t, audible: audible)        // s1025 r2 (item 2)
            refreshVoiceState()
        case .speechStopped(let itemId, _):
            // s1025 r2 (item 1): whatever the gate; a phantom (its start before the gate last closed) is logged here and
            // its response cancelled at response.created.
            selfSpeechSpeechStopped(itemId: itemId, at: t)
            guard gate.isOpen else { return }
            if !currentTurnIsOpen || turns.last?.speechStoppedNs != nil { beginTurn() }
            updateTurn {
                $0.speechStoppedNs = atNs
                $0.localEosNs = localEos.endOfSpeech(beforeNs: atNs)
            }
            vadSplit.speechStopped(at: t)
            wearerSpeaking = false
            tools.releaseBareNameHold()   // r2 (Critique point 15): the wearer's next turn ended
            fastSpeechStopped(itemId: itemId, at: t)   // W2 fast answers FA0-2: S for fast_turn
            awaitingReplySince = t
            turnSpeechEndedAt = t
            turnSpeechItemId = currentInputItemId
            refreshVoiceState()
        case .inputTranscriptCompleted(let itemId, let text):
            updateTurn { if $0.inputTranscriptNs == nil { $0.inputTranscriptNs = atNs } }
            logTranscriptGap()
            handleWearerTranscript(text, at: t, itemId: itemId)
            fastTranscriptTiming(itemId: itemId, at: t)   // W2 fast answers FA0-2: fast_turn's transcript_ms
            fastServerText(itemId: itemId, text: text, at: t)   // W2 fast answers FA1-6: a lookup may fire a spec
        case .inputTranscriptDelta(let itemId, _):
            fastServerDelta(itemId: itemId, at: t)   // W2 fast answers FA0-2: timing only (D4)
        case .responseCreated(let responseId, let metadata):
            tools.noteResponseCreated(id: responseId, metadata: metadata)
            addressingBook.responseCreated(responseId, item: turnSpeechItemId)   // r2: the item a VAD reply answers
            currentResponseId = responseId
            recentResponseCreated(responseId)
            responseHadShowCard = false
            responseActive = true
            responseHadAudio = false
            responseHadText = false
            replyText = ""
            if !wearerSpeaking { bargedIn = false }
            updateTurn { if $0.responseCreatedNs == nil { $0.responseCreatedNs = atNs } }
            logTranscriptGap()
            addOns.replyResponseId = responseId            // s1025 r2 (item 2): whose words `replyText` holds
            selfSpeechResponseCreated(responseId, at: t)   // s1025 r2 (item 1): a phantom's response
            echoResponseCreated(responseId)                // s1025 r2 (item 2): the response to a known echo
            phoneSpeakerResponseCreated(responseId)        // s1025 r2 (item 4): never onto the phone's speaker
            captureResponseCreated(responseId)             // W2 capture C10: a reply to the item the phone took, cut
        case .functionCallArgumentsDone(let call):
            // Track cal (Critique B1(b)): a `schedule` call that streamed first owns this turn's calendar frame.
            if call.name == AsterTool.schedule.rawValue { noteScheduleCallStreamed() }
            // Wave 2 capture C10 (cal B1(b)'s analogue): a capture_event call that streamed first owns this turn's capture.
            if call.name == CaptureReadRouting.toolName { noteCaptureCallStreamed(call) }
            if call.name != AsterTool.waitForUser.rawValue {
                sawNonWaitTool = true
                markAddressed()
                // The phone-intent chain's tool-call trigger point (+IntentChain): the calendar's pattern decides here.
                runPhoneIntentChain(.toolCall)
            }
            if call.name == AsterTool.showCard.rawValue { responseHadShowCard = true }
            // D11: show_card renders now (display only); its output waits for a completed response.done.
            tools.renderEarly(call)
            fastModelCall(call, at: t)   // W2 fast answers FA0-2: a quick_search opens a lookup turn
        case .outputTranscriptDelta(let rid, let delta):
            responseHadAudio = true
            markAddressed()
            updateTurn { if $0.firstTranscriptDeltaNs == nil { $0.firstTranscriptDeltaNs = atNs } }
            let first = replyText.isEmpty
            replyText += delta
            tools.checkScriptedReply(responseId: rid ?? currentResponseId, spoken: replyText)   // r2 guard
            checkCalendarDenial(responseId: rid ?? currentResponseId, spoken: replyText)       // s1025 C1
            checkStaleLineRepeat(responseId: rid ?? currentResponseId, spoken: replyText)      // s1025 r2 (item 1)
            // Patch M4 (SPEC §3.6), track cal and W2 leave-now: the phone's own card for his ask goes up as the reply starts.
            // The phone-intent chain decides which, in its one order (+IntentChain): a calendar ask first (Critique m17: it
            // suppresses the date card), then a leave question about the trip ahead, then weather and time.
            if first { runPhoneIntentChain(.reply) }
        case .outputTranscriptDone(let rid, let text):
            if !text.isEmpty { replyText = text }
            // s1025 r2 fix-up: the last clause of a reply has no mark after it; it is judged now.
            checkCalendarDenial(responseId: rid ?? currentResponseId, spoken: replyText, final: true)
            asterSpoke(replyText)
        case .outputTextDelta(let rid, let delta):
            // Quiet mode (docs/DISCRETION_SPEC.md §1): a text reply is an answer, never audio evidence.
            responseHadText = true
            markAddressed()
            updateTurn { if $0.firstTranscriptDeltaNs == nil { $0.firstTranscriptDeltaNs = atNs } }
            replyText += delta
            tools.checkScriptedReply(responseId: rid ?? currentResponseId, spoken: replyText)   // r2 guard
            checkCalendarDenial(responseId: rid ?? currentResponseId, spoken: replyText)       // s1025 C1
            checkStaleLineRepeat(responseId: rid ?? currentResponseId, spoken: replyText)      // s1025 r2 (item 1)
        case .outputTextDone(let rid, let text):
            responseHadText = true
            if !text.isEmpty { replyText = text }
            checkCalendarDenial(responseId: rid ?? currentResponseId, spoken: replyText, final: true)   // s1025 r2 fix-up
            asterSpoke(replyText)
        case .outputAudioBufferStarted(let rid):
            responseHadAudio = true
            speakingHold.serverBuffer(started: true)
            noteFirstAudio(atNs: atNs, source: "output_audio_buffer.started")
            fastAnswerAudio(responseId: rid ?? currentResponseId, at: t)   // W2 fast answers FA0-2: fast_turn written
        case .outputAudioBufferStopped:
            // SPEAKING ends at the drain plus the hold (STABILITY_SPEC §2.1); the server's stop
            // shortens the tail to 0.3 s once no response is active.
            speakingHold.serverBuffer(started: false)
            refreshVoiceState()
        case .outputAudioBufferCleared:
            speakingHold.serverBuffer(started: false)
            releaseSpeakingHold(.cleared)
        case .conversationItemAdded(let itemId):
            lookItemAdded(itemId)
        case .conversationItemDeleted(let itemId):
            lookItemDeleted(itemId)
        case .responseDone(let responseId, let status, let calls, let inputTokens, let cachedTokens, let reason):
            log.log("conv_response_done", data: [
                "response_id": responseId.map { .string($0) } ?? .null, "status": status.map { .string($0) } ?? .null,
                "reason": reason.map { .string(String($0.prefix(40))) } ?? .null,
                "had_audio": .bool(responseHadAudio), "had_text": .bool(responseHadText), "calls": .int(calls.count),
                "input_tokens": inputTokens.map { .int($0) } ?? .null, "cached_tokens": cachedTokens.map { .int($0) } ?? .null,
                "origin": .string(Self.originName(tools.origins.origin(of: responseId))),
            ])
            responseDone(responseId: responseId, status: status, reason: reason, calls: calls, atNs: atNs)
        case .error(let code, let message, let eventId):
            log.log("conv_rt_error", data: ["code": code.map { .string($0) } ?? .null,
                                            "message": .string(String(message.prefix(200)))])
            if let code, code.contains("expired") {
                // The server ended the session: rotate silently if the wearer is still here.
                Task { @MainActor [weak self] in await self?.rotate(kind: .rotation) }
                return
            }
            // Only the exact rejected-create code owes the create again. The cancel of a response
            // that already finished (`response_cancel_not_active`, "no active response") is the
            // expected answer to a Stop and must never cause an extra response.create.
            if code == "conversation_already_has_active_response" {
                tools.noteCreateRejected(code: code, eventId: eventId)
            } else {
                // r2 (Critique MUST-4): an error naming a phone line's create refuses its shape.
                tools.noteServerError(code: code, eventId: eventId)
            }
        case .other(let type, _):
            // s1025 r2 (item 1): the server turned audio into an item (a phantom's response is then kept).
            if type == "input_audio_buffer.committed" { selfSpeechCommitted() }
        }
    }

    private func responseDone(responseId: String?, status: String?, reason: String?, calls: [RealtimeFunctionCall], atNs: UInt64) {
        responseActive = false
        if responseId == nil || responseId == currentResponseId { currentResponseId = nil }
        updateTurn { $0.responseDoneNs = atNs }
        if status == "cancelled" { markInterrupted() }
        var runnable: [RealtimeFunctionCall] = []
        if status != "completed" { tools.forgetEarly(calls.map(\.callId)) }
        var dropped: [RealtimeFunctionCall] = []
        for call in calls {
            if status != "completed" || !call.isComplete {
                // A cancelled response keeps a card already sent but sends no output (D11).
                log.log("tool_dropped", data: [
                    "call_id": .string(call.callId), "name": .string(call.name),
                    "reason": .string(status != "completed" ? "response_" + (status ?? "unknown") : "item_" + (call.itemStatus ?? "unknown")),
                ])
                // Patch M2 C2 (audit voice V10): a lookup the wearer's own turn cut off is re-run by the phone.
                if DroppedToolRerun.shouldRerun(name: call.name, arguments: call.arguments, status: status, reason: reason),
                   !handledCallIds.contains(call.callId) {
                    handledCallIds.insert(call.callId)
                    dropped.append(call)
                }
            } else if !handledCallIds.contains(call.callId) {
                handledCallIds.insert(call.callId)
                runnable.append(call)
            }
        }
        let onlyWait = !runnable.isEmpty && runnable.allSatisfy { $0.name == AsterTool.waitForUser.rawValue }
        let answered = responseHadAudio || responseHadText || runnable.contains { $0.name != AsterTool.waitForUser.rawValue }
        // r2 fix (review #2): the wearer's next turn cut the reply to their turn before a sound, a word or a call, so that
        // turn got no answer (a bare "Aster" right after it may say it was for Aster).
        if status == "cancelled", reason == "turn_detected", !responseHadAudio, !responseHadText, calls.isEmpty,
           tools.origins.origin(of: responseId) == .wearerVoice, let item = addressingBook.item(ofResponse: responseId) {
            addressingBook.noteCutBeforeOutput(item)
        }
        if onlyWait {
            // Side talk: the turn was not for Aster (§4.3, §8.4 item 6). THINKING is withdrawn.
            thinkingWithdrawn = true
            turnAddressed = false
            pendingWearerLine = nil
            noteSideTalkItem()
            // r2: a reply that still spoke before waiting is never answered again (+Addressing decideDecline).
            addressingBook.noteDecline(item: currentInputItemId, spoke: responseHadAudio || responseHadText)
        } else if answered {
            windowClock.noteAddressedTurn(at: now)
            flushWearerLine()
            if let id = currentInputItemId, !answeredItemIds.contains(id) {
                answeredItemIds.append(id)
                if answeredItemIds.count > 32 { answeredItemIds.removeFirst() }
            }
        }
        settleNameEndsRequest(responseId: responseId, status: status, answered: answered)   // S1034 fix-up (+Addressing)
        // s1023 journal: the response, the reply so far when no transcript came, and every call that will never run (C8).
        history?.journal?.responseDone(id: responseId, status: status, reason: reason,
                                       origin: Self.originName(tools.origins.origin(of: responseId)), item: currentInputItemId,
                                       answered: answered, sideTalk: onlyWait, hadAudio: responseHadAudio, calls: calls,
                                       replyText: replyText)
        if !responseHadAudio && runnable.isEmpty { awaitingReplySince = nil }
        if answered, Self.isWearerOrigin(tools.origins.origin(of: responseId)) {
            // A wearer request that Aster answered (audio or a real tool): "moved on" for a
            // quick result counts these, never raw speech starts (a cough, side talk).
            wearerRequestCount += 1
            // Patch M2 C2 (FIX_PLAN rank 9): only a substantive turn moves on (a new task, or 3+ words that
            // are not just "Aster"); judged before this response's own tools start (their dispatch count).
            let newTask = runnable.contains { $0.name != AsterTool.waitForUser.rawValue && $0.name != AsterTool.showCard.rawValue }
            let transcript = currentTurnUtterance.flatMap { u in u.itemId == currentInputItemId ? u.text : nil }
            tools.noteAnsweredTurn(itemId: currentInputItemId, dispatchedTool: newTask, transcript: transcript)
            if status == "completed", turnAddressed { noteAnsweredTurnForSoftSpeech() }
            // r2 (Critique MUST-3): the phone's answers asked before this turn are not said any more.
            if status == "completed" { tools.noteWearerTurnAnswered(startedAt: turnStartedAt) }
            // Patch M2 C1: an owed (cut-off) result this spoken reply carried is not given again.
            if responseHadAudio { tools.noteWearerReplyDone(reply: replyText) }
        }
        if responseHadText { finishQuietReply(responseId: responseId, status: status, calls: calls) }
        // Read before `resultResponseDone` drops the record: the result this response delivered.
        let delivered = responseId.flatMap { tools.deliveries.byResponse[$0] } ?? []
        // s1025 r3 (T5): what a resay needs of this reply, should Aster's own echo have cut it.
        noteEchoReplyDone(responseId: responseId, status: status, reason: reason, calls: calls,
                          delivered: !delivered.isEmpty,
                          madeOutput: responseHadAudio || responseHadText
                              || calls.contains { $0.name != AsterTool.waitForUser.rawValue },
                          at: Double(atNs) / 1e9)
        // s1023 review: a RECENT CONVERSATION refresh that waited for this response goes now (in place).
        recentContextFlushPending()
        recentNoteAsks(runnable)
        if !runnable.isEmpty { tools.handleCompleted(runnable, responseHadAudio: responseHadAudio) }
        if !dropped.isEmpty { deferDroppedReruns(dropped) }
        lookResponseDone(responseId: responseId)
        // A result response the wearer spoke over before any audio: noted once as unheard.
        tools.resultResponseDone(responseId: responseId, status: status, hadAudio: responseHadAudio,
                                 spokenOver: bargedIn)
        tools.responseDidFinish()
        // STABILITY_SPEC §3.3: a phone-created reply (a result's) that ended without audio, failed or was
        // cancelled never starts the speech its card is waiting for: the card's rail falls back at once
        // instead of after the 3 s timeout (owner L's `speechExpectationEnded`).
        if !responseHadAudio, case .phone? = tools.origins.origin(of: responseId) {
            let cause = status == "cancelled" ? "cancel" : status == "failed" ? "failed" : "no_audio"
            lensController?.speechExpectationEnded(reason: cause)
        }
        // Patch M4 review fix (SPEC §3.1 rule 3): the topic-change half of staleness, once per addressed wearer turn.
        if status == "completed", answered, !onlyWait, turnAddressed, Self.isWearerOrigin(tools.origins.origin(of: responseId)) {
            // W2 leave-now L9: the leave card he asked for is the turn's own visual too.
            let phoneCardUp = tools.phoneIntentCardUp(turn: wearerTurnCount) || tools.leaveIntentUp(turn: wearerTurnCount)
            let turn = LensTurnSubject.of(calls: calls.filter(\.isComplete).map { ($0.name, $0.arguments) },
                                          phoneCardUp: phoneCardUp)
            lensController?.wearerTurnEnded(subject: turn.subject,
                                            hadVisual: turn.hadVisual || responseHadShowCard)
        }
        let hadShowCard = responseHadShowCard || calls.contains { $0.name == AsterTool.showCard.rawValue }
        // Track cal (Critique m19) and W2 leave-now (critique G): a turn whose phone card holds the lens (the phone's own
        // calendar line or this turn's agenda; the leave card he asked for) gets no spoken-number, spoken or remainder card
        // over it. The holds are one OR in the phone-intent chain's order (+IntentChain `phoneCardHold`).
        if let hold = phoneCardHold(responseId: responseId) {
            if responseHadAudio { log.log("card_fallback", data: ["response_id": responseId.map { .string($0) } ?? .null,
                                                                  "source": .null, "built": false,
                                                                  "reason": .string(hold.fallbackReason),
                                                                  "value_len": .int(0)]) }
        } else if IncompleteReply.applies(status: status, reason: reason, hadAudio: responseHadAudio, bargedIn: bargedIn) {
            presentRemainderCard(responseId: responseId, reason: reason, hadShowCard: hadShowCard)
        } else if responseHadAudio, status == "completed" || status == "incomplete", experience.flagCardFallback {
            // Patch M1: a tool still running for this response (quick search, picture, look) brings its own card.
            let hadTool = calls.contains { $0.name != AsterTool.showCard.rawValue && $0.name != AsterTool.waitForUser.rawValue }
            presentFallbackCard(responseId: responseId, hadShowCard: hadShowCard, delivered: delivered, hadTool: hadTool)
        }
        refreshVoiceState()
        // A response with the mic closed that produced no audio (or whose audio already
        // drained): the wearer's own audio can come back now. Audio still playing releases
        // when it drains (trackPlayout).
        if !gate.isOpen { releaseAudioForWearer(reason: "response_done") }
    }

    /// Server VAD or a typed C2 turn started the response; an unknown id (no response.created
    /// seen) counts as the wearer's, as server VAD is the default origin.
    static func isWearerOrigin(_ origin: ResponseOrigin?) -> Bool {
        switch origin {
        case nil, .wearerVoice?, .wearerText?: return true
        case .phone?: return false
        }
    }

    /// The current input item turned out to be side talk: a late transcript of it is dropped.
    func noteSideTalkItem() {
        // Wave 2 capture C10 (critique B5): the model's wait_for_user lost the race to a capture the phone took on words r2
        // would answer after all (the name, a Talk, a bare "Aster" before): the turn stays the capture's.
        if captureKeepsClaimOnDecline() { return }
        lastSideTalkAt = now   // wave 2 (cloud bridge P8c): side talk keeps machine results off the voice for 60 s
        guard let id = currentInputItemId, !sideTalkItemIds.contains(id) else { return }
        lookTurnVerdict(itemId: id, sideTalk: true, transcript: nil)
        sideTalkItemIds.append(id)
        if sideTalkItemIds.count > 32 { sideTalkItemIds.removeFirst() }
    }

    // MARK: Wearer transcript (voice commands, addressing, history)

    /// `itemId` is the server's input item (nil for C2 / typed text, which is always current).
    /// Input transcription runs asynchronously and can land after `response.done` or after the
    /// next speech_started, so a transcript is matched to its own turn by item id.
    func handleWearerTranscript(_ raw: String, at t: Double, itemId: String? = nil) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // Wave 2 cloud bridge (crit B4): a spoken "cancel" while a send waits in its undo window denies it, side talk or
        // not (the model may answer a short "cancel" with wait_for_user); before every return below. Next phone build
        // (w2-cloud-bridge merge): the echo's return included: a deny is the safe side, and a deny the echo guard took for
        // Aster's own words would let the send go.
        handsDenyHeldApproval(text)
        // s1025 r2 (item 2): Aster's own speech heard back through the glasses mic is never the wearer's turn.
        if handleEchoTranscript(text, itemId: itemId, at: t) { return }
        lastUserUtterance = (text, t)
        addOns.lastWearerLine = (itemId, t)   // s1025 r3: its item (EchoGuard.previousTurnWithin)
        // Patch M2 C2: a transcript (often landing after its answer) decides whether that turn was substantive.
        tools.noteTurnTranscript(itemId: itemId ?? currentInputItemId, text: text)
        // r2 fix (review #6, #16): kept by item for the decline decisions, whenever the router reports the decline.
        if let itemId { addressingBook.noteTranscript(item: itemId, text: text) }
        let isCurrent = itemId == nil || currentInputItemId == nil || itemId == currentInputItemId
        // s1023 journal: every transcript (side talk and late lines too), before the returns below drop them from History.
        history?.journal?.wearer(text, item: itemId, current: isCurrent, turnAddressed: turnAddressed,
                                 answered: itemId.map(answeredItemIds.contains) ?? false,
                                 sideTalk: itemId.map(sideTalkItemIds.contains) ?? false, memo: memo != nil)
        if let itemId, sideTalkItemIds.contains(itemId) {
            // Side talk (answered with wait_for_user): never History, never a command.
            // r2 (Critique MUST-7, point 14): unless it named Aster (answered after all); quieting and privacy still run.
            handleDeclinedTranscript(text, itemId: itemId)
            scheduleContextUpdate()
            return
        }
        if let itemId, !isCurrent {
            // A late transcript of an earlier turn: kept only if Aster answered that turn.
            if answeredItemIds.contains(itemId) { writeWearerLine(text, at: t, itemId: itemId) }
            // r2 fix (review #18): "Aster, off the record." whose words land after his next turn started (it went on at
            // once and cut the reply) still takes effect when said to Aster.
            if gate.isOpen { _ = handleMemoryVoiceAct(text, addressed: memoryActAddressed(text, item: itemId)) }
            // r2 fix (review #4): a bare "Aster" heard after the next turn started (that turn's speech cut its reply)
            // still protects the request after it.
            if VoiceCommandParser.parse(text) == .attention { noteBareNameHeardLate(itemId: itemId) }
            scheduleContextUpdate()
            return
        }
        currentTurnUtterance = (text, t, itemId)
        // The phone-intent chain's transcript trigger point (+IntentChain): track cal's "pull up my calendar" and calendar
        // questions (Critique m17), W2 capture's "add this to my calendar", a leave question about the trip ahead, then
        // weather and time; a transcript that lands after the reply started still gets its card (Patch M4).
        runPhoneIntentChain(.transcript)
        // Patch M2 review (C2): a lookup this turn cut off is re-run only if this turn did not call it off.
        resolveDroppedReruns(itemId: itemId, transcript: text)
        if addressing.strict, AddressingPolicy.containsName(text) { markAddressed() }
        if AddressingPolicy.containsName(text) { turnAddressedByPolicy = true }
        lookTurnVerdict(itemId: itemId ?? currentInputItemId, sideTalk: false, transcript: text)
        pendingWearerLine = text
        pendingWearerLineAt = t
        if turnAddressed { flushWearerLine() }
        // Memory v2 voice acts ("off the record", "forget everything") and layer R: addressed only.
        // r2 fix (review #18): a memory act also when its words were said to Aster (the name, as for the profile name; a
        // bare "Aster" just before): the reply that marks the turn addressed usually starts after its words, so outside
        // the follow-up window "Aster, off the record." never ran.
        if gate.isOpen, handleMemoryVoiceAct(text, addressed: turnAddressed || memoryActAddressed(text, item: itemId)) {
            scheduleContextUpdate()
            return
        }
        if turnAddressed { maybeInjectProactiveMemory(text) }
        // Patch M2 C13 (founder item b): "my name is …" is saved to the profile on the phone.
        if gate.isOpen, turnAddressed || AddressingPolicy.containsName(text) { captureProfileName(text) }
        // Wave 2 capture C10 (design §2.1, critique B5): a short reply to the capture card on the lens ("yes", "2", "cancel",
        // "undo") is the capture's, before the voice commands; add, pick, all and undo wait for the model's verdict on it.
        if handleCaptureCommand(text) {
            scheduleContextUpdate()
            return
        }
        // Patch M4 Step 6 (SPEC §4.5): picture commands parse only while the lens context allows them. Wave 2 cloud bridge
        // (design §5.7): the machine's stop and resume phrases only while the coordinator allows them.
        let parsed = VoiceCommandParser.parse(text, picture: pictureCommandContext, hands: handsCommandContext)
        if parsed == nil, gate.isOpen, turnAddressed {
            let hints = VoiceCommandParser.missHints(text)
            if !hints.isEmpty { log.log("voice_cmd", data: ["command": "none", "hint": .array(hints.map { .string($0) })]) }
        }
        if let command = parsed, gate.isOpen {
            if command == .look, captureOwnsTurn {
                // Wave 2 capture C10 (critique m17's one exception): the capture claimed this turn; VoiceCommandParser reads
                // its in-front-of-me words as "what am I looking at", which is no second ask (no Meta AI flow, no renewal).
                log.log("voice_cmd", data: ["command": .string(command.rawValue), "skipped": "capture"])
            } else if command == .goQuiet, DiscretionPolicy.goQuietScope(addressed: turnAddressed, text: text) == .sessionOnly {
                // Unaddressed "stay quiet" (a bystander, or the wearer talking to someone): it may
                // make Aster quieter for this session, but it never brings back a lens the wearer
                // hid and never changes the saved setting (review fix, 1 Oct).
                log.log("conv_voice_command", data: ["command": .string(command.rawValue), "addressed": false])
                setQuiet(true, source: .voice, persist: false)
            } else if addressing.commandAllowed(command, addressed: turnAddressed, text: text, now: now) {
                log.log("conv_voice_command", data: ["command": .string(command.rawValue)])
                if turnAddressed { flushWearerLine() }
                perform(voiceCommand: command, words: text)
            } else {
                // Side-talk quiet (§4.3, G10) and strict mode: unaddressed speech never runs a command.
                log.log("conv_voice_command_ignored", data: ["command": .string(command.rawValue),
                                                             "strict": .bool(addressing.strict)])
            }
        }
        scheduleContextUpdate()
    }


    /// The turn turned out to be for Aster: the lens may react again and its line is kept.
    func markAddressed() {
        guard !turnAddressed else { return }
        turnAddressed = true
        flushWearerLine()
        refreshVoiceState()
    }

    private func flushWearerLine() {
        guard let line = pendingWearerLine else { return }
        pendingWearerLine = nil
        // s1023 history: the pending line is the current turn's transcript (`currentTurnUtterance`), so its item id.
        writeWearerLine(line, at: pendingWearerLineAt ?? now, itemId: currentTurnUtterance?.itemId)
        pendingWearerLineAt = nil
    }

    /// A wearer line kept for an addressed / answered turn: History marks it addressed (memory v2,
    /// MEMORY_SPEC §2.5) and it may feed memory.
    private func writeWearerLine(_ line: String, at t: Double, itemId: String? = nil) {
        appendTranscript("You: " + line)
        lensCaptions = LensCaptionLine.appending(LensCaptionLine(speaker: .you, text: line, at: now), to: lensCaptions)
        pushSnapshot()
        history?.append(.you, line, addressed: true)
        recentNoteWearer(line, itemId: itemId)
        history?.setTopic(line)
        noteAddressedUtterance(line, at: t)
    }

    func asterSpoke(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        history?.journal?.aster(t, response: currentResponseId, textOnly: responseHadText && !responseHadAudio)  // s1023 journal
        appendTranscript("Aster: " + t)
        lensCaptions = LensCaptionLine.appending(LensCaptionLine(speaker: .aster, text: t, at: now), to: lensCaptions)
        pushSnapshot()
        // S1024 merge: a reply the phone cut (r2's guard, the bare-name cancel) is not something Aster said; the journal
        // keeps it under its cancelled response.
        if !addressingBook.wasCut(currentResponseId) {
            history?.append(.aster, t, memoryIds: memoryIdsForAsterLine(t))
            // r2 notes point 17: RECENT CONVERSATION leaves phone lines out by their origin, not their words.
            recentNoteAster(t, phoneLine: isPhoneLineResponse(currentResponseId))
        }
        recentOutputs.append((t, now))
        if recentOutputs.count > 8 { recentOutputs.removeFirst() }
        if options?.audioConfig == .c2 { speech.noteAssistantSpoke(t) }
        if !lastCardLines.isEmpty, CardText.readAloud(cardLines: lastCardLines, spoken: t) {
            // §8.7 guard metric: an eval signal, not a runtime block.
            log.log("card_read_aloud", data: ["len": .int(t.count)])
        }
    }

    static func originName(_ origin: ResponseOrigin?) -> String {
        switch origin {
        case nil: return "unknown"
        case .wearerVoice?: return "voice"
        case .wearerText?: return "text"
        case .phone?: return "phone"
        }
    }

    /// The lens takes a phone card now (available, not held by a probe, not quiet-routed text).
    var lensAcceptsFallbackCard: Bool {
        guard let lc = lensController, !lensHeldByProbe else { return false }
        return lc.availability == .available
    }

    /// STABILITY_SPEC §5.3 wiring: after a spoken reply with no show_card, owner L's `CardFallback`
    /// may build a fact card from the one number Aster said (never computed or reformatted); it goes
    /// through the validator like a model card. Logs `card_fallback` (no value, no label) and
    /// `card_missing` when the reply had a number but no card went up.
    private func presentFallbackCard(responseId: String?, hadShowCard: Bool, delivered: [ResultDelivery], hadTool: Bool) {
        let reply = replyText
        // A quick / research result delivered by this response already put its app card up before
        // the speech (ToolRouter); the lens still showing a card is that card.
        // Patch M2 C3 (FIX_PLAN rank 14): only a card installed for a task this response delivered counts.
        let appCard = !delivered.isEmpty && tools.cardBelongs(toAny: delivered.map(\.callId))
        let input = CardFallback.Input(replyText: reply, responseHadShowCard: hadShowCard, appCardSentForResponse: appCard,
                                       quick: nil, evidence: delivered.isEmpty ? [] : tools.evidenceTexts,
                                       addressed: turnAddressed || !delivered.isEmpty, lensAcceptsCards: lensAcceptsFallbackCard,
                                       spokenNumbers: SpeechToLens.allows(.spokenNumber, settings: experience))
        let outcome = CardFallback.decide(input)
        let id = responseId.map { JSONValue.string($0) } ?? .null
        // The same number rule as the fallback itself (a year alone is not an answer number).
        let hasNumber = CardFallback.numericTokens(in: reply).contains { !$0.isYearAlone }
        switch outcome {
        case .card(let args, let source):
            log.log("card_fallback", data: ["response_id": id, "source": .string(source.rawValue), "built": true,
                                            "reason": .null, "value_len": .int(args.title.count)])
            Task { @MainActor [weak self] in
                guard let self else { return }
                let result = await self.toolRouterPresentCard(args, callId: "fallback")
                if result.sent {
                    self.lensController?.recordMetric(.cardFallback)
                } else if hasNumber {
                    self.log.log("card_missing", data: ["response_id": id,
                                                        "reason": .string(result.reason?.rawValue ?? "not_sent")])
                    self.lensController?.recordMetric(.cardMissing)
                }
            }
        case .none(let reason):
            log.log("card_fallback", data: ["response_id": id, "source": .null, "built": false,
                                            "reason": .string(reason), "value_len": .int(0)])
            // Patch M1: no number card -> the reply's own words go up as the turn's card. Patch M4 (SPEC §3.7 S1):
            // only behind `flagSpokenCards` (default off); the transcript never becomes lens text otherwise.
            if SpeechToLens.allows(.spokenCard, settings: experience),
               presentSpokenCard(responseId: responseId, reason: reason, hadTool: hadTool) { return }
            if hasNumber, reason != "model_card", reason != "app_card", reason != SpeechToLens.offReason {
                log.log("card_missing", data: ["response_id": id, "reason": .string(reason)])
                lensController?.recordMetric(.cardMissing)
            }
        }
    }

    /// Patch M1 (the lens shows what Aster says): after a spoken reply that put
    /// no card up, `SpokenAnswerCard` condenses the reply's own words (the completed output transcript) into
    /// the Lens v2 hero + up to 3 detail lines and sends it ONCE for the turn. A model card that arrives later
    /// replaces it (one update); a card already up for this turn, a running task or a pending tool result
    /// keeps the lens as it is. Logs `spoken_card {response_id, sent|skip, words, lines}`: codes and counts
    /// only, never the text. Returns true when a card was built and handed to the lens.
    private func presentSpokenCard(responseId: String?, reason: String, hadTool: Bool) -> Bool {
        let id = responseId.map { JSONValue.string($0) } ?? .null
        guard let lc = lensController else { return false }
        let cardThisTurn: Bool = {
            guard lc.hasCardUp, let sent = lc.cardSentAt else { return false }
            guard let started = turnStartedAt else { return true }
            return sent >= started
        }()
        let gate = SpokenAnswerCard.Gate(fallbackReason: reason, responseHadTool: hadTool, cardSentThisTurn: cardThisTurn,
                                         workRunning: lc.hasWorkSlot, spokenCardSentThisTurn: spokenCardTurn == wearerTurnCount)
        if let skip = SpokenAnswerCard.skipReason(gate) {
            if SpokenAnswerCard.captionableReasons.contains(reason) {
                log.log("spoken_card", data: ["response_id": id, "sent": false, "skip": .string(skip)])
            }
            return false
        }
        guard let content = SpokenAnswerCard.build(reply: replyText) else {
            log.log("spoken_card", data: ["response_id": id, "sent": false, "skip": "short"])
            return false
        }
        spokenCardTurn = wearerTurnCount
        let words = CardFallback.wordCount(replyText)
        let lineCount: Int = { if case .answer(_, let l, _) = content { return l.count }; return 0 }()
        let wipes = wipeMark
        Task { @MainActor [weak self] in
            guard let self, let lc = self.lensController, !self.lensHeldByProbe else { return }
            // Straight to the lens (not the router's app-card path): History already holds Aster's line, so the
            // caption card is not written there a second time. "Save that" grounds on what the wearer saw.
            let rail = LensRail(self.voiceState.stateWord ?? .micOff, primary: .done, secondary: nil)
            // Patch M4 Step 6 (SPEC §3.7 S2-S4): a spoken card is speech; it never enters Recent, Last or Kept.
            let result = await lc.presentAppCard(content, rail: rail, origin: .speech)
            if result.sent {
                self.keepForSaveThat(CardText.lines(of: content), sentSince: wipes)
            }
            self.log.log("spoken_card", data: ["response_id": id, "sent": .bool(result.sent), "words": .int(words),
                                               "lines": .int(lineCount),
                                               "reason": result.reason.map { .string($0.rawValue) } ?? .null])
        }
        return true
    }

    /// A3: the reply was cut off after its audio started (`max_output_tokens`): the reply's own
    /// words go on an answer card, so the rest is readable. Never for a barge-in or a client cancel.
    private func presentRemainderCard(responseId: String?, reason: String?, hadShowCard: Bool) {
        let id = responseId.map { JSONValue.string($0) } ?? .null
        // Patch M4 (SPEC §3.7 S7): the reply's own words go on the lens only behind `flagSpokenCards` (default off).
        guard SpeechToLens.allows(.remainder, settings: experience) else {
            log.log("reply_remainder_card", data: ["response_id": id, "sent": false, "reason": .string(reason ?? "unknown"),
                                                   "why_none": .string(SpeechToLens.offReason)])
            return
        }
        guard !hadShowCard, lensAcceptsFallbackCard, let content = IncompleteReply.card(replyText: replyText) else {
            log.log("reply_remainder_card", data: ["response_id": id, "sent": false, "reason": .string(reason ?? "unknown"),
                                                   "why_none": .string(hadShowCard ? "model_card" : "lens_or_short")])
            return
        }
        let words = replyText.split(separator: " ").count
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.presentSpeechAppCard(content, primary: .done, secondary: nil)
            self.log.log("reply_remainder_card", data: ["response_id": id, "sent": .bool(result.sent),
                                                        "reason": .string(reason ?? "unknown"), "words": .int(words)])
        }
    }

    // MARK: Turns (§9.4 latency log)

    var currentTurnIsOpen: Bool { !turns.isEmpty && loggedTurnIndex < turns[turns.count - 1].index }

    func beginTurn() {
        finalizeTurn()
        let next = (turns.last?.index ?? 0) + 1
        var turn = TurnTiming(index: next)
        let context = log.contextSnapshot()
        turn.probeItem = context.item
        turn.probeStep = context.step
        turn.route = audio.snapshot()
        turns.append(turn)
        if turns.count > 100 { turns.removeFirst(turns.count - 100) }
    }

    func updateTurn(_ change: (inout TurnTiming) -> Void) {
        guard currentTurnIsOpen else { return }
        change(&turns[turns.count - 1])
    }

    func finalizeTurn() {
        guard currentTurnIsOpen, let turn = turns.last else { return }
        loggedTurnIndex = turn.index
        var data = turn.asJSON().objectValue ?? [:]
        data["eos_to_first_audio_ms"] = turn.endOfSpeechToFirstAudioMs.map { .double($0) } ?? .null
        data["local_eos_to_first_audio_ms"] = turn.localEndOfSpeechToFirstAudioMs.map { .double($0) } ?? .null
        data["local_eos_ns"] = turn.localEosNs.map { .int(Int(clamping: $0)) } ?? .null
        data["probe_item"] = turn.probeItem.map { .int($0) } ?? .null
        data["probe_step"] = turn.probeStep.map { .string($0) } ?? .null
        data["route"] = turn.route?.asJSON() ?? .null
        data["cfg"] = options.map { .string($0.audioConfig.rawValue) } ?? .null
        data["vad"] = options.map { .string($0.vad.wireValue) } ?? .null
        data["addressed"] = .bool(turnAddressed)
        log.log("turn_timing", data: data)
    }

    func markInterrupted() { updateTurn { $0.interrupted = true } }

    /// First audio of the current turn. The player queue ("playout") is the evidence; the
    /// network event is logged as a fallback source when it arrives first.
    func noteFirstAudio(atNs: UInt64, source: String) {
        guard currentTurnIsOpen, let turn = turns.last, turn.firstAudioNs == nil,
              turn.speechStoppedNs != nil || turn.finalTranscriptNs != nil else { return }
        updateTurn {
            $0.firstAudioNs = atNs
            $0.firstAudioSource = source
        }
        log.log("conv_first_audio", data: ["turn": .int(turn.index), "source": .string(source),
                                           "eos_to_first_audio_ms": turns.last?.endOfSpeechToFirstAudioMs.map { .double($0) } ?? .null])
    }

    // MARK: Audio route events (AppModel forwards AudioRoute.events)

    func handle(audioEvent: AudioRouteEvent) {
        switch audioEvent {
        case .routeChanged(let reason, let snapshot):
            // s1025 r2 (item 4): nothing Aster says plays on the phone's own receiver or speaker (glasses only).
            noteSpeechOutput(snapshot, reason: reason)
            // s1025 r3 (T2): with the glasses' link down, whether their own audio went too (the glasses-gone notice).
            glassesGoneRouteChanged()
            // §10.4 rules 1 and 5: the look settles again, or fails if the camera is running.
            lookRouteChanged()
            if phase == .live { scheduleRouteCheck(trigger: "route_change:" + reason) }
        case .interruptionBegan:
            // Patch A1: the CallKit state and the app state on each began (who interrupted us).
            let callActive = Self.phoneCallActive()
            log.log("conv_audio_interruption", data: ["phase": "began", "state": .string(voiceState.logName),
                                                      "mic_open": .bool(gate.isOpen), "call": .bool(callActive),
                                                      "app_state": .string(AppModelAppState.current()),
                                                      "episode_open": .bool(interruptionSince != nil)])
            // The interruption (not the wearer) closes an open mic: it may resume on `.ended`.
            // Only the FIRST began of an episode arms the resume and starts the clock: iOS can send
            // several began events before one ended (hardware log, run 2), and by the second one
            // the interruption itself has closed the mic. Wearer pauses still disarm it
            // (`pauseMic` non-hold branch, `talk()`). Patch M2 review: a new episode replaces a K7 trickle.
            let firstOfEpisode = interruptionBook.began(now: now, tracked: phase == .live || isConnectingOrReconnecting,
                                                        micOpen: gate.isOpen, live: phase == .live)
            // Calls, Siri and other audio: PAUSED, results held (§4.2, §5.10). A later `began` of the
            // same episode changes nothing (the mic is already closed by it).
            if firstOfEpisode || gate.isOpen {
                pauseMic(cause: callActive ? .call : .audioInterruption)
            }
            // Patch A1: iOS may never send `ended`: retry the reclaim while the wearer's Talk is in force.
            if firstOfEpisode, interruptionResumeArmed, !callActive { scheduleInterruptionReclaim() }
        case .interruptionEnded(let shouldResume):
            let since = interruptionBook.endEpisode()
            interruptionReclaimTask?.cancel()
            interruptionReclaimTask = nil
            log.log("conv_audio_interruption", data: ["phase": "ended", "should_resume": .bool(shouldResume),
                                                      "state": .string(voiceState.logName)])
            guard phase == .live || isConnectingOrReconnecting else { return }
            // The warm clock was held while the interruption had the mic: it counts from now.
            if !gate.isOpen { warmClock.restart(at: now) }
            let pausedBy: PauseCause?
            if case .paused(let cause) = closedAs { pausedBy = cause } else { pausedBy = nil }
            let (decision, wasArmed) = interruptionBook.decide(pausedBy: gate.isOpen ? nil : pausedBy,
                                                               shouldResume: shouldResume)
            let config = options?.audioConfig.rawValue ?? ""
            if decision == .resume, InterruptionResume.routeAllowsResume(config), phase == .live, channelOpen, !callDead {
                let gap = since.map { now - $0 }
                Task { @MainActor [weak self] in await self?.resumeAfterInterruption(gapSeconds: gap) }
                return
            }
            var why = "route"
            if case .stayPaused(let reason) = decision { why = reason }
            log.log("conv_resume_skipped", data: ["cause": "interruption_ended", "why": .string(why), "cfg": .string(config)])
            // Patch M2 K7 (integration; audit C4): an `ended` without `shouldResume` while the wearer's Talk is in
            // force keeps the episode open on the slow reclaim (15 s steps, 5 min at most) instead of stopping it.
            // Each attempt still re-checks Talk, the call, the route and other audio (InterruptionReclaim.step).
            // Patch M2 review: the trickle has its own start (`interruptionTrickleSince`); `interruptionSince` stays nil,
            // so the next `began` starts a fresh episode and the warm clock is not held by this one.
            if decision == .stayPaused(reason: "no_should_resume"), wasArmed, phase == .live, channelOpen, !callDead,
               InterruptionResume.routeAllowsResume(config), !Self.phoneCallActive() {
                interruptionBook.startTrickle(episodeStart: since, now: now)
                scheduleInterruptionReclaim()
            }
            // P4 / PM 17: AudioRoute leaves the session released so the wearer's audio comes back;
            // Aster stays PAUSED (never back to Listening). Audio IO stays stopped until the next
            // Talk retakes the session (`reclaimAudio`). A held result stays "Result ready" (§5.10).
            if audio.isYielded { suspendAudioIONoWait(true) }
            refreshVoiceState()
        case .mediaServicesReset:
            if phase != .off, !Self.isEnded(phase) { end(cause: .deviceError) }
        case .hfpChanged:
            break   // AppModel forwards it to GlassesSession (the DAT lifecycle policy)
        }
    }

    /// FIX_PLAN §10 item 2: the interruption that closed the mic is over and iOS says it may
    /// resume. Re-activate the session, re-verify the GLASSES route (C1 / C2; never the phone
    /// mic), and reopen the mic through the gate, so the mic-open earcon plays (T1: the wearer's
    /// Talk is still in force; T3). On any failure stay paused: Talk resumes.
    func resumeAfterInterruption(gapSeconds: Double?) async {
        let gen = generation
        guard phase == .live, !gate.isOpen, let config = options?.audioConfig,
              InterruptionResume.routeAllowsResume(config.rawValue) else { return }
        await waitForGlassesGate(stage: "interruption_resume")
        // Patch A1: after a `began` with no `ended` our session is inactive but not "yielded":
        // reclaim it explicitly (never by an implicit unit start).
        if audio.isYielded || !audio.sessionActive {
            do {
                _ = try await audio.reclaim()
                routeSettledFrom = now
                await suspendAudioIO(false)
            } catch {
                log.log("conv_resume_skipped", data: ["cause": "interruption_ended", "why": "route_not_back",
                                                      "error": .string(String(describing: error))])
                if audio.isYielded { await suspendAudioIO(true) }
                notice = PhoneNotice(id: "interruption_paused", channel: .status,
                                     phoneText: "Paused by another sound. Talk to continue.", spoken: nil)
                refreshVoiceState()
                return
            }
        }
        guard gen == generation, phase == .live, channelOpen, !callDead, !gate.isOpen else { return }
        guard case .paused(let cause) = closedAs, InterruptionResume.interruptionCauses.contains(cause) else { return }
        guard audio.expectedRouteHolds(for: config, audio.snapshot()) else {
            log.log("conv_resume_skipped", data: ["cause": "interruption_ended", "why": "route_check"])
            return
        }
        closedAs = .standby
        gate.open(.userTalk)
        // Patch A1 (runA3 t=350.9: VPIO start_failed x3 while the lens said Listening): the mic is
        // open only once the hardware runs; one retry after 300 ms, otherwise stay paused.
        if !(await captureStartedAfterResume()) {
            guard gen == generation, phase == .live else { return }
            log.log("conv_resume", data: ["cause": .string(cause.rawValue), "ok": false, "why": "mic_not_started",
                                          "cfg": .string(config.rawValue)])
            pauseMic(cause: .audioInterruption)
            interruptionResumeArmed = false
            notice = PhoneNotice(id: "interruption_paused", channel: .status,
                                 phoneText: "Paused by another sound. Talk to continue.", spoken: nil)
            refreshVoiceState()
            return
        }
        interruptionBook.reset()
        interruptionReclaimTask?.cancel()
        interruptionReclaimTask = nil
        log.log("conv_resume", data: ["cause": "interruption_ended", "gap_s": gapSeconds.map { .double($0) } ?? .null,
                                      "cfg": .string(config.rawValue), "ok": true])
        refreshVoiceState()
    }

    /// Patch A1: the speech-path device's evidence that capture runs after a resume (true with the
    /// stock WebRTC device, which gives none).
    private func captureStartedAfterResume() async -> Bool {
        guard let device = realtime.factoryMode == .speechPath ? realtime.speechPath : nil else { return true }
        if await device.captureRunning() { return true }
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard phase == .live, gate.isOpen else { return false }
        return await device.retryCaptureStart()
    }

    /// Patch A1: bounded reclaim retries while an interruption with no `ended` holds the mic and the
    /// wearer's Talk is in force (InterruptionReclaim). Stops for a call, a wearer pause or `ended`.
    func scheduleInterruptionReclaim() {
        interruptionReclaimTask?.cancel()
        guard let delay = interruptionReclaim.nextDelay(now: now) else {
            log.log("conv_interruption_reclaim", data: ["outcome": "gave_up"])
            interruptionReclaimTask = nil
            interruptionBook.closeTrickle()   // Patch M2 review: the post-`ended` episode is over
            return
        }
        log.log("conv_interruption_reclaim", data: ["outcome": "scheduled", "delay_s": .double(delay)])
        let gen = generation
        interruptionReclaimTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, gen == self.generation else { return }
            self.interruptionReclaimTask = nil
            let config = self.options?.audioConfig.rawValue ?? ""
            let step = InterruptionReclaim.step(
                episodeOpen: self.interruptionBook.reclaimEpisodeOpen,
                armed: self.interruptionResumeArmed,
                live: self.phase == .live && self.channelOpen && !self.callDead, gateOpen: self.gate.isOpen,
                callActive: Self.phoneCallActive(),
                otherAudioPlaying: AVAudioSession.sharedInstance().isOtherAudioPlaying,
                routeAllows: InterruptionResume.routeAllowsResume(config))
            switch step {
            case .stop(let why):
                self.log.log("conv_interruption_reclaim", data: ["outcome": "stopped", "why": .string(why)])
                self.interruptionBook.closeTrickle()   // Patch M2 review: a stopped trickle closes its episode
            case .wait(let why):
                self.log.log("conv_interruption_reclaim", data: ["outcome": "waiting", "why": .string(why)])
                self.scheduleInterruptionReclaim()
            case .attempt:
                let gap = (self.interruptionSince ?? self.interruptionTrickleSince).map { self.now - $0 }
                self.log.log("conv_interruption_reclaim", data: ["outcome": "attempt"])
                await self.resumeAfterInterruption(gapSeconds: gap)
                if self.interruptionBook.reclaimEpisodeOpen, !self.gate.isOpen,
                   self.interruptionResumeArmed {
                    self.scheduleInterruptionReclaim()
                }
            }
        }
    }

    // MARK: Route checks

    /// Re-checks the config's expected route; a failure is confirmed once more after
    /// `routeDebounceSeconds` before the mic is paused or the session ended.
    func scheduleRouteCheck(trigger: String) {
        guard phase == .live, let config = options?.audioConfig else { return }
        routeCheckTask?.cancel()
        let gen = generation
        let delay = routeDebounceSeconds
        routeCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let first = self.audio.snapshot()
            if self.audio.expectedRouteHolds(for: config, first) {
                self.routeChecked(trigger: trigger, ok: true, snap: first, config: config)
                return
            }
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, gen == self.generation, self.phase == .live else { return }
            let snap = self.audio.snapshot()
            self.routeChecked(trigger: trigger, ok: self.audio.expectedRouteHolds(for: config, snap), snap: snap, config: config)
        }
    }

    private func routeChecked(trigger: String, ok: Bool, snap: RouteSnapshot, config: AudioConfig) {
        log.log("conv_route_check", data: [
            "trigger": .string(trigger), "ok": .bool(ok), "cfg": .string(config.rawValue),
            "requested_mode": .string(audio.requestedMode(for: config).rawValue),
            "effective_mode": .string(snap.mode), "state": .string(voiceState.logName), "route": snap.asJSON(),
        ])
        if ok {
            if pausedForRouteLoss {
                pausedForRouteLoss = false
                log.log("conv_route_restored", data: ["trigger": .string(trigger)])
            }
            return
        }
        // F2 review fix: while the session is yielded to the wearer's audio a failed check is expected, not a route
        // loss (the next Talk reclaims and checks the route itself).
        guard RouteReselectPolicy.routeCheckFailureCounts(audioYielded: audio.isYielded) else { return }
        // Recorded even while paused (review fix): the next Talk re-checks the route anyway.
        pausedForRouteLoss = true
        // Glasses only (review fix): a memo never continues on the fallback (phone) mic.
        memoStopIfRecording(.interrupted)
        guard gate.isOpen else { return }
        pauseMic(cause: .routeLost)
        presentRouteLost()
    }

    // MARK: C2 (glasses Speech text, experimental)

    func handleSpeech(_ event: SpeechSourceEvent) {
        guard let options, options.audioConfig == .c2, phase == .live else { return }
        switch event {
        case .transcript(let t):
            guard t.isFinal else { return }
            handleSpeechFinal(t)
        case .state(let s):
            if !speech.autoRevive, s == "stopped" { reviveSpeech(reason: s) }
        case .error(let e):
            if e == "revive_failed" { reviveSpeech(reason: e) }
        case .locale:
            break
        }
    }

    private func reviveSpeech(reason: String) {
        let t = now
        guard gate.isOpen, lastSpeechReviveAt == 0 || t - lastSpeechReviveAt > 5 else { return }
        lastSpeechReviveAt = t
        log.log("conv_speech_revive", data: ["reason": .string(reason)])
        speech.revive()
    }

    private func handleSpeechFinal(_ t: SpeechTranscript) {
        let text = t.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let at = now
        var drop: String?
        if text.isEmpty { drop = "empty" }
        else if !gate.isOpen { drop = "mic_closed" }
        else if realtime.playoutActive { drop = "speaking" }
        else if responseActive { drop = "response_active" }
        else if let ended = speechEndedAt, at - ended < outputTailSeconds { drop = "output_tail" }
        else if speech.isLikelyEcho(text) || recentOutputs.contains(where: { at - $0.at < 30 && ReplySummarizer.looksLikeEcho(heard: text, spoken: $0.text) }) {
            drop = "echo"
        }
        if let drop {
            log.log("conv_c2_drop", data: ["reason": .string(drop), "len": .int(text.count)])
            return
        }
        submitText(text, finalNs: t.receivedMonoNs)
    }

    /// C2: submit recognised (or typed) text as a user turn.
    func submitText(_ text: String) { submitText(text, finalNs: ProbeClock.monoNs()) }

    private func submitText(_ text: String, finalNs: UInt64) {
        guard phase == .live, channelOpen, gate.isOpen else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        beginTurn()
        recentTurnBegan(nil)
        updateTurn { $0.finalTranscriptNs = finalNs }
        turnAddressed = addressing.lensMayReact(now: now, transcriptSoFar: trimmed)
        turnAddressedByPolicy = turnAddressed
        if turnAddressed { addressedTurnCount += 1 }
        handleWearerTranscript(trimmed, at: now)
        turnSpeechEndedAt = now
        turnSpeechItemId = nil
        do {
            try realtime.sendEvent(.userText(trimmed))
            tools.noteWearerTextCreate()
            // Responsive round fix-up (the fast-reply skeptic's nit): an owed context goes right before this create too,
            // as before the router's, so the typed turn's reply reads it.
            flushContext(.create)
            try realtime.sendEvent(.responseCreate(instructions: nil))
        } catch {
            log.log("rt_send_error", data: ["type": "conversation.item.create", "error": .string(String(describing: error))])
            return
        }
        log.log("conv_text_submitted", data: ["len": .int(trimmed.count)])
        awaitingReplySince = now
        refreshVoiceState()
    }

    /// C2 half-duplex: unmute Speech after the output tail.
    func startOutputTail() {
        let gen = generation
        let tail = outputTailSeconds
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(tail * 1_000_000_000))
            guard let self, gen == self.generation, self.gate.isOpen, !self.realtime.playoutActive else { return }
            self.speech.setMuted(false)
        }
    }

    /// Speech was (re)attached by AppModel during a live C2 session: start it with the mic gate.
    func speechReattached() {
        guard let options, options.audioConfig == .c2, phase == .live else { return }
        let muted = !gate.isOpen || realtime.playoutActive
        speech.setMuted(muted)
        speech.start()
        log.log("conv_speech_reattached", data: ["state": .string(voiceState.logName), "muted": .bool(muted)])
    }
}


// MARK: - Patch M2 review (C2): a cut-off lookup waits for the cutting turn's words before it is re-run

extension ConversationController {
    /// The cutting turn is the current input item. When its transcript is already in, decide now; otherwise
    /// wait for it (`resolveDroppedReruns`) or `DroppedToolRerun.decideWait`, then re-run.
    func deferDroppedReruns(_ calls: [RealtimeFunctionCall]) {
        let item = currentInputItemId
        if let u = currentTurnUtterance, let item, u.itemId == item {
            settleDroppedReruns(calls, rerun: DroppedToolRerun.rerunAfter(cuttingTurn: u.text), why: "transcript")
            return
        }
        addOns.droppedReruns += calls
        addOns.droppedRerunItem = item
        addOns.droppedRerunTask?.cancel()
        let gen = generation
        addOns.droppedRerunTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(DroppedToolRerun.decideWait * 1_000_000_000))
            guard let self, !Task.isCancelled, gen == self.generation else { return }
            let pending = self.addOns.droppedReruns
            self.clearDroppedReruns()
            self.settleDroppedReruns(pending, rerun: true, why: "timeout")
        }
    }

    /// The cutting turn's transcript arrived.
    func resolveDroppedReruns(itemId: String?, transcript: String) {
        guard !addOns.droppedReruns.isEmpty else { return }
        if let want = addOns.droppedRerunItem, let itemId, itemId != want { return }
        let pending = addOns.droppedReruns
        clearDroppedReruns()
        settleDroppedReruns(pending, rerun: DroppedToolRerun.rerunAfter(cuttingTurn: transcript), why: "transcript")
    }

    func clearDroppedReruns() {
        addOns.droppedReruns.removeAll()
        addOns.droppedRerunItem = nil
        addOns.droppedRerunTask?.cancel()
        addOns.droppedRerunTask = nil
    }

    private func settleDroppedReruns(_ calls: [RealtimeFunctionCall], rerun: Bool, why: String) {
        guard !calls.isEmpty else { return }
        guard rerun, phase == .live else {
            log.log("tool_rerun", data: ["skipped": .int(calls.count), "why": .string(rerun ? "not_live" : "called_off")])
            return
        }
        recentNoteAsks(calls)
        for call in calls { tools.rerunDropped(call) }
    }
}
