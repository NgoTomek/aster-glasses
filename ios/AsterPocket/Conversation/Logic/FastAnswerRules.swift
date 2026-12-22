// Wave 2 fast answers FA0-1, FA1-1 and FA1-2 (docs/wave2/fast-answers-design.md §5.1, §5.2, critique A2, A3, A6, A7, C
// and leave-now B).
// Owner: fast-answers.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). The word lists of the lookup detector live in
// FastAnswerRules.json next to this file: the app and the hostless test bundle each carry a copy (xcodegen copies the
// .json as a resource), and tools/fastbench/spec_replay.py reads the same file by path, so both ports use one set of
// lists. The file's "_doc" block states the algorithm both follow.
// - `load(bundle:)` uses `Bundle(for:)` on a token class in this file, so the hostless test bundle finds its own copy.
//   A missing or malformed file gives nil, which turns the feature off (the caller logs it). It never crashes.
// - FA0-1 decodes what FA-0 needs: the §5.1 cue groups (travel without "how long to get" and "how far", per
//   leave-now B) and A7's three freshness classes. FA1-1 decodes the detector's lists, limits and patterns
//   (FastAnswerIntent); FA1-2 decodes the strict match's synonyms, aliases, neutral words and dates (SpeculativeMatch).
// Nothing here logs text. Nothing here is hardware-verified.

import Foundation

/// `Bundle(for:)` anchor: the app's bundle in the app, the test bundle in the hostless tests.
final class FastAnswerRulesBundleToken {}

struct FastAnswerRules: Decodable, Equatable, Sendable {
    /// §5.1's cue groups, in the file's order (the Python port matches in that order). Logged as codes.
    enum CueGroup: String, CaseIterable, Sendable {
        case price, hours, sport, news, events, travel, markets, nearby
        case weatherOther = "weather_other"
    }

    /// Critique A7's freshness class of a query. Logged as a code (fast_turn.freshness).
    enum Freshness: String, CaseIterable, Sendable {
        /// "running", "status", "service on": the fast arm is not launched for these in v1.
        case lineStatus = "line_status"
        /// Scores, results, news, delays, strikes: a date filter and the 48 h guard.
        case newsLive = "news_live"
        /// Today, tonight, now, open, close: no date filter; the answer writer reads the local time.
        case dayRelative = "day_relative"
        case other

        /// The first class with a phrase in the query wins, in this order; else `.other`.
        static let precedence: [Freshness] = [.lineStatus, .newsLive, .dayRelative]
    }

    /// One cue phrase, split into words, with its group (in the file's group order, then the file's phrase order).
    struct CuePhrase: Equatable, Sendable {
        let group: CueGroup
        let words: [String]
    }

    /// FA1-2: a phrase the match replaces by one token ("how much" → "price"), split into words.
    struct PhraseSynonym: Equatable, Sendable {
        let words: [String]
        let token: String
    }

    /// FA1-2: one alias group ("pret" = "pret a manger"): when one form is in a text, all of the group's words are
    /// explained by it.
    struct AliasGroup: Equatable, Sendable {
        let forms: [String]
        let words: Set<String>
    }

    /// The file's "limits" block. Every value is unmeasured [M].
    struct Limits: Decodable, Equatable, Sendable {
        /// Fewer words than this after step 1: `short`.
        let minWords: Int
        /// The query is capped at this many characters, on a word boundary.
        let queryMaxChars: Int
        /// A2: a longer query keeps only its content words, in order, at most `keywordMaxWords`.
        let keywordOverChars: Int
        let keywordMaxWords: Int
        /// A2: still longer after the keyword cut: `long`.
        let skipOverChars: Int
        /// At most this many content words with an anaphora word: `anaphora`.
        let anaphoraMaxContent: Int
        /// Content words for `high` (with a question form) and for `medium` (without one).
        let highMinContent: Int
        let mediumMinContent: Int
        /// A6: digits in a row that are private; a card number's digit count; a phone number's (with + or 0).
        let digitRunPrivate: Int
        let cardMinDigits: Int
        let cardMaxDigits: Int
        let phoneMinDigits: Int
        /// FA1-2: the share of his content words the model's query must cover, and for a compound line (§5.2).
        let reverseMin: Double
        let reverseMinCompound: Double
        /// FA1-2: one edit apart relates two words of at least this many letters.
        let fuzzyMinChars: Int
        /// FA1-2: "ing", "ed", "es" or "s" comes off a word of at least `stemMinChars`, leaving `stemMinRoot`.
        let stemMinChars: Int
        let stemMinRoot: Int

