// s1023 journal (J1/J2; docs/s1023/journal-design.md §4, §7): the conversation journal's schema v1 and its pure rules.
// Every conversation is kept as JSON Lines in Documents/conversations/conv-<start>-<id8>.jsonl, so a development session
// can read what was really said next to the probe log (AGENTS.md "Iterate from what was actually said", 23 Oct).
//
// - One JSON object per line, keys sorted. Every record carries `t`, `at` (UTC, ms: the probe `wall` format), `seq`
//   (per file, 0 = header) and, when known, `pseq` (the newest probe seq when it was made). Readers ignore unknown
//   types and keys.
// - Every text field passes `JournalMasking`: codes and account numbers read `[sealed]` (the memory sealer's rules),
//   and so does every sealed value the vault holds. "Remember privately" lines read `[private]`, lines heard while a
//   voice memo records read `[memo]` (the memo itself stays encrypted in the vault).
// - Tool outputs keep codes only (`JournalToolOutput`); memory tools never keep their note or any item text.
// - Mirrored probe events keep an allowlist of keys (`JournalMirror`).
// PURE (Foundation only; compiled into AsterPocketTests). Nothing here is hardware-verified.

import Foundation

/// One journal line before its envelope (`at`, `seq`, `pseq`): masked and bounded already.
typealias JournalFields = [String: JSONValue]

// MARK: - Schema

enum JournalSchema {
    static let version = 1
    static let folderName = "conversations"
    static let stateFileName = ".journal-state.json"
    static let filePrefix = "conv-"
    static let fileSuffix = ".jsonl"
    static let maxText = 4_000
    static let maxArgs = 4_000
    static let maxFactRow = 300
    static let maxSummary = 600
    static let maxTitle = 120
    static let maxURL = 300
    /// Scalar strings of a compact tool output and of mirrored event data.
    static let maxCode = 300
    static let maxEventString = 120
    static let maxRows = 8
    static let privateToken = "[private]"
    static let memoToken = "[memo]"
    static let forgottenToken = "[forgotten]"
}

// MARK: - Time and file names

enum JournalTime {
    /// ISO 8601 UTC with milliseconds, the probe `wall` format ("2026-10-23T21:41:26.848Z").
    static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    static func parse(_ text: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: text) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: text)
    }

    /// "20261023T214121Z" (UTC): file names sort by start.
    static func stamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d%02d%02dT%02d%02d%02dZ", c.year ?? 0, c.month ?? 0, c.day ?? 0,
                      c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
}

enum JournalFileName {
    /// The first 8 hex of the History / archive id, lowercased.
    static func id8(_ id: UUID) -> String { String(id.uuidString.lowercased().prefix(8)) }

    /// `conv-<start, yyyyMMdd'T'HHmmss'Z'>-<id8>.jsonl`.
    static func make(started: Date, id: UUID) -> String {
        JournalSchema.filePrefix + JournalTime.stamp(started) + "-" + id8(id) + JournalSchema.fileSuffix
    }

    /// (stamp, id8) of a journal file name, or nil for any other name (the state file, a temp file).
    static func parse(_ name: String) -> (stamp: String, id8: String)? {
        guard name.hasPrefix(JournalSchema.filePrefix), name.hasSuffix(JournalSchema.fileSuffix) else { return nil }
        let body = name.dropFirst(JournalSchema.filePrefix.count).dropLast(JournalSchema.fileSuffix.count)
        let parts = body.split(separator: "-")
        guard parts.count == 2, parts[0].count == 16, parts[1].count == 8,
              parts[1].allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        return (String(parts[0]), String(parts[1]))
    }
}

// MARK: - Bounds

enum JournalText {
    /// `text` cut to `max` characters; `cut` says whether anything was dropped.
    static func bounded(_ text: String, _ max: Int) -> (text: String, cut: Bool) {
        guard text.count > max else { return (text, false) }
        return (String(text.prefix(max)), true)
    }
}

// MARK: - Masking (§7)

enum JournalMasking {
    /// Codes, PINs, passwords and account numbers by the memory sealer's own rules (`MemorySealer.seal`), then every
    /// sealed value the vault holds (the same set `ToolRouter.redactSealed` uses). With memory off there are no vault
    /// values, so only the rules apply. The sealer can over-seal ("the code review"); that is the safe side.
    static func mask(_ text: String, sealedValues: [String]) -> String {
        guard !text.isEmpty else { return text }
        let ruled = MemoryMasking.masked(text, spans: MemorySealer.seal(text, askedPrivate: false))
        guard !sealedValues.isEmpty else { return ruled }
        return MemorySendAudit.redact(ruled, sealedValues: sealedValues).text
    }

    /// Every string leaf of a JSON value masked and cut to `limit` characters. `cut` is set when a leaf was cut.
    static func maskLeaves(_ value: JSONValue, sealedValues: [String], limit: Int, cut: inout Bool) -> JSONValue {
        switch value {
        case .string(let s):
            let b = JournalText.bounded(mask(s, sealedValues: sealedValues), limit)
            if b.cut { cut = true }
            return .string(b.text)
        case .array(let a):
            return .array(a.map { maskLeaves($0, sealedValues: sealedValues, limit: limit, cut: &cut) })
        case .object(let o):
            return .object(o.mapValues { maskLeaves($0, sealedValues: sealedValues, limit: limit, cut: &cut) })
        default:
            return value
        }
    }

    /// Every string leaf replaced by `[private]` (numbers and flags kept: they are codes).
    static func privateLeaves(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string: return .string(JournalSchema.privateToken)
        case .array(let a): return .array(a.map(privateLeaves))
        case .object(let o): return .object(o.mapValues(privateLeaves))
        default: return value
        }
    }

    static func stringLeaves(_ value: JSONValue) -> [String] {
        switch value {
        case .string(let s): return [s]
        case .array(let a): return a.flatMap(stringLeaves)
        case .object(let o): return o.keys.sorted().flatMap { stringLeaves(o[$0] ?? .null) }
        default: return []
        }
    }
}

