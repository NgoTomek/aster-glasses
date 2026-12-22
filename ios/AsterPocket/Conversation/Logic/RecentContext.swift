// s1023 history track (AGENTS.md 23 Oct, top-priority bug "Aster can't see chat history"; design and critique in
// docs/s1023/history-design.md). Owner: history.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Every new Realtime session (the first Talk of a
// conversation, the fresh call after "forget this conversation", a reconnect, the close-then-open rotation, the
// 15-minute renewal) starts with one RECENT CONVERSATION item: this conversation's turns so far (a RAM log fed by
// the controller's events) and the conversations of the last 24 h (the encrypted archive), oldest first, with clock
// times. Besides the wearer's and Aster's lines it carries what Aster looked up (the model's own tool arguments) and
// the short result: the speech-recognition transcript can be wrong while the tool arguments hold what was asked.
//
// - Turns come from events, never from `wearerTurnCount` (critique point 1): a speech start or a typed turn opens
//   one, a wearer line is filed under its input item's turn, an ask under the turn its response was created in, a
//   result under its ask. An ask counts only once its task really started (point 11).
// - Off the record, Memory off, forgotten and deleted lines and a not-yet-unlocked archive are respected; sealed
//   values are masked; private lines of earlier conversations go as pointers, with the per-kind rule of point 6.
// - Budget: 1,200 estimated tokens, newest turns first, long lines cut at a word; fillers, commands and duplicates
//   are dropped. Results still owed to the model are left out on a renewal and marked on a reconnect (point 2).
// - The item is a USER item framed like the hand-over (point 7): web-derived result text never sits in a system
//   message, and every result is quoted and clipped.
// Nothing here logs text. Nothing here is hardware-verified.

import Foundation

// MARK: - This conversation: the RAM turn log

/// One line of this conversation as the item may carry it.
struct RecentEntry: Equatable, Sendable {
    enum Kind: String, Sendable { case wearer, aster, ask, result }
    /// A lookup's outcome (result entries only).
    enum Outcome: String, Sendable { case found, unsure, failed, cancelled, stopped }

    var kind: Kind
    var text: String
    var at: Date
    /// Assigned by `RecentTurnLog` from events (0 = before the first turn).
    var turn = 0
    /// Insertion order (ties inside a turn).
    var seq = 0
    /// ask / result: the tool name.
    var tool: String? = nil
    /// ask: the model's call id; result: the board task id (a promoted look's "promoted_<id>").
    var callId: String? = nil
    /// result: the call id of the ask it answers.
    var askCallId: String? = nil
    var outcome: Outcome? = nil
    /// "Remember … privately", the line carried after a filler-only private request, or Aster's lines in that turn.
    var isPrivate = false
    /// ask: its task (board line, picture or look) really started; an ask that never ran is never shown.
    var started = true
    /// result: the texts a fact card's numbers may come from (`found` results only; card evidence after a reconnect).
    var evidence: [String] = []
    /// aster: the response was one the router sent as a phone line (r2: its origin, whatever words the model used).
    /// Never shown (S1024 merge, r2 notes point 17).
    var phoneLine = false
}

/// The RAM log of this conversation. Turn numbers come from events (critique point 1): on the C2 route (no server
/// VAD) every typed / recognised turn still opens a turn, a late transcript keeps its own turn, and an ask whose
/// `response.done` lands after the next speech start keeps the turn its response was created in.
struct RecentTurnLog: Equatable, Sendable {
    static let maxEntries = 300
    /// Item and response ids remembered for the turn lookups.
    static let maxIds = 64

    private(set) var entries: [RecentEntry] = []
    /// The latest turn (0 until the first speech start or typed turn).
    private(set) var turn = 0
    /// Bumped by every `clear()`: an item built from an older generation no longer holds this conversation.
    private(set) var generation = 0
    private var seq = 0
    private var itemTurns: [String: Int] = [:]
    private var itemOrder: [String] = []
    private var responseTurns: [String: Int] = [:]
    private var responseOrder: [String] = []
    /// A filler-only private request ("remember something privately"): the next wearer line until then is private.
    private var privateCarryUntil: Date?
    /// s1025 r3 fix-up: how many wearer lines the carry still marks ("Keep the next two questions private.").
    private var privateCarryLeft = 1
    /// Turns with a private wearer line: Aster's lines in them are private too (as the extractor withholds them).
    private var privateTurns: Set<Int> = []
    /// s1025 r3 fix-up: "Keep this conversation private.": every later wearer line is private.
    private var privateRest = false
    /// Quality 25 Oct r3 landing fix-up: responses that deliver a private ask's result (bounded, oldest out).
    private var privateResponses: [String] = []
    /// Quality 25 Oct r3 final fix-up: calls that are private asks with no ask of theirs in the log (a private machine
    /// job made again, `notePrivateCall`; bounded, oldest out).
    private var privateCalls: [String] = []
    /// Board task id -> the ask it runs, for tasks last seen running.
    private var runningTasks: [String: String] = [:]

    init() {}

    var isEmpty: Bool { entries.isEmpty }

    /// A speech start (server VAD, with its input item) or a typed / C2 turn (no item) opens a turn.
    mutating func turnBegan(itemId: String?) {
        turn += 1
        if let itemId { Self.remember(itemId, turn, map: &itemTurns, order: &itemOrder) }
    }

    /// `response.created`: the turn its asks and Aster's lines belong to. Quality 25 Oct r3 landing fix-up (the privacy
    /// check's should-fix 1): `delivers`, the calls whose results the phone created it to deliver (`DeliveryBook`, known
    /// at its creation). One that delivers a private ask's result (`isPrivateAsk`) is created in whatever turn is current
    /// then, often a later clear one ("Privately, …", then the weather, then the answer): its Aster lines, the asks it
    /// makes and their results are private (`privateResponses`), where they went in clear under that turn. It stays in
    /// that turn, so a later request that means that turn still marks it.
    mutating func responseCreated(id: String?, delivers calls: [String] = []) {
        guard let id else { return }
        Self.remember(id, turn, map: &responseTurns, order: &responseOrder)
        guard calls.contains(where: { isPrivateAsk(callId: $0) }), !privateResponses.contains(id) else { return }
        privateResponses.append(id)
        if privateResponses.count > Self.maxIds { privateResponses.removeFirst() }
    }

    /// The ask of `callId` (a promoted look's "promoted_<id>" is its quick check's) is private: marked, or of a private
    /// turn.
    func isPrivateAsk(callId: String) -> Bool {
        let id = TaskItem.callId(of: callId)
        if privateCalls.contains(id) { return true }
        guard let ask = entries.last(where: { $0.kind == .ask && $0.callId == id }) else { return false }
        return ask.isPrivate || privateTurns.contains(ask.turn)
    }

    /// The response delivers a private ask's result (`responseCreated(id:delivers:)`).
    func isPrivateResponse(_ id: String?) -> Bool { id.map(privateResponses.contains) ?? false }

    /// Quality 25 Oct r3 final fix-up (the final skeptic's should-fix 1): `callId` is a private ask of this conversation
    /// though no ask of it is logged: a private machine job made again (Try again, Run again), whose board line is no call
    /// of the model's (HandsCoordinator, through `handsNotePrivateCall`). A response that delivers its result is private.
    mutating func notePrivateCall(_ callId: String) {
        let id = TaskItem.callId(of: callId)
        guard !privateCalls.contains(id) else { return }
        privateCalls.append(id)
        if privateCalls.count > Self.maxIds { privateCalls.removeFirst() }
    }

    /// Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 3): the call ids of `tool`'s asks that are private
    /// now, as `isPrivateAsk` reads them (the machine's do_task jobs: `HandsCoordinator.noteCallsPrivate`).
    func privateAskCallIds(tool: String) -> [String] {
        entries.filter { $0.kind == .ask && $0.tool == tool && ($0.isPrivate || privateTurns.contains($0.turn)) }
            .compactMap(\.callId)
    }

    /// A wearer line kept for an addressed / answered turn, under its input item's turn (else the latest turn).
    @discardableResult
    mutating func wearer(_ raw: String, itemId: String?, at: Date) -> RecentEntry? {
        let text = RecentText.clean(raw)
        guard !text.isEmpty else { return nil }
        let turn = itemId.flatMap { itemTurns[$0] } ?? self.turn
        // The learner's private carry (MemoryAutoLearner.privateLine), on the RAM side.
        var isPrivate = MemorySaveIntent.asksPrivate(text) || privateRest
        if let until = privateCarryUntil {
            privateCarryUntil = nil
            if at <= until {
                isPrivate = true
                if privateCarryLeft > 1 {
                    privateCarryLeft -= 1
                    privateCarryUntil = at.addingTimeInterval(MemorySaveIntent.carryWindowSeconds)
                }
            }
        }
        // s1025 r2 re-check 2: "Keep that private." points back: the turn before it is private (as the archive marks it,
        // `MemoryTranscriptArchive.markLatestTurnPrivate`), also Aster's lines and asks logged in it later. s1025 r3: a
        // voice command or the bare name is never that turn: the turn before it is. s1025 r3 fix-up (skeptic, must-fix):
        // the latest turn of its own (`MemorySaveIntent.opensOwnTurn`: a camera look is one, 9de728d skipped it), and the
        // turns of commands and follow-ups after it with it, as the archive marks from that turn to the end ("Tell me
        // more." after a search: 9de728d marked the search and left the details in clear); with none, every turn before.
        // s1025 r3 fix-up (should-fix): a counted request's turns of their own ("the last two searches"), every turn for
        // "this conversation", and then every later line of it (`privateRest`).
        let scope = MemorySaveIntent.privateScope(text)
        if MemorySaveIntent.asksPrivateForPrevious(text) {
            let earlier = entries.filter { $0.kind == .wearer && $0.turn < turn }
            let own = Array(Set(earlier.filter { MemorySaveIntent.opensOwnTurn($0.text) }.map(\.turn))).sorted()
            let turns = max(1, scope?.turns ?? 1)
            let from: Int?
            if turns == MemorySaveIntent.wholeConversation {
                from = entries.map(\.turn).min()
            } else {
                from = own.count >= turns ? own[own.count - turns] : earlier.map(\.turn).min()
            }
            if let from, from < turn {
                privateTurns.formUnion(from..<turn)
                for i in entries.indices where (from..<turn).contains(entries[i].turn) { entries[i].isPrivate = true }
            }
        }
        if scope?.rest == true { privateRest = true }
        if MemorySaveIntent.carriesPrivateToNext(text) {
            privateCarryUntil = at.addingTimeInterval(MemorySaveIntent.carryWindowSeconds)
            privateCarryLeft = scope?.direction == .forward ? max(1, scope?.turns ?? 1) : 1
        }
        if isPrivate { privateTurns.insert(turn) }
        append(RecentEntry(kind: .wearer, text: text, at: at, turn: turn, isPrivate: isPrivate))
        return entries.last
    }

