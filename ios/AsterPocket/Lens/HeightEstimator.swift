// Safe-area height estimator and drop order (LENS_EXPERIENCE.md §2.4). Owner: P1.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
//   top = 600 − 28 − lift − railH(80, ×2 when stacked) − 10 − noteRows × (32 + 10) − plateHeight
//   plateHeight = 32 + Σ rowHeight + 6 × (n − 1)
//   rowHeight   = max(lineHeight(style) × lines(text, cpl), iconHeight)
//
// A rail-only frame has no plate and no plate gap: top = 572 − lift − railH − noteRows × 42.
// Hard rule top >= 240; soft target top >= 300 for answer/figure/step/checklist/working.
// Every constant is v0 [HW H1]; the system scroll is never used (PM 11).
//
// Note: the spec's §2.4 table lists "step ≈ 310 after dropping expect". This formula gives
// 316 (270 + 40 for the expect row + 6 for its gap); the table entry omits the gap.

import Foundation

struct HeightEstimate: Equatable, Sendable {
    /// Estimated y of the highest lit pixel.
    let top: Double
    let plateHeight: Double
    var meetsHardRule: Bool { top >= LensMetrics.hardTop }
    var meetsSoftTarget: Bool { top >= LensMetrics.softTop }
}

/// Text style of one plate row, for line height and characters per line (§2.2).
enum LensRowStyle: Equatable, Sendable {
    case hero, body, meta

    var lineHeight: Double {
        switch self {
        case .hero: return LensMetrics.lineHeightHero
        case .body: return LensMetrics.lineHeightBody
        case .meta: return LensMetrics.lineHeightMeta
        }
    }

    /// Characters per line inside the plate, from the active width table (STABILITY_SPEC §4.4:
    /// conservative heading 16, body 20, meta 27 in 512 px; v0 gives the old 20 / 26 / 34). A leading
    /// icon costs 2 body characters (§2.2).
    func cpl(withIcon: Bool, table: LensWidthTable = .current) -> Int {
        let w = LensWidthTable.plateWidth
        switch self {
        case .hero: return table.cpl(.heading, in: w)
        case .body: return max(1, table.cpl(.body, in: w) - (withIcon ? 2 : 0))
        case .meta: return table.cpl(.meta, in: w)
        }
    }
}

/// One row inside the plate as the estimator sees it.
struct PlateRowEstimate: Equatable, Sendable {
    let style: LensRowStyle
    let lines: Int
    let hasIcon: Bool

    var height: Double {
        max(style.lineHeight * Double(lines), hasIcon ? LensMetrics.iconHeight : 0)
    }
}

enum HeightEstimator {
    // MARK: Estimate

    /// Estimate for a frame as it would be sent.
    static func estimate(_ frame: LensFrame) -> HeightEstimate {
        var plateH = frame.content.map(plateHeight) ?? 0
        // A chart's bitmap frame has no plate: bitmap + 6 + takeaway 48 (CHART_SPEC §11 item 4),
        // at the size that fits this lift and note rows; when none fits, its text fallback.
        if case .chart? = frame.content, let size = chartSize(frame) {
            plateH = LensChartFrameFit.contentHeight(size)
        }
        // Patch A2 P3: a picture frame has no plate either: bitmap box + caption + source.
        if case .picture? = frame.content, let box = pictureHeight(frame) {
            plateH = PictureFrameFit.contentHeight(box)
        }
        let railH = railHeight(frame)
        let notes = Double(noteRowCount(frame)) * (LensMetrics.noteRowHeight + LensMetrics.gapStack)
        let bottom = LensMetrics.canvas - LensMetrics.rootBottom - frame.lift
        var top = bottom - railH - notes
        if frame.content != nil {
            // The plate sits one stack gap above whatever is below it (note row or rail).
            top -= (railH > 0 || notes > 0 ? LensMetrics.gapStack : 0) + plateH
        }
        return HeightEstimate(top: top, plateHeight: plateH)
    }

