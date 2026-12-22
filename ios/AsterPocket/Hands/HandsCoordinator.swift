// Cloud bridge (docs/wave2/cloud-bridge-design.md §5.2-§5.11, §8, §9; crits B2, B4, B6, B8, B9, B13, B15, B16, S4, S8,
// S9, S10, S12, S13, S17, S19, S20, S26, S27; wave-2 build plan steps P8b and P8c): the coordinator, Aster's machine on
// the phone.
//
// - The router's machine tools (HandsToolHost): do_task decided at once from the machine state the phone holds, the
//   create POST in the background (B9); task_reply grounded in his words (B8), "sent" only when decide took the answer
//   (its refusal is what the model reads otherwise); stop_everything. A refusal for the response a tool came in
//   (HandsOriginGuard, B8) is decided by the router from its own books.
// - The board projection: each job is a `.job` item whose id is the do_task call id; its Tasks-line note comes from
//   HandsProjection (app words only, B7), its panel tail from HandsLensCopy.panelTail, its number from the board.
// - L1: the job's work slot for its first 10 s and for 8 s after task_result (the router's publishWork falls back to it).
// - The job delivery queue (results, failures, questions, redeliveries), served by the router's tick through its
//   delivery gate (HandsDeliveryGate) and HandsDeliveryPolicy: the card first, the chime, the framed note, one create
//   with a `.job` delivery and the "machine_result" reason (so B8 knows the response). A delivery owed again comes back
//   here (machine framing, crit S13); a renewal re-quotes it (handOverNote). With no conversation the queue is served at
//   once, and what still waits when a conversation ends is served then (the phone: a local notification with generic
//   words, crit S17; design §5.11).
// - P8c, the lens: the frames it put up are its own (`handleLensTap` for their decision buttons and Retry); the
//   context's "Lens shows" line names a result or failure card by its board number, never its words (crit B7); a decided
//   card keeps its L9 note for 2.5 s, then leaves (crit S8), or with no card up the task line says it; a decision card
//   is parked while the camera runs and shown again after it, at most 30 s, then phone-only (design §9 case 31: capture's
//   cameraBusy is not in this tree); a pending card or the undo window is shown again when the lens comes back (at most
//   two automatic re-shows, crit S26).
// - Decisions and the undo window: an approved send or post is held `handsSendUndoSeconds` behind L4b's Cancel; the
//   countdown runs only while that Cancel shows (crit B2: it pauses while Aster speaks, the mic is closed or the card is
//   off the lens, and resumes with at least 3 s left); a spoken "cancel" denies it (crit B4). Approvals on the phone run
//   on the phone's own banner. A window whose item is settled elsewhere, expires, or whose job closes ends with nothing
//   posted; one whose job he cancels, or whose Cancel stays hidden for 2 min, is denied (fail closed), so it never sends
//   for a job he called off and never holds job deliveries for long. The approve goes only for the item it was given
//   for, still open and undecided, with the machine not stopped (a resync's snapshot that replaced the item ends it).
// - A job being cancelled or stopped takes no decision (WIRE §4 Decide: 409 job_closed, and hands_halted for an approve
//   while stopped): his cancel (or stop everything) takes its question and OK cards off the lens and out of the queue,
//   and a decision that still arrives for it is refused on the phone, never held or posted. Payments are parked: decide
//   refuses an approve of an OK that names one, and any answer to a question that names one in its question, header or
//   any option (HandsPaymentGuard); such a question is no lens card and is never asked aloud either.
// - Stop everything: the POST, the running lookups cancelled, L7 "Stopping…" until the bridge's halted notice, then its
//   counts, or "Stop sent · Machine not answering" after 10 s (crit B6). One utterance is one stop: the phone's parse
//   and the model's stop_everything for the same words both arrive, in either order, and a second stop within 10 s
//   sends, shows and says nothing.
// - Memory (design §5.10): History cards ("Machine: …", never a preview or the summary) in the conversation the job
//   was asked in; a result that lands after it ended goes into that conversation's archive as an aside, right behind its
//   ask (crit S9); off the record neither. A result is journaled only in the conversation it was asked in (design S9,
//   crit C11). A private result keeps only its label there, in RECENT CONVERSATION and the archive, and is never
//   journaled (design §9 case 18); the model hears only where it is (its note and task_result,
//   HandsNotes.privateResult), never its fields, so Aster has nothing of it to say. A job asked off the record stays
//   off the record in a later conversation on the record: no journal record, no note and no spoken result there, and
//   none of its words in its Tasks line or in task_result (its state alone); its lens card or the phone carries it. A
//   conversation that goes off the record takes the jobs started in it so far with it (conversationWentOffRecord), also
//   when History lost its record while the call went on.
// - The app's side (P8c): the lane probe and the pump (crits S19, S20; a Jobs or Machine screen counts only with the
//   app in front), the switch (crit S27: off answers pending OKs "Don't" and stops the pump; design §5.11: nothing more
//   acts, its cards leave the lens and its board lines go until a conversation after it is on again), the voice phrases'
//   context, a conversation's start (the board re-seeded from the store and the newest unopened result shown once, crit
//   S10) and end (the jobs whose lines are gone and that need nothing more leave the tracked list), the Jobs route of a
//   notification tap.
// - P9, the phone's screens (design §1.8, §5.8, §5.11; decisions CB12, CB14): what the Jobs list, a job's detail, the
//   Home row and Aster's machine read; a row's buttons on any job the phone holds (also one the board never saw), only
//   what the screen offers and nothing while it is read-only (the switch off, no lane), and a decision only on the item
//   its row showed (a tap or a typed answer that lands after the machine moved on acts on nothing); Approve on the phone
//   held in the phone's own undo window; Run again with his original words; Remove from phone; Stop everything and
//   Resume (the phone says nothing: he is looking at it); pairing by a code plus four words, then Approve (the state is
//   asked again at once, and notifications are asked for once, with Aster in front); Forget this machine (a send in its
//   undo window is denied first, crit S27).
// - One held send or post at a time (lens, band or phone): a second Approve while one waits in its window is refused,
//   so the first always ends approved or denied, never dropped; another send's or post's OK card on the lens leaves it
//   for the window and comes back after it as a new frame. A job made again (Try again, Run again) is off the
//   record when its original was or the conversation is now, and a second tap while it is still open is that same job.
// - W2 fast answers TF-1 follow-up: a delivery's result chime goes through the router's `playResultChime`, which notes
//   it for the conversation's thinking ack (none follows it, even while its create waits); its other chimes as before.
// What it needs from the conversation and the lens comes through `readings`, `lens` and `conversation`
// (ConversationController+Hands and AppModel+Hands wire them). With `flagHands` off (the default) nothing reaches the
// network: no probe, no pump, no `hands` on the voice call. Logs: codes, counts and ms only (design §8). Nothing here has
// run against aster-api with the lane, the bridge, the phone or the glasses.

import Combine
import Foundation

/// What the conversation tells the coordinator (ConversationController+Hands; AppModel+Hands adds the wear).
struct HandsConversationReadings: Equatable, Sendable {
    /// A voice call is live (it has not ended).
    var conversationLive = false
    var quiet = false
    /// Seconds since the last side-talk turn (`lastSideTalkAt`), nil when there was none.
    var sinceSideTalk: Double?
    /// DAT DonState and HingeState names ("unknown" is not refused).
    var don = "unknown"
    var hinge = "unknown"
    /// The conversation is off the record (the job still runs; no History or aside).
    var offRecord = false
    /// The wearer line before the current turn (B16: only a VAD split of the same turn joins `heard`). Not set on s1023
    /// (ConversationController.handsReadings): `heard` holds the current turn only, the safe side.
    var previousLine: HandsHeardLine?
    /// When the live conversation began: an item that arrived before it is never spoken unprompted.
    var conversationStartedAt: Date?
    /// Responses that answered a side-talk turn (`sideTalkItemIds`), for B8.
    var sideTalkResponseIds: Set<String> = []
    /// P8c (design §9 case 31): a camera look runs; no decision card goes up meanwhile.
    var cameraBusy = false
}

/// The lens as the coordinator uses it. ConversationController+Hands conforms: app cards only while the lens is up
/// (`.available`), never restarting it (crit B1); decision cards through LensController.presentDecisionCard (P8a).
@MainActor
protocol HandsLensHost: AnyObject {
    /// The lens is up (`LensController.availability == .available`).
    var handsLensAvailable: Bool { get }
    /// The age in seconds of the app card on the lens, nil when there is none (crit S2).
    var handsLensCardAge: Double? { get }
    /// A decision card is on the lens (`LensController.decisionCardUp`): the machine's, or (Wave 2 capture C6) a
    /// capture card that asks (Add, a pick).
    var handsDecisionCardUp: Bool { get }
    /// The id of the card frame on the lens now, nil when none.
    var handsFrameOnLens: String? { get }
    /// int-next-4 fix-up: `handsFrameOnLens` only while it is also the card slot's frame the glasses acknowledged, as the
    /// "Lens shows" line counts it: nil while a newer card's send is on its way (the glasses still show the old one, which
    /// is about to go) or after that send timed out.
    var handsFrameShown: String? { get }
    /// L5-L8. `replacingWork`: the job banner it replaces in one send; `expectSpeech`: a create follows.
    func presentHandsCard(_ card: HandsCard, replacingWork: String?, expectSpeech: Bool) async -> LensToolResult
    /// The same with the job's board number: the context's "Lens shows" line names a result or failure card by it, never
    /// its words (crit B7).
    func presentHandsCard(_ card: HandsCard, task: Int?, replacingWork: String?, expectSpeech: Bool) async -> LensToolResult
    /// L3, L4, L4b.
    func presentHandsDecision(_ card: HandsCard, until: Date?, task: Int?) async -> LensToolResult
    func clearHandsCard(_ frameId: String)
    /// Crit B2: the undo card is on the lens with its Cancel showing, and the mic is open.
    func handsCancelShowing(_ frameId: String) -> Bool
    /// Crit S8: L9 on this card for 2.5 s; false when it is not the card on the lens (or had its note).
    func handsFlashNote(_ text: String, on frameId: String) -> Bool
}

extension HandsLensHost {
    func presentHandsCard(_ card: HandsCard, task: Int?, replacingWork: String?, expectSpeech: Bool) async -> LensToolResult {
        await presentHandsCard(card, replacingWork: replacingWork, expectSpeech: expectSpeech)
    }
    var handsFrameOnLens: String? { nil }
    var handsFrameShown: String? { handsFrameOnLens }
    func handsCancelShowing(_ frameId: String) -> Bool { false }
    func handsFlashNote(_ text: String, on frameId: String) -> Bool { false }
}

/// The conversation's memory side (ConversationController+Hands): B8's side-talk reading, the History record now, the
/// ask lines, History cards and the late aside (crit S9).
@MainActor
protocol HandsConversationHost: AnyObject {
    func handsIsSideTalkResponse(_ responseId: String?) -> Bool
    /// The History record now (nil between conversations) and its start.
    var handsConversationId: UUID? { get }
    var handsConversationStartedAt: Date? { get }
    /// The do_task ask's archive line id, while the conversation that asked holds it.
    func handsAskLineId(callId: String) -> UUID?
    /// A History card in the current conversation (never off the record). `journalPrivate` (Quality 25 Oct r3 final
    /// fix-up): the card of a job asked in a private turn, which the journal keeps private (History keeps it as it is).
    func handsAppendHistoryCard(kind: String, summary: String, sent: Bool, visual: HistoryVisual?, journalPrivate: Bool)
    /// Crit S9: a late result's aside in the conversation the job was asked in. True when it was archived.
    func handsArchiveLateResult(conversation: UUID, startedAt: Date, line: MemoryTranscriptLine, after: UUID?) -> Bool
    /// Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 3): the do_task `callId` was made in a turn the
    /// wearer asked to keep private (RECENT CONVERSATION's own log).
    func handsCallIsPrivate(_ callId: String) -> Bool
    /// Quality 25 Oct r3 final fix-up (the final skeptic's should-fix 1): a private job's board line is a private call of
    /// the conversation open now, in RECENT CONVERSATION's log and in the journal, as a private turn's do_task call is
    /// there. A job made again (Try again, Run again) has a line ("retry_<id>") that is no call of the model's, so
    /// neither took its result, its card or the reply that gives it as private.
    func handsNotePrivateCall(_ callId: String)
}

/// Local notifications (design §5.9, crit S17; AppModel+Hands' HandsLocalNotifier on UNUserNotificationCenter).
@MainActor
protocol HandsNotifying: AnyObject {
    func post(_ content: HandsNotificationContent)
    func withdraw(ids: [String])
    /// Design §5.9 (P9): asks iOS for notifications while it has never been asked, with Aster in front (at a pairing).
    func askPermissionOnce() async
}

extension HandsNotifying {
    func askPermissionOnce() async {}
}

/// A machine tool's function output, and whether the model must now speak (ResponseOrdering's `otherToolNeedsAnswer`).
struct HandsToolAnswer: Equatable, Sendable {
    var output: JSONValue
    var needsAnswer: Bool
}

/// What the router (and the conversation, through it) asks of the machine side. The router holds it weakly
/// (`ToolRouter.hands`); every hook is a no-op without it.
@MainActor
protocol HandsToolHost: AnyObject {
    /// do_task, decided at once (B9). `refusal`: HandsOriginGuard's verdict for the response it came in (B8).
    func doTask(_ call: RealtimeFunctionCall, refusal: HandsOriginGuard.Refusal?, responseHadAudio: Bool) -> HandsToolAnswer
    /// task_reply. `origin`: who started the response (a wearer turn's words may still be on their way).
    func taskReply(_ call: RealtimeFunctionCall, refusal: HandsOriginGuard.Refusal?, origin: ResponseOrigin?) async -> HandsToolAnswer
    func stopEverything(source: HandsStopSource) -> HandsToolAnswer
    /// B8: the response answered a side-talk turn.
    func isSideTalkResponse(_ responseId: String?) -> Bool
    /// Board items the coordinator owns (machine jobs, by board id = the do_task call id).
    func ownsBoardItem(_ boardId: String) -> Bool
    func cancelJob(boardId: String, source: String) -> Bool
    func taskResult(boardId: String, number: Int) -> JSONValue?
    /// Board ids of jobs asked off the record while the conversation now is on the record (a later one): the context's
    /// Tasks lines name them without his words (design §5.10).
    var offRecordJobIds: Set<String> { get }
    /// Quality 25 Oct r3 final merge: board ids of jobs asked in a private turn, read from a conversation other than the
    /// one they were asked in: the context's Tasks lines name them without his words too ("(private)").
    var privateJobIds: Set<String> { get }
    /// The conversation now went off the record (ConversationController.setOffRecord): the jobs asked in it so far go off
    /// the record with it (design §5.10).
    func conversationWentOffRecord()
    func openJob(boardId: String, source: String) -> Bool
    func retryJob(boardId: String) -> Bool
    /// L1: the job banner the lens should show now (nil when none).
    func jobWorkSlot(now: Double) -> LensWorkSlot?
    var hasJobBanner: Bool { get }
    /// The router's tick: banners that ran out end, and the next job delivery goes when `gate` and the policy allow.
    func deliverJobsIfReady(gate: HandsDeliveryGate)
    /// A job delivery owed again (spoken over): back to the job queue with machine framing.
    func redeliver(_ delivery: ResultDelivery)
    /// Quality 25 Oct r3 final merge: the wearer's Stop (`ToolRouter.cancelPendingDelivery`) takes these job deliveries
    /// owed again out of the queue, never given; the board ids it took.
    func dropRedeliveries(_ boardIds: Set<String>) -> [String]
    /// The framed note to quote again on a renewed call (crit S13); nil when the job has nothing to give.
    func handOverNote(for delivery: ResultDelivery) -> String?
    /// Board ids of job deliveries waiting in the queue (RECENT CONVERSATION's "not told yet").
    var owedJobIds: Set<String> { get }
    /// The context's machine line (nil with the machine off).
    var machineLine: String? { get }
    /// Appended to the router's task signature: a change refreshes the model's context.
    var signature: String { get }
    /// B10: an unsure quick result's note offers the machine.
    var autoLiveActive: Bool { get }
    /// A send's undo window runs (job deliveries and hands lines wait, crit B2).
    var undoWindowOpen: Bool { get }
    // P8c: the conversation's voice paths (design §5.7; crits B4, S23).
    /// The stop and resume phrases the phone parses now.
    var voiceCommandContext: HandsCommandContext { get }
    /// Crit B4: a whole-utterance deny word in the undo window denies the held send. True when it did.
    func denyHeldApprovalByVoice(_ utterance: String) -> Bool
    @discardableResult
    func stopAll(source: HandsStopSource) -> Int
    /// A stop went out less than `HandsCoordinator.stopDedupeSeconds` ago (and the machine was not resumed since): the
    /// same "stop everything" again sends, shows and says nothing more.
    var stopInFlight: Bool { get }
    func resumeMachine()
    /// Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 3): the turns of these do_task calls are private
    /// now ("Keep that private." after them, a "Privately, …" line that landed after the call).
    func noteCallsPrivate(_ callIds: [String])
}

/// A decision on a machine question or OK.
enum HandsDecisionInput: Equatable, Sendable {
    case choice(Int)
    case text(String)
    case approve
    case deny

    /// An answer to a question (an option, or a typed answer).
    var answers: Bool {
        switch self {
        case .choice, .text: return true
        case .approve, .deny: return false
        }
    }
}

