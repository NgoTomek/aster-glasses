// Wave 2 cloud bridge (docs/wave2/cloud-bridge-design.md §1.8, §5.8, §5.9; critique S15, S17; build plan step P6): the
// phone's words for Aster's machine.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Builders only: P9's screens lay these plain values out
// (their previews need no network) and P8c posts the notifications. Nothing here talks to aster-api or the machine.
// P9 adds: the read-only Jobs screen while the switch is off or the server has no lane (design §5.11), a job's detail
// (design §1.8: what he said, what Aster asked the machine, the step log, the result with its https sources, Run again,
// Remove from phone), the pairing failures and the forget question.
// The P9 fix-up: a row carries its open item's ref (its decisions act on that item only); one held send or post at a
// time (while another job's waits in its undo window, a send or post offers Decline only, with the reason); a delete's
// Approve asks "Delete for good?" first (design §1.3's second step); Try again only while a job could start and with
// words a create takes; a source link names the site it opens.
// The phone review (25 Oct): Approve only on what the row shows whole (everyone it goes to is listed when the target
// doesn't name them all; a send or a post with no preview, a field cut to WIRE's limits, or an allow that names nothing
// is Decline only, with its reason); payments are parked (an OK that names one is Decline only, and a question that
// names one in its question, header or any option offers no answer at all, with the reason); "Delete for good?"
// confirms only the item it was asked on (HandsJobQuestion). The phone finish: no decision is offered on a job while the
// machine is stopped or while his cancel of it is on its way (decide would refuse it), with a short note why.
// - The Jobs screen: NEEDS YOU (oldest open item first), RUNNING, TODAY and EARLIER, each row with its buttons:
//   choices, Reply / Other, Decline / Approve and the 10 s undo for an OK (the phone shows the whole preview and the
//   target verbatim; Decline only, with the reason, when the guard refuses either, or a send, post or delete names no
//   target), Cancel, Try again, Open; the secret and payment notices; Stop everything, or the Resume banner while the
//   machine is stopped.
// - The Home row (`Jobs ›`) and its lives-in line, hidden until a machine was paired or a job exists.
// - Settings › Personal › Aster's machine: its rows for each state (switch off, not on the server yet, no machine,
//   online / offline / OpenClaw not responding, the versions and the nightly update, stopped).
// - Pairing: the code field's rule, the machine's name and its four words, and the replace warning.
// - Notifications (crit S17): generic words only. The lock screen never shows the label, question, preview or result.
// Machine text (steps, questions, options, targets, previews, results) reaches these screens only through the card text
// guard (HandsCardText): a bidi control or a zero-width character refuses it. Nothing here has run on the phone.

import Foundation

// MARK: - What the screens read

/// A held approval in its undo window (design §5.7): Approve was tapped or pinched, and the decision goes to the machine
/// when the window ends unless Cancel comes first.
struct HandsUndoWindow: Equatable, Sendable {
    var jobId: String
    var verb: HandsConfirmVerb
    var until: Date
}

/// The phone's machine state as the Jobs screen and the Home row read it (HandsState plus what the coordinator holds).
struct HandsPhoneState: Equatable, Sendable {
    var jobs: [HandsJob] = []
    var machine: HandsMachine?
    /// Stop everything is in effect: new jobs wait for Resume.
    var halted = false
    /// The server has no machine lane (status 404, or a hands POST answered 403 device_scope).
    var laneMissing = false
    /// A machine was paired on this phone at some point.
    var everPaired = false
    /// When the phone last heard the machine's state.
    var checkedAt: Date?
    var undo: HandsUndoWindow?
    /// Jobs whose cancel the phone sent and the lane has not answered yet.
    var cancelling: Set<String> = []
}

// MARK: - The Jobs screen (design §1.8)

/// What a Jobs row's button does. P8c's coordinator acts on it (decide, cancel, a new job, the detail view).
enum HandsJobAction: Equatable, Sendable {
    case cancel
    case tryAgain
    /// The question's option n (options[n - 1]).
    case choice(Int)
    /// A typed answer: a free-text question, or "Other" when the machine allows one.
    case typeAnswer
    case approve
    case decline
    /// Cancel a held approval in its undo window.
    case undo
    /// The job's detail: the result with its sources, the step log, what was asked.
    case open
}

struct HandsJobButton: Equatable, Sendable {
    var title: String
    var action: HandsJobAction
    var destructive = false
    /// Asked first: a delete's Approve opens "Delete for good?" with a destructive Delete (design §1.3's second step).
    var asks: String?
}

/// A button that asks first (a delete's Approve), with the row as it was drawn when he tapped it: its Delete confirms
/// that item only. The row redraws every second while the question is up, and once its open item changed (the first
/// was settled elsewhere and the machine asked another) the question confirms nothing.
struct HandsJobQuestion: Equatable, Sendable {
    let button: HandsJobButton
    let row: HandsJobRow

    /// The action and the row as drawn at the tap, while `current` still shows that item; nil once it changed.
    func confirmed(current: HandsJobRow) -> (action: HandsJobAction, row: HandsJobRow)? {
        guard current.id == row.id, current.ref == row.ref else { return nil }
        return (button.action, row)
    }
}

struct HandsJobRow: Equatable, Sendable, Identifiable {
    /// The job id.
    var id: String
    /// The job's label ("Flights WAW"), or "Machine job".
    var title: String
    var detail: String
    /// An OK's whole preview (newlines read ⏎), or the hidden-characters line.
    var preview: String?
    /// Everyone an OK goes to, when its target line doesn't name them all ("To: Sam Patel, Ann Lee, Bob Jones"; each name
    /// through the card text guard). nil when the target names them all.
    var recipients: String?
    /// What the machine told the phone about this job: a secret it asked for, a payment it was refused.
    var notice: String?
    /// Why an OK offers no Approve: it is a payment, its target or a recipient has hidden characters, a send, a post or a
    /// delete names no target, the phone had to cut what the machine sent, a send or a post shows nothing of what goes
    /// out, or another job's send or post waits in its undo window. Why a question offers no answer: it names a payment.
    var warning: String?
    var buttons: [HandsJobButton]
    /// The open item's ref (its question or OK): the row's decisions and its reply sheet act on this item only, never on
    /// one that replaced it after the row was drawn. nil when the job asks nothing.
    var ref: String?
}

