// s1023 history track (AGENTS.md 23 Oct, top-priority bug "Aster can't see chat history"; design and critique in
// docs/s1023/history-design.md). Owner: history.
//
// The controller side of RECENT CONVERSATION (`Conversation/Logic/RecentContext.swift`):
// - Hooks, one call per event site (the journal track hooks the same transcript and tool events): speech start and
//   typed turns, `response.created`, the wearer's line, Aster's line, completed and re-run tool calls, the task board,
//   a picture lookup's start. They record into a RAM log whenever the conversation is not off the record;
//   `flagRecentContext` gates only the send, the hand-over change and the archive mirror (critique point 10).
// - Session start: the item goes after the context block and the memory items (`openCall`); a renewal builds it
//   before its standby block and only sends it inside (point 9). It is a user item with a client id, so a delete,
//   forget or wipe while the session runs replaces it with a rebuilt one (point 3): s1023 review, the rebuilt item is
//   created right behind the old one (`previous_item_id`) before the old one is deleted, so it keeps its place near the
//   start instead of reading as the newest message, and a refresh waits for a response being generated. The earlier
//   conversations are rendered once per conversation and cached.
// - Lookups are mirrored to the encrypted archive as aside lines by `recentArchiveAside` (the one place a journal can
//   take over, point 22), each ask held until its turn's wearer line is archived (<= 3 s, point 1). s1025 r3 privacy
//   unit: a wearer line that comes after its turn's asks were written goes back in front of them.
// - Probe (counts only): `recent_context_item` per session start and refresh, `recent_ask {tool, archived}`,
//   `recent_ask_late {asks, waited_s}`.
// Nothing here logs text. Nothing here is hardware-verified.

import Foundation

/// One lookup line waiting for its turn's wearer line in the archive.
struct RecentHeldAside {
    let turn: Int
    let conversation: UUID
    let startedAt: Date
    let line: MemoryTranscriptLine
    /// An ask: its call id (its result goes behind it). A result: the ask it answers.
    let callId: String?
    let askCallId: String?
    let deadline: Date
}

/// s1025 r3 privacy unit (P1): the asks of one turn that the hold wrote when its wait ran out with no wearer line yet.
struct RecentLateAsks {
    let conversation: UUID
    /// The first one's archive line: a wearer line of that turn that still comes goes in front of it.
    let firstLine: UUID
    var count: Int
    /// When the first one began to wait.
    let since: Date
}

/// A session start's item, built before it is sent (a renewal builds it outside its standby block).
struct RecentPrepared {
    let kind: RecentContextKind
    let plan: RecentSessionPlan
    let input: RecentContextInput
    let outcome: RecentContextOutcome
    let generation: Int
    let ms: Double
}

/// Per-controller RECENT CONVERSATION state, beside the controller (a weak-keyed table, as `SessionM2State`).
@MainActor
final class RecentContextState {
    var log = RecentTurnLog()
    /// The History record the log belongs to.
    var conversationId: UUID?
    /// The latest session start's (or refresh's) outcome: the reconnect line, tests.
    var last: RecentContextOutcome?
    /// The item in the live session and what it was built from (critique point 3).
    var sentItemId: String?
    var sentText: String?
    var sentInput: RecentContextInput?
    var sentGeneration = 0
    /// The previous session's item while a renewal's standby is prepared (back if the promotion fails).
    var previousSent: (itemId: String?, text: String?, input: RecentContextInput?, generation: Int)?
    /// s1023 review: a refresh that came while a response was being generated (the latest trigger, and since when on
    /// the controller's clock); it runs at that response's done (`recentContextFlushPending`).
    var pendingRefresh: (trigger: String, since: Double)?
    /// The earlier conversations, rendered for this conversation (critique point 9).
    var earlierCache: (key: String, part: RecentEarlierPart)?
    var held: [RecentHeldAside] = []
    var holdTask: Task<Void, Never>?
    /// s1025 r3 privacy unit (P1): per turn, the asks the hold already wrote (its wait ran out before the turn's wearer
    /// line came). Cleared with what is held; at most `maxLateTurns` turns.
    var lateAsks: [Int: RecentLateAsks] = [:]
    static let maxLateTurns = 8
    #if DEBUG
    /// Tests: a shorter hold than `RecentContextPolicy.asideHoldSeconds` (whose value never changes).
    var debugHoldSecondsForTests: Double?
    #endif

