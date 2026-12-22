// Memory v2 phone presentation and copy (docs/memory/MEMORY_SPEC.md §7, §10.2, §11.1 "Copy";
// BUILD_PLAN §6 M4 tests). Owner: M4. Pure: MemoryPresentation, MemoryPhoneCopy, PhoneCopy,
// SettingsCopy. Nothing here is hardware-verified.

import XCTest

final class MemoryUIPresentationTests: XCTestCase {
    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/London")!
        c.locale = Locale(identifier: "en_GB")
        return c
    }()
    private let now = ISO8601DateFormatter().date(from: "2026-10-01T12:00:00Z")!

    private func record(_ text: String, kind: MemoryKind = .fact, spans: [SealedSpan] = [], isPrivate: Bool = false,
                        pinned: Bool = false, person: UUID? = nil, created: TimeInterval = -3600, dateUnknown: Bool = false,
                        expires: Date? = nil, source: MemorySource = .voiceAsked) -> MemoryRecord {
        let at = now.addingTimeInterval(created)
        return MemoryRecord(id: UUID(), kind: kind, text: text, subject: nil, sealedSpans: spans, isPrivate: isPrivate,
                            pinned: pinned, personId: person, place: nil, createdAt: at, updatedAt: at, dateUnknown: dateUnknown,
                            timeZone: "Europe/London", expiresAt: expires, source: source, consentSurface: .lens, version: 1)
    }

    // MARK: Sealed values on the phone list (§2.4)

    func testSealedSpansShowAsDotsUntilRevealed() {
        let r = record("Gym locker 108, code 4471", spans: [SealedSpan(start: 21, end: 25, rule: "S-code")], isPrivate: true)
        XCTAssertEqual(MemoryPresentation.displayText(r, revealed: false), "Gym locker 108, code ••••")
        XCTAssertEqual(MemoryPresentation.displayText(r, revealed: true), "Gym locker 108, code 4471")
        XCTAssertFalse(MemoryPresentation.displayText(r, revealed: false).contains("4471"))
    }

    func testAdjacentAndWholeSealsCollapseAndClamp() {
        let r = record("PIN 1234 5678", spans: [SealedSpan(start: 4, end: 8, rule: "S-code"), SealedSpan(start: 8, end: 40, rule: "S-account")])
        XCTAssertEqual(MemoryPresentation.displayText(r, revealed: false), "PIN ••••")
        let whole = record("secret thing", spans: [SealedSpan(start: 0, end: 12, rule: "S-asked")])
        XCTAssertEqual(MemoryPresentation.displayText(whole, revealed: false), "••••")
    }

    func testTabRowsNeverCarryASealedValue() {
        let sealed = record("Alarm code 9182", spans: [SealedSpan(start: 11, end: 15, rule: "S-code")], isPrivate: true)
        let tab = MemoryPresentation.tab(records: [sealed], expired: [], persons: [], clipsCount: nil, now: now, calendar: cal)
        XCTAssertFalse(tab.recent.map(\.text).joined().contains("9182"))
        XCTAssertTrue(tab.recent[0].isPrivate)
    }

    // MARK: Sections and counts (§7.1)

    func testSectionsPinsPeopleRecentExpiredAndAnswers() {
        let sam = MemoryPerson(id: UUID(), name: "Sam Patel", aliases: [], relation: nil, createdAt: now, updatedAt: now)
        let nobody = MemoryPerson(id: UUID(), name: "Alex", aliases: [], relation: nil, createdAt: now, updatedAt: now)
        let veg = record("I'm vegetarian", kind: .preference, pinned: true, created: -10)
        let unpinnedPref = record("I like window seats", kind: .preference, created: -20)
        let samNote = record("Sam Patel moved to 2C", person: sam.id, created: -30)
        let bin = record("Bin day is Thursday", created: -40)
        let gone = record("Wedding table 12", expires: now.addingTimeInterval(-3600))
        let tab = MemoryPresentation.tab(records: [bin, samNote, veg, unpinnedPref], expired: [gone], persons: [sam, nobody],
                                         clipsCount: 12, now: now, calendar: cal)
        XCTAssertEqual(tab.countLine, "4 things Aster remembers")
        XCTAssertEqual(tab.pinned.map(\.text), ["I'm vegetarian"])
        XCTAssertEqual(tab.recent.map(\.text), ["I like window seats", "Sam Patel moved to 2C", "Bin day is Thursday"], "newest first")
        XCTAssertEqual(tab.people, [MemoryPersonRow(id: sam.id, name: "Sam Patel", count: 1)], "people with no notes are not listed")
        XCTAssertEqual(tab.people[0].title, "Sam Patel (1)")
        XCTAssertEqual(tab.recent[1].personName, "Sam Patel")
        XCTAssertEqual(tab.expired.map(\.text), ["Wedding table 12"])
        XCTAssertEqual(tab.expired[0].deletesIn, "Deleted in 23 h")
        XCTAssertEqual(tab.savedAnswersTitle, "Saved answers (12)")
        XCTAssertNil(MemoryPresentation.tab(records: [], expired: [], persons: [], clipsCount: nil, now: now).savedAnswersTitle,
                     "no shelf on an old server: no row")
    }

    func testAnExpiredRecordInTheLiveListIsNotShown() {
        let stale = record("Parked level 3", kind: .place, expires: now.addingTimeInterval(-1))
        let tab = MemoryPresentation.tab(records: [stale], expired: [], persons: [], clipsCount: nil, now: now, calendar: cal)
        XCTAssertTrue(tab.recent.isEmpty)
        XCTAssertEqual(tab.countLine, "Nothing saved yet")
    }

    func testCountLinesAndCapacity() {
        XCTAssertEqual(MemoryPhoneCopy.countLine(0), "Nothing saved yet")
        XCTAssertEqual(MemoryPhoneCopy.countLine(1), "1 thing Aster remembers")
        XCTAssertEqual(MemoryPhoneCopy.countLine(143), "143 things Aster remembers")
        XCTAssertEqual(MemoryPhoneCopy.countLine(1_950), "1,950 things Aster remembers")
        XCTAssertNil(MemoryPhoneCopy.capacityNotice(1_899))
        XCTAssertEqual(MemoryPhoneCopy.capacityNotice(1_900), "Memory is nearly full: 1,900 of 2,000.")
        XCTAssertEqual(MemoryPhoneCopy.capacityNotice(2_000), "Memory is full (2,000). Forget something to save more.")
    }

    // MARK: Expired grace (§10.2)

    func testExpiredGraceCountsDownFromTheExpiry() {
        XCTAssertEqual(MemoryPresentation.deletesIn(record("a", expires: now), now: now), "Deleted in 24 h")
        XCTAssertEqual(MemoryPresentation.deletesIn(record("a", expires: now.addingTimeInterval(-23.5 * 3600)), now: now), "Deleted in under an hour")
        XCTAssertEqual(MemoryPresentation.deletesIn(record("a", expires: now.addingTimeInterval(-25 * 3600)), now: now), "Deleted soon")
    }

    // MARK: Dates and provenance (§2.2, §7.1 detail)

    func testUnknownDatesAreNeverInvented() {
        let migrated = record("Locker 214", created: -86_400 * 3, dateUnknown: true, source: .migrated)
        XCTAssertEqual(MemoryPresentation.dateLabel(migrated, now: now, calendar: cal), "Saved before 28 Sep")
        XCTAssertEqual(MemoryPresentation.provenance(migrated, calendar: cal), "Moved from Aster’s server · date unknown")
        XCTAssertEqual(MemoryPresentation.dateLabel(record("x"), now: now, calendar: cal), "today")
    }

    func testProvenanceUsesTheSaveZone() {
        let r = record("Bin day", created: -(4 * 3600 + 50 * 60))   // 07:10 UTC = 08:10 BST
        XCTAssertEqual(MemoryPresentation.provenance(r, calendar: cal), "Saved by voice · 1 Oct 08:10")
        XCTAssertTrue(MemoryPresentation.provenance(record("x", source: .phoneTyped), calendar: cal).hasPrefix("Added on the phone · "))
    }

    func testUsedLine() {
        XCTAssertNil(MemoryPresentation.usedLine(0))
        XCTAssertEqual(MemoryPresentation.usedLine(1), "Used once")
        XCTAssertEqual(MemoryPresentation.usedLine(3), "Used 3 times")
        XCTAssertEqual(MemoryPresentation.usedLine(20), "Used 20+ times", "the uses log keeps only the last 20")
    }

    func testExpiryAndPlaceLines() {
        XCTAssertEqual(MemoryPresentation.expiryLine(record("a"), now: now, calendar: cal), "Doesn’t expire")
        XCTAssertEqual(MemoryPresentation.expiryLine(record("a", expires: now.addingTimeInterval(3600)), now: now, calendar: cal), "Expires today at 14:00")
        XCTAssertEqual(MemoryPresentation.placeLine(record("Car level 3", kind: .place)), "Saved · no location",
                       "places are label-only this build (decision 7)")
        XCTAssertNil(MemoryPresentation.placeLine(record("fact")))
    }

    // MARK: Pins (D2)

    func testPinRules() {
        let pref = record("I'm vegetarian", kind: .preference)
        XCTAssertNil(MemoryPresentation.pinRefusal(pref, pinnedCount: 2))
        XCTAssertEqual(MemoryPresentation.pinRefusal(pref, pinnedCount: 3), "You can pin up to 3. Unpin one first.")
        XCTAssertEqual(MemoryPresentation.pinRefusal(record("Bin day"), pinnedCount: 0), "Only preferences can be pinned.")
        XCTAssertNil(MemoryPresentation.pinRefusal(record("x", kind: .preference, pinned: true), pinnedCount: 3), "unpinning is always allowed")
    }

    // MARK: Search keeps ranker order and drops missing hits

    func testSearchRowsFollowTheRanker() {
        let a = record("Office wifi is Pebble42"), b = record("Gym wifi is Larch77")
        let hits = [MemoryRankedHit(recordId: b.id, score: 2), MemoryRankedHit(recordId: UUID(), score: 1.5), MemoryRankedHit(recordId: a.id, score: 1)]
        let rows = MemoryPresentation.searchRows(hits: hits, records: [a, b], persons: [], now: now, calendar: cal)
        XCTAssertEqual(rows.map(\.text), ["Gym wifi is Larch77", "Office wifi is Pebble42"])
    }

    // MARK: Save outcomes from the phone

    func testSaveMessages() {
        let r = record("x")
        XCTAssertNil(MemoryPresentation.saveMessage(.saved(r, replaced: nil)), "\"Saved\" needs no extra line")
        XCTAssertEqual(MemoryPresentation.saveMessage(.duplicate(r)), "Already saved.")
        XCTAssertEqual(MemoryPresentation.saveMessage(.refused(.memoryLocked)), "Unlock your phone once to use memory.")
        XCTAssertEqual(MemoryPresentation.saveMessage(.refused(.full)), "Memory is full. Forget something to save more.")
        let conflict = MemoryConflict(existingId: r.id, reason: .oldHeldMore(note: "Old note also had a code"))
        let old = record("Locker 214, code 1234", spans: [SealedSpan(start: 17, end: 21, rule: "S-code")])
        XCTAssertEqual(MemoryPresentation.updateMessage(conflict, existing: old),
                       "It replaces “Locker 214, code ••••”. Old note also had a code.", "D10, and never the sealed value")
    }

    // MARK: Forget everything (§7.3, D7)

    func testForgetEverythingCopy() {
        XCTAssertEqual(MemoryPhoneCopy.forgetAllTitle(notes: 143, people: 4, answers: 12), "Forget all 143 notes, 4 people, 12 saved answers?")
        XCTAssertEqual(MemoryPhoneCopy.forgetAllTitle(notes: 1, people: 0, answers: 1), "Forget all 1 note, 1 saved answer?")
        XCTAssertEqual(MemoryPhoneCopy.forgetAllTitle(notes: 0, people: 0, answers: 0), "Forget everything?")
        XCTAssertTrue(MemoryPhoneCopy.forgetAllMessage(backup: .iCloudKeychain).contains("this phone and the backup"))
        XCTAssertFalse(MemoryPhoneCopy.forgetAllMessage(backup: .phoneOnly).contains("backup"))
        XCTAssertEqual(MemoryPhoneCopy.forgetAllUndoSeconds, 30)
        XCTAssertEqual(MemoryPhoneCopy.alsoDeleteHistory, "Also delete History")
    }

    /// Wipe fixes (the skeptic's must-fix): what the Memory screen says after a launch finished a Forget everything that
    /// Aster's closing cut short. It names what that launch deleted, and says when the saved answers have to wait.
    func testForgetEverythingFinishedAfterAsterClosedCopy() {
        XCTAssertEqual(MemoryPhoneCopy.forgetAllResumed(history: true, answersDeleted: true),
                       "Aster closed during the 30 seconds. When it opened again it deleted your saved answers and History too.")
        XCTAssertEqual(MemoryPhoneCopy.forgetAllResumed(history: false, answersDeleted: true),
                       "Aster closed during the 30 seconds. When it opened again it deleted your saved answers too.")
        XCTAssertEqual(MemoryPhoneCopy.forgetAllResumed(history: true, answersDeleted: false),
                       "Aster closed during the 30 seconds. When it opened again it deleted History too. Your saved answers "
                       + "couldn\u{2019}t be deleted yet: Aster tries again when it opens.")
        XCTAssertEqual(MemoryPhoneCopy.forgetAllResumed(history: false, answersDeleted: false),
                       "Aster closed during the 30 seconds. Your saved answers couldn\u{2019}t be deleted yet: Aster tries again "
                       + "when it opens.")
    }

    /// D7 (founder 1 Oct): no copy may claim History is scrubbed.
    func testNoCopyClaimsHistoryIsScrubbed() {
        var all = MemoryPhoneCopy.limits(openAIRetention: AsterPrivacyConfig.openAIRetention, backup: .phoneOnly)
        all += [MemoryPhoneCopy.forgetAllMessage(backup: .iCloudKeychain), MemoryPhoneCopy.alsoDeleteHistoryDetail,
                MemoryPhoneCopy.forgetAllDone, SettingsCopy.memoryOn, SettingsCopy.memoryOff]
        all += PrivacyCopy.rows(AsterPrivacyConfig.facts(historyRetention: .d7, memoryPath: .vault, backup: .iCloudKeychain),
                                location: .off, memoryEnabled: true, memoryOnPhone: true).flatMap { [$0.goesTo, $0.when, $0.kept, $0.control] }
        for line in all {
            let l = line.lowercased()
            XCTAssertFalse(l.contains("scrub") || l.contains("[forgotten]") || l.contains("removes the exact words"), line)
        }
        XCTAssertTrue(all.contains { $0.contains("doesn’t change History") }, "the honest opposite is said")
    }

    // MARK: Storage copy follows the path and backup (§11.1 "Copy", §12 step 10)

    func testPrivacyFactsFollowTheStorageMode() {
        let legacy = AsterPrivacyConfig.facts(historyRetention: .d7, memoryPath: .legacyNotes, backup: .iCloudKeychain)
        XCTAssertEqual(legacy.memoryLocation, AsterPrivacyConfig.memoryLocation, "the 5-note path keeps the server sentence")
        XCTAssertEqual(AsterPrivacyConfig.facts(historyRetention: .d7, memoryPath: .vault, backup: .phoneOnly).memoryLocation,
                       "On this phone, encrypted")
        XCTAssertEqual(AsterPrivacyConfig.facts(historyRetention: .d7, memoryPath: .vault, backup: .iCloudKeychain).memoryLocation,
                       "On this phone, encrypted · encrypted backup")
        XCTAssertEqual(AsterPrivacyConfig.facts(historyRetention: .d7, memoryPath: .vault, backup: .recoveryKey).memoryLocation,
                       "On this phone, encrypted · encrypted backup")
        XCTAssertEqual(AsterPrivacyConfig.facts(historyRetention: .d7, memoryPath: .vault, backup: .undecided).memoryLocation,
                       "On this phone, encrypted")
        XCTAssertEqual(MemoryPhoneCopy.headerLine(backup: .iCloudKeychain), "On this phone · encrypted backup")
        XCTAssertEqual(MemoryPhoneCopy.headerLine(backup: .phoneOnly), "On this phone · no backup")
    }

    func testMemoryRowPerPath() {
        let legacy = PrivacyCopy.rows(AsterPrivacyConfig.facts(historyRetention: .d7), location: .off, memoryEnabled: true)
            .first { $0.data == "Memory" }!
        XCTAssertTrue(legacy.kept.contains("deleted from Aster’s server within a minute"), "S0 copy on the legacy path")
        XCTAssertTrue(legacy.goesTo.hasPrefix(AsterPrivacyConfig.memoryLocation))
        let facts = AsterPrivacyConfig.facts(historyRetention: .d7, memoryPath: .vault, backup: .iCloudKeychain)
        let vault = PrivacyCopy.rows(facts, location: .off, memoryEnabled: true, memoryOnPhone: true).first { $0.data == "Memory" }!
        XCTAssertTrue(vault.goesTo.hasPrefix("On this phone, encrypted · encrypted backup"))
        XCTAssertTrue(vault.goesTo.contains("codes and account numbers hidden"))
        XCTAssertTrue(vault.when.contains("reaches OpenAI in that turn"), "the save-turn limit (§2.4)")
        XCTAssertFalse(vault.kept.contains("server"))
        XCTAssertEqual(vault.control, "Memory; “forget that”; Settings › Memory")
        let off = PrivacyCopy.rows(facts, location: .off, memoryEnabled: false, memoryOnPhone: true).first { $0.data == "Memory" }!
        XCTAssertEqual(off.when, "Never (Memory is off)")
        XCTAssertEqual(PrivacyCopy.rows(facts, location: .off, memoryEnabled: true, memoryOnPhone: true).count, 10,
                       "Build A added voice memos and city for weather")
    }

    func testHonestLimits() {
        let lines = MemoryPhoneCopy.limits(openAIRetention: AsterPrivacyConfig.openAIRetention, backup: .phoneOnly)
        XCTAssertTrue(lines.contains { $0.contains("reaches OpenAI, codes included") })
        XCTAssertTrue(lines.contains { $0.contains("can’t tell who is speaking") }, "no speaker identification")
        XCTAssertTrue(lines.contains(AsterPrivacyConfig.openAIRetention), "OpenAI retention stays unknown until D13")
        XCTAssertTrue(lines.contains { $0.contains("If you lose it, your memory is gone") })
        XCTAssertFalse(MemoryPhoneCopy.limits(openAIRetention: "x", backup: .iCloudKeychain).contains { $0.contains("only on this phone") })
        XCTAssertFalse(lines.joined().lowercased().contains("on-device"))
    }

    // MARK: Backup and migration copy (D1, §7.2, §12)

    func testBackupCopyDoesNotOverclaimICloud() {
        XCTAssertEqual(MemoryPhoneCopy.backupChoices.first, .iCloudKeychain, "D1: preselected and first")
        XCTAssertEqual(MemoryPhoneCopy.backupTitle(.iCloudKeychain), "Back up, encrypted (iCloud Keychain)")
        XCTAssertTrue(MemoryPhoneCopy.backupDetail(.iCloudKeychain).contains("hasn’t been tested"), "Apple's rules unchecked [M]")
        XCTAssertEqual(MemoryPhoneCopy.backupDetail(.phoneOnly), "Only on this phone. If you lose it, your memory is gone.")
        XCTAssertEqual(MemoryPhoneCopy.groupedRecoveryKey("ABCDEFGHJKLMNPQRSTUVWXYZ23"), "ABCD EFGH JKLM NPQR STUV WXYZ 23")
        var status = MemoryBackupStatus(mode: .iCloudKeychain, lastSync: now, pendingPushes: 0, serverMissing: false)
        XCTAssertEqual(MemoryPhoneCopy.backupStatus(status, now: now, calendar: cal), "On · today")
        status.pendingPushes = 2
        XCTAssertEqual(MemoryPhoneCopy.backupStatus(status, now: now, calendar: cal), "2 waiting to back up")
        status.serverMissing = true
        XCTAssertEqual(MemoryPhoneCopy.backupStatus(status, now: now, calendar: cal), "Waiting for Aster’s server")
        XCTAssertEqual(MemoryPhoneCopy.backupStatus(MemoryBackupStatus(mode: .phoneOnly), now: now), "Off")
    }

    func testMigrationCopy() {
        XCTAssertEqual(MemoryPhoneCopy.migrationHeadline(count: 5),
                       "Your 5 notes are moving to this phone, encrypted. Aster’s server will no longer be able to read them.")
        XCTAssertTrue(MemoryPhoneCopy.migrationHeadline(count: 1).hasPrefix("Your note is moving"))
        XCTAssertNil(MemoryPhoneCopy.migrationClips(0))
        XCTAssertEqual(MemoryPhoneCopy.migrationClips(2), "2 saved AI answers stay on Aster’s server, under Saved answers.")
        XCTAssertTrue(MemoryPhoneCopy.migrationFailed("notes_changed").contains("Nothing was deleted"))
        XCTAssertTrue(MemoryPhoneCopy.migrationFailed("anything").contains("Nothing was deleted"))
        XCTAssertTrue(MemoryPhoneCopy.migrationNeedsPairing.contains("Nothing is deleted"))
        let names = MemoryPhoneCopy.exportNames(date: now, calendar: cal)
        XCTAssertEqual(names.json, "aster-memory-2026-10-01.json")
        XCTAssertEqual(names.text, "aster-memory-2026-10-01.txt")
    }

    // MARK: Settings copy (§7.1 Settings → Memory, developer flags)

    func testSettingsCopy() {
        XCTAssertEqual(SettingsCopy.memoryFlags.count, 6, "the six flag* switches")
        XCTAssertTrue(SettingsCopy.memoryFlags.allSatisfy { !$0.note.isEmpty })
        XCTAssertTrue(SettingsCopy.memoryFlagsFooter.contains("None of these has run on glasses"))
        XCTAssertEqual(SettingsCopy.forgetPairingMessage(memoryOnPhone: false), SettingsCopy.forgetPairingMessage)
        XCTAssertTrue(SettingsCopy.forgetPairingMessage(memoryOnPhone: true).contains("stays on this phone"))
        XCTAssertTrue(SettingsCopy.memoryReadBack.contains("Private notes are never read out"), "D6: non-private only")
        let all = SettingsCopy.memoryFlags.flatMap { [$0.title, $0.note] } + [SettingsCopy.memoryOn, SettingsCopy.memoryOff,
            SettingsCopy.memorySuggestions, SettingsCopy.memoryConfirmEverySave, SettingsCopy.memoryReadBack]
        for line in all {
            XCTAssertFalse(line.lowercased().contains("proven"), line)
            XCTAssertFalse(line.lowercased().contains("on-device"), line)
        }
    }

    func testVaultStateLines() {
        XCTAssertNil(MemoryPresentation.vaultStateLine(.ready))
        XCTAssertEqual(MemoryPresentation.vaultStateLine(.locked), "Unlock your phone once to use memory.")
        XCTAssertTrue(MemoryPresentation.vaultStateLine(.failed)!.contains("Nothing was deleted"))
    }
}
