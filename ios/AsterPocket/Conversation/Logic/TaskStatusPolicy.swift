// The one honest status line for search / research / look (BIG_ROUND_PLAN requirement 4, D9).
// Owner: V. Shape (`TaskStatusLine`) is coordinator-frozen in Shared/ExperienceTypes.swift.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). The lens note row
// (`LensFrames.taskStatusNote`) and the phone Home fact line (NowPresentation, owner U) both take
// their words from here, so the two surfaces never disagree.
//
// Words: three phases only (searching / done / failed), no percentages, no counts, no promises.
//   running   "Searching · trains to Leeds" · "Researching · …" · "Looking · the sign"
//   done      "Search done · trains to Leeds" · "Research done" · "Look done"
//   failed    "Search failed · trains to Leeds" (the problem card says why and offers Try again
//             only when `retryable`; the line itself never offers anything)
// The topic is dropped (never cut further) when the line would pass the 34-character meta budget.
// A terminal line stays `terminalLinger` seconds, then disappears; a cancelled task clears at once.

import Foundation

enum TaskStatusCopy {
    /// How long a done / failed line stays before it disappears (seconds): long enough for a glance
    /// after the answer starts, short enough not to sit on Home as stale news.
    static let terminalLinger: Double = 8
    /// Lens meta budget (`LensBudget.meta`), restated so this file stays independent of Lens/.
    static let maxCharacters = 34

    static func verb(_ kind: TaskStatusKind, _ phase: TaskStatusPhase) -> String {
        switch (kind, phase) {
        case (.search, .running): return "Searching"
        case (.research, .running): return "Researching"
        case (.look, .running): return "Looking"
        case (.search, .done): return "Search done"
        case (.research, .done): return "Research done"
        case (.look, .done): return "Look done"
        case (.search, .failed): return "Search failed"
        case (.research, .failed): return "Research failed"
        case (.look, .failed): return "Look failed"
        }
    }

    /// "Searching · trains to Leeds". Lens note row (<= 34 visible characters).
    static func lensText(_ line: TaskStatusLine) -> String {
        let head = verb(line.kind, line.phase)
        let topic = line.topic.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !topic.isEmpty else { return head }
        let full = head + " · " + topic
        return full.count <= maxCharacters ? full : head
    }

    /// The phone fact line: the same words as the lens (one source of truth).
    static func phoneText(_ line: TaskStatusLine) -> String { lensText(line) }

    /// Try again is offered only on a retryable failure (and only on the problem card / phone).
    static func offersTryAgain(_ line: TaskStatusLine) -> Bool {
        if case .failed(let retryable) = line.phase { return retryable }
        return false
    }

    /// Whether the line is still shown at `now` (monotonic seconds).
    static func isVisible(_ line: TaskStatusLine, now: Double) -> Bool {
        guard let ended = line.endedAt else { return true }
        return now - ended < terminalLinger
    }

    /// Lens glyph for the note row (phone may use its own symbol for the same phase).
    static func glyph(_ line: TaskStatusLine) -> LensGlyph {
        switch line.phase {
        case .running: return line.kind == .look ? .eye : .globeWesternHemisphere
        case .done: return .checkmarkCircle
        case .failed: return .exclamationTriangle
        }
    }
}

/// What a producer reports (ToolRouter for search / research, the look path for look).
enum TaskStatusEvent: Equatable, Sendable {
    case started(id: String, kind: TaskStatusKind, topic: String, at: Double)
    case finished(id: String, at: Double)
    case failed(id: String, retryable: Bool, at: Double)
    /// Cancelled by the wearer, superseded, or the session ended: the line goes at once.
    case cancelled(id: String)
    /// Session end: whatever line is up goes.
    case reset
}

extension TaskStatusEvent {
    /// A failed search / research: Try again exactly where `SearchFailureCopy.retryable` says a
    /// retry can help (the problem card and the status line never disagree).
    static func searchFailed(id: String, code: String, lane: SearchLane, at: Double) -> TaskStatusEvent {
        .failed(id: id, retryable: SearchFailureCopy.forCode(code, lane: lane).retryable, at: at)
    }