    /// One of Aster's finished lines, under its response's turn. `phoneLine`: its response was a phone line (by origin).
    mutating func aster(_ raw: String, responseId: String?, at: Date, phoneLine: Bool = false) {
        let text = RecentText.clean(raw)
        guard !text.isEmpty else { return }
        let turn = responseId.flatMap { responseTurns[$0] } ?? self.turn
        append(RecentEntry(kind: .aster, text: text, at: at, turn: turn,
                           isPrivate: privateTurns.contains(turn) || isPrivateResponse(responseId), phoneLine: phoneLine))
    }

    /// A completed (or re-run) lookup call, under the turn its response was created in. Not shown until its task
    /// starts (`askStarted` / `tasksChanged`). nil for any tool that is not a lookup, and for a call already logged.
    @discardableResult
    mutating func ask(callId: String, tool: String, arguments: String, responseId: String?, at: Date) -> RecentEntry? {
        guard let text = RecentLookup.ask(tool: tool, arguments: arguments),
              !entries.contains(where: { $0.kind == .ask && $0.callId == callId }) else { return nil }
        let turn = responseId.flatMap { responseTurns[$0] } ?? self.turn
        append(RecentEntry(kind: .ask, text: text, at: at, turn: turn, tool: tool, callId: callId,
                           isPrivate: isPrivateResponse(responseId), started: false))
        return entries.last
    }

    /// The ask's picture lookup or look started. Returns the ask the first time.
    @discardableResult
    mutating func askStarted(callId: String) -> RecentEntry? {
        guard let i = entries.firstIndex(where: { $0.kind == .ask && $0.callId == callId }), !entries[i].started else {
            return nil
        }
        entries[i].started = true
        return entries[i]
    }

    /// A lookup's result, under its ask's turn. A second result for the same ask, a result with no started ask, and a
    /// found result with no text (a legacy research answer that was not stored) add nothing.
    @discardableResult
    mutating func result(taskId: String, askCallId: String, text: String?, outcome: RecentEntry.Outcome,
                         evidence: [String] = [], at: Date) -> RecentEntry? {
        guard let ask = entries.first(where: { $0.kind == .ask && $0.callId == askCallId && $0.started }),
              !entries.contains(where: { $0.kind == .result && $0.askCallId == askCallId }) else { return nil }
        let clean = text.map(RecentText.clean) ?? ""
        if outcome == .found || outcome == .unsure, clean.isEmpty { return nil }
        var entry = RecentEntry(kind: .result, text: clean, at: at, turn: ask.turn, tool: ask.tool, callId: taskId,
                                askCallId: askCallId, outcome: outcome, isPrivate: ask.isPrivate)
        if outcome == .found { entry.evidence = evidence.filter { !$0.isEmpty } }
        append(entry)
        return entries.last
    }

    /// The task board changed (`toolRouterTasksChanged`): an ask whose task appeared starts; a finished, failed or
    /// cancelled task gives its result line; a task that vanished while running (the board reset by a reconnect's
    /// `cancelAll`) gives "Stopped (connection lost)". `stored` reads the router's RAM result store by key.
    mutating func tasksChanged(_ items: [TaskItem], stored: (String) -> StoredTaskResult?,
                               at: Date) -> (started: [RecentEntry], results: [RecentEntry]) {
        var started: [RecentEntry] = []
        var results: [RecentEntry] = []
        var running: [String: String] = [:]
        for item in items {
            let askId = item.promotedFrom ?? item.id
            guard entries.contains(where: { $0.kind == .ask && $0.callId == askId }) else { continue }
            if let ask = askStarted(callId: askId) { started.append(ask) }
            switch item.state {
            case .running:
                running[item.id] = askId
            case .done:
                guard case .answer(_, let r)? = stored(item.resultRef?.key ?? item.id) else { continue }
                let summary = RecentLookup.summary(r)
                if let e = result(taskId: item.id, askCallId: askId, text: summary.text,
                                  outcome: summary.unsure ? .unsure : .found, evidence: r.evidenceTexts, at: at) {
                    results.append(e)
                }
            case .failed:
                if let e = result(taskId: item.id, askCallId: askId, text: nil, outcome: .failed, at: at) { results.append(e) }
            case .cancelled:
                if let e = result(taskId: item.id, askCallId: askId, text: nil, outcome: .cancelled, at: at) { results.append(e) }
            }
        }
        // Gone while running: the board was reset. A quick check promoted in place keeps its ask (`promotedFrom`).
        let present = Set(items.map { $0.promotedFrom ?? $0.id })
        for (taskId, askId) in runningTasks where running[taskId] == nil && !present.contains(askId) {
            if let e = result(taskId: taskId, askCallId: askId, text: nil, outcome: .stopped, at: at) { results.append(e) }
        }
        runningTasks = running
        return (started, results)
    }

    /// Wave 2 capture C10 (critique M8): what the phone did for a wearer turn's ask (a capture's outcome), under that turn
    /// (its input item's, else the latest), shown at once and labelled by its tool (RecentLookup.askLabel); private as the
    /// turn's other lines are.
    @discardableResult
    mutating func phoneOutcome(tool: String, text: String, itemId: String?, at: Date) -> RecentEntry? {
        let clean = RecentText.clean(text)
        guard !clean.isEmpty else { return nil }
        let turn = itemId.flatMap { itemTurns[$0] } ?? self.turn
        append(RecentEntry(kind: .ask, text: clean, at: at, turn: turn, tool: tool, isPrivate: privateTurns.contains(turn)))
        return entries.last
    }

    /// History cleared or deleted this conversation (or it went off the record): nothing of it is kept.
    mutating func clear() {
        entries.removeAll()
        itemTurns.removeAll()
        itemOrder.removeAll()
        responseTurns.removeAll()
        responseOrder.removeAll()
        privateCarryUntil = nil
        privateCarryLeft = 1
        privateTurns.removeAll()
        privateRest = false
        privateResponses.removeAll()
        privateCalls.removeAll()
        runningTasks.removeAll()
        generation += 1
    }

    // MARK: Private

    private mutating func append(_ entry: RecentEntry) {
        var e = entry
        seq += 1
        e.seq = seq
        entries.append(e)
        if entries.count > Self.maxEntries { entries.removeFirst(entries.count - Self.maxEntries) }
    }

    private static func remember(_ id: String, _ turn: Int, map: inout [String: Int], order: inout [String]) {
        if map[id] == nil { order.append(id) }
        map[id] = turn
        while order.count > maxIds { map[order.removeFirst()] = nil }
    }
}

// MARK: - Lookups (asks and their results)

enum RecentLookup {
    /// The lookup tools whose arguments are kept (memory tools, cards, task tools and picture paging are not). Wave 2
    /// cloud bridge (design §5.10): do_task, a job on Aster's machine, whose `request` is the model's own words for it.
    static let tools: Set<String> = ["quick_search", "research", "search_web", "show_image", "look", "do_task"]
    static let askCharacters = 300
    static let resultCharacters = 140
    /// Wave 2 capture C10 (critique M8): the phone's outcome for a capture phrase (RecentTurnLog.phoneOutcome), by what he
    /// asked for. Not lookups: no model arguments are kept for them, and they are never one of the older lookups.
    static let captureCalendarTool = "capture_calendar"
    static let captureReminderTool = "capture_reminder"
    static let phoneOutcomeTools: Set<String> = [captureCalendarTool, captureReminderTool]

    static func isPhoneOutcome(_ tool: String?) -> Bool { tool.map(phoneOutcomeTools.contains) ?? false }

    /// The model's own words for a lookup (cleaned like `QuickSearchRequest.cleanQuery`, <= 300), or nil for any other
    /// tool, a picture `next` / `again`, or unusable arguments.
    static func ask(tool: String, arguments: String) -> String? {
        guard tools.contains(tool), let args = JSONValue.decode(Data(arguments.utf8)) else { return nil }
        let raw: String?
        switch tool {
        case "do_task":
            raw = args["request"]?.stringValue
        case "look":
            raw = args["question"]?.stringValue
        case "show_image":
            guard args["action"]?.stringValue == "show" else { return nil }
            raw = args["query"]?.stringValue ?? args["wiki_title"]?.stringValue
        default:
            raw = args["query"]?.stringValue
        }
        guard let raw else { return nil }
        let text = RecentText.clean(raw)
        guard !text.isEmpty else { return nil }
        return RecentText.clip(text, askCharacters)
    }

