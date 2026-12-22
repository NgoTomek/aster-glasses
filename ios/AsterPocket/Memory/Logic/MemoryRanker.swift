// Keyword v2 ranker internals (MEMORY_SPEC §6.2): a line-for-line port of
// docs/memory/prototype/retrieval.py (`tokens`, `_stem`, SYNONYMS, TOPICS, `Index.bm25`,
// `Index.boosts`, `Index.rank_keyword`, `time_window`, `is_time_list_query`).
// MG8: `MemoryCoreRankerTests` checks the Swift top 3 against the Python numbers.
//
// The synonym and topic tables are the prototype author's vocabulary, frozen before the first
// scored run and NOT blind-tested (prototype/RESULTS.md §5). Extend them only from misses in the
// real 100-question set (measurement M4). Build B (O): optional bge-small hybrid via `vectors`
// (MemoryEmbedding.swift); without vectors this is keyword v2 exactly.
// Pure (Foundation only). No network, no logging of text.

import Foundation

enum MemoryText {
    // MARK: Tokens (retrieval.py `tokens`, `_stem`, STOP)

    static let stopWords: Set<String> = Set("""
    a an the and or of to in on at for from with by is are was were be been am i im i'm me my mine you your
    we us our it its this that these those what whats what's which who whos who's whom where wheres where's when
    whens when's how hows why do does did done can could should would will shall may might must have has had
    get got there here any some about yet now please tell remind remember note notes saved save thing things
    again just really also still find called
    """.split(whereSeparator: { $0.isWhitespace }).map(String.init))

