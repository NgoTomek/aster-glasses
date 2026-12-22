// Cloud bridge (docs/cloud-bridge/WIRE.md, hands wire contract v1; wave-2 build plan step P1): the phone's side of
// the wire to aster-api's hands lane and, through it, the bridge on Aster's machine (OpenClaw on the cloud VM).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
// - The device routes' replies (WIRE §4, §6) and the up events the bridge posts (WIRE §8) as types.
// - HandsWire decodes them tolerantly: unknown event types and unknown keys are ignored, every limit is checked again
//   (cut at a word, a long hero moves into the summary, extra rows and non-https sources go; a confirm cut this way is
//   marked `cut`, so it is never approvable) and no URL, domain (any country's) or email address reaches a lens field.
//   It encodes the device request bodies with exactly WIRE.md's keys, null when unset.
// - HandsLimits and HandsKindLimits mirror WIRE §3; HandsWireTests checks them against the shared fixture.
// Nothing here is deployed, and nothing has run against aster-api, the VM, the phone or the glasses.

import Foundation

// MARK: - Limits (WIRE §3)

/// Every number the phone uses from WIRE §3 `limits`. HandsWireTests checks each against
/// Fixtures/hands-wire-v1.json, which tools/test_hands_wire_fixture.py checks against WIRE.md.
enum HandsLimits {
    enum Create {
        static let requestMin = 8
        static let request = 1200
        static let label = 20
        static let understood = 40
        static let heard = 2
        static let heardLine = 300
        static let timezone = 64
        static let city = 60
    }
    static let decideText = 300
    static let steerText = 300
    static let sessionLabel = 120
    enum Progress {
        static let step = 40
        static let found = 3
        static let foundLine = 40
        static let minIntervalSec = 3
    }
    enum Question {
        static let header = 12
        static let question = 160
        static let optionsMin = 0
        static let optionsMax = 4
        static let option = 40
    }
    enum Confirm {
        static let title = 24
        static let target = 60
        static let recipients = 5
        static let recipient = 60
        static let preview = 280
        static let decideWithinSec = 120
        static let expiryMarginSec = 5
    }
    enum Result {
        static let hero = 14
        static let label = 40
        static let rows = 3
        static let rowLabel = 16
        static let rowValue = 10
        static let summary = 300
        static let sources = 5
        static let sourceName = 40
        static let sourceUrl = 300
    }
    static let failedText = 120
    static let noticeHeader = 40
    enum Log {
        static let text = 200
        static let perJob = 50
    }
    enum Jobs {
        static let maxOpen = 5
        static let maxRunning = 3
        static let upEventsPerJob = 600
    }
    enum Clocks {
        static let stalledAfterSec = 90
        static let onlineWithinSec = 60
    }
    enum Poll {
        static let deviceWaitMaxSec = 20
        static let pageMax = 100
        static let busyRetryAfterMs = 1000
    }
    enum Pairing {
        static let codeDigits = 6
        static let words = 4
    }
    /// The phone's own caps per job: the step log (design §1.8, at most 50 lines) and notices.
    static let stepLog = 50
    static let notices = 50
    /// Bridge-reported names and versions (WIRE §3 `bridge`).
    static let machineName = 40
    static let machineVersion = 20
    static let runtimeVersion = 40
}

enum HandsWhenOffline: String, Sendable {
    case refuse
    case queue
}

/// A job kind's deadlines in running seconds (WIRE §3 `kinds`, §11; design §4.4). The clocks pause while he is asked.
struct HandsKindLimits: Equatable, Sendable {
    let softSec: Int?
    let wrapSec: Int
    let hardSec: Int
    let extendedWrapSec: Int
    let extendedHardSec: Int
    let whenOffline: HandsWhenOffline
    let queuedMaxSec: Int?

    static func of(_ kind: HandsJobKind) -> HandsKindLimits {
        switch kind {
        case .prices, .lookup:
            return HandsKindLimits(softSec: 20, wrapSec: 45, hardSec: 60, extendedWrapSec: 165, extendedHardSec: 180,
                                   whenOffline: .refuse, queuedMaxSec: nil)
        case .errand:
            return HandsKindLimits(softSec: nil, wrapSec: 570, hardSec: 600, extendedWrapSec: 870, extendedHardSec: 900,
                                   whenOffline: .queue, queuedMaxSec: 21_600)
        case .other:
            return HandsKindLimits(softSec: nil, wrapSec: 270, hardSec: 300, extendedWrapSec: 450, extendedHardSec: 480,
                                   whenOffline: .queue, queuedMaxSec: 21_600)
        }
    }

    /// The deadlines a new job of this kind starts with.
    var limits: HandsJobLimits { HandsJobLimits(softSec: softSec, wrapSec: wrapSec, hardSec: hardSec, extended: false) }
    /// The deadlines after "keep looking" (once).
    var extendedLimits: HandsJobLimits {
        HandsJobLimits(softSec: softSec, wrapSec: extendedWrapSec, hardSec: extendedHardSec, extended: true)
    }
}

// MARK: - Jobs (WIRE §6, §10)

enum HandsJobKind: String, CaseIterable, Sendable {
    case prices
    case lookup
    case errand
    case other
}

enum HandsJobState: String, CaseIterable, Sendable {
    case queued
    case running
    case needsYou = "needs_you"
    case stalled
    case cancelling
    case stopping
    case done
    case failed
    case cancelled
    case stopped

    var isOpen: Bool {
        switch self {
        case .queued, .running, .needsYou, .stalled, .cancelling, .stopping: return true
        case .done, .failed, .cancelled, .stopped: return false
        }
    }

    /// States that take progress and notices. A cancelling or stopping job takes only resolved, log, result, failed and
    /// cancelled (WIRE §8 rules).
    var takesProgress: Bool { self == .queued || self == .running || self == .needsYou || self == .stalled }
}

struct HandsJobLimits: Equatable, Sendable {
    var softSec: Int?
    var wrapSec: Int
    var hardSec: Int
    var extended: Bool
}

/// The `failed` body, and a JobView's `error`. The code is kept as sent, so a code from a newer server still shows.
struct HandsJobError: Equatable, Sendable {
    var code: String
    var text: String

    /// The bridge's code for a session that vanished (crit S15 reads it).
    static let lostCode = "lost"
    /// Phone-only, never sent: an open job that a full snapshot no longer lists (swept or lost on the server).
    static let goneCode = "gone"
}

struct HandsLogLine: Equatable, Sendable {
    var at: Date
    var text: String
}

struct HandsJobNotice: Equatable, Sendable {
    var at: Date
    var code: String
    var header: String?
}

