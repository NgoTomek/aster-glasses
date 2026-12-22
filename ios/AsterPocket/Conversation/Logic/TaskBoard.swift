// Build B task board (docs/BUILD_B_PLAN.md §3.2-§3.4; TASKS_RESEARCH_MEETINGS_SPEC Part A). Owner: T.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Replaces the Build A single
// `TaskStatusReducer` line: up to `TaskLimits.maxRunning` tasks of any kind run at once, a new task
// never cancels an older one (the look keeps its single camera lane), numbers restart at 1 per
// conversation and survive a Realtime renewal (make-before-break or the old-server fallback). A number is
// always 1-99, the only numbers the task tools take (`newNumber`).
//
// One board feeds three surfaces that must never disagree: the lens Activity panel and its card-frame
// summary note (`TaskCopy`), the phone Now list (`TaskCopy.phoneRow`) and the model's "Tasks" context
// lines (`TaskLines`). Titles and queries live in RAM only; nothing here is logged or written to disk.
// Nothing here is hardware-verified; [HW H1] marks lens-fit constants.

import Foundation

/// One task's state as `TaskBoard.signature` spells it: "r" + its hint (+ ":" + a job's note) while it runs, "d" done,
/// "g" done and given (opened), "f" failed, "c" cancelled.
struct TaskStateCode: Equatable, Sendable {
    var number: Int
    var code: String

    static let done = "d"
    static let given = "g"

    var isRunning: Bool { code.hasPrefix("r") }
}

struct TaskBoard: Equatable, Sendable {
    /// Start order.
    private(set) var items: [TaskItem] = []
    /// The number the next started task gets (1, 2, 3… within one conversation).
    private(set) var nextNumber = 1
    /// The latest time an event carried (the `opened` event has none: its linger counts from here).
    private(set) var clock: Double = 0
    /// When each task was opened (the 60 s linger after Open).
    private var openedAt: [String: Double] = [:]
    /// Numbers whose task left the board after its linger (`task_result` answers "expired").
    private(set) var expiredNumbers: Set<Int> = []

    /// A cancelled line leaves the panel at once; the board keeps it this long so "cancel the first
    /// one" twice says "not running" instead of "no such task".
    static let cancelledLinger: Double = 60

    init() {}

    /// Applies one producer event. A late event for an unknown id, or a terminal event for a task
    /// that is already terminal, is ignored. Admission (`admits`) is the producer's check, not this.
    func apply(_ event: TaskEvent) -> TaskBoard {
        var b = self
        switch event {
        case .started(let id, let kind, let query, let at, let promotedFrom):
            b.clock = max(b.clock, at)
            guard b.task(id: id) == nil else { return self }
            let cleaned = query.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            // A slow quick check promoted to a longer look keeps its line and its number (spec §10.2
            // "same task number"): the running quick item is replaced in place.
            if let from = promotedFrom, let i = b.index(from) {
                let old = b.items[i]
                b.openedAt[from] = nil
                b.items[i] = TaskItem(id: id, number: old.number, kind: kind, title: old.title, query: old.query,
                                      state: .running, hint: Self.startHint(kind), startedAt: old.startedAt,
                                      promotedFrom: from)
                return b
            }
            // Patch M4 (SPEC §3.7 W4, §5): the lens / phone title is the tool's `label` (`labelled(_:label:)`) or the
            // kind word; never the query (the query stays for the model's Tasks lines only).
            let number = b.newNumber(taken: Set(b.items.map(\.number)), next: b.nextNumber)
            let item = TaskItem(id: id, number: number, kind: kind, title: TaskTitle.kindWord(kind),
                                query: String(cleaned.prefix(TaskLines.queryCharacters)), state: .running,
                                hint: Self.startHint(kind), startedAt: at, promotedFrom: promotedFrom)
            b.items.append(item)
            if number == b.nextNumber { b.nextNumber += 1 }
        case .hint(let id, let hint):
            guard let i = b.index(id), b.items[i].isRunning else { return self }
            b.items[i].hint = hint
        case .finished(let id, let result, let at):
            b.clock = max(b.clock, at)
            guard let i = b.index(id), b.items[i].isRunning else { return self }
            b.items[i].state = .done
            b.items[i].finishedAt = at
            b.items[i].resultRef = result
            b.items[i].hint = .none
        case .failed(let id, let code, let retryable, let at):
            b.clock = max(b.clock, at)
            guard let i = b.index(id), b.items[i].isRunning else { return self }
            b.items[i].state = .failed(code: code, retryable: retryable)
            b.items[i].finishedAt = at
            b.items[i].hint = .none
        case .cancelled(let id, let reason, let at):
            b.clock = max(b.clock, at)
            guard let i = b.index(id), b.items[i].isRunning else { return self }
            b.items[i].state = .cancelled(reason)
            b.items[i].finishedAt = at
            b.items[i].hint = .none
        case .opened(let id):
            guard let i = b.index(id), !b.items[i].opened else { return self }
            b.items[i].opened = true
            b.openedAt[id] = b.clock
        case .tick(let at):
            b.clock = max(b.clock, at)
            b.sweep(now: b.clock)
        case .reset:
            return keptAtReset()
        }
        return b
    }

