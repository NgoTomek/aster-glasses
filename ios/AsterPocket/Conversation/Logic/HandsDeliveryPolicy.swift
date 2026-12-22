// Cloud bridge (docs/wave2/cloud-bridge-design.md §1.6, §1.10, §5.5, §5.6, §5.9, §5.11; crits B2, S2, S4, S5, S19, S20,
// S26, X; wave-2 build plan step P4): when and how a machine job reaches the wearer, and when the phone polls for it.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Decisions only: nothing here plays a sound, sends a
// frame, injects a note, posts a notification or calls the network. The coordinator and the router act on them (P8).
// - HandsDeliveryPolicy: spoken, lens-only, phone-only or queued for a result, a failure, a question or an OK, with the
//   card, the framed note, the scripted phone line, the notification and the chime.
// - HandsChimePolicy (crit S5): a chime only for a job he waits on, or for something blocked on him.
// - HandsAckPolicy (crit S4): the phone's scripted "On it." only with the lens off.
// - HandsDeliveryGate: the router's gate for a job delivery, from inputs ToolRouter fills (P8b).
// - HandsNagPolicy (crit S26): one scripted phone line per item per conversation, at most two automatic re-shows.
// - HandsPumpPolicy (crits S19, S20): when the event pump runs, and when the lane is probed again.
// Nothing here has run against aster-api, the bridge, the phone or the glasses.

import Foundation

// MARK: - What is delivered

extension HandsJobKind {
    /// He waits for it (prices, lookup): the kinds a create refuses while the machine is offline (WIRE §11). Errands and
    /// other jobs run in the background.
    var isWaitedOn: Bool { self == .prices || self == .lookup }
}

/// One thing a machine job hands to the wearer.
enum HandsDeliveryItem: Equatable, Sendable {
    /// A finished job. `isPrivate`: the result's own flag or a masking hit in its fields (HandsDeliveryPolicy.isPrivate).
    case result(kind: HandsJobKind, isPrivate: Bool)
    case failed(kind: HandsJobKind)
    /// The machine's question. `cardFits`: HandsLensCopy.questionCard made a card the lens draws whole (P8a).
    /// `isPrivate`: a masking hit in the question or its options, so it is never read aloud.
    case question(cardFits: Bool, isPrivate: Bool)
    /// An OK before an act. A delete or a destructive risk never reaches the lens (X cut).
    case confirm(verb: HandsConfirmVerb, risk: HandsRisk, cardFits: Bool)
}

/// What the coordinator knows when an item is ready (P8b and P8c fill it).
struct HandsDeliveryInput: Equatable, Sendable {
    var item: HandsDeliveryItem
    // Where he is.
    /// A conversation is live (a voice call that has not ended).
    var conversationLive = false
    /// The lens is up (`LensController.availability == .available`).
    var lensAvailable = false
    /// DAT DonState and HingeState names. "unknown" is not refused (DAT may not report them); "doffed" or "closed" is.
    var don = "unknown"
    var hinge = "unknown"
    // The conversation.
    var quiet = false
    /// Seconds since the last side-talk turn (`lastSideTalkAt`), nil when there was none.
    var sinceSideTalk: Double?
    /// The wearer is speaking as the item arrives.
    var wearerSpeaking = false
    /// "Say results out loud" (`handsSpeakResults`) and "Notify me on the phone" (`handsPhoneNotices`).
    var speakResults = true
    var phoneNotices = true
    // The item.
    /// Seconds since the item arrived on the server (its up event's `at`).
    var age: Double = 0
    /// It arrived while no conversation ran: never spoken unprompted (design §1.6).
    var arrivedBeforeConversation = false
    /// Seconds the item has waited in the coordinator's queue (crits B2, S2).
    var waited: Double = 0
    // The lens and the floor.
    /// Some card is on the lens now (`toolRouterLensHasCard`).
    var lensHasCard = false
    /// The age of the app card on the lens, nil when there is none (crit S2). The resting frame, the task panel and the
    /// job banner are not cards he reads.
    var cardAge: Double?
    /// A response is active (Aster is answering).
    var responseActive = false
    /// A decision card is on the lens (the machine's or, Wave 2 capture C6, a capture card that asks:
    /// `DecisionCards`), or a send's undo window runs (crit B2).
    var decisionCardUp = false
    var undoWindowOpen = false
}

