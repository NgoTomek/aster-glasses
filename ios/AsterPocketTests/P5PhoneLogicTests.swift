// Spec-driven tests for the P5 pure phone logic (LENS_EXPERIENCE.md §11, §10.3, §6.4; plan D1).
// Owner: P5 (file added in P6's test folder at the coordinator's request; hostless bundle).
// Nothing here exercises hardware; constants tagged [HW Hn] are not validated by these tests.

import XCTest

final class SetupChecklistTests: XCTestCase {
    private func status(_ rows: [(SetupStep, SetupRowStatus)], _ step: SetupStep) -> SetupRowStatus? {
        rows.first { $0.0 == step }?.1
    }

    private var readyForTests: SetupEvidence {
        var e = SetupEvidence()
        e.metaAIInstalled = true
        e.registered = true
        e.glassesConnected = true
        e.paired = true
        e.micGranted = true
        return e
    }

    func testFreshEvidenceHasOneLiveRowPerTrack() {
        // The first row of the main list and the first voice row (pairing) are live; voice
        // never waits for the glasses rows (it works on the phone mic).
        let rows = SetupChecklist.rows(SetupEvidence())
        XCTAssertEqual(rows.map(\.0), SetupStep.allCases)
        XCTAssertEqual(rows[0].1, .active)
        XCTAssertEqual(status(rows, .pairAster), .active)
        XCTAssertEqual(status(rows, .microphone), .pending)
        let live = rows.filter { $0.1 == .active }.map(\.0)
        XCTAssertEqual(live, [.metaAIInstalled, .pairAster])
    }

    func testPairingIsLiveWhileGlassesAreDisconnected() {
        var e = SetupEvidence()
        e.metaAIInstalled = true
        e.registered = true
        e.glassesConnected = false
        let rows = SetupChecklist.rows(e)
        XCTAssertEqual(status(rows, .glassesConnected), .active)
        XCTAssertEqual(status(rows, .pairAster), .active, "re-pairing never waits for the glasses")
        e.paired = true
        XCTAssertEqual(status(SetupChecklist.rows(e), .microphone), .active)
        XCTAssertEqual(status(SetupChecklist.rows(e), .testLens), .pending)
    }

    func testImmediateFailureShowsItsFixAtOnce() {
        var e = readyForTests
        e.attempt = SetupAttempt(step: .testLens, startedAt: 100, failure: "The lens isn't attached. Connect your glasses first.")
        e.now = 100.5
        XCTAssertEqual(status(SetupChecklist.rows(e), .testLens),
                       .failed(fix: "The lens isn't attached. Connect your glasses first."))
    }

    func testButtonTitleNamesTheAction() {
        XCTAssertEqual(SetupChecklist.buttonTitle(step: .glassesConnected, status: .failed(fix: "x"), needsFirmwareUpdate: true,
                                                  needsAppUpdate: false, micDenied: false), "Update in Meta AI")
        XCTAssertEqual(SetupChecklist.buttonTitle(step: .microphone, status: .failed(fix: "x"), needsFirmwareUpdate: false,
                                                  needsAppUpdate: false, micDenied: true), "Open Settings")
        XCTAssertEqual(SetupChecklist.buttonTitle(step: .testVoice, status: .timedOut(advice: "x"), needsFirmwareUpdate: false,
                                                  needsAppUpdate: false, micDenied: false), "Try again")
        XCTAssertEqual(SetupChecklist.buttonTitle(step: .testLens, status: .checking, needsFirmwareUpdate: false,
                                                  needsAppUpdate: false, micDenied: false), "Send again")
        XCTAssertNil(SetupChecklist.buttonTitle(step: .testVoice, status: .checking, needsFirmwareUpdate: false,
                                                needsAppUpdate: false, micDenied: false))
        XCTAssertEqual(SetupChecklist.buttonTitle(step: .testVoice, status: .active, needsFirmwareUpdate: false,
                                                  needsAppUpdate: false, micDenied: false), "Start voice test")
        XCTAssertNil(SetupChecklist.buttonTitle(step: .pairAster, status: .active, needsFirmwareUpdate: false,
                                                needsAppUpdate: false, micDenied: false), "the pairing row has its own controls")
    }

