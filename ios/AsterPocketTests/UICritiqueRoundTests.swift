// Tests for the simulator-critique UI round (docs/screens/CRITIQUE-*.md, 2026-10-01).
// Pure logic only (hostless bundle). Nothing here exercises hardware or says how the lens looks.

import XCTest

final class SetupRequiredPathTests: XCTestCase {
    func testRequiredPathIsVoiceFirstThenGlassesAndNumbered() {
        // Fix round 2: the §10.2 rule 7 statement ("Know what Aster can't do") is required.
        XCTAssertEqual(SetupChecklist.requiredSteps,
                       [.pairAster, .microphone, .whatAsterCantDo, .metaAIInstalled, .allowInMetaAI, .glassesConnected])
        XCTAssertEqual(SetupChecklist.number(of: .pairAster), 1)
        XCTAssertEqual(SetupChecklist.number(of: .whatAsterCantDo), 3)
        XCTAssertEqual(SetupChecklist.number(of: .glassesConnected), 6)
        XCTAssertNil(SetupChecklist.number(of: .testLens), "optional tries are not numbered")
        XCTAssertEqual(SetupGroup.tryItOut.steps, [.testLens, .testVoice, .testStopping, .nearbyAnswers])
        XCTAssertFalse(SetupGroup.tryItOut.isRequired)
    }

    func testTitlesAreImperativeAndPlain() {
        for step in SetupStep.allCases {
            let t = step.title.lowercased()
            XCTAssertFalse(t.hasSuffix("installed") || t.hasSuffix("connected") || t.hasSuffix("access"),
                           "\(step) reads like a finished state: \(step.title)")
            XCTAssertFalse(t.contains("(optional)"), "the group header says optional")
        }
        XCTAssertFalse(SetupStep.allCases.contains { $0.instruction.lowercased().contains("account") })
    }

    func testProgressCountsRequiredStepsOnly() {
        var e = SetupEvidence()
        e.paired = true
        e.micGranted = true
        let rows = SetupChecklist.rows(e)
        XCTAssertEqual(SetupChecklist.requiredProgress(rows).done, 2)
        XCTAssertEqual(SetupChecklist.requiredProgress(rows).total, 6)
        XCTAssertEqual(SetupChecklist.progressLabel(rows), "2 of 6 done")
        e.metaAIInstalled = true; e.registered = true; e.glassesConnected = true
        XCTAssertFalse(SetupChecklist.requiredComplete(SetupChecklist.rows(e)), "the rule 7 statement is not read yet")
        e.cantDoAcknowledged = true
        let all = SetupChecklist.rows(e)
        XCTAssertTrue(SetupChecklist.requiredComplete(all))
        XCTAssertFalse(SetupChecklist.isComplete(all), "the optional tries are still open")
        XCTAssertEqual(SetupChecklist.progressLabel(all), "All 6 steps done")
    }

    func testOnlyOneLiveRowGetsTheFilledButtonAndPairingComesFirst() {
        let rows = SetupChecklist.rows(SetupEvidence())
        XCTAssertEqual(SetupChecklist.primaryLiveStep(rows), .pairAster, "voice first: pairing is the one primary")
        var e = SetupEvidence()
        e.paired = true
        e.micGranted = true
        XCTAssertEqual(SetupChecklist.primaryLiveStep(SetupChecklist.rows(e)), .whatAsterCantDo,
                       "the rule 7 statement comes before the glasses")
        e.cantDoAcknowledged = true
        XCTAssertEqual(SetupChecklist.primaryLiveStep(SetupChecklist.rows(e)), .metaAIInstalled)
    }

    func testExitButtonFollowsTheRequiredPath() {
        var e = SetupEvidence()
        XCTAssertEqual(SetupChecklist.exit(SetupChecklist.rows(e), voiceReady: false), .later)
        e.paired = true
        e.micGranted = true
        XCTAssertEqual(SetupChecklist.exit(SetupChecklist.rows(e), voiceReady: true), .voiceOnly)
        e.metaAIInstalled = true; e.registered = true; e.glassesConnected = true
        e.cantDoAcknowledged = true
        let exit = SetupChecklist.exit(SetupChecklist.rows(e), voiceReady: true)
        XCTAssertEqual(exit, .done)
        XCTAssertTrue(exit.isPrimary)
        XCTAssertFalse(SetupExit.later.isPrimary)
    }
}

