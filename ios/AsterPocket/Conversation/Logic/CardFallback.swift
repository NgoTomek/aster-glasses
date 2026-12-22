// Card fallback (STABILITY_SPEC §5.2-§5.3; Build A A2, docs/BUILD_A_PLAN.md §3.2). Owner: L.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Builds a fact card when the model
// skipped `show_card` for an answer with a number: from the quick result (value verbatim in the
// reply AND in the evidence) or from one spoken number (no hedge, no question, no negation). It
// never computes, converts, rounds or reformats a value; the card still goes through CardValidator.
// Callers: ConversationController+Events `responseDone` (owner C) and ToolRouter
// `deliverQuickIfReady` when `QuickAnswerCard.build` is nil (owner Q), both behind `flagCardFallback`.
// Logs (`card_fallback`, `card_missing`) belong to the callers: reason codes and lengths only,
// never the value or the label.
//
// Patch M2 V8 (audit-lens-ui L1: 0 of 143 fallback cards were built, because the model speaks ranges, hedges
// and several values): NUMBER FIRST, ahead of M1's caption card. A range stays ONE value ("31 to 35 degrees" ->
// "31-35°"), an approximation is marked ("roughly £4.50" -> "≈£4.50"; the plan's "~" is stripped by the shared
// text cleaner, see `NumberFirst.approxMark`), 2-3 labelled values become a compare
// card, and a number is never cut (a value that does not fit is no card, never a cut one). Every digit is still
// one the reply said and the validator still checks it against the evidence.
// Patch M2 V9 (L9): an unsure quick result gets a card marked as a guide instead of none.
// Patch M4 (docs/visuals-m4/SPEC.md §3.1 rule 1, §3.7; owner R): the spoken-number path (S8), the spoken answer card
// (S1) and the remainder card (S7) run only behind `flagSpokenCards` (default off); see `SpeechToLens`.

import Foundation

enum CardFallback {
    enum Source: String, Sendable { case quickResult, spokenNumber }

    struct Input: Equatable, Sendable {
        /// What Aster said in this response (transcript); empty on the quick path before speech.
        var replyText: String
        var responseHadShowCard: Bool
        /// A quick / app card is already up for this answer.
        var appCardSentForResponse: Bool
        /// The result this response delivers, if any.
        var quick: QuickSearchResult?
        /// Quick result texts (empty for a plain answer).
        var evidence: [String]
        var addressed: Bool
        /// Available, cards on, not quiet-routed, not refused.
        var lensAcceptsCards: Bool
        /// Patch M4 (SPEC §3.7 S8): the spoken-number path (a card from a number Aster SAID) runs only with
        /// `ExperienceSettings.flagSpokenCards` (default off). The quick-result path is structure, not speech, and
        /// is unaffected. Off: `.none(reason: "speech_off")`.
        var spokenNumbers = false
        /// Responsive round 2 fix-up (the skeptic, finding 5): the lookup's own label (the tool's `label`, "Pret prices"),
        /// the answer card's label when neither side of its number makes one. nil: none.
        var taskLabel: String? = nil
    }

    enum Outcome: Equatable, Sendable {
        case card(ShowCardArgs, Source)
        case none(reason: String)
    }

    /// The label budget (a fact card's label line, §4.5 fragment).
    static let labelLimit = 26
    /// The spoken path only looks at short replies.
    static let maxSpokenWords = 30

    static func decide(_ i: Input) -> Outcome {
        if i.responseHadShowCard { return .none(reason: "model_card") }
        if i.appCardSentForResponse { return .none(reason: "app_card") }
        if !i.addressed { return .none(reason: "not_addressed") }
        if !i.lensAcceptsCards { return .none(reason: "lens") }
        if let q = i.quick { return quickPath(q, i) }
        guard i.spokenNumbers else { return .none(reason: SpeechToLens.offReason) }
        return spokenPath(i.replyText)
    }

    // MARK: Quick result path (§5.3 rule 2)

    private static func quickPath(_ q: QuickSearchResult, _ i: Input) -> Outcome {
        if q.viaResearchFallback { return .none(reason: "research_fallback") }
        if q.unsure { return unsurePath(q, i) }
        let evidence = i.evidence.isEmpty ? q.evidenceTexts : i.evidence
        let evidenceKey = normalised(evidence.joined(separator: " "))
        let replyKey = normalised(i.replyText)
        // Candidate values, in order: the result's fact value, then each fact's numeric tokens.
        var candidates: [(value: String, label: String?, from: String?)] = []
        if let f = q.fact, !f.value.isEmpty { candidates.append((f.value, f.label, nil)) }
        for fact in q.facts {
            for token in numericTokens(in: fact) { candidates.append((token.text, nil, fact)) }
        }
        for c in candidates {
            let key = normalised(c.value)
            guard !key.isEmpty, evidenceKey.contains(key) else { continue }
            // Before speech (the quick path) only the evidence match is needed; after it the value must
            // also be what Aster said.
            if !replyKey.isEmpty, !replyKey.contains(key) { continue }
            let label: String?
            if let l = c.label, !l.isEmpty {
                label = LensText.cutAtWord(l, limit: labelLimit).text
            } else if let from = c.from {
                label = labelFragment(from, removing: c.value)
            } else {
                label = nil
            }
            guard let label, wordCount(label) >= 2 else { return .none(reason: "no_label") }
            let args = ShowCardArgs(kind: "fact", title: c.value, sourceIds: q.sources.prefix(1).map(\.id), label: label)
            return .card(args, .quickResult)
        }
        // Responsive round 2 (S1031 finding 5): neither the fact nor the facts gave a value: the answer's own number.
        if let card = answerCard(q, i) { return card }
        return .none(reason: "no_number")
    }

