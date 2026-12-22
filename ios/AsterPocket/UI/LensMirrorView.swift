// Phone mirror of the last frame SENT to the lens (LENS_EXPERIENCE.md §11.3, PM 26).
// Owner: P5.
//
// A SwiftUI approximation built from the pure `LensFrame` (D12): white on black like the
// additive display, bottom-anchored, one rail with the state word and the buttons (the
// primary marked as focused). It is NOT a pixel-accurate preview: the real character
// widths and anchoring are [HW H1]. The header always says "sent", never "shown" (PM 2).
//
// Fidelity (lens critique 2026-10-01 #5): the plate's rows come from `LensPlateLayout`, the
// same list the lens renderer draws, so the words, order and weights match the lens. The plate
// is filled (the lens's only lit surface), the state word is drawn in the lens's dim meta
// style, the stacked rail (§3.2) and the Lens position lift (§12, approximate) are shown.
//
// Build A (package L, STABILITY_SPEC §4): the state word is the lens word only, quiet shows as the
// speaker-slash icon after it (the accessibility text keeps "Listening · Quiet"); choice buttons show
// their option (LensChoices); plate rows are the fitted rows the lens draws (phone ellipsis).
//
// Readable with Dynamic Type (§12): at accessibility sizes the rail stacks (state, then each
// button on its own full-width row) and compare values move under their labels, so no label
// breaks mid-word and no value is cut. With `onAction` the rail's buttons are real buttons
// that do what a pinch on them would do (§12 Motor); without it they are labels.

import SwiftUI