enum HandsDeliveryMode: String, Sendable {
    case spoken
    case lensOnly = "lens_only"
    case phoneOnly = "phone_only"
    /// It waits in the coordinator's queue and is decided again on a later tick.
    case queued
}

/// Why an item was not spoken (the `hands_delivery` probe's `why`, design §8, plus the critique's reasons).
enum HandsDeliveryWhy: String, Sendable {
    case quiet
    case `private`
    case sideTalk = "side_talk"
    case setting
    case noConversation = "no_conversation"
    case doffed
    case stale
    case wearerSpeaking = "wearer_speaking"
    /// A decision card is up or the undo window runs (crit B2).
    case decisionCard = "decision_card"
    /// He is reading an answer (crit S2).
    case answerUp = "answer_up"
    case lensOff = "lens_off"
    /// Its card would not fit the lens whole.
    case noFit = "no_fit"
    /// A delete or a destructive act: approved on the phone only (X cut).
    case delete
    /// P8c (design §9 case 31): a camera look ran longer than the decision card may wait for it.
    case camera
}

/// The framed note's style (HandsNotes): spoken asks for one sentence and a create; lens-only says not to mention it.
enum HandsNoteStyle: String, Sendable {
    case spoken
    case lensOnly = "lens_only"
}

/// A scripted line that sends him to the phone (design §1.10), through r2's queue with `stillValid`: the item is
/// still pending; status class; 10 s (P5 pins the class and the age).
enum HandsPhoneLine: String, Sendable {
    case ok
    case question

    var reason: String { self == .ok ? HandsReason.phoneOK : HandsReason.phoneQuestion }
    var text: String { self == .ok ? HandsVoice.phoneOKLine : HandsVoice.phoneQuestionLine }
}

/// What to do with one item now.
struct HandsDelivery: Equatable, Sendable {
    var mode: HandsDeliveryMode
    var why: HandsDeliveryWhy?
    /// Put the job's card on the lens now. Never over a decision card or the undo window.
    var lensCard = false
    /// Inject the framed note: `.spoken` with a create, `.lensOnly` without one; nil for none. A question or an OK on the
    /// lens reaches the model only through its Tasks line (crit S7).
    var note: HandsNoteStyle?
    /// A scripted line before the phone takes the item; HandsNagPolicy lets it through once per item per conversation.
    var phoneLine: HandsPhoneLine?
    /// A local notification, with generic text (HandsPresentation, P6).
    var notify = false
    var chime: Earcon?

    /// A response.create follows the note.
    var create: Bool { note == .spoken }
}

// MARK: - The delivery policy

enum HandsDeliveryPolicy {
    /// Side talk this recent keeps results off the voice and the chimes off (design §5.6, crit S5).
    static let sideTalkWindow: Double = 60
    /// An item older than this is told lens-only (design §5.1).
    static let staleAfter: Double = 600
    /// Crit S2: a question or an OK waits this long for an answer he is reading, then stays a task line.
    static let needsYouWait: Double = 10
    /// Design §5.5: a result waits this long for a decision card, then arrives without its card or a voice. That
    /// lens-only arrival (the note without a create) is decided outside HandsDeliveryGate, which stays closed while a
    /// decision card or the undo window is up (P8b).
    static let decisionHold: Double = 30

    static func decide(_ input: HandsDeliveryInput) -> HandsDelivery {
        var delivery = place(input)
        delivery.chime = HandsChimePolicy.chime(for: input, delivery: delivery)
        return delivery
    }

