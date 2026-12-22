// Lens v2 model, budget checker, fitter and zone-diff send policy (design/lens-v2/LENS_V2_SPEC.md §2-§7),
// ported from design/lens-v2/LensV2.swift and adjusted on 2 Oct:
// the FULL display, Jarvis-style: one hero answer prominent and centred, supporting details arranged
// around it, thin structure, generous spacing, only the relevant details. The 280-character / 13-row
// Still maximum is a CEILING, not a target: the fitter stops adding context at a comfort level well
// below it (`LV2Budget.comfortFill`, `comfortChars`).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). The DAT tree is built by
// Glasses/LensV2Renderer.swift; what goes into a frame is Lens/LensV2Composer.swift.
//
// Every px / cpl number is a design token on the 600x600 canvas measured with the ACTIVE width table
// (`LensWidthTable.current`: the Lens ruler calibration when saved, else conservative). All of them are
// [HW H1] until the ruler photos and MockDisplayKit confirm the real type ramp.

import Foundation

// MARK: - Tokens

/// Density mode (spec §2). Chosen on the phone from motion with 10 s hysteresis (`LensMotionClassifier`).
enum LV2Mode: String, Sendable, Equatable, CaseIterable {
    /// Walking, or no motion signal (the default). Nothing above y = 168; everything bottom-anchored,
    /// the hero row last (nearest the rail).
    case moving
    /// Stationary > 10 s, or a memo running. The whole lens from y = 24.
    case still
}

enum LV2Style: String, Sendable, Equatable {
    case heading, body, meta
    var width: LensTextStyle {
        switch self {
        case .heading: return .heading
        case .body: return .body
        case .meta: return .meta
        }
    }
    var lineHeight: Double {
        switch self {
        case .heading: return LV2.lineHeading
        case .body: return LV2.lineBody
        case .meta: return LV2.lineMeta
        }
    }
}

enum LV2Tone: String, Sendable, Equatable { case primary, secondary }

/// Horizontal placement of a row: the hero is centred (Jarvis HUD), everything else reads from the left.
enum LV2Align: String, Sendable, Equatable { case leading, center }

/// Spec §5.4 drop order. When a frame is too tall the fitter drops, in this order: the strip, then
/// `.source` rows, then `.detail` rows, then `.old` rows (oldest first), then `.context` groups.
/// `.never`: the rail word, the REC line, privacy / mic-truth notes, the hero, the current step, the
/// newest caption, a memory fact.
enum LV2Drop: Int, Sendable, Equatable, Comparable, CaseIterable {
    case never = 0, source, detail, old, context
    static func < (a: LV2Drop, b: LV2Drop) -> Bool { a.rawValue < b.rawValue }
    /// The fitter's order (spec §5.4 steps 2-5; the strip is step 1).
    static let order: [LV2Drop] = [.source, .detail, .old, .context]
}

enum LV2 {
    static let canvas: Double = 600
    static let side: Double = 24
    static let top: Double = 24
    static let bottom: Double = 28
    /// Moving: root top inset. The clear band is guaranteed by layout, not by a spacer box.
    static let movingTop: Double = 168
    static let inner: Double = 552
    /// Between rows inside one group (balance: a little air in Still).
    static func gapRow(_ m: LV2Mode) -> Double { m == .still ? 4 : 2 }
    /// Between groups in MAIN and between regions (balance: generous in Still).
    static func gapGroup(_ m: LV2Mode) -> Double { m == .still ? 16 : 10 }
    static let gapRegion: Double = 10
    static let gapInline: Double = 8
    static let gutter: Double = 16
    static let kvGutter: Double = 12
    static let plateV: Double = 4
    static let plateH: Double = 12
    static let indent: Double = 40
    static let icon: Double = 32
    static let markSlot: Double = 32
    static let stripH: Double = 32
    static let railH: Double = 80
    /// The stacked rail is two root children (state cluster 40 · button row 80) with the root's region gap
    /// between them, as v1's `HeightEstimator.stackedRailHeight` (40 + 10 + 80).
    static let railStackedH: Double = 130
    static let lineHeading: Double = 48
    static let lineBody: Double = 40
    static let lineMeta: Double = 32
    /// Photo half-panel (picture screen, Still only).
    static let photoSide: Double = 264
}

/// Lens v2 icons (all present in the DAT 1.0.0 `IconName` enum; mapped in Glasses/LensV2Renderer.swift,
/// SF Symbols for the phone mirror and the previews).
enum LV2Glyph: String, Sendable, Equatable, CaseIterable {
    case speechBubble, speechBubbleOff, threeDotSpeechBubble, threeDotsHorizontal, speakerWithTwoArcs, speakerOff
    case checkmark, checkmarkCircle, x, plus, star, exclamationTriangle, exclamationCircle
    case globe, pencil, calendar, clock, cloud, cloudRain, sun, person, arrowRight, arrowULeft, caretDown
    case padlock, triangleRight, pause, retry, info, lightBulb, eye, picture, list, threePeople

