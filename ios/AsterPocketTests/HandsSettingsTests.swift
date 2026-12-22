// Wave 2 cloud bridge (docs/wave2/cloud-bridge-design.md §7; build plan step P7, founder default CB2): the machine's
// settings. The founder's switch ships off; the other six keep the design's defaults; an install's stored settings
// (written before wave 2) decode with every new key at its default.

import XCTest

final class HandsSettingsTests: XCTestCase {
    func testDefaultsAndTolerantDecoding() throws {
        let fresh = ExperienceSettings()
        assertHandsDefaults(fresh, "a new install")

        // A stored blob from before wave 2 has none of the keys: the stored values stay, the new keys take defaults.
        let old = #"{"flagTaskBoard":true,"quietMode":true,"personalProfileApplied":2,"historyRetention":"all"}"#
        let decoded = try JSONDecoder().decode(ExperienceSettings.self, from: Data(old.utf8))
        XCTAssertTrue(decoded.quietMode)
        XCTAssertEqual(decoded.historyRetention, .all)
        assertHandsDefaults(decoded, "an old blob")

        // Stored hands values win, and survive a round trip.
        let stored = #"{"flagHands":true,"handsSpeakResults":false,"flagHandsAutoLive":false,"handsPhoneNotices":false,"#
            + #""handsSendUndoSeconds":0,"flagHandsLensProgress":false,"flagHandsVoiceStop":false}"#
        let on = try JSONDecoder().decode(ExperienceSettings.self, from: Data(stored.utf8))
        XCTAssertTrue(on.flagHands)
        XCTAssertFalse(on.handsSpeakResults)
        XCTAssertFalse(on.flagHandsAutoLive)
        XCTAssertFalse(on.handsPhoneNotices)
        XCTAssertEqual(on.handsSendUndoSeconds, 0, "0 approves at once")
        XCTAssertFalse(on.flagHandsLensProgress)
        XCTAssertFalse(on.flagHandsVoiceStop)
        let round = try JSONDecoder().decode(ExperienceSettings.self, from: JSONEncoder().encode(on))
        XCTAssertEqual(round, on)

        // A value of the wrong type falls back to its default instead of failing the whole blob.
        let wrong = #"{"flagHands":"yes","handsSendUndoSeconds":"ten","handsSpeakResults":1,"quietMode":true}"#
        let tolerant = try JSONDecoder().decode(ExperienceSettings.self, from: Data(wrong.utf8))
        XCTAssertTrue(tolerant.quietMode)
        assertHandsDefaults(tolerant, "wrong types")
    }

    func testPersonalProfileLeavesTheMachineOff() {
        // CB2: the founder switches the machine on himself, during pairing. No profile version may do it for him.
        var x = ExperienceSettings()
        PersonalProfile.apply(to: &x)
        XCTAssertFalse(x.flagHands)
        var y = ExperienceSettings()
        y.personalProfileApplied = 0
        PersonalProfile.applyIfNeeded(&y)
        XCTAssertFalse(y.flagHands)
        var z = ExperienceSettings()
        LensLifecycleMigration.applyIfNeeded(&z)
        ConversationJournalMigration.applyIfNeeded(&z)
        XCTAssertFalse(z.flagHands)
    }

    private func assertHandsDefaults(_ x: ExperienceSettings, _ why: String, file: StaticString = #filePath,
                                     line: UInt = #line) {
        XCTAssertFalse(x.flagHands, "\(why): the machine switch ships off (CB2)", file: file, line: line)
        XCTAssertTrue(x.handsSpeakResults, "\(why): say results out loud", file: file, line: line)
        XCTAssertTrue(x.flagHandsAutoLive, "\(why): B10 live checks on the machine", file: file, line: line)
        XCTAssertTrue(x.handsPhoneNotices, "\(why): phone notices while the lens is away", file: file, line: line)
        XCTAssertEqual(x.handsSendUndoSeconds, 10, "\(why): the 10 s send undo window", file: file, line: line)
        XCTAssertTrue(x.flagHandsLensProgress, "\(why): the L1 banner", file: file, line: line)
        XCTAssertTrue(x.flagHandsVoiceStop, "\(why): the phone catches stop everything", file: file, line: line)
    }
}
