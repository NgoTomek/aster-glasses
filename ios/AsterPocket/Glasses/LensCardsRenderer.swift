// LensFrame -> MWDATDisplay FlexBox (LENS_EXPERIENCE.md §3.1, §3.6, §4.5, §5). Owner: P1.
// DO NOT import SwiftUI here (MWDATDisplay's Text/Button/Image clash).
// Big round (owner V): a fact row may end with a small source image and a chart may go up as a
// phone-rendered bitmap, both through `Image(image:)`, which is UNPROVEN on the glasses (CHART_SPEC
// §2, C1). Both are sent only behind `flagLensImages` / `flagLensCharts` (off by default); a chart
// without its bitmap is drawn as the text fallback plate.
//
// Build A (package L, STABILITY_SPEC §4): the lens rail word is the state word only, quiet is the
// `speakerOff` icon after it; the state cluster never shrinks (`flexShrink(0)`: if DAT still
// overflows, the buttons shrink before the mic word) [HW H1]; choice buttons show their option
// (LensChoices); Developer > Lens ruler pages are drawn from `LensRuler` rows.
// Builders follow design/typecheck-final/AsterLens.swift, which typechecked
// against DAT 1.0.0. That file is Aster's own design code (no third-party
// notice applies). Pixel behaviour (bottom anchoring, cpl, focus) is [HW H1/H3]
// until measured on the lens. Fallback anchors (§3.6) are kept here behind
// `anchor` for H1.

import CoreGraphics
import Foundation
import MWDATDisplay
import UIKit

enum LensAnchor: Sendable {
    /// Default: root `.end` + flexGrow spacer [HW H1].
    case bottomSpacer
    /// Fallback 1: `.columnReverse` with the rail listed first.
    case columnReverse
    /// Fallback 2: computed top spacer from the height estimator.
    case fixedTop
}

enum LensFrameRenderer {
    /// Selected after H1 (internal, not user-facing). Content never moves to the top of the
    /// lens as a fallback (§3.6).
    nonisolated(unsafe) static var anchor: LensAnchor = .bottomSpacer

    /// Renders `frame` with the one tree of §3.1:
    ///   root(column, 10, .end, .center, 24/24/24/28+lift)
    ///     spacer(flexGrow 1) · plate? · note row? · rail (state cluster + <= 2 outline buttons)
    /// `onAction` runs on the SDK callback thread; hop to the main actor. `nonce` identifies the
    /// send in logs and is never drawn (the nonce test card draws its own code).
    static func makeView(for frame: LensFrame, nonce: String,
                         onAction: @escaping @Sendable (LensAction) -> Void) -> FlexBox {
        makeView(for: frame, anchor: anchor, onAction: onAction)
    }

    /// Same as `makeView(for:nonce:onAction:)` with an explicit anchor (H1 calibration, tests).
    static func makeView(for frame: LensFrame, anchor: LensAnchor,
                         onAction: @escaping @Sendable (LensAction) -> Void) -> FlexBox {
        // Lens v2 (LENS_V2_SPEC §10 step 2): a frame with a v2 layout is drawn by the v2 renderer; the rail
        // code is shared. Frames without one (setup, ruler, `flagLensV2` off, overflow) stay v1.
        if let v2 = frame.v2 { return LensV2Renderer.view(v2, onAction: onAction) }
        let lift = CGFloat(frame.lift)
        let insets = EdgeInsets(top: CGFloat(LensMetrics.rootTop), bottom: CGFloat(LensMetrics.rootBottom) + lift,
                                leading: CGFloat(LensMetrics.rootSide), trailing: CGFloat(LensMetrics.rootSide))
        // Top-to-bottom stack under the spacer.
        var stack: [any ViewComponent] = []
        if let page = LensRuler.page(of: frame.id) {
            stack += rulerRows(page: page)
        } else if let content = frame.content {
            stack.append(contentView(for: content, frame: frame))
        }
        stack += lowerRows(frame, onAction: onAction)

        switch anchor {
        case .bottomSpacer:
            return FlexBox(direction: .column, spacing: CGFloat(LensMetrics.gapStack), alignment: .end,
                           crossAlignment: .center, padding: insets) {
                FlexBox {}.flexGrow(1)
                for c in stack { c }
            }
        case .columnReverse:
            // Children listed bottom-up: the rail first. `.start` is the bottom edge in column-reverse.
            let reversed = Array(stack.reversed())
            return FlexBox(direction: .columnReverse, spacing: CGFloat(LensMetrics.gapStack), alignment: .start,
                           crossAlignment: .center, padding: insets) {
                for c in reversed { c }
            }
        case .fixedTop:
            // A leading spacer of the estimator's top, minus the root's own top inset and minus the
            // one stack gap the column puts between the spacer and the first row [HW H1].
            let top = HeightEstimator.estimate(frame).top
            let px = CGFloat(max(0, top - LensMetrics.rootTop - LensMetrics.gapStack))
            return FlexBox(direction: .column, spacing: CGFloat(LensMetrics.gapStack), alignment: .start,
                           crossAlignment: .center, padding: insets) {
                FlexBox {}.padding(.top, px)
                for c in stack { c }
            }
        }
    }