    static func from(_ g: LensGlyph) -> LV2Glyph {
        switch g {
        case .speechBubble: return .speechBubble
        case .threeDotSpeechBubble: return .threeDotSpeechBubble
        case .threeDotsHorizontal: return .threeDotsHorizontal
        case .speakerWithTwoArcs: return .speakerWithTwoArcs
        case .speechBubbleOff: return .speechBubbleOff
        case .twoArrowsClockwise: return .retry
        case .iCircle: return .info
        case .x: return .x
        case .arrowULeft: return .arrowULeft
        case .globeWesternHemisphere: return .globe
        case .pencil: return .pencil
        case .checkmarkCircle: return .checkmarkCircle
        case .checkmark: return .checkmark
        case .starFilled, .starOutline: return .star
        case .exclamationTriangle: return .exclamationTriangle
        case .exclamationCircle: return .exclamationCircle
        case .twoLinesParallel: return .pause
        case .arrowRight: return .arrowRight
        case .caretDown: return .caretDown
        case .eye: return .eye
        case .speakerOff: return .speakerOff
        }
    }

    /// SF Symbol for the phone mirror and the macOS previews (an approximation of the lens icon).
    var sfSymbol: String {
        switch self {
        case .speechBubble: return "bubble.left"
        case .speechBubbleOff: return "mic.slash"
        case .threeDotSpeechBubble: return "ellipsis.bubble"
        case .threeDotsHorizontal: return "ellipsis"
        case .speakerWithTwoArcs: return "speaker.wave.2"
        case .speakerOff: return "speaker.slash"
        case .checkmark: return "checkmark"
        case .checkmarkCircle: return "checkmark.circle"
        case .x: return "xmark"
        case .plus: return "plus"
        case .star: return "star"
        case .exclamationTriangle: return "exclamationmark.triangle"
        case .exclamationCircle: return "exclamationmark.circle"
        case .globe: return "globe"
        case .pencil: return "pencil"
        case .calendar: return "calendar"
        case .clock: return "clock"
        case .cloud: return "cloud"
        case .cloudRain: return "cloud.rain"
        case .sun: return "sun.max"
        case .person: return "person"
        case .arrowRight: return "arrow.right"
        case .arrowULeft: return "arrow.uturn.left"
        case .caretDown: return "chevron.down"
        case .padlock: return "lock"
        case .triangleRight: return "play"
        case .pause: return "pause"
        case .retry: return "arrow.clockwise"
        case .info: return "info.circle"
        case .lightBulb: return "lightbulb"
        case .eye: return "eye"
        case .picture: return "photo"
        case .list: return "list.bullet"
        case .threePeople: return "person.3"
        }
    }
}

// MARK: - Model

struct LV2Text: Equatable, Sendable {
    var text: String
    var style: LV2Style
    var tone: LV2Tone
    init(_ text: String, _ style: LV2Style = .meta, _ tone: LV2Tone = .primary) {
        self.text = text; self.style = style; self.tone = tone
    }
    /// meta primary (the default row)
    static func m(_ s: String) -> LV2Text { LV2Text(s, .meta, .primary) }
    /// meta secondary (labels, times, sources, done / old rows)
    static func ms(_ s: String) -> LV2Text { LV2Text(s, .meta, .secondary) }
    /// body primary (the current / newest thing; <= 2 per frame)
    static func b(_ s: String) -> LV2Text { LV2Text(s, .body, .primary) }
    /// body secondary (speaker label on the newest caption)
    static func bs(_ s: String) -> LV2Text { LV2Text(s, .body, .secondary) }
    /// heading (the one answer; <= 1 per frame)
    static func h(_ s: String) -> LV2Text { LV2Text(s, .heading, .primary) }
}

/// One row: [icon | text mark] [lead] main ...... [trailing]. A plate marks "you are here".
struct LV2Line: Equatable, Sendable {
    var glyph: LV2Glyph?
    var filled = false
    /// A text glyph in the icon slot ("●" REC, "4" step number). There is no `circle` icon in 1.0.0 [HW G1].
    var mark: String?
    var lead: LV2Text?
    var main: LV2Text
    var trailing: LV2Text?
    var plate = false
    var indent = false
    /// 1 for every row except: your words (2), last words (3), a memory fact (3), newest caption (2).
    var maxLines = 1
    /// Values, codes, memory facts: never cut. Too long -> the checker refuses the frame.
    var neverCut = false
    var align: LV2Align = .leading
    var drop: LV2Drop = .never
}

