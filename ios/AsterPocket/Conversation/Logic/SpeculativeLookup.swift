// Wave 2 fast answers FA1-2 (docs/wave2/fast-answers-design.md §5.2 with critique A1, A3, A4, A5, C and r2's B notes).
// Owner: fast-answers.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). One value type makes every speculative decision, on
// the controller's monotonic clock (every time is passed in); the controller (FA1-6) and AsterAPI (FA1-4) only execute
// what it returns:
// - `SpeculativeBook`: when a wearer line fires a speculative quick search, keyed by the server's input item id (A5),
//   with its budgets, dedupe, TTL, claims, cancels and adoption by the model's own quick_search call.
// - `SpeculativeMatch`: the strict token match that decides adoption (the same lists and order as the Python port,
//   tools/fastbench/spec_replay.py; the shared fixture pins both).
// - `SpecInFlightRule`: what an adopted search still running becomes when it returns (A4), with at most one fallback.
// - `QuickRoutePacer`: on a server without spec admission, real calls wait out the live server's 1 s rule after a
//   spec, and specs stay inside its minute and hour (A1). AsterAPI owns it behind a lock (FA1-4). Its verdict on a
//   spec reaches the book through `routeStatus(now:)`, so a spec it would not send never cancels or counts anything.
// - `FastLane` (FA1-7): whether a quick answer names the server's fast lane, for the Developer status line.
// - FA1-6 (the controller's glue): strict mode's `strict_no_name` skip, the live specs a miss reports, and
//   `SpecImagePrefetch`, when an answer in hand's fact image is fetched early (critique C); its follow-up: the `off`
//   cancel, the switch turned off mid-conversation.
// FA-1 has one source, the server's final transcript (D4); the partial-text rules come with FA2-2. Every value in
// `SpecTuning` and the pacer is unmeasured on the glasses [M]. His words stay in RAM inside the book (the match needs
// them) and are never logged: reasons, sources and states are codes. Nothing here is hardware-verified.

import Foundation

// MARK: - Tuning

/// The book's tunables. Every value is unmeasured [M].
enum SpecTuning {
    /// An entry is adopted only this long after its fire; an unused one is cancelled then.
    static let ttl: Double = 30
    /// Fires per wearer item: the second needs a new content word and replaces the first (critique C).
    static let firesPerItem = 2
    /// Specs per rolling minute: on a server without spec admission (specs share his budget) and with it.
    static let perMinute = 4
    static let perMinuteWithAdmission = 8
    static let minuteWindow: Double = 60
    /// Quick-route calls (spec + real) in the last minute at which a spec is skipped on a server without spec
    /// admission: the live server allows 10 per device per minute (server.py:112).
    static let routeShareSkipAt = 7
    /// Entries stay this long after their TTL, so a late model call reads "expired" rather than "none".
    static let keepAfterTTL: Double = 30
    /// The most entries and wearer items the book remembers (oldest out first; a running entry stays).
    static let maxEntries = 16
    static let maxItems = 32
    /// An adopted search still running keeps at least this much of the call's timeline (FA1-5).
    static let minAdoptedDeadline: Double = 2
}

// MARK: - Entries

/// Where the text that fired a spec came from. FA-1 uses `serverFinal` only (D4).
enum SpecSource: String, CaseIterable, Sendable {
    case local
    case serverDelta = "server_delta"
    case serverFinal = "server_final"
    case glasses
}

/// Why a spec ended unused (fast_cancel.reason).
enum SpecCancelReason: String, CaseIterable, Sendable {
    /// The same item fired again with a new content word.
    case refire
    /// A newer item fired while this one was still running.
    case newer
    /// A cancel command: every unadopted spec. Only the router's cancelSearch sends it ("cancel that", "never mind the
    /// search", Cancel on the lens). A Stop ("never mind" is one) is a speech stop and cancel_task names one task, so
    /// neither sends it (design §5.2, "What does not end a spec").
    case cancelCommand = "cancel_cmd"
    case ttl
    /// The router's tasks all ended (conversation end, reconnect, offline, background park): every spec.
    case end
    /// FA1-6 follow-up: Settings › Listening › Fast answers went off mid-conversation: every unadopted spec, as a
    /// cancel command ends them (an adopted one is its call's own search and runs on).
    case off
}

/// What the controller knows about the wearer item when its text arrives (r2).
struct SpecItemStatus: Equatable, Sendable {
    /// The item is the newest wearer item; a late transcript is not (r2's isCurrent).
    var isCurrent = true
    /// r2's sideTalkItemIds holds the item at the time of the call: the model declined it and nothing overrode it.
    var declined = false
    /// FA1-6: strict mode ("Answer only when named") is on and the line names neither Aster nor a listed mishearing
    /// (`FastAnswerIntent.namesAster`). The follow-up window is always closed in strict mode, so nothing else lets it fire.
    var strictNoName = false
}

/// The quick route as the pacer sees it (`QuickRoutePacer.routeStatus(now:)`).
struct SpecRouteStatus: Equatable, Sendable {
    /// The server echoed X-Aster-Spec or refused with a quick_spec_* code: specs have their own server budget.
    var specAdmission = false
    /// Quick-route calls (spec + real) the phone sent in the last 60 s.
    var callsLastMinute = 0
    /// The pacer would not send a spec now (`QuickRoutePacer.allowSpec(now:)`): the book skips with this code before
    /// it cancels or counts anything (A1).
    var specBlocked: QuickRoutePacer.SpecSkip?
}