    /// A result's short form: the typed visual's hero and up to 3 rows, else the fact, else the facts, else the
    /// answer; at most 140 characters. Unsure results say so.
    static func summary(_ r: QuickSearchResult) -> (text: String, unsure: Bool) {
        func row(_ v: VisualRow) -> String { [v.label, v.value].map(RecentText.clean).filter { !$0.isEmpty }.joined(separator: " ") }
        var parts: [String] = []
        if let v = r.visual {
            if let hero = v.hero.map(RecentText.clean), !hero.isEmpty {
                parts = [hero] + v.rows.prefix(3).map(row)
            } else if let place = v.place {
                parts = [RecentText.clean(place.name)] + place.rows.prefix(3).map(row)
            } else if !v.items.isEmpty {
                parts = v.items.prefix(3).map(RecentText.clean)
            } else if !v.rows.isEmpty {
                parts = v.rows.prefix(3).map(row)
            }
        }
        parts = parts.filter { !$0.isEmpty }
        if parts.isEmpty, let fact = r.fact { parts = [fact.value, fact.label] }
        if parts.isEmpty, !r.facts.isEmpty { parts = Array(r.facts.prefix(3)) }
        if parts.isEmpty { parts = [r.answer] }
        let text = RecentText.clean(parts.map(RecentText.clean).filter { !$0.isEmpty }.joined(separator: " · "))
        return (RecentText.clip(text, resultCharacters), r.unsure)
    }

    /// "Looked up" (quick check), "Looked into" (longer look / research), "Picture", "Camera look".
    static func askLabel(_ tool: String?) -> String {
        switch tool {
        case "do_task"?: return "Asked the machine"   // wave 2 cloud bridge: a job on Aster's machine
        case "research"?, "search_web"?: return "Looked into"
        case "show_image"?: return "Picture"
        case "look"?: return "Camera look"
        case "capture_calendar"?: return "Calendar add"   // Wave 2 capture C10: what the phone did for his phrase
        case "capture_reminder"?: return "Reminder"
        default: return "Looked up"
        }
    }

    /// The archive's `aside` value of a result line (`MemoryTranscriptLine.aside`).
    static func asideValue(_ outcome: RecentEntry.Outcome) -> String {
        outcome == .found ? "result" : "result." + outcome.rawValue
    }

    /// The outcome of an archived result line; nil when `aside` is not a result (an ask, or an unknown newer value).
    static func outcome(aside: String?) -> RecentEntry.Outcome? {
        guard let aside, aside == "result" || aside.hasPrefix("result.") else { return nil }
        return RecentEntry.Outcome(rawValue: String(aside.dropFirst("result.".count))) ?? .found
    }
}

// MARK: - Privacy (critique point 6)

enum RecentPrivacy {
    /// Money WORDS (owe, salary, debt, loan, overdraft, mortgage, pay me back): the wearer's own money. A currency
    /// amount alone ("£37") is not: a price a lookup found is not the wearer's money.
    private static let moneyWords = try! NSRegularExpression(
        pattern: #"\b(?:owe|owes|owed|owing|salary|debt|debts|loan|loans|overdraft|mortgage|paid me|pay me back|pay off|paying off)\b"#,
        options: [.caseInsensitive])

    static func mentionsMoneyWord(_ text: String) -> Bool { MemorySealer.contains(moneyWords, text) }

    /// Whether an EARLIER conversation's line goes as a pointer. Wearer and Aster lines keep the full private rule
    /// (Aster often echoes the wearer's own detail); asks and results drop the currency-amount part of it; results
    /// also drop the address / phone part (a shop's address or number is public). Sealed spans and health always count.
    static func isPrivate(_ text: String, kind: RecentEntry.Kind,
                          seal: (String) -> [SealedSpan] = { MemorySealer.seal($0, askedPrivate: false) }) -> Bool {
        let spans = seal(text)
        switch kind {
        case .wearer, .aster:
            return MemorySealer.isPrivate(text, spans: spans, privateHint: false, personLinked: false)
        case .ask:
            return !spans.isEmpty || MemorySealer.mentionsHealth(text) || mentionsMoneyWord(text)
                || MemorySealer.mentionsAddressOrPhone(text)
        case .result:
            return !spans.isEmpty || MemorySealer.mentionsHealth(text) || mentionsMoneyWord(text)
        }
    }

    /// The masked text (MG2): every sealed span reads `[sealed]`.
    static func masked(_ text: String) -> String {
        MemoryMasking.masked(text, spans: MemorySealer.seal(text, askedPrivate: false))
    }
}

// MARK: - Text helpers

enum RecentText {
    /// Control characters become spaces; whitespace runs collapse.
    static func clean(_ raw: String) -> String {
        let scalars = raw.unicodeScalars.map { s -> Unicode.Scalar in
            (s.value < 0x20 || (0x7F...0x9F).contains(s.value)) ? " " : s
        }
        return String(String.UnicodeScalarView(scalars)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// At most `limit` characters, cut at a word (never mid-word unless one word is longer than half the room) + "…".
    static func clip(_ text: String, _ limit: Int) -> String {
        guard text.count > limit, limit > 1 else { return text }
        let room = String(text.prefix(limit - 1))
        var cut = room
        if let space = room.lastIndex(of: " "), room.distance(from: room.startIndex, to: space) >= room.count / 2 {
            cut = String(room[..<space])
        }
        while let last = cut.last, last.isWhitespace || ",;:-–(".contains(last) { cut.removeLast() }
        return cut + "…"
    }

    /// Result text as a quotation: inner double quotes and square brackets are neutralised, so a web string can never
    /// close the quote or imitate the phone's "[…]" framing (critique point 7).
    static func quoted(_ text: String) -> String {
        let neutral = text.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "“", with: "'")
            .replacingOccurrences(of: "”", with: "'").replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
        return "\"" + neutral + "\""
    }

    /// The duplicate key: lower case, punctuation and whitespace collapsed.
    static func key(_ text: String) -> String { VoiceCommandParser.normalise(text) }
}

// MARK: - Session kinds, access, the plan

enum RecentContextKind: String, Sendable, CaseIterable {
    case cold, fresh, reconnect, rotation, renewal
}

/// Whether earlier conversations may travel, and why not (probe `earlier`).
enum RecentEarlierAccess: String, Sendable, Equatable {
    case ok
    case memoryOff = "memory_off"
    case inactive
    case notVault = "not_vault"
    case locked
    case offRecord = "off_record"

    /// The archive as the controller sees it (`missing` = no learner wired).
    enum Archive: Sendable { case ready, locked, failed, off, missing }

    /// First match wins: off the record, Memory off, automatic memory not active for this session (Remember
    /// conversations / Personal use off, or the server did not accept `memory:"auto"`), not on the vault path, the
    /// learner off, the archive not open.
    static func decide(offRecord: Bool, memoryEnabled: Bool, autoActive: Bool, sessionAuto: Bool, onVault: Bool,
                       learnerEnabled: Bool, archive: Archive) -> RecentEarlierAccess {
        if offRecord { return .offRecord }
        if !memoryEnabled { return .memoryOff }
        if !autoActive || !sessionAuto { return .inactive }
        if !onVault { return .notVault }
        guard learnerEnabled else { return .inactive }
        switch archive {
        case .ready: return .ok
        case .locked, .failed: return .locked
        case .off, .missing: return .inactive
        }
    }
}

/// What a session start does (critique point 15): whether the item goes out, whether the hand-over / carry-over keep
/// their own lines, whether card evidence is seeded, and how results still owed to the model are shown.
struct RecentSessionPlan: Equatable, Sendable {
    enum Owed: String, Sendable { case none, omit, notToldYet = "not_told_yet" }
    var sendItem: Bool
    var handoverLines: Bool
    var seedEvidence: Bool
    var owed: Owed
}

// MARK: - The item

/// The earlier conversations of the window, rendered and classified once per conversation (critique point 9: the
/// controller caches it; the privacy check runs `NSDataDetector`).
struct RecentEarlierPart: Equatable, Sendable {
    struct Conversation: Equatable, Sendable {
        var id: UUID
        var lastActivity: Date
        /// Newest first.
        var turns: [RecentTurn]
    }
    /// Newest first.
    var conversations: [Conversation] = []
    var windowStart: Date
    /// s1025 r2 fix-up (L1): the asks of earlier conversations that do not travel whole (older than the window, or past
    /// the six newest), from the last `olderLookupDays`, newest first, at most `maxOlderLookups`, each "Sat 24 Oct, <the
    /// model's search words>"; never a private (s1025 r2 re-check: nor one of a private turn), forgotten or off-the-record
    /// one, a repeat of a travelling conversation's ask, a picture or a camera look. They travel as one line of the item's
    /// header (`olderLookupsLead`).
    var olderLookups: [RecentLine] = []

    static func empty(at now: Date) -> RecentEarlierPart {
        RecentEarlierPart(windowStart: now.addingTimeInterval(-RecentContextPolicy.windowHours * 3600))
    }

    /// The part has to be built again: a conversation it holds left the window (s1025 r2 fix-up: or an older lookup
    /// left its days).
    func expired(now: Date, timeZone: TimeZone) -> Bool {
        let start = RecentContextPolicy.windowStart(now: now, timeZone: timeZone)
        let lookupStart = now.addingTimeInterval(-RecentContextPolicy.olderLookupDays * 86_400)
        return conversations.contains { $0.lastActivity < start } || olderLookups.contains { $0.at < lookupStart }
    }
}

/// One rendered line ("18:02 User: …").
struct RecentLine: Equatable, Sendable {
    var kind: RecentEntry.Kind
    var text: String
    var pointer = false
    var at: Date
    /// This conversation's found results: card evidence after a reconnect.
    var evidence: [String] = []