    /// Note row and rail, top to bottom. With the width fallback (§3.2) the state cluster moves
    /// up into its own row above the buttons; a status note (route qualifier) shares that row
    /// ("Listening · Phone mic", <= 34, the qualifier cut first). There is never more than one
    /// note row plus the stacked cluster.
    static func lowerRows(_ frame: LensFrame, onAction: @escaping @Sendable (LensAction) -> Void) -> [any ViewComponent] {
        var rows: [any ViewComponent] = []
        guard let rail = frame.rail else {
            if let note = frame.note { rows.append(noteRow(note.glyph, note.text)) }
            if case .nonceTest = frame.content {
                rows.append(ButtonGroup(alignment: .center) {
                    button(.confirmSeen, onAction: onAction).actionRole(.primary)
                })
            }
            // Pairing on the glasses (BIG_ROUND_PLAN requirement 2): Approve is the primary.
            if case .pairingApprove = frame.content {
                rows.append(ButtonGroup(alignment: .center) {
                    button(.approve, onAction: onAction).actionRole(.primary)
                    button(.decline, onAction: onAction)
                })
            }
            return rows
        }
        let labels = LensChoices.buttonLabels(for: frame)
        if frame.stackedRail {
            var word = LensWidthTable.lensWord(rail)
            if let note = frame.note, note.channel == .status,
               let line = LensPlateLayout.stackedStatusLine(word, note: note.text, quiet: rail.quiet) {
                word = line
            } else if let note = frame.note {
                rows.append(noteRow(note.glyph, note.text))
            }
            rows.append(stateCluster(rail, word: word))
            rows.append(buttonGroup(rail, labels: labels, onAction: onAction))
        } else {
            if let note = frame.note { rows.append(noteRow(note.glyph, note.text)) }
            rows.append(railRow(rail, labels: labels, onAction: onAction))
        }
        return rows
    }

    /// State glyph + word (+ the quiet icon, STABILITY_SPEC §4.2). Never shrinks (§4.4 renderer rule):
    /// the mic indicator (T2) is the brightest rail text (CRITIQUE-lens 1) [HW H1].
    static func stateCluster(_ rail: LensRail, word: String) -> FlexBox {
        FlexBox(direction: .row, spacing: CGFloat(LensMetrics.gapInline), crossAlignment: .center) {
            icon(rail.word.glyph)
            Text(word, style: .body).flexShrink(0)
            if rail.quiet { icon(.speakerOff) }
        }
        .flexShrink(0)
    }

    // MARK: Lens ruler (STABILITY_SPEC §4.6)

    /// The rows of a ruler page, each drawn exactly as production draws that style.
    static func rulerRows(page: Int) -> [any ViewComponent] {
        LensRuler.rows(page: page).map { row -> any ViewComponent in
            switch row {
            case .text(let text, let style):
                return Self.text(LensPlateText(text, style))
            case .rail(let rail):
                // Forced unstacked: cluster + buttons on one row, buttons inert (Done is the page's rail).
                return railRow(rail, labels: [:], onAction: { _ in })
            case .buttons(let buttons):
                return ButtonGroup(alignment: .center) {
                    for b in buttons {
                        Button(label: b.label, style: .outline, iconName: b.icon.map(iconName), onClick: {})
                    }
                }
            }
        }
    }

    // MARK: Pieces