/// A request to open the Jobs screen (a notification tap; P9's screen follows it). `jobId` nil: the list.
struct HandsJobsRequest: Equatable, Sendable {
    let jobId: String?
    let at: Date
}

/// A pairing step's answer (P9's pairing sheet; design §1.8, decision CB12).
enum HandsPairOutcome: Equatable, Sendable {
    /// The code is claimed for this phone: the machine's name and its four words, to check against its terminal.
    case claimed(HandsPairClaimReply)
    case paired
    /// What to tell him (HandsPresentation.pairingFailure).
    case failed(String)
}

@MainActor
final class HandsCoordinator: ObservableObject, HandsToolHost {
    /// L1 for a job's first seconds, and again after "how's it going?" (design §5.5).
    static let bannerSeconds: Double = 10
    static let bannerAgainSeconds: Double = 8
    /// task_reply holds its output this long for his words to land (input transcription is asynchronous).
    static let transcriptWait: Double = 2
    /// Crit B2: a paused undo window resumes with at least this much left.
    static let undoResumeFloor: Double = 3
    /// Crit S10: results not given yet are re-seeded this long after they closed; shown once only this long after they
    /// were checked.
    static let reseedResultWindow: TimeInterval = 2 * 3600
    static let reshowResultWindow: TimeInterval = 30 * 60
    /// Board ids of jobs re-seeded from the store (no do_task call id of this app run).
    static let seedPrefix = "hands_"
    /// One "stop everything" is one stop: the phone's parse of the words and the model's stop_everything for the same
    /// turn can both arrive, in either order. Another within this long of the last one sends, shows and says nothing.
    static let stopDedupeSeconds: Double = 10

    let router: ToolRouter
    private(set) var api: any HandsAPIClient
    let store: HandsStore
    private let log: ProbeLog
    var settings = ExperienceSettings()
    weak var lens: HandsLensHost?
    weak var conversation: HandsConversationHost?
    var readings: () -> HandsConversationReadings = { HandsConversationReadings() }
    var clock = HandsLensClock()
    /// The events long-poll (AppModel+Hands); nil in tests that do not need it.
    var pump: HandsEventPump?
    var notifier: HandsNotifying?
    /// L9's time on a decided card (crit S8), the camera park limit (design §9 case 31), L7's wait for the halted
    /// notice (crit B6), and the longest a held send may wait for its window to run out (fail closed: Cancel kept
    /// hidden that long means no send). Tests shorten them.
    var decidedNoteSeconds: Double = 2.5
    var cameraParkSeconds: Double = 30
    var stopAckWaitSeconds: Double = HandsLensCopy.stopAckWaitSeconds
    var holdCapSeconds: Double = 120
    /// The Jobs screen to open (a notification tap); P9's screen follows it.
    @Published private(set) var jobsRequest: HandsJobsRequest?
    /// The Jobs and Machine screens are visible (P9 sets them; the pump runs while they are, crit S20).
    var jobsScreenVisible = false { didSet { if jobsScreenVisible != oldValue { updatePump() } } }
    var machineScreenVisible = false { didSet { if machineScreenVisible != oldValue { updatePump() } } }
    /// The app is in front (AppModel's scene phase): those screens count for the pump only then (crit S20; SwiftUI sends
    /// no onDisappear when the app goes to the background).
    var appActive = true { didSet { if appActive != oldValue { updatePump() } } }

    /// A job this phone tracks: started here (do_task), or re-seeded from the store at a conversation start (crit S10).
    private struct Tracked {
        let boardId: String
        let clientJobId: String
        var jobId: String?
        let call: HandsDoTaskCall
        /// The router's clock at do_task (or at the re-seed).
        let startedAt: Double
        let createdAt: Date
        var cancelAfterCreate = false
        /// The create was refused: the job the phone made of it (L6, task_result).
        var failedLocally: HandsJob?
        /// The conversation it was asked in, its start, and whether it is off the record: asked off the record, or that
        /// conversation went off the record since (design §5.10, crit S9).
        var conversationId: UUID?
        var conversationStartedAt: Date?
        var offRecord = false
        /// Quality 25 Oct r3 landing fix-up: asked in a turn the wearer asked to keep private (HandsJobMemo.isPrivate).
        var isPrivate = false
        /// The coordinator's mark of the conversation it was started in (`conversationMark`; nil when it was started
        /// between conversations, or re-seeded from the store).
        var conversationMark: UUID?
        /// Removed from the phone's list (P9): the job as it was, so the board line keeps answering for it.
        var removedCopy: HandsJob?
        /// The board number its line had, so a re-seeded line (the switch on again) comes back with it. Never job.no:
        /// that is the workspace's job counter, not a task number (WIRE §2).
        var boardNumber: Int?
        /// Quality 25 Oct r3 final fix-up: the board line of the job it was made again of (Try again, Run again), so a
        /// request that makes that job's turn private makes it private too (`noteCallsPrivate`).
        var againOf: String?
    }

    /// Quality 25 Oct r3 final fix-up: the job a job made again (Try again, Run again) is made of, as `start` takes it:
    /// its board line (nil for a job of an earlier app run that no line tracks) and the conversation it was asked in.
    private struct Original {
        let boardId: String?
        let conversationId: UUID?
        let conversationStartedAt: Date?
    }

    /// Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 3): a private job's query on the board, so its
    /// Tasks line in a later conversation's context holds none of its words (TaskLines: `Task 2 machine job "(private)"`).
    static let privateQuery = "(private)"

    private struct Delivery: Equatable {
        enum Kind: Equatable { case result, failed, needsYou, redelivery }
        let boardId: String
        let kind: Kind
        let arrivedAt: Date
        /// The router's clock when it was queued.
        let queuedAt: Double
    }

    /// A send or post approved and held for its undo window (crit B2). One at a time: `decide` refuses a second hold.
    private struct HeldApproval {
        let jobId: String
        let ref: String
        let boardId: String?
        let source: HandsDecisionSource
        let confirm: HandsConfirm
        let label: String
        /// When it was approved (the fail-closed cap counts from here).
        let heldAt: Date
        let total: Double
        var remaining: Double
        /// L4b on the lens (a lens or band approval); nil until it went up, and for a phone approval.
        var frameId: String?
        /// The countdown ran on the last check, and has ever run (the resume floor applies after a pause only).
        var running = false
        var hasRun = false
    }

    /// A card this coordinator put on the lens: its taps are its own (design §5.5).
    private struct OwnedFrame: Equatable {
        let boardId: String
        let jobId: String?
        /// The question's or OK's ref (decision cards only).
        let ref: String?
        let kind: HandsCard.Kind
        /// Decided (or answered elsewhere): its buttons do nothing more while its note shows.
        var decided = false
    }

    /// Stop everything waiting for the bridge's halted notice (crit B6).
    private struct StopRequest {
        let at: Date
        let jobs: Int
        let approvedActs: Int
        var frameId: String?
    }

    private var tracked: [Tracked] = []
    private var bannerUntil: [String: Double] = [:]
    private var queue: [Delivery] = []
    /// A held send's window starting or ending redraws the Jobs screen at once (P9: its row turns into the countdown).
    private var heldApproval: HeldApproval? {
        didSet { if (oldValue == nil) != (heldApproval == nil) { objectWillChange.send() } }
    }
    private var holdTask: Task<Void, Never>?
    private var ownedFrames: [String: OwnedFrame] = [:]
    private var stopRequest: StopRequest?
    private var stopAckTask: Task<Void, Never>?
    /// The last stop that went out, and the open jobs it stopped (a repeated tool call's output). "Resume the machine"
    /// clears it, and so does its POST failing (a failed stop may be asked again).
    private var lastStop: (at: Date, jobs: Int)?
    private var nag = HandsNagPolicy()
    private var settingsApplied = false
    /// A conversation runs (AppModel's voiceState observer: from its cold start to its end).
    private var conversationOpen = false
    /// The conversation that runs, as this coordinator marks it (set at its start, nil after its end). History's record
    /// of it can go while the call goes on (Forget everything with "Also delete History", a delete from History) or be
    /// replaced ("forget this conversation"); this mark stays, so "off the record" still finds the jobs started in it.
    private var conversationMark: UUID?
    private var reseedPending = false
    private var reshowPending = false
    /// Jobs whose cancel the phone sent and the lane has not answered yet: no decision is taken for them meanwhile.
    private var cancelSent: Set<String> = []
    /// Board ids of job deliveries being performed (a card or a notification on its way).
    private var delivering: Set<String> = []

    init(router: ToolRouter, api: any HandsAPIClient, store: HandsStore, log: ProbeLog = .shared) {
        self.router = router
        self.api = api
        self.store = store
        self.log = log
    }

    /// A new base URL (Developer): the next calls go to the new server.
    func setAPI(_ api: any HandsAPIClient) {
        self.api = api
        pump?.setAPI(api)
    }

    // MARK: State

    /// The server has no lane, as far as the phone knows (WIRE §1).
    var laneMissing: Bool { api.handsLaneMissing || store.rememberedLane()?.available == false }

    /// The last machine record names a paired machine.
    var machinePaired: Bool { (store.state.machine?.state ?? .never) != .never }

    /// The machine feature is on, the server has the lane and a machine is paired.
    var handsActive: Bool { settings.flagHands && !laneMissing && machinePaired }

    var autoLiveActive: Bool { handsActive && settings.flagHandsAutoLive }
    var undoWindowOpen: Bool { heldApproval != nil }
    var stopInFlight: Bool { lastStop.map { Date().timeIntervalSince($0.at) < Self.stopDedupeSeconds } ?? false }

    var machineLine: String? {
        handsActive ? HandsProjection.machineLine(machine: store.state.machine, halted: store.state.halted, clock: clock) : nil
    }

    var signature: String {
        handsActive ? HandsProjection.signature(machine: store.state.machine, halted: store.state.halted) : ""
    }

    var owedJobIds: Set<String> { Set(queue.filter { $0.kind != .needsYou }.map(\.boardId)) }

    /// The server job of a board item, once its create answered.
    func jobId(forBoardItem boardId: String) -> String? { tracked.first { $0.boardId == boardId }?.jobId }

    /// `hands:"on"` on the next voice call: the switch, the task board, the lane and a paired machine (design §10).
    func voiceCallWantsHands(tasks: Bool) -> Bool {
        settings.flagHands && tasks && (pump?.laneAvailable ?? !laneMissing) && machinePaired
    }

    /// Design §5.7, crit S23: "stop everything" while the machine is on with "Stop everything by voice"; "resume the
    /// machine" too while it is stopped. Never with the machine off (the phrases then go to the model).
    var voiceCommandContext: HandsCommandContext {
        guard handsActive, settings.flagHandsVoiceStop else { return .none }
        return HandsCommandContext(stopEverything: true, resumeMachine: store.state.halted)
    }

    private var lensAvailable: Bool { lens?.handsLensAvailable ?? false }

    private func trackedIndex(board boardId: String) -> Int? { tracked.firstIndex { $0.boardId == boardId } }

    private func trackedIndex(job jobId: String) -> Int? { tracked.firstIndex { $0.jobId == jobId } }

    /// The job behind a board item: the server's, else the phone's own copy (a pending create or a refused one).
    private func jobFor(_ t: Tracked) -> HandsJob {
        if let id = t.jobId, let job = store.state.jobs[id] { return job }
        if let copy = t.removedCopy { return copy }
        if let failed = t.failedLocally { return failed }
        return HandsJob(jobId: "", no: router.taskNumber(t.boardId) ?? 0, state: .queued, kind: t.call.kind,
                        label: t.call.label, understood: t.call.understood, createdAt: t.createdAt,
                        limits: HandsKindLimits.of(t.call.kind).limits)
    }

    /// What do_task decides on (B9): the event pump's view, never a network call.
    private func heldState() -> HandsHeldState {
        var held = HandsHeldState()
        held.settingOn = settings.flagHands
        held.laneMissing = laneMissing
        held.machine = store.state.machine
        held.machineAge = store.snapshot.machineCheckedAt.map { store.now.timeIntervalSince($0) }
        held.halted = store.state.halted
        held.openJobs = store.state.openJobs.count + tracked.filter { $0.jobId == nil && $0.failedLocally == nil }.count
        return held
    }

    /// B13's dedupe input: the jobs this phone started, with their board numbers.
    private func recentJobs() -> [HandsRecentJob] {
        tracked.compactMap { t in
            guard let number = router.taskNumber(t.boardId) else { return nil }
            let state: HandsJobState = t.failedLocally != nil ? .failed : (t.jobId.flatMap { store.state.jobs[$0]?.state } ?? .queued)
            return HandsRecentJob(number: number, request: t.call.request, startedAt: t.startedAt, state: state)
        }
    }

    // MARK: do_task (B9, B13, B16)

    func doTask(_ call: RealtimeFunctionCall, refusal: HandsOriginGuard.Refusal?, responseHadAudio: Bool) -> HandsToolAnswer {
        if let refusal {
            log.log("hands_job_create", data: ["ok": false, "code": .string(refusal.rawValue)])
            return HandsToolAnswer(output: HandsOriginGuard.refusedOutput(refusal), needsAnswer: false)
        }
        let parsed = HandsDoTaskCall.decode(call.arguments)
        let outcome = HandsToolOutput.doTask(parsed, held: heldState(), recent: recentJobs(), now: router.now)
        switch outcome {
        case .refuse(let why):
            log.log("hands_job_create", data: ["ok": false, "code": .string(why.rawValue),
                                               "kind": parsed.map { .string($0.kind.rawValue) } ?? .null])
            if outcome.showsOfflineCard, lensAvailable {
                let card = HandsLensCopy.offlineCard(machine: store.state.machine, clock: clock)
                present(card, boardId: call.callId, replacingWork: nil, expectSpeech: true)
            }
            return HandsToolAnswer(output: HandsToolOutput.refused(why, kind: parsed?.kind), needsAnswer: true)
        case .duplicate(let number):
            log.log("hands_job_create", data: ["ok": true, "dedup": true])
            return HandsToolAnswer(output: HandsToolOutput.duplicate(number: number, lensAvailable: lensAvailable),
                                   needsAnswer: false)
        case .start(let job, let queued):
            let number = start(job, boardId: call.callId, queued: queued)
            let r = readings()
            if HandsAckPolicy.saysAck(jobStarted: outcome.jobStarted, responseHadAudio: responseHadAudio,
                                      lensAvailable: lensAvailable, bannerUp: lensAvailable && hasJobBanner, quiet: r.quiet,
                                      sinceSideTalk: r.sinceSideTalk) {
                // Merged with r2 (design §1.10): owed in r2's queue while its job is open, never said for a job that
                // already failed, finished or was cancelled.
                let boardId = call.callId
                router.speak(HandsVoice.ackLine, reason: HandsReason.ack,
                             stillValid: { [weak self] in self?.ackCause(boardId: boardId) ?? .gone })
            }
            if queued { return HandsToolAnswer(output: HandsToolOutput.queued(number: number), needsAnswer: true) }
            return HandsToolAnswer(output: HandsToolOutput.started(number: number, machine: heldState().freshMachineState,
                                                                   lensAvailable: lensAvailable),
                                   needsAnswer: false)
        }
    }

    /// The board item, the banner and the background create POST of a new job. Returns its board number. `heard` and
    /// `offRecord` (P9): a job made again keeps its original words as heard (never the conversation's current turn), and
    /// is off the record when its original was or the conversation is now. `original`: the job it is made again of (a
    /// private one's job made again is the private turn's conversation's).
    @discardableResult
    private func start(_ job: HandsDoTaskCall, boardId: String, queued: Bool, heard heardAgain: [String]? = nil,
                       offRecord originalOffRecord: Bool = false, isPrivate originalPrivate: Bool = false,
                       original: Original? = nil) -> Int {
        let t = router.now
        router.applyTask(.started(id: boardId, kind: .job, query: job.request, at: t, promotedFrom: nil))
        router.labelExternalTask(boardId, label: job.label)
        router.noteExternalTask(boardId, detail: nil, jobNote: queued ? .queuedOffline : .running)
        let clientJobId = UUID().uuidString.lowercased()
        let r = readings()
        let offRecord = r.offRecord || originalOffRecord
        // Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 3): asked in a private turn, or made again of a
        // private job; a later "Keep that private." that means its turn marks it too (`noteCallsPrivate`).
        let isPrivate = originalPrivate || conversation?.handsCallIsPrivate(boardId) == true
        // Quality 25 Oct r3 final fix-up (the final skeptic's should-fix 1): a job made again of a private turn's job is
        // that turn's conversation's, as its original is, wherever it is made: History, the journal, the archive and the
        // Tasks lines take it there and nowhere else (a Try again in that conversation is its own; a Run again in a later
        // one, or between conversations, is not). Fail closed: no conversation's when the original had none.
        let privateOrigin = isPrivate ? original : nil
        let conversationId = privateOrigin == nil ? conversation?.handsConversationId : privateOrigin?.conversationId
        let conversationStartedAt = privateOrigin == nil ? conversation?.handsConversationStartedAt
            : privateOrigin?.conversationStartedAt
        tracked.append(Tracked(boardId: boardId, clientJobId: clientJobId, jobId: nil, call: job, startedAt: t,
                               createdAt: Date(), conversationId: conversationId,
                               conversationStartedAt: conversationStartedAt, offRecord: offRecord,
                               isPrivate: isPrivate, conversationMark: conversationMark,
                               boardNumber: router.taskNumber(boardId), againOf: original?.boardId))
        // A private job's line is a private call of its own conversation's log and journal (as a private turn's do_task
        // is): its result, its card and the reply that gives it are private there as they land.
        if isPrivate, let added = tracked.last, inItsConversation(added) { conversation?.handsNotePrivateCall(boardId) }
        if settings.flagHandsLensProgress, !queued {
            // L1 at once: the understood line catches a mishearing in the first second.
            bannerUntil[boardId] = t + Self.bannerSeconds
            router.refreshWork()
        }
        let heard = heardAgain
            ?? HandsHeard.lines(current: router.delegate?.toolRouterCurrentTurnUtterance(), previous: r.previousLine)
        let request = HandsToolOutput.createRequest(
            job, clientJobId: clientJobId, heard: heard,
            context: HandsToolOutput.context(now: Date(), timeZone: .current, place: router.delegate?.toolRouterQuickContext().place),
            offRecord: offRecord)
        log.log("hands_job_create", data: ["phase": "sent", "kind": .string(job.kind.rawValue),
                                           "request_len": .int(HandsText.length(job.request)),
                                           "understood": .bool(!job.understood.isEmpty), "heard_n": .int(heard.count),
                                           "label": .bool(job.label != HandsDoTaskCall.fallbackLabel), "dedup": false,
                                           "off_record": .bool(offRecord), "queued": .bool(queued),
                                           "again": .bool(heardAgain != nil)])
        Task { @MainActor [weak self] in await self?.create(request, boardId: boardId) }
        return router.taskNumber(boardId) ?? 0
    }

