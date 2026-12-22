// Memory rules (MEMORY_SPEC §2.4 sealing + private, §5.4 subject + conflicts, §6.2 ranker,
// §8 time, §4.1 short ids). Signatures: coordinator (frozen). Bodies: M1, except `MemoryShortIds`
// (implemented by the coordinator because M2 depends on it from day one).
// Pure (Foundation only). Tests: `ios/AsterPocketTests/MemoryCore*Tests.swift` (M1).
// Every rule here is a phone heuristic on English text; none has been measured on real notes
// (M3/M4 [M]). Nothing logs text.

import Foundation

// MARK: - Sealing and private classification (§2.4, D4 founder 1 Oct: credentials + account numbers only)

enum MemorySealer {
    /// Sealed spans by rule: `S-code` (token run after code/PIN/password/passcode/combination/wifi
    /// password/passphrase/alarm code/door code/entry code, to a comma or full stop),
    /// `S-account` (6+ digit run, spaces/dashes allowed, not a date or time; spans after account,
    /// sort code, card, IBAN, NHS number, passport number, national insurance, policy number,
    /// reference), `S-asked` (whole text when the wearer asked for it to be private).
    /// "Locker 108", room, table, desk and flat numbers are NOT sealed.
    static func seal(_ text: String, askedPrivate: Bool) -> [SealedSpan] {
        let length = text.count
        guard length > 0 else { return [] }
        if askedPrivate { return [SealedSpan(start: 0, end: length, rule: "S-asked")] }
        var spans: [SealedSpan] = []
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        // Trigger words: the value after them, to a comma or full stop.
        for match in triggerRegex.matches(in: text, range: full) {
            guard let range = Range(match.range, in: text) else { continue }
            let trigger = text[range].lowercased()
            let rule = accountTriggers.contains(where: { trigger.hasPrefix($0) }) ? "S-account" : "S-code"
            if let span = valueSpan(in: text, after: range.upperBound, rule: rule) { spans.append(span) }
        }
        // Long digit runs that are not dates.
        for match in digitRunRegex.matches(in: text, range: full) {
            guard let range = Range(match.range, in: text), !looksLikeDate(String(text[range])) else { continue }
            spans.append(SealedSpan(start: text.distance(from: text.startIndex, to: range.lowerBound),
                                    end: text.distance(from: text.startIndex, to: range.upperBound), rule: "S-account"))
        }
        return merged(spans)
    }

    /// Private (lens-first, pointer-only unprompted): any sealed span, addresses / phone numbers
    /// (NSDataDetector), health words, money amounts, a person's health/money/address. The
    /// model's hint may raise it, never lower it.
    static func isPrivate(_ text: String, spans: [SealedSpan], privateHint: Bool, personLinked: Bool) -> Bool {
        if !spans.isEmpty || privateHint { return true }
        if mentionsHealth(text) || mentionsMoney(text) || mentionsAddressOrPhone(text) { return true }
        if personLinked, contains(personAddressRegex, text) { return true }
        return false
    }

    /// Health / money / codes / account numbers / facts about another person: never offered (§5.5).
    static func isNeverOffered(_ text: String, spans: [SealedSpan], personLinked: Bool) -> Bool {
        if !spans.isEmpty || personLinked { return true }
        if mentionsHealth(text) || mentionsMoney(text) { return true }
        if contains(triggerRegex, text) { return true }
        return mentionsAnotherPerson(text)
    }

    // MARK: Helpers (internal so the tests and the vault can use them)

    static let accountTriggers = ["account", "sort code", "card", "iban", "nhs number", "passport number",
                                  "national insurance", "policy number", "reference",
                                  // Patch M5 (SPEC §7): identifiers printed on imported documents.
                                  "student", "candidate number", "employee number"]

