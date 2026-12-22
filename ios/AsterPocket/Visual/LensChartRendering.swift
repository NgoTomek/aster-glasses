// Lens chart drawing and bitmap renderer (design/charts/CHART_SPEC.md §2-§4). Owner: V.
//
// APP-ONLY (SwiftUI + Charts). NEVER import MWDATDisplay here (Text / Image / Button clash).
// Ported from design/charts/LensCharts.swift sections 3 and 4 (the drawing code is unchanged;
// `LensChartLayout` became the pure `LensChartBitmapSize` in Lens/LensChartModel.swift so the
// estimator and this renderer share one size rule). Glasses/LensCardsRenderer.swift takes the
// `UIImage` from `LensChartBitmapStore` and wraps it in `MWDATDisplay.Image(image:sizePreset:.fill)`.
// The design preview tool (design/charts/preview-tool) still compiles the design copy, not this file.
//
// Every pixel value is a v0 proxy until hardware tests H1 / C1-C4. `Image(image:)` itself is
// unproven on the glasses (CHART_SPEC §2): the bitmap path ships behind `flagLensCharts` (off).

import Charts
import CoreGraphics
import ImageIO
import SwiftUI
import UIKit

// MARK: - 3. Tokens and layout

/// Lens chart tokens. White/grey on black; black is see-through on the additive lens.
enum LensChartTokens {
    static let width: CGFloat = 552            // 600 - 2 × 24 root insets
    static let titleBand: CGFloat = 32
    // Ink (grey levels; the bitmap is converted to 8-bit grey before sending).
    static let ink = Color(white: 1.0)          // highlight mark, its label, hero numbers
    static let support = Color(white: 0.81)     // ≈ text.support #cfd3d9: labels, title
    static let context = Color(white: 0.56)     // the other marks: visible, clearly second
    static let track = Color(white: 0.20)       // progress track only; reads as a faint glow
    /// Optional accent, used ONLY for the highlight mark and ONLY if hardware test H9 shows colour
    /// survives the waveguide. Default off: `LensChartStyle.accent == false`.
    static let accent = Color(red: 0.80, green: 0.97, blue: 0.60)   // #ccf798
    // Type (pixels at scale 1 = lens pixels if `.fill` maps 552 px wide 1:1; hardware test C1).
    static let titleFont = Font.system(size: 24, weight: .semibold)
    static let labelFont = Font.system(size: 24, weight: .medium).monospacedDigit()
    static let valueFont = Font.system(size: 28, weight: .semibold).monospacedDigit()
    static let heroFont = Font.system(size: 64, weight: .semibold).monospacedDigit()
    static let ringFont = Font.system(size: 34, weight: .semibold).monospacedDigit()
    // Strokes.
    static let line: CGFloat = 6
    static let sparkLine: CGFloat = 5
    static let ring: CGFloat = 18
    static let barCorner: CGFloat = 6
    static let baseline: CGFloat = 2
    static let dot: CGFloat = 16
}

struct LensChartStyle: Sendable, Equatable {
    var accent: Bool = false
    init(accent: Bool = false) { self.accent = accent }
    var highlightColor: Color { accent ? LensChartTokens.accent : LensChartTokens.ink }
}

extension LensChartBitmapSize {
    var cgHeight: CGFloat { CGFloat(height) }
    var showsTitle: Bool { self == .full }
    var plotHeight: CGFloat { cgHeight - (showsTitle ? LensChartTokens.titleBand : 0) }
}

// MARK: - 3. Drawing

struct LensChartView: View {
    let spec: LensChartSpec
    let layout: LensChartBitmapSize
    let style: LensChartStyle

