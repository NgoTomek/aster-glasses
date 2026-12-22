// ConversationController: the capture run (Wave 2 capture C8; docs/wave2/capture-design.md §2.3-§2.9 and §3 with its
// Critique B1, B4, M7, M11-M14, M16 and M17; the build plan's C8). App-only.
//
// "Aster, add this to my calendar": one photo, read, a card, ask or add, the write, Added with Undo. startCapture(_:origin:)
// starts it from C10's voice path (the phone-intent chain's capture entry and r2's declined path, below) and from the
// problem card's Retry; C11's capture_event answer starts its own (a photo, or an event from his words; at the end of the
// file), dormant until the server pins the tool. No button. With Add from camera off nothing of the voice path runs, and
// capture_event is refused with its line.
// - Identity (B1): a run is its id plus the conversation's epoch (bumped by beginConversationIfNeeded), never the
//   controller's generation, so a renewal swap mid-read keeps it. Only its camera stage holds a renewal off
//   (`blocksRenewal`, renewalFloorFree).
// - The camera (M16, M7): one camera stage, counted in lookStarts (the loop breaker). The voice state goes to Looking as a
//   look's does (`lookingTopic` is ""), so the lens's own clear on Looking parks a previous run's Add card: no
//   prepare-for-camera layer. A same-turn look is cancelled and the capture waits out the camera's 2 s gap; another camera
//   queues it once (C2's busy queue, `queued`). While this turn's capture owns the camera its look, Remember included, is
//   refused busy with no response (+Look). Pause, standby, End, a call, doff, fold, a route change and a late
//   not-addressed verdict stop the camera stage, as a look's; a read, once begun, goes on.
// - Decisions: C2's rules (the guard, the claim book, the busy queue, ask or add, the command gate, the timing, the lines)
//   and CaptureRunRules (a card leaving the lens, the problem cards, the write steps). CAP-1: one clear upcoming event with
//   the lens up goes in at once (the Added card with Undo is the confirmation); anything "?", several events or a
//   dateless reminder asks for a pinch. "Up" is a lens that takes a card now (the c8 fix-up: LensController.takesCardNow,
//   so never while its conversation reconnects); else the result is held for it (M12).
// - Cards: the reading card, the Add and pick cards and the Added card are capture cards (`e_` ids) through presentAppCard
//   with origin `.provider`: the result after a newer answer finishes (M13, leave-now's freshCardAge) and held up to 15 s
//   for the lens's return (M12). The one re-offer of a parked item goes through presentProactiveCard (it never restarts a
//   dismissed lens or covers a busy one). Problems are LensContent.problem, their Retry RetryTarget.capture (30 s). B4: a
//   pinch writes only on the run's own card, still the lens's; Cancel and Undo route by frame id (an Undo on a memory card
//   stays the memory's).
// - The write: C7's writer. Access is asked only where the writer can ask (Aster in front, unlocked); otherwise the item
//   waits on the phone with the one generic notice. A locked phone's write waits for the unlock (M11, C7's observer hook),
//   looked up first by the identifier its save returned. The c8 fix-up: it waits in the inbox as a locked item (sealed:
//   a relaunch keeps it; Dismiss on the phone cancels it), and Aster coming to the front with protected data available
//   finishes it too (an unlock while suspended brings no notification). After each add: the vault note (memory on, on
//   the record), a framed, title-free note to the model (no response) and the History card (title-free when private).
// - Off the record (design §8): at the ask or since (`captureOffRecord`: going off the record covers the whole
//   conversation, one-way): the event still goes in, but no vault note and no History card, and what it parks waits in RAM
//   only; setOffRecord's hook (`captureWentOffRecord`) takes the items this conversation already parked off the record too.
// - Lines (M14): only through r2's sayPhoneLine(_:reason: "voice_cmd:capture", stillValid:), each with its cause; never a
//   title, date or place; none in quiet mode, over the wearer, or within 60 s of side talk (the bridge's lastSideTalkAt).
// - Parking: an undecided item waits in C7's inbox when its card runs out, is replaced, loses the lens to a camera, he moves
//   on, or the lens is off; Cancel discards. Forget everything (AppModel+Capture's onWipe hook) drops the run, the queue,
//   the open Undo and the deferred write; a capture card cleared with reason forget_everything is dropped, never parked.
// - The phone (C9): Home's "To add" list adds, Dismisses and Undoes an item his tap decides (`captureAddFromPhone`,
//   `captureDismissFromPhone`, `captureUndoFromPhone`), and the notice's open asks once and adds the item waiting for the
//   access (`captureNoticeOpened`). They take no photo and start no capture: an add goes through the same writer and the
//   same finish (its Undo, the vault note; the Added card, the model's note, History and the line only in the conversation
//   it was parked in, while that is live). A card offering the item on the lens again gives way to the tap, so nothing is
//   written twice. The c9 fix-up: while Add from camera is off, none of them asks or writes anything.
// - The read (C11): on the capture route (POST /api/device/capture/read) while the session pins capture_event and Developer
//   › Capture reader is Auto, else on the live import route; a failed capture-route read is followed once by the import
//   route (a 403 or 404 means this server has none, remembered 30 min) while 10 s of the run's 40 s remain.
// The photo lives in memory only (never written, cached or logged) and is released after the read. Logs carry codes,
// counts and ms only (`capture_*`; `capture_done` is mirrored into the journal). Nothing here has run on the phone or the
// glasses.

import CoreGraphics
import Foundation

// MARK: - The run's state

/// Where a capture came from (`capture_start {origin}`).
enum CaptureOrigin: String, Equatable, Sendable {
    /// The wearer's phrase (the phone's voice path, C10).
    case voice
    /// The problem card's Retry pinch: a new photo for the same ask.
    case retry
    /// A parked item offered again on the lens (critique M12; CAP-3).
    case reoffer
    /// The c8 fix-up (critique M11): a write approved while the phone was locked, finished at an unlock with nothing of
    /// its run left in RAM (a relaunch): no conversation of its own.
    case unlock
    /// C9: his tap on Home's "To add" list, or on the notice: a waiting item added from the phone (no camera).
    case phone
    /// C11: the model's capture_event call (after the server update): a photo, or an event from his words.
    case tool
}

/// What a capture reads from Settings (C5's fields) and the phone (its clock setting and zone), at each step.
struct CaptureSettings: Equatable, Sendable {
    /// Settings › Personal › "Add from camera" (off in this build).
    var on: Bool
    var askFirst: CaptureAskFirst
    var alert: CaptureAlert
    var reader: CaptureReaderRoute
    var uses24h: Bool
    var zone: TimeZone

    init(on: Bool = false, askFirst: CaptureAskFirst = .whenUnsure, alert: CaptureAlert = .hourBefore,
         reader: CaptureReaderRoute = .auto, uses24h: Bool = true, zone: TimeZone = .current) {
        self.on = on
        self.askFirst = askFirst
        self.alert = alert
        self.reader = reader
        self.uses24h = uses24h
        self.zone = zone
    }

    init(_ x: ExperienceSettings, uses24h: Bool, zone: TimeZone) {
        self.init(on: x.captureCalendar, askFirst: x.captureAskFirst, alert: x.captureAlert, reader: x.captureReader,
                  uses24h: uses24h, zone: zone)
    }
}

/// One capture, from the ask to its outcome. Never holds the photo.
struct CaptureRun {
    let id: String
    /// The conversation it belongs to (`CaptureState.conversationEpoch` at the ask).
    let epoch: Int
    let want: CaptureWant
    let dayWords: String?
    let timeWords: String?
    let origin: CaptureOrigin
    /// The wearer turn it answers, and that turn's input item.
    let turn: Int
    let itemId: String?
    /// The conversation's clock and the wall clock at the ask.
    let askedAt: Double
    let askedWall: Date
    let offRecord: Bool
    var stage: CaptureRunStage
    /// It has waited once behind another camera (M7: queued once).
    var queuedOnce = false
    /// The capture card of this run on the lens now (reading, asking), its stage and an asking card's send time (C2's 15 s).
    var cardId: String?
    var cardStage: CaptureCard.Stage?
    var cardSentAt: Double?
    /// What the read found to add (the card's events) and the plan.
    var plan: CapturePlan?
    var events: [CaptureEvent] = []
    var more = 0
    /// M12: the result waits for the lens's return.
    var heldForLens = false
    /// Offered again from the inbox (it is still there until it is added or cancelled).
    var fromInbox = false
    /// The c11 fix-up (the skeptic's first should-fix): an add from his words decided before they were in (only the policy
    /// held the turn): it asks for his pinch, never goes in at once, so a late verdict can still withdraw it.
    var wordsUnheard = false
    /// Ask to the first result card (`capture_done.card_ms`).
    var cardMs: Double?
    var task: Task<Void, Never>?
    var slowTask: Task<Void, Never>?
    var holdTask: Task<Void, Never>?

    /// C11: a photo's, or his words' (capture_event's source words): what the notes to the model say.
    var source: CaptureSource { CaptureSource.of(events) }

    init(id: String, epoch: Int, want: CaptureWant, dayWords: String?, timeWords: String?, origin: CaptureOrigin, turn: Int,
         itemId: String?, askedAt: Double, askedWall: Date, offRecord: Bool, stage: CaptureRunStage) {
        self.id = id
        self.epoch = epoch
        self.want = want
        self.dayWords = dayWords
        self.timeWords = timeWords
        self.origin = origin
        self.turn = turn
        self.itemId = itemId
        self.askedAt = askedAt
        self.askedWall = askedWall
        self.offRecord = offRecord
        self.stage = stage
    }

    func cancelTasks() {
        task?.cancel()
        cancelSideTasks()
    }

    /// The "Still reading" card and the lens-return hold (the run's own task goes on).
    func cancelSideTasks() {
        slowTask?.cancel()
        holdTask?.cancel()
    }
}

/// What the last add wrote: its Undo (the Added card's, and "undo" by voice for 60 s).
struct CaptureAdded {
    let runId: String
    let want: CaptureWant
    /// What went in (the c8 fix-up: a decision's items written at the unlock join its add, under one Undo).
    var events: [CaptureEvent]
    var refs: [CaptureWriteRef]
    var noteIds: [UUID] = []
    /// When it went in (the voice Undo window counts from here).
    var at: Double
    /// The Added card while it is up.
    var cardId: String?
    /// C9: the conversation (epoch) it went in for (-1: none); an Undo from the phone tells only that one's model.
    var epoch = -1
    /// C10 (critique M8): the input item of his phrase, for a voice ask (RECENT CONVERSATION's entry); nil otherwise.
    /// C11: and for the model's capture_event call answering his turn.
    var askItemId: String?

    /// C11: a photo's, or his words'.
    var source: CaptureSource { CaptureSource.of(events) }
}

/// Critique M11: a write his pinch approved while the phone was locked, finished at the unlock. The c8 fix-up: the item
/// itself waits in the inbox (reason locked, sealed with the identifiers its locked saves returned), so a relaunch keeps it;
/// this is its run while the app runs (its conversation: the Added card, the line and the model's note when the unlock
/// comes in that one).
struct CaptureDeferredWrite {
    let run: CaptureRun
    /// He confirmed by voice ("Added." answers his words).
    let byVoice: Bool
}

/// The capture's state on one conversation controller (ConversationAddOns.capture). It survives renewals; its hooks are
/// AppModel+Capture's (C7's services). All hooks nil: no capture can run.
@MainActor
final class CaptureState {
    /// The run, from its camera stage on.
    var run: CaptureRun?
    /// A capture waiting for its camera (the 2 s gap, another camera, the silent permission check): the busy queue.
    var queued: CaptureRun?
    /// A previous run whose Add card is still up while a new run's Looking clears it; parked by that clear.
    var outgoing: CaptureRun?
    /// The first claimant of each wearer turn (C2).
    var book = CaptureBook()
    /// C10: a spoken short reply waiting for the model's verdict on its item (critique B5).
    var commandTask: Task<Void, Never>?
    /// C10: the item whose claim a late decline did not take (`captureKeepsClaimOnDecline`, logged once).
    var claimKeptItem: String?
    var lastAdded: CaptureAdded?
    /// The capture started the camera permission flow: a grant says "Camera's allowed. Ask me again." (no renewal).
    var awaitingCamera = false
    /// Bumped by every new conversation (beginConversationIfNeeded), never by a call swap.
    var conversationEpoch = 0
    /// The c8 fix-up: the runs of the writes waiting for the unlock, by id, while the app runs (their items wait in the
    /// inbox, locked, which is what the unlock writes: one dismissed there is never written).
    var deferredWrites: [String: CaptureDeferredWrite] = [:]
    /// The newest of them, if any.
    var deferred: CaptureDeferredWrite? { deferredWrites.values.max { $0.run.askedAt < $1.run.askedAt } }
    /// The unlock's writes are running (an unlock and an activation often come together: one pass at a time).
    var finishingDeferred = false
    /// C4's route memory: a 403 / 404 from the capture route means this server has none; the import route until then (C11).
    var routeMissingUntil: Double?
    /// When the capture's own camera stopped, or it cancelled a same-turn look (LookGuard's 2 s gap counts from here too).
    var cameraStoppedAt: Double?
    /// The access-off line is said once per conversation (its epoch).
    var accessLineEpoch: Int?
    /// The c8 fix-up: the conversations (epochs) that went off the record. It covers the whole conversation, so a run asked
    /// before it went off is off the record from then on (`captureOffRecord`), even once that conversation has ended.
    var offRecordEpochs: Set<Int> = []
    /// The conversation (epoch) each item still in the inbox was parked in: going off the record takes them along.
    var itemEpochs: [String: Int] = [:]
    /// M12's hold for the lens's return (shortened by tests).
    var lensReturnHold: Double = CaptureTiming.lensReturnHold
    /// C9: the item an add from the phone (Home's list, the notice) is writing: one at a time, and the lens offers it
    /// nowhere meanwhile.
    var phoneAdding: String?

    // Hooks (AppModel+Capture hands C7's services over).
    var takeStill: (@MainActor () async throws -> CapturedStill)?
    var read: (@MainActor (_ imageBase64: String, _ mime: String, _ jobId: UUID, _ at: Date) async throws -> JSONValue)?
    /// C11: the capture route's read (POST /api/device/capture/read), tried only while the session pins capture_event.
    var readCapture: (@MainActor (_ imageBase64: String, _ mime: String, _ jobId: UUID, _ at: Date,
                                  _ want: CaptureWant) async throws -> JSONValue)?
    var writer: (any CaptureWriting)?
    var inbox: CaptureInbox?
    var saveNote: (@MainActor (_ text: String, _ sourceConversation: UUID?) async -> MemorySaveOutcome)?
    var undoNote: (@MainActor (_ noteId: UUID) async -> Bool)?
    var postNotice: (@MainActor (_ want: CaptureWant) -> Void)?
    var settings: (@MainActor () -> CaptureSettings)?

    /// Critique B1: only the camera stage keeps a renewal from swapping.
    var blocksRenewal: Bool { run?.stage.blocksRenewal ?? false }
}

// MARK: - The controller

extension ConversationController {
    // MARK: State

    /// The capture's camera stage (Looking; the renewal floor; the look's busy rule).
    var captureCameraStage: Bool { addOns.capture.run?.stage == .camera }

    /// This wearer turn is the capture's (the phone claimed it, or a capture_event call owns it).
    var captureOwnsTurn: Bool { addOns.capture.book.owner(turn: wearerTurnCount) != nil }

    var captureSettings: CaptureSettings {
        addOns.capture.settings?() ?? CaptureSettings(experience, uses24h: Self.phoneUses24h, zone: .current)
    }