/// How the last item of a job was resolved (WIRE §8 `resolved`), for the notes and the Jobs detail.
struct HandsResolution: Equatable, Sendable {
    var ref: String
    var kind: HandsPendingKind
    var outcome: HandsOutcome
    var by: HandsResolvedBy
    /// The confirm's verb when the phone still held the item.
    var verb: HandsConfirmVerb?
    var at: Date
}

/// A machine job as the phone knows it: the server's JobView, the phone's own copy of what it sent, and what the up
/// stream added (step log, log, notices, decisions).
struct HandsJob: Equatable, Sendable {
    // The server's view (WIRE §6 JobView).
    var jobId: String
    var no: Int
    var state: HandsJobState
    var kind: HandsJobKind
    var label: String
    var understood: String
    var createdAt: Date
    var startedAt: Date?
    var closedAt: Date?
    var lastStep: String?
    var found: [String]
    var pending: HandsPending?
    var result: HandsResult?
    var error: HandsJobError?
    var limits: HandsJobLimits
    // The phone's own copy: JobView leaves request and heard out, because the phone keeps them.
    var clientJobId: String?
    var request: String?
    var heard: [String]
    // Built from the up stream on the phone.
    /// Each new step with its time, at most 50 (oldest dropped).
    var steps: [HandsLogLine]
    /// `log` events (the Jobs detail only, never the lens), at most 50.
    var logs: [HandsLogLine]
    var notices: [HandsJobNotice]
    /// The machine's run slots are full ("Waiting for a free slot").
    var waitingForSlot: Bool
    var runtime: String?
    var lastResolution: HandsResolution?
    /// A send, post or delete was approved during this job (by him or elsewhere). Sticky.
    var approvedAct: Bool
    /// The up seq that opened the pending item: the needs-you queue is oldest first.
    var pendingOrder: Int?
    /// When this phone added the job, and when it last moved it ahead of the server (decide, cancel, stop).
    var addedAt: Date?
    var localChangeAt: Date?

    init(jobId: String, no: Int, state: HandsJobState, kind: HandsJobKind, label: String, understood: String,
         createdAt: Date, startedAt: Date? = nil, closedAt: Date? = nil, lastStep: String? = nil, found: [String] = [],
         pending: HandsPending? = nil, result: HandsResult? = nil, error: HandsJobError? = nil,
         limits: HandsJobLimits) {
        self.jobId = jobId
        self.no = no
        self.state = state
        self.kind = kind
        self.label = label
        self.understood = understood
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.closedAt = closedAt
        self.lastStep = lastStep
        self.found = found
        self.pending = pending
        self.result = result
        self.error = error
        self.limits = limits
        self.clientJobId = nil
        self.request = nil
        self.heard = []
        self.steps = []
        self.logs = []
        self.notices = []
        self.waitingForSlot = false
        self.runtime = nil
        self.lastResolution = nil
        self.approvedAct = false
        self.pendingOrder = nil
        self.addedAt = nil
        self.localChangeAt = nil
    }

    var isOpen: Bool { state.isOpen }
    /// The pending item still waits for a decision.
    var hasOpenItem: Bool { pending?.decided == false }
    /// In the needs-you queue: one decision card at a time, oldest item first.
    var needsDecision: Bool { state == .needsYou && hasOpenItem }
    /// Crit S15 (PLAN §11.4): lost after an approved send, post or delete. Shown as "Interrupted · check first".
    var interrupted: Bool { state == .failed && error?.code == HandsJobError.lostCode && approvedAct }
    /// Try again is for failures only, and never after an approved act: it may already have happened (PLAN §11.4).
    var canRetry: Bool { state == .failed && !approvedAct }
}

// MARK: - Up event bodies (WIRE §8)

enum HandsSlot: String, Sendable {
    case running
    case waiting
}

struct HandsStarted: Equatable, Sendable {
    var runtime: String
    var sessionLabel: String
}

struct HandsProgress: Equatable, Sendable {
    /// nil when no letter was left after cleaning; the job keeps its last step.
    var step: String?
    /// The newest 3 distinct lines, newest last.
    var found: [String]
    var slot: HandsSlot
}

struct HandsQuestion: Equatable, Sendable {
    var ref: String
    var header: String
    var question: String
    /// At most 4, in the bridge's order: choice n is options[n - 1]. An option cut to "" keeps its place.
    var options: [String]
    var multi: Bool
    /// A free-text answer is allowed. Always true with 0 or 1 options.
    var other: Bool
    var expiresAt: Date?

    /// B12: a question with 0 or 1 options is answered by voice or on the phone, never as a lens choice card.
    var isFreeText: Bool { options.count <= 1 }
    /// The options a lens choice card may offer, or nil for a free-text question.
    var choiceOptions: [String]? { isFreeText ? nil : options }
}

enum HandsConfirmVerb: String, CaseIterable, Sendable {
    case send
    case post
    case delete
    case allow

    /// An act as him: sending from his accounts, posting publicly, deleting his things. `allow` is a plain command or
    /// plugin approval.
    var actsAsHim: Bool { self != .allow }
}

enum HandsRisk: String, Sendable {
    case external
    case `public`
    case destructive
    case other
}

struct HandsConfirm: Equatable, Sendable {
    var ref: String
    var verb: HandsConfirmVerb
    var title: String
    /// Who or where, with a short disambiguator after " · " when known ("Sam Patel · gmail.com"); not URL-stripped.
    var target: String
    var recipients: [String]
    /// What would be sent or done, verbatim, newlines kept.
    var preview: String
    var risk: HandsRisk
    /// ask_user, exec, plugin or system-agent, kept as sent.
    var source: String
    var expiresAt: Date?
    /// The phone had to cut it to WIRE's limits (a target over 60, a preview over 280, a sixth recipient or one over
    /// 60): what it shows is not the whole act, so neither the lens nor the phone offers Approve on it.
    var cut = false
}

enum HandsOutcome: String, Sendable {
    case answered
    case approved
    case denied
    case cancelled
    case expired
    case rejected
}

enum HandsResolvedBy: String, Sendable {
    case aster
    case elsewhere
    case timeout
}

struct HandsResolved: Equatable, Sendable {
    var ref: String
    var outcome: HandsOutcome
    var by: HandsResolvedBy
}

enum HandsConfidence: String, Sendable {
    case checked
    case estimate
    case unsure
}

struct HandsResultRow: Equatable, Sendable {
    var label: String
    var value: String
}

struct HandsSource: Equatable, Sendable {
    var name: String
    var url: URL
}

struct HandsResult: Equatable, Sendable {
    /// At most 14, never cut ("" when it moved into the summary).
    var hero: String
    var label: String
    var rows: [HandsResultRow]
    /// At most 300; stays on the phone (it is not a lens field).
    var summary: String
    /// https only, at most 5.
    var sources: [HandsSource]
    var checkedAt: Date?
    var confidence: HandsConfidence
    var isPrivate: Bool
    /// The deadline in seconds when the bridge ended the run on its clock; the result is then an estimate.
    var stoppedAt: Int?
}

