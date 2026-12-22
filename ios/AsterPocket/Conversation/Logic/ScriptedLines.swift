// r2 (s1023, docs/s1023/r2-design.md §1 and its Critique): the phone's own spoken lines are fresh, true and exact.
// Owner: r2.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). ToolRouter owns one `ScriptedLineQueue` and drives it
// from its create gate; the controller gives each line its cause check.
//
// - A phone line ("Lens is off for now; I'll keep talking.", a notice, a camera ask, "Got it, Tom.") is owed in its
//   own queue with the time it was asked, an earliest send time and a cause check. It is never merged into a plain
//   create (tool outputs, results, repairs): before r2 the merge let the latest instructions win (RA4).
// - Three classes decide the order (Critique MUST-2, MUST-3). Ending notices go first; they are never superseded or
//   dropped for age, and once one is asked the status lines go. The phone's own answers come next, before plain
//   creates; they are dropped only when a newer wearer turn got its own reply, or after 20 s. Status lines go after
//   plain creates; a newer line replaces an older one of its own family only.
// - On every tick and flush a line whose cause is gone, or that is older than its maximum age, is dropped and logged:
//   nothing is said (28e1db9f 21:52: the lens line went out 15 s after the lens came back and the model answered the
//   conversation instead).
// - A line with exact words goes out as a no-context `response.create` (`input: []`, `tool_choice: "none"`), tagged
//   with `metadata.aster_line`. A shape the server refuses (an `error` naming the create) falls back for the rest of
//   that call (`ScriptedCreateSupport`): s1025 r3, first to the minimal context (the same words, with one system
//   message of them as the whole input); no response.created in time is a stalled link, never a refusal.
// - `ScriptedLineGuard` compares what the model says with the line; ToolRouter cancels a tagged response that
//   diverges, or whose cause went while it started.
// Every age and threshold here is a design value [M]. Nothing here is hardware-verified.

import Foundation

// MARK: - Classes, causes and the table

/// The order of a phone line against the other owed creates (Critique MUST-2, MUST-3).
enum ScriptedLineClass: String, Sendable, CaseIterable {
    /// The session ends right after it (thermal, battery critical).
    case ending
    /// The phone's own answer to what the wearer asked (lens status, camera, name, record, calendar, forget).
    case answer
    /// Lens lost, mic lost, notices, the research hand-back, timeouts, the reconnect line, look problems.
    case status

    /// Send order: lower first.
    var rank: Int {
        switch self {
        case .ending: return 0
        case .answer: return 1
        case .status: return 2
        }
    }
}

/// Whether the reason for a line still holds (Critique point 10: three states, not two).
enum ScriptedLineCause: String, Sendable {
    case holds
    /// Not sent and not dropped yet (the display is starting again; it can still fall back to lost).
    case pending
    case gone
}

/// The display loss as the cause of the lens line (Critique points 9, 10). Not `LensLossCause` (Shared), which names
/// why the display went.
enum LensLineCause {
    /// The line is said only once the loss has lasted this long (94d1acfc 21:48: six 2 s losses in 36 s) [M].
    static let minimumLoss: Double = 3

    static func state(_ availability: LensAvailability) -> ScriptedLineCause {
        switch availability {
        case .lost, .dismissed: return .holds
        case .starting: return .pending
        case .available, .hidden, .cardsOff, .idle: return .gone
        }
    }
}

/// Class, maximum age and guard allowance per scripted reason (r2-design §1.5 with the Critique). The ages are design
/// values [M].
enum ScriptedLinePolicy {
    struct Rule: Equatable, Sendable {
        let lineClass: ScriptedLineClass
        /// Dropped as stale past this age (the lens line's 45 s is only a backstop: its cause decides).
        let maxAge: Double
        /// Words the model may add after the line before the guard calls it diverged.
        var extraWords: Int = ScriptedLineGuard.extraWords
    }

