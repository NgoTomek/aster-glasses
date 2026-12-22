// ConversationController: s1025 r2 (25 Oct glasses test, boot 89ce5b9e). Owner: r2.
//
// - Item 4, glasses only: once the glasses' audio drops, nothing Aster says plays on the phone's own receiver or
//   speaker. 11:58:34.9: the glasses' HFP dropped 0.36 s after the lens line's create went out; its response was created
//   on the new route at 11:58:35.0 and played 8 s on the receiver. Now, while the output is the phone's: Aster's speech
//   is muted on the speech-path device, a reply or phone line on its way is cut quietly (and one created meanwhile is
//   cut before a word), and owed creates and results wait (held, as during a call). The glasses' audio back lifts it.
//   Logged `speech_output {phone_speaker, reason, cut}`. Next phone build (early crash hunt, session-audio-2): a result
//   whose reply is cut that way before a sound is owed again and given once the glasses' audio is back, never noted as
//   spoken over.
// - Item 7, the glasses did not come back (11:59:08, never back): after `GlassesGoneWatch.noticeAfter` with the link
//   down in a live conversation, the phone says so once per disconnect, a notice and a Live Activity line, never a
//   spoken line. Logged `glasses_gone {phase: noticed | back, down_s}`.
// - s1025 r3 (T2): only when the glasses are really gone: the link down AND the glasses' own audio gone (read from the
//   live route at every route change and at most once a second on the tick while the link is down), the wait counted
//   from the later edge; never when the don read doffed at the drop, never while the wearer's own pause holds. Logged
//   `glasses_gone {phase: skipped, why: audio_up | doffed | paused, down_s}`, once per disconnect.
// Logs carry ids, counts and booleans, never words. Nothing here is hardware-verified.

import Foundation

extension ConversationController {
    // MARK: Item 4: never the phone's speaker

    /// Every audio route change (AppModel forwards AudioRoute's events).
    func noteSpeechOutput(_ snapshot: RouteSnapshot, reason: String) {
        guard phase == .live || phase == .offline || isConnectingOrReconnecting else { return }
        applySpeechOutput(phone: GlassesOnlyRoute.phoneSpeaker(outputTypes: snapshot.outputs.map(\.portType)), reason: reason)
    }

    /// The speaker rule for `phone` (the output is the phone's own receiver or speaker), on its edges only.
    private func applySpeechOutput(phone: Bool, reason: String) {
        guard phone != addOns.phoneSpeakerRoute else { return }
        addOns.phoneSpeakerRoute = phone
        addOns.phoneSpeakerCheckedAt = phone ? now : nil
        realtime.setRemotePlayoutMuted(phone)
        var cut: String?
        if phone, phase == .live, channelOpen {
            if responseActive, let rid = currentResponseId {
                // Next phone build (early crash hunt, session-audio-2): nothing of it was heard yet, so a result it carries
                // is owed again, given once the glasses' audio is back (ToolRouter.noteCutForPhoneSpeaker).
                if !responseHadAudio { tools.noteCutForPhoneSpeaker(responseId: rid) }
                toolRouterCancelQuietly(responseId: rid)
                cut = "response"
            } else if realtime.playoutActive || asterSpeaking {
                realtime.clearPlayoutQuietly()
                cut = "playout"
            }
        }
        log.log("speech_output", data: ["phone_speaker": .bool(phone), "reason": .string(reason),
                                        "cut": cut.map { .string($0) } ?? .null])
        // The glasses' audio is back: what waited may go there now.
        if !phone { tools.resumed() }
        refreshVoiceState()
    }

    /// response.created while the output is the phone's own speaker (the create went out before the drop): cut before
    /// a word. The live route is read first: if the glasses are back (a route event was missed), the mute is lifted and
    /// the reply plays.
    func phoneSpeakerResponseCreated(_ responseId: String?) {
        guard addOns.phoneSpeakerRoute, let id = responseId, phase == .live, channelOpen else { return }
        guard liveOutputIsPhoneSpeaker() else {
            applySpeechOutput(phone: false, reason: "live_route")
            return
        }
        // Next phone build (early crash hunt, session-audio-2): a result it carries is owed again, not lost.
        tools.noteCutForPhoneSpeaker(responseId: id)
        toolRouterCancelQuietly(responseId: id)
        log.log("speech_output", data: ["phone_speaker": true, "reason": "response_created", "cut": "created",
                                        "response_id": .string(id)])
    }

    /// Every tick: while muted, the live route is read again (at most once a second), so a missed route event never
    /// leaves Aster muted and its results held.
    func speechOutputTick() {
        guard addOns.phoneSpeakerRoute else { return }
        if let checked = addOns.phoneSpeakerCheckedAt, now - checked < 1 { return }
        addOns.phoneSpeakerCheckedAt = now
        if !liveOutputIsPhoneSpeaker() { applySpeechOutput(phone: false, reason: "live_route") }
    }