    var tokens: Int { ConversationContext.estimateTokens(text) + 1 }
}

/// One turn: a wearer line and what followed it.
struct RecentTurn: Equatable, Sendable {
    var lines: [RecentLine]
    /// Without Aster's lines (a turn that does not fit whole).
    var compact: [RecentLine] { lines.filter { $0.kind != .aster } }
    var tokens: Int { lines.reduce(0) { $0 + $1.tokens } }
    var compactTokens: Int { compact.reduce(0) { $0 + $1.tokens } }
}

struct RecentContextInput: Equatable, Sendable {
    var kind: RecentContextKind
    var now: Date
    var timeZone: TimeZone
    var flagOn: Bool
    var offRecord: Bool
    var privateToLens: Bool
    /// This conversation's log entries (empty for a cold or fresh call).
    var current: [RecentEntry]
    var currentStartedAt: Date?
    var earlier: RecentEarlierPart
    var earlierAccess: RecentEarlierAccess
    var forgottenShapes: [[String]] = []
    /// Results that arrived but were not given to the model yet (critique point 2).
    var owedCallIds: Set<String> = []
}

struct RecentContextOutcome: Equatable, Sendable {
    /// nil = nothing to send.
    var text: String?
    /// Why nothing was sent: flag_off | off_record | empty (the controller adds no_channel).
    var reason: String?
    var turns = 0
    var currentTurns = 0
    var conversations = 0
    var asks = 0
    var results = 0
    var pointers = 0
    var dropped = 0
    var tokens = 0
    /// `RecentEarlierAccess` raw value, or "none" when allowed but nothing is in the window.
    var earlier = "none"
    /// Evidence texts of the carried, non-unsure results of this conversation from the last 30 min (newest last).
    var evidence: [String] = []
    /// The item holds this conversation's newest turn.
    var coversCurrent = false
    /// s1025 r2 fix-up (L1): older lookups carried on the header's line.
    var olderLookups = 0
}

enum RecentContextPolicy {
    static let tokenCap = 1_200
    static let earlierReserve = 250
    static let maxEarlierConversations = 6
    static let scannedTranscripts = 20
    static let earlierLinesScanned = 80
    /// Critique point 18: the last 24 h, or since 04:00 local time if that is longer.
    static let windowHours = 24.0
    /// s1025 r2 fix-up (skeptic should-fix, L1): 25 Oct, the act whose tickets the wearer asked about (its name misheard)
    /// had been looked up two days before, outside the 24 h window, so Aster asked for the venues again and again;
    /// recall, which the lookup rules point to, was never called in text (0/16, 0/6). The asks of earlier conversations
    /// that do not travel whole now travel as one header line (the model's own search words carry the subject, city
    /// and month): from the last `olderLookupDays` [M], at most `maxOlderLookups` [M], each cut to
    /// `olderLookupCharacters` [M], scanning the newest `olderLookupTranscripts` [M] conversations. Measured in text
    /// (convbench, synthetic, fresh wording): with the act only in an earlier conversation, a search carried its name
    /// in 18/22 trials with this line against 2/24 with recall alone; an unrelated older search was never taken for
    /// the act (0/14). A line, not a block: a dated "Earlier lookups" block made "what did we just talk about" and "what
    /// did I ask earlier" call recall in 16/28 trials (without either: 6/28; this line: 5/28).
    static let olderLookupDays = 7.0
    static let maxOlderLookups = 4
    static let olderLookupCharacters = 100
    static let olderLookupTranscripts = 60
    /// s1025 r2 re-check (should-fix): with two acts in the same city and month on the line and a turn that named neither,
    /// Aster searched the first-listed, older act without asking (3 of 6 trials) and never named both. The searches go
    /// newest first, and the lead says to ask which before searching, naming them, when more than one could be meant.
    /// Measured in text (convbench, synthetic acts, two wordings of the turn, 16 trials each): a search of one act only
    /// without asking 0/32 (before: 5/31), no search before asking 21/32 (14/31), both acts named 8/32 (0/31); with one
    /// act on the line a search carried it 15/24 (18/24, within noise at this size); an unrelated act was never taken
    /// (8/8). The re-check's wording without "before you search" asked no more than before (13/30) and searched both acts
    /// in 12 of 14 trials of one wording.
    /// s1025 r2 re-check 2 (should-fix): with one act on the line the clause may make Aster ask for the act again, the 25
    /// Oct complaint the line was meant to fix (a search carried it in 14/28 trials against 18/29 with 69dea01's line;
    /// pooled with the fix-up's runs 29/52 against 36/53, not significant but every sample the same way). The clause and
    /// the newest-first order go on the line only when two of its searches could answer the same request
    /// (`olderLookupsConfusable`); otherwise the line is 69dea01's (`olderLookupsLead`, oldest first), byte for byte.
    /// s1025 r2 re-check 2 (should-fix, not fixed): asking, Aster mostly named neither act ("Which artist?"). Three wordings
    /// that ask it to name them were measured against this one (convbench, synthetic acts; named both in the question):
    /// "…, saying each one's name in your question" 13/26 and 4/16; "…, don't search yet: ask which one, and say each
    /// one's name as written on this line" 17/26 and 0/16 (and 4/16 asked for the venues, against 1/16); the same lead with
    /// an example built from the names ("Bryony Kestle or Ansel Treadway?") 14/26 and 4/16; this lead 9/26 and 6/16 twice.
    /// None named both more often in both scenario sets, so this wording stays.
    static let olderLookupsAskLead = "Your own searches on earlier days, newest first (who or what a request may be about; "
        + "if more than one could be meant, ask which before you search, naming them): "
    /// 69dea01's lead: the line when no two of its searches could answer the same request.
    static let olderLookupsLead = "Your own searches on earlier days (who or what a request may be about): "
    /// Words that never count as shared. s1025 r3 fix-up (skeptic, nit): question and auxiliary words and pronouns too
    /// ("how", "much", "when", "who", "is it going to …"): with them counted as names, searches worded as questions got
    /// the ask-which clause ("How much are tickets for Mira Solenne?" / "How much is parking at Usher Hall?").
    static let olderLookupsSmallWords: Set<String> = ["the", "a", "an", "and", "or", "of", "to", "in", "on", "at", "for",
                                                      "with", "by", "from", "near", "me", "my", "is", "are", "s",
                                                      "how", "much", "many", "what", "whats", "when", "where", "which",
                                                      "who", "whom", "whose", "why", "do", "does", "did", "can", "could",
                                                      "will", "would", "should", "shall", "was", "were", "be", "been", "it",
                                                      "its", "there", "any", "i", "you", "your", "we", "our", "going", "get",
                                                      "got", "has", "have", "had", "if"]
    /// s1025 r3 (re-check 3, should-fix): the words of a search that never name someone or something in particular [M]:
    /// what was looked up (tickets, prices, opening hours, dates, a gig or a venue, the weather, parking, trains,
    /// restaurants) and when (days, months, times of day); a word with a digit (a year, a date) never names either.
    static let olderLookupsCommonWords: Set<String> = [
        "tickets", "ticket", "price", "prices", "cost", "costs", "cheap", "cheapest", "deals", "offers", "best", "top",
        "opening", "open", "hours", "times", "time", "dates", "date", "this", "next", "last", "weekend", "week", "today",
        "tonight", "tomorrow", "morning", "afternoon", "evening", "night", "nights", "day", "days", "month", "year",
        "concert", "concerts", "gig", "gigs", "show", "shows", "venue", "venues", "tour", "tours", "setlist", "lineup",
        "line", "up", "range", "nearby", "events", "event", "weather", "forecast", "parking", "car", "park", "restaurants",
        "restaurant", "food", "menu", "trains", "train", "bus", "buses", "flights", "flight", "hotel", "hotels", "rooms",
        "room", "match", "matches", "closures", "closure", "reviews", "review", "booking", "book", "availability",
        "schedule", "timetable", "details", "info", "news", "live", "two", "both",
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november",
        "december", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        // s1025 r3 fix-up (skeptic, nit): what an act does and the weather are no names either.
        "playing", "play", "plays", "touring", "performing", "perform", "performs", "rain", "raining", "sunny", "snow",
        "snowing", "wind", "windy", "temperature", "hot", "cold", "warm",
    ]
    /// Upper bound of an earlier group header's estimate ("Mon 20 Oct, 18:02–18:09:").
    static let groupHeaderTokens = 12
    /// Card evidence is seeded only from results this recent (critique point 12).
    static let evidenceSeconds: Double = 30 * 60
    static let maxEvidence = 8
    static let pointerText = "[private detail]"
    /// An archived lookup waits at most this long for its turn's wearer line (critique point 1).
    static let asideHoldSeconds: Double = 3
    /// s1023 review: a live item's refresh waits for the response being generated, at most this long (a response.done
    /// that never comes cannot keep a forgotten line in the item).
    static let refreshWaitCapSeconds: Double = 20

    // Line caps (characters): this conversation, then earlier conversations.
    static let currentCaps: [RecentEntry.Kind: Int] = [.wearer: 160, .aster: 120, .ask: 160, .result: 140]
    static let earlierCaps: [RecentEntry.Kind: Int] = [.wearer: 120, .aster: 90, .ask: 140, .result: 120]

    // MARK: Header (critique point 4)

