// Truncation and text hygiene for lens fields (LENS_EXPERIENCE.md §3.4, §8.3 steps 2-3). Owner: P1.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
// The DAT API has no ellipsis control, so the phone cuts text itself [API].
//
// Character counts are a v0 proxy for rendered width (§2.2). Wide CJK glyphs count 2
// until H1 gives measured glyph widths [HW H1].

import Foundation

enum LensText {
    /// The single-character ellipsis appended to a cut field (counts as 1 character).
    static let ellipsis = "…"

    /// §8.3 step 3 domain/URL pattern (model-authored text only), case-insensitive.
    static let domainPattern = #"\b(?:https?:\/\/)?[a-z0-9-]+(?:\.[a-z0-9-]+)*\.(?:com|org|net|gov|edu|io|co|uk|ai|app|dev|info)\b\S*"#

    private static let domainRegex = try? NSRegularExpression(pattern: domainPattern, options: [.caseInsensitive])
    /// Markdown link `[text](url)` -> text.
    private static let markdownLinkRegex = try? NSRegularExpression(pattern: #"\[([^\]]*)\]\([^)]*\)"#)

    // MARK: Step 1: clean

    /// Strip markdown, emoji, quotation marks and trailing periods; collapse whitespace (§3.4 rule 1).
    /// Apostrophes inside words ("Sam's") are kept; quotes around words are removed.
    static func clean(_ text: String) -> String {
        var s = text
        if let re = markdownLinkRegex {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1")
        }
        // Emoji and their joiners / variation selectors.
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter { !isEmojiScalar($0) }))
        // Markdown emphasis / code / strike markers and double quotes anywhere.
        let dropAnywhere: Set<Character> = ["*", "`", "~", "\"", "“", "”", "„", "«", "»", "‹", "›"]
        s.removeAll { dropAnywhere.contains($0) }