struct HandsJobsSection: Equatable, Sendable {
    enum Kind: String, Sendable, CaseIterable {
        case needsYou = "needs_you"
        case running
        case today
        case earlier
    }

    var kind: Kind
    var rows: [HandsJobRow]

    var title: String {
        switch kind {
        case .needsYou: return "NEEDS YOU"
        case .running: return "RUNNING"
        case .today: return "TODAY"
        case .earlier: return "EARLIER"
        }
    }
}

struct HandsJobsScreen: Equatable, Sendable {
    /// "Machine · online · checked 09:12".
    var machineLine: String
    /// "Stop everything": one tap, no confirmation (it only stops). nil while the machine is stopped.
    var stopEverything: String?
    /// While the machine is stopped: the banner and its button.
    var resumeBanner: String?
    var resumeButton: String?
    /// Only the sections that have rows, in this order: NEEDS YOU, RUNNING, TODAY, EARLIER.
    var sections: [HandsJobsSection]
    /// The one line when there is no job at all.
    var empty: String?
}

// MARK: - Home, settings, pairing, notifications

// MARK: - A job's detail (P9; design §1.8)

/// One line of a job's story: its time ("09:12", "Sun 09:10" on an earlier day) and what happened.
struct HandsDetailLine: Equatable, Sendable {
    var time: String
    var text: String
}

/// A page the result was read from: https only, opened in Safari.
struct HandsDetailLink: Equatable, Sendable {
    /// The machine's name for the page and the site it opens ("Google Flights · google.com"), or the site alone.
    var title: String
    var url: URL
}

/// The result as the detail shows it, every field through the card text guard.
struct HandsDetailResult: Equatable, Sendable {
    var hero: String?
    var label: String?
    var rows: [HandsResultRow]
    /// Up to 300 characters; it lives on the phone only (never a lens field).
    var summary: String?
    /// "Checked 09:14", "Checked Sun 09:10 · estimate".
    var checked: String
    var sources: [HandsDetailLink]
}

/// A job's detail (design §1.8).
struct HandsJobDetail: Equatable, Sendable {
    var title: String
    /// The job's row as the Jobs list draws it (its state line, an OK's whole preview, notices and buttons), without Open
    /// (this is the detail) and without Try again (Run again stands in for it).
    var row: HandsJobRow
    /// "You said": his words as heard, masked when the job was made.
    var youSaid: [String]
    /// "Aster asked the machine": the request and the understood line.
    var asked: [String]
    /// The machine's steps, its log lines and its notices, oldest first, at most 50.
    var steps: [HandsDetailLine]
    var result: HandsDetailResult?
    /// The machine's own words about a failure.
    var errorText: String?
    /// "Run again": the same request as a new job.
    var runAgain: String?
    /// "Remove from phone": a closed job only.
    var remove: String?
}

/// The Home row (`Jobs ›`) with its lives-in line.
struct HandsHomeRow: Equatable, Sendable {
    var title: String
    var livesIn: String
}

enum HandsSettingsToggle: String, Sendable {
    case machine
    case speakResults = "speak_results"
    case autoLive = "auto_live"
    case phoneNotices = "phone_notices"
}

enum HandsSettingsAction: String, Sendable {
    case pair
    case resume
    case forget
}

/// One row of Settings › Personal › Aster's machine, top to bottom.
enum HandsSettingsRow: Equatable, Sendable {
    case toggle(HandsSettingsToggle, title: String, on: Bool)
    case status(title: String, lines: [String])
    case action(HandsSettingsAction, title: String, destructive: Bool)
    case note(String)
}

/// What the Machine settings screen reads: the switches (P7's ExperienceSettings keys) and the machine's state.
struct HandsSettingsInput: Equatable, Sendable {
    var switchOn: Bool
    var laneMissing: Bool
    var machine: HandsMachine?
    var halted: Bool
    var speakResults: Bool
    var autoLive: Bool
    var phoneNotices: Bool
}

/// The pairing check (design §1.8): the machine's name and the same four words its terminal prints; Approve pairs it.
struct HandsPairingScreen: Equatable, Sendable {
    var name: String
    /// "OpenClaw · bridge 1.0.0".
    var machineLine: String?
    var words: [String]
    var wordsLine: String
    var check: String
    /// "This replaces “mac-standin”" when another machine is paired.
    var replaceWarning: String?
    var approve: String
    var cancel: String
}

enum HandsNotificationKind: String, Sendable, CaseIterable {
    case needsYou = "needs_you"
    case done
    case failed
}

/// The UNNotification interruption level P8c sets.
enum HandsNotificationLevel: String, Sendable {
    case timeSensitive = "time_sensitive"
    case passive
}

enum HandsNotificationSound: String, Sendable {
    /// The default sound (as the camera notice uses).
    case standard = "default"
    case silent = "none"
}

/// One local notification (design §5.9; crit S17): generic words only, its identifier `hands.<jobId>.<kind>` and the
/// URL that opens the job on the Jobs screen.
struct HandsNotificationContent: Equatable, Sendable {
    var id: String
    var title: String
    var body: String
    var url: String
    var level: HandsNotificationLevel
    var sound: HandsNotificationSound
}

// MARK: - The builders

