// Build B on-device memory embeddings (docs/BUILD_B_PLAN.md §5 O; docs/open-models/RECOMMENDATIONS.md
// A1; MEMORY_SPEC §6.2). Owner: O.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). bge-small-en-v1.5 (MIT) as a Core ML
// fp16 model (`Memory/MemoryCoreMLEmbedder.swift`, app-only) behind `MemoryTextEmbedder`; vectors are
// derived data rebuilt at unlock from `maskedText` (never sealed values), RAM only, never synced and
// never sent to OpenAI (P4). Hybrid score: 0.55 * keyword(normalised) + 0.35 * cosine + boost.
//
// Gate (B-D8), `MemoryEmbeddingGateTests`: the tokenizer matches the Python tokenizer's ids exactly
// (docs/open-models/embeddings/tokens.json); the Swift hybrid on the prototype set reaches
// recall@3 >= keyword and hit@1 >= keyword. Nothing here is measured on the phone (O7/M4 [HW]).
// Nothing here logs text: counts and milliseconds only.

import Foundation

/// The embedder the vault ranks with (nil when the model is missing or the flag is off).
protocol MemoryTextEmbedder: AnyObject {
    var dimension: Int { get }
    /// L2-normalised vector, or nil on any failure (the keyword ranker then stands alone).
    /// `asQuery` prepends bge's query instruction.
    func embed(_ text: String, asQuery: Bool) -> [Float]?
    /// Review fix: the model is loaded, so an embed on the main actor never pays the load. A recall
    /// before that ranks by keyword alone ("keyword_loading").
    var isReady: Bool { get }
    /// Loads the model (call off the main actor).
    func warmUp()
}

extension MemoryTextEmbedder {
    var isReady: Bool { true }
    func warmUp() {}
}

enum MemoryHybrid {
    static let keywordWeight = 0.55
    static let cosineWeight = 0.35
    /// bge's retrieval instruction for queries (not for stored notes).
    static let queryPrefix = "Represent this sentence for searching relevant passages: "
    /// The Core ML model's fixed input length (docs/open-models/embeddings/coreml_bge.py).
    static let maxTokens = 64
    /// A note with no keyword match and no boost joins the ranking only when its cosine reaches this
    /// (the Python hybrid admits every note, so every no-answer question got three hits). Chosen on
    /// the prototype set: the only answer reached by meaning alone ("Can I take amoxicillin?" ->
    /// the penicillin note) scored 0.70, the next note 0.57; recall@3 and hit@1 are unchanged from
    /// 0 up to 0.70. Unmeasured on real notes [M4].
    static let cosineAloneFloor = 0.6
    /// At most this many notes are embedded on the turn path when the background build has not
    /// reached them yet; more than that and the query ranks by keyword alone (P7: no slow turn).
    static let inlineEmbedLimit = 16

    /// Cosine similarity; 0 for a dimension mismatch or a zero vector.
    static func cosine(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Double = 0
        var na: Double = 0
        var nb: Double = 0
        for i in a.indices {
            let x = Double(a[i])
            let y = Double(b[i])
            dot += x * y
            na += x * x
            nb += y * y
        }
        guard na > 0, nb > 0 else { return 0 }
        return dot / (na.squareRoot() * nb.squareRoot())
    }

    /// The keyword score alone when there is no cosine (today's ranking), else the hybrid.
    static func score(keywordNormalised: Double, cosine: Double?, boost: Double) -> Double {
        guard let cosine else { return keywordNormalised + boost }
        return keywordWeight * keywordNormalised + cosineWeight * cosine + boost
    }

    /// L2 normalisation (the model already normalises; this guards a fake or a drifted model).
    static func normalised(_ v: [Float]) -> [Float]? {
        var sum: Double = 0
        for x in v {
            guard x.isFinite else { return nil }
            sum += Double(x) * Double(x)
        }
        guard sum > 0 else { return nil }
        let n = Float(sum.squareRoot())
        return v.map { $0 / n }
    }
}