/// FA1-7: whether a quick answer names the server's fast lane (FA-3's `fast` arm): it won (`provider`) or it ran in the
/// race (an `arms` row, whatever its gate). AsterAPI stamps the last time one did for Developer › Fast answers ("fast
/// lane seen 14:02"); nothing else reads it.
enum FastLane {
    static let arm = "fast"

    static func seen(in result: QuickSearchResult) -> Bool {
        result.provider == arm || result.arms.contains { $0.arm == arm }
    }
}

/// One speculative quick search.
struct SpecEntry: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case inFlight
        case ready(QuickSearchResult, arrivedAt: Double)
        /// The search failed with this error code.
        case failed(String)
        case cancelled(SpecCancelReason)
    }

    let id: Int
    /// The server's input item id of the wearer line that fired it (A5).
    let itemId: String
    /// The query the spec sends (the detector's), and its dedupe key (`DroppedToolRerun.key`).
    let query: String
    let key: String
    let source: SpecSource
    let confidence: FastAnswerIntent.Confidence
    let cues: [FastAnswerRules.CueGroup]
    let compound: Bool
    /// His line as transcribed: the match reads his words from it. RAM only, never logged.
    let utterance: String
    /// The place the spec request sends; only its city and country are neutral in the match (A3).
    let place: QuickPlace?
    let firedAt: Double
    var state: State = .inFlight
    /// The model's call that adopted it; an entry is adopted at most once.
    var adoptedBy: String?
}

// MARK: - The book

struct SpeculativeBook: Equatable, Sendable {
    /// A fire the book suppressed (fast_skip.reason), next to the detector's reasons.
    enum SkipReason: String, CaseIterable, Sendable {
        /// The model's quick_search for this item already started (§9.11).
        case claimed
        /// A newer wearer item exists (r2: a late transcript fires nothing).
        case late
        /// r2's decline stands for the item.
        case declined
        /// A live spec already searches the same words, or a refire adds no content word.
        case dedupe
        /// The item already fired twice (one item = one server input item, A5).
        case budgetUtterance = "budget_utterance"
        case budgetMinute = "budget_minute"
        case routeShare = "route_share"
        /// FA1-6: a lookup in strict mode that does not name Aster (design §5.3; the Python replay's code).
        case strictNoName = "strict_no_name"
    }

    enum Skip: Equatable, Sendable {
        case detector(FastAnswerIntent.Reason)
        case book(SkipReason)
        /// The pacer would not send it now (A1): paced, budget_hour or server_budget.
        case pacer(QuickRoutePacer.SpecSkip)
    }

    /// What the controller executes, in order.
    enum Action: Equatable, Sendable {
        /// Send `entry.query` with `entry.place` as a speculative quick search.
        case fire(SpecEntry)
        /// Cancel the spec's request (closing it lets the server abandon the race) and log fast_cancel.
        case cancel(id: Int, reason: SpecCancelReason)
        /// Log fast_skip (at most once per item and reason; never no_cue or general, A13).
        case skip(Skip)
    }

    /// Why the model's call did not adopt a spec (fast_miss.reason).
    enum MissReason: String, CaseIterable, Sendable {
        /// No spec in the book. Write `MissReason.noSpec`: a bare `.none` next to optionals is `Optional.none`.
        case noSpec = "none"
        case unexplained, numbers, reverse
        /// The answer in hand is unsure.
        case unsure
        /// The answer in hand is sure but has no https source (§5.2 point 5).
        case noSource = "no_source"
        case failed, expired, consumed, cancelled
    }

    enum Adoption: Equatable, Sendable {
        /// The answer is in hand: used at once. `reverse`: coverage of his words, 0-100.
        case ready(SpecEntry, reverse: Int)
        /// The search is still running: the call waits for it (SpecInFlightRule).
        case inFlight(SpecEntry, reverse: Int)
        /// Today's path. `reverse` is the reported entry's, nil without one.
        case miss(MissReason, reverse: Int?)
    }

    private struct Item: Equatable, Sendable {
        let id: String
        var claimed = false
        var fires = 0
        var lastQuery: String?
        /// Skip codes already reported for the item.
        var reported: Set<String> = []
    }

    let rules: FastAnswerRules
    /// Oldest first.
    private(set) var entries: [SpecEntry] = []
    private var items: [Item] = []
    /// Fire times inside the rolling minute. The server counted those calls, so they survive `cancelAll(.end)`.
    private var fireTimes: [Double] = []
    private var nextId = 1

    init(rules: FastAnswerRules) { self.rules = rules }

    func entry(id: Int) -> SpecEntry? { entries.first { $0.id == id } }

    // MARK: Text

