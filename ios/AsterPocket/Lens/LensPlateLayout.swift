// The plate's rows, once, for the lens renderer AND the phone mirror (LENS_EXPERIENCE.md §5;
// lens critique 2026-10-01 #5: the mirror drew different words, order and styles than the lens).
// Owner: P1 (UI critique round).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). `LensFrameRenderer.plate(for:)`
// turns each line into DAT Text / Icon / FlexBox; `LensMirrorView` turns the same lines into
// SwiftUI. Neither may add, drop or reword a line, so the phone shows the lens's words.
// Styles are the DAT TextStyle / TextColor names; pixel behaviour stays [HW H1].

import Foundation

enum LensPlateStyle: String, Equatable, Sendable {
    case heading, body, meta
}

enum LensPlateTone: String, Equatable, Sendable {
    /// Brightest text (DAT `.primary`).
    case primary
    /// Dimmer text (DAT `.secondary`).
    case secondary
}

struct LensPlateText: Equatable, Sendable {
    var text: String
    var style: LensPlateStyle
    var tone: LensPlateTone

    init(_ text: String, _ style: LensPlateStyle, _ tone: LensPlateTone = .primary) {
        self.text = text
        self.style = style
        self.tone = tone
    }
}

/// One row of the plate: optional outline glyph, the main text, and an optional trailing text
/// (compare value, list page) pushed to the end of the row.
struct LensPlateLine: Equatable, Sendable {
    var glyph: LensGlyph?
    var main: LensPlateText
    var trailing: LensPlateText?
    /// A small source image drawn at the end of the row (fact value row only, big round V). The
    /// renderer draws it only when the app image store still holds it; the mirror may ignore it.
    var image: LensImageRef?

    init(_ main: LensPlateText, glyph: LensGlyph? = nil, trailing: LensPlateText? = nil, image: LensImageRef? = nil) {
        self.glyph = glyph
        self.main = main
        self.trailing = trailing
        self.image = image
    }
}

enum LensPlateLayout {
    /// The plate's rows, top to bottom, exactly as the lens draws them (fitted, STABILITY_SPEC §4.4).
    static func lines(for content: LensContent) -> [LensPlateLine] {
        layout(for: content).lines
    }

    /// The fitted rows and the fields the phone ellipsized (`lens_text_cut`, never the text).
    /// Fitting (STABILITY_SPEC §4.4-§4.5): one-line rows are measured with the active width table and
    /// ellipsized at a word boundary: meta rows (topics, headers, provenance / source names) and the
    /// label of a row with a trailing value (compare label, list topic). Values, heroes and the trailing
    /// value itself are never cut; column text (hero, body lines) wraps and is counted by the height
    /// estimator. Memory cards (T6), pairing frames and choices (already fitted) are left alone.
    static func layout(for content: LensContent, table: LensWidthTable = .current) -> (lines: [LensPlateLine], cuts: [LensTextCut]) {
        let raw = rawLines(for: content)
        switch content {
        case .memory, .pairingCode, .pairingApprove, .nonceTest, .choices: return (raw, [])
        default: break
        }
        var cuts: [LensTextCut] = []
        let fitted = raw.enumerated().map { i, line -> LensPlateLine in
            var l = line
            let iconWidth = line.glyph == nil ? 0 : table.glyph + LensMetrics.gapInline
            let style = textStyle(line.main.style)
            if let trailing = line.trailing {
                let trailingWidth = table.width(trailing.text, textStyle(trailing.style)) * table.margin
                let available = LensWidthTable.plateWidth - iconWidth - LensMetrics.gapInline - trailingWidth
                if let cut = table.ellipsized(line.main.text, style, in: available), cut != line.main.text {
                    cuts.append(LensTextCut(field: "row[\(i)].label", fromLength: LensText.visibleLength(line.main.text),
                                            toLength: LensText.visibleLength(cut)))
                    l.main.text = cut
                }
            } else if line.main.style == .meta {
                let available = LensWidthTable.plateWidth - iconWidth
                if let cut = table.ellipsized(line.main.text, .meta, in: available), cut != line.main.text {
                    cuts.append(LensTextCut(field: "row[\(i)].meta", fromLength: LensText.visibleLength(line.main.text),
                                            toLength: LensText.visibleLength(cut)))
                    l.main.text = cut
                }
            }
            return l
        }
        return (fitted, cuts)
    }