    static func icon(_ glyph: LensGlyph) -> Icon {
        switch glyph {
        case .speechBubble: return Icon(name: .speechBubble, style: .outline)
        case .threeDotSpeechBubble: return Icon(name: .threeDotSpeechBubble, style: .outline)
        case .threeDotsHorizontal: return Icon(name: .threeDotsHorizontal, style: .outline)
        case .speakerWithTwoArcs: return Icon(name: .speakerWithTwoArcs, style: .outline)
        case .speechBubbleOff: return Icon(name: .speechBubbleOff, style: .outline)
        case .twoArrowsClockwise: return Icon(name: .twoArrowsClockwise, style: .outline)
        case .iCircle: return Icon(name: .iCircle, style: .outline)
        case .x: return Icon(name: .x, style: .outline)
        case .arrowULeft: return Icon(name: .arrowULeft, style: .outline)
        case .globeWesternHemisphere: return Icon(name: .globeWesternHemisphere, style: .outline)
        case .pencil: return Icon(name: .pencil, style: .outline)
        case .checkmarkCircle: return Icon(name: .checkmarkCircle, style: .outline)
        case .checkmark: return Icon(name: .checkmark, style: .outline)
        case .starFilled: return Icon(name: .star, style: .filled)
        case .starOutline: return Icon(name: .star, style: .outline)
        case .exclamationTriangle: return Icon(name: .exclamationTriangle, style: .outline)
        case .exclamationCircle: return Icon(name: .exclamationCircle, style: .outline)
        case .twoLinesParallel: return Icon(name: .twoLinesParallel, style: .outline)
        case .arrowRight: return Icon(name: .arrowRight, style: .outline)
        case .caretDown: return Icon(name: .caretDown, style: .outline)
        case .eye: return Icon(name: .eye, style: .outline)
        case .speakerOff: return Icon(name: .speakerOff, style: .outline)
        }
    }

    static func iconName(_ glyph: LensGlyph) -> IconName {
        switch glyph {
        case .speechBubble: return .speechBubble
        case .threeDotSpeechBubble: return .threeDotSpeechBubble
        case .threeDotsHorizontal: return .threeDotsHorizontal
        case .speakerWithTwoArcs: return .speakerWithTwoArcs
        case .speechBubbleOff: return .speechBubbleOff
        case .twoArrowsClockwise: return .twoArrowsClockwise
        case .iCircle: return .iCircle
        case .x: return .x
        case .arrowULeft: return .arrowULeft
        case .globeWesternHemisphere: return .globeWesternHemisphere
        case .pencil: return .pencil
        case .checkmarkCircle: return .checkmarkCircle
        case .checkmark: return .checkmark
        case .starFilled, .starOutline: return .star
        case .exclamationTriangle: return .exclamationTriangle
        case .exclamationCircle: return .exclamationCircle
        case .twoLinesParallel: return .twoLinesParallel
        case .arrowRight: return .arrowRight
        case .caretDown: return .caretDown
        case .eye: return .eye
        case .speakerOff: return .speakerOff
        }
    }

    /// Outline only (§2.1: filled styles glare on an additive lens). `label` overrides the action's
    /// label (a choice button shows its option).
    static func button(_ action: LensAction, label: String? = nil,
                       onAction: @escaping @Sendable (LensAction) -> Void) -> Button {
        Button(label: label ?? action.label, style: .outline, iconName: action.glyph.map(iconName),
               onClick: { onAction(action) })
    }

    /// The rail: state glyph + state word (always shown, never shrunk), then the buttons (§3.2).
    static func railRow(_ rail: LensRail, labels: [LensAction: String] = [:],
                        onAction: @escaping @Sendable (LensAction) -> Void) -> FlexBox {
        FlexBox(direction: .row, spacing: CGFloat(LensMetrics.gapRail), alignment: .center, crossAlignment: .center) {
            stateCluster(rail, word: LensWidthTable.lensWord(rail))
            buttonGroup(rail, labels: labels, onAction: onAction)
        }
    }

    /// At most 2 outline buttons; exactly one `.actionRole(.primary)`, listed first [HW H3].
    static func buttonGroup(_ rail: LensRail, labels: [LensAction: String] = [:],
                            onAction: @escaping @Sendable (LensAction) -> Void) -> ButtonGroup {
        ButtonGroup(alignment: .center) {
            button(rail.primary, label: labels[rail.primary], onAction: onAction).actionRole(.primary)
            if let secondary = rail.secondary, secondary != rail.primary {
                button(secondary, label: labels[secondary], onAction: onAction)
            }
        }
    }

    static func noteRow(_ glyph: LensGlyph?, _ text: String) -> FlexBox {
        FlexBox(direction: .row, spacing: CGFloat(LensMetrics.gapInline), crossAlignment: .center) {
            // Patch M2 review (V5): the web globe is never drawn on a note either (as on plate lines).
            if let glyph, glyph != .globeWesternHemisphere { icon(glyph) }
            Text(text, style: .meta, color: .secondary)
        }
    }

