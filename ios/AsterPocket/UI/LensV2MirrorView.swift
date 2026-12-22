// Phone mirror of a Lens v2 frame (design/lens-v2/LENS_V2_SPEC.md §10: "each screen also updates the phone
// mirror from the same model, so the phone and the lens never drift"). Drawn from the same `LV2Frame` the
// lens renderer draws: strip, the MAIN groups in render order (hero centred), the v1 rail. An approximation
// (SF fonts, not the lens type ramp) [HW H1]. White on black like the additive display.

import SwiftUI

struct LensV2MirrorView: View {
    let frame: LV2Frame
    var onAction: ((LensAction) -> Void)? = nil

    /// Phone points per lens pixel for the lift (the same scale as LensMirrorView).
    private static let liftScale = 0.5

    private let ink = Color.white
    private let dim = Color.white.opacity(0.62)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !frame.strip.isEmpty {
                HStack(spacing: 12) {
                    ForEach(Array(frame.strip.enumerated()), id: \.offset) { _, item in
                        HStack(spacing: 4) {
                            Image(systemName: item.glyph.sfSymbol).accessibilityHidden(true)
                            Text(item.text)
                        }
                        .font(.caption)
                        .foregroundStyle(dim)
                    }
                }
            }
            Spacer(minLength: frame.mode == .moving ? 40 : 4)
            VStack(alignment: .leading, spacing: frame.mode == .still ? 12 : 8) {
                ForEach(Array(frame.main.enumerated()), id: \.offset) { _, group in
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(group.blocks.enumerated()), id: \.offset) { _, block in
                            blockView(block)
                        }
                    }
                }
            }
            Spacer(minLength: 4)
            rail
        }
        .padding(16)
        // Lens position (Middle = 48 lens px), approximate, as LensMirrorView's v1 body.
        .padding(.bottom, frame.lift * Self.liftScale)
        .frame(maxWidth: .infinity, minHeight: 260, alignment: .topLeading)
        .background(Color.black, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: onAction == nil ? .combine : .contain)
        .accessibilityLabel(accessibilityText)
    }

    // MARK: Blocks

    @ViewBuilder private func blockView(_ b: LV2Block) -> some View {
        switch b {
        case .row(let l):
            rowView(l)
        case .table(let cols):
            HStack(alignment: .top, spacing: 12) {
                ForEach(Array(cols.enumerated()), id: \.offset) { _, c in
                    VStack(alignment: .leading, spacing: 3) {
                        if let h = c.header { Text(h).font(.caption).foregroundStyle(dim) }
                        ForEach(Array(c.cells.enumerated()), id: \.offset) { i, cell in
                            HStack(spacing: 4) {
                                if i < c.icons.count, let g = c.icons[i] {
                                    Image(systemName: g.sfSymbol).font(.caption).accessibilityHidden(true)
                                }
                                text(cell)
                            }
                        }
                    }
                    .frame(maxWidth: c.grow > 0 ? .infinity : nil, alignment: .leading)
                }
            }
        case .panes(let panes):
            HStack(alignment: .top, spacing: 12) {
                ForEach(Array(panes.enumerated()), id: \.offset) { _, p in
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(p.blocks.enumerated()), id: \.offset) { _, pb in AnyView(blockView(pb)) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        case .photo(let p):
            photoView(p)
        }
    }

    @ViewBuilder private func photoView(_ p: LV2Photo) -> some View {
        if let ui = PictureLookup.shared.image(forKey: p.key) ?? LensImageStore.shared.image(forKey: p.key) {
            if p.full {
                VStack(alignment: .center, spacing: 4) {
                    Image(uiImage: ui).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 150)
                        .accessibilityHidden(true)
                    ForEach(Array(p.beside.enumerated()), id: \.offset) { _, b in AnyView(blockView(b)) }
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    Image(uiImage: ui).resizable().scaledToFit().frame(maxWidth: 110, maxHeight: 110)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(p.beside.enumerated()), id: \.offset) { _, b in AnyView(blockView(b)) }
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(p.twin.enumerated()), id: \.offset) { _, b in AnyView(blockView(b)) }
            }
        }
    }

    private func rowView(_ l: LV2Line) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let g = l.glyph {
                Image(systemName: g.sfSymbol).font(font(l.main.style)).foregroundStyle(color(l.main.tone))
                    .symbolVariant(l.filled ? .fill : .none)
                    .accessibilityHidden(true)
            } else if let m = l.mark {
                Text(m).font(font(l.main.style)).foregroundStyle(color(l.main.tone))
            }
            if let lead = l.lead { text(lead) }
            text(l.main).lineLimit(l.maxLines).multilineTextAlignment(l.align == .center ? .center : .leading)
            if let tr = l.trailing {
                Spacer(minLength: 6)
                text(tr)
            }
        }
        .padding(.vertical, l.plate ? 4 : 0)
        .padding(.horizontal, l.plate ? 8 : 0)
        .padding(.leading, l.indent ? 20 : 0)
        .frame(maxWidth: .infinity, alignment: l.align == .center && l.trailing == nil ? .center : .leading)
        .background(l.plate ? Color.white.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func text(_ t: LV2Text) -> some View {
        Text(t.text).font(font(t.style)).foregroundStyle(color(t.tone))
    }

    private func font(_ s: LV2Style) -> Font {
        switch s {
        case .heading: return .title2.weight(.semibold)
        case .body: return .body
        case .meta: return .footnote
        }
    }

    private func color(_ t: LV2Tone) -> Color { t == .primary ? ink : dim }

    // MARK: Rail (the v1 rail)

    private var rail: some View {
        let r = frame.rail.rail
        return HStack(spacing: 8) {
            Image(systemName: r.word.glyph.sfSymbol).accessibilityHidden(true)
            Text(LensWidthTable.lensWord(r)).font(.callout)
            if r.quiet { Image(systemName: LensGlyph.speakerOff.sfSymbol).accessibilityHidden(true) }
            Spacer(minLength: 8)
            railButton(r.primary, primary: true)
            if let s = r.secondary, s != r.primary { railButton(s, primary: false) }
        }
        .foregroundStyle(ink)
    }

    @ViewBuilder private func railButton(_ action: LensAction, primary: Bool) -> some View {
        let label = frame.rail.labels[action] ?? action.label
        if let onAction {
            Button(label) { onAction(action) }
                .buttonStyle(.bordered)
                .tint(.white)
        } else {
            Text(label)
                .font(.callout)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .overlay(Capsule().stroke(Color.white.opacity(primary ? 1 : 0.5), lineWidth: primary ? 2 : 1))
        }
    }

    private var accessibilityText: String {
        var parts: [String] = frame.strip.map(\.text)
        for g in frame.main {
            for b in g.blocks {
                if let l = b.line { parts.append([l.lead?.text, l.main.text, l.trailing?.text].compactMap { $0 }.joined(separator: " ")) }
            }
        }
        parts.append(frame.rail.rail.label)
        return "On your lens: " + parts.joined(separator: ". ")
    }
}