// MARK: - "Remember privately" (§7, critique C6)

/// The archive's private-line rule (`MemoryAutoLearner.privateLine`), widened for the journal, which sees every line
/// (side talk and late lines too): a line that asks for privacy is `[private]`, and so is EVERY wearer line in the
/// 60 s after a bare "remember something privately" (the archive marks only the next one; over-marking is safe). A
/// memory tool's arguments (`remember`, `save_note`, `propose_memory` carry the fact) are `[private]` when a private
/// line came within the window or the fact itself asks for privacy. S1023 fix privacy#3: so are Aster's lines in a
/// private turn (the extractor and RECENT CONVERSATION already withhold them).
struct JournalPrivacyTracker: Equatable, Sendable {
    static let memoryTools: Set<String> = ["remember", "save_note", "propose_memory"]
    static let window = MemorySaveIntent.carryWindowSeconds
    static let maxPrivateItems = 32

    private(set) var carryUntil: Date?
    /// s1025 r3 fix-up: how many more turns the window is renewed for ("Keep the next two questions private.").
    private(set) var carryLeft = 1
    private(set) var lastPrivateAt: Date?
    /// The last wearer line that was not late was private: the current turn is private until the next one (side talk
    /// can make a turn private but never ends one; Aster's reply to that turn may still follow).
    private(set) var turnPrivate = false
    /// Input items whose wearer line was private, oldest first (bounded): a response that answers one is private.
    private(set) var privateItems: [String] = []
    /// s1025 r3 fix-up: "Keep this conversation private." came: every later wearer line is private.
    private(set) var restPrivate = false

    /// One wearer line, in arrival order. True = write it as `[private]`. `late`: the transcript of an earlier turn (it
    /// never starts or ends the current one); `item`: its input item, remembered when the line is private.
    /// s1025 r3 (re-check 3, should-fix): a request that only points back ("Keep that private.") carries nothing to the
    /// next lines (`MemorySaveIntent.carriesPrivateToNext`, the archive's rule); the turn before it is made private in
    /// place by the store (`JournalPrivateTurn`). s1025 r3 fix-up: after "Keep this conversation private." every line is.
    mutating func wearerLine(_ text: String, at: Date, item: String? = nil, late: Bool = false,
                             sideTalk: Bool = false) -> Bool {
        let asks = MemorySaveIntent.asksPrivate(text)
        var isPrivate = asks || restPrivate
        if let until = carryUntil, at <= until {
            isPrivate = true
            if !late, !sideTalk, carryLeft > 1 {
                carryLeft -= 1
                carryUntil = at.addingTimeInterval(Self.window)
            }
        }
        if MemorySaveIntent.carriesPrivateToNext(text) {
            carryUntil = at.addingTimeInterval(Self.window)
            let scope = MemorySaveIntent.privateScope(text)
            carryLeft = scope?.direction == .forward ? max(1, scope?.turns ?? 1) : 1
        }
        if MemorySaveIntent.privateScope(text)?.rest == true { restPrivate = true }
        if isPrivate { lastPrivateAt = at }
        if !late, isPrivate || !sideTalk { turnPrivate = isPrivate }
        if isPrivate, let item, !privateItems.contains(item) {
            privateItems.append(item)
            if privateItems.count > Self.maxPrivateItems { privateItems.removeFirst() }
        }
        return isPrivate
    }

    /// S1023 fix privacy#3: one Aster line (its transcript, or the reply so far at `response.done`). True = write it as
    /// `[private]`: the current turn is private, a private wearer line came within the window (over-marking is the safe
    /// side), or the response answers a private wearer item. A private line that lands after the reply (its transcript
    /// often does) privatises the reply in place instead (`ConversationJournalStore`).
    func asterLine(at: Date, answering item: String? = nil) -> Bool {
        if turnPrivate { return true }
        if let last = lastPrivateAt, abs(at.timeIntervalSince(last)) <= Self.window { return true }
        return item.map(privateItems.contains) ?? false
    }

    /// "Remember something privately" / "remember the next thing privately": the request carries no fact of its own (a
    /// request must first ask for privacy by `MemorySaveIntent.asksPrivate`, the archive's own test). s1025 r2 re-check 2:
    /// the archive's own filler list (`MemorySaveIntent.bareRequestFiller`), so "Keep the next one private." carries here
    /// too ("remember", "keep" and "note" were never content words).
    static func isBareRequest(_ text: String) -> Bool {
        MemoryGrounding.contentWords(text).allSatisfy { MemorySaveIntent.bareRequestFiller.contains($0) }
    }

    /// s1025 r3: an input item whose turn a later request made private ("Keep that private."): a response that answers it
    /// is private, as for a private wearer line.
    mutating func notePrivateItem(_ item: String) {
        guard !privateItems.contains(item) else { return }
        privateItems.append(item)
        if privateItems.count > Self.maxPrivateItems { privateItems.removeFirst() }
    }

    /// A memory tool call's arguments are written as `[private]`.
    func toolIsPrivate(name: String, arguments: String, at: Date) -> Bool {
        guard Self.memoryTools.contains(name) else { return false }
        if let last = lastPrivateAt, abs(at.timeIntervalSince(last)) <= Self.window { return true }
        let leaves = JSONValue.decode(Data(arguments.utf8)).map(JournalMasking.stringLeaves) ?? [arguments]
        return leaves.contains(where: MemorySaveIntent.asksPrivate)
    }
}

