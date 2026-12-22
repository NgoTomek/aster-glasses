// Patch M5 on-phone reading of images (docs/memory-import-m5/SPEC.md rev 2 §2.3, §3.5 steps 3 and 5, §4.1). Owner P5.
// App-only (Vision, ImageIO, UIKit-free).
//
// - Fast hint: `VNRecognizeTextRequest` `.fast` on the first image or page (about 200 ms [M]).
// - Accurate OCR: `.accurate`, `en-GB`, `usesLanguageCorrection = true` (good for titles); digits normalised only
//   inside room and time tokens (`ImportOCRText`). Used for grounding and saved as the document's text (sealed).
//   It is NEVER sent to the server.
// - Imaging: decode with ImageIO thumbnailing (no full-size bitmap for large images), upload JPEG <= 2,048 px at q0.85
//   with no metadata (EXIF and GPS dropped), the 160 px thumbnail <= 3 KB (`ImportThumbBudget`).
// Nothing here logs text. Nothing here is hardware-verified; timings are [M].

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

enum ImportOCR {
    /// Recognised text, one line per observation, top to bottom.
    static func recognize(_ image: CGImage, accurate: Bool) async -> String {
        await Task.detached(priority: accurate ? .utility : .userInitiated) { () -> String in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = accurate ? .accurate : .fast
            request.usesLanguageCorrection = accurate
            if accurate { request.recognitionLanguages = ["en-GB"] }
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            do {
                try handler.perform([request])
            } catch {
                return ""
            }
            let observations = (request.results ?? []).sorted {
                // Vision's origin is bottom-left: higher y first, then left to right.
                abs($0.boundingBox.midY - $1.boundingBox.midY) > 0.01 ? $0.boundingBox.midY > $1.boundingBox.midY
                    : $0.boundingBox.minX < $1.boundingBox.minX
            }
            let lines = observations.compactMap { $0.topCandidates(1).first?.string }
            let text = lines.joined(separator: "\n")
            return accurate ? ImportOCRText.normaliseDigits(text) : text
        }.value
    }

    /// Accurate OCR over several images, joined, capped at `MemoryLimits.docTextChars`.
    static func recognizeAll(_ images: [CGImage]) async -> String {
        var out: [String] = []
        for image in images {
            out.append(await recognize(image, accurate: true))
            if out.joined(separator: "\n").count >= MemoryLimits.docTextChars { break }
        }
        return String(out.joined(separator: "\n").prefix(MemoryLimits.docTextChars))
    }
}

enum ImportImaging {
    /// Long side of the upload copy (SPEC §4.1).
    static let uploadMaxPixels = 2_048
    static let uploadQuality = 0.85
    /// Share Extension downscale threshold and the OCR working size.
    static let ocrMaxPixels = 4_096

    /// Decodes `data` with ImageIO, scaled so the long side is <= `maxPixels`, orientation applied.
    static func cgImage(_ data: Data, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// JPEG with no metadata at all (EXIF and GPS never copied).
    static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// The upload copy: <= 2,048 px, q0.85, metadata dropped.
    static func uploadJPEG(_ data: Data) -> Data? {
        guard let image = cgImage(data, maxPixels: uploadMaxPixels) else { return nil }
        return jpeg(image, quality: uploadQuality)
    }

    static func uploadJPEG(_ image: CGImage) -> Data? {
        let longSide = max(image.width, image.height)
        if longSide <= uploadMaxPixels { return jpeg(image, quality: uploadQuality) }
        guard let data = jpeg(image, quality: 0.95), let scaled = cgImage(data, maxPixels: uploadMaxPixels) else { return nil }
        return jpeg(scaled, quality: uploadQuality)
    }

    /// The local thumbnail: 160 px long side, q0.5 then lower until it fits 3 KB; nil = dropped.
    static func thumbnail(_ data: Data) -> Data? {
        guard let image = cgImage(data, maxPixels: DocThumb.longSidePixels) else { return nil }
        return ImportThumbBudget.fit { jpeg(image, quality: $0) }
    }

    static func thumbnail(_ image: CGImage) -> Data? {
        guard let data = jpeg(image, quality: 0.8) else { return nil }
        return thumbnail(data)
    }
}