    /// Responsive round 2 (S1031 finding 5, 27 Oct): a sure result whose fact and facts gave no value gets its fact card
    /// from its answer's one number, read as NumberFirst reads a spoken reply (a range stays one value, an approximation is
    /// marked; a bound, a question or a negation is no card), labelled by the words of that number's own sentence. A bare
    /// whole number (a house number, a count) and two or more values are left to the model's own card. After speech the
    /// value must also be what Aster said. On S1031 (13:20:30) a result with no fact and no facts got no card; the model,
    /// asked by `noCardLine` to call show_card, answered with the card alone, so its spoken answer needed a second create
    /// and began 4.6 s after the result (the other spoken results: 0.6-2.4 s).
    private static func answerCard(_ q: QuickSearchResult, _ i: Input) -> Outcome? {
        let text = q.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, wordCount(text) <= maxNumberWords,
              case .success(let values) = NumberFirst.values(in: text), values.count == 1,
              !isBareWholeNumber(values[0].text) else { return nil }
        let replyKey = normalised(i.replyText)
        if !replyKey.isEmpty, !replyKey.contains(normalised(NumberFirst.digits(values[0].text))) { return nil }
        // The label comes from the value's own sentence, never from the words of another one.
        let own = sentence(containing: values[0].range, in: text)
        guard case .success(let inOwn) = NumberFirst.values(in: own), inOwn.count == 1,
              let label = answerLabel(own, value: inOwn[0].range, taskLabel: i.taskLabel) else { return nil }
        return .card(ShowCardArgs(kind: "fact", title: inOwn[0].text, sourceIds: q.sources.prefix(1).map(\.id), label: label),
                     .quickResult)
    }

    /// Words that never begin or end a label taken from one side of a number: articles, the copula and the verbs a value
    /// is said with, fillers, prepositions, conjunctions and the hedges NumberFirst already writes as "≈".
    static let labelEdgeWords: Set<String> = [
        "a", "an", "the", "is", "are", "was", "were", "be", "it", "it's", "it’s", "its", "that", "that's", "that’s", "this",
        "there", "there's", "there’s", "here", "costs", "cost", "currently", "now", "right", "today", "just", "only",
        "at", "of", "for", "in", "on", "to", "from", "by", "with", "per", "each", "than", "as", "into",
        "and", "or", "but", "so", "while", "though", "also", "then", "between", "about", "around", "roughly",
        "approximately", "approx", "nearly", "almost", "probably", "maybe", "some", "circa",
    ]

    /// Responsive round 2 fix-up (the skeptic, finding 5, 28 Oct): the answer card's label is the words on ONE side of its
    /// number in its own sentence, in their order: the words before it, from the start of their clause ("A flat white at
    /// Costa is £3.40 for a small." -> "Flat white at Costa"; "The next train leaves at 07:40 from platform B." -> "Next
    /// train leaves"), else the words after it, to the end of their clause (a number first: "£3.95 for a regular Pret flat
    /// white." -> "Regular Pret flat white"), else the lookup's own label ("Pret prices"), else nil (no card of the
    /// phone's; the model's line asks for the words first). 3a8d945 cut the number out of the whole sentence, so the words
    /// on either side ran together: "£3.40 · Flat white at Costa for a…", "07:40 · Next train leaves at from…".
    static func answerLabel(_ sentence: String, value r: Range<String.Index>, taskLabel: String?) -> String? {
        let clauseMarks: Set<Character> = [",", ";", ":", "(", ")", "—", "–"]
        // Before: back to the start of the clause that holds the number ("Pret flat white: £3.95" keeps its words).
        var head = Substring(sentence[..<r.lowerBound])
        while let last = head.last, last.isWhitespace || clauseMarks.contains(last) || last == "-" { head = head.dropLast() }
        if let mark = head.lastIndex(where: { clauseMarks.contains($0) }) { head = head[head.index(after: mark)...] }
        if let label = labelPhrase(NumberFirst.words(head)) { return label }
        // After: to the end of the clause that follows the number.
        var tail = Substring(sentence[r.upperBound...])
        while let first = tail.first, first.isWhitespace || clauseMarks.contains(first) || first == "-" { tail = tail.dropFirst() }
        if let mark = tail.firstIndex(where: { clauseMarks.contains($0) }) { tail = tail[..<mark] }
        if let label = labelPhrase(NumberFirst.words(tail)) { return label }
        let own = LensText.clean(taskLabel ?? "").trimmingCharacters(in: .whitespaces)
        guard wordCount(own) >= 2, !own.contains(where: \.isNumber), LensText.visibleLength(own) <= labelLimit else { return nil }
        return own
    }

