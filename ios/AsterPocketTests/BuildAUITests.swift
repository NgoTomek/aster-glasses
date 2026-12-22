// Build A phone UI (docs/BUILD_A_PLAN.md §5 package U). Owner: U.
// Pure logic only (hostless bundle): the Live Activity throttle and Recording state (A14), Home's
// voice memo line, the Memos list words, Settings › Personal, Developer › Lens stability and the
// generated "What leaves your phone" rows. Nothing here proves how a screen looks or what the
// glasses do.

import XCTest

final class BuildAUILiveActivityTests: XCTestCase {
    private func snap(_ voice: VoiceState) -> LiveActivitySnapshot {
        LiveActivityPolicy.snapshot(voice: voice, micRoute: "glasses mic", resultReadyTopic: nil, micOpenedAt: nil,
                                    untilPause: true, audioPaused: false)!
    }

    func testRecordingReplacesTheWordAndOffersStopOnly() {
        let since = Date(timeIntervalSince1970: 1_000)
        let s = LiveActivityPolicy.shown(snap(.thinking), recordingSince: since, quiet: false)
        XCTAssertEqual(s.stateWord, StateWord.recording.rawValue)
        XCTAssertEqual(s.stateText, StateWord.recording.text)
        XCTAssertTrue(s.micOpen, "the glasses mic is recording")
        XCTAssertEqual(s.controls, .stopMemo)
        XCTAssertEqual(s.recordingSince, since)
        XCTAssertNil(s.resultReadyTopic, "never answer content")
        XCTAssertEqual(LiveActivityControls.stopMemo.rawValue, "stopMemo", "the widget matches this string")
    }

    func testQuietFoldsWordsIntoPhases() {
        for v in [VoiceState.hearing, .thinking, .speaking] {
            let s = LiveActivityPolicy.shown(snap(v), recordingSince: nil, quiet: true)
            XCTAssertEqual(s.stateWord, StateWord.listening.rawValue, "\(v)")
            XCTAssertFalse(s.asterSpeaking)
        }
        XCTAssertEqual(LiveActivityPolicy.shown(snap(.working(topic: "Trains")), recordingSince: nil, quiet: true).stateWord,
                       StateWord.working.rawValue, "a task is its own phase")
        XCTAssertEqual(LiveActivityPolicy.shown(snap(.paused(.userPinch)), recordingSince: nil, quiet: true).stateWord,
                       StateWord.micOff.rawValue)
        XCTAssertEqual(LiveActivityPolicy.shown(snap(.thinking), recordingSince: nil, quiet: false).stateWord,
                       StateWord.thinking.rawValue, "without personal quiet nothing is folded")
        // Hearing -> Thinking -> Speaking -> Listening: one shown snapshot, so no update.
        let shown = [VoiceState.listening, .hearing, .thinking, .speaking, .listening].map {
            LiveActivityPolicy.shown(snap($0), recordingSince: nil, quiet: true)
        }
        XCTAssertEqual(Set(shown.map(\.stateWord)).count, 1)
    }

    func testUpdateDelayRules() {
        let listening = LiveActivityPolicy.shown(snap(.listening), recordingSince: nil, quiet: true)
        let working = LiveActivityPolicy.shown(snap(.working(topic: "Trains")), recordingSince: nil, quiet: true)
        let micOff = LiveActivityPolicy.shown(snap(.paused(.userPinch)), recordingSince: nil, quiet: true)
        let recording = LiveActivityPolicy.shown(snap(.listening), recordingSince: Date(), quiet: true)
        XCTAssertNil(LiveActivityPolicy.updateDelay(last: listening, next: listening, elapsed: 0, quiet: true, alert: false))
        XCTAssertEqual(LiveActivityPolicy.updateDelay(last: listening, next: listening, elapsed: 0, quiet: true, alert: true), 5)
        XCTAssertEqual(LiveActivityPolicy.updateDelay(last: nil, next: listening, elapsed: 0, quiet: true, alert: false), 0)
        XCTAssertEqual(LiveActivityPolicy.updateDelay(last: listening, next: working, elapsed: 1, quiet: true, alert: false), 4)
        XCTAssertEqual(LiveActivityPolicy.updateDelay(last: listening, next: working, elapsed: 6, quiet: true, alert: false), 0)
        XCTAssertEqual(LiveActivityPolicy.updateDelay(last: listening, next: micOff, elapsed: 1, quiet: true, alert: false), 4,
                       "closing is held (it over-states listening, the safe side)")
        XCTAssertEqual(LiveActivityPolicy.updateDelay(last: micOff, next: listening, elapsed: 1, quiet: true, alert: false), 0,
                       "the mic opening is never held back")
        XCTAssertEqual(LiveActivityPolicy.updateDelay(last: listening, next: recording, elapsed: 1, quiet: true, alert: false), 0,
                       "a memo starting is never held back")
        let d = LiveActivityPolicy.updateDelay(last: listening, next: working, elapsed: 0.2, quiet: false, alert: false)!
        XCTAssertEqual(d, 0.3, accuracy: 1e-9, "without quiet the old 0.5 s coalescing stays")
    }