enum HandsCancelledBy: String, Sendable {
    case aster
    case stopAll = "stop_all"
    case elsewhere
}

struct HandsCancelled: Equatable, Sendable {
    var by: HandsCancelledBy
}

struct HandsNotice: Equatable, Sendable {
    var code: String
    /// The secret's name, for secret_requested only.
    var header: String?
    /// Counts, for halted only.
    var aborted: Int?
    var cronPaused: Int?

    static let secretRequested = "secret_requested"
    static let paymentDenied = "payment_denied"
    static let standingGrantDenied = "standing_grant_denied"
    static let halted = "halted"
    static let resumed = "resumed"
}

struct HandsLog: Equatable, Sendable {
    var text: String
}

enum HandsUpPayload: Equatable, Sendable {
    case started(HandsStarted)
    case progress(HandsProgress)
    case question(HandsQuestion)
    case confirm(HandsConfirm)
    case resolved(HandsResolved)
    case result(HandsResult)
    case failed(HandsJobError)
    case cancelled(HandsCancelled)
    case notice(HandsNotice)
    case log(HandsLog)
    /// A type from a newer bridge: skipped, while its seq still counts (WIRE §1, §8).
    case unknown(String)
    /// A known type that broke the contract (a missing key, a value outside its set): skipped, seq counted.
    case malformed(String)
}

/// An up event as the phone receives it (WIRE §8 `UpEvent`). `jobId` is nil only for the workspace notices.
struct HandsUpEvent: Equatable, Sendable {
    var seq: Int
    var jobId: String?
    var at: Date
    var bridgeAt: Date?
    var payload: HandsUpPayload
}

// MARK: - The pending item (JobView `pending`)

enum HandsPendingKind: String, Sendable {
    case question
    case confirm
}

struct HandsPending: Equatable, Sendable {
    enum Item: Equatable, Sendable {
        case question(HandsQuestion)
        case confirm(HandsConfirm)
    }

    var item: Item
    /// Decided on the phone; the job runs on until the bridge's `resolved` (WIRE §4 Decide).
    var decided: Bool

    var ref: String {
        switch item {
        case .question(let question): return question.ref
        case .confirm(let confirm): return confirm.ref
        }
    }

    var kind: HandsPendingKind {
        switch item {
        case .question: return .question
        case .confirm: return .confirm
        }
    }

    var expiresAt: Date? {
        switch item {
        case .question(let question): return question.expiresAt
        case .confirm(let confirm): return confirm.expiresAt
        }
    }

    var question: HandsQuestion? {
        if case .question(let question) = item { return question }
        return nil
    }

    var confirm: HandsConfirm? {
        if case .confirm(let confirm) = item { return confirm }
        return nil
    }
}

// MARK: - The machine (WIRE §6 Machine)

enum HandsMachineState: String, Sendable {
    case online
    case offline
    case never
}

enum HandsGateway: String, Sendable {
    case up
    case down
    case incompatible
    case unknown
}

enum HandsUpdateStatus: String, Sendable {
    case ok
    case rolledBack = "rolled_back"
    case rolledBackBridge = "rolled_back_bridge"
    case failed
}

struct HandsMachine: Equatable, Sendable {
    var state: HandsMachineState
    var bridgeId: String?
    var name: String?
    var runtime: String?
    var version: String?
    var runtimeVersion: String?
    var gateway: HandsGateway
    var admin: Bool?
    var update: HandsUpdateStatus?
    var updateAt: Date?
    var lastSeen: Date?

    /// No paired bridge: every key null except gateway unknown.
    static let never = HandsMachine(state: .never, bridgeId: nil, name: nil, runtime: nil, version: nil,
                                    runtimeVersion: nil, gateway: .unknown, admin: nil, update: nil, updateAt: nil,
                                    lastSeen: nil)
}

// MARK: - Device route replies (WIRE §4)

struct HandsStatusReply: Equatable, Sendable {
    var lane: Int
    var halted: Bool
    var open: Int
    var upSeq: Int
    var machine: HandsMachine
    var maxOpen: Int
    var maxRunning: Int
}

struct HandsCreateReply: Equatable, Sendable {
    var job: HandsJob
    var machine: HandsMachine
}

struct HandsJobsReply: Equatable, Sendable {
    /// Oldest first.
    var jobs: [HandsJob]
    var upSeq: Int
    /// Jobs the server listed that the phone could not read: never treated as gone.
    var skippedJobIds: [String]
}

struct HandsEventsPage: Equatable, Sendable {
    var events: [HandsUpEvent]
    var next: Int
    var resync: Bool
    var halted: Bool
    var machine: HandsMachine?
    var retryAfterMs: Int?
}

struct HandsSteerReply: Equatable, Sendable {
    var hardSec: Int
}

struct HandsCancelReply: Equatable, Sendable {
    /// cancelling, cancelled (a queued job) or stopping.
    var state: HandsJobState
}

struct HandsStopAllReply: Equatable, Sendable {
    var jobs: Int
    var halted: Bool
}

struct HandsResumeReply: Equatable, Sendable {
    var halted: Bool
}

struct HandsPairClaimReply: Equatable, Sendable {
    var name: String
    var runtime: String
    var version: String
    var words: String
    var replaces: String?
    var expiresIn: Int
}

struct HandsPairApproveReply: Equatable, Sendable {
    var bridgeId: String?
    var name: String?
    var declined: Bool
}

struct HandsBridgeRow: Equatable, Sendable {
    var bridgeId: String
    var name: String
    var runtime: String
    var pairedAt: Date?
    var lastSeen: Date?
    var state: HandsMachineState
}

/// The server's envelope `{"error":{"code","message"}}`. Clients act on the code only (WIRE §7).
struct HandsErrorReply: Equatable, Sendable {
    var code: String
    var message: String
}

// MARK: - Device request inputs (WIRE §4)

/// A create's context (B16): the time zone, the phone's local time and the city under the City-only rule. Never his
/// name or home.
struct HandsJobContext: Equatable, Sendable {
    var timezone: String
    /// RFC 3339 with the phone's offset and no fraction: "2026-10-24T09:12:05+01:00".
    var local: String
    var city: String?

    static func make(now: Date, timeZone: TimeZone, city: String?) -> HandsJobContext {
        HandsJobContext(timezone: timeZone.identifier, local: HandsWire.localTime(now, timeZone: timeZone), city: city)
    }
}

struct HandsCreateRequest: Equatable, Sendable {
    var clientJobId: String
    var kind: HandsJobKind
    var label: String
    var understood: String
    var request: String
    /// The current addressed turn, plus a VAD split of the same turn: at most 2 lines, masked by the caller (B16).
    var heard: [String]
    var context: HandsJobContext
    var offRecord: Bool
}

