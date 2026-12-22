// LV2Frame -> one MWDATDisplay 1.0.0 FlexBox (design/lens-v2/LENS_V2_SPEC.md §3.4, layer B of
// design/lens-v2/LensV2.swift, which typechecked against DAT 1.0.0). DO NOT import SwiftUI here.
//
// Layout (AGENTS.md "Lens v2 balance"):
//   Still:  root(column, .start, padding 24/28+lift/24/24){ STRIP? · spacer(1) · MAIN · spacer(1) · RAIL }
//           MAIN is centred between the strip and the rail; the hero rows are centred horizontally.
//   Moving: root(column, .end, padding 168/28+lift/24/24){ spacer(1) · STRIP(1)? · MAIN · RAIL }
//           the top 168 px stay see-through by construction; the hero is the last group (nearest the rail).
// The rail is v1's (`LensFrameRenderer.stateCluster` / `buttonGroup`), so mic truth and focus are unchanged.
// Pictures go through `Image(image:)` (unproven, [HW C1]) only when the composer chose the photo form
// (Still, `flagLensImages`, the picture held); if the bitmap is gone at send time the text twin is drawn.
// Every px value is [HW H1].

import CoreGraphics
import Foundation
import MWDATDisplay
import UIKit

enum LensV2Renderer {
    static func view(_ f: LV2Frame, onAction: @escaping @Sendable (LensAction) -> Void) -> FlexBox {
        let still = f.mode == .still
        // Lens position (Settings: Middle lifts 48 px): the bottom inset grows, as v1's `rootBottom + lift`;
        // `LV2Budget.mainBudget` already took the lift off MAIN.
        let insets = EdgeInsets(top: CGFloat(still ? LV2.top : LV2.movingTop), bottom: CGFloat(LV2.bottom + max(0, f.lift)),
                                leading: CGFloat(LV2.side), trailing: CGFloat(LV2.side))
        let mainBox = FlexBox(direction: .column, spacing: CGFloat(LV2.gapGroup(f.mode)), crossAlignment: .stretch) {
            for g in f.main { group(g, mode: f.mode) }
        }
        .alignSelf(.stretch)
        let railRows = rail(f.rail, onAction: onAction)
        if still {
            return FlexBox(direction: .column, spacing: CGFloat(LV2.gapRegion), alignment: .start, crossAlignment: .center,
                           padding: insets) {
                if !f.strip.isEmpty { strip(f.strip) }
                FlexBox {}.flexGrow(1)
                mainBox
                FlexBox {}.flexGrow(1)
                for r in railRows { r }
            }
        }
        return FlexBox(direction: .column, spacing: CGFloat(LV2.gapRegion), alignment: .end, crossAlignment: .center,
                       padding: insets) {
            FlexBox {}.flexGrow(1)
            if !f.strip.isEmpty { strip(Array(f.strip.prefix(1))) }
            mainBox
            for r in railRows { r }
        }
    }

    // MARK: Groups and blocks

    static func group(_ g: LV2Group, mode: LV2Mode) -> FlexBox {
        FlexBox(direction: .column, spacing: CGFloat(LV2.gapRow(mode)), crossAlignment: .stretch) {
            for b in g.blocks { block(b, mode: mode) }
        }
        .alignSelf(.stretch)
    }

    static func block(_ b: LV2Block, mode: LV2Mode) -> any ViewComponent {
        switch b {
        case .row(let l):
            return row(l)
        case .table(let cols):
            return table(cols, mode: mode)
        case .panes(let panes):
            return FlexBox(direction: .row, spacing: CGFloat(LV2.gutter), crossAlignment: .start) {
                for p in panes {
                    FlexBox(direction: .column, spacing: CGFloat(LV2.gapRow(mode)), crossAlignment: .stretch) {
                        for pb in p.blocks { block(pb, mode: mode) }
                    }
                    .flexGrow(Float(p.grow)).flexShrink(1)
                }
            }
            .alignSelf(.stretch)
        case .photo(let p):
            return photo(p, mode: mode)
        }
    }