    /// A14 measure: run 6 had 250 updates in 11 min. A minute of conversation churn (a state
    /// change every 700 ms, a search every 7 s) stays at or under 12 updates with personal quiet.
    /// (Each pause and resume still costs up to two: the mic opening is never held back.)
    func testChurnMinuteStaysUnderTwelveUpdates() {
        let cycle: [VoiceState] = [.listening, .hearing, .thinking, .speaking, .listening, .working(topic: "Trains"), .speaking,
                                   .listening, .hearing, .thinking]
        var lastSent: LiveActivitySnapshot?
        var lastSentAt = -100.0
        var pending: (snap: LiveActivitySnapshot, due: Double)?
        var sent = 0
        var t = 0.0
        var i = 0
        func send(_ s: LiveActivitySnapshot, at time: Double) {
            lastSent = s
            lastSentAt = time
            sent += 1
        }
        while t < 60 {
            if let p = pending, p.due <= t {
                send(p.snap, at: t)
                pending = nil
            }
            let next = LiveActivityPolicy.shown(snap(cycle[i % cycle.count]), recordingSince: nil, quiet: true)
            if let delay = LiveActivityPolicy.updateDelay(last: lastSent, next: next, elapsed: t - lastSentAt, quiet: true, alert: false) {
                if delay <= 0 { send(next, at: t); pending = nil } else { pending = (next, pending?.due ?? t + delay) }
            } else {
                pending = nil
            }
            t += 0.7
            i += 1
        }
        XCTAssertLessThanOrEqual(sent, 12, "sent \(sent) in a minute")
        XCTAssertGreaterThan(sent, 0)
    }

    func testWallClockFromMonotonic() {
        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertEqual(LiveActivityPolicy.wallClock(monotonicSince: 100, monotonicNow: 142, now: now),
                       now.addingTimeInterval(-42))
        XCTAssertEqual(LiveActivityPolicy.wallClock(monotonicSince: 200, monotonicNow: 142, now: now), now, "never in the future")
    }
}

final class BuildAUIMemoTests: XCTestCase {
    func testElapsedFormats() {
        XCTAssertEqual(MemoPhoneCopy.elapsed(0), "0:00")
        XCTAssertEqual(MemoPhoneCopy.elapsed(42.9), "0:42")
        XCTAssertEqual(MemoPhoneCopy.elapsed(725), "12:05")
        XCTAssertEqual(MemoPhoneCopy.elapsed(3723), "1:02:03")
        XCTAssertEqual(MemoPhoneCopy.elapsed(-5), "0:00")
        XCTAssertEqual(MemoPhoneCopy.spokenElapsed(42), "42 seconds")
        XCTAssertEqual(MemoPhoneCopy.spokenElapsed(61), "1 minute 1 second")
        XCTAssertEqual(MemoPhoneCopy.spokenElapsed(120), "2 minutes")
        XCTAssertEqual(MemoPhoneCopy.todoCount(0), "No to-dos")
        XCTAssertEqual(MemoPhoneCopy.todoCount(1), "1 to-do")
        XCTAssertEqual(MemoPhoneCopy.todoCount(3), "3 to-dos")
        XCTAssertEqual(MemoPhoneCopy.rowDetail(count: 0), "None yet")
        XCTAssertEqual(MemoPhoneCopy.rowDetail(count: 2), "2 memos")
    }