    /// A look failure: retryable exactly when its problem card offers Try again (LookProblems).
    static func lookFailed(id: String, failure: CameraFailure, at: Double) -> TaskStatusEvent {
        if case .card(_, _, _, true) = LookProblems.forFailure(failure).lens { return .failed(id: id, retryable: true, at: at) }
        return .failed(id: id, retryable: false, at: at)
    }
}

/// One line at a time; a newer task replaces an older one. A late event for a task that is no
/// longer the line's own is ignored, so a finished quick check cannot overwrite a running research
/// line that started after it.
enum TaskStatusReducer {
    /// Topic budget so "Searching · <topic>" fits the lens: 34 − "Researching · " (14) = 20.
    static let topicLimit = 20

    static func apply(_ event: TaskStatusEvent, to current: TaskStatusLine?) -> TaskStatusLine? {
        switch event {
        case .reset:
            return nil
        case .started(let id, let kind, let topic, let at):
            return TaskStatusLine(id: id, kind: kind, phase: .running, topic: cutTopic(topic), startedAt: at, endedAt: nil)
        case .finished(let id, let at):
            guard var line = current, line.id == id, !line.isTerminal else { return current }
            line.phase = .done
            line.endedAt = at
            return line
        case .failed(let id, let retryable, let at):
            guard var line = current, line.id == id, !line.isTerminal else { return current }
            line.phase = .failed(retryable: retryable)
            line.endedAt = at
            return line
        case .cancelled(let id):
            guard let line = current, line.id == id else { return current }
            return nil
        }
    }

    /// <= 20 visible characters at a word boundary, never mid-word; "" when the first word is longer.
    static func cutTopic(_ topic: String) -> String {
        let words = topic.split(whereSeparator: \.isWhitespace).map(String.init)
        var out = ""
        for w in words {
            let next = out.isEmpty ? w : out + " " + w
            if next.count > topicLimit { break }
            out = next
        }
        return out
    }
}

// MARK: - Patch A2 X2: live progress on the work banner (PATCH_A2_PLAN P4)
//
// More has to show on the lens while a complex request runs. The work
// banner names what Aster is doing, FACTS ONLY: never an invented count, percentage or promise.
//   quick       "Searching · Pret menu" -> (8 s) "Still checking · Pret menu"
//   several     "Searching · Costa · 2 in" (results already in hand) -> "Comparing 3 results" only once
//               >= 2 results are in and the model is answering
//   research    stage thinking -> "Working · <topic>", searching -> "Reading sources · <topic>",
//               calculating -> "Checking the maths"
//   so far      the latest finished sentence of the research text as <= 2 lines under "So far"; it
//               replaces the previous one (never appended), at most once per 3 s
// Stability (STABILITY_SPEC, Patch A1 governor): the repaint governor sends banner phase changes at
// most once per 2 s (latest wins, `LensChange.phase`); mic truth and Stop still go at once; the result
// card replaces the banner in one send (`replacingWork`).

/// What the work banner says. `text` fits the banner's one icon row (`LensBudget.workingText`).
enum ProgressPhase: Equatable, Sendable {
    /// `inHand` results already in for a several-search turn (0 = do not show a count).
    case searching(topic: String, inHand: Int)
    case stillChecking(topic: String)
    case comparing(count: Int)
    case working(topic: String)
    case readingSources(topic: String)
    case checkingMaths

    /// Banner text: the topic is cut at a word or dropped, never the phase words or the count.
    var text: String {
        switch self {
        case .searching(let topic, let inHand):
            return ProgressCopy.line("Searching", topic: topic, tail: inHand > 0 ? "\(inHand) in" : nil)
        case .stillChecking(let topic): return ProgressCopy.line("Still checking", topic: topic, tail: nil)
        case .comparing(let count): return "Comparing \(count) results"
        case .working(let topic): return ProgressCopy.line("Working", topic: topic, tail: nil)
        case .readingSources(let topic): return ProgressCopy.line("Reading sources", topic: topic, tail: nil)
        case .checkingMaths: return "Checking the maths"
        }
    }

    /// Research stream `status.stage` -> phase; an unknown stage changes nothing (nil).
    static func research(stage: String, topic: String) -> ProgressPhase? {
        switch stage.lowercased() {
        case "thinking": return .working(topic: topic)
        case "searching": return .readingSources(topic: topic)
        case "calculating": return .checkingMaths
        default: return nil
        }
    }

