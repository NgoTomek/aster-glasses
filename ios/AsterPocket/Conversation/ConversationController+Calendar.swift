// ConversationController: the calendar on the lens (track cal, s1023 C1; docs/s1023/cal-design.md §2-§3 with its
// Critique). App-only (EventKit).
//
// "Can you pull up a calendar for me?" used to be refused. Two ways in, one frame:
// - Voice path: an addressed "pull up / show my calendar" (every session), or any calendar question when `schedule` is
//   not pinned, is answered by the phone: the turn is claimed BEFORE any await (Critique B1), the model's reply is
//   cancelled (the C10 "turn the lens on" precedent), the frame goes up, and the phone says one short line through
//   the create gate (`voice_cmd:calendar`, scripted). Nothing is injected (Critique M8): the "Lens shows" line says the
//   range and counts, and a pinned `schedule` answers follow-ups.
// - Tool path: the model called `schedule`; its phone side (MemoryConversation) asks here for the frame. A `schedule`
//   call that streamed before the transcript owns the turn (B1(b)); the same request the phone already showed is not
//   sent again and the model stays silent (B1(c)); quiet mode keeps the frame and skips the reply (B3).
// While this turn's frame is up, a model `show_card` (except choices), the card fallback and a quiet text reply never
// replace it (B2, m19). Calendar access is asked only with the app in front; after a grant mid-ask the frame goes up
// once more with the calendar (m22). Logs carry codes and counts only, never a title.
// Nothing here is hardware-verified.

import EventKit
import Foundation

extension CalendarAccess {
    /// The EventKit permission now.
    static func current() -> CalendarAccess {
        let status = EKEventStore.authorizationStatus(for: .event)
        if status == .fullAccess { return .full }
        if status == .notDetermined { return .undetermined }
        if status == .writeOnly { return .writeOnly }
        if status == .restricted { return .restricted }
        return .denied
    }
}

extension ConversationController {
    /// `schedule` is in this session's tool list (`session.created`).
    var schedulePinned: Bool {
        SessionToolCatalog.shared.current.contains { $0["name"]?.stringValue == AsterTool.schedule.rawValue }
    }

    /// Critique B2 / B3 / m19: this wearer turn's agenda is on its way, or up and still the lens's card.
    var calendarAgendaUpThisTurn: Bool { addOns.calendar.agendaUp(turn: wearerTurnCount, onLens: calendarAgendaOnLens) }

    /// The card on the lens now is a calendar frame (review fix: Done, its 60 s or another card ends the hold).
    var calendarAgendaOnLens: Bool {
        if case .agenda? = toolRouterCurrentCard()?.content { return true }
        return false
    }

    /// Critique B1(b): a `schedule` call streamed in this wearer turn: the tool path owns the turn's frame (the phone
    /// never overrides a model that already acted).
    func noteScheduleCallStreamed() {
        guard experience.flagCalendarVoice else { return }
        addOns.calendar.claimForTool(turn: wearerTurnCount)
    }

    // MARK: Voice path

    /// Called when this turn's transcript lands, at the reply's first words and at a non-wait tool call. Once the turn
    /// has its transcript and is addressed, a calendar ask is decided once: phone, model or none (`calendar_intent`).
    func maybeHandleCalendarIntent(trigger: String) {
        guard experience.flagCalendarVoice, gate.isOpen, memo == nil, !addOns.calendar.decided(turn: wearerTurnCount),
              let utterance = currentTurnUtterance, utterance.itemId == nil || utterance.itemId == currentInputItemId,
              let intent = CalendarVoice.parse(utterance.text),
              // Critique m17: a voice command wins.
              VoiceCommandParser.parse(utterance.text, picture: pictureCommandContext) == nil else { return }
        let turn = wearerTurnCount
        // Not addressed yet: decided at the reply's first words or a tool call (never on side talk).
        guard CalendarRoute.addressedEnough(strict: addressing.strict, containsName: AddressingPolicy.containsName(utterance.text),
                                            addressed: turnAddressed) else { return }
        addOns.calendar.noteDecided(turn: turn)
        // Critique m17: the calendar answer suppresses the phone's date / time card for this turn.
        tools.notePhoneIntent(turn: turn)
        let decision = CalendarRoute.decide(intent, schedulePinned: schedulePinned,
                                            claimed: addOns.calendar.claimed(turn: turn) != nil)
        var fields: [String: JSONValue] = ["form": .string(intent.form.rawValue), "ask": .string(intent.args.ask.rawValue),
                                           "range": .string(intent.range), "why": .string(decision.why),
                                           "trigger": .string(trigger)]
        guard case .phone = decision else {
            if case .model = decision { fields["route"] = "model" } else { fields["route"] = "none" }
            log.log("calendar_intent", data: fields)
            return
        }
        let at = Date()
        guard case .success(let q) = ScheduleQueryParser.resolve(intent.args, now: at, zone: TimeZone.current),
              let request = CalendarRequest.from(q) else {
            fields["route"] = "none"
            fields["why"] = "range_unparsed"
            log.log("calendar_intent", data: fields)
            return
        }
        // Claimed now, before any await: a `schedule` result or a `show_card` arriving meanwhile sees it (B1(a)).
        guard addOns.calendar.claimForPhone(turn: turn, signature: request.signature) else {
            fields["route"] = "none"
            fields["why"] = "already_shown"
            log.log("calendar_intent", data: fields)
            return
        }
        fields["route"] = "phone"
        log.log("calendar_intent", data: fields)
        // The model's own reply (often "I can't pull up your calendar") is cancelled; the phone says what it shows.
        let cancelled = responseActive || asterSpeaking
        if cancelled { stopSpeaking(source: .voice, why: "phone_claim") }   // W2 capture C10 (critique m20)
        presentCalendarByVoice(request, turn: turn, cancelledReply: cancelled)
    }

