// Conservative text fitting for the lens (STABILITY_SPEC §4.4-§4.6; Build A A17). Owner: L.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Every string drawn in a lens row is
// measured against a width table with a safety margin, and the PHONE ellipsizes (never the lens).
// Values (numbers, prices, heroes, compare values) are never cut: the validator refuses instead.
//
// Every pixel constant here is [HW H1]: a v1 proxy until the Lens ruler (Lens/LensRuler.swift,
// Developer > Lens ruler) has been photographed through the glasses. Nothing here is measured.

import Foundation

/// The four DAT text roles the lens draws (heading, body, meta, button label).
enum LensTextStyle: String, Codable, Sendable, CaseIterable {
    case heading, body, meta, button
}

/// Width table: pixels per character per style, plus the rail chrome (STABILITY_SPEC §4.4).
struct LensWidthTable: Equatable, Sendable {
    /// Spec-consistent v1 (LENS_EXPERIENCE.md: body 26 cpl in 512 px; heading 20 cpl; meta 34 cpl).
    var headingPx: Double = 25.6
    var bodyPx: Double = 19.7
    var metaPx: Double = 15.1
    var buttonPx: Double = 19.7
    /// Middle dot, ellipsis-free punctuation (".,:;'!|") count this share of a character.
    var narrowFactor: Double = 0.5
    /// State glyph (LensMetrics.iconHeight).
    var glyph: Double = 32
    /// The quiet icon after the state word (STABILITY_SPEC §4.2): icon + gap.
    var quietGlyph: Double = 40
    /// Horizontal padding inside an outline button (was 32 in v0).
    var buttonChrome: Double = 48
    var buttonIcon: Double = 32
    var buttonGap: Double = 8
    /// Safety margin: 1.25 until the ruler is measured; 1.10 after (§4.6).
    var margin: Double = 1.25
    /// `RailWidthCache.key` -> px (1 = shown whole on the ruler, 999 = cut) [HW H1].
    var measuredRails: [String: Double] = [:]
    /// Part of the rail cache key: a calibration change re-decides every rail.
    var version = "conservative"
    /// Calibrated longest button label shown whole (nil = unmeasured).
    var buttonMaxChars: Int?

    /// Lens plate inner width: 600 − 2 × 24 root − 2 × 20 plate padding.
    static let plateWidth: Double = 512
    /// Note row: the plate width less a leading glyph and its gap.
    static var noteWidth: Double { plateWidth - LensMetrics.iconHeight - LensMetrics.gapInline }

    static let conservative = LensWidthTable()

    /// The v0 proxy (`useConservativeWidths` off): the pre-Build A rail constants, cpl 20/26/34 and
    /// no margin. Kept so one switch restores the old behaviour on the glasses without a rebuild.
    static let v0 = LensWidthTable(headingPx: 512.0 / 20, bodyPx: 512.0 / 26, metaPx: 512.0 / 34, buttonPx: 14,
                                   narrowFactor: 0.5, glyph: 24, quietGlyph: 104, buttonChrome: 32, buttonIcon: 32,
                                   buttonGap: 8, margin: 1.0, measuredRails: [:], version: "v0", buttonMaxChars: nil)

    /// STABILITY_SPEC §4.6: the founder's ruler readings. `pxPerChar = 512 / cpl`, margin 1.10, and
    /// every rail marked on the ruler pages pinned to fit (1) or stack (999).
    static func calibrated(_ c: LensCalibration) -> LensWidthTable {
        var t = LensWidthTable()
        t.headingPx = plateWidth / Double(max(1, c.headingCpl))
        t.bodyPx = plateWidth / Double(max(1, c.bodyCpl))
        t.metaPx = plateWidth / Double(max(1, c.metaCpl))
        t.buttonPx = t.bodyPx
        t.margin = 1.10
        t.measuredRails = c.railsWhole.mapValues { $0 ? 1 : 999 }
        t.version = "cal:\(c.measuredAt)"
        t.buttonMaxChars = c.buttonMaxChars
        return t
    }

    /// The table the app uses (LensController sets it from the settings): a saved calibration wins,
    /// else conservative, else (switch off) v0. Read by the rail cache and the height estimator.
    nonisolated(unsafe) static var current: LensWidthTable = .conservative

    static func active(useConservative: Bool, calibration: LensCalibration?) -> LensWidthTable {
        if let calibration { return .calibrated(calibration) }
        return useConservative ? .conservative : .v0
    }

    // MARK: Widths

    func pxPerChar(_ style: LensTextStyle) -> Double {
        switch style {
        case .heading: return headingPx
        case .body: return bodyPx
        case .meta: return metaPx
        case .button: return buttonPx
        }
    }

