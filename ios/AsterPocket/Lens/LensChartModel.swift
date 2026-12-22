// Lens chart model (design/charts/CHART_SPEC.md §3, §6, §7). Owner: V (BIG_ROUND_PLAN.md §4).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Moved verbatim from the design
// file design/charts/LensCharts.swift (sections 1, 2, number formatting and 5), with `public`
// dropped. The SwiftUI / Charts drawing, the bitmap renderer and the phone mirror are app-only in
// ios/AsterPocket/Visual/ (never MWDATDisplay). Added here by V (big round): `LensChartFrameFit`
// (the pure bitmap-size rule of CHART_SPEC §2), the two "add when integrating" takeaway rules of
// CHART_SPEC §6 (`LensChartTakeaway`), and `Codable` for the phone history.
// `LensChartSpec` is part of the shared `LensContent.chart` case (coordinator-frozen shape).
// Nothing here is hardware-verified (C0-C5 in CHART_SPEC §10 have not run).

import Foundation

enum LensChartType: String, Codable, CaseIterable, Sendable {
    case bar        // 2-5 vertical bars, one category axis (days, hours, people)
    case compare    // 2-4 horizontal bars, named options (shops, routes, plans)
    case trend      // 3-12 points over time, a line (weather, price, stock)
    case progress   // one value against a target, a ring
    case spark      // big current number + a small trend line (3-30 points)
}

struct LensChartPoint: Codable, Equatable, Sendable {
    var label: String
    var value: Double
    init(label: String, value: Double) { self.label = label; self.value = value }
}

/// A validated chart card. Only `LensChartValidator` builds one from model output.
struct LensChartSpec: Equatable, Sendable {
    var type: LensChartType
    /// Topic, drawn small at the top of the bitmap ("Rain chance · today"). <= 22 characters.
    var title: String
    /// The answer, sent as DAT `Text(.heading, .primary)` under the bitmap. <= 20 characters.
    var takeaway: String
    var series: [LensChartPoint]
    /// "£", "$", "€", "%", "°", "°C", "kg", "km", "mins" … <= 4 characters, or empty.
    var unit: String
    /// progress only: the goal the value is measured against (> 0).
    var target: Double?
    /// The one mark drawn in full white and labelled. Always valid after validation.
    var highlight: Int
}

// MARK: - 2. Validator

/// Raw `show_card` arguments for kind "chart", decoded from the Realtime function call.
struct ShowChartArgs: Codable, Sendable {
    var chart_type: String?
    var title: String?
    var takeaway: String?
    var series: [LensChartPoint]?
    var unit: String?
    var target: Double?
    var highlight: Int?
}

enum LensChartRejection: String, Error, Sendable {
    case unknownType            // chart_type missing or not in the enum
    case noTakeaway             // the answer line is required; a chart never stands without it
    case tooFewPoints
    case nonFiniteValue
    case negativeBar            // bar/compare/progress are drawn from zero
    case noTarget               // progress without a positive target
    case flatSeries             // every value equal: a chart says nothing, use an answer card
}

struct LensChartValidation: Sendable {
    var spec: LensChartSpec
    /// What the validator changed, for the tool result's `trimmed` list (LENS_EXPERIENCE §8.5).
    var trimmed: [String]
}

enum LensChartLimits {
    static let title = 22
    static let takeaway = 20       // heading cpl (LensBudget.title)
    static let label = 8
    static let unit = 4
    static func pointRange(_ t: LensChartType) -> ClosedRange<Int> {
        switch t {
        case .bar: return 2...5
        case .compare: return 2...4
        case .trend: return 3...12
        case .progress: return 1...1
        case .spark: return 3...30
        }
    }
}

extension LensChartSpec {
    /// Highest percent a progress chart prints ("9999%"): beyond it the number says nothing more.
    static let maxProgressPercent: Double = 9_999

    /// `value / target` as a whole percent, clamped to 0...9999 BEFORE the Int conversion, so an
    /// extreme ratio (1e19 / 1, 1e300 / 1e-300) can never trap (review fix). Non-finite → 0.
    static func progressPercent(value: Double, target: Double) -> Int {
        let raw = value / target * 100
        guard raw.isFinite else { return raw == .infinity ? Int(maxProgressPercent) : 0 }
        return Int(min(max(raw, 0), maxProgressPercent).rounded())
    }
}