enum HandsPresentation {
    static let jobsTitle = "Jobs"
    static let stopEverything = "Stop everything"
    static let resumeMachine = "Resume the machine"
    static let resumeBanner = "Your machine is stopped. New jobs wait until you resume it."
    static let empty = "No machine jobs yet."
    static let untitled = "Machine job"
    /// An OK whose preview the guard refuses: it is never approvable (the wearer must be able to judge it).
    static let hiddenPreview = "The preview has hidden characters, so it isn't shown. Decline unless you know what it is."
    static let paymentNotice = "Your machine tried to pay for something. Payments are off, so it was refused."
    /// At most this many closed jobs from earlier days.
    static let earlierLimit = 10
    /// The machine line while the switch is off (design §5.11: the jobs stay listed, read-only).
    static let offLine = "Aster's machine is off. Jobs are shown as they were."

    // MARK: Jobs

    /// `switchOn` false (the switch is off), or a server without the lane: read-only (`readOnly(_:switchOn:)`).
    /// `canStartJobs`: a new job may start now (the switch on, the lane there, a machine paired, not stopped); Try again
    /// is offered only then.
    static func jobsScreen(_ s: HandsPhoneState, now: Date, clock: HandsLensClock, switchOn: Bool = true,
                           canStartJobs: Bool = true) -> HandsJobsScreen {
        let screen = activeJobsScreen(s, now: now, clock: clock, canStartJobs: canStartJobs)
        return switchOn && !s.laneMissing ? screen : readOnly(screen, switchOn: switchOn)
    }

    /// Design §5.11: the jobs stay listed as they were, and only Open is left. No Stop everything, no Resume, no decision
    /// and no Cancel: each would reach the server, which the switch being off rules out (and a server without the lane
    /// refuses).
    static func readOnly(_ screen: HandsJobsScreen, switchOn: Bool) -> HandsJobsScreen {
        var out = screen
        if !switchOn { out.machineLine = offLine }
        out.stopEverything = nil
        out.resumeBanner = nil
        out.resumeButton = nil
        for s in out.sections.indices {
            for r in out.sections[s].rows.indices {
                out.sections[s].rows[r].buttons.removeAll { $0.action != .open }
            }
        }
        return out
    }

    private static func activeJobsScreen(_ s: HandsPhoneState, now: Date, clock: HandsLensClock,
                                         canStartJobs: Bool) -> HandsJobsScreen {
        let needs = s.jobs.filter { needsDecision($0, s) }
            .sorted { ($0.pendingOrder ?? Int.max, $0.no) < ($1.pendingOrder ?? Int.max, $1.no) }
        let running = s.jobs.filter { $0.isOpen && !needsDecision($0, s) }
            .sorted { ($0.createdAt, $0.no) < ($1.createdAt, $1.no) }
        let closed = s.jobs.filter { !$0.isOpen }.sorted { ($0.closedAt ?? $0.createdAt) > ($1.closedAt ?? $1.createdAt) }
        let today = closed.filter { isSameDay($0.closedAt ?? $0.createdAt, now, clock) }
        let earlier = closed.filter { !isSameDay($0.closedAt ?? $0.createdAt, now, clock) }.prefix(earlierLimit)
        var sections: [HandsJobsSection] = []
        func add(_ kind: HandsJobsSection.Kind, _ jobs: [HandsJob]) {
            guard !jobs.isEmpty else { return }
            sections.append(HandsJobsSection(kind: kind, rows: jobs.map {
                row($0, s, now: now, clock: clock, canStartJobs: canStartJobs)
            }))
        }
        add(.needsYou, needs)
        add(.running, running)
        add(.today, today)
        add(.earlier, Array(earlier))
        return HandsJobsScreen(machineLine: machineLine(s, clock: clock),
                               stopEverything: s.halted ? nil : stopEverything,
                               resumeBanner: s.halted ? resumeBanner : nil, resumeButton: s.halted ? resumeMachine : nil,
                               sections: sections, empty: sections.isEmpty ? empty : nil)
    }

    /// "Machine · online · checked 09:12", "Machine · offline since 09:20", "Machine on · OpenClaw not responding".
    static func machineLine(_ s: HandsPhoneState, clock: HandsLensClock) -> String {
        if s.laneMissing { return "Not on the server yet" }
        guard let m = s.machine, m.state != .never else { return "No machine paired" }
        if s.halted { return "Machine \u{00B7} stopped" }
        switch m.state {
        case .online:
            switch m.gateway {
            case .down: return "Machine on \u{00B7} OpenClaw not responding"
            case .incompatible: return "Machine on \u{00B7} OpenClaw not compatible"
            case .up, .unknown: return "Machine \u{00B7} online" + (s.checkedAt.map { " \u{00B7} checked " + clock.text($0) } ?? "")
            }
        case .offline: return "Machine \u{00B7} offline" + (m.lastSeen.map { " since " + clock.text($0) } ?? "")
        case .never: return "No machine paired"
        }
    }

    /// The job asks him something now and the phone takes his decision on it: not while the machine is stopped (the
    /// server refuses an approve then, and stops every open job), nor while his cancel of the job is on its way (it would
    /// meet job_closed). Either way decide would refuse the tap, so the row offers none and says why.
    static func needsDecision(_ job: HandsJob, _ s: HandsPhoneState) -> Bool {
        job.needsDecision && !s.halted && !s.cancelling.contains(job.jobId)
    }