enum HandsDecisionSource: String, Sendable {
    case lens
    case band
    case phone
    case voice
}

enum HandsConfirmDecision: String, Sendable {
    case approve
    case deny
}

enum HandsStopSource: String, Sendable {
    case voice
    case voiceTool = "voice_tool"
    case phone
}

// MARK: - Text rules (WIRE §2)

enum HandsText {
    /// Lengths count Unicode code points (Python `len`, Swift `unicodeScalars.count`): "£84" is 3.
    static func length(_ text: String) -> Int { text.unicodeScalars.count }

    /// Unicode NFC; control characters (U+0000-U+001F, U+007F-U+009F) and other white space become a space. A
    /// single-line text collapses its spaces; a confirm preview (`keepNewlines`) keeps its newlines and its spacing.
    static func clean(_ raw: String, keepNewlines: Bool = false) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.precomposedStringWithCanonicalMapping.unicodeScalars {
            if keepNewlines, scalar == "\n" {
                scalars.append(scalar)
                continue
            }
            let control = scalar.value <= 0x1F || (0x7F...0x9F).contains(scalar.value)
            scalars.append(control || scalar.properties.isWhitespace ? " " : scalar)
        }
        let text = String(scalars)
        if keepNewlines { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return text.split(separator: " ").joined(separator: " ")
    }

    /// WIRE §2's cut: a text over its limit keeps its longest prefix that fits and ends just before a space; then
    /// trailing spaces go, then a trailing " ·", ",", ";", ":" or "-". With no space inside the limit it becomes "".
    /// Nothing is ever cut inside a word, so never inside a number.
    static func cut(_ text: String, limit: Int) -> String {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count > limit else { return text }
        guard limit > 0 else { return "" }
        var end = limit
        while end > 0, scalars[end] != " " { end -= 1 }
        guard end > 0 else { return "" }
        var out = String(String.UnicodeScalarView(scalars[0..<end]))
        while true {
            let before = out
            while out.hasSuffix(" ") { out.removeLast() }
            if out.hasSuffix(" ·") {
                out.removeLast(2)
            } else if let last = out.last, last == "," || last == ";" || last == ":" || last == "-" {
                out.removeLast()
            }
            if out == before { break }
        }
        return out
    }

    /// Clean, then cut.
    static func fit(_ raw: String, limit: Int, keepNewlines: Bool = false) -> String {
        cut(clean(raw, keepNewlines: keepNewlines), limit: limit)
    }

    /// A lens field (hero aside): clean, drop URLs and domains, then cut.
    static func lensField(_ raw: String, limit: Int) -> String {
        cut(stripURLs(clean(raw)).text, limit: limit)
    }

    private static let urlPatterns: [NSRegularExpression] = [
        #"[A-Za-z][A-Za-z0-9+.\-]*://\S*"#,                      // any scheme
        #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\S*"#,  // an email address
        #"(?i)\bwww\.\S+"#,                                      // a www host
        // A bare host of any country (every two-letter TLD) or a common generic TLD, with its path: LensText's list has
        // twelve. A label of digits only never ends it, so "07.10" and "£84.50" stay.
        #"(?i)\b[a-z0-9-]+(?:\.[a-z0-9-]+)*\.(?:[a-z]{2}|com|org|net|gov|edu|info|app|dev|io|ai|travel|shop|online|site|xyz)\b(?:/\S*)?"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    /// Words a removed URL leaves dangling at either end (the set LensText.stripDomains tidies).
    private static let dangling: Set<String> = [
        "·", "-", "–", "—", ",", ":", ";", "/", "|", "()", "[]", "via", "from", "at", "on", "see", "per", "by",
        "source", "source:", "sources", "sources:",
    ]

    /// Removes URLs (any scheme), email addresses, www hosts and bare domains (any country's, and LensText's) from a lens
    /// field.
    static func stripURLs(_ text: String) -> (text: String, removed: Bool) {
        var out = text
        var removed = false
        for regex in urlPatterns {
            let range = NSRange(out.startIndex..., in: out)
            guard regex.firstMatch(in: out, range: range) != nil else { continue }
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: " ")
            removed = true
        }
        if removed {
            var words = out.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            while let first = words.first, dangling.contains(first.lowercased()) { words.removeFirst() }
            while let last = words.last, dangling.contains(last.lowercased()) { words.removeLast() }
            out = words.joined(separator: " ")
        }
        let domains = LensText.stripDomains(out)
        if domains.removed { return (domains.text, true) }
        return (out, removed)
    }
}

// MARK: - The wire: decode and encode

enum HandsWire {
    static let upTypes: Set<String> = ["started", "progress", "question", "confirm", "resolved", "result", "failed",
                                       "cancelled", "notice", "log"]

    // MARK: Times (WIRE §2)

    /// RFC 3339, with or without a fraction, in UTC or with an offset. One parser per call: a pass that reads many times
    /// shares one TimeParser instead (HandsStoreCodec's decode).
    static func time(_ text: String?) -> Date? { TimeParser().parse(text) }

    /// The one local time on the wire (`context.local`): the phone's offset (never "Z") and no fraction.
    static func localTime(_ date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let offset = timeZone.secondsFromGMT(for: date)
        let minutes = abs(offset) / 60
        func pad(_ value: Int?, _ width: Int) -> String {
            let digits = String(value ?? 0)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
        return pad(c.year, 4) + "-" + pad(c.month, 2) + "-" + pad(c.day, 2) + "T" + pad(c.hour, 2) + ":"
            + pad(c.minute, 2) + ":" + pad(c.second, 2) + (offset < 0 ? "-" : "+") + pad(minutes / 60, 2) + ":"
            + pad(minutes % 60, 2)
    }

    /// One decoding pass shares its two formatters (HandsStoreCodec's decode: one for the whole file). Making one costs
    /// about as much as a hundred parses: a store decode that made one per stored time stalled the launch for seconds.
    struct TimeParser {
        let fractional: ISO8601DateFormatter
        let whole: ISO8601DateFormatter

        init() {
            fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            whole = ISO8601DateFormatter()
            whole.formatOptions = [.withInternetDateTime]
            #if DEBUG
            Self.made.add()
            #endif
        }

        func parse(_ text: String?) -> Date? {
            guard let text else { return nil }
            return fractional.date(from: text) ?? whole.date(from: text)
        }

        #if DEBUG
        /// Debug-only test seam: the parsers made so far (each makes two formatters).
        static let made = MadeCount()

        final class MadeCount: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func add() { lock.withLock { count += 1 } }
            var value: Int { lock.withLock { count } }
        }
        #endif
    }

    // MARK: Ids (WIRE §2)

