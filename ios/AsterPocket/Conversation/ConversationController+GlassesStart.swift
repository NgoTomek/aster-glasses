// ConversationController: starting from the glasses (docs/BUILD_B_PLAN.md §3.2, §5 G). Owner: G.
//
// `withdrawTalk(source:)` is called for `GlassesDirective.talkWithdrawn` when the "Hey Meta, start
// Aster" hand-off timed out (GlassesSession, 8 s [HW H15]) and Meta AI was told it failed. The Talk
// it requested must never open the mic afterwards (gap K6): the pure `VoiceInvocationPolicy.withdrawal`
// decides, this file applies it to R's start state (`talkWithdrawn`, `openGateOnConnect`), so every
// cold-start checkpoint in `start(options:)` abandons before a paid call, no paid retry follows, and a
// call already requested connects with the mic closed. A mic that is already open is left alone.

import Foundation

extension ConversationController {
    func withdrawTalk(source: TalkSource) {
        // Review fix: a later deliberate Talk (lens pinch, Action Button, phone) supersedes the
        // voice-invocation one; the timeout then withdraws nothing.
        let plan = VoiceInvocationPolicy.withdrawal(phase: phase, gateOpen: gate?.isOpen ?? false,
                                                    pendingTalk: pendingTalk != nil, talkSource: talkSourceInForce)
        if plan.clearOpenOnConnect { openGateOnConnect = false }
        if plan.markWithdrawn { talkWithdrawn = true }
        log.log("conv_talk_withdrawn", data: ["source": .string(source.rawValue), "stage": .string(plan.stage),
                                              "in_force": talkSourceInForce.map { .string($0.rawValue) } ?? .null,
                                              "mic_open": .bool(plan.micAlreadyOpen),
                                              "state": .string(voiceState.logName)])
        if plan.markWithdrawn || plan.clearOpenOnConnect { refreshVoiceState() }
    }
}