    init(spec: LensChartSpec, layout: LensChartBitmapSize, style: LensChartStyle = .init()) {
        self.spec = spec; self.layout = layout; self.style = style
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if layout.showsTitle {
                Text(spec.title)
                    .font(LensChartTokens.titleFont)
                    .foregroundStyle(LensChartTokens.support)
                    .lineLimit(1)
                    .frame(height: LensChartTokens.titleBand, alignment: .topLeading)
            }
            plot.frame(height: layout.plotHeight)
        }
        .frame(width: LensChartTokens.width, height: layout.cgHeight, alignment: .topLeading)
        .background(Color.black)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder private var plot: some View {
        switch spec.type {
        case .bar: BarPlot(spec: spec, style: style)
        case .compare: ComparePlot(spec: spec, style: style)
        case .trend: TrendPlot(spec: spec, style: style)
        case .progress: ProgressPlot(spec: spec, style: style)
        case .spark: SparkPlot(spec: spec, style: style)
        }
    }
}

private extension LensChartSpec {
    var decimals: Int { LensNumber.decimals(for: series.map(\.value) + [target ?? 0], unit: unit) }
    func text(_ v: Double) -> String { LensNumber.format(v, unit: unit, decimals: decimals) }
}

/// Vertical bars from zero. Only the highlight carries its value; the others are context.
struct BarPlot: View {
    let spec: LensChartSpec
    let style: LensChartStyle

    var body: some View {
        let maxV = spec.series.map(\.value).max() ?? 1
        Chart {
            ForEach(Array(spec.series.enumerated()), id: \.offset) { i, p in
                BarMark(x: .value("Label", p.label), y: .value("Value", p.value), width: .ratio(0.6))
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: LensChartTokens.barCorner,
                                                      topTrailingRadius: LensChartTokens.barCorner))
                    .foregroundStyle(i == spec.highlight ? style.highlightColor : LensChartTokens.context)
                    .annotation(position: .top, spacing: 4) {
                        if i == spec.highlight {
                            Text(spec.text(p.value)).font(LensChartTokens.valueFont)
                                .foregroundStyle(LensChartTokens.ink).fixedSize()
                        }
                    }
            }
            RuleMark(y: .value("Zero", 0))
                .lineStyle(StrokeStyle(lineWidth: LensChartTokens.baseline))
                .foregroundStyle(LensChartTokens.context)
        }
        // Headroom so the highlight's value label is never clipped (≈ 36 px of a ~110 px plot).
        .chartYScale(domain: 0...(maxV * 1.42))
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .chartXAxis {
            AxisMarks { value in
                AxisValueLabel(centered: true) {
                    let label = value.as(String.self) ?? ""
                    let isHi = spec.series.indices.contains(spec.highlight) && spec.series[spec.highlight].label == label
                    Text(label).font(LensChartTokens.labelFont)
                        .foregroundStyle(isHi ? LensChartTokens.ink : LensChartTokens.support)
                }
            }
        }
    }
}

/// Horizontal bars for named options. Label · bar · value on one line per option.
struct ComparePlot: View {
    let spec: LensChartSpec
    let style: LensChartStyle

    var body: some View {
        let maxV = max(spec.series.map(\.value).max() ?? 1, .leastNonzeroMagnitude)
        let rows = spec.series.count
        GeometryReader { geo in
            let rowH = geo.size.height / CGFloat(rows)
            let barH = min(22, rowH * 0.55)
            let labelW: CGFloat = 132
            let valueW: CGFloat = 120
            let barMax = geo.size.width - labelW - valueW - 24
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(spec.series.enumerated()), id: \.offset) { i, p in
                    let hi = i == spec.highlight
                    HStack(spacing: 12) {
                        // The pick is never colour alone: a filled star, as on the K3 compare card.
                        Text((hi ? "★ " : "") + p.label)
                            .font(LensChartTokens.labelFont)
                            .foregroundStyle(hi ? LensChartTokens.ink : LensChartTokens.support)
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .frame(width: labelW, alignment: .leading)
                        RoundedRectangle(cornerRadius: LensChartTokens.barCorner)
                            .fill(hi ? style.highlightColor : LensChartTokens.context)
                            .frame(width: max(LensChartTokens.barCorner * 2, barMax * CGFloat(p.value / maxV)),
                                   height: barH)
                        Text(spec.text(p.value))
                            .font(hi ? LensChartTokens.valueFont : LensChartTokens.labelFont)
                            .foregroundStyle(hi ? LensChartTokens.ink : LensChartTokens.support)
                            .lineLimit(1).fixedSize()
                        Spacer(minLength: 0)
                    }
                    .frame(height: rowH)
                }
            }
        }
    }
}

