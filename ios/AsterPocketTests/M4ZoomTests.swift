// Patch M4 P3 (owner V): the picture zoom ladder, crop, pan, render and magnifier view (docs/visuals-m4/SPEC.md
// §4.3, §4.3.3, §4.4, §4.6; SPEC test 9). Pure: nothing here proves how the lens shows a 552 × 438 bitmap [HW].

import CoreGraphics
import XCTest

final class M4ZoomTests: XCTestCase {
    private func picture(_ index: Int = 1, of: Int = 3) -> PictureViewState {
        PictureViewState(level: .picture, index: index, of: of)
    }

    private func view(_ o: PictureZoom.Outcome, file: StaticString = #filePath, line: UInt = #line) -> PictureViewState? {
        guard case .view(let s) = o else { XCTFail("expected a view, got \(o)", file: file, line: line); return nil }
        return s
    }

    // MARK: SPEC test 9: the ladder

    func testLadderWithA1600pxSource() throws {
        let w = 1920, h = 1280
        let full = try XCTUnwrap(view(PictureZoom.apply(.bigger, to: picture(), sourceWidth: w, sourceHeight: h, moving: false)))
        XCTAssertEqual(full.level, .full)
        XCTAssertEqual(full.index, 1)
        XCTAssertEqual(full.of, 3)
        let z2 = try XCTUnwrap(view(PictureZoom.apply(.zoomIn, to: full, sourceWidth: w, sourceHeight: h, moving: false,
                                                      saliency: (0.7, 0.4))))
        XCTAssertEqual(z2.level, .zoom2)
        XCTAssertEqual(z2.cropCentreX, 0.7, accuracy: 1e-9, "entering 2× centres on the salient region")
        XCTAssertEqual(z2.cropCentreY, 0.4, accuracy: 1e-9)
        let z3 = try XCTUnwrap(view(PictureZoom.apply(.zoomIn, to: z2, sourceWidth: w, sourceHeight: h, moving: false)))
        XCTAssertEqual(z3.level, .zoom3)
        XCTAssertEqual(z3.cropCentreX, 0.7, accuracy: 1e-9, "3× keeps the 2× centre")
        XCTAssertEqual(PictureZoom.apply(.zoomIn, to: z3, sourceWidth: w, sourceHeight: h, moving: false),
                       .refused(reason: "max_level", note: nil))
        let back = try XCTUnwrap(view(PictureZoom.apply(.zoomOut, to: z3, sourceWidth: w, sourceHeight: h, moving: false)))
        XCTAssertEqual(back.level, .zoom2)
        let closed = try XCTUnwrap(view(PictureZoom.apply(.close, to: back, sourceWidth: w, sourceHeight: h, moving: false)))
        XCTAssertEqual(closed.level, .picture, "close: zoom → picture")
        XCTAssertEqual(PictureZoom.apply(.close, to: closed, sourceWidth: w, sourceHeight: h, moving: false), .leave,
                       "close on the picture → previous card or dashboard")
    }

    func testA1200pxSourceStopsAt2x() throws {
        let full = try XCTUnwrap(view(PictureZoom.apply(.bigger, to: picture(), sourceWidth: 1200, sourceHeight: 800, moving: false)))
        let z2 = try XCTUnwrap(view(PictureZoom.apply(.zoomIn, to: full, sourceWidth: 1200, sourceHeight: 800, moving: false)))
        XCTAssertEqual(z2.level, .zoom2)
        XCTAssertEqual(PictureZoom.apply(.zoomIn, to: z2, sourceWidth: 1200, sourceHeight: 800, moving: false),
                       .refused(reason: "source_small", note: nil))
    }

    func testUnder1100pxStopsAtFullScreen() throws {
        // M3's 480 px picture alone (no larger copy in hand).
        let full = try XCTUnwrap(view(PictureZoom.apply(.zoomIn, to: picture(), sourceWidth: 480, sourceHeight: 320, moving: false)))
        XCTAssertEqual(full.level, .full, "zoom in on the picture is full screen whatever the source")
        XCTAssertEqual(PictureZoom.apply(.zoomIn, to: full, sourceWidth: 480, sourceHeight: 320, moving: false),
                       .refused(reason: "source_small", note: nil))
        XCTAssertEqual(PictureZoom.maxLevel(sourceWidth: 1099, sourceHeight: 700), .full)
        XCTAssertEqual(PictureZoom.maxLevel(sourceWidth: 700, sourceHeight: 1100), .zoom2, "the longer side counts")
        XCTAssertEqual(PictureZoom.maxLevel(sourceWidth: 1600, sourceHeight: 900), .zoom3)
    }

