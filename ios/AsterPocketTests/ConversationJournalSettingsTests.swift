// s1023 journal J1/J4/J7: the journal's settings, the one-time move to Keep all, and every retention string through
// `HistoryRetention.keptText` (critique C14), plus the Privacy row while the journal is on or holds files.

import XCTest

final class ConversationJournalSettingsTests: XCTestCase {
    func testOldSettingsDecodeWithTheJournalOff() throws {
        // A stored settings blob from before s1023 has neither key.
        let json = Data(#"{"historyRetention":"d7","personalUse":true}"#.utf8)
        let x = try JSONDecoder().decode(ExperienceSettings.self, from: json)
        XCTAssertFalse(x.conversationJournal)
        XCTAssertFalse(x.journalMigrated)
        XCTAssertEqual(x.historyRetention, .d7)
    }

    func testMigrationTurnsOnTheJournalAndKeepAllOnceForPersonalUse() {
        var x = ExperienceSettings()
        x.personalUse = true
        x.historyRetention = .d7
        XCTAssertTrue(ConversationJournalMigration.applyIfNeeded(&x))
        XCTAssertEqual(x.historyRetention, .all)
        XCTAssertTrue(x.conversationJournal)
        XCTAssertTrue(x.journalMigrated)
        XCTAssertFalse(ConversationJournalMigration.applyIfNeeded(&x), "once")
    }

    func testMigrationLeavesANonPersonalInstallAlone() {
        var x = ExperienceSettings()
        x.personalUse = false
        x.historyRetention = .d30
        XCTAssertTrue(ConversationJournalMigration.applyIfNeeded(&x))
        XCTAssertEqual(x.historyRetention, .d30)
        XCTAssertFalse(x.conversationJournal)
        XCTAssertTrue(x.journalMigrated)
    }

    func testALaterManualChangeSticks() throws {
        var x = ExperienceSettings()
        x.personalUse = true
        ConversationJournalMigration.applyIfNeeded(&x)
        x.historyRetention = .d1
        x.conversationJournal = false
        let reloaded = try JSONDecoder().decode(ExperienceSettings.self, from: JSONEncoder().encode(x))
        var y = reloaded
        XCTAssertFalse(ConversationJournalMigration.applyIfNeeded(&y))
        XCTAssertEqual(y.historyRetention, .d1)
        XCTAssertFalse(y.conversationJournal)
    }

    func testJournalPausesWhileHistoryIsOff() {
        var x = ExperienceSettings()
        x.conversationJournal = true
        x.historyRetention = .all
        XCTAssertTrue(ConversationJournalPolicy.enabled(x))
        x.historyRetention = .off
        XCTAssertFalse(ConversationJournalPolicy.enabled(x), "History Off keeps no transcripts")
        x.historyRetention = .d7
        x.conversationJournal = false
        XCTAssertFalse(ConversationJournalPolicy.enabled(x))
    }

    func testKeepAllNeverReachesACutoff() {
        XCTAssertEqual(HistoryRetention.all.days, HistoryRetention.keepAllDays)
        XCTAssertEqual(HistoryRetention.all.title, "Keep all")
        XCTAssertEqual(HistoryRetention.allCases.last, .all, "the Settings picker offers it")
        let cutoff = Date().addingTimeInterval(-Double(HistoryRetention.keepAllDays) * 86_400)
        XCTAssertLessThan(cutoff, Date().addingTimeInterval(-400 * 86_400), "a 400-day-old conversation is inside the window")
        XCTAssertNil(HistoryRetention.off.days, "Off is still nil everywhere")
    }

    /// The day choices and Off keep their existing wording on every screen.
    func testExistingRetentionWordingIsUnchanged() {
        XCTAssertEqual(HistoryRetention.keptText(days: nil, .privacy), "Not kept (history off)")
        XCTAssertEqual(HistoryRetention.keptText(days: 1, .privacy), "1 day on this phone")
        XCTAssertEqual(HistoryRetention.keptText(days: 30, .privacy), "30 days on this phone")
        XCTAssertEqual(HistoryRetention.keptText(days: nil, .home), "History is off")
        XCTAssertEqual(HistoryRetention.keptText(days: 7, .home), "On this phone \u{00B7} 7 days")
        XCTAssertEqual(HistoryRetention.keptText(days: nil, .footer), "History is off.")
        XCTAssertEqual(HistoryRetention.keptText(days: 1, .footer), "Kept on this phone for 1 day.")
        XCTAssertEqual(HistoryRetention.keptText(days: nil, .line), "History off \u{00B7} nothing kept")
        XCTAssertEqual(HistoryRetention.keptText(days: 7, .line), "Kept on this phone \u{00B7} 7 days")
        XCTAssertEqual(PrivacyCopy.retentionText(7), "7 days on this phone")
    }

    /// Critique C14 (b, c): Keep all never prints "36500 days" and is honest about History's own cap.
    func testKeepAllCopyOnPrivacyHomeAndHistory() {
        let days = HistoryRetention.all.days
        for style in [HistoryRetention.KeptStyle.privacy, .home, .footer, .line] {
            let text = HistoryRetention.keptText(days: days, style)
            XCTAssertFalse(text.contains("36500") || text.contains("36,500"), text)
            XCTAssertTrue(text.contains("\(HistoryStoreLimitsMirror.maxConversations)"), text)
        }
        let rows = PrivacyCopy.rows(AsterPrivacyConfig.facts(historyRetention: .all), location: .off, memoryEnabled: true)
        XCTAssertEqual(rows.first { $0.data == "Transcripts" }?.kept, HistoryRetention.keptText(days: days, .privacy))
    }

    /// Critique C14 (a): History Off says transcripts are not kept, so the journal gets its own row while on or not empty.
    func testPrivacyShowsTheJournalWhileItIsOnOrHoldsFiles() {
        let facts = AsterPrivacyConfig.facts(historyRetention: .off)
        var personal = PrivacyPersonal()
        XCTAssertNil(PrivacyCopy.rows(facts, location: .off, memoryEnabled: true, personal: personal)
            .first { $0.data == "Conversation journal" })
        personal.journalConversations = 12
        let row = PrivacyCopy.rows(facts, location: .off, memoryEnabled: true, personal: personal)
            .first { $0.data == "Conversation journal" }
        XCTAssertEqual(row?.kept.hasPrefix("12 conversations on this phone"), true, row?.kept ?? "nil")
        XCTAssertTrue(row?.control.contains("Delete the conversation journal") ?? false)
        personal.journalConversations = 0
        personal.journalOn = true
        XCTAssertNotNil(PrivacyCopy.journalRow(on: true, conversations: 0))
        XCTAssertFalse(PrivacyCopy.journalRow(on: true, conversations: 1)!.kept.contains("[forgotten]"))
    }

    func testDeveloperCopy() {
        XCTAssertEqual(ConversationJournalCopy.status(conversations: 1, on: true), "1 conversation on this phone")
        XCTAssertEqual(ConversationJournalCopy.status(conversations: 3, on: false), "Off \u{00B7} 3 conversations on this phone")
        XCTAssertTrue(ConversationJournalCopy.footer.contains("off the record is never kept"))
        XCTAssertTrue(MemoryPhoneCopy.alsoDeleteHistoryOn.contains("conversation journal"), "critique C13")
    }

    /// Critique C23: an older build cannot read "all" and falls back to its default (7 days); noted in HANDOFF.
    func testUnknownRetentionFallsBackToTheDefault() throws {
        let json = Data(#"{"historyRetention":"forever"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(ExperienceSettings.self, from: json).historyRetention, .d7)
    }
}

/// History's cap as the copy states it (HistoryStore.maxConversations is the app target's; the same pure value).
private enum HistoryStoreLimitsMirror {
    static let maxConversations = HistoryRetentionLimits.maxConversations
}
