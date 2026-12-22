// Shared value types used by more than one agent's module.
// Owner: coordinator (frozen). Agents G1-G5 must not change these shapes
// without updating INTERFACES.md and every caller in the same change.

import Foundation

// MARK: - JSONValue

/// Arbitrary JSON, used for Realtime event payloads, tool arguments and
/// ProbeLog `data` fields. Encodes/decodes losslessly for the JSON subset
/// (numbers become `Double` unless they are exact integers on decode).
enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Int.self) { self = .int(value); return }
        if let value = try? container.decode(Double.self) { self = .double(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode([JSONValue].self) { self = .array(value); return }
        self = .object(try container.decode([String: JSONValue].self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    var stringValue: String? { if case .string(let value) = self { return value }; return nil }
    var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value): return Int(exactly: value)
        default: return nil
        }
    }
    var boolValue: Bool? { if case .bool(let value) = self { return value }; return nil }
    var arrayValue: [JSONValue]? { if case .array(let value) = self { return value }; return nil }
    var objectValue: [String: JSONValue]? { if case .object(let value) = self { return value }; return nil }

    /// Compact UTF-8 JSON (sorted keys, so logs and tests are stable).
    func encodedData() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data("null".utf8)
    }

    func encodedString() -> String { String(decoding: encodedData(), as: UTF8.self) }

    static func decode(_ data: Data) -> JSONValue? { try? JSONDecoder().decode(JSONValue.self, from: data) }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByFloatLiteral, ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral, ExpressibleByNilLiteral {
    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int) { self = .int(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(floatLiteral value: Double) { self = .double(value) }
    init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
    init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    init(nilLiteral: ()) { self = .null }
}

// MARK: - Realtime model choice

/// Which Realtime model the server pins. The phone only sends the wire value
/// ("mini" | "full"); aster-api maps it to the model id.
enum RealtimeModelChoice: String, CaseIterable, Codable, Sendable, Identifiable {
    case mini = "gpt-realtime-2.1-mini"
    case full = "gpt-realtime-2.1"

    var id: String { rawValue }
    /// Default for new installs. Must equal the backend's RECOMMENDED_VOICE_MODEL
    /// (backend tests/test_voice_session.py checks). voicebench 2026-10-01 (Mac to OpenAI,
    /// synthesized speech, not glasses/iPhone/HFP): no measurable latency difference from
    /// `full` (1567 vs 1515 ms median, n=24 each) at about 1/3.5 of the cost.
    static let recommended: RealtimeModelChoice = .mini
    /// Value sent in `POST /api/device/voice/call` body field `model`.
    var wireValue: String { self == .mini ? "mini" : "full" }
    var title: String { rawValue }
}

// MARK: - VAD presets

/// Turn-detection presets from the server allowlist. The phone sends only the
/// wire value; the server pins the actual `turn_detection` object at call
/// creation. `turnDetection(...)` rebuilds the same object client-side so a
/// `session.update` (pause/resume) can re-send it with different
/// `create_response` / `interrupt_response`. Whether a partial
/// `session.update` must carry the whole `turn_detection` object is NOT
/// verified; we always send the whole object to be safe.
enum VADPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case server500
    case server300
    /// LENS_EXPERIENCE.md §8.7 A/B arm: server_vad with 450 ms silence. Needs the P6 backend
    /// allowlist; the currently deployed server refuses it with 400.
    case server450
    case semanticHigh
    /// Patch A2 (300 ms server VAD cuts long sentences): semantic end-of-turn detection,
    /// eagerness "auto" (= medium, waits up to 4 s when the sentence sounds unfinished). "Patient".
    /// The deployed revision 00012 refuses it with 400: the phone retries once with `semanticHigh`.
    case semanticAuto
    /// eagerness "low": waits longest (up to 8 s). Developer option (A2 VAD check: 0 cuts of 12, like
    /// semanticHigh and semanticAuto, so Patient does not need it at 0.44-0.6 s pauses).
    case semanticLow

    var id: String { rawValue }
    /// Default for new installs and "Patient". Must equal the backend's RECOMMENDED_VOICE_VAD (backend
    /// tests/test_voice_session.py checks). Patch A2: was `server300` (fastest on clean synthesized
    /// questions, voicebench 2026-10-01), but it cut long sentences on glasses. A2 VAD check
    /// (Mac to OpenAI, mini, `say` speech, 0.44 s and 0.6 s mid-sentence pauses, n=6 per cell; ledger
    /// aster-work/ledgers/vb-ledger-a2-vad-20261001.json): server300 cut 14 of 14; semanticHigh, semanticAuto
    /// and semanticLow cut 0 of 12 each; median first audio 1.98/2.06 s (High) vs 2.31/2.30 s (Auto).
    /// Kept on Auto: the rule is not to cut the wearer off, the 0.8/1.2 s pauses the plan's rule
    /// needs were not measured, the ~0.3 s gap is within n=6 noise, and High as default would make
    /// Patient = Snappy. Snappy (High) is one tap away. Still PROVISIONAL until a glasses run with his voice.
    static let recommended: VADPreset = .semanticAuto
    /// The preset an old server (00012) accepts when it refuses a new semantic preset (Patch A2 M10).
    var oldServerFallback: VADPreset? { self == .semanticAuto || self == .semanticLow ? .semanticHigh : nil }
    /// Value sent in `POST /api/device/voice/call` body field `vad`.
    var wireValue: String { rawValue }

    var title: String {
        switch self {
        case .server500: return "server_vad 500 ms"
        case .server300: return "server_vad 300 ms"
        case .server450: return "server_vad 450 ms"
        case .semanticHigh: return "semantic_vad high"
        case .semanticAuto: return "semantic_vad auto"
        case .semanticLow: return "semantic_vad low"
        }
    }

    /// `session.audio.input.turn_detection` object (OpenAI realtime-vad guide).
    func turnDetection(createResponse: Bool = true, interruptResponse: Bool = true) -> JSONValue {
        switch self {
        case .server500, .server300, .server450:
            return [
                "type": "server_vad",
                "threshold": 0.5,
                "prefix_padding_ms": 300,
                "silence_duration_ms": .int(self == .server500 ? 500 : self == .server450 ? 450 : 300),
                "create_response": .bool(createResponse),
                "interrupt_response": .bool(interruptResponse),
            ]
        case .semanticHigh, .semanticAuto, .semanticLow:
            return [
                "type": "semantic_vad",
                "eagerness": .string(self == .semanticHigh ? "high" : self == .semanticAuto ? "auto" : "low"),
                "create_response": .bool(createResponse),
                "interrupt_response": .bool(interruptResponse),
            ]
        }
    }
}

