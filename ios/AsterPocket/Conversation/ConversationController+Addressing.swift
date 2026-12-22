// ConversationController: r2 (s1023, docs/s1023/r2-design.md and its Critique). Owner: r2.
//
// - Item A: the phone's own lines carry their cause. The lens line is said only while the display is still down and
//   once the loss has lasted 3 s; a notice only while it is still the phone's notice. A lens line dropped before it was
//   said does not use up the wear's announcement.
// - Item B: a bare "Aster" gets one ack and, when that is safe, no sentence; after a request that got no answer, the
//   model is asked to answer it (if it asked Aster something) when nothing follows the name (review #2). A turn the
//   model declined is answered after all when it addressed Aster by name (a mention to someone else never counts,
//   review #8/#17), came in a deliberate Talk window or right after a bare "Aster" (also one heard late, review #4),
//   unless it only asks for quiet, also when its words land after the 2 s wait (review #6/#16); quieting and privacy
//   commands still run for a declined turn (a memory act before any decision, never answered after all: review #18;
//   only for words said to Aster: review #19); side talk that talked over an answer leaves that answer recoverable.
// - The ToolRouter delegate seams r2 added: tracked sends, quiet cancels, dropped lines, declines.
// Logs carry ids, counts and booleans, never words. Nothing here is hardware-verified.

import Foundation

extension ConversationController {
    // MARK: Item A: the lens line and notices

    static let lensLossLine = "Lens is off for now; I'll keep talking."

    /// The lens line's cause now (Critique point 10: lost / dismissed hold, starting is pending).
    var lensLineCause: ScriptedLineCause { LensLineCause.state(lensController?.availability ?? .idle) }

    /// "Lens is off for now; I'll keep talking." while the display is still down, once the loss lasted 3 s (MUST-9).
    func sayLensLossLine(reason: String) {
        tools.speak(Self.lensLossLine, reason: reason, stillValid: { [weak self] in self?.lensLineCause ?? .gone },
                    notBefore: tools.now + LensLineCause.minimumLoss)
    }

    /// Critique MUST-9: a lens line that was not said leaves the wear's announcement for the next loss, here and in
    /// LensController's own once-per-wear flag (which `resetWear` re-arms, and nothing else).
    func rearmLensLossLine(why: String) {
        guard lensLossSpoken else { return }
        lensLossSpoken = false
        lensController?.resetWear()
        log.log("lens_line_rearmed", data: ["why": .string(why)])
    }

    /// Point 21: a notice line is said only while it is still the phone's notice (e.g. a resolved "open Meta AI").
    func sayNotice(_ spoken: String, id: String, reason: String) {
        tools.speak(spoken, reason: reason, stillValid: { [weak self] in self?.notice?.id == id ? .holds : .gone })
    }

    // MARK: Item B: a bare "Aster" (Critique MUST-8, points 15, 16)

    /// One ack for the turn (the 1.2 s thinking ack never doubles it), then the model's own reply to the bare name is
    /// cancelled when that is safe. Running work is never cancelled (Patch M2 C2). r2 fix (review #2): with that reply
    /// cut, nothing would answer a request just before the name that got no answer, so the phone may
    /// (`planAnswerBeforeBareName`).
    func answerBareName() {
        let item = currentTurnUtterance?.itemId
        if let item, nameEndsRequest(item) { return }
        addressingBook.noteBareName(item: item, at: now)
        if !ackPlayedThisTurn {
            ackPlayedThisTurn = true
            earcons?.play(.ack)
        }
        if quietBareNameReply(itemId: item), let item { planAnswerBeforeBareName(item) }
    }

    /// Cancels the model's reply to the bare-name item only when it is the wearer's own reply to that very item, is
    /// not a phone line, has made no sound yet, and the wearer hears the ack or sees Listening. Its audio already on the
    /// phone is dropped without a barge-in mark (the ack still plays); the phone's own creates wait briefly for the
    /// request that usually follows. Returns true when it cancelled.
    @discardableResult
    func quietBareNameReply(itemId: String?) -> Bool {
        guard let rid = currentResponseId, responseActive, phase == .live, channelOpen else {
            log.log("bare_name_quiet", data: ["cancelled": false, "why": "no_reply"])
            return false
        }
        let sounds = EarconPolicy.shouldPlay(.ack, sounds: experience.sounds, offConfirmed: experience.soundsOffConfirmed)
        let ack = AddressingRules.ackWillPlay(soundsAllowAck: sounds, bargeInInForce: Self.earconBargeInInForce())
        let listening = lensController?.availability == .available && !lensHeldByProbe && gate.isOpen
        let forItem = itemId != nil && itemId == currentInputItemId && addressingBook.item(ofResponse: rid) == itemId
        let wearer = tools.origins.origin(of: rid) == .wearerVoice
        let tagged = tools.scriptedLine(forResponse: rid) != nil
        let started = responseHadAudio || responseHadText
        let cancel = AddressingRules.cancelsBareNameReply(responseIsForTheItem: forItem, wearerVoice: wearer, tagged: tagged,
                                                          outputStarted: started, ackWillPlay: ack,
                                                          lensShowsListening: listening)
        log.log("bare_name_quiet", data: ["cancelled": .bool(cancel), "for_item": .bool(forItem), "wearer": .bool(wearer),
                                          "phone_line": .bool(tagged), "output_started": .bool(started), "ack": .bool(ack),
                                          "listening": .bool(listening)])
        guard cancel else { return false }
        addressingBook.noteCut(rid)   // S1024 merge: words that still arrive are not Aster's (History, RECENT CONVERSATION)
        realtime.cancelQuietly(responseId: rid)
        thinkingWithdrawn = true
        ackPlayedThisTurn = true
        tools.holdPhoneCreatesAfterBareName()
        refreshVoiceState()
        return true
    }

