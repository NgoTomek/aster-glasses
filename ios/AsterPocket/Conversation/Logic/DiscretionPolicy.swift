// Discretion: quiet mode (answers on the lens only), whisper listening, lens-first private
// details and the soft-speech suggestion (docs/DISCRETION_SPEC.md). Owner: P3.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Times are seconds on the
// caller's monotonic clock. Nothing here is hardware-verified: the soft-speech level is a
// WebRTC `audioLevel` proxy [HW] and whisper listening was measured only on the Mac bench
// (tools/voicebench/RESULTS.md "Discretion bench"), never on glasses or a human voice.

import Foundation

enum DiscretionPolicy {
    // MARK: Effective output (§1)

    /// Quiet is honoured only while the lens can show the answer; otherwise Aster speaks
    /// (the existing once-per-wear "Lens is off for now; I'll keep talking." says so).
    /// A lens that is starting counts (a card waits for the start), so a quiet session's first
    /// answer is not spoken while the display comes up; if the start fails, the lens is lost and
    /// the reply falls back to speech. "Show cards: Off" (`.cardsOff`) means the wearer wants
    /// no cards: quiet falls back too.
    static func quietInEffect(requested: Bool, availability: LensAvailability) -> Bool {
        requested && (availability == .available || availability == .starting)
    }

    /// Whisper listening applies only while quiet is in effect, so the spoken default keeps
    /// the measured pin (server_vad 0.5 with near_field noise reduction).
    static func whisperInEffect(quiet: Bool, setting: Bool) -> Bool { quiet && setting }

    // MARK: session.update payloads (§1, §2)

    /// Discretion bench (2026-10-01, Mac, `say`; not glasses): the macOS Whisper voice at -42 dBFS
    /// RMS was never detected with near_field noise reduction at threshold 0.5, 0.3 or 0.2; without
    /// noise reduction it was detected but split into 2-3 turns at 300 ms silence; threshold 0.3,
    /// no noise reduction and 700 ms silence heard both whispers as one turn each with complete
    /// transcripts and no false start on a -62 dBFS noise floor (n = 2 whispers, 2 soft, 1 normal).
    /// Cost: about 400 ms later end of turn. Background noise in a real street is unmeasured. [HW]
    static let whisperThreshold = 0.3
    static let whisperSilenceMs = 700

    /// `audio.input.turn_detection` for the current preset, optionally in whisper form. A whole
    /// object is always sent (whether a partial update merges is not verified).
    static func turnDetection(preset: VADPreset, whisper: Bool, interruptResponse: Bool) -> JSONValue {
        guard whisper else { return preset.turnDetection(createResponse: true, interruptResponse: interruptResponse) }
        return [
            "type": "server_vad",
            "threshold": .double(whisperThreshold),
            "prefix_padding_ms": 300,
            "silence_duration_ms": .int(whisperSilenceMs),
            "create_response": true,
            "interrupt_response": .bool(interruptResponse),
        ]
    }

    /// The session fields the phone changes for discretion. `output_modalities` is documented on
    /// the Realtime session: ["text"] gives text-only replies; text and audio cannot be combined
    /// (raw/client_secrets-create.md). `noise_reduction: null` turns it off (same reference).
    static func sessionFields(quiet: Bool, whisper: Bool, preset: VADPreset, halfDuplex: Bool) -> [String: JSONValue] {
        let noise: JSONValue = whisper ? .null : ["type": "near_field"]
        return [
            "output_modalities": [quiet ? "text" : "audio"],
            "audio": ["input": [
                "noise_reduction": noise,
                "turn_detection": turnDetection(preset: preset, whisper: whisper, interruptResponse: !halfDuplex),
            ]],
        ]
    }

    // MARK: Voice "go quiet" (§1)

    /// How far a voice "go quiet" reaches. Unaddressed speech (a bystander, or the wearer talking
    /// to someone) may still make Aster quieter, as Stop and Pause may, but only for this session:
    /// it never changes the saved setting and never brings back a lens the wearer hid (review fix).
    enum GoQuietScope: Equatable, Sendable { case saved, sessionOnly }