    /// One side's words as a label: the edge words stripped at both ends, at least 2 words and no number left, within the
    /// label budget (whole words, cut before an ellipsis, never ending on an edge word), the first letter capitalised.
    private static func labelPhrase(_ words: [String]) -> String? {
        var w = words
        while let f = w.first, labelEdgeWords.contains(f.lowercased()) { w.removeFirst() }
        while let l = w.last, labelEdgeWords.contains(l.lowercased()) { w.removeLast() }
        guard w.count >= 2, !w.contains(where: { $0.contains(where: \.isNumber) }) else { return nil }
        var text = w.joined(separator: " ")
        if LensText.visibleLength(text) > labelLimit {
            var kept: [String] = []
            var length = 0
            for x in w {
                let add = (kept.isEmpty ? 0 : 1) + LensText.visibleLength(x)
                if length + add + 1 > labelLimit { break }   // + 1: the ellipsis
                kept.append(x)
                length += add
            }
            while let l = kept.last, labelEdgeWords.contains(l.lowercased()) { kept.removeLast() }
            guard kept.count >= 2 else { return nil }
            text = kept.joined(separator: " ") + LensText.ellipsis
        }
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// Digits (and thousands commas) only: no currency, unit, decimal point, time or mark.
    static func isBareWholeNumber(_ value: String) -> Bool { value.allSatisfy { $0.isNumber || $0 == "," } }

    // MARK: Spoken-number path (§5.3 rule 3)

    static let hedges = ["about", "around", "roughly", "approximately", "maybe", "i think", "not sure", "up to",
                         "over", "under", "at least", "almost", "nearly", "probably", "or so"]
    static let negations = ["not", "no longer", "can't", "cannot", "couldn't", "can’t", "couldn’t", "don't", "don’t",
                            "isn't", "isn’t", "wasn't", "wasn’t"]
    /// Neutral filler removed from the label ("It's currently £3.95" -> the topic words).
    static let filler: Set<String> = ["it's", "it’s", "its", "it", "is", "are", "was", "currently", "right", "now", "that's",
                                      "that’s", "there's", "there’s"]

    /// Patch M2 V8: a reply with numbers this long is still read for its values (the old 30-word rule refused
    /// most real replies as `too_long`).
    static let maxNumberWords = 45

    private static func spokenPath(_ reply: String) -> Outcome {
        var text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .none(reason: "no_number") }
        // A closing offer ("Want me to check another?") is not part of the answer.
        var sentences = SpokenAnswerCard.split(text)
        while sentences.count > 1, let last = sentences.last, SpokenAnswerCard.isOffer(last) { sentences.removeLast() }
        text = sentences.joined(separator: " ")
        guard wordCount(text) <= maxNumberWords else { return .none(reason: "too_long") }
        switch NumberFirst.values(in: text) {
        case .failure(let error):
            return .none(reason: error.reason)
        case .success(let values):
            if values.count == 1 {
                let v = values[0]
                guard let label = NumberFirst.label(text, removing: v.range) else { return .none(reason: "no_label") }
                guard wordCount(label) >= 2 else { return .none(reason: "no_label") }
                return .card(ShowCardArgs(kind: "fact", title: v.text, label: label), .spokenNumber)
            }
            guard let rows = NumberFirst.compareRows(values, in: text) else { return .none(reason: "ambiguous") }
            return .card(ShowCardArgs(kind: "compare", title: "", rows: rows), .spokenNumber)
        }
    }

    /// Patch M2 V9 (audit-lens-ui L9: two unsure results were spoken with prices and showed nothing, while a stale
    /// "Search failed" card stayed up): an unsure quick result gets its values as a card marked as a guide. The
    /// values come from the result's own answer (the evidence) and, after speech, must also be what was said.
    static let unsureMark = "guide · unsure"

    private static func unsurePath(_ q: QuickSearchResult, _ i: Input) -> Outcome {
        let source = ([q.fact?.value, q.answer] + q.facts).compactMap { $0 }.filter { !$0.isEmpty }
        let replyKey = normalised(i.replyText)
        for text in source {
            guard case .success(let values) = NumberFirst.values(in: text, approximate: true) else { continue }
            if !replyKey.isEmpty, !values.allSatisfy({ replyKey.contains(normalised(NumberFirst.digits($0.text))) }) { continue }
            let ids = Array(q.sources.prefix(1).map(\.id))
            if values.count == 1 {
                let v = values[0]
                let fragment = q.fact?.label.isEmpty == false ? q.fact?.label : NumberFirst.label(text, removing: v.range)
                let label = NumberFirst.markedLabel(fragment, mark: "guide")
                return .card(ShowCardArgs(kind: "fact", title: v.text, sourceIds: ids, label: label), .quickResult)
            }
            if let rows = NumberFirst.compareRows(values, in: text) {
                return .card(ShowCardArgs(kind: "compare", title: unsureMark, rows: rows, sourceIds: ids), .quickResult)
            }
        }
        return .none(reason: "unsure")
    }

    // MARK: Numeric tokens

    struct Token: Equatable {
        let text: String
        let range: Range<String.Index>
        /// 4 digits from 1900 to 2100 with no unit or currency: a year, not a value.
        let isYearAlone: Bool
    }

