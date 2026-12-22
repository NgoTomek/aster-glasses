// LensController: lens pinch-to-start while the app runs (docs/BUILD_B_PLAN.md §2.3 G5, §5 G). Owner: G.
//
// With `flagLensIdleStart` on, the glasses' session started, the lens attached and no conversation
// live, the lens shows the resting `Mic off · Talk` frame (`IdleStartPolicy.frame`); a pinch on Talk
// reaches the conversation through the existing `.talk` action (TalkSource.lensPinch), and
// `conversationWillBegin` (T) takes over the already-started display. AppModel decides *whether* it is
// wanted (`IdleStartPolicy.wanted`) and calls `setIdleStartWanted`; this file shows / withdraws it.
//
// Rules: it never creates a DAT device session; it starts the display through the phone-frame path
// (`presentSetupFrame` / `endSelfTest`) at most `IdleStartPolicy.startBudget` times per 10 min; it waits
// `settleAfterConversation` after a conversation ended; it never covers another phone frame (pairing,
// setup test, ruler); nothing is sent or opened on don (T1, G9). Battery and DWA load of holding the
// display are unmeasured [HW H12, H13].
// s1023 L2 (replaces the 3 Oct "only with Aster in front" check): its display start asks the foreground gate
// (`displayStartGate`): Aster in front or the phone locked starts it (the locked case is CR-12's founder-visible
// change, `IdleStartPolicy.startsOnLockedPhone`, logged `gate: "locked"`); the phone in use waits (`phone_in_use`). L2c:
// every display start for it first waits `IdleStartPolicy.settleRemaining` (3 s from the later of the display's last
// stop and the last HFP change), whatever asked.
// S1023 fix lens-glasses#0 (review section 5): the wearer's dismiss of the idle frame on the glasses (two-finger Back: an
// unrequested display stop with the display still attached after `dismissGraceSeconds`) is sticky. Nothing shows it
// again (`lens_idle_start {phase: skipped, why: dismissed}`) until the next don, unfold, link back, session start, lens
// attach or Talk (`clearIdleDismiss`); a conversation's end never ends it. Before, the `$mirror` re-ask started the
// display again 3 s later, up to `startBudget` times per 10 min. That Back ends only the display session is [HW H11].
// W2 leave-now L14 (the shared resting-frame variants, Glasses/Logic/RestingVariants.swift): the frame sent is
// `restingFrame()`, the highest-priority variant an owner offers (leave, then the job, meeting and morning cards, which
// their features add to `restingChoice()`), else the plain frame. Every variant is the idle frame for "is it up", Hide, a
// doff and the wearer's dismiss; the "already shown" guards compare the frame sent with `restingFrame()`. A variant only
// ever swaps content on a display that is already started: it never starts the display, nor does a variant's own refresh
// start it for the plain frame (`lens_idle_start {phase: skipped, why: variant_no_start}`; the phone alert covers it).
// Owners hear every resting send (`onRestingFrameSent`) and the wearer's confirmed dismiss of a resting frame
// (`onRestingFrameDismissed`). L14 follow-up: a resting send that does not go to a display already started leaves the
// display and the frame on it as they were (`presentSetupFrame`). With "Show cards: Off" no variant is chosen (the plain
// frame still goes).

import Foundation

/// Per-controller idle-start state: `LensController.idleStartState`, created and freed with its controller.
@MainActor
final class LensIdleStartState {
    var wanted = false
    var policy = IdleStartPolicy()
    var task: Task<Void, Never>?
    /// Bumped per scheduled show, so a finished show only clears its own task.
    var generation = 0
    /// S1023 fix lens-glasses#0: the wearer dismissed the idle frame on the glasses (sticky until `clearIdleDismiss`).
    var dismissed = false
    /// The dismiss grace after an unrequested stop of the idle frame (a detach inside it is a disconnect, not a dismiss).
    var dismissGrace: Task<Void, Never>?
    /// AppModel's last reading (`noteIdleStartInputs`), for the edges that end a dismiss.
    var lastInputs: IdleStartInputs?
    /// W2 leave-now L14: the resting frame that went up last (a good send), for `onRestingFrameDismissed`.
    var shownId: String?
}

extension LensController {
    private var idleState: LensIdleStartState { idleStartState }

    /// The idle frame is what the lens last got, outside a conversation (W2 leave-now L14: the plain frame or a variant).
    var idleStartFrameShown: Bool {
        !conversationActive && IdleStartPolicy.isIdleFrameId(mirror?.frame.id)
    }

    /// A phone-owned frame other than the idle one is up (setup test, pairing code, ruler).
    var otherPhoneFrameUp: Bool {
        guard !conversationActive, let id = mirror?.frame.id else { return false }
        return !IdleStartPolicy.isIdleFrameId(id)
    }

    // MARK: W2 leave-now L14: the resting frame's variants

    /// The resting frame now: the highest-priority variant an owner offers, else the plain `Mic off · Talk` frame.
    func restingFrame() -> LensFrame {
        IdleStartPolicy.restingFrame(restingChoice(), lift: settings.lensPosition.lift)
    }

