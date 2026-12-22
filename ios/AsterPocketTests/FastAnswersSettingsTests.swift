// Wave 2 fast answers FA1-7 (docs/wave2/fast-answers-design.md §3.4, §5.10 and §7; critique D6; plan step FA1-7): the
// Fast answers switch (off by default, tolerant decode), its line in the Listening footer (no on-device claim before
// FA2-3), the Developer status line's words, and which quick answers show the server's fast lane. Pure logic only
// (hostless); synthetic values. Two source pins (the source read as text, as in RecentContextWiringTests) keep the
// switch and its Developer row in place. Nothing here proves how a screen looks or what the phone or the glasses do.

import XCTest

final class FastAnswersSettingsTests: XCTestCase {
    /// The plan's sentence for the Listening footer (FA1-7), word for word.
    private static let planSentence = "When your question sounds like a lookup, it goes to Aster's server as a web search "
        + "a moment before Aster asks for it, the same way Aster's own searches do. If Aster asks something else, that "
        + "search is dropped."

    // MARK: The switch

    /// Off by default: the plan's ON waits for R-I on his journal ("otherwise OFF, and he is told"), and R-I has not
    /// run. A settings blob stored before Wave 2 has no key and decodes with it off, and no profile or one-time move
    /// turns it on.
    func testOldSettingsDecodeWithFastAnswersOff() throws {
        XCTAssertFalse(ExperienceSettings().fastAnswers)
        let stored = Data(#"{"historyRetention":"d7","personalUse":true,"strictMode":true}"#.utf8)
        let old = try JSONDecoder().decode(ExperienceSettings.self, from: stored)
        XCTAssertFalse(old.fastAnswers)
        XCTAssertTrue(old.strictMode, "the stored values around it stay")
        var x = old
        _ = PersonalProfile.applyIfNeeded(&x)
        _ = LensLifecycleMigration.applyIfNeeded(&x)
        _ = ConversationJournalMigration.applyIfNeeded(&x)
        XCTAssertFalse(x.fastAnswers, "no profile or one-time move switches it on")
    }

    /// His choice sticks: on survives a save and a load (the tolerant v(...) line), and a stored value of the wrong
    /// type falls back to off without failing the whole decode.
    func testFastAnswersOnSurvivesARoundTrip() throws {
        var on = ExperienceSettings()
        on.fastAnswers = true
        let back = try JSONDecoder().decode(ExperienceSettings.self, from: JSONEncoder().encode(on))
        XCTAssertTrue(back.fastAnswers)
        XCTAssertEqual(back, on)
        let odd = try JSONDecoder().decode(ExperienceSettings.self,
                                           from: Data(#"{"fastAnswers":"yes","strictMode":true}"#.utf8))
        XCTAssertFalse(odd.fastAnswers)
        XCTAssertTrue(odd.strictMode)
    }

    // MARK: The Listening footer

    /// The footer's line names the switch and says what leaves the phone, in the plan's words. It claims nothing about
    /// recognition on this iPhone: that sentence comes with FA2-3's listener and its speech-model row.
    func testFastAnswersFooterMakesNoOnDeviceClaim() {
        let footer = FastAnswersSettingsCopy.footer
        XCTAssertEqual(footer, "Fast answers: " + Self.planSentence)
        XCTAssertEqual(FastAnswersSettingsCopy.toggleTitle, "Fast answers")
        let lower = footer.lowercased()
        for claim in ["iphone", "this phone", "on-device", "on device", "recognis", "recogniz", "audio", "locally",
                      "offline", "never leaves", "stays on"] {
            XCTAssertFalse(lower.contains(claim), "the footer claims \u{201C}\(claim)\u{201D} before FA2-3")
        }
        HomePresentationTests.assertClean(footer)
    }

    /// The line follows "Waiting for you", as the switch does, whatever the other rows say; the rest of the footer is
    /// unchanged.
    func testListeningFooterCarriesTheLineAfterWaitingForYou() {
        let location = "Location sends your city name only."
        XCTAssertEqual(SettingsCopy.listeningFooter(turnDetection: .semanticAuto, conversationLive: false),
                       [SettingsCopy.micStaysOpen, SettingsCopy.waitingForYou(.semanticAuto), FastAnswersSettingsCopy.footer,
                        SettingsCopy.preferredMic, location].joined(separator: " "))
        XCTAssertEqual(SettingsCopy.listeningFooter(turnDetection: nil, conversationLive: true),
                       [SettingsCopy.micStaysOpen, FastAnswersSettingsCopy.footer, SettingsCopy.preferredMicLive,
                        location].joined(separator: " "))
    }

    // MARK: Developer › Fast answers

    /// The status line's words (design §3.4, its FA1-7 part): spec admission yes or no, and when the fast lane was last
    /// seen, on his clock (24 h), "not seen" until then. A stamp from an earlier day carries its date.
    func testDeveloperStatusWords() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        func at(_ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour, minute: minute, second: second))!
        }
        let now = at(26, 14, 30)
        func status(_ admission: Bool, _ seen: Date?) -> String {
            FastAnswersSettingsCopy.developerStatus(specAdmission: admission, fastLaneSeen: seen, now: now, calendar: calendar)
        }
        XCTAssertEqual(status(false, nil), "spec admission no \u{00B7} fast lane not seen")
        XCTAssertEqual(status(true, nil), "spec admission yes \u{00B7} fast lane not seen")
        XCTAssertEqual(status(true, at(26, 14, 2, 40)), "spec admission yes \u{00B7} fast lane seen 14:02")
        XCTAssertEqual(status(false, at(26, 9, 5)), "spec admission no \u{00B7} fast lane seen 09:05")
        XCTAssertEqual(status(false, at(25, 23, 59)), "spec admission no \u{00B7} fast lane seen 25 Oct 23:59")
        XCTAssertEqual(FastAnswersSettingsCopy.developerTitle, "Fast answers")
        HomePresentationTests.assertClean(FastAnswersSettingsCopy.developerFooter)
        XCTAssertTrue(FastAnswersSettingsCopy.developerFooter.hasSuffix("Not tested on glasses."))
    }

