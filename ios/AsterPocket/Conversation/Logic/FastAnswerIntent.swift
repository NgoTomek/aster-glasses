// Wave 2 fast answers FA1-1 (docs/wave2/fast-answers-design.md §5.1 with critique A2, A3, A6, C and leave-now B).
// Owner: fast-answers.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). The lookup detector: is the wearer's line clearly a
// fresh-fact question ("how much is…", "what time does … close", "did Arsenal win…"), and if so, which words go to the
// speculative quick search? It reads the lists of FastAnswerRules.json, and runs in the order of the file's "_doc"
// block, which tools/fastbench/spec_replay.py (the Python port, R-I) follows too; tools/fixtures/fast_answer_cases.json
// pins both ports.
// - The private-data check reads the raw transcript, before normalising (A6): normalising erases "@", "+", dashes and
//   "£". Private words never leave the phone through this path.
// - The app parsers the pure file cannot own (voice commands, the phone's weather and time, calendar, leave, briefs)
//   are injected as closures (`Exclusions`), so these tests never depend on features that have not landed.
// - The query is his own words, cleaned: no rewriting (the server prompt reads natural questions). Over 60 characters
//   only the content words are kept, at most 12; still over 100 characters the line is skipped (A2).
// His words are never logged or stored by this file; reasons and cue groups are codes. Nothing here is
// hardware-verified.

import Foundation

enum FastAnswerIntent {
    enum Confidence: String, CaseIterable, Sendable { case medium, high }

    /// Why a line is not a speculative lookup. Logged as a code (fast_skip.reason), never with the line.
    enum Reason: String, CaseIterable, Sendable {
        case short, command
        case phoneIntent = "phone_intent"
        case calendar, leave, brief, errand, memory, personal, picture, look, record
        case sideTalk = "side_talk"
        case privateData = "private"
        case general, anaphora
        case noCue = "no_cue"
        case cancelled
        /// A2: still over 100 characters after the keyword cut.
        case long
    }

    enum Verdict: Equatable, Sendable {
        /// `query`: what the phone sends. `cues`: the matched cue groups, in the rules file's order.
        /// `compound`: two different cue groups joined by "and", "also", "plus" or "as well as".
        case lookup(Confidence, query: String, cues: [FastAnswerRules.CueGroup], compound: Bool)
        case skip(Reason)
    }

    /// App parsers the pure file cannot own, injected by the controller (FA1-6): `VoiceCommandParser.parse` →
    /// `.command`, `PhoneIntentCards.intent` → `.phoneIntent`, `CalendarVoice.parse` → `.calendar`, leave-now's
    /// `LeaveVoice.intent` → `.leave`, `BriefVoice.parse` / `DayBriefVoice.parse` → `.brief`. Each reads the raw
    /// transcript and returns a reason or nil; the first claim wins. A parser that has not landed is not injected.
    struct Exclusions: Sendable {
        var checks: [@Sendable (String) -> Reason?]

        init(_ checks: [@Sendable (String) -> Reason?] = []) { self.checks = checks }

        static let none = Exclusions()

        /// FA1-6: the exclusion list the controller injects is the phone-intent chain's claim query
        /// (`PhoneIntentChain.claimant`, the schedule's shared infra #5): would a voice command or a chain entry (the
        /// briefs, the calendar, capture, leave-now's trip ahead, the weather and time card) claim the line? The
        /// controller asks it once, on the same raw transcript it classifies, and its answer is step 4's reason.
        static func chain(_ claimant: PhoneIntentClaimant?) -> Exclusions {
            let reason = claimant.map(Reason.init(claimant:))
            return Exclusions([{ _ in reason }])
        }

        func claim(_ transcript: String) -> Reason? {
            for check in checks { if let reason = check(transcript) { return reason } }
            return nil
        }
    }