    /// The variant offered now, in priority order. Providers are pure reads; each feature adds its provider's line here.
    private func restingChoice() -> RestingVariant? {
        let lift = settings.lensPosition.lift
        let leave = restingLeave?().map {
            RestingVariant(kind: .leave, frame: IdleStartPolicy.leaveFrame($0, lift: lift), mode: $0.still ? .still : .moving)
        }
        return IdleStartPolicy.restingChoice(cardsShown: settings.showCards) { kind in
            switch kind {
            case .leave: return leave
            case .job, .meeting, .morning: return nil   // the cloud bridge, the meeting brief and the morning brief
            }
        }
    }

    /// The lens shows the resting frame it should show now (the "already shown" guards).
    var restingFrameCurrent: Bool {
        !conversationActive && mirror?.frame.id == restingFrame().id
    }

    /// A variant can take the lens now with a content swap (critique E): a resting frame is up on a started display outside
    /// a conversation, it is still wanted, the wearer has not dismissed it, and cards are shown (with "Show cards: Off" no
    /// variant goes up, so an owner's card goes to the phone).
    var restingFrameUp: Bool {
        settings.showCards && idleStartFrameShown && display.state == .started && idleState.wanted && idleDismissSkip == nil
    }

    /// Shows (after `settle` seconds) or withdraws the idle frame. Idempotent.
    func setIdleStartWanted(_ wanted: Bool, reason: String, settle: Double = 0) {
        let state = idleState
        if wanted == state.wanted {
            // Re-show a frame that a phone frame or a display stop took away, or swap in the resting frame now wanted (a
            // variant offered or ended, L14); otherwise nothing to do.
            guard wanted, !restingFrameCurrent, state.task == nil else { return }
            // S1023 fix lens-glasses#0: never one the wearer dismissed on the glasses.
            if let why = idleDismissSkip {
                ProbeLog.shared.log("lens_idle_start", data: ["phase": "skipped", "why": .string(why), "reason": .string(reason)])
                return
            }
        }
        state.wanted = wanted
        state.task?.cancel()
        state.task = nil
        if wanted {
            state.generation += 1
            let generation = state.generation
            state.task = Task { @MainActor [weak self] in
                if settle > 0, let wait = self?.settleWait { await wait(settle) }
                guard let self, !Task.isCancelled else { return }
                await self.showIdleStartFrame(reason: reason)
                if self.idleState.generation == generation { self.idleState.task = nil }
            }
        } else if idleStartFrameShown, reason != "conversation" {
            // A starting conversation takes the already-started display over (`conversationWillBegin`):
            // stopping it here would cost a display stop / start in the middle of the Talk.
            ProbeLog.shared.log("lens_idle_start", data: ["phase": "hide", "reason": .string(reason)])
            Task { @MainActor [weak self] in await self?.endSelfTest() }
        }
    }