    /// Notices immediately followed by the end of the session (ConversationController.endingNoticeIds).
    static let endingNoticeIds: Set<String> = ["thermal", "battery_critical"]
    /// The phone's answers (Critique MUST-3). `voice_cmd` covers every phone command line (record, calendar).
    /// `renewal_reask`: "Sorry, say that again?" after a forced renewal swap cut an addressed request before its words.
    /// s1025 r3 (T5): `EchoResay.reason`, a model reply the server cut at Aster's own echo said once more, at most
    /// `EchoResay.maxAge` old.
    static let answerPrefixes: Set<String> = ["voice_cmd", "camera_perm", "profile_saved", "lens_status", "forget_conversation",
                                              "renewal_reask", EchoResay.reason]
    static let answerCap: Double = 20
    static let lensBackstop: Double = 45
    static let unknownMaxAge: Double = 10

    /// "notice:battery_low" -> "notice".
    static func prefix(_ reason: String) -> String {
        reason.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? reason
    }

    /// "notice:battery_low" -> "battery_low"; nil without a ":".
    static func suffix(_ reason: String) -> String? {
        let parts = reason.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        return parts.count == 2 ? String(parts[1]) : nil
    }

    static func rule(reason: String) -> Rule {
        let p = prefix(reason)
        if p == "notice" || p == "notice_held", let id = suffix(reason), endingNoticeIds.contains(id) {
            return Rule(lineClass: .ending, maxAge: .infinity)
        }
        if answerPrefixes.contains(p) {
            return Rule(lineClass: .answer, maxAge: p == EchoResay.reason ? EchoResay.maxAge : answerCap)
        }
        switch p {
        case "lens_lost", "lens_lost_held": return Rule(lineClass: .status, maxAge: lensBackstop)
        case "notice", "notice_held": return Rule(lineClass: .status, maxAge: 20)
        // Point 12: the line, then at most a five-word question ("Still want the trains?").
        case "reconnected": return Rule(lineClass: .status, maxAge: 10, extraWords: 5)
        case "mic_lost": return Rule(lineClass: .status, maxAge: 8)
        case "search_hand_back": return Rule(lineClass: .status, maxAge: 10)
        case "quick_timeout", "longer_timeout", "search_timeout": return Rule(lineClass: .status, maxAge: 15)
        case "look_line": return Rule(lineClass: .status, maxAge: 10)
        // Wave 2 cloud bridge (docs/wave2/cloud-bridge-design.md §1.10), joined in the r2 merge: "On it." answers the job
        // he just asked for and is stale after 4 s; "Your machine needs an OK / has a question on your phone." is status.
        case "hands_ack": return Rule(lineClass: .answer, maxAge: 4)
        case "hands_phone": return Rule(lineClass: .status, maxAge: 10)
        default: return Rule(lineClass: .status, maxAge: unknownMaxAge)
        }
    }

    /// Lines of one family replace each other (the newest is said); lines of different families are all kept.
    static func family(reason: String) -> String {
        switch prefix(reason) {
        case "lens_lost", "lens_lost_held": return "lens"
        case "notice", "notice_held": return "notice:" + (suffix(reason) ?? "")
        case "quick_timeout", "longer_timeout", "search_timeout": return "timeout"
        default: return reason
        }
    }
}

// MARK: - The queue

/// One phone line owed through the create gate.
struct OwedScriptedLine: Equatable, Sendable {
    /// Router sequence: keys the cause check and the `metadata.aster_line` tag.
    let id: Int
    /// The scripted reason ("lens_lost", "notice:battery_low", "camera_perm", …).
    let reason: String
    /// The exact words the wearer should hear (the guard compares the reply with them).
    let words: String
    /// A full-context prompt for a line that needs the conversation (`reconnected`); nil = say exactly `words`.
    let instructions: String?
    /// The first request (kept when the create is rejected or refused and the line is owed again).
    let requestedAt: Double
    /// Not sent before this time (the lens line waits for `LensLineCause.minimumLoss`).
    let notBefore: Double

