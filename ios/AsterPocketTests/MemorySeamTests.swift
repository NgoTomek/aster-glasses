// Memory v2 seam smoke tests (docs/memory/BUILD_PLAN.md §3). Coordinator-owned: they pin the
// shared helpers the packages build on. Package tests live in MemoryCore* (M1) and
// MemoryConversation* (M2).

import XCTest

final class MemorySeamTests: XCTestCase {
    func testMaskingReplacesSealedSpansAndKeepsTheRest() {
        let text = "Gym locker 108, code 4471"
        let start = text.count - 4
        let spans = [SealedSpan(start: start, end: text.count, rule: "S-code")]
        XCTAssertEqual(MemoryMasking.masked(text, spans: spans), "Gym locker 108, code [sealed]")
        XCTAssertEqual(MemoryMasking.sealedValues(text, spans: spans), ["4471"])
        XCTAssertEqual(MemoryMasking.masked(text, spans: []), text)
    }

    func testMaskingClampsAndMergesSpans() {
        let spans = [SealedSpan(start: 0, end: 2, rule: "S-account"), SealedSpan(start: 2, end: 99, rule: "S-account")]
        XCTAssertEqual(MemoryMasking.masked("1234", spans: spans), "[sealed]")
    }

    func testLegacyPathStaysLiveUntilMigrationIsDone() {
        XCTAssertEqual(MemoryPath.resolve(memoryEnabled: false, flagVault: true, flagV2: true, migration: .done(at: Date())), .off)
        XCTAssertEqual(MemoryPath.resolve(memoryEnabled: true, flagVault: false, flagV2: false, migration: .notStarted), .legacyNotes)
        XCTAssertEqual(MemoryPath.resolve(memoryEnabled: true, flagVault: true, flagV2: false, migration: .done(at: Date())), .legacyNotes)
        XCTAssertEqual(MemoryPath.resolve(memoryEnabled: true, flagVault: true, flagV2: true, migration: .awaitingChoice(count: 5)), .legacyNotes)
        XCTAssertEqual(MemoryPath.resolve(memoryEnabled: true, flagVault: true, flagV2: true, migration: .done(at: Date())), .vault)
    }

    func testShortIdsAreStableUniqueAndNotContentDerived() {
        var ids = MemoryShortIds()
        let a = UUID(), b = UUID()
        let aliasA = ids.alias(for: a)
        XCTAssertTrue(aliasA.hasPrefix("m_"))
        XCTAssertEqual(aliasA.count, 6)
        XCTAssertEqual(ids.alias(for: a), aliasA)
        XCTAssertNotEqual(ids.alias(for: b), aliasA)
        XCTAssertEqual(ids.id(for: aliasA.uppercased()), a)
        ids.remove(a)
        XCTAssertNil(ids.id(for: aliasA))
    }

    func testMemorySettingsDefaultsFollowTheRollout() {
        let s = ExperienceSettings()
        XCTAssertFalse(s.flagMemoryVault)
        XCTAssertFalse(s.flagMemoryV2)
        XCTAssertFalse(s.flagMemoryProactive)
        XCTAssertFalse(s.flagMemoryPins)
        XCTAssertFalse(s.flagRecallCardAtCall)
        XCTAssertFalse(s.flagMemoryContextItems)
        XCTAssertTrue(s.memorySuggestions)
        XCTAssertFalse(s.memoryConfirmEverySave)
        XCTAssertFalse(s.memoryReadBackWhenLensOff)
        // Older saved settings without the new keys decode to the same defaults.
        let old = try? JSONDecoder().decode(ExperienceSettings.self, from: Data("{\"memoryEnabled\":true}".utf8))
        XCTAssertEqual(old, s)
    }

    func testUpdateCardRailAndLabels() {
        XCTAssertEqual(LensAction.update.label, "Update")
        XCTAssertEqual(MemoryCardHeader.updateOffer.text, "Update this?")
        XCTAssertEqual(MemoryCardHeader.offerPrivate.glyph, .pencil)
        XCTAssertEqual(MemoryCardHeader.updated.glyph, .checkmarkCircle)
    }
}