    /// The quick lane's phase: a count only for a several-search turn with results in hand, then
    /// "Still checking" from `stillCheckingAfter` (the 8 s mark of the existing spoken note).
    static func quick(topic: String, elapsed: Double, inHand: Int, total: Int,
                      stillCheckingAfter: Double = ProgressCopy.stillCheckingAfter) -> ProgressPhase {
        if total >= 2, inHand >= 1 { return .searching(topic: topic, inHand: min(inHand, total)) }
        if elapsed >= stillCheckingAfter { return .stillChecking(topic: topic) }
        return .searching(topic: topic, inHand: 0)
    }

    /// "Comparing N results" needs at least two results in hand.
    static func comparing(resultsInHand: Int) -> ProgressPhase? {
        resultsInHand >= 2 ? .comparing(count: resultsInHand) : nil
    }
}

enum ProgressCopy {
    /// The banner row (icon + body), restated from `LensBudget.workingText`.
    static let limit = 24
    static let stillCheckingAfter: Double = QuickDeadline.stillCheckingAfter
    /// The so-far block: <= 2 lines of <= 26 (`LensBudget.line`), at most once per 3 s.
    static let soFarLineLimit = 26
    static let soFarInterval: Double = 3
    static let soFarHeading = "So far"
    /// A sentence shorter than this is not worth a repaint ("OK.").
    static let minSentence = 12
    /// Research text kept for the so-far scan (the stream can be long).
    static let maxBuffer = 4_000

    /// The banner row: <= `limit` characters AND one body row after the icon in the active width table
    /// (STABILITY_SPEC §4.4), so the phone never has to ellipsize the phase words.
    static func bannerFits(_ text: String) -> Bool {
        text.count <= limit && LensWidthTable.current.fits(text, .body, in: LensWidthTable.noteWidth)
    }

    /// One "So far" body line inside the plate.
    static func plateLineFits(_ text: String) -> Bool {
        text.count <= soFarLineLimit && LensWidthTable.current.fits(text, .body, in: LensWidthTable.plateWidth)
    }

    /// "Head · topic · tail" that fits the banner row: the topic is cut at a word boundary, or dropped;
    /// the head and the tail (a count) are never cut.
    static func line(_ head: String, topic: String, tail: String?, fits: (String) -> Bool = bannerFits) -> String {
        let words = topic.split(whereSeparator: \.isWhitespace).map(String.init)
        let suffix = tail.map { " · " + $0 } ?? ""
        var n = words.count
        while n > 0 {
            let candidate = head + " · " + words.prefix(n).joined(separator: " ") + suffix
            if fits(candidate) { return candidate }
            n -= 1
        }
        return head + suffix
    }

    /// The latest finished sentence in the research text (ends with . ! ? and is followed by a space,
    /// a newline or the end of a line break), cleaned; nil while none is finished.
    static func latestFinishedSentence(_ text: String) -> String? {
        let chars = Array(text.suffix(maxBuffer))
        var sentences: [String] = []
        var current = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            current.append(c)
            let isEnd = c == "." || c == "!" || c == "?"
            let followed = i + 1 < chars.count && (chars[i + 1] == " " || chars[i + 1] == "\n")
            // A decimal point ("4.50") or an abbreviation without a following space is not an end.
            if (isEnd && followed) || c == "\n" {
                let s = current.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if s.count >= minSentence, s.last.map({ ".!?".contains($0) }) == true { sentences.append(s) }
                current = ""
            }
            i += 1
        }
        return sentences.last
    }

    /// <= 2 fragment lines of the sentence (word boundaries, each fitting one plate row); the second
    /// ends with "…" when the sentence goes on.
    static func soFarLines(_ sentence: String, fits: (String) -> Bool = plateLineFits) -> [String] {
        var lines = [""]
        var cut = false
        for w in sentence.split(whereSeparator: \.isWhitespace).map(String.init) {
            var word = w
            while !fits(word), word.count > 1 { word = String(word.dropLast(2)) + "…" }
            let current = lines[lines.count - 1]
            let next = current.isEmpty ? word : current + " " + word
            if fits(next) { lines[lines.count - 1] = next; continue }
            if lines.count == 2 { cut = true; break }
            lines.append(word)
        }
        if cut, var last = lines.last {
            while !fits(last + "…"), !last.isEmpty {
                if let space = last.lastIndex(of: " ") { last = String(last[..<space]) } else { last = String(last.dropLast()) }
            }
            lines[lines.count - 1] = last.hasSuffix("…") ? last : last + "…"
        }
        return lines.filter { !$0.isEmpty }
    }
}

