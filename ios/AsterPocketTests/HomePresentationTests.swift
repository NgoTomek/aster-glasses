// Home (UI_SPEC §6.7), lens loss wording (FIX_PLAN §4.2), the status line on the phone
// (requirement 4), the Live Activity controls (§6.12) and Settings copy (§6.10). Owner: U.
// Pure logic only (hostless bundle): nothing here proves how a screen looks or what the glasses do.

import XCTest

final class HomePresentationTests: XCTestCase {
    private func home(_ voice: VoiceState, _ edit: (inout NowInput) -> Void = { _ in }) -> HomePresentation {
        var i = NowInput(voice: voice)
        i.glassesConnected = true
        edit(&i)
        return HomePresentation.make(i)
    }

    // MARK: The §6.7 table, one row each

    func testListening() {
        let p = home(.listening)
        XCTAssertEqual(p.stateWord, "Listening")
        XCTAssertEqual(p.factLine, "Glasses connected \u{00B7} mic open")
        XCTAssertEqual(p.primary, .pauseMic)
        XCTAssertEqual(p.tone, .normal)
    }

    func testThinkingWordsKeepPauseMic() {
        for v in [VoiceState.hearing, .thinking, .working(topic: "x"), .speaking, .looking(topic: "x")] {
            let p = home(v)
            XCTAssertEqual(p.primary, .pauseMic, "\(v)")
            XCTAssertEqual(p.stateWord, v.stateWord?.text)
        }
    }

    func testMicOff() {
        let p = home(.paused(.userPinch))
        XCTAssertEqual(p.stateWord, "Mic off")
        XCTAssertEqual(p.factLine, "Glasses connected \u{00B7} mic paused")
        XCTAssertEqual(p.primary, .resumeMic)
        XCTAssertEqual(p.primary.title, "Turn mic back on")
        XCTAssertEqual(p.underPrimary, "The conversation continues on your glasses.")
        XCTAssertEqual(home(.standby).primary, .resumeMic)
    }

    func testOffWithGlassesConnected() {
        let p = home(.off)
        XCTAssertEqual(p.stateWord, "Off")
        XCTAssertEqual(p.factLine, "Glasses connected \u{00B7} no conversation")
        XCTAssertEqual(p.primary, .startOnGlasses)
        XCTAssertEqual(p.primary.title, "Start on glasses")
        XCTAssertEqual(p.underPrimary, "The conversation runs on your glasses. You can also start it there.")
        XCTAssertEqual(p.tone, .normal, "a plain Off stays ink")
    }

    func testNotPaired() {
        let p = home(.off) { $0.paired = false; $0.voiceReady = false }
        XCTAssertEqual(p.stateWord, "Not paired")
        XCTAssertEqual(p.factLine, "Pair on your glasses to start.")
        XCTAssertEqual(p.primary, .pairGlasses)
        let ended = home(.off) { $0.paired = false; $0.pairingExpired = true }
        XCTAssertEqual(ended.factLine, "This phone's pairing ended. Pair again on your glasses.")
    }

    func testGlassesLinkLost() {
        let p = home(.off) { $0.glassesConnected = false; $0.glassesLinkLost = true }
        XCTAssertEqual(p.stateWord, StateWord.reconnecting.text, "the shared word (LensCopy, owner L)")
        XCTAssertEqual(p.tone, .degraded)
        XCTAssertEqual(p.tone.glyph, "\u{25B3}")
        XCTAssertEqual(p.factLine, "Can't reach your glasses. Check they're on.")
        XCTAssertEqual(p.primary, .none)
        XCTAssertNil(p.primary.title, "no filled button when nothing is needed")
        XCTAssertNotNil(p.underPrimary)
    }

    func testPermissionRemovedInMetaAI() {
        let p = home(.off) { $0.metaAIAllowed = false }
        XCTAssertEqual(p.stateWord, "Off")
        XCTAssertEqual(p.tone, .failed)
        XCTAssertEqual(p.tone.glyph, "\u{2715}")
        XCTAssertEqual(p.factLine, "Aster isn't allowed in Meta AI anymore.")
        XCTAssertEqual(p.primary, .allowAgain)
        XCTAssertEqual(home(.off) { $0.metaAIAllowed = nil }.primary, .startOnGlasses, "unknown is not a claim")
    }

