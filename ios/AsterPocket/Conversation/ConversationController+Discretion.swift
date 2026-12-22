// ConversationController: discretion (docs/DISCRETION_SPEC.md). Owner: P3.
//
// Quiet mode is a `session.update` the phone sends (`output_modalities` ["text"] or ["audio"], plus
// whisper listening while quiet), never a voice/call body field, so it works with the deployed
// server. It is in effect only while the lens is available; otherwise Aster speaks. Text replies
// become an app-owned answer card (QuietReply). The rail tag "· Quiet" and the phone show the state.
// Trust rules are untouched: quiet never opens the mic (T1), the state word stays true (T2), mic
// earcons follow the Sounds setting (T3), Stop and Pause keep working (T4).
// Nothing here is hardware-verified.

import Foundation

extension ConversationController {
    // MARK: Toggle

    /// The wearer's choice from voice, the lens rail or the phone. Persisted by AppModel.
    /// `persist: false` is an unaddressed "go quiet" (review fix, 1 Oct): this session only, the
    /// saved setting is untouched and a lens the wearer hid stays hidden.
    func setQuiet(_ on: Bool, source: ActionSource, persist: Bool = true) {
        log.log("conv_quiet_request", data: ["on": .bool(on), "source": .string(source.rawValue), "persist": .bool(persist)])
        if on, persist, case .hidden? = lensController?.availability {
            // "Go quiet" needs the lens: bring a hidden one back (the wearer asked for lens answers).
            lensController?.showLens(source: source)
        }
        guard quietRequested != on else { applyDiscretion(reason: "toggle_same"); return }
        quietRequested = on
        if persist {
            experience.quietMode = on
            onQuietChanged?(on)
        }
        applyDiscretion(reason: "toggle_" + source.rawValue)
    }

    /// Quiet in effect now (what the session should be told).
    var quietTarget: Bool {
        guard !lensHeldByProbe, !quietSpeechUntilNextTurn else { return false }
        return DiscretionPolicy.quietInEffect(requested: quietRequested, availability: lensController?.availability ?? .idle)
    }

    /// Brings the live session in line with the target (output modalities, whisper listening).
    /// The pinned session speaks with the preset's VAD; `applied*` track what was changed since.
    func applyDiscretion(reason: String) {
        guard phase == .live, channelOpen, let options else { return }
        let quiet = quietTarget
        let whisper = DiscretionPolicy.whisperInEffect(quiet: quiet, setting: experience.whisperListening)
        guard quiet != appliedQuiet || whisper != appliedWhisper else { return }
        let halfDuplex = halfDuplexNow   // s1025 r2 (item 2): the route's verdict, or the hold after an echo
        let fields = DiscretionPolicy.sessionFields(quiet: quiet, whisper: whisper, preset: options.vad, halfDuplex: halfDuplex)
        do {
            try realtime.sendEvent(.sessionUpdate(session: fields))
        } catch {
            log.log("rt_send_error", data: ["type": "session.update", "error": .string(String(describing: error))])
            return
        }
        appliedQuiet = quiet
        appliedWhisper = whisper
        log.log("conv_quiet", data: ["quiet": .bool(quiet), "whisper": .bool(whisper), "requested": .bool(quietRequested),
                                     "reason": .string(reason)])
        // The context line ("Output: lens only") goes with the modality change, not 1 s later
        // (review fix, 1 Oct): no response in between runs text-only without being told.
        contextTask?.cancel()
        contextTask = nil
        sendContextNow()
        pushSnapshot()
    }

    /// A new call starts from the pinned session (spoken, preset VAD).
    func resetAppliedDiscretion() {
        appliedQuiet = false
        appliedWhisper = false
        quietSpeechUntilNextTurn = false
    }

    // MARK: Text replies (quiet)