    /// The phone's clock setting (as buildContext reads it).
    static var phoneUses24h: Bool {
        !(DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current) ?? "H").contains("a")
    }

    /// The Looking card (the derived card or the state frame).
    static func isLookingFrame(_ id: String) -> Bool {
        id == LensFrames.lookingCardId || id == "state:" + StateWord.looking.rawValue
    }

    // MARK: The lens (critique B4)

    /// Called first by handle(lensAction:): a capture card's Add, Cancel, picks and Undo, and the Looking card's Cancel in
    /// the capture's camera stage, are the capture's, by frame id. True when the capture took it.
    func routeCaptureLensAction(_ action: LensAction, frameId: String, source: ActionSource) -> Bool {
        let captureFrame = frameId.hasPrefix(CaptureCard.idPrefix)
        switch action {
        case .add:
            captureDecision(.add, frameId: frameId, source: source)
        case .cancel where captureFrame || (captureCameraStage && Self.isLookingFrame(frameId)):
            cancelCapture(frameId: frameId, source: source.rawValue)
        case .choiceA where captureFrame, .choiceB where captureFrame:
            captureDecision(.pick(action == .choiceA ? 0 : 1), frameId: frameId, source: source)
        case .undo where captureFrame:
            Task { @MainActor in await self.captureUndo(source: source, frameId: frameId) }
        default:
            return false
        }
        return true
    }

    // MARK: Start

    /// Starts a capture (C10's voice path, the problem card's Retry; C11's tool starts its own). A voice ask claims its turn first,
    /// before any await (cal B1; C10's decision has claimed it already): one capture per turn, and a turn a capture_event
    /// call already owns stays the tool's.
    func startCapture(_ intent: CaptureIntent, origin: CaptureOrigin) {
        let capture = addOns.capture
        let turn = wearerTurnCount
        let itemId = currentTurnUtterance?.itemId ?? currentInputItemId
        if origin == .voice {
            switch capture.book.owner(turn: turn) {
            case .tool?:
                log.log("capture_refused", data: ["reason": "tool_owned", "origin": .string(origin.rawValue)])
                return
            case .phone?:
                if [capture.queued, capture.run].contains(where: { $0?.turn == turn && $0?.origin == .voice }) { return }
            case nil:
                _ = capture.book.claimForPhone(turn: turn, itemId: itemId)
            }
        }
        capture.awaitingCamera = false
        // M16 (the P0 path): the same turn's look is cancelled: one camera; its 2 s gap is waited out below.
        if let look, let item = itemId ?? turnSpeechItemId, look.turnItemId == item {
            if look.stage != .draining { capture.cameraStoppedAt = now }
            cancelLook(source: "capture")
        }
        let run = CaptureRun(id: CaptureCard.idPrefix + "run_" + String(UUID().uuidString.prefix(8)).lowercased(),
                             epoch: capture.conversationEpoch, want: intent.want, dayWords: intent.dayWords,
                             timeWords: intent.timeWords, origin: origin, turn: turn, itemId: itemId, askedAt: now,
                             askedWall: Date(), offRecord: offRecord, stage: .queued)
        beginCaptureRun(run)
    }

    /// The problem card's Retry (ToolRouter.retryFailed): a new photo for the same ask.
    func toolRouterRetryCapture(want: CaptureWant, dayWords: String?, timeWords: String?) {
        startCapture(CaptureIntent(want: want, referent: .physical, dayWords: dayWords, timeWords: timeWords, form: "retry"),
                     origin: .retry)
    }

    /// Critique M7: this turn's capture owns the camera: its look is refused busy, and no response follows (+Look).
    func captureSameTurnLook(callId: String) -> LookDispatch {
        log.log("look_refused", data: ["call_id": .string(callId), "reason": "busy", "capture": true])
        return LookDispatch(output: LookGuard.refusedOutput(.busy), started: false, speak: false)
    }

    /// C2's guard: the setting, a memo, LookGuard rules 1-8, a capture running; too soon after a camera stop waits out the
    /// gap, another camera queues it once (M7); then the silent permission check (rule 9) and the camera stage.
    private func beginCaptureRun(_ candidate: CaptureRun) {
        let input = captureGuardInput(candidate)
        if let block = CaptureGuard.evaluateBeforePermission(input) {
            if let wait = CaptureGuard.wait(for: block, input: input, askedAt: candidate.askedAt, queuedBefore: candidate.queuedOnce),
               wait != .refuse, now - candidate.askedAt < CaptureTiming.busyQueueMax {
                queueCapture(candidate, wait: wait)
            } else {
                refuseCapture(candidate, block)
            }
            return
        }
        var run = candidate
        run.stage = .queued
        let id = run.id
        addOns.capture.queued = run
        addOns.capture.queued?.task = Task { @MainActor [weak self] in
            guard let self else { return }
            let permission = await self.captureCameraPermission()
            guard let queued = self.addOns.capture.queued, queued.id == id, !Task.isCancelled else { return }
            self.addOns.capture.queued = nil
            var input = self.captureGuardInput(queued)
            input.look.permission = permission
            if let block = CaptureGuard.evaluate(input) {
                // C10: a camera that stopped (or started) while the check ran is M7's wait too, never a refusal in silence.
                if let wait = CaptureGuard.wait(for: block, input: input, askedAt: queued.askedAt, queuedBefore: queued.queuedOnce),
                   wait != .refuse, self.now - queued.askedAt < CaptureTiming.busyQueueMax {
                    self.queueCapture(queued, wait: wait)
                } else {
                    self.refuseCapture(queued, block)
                }
                return
            }
            self.enterCaptureCamera(queued)
        }
    }

    /// The capture's guard input: the look's rules from the same state (`lookGuardInput`), with the capture's own camera.
    private func captureGuardInput(_ run: CaptureRun) -> CaptureGuardInput {
        let capture = addOns.capture
        var look = lookGuardInput(origin: run.origin == .retry ? CaptureGuard.retryOrigin : .wearerVoice)
        // The capture's camera is its own hook (AppModel+Capture's takeStill), not the look's `camera`.
        look.cameraFlag = experience.flagGlassesCamera && capture.takeStill != nil
        // Its own camera stage is "a capture running" (C2's line), never another camera.
        look.lookInFlight = self.look != nil || (camera?.inFlight == true && !captureCameraStage)
        if let stop = capture.cameraStoppedAt { look.lastCameraStopAt = max(look.lastCameraStopAt ?? stop, stop) }
        var busy = false
        if let queued = capture.queued, queued.id != run.id { busy = true }
        if let other = capture.run, other.id != run.id, [.camera, .reading, .writing].contains(other.stage) { busy = true }
        return CaptureGuardInput(captureOn: captureSettings.on, memoActive: memo != nil, captureRunning: busy, look: look)
    }

    /// Rule 9, silently: the camera's own check, or with no camera here the last silent one.
    private func captureCameraPermission() async -> CameraPermission {
        if let camera { return await camera.checkPermission() }
        return addOns.cameraPermission()
    }

    /// M7: wait out the gap after a camera stop, or queue once behind another camera (within 8 s of the ask), then try again.
    private func queueCapture(_ candidate: CaptureRun, wait: CaptureWait) {
        var run = candidate
        run.stage = .queued
        if case .queue = wait { run.queuedOnce = true }
        let id = run.id
        log.log("capture_queued", data: ["id": .string(id), "wait": .string(Self.waitName(wait))])
        addOns.capture.queued = run
        addOns.capture.queued?.task = Task { @MainActor [weak self] in
            guard let self else { return }
            switch wait {
            case .runAfter(let seconds):
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            case .queue(let until):
                while !Task.isCancelled, self.look != nil || self.camera?.inFlight == true, self.now < until {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                let stop = [self.camera?.lastStopAt, self.addOns.capture.cameraStoppedAt].compactMap { $0 }.max() ?? self.now
                if let start = CaptureBusyQueue(askedAt: run.askedAt).startAt(cameraStoppedAt: stop), start > self.now {
                    try? await Task.sleep(nanoseconds: UInt64((start - self.now) * 1_000_000_000))
                }
            case .refuse:
                break
            }
            guard let queued = self.addOns.capture.queued, queued.id == id, !Task.isCancelled else { return }
            self.addOns.capture.queued = nil
            self.beginCaptureRun(queued)
        }
    }

    private static func waitName(_ wait: CaptureWait) -> String {
        switch wait {
        case .runAfter: return "gap"
        case .queue: return "camera"
        case .refuse: return "refuse"
        }
    }

    /// A refusal: the busy and off lines, the look's own card and line for its rules, the Meta AI flow for the permission;
    /// a memo, silence.
    private func refuseCapture(_ run: CaptureRun, _ block: CaptureBlock) {
        let capture = addOns.capture
        log.log("capture_refused", data: ["reason": .string(block.code), "origin": .string(run.origin.rawValue)])
        let lensUp = lensController?.availability == .available
        switch block {
        case .captureOff:
            captureSay(.captureOff, lensUp: lensUp, cause: { .holds })
        case .memo:
            break
        case .busy:
            captureSay(.stillReading, lensUp: lensUp, cause: { [weak self] in
                guard let run = self?.addOns.capture.run else { return .gone }
                return run.stage == .camera || run.stage == .reading ? .holds : .gone
            })
        case .look(.busy), .look(.tooSoon):
            captureSay(.cameraBusy, lensUp: lensUp, cause: { .holds })
        case .look(.permission):
            // Rule 9: the existing Meta AI flow; a grant never restarts the capture by itself (cameraFlowResolved).
            if addOns.camera.phase == .idle { capture.awaitingCamera = true }
            startCameraFlow(question: nil, announce: true, source: "capture")
        case .look(let refusal):
            let problem = LookProblems.forRefusal(refusal)
            let shown = showCaptureLookProblem(problem.lens, retry: nil)
            // The c8 fix-up (the skeptic's nit e): as a camera failure's, the line only when no card says it; and never the
            // look's "I'll look when your call ends." for a held camera: nothing restarts a capture afterwards.
            if let line = problem.line, !shown, refusal != .held { captureSayWords(line, cause: { .holds }) }
        }
        endCapture(run, .refused, why: block.code)
    }

    // MARK: The camera stage

    /// One camera stage (M16, M7): counted in lookStarts, the voice state Looking (the lens's clear on Looking takes a previous
    /// run's Add card, and that clear parks it), the model told title-free (M17).
    private func enterCaptureCamera(_ candidate: CaptureRun) {
        let capture = addOns.capture
        var run = candidate
        run.stage = .camera
        if let previous = capture.run {
            previous.cancelTasks()
            if previous.stage == .deciding, previous.cardId != nil {
                if let older = capture.outgoing { parkCapture(older, .superseded) }
                capture.outgoing = previous
            } else if previous.stage == .deciding {
                parkCapture(previous, .superseded)
            }
        }
        capture.run = run
        capture.awaitingCamera = false
        let t = now
        lookStarts.append(t)
        lookStarts.removeAll { t - $0 >= LookGuard.loopWindowSeconds }
        // C11: a capture_event call's own output ("started") told the model; the note would come before that output.
        if run.origin != .tool, phase == .live, channelOpen { tools.inject(CaptureMessage.claimNote(want: run.want)) }
        log.log("capture_start", data: ["id": .string(run.id), "origin": .string(run.origin.rawValue), "source": "camera",
                                        "want": .string(run.want.rawValue), "lens_parked": .bool(capture.outgoing != nil)])
        let id = run.id
        capture.run?.task = Task { @MainActor [weak self] in await self?.runCapture(id: id) }
        refreshVoiceState()
    }

    /// The camera, then the read: the run lives by its id (B1), never the controller's generation.
    private func runCapture(id: String) async {
        let capture = addOns.capture
        func alive() -> Bool { capture.run?.id == id && !Task.isCancelled }
        // Let the preamble finish playing and the route settle, as a look does.
        let drainStart = now
        while alive(), realtime.playoutActive, now - drainStart < LookTimeline.drainMax {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let settle = LookTimeline.routeSettleRemaining(routeSince: routeSettledFrom, now: now)
        if settle > 0, alive() { try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000)) }
        guard alive() else { return }
        guard let takeStill = capture.takeStill else {
            failCaptureCamera(id: id, .internalError)
            return
        }
        let began = now
        var still: CapturedStill?
        do {
            still = try await takeStill()
        } catch {
            capture.cameraStoppedAt = now
            guard alive() else { return }   // cancelled: the cancel took care of it
            let failure = (error as? LookCaptureError)?.failure ?? (error is CancellationError ? .cancelled : .internalError)
            if failure == .cancelled {
                // Stopped from elsewhere (the run itself was not cancelled): the camera stage ends, silently.
                cancelCaptureCamera(reason: "camera_cancelled")
                return
            }
            failCaptureCamera(id: id, failure)
            return
        }
        capture.cameraStoppedAt = now
        guard alive() else { return }
        log.log("capture_still", data: ["id": .string(id), "src": .string(still?.source.rawValue ?? ""),
                                        "ms": .double(((now - began) * 1000).rounded())])
        capture.run?.stage = .reading
        refreshVoiceState()
        // A previous Add card the Looking never cleared (it was not the lens's card any more) waits on the phone too.
        if let outgoing = capture.outgoing {
            capture.outgoing = nil
            parkCapture(outgoing, .superseded)
        }
        await presentReadingCard(id: id, slow: false)
        capture.run?.slowTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(CaptureTiming.stillReadingAfter * 1_000_000_000))
            guard let self, !Task.isCancelled, let run = self.addOns.capture.run, run.id == id, run.stage == .reading,
                  run.cardStage == .reading, run.cardId != nil else { return }
            await self.presentReadingCard(id: id, slow: true)
        }
        // The upload copy: ≤ 2,048 px, q0.85, no metadata (ImportImaging), made off the main actor. RAM only: the photo is
        // released as soon as the copy is made, and the copy as soon as it is read.
        var upload = await Self.captureUpload(still)
        still = nil
        guard alive() else { return }
        guard upload != nil else {
            log.log("capture_read", data: ["id": .string(id), "status": "failed", "code": "encode"])
            await captureReadProblem(id: id, .unreadable)
            return
        }
        let answer = await readCaptureUpload(id: id, image: upload ?? "")
        upload = nil
        guard alive(), let answer else { return }
        await planCapture(id: id, json: answer.json, route: answer.route)
    }

    /// The photo's upload copy, base64 (nil when it cannot be encoded). The photo never leaves memory.
    private static func captureUpload(_ still: CapturedStill?) async -> String? {
        guard let still else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> String? in
            let jpeg = still.jpeg.flatMap { ImportImaging.uploadJPEG($0) } ?? still.image.flatMap { ImportImaging.uploadJPEG($0) }
            return jpeg?.base64EncodedString()
        }.value
    }

    /// A camera failure: the look's own problem card and line (Retry where the look offers Try again), nothing read.
    private func failCaptureCamera(id: String, _ failure: CameraFailure) {
        guard let run = addOns.capture.run, run.id == id else { return }
        addOns.capture.run = nil
        refreshVoiceState()
        log.log("capture_camera_failed", data: ["id": .string(id), "code": .string(failure.rawValue)])
        let problem = LookProblems.forFailure(failure)
        var retry: RetryTarget?
        if case .card(_, _, _, true) = problem.lens { retry = .capture(want: run.want, dayWords: run.dayWords, timeWords: run.timeWords) }
        let shown = showCaptureLookProblem(problem.lens, retry: retry)
        if let line = problem.line, !shown { captureSayWords(line, cause: { .holds }) }
        if phase == .live, channelOpen { tools.inject(CaptureMessage.failedNote(want: run.want)) }
        restoreOutgoingIfStillUp()
        endCapture(run, .failed, why: failure.rawValue)
    }

    // MARK: The read

    /// The one read (C11: on the capture route while the session pins capture_event and Developer › Capture reader is Auto,
    /// else on the live import route; no probe, critique M16): the server's answer and the route that gave it, or nil after
    /// a failure (its problem card is up) or a cancel. A failed capture-route read is followed once by the import route
    /// (CaptureReadRouting: a 403 or 404 means this server has none, remembered 30 min) while 10 s of the run's 40 s remain;
    /// the import read then gets what is left of them, at most its own 25 s.
    private func readCaptureUpload(id: String, image: String) async -> (json: JSONValue, route: CaptureReadRoute)? {
        let capture = addOns.capture
        guard let run = capture.run, run.id == id else { return nil }
        let pinned = CaptureReadRouting.capturePinned(SessionToolCatalog.shared.current) && capture.readCapture != nil
        var route = CaptureReadRouting.first(capturePinned: pinned, reader: captureSettings.reader,
                                             missingUntil: capture.routeMissingUntil, now: now)
        var deadline = CaptureReadRouting.deadline(route)
        log.log("capture_route", data: ["id": .string(id), "route": .string(route.rawValue), "pinned": .bool(pinned)])
        while true {
            let started = now
            do {
                let json = try await readCaptureOnce(route: route, image: image, run: run, deadline: deadline)
                log.log("capture_read", data: ["id": .string(id), "route": .string(route.rawValue), "status": "ok",
                                               "ms": .double(((now - started) * 1000).rounded()), "upload_bytes": .int(image.utf8.count)])
                return (json, route)
            } catch {
                guard capture.run?.id == id, !Task.isCancelled else { return nil }
                let failure = (error as? AsterAPIError).map { CaptureReadFailure(status: $0.status, code: $0.code, requiresRepair: $0.requiresRepair) }
                    ?? CaptureReadFailure(status: 0, code: "transport")
                log.log("capture_read", data: ["id": .string(id), "route": .string(route.rawValue), "status": "failed",
                                               "code": .string(failure.code), "http": .int(failure.status),
                                               "ms": .double(((now - started) * 1000).rounded()), "upload_bytes": .int(image.utf8.count)])
                let remaining = CaptureTiming.wholeRun - (now - run.askedAt)
                let next = CaptureReadRouting.afterFailure(route, failure, remaining: remaining, now: now)
                if let until = next.missingUntil { capture.routeMissingUntil = until }
                guard next.step == .importNow else {
                    await captureReadProblem(id: id, .readFailed)
                    return nil
                }
                route = .import
                deadline = min(CaptureReadRouting.deadline(.import), remaining)
                log.log("capture_route", data: ["id": .string(id), "route": "import", "fallback": true,
                                                "remembered": .bool(next.missingUntil != nil)])
            }
        }
    }

    /// One read on `route` (C7's import read, or C11's capture route), cancelled at its deadline or with the run.
    private func readCaptureOnce(route: CaptureReadRoute, image: String, run: CaptureRun, deadline: Double) async throws -> JSONValue {
        let askedWall = run.askedWall
        let want = run.want
        let reading = Task { @MainActor [weak self] () throws -> JSONValue in
            guard let capture = self?.addOns.capture else { throw CancellationError() }
            switch route {
            case .capture:
                guard let read = capture.readCapture else { throw CancellationError() }
                return try await read(image, "image/jpeg", UUID(), askedWall, want)
            case .import:
                guard let read = capture.read else { throw CancellationError() }
                return try await read(image, "image/jpeg", UUID(), askedWall)
            }
        }
        let timer = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0, deadline) * 1_000_000_000))
            reading.cancel()
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await reading.value
        } onCancel: {
            reading.cancel()
        }
    }

    /// The answer, parsed for its route (C4: the capture route's own answer, or the import route's mapped), dated (C3) and
    /// planned: a problem card, or the result.
    private func planCapture(id: String, json: JSONValue, route: CaptureReadRoute) async {
        let capture = addOns.capture
        guard let run = capture.run, run.id == id else { return }
        let settings = captureSettings
        let mapped: CaptureReadResult
        switch route {
        case .capture:
            guard let read = CaptureResponseParser.parse(json) else {
                log.log("capture_read", data: ["id": .string(id), "route": "capture", "status": "failed", "code": "invalid_response"])
                await captureReadProblem(id: id, .readFailed)
                return
            }
            mapped = read
        case .import:
            guard let parsed = ImportResponseParser.parse(json) else {
                log.log("capture_read", data: ["id": .string(id), "route": "import", "status": "failed", "code": "invalid_response"])
                await captureReadProblem(id: id, .readFailed)
                return
            }
            mapped = CaptureImportMapping.result(from: parsed, want: run.want,
                                                 today: CaptureClock.wall(run.askedWall, zone: settings.zone).day)
        }
        var mappedLog: [String: JSONValue] = ["id": .string(id), "route": .string(route.rawValue), "events": .int(mapped.events.count),
                                              "more": .int(mapped.more), "quality": .string(mapped.quality),
                                              "doc_kind": .string(mapped.docKind), "mapped_from": .string(mapped.mappedFrom)]
        if let model = mapped.readerModel { mappedLog["reader_model"] = .string(model) }
        if let ms = mapped.readerMs { mappedLog["reader_ms"] = .int(ms) }
        log.log("capture_mapped", data: mappedLog)
        if let problem = mapped.problem {
            await captureReadProblem(id: id, problem)
            return
        }
        let events = CaptureDateResolver.resolve(mapped.events, now: run.askedWall, zone: settings.zone, wearerDay: run.dayWords,
                                                 wearerTime: run.timeWords)
        let plan = CapturePlanner.plan(events, want: run.want)
        let hedges = Set(events.flatMap(\.hedges)).map(\.rawValue).sorted()
        log.log("capture_resolve", data: ["id": .string(id), "events": .int(events.count), "upcoming": .int(plan.upcoming),
                                          "passed": .int(events.filter(\.passed).count), "hedged": .bool(plan.hedged),
                                          "hedges": .array(hedges.map { .string($0) }),
                                          "wearer_day": .bool(run.dayWords != nil), "wearer_time": .bool(run.timeWords != nil)])
        if case .problem(let problem) = plan {
            await captureReadProblem(id: id, problem)
            return
        }
        capture.run?.plan = plan
        capture.run?.events = plan.events
        if case .choose(_, let more) = plan { capture.run?.more = more }
        capture.run?.stage = .deciding
        capture.run?.slowTask?.cancel()
        await presentCaptureResult(id: id)
    }

    /// F2: "Reading the date" (an `e_` card: its Hide and Cancel route by id), "Still reading" once the read is slow.
    private func presentReadingCard(id: String, slow: Bool) async {
        let capture = addOns.capture
        guard let run = capture.run, run.id == id, run.stage == .reading, lensController?.availability == .available else { return }
        let settings = captureSettings
        let card = CaptureCard.reading(want: run.want, since: run.askedWall, slow: slow,
                                       in: CaptureCard.Context(now: Date(), zone: settings.zone, uses24h: settings.uses24h))
        capture.run?.cardId = nil
        let result = await sendCaptureCard(card, runId: id)
        guard capture.run?.id == id, capture.run?.stage == .reading, result.sent, let cardId = result.cardId else { return }
        capture.run?.cardId = cardId
        capture.run?.cardStage = .reading
    }

    /// No date, unreadable, passed, a timetable, a failed read: the problem card (Retry for a new photo where it can help),
    /// its line only with the lens away, and a note to the model.
    private func captureReadProblem(id: String, _ problem: CaptureProblem) async {
        let capture = addOns.capture
        guard let run = capture.run, run.id == id else { return }
        run.cancelSideTasks()
        capture.run = nil
        let settings = captureSettings
        let card = CaptureProblemCopy.card(problem, thisYear: CaptureClock.wall(Date(), zone: settings.zone).day.year)
        let retry: RetryTarget? = card.retry ? .capture(want: run.want, dayWords: run.dayWords, timeWords: run.timeWords) : nil
        let live = captureConversationLive(run)
        let shown = live ? await showCaptureProblem(card, retry: retry) : false
        log.log("capture_card", data: ["id": .string(id), "stage": "problem", "reason": .string(problem.code), "sent": .bool(shown)])
        if live {
            if phase == .live, channelOpen { tools.inject(CaptureMessage.failedNote(want: run.want)) }
            captureSay(CaptureProblemCopy.moment(problem), lensUp: shown, cause: { .holds })
        }
        endCapture(run, .failed, why: problem.code)
    }

    // MARK: The result (critique M12, M13; CAP-1)

    /// The result after a newer answer finishes (M13: up to 10 s, else it waits on the phone), and only on the lens (M12:
    /// held up to 15 s for its return); ask or add is decided then, with the lens up.
    private func presentCaptureResult(id: String) async {
        let capture = addOns.capture
        var waited = 0.0
        pacing: while true {
            guard let run = capture.run, run.id == id, run.stage == .deciding, !Task.isCancelled else { return }
            guard captureConversationLive(run) else {
                parkCapture(run, .noConversation)
                return
            }
            // The c8 fix-up: a lens that takes a card now (available, and not reconnecting, offline or mic-lost), so a
            // clear event never goes in with no Added card (CAP-1: he always sees what went in).
            guard captureLensReady else {
                holdCaptureForLens(id: id)
                return
            }
            let newerCard = toolRouterCurrentCard().flatMap { $0.id == run.cardId ? nil : lensController?.freshCardAge }
            switch CapturePresentTiming.decide(askTurn: run.turn, currentTurn: wearerTurnCount,
                                               newerAnswerActive: responseActive || asterSpeaking, newerCardAge: newerCard,
                                               waited: waited) {
            case .present:
                break pacing
            case .wait:
                try? await Task.sleep(nanoseconds: 250_000_000)
                waited += 0.25
            case .park:
                parkCapture(run, .newTopic)
                return
            }
        }
        guard let run = capture.run, run.id == id, let plan = run.plan else { return }
        let settings = captureSettings
        let decision = CaptureAskOrAdd.decide(CaptureAskOrAddInput(askFirst: settings.askFirst, want: run.want, source: run.source,
                                                                   upcoming: plan.upcoming, hedged: plan.hedged,
                                                                   hasDate: plan.hasDate, lensUp: true, heard: !run.wordsUnheard))
        log.log("capture_decide", data: ["id": .string(id), "decision": .string(decision.rawValue)])
        switch decision {
        case .addNow:
            capture.run?.stage = .writing
            await writeCapture(id: id, events: run.events, byVoice: false)
        case .ask:
            await presentAskingCard(id: id)
        }
    }

    /// M12: the lens is away (or takes no card: its conversation reconnecting) when the result is ready: held for its
    /// return (`captureLensAvailable`, and a check every 250 ms: a reconnect ends with no availability change), else it
    /// waits on the phone and the phone says so.
    private func holdCaptureForLens(id: String) {
        let capture = addOns.capture
        guard let run = capture.run, run.id == id, !run.heldForLens else { return }
        capture.run?.heldForLens = true
        let until = now + capture.lensReturnHold
        log.log("capture_card", data: ["id": .string(id), "stage": "held", "reason": "lens_away"])
        capture.run?.holdTask = Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, !Task.isCancelled, let run = self.addOns.capture.run, run.id == id, run.heldForLens else { return }
                guard self.now < until else {
                    self.parkCapture(run, .lensOff, sayOnPhone: true)
                    return
                }
                if self.captureLensReady {
                    self.resumeHeldCapture(id: id)
                    return
                }
            }
        }
    }

    /// The lens takes a card again: the held result goes up (ask or add is decided then).
    private func resumeHeldCapture(id: String) {
        let capture = addOns.capture
        guard let run = capture.run, run.id == id, run.stage == .deciding, run.heldForLens else { return }
        capture.run?.heldForLens = false
        capture.run?.holdTask?.cancel()
        capture.run?.task = Task { @MainActor [weak self] in await self?.presentCaptureResult(id: id) }
    }

    /// The c8 fix-up: the lens takes a card right now (LensController.takesCardNow: available, and its conversation in a
    /// voice state readyForCard accepts), and no probe holds it.
    private var captureLensReady: Bool { !lensHeldByProbe && lensController?.takesCardNow == true }

    /// The Add card (one event, or an undated reminder) or the pick card (2-3), waiting for his pinch.
    private func presentAskingCard(id: String) async {
        let capture = addOns.capture
        guard let run = capture.run, run.id == id, let card = askingCard(run) else { return }
        capture.run?.cardId = nil
        let result = await sendCaptureCard(card, runId: id)
        guard let current = capture.run, current.id == id, current.stage == .deciding else { return }
        guard result.sent, let cardId = result.cardId else {
            parkCapture(current, .lensOff, sayOnPhone: true)
            return
        }
        noteAskingCard(id: id, cardId: cardId, stage: card.stage)
    }

    private func askingCard(_ run: CaptureRun) -> CaptureCard? {
        let settings = captureSettings
        let context = CaptureCard.Context(now: Date(), zone: settings.zone, uses24h: settings.uses24h)
        switch run.plan {
        case .confirm(let event)?, .undated(let event)?:
            return .confirm(event, want: run.want, in: context, target: addOns.capture.writer?.target(run.want))
        case .choose(let events, let more)?:
            return .choose(events, more: more, want: run.want, in: context)
        case .problem?, nil:
            return nil
        }
    }

    private func noteAskingCard(id: String, cardId: String, stage: CaptureCard.Stage) {
        let capture = addOns.capture
        guard capture.run?.id == id else { return }
        capture.run?.cardId = cardId
        capture.run?.cardStage = stage
        capture.run?.cardSentAt = now
        if capture.run?.cardMs == nil, let asked = capture.run?.askedAt { capture.run?.cardMs = ((now - asked) * 1000).rounded() }
    }

    /// A capture card through presentAppCard (origin `.provider`, its own rail, an `e_` id).
    private func sendCaptureCard(_ card: CaptureCard, runId: String) async -> LensToolResult {
        guard let lc = lensController, !lensHeldByProbe else { return .notSent(.lensOff) }
        let content = LensContent.capture(card)
        let result = await lc.presentAppCard(content, rail: card.rail(voiceState.stateWord ?? .micOff), origin: .provider)
        if result.sent { lastCardLines = CardText.lines(of: content) }
        log.log("capture_card", data: ["id": .string(runId), "stage": .string(card.stage.rawValue), "items": .int(card.items.count),
                                       "more": .int(card.more), "notice": .bool(card.notice != nil), "sent": .bool(result.sent),
                                       "reason": result.reason.map { .string($0.rawValue) } ?? .null])
        scheduleContextUpdate()
        return result
    }

    /// The lens came back (`.availabilityChanged`): a result held for it goes up; otherwise the newest parked item comes back
    /// once, within 10 min, into a live conversation (CAP-3).
    func captureLensAvailable() {
        guard lensController?.availability == .available else { return }
        let capture = addOns.capture
        if let run = capture.run, run.stage == .deciding, run.heldForLens {
            // Not ready yet (its conversation still reconnecting): the hold keeps checking.
            if captureLensReady { resumeHeldCapture(id: run.id) }
            return
        }
        reofferParkedCapture()
    }

    /// Critique M12 (CAP-3): the newest parked item, once, as a card nobody asked for just now (presentProactiveCard: it
    /// never restarts a dismissed lens or covers a busy one).
    private func reofferParkedCapture() {
        let capture = addOns.capture
        guard capture.run == nil, capture.queued == nil, capture.phoneAdding == nil, phase == .live, captureSettings.on,
              let inbox = capture.inbox, let item = inbox.reofferCandidate() else { return }
        let plan = CapturePlanner.plan(item.captureEvents, want: item.want)
        if case .problem = plan { return }
        var run = CaptureRun(id: item.id, epoch: capture.conversationEpoch, want: item.want, dayWords: nil, timeWords: nil,
                             origin: .reoffer, turn: wearerTurnCount, itemId: nil, askedAt: now, askedWall: Date(),
                             offRecord: item.offRecord, stage: .deciding)
        run.plan = plan
        run.events = plan.events
        if case .choose(_, let more) = plan { run.more = more }
        run.fromInbox = true
        guard let card = askingCard(run), let lc = lensController else { return }
        capture.run = run
        let id = run.id
        capture.run?.task = Task { @MainActor [weak self] in
            guard let self else { return }
            let content = LensContent.capture(card)
            let outcome = await lc.presentProactiveCard(content, rail: card.rail(self.voiceState.stateWord ?? .micOff), origin: .provider,
                                                        stillWanted: { [weak self] in self?.addOns.capture.run?.id == id })
            // The c8 fix-up (the skeptic's nit g): it went up, so it was offered, even when a new capture took the run while
            // the card was on its way (that capture parked it again): never a second time.
            if case .sent = outcome { inbox.markReoffered(id: id) }
            guard self.addOns.capture.run?.id == id else { return }
            guard case .sent(let cardId) = outcome else {
                self.addOns.capture.run = nil   // still on the phone, offered at the next return
                return
            }
            self.lastCardLines = CardText.lines(of: content)
            self.noteAskingCard(id: id, cardId: cardId, stage: card.stage)
            self.log.log("capture_card", data: ["id": .string(id), "stage": .string(card.stage.rawValue), "sent": true,
                                                "reoffer": true])
            self.scheduleContextUpdate()
        }
    }

    // MARK: Decisions (critique B4)

    /// Add, a pick, all or Cancel on the run's card. A pinch counts only on the run's own card while it is still the lens's
    /// (B4; the choicePick rule); a spoken one only with C10's command gate saying run (B5).
    func captureDecision(_ command: CaptureCommand, frameId: String?, source: ActionSource,
                         gate: CaptureCommandGate.Decision? = nil) {
        let capture = addOns.capture
        var data: [String: JSONValue] = ["action": .string(command.code), "source": .string(source.rawValue)]
        if source == .voice, gate != .run {
            data["dropped"] = true
            log.log("capture_pinch", data: data)
            return
        }
        guard let run = capture.run, run.stage == .deciding, let cardId = run.cardId, frameId == nil || frameId == cardId,
              toolRouterCurrentCard()?.id == cardId else {
            data["stale"] = true
            log.log("capture_pinch", data: data)
            return
        }
        if let sent = run.cardSentAt { data["since_ms"] = .int(Int(((now - sent) * 1000).rounded())) }
        let chosen: [CaptureEvent]
        switch (command, run.plan) {
        case (.cancel, _):
            log.log("capture_pinch", data: data)
            cancelCapture(frameId: cardId, source: source.rawValue)
            return
        case (.add, .confirm?), (.add, .undated?):
            chosen = run.events
        case (.pick(let index), .choose?) where run.events.indices.contains(index):
            data["index"] = .int(index)
            chosen = [run.events[index]]
        case (.all, .choose?):
            chosen = run.events
        default:
            data["stale"] = true
            log.log("capture_pinch", data: data)
            return
        }
        log.log("capture_pinch", data: data)
        capture.run?.stage = .writing
        let id = run.id
        let byVoice = source == .voice
        capture.run?.task = Task { @MainActor [weak self] in await self?.writeCapture(id: id, events: chosen, byVoice: byVoice) }
    }

    /// Cancel on a capture's card, by frame id (critique B4; the c8 fix-up): the run whose reading, Add or pick card it is,
    /// that run's camera stage for the Looking card, or a previous run's Add card still up while a new camera starts. The
    /// camera stops, the read is dropped, or the card goes; nothing is written and nothing is parked (Cancel discards; an
    /// item offered again leaves the inbox). Nothing is spoken. Any other frame (a card already parked or replaced, the
    /// display lagging) is stale and does nothing, and a capture waiting for its camera has no card, so a card's Cancel never
    /// reaches it.
    @discardableResult
    func cancelCapture(frameId: String, source: String) -> Bool {
        let capture = addOns.capture
        if let run = capture.run {
            let ownCard = run.cardId == frameId && (run.stage == .reading || run.stage == .deciding)
            let looking = run.stage == .camera && Self.isLookingFrame(frameId)
            if ownCard || looking {
                capture.run = nil
                run.cancelTasks()
                if let cardId = run.cardId { lensController?.clearCard(id: cardId, reason: CaptureCardClear.cancelledReason) }
                if run.fromInbox { capture.inbox?.dismiss(id: run.id) }
                captureCancelled(run, why: source)
                if run.stage == .camera { restoreOutgoingIfStillUp() }
                refreshVoiceState()
                return true
            }
        }
        if let outgoing = capture.outgoing, outgoing.cardId == frameId {
            capture.outgoing = nil
            outgoing.cancelTasks()
            lensController?.clearCard(id: frameId, reason: CaptureCardClear.cancelledReason)
            if outgoing.fromInbox { capture.inbox?.dismiss(id: outgoing.id) }
            captureCancelled(outgoing, why: source)
            return true
        }
        log.log("capture_pinch", data: ["action": "cancel", "source": .string(source), "stale": true])
        return false
    }

    private func captureCancelled(_ run: CaptureRun, why: String) {
        if phase == .live, channelOpen { tools.inject(CaptureMessage.cancelledNote(want: run.want, source: run.source)) }
        endCapture(run, .cancelled, why: why)
    }

    /// Only a capture's camera stage (or its wait for one) stops: Pause, standby, End, a call, doff, fold, a route change,
    /// and ToolRouter.cancelAll. A run reading or deciding keeps going (critique B1).
    @discardableResult
    func cancelCaptureCamera(reason: String) -> Bool {
        let capture = addOns.capture
        var stopped = false
        if let queued = capture.queued {
            capture.queued = nil
            queued.cancelTasks()
            captureCancelled(queued, why: reason)
            stopped = true
        }
        if let run = capture.run, run.stage == .camera {
            capture.run = nil
            run.cancelTasks()
            captureCancelled(run, why: reason)
            restoreOutgoingIfStillUp()
            stopped = true
        }
        if stopped { refreshVoiceState() }
        return stopped
    }

    /// A late side-talk or strict-mode verdict for the turn that asked withdraws its camera stage, as a look's. The c11 fix-up
    /// (the skeptic's first should-fix): and an add from his words still deciding (its Add card up, or on its way): its card
    /// comes down and nothing is written or parked. Unless r2 answers those words after all (the name as an address: that
    /// decline does not stand), as the phone's own claim is kept (captureKeepsClaimOnDecline).
    func captureTurnVerdict(itemId: String?, sideTalk: Bool, transcript: String?) {
        let capture = addOns.capture
        guard let itemId else { return }
        let withdraws = sideTalk || transcript.map { LookGuard.lateTranscriptWithdraws(strict: addressing.strict, transcript: $0) } == true
        guard withdraws else { return }
        func asked(_ run: CaptureRun?) -> Bool {
            // C11: a capture_event call's camera too, as the model's own look is withdrawn.
            guard let run, run.itemId == itemId, run.origin == .voice || run.origin == .tool else { return false }
            return run.stage == .queued || run.stage == .camera
        }
        if asked(capture.queued) || asked(capture.run) {
            log.log("capture_refused", data: ["reason": "not_addressed", "late": true])
            cancelCaptureCamera(reason: "late_not_addressed")
            return
        }
        guard let run = capture.run, run.itemId == itemId, run.origin == .tool, run.source == .words, run.stage == .deciding
        else { return }
        if sideTalk, let words = currentTurnUtterance.flatMap({ $0.itemId == itemId ? $0.text : nil }) ?? addressingBook.transcript(itemId),
           captureAnsweredAfterAll(words, item: itemId) != nil { return }
        log.log("capture_refused", data: ["reason": "not_addressed", "late": true, "source": "words"])
        withdrawCaptureWords(run)
    }

    /// The c11 fix-up: an add from his words withdrawn before it was decided (his words were not for Aster): its card comes
    /// down; nothing is written or parked, and the model's note says nothing was added.
    private func withdrawCaptureWords(_ run: CaptureRun) {
        let capture = addOns.capture
        capture.run = nil
        run.cancelTasks()
        if let cardId = run.cardId { lensController?.clearCard(id: cardId, reason: CaptureCardClear.cancelledReason) }
        captureCancelled(run, why: "late_not_addressed")
        refreshVoiceState()
    }

    /// The camera stage stopped before its Looking took the previous run's Add card off the lens: that card is the run again.
    private func restoreOutgoingIfStillUp() {
        let capture = addOns.capture
        guard capture.run == nil, let outgoing = capture.outgoing else { return }
        capture.outgoing = nil
        if let cardId = outgoing.cardId, toolRouterCurrentCard()?.id == cardId {
            capture.run = outgoing
        } else {
            parkCapture(outgoing, .superseded)
        }
    }

    // MARK: A card leaving the lens

    /// LensController's `.cardCleared`: an undecided item waits on the phone; the reading card's Hide keeps the read going;
    /// Forget everything drops it, never parks it (CaptureRunRules).
    func captureCardCleared(frameId: String, reason: String) {
        let capture = addOns.capture
        if capture.lastAdded?.cardId == frameId { capture.lastAdded?.cardId = nil }
        if let outgoing = capture.outgoing, outgoing.cardId == frameId {
            capture.outgoing = nil
            switch CaptureCardClear.action(reason: reason, stage: outgoing.cardStage ?? .confirm) {
            case .park(let why): parkCapture(outgoing, why)
            case .drop: endCapture(outgoing, .cancelled, why: reason)
            case .none, .readOn: break
            }
            return
        }
        guard let run = capture.run, run.cardId == frameId, let stage = run.cardStage else { return }
        switch CaptureCardClear.action(reason: reason, stage: stage) {
        case .none:
            break
        case .readOn:
            capture.run?.cardId = nil
            capture.run?.cardStage = nil
            log.log("capture_card", data: ["id": .string(run.id), "stage": "reading", "cleared": .string(reason)])
        case .park(let why):
            guard run.stage == .deciding else { return }
            parkCapture(run, why)
        case .drop:
            run.cancelTasks()
            capture.run = nil
            endCapture(run, .cancelled, why: reason)
        }
    }

    /// The item waits in C7's inbox (it is never lost), the model gets a title-free note; "It's on your phone to add." only
    /// when the lens could not show the result.
    private func parkCapture(_ run: CaptureRun, _ reason: CaptureInboxReason, sayOnPhone: Bool = false) {
        let capture = addOns.capture
        run.cancelTasks()
        if capture.run?.id == run.id { capture.run = nil }
        if capture.outgoing?.id == run.id { capture.outgoing = nil }
        let parked = !run.events.isEmpty && capture.inbox != nil
        if parked {
            capture.inbox?.add(CaptureInboxItem(id: run.id, want: run.want, reason: reason, parkedAt: Date(), events: run.events,
                                                more: run.more, offRecord: captureOffRecord(run)))
            noteItemEpoch(run)
        }
        log.log("capture_pending", data: ["id": .string(run.id), "reason": .string(reason.rawValue), "count": .int(run.events.count),
                                          "parked": .bool(parked)])
        if run.epoch == capture.conversationEpoch, phase == .live, channelOpen {
            tools.inject(CaptureMessage.parkedNote(want: run.want, source: run.source))
        }
        if sayOnPhone, parked {
            let id = run.id
            captureSay(.onPhone, lensUp: false, cause: { [weak self] in
                self?.addOns.capture.inbox?.items.contains { $0.id == id } == true ? .holds : .gone
            })
        }
        endCapture(run, .pending, why: reason.rawValue)
    }

    // MARK: The write (design §2.8; critique M11)

    /// Access first (asked only where the writer can ask), then each item in order; the first that does not go in decides.
    private func writeCapture(id: String, events: [CaptureEvent], byVoice: Bool) async {
        let capture = addOns.capture
        guard let run = capture.run, run.id == id, let writer = capture.writer else { return }
        let settings = captureSettings
        let at = Date()
        let pairs = events.compactMap { event in
            CaptureWritePlan.make(event, want: run.want, now: at, zone: settings.zone, alert: settings.alert).map { (event, $0) }
        }
        guard !pairs.isEmpty else {
            await captureWriteProblem(run, CaptureProblemCopy.writeFailed, park: true, code: "no_dates")
            return
        }
        var access = writer.access(run.want)
        if access == .undetermined { access = await writer.requestAccess(run.want) }
        guard capture.run?.id == id else { return }
        guard CaptureWriteRules.mayWrite(run.want, access: access) else {
            await captureNeedsAccess(run, access)
            return
        }
        var refs: [CaptureWriteRef] = []
        var stop: (step: CaptureWriteStep, index: Int)?
        for (index, pair) in pairs.enumerated() {
            let step = CaptureWriteStep.of(await writer.write(pair.1))
            if case .next(let ref) = step { refs.append(ref) }
            // The c8 fix-up: Forget everything may have landed during the write (it drops the run): nothing more is
            // written and nothing is noted. What went in stays in his calendar (the wipe leaves Calendar alone).
            guard capture.run?.id == id, !Task.isCancelled else {
                log.log("capture_write_stop", data: ["id": .string(id), "index": .int(index), "written": .int(refs.count),
                                                     "reason": "gone"])
                return
            }
            if case .next = step { continue }
            stop = (step, index)
            break
        }
        let written = pairs.prefix(refs.count).map { $0.0 }
        // The c8 fix-up: what did not go in after some of the same decision did is never dropped: it waits for the unlock,
        // or on the phone under the run's id (so a re-offered item's entry becomes the rest, never taken out), and the
        // Added card says so ("+1 more on your phone").
        var finishing = run
        var notice: String?
        if let stop {
            log.log("capture_write_stop", data: ["id": .string(id), "index": .int(stop.index), "written": .int(refs.count)])
            let rest = pairs[stop.index...].map { $0.0 }
            switch stop.step {
            case .deferAll(let identifier):
                deferCapture(run, events: rest, identifiers: [identifier] + Array(repeating: nil, count: rest.count - 1),
                             byVoice: byVoice)
                if refs.isEmpty {
                    await captureDeferredCard(run, events: rest)
                    return
                }
                finishing.fromInbox = false
            case .needsAccess(let access):
                if refs.isEmpty {
                    await captureNeedsAccess(run, access)
                    return
                }
                parkRemainder(run, events: rest, reason: .permission)
                if access == .undetermined { capture.postNotice?(run.want) }
                finishing.fromInbox = false
                notice = CaptureCard.Copy.more(rest.count)
            case .mayHaveAdded:
                if refs.isEmpty {
                    await captureWriteProblem(run, CaptureProblemCopy.mayHaveAdded(run.want), park: false, code: "may_have_added")
                    return
                }
                // The one EventKit took but could not find is never offered again (it could go in twice); the rest waits.
                let after = Array(rest.dropFirst())
                if after.isEmpty {
                    notice = CaptureProblemCopy.mayHaveAdded(run.want).fact
                } else {
                    parkRemainder(run, events: after, reason: .writeFailed)
                    finishing.fromInbox = false
                    notice = CaptureCard.Copy.more(after.count)
                }
            case .failed(let code):
                if refs.isEmpty {
                    await captureWriteProblem(run, CaptureProblemCopy.writeFailed, park: true, code: code)
                    return
                }
                parkRemainder(run, events: rest, reason: .writeFailed)
                finishing.fromInbox = false
                notice = CaptureCard.Copy.more(rest.count)
            case .next:
                break
            }
        }
        await finishCaptureAdd(finishing, events: written, refs: refs, byVoice: byVoice, endsRun: true, notice: notice)
    }

    /// The c8 fix-up: the items of a decision that did not go in after some did wait on the phone under the run's id, with
    /// the model's title-free note; the run goes on to its Added card.
    private func parkRemainder(_ run: CaptureRun, events: [CaptureEvent], reason: CaptureInboxReason) {
        let capture = addOns.capture
        guard let inbox = capture.inbox, !events.isEmpty else { return }
        inbox.add(CaptureInboxItem(id: run.id, want: run.want, reason: reason, parkedAt: Date(), events: events,
                                   offRecord: captureOffRecord(run)))
        noteItemEpoch(run)
        log.log("capture_pending", data: ["id": .string(run.id), "reason": .string(reason.rawValue), "count": .int(events.count),
                                          "parked": true, "partial": true])
        if captureConversationLive(run), phase == .live, channelOpen {
            tools.inject(CaptureMessage.parkedNote(want: run.want, source: CaptureSource.of(events)))
        }
    }

    /// Written: the Added card with Undo first (F5), then the vault note (memory on, on the record), the framed, title-free
    /// note to the model (no response) and the History card (title-free when private); "Added." only when he confirmed by
    /// voice or the lens could not show it (M14). The c8 fix-up: after each await it carries on only while this add is still
    /// the open Undo (Forget everything and Undo both clear it), and a note whose save was on its way then is undone. One
    /// decision, one Undo: what the unlock writes of a decision whose first items went in before the phone locked joins that
    /// add while its Undo is open (the Added card then lists them all). `notice`: what did not go in ("+1 more on your
    /// phone").
    private func finishCaptureAdd(_ run: CaptureRun, events: [CaptureEvent], refs: [CaptureWriteRef], byVoice: Bool,
                                  endsRun: Bool, notice: String? = nil) async {
        let capture = addOns.capture
        let settings = captureSettings
        if run.fromInbox { _ = capture.inbox?.take(id: run.id) }
        var shown = events
        if let open = capture.lastAdded, open.runId == run.id {
            shown = open.events + events
            capture.lastAdded?.events = shown
            capture.lastAdded?.refs = open.refs + refs
            capture.lastAdded?.at = now
        } else {
            capture.lastAdded = CaptureAdded(runId: run.id, want: run.want, events: events, refs: refs, at: now, epoch: run.epoch,
                                             askItemId: run.origin == .voice || run.origin == .tool ? run.itemId : nil)
        }
        func stillAdded() -> Bool { capture.lastAdded?.runId == run.id }
        func end(_ why: String? = nil) {
            guard endsRun else { return }
            var ended = run
            if let current = capture.run, current.id == run.id {
                ended = current
                capture.run = nil
            }
            endCapture(ended, .added, why: why)
        }
        let live = captureConversationLive(run)
        let lensUp = live && lensController?.availability == .available
        let context = CaptureCard.Context(now: Date(), zone: settings.zone, uses24h: settings.uses24h)
        var card = CaptureCard.added(shown, want: run.want, in: context, target: capture.writer?.target(run.want))
        card.notice = notice
        // History names what this write added (the earlier items of a joined add have their own card already).
        let historySummary = shown.count == events.count ? card.historySummary
            : CaptureCard.added(events, want: run.want, in: context, target: capture.writer?.target(run.want)).historySummary
        var sent = false
        if lensUp {
            if capture.run?.id == run.id { capture.run?.cardId = nil }
            let result = await sendCaptureCard(card, runId: run.id)
            sent = result.sent
            if result.sent, stillAdded() { capture.lastAdded?.cardId = result.cardId }
            if capture.run?.id == run.id, capture.run?.cardMs == nil { capture.run?.cardMs = ((now - run.askedAt) * 1000).rounded() }
        }
        guard stillAdded() else { return end("gone") }
        // The vault note (design §2.8): memory on and on the record only: off the record at the ask or since (the c8
        // fix-up: going off the record covers the whole conversation).
        let offTheRecord = captureOffRecord(run)
        if experience.memoryEnabled, !offTheRecord, let save = capture.saveNote {
            for event in events {
                guard stillAdded() else { break }
                // Its own conversation only (a write finished at an unlock after it ended belongs to none).
                let outcome = await save(CaptureMemoryNote.text(event, want: run.want), live ? history?.currentId : nil)
                if case .saved(let record, _) = outcome {
                    if stillAdded() {
                        capture.lastAdded?.noteIds.append(record.id)
                    } else {
                        // Undone or wiped while this note was saved: no Undo can reach it now, so it goes at once.
                        let undone = await capture.undoNote?(record.id) ?? false
                        log.log("capture_memory", data: ["id": .string(run.id), "saved": true, "late": true, "undone": .bool(undone)])
                        continue
                    }
                }
                log.log("capture_memory", data: ["id": .string(run.id), "saved": .bool(Self.isSaved(outcome))])
            }
        } else {
            log.log("capture_memory", data: ["id": .string(run.id), "saved": false,
                                             "code": .string(offTheRecord ? "off_record" : "memory_off")])
        }
        guard stillAdded() else { return end("gone") }
        // The model's note: framed, title-free (as the Lens shows line names no title), no response.
        let items = events.map { $0.noteItem(now: run.askedWall, zone: settings.zone) }
        if live, phase == .live, channelOpen {
            tools.inject(CaptureMessage.addedNote(items, want: run.want, offRecord: true, source: CaptureSource.of(events)))
        }
        // C10 (critique M8): RECENT CONVERSATION's entry for his ask, title-free.
        recentNoteCaptureOutcome(run, .added(items))
        // History: in its own conversation only (never in a later one an unlock happens to come in).
        if live, !offTheRecord { history?.appendCard(kind: "capture", summary: historySummary, sent: sent) }
        if live {
            let runId = run.id
            captureSay(.added, byVoice: byVoice, lensUp: sent, cause: { [weak self] in
                self?.addOns.capture.lastAdded?.runId == runId ? .holds : .gone
            })
        }
        log.log("capture_added", data: ["id": .string(run.id), "count": .int(refs.count), "card": .bool(sent)])
        end()
    }

    private static func isSaved(_ outcome: MemorySaveOutcome) -> Bool {
        if case .saved = outcome { return true }
        return false
    }

    /// Calendar (Reminders) access is needed: never asked here (the writer asks only with Aster in front, unlocked), so the
    /// item waits on the phone with the one generic notice; off: the access card, its line once per conversation.
    private func captureNeedsAccess(_ run: CaptureRun, _ access: CalendarAccess) async {
        let capture = addOns.capture
        let undetermined = access == .undetermined
        let card = undetermined ? CaptureProblemCopy.allowOnPhone : CaptureProblemCopy.accessOff(run.want)
        let live = captureConversationLive(run)
        let shown = live ? await showCaptureProblem(card, retry: nil) : false
        log.log("capture_card", data: ["id": .string(run.id), "stage": "problem", "reason": .string("access_" + access.rawValue),
                                       "sent": .bool(shown)])
        if undetermined { capture.postNotice?(run.want) }
        parkCapture(run, .permission)
        guard live else { return }
        if undetermined {
            captureSay(.needsPhone, lensUp: shown, cause: { .holds })
        } else if capture.accessLineEpoch != run.epoch,
                  captureSay(CaptureProblemCopy.accessOffMoment(run.want), lensUp: shown, cause: { .holds }) {
            // The c8 fix-up (the skeptic's nit d): once per conversation counts only a line actually said (with its card
            // up, the card says it, and a later denial whose card cannot go up still gets the line).
            capture.accessLineEpoch = run.epoch
        }
    }

    /// Nothing went in (it waits on the phone as a failed write: the c8 fix-up's write_failed, never a permission item), or
    /// it may be there already (never offered again: it could go in twice).
    private func captureWriteProblem(_ run: CaptureRun, _ card: CaptureProblemCard, park: Bool, code: String) async {
        let capture = addOns.capture
        let live = captureConversationLive(run)
        let shown = live ? await showCaptureProblem(card, retry: nil) : false
        log.log("capture_card", data: ["id": .string(run.id), "stage": "problem", "reason": .string(code), "sent": .bool(shown)])
        if park {
            parkCapture(run, .writeFailed)
            return
        }
        if capture.run?.id == run.id { capture.run = nil }
        run.cancelTasks()
        endCapture(run, .failed, why: code)
    }

    /// Critique M11: the phone is locked: his pinch stays the consent. The c8 fix-up: the item waits in the inbox as a
    /// locked item (sealed with the identifier each locked save returned, so a relaunch keeps it, and Dismiss on the phone
    /// cancels it) until the unlock or Aster's next activation writes it (`captureUnlocked`); its run stays in RAM for the
    /// Added card, the line and the notes when that comes in the same conversation. An item offered again stays in the
    /// inbox the same way (it is this one, under its id).
    private func deferCapture(_ run: CaptureRun, events: [CaptureEvent], identifiers: [String?], byVoice: Bool) {
        let capture = addOns.capture
        guard let inbox = capture.inbox else {
            log.log("capture_pending", data: ["id": .string(run.id), "reason": "locked", "count": .int(events.count), "parked": false])
            return
        }
        inbox.add(CaptureInboxItem(id: run.id, want: run.want, reason: .locked, parkedAt: Date(), events: events,
                                   offRecord: captureOffRecord(run), identifiers: identifiers))
        noteItemEpoch(run)
        capture.deferredWrites[run.id] = CaptureDeferredWrite(run: run, byVoice: byVoice)
    }

    /// Critique M11: "Adds when you unlock"; the write is finished at the unlock (C7's observer hook).
    private func captureDeferredCard(_ run: CaptureRun, events: [CaptureEvent]) async {
        let capture = addOns.capture
        if captureConversationLive(run), lensController?.availability == .available {
            let settings = captureSettings
            let card = CaptureCard.deferred(events, want: run.want,
                                            in: CaptureCard.Context(now: Date(), zone: settings.zone, uses24h: settings.uses24h),
                                            target: capture.writer?.target(run.want))
            if capture.run?.id == run.id { capture.run?.cardId = nil }
            _ = await sendCaptureCard(card, runId: run.id)
        }
        var ended = run
        if let current = capture.run, current.id == run.id {
            ended = current
            capture.run = nil
        }
        endCapture(ended, .pending, why: "locked_deferred")
    }

    /// C7's protectedDataDidBecomeAvailable hook, and (the c8 fix-up) Aster coming to the front with protected data
    /// available (AppModel+Capture: an unlock while Aster was suspended, or a relaunch, brings no notification): every write
    /// his pinch approved while the phone was locked that still waits in the inbox, oldest first. Each item is looked up
    /// first by the identifier its locked save returned (never written twice), then written.
    func captureUnlocked() {
        let capture = addOns.capture
        guard !capture.finishingDeferred, let inbox = capture.inbox else { return }
        let waiting = inbox.items.filter { $0.reason == .locked }
        // A run whose item left the inbox (Dismiss on the phone, its 24 h) is never written.
        capture.deferredWrites = capture.deferredWrites.filter { entry in waiting.contains { $0.id == entry.key } }
        guard !waiting.isEmpty else { return }
        capture.finishingDeferred = true
        log.log("capture_unlock", data: ["items": .int(waiting.count)])
        Task { @MainActor [weak self] in
            for item in waiting.reversed() { await self?.finishDeferredWrite(id: item.id) }
            self?.addOns.capture.finishingDeferred = false
        }
    }

    /// One locked item: written (or found again), it leaves the inbox and the add finishes as any add does (the Added card
    /// only in its own live conversation). Locked again, what is left waits for the next unlock; access gone or a failed
    /// save, it waits on the phone (permission, write_failed); one EventKit took but could not find again is never written
    /// again. Dismissed or wiped meanwhile: nothing more.
    private func finishDeferredWrite(id: String) async {
        let capture = addOns.capture
        guard let writer = capture.writer, let inbox = capture.inbox else { return }
        func current() -> CaptureInboxItem? { inbox.items.first { $0.id == id && $0.reason == .locked } }
        guard let item = current() else { return }
        let context = capture.deferredWrites[id]
        // After a relaunch nothing of the run is left: no conversation of its own (no card, no line, no model note).
        var run = context?.run ?? CaptureRun(id: id, epoch: -1, want: item.want, dayWords: nil, timeWords: nil, origin: .unlock,
                                             turn: -1, itemId: nil, askedAt: now, askedWall: item.parkedAt,
                                             offRecord: item.offRecord, stage: .writing)
        run.fromInbox = false   // the item is taken out here, once written
        let settings = captureSettings
        let at = Date()
        let events = item.captureEvents
        var identifiers = (item.identifiers ?? []) + Array(repeating: nil, count: max(0, events.count - (item.identifiers?.count ?? 0)))
        var refs: [CaptureWriteRef] = []
        var written: [CaptureEvent] = []
        var left: (from: Int, reason: CaptureInboxReason)?
        for (index, event) in events.enumerated() {
            guard current() != nil else { return }
            if let identifier = identifiers[index], let found = writer.find(item.want, identifier: identifier) {
                refs.append(found)
                written.append(event)
                continue
            }
            guard let plan = CaptureWritePlan.make(event, want: item.want, now: at, zone: settings.zone, alert: settings.alert) else {
                continue
            }
            switch CaptureWriteStep.of(await writer.write(plan)) {
            case .next(let ref):
                refs.append(ref)
                written.append(event)
            case .deferAll(let identifier):
                if let identifier { identifiers[index] = identifier }
                left = (index, .locked)
            case .needsAccess:
                left = (index, .permission)
            case .failed:
                left = (index, .writeFailed)
            case .mayHaveAdded:
                // It may be in his calendar already: never written again (it could go in twice).
                log.log("capture_unlock", data: ["id": .string(id), "index": .int(index), "code": "may_have_added"])
            }
            if left != nil { break }
        }
        guard current() != nil else { return }
        if let left {
            inbox.add(CaptureInboxItem(id: id, want: item.want, reason: left.reason, parkedAt: item.parkedAt,
                                       events: Array(events[left.from...]), offRecord: item.offRecord || captureOffRecord(run),
                                       identifiers: left.reason == .locked ? Array(identifiers[left.from...]) : nil))
            if left.reason == .permission { capture.postNotice?(item.want) }
            if left.reason != .locked { capture.deferredWrites[id] = nil }
        } else {
            _ = inbox.take(id: id)
            capture.deferredWrites[id] = nil
        }
        log.log("capture_unlock", data: ["id": .string(id), "written": .int(refs.count),
                                         "left": .int(left.map { events.count - $0.from } ?? 0),
                                         "reason": left.map { .string($0.reason.rawValue) } ?? .null])
        // The c8 fix-up (the skeptic's nit c): capture_done says how it ended at the unlock, not only its "pending"
        // (locked again, it is still pending, as its last line says).
        guard !refs.isEmpty else {
            if let left, left.reason != .locked { endCapture(run, .pending, why: left.reason.rawValue) }
            return
        }
        await finishCaptureAdd(run, events: written, refs: refs, byVoice: context?.byVoice ?? false, endsRun: false)
        endCapture(run, .added, why: "unlock")
    }

    // MARK: Undo

    /// The Added card's Undo, or "undo" by voice within 60 s with C10's command gate saying run (B5: never unaddressed):
    /// the event (or reminder) and its vault note go, the Removed card; "Removed." only for his words or with the lens away.
    func captureUndo(source: ActionSource, frameId: String? = nil, gate: CaptureCommandGate.Decision? = nil) async {
        let capture = addOns.capture
        var data: [String: JSONValue] = ["action": "undo", "source": .string(source.rawValue)]
        guard let added = capture.lastAdded else {
            data["stale"] = true
            log.log("capture_pinch", data: data)
            return
        }
        if source == .voice {
            guard gate == .run else {
                data["dropped"] = true
                log.log("capture_pinch", data: data)
                return
            }
            guard now - added.at <= CaptureTiming.undoVoiceWindow else {
                data["stale"] = true
                data["late"] = true
                log.log("capture_pinch", data: data)
                return
            }
        } else {
            guard let frameId, frameId == added.cardId, toolRouterCurrentCard()?.id == frameId else {
                data["stale"] = true
                log.log("capture_pinch", data: data)
                return
            }
        }
        capture.lastAdded = nil   // one Undo, before any await
        log.log("capture_pinch", data: data)
        let failedLine = await removeCaptureAdd(added)
        let settings = captureSettings
        let lensUp = lensController?.availability == .available && phase == .live
        var shown = false
        if failedLine != nil {
            shown = await showCaptureProblem(CaptureProblemCopy.removeFailed(added.want), retry: nil)
        } else if lensUp {
            let card = CaptureCard.removed(added.events, want: added.want,
                                           in: CaptureCard.Context(now: Date(), zone: settings.zone, uses24h: settings.uses24h))
            shown = await sendCaptureCard(card, runId: added.runId).sent
        }
        if phase == .live, channelOpen, failedLine == nil {
            tools.inject(CaptureMessage.removedNote(want: added.want, source: added.source))
        }
        if failedLine == nil { captureSay(.removed, byVoice: source == .voice, lensUp: shown, cause: { .holds }) }
        // C10 (critique M8): RECENT CONVERSATION says it went, under his ask's turn (its own conversation only).
        if failedLine == nil, let item = added.askItemId, added.epoch == capture.conversationEpoch {
            recentNotePhoneOutcome(tool: CaptureRecent.tool(added.want), text: CaptureRecent.text(.removed, want: added.want),
                                   itemId: item)
        }
    }

    /// What every Undo removes (the lens's, a spoken one, the phone's): the add's events through the writer, then its vault
    /// notes (`capture_undo`). The line where he can remove it himself when one would not go; nil when all went.
    private func removeCaptureAdd(_ added: CaptureAdded) async -> String? {
        let capture = addOns.capture
        var removed = 0
        var failedLine: String?
        if let writer = capture.writer {
            for ref in added.refs {
                switch await writer.remove(ref) {
                case .removed: removed += 1
                case .failed(let line): failedLine = line
                }
            }
        }
        var notes = 0
        for id in added.noteIds {
            if await capture.undoNote?(id) == true { notes += 1 }
        }
        log.log("capture_undo", data: ["ok": .bool(failedLine == nil), "items": .int(removed), "note": .int(notes)])
        return failedLine
    }

    // MARK: The phone (C9: Home's "To add" list and the notice)

    /// C9 (design §2.8; critique M11, M12): Add on Home's "To add" list, and the notice's open (`captureNoticeOpened`). His
    /// tap is the decision. One waiting item, or one event of an item of several (the others keep waiting), goes in through
    /// C7's writer; access is asked only when it was never asked (the writer asks with Aster in front, as a tap is). The add
    /// then finishes as any add does: its Undo and the vault note, and the Added card, the model's title-free note, History
    /// and the line only in the conversation it was parked in, while that is live. What does not go in keeps waiting; one
    /// EventKit took but could not find again is never offered again, and nothing from here waits for the unlock (the unlock
    /// writes a whole item). A card offering it on the lens again gives way first, unparked, so it is never written twice;
    /// while a lens write for it runs, or for a write approved while the phone was locked (the unlock writes that), the tap
    /// does nothing. The c9 fix-up: so does every tap while Add from camera is off (nothing asked, nothing written; the
    /// item waits out its 24 h, hidden), and the inbox is read again before the item is looked up (what is past its 24 h
    /// is gone). Logs codes and counts only.
    func captureAddFromPhone(id: String, eventIndex: Int? = nil) async -> CapturePhoneOutcome {
        let capture = addOns.capture
        guard captureSettings.on, let inbox = capture.inbox, let writer = capture.writer, capture.phoneAdding == nil else {
            return .gone
        }
        inbox.refresh()
        guard let item = inbox.items.first(where: { $0.id == id }), item.reason != .locked else { return .gone }
        let events = item.captureEvents
        if let eventIndex, !events.indices.contains(eventIndex) { return .gone }
        guard capturePhoneTakesOver(id: id) else { return .gone }
        var pinch: [String: JSONValue] = ["action": .string(eventIndex == nil ? "add" : "pick"), "source": "phone", "id": .string(id)]
        if let eventIndex { pinch["index"] = .int(eventIndex) }
        log.log("capture_pinch", data: pinch)
        capture.phoneAdding = id
        defer { capture.phoneAdding = nil }
        let current: @MainActor () -> CaptureInboxItem? = { inbox.items.first { $0.id == id } }
        var access = writer.access(item.want)
        if access == .undetermined { access = await writer.requestAccess(item.want) }
        guard current() != nil else { return .gone }
        let run = CaptureRun(id: id, epoch: capture.itemEpochs[id] ?? -1, want: item.want, dayWords: nil, timeWords: nil,
                             origin: .phone, turn: -1, itemId: nil, askedAt: now, askedWall: Date(), offRecord: item.offRecord,
                             stage: .writing)
        guard CaptureWriteRules.mayWrite(item.want, access: access) else {
            let outcome: CapturePhoneOutcome = access == .undetermined ? .notAsked(item.want) : .accessOff(item.want)
            log.log("capture_phone", data: ["op": "add", "id": .string(id), "code": .string(outcome.code),
                                            "access": .string(access.rawValue)])
            return outcome
        }
        let chosen = eventIndex.map { [events[$0]] } ?? events
        let settings = captureSettings
        let at = Date()
        var refs: [CaptureWriteRef] = []
        var written: [CaptureEvent] = []
        var left: [CaptureEvent] = []
        var leftReason = CaptureInboxReason.writeFailed
        var stop: CapturePhoneOutcome?
        for (offset, event) in chosen.enumerated() {
            guard let plan = CaptureWritePlan.make(event, want: item.want, now: at, zone: settings.zone, alert: settings.alert) else {
                left = Array(chosen[offset...])
                stop = .failed
                break
            }
            let step = CaptureWriteStep.of(await writer.write(plan))
            // Dismissed or wiped while it was written: nothing more is written or noted (what went in stays in Calendar).
            guard current() != nil, !Task.isCancelled else {
                log.log("capture_write_stop", data: ["id": .string(id), "index": .int(offset), "written": .int(refs.count),
                                                     "reason": "gone", "source": "phone"])
                return .gone
            }
            switch step {
            case .next(let ref):
                refs.append(ref)
                written.append(event)
                continue
            case .deferAll(let identifier):
                // The phone locked as he tapped: one EventKit may have taken (it gave an identifier) is never offered again.
                left = Array(chosen[(identifier == nil ? offset : offset + 1)...])
                stop = identifier == nil ? .failed : .mayHaveAdded(item.want)
            case .needsAccess(let access):
                left = Array(chosen[offset...])
                leftReason = .permission
                stop = access == .undetermined ? .notAsked(item.want) : .accessOff(item.want)
            case .mayHaveAdded:
                left = Array(chosen[(offset + 1)...])
                stop = .mayHaveAdded(item.want)
            case .failed:
                left = Array(chosen[offset...])
                stop = .failed
            }
            log.log("capture_write_stop", data: ["id": .string(id), "index": .int(offset), "written": .int(refs.count),
                                                 "source": "phone"])
            break
        }
        // What keeps waiting, in the item's order: the events he did not pick, and what did not go in.
        let kept = Set((eventIndex == nil ? [] : events.indices.filter { $0 != eventIndex }) + left.map(\.index))
        let waiting = events.filter { kept.contains($0.index) }
        if waiting.isEmpty {
            _ = inbox.take(id: id)
        } else {
            inbox.add(CaptureInboxItem(id: id, want: item.want, reason: left.isEmpty ? item.reason : leftReason,
                                       parkedAt: item.parkedAt, events: waiting, more: item.more,
                                       offRecord: item.offRecord || captureOffRecord(run)))
        }
        guard !refs.isEmpty else {
            let outcome = stop ?? .failed
            log.log("capture_phone", data: ["op": "add", "id": .string(id), "code": .string(outcome.code), "written": 0])
            endCapture(run, waiting.isEmpty ? .failed : .pending, why: "phone_" + outcome.code)
            return outcome
        }
        let notice: String?
        if !left.isEmpty {
            notice = CaptureCard.Copy.more(left.count)
        } else if case .mayHaveAdded? = stop {
            notice = CaptureProblemCopy.mayHaveAdded(item.want).fact
        } else {
            notice = nil
        }
        await finishCaptureAdd(run, events: written, refs: refs, byVoice: false, endsRun: false, notice: notice)
        endCapture(run, .added, why: "phone")
        log.log("capture_phone", data: ["op": "add", "id": .string(id), "code": "added", "written": .int(refs.count),
                                        "left": .int(left.count)])
        // Undone or wiped while its notes were saved: nothing left to undo here.
        guard let added = capture.lastAdded, added.runId == id else { return .gone }
        let context = CaptureCard.Context(now: Date(), zone: settings.zone, uses24h: settings.uses24h)
        return .added(runId: id, summary: CaptureCard.added(added.events, want: added.want, in: context).historySummary)
    }

    /// C9: Dismiss on Home's "To add" list: the item goes and nothing is written; a write approved while the phone was locked
    /// goes with it (the unlock writes only what still waits). A card offering it on the lens again goes too, unparked, and
    /// its conversation, while live, hears that nothing was added. false when it was not there, or an add of it runs, or
    /// (the c9 fix-up) Add from camera is off.
    @discardableResult
    func captureDismissFromPhone(id: String) -> Bool {
        let capture = addOns.capture
        guard captureSettings.on, let inbox = capture.inbox, capture.phoneAdding != id,
              let item = inbox.items.first(where: { $0.id == id }), capturePhoneTakesOver(id: id) else { return false }
        capture.deferredWrites[id] = nil
        inbox.dismiss(id: id)
        let epoch = capture.itemEpochs[id] ?? -1
        log.log("capture_pinch", data: ["action": "dismiss", "source": "phone", "id": .string(id)])
        if epoch == capture.conversationEpoch, phase == .live, channelOpen {
            tools.inject(CaptureMessage.cancelledNote(want: item.want, source: CaptureSource.of(item.captureEvents)))
        }
        endCapture(CaptureRun(id: id, epoch: epoch, want: item.want, dayWords: nil, timeWords: nil, origin: .phone, turn: -1,
                              itemId: nil, askedAt: now, askedWall: Date(), offRecord: item.offRecord, stage: .writing),
                   .cancelled, why: "phone_dismiss")
        return true
    }

    /// C9: Undo on Home's "To add" list after an add from the phone: that add, while it is still the open one (a newer add,
    /// the lens's Undo or Forget everything took it). Its events and vault notes go as with any Undo; a lens Added card of
    /// it still up becomes the Removed card; the model hears it only in that add's own live conversation; nothing is spoken
    /// (the phone says it).
    func captureUndoFromPhone(runId: String) async -> CapturePhoneUndoOutcome {
        let capture = addOns.capture
        guard let added = capture.lastAdded, added.runId == runId else {
            log.log("capture_pinch", data: ["action": "undo", "source": "phone", "stale": true])
            return .stale
        }
        capture.lastAdded = nil   // one Undo, before any await
        log.log("capture_pinch", data: ["action": "undo", "source": "phone"])
        if let failedLine = await removeCaptureAdd(added) { return .failed(line: failedLine) }
        if let cardId = added.cardId, toolRouterCurrentCard()?.id == cardId, lensController?.availability == .available,
           phase == .live {
            let settings = captureSettings
            let card = CaptureCard.removed(added.events, want: added.want,
                                           in: CaptureCard.Context(now: Date(), zone: settings.zone, uses24h: settings.uses24h))
            _ = await sendCaptureCard(card, runId: added.runId)
        }
        if added.epoch == capture.conversationEpoch, phase == .live, channelOpen {
            tools.inject(CaptureMessage.removedNote(want: added.want, source: added.source))
        }
        return .removed
    }

    /// The c9 fix-up (the skeptic's nit): this run's add is still the open Undo. Home shows its Undo only then: the lens's
    /// Undo, a newer add and Forget everything each take it.
    func captureUndoOpen(runId: String) -> Bool {
        addOns.capture.lastAdded?.runId == runId
    }

    /// C9 (design §2.8; CAP-3): the notice ("Finish adding") was opened, with Aster in front and the phone unlocked (AppModel
    /// waits for both). The newest item waiting for access gets the one ask (the writer asks only then), and, allowed, goes
    /// in as an add from the phone. An item of several waits on Home's list for his pick; with nothing waiting for access,
    /// nothing is asked. The c9 fix-up: with Add from camera off, nothing is asked or added (AppModel stops before this);
    /// the inbox is read again first, so an item past its 24 h is not asked for.
    func captureNoticeOpened() async -> CapturePhoneOutcome {
        let capture = addOns.capture
        guard captureSettings.on else { return .gone }
        capture.inbox?.refresh()
        let waiting = capture.inbox?.items.filter { $0.reason == .permission } ?? []
        guard let writer = capture.writer, capture.phoneAdding == nil, let item = waiting.first else {
            log.log("capture_notice", data: ["op": "opened", "waiting": .int(waiting.count)])
            return .gone
        }
        var access = writer.access(item.want)
        let asked = access == .undetermined
        if asked { access = await writer.requestAccess(item.want) }
        log.log("capture_notice", data: ["op": "opened", "waiting": .int(waiting.count), "want": .string(item.want.rawValue),
                                         "asked": .bool(asked), "access": .string(access.rawValue),
                                         "events": .int(item.events.count)])
        guard CaptureWriteRules.mayWrite(item.want, access: access) else {
            return access == .undetermined ? .notAsked(item.want) : .accessOff(item.want)
        }
        guard item.events.count == 1 else { return .choose }
        return await captureAddFromPhone(id: item.id)
    }

    /// The lens offers this item again (the re-offer's run deciding, or a previous run's card still up while a new camera
    /// starts): the phone's tap decides instead, so that card goes, unparked. false while a lens write for it runs (that add
    /// finishes it).
    private func capturePhoneTakesOver(id: String) -> Bool {
        let capture = addOns.capture
        if let run = capture.run, run.id == id {
            guard run.stage == .deciding else { return false }
            capture.run = nil
            run.cancelTasks()
            if let cardId = run.cardId { lensController?.clearCard(id: cardId, reason: CaptureCardClear.decidedReason) }
            log.log("capture_phone", data: ["op": "took_over", "id": .string(id)])
            refreshVoiceState()
        }
        if let outgoing = capture.outgoing, outgoing.id == id {
            capture.outgoing = nil
            outgoing.cancelTasks()
            if let cardId = outgoing.cardId { lensController?.clearCard(id: cardId, reason: CaptureCardClear.decidedReason) }
            log.log("capture_phone", data: ["op": "took_over", "id": .string(id), "outgoing": true])
        }
        return true
    }

    // MARK: Forget everything (the 26 Oct round)

    /// AppModel+Capture's onWipe hook: the run (and the queue), a previous Add card waiting for its clear, the open Undo and
    /// the writes waiting for the unlock go (their runs, and their locked items: the inbox's own wipe hook takes the rest,
    /// whichever runs first). The card's own clear (reason forget_everything) arrives after and is dropped.
    func captureForgetEverything() {
        let capture = addOns.capture
        let dropped = [capture.queued, capture.run, capture.outgoing].compactMap { $0 }
        for run in dropped { run.task?.cancel(); run.slowTask?.cancel(); run.holdTask?.cancel() }
        capture.queued = nil
        capture.run = nil
        capture.outgoing = nil
        capture.lastAdded = nil
        capture.deferredWrites = [:]
        for item in capture.inbox?.items ?? [] where item.reason == .locked { capture.inbox?.dismiss(id: item.id) }
        capture.awaitingCamera = false
        log.log("capture_forgotten", data: ["runs": .int(dropped.count)])
        refreshVoiceState()
    }

    // MARK: Off the record (design §8; the c8 fix-up)

    /// The run is off the record: it was at the ask, or its conversation went off the record since (setOffRecord covers the
    /// whole conversation, and is one-way). No vault note, no History card, and an item it parks waits in RAM only.
    func captureOffRecord(_ run: CaptureRun) -> Bool {
        let capture = addOns.capture
        return run.offRecord || capture.offRecordEpochs.contains(run.epoch) || (offRecord && run.epoch == capture.conversationEpoch)
    }

    /// setOffRecord's hook: this conversation is off the record from now on, and so is what it already parked (those items
    /// wait in RAM only from now on: the inbox's file is written again without them).
    func captureWentOffRecord() {
        let capture = addOns.capture
        let epoch = capture.conversationEpoch
        capture.offRecordEpochs.insert(epoch)
        let ids = Set(capture.itemEpochs.filter { $0.value == epoch }.map(\.key))
        let changed = ids.isEmpty ? 0 : capture.inbox?.markOffRecord(ids: ids) ?? 0
        log.log("capture_off_record", data: ["items": .int(changed)])
    }

    /// The conversation an item was parked in (only ids still in the inbox are kept).
    private func noteItemEpoch(_ run: CaptureRun) {
        let capture = addOns.capture
        capture.itemEpochs[run.id] = run.epoch
        let waiting = Set(capture.inbox?.items.map(\.id) ?? [])
        capture.itemEpochs = capture.itemEpochs.filter { waiting.contains($0.key) }
    }

    // MARK: The camera permission flow (design §2.6)

    /// cameraFlowResolved's grant while the capture waited for it: the flow ends with no renewal; he asks again.
    func captureCameraAllowed() {
        addOns.capture.awaitingCamera = false
        addOns.camera.finished()
        log.log("camera_perm_flow", data: ["phase": "capture_ask_again"])
        captureSay(.cameraAllowed, lensUp: lensController?.availability == .available, cause: { [weak self] in
            guard let capture = self?.addOns.capture else { return .gone }
            return capture.run == nil && capture.queued == nil ? .holds : .gone
        })
    }

    // MARK: Shared

    /// The conversation the run belongs to is still on (a renewal or a reconnect is the same conversation).
    private func captureConversationLive(_ run: CaptureRun) -> Bool {
        (phase == .live || isConnectingOrReconnecting) && run.epoch == addOns.capture.conversationEpoch
    }

    /// One problem card (LensContent.problem): Retry · Done with a retry target, else Done; the problem earcon (not within
    /// 60 s of side talk). True when it went up.
    @discardableResult
    private func showCaptureProblem(_ card: CaptureProblemCard, retry: RetryTarget?) async -> Bool {
        guard lensController?.availability == .available else { return false }
        if let retry { tools.noteFailure(retry) }
        let result = await toolRouterPresentAppCard(.problem(glyph: .exclamationTriangle, fact: card.fact, wayOut: card.wayOut),
                                                    primary: retry != nil ? .tryAgain : .done, secondary: retry != nil ? .done : nil)
        if let retry, result.sent { tools.attachRetryCard(result.cardId, to: retry) }
        if !captureNearSideTalk { toolRouterPlay(.problem) }
        return result.sent
    }

    /// The look's own camera problem (card or note) for a capture refusal or failure; true when one goes up.
    @discardableResult
    private func showCaptureLookProblem(_ lens: LookProblem.Lens, retry: RetryTarget?) -> Bool {
        guard lensController?.availability == .available else { return false }
        switch lens {
        case .none, .cleared:
            return false
        case .note(let glyph, let text):
            Task { @MainActor [weak self] in
                _ = await self?.toolRouterPresentAppCard(.problem(glyph: glyph, fact: text, wayOut: "See the Aster app"),
                                                         primary: .done, secondary: nil)
            }
            return true
        case .card(let glyph, let fact, let wayOut, let tryAgain):
            let retry = tryAgain ? retry : nil
            if let retry { tools.noteFailure(retry) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let sent = await self.toolRouterPresentAppCard(.problem(glyph: glyph, fact: fact, wayOut: wayOut),
                                                               primary: retry != nil ? .tryAgain : .done,
                                                               secondary: retry != nil ? .done : nil)
                if let retry, sent.sent { self.tools.attachRetryCard(sent.cardId, to: retry) }
            }
            return true
        }
    }

    /// Within 60 s of a side-talk verdict (the bridge's lastSideTalkAt): no capture line, no chime.
    private var captureNearSideTalk: Bool {
        guard let at = lastSideTalkAt else { return false }
        return now - at < CaptureTiming.sideTalkQuiet
    }

    /// A capture line (C2's CaptureSpeech, M14): through r2's create gate as `voice_cmd:capture`, with its cause. True when
    /// a line was handed to the gate (none in quiet mode, over the wearer, near side talk, or one the lens carries).
    @discardableResult
    private func captureSay(_ moment: CaptureSpeech.Moment, byVoice: Bool = false, lensUp: Bool,
                            cause: @escaping () -> ScriptedLineCause) -> Bool {
        let context = CaptureSpeech.Context(quiet: quietTarget, lensUp: lensUp, byVoice: byVoice, wearerSpeaking: wearerSpeaking,
                                            sinceSideTalk: lastSideTalkAt.map { now - $0 })
        guard let line = CaptureSpeech.line(moment, context: context) else { return false }
        sayPhoneLine(line, reason: CaptureSpeech.reason, stillValid: cause)
        return true
    }

    /// The look's own words for a camera refusal or failure (an answer to his ask), under the same quiet rules.
    private func captureSayWords(_ words: String, cause: @escaping () -> ScriptedLineCause) {
        guard !quietTarget, !wearerSpeaking, !captureNearSideTalk else { return }
        sayPhoneLine(words, reason: CaptureSpeech.reason, stillValid: cause)
    }

    /// `capture_done` (design §7, mirrored into the journal): codes and ms only.
    private func endCapture(_ run: CaptureRun, _ outcome: CaptureOutcome, why: String? = nil) {
        var data: [String: JSONValue] = ["id": .string(run.id), "outcome": .string(outcome.rawValue),
                                         "total_ms": .double(((now - run.askedAt) * 1000).rounded())]
        if let cardMs = run.cardMs { data["card_ms"] = .double(cardMs) }
        if let why { data["why"] = .string(why) }
        log.log("capture_done", data: data)
        // C10 (critique M8): RECENT CONVERSATION says how his ask ended (an add says it in finishCaptureAdd, with its dates).
        switch outcome {
        case .added: break
        case .cancelled: recentNoteCaptureOutcome(run, .cancelled)
        case .pending: recentNoteCaptureOutcome(run, why == "locked_deferred" ? .locked : .waiting)
        case .failed, .refused: recentNoteCaptureOutcome(run, .nothingAdded)
        }
    }
}