/// A line over time. Labels: the first value (grey) and the highlight (white, default the last).
/// The y-axis is fitted to the data, not zero: the shape is the message. Value labels are placed in
/// an overlay from the chart's own coordinates, so they sit above their dot and never on it.
struct TrendPlot: View {
    let spec: LensChartSpec
    let style: LensChartStyle

    var body: some View {
        let values = spec.series.map(\.value)
        let lo = values.min() ?? 0, hi = values.max() ?? 1
        let span = max(hi - lo, abs(hi) * 0.05, 1)
        let n = spec.series.count
        let h = spec.highlight
        VStack(spacing: 2) {
            Chart {
                ForEach(Array(spec.series.enumerated()), id: \.offset) { i, p in
                    LineMark(x: .value("Index", i), y: .value("Value", p.value))
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: LensChartTokens.line, lineCap: .round, lineJoin: .round))
                        .foregroundStyle(LensChartTokens.ink)
                }
                if h != 0 {
                    PointMark(x: .value("Index", 0), y: .value("Value", values[0]))
                        .symbolSize(LensChartTokens.dot * LensChartTokens.dot * 0.6)
                        .foregroundStyle(LensChartTokens.support)
                }
                PointMark(x: .value("Index", h), y: .value("Value", values[h]))
                    .symbolSize(LensChartTokens.dot * LensChartTokens.dot * 1.1)
                    .foregroundStyle(style.highlightColor)
            }
            .chartXScale(domain: 0...max(1, n - 1))
            // Headroom above for the value labels (≈ 0.75 of the data span), a little below.
            .chartYScale(domain: (lo - span * 0.12)...(hi + span * 0.75))
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartLegend(.hidden)
            .chartOverlay { proxy in
                GeometryReader { geo in
                    if let frame = proxy.plotFrame.map({ geo[$0] }) {
                        if h != 0 { label(0, proxy, frame, font: LensChartTokens.labelFont, color: LensChartTokens.support) }
                        label(h, proxy, frame, font: LensChartTokens.valueFont, color: LensChartTokens.ink)
                    }
                }
            }
            .padding(.horizontal, LensChartTokens.dot / 2)
            // Time labels: first and last only (plus the highlight when it is in between).
            HStack(spacing: 0) {
                Text(spec.series.first?.label ?? "")
                Spacer(minLength: 8)
                if h != 0 && h != n - 1 {
                    Text(spec.series[h].label).foregroundStyle(LensChartTokens.ink)
                    Spacer(minLength: 8)
                }
                Text(spec.series.last?.label ?? "")
            }
            .font(LensChartTokens.labelFont)
            .foregroundStyle(LensChartTokens.support)
            .frame(height: 30)
        }
    }

    /// A value label centred above its point, clamped inside the plot horizontally.
    @ViewBuilder
    private func label(_ i: Int, _ proxy: ChartProxy, _ frame: CGRect, font: Font, color: Color) -> some View {
        if let px = proxy.position(forX: i), let py = proxy.position(forY: spec.series[i].value) {
            let p = CGPoint(x: px, y: py)
            let text = spec.text(spec.series[i].value)
            let halfW = CGFloat(text.count) * 8 + 4          // ≈ half the width at 24-28 px
            let x = min(max(frame.minX + p.x, frame.minX + halfW), frame.maxX - halfW)
            let y = max(frame.minY + p.y - 30, frame.minY + 14)
            Text(text).font(font).foregroundStyle(color).fixedSize()
                .position(x: x, y: y)
        }
    }
}

