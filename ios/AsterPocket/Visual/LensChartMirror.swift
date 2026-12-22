// Phone copies of visual answers: the chart mirror (CHART_SPEC §9) and the fact card, for
// Recent conversations (history detail) and Developer › Last on lens (BIG_ROUND_PLAN D7: never on
// Home). Owner: V. U places these views; it never redraws a chart itself.
//
// APP-ONLY (SwiftUI + Charts). NEVER import MWDATDisplay here.
// The chart is always white on black, because it shows what the lens shows. The status line says
// honestly where the answer went: "On your lens", "Lens off · shown here", "On your lens as text".
// "On your lens" means SENT to the glasses, not seen (PM 2): nothing here is hardware-verified.

import SwiftUI
import UIKit

struct LensChartMirror: View {
    enum LensStatus: String, Sendable { case onLens, lensOff, textOnLens }
    let spec: LensChartSpec
    let status: LensStatus

    init(spec: LensChartSpec, status: LensStatus) { self.spec = spec; self.status = status }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LensVisualStatusLabel(status: status)
            VStack(alignment: .leading, spacing: 10) {
                LensChartView(spec: spec, layout: .full)
                    .scaleEffect(scale, anchor: .topLeading)
                    .frame(width: LensChartTokens.width * scale, height: LensChartBitmapSize.full.cgHeight * scale,
                           alignment: .topLeading)
                Text(spec.takeaway)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.white)
            }
            .padding(16)
            .background(Color.black, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private let scale: CGFloat = 0.56   // 552 → ≈ 309 pt inside a 358 pt card

    private var accessibilityText: String {
        let d = LensNumber.decimals(for: spec.series.map(\.value), unit: spec.unit)
        let pts = spec.series.map { "\($0.label) \(LensNumber.format($0.value, unit: spec.unit, decimals: d))" }
        return "\(spec.title). \(spec.takeaway). " + pts.joined(separator: ", ") + ". " + LensVisualStatusLabel.text(status)
    }
}

/// The fact card as the lens draws it: the value big, the label, the source, and the small image
/// when one was fetched (images are fetched only with `flagLensImages`).
struct LensFactMirror: View {
    let value: String
    let label: String
    let source: String?
    let imageJPEG: Data?
    let status: LensChartMirror.LensStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LensVisualStatusLabel(status: status == .textOnLens ? .onLens : status)
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(value)
                        .font(.system(size: 40, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text(label)
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color(white: 0.81))
                        .lineLimit(2)
                    if let source, !source.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "globe")
                            Text(source).lineLimit(1)
                        }
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color(white: 0.62))
                    }
                }
                Spacer(minLength: 0)
                if let imageJPEG, let ui = UIImage(data: imageJPEG) {
                    Image(uiImage: ui)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 88, maxHeight: 88)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .accessibilityHidden(true)
                }
            }
            .padding(16)
            .background(Color.black, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(value). \(label)." + (source.map { " From \($0)." } ?? "") + " "
                            + LensVisualStatusLabel.text(status == .textOnLens ? .onLens : status))
    }
}

/// One history visual (fact or chart) with its lens status, for U's history detail.
struct HistoryVisualView: View {
    let visual: HistoryVisual
    /// The card entry's own `sent` flag: false means the lens was off or refused it.
    let sent: Bool

    var body: some View {
        switch visual {
        case .fact(let f):
            LensFactMirror(value: f.value, label: f.label, source: f.source, imageJPEG: f.imageJPEG,
                           status: sent ? .onLens : .lensOff)
        case .chart(let c):
            LensChartMirror(spec: c.spec, status: sent ? (c.shownAsText ? .textOnLens : .onLens) : .lensOff)
        }
    }
}

struct LensVisualStatusLabel: View {
    let status: LensChartMirror.LensStatus

    static func text(_ s: LensChartMirror.LensStatus) -> String {
        switch s {
        case .onLens: return "On your lens"
        case .lensOff: return "Lens off · shown here"
        case .textOnLens: return "On your lens as text"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: status == .lensOff ? "iphone" : "eyeglasses")
            Text(Self.text(status))
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(.secondary)
    }
}