    /// `[£$€]?\d[\d,.:]*\s?(%|°[CF]?|p|k|m|km|mi|kg|min|h)?` (STABILITY_SPEC §5.3), with the number
    /// ending on a digit (a sentence's full stop is not part of it) and the unit a whole word.
    static let tokenPattern = #"[£$€]?\d(?:[\d,.:]*\d)?(?:\s?(?:%|°[CF]?|km|kg|min|mi|p|k|m|h)(?![A-Za-z]))?"#
    private static let tokenRegex = try? NSRegularExpression(pattern: tokenPattern)

    static func numericTokens(in s: String) -> [Token] {
        guard let re = tokenRegex else { return [] }
        return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { m in
            guard let r = Range(m.range, in: s) else { return nil }
            let t = String(s[r])
            let year = t.count == 4 && t.allSatisfy(\.isNumber) && (Int(t).map { (1900...2100).contains($0) } ?? false)
            return Token(text: t, range: r, isYearAlone: year)
        }
    }

    // MARK: Helpers

    /// Lowercased, without "," and whitespace (STABILITY_SPEC §5.3: "after normalising ',' and spaces").
    static func normalised(_ s: String) -> String {
        String(s.lowercased().filter { $0 != "," && !$0.isWhitespace })
    }

    /// The reply (or fact) without the value and the neutral filler, as a fragment of <= 26
    /// characters cut at a word. nil when nothing is left.
    static func labelFragment(_ text: String, removing value: String) -> String? {
        var s = text
        if let r = s.range(of: value) { s.removeSubrange(r) }
        var words = s.split(whereSeparator: { $0.isWhitespace }).map { w -> String in
            var x = String(w)
            while let l = x.last, ".,;:!".contains(l) { x.removeLast() }
            return x
        }.filter { !$0.isEmpty }
        words.removeAll { filler.contains($0.lowercased()) }
        while let first = words.first, ["a", "an", "the"].contains(first.lowercased()) { words.removeFirst() }
        while let last = words.last, ["a", "an", "the", "at", "of", "for", "is", "costs", "cost"].contains(last.lowercased()) {
            words.removeLast()
        }
        guard !words.isEmpty else { return nil }
        var joined = words.joined(separator: " ")
        joined = joined.prefix(1).uppercased() + joined.dropFirst()
        let cut = LensText.cutAtWord(joined, limit: labelLimit).text
        return cut.isEmpty ? nil : cut
    }

    static func wordCount(_ s: String) -> Int {
        s.split(whereSeparator: { $0.isWhitespace }).filter { $0 != LensText.ellipsis[...] }.count
    }

    /// Whole-word phrase match.
    private static func containsPhrase(_ haystack: String, _ phrase: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: phrase)
        guard let re = try? NSRegularExpression(pattern: "(?<![A-Za-z])" + escaped + "(?![A-Za-z])") else { return false }
        return re.firstMatch(in: haystack, range: NSRange(haystack.startIndex..., in: haystack)) != nil
    }

    /// The sentence of `text` that holds `r` (Patch M2: shared with NumberFirst).
    static func sentence(containing r: Range<String.Index>, in text: String) -> String {
        sentenceContaining(r, in: text)
    }

    private static func sentenceContaining(_ r: Range<String.Index>, in text: String) -> String {
        var start = text.startIndex
        var i = text.startIndex
        while i < r.lowerBound {
            let c = text[i]
            let next = text.index(after: i)
            if "!?".contains(c) || (c == "." && (next == text.endIndex || text[next].isWhitespace)) { start = next }
            i = next
        }
        var end = r.upperBound
        while end < text.endIndex {
            let c = text[end]
            let next = text.index(after: end)
            if "!?".contains(c) || (c == "." && (next == text.endIndex || text[next].isWhitespace)) { end = next; break }
            end = next
        }
        return String(text[start..<end])
    }

    /// STABILITY_SPEC §5.2: appended to the injected quick result message when no app card was built. Responsive round 2
    /// (S1031 finding 5): the words first, the card in the same response: "call show_card" alone got a card-only reply
    /// (13:20:34), whose spoken answer then needed a second create.
    static let noCardLine = "No card is on the lens. Say the answer first; if it has a number, then call show_card kind fact in the same response, with the value exactly as in this result and its source_ids."
}

// MARK: - Patch M4: speech never becomes lens text (SPEC §3.1 rule 1, §3.7)

/// Which speech-derived lens paths may run. All three are behind `ExperienceSettings.flagSpokenCards` (default
/// off): S1 the spoken answer card (`SpokenAnswerCard`), S7 the remainder card (`IncompleteReply.card`) and S8 the
/// spoken-number fallback (`CardFallback` spoken path). With the flag off nothing from the reply transcript reaches
/// `LensContent`; the lens shows tool results, phone providers or a model `show_card` (`points` for chat).
/// Pure; the caller (ConversationController+Events, owner R) asks before building anything.
enum SpeechToLens {
    enum Path: String, Sendable, CaseIterable {
        case spokenCard = "spoken_card"
        case remainder = "remainder"
        case spokenNumber = "spoken_number"
    }

    /// The `card_fallback` / `spoken_card` reason code when a path is off.
    static let offReason = "speech_off"

    static func allows(_ path: Path, settings: ExperienceSettings) -> Bool {
        _ = path
        return settings.flagSpokenCards
    }