    func testMovingRefusesWithANote() {
        let note = PictureZoom.Outcome.refused(reason: "moving", note: PictureZoom.movingNote)
        XCTAssertEqual(PictureZoom.apply(.bigger, to: picture(), sourceWidth: 1920, sourceHeight: 1280, moving: true), note)
        XCTAssertEqual(PictureZoom.apply(.zoomIn, to: picture(), sourceWidth: 1920, sourceHeight: 1280, moving: true), note)
        XCTAssertEqual(PictureZoom.movingNote, "When you stop")
        // Zooming out and closing are always allowed (they make the view smaller).
        let full = PictureViewState(level: .full, index: 1, of: 1)
        XCTAssertEqual(PictureZoom.apply(.zoomOut, to: full, sourceWidth: 1920, sourceHeight: 1280, moving: true),
                       .view(PictureViewState(level: .picture, index: 1, of: 1)))
    }

    func testZoomOutAtThePictureIsRefused() {
        XCTAssertEqual(PictureZoom.apply(.zoomOut, to: picture(), sourceWidth: 1920, sourceHeight: 1280, moving: false),
                       .refused(reason: "min_level", note: nil))
    }

    func testBiggerOnAFullViewZoomsIn() throws {
        let full = PictureViewState(level: .full, index: 2, of: 3)
        let z2 = try XCTUnwrap(view(PictureZoom.apply(.bigger, to: full, sourceWidth: 1920, sourceHeight: 1280, moving: false)))
        XCTAssertEqual(z2.level, .zoom2)
        XCTAssertEqual(z2.index, 2)
    }

    // MARK: Crop and pan

    func testCropIsTheFullBoxDividedByTheZoom() {
        // 1920 × 1280 in a 552 × 438 box: fit = min(552/1920, 438/1280) = 0.2875 → the full view shows the whole width.
        let full = PictureZoom.cropSize(sourceWidth: 1920, sourceHeight: 1280, zoom: 1)
        XCTAssertEqual(full.width, 1920, accuracy: 0.5)
        XCTAssertEqual(full.height, 1280, accuracy: 0.5)
        let two = PictureZoom.cropSize(sourceWidth: 1920, sourceHeight: 1280, zoom: 2)
        XCTAssertEqual(two.width, 960, accuracy: 0.5)
        XCTAssertEqual(two.height, 438 / 0.2875 / 2, accuracy: 0.5)
        let three = PictureZoom.cropSize(sourceWidth: 1920, sourceHeight: 1280, zoom: 3)
        XCTAssertEqual(three.width, 640, accuracy: 0.5)
    }

    func testPanClampsAtTheEdges() {
        let w = 1920, h = 1280
        var s = PictureViewState(level: .zoom2, index: 1, of: 1)
        let start = s
        s = PictureZoom.pan(s, .left, sourceWidth: w, sourceHeight: h)
        XCTAssertEqual(s.cropCentreX, 0.25, accuracy: 1e-9, "half a box to the left, at the edge already")
        // Further left changes nothing: the crop stays inside the image.
        XCTAssertEqual(PictureZoom.apply(.pan(.left), to: s, sourceWidth: w, sourceHeight: h, moving: false),
                       .refused(reason: "edge", note: nil))
        for _ in 0..<5 { s = PictureZoom.pan(s, .right, sourceWidth: w, sourceHeight: h) }
        XCTAssertEqual(s.cropCentreX, 0.75, accuracy: 1e-9)
        let crop = PictureZoom.crop(for: s, sourceWidth: w, sourceHeight: h)
        XCTAssertLessThanOrEqual(crop.x + crop.width, Double(w) + 1e-6)
        XCTAssertGreaterThanOrEqual(crop.x, -1e-6)
        for _ in 0..<5 { s = PictureZoom.pan(s, .up, sourceWidth: w, sourceHeight: h) }
        let top = PictureZoom.crop(for: s, sourceWidth: w, sourceHeight: h)
        XCTAssertEqual(top.y, 0, accuracy: 1e-6)
        XCTAssertNotEqual(start, s)
    }

    func testPanOnlyWhileZoomed() {
        let full = PictureViewState(level: .full, index: 1, of: 1)
        XCTAssertEqual(PictureZoom.apply(.pan(.left), to: full, sourceWidth: 1920, sourceHeight: 1280, moving: false),
                       .refused(reason: "not_zoomed", note: nil))
    }