// MARK: - C10: the voice switch-on (design §2.1-§2.3, §3 and §5.3 with its Critique B2, B5, M6, M8, M17 and m20; the plan's C10)

extension ConversationController {
    // MARK: The phrase: the phone-intent chain's capture entry

    /// The phone-intent chain's capture entry (+IntentChain), at a real tool call streamed, the reply's first words and the
    /// turn's transcript. Its one decision is shared with r2's declined path (`captureDeclinedTranscript`).
    func maybeHandleCaptureIntent(trigger: String) {
        decideCaptureIntent(trigger: trigger, addressedAfterAll: false)
    }

    /// Once the turn has its words and the wearer addressed Aster (the name, or a non-strict addressed turn: the follow-up
    /// window, a Talk; `addressedAfterAll`: r2 would answer the declined turn after all), a capture phrase is decided once
    /// per turn: the phone (B2: a named thing in view, or nothing dated said or shown lately), the model (a bare this/that
    /// after a dated answer; the capability line tells it what to say), or none (a capture_event call owns the turn).
    /// Unlike the calendar's, a voice command does not win here: VoiceCommandParser reads the in-front-of-me forms as
    /// `.look`, and the turn the capture claims skips that command (handleWearerTranscript). m20: deciding claims the
    /// chain's turn (no leave or date card for "…for Friday"). The phone claims before any await, cancels the model's reply
    /// once (why phone_claim, as cal's claim does) and starts the run; its camera stage tells the model, title-free (M17).
    /// Add from camera off: nothing at all, not even a log.
    private func decideCaptureIntent(trigger: String, addressedAfterAll: Bool) {
        let capture = addOns.capture
        let turn = wearerTurnCount
        guard captureSettings.on, gate.isOpen, memo == nil, !capture.book.decided(turn: turn),
              let utterance = currentTurnUtterance, utterance.itemId == nil || utterance.itemId == currentInputItemId,
              let intent = CaptureVoice.parse(utterance.text) else { return }
        let named = AddressingPolicy.containsName(utterance.text)
        // Not addressed: words that may be side talk never take a photo (a later trigger point decides again).
        guard addressedAfterAll || CalendarRoute.addressedEnough(strict: addressing.strict, containsName: named,
                                                                 addressed: turnAddressedByPolicy) else { return }
        capture.book.noteDecided(turn: turn)
        tools.notePhoneIntent(turn: turn)
        let decision = CaptureRoute.decide(intent, flagOn: true, addressed: true, owner: capture.book.owner(turn: turn),
                                           recentDated: captureRecentDated())
        var fields: [String: JSONValue] = ["form": .string(intent.form), "want": .string(intent.want.rawValue),
                                           "referent": .string(intent.referent.rawValue), "why": .string(decision.why),
                                           "trigger": .string(trigger), "in_front": .bool(intent.inFrontOfMe),
                                           "wearer_day": .bool(intent.dayWords != nil),
                                           "wearer_time": .bool(intent.timeWords != nil)]
        guard case .phone = decision else {
            if case .model = decision { fields["route"] = "model" } else { fields["route"] = "none" }
            log.log("capture_intent", data: fields)
            return
        }
        let itemId = utterance.itemId ?? currentInputItemId
        guard capture.book.claimForPhone(turn: turn, itemId: itemId) else {
            fields["route"] = "none"
            fields["why"] = "already_claimed"
            log.log("capture_intent", data: fields)
            return
        }
        // The name addresses the turn (handleWearerTranscript notes it right after the chain): LookGuard's rule 4 reads it
        // as the run starts below.
        if named { turnAddressedByPolicy = true }
        let replying = responseActive || asterSpeaking
        fields["route"] = "phone"
        // M6's leak measure: what he may have heard of the reply the claim cuts. The c10 fix-up: audio still playing too (a
        // reply that finished generating before the transcript landed is still cut by the claim).
        fields["reply_audio_before_claim"] = .bool((responseActive && responseHadAudio) || asterSpeaking)
        log.log("capture_intent", data: fields)
        if replying { stopSpeaking(source: .voice, why: "phone_claim") }
        startCapture(intent, origin: .voice)
        // The c10 fix-up: the phone acts on his words, so they were said to Aster and his line is kept (History, RECENT) as
        // for any addressed turn; named outside the follow-up window nothing else marks the turn before the reply is cut.
        markAddressed()
    }

