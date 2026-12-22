// Track cal (s1023 C3): a tolerant `show_card` contract (docs/s1023/cal-design.md §2.6 with its Critique M12).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// 23 Oct 21:55:35 a model fact card came back `{"lens":"not_sent","reason":"invalid"}` with nothing else: the arguments
// decoded, `Work.fact` refused the value (most likely a price from an UNSURE quick result, which never counted as
// evidence), and the model was not told why. Four pieces:
// - `ShowCardLenient`: arguments the strict decoder refuses are mapped onto the strict shape (a string where a list is
//   expected, a missing title next to a `value`, `[label, value]` row pairs, digit strings for numbers…). Every shape
//   that decoded before decodes exactly as before; each fix is a change code for `card_normalised`, never the text.
// - `ShowCardKindAlias`: kind synonyms from an allowlist only ("price" -> fact, "table" -> compare); an unknown kind
//   stays refused, now with a note listing the kinds.
// - `FactValueShape`: a fact value with digits that is over the value budget keeps its number with its qualifier
//   ("from £95", "≈£95") and moves the other words to the front of the label. A value without digits, an empty value,
//   or a number that is still too long stays refused ("fact: the value only").
// - `CardRefusal`: why a card was refused (`card_refused_detail`) and the note the model gets instead of a bare
//   "invalid". "Never invented" (BIG_ROUND_PLAN §2 (3)) and "no captions" (M4 §3.2) are unchanged.
// Nothing here is hardware-verified.

import Foundation

// MARK: - Refusal codes and notes

enum CardRefusal: String, Error, Equatable, Sendable, CaseIterable {
    case decode
    case unknownKind = "unknown_kind"
    case emptyValue = "empty_value"
    case valueTooLong = "value_too_long"
    case valueWords = "value_words"
    case numberUnchecked = "number_unchecked"
    case numberUnparsed = "number_unparsed"
    case answerEmpty = "answer_empty"
    case compareRows = "compare_rows"
    case listEmpty = "list_empty"
    case choicesCount = "choices_count"
    case pointsTitle = "points_title"
    case pointsRows = "points_rows"
    case pointsFiller = "points_filler"
    case chart
    case sourcesNone = "sources_none"
    case memoryNone = "memory_none"

    static let kindsNote = "Not shown: kind must be fact, points, answer, compare, list, steps, checklist, choices, chart, "
        + "figure, sources or memory."
    static let factValueNote = "Not shown: fact needs the value only, 12 characters or fewer; words go in label."
    /// Responsive round 2 (S1031 finding 3): the compare card's limits (LensBudget.rowLabel, LensBudget.rowValue).
    static let compareRowsNote = "Not shown: compare needs 2 or 3 rows, each a label of \(LensBudget.rowLabel) characters or "
        + "fewer and a value of \(LensBudget.rowValue) or fewer (the number, not a sentence)."
    /// Critique M12: never an invitation to search again (the next response would start one nobody asked for).
    static let numberNote = "Not shown: that number is not in a result or the user's words; don't state it as a fact."

    /// The tool-output note for the model (nil = the plain refusal).
    var note: String? {
        switch self {
        case .unknownKind: return Self.kindsNote
        case .emptyValue, .valueTooLong, .valueWords: return Self.factValueNote
        case .numberUnchecked, .numberUnparsed: return Self.numberNote
        case .choicesCount: return "Not shown: choices needs 2 to 4 short options; say the options instead."
        case .pointsTitle, .pointsRows: return "Not shown: points needs a title and 2 to 4 short rows of information."
        case .pointsFiller: return "Not shown: points rows must be information, not what you are saying."
        // Responsive round 2 (S1031 finding 3): a comparison whose values do not fit is refused with its limits, never
        // shown without them.
        case .compareRows: return Self.compareRowsNote
        default: return nil
        }
    }
}

/// The validator's full answer: the outcome, why a card was refused (nil when it went through or was a duplicate)
/// and what the validator normalised (`card_normalised` codes).
struct CardValidation: Equatable, Sendable {
    var outcome: CardValidationOutcome
    var refusal: CardRefusal?
    var normalised: [String] = []
}

// MARK: - Kind synonyms (allowlist)

enum ShowCardKindAlias {
    /// Model words for a §8.1 kind. Anything else is left as it is (the validator refuses an unknown kind).
    static let aliases: [String: String] = [
        "price": "fact", "number": "fact", "value": "fact", "stat": "fact", "amount": "fact",
        "table": "compare", "comparison": "compare",
        "bullets": "points", "summary": "points",
        "options": "choices",
        "text": "answer", "note": "answer", "info": "answer", "warning": "answer",
    ]