    /// r2 review: the model declined a bare "Aster" and its transcript landed after the decline (the transcript lands
    /// about 0.5 s after response.created, a decline often sooner). The wearer still gets the one ack while it is their
    /// turn, and the request that usually follows is protected as after any bare name (`afterBareName`, the hold).
    /// There is no reply to cancel.
    func answerDeclinedBareName(itemId: String) {
        addressingBook.noteBareName(item: itemId, at: now)
        let current = itemId == currentInputItemId
        log.log("side_talk_command", data: ["command": "attention", "current": .bool(current)])
        guard current else {
            // A newer turn started: a late ack would answer that one. r2 fix (review #4): its decline may be answered now.
            recheckDeclineAfterBareName()
            return
        }
        if !ackPlayedThisTurn {
            ackPlayedThisTurn = true
            earcons?.play(.ack)
        }
        tools.holdPhoneCreatesAfterBareName()
        planAnswerBeforeBareName(itemId)   // r2 fix (review #2): the model declined the name, so it answers nothing either
    }

    /// r2 fix (review #4): a bare "Aster" whose turn is no longer the current one (its words landed after the next turn
    /// started: that turn's speech cut its reply before a sound) still counts for `afterBareName`, with its own start.
    /// No ack and no hold: a newer turn is under way. A decline of that turn already decided without it is decided once
    /// more (the rarer order, where the name's words land last).
    func noteBareNameHeardLate(itemId: String) {
        addressingBook.noteBareName(item: itemId, at: now)
        log.log("bare_name_late", data: ["item": .string(itemId)])
        recheckDeclineAfterBareName()
    }

    /// r2 fix (review #4): the current turn's decline was decided before the bare name ahead of it was heard.
    private func recheckDeclineAfterBareName() {
        guard let item = currentInputItemId, sideTalkItemIds.contains(item), addressingBook.isDecided(item),
              !addressingBook.wasOverridden(item), addressingBook.afterBareName(item) else { return }
        recheckDecline(item: item, transcript: addressingBook.transcript(item), trigger: "bare_name")
    }

    /// S1034 (27 Oct finding 6, 13:19:26): the request, then the wearer's own "Aster" a moment later, inside a VAD split
    /// gap (`AddressingRules.nameEndsRequestGap`): the name's speech cut the request's reply before a sound, and the
    /// server's reply to the name sees both items. The name is the end of that request, not a call for attention: that
    /// reply is kept (no bare-name cancel, no ack, no hold) and no rescue waits (`bareNameRescueWait`). Only when that
    /// reply is the wearer's own, live, for the name's item and silent so far, the request's words are in and may be for
    /// Aster (`mayAnswerBeforeBareName`), and never in strict mode (the name only, as the rescue). The request counts as
    /// answered by that reply only once it makes a sound, text or a call (`settleNameEndsRequest`). Logged
    /// `bare_name_ends_request {item, gap_ms}`.
    func nameEndsRequest(_ name: String) -> Bool {
        guard !addressing.strict, let nameTurn = addressingBook.turn(name),
              AddressingRules.nameEndsRequest(splitGap: nameTurn.splitGap),
              let request = addressingBook.turn(before: name), addressingBook.wasCutBeforeOutput(request.item),
              requestGotNoAnswer(request.item),
              let words = addressingBook.transcript(request.item), AddressingRules.mayAnswerBeforeBareName(words),
              let rid = currentResponseId, responseActive, phase == .live, channelOpen,
              addressingBook.item(ofResponse: rid) == name, tools.origins.origin(of: rid) == .wearerVoice,
              tools.scriptedLine(forResponse: rid) == nil, !responseHadAudio, !responseHadText else { return false }
        addressingBook.nameEnding = .init(request: request.item, name: name, response: rid)
        // S1034 fix-up: still a bare name for the turn after it (`afterBareName`): an unnamed follow-up the model declines
        // is answered after all, as after any bare "Aster". No ack, cancel, hold or rescue here.
        addressingBook.noteBareName(item: name, at: now)
        // S1034 fix-up: the request's line reaches History once that reply starts (never the bare name), as the rescue's
        // answer has it (`answerAfterAll`). A reply that declines drops it; the rescue then sets it again.
        if addressedUtterances.last?.text != words {
            pendingWearerLine = words
            pendingWearerLineAt = request.startedAt
        }
        log.log("bare_name_ends_request", data: ["item": .string(request.item), "response_id": .string(rid),
                                                 "gap_ms": .int(Int(((nameTurn.splitGap ?? 0) * 1000).rounded()))])
        return true
    }