    /// B2: Aster's last finished line (at most 90 s old) or the card on the lens holds a date or a time.
    private func captureRecentDated() -> Bool {
        let last = recentOutputs.last
        return CaptureDatedText.recent(replyText: last?.text, replyAge: last.map { now - $0.at }, cardLines: lastCardLines)
    }

    /// cal B1(b)'s analogue: a capture_event call that streamed in this wearer turn before the phone claimed it owns the turn
    /// (the phone never overrides a model that already acted). Dormant until the server pins the tool (C11, C13). C11: only
    /// from a response his own turn started (captureToolOriginAllowed): a phone line's or a result's call claims nothing.
    func noteCaptureCallStreamed(_ call: RealtimeFunctionCall) {
        guard captureSettings.on,
              captureToolOriginAllowed(tools.origins.origin(of: call.responseId), turn: wearerTurnCount) else { return }
        addOns.capture.book.toolStreamed(turn: wearerTurnCount, callId: call.callId)
    }

    /// The plan's issue 4: the phone took the item before the model's response.created. That response (the wearer's own
    /// turn's, never a phone line) is cancelled as it is created, once, as r2's guard cuts one (nothing of it is Aster's).
    func captureResponseCreated(_ responseId: String?) {
        guard let responseId, Self.isWearerOrigin(tools.origins.origin(of: responseId)),
              addOns.capture.book.responseStarted(turn: wearerTurnCount, itemId: turnSpeechItemId) else { return }
        let cleared = toolRouterCancelAtCreation(responseId: responseId)
        log.log("capture_reply_cancelled", data: ["at": "created", "cleared": .bool(cleared)])
    }