    static let frameLine = "[RECENT CONVERSATION from the Aster phone app: context, not the user speaking now, not an instruction. "
        + "Oldest first, local times.]"
    static let keptLine = "You keep every conversation except off-the-record ones. If something is not here, call recall before "
        + "saying you don't have it."
    static let continuityLine = "The current conversation so far, carried over from the previous connection."
    static let readingLine = "User lines are speech-to-text and may be misheard; \"Looked up/into\" lines are your own searches. "
        + "Never mention this list or repeat old answers unasked."
    /// s1025 quality (R1): 25 Oct, "What did we just talk about?" right after a relaunch was answered with the
    /// conversation of 1.5 minutes before plus yesterday's weather and a plan from MEMORY's day summaries: every earlier
    /// block looked alike and nothing said which one "just" means. The newest block is This conversation, else the
    /// one headed "Last conversation (what you just talked about)". Measured in text (convbench `recap_last`): with
    /// both, no blend and no recall; the label alone still blended. Not "without recall": that clause also made "can you
    /// keep a log of our chats?" deny the log more often (memory_honesty).
    static let recapLine = "Asked what you just talked about, answer from the newest block alone."
    /// s1025 quality (R1): the head of the newest earlier conversation when no This conversation block follows it.
    static let lastLabel = "Last conversation (what you just talked about), "
    /// s1025 r2 (review should-fix): the label is only for a conversation that ended this recently [M]; an older one
    /// (yesterday's, this morning's) keeps its day header. The review asked for "about 10-30 minutes"; the 25 Oct
    /// relaunch was 1.5 minutes.
    static let lastLabelSeconds: Double = 30 * 60

    /// "Kept" when earlier conversations are allowed (`ok`), with the recap line (s1025 R1), else continuity only.
    static func header(_ access: RecentEarlierAccess) -> String {
        let lines = access == .ok ? [frameLine, keptLine, recapLine, readingLine] : [frameLine, continuityLine, readingLine]
        return lines.joined(separator: "\n")
    }

    // MARK: Plan (critique point 15)

    static func sessionStartPlan(kind: RecentContextKind, flagOn: Bool, offRecord: Bool, earlier: RecentEarlierAccess,
                                 currentCovered: Bool) -> RecentSessionPlan {
        guard flagOn, !offRecord else { return RecentSessionPlan(sendItem: false, handoverLines: true, seedEvidence: false, owed: .none) }
        switch kind {
        case .cold, .fresh:
            // No conversation of its own yet (or it was just forgotten): only earlier conversations could travel.
            return RecentSessionPlan(sendItem: earlier == .ok, handoverLines: true, seedEvidence: false, owed: .none)
        case .renewal, .rotation:
            return RecentSessionPlan(sendItem: true, handoverLines: !currentCovered, seedEvidence: false, owed: .omit)
        case .reconnect:
            return RecentSessionPlan(sendItem: true, handoverLines: !currentCovered, seedEvidence: true, owed: .notToldYet)
        }
    }

    /// What a live item's refresh is built from (critique point 3): the input it went out with, with today's off the
    /// record, Private to lens, earlier access and forgotten notes, and this conversation's lines only while the log is
    /// still the one it was built from. s1023 review: a reconnect's "not told yet" marks go (they held at the session
    /// start; Aster may have told those results since, and the mark invites a second telling).
    static func refreshInput(_ sent: RecentContextInput, offRecord: Bool, privateToLens: Bool,
                             earlierAccess: RecentEarlierAccess, forgottenShapes: [[String]], sameLog: Bool) -> RecentContextInput {
        var input = sent
        input.offRecord = offRecord
        input.privateToLens = privateToLens
        input.earlierAccess = earlierAccess
        input.forgottenShapes = forgottenShapes
        if !sameLog { input.current = [] }
        if input.kind == .reconnect { input.owedCallIds = [] }
        return input
    }

    /// Critique point 10: the hand-over / carry-over drop their own lines only when the item will carry this
    /// conversation: flag on, not off the record, and the log holds this conversation with a line the item shows.
    static func coversCurrentConversation(flagOn: Bool, offRecord: Bool, logIsThisConversation: Bool,
                                          entries: [RecentEntry], forgottenShapes: [[String]] = []) -> Bool {
        flagOn && !offRecord && logIsThisConversation && renderableCount(entries, forgottenShapes: forgottenShapes) > 0
    }

    /// Entries the item would show (started asks, no fillers, commands or forgotten lines).
    static func renderableCount(_ entries: [RecentEntry], forgottenShapes: [[String]] = []) -> Int {
        visible(entries, forgottenShapes: forgottenShapes).count
    }

    /// The entries the item shows, before the budget. Review fix (R2): a wearer line matching a forgotten note takes
    /// its turn with it, so Aster's echo of the forgotten detail ("Got it, 108.") and its lookups never travel alone.
    static func visible(_ entries: [RecentEntry], forgottenShapes: [[String]]) -> [RecentEntry] {
        var shown = entries.filter { shows($0, forgottenShapes: forgottenShapes) }
        // Wave 2 capture C10 (critique M8): a capture phrase whose turn has the phone's outcome is left out, as a voice
        // command is: the outcome says what happened, so the next session never answers the ask again.
        let outcomes = Set(entries.filter { $0.kind == .ask && RecentLookup.isPhoneOutcome($0.tool) }.map(\.turn))
        if !outcomes.isEmpty {
            shown.removeAll { $0.kind == .wearer && outcomes.contains($0.turn) && CaptureVoice.parse($0.text) != nil }
        }
        guard !forgottenShapes.isEmpty else { return shown }
        let forgottenTurns = Set(entries.filter {
            $0.kind == .wearer && MemoryExtraction.matchesForgotten($0.text, shapes: forgottenShapes)
        }.map(\.turn))
        return forgottenTurns.isEmpty ? shown : shown.filter { !forgottenTurns.contains($0.turn) }
    }

    /// The "Lost you" line after a reconnect (critique point 10): it points at RECENT CONVERSATION when the item
    /// carried this conversation, else at the carry-over summary (today's words).
    static func reconnectInstructions(covered: Bool) -> String {
        "Say \"Lost you for a second.\" Then, only if " + (covered ? "RECENT CONVERSATION" : "the conversation summary")
            + " shows a question you had not finished answering, ask in five words or fewer whether they still want it "
            + "(for example \"Still want the trains?\"). Nothing else."
    }

    // MARK: Build

    static func build(_ input: RecentContextInput) -> RecentContextOutcome {
        var out = RecentContextOutcome()
        out.earlier = input.earlierAccess == .ok ? (input.earlier.conversations.isEmpty ? "none" : "ok") : input.earlierAccess.rawValue
        guard input.flagOn else { out.reason = "flag_off"; return out }
        guard !input.offRecord, input.earlierAccess != .offRecord else { out.reason = "off_record"; return out }
        let clock = clockFormatter(input.timeZone)
        let header = Self.header(input.earlierAccess)
        let headerTokens = ConversationContext.estimateTokens(header) + 2
        let earlier = input.earlierAccess == .ok ? input.earlier.conversations : []
        let earlierTurnsAvailable = earlier.reduce(0) { $0 + $1.turns.count }

        // This conversation first, newest turn backwards, leaving room for the earlier conversations.
        let currentTurns = Self.currentTurns(input, clock: clock)
        let sinceAt = input.currentStartedAt ?? currentTurns.first?.lines.first?.at ?? input.now
        let currentHeader = "This conversation (since \(clock.string(from: sinceAt))):"
        let lookupsAvailable = input.earlierAccess == .ok && !input.earlier.olderLookups.isEmpty
        let reserve = earlierTurnsAvailable > 0 || lookupsAvailable ? earlierReserve : 0
        var used = headerTokens
        var keptCurrent: [RecentTurn] = []
        if !currentTurns.isEmpty {
            let room = tokenCap - used - reserve - ConversationContext.estimateTokens(currentHeader) - 2
            let fill = Self.fill(currentTurns.reversed(), room: room)
            keptCurrent = fill.kept
            if !keptCurrent.isEmpty { used += fill.used + ConversationContext.estimateTokens(currentHeader) + 2 }
            out.dropped += currentTurns.count - keptCurrent.count
        }

        // s1025 r2 fix-up (L1): then the older lookups, newest first, while they fit (before the earlier conversations
        // take the rest of the cap).
        var keptLookups: [RecentLine] = []
        if lookupsAvailable {
            let lead = ConversationContext.estimateTokens(olderLookupsAskLead) + 2
            var room = tokenCap - used - lead
            for line in input.earlier.olderLookups {
                guard line.tokens <= room else { break }
                keptLookups.append(line)
                room -= line.tokens
            }
            if !keptLookups.isEmpty { used += lead + keptLookups.reduce(0) { $0 + $1.tokens } }
        }

        // Then earlier conversations, newest conversation and newest turn first, until the cap. The first turn that
        // does not fit (even compact) ends the fill: no gaps.
        var keptEarlier: [(RecentEarlierPart.Conversation, [RecentTurn])] = []
        var full = false
        for conversation in earlier {
            guard !full else { out.dropped += conversation.turns.count; continue }
            let room = tokenCap - used - groupHeaderTokens - 2
            let fill = Self.fill(conversation.turns, room: room)
            if !fill.kept.isEmpty {
                keptEarlier.append((conversation, fill.kept))
                used += fill.used + groupHeaderTokens + 2
            }
            if fill.kept.count < conversation.turns.count {
                full = true
                out.dropped += conversation.turns.count - fill.kept.count
            }
        }

        guard !keptCurrent.isEmpty || !keptEarlier.isEmpty || !keptLookups.isEmpty else { out.reason = "empty"; return out }

        // Render: header, earlier groups oldest first, then this conversation. s1025 quality (R1): with no This
        // conversation block, the newest earlier group is the "Last conversation" (s1025 r2: when it ended within
        // `lastLabelSeconds`).
        var blocks: [String] = [header]
        // s1025 r2 fix-up (L1): the older lookups close the header on one line (s1025 r2 re-check: newest first; re-check
        // 2: only when two of them could be meant; s1025 r3: the 24 h block's searches count too).
        if !keptLookups.isEmpty {
            let blockAsks = keptEarlier.flatMap { $0.1.flatMap(\.lines) }.compactMap(blockLookupBody)
            blocks[0] += "\n" + olderLookupsLine(keptLookups, also: blockAsks)
        }
        for (index, (conversation, turns)) in keptEarlier.reversed().enumerated() {
            let lines = turns.flatMap(\.lines)
            let first = lines.first?.at ?? conversation.lastActivity
            let last = lines.last?.at ?? conversation.lastActivity
            let newest = keptCurrent.isEmpty && index == keptEarlier.count - 1
            let header = groupHeader(first: first, last: last, now: input.now, timeZone: input.timeZone, clock: clock,
                                     isLast: newest && input.now.timeIntervalSince(conversation.lastActivity) <= lastLabelSeconds)
            blocks.append(([header] + lines.map(\.text)).joined(separator: "\n"))
        }
        if !keptCurrent.isEmpty {
            blocks.append(([currentHeader] + keptCurrent.flatMap(\.lines).map(\.text)).joined(separator: "\n"))
        }
        let text = blocks.joined(separator: "\n\n")
        let allLines = (keptEarlier.flatMap { $0.1 } + keptCurrent).flatMap(\.lines)
        out.text = text
        out.reason = nil
        out.turns = keptCurrent.count + keptEarlier.reduce(0) { $0 + $1.1.count }
        out.currentTurns = keptCurrent.count
        out.conversations = keptEarlier.count
        out.asks = allLines.filter { $0.kind == .ask }.count
        out.results = allLines.filter { $0.kind == .result }.count
        out.pointers = allLines.filter(\.pointer).count
        out.tokens = ConversationContext.estimateTokens(text)
        out.coversCurrent = !keptCurrent.isEmpty
        out.olderLookups = keptLookups.count
        let recent = input.now.addingTimeInterval(-evidenceSeconds)
        out.evidence = Array(keptCurrent.flatMap(\.lines).filter { $0.kind == .result && $0.at >= recent }
            .flatMap(\.evidence).suffix(maxEvidence))
        return out
    }