    static func isJobId(_ text: String) -> Bool { isHexId(text, prefix: "j_", count: 16) }
    static func isRef(_ text: String, prefix: String) -> Bool { isHexId(text, prefix: prefix, count: 12) }
    static func isBridgeId(_ text: String) -> Bool { isHexId(text, prefix: "b_", count: 12) }

    /// UUID version 4, lowercase (clientJobId, clientId).
    static func isUUID4(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count == 36 else { return false }
        for (index, scalar) in scalars.enumerated() {
            switch index {
            case 8, 13, 18, 23: if scalar != "-" { return false }
            case 14: if scalar != "4" { return false }
            case 19: if !(scalar == "8" || scalar == "9" || scalar == "a" || scalar == "b") { return false }
            default: if !isLowerHex(scalar) { return false }
            }
        }
        return true
    }

    static func isPairingCode(_ text: String) -> Bool {
        text.unicodeScalars.count == HandsLimits.Pairing.codeDigits
            && text.unicodeScalars.allSatisfy { ("0"..."9").contains($0) }
    }

    private static func isHexId(_ text: String, prefix: String, count: Int) -> Bool {
        guard text.hasPrefix(prefix) else { return false }
        let rest = text.unicodeScalars.dropFirst(prefix.unicodeScalars.count)
        return rest.count == count && rest.allSatisfy(isLowerHex)
    }

    private static func isLowerHex(_ scalar: Unicode.Scalar) -> Bool {
        ("0"..."9").contains(scalar) || ("a"..."f").contains(scalar)
    }

    // MARK: Up events (WIRE §8)

    /// nil only when there is no usable seq. A known type that breaks the contract is `.malformed` and an unknown type
    /// `.unknown`: both keep their seq, so the cursor moves past them.
    static func upEvent(_ value: JSONValue) -> HandsUpEvent? { upEvent(value, TimeParser()) }

    private static func upEvent(_ value: JSONValue, _ clock: TimeParser) -> HandsUpEvent? {
        guard let seq = value["seq"]?.intValue, seq >= 1 else { return nil }
        let type = value["type"]?.stringValue ?? ""
        let jobId = value["jobId"]?.stringValue
        let validJob = jobId.flatMap { isJobId($0) ? $0 : nil }
        let at = clock.parse(value["at"]?.stringValue)
        let bridgeAt = clock.parse(value["bridgeAt"]?.stringValue)
        guard upTypes.contains(type) else {
            return HandsUpEvent(seq: seq, jobId: validJob, at: at ?? .distantPast, bridgeAt: bridgeAt, payload: .unknown(type))
        }
        let malformed = HandsUpEvent(seq: seq, jobId: validJob, at: at ?? .distantPast, bridgeAt: bridgeAt,
                                     payload: .malformed(type))
        guard let at, jobId == validJob, let body = value["body"], body.objectValue != nil,
              let payload = payload(type: type, body: body, clock) else { return malformed }
        // Every type belongs to a job, except the workspace notices halted and resumed.
        if jobId == nil {
            guard case .notice(let notice) = payload,
                  notice.code == HandsNotice.halted || notice.code == HandsNotice.resumed else { return malformed }
        }
        return HandsUpEvent(seq: seq, jobId: jobId, at: at, bridgeAt: bridgeAt, payload: payload)
    }

    private static func payload(type: String, body: JSONValue, _ clock: TimeParser) -> HandsUpPayload? {
        switch type {
        case "started":
            return .started(HandsStarted(
                runtime: HandsText.fit(body["runtime"]?.stringValue ?? "", limit: HandsLimits.machineVersion),
                sessionLabel: HandsText.fit(body["sessionLabel"]?.stringValue ?? "", limit: HandsLimits.sessionLabel)))
        case "progress":
            let slot = body["slot"]?.stringValue.flatMap(HandsSlot.init(rawValue:)) ?? .running
            return .progress(HandsProgress(step: step(body["step"]?.stringValue), found: found(body["found"]), slot: slot))
        case "question":
            return question(body, clock).map { .question($0) }
        case "confirm":
            return confirm(body, clock).map { .confirm($0) }
        case "resolved":
            guard let ref = body["ref"]?.stringValue, isRef(ref, prefix: "q_") || isRef(ref, prefix: "c_"),
                  let outcome = body["outcome"]?.stringValue.flatMap(HandsOutcome.init(rawValue:)) else { return nil }
            let by = body["by"]?.stringValue.flatMap(HandsResolvedBy.init(rawValue:)) ?? .elsewhere
            return .resolved(HandsResolved(ref: ref, outcome: outcome, by: by))
        case "result":
            return result(body, clock).map { .result($0) }
        case "failed":
            return failure(body).map { .failed($0) }
        case "cancelled":
            let by = body["by"]?.stringValue.flatMap(HandsCancelledBy.init(rawValue:)) ?? .elsewhere
            return .cancelled(HandsCancelled(by: by))
        case "notice":
            guard let code = body["code"]?.stringValue, !code.isEmpty else { return nil }
            let header = HandsText.fit(body["header"]?.stringValue ?? "", limit: HandsLimits.noticeHeader)
            return .notice(HandsNotice(code: code, header: header.isEmpty ? nil : header,
                                       aborted: body["aborted"]?.intValue, cronPaused: body["cronPaused"]?.intValue))
        case "log":
            return .log(HandsLog(text: HandsText.fit(body["text"]?.stringValue ?? "", limit: HandsLimits.Log.text)))
        default:
            return nil
        }
    }

    /// A step: a lens field of at most 40 with at least one letter, else nil.
    private static func step(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let text = HandsText.lensField(raw, limit: HandsLimits.Progress.step)
        return text.contains(where: \.isLetter) ? text : nil
    }

    /// Found lines: lens fields of at most 40, the newest 3 distinct, newest last.
    private static func found(_ value: JSONValue?) -> [String] {
        let lines = (value?.arrayValue ?? []).compactMap(\.stringValue)
            .map { HandsText.lensField($0, limit: HandsLimits.Progress.foundLine) }
            .filter { !$0.isEmpty }
        var kept: [String] = []
        for line in lines.reversed() where !kept.contains(line) {
            kept.append(line)
            if kept.count == HandsLimits.Progress.found { break }
        }
        return Array(kept.reversed())
    }

    private static func question(_ body: JSONValue, _ clock: TimeParser) -> HandsQuestion? {
        guard let ref = body["ref"]?.stringValue, isRef(ref, prefix: "q_"),
              let text = body["question"]?.stringValue, let rawOptions = body["options"]?.arrayValue else { return nil }
        // Every option must be text: dropping one would shift the choice numbers.
        let strings = rawOptions.compactMap(\.stringValue)
        guard strings.count == rawOptions.count else { return nil }
        let options = strings.prefix(HandsLimits.Question.optionsMax).map {
            HandsText.fit($0, limit: HandsLimits.Question.option)
        }
        let other = options.count <= 1 ? true : (body["other"]?.boolValue ?? true)
        return HandsQuestion(ref: ref,
                             header: HandsText.fit(body["header"]?.stringValue ?? "", limit: HandsLimits.Question.header),
                             question: HandsText.fit(text, limit: HandsLimits.Question.question),
                             options: Array(options), multi: body["multi"]?.boolValue ?? false, other: other,
                             expiresAt: clock.parse(body["expiresAt"]?.stringValue))
    }

