// Patch M4 picture zoom (docs/visuals-m4/SPEC.md §4.3, §4.3.3, §4.4, §4.5; BUILD_PLAN P3 items 1-3). Owner: V.
// The zoom ladder, the crop, the saliency centre (Vision `VNGenerateAttentionBasedSaliencyImageRequest`), pan and
// the full-screen / zoom bitmap render. Pure except Vision (Foundation, CoreGraphics, ImageIO, Vision; no UIKit,
// no DAT). Compiled into AsterPocketTests via project.yml (Step 0) so M4ZoomTests can reach it.
//
// Rules:
// - Ladder (SPEC §4.3): card → picture → full screen (552 × 438, no caption or source) → 2× → 3×. 2× needs a
//   source whose longer side is >= `VisualLimits.zoom2MinSourceSide` (1100 px), 3× >= `zoom3MinSourceSide`
//   (1600 px); below 1100 the ladder stops at full screen (SPEC §4.3.3).
// - Full screen and zoom only when Still; in Moving "bigger" / "zoom in" refuse with the note "When you stop"
//   (SPEC §4.4).
// - Crop: the visible part of the source at zoom z is the full-screen view's box divided by z, in source pixels,
//   clamped inside the image. Its centre is the saliency centre (or the image centre), moved by pan in half-box
//   steps and clamped so the crop stays inside the image.
// - Close: zoom / full → picture → leave (the previous card or the dashboard; the caller decides).
// Nothing here is hardware-verified: how a 552 × 438 bitmap looks and how long it takes to send are [HW].

import CoreGraphics
import Foundation
import ImageIO
import Vision

enum PictureZoom {
    /// A picture command on the phone (SPEC §4.5). next / prev are set navigation (`PictureSet`), not the ladder.
    enum Command: Equatable, Sendable {
        case zoomIn, zoomOut, bigger, close
        case pan(PanDirection)
    }

    enum PanDirection: String, Equatable, Sendable, CaseIterable {
        case left, right, up, down
    }

    /// What a command does to the view on the lens.
    enum Outcome: Equatable, Sendable {
        /// Show this view (one send of its pre-rendered bitmap).
        case view(PictureViewState)
        /// Leave the picture: back to the previous card or the dashboard.
        case leave
        /// Nothing changes. `note` is shown when the wearer should be told why ("When you stop" in Moving).
        case refused(reason: String, note: String?)
    }

    /// SPEC §4.4: full screen and zoom only when Still.
    static let movingNote = "When you stop"

    static let boxWidth = Double(VisualLimits.fullBoxWidth)
    static let boxHeight = Double(VisualLimits.fullBoxHeight)

    // MARK: Ladder

    /// The deepest level a source of this size allows (SPEC §4.3.3).
    static func maxLevel(sourceWidth: Int, sourceHeight: Int) -> PictureViewLevel {
        let side = max(sourceWidth, sourceHeight)
        if side >= VisualLimits.zoom3MinSourceSide { return .zoom3 }
        if side >= VisualLimits.zoom2MinSourceSide { return .zoom2 }
        return .full
    }

    /// The level one step deeper, or nil at the end of the ladder.
    static func deeper(_ level: PictureViewLevel) -> PictureViewLevel? {
        switch level {
        case .card, .picture: return .full
        case .full: return .zoom2
        case .zoom2: return .zoom3
        case .zoom3: return nil
        }
    }

    /// The level one step back towards the picture, or nil at the picture / card.
    static func shallower(_ level: PictureViewLevel) -> PictureViewLevel? {
        switch level {
        case .card, .picture: return nil
        case .full: return .picture
        case .zoom2: return .full
        case .zoom3: return .zoom2
        }
    }