    var running: [TaskItem] { items.filter(\.isRunning) }

    /// Patch M4 (BUILD_PLAN P2 item 4): the task's title becomes the model's `label` ("Pret prices"), cleaned by
    /// `TaskLabel.clean`. A missing or unusable label leaves the kind word. Unknown ids change nothing.
    func labelled(_ id: String, label: String?) -> TaskBoard {
        guard let clean = TaskLabel.clean(label), let i = index(id) else { return self }
        var b = self
        b.items[i].title = clean
        return b
    }

    /// Whether a new task of `kind` may start now (`TaskLimits.maxRunning`, all kinds together). A new
    /// look replaces a running look (one camera), so it is admitted whenever a look is running. A memo
    /// is the wearer's deliberate act and is never refused here (its own preflight decides).
    /// Wave 2 cloud bridge (design §5.3): machine jobs run in the cloud, so running jobs never count and a job is never
    /// refused here (the server caps open jobs at 5 and the machine runs 3 at once).
    func admits(_ kind: TaskKind) -> Bool {
        let live = running.filter { $0.kind != .job }
        if kind == .memo || kind == .job { return true }
        if kind == .look, live.contains(where: { $0.kind == .look }) { return true }
        return live.count < TaskLimits.maxRunning
    }

    /// "the second one" -> number 2.
    func task(number: Int) -> TaskItem? { items.first { $0.number == number } }

    func task(id: String) -> TaskItem? { items.first { $0.id == id } }

    /// Lines the wearer can see (panel, phone): never a cancelled task, never a done task already opened.
    var visible: [TaskItem] {
        items.filter { item in
            switch item.state {
            case .running, .failed: return true
            case .done: return !item.opened
            case .cancelled: return false
            }
        }
    }

    /// The newest done task the wearer has not opened (the lens `Open` target).
    var newestUnopened: TaskItem? {
        items.filter { $0.state == .done && !$0.opened }.max { ($0.finishedAt ?? 0) < ($1.finishedAt ?? 0) }
    }

    /// Build B review fix: the newest done, unopened task whose result has a card (lens Open target).
    var newestOpenable: TaskItem? {
        items.filter { $0.state == .done && !$0.opened && $0.resultRef?.showable == true }
            .max { ($0.finishedAt ?? 0) < ($1.finishedAt ?? 0) }
    }

    /// Board identity for change detection (context key, phone refresh): ids, states and opened flags,
    /// never times or text. Wave 2 cloud bridge: a running job's note too, so a change of its Tasks line refreshes the
    /// model's context; its panel tail (`detail`) does not.
    var signature: String {
        stateCodes.map { "\($0.number)\($0.code)" }.joined(separator: ",")
    }

    /// Each task's number and state as `signature` spells them (Responsive round, fast-reply fix-up: the context send
    /// tells what ended from what is news, `ContextSendRule.onlyEnded`).
    var stateCodes: [TaskStateCode] {
        items.map { item in
            let state: String
            switch item.state {
            case .running: state = "r" + item.hint.rawValue + (item.jobNote.map { ":" + $0.rawValue } ?? "")
            case .done: state = item.opened ? TaskStateCode.given : TaskStateCode.done
            case .failed: state = "f"
            case .cancelled: state = "c"
            }
            return TaskStateCode(number: item.number, code: state)
        }
    }

    // MARK: Wave 2 cloud bridge: machine jobs (design §5.3; critique B7, S10)

    /// What the hands coordinator shows for a running machine job: its panel tail (`detail`, cleaned and cut at a word to
    /// `TaskLimits.jobDetailMaxCharacters`; nil when no whole word fits) and its Tasks-line state (`jobNote`, whose hint
    /// the item takes, so the two never disagree). Anything but a running job is left unchanged.
    func noted(_ id: String, detail: String?, jobNote: TaskJobNote) -> TaskBoard {
        guard let i = index(id), items[i].kind == .job, items[i].isRunning else { return self }
        var b = self
        let fitted = detail.map { HandsLensCopy.fitWords(LensText.clean($0), limit: TaskLimits.jobDetailMaxCharacters) }
        b.items[i].detail = fitted?.isEmpty == false ? fitted : nil
        b.items[i].jobNote = jobNote
        b.items[i].hint = jobNote.hint
        return b
    }