    /// How long an ask waits for its turn's wearer line: `RecentContextPolicy.asideHoldSeconds`.
    var holdSeconds: Double {
        #if DEBUG
        if let debugHoldSecondsForTests { return debugHoldSecondsForTests }
        #endif
        return RecentContextPolicy.asideHoldSeconds
    }
    /// Archive line id of each archived ask (its result goes right behind it).
    var askLines: [String: UUID] = [:]
    /// The learner whose vault hooks (forget, wipe) are installed.
    var watched: ObjectIdentifier?
    /// Tests: the item events go here instead of the data channel.
    var sendSink: ((RealtimeClientEvent) -> Void)?

    private static let table = NSMapTable<AnyObject, RecentContextState>.weakToStrongObjects()

    static func state(for owner: AnyObject) -> RecentContextState {
        if let existing = table.object(forKey: owner) { return existing }
        let created = RecentContextState()
        table.setObject(created, forKey: owner)
        return created
    }
}

extension RecentContextKind {
    init(_ kind: ConversationController.CallKind) {
        switch kind {
        case .cold: self = .cold
        case .reconnect: self = .reconnect
        case .rotation: self = .rotation
        case .fresh: self = .fresh
        }
    }
}

extension ConversationController {
    var recentContext: RecentContextState { RecentContextState.state(for: self) }

    // MARK: Hooks (one call per event site)

    /// A new conversation (`beginConversationIfNeeded`): an empty log for its History record. Lookups still held
    /// for the previous conversation go to its archive first.
    func recentContextReset() {
        let s = recentContext
        recentReleaseHeld()
        s.log.clear()
        s.conversationId = history?.currentId
        s.earlierCache = nil
        s.sentItemId = nil
        s.sentText = nil
        s.sentInput = nil
        s.previousSent = nil
        s.pendingRefresh = nil
    }

    func recentTurnBegan(_ itemId: String?) {
        guard recentRecording else { return }
        recentContext.log.turnBegan(itemId: itemId)
    }

    /// Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 1): with the calls whose results the router created
    /// it to deliver (`ToolRouter.noteResponseCreated` ran first), so a private ask's delivery is private in the log too.
    func recentResponseCreated(_ id: String?) {
        guard recentRecording else { return }
        let delivers = id.flatMap { tools.deliveries.byResponse[$0] }?.map(\.callId) ?? []
        recentContext.log.responseCreated(id: id, delivers: delivers)
    }

    /// A kept wearer line (`writeWearerLine`, after History archived it): asks held for its turn follow it now.
    /// s1025 r3 privacy unit (P1): asks of its turn the hold already wrote are put back behind it (`recentMoveLateWearer`).
    /// Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 3): a machine job whose turn this line made private
    /// (a "Keep that private." that means it, a private line that landed after its do_task) is private for the
    /// coordinator, so a later conversation's re-seed keeps its words and result out (`HandsCoordinator.noteCallsPrivate`).
    func recentNoteWearer(_ line: String, itemId: String?) {
        guard recentRecording, let entry = recentContext.log.wearer(line, itemId: itemId, at: Date()) else { return }
        recentMoveLateWearer(line, turn: entry.turn)
        recentFlushHeld(throughTurn: entry.turn)
        tools.hands?.noteCallsPrivate(recentContext.log.privateAskCallIds(tool: AsterTool.doTask.rawValue))
    }