    /// Applies `command` to the view on the lens. `saliency` (unit coordinates, top-left origin) is the crop centre
    /// used when entering 2× from a whole-picture level; nil = the image centre.
    /// Patch M4 review fix: `boxWidth` / `boxHeight` are the box the lens DRAWS the view in (552 × 388 under the stacked
    /// rail, less with a lens-position lift), so the crop, the centre clamp and the pan step match the rendered view.
    static func apply(_ command: Command, to state: PictureViewState, sourceWidth: Int, sourceHeight: Int,
                      moving: Bool, saliency: (x: Double, y: Double)? = nil,
                      boxWidth: Double = boxWidth, boxHeight: Double = boxHeight) -> Outcome {
        let limit = maxLevel(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        let box = (boxWidth, boxHeight)
        switch command {
        case .bigger:
            // "bigger" on the picture (or a card with a picture) is full screen; on a full / zoom view it zooms in.
            if state.level >= .full {
                return apply(.zoomIn, to: state, sourceWidth: sourceWidth, sourceHeight: sourceHeight, moving: moving,
                             saliency: saliency, boxWidth: boxWidth, boxHeight: boxHeight)
            }
            if moving { return .refused(reason: "moving", note: movingNote) }
            return .view(with(state, level: .full, centre: (0.5, 0.5), sourceWidth: sourceWidth, sourceHeight: sourceHeight, box: box))
        case .zoomIn:
            guard let next = deeper(state.level) else { return .refused(reason: "max_level", note: nil) }
            if moving { return .refused(reason: "moving", note: movingNote) }
            guard next <= limit else { return .refused(reason: "source_small", note: nil) }
            // Entering the first zoom level: the crop centre comes from saliency; deeper levels keep the centre.
            let centre: (Double, Double) = state.level < .zoom2 ? (saliency ?? (0.5, 0.5))
                                                                : (state.cropCentreX, state.cropCentreY)
            return .view(with(state, level: next, centre: centre, sourceWidth: sourceWidth, sourceHeight: sourceHeight, box: box))
        case .zoomOut:
            guard let back = shallower(state.level) else { return .refused(reason: "min_level", note: nil) }
            let centre = back >= .zoom2 ? (state.cropCentreX, state.cropCentreY) : (0.5, 0.5)
            return .view(with(state, level: back, centre: centre, sourceWidth: sourceWidth, sourceHeight: sourceHeight, box: box))
        case .close:
            if state.level >= .full {
                return .view(with(state, level: .picture, centre: (0.5, 0.5), sourceWidth: sourceWidth, sourceHeight: sourceHeight, box: box))
            }
            return .leave
        case .pan(let direction):
            guard state.level >= .zoom2 else { return .refused(reason: "not_zoomed", note: nil) }
            let moved = pan(state, direction, sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                            boxWidth: boxWidth, boxHeight: boxHeight)
            if abs(moved.cropCentreX - state.cropCentreX) < 1e-9, abs(moved.cropCentreY - state.cropCentreY) < 1e-9 {
                return .refused(reason: "edge", note: nil)
            }
            return .view(moved)
        }
    }

    private static func with(_ state: PictureViewState, level: PictureViewLevel, centre: (Double, Double),
                             sourceWidth: Int, sourceHeight: Int, box: (Double, Double)) -> PictureViewState {
        var s = state
        s.level = level
        let c = clampedCentre(x: centre.0, y: centre.1, sourceWidth: sourceWidth, sourceHeight: sourceHeight, zoom: level.zoomFactor,
                              boxWidth: box.0, boxHeight: box.1)
        s.cropCentreX = c.x
        s.cropCentreY = c.y
        return s
    }

    // MARK: Crop and pan

    /// The visible region of the source in source pixels (top-left origin) at `zoom`, and its unit centre.
    struct Crop: Equatable, Sendable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double
        var centreX: Double
        var centreY: Double
    }

    /// The crop size at `zoom`: the full-screen box seen at the full view's fit scale, divided by `zoom`, never
    /// larger than the image.
    static func cropSize(sourceWidth: Int, sourceHeight: Int, zoom: Double,
                         boxWidth: Double = boxWidth, boxHeight: Double = boxHeight) -> (width: Double, height: Double) {
        let w = Double(max(1, sourceWidth)), h = Double(max(1, sourceHeight))
        let fit = min(boxWidth / w, boxHeight / h)
        let z = max(1, zoom)
        return (min(w, boxWidth / (fit * z)), min(h, boxHeight / (fit * z)))
    }

    /// The centre clamped so the crop at `zoom` stays inside the image (unit coordinates).
    static func clampedCentre(x: Double, y: Double, sourceWidth: Int, sourceHeight: Int, zoom: Double,
                              boxWidth: Double = boxWidth, boxHeight: Double = boxHeight) -> (x: Double, y: Double) {
        let w = Double(max(1, sourceWidth)), h = Double(max(1, sourceHeight))
        let size = cropSize(sourceWidth: sourceWidth, sourceHeight: sourceHeight, zoom: zoom, boxWidth: boxWidth, boxHeight: boxHeight)
        let halfX = size.width / 2 / w, halfY = size.height / 2 / h
        func clamp(_ v: Double, _ half: Double) -> Double {
            let value = v.isFinite ? v : 0.5
            return half >= 0.5 ? 0.5 : min(max(value, half), 1 - half)
        }
        return (clamp(x, halfX), clamp(y, halfY))
    }