    /// Every lens content the response-done hook could build from the reply alone under `settings` (the same
    /// decisions ConversationController+Events makes, in its order): the remainder card for an incomplete reply,
    /// else the spoken-number card, else the spoken answer card. Empty with the default flags (SPEC §9 test 1).
    /// `incomplete`: the reply was cut by `max_output_tokens` after its audio started.
    static func contents(reply: String, incomplete: Bool, settings: ExperienceSettings) -> [LensContent] {
        var out: [LensContent] = []
        if incomplete {
            if allows(.remainder, settings: settings), let c = IncompleteReply.card(replyText: reply) { out.append(c) }
            return out
        }
        let input = CardFallback.Input(replyText: reply, responseHadShowCard: false, appCardSentForResponse: false,
                                       quick: nil, evidence: [], addressed: true, lensAcceptsCards: true,
                                       spokenNumbers: allows(.spokenNumber, settings: settings))
        switch CardFallback.decide(input) {
        case .card(let args, _):
            if case .valid(let card) = CardValidator.validate(args, context: CardValidationContext(),
                                                              evidence: CardEvidence(texts: [reply])) {
                out.append(card.content)
            }
        case .none(let reason):
            if allows(.spokenCard, settings: settings), SpokenAnswerCard.captionableReasons.contains(reason) || reason == offReason,
               let c = SpokenAnswerCard.build(reply: reply) {
                out.append(c)
            }
        }
        return out
    }
}

// MARK: - Number first (Patch M2 V8)

/// Values as the model speaks them: ranges, approximations and several labelled values (audit-lens-ui L1).
/// Pure; every digit of a value is a digit of the reply, in the reply's order. Only the joining "-", the "≈"
/// mark and the unit words "degrees" / "percent" written as "°" / "%" are the app's.
enum NumberFirst {
    struct Value: Equatable {
        /// The value as it goes on the card ("31-35°", "≈£4.50", "£293").
        let text: String
        /// The span of the reply it was read from (the hedge word excluded).
        let range: Range<String.Index>
    }

    /// The mark in front of an approximate value. Not "~": the shared cleaner (LensText.clean, used by the card
    /// validator for every model-shaped field) strips "~" as a Markdown strike marker, which would show a guide
    /// price as exact. "≈" survives it.
    static let approxMark = "≈"

    /// Approximation words that become `approxMark` in front of a single value.
    static let approximate = ["about", "around", "roughly", "approximately", "approx", "nearly", "almost", "probably",
                              "maybe", "i think", "or so", "some", "circa", "close to", "just under", "just over"]
    /// Bounds that change the meaning: no card ("up to 20" is not "20").
    static let bounds = ["up to", "over", "under", "at least", "at most", "more than", "less than", "not sure", "below",
                         "above", "from"]
    /// Unit words written as their symbol after a value.
    static let unitWords: [(String, String)] = [("degrees celsius", "°C"), ("degrees", "°"), ("degree", "°"),
                                                ("per cent", "%"), ("percent", "%")]
    /// Card value limit (the validator's; a value that does not fit is no card, never a cut one).
    static let valueLimit = CardValidator.factValueLimit
    static let maxValues = 3

    /// The values of `text` (1-3), or why there is no number card: no_number, ambiguous (more than 3),
    /// question, hedged (a bound), negated, too_long (a value over the card limit). `approximate`: every value
    /// is a guide (unsure results): "≈" even without a hedge word.
    /// Crash fix (24 Oct): every slice is taken from `text` with `text`'s own indices and lowercased afterwards. A
    /// lowercased copy of the whole text is not index-compatible: some capitals lowercase to fewer UTF-8 bytes ("ẞ" -> "ß",
    /// the Kelvin sign -> "k", the Ohm sign -> "ω"), so a `text` index ran past the copy's end and trapped ("GROẞE PIZZA €12").
    static func values(in text: String, approximate forced: Bool = false) -> Result<[Value], ValueError> {
        let tokens = CardFallback.numericTokens(in: text).filter { !$0.isYearAlone }
        guard !tokens.isEmpty else { return .failure(ValueError("no_number")) }
        var out: [Value] = []
        var i = 0
        while i < tokens.count {
            let start = tokens[i].range.lowerBound
            var end = tokens[i].range.upperBound
            var first = tokens[i].text
            var second: String?
            // A range: "X to Y", "X-Y", "X–Y", "between X and Y" (both numbers spoken).
            if i + 1 < tokens.count {
                let gap = text[tokens[i].range.upperBound..<tokens[i + 1].range.lowerBound]
                    .trimmingCharacters(in: .whitespaces).lowercased()
                let before = text[..<tokens[i].range.lowerBound].split(whereSeparator: \.isWhitespace).last?.lowercased() ?? ""
                if ["to", "-", "–", "—", "or"].contains(gap) || (gap == "and" && before == "between") {
                    second = tokens[i + 1].text
                    end = tokens[i + 1].range.upperBound
                    i += 1
                }
            }
            // A unit word after the value ("31 to 35 degrees"), in any case, matched in `text` itself.
            var unit = ""
            let wordStart = text[end...].firstIndex { $0 != " " } ?? text.endIndex
            for (word, symbol) in unitWords {
                guard let r = text.range(of: word, options: [.anchored, .caseInsensitive], range: wordStart..<text.endIndex),
                      r.upperBound == text.endIndex || !text[r.upperBound].isLetter else { continue }
                unit = symbol
                end = r.upperBound
                break
            }
            if let s2 = second {
                // "£4.05 to £4.20" -> "£4.05-£4.20"; a trailing unit goes once, after the second value.
                first = first + "-" + s2 + unit
            } else {
                first += unit
            }
            // Hedges: the three words before the value (or "or so" right after it).
            let lastWords = text[..<start].split(whereSeparator: \.isWhitespace).suffix(3).joined(separator: " ").lowercased()
            let after = text[end...].trimmingCharacters(in: .whitespaces).lowercased()
            for b in bounds where containsPhrase(lastWords, b) { return .failure(ValueError("hedged")) }
            let hedged = forced || approximate.contains { containsPhrase(lastWords, $0) } || after.hasPrefix("or so")
            // A range is already approximate: it stays one plain value ("31-35°").
            if hedged, second == nil { first = approxMark + first }
            if LensText.visibleLength(first) > valueLimit { return .failure(ValueError("too_long")) }
            // A negation in the sentence that holds the value.
            let sentence = CardFallback.sentence(containing: start..<end, in: text)
            if sentence.contains("?") { return .failure(ValueError("question")) }
            for n in CardFallback.negations where containsPhrase(sentence.lowercased(), n) { return .failure(ValueError("negated")) }
            out.append(Value(text: first, range: start..<end))
            i += 1
        }
        guard out.count <= maxValues else { return .failure(ValueError("ambiguous")) }
        return .success(out)
    }