    /// A confirm, every limit checked again. A target, preview or recipient over its limit is cut at a word like any
    /// field, and the confirm is marked `cut`: the wearer could not judge the whole act from what is shown.
    private static func confirm(_ body: JSONValue, _ clock: TimeParser) -> HandsConfirm? {
        guard let ref = body["ref"]?.stringValue, isRef(ref, prefix: "c_"),
              let verb = body["verb"]?.stringValue.flatMap(HandsConfirmVerb.init(rawValue:)) else { return nil }
        let names = (body["recipients"]?.arrayValue ?? []).compactMap(\.stringValue).map { HandsText.clean($0) }
            .filter { !$0.isEmpty }
        let recipients = names.map { HandsText.cut($0, limit: HandsLimits.Confirm.recipient) }.filter { !$0.isEmpty }
            .prefix(HandsLimits.Confirm.recipients)
        let target = HandsText.clean(body["target"]?.stringValue ?? "")
        let preview = HandsText.clean(body["preview"]?.stringValue ?? "", keepNewlines: true)
        let cut = HandsText.length(target) > HandsLimits.Confirm.target
            || HandsText.length(preview) > HandsLimits.Confirm.preview
            || names.count > HandsLimits.Confirm.recipients
            || names.contains { HandsText.length($0) > HandsLimits.Confirm.recipient }
        return HandsConfirm(ref: ref, verb: verb,
                            title: HandsText.fit(body["title"]?.stringValue ?? "", limit: HandsLimits.Confirm.title),
                            target: HandsText.cut(target, limit: HandsLimits.Confirm.target),
                            recipients: Array(recipients),
                            preview: HandsText.cut(preview, limit: HandsLimits.Confirm.preview),
                            risk: body["risk"]?.stringValue.flatMap(HandsRisk.init(rawValue:)) ?? .other,
                            source: HandsText.fit(body["source"]?.stringValue ?? "", limit: HandsLimits.machineName),
                            expiresAt: clock.parse(body["expiresAt"]?.stringValue), cut: cut)
    }

    /// A result with every limit checked again (WIRE §2, §8): URLs and domains leave the lens fields first; a hero
    /// still over 14 moves to the front of the summary; rows without a value and sources that are not https (or are
    /// over 300) go before the counts are applied.
    static func result(_ body: JSONValue) -> HandsResult? { result(body, TimeParser()) }

    private static func result(_ body: JSONValue, _ clock: TimeParser) -> HandsResult? {
        guard body.objectValue != nil else { return nil }
        var hero = HandsText.stripURLs(HandsText.clean(body["hero"]?.stringValue ?? "")).text
        var summary = HandsText.clean(body["summary"]?.stringValue ?? "")
        if HandsText.length(hero) > HandsLimits.Result.hero {
            while hero.hasSuffix(".") { hero.removeLast() }
            summary = summary.isEmpty ? hero : hero + ". " + summary
            hero = ""
        }
        let rows: [HandsResultRow] = (body["rows"]?.arrayValue ?? []).compactMap { row in
            let value = HandsText.lensField(row["value"]?.stringValue ?? "", limit: HandsLimits.Result.rowValue)
            guard !value.isEmpty else { return nil }
            return HandsResultRow(label: HandsText.lensField(row["label"]?.stringValue ?? "", limit: HandsLimits.Result.rowLabel),
                                  value: value)
        }
        let sources: [HandsSource] = (body["sources"]?.arrayValue ?? []).compactMap { source in
            guard let text = source["url"]?.stringValue, HandsText.length(text) <= HandsLimits.Result.sourceUrl,
                  let url = URL(string: text), url.scheme?.lowercased() == "https",
                  let host = url.host, !host.isEmpty else { return nil }
            let name = HandsText.fit(source["name"]?.stringValue ?? "", limit: HandsLimits.Result.sourceName)
            return HandsSource(name: name.isEmpty ? LensText.registrableDomain(host) : name, url: url)
        }
        let confidence = body["confidence"]?.stringValue.flatMap(HandsConfidence.init(rawValue:)) ?? .unsure
        return HandsResult(hero: hero,
                           label: HandsText.lensField(body["label"]?.stringValue ?? "", limit: HandsLimits.Result.label),
                           rows: Array(rows.prefix(HandsLimits.Result.rows)),
                           summary: HandsText.cut(summary, limit: HandsLimits.Result.summary),
                           sources: Array(sources.prefix(HandsLimits.Result.sources)),
                           checkedAt: clock.parse(body["checkedAt"]?.stringValue),
                           confidence: confidence,
                           // Missing or not a boolean: treated as private, the safe side for his data.
                           isPrivate: body["private"]?.boolValue ?? true,
                           stoppedAt: body["stoppedAt"]?.intValue)
    }

    private static func failure(_ body: JSONValue?) -> HandsJobError? {
        guard let body, let code = body["code"]?.stringValue, !code.isEmpty else { return nil }
        return HandsJobError(code: code, text: HandsText.fit(body["text"]?.stringValue ?? "", limit: HandsLimits.failedText))
    }

    // MARK: Objects (WIRE §6)

    /// A JobView, with the same checks as the events that built it.
    static func job(_ value: JSONValue) -> HandsJob? { job(value, TimeParser()) }

    /// The same, with the decoding pass's parser (HandsStoreCodec.decode).
    static func job(_ value: JSONValue, _ clock: TimeParser) -> HandsJob? {
        guard let jobId = value["jobId"]?.stringValue, isJobId(jobId),
              let no = value["no"]?.intValue, no >= 1,
              let state = value["state"]?.stringValue.flatMap(HandsJobState.init(rawValue:)),
              let kind = value["kind"]?.stringValue.flatMap(HandsJobKind.init(rawValue:)),
              let createdAt = clock.parse(value["createdAt"]?.stringValue),
              let limits = jobLimits(value["limits"]) else { return nil }
        return HandsJob(jobId: jobId, no: no, state: state, kind: kind,
                        label: HandsText.fit(value["label"]?.stringValue ?? "", limit: HandsLimits.Create.label),
                        understood: HandsText.fit(value["understood"]?.stringValue ?? "", limit: HandsLimits.Create.understood),
                        createdAt: createdAt,
                        startedAt: clock.parse(value["startedAt"]?.stringValue),
                        closedAt: clock.parse(value["closedAt"]?.stringValue),
                        lastStep: step(value["lastStep"]?.stringValue),
                        found: found(value["found"]),
                        pending: pending(value["pending"], clock),
                        result: value["result"].flatMap { result($0, clock) },
                        error: failure(value["error"]),
                        limits: limits)
    }