/// s1025 r3 (re-check 3, should-fix): a record of a turn made private after it was written ("Keep that private." after a
/// search), or of a call made in such a turn: every text it holds reads `[private]` (the wearer's and Aster's lines with
/// their length, a call's arguments and the output's free text, a result's query, answer, facts, figure, numbers and
/// source titles and domains, a card's summary, source links), as `JournalForget.redactTurn` forgets one. Codes, numbers
/// of a tool's output, flags and times stay. nil when it holds no text (or only text already private).
/// s1025 r3 privacy unit: a card keeps its summary's length too, as a line does.
enum JournalPrivateTurn {
    static func privatise(_ record: JournalFields) -> JournalFields? {
        guard let t = record["t"]?.stringValue, t == "you" || JournalForget.turnTypes.contains(t),
              record["private"] != .bool(true), record["memo"] != .bool(true) else { return nil }
        var out = record
        var changed = false
        if t == "you" || t == "aster" {
            guard let text = record["text"]?.stringValue, !text.isEmpty else { return nil }
            out["text"] = .string(JournalSchema.privateToken)
            out["len"] = .int(text.count)
            out["truncated"] = nil
            changed = true
        } else {
            if t == "card", let summary = record["summary"]?.stringValue, !summary.isEmpty,
               summary != JournalSchema.privateToken {
                out["len"] = .int(summary.count)
            }
            for key in ["summary", "answer", "query", "args_raw"] {
                guard let s = record[key]?.stringValue, !s.isEmpty, s != JournalSchema.privateToken else { continue }
                out[key] = .string(JournalSchema.privateToken)
                changed = true
            }
            for key in ["args", "facts", "fact", "numbers", "links"] {
                if let value = record[key] { out[key] = privateLeaves(value, changed: &changed) }
            }
            if let sources = record["sources"]?.arrayValue {
                out["sources"] = .array(sources.map { source -> JSONValue in
                    // s1025 r3 fix-up (skeptic, nit): the domain too ("halloway-jewellers.example" names the search).
                    guard var o = source.objectValue else { return source }
                    for key in ["title", "domain"] {
                        if let value = o[key] { o[key] = privateLeaves(value, changed: &changed) }
                    }
                    return .object(o)
                })
            }
            if var o = record["out"]?.objectValue {
                for key in ["note", "say", "caption"] {
                    if let value = o[key] { o[key] = privateLeaves(value, changed: &changed) }
                }
                out["out"] = .object(o)
            }
        }
        guard changed else { return nil }
        out["private"] = true
        return out
    }

    private static func privateLeaves(_ value: JSONValue, changed: inout Bool) -> JSONValue {
        switch value {
        case .string(let s):
            guard !s.isEmpty, s != JournalSchema.privateToken else { return value }
            changed = true
            return .string(JournalSchema.privateToken)
        case .array(let a): return .array(a.map { privateLeaves($0, changed: &changed) })
        case .object(let o): return .object(o.mapValues { privateLeaves($0, changed: &changed) })
        default: return value
        }
    }
}

/// s1025 r3 privacy unit (P2): what a result made private says (its query, answer, facts, figure and source titles),
/// held in RAM only while its conversation is open (`ConversationJournalStore`, bounded). History records a result's
/// delivery after it with no call id: its source links and its cards (the result card, "Quick check: <query>"). They are
/// private too when they belong to it (`delivers`): a card that names its query or whose words it holds
/// (`MemoryGrounding.check` at the extraction share), a link with one of its sources' titles (never by site alone: two
/// searches' sources often share a maps or listings site).
struct JournalPrivateResult: Equatable, Sendable {
    private(set) var queries: [String] = []
    private(set) var texts: [String] = []
    private(set) var titles: Set<String> = []

    /// A result as it lands (`ConversationJournalStore.result`).
    init(query: String, result r: QuickSearchResult) {
        queries = query.isEmpty ? [] : [query]
        texts = [query, r.answer] + r.facts + (r.fact.map { [$0.value, $0.label] } ?? []) + r.sources.map(\.title)
        titles = Set(r.sources.map(\.title).filter { !$0.isEmpty }.map(Self.title))
    }

    /// A result record made private in place, from its fields before that (`ConversationJournalStore.privatiseTurn`).
    init?(record: JournalFields) {
        guard record["t"] == "result" else { return nil }
        let clear = { (s: String?) -> String? in s.flatMap { $0.isEmpty || $0 == JournalSchema.privateToken ? nil : $0 } }
        let titles = (record["sources"]?.arrayValue ?? []).compactMap { clear($0["title"]?.stringValue) }
        queries = [clear(record["query"]?.stringValue)].compactMap { $0 }
        texts = queries + [clear(record["answer"]?.stringValue), clear(record["fact"]?["value"]?.stringValue),
                           clear(record["fact"]?["label"]?.stringValue)].compactMap { $0 }
            + (record["facts"]?.arrayValue ?? []).compactMap { clear($0.stringValue) } + titles
        self.titles = Set(titles.map(Self.title))
    }

    /// Nothing to match (a result already private when it was made private again).
    var isEmpty: Bool { queries.isEmpty && texts.isEmpty && titles.isEmpty }

    /// A card of this result's delivery (its summary as History recorded it).
    func delivers(card summary: String) -> Bool {
        let lowered = summary.lowercased()
        // "Quick check: " + the query's first 80 characters (`toolRouterQuickRecorded`).
        if queries.contains(where: { $0.count >= 4 && lowered.contains(String($0.prefix(80)).lowercased()) }) { return true }
        guard !MemoryGrounding.contentWords(summary).isEmpty else { return false }
        return MemoryGrounding.check(fact: summary, sources: texts, share: MemoryExtraction.groundingShare).grounded
    }

    /// A source record of this result's delivery: a link to one of its sources (History copies the result's titles).
    func delivers(links: [JournalLink]) -> Bool {
        links.contains { titles.contains(Self.title($0.title)) }
    }

    /// A title as a result record keeps it (`JournalRecord.result`: cut to `maxTitle`).
    private static func title(_ s: String) -> String { JournalText.bounded(s, JournalSchema.maxTitle).text }
}

/// A wearer line's `addressed`, as heard when its transcript arrived. The current turn's: addressed by the window or
/// strict mode, or the line names Aster. A late transcript of an earlier turn: true when Aster answered that turn, false
/// when it was side talk (answered with `wait_for_user`), else nil: unknown (critique C1, the split turn whose own
/// response the next fragment cancelled; History drops such a line).
enum JournalAddressing {
    static func addressed(current: Bool, turnAddressed: Bool, namesAster: Bool, answered: Bool, sideTalk: Bool) -> Bool? {
        if current { return turnAddressed || namesAster }
        if answered { return true }
        if sideTalk { return false }
        return nil
    }
}