// MARK: - Turn taking (Patch A2)

/// Settings › Conversation › "Waiting for you" (AGENTS.md "Settings choice Snappy vs Patient").
/// Patient = the recommended semantic preset; Snappy = `semanticHigh`. `server_vad` presets stay
/// Developer-only (Developer › Turn detection); a developer value shows as neither.
enum TurnTaking: String, CaseIterable, Sendable, Identifiable {
    case patient, snappy

    var id: String { rawValue }
    var title: String { self == .patient ? "Patient" : "Snappy" }
    var preset: VADPreset { self == .patient ? .recommended : .semanticHigh }

    /// The choice a stored preset shows as; nil for a developer preset (server_vad, semanticLow).
    init?(preset: VADPreset) {
        if preset == TurnTaking.patient.preset {
            self = .patient
        } else if preset == .semanticHigh {
            self = .snappy
        } else {
            return nil
        }
    }

    /// Patch A2 one-time move (PersonalProfile v2): an install still on the old `server300` default
    /// goes to Patient; any other choice is kept.
    static func migrated(_ preset: VADPreset) -> VADPreset { preset == .server300 ? TurnTaking.patient.preset : preset }
}

// MARK: - Voice call wire values (Patch A2; VoiceCallOptions lives in Aster/AsterAPI.swift)

/// The `memory` body value (nil = the default "on", never sent: old servers refuse unknown keys).
enum VoiceMemoryWire {
    static func value(memoryEnabled: Bool, memoryV2: Bool, memoryAuto: Bool, suggestions: Bool) -> String? {
        if !memoryEnabled { return "off" }
        if memoryV2 { return memoryAuto ? "auto" : suggestions ? "v2" : "v2-nooffer" }
        return nil
    }
}

/// What `VoiceCallFallback` may change on a voice call's options.
protocol VoiceCallFallbackOptions {
    var images: Bool { get set }
    var memoryAuto: Bool { get set }
    var memorySuggestions: Bool { get set }
    var vad: VADPreset { get set }
    var voiceMemos: Bool { get set }
    var memoryWireValue: String? { get }
}

/// Patch A2 (PATCH_A2_PLAN §2 M10): the free retries when an older aster-api refuses a new optional value
/// with 400 `invalid_request` (the deployed revision 00012 refuses all of them). Newest first; each step
/// changes one value and is used at most once per call.
enum VoiceCallFallback {
    enum Step: String, CaseIterable, Sendable {
        case images, memoryAuto, vad, memo

        var logEvent: String {
            switch self {
            case .images: return "voice_call_images_refused"
            case .memoryAuto: return "voice_call_memory_auto_refused"
            case .vad: return "voice_call_vad_refused"
            case .memo: return "voice_call_memo_refused"
            }
        }
    }

    /// `options` with `step` undone, or nil when the step does not apply (nothing to drop).
    static func apply<O: VoiceCallFallbackOptions>(_ step: Step, to options: O) -> O? {
        var o = options
        switch step {
        case .images:
            guard o.images else { return nil }
            o.images = false
        case .memoryAuto:
            guard o.memoryAuto, o.memoryWireValue == "auto" else { return nil }
            // "v2-nooffer": the vault stays the store; nothing is offered (founder: no save confirmations).
            o.memoryAuto = false
            o.memorySuggestions = false
        case .vad:
            guard let fallback = o.vad.oldServerFallback else { return nil }
            o.vad = fallback
        case .memo:
            guard o.voiceMemos else { return nil }
            o.voiceMemos = false
        }
        return o
    }

    /// The next retry after a 400, or nil when nothing is left to drop (the error stands).
    static func next<O: VoiceCallFallbackOptions>(_ options: O) -> (Step, O)? {
        for step in Step.allCases {
            if let o = apply(step, to: options) { return (step, o) }
        }
        return nil
    }
}