        var words: [String] = []
        for raw in s.split(whereSeparator: { $0.isWhitespace }) {
            var w = String(raw)
            // Heading / quote / bullet markers at the start of the text.
            if words.isEmpty, w.allSatisfy({ $0 == "#" || $0 == ">" }) { continue }
            if words.isEmpty, w == "-" || w == "•" || w == "+" { continue }
            // Underscores used as emphasis around a word (not inside codes like A_1).
            while w.hasPrefix("_") { w.removeFirst() }
            while w.hasSuffix("_") { w.removeLast() }
            // Single quotes used as quote marks: leading always; trailing unless a plural possessive.
            let singleQuotes: Set<Character> = ["'", "‘", "’"]
            while let f = w.first, singleQuotes.contains(f) { w.removeFirst() }
            while let l = w.last, singleQuotes.contains(l) {
                let beforeLast = w.dropLast().last
                if beforeLast == "s" || beforeLast == "S" { break }
                w.removeLast()
            }
            if !w.isEmpty { words.append(w) }
        }
        var out = words.joined(separator: " ")
        // Trailing periods (not an ellipsis character).
        while out.hasSuffix(".") { out.removeLast() }
        while out.hasSuffix(" ") { out.removeLast() }
        return out
    }

    static func isEmojiScalar(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x200D, 0xFE0F, 0xFE0E, 0x20E3: return true          // ZWJ, variation selectors, keycap
        case 0x1F3FB...0x1F3FF: return true                        // skin tones
        case 0xE0020...0xE007F: return true                        // tag sequences
        default: break
        }
        let p = u.properties
        if p.isEmojiPresentation { return true }
        // Text-presentation pictographs (☀ ✈ ❤ …). Digits, #, *, ©, ® and ™ sit below 0x2190 and
        // stay; the plain arrows ← ↑ → ↓ carry meaning in fragments and stay too.
        if p.isEmoji && u.value >= 0x2190 {
            return !(0x2190...0x2193).contains(u.value)
        }
        return false
    }

    // MARK: Steps 2-3: fit

    /// Cut to `limit` visible characters at the last word boundary and append `…` (§3.4 rule 2).
    /// Returns nil when fitting would cut or drop a number, currency amount, time or code
    /// (§3.4 rule 3): the caller then drops the whole line and reports it.
    /// `didCut` reports whether anything was removed (cleaning alone is not a cut).
    static func fit(_ text: String, limit: Int) -> (text: String, didCut: Bool)? {
        let t = clean(text)
        guard visibleLength(t) > limit else { return (t, false) }
        guard limit > 1 else { return nil }
        let words = t.split(separator: " ").map(String.init)
        let protected = protectedFlags(words)
        var kept: [String] = []
        var length = 0
        for w in words {
            let add = (kept.isEmpty ? 0 : 1) + visibleLength(w)
            if length + add + 1 > limit { break }      // +1 for the ellipsis
            kept.append(w)
            length += add
        }
        if kept.isEmpty {
            // One over-long first word: a protected token is never cut mid-token, and none may be lost.
            if protected.contains(true) { return nil }
            let first = words[0]
            var prefix = ""
            for ch in first {
                if visibleLength(prefix + String(ch)) + 1 > limit { break }
                prefix.append(ch)
            }
            guard !prefix.isEmpty else { return nil }
            return (prefix + ellipsis, true)
        }
        // Rule 3: a protected token beyond the cut would be lost; drop the line instead.
        if protected[kept.count...].contains(true) { return nil }
        var head = kept.joined(separator: " ")
        // Do not end on a dangling separator ("Dry · …").
        while let last = head.split(separator: " ").last, ["·", "-", "–", "—", ",", ":", ";", "/", "+", "&"].contains(String(last)) {
            head = head.split(separator: " ").dropLast().joined(separator: " ")
        }
        guard !head.isEmpty else { return nil }
        return (head + ellipsis, true)
    }

    /// Like `fit`, but for text that must be shown even if a protected token falls past the cut
    /// (a memory fact: the phone shows it whole and the meta line says so, §5.8).
    static func cutAtWord(_ text: String, limit: Int) -> (text: String, didCut: Bool) {
        let t = clean(text)
        guard visibleLength(t) > limit else { return (t, false) }
        var kept: [String] = []
        var length = 0
        for w in t.split(separator: " ").map(String.init) {
            let add = (kept.isEmpty ? 0 : 1) + visibleLength(w)
            if length + add + 1 > limit { break }
            kept.append(w)
            length += add
        }
        if kept.isEmpty {
            var prefix = ""
            for ch in t where visibleLength(prefix + String(ch)) + 1 <= limit { prefix.append(ch) }
            return (prefix + ellipsis, true)
        }
        return (kept.joined(separator: " ") + ellipsis, true)
    }

    // MARK: Protected tokens (§3.4 rule 3)

    private static let currencySymbols: Set<Character> = ["£", "$", "€", "¥", "₹", "₩", "₽", "¢", "₺", "₪", "₫", "฿"]
    /// Unit words that belong to a preceding number ("3 pm", "10 s", "14 °C").
    private static let unitWords: Set<String> = [
        "am", "pm", "a.m", "p.m", "a.m.", "p.m.", "h", "hr", "hrs", "min", "mins", "s", "sec", "secs",
        "ms", "km", "mi", "m", "cm", "mm", "kg", "g", "lb", "lbs", "oz", "l", "ml", "%", "°", "°c", "°f",
        "kmh", "km/h", "mph", "gbp", "usd", "eur", "p",
    ]

    /// True for tokens that must never be cut mid-token: anything with a digit (numbers, times
    /// 09:10, durations 2h05, codes 4B / A12) or a currency symbol.
    static func isProtectedToken(_ token: Substring) -> Bool {
        token.contains(where: { $0.isNumber || currencySymbols.contains($0) })
    }

    /// Protection per word, including unit words glued to a preceding number. Responsive round 2: also read by
    /// `CompareRowValue` (a compare row's value is cut only between whole numbers).
    static func protectedFlags(_ words: [String]) -> [Bool] {
        var flags = words.map { isProtectedToken(Substring($0)) }
        for i in words.indices.dropFirst() where !flags[i] && flags[i - 1] {
            if unitWords.contains(words[i].lowercased()) { flags[i] = true }
        }
        return flags
    }

    // MARK: Domains (§8.3 step 3)

    /// Removes any domain or URL from model-authored text. Returns the cleaned text and whether
    /// something was removed. Separators left dangling by the removal are tidied.
    static func stripDomains(_ text: String) -> (text: String, removed: Bool) {
        guard let re = domainRegex else { return (text, false) }
        let range = NSRange(text.startIndex..., in: text)
        guard re.firstMatch(in: text, range: range) != nil else { return (text, false) }
        let stripped = re.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        var words = stripped.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        // "(from )" / "via" / "at" left at the end, empty brackets and dangling separators.
        let dangling: Set<String> = ["·", "-", "–", "—", ",", ":", ";", "/", "|", "()", "[]", "via", "from", "at", "on", "see", "per", "by",
                                  "source", "source:", "sources", "sources:"]
        while let f = words.first, dangling.contains(f.lowercased()) { words.removeFirst() }
        while let l = words.last, dangling.contains(l.lowercased()) { words.removeLast() }
        var out = words.joined(separator: " ")
        out = out.replacingOccurrences(of: "()", with: "").replacingOccurrences(of: "[]", with: "")
        out = out.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return (out, true)
    }

    // MARK: Width proxy

    /// Visible characters as the lens budget counts them (§3.4 step 5). Wide East Asian
    /// glyphs count 2 [HW H1: provisional until glyph widths are measured].
    static func visibleLength(_ text: String) -> Int {
        var n = 0
        for ch in text {
            guard let u = ch.unicodeScalars.first else { continue }
            n += isWide(u) ? 2 : 1
        }
        return n
    }

    static func isWide(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x1100...0x115F,   // Hangul Jamo
             0x2E80...0x303E,   // CJK radicals, punctuation
             0x3041...0x33FF,   // Hiragana, Katakana, CJK symbols
             0x3400...0x4DBF,   // CJK Ext A
             0x4E00...0x9FFF,   // CJK Unified
             0xA000...0xA4CF,   // Yi
             0xAC00...0xD7A3,   // Hangul syllables
             0xF900...0xFAFF,   // CJK compatibility
             0xFE30...0xFE4F,   // CJK compatibility forms
             0xFF00...0xFF60,   // Fullwidth forms
             0xFFE0...0xFFE6,
             0x20000...0x3FFFD: // CJK Ext B+
            return true
        default:
            return false
        }
    }

    // MARK: Registrable domain (§5.7)

    /// Second-level labels under which registrations happen ("co.uk", "com.au", ...). Not the full
    /// Public Suffix List: a short table of the common multi-part suffixes.
    static let multiPartSuffixes: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk", "ltd.uk", "plc.uk", "me.uk", "net.uk", "nhs.uk", "police.uk",
        "com.au", "net.au", "org.au", "edu.au", "gov.au", "asn.au", "id.au",
        "co.nz", "org.nz", "net.nz", "govt.nz", "ac.nz",
        "co.jp", "ne.jp", "or.jp", "ac.jp", "go.jp",
        "co.kr", "or.kr", "go.kr",
        "com.br", "net.br", "org.br", "gov.br",
        "com.cn", "net.cn", "org.cn", "gov.cn",
        "com.hk", "org.hk", "gov.hk",
        "com.sg", "org.sg", "gov.sg", "edu.sg",
        "co.in", "net.in", "org.in", "gov.in", "ac.in",
        "co.za", "org.za", "gov.za",
        "com.mx", "org.mx", "gob.mx",
        "com.ar", "com.tr", "com.tw", "com.my", "com.ph", "com.pk", "com.ng", "com.eg", "com.sa",
        "co.il", "org.il", "ac.il", "co.id", "or.id", "co.th", "ac.th", "com.vn", "com.ua", "com.pl",
        "gv.at", "ac.at", "co.at", "or.at",
    ]

    /// Registrable domain for a host or URL ("https://www.bbc.co.uk/news" -> "bbc.co.uk").
    static func registrableDomain(_ host: String) -> String {
        var h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let r = h.range(of: "://") { h = String(h[r.upperBound...]) }
        if let slash = h.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) { h = String(h[..<slash]) }
        if let at = h.lastIndex(of: "@") { h = String(h[h.index(after: at)...]) }
        if let colon = h.lastIndex(of: ":") { h = String(h[..<colon]) }
        while h.hasSuffix(".") { h.removeLast() }
        let labels = h.split(separator: ".").map(String.init)
        guard labels.count > 2 else { return labels.joined(separator: ".") }
        let lastTwo = labels.suffix(2).joined(separator: ".")
        let keep = multiPartSuffixes.contains(lastTwo) ? 3 : 2
        return labels.suffix(keep).joined(separator: ".")
    }
}