final class PairingCopyTests: XCTestCase {
    func testCountdownIsMinutesAndSeconds() {
        XCTAssertEqual(PairingCopy.countdown(287), "4:47")
        XCTAssertEqual(PairingCopy.countdown(60), "1:00")
        XCTAssertEqual(PairingCopy.countdown(5), "0:05")
        XCTAssertEqual(PairingCopy.countdown(-3), "0:00")
        XCTAssertEqual(PairingCopy.codeChanges(48), "The code changes in 0:48")
    }

    func testThreeNumberedStepsPinchApproveOnTheGlasses() {
        let host = PairingCopy.host(PairingCopy.companionURL)
        XCTAssertEqual(host, "aster.example")
        XCTAssertEqual(PairingCopy.steps.count, 3)
        XCTAssertTrue(PairingCopy.steps[0].contains("on your lens"))
        XCTAssertEqual(PairingCopy.steps[2], "Pinch Approve on your glasses.")
        XCTAssertFalse(PairingCopy.steps.joined().contains("Approve on your iPhone"))
    }

    func testNoInternalOrAccountWords() {
        var all = [PairingCopy.notPaired, PairingCopy.keptUntil, PairingCopy.entered, PairingCopy.lensMissed,
                   PairingCopy.expired, PairingCopy.declined, PairingCopy.offline, PairingCopy.pairAgain, PairingCopy.failed,
                   PairingCopy.cantSeeBody] + PairingCopy.steps
        all.append(PairingCopy.pairedSince(Date(timeIntervalSince1970: 1_790_000_000)))
        for line in all {
            let l = line.lowercased()
            for word in ["account", "companion", "claimed", "assistant access", "token", "24 hours", "this phone's mic"] {
                XCTAssertFalse(l.contains(word), "\"\(line)\" uses \(word)")
            }
        }
    }

    func testPairedSinceClaimsNoExpiry() {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let text = PairingCopy.pairedSince(date, locale: Locale(identifier: "en_GB"), timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertTrue(text.hasPrefix("Paired since "))
        XCTAssertFalse(text.contains("until"))
    }
}

final class NowBlockerTests: XCTestCase {
    func testPairingIsTheBlockerBeforeTheMicAndGlassesAreNeverNamed() {
        var i = NowInput(voice: .off)
        i.voiceReady = false
        i.paired = false
        i.micMissing = true
        i.glassesConnected = false
        let p = NowPresentation.make(i)
        XCTAssertEqual(p.primary, .pair)
        // Glasses only (big round): pairing happens on the glasses, so the blocker names them.
        XCTAssertEqual(p.detail, "Pair on your glasses to start.")
        XCTAssertFalse(p.detail.contains("Talk to start"), "never tell the owner to press a button that won't work")
    }

    func testMicNotAskedYetAsksForIt() {
        var i = NowInput(voice: .off)
        i.voiceReady = false
        i.paired = true
        i.micMissing = true
        let p = NowPresentation.make(i)
        XCTAssertEqual(p.primary, .allowMicrophone)
        XCTAssertEqual(p.primary.title, "Allow microphone")
    }

    func testAnOpenMicAlwaysKeepsPause() {
        var i = NowInput(voice: .listening)
        i.voiceReady = false
        i.paired = false
        XCTAssertEqual(NowPresentation.make(i).primary, .pause, "T1: the open mic's control never moves")
    }

    func testReadyStateNamesGlassesOnlyWhenVoiceWorks() {
        var i = NowInput(voice: .off)
        i.glassesConnected = false
        let p = NowPresentation.make(i)
        XCTAssertEqual(p.primary, .talk)
        XCTAssertEqual(p.detail, "Ready to talk · glasses not connected")
    }
}

final class SettingsCopyTests: XCTestCase {
    func testDiagnosticsNeedsDeveloperMode() {
        XCTAssertFalse(SettingsCopy.sections(developerMode: false).contains(.diagnostics))
        XCTAssertTrue(SettingsCopy.sections(developerMode: true).contains(.diagnostics))
        XCTAssertTrue(SettingsCopy.sections(developerMode: false).contains(.developerMode), "the switch itself is always there")
        XCTAssertEqual(SettingsCopy.sections(developerMode: false).first, .pairing)
    }

    func testLensFooterDescribesTheShownValue() {
        XCTAssertTrue(SettingsCopy.lensPosition(.low).hasPrefix("Low"))
        XCTAssertTrue(SettingsCopy.lensPosition(.middle).hasPrefix("Middle"))
    }

