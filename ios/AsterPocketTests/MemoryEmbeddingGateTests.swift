// Build B package O, the B-D8 gate (docs/BUILD_B_PLAN.md §5 O item 3) on the memory prototype set
// (docs/memory/prototype, ported in Fixtures/MemoryRankerFixture.swift):
//   1. tokenizer parity: the Swift WordPiece ids equal the Python tokenizer's ids exactly for all
//      124 texts (docs/open-models/embeddings/tokens.json; queries carry bge's query instruction);
//   2. the Swift hybrid ranker with the Mac Core ML vectors (vectors_coreml.json) reaches recall@3
//      and hit@1 >= the Swift keyword ranker on both query sets (Mac Python reference: hybrid
//      0.976 / 0.902 vs keyword 0.927 / 0.878 on the main set);
//   3. the bundled Core ML model + Swift tokenizer, run here in the simulator (CPU), match the Mac
//      vectors (cos >= 0.99) and pass (2) end to end. Skipped, not failed, if Core ML cannot run.
// Fixtures: copies in Fixtures/memory-embedding-* (bundle resources); the model from the conversion cache.
// Simulator numbers only: phone latency, load time and RAM are O7 [HW]; real-note quality is M4.

import CoreML
import XCTest

@MainActor
final class MemoryEmbeddingGateTests: XCTestCase {
    /// Copies of docs/open-models/embeddings/{tokens,texts,vectors_coreml}.json and the bundled vocab, in
    /// Fixtures/ (the simulator cannot read ~/Documents). The model is read from the conversion cache
    /// (~/Library/Caches/aster-work/models/bge-small, readable by the simulator); test 3 skips without it.
    private static func fixture(_ name: String, _ ext: String) throws -> URL {
        try XCTUnwrap(Bundle(for: MemoryEmbeddingGateTests.self).url(forResource: name, withExtension: ext), "fixture \(name) missing")
    }

    private static var modelPackage: URL {
        let home = ProcessInfo.processInfo.environment["SIMULATOR_HOST_HOME"] ?? NSHomeDirectory()
        return URL(fileURLWithPath: home).appendingPathComponent("Library/Caches/aster-work/models/bge-small/BGESmall.mlpackage")
    }

    private struct TokenRow: Decodable {
        let key: String
        let ids: [Int32]
        let mask: [Int32]
    }

    private struct Texts: Decodable {
        struct Item: Decodable { let id: String; let text: String }
        let memories: [Item]
        let queries: [Item]
    }