    func testLiveRowIsFirstUnsettled() {
        let rows = SetupChecklist.rows(readyForTests)
        XCTAssertEqual(SetupChecklist.liveStep(rows), .testLens)
        XCTAssertEqual(status(rows, .testLens), .active)
        XCTAssertEqual(status(rows, .testVoice), .pending)
    }

    func testSentIsNeverEnoughForTheLensRow() {
        // Only the nonce click (lensNonceConfirmed) passes; an attempt in flight is "checking".
        var e = readyForTests
        e.attempt = SetupAttempt(step: .testLens, startedAt: 100)
        e.now = 105
        XCTAssertEqual(status(SetupChecklist.rows(e), .testLens), .checking)
        e.lensNonceConfirmed = true
        XCTAssertEqual(status(SetupChecklist.rows(e), .testLens), .passed(detail: "Confirmed on your lens"))
    }

    func testLensTestTimesOutWithExactAdvice() {
        var e = readyForTests
        e.attempt = SetupAttempt(step: .testLens, startedAt: 100)
        e.now = 100 + (SetupStep.testLens.timeoutSeconds ?? 0)
        guard case .timedOut(let advice)? = status(SetupChecklist.rows(e), .testLens) else { return XCTFail("expected timeout") }
        XCTAssertTrue(advice.contains("voice works without it"))
    }

    func testSkippedLensStaysAmberAndVoiceBecomesLive() {
        var e = readyForTests
        e.lensSkipped = true
        let rows = SetupChecklist.rows(e)
        XCTAssertEqual(status(rows, .testLens), .skipped)
        XCTAssertEqual(SetupChecklist.liveStep(rows), .testVoice)
    }

    func testCompatibilityTurnsGlassesRowRedWithFix() {
        var e = SetupEvidence()
        e.metaAIInstalled = true
        e.registered = true
        e.glassesConnected = true
        e.compatibilityFix = "Update your glasses in Meta AI."
        XCTAssertEqual(status(SetupChecklist.rows(e), .glassesConnected), .failed(fix: "Update your glasses in Meta AI."))
    }

    func testMicrophoneDeniedIsFailedWithFix() {
        var e = readyForTests
        e.micGranted = false
        e.micDenied = true
        guard case .failed? = status(SetupChecklist.rows(e), .microphone) else { return XCTFail("expected failed") }
    }

    func testVoiceAndStopDetails() {
        var e = readyForTests
        e.lensNonceConfirmed = true
        e.voiceHeard = true
        e.voiceLatencyMs = 1100
        e.stopSilenceMs = 210
        let rows = SetupChecklist.rows(e)
        XCTAssertEqual(status(rows, .testVoice), .passed(detail: "Heard · answered in 1.1 s"))
        // Plain words on the row; the milliseconds live in Diagnostics (critique round 2026-10-01).
        XCTAssertEqual(status(rows, .testStopping), .passed(detail: "Stopped, but slower than it should be"))
        e.stopSilenceMs = 120
        XCTAssertEqual(status(SetupChecklist.rows(e), .testStopping), .passed(detail: "Stopped quickly"))
    }

    func testLocationSkipCountsAsSettledAndCompletes() {
        var e = readyForTests
        e.lensSkipped = true
        e.voiceHeard = true
        e.stopSilenceMs = 100
        e.cantDoAcknowledged = true
        e.locationDecided = true
        e.locationAllowed = false
        let rows = SetupChecklist.rows(e)
        XCTAssertEqual(status(rows, .nearbyAnswers), .skipped)
        XCTAssertTrue(SetupChecklist.isComplete(rows))
        XCTAssertEqual(SetupChecklist.progress(rows).done, rows.count)
    }

    func testVoiceReadyNeedsPairingAndMicOnly() {
        var e = SetupEvidence()
        XCTAssertFalse(SetupChecklist.voiceReady(e))
        e.paired = true
        e.micGranted = true
        XCTAssertTrue(SetupChecklist.voiceReady(e), "the lens test never blocks voice (§11.6)")
    }
}