    /// The content block: a chart's bitmap frame when its bitmap is ready and fits this frame
    /// (CHART_SPEC §2), else the plate (a chart's plate is its text fallback, §7).
    static func contentView(for content: LensContent, frame: LensFrame) -> any ViewComponent {
        if case .chart(let spec) = content, let size = HeightEstimator.chartSize(frame),
           let bitmap = LensChartBitmapStore.shared.bitmap(for: spec, size: size) {
            return chartBlock(bitmap.uiImage, takeaway: spec.takeaway)
        }
        // Patch A2 P3: the picture on the chart's `.fill` path (a black canvas the size of the box, so
        // the photo is never stretched), then the caption and the source line; the plate fallback when
        // no box fits or the picture is no longer held.
        if case .picture(let caption, let source, let image, let index, let total) = content,
           let box = HeightEstimator.pictureHeight(frame),
           let bitmap = PictureLookup.shared.lensBitmap(forKey: image.key, boxHeight: box) {
            return pictureBlock(bitmap, caption: caption, source: PictureSources.sourceLine(source, index: index, of: total))
        }
        return plate(for: content)
    }

    /// Picture (552 px canvas, `.fill`), the caption (body) and the source (meta, plain text); no plate.
    /// Patch M2 V5: no globe next to the source (it read as the missing picture).
    static func pictureBlock(_ image: UIImage, caption: String, source: String) -> FlexBox {
        FlexBox(direction: .column, spacing: CGFloat(PictureFrameFit.gap), crossAlignment: .stretch) {
            Image(image: image, sizePreset: .fill, cornerRadius: .none)
            Text(caption, style: .body, color: .primary)
            noteRow(nil, source)
        }
        .alignSelf(.stretch)
    }

    /// Bitmap (552 px, `.fill`) with the takeaway heading under it; no plate (black is see-through).
    /// `.alignSelf(.stretch)`: the root centres its children, which would size this column to its
    /// content and leave `.fill` nothing to fill [HW C1].
    static func chartBlock(_ image: UIImage, takeaway: String) -> FlexBox {
        FlexBox(direction: .column, spacing: CGFloat(LensChartFrameFit.gapToTakeaway), crossAlignment: .stretch) {
            Image(image: image, sizePreset: .fill, cornerRadius: .none)
            Text(takeaway, style: .heading, color: .primary)
        }
        .alignSelf(.stretch)
    }

    /// The plate: the rows of `LensPlateLayout` (shared with the phone mirror, so the two never
    /// drift), one DAT row each.
    static func plate(for content: LensContent) -> FlexBox {
        let insets = EdgeInsets(top: CGFloat(LensMetrics.plateVertical), bottom: CGFloat(LensMetrics.plateVertical),
                                leading: CGFloat(LensMetrics.plateHorizontal), trailing: CGFloat(LensMetrics.plateHorizontal))
        let lines = LensPlateLayout.lines(for: content)
        return FlexBox(direction: .column, spacing: CGFloat(LensMetrics.gapLines), crossAlignment: .stretch, padding: insets) {
            for line in lines { plateLine(line) }
        }
        .background(.card)
        .alignSelf(.stretch)
    }

    static func plateLine(_ line: LensPlateLine) -> any ViewComponent {
        // Fact value row: the value, then the small source image when the store still holds it.
        if let ref = line.image,
           let image = LensImageStore.shared.image(forKey: ref.key) ?? PictureLookup.shared.image(forKey: ref.key) {
            return FlexBox(direction: .row, spacing: CGFloat(LensMetrics.gapInline), crossAlignment: .center) {
                text(line.main).flexGrow(1)
                Image(image: image, sizePreset: .icon, cornerRadius: .small)
            }
        }
        // Patch M2 V5: a source / provenance row is plain text; the web globe is never drawn on a plate.
        let glyph = line.glyph == .globeWesternHemisphere ? nil : line.glyph
        if let trailing = line.trailing {
            return FlexBox(direction: .row, spacing: CGFloat(LensMetrics.gapInline), crossAlignment: .center) {
                if let glyph { icon(glyph) }
                text(line.main).flexGrow(1)
                text(trailing)
            }
        }
        if let glyph {
            return FlexBox(direction: .row, spacing: CGFloat(LensMetrics.gapInline), crossAlignment: .center) {
                icon(glyph)
                text(line.main)
            }
        }
        return text(line.main)
    }

    static func text(_ t: LensPlateText) -> Text {
        let style: TextStyle
        switch t.style {
        case .heading: style = .heading
        case .body: style = .body
        case .meta: style = .meta
        }
        return Text(t.text, style: style, color: t.tone == .primary ? .primary : .secondary)
    }

    static func iconBodyRow(_ glyph: LensGlyph, _ text: String) -> FlexBox {
        FlexBox(direction: .row, spacing: CGFloat(LensMetrics.gapInline), crossAlignment: .center) {
            icon(glyph)
            Text(text, style: .body)
        }
    }
}