    private static func tokenizer() throws -> MemoryWordPiece {
        let text = try String(contentsOf: fixture("memory-embedding-bge-vocab", "txt"), encoding: .utf8)
        return MemoryWordPiece(vocabLines: text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
    }

    /// key ("m:m01" / "q:q01") -> the exact string the model embeds.
    private static func inputs() throws -> [String: String] {
        let texts = try JSONDecoder().decode(Texts.self, from: Data(contentsOf: fixture("memory-embedding-texts", "json")))
        var out: [String: String] = [:]
        for m in texts.memories { out["m:\(m.id)"] = m.text }
        for q in texts.queries { out["q:\(q.id)"] = MemoryHybrid.queryPrefix + q.text }
        return out
    }

    private static func macVectors() throws -> [String: [Float]] {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture("memory-embedding-vectors-coreml", "json")))
        guard let root = json as? [String: Any], let sets = root["vectors"] as? [String: Any],
              let vecs = sets["bge_small_coreml_fp16"] as? [String: [Double]] else { throw NSError(domain: "fixture", code: 1) }
        return vecs.mapValues { $0.map(Float.init) }
    }

    // MARK: 1. Tokenizer parity

    func testTokenizerMatchesPythonIdsExactly() throws {
        let tokenizer = try Self.tokenizer()
        XCTAssertEqual(tokenizer.vocab.count, 30_522)
        let rows = try JSONDecoder().decode([TokenRow].self, from: Data(contentsOf: Self.fixture("memory-embedding-tokens", "json")))
        let inputs = try Self.inputs()
        XCTAssertEqual(rows.count, 124)
        var mismatches: [String] = []
        for row in rows {
            guard let text = inputs[row.key] else { XCTFail("no text for \(row.key)"); continue }
            let enc = tokenizer.encode(text, length: MemoryHybrid.maxTokens)
            if enc.ids != row.ids || enc.mask != row.mask { mismatches.append(row.key) }
        }
        XCTAssertEqual(mismatches, [], "tokenizer parity must be exact")
    }

    // MARK: 2. Hybrid >= keyword with the Mac vectors

    struct Metrics: CustomStringConvertible {
        var recall3: Double
        var hit1: Double
        var description: String { String(format: "r@3 %.3f h@1 %.3f", recall3, hit1) }
    }

    private static func evaluate(_ set: [MemoryRankerFixture.Query], vectors: [String: [Float]]?) -> Metrics {
        let b = MemoryCoreRankerTests.build()
        var recordVectors: [UUID: [Float]] = [:]
        if let vectors { for (id, uuid) in b.uuidOf { recordVectors[uuid] = vectors["m:\(id)"] } }
        var r3: [Double] = []
        var h1: [Double] = []
        for q in set where !q.expect.isEmpty {
            let v = vectors.flatMap { all in all["q:\(q.id)"].map { MemoryRankVectors(query: $0, records: recordVectors) } }
            let hits = MemoryIndex(records: b.records, persons: b.persons, vectors: v)
                .rank(MemoryRecallQuery(text: q.q), now: b.now, calendar: b.calendar).hits.map { b.idOf[$0.recordId]! }
            let top = Array(hits.prefix(3))
            let groups = Array(q.expect.prefix(3))
            r3.append(Double(groups.filter { g in g.contains(where: top.contains) }.count) / Double(groups.count))
            h1.append(hits.first.map { first in q.expect.contains { $0.contains(first) } ? 1 : 0 } ?? 0)
        }
        return Metrics(recall3: r3.reduce(0, +) / Double(r3.count), hit1: h1.reduce(0, +) / Double(h1.count))
    }

    private func assertGate(vectors: [String: [Float]], label: String) {
        for (name, set) in [("main", MemoryRankerFixture.queries), ("heldout", MemoryRankerFixture.heldout)] {
            let keyword = Self.evaluate(set, vectors: nil)
            let hybrid = Self.evaluate(set, vectors: vectors)
            print("MemoryEmbeddingGate \(label) \(name): keyword \(keyword) | hybrid \(hybrid)")
            XCTAssertGreaterThanOrEqual(hybrid.recall3, keyword.recall3 - 1e-9, "\(label) \(name) recall@3")
            XCTAssertGreaterThanOrEqual(hybrid.hit1, keyword.hit1 - 1e-9, "\(label) \(name) hit@1")
        }
    }

    func testHybridWithMacVectorsIsAtLeastKeyword() throws {
        let vectors = try Self.macVectors()
        XCTAssertEqual(vectors.count, 124)
        assertGate(vectors: vectors, label: "mac")
        // The questions keyword v2 cannot answer and the hybrid should (RECOMMENDATIONS A1).
        let b = MemoryCoreRankerTests.build()
        let amox = MemoryRankerFixture.queries.first { $0.q.lowercased().contains("amoxicillin") }!
        var recordVectors: [UUID: [Float]] = [:]
        for (id, uuid) in b.uuidOf { recordVectors[uuid] = vectors["m:\(id)"] }
        let hits = MemoryIndex(records: b.records, persons: b.persons,
                               vectors: MemoryRankVectors(query: vectors["q:\(amox.id)"]!, records: recordVectors))
            .rank(MemoryRecallQuery(text: amox.q), now: b.now, calendar: b.calendar).hits.map { b.idOf[$0.recordId]! }
        XCTAssertTrue(amox.expect.contains { g in g.contains(where: hits.prefix(3).contains) }, "amoxicillin -> penicillin note in the top 3")
    }

    // MARK: 3. The bundled model in the simulator

    /// Test-side twin of `MemoryCoreMLEmbedder` (app-only): same inputs, output and normalisation.
    final class SimulatorEmbedder: MemoryTextEmbedder, @unchecked Sendable {
        let dimension = 384
        let model: MLModel
        let tokenizer: MemoryWordPiece
        init(model: MLModel, tokenizer: MemoryWordPiece) { self.model = model; self.tokenizer = tokenizer }

        func embed(_ text: String, asQuery: Bool) -> [Float]? {
            embedRaw(asQuery ? MemoryHybrid.queryPrefix + text : text)
        }

        func embedRaw(_ input: String) -> [Float]? {
            let enc = tokenizer.encode(input, length: MemoryHybrid.maxTokens)
            guard let ids = try? MLMultiArray(shape: [1, 64], dataType: .int32),
                  let mask = try? MLMultiArray(shape: [1, 64], dataType: .int32) else { return nil }
            for i in 0..<64 { ids[i] = NSNumber(value: enc.ids[i]); mask[i] = NSNumber(value: enc.mask[i]) }
            guard let out = try? model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["ids": ids, "mask": mask])),
                  let emb = out.featureValue(for: "emb")?.multiArrayValue, emb.count == dimension else { return nil }
            return MemoryHybrid.normalised((0..<dimension).map { emb[$0].floatValue })
        }
    }

    func testBundledModelMatchesMacVectorsAndPassesTheGate() async throws {
        let package = Self.modelPackage
        guard FileManager.default.isReadableFile(atPath: package.appendingPathComponent("Manifest.json").path) else {
            throw XCTSkip("model not readable at \(package.path)")
        }
        let model: MLModel
        do {
            let compiled = try await MLModel.compileModel(at: package)
            let config = MLModelConfiguration()
            config.computeUnits = .cpuOnly
            model = try MLModel(contentsOf: compiled, configuration: config)
        } catch {
            throw XCTSkip("Core ML could not load the model in this simulator (build-checked only): \(error)")
        }
        let embedder = SimulatorEmbedder(model: model, tokenizer: try Self.tokenizer())
        let mac = try Self.macVectors()
        let inputs = try Self.inputs()
        var swiftVectors: [String: [Float]] = [:]
        var minCos = 1.0
        let started = Date()
        for (key, text) in inputs {
            guard let v = embedder.embedRaw(text) else { return XCTFail("no vector for \(key)") }
            swiftVectors[key] = v
            minCos = min(minCos, MemoryHybrid.cosine(v, mac[key]!))
        }
        let ms = Date().timeIntervalSince(started) * 1000 / Double(inputs.count)
        print(String(format: "MemoryEmbeddingGate simulator: min cos vs Mac %.5f, %.2f ms per text (simulator CPU, not a phone number)",
                     minCos, ms))
        XCTAssertGreaterThanOrEqual(minCos, 0.99)
        assertGate(vectors: swiftVectors, label: "simulator")
        // The same path through the protocol (query instruction added by `embed`).
        let q = embedder.embed("Can I take amoxicillin?", asQuery: true)!
        XCTAssertGreaterThan(MemoryHybrid.cosine(q, swiftVectors["q:\(MemoryRankerFixture.queries.first { $0.q.lowercased().contains("amoxicillin") }!.id)"]!), 0.999)
    }
}
