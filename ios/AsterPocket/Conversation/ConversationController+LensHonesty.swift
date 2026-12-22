// ConversationController: Patch M2 package C conversation add-ons (PATCH_M2_PLAN §2 C7, C10, C11 lines).
// Owner: C.
//
// - C7 lens-down honesty (FIX_PLAN rank 7; audit voice V4, errors E1, E5): while the display is lost the
//   session's `show_card` / `show_image` are removed with one `session.update {tools}` and given back when
//   it returns (I-C2: triggered from the lens-availability hook in +Controls). The definitions come from the
//   session's own `session.created` (`SessionToolCatalog`); without a catalog nothing is removed and
//   `lens_honesty {removed:false, why:"no_catalog"}` is logged (the context line and the skipped repair
//   still apply). The context line is `LensOffNotice.contextLine`.
// - The phone's own spoken lines (`sayPhoneLine`): fixed text through the create gate, scripted (C11: no
//   tools). They never claim a card is on the lens.
// - C10 "is the lens on?": the phone answers from lens availability.
// - `ConversationAddOns`: the add-on state the controller's stored properties cannot hold (held by the
//   tool router, one per conversation controller) and the AppModel hooks (profile, camera).
// Nothing here is hardware-verified.

import Foundation

/// The session's tool definitions as `session.created` listed them (full JSON objects), so the phone can
/// send them back without the card tools. Fed by the event decoder (one line in RealtimeEvents.swift, see
/// PATCH_M2 notes); thread-safe because decoding may run off the main actor.
final class SessionToolCatalog: @unchecked Sendable {
    static let shared = SessionToolCatalog()
    private let lock = NSLock()
    private var tools: [JSONValue] = []

    /// Called with `session.created`'s `session.tools` (an empty list clears it).
    func record(_ definitions: [JSONValue]) {
        lock.lock(); defer { lock.unlock() }
        tools = definitions.filter { $0["name"]?.stringValue != nil }
    }

    var current: [JSONValue] {
        lock.lock(); defer { lock.unlock() }
        return tools
    }

    /// s1025 r2: adds the tools a `session.updated` lists that the catalog lacks (25 Oct, 89ce5b9e: session.created
    /// listed none, so `schedule` counted as missing all session and the lens-down removal had no catalog).
    func merge(_ definitions: [JSONValue]) {
        lock.lock(); defer { lock.unlock() }
        tools = Self.merged(tools, adding: definitions)
    }

    /// `current` plus the definitions of `adding` whose names it lacks, in order. Never removes one: the phone's own
    /// lens-down `session.update` takes the card tools out of the session, and its echo must not take them out of the
    /// catalog the phone gives back when the lens returns.
    static func merged(_ current: [JSONValue], adding: [JSONValue]) -> [JSONValue] {
        var out = current.filter { $0["name"]?.stringValue != nil }
        var names = Set(out.compactMap { $0["name"]?.stringValue })
        for def in adding {
            guard let name = def["name"]?.stringValue, !names.contains(name) else { continue }
            out.append(def)
            names.insert(name)
        }
        return out
    }
}

/// I-V2 / I-V3 (owner V): the lens task-card API package C calls. Declared here so package C compiles on its
/// own; LensController adopts it with one line once V's methods land (`extension LensController:
/// LensTaskCards {}`). Until then the calls are no-ops and "show that again" falls back to the last card /
/// the stored result.
@MainActor
protocol LensTaskCards: AnyObject {
    func replaceTaskCard(taskId: String, withProgress: String?)
    func taskResultArrived(taskId: String)
    func reshowLastKept() -> Bool
}

/// I-K2 (owner K): make-before-break renewal with new call options (`renewCall` in +Session.swift). Without
/// it the camera grant renews with the close-then-open rotation.
@MainActor
protocol CallRenewing: AnyObject {
    func renewCall(reason: String, cameraEnabled: Bool)
}

/// I-K2 landed (K, ConversationController+Session.swift `renewCall(reason:cameraEnabled:)`).
extension ConversationController: CallRenewing {}

/// I-V2 / I-V3 landed (V, LensController `replaceTaskCard` / `taskResultArrived` / `reshowLastKept`).
extension LensController: LensTaskCards {}