    /// A wearer line's text for one server item, already classified with the injected exclusions (FA1-6).
    /// FA-1 fires on the server's final only; a partial returns nothing (FA2-2 adds the partial rules).
    mutating func heard(itemId: String, utterance: String, isFinal: Bool, source: SpecSource,
                        verdict: FastAnswerIntent.Verdict, item status: SpecItemStatus = SpecItemStatus(),
                        route: SpecRouteStatus = SpecRouteStatus(), place: QuickPlace? = nil,
                        at t: Double) -> [Action] {
        guard isFinal else { return [] }
        // A13: a line that is no lookup at all (no_cue, general) is never logged, whatever the item's state.
        if case .skip(let reason) = verdict, reason == .noCue || reason == .general { return [] }
        let index = itemIndex(itemId)
        if items[index].claimed { return report(.book(.claimed), item: index) }
        if !status.isCurrent { return report(.book(.late), item: index) }
        if status.declined { return report(.book(.declined), item: index) }
        guard case .lookup(let confidence, let query, let cues, let compound) = verdict else {
            if case .skip(let reason) = verdict { return report(.detector(reason), item: index) }
            return []
        }
        // FA1-6: strict mode turns an unnamed lookup into a skip, as the Python replay does (its detector reason, if it
        // had one, came first).
        if status.strictNoName { return report(.book(.strictNoName), item: index) }
        let key = DroppedToolRerun.key(query)
        if entries.contains(where: { $0.key == key && $0.adoptedBy == nil && isLive($0, at: t) }) {
            return report(.book(.dedupe), item: index)
        }
        if items[index].fires >= SpecTuning.firesPerItem { return report(.book(.budgetUtterance), item: index) }
        if let last = items[index].lastQuery, !addsContentWord(query, to: last) {
            return report(.book(.dedupe), item: index)
        }
        fireTimes.removeAll { t - $0 >= SpecTuning.minuteWindow }
        let perMinute = route.specAdmission ? SpecTuning.perMinuteWithAdmission : SpecTuning.perMinute
        if fireTimes.count >= perMinute { return report(.book(.budgetMinute), item: index) }
        if !route.specAdmission && route.callsLastMinute >= SpecTuning.routeShareSkipAt {
            return report(.book(.routeShare), item: index)
        }
        // A spec the pacer would not send (A1) cancels nothing and counts nothing.
        if let blocked = route.specBlocked { return report(.pacer(blocked), item: index) }

        // Fire. The item's earlier spec is replaced (refire); another item's running spec is cancelled, so at most one
        // runs (newer). An adopted spec is never cancelled here: it ends with its router task (A5).
        var actions: [Action] = []
        for i in entries.indices where entries[i].adoptedBy == nil {
            let replaced: SpecCancelReason?
            switch entries[i].state {
            case .inFlight: replaced = entries[i].itemId == itemId ? .refire : .newer
            case .ready: replaced = entries[i].itemId == itemId ? .refire : nil
            case .failed, .cancelled: replaced = nil
            }
            if let reason = replaced {
                entries[i].state = .cancelled(reason)
                actions.append(.cancel(id: entries[i].id, reason: reason))
            }
        }
        let entry = SpecEntry(id: nextId, itemId: itemId, query: query, key: key, source: source,
                              confidence: confidence, cues: cues, compound: compound, utterance: utterance,
                              place: place, firedAt: t)
        nextId += 1
        entries.append(entry)
        fireTimes.append(t)
        items[index].fires += 1
        items[index].lastQuery = query
        trimEntries()
        actions.append(.fire(entry))
        return actions
    }

    /// The model's quick_search for this item has started (the item its response answers, A5): later text of the
    /// item fires nothing. A spec already fired for it stays adoptable.
    mutating func claim(itemId: String) {
        items[itemIndex(itemId)].claimed = true
    }

    // MARK: Results and adoption

    /// The spec's request returned. A spec cancelled meanwhile stays cancelled.
    mutating func resultArrived(id: Int, result: QuickSearchResult?, error: String?, at t: Double) {
        guard let i = entries.firstIndex(where: { $0.id == id }), entries[i].state == .inFlight else { return }
        if let result {
            entries[i].state = .ready(result, arrivedAt: t)
        } else {
            entries[i].state = .failed(error ?? "error")
        }
    }

    /// The model called quick_search with `modelQuery`. The newest spec that matches and can be used is adopted
    /// (once); otherwise the miss names the newest matching spec's state, or the newest spec's match reason.
    mutating func adopt(callId: String, modelQuery: String, at t: Double) -> Adoption {
        var stateMiss: (MissReason, Int)?
        var textMiss: (MissReason, Int)?
        for i in entries.indices.reversed() {
            let entry = entries[i]
            let outcome = SpeculativeMatch.match(utterance: entry.utterance, modelQuery: modelQuery,
                                                 specQuery: entry.query, compound: entry.compound,
                                                 city: entry.place?.city, country: entry.place?.country, rules: rules)
            if let miss = outcome.miss {
                if textMiss == nil { textMiss = (miss.reason, outcome.reverse) }
                continue
            }
            if let blocked = blocker(entry, at: t) {
                if stateMiss == nil { stateMiss = (blocked, outcome.reverse) }
                continue
            }
            entries[i].adoptedBy = callId
            if case .ready = entry.state { return .ready(entries[i], reverse: outcome.reverse) }
            return .inFlight(entries[i], reverse: outcome.reverse)
        }
        if let miss = stateMiss ?? textMiss { return .miss(miss.0, reverse: miss.1) }
        return .miss(.noSpec, reverse: nil)
    }

    // MARK: Lifetime