    /// Worn and open. DAT's "unknown" states are not refused.
    static func worn(don: String, hinge: String) -> Bool { don != "doffed" && hinge != "closed" }

    static func sideTalkRecent(_ input: HandsDeliveryInput) -> Bool {
        input.sinceSideTalk.map { $0 < sideTalkWindow } ?? false
    }

    /// It arrived while no conversation ran, or more than 10 min ago.
    static func isStale(_ input: HandsDeliveryInput) -> Bool { input.arrivedBeforeConversation || input.age > staleAfter }

    /// A result is private when it says so, or when one of its lens fields holds a sealed span (a code, an account or a
    /// long number: MemorySealer). Money, places and names alone are not (design §9 case 18).
    static func isPrivate(_ result: HandsResult) -> Bool {
        result.isPrivate || ([result.hero, result.label] + result.rows.map { $0.label + " " + $0.value }).contains(where: sealed)
    }

    /// A question that holds a sealed span is never read aloud.
    static func isPrivate(_ question: HandsQuestion) -> Bool {
        ([question.header, question.question] + question.options).contains(where: sealed)
    }

    private static func sealed(_ text: String) -> Bool { !MemorySealer.seal(text, askedPrivate: false).isEmpty }

    private static func place(_ input: HandsDeliveryInput) -> HandsDelivery {
        guard input.conversationLive else { return phone(input, .noConversation, line: nil) }
        guard worn(don: input.don, hinge: input.hinge) else { return phone(input, .doffed, line: nil) }
        let held = input.decisionCardUp || input.undoWindowOpen
        // A scripted phone line needs a voice he may hear: not in quiet mode, not over side talk, and never over a
        // decision card or the undo window, whose rail would turn into Stop while Aster speaks (crit B2).
        let mayTalk = !input.quiet && !sideTalkRecent(input) && !held
        switch input.item {
        case .confirm(let verb, let risk, let cardFits):
            // X cut: no lens delete card in phase 1. It never needs the lens, so nothing holds it back.
            if verb == .delete || risk == .destructive { return phone(input, .delete, line: mayTalk ? .ok : nil) }
            if held { return queued(.decisionCard) }
            guard input.lensAvailable else { return phone(input, .lensOff, line: mayTalk ? .ok : nil) }
            guard cardFits else { return phone(input, .noFit, line: mayTalk ? .ok : nil) }
            return onLens(input)
        case .question(let cardFits, let isPrivate):
            // One decision card at a time, oldest first; a lens-off question waits too rather than talk over one.
            if held { return queued(.decisionCard) }
            if input.lensAvailable {
                // No speech for a question while the lens is up: the phone, with a scripted line.
                guard cardFits else { return phone(input, .noFit, line: mayTalk ? .question : nil) }
                return onLens(input)
            }
            // The lens is off: the model asks it aloud from the framed note, unless that would not be discreet.
            if input.quiet { return phone(input, .quiet, line: nil) }
            if sideTalkRecent(input) { return phone(input, .sideTalk, line: nil) }
            if isPrivate { return phone(input, .private, line: .question) }
            return HandsDelivery(mode: .spoken, why: nil, note: .spoken)
        case .result(_, let isPrivate):
            return finished(input, isPrivate: isPrivate)
        case .failed:
            return finished(input, isPrivate: false)
        }
    }

    /// A result or a failure.
    private static func finished(_ input: HandsDeliveryInput, isPrivate: Bool) -> HandsDelivery {
        if input.decisionCardUp || input.undoWindowOpen {
            return input.waited < decisionHold ? queued(.decisionCard) : lensOnly(input, .decisionCard)
        }
        if isStale(input) { return lensOnly(input, .stale) }
        if input.quiet { return lensOnly(input, .quiet) }
        if isPrivate { return lensOnly(input, .private) }
        if sideTalkRecent(input) { return lensOnly(input, .sideTalk) }
        if input.wearerSpeaking { return lensOnly(input, .wearerSpeaking) }
        if !input.speakResults { return lensOnly(input, .setting) }
        // The card first (it replaces the job banner), then the chime, the note and one create (design §5.6). With the
        // lens off it is spoken without a card (design §9 case 21).
        return HandsDelivery(mode: .spoken, why: nil, lensCard: input.lensAvailable, note: .spoken)
    }