    func testMicrophonePermissionOffIsABrokenOffNotMicOff() {
        let p = home(.off) { $0.micDenied = true; $0.micMissing = true; $0.voiceReady = false }
        XCTAssertEqual(p.stateWord, "Off", "Mic off means only that the owner paused the mic")
        XCTAssertEqual(p.tone, .failed)
        XCTAssertEqual(p.factLine, "Microphone access is off for Aster in iOS Settings.")
        XCTAssertEqual(p.primary, .openSettings)
    }

    func testOfflineIsADeliberateTryAgain() {
        // Deviation from §6.7 "none": OFFLINE does not come back by itself in this build, so the
        // honest primary is a deliberate retry on the glasses' audio.
        let p = home(.offline)
        XCTAssertEqual(p.stateWord, "Offline")
        XCTAssertEqual(p.tone, .degraded)
        XCTAssertEqual(p.primary, .tryAgain)
        XCTAssertFalse(p.notes.contains { $0.id == "voice" }, "the state already says it")
    }

    func testUpdateNeeded() {
        let p = home(.off) { $0.compatibilityFix = "Update your glasses in Meta AI." }
        XCTAssertEqual(p.tone, .failed)
        XCTAssertEqual(p.factLine, "Update your glasses in Meta AI.")
        XCTAssertEqual(p.primary, .updateMetaAI)
    }

    func testConnectingStages() {
        XCTAssertEqual(home(.connecting).factLine, "Starting on your glasses\u{2026}")
        XCTAssertEqual(home(.connecting) { $0.connectStage = .stillConnecting }.factLine, "Still connecting\u{2026}")
        XCTAssertEqual(home(.connecting) { $0.connectStage = .retrying }.factLine,
                       "Voice service is slow. Trying again\u{2026}")
        XCTAssertEqual(home(.connecting).primary, .pauseMic, "Pause withdraws the Talk")
    }

    /// Patch M2 K8 (8ce8e89e: "Reconnecting" for 43 s on a first connect): a cold start that is taking
    /// long is still "Connecting" on the phone, with the connect stage's words.
    func testColdStartTakingLongSaysConnectingNotReconnecting() {
        let slow = home(.reconnecting(attempt: 1, of: 3)) { $0.connectStage = .stillConnecting }
        XCTAssertEqual(slow.factLine, "Still connecting\u{2026}")
        XCTAssertNotEqual(slow.tone, .degraded)
        var i = NowInput(voice: .reconnecting(attempt: 1, of: 3))
        i.connectStage = .retrying
        let now = NowPresentation.make(i)
        XCTAssertEqual(now.word, StateWord.connecting.text)
        XCTAssertNil(now.banners.first { $0.text.hasPrefix("Reconnecting") })
        // A real reconnect (no cold start running) still says so.
        XCTAssertEqual(home(.reconnecting(attempt: 1, of: 3)).tone, .degraded)
        XCTAssertEqual(NowPresentation.make(NowInput(voice: .reconnecting(attempt: 2, of: 3))).banners.first { $0.id == "voice" }?.text,
                       "Reconnecting \u{00B7} try 2 of 3 \u{00B7} nothing sent")
    }

    /// Patch M2 K5: a flapping link gets one plain phone line (never spoken).
    func testUnstableGlassesLinkBanner() {
        var i = NowInput(voice: .listening)
        i.glassesLinkUnstable = true
        let banner = NowPresentation.make(i).banners.first { $0.id == "glasses_link" }
        XCTAssertEqual(banner?.text, "Glasses Bluetooth unstable: fold and unfold them.")
        XCTAssertEqual(banner?.channel, .degraded)
        XCTAssertNil(NowPresentation.make(NowInput(voice: .listening)).banners.first { $0.id == "glasses_link" })
    }

    func testReconnectingVoiceKeepsPause() {
        let p = home(.reconnecting(attempt: 1, of: 3))
        XCTAssertEqual(p.primary, .pauseMic, "T1: an open mic always keeps its control")
        XCTAssertEqual(p.tone, .degraded)
    }

    // MARK: Lens line