    func testPrivacyCopyIsPlain() {
        let rows = PrivacyCopy.rows(AsterPrivacyConfig.facts(historyRetention: .d7), location: .off, memoryEnabled: true)
        let text = rows.flatMap { [$0.goesTo, $0.kept, $0.control] }.joined(separator: " ")
        XCTAssertFalse(text.contains("aster-api"), "no internal service names")
        XCTAssertFalse(text.contains("Realtime"), "no product names")
        XCTAssertTrue(text.contains("OpenAI"), "still says where the voice goes")
    }
}

final class LensPlateLayoutTests: XCTestCase {
    func testChecklistMatchesTheLensOrderAndWords() {
        let s = LensPlateLayout.strings(for: .checklist(current: "Rail card", next: "Umbrella", done: 2, total: 5))
        XCTAssertEqual(s, ["Rail card", "Then: Umbrella", "2 of 5 done"])
    }

    func testNonceAndSourcesUseTheLensWording() {
        XCTAssertEqual(LensPlateLayout.strings(for: .nonceTest(code: "K7")), ["Lens test K7", "Pinch to confirm"])
        XCTAssertEqual(LensPlateLayout.strings(for: .sources(domains: ["bbc.co.uk"], checkedAt: "14:02")).first,
                       "Sources · checked 14:02")
        XCTAssertEqual(LensPlateLayout.strings(for: .list(topic: "Shopping", page: "1 / 2", items: ["Milk"])),
                       ["Shopping", "1 / 2", "Milk"], "no bullets the lens doesn't draw")
    }

    func testComparePickIsTheOnlyFullBrightnessValueAndKeepsItsStar() {
        let lines = LensPlateLayout.lines(for: .compare(topic: "Trains", rows: [CompareRow(label: "07:40", value: "£32"),
                                                                                 CompareRow(label: "09:10", value: "£24")],
                                                        pick: 1, provenance: nil))
        XCTAssertEqual(lines[1].glyph, .starOutline)
        XCTAssertEqual(lines[1].trailing?.tone, .secondary)
        XCTAssertEqual(lines[2].glyph, .starFilled)
        XCTAssertEqual(lines[2].trailing?.tone, .primary)
    }

    func testMemoryFactIsBodyLikeTheLens() {
        let lines = LensPlateLayout.lines(for: .memory(header: .recalled, fact: "Locker 214", meta: nil))
        XCTAssertEqual(lines[1].main, LensPlateText("Locker 214", .body))
    }

    func testStackedStatusLineNeverCutsTheNote() {
        // Build A (STABILITY_SPEC §4.4): measured with the width table. v0 fits the line; the
        // conservative table moves the route note to its own row.
        XCTAssertEqual(LensPlateLayout.stackedStatusLine("Listening", note: "Phone mic", table: .v0), "Listening · Phone mic")
        XCTAssertNil(LensPlateLayout.stackedStatusLine("Listening", note: "Phone mic", table: .conservative))
        // Review fix (1 Oct): the privacy note keeps its own row instead of becoming "Audio stays…".
        XCTAssertNil(LensPlateLayout.stackedStatusLine("Retrying", note: "Audio stays on phone", quiet: true))
        XCTAssertNil(LensPlateLayout.stackedStatusLine("Retrying", note: "A very long route qualifier name"))
        if let line = LensPlateLayout.stackedStatusLine("Listening", note: "Phone mic", quiet: true) {
            XCTAssertTrue(LensWidthTable.current.fits(line, .body, in: LensWidthTable.noteWidth))
        }
    }

    func testCatalogueCoversTheFailedToolFrames() {
        #if DEBUG
        let ids = LensFrames.specCatalogue().map(\.id)
        XCTAssertTrue(ids.contains("problem:search_timeout"))
        XCTAssertTrue(ids.contains("problem:not_saved"))
        #endif
    }
}

// Fix round 2 (2026-10-01): the tries have their own track; rule 7 is never skipped on Now;
// banners never repeat the blocker's fix; developer overrides stay visible.
final class FixRound2Tests: XCTestCase {
    private func status(_ e: SetupEvidence, _ step: SetupStep) -> SetupRowStatus? {
        SetupChecklist.rows(e).first { $0.0 == step }?.1
    }