    /// S1034 fix-up: response.done of the kept reply to a name that ended a request. A reply that made a sound, text or a
    /// call answered that request: never rescued or answered after all again. One that ended with none of them (a
    /// wait_for_user decline, or cut before a sound) answered nothing, so the request goes to the old rescue
    /// (`planAnswerBeforeBareName`). Logged `bare_name_ends_request_unanswered {item}`.
    /// S1035: a reply the wearer's own Stop cancelled (a pinch, the band, the phone's or the Lock Screen's Stop since the
    /// name started: `wearerStoppedAt`) is never rescued: they asked for nothing more, so the request counts as settled.
    /// Logged `bare_name_ends_request_cancelled {item}`. Any other cancel (the phone's quiet cut when the output flips to
    /// its receiver, a phone claim) still goes to the rescue, as before; a newer turn's cut is skipped as `newer_turn`.
    func settleNameEndsRequest(responseId: String?, status: String?, answered: Bool) {
        guard let ending = addressingBook.nameEnding, ending.response == responseId else { return }
        addressingBook.nameEnding = nil
        if answered {
            addressingBook.noteOverridden(ending.request)
            return
        }
        if status == "cancelled", let stoppedAt = addOns.wearerStoppedAt,
           stoppedAt >= (addressingBook.turn(ending.name)?.startedAt ?? .infinity) {
            addressingBook.noteOverridden(ending.request)
            log.log("bare_name_ends_request_cancelled", data: ["item": .string(ending.request)])
            return
        }
        log.log("bare_name_ends_request_unanswered", data: ["item": .string(ending.request)])
        planAnswerBeforeBareName(ending.name)
    }

    // MARK: Item B: "Aster?" after a request that got no answer (r2 fix, review #2)