    private func presentCalendarByVoice(_ request: CalendarRequest, turn: Int, cancelledReply: Bool) {
        let at = Date()
        let started = now
        let window = request.window(now: at, zone: TimeZone.current)
        guard let input = tools.memoryScheduleInputFor?(at, window) ?? tools.memoryScheduleInput?(at) else {
            addOns.calendar.noteSent(turn: turn, false)
            log.log("calendar_agenda", data: ["trigger": "voice", "sent": false, "reason": "no_input"])
            sayPhoneLine("I can't see your calendar right now.", reason: CalendarSpeech.lineReason)
            return
        }
        let agenda = buildAgenda(request, input: input, at: at, noEndDate: false)
        let quiet = quietTarget
        let gen = generation
        Task { @MainActor [weak self] in
            guard let self, gen == self.generation else { return }
            let sent = await self.presentAgendaCard(agenda).sent
            self.addOns.calendar.noteSent(turn: turn, sent)
            self.logAgenda(agenda, input: input, trigger: "voice", sent: sent, cancelledReply: cancelledReply, since: started)
            let access = input.calendarRead?.access ?? .full
            // s1025 quality (C1): the model is told, title-free, that the phone showed the calendar (it stays in the
            // conversation when the lens and its "Lens shows" line go), and a denial from here on is cut.
            if access == .full, !agenda.unverified {
                self.addOns.calendarShownAt = self.now
                let shownAt = RecentContextPolicy.clockFormatter(TimeZone.current).string(from: at)
                self.tools.inject(CalendarSpeech.phoneShowedNote(summary: agenda.summary, lensShown: sent,
                                                                 schedulePinned: self.schedulePinned, at: shownAt))
            }
            let sayAccess = access != .full && !self.addOns.calendarAccessSaid
            if sayAccess { self.addOns.calendarAccessSaid = true }
            let context = CalendarSpeech.Context(quiet: quiet, lensShown: sent, privateToLens: self.experience.privateToLens,
                                                 sayAccess: sayAccess, access: access)
            let line = CalendarSpeech.line(agenda, context: context)
            if let line { self.sayPhoneLine(line, reason: CalendarSpeech.lineReason) }
            self.log.log("calendar_line", data: ["kind": .string(Self.lineKind(agenda, sent: sent, quiet: quiet, access: access)),
                                                 "spoken": .bool(line != nil), "words": .int(line?.split(separator: " ").count ?? 0)])
            self.askCalendarAccessIfNeeded(request, turn: turn)
        }
    }