    /// The router's moved-on semantics: the card only on a free lens (otherwise the task line keeps its tick and Open),
    /// the note without a create, and a notification only when the lens is off (nothing else would reach him).
    private static func lensOnly(_ input: HandsDeliveryInput, _ why: HandsDeliveryWhy) -> HandsDelivery {
        let free = input.lensAvailable && !input.lensHasCard && !input.decisionCardUp && !input.undoWindowOpen
        return HandsDelivery(mode: .lensOnly, why: why, lensCard: free, note: .lensOnly,
                             notify: input.phoneNotices && !input.lensAvailable)
    }

    /// A question or an OK on the lens: its card and no note (crit S7), never over an answer he is reading (crit S2).
    private static func onLens(_ input: HandsDeliveryInput) -> HandsDelivery {
        let reading = input.responseActive || (input.cardAge.map { $0 < LensTiming.cardUntilTopicChange } ?? false)
        guard reading else { return HandsDelivery(mode: .lensOnly, why: nil, lensCard: true) }
        if input.waited < needsYouWait { return queued(.answerUp) }
        // Then a task line ("needs you") until Open, a lens return or the next resting frame.
        return HandsDelivery(mode: .lensOnly, why: .answerUp)
    }

    private static func phone(_ input: HandsDeliveryInput, _ why: HandsDeliveryWhy, line: HandsPhoneLine?) -> HandsDelivery {
        HandsDelivery(mode: .phoneOnly, why: why, phoneLine: line, notify: input.phoneNotices)
    }

    private static func queued(_ why: HandsDeliveryWhy) -> HandsDelivery { HandsDelivery(mode: .queued, why: why) }
}

// MARK: - Chimes (crit S5)

/// Design §5.6 and crit S5: a chime only while the conversation's audio is his to hear (live, worn, not quiet, no side
/// talk in the last 60 s, not over his own speech, no decision card or undo window up): `.result` when a job he waits
/// on is done, `.problem` when it failed, `.ack` when a question or an OK reaches the lens or the voice. Nothing for
/// an errand or other background job, a stale item, an item the phone takes, or one that waits or stays a task line.
enum HandsChimePolicy {
    static func chime(for input: HandsDeliveryInput, delivery: HandsDelivery) -> Earcon? {
        guard delivery.mode == .spoken || delivery.mode == .lensOnly, input.conversationLive,
              HandsDeliveryPolicy.worn(don: input.don, hinge: input.hinge), !input.quiet, !input.wearerSpeaking,
              !HandsDeliveryPolicy.sideTalkRecent(input), !input.decisionCardUp, !input.undoWindowOpen else { return nil }
        switch input.item {
        case .result(let kind, _):
            return kind.isWaitedOn && !HandsDeliveryPolicy.isStale(input) ? .result : nil
        case .failed(let kind):
            return kind.isWaitedOn && !HandsDeliveryPolicy.isStale(input) ? .problem : nil
        case .question, .confirm:
            return delivery.mode == .spoken || delivery.lensCard ? .ack : nil
        }
    }
}

// MARK: - The scripted "On it." (crit S4)