    private func showIdleStartFrame(reason: String) async {
        let state = idleState
        guard state.wanted, !conversationActive, availability != .hidden, display.isAttached else {
            ProbeLog.shared.log("lens_idle_start", data: ["phase": "skipped", "why": "not_ready", "reason": .string(reason)])
            return
        }
        // S1023 fix lens-glasses#0: the wearer dismissed it on the glasses (also checked again after the settle).
        if let why = idleDismissSkip {
            ProbeLog.shared.log("lens_idle_start", data: ["phase": "skipped", "why": .string(why), "reason": .string(reason)])
            return
        }
        guard !otherPhoneFrameUp else {
            ProbeLog.shared.log("lens_idle_start", data: ["phase": "skipped", "why": "phone_frame", "reason": .string(reason)])
            return
        }
        // W2 leave-now L14: the frame to show is `restingFrame()`. A variant only swaps content on a started display; a
        // variant's own refresh never starts the display, and any other edge starts it for the plain frame only.
        var choice = restingChoice()
        guard mirror?.frame.id != IdleStartPolicy.restingFrame(choice, lift: settings.lensPosition.lift).id else { return }
        let needsStart = display.state != .started
        switch IdleStartPolicy.restingShow(reason: reason, displayStarted: !needsStart) {
        case .swap:
            break
        case .skip(let why):
            var data: [String: JSONValue] = ["phase": "skipped", "why": .string(why), "reason": .string(reason)]
            if let kind = choice?.kind { data["variant"] = .string(kind.rawValue) }
            ProbeLog.shared.log("lens_idle_start", data: data)
            return
        case .startPlain:
            if let kind = choice?.kind {
                ProbeLog.shared.log("lens_idle_start", data: ["phase": "skipped", "why": .string(IdleStartPolicy.variantNoStart),
                                                              "variant": .string(kind.rawValue), "reason": .string(reason)])
                choice = nil
                guard !idleStartFrameShown else { return }
            }
        }
        let frame = IdleStartPolicy.restingFrame(choice, lift: settings.lensPosition.lift)
        let now = settleNow()
        var gateBy: String?
        if needsStart {
            // s1023 L2c: never start the display again right after it stopped or HFP changed (3 Oct 11:10:59: 78 ms
            // after the conversation's stop, and the glasses ended that session 3.1 s later). Waits, then asks again.
            let settle = IdleStartPolicy.settleRemaining(now: now, lastStopAt: display.lastStopAt,
                                                         lastHFPChangeAt: lastHFPChangeAt())
            if settle > 0 {
                ProbeLog.shared.log("lens_idle_start", data: ["phase": "settle", "after_s": .double((settle * 100).rounded() / 100),
                                                              "reason": .string(reason)])
                await settleWait(settle)
                guard !Task.isCancelled else { return }
                await showIdleStartFrame(reason: reason)
                return
            }
            // Starting the glasses display can bring Aster to the front on the phone (3 Oct: a background start did).
            // s1023 L2: the foreground gate decides (Aster in front, or the phone locked); the phone in use waits for
            // AppModel's gate edge (`refreshIdleStart`).
            let gate = displayStartGate().decision(wearerAsked: false)
            guard IdleStartPolicy.gateAllowsStart(gate) else {
                let why: String
                switch gate {
                case .wait(let w): why = w
                case .start: why = "locked_off"
                }
                ProbeLog.shared.log("lens_idle_start", data: ["phase": "skipped", "why": .string(why), "reason": .string(reason)])
                return
            }
            if case .start(let by) = gate { gateBy = by }
            guard state.policy.mayStart(now: now) else {
                ProbeLog.shared.log("lens_idle_start", data: ["phase": "skipped", "why": "budget_spent", "reason": .string(reason)])
                return
            }
            state.policy.noteStart(now: now)
        }
        let ok: Bool
        if let choice {
            ok = await presentSetupFrame(frame, startAllowed: false, mode: choice.mode)
        } else {
            ok = await presentSetupFrame(frame)
        }
        var data: [String: JSONValue] = ["phase": "show", "ok": .bool(ok), "display_start": .bool(needsStart),
                                         "reason": .string(reason), "variant": .string(choice?.kind.rawValue ?? "plain")]
        if let gateBy { data["gate"] = .string(gateBy) }
        ProbeLog.shared.log("lens_idle_start", data: data)
        if ok { state.shownId = frame.id }
        for hook in onRestingFrameSent { hook(frame.id, ok) }
        // A Talk or a withdrawal raced in while the display started: give the display back.
        if ok, !state.wanted, !conversationActive { await endSelfTest() }
    }

    // MARK: S1023 fix lens-glasses#0: the wearer's dismiss is sticky

    /// Why the idle frame may not come back now (nil: it may): the wearer dismissed it, or the dismiss grace of its
    /// unrequested stop is still running.
    private var idleDismissSkip: String? {
        let state = idleState
        if state.dismissed { return "dismissed" }
        return state.dismissGrace == nil ? nil : "dismiss_grace"
    }

    /// The glasses stopped the display while the idle frame was up (`handleDisplayEvent(.stoppedUnrequested)`, read
    /// before the mirror is cleared). Still attached and stopped after the dismiss grace: the wearer's dismiss.
    func idleFrameStoppedByGlasses() {
        let state = idleState
        state.dismissGrace?.cancel()
        let grace = dismissGraceSeconds
        state.dismissGrace = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            let state = self.idleState
            state.dismissGrace = nil
            guard !self.conversationActive, self.display.isAttached, self.display.state != .started else { return }
            state.dismissed = true
            ProbeLog.shared.log("lens_idle_start", data: ["phase": "dismissed"])
            // W2 leave-now L14: the resting frame that was up (its owner ends a variant: a dismiss is final).
            if let id = state.shownId {
                for hook in self.onRestingFrameDismissed { hook(id) }
            }
        }
    }

    /// The display detached inside the dismiss grace: a disconnect, not the wearer's dismiss.
    func idleDisplayDetached() {
        let state = idleState
        state.dismissGrace?.cancel()
        state.dismissGrace = nil
    }

    /// The next don, unfold, link back, session start, lens attach or Talk ends the wearer's dismiss (a conversation's
    /// end, the phone's gate edges, thermal and battery never do). Returns true when there was one (or its grace).
    @discardableResult
    func clearIdleDismiss(reason: String) -> Bool {
        let state = idleState
        let pending = state.dismissGrace != nil
        state.dismissGrace?.cancel()
        state.dismissGrace = nil
        guard state.dismissed || pending else { return false }
        state.dismissed = false
        ProbeLog.shared.log("lens_idle_start", data: ["phase": "dismiss_cleared", "by": .string(reason)])
        return true
    }

    /// AppModel's reading of the idle frame's inputs at every `refreshIdleStart`, before it decides: a don, an unfold, a
    /// device session that started or the lens attaching since the last reading ends the dismiss.
    func noteIdleStartInputs(_ i: IdleStartInputs) {
        let state = idleState
        if let edge = IdleStartPolicy.dismissEndingEdge(from: state.lastInputs, to: i) { clearIdleDismiss(reason: edge) }
        state.lastInputs = i
    }
}