    /// FA1-6, strict mode ("Answer only when named"): the line names Aster (`AddressingPolicy.containsName`) or a misheard
    /// name voicebench logged (`name_variants`: "Astor", "Asder"; critique C), a word of the normal form split on anything
    /// but a-z, as the Python port's `contains_name`. "Disaster" and "Master" do not name her.
    static func namesAster(_ transcript: String, rules: FastAnswerRules) -> Bool {
        if AddressingPolicy.containsName(transcript) { return true }
        let letters: ClosedRange<Unicode.Scalar> = "a"..."z"
        return FastAnswerRules.normalForm(transcript).unicodeScalars.split { !letters.contains($0) }
            .contains { rules.nameVariants.contains(String($0)) }
    }

    // MARK: Classify

    /// The verdict for one wearer line (the server's final transcript, or a later engine's text), in the rules file's
    /// "_doc" order.
    static func classify(_ transcript: String, rules: FastAnswerRules, exclusions: Exclusions = .none) -> Verdict {
        let limits = rules.limits
        // 0. Private data, on the raw text (A6).
        if containsPrivateData(transcript, rules: rules) { return .skip(.privateData) }
        // 1. Normalise; strip the leading wake words and fillers, the trailing politeness and the name.
        let cleaned = cleaned(transcript, rules: rules)
        let text = cleaned.text
        let words = FastAnswerRules.words(text)
        // 2. A cancel tail.
        if rules.cancelTails.contains(where: { FastAnswerRules.ends(text, with: $0) }) { return .skip(.cancelled) }
        // 3. Too short.
        if words.count < limits.minWords { return .skip(.short) }
        // 4. The app parsers, on the raw text.
        if let reason = exclusions.claim(transcript) { return .skip(reason) }
        // 5. An errand for the cloud machine.
        if anyPhrase(rules.errandPhrases, in: text) { return .skip(.errand) }
        // 6. Another assistant's wake word, or someone else addressed (critique C).
        if cleaned.wakeWord || sideTalkShape(transcript, rules: rules) { return .skip(.sideTalk) }
        // 7. Other assistant requests.
        for (phrases, reason) in [(rules.memoryPhrases, Reason.memory), (rules.picturePhrases, .picture),
                                  (rules.lookPhrases, .look), (rules.recordPhrases, .record)]
            where anyPhrase(phrases, in: text) {
            return .skip(reason)
        }
        // 8. Cue groups: every phrase match with its word positions, plus "£" on the raw text (no position).
        let matches = cueMatches(words, rules: rules)
        var found = Set(matches.map(\.group))
        if rules.rawPriceCues.contains(where: { transcript.contains($0) }) { found.insert(.price) }
        let cues = FastAnswerRules.CueGroup.allCases.filter { found.contains($0) }
        // 9. No cue: a general-knowledge form, or nothing to look up.
        if cues.isEmpty { return .skip(anyPhrase(rules.generalForms, in: text) ? .general : .noCue) }
        // 10. "my", "our": context the phone never sends (A3).
        if words.contains(where: { rules.personalWords.contains($0) }) { return .skip(.personal) }
        // 11. Anaphora: few content words and "it", "that", "there"…
        let queryWords = FastAnswerRules.words(stripRequest(text, rules: rules))
        let content = queryWords.filter { !rules.stopwords.contains($0) }.count
        if isAnaphora(queryWords, content: content, rules: rules) { return .skip(.anaphora) }
        // 12. Confidence.
        let question = rules.questionStarts.contains(words[0])
            || rules.requestPhrases.contains(where: { FastAnswerRules.starts(text, with: $0) })
        let confidence: Confidence
        if question && content >= limits.highMinContent {
            confidence = .high
        } else if question || content >= limits.mediumMinContent {
            confidence = .medium
        } else {
            return .skip(.noCue)
        }
        // 13. The query (A2).
        let cut = queryCut(text, rules: rules)
        guard let query = cut.query else { return .skip(.short) }
        if cut.tooLong { return .skip(.long) }
        return .lookup(confidence, query: query, cues: cues, compound: isCompound(words, matches, rules: rules))
    }

    /// The query sent to the server: his words after step 1, minus leading request phrases; over 60 characters only
    /// the content words, in order, at most 12 (A2); capped at 160 characters on a word boundary. nil when nothing is
    /// left, or when the keyword cut is still over 100 characters (the detector skips it as `long`).
    static func query(from transcript: String, rules: FastAnswerRules) -> String? {
        let cut = queryCut(cleaned(transcript, rules: rules).text, rules: rules)
        return cut.tooLong ? nil : cut.query
    }

