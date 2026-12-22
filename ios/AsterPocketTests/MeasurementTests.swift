// Build A package C: measurement and small turn rules (A3 remainder card, A14 reminder off, A16
// barge kind / VAD split / local end of speech / instructions digest, A22 cancel rule). Owner: C.
//
// Hostless, pure. Thresholds are unmeasured [M]; nothing here is hardware-verified.

import XCTest

final class MeasurementBargeKindTests: XCTestCase {
    func testTalkOverAudibleSpeech() {
        XCTAssertEqual(BargeKind.classify(playoutAudible: true, responseActive: true, responseHadAudio: true,
                                          responseIsPhone: false), .talkOver)
        XCTAssertEqual(BargeKind.classify(playoutAudible: true, responseActive: false, responseHadAudio: false,
                                          responseIsPhone: false), .talkOver, "the tail of a finished reply")
    }

    func testFragmentBeforeAnyAudio() {
        XCTAssertEqual(BargeKind.classify(playoutAudible: false, responseActive: true, responseHadAudio: false,
                                          responseIsPhone: false), .fragment)
    }

    func testResultRaceForAPhoneCreatedReply() {
        XCTAssertEqual(BargeKind.classify(playoutAudible: true, responseActive: true, responseHadAudio: true,
                                          responseIsPhone: true), .resultRace)
    }
}

final class MeasurementVADSplitTests: XCTestCase {
    func testRestartSoonAfterStopBeforeAudioIsASplit() {
        var d = VADSplitDetector()
        d.speechStopped(at: 10)
        XCTAssertEqual(d.speechStarted(at: 10.6), 600)
        XCTAssertNil(d.speechStarted(at: 10.7), "counted once")
    }

    func testReplyAudioInBetweenIsNotASplit() {
        var d = VADSplitDetector()
        d.speechStopped(at: 10)
        d.replyAudioStarted()
        XCTAssertNil(d.speechStarted(at: 10.6))
    }

    func testLongGapIsANewUtterance() {
        var d = VADSplitDetector()
        d.speechStopped(at: 10)
        XCTAssertNil(d.speechStarted(at: 11.6))
    }

    func testFirstStartIsNeverASplit() {
        var d = VADSplitDetector()
        XCTAssertNil(d.speechStarted(at: 1))
    }
}

final class MeasurementLocalEndOfSpeechTests: XCTestCase {
    private let ms: UInt64 = 1_000_000

    func testLastVoicedSampleBeforeTheServerStop() {
        var e = LocalEndOfSpeech()
        e.noteLevel(0.2, atNs: 1_000 * ms)
        e.noteLevel(0.15, atNs: 1_400 * ms)
        e.noteLevel(0.001, atNs: 1_450 * ms)      // silence: not voiced
        XCTAssertEqual(e.endOfSpeech(beforeNs: 2_000 * ms), 1_400 * ms)
    }

    func testOutsideTheLookbackIsUnknown() {
        var e = LocalEndOfSpeech()
        e.noteLevel(0.2, atNs: 1_000 * ms)
        XCTAssertNil(e.endOfSpeech(beforeNs: 5_000 * ms))
        XCTAssertNil(LocalEndOfSpeech().endOfSpeech(beforeNs: 5_000 * ms))
    }

    func testAVoicedSampleAfterTheStopDoesNotCount() {
        var e = LocalEndOfSpeech()
        e.noteLevel(0.2, atNs: 3_000 * ms)
        XCTAssertNil(e.endOfSpeech(beforeNs: 2_000 * ms))
    }
}