    static func goQuietScope(addressed: Bool, text: String) -> GoQuietScope {
        addressed || AddressingPolicy.containsName(text) ? .saved : .sessionOnly
    }

    // MARK: Context lines (§8.6)

    /// Self-contained, so a server whose pinned instructions predate `# Discretion` still works.
    static let quietContextLine = "Output: lens only (quiet). The user can't hear you: reply in 12 words or fewer, as lens text."
    static let privateAloudContextLine = "Private details: may be said aloud."

    static func contextLines(quiet: Bool, privateToLens: Bool) -> [String] {
        var lines: [String] = []
        if quiet { lines.append(quietContextLine) }
        if !privateToLens { lines.append(privateAloudContextLine) }
        return lines
    }
}

// MARK: - Quiet replies on the lens (§1)

enum QuietReply {
    enum Decision: Equatable, Sendable {
        case show(LensContent)
        case skip(String)
    }

    /// What to do with a completed text-only response.
    /// - `hadTool`: the response called a non-wait tool (its text is a preamble or a card companion).
    /// - `cardSentAt` / `turnStartedAt`: a card that went up during this wearer turn already answers.
    ///   That applies only to the wearer's own response (`wearerOrigin`): a phone-created response
    ///   (a search result, a failure line, a notice) is new content, so a hand-back card that went
    ///   up earlier in the same turn must not swallow it (review fix, 1 Oct).
    static func decide(text: String, status: String?, bargedIn: Bool, hadTool: Bool,
                       cardSentAt: Double?, turnStartedAt: Double?, wearerOrigin: Bool = true) -> Decision {
        guard status == "completed" else { return .skip("response_" + (status ?? "unknown")) }
        if bargedIn { return .skip("barged_in") }
        if hadTool { return .skip("tool_response") }
        if wearerOrigin, let sent = cardSentAt, let started = turnStartedAt, sent >= started { return .skip("card_answers") }
        guard let content = content(for: text) else { return .skip("empty") }
        return .show(content)
    }

    /// A K1 answer card from reply text: the first clause as the hero (<= 20), the rest in up to
    /// two lines (<= 26 each), cut at a word with `…`. nil when nothing is left after cleaning.
    static func content(for text: String) -> LensContent? {
        let clean = LensText.clean(text.replacingOccurrences(of: "\n", with: " "))
        guard !clean.isEmpty else { return nil }
        let (head, rest) = splitFirstClause(clean)
        var hero: String
        var remainder: String
        if LensText.visibleLength(head) <= LensBudget.title {
            hero = head
            remainder = rest
        } else {
            // A long first clause: as many whole words as fit the hero, the rest flows on.
            let words = clean.split(separator: " ").map(String.init)
            var kept: [String] = []
            for w in words {
                let candidate = (kept + [w]).joined(separator: " ")
                if LensText.visibleLength(candidate) > LensBudget.title { break }
                kept.append(w)
            }
            if kept.isEmpty { kept = [LensText.cutAtWord(words[0], limit: LensBudget.title).text] }
            hero = kept.joined(separator: " ")
            remainder = words.dropFirst(kept.count).joined(separator: " ")
        }
        hero = trimSeparators(hero)
        let lines = wrap(trimSeparators(remainder), width: LensBudget.line, maxLines: LensBudget.maxLines)
        guard !hero.isEmpty else { return nil }
        return .answer(hero: hero, lines: lines, provenance: nil)
    }