    func testHomeLinePerPhase() {
        XCTAssertNil(MemoPhoneCopy.homeLine(phase: .idle, changedAt: nil, now: 50, memosOn: true))
        let rec = MemoPhoneCopy.homeLine(phase: .recording(since: 8), changedAt: 8, now: 50, memosOn: true)!
        XCTAssertEqual(rec.text, "Recording \u{00B7} 0:42")
        XCTAssertTrue(rec.showStop)
        XCTAssertEqual(rec.accessibilityLabel, "Recording a voice memo, 42 seconds")
        XCTAssertNotNil(MemoPhoneCopy.homeLine(phase: .recording(since: 8), changedAt: 8, now: 50, memosOn: false),
                        "a running recording can always be stopped")
        XCTAssertEqual(MemoPhoneCopy.homeLine(phase: .processing, changedAt: 50, now: 51, memosOn: true)?.text, "Saving memo\u{2026}")
        let saved = MemoPhoneCopy.homeLine(phase: .saved(id: "m", todos: 2), changedAt: 50, now: 60, memosOn: true)!
        XCTAssertEqual(saved.text, "Memo saved \u{00B7} 2 to-dos")
        XCTAssertFalse(saved.showStop)
        XCTAssertEqual(MemoPhoneCopy.homeLine(phase: .saved(id: "m", todos: 0), changedAt: 50, now: 60, memosOn: true)?.text,
                       "Memo saved")
        XCTAssertNil(MemoPhoneCopy.homeLine(phase: .saved(id: "m", todos: 2), changedAt: 50, now: 81, memosOn: true),
                     "the saved line goes after 30 s")
        XCTAssertNil(MemoPhoneCopy.homeLine(phase: .saved(id: "m", todos: 2), changedAt: nil, now: 60, memosOn: true),
                     "unknown change time: no stale line")
        let failed = MemoPhoneCopy.homeLine(phase: .failed(code: "transcribe_failed"), changedAt: 50, now: 55, memosOn: true)!
        XCTAssertEqual(failed.text, "Memo not saved")
        XCTAssertEqual(failed.channel, .degraded)
        XCTAssertFalse(failed.text.contains("transcribe"), "codes stay in the logs")
    }

    func testHomePresentationCarriesTheMemoLine() {
        var i = NowInput(voice: .listening)
        i.memoPhase = .recording(since: 100)
        i.now = 161
        XCTAssertEqual(HomePresentation.make(i).memoLine?.text, "Recording \u{00B7} 1:01")
        i.memoPhase = .idle
        XCTAssertNil(HomePresentation.make(i).memoLine)
    }

    func testListRow() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/London")!
        cal.locale = Locale(identifier: "en_GB")
        let now = cal.date(from: DateComponents(year: 2026, month: 10, day: 1, hour: 18))!
        let created = cal.date(from: DateComponents(year: 2026, month: 10, day: 1, hour: 14, minute: 2))!
        let memo = VoiceMemo(id: "a", createdAt: created, durationSeconds: 161, title: "  Kitchen quote  ",
                             summary: "s", todos: ["x", "y", "z"], transcript: "t", levels: nil)
        let row = MemoPhoneCopy.row(memo, now: now, calendar: cal)
        XCTAssertEqual(row.title, "Kitchen quote")
        XCTAssertEqual(row.detail, "Today 14:02 \u{00B7} 2:41 \u{00B7} 3 to-dos")
        let untitled = VoiceMemo(id: "b", createdAt: created, durationSeconds: 5, title: " ", summary: "", todos: [],
                                 transcript: "", levels: nil)
        XCTAssertEqual(MemoPhoneCopy.row(untitled, now: now, calendar: cal).title, MemoPhoneCopy.untitled)
    }

    func testMemoCopyMakesNoRoomClaim() {
        let all = [MemoPhoneCopy.footer, MemoPhoneCopy.emptyLine, MemoPhoneCopy.deleteMessage, PersonalSettingsCopy.memos]
        for line in all {
            let l = line.lowercased()
            XCTAssertFalse(l.contains("everyone") || l.contains("whole room") || l.contains("meeting"), line)
            XCTAssertFalse(l.contains("on-device"), line)
        }
        XCTAssertTrue(MemoPhoneCopy.footer.contains("hasn\u{2019}t been measured"), "other voices: measured, never claimed")
    }
}