/// Crit S4: the phone's scripted "On it." (`hands_ack`) after do_task started a job, only when the response had no
/// audio and nothing else tells him: never with the lens up (L1 shows the job within a second), while the job banner is
/// up, in quiet mode or after side talk. A missing two-word preamble beats a line that collides with something (the
/// rule ResponseOrdering keeps for quick checks and looks).
enum HandsAckPolicy {
    static func saysAck(jobStarted: Bool, responseHadAudio: Bool, lensAvailable: Bool, bannerUp: Bool, quiet: Bool,
                        sinceSideTalk: Double?) -> Bool {
        guard jobStarted, !responseHadAudio, !lensAvailable, !bannerUp, !quiet else { return false }
        return !(sinceSideTalk.map { $0 < HandsDeliveryPolicy.sideTalkWindow } ?? false)
    }
}

// MARK: - The router's gate for a job delivery

/// Design §5.6 and crit B2: a job delivery (a result, a failure, a lens-off question) goes only when nothing else owns
/// the floor. ToolRouter fills it (P8b) from its private state: a plain create owed (r2 merges creates and keeps the
/// latest reason, which would hide a machine delivery's origin), r2's phone line in flight and bare-name hold, a quick
/// or search outcome or a redelivery waiting, a delivery running, the 1.5 s spacing, and a hands decision card or undo
/// window on the lens. The gate is for spoken deliveries: a result held behind a decision card past
/// HandsDeliveryPolicy.decisionHold goes lens-only without it, or that rule could never run.
struct HandsDeliveryGate: Equatable, Sendable {
    /// ToolRouter.deliverySpacing.
    static let spacing: Double = 1.5

    enum Closed: String, Sendable {
        case held
        case floor
        case decisionCard = "decision_card"
        case undoWindow = "undo_window"
        case createOwed = "create_owed"
        case phoneLine = "phone_line"
        case bareName = "bare_name"
        case delivering
        case routerResult = "router_result"
        case redelivery
        case spacing
    }

    /// A call or Siri holds the conversation (`toolRouterIsHeld`).
    var held = false
    /// `toolRouterFloorIsFree`.
    var floorFree = true
    var createOwed = false
    var phoneLineInFlight = false
    var bareNameHold = false
    var routerResultWaiting = false
    var redeliveryOwed = false
    var deliveriesRunning = 0
    var lastDeliveryAt: Double = -.infinity
    var now: Double = 0
    var decisionCardUp = false
    var undoWindowOpen = false

    var closedBecause: Closed? {
        if held { return .held }
        if !floorFree { return .floor }
        if decisionCardUp { return .decisionCard }
        if undoWindowOpen { return .undoWindow }
        if createOwed { return .createOwed }
        if phoneLineInFlight { return .phoneLine }
        if bareNameHold { return .bareName }
        if deliveriesRunning > 0 { return .delivering }
        if routerResultWaiting { return .routerResult }
        if redeliveryOwed { return .redelivery }
        if now - lastDeliveryAt < Self.spacing { return .spacing }
        return nil
    }

    var isOpen: Bool { closedBecause == nil }
}

// MARK: - Nags (crit S26)

/// Crit S26: at most one scripted phone line ("needs an OK on your phone", "has a question on your phone") per item per
/// conversation, and at most two automatic re-shows of a decision card (the lens returns, a resting frame); after that
/// the item lives on the phone only (Jobs and the notification). Open on the panel and task_result are his own asks:
/// they always show it and are not counted. Items are keyed by their ref.
struct HandsNagPolicy: Equatable, Sendable {
    static let maxAutomaticReshows = 2

    private(set) var conversationId: String?
    private(set) var phoneLinesSaid: Set<String> = []
    private(set) var reshows: [String: Int] = [:]

    /// A new conversation may say each line once more. The same id again (a 15-min renewal) changes nothing.
    mutating func conversationBegan(_ id: String) {
        guard id != conversationId else { return }
        conversationId = id
        phoneLinesSaid.removeAll()
    }

    /// True once per item per conversation, and consumed.
    mutating func takePhoneLine(ref: String) -> Bool { phoneLinesSaid.insert(ref).inserted }

