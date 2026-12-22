// Wave 2 capture C5 (docs/wave2/capture-design.md §6 with its Critique M18; the founder decisions CAP-1 and CAP-4): the
// new ExperienceSettings keys. A stored settings blob from before capture decodes them with their defaults and every
// older key as before: "Add from camera" OFF in this build (the plan and the design say on; capture stays off until the
// founder turns it on), "Ask before adding" only when unsure (CAP-1), alerts 1 hour before (CAP-4), the reader on Auto
// and the stream at High · 7 fps (M18). A set value survives a round trip under its persisted name; an unknown stored
// value falls back to the default. Nothing reads these keys yet (C8-C10). Synthetic values only. Nothing here is
// hardware-verified.

import XCTest

final class CaptureSettingsDecodeTests: XCTestCase {
    /// The persisted names of the five capture keys (renaming one would silently reset a stored value).
    static let captureKeys: Set<String> = ["captureCalendar", "captureAskFirst", "captureAlert", "captureReader", "captureStream"]

    private func assertCaptureDefaults(_ x: ExperienceSettings, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(x.captureCalendar, "Add from camera stays off until the founder turns it on", file: file, line: line)
        XCTAssertEqual(x.captureAskFirst, .whenUnsure, "CAP-1: a pinch only when something is unsure", file: file, line: line)
        XCTAssertEqual(x.captureAlert, .hourBefore, "CAP-4: 1 hour before", file: file, line: line)
        XCTAssertEqual(x.captureReader, .auto, file: file, line: line)
        XCTAssertEqual(x.captureStream, .high7, "M18: one sharper keyframe, less Bluetooth load", file: file, line: line)
    }

    private func jsonObject(_ x: ExperienceSettings) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(x)) as? [String: Any])
    }

    func testOldSettingsDecodeWithTheNewDefaults() throws {
        assertCaptureDefaults(ExperienceSettings())
        // 1. A short blob as an older build stored it.
        let short = try JSONDecoder().decode(ExperienceSettings.self,
                                             from: Data(#"{"historyRetention":"d30","personalUse":true,"glassesCamera":true}"#.utf8))
        assertCaptureDefaults(short)
        XCTAssertEqual(short.historyRetention, .d30)
        XCTAssertTrue(short.glassesCamera)

        // 2. A full blob: every pre-existing key present, many set away from their defaults (leave-now's and the machine's
        //    included), and no capture key at all.
        var old = ExperienceSettings()
        old.micWindow = .s60
        old.strictMode = true
        old.showCards = false
        old.quietMode = true
        old.historyRetention = .all
        old.undoWindow = .s30
        old.glassesCamera = true
        old.flagGlassesCamera = true
        old.flagMemoryImport = true
        old.flagCalendarVoice = false
        old.leaveNow = false
        old.leaveMode = .transit
        old.flagHands = true
        old.handsSendUndoSeconds = 0
        var blob = try jsonObject(old)
        for key in Self.captureKeys { blob.removeValue(forKey: key) }
        XCTAssertTrue(blob.keys.allSatisfy { !$0.hasPrefix("capture") }, "the blob carries no capture key")
        let x = try JSONDecoder().decode(ExperienceSettings.self, from: JSONSerialization.data(withJSONObject: blob))
        assertCaptureDefaults(x)
        // Every pre-existing key decodes as before: with the capture keys at their defaults the value is the same.
        XCTAssertEqual(x, old)

        // 3. The new keys are written under their names.
        let written = try jsonObject(ExperienceSettings())
        XCTAssertTrue(Self.captureKeys.isSubset(of: Set(written.keys)), "\(Self.captureKeys.subtracting(written.keys))")
        XCTAssertEqual(written["captureCalendar"] as? Bool, false)
        XCTAssertEqual(written["captureAskFirst"] as? String, "whenUnsure")
        XCTAssertEqual(written["captureAlert"] as? String, "hourBefore")
        XCTAssertEqual(written["captureReader"] as? String, "auto")
        XCTAssertEqual(written["captureStream"] as? String, "high7")

        // 4. The personal profile does not switch capture on (the founder does, in Settings).
        var personal = ExperienceSettings()
        personal.personalUse = true
        XCTAssertTrue(PersonalProfile.applyIfNeeded(&personal))
        assertCaptureDefaults(personal)
    }

    func testSetValuesSurviveARoundTrip() throws {
        var x = ExperienceSettings()
        x.captureCalendar = true
        x.captureAskFirst = .always
        x.captureAlert = .dayBefore
        x.captureReader = .importOnly
        x.captureStream = .medium15
        let back = try JSONDecoder().decode(ExperienceSettings.self, from: JSONEncoder().encode(x))
        XCTAssertEqual(back, x)
        XCTAssertTrue(back.captureCalendar)
        XCTAssertEqual(back.captureAskFirst, .always)
        XCTAssertEqual(back.captureAlert, .dayBefore)
        XCTAssertEqual(back.captureReader, .importOnly)
        XCTAssertEqual(back.captureStream, .medium15)
        // A value this build does not know (a later build's, or a damaged file) falls back to the default; the rest stays.
        var blob = try jsonObject(x)
        blob["captureAlert"] = "weekly"
        blob["captureStream"] = 42
        let tolerant = try JSONDecoder().decode(ExperienceSettings.self, from: JSONSerialization.data(withJSONObject: blob))
        XCTAssertEqual(tolerant.captureAlert, .hourBefore)
        XCTAssertEqual(tolerant.captureStream, .high7)
        XCTAssertTrue(tolerant.captureCalendar)
        XCTAssertEqual(tolerant.captureAskFirst, .always)
        XCTAssertEqual(tolerant.captureReader, .importOnly)
    }

    /// The Developer stream choices (M18, the P-C2 A/B): High at 7 fps by default, High and Medium at 15.
    func testCaptureStreamChoices() {
        XCTAssertEqual(CaptureStream.allCases, [.high7, .high15, .medium15])
        XCTAssertEqual(CaptureStream.allCases.map(\.title), ["High · 7 fps", "High · 15 fps", "Medium · 15 fps"])
        XCTAssertEqual(CaptureStream.allCases.map(\.resolution), ["high", "high", "medium"])
        XCTAssertEqual(CaptureStream.allCases.map(\.frameRate), [7, 15, 15])
        XCTAssertEqual(CaptureStream.allCases.map(\.rawValue), ["high7", "high15", "medium15"])
    }
}