    var rule: ScriptedLinePolicy.Rule { ScriptedLinePolicy.rule(reason: reason) }
    var lineClass: ScriptedLineClass { rule.lineClass }
    var family: String { ScriptedLinePolicy.family(reason: reason) }
    /// Never sent with no context: its instructions ask the model to look at the conversation.
    var needsContext: Bool { instructions != nil }

    func age(now: Double) -> Double { now - requestedAt }
}

/// The router's phone-line queue (pure, so the log replays drive the real thing).
struct ScriptedLineQueue: Equatable, Sendable {
    enum Drop: String, Sendable, CaseIterable {
        /// The line is no longer true (the lens came back, the mic is back, the result arrived).
        case causeGone = "cause_gone"
        /// Older than its maximum age.
        case stale
        /// A newer line of the same family.
        case superseded
        /// Stop (voice or pinch).
        case stop
        /// An ending notice was asked: status lines are pointless now.
        case ending
        /// A newer wearer turn got its own reply (answers only).
        case answered
        /// Renewal hand-over (status lines belonged to the old call).
        case handover
        /// The conversation ended or a fresh call started.
        case cancel
        /// The server refused every create shape this call has for it (s1025 r3: for a status line with exact words, no
        /// context and the minimal context).
        case refused
        /// The create could not be sent (no data channel).
        case sendFailed = "send_failed"
        /// Its response arrived late after the line had been owed again: said once.
        case createdLate = "created_late"
    }

    struct Dropped: Equatable, Sendable {
        let line: OwedScriptedLine
        let why: Drop
    }

    /// Owed lines in send order: class, then first request, then id.
    private(set) var owed: [OwedScriptedLine] = []
    /// An ending notice was asked in this conversation: status lines are dropped from then on.
    private(set) var ending = false

    init() {}

    var isEmpty: Bool { owed.isEmpty }
    var reasons: [String] { owed.map(\.reason) }

    /// Owes `line`. Returns what it replaced or refused: an older line of its family (`superseded`; never an ending
    /// line), the status lines an ending line ends, or the new status line itself after an ending line (`ending`).
    @discardableResult
    mutating func add(_ line: OwedScriptedLine) -> [Dropped] {
        var dropped: [Dropped] = []
        switch line.lineClass {
        case .ending:
            ending = true
            dropped += take { $0.lineClass == .status }.map { Dropped(line: $0, why: .ending) }
        case .status where ending:
            return [Dropped(line: line, why: .ending)]
        case .answer, .status:
            dropped += take { $0.lineClass == line.lineClass && $0.family == line.family }
                .map { Dropped(line: $0, why: .superseded) }
        }
        insert(line)
        return dropped
    }

    /// Drops every line whose cause is gone (checked first: the more useful reason) or that is past its maximum age.
    mutating func prune(now: Double, cause: (OwedScriptedLine) -> ScriptedLineCause) -> [Dropped] {
        var dropped: [Dropped] = []
        owed.removeAll { line in
            if cause(line) == .gone {
                dropped.append(Dropped(line: line, why: .causeGone))
                return true
            }
            if line.age(now: now) > line.rule.maxAge {
                dropped.append(Dropped(line: line, why: .stale))
                return true
            }
            return false
        }
        return dropped
    }

    /// The line to send at a free floor: the first eligible ending line, else answer line, else (only when no plain
    /// create is owed) status line. Eligible: its earliest time has come and its cause holds (not pending).
    func next(now: Double, plainOwed: Bool, cause: (OwedScriptedLine) -> ScriptedLineCause) -> OwedScriptedLine? {
        owed.first { line in
            if line.lineClass == .status, plainOwed { return false }
            return now >= line.notBefore && cause(line) == .holds
        }
    }

    /// Takes the line about to be sent.
    @discardableResult
    mutating func take(id: Int) -> OwedScriptedLine? {
        guard let i = owed.firstIndex(where: { $0.id == id }) else { return nil }
        return owed.remove(at: i)
    }