    /// The controller's tick: an unused spec ends at its TTL; long-expired entries are forgotten.
    mutating func expire(at t: Double) -> [Action] {
        var actions: [Action] = []
        for i in entries.indices where entries[i].adoptedBy == nil && t - entries[i].firedAt >= SpecTuning.ttl {
            switch entries[i].state {
            case .inFlight, .ready:
                entries[i].state = .cancelled(.ttl)
                actions.append(.cancel(id: entries[i].id, reason: .ttl))
            case .failed, .cancelled:
                break
            }
        }
        entries.removeAll { t - $0.firedAt >= SpecTuning.ttl + SpecTuning.keepAfterTTL }
        fireTimes.removeAll { t - $0 >= SpecTuning.minuteWindow }
        return actions
    }

    /// `.end`: the router's tasks all ended (conversation end, reconnect, offline, background park), so every spec
    /// ends, adopted ones included, and the book forgets its entries and items; the renewal hand-over never calls
    /// this. Any other reason (in practice `.cancelCommand`, a cancel command: see its doc, or `.off`, the switch
    /// turned off) ends every unadopted spec; an adopted one ends with its router task (A5).
    mutating func cancelAll(reason: SpecCancelReason) -> [Action] {
        let everything = reason == .end
        var actions: [Action] = []
        for i in entries.indices {
            let adopted = entries[i].adoptedBy != nil
            let ends: Bool
            switch entries[i].state {
            case .inFlight: ends = everything || !adopted
            case .ready: ends = !adopted
            case .failed, .cancelled: ends = false
            }
            if ends {
                entries[i].state = .cancelled(reason)
                actions.append(.cancel(id: entries[i].id, reason: reason))
            }
        }
        if everything {
            entries.removeAll()
            items.removeAll()
        }
        return actions
    }

    /// FA1-6 (fast_miss.live_specs): the specs a model call could still adopt now, running or in hand, within their TTL.
    func liveSpecs(at t: Double) -> Int {
        entries.filter { $0.adoptedBy == nil && isLive($0, at: t) }.count
    }

    // MARK: Private

    private func isLive(_ entry: SpecEntry, at t: Double) -> Bool {
        guard t - entry.firedAt < SpecTuning.ttl else { return false }
        switch entry.state {
        case .inFlight, .ready: return true
        case .failed, .cancelled: return false
        }
    }

    /// Why a matching entry cannot be adopted now, or nil.
    private func blocker(_ entry: SpecEntry, at t: Double) -> MissReason? {
        if entry.adoptedBy != nil { return .consumed }
        switch entry.state {
        case .cancelled(let reason): return reason == .ttl ? .expired : .cancelled
        case .failed: return .failed
        case .inFlight, .ready: break
        }
        if t - entry.firedAt >= SpecTuning.ttl { return .expired }
        if case .ready(let result, _) = entry.state {
            if result.unsure { return .unsure }
            if !result.sources.contains(where: { $0.url?.lowercased().hasPrefix("https://") == true }) {
                return .noSource
            }
        }
        return nil
    }

    /// A refire needs at least one content word the item's last spec did not search (critique C).
    private func addsContentWord(_ query: String, to last: String) -> Bool {
        let before = Set(FastAnswerRules.words(FastAnswerRules.normalForm(last)))
        return FastAnswerRules.words(FastAnswerRules.normalForm(query))
            .contains { !rules.stopwords.contains($0) && !before.contains($0) }
    }

    /// The item's index, added when new (oldest items out first beyond `maxItems`).
    private mutating func itemIndex(_ itemId: String) -> Int {
        if let i = items.firstIndex(where: { $0.id == itemId }) { return i }
        items.append(Item(id: itemId))
        if items.count > SpecTuning.maxItems { items.removeFirst(items.count - SpecTuning.maxItems) }
        return items.count - 1
    }

    /// Each skip code once per item (A13).
    private mutating func report(_ skip: Skip, item index: Int) -> [Action] {
        let code: String
        switch skip {
        case .detector(let reason): code = reason.rawValue
        case .book(let reason): code = reason.rawValue
        case .pacer(let reason): code = reason.rawValue
        }
        guard items[index].reported.insert(code).inserted else { return [] }
        return [.skip(skip)]
    }

    /// At most `maxEntries`: the oldest entry that is not running goes first.
    private mutating func trimEntries() {
        while entries.count > SpecTuning.maxEntries {
            let i = entries.firstIndex { $0.state != .inFlight } ?? 0
            entries.remove(at: i)
        }
    }
}

// MARK: - An answer in hand's image (critique C)

/// FA1-6: a spec's answer in hand gets its fact image fetched early (the card's 600 ms image wait is then spent before
/// the model asks) only when it will likely be used, so an unused lookup costs no third-party fetch.
enum SpecImagePrefetch {
    /// The image a sure answer with a fact would put on its card (nil: nothing to fetch), as the router's own rule
    /// for a result that arrives.
    static func image(of result: QuickSearchResult) -> String? {
        guard !result.unsure, result.fact != nil else { return nil }
        return result.factImageURL
    }

    /// Fetch it now: a high spec of a turn addressed to Aster, with lens images on. A spec already adopted needs none:
    /// its call's own task fetches the image, as today's does (the controller asks only for one not adopted yet).
    static func allowed(confidence: FastAnswerIntent.Confidence, addressed: Bool, imagesOn: Bool) -> Bool {
        confidence == .high && addressed && imagesOn
    }
}

// MARK: - The match