/// How a wearer line is written.
enum JournalLineKind: Equatable, Sendable {
    case clear
    /// "Remember privately …" (the tracker above): `[private]` with its length.
    case privateLine
    /// Critique C7: heard while a voice memo records (the memo stays encrypted in the vault): `[memo]` with its length.
    case memo
}

// MARK: - Records (§4)

enum JournalRecord {
    /// `field` = `text` masked and bounded; marks `truncated`.
    private static func put(_ f: inout JournalFields, _ key: String, _ text: String, _ max: Int, sealed: [String]) {
        let b = JournalText.bounded(JournalMasking.mask(text, sealedValues: sealed), max)
        f[key] = .string(b.text)
        if b.cut { f["truncated"] = true }
    }

    private static func opt(_ s: String?) -> JSONValue { s.map { .string($0) } ?? .null }

    static func header(conversation: UUID, started: Date, source: String, run: String?, build: JournalFields,
                       device: JournalFields, settings: JournalFields, topic: String? = nil, backfilled: Date? = nil,
                       backfillRun: String? = nil, after: String? = nil, sealed: [String] = []) -> JournalFields {
        var f: JournalFields = ["t": "header", "v": .int(JournalSchema.version), "conversation": .string(conversation.uuidString),
                                "started": .string(JournalTime.iso(started)), "source": .string(source), "run": opt(run),
                                "build": .object(build), "device": .object(device), "settings": .object(settings)]
        if let topic, !topic.isEmpty { put(&f, "topic", topic, JournalSchema.maxTitle, sealed: sealed) }
        if let backfilled { f["backfilled"] = .string(JournalTime.iso(backfilled)) }
        if let backfillRun { f["backfill_run"] = .string(backfillRun) }
        if let after { f["after"] = .string(after) }
        return f
    }

    /// A wearer line. `addressed` is as heard (nil = unknown: a late line whose turn was not answered, critique C1).
    static func you(text: String, item: String?, addressed: Bool?, late: Bool, sideTalk: Bool, kind: JournalLineKind,
                    spoke: String? = nil, spokeEnd: String? = nil, sealed: [String]) -> JournalFields {
        var f: JournalFields = ["t": "you", "item": opt(item), "addressed": addressed.map { .bool($0) } ?? .null,
                                "late": .bool(late), "side_talk": .bool(sideTalk)]
        switch kind {
        case .clear:
            put(&f, "text", text, JournalSchema.maxText, sealed: sealed)
        case .privateLine:
            f["text"] = .string(JournalSchema.privateToken)
            f["private"] = true
            f["len"] = .int(text.count)
        case .memo:
            f["text"] = .string(JournalSchema.memoToken)
            f["memo"] = true
            f["len"] = .int(text.count)
        }
        if let spoke { f["spoke"] = .string(spoke) }
        if let spokeEnd { f["spoke_end"] = .string(spokeEnd) }
        return f
    }

    /// An Aster line. `partial`: the reply so far, taken at `response.done` because no transcript arrived. `isPrivate`
    /// (S1023 fix privacy#3): a line in a "remember privately" turn is `[private]` with its length, as the wearer's is.
    static func aster(text: String, response: String?, textOnly: Bool, audioAt: String? = nil, partial: Bool = false,
                      isPrivate: Bool = false, sealed: [String]) -> JournalFields {
        var f: JournalFields = ["t": "aster", "response": opt(response), "mode": .string(textOnly ? "text" : "audio")]
        if isPrivate {
            f["text"] = .string(JournalSchema.privateToken)
            f["private"] = true
            f["len"] = .int(text.count)
        } else {
            put(&f, "text", text, JournalSchema.maxText, sealed: sealed)
        }
        if let audioAt { f["audio_at"] = .string(audioAt) }
        if partial { f["partial"] = true }
        return f
    }

    static func response(id: String?, status: String?, reason: String?, origin: String, item: String?, answered: Bool,
                         sideTalk: Bool, hadAudio: Bool, calls: [String]) -> JournalFields {
        var f: JournalFields = ["t": "response", "response": opt(id), "status": opt(status),
                                "reason": opt(reason.map { String($0.prefix(40)) }), "origin": .string(origin),
                                "item": opt(item), "answered": .bool(answered), "audio": .bool(hadAudio),
                                "calls": .array(calls.map { .string($0) })]
        if sideTalk { f["side_talk"] = true }
        return f
    }

    /// The parsed arguments (every string leaf masked) as `args`, or a masked raw copy as `args_raw` when they are not
    /// JSON or encode to more than 4,000 bytes. `isPrivate`: string leaves read `[private]` (critique C6).
    static func arguments(_ raw: String, isPrivate: Bool, sealed: [String], into f: inout JournalFields) {
        if let parsed = JSONValue.decode(Data(raw.utf8)), parsed.objectValue != nil || parsed.arrayValue != nil {
            var cut = false
            let value = isPrivate ? JournalMasking.privateLeaves(parsed)
                                  : JournalMasking.maskLeaves(parsed, sealedValues: sealed, limit: JournalSchema.maxArgs, cut: &cut)
            if value.encodedData().count <= JournalSchema.maxArgs {
                f["args"] = value
                if cut { f["truncated"] = true }
                return
            }
            let b = JournalText.bounded(value.encodedString(), JournalSchema.maxArgs)
            f["args_raw"] = .string(b.text)
            f["truncated"] = true
            return
        }
        if isPrivate {
            f["args_raw"] = .string(JournalSchema.privateToken)
        } else {
            put(&f, "args_raw", raw, JournalSchema.maxArgs, sealed: sealed)
        }
    }