    static func crop(for state: PictureViewState, sourceWidth: Int, sourceHeight: Int,
                     boxWidth: Double = boxWidth, boxHeight: Double = boxHeight) -> Crop {
        let zoom = state.level.zoomFactor
        let size = cropSize(sourceWidth: sourceWidth, sourceHeight: sourceHeight, zoom: zoom, boxWidth: boxWidth, boxHeight: boxHeight)
        let c = clampedCentre(x: state.cropCentreX, y: state.cropCentreY, sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                              zoom: zoom, boxWidth: boxWidth, boxHeight: boxHeight)
        let w = Double(max(1, sourceWidth)), h = Double(max(1, sourceHeight))
        return Crop(x: c.x * w - size.width / 2, y: c.y * h - size.height / 2, width: size.width, height: size.height,
                    centreX: c.x, centreY: c.y)
    }

    /// Pan moves the crop by half a box (half the crop) in `direction`, clamped to the image (SPEC §4.3.3).
    static func pan(_ state: PictureViewState, _ direction: PanDirection, sourceWidth: Int, sourceHeight: Int,
                    boxWidth: Double = boxWidth, boxHeight: Double = boxHeight) -> PictureViewState {
        let size = cropSize(sourceWidth: sourceWidth, sourceHeight: sourceHeight, zoom: state.level.zoomFactor,
                            boxWidth: boxWidth, boxHeight: boxHeight)
        let dx = size.width / 2 / Double(max(1, sourceWidth))
        let dy = size.height / 2 / Double(max(1, sourceHeight))
        var x = state.cropCentreX, y = state.cropCentreY
        switch direction {
        case .left: x -= dx
        case .right: x += dx
        case .up: y -= dy
        case .down: y += dy
        }
        let c = clampedCentre(x: x, y: y, sourceWidth: sourceWidth, sourceHeight: sourceHeight, zoom: state.level.zoomFactor,
                              boxWidth: boxWidth, boxHeight: boxHeight)
        var s = state
        s.cropCentreX = c.x
        s.cropCentreY = c.y
        return s
    }

    // MARK: Saliency (Vision)

    /// The centre of the most salient region (unit coordinates, top-left origin), or nil when Vision finds
    /// nothing (the caller uses the image centre). Runs off the main actor; never throws.
    static func saliencyCentre(_ image: CGImage) -> (x: Double, y: Double)? {
        let request = VNGenerateAttentionBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        guard let observation = request.results?.first as? VNSaliencyImageObservation,
              let objects = observation.salientObjects, !objects.isEmpty else { return nil }
        let best = objects.max { a, b in
            (a.confidence * Float(a.boundingBox.width * a.boundingBox.height))
                < (b.confidence * Float(b.boundingBox.width * b.boundingBox.height))
        }
        guard let box = best?.boundingBox else { return nil }
        return saliencyCentre(normalisedBox: box)
    }

    /// Vision's normalised box (bottom-left origin) to a unit centre with a top-left origin.
    static func saliencyCentre(normalisedBox box: CGRect) -> (x: Double, y: Double)? {
        guard box.width > 0, box.height > 0, box.minX.isFinite, box.minY.isFinite else { return nil }
        let x = Double(box.midX), y = 1 - Double(box.midY)
        return (min(max(x, 0), 1), min(max(y, 0), 1))
    }

    // MARK: Render

    /// The bitmap for a full-screen or zoom view: the crop aspect-fitted (no stretch) on a black canvas of the
    /// full box (black is see-through on the additive lens). `detail` < 1 renders a smaller canvas (the measured
    /// size step-down, SPEC §4.3.1); the lens scales it to the box. nil when the image cannot be drawn.
    static func render(_ source: CGImage, state: PictureViewState, detail: Double = 1,
                       boxWidth: Double = boxWidth, boxHeight: Double = boxHeight) -> CGImage? {
        let scale = min(1, max(0.25, detail))
        let canvasW = Int((boxWidth * scale).rounded(.down)), canvasH = Int((boxHeight * scale).rounded(.down))
        guard canvasW > 0, canvasH > 0, source.width > 0, source.height > 0 else { return nil }
        let level = state.level < .full ? PictureViewLevel.full : state.level
        var s = state
        s.level = level
        // Patch M4 review fix: cropped for the same box it is drawn into (a 2× crop fills the 552-wide canvas).
        let c = crop(for: s, sourceWidth: source.width, sourceHeight: source.height, boxWidth: boxWidth, boxHeight: boxHeight)
        let rect = CGRect(x: c.x.rounded(.down), y: c.y.rounded(.down), width: max(1, c.width.rounded(.down)),
                          height: max(1, c.height.rounded(.down)))
        let part: CGImage
        if level == .full {
            part = source
        } else {
            guard let cropped = source.cropping(to: rect) else { return nil }
            part = cropped
        }
        // Aspect fit into the canvas; never more than 3× the crop's own pixels.
        let fit = min(Double(canvasW) / Double(part.width), Double(canvasH) / Double(part.height), 3 * max(1, level.zoomFactor))
        let drawW = (Double(part.width) * fit).rounded(.down), drawH = (Double(part.height) * fit).rounded(.down)
        guard drawW >= 1, drawH >= 1,
              let ctx = CGContext(data: nil, width: canvasW, height: canvasH, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))
        ctx.interpolationQuality = .high
        let x = ((Double(canvasW) - drawW) / 2).rounded(.down), y = ((Double(canvasH) - drawH) / 2).rounded(.down)
        ctx.draw(part, in: CGRect(x: x, y: y, width: drawW, height: drawH))
        return ctx.makeImage()
    }

    /// Decodes encoded image bytes (ImageIO) with the longer side at most `maxSide`; nil when undecodable.
    static func decode(_ data: Data, maxSide: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(src) > 0 else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceShouldCacheImmediately: true,
                                     kCGImageSourceThumbnailMaxPixelSize: max(1, maxSide)]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// A stable cache key for a rendered view (level, centre to 1/1000, detail, and, review fix, the box height it was
    /// rendered for, so a lens-position change never reuses a view rendered for another box).
    static func viewKey(base: String, state: PictureViewState, detail: Double, boxHeight: Double = boxHeight) -> String {
        func k(_ v: Double) -> Int { Int((v * 1000).rounded()) }
        return "view:\(base):\(state.level.rawValue):\(k(state.cropCentreX)):\(k(state.cropCentreY)):\(k(detail)):h\(Int(boxHeight))"
    }
}