    /// "Canberra. It's the capital" -> ("Canberra", "It's the capital"); also splits at " · ",
    /// " - ", "; " and ": ". No split -> (text, "").
    static func splitFirstClause(_ text: String) -> (String, String) {
        let separators = [". ", " · ", " — ", " – ", " - ", "; ", ": ", "! ", "? "]
        var best: Range<String.Index>?
        for s in separators {
            if let r = text.range(of: s), best == nil || r.lowerBound < best!.lowerBound { best = r }
        }
        guard let r = best else { return (text, "") }
        var head = String(text[..<r.lowerBound])
        let tail = String(text[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        // Keep a question mark: "Want me to check?" must not read as a statement.
        if text[r].hasPrefix("?") { head += "?" }
        return (head.trimmingCharacters(in: .whitespaces), tail)
    }

    private static func trimSeparators(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        while let last = t.last, [".", ",", ";", ":", "·", "-", "–", "—"].contains(last) {
            t.removeLast()
            t = t.trimmingCharacters(in: .whitespaces)
        }
        return t
    }

    /// Word-wraps into at most `maxLines` lines of `width` visible characters; the last line ends
    /// with `…` when text was left over. A single over-long word is cut.
    static func wrap(_ text: String, width: Int, maxLines: Int) -> [String] {
        let words = text.split(separator: " ").map(String.init)
        guard !words.isEmpty, maxLines > 0 else { return [] }
        var lines: [String] = []
        var current = ""
        var index = 0
        while index < words.count {
            let w = words[index]
            let candidate = current.isEmpty ? w : current + " " + w
            if LensText.visibleLength(candidate) <= width {
                current = candidate
                index += 1
                continue
            }
            if current.isEmpty {
                // One word longer than the line.
                current = LensText.cutAtWord(w, limit: width).text
                index += 1
            }
            lines.append(current)
            current = ""
            if lines.count == maxLines { break }
        }
        if !current.isEmpty, lines.count < maxLines { lines.append(current) }
        let consumed = lines.joined(separator: " ").split(separator: " ").count
        if consumed < words.count, var last = lines.popLast() {
            // Room for the ellipsis on the last line.
            while LensText.visibleLength(last) + 1 > width, let space = last.lastIndex(of: " ") {
                last = String(last[..<space])
            }
            if LensText.visibleLength(last) + 1 > width { last = String(last.prefix(max(0, width - 1))) }
            lines.append(trimSeparators(last) + LensText.ellipsis)
        }
        return lines
    }
}

// MARK: - Soft-speech suggestion (§1)

/// Offers quiet once per wear after `turnsNeeded` consecutive addressed turns whose peak input
/// level stayed under `softPeak`. It never switches by itself. The level is WebRTC's local
/// `audioLevel` (0...1) through the glasses mic route; its gain is unknown [HW].
struct SoftSpeechMonitor: Equatable, Sendable {
    static let softPeak: Float = 0.05      // [HW] provisional
    static let turnsNeeded = 2

    private(set) var softStreak = 0
    private(set) var offeredThisWear = false
    /// Peak of the turn in progress (nil = no level seen yet).
    private(set) var turnPeak: Float?

    mutating func beginTurn() { turnPeak = nil }

    mutating func noteLevel(_ level: Float) {
        guard level.isFinite, level >= 0 else { return }
        turnPeak = max(turnPeak ?? 0, level)
    }

    /// Call once per addressed turn that Aster answered. Returns true when quiet should be offered now.
    mutating func endAddressedTurn(enabled: Bool, quietRequested: Bool) -> Bool {
        defer { turnPeak = nil }
        guard let peak = turnPeak, peak > 0 else { return false }   // no level evidence: no claim
        if peak < Self.softPeak { softStreak += 1 } else { softStreak = 0 }
        guard enabled, !quietRequested, !offeredThisWear, softStreak >= Self.turnsNeeded else { return false }
        offeredThisWear = true
        return true
    }

    mutating func resetWear() {
        softStreak = 0
        offeredThisWear = false
        turnPeak = nil
    }

    /// The suggestion card (app-owned): `Done` (focus, safe) and `Go quiet`.
    static let card = LensFrames.quietOffer
}

// MARK: - Private details on the lens (§3)

enum PrivateDelivery {
    /// The wearer's own words ask to hear it ("read it out", "say it out loud").
    ///
    /// Review fix (1 Oct): whole words only ("say items" is not "say it"), clause by clause, and a
    /// clause with a negation before the request ("don't say it out loud", "not aloud", "no need
    /// to read it out") never counts. "say it" / "say that" / "read it" / "speak it" count only at
    /// the end of a clause or before a word that keeps them a request ("say it again", "say that
    /// out loud"), so "they say that it's closed" does not. When in doubt the answer is false: the
    /// detail stays on the lens and the wearer can still ask.
    static func asksAloud(_ utterance: String?) -> Bool {
        guard let utterance else { return false }
        let clauses = utterance.components(separatedBy: CharacterSet(charactersIn: ",.;:!?\n—–"))
        return clauses.contains { clauseAsksAloud(VoiceCommandParser.normalise($0)) }
    }

    /// Phrases that may stand anywhere in a clause.
    private static let anywhere: [[String]] = [["out", "loud"], ["aloud"], ["read", "it", "to", "me"],
                                               ["read", "it", "out"], ["read", "that", "out"], ["tell", "me", "out", "loud"]]
    /// Phrases that count only at the end of a clause or before one of `continuations`.
    private static let anchored: [[String]] = [["say", "it"], ["say", "that"], ["speak", "it"], ["read", "it"], ["read", "that"]]
    private static let continuations: Set<String> = ["out", "aloud", "loud", "again", "please", "to", "for", "now", "back"]
    /// Any of these before the request in the same clause negates it.
    static let negations: Set<String> = ["don't", "dont", "not", "never", "without", "no", "doesn't",
                                         "shouldn't", "won't", "can't", "cannot", "mustn't", "stop", "avoid"]

    private static func clauseAsksAloud(_ normalised: String) -> Bool {
        let words = normalised.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return false }
        for start in words.indices {
            let rest = words[start...]
            var matched = anywhere.contains { rest.starts(with: $0) }
            if !matched {
                for p in anchored where rest.starts(with: p) {
                    let next = start + p.count
                    if next == words.count || continuations.contains(words[next]) { matched = true; break }
                }
            }
            guard matched else { continue }
            if words[..<start].contains(where: { negations.contains($0) }) { continue }
            return true
        }
        return false
    }

    /// The wearer's words for the turn in progress, or nil when the latest transcript belongs to
    /// another turn (review fix, 1 Oct). Input transcription is asynchronous: a recall can run
    /// before this turn's transcript lands, so the stored line may be the previous turn's, a late
    /// transcript of an earlier item or side talk. Typed / C2 lines carry no item id.
    static func currentTurnText(utterance: (text: String, at: Double, itemId: String?)?, turnStartedAt: Double?,
                                currentItemId: String?, sideTalkItemIds: [String]) -> String? {
        guard let u = utterance else { return nil }
        if let started = turnStartedAt, u.at < started { return nil }
        if let id = u.itemId {
            guard id == currentItemId, !sideTalkItemIds.contains(id) else { return nil }
        }
        return u.text
    }

    /// Spoken when a quiet answer could not reach the lens and the reply may hold a private detail
    /// (a recall this turn): never the detail itself (docs/DISCRETION_SPEC.md §3).
    static let fallbackAskLine = "I couldn't show it on the lens. Say it out loud?"

    /// Fields added to a `recall` result (a hint to the model; the card validator and the memory
    /// card's disclosure stay the enforcement for what the lens shows).
    static func recallHint(privateToLens: Bool, lensAvailable: Bool, wearerAskedAloud: Bool) -> [String: JSONValue] {
        if !privateToLens || wearerAskedAloud {
            return ["delivery": "aloud_ok"]
        }
        if !lensAvailable {
            return ["delivery": "ask_first",
                    "note": "Private: the lens is off. Ask \"Say it out loud?\" and wait for yes before saying it."]
        }
        let note = "Private: show it with show_card kind memory and its memory_ids. Say only that it's on the lens, "
            + "unless the wearer asks you to say it."
        return ["delivery": "lens_first", "note": .string(note)]
    }
}