    func testSaliencyNearTheEdgeIsClamped() throws {
        let full = PictureViewState(level: .full, index: 1, of: 1)
        let z2 = try XCTUnwrap(view(PictureZoom.apply(.zoomIn, to: full, sourceWidth: 1920, sourceHeight: 1280, moving: false,
                                                      saliency: (0.98, 0.02))))
        let crop = PictureZoom.crop(for: z2, sourceWidth: 1920, sourceHeight: 1280)
        XCTAssertLessThanOrEqual(crop.x + crop.width, 1920 + 1e-6)
        XCTAssertGreaterThanOrEqual(crop.y, -1e-6)
    }

    func testVisionBoxToTopLeftCentre() throws {
        let c = try XCTUnwrap(PictureZoom.saliencyCentre(normalisedBox: CGRect(x: 0.6, y: 0.1, width: 0.2, height: 0.2)))
        XCTAssertEqual(c.x, 0.7, accuracy: 1e-9)
        XCTAssertEqual(c.y, 0.8, accuracy: 1e-9, "Vision's origin is bottom-left")
        XCTAssertNil(PictureZoom.saliencyCentre(normalisedBox: .zero))
    }

    // MARK: Render (each step is one send of a ready bitmap)

    func testRenderFillsTheFullBox() throws {
        let source = try XCTUnwrap(PictureTone.grey(width: 1920, height: 1280, luma: 0.6))
        for level in [PictureViewLevel.full, .zoom2, .zoom3] {
            let image = try XCTUnwrap(PictureZoom.render(source, state: PictureViewState(level: level, index: 1, of: 1)))
            XCTAssertEqual(image.width, VisualLimits.fullBoxWidth, "\(level)")
            XCTAssertEqual(image.height, VisualLimits.fullBoxHeight, "\(level)")
        }
        let small = try XCTUnwrap(PictureZoom.render(source, state: PictureViewState(level: .full, index: 1, of: 1), detail: 0.6))
        XCTAssertEqual(small.width, Int(552 * 0.6))
    }

    func testViewKeysDifferPerLevelCentreAndDetail() {
        let a = PictureZoom.viewKey(base: "pic:1", state: PictureViewState(level: .zoom2, index: 1, of: 1), detail: 1)
        let b = PictureZoom.viewKey(base: "pic:1", state: PictureViewState(level: .zoom2, index: 1, of: 1, cropCentreX: 0.3), detail: 1)
        let c = PictureZoom.viewKey(base: "pic:1", state: PictureViewState(level: .zoom2, index: 1, of: 1), detail: 0.6)
        XCTAssertEqual(Set([a, b, c]).count, 3)
        XCTAssertTrue(a.hasPrefix("view:pic:1:"))
    }

    // MARK: Magnifier (SPEC §4.6, flag off by default)

    func testMagnifierNeedsTheFlagAndAnIdleCamera() {
        XCTAssertFalse(ExperienceSettings().flagMagnifier, "off until the founder answers SPEC §4.6")
        XCTAssertFalse(MagnifierPolicy.mayStart(flag: false, pictureUp: false, cameraReady: true, captureBusy: false))
        XCTAssertFalse(MagnifierPolicy.mayStart(flag: true, pictureUp: true, cameraReady: true, captureBusy: false))
        XCTAssertFalse(MagnifierPolicy.mayStart(flag: true, pictureUp: false, cameraReady: false, captureBusy: false))
        XCTAssertFalse(MagnifierPolicy.mayStart(flag: true, pictureUp: false, cameraReady: true, captureBusy: true))
        XCTAssertTrue(MagnifierPolicy.mayStart(flag: true, pictureUp: false, cameraReady: true, captureBusy: false))
    }

    func testMagnifierStartsAt2xOnTheSalientPoint() {
        let v = MagnifierPolicy.firstView(sourceWidth: 1920, sourceHeight: 1440, saliency: (0.5, 0.45))
        XCTAssertEqual(v.level, .zoom2)
        XCTAssertEqual(v.cropCentreY, 0.45, accuracy: 1e-9)
        XCTAssertEqual(MagnifierPolicy.firstView(sourceWidth: 1000, sourceHeight: 750, saliency: nil).level, .full)
    }

    // MARK: "bigger" on a text card

    func testBiggerTextCardHero() {
        XCTAssertEqual(PictureBigger.hero(of: .fact(value: "£4.05", label: "Pret flat white", provenance: nil, image: nil)), "£4.05")
        XCTAssertEqual(PictureBigger.hero(of: .answer(hero: "Brighton 3–0 Arsenal", lines: ["Groß 23'"], provenance: nil)),
                       "Brighton 3–0 Arsenal")
        XCTAssertNil(PictureBigger.hero(of: .list(topic: "Flights", page: nil, items: ["08:15 XY101"])))
        XCTAssertEqual(PictureBigger.name(.pan(.left)), "pan_left")
    }
}
