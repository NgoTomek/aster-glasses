// Patch M4 review fixes (docs/visuals-m4/SPEC.md §3.1 rules 3 and 5, §4.3-§4.5, §5; AGENTS "Visuals, not captions").
// Pure: the hostless target reaches the logic each fix changed. The ConversationController / LensController wiring
// (app-only code) is covered by the build, not by these tests. Nothing here is hardware-verified.

import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest

final class M4ReviewFixTests: XCTestCase {
    private var savedTable = LensWidthTable.conservative
    private let wall0: Double = 1_790_949_720

    override func setUp() {
        super.setUp()
        savedTable = LensWidthTable.current
        LensWidthTable.current = .conservative
    }

    override func tearDown() {
        LensWidthTable.current = savedTable
        super.tearDown()
    }

    // MARK: 1. Weather intent: ambient phrasing only (SPEC §3.1 rule 3: never an unrelated card)

    func testGeneralKnowledgeTemperatureQuestionsAreNotWeather() {
        for q in ["How hot is the sun", "What temperature should I cook chicken to",
                  "What's the boiling temperature of water", "How cold is liquid nitrogen",
                  "Is it cold enough to freeze the pond", "What's the weather like on Mars",
                  "Is the forecast of the election out", "How warm should a baby's bath be"] {
            XCTAssertNil(PhoneIntentCards.intent(q, city: "London"), q)
        }
    }

    func testAmbientWeatherQuestionsStillMatch() {
        XCTAssertEqual(PhoneIntentCards.intent("What's the weather like?"), .weather(later: false))
        XCTAssertEqual(PhoneIntentCards.intent("How hot is it?"), .weather(later: false))
        XCTAssertEqual(PhoneIntentCards.intent("How cold is it outside right now"), .weather(later: false))
        XCTAssertEqual(PhoneIntentCards.intent("Is it warm today?"), .weather(later: false))
        XCTAssertEqual(PhoneIntentCards.intent("What's the temperature outside?"), .weather(later: false))
        XCTAssertEqual(PhoneIntentCards.intent("Is it going to rain later?"), .weather(later: true))
        XCTAssertEqual(PhoneIntentCards.intent("Do I need an umbrella?"), .weather(later: false))
        XCTAssertEqual(PhoneIntentCards.intent("what's the weather for today"), .weather(later: false))
        XCTAssertEqual(PhoneIntentCards.intent("Is it cold in London", city: "London"), .weather(later: false))
        XCTAssertNil(PhoneIntentCards.intent("Is it cold in Oslo", city: "London"))
        XCTAssertNil(PhoneIntentCards.intent("What's the weather tomorrow?"))
        XCTAssertEqual(PhoneIntentCards.intent("Will it rain on my way home?"), .weather(later: false))
    }

    // MARK: 2. The phone's weather / time card is the one send (SPEC §3.1 rule 5)

    func testModelCardForThePhoneIntentIsKeptOff() {
        XCTAssertEqual(PhoneIntentCards.modelCardKindsKept, ["fact", "answer", "figure"])
        var kept = LensToolResult.notSent(.duplicate)
        kept.note = PhoneIntentCards.keptNote
        guard case .object(let json) = kept.json else { return XCTFail("object") }
        XCTAssertEqual(json["lens"], "not_sent")
        XCTAssertEqual(json["reason"], "duplicate")
        XCTAssertEqual(json["note"]?.stringValue, PhoneIntentCards.keptNote)
        // A plain refusal is unchanged (no note key).
        guard case .object(let plain) = LensToolResult.notSent(.duplicate).json else { return XCTFail("object") }
        XCTAssertNil(plain["note"])
        // The measured send time never reaches the wire.
        var sent = LensToolResult(sent: true, cardId: "c_1", reason: nil)
        sent.sendSeconds = 1.2
        guard case .object(let wire) = sent.json else { return XCTFail("object") }
        XCTAssertNil(wire["send_seconds"])
        XCTAssertEqual(Set(wire.keys), ["lens", "card_id", "trimmed", "corrected_hero"])
    }