enum LensChartValidator {
    static func validate(_ a: ShowChartArgs) -> Result<LensChartValidation, LensChartRejection> {
        guard let raw = a.chart_type, let type = LensChartType(rawValue: raw) else { return .failure(.unknownType) }
        var trimmed: [String] = []
        let takeaway = clean(a.takeaway ?? "", max: LensChartLimits.takeaway, path: "takeaway", &trimmed)
        guard !takeaway.isEmpty else { return .failure(.noTakeaway) }
        let title = clean(a.title ?? "", max: LensChartLimits.title, path: "title", &trimmed)
        let unit = clean(a.unit ?? "", max: LensChartLimits.unit, path: "unit", &trimmed)

        var series = a.series ?? []
        let range = LensChartLimits.pointRange(type)
        guard series.count >= range.lowerBound else { return .failure(.tooFewPoints) }
        if series.count > range.upperBound {
            // Bars/compare keep the first N (the model ordered them); time series keep the latest N.
            series = (type == .trend || type == .spark) ? Array(series.suffix(range.upperBound))
                                                        : Array(series.prefix(range.upperBound))
            trimmed.append("series")
        }
        guard series.allSatisfy({ $0.value.isFinite }) else { return .failure(.nonFiniteValue) }
        if type == .bar || type == .compare || type == .progress {
            guard series.allSatisfy({ $0.value >= 0 }) else { return .failure(.negativeBar) }
        }
        var seen: [String: Int] = [:]
        for i in series.indices {
            var l = clean(series[i].label, max: LensChartLimits.label, path: "series[\(i)].label", &trimmed)
            if l.isEmpty { l = "\(i + 1)" }
            if let n = seen[l] { seen[l] = n + 1; l = String(l.prefix(LensChartLimits.label - 1)) + "\(n + 1)" } else { seen[l] = 1 }
            series[i].label = l
        }

        var target: Double? = nil
        if type == .progress {
            guard let t = a.target, t.isFinite, t > 0 else { return .failure(.noTarget) }
            target = t
        } else if type != .progress, series.count > 1,
                  let lo = series.map(\.value).min(), let hi = series.map(\.value).max(), lo == hi {
            return .failure(.flatSeries)
        }

        let values = series.map(\.value)
        let defaultHighlight: Int
        switch type {
        case .bar, .compare: defaultHighlight = values.firstIndex(of: values.max() ?? 0) ?? 0
        case .trend, .spark, .progress: defaultHighlight = series.count - 1
        }
        var highlight = a.highlight ?? defaultHighlight
        if !series.indices.contains(highlight) { highlight = defaultHighlight; trimmed.append("highlight") }

        let spec = LensChartSpec(type: type, title: title, takeaway: takeaway, series: series,
                                 unit: unit, target: target, highlight: highlight)
        return .success(LensChartValidation(spec: spec, trimmed: trimmed))
    }

    /// Collapse whitespace, strip control characters and URLs, cut on a word boundary.
    static func clean(_ s: String, max: Int, path: String, _ trimmed: inout [String]) -> String {
        var t = s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init).joined()
        t = t.split(whereSeparator: \.isWhitespace).filter { !$0.contains("://") && !$0.hasPrefix("www.") }
            .joined(separator: " ")
        guard t.count > max else { return t }
        trimmed.append(path)
        let cut = String(t.prefix(max - 1))
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > max / 2 {
            return String(cut[..<space]) + "…"
        }
        return cut + "…"
    }
}

// MARK: - Number formatting (the phone writes every number on the chart, never the model)

enum LensNumber {
    static let prefixUnits: Set<String> = ["£", "$", "€", "¥", "₹"]
    static let tightUnits: Set<String> = ["%", "°", "°C", "°F"]
    /// The wearer's locale for separators. Previews pin en_GB.
    nonisolated(unsafe) static var locale: Locale = .current

    static func format(_ v: Double, unit: String, decimals: Int) -> String {
        let a = abs(v)
        var body: String
        if a >= 1_000_000 { body = trim(String(format: "%.1f", a / 1_000_000)) + "m" }
        else if a >= 10_000 { body = trim(String(format: "%.1f", a / 1_000)) + "k" }
        else {
            let f = NumberFormatter()
            f.numberStyle = .decimal
            f.locale = locale
            f.minimumFractionDigits = decimals
            f.maximumFractionDigits = decimals
            body = f.string(from: NSNumber(value: a)) ?? String(a)
        }
        let sign = v < 0 ? "−" : ""
        if unit.isEmpty { return sign + body }
        if prefixUnits.contains(unit) { return sign + unit + body }
        if tightUnits.contains(unit) { return sign + body + unit }
        return sign + body + "\u{2009}" + unit
    }