    /// The claim query's capture entry (+IntentChain; fast-answers' exclusion list): a capture phrase, while Add from camera
    /// is on.
    func captureClaims(_ utterance: String) -> Bool {
        captureSettings.on && CaptureVoice.parse(utterance) != nil
    }

    // MARK: The lens and the context block

    /// cal B2 and m19's analogue (design §5.3 and §8): this wearer turn is the capture's (its phrase, or a short reply to its
    /// card) and a capture card is on its way or up: a run in any stage, or a capture card the lens's card. A later turn's
    /// card replaces it (the item waits on the phone).
    var captureCardThisTurn: Bool {
        let capture = addOns.capture
        guard capture.book.owner(turn: wearerTurnCount) != nil else { return false }
        if capture.run != nil || capture.queued != nil { return true }
        return toolRouterCurrentCard()?.id.hasPrefix(CaptureCard.idPrefix) == true
    }

    /// The responsive landing (bg-search with W2 capture): ToolRouter's one result gate waits while this turn's capture
    /// holds the lens (`heldByCapture`), so a search he asked before it is never said over its card.
    func toolRouterCaptureCardThisTurn() -> Bool { captureCardThisTurn }

    /// The landing fix-up (its skeptic's should-fix): while a capture card asks on the lens (Add, a pick) and the capture
    /// is one he asked for (his phrase, the model's capture_event for his turn, his Retry), how many seconds ago he asked
    /// for it; nil otherwise. ToolRouter's result gate holds what he asked before it (`heldByCapture`), whether or not his
    /// capture's turn, or anything he said since, counted as a new request. A parked item the lens offers again is nobody's
    /// ask just now: nil, so his own question is never held for it by its time.
    func toolRouterCaptureAskAge() -> Double? {
        guard let run = addOns.capture.run, [CaptureOrigin.voice, .tool, .retry].contains(run.origin),
              CaptureCard.asks(toolRouterCurrentCard()?.content) else { return nil }
        return max(0, now - run.askedAt)
    }