    private func create(_ request: HandsCreateRequest, boardId: String) async {
        let started = ProbeClock.monoNs()
        do {
            let reply = try await api.handsCreateJob(request)
            guard let i = trackedIndex(board: boardId) else { return }
            tracked[i].jobId = reply.job.jobId
            var changes = store.apply(.created(reply.job))
            changes += store.noteMachine(reply.machine)
            let t = tracked[i]
            // Off the record when the create asked it, or when its conversation went off the record since
            // (conversationWentOffRecord): a reply that lands after he said it never sets the job back on the record.
            store.setMemo(HandsJobMemo(offRecord: request.offRecord || t.offRecord, conversationId: t.conversationId,
                                       conversationStartedAt: t.conversationStartedAt,
                                       askLineId: conversation?.handsAskLineId(callId: boardId), isPrivate: t.isPrivate),
                          for: reply.job.jobId)
            log.log("hands_job_create", data: ["ok": true, "ms": .double(ProbeClock.ms(from: started, to: ProbeClock.monoNs())),
                                               "machine": .string(reply.machine.state.rawValue)])
            handle(changes)
            if let j = trackedIndex(board: boardId), tracked[j].cancelAfterCreate {
                _ = sendCancel(jobId: reply.job.jobId, source: "after_create")
            }
        } catch {
            let code = (error as? AsterAPIError)?.code ?? "transport"
            log.log("hands_job_create", data: ["ok": false, "code": .string(code),
                                               "ms": .double(ProbeClock.ms(from: started, to: ProbeClock.monoNs()))])
            lateRefusal(boardId: boardId, code: code)
        }
    }

    /// B9: the create was refused after do_task had answered "started": the board line fails, L6 goes up, and a framed
    /// note tells the model (quick_search instead for a job he waits on). Off the record stays off the record (design
    /// §5.10): when the job was asked off the record and the conversation now is on the record (a later one: the create's
    /// timeout ran past the change), nothing is said there, no note and no response, so Aster neither names the ask nor
    /// searches for it on the record; its failed line and its L6 card carry it.
    private func lateRefusal(boardId: String, code: String) {
        guard let i = trackedIndex(board: boardId) else { return }
        let t = tracked[i]
        var failed = HandsJob(jobId: "", no: router.taskNumber(boardId) ?? 0, state: .failed, kind: t.call.kind,
                              label: t.call.label, understood: t.call.understood, createdAt: t.createdAt,
                              error: HandsJobError(code: code, text: ""), limits: HandsKindLimits.of(t.call.kind).limits)
        failed.closedAt = Date()
        tracked[i].failedLocally = failed
        router.applyTask(.failed(id: boardId, code: code, retryable: true, at: router.now))
        let elsewhere = offRecordElsewhere(boardId)
        // L6 replaces the banner in one send (the lens ends the banner with it); without a card the banner just ends.
        let bannerUp = bannerUntil.removeValue(forKey: boardId) != nil
        if lensAvailable, let card = HandsLensCopy.failedCard(failed) {
            present(card, boardId: boardId, replacingWork: bannerUp ? boardId : nil, expectSpeech: !elsewhere)
        }
        if bannerUp { router.endJobBanner(boardId) }
        if elsewhere {
            log.log("hands_job_create", data: ["phase": "late_refusal", "off_record": true])
            return
        }
        let number = router.taskNumber(boardId) ?? 0
        router.inject(HandsNotes.lateRefusal(number: number, label: t.call.label, code: code, kind: t.call.kind))
        router.requestResponse(reason: HandsReason.notice, instructions: nil)
    }

    // MARK: task_reply (B8) and stop everything