    func testEveryLensCauseHasAPlainLineAndNoBareLensOff() {
        for cause in LensLossCause.allCases {
            let p = home(.listening) { $0.lens = .lost(.lensOff); $0.lensCause = cause }
            let line = try? XCTUnwrap(p.lensLine)
            XCTAssertNotNil(line, "\(cause)")
            XCTAssertNotEqual(line?.text, "Lens off. Voice continues.", "\(cause) says what happened")
            XCTAssertNotEqual(LensCauseCopy.word(cause), "lens off", "\(cause)")
        }
        XCTAssertEqual(home(.listening) { $0.lens = .lost(.lensOff); $0.lensCause = .glassesAppStuck }.lensLine?.action, .howToFix)
        XCTAssertEqual(home(.listening) { $0.lens = .lost(.lensOff); $0.lensCause = .reconnectPaused }.lensLine?.action,
                       .reconnectLens)
        XCTAssertEqual(home(.listening) { $0.lens = .lost(.lensOff); $0.lensCause = .glassesAppNotResponding }.lensLine?.text,
                       "Glasses display not responding. Voice continues. Retrying shortly.")
        XCTAssertEqual(home(.listening) { $0.lens = .lost(.lensOff); $0.lensCause = .glassesAppStuck }.lensLine?.text,
                       "Glasses display is stuck. Voice continues.")
    }

    func testFixPlanTableOnTheNowBanner() {
        let rows: [(LensLossCause, String, String)] = [
            (.glassesEnded, "lens reconnecting", "Lens reconnecting. Voice continues."),
            // Patch M2 K4: pausing rarely releases the glasses audio; the app brings the lens back itself.
            (.waitingForPause, "lens coming back", "Lens coming back\u{2026} Voice continues."),
            (.disconnected, "glasses disconnected", "Glasses disconnected. Aster reconnects when they're back."),
            (.glassesAppNotResponding, "lens not responding", "Glasses display not responding. Voice continues. Retrying shortly."),
            (.glassesAppStuck, "lens stuck", "Glasses display is stuck. Voice continues."),
            (.reconnectPaused, "lens paused",
             "Lens paused after several drops. Tap Reconnect lens, or end the conversation to bring it back."),
            (.displayDidNotStart, "lens didn't start", "Lens didn't start. It tries again when you next talk."),
        ]
        for (cause, word, banner) in rows {
            var i = NowInput(voice: .listening)
            i.glassesConnected = true
            i.lens = .lost(.lensOff)
            i.lensCause = cause
            let p = NowPresentation.make(i)
            XCTAssertTrue(p.detail.hasSuffix(word), "\(cause): \(p.detail)")
            XCTAssertEqual(p.banners.first { $0.id == "lens" }?.text, banner)
        }
    }

    func testStuckLensFixIsOfferedWithoutAConversationToo() {
        let p = home(.off) { $0.lensCause = .glassesAppStuck }
        XCTAssertEqual(p.lensLine?.action, .howToFix)
        XCTAssertNil(home(.off) { $0.lensCause = .glassesEnded }.lensLine, "nothing to do: no line at rest")
    }

    // MARK: Status line, privacy fact, discretion

    func testStatusLineIsTheLensWordsAndGoesAfterItsLinger() {
        let running = TaskStatusLine(id: "c1", kind: .search, phase: .running, topic: "trains", startedAt: 0, endedAt: nil)
        XCTAssertEqual(home(.listening) { $0.taskStatus = running }.statusLine, TaskStatusCopy.phoneText(running))
        let failed = TaskStatusLine(id: "c1", kind: .search, phase: .failed(retryable: true), topic: "trains", startedAt: 0,
                                    endedAt: 10)
        XCTAssertEqual(home(.listening) { $0.taskStatus = failed; $0.now = 11 }.statusLine, TaskStatusCopy.lensText(failed))
        XCTAssertNil(home(.listening) { $0.taskStatus = failed; $0.now = 10 + TaskStatusCopy.terminalLinger + 1 }.statusLine)
    }

    func testCameraFactNeedsEvidence() {
        let p = home(.listening)
        XCTAssertEqual(p.privacyFact, "Camera \u{2014}")
        XCTAssertFalse(p.privacyFact.contains("\u{25CB}"), "○ would claim the camera is off")
        XCTAssertEqual(p.privacyAccessibility, "Camera state unknown")
        XCTAssertFalse(p.privacyKnown)
        let looking = home(.looking(topic: "sign"))
        XCTAssertTrue(looking.privacyKnown)
        XCTAssertTrue(looking.privacyFact.contains("Camera on"))
        XCTAssertTrue(looking.showCancelLook)
    }

    func testNoAnswerContentOrBatteryOnHome() {
        let p = home(.listening) {
            $0.resultReadyTopic = "Trains to Leeds"
            $0.glassesBattery = 5
        }
        XCTAssertFalse(p.notes.contains { $0.id == "result" || $0.id == "battery" })
        let text = ([p.stateWord, p.factLine, p.statusLine, p.underPrimary, p.lensLine?.text]
                    + p.notes.map(\.text)).compactMap { $0 }.joined(separator: " ")
        XCTAssertFalse(text.contains("Leeds"))
        XCTAssertFalse(text.contains("%"))
    }