    /// The bitmap size a chart frame uses (nil = text fallback). Shared with the renderer.
    static func chartSize(_ frame: LensFrame) -> LensChartBitmapSize? {
        guard case .chart? = frame.content else { return nil }
        // Stacked rails take a second rail row: never a bitmap then (CHART_SPEC §2 has one rail row).
        guard !(frame.stackedRail && frame.rail != nil) else { return nil }
        return LensChartFrameFit.fit(lift: frame.lift, noteRows: noteRowCount(frame))
    }

    /// Patch A2 P3: the picture's bitmap box height for this frame (lift, rail, note rows), or nil when
    /// no useful picture fits: the plate fallback (fact-style, small image) goes up. Shared with the renderer.
    static func pictureHeight(_ frame: LensFrame) -> Double? {
        guard case .picture? = frame.content else { return nil }
        return PictureFrameFit.height(lift: frame.lift, railHeight: railHeight(frame), noteRows: noteRowCount(frame))
    }

    /// Rail height: 80 px. When the width fallback stacks the state cluster (§3.2) the cluster gets its
    /// own row above the buttons: one body line (40 px, the glyph is 32) plus one stack gap, so a stacked
    /// rail is 130 px (Build A, package L: the earlier 2 × 80 over-counted the text row; with the
    /// conservative width table every two-button rail stacks) [HW H1].
    /// A frame without a rail still carries a button row when it is the nonce test.
    static func railHeight(_ frame: LensFrame) -> Double {
        let hasButtonRow: Bool
        if frame.rail != nil {
            hasButtonRow = true
        } else if case .nonceTest = frame.content {
            hasButtonRow = true
        } else if case .pairingApprove = frame.content {
            hasButtonRow = true   // Approve · Decline (setup frame, no rail)
        } else {
            hasButtonRow = false
        }
        guard hasButtonRow else { return 0 }
        return frame.stackedRail && frame.rail != nil ? stackedRailHeight : LensMetrics.railHeight
    }

    /// Note rows counted by the estimator. With a stacked rail, a status note (route qualifier)
    /// shares the stacked cluster's line ("Listening · Phone mic") when it fits there, so it adds no
    /// row (§3.2). A status / degraded / failed note is never cut (STABILITY_SPEC §4.5): when it is
    /// wider than one meta line it wraps inside its own row and counts one row per line.
    static func noteRowCount(_ frame: LensFrame) -> Int {
        guard let note = frame.note else { return 0 }
        if frame.stackedRail, let rail = frame.rail, note.channel == .status,
           LensPlateLayout.stackedStatusLine(rail.word.text, note: note.text, quiet: rail.quiet) != nil { return 0 }
        let table = LensWidthTable.current
        let available = note.glyph == nil ? LensWidthTable.plateWidth : LensWidthTable.noteWidth
        return max(1, lines(note.text, cpl: table.cpl(.meta, in: available)))
    }

    /// The stacked rail: the state-cluster row (one body line), a stack gap, the button row [HW H1].
    static let stackedRailHeight = LensMetrics.lineHeightBody + LensMetrics.gapStack + LensMetrics.railHeight

    static func plateHeight(_ content: LensContent) -> Double {
        let rows = plateRows(content)
        guard !rows.isEmpty else { return 0 }
        let sum = rows.reduce(0) { $0 + $1.height }
        return 2 * LensMetrics.plateVertical + sum + LensMetrics.gapLines * Double(rows.count - 1)
    }