    /// s1025 quality (C1): every reply's words so far, as they stream: a calendar denial shortly after the phone showed
    /// the calendar is cut before more words (whoever created it: a phone line said in view of the conversation, an
    /// untagged one, or the model's reply to a later turn), once per response. The phone's own calendar line never is.
    /// s1025 r2: nor a reply on a turn whose `schedule` answer said a true limit (`calendarLimitTurn`); "I can't pull it
    /// up" counts only on a turn that asked about the calendar. s1025 r2 fix-up: judged per ended sentence; `final` (the
    /// transcript's done event) judges the last clause too. s1025 r2 re-check: with the lens unavailable, a denial waits
    /// for the sentence after it (or the done event), and a reply that names the lens or a limit anywhere stands.
    /// Next phone build (int-next-4, the w2-cloud-bridge merge's residual 2): never a hands delivery, whose words are the
    /// machine's about its own job ("Your machine couldn't open your calendar."), not Aster's of the phone's calendar.
    func checkCalendarDenial(responseId: String?, spoken: String, final: Bool = false) {
        guard let id = responseId, addOns.calendarShownAt != nil, !addressingBook.wasCut(id), !isHandsDelivery(id) else {
            return
        }
        let scripted = tools.scriptedLine(forResponse: id)
        let phoneLine = scripted?.line.reason == CalendarSpeech.lineReason
        let lensOff = lensHeldByProbe || lensController?.availability != .available
        guard let shownAt = addOns.calendarShownAt,
              CalendarDenial.cuts(spoken: spoken, shownAt: shownAt, now: now, phoneCalendarLine: phoneLine,
                                  limitNoted: addOns.calendarLimitTurn == wearerTurnCount,
                                  calendarTurn: addOns.calendar.decided(turn: wearerTurnCount), final: final,
                                  lensOff: lensOff) else { return }
        toolRouterCancelQuietly(responseId: id)
        log.log("calendar_denial_cut", data: ["acted": .bool(phase == .live && channelOpen), "lens_off": .bool(lensOff),
                                              "origin": .string(scripted?.line.reason ?? "reply"),
                                              "words": .int(spoken.split(separator: " ").count),
                                              "age_s": .double(((now - shownAt) * 10).rounded() / 10)])
    }

    /// A machine delivery or a hands line (HandsReason): its create's reason, or a job delivery carried by a create that
    /// merged it under another reason (its DeliveryBook entry, as HandsOriginGuard reads it).
    private func isHandsDelivery(_ id: String) -> Bool {
        if case .phone(let reason)? = tools.origins.origin(of: id), HandsReason.isHands(reason) { return true }
        return tools.deliveries.byResponse[id]?.contains { $0.kind == .job } ?? false
    }

    static func lineKind(_ a: LensAgenda, sent: Bool, quiet: Bool, access: CalendarAccess) -> String {
        if !sent { return "lens_off" }
        if quiet { return "quiet" }
        if access != .full, a.hero == nil, a.rows.isEmpty { return "access" }
        if a.unverified { return "locked" }
        return a.hero == nil ? "empty" : "shown"
    }

    /// s1025 r2: this turn's `schedule` answer said a true limit (off the record and not shown, beyond the read window,
    /// a locked phone, no calendar, access not allowed): a reply that says so is never cut as a denial.
    func toolRouterScheduleSaidALimit() {
        addOns.calendarLimitTurn = wearerTurnCount
    }

    // MARK: Tool path

    /// The `schedule` tool's frame (MemoryConversation via the router). nil with the switch off (the M5 card).
    func toolRouterPresentAgenda(_ r: CalendarAgendaRequest) async -> CalendarShown? {
        guard experience.flagCalendarVoice else { return nil }
        let turn = wearerTurnCount
        let quiet = quietTarget
        let access = r.input.calendarRead?.access ?? CalendarAccess.current()
        // s1025 r2 re-check 2: the phone's frame still on its way with the lens down is about to fail: never "on the lens".
        let lensAvailable = !lensHeldByProbe && lensController?.availability == .available
        // s1025 r3 (re-check 3, nit): the lens is starting: the phone's frame may still go up (`phonePending`).
        let lensStarting = !lensHeldByProbe && lensController?.availability == .starting
        let step = addOns.calendar.toolStep(turn: turn, signature: r.request.signature, onLens: calendarAgendaOnLens,
                                            lensAvailable: lensAvailable, lensStarting: lensStarting)
        if let skipped = CalendarShown.skipped(step, quiet: quiet, access: access) {
            log.log("calendar_agenda", data: ["trigger": "tool", "sent": false,
                                              "reason": .string(step == .phoneShown ? "phone_shown"
                                                                    : step == .phoneSaid ? "phone_said"
                                                                    : step == .phonePending ? "phone_pending" : "already_up")])
            return skipped
        }
        let started = now
        let agenda = buildAgenda(r.request, input: r.input, at: r.now, noEndDate: r.noEndDateNotice)
        let result = await presentAgendaCard(agenda)
        let sent = result.sent
        addOns.calendar.noteSent(turn: turn, sent)
        logAgenda(agenda, input: r.input, trigger: r.offRecord ? "tool_off_record" : "tool", sent: sent, cancelledReply: false,
                  since: started)
        // s1025 quality (C1): the tool's output tells the model; the denial guard's clock starts as on the voice path.
        if sent, access == .full, !agenda.unverified { addOns.calendarShownAt = now }
        askCalendarAccessIfNeeded(r.request, turn: turn)
        // s1025 r2 fix-up: not shown because the lens is off (the `schedule` output then says so). s1025 r2 re-check 2: or
        // for any reason that means nothing reached the lens (heat, a phone call's screen, hidden, dismissed).
        return CalendarShown.presented(sent: sent, quiet: quiet, access: access, unverified: agenda.unverified,
                                       lensOff: CalendarShown.nothingOnLens(result.reason))
    }