    /// `response.done` of a response that produced text. Puts it on the lens, or explains why not.
    func finishQuietReply(responseId: String?, status: String?, calls: [RealtimeFunctionCall]) {
        let text = replyText
        // Track cal (Critique B3): this turn's calendar frame is the answer; its own text reply never replaces it (a
        // search result or a notice in the same turn still goes up: review fix).
        if calendarAgendaUpThisTurn, CalendarSpeech.frameAnswers(tools.origins.origin(of: responseId)) {
            log.log("quiet_reply", data: ["shown": false, "reason": "agenda", "len": .int(text.count)])
            return
        }
        let hadTool = calls.contains { $0.name != AsterTool.waitForUser.rawValue }
        let wearerOrigin = Self.isWearerOrigin(tools.origins.origin(of: responseId))
        let decision = QuietReply.decide(text: text, status: status, bargedIn: bargedIn, hadTool: hadTool,
                                         cardSentAt: lensController?.cardSentAt, turnStartedAt: turnStartedAt,
                                         wearerOrigin: wearerOrigin)
        switch decision {
        case .skip(let why):
            log.log("quiet_reply", data: ["shown": false, "reason": .string(why), "len": .int(text.count)])
        case .show(let content):
            // The follow-up window opens as after speech (§4.3): the reply is "said" on the lens.
            addressing.asterFinishedSpeaking(at: now)
            // Decided now, while this turn's recall is still the latest one.
            let mayHoldPrivate = replyMayHoldPrivateDetail
            let gen = generation
            Task { @MainActor [weak self] in
                guard let self, gen == self.generation else { return }
                guard let lc = self.lensController, !self.lensHeldByProbe else {
                    // No lens to show it on (the probe holds it): speak, never swallow (review fix).
                    self.log.log("quiet_reply", data: ["shown": false, "len": .int(text.count),
                                                       "reason": .string(self.lensHeldByProbe ? "probe_hold" : "no_lens")])
                    self.quietReplyFallback(text: text, content: content, privateDetail: mayHoldPrivate, why: "no_lens")
                    return
                }
                // Patch M4 Step 6: the quiet reply is Aster's words; never remembered as an answer (SPEC §3.7).
                let result = await lc.presentAppCard(content, rail: nil, origin: .speech)
                guard gen == self.generation else { return }
                self.log.log("quiet_reply", data: ["shown": .bool(result.sent), "len": .int(text.count),
                                                   "reason": result.reason.map { .string($0.rawValue) } ?? .null])
                if result.sent {
                    self.lastCardLines = CardText.lines(of: content)
                    self.scheduleContextUpdate()
                } else {
                    // Any not-sent reason, whether or not the lens availability changed (a lens
                    // still starting, a failed send): never swallow the answer (review fix).
                    self.quietReplyFallback(text: text, content: content, privateDetail: mayHoldPrivate,
                                            why: result.reason?.rawValue ?? "not_sent")
                }
            }
        }
    }

    /// A recall ran during this wearer turn and its delivery was not `aloud_ok` (private details
    /// on the lens): a text reply may hold the note itself, so the speech fallback must not read it.
    var replyMayHoldPrivateDetail: Bool {
        guard experience.privateToLens, let recall = tools.lastRecall, !recall.aloudOK else { return false }
        return recall.at >= (turnStartedAt ?? 0)
    }

    /// A quiet answer did not reach the lens. With the channel open, output switches to audio until
    /// the wearer's next turn and the answer is spoken; a reply that may hold a private detail is
    /// replaced by "I couldn't show it on the lens. Say it out loud?" (DISCRETION_SPEC §3). With the
    /// channel down (reconnecting, offline) it cannot be spoken: the card is kept and shown once
    /// when the call is live again.
    func quietReplyFallback(text: String, content: LensContent, privateDetail: Bool, why: String) {
        guard phase == .live, channelOpen else {
            pendingQuietCard = (content, now)
            log.log("quiet_reply_pending", data: ["reason": .string(why)])
            return
        }
        quietSpeechUntilNextTurn = true
        applyDiscretion(reason: "quiet_card_not_sent")
        guard !appliedQuiet else {
            log.log("quiet_reply_lost", data: ["reason": "modality_update_failed"])
            return
        }
        let line = privateDetail ? PrivateDelivery.fallbackAskLine : String(text.prefix(300))
        log.log("quiet_fallback", data: ["private": .bool(privateDetail), "len": .int(line.count), "reason": .string(why)])
        tools.speak(line, reason: "quiet_fallback")
    }

    /// A quiet card that waited for the channel: shown once if it is under 30 s old and quiet is
    /// still in effect; otherwise dropped (the conversation has moved on).
    func deliverPendingQuietCard() {
        guard let pending = pendingQuietCard else { return }
        pendingQuietCard = nil
        guard now - pending.at <= 30, appliedQuiet, let lc = lensController, !lensHeldByProbe else {
            log.log("quiet_reply_pending_dropped", data: ["age_s": .double(now - pending.at)])
            return
        }
        let gen = generation
        Task { @MainActor [weak self] in
            let result = await lc.presentAppCard(pending.content, rail: nil, origin: .speech)
            guard let self, gen == self.generation else { return }
            self.log.log("quiet_reply", data: ["shown": .bool(result.sent), "pending": true,
                                               "reason": result.reason.map { .string($0.rawValue) } ?? .null])
            if result.sent { self.lastCardLines = CardText.lines(of: pending.content) }
        }
    }

    // MARK: Soft-speech suggestion

    /// One addressed, answered wearer turn ended: maybe offer quiet (once per wear, never automatic).
    func noteAnsweredTurnForSoftSpeech() {
        let lensFree = lensController?.availability == .available
            && !((lensController?.cardSentAt).map { sent in turnStartedAt.map { sent >= $0 } ?? false } ?? false)
        let enabled = experience.suggestQuiet && lensFree && !lensHeldByProbe
        guard softSpeech.endAddressedTurn(enabled: enabled, quietRequested: quietRequested) else { return }
        log.log("quiet_suggested", data: [:])
        let gen = generation
        Task { @MainActor [weak self] in
            guard let self, gen == self.generation, let lc = self.lensController else { return }
            let rail = LensRail(self.voiceState.stateWord ?? .listening, primary: .done, secondary: .goQuiet)
            _ = await lc.presentAppCard(SoftSpeechMonitor.card, rail: rail, origin: .dashboard)
        }
    }
}