    /// A completed call with its output (`ToolRouter.handleCompleted`). `muted`: the conversation moved on before the
    /// output was sent.
    static func tool(name: String, call: String, response: String?, arguments raw: String, output: JSONValue, ms: Double,
                     muted: Bool, isPrivate: Bool, sealed: [String]) -> JournalFields {
        var f: JournalFields = ["t": "tool", "name": .string(name), "call": .string(call), "response": opt(response),
                                "ok": .bool(ToolOutcome.ok(output)), "error": opt(ToolOutcome.errorCode(output)),
                                "ms": .double((ms * 10).rounded() / 10),
                                "out": JournalToolOutput.compact(name: name, output: output, sealed: sealed)]
        arguments(raw, isPrivate: isPrivate, sealed: sealed, into: &f)
        if muted { f["muted"] = true }
        if isPrivate { f["private"] = true }
        return f
    }

    /// Critique C8: a call that never reaches `handleCompleted` (its response was cancelled or incomplete, the
    /// `tool_dropped` set): its arguments are what the model understood.
    static func droppedCall(name: String, call: String, response: String?, arguments raw: String, reason: String,
                            isPrivate: Bool, sealed: [String]) -> JournalFields {
        var f: JournalFields = ["t": "call", "name": .string(name), "call": .string(call), "response": opt(response),
                                "dropped": .string(reason)]
        arguments(raw, isPrivate: isPrivate, sealed: sealed, into: &f)
        if isPrivate { f["private"] = true }
        return f
    }

    /// A quick check / longer look / research answer (`ToolRouter.storeResult`, the one funnel of all three).
    static func result(call: String, query: String, result r: QuickSearchResult, sealed: [String]) -> JournalFields {
        var f: JournalFields = ["t": "result", "call": .string(call), "unsure": .bool(r.unsure), "live": .bool(r.live),
                                "provider": opt(r.provider), "model": .string(r.model), "tier": opt(r.serviceTier),
                                "server_ms": .int(r.elapsedMs), "via_research": .bool(r.viaResearchFallback)]
        put(&f, "query", query, JournalSchema.maxText, sealed: sealed)
        put(&f, "answer", r.answer, JournalSchema.maxText, sealed: sealed)
        var cut = false
        f["facts"] = .array(r.facts.prefix(JournalSchema.maxRows).map { fact -> JSONValue in
            let b = JournalText.bounded(JournalMasking.mask(fact, sealedValues: sealed), JournalSchema.maxFactRow)
            if b.cut { cut = true }
            return .string(b.text)
        })
        if let fact = r.fact {
            f["fact"] = ["value": .string(JournalMasking.mask(fact.value, sealedValues: sealed)),
                         "label": .string(JournalMasking.mask(fact.label, sealedValues: sealed))]
        } else {
            f["fact"] = .null
        }
        // The numbers a "never gave me a price" question is checked against (a year alone is not one).
        let numberText = ([r.answer] + r.facts).joined(separator: " ")
        var numbers: [String] = []
        for token in CardFallback.numericTokens(in: numberText) where !token.isYearAlone && !numbers.contains(token.text) {
            numbers.append(token.text)
            if numbers.count == JournalSchema.maxRows { break }
        }
        f["numbers"] = .array(numbers.map { .string(JournalMasking.mask($0, sealedValues: sealed)) })
        f["sources"] = .array(r.sources.prefix(JournalSchema.maxRows).map { s -> JSONValue in
            let domain = s.url.flatMap { URL(string: $0)?.host } ?? s.feed ?? ""
            return ["title": .string(JournalText.bounded(s.title, JournalSchema.maxTitle).text), "domain": .string(domain)]
        })
        f["arms"] = .array(r.arms.map { arm -> JSONValue in ["arm": .string(arm.arm), "ms": arm.ms.map { .int($0) } ?? .null, "gate": .string(arm.gate)] })
        if cut { f["truncated"] = true }
        return f
    }

    /// s1023 review: a memory card (`isMemoryCard`) shows a note's own text, so it keeps its kind, `sent` and the
    /// summary's length only, as memory tools keep codes only (principle 2: the memory store is never copied; the
    /// Forgotten card would otherwise write the note again right after its redaction). Live and backfilled alike.
    static func card(kind: String, summary: String, sent: Bool, sealed: [String]) -> JournalFields {
        var f: JournalFields = ["t": "card", "kind": .string(String(kind.prefix(40))), "sent": .bool(sent)]
        if isMemoryCard(kind) {
            f["len"] = .int(summary.count)
        } else {
            put(&f, "summary", summary, JournalSchema.maxSummary, sealed: sealed)
        }
        return f
    }

    /// The model's `memory` card and the vault's `memory_saved` / `memory_recalled` / `memory_forgotten` cards.
    static func isMemoryCard(_ kind: String) -> Bool { kind == "memory" || kind.hasPrefix("memory_") }

    static func sources(_ links: [(title: String, url: String)], sealed: [String]) -> JournalFields {
        let rows: [JSONValue] = links.prefix(JournalSchema.maxRows).map { link in
            ["title": .string(JournalText.bounded(JournalMasking.mask(link.title, sealedValues: sealed), JournalSchema.maxTitle).text),
             "url": .string(JournalText.bounded(link.url, JournalSchema.maxURL).text)]
        }
        return ["t": "sources", "links": .array(rows)]
    }

    static func event(_ ev: String, data: JournalFields) -> JournalFields {
        ["t": "event", "ev": .string(ev), "data": .object(data)]
    }

    static func offRecord(source: String?) -> JournalFields {
        var f: JournalFields = ["t": "off_record"]
        if let source { f["source"] = .string(source) }
        return f
    }

    static func end(records: Int, dropped: Int) -> JournalFields {
        ["t": "end", "records": .int(records), "dropped": .int(dropped)]
    }

    static func run(_ id: String) -> JournalFields { ["t": "run", "run": .string(id)] }

    static func gap(dropped: Int, why: String) -> JournalFields { ["t": "gap", "dropped": .int(dropped), "why": .string(why)] }