    /// One job's row. `canStartJobs` false: no Try again (a tap could start nothing).
    static func row(_ job: HandsJob, _ s: HandsPhoneState, now: Date, clock: HandsLensClock,
                    canStartJobs: Bool = true) -> HandsJobRow {
        var row = HandsJobRow(id: job.jobId, title: title(job), detail: "", preview: nil, notice: notice(job), warning: nil,
                              buttons: [])
        if needsDecision(job, s), let pending = job.pending {
            row.ref = pending.ref
            switch pending.item {
            case .question(let question): fillQuestion(&row, question)
            case .confirm(let confirm):
                fillConfirm(&row, confirm, undo: s.undo.flatMap { $0.jobId == job.jobId ? $0 : nil },
                            otherHeld: s.undo.flatMap { $0.jobId != job.jobId ? $0 : nil }, now: now)
            }
            return row
        }
        if job.isOpen {
            row.detail = runningDetail(job, s, now: now, clock: clock)
            if job.state != .cancelling && job.state != .stopping && !s.cancelling.contains(job.jobId) {
                row.buttons = [HandsJobButton(title: "Cancel", action: .cancel)]
            }
            return row
        }
        switch job.state {
        case .done:
            row.detail = doneDetail(job, now: now, clock: clock)
            row.buttons = [HandsJobButton(title: "Open", action: .open)]
        case .failed:
            row.detail = job.interrupted ? "Interrupted \u{00B7} check first"
                : "Couldn't finish \u{00B7} " + TaskLines.jobReason(job.error?.code ?? "error")
            if job.canRetry, canStartJobs, canRunAgain(job) {
                row.buttons = [HandsJobButton(title: "Try again", action: .tryAgain)]
            }
        case .cancelled: row.detail = "Cancelled"
        case .stopped: row.detail = "Stopped"
        case .queued, .running, .needsYou, .stalled, .cancelling, .stopping: break
        }
        return row
    }

    static func title(_ job: HandsJob) -> String {
        let label = HandsCardText.guarded(job.label).map(LensText.clean) ?? ""
        return label.isEmpty ? untitled : label
    }

    /// The latest secret or payment notice of a job.
    static func notice(_ job: HandsJob) -> String? {
        guard let latest = job.notices.last(where: {
            $0.code == HandsNotice.secretRequested || $0.code == HandsNotice.paymentDenied
        }) else { return nil }
        if latest.code == HandsNotice.paymentDenied { return paymentNotice }
        let name = latest.header.flatMap(HandsCardText.guarded).map(LensText.clean) ?? ""
        return name.isEmpty ? "Your machine asked for a secret. Enter it yourself in the Control UI."
            : "Your machine asked for a secret (\(name)). Enter it yourself in the Control UI."
    }

    private static func fillQuestion(_ row: inout HandsJobRow, _ question: HandsQuestion) {
        let asked = [question.question, question.header].compactMap { HandsCardText.guarded($0).map(LensText.clean) }
            .first { !$0.isEmpty }
        row.detail = asked ?? "Your machine asks"
        // Payments are parked: a question that names one (its question, its header or any option) takes no answer at all,
        // not even a "No" (the coordinator's decision, 25 Oct). Its words still show, with the reason, and Cancel stays:
        // he can stop the job rather than wait for the question to expire.
        if HandsPaymentGuard.names(question: question) {
            row.warning = paymentQuestion
            row.buttons = [HandsJobButton(title: "Cancel", action: .cancel)]
            return
        }
        for (index, option) in question.options.enumerated() {
            guard let text = HandsCardText.guarded(option).map(LensText.clean), !text.isEmpty else { continue }
            row.buttons.append(HandsJobButton(title: text, action: .choice(index + 1)))
        }
        if question.isFreeText {
            row.buttons.append(HandsJobButton(title: "Reply", action: .typeAnswer))
        } else if question.other {
            row.buttons.append(HandsJobButton(title: "Other", action: .typeAnswer))
        }
    }

    /// `undo`: this OK's own undo window; `otherHeld`: another job's send or post in its window (one held at a time).
    private static func fillConfirm(_ row: inout HandsJobRow, _ confirm: HandsConfirm, undo: HandsUndoWindow?,
                                    otherHeld: HandsUndoWindow?, now: Date) {
        // The target verbatim after the guard, nothing else (design §1.3): other cleaning could hide who it goes to.
        let target = HandsCardText.guarded(confirm.target)
        var to: String?
        if let target, !target.isEmpty { to = confirm.verb == .allow ? target : "To " + target }
        row.preview = HandsCardText.guarded(confirm.preview) ?? hiddenPreview
        // Everyone it goes to: recipients the target line doesn't name are listed here (the lens sends him here for them).
        let names = confirm.recipients.map(HandsCardText.guarded)
        let refusedName = names.contains { $0 == nil }
        if !refusedName, !HandsLensCopy.targetNamesRecipients(confirm) {
            let shown = names.compactMap { $0 }.filter { !$0.isEmpty }
            if !shown.isEmpty { row.recipients = "To: " + shown.joined(separator: ", ") }
        }
        // The wearer judges what he sees, so Approve only on the whole act: anything the phone cannot show whole gets its
        // reason and no Approve (the lens offers none either), and a payment never does.
        row.warning = confirmWarning(confirm, target: target, to: to, refusedName: refusedName)
        if let undo, undo.until > now {
            let seconds = max(1, Int((undo.until.timeIntervalSince(now)).rounded(.up)))
            row.detail = ([undoWord(undo.verb) + " in \(seconds) s"] + [to].compactMap { $0 }).joined(separator: " \u{00B7} ")
            row.buttons = [HandsJobButton(title: "Cancel", action: .undo)]
            return
        }
        let title = HandsCardText.guarded(confirm.title).map(LensText.clean).flatMap { $0.isEmpty ? nil : $0 }
            ?? verbTitle(confirm.verb)
        row.detail = ([title] + [to].compactMap { $0 }).joined(separator: " ")
        // One held send or post at a time: while another job's waits in its window, this one's Approve would be refused
        // (a second hold would end that window with nothing posted).
        if row.warning == nil, let other = otherHeld, heldForUndo(confirm.verb) { row.warning = waitForOther(other.verb) }
        row.buttons = [HandsJobButton(title: "Decline", action: .decline)]
        if row.preview != hiddenPreview, row.warning == nil {
            let delete = confirm.verb == .delete
            row.buttons.append(HandsJobButton(title: "Approve", action: .approve, destructive: delete,
                                              asks: delete ? deleteQuestion : nil))
        }
    }