    /// The plate rows per content kind, mirroring the renderer's tree (§3.1, §5).
    static func plateRows(_ content: LensContent) -> [PlateRowEstimate] {
        func row(_ style: LensRowStyle, _ text: String, icon: Bool = false) -> PlateRowEstimate {
            PlateRowEstimate(style: style, lines: lines(text, cpl: style.cpl(withIcon: icon)), hasIcon: icon)
        }
        switch content {
        case .points, .place, .pictureView, .agenda:
            // Patch M4 (owner L): the M4 layouts are Lens v2 screens (LensV2Composer, fitted by LV2Fit). This estimator
            // serves the v1 fallback, which LensCardsRenderer and LensPlateLayout draw as the legacy equivalent: estimate
            // exactly that.
            return plateRows(content.legacyEquivalent)
        // Wave 2 leave-now: the leave card's v1 fallback is its legacy answer too.
        case .leave:
            return plateRows(content.legacyEquivalent)
        // Wave 2 capture: the capture card's v1 fallback is its legacy form too.
        case .capture:
            return plateRows(content.legacyEquivalent)
        case .answer(let hero, let lines, let prov):
            var r = [row(.hero, hero)]
            r += lines.map { row(.body, $0) }
            if let prov { r.append(row(.meta, prov.text, icon: true)) }
            return r
        case .figure(let value, let caption, let prov):
            return [row(.hero, value), row(.body, caption), row(.meta, prov.text, icon: true)]
        case .compare(let topic, let rows, _, let prov):
            var r = [row(.meta, topic)]
            for cr in rows {
                // One line per option when label + value fit the row budget; a longer row wraps (§5.3).
                let width = LensText.visibleLength(cr.label) + LensText.visibleLength(cr.value)
                r.append(PlateRowEstimate(style: .body, lines: width <= LensBudget.rowTotal ? 1 : 2, hasIcon: true))
            }
            if let prov { r.append(row(.meta, prov.text, icon: true)) }
            return r
        case .list(let topic, let page, let items):
            // Header row: topic (flexGrow) + page count, one meta line.
            let header = page.map { "\(topic) \($0)" } ?? topic
            return [row(.meta, header)] + items.map { row(.body, $0) }
        case .checklist(let current, let next, let done, let total):
            var r = [row(.hero, current)]
            if let next { r.append(row(.body, "Then: \(next)")) }
            r.append(row(.meta, "\(done) of \(total) done", icon: true))
            return r
        case .step(let n, let total, let item):
            var r = [row(.meta, "Step \(n) of \(total)"), row(.hero, item.doText)]
            if let expect = item.expect { r.append(row(.body, expect)) }
            return r
        case .sources(let domains, let checkedAt):
            return [row(.meta, "Sources · checked \(checkedAt)")] + domains.map { row(.body, $0, icon: true) }
        case .memory(let header, let fact, let meta):
            var r = [row(.meta, header.text, icon: true), row(.body, fact)]
            if let meta { r.append(row(.meta, meta)) }
            return r
        case .working(let text), .looking(let text):
            return [row(.body, text, icon: true)]
        case .problem(_, let fact, let wayOut):
            return [row(.body, fact, icon: true), row(.meta, wayOut)]
        case .nonceTest(let code):
            return [row(.hero, "Lens test \(code)"), row(.body, "Pinch to confirm")]
        case .pairingCode(let code):
            return [row(.meta, PairingLensFrames.Copy.codeHeader), row(.hero, code), row(.body, PairingLensFrames.Copy.codeHint)]
        case .pairingApprove(let code):
            return [row(.meta, PairingLensFrames.Copy.approveHeader), row(.hero, code),
                    row(.body, PairingLensFrames.Copy.approveHint)]
        case .fact(let value, let label, let prov, _):
            // The image sits at the end of the value row (icon size) [HW C1]: no extra row.
            var r = [row(.hero, value), row(.body, label)]
            if let prov { r.append(row(.meta, prov.text, icon: true)) }
            return r
        case .choices:
            // Build A choices: the same rows the lens draws (LensChoices.plateLines).
            return LensPlateLayout.lines(for: content).map { line in
                let style: LensRowStyle = line.main.style == .heading ? .hero : line.main.style == .body ? .body : .meta
                return row(style, line.main.text)
            }
        case .activity(let lines):
            // Build B Activity panel (seam; owner T): one meta row per task line with its glyph.
            return lines.prefix(TaskLimits.panelLines).map { row(.meta, $0.text, icon: true) }
        case .picture:
            // The plate fallback's rows (LensPlateLayout); `estimate` swaps in the picture box when one fits.
            return LensPlateLayout.lines(for: content).map { line in
                let style: LensRowStyle = line.main.style == .heading ? .hero : line.main.style == .body ? .body : .meta
                return row(style, line.main.text, icon: line.glyph != nil)
            }
        case .chart:
            // The text fallback's rows; `estimate` swaps in the bitmap height when one fits.
            return LensPlateLayout.lines(for: content).map { line in
                let style: LensRowStyle = line.main.style == .heading ? .hero : line.main.style == .body ? .body : .meta
                return row(style, line.main.text + (line.trailing.map { " " + $0.text } ?? ""), icon: line.glyph != nil)
            }
        }
    }