    /// The picture (A2's black canvas the size of the box, never stretched) with its text, or the twin.
    static func photo(_ p: LV2Photo, mode: LV2Mode) -> any ViewComponent {
        let twin = FlexBox(direction: .column, spacing: CGFloat(LV2.gapRow(mode)), crossAlignment: .stretch) {
            for b in p.twin { block(b, mode: mode) }
        }
        .alignSelf(.stretch)
        if p.full {
            // Patch M4: Developer › Lens ruler › Picture sizes draws its own test bitmaps (LensPictureSizeBitmaps).
            guard let image = LensPictureSizeBitmaps.shared.image(forKey: p.key)
                    ?? PictureLookup.shared.lensBitmap(forKey: p.key, boxHeight: p.height) else { return twin }
            return FlexBox(direction: .column, spacing: CGFloat(LV2.gapRow(mode)), crossAlignment: .stretch) {
                Image(image: image, sizePreset: .fill, cornerRadius: .none)
                for b in p.beside { block(b, mode: mode) }
            }
            .alignSelf(.stretch)
        }
        guard let image = LensImageStore.shared.image(forKey: p.key) ?? PictureLookup.shared.image(forKey: p.key) else {
            return twin
        }
        return FlexBox(direction: .row, spacing: CGFloat(LV2.gutter), crossAlignment: .center) {
            FlexBox(direction: .column, crossAlignment: .stretch) {
                Image(image: image, sizePreset: .fill, cornerRadius: .small)
            }
            .flexGrow(1)
            FlexBox(direction: .column, spacing: CGFloat(LV2.gapRow(mode))) {
                for b in p.beside { block(b, mode: mode) }
            }
            .flexGrow(1)
        }
        .alignSelf(.stretch)
    }

    /// [icon | mark] [lead] main [spacer trailing]; a centred row centres its content. Plate = `.card` on
    /// this row only (<= 1 per frame).
    static func row(_ l: LV2Line) -> FlexBox {
        let centred = l.align == .center && l.trailing == nil
        let inner = FlexBox(direction: .row, spacing: CGFloat(LV2.gapInline), alignment: centred ? .center : .start,
                            crossAlignment: .center) {
            if let g = l.glyph {
                icon(g, filled: l.filled)
            } else if let m = l.mark {
                FlexBox(direction: .row, alignment: .center) { text(LV2Text(m, l.main.style, l.main.tone)) }
                    .padding(.horizontal, 8)
            }
            if let lead = l.lead { text(lead).flexShrink(0) }
            text(l.main).flexShrink(1)
            if let tr = l.trailing {
                FlexBox {}.flexGrow(1)
                text(tr).flexShrink(0)
            }
        }
        var box = inner.alignSelf(.stretch)
        if l.indent { box = FlexBox(direction: .row) { inner.flexGrow(1) }.padding(.leading, CGFloat(LV2.indent)) }
        if l.plate {
            box = FlexBox(direction: .row, crossAlignment: .center,
                          padding: EdgeInsets(top: CGFloat(LV2.plateV), bottom: CGFloat(LV2.plateV),
                                              leading: CGFloat(LV2.plateH), trailing: CGFloat(LV2.plateH))) {
                inner.flexGrow(1)
            }
            .background(.card)
        }
        return box.alignSelf(.stretch)
    }

    /// Column-major table: one row of column boxes, one-line cells (spec §3.4) [HW H1: alignment].
    static func table(_ cols: [LV2Column], mode: LV2Mode) -> FlexBox {
        FlexBox(direction: .row, spacing: CGFloat(cols.count == 4 ? LV2.kvGutter : LV2.gutter), crossAlignment: .start) {
            for c in cols {
                FlexBox(direction: .column, spacing: CGFloat(LV2.gapRow(mode))) {
                    if let h = c.header { Text(h, style: .meta, color: .secondary) }
                    for (i, cell) in c.cells.enumerated() {
                        if i < c.icons.count, let g = c.icons[i] {
                            FlexBox(direction: .row, spacing: CGFloat(LV2.gapInline), crossAlignment: .center) {
                                icon(g, filled: g == .star)
                                text(cell)
                            }
                        } else {
                            text(cell)
                        }
                    }
                }
                .flexGrow(Float(c.grow))
            }
        }
        .alignSelf(.stretch)
    }

    static func strip(_ items: [LV2StripItem]) -> FlexBox {
        FlexBox(direction: .row, spacing: CGFloat(LV2.gutter), alignment: .center, crossAlignment: .center) {
            for it in items.prefix(3) {
                FlexBox(direction: .row, spacing: 6, crossAlignment: .center) {
                    icon(it.glyph)
                    Text(it.text, style: .meta, color: .secondary)
                }
            }
        }
        .alignSelf(.stretch)
    }

    /// The v1 rail: one row with one button; with two buttons (or the width fallback) the state cluster
    /// above the button row. The state word never shrinks.
    static func rail(_ r: LV2Rail, onAction: @escaping @Sendable (LensAction) -> Void) -> [any ViewComponent] {
        let word = LensWidthTable.lensWord(r.rail)
        if r.stacked {
            return [LensFrameRenderer.stateCluster(r.rail, word: word),
                    LensFrameRenderer.buttonGroup(r.rail, labels: r.labels, onAction: onAction)]
        }
        return [LensFrameRenderer.railRow(r.rail, labels: r.labels, onAction: onAction)]
    }

    // MARK: Pieces

