// Wave 2 fast answers FA0-1 (docs/wave2/fast-answers-design.md §5.6 and §8, critique A13 and A14).
// Owner: fast-answers.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Measure first: the fast_turn meter ships before any
// speculative code, so today's builds already log the baseline in the format the speculative paths will use.
// - `FastTurnMeter` turns a lookup turn's timestamps into ONE `fast_turn` record: at the answer audio, or 30 s after
//   the model's call with null answer timings. It is written for every lookup turn, with path `none` when fast answers
//   are off or nothing speculative ran, so one session compares both paths. A lookup turn is a model call whose search
//   began (the router's quick_start, `searchStarted`): a call answered without one (leave-now's phone answer, a board
//   refusal, a join of a running search) writes nothing. Timings use the controller's monotonic seconds; wearer items
//   are the server's input item ids, lookups the model's call ids.
// - `FastProbe` is the one builder every fast_* event goes through (A13). It takes only Int, Double, Bool, enum codes
//   and `ProbeId`s; it has no String parameter, so free text cannot compile in. A code or id that does not look like
//   one is dropped (written as null), never logged as text. FA1-6 adds the speculative searches' events, one typed
//   constructor each (fast_fire, fast_skip, fast_result, fast_adopt, fast_miss, fast_cancel, fast_image).
// pipeline_report.py (tools/fastbench) sums fast_turn by path. Nothing here is hardware-verified.

import Foundation

// MARK: - Path

/// Whether the model adopted a speculative search, and in which state (FA1-5).
enum FastAdoption: String, CaseIterable, Sendable {
    /// The speculative answer was already in hand at the model's call.
    case ready
    /// The speculative search was still running; the call waited for it.
    case inflight
}

/// How a lookup turn's answer was reached (fast_turn.path). Write `FastPath.none` in full next to optionals:
/// a bare `.none` there means `Optional.none`.
enum FastPath: String, CaseIterable, Sendable {
    /// Nothing speculative ran for the turn: fast answers off, or nothing fired. Today's path.
    case none
    /// The model's call adopted a speculative search whose answer was in hand.
    case ready
    /// The model's call adopted a speculative search that was still running.
    case inflight
    /// A speculative search ran for the turn, but the model's call did not adopt it.
    case miss
    /// The model answered from an injected prefetch, with no call of its own (FA-4).
    case prefetch

    static func classify(specFired: Bool, adoption: FastAdoption?, prefetchAnswered: Bool) -> FastPath {
        if prefetchAnswered { return .prefetch }
        switch adoption {
        case .ready?: return .ready
        case .inflight?: return .inflight
        case nil: return specFired ? .miss : FastPath.none
        }
    }
}

/// The quick-search arm whose answer the turn used (`quick_result.provider`; `fast` is FA-3's arm).
enum FastProvider: String, CaseIterable, Sendable {
    case openai, anthropic, gemini, fast
}

// MARK: - The record

/// One fast_turn event: numbers, bools and codes only, never text. Every ms field is null when its facts are missing.
struct FastTurnRecord: Equatable, Sendable {
    var path: FastPath
    /// The calling response played audio before its call ("Checking."). Replaces the tool-first text detector (A8).
    var preamble: Bool
    var sToCardMs: Int?
    var sToAnswerMs: Int?
    /// From the phone's own end of speech (`LocalEndOfSpeech`) to the answer audio.
    var eosToAnswerMs: Int?
    /// S minus the speculative fire: positive when the spec fired before S (on-device partials), negative after.
    var fireBeforeSMs: Int?
    /// The speculative search's phone round trip.
    var specMs: Int?
    /// The server race of the search whose answer the turn used (the model's own, or the adopted spec's).
    var serverMs: Int?
    var provider: FastProvider?
    /// The server transcript of the turn: `.completed` minus S (A14).
    var transcriptMs: Int?
    /// How long the first transcription delta led `.completed` (D4 brings the delta trigger back only above 250 ms).
    var firstDeltaLeadMs: Int?
    /// The model's query, in characters (A2's length buckets).
    var queryLen: Int?
    /// A7's class of the model's query; null without the rules file.
    var freshness: FastAnswerRules.Freshness?

