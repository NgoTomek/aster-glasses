// Build B task model shared types (docs/BUILD_B_PLAN.md §3.1). Owner: coordinator (frozen).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). One phone-side board of background
// work: quick searches, longer looks, looks and voice memos. Up to `TaskLimits.maxRunning` run at
// once and a new task never cancels an older one (the look keeps its single camera lane). The
// board's reducer is `TaskBoard` (Conversation/Logic/TaskBoard.swift, owner T); the lens Activity
// panel, the phone Now list and the model's "Tasks:" context lines all read `TaskItem`s, so the
// three surfaces never disagree. Titles and queries live in RAM only (never on disk, never logged).
//
// Founder direction (AGENTS.md, "Speed over depth", 1 Oct): no multi-minute research. The deepest
// tier is a "longer look": a server-side budget of 10-20 s that returns ONE concise answer + sources.
// Nothing here is hardware-verified.

import Foundation

/// What a task is. Wire / log value is the raw value.
enum TaskKind: String, Codable, Sendable, CaseIterable {
    /// `quick_search` (POST /api/device/search/quick): a few seconds.
    case quick
    /// The `research` tool and a slow quick check promoted at 8 s: POST /api/device/search/longer,
    /// server budget `TaskLimits.longerLookServerBudget` (BUILD_B_PLAN §3.3.1).
    case longerLook = "longer_look"
    /// Glasses camera look. Single lane (one camera): a new look may supersede an older one.
    case look
    /// A voice memo: running while it records, then `writingNotes` while it is transcribed and
    /// summarised; done when it is saved in the vault.
    case memo
    /// Wave 2 cloud bridge (docs/wave2/cloud-bridge-design.md §5.3): a job on Aster's machine (`do_task`). It runs in the
    /// cloud, so it never counts toward `TaskLimits.maxRunning` and survives a new conversation's `.reset`.
    case job
}

/// Why a task was cancelled (logs and the Tasks lines).
enum TaskCancelReason: String, Codable, Sendable, CaseIterable {
    /// "cancel the trains one", the lens Cancel, the phone row's Cancel.
    case wearer
    /// The conversation ended (OFF). Never on a Realtime renewal (BUILD_B_PLAN §2 R3).
    case session
    /// Refused at start: `TaskLimits.maxRunning` tasks were already running (never queued silently).
    case cap
    /// Look only: a newer look replaced it (one camera).
    case superseded
}

enum TaskState: Equatable, Sendable {
    case running
    case done
    case failed(code: String, retryable: Bool)
    case cancelled(TaskCancelReason)

    var isTerminal: Bool { self != .running }
}

/// Honest progress words only: evidence we have, never a percentage or an invented count
/// (TASKS_RESEARCH_MEETINGS_SPEC §1.4). The words live in `TaskCopy` (owner T).
enum TaskHint: String, Codable, Sendable, CaseIterable {
    case none
    /// quick / longer look while the request is in flight.
    case searching
    /// quick from 8 s (research-v2 §5): "still checking".
    case stillChecking = "still_checking"
    /// look while the photo is being taken.
    case looking
    /// memo while the HFP mic records.
    case recording
    /// memo after stop, while segments are transcribed and the summary is written.
    case writingNotes = "writing_notes"
    /// Wave 2 cloud bridge: a machine job waits for the wearer (a question or an OK). Part of `TaskBoard.signature`.
    case needsYou = "needs_you"
    /// Wave 2 cloud bridge: a machine job waits for the machine (offline, or no free run slot).
    case machineWaiting = "machine_waiting"
}