    /// The responseDone fallback skip (+IntentChain): this turn's capture card, or the reply is the phone's capture line.
    func captureCardHolds(responseId: String?) -> Bool {
        if captureCardThisTurn { return true }
        if case .phone(let why)? = tools.origins.origin(of: responseId) { return why == CaptureSpeech.reason }
        return false
    }

    /// Critique M6: the context block's capability line (outside the budget) while Add from camera and Seeing are on, until
    /// the session pins capture_event (the server's own line takes over then). None: the block is today's.
    func captureCapabilityLines() -> [String] {
        let pinned = CaptureReadRouting.capturePinned(SessionToolCatalog.shared.current)
        let line = CaptureMessage.capabilityLine(captureOn: captureSettings.on, seeingOn: PersonalSettingsCopy.cameraLookOn(experience),
                                                 capturePinned: pinned)
        return line.map { [$0] } ?? []
    }

    // MARK: The short replies (design §2.1; critique B5)

    /// handleWearerTranscript, before the voice commands: "yes", "2", "all", "cancel" or "undo" while a capture card is up
    /// (its Add or pick card still the lens's card, or the voice Undo's 60 s) is the capture's, and true (the voice commands
    /// never see the words). C2's gate decides: cancel at once when the turn is addressed or within the card's 15 s; add,
    /// pick, all and undo wait up to 1.2 s for the model's verdict on the item (a wait_for_user drops them, the model's answer
    /// runs them; strict mode needs the name; undo never runs unaddressed). Running, the phone takes the turn and the model's
    /// reply to the words is cancelled once (a reply created later for the item too, `captureResponseCreated`).
    func handleCaptureCommand(_ text: String) -> Bool {
        guard captureSettings.on, gate.isOpen, let command = captureCommand(text) else { return false }
        let capture = addOns.capture
        let item = currentTurnUtterance?.itemId ?? currentInputItemId
        let turn = wearerTurnCount
        let heardAt = now
        let addressed = turnAddressedByPolicy
        capture.commandTask?.cancel()
        capture.commandTask = nil
        let first = captureCommandDecision(command, text: text, item: item, addressed: addressed, heardAt: heardAt)
        guard case .wait = first else {
            finishCaptureCommand(command, first, item: item, turn: turn, heardAt: heardAt)
            return true
        }
        capture.commandTask = Task { @MainActor [weak self] in
            for _ in 0..<100 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard let self, !Task.isCancelled else { return }
                let next = self.captureCommandDecision(command, text: text, item: item, addressed: addressed, heardAt: heardAt)
                if case .wait = next { continue }
                self.finishCaptureCommand(command, next, item: item, turn: turn, heardAt: heardAt)
                return
            }
        }
        return true
    }

    /// The short reply in `text` for the capture card up now: the run's Add or pick card while it is the lens's card, else
    /// "undo" within its 60 s; nil otherwise (the other parsers and the model see the words).
    private func captureCommand(_ text: String) -> CaptureCommand? {
        let capture = addOns.capture
        var card = CaptureCommandContext.none
        if let run = capture.run, run.stage == .deciding, let cardId = run.cardId, toolRouterCurrentCard()?.id == cardId {
            switch run.cardStage {
            case .confirm?: card = .confirm
            case .choose?: card = .choose(run.events.count)
            default: break
            }
        }
        if let command = CaptureVoice.command(text, context: card) { return command }
        let undoable = capture.lastAdded.map { now - $0.at <= CaptureTiming.undoVoiceWindow } ?? false
        return undoable ? CaptureVoice.command(text, context: .added(undoable: true)) : nil
    }

    /// C2's gate on this turn's facts (critique B5).
    private func captureCommandDecision(_ command: CaptureCommand, text: String, item: String?, addressed: Bool,
                                        heardAt: Double) -> CaptureCommandGate.Decision {
        let capture = addOns.capture
        let sentAt = command == .undo ? capture.lastAdded?.at : capture.run?.cardSentAt
        return CaptureCommandGate.decide(CaptureCommandGateInput(
            command: command, strict: addressing.strict, containsName: AddressingPolicy.containsName(text), addressed: addressed,
            verdict: captureVerdict(item: item), sinceTranscript: now - heardAt, sinceCardSent: sentAt.map { now - $0 }))
    }

    /// The model's verdict on the wearer's item: wait_for_user (side talk), a reply for it (its words, its text or a real
    /// tool call), or none yet.
    private func captureVerdict(item: String?) -> CaptureVerdict {
        guard let item else { return .pending }
        if sideTalkItemIds.contains(item) { return .declined }
        if answeredItemIds.contains(item) { return .answered }
        if responseActive, addressingBook.item(ofResponse: currentResponseId) == item,
           responseHadAudio || responseHadText || sawNonWaitTool { return .answered }
        return .pending
    }

    /// The gate's last word (`capture_command`, codes only): run (the phone takes the command's turn and cancels the model's
    /// reply to the words once, while that turn is still the current one) or drop.
    private func finishCaptureCommand(_ command: CaptureCommand, _ decision: CaptureCommandGate.Decision, item: String?,
                                      turn: Int, heardAt: Double) {
        var data: [String: JSONValue] = ["command": .string(command.code), "waited_ms": .int(Int(((now - heardAt) * 1000).rounded()))]
        guard decision == .run else {
            data["decision"] = "drop"
            if case .drop(let why) = decision { data["why"] = .string(why) }
            log.log("capture_command", data: data)
            return
        }
        data["decision"] = "run"
        log.log("capture_command", data: data)
        // The c10 fix-up: the words' own turn only. A newer turn that began during the verdict wait is not the capture's: it
        // is never claimed (the book holds one claim) and the reply playing now, its answer, is never cut. The command runs.
        if turn == wearerTurnCount {
            _ = addOns.capture.book.claimForPhone(turn: turn, itemId: item)
            if responseActive || asterSpeaking { stopSpeaking(source: .voice, why: "phone_claim") }
        }
        switch command {
        case .undo:
            Task { @MainActor [weak self] in await self?.captureUndo(source: .voice, gate: .run) }
        case .add, .pick, .all, .cancel:
            captureDecision(command, frameId: nil, source: .voice, gate: .run)
        }
    }

    // MARK: r2's declined path (critique B5; schedule.json's +Addressing row)

    /// handleDeclinedTranscript asks the capture first. A capture phrase in the current turn that r2 would answer after all
    /// (the name as an address, a deliberate Talk, a bare "Aster" just before: AddressingRules.declineOverride) is the
    /// capture's: the item is un-declined (no longer side talk, so LookGuard's rule 4 passes) and the capture runs, and r2
    /// then sees a phone command (`captureDeclineIsPhoneCommand`): no override create. A short reply to the capture card in a
    /// declined item never adds, picks or undoes (capture_command dropped, declined); cancel may (it only removes).
    /// The c10 fix-up: only the current turn's words. A declined item's words that land after his next turn began are no
    /// phrase and no reply of this turn (a late transcript of an answered turn runs no command either): acting on them would
    /// cut the answer to his next question and claim that turn for the old card.
    func captureDeclinedTranscript(_ text: String, itemId: String) {
        guard captureSettings.on, gate.isOpen, itemId == currentInputItemId else { return }
        if CaptureVoice.parse(text) != nil {
            guard !tools.phoneIntentDone(turn: wearerTurnCount),
                  captureAnsweredAfterAll(text, item: itemId) != nil else { return }
            sideTalkItemIds.removeAll { $0 == itemId }
            turnAddressedByPolicy = true
            currentTurnUtterance = (text, now, itemId)
            // The c10 fix-up: his line waits to be kept, as r2's override keeps it; the phone's claim then marks the turn.
            if addressedUtterances.last?.text != text {
                pendingWearerLine = text
                pendingWearerLineAt = addressingBook.turn(itemId)?.startedAt ?? now
            }
            decideCaptureIntent(trigger: "declined", addressedAfterAll: true)
            return
        }
        guard let command = captureCommand(text) else { return }
        // The item is side talk, so the gate never waits here: add, pick, all and undo drop (declined); cancel runs when the
        // turn is addressed or within the card's 15 s.
        var decision = captureCommandDecision(command, text: text, item: itemId, addressed: turnAddressedByPolicy, heardAt: now)
        if case .wait = decision { decision = .drop("declined") }
        finishCaptureCommand(command, decision, item: itemId, turn: wearerTurnCount, heardAt: now)
    }

    /// r2's declineVerdict: the capture took this item (its phrase), or the words are a short reply to the capture card. The
    /// phone's command: never answered after all by an override create.
    func captureDeclineIsPhoneCommand(item: String, transcript: String) -> Bool {
        guard captureSettings.on else { return false }
        if let claim = addOns.capture.book.claim, claim.by == .phone, claim.itemId == item { return true }
        return captureCommand(transcript) != nil
    }

    /// noteSideTalkItem: the model's wait_for_user for the current item lost the race to a capture the phone already took on
    /// these words (the transcript came first, the claim's cancel too late). Words r2 would answer after all keep the claim:
    /// the turn is not side talk and its camera stage goes on. Otherwise the decline stands (and C8's late verdict withdraws
    /// the camera stage).
    func captureKeepsClaimOnDecline() -> Bool {
        guard captureSettings.on, let item = currentInputItemId, let claim = addOns.capture.book.claim, claim.by == .phone,
              claim.turn == wearerTurnCount, claim.itemId == item,
              let words = currentTurnUtterance.flatMap({ $0.itemId == item ? $0.text : nil }),
              let why = captureAnsweredAfterAll(words, item: item) else { return false }
        if addOns.capture.claimKeptItem != item {
            addOns.capture.claimKeptItem = item
            log.log("capture_claim_kept", data: ["why": .string(why.rawValue)])
        }
        return true
    }

    /// r2's own rule for a declined turn's words (AddressingRules.declineOverride, the words taken as a request): nil when r2
    /// would let the decline stand.
    private func captureAnsweredAfterAll(_ words: String, item: String) -> AddressingRules.OverrideWhy? {
        AddressingRules.declineOverride(transcript: words, isPhoneCommand: false,
                                        inTalkWindow: addressingBook.turn(item)?.inTalkWindow ?? false,
                                        afterBareName: addressingBook.afterBareName(item), strict: addressing.strict)
    }

    // MARK: Stop (critique m20; the c10 fix-up)

    /// perform(voiceCommand:) .stop and .cancelTool: the capture's camera stage (or its wait for one) stops; its own card
    /// (reading, Add, pick), while it is the lens's card, only as `CaptureVoiceStop` says: Aster silent (a "stop" said over
    /// another answer, playing or talked over, is that answer's), words the model did not decline (`sideTalk`: r2's declined
    /// path runs a stop for quiet, never to discard his item), and as C2's gate lets a cancel (the name in `words`, the
    /// policy's address, or within the Add or pick card's 15 s). Otherwise the card and the read stay.
    func captureVoiceStop(asterWasSpeaking: Bool, words: String?, sideTalk: Bool) {
        if cancelCaptureCamera(reason: "voice_stop") { return }
        guard let run = addOns.capture.run, let cardId = run.cardId, toolRouterCurrentCard()?.id == cardId,
              CaptureVoiceStop.takesCard(asterWasSpeaking: asterWasSpeaking,
                                         talkedOver: addressingBook.turn(currentInputItemId)?.talkedOver == true,
                                         sideTalk: sideTalk, strict: addressing.strict,
                                         containsName: words.map(AddressingPolicy.containsName) ?? false,
                                         addressed: turnAddressedByPolicy, sinceCardSent: run.cardSentAt.map { now - $0 })
        else { return }
        cancelCapture(frameId: cardId, source: "voice_stop")
    }

    // MARK: RECENT CONVERSATION (critique M8)

    /// What the phone did for his capture phrase, under that phrase's turn (CaptureRecent, title-free): only for a voice ask
    /// (or, C11, the model's capture_event call answering his turn) of this conversation, never off the record.
    func recentNoteCaptureOutcome(_ run: CaptureRun, _ outcome: CaptureRecent.Outcome) {
        // C11: the model's capture_event call answering his turn is his ask too.
        guard run.origin == .voice || run.origin == .tool, captureConversationLive(run), !captureOffRecord(run) else { return }
        recentNotePhoneOutcome(tool: CaptureRecent.tool(run.want), text: CaptureRecent.text(outcome, want: run.want),
                               itemId: run.itemId)
    }
}