    func testVoiceOnlyOwnerCanRunTheTriesWithoutGlasses() {
        var e = SetupEvidence()
        e.paired = true
        e.micGranted = true
        // Meta AI missing: the glasses track is stuck on its first row.
        XCTAssertEqual(status(e, .metaAIInstalled), .active)
        XCTAssertEqual(status(e, .whatAsterCantDo), .active, "rule 7 is reachable without glasses")
        XCTAssertEqual(status(e, .testVoice), .pending, "tries wait for the voice track")
        e.cantDoAcknowledged = true
        XCTAssertEqual(status(e, .testVoice), .active)
        XCTAssertEqual(SetupChecklist.buttonTitle(step: .testVoice, status: .active, needsFirmwareUpdate: false,
                                                  needsAppUpdate: false, micDenied: false), "Start voice test")
        XCTAssertEqual(status(e, .testLens), .pending, "the lens test needs the glasses rows")
        XCTAssertEqual(status(e, .testStopping), .pending, "one live row per track")
        e.voiceHeard = true
        e.stopSilenceMs = 100
        XCTAssertEqual(status(e, .nearbyAnswers), .active)
    }

    func testLensTestIsLiveOnceGlassesAreDoneEvenBeforeVoice() {
        var e = SetupEvidence()
        e.metaAIInstalled = true; e.registered = true; e.glassesConnected = true
        XCTAssertEqual(status(e, .testLens), .active)
        XCTAssertEqual(status(e, .pairAster), .active)
        XCTAssertEqual(SetupChecklist.primaryLiveStep(SetupChecklist.rows(e)), .pairAster, "voice first on screen")
    }

    func testNowShowsGoodToKnowOnlyWhenVoiceWorksAndItWasNeverRead() {
        var i = NowInput()
        i.cantDoAcknowledged = false
        let ready = NowPresentation.make(i)
        XCTAssertEqual(ready.primary, .talk)
        XCTAssertEqual(ready.banners.first?.id, "good_to_know")
        XCTAssertEqual(ready.banners.first?.action, .goodToKnow)
        i.cantDoAcknowledged = true
        XCTAssertTrue(NowPresentation.make(i).banners.isEmpty)
        // Blocked by the microphone: the big button (through the sheet) is the one place.
        i.cantDoAcknowledged = false
        i.voiceReady = false
        i.micMissing = true
        let blocked = NowPresentation.make(i)
        XCTAssertEqual(blocked.primary, .allowMicrophone)
        XCTAssertFalse(blocked.banners.contains { $0.id == "good_to_know" })
    }

    func testStartFailureNoticeNeverRepeatsTheBlockersFix() {
        var i = NowInput()
        i.voiceReady = false
        i.micDenied = true
        i.micMissing = true
        i.notice = PhoneNotice(id: "start_failed:mic_permission", channel: .failed,
                               phoneText: "Aster can't use the microphone.", spoken: nil)
        var p = NowPresentation.make(i)
        XCTAssertEqual(p.primary, .openSystemSettings)
        XCTAssertFalse(p.banners.contains { $0.id.hasPrefix("notice:") }, "Open Settings is already the big button")
        i.micDenied = false
        p = NowPresentation.make(i)
        XCTAssertEqual(p.primary, .allowMicrophone)
        XCTAssertFalse(p.banners.contains { $0.id.hasPrefix("notice:") })

        i = NowInput()
        i.voiceReady = false
        i.paired = false
        i.notice = PhoneNotice(id: "start_failed:not_paired", channel: .failed, phoneText: "Pair this phone first.", spoken: nil)
        p = NowPresentation.make(i)
        XCTAssertEqual(p.primary, .pair)
        XCTAssertFalse(p.banners.contains { $0.id.hasPrefix("notice:") }, "Pair is already the big button")

        // A notice with a different fix still shows.
        i.notice = PhoneNotice(id: "start_failed:no_glasses_speech", channel: .degraded, phoneText: "No glasses speech.", spoken: nil)
        XCTAssertEqual(NowPresentation.make(i).banners.first?.action, .connectGlasses)
        // Not blocked: the notice keeps its own fix.
        i = NowInput()
        i.notice = PhoneNotice(id: "start_failed:not_paired", channel: .failed, phoneText: "Pair this phone first.", spoken: nil)
        XCTAssertEqual(NowPresentation.make(i).banners.first?.action, .pair)
    }

    func testDeveloperOverridesNote() {
        XCTAssertNil(SettingsCopy.developerOverridesNote([]))
        let note = SettingsCopy.developerOverridesNote(["Config C2", "custom server"])
        XCTAssertEqual(note, "Developer settings changed: Config C2, custom server. They still apply with Developer mode off.")
    }
}