    var probe: FastProbe {
        FastProbe(.turn)
            .with(.path, path)
            .with(.preamble, preamble)
            .with(.sToCardMs, sToCardMs)
            .with(.sToAnswerMs, sToAnswerMs)
            .with(.eosToAnswerMs, eosToAnswerMs)
            .with(.fireBeforeSMs, fireBeforeSMs)
            .with(.specMs, specMs)
            .with(.serverMs, serverMs)
            .with(.provider, provider)
            .with(.transcriptMs, transcriptMs)
            .with(.firstDeltaLeadMs, firstDeltaLeadMs)
            .with(.queryLen, queryLen)
            .with(.freshness, freshness)
    }
}

// MARK: - The meter

/// One `fast_turn` per lookup turn (§5.6). The controller feeds it events; it never logs and never stores text.
struct FastTurnMeter: Sendable {
    /// A lookup turn with no answer audio this long after the model's call is written with null answer timings.
    static let answerTimeout: Double = 30
    /// A call's S is its item's speech_stopped at most this long before the call (pipeline_report's S window).
    static let sWindow: Double = 30
    /// Wearer items remembered (oldest first out; an item an open turn uses is kept).
    static let maxItems = 16
    /// Lookup turns open at once; the oldest is written with null answer timings when another opens (dropped when its
    /// search never began).
    static let maxOpenTurns = 4

    /// One wearer item's clock (the server's input item id).
    private struct Item: Sendable {
        let id: String
        var stoppedAt: Double?
        var localEndOfSpeech: Double?
        var firstDeltaAt: Double?
        var completedAt: Double?
        /// The latest speculative fire for the item, and that spec's result.
        var specFiredAt: Double?
        var specMs: Int?
        var specServerMs: Int?
        var specProvider: FastProvider?
        /// A record was written for the item: a later call for it is the same lookup turn.
        var written = false
    }

    /// A lookup turn: the model's call(s) for one wearer item (siblings share it).
    private struct Turn: Sendable {
        let itemId: String?
        var callIds: [String]
        let calledAt: Double
        let preamble: Bool
        let queryLen: Int
        let freshness: FastAnswerRules.Freshness?
        var adoption: FastAdoption?
        var resultSeen = false
        var serverMs: Int?
        var provider: FastProvider?
        var cardAt: Double?
        /// The router began a quick search for one of the turn's calls (`searchStarted`). Without one (the phone
        /// answered, the board refused, the call joined a running search, or it was cut off and never re-run) the turn
        /// is no lookup: the timeout, teardown and too many open turns drop it unwritten.
        var searched = false
    }

    private let rules: FastAnswerRules?
    private var items: [Item] = []
    private var openTurns: [Turn] = []
    /// Turns written early (too many open), handed out by the next drain.
    private var pending: [FastTurnRecord] = []

    init(rules: FastAnswerRules?) { self.rules = rules }

    // MARK: Wearer items

    mutating func speechStopped(itemId: String, at t: Double, localEndOfSpeech: Double?) {
        update(itemId) {
            $0.stoppedAt = t
            $0.localEndOfSpeech = localEndOfSpeech.flatMap { $0 <= t ? $0 : nil }
        }
    }

    /// Only the item's first delta counts.
    mutating func transcriptDelta(itemId: String, at t: Double) {
        update(itemId) { if $0.firstDeltaAt == nil { $0.firstDeltaAt = t } }
    }

    mutating func transcriptCompleted(itemId: String, at t: Double) {
        update(itemId) { $0.completedAt = t }
    }

    // MARK: Speculative facts (FA-1, FA-2, FA-4)

    /// A speculative search fired for the item. A refire replaces the time: the live spec is the latest.
    mutating func specFired(itemId: String, at t: Double) {
        update(itemId) {
            $0.specFiredAt = t
            $0.specMs = nil
            $0.specServerMs = nil
            $0.specProvider = nil
        }
    }