    /// Quality 25 Oct r3 final fix-up (the final skeptic's should-fix 1): a private machine job's line that is no call of
    /// the model's (a job made again) is a private ask of the log (`RecentTurnLog.notePrivateCall`): a response that
    /// delivers its result is private, and so is its archive copy (`recentNoteAster`).
    func recentNotePrivateCall(_ callId: String) {
        guard recentRecording else { return }
        recentContext.log.notePrivateCall(callId)
    }

    /// s1025 r3 privacy unit (P1): the wearer line History just archived belongs to a turn whose asks the hold already
    /// wrote (its wait ran out first): they went to the archive behind the turn before, so RECENT CONVERSATION filed them
    /// under that turn and a private line never covered them. The line goes in front of the first of them. Its archive
    /// line is its History line (`AppModel.wireMemoryLearner`'s onLine). RecentTurnLog files them by turn already.
    /// Probe: `recent_ask_late {asks, waited_s}` (counts only).
    private func recentMoveLateWearer(_ text: String, turn: Int) {
        let s = recentContext
        guard let late = s.lateAsks.removeValue(forKey: turn), late.conversation == history?.currentId,
              let wearer = history?.current?.lines.last, wearer.speaker == .you,
              wearer.text == text.trimmingCharacters(in: .whitespacesAndNewlines),
              memoryLearner?.archive.moveLine(wearer.id, before: late.firstLine, in: late.conversation) == true else { return }
        log.log("recent_ask_late", data: ["asks": .int(late.count),
                                          "waited_s": .double((Date().timeIntervalSince(late.since) * 10).rounded() / 10)])
    }

    /// `phoneLine`: the response was one the router sent as a phone line (S1024 merge: never shown, by its origin).
    /// Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 1): a line of a response that delivers a private
    /// ask's result is private in the log (`RecentTurnLog.isPrivateResponse`), and so is its archive copy, History's line
    /// archived just before this (`asterSpoke`): the archive files a line by its place, after the clear turn that began
    /// meanwhile, so the 24 h block, recall and the extractor took it in clear.
    func recentNoteAster(_ text: String, phoneLine: Bool = false) {
        guard recentRecording else { return }
        recentContext.log.aster(text, responseId: currentResponseId, at: Date(), phoneLine: phoneLine)
        guard recentContext.log.isPrivateResponse(currentResponseId), let conversation = history?.currentId,
              let line = history?.current?.lines.last, line.speaker == .aster,
              line.text == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        memoryLearner?.archive.markLinePrivate(line.id, in: conversation)
    }

    /// The completed (or re-run) calls of a response: the lookups among them are logged; they show once they start.
    func recentNoteAsks(_ calls: [RealtimeFunctionCall]) {
        guard !calls.isEmpty, recentRecording else { return }
        let now = Date()
        for call in calls {
            recentContext.log.ask(callId: call.callId, tool: call.name, arguments: call.arguments,
                                  responseId: call.responseId, at: now)
        }
    }

    /// The task board changed: asks start, results arrive, a reset stops what was running.
    func recentNoteTasks(_ items: [TaskItem]) {
        guard recentRecording else { return }
        let tools = self.tools
        let change = recentContext.log.tasksChanged(items, stored: { tools.taskResults.get($0, now: tools.now) }, at: Date())
        for ask in change.started { recentAskCounted(ask) }
        for result in change.results { recentArchiveAside(result) }
    }

    /// Wave 2 capture C10 (critique M8): what the phone did for a wearer turn's ask (a capture's outcome), under that turn's
    /// item and labelled by its tool ("Calendar add", "Reminder"); archived as an ask line, held for its wearer line as a
    /// lookup's is (`recentArchiveAside`). Nothing off the record.
    func recentNotePhoneOutcome(tool: String, text: String, itemId: String?) {
        guard recentRecording, let entry = recentContext.log.phoneOutcome(tool: tool, text: text, itemId: itemId, at: Date())
        else { return }
        recentAskCounted(entry)
    }