    /// A6, on the raw transcript: an email address (written or spoken), a card-like number (13-19 digits across
    /// single spaces or dashes), a phone number (10 or more digits starting with + or 0), 6 or more digits in a row,
    /// or a private keyword ("password", "PIN", "code is"…).
    static func containsPrivateData(_ text: String, rules: FastAnswerRules) -> Bool {
        let patterns = rules.patterns
        let limits = rules.limits
        if patterns.email.firstMatch(in: text) != nil { return true }
        let normal = FastAnswerRules.normalForm(text)
        if patterns.spokenEmail.firstMatch(in: normal) != nil { return true }
        for run in patterns.digitRun.matches(in: text) {
            let raw = text[run.range]
            let digits = raw.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }
            if digits.count >= limits.cardMinDigits && digits.count <= limits.cardMaxDigits { return true }
            if (raw.hasPrefix("+") || digits.first == "0") && digits.count >= limits.phoneMinDigits { return true }
        }
        if rules.privateDigitRun.firstMatch(in: text) != nil { return true }
        return anyPhrase(rules.privateKeywords, in: normal)
    }

    // MARK: Steps (the speculative match reuses step 1 and the query cut)

    /// Step 1: the normal form without leading wake words, fillers and acknowledgements (longest first, repeated),
    /// trailing politeness (longest first, repeated) and the name wherever it is. `wakeWord`: another assistant's
    /// wake word started the line (checked before each leading strip, so "hey siri" counts after "hey" goes).
    static func cleaned(_ transcript: String, rules: FastAnswerRules) -> (text: String, wakeWord: Bool) {
        var text = FastAnswerRules.normalForm(transcript)
        var wakeWord = false
        while true {
            if rules.assistantWakeWords.contains(where: { FastAnswerRules.starts(text, with: $0) }) { wakeWord = true }
            guard let lead = rules.leading.first(where: { FastAnswerRules.starts(text, with: $0) }) else { break }
            text = String(text.dropFirst(lead.count)).trimmingCharacters(in: .whitespaces)
        }
        while let tail = rules.trailing.first(where: { FastAnswerRules.ends(text, with: $0) }) {
            text = String(text.dropLast(tail.count)).trimmingCharacters(in: .whitespaces)
        }
        let kept = FastAnswerRules.words(text).filter { !rules.nameTokens.contains($0) }
        return (kept.joined(separator: " "), wakeWord)
    }

    /// The step-1 text minus leading request phrases ("can you check", "do you know"), repeated, longest first.
    static func stripRequest(_ text: String, rules: FastAnswerRules) -> String {
        var text = text
        while let phrase = rules.requestPhrases.first(where: { FastAnswerRules.starts(text, with: $0) }) {
            text = String(text.dropFirst(phrase.count)).trimmingCharacters(in: .whitespaces)
        }
        return text
    }

    /// Step 13 on the step-1 text. `tooLong`: still over `skip_over_chars` after the keyword cut (A2); the query is
    /// returned anyway. Lengths count Unicode scalars, as the Python port's `len` does.
    static func queryCut(_ text: String, rules: FastAnswerRules) -> (query: String?, tooLong: Bool) {
        let limits = rules.limits
        var query = stripRequest(text, rules: rules)
        if length(query) > limits.keywordOverChars {
            query = FastAnswerRules.words(query).filter { !rules.stopwords.contains($0) }
                .prefix(limits.keywordMaxWords).joined(separator: " ")
            if length(query) > limits.skipOverChars { return (query, true) }
        }
        if length(query) > limits.queryMaxChars {
            var kept: [String] = []
            for word in FastAnswerRules.words(query) {
                if length((kept + [word]).joined(separator: " ")) > limits.queryMaxChars { break }
                kept.append(word)
            }
            query = kept.joined(separator: " ")
        }
        return (query.isEmpty ? nil : query, false)
    }

    // MARK: Private

    private struct CueMatch {
        let group: FastAnswerRules.CueGroup
        let start: Int
        let end: Int
    }

    private static func length(_ text: String) -> Int { text.unicodeScalars.count }

    private static func anyPhrase(_ phrases: [String], in text: String) -> Bool {
        phrases.contains { FastAnswerRules.contains($0, inNormalised: text) }
    }

    /// A person's name: listed in person_names and not a brand. Any other capitalised word ("Cool", "Great", or
    /// "Master", a mishearing of "Aster") is not one.
    private static func isPerson(_ word: String, rules: FastAnswerRules) -> Bool {
        let w = FastAnswerRules.normalForm(word)
        return rules.personNames.contains(w) && !rules.possessiveBrands.contains(w)
    }

    /// Critique C, on the raw text (the server transcript keeps capitals): "hey Sam", a leading "Sam," and a person's
    /// possessive ("Sarah's flight"). Brands and "St John's" are not people.
    private static func sideTalkShape(_ raw: String, rules: FastAnswerRules) -> Bool {
        let patterns = rules.patterns
        if let m = patterns.greetingName.firstMatch(in: raw), let greeting = m.group(1), let name = m.group(2),
           rules.greetingWords.contains(FastAnswerRules.normalForm(greeting)), isPerson(name, rules: rules) {
            return true
        }
        if let m = patterns.leadingName.firstMatch(in: raw), let name = m.group(1), isPerson(name, rules: rules) {
            return true
        }
        for m in patterns.possessive.matches(in: raw) {
            guard let name = m.group(1), isPerson(name, rules: rules) else { continue }
            if let before = raw[..<m.range.lowerBound].split(whereSeparator: \.isWhitespace).last,
               rules.placePrefixes.contains(FastAnswerRules.normalForm(String(before))) {
                continue
            }
            return true
        }
        return false
    }

    private static func cueMatches(_ words: [String], rules: FastAnswerRules) -> [CueMatch] {
        rules.cuePhrases.flatMap { phrase in
            FastAnswerRules.positions(of: phrase.words, in: words).map {
                CueMatch(group: phrase.group, start: $0, end: $0 + phrase.words.count)
            }
        }
    }

    /// Two matches of different groups with a joiner between them (the first ends before it, the second starts
    /// after it).
    private static func isCompound(_ words: [String], _ matches: [CueMatch], rules: FastAnswerRules) -> Bool {
        let joins = rules.compoundJoiners.flatMap { joiner -> [(Int, Int)] in
            let joinerWords = FastAnswerRules.words(joiner)
            return FastAnswerRules.positions(of: joinerWords, in: words).map { ($0, $0 + joinerWords.count) }
        }
        return matches.contains { first in
            matches.contains { second in
                first.group != second.group && joins.contains { first.end <= $0.0 && $0.1 <= second.start }
            }
        }
    }

    /// At most `anaphora_max_content` content words and an anaphora word; "there" right after a form of "be" is
    /// existential ("is there a …"), not anaphora.
    private static func isAnaphora(_ words: [String], content: Int, rules: FastAnswerRules) -> Bool {
        guard content <= rules.limits.anaphoraMaxContent else { return false }
        for (i, word) in words.enumerated() where rules.anaphoraWords.contains(word) {
            if word == "there", i > 0, rules.existentialBe.contains(words[i - 1]) { continue }
            return true
        }
        return false
    }
}

extension FastAnswerIntent.Reason {
    /// FA1-6: the detector's code for a claim of the phone-intent chain's claim query. A voice command → command; the
    /// meeting brief and the day brief → brief; the calendar → calendar; capture → command (its asks are actions the phone
    /// takes; W2 capture C10's slot claims his phrase only while Add from camera is on); leave-now's question about the
    /// trip ahead → leave; the weather and time card → phone_intent.
    init(claimant: PhoneIntentClaimant) {
        switch claimant {
        case .voiceCommand: self = .command
        case .entry(.meetingBrief), .entry(.dayBrief): self = .brief
        case .entry(.calendar): self = .calendar
        case .entry(.capture): self = .command
        case .entry(.leave): self = .leave
        case .entry(.phoneIntentCard): self = .phoneIntent
        }
    }
}