final class NowPresentationTests: XCTestCase {
    func testUntilPauseIsTheDefaultAndSaysSo() {
        XCTAssertEqual(ExperienceSettings().micWindow, .untilPause)
        var i = NowInput()
        i.voice = .listening
        i.glassesConnected = true
        i.lens = .available
        let p = NowPresentation.make(i)
        XCTAssertEqual(p.word, "Listening")
        XCTAssertEqual(p.primary, .pause)
        XCTAssertEqual(p.detail, "glasses mic · lens on")
        XCTAssertEqual(p.audioNote, "The mic stays open until you pause.")
        XCTAssertTrue(p.banners.isEmpty, "the default state shows no banner")
    }

    func testAudioPausedNoteOnlyInUntilPauseMode() {
        var i = NowInput()
        i.voice = .listening
        i.pausedOtherAudio = true
        XCTAssertEqual(NowPresentation.make(i).audioNote,
                       "Your audio is paused while the mic is open. It resumes when you pause.")
        i.micWindow = .s60
        XCTAssertNil(NowPresentation.make(i).audioNote)
    }

    func testWordMatchesLensRailWord() {
        for v in [VoiceState.hearing, .thinking, .working(topic: "x"), .speaking, .paused(.userPinch), .standby,
                  .reconnecting(attempt: 1, of: 3), .offline] {
            XCTAssertEqual(NowPresentation.make(NowInput(voice: v)).word, v.stateWord?.text)
        }
    }

    func testPrimaryAndStop() {
        XCTAssertEqual(NowPresentation.make(NowInput(voice: .off)).primary, .talk)
        XCTAssertEqual(NowPresentation.make(NowInput(voice: .standby)).primary, .talk)
        XCTAssertEqual(NowPresentation.make(NowInput(voice: .offline)).primary, .tryAgain)
        // Connecting: the same Pause the lens rail and the Live Activity offer (it withdraws the Talk).
        let connecting = NowPresentation.make(NowInput(voice: .connecting))
        XCTAssertEqual(connecting.word, StateWord.connecting.text, "the shared word (LensCopy, owner L)")
        XCTAssertNotEqual(connecting.word, StateWord.listening.text)
        XCTAssertEqual(connecting.primary, .pause)
        XCTAssertTrue(connecting.primaryEnabled)
        XCTAssertTrue(NowPresentation.make(NowInput(voice: .speaking)).showStop)
        XCTAssertFalse(NowPresentation.make(NowInput(voice: .listening)).showStop)
    }

    func testTheBigButtonFixesTheBlockerUntilVoiceReady() {
        // Critique round 2026-10-01: instead of a disabled Talk plus a generic banner, the big
        // button is the fix for the real blocker, and the detail line says what it is.
        var i = NowInput(voice: .off)
        i.voiceReady = false
        i.setupIncomplete = true
        i.paired = false
        let p = NowPresentation.make(i)
        XCTAssertEqual(p.primary, .pair)
        XCTAssertTrue(p.primaryEnabled)
        XCTAssertEqual(p.detail, "Pair on your glasses to start.")
        XCTAssertNil(p.hint, "one message, not three")
        XCTAssertFalse(p.banners.contains { $0.id == "setup" }, "the button already says it")
    }

    func testBannersOnlyForNonDefaultStatesWithChannels() {
        var i = NowInput(voice: .paused(.userPinch))
        XCTAssertTrue(NowPresentation.make(i).banners.isEmpty, "a chosen pause is not a problem")
        i.voice = .paused(.micLost)
        XCTAssertEqual(NowPresentation.make(i).banners.first?.channel, .degraded)
        i.voice = .offline
        XCTAssertEqual(NowPresentation.make(i).banners.first?.channel, .failed)
        i.voice = .ended(.glassesStopped)
        XCTAssertEqual(NowPresentation.make(i).banners.first?.text, "Ended from glasses.")
        i.voice = .listening
        i.lens = .lost(.callScreen)
        XCTAssertEqual(NowPresentation.make(i).banners.first?.channel, .degraded)
        i.lens = .hidden
        XCTAssertEqual(NowPresentation.make(i).banners.first?.action, .showLens)
    }

    func testBatteryBannerAtOrBelowThreshold() {
        var i = NowInput(voice: .listening)
        i.glassesBattery = NowPresentation.lowBatteryPercent + 1
        XCTAssertTrue(NowPresentation.make(i).banners.isEmpty)
        i.glassesBattery = NowPresentation.lowBatteryPercent
        XCTAssertEqual(NowPresentation.make(i).banners.first?.id, "battery")
    }