/// Patch M2 package C state and hooks for one conversation controller.
@MainActor
final class ConversationAddOns {
    /// C7: the card tools are removed from the live session (until the lens is back or a new session).
    var lensToolsRemoved = false
    /// s1025 r2: this call's tool catalog is known (its session.created listed tools, or a session.updated did since).
    var toolCatalogKnown = false
    /// C12: the camera permission flow.
    var camera = CameraPermissionFlow()
    var cameraTask: Task<Void, Never>?
    /// C12: the phone parked an open mic for the request (it reopens it after).
    var cameraParkedMic = false
    /// C12: when Meta AI was asked (a foreground check right after is ignored).
    var cameraRequestAt: Double?
    /// Patch M3: each camera flow start gets a number; a request that returns for an older flow is ignored.
    var cameraFlowSeq = 0
    /// C13: the ask-the-name line went out in this conversation (it stays until the conversation ends).
    var profileAskedThisConversation = false
    /// Patch M2 review (C2): lookups the wearer's turn cut off, waiting for that turn's transcript (or
    /// `DroppedToolRerun.decideWait`) before the phone re-runs them; a "never mind" drops them.
    var droppedReruns: [RealtimeFunctionCall] = []
    var droppedRerunItem: String?
    var droppedRerunTask: Task<Void, Never>?