    mutating func specReturned(itemId: String, ms: Int?, serverMs: Int?, provider: FastProvider?) {
        update(itemId) {
            $0.specMs = ms
            $0.specServerMs = serverMs
            $0.specProvider = provider
        }
    }

    /// The model answered from an injected prefetch (FA-4): the turn is written at once, with path prefetch.
    /// nil when the item already has its record or an open lookup.
    mutating func prefetchAnswered(itemId: String, answerAt t: Double, cardAt: Double?) -> FastTurnRecord? {
        guard index(of: itemId).map({ !items[$0].written }) ?? true,
              !openTurns.contains(where: { $0.itemId == itemId }) else { return nil }
        let item = items.first { $0.id == itemId }
        let s = item?.stoppedAt.flatMap { $0 <= t && t - $0 <= Self.sWindow ? $0 : nil }
        let clock = s == nil ? nil : item
        update(itemId) { $0.written = true }
        return FastTurnRecord(
            path: .prefetch, preamble: false,
            sToCardMs: Self.ms(from: s, to: cardAt), sToAnswerMs: Self.ms(from: s, to: t),
            eosToAnswerMs: Self.ms(from: clock?.localEndOfSpeech, to: t),
            fireBeforeSMs: Self.signedMs(from: clock?.specFiredAt, to: s),
            specMs: clock?.specMs, serverMs: clock?.specServerMs, provider: clock?.specProvider,
            transcriptMs: Self.ms(from: s, to: clock?.completedAt),
            firstDeltaLeadMs: Self.ms(from: clock?.firstDeltaAt, to: clock?.completedAt),
            queryLen: nil, freshness: nil)
    }

    // MARK: The model's lookup

    /// The model called quick_search. `itemId` is the wearer item the calling response answers; nil means the latest
    /// item that stopped within `sWindow`. The query is measured (length, A7 class) and never kept.
    mutating func modelCall(callId: String, itemId: String?, at t: Double, query: String, preamble: Bool) {
        let key = itemId ?? latestStoppedItem(before: t)
        if let key, let i = openTurns.firstIndex(where: { $0.itemId == key }) {
            if !openTurns[i].callIds.contains(callId) { openTurns[i].callIds.append(callId) }   // a sibling
            return
        }
        if let key {
            if let i = index(of: key), items[i].written { return }   // that lookup turn already has its record
            update(key) { _ in }
        }
        let turn = Turn(itemId: key, callIds: [callId], calledAt: t, preamble: preamble, queryLen: query.count,
                        freshness: rules?.freshnessClass(of: query))
        openTurns.append(turn)
        while openTurns.count > Self.maxOpenTurns {
            let oldest = openTurns.removeFirst()
            if oldest.searched { pending.append(finish(oldest, answerAt: nil)) }
        }
    }

    /// The router began a quick search for the call (its quick_start): the call's turn is a lookup turn. One sibling's
    /// search is enough.
    mutating func searchStarted(callId: String) {
        guard let i = turnIndex(callId) else { return }
        openTurns[i].searched = true
    }

    /// The model's call adopted a spec (siblings: ready wins over in flight).
    mutating func adopted(callId: String, state: FastAdoption) {
        guard let i = turnIndex(callId) else { return }
        openTurns[i].adoption = openTurns[i].adoption == .ready ? .ready : state
    }

    /// The result delivered for the call (its own search, or the adopted spec's). The turn keeps the first one.
    mutating func result(callId: String, serverMs: Int?, provider: FastProvider?) {
        guard let i = turnIndex(callId), !openTurns[i].resultSeen else { return }
        openTurns[i].resultSeen = true
        openTurns[i].serverMs = serverMs
        openTurns[i].provider = provider
    }

    /// The call's result card went up on the lens. The turn keeps the first card.
    mutating func cardShown(callId: String, at t: Double) {
        guard let i = turnIndex(callId), openTurns[i].cardAt == nil else { return }
        openTurns[i].cardAt = t
    }

    // MARK: Writing