    /// A create that never became a response (rejected, refused): the line is owed again with its first request time
    /// (its age keeps counting). A newer line of its family asked meanwhile wins.
    mutating func requeue(_ line: OwedScriptedLine) -> [Dropped] {
        if line.lineClass == .status, ending { return [Dropped(line: line, why: .ending)] }
        if line.lineClass != .ending,
           owed.contains(where: { $0.lineClass == line.lineClass && $0.family == line.family }) {
            return [Dropped(line: line, why: .superseded)]
        }
        insert(line)
        return []
    }

    /// A newer wearer turn (started at `t`) got its own reply: answers asked before it are not said (MUST-3).
    mutating func dropAnswers(askedBefore t: Double) -> [Dropped] {
        take { $0.lineClass == .answer && $0.requestedAt < t }.map { Dropped(line: $0, why: .answered) }
    }

    /// Stop: every line but an ending notice (the session ends next; the wearer still hears why).
    mutating func stop() -> [Dropped] {
        take { $0.lineClass != .ending }.map { Dropped(line: $0, why: .stop) }
    }

    /// Renewal hand-over: status lines belonged to the old call; ending and answer lines are checked again on the new one.
    mutating func handOver() -> [Dropped] {
        take { $0.lineClass == .status }.map { Dropped(line: $0, why: .handover) }
    }

    /// The conversation ended (or a fresh call): everything goes, and the ending latch with it.
    mutating func removeAll() -> [Dropped] {
        ending = false
        return take { _ in true }.map { Dropped(line: $0, why: .cancel) }
    }

    /// s1025 r3: the lines this call can no longer send (`ScriptedCreateSupport.shape(for:)` is nil): never said in it.
    mutating func refuse(where predicate: (OwedScriptedLine) -> Bool) -> [Dropped] {
        take(where: predicate).map { Dropped(line: $0, why: .refused) }
    }

    private mutating func take(where predicate: (OwedScriptedLine) -> Bool) -> [OwedScriptedLine] {
        let out = owed.filter(predicate)
        owed.removeAll(where: predicate)
        return out
    }

    private mutating func insert(_ line: OwedScriptedLine) {
        owed.append(line)
        owed.sort { ($0.lineClass.rank, $0.requestedAt, $0.id) < ($1.lineClass.rank, $1.requestedAt, $1.id) }
    }
}

// MARK: - Wire shapes and refusals (Critique MUST-1, MUST-4, point 13)

enum ScriptedLine {
    /// The `response.metadata` key that tags a scripted create; `response.created` carries it back (when the server
    /// echoes it: unproven here, so an untagged response is never cancelled by the guard).
    static let metadataKey = "aster_line"

    static func tag(_ id: Int) -> String { "l\(id)" }

    /// The exact-line instruction of a full-context create (today's wording; also the legacy shape).
    static func exactInstruction(_ line: String) -> String { "Say exactly this, and nothing else: \"\(line)\"" }

    /// The no-context create's instructions (pinned by a test): the line alone, then the discretion lines (quiet mode).
    /// The server prompt is left out on purpose: its "say nothing" addressing rules could silence the line.
    static func noContextInstructions(_ line: String, discretion: [String]) -> String {
        var text = "Say exactly the following, and nothing else, in a calm, natural voice:\n" + line
        if !discretion.isEmpty { text += "\n" + discretion.joined(separator: "\n") }
        return text
    }

    /// The `response` object of a scripted `response.create`. No context: `input: []` (OpenAI "Create responses with
    /// no context", raw/realtime-conversations.md) and `tool_choice: "none"` on the response itself, so the session's
    /// tools stay on for everything else (Critique point 13). `tag`: `metadata.aster_line`.
    static func responseBody(instructions: String, noContext: Bool, tag: String?) -> [String: JSONValue] {
        var body: [String: JSONValue] = ["instructions": .string(instructions)]
        if noContext {
            body["input"] = .array([])
            body["tool_choice"] = "none"
        }
        if let tag { body["metadata"] = .object([metadataKey: .string(tag)]) }
        return body
    }