    /// A picture lookup started (`show_image` show has no board line).
    func recentAskStarted(_ callId: String) {
        guard recentRecording, let ask = recentContext.log.askStarted(callId: callId) else { return }
        recentAskCounted(ask)
    }

    /// History deleted conversations (nil = all), or this one went off the record: the RAM log of a deleted
    /// conversation goes at once; the live session's item is rebuilt once History's own handlers (the archive delete
    /// in `onForgotten`) have run.
    func recentContextHistoryDeleted(_ ids: Set<UUID>?) {
        let s = recentContext
        if ids == nil || s.conversationId.map({ ids?.contains($0) == true }) == true {
            // Held lookups always belong to the log's conversation (a new record releases them first).
            s.log.clear()
            recentDropHeld()
        }
        s.earlierCache = nil
        Task { @MainActor [weak self] in self?.recentContextRefresh(trigger: ids == nil ? "clear_all" : "deleted") }
    }

    /// The log follows History's current record (a Clear all or a delete moves it on); nothing off the record.
    private var recentRecording: Bool {
        guard !offRecord else { return false }
        let s = recentContext
        if s.conversationId != history?.currentId {
            // A delete or off the record already dropped what was held for that record (`recentContextHistoryDeleted`).
            recentReleaseHeld()
            s.log.clear()
            s.conversationId = history?.currentId
        }
        return true
    }

    private func recentAskCounted(_ ask: RecentEntry) {
        let archived = recentArchiveAside(ask)
        log.log("recent_ask", data: ["tool": .string(ask.tool ?? "unknown"), "archived": .bool(archived)])
    }

    // MARK: Session start (R1)

    /// Critique point 10: the hand-over / carry-over leave their lines to the item only when it will carry them.
    var recentCoversCurrentConversation: Bool {
        let s = recentContext
        return RecentContextPolicy.coversCurrentConversation(flagOn: experience.flagRecentContext, offRecord: offRecord,
                                                             logIsThisConversation: s.conversationId == history?.currentId,
                                                             entries: s.log.entries, forgottenShapes: recentForgottenShapes())
    }

    /// Builds this session start's item (nothing is sent).
    func recentContextPrepare(kind: RecentContextKind) -> RecentPrepared {
        let started = ProbeClock.monoNs()
        let s = recentContext
        if !offRecord, s.conversationId != history?.currentId { _ = recentRecording }
        let access = recentEarlierAccess()
        let flag = experience.flagRecentContext
        let plan = RecentContextPolicy.sessionStartPlan(kind: kind, flagOn: flag, offRecord: offRecord, earlier: access,
                                                        currentCovered: recentCoversCurrentConversation)
        let dropped = tools.takeOwedDroppedByCancel()
        var owed: Set<String> = []
        switch plan.owed {
        case .omit: owed = tools.owedResultCallIds
        case .notToldYet: owed = dropped
        case .none: break
        }
        let now = Date()
        let input = RecentContextInput(kind: kind, now: now, timeZone: .current, flagOn: flag, offRecord: offRecord,
                                       privateToLens: experience.privateToLens, current: s.log.entries,
                                       currentStartedAt: history?.current?.startedAt,
                                       earlier: plan.sendItem && access == .ok ? recentEarlierPart(now: now) : .empty(at: now),
                                       earlierAccess: access, forgottenShapes: recentForgottenShapes(), owedCallIds: owed)
        var outcome: RecentContextOutcome
        if plan.sendItem {
            outcome = RecentContextPolicy.build(input)
        } else {
            outcome = RecentContextOutcome()
            outcome.reason = !flag ? "flag_off" : offRecord ? "off_record" : "empty"
            outcome.earlier = access.rawValue
        }
        return RecentPrepared(kind: kind, plan: plan, input: input, outcome: outcome, generation: s.log.generation,
                              ms: ProbeClock.ms(from: started, to: ProbeClock.monoNs()))
    }