struct LensMirrorView: View {
    let frame: LensFrame
    var onAction: ((LensAction) -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var typeSize

    private let ink = Color.white
    private let dim = Color.white.opacity(0.62)
    /// Phone points per lens pixel for the lift (a 600 px lens drawn about 300 pt wide).
    private static let liftScale = 0.5

    private var stacked: Bool { typeSize.isAccessibilitySize }

    var body: some View {
        if let v2 = frame.v2 {
            // Lens v2: the same model the lens renderer draws (LENS_V2_SPEC §10).
            LensV2MirrorView(frame: v2, onAction: onAction)
        } else {
            v1Body
        }
    }

    private var v1Body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if case .picture(let caption, let source, let image, let index, let total)? = frame.content,
               let ui = PictureLookup.shared.image(forKey: image.key) {
                // Patch A2 P3: the picture as sent (no plate: black is see-through), caption, source.
                pictureMirror(ui, caption: caption, source: PictureSources.sourceLine(source, index: index, of: total))
            } else if let content = frame.content {
                plate(content)
            }
            lowerRows
        }
        .padding(16)
        .padding(.bottom, frame.lift * Self.liftScale)
        .frame(maxWidth: .infinity, minHeight: 120, alignment: .bottomLeading)
        .background(Color.black, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: onAction == nil ? .combine : .contain)
        .accessibilityLabel(accessibilityText)
    }

    private func pictureMirror(_ image: UIImage, caption: String, source: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 160)
                .accessibilityLabel("Picture: \(caption)")
            text(LensPlateText(caption, .body))
            // Patch M2 V5: the source is plain text, as on the lens (no globe).
            glyphText(nil, LensPlateText(source, .meta, .secondary))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Plate (§5), from the shared layout

    private func plate(_ c: LensContent) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(LensPlateLayout.lines(for: c).enumerated()), id: \.offset) { _, line in
                plateLine(line)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder private func plateLine(_ line: LensPlateLine) -> some View {
        if let trailing = line.trailing {
            if stacked {
                VStack(alignment: .leading, spacing: 2) {
                    glyphText(line.glyph, line.main)
                    text(trailing).padding(.leading, line.glyph == nil ? 0 : 26)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    glyphText(line.glyph, line.main)
                    Spacer(minLength: 8)
                    text(trailing).fixedSize()
                }
            }
        } else {
            glyphText(line.glyph, line.main)
        }
    }

    private func glyphText(_ rawGlyph: LensGlyph?, _ t: LensPlateText) -> some View {
        // Patch M2 V5: mirrors the lens, where a source / provenance row never carries the web globe.
        let glyph = rawGlyph == .globeWesternHemisphere ? nil : rawGlyph
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let glyph {
                Image(systemName: glyph.sfSymbol)
                    .font(font(t.style).weight(.regular))
                    .foregroundStyle(color(t.tone))
                    .frame(minWidth: 18)
                    .accessibilityHidden(true)
            }
            text(t)
        }
    }

    private func text(_ t: LensPlateText) -> some View {
        Text(t.text)
            .font(font(t.style))
            .foregroundStyle(color(t.tone))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func font(_ s: LensPlateStyle) -> Font {
        switch s {
        case .heading: return .title3.weight(.semibold)
        case .body: return .body
        case .meta: return .footnote
        }
    }

    private func color(_ tone: LensPlateTone) -> Color { tone == .primary ? ink : dim }

    // MARK: Note row and rail (§3.2), as the lens stacks them

    @ViewBuilder private var lowerRows: some View {
        if let rail = frame.rail {
            if frame.stackedRail {
                // Width fallback: the state cluster moves above the buttons; a status note shares it.
                if let note = frame.note, note.channel == .status,
                   let line = LensPlateLayout.stackedStatusLine(rail.word.text, note: note.text, quiet: rail.quiet) {
                    stateCluster(rail.word.glyph, line, quiet: rail.quiet)
                } else {
                    if let note = frame.note { noteRow(note) }
                    stateCluster(rail.word.glyph, rail.word.text, quiet: rail.quiet)
                }
                railButtons(primary: rail.primary, secondary: rail.secondary)
            } else {
                if let note = frame.note { noteRow(note) }
                railView(rail)
            }
        } else {
            if let note = frame.note { noteRow(note) }
            if case .nonceTest = frame.content {
                railButtons(primary: .confirmSeen, secondary: nil)
            }
        }
    }

    private func noteRow(_ note: LensNote) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let g = note.glyph { Image(systemName: g.sfSymbol).accessibilityHidden(true) }
            Text(note.text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.footnote)
        .foregroundStyle(dim)
    }

    /// State glyph + word in the lens's style (body, primary: the brightest rail text, because it
    /// is the mic indicator, T2): the phone shows the true weight.
    private func stateCluster(_ glyph: LensGlyph, _ word: String, quiet: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: glyph.sfSymbol).accessibilityHidden(true)
            Text(word).lineLimit(1).minimumScaleFactor(0.8)
            if quiet { Image(systemName: LensGlyph.speakerOff.sfSymbol).accessibilityHidden(true) }
        }
        .font(.callout.weight(.medium))
        .foregroundStyle(ink)
    }

    @ViewBuilder private func railView(_ rail: LensRail) -> some View {
        if stacked {
            VStack(alignment: .leading, spacing: 8) {
                stateCluster(rail.word.glyph, rail.word.text, quiet: rail.quiet)
                railButtons(primary: rail.primary, secondary: rail.secondary)
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    stateCluster(rail.word.glyph, rail.word.text, quiet: rail.quiet).fixedSize()
                    Spacer(minLength: 8)
                    railButtons(primary: rail.primary, secondary: rail.secondary)
                }
                VStack(alignment: .leading, spacing: 8) {
                    stateCluster(rail.word.glyph, rail.word.text, quiet: rail.quiet)
                    railButtons(primary: rail.primary, secondary: rail.secondary)
                }
            }
        }
    }

    @ViewBuilder private func railButtons(primary: LensAction, secondary: LensAction?) -> some View {
        if stacked {
            VStack(alignment: .leading, spacing: 8) {
                lensButton(primary, focused: true)
                if let secondary, secondary != primary { lensButton(secondary, focused: false) }
            }
        } else {
            HStack(spacing: 8) {
                lensButton(primary, focused: true)
                if let secondary, secondary != primary { lensButton(secondary, focused: false) }
            }
        }
    }

    @ViewBuilder private func lensButton(_ a: LensAction, focused: Bool) -> some View {
        let label = HStack(spacing: 4) {
            if let g = a.glyph { Image(systemName: g.sfSymbol).font(.caption.weight(.semibold)).accessibilityHidden(true) }
            Text(LensChoices.label(a, in: frame)).font(.callout.weight(.semibold)).lineLimit(1)
        }
        // A pill never wraps inside; at accessibility sizes it takes a full row instead.
        .fixedSize(horizontal: !stacked, vertical: true)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: stacked ? .infinity : nil, minHeight: 44, alignment: .leading)
        .foregroundStyle(ink)
        .overlay(Capsule().stroke(Color.white.opacity(focused ? 1 : 0.35), lineWidth: focused ? 2 : 1))
        .contentShape(Capsule())
        if let onAction, a != .confirmSeen {
            Button { onAction(a) } label: { label }
                .buttonStyle(.plain)
                .accessibilityLabel(LensChoices.label(a, in: frame))
                .accessibilityHint("Does what a pinch on the lens button does.")
        } else {
            label
        }
    }

    private var accessibilityText: String {
        var parts: [String] = []
        if let rail = frame.rail { parts.append(rail.label) }
        if let content = frame.content {
            parts.append("Card: " + LensPlateLayout.strings(for: content).joined(separator: ", "))
        }
        if let note = frame.note { parts.append(note.text) }
        if let rail = frame.rail {
            parts.append("Pinch does \(LensChoices.label(rail.primary, in: frame))"
                         + (rail.secondary.map { ", swipe for \(LensChoices.label($0, in: frame))" } ?? ""))
        }
        if frame.lift > 0 { parts.append("Lens position Middle, approximate") }
        return parts.joined(separator: ". ")
    }
}

#Preview("Mirror · compare card") {
    LensMirrorView(frame: PreviewData.compareFrame).padding().asterScreen()
}

#Preview("Mirror · paused") {
    LensMirrorView(frame: LensFrames.state(LensFrames.pausedRail, note: LensFrames.pausedNote, cls: .micTruth))
        .padding().asterScreen()
}