    /// Why an OK offers no Approve (nil: it may be approved). In this order: a payment (payments are parked); a target
    /// or recipient with hidden characters; a send, post or delete that names no target (but a yes/no that messages
    /// someone, which names whom in its question: HandsPaymentGuard.messagesSomeone, w2-bridge 264dd21); a field the
    /// phone had to cut (over WIRE's limits); a send or a post with no preview, or an allow that names neither what nor
    /// where.
    static func confirmWarning(_ confirm: HandsConfirm, target: String?, to: String?, refusedName: Bool) -> String? {
        if HandsPaymentGuard.names(confirm) { return paymentOff }
        if target == nil || refusedName { return hiddenTarget(confirm.verb) }
        if to == nil, !HandsPaymentGuard.messagesSomeone(confirm), let missing = missingTarget(confirm.verb) {
            return missing
        }
        if confirm.cut { return cutShort }
        if HandsCardText.guarded(confirm.preview)?.isEmpty == true { return missingPreview(confirm.verb, named: to != nil) }
        return nil
    }

    /// An OK whose words name a payment.
    static let paymentOff = "Payments are off. Decline it."
    /// A question whose words name a payment (in its question, header or any option): no answer is offered.
    static let paymentQuestion = "Payments are off, so this can't be answered."
    /// An OK the phone had to cut to WIRE's limits.
    static let cutShort = "What your machine sent was cut short, so it isn't shown whole. Decline unless you know what it is."

    /// A send or a post that shows nothing of what goes out, or an allow that names neither what nor where; nil when the
    /// rest says enough (an allow with a target, a delete).
    static func missingPreview(_ verb: HandsConfirmVerb, named: Bool) -> String? {
        switch verb {
        case .send: return "Your machine didn't show what it sends. Decline unless you know what it is."
        case .post: return "Your machine didn't show what it posts. Decline unless you know what it is."
        case .allow: return named ? nil : "Your machine didn't say what it allows. Decline unless you know what it is."
        case .delete: return nil
        }
    }

    /// Design §1.3's second step for a delete, on the phone: its Approve asks this first, with a destructive Delete.
    static let deleteQuestion = "Delete for good?"
    static let deleteButton = "Delete"

    /// The approvals held for an undo window before they go (design §1.3, §5.7): sends and posts.
    static func heldForUndo(_ verb: HandsConfirmVerb) -> Bool { verb == .send || verb == .post }

    /// Why a send or post offers no Approve while another job's waits in its undo window.
    static func waitForOther(_ verb: HandsConfirmVerb) -> String {
        "Wait until the other \(verb == .post ? "post" : "send") goes or is cancelled, then approve this one."
    }

    /// An OK whose target the guard refuses: never approvable here, like a refused preview.
    static func hiddenTarget(_ verb: HandsConfirmVerb) -> String {
        switch verb {
        case .send: return "The recipient has hidden characters, so it isn't shown. Decline unless you know who it is."
        case .post: return "Where it posts has hidden characters, so it isn't shown. Decline unless you know where it goes."
        case .delete: return "What it deletes has hidden characters, so it isn't shown. Decline unless you know what it is."
        case .allow: return "What it allows has hidden characters, so it isn't shown. Decline unless you know what it is."
        }
    }

    /// A send, a post or a delete that names no target: never approvable here, unless it is a yes/no that messages
    /// someone, which names whom in its question (confirmWarning). nil for an allow, which may name none (its preview is
    /// the command or the request).
    static func missingTarget(_ verb: HandsConfirmVerb) -> String? {
        switch verb {
        case .send: return "Your machine didn't say who it goes to. Decline unless you know who it is."
        case .post: return "Your machine didn't say where it posts. Decline unless you know where it goes."
        case .delete: return "Your machine didn't say what it deletes. Decline unless you know what it is."
        case .allow: return nil
        }
    }

    static func verbTitle(_ verb: HandsConfirmVerb) -> String {
        switch verb {
        case .send: return "Send?"
        case .post: return "Post publicly?"
        case .delete: return "Delete?"
        case .allow: return "Allow this?"
        }
    }

    static func undoWord(_ verb: HandsConfirmVerb) -> String {
        switch verb {
        case .send: return "Sending"
        case .post: return "Posting"
        case .delete: return "Deleting"
        case .allow: return "Allowing"
        }
    }

    /// A job that asks him while the machine is stopped: why the row offers no decision.
    static let stoppedNote = "Machine stopped"

    private static func runningDetail(_ job: HandsJob, _ s: HandsPhoneState, now: Date, clock: HandsLensClock) -> String {
        // His cancel is on its way: the job takes nothing more, as once the lane answers "cancelling".
        if s.cancelling.contains(job.jobId) { return "Cancelling\u{2026}" }
        let offline = s.machine?.state == .offline
        switch job.state {
        case .queued:
            if job.waitingForSlot { return "Waiting for a free slot" }
            return offline ? "Queued \u{00B7} machine offline" : "Starting"
        case .stalled:
            return "Paused \u{00B7} machine offline" + (s.machine?.lastSeen.map { " since " + clock.text($0) } ?? "")
        case .cancelling: return "Cancelling\u{2026}"
        case .stopping: return "Stopping\u{2026}"
        case .needsYou:
            if job.needsDecision, s.halted { return stoppedNote }   // it still asks, but nothing is taken while stopped
            return job.pending?.kind == .confirm ? "Decision sent" : "Answer sent"
        case .running, .done, .failed, .cancelled, .stopped:
            if job.waitingForSlot { return "Waiting for a free slot" }
            let step = job.lastStep.flatMap(HandsCardText.guarded).map(LensText.clean).flatMap { $0.isEmpty ? nil : $0 }
            return [step ?? "Starting", elapsed(job, now: now)].joined(separator: " \u{00B7} ")
        }
    }