    /// One encoded line (`\n`-terminated, keys sorted) with its envelope.
    static func line(_ fields: JournalFields, at: Date?, seq: Int, pseq: UInt64?) -> Data {
        var f = fields
        if let at { f["at"] = .string(JournalTime.iso(at)) }
        f["seq"] = .int(seq)
        if let pseq { f["pseq"] = .int(Int(clamping: pseq)) }
        var data = JSONValue.object(f).encodedData()
        data.append(0x0A)
        return data
    }
}

// MARK: - Compact tool output (§4.1)

enum JournalToolOutput {
    /// Scalars kept from any tool's output (strings <= 300, masked). Arrays become a count (`<key>_n`).
    static let keptKeys: Set<String> = ["ok", "status", "error", "reason", "note", "say", "count", "shown", "lens",
                                        "delivery", "saved", "list", "kind", "unsure", "provider", "caption"]
    /// Memory tools keep codes only: never the note (critique C6: `remember` may say "Saved: <note text>") and never
    /// an item, note or hit text (the memory store stays encrypted, design principle 2).
    static let memoryTools: Set<String> = ["recall", "saved_list", "schedule", "remember", "save_note", "propose_memory", "forget"]
    static let memoryKeys: Set<String> = ["ok", "status", "error", "reason", "saved", "count", "delivery", "list", "shown"]

    static func compact(name: String, output: JSONValue, sealed: [String]) -> JSONValue {
        guard case .object(let o) = output else { return .object([:]) }
        let keys = memoryTools.contains(name) ? memoryKeys : keptKeys
        var out: JournalFields = [:]
        for (key, value) in o {
            switch value {
            case .array(let a):
                out[key + "_n"] = .int(a.count)
            case .object:
                continue
            case .string(let s):
                guard keys.contains(key) else { continue }
                out[key] = .string(JournalText.bounded(JournalMasking.mask(s, sealedValues: sealed), JournalSchema.maxCode).text)
            default:
                guard keys.contains(key) else { continue }
                out[key] = value
            }
        }
        return .object(out)
    }
}

// MARK: - Mirrored probe events (§4.2)

enum JournalMirror {
    /// Event -> the keys kept. Every other event (and every `journal_*` event) is not journaled.
    static let allow: [String: Set<String>] = {
        var a: [String: Set<String>] = [
            "conv_connected": ["kind", "limit_s", "exchange_ms", "instructions_sha"],
            "conv_session_start": ["cfg", "model", "vad", "source"],
            // r2 follow-up: why a swap resumed nothing, and whether it asked the wearer to say it again.
            "conv_renew": ["phase", "mode", "why", "reason", "forced", "resumed_turn", "resume_skipped", "ask_again", "failures",
                           "elapsed_s", "overlap_s", "gap_ms"],
            "conv_rt_error": ["code", "message"],
            "conv_first_audio": ["eos_to_first_audio_ms", "turn", "source"],
            "conv_card": ["call_id", "kind", "shown_kind", "sent", "reason", "trimmed", "corrected"],
            "tool_result": ["name", "call_id", "phase", "ok", "error", "sources", "promoted"],
            "quick_still_checking": ["call_id"],
            "tool_rerun": ["name", "call_id", "started"],
            "memory_context_item": ["reason", "tokens"],
            "vad_split": ["gap_ms"],
        ]
        for ev in ["conv_reconnect_scheduled", "conv_reconnected", "conv_reconnected_transport"] { a[ev] = ["attempt", "delay_s"] }
        for ev in ["conv_pause", "conv_resume", "conv_resume_skipped"] { a[ev] = ["cause", "phase", "trigger", "ok", "why", "gap_s"] }
        for ev in ["conv_session_end", "conv_end_after_notice"] { a[ev] = ["reason", "cause", "duration_s", "turns"] }
        // Never `error` (a free description).
        for ev in ["conv_start_error", "conv_start_withdrawn"] { a[ev] = ["stage", "code", "status", "kind"] }
        for ev in ["conv_mic_lost", "mic_gate", "conv_route_fallback"] {
            a[ev] = ["spoken", "in_episode", "open", "reason", "from", "to", "code"]
        }
        for ev in ["conv_barge_in", "conv_interrupt"] { a[ev] = ["barge_kind", "source", "state"] }
        for ev in ["conv_voice_command", "conv_voice_command_ignored", "voice_cmd"] {
            a[ev] = ["command", "addressed", "strict", "hint", "lens"]
        }
        for ev in ["quick_result", "longer_result"] {
            a[ev] = ["call_id", "ok", "error", "ms", "server_ms", "provider", "unsure", "facts", "sources", "fact", "live",
                     "tier", "sibling", "via_research"]
        }
        for ev in ["memory_recall", "profile_saved"] {
            a[ev] = ["count", "conversations", "list", "private", "shown", "field", "changed", "kept_existing"]
        }
        for ev in ["lens_availability", "lens_loss_cause", "lens_honesty"] {
            a[ev] = ["from", "state", "cause", "removed", "tools", "reason"]
        }
        for ev in ["memo_start", "memo_stop"] { a[ev] = ["trigger", "gate_open", "seconds"] }
        // Wave 2 leave-now L18 (docs/wave2/leave-now-design.md §9): a leave card (a decision, a send and what it did, a
        // card leaving the lens) and a phone alert, codes, counts, flags and seconds only: never a title, place,
        // coordinate, station or line. An event is written into the open conversation, so this covers the cards inside
        // one. History drops a card when no conversation is current (`HistoryStore.appendCard`), so resting-frame cards
        // and the alerts outside a conversation are only in the probe log's `leave_*` events.
        a["leave_card"] = ["kind", "path", "decision", "why", "held_s", "sent", "reason", "engaged", "alert_kept",
                           "day_used", "trip_used", "cleared", "dismissed", "update"]
        a["leave_notice"] = ["op", "kind", "lead_s", "auth", "sound", "code"]
        // Wave 2 capture C8 (docs/wave2/capture-design.md §7, critique m20): one line per capture run, its outcome code and
        // milliseconds (ask to the end, ask to the card): never a title, date, place or the wearer's words. The run's other
        // `capture_*` events stay in the probe log.
        a["capture_done"] = ["id", "outcome", "total_ms", "card_ms"]
        // Wave 2 fast answers FA1-6 (design §5.10, critique B's journal note): one row per lookup turn (fast_turn), the
        // model's call adopting a speculative search (fast_adopt) and an adopted search that came back unusable, so the
        // model's own query ran once (fast_fallback). An adopted answer is journaled under the model's query, and his
        // words that were searched are never journaled: fast_adopt is the review's only link between the two. Codes,
        // ids, counts, flags and ms only; the feature's other fast_* events stay in the probe log.
        a["fast_turn"] = ["path", "preamble", "s_to_card_ms", "s_to_answer_ms", "eos_to_answer_ms", "fire_before_s_ms",
                          "spec_ms", "server_ms", "provider", "transcript_ms", "first_delta_lead_ms", "query_len",
                          "freshness"]
        a["fast_adopt"] = ["call_id", "spec", "state", "reverse", "lead_ms", "age_ms", "same_item"]
        a["fast_fallback"] = ["call_id", "spec", "why"]
        return a
    }()

