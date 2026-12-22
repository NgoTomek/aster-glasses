// Look image encoding (FAST_SEARCH_AND_VISION_SPEC §10.1). Owner: IOS.
//
// ImageIO only (no UIKit image round trip): the glasses JPEG (or the decoded fallback frame) is
// downscaled to 768 px on the long side and re-encoded as JPEG with NO properties copied, so
// EXIF, GPS, maker notes and orientation tags are dropped; orientation is baked into the pixels
// (ImageIO's thumbnail transform). The size ladder (`LookImagePlan`, pure) walks
// 768/q0.7 -> 768/q0.5 -> 640/q0.5 -> too large, measured on the WHOLE event (JSON + base64),
// against 200 KB [HW T1]. Nothing is written to disk; the caller releases the buffers.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct EncodedLookImage: Sendable {
    let dataURL: String
    let width: Int
    let height: Int
    let quality: Double
    let jpegBytes: Int
}

enum LookImageEncoder {
    /// One rung: the source downscaled to `maxSide` (never upscaled), JPEG at `quality`.
    static func encode(jpeg: Data, step: LookEncodeStep) -> (data: Data, width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,   // bake orientation into the pixels
            kCGImageSourceThumbnailMaxPixelSize: step.maxSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return jpegData(image, quality: step.quality).map { ($0, image.width, image.height) }
    }

    /// One rung from a decoded frame.
    static func encode(image: CGImage, step: LookEncodeStep) -> (data: Data, width: Int, height: Int)? {
        let size = LookImagePlan.targetSize(width: image.width, height: image.height, maxSide: step.maxSide)
        let scaled: CGImage
        if size.width == image.width && size.height == image.height {
            scaled = image
        } else {
            guard let ctx = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
            guard let out = ctx.makeImage() else { return nil }
            scaled = out
        }
        return jpegData(scaled, quality: step.quality).map { ($0, scaled.width, scaled.height) }
    }

    /// JPEG with only the compression quality set: no metadata dictionary is passed, so nothing
    /// from the source (EXIF / GPS / maker notes) is written.
    private static func jpegData(_ image: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// Walks the ladder until the whole `conversation.item.create` event fits. `eventSize`
    /// returns the encoded event's byte count for a data URL (the caller builds the real event).
    static func encodeForEvent(jpeg: Data?, image: CGImage?, eventSize: (String) -> Int)
        -> Result<EncodedLookImage, CameraFailure> {
        var index = 0
        var step = LookImagePlan.ladder[0]
        while true {
            let rung: (data: Data, width: Int, height: Int)?
            if let jpeg { rung = encode(jpeg: jpeg, step: step) } else if let image { rung = encode(image: image, step: step) } else { rung = nil }
            guard let rung else { return .failure(.photoCaptureFailed) }
            let url = "data:image/jpeg;base64," + rung.data.base64EncodedString()
            let bytes = eventSize(url)
            switch LookImagePlan.decide(stepIndex: index, eventBytes: bytes) {
            case .send:
                return .success(EncodedLookImage(dataURL: url, width: rung.width, height: rung.height,
                                                 quality: step.quality, jpegBytes: rung.data.count))
            case .next(let next):
                index += 1
                step = next
            case .tooLarge:
                return .failure(.tooLarge)
            }
        }
    }
}