    /// One decimal policy per chart, so labels line up: currency gets pence only when any value has them.
    static func decimals(for values: [Double], unit: String) -> Int {
        let fractional = values.contains { abs($0 - $0.rounded()) > 0.0001 && abs($0) < 10_000 }
        guard fractional else { return 0 }
        return prefixUnits.contains(unit) ? 2 : 1
    }

    private static func trim(_ s: String) -> String { s.hasSuffix(".0") ? String(s.dropLast(2)) : s }
}



// MARK: - 5. Text fallback

/// When the bitmap cannot be sent (does not fit, render failed, too many bytes, or hardware test C1
/// fails), the chart becomes an ordinary K1 answer card (or K3 compare card). Numbers are written
/// by the phone from the series, never copied from model prose.
enum LensChartFallback {
    struct AnswerCard: Equatable, Sendable {
        var hero: String        // = takeaway (≤ 20)
        var lines: [String]     // ≤ 2 × 26
    }
    struct CompareCard: Equatable, Sendable {
        var topic: String
        var rows: [(label: String, value: String)]
        var pick: Int
        static func == (a: CompareCard, b: CompareCard) -> Bool {
            a.topic == b.topic && a.pick == b.pick && a.rows.map(\.label) == b.rows.map(\.label)
                && a.rows.map(\.value) == b.rows.map(\.value)
        }
    }
    enum Card: Equatable, Sendable { case answer(AnswerCard), compare(CompareCard) }

    static func card(for s: LensChartSpec) -> Card {
        let d = LensNumber.decimals(for: s.series.map(\.value) + [s.target ?? 0], unit: s.unit)
        func t(_ v: Double) -> String { LensNumber.format(v, unit: s.unit, decimals: d) }
        func cut(_ x: String) -> String { x.count <= 26 ? x : String(x.prefix(25)) + "…" }
        switch s.type {
        case .compare where s.series.count <= 3:
            return .compare(CompareCard(topic: s.title, rows: s.series.map { ($0.label, t($0.value)) },
                                        pick: s.highlight))
        case .bar, .compare:
            let h = s.series[s.highlight]
            let others = s.series.enumerated().filter { $0.offset != s.highlight }.map { "\($0.element.label) \(t($0.element.value))" }
            return .answer(AnswerCard(hero: s.takeaway, lines: [cut("\(h.label) \(t(h.value))"), cut(others.joined(separator: " · "))]))
        case .trend, .spark:
            let a = s.series.first!, b = s.series.last!
            let lo = s.series.min { $0.value < $1.value }!, hi = s.series.max { $0.value < $1.value }!
            return .answer(AnswerCard(hero: s.takeaway, lines: [cut("\(a.label) \(t(a.value)) → \(b.label) \(t(b.value))"),
                                                                  cut("Low \(t(lo.value)) · high \(t(hi.value))")]))
        case .progress:
            let v = s.series[0].value, target = s.target ?? 1
            return .answer(AnswerCard(hero: s.takeaway, lines: [cut("\(t(v)) of \(t(target)) · \(LensChartSpec.progressPercent(value: v, target: target))%")]))
        }
    }
}



// MARK: - Codable (phone history, BIG_ROUND_PLAN §4 "The HistoryStore chart record")

extension LensChartSpec: Codable {}

// MARK: - Bitmap size rule (CHART_SPEC §2 "Height fit"), pure

/// The bitmap heights a chart frame can use. Pure mirror of the design file's `LensChartLayout`
/// so the estimator (Lens/HeightEstimator.swift) and the app renderer (Visual/) agree.
enum LensChartBitmapSize: String, Equatable, Sendable, CaseIterable {
    /// 552 × 184: 32 px title band + 152 px plot (Lens position Low, no note row).
    case full
    /// 552 × 136: no title band (Middle, or one note row).
    case compact

    var height: Double { self == .full ? 184 : 136 }
    static let width: Double = 552
}

enum LensChartFrameFit {
    /// Gap between the bitmap and the takeaway heading, and the heading's line height.
    static let gapToTakeaway: Double = 6
    static let takeawayHeight: Double = 48

    /// Space left for the bitmap: 600 − 28 − lift − 80 rail − 10 − notes × 42 − 48 heading − 6 − 240.
    static func available(lift: Double, noteRows: Int) -> Double {
        600 - 28 - lift - 80 - 10 - Double(noteRows) * 42 - takeawayHeight - gapToTakeaway - 240
    }