    /// Answer audio started for a response that delivers these calls: their turns are written now.
    mutating func answerAudio(callIds: [String], at t: Double) -> [FastTurnRecord] {
        var out = drainPending()
        while let i = openTurns.firstIndex(where: { turn in turn.callIds.contains { callIds.contains($0) } }) {
            out.append(finish(openTurns.remove(at: i), answerAt: t))
        }
        return out
    }

    /// Turns with no answer audio `answerTimeout` after the call are written with null answer timings (one whose search
    /// never began is dropped unwritten).
    mutating func tick(at t: Double) -> [FastTurnRecord] {
        var out = drainPending()
        while let i = openTurns.firstIndex(where: { t - $0.calledAt >= Self.answerTimeout }) {
            let turn = openTurns.remove(at: i)
            if turn.searched { out.append(finish(turn, answerAt: nil)) }
        }
        return out
    }

    /// Teardown: every open lookup turn is written with null answer timings (one whose search never began is dropped),
    /// and the meter forgets everything.
    mutating func flush() -> [FastTurnRecord] {
        var out = drainPending()
        while !openTurns.isEmpty {
            let turn = openTurns.removeFirst()
            if turn.searched { out.append(finish(turn, answerAt: nil)) }
        }
        items.removeAll()
        return out
    }

    // MARK: Private

    private mutating func drainPending() -> [FastTurnRecord] {
        defer { pending.removeAll() }
        return pending
    }

    private mutating func finish(_ turn: Turn, answerAt: Double?) -> FastTurnRecord {
        let item = turn.itemId.flatMap { id in items.first { $0.id == id } }
        // S counts only when it came before the call and within the window; without it, none of the item's timings
        // belong to this lookup.
        let s = item?.stoppedAt.flatMap { $0 <= turn.calledAt && turn.calledAt - $0 <= Self.sWindow ? $0 : nil }
        let clock = s == nil ? nil : item
        if let id = turn.itemId { update(id) { $0.written = true } }
        let adopted = turn.adoption != nil
        return FastTurnRecord(
            path: FastPath.classify(specFired: clock?.specFiredAt != nil, adoption: turn.adoption,
                                    prefetchAnswered: false),
            preamble: turn.preamble,
            sToCardMs: Self.ms(from: s, to: turn.cardAt),
            sToAnswerMs: Self.ms(from: s, to: answerAt),
            eosToAnswerMs: Self.ms(from: clock?.localEndOfSpeech, to: answerAt),
            fireBeforeSMs: Self.signedMs(from: clock?.specFiredAt, to: s),
            specMs: clock?.specMs,
            serverMs: turn.resultSeen ? turn.serverMs : (adopted ? clock?.specServerMs : nil),
            provider: turn.resultSeen ? turn.provider : (adopted ? clock?.specProvider : nil),
            transcriptMs: Self.ms(from: s, to: clock?.completedAt),
            firstDeltaLeadMs: Self.ms(from: clock?.firstDeltaAt, to: clock?.completedAt),
            queryLen: turn.queryLen,
            freshness: turn.freshness)
    }

    private func index(of itemId: String) -> Int? { items.firstIndex { $0.id == itemId } }

    private func turnIndex(_ callId: String) -> Int? { openTurns.firstIndex { $0.callIds.contains(callId) } }

    private func latestStoppedItem(before t: Double) -> String? {
        items.filter { item in item.stoppedAt.map { $0 <= t && t - $0 <= Self.sWindow } ?? false }
            .max { ($0.stoppedAt ?? 0) < ($1.stoppedAt ?? 0) }?.id
    }

    /// Updates (or adds) an item's clock, then drops the oldest items no open turn uses.
    private mutating func update(_ itemId: String, _ change: (inout Item) -> Void) {
        if let i = index(of: itemId) {
            change(&items[i])
        } else {
            var item = Item(id: itemId)
            change(&item)
            items.append(item)
        }
        while items.count > Self.maxItems,
              let i = items.firstIndex(where: { item in !openTurns.contains { $0.itemId == item.id } }) {
            items.remove(at: i)
        }
    }

    /// `to - from` in whole ms; nil when either is missing or the order is reversed.
    private static func ms(from a: Double?, to b: Double?) -> Int? {
        guard let a, let b, b >= a else { return nil }
        return wholeMs(b - a)
    }

