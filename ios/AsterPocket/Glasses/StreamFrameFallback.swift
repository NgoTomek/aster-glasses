// The video-frame fallback of a look is not part of this repository: these are empty stand-ins with the names
// GlassesCamera calls. No frame is kept, so a look waits for the JPEG still until its own deadline.

import CoreGraphics
import CoreMedia

final class HEVCFrameBuffer: Sendable {
    let keyframeCount = 0
    let framesSeen = 0
    func append(_ sample: CMSampleBuffer) {}
    func snapshot() -> [CMSampleBuffer] { [] }
    func clear() {}
}

enum HEVCFrameDecoder {
    /// Always "not available".
    static func decodeLatest(_ samples: [CMSampleBuffer]) -> CGImage? { nil }
}