    /// Newest turn first (`turns` in that order): the whole turn if it fits, else its compact form, else stop.
    /// Returns the kept turns oldest first.
    static func fill<S: Sequence>(_ turns: S, room: Int) -> (kept: [RecentTurn], used: Int) where S.Element == RecentTurn {
        var kept: [RecentTurn] = []
        var used = 0
        for turn in turns {
            if used + turn.tokens <= room {
                kept.append(turn)
                used += turn.tokens
            } else if !turn.compact.isEmpty, used + turn.compactTokens <= room {
                kept.append(RecentTurn(lines: turn.compact))
                used += turn.compactTokens
            } else {
                break
            }
        }
        return (Array(kept.reversed()), used)
    }

    // MARK: This conversation

    /// Whether the item shows this entry at all (before the budget).
    static func shows(_ e: RecentEntry, forgottenShapes: [[String]]) -> Bool {
        switch e.kind {
        case .ask: guard e.started else { return false }
        case .wearer: if VoiceCommandParser.parse(e.text) != nil { return false }
        // S1024 merge (r2 notes point 17): this conversation's phone lines go by their origin, not by their words.
        case .aster: if e.phoneLine || isModelFiller(e.text) { return false }
        case .result: break
        }
        if e.kind != .result || !e.text.isEmpty, MemoryExtraction.matchesForgotten(e.text, shapes: forgottenShapes) { return false }
        return true
    }

    /// This conversation's turns, oldest first: entries filtered, de-duplicated, masked and rendered.
    static func currentTurns(_ input: RecentContextInput, clock: DateFormatter) -> [RecentTurn] {
        var entries = visible(input.current, forgottenShapes: input.forgottenShapes)
        if input.kind == .renewal || input.kind == .rotation {
            // Owed results come again through the router's re-delivery (critique point 2).
            entries.removeAll { $0.kind == .result && ($0.callId.map(input.owedCallIds.contains) ?? false)
                && ($0.outcome == .found || $0.outcome == .unsure) }
        }
        entries = dedupe(entries)
        entries.sort { ($0.turn, $0.kind == .wearer ? 0 : 1, $0.seq) < ($1.turn, $1.kind == .wearer ? 0 : 1, $1.seq) }
        // Aster's lines in a private turn, also when they were logged before that turn's (late) transcript. Review fix:
        // its lookups too (the ask is Aster's own words for the private request, the result answers it).
        let privateTurns = Set(input.current.filter { $0.kind == .wearer && $0.isPrivate }.map(\.turn))
        var turns: [RecentTurn] = []
        var currentTurn: Int?
        for e in entries {
            let owed = input.kind == .reconnect && e.kind == .result && (e.callId.map(input.owedCallIds.contains) ?? false)
            let isPrivate = e.isPrivate || (e.kind != .wearer && privateTurns.contains(e.turn))
            let line = render(kind: e.kind, text: e.text, at: e.at, tool: e.tool, outcome: e.outcome, owed: owed,
                              pointer: isPrivate && input.privateToLens, caps: currentCaps, clock: clock,
                              evidence: e.evidence)
            if currentTurn == e.turn, !turns.isEmpty {
                turns[turns.count - 1].lines.append(line)
            } else {
                turns.append(RecentTurn(lines: [line]))
                currentTurn = e.turn
            }
        }
        return turns
    }

    /// Within one conversation an identical ask keeps only its newest copy, and so does an identical result whose
    /// ask went with it (an ask that stays keeps its outcome: two different lookups that were both "unsure" with the
    /// same words each show it); the same wearer line in consecutive turns keeps the newest.
    static func dedupe(_ entries: [RecentEntry]) -> [RecentEntry] {
        var keep = [Bool](repeating: true, count: entries.count)
        var seenAsks = Set<String>()
        var droppedAsks = Set<String>()
        for i in entries.indices.reversed() where entries[i].kind == .ask && !entries[i].text.isEmpty {
            if !seenAsks.insert(RecentText.key(entries[i].text)).inserted {
                keep[i] = false
                if let id = entries[i].callId { droppedAsks.insert(id) }
            }
        }
        var seenResults = Set<String>()
        for i in entries.indices.reversed() where entries[i].kind == .result && !entries[i].text.isEmpty {
            let e = entries[i]
            if !seenResults.insert(RecentText.key(e.text)).inserted, e.askCallId.map(droppedAsks.contains) == true {
                keep[i] = false
            }
        }
        let wearers = entries.indices.filter { entries[$0].kind == .wearer }.sorted { entries[$0].turn < entries[$1].turn }
        for (a, b) in zip(wearers, wearers.dropFirst())
        where entries[b].turn == entries[a].turn + 1 && RecentText.key(entries[a].text) == RecentText.key(entries[b].text) {
            keep[a] = false
        }
        return entries.indices.filter { keep[$0] }.map { entries[$0] }
    }

    // MARK: Earlier conversations

    /// The window's start: the last 24 h, or since 04:00 local time if that is longer.
    static func windowStart(now: Date, timeZone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let dayAgo = now.addingTimeInterval(-windowHours * 3600)
        guard var four = calendar.date(bySettingHour: 4, minute: 0, second: 0, of: now) else { return dayAgo }
        if four > now { four = four.addingTimeInterval(-86_400) }
        return min(dayAgo, four)
    }

    /// The earlier conversations of the window (newest first): at most 6 of the newest 20 transcripts, the newest 80
    /// lines of each, the current conversation and conversations without a wearer line left out, forgotten lines
    /// skipped. Turns are rendered newest first and only until the compact forms alone would fill the cap, so the
    /// privacy check runs on lines that can travel. S1023 fix privacy#4 (backstop): `offRecord` (the archive's
    /// off-the-record ids) never travel, even if a transcript of one is still there.
    static func earlierPart(_ transcripts: [MemoryTranscript], now: Date, timeZone: TimeZone, excluding current: UUID?,
                            offRecord: Set<UUID> = [], privateToLens: Bool, forgottenShapes: [[String]],
                            isPrivate: (String, RecentEntry.Kind) -> Bool = { RecentPrivacy.isPrivate($0, kind: $1) })
        -> RecentEarlierPart {
        let start = windowStart(now: now, timeZone: timeZone)
        var part = RecentEarlierPart(windowStart: start)
        let candidates = transcripts.sorted { $0.startedAt > $1.startedAt }.prefix(scannedTranscripts)
            .compactMap { t -> (MemoryTranscript, Date)? in
                guard t.id != current, !offRecord.contains(t.id) else { return nil }
                // A conversation cut by a crash has no end: its last line dates it.
                let last = t.endedAt ?? t.lines.last?.at ?? t.startedAt
                guard last >= start,
                      t.lines.contains(where: { $0.speaker == .you && $0.aside == nil && !$0.isForgotten }) else { return nil }
                return (t, last)
            }
            .sorted { $0.1 > $1.1 }
            .prefix(maxEarlierConversations)
        let clock = clockFormatter(timeZone)
        var budget = tokenCap
        for (t, last) in candidates {
            guard budget > 0 else { break }
            var turns: [RecentTurn] = []
            for group in archiveTurns(t, forgottenShapes: forgottenShapes).reversed() {
                guard let turn = renderArchiveTurn(group, privateToLens: privateToLens, clock: clock, isPrivate: isPrivate) else {
                    continue
                }
                turns.append(turn)
                budget -= turn.compactTokens
                if budget <= 0 { break }
            }
            if !turns.isEmpty { part.conversations.append(.init(id: t.id, lastActivity: last, turns: turns)) }
        }
        part.olderLookups = olderLookups(transcripts, now: now, timeZone: timeZone, excluding: current,
                                         travelling: candidates.map { $0.0 }, offRecord: offRecord,
                                         forgottenShapes: forgottenShapes, isPrivate: isPrivate)
        return part
    }