/// Query and note vectors for one `MemoryIndex.rank` call (RAM only).
struct MemoryRankVectors: Sendable {
    let query: [Float]
    let records: [UUID: [Float]]
}

/// bge's uncased WordPiece tokenizer (vocab.txt, 30,522 entries). Owner: O.
/// A port of Hugging Face's `BertTokenizer` with `do_lower_case=True` (BasicTokenizer: clean text,
/// CJK spacing, lower case, accent strip, whitespace + punctuation split; then greedy longest-match
/// WordPiece with `##` continuations and `[UNK]` for a word that cannot be split or is > 100 chars).
struct MemoryWordPiece: Sendable {
    let vocab: [String: Int32]

    init(vocabLines: [String]) {
        var map: [String: Int32] = [:]
        for (i, token) in vocabLines.enumerated() where !token.isEmpty { map[token] = Int32(i) }
        vocab = map
    }

    static let maxCharsPerWord = 100
    var padId: Int32 { vocab["[PAD]"] ?? 0 }
    var unkId: Int32 { vocab["[UNK]"] ?? 100 }
    var clsId: Int32 { vocab["[CLS]"] ?? 101 }
    var sepId: Int32 { vocab["[SEP]"] ?? 102 }

    /// `[CLS] … [SEP]` ids and the attention mask, padded / truncated to `length`.
    func encode(_ text: String, length: Int = MemoryHybrid.maxTokens) -> (ids: [Int32], mask: [Int32]) {
        guard length >= 2 else { return ([], []) }
        var ids: [Int32] = [clsId]
        let budget = length - 2
        outer: for word in Self.basicTokens(text) {
            for id in wordPiece(word) {
                if ids.count - 1 >= budget { break outer }
                ids.append(id)
            }
        }
        ids.append(sepId)
        var mask = [Int32](repeating: 1, count: ids.count)
        if ids.count < length {
            ids += [Int32](repeating: padId, count: length - ids.count)
            mask += [Int32](repeating: 0, count: length - mask.count)
        }
        return (ids, mask)
    }

    /// WordPiece ids of one basic token.
    func wordPiece(_ word: String) -> [Int32] {
        let chars = Array(word.unicodeScalars)
        guard chars.count <= Self.maxCharsPerWord else { return [unkId] }
        var out: [Int32] = []
        var start = 0
        while start < chars.count {
            var end = chars.count
            var found: Int32?
            while start < end {
                var piece = String(String.UnicodeScalarView(chars[start..<end]))
                if start > 0 { piece = "##" + piece }
                if let id = vocab[piece] {
                    found = id
                    break
                }
                end -= 1
            }
            guard let id = found else { return [unkId] }
            out.append(id)
            start = end
        }
        return out
    }

    /// BERT BasicTokenizer (uncased).
    static func basicTokens(_ text: String) -> [String] {
        // Clean: drop NUL, U+FFFD and control characters; whitespace becomes a space; CJK spaced.
        var cleaned = String.UnicodeScalarView()
        for s in text.unicodeScalars {
            if s.value == 0 || s.value == 0xFFFD || isControl(s) { continue }
            if isWhitespace(s) {
                cleaned.append(" ")
            } else if isCJK(s) {
                cleaned.append(" ")
                cleaned.append(s)
                cleaned.append(" ")
            } else {
                cleaned.append(s)
            }
        }
        var tokens: [String] = []
        for raw in String(cleaned).split(separator: " ", omittingEmptySubsequences: true) {
            let lowered = String(raw).lowercased()
            // Accent strip: NFD, then drop non-spacing marks (Mn).
            var stripped = String.UnicodeScalarView()
            for s in lowered.decomposedStringWithCanonicalMapping.unicodeScalars
            where s.properties.generalCategory != .nonspacingMark {
                stripped.append(s)
            }
            // Punctuation split: each punctuation character is its own token.
            var current = String.UnicodeScalarView()
            for s in stripped {
                if isPunctuation(s) {
                    if !current.isEmpty { tokens.append(String(current)); current = String.UnicodeScalarView() }
                    tokens.append(String(s))
                } else if isWhitespace(s) {
                    if !current.isEmpty { tokens.append(String(current)); current = String.UnicodeScalarView() }
                } else {
                    current.append(s)
                }
            }
            if !current.isEmpty { tokens.append(String(current)) }
        }
        return tokens
    }