    /// Sends a prepared item into the live session (inside a renewal's standby block for a renewal) and logs
    /// `recent_context_item` (counts only). A reconnect seeds card evidence from this conversation's recent results.
    func recentContextSend(_ prepared: RecentPrepared) {
        let s = recentContext
        s.previousSent = (s.sentItemId, s.sentText, s.sentInput, s.sentGeneration)
        s.sentItemId = nil
        s.sentText = nil
        s.sentInput = nil
        var outcome = prepared.outcome
        var sent = false
        if let text = outcome.text {
            if phase == .live, channelOpen {
                let redacted = tools.redactSealed(text, path: "recent_context")
                let id = Self.recentItemId()
                recentSend(.userTextItem(itemId: id, text: redacted))
                s.sentItemId = id
                s.sentText = redacted
                s.sentInput = prepared.input
                s.sentGeneration = prepared.generation
                sent = true
                log.log("memory_context_item", data: ["reason": "recent_context", "tokens": .int(outcome.tokens)])
                if prepared.plan.seedEvidence, !outcome.evidence.isEmpty { tools.seedEvidence(outcome.evidence) }
            } else {
                outcome.reason = "no_channel"
            }
        }
        s.last = outcome
        recentLogItem(kind: prepared.kind.rawValue, outcome: outcome, sent: sent, ms: prepared.ms)
    }

    /// Every new session but the renewal (`openCall`, after the context block and the memory items).
    func sendRecentContext(kind: RecentContextKind) {
        recentContextSend(recentContextPrepare(kind: kind))
    }

    /// The renewal's standby was discarded after its item went out: the old call keeps its own item.
    func recentContextRestorePrevious() {
        let s = recentContext
        guard let previous = s.previousSent else { return }
        s.sentItemId = previous.itemId
        s.sentText = previous.text
        s.sentInput = previous.input
        s.sentGeneration = previous.generation
        s.previousSent = nil
    }

    // MARK: Context block (R6, critique points 4-5)

    func recentHistoryLine() -> String? {
        RecentHistoryLine.line(flagOn: experience.flagRecentContext, offRecord: offRecord, access: recentEarlierAccess())
    }

    /// The previous conversation's topic, unless the item carries earlier conversations (or Memory is off).
    func recentBackground() -> String? {
        RecentHistoryLine.keepsBackground(flagOn: experience.flagRecentContext, access: recentEarlierAccess())
            ? backgroundSummary : nil
    }

    func recentEarlierAccess() -> RecentEarlierAccess {
        let archive: RecentEarlierAccess.Archive
        switch memoryLearner?.archive.state {
        case .ready?: archive = .ready
        case .locked?: archive = .locked
        case .failed?: archive = .failed
        case .off?: archive = .off
        case nil: archive = .missing
        }
        return RecentEarlierAccess.decide(offRecord: offRecord, memoryEnabled: experience.memoryEnabled,
                                          autoActive: experience.memoryAutoActive,
                                          sessionAuto: options.map { $0.memoryAuto && $0.memoryV2 } ?? false,
                                          onVault: memoryOnVault, learnerEnabled: memoryLearner?.enabled ?? false,
                                          archive: archive)
    }

    // MARK: A live item follows deletes and forgets (critique point 3)

    /// Installs the vault hooks once per learner (forget a note, Forget everything). Called from
    /// `applyMemorySettings` (it runs whenever the learner or a setting is set). Review fix (R2): a live item is
    /// rebuilt when what it may carry changed since it went out (Memory or Remember conversations turned off, off the
    /// record, Private to lens turned on), not only after a delete or forget.
    func recentContextWatch() {
        let s = recentContext
        if let sent = s.sentInput,
           sent.earlierAccess != recentEarlierAccess() || sent.privateToLens != experience.privateToLens {
            recentContextRefresh(trigger: "settings")
        }
        guard let learner = memoryLearner else { return }
        let id = ObjectIdentifier(learner)
        guard s.watched != id else { return }
        s.watched = id
        // Registered after the learner's own handlers: the archive has marked or wiped its lines by then.
        learner.vault.onForget.append { [weak self] _ in
            self?.recentContext.earlierCache = nil
            self?.recentContextRefresh(trigger: "forget")
        }
        learner.vault.onWipe.append { [weak self] in
            self?.recentContext.earlierCache = nil
            self?.recentContextRefresh(trigger: "wipe")
        }
        // s1025 r3 (re-check 3, should-fix): "Keep that private." opening a conversation marked the one that just ended
        // (`MemoryAutoLearner.onEarlierTurnPrivate`): the live item's 24 h block carried that turn in clear.
        learner.onEarlierTurnPrivate.append { [weak self] in
            self?.recentContext.earlierCache = nil
            self?.recentContextRefresh(trigger: "private")
        }
    }