/// One column of a column-major table (spec §3.4). Every cell is one line.
struct LV2Column: Equatable, Sendable {
    var header: String?
    var cells: [LV2Text]
    var icons: [LV2Glyph?] = []
    var grow: Double = 0
    init(_ header: String? = nil, _ cells: [LV2Text], icons: [LV2Glyph?] = [], grow: Double = 0) {
        self.header = header; self.cells = cells; self.icons = icons; self.grow = grow
    }
}

struct LV2Pane: Equatable, Sendable {
    var grow: Double
    var blocks: [LV2Block]
    init(_ grow: Double = 1, _ blocks: [LV2Block]) { self.grow = grow; self.blocks = blocks }
}

/// A phone-fetched picture (Patch A2 "show me…", definition pictures). `full`: the whole width (552 px) at
/// `height`; else a 264 px half-panel with `beside` next to it. `twin` is the text-only version, used in
/// Moving, without `flagLensImages`, or when the picture is not held [HW C1].
struct LV2Photo: Equatable, Sendable {
    var key: String
    var full: Bool
    var height: Double
    var beside: [LV2Block]
    var twin: [LV2Block]
}

indirect enum LV2Block: Equatable, Sendable {
    case row(LV2Line)
    case table([LV2Column])
    case panes([LV2Pane])
    case photo(LV2Photo)

    /// Row shorthand.
    static func r(_ main: LV2Text, _ glyph: LV2Glyph? = nil, filled: Bool = false, mark: String? = nil,
                  lead: LV2Text? = nil, trailing: LV2Text? = nil, plate: Bool = false, indent: Bool = false,
                  lines: Int = 1, neverCut: Bool = false, align: LV2Align = .leading, drop: LV2Drop = .never) -> LV2Block {
        .row(LV2Line(glyph: glyph, filled: filled, mark: mark, lead: lead, main: main, trailing: trailing, plate: plate,
                     indent: indent, maxLines: lines, neverCut: neverCut, align: align, drop: drop))
    }

    var line: LV2Line? { if case .row(let l) = self { return l }; return nil }
}

/// Where a group sits around the hero (Jarvis layout). Still: above · hero · below · footer, the MAIN block
/// centred between the strip and the rail. Moving: above · below · hero · footer (the hero nearest the rail,
/// spec §2). `footer` is the status / mic-truth note, always right above the rail (as in v1).
enum LV2Placement: String, Sendable, Equatable { case above, hero, below, footer }

/// MAIN is a list of groups; a group is a list of blocks.
struct LV2Group: Equatable, Sendable {
    var blocks: [LV2Block]
    var placement: LV2Placement
    /// `.context`: the whole group may go (spec §5.4 step 5); rows inside carry their own rank.
    var drop: LV2Drop
    /// A short tag for tests and logs ("hero", "today", "recent").
    var tag: String

    init(_ tag: String, _ placement: LV2Placement, drop: LV2Drop = .never, _ blocks: [LV2Block]) {
        self.tag = tag; self.placement = placement; self.drop = drop; self.blocks = blocks
    }
}

struct LV2StripItem: Equatable, Sendable {
    var glyph: LV2Glyph
    var text: String
}

/// The rail is UNCHANGED from LENS_EXPERIENCE §3.2 (spec §3.4): the renderer reuses
/// `LensFrameRenderer.stateCluster` / `buttonGroup`, so mic truth and focus rules stay exactly v1's.
struct LV2Rail: Equatable, Sendable {
    var rail: LensRail
    var stacked: Bool
    /// Choice buttons show their option (LensChoices).
    var labels: [LensAction: String] = [:]
}

/// Send classes (spec §7). The class of the changed zone decides how soon a frame may go.
enum LV2SendClass: String, Sendable, Equatable {
    case content, image, liveText, panel, ambient
}

struct LV2Frame: Equatable, Sendable {
    /// The screen name (logs, tests, previews): "answer", "progress", "idle" …
    var screen: String
    var mode: LV2Mode
    /// Still: <= 3 ambient items. Moving: <= 1.
    var strip: [LV2StripItem]
    /// In render order (top to bottom).
    var main: [LV2Group]
    var rail: LV2Rail
    var sendClass: LV2SendClass
    /// What the fitter dropped to fit (field tags), for `card_overflow` and tests.
    var dropped: [String] = []
    /// Settings › Lens position (v1 `LensFrame.lift`, Middle = 48 px): added to the root's bottom inset, so
    /// the whole layout sits higher and MAIN's budget shrinks by the same amount [HW H1].
    var lift: Double = 0
    /// Patch M2 V14: rows whose text the fitter cut to fit (`lens_text_cut` for v2 frames).
    var cuts: [LV2Cut] = []