final class MeasurementIncompleteReplyTests: XCTestCase {
    func testAppliesOnlyToACutOffReplyThatPlayed() {
        XCTAssertTrue(IncompleteReply.applies(status: "incomplete", reason: "max_output_tokens", hadAudio: true, bargedIn: false))
        XCTAssertFalse(IncompleteReply.applies(status: "incomplete", reason: "max_output_tokens", hadAudio: false, bargedIn: false))
        XCTAssertFalse(IncompleteReply.applies(status: "completed", reason: nil, hadAudio: true, bargedIn: false))
        XCTAssertFalse(IncompleteReply.applies(status: "incomplete", reason: "max_output_tokens", hadAudio: true, bargedIn: true),
                       "the wearer cut it: no card")
        XCTAssertFalse(IncompleteReply.applies(status: "cancelled", reason: "turn_detected", hadAudio: true, bargedIn: false))
        XCTAssertFalse(IncompleteReply.applies(status: "incomplete", reason: "turn_detected", hadAudio: true, bargedIn: false))
        XCTAssertTrue(IncompleteReply.applies(status: "incomplete", reason: nil, hadAudio: true, bargedIn: false))
    }

    func testCardHoldsTheReplysOwnWordsWithinBudget() throws {
        let reply = "The Northern line has minor delays between Camden Town and Euston because of an earlier signal fault at Kentish Town"
        let content = try XCTUnwrap(IncompleteReply.card(replyText: reply))
        guard case .answer(let hero, let lines, let provenance) = content else { return XCTFail("answer card") }
        XCTAssertNil(provenance)
        XCTAssertLessThanOrEqual(LensText.visibleLength(hero), LensBudget.title)
        XCTAssertLessThanOrEqual(lines.count, LensBudget.maxLines)
        for line in lines { XCTAssertLessThanOrEqual(LensText.visibleLength(line), LensBudget.line) }
        XCTAssertTrue(lines.last?.hasSuffix(LensText.ellipsis) ?? false, "the cut is marked")
        // Every word on the card is the reply's own word (nothing invented or reformatted).
        let replyWords = Set(reply.split(separator: " ").map(String.init))
        let shown = ([hero] + lines).joined(separator: " ").replacingOccurrences(of: LensText.ellipsis, with: "")
        for w in shown.split(separator: " ") { XCTAssertTrue(replyWords.contains(String(w)), "\(w) is from the reply") }
        XCTAssertTrue(reply.hasPrefix(hero))
    }

    func testShortReplyGetsNoCard() {
        XCTAssertNil(IncompleteReply.card(replyText: "Yes, it is."))
        XCTAssertNil(IncompleteReply.card(replyText: ""))
    }
}

final class MeasurementSmallRulesTests: XCTestCase {
    func testInstructionsDigestIs12Hex() {
        let sha = InstructionsDigest.sha12("You are Aster.")
        XCTAssertEqual(sha?.count, 12)
        XCTAssertTrue(sha?.allSatisfy { $0.isHexDigit } ?? false)
        XCTAssertEqual(sha, InstructionsDigest.sha12("You are Aster."))
        XCTAssertNotEqual(sha, InstructionsDigest.sha12("You are Aster!"))
        XCTAssertNil(InstructionsDigest.sha12(nil))
        XCTAssertNil(InstructionsDigest.sha12(""))
        // Known SHA-256("abc") prefix.
        XCTAssertEqual(InstructionsDigest.sha12("abc"), "ba7816bf8f01")
    }

    func testCancelOnlyWhileAResponseIsActive() {
        XCTAssertTrue(ResponseCancelRule.sendCancel(responseActive: true))
        XCTAssertFalse(ResponseCancelRule.sendCancel(responseActive: false), "no response_cancel_not_active")
    }

    /// A14: `untilPauseReminderMinutes == 0` means never (the personal profile sets 0).
    func testReminderZeroIsOff() {
        var clock = MicWindowClock(mode: .untilPause, now: 0)
        clock.micOpened(at: 0)
        XCTAssertFalse(clock.reminderDue(now: 100_000, everyMinutes: 0))
        XCTAssertTrue(clock.reminderDue(now: 31 * 60, everyMinutes: 30))
    }

    func testPersonalProfileTurnsTheReminderOff() {
        var x = ExperienceSettings()
        x.personalUse = true
        x.personalProfileApplied = 0
        _ = PersonalProfile.applyIfNeeded(&x)
        XCTAssertEqual(x.untilPauseReminderMinutes, 0)
    }
}