/// Does the model's quick_search query adopt a speculative search fired from his words (§5.2 with A2, A3)? The
/// model's words must be explained by the words the spec searched; reverse coverage counts his own words. The order
/// and the lists are the rules file's ("_doc", "Match order"), the same as the Python port's `match`.
enum SpeculativeMatch {
    enum Miss: String, CaseIterable, Sendable {
        /// A word of the model's query is not his (nor a synonym, alias, stem or near spelling of one) and not neutral.
        case unexplained
        /// A number of the model's query is not one he said, nor a neutral date or year.
        case numbers
        /// The model's query covers too little of what he said (0.5; 0.8 for a compound line).
        case reverse

        var reason: SpeculativeBook.MissReason {
            switch self {
            case .unexplained: return .unexplained
            case .numbers: return .numbers
            case .reverse: return .reverse
            }
        }
    }

    struct Outcome: Equatable, Sendable {
        /// nil: adopt.
        let miss: Miss?
        /// Reverse coverage, 0-100.
        let reverse: Int

        var adopts: Bool { miss == nil }
    }

    /// `utterance`: his line (step 1 runs here). `specQuery`: the query the spec sent; nil works it out from his
    /// words (`FastAnswerIntent.queryCut`, A2's keyword cut included). `city` / `country`: the place the spec request
    /// sent; nothing else is neutral as a place (A3).
    static func match(utterance: String, modelQuery: String, specQuery: String?, compound: Bool, city: String?,
                      country: String?, rules: FastAnswerRules) -> Outcome {
        let sides = Sides(utterance: utterance, modelQuery: modelQuery, specQuery: specQuery, city: city,
                          country: country, rules: rules)
        let coverage = sides.reverse()
        let reverse = Int((coverage * 100).rounded(.toNearestOrEven))
        for (token, neutral) in sides.model where !hasDigit(token) {
            let explained = neutral || sides.aliasSpec.contains(token)
                || sides.spec.contains { related(token, $0, rules: rules) }
            if !explained { return Outcome(miss: .unexplained, reverse: reverse) }
        }
        let specWords = Set(sides.specWords)
        for (token, neutral) in sides.model where hasDigit(token) && !(specWords.contains(token) || neutral) {
            return Outcome(miss: .numbers, reverse: reverse)
        }
        let need = compound ? rules.limits.reverseMinCompound : rules.limits.reverseMin
        if coverage < need { return Outcome(miss: .reverse, reverse: reverse) }
        return Outcome(miss: nil, reverse: reverse)
    }

    /// His words, the spec's words and the model's query, prepared once (the Python port's `_Sides`).
    private struct Sides {
        let rules: FastAnswerRules
        /// His step-1 words with phrase synonyms replaced.
        let his: [String]
        /// The spec query's words with phrase synonyms replaced, and its content words.
        let specWords: [String]
        let spec: [String]
        /// He said a relative day ("last night", "tomorrow", a weekday).
        let relative: Bool
        let hisYears: Set<String>
        /// The words of the place the spec sent (its city, its country and that country's words).
        let place: Set<String>
        /// Words explained by an alias found in the spec's text, and in the model's.
        let aliasSpec: Set<String>
        let aliasModel: Set<String>
        /// The model's content words, each with whether it is neutral.
        let model: [(token: String, neutral: Bool)]

        init(utterance: String, modelQuery: String, specQuery: String?, city: String?, country: String?,
             rules: FastAnswerRules) {
            self.rules = rules
            let hisText = FastAnswerIntent.cleaned(utterance, rules: rules).text
            let specText = FastAnswerRules.normalForm(
                specQuery ?? FastAnswerIntent.queryCut(hisText, rules: rules).query ?? hisText)
            let modelText = FastAnswerRules.normalForm(modelQuery)
            his = SpeculativeMatch.applySynonyms(hisText, rules: rules)
            specWords = SpeculativeMatch.applySynonyms(specText, rules: rules)
            spec = specWords.filter { !rules.stopwords.contains($0) }
            relative = rules.relativeDays.contains { FastAnswerRules.contains($0, inNormalised: hisText) }
            hisYears = Set(his.filter { SpeculativeMatch.isYear($0, rules: rules) })
            place = SpeculativeMatch.placeWords(city: city, country: country, rules: rules)
            aliasSpec = SpeculativeMatch.aliasWords(specText, rules: rules)
            aliasModel = SpeculativeMatch.aliasWords(modelText, rules: rules)
            let modelAll = SpeculativeMatch.applySynonyms(modelText, rules: rules)
            let flags = Self.neutralFlags(modelAll, rules: rules, relative: relative, hisYears: hisYears, place: place)
            model = zip(modelAll, flags).filter { !rules.stopwords.contains($0.0) }.map { (token: $0.0, neutral: $0.1) }
        }

        /// Neutral on either side: a neutral word, the place the spec sent, a month when he said a relative day.
        func neutralWord(_ token: String) -> Bool {
            Self.neutralWord(token, rules: rules, relative: relative, place: place)
        }

        static func neutralWord(_ token: String, rules: FastAnswerRules, relative: Bool, place: Set<String>) -> Bool {
            rules.neutral.contains(token) || place.contains(token) || (relative && rules.months.contains(token))
        }