    /// Visible characters (strip + MAIN; the rail excluded), as `card_sent.chars`.
    var visibleCharacters: Int { LV2Check.run(self).chars }

    /// Patch M2 V14 (audit-lens-ui L11): the v2 fields of `card_sent`: the screen, the group tags in render
    /// order, the caption rows, whether a photo was drawn ("ready") or its text twin / nothing, the mode and an
    /// 8-character hash of the visible text (never the text). LensDisplay adds these to `card_sent`.
    var logFields: [String: JSONValue] {
        var captions = 0
        var photo = "none"
        var text: [String] = strip.map(\.text)
        for g in main {
            if g.tag == "captions" { captions += g.blocks.count }
            for b in g.blocks {
                switch b {
                case .row(let l): text.append(([l.lead?.text, l.main.text, l.trailing?.text].compactMap { $0 }).joined(separator: " "))
                case .table(let cols): text += cols.flatMap { $0.cells.map(\.text) }
                case .panes(let panes): text += panes.flatMap { $0.blocks.compactMap { $0.line?.main.text } }
                case .photo(let p):
                    photo = "ready"
                    text += p.beside.compactMap { $0.line?.main.text }
                }
            }
        }
        return ["v2_screen": .string(screen), "v2_groups": .array(main.map { .string($0.tag) }), "mode": .string(mode.rawValue),
                "captions_n": .int(captions), "photo": .string(photo), "text_hash": .string(Self.textHash(text.joined(separator: "\n")))]
    }

    /// FNV-1a 32 of the visible text, 8 hex characters (tells "same card re-sent" from "new text" without the text).
    static func textHash(_ s: String) -> String {
        var h: UInt32 = 0x811c_9dc5
        for b in s.utf8 { h ^= UInt32(b); h = h &* 0x0100_0193 }
        let hex = String(h, radix: 16)
        return String(repeating: "0", count: max(0, 8 - hex.count)) + hex
    }
}

/// Patch M2 V14: one fitted row whose text was cut ("group tag", visible length before and after).
struct LV2Cut: Equatable, Sendable {
    var field: String
    var fromLength: Int
    var toLength: Int
}

// MARK: - Budget (replaces the 110-character cap for v2 frames)

struct LV2Caps: Sendable, Equatable {
    var chars: Int
    var rows: Int
    var columns: Int
    var stripItems: Int
}

enum LV2Budget {
    /// Meta-row equivalent used for the row cap (32 px line + 2 px gap).
    static let rowPx: Double = 34
    /// Spec §5.3 fill rule, balanced (AGENTS.md 2 Oct): a Still frame adds context groups until MAIN is at
    /// least this full, so the lens never shows a black void…
    static let fillTarget: Double = 0.55
    /// …and stops adding optional context before this (breathing room: "not crammed").
    static let comfortFill: Double = 0.85
    /// Optional context is never added past this many visible characters in Still (the ceiling is 280).
    static let comfortChars = 220
    /// Moving: optional context only while the frame stays within this many rows / characters.
    static let movingComfortRows: Double = 4.6
    static let movingComfortChars = 120

    /// Hard ceilings (balance: 280 / 13 in Still is a ceiling, not a target). Moving starts at 6 rows /
    /// 160 characters; G8 (walking glance) may raise it.
    static func caps(_ mode: LV2Mode) -> LV2Caps {
        mode == .still ? LV2Caps(chars: 280, rows: 13, columns: 5, stripItems: 3)
                       : LV2Caps(chars: 160, rows: 6, columns: 4, stripItems: 1)
    }

    static func railHeight(_ rail: LV2Rail) -> Double { rail.stacked ? LV2.railStackedH : LV2.railH }

    /// MAIN height budget: 600 - top - (28 + lift) - rail - the root column's gaps around MAIN. The root puts
    /// one region gap between every pair of children, also next to an empty flex spacer (as v1's `.fixedTop`
    /// note says), so the gaps are counted from LensV2Renderer's real child list:
    ///   Moving: spacer · strip? · MAIN · rail      -> 2 gaps (+1 with the strip)
    ///   Still:  strip? · spacer · MAIN · spacer · rail -> 3 gaps (+1 with the strip)
    /// The gap inside a stacked rail is part of `LV2.railStackedH`.
    static func mainBudget(mode: LV2Mode, rail: LV2Rail, strip: Bool, lift: Double = 0) -> Double {
        let top = mode == .still ? LV2.top : LV2.movingTop
        let stripH = strip ? LV2.stripH + LV2.gapRegion : 0
        let centring = mode == .still ? LV2.gapRegion : 0
        return LV2.canvas - top - LV2.bottom - max(0, lift) - railHeight(rail) - 2 * LV2.gapRegion - stripH - centring
    }

