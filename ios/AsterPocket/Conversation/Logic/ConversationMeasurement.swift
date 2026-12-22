// Conversation measurement and small turn rules (Build A A3, A16, A22; docs/BUILD_A_PLAN.md §5 C).
// Owner: C.
//
// PURE FILE (Foundation + CryptoKit; compiled into AsterPocketTests). ConversationController logs
// these as counts, codes and ms only: never transcript or instruction text.
// - `BargeKind`: what a wearer speech start during Aster's reply was (A16 `barge_kind`).
// - `VADSplitDetector`: one utterance split by the server VAD (A16 `vad_split`).
// - `LocalEndOfSpeech`: the phone's own end of speech from the mic level stats (A16 `local_eos_ns`).
// - `IncompleteReply`: an incomplete reply that already played audio → a card with the rest (A3).
// - `InstructionsDigest`: first 12 hex of SHA-256 of the pinned instructions (STABILITY §5.1).
// - `ResponseCancelRule`: `response.cancel` only while a response is active (A22).
// Thresholds marked [M] are unmeasured. Nothing here is hardware-verified.

import CryptoKit
import Foundation

// MARK: - Barge kind (A16)

enum BargeKind: String, Sendable {
    /// The wearer spoke over audible Aster speech.
    case talkOver = "talk_over"
    /// The reply had produced no audio yet: the server VAD split the wearer's own utterance.
    case fragment
    /// A phone-created result delivery (quick / research / notice) raced the wearer.
    case resultRace = "result_race"

    /// `responseIsPhone`: the active response was created by the phone (ResponseOriginBook).
    static func classify(playoutAudible: Bool, responseActive: Bool, responseHadAudio: Bool,
                         responseIsPhone: Bool) -> BargeKind {
        if responseIsPhone && responseActive { return .resultRace }
        if playoutAudible || responseHadAudio { return .talkOver }
        return .fragment
    }
}

// MARK: - VAD split (A16)

/// A `speech_started` soon after the previous `speech_stopped`, before any reply audio: the server
/// VAD most likely split one utterance in two.
struct VADSplitDetector: Equatable, Sendable {
    /// Gap under which a restart counts as the same utterance [M].
    static let maxGap: Double = 1.5
    private(set) var lastStoppedAt: Double?
    private(set) var audioSinceStop = false

    init() {}

    mutating func speechStopped(at t: Double) {
        lastStoppedAt = t
        audioSinceStop = false
    }

    mutating func replyAudioStarted() { audioSinceStop = true }

    /// Returns the gap in ms when this start splits the previous utterance, else nil.
    mutating func speechStarted(at t: Double) -> Int? {
        defer { lastStoppedAt = nil }
        guard let stopped = lastStoppedAt, !audioSinceStop else { return nil }
        let gap = t - stopped
        guard gap >= 0, gap < Self.maxGap else { return nil }
        return Int((gap * 1000).rounded())
    }

    mutating func reset() { self = VADSplitDetector() }
}

// MARK: - Local end of speech (A16)

/// The phone's own end of speech: the last mic stats sample above the voiced threshold while the
/// mic is open. WebRTC stats arrive about every 50 ms, so this is a 50 ms-grain estimate taken
/// from the phone side, independent of the server's `speech_stopped` (which lags real silence by
/// the VAD's silence duration). The threshold is unmeasured [M].
struct LocalEndOfSpeech: Equatable, Sendable {
    static let voicedLevel: Float = 0.02   // [M] WebRTC audioLevel 0..1
    /// How far back from the server's `speech_stopped` a voiced sample still belongs to the turn [M].
    static let lookback: UInt64 = 3_000_000_000
    private(set) var lastVoicedNs: UInt64 = 0

    init() {}

    mutating func noteLevel(_ level: Float, atNs t: UInt64) {
        if level >= Self.voicedLevel { lastVoicedNs = t }
    }