final class BuildAUISettingsTests: XCTestCase {
    func testCameraLookIsOneSwitchOverThreeKeys() {
        var x = ExperienceSettings()
        XCTAssertFalse(PersonalSettingsCopy.cameraLookOn(x), "shipping defaults: camera off")
        PersonalSettingsCopy.setCameraLook(&x, on: true)
        XCTAssertTrue(x.glassesCamera && x.flagGlassesCamera && x.cameraPersonalOverride)
        XCTAssertTrue(PersonalSettingsCopy.cameraLookOn(x))
        x.personalUse = false
        XCTAssertFalse(PersonalSettingsCopy.cameraLookOn(x), "the override needs Personal use")
        x.personalUse = true
        PersonalSettingsCopy.setCameraLook(&x, on: false)
        XCTAssertFalse(x.glassesCamera, "off means no look at all")
        XCTAssertFalse(PersonalSettingsCopy.cameraLookOn(x))
    }

    /// Review fix: Camera look off, then Reset developer settings: the camera stays off.
    func testDeveloperResetKeepsCameraLookOff() {
        var x = ExperienceSettings()
        x.personalUse = true
        PersonalSettingsCopy.setCameraLook(&x, on: true)
        PersonalSettingsCopy.setCameraLook(&x, on: false)
        PersonalSettingsCopy.restorePersonalDeveloperDefaults(&x)
        XCTAssertFalse(x.glassesCamera, "no camera:on for the next call")
        XCTAssertFalse(PersonalSettingsCopy.cameraLookOn(x))
        PersonalSettingsCopy.setCameraLook(&x, on: true)
        PersonalSettingsCopy.restorePersonalDeveloperDefaults(&x)
        XCTAssertTrue(x.glassesCamera && PersonalSettingsCopy.cameraLookOn(x), "an owner who keeps it on keeps it on")
    }

    func testCaptureLightIsClaimedOnlyWhenProven() {
        XCTAssertTrue(PersonalSettingsCopy.camera(captureLight: .proven).contains("capture light shows while Aster looks"))
        let unproven = PersonalSettingsCopy.camera(captureLight: .notRun)
        XCTAssertFalse(unproven.contains("light shows"))
        XCTAssertTrue(unproven.contains("hasn\u{2019}t been checked"))
        // Review fix: a refuted V2 says so (never "hasn't been checked").
        let refuted = PersonalSettingsCopy.camera(captureLight: .refuted)
        XCTAssertFalse(refuted.contains("hasn\u{2019}t been checked"))
        XCTAssertTrue(refuted.contains("did not show"))
        XCTAssertTrue(refuted.contains("stays off"))
    }

    func testSummaryCountsWhatIsInEffect() {
        var x = ExperienceSettings()
        XCTAssertEqual(PersonalSettingsCopy.summary(x), "3 on", "weather, quiet and memos default on; camera off")
        PersonalProfile.apply(to: &x)
        XCTAssertEqual(PersonalSettingsCopy.summary(x), "4 on")
        x.personalUse = false
        XCTAssertEqual(PersonalSettingsCopy.summary(x), "2 on", "camera and quiet need Personal use")
    }

    func testProfileChoicesAreNotDeveloperWarnings() {
        var x = ExperienceSettings()
        _ = PersonalProfile.applyIfNeeded(&x)
        let names = ["glasses camera flag", "city with quick search", "lens images", "reminder every 0 min", "Band Talk"]
        XCTAssertEqual(PersonalSettingsCopy.shownOverrides(names, x), ["Band Talk"])
        x.untilPauseReminderMinutes = 15
        XCTAssertEqual(PersonalSettingsCopy.shownOverrides(["reminder every 15 min"], x), ["reminder every 15 min"])
        x.personalUse = false
        XCTAssertEqual(PersonalSettingsCopy.shownOverrides(names, x), names, "without Personal use they are overrides again")
        XCTAssertEqual(PersonalSettingsCopy.shownOverrides(names, ExperienceSettings()), names,
                       "profile never applied: nothing is hidden")
    }