    struct ValueError: Error, Equatable {
        let reason: String
        init(_ r: String) { reason = r }
    }

    /// The digits and separators of a value, for the "was it said" check ("≈31.5°" -> "31.5").
    static func digits(_ value: String) -> String {
        String(value.filter { $0.isNumber || $0 == "." || $0 == "," })
    }

    /// Words that never label a value.
    static let stopwords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "with", "for", "in", "on", "at", "to", "from", "of", "by", "is", "are",
        "was", "were", "be", "been", "it", "it's", "it’s", "its", "that", "that's", "that’s", "this", "there", "there's",
        "here", "now", "today", "currently", "right", "so", "though", "while", "per", "each", "then", "than", "also",
        "i", "you", "we", "they", "he", "she", "my", "your", "about", "around", "roughly", "approximately", "nearly",
        "almost", "probably", "maybe", "some", "just", "costs", "cost", "usually", "typically", "generally", "which",
        "where", "when", "has", "have", "had", "will", "would", "can", "could", "should", "between", "into", "as",
        "guide", "prices", "price", "range", "ranges", "between", "say", "says", "think",
    ]

    static func words(_ s: Substring) -> [String] {
        s.split(whereSeparator: \.isWhitespace).map { w in
            var x = String(w)
            while let l = x.last, ".,;:!?)\"'".contains(l) { x.removeLast() }
            while let f = x.first, "(\"'".contains(f) { x.removeFirst() }
            return x
        }.filter { !$0.isEmpty }
    }

    static func isContent(_ w: String) -> Bool {
        let l = w.lowercased()
        return !stopwords.contains(l) && !l.contains(where: \.isNumber) && l.contains(where: \.isLetter)
    }

    /// One compare row label (<= `LensBudget.rowLabel`), or nil: the words right after the value up to a
    /// separator; else the last capitalised word before it in its segment (a place or a name); else the last
    /// content word before it.
    static func rowLabel(after: Substring, before: Substring) -> String? {
        var candidate: [String] = []
        let cut = after.prefix { !",.;:".contains($0) }
        for w in words(cut) {
            guard isContent(w) else { break }
            candidate.append(w)
            if candidate.count == 2 { break }
        }
        if candidate.isEmpty {
            let pre = words(before.split(whereSeparator: { ",.;:".contains($0) }).last ?? before[...])
            if let cap = pre.last(where: { isContent($0) && $0.first?.isUppercase == true }) {
                candidate = [cap]
            } else if let last = pre.last(where: isContent) {
                candidate = [last]
            }
        }
        guard !candidate.isEmpty else { return nil }
        var label = candidate.joined(separator: " ")
        if LensText.visibleLength(label) > LensBudget.rowLabel { label = candidate[0] }
        guard LensText.visibleLength(label) <= LensBudget.rowLabel else { return nil }
        return label.prefix(1).uppercased() + label.dropFirst()
    }

    /// 2-3 rows, each with its own label; nil when any value has none (no card rather than an unlabelled row).
    static func compareRows(_ values: [Value], in text: String) -> [CompareRow]? {
        guard (2...maxValues).contains(values.count) else { return nil }
        var rows: [CompareRow] = []
        for (i, v) in values.enumerated() {
            let afterEnd = i + 1 < values.count ? values[i + 1].range.lowerBound : text.endIndex
            let beforeStart = i > 0 ? values[i - 1].range.upperBound : text.startIndex
            guard let label = rowLabel(after: text[v.range.upperBound..<afterEnd], before: text[beforeStart..<v.range.lowerBound]),
                  LensText.visibleLength(v.text) <= LensBudget.rowValue else { return nil }
            guard !rows.contains(where: { $0.label.lowercased() == label.lowercased() }) else { return nil }
            rows.append(CompareRow(label: label, value: v.text))
        }
        return rows
    }

    /// The fact label: the reply without the value, the hedge and the filler (CardFallback.labelFragment rules).
    static func label(_ text: String, removing range: Range<String.Index>) -> String? {
        var s = text
        s.replaceSubrange(range, with: " ")
        var w = words(s[...])
        // Hedge words and unit words that stayed beside the value go too.
        let drop: Set<String> = Set(approximate.filter { !$0.contains(" ") }).union(["between"])
        w = w.filter { !drop.contains($0.lowercased()) }
        return CardFallback.labelFragment(w.joined(separator: " "), removing: "")
    }

    /// "<fragment> · <mark>" within the fact label budget (the fragment cut at a word), or the mark alone.
    static func markedLabel(_ fragment: String?, mark: String) -> String {
        let tail = " · " + mark
        guard let f = fragment, !f.isEmpty else { return mark.prefix(1).uppercased() + mark.dropFirst() }
        let room = CardFallback.labelLimit - LensText.visibleLength(tail)
        let cut = LensText.cutAtWord(f, limit: room).text
        let clean = cut.hasSuffix(LensText.ellipsis) ? String(cut.dropLast()).trimmingCharacters(in: .whitespaces) : cut
        return clean.isEmpty ? mark : clean + tail
    }

    static func containsPhrase(_ haystack: String, _ phrase: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: phrase)
        guard let re = try? NSRegularExpression(pattern: "(?<![A-Za-z])" + escaped + "(?![A-Za-z])") else { return false }
        return re.firstMatch(in: haystack, range: NSRange(haystack.startIndex..., in: haystack)) != nil
    }
}