    static func textStyle(_ s: LensPlateStyle) -> LensTextStyle {
        switch s {
        case .heading: return .heading
        case .body: return .body
        case .meta: return .meta
        }
    }

    /// The rows before fitting.
    static func rawLines(for content: LensContent) -> [LensPlateLine] {
        switch content {
        case .points, .place, .pictureView, .agenda:
            // Patch M4 Step 0: the v1 plate draws the legacy equivalent (owner L owns the M4 layouts). Track cal: the
            // calendar frame likewise (its v2 layout is LensV2Composer+Calendar).
            return rawLines(for: content.legacyEquivalent)
        // Wave 2 leave-now: the leave card likewise (its v2 layout is LensV2Composer+Leave).
        case .leave:
            return rawLines(for: content.legacyEquivalent)
        // Wave 2 capture: the capture card likewise (its v2 layout is LensV2Composer+Capture).
        case .capture:
            return rawLines(for: content.legacyEquivalent)
        case .answer(let hero, let lines, let prov):
            var out = [LensPlateLine(.init(hero, .heading))]
            out += lines.prefix(LensBudget.maxLines).map { LensPlateLine(.init($0, .body, .secondary)) }
            if let prov { out.append(provenance(prov)) }
            return out
        case .figure(let value, let caption, let prov):
            return [LensPlateLine(.init(value, .heading)),
                    LensPlateLine(.init(caption, .body, .secondary)),
                    provenance(prov)]
        case .compare(let topic, let rows, let pick, let prov):
            var out = [LensPlateLine(.init(topic, .meta, .secondary))]
            for (i, row) in rows.prefix(LensBudget.maxRows).enumerated() {
                // The pick keeps its filled star (§5.3) and is also the only row whose value is
                // full brightness, so it can be found at a glance without colour (critique #3).
                let picked = i == pick
                out.append(LensPlateLine(.init(row.label, .body),
                                         glyph: picked ? .starFilled : .starOutline,
                                         trailing: .init(row.value, .body, picked ? .primary : .secondary)))
            }
            if let prov { out.append(provenance(prov)) }
            return out
        case .list(let topic, let page, let items):
            var out = [LensPlateLine(.init(topic, .meta, .secondary), trailing: page.map { .init($0, .meta, .secondary) })]
            out += items.prefix(LensBudget.listPageSize).map { LensPlateLine(.init($0, .body)) }
            return out
        case .checklist(let current, let next, let done, let total):
            var out = [LensPlateLine(.init(current, .heading))]
            if let next { out.append(LensPlateLine(.init("Then: \(next)", .body, .secondary))) }
            out.append(LensPlateLine(.init("\(done) of \(total) done", .meta, .secondary), glyph: .checkmarkCircle))
            return out
        case .step(let n, let total, let item):
            var out = [LensPlateLine(.init("Step \(n) of \(total)", .meta, .secondary)),
                       LensPlateLine(.init(item.doText, .heading))]
            if let expect = item.expect { out.append(LensPlateLine(.init(expect, .body, .secondary))) }
            return out
        case .sources(let domains, let checkedAt):
            return [LensPlateLine(.init("Sources · checked \(checkedAt)", .meta, .secondary))]
                + domains.prefix(LensBudget.maxRows).map { LensPlateLine(.init($0, .body), glyph: .globeWesternHemisphere) }
        case .memory(let header, let fact, let meta):
            var out = [LensPlateLine(.init(header.text, .meta, .secondary), glyph: header.glyph),
                       LensPlateLine(.init(fact, .body))]
            if let meta { out.append(LensPlateLine(.init(meta, .meta, .secondary))) }
            return out
        case .working(let text):
            return [LensPlateLine(.init(text, .body), glyph: .globeWesternHemisphere)]
        case .looking(let text):
            return [LensPlateLine(.init(text, .body), glyph: .eye)]
        case .problem(let glyph, let fact, let wayOut):
            return [LensPlateLine(.init(fact, .body), glyph: glyph),
                    LensPlateLine(.init(wayOut, .meta, .secondary))]
        case .nonceTest(let code):
            return [LensPlateLine(.init("Lens test \(code)", .heading)),
                    LensPlateLine(.init("Pinch to confirm", .body, .secondary))]
        // Pairing on the glasses: G's wording (Lens/PairingLensFrames.swift), V's layout.
        case .pairingCode(let code):
            return [LensPlateLine(.init(PairingLensFrames.Copy.codeHeader, .meta, .secondary)),
                    LensPlateLine(.init(code, .heading)),
                    LensPlateLine(.init(PairingLensFrames.Copy.codeHint, .body, .secondary))]
        case .pairingApprove(let code):
            return [LensPlateLine(.init(PairingLensFrames.Copy.approveHeader, .meta, .secondary)),
                    LensPlateLine(.init(code, .heading)),
                    LensPlateLine(.init(PairingLensFrames.Copy.approveHint, .body, .secondary))]
        // Fact (big round V, AGENTS.md "Visual answers"): the value big, the optional source image
        // at the end of the same row (so it costs no height), the label, then the source name.
        case .fact(let value, let label, let prov, let image):
            var out = [LensPlateLine(.init(value, .heading), image: image), LensPlateLine(.init(label, .body, .secondary))]
            if let prov { out.append(provenance(prov)) }
            return out
        // A chart's bitmap frame has no plate (CHART_SPEC §2; Glasses/LensCardsRenderer.swift). These
        // are its text-fallback rows (§7), used whenever the bitmap is not drawn and for the words.
        case .chart(let spec):
            return rawLines(for: LensChartFallback.content(for: spec))
        // Build A choices (LensChoices, D9): the prompt, then numbered rows for the options the
        // buttons do not show in full and options 3-4.
        case .choices(let prompt, let options, _):
            return LensChoices.plateLines(prompt: prompt, options: options)
        // Build B Activity panel (seam; owner T refines): one meta row per task line, glyph first.
        case .activity(let lines):
            return lines.prefix(TaskLimits.panelLines).map { LensPlateLine(.init($0.text, .meta), glyph: $0.glyph) }
        // Patch A2 P3: the picture's plate fallback (no room for the big picture, or its bitmap is gone):
        // the caption with the small image at the end of the row (the fact card's layout), then the
        // source line. The big-picture frame (renderer) draws the same caption and source words.
        case .picture(let caption, let source, let image, let index, let total):
            return [LensPlateLine(.init(caption, .heading), image: image),
                    LensPlateLine(.init(PictureSources.sourceLine(source, index: index, of: total), .meta, .secondary),
                                  glyph: .globeWesternHemisphere)]
        }
    }