    /// s1025 r3 (unit fallback): the `response` object of the minimal context, the shape after a refused no-context
    /// create. The same exact-words instructions, and an `input` of one system message that carries them, so the model
    /// sees the line and none of the conversation (over the whole conversation it answered the previous ask instead);
    /// `tool_choice: "none"` on the response and the tag, as for no context.
    static func minimalContextBody(instructions: String, tag: String?) -> [String: JSONValue] {
        var body = responseBody(instructions: instructions, noContext: true, tag: tag)
        body["input"] = [["type": "message", "role": "system",
                          "content": [["type": "input_text", "text": .string(instructions)]]]]
        return body
    }

    /// MG2 (s1025 r3): `transform` over every text a scripted body carries to the model, with its redaction path: the
    /// instructions ("response") and each `input_text` of the minimal context's message ("response_input"). Nothing
    /// else changes (ToolRouter.redactSealed).
    static func mapTexts(_ body: [String: JSONValue],
                         _ transform: (_ text: String, _ path: String) -> String) -> [String: JSONValue] {
        var body = body
        if case .string(let text)? = body["instructions"] {
            body["instructions"] = .string(transform(text, "response"))
        }
        guard case .array(let items)? = body["input"] else { return body }
        body["input"] = .array(items.map { item in
            guard case .object(var message) = item, case .array(let parts)? = message["content"] else { return item }
            message["content"] = .array(parts.map { part in
                guard case .object(var fields) = part, fields["type"]?.stringValue == "input_text",
                      case .string(let text)? = fields["text"] else { return part }
                fields["text"] = .string(transform(text, "response_input"))
                return .object(fields)
            })
            return .object(message)
        })
        return body
    }
}

/// What this call learned about the scripted create shapes (Critique MUST-4). A refused shape falls back one step:
/// no context -> the minimal context (s1025 r3) -> the whole conversation, tagged -> today's create exactly (untagged:
/// the guard only logs). r2 fix (review #10, #12): only an `error` naming the create is a refusal (silence is a stalled
/// link), and the router starts every call afresh, so a wrong refusal costs one call, never the app run.
struct ScriptedCreateSupport: Equatable, Sendable {
    /// In fallback order (pinned by a test).
    enum Shape: String, Sendable, CaseIterable {
        case noContext = "no_context"
        /// s1025 r3: the same words, with one system message of them as the whole input
        /// (`ScriptedLine.minimalContextBody`).
        case minimalContext = "minimal_context"
        case tagged
        case legacy
    }

    private(set) var noContext = true
    private(set) var minimalContext = true
    private(set) var metadata = true

    init() {}

    /// A line that needs the conversation (the reconnect line) goes over it, whatever the call learned of the shapes
    /// without one.
    func shape(needsContext: Bool) -> Shape {
        if !needsContext, noContext { return .noContext }
        if !needsContext, minimalContext { return .minimalContext }
        return metadata ? .tagged : .legacy
    }

    /// s1025 r3 (unit fallback): the shape `line` goes in now; nil when this call has none left for it. A status line
    /// with exact words (lens lost, mic lost, a notice, a timeout, the research hand-back, a look line) is never sent
    /// over the whole conversation: there the model answered the previous ask and the guard cut it after 3-6 words, so
    /// the loss went unannounced (round 2's bench: the lens line said in 1/16 and 1/24 trials). Once no context and the
    /// minimal context were both refused it is dropped (`refused`); the phone's own lens or mic line keeps showing the
    /// state. Answer and ending lines, and the reconnect line (it needs the conversation), keep the whole conversation,
    /// tagged, and its guard.
    func shape(for line: OwedScriptedLine) -> Shape? {
        let shape = shape(needsContext: line.needsContext)
        guard line.lineClass == .status, !line.needsContext else { return shape }
        return shape == .noContext || shape == .minimalContext ? shape : nil
    }

    /// Whether a create of `shape` carries the tag.
    func tagged(_ shape: Shape) -> Bool { shape != .legacy && metadata }