    /// `to - from` in whole ms, either sign.
    private static func signedMs(from a: Double?, to b: Double?) -> Int? {
        guard let a, let b else { return nil }
        return wholeMs(b - a)
    }

    private static func wholeMs(_ seconds: Double) -> Int? {
        let ms = (seconds * 1000).rounded()
        guard ms.isFinite, abs(ms) <= 86_400_000 else { return nil }
        return Int(ms)
    }
}

// MARK: - Typed probe events (A13)

/// An id that is safe to log (a call, spec or item id): 1-64 characters of A-Z, a-z, 0-9, "_" and "-".
/// Anything else is dropped: the initialiser gives nil.
struct ProbeId: Hashable, Sendable {
    let rawValue: String

    init?(_ raw: String?) {
        guard let raw, (1...64).contains(raw.utf8.count), raw.utf8.allSatisfy(ProbeText.isIdByte) else { return nil }
        rawValue = raw
    }
}

/// The one builder for fast_* probe events. Values: Int, Double, Bool, enum codes (`RawRepresentable & CaseIterable`
/// with a String raw value matching pipeline_report's code pattern), `ProbeId`s and `ProbeCode`s (FA1-5). Nothing here
/// takes text.
/// A nil, non-finite, non-code or invalid value is written as null.
struct FastProbe: Equatable, Sendable {
    enum Event: String, CaseIterable, Sendable {
        case turn = "fast_turn"
        /// TF-1 follow-up: the thinking ack was due, but this turn's answer already had its result chime or its create.
        case ackSkipped = "fast_ack_skipped"
        /// FA1-5: an adopted search still running came back unusable, so the model's own query ran once
        /// (`SpecInFlightRule`).
        case fallback = "fast_fallback"
        /// FA1-6 (§8, the `FastProbe` constructors below): a speculative quick search went out (fast_fire), was not fired
        /// (fast_skip, once per item and reason), came back (fast_result), was adopted by the model's call (fast_adopt) or
        /// not (fast_miss), ended unused (fast_cancel); a spec's fact image fetched early or not, then used or not
        /// (fast_image, critique C).
        case fire = "fast_fire"
        case skip = "fast_skip"
        case result = "fast_result"
        case adopt = "fast_adopt"
        case miss = "fast_miss"
        case cancel = "fast_cancel"
        case image = "fast_image"
    }

    /// Field names (§8). Each step adds the fields of the events it emits.
    enum Field: String, CaseIterable, Sendable {
        case path, preamble, provider, freshness
        /// fast_ack_skipped (TF-1 follow-up): `LookupEarcons.Skip`. fast_fallback (FA1-5): `unsure` or the spec's error
        /// code, as a `ProbeCode`.
        case why
        /// fast_fallback (FA1-5): the model's call (a `ProbeId`) and the spec's book id.
        case callId = "call_id"
        case spec
        case sToCardMs = "s_to_card_ms"
        case sToAnswerMs = "s_to_answer_ms"
        case eosToAnswerMs = "eos_to_answer_ms"
        case fireBeforeSMs = "fire_before_s_ms"
        case specMs = "spec_ms"
        case serverMs = "server_ms"
        case transcriptMs = "transcript_ms"
        case firstDeltaLeadMs = "first_delta_lead_ms"
        case queryLen = "query_len"
        /// FA1-6: the wearer item (a `ProbeId`); a spec's source, confidence, cue groups and compound flag; a skip's,
        /// miss's or cancel's reason; a result's ok, round trip, error, unsure and fact flags and the server's spec
        /// admission; an adoption's state, reverse coverage (0-100), lead (the call after the fire), age (the call after
        /// the answer arrived) and whether the call answers the spec's own item; the live specs at a miss; an image's
        /// prefetched and used flags.
        case item, source, conf, cues, compound, reason, ok, ms, error, unsure, fact, admission, state, reverse
        case leadMs = "lead_ms"
        case ageMs = "age_ms"
        case sameItem = "same_item"
        case liveSpecs = "live_specs"
        case prefetched, used
    }