    func testLensStabilitySwitchesCoverEveryKillSwitch() {
        let keys = LensStabilityCopy.switches.map(\.key)
        let expected: [WritableKeyPath<ExperienceSettings, Bool>] = [
            \.flagSteadyLens, \.flagSpeakingHold, \.flagWorkSlot, \.flagCardFallback, \.useConservativeWidths,
            \.cardsUntilTopicChange, \.flagChoiceButtons, \.flagDefinitionImages,
        ]
        XCTAssertEqual(keys, expected)
        let d = ExperienceSettings()
        XCTAssertTrue(keys.allSatisfy { d[keyPath: $0] }, "all default on")
        XCTAssertEqual(Set(LensStabilityCopy.switches.map(\.title)).count, keys.count, "titles are unique (ForEach id)")
    }

    func testReminderZeroIsOff() {
        XCTAssertEqual(LensStabilityCopy.reminder(0), "Until-I-pause reminder: Off")
        XCTAssertEqual(LensStabilityCopy.reminder(30), "Until-I-pause reminder every 30 min")
    }
}

final class BuildAUIPrivacyTests: XCTestCase {
    private let facts = AsterPrivacyConfig.facts(historyRetention: .d7)

    func testRowsNameTheNewRecipients() {
        let personal = PrivacyPersonal(voiceMemos: true, weather: true, cameraLook: true, captureLight: .notRun,
                                       quickSearchPlace: true)
        let rows = PrivacyCopy.rows(facts, location: .cityOnly, memoryEnabled: true, personal: personal)
        XCTAssertEqual(rows.count, 10)
        let search = rows.first { $0.data == "Search queries" }!
        XCTAssertTrue(search.goesTo.contains("OpenAI and Google"))
        XCTAssertTrue(search.goesTo.contains("Anthropic only if Google is unavailable"))
        XCTAssertTrue(search.goesTo.contains("a longer look asks OpenAI and Anthropic"), "Build B longer look recipients")
        // S1023 fix backend-compat#1: the S1023 backend's Gemini 3.8 Flash backup of a dead Claude arm.
        XCTAssertTrue(search.goesTo.contains("Google only if Anthropic is unavailable or fails"), "S1023 longer look backup")
        XCTAssertTrue(search.goesTo.hasSuffix("with your city name"))
        let memo = rows.first { $0.data == "Voice memos" }!
        XCTAssertTrue(memo.goesTo.contains("OpenAI"))
        XCTAssertTrue(memo.goesTo.contains("keeps none of it"))
        XCTAssertTrue(memo.kept.contains("Encrypted on this phone"))
        XCTAssertTrue(memo.kept.contains(facts.openAIRetention))
        XCTAssertTrue(memo.when.hasPrefix("Only while you record"))
        let weather = rows.first { $0.data == "City for weather" }!
        XCTAssertTrue(weather.goesTo.contains("Open-Meteo"))
        XCTAssertTrue(weather.goesTo.contains("exact location stays on this phone"))
        XCTAssertEqual(weather.when, "During conversations (city name only)")
        XCTAssertTrue(rows.first { $0.data == "Camera" }!.when.contains("not checked on your glasses yet"))
        XCTAssertTrue(rows.first { $0.data.hasPrefix("Time zone") }!.when.contains("its weather"))
    }

    func testRowsFollowTheSwitches() {
        let rows = PrivacyCopy.rows(facts, location: .off, memoryEnabled: true,
                                    personal: PrivacyPersonal(voiceMemos: false, weather: true, quickSearchPlace: true))
        XCTAssertEqual(rows.first { $0.data == "Voice memos" }?.when, "Never (Voice memos are off)")
        XCTAssertTrue(rows.first { $0.data == "City for weather" }!.when.hasPrefix("Never"), "no city without City only")
        XCTAssertFalse(rows.first { $0.data == "Search queries" }!.goesTo.contains("city"), "no city without City only")
        XCTAssertFalse(rows.first { $0.data == "Camera" }!.when.contains("capture light"), "no light clause without camera look")
        let proven = PrivacyCopy.rows(facts, location: .off, memoryEnabled: true,
                                      personal: PrivacyPersonal(cameraLook: true, captureLight: .proven))
        XCTAssertTrue(proven.first { $0.data == "Camera" }!.when.hasSuffix("capture light shows while it looks"))
    }