    // MARK: Shared

    func buildAgenda(_ request: CalendarRequest, input: ScheduleToolInput, at: Date, noEndDate: Bool) -> LensAgenda {
        var options = CalendarAgendaBuilder.Options()
        options.uses24Hour = lensController?.validationContext(now: now).uses24HourClock ?? true
        options.noEndDateNotice = noEndDate
        return CalendarAgendaBuilder.build(request, input: input, now: at, options: options)
    }

    /// The frame goes up as an app card (origin provider, Done): its titles stay on the lens and the phone; History and
    /// the model get the title-free summary (Critique M7).
    /// The calendar frame on the lens; the result says why it did not go up (s1025 r2 fix-up: `.lensOff`).
    private func presentAgendaCard(_ agenda: LensAgenda) async -> LensToolResult {
        guard let lc = lensController, !lensHeldByProbe else { return .notSent(.lensOff) }
        let content = LensContent.agenda(agenda)
        let rail = LensRail(voiceState.stateWord ?? .micOff, primary: .done)
        let result = await lc.presentAppCard(content, rail: rail, origin: .provider, visual: .list)
        if result.sent { lastCardLines = CardText.lines(of: content) }
        history?.appendCard(kind: "agenda", summary: agenda.summary, sent: result.sent)
        scheduleContextUpdate()
        return result
    }

    private func logAgenda(_ a: LensAgenda, input: ScheduleToolInput, trigger: String, sent: Bool, cancelledReply: Bool,
                           since: Double) {
        let read = input.calendarRead
        log.log("calendar_agenda", data: [
            "trigger": .string(trigger), "layout": .string(a.layout.rawValue), "items": .int(a.counts.items),
            "calendar": .int(a.counts.calendar), "timetable": .int(a.counts.timetable), "booking": .int(a.counts.booking),
            "all_day": .int(a.counts.allDay), "hero": .string(a.hero?.kind.rawValue ?? "none"),
            "access": .string((read?.access ?? .full).rawValue), "notice": .bool(a.notice != nil), "sent": .bool(sent),
            "cancelled_reply": .bool(cancelledReply), "protected_data": .bool(read?.protectedData ?? true),
            "raw": .int(read?.rawCount ?? -1), "unverified": .bool(a.unverified),
            "ms": .int(Int((now - since) * 1000)),
        ])
    }

    /// Calendar access never asked yet and the app in front: ask now (never from the background). After a grant the
    /// frame goes up once more, if it is still this ask's frame (Critique m22).
    private func askCalendarAccessIfNeeded(_ request: CalendarRequest, turn: Int) {
        guard CalendarAccess.current() == .undetermined, addOns.appIsActive(), let ask = addOns.requestCalendarAccess else { return }
        let gen = generation
        Task { @MainActor [weak self] in
            let granted = await ask()
            guard let self, gen == self.generation else { return }
            self.log.log("calendar_access_asked", data: ["granted": .bool(granted)])
            guard granted, case .agenda(let up)? = self.toolRouterCurrentCard()?.content, up.signature == request.signature,
                  self.addOns.calendar.claimed(turn: turn) != nil else { return }
            let at = Date()
            let started = self.now
            guard let input = self.tools.memoryScheduleInputFor?(at, request.window(now: at, zone: TimeZone.current))
                    ?? self.tools.memoryScheduleInput?(at) else { return }
            let agenda = self.buildAgenda(request, input: input, at: at, noEndDate: false)
            let sent = await self.presentAgendaCard(agenda).sent
            self.logAgenda(agenda, input: input, trigger: "access_granted", sent: sent, cancelledReply: false, since: started)
        }
    }
}