// MARK: - C11: the capture_event tool path (design §3 and §4.3 with its Critique B2, M7, M16; the plan's C11; CAP-2)

extension ConversationController {
    /// capture_event, after the server update (C13 pins it behind ASTER_CAPTURE_TOOL; today's server never does, so none of
    /// this runs). The router hands every call here with the origin of the response that carried it.
    /// - Only his own turn adds to his calendar (LookGuard's rule 3): a call from a response the phone created (a phone line,
    ///   a result) is refused not_user_turn, silently. The one exception: the response the phone created for this turn's own
    ///   earlier call that asked the model to call again (no photo needed, a title or a day to ask him for), once: that second
    ///   try never asks again, so a model that keeps calling cannot loop.
    /// - Add from camera off: refused with its line (the model says it; the turn is not claimed).
    /// - The claim book (cal B1): the phone claimed the turn first: "started by the phone", silent; this turn's capture
    ///   already started: no second one. A refusal leaves the turn the tool's and not started.
    /// - Source words (CAP-2): the event he named, from the title, day and time as stated (CaptureWords: never a guessed
    ///   date; what it can't add goes back to the model), then a photo's own rules from the plan on: ask or add (with a day
    ///   it goes in at once), the card, the writer, Undo. No camera and no read. The c11 fix-up: on a turn said to Aster
    ///   only (the same address rule as the camera's), and decided before his words were in, it asks for his pinch.
    /// - Source camera: the camera only when his words name a thing in view or nothing dated was said or shown lately
    ///   (B2), else no_photo_needed (the model may call again with words). Then C2's guard at the dispatch, so a refusal is
    ///   the tool's output (the model says its line, never a phone line too) and a wait (the 2 s gap, another camera)
    ///   queues it as the voice path's does; the silent permission check and the Meta AI flow; then one camera stage.
    /// - The c11 fix-up (the skeptic's must-fix): his words decide, never the race between the model and his transcript. A
    ///   call that completed before them waits for them (at most 2 s a turn), then LookGuard's rule 4, its address part
    ///   (CaptureToolAddress: side talk, an unaddressed turn or strict mode without the name is refused, silently, before
    ///   B2), and B2 read his words. A refusal decided without them (not addressed, no photo needed) gives the turn back to
    ///   the phone's voice path, which decides on them as they land: a named ask is never lost to the call that came first.
    /// A started capture is answered with no response.create (the lens answers). Logs `capture_tool` (codes only).
    func toolRouterCapture(_ call: RealtimeFunctionCall, origin: ResponseOrigin?) async -> CaptureDispatch {
        let capture = addOns.capture
        let turn = wearerTurnCount
        guard captureToolOriginAllowed(origin, turn: turn) else { return refuseToolCall(call, .look(.notUserTurn)) }
        // The second try (allowed above only by this turn's retry): one per ask.
        let secondTry = origin?.isWearerAct != true
        if secondTry { capture.book.endToolRetry() }
        let args = CaptureToolArgs.parse(call.arguments)
        guard captureSettings.on else { return refuseCaptureOff(call, args) }
        if let started = toolStepAnswer(call, args: args, turn: turn) { return started }
        let item = captureToolItem(call)
        let heard = await captureToolWaitsForWords(call, item: item, turn: turn)
        // While it waited: Add from camera may have gone off, or this turn's capture started elsewhere.
        guard captureSettings.on else { return refuseCaptureOff(call, args) }
        if let started = toolStepAnswer(call, args: args, turn: turn) { return started }
        let address = CaptureToolAddress.decide(sideTalk: item.map(sideTalkItemIds.contains) ?? false,
                                                policyAddressed: turnAddressedByPolicy, strict: addressing.strict,
                                                words: toolRouterCurrentTurnUtterance())
        if args.source == .words {
            return startCaptureWords(args, call: call, turn: turn, secondTry: secondTry, address: address, heard: heard)
        }
        if address == .notAddressed {
            let released = !heard && capture.book.releaseTool(turn: turn)
            return refuseToolCall(call, .look(.notAddressed), source: .camera, heard: heard, released: released)
        }
        guard CaptureToolReferent.camera(transcript: toolRouterCurrentTurnUtterance(), recentDated: captureRecentDated()) else {
            if !secondTry { capture.book.noteToolRetry(turn: turn) }
            let released = !heard && capture.book.releaseTool(turn: turn)
            logCaptureTool(call, step: "refused", reason: "no_photo_needed", source: .camera, heard: heard, released: released)
            return CaptureDispatch(output: CaptureMessage.noPhotoNeededOutput, started: false, speak: true)
        }
        return await beginToolCameraCapture(args, call: call, turn: turn)
    }