/// One value against a target: a ring with the percentage inside, the value and target beside it.
struct ProgressPlot: View {
    let spec: LensChartSpec
    let style: LensChartStyle

    var body: some View {
        let v = spec.series.first?.value ?? 0
        let t = spec.target ?? 1
        let frac = v / t
        GeometryReader { geo in
            let d = min(geo.size.height - 8, 144)
            HStack(spacing: 28) {
                ZStack {
                    Circle().stroke(LensChartTokens.track, lineWidth: LensChartTokens.ring)
                    Circle()
                        .trim(from: 0, to: CGFloat(min(max(frac, 0), 1)))
                        .stroke(style.highlightColor,
                                style: StrokeStyle(lineWidth: LensChartTokens.ring, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text("\(LensChartSpec.progressPercent(value: v, target: t))%")
                        .font(LensChartTokens.ringFont)
                        .foregroundStyle(LensChartTokens.ink)
                        .minimumScaleFactor(0.6).lineLimit(1)
                        .padding(.horizontal, LensChartTokens.ring + 4)
                }
                .frame(width: d - LensChartTokens.ring, height: d - LensChartTokens.ring)
                .padding(LensChartTokens.ring / 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(spec.text(v))
                        .font(.system(size: 48, weight: .semibold).monospacedDigit())
                        .foregroundStyle(LensChartTokens.ink)
                    Text("of " + spec.text(t))
                        .font(LensChartTokens.labelFont)
                        .foregroundStyle(LensChartTokens.support)
                    if let label = spec.series.first?.label, !label.isEmpty, Double(label) == nil {
                        Text(label).font(LensChartTokens.labelFont).foregroundStyle(LensChartTokens.support)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(height: geo.size.height)
        }
    }
}

/// Big current number on the left, a thin trend on the right ending in a dot at "now".
struct SparkPlot: View {
    let spec: LensChartSpec
    let style: LensChartStyle

    var body: some View {
        let values = spec.series.map(\.value)
        let lo = values.min() ?? 0, hi = values.max() ?? 1
        let pad = max((hi - lo) * 0.12, 0.5)
        let n = spec.series.count
        HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 0) {
                Text(spec.text(spec.series[spec.highlight].value))
                    .font(LensChartTokens.heroFont)
                    .foregroundStyle(LensChartTokens.ink)
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text(spec.series[spec.highlight].label)
                    .font(LensChartTokens.labelFont)
                    .foregroundStyle(LensChartTokens.support)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            Chart {
                ForEach(Array(spec.series.enumerated()), id: \.offset) { i, p in
                    LineMark(x: .value("Index", i), y: .value("Value", p.value))
                        .interpolationMethod(.monotone)
                        .lineStyle(StrokeStyle(lineWidth: LensChartTokens.sparkLine, lineCap: .round, lineJoin: .round))
                        .foregroundStyle(LensChartTokens.context)
                }
                PointMark(x: .value("Index", spec.highlight), y: .value("Value", spec.series[spec.highlight].value))
                    .symbolSize(LensChartTokens.dot * LensChartTokens.dot * 1.1)
                    .foregroundStyle(style.highlightColor)
            }
            .chartXScale(domain: 0...max(1, n - 1))
            .chartYScale(domain: (lo - pad)...(hi + pad))
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartLegend(.hidden)
            .padding(.vertical, 18)
            .padding(.trailing, LensChartTokens.dot / 2)
        }
    }
}

// MARK: - 4. Renderer

struct LensChartBitmap: @unchecked Sendable {
    /// 8-bit grey, no alpha, exactly 552 × size.height pixels.
    let cgImage: CGImage
    let size: LensChartBitmapSize
    /// PNG bytes as a size proxy (the SDK re-encodes the UIImage itself, CHART_SPEC §4).
    let pngBytes: Int
    /// Pass to `MWDATDisplay.Image(image:sizePreset:.fill, cornerRadius:.none)`. scale 1 so the SDK
    /// sees 552 px, not 1656 px.
    var uiImage: UIImage { UIImage(cgImage: cgImage, scale: 1, orientation: .up) }
}

enum LensChartRenderFailure: Error, Sendable, Equatable { case doesNotFit, renderFailed, tooManyBytes(Int) }

@MainActor
enum LensChartRenderer {
    /// Aster's own cap. Meta publishes no byte limit (CHART_SPEC §4).
    static let maxPNGBytes = 24_000

    static func render(_ spec: LensChartSpec, size: LensChartBitmapSize,
                       style: LensChartStyle = .init()) -> Result<LensChartBitmap, LensChartRenderFailure> {
        let view = LensChartView(spec: spec, layout: size, style: style)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1                        // lens pixels, not phone pixels
        renderer.isOpaque = true                  // black background; black = see-through
        renderer.proposedSize = ProposedViewSize(width: LensChartTokens.width, height: size.cgHeight)
        guard let rgb = renderer.cgImage else { return .failure(.renderFailed) }
        let out = style.accent ? rgb : (greyscale(rgb) ?? rgb)
        guard let png = pngData(out) else { return .failure(.renderFailed) }
        guard png.count <= maxPNGBytes else { return .failure(.tooManyBytes(png.count)) }
        return .success(LensChartBitmap(cgImage: out, size: size, pngBytes: png.count))
    }

    /// 8-bit DeviceGray, no alpha: a quarter of the RGBA bytes and no accidental translucency.
    nonisolated static func greyscale(_ image: CGImage) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    nonisolated static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Renders every size the lens may need for this spec into the store (both sizes: Low / Middle
    /// and a note row are decided at send time). Returns false when no size rendered within the
    /// caps: the caller then sends the text fallback (`shown_as_text`).
    @discardableResult
    static func prepare(_ spec: LensChartSpec, store: LensChartBitmapStore = .shared,
                        log: ProbeLog = .shared) -> Bool {
        var any = false
        for size in LensChartBitmapSize.allCases {
            switch render(spec, size: size) {
            case .success(let bmp):
                store.put(bmp, for: spec)
                any = true
                log.log("chart_render", data: ["type": .string(spec.type.rawValue), "size": .string(size.rawValue),
                                               "png_bytes": .int(bmp.pngBytes), "ok": true])
            case .failure(let f):
                var reason = "render_failed"
                if case .tooManyBytes(let n) = f { reason = "too_many_bytes:\(n)" }
                log.log("chart_render", data: ["type": .string(spec.type.rawValue), "size": .string(size.rawValue),
                                               "ok": false, "error": .string(reason)])
            }
        }
        return any
    }
}

/// Chart bitmaps kept for the card's lifetime (CHART_SPEC §11 item 3: the mirror and a re-send
/// reuse them). A few recent specs only; read from the lens renderer on any thread.
final class LensChartBitmapStore: @unchecked Sendable {
    static let shared = LensChartBitmapStore()
    static let capacity = 6

    private struct Entry { let key: String; let bitmap: LensChartBitmap }
    private let lock = NSLock()
    private var entries: [Entry] = []

    static func key(_ spec: LensChartSpec, _ size: LensChartBitmapSize) -> String {
        size.rawValue + "|" + String(describing: spec)
    }

    func put(_ bitmap: LensChartBitmap, for spec: LensChartSpec) {
        let k = Self.key(spec, bitmap.size)
        lock.lock(); defer { lock.unlock() }
        entries.removeAll { $0.key == k }
        entries.append(Entry(key: k, bitmap: bitmap))
        if entries.count > Self.capacity * 2 { entries.removeFirst(entries.count - Self.capacity * 2) }
    }

    func bitmap(for spec: LensChartSpec, size: LensChartBitmapSize) -> LensChartBitmap? {
        let k = Self.key(spec, size)
        lock.lock(); defer { lock.unlock() }
        return entries.last { $0.key == k }?.bitmap
    }

    func removeAll() {
        lock.lock(); entries.removeAll(); lock.unlock()
    }
}