    /// Rebuilds the live session's item from what it was built from, with today's archive, forgotten notes, off the
    /// record, deletes and settings applied; when the text changed, the new item takes the old one's place and the old
    /// one is deleted.
    ///
    /// s1023 review: the new item is created with `previous_item_id` = the old one, then the old one is deleted, so the
    /// item stays where the session start put it (without it the server appended the snapshot after every live turn,
    /// and on a voice forget between the forget call and its output). A refresh while a response is being generated
    /// waits for that response's done (at most `refreshWaitCapSeconds`); a tool batch does not wait, so a voice
    /// forget's own "Forgotten" reply already reads the rebuilt item.
    func recentContextRefresh(trigger: String) {
        let s = recentContext
        guard let itemId = s.sentItemId, let sentInput = s.sentInput, phase == .live, channelOpen else {
            s.pendingRefresh = nil
            return
        }
        let waitedSince = s.pendingRefresh?.since
        if responseActive, now - (waitedSince ?? now) < RecentContextPolicy.refreshWaitCapSeconds {
            s.pendingRefresh = (trigger, waitedSince ?? now)
            return
        }
        s.pendingRefresh = nil
        let started = ProbeClock.monoNs()
        // Review fix: today's Private to lens (the earlier part below is rendered with it too).
        var input = RecentContextPolicy.refreshInput(sentInput, offRecord: offRecord, privateToLens: experience.privateToLens,
                                                     earlierAccess: recentEarlierAccess(),
                                                     forgottenShapes: recentForgottenShapes(),
                                                     sameLog: s.log.generation == s.sentGeneration)
        input.earlier = input.earlierAccess == .ok ? recentEarlierPart(now: input.now) : .empty(at: input.now)
        var outcome = RecentContextPolicy.build(input)
        let text = outcome.text.map { tools.redactSealed($0, path: "recent_context") }
        guard text != s.sentText else {
            // The same item: it now stands for this input (a later setting change compares against it).
            s.sentInput = input
            s.sentGeneration = s.log.generation
            return
        }
        s.sentItemId = nil
        s.sentText = nil
        s.sentInput = nil
        var sent = false
        if let text {
            let id = Self.recentItemId()
            recentSend(.userTextItem(itemId: id, text: text, previousItemId: itemId))
            s.sentItemId = id
            s.sentText = text
            s.sentInput = input
            s.sentGeneration = s.log.generation
            sent = true
        } else if outcome.reason == nil {
            outcome.reason = "empty"
        }
        recentSend(.itemDelete(itemId: itemId))
        s.last = outcome
        recentLogItem(kind: "refresh", outcome: outcome, sent: sent, ms: ProbeClock.ms(from: started, to: ProbeClock.monoNs()),
                      trigger: trigger, waited: waitedSince != nil)
    }

    /// s1023 review: a refresh that waited for a response runs at that response's done (`responseDone`) or, if no done
    /// came, once the wait cap passed (the ticker).
    func recentContextFlushPending() {
        guard let pending = recentContext.pendingRefresh else { return }
        guard !responseActive || now - pending.since >= RecentContextPolicy.refreshWaitCapSeconds else { return }
        recentContextRefresh(trigger: pending.trigger)
    }