    /// "Aster?" a few seconds after a request the model declined, or whose reply the name's own speech cut before a
    /// sound, usually means the request was for Aster: the reply to the name is cut (or was declined), so nothing else
    /// answers it. The request that usually follows a bare name gets `bareNameRescueWait` to start (then it is the one
    /// answered, as usual); otherwise the model is asked then to answer the request before the name if it asked Aster
    /// something (`answerBeforeBareName`). Never in strict mode (the name only), never for a request answered since;
    /// logged `bare_name_rescue {item, phase: wait}`.
    private func planAnswerBeforeBareName(_ name: String) {
        guard !addressing.strict, let request = addressingBook.turn(before: name),
              let nameTurn = addressingBook.turn(name),
              nameTurn.startedAt - request.startedAt <= AddressingRules.missedRequestWindow,
              requestGotNoAnswer(request.item) else { return }
        log.log("bare_name_rescue", data: ["item": .string(request.item), "phase": "wait",
                                           "wait_s": .double(AddressingRules.bareNameRescueWait)])
        let gen = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(AddressingRules.bareNameRescueWait * 1_000_000_000))
            guard let self, gen == self.generation else { return }
            self.answerBeforeBareName(request: request.item, name: name, nameStartedAt: nameTurn.startedAt)
        }
    }

    /// A wearer turn the model declined without a word, or whose reply was cut before any sound, text or call, and that
    /// was not answered after all since.
    private func requestGotNoAnswer(_ item: String) -> Bool {
        guard !answeredItemIds.contains(item), !addressingBook.wasOverridden(item) else { return false }
        let declined = sideTalkItemIds.contains(item) && !addressingBook.spokeBeforeDecline(item)
        return declined || addressingBook.wasCutBeforeOutput(item)
    }

    /// The wait after the name ran out: the request before it goes to the model now, once, with a note to answer it only
    /// if it asked Aster something (`bareNameRescueNote`), unless the wearer's next turn started, the name or the request
    /// got an answer meanwhile, or its words cannot be for Aster (`mayAnswerBeforeBareName`). Logs `side_talk_override
    /// {why: followed_by_bare_name}`, or `bare_name_rescue {phase: skipped, skipped}`.
    /// S1035: the wearer's Stop (a pinch, the band, the phone's or the Lock Screen's Stop: `wearerStop`) since the name
    /// started cancels it (`skipped: stopped`): they asked for nothing more.
    private func answerBeforeBareName(request: String, name: String, nameStartedAt: Double) {
        let words = addressingBook.transcript(request)
        let skipped: String? = {
            if currentInputItemId != name || wearerSpeaking { return "newer_turn" }
            if let stoppedAt = addOns.wearerStoppedAt, stoppedAt >= nameStartedAt { return "stopped" }
            if answeredItemIds.contains(name) || !requestGotNoAnswer(request) { return "answered" }
            guard let words, AddressingRules.mayAnswerBeforeBareName(words) else { return "not_a_request" }
            return phase == .live && channelOpen && gate.isOpen ? nil : "not_live"
        }()
        guard skipped == nil, let words else {
            log.log("bare_name_rescue", data: ["item": .string(request), "phase": "skipped",
                                               "skipped": .string(skipped ?? "not_a_request")])
            return
        }
        tools.releaseBareNameHold()   // the hold waited for a request after the name; none came
        // The name's own turn ends with the model's verdict on the note (an answer, or wait_for_user): it is never decided
        // again with the earlier words, so a decline of this create is never answered a second time.
        _ = addressingBook.decide(name)
        // r2 follow-up (bare-name skeptic, review #2): the answer runs in the name's turn, so that turn is not side talk
        // either (a model that declined the bare name marked it): LookGuard reads the turn's own item (rule 4) and would
        // refuse a look the request needs ("can you read this sign?"). A decline of the note marks it again at its
        // response.done.
        sideTalkItemIds.removeAll { $0 == name }
        answerAfterAll(item: request, why: .followedByBareName, transcript: words, turn: name,
                       note: AddressingRules.bareNameRescueNote)
    }

    /// The mixer's barge-in mark is still in force, so AudioCuePlayer would drop the ack (§7; 10 s at most).
    static func earconBargeInInForce(now: UInt64 = ProbeClock.monoNs(), holdSeconds: Double = 10) -> Bool {
        let mark = EarconMixer.shared.lastBargeInNs
        return mark > 0 && now < mark &+ UInt64(holdSeconds * 1_000_000_000)
    }

    // MARK: Item B: declined turns (Critique MUST-7, points 14, 17, 18)

    /// speech_started: the facts the decline decisions need, taken at the turn's own start. S1034: `splitGapMs`, the
    /// VAD split gap this start reported (`VADSplitDetector`), if any.
    func noteAddressingTurn(itemId: String?, at t: Double, audible: Bool, splitGapMs: Int? = nil) {
        guard let itemId else { return }
        let barged = responseActive || audible
        let kind = BargeKind.classify(playoutAudible: audible, responseActive: responseActive, responseHadAudio: responseHadAudio,
                                      responseIsPhone: !Self.isWearerOrigin(tools.origins.origin(of: currentResponseId)))
        let talkedOver = barged && kind == .talkOver
        addressingBook.turnStarted(AddressingTurnBook.Turn(
            item: itemId, startedAt: t, inTalkWindow: addressing.inTalkWindow(now: t),
            inFollowUp: addressing.inFollowUpWindow(now: t), talkedOver: talkedOver,
            cutReply: talkedOver && !replyText.isEmpty ? replyText : nil,
            splitGap: splitGapMs.map { Double($0) / 1000 }))
    }

    /// ToolRouter: the model declined the current turn (its only call was wait_for_user, now answered). Decided at
    /// once when the transcript is in, else when it lands (`handleDeclinedTranscript`) or after a short wait without it.
    /// r2 fix (review #6): "in" also when it landed between the decline's response.done and this report (the router's
    /// batch runs on a later main-actor turn; a side-talk transcript never becomes the turn's utterance; the book has it).
    func toolRouterTurnDeclined() {
        guard let item = currentInputItemId, sideTalkItemIds.last == item else { return }
        let utterance = currentTurnUtterance.flatMap { $0.itemId == item ? $0.text : nil }
        if let words = utterance ?? addressingBook.transcript(item) {
            decideDecline(item: item, transcript: words, late: false)
            return
        }
        addressingBook.awaitTranscript(item)
        let gen = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(AddressingRules.declineTranscriptWait * 1_000_000_000))
            guard let self, self.addressingBook.isPending(item) else { return }
            guard gen == self.generation else {
                self.dropDeclineOfAGoneCall(item)
                return
            }
            self.decideDecline(item: item, transcript: nil, late: true)
        }
    }

    /// Next phone build (early crash hunt, addressing-1): the call the decline came on was replaced inside its 2 s wait
    /// (offline, a reconnect's or a close-then-open rotation's new call, a forget's fresh call, the end). Its words never
    /// arrive on another call, and the wait used to leave the item pending: the next renewal swap, minutes later and maybe
    /// in another conversation, decided it then, bringing back the answer it had talked over (a cut-reply note or card)
    /// or asking "Sorry, say that again?" of a wearer who had said nothing since. Decided now: the decline stands, with
    /// nothing more. Logged `side_talk_decline_dropped {item, why: call_gone}`.
    private func dropDeclineOfAGoneCall(_ item: String) {
        guard addressingBook.decide(item) else { return }
        log.log("side_talk_decline_dropped", data: ["item": .string(item), "why": "call_gone"])
    }

    /// A late transcript of a declined item: the decline is decided now (or once more, when the 2 s wait decided it
    /// without these words: r2 fix, review #6, #16); then what only makes Aster quieter or more private still runs
    /// (point 14: stop, pause, go quiet, stop recording, off the record, forget everything).
    func handleDeclinedTranscript(_ text: String, itemId: String) {
        // Wave 2 capture C10 (critique B5; schedule.json's +Addressing row): the capture first. A declined capture phrase r2
        // would answer after all is the capture's (the item un-declined, the capture run, no override create); a short
        // reply to the capture card never adds here (cancel may).
        captureDeclinedTranscript(text, itemId: itemId)
        // r2 fix (review #18): a memory act runs first. A decision that answered it after all returned before it, so a
        // declined "Aster, off the record." got "Okay" and stayed on the record; no decision answers one now (the act is
        // the phone's, as a voice command: `declineVerdict`).
        // r2 fix (review #19): and only for words said to Aster (`memoryActAddressed`), never because the turn was
        // declined: a colleague's declined "This is off the record." took the whole conversation off the record, one-way.
        // A declined "forget everything" only asks for confirmation on the phone: it still runs, as before.
        if gate.isOpen, memoryOnVault, AddressingRules.isMemoryAct(text) {
            let addressed = memoryActAddressed(text, item: itemId)
            let ran = handleMemoryVoiceAct(text, addressed: addressed || MemoryVoiceAct.isForgetEverything(text))
            log.log(ran ? "side_talk_command" : "side_talk_command_ignored",
                    data: ["command": "memory_act", "addressed": .bool(addressed)])
        }
        if decideDeclineOnWords(item: itemId, transcript: text) { return }
        guard gate.isOpen else { return }
        let parsed = VoiceCommandParser.parse(text)   // nil for a memory act
        if parsed == .attention {
            answerDeclinedBareName(itemId: itemId)
            return
        }
        guard let command = parsed, AddressingRules.quietingCommands.contains(command) else { return }
        log.log("side_talk_command", data: ["command": .string(command.rawValue)])
        if command == .goQuiet {
            // The turn was not addressed: this session only, never the saved setting (as for unaddressed "stay quiet").
            setQuiet(true, source: .voice, persist: false)
        } else {
            // Wave 2 capture C10's fix-up: words the model declined (the capture's stop rule keeps its card for them).
            perform(voiceCommand: command, words: text, sideTalk: true)
        }
    }

    /// r2 fix (review #18, #19): `item`'s words were said to Aster, for the phone's memory acts: the name, an answer, or
    /// the turn's own facts at its start (`AddressingRules.memoryActAddressed`), never the model's decline. `item` nil:
    /// typed text, the name only.
    func memoryActAddressed(_ text: String, item: String?) -> Bool {
        let facts = addressingBook.turn(item)
        return AddressingRules.memoryActAddressed(
            transcript: text, answered: item.map(answeredItemIds.contains) ?? false,
            inFollowUp: facts?.inFollowUp ?? false, inTalkWindow: facts?.inTalkWindow ?? false,
            afterBareName: item.map { addressingBook.afterBareName($0) } ?? false, strict: addressing.strict)
    }

    /// Once per item: a declined turn that addressed Aster by name (and is not a phone command), started in a deliberate
    /// Talk window or right after a bare "Aster" is answered after all (one framed note, one plain create with the
    /// session's instructions and tools); never without request words, and in strict mode only when named (r2 review).
    /// r2 fix (review #8, #17): never for a mention of Aster to someone else, nor for a request for quiet or to wait.
    /// Otherwise the decline stands; one that talked over an answer keeps it recoverable. r2 fix (review #6, #16): a
    /// decline decided without words is decided once more when they land (`recheckDecline`).
    /// Logs `side_talk_declined` (counts and booleans) for the scorecard. Returns true when it overrode the decline.
    /// `atRenewal`: decided by a renewal swap (`settleDeclinesForRenewal`), logged as `renewal: true`.
    @discardableResult
    func decideDecline(item: String, transcript: String?, late: Bool, atRenewal: Bool = false) -> Bool {
        guard addressingBook.decide(item) else { return false }
        // r2 fix (review #6, #16): decided without words (the 2 s wait): words that land later decide it once more. A
        // renewal swap's decision is final (the old call's late transcript never arrives).
        if transcript == nil, !atRenewal { addressingBook.noteDecidedWithoutWords(item) }
        let verdict = declineVerdict(item: item, transcript: transcript)
        var data = verdict.data
        data["late"] = .bool(late)
        if atRenewal { data["renewal"] = true }
        log.log("side_talk_declined", data: data)
        if !verdict.override, turnSpeechItemId == item {
            // r2 fix (review #9): the decline stands, so no reply is owed to this turn. Its reply wait (set at its end of
            // speech) used to run on to the 20 s turn timeout: declined side talk every 10-25 s never left a free floor, the
            // renewal swap was forced, and the new call was told to answer "the last request". A newer turn's wait is kept.
            awaitingReplySince = nil
        }
        if verdict.override, let why = verdict.why {
            answerAfterAll(item: item, why: why, transcript: transcript)
            return true
        }
        if let facts = addressingBook.turn(item), facts.talkedOver, let cut = facts.cutReply { keepCutReply(cut) }
        return false
    }

    /// The words of a declined item landed: its decline is decided now, or once more when the 2 s wait decided it without
    /// them (r2 fix, review #6, #16). True when the turn is answered after all.
    private func decideDeclineOnWords(item: String, transcript: String) -> Bool {
        if addressingBook.isPending(item) { return decideDecline(item: item, transcript: transcript, late: true) }
        guard addressingBook.decideAgainWithWords(item) else { return false }
        return recheckDecline(item: item, transcript: transcript, trigger: "transcript")
    }

    /// r2 fix (review #6, #16): a decline already decided meets new evidence (its words landed after the 2 s wait decided
    /// it without them). It may still be answered after all, once, under the first decision's guards (still the current
    /// turn, no reply spoken, live) and only while the turn is fresh (`lateOverrideCap` after its end of speech). The
    /// first decision's log, reply wait and cut-reply note stand. Logs `side_talk_recheck` (counts and booleans, never
    /// words). True when it answered. A memory act ("off the record", "forget everything") is the phone's, like a voice
    /// command: never answered after all here, so it still runs (`handleDeclinedTranscript`).
    @discardableResult
    private func recheckDecline(item: String, transcript: String?, trigger: String) -> Bool {
        let ended = turnSpeechItemId == item ? turnSpeechEndedAt : nil
        let age = (ended ?? addressingBook.turn(item)?.startedAt).map { now - $0 }
        let verdict = declineVerdict(item: item, transcript: transcript,
                                     stale: age.map { $0 > AddressingRules.lateOverrideCap } ?? false)
        var data = verdict.data
        data["trigger"] = .string(trigger)
        data["age_s"] = age.map { .double(($0 * 10).rounded() / 10) } ?? .null
        log.log("side_talk_recheck", data: data)
        guard verdict.override, let why = verdict.why else { return false }
        answerAfterAll(item: item, why: why, transcript: transcript, recheck: trigger)
        return true
    }

    /// Why a declined turn would be answered after all, whether that may happen now (still the current turn, no reply
    /// spoken, fresh, live, not answered after all already) and the decision's log fields (counts and booleans).
    /// A memory act ("off the record", "forget everything") is an act the phone runs itself, like a voice command: never
    /// answered after all, by the first decision too (r2 fix, review #18; a decision made once more: review #6, #16, #4).
    private func declineVerdict(item: String, transcript: String?, stale: Bool = false)
        -> (why: AddressingRules.OverrideWhy?, override: Bool, data: [String: JSONValue]) {
        let facts = addressingBook.turn(item)
        // Wave 2 capture C10 (critique B5): a capture the phone took for this item, or a short reply to the capture card, is
        // the phone's command too.
        let command = transcript.map { VoiceCommandParser.parse($0) != nil || AddressingRules.isMemoryAct($0)
            || captureDeclineIsPhoneCommand(item: item, transcript: $0) } ?? false
        let afterName = addressingBook.afterBareName(item)
        let why = AddressingRules.declineOverride(transcript: transcript, isPhoneCommand: command,
                                                  inTalkWindow: facts?.inTalkWindow ?? false, afterBareName: afterName,
                                                  strict: addressing.strict)
        let newer = currentInputItemId != item
        // The model replied and then waited: the wearer already heard (or saw) an answer; never a second one.
        let spoke = addressingBook.spokeBeforeDecline(item)
        let live = phase == .live && channelOpen
        let override = why != nil && !newer && !spoke && !stale && live && !addressingBook.wasOverridden(item)
        let skipped: JSONValue = why == nil || override ? .null
            : .string(spoke ? "spoke" : newer ? "newer_turn" : stale ? "stale" : !live ? "not_live" : "answered")
        let data: [String: JSONValue] = [
            "item": .string(item), "words": AddressingRules.wordCount(transcript).map { .int($0) } ?? .null,
            "named": transcript.map { .bool(AddressingPolicy.containsName($0)) } ?? .null, "command": .bool(command),
            // r2 fix (review #8, #17): the name used as an address (not a mention); a request for quiet or to wait.
            "vocative": transcript.map { .bool(AddressingRules.addressesByName($0)) } ?? .null,
            "asks_quiet": transcript.map { .bool(AddressingRules.asksForQuiet($0)) } ?? .null,
            "in_follow_up": .bool(facts?.inFollowUp ?? false), "in_talk_window": .bool(facts?.inTalkWindow ?? false),
            "after_bare_name": .bool(afterName), "after_barge": .bool(facts?.talkedOver ?? false),
            "spoke": .bool(spoke), "override": why.map { .string($0.rawValue) } ?? .null, "skipped": skipped,
        ]
        return (why, override, data)
    }

    /// It was for Aster after all: no longer side talk (the phone's own verdict, as the follow-up window or the name
    /// would be: LookGuard accepts the turn); its line reaches History once the answer starts. One framed note and one
    /// plain create with the session's instructions and tools, never a second time for the item. `recheck`: what decided
    /// it once more (logged). `turn`: the turn the words are answered in (the bare name's, for the request before it).
    private func answerAfterAll(item: String, why: AddressingRules.OverrideWhy, transcript: String?,
                                recheck: String? = nil, turn: String? = nil,
                                note: String = AddressingRules.overrideNote) {
        addressingBook.noteOverridden(item)
        sideTalkItemIds.removeAll { $0 == item }
        turnAddressedByPolicy = true
        if let transcript {
            currentTurnUtterance = (transcript, now, turn ?? item)
            // Already kept when the turn looked addressed as its transcript landed (the follow-up window).
            if addressedUtterances.last?.text != transcript {
                pendingWearerLine = transcript
                pendingWearerLineAt = addressingBook.turn(item)?.startedAt ?? now
            }
        }
        tools.inject(note)
        tools.respond(reason: AddressingRules.overrideReason)
        var data: [String: JSONValue] = ["item": .string(item), "why": .string(why.rawValue)]
        if let recheck { data["recheck"] = .string(recheck) }
        log.log("side_talk_override", data: data)
    }

    /// r2 fix (review #9): a renewal swap decides the declines still being decided, with what is known now. The old call's
    /// late transcript can never arrive once its events stop, and the 2 s wait (and the router's own decline report) die
    /// with that call. Without words the decline stands, as the wait would decide; a transcript already in may still be
    /// answered after all (the hand-over then carries the words, and the new call answers them once).
    /// r2 follow-up (renewal skeptic): true when the current turn's decline stood only for want of its words although the
    /// turn began in a deliberate Talk window or right after a bare "Aster": with request words it would have been answered
    /// after all (`declineOverride`), so the new call asks the wearer to say it again.
    @discardableResult
    func settleDeclinesForRenewal() -> Bool {
        var askAgain = false
        for item in addressingBook.pending {
            let answered = decideDecline(item: item, transcript: nil, late: true, atRenewal: true)
            if !answered, item == currentInputItemId, declineAnsweredWithWords(item) { askAgain = true }
        }
        // Declined by the model, but not reported by the router yet (its batch had not finished).
        guard let item = currentInputItemId, sideTalkItemIds.last == item, !addressingBook.isDecided(item) else {
            return askAgain
        }
        let transcript = currentTurnUtterance.flatMap { $0.itemId == item ? $0.text : nil }
        let answered = decideDecline(item: item, transcript: transcript, late: transcript == nil, atRenewal: true)
        return askAgain || (!answered && transcript == nil && declineAnsweredWithWords(item))
    }

    /// r2 follow-up (renewal skeptic): a decline of `item` decided without its words would have been answered after all
    /// with request words: the turn began in a deliberate Talk window or right after a bare "Aster" (never in strict mode,
    /// where only the name counts), and the model did not speak before declining.
    private func declineAnsweredWithWords(_ item: String) -> Bool {
        guard !addressing.strict, !addressingBook.spokeBeforeDecline(item) else { return false }
        return addressingBook.turn(item)?.inTalkWindow == true || addressingBook.afterBareName(item)
    }

    /// Point 18: side talk that talked over an answer was declined. The answer is not lost: its remainder card where the
    /// lens may show the reply's own words, else one framed note so "go on" works.
    /// int-next-4 fix-up (the turn-taking check's nit, probe A2): the note goes only with a live channel (decided by the
    /// 2 s wait while the call reconnects, it is skipped), and its log says whether it went (`sent`), as the card's does.
    private func keepCutReply(_ cut: String) {
        if lensAcceptsFallbackCard, SpeechToLens.allows(.remainder, settings: experience),
           let content = IncompleteReply.card(replyText: cut) {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let result = await self.presentSpeechAppCard(content, primary: .done, secondary: nil)
                self.log.log("side_talk_cut_reply", data: ["card": true, "sent": .bool(result.sent)])
            }
            return
        }
        let sent = phase == .live && channelOpen   // toolRouterSend's own guard: without it the note is skipped
        tools.inject(AddressingRules.cutReplyNote)
        log.log("side_talk_cut_reply", data: ["card": false, "sent": .bool(sent)])
    }

    // MARK: Item B: the addressing block without base instructions (point 19)

    /// An older server gives no base instructions: the phone's addressing block goes once per call (and again when the
    /// mode changes) as its own system item, not with every context change. `newCall`: the call's first context send.
    func sendAddressingItemOncePerCall(newCall: Bool) {
        let key = "\(experience.strictMode)"
        guard newCall || addressingBook.addressingItemKey != key else { return }
        do {
            try realtime.sendEvent(.systemText(AddressingRules.block(strict: experience.strictMode, precedence: true)))
            addressingBook.addressingItemKey = key
            log.log("conv_addressing_item", data: ["strict": .bool(experience.strictMode)])
        } catch {
            log.log("rt_send_error", data: ["type": "conversation.item.create", "error": .string(String(describing: error))])
        }
    }

    // MARK: ToolRouterDelegate seams (r2)

    /// `toolRouterSend`, returning the event id (a server error names it); nil when nothing was sent.
    func toolRouterSendTracked(_ event: RealtimeClientEvent) -> String? {
        guard phase == .live, channelOpen else {
            log.log("rt_send_skipped", data: ["type": .string(event.type), "reason": "no_channel"])
            return nil
        }
        // Responsive round (fast-reply): an owed context goes right before a create that reads the session's instructions.
        if case .responseCreate(instructions: nil) = event { flushContext(.create) }
        // MG2 on every event the router sends.
        let event = tools.redactSealed(event)
        do { return try realtime.sendEventReturningId(event) } catch {
            log.log("rt_send_error", data: ["type": .string(event.type), "error": .string(String(describing: error))])
            return nil
        }
    }

    /// A lens line dropped before it was said re-arms the wear's announcement (MUST-9); a newer lens line does not, and
    /// neither does the queued copy of a line whose late response is saying it now (`created_late`, r2 review).
    /// Quality 25 Oct r3 follow-up (the fallback check's should-fix 0): a mic-loss line dropped before it was said (both
    /// context-free shapes refused, stale, stopped) leaves no response whose end gives the wearer's own audio back, as
    /// `micLost` and `micSilent` wait for: it is asked for now, under the release's own rules. Not for a newer copy or a
    /// late response saying it, nor for an ending notice (its response ends the session's audio).
    func toolRouterScriptedLineDropped(reason: String, why: String) {
        guard why != ScriptedLineQueue.Drop.superseded.rawValue,
              why != ScriptedLineQueue.Drop.createdLate.rawValue else { return }
        if ScriptedLinePolicy.family(reason: reason) == "lens" { rearmLensLossLine(why: why) }
        if ScriptedLinePolicy.prefix(reason) == "mic_lost", why != ScriptedLineQueue.Drop.ending.rawValue {
            releaseAudioForWearer(reason: "mic_line_dropped")
        }
    }

    /// The guard's cancel: the response is named and its audio already on the phone dropped, without a barge-in mark.
    func toolRouterCancelQuietly(responseId: String) {
        guard phase == .live, channelOpen else { return }
        addressingBook.noteCut(responseId)   // S1024 merge: its words are not Aster's (History, RECENT CONVERSATION)
        realtime.cancelQuietly(responseId: responseId)
    }

    /// r2 follow-up (review #0's skeptic): the guard's cut of a response as it is created (a dropped line's late response,
    /// a line whose cause went, a second copy of a line). It has played nothing, but the reply before it may still be
    /// playing: the server creates it once that reply has finished generating, usually seconds before its audio ends
    /// (device logs: response.done 2.3 s after response.created, output_audio_buffer.stopped 8.7 s later). So while Aster
    /// is audible (the speaking hold included) or the server's buffer is still open, only that response is cancelled, by
    /// id: it stops before its first audio (0.5-0.6 s after response.created on the device logs), and the audio the wearer
    /// hears is neither cleared nor flushed. Otherwise the quiet cancel also clears what may already be buffered for it.
    /// True when the output buffer was cleared.
    func toolRouterCancelAtCreation(responseId: String) -> Bool {
        guard phase == .live, channelOpen else { return false }
        addressingBook.noteCut(responseId)   // S1024 merge: its words are not Aster's (History, RECENT CONVERSATION)
        if asterSpeaking || realtime.playoutActive || speakingHold.serverBufferOpen {
            realtime.cancelResponse(responseId: responseId)
            return false
        }
        realtime.cancelQuietly(responseId: responseId)
        return true
    }

    // MARK: S1024 merge with S1023's history

    /// A response the router sent as a phone line (r2 notes point 17: by origin, whatever words were said), by the
    /// router's own attribution: the line's own tag, or the line's create it took by position until a stale rejection
    /// showed it was another reply (`noteStaleScriptedRejection`). The origin book's label is positional and r2 leaves it
    /// on such a reply (a safe default for looks), so it never overrides the router: it decides only for a response the
    /// A4 collision cut at its creation, which was never heard (a tagged line cut there is owed again, so it is not in
    /// the router's book; its label came from its own tag).
    func isPhoneLineResponse(_ id: String?) -> Bool {
        if tools.scriptedLine(forResponse: id) != nil { return true }
        guard tools.cancelledAtCreation(responseId: id), case .phone(let reason)? = tools.origins.origin(of: id) else {
            return false
        }
        return ScriptedResponse.isScripted(reason: reason)
    }
}
