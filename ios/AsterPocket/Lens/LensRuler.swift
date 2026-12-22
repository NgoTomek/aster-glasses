// Developer > Lens ruler (STABILITY_SPEC §4.6; hardware test H1). Owner: L.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Four pages the founder photographs
// through the glasses once; the phone then learns real widths (`LensCalibration`, read by
// `LensWidthTable.calibrated`). Each row is drawn exactly as production draws that style
// (Glasses/LensCardsRenderer.swift `makeRulerView`). The pages are dev frames: they fit the 600 px
// canvas but not the y >= 240 glance rule. Ids `dev:ruler:<n>`, rail `Mic off · Done` (Done clears).
// Nothing here is a hardware claim: the numbers are what the photos will show.

import Foundation

enum LensRuler {
    static let pageCount = 4
    static let idPrefix = "dev:ruler:"

    /// Tabular digit strings: the founder reads "the first line ends at digit N".
    static let headingDigits = digits(29)
    static let bodyDigits = digits(33)
    static let metaDigits = digits(40)
    static let wordLine = "Listening Listening Listening"

    struct Button: Equatable, Sendable {
        var label: String
        var icon: LensGlyph?
    }

    enum Row: Equatable, Sendable {
        /// One text row in a production style.
        case text(String, LensPlateStyle)
        /// A rail drawn as a content row, forced unstacked (state cluster + buttons on one row).
        case rail(LensRail)
        /// A button group (no state cluster).
        case buttons([Button])
    }

    /// Page 1 Type, 2 Rails A, 3 Rails B, 4 Buttons (STABILITY_SPEC §4.6 table).
    static func rows(page: Int) -> [Row] {
        switch page {
        case 1:
            return [.text(headingDigits, .heading), .text(bodyDigits, .body), .text(metaDigits, .meta), .text(wordLine, .body)]
        case 2:
            return railsA.map { .rail($0) }
        case 3:
            return railsB.map { .rail($0) }
        case 4:
            return buttonRows.map { .buttons($0) }
        default:
            return []
        }
    }

    static let railsA: [LensRail] = [
        LensRail(.listening, primary: .pause, secondary: .goQuiet),
        LensRail(.listening, primary: .done, secondary: .sources),
        LensRail(.working, primary: .hide, secondary: .cancel),
    ]

    static let railsB: [LensRail] = [
        LensRail(.offline, primary: .tryAgain, secondary: .done),
        LensRail(.listening, primary: .notNow, secondary: .save),
        LensRail(.connecting, primary: .pause),
        LensRail(.listening, primary: .pause, quiet: true),
    ]

    /// Every rail on pages 2-3 (the calibration screen asks "shown whole?" for each).
    static var rails: [LensRail] { railsA + railsB }

    /// Labels of 4, 5, 6, 7, 8 and 10 characters, with and without an icon.
    static let buttonRows: [[Button]] = [
        [Button(label: "Abcd", icon: .checkmark), Button(label: "Abcd", icon: nil)],
        [Button(label: "Abcde", icon: .checkmark), Button(label: "Abcde", icon: nil)],
        [Button(label: "Abcdef", icon: .checkmark), Button(label: "Abcdef", icon: nil)],
        [Button(label: "Abcdefg", icon: .checkmark), Button(label: "Abcdefg", icon: nil)],
        [Button(label: "Abcdefgh", icon: .checkmark), Button(label: "Abcdefghij", icon: nil)],
    ]

    /// The rail under every ruler page: Done clears the page.
    static let rail = LensRail(.micOff, primary: .done)

    /// The frame sent for a page (content nil: the renderer draws `rows(page:)` from the id).
    static func frame(page: Int, lift: Double = 0) -> LensFrame {
        LensFrame(id: idPrefix + String(page), cls: .content, content: nil, note: nil, rail: rail, lift: lift)
    }

    /// The page number of a ruler frame id, or nil.
    static func page(of frameId: String) -> Int? {
        guard frameId.hasPrefix(idPrefix), let n = Int(frameId.dropFirst(idPrefix.count)), (1...pageCount).contains(n) else {
            return nil
        }
        return n
    }