    private static let tokenRegex = try! NSRegularExpression(pattern: #"[a-z0-9]+(?:[.\-][a-z0-9]+)*"#)
    private static let wordRegex = try! NSRegularExpression(pattern: "[a-zé]+")

    static func stem(_ token: String) -> String {
        if token.count <= 3 || token.allSatisfy({ $0.isASCII && $0.isNumber }) { return token }
        for suffix in ["ings", "ing", "ed", "es", "s"] {
            if token.hasSuffix(suffix), token.count - suffix.count >= 3, !token.hasSuffix("ss") {
                return String(token.dropLast(suffix.count))
            }
        }
        return token
    }

    static func tokens(_ text: String, keepStop: Bool = false) -> [String] {
        let lowered = text.lowercased()
            .replacingOccurrences(of: "'s", with: "")
            .replacingOccurrences(of: "\u{2019}s", with: "")
            .replacingOccurrences(of: "£", with: " ")
        return matches(tokenRegex, in: lowered).compactMap { raw in
            if !keepStop, stopWords.contains(raw) { return nil }
            return stem(raw)
        }
    }

    static func matches(_ regex: NSRegularExpression, in text: String) -> [String] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    // MARK: Tables (retrieval.py SYNONYMS, TOPICS)

    static let synonymGroups: [[String]] = [
        ["car", "park", "parked", "parking", "drive"],
        ["flat", "apartment", "live", "lives", "address", "house", "home"],
        ["code", "pin", "combination", "password", "passcode"],
        ["doctor", "gp"],
        ["reg", "registration", "plate", "numberplate"],
        ["wifi", "wi-fi", "internet", "network"],
        ["birthday", "born"],
        ["glasses", "lenses", "specs"],
        ["manager", "boss"],
        ["partner", "wife", "husband", "girlfriend", "boyfriend"],
        ["meeting", "appointment", "meet"],
        ["bike", "bicycle", "cycle"],
        ["chemist", "pharmacy"],
        ["bin", "bins", "rubbish", "recycling"],
        ["medicine", "medication", "antibiotic", "antibiotics", "pill", "tablets"],
        ["number", "phone", "mobile"],
    ]

    /// Stem -> the other stems of its group(s).
    static let synonymIndex: [String: Set<String>] = {
        var index: [String: Set<String>] = [:]
        for group in synonymGroups {
            let stems = Set(group.map(stem))
            for word in stems { index[word, default: []].formUnion(stems.subtracting([word])) }
        }
        return index
    }()

    struct Topic {
        let name: String
        /// Substrings of a preference's text that put it in this topic.
        let markers: [String]
        /// Words in a question that make the topic relevant.
        let triggers: Set<String>
    }

    static let topics: [Topic] = [
        Topic(name: "diet", markers: ["vegetarian", "vegan", "spicy", "food", "allergic"],
              triggers: ["lunch", "dinner", "breakfast", "eat", "food", "restaurant", "menu", "cafe", "café", "meal", "takeaway", "cook"]),
        Topic(name: "seats", markers: ["aisle", "seat"], triggers: ["train", "plane", "flight", "seat", "book", "ticket"]),
        Topic(name: "access", markers: ["step-free", "knee"], triggers: ["route", "directions", "stairs", "station", "walk", "way"]),
        Topic(name: "coffee", markers: ["coffee", "flat white"], triggers: ["coffee", "cafe", "café", "latte", "order"]),
    ]

    private static let topicTriggerStems: [String: Set<String>] = Dictionary(uniqueKeysWithValues: topics.map { topic in
        (topic.name, topic.triggers.union(topic.triggers.map(stem)))
    })

    /// Topics a preference's text belongs to (retrieval.py `topic_of`).
    static func topicsOf(_ text: String, kind: MemoryKind) -> Set<String> {
        guard kind == .preference else { return [] }
        let low = text.lowercased()
        return Set(topics.filter { $0.markers.contains(where: { low.contains($0) }) }.map(\.name))
    }

    /// Topics a question triggers (retrieval.py `topics_for`).
    static func topicsFor(query: String) -> Set<String> {
        let raw = Set(matches(wordRegex, in: query.lowercased()))
        let queryTerms = raw.union(raw.map(stem))
        return Set(topics.filter { !(topicTriggerStems[$0.name] ?? []).isDisjoint(with: queryTerms) }.map(\.name))
    }

    /// Query term weights: 1.0 for a query token, 0.6 for a synonym (retrieval.py `query_weights`).
    static func queryWeights(_ query: String, synonyms: Bool = true) -> [String: Double] {
        var weights: [String: Double] = [:]
        for token in tokens(query) {
            weights[token] = max(weights[token] ?? 0, 1.0)
            if synonyms {
                for other in synonymIndex[token] ?? [] { weights[other] = max(weights[other] ?? 0, 0.6) }
            }
        }
        return weights
    }

    // MARK: Time (retrieval.py `time_window`, `is_time_list_query`)

    private static let listRegex = try! NSRegularExpression(
        pattern: #"\bwhat (did|have) i (save|saved|note|noted|ask you to remember)\b"#)

    static func isTimeListQuery(_ query: String) -> Bool {
        let low = query.lowercased()
        return listRegex.firstMatch(in: low, range: NSRange(location: 0, length: (low as NSString).length)) != nil
    }

    /// Python weekday (Monday 0 ... Sunday 6) of `date` in `calendar`.
    static func pythonWeekday(_ date: Date, calendar: Calendar) -> Int {
        (calendar.component(.weekday, from: date) + 5) % 7
    }

    static func timeWindow(_ query: String, now: Date, calendar: Calendar) -> DateInterval? {
        let q = query.lowercased()
        let day0 = calendar.startOfDay(for: now)
        func days(_ n: Int, from date: Date) -> Date { calendar.date(byAdding: .day, value: n, to: date) ?? date }
        func hour(_ h: Int) -> Date { calendar.date(bySettingHour: h, minute: 0, second: 0, of: day0) ?? day0 }
        func interval(_ start: Date, _ end: Date) -> DateInterval? { end > start ? DateInterval(start: start, end: end) : nil }
        if q.contains("yesterday") { return interval(days(-1, from: day0), day0) }
        if q.contains("this morning") { return interval(day0, hour(12)) }
        if q.contains("this afternoon") { return interval(hour(12), hour(18)) }
        if q.contains("today") { return interval(day0, now) }
        let weekday = pythonWeekday(now, calendar: calendar)
        if q.contains("last weekend") {
            let back = (weekday - 5 + 7) % 7
            let saturday = days(-(back == 0 ? 7 : back), from: day0)
            return interval(saturday, days(2, from: saturday))
        }
        if q.contains("last week") {
            return interval(days(-(7 + weekday), from: day0), days(-weekday, from: day0))
        }
        return nil
    }

    // MARK: People (retrieval.py `people_in`)

    private static let nonAlnum = try! NSRegularExpression(pattern: "[^a-z0-9 ]")

    /// The query padded and cleaned the way `people_in` does: " sam birthday ".
    static func paddedPeopleQuery(_ query: String) -> String {
        let low = query.lowercased().replacingOccurrences(of: "'s", with: "").replacingOccurrences(of: "\u{2019}s", with: "")
        let cleaned = nonAlnum.stringByReplacingMatches(in: low, range: NSRange(location: 0, length: (low as NSString).length),
                                                        withTemplate: " ")
        return " " + cleaned + " "
    }

    /// Aliases used for matching and document expansion: the wearer's aliases, plus the name.
    static func aliases(of person: MemoryPerson) -> [String] {
        var out: [String] = []
        for alias in person.aliases + [person.name] {
            let a = alias.lowercased().trimmingCharacters(in: .whitespaces)
            if !a.isEmpty, !out.contains(a) { out.append(a) }
        }
        return out
    }
}

// MARK: - The index (retrieval.py `Index`)

/// A built keyword index over live records. Built per query (2,000 items in ~15 ms in Python;
/// on the phone unmeasured, M6 [HW]). The vault may cache it between writes.
struct MemoryKeywordIndex {
    let items: [MemoryRecord]
    let personAliases: [UUID: [String]]
    private let docs: [[String]]
    private let tf: [[String: Int]]
    private let idf: [String: Double]
    private let avgdl: Double
    private let topicOf: [Set<String>]

    init(records: [MemoryRecord], persons: [MemoryPerson]) {
        var aliasMap: [UUID: [String]] = [:]
        for person in persons { aliasMap[person.id] = MemoryText.aliases(of: person) }
        personAliases = aliasMap
        items = records
        let docs = records.map { record -> [String] in
            let extra = record.personId.flatMap { aliasMap[$0] }?.joined(separator: " ") ?? ""
            return MemoryText.tokens(record.text + " " + extra)
        }
        self.docs = docs
        let n = Double(docs.count)
        avgdl = Double(docs.reduce(0) { $0 + $1.count }) / max(1, n)
        var df: [String: Int] = [:]
        for doc in docs { for t in Set(doc) { df[t, default: 0] += 1 } }
        idf = df.mapValues { log(1 + (n - Double($0) + 0.5) / (Double($0) + 0.5)) }
        tf = docs.map { doc in doc.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 } }
        topicOf = records.map { MemoryText.topicsOf($0.text, kind: $0.kind) }
    }

    func bm25(_ weights: [String: Double], _ i: Int, k1: Double = 1.2, b: Double = 0.75) -> Double {
        let counts = tf[i]
        let dl = Double(docs[i].count)
        var score = 0.0
        for (term, w) in weights {
            guard let f = counts[term], f > 0 else { continue }
            let ff = Double(f)
            score += w * (idf[term] ?? 0) * ff * (k1 + 1) / (ff + k1 * (1 - b + b * dl / max(avgdl, 1e-9)))
        }
        return score
    }

    /// Person ids whose alias appears in the query, and which alias matched which persons.
    func people(in query: String, persons: [MemoryPerson]) -> (ids: Set<UUID>, aliasHits: [String: Set<UUID>]) {
        let padded = MemoryText.paddedPeopleQuery(query)
        var ids = Set<UUID>()
        var hits: [String: Set<UUID>] = [:]
        for person in persons {
            for alias in MemoryText.aliases(of: person) where padded.contains(" \(alias) ") {
                ids.insert(person.id)
                hits[alias, default: []].insert(person.id)
            }
        }
        return (ids, hits)
    }

    func boost(_ i: Int, query: String, asksWhere: Bool, people: Set<UUID>, window: DateInterval?,
               topicsOn: Set<String>, now: Date) -> Double {
        let item = items[i]
        var b = 0.0
        if !people.isEmpty, let pid = item.personId, people.contains(pid) { b += 0.15 }
        // A migrated note with no known date (`dateUnknown`) has an invented `createdAt`: it gets no
        // window boost and no recency term (review fix: no invented dates, §12).
        if !item.dateUnknown, let window, window.start <= item.createdAt, item.createdAt < window.end { b += 0.15 }
        if !topicOf[i].isDisjoint(with: topicsOn) { b += 0.15 }
        if !item.dateUnknown {
            let ageDays = max(0, now.timeIntervalSince(item.createdAt) / 86_400)
            b += 0.05 * exp(-ageDays / 60)
        }
        let whereAsked = asksWhere || (" " + query.lowercased() + " ").contains(" where ")
        if whereAsked, item.kind == .place { b += 0.05 }
        return b
    }

    /// `rank_keyword` without the time-list branch: (index, score) best first, stable on ties.
    /// With `vectors` (Build B, O): `rank_hybrid`, 0.55 * keyword + 0.35 * cosine + boost
    /// (`MemoryHybrid.score`); a note with no keyword match and no boost joins only at
    /// `MemoryHybrid.cosineAloneFloor`. A note without a vector keeps its keyword score.
    func scored(query: String, asksWhere: Bool, people: Set<UUID>, window: DateInterval?, now: Date,
                vectors: MemoryRankVectors? = nil) -> [(Int, Double)] {
        let weights = MemoryText.queryWeights(query)
        let topicsOn = MemoryText.topicsFor(query: query)
        var out: [(Int, Double)] = []
        for i in items.indices {
            let kw = bm25(weights, i)
            let kwn = kw / (kw + 4)
            let bo = boost(i, query: query, asksWhere: asksWhere, people: people, window: window, topicsOn: topicsOn, now: now)
            let keywordHit = kwn > 0 || bo >= 0.15
            if let vectors, let v = vectors.records[items[i].id] {
                let cos = MemoryHybrid.cosine(vectors.query, v)
                if keywordHit || cos >= MemoryHybrid.cosineAloneFloor {
                    out.append((i, MemoryHybrid.score(keywordNormalised: kwn, cosine: cos, boost: bo)))
                }
            } else if keywordHit {
                out.append((i, MemoryHybrid.score(keywordNormalised: kwn, cosine: nil, boost: bo)))
            }
        }
        return out.enumerated().sorted { a, b in
            a.element.1 != b.element.1 ? a.element.1 > b.element.1 : a.offset < b.offset
        }.map(\.element)
    }
}