    // MARK: The fast lane

    /// The server's fast lane shows in a quick answer when it won (`provider`) or ran in the race (an `arms` row,
    /// whatever its gate). Today's race and older servers never show it.
    func testFastLaneSeenFromProviderOrArmsRow() {
        func result(_ provider: String?, _ arms: [QuickArm]) -> QuickSearchResult {
            var r = QuickSearchResult(answer: "A flat white is £3.95.", facts: [], unsure: false, sources: [], live: false,
                                      searched: true, model: "stub", serviceTier: nil, elapsedMs: 900)
            r.provider = provider
            r.arms = arms
            return r
        }
        XCTAssertTrue(FastLane.seen(in: result("fast", [])), "it won")
        XCTAssertTrue(FastLane.seen(in: result("openai", [QuickArm(arm: "fast", ms: 1400, gate: "fail")])), "it raced")
        XCTAssertFalse(FastLane.seen(in: result("openai", [QuickArm(arm: "openai", ms: 2100, gate: "pass"),
                                                            QuickArm(arm: "gemini", ms: nil, gate: "abandoned")])),
                       "today's race")
        XCTAssertFalse(FastLane.seen(in: result(nil, [])), "an older server")
        // Through the parser, as AsterAPI reads the server's answer.
        let json = JSONValue.decode(Data("""
        {"answer":"Good service on the line.","facts":[],"sources":[],"searched":true,"model":"stub","elapsedMs":700,
         "provider":"openai","arms":[{"arm":"fast","ms":650,"gate":"error"},{"arm":"openai","ms":700,"gate":"pass"}]}
        """.utf8))!
        XCTAssertTrue(FastLane.seen(in: QuickSearchParser.parse(json)!))
    }

    // MARK: Where the switch and its Developer row live (source pins)

    /// The switch sits in Settings › Listening right after "Waiting for you", bound to `experience.fastAnswers`. No test
    /// renders the form, and SettingsView is a busy merge spot (leave-now, cloud-bridge and capture edit it too), so a
    /// merge that dropped the line would leave every behaviour test green. Comment lines do not count.
    func testListeningSectionHasTheSwitchRightAfterWaitingForYou() throws {
        let section = try Self.body("private var listeningSection: some View {",
                                    in: try Self.source("AsterPocket/UI/SettingsView.swift"))
        let lines = Self.codeLines(section)
        let row = try XCTUnwrap(lines.firstIndex(of: "waitingForYouRow"), "listeningSection shows waitingForYouRow")
        XCTAssertEqual(lines.dropFirst(row + 1).first,
                       "Toggle(FastAnswersSettingsCopy.toggleTitle, isOn: $experience.fastAnswers)",
                       "the Fast answers switch comes right after Waiting for you")
    }

    /// Developer › Fast answers: DeveloperSettingsView has one NavigationLink row, and it opens FastAnswersDeveloperView.
    func testDeveloperSettingsLinksToFastAnswers() throws {
        let lines = Self.codeLines(try Self.source("AsterPocket/UI/DeveloperSettingsView.swift"))
        XCTAssertEqual(lines.filter { $0.contains("FastAnswersDeveloperView") },
                       ["NavigationLink(FastAnswersSettingsCopy.developerTitle) { FastAnswersDeveloperView(api: model.api) }"])
    }

    /// A file of the app's source, read as text (aster-ios/ios/`relative`).
    private static func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    /// The text from `marker` up to its closing brace at four spaces (a member of a type).
    private static func body(_ marker: String, in text: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: marker), "missing \(marker)")
        let rest = text[start.lowerBound...]
        let end = rest.range(of: "\n    }\n")?.upperBound ?? rest.endIndex
        return String(rest[..<end])
    }

    /// The trimmed lines that are code: no blank lines and no `//` comment lines.
    private static func codeLines(_ text: String) -> [String] {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("//") }
    }
}