    static func isWhitespace(_ s: Unicode.Scalar) -> Bool {
        if s == " " || s == "\t" || s == "\n" || s == "\r" { return true }
        return s.properties.generalCategory == .spaceSeparator
    }

    static func isControl(_ s: Unicode.Scalar) -> Bool {
        if s == "\t" || s == "\n" || s == "\r" { return false }
        let c = s.properties.generalCategory
        return c == .control || c == .format
    }

    static func isPunctuation(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        if (33...47).contains(v) || (58...64).contains(v) || (91...96).contains(v) || (123...126).contains(v) { return true }
        switch s.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation:
            return true
        default:
            return false
        }
    }

    static func isCJK(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0x20000...0x2A6DF).contains(v)
            || (0x2A700...0x2B73F).contains(v) || (0x2B740...0x2B81F).contains(v) || (0x2B820...0x2CEAF).contains(v)
            || (0xF900...0xFAFF).contains(v) || (0x2F800...0x2FA1F).contains(v)
    }
}

/// Note vectors for the vault: derived from `maskedText`, RAM only, rebuilt after unlock and after
/// each change in the background, dropped on lock-down. Owner: O.
@MainActor
final class MemoryEmbeddingCache {
    private struct Entry {
        let text: String
        let vector: [Float]
    }

    /// nil = keyword ranking alone (flag off, model missing, or Memory off).
    private(set) var embedder: (any MemoryTextEmbedder & Sendable)?
    private var entries: [UUID: Entry] = [:]
    private var generation = 0
    /// Bumped only by `clear()` (lock-down, Forget everything, embedder change): vectors from before it
    /// are never stored. A newer refresh does not bump it, so a superseded batch keeps what it computed.
    private(set) var epoch = 0
    /// The texts the latest refresh wanted (a superseded batch stores only vectors that still match).
    private var wanted: [UUID: String] = [:]
    private var warming: Task<Void, Never>?
    private var building: Task<Void, Never>?
    /// Counts and milliseconds only (AppModel+Memory wires it to ProbeLog).
    var log: ((String, [String: JSONValue]) -> Void)?
    /// How the last `rankVectors` call went: "hybrid", "keyword_off", "keyword_building",
    /// "keyword_query_failed" (tests and the Developer view).
    private(set) var lastMode = "keyword_off"
    /// Tests: run the build inline on the main actor instead of a detached task.
    var buildInline = false

    init() {}

    var count: Int { entries.count }
    var isBuilding: Bool { building != nil }

    /// Turns embeddings on (an embedder) or off (nil). Off drops every vector.
    func setEmbedder(_ embedder: (any MemoryTextEmbedder & Sendable)?) {
        if embedder == nil, self.embedder == nil { return }
        if let embedder, let current = self.embedder, embedder === current { return }
        self.embedder = embedder
        clear()
        warmUp()
    }

    /// Loads the model off the main actor (review fix: never `MLModel(contentsOf:)` on a recall).
    private func warmUp() {
        warming?.cancel()
        guard let embedder, !embedder.isReady else { warming = nil; return }
        if buildInline { embedder.warmUp(); return }
        warming = Task.detached(priority: .utility) { embedder.warmUp() }
    }

    /// Drops every vector (lock-down, Forget everything, embedder change).
    func clear() {
        generation += 1
        epoch += 1
        wanted = [:]
        building?.cancel()
        building = nil
        entries = [:]
    }