    /// The kind to validate and the change code when it differs from what the model sent.
    static func resolve(_ kind: String) -> (kind: String, change: String?) {
        let k = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let alias = aliases[k] { return (alias, "kind_" + k) }
        return (k, k == kind ? nil : "kind_case")
    }
}

// MARK: - Lenient decoding

enum ShowCardLenient {
    /// Model keys that may stand in for a missing `title`, in order.
    static let titleKeys = ["value", "hero", "heading", "topic", "prompt", "question", "text"]

    /// `arguments` mapped onto the strict shape and decoded, with `lenientChanges` set; nil when even that fails
    /// (no object, no kind).
    static func decode(_ arguments: String) -> ShowCardArgs? {
        guard case .object(let raw)? = JSONValue.decode(Data(arguments.utf8)), let kind = text(raw["kind"]),
              !kind.isEmpty else { return nil }
        var changes: [String] = []
        var o: [String: JSONValue] = ["kind": .string(kind)]
        if let t = text(raw["title"]) {
            o["title"] = .string(t)
            if raw["title"]?.stringValue == nil { changes.append("title_number") }
        } else if let key = titleKeys.first(where: { text(raw[$0]) != nil }), let t = text(raw[key]) {
            o["title"] = .string(t)
            changes.append("title_from_" + key)
        } else {
            o["title"] = ""
            changes.append("title_empty")
        }
        for key in ["lines", "items", "options"] {
            guard let v = raw[key], v != .null, let list = stringList(v, key: key, changes: &changes) else { continue }
            o[key] = .array(list.map { .string($0) })
        }
        for key in ["label", "expression", "takeaway", "unit", "chart_type", "picture", "entity"] {
            guard let v = raw[key], let t = text(v) else { continue }
            o[key] = .string(t)
            if v.stringValue == nil { changes.append(key + "_number") }
        }
        if let v = raw["rows"], v != .null, let rows = rowList(v, changes: &changes) { o["rows"] = .array(rows) }
        if let v = raw["steps"], v != .null, let steps = stepList(v, changes: &changes) { o["steps"] = .array(steps) }
        for key in ["source_ids", "memory_ids"] {
            guard let v = raw[key], v != .null, let ids = idList(v, key: key, changes: &changes) else { continue }
            o[key] = .array(ids.map { .string($0) })
        }
        for key in ["pick", "highlight"] {
            guard let v = raw[key], let n = integer(v) else { continue }
            o[key] = .int(n)
            if v.intValue == nil { changes.append(key + "_string") }
        }
        if let v = raw["image"], let b = boolean(v) {
            o["image"] = .bool(b)
            if v.boolValue == nil { changes.append("image_string") }
        }
        if let v = raw["target"], let d = number(v) {
            o["target"] = .double(d)
            if case .string = v { changes.append("target_string") }
        }
        if let v = raw["series"], v != .null, let s = seriesList(v, changes: &changes) { o["series"] = .array(s) }
        guard var args = try? JSONDecoder().decode(ShowCardArgs.self, from: JSONValue.object(o).encodedData()) else {
            return nil
        }
        args.lenientChanges = changes.isEmpty ? ["shape"] : changes
        return args
    }

    // MARK: Value helpers

    /// A string, or a number written as text ("4.5", "42"); nil for anything else.
    static func text(_ v: JSONValue?) -> String? {
        switch v {
        case .string(let s)?: return s
        case .int(let n)?: return String(n)
        case .double(let d)?: return d == d.rounded() && abs(d) < 1e15 ? String(Int(d)) : String(d)
        default: return nil
        }
    }

