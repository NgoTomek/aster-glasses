// Patch M4 additive-lens tone (docs/visuals-m4/SPEC.md §4.3.2; BUILD_PLAN P3 item 5). Owner: V.
// Black is see-through on this display, so dark photos (night skylines, dark products) and dark corners of a zoom
// nearly vanish. Before JPEG encoding the picture's shadows are lifted and its contrast stretched (levels from the
// 2nd-98th luma percentile, gamma ~0.8). Candidates are judged on the SOURCE's mean luma (before the lift, which
// would hide how dark the photo is): below 0.25 they are ranked after brighter ones, below 0.15 refused (the next
// candidate is tried; with none the caption card goes up without a photo).
// Pure on CGImage (CoreGraphics only). Compiled into AsterPocketTests via project.yml (Step 0).
// [HW: check in the Mock Device additive preview and on the glasses; nothing here is hardware-verified.]

import CoreGraphics
import Foundation

enum PictureTone {
    /// Levels: the black point is this luma percentile, the white point `highPercentile`.
    static let lowPercentile = 0.02
    static let highPercentile = 0.98
    /// Output = stretched^gamma (< 1 lifts the shadows).
    static let gamma = 0.8
    /// A flat photo is never stretched more than this range (keeps noise from becoming contrast).
    static let minRange = 0.25
    /// Luma statistics come from a sample this many pixels on its longer side.
    static let sampleSide = 64

    struct Stats: Equatable, Sendable {
        /// Mean luma 0...1 (Rec. 709).
        var mean: Double
        var p2: Double
        var p10: Double
        var p98: Double
    }

    enum Verdict: String, Equatable, Sendable {
        case ok
        /// Mean luma under `VisualLimits.darkRankDownMeanLuma`: shown only after brighter candidates.
        case rankDown = "rank_down"
        /// Mean luma under `VisualLimits.darkRefuseMeanLuma`: never shown.
        case refuse
    }

    static func verdict(meanLuma: Double) -> Verdict {
        if meanLuma < VisualLimits.darkRefuseMeanLuma { return .refuse }
        if meanLuma < VisualLimits.darkRankDownMeanLuma { return .rankDown }
        return .ok
    }

    /// Refused candidates dropped, dark ones after the others; otherwise the original order (stable). A
    /// candidate with no luma (not measured) counts as ok.
    static func ranked<T>(_ items: [T], luma: (T) -> Double?) -> [T] {
        var ok: [T] = [], dark: [T] = []
        for item in items {
            switch luma(item).map(verdict(meanLuma:)) ?? .ok {
            case .ok: ok.append(item)
            case .rankDown: dark.append(item)
            case .refuse: continue
            }
        }
        return ok + dark
    }

    // MARK: Statistics

    /// Luma statistics of a small sample of `image` (alpha flattened onto black, as on the lens).
    static func stats(_ image: CGImage) -> Stats? {
        let longer = max(image.width, image.height)
        guard longer > 0 else { return nil }
        let scale = min(1, Double(sampleSide) / Double(longer))
        let w = max(1, Int((Double(image.width) * scale).rounded())), h = max(1, Int((Double(image.height) * scale).rounded()))
        guard let pixels = rgba(image, width: w, height: h) else { return nil }
        var histogram = [Int](repeating: 0, count: 256)
        var sum = 0.0
        let n = w * h
        for i in 0..<n {
            let l = luma(pixels[i * 4], pixels[i * 4 + 1], pixels[i * 4 + 2])
            sum += l
            histogram[min(255, max(0, Int((l * 255).rounded())))] += 1
        }
        func percentile(_ p: Double) -> Double {
            let target = max(1, Int((Double(n) * p).rounded(.up)))
            var seen = 0
            for (bucket, count) in histogram.enumerated() {
                seen += count
                if seen >= target { return Double(bucket) / 255 }
            }
            return 1
        }
        return Stats(mean: sum / Double(n), p2: percentile(lowPercentile), p10: percentile(0.10), p98: percentile(highPercentile))
    }

    static func meanLuma(_ image: CGImage) -> Double? { stats(image)?.mean }

    /// Rec. 709 luma of 8-bit sRGB values, 0...1.
    static func luma(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Double {
        (0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)) / 255
    }

    // MARK: Lift

    /// The 256-entry curve for these statistics: levels from p2...p98 (widened about its middle to at least
    /// `minRange`), then gamma. Lift only: no value comes out darker than it went in (black is see-through on the
    /// additive lens, so crushing the darkest tones to black would erase them, not add contrast).
    static func curve(_ s: Stats) -> [UInt8] {
        var low = min(max(0, s.p2), 1), high = max(min(1, s.p98), low)
        if high - low < minRange {
            let mid = (low + high) / 2
            low = max(0, mid - minRange / 2)
            high = min(1, low + minRange)
            low = high - minRange
        }
        return (0..<256).map { i in
            let v = Double(i) / 255
            let stretched = min(1, max(0, (v - low) / (high - low)))
            let out = max(v, pow(stretched, gamma))
            return UInt8(min(255, max(0, (out * 255).rounded())))
        }
    }

    /// The image with shadows lifted and contrast stretched (same size, opaque, alpha flattened onto black), or nil
    /// when it cannot be drawn. The same curve is applied to R, G and B (hue is kept closely enough for a photo).
    static func lift(_ image: CGImage) -> CGImage? {
        guard let s = stats(image) else { return nil }
        let w = image.width, h = image.height
        guard w > 0, h > 0, var pixels = rgba(image, width: w, height: h) else { return nil }
        let lut = curve(s)
        pixels.withUnsafeMutableBufferPointer { buf in
            var i = 0
            while i < buf.count {
                buf[i] = lut[Int(buf[i])]
                buf[i + 1] = lut[Int(buf[i + 1])]
                buf[i + 2] = lut[Int(buf[i + 2])]
                buf[i + 3] = 255
                i += 4
            }
        }
        return makeImage(pixels, width: w, height: h)
    }

    // MARK: Pixels

    /// RGBA8 pixels of `image` drawn at `width` × `height` on black (premultiplied alpha flattened).
    static func rgba(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let ok: Bool = pixels.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? pixels : nil
    }

    /// An opaque RGB image from RGBA8 pixels (the alpha byte is skipped).
    static func makeImage(_ pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        guard pixels.count == width * height * 4 else { return nil }
        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// A flat grey test/fixture image of `luma` (0...1) with a little texture (`spread`), for tests and previews.
    static func grey(width: Int, height: Int, luma: Double, spread: Double = 0.05) -> CGImage? {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let t = (Double((x * 7 + y * 13) % 17) / 16 - 0.5) * 2 * spread
                let v = UInt8(min(255, max(0, ((luma + t) * 255).rounded())))
                let i = (y * width + x) * 4
                pixels[i] = v; pixels[i + 1] = v; pixels[i + 2] = v
            }
        }
        return makeImage(pixels, width: width, height: height)
    }
}