// MARK: - Spoken answer card (Patch M1)

/// Patch M1 (hardware log 2 Oct 03:24: 1 of 24 lens sends was a content card; the model rarely calls
/// show_card and `CardFallback` only builds numbers). When a spoken reply put no card up, its own words
/// go on the lens as the turn's card: a Jarvis-style caption of the answer, condensed to the Lens v2
/// hero + up to 3 detail lines. NOTHING IS INVENTED: every word on the card is a word of the reply, in
/// the reply's order; the condensing only drops filler (a leading "Sure," / "Okay."), a closing offer
/// ("Want me to…?") and whatever does not fit, and marks a cut with "…".
/// Owner: Patch M1 lens content. Pure (Foundation only; compiled into AsterPocketTests).
enum SpokenAnswerCard {
    /// Below this many words a reply is not worth a card ("Okay.", "Got it.").
    static let minWords = 3
    /// Lens v2 hero: two body lines at the conservative width.
    static let heroLimit = 48
    /// One detail row: two medium lines at the conservative width.
    static let detailLimit = 52
    static let maxDetails = 3

    /// Leading discourse markers removed from the first sentence ("Sure, it's …" -> "It's …").
    static let leadingMarkers = ["sure thing", "sure", "okay", "ok", "alright", "all right", "right", "so", "well",
                                 "yes", "yeah", "yep", "got it", "of course", "certainly", "absolutely", "good question",
                                 "great question", "here you go", "here's what i found", "let me see", "hmm"]
    /// A closing offer is not part of the answer ("Want me to book it?", "Anything else?").
    static let offerStarts = ["want me to", "would you like", "do you want", "shall i", "should i", "let me know",
                              "anything else", "need anything else", "if you want", "if you'd like", "just say",
                              "just ask", "happy to help", "hope that helps"]

    /// The card for `reply`, or nil when it is too short (or nothing is left after the filler).
    static func build(reply: String) -> LensContent? {
        let text = LensText.clean(reply).trimmingCharacters(in: .whitespacesAndNewlines)
        guard CardFallback.wordCount(text) >= minWords else { return nil }
        var sentences = split(text)
        // Filler: a leading marker on the first sentence, or a first sentence that is only a marker.
        while let first = sentences.first {
            let stripped = stripMarker(first)
            if stripped.isEmpty { sentences.removeFirst(); continue }
            sentences[0] = stripped
            break
        }
        // A closing offer goes (only when something else is left: a reply that IS a question stays).
        while sentences.count > 1, let last = sentences.last, isOffer(last) { sentences.removeLast() }
        guard let firstSentence = sentences.first, CardFallback.wordCount(sentences.joined(separator: " ")) >= 2 else {
            return nil
        }
        var rest = Array(sentences.dropFirst())
        // Hero: the first sentence when it fits; else its first clause; else its first words. What does not
        // fit in the hero becomes the first detail line (never dropped silently).
        let heroSource = trimEnd(firstSentence)
        var hero: String
        if LensText.visibleLength(heroSource) <= heroLimit {
            hero = heroSource
        } else if let (clause, remainder) = firstClause(heroSource), LensText.visibleLength(clause) <= heroLimit,
                  CardFallback.wordCount(clause) >= 2 {
            hero = clause
            rest.insert(remainder, at: 0)
        } else {
            let cut = LensText.cutAtWord(heroSource, limit: heroLimit - 1)
            hero = cut.text.hasSuffix(LensText.ellipsis) ? String(cut.text.dropLast()) : cut.text
            hero = hero.trimmingCharacters(in: .whitespaces)
            let used = hero.split(separator: " ").count
            let remainder = heroSource.split(separator: " ").dropFirst(used).joined(separator: " ")
            if !remainder.isEmpty { hero += LensText.ellipsis; rest.insert(LensText.ellipsis + remainder, at: 0) }
        }
        guard !hero.isEmpty else { return nil }
        hero = capitalisedFirst(hero)
        var lines: [String] = []
        for (i, s) in rest.enumerated() where lines.count < maxDetails {
            let sentence = trimEnd(s)
            guard !sentence.isEmpty, sentence != LensText.ellipsis else { continue }
            let cut = LensText.cutAtWord(sentence, limit: detailLimit)
            var line = cut.text
            if !cut.didCut, lines.count == maxDetails - 1, i < rest.count - 1 {
                // The last row and more sentences follow: mark that the reply goes on.
                if LensText.visibleLength(line) + 1 <= detailLimit { line += LensText.ellipsis }
            }
            lines.append(line)
        }
        return .answer(hero: hero, lines: lines, provenance: nil)
    }