    /// Crit S10: a conversation start re-seeds the machine jobs the phone holds (open jobs, and results not given yet)
    /// that the board does not list. Only `.job` items are taken, each id once, in start order. A job keeps its number
    /// when that number is 1-99, not on the board, not expired in this conversation and not claimed by an earlier seed;
    /// otherwise (0: a job the board never numbered) it gets a new number after the highest (`newNumber`: past 99, the
    /// lowest free one). Numbering then continues after the highest. Times are board times (monotonic seconds): a done
    /// job lingers `TaskLimits.doneUnopenedLinger` from its `finishedAt`.
    func seeded(jobs: [TaskItem]) -> TaskBoard {
        var b = self
        var seen = Set(items.map(\.id))
        let fresh = jobs.filter { $0.kind == .job && seen.insert($0.id).inserted }
            .sorted { ($0.startedAt, $0.number) < ($1.startedAt, $1.number) }
        guard !fresh.isEmpty else { return self }
        var taken = Set(items.map(\.number))
        var keeps: [Bool] = []
        for job in fresh {
            let keep = (1...99).contains(job.number) && !taken.contains(job.number) && !expiredNumbers.contains(job.number)
            if keep { taken.insert(job.number) }
            keeps.append(keep)
        }
        var next = max(nextNumber, (taken.max() ?? 0) + 1)
        for (job, keep) in zip(fresh, keeps) {
            var item = job
            if !keep {
                let number = newNumber(taken: taken, next: next)
                item = TaskItem(id: job.id, number: number, kind: .job, title: job.title, query: job.query, state: job.state,
                                hint: job.hint, startedAt: job.startedAt, finishedAt: job.finishedAt,
                                resultRef: job.resultRef, opened: job.opened, promotedFrom: nil, detail: job.detail,
                                jobNote: job.jobNote)
                taken.insert(number)
                if number == next { next += 1 }
            }
            let at = b.items.lastIndex { $0.startedAt <= item.startedAt }.map { $0 + 1 } ?? 0
            b.items.insert(item, at: at)
        }
        b.nextNumber = next
        return b
    }

    /// Wave 2 cloud bridge (design §5.11): the machine switched off takes its job lines off the board (their Cancel, Open
    /// and task_result would reach the server). Numbers are not reused (the next task still counts on), and a later
    /// `seeded(jobs:)` brings a job back with its number when it is free.
    func removing(ids: Set<String>) -> TaskBoard {
        guard items.contains(where: { ids.contains($0.id) }) else { return self }
        var b = self
        b.items.removeAll { ids.contains($0.id) }
        for id in ids { b.openedAt[id] = nil }
        return b
    }

    /// Crit S10 (`.reset`): machine jobs live in the cloud, so a new conversation keeps every running job and every job
    /// done, not opened and finished under `TaskLimits.doneUnopenedLinger` ago, with its id and number: the history
    /// track then never logs a false "Stopped" after a reconnect's cancelAll. Numbering continues after the highest kept
    /// number (never renumbered). With no job to keep, the board empties and numbers restart at 1, as before.
    private func keptAtReset() -> TaskBoard {
        let kept = items.filter { item in
            guard item.kind == .job else { return false }
            switch item.state {
            case .running: return true
            case .done: return !item.opened && clock - (item.finishedAt ?? clock) < TaskLimits.doneUnopenedLinger
            case .failed, .cancelled: return false
            }
        }
        guard let highest = kept.map(\.number).max() else { return TaskBoard() }
        var b = TaskBoard()
        b.items = kept
        b.nextNumber = highest + 1
        b.clock = clock
        return b
    }

    // MARK: Private

    private func index(_ id: String) -> Int? { items.firstIndex { $0.id == id } }

    /// The number a new task (or a seed that cannot keep its own) gets: `next` while it is 1-99 and free, the only numbers
    /// the task tools take (TaskToolOutput.number, and the server's tool schemas); past 99 (numbers kept across resets,
    /// a long conversation), the lowest number not on the board and not expired in this conversation, else the lowest not
    /// on the board.
    private func newNumber(taken: Set<Int>, next: Int) -> Int {
        if (1...99).contains(next), !taken.contains(next) { return next }
        if let free = (1...99).first(where: { !taken.contains($0) && !expiredNumbers.contains($0) }) { return free }
        return (1...99).first { !taken.contains($0) } ?? next
    }

    private static func startHint(_ kind: TaskKind) -> TaskHint {
        switch kind {
        case .quick, .longerLook: return .searching
        case .look: return .looking
        case .memo: return .recording
        case .job: return .none
        }
    }

    /// Retention (spec §1.1): done + opened 60 s after Open; done unopened 10 min after it finished;
    /// failed 30 s; cancelled at once on every surface (kept `cancelledLinger` for number lookups).
    private mutating func sweep(now: Double) {
        let gone = items.filter { item in
            guard let ended = item.finishedAt else { return false }
            switch item.state {
            case .running: return false
            case .done:
                if item.opened, let at = openedAt[item.id] { return now - at >= TaskLimits.doneOpenedLinger }
                return now - ended >= TaskLimits.doneUnopenedLinger
            case .failed: return now - ended >= TaskLimits.failedLinger
            case .cancelled: return now - ended >= Self.cancelledLinger
            }
        }
        guard !gone.isEmpty else { return }
        let ids = Set(gone.map(\.id))
        for item in gone {
            expiredNumbers.insert(item.number)
            openedAt[item.id] = nil
        }
        items.removeAll { ids.contains($0.id) }
    }
}

