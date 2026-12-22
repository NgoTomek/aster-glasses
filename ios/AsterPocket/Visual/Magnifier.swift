// Patch M4 magnifier (docs/visuals-m4/SPEC.md §4.6; BUILD_PLAN P3 item 8). Owner: V.
// Behind `ExperienceSettings.flagMagnifier` (default OFF until it is settled whether zooming in means the
// pictures Aster shows or the world in front of the wearer). With no picture on the lens and the camera allowed, "zoom in"
// takes ONE glasses photo (ConversationController+Controls.swift calls `GlassesCamera.captureOnce`; the capture LED
// shows as normal, no stream), and this file turns it into a picture source: decoded at most 1920 px, lifted for the
// additive lens (PictureTone), with its saliency centre (PictureZoom). The view is then the shared zoom ladder:
// 2× (or full screen for a small photo), "zoom in" → 3×, "close" ends it. The photo stays in RAM only
// (`PictureLookup.clear()` at session end) and is never saved or uploaded.
// APP-ONLY (CapturedStill lives in Glasses/GlassesCamera.swift). Nothing here is hardware-verified.

import CoreGraphics
import Foundation

enum Magnifier {
    /// Decodes, lifts and installs the photo off the main actor; nil when it cannot be decoded.
    static func install(_ still: CapturedStill) async -> LensImageRef? {
        await Task.detached(priority: .userInitiated) { () -> LensImageRef? in
            let decoded: CGImage?
            if let jpeg = still.jpeg {
                decoded = PictureZoom.decode(jpeg, maxSide: LensImagePolicy.zoomSourceMaxSide)
            } else {
                decoded = still.image
            }
            guard let base = decoded else { return nil }
            let toned = PictureTone.lift(base) ?? base
            return PictureLookup.shared.installMagnifierPhoto(toned)
        }.value
    }
}