    /// Provenance row: glyph + meta, secondary.
    static func provenance(_ p: LensProvenance) -> LensPlateLine {
        LensPlateLine(.init(p.text, .meta, .secondary), glyph: p.glyph)
    }

    /// Stacked rail (§3.2 width fallback): "Listening · Phone mic" on one line when it fits, or nil
    /// when the status note must go on its own row. The line is drawn as `.body` after the state
    /// glyph (and the quiet icon), so it is measured with the width table (STABILITY_SPEC §4.4) in
    /// the row width less the glyph. A status note is never cut (review fix, 1 Oct): "Retrying"
    /// plus "Audio stays on phone" used to lose the privacy fact. Shared by the renderer and the mirror.
    static func stackedStatusLine(_ word: String, note: String, quiet: Bool = false,
                                  table: LensWidthTable = .current) -> String? {
        let line = "\(word) · \(note)"
        let available = LensWidthTable.plateWidth - table.glyph - LensMetrics.gapInline - (quiet ? table.quietGlyph : 0)
        return table.fits(line, .body, in: available) ? line : nil
    }

    /// Every word the plate shows, in order (tests and accessibility).
    static func strings(for content: LensContent) -> [String] {
        lines(for: content).flatMap { [$0.main.text] + ($0.trailing.map { [$0.text] } ?? []) }
    }
}