        private enum CodingKeys: String, CodingKey {
            case minWords = "min_words"
            case queryMaxChars = "query_max_chars"
            case keywordOverChars = "keyword_over_chars"
            case keywordMaxWords = "keyword_max_words"
            case skipOverChars = "skip_over_chars"
            case anaphoraMaxContent = "anaphora_max_content"
            case highMinContent = "high_min_content"
            case mediumMinContent = "medium_min_content"
            case digitRunPrivate = "digit_run_private"
            case cardMinDigits = "card_min_digits"
            case cardMaxDigits = "card_max_digits"
            case phoneMinDigits = "phone_min_digits"
            case reverseMin = "reverse_min"
            case reverseMinCompound = "reverse_min_compound"
            case fuzzyMinChars = "fuzzy_min_chars"
            case stemMinChars = "stem_min_chars"
            case stemMinRoot = "stem_min_root"
        }

        /// Every limit is positive, the card range is the right way up and the coverage shares are shares.
        var sane: Bool {
            [minWords, queryMaxChars, keywordOverChars, keywordMaxWords, skipOverChars, highMinContent,
             mediumMinContent, digitRunPrivate, cardMinDigits, cardMaxDigits, phoneMinDigits, fuzzyMinChars,
             stemMinChars, stemMinRoot].allSatisfy { $0 > 0 }
                && anaphoraMaxContent >= 0 && cardMinDigits <= cardMaxDigits
                && (0...1).contains(reverseMin) && (0...1).contains(reverseMinCompound)
        }
    }

    /// A regular expression from the file. Both ports compile the same text (ICU here, Python `re` there), so the
    /// file uses unnamed groups only. Equal when the text is equal.
    struct Pattern: Equatable, Sendable {
        let source: String
        private let regex: NSRegularExpression

        init(_ source: String) throws {
            self.source = source
            regex = try NSRegularExpression(pattern: source)
        }

        static func == (lhs: Pattern, rhs: Pattern) -> Bool { lhs.source == rhs.source }

