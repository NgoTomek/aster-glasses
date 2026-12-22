// Wave 2 capture C7 (docs/wave2/capture-design.md §1.3 and §5.3; the build plan's C7 tests_first): the Reminders permission
// text and the calendar strings. iOS ends the app when it asks for Reminders access without
// NSRemindersFullAccessUsageDescription, so the key lands before any requestFullAccessToReminders code (C7's
// CaptureCalendarWriter, which nothing calls yet). Reads ios/AsterPocket/Info.plist next to this file (the M5EntitlementsTests
// pattern, hostless); the no-share build uses the same file. The location strings and UIBackgroundModes are leave-now's
// (LeaveSettingsTests pins them). Nothing here is hardware-verified.

import XCTest

final class CaptureInfoPlistTests: XCTestCase {
    private static var iosRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func plist() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.iosRoot.appendingPathComponent("AsterPocket/Info.plist"))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    private func text(_ relative: String) throws -> String {
        try String(contentsOf: Self.iosRoot.appendingPathComponent(relative), encoding: .utf8)
    }

    /// Today's two calendar sentences, kept word for word (Lens v2's strip and the cal track's voice answers).
    private static let todayLens = "Aster shows your next events on the glasses lens"
    private static let todayVoice = "During a voice conversation, event titles, times and places are also sent to the voice model "
        + "(OpenAI) so Aster can answer questions about your day."
    /// What C7 adds (design §5.3).
    private static let adds = "and adds events you ask it to add from what you're looking at"

    func testRemindersKeyAndCalendarStrings() throws {
        let info = try plist()
        // The design's words (§5.3): what Aster does with Reminders, and that it starts from what he is looking at.
        XCTAssertEqual(info["NSRemindersFullAccessUsageDescription"] as? String,
                       "Aster adds the reminders you ask for from what you're looking at with your glasses.")
        let full = try XCTUnwrap(info["NSCalendarsFullAccessUsageDescription"] as? String)
        let legacy = try XCTUnwrap(info["NSCalendarsUsageDescription"] as? String)
        XCTAssertEqual(full, legacy, "both calendar strings say the same")
        XCTAssertEqual(full, Self.todayLens + " " + Self.adds + ". " + Self.todayVoice)
        for words in [Self.todayLens, Self.todayVoice, Self.adds] {
            XCTAssertTrue(full.contains(words), words)
        }
        // The founder's build is the no-share project: it reads this same Info.plist, so the one key covers it.
        for spec in ["project.yml", "noshare/project-noshare.yml"] {
            XCTAssertTrue(try text(spec).contains("INFOPLIST_FILE: AsterPocket/Info.plist"), spec)
        }
    }
}