    static func mainBudget(_ f: LV2Frame) -> Double {
        mainBudget(mode: f.mode, rail: f.rail, strip: !f.strip.isEmpty, lift: f.lift)
    }
}

// MARK: - Measuring (the active width table: calibrated by the Lens ruler when saved)

enum LV2Measure {
    static var table: LensWidthTable { LensWidthTable.current }

    /// Estimated width with the table's safety margin.
    static func width(_ t: LV2Text, table: LensWidthTable = LensWidthTable.current) -> Double {
        table.width(t.text, t.style.width) * table.margin
    }

    /// Space left for `main` on a row of `width`.
    static func available(_ l: LV2Line, in width: Double, table: LensWidthTable = LensWidthTable.current) -> Double {
        var avail = width
        if l.indent { avail -= LV2.indent }
        if l.plate { avail -= 2 * LV2.plateH }
        if l.glyph != nil || l.mark != nil { avail -= LV2.icon + LV2.gapInline }
        if let lead = l.lead { avail -= Self.width(lead, table: table) + LV2.gapInline }
        if let tr = l.trailing { avail -= Self.width(tr, table: table) + LV2.gapInline }
        return max(1, avail)
    }

    /// Lines `main` needs (word wrap is approximated by 8 % slack per extra line).
    static func lines(_ l: LV2Line, in width: Double, table: LensWidthTable = LensWidthTable.current) -> Int {
        let avail = available(l, in: width, table: table)
        let w = Self.width(l.main, table: table)
        if w <= avail { return 1 }
        return max(1, Int((w / (avail * 0.92)).rounded(.up)))
    }

    /// The row's text fitted to its `maxLines` (phone-side ellipsis, never the lens's, STABILITY_SPEC §4.5).
    /// A `neverCut` value is returned unchanged (the checker refuses it if it does not fit).
    static func fitted(_ l: LV2Line, in width: Double, table: LensWidthTable = LensWidthTable.current) -> LV2Line {
        guard !l.neverCut, lines(l, in: width, table: table) > l.maxLines else { return l }
        var out = l
        let avail = available(l, in: width, table: table) * (l.maxLines == 1 ? 1 : Double(l.maxLines) * 0.92)
        out.main.text = table.ellipsized(l.main.text, l.main.style.width, in: avail)
            ?? LensText.cutAtWord(l.main.text, limit: max(1, table.cpl(l.main.style.width, in: avail) - 1)).text
        return out
    }

    /// Column-major table width: the widest cell per column + icons + gutters.
    static func tableWidth(_ cols: [LV2Column], table: LensWidthTable = LensWidthTable.current) -> Double {
        let gutter = cols.count == 4 ? LV2.kvGutter : LV2.gutter
        var w = Double(max(0, cols.count - 1)) * gutter
        for c in cols {
            let texts = (c.header.map { [LV2Text.ms($0)] } ?? []) + c.cells
            w += texts.map { Self.width($0, table: table) }.max() ?? 0
            if c.icons.contains(where: { $0 != nil }) { w += LV2.icon + LV2.gapInline }
        }
        return w
    }

    static func tableFits(_ cols: [LV2Column], in width: Double = LV2.inner, table: LensWidthTable = LensWidthTable.current) -> Bool {
        tableWidth(cols, table: table) <= width
    }
}

// MARK: - Checker (spec §5; replaces the 110-character cap for v2 frames)

struct LV2Report: Sendable, Equatable {
    var chars = 0
    var height: Double = 0
    var budget: Double = 0
    var headings = 0
    var bodies = 0
    var plates = 0
    var icons = 0
    var maxColumns = 1
    /// Picture height inside MAIN (not text: the row cap counts text rows only).
    var imageHeight: Double = 0
    var problems: [String] = []
    var notes: [String] = []
    var fill: Double { budget > 0 ? height / budget : 0 }
    var rows: Double { max(0, height - imageHeight) / LV2Budget.rowPx }
    /// Over a hard limit (height, characters, rows, counts). A cut problem alone is not an overflow.
    var overflow = false
}