    /// The local end of speech for a server `speech_stopped` at `stoppedNs`, or nil when no voiced
    /// sample fell inside the lookback window (the stats did not see the speech).
    func endOfSpeech(beforeNs stoppedNs: UInt64) -> UInt64? {
        guard lastVoicedNs > 0, lastVoicedNs <= stoppedNs, stoppedNs - lastVoicedNs <= Self.lookback else { return nil }
        return lastVoicedNs
    }

    mutating func reset() { lastVoicedNs = 0 }
}

// MARK: - Incomplete reply (A3)

/// A reply that ended `incomplete` after its audio had started: the wearer heard a cut-off answer.
/// The rest goes on an answer card. Nothing is invented: the card holds the reply's own words,
/// cut at word boundaries with an ellipsis.
enum IncompleteReply {
    /// `status_details.reason` values that mean the model was cut off (not the wearer).
    static let cutReasons: Set<String> = ["max_output_tokens", "content_filter"]

    /// Whether a remainder card applies. A barge-in (`turn_detected`) or a client cancel is the
    /// wearer's choice and never gets one.
    static func applies(status: String?, reason: String?, hadAudio: Bool, bargedIn: Bool) -> Bool {
        guard status == "incomplete", hadAudio, !bargedIn else { return false }
        guard let reason else { return true }   // an unknown reason on an incomplete reply still cut it
        return cutReasons.contains(reason)
    }

    /// The card for the reply text: hero = the first words (≤ `LensBudget.title`), lines = the rest
    /// (≤ 2 lines of `LensBudget.line`), the last field ending in "…" when the text was cut or the
    /// reply itself was cut. nil when the text is too short to be worth a card.
    static func card(replyText: String) -> LensContent? {
        let words = LensText.clean(replyText).split(separator: " ").map(String.init)
        guard words.count >= 4 else { return nil }
        let heroCut = LensText.cutAtWord(words.joined(separator: " "), limit: LensBudget.title)
        let heroWords = heroCut.text.replacingOccurrences(of: LensText.ellipsis, with: "")
            .split(separator: " ").count
        var hero = heroCut.text
        if heroCut.didCut, hero.hasSuffix(LensText.ellipsis) { hero.removeLast() }
        hero = hero.trimmingCharacters(in: .whitespaces)
        var rest = Array(words.dropFirst(max(1, heroWords)))
        var lines: [String] = []
        while !rest.isEmpty, lines.count < LensBudget.maxLines {
            let isLast = lines.count == LensBudget.maxLines - 1
            let cut = LensText.cutAtWord(rest.joined(separator: " "), limit: LensBudget.line)
            var line = cut.text
            if line.hasSuffix(LensText.ellipsis) { line.removeLast() }
            line = line.trimmingCharacters(in: .whitespaces)
            let used = line.split(separator: " ").count
            guard used > 0 else { break }
            rest.removeFirst(min(used, rest.count))
            if isLast || rest.isEmpty {
                // The reply itself was cut off: always mark the end.
                let room = LensBudget.line - LensText.visibleLength(line)
                if room >= 1 { line += LensText.ellipsis } else {
                    line = LensText.cutAtWord(line, limit: LensBudget.line - 1).text
                    if !line.hasSuffix(LensText.ellipsis) { line += LensText.ellipsis }
                }
                lines.append(line)
                break
            }
            lines.append(line)
        }
        if lines.isEmpty { hero = String(hero.prefix(LensBudget.title - 1)) + LensText.ellipsis }
        return .answer(hero: hero, lines: lines, provenance: nil)
    }
}

// MARK: - Instructions digest (STABILITY_SPEC §5.1)

enum InstructionsDigest {
    /// First 12 hex characters of SHA-256 of the instructions text; nil for nil or empty text.
    static func sha12(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(text.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(12))
    }
}

// MARK: - Stop (A22)

enum ResponseCancelRule {
    /// `response.cancel` only while a response is active (else the server answers
    /// `response_cancel_not_active`); `output_audio_buffer.clear` is always sent.
    static func sendCancel(responseActive: Bool) -> Bool { responseActive }
}