    /// Review fix: the phone's direct requests to Wikipedia / Wikimedia are named while the pictures are on.
    func testDefinitionPicturesRowFollowsTheFlags() {
        let off = PrivacyCopy.rows(facts, location: .cityOnly, memoryEnabled: true, personal: PrivacyPersonal())
        XCTAssertNil(off.first { $0.data == "Definition pictures" })
        let on = PrivacyCopy.rows(facts, location: .cityOnly, memoryEnabled: true,
                                  personal: PrivacyPersonal(definitionPictures: true))
        let row = on.first { $0.data == "Definition pictures" }!
        XCTAssertTrue(row.goesTo.contains("Wikipedia"))
        XCTAssertTrue(row.goesTo.contains("Wikimedia"))
        XCTAssertTrue(row.goesTo.contains("from this phone"))
        XCTAssertEqual(row.kept, "Nothing kept by Aster")
        var x = ExperienceSettings()
        PersonalProfile.apply(to: &x)
        XCTAssertEqual(PrivacyPersonal(x, captureLight: .notRun).definitionPictures, x.flagDefinitionImages && x.flagLensImages)
        x.flagLensImages = false
        XCTAssertFalse(PrivacyPersonal(x, captureLight: .notRun).definitionPictures)
    }

    func testPersonalFromSettings() {
        var x = ExperienceSettings()
        PersonalProfile.apply(to: &x)
        let p = PrivacyPersonal(x, captureLight: .notRun)
        XCTAssertTrue(p.voiceMemos && p.weather && p.cameraLook && p.quickSearchPlace)
        XCTAssertFalse(PrivacyPersonal(ExperienceSettings(), captureLight: .notRun).cameraLook)
    }

    func testNewRowsArePlain() {
        let rows = PrivacyCopy.rows(facts, location: .cityOnly, memoryEnabled: true,
                                    personal: PrivacyPersonal(voiceMemos: true, weather: true, cameraLook: true))
        let text = rows.flatMap { [$0.data, $0.goesTo, $0.when, $0.kept, $0.control] }.joined(separator: " ")
        XCTAssertFalse(text.contains("aster-api"))
        XCTAssertFalse(text.lowercased().contains("on-device"))
        XCTAssertFalse(text.contains("http"))
    }

    /// Wave 2 fast answers FA1-7 (FA-D8's default, first half): the "Search queries" row also says when Fast answers
    /// sends a search, whatever the other switches. The recipients stay as they are: Exa and Brave join them with the
    /// Stage B write-up (FA-D8's second half), so neither is named yet.
    func testSearchQueriesRowNamesFastAnswers() {
        for (location, personal) in [(LocationMode.cityOnly, PrivacyPersonal(quickSearchPlace: true)),
                                     (.off, PrivacyPersonal())] {
            let rows = PrivacyCopy.rows(facts, location: location, memoryEnabled: true, personal: personal)
            let search = rows.first { $0.data == "Search queries" }!
            XCTAssertEqual(search.when, "When Aster searches, and with Fast answers when your question sounds like a lookup")
            XCTAssertFalse(search.goesTo.contains("Exa"), "Exa joins with Stage B")
            XCTAssertFalse(search.goesTo.contains("Brave"), "Brave joins with Stage B")
            HomePresentationTests.assertClean(search.when)
        }
    }
}

final class BuildAUICameraPermissionTests: XCTestCase {
    func testPermissionWordsMakeNoGuess() {
        XCTAssertEqual(PersonalSettingsCopy.cameraPermission(.granted), "Allowed")
        XCTAssertEqual(PersonalSettingsCopy.cameraPermission(.denied), "Not allowed")
        XCTAssertEqual(PersonalSettingsCopy.cameraPermission(.unknown), "Unknown")
    }
}

final class BuildAUICalibrationTests: XCTestCase {
    func testCalibrationLine() {
        XCTAssertEqual(LensStabilityCopy.calibration(nil), "Not measured")
        let c = LensCalibration(headingCpl: 20, bodyCpl: 26, metaCpl: 34, buttonMaxChars: 7, measuredAt: "2026-10-02")
        XCTAssertEqual(LensStabilityCopy.calibration(c), "Measured 2026-10-02")
    }
}