enum LV2Check {
    static func run(_ f: LV2Frame, table: LensWidthTable = LensWidthTable.current) -> LV2Report {
        var r = LV2Report()
        r.budget = LV2Budget.mainBudget(f)
        r.height = mainHeight(f.main, mode: f.mode, table: table, r: &r)
        r.chars += f.strip.reduce(0) { $0 + $1.text.count }
        let caps = LV2Budget.caps(f.mode)
        func over(_ p: String) { r.problems.append(p); r.overflow = true }
        if f.strip.count > caps.stripItems { over("strip: \(f.strip.count) items > \(caps.stripItems)") }
        if r.chars > caps.chars { over("chars \(r.chars) > \(caps.chars)") }
        if r.headings > 1 { over("headings \(r.headings) > 1") }
        if r.bodies > 2 { over("body texts \(r.bodies) > 2") }
        if r.plates > 1 { over("plates \(r.plates) > 1") }
        if r.icons > (f.mode == .still ? 12 : 6) { over("icons \(r.icons)") }
        if r.maxColumns > caps.columns { over("columns \(r.maxColumns) > \(caps.columns)") }
        if r.height > r.budget + 0.5 { over("MAIN \(Int(r.height)) px > budget \(Int(r.budget)) px") }
        if r.rows > Double(caps.rows) + 0.25 { over(String(format: "rows %.1f > %d", r.rows, caps.rows)) }
        if f.rail.rail.word.text.count > LensBudget.stateWord { r.problems.append("rail word > 9") }
        if f.mode == .still, r.fill < LV2Budget.fillTarget {
            r.notes.append(String(format: "fill %.0f%% < %.0f%%", r.fill * 100, LV2Budget.fillTarget * 100))
        }
        return r
    }

    static func mainHeight(_ groups: [LV2Group], mode: LV2Mode, table: LensWidthTable, r: inout LV2Report) -> Double {
        var h: Double = 0
        for (i, g) in groups.enumerated() {
            h += blocksHeight(g.blocks, width: LV2.inner, mode: mode, table: table, r: &r)
            if i > 0 { h += LV2.gapGroup(mode) }
        }
        return h
    }

    static func blocksHeight(_ blocks: [LV2Block], width: Double, mode: LV2Mode, table: LensWidthTable,
                             r: inout LV2Report) -> Double {
        var h: Double = 0
        for (i, b) in blocks.enumerated() {
            h += blockHeight(b, width: width, mode: mode, table: table, r: &r)
            if i > 0 { h += LV2.gapRow(mode) }
        }
        return h
    }

    static func count(_ t: LV2Text, _ r: inout LV2Report) {
        r.chars += t.text.count
        if t.style == .heading { r.headings += 1 }
        if t.style == .body { r.bodies += 1 }
    }

    static func blockHeight(_ b: LV2Block, width: Double, mode: LV2Mode, table: LensWidthTable, r: inout LV2Report) -> Double {
        switch b {
        case .row(let l):
            if l.plate { r.plates += 1 }
            if l.glyph != nil { r.icons += 1 }
            if let lead = l.lead { count(lead, &r) }
            if let tr = l.trailing { count(tr, &r) }
            count(l.main, &r)
            let lines = LV2Measure.lines(l, in: width, table: table)
            if lines > l.maxLines {
                r.problems.append("\(l.neverCut ? "never-cut value" : "cut") (\(l.main.text.count) chars): \(lines) lines > \(l.maxLines)")
                if l.neverCut { r.overflow = true }
            }
            let shown = min(lines, l.maxLines)
            var h = max(l.main.style.lineHeight * Double(shown), (l.glyph != nil || l.mark != nil) ? LV2.icon : 0)
            if let lead = l.lead { h = max(h, lead.style.lineHeight) }
            if let tr = l.trailing { h = max(h, tr.style.lineHeight) }
            if l.plate { h += 2 * LV2.plateV }
            return h
        case .table(let cols):
            r.maxColumns = max(r.maxColumns, cols.count)
            var rows = 0
            var tallest = LV2.lineMeta
            for c in cols {
                rows = max(rows, c.cells.count + (c.header == nil ? 0 : 1))
                if let hd = c.header { r.chars += hd.count }
                for cell in c.cells { count(cell, &r); tallest = max(tallest, cell.style.lineHeight) }
                r.icons += c.icons.compactMap { $0 }.count
            }
            if !LV2Measure.tableFits(cols, in: width, table: table) {
                r.problems.append("table \(Int(LV2Measure.tableWidth(cols, table: table))) px > \(Int(width)) px")
                r.overflow = true
            }
            return Double(rows) * (tallest + LV2.gapRow(mode)) - LV2.gapRow(mode)
        case .panes(let panes):
            r.maxColumns = max(r.maxColumns, panes.count)
            let total = panes.reduce(0) { $0 + $1.grow }
            let avail = width - Double(max(0, panes.count - 1)) * LV2.gutter
            var h: Double = 0
            for p in panes {
                let pw = avail * p.grow / max(total, 0.001)
                h = max(h, blocksHeight(p.blocks, width: pw, mode: mode, table: table, r: &r))
            }
            return h
        case .photo(let p):
            var scratch = LV2Report()
            // The composer only builds the photo form when it may be drawn (Still, images on, picture held).
            r.imageHeight += p.full ? p.height : max(0, p.height - blocksHeight(p.beside, width: width - LV2.photoSide - LV2.gutter,
                                                                                      mode: mode, table: table, r: &scratch))
            if p.full {
                return p.height + (p.beside.isEmpty ? 0 : LV2.gapRow(mode) + blocksHeight(p.beside, width: width, mode: mode, table: table, r: &r))
            }
            let bw = width - LV2.photoSide - LV2.gutter
            return max(p.height, blocksHeight(p.beside, width: bw, mode: mode, table: table, r: &r))
        }
    }
}