    func testRowsSayWhereDataLives() {
        let p = home(.off) { $0.savedNotesCount = 2; $0.historyDays = 7 }
        XCTAssertEqual(p.conversationsRowDetail, "On this phone \u{00B7} 7 days")
        XCTAssertEqual(p.notesRowDetail, "2 of 5 \u{00B7} On Aster's server")
        XCTAssertEqual(home(.off) { $0.historyDays = nil }.conversationsRowDetail, "History is off")
        XCTAssertEqual(home(.off) { $0.paired = false; $0.savedNotesCount = 2 }.notesRowDetail, "On Aster's server")
    }

    func testMemoryRowFollowsThePhoneVault() {
        let legacy = home(.off) { $0.savedNotesCount = 2 }
        XCTAssertEqual(legacy.notesRowTitle, "Saved notes")
        let vault = home(.off) { $0.savedNotesCount = 0; $0.vaultNotesCount = 1430 }
        XCTAssertEqual(vault.notesRowTitle, "Memory")
        XCTAssertEqual(vault.notesRowDetail, "1,430 things \u{00B7} On this phone")
        XCTAssertEqual(home(.off) { $0.vaultNotesCount = 0 }.notesRowDetail, "Nothing saved \u{00B7} On this phone")
    }

    func testMemoryRowNamesTheEncryptedBackupWhenItIsOn() {
        XCTAssertEqual(home(.off) { $0.vaultNotesCount = 3; $0.vaultBackedUp = true }.notesRowDetail,
                       "3 things \u{00B7} On this phone \u{00B7} encrypted backup")
        XCTAssertEqual(home(.off) { $0.vaultNotesCount = 3; $0.vaultBackedUp = false }.notesRowDetail,
                       "3 things \u{00B7} On this phone")
        XCTAssertEqual(home(.off) { $0.savedNotesCount = 2; $0.vaultBackedUp = true }.notesRowDetail,
                       "2 of 5 \u{00B7} On Aster's server", "the 5-note path ignores the vault backup")
    }

    func testAPendingUpdateOfferCarriesTheOlderNote() {
        let p = home(.listening) { $0.offerFact = "Gym locker 108"; $0.offerOldText = "Gym locker 214" }
        XCTAssertEqual(p.offerOldText, "Gym locker 214")
        XCTAssertNil(home(.listening) { $0.offerOldText = "Gym locker 214" }.offerOldText, "no offer, no update question")
    }

    func testOffTheRecordOnlyDuringAVaultConversation() {
        XCTAssertNil(home(.off) { $0.offRecordAvailable = true }.offRecord, "no conversation, no switch")
        XCTAssertNil(home(.listening).offRecord, "the 5-note path has no switch")
        XCTAssertEqual(home(.listening) { $0.offRecordAvailable = true }.offRecord, false)
        XCTAssertEqual(home(.listening) { $0.offRecordAvailable = true; $0.offRecord = true }.offRecord, true)
    }

    func testStopAndOfferStayReachable() {
        XCTAssertTrue(home(.speaking).showStop, "T4")
        XCTAssertTrue(home(.paused(.userPinch)) { $0.speakingWithMicClosed = true }.showStop)
        XCTAssertEqual(home(.listening) { $0.offerFact = "Locker 214" }.offerFact, "Locker 214")
    }

    func testQuietNoteCarriesOver() {
        XCTAssertEqual(home(.listening) { $0.quietRequested = true; $0.quietInEffect = true }.quietNote,
                       "Quiet: answers on the lens")
    }

    // MARK: Glasses only and banned words (UI_SPEC §4.1, FIX_PLAN §4.4)

    static let banned = ["account", "sign up", "log in", "companion", "claimed", "assistant access", "always listening",
                         "wake word", "phone's mic", "phone mic", "dat", "hfp", "token", "realtime", "error", "dwa", "sdk",
                         "upstream", "http"]

