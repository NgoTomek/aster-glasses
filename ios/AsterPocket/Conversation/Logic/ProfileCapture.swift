// Patch M2 C13 (founder item b; audit voice V7). Owner: C.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). The wearer's name is caught on the phone
// from their own transcript and saved to the Settings profile, instead of relying on the model's memory
// tools (8ce8e89e 02:39:42: a one-word name answer was "your name now" and was then dropped on grounding).
// - "my name is X", "call me X", "my name's X": always.
// - "I'm X", "it's X" or a bare "X": only right after Aster asked for the name (within 60 s), so
//   "I'm tired" or "Leeds" never becomes a name.
// `wholeUtterance` is true when the sentence was only the name statement: then the phone answers
// "Got it, X." itself; otherwise the name is saved silently and the model answers the rest.
// Nothing here is hardware-verified; names are never logged (ProbeLog gets `profile_saved` only).

import Foundation

enum ProfileCapture {
    struct Capture: Equatable, Sendable {
        let name: String
        /// The utterance was only the name statement (the phone may answer it).
        let wholeUtterance: Bool
    }

    /// How long after Aster's name question a bare answer counts. [M]
    static let questionWindow: Double = 60
    static let maxNameWords = 3

    /// Words that are never a name ("I'm fine", "it's here", "call me back").
    static let notNames: Set<String> = [
        "not", "sure", "fine", "good", "great", "okay", "ok", "here", "there", "back", "done", "ready", "busy", "tired",
        "going", "just", "so", "a", "an", "the", "what", "why", "how", "no", "yes", "yeah", "sorry", "glad", "happy",
        "home", "at", "in", "on", "from", "looking", "trying", "asking", "driving", "walking", "talking",
        "listening", "aster", "you", "it", "that", "this", "later", "now", "tomorrow", "today", "hungry", "cold",
        "hot", "late", "early", "out", "off", "up", "down", "lost", "well", "alright", "right", "nobody", "someone",
        "me", "my", "i", "is", "and", "but", "to", "for", "with", "please", "thanks", "thank", "again", "anything",
        "something", "nothing", "everything", "bored", "confused", "free", "around", "about",
        // Patch M2 review: commands, filler and idioms are never a name ("never mind", "stop", "call me crazy").
        "never", "mind", "nevermind", "stop", "cancel", "wait", "hold", "sec", "second", "minute", "moment", "bye",
        "goodbye", "maybe", "crazy", "kidding", "joking", "pause", "quiet", "enough", "whatever", "hmm", "hm", "mm",
        "sir", "madam", "mate", "boss", "dude", "buddy", "anytime", "whenever", "old", "fashioned", "silly", "stupid",
        "skip", "forget", "repeat", "continue", "louder", "softer", "slower", "faster", "record", "recording",
    ]

    /// The prefixes that always state the name, longest first.
    static let statedPrefixes: [[String]] = [
        ["you", "can", "call", "me"], ["please", "call", "me"], ["just", "call", "me"], ["my", "name", "is"],
        ["my", "names"], ["my", "name's"], ["the", "name", "is"], ["call", "me"], ["i", "go", "by"],
    ]
    /// The prefixes that state the name only as an answer to Aster's question.
    static let answerPrefixes: [[String]] = [["i", "am"], ["i'm"], ["im"], ["it's"], ["its"], ["it", "is"], ["it's", "just"]]

    static let leadWords: Set<String> = ["aster", "hey", "ok", "okay", "well", "so", "oh", "um", "uh", "yeah", "yes", "sure"]
    static let trailWords: Set<String> = ["please", "thanks", "thank", "you", "aster", "by", "the", "way"]

    /// Aster asked for the wearer's name ("What should I call you?", "What's your name?").
    static func isNameQuestion(_ asterLine: String) -> Bool {
        let t = VoiceCommandParser.normalise(asterLine)
        guard asterLine.contains("?") else { return false }
        return t.contains("your name") || t.contains("call you") || t.contains("who am i speaking")
            || t.contains("who am i talking")
    }

    /// The name the wearer stated, if any. `afterNameQuestion`: Aster asked for the name within the window.
    static func capture(_ transcript: String, afterNameQuestion: Bool) -> Capture? {
        // Patch M2 review: a voice command ("never mind", "stop", "Aster, record") is never a name answer.
        if VoiceCommandParser.parse(transcript) != nil { return nil }
        // Original-case words with their lowercase, apostrophe-straightened match form, and whether a
        // sentence break follows them ("My name is Tom. What's the weather?" ends the name at "Tom").
        let set = CharacterSet.letters.union(CharacterSet(charactersIn: "'-")).inverted
        var words: [(raw: String, key: String, breakAfter: Bool)] = transcript.replacingOccurrences(of: "\u{2019}", with: "'")
            .split(whereSeparator: { $0.isWhitespace }).compactMap { piece in
                let w = String(piece)
                let raw = w.trimmingCharacters(in: set)
                guard !raw.isEmpty else { return nil }
                let breakAfter = w.last.map { ".,?!;:".contains($0) } ?? false
                return (raw, raw.lowercased(), breakAfter)
            }
        while let first = words.first, leadWords.contains(first.key) { words.removeFirst() }
        guard !words.isEmpty else { return nil }
        let keys = words.map(\.key)
        var prefixLength: Int?
        for p in statedPrefixes where keys.starts(with: p) { prefixLength = p.count; break }
        if prefixLength == nil, afterNameQuestion {
            for p in answerPrefixes.sorted(by: { $0.count > $1.count }) where keys.starts(with: p) { prefixLength = p.count; break }
            // A bare answer: the whole utterance is 1-2 name words.
            if prefixLength == nil, words.count <= 2 { prefixLength = 0 }
        }
        guard let start = prefixLength, start < words.count else { return nil }
        var rest = Array(words[start...])
        var name: [(raw: String, key: String, breakAfter: Bool)] = []
        for w in rest {
            if w.key == "and" || w.key == "but" { break }
            name.append(w)
            if w.breakAfter { break }
        }
        let consumed = name.count
        while let last = name.last, trailWords.contains(last.key) { name.removeLast() }
        guard (1...maxNameWords).contains(name.count),
              name.allSatisfy({ !notNames.contains($0.key) && $0.raw.allSatisfy { $0.isLetter || $0 == "'" || $0 == "-" } }),
              name.allSatisfy({ $0.raw.count >= 2 })
        else { return nil }
        rest.removeFirst(consumed)
        let whole = rest.allSatisfy { trailWords.contains($0.key) }
        let shown = name.map { w -> String in
            guard let first = w.raw.first, first.isLowercase else { return w.raw }
            return first.uppercased() + w.raw.dropFirst()
        }.joined(separator: " ")
        return Capture(name: shown, wholeUtterance: whole)
    }

    /// Patch M2 review: whether a capture may be saved over the profile's current name. A statement inside a longer
    /// sentence ("call me Tom, but...") never replaces a name already saved; only a sentence that was just the
    /// name does (the wearer is clearly correcting it).
    static func mayOverwrite(_ capture: Capture, existing: String?) -> Bool {
        guard let existing, !existing.isEmpty else { return true }
        return capture.wholeUtterance || existing == capture.name
    }

    /// The phone's one line after a whole-utterance name statement.
    static func acknowledgement(_ name: String) -> String { "Got it, \(name)." }
}