        func firstMatch(in text: String) -> PatternMatch? {
            regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)).flatMap { PatternMatch($0, in: text) }
        }

        /// Every match, left to right, never overlapping (Python's `finditer`).
        func matches(in text: String) -> [PatternMatch] {
            regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { PatternMatch($0, in: text) }
        }
    }

    /// One match of a `Pattern`: the matched range and its groups (group 0 is the whole match).
    struct PatternMatch: Equatable, Sendable {
        let range: Range<String.Index>
        private let groups: [String?]

        fileprivate init?(_ result: NSTextCheckingResult, in text: String) {
            guard let range = Range(result.range, in: text) else { return nil }
            self.range = range
            groups = (0..<result.numberOfRanges).map { i in Range(result.range(at: i), in: text).map { String(text[$0]) } }
        }

        /// The text of group `index`, or nil when it did not take part in the match.
        func group(_ index: Int) -> String? { groups.indices.contains(index) ? groups[index] : nil }
    }

    /// The file's "patterns" block: the detector's (FA1-1) and the match's (FA1-2).
    struct Patterns: Equatable, Sendable {
        /// A6, on the raw transcript.
        let email: Pattern
        /// A6, on the normal form ("john at example dot com").
        let spokenEmail: Pattern
        /// A6: a run of digits across single spaces or dashes, with an optional leading "+".
        let digitRun: Pattern
        /// Critique C, on the raw transcript: "hey Sam", "Sam, …", "Sarah's".
        let greetingName: Pattern
        let leadingName: Pattern
        let possessive: Pattern
        /// FA1-2, on one token: a year (19xx, 20xx), and a day number (1-31, with or without "st", "nd", "rd", "th").
        let year: Pattern
        let dayNumber: Pattern
    }

    static let resourceName = "FastAnswerRules"
    static let supportedVersion = 1

    /// Phrases per cue group, each in the detector's normal form. Every group is present and non-empty.
    let cueGroups: [CueGroup: [String]]
    /// Phrases per freshness class (the `precedence` classes; `.other` has none). Every class is non-empty.
    let freshness: [Freshness: [String]]

    // MARK: FA1-1: the detector (FastAnswerIntent). Every phrase is in normal form and matches on whole words.

    let limits: Limits
    let patterns: Patterns
    /// A6: `digit_run_private` digits in a row, built from the limit.
    let privateDigitRun: Pattern
    /// Every cue phrase, split into words, in the file's group order.
    let cuePhrases: [CuePhrase]
    /// Wake words, fillers and acknowledgements stripped from the start; longest first.
    let leading: [String]
    /// Politeness and the name stripped from the end; longest first.
    let trailing: [String]
    /// Aster's name: dropped wherever it is after step 1.
    let nameTokens: Set<String>
    /// The name and the misheard names voicebench logged (strict mode, critique C).
    let nameVariants: Set<String>
    /// "never mind", "scratch that": `cancelled`.
    let cancelTails: [String]
    /// "can you check", "do you know": left out of the query, and they make a question form. Longest first.
    let requestPhrases: [String]
    /// A first word that makes a question form.
    let questionStarts: Set<String>
    /// Characters that are a price cue on the raw transcript ("£", erased by normalising; A6).
    let rawPriceCues: [String]
    /// "today", "tonight": not a cue alone (the match reads them as dates).
    let timeWords: [String]
    /// "how do I", "who was": `general` when no cue matches.
    let generalForms: [String]
    /// "go and", "book", "flights to": the cloud machine's errands, not a quick lookup.
    let errandPhrases: [String]
    let memoryPhrases: [String]
    let picturePhrases: [String]
    let lookPhrases: [String]
    let recordPhrases: [String]
    /// "hey siri", "alexa": another assistant's request (`side_talk`).
    let assistantWakeWords: [String]
    /// "hey", "hi": a greeting before a person's name.
    let greetingWords: Set<String>
    /// First names and family words: a person, for the side-talk shapes.
    let personNames: Set<String>
    /// "sainsbury", "mcdonald": a brand's possessive, never a person.
    let possessiveBrands: Set<String>
    /// "st", "saint": "St John's Wood" is a place, not John's.
    let placePrefixes: Set<String>
    /// "my", "our": `personal` (A3).
    let personalWords: Set<String>
    /// "it", "that", "there": `anaphora` with few content words.
    let anaphoraWords: Set<String>
    /// "is", "are": "is there a …" is existential, not anaphora.
    let existentialBe: Set<String>
    /// "and", "also": two cue groups joined by one of these make a line `compound`.
    let compoundJoiners: [String]
    /// "password", "pin", "code is": private (A6).
    let privateKeywords: [String]
    /// Words that carry no content.
    let stopwords: Set<String>

    // MARK: FA1-2: the strict match (SpeculativeMatch). Every phrase is in normal form.

    /// Phrases replaced by one token in all three texts, most words first.
    let phraseSynonyms: [PhraseSynonym]
    /// Groups of words that mean the same for the match ("closing" and "hours"), by group name.
    let synonymGroups: [String: [String]]
    /// Each word's groups (a word can sit in several: "hours" closes and opens).
    let synonymIndex: [String: Set<String>]
    let aliasGroups: [AliasGroup]
    /// Words the model's query may add without his saying them ("today", "latest", "near", "me").
    let neutral: Set<String>
    /// "tomorrow", "last night", a weekday: with one of these, month names and day numbers are neutral.
    let relativeDays: [String]
    let months: Set<String>
    /// The country words neutral for a country the spec request sent ("GB": "uk", "england"…), by ISO code.
    let countryWords: [String: [String]]
    /// `time_words` then `relative_days`, as words: his words inside them are dates, not content (reverse coverage).
    let datePhrases: [[String]]

    // MARK: Loading

    /// The bundled rules, or nil when the file is missing or malformed (the feature then stays off).
    static func load(bundle: Bundle = Bundle(for: FastAnswerRulesBundleToken.self)) -> FastAnswerRules? {
        guard let url = bundle.url(forResource: resourceName, withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return decode(data)
    }

    /// nil for anything that is not a version-1 rules file with the shape below.
    static func decode(_ data: Data) -> FastAnswerRules? {
        try? JSONDecoder().decode(FastAnswerRules.self, from: data)
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case cueGroups = "cue_groups"
        case freshness
        case limits, patterns, leading, trailing, name
        case nameVariants = "name_variants"
        case cancelTails = "cancel_tails"
        case requestPhrases = "request_phrases"
        case questionStarts = "question_starts"
        case rawPriceCues = "raw_price_cues"
        case timeWords = "time_words"
        case generalForms = "general_forms"
        case errandPhrases = "errand_phrases"
        case memoryPhrases = "memory_phrases"
        case picturePhrases = "picture_phrases"
        case lookPhrases = "look_phrases"
        case recordPhrases = "record_phrases"
        case assistantWakeWords = "assistant_wake_words"
        case greetingWords = "greeting_words"
        case personNames = "person_names"
        case possessiveBrands = "possessive_brands"
        case placePrefixes = "place_prefixes"
        case personalWords = "personal_words"
        case anaphoraWords = "anaphora_words"
        case existentialBe = "existential_be"
        case compoundJoiners = "compound_joiners"
        case privateKeywords = "private_keywords"
        case stopwords
        case phraseSynonyms = "phrase_synonyms"
        case synonymGroups = "synonym_groups"
        case aliases, neutral
        case relativeDays = "relative_days"
        case months
        case countryWords = "country_words"
    }

    private enum FreshnessKeys: String, CodingKey {
        case order
        case lineStatus = "line_status"
        case newsLive = "news_live"
        case dayRelative = "day_relative"
    }

    private enum PatternKeys: String, CodingKey {
        case email
        case spokenEmail = "spoken_email"
        case digitRun = "digit_run"
        case greetingName = "greeting_name"
        case leadingName = "leading_name"
        case possessive, year
        case dayNumber = "day_number"
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: CodingKeys.self)
        guard try root.decode(Int.self, forKey: .version) == Self.supportedVersion else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: root, debugDescription: "unsupported version")
        }
        let groups = try root.decode([String: [String]].self, forKey: .cueGroups)
        var cueGroups: [CueGroup: [String]] = [:]
        for (name, phrases) in groups {
            guard let group = CueGroup(rawValue: name), Self.wellFormed(phrases) else {
                throw DecodingError.dataCorruptedError(forKey: .cueGroups, in: root, debugDescription: "bad group")
            }
            cueGroups[group] = phrases
        }
        guard cueGroups.count == CueGroup.allCases.count else {
            throw DecodingError.dataCorruptedError(forKey: .cueGroups, in: root, debugDescription: "missing group")
        }
        let block = try root.nestedContainer(keyedBy: FreshnessKeys.self, forKey: .freshness)
        guard try block.decode([String].self, forKey: .order) == Freshness.precedence.map(\.rawValue) else {
            throw DecodingError.dataCorruptedError(forKey: .order, in: block, debugDescription: "unexpected order")
        }
        var freshness: [Freshness: [String]] = [:]
        for (cls, key) in [(Freshness.lineStatus, FreshnessKeys.lineStatus), (.newsLive, .newsLive),
                           (.dayRelative, .dayRelative)] {
            let phrases = try block.decode([String].self, forKey: key)
            guard Self.wellFormed(phrases) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: block, debugDescription: "bad class")
            }
            freshness[cls] = phrases
        }
        self.cueGroups = cueGroups
        self.freshness = freshness

        // FA1-1: the detector.
        let limits = try root.decode(Limits.self, forKey: .limits)
        guard limits.sane else {
            throw DecodingError.dataCorruptedError(forKey: .limits, in: root, debugDescription: "bad limits")
        }
        self.limits = limits
        let p = try root.nestedContainer(keyedBy: PatternKeys.self, forKey: .patterns)
        func pattern(_ key: PatternKeys) throws -> Pattern {
            guard let compiled = try? Pattern(try p.decode(String.self, forKey: key)) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: p, debugDescription: "bad pattern")
            }
            return compiled
        }
        patterns = Patterns(email: try pattern(.email), spokenEmail: try pattern(.spokenEmail),
                            digitRun: try pattern(.digitRun), greetingName: try pattern(.greetingName),
                            leadingName: try pattern(.leadingName), possessive: try pattern(.possessive),
                            year: try pattern(.year), dayNumber: try pattern(.dayNumber))
        privateDigitRun = try Pattern("\\d{\(limits.digitRunPrivate),}")
        cuePhrases = CueGroup.allCases.flatMap { group in
            cueGroups[group, default: []].map { CuePhrase(group: group, words: Self.words($0)) }
        }
        func list(_ key: CodingKeys) throws -> [String] {
            let phrases = try root.decode([String].self, forKey: key)
            guard Self.wellFormed(phrases) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: root, debugDescription: "bad list")
            }
            return phrases
        }
        leading = Self.longestFirst(try list(.leading))
        trailing = Self.longestFirst(try list(.trailing))
        nameTokens = Set(try list(.name))
        nameVariants = Set(try list(.nameVariants))
        cancelTails = try list(.cancelTails)
        requestPhrases = Self.longestFirst(try list(.requestPhrases))
        questionStarts = Set(try list(.questionStarts))
        rawPriceCues = try list(.rawPriceCues)
        timeWords = try list(.timeWords)
        generalForms = try list(.generalForms)
        errandPhrases = try list(.errandPhrases)
        memoryPhrases = try list(.memoryPhrases)
        picturePhrases = try list(.picturePhrases)
        lookPhrases = try list(.lookPhrases)
        recordPhrases = try list(.recordPhrases)
        assistantWakeWords = try list(.assistantWakeWords)
        greetingWords = Set(try list(.greetingWords))
        personNames = Set(try list(.personNames))
        possessiveBrands = Set(try list(.possessiveBrands))
        placePrefixes = Set(try list(.placePrefixes))
        personalWords = Set(try list(.personalWords))
        anaphoraWords = Set(try list(.anaphoraWords))
        existentialBe = Set(try list(.existentialBe))
        compoundJoiners = try list(.compoundJoiners)
        privateKeywords = try list(.privateKeywords)
        stopwords = Set(try list(.stopwords))

        // FA1-2: the strict match.
        let synonyms = try root.decode([String: String].self, forKey: .phraseSynonyms)
        guard !synonyms.isEmpty, Self.wellFormed(Array(synonyms.keys)), Self.wellFormed(Array(synonyms.values)) else {
            throw DecodingError.dataCorruptedError(forKey: .phraseSynonyms, in: root, debugDescription: "bad synonyms")
        }
        phraseSynonyms = synonyms.sorted { lhs, rhs in
            let (l, r) = (Self.words(lhs.key).count, Self.words(rhs.key).count)
            return l != r ? l > r : lhs.key < rhs.key
        }.map { PhraseSynonym(words: Self.words($0.key), token: $0.value) }
        let groupsByName = try root.decode([String: [String]].self, forKey: .synonymGroups)
        guard !groupsByName.isEmpty, groupsByName.values.allSatisfy(Self.wellFormed) else {
            throw DecodingError.dataCorruptedError(forKey: .synonymGroups, in: root, debugDescription: "bad groups")
        }
        synonymGroups = groupsByName
        var index: [String: Set<String>] = [:]
        for (name, words) in groupsByName { for word in words { index[word, default: []].insert(name) } }
        synonymIndex = index
        let aliases = try root.decode([[String]].self, forKey: .aliases)
        guard !aliases.isEmpty, aliases.allSatisfy(Self.wellFormed) else {
            throw DecodingError.dataCorruptedError(forKey: .aliases, in: root, debugDescription: "bad aliases")
        }
        aliasGroups = aliases.map { forms in AliasGroup(forms: forms, words: Set(forms.flatMap(Self.words))) }
        neutral = Set(try list(.neutral))
        relativeDays = try list(.relativeDays)
        months = Set(try list(.months))
        let countries = try root.decode([String: [String]].self, forKey: .countryWords)
        guard countries.values.allSatisfy(Self.wellFormed) else {
            throw DecodingError.dataCorruptedError(forKey: .countryWords, in: root, debugDescription: "bad countries")
        }
        countryWords = countries
        datePhrases = (timeWords + relativeDays).map(Self.words)
    }

    private static func wellFormed(_ phrases: [String]) -> Bool {
        !phrases.isEmpty && phrases.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// Longest first, ties in text order: the order both ports strip leading and trailing phrases in.
    private static func longestFirst(_ phrases: [String]) -> [String] {
        Array(Set(phrases)).sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
    }

    // MARK: Text

    /// The detector's normal form (the rules file's "_doc"): `VoiceCommandParser.normalise` (lowercase, curly
    /// apostrophes straightened, everything but letters, marks, digits and apostrophes made a space, single spaces),
    /// then diacritics folded, so "Prêt" reads "pret". No Unicode case folding on top: spec_replay.normalise only
    /// lowercases, so both ports keep "straße" and ligatures as they are.
    static func normalForm(_ text: String) -> String {
        VoiceCommandParser.normalise(text)
            .folding(options: [.diacriticInsensitive], locale: nil)
            .split(separator: " ").joined(separator: " ")
    }

    /// The words of a normal-form text.
    static func words(_ text: String) -> [String] { text.split(separator: " ").map(String.init) }

    /// Whole-word match of a normal-form phrase inside normal-form text.
    static func contains(_ phrase: String, inNormalised text: String) -> Bool {
        !phrase.isEmpty && " \(text) ".contains(" \(phrase) ")
    }

    /// The normal-form text starts with the whole phrase.
    static func starts(_ text: String, with phrase: String) -> Bool {
        !phrase.isEmpty && (text == phrase || text.hasPrefix(phrase + " "))
    }

    /// The normal-form text ends with the whole phrase.
    static func ends(_ text: String, with phrase: String) -> Bool {
        !phrase.isEmpty && (text == phrase || text.hasSuffix(" " + phrase))
    }

    /// The word positions where `phrase` (as words) starts inside `words`.
    static func positions(of phrase: [String], in words: [String]) -> [Int] {
        guard !phrase.isEmpty, words.count >= phrase.count else { return [] }
        return (0...(words.count - phrase.count)).filter { words[$0..<($0 + phrase.count)].elementsEqual(phrase) }
    }

    /// Critique A7's class of a query (the model's or a spec's): line status, then news, then the day, else other.
    func freshnessClass(of query: String) -> Freshness {
        let text = Self.normalForm(query)
        guard !text.isEmpty else { return .other }
        for cls in Freshness.precedence where freshness[cls, default: []].contains(where: {
            Self.contains($0, inNormalised: text)
        }) {
            return cls
        }
        return .other
    }
}