    static let narrowCharacters: Set<Character> = ["·", ".", ",", ":", ";", "'", "!", "|", "’"]

    /// Raw estimate in px (no margin). Wide East Asian glyphs count 2; the ellipsis counts 1.
    func width(_ text: String, _ style: LensTextStyle) -> Double {
        let px = pxPerChar(style)
        var w: Double = 0
        for ch in text {
            if Self.narrowCharacters.contains(ch) { w += px * narrowFactor; continue }
            if let u = ch.unicodeScalars.first, LensText.isWide(u) { w += 2 * px } else { w += px }
        }
        return w
    }

    /// `width × margin <= available`.
    func fits(_ text: String, _ style: LensTextStyle, in available: Double) -> Bool {
        width(text, style) * margin <= available
    }

    /// Characters per line: floor(available / (pxPerChar × margin)).
    func cpl(_ style: LensTextStyle, in available: Double) -> Int {
        max(1, Int((available / (pxPerChar(style) * margin) + 1e-9).rounded(.down)))
    }

    /// Cut at a word boundary and append "…" (U+2026) so the result fits (STABILITY_SPEC §4.5). nil
    /// when even one word plus "…" does not fit, or when `isValue` and the text does not fit (values
    /// are never cut). A token holding a digit, a currency sign, `%`, `°` or `:` is never split:
    /// cutting happens only between words, so such a token is dropped with the rest of the text.
    func ellipsized(_ text: String, _ style: LensTextStyle, in available: Double, isValue: Bool = false) -> String? {
        if fits(text, style, in: available) { return text }
        guard !isValue else { return nil }
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var kept: [String] = []
        for w in words {
            let candidate = (kept + [w]).joined(separator: " ") + LensText.ellipsis
            if fits(candidate, style, in: available) { kept.append(w) } else { break }
        }
        // Never end on a dangling separator ("Dry · …").
        let separators: Set<String> = ["·", "-", "–", "—", ",", ":", ";", "/", "+", "&"]
        while let last = kept.last, separators.contains(last) { kept.removeLast() }
        while let last = kept.last, last.hasSuffix(",") || last.hasSuffix(":") || last.hasSuffix(";") {
            kept[kept.count - 1] = String(last.dropLast())
            if kept[kept.count - 1].isEmpty { kept.removeLast() }
        }
        guard !kept.isEmpty else { return nil }
        return kept.joined(separator: " ") + LensText.ellipsis
    }

    // MARK: Rails (§4.4)

    /// The lens rail word: the state word only (quiet is an icon on the lens, STABILITY_SPEC §4.2).
    static func lensWord(_ rail: LensRail) -> String { rail.word.text }

    /// State glyph + gap + word (+ the quiet icon).
    func clusterWidth(_ rail: LensRail) -> Double {
        glyph + LensMetrics.gapInline + width(Self.lensWord(rail), .body) + (rail.quiet ? quietGlyph : 0)
    }

    /// One outline button: chrome + optional icon + label.
    func buttonWidth(_ label: String, hasIcon: Bool) -> Double {
        buttonChrome + (hasIcon ? buttonIcon : 0) + width(label, .button)
    }

    func buttonWidth(_ action: LensAction, label: String? = nil) -> Double {
        buttonWidth(label ?? action.label, hasIcon: action.glyph != nil)
    }

    /// The button row on its own (a stacked rail): primary + gap + secondary.
    func buttonsRowWidth(_ rail: LensRail, labels: [LensAction: String] = [:]) -> Double {
        var w = buttonWidth(rail.primary, label: labels[rail.primary])
        if let s = rail.secondary, s != rail.primary { w += buttonGap + buttonWidth(s, label: labels[s]) }
        return w
    }

    /// The whole rail on one row (no margin): cluster + 12 + buttons.
    func railWidth(_ rail: LensRail, labels: [LensAction: String] = [:]) -> Double {
        if let m = measuredRails[RailWidthCache.key(rail)] { return m }
        return clusterWidth(rail) + LensMetrics.gapRail + buttonsRowWidth(rail, labels: labels)
    }

    /// True when the rail fits one row: `railWidth × margin <= 552`.
    func railFits(_ rail: LensRail, labels: [LensAction: String] = [:]) -> Bool {
        railWidth(rail, labels: labels) * margin <= LensMetrics.railMaxWidth
    }
}

/// One `lens_text_cut` record (STABILITY_SPEC §4.5): which field was ellipsized and by how much.
/// Never carries the text itself.
struct LensTextCut: Equatable, Sendable {
    let field: String
    let fromLength: Int
    let toLength: Int
}