    let event: Event
    private(set) var data: [String: JSONValue] = [:]

    /// The probe event name (`ProbeLog.log(probe.name, data: probe.data)`).
    var name: String { event.rawValue }

    init(_ event: Event) { self.event = event }

    func with(_ field: Field, _ value: Int?) -> FastProbe {
        let logged: JSONValue = value.map { JSONValue.int($0) } ?? .null
        var copy = self
        copy.data[field.rawValue] = logged
        return copy
    }

    func with(_ field: Field, _ value: Double?) -> FastProbe {
        let logged: JSONValue = value.flatMap { $0.isFinite ? JSONValue.double($0) : nil } ?? .null
        var copy = self
        copy.data[field.rawValue] = logged
        return copy
    }

    func with(_ field: Field, _ value: Bool?) -> FastProbe {
        let logged: JSONValue = value.map { JSONValue.bool($0) } ?? .null
        var copy = self
        copy.data[field.rawValue] = logged
        return copy
    }

    func with<Code: RawRepresentable & CaseIterable>(_ field: Field, _ value: Code?) -> FastProbe
        where Code.RawValue == String {
        let logged: JSONValue = value.flatMap { ProbeText.isCode($0.rawValue) ? JSONValue.string($0.rawValue) : nil }
            ?? .null
        var copy = self
        copy.data[field.rawValue] = logged
        return copy
    }

    func with(_ field: Field, _ value: ProbeId?) -> FastProbe {
        let logged: JSONValue = value.map { JSONValue.string($0.rawValue) } ?? .null
        var copy = self
        copy.data[field.rawValue] = logged
        return copy
    }

    func with(_ field: Field, _ value: ProbeCode?) -> FastProbe {
        let logged: JSONValue = value.map { JSONValue.string($0.rawValue) } ?? .null
        var copy = self
        copy.data[field.rawValue] = logged
        return copy
    }

    /// FA1-6: a list of enum codes (fast_fire's cue groups), in order; a raw value that is not a code is dropped.
    func with<Code: RawRepresentable & CaseIterable>(_ field: Field, _ values: [Code]) -> FastProbe
        where Code.RawValue == String {
        var copy = self
        copy.data[field.rawValue] = .array(values.compactMap { ProbeText.isCode($0.rawValue) ? .string($0.rawValue) : nil })
        return copy
    }
}

// MARK: - The speculative searches' events (FA1-6)

/// Each event's fields, built only through the typed builder above. They take ids as `ProbeId`s and read codes, ids,
/// counts, flags and times from the book's values: never his words, the spec's query or the model's.
extension FastProbe {
    /// fast_fire: a speculative quick search went out for a wearer item (its book id, source, confidence, cue groups,
    /// compound flag and query length).
    static func fire(_ entry: SpecEntry) -> FastProbe {
        FastProbe(.fire).with(.spec, entry.id).with(.item, ProbeId(entry.itemId)).with(.source, entry.source)
            .with(.conf, entry.confidence).with(.cues, entry.cues).with(.compound, entry.compound)
            .with(.queryLen, entry.query.count)
    }

    /// fast_skip: the book did not fire for the item (once per item and reason, A13): a detector reason, one of the
    /// book's (claimed, late, declined, strict_no_name, its budgets) or the pacer's.
    static func skip(_ skip: SpeculativeBook.Skip, item: ProbeId?) -> FastProbe {
        let probe = FastProbe(.skip).with(.item, item)
        switch skip {
        case .detector(let reason): return probe.with(.reason, reason)
        case .book(let reason): return probe.with(.reason, reason)
        case .pacer(let reason): return probe.with(.reason, reason)
        }
    }

    /// fast_result: a spec's request came back (`ms`: its phone round trip), with its answer's server race time, winner,
    /// unsure and fact flags, or its error code (AsterAPI's skip codes, paced, budget_hour, server_budget and
    /// route_missing, say nothing was sent). `admission`: the server gives specs their own budget (FA1-4).
    static func result(spec: Int, result: QuickSearchResult?, error: ProbeCode?, ms: Int?, admission: Bool) -> FastProbe {
        FastProbe(.result).with(.spec, spec).with(.ok, result?.searched == true).with(.ms, ms)
            .with(.serverMs, result?.elapsedMs).with(.provider, result?.provider.flatMap(FastProvider.init(rawValue:)))
            .with(.unsure, result?.unsure).with(.fact, result.map { $0.fact != nil }).with(.error, error)
            .with(.admission, admission)
    }