/// The so-far block's own clock (P4): replace, never append, at most once per `soFarInterval`.
struct SoFarBook: Equatable, Sendable {
    private(set) var buffer = ""
    private(set) var lines: [String] = []
    private(set) var shownAt: Double?

    /// Adds research text; returns the new lines when they should replace the shown ones now.
    mutating func add(_ delta: String, now: Double) -> [String]? {
        buffer += delta
        if buffer.count > ProgressCopy.maxBuffer { buffer = String(buffer.suffix(ProgressCopy.maxBuffer)) }
        if let at = shownAt, now - at < ProgressCopy.soFarInterval { return nil }
        guard let sentence = ProgressCopy.latestFinishedSentence(buffer) else { return nil }
        let next = ProgressCopy.soFarLines(sentence)
        guard !next.isEmpty, next != lines else { return nil }
        lines = next
        shownAt = now
        return next
    }
}

// MARK: - Patch M4: the working state names the task, never the query (docs/visuals-m4/SPEC.md §5, §1 W1-W2)
//
// runN2: "Checking <query>" on 8 progress frames and the query again as `tasks` on 9 answer and listening frames
// after the search was done. From M4 the banner says what Aster is
// doing plus the tool's own short `label` argument (<= 20 characters, "Pret prices", "Flights LHR→LIS"), or the verb
// alone ("Searching", "Reading sources", "Finding a picture"). The phase's `topic` (the model's search query) is
// never drawn on the lens; `ProgressPhase.text` keeps it for the phone and the logs' keys only.

extension ProgressPhase {
    /// The phase words without any topic: "Searching", "Still checking", "Working", "Reading sources".
    var head: String {
        switch self {
        case .searching: return "Searching"
        case .stillChecking: return "Still checking"
        case .comparing(let count): return "Comparing \(count) results"
        case .working: return "Working"
        case .readingSources: return "Reading sources"
        case .checkingMaths: return "Checking the maths"
        }
    }

    /// The count a several-search turn shows ("2 in"); nil otherwise.
    var tail: String? {
        if case .searching(_, let inHand) = self, inHand > 0 { return "\(inHand) in" }
        return nil
    }

    /// The banner on the lens: "Searching · Pret prices" with the task label, "Searching" without one. The label is
    /// cut at a word or dropped to fit the banner row; the head and the count never are.
    func lensText(label: String?) -> String {
        switch self {
        case .comparing, .checkingMaths: return head
        // The label is already <= 20 characters: it is kept whole here (the v2 banner wraps to 2 lines; the v1 plate
        // fits its own row, LensFrames.working).
        default: return ProgressCopy.line(head, topic: ProgressCopy.taskLabel(label) ?? "", tail: tail, fits: { _ in true })
        }
    }
}

extension ProgressCopy {
    /// The tool's `label` argument cleaned for the lens: whitespace collapsed, at most `VisualLimits.taskLabel` (20)
    /// characters cut at a word; nil when empty. Never a query: the voice model writes it as a label.
    static func taskLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let words = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        var out = ""
        for w in words {
            let next = out.isEmpty ? w : out + " " + w
            if next.count > VisualLimits.taskLabel { break }
            out = next
        }
        return out.isEmpty ? nil : out
    }

    /// The verb a lane shows with no phase yet (SPEC §5: "a verb by tool … with no topic").
    static func verb(lane: TaskStatusKind?) -> String {
        switch lane {
        case .research?: return "Reading sources"
        case .look?: return "Looking"
        case .search?, nil: return "Searching"
        }
    }

    /// "Searching · Pret prices" / "Searching": the banner without a phase.
    static func banner(lane: TaskStatusKind?, label: String?) -> String {
        line(verb(lane: lane), topic: taskLabel(label) ?? "", tail: nil, fits: { _ in true })
    }
}