    /// Sentences: split after ". ", "! ", "? " (a decimal point "3.95" or "a.m." mid-word never splits).
    static func split(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        let chars = Array(text)
        for (i, ch) in chars.enumerated() {
            current.append(ch)
            guard ".!?".contains(ch) else { continue }
            let next = i + 1 < chars.count ? chars[i + 1] : nil
            if next == nil || next!.isWhitespace {
                let s = current.trimmingCharacters(in: .whitespaces)
                if !s.isEmpty { out.append(s) }
                current = ""
            }
        }
        let tail = current.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { out.append(tail) }
        return out
    }

    /// The sentence without a leading discourse marker; "" when the sentence was only the marker.
    static func stripMarker(_ sentence: String) -> String {
        var s = sentence.trimmingCharacters(in: .whitespaces)
        var changed = true
        while changed {
            changed = false
            let lower = s.lowercased()
            guard lower.count == s.count else { break }
            for m in leadingMarkers where lower.hasPrefix(m) {
                let after = lower.index(lower.startIndex, offsetBy: m.count)
                // Only a marker set off by punctuation: "So far…" / "Right now…" keep their first word.
                guard after == lower.endIndex || ",.!—–:".contains(lower[after]) else { continue }
                var rest = String(s[s.index(s.startIndex, offsetBy: m.count)...])
                while let f = rest.first, ",.!—–-: ".contains(f) { rest.removeFirst() }
                s = rest.trimmingCharacters(in: .whitespaces)
                changed = true
                break
            }
        }
        return s
    }

    static func isOffer(_ sentence: String) -> Bool {
        let lower = sentence.lowercased().trimmingCharacters(in: .whitespaces)
        return offerStarts.contains { lower.hasPrefix($0) }
    }

    /// The first clause (before ", " / "; " / " — " / ": ") and the rest, or nil when there is none.
    static func firstClause(_ s: String) -> (String, String)? {
        let separators = [", ", "; ", " — ", " – ", ": "]
        var best: Range<String.Index>?
        for sep in separators {
            if let r = s.range(of: sep), best.map({ r.lowerBound < $0.lowerBound }) ?? true { best = r }
        }
        guard let r = best else { return nil }
        let clause = String(s[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
        let rest = String(s[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !clause.isEmpty, !rest.isEmpty else { return nil }
        return (clause, rest)
    }

    /// A trailing full stop goes (a "?" / "!" stays: it is part of what was said).
    static func trimEnd(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        while t.hasSuffix(".") && !t.hasSuffix("..") { t.removeLast() }
        return t.trimmingCharacters(in: .whitespaces)
    }

    static func capitalisedFirst(_ s: String) -> String {
        guard let f = s.first else { return s }
        return f.uppercased() + s.dropFirst()
    }

    // MARK: When (the caller's facts; pure so the no-flicker rules are tested)

    struct Gate: Equatable, Sendable {
        /// `CardFallback.decide` found no card of its own (its reason).
        var fallbackReason: String
        /// The response called a tool other than show_card / wait_for_user (its result brings the card).
        var responseHadTool: Bool
        /// A card went up since the wearer's turn began (a model, quick, picture or earlier spoken card).
        var cardSentThisTurn: Bool
        /// A task banner (quick search, research) is running: its result card is coming.
        var workRunning: Bool
        /// A spoken card was already sent for this wearer turn.
        var spokenCardSentThisTurn: Bool
    }

    /// The fallback reasons after which the reply's own words may go up (not: a model / app card, not
    /// addressed, lens unavailable).
    static let captionableReasons: Set<String> = ["too_long", "no_number", "ambiguous", "question", "hedged",
                                                  "negated", "no_label", "unsure", "research_fallback"]

    /// nil = send the spoken card; else the reason it is skipped (logged as a code).
    static func skipReason(_ g: Gate) -> String? {
        guard captionableReasons.contains(g.fallbackReason) else { return g.fallbackReason }
        if g.responseHadTool { return "tool_pending" }
        if g.workRunning { return "work_running" }
        if g.spokenCardSentThisTurn { return "once_per_turn" }
        if g.cardSentThisTurn { return "turn_card" }
        return nil
    }
}