    func testConversationNoticeReplacesDerivedBannerAndIsDismissable() {
        var i = NowInput(voice: .offline)
        i.notice = PhoneNotice(id: "offline", channel: .failed, phoneText: "Can't reach Aster. Check phone signal.", spoken: nil)
        let banners = NowPresentation.make(i).banners
        XCTAssertEqual(banners.count, 1, "no duplicate of the derived offline banner")
        XCTAssertEqual(banners[0].action, .dismissNotice)
        XCTAssertEqual(banners[0].channel, .failed)
        i.voice = .listening
        i.notice = PhoneNotice(id: "forgot_conversation", channel: .info, phoneText: "Deleted from this phone.", spoken: nil)
        XCTAssertEqual(NowPresentation.make(i).banners.first?.channel, .status)
    }

    func testReminderOnlyWhileMicOpen() {
        var i = NowInput(voice: .listening)
        i.reminderDue = true
        XCTAssertEqual(NowPresentation.make(i).banners.first?.text, "Aster's mic has been open 30 min. Pause?")
        i.voice = .paused(.phone)
        XCTAssertTrue(NowPresentation.make(i).banners.isEmpty)
    }
}

final class LiveActivityPolicyTests: XCTestCase {
    func testLifecycleStartsOnFirstTalkAndEndsAtOffOrEnded() {
        XCTAssertEqual(LiveActivityPolicy.action(running: false, voice: .off), LiveActivityAction.none)
        XCTAssertEqual(LiveActivityPolicy.action(running: false, voice: .connecting), .start)
        XCTAssertEqual(LiveActivityPolicy.action(running: true, voice: .paused(.phone)), .update)
        XCTAssertEqual(LiveActivityPolicy.action(running: true, voice: .ended(.userPhone)), .end)
        XCTAssertEqual(LiveActivityPolicy.action(running: true, voice: .off), .end)
    }

    func testSnapshotUsesTheRailWordAndHidesMicTimerWhenClosed() {
        let opened = Date(timeIntervalSince1970: 1000)
        let open = LiveActivityPolicy.snapshot(voice: .listening, micRoute: "glasses mic", resultReadyTopic: nil,
                                               micOpenedAt: opened, untilPause: true, audioPaused: true)
        XCTAssertEqual(open?.stateText, "Listening")
        XCTAssertEqual(open?.micOpenedAt, opened)
        XCTAssertEqual(open?.audioPaused, true)
        let closed = LiveActivityPolicy.snapshot(voice: .standby, micRoute: "glasses mic", resultReadyTopic: "Trains",
                                                 micOpenedAt: opened, untilPause: true, audioPaused: true)
        XCTAssertEqual(closed?.stateText, "Mic off")
        XCTAssertEqual(closed?.micOpen, false)
        XCTAssertNil(closed?.micOpenedAt)
        XCTAssertEqual(closed?.audioPaused, false)
        XCTAssertNil(LiveActivityPolicy.snapshot(voice: .off, micRoute: "", resultReadyTopic: nil, micOpenedAt: nil,
                                                 untilPause: true, audioPaused: false))
    }
}

final class PhoneCopyTests: XCTestCase {
    func testPrivacyRowsAreGeneratedFromFacts() {
        let facts = AsterPrivacyConfig.facts(historyRetention: .d30)
        let rows = PrivacyCopy.rows(facts, location: .off, memoryEnabled: true)
        XCTAssertEqual(rows.count, 10, "camera (big round), voice memos and city for weather (Build A)")
        XCTAssertEqual(rows.first { $0.data == "Camera" }?.kept, "Photos aren't saved")
        XCTAssertEqual(rows.first { $0.data == "Transcripts" }?.kept, "30 days on this phone")
        XCTAssertTrue(rows.first { $0.data == "Your voice (audio)" }!.kept.contains(facts.openAIRetention))
        XCTAssertTrue(rows.first { $0.data == "Memory" }!.goesTo.hasPrefix(facts.memoryLocation))
        XCTAssertTrue(rows.first { $0.data.hasPrefix("Time zone") }!.when.contains("Location is off"))
        let off = PrivacyCopy.rows(AsterPrivacyConfig.facts(historyRetention: .off), location: .cityOnly, memoryEnabled: false)
        XCTAssertEqual(off.first { $0.data == "Transcripts" }?.kept, "Not kept (history off)")
        XCTAssertTrue(off.first { $0.data == "Memory" }!.when.contains("Memory is off"))
    }