    // MARK: Lines

    /// Lines a text occupies at a given cpl (greedy word wrap on visible length). A word longer
    /// than a line takes as many lines as it needs. Empty text still takes one line.
    static func lines(_ text: String, cpl: Int) -> Int {
        let cpl = max(cpl, 1)
        var lineCount = 1
        var used = 0
        for word in text.split(whereSeparator: { $0.isWhitespace }) {
            let w = LensText.visibleLength(String(word))
            if used == 0 {
                if w > cpl {
                    lineCount += (w - 1) / cpl
                    used = w - ((w - 1) / cpl) * cpl
                } else {
                    used = w
                }
            } else if used + 1 + w <= cpl {
                used += 1 + w
            } else {
                lineCount += 1
                if w > cpl {
                    lineCount += (w - 1) / cpl
                    used = w - ((w - 1) / cpl) * cpl
                } else {
                    used = w
                }
            }
        }
        return lineCount
    }

    // MARK: Fit (drop order)

    /// Kinds that aim for the soft target (top >= 300) (§2.4).
    static func softTargetApplies(_ content: LensContent?) -> Bool {
        switch content {
        case .answer, .figure, .fact, .step, .checklist, .working, .looking: return true
        default: return false
        }
    }

    /// Applies the §2.4 drop order. Steps 0-3 run while the hard rule fails, or while the soft
    /// target fails for a soft-target kind; steps 4-5 run only while the hard rule fails.
    ///   0 a status / chip / info note row on a card frame (degraded and failed notes are never dropped)
    ///   1 provenance, except the memory disclosure (never dropped)
    ///   1b a caption note (§12: provenance drops before the caption)
    ///   2 second support line (`lines[1]`)
    ///   3 the step's `expect` line
    ///   4 third row or item: a compare drops a non-picked row and never pages; a list page
    ///     loses its third item (the validator re-pages); sources lose the third domain
    ///   5 a memory fact over 2 lines shows 2 lines + `…` and meta `Full text on phone`
    ///     (the fact itself is never trimmed in the store; the phone shows it whole, §5.8)
    /// Returns the fitted frame and the dropped field paths for `trimmed`.
    static func fit(_ frame: LensFrame) -> (frame: LensFrame, dropped: [String]) {
        var f = frame
        var dropped: [String] = []
        let soft = softTargetApplies(f.content)

        func needsSoft() -> Bool {
            let e = estimate(f)
            return !e.meetsHardRule || (soft && !e.meetsSoftTarget)
        }
        func needsHard() -> Bool { !estimate(f).meetsHardRule }

        // 0: droppable note on a card frame.
        if needsSoft(), f.content != nil, let note = f.note, [.status, .chip, .info].contains(note.channel) {
            f.note = nil
            dropped.append("note")
        }
        // 1: provenance (never the memory disclosure).
        if needsSoft(), let c = f.content, let next = dropProvenance(c) {
            f.content = next
            dropped.append("provenance")
        }
        // 1b: caption note.
        if needsSoft(), f.content != nil, f.note?.channel == .caption {
            f.note = nil
            dropped.append("caption")
        }
        // 2: second support line.
        if needsSoft(), case .answer(let hero, let lines, let prov)? = f.content, lines.count > 1 {
            f.content = .answer(hero: hero, lines: Array(lines.prefix(1)), provenance: prov)
            dropped.append("lines[1]")
        }
        // 3: step expect.
        if needsSoft(), case .step(let n, let total, let item)? = f.content, item.expect != nil {
            f.content = .step(n: n, of: total, item: StepItem(doText: item.doText, expect: nil))
            dropped.append("expect")
        }
        // 4: third row / item.
        if needsHard(), let c = f.content, let (next, path) = dropThirdRow(c) {
            f.content = next
            dropped.append(path)
        }
        // 5: memory fact to 2 lines.
        if needsHard(), case .memory(let header, let fact, let meta)? = f.content,
           lines(fact, cpl: LensRowStyle.body.cpl(withIcon: false)) > 2 {
            f.content = .memory(header: header, fact: twoLineFact(fact), meta: fullTextMeta(meta))
            dropped.append("fact")
        }
        return (f, dropped)
    }