    /// fast_adopt: the model's call adopted a spec. `leadMs`: the call after the spec's fire; `ageMs`: the call after its
    /// answer arrived (null while it still runs); `sameItem`: the call answers the item the spec was fired for (false: a
    /// follow-up such as "check online", §9.4; null when the call's item is not known).
    static func adopt(callId: ProbeId?, spec: Int, state: FastAdoption, reverse: Int, leadMs: Int?, ageMs: Int?,
                      sameItem: Bool?) -> FastProbe {
        FastProbe(.adopt).with(.callId, callId).with(.spec, spec).with(.state, state).with(.reverse, reverse)
            .with(.leadMs, leadMs).with(.ageMs, ageMs).with(.sameItem, sameItem)
    }

    /// fast_miss: the model's call adopted nothing, why (the newest matching spec's state, else the match's reason, else
    /// none), with that spec's reverse coverage and the specs still live.
    static func miss(callId: ProbeId?, reason: SpeculativeBook.MissReason, reverse: Int?, liveSpecs: Int) -> FastProbe {
        FastProbe(.miss).with(.callId, callId).with(.reason, reason).with(.reverse, reverse).with(.liveSpecs, liveSpecs)
    }

    /// fast_cancel: a spec ended unused (a refire, a newer item, a cancel command, its TTL, the router's tasks
    /// ending, or the switch turned off).
    static func cancel(spec: Int, reason: SpecCancelReason) -> FastProbe {
        FastProbe(.cancel).with(.spec, spec).with(.reason, reason)
    }

    /// fast_image (critique C): a spec's sure answer in hand had a fact image; whether the phone fetched it early, and
    /// whether that answer was then used (adopted) or ended unused.
    static func image(spec: Int, prefetched: Bool, used: Bool) -> FastProbe {
        FastProbe(.image).with(.spec, spec).with(.prefetched, prefetched).with(.used, used)
    }

    /// Seconds as whole ms, either sign; nil when not finite or beyond a day.
    static func ms(_ seconds: Double) -> Int? {
        let ms = (seconds * 1000).rounded()
        guard ms.isFinite, abs(ms) <= 86_400_000 else { return nil }
        return Int(ms)
    }
}

/// A code that is safe to log where the code is not one of an enum's cases (FA1-5: fast_fallback's `why`, an error code
/// the server or the app chose): pipeline_report's CODE pattern, ^[a-z0-9][a-z0-9_.:-]{0,39}$. Anything else is
/// dropped: the initialiser gives nil.
struct ProbeCode: Hashable, Sendable {
    let rawValue: String

    init?(_ raw: String?) {
        guard let raw, ProbeText.isCode(raw) else { return nil }
        rawValue = raw
    }
}

/// Byte checks for codes and ids (kept outside FastProbe, whose declaration takes no text).
private enum ProbeText {
    /// pipeline_report.py's CODE: ^[a-z0-9][a-z0-9_.:-]{0,39}$.
    static func isCode(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard let first = bytes.first, bytes.count <= 40, isLowerOrDigit(first) else { return false }
        // "_", ".", ":" and "-" after the first byte.
        return bytes.dropFirst().allSatisfy { isLowerOrDigit($0) || [0x5F, 0x2E, 0x3A, 0x2D].contains($0) }
    }

    /// ProbeId: [A-Za-z0-9_-].
    static func isIdByte(_ b: UInt8) -> Bool {
        isLowerOrDigit(b) || (0x41...0x5A).contains(b) || b == 0x5F || b == 0x2D
    }

    private static func isLowerOrDigit(_ b: UInt8) -> Bool { (0x61...0x7A).contains(b) || (0x30...0x39).contains(b) }
}