// MARK: - Fitter: optional context (fill rule + comfort), then the hard drop order

enum LV2Fit {
    /// Builds the frame: required groups, then optional groups in priority order while the frame is below
    /// the fill target (Still) or the walking comfort (Moving) and stays within comfort; then the hard
    /// ceiling by the drop order; then render order. Text is fitted to its rows first (phone ellipsis).
    static func layout(screen: String, mode: LV2Mode, strip: [LV2StripItem], required: [LV2Group], optional: [LV2Group],
                       rail: LV2Rail, sendClass: LV2SendClass, lift: Double = 0,
                       table: LensWidthTable = LensWidthTable.current) -> LV2Frame {
        let caps = LV2Budget.caps(mode)
        var f = LV2Frame(screen: screen, mode: mode, strip: Array(strip.prefix(caps.stripItems)),
                         main: required.map { fitText($0, mode: mode, table: table) }, rail: rail, sendClass: sendClass,
                         lift: max(0, lift))
        var cuts: [LV2Cut] = []
        for (g, fitted) in zip(required, f.main) { cuts += textCuts(g, fitted) }
        // Fill rule (spec §5.3, balanced): add context only while it is wanted and stays comfortable.
        for g in optional {
            let fitted = fitText(g, mode: mode, table: table)
            let before = LV2Check.run(ordered(f), table: table)
            if mode == .still {
                guard before.fill < LV2Budget.fillTarget else { break }
            } else {
                guard before.rows < LV2Budget.movingComfortRows else { break }
            }
            var trial = f
            trial.main.append(fitted)
            let after = LV2Check.run(ordered(trial), table: table)
            let comfortable = mode == .still
                ? after.fill <= LV2Budget.comfortFill && after.chars <= LV2Budget.comfortChars
                : after.rows <= LV2Budget.movingComfortRows + 0.4 && after.chars <= LV2Budget.movingComfortChars
            if comfortable, !after.overflow {
                f = trial
                cuts += textCuts(g, fitted)
            }
        }
        f = ordered(f)
        f.cuts = cuts
        var out = fitHard(f, table: table)
        // A cut row the hard fit dropped afterwards is a drop, not a cut.
        let kept = Set(out.main.map(\.tag))
        out.cuts = cuts.filter { kept.contains($0.field) }
        return out
    }

    /// Patch M2 V14: the rows of `original` whose main text `fitted` shortened (same block order).
    static func textCuts(_ original: LV2Group, _ fitted: LV2Group) -> [LV2Cut] {
        var out: [LV2Cut] = []
        for (a, b) in zip(original.blocks, fitted.blocks) {
            guard let la = a.line, let lb = b.line, la.main.text != lb.main.text else { continue }
            out.append(LV2Cut(field: original.tag, fromLength: LensText.visibleLength(la.main.text),
                              toLength: LensText.visibleLength(lb.main.text)))
        }
        return out
    }

    /// Render order: Still above · hero · below · footer; Moving above · below · hero · footer (the hero
    /// nearest the rail, only the status note between them).
    static func ordered(_ f: LV2Frame) -> LV2Frame {
        var out = f
        let above = f.main.filter { $0.placement == .above }
        let hero = f.main.filter { $0.placement == .hero }
        let below = f.main.filter { $0.placement == .below }
        let footer = f.main.filter { $0.placement == .footer }
        out.main = (f.mode == .still ? above + hero + below : above + below + hero) + footer
        return out
    }