    func testNoCopyClaimsOnDevice() {
        let all = PrivacyCopy.rows(AsterPrivacyConfig.facts(historyRetention: .d7), location: .cityOnly, memoryEnabled: true)
            .flatMap { [$0.data, $0.goesTo, $0.when, $0.kept, $0.control] }
            + SetupCopy.cantDoLines(noMicLight: .proven, micWindow: .untilPause)
            + SetupCopy.cantDoLines(noMicLight: .notRun, micWindow: .s60)
        XCTAssertFalse(all.contains { $0.lowercased().contains("on-device") })
    }

    func testBystanderClaimNeedsH14() {
        let unproven = SetupCopy.cantDoLines(noMicLight: .notRun, micWindow: .untilPause)
        XCTAssertFalse(unproven.joined().contains("have no microphone light"))
        let proven = SetupCopy.cantDoLines(noMicLight: .proven, micWindow: .untilPause)
        XCTAssertTrue(proven[0].hasPrefix("Your glasses have no microphone light."))
        XCTAssertTrue(unproven[1].contains("until you pause"), "D1(f): says the mic stays open until you pause")
        XCTAssertTrue(SetupCopy.cantDoLines(noMicLight: .notRun, micWindow: .s60)[1].contains("60 seconds"))
    }

    func testLatencyPercentiles() {
        XCTAssertNil(LatencyStats.summary([]))
        let values = (1...100).map(Double.init)
        let s = LatencyStats.summary(values, window: 100)
        XCTAssertEqual(s?.p50, 50)
        XCTAssertEqual(s?.p95, 95)
        XCTAssertEqual(LatencyStats.summary(values)?.count, 50, "last 50 turns")
    }