    static func assertClean(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let words = text.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init)
        let lower = text.lowercased()
        for w in banned {
            if w.contains(" ") || w.contains("'") {
                XCTAssertFalse(lower.contains(w), "\"\(text)\" uses \(w)", file: file, line: line)
            } else {
                XCTAssertFalse(words.contains(w), "\"\(text)\" uses \(w)", file: file, line: line)
            }
        }
        // A run of 3+ digits that is not a time ("09:12") reads like an internal code.
        let runs = text.split { !$0.isNumber }.filter { $0.count >= 3 }
        XCTAssertTrue(runs.isEmpty, "\"\(text)\" has a code-like number", file: file, line: line)
    }

    func testBannedWordsSweepOverHomeLensAndPrimaries() {
        let voices: [VoiceState] = [.off, .connecting, .listening, .hearing, .thinking, .working(topic: "x"), .speaking,
                                    .paused(.micLost), .paused(.call), .paused(.systemSession), .paused(.doff), .standby,
                                    .reconnecting(attempt: 1, of: 3), .offline, .ended(.thermal), .ended(.folded),
                                    .ended(.glassesStopped), .ended(.deviceError), .ended(.offlineGaveUp)]
        for v in voices {
            for cause in [nil] + LensLossCause.allCases.map(Optional.some) {
                for paired in [true, false] {
                    let p = home(v) {
                        $0.paired = paired
                        $0.lens = cause == nil ? .available : .lost(.lensOff)
                        $0.lensCause = cause
                    }
                    let all = [p.stateWord, p.factLine, p.underPrimary, p.lensLine?.text, p.lensLine?.actionTitle,
                               p.primary.title, p.privacyFact] + p.notes.map(\.text)
                    for t in all.compactMap({ $0 }) { Self.assertClean(t) }
                }
            }
        }
        for primary in HomePrimary.allCases {
            if let t = primary.title { Self.assertClean(t) }
            Self.assertClean(primary.hint)
            XCTAssertFalse(primary.hint.lowercased().contains("phone's mic"))
        }
        for s in LensFixCopy.steps + [LensFixCopy.intro] { Self.assertClean(s) }
    }

    func testEveryPrimaryActsOnTheGlasses() {
        // Glasses only: nothing on Home offers a phone talk or a hold-to-speak.
        for primary in HomePrimary.allCases {
            let t = (primary.title ?? "").lowercased()
            XCTAssertFalse(t == "talk" || t.contains("hold") || t.contains("phone"), "\(primary)")
        }
    }
}

final class LiveActivityControlsTests: XCTestCase {
    func testStateWordOnlyWithPauseResumeEnd() {
        XCTAssertEqual(LiveActivityPolicy.controls(voice: .listening), .pauseEnd)
        XCTAssertEqual(LiveActivityPolicy.controls(voice: .connecting), .pauseEnd)
        XCTAssertEqual(LiveActivityPolicy.controls(voice: .speaking), .pauseEnd)
        XCTAssertEqual(LiveActivityPolicy.controls(voice: .paused(.userPinch)), .resumeEnd)
        XCTAssertEqual(LiveActivityPolicy.controls(voice: .standby), .resumeEnd)
        XCTAssertEqual(LiveActivityPolicy.controls(voice: .offline), LiveActivityControls.none)
    }

    func testNoAnswerContentOnTheLockScreen() {
        let snap = LiveActivityPolicy.snapshot(voice: .paused(.userPinch), micRoute: "glasses mic", resultReadyTopic: "Trains",
                                               micOpenedAt: nil, untilPause: true, audioPaused: false)
        XCTAssertNil(snap?.resultReadyTopic, "a result's topic is answer content")
        XCTAssertEqual(snap?.controls, .resumeEnd)
    }
}

final class SettingsRedesignTests: XCTestCase {
    func testPreferredMicHasNoPhone() {
        XCTAssertEqual(SettingsCopy.micOptions, [.glasses, .earbuds])
        XCTAssertEqual(SettingsCopy.shownMic(.phone), .glasses, "an old stored phone choice shows as glasses")
        XCTAssertEqual(SettingsCopy.shownMic(.earbuds), .earbuds)
    }

    func testGlassesIdIsEvidenceOrADash() {
        XCTAssertEqual(SettingsCopy.glassesShortId(nil), "\u{2014}")
        XCTAssertEqual(SettingsCopy.glassesShortId(""), "\u{2014}")
        XCTAssertEqual(SettingsCopy.glassesShortId("1A2B-C3D4-E5F6-A41F"), "\u{2026}a41f")
    }