    /// An automatic re-show: true at most twice per item, and consumed. One he asked for is always true, never counted.
    mutating func takeReshow(ref: String, asked: Bool) -> Bool {
        guard !asked else { return true }
        let used = reshows[ref, default: 0]
        guard used < Self.maxAutomaticReshows else { return false }
        reshows[ref] = used + 1
        return true
    }

    /// The item was resolved, or its job closed.
    mutating func itemClosed(ref: String) {
        phoneLinesSaid.remove(ref)
        reshows[ref] = nil
    }
}

// MARK: - The event pump (crits S19, S20)

struct HandsPumpInput: Equatable, Sendable {
    /// Settings › Personal › Aster's machine (`flagHands`).
    var flagHands = false
    /// The server has no lane (404, or 403 device_scope on a hands POST) for this app run.
    var laneMissing = false
    /// A 401/403 repair code stopped the pump ("Pair again").
    var repairStopped = false
    /// A machine is paired (the last machine record is not "never").
    var machinePaired = false
    var conversationLive = false
    var openJobs = 0
    var jobsScreenVisible = false
    var machineScreenVisible = false
    /// The app is in front. Never enough on its own (crit S20), and the screens count only with it.
    var appActive = false
}

enum HandsProbeTrigger: String, Sendable, CaseIterable {
    case launch
    case foreground
    case conversationStart = "conversation_start"
    case jobsScreen = "jobs_screen"
    /// He switched the feature on.
    case settingOn = "setting_on"
    /// He paired a machine.
    case paired
}

enum HandsPumpPolicy {
    /// A foreground and a conversation start this close together share one status probe.
    static let probeSpacing: Double = 30
    /// The last lane and paired state (kept by P7) stays usable this long, so a cold start's first voice call can send
    /// `hands` before the probe answers. A stale "available" costs one 400 and a retry without `hands` (AsterAPI drops
    /// the newest key first), or nothing on a lane switched off; a missing "available" costs the whole session's
    /// do_task, so a day (an evening's state still serves the next morning).
    static let rememberedLaneLifetime: TimeInterval = 24 * 3600

    /// Crit S20: only while someone can use what it brings (a live conversation, an open job, the Jobs or Machine
    /// screen with the app in front), never merely because the app is in front; never with the feature off, the lane
    /// missing or after a repair code; and never with no machine paired and no job kept. A screen left open in a
    /// backgrounded app counts for nothing (SwiftUI sends no onDisappear for that).
    static func shouldRun(_ input: HandsPumpInput) -> Bool {
        guard input.flagHands, !input.laneMissing, !input.repairStopped,
              input.machinePaired || input.openJobs > 0 else { return false }
        return input.conversationLive || input.openJobs > 0
            || (input.appActive && (input.jobsScreenVisible || input.machineScreenVisible))
    }

    /// Crit S19: probe GET status at launch, at every foreground, at every conversation start and when the Jobs screen
    /// opens (not once per run), so a morning deploy shows without a relaunch; a 404 earlier in the run never stops the
    /// next probe. Probes closer than 30 s to the last answered one are shared; switching the feature on and pairing
    /// always probe. `lastProbeAt` is the last answered probe on the caller's clock; a clock that went back probes.
    static func shouldProbe(_ trigger: HandsProbeTrigger, flagHands: Bool, lastProbeAt: Double?, now: Double) -> Bool {
        guard flagHands else { return false }
        switch trigger {
        case .settingOn, .paired:
            return true
        case .launch, .foreground, .conversationStart, .jobsScreen:
            guard let last = lastProbeAt, now >= last else { return true }
            return now - last >= probeSpacing
        }
    }

    /// Whether the remembered lane state saved at `savedAt` may stand in for a probe now.
    static func rememberedLaneUsable(savedAt: Date?, now: Date) -> Bool {
        guard let savedAt else { return false }
        let age = now.timeIntervalSince(savedAt)
        return age >= 0 && age <= rememberedLaneLifetime
    }
}