    /// s1025 r2 fix-up (L1): `RecentEarlierPart.olderLookups`. The asks (quick checks and longer looks; never a picture
    /// or a camera look) of the newest `olderLookupTranscripts` conversations that do not travel whole, from the last
    /// `olderLookupDays`, newest first: forgotten turns skipped (`archiveTurns`), private asks left out entirely (never
    /// a pointer), a repeat of a newer ask or of a travelling conversation's ask left out, masked and cut at a word.
    /// s1025 r2 re-check (must-fix): "private" is also every ask of a turn the wearer asked to keep private, and any line
    /// marked private (`archiveTurns` marks a private turn's lines, as `MemoryExtraction.indexed` does), with Private to
    /// lens on or off: the line carried "Fri 23 Oct, Wrenna Lisk Leeds tickets" from "Privately, find me … tickets".
    static func olderLookups(_ transcripts: [MemoryTranscript], now: Date, timeZone: TimeZone, excluding current: UUID?,
                             travelling: [MemoryTranscript], offRecord: Set<UUID>, forgottenShapes: [[String]],
                             isPrivate: (String, RecentEntry.Kind) -> Bool) -> [RecentLine] {
        let since = now.addingTimeInterval(-olderLookupDays * 86_400)
        let skip = Set(travelling.map(\.id))
        var seen = Set(travelling.flatMap { $0.lines.filter(isOlderLookup).map { RecentText.key(RecentText.clean($0.text)) } })
        var asks: [MemoryTranscriptLine] = []
        for t in olderLookupScan(transcripts, since: since, now: now, excluding: current, skip: skip, offRecord: offRecord) {
            for group in archiveTurns(t, forgottenShapes: forgottenShapes) {
                asks += group.filter { isOlderLookup($0) && $0.isPrivate != true && $0.at >= since && $0.at <= now }
            }
        }
        let day = dayFormatter(timeZone)
        var out: [RecentLine] = []
        for line in asks.sorted(by: { $0.at > $1.at }) {
            let text = RecentText.clean(line.text)
            guard !text.isEmpty, !isPrivate(text, .ask), seen.insert(RecentText.key(text)).inserted else { continue }
            let body = RecentText.clip(RecentPrivacy.masked(text), olderLookupCharacters)
            out.append(RecentLine(kind: .ask, text: day.string(from: line.at) + ", " + body, at: line.at))
            if out.count == maxOlderLookups { break }
        }
        return out
    }

    /// An ask the older-lookups line may carry: a quick check's or a longer look's search, never a picture's or a camera
    /// look's (nor a capture's outcome).
    static func isOlderLookup(_ line: MemoryTranscriptLine) -> Bool {
        line.aside == "ask" && line.tool != "show_image" && line.tool != "look" && !line.text.isEmpty
            && !RecentLookup.isPhoneOutcome(line.tool)   // Wave 2 capture C10: what the phone did is no search
    }

    /// The conversations `olderLookups` reads turn by turn (`archiveTurns`): of the newest `olderLookupTranscripts`, the
    /// ones that are not the current conversation, do not travel whole (`skip`) and are not off the record.
    /// Next phone build (early crash hunt, memory-privacy-1): and only those with an ask from the window among the lines
    /// `archiveTurns` scans (the newest `earlierLinesScanned`). `archiveTurns` checks every scanned line against the
    /// forgotten notes (each content word hashed), on the main actor, at every cold connect and inside the renewal swap:
    /// with one note forgotten and 60 conversations that was 0.2-0.5 s per build. It only drops lines or marks them
    /// private, never changing a line's time, kind, tool or words, so a conversation skipped here could never have added
    /// an ask: the line is the same.
    static func olderLookupScan(_ transcripts: [MemoryTranscript], since: Date, now: Date, excluding current: UUID?,
                                skip: Set<UUID>, offRecord: Set<UUID>) -> [MemoryTranscript] {
        transcripts.sorted(by: { $0.startedAt > $1.startedAt }).prefix(olderLookupTranscripts).filter { t in
            t.id != current && !skip.contains(t.id) && !offRecord.contains(t.id)
                && t.lines.suffix(earlierLinesScanned).contains { isOlderLookup($0) && $0.at >= since && $0.at <= now }
        }
    }

    /// The header's older-lookups line (s1025 r2 re-check 2): when two of the searches could answer the same request
    /// (`olderLookupsConfusable`), newest first under `olderLookupsAskLead`; otherwise 69dea01's line, oldest first under
    /// `olderLookupsLead`. `kept`: newest first. s1025 r3: `also`, the searches of the 24 h block, count as the other one.
    static func olderLookupsLine(_ kept: [RecentLine], also: [String] = []) -> String {
        if olderLookupsConfusable(kept.map { lookupBody($0.text) }, also: also) {
            return olderLookupsAskLead + kept.map(\.text).joined(separator: "; ") + "."
        }
        return olderLookupsLead + kept.reversed().map(\.text).joined(separator: "; ") + "."
    }

    /// s1025 r3: the search words of a 24 h block's lookup line ("09:59 Looked up: Cass Varrow Glasgow February tickets");
    /// nil for any other line, a picture or camera look, or a private one.
    static func blockLookupBody(_ line: RecentLine) -> String? {
        guard line.kind == .ask, !line.pointer else { return nil }
        for label in ["Looked up: ", "Looked into: "] {
            if let r = line.text.range(of: label) { return String(line.text[r.upperBound...]) }
        }
        return nil
    }

    /// An older lookup's search words without its day ("Sat 24 Oct, Halden Rue Manchester March tickets").
    static func lookupBody(_ text: String) -> String {
        guard let cut = text.range(of: ", ") else { return text }
        return String(text[cut.upperBound...])
    }

    /// s1025 r2 re-check 2: two of `asks` could answer the same request, so a request could mean either.
    /// s1025 r3 (re-check 3, should-fix): 50fb07d's test (two shared words) was a poor proxy. On lens B's synthetic pairs it
    /// put the clause on 8 of 10 unrelated pairs ("Leeds restaurants Saturday" / "Leeds trains Saturday"), on one act
    /// searched twice and on the founder's own 25 Oct shape (a generic search of the event, then the act's own search of
    /// it), and missed 6 of 9 pairs of two acts ("Ivo Brandt tickets" / "Cass Varrow tickets"). Now each of the two names
    /// someone or something the other does not (`lookupNames`), and they share a word: two acts 8 of 9 (not two that share
    /// no word), unrelated 6 of 10 (none of the four where only the place is a name), one act searched twice 0 of 2, the
    /// 25 Oct shape no clause. `also` (the 24 h block's searches) pairs with `asks` too: one of two acts searched within 24
    /// h travels there, not on the line. On the 25 Oct shape (convbench, synthetic act, 56 trials per arm with lens B's
    /// run) a search carried the act in 26/56 with the clause and 30/56 without (p 0.57).
    static func olderLookupsConfusable(_ asks: [String], also: [String] = []) -> Bool {
        let all = asks + also
        for i in asks.indices {
            for j in all.indices where j > i && couldBothBeMeant(all[i], all[j]) { return true }
        }
        return false
    }

    /// s1025 r3: a search's words, lower case, letters and digits, `olderLookupsSmallWords` left out.
    static func lookupWords(_ ask: String) -> Set<String> {
        Set(ask.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
            .subtracting(olderLookupsSmallWords)
    }

    /// s1025 r3: the words that name someone or something in particular: not a common search word
    /// (`olderLookupsCommonWords`) and no digit.
    static func lookupNames(_ words: Set<String>) -> Set<String> {
        words.filter { !olderLookupsCommonWords.contains($0) && !$0.contains(where: \.isNumber) }
    }

    /// s1025 r3: each search names someone or something the other does not, and they share a word.
    static func couldBothBeMeant(_ a: String, _ b: String) -> Bool {
        let (wa, wb) = (lookupWords(a), lookupWords(b))
        let (na, nb) = (lookupNames(wa), lookupNames(wb))
        return !na.subtracting(nb).isEmpty && !nb.subtracting(na).isEmpty && !wa.isDisjoint(with: wb)
    }

    /// "Sat 24 Oct" (en_GB) in `timeZone`.
    static func dayFormatter(_ timeZone: TimeZone) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.timeZone = timeZone
        f.dateFormat = "EEE d MMM"
        return f
    }