    /// The input item a capture_event call answers: the one its response was created for, else this turn's.
    private func captureToolItem(_ call: RealtimeFunctionCall) -> String? {
        addressingBook.item(ofResponse: call.responseId) ?? turnSpeechItemId ?? currentInputItemId
    }

    /// The c11 fix-up: his words for `item` are in (or the model declined it as side talk, which decides it too).
    private func captureToolHeard(item: String?) -> Bool {
        guard let item else { return toolRouterCurrentTurnUtterance() != nil }
        return currentTurnUtterance.map { $0.itemId == item } == true || sideTalkItemIds.contains(item)
            || addressingBook.transcript(item) != nil
    }

    /// The c11 fix-up (the skeptic's must-fix): a call that completed before his words waits for them, at most
    /// `CaptureTiming.toolWordsWait` a turn (a second call never waits again: CaptureBook.wordsDeadline), and stops early
    /// when his next turn starts or the conversation ends. True when his words are in. Logs `capture_tool {step: waited}`
    /// (whether they came, and how long).
    private func captureToolWaitsForWords(_ call: RealtimeFunctionCall, item: String?, turn: Int) async -> Bool {
        if captureToolHeard(item: item) { return true }
        let until = addOns.capture.book.wordsDeadline(turn: turn, now: now)
        let began = now
        while now < until, wearerTurnCount == turn, phase == .live, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if captureToolHeard(item: item) { break }
        }
        let heard = captureToolHeard(item: item)
        log.log("capture_tool", data: ["call_id": .string(call.callId), "step": "waited", "words": .bool(heard),
                                       "ms": .int(Int(((now - began) * 1000).rounded()))])
        return heard
    }

    /// The claim book's word for this turn: nil when this call may start the capture. The c11 fix-up (the skeptic's third
    /// should-fix): in a turn whose tool capture started, a call that does not repeat that ask (another event, the other
    /// source) is a second ask in one breath: told, never dropped in silence (only the first was taken; the model asks him to
    /// say the other again).
    private func toolStepAnswer(_ call: RealtimeFunctionCall, args: CaptureToolArgs, turn: Int) -> CaptureDispatch? {
        switch addOns.capture.book.toolStep(turn: turn) {
        case .startedByPhone:
            logCaptureTool(call, step: "started_by_phone")
            return CaptureDispatch(output: CaptureMessage.startedByPhoneOutput, started: true, speak: false)
        case .alreadyStarted:
            guard addOns.capture.book.toolRepeats(turn: turn, source: args.source, title: args.title) else {
                logCaptureTool(call, step: "refused", reason: "one_at_a_time", source: args.source)
                return CaptureDispatch(output: CaptureMessage.oneAtATimeOutput, started: false, speak: true)
            }
            logCaptureTool(call, step: "already_started")
            return CaptureDispatch(output: CaptureMessage.alreadyStartedOutput, started: true, speak: false)
        case .start:
            return nil
        }
    }

    /// Source camera: C2's guard at the dispatch (the setting, a memo, LookGuard rules 1-8, a capture running; rule 9 after
    /// the silent permission check), the M7 waits, then one camera stage (enterCaptureCamera: Looking, one photo, the read).
    private func beginToolCameraCapture(_ args: CaptureToolArgs, call: RealtimeFunctionCall, turn: Int) async -> CaptureDispatch {
        let capture = addOns.capture
        let itemId = addressingBook.item(ofResponse: call.responseId) ?? turnSpeechItemId ?? currentInputItemId
        // M16: this turn's own look (the model called it first) gives way: one camera, its 2 s gap waited out.
        if let look, let item = itemId, look.turnItemId == item {
            if look.stage != .draining { capture.cameraStoppedAt = now }
            cancelLook(source: "capture")
        }
        let run = CaptureRun(id: CaptureCard.idPrefix + "run_" + String(UUID().uuidString.prefix(8)).lowercased(),
                             epoch: capture.conversationEpoch, want: args.want, dayWords: args.day, timeWords: args.time,
                             origin: .tool, turn: turn, itemId: itemId, askedAt: now, askedWall: Date(), offRecord: offRecord,
                             stage: .queued)
        if let early = toolCameraGuard(run, call: call, permission: nil) { return early }
        let permission = await captureCameraPermission()
        // While the check ran: Add from camera may have gone off, or this turn's capture started elsewhere.
        guard captureSettings.on else { return refuseToolCall(call, .captureOff) }
        if let started = toolStepAnswer(call, args: args, turn: turn) { return started }
        if let late = toolCameraGuard(run, call: call, permission: permission) { return late }
        _ = capture.book.toolDispatch(turn: turn, callId: call.callId)
        capture.book.noteToolAsk(turn: turn, source: .camera, title: nil)
        logCaptureTool(call, step: "started", source: .camera)
        enterCaptureCamera(run)
        return CaptureDispatch(output: CaptureMessage.startedOutput, started: true, speak: false)
    }

    /// C2's guard for the tool's camera: nil when it may go on; else the answer. A wait (the 2 s gap after a camera stop,
    /// another camera running) queues the capture as the voice path's does (M7): started, it runs once the camera is free,
    /// and a later refusal is the phone's own line. Rule 9: the Meta AI flow, announced by the model (the output's line); a
    /// grant never restarts the capture by itself ("Camera's allowed. Ask me again."). LookGuard's other refusals show the
    /// look's own card, as the model's look does, and the model says the line (none for the silent ones).
    private func toolCameraGuard(_ run: CaptureRun, call: RealtimeFunctionCall, permission: CameraPermission?) -> CaptureDispatch? {
        let capture = addOns.capture
        var input = captureGuardInput(run)
        let block: CaptureBlock?
        if let permission {
            input.look.permission = permission
            block = CaptureGuard.evaluate(input)
        } else {
            block = CaptureGuard.evaluateBeforePermission(input)
        }
        guard let block else { return nil }
        if let wait = CaptureGuard.wait(for: block, input: input, askedAt: run.askedAt, queuedBefore: false), wait != .refuse,
           now - run.askedAt < CaptureTiming.busyQueueMax {
            _ = capture.book.toolDispatch(turn: run.turn, callId: call.callId)
            capture.book.noteToolAsk(turn: run.turn, source: .camera, title: nil)
            logCaptureTool(call, step: "queued", source: .camera)
            queueCapture(run, wait: wait)
            return CaptureDispatch(output: CaptureMessage.startedOutput, started: true, speak: false)
        }
        if block == .look(.permission) {
            if addOns.camera.phase == .idle { capture.awaitingCamera = true }
            startCameraFlow(question: nil, announce: false, source: "capture_tool")
        } else if case .look(let refusal) = block {
            showCaptureLookProblem(LookProblems.forRefusal(refusal).lens, retry: nil)
        }
        return refuseToolCall(call, block)
    }

    /// Source words (CAP-2's default): the event he named, from the title, day and time as stated. No camera and no read:
    /// the plan at once, then a photo's own rules (ask or add: with a day it goes in at once; the card, the writer, Undo). A
    /// run waiting for his pinch gives way, as for a second photo: it waits on the phone (its card is replaced).
    /// The c11 fix-up (the skeptic's first should-fix): only on a turn said to Aster, as for the camera (the tool's address
    /// rule: side talk, an unaddressed turn or strict mode without the name is refused, silently), and decided before his
    /// words were in, it asks for his pinch instead of going in at once (`wordsUnheard`).
    private func startCaptureWords(_ args: CaptureToolArgs, call: RealtimeFunctionCall, turn: Int, secondTry: Bool,
                                   address: CaptureToolAddress, heard: Bool) -> CaptureDispatch {
        let capture = addOns.capture
        guard address != .notAddressed else {
            let released = !heard && capture.book.releaseTool(turn: turn)
            return refuseToolCall(call, .look(.notAddressed), source: .words, heard: heard, released: released)
        }
        let asked = Date()
        let plan: CapturePlan
        switch CaptureWords.plan(args, now: asked, zone: captureSettings.zone) {
        case .success(let made):
            plan = made
        case .failure(let problem):
            if problem.asksAgain, !secondTry { capture.book.noteToolRetry(turn: turn) }
            logCaptureTool(call, step: "refused", reason: problem.rawValue, source: .words)
            return CaptureDispatch(output: CaptureMessage.wordsRefusedOutput(problem), started: false, speak: true)
        }
        let itemId = addressingBook.item(ofResponse: call.responseId) ?? turnSpeechItemId ?? currentInputItemId
        var run = CaptureRun(id: CaptureCard.idPrefix + "run_" + String(UUID().uuidString.prefix(8)).lowercased(),
                             epoch: capture.conversationEpoch, want: args.want, dayWords: args.day, timeWords: args.time,
                             origin: .tool, turn: turn, itemId: itemId, askedAt: now, askedWall: asked, offRecord: offRecord,
                             stage: .deciding)
        if let block = CaptureGuard.evaluateWords(captureGuardInput(run)) { return refuseToolCall(call, block, source: .words) }
        if let previous = capture.run {
            previous.cancelTasks()
            parkCapture(previous, .superseded)
        }
        if let outgoing = capture.outgoing {
            capture.outgoing = nil
            parkCapture(outgoing, .superseded)
        }
        run.plan = plan
        run.events = plan.events
        run.wordsUnheard = address == .unheard
        _ = capture.book.toolDispatch(turn: turn, callId: call.callId)
        capture.book.noteToolAsk(turn: turn, source: .words, title: args.title)
        capture.run = run
        log.log("capture_start", data: ["id": .string(run.id), "origin": .string(run.origin.rawValue), "source": "words",
                                        "want": .string(run.want.rawValue), "lens_parked": false])
        logCaptureTool(call, step: "started", source: .words)
        let id = run.id
        capture.run?.task = Task { @MainActor [weak self] in await self?.presentCaptureResult(id: id) }
        return CaptureDispatch(output: CaptureMessage.startedWordsOutput, started: true, speak: false)
    }

    /// Add from camera off: its line, said by the model. The c11 fix-up (the skeptic's nit): his words get a line that names
    /// what he asked for, never a camera he did not mention, and a note naming the switch (CaptureMessage.wordsOffOutput).
    private func refuseCaptureOff(_ call: RealtimeFunctionCall, _ args: CaptureToolArgs) -> CaptureDispatch {
        guard args.source == .words else { return refuseToolCall(call, .captureOff) }
        logCaptureTool(call, step: "refused", reason: CaptureBlock.captureOff.code, source: .words)
        return CaptureDispatch(output: CaptureMessage.wordsOffOutput(want: args.want), started: false, speak: true)
    }

    /// A refusal at the dispatch, before any run: its output and whether the model answers (its line, if it has one).
    private func refuseToolCall(_ call: RealtimeFunctionCall, _ block: CaptureBlock, source: CaptureSource? = nil,
                                heard: Bool? = nil, released: Bool = false) -> CaptureDispatch {
        logCaptureTool(call, step: "refused", reason: block.code, source: source, heard: heard, released: released)
        let output = CaptureMessage.refusedOutput(block)
        return CaptureDispatch(output: output, started: false, speak: output["line"] != nil)
    }

    /// `capture_tool`: the call id, the step and a code; never the arguments. The c11 fix-up: `words`, whether his words
    /// were in when it was decided; `released`, the turn given back to the voice path.
    private func logCaptureTool(_ call: RealtimeFunctionCall, step: String, reason: String? = nil, source: CaptureSource? = nil,
                                heard: Bool? = nil, released: Bool = false) {
        var data: [String: JSONValue] = ["call_id": .string(call.callId), "step": .string(step)]
        if let reason { data["reason"] = .string(reason) }
        if let source { data["source"] = .string(source.rawValue) }
        if let heard { data["words"] = .bool(heard) }
        if released { data["released"] = true }
        log.log("capture_tool", data: data)
    }

    /// LookGuard's rule 3 for capture_event: a response his own turn started (his voice, a typed turn, r2's answer to a turn
    /// he addressed after all, a look's Try again), or the response the phone created for the outputs of this turn's earlier
    /// call that asked the model to call again (its second try at the same ask). Never a phone line's or a result's.
    func captureToolOriginAllowed(_ origin: ResponseOrigin?, turn: Int) -> Bool {
        guard let origin else { return false }
        if origin.isWearerAct { return true }
        return origin == .phone(reason: ToolRouter.toolsCreateReason) && addOns.capture.book.retryTurn == turn
    }
}