    /// The live output route is the phone's own receiver or speaker (AVAudioSession, or a hosted test's stand-in).
    private func liveOutputIsPhoneSpeaker() -> Bool {
        let types = addOns.liveOutputTypes?() ?? audio.snapshot().outputs.map(\.portType)
        return GlassesOnlyRoute.phoneSpeaker(outputTypes: types)
    }

    /// The conversation ended: the next one starts with the speaker rule decided by its own route.
    func resetSpeechOutput() {
        addOns.phoneSpeakerRoute = false
        addOns.phoneSpeakerCheckedAt = nil
        realtime.setRemotePlayoutMuted(false)
    }

    // MARK: Item 7: the glasses did not come back

    /// The glasses' link changed (AppModel forwards GlassesSession's device state: the link and, s1025 r3, the don;
    /// repeated reports change nothing). Back: the notice for this disconnect goes. A new disconnect reads the glasses'
    /// own audio at the next tick.
    func glassesLinkChanged(connected: Bool, don: String? = nil) {
        let wasNoticed = addOns.glassesGone.noticed
        if !connected, addOns.glassesGone.downSince == nil { addOns.glassesAudioCheckedAt = nil }
        addOns.glassesGone.linkChanged(connected: connected, now: now, don: don)
        guard connected, wasNoticed else { return }
        if notice?.id == GlassesGoneWatch.noticeId { notice = nil }
        log.log("glasses_gone", data: ["phase": "back"])
    }

    /// s1025 r3 (T2): every route change while the link is down reads the glasses' own audio again (its going starts
    /// the wait).
    func glassesGoneRouteChanged() {
        guard addOns.glassesGone.downSince != nil else { return }
        readGlassesAudio()
    }

    /// Every tick of a live conversation: the glasses' link has been down `glassesGoneAfter` (25 Oct 11:59:08, never back):
    /// the phone says so once for this disconnect, a phone notice and the Live Activity line (AppModel), never spoken.
    /// s1025 r3 (T2): only once the glasses' own audio is gone too (read again at most once a second while the link is
    /// down), never when the don read doffed at the drop or while the wearer's own pause holds; a skip is logged once.
    func glassesGoneTick() {
        guard phase == .live || isConnectingOrReconnecting, let since = addOns.glassesGone.downSince else { return }
        if addOns.glassesAudioCheckedAt.map({ now - $0 >= 1 }) ?? true { readGlassesAudio() }
        let downFor = ((now - since) * 10).rounded() / 10
        switch addOns.glassesGone.verdict(now: now, after: addOns.glassesGoneAfter, paused: wearerPauseHolds) {
        case .wait:
            return
        case .skip(let why):
            guard !addOns.glassesGone.skipLogged else { return }
            addOns.glassesGone.noteSkipLogged()
            log.log("glasses_gone", data: ["phase": "skipped", "why": .string(why.rawValue), "down_s": .double(downFor)])
        case .notice:
            addOns.glassesGone.noteNoticed()
            notice = PhoneNotice(id: GlassesGoneWatch.noticeId, channel: .degraded, phoneText: GlassesGoneWatch.phoneText,
                                 spoken: nil)
            addOns.onGlassesGone?(GlassesGoneWatch.phoneText)
            log.log("glasses_gone", data: ["phase": "noticed", "down_s": .double(downFor),
                                           "app_state": .string(AppModelAppState.current())])
        }
    }

    /// s1025 r3 (T2): the wearer's own pause holds (`GlassesGoneWatch.wearerPauses`): the mic is closed as that pause.
    /// Quality 25 Oct r3 follow-up (the gone check's should-fix 0): or the mic stays closed since the wearer's own pause
    /// (`addOns.wearerPause`) under a call, Siri or other audio that took `closedAs` on top of it.
    var wearerPauseHolds: Bool {
        guard !gate.isOpen else { return false }
        if addOns.wearerPause != nil { return true }
        guard case .paused(let cause) = closedAs else { return false }
        return GlassesGoneWatch.wearerPauses.contains(cause)
    }

    /// s1025 r3 (T2): the glasses' own audio from the live route (AVAudioSession, or a hosted test's stand-in).
    private func readGlassesAudio() {
        addOns.glassesAudioCheckedAt = now
        let ports: [PortSnapshot]
        if let reader = addOns.liveRoutePorts {
            ports = reader()
        } else {
            let route = audio.snapshot()
            ports = route.inputs + route.outputs
        }
        let up = GlassesGoneWatch.glassesAudioUp(ports: ports.map { (type: $0.portType, name: $0.portName) })
        addOns.glassesGone.audioChanged(up: up, now: now)
    }
}