/// Patch M4 (SPEC §3.5, §5): the optional `label` argument of `quick_search` / `research` ("Pret prices",
/// "Flights LHR→LIS"): the lens task label. Plain words, <= `VisualLimits.taskLabel` characters (cut at a word),
/// at least one letter, no URL or domain, never a filler opener. nil = no label (the kind word / tool verb is shown).
enum TaskLabel {
    static func clean(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let c = LensText.clean(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty, c.contains(where: \.isLetter), !c.contains("://"), !LensText.stripDomains(c).removed,
              !PointsRules.isFiller(c),
              let fit = LensText.fit(c, limit: VisualLimits.taskLabel), !fit.text.isEmpty else { return nil }
        return fit.text
    }

    /// The `label` argument of a tool call's JSON arguments, cleaned (nil when absent or unusable).
    static func from(arguments: String) -> String? {
        clean(JSONValue.decode(Data(arguments.utf8))?["label"]?.stringValue)
    }
}

/// Lens title (<= `TaskLimits.titleMaxCharacters`, word boundary, never mid-word; spec §1.2). Owner T.
/// Patch M4: no longer used for board titles (they are the tool label or `kindWord`); kept for callers and tests.
enum TaskTitle {
    /// Leading filler, dropped (case-insensitive, repeatedly). Multi-word fillers are listed as phrases.
    static let fillers: [[String]] = [
        ["look", "into"], ["how", "much"], ["can", "you"], ["could", "you"], ["please"],
        ["what"], ["what's"], ["whats"], ["is"], ["are"], ["the"], ["a"], ["an"], ["find"], ["research"],
        ["check"], ["compare"], ["when"], ["tell", "me"],
    ]
    /// Trailing words removed after the cut (they read as unfinished).
    static let trailingStopWords: Set<String> = ["on", "to", "for", "of", "and", "in", "at", "the", "under", "a", "with",
                                                 "from", "or", "by"]

    static func make(_ query: String, kind: TaskKind) -> String {
        var words = query.split(whereSeparator: \.isWhitespace).map { word -> String in
            String(word).trimmingCharacters(in: CharacterSet(charactersIn: "?!.,;:\"'“”‘’()"))
        }.filter { !$0.isEmpty }
        var dropped = true
        while dropped {
            dropped = false
            for filler in fillers where words.count > filler.count
                && zip(words, filler).allSatisfy({ $0.0.lowercased() == $0.1 }) {
                words.removeFirst(filler.count)
                dropped = true
                break
            }
        }
        guard let first = words.first, first.count <= TaskLimits.titleMaxCharacters else { return kindWord(kind) }
        var kept: [String] = [first]
        var length = first.count
        for word in words.dropFirst() {
            guard length + 1 + word.count <= TaskLimits.titleMaxCharacters else { break }
            kept.append(word)
            length += 1 + word.count
        }
        while kept.count > 1, let last = kept.last, trailingStopWords.contains(last.lowercased()) { kept.removeLast() }
        let title = kept.joined(separator: " ")
        return title.prefix(1).uppercased() + title.dropFirst()
    }

    static func kindWord(_ kind: TaskKind) -> String {
        switch kind {
        case .quick: return "Quick check"
        case .longerLook: return "Longer look"
        case .look: return "Look"
        case .memo: return "Voice memo"
        case .job: return "Machine job"
        }
    }
}

/// The words for the panel, the card-frame summary note, the phone rows and the Live Activity line
/// (one source, so lens and phone never disagree). Owner T. Lens rules: BUILD_B_PLAN §3.4.
enum TaskCopy {
    /// Whole minutes from 1 min; nothing under a minute (no progress refresh, STABILITY_SPEC).
    static func elapsedTail(_ seconds: Double) -> String? {
        let minutes = Int(max(0, seconds) / 60)
        return minutes >= 1 ? "\(minutes)m" : nil
    }

    static func glyph(_ item: TaskItem) -> LensGlyph {
        switch item.state {
        case .done: return .checkmarkCircle
        case .failed: return .exclamationTriangle
        case .running, .cancelled:
            switch item.kind {
            case .look: return .eye
            case .memo: return .speechBubble   // the recording state's glyph (StateWord.recording)
            case .quick, .longerLook: return .globeWesternHemisphere
            // Wave 2 cloud bridge (design §1.9): a web task's globe; a job that needs the wearer is marked.
            case .job: return item.isRunning && item.hint == .needsYou ? .exclamationCircle : .globeWesternHemisphere
            }
        }
    }

    /// The memo line's title: Build A's REC rule (the dot is text, as on the REC note) [HW H1].
    static let memoRecordingTitle = "\u{25CF} REC \u{00B7} Voice memo"
    static let memoTitle = "Voice memo"

    /// The tail word on the lens (nil = none). Running: coarse elapsed; quick from 8 s "still checking";
    /// a memo after stop "writing notes"; failed "failed"; done nothing.
    static func tail(_ item: TaskItem, now: Double) -> String? {
        switch item.state {
        case .running:
            // Wave 2 cloud bridge (design §5.3): a machine job's own tail ("£84 so far"), else the elapsed minutes.
            if item.kind == .job { return item.detail ?? elapsedTail(now - item.startedAt) }
            switch item.hint {
            case .stillChecking: return "still checking"
            case .writingNotes: return "writing notes"
            default: break
            }
            if item.kind == .memo || item.kind == .look { return nil }
            return elapsedTail(now - item.startedAt)
        case .failed: return "failed"
        case .done, .cancelled: return nil
        }
    }