// MARK: - Refusal notes (SPEC §4.4)

/// Patch M4 review fix: the lens note for a refused picture command, or nil (no note: the wearer asked for something
/// that is simply not there, e.g. "zoom in" at 3×). Only Moving refusals carry one: "When you stop".
enum PictureRefusalNote {
    static func text(reason: String) -> String? {
        reason == "moving" ? PictureZoom.movingNote : nil
    }

    /// The note a `PictureZoom.Outcome` carries, as shown on the lens.
    static func text(of outcome: PictureZoom.Outcome) -> String? {
        if case .refused(_, let note?) = outcome { return note }
        return nil
    }
}

// MARK: - Magnifier (SPEC §4.6, behind `flagMagnifier`)

/// The pure part of "zoom in" with no picture on the lens: one glasses photo, a 2× saliency-centred crop shown
/// full screen; "zoom in" again → 3×; "close" ends it. The app side (Visual/Magnifier.swift) takes the photo.
enum MagnifierPolicy {
    /// May "zoom in" start the magnifier? Only with the flag on, no picture on the lens, the camera allowed and
    /// switched on, no look or capture already running, and Still (SPEC §4.4: zoom views only when Still).
    static func mayStart(flag: Bool, pictureUp: Bool, cameraReady: Bool, captureBusy: Bool) -> Bool {
        flag && !pictureUp && cameraReady && !captureBusy
    }

    /// The first magnifier view: 2× (or full screen for a source under 1100 px), centred on `saliency`.
    static func firstView(sourceWidth: Int, sourceHeight: Int, saliency: (x: Double, y: Double)?) -> PictureViewState {
        let level: PictureViewLevel = PictureZoom.maxLevel(sourceWidth: sourceWidth, sourceHeight: sourceHeight) >= .zoom2 ? .zoom2 : .full
        let centre = saliency ?? (0.5, 0.5)
        let c = PictureZoom.clampedCentre(x: centre.x, y: centre.y, sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                          zoom: level.zoomFactor)
        return PictureViewState(level: level, index: 1, of: 1, cropCentreX: c.x, cropCentreY: c.y)
    }
}

// MARK: - "Bigger" on a text card (SPEC §4.5)

/// A text card made "bigger": what went up and the card it replaced (restored by "smaller" / "close").
struct BiggerCard: Equatable, Sendable {
    var shown: LensContent
    var previous: LensContent
    var origin: LensOrigin
}

enum PictureBigger {
    /// The hero of a text card ("bigger" shows it alone, heading style); nil for kinds without one hero (lists,
    /// tables, steps, problems, app cards).
    static func hero(of content: LensContent) -> String? {
        let hero: String
        switch content {
        case .answer(let h, _, _): hero = h
        case .figure(let value, _, _): hero = value
        case .fact(let value, _, _, _): hero = value
        case .points(let title, _): hero = title
        case .place(let place, _): hero = place.name
        default: return nil
        }
        let t = hero.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// The log name of a command (`picture_view.command`).
    static func name(_ command: PictureZoom.Command) -> String {
        switch command {
        case .zoomIn: return "zoom_in"
        case .zoomOut: return "zoom_out"
        case .bigger: return "bigger"
        case .close: return "close"
        case .pan(let d): return "pan_" + d.rawValue
        }
    }
}