    // Hooks (AppModel sets them; defaults keep the controller usable on its own).
    /// C12: Settings camera look is on (setting + dev flag + personal override).
    var cameraWanted: () -> Bool = { false }
    /// C12: the last silent permission check.
    var cameraPermission: () -> CameraPermission = { .unknown }
    /// C12: asks Meta AI (parked); returns the permission after the request.
    var requestCameraPermission: (() async -> CameraPermission)?
    /// Patch M3: a fresh silent permission check (the next look re-checks before asking Meta AI again).
    var recheckCameraPermission: (() async -> CameraPermission)?
    /// Patch M3: the app is in the front (Meta AI can only come to the front from there).
    var appIsActive: () -> Bool = { true }
    /// C12: whether the next call may carry `camera:"on"` (permission, setting, route ledger).
    var cameraForNextCall: () -> Bool = { false }
    /// C13: save the wearer's name in Settings › You.
    var saveProfileName: ((String) -> Void)?
    /// C13: the ask-the-name line went out (persisted once per install).
    var markProfileNameAsked: (() -> Void)?
    /// Patch M5 Step 6 (SPEC §5.4): the "Schedule: …" context line (`UpcomingSource.contextLine`); nil = none.
    var scheduleLine: ((Date) -> String?)?
    /// Track cal (s1023): the calendar frame per wearer turn (Critique B1, M10). Reset with the conversation.
    var calendar = CalendarTurnBook()
    /// Track cal: the calendar access line was said in this conversation (said once).
    var calendarAccessSaid = false
    /// s1025 quality (C1): when the phone last showed the calendar (full access, readable) in this conversation; a
    /// reply that denies the calendar within `CalendarDenial.window` of it is cut. Reset with the conversation.
    var calendarShownAt: Double?
    /// s1025 r2: the wearer turn whose `schedule` answer said a true limit (`CalendarDenial.honestLimit`): a reply on it
    /// is never cut as a calendar denial. Reset with the conversation.
    var calendarLimitTurn: Int?
    /// s1025 quality (A1): the silent-mic line was spoken in this conversation (said once; the lens and the phone say it
    /// on every episode). Reset with the conversation.
    var micSilenceSpoken = false
    /// Track cal: asks for calendar access with the app in front (`LensCalendarSource.requestAccessForAsk`); true when
    /// access is now full. nil = cannot ask here.
    var requestCalendarAccess: (() async -> Bool)?
    /// W2 leave-now L9 (docs/wave2/leave-now-design.md §4.1-§4.3): the voice path's hooks, set by AppModel (L11) from
    /// LeaveNowController. All nil: the conversation behaves exactly as before (no line, no card, every search runs).
    /// The latched "Leave:" line (`contextLine(includeTitle:now:)`); the Bool is includeTitle (Memory on and on the
    /// record). nil = no line.
    var leaveLine: ((Date, Bool) -> LeaveContextLine?)?
    /// The card he asks for, from the latched line (`askedCard(now:)`): the trip his words are matched against and the
    /// plan the model was given. nil = nothing ahead (or leave-now off).
    var leaveAskedCard: ((Date) -> LeaveAskedCard?)?
    /// L9 follow-up: the same card, read only (`latchedCard(now:)`): nothing is kept for the in-place update, so the claim
    /// query (+IntentChain `phoneIntentClaimant`), which may be asked at any moment, reads the trip ahead from it without
    /// moving which card a refresh changes. nil = nothing ahead (or leave-now off).
    var leaveLatchedCard: ((Date) -> LeaveAskedCard?)?
    /// Critique B11: a refresh for the ask (`refreshNow(trigger: .voiceAsk)`, bounded at 3.5 s, only for a plan more than
    /// 3 min old): the card moved in place, once; nil = no move.
    var leaveRefresh: (() async -> LeaveAskedCard?)?
    /// Design §4.3: the phone's answer to a `quick_search` (`searchAnswer(query:turnMatched:cardSent:)`): the query, this
    /// wearer turn asked a leave question, the leave card he asked for is on the lens.
    var leaveSearchAnswer: ((String, Bool, Bool) -> LeaveSearchAnswer)?
    /// The turn's leave question and the card he asked for (claimed before any await). Reset with the conversation.
    var leave = LeaveTurnBook()
    /// Wave 2 capture C8 (ConversationController+Capture.swift): the capture run, its claim book, the open Undo, the write
    /// waiting for the unlock and AppModel+Capture's hooks (C7's services). It lives on the controller and survives a
    /// renewal (critique B1); its hooks all nil: no capture can run.
    var capture = CaptureState()
    /// s1025 r2 (item 1): the server's VAD segment across the mic gate (ConversationController+SelfSpeech), and a phantom
    /// speech_stopped waiting for the response the server creates for it. Reset by every new call.
    var speechWindow = ServerSpeechWindow()
    var phantomStop: ServerSpeechWindow.Phantom?
    /// s1025 r2 (item 2): the facts each recent turn started with (an echo is judged by them), the items found to be
    /// Aster's own echo whose response has not been created yet, the response the reply words belong to, and the
    /// half-duplex hold after an echo (until; its length, shortened by tests). Reset with the conversation.
    var echoStarts: [(item: String, start: EchoGuard.Start)] = []
    var echoItems: [String] = []
    var replyResponseId: String?
    /// s1025 r2 fix-up: the first audible edge of the reply `replyResponseId` names (an echo starts within a second of it).
    var replyAudibleSince: (responseId: String, at: Double)?
    var echoHalfDuplexUntil: Double?
    var echoHalfDuplexHold: Double = EchoGuard.halfDuplexHold
    /// s1025 r2 re-check: when the last line let through as the wearer asking again landed (`EchoGuard.Verdict
    /// .askedAgain`); the line after it is judged without that exemption, so an echo cannot loop.
    var echoAskedAgainAt: Double?
    /// s1025 r3 (re-check 3): the input item and landing time of the wearer's line `lastUserUtterance` holds (the question
    /// of the turn right before a re-ask counts for longer, `EchoGuard.previousTurnWithin`).
    var lastWearerLine: (item: String?, at: Double)?
    /// s1025 r3 (T5): the last four replies as their `response.done` events left them (`EchoResay.Reply`: words, finished,
    /// a delivered result, a function call, the server's turn_detected cut), for a reply an echo cut. Reset with the
    /// conversation.
    var echoReplies: [EchoResay.Reply] = []
    /// Quality 25 Oct r3 landing: when the wearer last stopped Aster (a lens or band pinch, a spoken "stop"): a reply cut
    /// at its echo and audible before it is never said again (`EchoResay.decide`), as seam 4 has it for a phone line.
    var wearerStoppedAt: Double?
    /// int-next-2b check: an echo's reply cut while another reply still played, its made audio queued behind that reply
    /// on the server: cleared at the player's next drain (`echoReplyDrained`). Dropped by Stop and every new call.
    var echoClearAtDrain: String?
    /// s1025 r2 (item 4): the output route is the phone's own receiver or speaker (ConversationController+GlassesOnly):
    /// Aster's speech is muted and owed creates wait. While it is set, the live route is read again (at a reply's
    /// creation and once a second) so a missed route event never leaves Aster muted; `liveOutputTypes` stands in for
    /// AVAudioSession in hosted tests.
    var phoneSpeakerRoute = false
    var phoneSpeakerCheckedAt: Double?
    var liveOutputTypes: (() -> [String])?
    /// s1025 r2 (item 6): the current input port and the inputs the session lists (nil = AVAudioSession's own; hosted
    /// tests stand in for the glasses' route), and the current gate-open's silent-mic counts.
    var micInputRoute: (() -> (current: MicSilenceWatch.Input?, available: [MicSilenceWatch.Input]))?
    var micSilenceWindow = MicSilenceWindow()
    /// s1025 r2 (item 6): the silent mic's words for the lens's fault frame, until the mic opens again.
    var micFault: LensMicFault?
    /// s1025 r2 (item 7): the glasses' link down with no return (ConversationController+GlassesOnly), the wait before the
    /// phone says so (shortened by tests), and AppModel's Live Activity line for it.
    var glassesGone = GlassesGoneWatch()
    var glassesGoneAfter: Double = GlassesGoneWatch.noticeAfter
    var onGlassesGone: ((String) -> Void)?
    /// s1025 r3 (T2): the live route's input and output ports, for the glasses' own audio (nil = AVAudioSession's own;
    /// hosted tests stand in for the glasses), and when the tick last read them.
    var liveRoutePorts: (() -> [PortSnapshot])?
    var glassesAudioCheckedAt: Double?
    /// Quality 25 Oct r3 follow-up (gone): the wearer's own pause (`GlassesGoneWatch.wearerPauses`), kept apart from
    /// `closedAs`, which a call, Siri or other audio on top of it takes (`pauseMic`), until the mic opens or the wearer
    /// Talks (every start path is a Talk).
    var wearerPause: PauseCause?
}