    static func title(_ item: TaskItem) -> String {
        guard item.kind == .memo else { return item.title }
        if item.isRunning, item.hint == .recording { return memoRecordingTitle }
        return memoTitle
    }

    /// Panel order (§3.4): the memo first; running oldest first; done unopened newest first; failed newest first.
    static func ordered(_ items: [TaskItem]) -> [TaskItem] {
        let visible = items.filter { item in
            switch item.state {
            case .running, .failed: return true
            case .done: return !item.opened
            case .cancelled: return false
            }
        }
        let memo = visible.filter { $0.kind == .memo && $0.isRunning }
        let running = visible.filter { $0.isRunning && $0.kind != .memo }.sorted { $0.number < $1.number }
        let done = visible.filter { $0.state == .done }.sorted { ($0.finishedAt ?? 0, $0.number) > ($1.finishedAt ?? 0, $1.number) }
        let failed = visible.filter { if case .failed = $0.state { return true }; return false }
            .sorted { ($0.finishedAt ?? 0, $0.number) > ($1.finishedAt ?? 0, $1.number) }
        return memo + running + done + failed
    }

    /// Up to `TaskLimits.panelLines` panel lines (spec §2.2 order and grammar). The third line carries
    /// " · +N" when more exist (its own tail dropped).
    static func panelLines(_ items: [TaskItem], now: Double, maxLines: Int = TaskLimits.panelLines) -> [ActivityLine] {
        let ordered = ordered(items)
        guard !ordered.isEmpty, maxLines > 0 else { return [] }
        let shown = Array(ordered.prefix(maxLines))
        let hidden = ordered.count - shown.count
        return shown.enumerated().map { index, item in
            let tail = hidden > 0 && index == shown.count - 1 ? "+\(hidden)" : tail(item, now: now)
            return ActivityLine(taskId: item.id, glyph: glyph(item), text: line(title: title(item), tail: tail))
        }
    }

    /// "<title> · <tail>" in `TaskLimits.lineMaxCharacters`: the tail goes first, then the title is cut at
    /// a word boundary (never mid-word). A "+N" tail is kept (the title is cut for it instead).
    static func line(title: String, tail: String?) -> String {
        let limit = TaskLimits.lineMaxCharacters
        if let tail {
            let full = title + " \u{00B7} " + tail
            if full.count <= limit { return full }
            if tail.hasPrefix("+") {
                let room = limit - tail.count - 3
                let cut = cutAtWord(title, limit: room)
                return cut.isEmpty ? tail : cut + " \u{00B7} " + tail
            }
        }
        return title.count <= limit ? title : cutAtWord(title, limit: limit)
    }

    static func cutAtWord(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        var out = ""
        for word in text.split(separator: " ") {
            let next = out.isEmpty ? String(word) : out + " " + word
            if next.count > limit { break }
            out = next
        }
        return out
    }

    /// The card-frame summary note text: "2 running · 1 ready" (glyph from `summaryGlyph`), <= 34,
    /// parts dropped right to left. nil when nothing is running or ready.
    static func summaryNote(_ items: [TaskItem], now: Double) -> String? {
        let running = items.filter { $0.isRunning && $0.kind != .memo }.count
        let ready = items.filter { $0.state == .done && !$0.opened }.count
        var parts: [String] = []
        if running > 0 { parts.append("\(running) running") }
        if ready > 0 { parts.append("\(ready) ready") }
        while !parts.isEmpty, parts.joined(separator: " \u{00B7} ").count > TaskLimits.lineMaxCharacters { parts.removeLast() }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }

    static func summaryGlyph(_ items: [TaskItem]) -> LensGlyph {
        items.contains { $0.isRunning && $0.kind != .memo } ? .globeWesternHemisphere : .checkmarkCircle
    }

    // MARK: Phone (Now list) and Live Activity

    /// One row of the phone's Now list. The phone may tick seconds (no flicker constraint there).
    struct PhoneRow: Equatable, Sendable, Identifiable {
        enum Action: String, Equatable, Sendable { case cancel, open, tryAgain }
        let id: String
        let number: Int
        /// SF Symbol name.
        let symbol: String
        let title: String
        let state: String
        let elapsed: String?
        let actions: [Action]
    }

    static func phoneRows(_ items: [TaskItem], now: Double) -> [PhoneRow] {
        ordered(items).map { phoneRow($0, now: now) }
    }