    /// Height of one row (production line heights; a rail or button row is a rail row).
    static func rowHeight(_ row: Row) -> Double {
        switch row {
        case .text(_, .heading): return LensMetrics.lineHeightHero
        case .text(_, .body): return LensMetrics.lineHeightBody
        case .text(_, .meta): return LensMetrics.lineHeightMeta
        case .rail, .buttons: return LensMetrics.railHeight
        }
    }

    /// Estimated top of a page (the rows above the rail, one stack gap apart) [HW H1].
    static func estimatedTop(page: Int, lift: Double = 0) -> Double {
        let r = rows(page: page)
        let content = r.reduce(0) { $0 + rowHeight($1) } + LensMetrics.gapStack * Double(r.count)
        return LensMetrics.canvas - LensMetrics.rootBottom - lift - LensMetrics.railHeight - content
    }

    private static func digits(_ n: Int) -> String {
        String((0..<n).map { Character(String(($0 + 1) % 10)) })
    }
}

// MARK: - Patch M4: Picture sizes page (docs/visuals-m4/SPEC.md §4.3.1 [HW]; BUILD_PLAN P1 item 8)

/// Developer › Lens ruler › Picture sizes: full-screen bitmaps of 16, 32 and 64 KB, each sent `repeats` times, each
/// send logged as `picture_view {level:"full", kb, bytes, ms, n, probe:true}`. Nothing above 18 KB has been measured
/// on the glasses; the founder runs this page and the full-screen size follows the measured send times (SPEC §4.3.1).
/// The plan and the summary are PURE; the bitmaps are drawn by LensPictureSizeBitmaps (Glasses/LensV2Renderer.swift).
enum LensPictureSizeProbe {
    static let sizesKB = [16, 32, 64]
    static let repeats = 5
    static let idPrefix = "dev:pictures:"
    static let keyPrefix = "probe:picture:"

    struct Step: Equatable, Sendable {
        var kilobytes: Int
        /// 1-based repetition.
        var n: Int
        var frameId: String { LensPictureSizeProbe.idPrefix + "\(kilobytes):\(n)" }
    }

    /// 16 KB × 5, then 32 KB × 5, then 64 KB × 5.
    static func plan(sizes: [Int] = sizesKB, repeats: Int = repeats) -> [Step] {
        sizes.flatMap { kb in (1...max(1, repeats)).map { Step(kilobytes: kb, n: $0) } }
    }

    static func key(kilobytes: Int) -> String { keyPrefix + "\(kilobytes)" }
    static func isProbeKey(_ key: String) -> Bool { key.hasPrefix(keyPrefix) }
    static func isProbeFrame(_ frameId: String) -> Bool { frameId.hasPrefix(idPrefix) }

    /// p50 send time (ms) per size, from `(kilobytes, ms)` results of successful sends.
    static func p50ByKB(_ results: [(kilobytes: Int, ms: Double)]) -> [Int: Double] {
        var out: [Int: Double] = [:]
        for kb in Set(results.map(\.kilobytes)) {
            let s = results.filter { $0.kilobytes == kb }.map(\.ms).sorted()
            guard !s.isEmpty else { continue }
            out[kb] = s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
        }
        return out
    }

    /// The largest size whose p50 stays within `VisualLimits.sendTimeP50StepDownSeconds` (nil = none did).
    static func largestWithinBudget(_ p50: [Int: Double]) -> Int? {
        p50.filter { $0.value <= VisualLimits.sendTimeP50StepDownSeconds * 1000 }.keys.max()
    }

    /// One line for the page: "16 KB 820 ms · 32 KB 1.1 s · 64 KB 2.3 s".
    static func summary(_ p50: [Int: Double]) -> String {
        p50.keys.sorted().map { kb in
            let ms = p50[kb] ?? 0
            return "\(kb) KB " + (ms >= 1000 ? String(format: "%.1f s", ms / 1000) : "\(Int(ms.rounded())) ms")
        }.joined(separator: " · ")
    }
}