    static func integer(_ v: JSONValue) -> Int? {
        if let n = v.intValue { return n }
        if case .string(let s) = v { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    static func number(_ v: JSONValue) -> Double? {
        switch v {
        case .int(let n): return Double(n)
        case .double(let d): return d
        case .string(let s): return Double(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    static func boolean(_ v: JSONValue) -> Bool? {
        if let b = v.boolValue { return b }
        guard case .string(let s) = v else { return nil }
        switch s.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true", "yes": return true
        case "false", "no": return false
        default: return nil
        }
    }

    /// One string -> [string]; numbers -> strings; objects -> their `text` / `label` / `title` / `value`.
    static func stringList(_ v: JSONValue, key: String, changes: inout [String]) -> [String]? {
        switch v {
        case .string(let s):
            changes.append(key + "_string")
            return [s]
        case .array(let a):
            var out: [String] = []
            var fixed = false
            for e in a {
                if let s = e.stringValue { out.append(s); continue }
                if let t = text(e) { out.append(t); fixed = true; continue }
                if case .object(let obj) = e,
                   let t = ["text", "label", "title", "value", "do"].lazy.compactMap({ text(obj[$0]) }).first {
                    out.append(t)
                    fixed = true
                }
            }
            if fixed { changes.append(key + "_items") }
            return out
        default:
            return nil
        }
    }

    /// `{label, value}` rows (a missing or numeric value made a string), `[label, value]` pairs, "Label · value" text.
    static func rowList(_ v: JSONValue, changes: inout [String]) -> [JSONValue]? {
        guard case .array(let a) = v else { return nil }
        var out: [JSONValue] = []
        var fixed: Set<String> = []
        for e in a {
            switch e {
            case .object(let obj):
                guard let label = text(obj["label"]) ?? text(obj["name"]) ?? text(obj["title"]) else { continue }
                let value = text(obj["value"]) ?? ""
                if obj["label"]?.stringValue == nil || obj["value"]?.stringValue == nil { fixed.insert("rows_value") }
                out.append(["label": .string(label), "value": .string(value)])
            case .array(let pair):
                guard let label = pair.first.flatMap(text) else { continue }
                out.append(["label": .string(label), "value": .string(pair.dropFirst().first.flatMap(text) ?? "")])
                fixed.insert("rows_pairs")
            case .string(let s):
                let parts = splitRow(s)
                out.append(["label": .string(parts.label), "value": .string(parts.value)])
                fixed.insert("rows_strings")
            default:
                continue
            }
        }
        changes += fixed.sorted()
        return out
    }

    /// "Sony XM5 · £179" / "Sony XM5: £179" -> label + value; a fragment stays a label with no value.
    static func splitRow(_ s: String) -> (label: String, value: String) {
        for sep in [" · ", ": ", " - ", " – "] {
            if let r = s.range(of: sep) {
                return (String(s[..<r.lowerBound]).trimmingCharacters(in: .whitespaces),
                        String(s[r.upperBound...]).trimmingCharacters(in: .whitespaces))
            }
        }
        return (s.trimmingCharacters(in: .whitespaces), "")
    }

    static func stepList(_ v: JSONValue, changes: inout [String]) -> [JSONValue]? {
        guard case .array(let a) = v else {
            if let s = v.stringValue { changes.append("steps_string"); return [["do": .string(s)]] }
            return nil
        }
        var out: [JSONValue] = []
        var fixed = false
        for e in a {
            if case .object(let obj) = e, let d = text(obj["do"]) ?? text(obj["text"]) ?? text(obj["step"]) {
                var step: [String: JSONValue] = ["do": .string(d)]
                if let x = text(obj["expect"]) { step["expect"] = .string(x) }
                if obj["do"]?.stringValue == nil { fixed = true }
                out.append(.object(step))
            } else if let s = text(e) {
                out.append(["do": .string(s)])
                fixed = true
            }
        }
        if fixed { changes.append("steps_items") }
        return out
    }

    static func idList(_ v: JSONValue, key: String, changes: inout [String]) -> [String]? {
        switch v {
        case .string(let s):
            changes.append(key + "_string")
            return [s]
        case .int, .double:
            changes.append(key + "_number")
            return text(v).map { [$0] }
        case .array(let a):
            let out = a.compactMap(text)
            if a.contains(where: { $0.stringValue == nil }) { changes.append(key + "_numbers") }
            return out
        default:
            return nil
        }
    }

    static func seriesList(_ v: JSONValue, changes: inout [String]) -> [JSONValue]? {
        guard case .array(let a) = v else { return nil }
        var out: [JSONValue] = []
        var fixed = false
        for e in a {
            guard case .object(let obj) = e, let label = text(obj["label"]), let raw = obj["value"],
                  let value = number(raw) else { continue }
            if case .string = raw { fixed = true }
            out.append(["label": .string(label), "value": .double(value)])
        }
        if fixed { changes.append("series_strings") }
        return out
    }
}

// MARK: - Fact value shape (Critique M12)

enum FactValueShape {
    struct Shaped: Equatable, Sendable {
        /// The value as it goes on the card (never cut).
        var value: String
        /// Words that moved out of the value ("Return"), for the front of the label.
        var labelPrefix: String?
    }

    /// The value as the card shows it, or why there is none. Within the budget (<= 12 visible characters, a digit or at
    /// most 3 words) a value is unchanged. Over it, a value with digits keeps its ONE number with its qualifier
    /// ("about £95 return" -> "≈£95" + "Return"; "from £95 return" -> "from £95" + "Return"); a value without digits,
    /// several numbers, a question or a negation stays refused.
    static func shape(_ value: String) -> Result<Shaped, CardRefusal> {
        guard !value.isEmpty else { return .failure(.emptyValue) }
        let limit = CardValidator.factValueLimit
        let hasDigit = value.contains { $0.isNumber }
        let words = value.split(whereSeparator: \.isWhitespace).count
        if LensText.visibleLength(value) <= limit {
            if hasDigit || words <= CardValidator.factMaxWords { return .success(Shaped(value: value, labelPrefix: nil)) }
            return .failure(.valueWords)
        }
        guard hasDigit else { return .failure(words > CardValidator.factMaxWords ? .valueWords : .valueTooLong) }
        switch NumberFirst.values(in: value) {
        case .success(let values) where values.count == 1:
            let v = values[0]
            guard LensText.visibleLength(v.text) <= limit else { return .failure(.valueTooLong) }
            return .success(Shaped(value: v.text, labelPrefix: NumberFirst.label(value, removing: v.range)))
        case .failure(let e) where e.reason == "hedged":
            return bounded(value)
        default:
            return .failure(.valueTooLong)
        }
    }

    /// "from £95 return": the bound stays with the number ("from £95"), the rest goes to the label. "not sure" is not
    /// a bound, it is a hedge: refused.
    private static func bounded(_ value: String) -> Result<Shaped, CardRefusal> {
        let tokens = CardFallback.numericTokens(in: value).filter { !$0.isYearAlone }
        guard tokens.count == 1, let t = tokens.first else { return .failure(.valueTooLong) }
        let head = String(value[..<t.range.lowerBound])
        let lowerHead = head.lowercased().trimmingCharacters(in: .whitespaces)
        let bounds = NumberFirst.bounds.filter { $0 != "not sure" }.sorted { $0.count > $1.count }
        guard let bound = bounds.first(where: { b in
            lowerHead == b || lowerHead.hasSuffix(" " + b)
        }) else { return .failure(.valueTooLong) }
        let core = bound + " " + t.text
        guard LensText.visibleLength(core) <= CardValidator.factValueLimit else { return .failure(.valueTooLong) }
        let before = String(lowerHead.dropLast(bound.count)).trimmingCharacters(in: .whitespaces)
        let rest = (before.isEmpty ? "" : before + " ") + String(value[t.range.upperBound...])
        return .success(Shaped(value: core, labelPrefix: CardFallback.labelFragment(rest, removing: "")))
    }

    /// The front of the label and the model's own label, joined with " · ".
    static func label(prefix: String?, model: String) -> String {
        [prefix, model].compactMap { $0 }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// Every number of `value` carries a currency or a unit ("£95", "30%", "12 km"): the only numbers an UNSURE result
    /// may put on a fact card (as a guide).
    static func hasCurrencyOrUnit(_ value: String) -> Bool {
        let tokens = CardFallback.numericTokens(in: value).filter { !$0.isYearAlone }
        guard !tokens.isEmpty else { return false }
        let symbols: Set<Character> = ["£", "$", "€", "¥", "₹"]
        return tokens.allSatisfy { tok in
            if let f = tok.text.first, symbols.contains(f) { return true }
            if let l = tok.text.last, !l.isNumber { return true }
            // A currency the token regex does not know ("¥120") sits just before the digits.
            let at = tok.range.lowerBound
            return at > value.startIndex && symbols.contains(value[value.index(before: at)])
        }
    }

    /// Patch M2 V9's mark on a single value from an unsure result: "≈" in front, unless it is already marked, is a range
    /// (already approximate), starts with a word ("from £95"), or the mark would push it over the value budget.
    static func approximate(_ value: String) -> String {
        guard !value.hasPrefix(NumberFirst.approxMark), let first = value.first, !first.isLetter else { return value }
        let tokens = CardFallback.numericTokens(in: value).filter { !$0.isYearAlone }
        guard tokens.count == 1, !value.contains("-"), !value.contains("–") else { return value }
        let marked = NumberFirst.approxMark + value
        return LensText.visibleLength(marked) <= CardValidator.factValueLimit ? marked : value
    }

    /// V9's label mark (" · guide"), once.
    static func guideLabel(_ label: String) -> String {
        if label.lowercased().hasSuffix("guide") || label.lowercased().hasSuffix(CardFallback.unsureMark) { return label }
        return NumberFirst.markedLabel(label.isEmpty ? nil : label, mark: "guide")
    }
}