    static func phoneRow(_ item: TaskItem, now: Double) -> PhoneRow {
        let symbol: String
        let state: String
        var actions: [PhoneRow.Action] = []
        switch item.state {
        case .running:
            switch item.kind {
            case .look: symbol = "eye"
            case .memo: symbol = "record.circle"
            case .quick, .longerLook: symbol = "globe"
            case .job: symbol = "server.rack"
            }
            switch item.hint {
            case .stillChecking: state = "Still checking"
            case .writingNotes: state = "Writing notes"
            case .recording: state = "Recording"
            case .looking: state = "Looking"
            // Wave 2 cloud bridge (design §5.3): Working / Needs you / Machine offline, in the Jobs screen's words; a job
            // already cancelling or stopping has no Cancel.
            case .needsYou: state = "Needs you"
            case .machineWaiting: state = item.jobNote == .waitingForSlot ? "Waiting for a free slot" : "Machine offline"
            default:
                switch item.jobNote {
                case .cancelling?: state = "Cancelling\u{2026}"
                case .stopping?: state = "Stopping\u{2026}"
                default: state = item.kind == .longerLook ? "Taking a longer look" : item.kind == .job ? "Working" : "Checking"
                }
            }
            if item.kind == .quick || item.kind == .longerLook || item.kind == .job,
               item.jobNote != .cancelling, item.jobNote != .stopping { actions = [.cancel] }
        case .done:
            symbol = "checkmark.circle"
            state = "Ready"
            if item.resultRef?.showable == true { actions = [.open] }
        case .failed(let code, let retryable):
            symbol = "exclamationmark.triangle"
            state = item.kind == .job ? HandsLensCopy.failureWords(code) : failureWords(code)
            if retryable, item.kind == .quick || item.kind == .longerLook || item.kind == .job { actions = [.tryAgain] }
        case .cancelled:
            symbol = "xmark.circle"
            state = "Cancelled"
        }
        let seconds = Int(max(0, (item.finishedAt ?? now) - item.startedAt))
        let elapsed = item.isRunning && item.kind != .memo
            ? (seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min") : nil
        return PhoneRow(id: item.id, number: item.number, symbol: symbol, title: title(item).replacingOccurrences(
            of: "\u{25CF} REC \u{00B7} ", with: ""), state: state, elapsed: elapsed, actions: actions)
    }

    /// The failure in a few words (lens tail is just "failed"; the phone says why).
    static func failureWords(_ code: String) -> String {
        switch code {
        case "timeout", "search_timeout": return "Took too long"
        case "transport", "stream_incomplete": return "No connection"
        case "too_many_tasks": return "Too many at once"
        default: return "Failed"
        }
    }

    /// Optional Live Activity line: "2 running · 1 ready".
    static func liveActivityLine(_ items: [TaskItem]) -> String? { summaryNote(items, now: 0) }
}

/// The model's "Tasks" context lines (spec §3.1; replaces `PendingLines`). Owner T.
enum TaskLines {
    static let header = "Tasks (oldest first):"
    /// The model's own query in quotes (as today's Pending lines).
    static let queryCharacters = 60
    /// Wave 2 cloud bridge (design §5.10): a machine job asked off the record, in a conversation on the record, is quoted
    /// as this instead of his words (ToolRouter.pendingLine).
    static let offRecordQuery = "asked off the record"
    /// Task lines under the header (the memo line is never dropped).
    static let maxTaskLines = 4

    static func kindName(_ kind: TaskKind) -> String {
        switch kind {
        case .quick: return "quick check"
        case .longerLook: return "longer look"
        case .look: return "look"
        case .memo: return "memo"
        case .job: return "machine job"
        }
    }

    static func line(_ item: TaskItem, now: Double) -> String? {
        if item.kind == .memo {
            switch item.state {
            case .running where item.hint == .writingNotes:
                return "Memo: stopped, writing notes."
            case .running:
                return "Memo: recording \(Int(max(0, now - item.startedAt) / 60)) min, your voice only."
            case .done where !item.opened:
                return "Memo: saved, not yet given."
            default:
                return nil
            }
        }
        let head = "Task \(item.number) \(kindName(item.kind)) \"\(String(item.query.prefix(queryCharacters)))\" \u{2014} "
        // Wave 2 cloud bridge (crit B7): a machine job's line carries app-built words only, never machine text: its note
        // while it runs; once it ended, the board's words below, a failure in the code's own words (never the bridge's).
        if item.kind == .job, item.isRunning { return head + jobWords(item.jobNote ?? .running, item: item, now: now) }
        switch item.state {
        case .running: return head + "running \(Int(max(0, now - item.startedAt))) s."
        case .done: return head + (item.opened ? "done, given." : "done, not yet given.")
        case .failed(let code, let retryable):
            return head + "failed (\(item.kind == .job ? jobReason(code) : reason(code)))" + (retryable ? ", can retry." : ".")
        case .cancelled: return nil
        }
    }

    static func reason(_ code: String) -> String {
        switch code {
        case "timeout", "search_timeout": return "took too long"
        case "transport", "stream_incomplete": return "no connection"
        default: return "no answer"
        }
    }

    /// Wave 2 cloud bridge (crit B7): a running machine job's state words.
    static func jobWords(_ note: TaskJobNote, item: TaskItem, now: Double) -> String {
        switch note {
        case .running: return "running \(Int(max(0, now - item.startedAt))) s."
        case .waitingForSlot: return "waiting for a free slot on the machine."
        case .queuedOffline: return "queued, machine offline."
        case .machineOffline: return "paused, machine offline."
        case .needsChoiceOnLens: return "needs a choice on the lens."
        case .needsSpokenAnswer: return "waiting for the user's spoken answer."
        case .needsChoiceOnPhone: return "needs a choice on the phone."
        case .needsOKOnLens: return "needs an OK on the lens."
        case .needsOKOnPhone: return "needs an OK on the phone."
        case .cancelling: return "cancelling."
        case .stopping: return "stopping."
        }
    }