    // MARK: 3. "Result ready" without a label (no dangling separator)

    func testResultReadyWithoutALabel() {
        XCTAssertEqual(LensFrames.resultReadyNote(topic: "").text, "Result ready")
        XCTAssertEqual(LensFrames.resultReadyNote(topic: "   ").text, "Result ready")
        XCTAssertEqual(LensFrames.resultReadyNote(topic: "Pret prices").text, "Result ready · Pret prices")
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = .paused(.userPinch)
        s.voice.resultReadyTopic = ""
        let frame = LensFrameDeriver.frame(for: s)
        XCTAssertEqual(frame?.note?.text, "Result ready")
        XCTAssertFalse(frame?.note?.text.hasSuffix("· ") ?? true)
    }

    // MARK: 4. "Continuing" never draws the wearer's words

    func testContinuingChipHasNoTopic() {
        let words = "what's the cheapest way to get to Leeds tomorrow"
        XCTAssertEqual(LensFrames.resumedChip(topic: words).text, "Continuing")
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = .listening
        s.voice.resumedTopic = words
        let frame = LensFrameDeriver.frame(for: s)
        XCTAssertFalse((frame?.note?.text ?? "").lowercased().contains("leeds"))
    }

    // MARK: 5. Staleness, the topic-change half (SPEC §3.1 rule 3, acceptance test 7)