    func testDayLabels() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.locale = Locale(identifier: "en_GB")
        let now = Date(timeIntervalSince1970: 1_759_320_000)
        XCTAssertEqual(DayLabel.label(for: now, now: now, calendar: cal), "Today")
        XCTAssertEqual(DayLabel.label(for: now.addingTimeInterval(-86_400), now: now, calendar: cal), "Yesterday")
        XCTAssertEqual(DayLabel.memoryLabel(for: nil, now: now, calendar: cal), "Saved earlier")
        XCTAssertEqual(DayLabel.memoryLabel(for: now, now: now, calendar: cal), "today")
    }

    func testLedgerCoversEveryTestAndDecodesOldData() throws {
        var ledger = DeviceFactLedger()
        XCTAssertEqual(ledger.facts.map(\.test), HardwareTest.allCases)
        XCTAssertEqual(ledger.status(.h4), .notRun)
        ledger.set(DeviceFact(test: .h4, status: .proven, firmware: "x", datGlassesApp: nil, date: "2026-10-02", note: nil))
        let data = try JSONEncoder().encode(ledger)
        let back = try JSONDecoder().decode(DeviceFactLedger.self, from: data)
        XCTAssertEqual(back.status(.h4), .proven)
        let partial = try JSONDecoder().decode(DeviceFactLedger.self, from: Data(#"{"facts":[]}"#.utf8))
        XCTAssertEqual(partial.facts.count, HardwareTest.allCases.count)
    }
}

final class LensSelfTestTests: XCTestCase {
    func testPlanHasEightKindsWithConfirmButtonAndTruthfulRail() {
        let plan = LensSelfTestRun.plan(code: "K7")
        XCTAssertEqual(plan.count, 8)
        XCTAssertEqual(Set(plan.map(\.0.kind)).count, 8)
        for (item, frame) in plan {
            XCTAssertEqual(frame.rail?.primary, .confirmSeen)
            XCTAssertEqual(frame.rail?.word, .micOff, "no voice session runs during the self-test (T2)")
            XCTAssertEqual(item.frameId, frame.id)
            XCTAssertTrue(frame.id.hasPrefix("selftest:K7:"))
        }
    }

    func testOnlyConfirmedCountsAsPassed() {
        var run = LensSelfTestRun(items: LensSelfTestRun.plan(code: "A2").map(\.0))
        for i in run.items.indices { run.items[i].sent = true }
        run.finished = true
        XCTAssertEqual(run.summary, "sent 8 · confirmed 0")
        XCTAssertFalse(run.passed, "sent is not seen (PM 2)")
        for i in run.items.indices { run.items[i].confirmed = true }
        XCTAssertTrue(run.passed)
    }

    func testCodesAreShortAndReadable() {
        var g = SystemRandomNumberGenerator()
        for _ in 0..<50 {
            let code = LensSelfTestRun.makeCode(using: &g)
            XCTAssertEqual(code.count, 2)
            XCTAssertFalse(code.contains("O") || code.contains("0") || code.contains("1") || code.contains("I"))
        }
    }
}


final class FixRoundPhoneLogicTests: XCTestCase {
    func testStopIsOfferedWhileAsterSpeaksWithTheMicClosed() {
        var i = NowInput(voice: .paused(.userPinch))
        XCTAssertFalse(NowPresentation.make(i).showStop)
        i.speakingWithMicClosed = true
        let p = NowPresentation.make(i)
        XCTAssertTrue(p.showStop, "T4: one control always stops Aster talking")
        XCTAssertEqual(p.word, "Mic off", "the word stays truthful")
        XCTAssertEqual(p.primary, .talk)
    }

    func testStartFailureNoticesCarryTheirFix() {
        func banner(_ code: String) -> NowBanner? {
            var i = NowInput(voice: .off)
            i.notice = PhoneNotice(id: "start_failed:" + code, channel: .failed, phoneText: "x", spoken: nil)
            return NowPresentation.make(i).banners.first
        }
        XCTAssertEqual(banner("mic_permission")?.action, .openSystemSettings)
        XCTAssertEqual(banner("not_paired")?.action, .pair)
        XCTAssertEqual(banner("no_glasses_speech")?.action, .connectGlasses)
        XCTAssertEqual(banner("voice_too_soon")?.action, .dismissNotice)
    }

    func testMicDeniedOffersIOSSettingsAndSaysWhy() {
        var i = NowInput(voice: .off)
        i.voiceReady = false
        i.paired = true
        i.micDenied = true
        i.micMissing = true
        let p = NowPresentation.make(i)
        XCTAssertEqual(p.primary, .openSystemSettings)
        XCTAssertTrue(p.primaryEnabled)
        XCTAssertEqual(p.detail, "The microphone is off for Aster in iOS Settings.")
        XCTAssertNil(NowPresentation.make(NowInput(voice: .off)).disabledReason)
    }

    func testPairingEndedBannersWithoutA24HourExpiry() {
        // D5: no daily expiry, so no "re-pair soon" banner.
        let i = NowInput(voice: .off)
        XCTAssertFalse(NowPresentation.make(i).banners.contains { $0.id == "pairing_soon" })
        var j = NowInput(voice: .off)
        j.pairingExpired = true
        j.paired = false
        j.voiceReady = false
        j.setupIncomplete = true
        let p = NowPresentation.make(j)
        XCTAssertEqual(p.primary, .pairAgain, "the big button re-pairs")
        XCTAssertEqual(p.detail, "This phone's pairing ended. Pair again on your glasses.")
        XCTAssertFalse(p.banners.contains { $0.id == "setup" || $0.id == "pairing" }, "no second copy of the same message")
    }

    func testOfferFactPassesThroughExactly() {
        var i = NowInput(voice: .listening)
        i.offerFact = "Sam's flat is 4B"
        XCTAssertEqual(NowPresentation.make(i).offerFact, "Sam's flat is 4B")
    }

    func testLiveActivitySnapshotDefaultsDoNotOfferStop() {
        let snap = LiveActivityPolicy.snapshot(voice: .paused(.userPinch), micRoute: "glasses mic", resultReadyTopic: nil,
                                               micOpenedAt: nil, untilPause: true, audioPaused: false)
        XCTAssertEqual(snap?.asterSpeaking, false)
        XCTAssertEqual(snap?.talkOpensApp, false)
    }
}