    /// The kept data of a mirrored probe event, or nil when the event is not journaled. A reply-phase `tool_result` is
    /// the `tool` record itself (only the research lane and timeouts are mirrored).
    static func fields(ev: String, data: JournalFields) -> JournalFields? {
        guard !ev.hasPrefix("journal_"), let keys = allow[ev] else { return nil }
        if ev == "tool_result", data["phase"]?.stringValue == "reply" { return nil }
        var out: JournalFields = [:]
        for key in keys {
            guard let value = data[key] else { continue }
            switch value {
            case .string(let s): out[key] = .string(JournalText.bounded(s, JournalSchema.maxEventString).text)
            case .array(let a): out[key] = .array(a.prefix(16).map { v -> JSONValue in
                if case .string(let s) = v { return .string(JournalText.bounded(s, JournalSchema.maxEventString).text) }
                return v
            })
            case .object: continue
            default: out[key] = value
            }
        }
        return out
    }

    /// Server timing the journal keeps in bounded maps (never written as records): a wearer line's `spoke` /
    /// `spoke_end`, an Aster line's `audio_at`, and the input item a response answers (critique C2).
    enum Timing: Equatable, Sendable {
        case speechStarted(item: String)
        case speechStopped(item: String)
        case audioStarted(response: String)
        case responseCreated(response: String)
        /// `tool_response_origin`: a phone-created or typed response answers no spoken item.
        case origin(response: String, spoken: Bool)
    }

    static func timing(ev: String, data: JournalFields) -> Timing? {
        if ev == "tool_response_origin" {
            guard let id = data["response_id"]?.stringValue, let origin = data["origin"]?.stringValue else { return nil }
            return .origin(response: id, spoken: origin == "wearer_voice")
        }
        guard ev == "rt_server", let type = data["type"]?.stringValue else { return nil }
        switch type {
        case "input_audio_buffer.speech_started": return data["item_id"]?.stringValue.map { .speechStarted(item: $0) }
        case "input_audio_buffer.speech_stopped": return data["item_id"]?.stringValue.map { .speechStopped(item: $0) }
        case "output_audio_buffer.started": return data["response_id"]?.stringValue.map { .audioStarted(response: $0) }
        case "response.created": return data["response_id"]?.stringValue.map { .responseCreated(response: $0) }
        default: return nil
        }
    }

    /// Session boundaries: the file is fsynced after these.
    static func isBoundary(ev: String, data: JournalFields) -> Bool {
        switch ev {
        case "conv_connected", "conv_reconnected", "conv_session_end": return true
        case "conv_renew": return data["phase"]?.stringValue == "swap"
        default: return false
        }
    }

    /// Critique C11: results and their events belong to the conversation that made the call. W2 fast answers FA1-6: an
    /// adoption and its fallback too.
    static let callBound: Set<String> = ["quick_result", "longer_result", "tool_result", "quick_still_checking", "tool_rerun",
                                         "fast_adopt", "fast_fallback"]
}

// MARK: - Forgetting a note (§7)

enum JournalForget {
    /// The record with every field that grounds `note` replaced by `[forgotten]` (`forgotten: true` added), or nil when
    /// nothing in it does. The archive's own rule (`MemoryTranscriptArchive.forgetLines`): the note's longest content
    /// word must appear in the field, then `MemoryGrounding.check` at the extraction share.
    static func redact(_ record: JournalFields, note: String) -> JournalFields? {
        let words = MemoryGrounding.contentWords(note)
        guard let probe = words.max(by: { $0.count < $1.count })?.lowercased(), !probe.isEmpty else { return nil }
        func grounds(_ text: String) -> Bool {
            guard text != JournalSchema.forgottenToken, text.lowercased().contains(probe) else { return false }
            return MemoryGrounding.check(fact: note, sources: [text], share: MemoryExtraction.groundingShare).grounded
        }
        var out = record
        var changed = false
        for key in ["text", "summary", "answer", "query", "topic"] {
            if let s = record[key]?.stringValue, grounds(s) { out[key] = .string(JournalSchema.forgottenToken); changed = true }
        }
        if let facts = record["facts"]?.arrayValue {
            out["facts"] = .array(facts.map { v -> JSONValue in
                if let s = v.stringValue, grounds(s) { changed = true; return .string(JournalSchema.forgottenToken) }
                return v
            })
        }
        for key in ["args", "args_raw"] {
            guard let value = record[key] else { continue }
            let redacted = redactLeaves(value, grounds: grounds, changed: &changed)
            out[key] = redacted
        }
        guard changed else { return nil }
        out["forgotten"] = true
        return out
    }