        /// For each of the model's tokens (stopwords included, in order): is it neutral? A number is neutral only as
        /// a date's day (next to a month, stopwords other than months left out, when he said a relative day:
        /// "23 October", "October 23rd") or as a year (when he said no year, or that same year).
        static func neutralFlags(_ tokens: [String], rules: FastAnswerRules, relative: Bool, hisYears: Set<String>,
                                 place: Set<String>) -> [Bool] {
            // "may" is a stopword and a month: it still marks a date.
            let marks = tokens.indices.filter { !rules.stopwords.contains(tokens[$0]) || rules.months.contains(tokens[$0]) }
            var flags = [Bool](repeating: false, count: tokens.count)
            for (k, i) in marks.enumerated() {
                let token = tokens[i]
                if rules.stopwords.contains(token) { continue }
                if SpeculativeMatch.isYear(token, rules: rules) {
                    flags[i] = hisYears.isEmpty || hisYears.contains(token)
                } else if SpeculativeMatch.isDayNumber(token, rules: rules) {
                    let beside = marks[max(k - 1, 0)..<k].map { tokens[$0] } + marks[(k + 1)..<min(k + 2, marks.count)]
                        .map { tokens[$0] }
                    flags[i] = relative && beside.contains { rules.months.contains($0) }
                } else {
                    flags[i] = neutralWord(token, rules: rules, relative: relative, place: place)
                }
            }
            return flags
        }

        /// The share of his content words the model's query covers: his words minus stopwords, neutral words and
        /// words inside time or relative-day phrases; a number he said always counts.
        func reverse() -> Double {
            var dated = Set<Int>()
            for phrase in rules.datePhrases {
                for start in FastAnswerRules.positions(of: phrase, in: his) { dated.formUnion(start..<(start + phrase.count)) }
            }
            let mine = his.indices.filter { i in
                !rules.stopwords.contains(his[i]) && !dated.contains(i)
                    && (SpeculativeMatch.hasDigit(his[i]) || !neutralWord(his[i]))
            }.map { his[$0] }
            guard !mine.isEmpty else { return 1 }
            let modelTokens = model.map(\.token)
            let covered = mine.filter { word in
                aliasModel.contains(word) || modelTokens.contains { SpeculativeMatch.related(word, $0, rules: rules) }
            }.count
            return Double(covered) / Double(mine.count)
        }
    }

    // MARK: Words

    /// Phrase synonyms replaced by their token, most words first, on whole words.
    static func applySynonyms(_ text: String, rules: FastAnswerRules) -> [String] {
        let words = FastAnswerRules.words(text)
        var out: [String] = []
        var i = 0
        while i < words.count {
            if let hit = rules.phraseSynonyms.first(where: { synonym in
                i + synonym.words.count <= words.count
                    && words[i..<(i + synonym.words.count)].elementsEqual(synonym.words)
            }) {
                out.append(hit.token)
                i += hit.words.count
            } else {
                out.append(words[i])
                i += 1
            }
        }
        return out
    }

    /// Two words are related when equal; a word with a digit only to an equal word; otherwise when they share a
    /// synonym group, a light stem, or are one edit apart and both long enough.
    static func related(_ a: String, _ b: String, rules: FastAnswerRules) -> Bool {
        if a == b { return true }
        if hasDigit(a) || hasDigit(b) { return false }
        if let groupsA = rules.synonymIndex[a], let groupsB = rules.synonymIndex[b], !groupsA.isDisjoint(with: groupsB) {
            return true
        }
        if !stems(a, rules: rules).isDisjoint(with: stems(b, rules: rules)) { return true }
        let n = rules.limits.fuzzyMinChars
        return a.unicodeScalars.count >= n && b.unicodeScalars.count >= n && oneEdit(a, b)
    }

    /// The word and its light stems: "ing", "ed", "es" or "s" off a word of at least `stem_min_chars`, leaving at
    /// least `stem_min_root`.
    static func stems(_ word: String, rules: FastAnswerRules) -> Set<String> {
        var out: Set<String> = [word]
        let scalars = Array(word.unicodeScalars)
        guard scalars.count >= rules.limits.stemMinChars else { return out }
        for suffix in ["ing", "ed", "es", "s"] {
            let s = Array(suffix.unicodeScalars)
            guard scalars.count - s.count >= rules.limits.stemMinRoot, scalars.suffix(s.count).elementsEqual(s) else {
                continue
            }
            var root = String.UnicodeScalarView()
            root.append(contentsOf: scalars.dropLast(s.count))
            out.insert(String(root))
        }
        return out
    }

    /// Levenshtein distance of at most 1, on Unicode scalars.
    static func oneEdit(_ a: String, _ b: String) -> Bool {
        let x = Array(a.unicodeScalars), y = Array(b.unicodeScalars)
        if x == y { return true }
        if abs(x.count - y.count) > 1 { return false }
        if x.count == y.count { return zip(x, y).filter { $0 != $1 }.count == 1 }
        let (short, long) = x.count < y.count ? (x, y) : (y, x)
        var i = 0
        while i < short.count && short[i] == long[i] { i += 1 }
        return short[i...].elementsEqual(long[(i + 1)...])
    }

    static func hasDigit(_ word: String) -> Bool {
        word.unicodeScalars.contains { CharacterSet.decimalDigits.contains($0) }
    }

    static func isYear(_ word: String, rules: FastAnswerRules) -> Bool {
        rules.patterns.year.firstMatch(in: word) != nil
    }