    func testDeveloperModeIsAHiddenEntry() {
        XCTAssertEqual(SettingsCopy.developerLongPressSeconds, 2)
        XCTAssertEqual(SettingsCopy.developerRows, ["Diagnostics", "Developer settings", "Probe", "Last on lens", "Device facts"])
        XCTAssertEqual(SettingsCopy.version("0.1.0", build: "1"), "Version 0.1.0 (1)")
        XCTAssertEqual(SettingsSection.pairing.title, "Glasses & pairing")
        XCTAssertEqual(SettingsSection.setup.title, "Help")
        for s in SettingsSection.allCases { XCTAssertEqual(s.title, s.title.prefix(1).uppercased() + s.title.dropFirst()) }
    }

    func testSettingsCopyIsClean() {
        for t in [SettingsCopy.openMetaAIDetail, SettingsCopy.forgetPairingMessage, SettingsCopy.developerConfirmMessage,
                  SettingsCopy.helpShareLogDetail, SettingsCopy.micStaysOpen, SettingsCopy.preferredMic] {
            HomePresentationTests.assertClean(t)
        }
    }
}

extension HomePresentationTests {
    // MARK: Review fixes

    /// One action, one place: with Pause mic as the primary, the open-mic reminder keeps its
    /// words but has no second Pause mic button.
    func testReminderHasNoSecondPauseMicButton() {
        let p = home(.listening) { $0.reminderDue = true; $0.reminderMinutes = 30 }
        XCTAssertEqual(p.primary, .pauseMic)
        let reminder = p.notes.first { $0.id == "reminder" }
        XCTAssertNotNil(reminder, "the reminder text stays")
        XCTAssertNil(reminder?.action)
        XCTAssertFalse(p.notes.contains { $0.action == .pause }, "no other Pause mic in the notes")
    }

    /// An Aster Pocket update is not done in Meta AI: the fact shows with no Update in Meta AI.
    func testAsterUpdateHasNoMetaAIButton() {
        let aster = home(.off) { $0.compatibilityFix = CompatibilityFixCopy.updateAster }
        XCTAssertEqual(aster.factLine, CompatibilityFixCopy.updateAster)
        XCTAssertEqual(aster.primary, HomePrimary.none)
        let glasses = home(.off) { $0.compatibilityFix = CompatibilityFixCopy.updateGlasses }
        XCTAssertEqual(glasses.primary, .updateMetaAI)
        var e = SetupEvidence()
        e.registered = true
        e.compatibilityFix = CompatibilityFixCopy.updateAster
        XCTAssertNil(SetupFlow.page(.connect, e, SetupFlowContext()).primary)
        e.compatibilityFix = CompatibilityFixCopy.updateGlassesApp
        XCTAssertEqual(SetupFlow.page(.connect, e, SetupFlowContext()).primary, .updateInMetaAI)
    }
}

extension HomePresentationTests {
    // MARK: Wave 2 cloud bridge (P9; design §1.8, §5.8)

    /// Home gains one row, `Jobs ›`, once a machine was ever paired or any job is on the phone; its lives-in line is
    /// HandsPresentation's. Nothing else on Home changes, so a phone that never paired a machine sees today's Home.
    func testJobsRowOnlyAfterPairingOrAJob() {
        XCTAssertNil(home(.off).jobsRow, "never paired and no job: no row")
        XCTAssertNil(home(.listening) { $0.hands.machine = .never }.jobsRow)
        XCTAssertNil(home(.off) { $0.hands.laneMissing = true }.jobsRow, "a server without the lane alone shows nothing")

        let paired = home(.off) { $0.hands.everPaired = true }
        XCTAssertEqual(paired.jobsRow, HandsHomeRow(title: "Jobs", livesIn: "All done"))
        var rest = paired
        rest.jobsRow = nil
        XCTAssertEqual(rest, home(.off), "the row is the only change on Home")

        let flights = HandsJob(jobId: "j_0a4d7c2e9b5f1368", no: 1, state: .running, kind: .prices, label: "Flights WAW",
                               understood: "LON → WAW · Mon 2 Nov", createdAt: Date(timeIntervalSince1970: 1_793_613_600),
                               limits: HandsKindLimits.of(.prices).limits)
        XCTAssertEqual(home(.listening) { $0.hands.jobs = [flights] }.jobsRow,
                       HandsHomeRow(title: "Jobs", livesIn: "1 running"), "a job on the phone shows the row unpaired")
        XCTAssertEqual(home(.off) { $0.hands.everPaired = true; $0.hands.halted = true }.jobsRow?.livesIn, "Machine stopped")
        XCTAssertEqual(home(.off) { $0.hands.everPaired = true; $0.hands.laneMissing = true }.jobsRow?.livesIn,
                       "Not on the server yet")
    }
}
