// Foundation patch F2-4 (warm time 5 min, resting frame on, one-time migration; keep-awake while live or warm) and
// F2-6 (keep-awake under an unpinned card until its own deadline). docs/FOUNDATION.md §5-§6. Pure: settings,
// LensLifecycleMigration, LensSendPolicy, LensFrameDeriver.cardDeadline. Whether a repaint really holds off the
// glasses' own dim is hardware test H4 [HW H4].

import XCTest

final class F2LensLifecycleTests: XCTestCase {
    // MARK: F2-4 defaults and migration

    func testNewInstallDefaults() {
        let x = ExperienceSettings()
        XCTAssertEqual(x.warmTime, .m5)
        XCTAssertTrue(x.flagLensIdleStart, "auto-return draws the resting frame")
        XCTAssertFalse(x.lensLifecycleMigrated)
    }

    func testInstalledSettingsMoveOnceAndALaterChoiceSticks() throws {
        // What the founder's phone has stored today (the old defaults, saved explicitly).
        let stored = #"{"warmTime":"m2","flagLensIdleStart":false,"personalProfileApplied":2}"#
        var x = try JSONDecoder().decode(ExperienceSettings.self, from: Data(stored.utf8))
        XCTAssertEqual(x.warmTime, .m2)
        XCTAssertFalse(x.flagLensIdleStart)
        XCTAssertTrue(LensLifecycleMigration.applyIfNeeded(&x))
        XCTAssertEqual(x.warmTime, .m5)
        XCTAssertTrue(x.flagLensIdleStart)
        XCTAssertTrue(x.lensLifecycleMigrated)
        // The wearer later picks 1 min and turns the resting frame off: the migration never runs again.
        x.warmTime = .m1
        x.flagLensIdleStart = false
        let round = try JSONDecoder().decode(ExperienceSettings.self, from: JSONEncoder().encode(x))
        var y = round
        XCTAssertFalse(LensLifecycleMigration.applyIfNeeded(&y))
        XCTAssertEqual(y.warmTime, .m1)
        XCTAssertFalse(y.flagLensIdleStart)
    }

    func testMigrationRunsWhateverPersonalUseSaysAndNeverShortensTheWarmTime() {
        var x = ExperienceSettings()
        x.personalUse = false
        x.warmTime = .m5
        x.flagLensIdleStart = false
        XCTAssertTrue(LensLifecycleMigration.applyIfNeeded(&x))
        XCTAssertEqual(x.warmTime, .m5)
        XCTAssertTrue(x.flagLensIdleStart)
    }

    func testOldBlobWithoutTheKeysGetsTheNewDefaults() throws {
        let x = try JSONDecoder().decode(ExperienceSettings.self, from: Data(#"{"strictMode":true}"#.utf8))
        XCTAssertEqual(x.warmTime, .m5)
        XCTAssertTrue(x.flagLensIdleStart)
        XCTAssertFalse(x.lensLifecycleMigrated)
    }

    func testWarmClockUsesFiveMinutes() {
        var clock = WarmClock(warm: ExperienceSettings().warmTime)
        clock.micClosed(at: 0)
        XCTAssertFalse(clock.expired(now: 299))
        XCTAssertTrue(clock.expired(now: 300))
    }

    // MARK: F2-4 keep-awake while the conversation is warm

    func testKeepAwakeRunsWhileWarmNotOnlyWithTheMicOpen() {
        XCTAssertFalse(LensSendPolicy.keepAliveAllowed(settingOn: true, h4Passed: true, micOpen: false, batteryPercent: 80),
                       "mic closed, nothing warm: as before")
        XCTAssertTrue(LensSendPolicy.keepAliveAllowed(settingOn: true, h4Passed: true, micOpen: false, batteryPercent: 80,
                                                      conversationWarm: true), "paused / standby: the lens stays up")
        XCTAssertFalse(LensSendPolicy.keepAliveAllowed(settingOn: true, h4Passed: true, micOpen: false, batteryPercent: 15,
                                                       conversationWarm: true), "battery rule kept")
        XCTAssertFalse(LensSendPolicy.keepAliveAllowed(settingOn: true, h4Passed: false, micOpen: false, batteryPercent: 80,
                                                       conversationWarm: true), "H4 refuted: never")
        XCTAssertFalse(LensSendPolicy.keepAliveAllowed(settingOn: false, h4Passed: true, micOpen: true, batteryPercent: 80,
                                                       conversationWarm: true), "the setting still decides")
    }

    // MARK: F2-6 keep-awake under an unpinned card

    private let card = LensFrame(id: "c", cls: .content, content: .answer(hero: "£4.50", lines: ["Pret menu"], provenance: nil),
                                 note: nil, rail: nil)

    func testUnpinnedCardKeepsTheLensAwakeUntilItsDeadline() {
        let slot = LensCardSlot(card: card, sentAt: 100, pinned: false)
        let deadline = LensFrameDeriver.cardDeadline(slot: slot, speechEndedAt: nil, words: 3, scale: .standard,
                                                     untilTopicChange: true)
        XCTAssertEqual(deadline, 160, "content cards live 60 s from the send")
        XCTAssertTrue(LensSendPolicy.keepAliveCardAllowed(slot: slot, lastInputAt: nil, now: 125, cardDeadline: deadline),
                      "sentAt+25, deadline sentAt+60: allowed (FOUNDATION F2-6)")
        XCTAssertFalse(LensSendPolicy.keepAliveCardAllowed(slot: slot, lastInputAt: nil, now: 160, cardDeadline: deadline))
        XCTAssertFalse(LensSendPolicy.keepAliveCardAllowed(slot: slot, lastInputAt: nil, now: 125),
                       "no deadline known: left to its TTL as before")
    }

    func testPinnedCardKeepsTheTwoMinuteCap() {
        let pinned = LensCardSlot(card: card, sentAt: 0, pinned: true)
        XCTAssertTrue(LensSendPolicy.keepAliveCardAllowed(slot: pinned, lastInputAt: 0, now: 120, cardDeadline: 10_000))
        XCTAssertFalse(LensSendPolicy.keepAliveCardAllowed(slot: pinned, lastInputAt: 0, now: 121, cardDeadline: 10_000))
    }

    /// The 15 s repaint over a 60 s card: with F2-6 the lens gets a repaint at +15, +30 and +45 (before the glasses'
    /// own 20 s dim each time); before, none (the card was left to dim at +20).
    func testRepaintCadenceUnderASixtySecondCard() {
        let slot = LensCardSlot(card: card, sentAt: 0, pinned: false)
        let deadline = LensFrameDeriver.cardDeadline(slot: slot, speechEndedAt: 2, words: 3, scale: .standard,
                                                     untilTopicChange: true)
        var repaints: [Double] = []
        var t = 0.0
        while t + LensTiming.keepAlive < 60 {
            t += LensTiming.keepAlive
            if LensSendPolicy.keepAliveCardAllowed(slot: slot, lastInputAt: nil, now: t, cardDeadline: deadline) { repaints.append(t) }
        }
        XCTAssertEqual(repaints, [15, 30, 45])
        for (a, b) in zip([0] + repaints, repaints + [60]) {
            XCTAssertLessThan(b - a, LensTiming.dimAfter + 0.001, "no gap reaches the 20 s dim [HW H4]")
        }
    }
}