    static func style(_ s: LV2Style) -> TextStyle {
        switch s {
        case .heading: return .heading
        case .body: return .body
        case .meta: return .meta
        }
    }

    static func text(_ t: LV2Text) -> Text {
        Text(t.text, style: style(t.style), color: t.tone == .primary ? .primary : .secondary)
    }

    /// Outline only (LX §2.1: filled glares on an additive lens); the ★ pick may be filled.
    static func icon(_ g: LV2Glyph, filled: Bool = false) -> Icon {
        Icon(name: iconName(g), style: filled ? .filled : .outline)
    }

    static func iconName(_ g: LV2Glyph) -> IconName {
        switch g {
        case .speechBubble: return .speechBubble
        case .speechBubbleOff: return .speechBubbleOff
        case .threeDotSpeechBubble: return .threeDotSpeechBubble
        case .threeDotsHorizontal: return .threeDotsHorizontal
        case .speakerWithTwoArcs: return .speakerWithTwoArcs
        case .speakerOff: return .speakerOff
        case .checkmark: return .checkmark
        case .checkmarkCircle: return .checkmarkCircle
        case .x: return .x
        case .plus: return .plus
        case .star: return .star
        case .exclamationTriangle: return .exclamationTriangle
        case .exclamationCircle: return .exclamationCircle
        case .globe: return .globeWesternHemisphere
        case .pencil: return .pencil
        case .calendar: return .calendar
        case .clock: return .clock
        case .cloud: return .cloud
        case .cloudRain: return .cloudFiveDashes
        case .sun: return .circle8RaysLarge
        case .person: return .person
        case .arrowRight: return .arrowRight
        case .arrowULeft: return .arrowULeft
        case .caretDown: return .caretDown
        case .padlock: return .padlockClosed
        case .triangleRight: return .triangleRight
        case .pause: return .twoLinesParallel
        case .retry: return .twoArrowsClockwise
        case .info: return .iCircle
        case .lightBulb: return .lightBulb
        case .eye: return .eye
        case .picture: return .mountainSquare
        case .list: return .threeHorizontalLines
        case .threePeople: return .threePeopleOverlapping
        }
    }
}

// MARK: - Patch M4: Picture sizes test bitmaps (docs/visuals-m4/SPEC.md §4.3.1; BUILD_PLAN P1 item 8)

/// Full-screen JPEG test bitmaps of a target size (16, 32, 64 KB) for Developer › Lens ruler › Picture sizes. A
/// textured pattern (bright, so the additive lens shows it) is encoded at the JPEG quality that lands nearest the
/// target. Held in memory only while the page runs; never written to disk. App-only (UIKit).
final class LensPictureSizeBitmaps: @unchecked Sendable {
    static let shared = LensPictureSizeBitmaps()

    private let lock = NSLock()
    private var images: [String: (image: UIImage, bytes: Int)] = [:]

    func image(forKey key: String) -> UIImage? {
        guard LensPictureSizeProbe.isProbeKey(key) else { return nil }
        lock.lock(); defer { lock.unlock() }
        return images[key]?.image
    }

    func bytes(forKey key: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return images[key]?.bytes
    }

    func clear() {
        lock.lock(); images.removeAll(); lock.unlock()
    }

    /// Builds (once) the bitmap for `kilobytes` in a `width` x `height` box; returns its key and the JPEG size.
    func prepare(kilobytes: Int, width: Int, height: Int) -> (key: String, bytes: Int)? {
        let key = LensPictureSizeProbe.key(kilobytes: kilobytes)
        lock.lock()
        if let hit = images[key] { lock.unlock(); return (key, hit.bytes) }
        lock.unlock()
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        // Deterministic texture: fine detail costs JPEG bytes, as a real photo does.
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        let raw = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor(white: 0.55, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let cell = 6
            for y in stride(from: 0, to: height, by: cell) {
                for x in stride(from: 0, to: width, by: cell) {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    let v = 0.35 + Double((seed >> 33) % 600) / 1000
                    UIColor(hue: Double((seed >> 20) % 360) / 360, saturation: 0.35, brightness: v, alpha: 1).setFill()
                    ctx.fill(CGRect(x: x, y: y, width: cell, height: cell))
                }
            }
        }
        let target = kilobytes * 1024
        var best: (data: Data, diff: Int)?
        for q in stride(from: 0.95, through: 0.05, by: -0.05) {
            guard let d = raw.jpegData(compressionQuality: q) else { continue }
            let diff = abs(d.count - target)
            if best == nil || diff < best!.diff { best = (d, diff) }
            if d.count <= target { break }
        }
        guard let data = best?.data, let decoded = UIImage(data: data) else { return nil }
        lock.lock()
        images[key] = (decoded, data.count)
        lock.unlock()
        return (key, data.count)
    }
}