    /// nil = does not fit: the text fallback goes up instead (CHART_SPEC §7 case 1).
    static func fit(lift: Double, noteRows: Int) -> LensChartBitmapSize? {
        let room = available(lift: lift, noteRows: noteRows)
        if room >= LensChartBitmapSize.full.height { return .full }
        if room >= LensChartBitmapSize.compact.height { return .compact }
        return nil
    }

    /// The frame's content height (no plate): bitmap + 6 + 48 (CHART_SPEC §11 item 4).
    static func contentHeight(_ size: LensChartBitmapSize) -> Double { size.height + gapToTakeaway + takeawayHeight }
}

// MARK: - Takeaway rules (CHART_SPEC §1 glyphs, §6 "add when integrating")

enum LensChartTakeaway {
    /// `↑` / `↓` are unverified on the glasses' font [HW C3]: rewritten to words before validation.
    static func rewriteArrows(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "↑", with: "up ").replacingOccurrences(of: "↓", with: "down ")
        t = t.replacingOccurrences(of: "▲", with: "up ").replacingOccurrences(of: "▼", with: "down ")
        return t.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// True when the raw takeaway would be cut AND holds a digit: a number is never cut (LX §5.1),
    /// so the card goes up as its text fallback with the title as the hero instead.
    static func wouldCutANumber(_ raw: String) -> Bool {
        let cleaned = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return cleaned.count > LensChartLimits.takeaway && cleaned.contains(where: \.isNumber)
    }

    /// Every number in the takeaway must match the chart: a series value, the target, target − value
    /// (progress), a whole-number percentage change first → last (spark, trend), or a number in a
    /// series label ("3pm"). A token matches when the candidate rounded to the token's own decimals
    /// equals it; "k" / "m" suffixes scale the token. Returns false when any number is unmatched.
    static func numbersMatchSeries(_ spec: LensChartSpec) -> Bool {
        let tokens = ArithmeticCheck.numberTokens(in: spec.takeaway)
        guard !tokens.isEmpty else { return true }
        var candidates = spec.series.map(\.value)
        if let t = spec.target {
            candidates.append(t)
            if let v = spec.series.first?.value { candidates.append(t - v); candidates.append(v / t * 100) }
        }
        if spec.series.count >= 2, let a = spec.series.first?.value, let b = spec.series.last?.value, a != 0 {
            candidates.append(((b - a) / abs(a) * 100).rounded())
        }
        for p in spec.series {
            for t in ArithmeticCheck.numberTokens(in: p.label) {
                if let v = t.value { candidates.append(NSDecimalNumber(decimal: v).doubleValue) }
            }
        }
        for token in tokens {
            guard let raw = token.value else { return false }
            var value = abs(NSDecimalNumber(decimal: raw).doubleValue)
            let scale = suffixScale(after: token.range, in: spec.takeaway)
            value *= scale
            let digits = scale == 1 ? token.fractionDigits : token.fractionDigits + (scale == 1_000 ? 3 : 6)
            let matched = candidates.contains { c in
                let p = pow(10.0, Double(min(digits, 6)))
                return abs((abs(c) * p).rounded() / p - value) < 0.000_1
            }
            if !matched { return false }
        }
        return true
    }

    private static func suffixScale(after range: Range<String.Index>, in s: String) -> Double {
        guard range.upperBound < s.endIndex else { return 1 }
        switch s[range.upperBound] {
        case "k", "K": return 1_000
        case "m", "M":
            // "5m" is millions only when no letter follows ("5 min" / "5mi" are units).
            let next = s.index(after: range.upperBound)
            if next < s.endIndex, s[next].isLetter { return 1 }
            return 1_000_000
        default: return 1
        }
    }
}

extension LensChartFallback {
    /// The fallback as ordinary lens content (K1 answer or K3 compare), numbers written by the phone.
    /// `hero` replaces the takeaway as the answer hero (a takeaway that would cut a number).
    static func content(for s: LensChartSpec, hero: String? = nil) -> LensContent {
        switch card(for: s) {
        case .answer(let a):
            return .answer(hero: hero ?? a.hero, lines: a.lines, provenance: nil)
        case .compare(let c):
            return .compare(topic: c.topic, rows: c.rows.map { CompareRow(label: $0.label, value: $0.value) },
                            pick: c.pick, provenance: nil)
        }
    }
}