    // MARK: Archive mirror (critique points 1 and 22)

    /// The one place lookups reach the encrypted archive (a journal can take this over). With the flag on, memory
    /// auto active and not off the record. An ask waits until its turn's wearer line is archived (<= 3 s) so that "a
    /// wearer line starts a turn" holds when the archive is read back; a result goes right behind its ask. Returns
    /// whether the line is (or will be) archived.
    @discardableResult
    func recentArchiveAside(_ entry: RecentEntry) -> Bool {
        guard experience.flagRecentContext, !offRecord, let learner = memoryLearner, learner.isActive,
              let id = history?.currentId, let startedAt = history?.current?.startedAt else { return false }
        let aside: String
        switch entry.kind {
        case .ask: aside = "ask"
        // "Stopped" is this run's own news (a reconnect's reset; the end of the conversation also resets the
        // board): RAM only, never archived as if the connection had been lost.
        case .result where entry.outcome == .stopped: return false
        case .result: aside = RecentLookup.asideValue(entry.outcome ?? .found)
        case .wearer, .aster: return false
        }
        let s = recentContext
        // Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 1): a lookup marked private in the log (one a
        // private ask's delivery makes, and its result) is private in the archive too, wherever its place puts it.
        let line = MemoryTranscriptLine(id: UUID(), speaker: .aster, text: entry.text, at: entry.at,
                                        isPrivate: entry.isPrivate ? true : nil, aside: aside, tool: entry.tool)
        let callId = entry.kind == .ask ? entry.callId : nil
        let askCallId = entry.kind == .result ? entry.askCallId : nil
        let wearerIn = s.log.entries.contains { $0.kind == .wearer && $0.turn == entry.turn }
        let askHeld = askCallId.map { ask in s.held.contains { $0.callId == ask } } ?? false
        if (entry.kind == .ask && !wearerIn) || askHeld {
            s.held.append(RecentHeldAside(turn: entry.turn, conversation: id, startedAt: startedAt, line: line, callId: callId,
                                          askCallId: askCallId, deadline: Date().addingTimeInterval(s.holdSeconds)))
            recentScheduleHeldFlush()
            return true
        }
        return recentWriteAside(line, conversation: id, startedAt: startedAt, callId: callId, askCallId: askCallId)
    }

    private func recentWriteAside(_ line: MemoryTranscriptLine, conversation: UUID, startedAt: Date, callId: String?,
                                  askCallId: String?) -> Bool {
        guard let learner = memoryLearner else { return false }
        let after = askCallId.flatMap { recentContext.askLines[$0] }
        let archived = learner.asideAppended(conversation: conversation, startedAt: startedAt, line: line, after: after)
        if archived, let callId { recentContext.askLines[callId] = line.id }
        return archived
    }

    /// Writes the held asides of turns up to `turn` (nil = those whose wait is over), in the order they were held.
    private func recentFlushHeld(throughTurn turn: Int?) {
        let s = recentContext
        let now = Date()
        let due = s.held.filter { h in turn.map { h.turn <= $0 } ?? (h.deadline <= now) }
        guard !due.isEmpty else { return }
        let ids = Set(due.map(\.line.id))
        s.held.removeAll { ids.contains($0.line.id) }
        for h in due {
            let archived = recentWriteAside(h.line, conversation: h.conversation, startedAt: h.startedAt, callId: h.callId,
                                            askCallId: h.askCallId)
            // s1025 r3 privacy unit (P1): the wait ran out with no wearer line: if it still comes, it goes in front.
            if turn == nil, archived, h.callId != nil { recentNoteLateAsk(h, since: h.deadline.addingTimeInterval(-s.holdSeconds)) }
        }
    }

