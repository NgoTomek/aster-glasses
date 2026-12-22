// Build B: bge-small-en-v1.5 Core ML embedder (docs/BUILD_B_PLAN.md §5 O). Owner: O. App-only.
//
// The converted model (`Resources/Models/BGESmall.mlpackage`, fp16, 64 tokens, inputs `ids` / `mask`
// int32 [1, 64], output `emb` [1, 384], CLS pooling + L2; recipe docs/open-models/embeddings/
// coreml_bge.py) compiles into the app as `BGESmall.mlmodelc`; the vocab is `bge_vocab.txt`
// (30,522 lines). Loaded lazily, once per process, with `MLComputeUnits.all` (Neural Engine when
// available). Predictions are serialised by a lock, so the vault's background build and a recall
// on the main actor can share one model. bge-small is MIT (THIRD_PARTY_NOTICES, coordinator).
// Bundle size +~63 MB (RECOMMENDATIONS.md A1). Phone latency, load time and RAM are unmeasured
// (O7 [HW]); the Mac M4 numbers are 0.83 ms per query on the Neural Engine.
// Logs: `memory_embed_load {ok, ms}` once; never text.

import CoreML
import Foundation

final class MemoryCoreMLEmbedder: MemoryTextEmbedder, @unchecked Sendable {
    let dimension = 384

    private let tokenizer: MemoryWordPiece
    private let modelURL: URL
    private let lock = NSLock()
    private var model: MLModel?
    private var loadFailed = false
    /// Review fix: set once the model loaded (or failed to): read without waiting on `lock`, which a
    /// background prediction may hold.
    private let stateLock = NSLock()
    private var settled = false

    var isReady: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return settled
    }

    func warmUp() {
        lock.lock()
        defer { lock.unlock() }
        _ = loadedModel()
    }

    private func markSettled() {
        stateLock.lock()
        settled = true
        stateLock.unlock()
    }

    private static let sharedLock = NSLock()
    nonisolated(unsafe) private static var shared: MemoryCoreMLEmbedder?

    init(tokenizer: MemoryWordPiece, modelURL: URL) {
        self.tokenizer = tokenizer
        self.modelURL = modelURL
    }

    /// The bundled model, or nil when the model or vocab is missing from the app. One instance per
    /// process (the vocab parse is ~30 k lines; the model loads on first use).
    static func loadBundled() -> MemoryCoreMLEmbedder? {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        if let shared { return shared }
        guard let modelURL = Bundle.main.url(forResource: "BGESmall", withExtension: "mlmodelc"),
              let vocabURL = Bundle.main.url(forResource: "bge_vocab", withExtension: "txt"),
              let vocabText = try? String(contentsOf: vocabURL, encoding: .utf8) else {
            ProbeLog.shared.log("memory_embed_load", data: ["ok": false, "code": "not_bundled"])
            return nil
        }
        let lines = vocabText.split(separator: "\n", omittingEmptySubsequences: false).map {
            String($0).trimmingCharacters(in: .newlines)
        }
        let tokenizer = MemoryWordPiece(vocabLines: lines)
        guard tokenizer.vocab.count > 30_000 else {
            ProbeLog.shared.log("memory_embed_load", data: ["ok": false, "code": "bad_vocab"])
            return nil
        }
        let embedder = MemoryCoreMLEmbedder(tokenizer: tokenizer, modelURL: modelURL)
        shared = embedder
        return embedder
    }

    func embed(_ text: String, asQuery: Bool) -> [Float]? {
        let input = asQuery ? MemoryHybrid.queryPrefix + text : text
        let encoded = tokenizer.encode(input, length: MemoryHybrid.maxTokens)
        lock.lock()
        defer { lock.unlock() }
        guard let model = loadedModel() else { return nil }
        do {
            let ids = try Self.array(encoded.ids)
            let mask = try Self.array(encoded.mask)
            let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["ids": ids, "mask": mask]))
            guard let emb = output.featureValue(for: "emb")?.multiArrayValue, emb.count == dimension else { return nil }
            var v = [Float](repeating: 0, count: dimension)
            for i in 0..<dimension { v[i] = emb[i].floatValue }
            return MemoryHybrid.normalised(v)
        } catch {
            return nil
        }
    }

    /// Called with `lock` held.
    private func loadedModel() -> MLModel? {
        if let model { return model }
        if loadFailed { return nil }
        let started = Date()
        let config = MLModelConfiguration()
        config.computeUnits = .all
        do {
            let loaded = try MLModel(contentsOf: modelURL, configuration: config)
            model = loaded
            markSettled()
            ProbeLog.shared.log("memory_embed_load", data: ["ok": true,
                                                            "ms": .double((Date().timeIntervalSince(started) * 1000).rounded())])
            return loaded
        } catch {
            loadFailed = true
            markSettled()
            ProbeLog.shared.log("memory_embed_load", data: ["ok": false, "code": "load_failed"])
            return nil
        }
    }

    private static func array(_ values: [Int32]) throws -> MLMultiArray {
        let a = try MLMultiArray(shape: [1, NSNumber(value: values.count)], dataType: .int32)
        let p = a.dataPointer.bindMemory(to: Int32.self, capacity: values.count)
        for (i, v) in values.enumerated() { p[i] = v }
        return a
    }
}