    /// The server refused a create of `shape`: the next one falls back. False when there is nothing left (legacy).
    mutating func refused(_ shape: Shape) -> Bool {
        switch shape {
        case .noContext:
            noContext = false
            return true
        case .minimalContext:
            minimalContext = false
            return true
        case .tagged:
            metadata = false
            return true
        case .legacy:
            return false
        }
    }
}

/// The scripted create on its way, until its `response.created`, a rejection, a refusal or a stall.
struct ScriptedInFlight: Equatable, Sendable {
    let line: OwedScriptedLine
    let shape: ScriptedCreateSupport.Shape
    /// The `event_id` the phone gave the create (an `error` naming it is a refusal); nil = unknown.
    let eventId: String?
    let sentAt: Double

    /// No `response.created` after this long: the create stalled (r2 fix, review #10, #12: a stalled or dropped link,
    /// not a refusal): the tools come back and the line is owed again in the same shape [M].
    static let stallAfter: Double = ScriptedToolChoice.restoreAfter

    var key: String { ScriptedLine.tag(line.id) }
}

// MARK: - The guard (§1.3 item 4, Critique point 11)

enum ScriptedLineGuard {
    enum Verdict: Equatable, Sendable {
        /// Too few words to judge.
        case pending
        /// The reply follows the line so far.
        case ok
        /// The reply is something else, or runs on past the line.
        case diverged(words: Int)
    }

    /// Words the model may add after the line [M].
    static let extraWords = 3
    /// The reply's first content words that are compared with the line [M].
    static let startWords = 3
    /// The line's content words a match may hit (a light rephrasing passes) [M].
    static let lineHead = 5

    /// Words that never decide a match on their own: most lines and most off-script replies share them.
    static let stopwords: Set<String> = [
        "a", "an", "the", "i", "i'm", "i'll", "i've", "i'd", "you", "you're", "you'll", "your", "it", "it's", "its",
        "is", "are", "am", "was", "be", "to", "of", "in", "on", "at", "for", "and", "or", "but", "so", "that", "this",
        "with", "me", "my", "we", "do", "just", "now", "then", "there", "here", "oh", "ok", "okay", "um", "uh", "hmm",
        "well", "sure", "yes", "yeah", "right", "can", "will", "let", "let's",
    ]

    /// Lower-case words: letters, digits and apostrophes (curly apostrophes folded). With `completeOnly` a last word
    /// counts only once a separator follows it (the reply is still streaming).
    static func words(_ text: String, completeOnly: Bool) -> [String] {
        let folded = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
        var out: [String] = []
        var current = ""
        for scalar in folded.unicodeScalars {
            if CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar) || scalar == "'" {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                out.append(current)
                current = ""
            }
        }
        if !current.isEmpty, !completeOnly { out.append(current) }
        return out.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }.filter { !$0.isEmpty }
    }

    /// Content words, with a possessive or "is" contraction folded ("display's" -> "display").
    static func contentWords(_ words: [String]) -> [String] {
        words.filter { !stopwords.contains($0) }.map { $0.hasSuffix("'s") ? String($0.dropLast(2)) : $0 }
    }

    /// Diverged when the reply runs more than `extraWords` past the line, or when none of its first content words is
    /// among the line's first content words.
    static func verdict(expected: String, spoken: String, extraWords: Int = extraWords) -> Verdict {
        let line = words(expected, completeOnly: false)
        let said = words(spoken, completeOnly: true)
        if said.count > line.count + extraWords { return .diverged(words: said.count) }
        let lineContent = contentWords(line)
        guard !lineContent.isEmpty else { return said.isEmpty ? .pending : .ok }
        let need = min(startWords, lineContent.count)
        let saidContent = contentWords(said)
        guard saidContent.count >= need else { return .pending }
        let head = Set(lineContent.prefix(lineHead))
        return saidContent.prefix(need).contains(where: head.contains) ? .ok : .diverged(words: said.count)
    }
}