    private static func jobLimits(_ value: JSONValue?) -> HandsJobLimits? {
        guard let value, let wrap = value["wrapSec"]?.intValue, let hard = value["hardSec"]?.intValue else { return nil }
        return HandsJobLimits(softSec: value["softSec"]?.intValue, wrapSec: wrap, hardSec: hard,
                              extended: value["extended"]?.boolValue ?? false)
    }

    private static func pending(_ value: JSONValue?, _ clock: TimeParser) -> HandsPending? {
        guard let value, let kind = value["kind"]?.stringValue.flatMap(HandsPendingKind.init(rawValue:)) else { return nil }
        let decided = value["decided"]?.boolValue ?? false
        switch kind {
        case .question: return question(value, clock).map { HandsPending(item: .question($0), decided: decided) }
        case .confirm: return confirm(value, clock).map { HandsPending(item: .confirm($0), decided: decided) }
        }
    }

    static func machine(_ value: JSONValue) -> HandsMachine? { machine(value, TimeParser()) }

    /// The same, with the decoding pass's parser (HandsStoreCodec.decode).
    static func machine(_ value: JSONValue, _ clock: TimeParser) -> HandsMachine? {
        guard let state = value["state"]?.stringValue.flatMap(HandsMachineState.init(rawValue:)) else { return nil }
        func text(_ key: String, _ limit: Int) -> String? {
            guard let raw = value[key]?.stringValue else { return nil }
            let clean = HandsText.fit(raw, limit: limit)
            return clean.isEmpty ? nil : clean
        }
        return HandsMachine(state: state,
                            bridgeId: value["bridgeId"]?.stringValue.flatMap { isBridgeId($0) ? $0 : nil },
                            name: text("name", HandsLimits.machineName),
                            runtime: text("runtime", HandsLimits.machineVersion),
                            version: text("version", HandsLimits.machineVersion),
                            runtimeVersion: text("runtimeVersion", HandsLimits.runtimeVersion),
                            gateway: value["gateway"]?.stringValue.flatMap(HandsGateway.init(rawValue:)) ?? .unknown,
                            admin: value["admin"]?.boolValue,
                            update: value["update"]?.stringValue.flatMap(HandsUpdateStatus.init(rawValue:)),
                            updateAt: clock.parse(value["updateAt"]?.stringValue),
                            lastSeen: clock.parse(value["lastSeen"]?.stringValue))
    }

    // MARK: Replies (WIRE §4)

    static func statusReply(_ value: JSONValue) -> HandsStatusReply? {
        let clock = TimeParser()
        guard let lane = value["lane"]?.intValue, let halted = value["halted"]?.boolValue,
              let open = value["open"]?.intValue, let upSeq = value["upSeq"]?.intValue,
              let machine = value["machine"].flatMap({ machine($0, clock) }) else { return nil }
        return HandsStatusReply(lane: lane, halted: halted, open: open, upSeq: upSeq, machine: machine,
                                maxOpen: value["limits"]?["maxOpen"]?.intValue ?? HandsLimits.Jobs.maxOpen,
                                maxRunning: value["limits"]?["maxRunning"]?.intValue ?? HandsLimits.Jobs.maxRunning)
    }

    static func createReply(_ value: JSONValue) -> HandsCreateReply? {
        let clock = TimeParser()
        guard let job = value["job"].flatMap({ job($0, clock) }),
              let machine = value["machine"].flatMap({ machine($0, clock) }) else { return nil }
        return HandsCreateReply(job: job, machine: machine)
    }

    static func jobsReply(_ value: JSONValue) -> HandsJobsReply? {
        let clock = TimeParser()
        guard let items = value["jobs"]?.arrayValue, let upSeq = value["upSeq"]?.intValue else { return nil }
        var jobs: [HandsJob] = []
        var skipped: [String] = []
        for item in items {
            if let job = job(item, clock) {
                jobs.append(job)
            } else if let id = item["jobId"]?.stringValue {
                skipped.append(id)
            }
        }
        return HandsJobsReply(jobs: jobs, upSeq: upSeq, skippedJobIds: skipped)
    }

    static func eventsPage(_ value: JSONValue) -> HandsEventsPage? {
        let clock = TimeParser()
        guard let items = value["events"]?.arrayValue, let next = value["next"]?.intValue,
              let halted = value["halted"]?.boolValue else { return nil }
        return HandsEventsPage(events: items.compactMap { upEvent($0, clock) }, next: next,
                               resync: value["resync"]?.boolValue ?? false, halted: halted,
                               machine: value["machine"].flatMap { machine($0, clock) },
                               retryAfterMs: value["retryAfterMs"]?.intValue)
    }

    /// `{"ok":true}` (decide, revoke).
    static func isOK(_ value: JSONValue) -> Bool { value["ok"]?.boolValue == true }

    static func steerReply(_ value: JSONValue) -> HandsSteerReply? {
        guard isOK(value), let hardSec = value["hardSec"]?.intValue else { return nil }
        return HandsSteerReply(hardSec: hardSec)
    }

    static func cancelReply(_ value: JSONValue) -> HandsCancelReply? {
        guard isOK(value), let state = value["state"]?.stringValue.flatMap(HandsJobState.init(rawValue:)),
              state == .cancelling || state == .cancelled || state == .stopping else { return nil }
        return HandsCancelReply(state: state)
    }

    static func stopAllReply(_ value: JSONValue) -> HandsStopAllReply? {
        guard isOK(value), let jobs = value["jobs"]?.intValue, let halted = value["halted"]?.boolValue else { return nil }
        return HandsStopAllReply(jobs: jobs, halted: halted)
    }

    static func resumeReply(_ value: JSONValue) -> HandsResumeReply? {
        guard isOK(value), let halted = value["halted"]?.boolValue else { return nil }
        return HandsResumeReply(halted: halted)
    }

    static func pairClaimReply(_ value: JSONValue) -> HandsPairClaimReply? {
        guard let name = value["name"]?.stringValue, let runtime = value["runtime"]?.stringValue,
              let version = value["version"]?.stringValue, let words = value["words"]?.stringValue,
              let expiresIn = value["expiresIn"]?.intValue else { return nil }
        let replaces = value["replaces"]?.stringValue.map { HandsText.fit($0, limit: HandsLimits.machineName) }
        return HandsPairClaimReply(name: HandsText.fit(name, limit: HandsLimits.machineName),
                                   runtime: HandsText.fit(runtime, limit: HandsLimits.machineVersion),
                                   version: HandsText.fit(version, limit: HandsLimits.machineVersion),
                                   words: HandsText.clean(words), replaces: replaces, expiresIn: expiresIn)
    }