extension ConversationController {
    var addOns: ConversationAddOns { tools.addOns }

    // MARK: C7 lens-down honesty

    /// I-C2: the lens availability changed (and on every new session). Removes / restores the card tools.
    /// `catalog` (Patch M2 review): the tool list to start from; nil = the current call's (`SessionToolCatalog`).
    /// The renewal hand-over passes the standby call's own list.
    func applyLensHonesty(reason: String, catalog override: [JSONValue]? = nil) {
        guard phase == .live, channelOpen, let lc = lensController else { return }
        let lost = LensOffNotice.lensLost(lc.availability)
        guard lost != addOns.lensToolsRemoved else { return }
        let catalog = override ?? SessionToolCatalog.shared.current
        guard !catalog.isEmpty else {
            if lost { log.log("lens_honesty", data: ["removed": false, "why": "no_catalog", "reason": .string(reason)]) }
            return
        }
        let tools = LensOffNotice.tools(catalog, lensLost: lost)
        do {
            try realtime.sendEvent(.sessionUpdate(session: ["tools": .array(tools)]))
        } catch {
            log.log("rt_send_error", data: ["type": "session.update", "error": .string(String(describing: error))])
            return
        }
        addOns.lensToolsRemoved = lost
        log.log("lens_honesty", data: ["removed": .bool(lost), "tools": .int(tools.count), "reason": .string(reason)])
    }

    /// A new session starts with the full tool list: re-apply the removal if the lens is still lost.
    func lensHonestySessionStarted() {
        addOns.lensToolsRemoved = false
        addOns.toolCatalogKnown = !SessionToolCatalog.shared.current.isEmpty
        applyLensHonesty(reason: "session")
    }

    /// s1025 r2: a `session.updated` arrived (RealtimeClient has added its tools to the call's catalog). The first one
    /// that fills a catalog session.created left empty logs where it came from (names only) and re-applies the lens-down
    /// removal, which had nothing to remove from. Later echoes change nothing (the catalog never shrinks).
    func lensHonestyCatalogUpdated() {
        let catalog = SessionToolCatalog.shared.current
        guard !addOns.toolCatalogKnown, !catalog.isEmpty else { return }
        addOns.toolCatalogKnown = true
        log.log("conv_session_tools", data: ["source": "session.updated",
                                             "tools": .array(catalog.compactMap { $0["name"]?.stringValue }.map { .string($0) })])
        applyLensHonesty(reason: "catalog")
    }

    // MARK: Phone lines

    /// One fixed phone line through the create gate (scripted: no tools). Into a live channel only.
    /// r2: `stillValid` is checked again just before the line goes (and as it starts).
    func sayPhoneLine(_ line: String?, reason: String, stillValid: (() -> ScriptedLineCause)? = nil) {
        guard let line, phase == .live, channelOpen else { return }
        tools.speak(line, reason: reason, stillValid: stillValid)
    }

    /// C10: "is the lens on?" answered by the phone (the model's own reply, if one started, is cancelled).
    /// r2: the line is said only while it still matches the display (it changed: the wearer asks again).
    func voiceLensStatus() {
        let availability = lensController?.availability ?? .lost(.lensOff)
        stopSpeaking(source: .voice)
        let line = LensStatusLine.line(availability)
        sayPhoneLine(line, reason: "lens_status", stillValid: { [weak self] in
            LensStatusLine.line(self?.lensController?.availability ?? .lost(.lensOff)) == line ? .holds : .gone
        })
    }

    /// C10: "turn the lens on" (contained phrase). V routes a lost / unavailable lens to K's deliberate
    /// Reconnect inside `showLens` (V13, I-K1); a hidden lens comes back as before.
    func voiceLensOn() {
        let available = lensController?.availability == .available
        // The model's own reply ("I can't turn the lens on") is cancelled; the phone says what it does.
        stopSpeaking(source: .voice)
        lensController?.showLens(source: .voice)
        // r2: "Bringing the display back." only while it is not back yet; "The display's on." only while it is.
        sayPhoneLine(available ? LensStatusLine.line(.available) : "Bringing the display back.", reason: "lens_status",
                     stillValid: { [weak self] in
                         (self?.lensController?.availability == .available) == available ? .holds : .gone
                     })
        scheduleContextUpdate()
    }
}

extension ConversationController {
    /// I-V2 / I-V3 when LensController adopts `LensTaskCards`.
    var lensTaskCards: LensTaskCards? {
        let object: AnyObject? = lensController
        return object as? LensTaskCards
    }

    /// I-K2 when the controller adopts `CallRenewing`.
    var callRenewing: CallRenewing? {
        let object: AnyObject = self
        return object as? CallRenewing
    }
}