    static func isDayNumber(_ word: String, rules: FastAnswerRules) -> Bool {
        guard let day = rules.patterns.dayNumber.firstMatch(in: word)?.group(1).flatMap({ Int($0) }) else { return false }
        return (1...31).contains(day)
    }

    /// The words of every alias group with a form in the text.
    static func aliasWords(_ text: String, rules: FastAnswerRules) -> Set<String> {
        rules.aliasGroups.reduce(into: Set<String>()) { out, group in
            if group.forms.contains(where: { FastAnswerRules.contains($0, inNormalised: text) }) {
                out.formUnion(group.words)
            }
        }
    }

    /// A3: only the city and country the spec request itself sent are neutral (home never is).
    static func placeWords(city: String?, country: String?, rules: FastAnswerRules) -> Set<String> {
        var out = Set(FastAnswerRules.words(FastAnswerRules.normalForm(city ?? "")))
        if let country, !country.isEmpty {
            out.formUnion(FastAnswerRules.words(FastAnswerRules.normalForm(country)))
            for phrase in rules.countryWords[country.uppercased(), default: []] {
                out.formUnion(FastAnswerRules.words(phrase))
            }
        }
        return out
    }
}

// MARK: - An adopted search still running (A4)

/// What an adopted in-flight spec becomes when it returns, and the one fallback search (FA1-5 applies it inside the
/// router task). The fallback's own outcome is the call's, never a second fallback.
struct SpecInFlightRule: Equatable, Sendable {
    enum Decision: Equatable, Sendable {
        /// Deliver this result as the call's answer.
        case deliver(QuickSearchResult)
        /// This error is the call's own outcome: today's handling (a promotable search_timeout / timeout promotes
        /// to the longer look; after the fallback, any error takes today's failure path).
        case callOutcome(String)
        /// Run the model's own query once (fast_fallback why=<code>), within the call's original timeline.
        case fallback(why: String)
        /// The router task itself was cancelled: nothing more, never a fallback search (A5).
        case stop
    }

    /// A fallback search already ran for this call.
    private(set) var fellBack = false

    mutating func decide(result: QuickSearchResult?, error: String?, specQuery: String, modelQuery: String,
                         routerCancelled: Bool) -> Decision {
        if routerCancelled { return .stop }
        if fellBack {
            if let result { return .deliver(result) }
            return .callOutcome(error ?? "error")
        }
        if let result {
            // A4: an unsure spec hides the model's better query unless both ask the same thing.
            if !result.unsure || DroppedToolRerun.key(specQuery) == DroppedToolRerun.key(modelQuery) {
                return .deliver(result)
            }
            fellBack = true
            return .fallback(why: "unsure")
        }
        let code = error ?? "error"
        if QuickPromotion.promotes(code: code) { return .callOutcome(code) }
        fellBack = true
        return .fallback(why: code)
    }

    /// The adopted search's deadline: the call's normal one minus the spec's age, never under
    /// `SpecTuning.minAdoptedDeadline` (and never longer than the normal one).
    static func deadline(normal: Double, specAge: Double) -> Double {
        max(SpecTuning.minAdoptedDeadline, normal - max(0, specAge))
    }
}

// MARK: - The pacer (A1)

/// Keeps speculative searches from costing his real lookups on a server without spec admission, which counts specs
/// and real calls together: one call per device per second, 10 a minute, 120 an hour, 4 slots per instance
/// (server.py:110-114). Owned by AsterAPI behind a lock (FA1-4); every time is the caller's monotonic clock. FA1-4's
/// rule lives here too: no spec while a real call waits for its release time or its one retry (`realCallsWaiting`).
struct QuickRoutePacer: Equatable, Sendable {
    /// The live server refuses a second call within 1 s (server.py:111).
    static let interval: Double = 1.05
    /// A1: at this many quick-route calls in the rolling hour, specs stop (the live server's cap is 120).
    static let hourBudget = 80
    static let hourWindow: Double = 3600
    static let minuteWindow: Double = 60
    /// A1: a real call refused with quick_busy while a spec held a slot is retried once after this.
    static let busyRetryDelay: Double = 0.5
    /// A1: a cancelled spec may hold its slot this long after the cancel.
    static let busyNearCancel: Double = 2
    /// §5.5: a real call refused with quick_too_soon this soon after a spec call is retried once after 0.6 s.
    static let tooSoonNearSpec: Double = 1.2
    static let tooSoonRetryDelay: Double = 0.6

    /// Why a spec is not sent (fast_skip.reason).
    enum SpecSkip: String, CaseIterable, Sendable {
        /// Within 1.05 s of another call on a server without spec admission, or while a real call waits (FA1-4).
        case paced
        /// 80 quick-route calls in the rolling hour (A1).
        case budgetHour = "budget_hour"
        /// The server refused for a rate, hourly or daily budget: specs stop for that window (A1).
        case serverBudget = "server_budget"
    }

    enum SpecDecision: Equatable, Sendable {
        case send
        case skip(SpecSkip)
    }