/// Wave 2 cloud bridge (crit B7): a running machine job's state for the model's Tasks line, in app-built words only. It
/// carries no text at all, so the machine's steps, found lines, questions, options and confirm targets can never reach
/// the session instructions through the board; they reach the model only in quoted user-role notes and task_result
/// outputs. The hands coordinator sets it (`TaskBoard.noted`); the words live in `TaskLines`.
enum TaskJobNote: String, Equatable, Sendable, CaseIterable {
    case running
    /// The machine's run slots are full.
    case waitingForSlot = "waiting_for_slot"
    /// Not started: the machine is offline (an errand waits for it).
    case queuedOffline = "queued_offline"
    /// Started, then the machine stopped answering (stalled).
    case machineOffline = "machine_offline"
    /// A question waits for a pinch on its lens card.
    case needsChoiceOnLens = "needs_choice_on_lens"
    /// A question was asked aloud (the lens is off); his spoken answer goes through task_reply.
    case needsSpokenAnswer = "needs_spoken_answer"
    /// A question waits on the phone (its card would not fit the lens).
    case needsChoiceOnPhone = "needs_choice_on_phone"
    /// An OK before a send or a post waits for a pinch on its lens card.
    case needsOKOnLens = "needs_ok_on_lens"
    /// An OK waits on the phone (a delete, or the lens is away).
    case needsOKOnPhone = "needs_ok_on_phone"
    case cancelling
    case stopping

    /// The board hint that goes with the note (`TaskBoard.noted` sets both, so they never disagree).
    var hint: TaskHint {
        switch self {
        case .needsChoiceOnLens, .needsSpokenAnswer, .needsChoiceOnPhone, .needsOKOnLens, .needsOKOnPhone: return .needsYou
        case .waitingForSlot, .queuedOffline, .machineOffline: return .machineWaiting
        case .running, .cancelling, .stopping: return .none
        }
    }
}

/// Key into the phone's in-RAM result store (`TaskResults`, owner T). Quick / longer look: the
/// sanitised answer, facts and sources; look: the answer text; memo: the vault memo id.
struct TaskResultRef: Equatable, Sendable, Hashable {
    let key: String
    /// Build B review fix: the result can be put on the lens as a card (lens / phone Open is offered only
    /// then). An UNSURE result is still askable by voice (`task_result`) but has no card.
    var showable: Bool = true

    init(key: String, showable: Bool = true) {
        self.key = key
        self.showable = showable
    }
}

/// One task on the board. `number` is 1, 2, 3… in start order within one conversation and is never
/// reused in it; a Realtime renewal (make-before-break or not) is the same conversation.
struct TaskItem: Equatable, Sendable, Identifiable {
    /// The Realtime call id (quick / longer look / look), "promoted_<quick id>" for a promotion,
    /// or "memo_<uuid8>" for a memo.
    let id: String
    let number: Int
    let kind: TaskKind
    /// <= `TaskLimits.titleMaxCharacters` visible characters, cut at a word boundary (TaskTitle, owner T).
    var title: String
    /// The model's own query (<= 60 characters) for the Tasks context lines. RAM only.
    var query: String
    var state: TaskState
    var hint: TaskHint
    /// Monotonic seconds (ProbeClock).
    let startedAt: Double
    var finishedAt: Double?
    var resultRef: TaskResultRef?
    /// The wearer saw the result card or heard the answer ("given" in the Tasks lines).
    var opened: Bool
    /// The quick call id a longer look was promoted from (nil otherwise).
    var promotedFrom: String?
    /// Wave 2 cloud bridge (design §5.3): a machine job's panel tail (at most `TaskLimits.jobDetailMaxCharacters`):
    /// "£84 so far", "Google Flights". It may carry the machine's words, so it goes to the lens and the phone only, never
    /// into the model's Tasks lines (crit B7). nil for every other kind.
    var detail: String?
    /// Wave 2 cloud bridge (crit B7): a machine job's state words for the Tasks lines; nil for every other kind.
    var jobNote: TaskJobNote?

    init(id: String, number: Int, kind: TaskKind, title: String, query: String, state: TaskState = .running,
         hint: TaskHint = .none, startedAt: Double, finishedAt: Double? = nil, resultRef: TaskResultRef? = nil,
         opened: Bool = false, promotedFrom: String? = nil, detail: String? = nil, jobNote: TaskJobNote? = nil) {
        self.id = id
        self.number = number
        self.kind = kind
        self.title = title
        self.query = query
        self.state = state
        self.hint = hint
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.resultRef = resultRef
        self.opened = opened
        self.promotedFrom = promotedFrom
        self.detail = detail
        self.jobNote = jobNote
    }

    var isRunning: Bool { state == .running }