    func taskReply(_ call: RealtimeFunctionCall, refusal: HandsOriginGuard.Refusal?, origin: ResponseOrigin?) async -> HandsToolAnswer {
        if let refusal {
            log.log("hands_steer", data: ["ok": false, "code": .string(refusal.rawValue)])
            return HandsToolAnswer(output: HandsOriginGuard.refusedOutput(refusal), needsAnswer: false)
        }
        // Design §5.11: with the switch off no answer or steer reaches the machine.
        guard settings.flagHands else {
            log.log("hands_steer", data: ["ok": false, "code": "switch_off"])
            return HandsToolAnswer(output: HandsToolOutput.refused(.unavailable, kind: nil), needsAnswer: true)
        }
        let parsed = HandsTaskReplyCall.decode(call.arguments)
        let target = parsed.flatMap { reply in router.board.task(number: reply.number) }.flatMap { item in
            trackedIndex(board: item.id).map { tracked[$0] }
        }
        let job = target.map(jobFor)
        var utterance = router.delegate?.toolRouterCurrentTurnUtterance()
        let pending = utterance == nil && origin == .wearerVoice
        var outcome = HandsToolOutput.taskReply(parsed, job: job, utterance: utterance, transcriptPending: pending,
                                                lensAvailable: lensAvailable, decisionCardOnLens: decisionShown(job))
        if outcome == .awaitTranscript {
            let deadline = router.now + Self.transcriptWait
            while utterance == nil, router.now < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
                utterance = router.delegate?.toolRouterCurrentTurnUtterance()
            }
            outcome = HandsToolOutput.taskReply(parsed, job: job, utterance: utterance, transcriptPending: false,
                                                lensAvailable: lensAvailable, decisionCardOnLens: decisionShown(job))
        }
        let number = parsed?.number ?? 0
        switch outcome {
        case .answer(let jobId, let ref, let choice, let text):
            // "Sent" only when decide took it. A refusal (a payment, a job being cancelled or stopped, a question settled
            // while his words were on their way) is what the model reads instead, so Aster never says it went.
            let decision = choice.map(HandsDecisionInput.choice) ?? .text(text ?? "")
            if let refused = decide(jobId: jobId, ref: ref, decision: decision, source: .voice) {
                return HandsToolAnswer(output: HandsTaskReplyRefusal(refused).output, needsAnswer: true)
            }
            return HandsToolAnswer(output: HandsToolOutput.sent(number: number), needsAnswer: false)
        case .steer(let jobId, let text, let extend):
            steer(jobId: jobId, text: text, extend: extend)
            if let boardId = target?.boardId { tailNote(boardId, .sent) }   // crit S8: no card for a steer
            return HandsToolAnswer(output: HandsToolOutput.sent(number: number), needsAnswer: false)
        case .awaitTranscript:
            return HandsToolAnswer(output: HandsTaskReplyRefusal.askTheUser.output, needsAnswer: true)
        case .refuse(let refusal):
            return HandsToolAnswer(output: refusal.output, needsAnswer: true)
        }
    }

    /// The stop_everything tool: the model says nothing more, the phone says "Stopped everything." (not again when the
    /// phone already stopped for the same words).
    func stopEverything(source: HandsStopSource) -> HandsToolAnswer {
        let again = stopInFlight
        let jobs = stopAll(source: source)
        if !again { router.speak(HandsVoice.stoppedLine, reason: HandsReason.stopAll) }
        return HandsToolAnswer(output: HandsToolOutput.stopped(jobs: jobs), needsAnswer: false)
    }

    /// Stop everything (design §5.7, crit B6): a held approval is denied, every open job stops, the router's running
    /// lookups are cancelled, the POST goes and L7 waits for the bridge's notice. The caller says the line (the tool path
    /// above; the voice command in ConversationController+Hands; the phone button, P9). Returns the open jobs it stops.
    /// Within `stopDedupeSeconds` of the last stop it is that same stop: only a send held since then is denied, nothing
    /// more is sent or shown, and it returns that stop's count.
    @discardableResult
    func stopAll(source: HandsStopSource) -> Int {
        if heldApproval != nil { cancelHeldApproval(source: source == .phone ? .phone : .voice) }
        if let last = lastStop, stopInFlight {
            log.log("hands_stop_all", data: ["dedup": true, "source": .string(source.rawValue)])
            return last.jobs
        }
        let open = store.state.openJobs.count + tracked.filter { $0.jobId == nil && $0.failedLocally == nil }.count
        let stamp = Date()
        lastStop = (stamp, open)
        // L7's "N sent before the stop": approved sends or posts among the jobs it stops (the phone's own log).
        let approvedActs = store.state.openJobs.filter(\.approvedAct).count
        handle(store.apply(.stopAllRequested))
        for item in router.board.running where item.kind == .quick || item.kind == .longerLook {
            router.cancelTask(id: item.id, source: "stop_all")
        }
        let started = ProbeClock.monoNs()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let reply = try await self.api.handsStopAll(source: source, clientId: UUID().uuidString.lowercased())
                self.log.log("hands_stop_all", data: ["ok": true, "source": .string(source.rawValue), "n": .int(reply.jobs),
                                                      "ms": .double(ProbeClock.ms(from: started, to: ProbeClock.monoNs()))])
            } catch {
                self.log.log("hands_stop_all", data: ["ok": false, "source": .string(source.rawValue),
                                                      "code": .string((error as? AsterAPIError)?.code ?? "transport")])
                if self.lastStop?.at == stamp { self.lastStop = nil }   // not sent: asking again stops again
            }
        }
        stopRequest = StopRequest(at: Date(), jobs: open, approvedActs: approvedActs, frameId: nil)
        presentStopped(ack: nil)
        stopAckTask?.cancel()
        let wait = stopAckWaitSeconds
        stopAckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, wait) * 1_000_000_000))
            guard !Task.isCancelled, let self, self.stopRequest != nil else { return }
            self.presentStopped(ack: nil)   // "Stop sent · Machine not answering"
            self.stopRequest = nil
        }
        return open
    }

    /// L7, honest about the stop (crit B6): "Stopping…" until the halted notice, its counts after it, "Stop sent ·
    /// Machine not answering" after 10 s without it. A later version replaces L7 only while L7 is the card on the lens.
    private func presentStopped(ack: HandsHaltNotice?) {
        guard let request = stopRequest, lensAvailable else { return }
        if let shown = request.frameId, lens?.handsFrameOnLens != shown { return }
        let card = HandsLensCopy.stoppedCard(ack: ack, requestedAt: request.at, now: Date(), stoppedJobs: request.jobs,
                                             approvedActs: request.approvedActs)
        present(card, boardId: "", replacingWork: nil, expectSpeech: false) { [weak self] frameId in
            if self?.stopRequest != nil { self?.stopRequest?.frameId = frameId }
        }
    }

    private func haltAcknowledged(_ notice: HandsHaltNotice) {
        guard stopRequest != nil else { return }
        stopAckTask?.cancel()
        stopAckTask = nil
        presentStopped(ack: notice)
        stopRequest = nil
    }

    /// "Resume the machine" (the voice command and the phone): new jobs may start again. The caller says the line.
    func resumeMachine() {
        lastStop = nil   // a stop after this is a new one
        handle(store.apply(.resumeRequested))
        let started = ProbeClock.monoNs()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let reply = try await self.api.handsResume(clientId: UUID().uuidString.lowercased())
                self.log.log("hands_resume", data: ["ok": true, "halted": .bool(reply.halted),
                                                    "ms": .double(ProbeClock.ms(from: started, to: ProbeClock.monoNs()))])
            } catch {
                self.log.log("hands_resume", data: ["ok": false, "code": .string((error as? AsterAPIError)?.code ?? "transport")])
            }
        }
    }

    func isSideTalkResponse(_ responseId: String?) -> Bool {
        guard let responseId else { return false }
        return readings().sideTalkResponseIds.contains(responseId) || conversation?.handsIsSideTalkResponse(responseId) == true
    }

    // MARK: Board items (cancel_task, the phone row, the lens Cancel, task_result, Open, Try again)

    func ownsBoardItem(_ boardId: String) -> Bool { trackedIndex(board: boardId) != nil }

    func cancelJob(boardId: String, source: String) -> Bool {
        guard let i = trackedIndex(board: boardId), router.board.task(id: boardId)?.isRunning == true else { return false }
        // Design §5.11: with the switch off no Cancel reaches the server.
        guard settings.flagHands else {
            log.log("hands_cancel", data: ["ok": false, "code": "switch_off", "source": .string(source)])
            return false
        }
        if let held = heldApproval, let jobId = tracked[i].jobId, held.jobId == jobId {
            // His cancel of the job also cancels its send waiting in the undo window: denied now, never approved when
            // the window runs out (the lane answers "cancelling"; the job's "closed" event can come much later).
            cancelHeldApproval(source: HandsDecisionSource(rawValue: source) ?? (source == "cancel_task" ? .voice : .phone),
                               outcome: "job_cancelled")
        }
        router.noteExternalTask(boardId, detail: nil, jobNote: .cancelling)
        endBanner(boardId)
        if let jobId = tracked[i].jobId {
            retireDecisions(jobId: jobId)
            _ = sendCancel(jobId: jobId, source: source)
        } else {
            tracked[i].cancelAfterCreate = true
            log.log("hands_cancel", data: ["phase": "after_create", "source": .string(source)])
        }
        return true
    }

    /// POST cancel. Until the lane answers, the job takes no decision (the server answers a decide after the cancel with
    /// 409 job_closed); a failed cancel leaves the job as it was.
    private func sendCancel(jobId: String, source: String) -> Bool {
        let started = ProbeClock.monoNs()
        cancelSent.insert(jobId)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let reply = try await self.api.handsCancel(jobId: jobId, clientId: UUID().uuidString.lowercased())
                self.cancelSent.remove(jobId)
                self.handle(self.store.apply(.cancelRequested(jobId: jobId, state: reply.state)))
                self.log.log("hands_cancel", data: ["ok": true, "source": .string(source), "state": .string(reply.state.rawValue),
                                                    "ms": .double(ProbeClock.ms(from: started, to: ProbeClock.monoNs()))])
            } catch {
                self.cancelSent.remove(jobId)
                self.log.log("hands_cancel", data: ["ok": false, "source": .string(source),
                                                    "code": .string((error as? AsterAPIError)?.code ?? "transport")])
            }
        }
        return true
    }

    func taskResult(boardId: String, number: Int) -> JSONValue? {
        guard let i = trackedIndex(board: boardId) else { return nil }
        let job = jobFor(tracked[i])
        // Off the record stays off the record (design §5.10): asked off the record, from a conversation on the record (a
        // later one), the job's state alone, so Aster says none of it there; its lens card, its banner or the phone still
        // carry it (the side effects below). Either way the lens is named for its open item only while that card is the
        // frame the glasses took (decisionShown), and for its result only while its result card is (resultShown).
        let elsewhere = offRecordElsewhere(boardId)
        let decisionOnLens = decisionShown(job)
        let resultOnLens = resultShown(boardId)
        let output = elsewhere
            ? HandsToolOutput.offRecordTaskResult(job, number: number, lensAvailable: lensAvailable,
                                                  decisionCardOnLens: decisionOnLens, resultCardOnLens: resultOnLens,
                                                  clock: clock)
            : HandsToolOutput.taskResult(job, number: number, now: Date(), lensAvailable: lensAvailable,
                                         decisionCardOnLens: decisionOnLens, resultCardOnLens: resultOnLens, clock: clock)
        if job.isOpen, job.pending?.decided != false, settings.flagHandsLensProgress {
            // "How's it going?": L1 again for 8 s.
            bannerUntil[boardId] = router.now + Self.bannerAgainSeconds
            router.refreshWork()
        } else if job.state == .done {
            showResult(boardId: boardId, job: job)
        } else if takesDecisions(job), let ref = job.pending?.ref, job.pending?.decided == false,
                  nag.takeReshow(ref: ref, asked: true) {
            enqueue(job.jobId, .needsYou)   // his own ask: the pending card again (never for a job being cancelled or stopped)
        }
        var data: [String: JSONValue] = ["state": .string(job.state.rawValue)]
        if elsewhere { data["off_record"] = true }
        log.log("hands_task_result", data: data)
        return output
    }

    func openJob(boardId: String, source: String) -> Bool {
        guard let i = trackedIndex(board: boardId) else { return false }
        let job = jobFor(tracked[i])
        guard job.state == .done, showResult(boardId: boardId, job: job) else { return false }
        log.log("task_open", data: ["task": .int(router.taskNumber(boardId) ?? 0), "kind": "job", "source": .string(source)])
        return true
    }

    /// L5 again (task_result, Open, a conversation's start): his own ask or the first resting moment, so the moved-on
    /// rules do not apply. The line is marked given. `reshow`: the conversation-start re-show (logged as one).
    @discardableResult
    private func showResult(boardId: String, job: HandsJob, reshow: Bool = false) -> Bool {
        guard let result = job.result, let card = HandsLensCopy.resultCard(result, clock: clock), lensAvailable else { return false }
        present(card, boardId: boardId, replacingWork: nil, expectSpeech: false, reshow: reshow)
        router.applyTask(.opened(id: boardId))
        markGiven(job.jobId)
        return true
    }

    /// Try again on a failed job (phone row, the lens L6): the same request as a new job, decided like do_task. It works
    /// outside a live conversation too. P9: it keeps the job's own words as heard, and is off the record when the job was
    /// or the conversation is now.
    func retryJob(boardId: String) -> Bool {
        guard let i = trackedIndex(board: boardId) else { return false }
        let job = jobFor(tracked[i])
        guard job.canRetry else { return false }
        return startAgain(tracked[i].call, heard: job.heard, offRecord: isOffRecord(tracked[i]),
                          isPrivate: jobIsPrivate(tracked[i]), original: original(tracked[i]))
    }

    /// What a job made again of `t` keeps of it (`start`).
    private func original(_ t: Tracked) -> Original {
        let memo = t.jobId.flatMap { store.snapshot.memos[$0] }
        return Original(boardId: t.boardId, conversationId: t.conversationId ?? memo?.conversationId,
                        conversationStartedAt: t.conversationStartedAt ?? memo?.conversationStartedAt)
    }

    /// A job made again (Try again, Run again): decided like do_task, and a second tap while the job the first one started
    /// is still open is that same job (B13's dedupe over this phone's jobs). True when a new job started.
    private func startAgain(_ call: HandsDoTaskCall, heard: [String], offRecord: Bool, isPrivate: Bool = false,
                            original: Original? = nil) -> Bool {
        switch HandsToolOutput.doTask(call, held: heldState(), recent: recentJobs(), now: router.now) {
        case .start(_, let queued):
            start(call, boardId: "retry_" + String(UUID().uuidString.prefix(8)).lowercased(), queued: queued, heard: heard,
                  offRecord: offRecord, isPrivate: isPrivate, original: original)
            return true
        case .duplicate:
            log.log("hands_job_create", data: ["ok": true, "dedup": true, "again": true])
            return false
        case .refuse(let why):
            log.log("hands_job_create", data: ["ok": false, "code": "retry_refused", "why": .string(why.rawValue)])
            return false
        }
    }

    private func steer(jobId: String, text: String, extend: Bool) {
        guard settings.flagHands else { return }   // design §5.11 (taskReply refuses first)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.api.handsSteer(jobId: jobId, text: text, extend: extend, clientId: UUID().uuidString.lowercased())
                self.log.log("hands_steer", data: ["ok": true, "text_len": .int(HandsText.length(text)), "extend": .bool(extend)])
            } catch {
                self.log.log("hands_steer", data: ["ok": false, "code": .string((error as? AsterAPIError)?.code ?? "transport")])
            }
        }
    }

    // MARK: L1, the job banner

    var hasJobBanner: Bool {
        let now = router.now
        return bannerUntil.values.contains { $0 > now }
    }

    func jobWorkSlot(now: Double) -> LensWorkSlot? {
        guard let t = tracked.filter({ (bannerUntil[$0.boardId] ?? -.infinity) > now }).max(by: { $0.startedAt < $1.startedAt })
        else { return nil }
        return HandsLensCopy.progressSlot(jobFor(t), taskId: t.boardId, since: t.startedAt)
    }

    private func endBanner(_ boardId: String) {
        guard bannerUntil.removeValue(forKey: boardId) != nil else { return }
        router.endJobBanner(boardId)
    }

    // MARK: Job events (the event pump, the create reply, the phone's own moves)

    /// Every change the reducer made (HandsEventPump.onChanges; the create reply; decide, cancel, stop).
    func handle(_ changes: [HandsChange]) {
        var openChanged = false
        for change in changes {
            switch change {
            case .added(let jobId):
                project(jobId)
                openChanged = true
            case .updated(let jobId):
                project(jobId)
                // Cancelling or stopping (his cancel, stop everything, or the lane's word): no card or queued OK is offered.
                if let job = store.state.jobs[jobId], job.isOpen, !takesDecisions(job) { retireDecisions(jobId: jobId) }
                retireMovedOnCards(jobId: jobId)
            case .needsYou(let jobId):
                project(jobId)
                retireMovedOnCards(jobId: jobId)
                enqueue(jobId, .needsYou)
            case .resolved(let jobId, let resolution):
                project(jobId)
                resolved(jobId, resolution)
            case .closed(let jobId):
                closed(jobId)
                openChanged = true
            case .haltAcknowledged(let notice):
                haltAcknowledged(notice)
            case .notice, .resumeAcknowledged, .machine:
                break
            }
        }
        // A send held for its undo window whose item moved on (a snapshot replaced it), whose job stopped taking decisions,
        // or whose machine was stopped elsewhere: the window ends now, with nothing posted.
        if let held = heldApproval, let note = mootNote(held) { dropHeldApproval(note: note, outcome: "moot") }
        if openChanged { updatePump() }
        serveWithoutConversation()
    }

    /// The board line of a running job: its tail and its note (app words only, B7).
    private func project(_ jobId: String) {
        guard let i = trackedIndex(job: jobId), let job = store.state.jobs[jobId], job.isOpen else { return }
        captureAskLine(i)
        let boardId = tracked[i].boardId
        let title = router.board.task(id: boardId)?.title
        let online = store.state.machine?.state == .online
        router.noteExternalTask(boardId, detail: HandsLensCopy.panelTail(job, now: Date(), title: title),
                                jobNote: HandsProjection.jobNote(job, machineOnline: online, lensAvailable: lensAvailable))
        if bannerUntil[boardId] != nil { router.refreshWork() }
    }

    /// A job closed: its result goes into the router's stores (crit S12) and the queue; a failure too. A result that
    /// lands after its conversation ended goes into that conversation's archive (crit S9), and into the journal only in
    /// the conversation it was asked in.
    private func closed(_ jobId: String) {
        guard let i = trackedIndex(job: jobId), let job = store.state.jobs[jobId] else { return }
        let t = tracked[i]
        let now = router.now
        // A send still waiting in its window: the job is over, so nothing is posted.
        if let held = heldApproval, held.jobId == jobId {
            dropHeldApproval(note: .cancelled(label: held.label), outcome: "job_closed")
        }
        dropDecisionFrames(jobId: jobId)
        notifier?.withdraw(ids: [HandsPresentation.notification(.needsYou, jobId: jobId).id])
        switch job.state {
        case .done:
            var showable = false
            if let result = job.result {
                let elapsed = Int(max(0, (job.closedAt ?? Date()).timeIntervalSince(job.startedAt ?? job.createdAt)) * 1000)
                // A private result is kept as its label only and never journaled: its fields stay on the lens and the
                // phone (design §9 case 18).
                let isPrivate = HandsDeliveryPolicy.isPrivate(result)
                if let bridged = HandsResultBridge.kept(result, jobLabel: job.label, elapsedMs: elapsed) {
                    // The journal keeps a result only in the conversation it was asked in (design S9; crit C11: the
                    // conversation that made the call, or nowhere). It sends a call id it never saw (a job of an earlier
                    // app run, "hands_<jobId>"; a Try again's or Run again's "retry_<id>") to the conversation open now,
                    // so a result that closes in a later conversation, or of a job made between conversations, is not
                    // journaled. Off the record never reaches it, whichever conversation is open when the result lands.
                    // A job asked in a private turn (jobIsPrivate) is so journaled only in its own conversation, whose
                    // journal keeps that turn's calls private (Quality 25 Oct r3 landing fix-up).
                    router.storeExternalResult(bridged, query: t.call.request, taskId: t.boardId,
                                               journal: !isOffRecord(t) && !isPrivate && inItsConversation(t))
                    showable = HandsLensCopy.resultCard(result, clock: clock) != nil
                    archiveLateResult(t, job: job, bridged: bridged, isPrivate: isPrivate || jobIsPrivate(t))
                }
            }
            router.applyTask(.finished(id: t.boardId, result: TaskResultRef(key: t.boardId, showable: showable), at: now))
            enqueue(jobId, .result)
        case .failed:
            router.applyTask(.failed(id: t.boardId, code: job.error?.code ?? "error", retryable: job.canRetry, at: now))
            enqueue(jobId, .failed)
        case .cancelled, .stopped:
            router.applyTask(.cancelled(id: t.boardId, reason: .wearer, at: now))
        case .queued, .running, .needsYou, .stalled, .cancelling, .stopping:
            return
        }
        // The banner is replaced by the result card (or simply ends) when the delivery goes; a cancel ends it now.
        if job.state == .cancelled || job.state == .stopped { endBanner(t.boardId) }
    }

    /// The item was resolved: its notification goes; a card still up for it (answered elsewhere, expired) gets its
    /// note and leaves.
    private func resolved(_ jobId: String, _ resolution: HandsResolution) {
        notifier?.withdraw(ids: [HandsPresentation.notification(.needsYou, jobId: jobId).id])
        nag.itemClosed(ref: resolution.ref)
        if let held = heldApproval, held.jobId == jobId, held.ref == resolution.ref {
            // Settled while the send waited in its window (answered elsewhere, the bridge's timeout): nothing is posted.
            dropHeldApproval(note: resolution.outcome == .expired ? .expired : .alreadyAnswered, outcome: "resolved")
            return
        }
        guard resolution.by != .aster else { return }
        let note: HandsLensNote = resolution.outcome == .expired ? .expired : .alreadyAnswered
        afterDecision(ref: resolution.ref, boardId: trackedIndex(job: jobId).map { tracked[$0].boardId }, note: note)
    }

    private func enqueue(_ jobId: String, _ kind: Delivery.Kind) {
        guard let i = trackedIndex(job: jobId) else { return }
        let boardId = tracked[i].boardId
        queue.removeAll { $0.boardId == boardId && $0.kind == kind }
        queue.append(Delivery(boardId: boardId, kind: kind, arrivedAt: Date(), queuedAt: router.now))
    }

    /// With no conversation the router does not tick: the queue is served at once (the phone takes every item).
    private func serveWithoutConversation() {
        guard !queue.isEmpty, !conversationOpen, !readings().conversationLive else { return }
        for _ in 0..<queue.count where !queue.isEmpty { deliverJobsIfReady(gate: router.deliveryGate) }
    }

    // MARK: Deliveries (design §5.6)

    func redeliver(_ delivery: ResultDelivery) {
        guard delivery.kind == .job, trackedIndex(board: delivery.callId) != nil else { return }
        queue.removeAll { $0.boardId == delivery.callId && $0.kind == .redelivery }
        queue.append(Delivery(boardId: delivery.callId, kind: .redelivery, arrivedAt: Date(), queuedAt: router.now))
    }

    /// Quality 25 Oct r3 final merge (quality's Stop rule against the machine's redelivery): a result whose reply the echo
    /// guard cut is owed again only until the wearer's Stop. The router hands a job's back to this queue at its next tick
    /// (`redeliver`), where it waits for the gate, so the Stop takes it out here too: never given again.
    func dropRedeliveries(_ boardIds: Set<String>) -> [String] {
        let dropped = queue.filter { $0.kind == .redelivery && boardIds.contains($0.boardId) }.map(\.boardId)
        if !dropped.isEmpty { queue.removeAll { $0.kind == .redelivery && boardIds.contains($0.boardId) } }
        return dropped
    }

    func handOverNote(for delivery: ResultDelivery) -> String? {
        guard let i = trackedIndex(board: delivery.callId) else { return nil }
        let job = jobFor(tracked[i])
        let number = router.taskNumber(delivery.callId) ?? job.no
        if let result = job.result {
            return HandsNotes.result(number: number, label: job.label, result: result, cardText: nil, style: .spoken, clock: clock)
        }
        if job.state == .failed {
            return HandsNotes.failed(number: number, label: job.label, code: job.error?.code ?? "error", style: .spoken)
        }
        return nil
    }

    func deliverJobsIfReady(gate: HandsDeliveryGate) {
        let now = router.now
        for (boardId, until) in bannerUntil where until <= now { endBanner(boardId) }
        // The switch off (the default): nothing to re-seed, re-show or deliver, so a tick reads nothing more.
        guard settings.flagHands || !queue.isEmpty else { return }
        let r = readings()
        if reseedPending, r.conversationLive { reseed() }
        if r.cameraBusy { parkDecisionCardsForCamera() }
        if reshowPending, !reseedPending, lensAvailable, gate.isOpen { reshowAtConversationStart() }
        guard let next = queue.first else { return }
        guard let i = trackedIndex(board: next.boardId) else {
            queue.removeFirst()
            return
        }
        let job = jobFor(tracked[i])
        guard let item = deliveryItem(next, job: job) else {
            queue.removeFirst()   // nothing left to hand over (the item was decided or the job moved on)
            return
        }
        var decision = HandsDeliveryPolicy.decide(input(item, next))
        if next.kind == .needsYou, decision.lensCard, r.cameraBusy {
            // Design §9 case 31: no pinch card while the camera runs; it waits at most `cameraParkSeconds`, then the
            // phone takes it (capture's cameraBusy is not in this tree).
            guard router.now - next.queuedAt >= cameraParkSeconds else { return }
            decision = cameraFallback(item, readings: r)
        }
        switch decision.mode {
        case .queued:
            return
        case .spoken:
            guard gate.isOpen else { return }
        case .lensOnly:
            // A question or an OK goes up as its decision card; a result or a failure waits for the gate, unless it was
            // held behind a decision card past its 30 s (HandsDeliveryPolicy.decisionHold).
            if next.kind != .needsYou, !gate.isOpen, decision.why != .decisionCard { return }
        case .phoneOnly:
            break
        }
        queue.removeFirst()
        perform(next, job: job, decision: decision)
    }

    /// The phone takes a decision item the camera kept off the lens too long: its one scripted line, the notification.
    private func cameraFallback(_ item: HandsDeliveryItem, readings r: HandsConversationReadings) -> HandsDelivery {
        let sideTalk = r.sinceSideTalk.map { $0 < HandsDeliveryPolicy.sideTalkWindow } ?? false
        var line: HandsPhoneLine?
        if !r.quiet, !sideTalk, !undoWindowOpen {
            if case .confirm = item { line = .ok } else { line = .question }
        }
        return HandsDelivery(mode: .phoneOnly, why: .camera, phoneLine: line, notify: settings.handsPhoneNotices)
    }

    private func deliveryItem(_ delivery: Delivery, job: HandsJob) -> HandsDeliveryItem? {
        switch delivery.kind {
        case .result, .redelivery:
            if let result = job.result { return .result(kind: job.kind, isPrivate: HandsDeliveryPolicy.isPrivate(result)) }
            return job.state == .failed ? .failed(kind: job.kind) : nil
        case .failed:
            return .failed(kind: job.kind)
        case .needsYou:
            guard takesDecisions(job), let pending = job.pending, !pending.decided else { return nil }
            switch pending.item {
            case .question(let question):
                // A question that names a payment is never asked aloud either: nothing may answer it, and its words (an
                // amount, a card's last digits) stay off the speaker. Like a private one, the phone carries it.
                return .question(cardFits: HandsLensCopy.questionCard(question) != nil,
                                 isPrivate: HandsDeliveryPolicy.isPrivate(question) || HandsPaymentGuard.names(question: question))
            case .confirm(let confirm):
                let card = HandsLensCopy.confirmCard(confirm, heard: job.heard, clock: clock)
                return .confirm(verb: confirm.verb, risk: confirm.risk, cardFits: card?.secondary == .approve)
            }
        }
    }

    private func input(_ item: HandsDeliveryItem, _ delivery: Delivery) -> HandsDeliveryInput {
        let r = readings()
        var input = HandsDeliveryInput(item: item)
        input.conversationLive = r.conversationLive
        input.lensAvailable = lensAvailable
        input.don = r.don
        input.hinge = r.hinge
        input.quiet = r.quiet
        input.sinceSideTalk = r.sinceSideTalk
        input.wearerSpeaking = router.delegate?.toolRouterWearerSpeaking() ?? false
        input.speakResults = settings.handsSpeakResults
        input.phoneNotices = settings.handsPhoneNotices
        input.age = max(0, Date().timeIntervalSince(delivery.arrivedAt))
        input.arrivedBeforeConversation = r.conversationStartedAt.map { delivery.arrivedAt < $0 } ?? false
        input.waited = max(0, router.now - delivery.queuedAt)
        input.lensHasCard = router.delegate?.toolRouterLensHasCard() ?? false
        input.cardAge = lens?.handsLensCardAge
        input.responseActive = router.delegate?.toolRouterIsResponseActive() ?? false
        input.decisionCardUp = lens?.handsDecisionCardUp ?? false
        input.undoWindowOpen = undoWindowOpen
        return input
    }

    private func perform(_ delivery: Delivery, job: HandsJob, decision proposed: HandsDelivery) {
        let boardId = delivery.boardId
        let number = router.taskNumber(boardId) ?? job.no
        // Off the record stays off the record (design §5.10): a job asked off the record that reaches a conversation on
        // the record (a later one) is neither noted nor spoken there (its History, journal and archive would keep it);
        // its lens card or the phone carries it.
        let elsewhere = offRecordElsewhere(boardId)
        var decision = proposed
        if elsewhere {
            decision.note = nil
            if !decision.lensCard { decision.notify = true }
        }
        var data: [String: JSONValue] = ["mode": .string(decision.mode.rawValue),
                                         "why": decision.why.map { .string($0.rawValue) } ?? .null,
                                         "kind": .string(Self.kindName(delivery.kind)),
                                         "age_s": .double((max(0, Date().timeIntervalSince(delivery.arrivedAt)) * 10).rounded() / 10),
                                         "redelivery": .bool(delivery.kind == .redelivery)]
        if elsewhere { data["off_record"] = true }
        log.log("hands_delivery", data: data)
        if delivery.kind == .needsYou {
            performNeedsYou(boardId: boardId, number: number, job: job, decision: decision,
                            spokenAway: elsewhere && proposed.note == .spoken)
            return
        }
        if delivery.kind == .redelivery, decision.mode != .phoneOnly, !elsewhere {
            // Spoken over before any audio: given again once, machine framing (never the quick path). With no
            // conversation left it goes to the phone like any result (below), never a create.
            router.inject(HandsNotes.redeliver(number: number, label: job.label))
            router.beginExternalDelivery()
            router.requestResponse(reason: HandsReason.result, instructions: nil,
                                   delivery: ResultDelivery(kind: .job, callId: boardId, query: job.label))
            router.endExternalDelivery()
            return
        }
        let card: HandsCard? = decision.lensCard
            ? (job.result.flatMap { HandsLensCopy.resultCard($0, clock: clock) } ?? HandsLensCopy.failedCard(job)) : nil
        // The card replaces the job banner in one send (no state frame between them); without a card it just ends.
        let bannerUp = bannerUntil.removeValue(forKey: boardId) != nil
        router.beginExternalDelivery()
        delivering.insert(boardId)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.delivering.remove(boardId) }
            var cardText: String?
            if let card, let lens = self.lens {
                let sent = await lens.presentHandsCard(card, task: number, replacingWork: bannerUp ? boardId : nil,
                                                       expectSpeech: decision.create)
                self.logCard(card, sent: sent)
                if sent.sent {
                    cardText = card.text
                    if let id = sent.cardId { self.own(id, OwnedFrame(boardId: boardId, jobId: job.jobId, ref: nil, kind: card.kind)) }
                }
            }
            if bannerUp { self.router.endJobBanner(boardId) }
            self.router.endExternalDelivery()
            if let chime = decision.chime {
                if chime == .result { self.router.playResultChime() } else { self.router.delegate?.toolRouterPlay(chime) }
            }
            if let style = decision.note {
                if let result = job.result {
                    self.router.inject(HandsNotes.result(number: number, label: job.label, result: result, cardText: cardText,
                                                         style: style, clock: self.clock))
                } else {
                    self.router.inject(HandsNotes.failed(number: number, label: job.label,
                                                         code: job.error?.code ?? "error", style: style))
                }
            }
            if decision.create {
                self.router.requestResponse(reason: HandsReason.result, instructions: nil,
                                            delivery: ResultDelivery(kind: .job, callId: boardId, query: job.label))
            }
            self.recordResultHistory(boardId: boardId, job: job, sent: cardText != nil)
            if cardText != nil || decision.create {
                self.router.applyTask(.opened(id: boardId))
                self.markGiven(job.jobId)
            }
            if decision.notify { self.notify(job.state == .failed ? .failed : .done, jobId: job.jobId) }
        }
    }

    /// A question or an OK: its decision card (crit S7: no note while it is on the lens), the spoken question with the
    /// lens off, or the phone with its one scripted line per conversation (crit S26) and the notification.
    /// `spokenAway`: the question would have been asked aloud, but its job is off the record and the conversation is not:
    /// the phone takes it (its notification) instead.
    private func performNeedsYou(boardId: String, number: Int, job: HandsJob, decision: HandsDelivery, spokenAway: Bool) {
        guard let pending = job.pending else { return }
        if decision.lensCard, !decisionCardOnLens(ref: pending.ref) {
            let card: HandsCard?
            switch pending.item {
            case .question(let question): card = HandsLensCopy.questionCard(question)
            case .confirm(let confirm): card = HandsLensCopy.confirmCard(confirm, heard: job.heard, clock: clock)
            }
            if let card, let lens {
                let jobId = job.jobId
                let ref = pending.ref
                Task { @MainActor [weak self] in
                    let sent = await lens.presentHandsDecision(card, until: pending.expiresAt, task: number)
                    guard let self else { return }
                    self.logCard(card, sent: sent)
                    guard sent.sent, let id = sent.cardId else { return }
                    // Decided, resolved or closed while it went up, or the job stopped taking decisions meanwhile (his
                    // cancel on its way, cancelling, stopping): it leaves at once, so no pinch meets job_closed.
                    guard let current = self.store.state.jobs[jobId], self.takesDecisions(current),
                          let still = current.pending, still.ref == ref, !still.decided else {
                        lens.clearHandsCard(id)
                        return
                    }
                    self.own(id, OwnedFrame(boardId: boardId, jobId: jobId, ref: ref, kind: card.kind))
                    // Another send or post was held while this one went up: it waits for that window (one at a time).
                    if let held = self.heldApproval, held.ref != ref { self.parkOtherHeldVerbCard(except: held.ref) }
                }
            }
        }
        if decision.note == .spoken, case .question(let question) = pending.item {
            router.inject(HandsNotes.question(number: number, label: job.label, question: question))
            router.requestResponse(reason: HandsReason.question, instructions: nil)
        }
        if let line = decision.phoneLine, nag.takePhoneLine(ref: pending.ref) {
            // Merged with r2 (design §1.10): owed in r2's queue while the phone takes his decision on that item.
            let jobId = job.jobId
            let ref = pending.ref
            router.speak(line.text, reason: line.reason,
                         stillValid: { [weak self] in self?.phoneLineCause(jobId: jobId, ref: ref) ?? .gone })
        }
        if let chime = decision.chime { router.delegate?.toolRouterPlay(chime) }
        if decision.notify || spokenAway { notify(.needsYou, jobId: job.jobId) }
    }

    private static func kindName(_ kind: Delivery.Kind) -> String {
        switch kind {
        case .result: return "result"
        case .failed: return "failed"
        case .needsYou: return "needs_you"
        case .redelivery: return "result"
        }
    }

    /// An app card (L5-L8). `onSent`: its frame id once it went up. `reshow`: a re-show, marked so in its log line. The
    /// job's board number names a result or failure card in the context (crit B7).
    private func present(_ card: HandsCard, boardId: String, replacingWork: String?, expectSpeech: Bool,
                         reshow: Bool = false, onSent: ((String) -> Void)? = nil) {
        guard let lens else { return }
        let task = boardId.isEmpty ? nil : router.taskNumber(boardId)
        Task { @MainActor [weak self] in
            let sent = await lens.presentHandsCard(card, task: task, replacingWork: replacingWork,
                                                   expectSpeech: expectSpeech)
            guard let self else { return }
            self.logCard(card, sent: sent, reshow: reshow)
            guard sent.sent, let id = sent.cardId else { return }
            self.own(id, OwnedFrame(boardId: boardId, jobId: nil, ref: nil, kind: card.kind))
            onSent?(id)
        }
    }

    /// One `hands_card` line per card sent or refused (design §8).
    private func logCard(_ card: HandsCard, sent: LensToolResult, reshow: Bool = false) {
        var data: [String: JSONValue] = ["kind": .string(card.kind.rawValue), "sent": .bool(sent.sent),
                                         "reason": sent.reason.map { .string($0.rawValue) } ?? .null]
        if reshow { data["reshow"] = true }
        log.log("hands_card", data: data)
    }

    private func notify(_ kind: HandsNotificationKind, jobId: String) {
        guard settings.handsPhoneNotices, !jobId.isEmpty, let notifier else { return }
        notifier.post(HandsPresentation.notification(kind, jobId: jobId))
        log.log("hands_notify", data: ["kind": .string(kind.rawValue), "shown": true])
    }

    // MARK: The lens's frames (design §5.5; crits S8, S26; §9 case 31)

    private func own(_ frameId: String, _ frame: OwnedFrame) {
        ownedFrames[frameId] = frame
        guard ownedFrames.count > 24 else { return }
        // Forget the oldest frames that are no longer on the lens (decided ones first).
        let onLens = lens?.handsFrameOnLens
        for key in ownedFrames.keys.sorted() where ownedFrames.count > 24 && key != onLens && key != frameId {
            if ownedFrames[key]?.decided == true || ownedFrames[key]?.ref == nil { ownedFrames[key] = nil }
        }
    }

    private func decisionCardOnLens(ref: String) -> Bool {
        guard let onLens = lens?.handsFrameOnLens, let frame = ownedFrames[onLens] else { return false }
        return frame.ref == ref && !frame.decided
    }

    /// Next phone build (int-next-4, the w2-cloud-bridge merge's residual 1): the job's open decision card is the frame
    /// the glasses took. A card is owned once its send came back ok, and `handsFrameOnLens` is the last frame the display
    /// acknowledged, as the "Lens shows" line and the decision pinch guard count it. Not while its send is on its way,
    /// after it timed out or once another card replaced it: task_reply and task_result name the phone then.
    /// int-next-4 fix-up (the lens check's should-fix): only a decision card, an OK or a question. After Approve on the
    /// lens the undo card ("Sending in 10 s", its one button Cancel) is owned under the same item while the send waits,
    /// and `decisionCardOnLens` counts it (performNeedsYou and the re-show paths rely on that), but it offers no Approve:
    /// a pinch there cancels the send he approved. And only while that frame is still the slot's card the glasses took
    /// (`handsFrameShown`): while another card's send is on its way to replace it, it is about to go.
    private func decisionShown(_ job: HandsJob?) -> Bool {
        guard lensAvailable, let pending = job?.pending, !pending.decided, let onLens = lens?.handsFrameShown,
              let frame = ownedFrames[onLens] else { return false }
        return frame.ref == pending.ref && !frame.decided && (frame.kind == .confirm || frame.kind == .question)
    }

    /// W2 cloud-bridge phone landing (main's lens truth meets the private result): the job's result card is the frame the
    /// glasses took (`handsFrameShown`, the "Lens shows" line's rule), as decisionShown reads an open item's card. Not
    /// while the card task_result puts up again is on its way, after it timed out, or once another card replaced it.
    private func resultShown(_ boardId: String) -> Bool {
        guard lensAvailable, let onLens = lens?.handsFrameShown, let frame = ownedFrames[onLens] else { return false }
        return frame.boardId == boardId && frame.kind == .result
    }

    /// AppModel's lens-event loop (after the pairing line): a frame this coordinator put up. Its decision buttons decide
    /// (the lens's DecisionPinchGuard let them through: armed, on the frame shown, once); Retry on L6 tries the job again.
    /// Anything else (Stop, Done, Talk, Sources) goes on to the conversation. True when consumed.
    func handleLensTap(_ action: LensAction, frameId: String, source: ActionSource) -> Bool {
        guard let owned = ownedFrames[frameId] else { return false }
        let from: HandsDecisionSource = source == .band ? .band : .lens
        switch (owned.kind, action) {
        case (.question, .choiceA), (.question, .choiceB), (.confirm, .approve), (.confirm, .decline):
            guard !owned.decided, let jobId = owned.jobId, let ref = owned.ref else {
                log.log("hands_pinch_ignored", data: ["why": "not_pending", "action": .string(action.rawValue),
                                                      "frame_id": .string(frameId)])
                return true
            }
            let decision: HandsDecisionInput
            switch action {
            case .choiceA: decision = .choice(1)
            case .choiceB: decision = .choice(2)
            case .approve: decision = .approve
            default: decision = .deny
            }
            decide(jobId: jobId, ref: ref, decision: decision, source: from)
            return true
        case (.undo, .cancel):
            if !owned.decided, heldApproval?.ref == owned.ref { cancelHeldApproval(source: from) }
            return true
        case (.failed, .tryAgain):
            if retryJob(boardId: owned.boardId) {
                ownedFrames[frameId] = nil
                lens?.clearHandsCard(frameId)
            }
            return true
        default:
            return false
        }
    }

    /// Crit S8: a decided item's card keeps its note for `decidedNoteSeconds`, then leaves; off the lens (or with no
    /// card) the job's task line says it instead.
    private func afterDecision(ref: String, boardId: String?, note: HandsLensNote) {
        let frames = ownedFrames.filter { $0.value.ref == ref && !$0.value.decided }.map(\.key)
        for key in frames { ownedFrames[key]?.decided = true }
        if let frame = frames.first(where: { lens?.handsFrameOnLens == $0 }) {
            showNoteThenClear(frame, note: note)
        } else {
            for key in frames { ownedFrames[key] = nil }
            if let boardId { tailNote(boardId, note) }
        }
    }

    private func showNoteThenClear(_ frameId: String, note: HandsLensNote) {
        let flashed = lens?.handsFlashNote(note.text, on: frameId) ?? false
        let delay = flashed ? decidedNoteSeconds : 0
        Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard let self else { return }
            if self.lens?.handsFrameOnLens == frameId { self.lens?.clearHandsCard(frameId) }
            self.ownedFrames[frameId] = nil
        }
    }

    /// The note as the job's task-line tail, while the job runs (its next event puts the usual tail back).
    private func tailNote(_ boardId: String, _ note: HandsLensNote) {
        guard let item = router.board.task(id: boardId), item.isRunning, let jobNote = item.jobNote else { return }
        router.noteExternalTask(boardId, detail: note.tail, jobNote: jobNote)
    }

    /// A job closed: its decision cards are moot.
    private func dropDecisionFrames(jobId: String) {
        for (key, frame) in ownedFrames where frame.jobId == jobId && frame.ref != nil && frame.kind != .undo {
            ownedFrames[key] = nil
            if lens?.handsFrameOnLens == key { lens?.clearHandsCard(key) }
        }
    }

    /// A snapshot that skipped an item's own resolved event (the machine moved on while the phone was away: answered
    /// elsewhere, expired, or replaced by another question or OK) leaves the job's open item another one, or none. Its
    /// cards for any other item are moot: each gets "Already answered" and leaves (crit S8), as one resolved does, so a
    /// dead card never holds the lens and the job queue until its deadline (up to 120 s) while every pinch on it is
    /// refused. A card for the item the job still holds stays (decide's own note goes on it); the undo window has its
    /// own rule (mootNote).
    private func retireMovedOnCards(jobId: String) {
        let current = store.state.jobs[jobId]?.pending?.ref
        let moot = Set(ownedFrames.values.filter { frame in
            frame.jobId == jobId && !frame.decided && (frame.kind == .question || frame.kind == .confirm)
                && frame.ref != current
        }.compactMap(\.ref))
        guard !moot.isEmpty else { return }
        let boardId = trackedIndex(job: jobId).map { tracked[$0].boardId }
        for ref in moot {
            nag.itemClosed(ref: ref)
            afterDecision(ref: ref, boardId: boardId, note: .alreadyAnswered)
        }
        log.log("hands_card", data: ["retired": .int(moot.count), "why": "moved_on"])
    }

    /// The job takes no more decisions (his cancel, stop everything, or the lane says cancelling or stopping): its
    /// question and OK cards leave the lens and its question or OK waiting in the queue goes, so neither is offered.
    private func retireDecisions(jobId: String) {
        dropDecisionFrames(jobId: jobId)
        guard let i = trackedIndex(job: jobId) else { return }
        let boardId = tracked[i].boardId
        queue.removeAll { $0.boardId == boardId && $0.kind == .needsYou }
    }

    /// Design §9 case 31: no pinch card while the camera runs. One already up leaves the lens and waits in the queue
    /// (at most `cameraParkSeconds`); the undo window's Cancel stays.
    private func parkDecisionCardsForCamera() {
        for (key, frame) in ownedFrames where !frame.decided && (frame.kind == .question || frame.kind == .confirm) {
            ownedFrames[key] = nil
            if lens?.handsFrameOnLens == key { lens?.clearHandsCard(key) }
            if let jobId = frame.jobId { enqueue(jobId, .needsYou) }
            log.log("hands_card", data: ["kind": .string(frame.kind.rawValue), "parked": true])
        }
    }

    /// The lens came back (design §5.5): a pending decision card or the undo window is shown again (crit S26: at most
    /// two automatic re-shows per item), and the Tasks-line notes follow the lens.
    func lensAvailabilityChanged() {
        for t in tracked { if let id = t.jobId { project(id) } }
        guard settings.flagHands, lensAvailable else { return }
        if let held = heldApproval, held.source == .lens || held.source == .band,
           held.frameId.map({ lens?.handsFrameOnLens != $0 }) ?? true {
            presentUndoCard()
        }
        for job in store.state.needsYouQueue where trackedIndex(job: job.jobId) != nil {
            guard let ref = job.pending?.ref, !decisionCardOnLens(ref: ref), !queued(.needsYou, jobId: job.jobId) else { continue }
            if nag.takeReshow(ref: ref, asked: false) { enqueue(job.jobId, .needsYou) }
        }
    }

    private func queued(_ kind: Delivery.Kind, jobId: String) -> Bool {
        guard let i = trackedIndex(job: jobId) else { return false }
        let boardId = tracked[i].boardId
        return queue.contains { $0.boardId == boardId && $0.kind == kind }
    }

    // MARK: Decisions and the undo window (design §5.7; crits B2, B4, S8)

    /// A decision on the job's open item (lens, band, phone or voice). An approved send or post is held for the undo
    /// window (`handsSendUndoSeconds`; 0 sends at once); everything else is posted now, its card keeps its note for
    /// 2.5 s, and History notes it in the job's own conversation. Returns why it took no decision (nil: posted or held),
    /// for task_reply to tell the model.
    @discardableResult
    func decide(jobId: String, ref: String, decision: HandsDecisionInput, source: HandsDecisionSource) -> HandsDecideRefusal? {
        // Design §5.11: with the switch off no decision reaches the server (crit S27's own denies post directly).
        guard settings.flagHands else {
            log.log("hands_decide", data: ["ok": false, "code": .string(HandsDecideRefusal.switchOff.rawValue),
                                           "source": .string(source.rawValue)])
            return .switchOff
        }
        guard let job = store.state.jobs[jobId], job.isOpen, let pending = job.pending, pending.ref == ref, !pending.decided
        else {
            log.log("hands_decide", data: ["ok": false, "code": .string(HandsDecideRefusal.notPending.rawValue),
                                           "source": .string(source.rawValue)])
            return .notPending
        }
        // WIRE §4 Decide's own order, mirrored: an approve while the machine is stopped is 409 hands_halted; a job that is
        // cancelling or stopping (or whose cancel the phone just sent) is 409 job_closed. Nothing is held, posted or noted.
        if decision == .approve, store.state.halted { return refuseDecision(jobId: jobId, .halted, source: source) }
        guard takesDecisions(job) else { return refuseDecision(jobId: jobId, .jobClosed, source: source) }
        // Payments are parked: an approve of an OK that names one, or any answer (a choice or a typed one) to a question
        // that names one in its question, header or any option, is refused here whoever asked (the lens and the phone
        // never offer either; the voice could).
        if case .confirm(let confirm) = pending.item, decision == .approve, HandsPaymentGuard.names(confirm) {
            return refuseDecision(jobId: jobId, .payment, source: source)
        }
        if case .question(let question) = pending.item, decision.answers, HandsPaymentGuard.names(question: question) {
            return refuseDecision(jobId: jobId, .payment, source: source)
        }
        let boardId = trackedIndex(job: jobId).map { tracked[$0].boardId }
        switch (pending.item, decision) {
        case (.confirm(let confirm), .approve):
            let seconds = max(0, settings.handsSendUndoSeconds)
            if HandsPresentation.heldForUndo(confirm.verb), seconds > 0 {
                // One held at a time: a second hold would end the first window with nothing posted, so a send he approved
                // would never go. Refused until that window ends (the phone's other rows offer Decline only meanwhile).
                guard heldApproval == nil else {
                    log.log("hands_decide", data: ["ok": false, "code": .string(HandsDecideRefusal.heldBusy.rawValue),
                                                   "source": .string(source.rawValue)])
                    // A card that went up after the hold began: it leaves now and comes back once the window ends.
                    if source == .lens || source == .band { parkOtherHeldVerbCard(except: heldApproval?.ref) }
                    return .heldBusy
                }
                hold(jobId: jobId, confirm: confirm, label: job.label, source: source, seconds: Double(seconds))
            } else {
                postConfirm(jobId: jobId, ref: ref, decision: .approve, source: source, undo: false)
                afterDecision(ref: ref, boardId: boardId, note: .sent)
                recordDecision(jobId, HandsHistoryCopy.confirm(confirm, approved: true))
            }
        case (.confirm(let confirm), .deny):
            postConfirm(jobId: jobId, ref: ref, decision: .deny, source: source, undo: false)
            afterDecision(ref: ref, boardId: boardId, note: .declined)
            recordDecision(jobId, HandsHistoryCopy.confirm(confirm, approved: false))
        case (.question(let question), .choice(let n)):
            postAnswer(jobId: jobId, ref: ref, choice: n, text: nil, source: source)
            afterDecision(ref: ref, boardId: boardId, note: .sent)
            recordDecision(jobId, HandsHistoryCopy.answered(question, choice: n))
        case (.question(let question), .text(let text)):
            postAnswer(jobId: jobId, ref: ref, choice: nil, text: text, source: source)
            afterDecision(ref: ref, boardId: boardId, note: .sent)
            recordDecision(jobId, HandsHistoryCopy.answered(question, choice: nil))
        default:
            log.log("hands_decide", data: ["ok": false, "code": .string(HandsDecideRefusal.wrongKind.rawValue),
                                           "source": .string(source.rawValue)])
            return .wrongKind
        }
        return nil
    }

    /// WIRE §4 Decide's rule, mirrored: a job that is cancelling or stopping, or whose cancel the phone sent and the lane
    /// has not answered yet, takes no decision (a stalled job still does, as on the server).
    private func takesDecisions(_ job: HandsJob) -> Bool {
        job.isOpen && job.state != .cancelling && job.state != .stopping && !cancelSent.contains(job.jobId)
    }

    /// r2's cause for the scripted "On it." (design §1.10): its job is not terminal. A pending create counts as open; one
    /// refused, a job closed, or a board line gone is no reason to say it.
    private func ackCause(boardId: String) -> ScriptedLineCause {
        guard let i = trackedIndex(board: boardId) else { return .gone }
        return jobFor(tracked[i]).isOpen ? .holds : .gone
    }

    /// r2's cause for "Your machine needs an OK / has a question on your phone." (design §1.10): that item is still
    /// pending and the phone takes his decision on it now (its Jobs row offers one: not decided, not while the machine is
    /// stopped or his cancel of the job is on its way).
    private func phoneLineCause(jobId: String, ref: String) -> ScriptedLineCause {
        guard let job = store.state.jobs[jobId], job.pending?.ref == ref,
              HandsPresentation.needsDecision(job, phoneState()) else { return .gone }
        return .holds
    }

    /// A decision the phone refuses itself. A pinch on a card of the job takes the card off the lens: its buttons could
    /// do nothing more, and the lens guard would drop every later pinch on that frame.
    private func refuseDecision(jobId: String, _ refusal: HandsDecideRefusal,
                                source: HandsDecisionSource) -> HandsDecideRefusal {
        log.log("hands_decide", data: ["ok": false, "code": .string(refusal.rawValue), "source": .string(source.rawValue)])
        if source == .lens || source == .band { dropDecisionFrames(jobId: jobId) }
        return refusal
    }

    /// Crit B4: a whole-utterance deny word while a send waits in its undo window.
    func denyHeldApprovalByVoice(_ utterance: String) -> Bool {
        guard heldApproval != nil, HandsReplyMatcher.deniesUndo(utterance) else { return false }
        cancelHeldApproval(source: .voice)
        return true
    }

    /// Cancel in the undo window (the lens Cancel, a spoken "cancel", the phone, stop everything, the switch going off,
    /// forgetting the machine, and the fail-closed cap as "timeout"): the held send is denied.
    func cancelHeldApproval(source: HandsDecisionSource, outcome: String = "cancelled") {
        guard let held = heldApproval else { return }
        heldApproval = nil
        holdTask?.cancel()
        holdTask = nil
        log.log("hands_undo", data: ["outcome": .string(outcome), "source": .string(source.rawValue),
                                     "held_ms": .int(Int(max(0, held.total - held.remaining) * 1000))])
        postConfirm(jobId: held.jobId, ref: held.ref, decision: .deny, source: source, undo: true)
        afterDecision(ref: held.ref, boardId: held.boardId, note: .cancelled(label: held.label))
        recordDecision(held.jobId, HandsHistoryCopy.confirm(held.confirm, approved: false))
    }

    /// The held send's item was settled without the phone (answered elsewhere, expired, its job closed): the window
    /// ends and nothing is posted; its undo card shows why, then leaves. Job deliveries stop waiting for it.
    private func dropHeldApproval(note: HandsLensNote, outcome: String) {
        guard let held = heldApproval else { return }
        heldApproval = nil
        holdTask?.cancel()
        holdTask = nil
        log.log("hands_undo", data: ["outcome": .string(outcome),
                                     "held_ms": .int(Int(max(0, held.total - held.remaining) * 1000))])
        afterDecision(ref: held.ref, boardId: held.boardId, note: note)
    }

    private func hold(jobId: String, confirm: HandsConfirm, label: String, source: HandsDecisionSource, seconds: Double) {
        holdTask?.cancel()
        let boardId = trackedIndex(job: jobId).map { tracked[$0].boardId }
        heldApproval = HeldApproval(jobId: jobId, ref: confirm.ref, boardId: boardId, source: source, confirm: confirm,
                                    label: label, heldAt: Date(), total: seconds, remaining: seconds)
        parkOtherHeldVerbCard(except: confirm.ref)
        // The OK card is decided: on the lens L4b replaces it; for a phone approval the phone's banner holds it.
        let okFrames = ownedFrames.filter { $0.value.ref == confirm.ref && !$0.value.decided }.map(\.key)
        for key in okFrames { ownedFrames[key]?.decided = true }
        if source == .lens || source == .band {
            presentUndoCard()
        } else {
            for key in okFrames {
                if lens?.handsFrameOnLens == key { lens?.clearHandsCard(key) }
                ownedFrames[key] = nil
            }
        }
        log.log("hands_undo", data: ["outcome": "held", "source": .string(source.rawValue), "seconds": .int(Int(seconds))])
        runCountdown()
    }

    /// One held send or post at a time, on the lens too: another job's send or post OK on the lens would take a pinch that
    /// decide must refuse (held_busy), and the lens guard drops every later pinch on that frame, so the card would sit
    /// there dead until it expired. It leaves the lens and waits in the queue (HandsDeliveryPolicy holds a decision card
    /// while the window is open), and comes back once the window ends as a new frame, with a fresh pinch guard.
    private func parkOtherHeldVerbCard(except ref: String?) {
        guard let key = lens?.handsFrameOnLens, let frame = ownedFrames[key], !frame.decided, frame.kind == .confirm,
              frame.ref != ref, let jobId = frame.jobId, let confirm = store.state.jobs[jobId]?.pending?.confirm,
              confirm.ref == frame.ref, HandsPresentation.heldForUndo(confirm.verb) else { return }
        ownedFrames[key] = nil
        lens?.clearHandsCard(key)
        enqueue(jobId, .needsYou)
        log.log("hands_card", data: ["kind": "confirm", "parked": true, "why": "held_busy"])
    }

    /// L4b for the held send (replacing its OK card in one send).
    private func presentUndoCard() {
        guard let held = heldApproval, let lens, lensAvailable,
              let card = HandsLensCopy.undoCard(held.confirm, seconds: Int(held.total.rounded(.up))) else { return }
        let ref = held.ref
        let number = held.boardId.flatMap { router.taskNumber($0) }
        Task { @MainActor [weak self] in
            let sent = await lens.presentHandsDecision(card, until: held.confirm.expiresAt, task: number)
            guard let self else { return }
            self.logCard(card, sent: sent)
            guard sent.sent, let id = sent.cardId else { return }
            guard self.heldApproval?.ref == ref else {
                lens.clearHandsCard(id)   // over already
                return
            }
            self.heldApproval?.frameId = id
            for (key, frame) in self.ownedFrames where frame.ref == ref && frame.kind == .confirm { self.ownedFrames[key] = nil }
            self.own(id, OwnedFrame(boardId: held.boardId ?? "", jobId: held.jobId, ref: ref, kind: .undo))
        }
    }

    /// Crit B2: the window counts down only while its Cancel shows (a lens or band approval: L4b on the lens, its rail
    /// Cancel, the mic open; a phone approval: the phone's banner), and resumes with at least 3 s after a pause.
    private func runCountdown() {
        holdTask?.cancel()
        holdTask = Task { @MainActor [weak self] in
            var last = self?.router.now ?? 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, let self, var held = self.heldApproval else { return }
                // Fail closed: an expired item ends the window with nothing posted; a window that could not run out
                // within the cap (Cancel kept hidden: Aster talking, the mic closed, the lens away) is denied.
                if let expires = held.confirm.expiresAt, Date() >= expires {
                    self.dropHeldApproval(note: .expired, outcome: "expired")
                    return
                }
                if Date().timeIntervalSince(held.heldAt) >= self.holdCapSeconds {
                    self.cancelHeldApproval(source: .phone, outcome: "timeout")
                    return
                }
                let now = self.router.now
                let dt = max(0, now - last)
                last = now
                let running = self.countdownRuns(held)
                if running {
                    if held.hasRun, !held.running {
                        held.remaining = max(held.remaining, Self.undoResumeFloor)
                        self.log.log("hands_undo", data: ["outcome": "resumed", "left_ms": .int(Int(held.remaining * 1000))])
                    } else {
                        held.remaining -= dt
                    }
                    held.hasRun = true
                } else if held.running {
                    self.log.log("hands_undo", data: ["outcome": "paused", "left_ms": .int(Int(max(0, held.remaining) * 1000))])
                }
                held.running = running
                self.heldApproval = held
                if held.remaining <= 0 {
                    self.finishHold()
                    return
                }
            }
        }
    }

    private func countdownRuns(_ held: HeldApproval) -> Bool {
        switch held.source {
        case .phone, .voice:
            return true
        case .lens, .band:
            guard let frame = held.frameId else { return false }
            return lens?.handsCancelShowing(frame) ?? false
        }
    }

    /// The held send's approve must not go: its item is no longer the job's open, undecided item (a resync's snapshot
    /// replaced it, or it was settled and the resolved event lost), its job takes no decision (cancelling, stopping, gone),
    /// or the machine is stopped. The note says why; nil while the hold is still good.
    private func mootNote(_ held: HeldApproval) -> HandsLensNote? {
        guard let job = store.state.jobs[held.jobId], takesDecisions(job), !store.state.halted else {
            return .cancelled(label: held.label)
        }
        guard let pending = job.pending, pending.ref == held.ref, !pending.decided else { return .alreadyAnswered }
        return nil
    }

    /// The window ran out with Cancel showing: the approval goes, only for the item it was given for (still open and
    /// undecided, on a job that takes decisions, the machine not stopped); otherwise the window ends with nothing posted.
    private func finishHold() {
        guard let held = heldApproval else { return }
        if let note = mootNote(held) {
            dropHeldApproval(note: note, outcome: "moot")
            return
        }
        heldApproval = nil
        holdTask = nil
        log.log("hands_undo", data: ["outcome": "sent", "held_ms": .int(Int(held.total * 1000))])
        postConfirm(jobId: held.jobId, ref: held.ref, decision: .approve, source: held.source, undo: true)
        afterDecision(ref: held.ref, boardId: held.boardId, note: .sent)
        recordDecision(held.jobId, HandsHistoryCopy.confirm(held.confirm, approved: true))
    }

    private func postConfirm(jobId: String, ref: String, decision: HandsConfirmDecision, source: HandsDecisionSource,
                             undo: Bool) {
        handle(store.apply(.decided(jobId: jobId, ref: ref, decision: decision == .approve ? .approve : .deny)))
        let started = ProbeClock.monoNs()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.api.handsDecideConfirm(jobId: jobId, ref: ref, decision: decision, source: source, shownMs: 0,
                                                      clientId: UUID().uuidString.lowercased())
                self.logDecide("confirm", decision.rawValue, source: source, ok: true, code: nil, started: started, undo: undo)
            } catch {
                let code = (error as? AsterAPIError)?.code ?? "transport"
                self.logDecide("confirm", decision.rawValue, source: source, ok: false, code: code, started: started, undo: undo)
                self.decisionRefused(jobId: jobId, code: code)
            }
        }
    }

    private func postAnswer(jobId: String, ref: String, choice: Int?, text: String?, source: HandsDecisionSource) {
        handle(store.apply(.decided(jobId: jobId, ref: ref, decision: .answer)))
        let started = ProbeClock.monoNs()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.api.handsDecideQuestion(jobId: jobId, ref: ref, choice: choice, text: text, source: source,
                                                       clientId: UUID().uuidString.lowercased())
                self.logDecide("question", choice == nil ? "text" : "choice", source: source, ok: true, code: nil,
                               started: started, undo: false)
            } catch {
                let code = (error as? AsterAPIError)?.code ?? "transport"
                self.logDecide("question", choice == nil ? "text" : "choice", source: source, ok: false, code: code,
                               started: started, undo: false)
                self.decisionRefused(jobId: jobId, code: code)
            }
        }
    }

    /// 409 already_resolved → "Already answered"; 410 expired → "That question expired" (design §5.7), on the task line.
    private func decisionRefused(jobId: String, code: String) {
        guard let i = trackedIndex(job: jobId) else { return }
        switch code {
        case "already_resolved": tailNote(tracked[i].boardId, .alreadyAnswered)
        case "expired", "ref_expired": tailNote(tracked[i].boardId, .expired)
        default: break
        }
    }

    private func logDecide(_ kind: String, _ decision: String, source: HandsDecisionSource, ok: Bool, code: String?,
                           started: UInt64, undo: Bool) {
        log.log("hands_decide", data: ["kind": .string(kind), "decision": .string(decision), "source": .string(source.rawValue),
                                       "ok": .bool(ok), "code": code.map { .string($0) } ?? .null,
                                       "ms": .double(ProbeClock.ms(from: started, to: ProbeClock.monoNs())), "undo": .bool(undo)])
    }

    // MARK: Memory (design §5.10; crit S9)

    private func isOffRecord(_ t: Tracked) -> Bool {
        t.offRecord || (t.jobId.flatMap { store.snapshot.memos[$0]?.offRecord } ?? false)
    }

    /// Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 3): asked in a turn the wearer asked to keep
    /// private (the tracked flag, or its memo after a relaunch or a re-seed).
    private func jobIsPrivate(_ t: Tracked) -> Bool {
        t.isPrivate || (t.jobId.flatMap { store.snapshot.memos[$0]?.isPrivate } ?? false)
    }

    /// Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 3): the turns of these do_task calls became private
    /// (RECENT CONVERSATION's log, after every wearer line): their jobs, and their memos for a later conversation's
    /// re-seed, are private. Logged `hands_job_private {jobs}` (counts only).
    func noteCallsPrivate(_ callIds: [String]) {
        guard !callIds.isEmpty else { return }
        // Quality 25 Oct r3 final fix-up (the final skeptic's should-fix 1): and the jobs made again of them (Try again,
        // Run again), however many times over: the same ask, made again before he said it.
        var ids = Set(callIds)
        while true {
            let more = tracked.filter { t in !ids.contains(t.boardId) && t.againOf.map { ids.contains($0) } == true }
            guard !more.isEmpty else { break }
            ids.formUnion(more.map(\.boardId))
        }
        var marked = 0
        for i in tracked.indices where ids.contains(tracked[i].boardId) && !tracked[i].isPrivate {
            tracked[i].isPrivate = true
            marked += 1
            if let jobId = tracked[i].jobId, var memo = store.snapshot.memos[jobId], !memo.isPrivate {
                memo.isPrivate = true
                store.setMemo(memo, for: jobId)
            }
            if inItsConversation(tracked[i]) { conversation?.handsNotePrivateCall(tracked[i].boardId) }
        }
        if marked > 0 { log.log("hands_job_private", data: ["jobs": .int(marked)]) }
    }

    /// A job asked off the record, while the conversation now is on the record (a later one): nothing of it may be noted,
    /// spoken or written there.
    private func offRecordElsewhere(_ boardId: String) -> Bool {
        guard let i = trackedIndex(board: boardId), isOffRecord(tracked[i]) else { return false }
        return !readings().offRecord
    }

    var offRecordJobIds: Set<String> {
        guard !readings().offRecord else { return [] }
        return Set(tracked.filter { isOffRecord($0) }.map(\.boardId))
    }

    /// Quality 25 Oct r3 final merge: the re-seed's `privateQuery` reached only the jobs it seeds; the board keeps a
    /// running job, and a result not opened yet, at a conversation's end (TaskBoard.keptAtReset), and the re-seed skips
    /// those. Fail closed: any job asked in a private turn, outside the conversation it was asked in (by its History
    /// record, as History and the journal decide). A job made again of one is that conversation's too (`start`).
    var privateJobIds: Set<String> {
        Set(tracked.filter { jobIsPrivate($0) && !inItsConversation($0) }.map(\.boardId))
    }

    /// "Off the record" said after the ask (the landing's privacy check, issue 2; design §5.10): it covers the whole
    /// conversation, as History, the journal and the archive take it, so every job asked in this conversation so far is
    /// off the record from now on. Its memo says so at once, or when its create answers (create() keeps it), so a later
    /// conversation gets none of its words, the journal no record or aside of it, and jobs.json drops its words once it
    /// closes. The server keeps the create's own flag (WIRE has no route to change it after the create).
    /// A job is this conversation's by its History record or by the coordinator's own mark (the final merge round's
    /// skeptic): Forget everything with "Also delete History" and a delete from History leave History with no record of
    /// the conversation while the call goes on, and "forget this conversation" opens a new one, so the record alone
    /// missed the jobs asked before (and, with no record, after). Fail closed: every job started while this
    /// conversation ran, whatever History holds of it now.
    func conversationWentOffRecord() {
        let id = conversation?.handsConversationId
        let mark = conversationMark
        guard id != nil || mark != nil else { return }
        var jobs = 0
        for i in tracked.indices where (id != nil && tracked[i].conversationId == id)
            || (mark != nil && tracked[i].conversationMark == mark) {
            if !isOffRecord(tracked[i]) { jobs += 1 }
            // Its own flag too when a memo already says so (a job only a snapshot brought): the create reply's memo
            // keeps it.
            tracked[i].offRecord = true
            if let jobId = tracked[i].jobId, store.snapshot.memos[jobId]?.offRecord != true {
                var memo = store.snapshot.memos[jobId] ?? HandsJobMemo()
                memo.offRecord = true
                store.setMemo(memo, for: jobId)
            }
        }
        if jobs > 0 { log.log("hands_off_record", data: ["jobs": .int(jobs)]) }
    }

    /// The job's own conversation is the current one (History writes only there).
    private func inItsConversation(_ t: Tracked) -> Bool {
        guard let origin = t.conversationId else { return false }
        return origin == conversation?.handsConversationId
    }

    private func recordDecision(_ jobId: String, _ summary: String) {
        guard let i = trackedIndex(job: jobId), !isOffRecord(tracked[i]), inItsConversation(tracked[i]) else { return }
        conversation?.handsAppendHistoryCard(kind: HandsHistoryCopy.kind, summary: summary, sent: false, visual: nil,
                                             journalPrivate: jobIsPrivate(tracked[i]))
    }

    /// Design §5.10: the result's History card in the job's own conversation (a private one keeps only the label). Quality
    /// 25 Oct r3 final fix-up: a private turn's job's cards are private in the journal (`journalPrivate`): the journal's
    /// rule for a private result's card (`JournalPrivateResult.delivers`, by the result's words) misses a machine card,
    /// which names the job too, and a failure's card has no result to match.
    private func recordResultHistory(boardId: String, job: HandsJob, sent: Bool) {
        guard let i = trackedIndex(board: boardId) else { return }
        let t = tracked[i]
        var carded = false
        if !isOffRecord(t), inItsConversation(t) {
            let quiet = jobIsPrivate(t)
            if let result = job.result {
                if HandsDeliveryPolicy.isPrivate(result) {
                    conversation?.handsAppendHistoryCard(kind: HandsHistoryCopy.kind,
                                                         summary: HandsHistoryCopy.privateResult(label: job.label),
                                                         sent: sent, visual: nil, journalPrivate: quiet)
                } else {
                    let visual = HandsHistoryCopy.fact(result, clock: clock).map {
                        HistoryVisual.fact(HistoryFact(value: $0.value, label: $0.label, source: $0.source, imageJPEG: nil))
                    }
                    conversation?.handsAppendHistoryCard(kind: HandsHistoryCopy.kind,
                                                         summary: HandsHistoryCopy.result(label: job.label, result: result,
                                                                                          clock: clock),
                                                         sent: sent, visual: visual, journalPrivate: quiet)
                }
            } else {
                conversation?.handsAppendHistoryCard(kind: HandsHistoryCopy.kind,
                                                     summary: HandsHistoryCopy.failed(label: job.label,
                                                                                      code: job.error?.code ?? "error"),
                                                     sent: sent, visual: nil, journalPrivate: quiet)
            }
            carded = true
        }
        log.log("hands_memory", data: ["history_card": .bool(carded), "aside": false, "late_aside": false])
    }

    /// Crit S9: a result that closes after its conversation ended goes into that conversation's archive, right behind
    /// its ask (the line id kept in the memo), never into the next one. In its own conversation the history track
    /// archives it from the board, and its History card comes with the delivery. A private one (`bridged` is its label
    /// only) is marked private there, and so is a private turn's job's (Quality 25 Oct r3 final fix-up, the final
    /// skeptic's nit): its place right behind its ask made it private only when that ask's line was kept; without one it
    /// went at the end of the transcript, into whatever turn came last.
    private func archiveLateResult(_ t: Tracked, job: HandsJob, bridged: QuickSearchResult, isPrivate: Bool) {
        let memo = store.snapshot.memos[job.jobId]
        guard let origin = t.conversationId ?? memo?.conversationId, origin != conversation?.handsConversationId else { return }
        guard !isOffRecord(t), let startedAt = t.conversationStartedAt ?? memo?.conversationStartedAt else {
            log.log("hands_memory", data: ["history_card": false, "aside": false, "late_aside": false])
            return
        }
        let summary = RecentLookup.summary(bridged)
        let text = RecentText.clean(summary.text)
        guard !text.isEmpty else { return }
        let line = MemoryTranscriptLine(id: UUID(), speaker: .aster, text: text, at: Date(),
                                        isPrivate: isPrivate ? true : nil,
                                        aside: RecentLookup.asideValue(summary.unsure ? .unsure : .found), tool: "do_task")
        let after = memo?.askLineId ?? conversation?.handsAskLineId(callId: t.boardId)
        let archived = conversation?.handsArchiveLateResult(conversation: origin, startedAt: startedAt, line: line,
                                                            after: after) ?? false
        log.log("hands_memory", data: ["history_card": false, "aside": false, "late_aside": .bool(archived)])
    }

    /// Crit S9: the ask line's archive id, kept in the memo while the conversation that asked still holds it.
    private func captureAskLine(_ i: Int) {
        let t = tracked[i]
        guard let jobId = t.jobId, var memo = store.snapshot.memos[jobId], memo.askLineId == nil,
              let line = conversation?.handsAskLineId(callId: t.boardId) else { return }
        memo.askLineId = line
        store.setMemo(memo, for: jobId)
    }

    /// Crit S10: the result was given (spoken, or its card went up); a later conversation does not re-seed it.
    private func markGiven(_ jobId: String) {
        guard !jobId.isEmpty, store.state.jobs[jobId] != nil else { return }
        var memo = store.snapshot.memos[jobId] ?? HandsJobMemo()
        guard !memo.given else { return }
        memo.given = true
        store.setMemo(memo, for: jobId)
    }

    // MARK: The conversation (AppModel's voiceState observer; crits S9, S10)

    /// A conversation began: the probe, the pump, a new conversation for the nag policy; at its first live tick the
    /// board is re-seeded from the store, and at its first resting moment the newest unopened result is shown once.
    func conversationStarted() {
        pruneTracked()
        // AppModel tells it once per conversation; a second start before an end keeps the mark (fail closed: the jobs
        // already started stay this conversation's).
        if conversationMark == nil { conversationMark = UUID() }
        conversationOpen = true
        nag.conversationBegan(UUID().uuidString)
        reseedPending = true
        reshowPending = true
        updatePump()
        Task { @MainActor [weak self] in _ = await self?.probe(.conversationStart) }
    }

    /// The conversation ended: the ask lines are kept for late results; deliveries go to the phone from now on, and the
    /// ones still waiting (for the floor, the gate) go now: the router stops ticking with the call (design §5.11).
    func conversationEnded() {
        for i in tracked.indices { captureAskLine(i) }
        pruneTracked()
        conversationOpen = false
        conversationMark = nil
        reseedPending = false
        reshowPending = false
        updatePump()
        serveWithoutConversation()
    }

    /// The jobs this app run tracks never grow for good (each keeps his request, and a removed job its whole copy, off the
    /// record or not): one whose board line is gone, whose job is closed or gone from the store or whose create was
    /// refused, with nothing left to do for it (no delivery queued or on its way, no held send, no card of it on the
    /// lens), leaves the list. A create still on its way always stays. Called at a conversation's start and end only,
    /// never inside handle(_:) (create() looks its entry up again after it).
    private func pruneTracked() {
        let before = tracked.count
        tracked.removeAll { t in
            guard router.board.task(id: t.boardId) == nil else { return false }
            if t.jobId == nil && t.failedLocally == nil { return false }
            if queue.contains(where: { $0.boardId == t.boardId }) || delivering.contains(t.boardId) { return false }
            if ownedFrames.values.contains(where: { $0.boardId == t.boardId }) { return false }
            if let id = t.jobId {
                if heldApproval?.jobId == id { return false }
                if store.state.jobs[id]?.isOpen == true { return false }
            }
            return true
        }
        guard tracked.count < before else { return }
        let kept = Set(tracked.map(\.boardId))
        bannerUntil = bannerUntil.filter { kept.contains($0.key) }
        log.log("hands_board", data: ["reason": "prune", "jobs": .int(before - tracked.count), "tracked": .int(tracked.count)])
    }

    /// Crit S10: the machine jobs the store holds that the board does not list (open jobs, and results not given yet
    /// that closed within 2 h). A job whose line left the board keeps its board number when free (TaskBoard.seeded); a
    /// job of an earlier app run is tracked again under "hands_<jobId>" and the board numbers it. Never job.no, the
    /// workspace's job counter (WIRE §2): in the 90s it numbered every later task past the 99 the task tools take.
    /// While a create of this phone is on its way, a job no line tracks may be its job (the pump's snapshot came before
    /// the reply): it waits for a later tick, once the create answered (its reply attaches the job to its own line) or
    /// failed, so it never gets a second line ("asked off the record", running for good).
    private func reseed() {
        reseedPending = false
        guard settings.flagHands, !laneMissing else { return }
        let now = Date()
        let t = router.now
        let createsOnTheirWay = tracked.contains { $0.jobId == nil && $0.failedLocally == nil }
        var deferred = false
        var seeds: [TaskItem] = []
        var open: [String] = []
        for job in store.state.orderedJobs {
            let memo = store.snapshot.memos[job.jobId]
            // Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 3): a job asked in a private turn.
            let isPrivate = memo?.isPrivate == true || (trackedIndex(job: job.jobId).map { jobIsPrivate(tracked[$0]) } ?? false)
            let waiting = job.state == .done && job.result != nil && memo?.given != true
                && (job.closedAt.map { now.timeIntervalSince($0) <= Self.reseedResultWindow } ?? false)
            guard job.isOpen || waiting else { continue }
            let age = max(0, now.timeIntervalSince(job.createdAt))
            let boardId: String
            var number = 0
            if let i = trackedIndex(job: job.jobId) {
                boardId = tracked[i].boardId
                guard router.board.task(id: boardId) == nil else { continue }
                number = tracked[i].boardNumber ?? 0
            } else {
                if createsOnTheirWay {
                    deferred = true
                    continue
                }
                boardId = Self.seedPrefix + job.jobId
                let call = HandsDoTaskCall(request: job.request ?? job.label, label: job.label, understood: job.understood,
                                           kind: job.kind)
                tracked.append(Tracked(boardId: boardId, clientJobId: job.clientJobId ?? "", jobId: job.jobId, call: call,
                                       startedAt: t - age, createdAt: job.createdAt, conversationId: memo?.conversationId,
                                       conversationStartedAt: memo?.conversationStartedAt, offRecord: memo?.offRecord ?? false,
                                       isPrivate: memo?.isPrivate ?? false))
            }
            var showable = false
            if waiting, let result = job.result {
                let elapsed = Int(max(0, (job.closedAt ?? now).timeIntervalSince(job.startedAt ?? job.createdAt)) * 1000)
                if let bridged = HandsResultBridge.kept(result, jobLabel: job.label, elapsedMs: elapsed) {
                    // For task_result, Open and RECENT CONVERSATION only, on the record or off it: a re-seeded result is
                    // not a new one. Its journal record was decided once, at its close (closed(): only in the
                    // conversation it was asked in, crit C11, else nowhere). Journaled here it would land in the next
                    // conversation (design S9: never), with his request too, even after he deleted the one it was asked
                    // in. A private turn's job's neither (Quality 25 Oct r3 landing fix-up).
                    router.storeExternalResult(bridged, query: job.request ?? job.label, taskId: boardId, journal: false)
                    showable = HandsLensCopy.resultCard(result, clock: clock) != nil
                }
            }
            // A re-seeded result lingers its 10 min from now (TaskLimits.doneUnopenedLinger). A private job's Tasks line holds
            // none of its words (`privateQuery`).
            seeds.append(TaskItem(id: boardId, number: number, kind: .job, title: job.label,
                                  query: isPrivate ? Self.privateQuery : job.request ?? job.label,
                                  state: job.isOpen ? .running : .done, startedAt: t - age, finishedAt: job.isOpen ? nil : t,
                                  resultRef: job.isOpen ? nil : TaskResultRef(key: boardId, showable: showable)))
            if job.isOpen { open.append(job.jobId) }
        }
        if deferred { reseedPending = true }
        guard !seeds.isEmpty else { return }
        router.seedExternalTasks(seeds)
        for seed in seeds {
            router.labelExternalTask(seed.id, label: seed.title)
            if let i = trackedIndex(board: seed.id) { tracked[i].boardNumber = router.taskNumber(seed.id) }
        }
        for jobId in open { project(jobId) }
        log.log("hands_board", data: ["jobs": .int(seeds.count), "reason": "reseed"])
    }

    /// Crit S10, design §1.6: at the conversation's first resting moment, a pending decision card (counted by the nag
    /// policy) and the newest unopened result checked within 30 min, once, lens-only, with no chime or note. An older
    /// result stays a task line and lives on the phone.
    private func reshowAtConversationStart() {
        reshowPending = false
        for job in store.state.needsYouQueue where trackedIndex(job: job.jobId) != nil {
            guard let ref = job.pending?.ref, !decisionCardOnLens(ref: ref), !queued(.needsYou, jobId: job.jobId) else { continue }
            if nag.takeReshow(ref: ref, asked: false) { enqueue(job.jobId, .needsYou) }
        }
        let now = Date()
        let candidates: [(boardId: String, job: HandsJob, checked: Date)] = tracked.compactMap { t in
            guard let id = t.jobId, let job = store.state.jobs[id], job.state == .done, let result = job.result,
                  let item = router.board.task(id: t.boardId), item.state == .done, !item.opened,
                  store.snapshot.memos[id]?.given != true else { return nil }
            let checked = result.checkedAt ?? job.closedAt ?? .distantPast
            guard now.timeIntervalSince(checked) <= Self.reshowResultWindow else { return nil }
            return (t.boardId, job, checked)
        }
        if let newest = candidates.max(by: { $0.checked < $1.checked }) {
            showResult(boardId: newest.boardId, job: newest.job, reshow: true)
        }
    }

    // MARK: The app (the switch, the probe, the pump, the Jobs route; crits S19, S20, S27)

    /// Settings › Personal › Aster's machine and its options. Switching it off answers every pending OK "Don't" (and a
    /// held send) and stops the pump (crit S27); switching it on probes the lane. The first call only applies them.
    func applySettings(_ new: ExperienceSettings) {
        let old = settings
        settings = new
        defer { updatePump() }
        guard settingsApplied else {
            settingsApplied = true
            return
        }
        if old.flagHands, !new.flagHands { switchedOff() }
        if !old.flagHands, new.flagHands {
            if conversationOpen { reseedPending = true }   // the lines the switch took off come back at the next tick
            Task { @MainActor [weak self] in _ = await self?.probe(.settingOn) }
        }
    }

    private func switchedOff() {
        if heldApproval != nil { cancelHeldApproval(source: .phone) }
        var denied = 0
        for job in store.state.orderedJobs where job.isOpen {
            guard let pending = job.pending, !pending.decided, case .confirm = pending.item else { continue }
            postConfirm(jobId: job.jobId, ref: pending.ref, decision: .deny, source: .phone, undo: false)
            afterDecision(ref: pending.ref, boardId: trackedIndex(job: job.jobId).map { tracked[$0].boardId }, note: .declined)
            denied += 1
        }
        queue.removeAll()
        // Design §5.11: nothing of the machine stays actionable while the switch is off (each act would reach the server):
        // its question, OK and undo cards leave the lens, its banners end and its board lines go (their Cancel, Open and
        // task_result). The first conversation after it is switched on again re-seeds them from the store.
        for (key, frame) in ownedFrames where frame.ref != nil {
            ownedFrames[key] = nil
            if lens?.handsFrameOnLens == key { lens?.clearHandsCard(key) }
        }
        for boardId in Array(bannerUntil.keys) { endBanner(boardId) }
        router.dropExternalTasks(tracked.map(\.boardId))
        log.log("hands_switch", data: ["on": false, "denied": .int(denied), "lines": .int(tracked.count)])
    }

    /// GET status now, when HandsPumpPolicy.shouldProbe allows it (never with the switch off).
    @discardableResult
    func probe(_ trigger: HandsProbeTrigger) async -> HandsProbeOutcome {
        guard let pump else { return .skipped }
        let outcome = await pump.probe(trigger, flagHands: settings.flagHands)
        updatePump()
        return outcome
    }

    /// The phone was paired with Aster again (AppModel's pairing reached "paired"): a pump stopped by a repair code
    /// ("Pair again") runs again as soon as its policy lets it, and the lane is asked at once.
    func devicePaired() {
        pump?.clearRepairStop()
        updatePump()
        Task { @MainActor [weak self] in _ = await self?.probe(.paired) }
    }

    /// Starts or stops the events long-poll as HandsPumpPolicy says (crit S20).
    func updatePump() {
        guard let pump else { return }
        var input = HandsPumpInput()
        input.flagHands = settings.flagHands
        input.laneMissing = laneMissing
        input.machinePaired = machinePaired
        input.conversationLive = conversationOpen || readings().conversationLive
        input.openJobs = store.state.openJobs.count
        input.jobsScreenVisible = jobsScreenVisible
        input.machineScreenVisible = machineScreenVisible
        input.appActive = appActive
        pump.update(input)
    }

    /// asterpocket://jobs (the list) and asterpocket://jobs/<id> (a hands notification tap). False for any other URL.
    @discardableResult
    func openJobs(from url: URL) -> Bool {
        guard url.scheme?.lowercased() == "asterpocket", url.host?.lowercased() == "jobs" else { return false }
        openJobs(jobId: HandsPresentation.jobId(fromURL: url))
        return true
    }

    func openJobs(jobId: String?) {
        jobsRequest = HandsJobsRequest(jobId: jobId, at: Date())
        log.log("hands_open_jobs", data: ["job": .bool(jobId != nil)])
        Task { @MainActor [weak self] in _ = await self?.probe(.jobsScreen) }
    }

    // MARK: The phone's screens (P9: Jobs, a job's detail, Aster's machine, pairing; design §1.8, §5.8, §5.11)

    /// A machine was paired on this phone at some point (the Home row, "What leaves your phone").
    var everPaired: Bool { store.snapshot.everPaired }

    /// The Jobs screen acts only with the switch on and the lane there (design §5.11: otherwise it is read-only).
    var phoneCanAct: Bool { settings.flagHands && !laneMissing }

    /// The Jobs list and a job's detail on screen. Both count: the list's onDisappear can come after the detail's onAppear
    /// when the detail is pushed over it. The pump runs while either shows (crit S20).
    private var jobsScreens = 0

    func noteJobsScreen(appeared: Bool) {
        jobsScreens = max(0, jobsScreens + (appeared ? 1 : -1))
        jobsScreenVisible = jobsScreens > 0
    }

    /// What the Jobs screen and the Home row read: the store's jobs and machine, the lane, a held send's window (its
    /// seconds left from `now`) and the jobs whose cancel is on its way.
    func phoneState(now: Date = Date()) -> HandsPhoneState {
        var s = HandsPhoneState()
        s.jobs = store.state.orderedJobs
        s.machine = store.state.machine
        s.halted = store.state.halted
        s.laneMissing = laneMissing
        s.everPaired = store.snapshot.everPaired
        s.checkedAt = store.snapshot.machineCheckedAt
        s.cancelling = cancelSent
        if let held = heldApproval {
            s.undo = HandsUndoWindow(jobId: held.jobId, verb: held.confirm.verb,
                                     until: now.addingTimeInterval(max(0, held.remaining)))
        }
        return s
    }

    func jobsScreen(now: Date = Date()) -> HandsJobsScreen {
        HandsPresentation.jobsScreen(phoneState(now: now), now: now, clock: clock, switchOn: settings.flagHands,
                                     canStartJobs: canStartJobs)
    }

    /// A job's detail; nil when the job is not on this phone (removed, or past the store's 30 days).
    func jobDetail(jobId: String, now: Date = Date()) -> HandsJobDetail? {
        guard let job = store.state.jobs[jobId] else { return nil }
        return HandsPresentation.detail(job, phoneState(now: now), now: now, clock: clock, canStartJobs: canStartJobs,
                                        switchOn: settings.flagHands)
    }

    /// A new job may start now (Try again, Run again): the switch on, the lane there, a machine paired, not stopped.
    private var canStartJobs: Bool { handsActive && !store.state.halted }

    /// Settings › Personal › Aster's machine, row by row.
    var settingsRows: [HandsSettingsRow] {
        HandsPresentation.settingsRows(HandsSettingsInput(switchOn: settings.flagHands, laneMissing: laneMissing,
                                                          machine: store.state.machine, halted: store.state.halted,
                                                          speakResults: settings.handsSpeakResults,
                                                          autoLive: settings.flagHandsAutoLive,
                                                          phoneNotices: settings.handsPhoneNotices), clock: clock)
    }

    /// A Jobs row's button (design §1.8; CB14: Approve on the phone stands in for the pinch, a send or post held in the
    /// phone's undo window). Only what the row offers now, nothing while the screen is read-only, and a decision only on
    /// the item the row showed (`ref`: HandsJobRow.ref as it was drawn): once another question or OK replaced it, decide
    /// refuses it (not_pending), so a tap that lands as the machine moves on acts on nothing. Open and a typed answer are
    /// the screen's own (the detail; the reply sheet, then answerFromPhone).
    func phoneAction(_ action: HandsJobAction, jobId: String, ref: String?) {
        guard phoneCanAct, let job = store.state.jobs[jobId] else { return }
        let offered = HandsPresentation.row(job, phoneState(), now: Date(), clock: clock, canStartJobs: canStartJobs)
            .buttons.map(\.action)
        guard offered.contains(action) else {
            log.log("hands_phone_action", data: ["ok": false, "code": "not_offered"])
            return
        }
        let item = ref ?? ""
        switch action {
        case .cancel:
            cancelFromPhone(job)
        case .tryAgain:
            runAgain(jobId: jobId)
        case .choice(let n):
            decide(jobId: jobId, ref: item, decision: .choice(n), source: .phone)
        case .approve:
            decide(jobId: jobId, ref: item, decision: .approve, source: .phone)
        case .decline:
            decide(jobId: jobId, ref: item, decision: .deny, source: .phone)
        case .undo:
            if heldApproval?.jobId == jobId, heldApproval?.ref == item { cancelHeldApproval(source: .phone) }
        case .typeAnswer, .open:
            break
        }
    }

    /// The reply sheet's Send: the answer to a free-text question, or "Other" (trimmed, at most WIRE's 300 characters),
    /// only to the question the sheet was opened on (`ref`): decide refuses it (not_pending) once another replaced it.
    func answerFromPhone(jobId: String, ref: String?, text: String) {
        let answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard phoneCanAct, !answer.isEmpty, let job = store.state.jobs[jobId], HandsPresentation.needsDecision(job, phoneState()),
              case .question(let question)? = job.pending?.item, question.isFreeText || question.other else { return }
        decide(jobId: jobId, ref: ref ?? "", decision: .text(String(answer.prefix(HandsLimits.decideText))), source: .phone)
    }

    /// Cancel on the phone: through the board when the job has a line there, else straight to the lane (a job of an
    /// earlier app run). A send of the job held in its window is denied first.
    private func cancelFromPhone(_ job: HandsJob) {
        let source = HandsDecisionSource.phone.rawValue
        if let i = trackedIndex(job: job.jobId), cancelJob(boardId: tracked[i].boardId, source: source) { return }
        if let held = heldApproval, held.jobId == job.jobId { cancelHeldApproval(source: .phone, outcome: "job_cancelled") }
        retireDecisions(jobId: job.jobId)
        _ = sendCancel(jobId: job.jobId, source: source)
    }

    /// Run again (a job's detail) and Try again (a failed row): the same request as a new job, decided like do_task, with
    /// the job's own words as heard, off the record when the job was or the conversation is now, and once while the job
    /// it started is open (B13's dedupe). Never for an open job or after an approved send, post or delete
    /// (HandsPresentation.canRunAgain); nothing while the screen is read-only.
    @discardableResult
    func runAgain(jobId: String) -> Bool {
        guard phoneCanAct, let job = store.state.jobs[jobId], HandsPresentation.canRunAgain(job) else { return false }
        let t = trackedIndex(job: jobId).map { tracked[$0] }
        let call = t?.call ?? HandsDoTaskCall(request: job.request ?? job.label, label: job.label,
                                              understood: job.understood, kind: job.kind)
        let offRecord = (t.map { isOffRecord($0) } ?? false) || store.snapshot.memos[jobId]?.offRecord == true
        let isPrivate = (t.map { jobIsPrivate($0) } ?? false) || store.snapshot.memos[jobId]?.isPrivate == true
        let memo = store.snapshot.memos[jobId]
        let from = t.map { original($0) } ?? Original(boardId: nil, conversationId: memo?.conversationId,
                                                      conversationStartedAt: memo?.conversationStartedAt)
        return startAgain(call, heard: job.heard, offRecord: offRecord, isPrivate: isPrivate, original: from)
    }

    /// Remove from phone (a job's detail): a closed job leaves this phone's list and file for good (the server's 24 h copy
    /// never comes back: HandsState.removed), with its notifications. Its board line, if any, keeps answering from the
    /// copy it had.
    func removeFromPhone(jobId: String) {
        guard let job = store.state.jobs[jobId], !job.isOpen else { return }
        if let i = trackedIndex(job: jobId) { tracked[i].removedCopy = job }
        handle(store.apply(.removed(jobId: jobId)))
        notifier?.withdraw(ids: HandsNotificationKind.allCases.map { HandsPresentation.notification($0, jobId: jobId).id })
        log.log("hands_remove", data: ["state": .string(job.state.rawValue)])
    }

    /// Stop everything on the Jobs screen: one tap, no question (it only stops; design §5.8). The phone says nothing (he
    /// is looking at it); the lens shows L7 when it is up.
    func stopEverythingFromPhone() {
        guard phoneCanAct else { return }
        stopAll(source: .phone)
    }

    /// Resume, on the Jobs screen's banner or in Aster's machine. The phone says nothing.
    func resumeFromPhone() {
        guard phoneCanAct else { return }
        resumeMachine()
    }

    /// Pairing step 1 (design §1.8, CB12): the code he typed (spaces and dashes ignored) is claimed for this phone. A code
    /// that isn't 6 digits never leaves the phone.
    func pairClaim(code typed: String) async -> HandsPairOutcome {
        guard let code = HandsPresentation.pairCode(typed) else { return .failed(HandsPresentation.pairCodePrompt) }
        do {
            let reply = try await api.handsPairClaim(code: code)
            log.log("hands_pair", data: ["phase": "claim", "ok": true, "replaces": .bool(reply.replaces != nil)])
            return .claimed(reply)
        } catch {
            let why = pairFailureCode(error)
            log.log("hands_pair", data: ["phase": "claim", "ok": false, "code": .string(why)])
            return .failed(HandsPresentation.pairingFailure(why))
        }
    }

    /// Pairing step 2: Approve (it replaces a machine paired before). The machine's state is asked at once, and
    /// notifications are asked for once, with Aster in front, while "Notify me on the phone" is on (design §5.9).
    func pairApprove(code typed: String) async -> HandsPairOutcome {
        guard let code = HandsPresentation.pairCode(typed) else { return .failed(HandsPresentation.pairCodePrompt) }
        do {
            let reply = try await api.handsPairApprove(code: code, approve: true)
            log.log("hands_pair", data: ["phase": "approve", "approve": true, "ok": .bool(!reply.declined)])
            if reply.declined { return .failed(HandsPresentation.pairingFailure("pairing_not_found")) }
        } catch {
            let why = pairFailureCode(error)
            log.log("hands_pair", data: ["phase": "approve", "approve": true, "ok": false, "code": .string(why)])
            return .failed(HandsPresentation.pairingFailure(why))
        }
        await refreshAfterPairing()
        if settings.handsPhoneNotices { await notifier?.askPermissionOnce() }
        return .paired
    }

    /// Cancel on the words (or the sheet closed there): the claim is declined on the server. Best effort.
    func pairDecline(code typed: String) async {
        guard let code = HandsPresentation.pairCode(typed) else { return }
        do {
            _ = try await api.handsPairApprove(code: code, approve: false)
            log.log("hands_pair", data: ["phase": "approve", "approve": false, "ok": true])
        } catch {
            log.log("hands_pair", data: ["phase": "approve", "approve": false, "ok": false,
                                         "code": .string(pairFailureCode(error))])
        }
    }

    /// Forget this machine: a send waiting in its undo window is denied first (crit S27), its bridge is revoked (WIRE §4:
    /// its open jobs fail machine_removed) and the state is asked again. nil when done, else what to tell him.
    func forgetMachine() async -> String? {
        cancelHeldApproval(source: .phone, outcome: "forget")
        do {
            var bridgeId = store.state.machine?.bridgeId
            if bridgeId == nil { bridgeId = try await api.handsBridges().first?.bridgeId }
            if let bridgeId { try await api.handsRevoke(bridgeId: bridgeId) }
            log.log("hands_pair", data: ["phase": "revoke", "ok": true, "found": .bool(bridgeId != nil)])
        } catch {
            let why = pairFailureCode(error)
            log.log("hands_pair", data: ["phase": "revoke", "ok": false, "code": .string(why)])
            return HandsPresentation.pairingFailure(why)
        }
        await refreshAfterPairing()
        return nil
    }

    /// The pairing changed: the machine's state now. A probe already in flight may carry the old answer: once more after.
    private func refreshAfterPairing() async {
        guard await probe(.paired) == .skipped, pump != nil, settings.flagHands else { return }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        _ = await probe(.paired)
    }

    private func pairFailureCode(_ error: Error) -> String {
        guard let error = error as? AsterAPIError else { return "transport" }
        if api.handsLaneMissing { return HandsPresentation.laneMissingCode }
        if error.requiresRepair { return HandsPresentation.repairCode }
        return error.code
    }

    #if DEBUG
    /// Debug-only test seams: run out every banner now; the seconds a board item's banner has left; the undo window's
    /// seconds left.
    func debugEndBannersForTests() {
        let now = router.now
        for key in bannerUntil.keys { bannerUntil[key] = now - 1 }
    }

    func debugBannerSecondsLeftForTests(_ boardId: String) -> Double? { bannerUntil[boardId].map { $0 - router.now } }

    var debugUndoSecondsLeftForTests: Double? { heldApproval?.remaining }
    #endif
}