    /// "40 s", "2 min": the job's running time, as the phone's Now list says it.
    static func elapsed(_ job: HandsJob, now: Date) -> String {
        let seconds = Int(max(0, now.timeIntervalSince(job.startedAt ?? job.createdAt)))
        return seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min"
    }

    private static func doneDetail(_ job: HandsJob, now: Date, clock: HandsLensClock) -> String {
        let when = job.result?.checkedAt ?? job.closedAt ?? job.createdAt
        var parts: [String] = []
        if let result = job.result {
            parts += [result.hero, result.label].compactMap { HandsCardText.guarded($0).map(LensText.clean) }
                .filter { !$0.isEmpty }
        }
        if parts.isEmpty { parts = ["Done"] }
        parts.append(time(when, now: now, clock: clock))
        switch job.result?.confidence {
        case .estimate?: parts.append("estimate")
        case .unsure?: parts.append("unconfirmed")
        case .checked?, nil: break
        }
        return parts.joined(separator: " \u{00B7} ")
    }

    /// "09:14" today; "Sun 09:10" on an earlier day.
    static func time(_ date: Date, now: Date, clock: HandsLensClock) -> String {
        guard !isSameDay(date, now, clock) else { return clock.text(date) }
        let formatter = DateFormatter()
        formatter.locale = clock.locale
        formatter.timeZone = clock.timeZone
        formatter.dateFormat = "EEE"
        return formatter.string(from: date) + " " + clock.text(date)
    }