    /// A slow quick check promoted to a longer look runs as this prefix + its call id (`ToolRouter.promoteQuick`).
    static let promotedPrefix = "promoted_"

    /// Quality 25 Oct r3 follow-up: the model's call a task id stands for (a promotion's quick check, else the id itself).
    /// The journal routes a promoted look's result and events by it and makes it private with its call.
    static func callId(of taskId: String) -> String {
        taskId.hasPrefix(promotedPrefix) ? String(taskId.dropFirst(promotedPrefix.count)) : taskId
    }
}

/// What producers report to the board (ToolRouter for quick / longer look, the look path, the memo
/// controller). A late event for an unknown id, or a terminal event for a terminal task, is ignored.
enum TaskEvent: Equatable, Sendable {
    case started(id: String, kind: TaskKind, query: String, at: Double, promotedFrom: String?)
    case hint(id: String, TaskHint)
    case finished(id: String, result: TaskResultRef?, at: Double)
    case failed(id: String, code: String, retryable: Bool, at: Double)
    case cancelled(id: String, reason: TaskCancelReason, at: Double)
    /// The wearer saw / heard the result (lens Open, voice "what did the second one find?", phone).
    case opened(id: String)
    /// Retention sweep (done / failed lines leave the board after their linger).
    case tick(at: Double)
    /// A new conversation (after OFF): the board empties and numbers restart at 1. Wave 2 cloud bridge (crit S10): machine
    /// jobs are kept (running, or done and not opened for under 10 min) with their ids and numbers, and numbering then
    /// continues after the highest kept number.
    case reset
}

/// Shared limits (BUILD_B_PLAN §1 decisions B-D1…B-D4). [HW H1] marks lens-fit constants.
enum TaskLimits {
    /// Founder brief (Build B): up to 3 tasks at once, all kinds together. A 4th is refused with
    /// `too_many_tasks`; nothing is queued silently.
    static let maxRunning = 3
    /// Task lines on the idle Activity panel; the last gets " · +N" when more exist [HW H1].
    static let panelLines = 3
    /// The panel is re-sent at most once per this many seconds, only when its text changed
    /// (STABILITY_SPEC; TASKS spec §2.4). Mic-truth changes (memo start/stop, a wearer cancel) go at once.
    static let panelMinInterval: Double = 5
    static let titleMaxCharacters = 18
    /// One panel line (LensBudget.meta).
    static let lineMaxCharacters = 34
    /// Wave 2 cloud bridge (design §5.3): a machine job's panel tail (`TaskItem.detail`).
    static let jobDetailMaxCharacters = 16
    /// A done task leaves the board 60 s after it was opened, or 10 min after it finished unopened.
    static let doneOpenedLinger: Double = 60
    static let doneUnopenedLinger: Double = 600
    /// A failed line stays 30 s (an idle wearer has time to see it).
    static let failedLinger: Double = 30
    /// Longer look (BUILD_B_PLAN §3.3.1): the server's whole-stage budget, and the phone's deadline
    /// (server budget + connect/transfer margin). Never minutes.
    static let longerLookServerBudget: Double = 18
    static let longerLookPhoneDeadline: Double = 22
    /// At most this many web searches inside one longer look.
    static let longerLookMaxSearches = 3
    /// The old-server fallback's whole budget (the research stream, live 00012 has no /search/longer).
    static let longerFallbackSeconds: Double = 25

    /// Review fix: what is left of the fallback's budget after `elapsed` seconds on the /search/longer
    /// attempt (at least 1 s, so a slow 404 still gets one try, never an instant failure).
    static func longerFallbackBudget(elapsed: Double) -> Double {
        max(1, longerFallbackSeconds - max(0, elapsed))
    }
}

/// One line of the lens Activity panel (`LensContent.activity`). Built by `TaskCopy` / `LensFrames`
/// (owner T) from the board: `<glyph> <title> · <tail>`, the glyph drawn separately.
struct ActivityLine: Equatable, Sendable {
    let taskId: String
    let glyph: LensGlyph
    /// <= `TaskLimits.lineMaxCharacters` visible characters, never cut mid-word.
    let text: String
}