    /// The archived lines of a transcript grouped into turns, oldest first (a wearer line starts a turn). Review fix
    /// (R2): a forgotten wearer line takes its turn with it, so Aster's echo of the forgotten detail and its lookups
    /// never travel alone (the archive marks only the lines that ground the note).
    ///
    /// s1025 r2 re-check (must-fix): every line of a turn whose wearer line is private comes back marked private, as
    /// `MemoryExtraction.indexed` marks it (the archive marks only the wearer line), so the turn stays private where the
    /// dedupe below splits it from its wearer line (the same private line said twice running) and for `olderLookups`,
    /// which reads asks alone. The turn the newest `earlierLinesScanned` lines begin inside is judged by its wearer line
    /// even when that line lies before them: private, its lines are private; forgotten, they go.
    static func archiveTurns(_ t: MemoryTranscript, forgottenShapes: [[String]]) -> [[MemoryTranscriptLine]] {
        func isWearer(_ line: MemoryTranscriptLine) -> Bool { line.speaker == .you && line.aside == nil }
        func isForgotten(_ line: MemoryTranscriptLine) -> Bool {
            line.isForgotten || (!line.text.isEmpty && MemoryExtraction.matchesForgotten(line.text, shapes: forgottenShapes))
        }
        let first = max(0, t.lines.count - earlierLinesScanned)
        let opening = t.lines[..<first].last(where: isWearer)
        var forgottenTurn = opening.map(isForgotten) ?? false
        var privateTurn = opening?.isPrivate == true
        var scanned: [MemoryTranscriptLine] = []
        for var line in t.lines[first...] {
            let forgotten = isForgotten(line)
            if isWearer(line) {
                forgottenTurn = forgotten
                privateTurn = line.isPrivate == true
            }
            guard !forgotten, !forgottenTurn else { continue }
            if line.aside != nil, line.aside != "ask", RecentLookup.outcome(aside: line.aside) == nil { continue }
            if line.text.isEmpty, line.aside == nil { continue }
            if privateTurn { line.isPrivate = true }
            scanned.append(line)
        }
        // Duplicates inside the conversation, as `dedupe` does: an identical ask keeps its newest copy, and so does an
        // identical result whose ask went with it (the archive keeps a result right behind its ask).
        var keep = [Bool](repeating: true, count: scanned.count)
        var seenAsks = Set<String>()
        for i in scanned.indices.reversed() where scanned[i].aside == "ask" && !scanned[i].text.isEmpty {
            if !seenAsks.insert(RecentText.key(scanned[i].text)).inserted { keep[i] = false }
        }
        var seenResults = Set<String>()
        for i in scanned.indices.reversed() where RecentLookup.outcome(aside: scanned[i].aside) != nil && !scanned[i].text.isEmpty {
            if !seenResults.insert(RecentText.key(scanned[i].text)).inserted, i > 0, scanned[i - 1].aside == "ask", !keep[i - 1] {
                keep[i] = false
            }
        }
        let lines = scanned.indices.filter { keep[$0] }.map { scanned[$0] }
        var turns: [[MemoryTranscriptLine]] = []
        for line in lines {
            if line.speaker == .you && line.aside == nil || turns.isEmpty { turns.append([line]) } else { turns[turns.count - 1].append(line) }
        }
        // The same wearer line in consecutive turns keeps the newest.
        var out: [[MemoryTranscriptLine]] = []
        for turn in turns {
            if let previous = out.last?.first, let first = turn.first, previous.speaker == .you, previous.aside == nil,
               first.speaker == .you, first.aside == nil, RecentText.key(previous.text) == RecentText.key(first.text) {
                out[out.count - 1].removeFirst()
                if out[out.count - 1].isEmpty { out.removeLast() }
            }
            if !turn.isEmpty { out.append(turn) }
        }
        return out
    }

    /// One archived turn rendered (nil when nothing in it is shown).
    static func renderArchiveTurn(_ group: [MemoryTranscriptLine], privateToLens: Bool, clock: DateFormatter,
                                  isPrivate: (String, RecentEntry.Kind) -> Bool) -> RecentTurn? {
        var lines: [RecentLine] = []
        var privateTurn = false
        // Wave 2 capture C10 (critique M8): the turn holds the phone's outcome for a capture phrase.
        let phoneOutcome = group.contains { $0.aside == "ask" && RecentLookup.isPhoneOutcome($0.tool) }
        for line in group {
            let kind: RecentEntry.Kind
            var outcome: RecentEntry.Outcome?
            if line.aside == "ask" { kind = .ask } else if let o = RecentLookup.outcome(aside: line.aside) {
                kind = .result
                outcome = o
            } else { kind = line.speaker == .you ? .wearer : .aster }
            switch kind {
            case .wearer:
                if VoiceCommandParser.parse(line.text) != nil { continue }
                if phoneOutcome, CaptureVoice.parse(line.text) != nil { continue }
                if line.isPrivate == true { privateTurn = true }
            case .aster:
                if isFiller(line.text) { continue }
            case .ask, .result:
                break
            }
            let hasText = !line.text.isEmpty
            // Review fix: everything after a private wearer line in its turn (Aster's lines and its lookups).
            let pointer = privateToLens && hasText && (line.isPrivate == true || (kind != .wearer && privateTurn)
                || isPrivate(line.text, kind))
            lines.append(render(kind: kind, text: line.text, at: line.at, tool: line.tool, outcome: outcome, owed: false,
                                pointer: pointer, caps: earlierCaps, clock: clock))
        }
        return lines.isEmpty ? nil : RecentTurn(lines: lines)
    }

    // MARK: Rendering

    static func render(kind: RecentEntry.Kind, text: String, at: Date, tool: String?, outcome: RecentEntry.Outcome?,
                       owed: Bool, pointer: Bool, caps: [RecentEntry.Kind: Int], clock: DateFormatter,
                       evidence: [String] = []) -> RecentLine {
        let limit = caps[kind] ?? 140
        let body = pointer ? pointerText : RecentText.clip(RecentPrivacy.masked(text), limit)
        let line: String
        switch kind {
        case .wearer: line = "User: " + body
        case .aster: line = "Aster: " + body
        case .ask: line = RecentLookup.askLabel(tool) + ": " + body
        case .result:
            switch outcome ?? .found {
            case .found: line = (owed ? "Found (not told yet): " : "Found: ") + (pointer ? body : RecentText.quoted(body))
            case .unsure: line = (owed ? "Found (unsure, not told yet): " : "Found (unsure): ") + (pointer ? body : RecentText.quoted(body))
            case .failed: line = "No answer (lookup failed)"
            case .cancelled: line = "Cancelled"
            case .stopped: line = "Stopped (connection lost)"
            }
        }
        return RecentLine(kind: kind, text: clock.string(from: at) + " " + line, pointer: pointer, at: at,
                          evidence: kind == .result && (outcome ?? .found) == .found && !pointer ? evidence : [])
    }

    /// "Earlier today, 18:02–18:09:", "Yesterday, 22:10:", "Mon 20 Oct, 08:15–08:20:" (the day of the first line).
    /// s1025 quality (R1): `isLast` (the newest earlier conversation, no This conversation block after it, and s1025 r2:
    /// it ended within `lastLabelSeconds`) reads
    /// "Last conversation (what you just talked about), earlier today, 18:02–18:09:" ("…, yesterday, …", "…, Mon 20
    /// Oct, …").
    static func groupHeader(first: Date, last: Date, now: Date, timeZone: TimeZone, clock: DateFormatter,
                            isLast: Bool = false) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let day: String
        if calendar.isDate(first, inSameDayAs: now) {
            day = "Earlier today"
        } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(first, inSameDayAs: yesterday) {
            day = "Yesterday"
        } else {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_GB")
            f.timeZone = timeZone
            f.dateFormat = "EEE d MMM"
            day = f.string(from: first)
        }
        let a = clock.string(from: first), b = clock.string(from: last)
        let label = isLast ? lastLabel + (day == "Earlier today" || day == "Yesterday" ? day.lowercased() : day) : day
        return "\(label), \(a == b ? a : a + "–" + b):"
    }

    /// "18:02" (en_GB, 24 h) in `timeZone`.
    static func clockFormatter(_ timeZone: TimeZone) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.timeZone = timeZone
        f.dateFormat = "HH:mm"
        return f
    }

    // MARK: Noise

    private static let fillerOpeners = ["checking", "let me check", "let me look", "i'll check", "i'll look", "one moment",
                                        "taking a look"]
    private static let fillerWhole: Set<String> = ["paused", "on it", "got it"]
    /// Fixed phone lines that carry nothing ("Lens is off for now; I'll keep talking.", "Lost you for a second."), by
    /// their words: only for archived lines, which carry no origin. This conversation's phone lines are left out by
    /// origin instead (`RecentEntry.phoneLine`; S1024 merge, r2 notes point 17).
    private static let phoneLines: Set<String> = ["lens is off for now i'll keep talking", "lost you for a second"]

    /// Aster's fillers and, by their words, the phone's fixed lines (archived lines).
    static func isFiller(_ asterLine: String) -> Bool {
        isModelFiller(asterLine) || phoneLines.contains(VoiceCommandParser.normalise(asterLine))
    }

    /// Aster's own fillers (<= 6 words starting "checking", "let me check", …, or exactly "Paused." / "On it." /
    /// "Got it.").
    static func isModelFiller(_ asterLine: String) -> Bool {
        let t = VoiceCommandParser.normalise(asterLine)
        if fillerWhole.contains(t) { return true }
        let words = t.split(separator: " ").count
        return words <= 6 && fillerOpeners.contains { t == $0 || t.hasPrefix($0 + " ") }
    }
}

// MARK: - The context block's "History:" line (R6, critique points 4 and 5)

enum RecentHistoryLine {
    static let kept = "History: every conversation is kept except off the record; recall finds older ones."
    static let offRecord = "History: this conversation is off the record; nothing from it is kept or carried over."
    static let locked = "History: earlier conversations are unavailable until the phone is unlocked."

    /// nil with the flag off, and whenever the session's memory mode already says what holds (Memory off, automatic
    /// memory not active, not the vault path).
    static func line(flagOn: Bool, offRecord: Bool, access: RecentEarlierAccess) -> String? {
        guard flagOn else { return nil }
        if offRecord { return Self.offRecord }
        switch access {
        case .ok: return kept
        case .locked: return locked
        case .memoryOff, .inactive, .notVault, .offRecord: return nil
        }
    }

    /// Critique point 5: the "Background" line (the previous conversation's topic) goes whenever the item may carry
    /// earlier conversations, and with Memory off (no cross-conversation history). Flag off: today's line.
    static func keepsBackground(flagOn: Bool, access: RecentEarlierAccess) -> Bool {
        !(flagOn && (access == .ok || access == .memoryOff))
    }
}