    static func isSameDay(_ a: Date, _ b: Date, _ clock: HandsLensClock) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = clock.timeZone
        return calendar.isDate(a, inSameDayAs: b)
    }

    // MARK: A job's detail (design §1.8)

    static let youSaidTitle = "You said"
    static let askedTitle = "Aster asked the machine"
    static let stepsTitle = "Steps"
    static let resultTitle = "Result"
    static let sourcesTitle = "Sources"
    static let runAgainTitle = "Run again"
    static let removeTitle = "Remove from phone"
    static let removeQuestion = "Remove this job from the phone?"
    /// A detail whose job left the phone (removed, or past the store's 30 days).
    static let goneFromPhone = "This job is no longer on this phone."
    /// The reply sheet (a free-text question, or Other).
    static let answerPlaceholder = "Your answer"
    static let answerSend = "Send"
    /// At most this many lines in a job's step log (design §1.8).
    static let detailLines = 50

    /// `canStartJobs`: a new job may start now (the switch on, the lane there, a machine paired, not stopped), so Run again
    /// is offered. `switchOn` false, or a server without the lane: the row keeps no button (read-only, design §5.11).
    static func detail(_ job: HandsJob, _ s: HandsPhoneState, now: Date, clock: HandsLensClock, canStartJobs: Bool,
                       switchOn: Bool = true) -> HandsJobDetail {
        var r = row(job, s, now: now, clock: clock)
        if switchOn && !s.laneMissing {
            r.buttons.removeAll { $0.action == .open || $0.action == .tryAgain }
        } else {
            r.buttons = []
        }
        return HandsJobDetail(title: title(job), row: r, youSaid: job.heard.compactMap(spoken),
                              asked: [job.request ?? "", job.understood].compactMap(spoken),
                              steps: story(job, now: now, clock: clock),
                              result: job.result.map { detailResult($0, job: job, now: now, clock: clock) },
                              errorText: job.state == .failed ? job.error.flatMap { line($0.text) } : nil,
                              runAgain: canStartJobs && canRunAgain(job) ? runAgainTitle : nil,
                              remove: job.isOpen ? nil : removeTitle)
    }

    /// Run again (and Try again): a closed job with words to send again (its request, else its label, as long as a create
    /// takes), never after an approved send, post or delete (it may already have happened, PLAN §11.4).
    static func canRunAgain(_ job: HandsJob) -> Bool {
        !job.isOpen && !job.approvedAct
            && HandsText.length(HandsText.clean(job.request ?? job.label)) >= HandsLimits.Create.requestMin
    }

    /// A job notice in the step log (WIRE §8): the secret's name only, never a value; nil for a notice it doesn't know.
    static func noticeLine(_ notice: HandsJobNotice) -> String? {
        switch notice.code {
        case HandsNotice.secretRequested:
            let name = notice.header.flatMap(HandsCardText.guarded).map(LensText.clean) ?? ""
            return name.isEmpty ? "Asked for a secret" : "Asked for a secret (\(name))"
        case HandsNotice.paymentDenied: return "Tried to pay for something. Refused: payments are off."
        case HandsNotice.standingGrantDenied: return "Asked to always allow something. Refused: it asks each time."
        default: return nil
        }
    }

    /// His words, or text kept whole (a summary): the card guard only; nil when refused or empty.
    private static func spoken(_ text: String) -> String? {
        guard let clean = HandsCardText.guarded(text), !clean.isEmpty else { return nil }
        return clean
    }

    /// One line of machine text: the card guard and the lens clean-up, as the rows have; nil when refused or empty.
    private static func line(_ text: String) -> String? {
        guard let clean = HandsCardText.guarded(text).map(LensText.clean), !clean.isEmpty else { return nil }
        return clean
    }

    /// The steps, the log lines and the notices in time order (steps first, then log lines, then notices at the same
    /// time), the newest 50.
    private static func story(_ job: HandsJob, now: Date, clock: HandsLensClock) -> [HandsDetailLine] {
        var lines: [(at: Date, order: Int, text: String)] = []
        for step in job.steps { if let text = line(step.text) { lines.append((step.at, lines.count, text)) } }
        for log in job.logs { if let text = line(log.text) { lines.append((log.at, lines.count, text)) } }
        for notice in job.notices { if let text = noticeLine(notice) { lines.append((notice.at, lines.count, text)) } }
        return lines.sorted { ($0.at, $0.order) < ($1.at, $1.order) }.suffix(detailLines)
            .map { HandsDetailLine(time: time($0.at, now: now, clock: clock), text: $0.text) }
    }

    private static func detailResult(_ result: HandsResult, job: HandsJob, now: Date, clock: HandsLensClock) -> HandsDetailResult {
        let rows = result.rows.compactMap { row -> HandsResultRow? in
            guard let label = line(row.label), let value = line(row.value) else { return nil }
            return HandsResultRow(label: label, value: value)
        }
        let sources = result.sources.compactMap { source -> HandsDetailLink? in
            guard source.url.scheme?.lowercased() == "https", let host = source.url.host, !host.isEmpty else { return nil }
            // The site it opens beside the machine's name for it: an untrusted result can't label any page "Google Flights".
            let domain = LensText.registrableDomain(host)
            let site = domain.isEmpty ? host.lowercased() : domain
            let name = line(source.name) ?? ""
            let title = name.isEmpty || name.lowercased() == site ? site : name + " \u{00B7} " + site
            return HandsDetailLink(title: title, url: source.url)
        }
        var checked = "Checked " + time(result.checkedAt ?? job.closedAt ?? job.createdAt, now: now, clock: clock)
        switch result.confidence {
        case .estimate: checked += " \u{00B7} estimate"
        case .unsure: checked += " \u{00B7} unconfirmed"
        case .checked: break
        }
        return HandsDetailResult(hero: line(result.hero), label: line(result.label), rows: rows,
                                 summary: spoken(result.summary), checked: checked, sources: sources)
    }

    // MARK: Home

    /// The Home row: nil until a machine was paired or any job is on the phone.
    static func homeRow(_ s: HandsPhoneState) -> HandsHomeRow? {
        guard s.everPaired || !s.jobs.isEmpty else { return nil }
        return HandsHomeRow(title: jobsTitle, livesIn: livesIn(s))
    }

    /// "2 running · 1 needs you", "All done", "Machine offline", "Machine stopped".
    static func livesIn(_ s: HandsPhoneState) -> String {
        if s.laneMissing { return "Not on the server yet" }
        if s.halted { return "Machine stopped" }
        let open = s.jobs.filter(\.isOpen)
        let needs = open.filter { needsDecision($0, s) }.count
        let running = open.count - needs
        var parts: [String] = []
        if running > 0 { parts.append("\(running) running") }
        if needs > 0 { parts.append(needs == 1 ? "1 needs you" : "\(needs) need you") }
        if s.machine?.state == .offline { parts.append(parts.isEmpty ? "Machine offline" : "machine offline") }
        return parts.isEmpty ? "All done" : parts.joined(separator: " \u{00B7} ")
    }

    // MARK: Settings › Personal › Aster's machine

    /// The screen's title, its Settings › Personal row and its switch.
    static let machineTitle = "Aster's machine"
    static let offNote = "Off: Aster sends no jobs to your machine. Jobs already there are left alone."
    static let laneNote = "Aster's server needs its next update before a machine can be paired."

    static func settingsRows(_ i: HandsSettingsInput, clock: HandsLensClock) -> [HandsSettingsRow] {
        var rows: [HandsSettingsRow] = [.toggle(.machine, title: machineTitle, on: i.switchOn)]
        guard i.switchOn else { return rows + [.note(offNote)] }
        guard !i.laneMissing else { return rows + [.status(title: "Status", lines: ["Not on the server yet"]), .note(laneNote)] }
        guard let m = i.machine, m.state != .never else {
            return rows + [.status(title: "Status", lines: ["No machine paired"]),
                           .action(.pair, title: "Pair a machine", destructive: false)]
        }
        rows.append(.status(title: "Status", lines: [stateLine(m, halted: i.halted, clock: clock), versionLine(m),
                                                     updateLine(m, clock: clock)].compactMap { $0 }))
        if i.halted { rows.append(.action(.resume, title: resumeMachine, destructive: false)) }
        return rows + [
            .action(.pair, title: "Pair a new machine", destructive: false),
            .toggle(.speakResults, title: "Say results out loud", on: i.speakResults),
            .toggle(.autoLive, title: "Check live prices on the machine", on: i.autoLive),
            .toggle(.phoneNotices, title: "Notify me on the phone", on: i.phoneNotices),
            .action(.forget, title: "Forget this machine", destructive: true),
        ]
    }

    /// "online · last seen 09:12", "offline · …", "on · OpenClaw not responding · …", "stopped · …".
    static func stateLine(_ m: HandsMachine, halted: Bool, clock: HandsLensClock) -> String {
        let seen = m.lastSeen.map { " \u{00B7} last seen " + clock.text($0) } ?? ""
        if halted { return "stopped" + seen }
        switch m.state {
        case .online:
            switch m.gateway {
            case .down: return "on \u{00B7} OpenClaw not responding" + seen
            case .incompatible: return "on \u{00B7} OpenClaw not compatible" + seen
            case .up, .unknown: return "online" + seen
            }
        case .offline: return "offline" + seen
        case .never: return "No machine paired"
        }
    }

    /// "bridge 1.0.0 · OpenClaw 2026.10.6" (the bridge's own report, guarded).
    static func versionLine(_ m: HandsMachine) -> String? {
        var parts: [String] = []
        if let v = m.version.flatMap(HandsCardText.guarded), !v.isEmpty { parts.append("bridge " + v) }
        if let v = m.runtimeVersion.flatMap(HandsCardText.guarded), !v.isEmpty {
            parts.append(runtimeName(m.runtime) + " " + v)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }

    /// The nightly update's last outcome (design §6.6, crit B18): "update ok · 04:02".
    static func updateLine(_ m: HandsMachine, clock: HandsLensClock) -> String? {
        guard let update = m.update else { return nil }
        let words: String
        switch update {
        case .ok: words = "update ok"
        case .rolledBack: words = "update rolled back"
        case .rolledBackBridge: words = "update rolled back after the bridge check"
        case .failed: words = "update failed"
        }
        return words + (m.updateAt.map { " \u{00B7} " + clock.text($0) } ?? "")
    }

    static func runtimeName(_ runtime: String?) -> String {
        guard let runtime, let clean = HandsCardText.guarded(runtime), !clean.isEmpty else { return "runtime" }
        return clean.lowercased() == "openclaw" ? "OpenClaw" : clean
    }

    // MARK: Pairing (design §1.8, CB12: on the phone)

    static let pairTitle = "Pair a machine"
    static let pairCodePrompt = "Type the 6-digit code your machine shows."
    static let pairNext = "Next"
    static let pairChecking = "Checking the code\u{2026}"
    static let pairApproving = "Pairing\u{2026}"
    /// The phone's own failure codes beside the server's (WIRE §7): the server has no lane yet (WIRE §1), and this phone's
    /// own pairing with Aster ended (a repair code).
    static let laneMissingCode = "lane_missing"
    static let repairCode = "repair"

    /// What the pairing sheet (and Forget this machine) says when a step fails.
    static func pairingFailure(_ code: String) -> String {
        switch code {
        case "pairing_not_found": return "That code didn't match a machine. Check the code your machine shows and type it again."
        case "pairing_expired": return "That code has expired. Start pairing again on your machine for a new one."
        case "pair_rate_limited": return "Too many tries. Wait a few minutes, then try again."
        case laneMissingCode: return laneNote
        case repairCode:
            return "This phone needs pairing with Aster again (Settings \u{203A} Glasses & pairing). Then pair the machine."
        case "invalid_input": return pairCodePrompt
        default: return "Couldn't reach Aster. Check this phone's connection, then try again."
        }
    }

    static let forgetTitle = "Forget this machine?"
    static let forgetButton = "Forget this machine"

    /// The forget question's words: the machine's name after the guard, else "your machine".
    static func forgetMessage(_ machine: HandsMachine?) -> String {
        let name = machine?.name.flatMap(HandsCardText.guarded).map(LensText.clean) ?? ""
        let who = name.isEmpty ? "your machine" : "\u{201C}\(name)\u{201D}"
        return "Aster stops sending jobs to \(who), and its open jobs stop. To use it again, pair it again."
    }

    /// The typed code: spaces and dashes ignored, exactly 6 ASCII digits; nil otherwise.
    static func pairCode(_ typed: String) -> String? {
        let code = typed.filter { $0 != " " && $0 != "-" }
        guard code.count == HandsLimits.Pairing.codeDigits, code.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return code
    }

    static func pairing(_ claim: HandsPairClaimReply) -> HandsPairingScreen {
        let name = HandsCardText.guarded(claim.name).map(LensText.clean).flatMap { $0.isEmpty ? nil : $0 } ?? "Your machine"
        let version = HandsCardText.guarded(claim.version).map(LensText.clean) ?? ""
        let machineLine = [runtimeName(claim.runtime), version.isEmpty ? nil : "bridge " + version].compactMap { $0 }
            .joined(separator: " \u{00B7} ")
        let words = claim.words.split(whereSeparator: \.isWhitespace).map(String.init)
        var warning: String?
        if let replaces = claim.replaces {
            let old = HandsCardText.guarded(replaces).map(LensText.clean) ?? ""
            warning = old.isEmpty ? "This replaces your current machine" : "This replaces \u{201C}\(old)\u{201D}"
        }
        return HandsPairingScreen(name: name, machineLine: machineLine, words: words, wordsLine: words.joined(separator: " "),
                                  check: "Check that your machine shows the same four words, then approve.",
                                  replaceWarning: warning, approve: "Approve", cancel: "Cancel")
    }

    // MARK: Notifications (design §5.9, crit S17)

    static let notificationPrefix = "hands."
    static let jobsURLPrefix = "asterpocket://jobs/"

    /// Generic by construction: only the job id goes in. Needs you is time-sensitive with the default sound, as the camera
    /// notice is; done and failed are passive and silent.
    static func notification(_ kind: HandsNotificationKind, jobId: String) -> HandsNotificationContent {
        let id = String(jobId.filter { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "_" || $0 == "-" }.prefix(40))
        let words: (String, String)
        switch kind {
        case .needsYou: words = ("A machine job needs you", "Open Aster to answer it.")
        case .done: words = ("Machine job done", "Open Aster to see it.")
        case .failed: words = ("A machine job couldn't finish", "Open Aster for details.")
        }
        return HandsNotificationContent(id: notificationPrefix + id + "." + kind.rawValue, title: words.0, body: words.1,
                                        url: jobsURLPrefix + id, level: kind == .needsYou ? .timeSensitive : .passive,
                                        sound: kind == .needsYou ? .standard : .silent)
    }

    /// The job a `asterpocket://jobs/<jobId>` URL opens (a notification tap); nil for any other URL or a malformed id.
    static func jobId(fromURL url: URL) -> String? {
        guard url.scheme?.lowercased() == "asterpocket", url.host?.lowercased() == "jobs" else { return nil }
        let id = String(url.path.dropFirst())
        guard url.path.hasPrefix("/"), id.count == 18, id.hasPrefix("j_"),
              id.dropFirst(2).allSatisfy({ $0.isASCII && $0.isHexDigit && !$0.isUppercase }) else { return nil }
        return id
    }
}