    private func recentNoteLateAsk(_ h: RecentHeldAside, since: Date) {
        let s = recentContext
        if var late = s.lateAsks[h.turn], late.conversation == h.conversation {
            late.count += 1
            s.lateAsks[h.turn] = late
            return
        }
        s.lateAsks[h.turn] = RecentLateAsks(conversation: h.conversation, firstLine: h.line.id, count: 1, since: since)
        if s.lateAsks.count > RecentContextState.maxLateTurns, let oldest = s.lateAsks.keys.min() { s.lateAsks[oldest] = nil }
    }

    private func recentScheduleHeldFlush() {
        let s = recentContext
        guard s.holdTask == nil else { return }
        let hold = s.holdSeconds
        s.holdTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(hold * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.recentContext.holdTask = nil
            self.recentFlushHeld(throughTurn: nil)
            if !self.recentContext.held.isEmpty { self.recentScheduleHeldFlush() }
        }
    }

    /// A deleted or off-the-record conversation: what was held for it is never archived (an append would open its
    /// transcript again).
    private func recentDropHeld() {
        let s = recentContext
        s.held.removeAll()
        s.holdTask?.cancel()
        s.holdTask = nil
        s.askLines.removeAll()
        s.lateAsks.removeAll()
    }

    /// The conversation moved on (a new one began): its held lookups are archived now instead of after the wait.
    private func recentReleaseHeld() {
        recentFlushHeld(throughTurn: .max)
        recentDropHeld()
    }

    // MARK: Helpers

    private func recentForgottenShapes() -> [[String]] {
        guard let archive = memoryLearner?.archive, archive.state == .ready else { return [] }
        return archive.forgottenShapes
    }

    /// The earlier conversations, rendered once per conversation; built again after a delete / forget / wipe, when
    /// the archive opened, the window moved past one of them, or a setting it depends on changed.
    private func recentEarlierPart(now: Date) -> RecentEarlierPart {
        guard let archive = memoryLearner?.archive, archive.state == .ready else { return .empty(at: now) }
        let s = recentContext
        let shapes = archive.forgottenShapes
        let current = history?.currentId ?? s.conversationId
        let offRecordIds = Set(archive.meta.offRecord)
        let key = [current?.uuidString ?? "-", String(experience.privateToLens), String(shapes.count),
                   String(archive.transcripts.count), String(offRecordIds.count)].joined(separator: "|")
        if let cached = s.earlierCache, cached.key == key, !cached.part.expired(now: now, timeZone: .current) {
            return cached.part
        }
        let part = RecentContextPolicy.earlierPart(archive.transcripts, now: now, timeZone: .current, excluding: current,
                                                   offRecord: offRecordIds, privateToLens: experience.privateToLens,
                                                   forgottenShapes: shapes)
        s.earlierCache = (key, part)
        return part
    }

    private func recentSend(_ event: RealtimeClientEvent) {
        if let sink = recentContext.sendSink {
            sink(tools.redactSealed(event))
            return
        }
        toolRouterSend(event)
    }

    private func recentLogItem(kind: String, outcome: RecentContextOutcome, sent: Bool, ms: Double, trigger: String? = nil,
                               waited: Bool = false) {
        var data: [String: JSONValue] = [
            "kind": .string(kind), "sent": .bool(sent), "turns": .int(outcome.turns), "current_turns": .int(outcome.currentTurns),
            "conversations": .int(outcome.conversations), "asks": .int(outcome.asks), "results": .int(outcome.results),
            "pointers": .int(outcome.pointers), "dropped": .int(outcome.dropped), "tokens": .int(outcome.tokens),
            "earlier": .string(outcome.earlier), "ms": .double((ms * 10).rounded() / 10),
            "older_lookups": .int(outcome.olderLookups),   // s1025 r2 fix-up (L1): a count, never the words
        ]
        if !sent, let reason = outcome.reason { data["reason"] = .string(reason) }
        if let trigger { data["trigger"] = .string(trigger) }
        if waited { data["waited"] = true }
        log.log("recent_context_item", data: data)
    }

    /// A client item id: "rc_" + 16 hex characters.
    static func recentItemId() -> String {
        "rc_" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
    }
}
