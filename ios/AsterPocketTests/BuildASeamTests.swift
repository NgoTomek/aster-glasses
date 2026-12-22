// Build A seams (docs/BUILD_A_PLAN.md §3). Owner: coordinator. These pin the shared contracts the
// five packages build on; package tests live in their own files.

import XCTest

final class BuildASeamTests: XCTestCase {
    func testPersonalProfileAppliesOnceAndSticks() {
        var x = ExperienceSettings()
        XCTAssertTrue(x.personalUse)
        XCTAssertEqual(x.personalProfileApplied, 0)
        XCTAssertTrue(PersonalProfile.applyIfNeeded(&x))
        XCTAssertTrue(x.flagMemoryVault && x.flagMemoryV2 && x.flagMemoryPins)
        XCTAssertTrue(x.glassesCamera && x.flagGlassesCamera && x.cameraOverrideActive)
        XCTAssertEqual(x.location, .cityOnly)
        XCTAssertTrue(x.quickSearchPlace)
        XCTAssertEqual(x.untilPauseReminderMinutes, 0)
        XCTAssertFalse(x.suggestQuiet)
        XCTAssertTrue(x.flagLensImages)
        XCTAssertEqual(x.personalProfileApplied, PersonalProfile.version)
        // A later manual change sticks: the profile is not applied again.
        x.glassesCamera = false
        XCTAssertFalse(PersonalProfile.applyIfNeeded(&x))
        XCTAssertFalse(x.glassesCamera)
    }

    func testPersonalProfileSkippedWhenPersonalUseOff() {
        var x = ExperienceSettings()
        x.personalUse = false
        XCTAssertFalse(PersonalProfile.applyIfNeeded(&x))
        XCTAssertFalse(x.flagMemoryVault)
        XCTAssertFalse(x.cameraOverrideActive)
        XCTAssertFalse(x.personalQuietActive)
    }

    func testOldSettingsDecodeWithBuildADefaults() throws {
        // A settings blob from before Build A (no new keys): new keys take their defaults, existing
        // stored values are kept, and the profile has not run yet.
        let old = #"{"flagMemoryVault":false,"location":"off","untilPauseReminderMinutes":30}"#
        let x = try JSONDecoder().decode(ExperienceSettings.self, from: Data(old.utf8))
        XCTAssertFalse(x.flagMemoryVault)
        XCTAssertTrue(x.personalUse && x.personalQuiet && x.cameraPersonalOverride && x.deviceWeather)
        XCTAssertTrue(x.flagSteadyLens && x.flagSpeakingHold && x.flagWorkSlot && x.flagCardFallback)
        XCTAssertTrue(x.cardsUntilTopicChange && x.flagChoiceButtons && x.flagDefinitionImages && x.voiceMemos)
        XCTAssertNil(x.lensCalibration)
        XCTAssertEqual(x.personalProfileApplied, 0)
        let round = try JSONDecoder().decode(ExperienceSettings.self, from: JSONEncoder().encode(x))
        XCTAssertEqual(round, x)
    }

    func testShowCardDecodesChoicesAndPicture() {
        let args = ShowCardArgs.decode(#"{"kind":"choices","title":"Which train?","options":["8:10","8:40"]}"#)
        XCTAssertEqual(args?.kind, ShowCardKind.choices.rawValue)
        XCTAssertEqual(args?.options, ["8:10", "8:40"])
        let fact = ShowCardArgs.decode(#"{"kind":"fact","title":"Quokka","label":"Small wallaby","picture":"Quokka"}"#)
        XCTAssertEqual(fact?.picture, "Quokka")
    }

    func testNewLensVocabulary() {
        XCTAssertEqual(StateWord.recording.text, "Recording")
        XCTAssertEqual(LensAction.record.label, "Record")
        XCTAssertNil(LensAction.record.glyph)
        XCTAssertEqual(LensContent.choices(prompt: "Which?", options: ["A", "B"], page: 0).kindName, "choices")
        let rail = LensFrames.restingRail(for: .choices(prompt: "Which?", options: ["A", "B"], page: 0), hasSources: false)
        XCTAssertEqual(rail.primary, .choiceA)
        XCTAssertEqual(rail.secondary, .choiceB)
    }

    func testContextRendersDeviceLinesAfterNear() {
        let line = DeviceContextLines.weatherLine(
            WeatherReading(temperature: 14.4, celsius: true, condition: "light rain", outlook: "dry from 15:00",
                           fetchedAt: Date(timeIntervalSince1970: 1000)), now: Date(timeIntervalSince1970: 1600))
        XCTAssertEqual(line, "Weather: 14°C, light rain; dry from 15:00.")
        XCTAssertNil(DeviceContextLines.weatherLine(
            WeatherReading(temperature: 14, celsius: true, condition: "clear", outlook: nil,
                           fetchedAt: Date(timeIntervalSince1970: 0)), now: Date(timeIntervalSince1970: 7200)))
        let context = ConversationContext(
            now: Date(timeIntervalSince1970: 0), timeZone: TimeZone(identifier: "Europe/London")!, unitsLine: "Units: °C.",
            nearCity: "London", lensLine: "Lens: on.", micLine: nil, lensShows: nil, pending: nil, background: nil,
            modeLine: "m", deviceLines: [line!])
        let rendered = context.render().components(separatedBy: "\n")
        let near = rendered.firstIndex(of: "Near: London.")
        XCTAssertNotNil(near)
        XCTAssertEqual(rendered[near! + 1], line)
    }

    func testCardFallbackSeamRefusesWithoutInventing() {
        let input = CardFallback.Input(replyText: "It's £3.95.", responseHadShowCard: false, appCardSentForResponse: false,
                                       quick: nil, evidence: [], addressed: true, lensAcceptsCards: true)
        if case .card = CardFallback.decide(input) { XCTFail("seam must not build cards") }
        var withModel = input
        withModel.responseHadShowCard = true
        XCTAssertEqual(CardFallback.decide(withModel), .none(reason: "model_card"))
    }

    func testMemoLensStateOnlyWhileRecording() {
        XCTAssertNil(MemoPolicy.lensState(.idle, now: 10))
        XCTAssertEqual(MemoPolicy.lensState(.recording(since: 5), now: 10), MemoLensState(since: 5, nearLimit: false))
        XCTAssertEqual(MemoPolicy.lensState(.recording(since: 0), now: MemoLimits.maxSeconds - 30)?.nearLimit, true)
    }
}