    /// Patch M5 (SPEC §7): sealing for IMPORTED text only (document text parts, page text, imported facts). The usual
    /// rules, plus any standalone 7-10 digit run alone on its line or OCR box (Vision splits "Student no." from the
    /// number). Times, dates with separators and room numbers are unaffected (they hold separators or letters).
    static func sealImported(_ text: String) -> [SealedSpan] {
        var spans = seal(text, askedPrivate: false)
        var offset = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let chars = Array(line)
            var lo = 0, hi = chars.count
            while lo < hi, chars[lo].isWhitespace { lo += 1 }
            while hi > lo, chars[hi - 1].isWhitespace { hi -= 1 }
            let body = chars[lo..<hi]
            if (7...10).contains(body.count), body.allSatisfy({ $0.isASCII && $0.isNumber }) {
                spans.append(SealedSpan(start: offset + lo, end: offset + hi, rule: "S-account"))
            }
            offset += chars.count + 1
        }
        return merged(spans)
    }

    /// Masked copy of imported text (what may leave the phone: request `text` parts, `notes`, results).
    static func maskImported(_ text: String) -> String { MemoryMasking.masked(text, spans: sealImported(text)) }

    private static let triggerRegex = try! NSRegularExpression(pattern: #"""
        \b(?:wi-?fi password|alarm code|door code|entry code|sort code|nhs number|passport number|\
        student (?:number|no|id)|candidate number|employee number|\
        national insurance(?: number)?|policy number|passphrase|passcode|password|combination|code|pin|\
        account(?: number)?|card(?: number)?|iban|reference)\b
        """#.replacingOccurrences(of: "\\\n", with: "").replacingOccurrences(of: "\n", with: ""),
        options: [.caseInsensitive])

    private static let digitRunRegex = try! NSRegularExpression(pattern: #"(?<![0-9A-Za-z])\d(?:[ \-]?\d){5,}(?![0-9A-Za-z])"#)

    /// Words that may sit between a trigger and its value ("code is 4471", "account ends in 3301").
    private static let connectors: Set<String> = ["is", "was", "are", "now", "number", "no", "ends", "ending", "in", "of"]
    /// A value starting with one of these is a description, not a credential ("password is on a sticker").
    private static let notAValue: Set<String> = [
        "on", "in", "under", "at", "with", "the", "a", "an", "my", "your", "his", "her", "their", "our", "written",
        "stored", "kept", "same", "due", "from", "for", "to", "by", "near", "behind", "inside", "taped", "stuck",
        "somewhere", "not", "also", "and", "or", "it", "that", "this", "there", "here", "what", "which", "who",
        "into", "about", "when", "where", "if", "but", "so", "as", "than", "please", "reset", "changed", "expired",
    ]

    /// A trigger followed directly by one of these is qualified ("wifi password AT HOME is …", "PIN FOR
    /// the bike lock is …"): the value is the one after the clause's own "is"/"was"/":" (Patch A2
    /// coordinator fix for the sealer gap X1 reported; automatic extraction made it reachable).
    private static let qualifiers: Set<String> = ["at", "for", "on", "of", "to", "in", "from", "with", "behind", "inside"]
    private static let qualifiedLookahead = 80

    private static func valueSpan(in text: String, after start: String.Index, rule: String) -> SealedSpan? {
        valueSpan(in: text, from: text.distance(from: text.startIndex, to: start), rule: rule, qualified: false)
    }

    private static func valueSpan(in text: String, from startOffset: Int, rule: String, qualified: Bool) -> SealedSpan? {
        let chars = Array(text)
        var i = startOffset
        var skippedConnector = false
        // Skip connectors and punctuation such as ":" or "=".
        while i < chars.count {
            while i < chars.count, chars[i].isWhitespace { i += 1 }
            guard i < chars.count else { break }
            if [":", "=", "#"].contains(chars[i]) { i += 1; continue }
            if ["-", "–"].contains(chars[i]), i + 1 < chars.count, chars[i + 1].isWhitespace { i += 1; continue }
            var j = i
            while j < chars.count, chars[j].isLetter { j += 1 }
            let word = String(chars[i..<j]).lowercased()
            if j > i, connectors.contains(word), j < chars.count, chars[j].isWhitespace || chars[j] == ":" {
                i = j
                skippedConnector = true
                continue
            }
            break
        }
        guard i < chars.count else { return nil }
        var end = i
        while end < chars.count {
            let c = chars[end]
            if c == "," || c == ";" || c == "\n" { break }
            if c == "." {
                let next = end + 1 < chars.count ? chars[end + 1] : " "
                if !(next.isLetter || next.isNumber) { break }
            }
            end += 1
        }
        while end > i, chars[end - 1].isWhitespace { end -= 1 }
        guard end > i else { return nil }
        let firstWord = String(chars[i..<end].prefix { $0.isLetter }).lowercased()
        if notAValue.contains(firstWord) {
            // Only a trigger directly followed by a qualifier looks further, once ("password is on a
            // sticker" skipped "is" first and stays unsealed).
            guard !qualified, !skippedConnector, qualifiers.contains(firstWord) else { return nil }
            let limit = min(end, i + qualifiedLookahead)
            var k = i + firstWord.count
            while k < limit {
                if chars[k] == ":" || chars[k] == "=" {
                    return valueSpan(in: text, from: k, rule: rule, qualified: true)
                }
                if chars[k].isWhitespace {
                    var w = k + 1
                    while w < chars.count, chars[w].isLetter { w += 1 }
                    let word = String(chars[(k + 1)..<w]).lowercased()
                    if ["is", "was", "are"].contains(word), w < chars.count, chars[w].isWhitespace || chars[w] == ":" {
                        return valueSpan(in: text, from: k + 1, rule: rule, qualified: true)
                    }
                }
                k += 1
            }
            return nil
        }
        return SealedSpan(start: i, end: end, rule: rule)
    }

    /// "1 10 2026", "2026-10-01", "01/10/26", "20261001" are dates; "20-45-77" is not.
    static func looksLikeDate(_ run: String) -> Bool {
        let groups = run.split(whereSeparator: { $0 == " " || $0 == "-" }).map(String.init)
        func valid(day: Int, month: Int) -> Bool { (1...31).contains(day) && (1...12).contains(month) }
        if groups.count == 3, let a = Int(groups[0]), let b = Int(groups[1]), let c = Int(groups[2]) {
            if groups[0].count == 4 { return valid(day: c, month: b) }
            if groups[2].count == 4 || groups[2].count == 2 { return valid(day: a, month: b) || valid(day: b, month: a) }
            return false
        }
        if groups.count == 1, run.count == 8, let y = Int(run.prefix(4)), let m = Int(run.dropFirst(4).prefix(2)),
           let d = Int(run.suffix(2)) {
            return (1900...2100).contains(y) && valid(day: d, month: m)
        }
        return false
    }

    private static func merged(_ spans: [SealedSpan]) -> [SealedSpan] {
        let sorted = spans.sorted { $0.start != $1.start ? $0.start < $1.start : $0.end > $1.end }
        var out: [SealedSpan] = []
        for span in sorted {
            if let last = out.last, span.start <= last.end {
                out[out.count - 1] = SealedSpan(start: last.start, end: max(last.end, span.end), rule: last.rule)
            } else {
                out.append(span)
            }
        }
        return out
    }

    private static let healthRegex = try! NSRegularExpression(pattern: #"""
        \b(?:allerg\w*|medicat\w*|medicine\w*|dose|doses|dosage|diagnos\w*|condition|pregnan\w*|antibiotic\w*|\
        prescri\w*|therap\w*|insulin|inhaler|symptom\w*|surgery|hospital|gp|doctor|dentist|clinic|blood pressure|\
        mental health|depress\w*|anxiety|penicillin|asthma|diabet\w*|pills?|tablets?|vaccin\w*|physio\w*)\b
        """#.replacingOccurrences(of: "\\\n", with: "").replacingOccurrences(of: "\n", with: ""), options: [.caseInsensitive])

    private static let moneyRegex = try! NSRegularExpression(pattern: #"""
        (?:[£$€]\s?\d)|\b\d+(?:[.,]\d{1,2})?\s?(?:pounds|quid|dollars|euros|gbp|usd|eur)\b|\
        \b(?:owe|owes|owed|salary|debt|loan|overdraft|mortgage|paid me|pay me back)\b
        """#.replacingOccurrences(of: "\\\n", with: "").replacingOccurrences(of: "\n", with: ""), options: [.caseInsensitive])

    private static let addressRegex = try! NSRegularExpression(pattern: #"""
        \b\d+[A-Za-z]?,?\s+(?:[A-Z][a-z]+\s+){1,3}(?:Street|St|Road|Rd|Square|Lane|Ln|Avenue|Ave|Close|Way|Drive|\
        Place|Crescent|Terrace|Gardens|Grove|Court|Row|Hill|Mews|Walk)\b|\bflat\s+\d+[A-Za-z]?\b|\
        \b[A-Z]{1,2}\d[A-Z\d]?\s*\d[A-Z]{2}\b
        """#.replacingOccurrences(of: "\\\n", with: "").replacingOccurrences(of: "\n", with: ""))

    private static let personAddressRegex = try! NSRegularExpression(
        pattern: #"\b(?:lives?|living|moved to|address|flat|house|home)\b"#, options: [.caseInsensitive])

    private static let anotherPersonRegex = try! NSRegularExpression(pattern: #"""
        \bmy (?:wife|husband|partner|brother|sister|mum|mom|mother|dad|father|son|daughter|friend|boss|manager|\
        colleague|neighbour|neighbor|girlfriend|boyfriend|grandma|gran|grandad|grandpa|aunt|uncle|cousin|nephew|\
        niece|kids?|child|children|flatmate|housemate)\b
        """#.replacingOccurrences(of: "\\\n", with: "").replacingOccurrences(of: "\n", with: ""), options: [.caseInsensitive])

    private static let possessiveNameRegex = try! NSRegularExpression(pattern: #"\b([A-Z][a-z]+(?: [A-Z][a-z]+)?)(?:'s|\x{2019}s)\b"#)

    private static let detector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.address.rawValue | NSTextCheckingResult.CheckingType.phoneNumber.rawValue)

    static func mentionsHealth(_ text: String) -> Bool { contains(healthRegex, text) }
    static func mentionsMoney(_ text: String) -> Bool { contains(moneyRegex, text) }

    /// NSDataDetector address / phone number, plus UK street, flat and postcode patterns
    /// [M: UK formats unmeasured].
    static func mentionsAddressOrPhone(_ text: String) -> Bool {
        if contains(addressRegex, text) { return true }
        guard let detector else { return false }
        return detector.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    /// A fact about someone else ("Sam's flat", "my sister ..."): never offered (§5.5).
    static func mentionsAnotherPerson(_ text: String) -> Bool {
        if contains(anotherPersonRegex, text) { return true }
        return !MemoryPeople.possessiveNames(in: text).isEmpty
    }

    static func contains(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    static var possessiveName: NSRegularExpression { possessiveNameRegex }
}

// MARK: - People named in a fact (§9)

enum MemoryPeople {
    private static let notNames: Set<String> = [
        "I", "My", "The", "A", "An", "This", "That", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
        "Sunday", "January", "February", "March", "April", "May", "June", "July", "August", "September", "October",
        "November", "December", "Today", "Tomorrow", "Yesterday", "Office", "Work", "Home", "Gym", "Amazon", "Google",
        "Apple", "Aster", "Christmas", "Easter", "Remember", "Tell", "Save", "Note", "Keep", "Ask", "Call", "Text",
        "Email", "Message", "Find", "Show", "Is", "What", "When", "Where", "Who", "How",
    ]

    private static let relationRegex = try! NSRegularExpression(
        pattern: #"\bmy (?:friend|colleague|manager|boss|neighbour|neighbor|partner|flatmate) ([A-Z][a-z]+(?: [A-Z][a-z]+)?)\b"#)

    /// Capitalised names before "'s" ("Sam Patel's partner") or after "my friend / colleague /
    /// manager" (§9). Days, months and a few place words are skipped.
    static func possessiveNames(in text: String) -> [String] {
        var out: [String] = []
        let full = NSRange(location: 0, length: (text as NSString).length)
        for regex in [MemorySealer.possessiveName, relationRegex] {
            for match in regex.matches(in: text, range: full) where match.numberOfRanges > 1 {
                guard let range = Range(match.range(at: 1), in: text) else { continue }
                var name = String(text[range])
                let words = name.split(separator: " ").map(String.init)
                if let first = words.first, notNames.contains(first) {
                    guard words.count > 1 else { continue }
                    name = words.dropFirst().joined(separator: " ")
                }
                if notNames.contains(name) { continue }
                if !out.contains(name) { out.append(name) }
            }
        }
        return out
    }

    /// Known persons whose name or alias appears in `text` as whole words.
    static func mentioned(in text: String, persons: [MemoryPerson]) -> [MemoryPerson] {
        let padded = MemoryText.paddedPeopleQuery(text)
        var hits: [(MemoryPerson, Int)] = []
        for person in persons {
            let best = MemoryText.aliases(of: person).filter { padded.contains(" \($0) ") }.map(\.count).max()
            if let best { hits.append((person, best)) }
        }
        // A longer alias ("sam patel") beats a shorter shared one ("sam").
        guard let longest = hits.map(\.1).max() else { return [] }
        return hits.filter { $0.1 == longest }.map(\.0)
    }
}

// MARK: - Subject and conflicts (§5.4, D10)

enum MemoryConflicts {
    /// Phone-derived conflict key: head noun of the fact's subject ("locker", "car", "wifi:mum"),
    /// or `person:<uuid>:<attribute>` for a person-linked fact.
    static func subject(for text: String, kind: MemoryKind, personId: UUID?) -> String? {
        let low = text.lowercased()
        if let personId {
            let attribute = personAttributes.first { _, words in
                words.contains { low.range(of: "\\b\($0)\\b", options: .regularExpression) != nil }
            }?.0 ?? headNoun(of: text) ?? "note"
            return "person:\(personId.uuidString.lowercased()):\(attribute)"
        }
        if kind == .preference, let topic = MemoryText.topicsOf(text, kind: .preference).sorted().first {
            return "pref:\(topic)"
        }
        let words = MemoryText.tokens(text, keepStop: true)
        if let w = words.firstIndex(where: { $0 == "wifi" || $0 == "wi-fi" || $0 == "internet" }) {
            if let owner = MemoryPeople.possessiveNames(in: text).first {
                return "wifi:" + owner.lowercased()
            }
            let before = words[..<w].filter { !MemoryText.stopWords.contains($0) && !["guest", "the"].contains($0) }
            if let owner = before.last { return "wifi:" + owner }
            return "wifi"
        }
        return headNoun(of: text)
    }

    /// Same kind and subject with different numbers / names / places, or `replaces` names an
    /// existing id. The phone never merges text (P6).
    static func detect(_ proposed: MemoryRecord, among live: [MemoryRecord], replaces: UUID?, signalsChange: Bool) -> MemoryConflict? {
        let key = normalisedKey(proposed.text)
        if let replaces, let old = live.first(where: { $0.id == replaces }), old.id != proposed.id {
            return MemoryConflict(existingId: old.id, reason: reason(old: old, new: proposed, signalsChange: signalsChange))
        }
        guard let subject = proposed.subject else { return nil }
        let newValues = values(in: proposed.text)
        let candidates = live.filter { old in
            old.id != proposed.id && old.kind == proposed.kind && old.subject == subject
                && normalisedKey(old.text) != key && values(in: old.text) != newValues
        }
        guard let old = candidates.max(by: { $0.updatedAt < $1.updatedAt }) else { return nil }
        return MemoryConflict(existingId: old.id, reason: reason(old: old, new: proposed, signalsChange: signalsChange))
    }

    /// Lowercased, number words to digits, whitespace collapsed: the duplicate check key (§5.2 step 8).
    static func normalisedKey(_ text: String) -> String {
        let edge = CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "£$€#%"))
        var out: [String] = []
        var digitRun = ""
        func flush() {
            if !digitRun.isEmpty { out.append(digitRun); digitRun = "" }
        }
        for raw in text.lowercased().split(whereSeparator: { $0.isWhitespace }) {
            let word = String(raw).trimmingCharacters(in: edge)
            guard !word.isEmpty else { continue }
            if let digit = digitWords[word] {
                digitRun += digit
                continue
            }
            flush()
            if let tens = tensWords[word] { out.append(tens); continue }
            out.append(word)
        }
        flush()
        // "twenty two" -> "22": a tens word followed by a single digit.
        var merged: [String] = []
        for word in out {
            if let last = merged.last, last.count == 2, last.hasSuffix("0"), tensWords.values.contains(last),
               word.count == 1, word.allSatisfy(\.isNumber) {
                merged[merged.count - 1] = String(last.dropLast()) + word
            } else {
                merged.append(word)
            }
        }
        return merged.joined(separator: " ")
    }

    // MARK: Helpers

    /// "now", "actually", "changed", "moved", "new" (§5.4). M2 decides path A; this is the word check.
    static func signalsChange(_ text: String) -> Bool {
        let words = Set(text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        return !words.isDisjoint(with: ["now", "actually", "changed", "moved", "new", "instead", "updated"])
    }

    private static let personAttributes: [(String, [String])] = [
        ("address", ["lives", "live", "living", "moved", "address", "flat", "house", "home"]),
        ("birthday", ["birthday", "born"]),
        ("phone", ["number", "phone", "mobile"]),
        ("partner", ["partner", "wife", "husband", "girlfriend", "boyfriend"]),
        ("work", ["works", "work", "job", "manager", "boss", "office"]),
    ]

    private static let genericHeads: Set<String> = ["day", "number", "time", "date", "name", "code", "key", "reg"]
    private static let leadingVerbs: Set<String> = ["moved", "move", "new", "changed", "change", "updated", "remember", "note", "save"]

    /// The last content word before the predicate: "Gym locker is 108" -> "locker",
    /// "Car: level 3" -> "car", "Bin day is Thursday" -> "bin day".
    /// Crash fix (24 Oct): every index here is `text`'s own (the markers are matched in `text`, case-insensitively). A
    /// lowercased copy is not index-compatible: "İ" lowercases one UTF-8 byte longer ("i̇"), "ẞ" and the Kelvin sign
    /// shorter, so the cut ran past the end ("İstanbul flat" trapped) or landed early ("ẞ locker is 9" read "locke").
    static func headNoun(of text: String) -> String? {
        var prefix = text
        var cut = text.endIndex
        for marker in [":", ",", ";", " is ", " are ", " was ", " were ", " = ", " - ", " at ", " in ", " on ", " for "] {
            if let r = text.range(of: marker, options: .caseInsensitive), r.lowerBound < cut { cut = r.lowerBound }
        }
        if let digit = text.firstIndex(where: { $0.isNumber }), digit < cut { cut = digit }
        prefix = String(text[..<cut])
        let words = MemoryText.tokens(prefix).filter { !leadingVerbs.contains($0) && !$0.allSatisfy(\.isNumber) }
        guard let last = words.last else { return nil }
        if genericHeads.contains(last), words.count > 1 { return words[words.count - 2] + " " + last }
        return last
    }

    /// Numbers, codes and capitalised names: what makes two notes on one subject different.
    static func values(in text: String) -> Set<String> {
        var out = Set<String>()
        let words = text.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ";" || $0 == ":" })
        for (i, raw) in words.enumerated() {
            let word = String(raw).trimmingCharacters(in: CharacterSet(charactersIn: ".!?()\"'"))
            guard !word.isEmpty else { continue }
            if word.contains(where: \.isNumber) {
                out.insert(word.lowercased())
            } else if i > 0, let first = word.first, first.isUppercase, word != "I", !word.hasPrefix("I'") {
                out.insert(word.lowercased())
            }
        }
        return out
    }

    private static func reason(old: MemoryRecord, new: MemoryRecord, signalsChange: Bool) -> MemoryConflict.Reason {
        if old.hasSealedSpan, !new.hasSealedSpan { return .oldHeldMore(note: "Old note also had a code") }
        let oldNumbers = values(in: old.text).filter { $0.contains(where: \.isNumber) }
        let newNumbers = values(in: new.text).filter { $0.contains(where: \.isNumber) }
        if oldNumbers.count > newNumbers.count, newNumbers.isEmpty { return .oldHeldMore(note: "Old note also had a number") }
        return signalsChange ? .changeSignalled : .other
    }

    private static let digitWords: [String: String] = [
        "zero": "0", "oh": "0", "nought": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5",
        "six": "6", "seven": "7", "eight": "8", "nine": "9",
    ]
    private static let tensWords: [String: String] = [
        "ten": "10", "eleven": "11", "twelve": "12", "thirteen": "13", "fourteen": "14", "fifteen": "15",
        "sixteen": "16", "seventeen": "17", "eighteen": "18", "nineteen": "19", "twenty": "20", "thirty": "30",
        "forty": "40", "fifty": "50", "sixty": "60", "seventy": "70", "eighty": "80", "ninety": "90",
    ]
}

// MARK: - Time (§8, §10.2)

enum MemoryTimeParser {
    /// "yesterday", "this morning", "today", "last week", "last weekend" -> a window in `calendar`.
    static func window(in text: String, now: Date, calendar: Calendar) -> DateInterval? {
        MemoryText.timeWindow(text, now: now, calendar: calendar)
    }

    /// Expiry the wearer asked for: "for today"/"tonight" -> 04:00 next morning, "this week" ->
    /// Sunday 23:59, "until 6" -> as said, "24h", ISO 8601. A place with no phrase: 24 h.
    static func expiry(phrase: String?, kind: MemoryKind, now: Date, calendar: Calendar) -> Date? {
        let fallback: Date? = kind == .place ? now.addingTimeInterval(MemoryLimits.placeDefaultSeconds) : nil
        guard var p = phrase?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty else { return fallback }
        if let iso = parseISO(phrase!.trimmingCharacters(in: .whitespacesAndNewlines), calendar: calendar) {
            return iso > now ? iso : fallback
        }
        for lead in ["for ", "until ", "till ", "til ", "by ", "through "] where p.hasPrefix(lead) {
            p = String(p.dropFirst(lead.count))
        }
        let day0 = calendar.startOfDay(for: now)
        func at(_ hour: Int, _ minute: Int = 0, dayOffset: Int = 0) -> Date? {
            guard let day = calendar.date(byAdding: .day, value: dayOffset, to: day0) else { return nil }
            return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)
        }
        let result: Date?
        switch p {
        case "today", "tonight", "the night", "this evening", "the day", "now":
            let today4 = at(4)
            result = (today4.map { now < $0 } ?? false) ? today4 : at(4, dayOffset: 1)
        case "tomorrow":
            result = at(23, 59, dayOffset: 1)
        case "this week", "the week", "week", "the rest of the week":
            let weekday = MemoryText.pythonWeekday(now, calendar: calendar)
            result = at(23, 59, dayOffset: 6 - weekday)
        case "a day", "one day", "a whole day":
            result = now.addingTimeInterval(86_400)
        default:
            result = relative(p, now: now) ?? clockTime(p, now: now, calendar: calendar)
        }
        guard let result, result > now else { return fallback }
        return result
    }

    private static let durationRegex = try! NSRegularExpression(
        pattern: #"^(?:an? |(\d+)\s*)(h|hr|hrs|hour|hours|m|min|mins|minute|minutes|d|day|days|w|week|weeks)$"#)
    private static let clockRegex = try! NSRegularExpression(pattern: #"^(\d{1,2})(?:[:.](\d{2}))?\s*(am|pm|a\.m\.|p\.m\.)?$"#)

    private static func relative(_ p: String, now: Date) -> Date? {
        let ns = p as NSString
        guard let m = durationRegex.firstMatch(in: p, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let count = m.range(at: 1).location == NSNotFound ? 1 : (Int(ns.substring(with: m.range(at: 1))) ?? 0)
        guard count > 0 else { return nil }
        let unit = ns.substring(with: m.range(at: 2))
        let seconds: Double
        switch unit.first {
        case "h": seconds = 3600
        case "m": seconds = 60
        case "d": seconds = 86_400
        default: seconds = 7 * 86_400
        }
        return now.addingTimeInterval(Double(count) * seconds)
    }

    /// "6", "6pm", "18:00", "6.30": the next time that clock time comes round.
    private static func clockTime(_ p: String, now: Date, calendar: Calendar) -> Date? {
        let ns = p as NSString
        guard let m = clockRegex.firstMatch(in: p, range: NSRange(location: 0, length: ns.length)),
              var hour = Int(ns.substring(with: m.range(at: 1))) else { return nil }
        let minute = m.range(at: 2).location == NSNotFound ? 0 : (Int(ns.substring(with: m.range(at: 2))) ?? 0)
        guard hour <= 23, minute <= 59 else { return nil }
        let day0 = calendar.startOfDay(for: now)
        var candidates: [Int] = []
        if m.range(at: 3).location != NSNotFound {
            guard (1...12).contains(hour) else { return nil }
            let pm = ns.substring(with: m.range(at: 3)).hasPrefix("p")
            hour = hour % 12 + (pm ? 12 : 0)
            candidates = [hour]
        } else {
            candidates = hour <= 12 && hour > 0 ? [hour % 12, hour % 12 + 12] : [hour]
        }
        var best: Date?
        for offset in 0...1 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: day0) else { continue }
            for h in candidates {
                if let d = calendar.date(bySettingHour: h, minute: minute, second: 0, of: day), d > now,
                   best.map({ d < $0 }) ?? true {
                    best = d
                }
            }
        }
        return best
    }

    private static func parseISO(_ text: String, calendar: Calendar) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: text) { return d }
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: text) { return d }
        // Date only: the end of that day in the wearer's calendar.
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, text.count == 10 else { return nil }
        var comps = DateComponents()
        comps.year = parts[0]; comps.month = parts[1]; comps.day = parts[2]; comps.hour = 23; comps.minute = 59
        return calendar.date(from: comps)
    }
}

// MARK: - Ranker v1: keyword v2 (§6.2, prototype/retrieval.py `Index.rank_keyword`)

struct MemoryIndex {
    let records: [MemoryRecord]
    let persons: [MemoryPerson]
    /// Build B (O): bge-small vectors for the hybrid (nil = keyword v2 alone, today's ranking).
    let vectors: MemoryRankVectors?

    /// τ_show for the card at tool-call time (§6.4). Unmeasured [M4]: until the founder's
    /// 100-question set sets it, `confident` is always false.
    static let tauShow: Double? = nil

    init(records: [MemoryRecord], persons: [MemoryPerson], vectors: MemoryRankVectors? = nil) {
        self.records = records
        self.persons = persons
        self.vectors = vectors
    }

    /// BM25 + synonyms (0.6) + topic, person-alias, time-window, recency and "where" boosts;
    /// expired and Undo-hidden items are excluded by the caller; time lists newest first (<= 8).
    /// MG8: the ported prototype fixtures pass with the Python numbers +/- 1 query.
    func rank(_ query: MemoryRecallQuery, now: Date, calendar: Calendar) -> MemoryRecallResult {
        var result = MemoryRecallResult()
        var live = records.filter { !$0.isExpired(at: now) }
        if let kind = query.kind?.lowercased(), !kind.isEmpty {
            if kind == "person" {
                live = live.filter { $0.personId != nil }
            } else if let k = MemoryKind(rawValue: kind) {
                live = live.filter { $0.kind == k }
            }
        }
        let personText = query.person?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let text = personText.isEmpty ? query.text : query.text + " " + personText
        let explicitWindow: DateInterval? = (query.since != nil || query.until != nil)
            ? DateInterval(start: query.since ?? .distantPast, end: max(query.until ?? now, query.since ?? .distantPast))
            : nil
        let window = explicitWindow ?? MemoryText.timeWindow(query.text, now: now, calendar: calendar)
        let queryTokens = MemoryText.tokens(text)

        // A person filter from the model's `person` argument.
        var personFilter: Set<UUID>?
        if !personText.isEmpty {
            let named = MemoryPeople.mentioned(in: personText, persons: persons)
            if named.isEmpty { return result }
            if named.count > 1 { result.ambiguousPeople = named.map(\.name).sorted() }
            personFilter = Set(named.map(\.id))
            live = live.filter { $0.personId.map { personFilter!.contains($0) } ?? false }
        }

        // Time list: "what did I save yesterday", or a window with no words.
        if let window, MemoryText.isTimeListQuery(query.text) || (explicitWindow != nil && queryTokens.isEmpty) {
            result.isTimeList = true
            // Undated migrated notes are never "saved today" (or any other day): review fix.
            let dated = live.filter { !$0.dateUnknown }
            let inWindow = dated.enumerated()
                .filter { window.start <= $0.element.createdAt && $0.element.createdAt < window.end }
                .sorted { $0.element.createdAt != $1.element.createdAt ? $0.element.createdAt > $1.element.createdAt : $0.offset < $1.offset }
                .map(\.element)
            result.hits = inWindow.prefix(MemoryLimits.timeListItems).map { MemoryRankedHit(recordId: $0.id, score: 1.0) }
            if result.hits.isEmpty {
                result.latestOutsideWindow = dated.filter { !window.contains($0.createdAt) }.max { $0.createdAt < $1.createdAt }?.id
            }
            return result
        }

        // Only filters, no words: the newest matching notes.
        if queryTokens.isEmpty {
            guard query.kind != nil || personFilter != nil else { return result }
            // Dated notes newest first; undated migrated notes after them (no invented order).
            result.hits = live.sorted {
                $0.dateUnknown != $1.dateUnknown ? !$0.dateUnknown : $0.createdAt > $1.createdAt
            }.prefix(MemoryLimits.recallItems)
                .map { MemoryRankedHit(recordId: $0.id, score: 0) }
            return result
        }

        let index = MemoryKeywordIndex(records: live, persons: persons)
        let people = index.people(in: text, persons: persons)
        var scored = index.scored(query: text, asksWhere: query.asksWhere, people: people.ids, window: window, now: now,
                                  vectors: vectors)
        if let explicitWindow {
            let inside = scored.filter { !index.items[$0.0].dateUnknown && explicitWindow.contains(index.items[$0.0].createdAt) }
            if inside.isEmpty {
                result.latestOutsideWindow = scored.first { !index.items[$0.0].dateUnknown }.map { index.items[$0.0].id }
                return result
            }
            scored = inside
        }

        // Ambiguous names (§6.2): an alias shared by several people that nothing narrows down.
        var ambiguous: [UUID] = []
        if personFilter == nil {
            let shared = people.aliasHits.filter { $0.value.count > 1 }
            for (_, ids) in shared {
                let narrowed = people.aliasHits.contains { $0.value.count == 1 && ids.isSuperset(of: $0.value) }
                if !narrowed { ambiguous.append(contentsOf: ids.filter { !ambiguous.contains($0) }) }
            }
            if !ambiguous.isEmpty {
                result.ambiguousPeople = persons.filter { ambiguous.contains($0.id) }.map(\.name).sorted()
            }
        } else if result.ambiguousPeople.count > 1 {
            ambiguous = Array(personFilter!)
        }

        // Top 3, keeping the best note of each ambiguous person, then by score (stable).
        var chosen: [Int] = []
        for pid in ambiguous {
            if let best = scored.first(where: { index.items[$0.0].personId == pid }), !chosen.contains(best.0) {
                chosen.append(best.0)
            }
        }
        for entry in scored where chosen.count < MemoryLimits.recallItems && !chosen.contains(entry.0) {
            chosen.append(entry.0)
        }
        let order = Dictionary(uniqueKeysWithValues: scored.enumerated().map { ($0.element.0, $0.offset) })
        chosen.sort { (order[$0] ?? 0) < (order[$1] ?? 0) }
        let scoreOf = Dictionary(uniqueKeysWithValues: scored.map { ($0.0, $0.1) })
        result.hits = chosen.prefix(MemoryLimits.recallItems).map { MemoryRankedHit(recordId: index.items[$0].id, score: scoreOf[$0] ?? 0) }

        if let tau = Self.tauShow, ambiguous.isEmpty, let top = result.hits.first, top.score >= tau {
            let runnerUp = result.hits.dropFirst().first?.score ?? 0
            result.confident = runnerUp <= 0 || top.score >= 1.5 * runnerUp
        }
        return result
    }
}

// MARK: - Short ids the model sees (§4.1) — implemented

/// `m_` + 4 base32 characters per record, stable for the life of the vault in RAM, never derived
/// from content. Re-generated at unlock (the model only ever sees them inside one app run, and
/// History keeps them only as opaque strings).
struct MemoryShortIds: Equatable, Sendable {
    private static let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")
    private(set) var byAlias: [String: UUID] = [:]
    private(set) var byId: [UUID: String] = [:]

    init() {}

    mutating func alias(for id: UUID) -> String {
        if let existing = byId[id] { return existing }
        var alias: String
        repeat {
            alias = "m_" + String((0..<4).map { _ in Self.alphabet.randomElement()! })
        } while byAlias[alias] != nil
        byAlias[alias] = id
        byId[id] = alias
        return alias
    }

    func id(for alias: String) -> UUID? { byAlias[alias.lowercased()] }

    mutating func remove(_ id: UUID) {
        if let a = byId.removeValue(forKey: id) { byAlias[a] = nil }
    }

    mutating func removeAll() {
        byAlias.removeAll()
        byId.removeAll()
    }
}