    private static func dropProvenance(_ c: LensContent) -> LensContent? {
        switch c {
        case .answer(let hero, let lines, let prov?) where !prov.isMemoryDisclosure:
            return .answer(hero: hero, lines: lines, provenance: nil)
        case .compare(let topic, let rows, let pick, let prov?) where !prov.isMemoryDisclosure:
            return .compare(topic: topic, rows: rows, pick: pick, provenance: nil)
        case .fact(let value, let label, let prov?, _) where !prov.isMemoryDisclosure:
            // The picture goes with its source line (AGENTS.md "Visual answers": an image from the
            // source page, shown with its source): never a third-party picture without its source.
            return .fact(value: value, label: label, provenance: nil, image: nil)
        default:
            // The figure's provenance ("checked on phone" / "Estimate") is part of the figure's
            // contract (§5.2) and its shape has no optional slot; it is kept.
            return nil
        }
    }

    private static func dropThirdRow(_ c: LensContent) -> (LensContent, String)? {
        switch c {
        case .compare(let topic, var rows, let pick, let prov) where rows.count > 2:
            // Drop the last row that is not the pick; the voice names the third option (§2.4).
            guard let idx = rows.indices.last(where: { $0 != pick }) else { return nil }
            rows.remove(at: idx)
            let newPick = pick.map { $0 > idx ? $0 - 1 : $0 }
            return (.compare(topic: topic, rows: rows, pick: newPick, provenance: prov), "rows[\(idx)]")
        case .list(let topic, let page, let items) where items.count > 2:
            return (.list(topic: topic, page: page, items: Array(items.prefix(2))), "items[2]")
        case .sources(let domains, let checkedAt) where domains.count > 2:
            return (.sources(domains: Array(domains.prefix(2)), checkedAt: checkedAt), "domains[2]")
        default:
            return nil
        }
    }

    /// The longest word-boundary prefix of `fact` that wraps to at most 2 body lines, with `…`.
    static func twoLineFact(_ fact: String) -> String {
        let cpl = LensRowStyle.body.cpl(withIcon: false)
        var limit = 2 * cpl
        while limit > 1 {
            let cut = LensText.cutAtWord(fact, limit: limit).text
            if lines(cut, cpl: cpl) <= 2 { return cut }
            limit -= 1
        }
        return LensText.ellipsis
    }

    /// Meta line once the lens shows only part of a memory fact (§5.8): keeps the existing meta
    /// ("Undo for 8 s", "Saved 24 Sep") when both fit the meta budget.
    static func fullTextMeta(_ meta: String?) -> String {
        let full = "Full text on phone"
        guard let meta, !meta.isEmpty, !meta.contains(full) else { return meta ?? full }
        let joined = "\(meta) · \(full)"
        let fits = LensText.visibleLength(joined) <= LensBudget.meta
            && LensWidthTable.current.fits(joined, .meta, in: LensWidthTable.plateWidth)
        return fits ? joined : full
    }
}