    func testTurnSubjectComesFromToolsNeverTheWearersWords() {
        let points = LensTurnSubject.of(calls: [("show_card", #"{"kind":"points","title":"Sourdough"}"#)], phoneCardUp: false)
        XCTAssertEqual(points.subject, "Sourdough")
        XCTAssertTrue(points.hadVisual)
        let quick = LensTurnSubject.of(calls: [("quick_search", #"{"query":"pret flat white price","label":"Pret prices"}"#)],
                                       phoneCardUp: false)
        XCTAssertEqual(quick.subject, "Pret prices")
        XCTAssertFalse(quick.hadVisual)
        let unlabelled = LensTurnSubject.of(calls: [("quick_search", #"{"query":"pret flat white price"}"#)], phoneCardUp: false)
        XCTAssertNil(unlabelled.subject, "the query is never a subject")
        XCTAssertTrue(LensTurnSubject.of(calls: [], phoneCardUp: true).hadVisual)
        XCTAssertTrue(LensTurnSubject.of(calls: [("show_image", #"{"query":"the shard"}"#)], phoneCardUp: false).hadVisual)
    }

    func testAnOffTopicTurnRetiresAPinnedCard() {
        let steps = LensContent.checklist(current: "Mix sourdough starter", next: "Rest 30 min", done: 0, total: 2)
        var clock = LensStalenessClock()
        clock.install(cardId: "c_1", at: 0, content: steps, pinned: true, subject: "Sourdough")
        XCTAssertNil(clock.expiresAt, "a checklist is exempt from the 60 s expiry")
        // Same subject, no visual: the wearer is working through the steps.
        XCTAssertEqual(clock.turnEnded(cardId: "c_1", now: 120, subject: "sourdough", hadVisual: false), .keep)
        // No structured subject (a chat turn without a tool): kept.
        XCTAssertEqual(clock.turnEnded(cardId: "c_1", now: 130, subject: nil, hadVisual: false), .keep)
        // A tool turn on another subject without its own visual: the dashboard, once.
        XCTAssertEqual(clock.turnEnded(cardId: "c_1", now: 140, subject: "Pret prices", hadVisual: false), .dashboard)
        XCTAssertEqual(clock.turnEnded(cardId: "c_1", now: 150, subject: "Pret prices", hadVisual: false), .keep)
    }

    func testAnOldCardGivesWayOnTheNextNoVisualTurn() {
        var clock = LensStalenessClock()
        let fact = LensContent.fact(value: "£4.05", label: "Pret flat white", provenance: nil, image: nil)
        clock.install(cardId: "c_2", at: 0, content: fact, pinned: false, subject: "Pret flat white")
        XCTAssertEqual(clock.turnEnded(cardId: "c_2", now: 30, subject: nil, hadVisual: false), .keep)
        XCTAssertEqual(clock.turnEnded(cardId: "c_2", now: 61, subject: nil, hadVisual: false), .dashboard)
    }

    // MARK: 6. The "Last answer" resting hero is repainted when it turns stale

    func testLastAnswerExpiryIsSixtySecondsAfterTheAnswer() {
        let listening = LensFrames.state(LensFrames.listeningRail, cls: .micTruth)
        var c = LensV2Context()
        c.mode = .still
        c.now = 1000
        c.wallOffset = wall0 - 1000
        c.timeZone = TimeZone(identifier: "UTC")!
        c.uses24HourClock = true
        let at = Date(timeIntervalSince1970: wall0 - 30)
        c.recent = [LV2Recent(text: "£4.05 Pret flat white", at: at)]
        let fresh = try? XCTUnwrap(LensV2Composer.compose(listening, c))
        XCTAssertEqual(fresh.flatMap { LensV2Composer.lastAnswerExpiry($0, c) }, at.addingTimeInterval(60))
        // Stale: the invitation is the hero; nothing to schedule.
        c.recent = [LV2Recent(text: "£4.05 Pret flat white", at: Date(timeIntervalSince1970: wall0 - 61))]
        let stale = LensV2Composer.compose(listening, c)
        XCTAssertNil(stale.flatMap { LensV2Composer.lastAnswerExpiry($0, c) })
        // The dashboard hero (weather) is not a last answer either.
        c.recent = [LV2Recent(text: "£4.05 Pret flat white", at: at)]
        c.weather = LV2Weather(temperature: "13°", condition: "cloudy", outlook: nil)
        let dash = LensV2Composer.compose(listening, c)
        XCTAssertNil(dash.flatMap { LensV2Composer.lastAnswerExpiry($0, c) })
    }

    // MARK: 8-9. Picture set position and the double-next race (SPEC §4.5, test 12)

    func testModelNextUsesThePictureOnTheLens() {
        let item: (Int) -> PictureItem = { i in
            PictureItem(image: LensImageRef(key: "pic:\(i)", sourceURL: "https://upload.wikimedia.org/\(i).jpg", width: 480,
                                            height: 320), caption: "P\(i)", source: "Wikipedia", meanLuma: nil)
        }
        let set = PictureSet(items: [item(1), item(2), item(3)])
        // Picture 2 is on the lens as a zoom view (set.position is still 0): next is picture 3, again is picture 2.
        XCTAssertEqual(set.step(.next, lensPosition: 1), .show(start: 2))
        XCTAssertEqual(set.step(.again, lensPosition: 1), .show(start: 1))
    }

    func testAModelNextDuringThePhonesSendIsDropped() {
        var dedup = PictureCommandDedup()
        // The phone claims the turn before its awaited lens send (the review fix's order) ...
        dedup.notePhoneCommand(turn: "item_7", index: 2, of: 3)
        // ... so a model `show_image next` that runs during the suspension is dropped.
        XCTAssertEqual(dedup.decide(.next, turn: "item_7"), .drop(note: "picture 2 of 3 shown"))
        XCTAssertEqual(dedup.decide(.show, turn: "item_7"), .run)
        XCTAssertEqual(dedup.decide(.next, turn: "item_8"), .run)
    }

    // MARK: 10. Zoom crops are sized for the box they are drawn in

    func testATwoTimesCropOfALandscapeSourceFillsTheCanvasWidth() throws {
        let source = try XCTUnwrap(Self.image(width: 1920, height: 1280))
        let box = 388.0
        var state = PictureViewState(level: .zoom2, index: 1, of: 1)
        state.cropCentreX = 0.5
        state.cropCentreY = 0.5
        let crop = PictureZoom.crop(for: state, sourceWidth: 1920, sourceHeight: 1280, boxWidth: 552, boxHeight: box)
        // The full view fits 1920 x 1280 in 552 x 388 at 0.2875 (width-bound); 2x shows half of that width.
        XCTAssertEqual(crop.width / crop.height, 552 / box, accuracy: 0.01)
        XCTAssertEqual(crop.width, 960, accuracy: 1)
        let rendered = try XCTUnwrap(PictureZoom.render(source, state: state, boxHeight: box))
        XCTAssertEqual(rendered.height, Int(box))
        XCTAssertEqual(rendered.width, 552)
        // No black side bars: the left and right edge columns carry the picture (grey), not black.
        XCTAssertGreaterThan(Self.luma(rendered, x: 1, y: rendered.height / 2), 0.2)
        XCTAssertGreaterThan(Self.luma(rendered, x: rendered.width - 2, y: rendered.height / 2), 0.2)
        // The pan step and the clamp use the same box.
        let panned = PictureZoom.pan(state, .left, sourceWidth: 1920, sourceHeight: 1280, boxWidth: 552, boxHeight: box)
        XCTAssertEqual(panned.cropCentreX, 0.5 - crop.width / 2 / 1920, accuracy: 0.001)
        // The view key names the box it was rendered for.
        XCTAssertNotEqual(PictureZoom.viewKey(base: "pic:1", state: state, detail: 1, boxHeight: 388),
                          PictureZoom.viewKey(base: "pic:1", state: state, detail: 1, boxHeight: 340))
    }

    // MARK: 11. "When you stop" in Moving

    func testMovingBiggerCarriesTheNote() {
        let picture = PictureViewState(level: .picture, index: 1, of: 1)
        let outcome = PictureZoom.apply(.bigger, to: picture, sourceWidth: 1920, sourceHeight: 1280, moving: true)
        XCTAssertEqual(PictureRefusalNote.text(of: outcome), "When you stop")
        XCTAssertEqual(PictureRefusalNote.text(reason: "moving"), "When you stop")
        XCTAssertNil(PictureRefusalNote.text(reason: "max_level"))
        XCTAssertLessThanOrEqual(LensText.visibleLength(PictureZoom.movingNote), LensBudget.meta)
    }

    // MARK: 12. The entity picture on a fact card is card-sized

    func testCardPictureIsAtMostTheHalfPanel() throws {
        let big = try XCTUnwrap(Self.jpeg(width: 480, height: 320))
        let small = try LensImageFetcher.downscale(big, maxSide: VisualLimits.cardPanelSide,
                                                    maxBytes: LensImagePolicy.cardPictureMaxJPEGBytes)
        XCTAssertLessThanOrEqual(max(small.width, small.height), 264)
        XCTAssertLessThanOrEqual(small.jpeg.count, LensImagePolicy.cardPictureMaxJPEGBytes)
    }

    // MARK: 13. View bitmaps at the composer's lifted height

    func testLiftedBoxIsSmaller() {
        let plain = LensV2Composer.pictureViewBoxHeight(mode: .still, level: .full)
        let lifted = LensV2Composer.pictureViewBoxHeight(mode: .still, level: .full, lift: 48)
        XCTAssertEqual(plain, 388)
        XCTAssertEqual(lifted, plain - 48)
    }

    // MARK: Helpers

    private static func image(width: Int, height: Int) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.setFillColor(red: 0.6, green: 0.6, blue: 0.6, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    private static func jpeg(width: Int, height: Int) -> Data? {
        guard let image = image(width: width, height: height) else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private static func luma(_ image: CGImage, x: Int, y: Int) -> Double {
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return 0 }
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])) / (3 * 255)
    }
}