    /// Spec §5.4: strip, source rows, detail rows, old rows (oldest first), context groups. Never the
    /// `.never` rows or groups. A frame that still does not fit keeps its overflow (the caller falls back).
    static func fitHard(_ input: LV2Frame, table: LensWidthTable = LensWidthTable.current) -> LV2Frame {
        var f = input
        var guardCount = 0
        while LV2Check.run(f, table: table).overflow, guardCount < 64 {
            guardCount += 1
            if !f.strip.isEmpty {
                f.strip = []
                f.dropped.append("strip")
                continue
            }
            var removed = false
            for rank in LV2Drop.order {
                if rank == .context {
                    if let gi = f.main.lastIndex(where: { $0.drop == .context }) {
                        f.dropped.append(f.main[gi].tag)
                        f.main.remove(at: gi)
                        removed = true
                    }
                } else if removeRow(rank: rank, in: &f) {
                    removed = true
                }
                if removed { break }
            }
            if !removed { break }
        }
        f.main.removeAll { $0.blocks.isEmpty }
        return f
    }

    /// Removes one row of `rank` (the oldest for `.old`, else the last one). Empty groups are removed.
    private static func removeRow(rank: LV2Drop, in f: inout LV2Frame) -> Bool {
        let groupOrder: [Int] = rank == .old ? Array(f.main.indices) : Array(f.main.indices.reversed())
        for gi in groupOrder {
            let blocks = f.main[gi].blocks
            let rowOrder: [Int] = rank == .old ? Array(blocks.indices) : Array(blocks.indices.reversed())
            for bi in rowOrder {
                if let l = blocks[bi].line, l.drop == rank {
                    f.dropped.append("\(f.main[gi].tag).\(rank)")
                    f.main[gi].blocks.remove(at: bi)
                    if f.main[gi].blocks.isEmpty { f.main.remove(at: gi) }
                    return true
                }
            }
        }
        return false
    }

    /// Phone-side ellipsis of every one-line row to its available width (never a value).
    static func fitText(_ g: LV2Group, mode: LV2Mode, table: LensWidthTable) -> LV2Group {
        var out = g
        out.blocks = g.blocks.map { fitBlock($0, width: LV2.inner, table: table) }
        return out
    }

    static func fitBlock(_ b: LV2Block, width: Double, table: LensWidthTable) -> LV2Block {
        switch b {
        case .row(let l): return .row(LV2Measure.fitted(l, in: width, table: table))
        case .table: return b
        case .panes(let panes):
            let total = panes.reduce(0) { $0 + $1.grow }
            let avail = width - Double(max(0, panes.count - 1)) * LV2.gutter
            return .panes(panes.map { p in
                LV2Pane(p.grow, p.blocks.map { fitBlock($0, width: avail * p.grow / max(total, 0.001), table: table) })
            })
        case .photo(var p):
            let bw = p.full ? width : width - LV2.photoSide - LV2.gutter
            p.beside = p.beside.map { fitBlock($0, width: bw, table: table) }
            p.twin = p.twin.map { fitBlock($0, width: width, table: table) }
            return .photo(p)
        }
    }
}

// MARK: - Send policy: the zone that changed decides (spec §7)

enum LV2SendDecision: Equatable, Sendable {
    case skip
    case now
    case notBefore(Double)
    /// Strip-only changes never go alone: they ride on the next send, flushed after `maxWait`.
    case piggyback(maxWait: Double)
}

/// Sits IN FRONT of LensRepaintGovernor: the governor's base classification runs first; this decides only
/// what differs between two v2 frames whose v1 frames look the same (context-only changes).
enum LV2ZoneDiff {
    static let imageDelay: Double = 3
    /// 2.5 if H5 shows a flash on repaint [HW H5].
    static let liveTextDelay: Double = 1.5
    static let panelDelay: Double = 5
    static let ambientDelay: Double = 60
    static let railButtonsDelay: Double = 1.5
    static let stripMaxWait: Double = 60

    static func decide(from old: LV2Frame?, to new: LV2Frame) -> LV2SendDecision {
        guard let old else { return .now }
        if old == new { return .skip }
        // T2 mic truth: the rail word never waits and is never piggybacked.
        if old.rail.rail.word != new.rail.rail.word { return .now }
        // Mode change: the classifier already held it 10 s; Moving must clear the top band at once.
        if old.mode != new.mode { return .now }
        // Lens position changed (Settings): the whole layout moves.
        if old.lift != new.lift { return .now }
        if old.main != new.main || old.screen != new.screen {
            switch new.sendClass {
            case .content: return .now
            case .image: return .notBefore(imageDelay)
            case .liveText: return .notBefore(liveTextDelay)
            case .panel: return .notBefore(panelDelay)
            case .ambient: return .notBefore(ambientDelay)
            }
        }
        if old.rail != new.rail { return .notBefore(railButtonsDelay) }
        if old.strip != new.strip { return .piggyback(maxWait: stripMaxWait) }
        // Only the drop log differs: nothing visible changed.
        return .skip
    }
}