    /// Wave 2 cloud bridge: a failed job's code in the lens card's words, lower-cased ("site blocked the machine"); an
    /// unknown code reads "something went wrong".
    static func jobReason(_ code: String) -> String {
        let words = HandsLensCopy.failureWords(code)
        guard let first = words.split(separator: " ").first, first.dropFirst().allSatisfy({ !$0.isUppercase }) else {
            return words
        }
        return words.prefix(1).lowercased() + words.dropFirst()
    }

    /// Wave 2 cloud bridge (crit S11): a job that needs the wearer keeps its line, like the memo.
    static func keepsLine(_ item: TaskItem) -> Bool {
        item.kind == .memo || (item.kind == .job && item.isRunning && item.hint == .needsYou)
    }

    /// Wave 2 cloud bridge (crit S11): the machine jobs left out, as one line ("2 more machine jobs (tasks 2 and 3).").
    static func foldLine(_ numbers: [Int]) -> String {
        let sorted = numbers.sorted().map(String.init)
        let list = sorted.count == 1 ? "task " + sorted[0]
            : "tasks " + sorted.dropLast().joined(separator: ", ") + " and " + sorted[sorted.count - 1]
        return sorted.count == 1 ? "1 more machine job (\(list))." : "\(sorted.count) more machine jobs (\(list))."
    }

    /// At most `maxTaskLines` task lines after the header, oldest first; over the limit, given answers go
    /// first (oldest first), then failures, then unopened answers; running tasks and the memo stay.
    /// Wave 2 cloud bridge (crit S11): a machine job that needs the wearer is never dropped, and the other jobs that go
    /// fold into one "N more machine jobs" line, which counts toward the limit. Without jobs nothing changes.
    static func render(_ items: [TaskItem], now: Double) -> [String] {
        var kept = items.filter { line($0, now: now) != nil }
        var folded: [Int] = []
        func dropFirst(where match: (TaskItem) -> Bool) -> Bool {
            guard let i = kept.firstIndex(where: { match($0) && !keepsLine($0) }) else { return false }
            let gone = kept.remove(at: i)
            if gone.kind == .job { folded.append(gone.number) }
            return true
        }
        while kept.count + (folded.isEmpty ? 0 : 1) > maxTaskLines {
            if dropFirst(where: { $0.kind != .memo && $0.state == .done && $0.opened }) { continue }
            if dropFirst(where: { if case .failed = $0.state { return true }; return false }) { continue }
            if dropFirst(where: { $0.kind != .memo && $0.state == .done }) { continue }
            if dropFirst(where: { $0.kind != .memo }) { continue }
            break
        }
        guard !kept.isEmpty || !folded.isEmpty else { return [] }
        let memo = kept.filter { $0.kind == .memo }
        let tasks = kept.filter { $0.kind != .memo }.sorted { $0.number < $1.number }
        return [header] + tasks.compactMap { line($0, now: now) } + (folded.isEmpty ? [] : [foldLine(folded)])
            + memo.compactMap { line($0, now: now) }
    }
}

// MARK: - Results (RAM only, 10 min) and the task tools' outputs

/// What a finished task produced, held in the phone's RAM for `task_result` and the lens Open
/// (spec §1.5). Never written to disk; cleared with the board.
enum StoredTaskResult: Equatable, Sendable {
    /// Quick check or longer look: the sanitised answer (the quick shape).
    case answer(query: String, result: QuickSearchResult)
    /// Voice memo: the vault id, title and summary.
    case memo(id: String, title: String, summary: String)
}

struct TaskResultStore: Equatable, Sendable {
    private(set) var entries: [String: (StoredTaskResult, Double)] = [:]

    static func == (a: TaskResultStore, b: TaskResultStore) -> Bool {
        a.entries.keys.sorted() == b.entries.keys.sorted() && a.entries.allSatisfy { key, value in
            b.entries[key].map { $0.0 == value.0 && $0.1 == value.1 } ?? false
        }
    }

    init() {}

    mutating func put(_ result: StoredTaskResult, key: String, at: Double) {
        entries[key] = (result, at)
    }

    func get(_ key: String, now: Double) -> StoredTaskResult? {
        guard let (result, at) = entries[key], now - at < TaskLimits.doneUnopenedLinger else { return nil }
        return result
    }

    mutating func expire(now: Double) {
        entries = entries.filter { now - $0.value.1 < TaskLimits.doneUnopenedLinger }
    }

    mutating func clear() { entries.removeAll() }
}

/// The phone → model outputs of the task tools (BUILD_B_PLAN §3.3.3). Pure; ToolRouter sends them.
enum TaskToolOutput {
    static func started(number: Int?, note: String) -> JSONValue {
        guard let number else { return ["status": "started", "note": .string(note)] }
        return ["status": "started", "task": .int(number), "note": .string(note)]
    }