    static func pairApproveReply(_ value: JSONValue) -> HandsPairApproveReply? {
        guard let declined = value["declined"]?.boolValue else { return nil }
        let bridge = value["bridge"]
        return HandsPairApproveReply(bridgeId: bridge?["bridgeId"]?.stringValue.flatMap { isBridgeId($0) ? $0 : nil },
                                     name: bridge?["name"]?.stringValue.map { HandsText.fit($0, limit: HandsLimits.machineName) },
                                     declined: declined)
    }

    static func bridgesReply(_ value: JSONValue) -> [HandsBridgeRow]? {
        let clock = TimeParser()
        guard let items = value["bridges"]?.arrayValue else { return nil }
        return items.compactMap { item in
            guard let id = item["bridgeId"]?.stringValue, isBridgeId(id), let name = item["name"]?.stringValue,
                  let runtime = item["runtime"]?.stringValue,
                  let state = item["state"]?.stringValue.flatMap(HandsMachineState.init(rawValue:)) else { return nil }
            return HandsBridgeRow(bridgeId: id, name: HandsText.fit(name, limit: HandsLimits.machineName),
                                  runtime: HandsText.fit(runtime, limit: HandsLimits.machineVersion),
                                  pairedAt: clock.parse(item["pairedAt"]?.stringValue),
                                  lastSeen: clock.parse(item["lastSeen"]?.stringValue), state: state)
        }
    }

    static func errorReply(_ value: JSONValue) -> HandsErrorReply? {
        guard let code = value["error"]?["code"]?.stringValue, !code.isEmpty else { return nil }
        return HandsErrorReply(code: code, message: value["error"]?["message"]?.stringValue ?? "")
    }

    // MARK: Request bodies (WIRE §4): exactly these keys, null when unset

    /// nil when the server would refuse it: a bad clientJobId or time zone, or a request under 8 code points after
    /// cleaning. Over-long text is cut at a word to the create limits; heard keeps its first 2 lines.
    static func createBody(_ request: HandsCreateRequest) -> JSONValue? {
        guard isUUID4(request.clientJobId) else { return nil }
        let text = HandsText.fit(request.request, limit: HandsLimits.Create.request)
        let timezone = HandsText.clean(request.context.timezone)
        guard HandsText.length(text) >= HandsLimits.Create.requestMin, !timezone.isEmpty,
              HandsText.length(timezone) <= HandsLimits.Create.timezone else { return nil }
        let heard = request.heard.map { HandsText.fit($0, limit: HandsLimits.Create.heardLine) }
            .filter { !$0.isEmpty }
            .prefix(HandsLimits.Create.heard)
        let city = request.context.city.map { HandsText.fit($0, limit: HandsLimits.Create.city) } ?? ""
        let context: JSONValue = .object([
            "timezone": .string(timezone),
            "local": .string(request.context.local),
            "city": city.isEmpty ? .null : .string(city),
        ])
        return .object([
            "clientJobId": .string(request.clientJobId),
            "kind": .string(request.kind.rawValue),
            "label": .string(HandsText.fit(request.label, limit: HandsLimits.Create.label)),
            "understood": .string(HandsText.fit(request.understood, limit: HandsLimits.Create.understood)),
            "request": .string(text),
            "heard": .array(heard.map { .string($0) }),
            "context": context,
            "offRecord": .bool(request.offRecord),
        ])
    }

    /// A question's answer: exactly one of choice (1-4) and text.
    static func decideQuestionBody(jobId: String, ref: String, choice: Int?, text: String?, source: HandsDecisionSource,
                                   clientId: String) -> JSONValue? {
        guard isJobId(jobId), isRef(ref, prefix: "q_"), isUUID4(clientId) else { return nil }
        let answer = text.map { HandsText.fit($0, limit: HandsLimits.decideText) }
        switch (choice, answer) {
        case (let pick?, nil) where (1...HandsLimits.Question.optionsMax).contains(pick): break
        case (nil, let words?) where !words.isEmpty: break
        default: return nil
        }
        return .object([
            "jobId": .string(jobId), "ref": .string(ref), "kind": "question",
            "choice": choice.map { .int($0) } ?? .null, "text": answer.map { .string($0) } ?? .null,
            "source": .string(source.rawValue), "clientId": .string(clientId),
        ])
    }

    /// A confirm's decision. The voice model can never approve, so an approve from voice is never built (the server
    /// refuses it too); a spoken cancel in the undo window is a deny from voice.
    static func decideConfirmBody(jobId: String, ref: String, decision: HandsConfirmDecision, source: HandsDecisionSource,
                                  shownMs: Int, clientId: String) -> JSONValue? {
        guard isJobId(jobId), isRef(ref, prefix: "c_"), isUUID4(clientId), shownMs >= 0,
              !(decision == .approve && source == .voice) else { return nil }
        return .object([
            "jobId": .string(jobId), "ref": .string(ref), "kind": "confirm", "decision": .string(decision.rawValue),
            "source": .string(source.rawValue), "shownMs": .int(shownMs), "clientId": .string(clientId),
        ])
    }

    static func steerBody(jobId: String, text: String, extend: Bool, clientId: String) -> JSONValue? {
        let words = HandsText.fit(text, limit: HandsLimits.steerText)
        guard isJobId(jobId), isUUID4(clientId), !words.isEmpty else { return nil }
        return .object(["jobId": .string(jobId), "text": .string(words), "extend": .bool(extend), "clientId": .string(clientId)])
    }

    static func cancelBody(jobId: String, clientId: String) -> JSONValue? {
        guard isJobId(jobId), isUUID4(clientId) else { return nil }
        return .object(["jobId": .string(jobId), "clientId": .string(clientId)])
    }

    static func stopAllBody(clientId: String, source: HandsStopSource) -> JSONValue? {
        guard isUUID4(clientId) else { return nil }
        return .object(["clientId": .string(clientId), "source": .string(source.rawValue)])
    }

    static func resumeBody(clientId: String) -> JSONValue? {
        guard isUUID4(clientId) else { return nil }
        return .object(["clientId": .string(clientId)])
    }

    static func pairClaimBody(code: String) -> JSONValue? {
        guard isPairingCode(code) else { return nil }
        return .object(["code": .string(code)])
    }

    static func pairApproveBody(code: String, approve: Bool) -> JSONValue? {
        guard isPairingCode(code) else { return nil }
        return .object(["code": .string(code), "approve": .bool(approve)])
    }

    static func revokeBody(bridgeId: String) -> JSONValue? {
        guard isBridgeId(bridgeId) else { return nil }
        return .object(["bridgeId": .string(bridgeId)])
    }
}