    /// The server echoed X-Aster-Spec or refused with a quick_spec_* code; kept for the app run.
    private(set) var specAdmission = false
    private(set) var lastSpecAt: Double?
    private(set) var lastRealAt: Double?
    private(set) var specsInFlight = 0
    private var lastSpecFinishAt: Double?
    private var lastSpecCancelAt: Double?
    private var specsStoppedUntil: Double?
    /// Every quick-route call of the last hour, specs and real calls.
    private var sends: [Double] = []
    /// FA1-4: real calls waiting, for their release time (`delayForReal`) or for their one retry. No spec goes out
    /// meanwhile, with or without spec admission, so a spec that slips in as that wait ends can neither get his call
    /// refused as too soon nor take the server slot its retry needs (slots are shared even with spec admission).
    private(set) var realCallsWaiting = 0

    /// How long a real call waits: the rest of 1.05 s after the last spec, or 0. Every real call in that window waits
    /// for the same release time, so sibling calls of one response stay together. 0 once the server admits specs.
    func delayForReal(now: Double) -> Double {
        guard !specAdmission, let spec = lastSpecAt else { return 0 }
        return max(0, Self.interval - (now - spec))
    }

    /// The budget reasons come first (they last longer), then a waiting real call, then the interval.
    func allowSpec(now: Double) -> SpecDecision {
        if let until = specsStoppedUntil, now < until { return .skip(.serverBudget) }
        if !specAdmission, calls(within: Self.hourWindow, of: now) >= Self.hourBudget { return .skip(.budgetHour) }
        if realCallsWaiting > 0 { return .skip(.paced) }
        if specAdmission { return .send }
        let last = [lastRealAt, lastSpecAt].compactMap { $0 }.max()
        if let last, now - last < Self.interval { return .skip(.paced) }
        return .send
    }

    mutating func noteSent(speculative: Bool, at t: Double) {
        sends.removeAll { t - $0 >= Self.hourWindow }
        sends.append(t)
        if speculative {
            lastSpecAt = t
            specsInFlight += 1
        } else {
            lastRealAt = t
        }
    }

    /// FA1-4: a real call starts waiting, for its release time or for its one retry; no spec goes out meanwhile.
    mutating func noteRealWaiting() { realCallsWaiting += 1 }

    /// FA1-4: a waiting real call leaves at `t`. It stops waiting in the same step its send is noted, so no spec slips
    /// in between.
    mutating func noteRealReleased(at t: Double) {
        realCallsWaiting = max(0, realCallsWaiting - 1)
        noteSent(speculative: false, at: t)
    }

    /// FA1-4: a waiting real call was cancelled (or ran out of time) before it left: it stops waiting; nothing was sent.
    mutating func noteRealWaitCancelled() { realCallsWaiting = max(0, realCallsWaiting - 1) }

    /// A spec's request ended: it returned (`cancelled: false`) or the phone cancelled it.
    mutating func noteSpecEnded(cancelled: Bool, at t: Double) {
        specsInFlight = max(0, specsInFlight - 1)
        if cancelled { lastSpecCancelAt = t } else { lastSpecFinishAt = t }
    }

    /// A speculative response echoed X-Aster-Spec: 1.
    mutating func noteEcho() { specAdmission = true }

    /// A quick-route call was refused with `code`.
    mutating func noteRefusal(code: String, speculative: Bool, at t: Double) {
        if code.hasPrefix("quick_spec_") { specAdmission = true }
        // On a server without spec admission his real calls share the specs' budget, so their refusals count too.
        guard speculative || !specAdmission else { return }
        let window: Double
        switch code {
        case "quick_rate_limited", "quick_spec_rate_limited": window = Self.minuteWindow
        case "quick_hourly_limit", "quick_spec_hourly_limit": window = Self.hourWindow
        case "quick_daily_limit": window = 86_400
        default: return
        }
        specsStoppedUntil = max(specsStoppedUntil ?? t, t + window)
    }

    /// A real call refused with `code` (sent at `sentAt`): the delay before its one retry, or nil. Only for refusals
    /// a spec caused: quick_busy while a spec held a slot (in flight now, finished after the call left, or cancelled
    /// within 2 s before it left), and quick_too_soon within 1.2 s of a spec call on a server without spec admission.
    func retryDelay(forRealRefusal code: String, sentAt: Double, now: Double, alreadyRetried: Bool) -> Double? {
        guard !alreadyRetried else { return nil }
        switch code {
        case "quick_busy":
            let held = specsInFlight > 0
                || (lastSpecFinishAt.map { $0 >= sentAt } ?? false)
                || (lastSpecCancelAt.map { $0 >= sentAt - Self.busyNearCancel } ?? false)
            return held ? Self.busyRetryDelay : nil
        case "quick_too_soon":
            guard !specAdmission, let spec = lastSpecAt, sentAt >= spec, sentAt - spec <= Self.tooSoonNearSpec else {
                return nil
            }
            return Self.tooSoonRetryDelay
        default:
            return nil
        }
    }

    /// What the book needs to know about the route (SpeculativeBook.heard), this pacer's verdict on a spec included.
    func routeStatus(now: Double) -> SpecRouteStatus {
        var status = SpecRouteStatus(specAdmission: specAdmission,
                                     callsLastMinute: calls(within: Self.minuteWindow, of: now))
        if case .skip(let reason) = allowSpec(now: now) { status.specBlocked = reason }
        return status
    }

    private func calls(within window: Double, of now: Double) -> Int {
        sends.filter { now - $0 < window && $0 <= now }.count
    }
}