    /// Wave 2 cloud bridge: machine jobs never count toward the cap, so the refusal lists phone tasks only (it never
    /// offers a machine job for cancelling to make room).
    static func tooMany(_ board: TaskBoard) -> JSONValue {
        ["error": "too_many_tasks", "running": .array(board.running.filter { $0.kind != .job }.map { .int($0.number) })]
    }

    /// `{"task": n}` from the model; nil when missing or out of range. The arguments are model output: a number no Int
    /// holds (1e19) is no task, never a trap (Int(Double) stops the app on it).
    static func number(_ arguments: String) -> Int? {
        guard let value = JSONValue.decode(Data(arguments.utf8))?["task"] else { return nil }
        let n: Int?
        switch value {
        case .int(let i): n = i
        // Crash fix (24 Oct): `Int(exactly:)`, not `Int(_:)`, which trapped on a whole number too big for an Int (1e300):
        // that is a number outside 1-99 like any other (nil below).
        case .double(let d) where d == d.rounded(): n = Int(exactly: d)
        default: n = nil
        }
        guard let n, (1...99).contains(n) else { return nil }
        return n
    }

    enum CancelDecision: Equatable, Sendable {
        case cancel(id: String, number: Int)
        case refuse(JSONValue)
    }

    /// cancel_task: only a running quick check, longer look or machine job (a look is cancelled by "never mind" /
    /// the lens; a memo by Stop). Wave 2 cloud bridge: the router hands a job's cancel to the hands coordinator.
    static func cancel(_ board: TaskBoard, arguments: String) -> CancelDecision {
        guard let n = number(arguments) else { return .refuse(["error": "invalid_arguments"]) }
        guard let item = board.task(number: n) else { return .refuse(["error": "no_such_task"]) }
        guard item.isRunning else {
            return .refuse(["cancelled": false, "error": "not_running", "state": .string(stateWord(item.state))])
        }
        guard item.kind == .quick || item.kind == .longerLook || item.kind == .job else {
            return .refuse(["cancelled": false, "error": "not_cancellable", "kind": .string(item.kind.rawValue)])
        }
        return .cancel(id: item.id, number: n)
    }

    static func cancelled(number: Int) -> JSONValue { ["cancelled": true, "task": .int(number)] }

    enum ResultDecision: Equatable, Sendable {
        case result(id: String, number: Int, StoredTaskResult)
        case reply(JSONValue)
    }

    static func result(_ board: TaskBoard, store: TaskResultStore, arguments: String, now: Double) -> ResultDecision {
        guard let n = number(arguments) else { return .reply(["error": "invalid_arguments"]) }
        guard let item = board.task(number: n) else {
            return .reply(board.expiredNumbers.contains(n) || n < board.nextNumber ? ["error": "expired"] : ["error": "no_such_task"])
        }
        switch item.state {
        case .running:
            return .reply(["state": "running", "seconds": .int(Int(max(0, now - item.startedAt)))])
        case .failed(let code, let retryable):
            return .reply(["state": "failed", "error": .string(code), "retryable": .bool(retryable)])
        case .cancelled:
            return .reply(["state": "cancelled"])
        case .done:
            guard let ref = item.resultRef, let stored = store.get(ref.key, now: now) else {
                return .reply(item.kind == .look ? ["state": "done", "note": "The look's answer was already given."]
                                                  : ["error": "expired"])
            }
            return .result(id: item.id, number: n, stored)
        }
    }

    static func stateWord(_ state: TaskState) -> String {
        switch state {
        case .running: return "running"
        case .done: return "done"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }
}

// MARK: - Memo tasks (derived from the memo recorder's phase)

/// The memo recorder (owner O/M) publishes a `MemoPhase`; the board's memo task follows it. Pure: the
/// router calls `events` on every tick with the current phase and acts on the events it returns.
struct MemoTaskTracker: Equatable, Sendable {
    /// The board id of the memo task in progress (nil when none).
    private(set) var currentId: String?
    private var lastPhase: MemoPhase = .idle

    init() {}

    mutating func events(phase: MemoPhase, now: Double, newId: () -> String) -> [TaskEvent] {
        defer { lastPhase = phase }
        guard phase != lastPhase else { return [] }
        switch phase {
        case .idle:
            // Back to idle without a save (discarded): the task ends as cancelled.
            if let id = currentId {
                currentId = nil
                return [.cancelled(id: id, reason: .wearer, at: now)]
            }
            return []
        case .recording(let since):
            var out: [TaskEvent] = []
            if let id = currentId { out.append(.cancelled(id: id, reason: .session, at: now)) }
            let id = newId()
            currentId = id
            out.append(.started(id: id, kind: .memo, query: "voice memo", at: since, promotedFrom: nil))
            return out
        case .processing:
            guard let id = currentId else { return [] }
            return [.hint(id: id, .writingNotes)]
        case .saved(let memoId, _):
            guard let id = currentId else { return [] }
            currentId = nil
            return [.finished(id: id, result: TaskResultRef(key: "memo:" + memoId), at: now)]
        case .failed(let code):
            guard let id = currentId else { return [] }
            currentId = nil
            return [.failed(id: id, code: code, retryable: false, at: now)]
        }
    }

    mutating func reset() { self = MemoTaskTracker() }
}