    /// Keeps vectors for `records`: drops gone or edited ones and embeds the missing ones in the
    /// background (one batch at a time; a newer refresh supersedes an older batch).
    func refresh(records: [MemoryRecord]) {
        guard let embedder else { return }
        var wanted: [UUID: String] = [:]
        for r in records { wanted[r.id] = r.maskedText }
        self.wanted = wanted
        entries = entries.filter { wanted[$0.key] == $0.value.text }
        let missing = wanted.filter { entries[$0.key] == nil }.map { ($0.key, $0.value) }
        guard !missing.isEmpty else { return }
        generation += 1
        let gen = generation
        let ep = epoch
        building?.cancel()
        if buildInline {
            store(Self.embedAll(missing, embedder: embedder, isCancelled: { false }), generation: gen, epoch: ep,
                  missing: missing.count, ms: 0)
            return
        }
        building = Task.detached(priority: .utility) { [weak self] in
            let started = Date()
            let vectors = Self.embedAll(missing, embedder: embedder, isCancelled: { Task.isCancelled })
            let ms = (Date().timeIntervalSince(started) * 1000).rounded()
            await self?.store(vectors, generation: gen, epoch: ep, missing: missing.count, ms: ms)
        }
    }

    nonisolated private static func embedAll(_ items: [(UUID, String)], embedder: any MemoryTextEmbedder & Sendable,
                                             isCancelled: () -> Bool) -> [(UUID, String, [Float])] {
        var out: [(UUID, String, [Float])] = []
        for (id, text) in items {
            if isCancelled() { break }
            if let v = embedder.embed(text, asQuery: false) { out.append((id, text, v)) }
        }
        return out
    }

    /// Review fix: a batch superseded by a newer refresh still keeps every vector whose text is still
    /// wanted; only a `clear()` since (lock-down, Forget everything) discards the batch.
    func store(_ vectors: [(UUID, String, [Float])], generation gen: Int, epoch ep: Int, missing: Int, ms: Double) {
        guard ep == epoch else { return }
        if gen == generation { building = nil }
        for (id, text, vector) in vectors where wanted[id] == text && entries[id]?.text != text {
            entries[id] = Entry(text: text, vector: vector)
        }
        log?("memory_embed_build", ["notes": .int(missing), "embedded": .int(vectors.count), "ms": .double(ms),
                                    "total": .int(entries.count)])
    }

    /// The vectors for one recall over `records`, or nil to rank by keyword alone. Embeds the query
    /// (and, when the background build is behind by at most `inlineEmbedLimit` notes, those notes)
    /// on the caller's turn.
    func rankVectors(query: String, records: [MemoryRecord]) -> MemoryRankVectors? {
        guard let embedder else {
            lastMode = "keyword_off"
            return nil
        }
        // Review fix: nothing to rank against (no query embed), or the model not loaded yet (the load
        // runs in the background; a recall never waits for it on the main actor).
        guard !records.isEmpty else {
            lastMode = "keyword_empty"
            return nil
        }
        guard embedder.isReady else {
            lastMode = "keyword_loading"
            if warming == nil { warmUp() }
            return nil
        }
        let missing = records.filter { entries[$0.id]?.text != $0.maskedText }
        if missing.count > MemoryHybrid.inlineEmbedLimit {
            lastMode = "keyword_building"
            return nil
        }
        for r in missing {
            let text = r.maskedText
            guard let v = embedder.embed(text, asQuery: false) else {
                lastMode = "keyword_building"
                return nil
            }
            entries[r.id] = Entry(text: text, vector: v)
        }
        guard let q = embedder.embed(query, asQuery: true) else {
            lastMode = "keyword_query_failed"
            return nil
        }
        var map: [UUID: [Float]] = [:]
        for r in records { map[r.id] = entries[r.id]?.vector }
        lastMode = "hybrid"
        return MemoryRankVectors(query: q, records: map)
    }
}