    private static func redactLeaves(_ value: JSONValue, grounds: (String) -> Bool, changed: inout Bool) -> JSONValue {
        switch value {
        case .string(let s):
            if grounds(s) { changed = true; return .string(JournalSchema.forgottenToken) }
            return value
        case .array(let a): return .array(a.map { redactLeaves($0, grounds: grounds, changed: &changed) })
        case .object(let o): return .object(o.mapValues { redactLeaves($0, grounds: grounds, changed: &changed) })
        default: return value
        }
    }

    /// The records a turn holds besides its wearer line.
    static let turnTypes: Set<String> = ["aster", "tool", "call", "result", "card", "sources"]

    /// s1023 review: a record of a turn whose wearer line grounds a forgotten note, or a result of a call made in that
    /// turn. Every text it holds becomes `[forgotten]`: Aster's line, a call's arguments and the output's free text, a
    /// result's query, answer, facts, figure, numbers and source titles, a card's summary, source links. Codes, numbers
    /// of a tool's output and flags stay. nil when it holds no text (or only text already forgotten).
    static func redactTurn(_ record: JournalFields) -> JournalFields? {
        var out = record
        var changed = false
        for key in ["text", "summary", "answer", "query", "args_raw"] {
            guard let s = record[key]?.stringValue, !s.isEmpty, s != JournalSchema.forgottenToken else { continue }
            out[key] = .string(JournalSchema.forgottenToken)
            changed = true
        }
        for key in ["args", "facts", "fact", "numbers", "links"] {
            if let value = record[key] { out[key] = forgottenLeaves(value, changed: &changed) }
        }
        if let sources = record["sources"]?.arrayValue {
            out["sources"] = .array(sources.map { source -> JSONValue in
                guard var o = source.objectValue, let title = o["title"] else { return source }
                o["title"] = forgottenLeaves(title, changed: &changed)
                return .object(o)
            })
        }
        if var o = record["out"]?.objectValue {
            for key in ["note", "say", "caption"] {
                if let value = o[key] { o[key] = forgottenLeaves(value, changed: &changed) }
            }
            out["out"] = .object(o)
        }
        guard changed else { return nil }
        out["forgotten"] = true
        return out
    }

    private static func forgottenLeaves(_ value: JSONValue, changed: inout Bool) -> JSONValue {
        switch value {
        case .string(let s):
            guard !s.isEmpty, s != JournalSchema.forgottenToken else { return value }
            changed = true
            return .string(JournalSchema.forgottenToken)
        case .array(let a): return .array(a.map { forgottenLeaves($0, changed: &changed) })
        case .object(let o): return .object(o.mapValues { forgottenLeaves($0, changed: &changed) })
        default: return value
        }
    }
}

/// s1023 review (the history track's R2 turn rule, for the journal): the forget rule over a file's records in order.
/// Every record is checked against each note (`JournalForget.redact`). A wearer line (not a late one) starts a turn
/// (side talk can open a forgotten turn but never ends one); when it grounds a forgotten note, the turn's other records
/// are forgotten whole (`JournalForget.redactTurn`), so Aster's echo of the detail ("Got it, 214.") and the turn's
/// lookups never stay behind, and a result of a call made in that turn is forgotten wherever it lands (results often
/// arrive after the next wearer line). Used by a forget's rewrite, by every record the live store writes in the Undo
/// window after one, and by the backfill.
struct JournalForgetTurns {
    /// One forgotten note: its fingerprint (the Undo stash key) and its text.
    struct Note: Equatable, Sendable {
        var fingerprint: String
        var text: String
    }

    static let maxCalls = 64

    /// The note whose wearer line opened the current turn (nil: the turn is clear).
    private(set) var turnNote: String?
    /// Calls made in forgotten turns: call id -> note fingerprint (bounded, oldest out).
    private(set) var calls: [String: String] = [:]
    private var callOrder: [String] = []

    /// Whether a record can be forgotten with no note in its window (an open forgotten turn, or calls of one).
    var isActive: Bool { turnNote != nil || !calls.isEmpty }

    /// One record, in file order. Returns the record to write and the note it was forgotten for, or nil when it stays.
    mutating func apply(_ record: JournalFields, notes: [Note]) -> (fields: JournalFields, note: String)? {
        let t = record["t"]?.stringValue ?? ""
        var out: JournalFields?
        var by: String?
        for note in notes {
            guard let redacted = JournalForget.redact(out ?? record, note: note.text) else { continue }
            out = redacted
            if by == nil { by = note.fingerprint }
        }
        if t == "you", record["late"] != .bool(true) {
            // Side talk can open a forgotten turn but never ends one (Aster's reply to that turn may still follow).
            if by != nil || record["side_talk"] != .bool(true) { turnNote = by }
        } else if JournalForget.turnTypes.contains(t) {
            let call = record["call"]?.stringValue
            if let note = turnNote ?? (t == "result" ? call.flatMap { calls[$0] } : nil) {
                if t == "tool" || t == "call", let call { remember(call, note) }
                if let redacted = JournalForget.redactTurn(out ?? record) {
                    out = redacted
                    if by == nil { by = note }
                }
            }
        }
        guard let out, let by else { return nil }
        return (out, by)
    }

    /// Carries a rewrite pass's end state into the open conversation's next records (its forgotten turn may still be
    /// open: Aster's "Forgotten." comes after the forget).
    mutating func adopt(_ pass: JournalForgetTurns) {
        if let note = pass.turnNote { turnNote = note }
        for id in pass.callOrder { if let note = pass.calls[id] { remember(id, note) } }
    }

    /// The Undo of a forget: its turn and its calls are clear again.
    mutating func undo(_ fingerprint: String) {
        if turnNote == fingerprint { turnNote = nil }
        calls = calls.filter { $0.value != fingerprint }
        callOrder.removeAll { calls[$0] == nil }
    }

    private mutating func remember(_ call: String, _ note: String) {
        if calls.updateValue(note, forKey: call) == nil { callOrder.append(call) }
        if callOrder.count > Self.maxCalls { calls[callOrder.removeFirst()] = nil }
    }
}
