// Wave 2 leave-now L1 (docs/wave2/leave-now-design.md §8 with its critique A1, B1, C2, D1): the new ExperienceSettings
// keys. A stored settings blob from before leave-now decodes them with their defaults and every older key exactly as
// before; a round trip keeps every leave key under its persisted name. Synthetic values only. Nothing here is
// hardware-verified.

import XCTest

final class LeaveSettingsTests: XCTestCase {
    /// The persisted names of the 18 leave keys (renaming one would silently reset a stored value).
    static let leaveKeys: Set<String> = [
        "leaveNow", "leaveMode", "leaveWalkMaxMinutes", "leaveEarlyMinutes", "leaveHeadsUpMinutes", "leaveTfL",
        "leavePhoneAlert", "leavePhoneAlertSound", "leaveRemindAtLeaveTime", "leaveCampus", "leaveExcludedCalendarIds",
        "flagLeaveNow", "flagLeaveSearchShortcut", "flagLeaveIdleCards", "flagLeaveBackground", "flagLeaveWindowTracking",
        "flagLeaveLensReplacesAlert", "flagLeavePlatform",
    ]

    private func assertLeaveDefaults(_ x: ExperienceSettings, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(x.leaveNow, "Time to leave is on by default", file: file, line: line)
        XCTAssertEqual(x.leaveMode, .auto, file: file, line: line)
        XCTAssertEqual(x.leaveWalkMaxMinutes, 20, file: file, line: line)
        XCTAssertEqual(x.leaveEarlyMinutes, 5, file: file, line: line)
        XCTAssertEqual(x.leaveHeadsUpMinutes, 5, file: file, line: line)
        XCTAssertTrue(x.leaveTfL, "D12: TfL on (LN-1 confirms)", file: file, line: line)
        XCTAssertTrue(x.leavePhoneAlert, file: file, line: line)
        XCTAssertTrue(x.leavePhoneAlertSound, file: file, line: line)
        XCTAssertFalse(x.leaveRemindAtLeaveTime, "D1: no 'Leave now' / 'Running late' by default", file: file, line: line)
        XCTAssertNil(x.leaveCampus, file: file, line: line)
        XCTAssertEqual(x.leaveExcludedCalendarIds, [], file: file, line: line)
        XCTAssertTrue(x.flagLeaveNow, file: file, line: line)
        XCTAssertTrue(x.flagLeaveSearchShortcut, file: file, line: line)
        XCTAssertTrue(x.flagLeaveIdleCards, file: file, line: line)
        XCTAssertTrue(x.flagLeaveLensReplacesAlert, "A1: on, for the engaged case only", file: file, line: line)
        XCTAssertFalse(x.flagLeaveBackground, "B1: off until the LaunchCause guard and LN-H11", file: file, line: line)
        XCTAssertFalse(x.flagLeaveWindowTracking, "P2: off", file: file, line: line)
        XCTAssertFalse(x.flagLeavePlatform, "C2: off until LN-H8's daytime captures", file: file, line: line)
    }

    private func jsonObject(_ x: ExperienceSettings) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(x)) as? [String: Any])
    }

    func testOldSettingsBlobDecodesDefaults() throws {
        // 1. A short blob as an older build stored it.
        let short = try JSONDecoder().decode(ExperienceSettings.self,
                                             from: Data(#"{"historyRetention":"d30","personalUse":true,"strictMode":true}"#.utf8))
        assertLeaveDefaults(short)
        XCTAssertEqual(short.historyRetention, .d30)
        XCTAssertTrue(short.strictMode)

        // 2. A full blob: every pre-existing key present, 22 of them (from each settings group) set away from their
        //    defaults, and no leave key at all.
        var old = ExperienceSettings()
        old.micWindow = .s60
        old.strictMode = true
        old.warmTime = .m2
        old.showCards = false
        old.lensPosition = .middle
        old.quietMode = true
        old.historyRetention = .all
        old.memoryEnabled = false
        old.location = .cityOnly
        old.flagGlassesCamera = true
        old.lensCalibration = LensCalibration(headingCpl: 18, bodyCpl: 24, metaCpl: 32, buttonMaxChars: 9, measuredAt: "2026-10-01")
        old.flagTaskBoard = false
        old.lensDensity = .alwaysStill
        old.lensCalendar = false
        old.profileName = "Sam"
        old.profileCity = "London"
        old.profileHome = "Camden"
        old.flagMemoryImport = true
        old.flagCalendarVoice = false
        old.flagRecentContext = false
        old.conversationJournal = true
        old.journalMigrated = true
        var blob = try jsonObject(old)
        for key in Self.leaveKeys { blob.removeValue(forKey: key) }
        XCTAssertTrue(blob.keys.allSatisfy { !$0.lowercased().contains("leave") }, "the blob carries no leave key")
        let x = try JSONDecoder().decode(ExperienceSettings.self, from: JSONSerialization.data(withJSONObject: blob))
        assertLeaveDefaults(x)
        // Every pre-existing key decodes as before: with the leave keys at their defaults the value is the same.
        XCTAssertEqual(x, old)
    }

    func testEncodeDecodeRoundTripKeepsEveryLeaveKey() throws {
        var x = ExperienceSettings()
        x.leaveNow = false
        x.leaveMode = .transit
        x.leaveWalkMaxMinutes = 30
        x.leaveEarlyMinutes = 10
        x.leaveHeadsUpMinutes = 2
        x.leaveTfL = false
        x.leavePhoneAlert = false
        x.leavePhoneAlertSound = false
        x.leaveRemindAtLeaveTime = true
        x.leaveCampus = "Harland College London"
        x.leaveExcludedCalendarIds = ["cal-holidays", "cal-birthdays"]
        x.flagLeaveNow = false
        x.flagLeaveSearchShortcut = false
        x.flagLeaveIdleCards = false
        x.flagLeaveBackground = true
        x.flagLeaveWindowTracking = true
        x.flagLeaveLensReplacesAlert = false
        x.flagLeavePlatform = true

        let blob = try jsonObject(x)
        XCTAssertTrue(Self.leaveKeys.isSubset(of: Set(blob.keys)), "missing: \(Self.leaveKeys.subtracting(blob.keys).sorted())")
        XCTAssertEqual(blob["leaveMode"] as? String, "transit")
        XCTAssertEqual(blob["leaveCampus"] as? String, "Harland College London")
        XCTAssertEqual(blob["leaveExcludedCalendarIds"] as? [String], ["cal-holidays", "cal-birthdays"])

        let back = try JSONDecoder().decode(ExperienceSettings.self, from: JSONEncoder().encode(x))
        XCTAssertEqual(back, x)
        XCTAssertEqual(LeaveMode.allCases.map(\.rawValue), ["auto", "walk", "transit"])
        XCTAssertEqual(LeaveMode.allCases.map(\.title), ["Auto", "Walk", "Public transport"], "design §8: How you travel")
        // An unknown mode written by a later build falls back to the default instead of failing the whole blob.
        let later = try JSONDecoder().decode(ExperienceSettings.self, from: Data(#"{"leaveMode":"cycle","leaveTfL":false}"#.utf8))
        XCTAssertEqual(later.leaveMode, .auto)
        XCTAssertFalse(later.leaveTfL)
    }

    // MARK: - L11: Settings › Personal › Time to leave (design §6.11, §8; critique A5, B14, F3, G)

    private var iosRoot: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }

    func testSummaryCopy() {
        var x = ExperienceSettings()
        XCTAssertEqual(LeaveSettingsCopy.rowTitle, "Time to leave")
        XCTAssertEqual(LeaveSettingsCopy.summary(x), "On · walk ≤ 20 min · TfL", "the defaults: Auto, walk up to 20 min, TfL on")
        x.leaveMode = .walk
        XCTAssertEqual(LeaveSettingsCopy.summary(x), "On · walk")
        x.leaveMode = .transit
        XCTAssertEqual(LeaveSettingsCopy.summary(x), "On · public transport · TfL")
        x.leaveTfL = false
        XCTAssertEqual(LeaveSettingsCopy.summary(x), "On · public transport", "TfL off: Apple Maps only")
        x.leaveMode = .auto
        x.leaveWalkMaxMinutes = 30
        XCTAssertEqual(LeaveSettingsCopy.summary(x), "On · walk ≤ 30 min")
        x.leaveNow = false
        XCTAssertEqual(LeaveSettingsCopy.summary(x), "Off")
        var killed = ExperienceSettings()
        killed.flagLeaveNow = false
        XCTAssertEqual(LeaveSettingsCopy.summary(killed), "Off", "the developer switch off is off as well")
        // TfL's open-data terms ask for the attribution on the screen (critique G).
        XCTAssertEqual(LeaveSettingsCopy.attribution, "Powered by TfL Open Data")
    }

    /// LN-4 as built (landing, 26 Oct): a second card, and a second alert, come only when his line is disrupted or the
    /// leave time is 3 or more minutes earlier (the change follow-up, one per event). The footers say so instead of "one".
    /// The final check: "disrupted", as the change card comes for any TfL alert on a route line (a closure, a suspension
    /// or reduced service as much as a delay; LeavePushPolicy.alertSeverities).
    func testFootersSayWhenASecondCardComes() {
        let second = "a second only if your line is disrupted or you need to leave 3 or more minutes earlier"
        XCTAssertTrue(LeaveSettingsCopy.toggleFooter.contains("puts one card on the lens a few minutes before you need to go, and "
                                                              + second + "."), LeaveSettingsCopy.toggleFooter)
        XCTAssertTrue(LeaveSettingsCopy.alertFooter.hasPrefix("One Time Sensitive alert, and " + second + "."),
                      LeaveSettingsCopy.alertFooter)
        XCTAssertFalse(LeaveSettingsCopy.toggleFooter.contains("one alert"), LeaveSettingsCopy.toggleFooter)
    }

    /// The final check: the phone's alert comes unless he is clearly using the glasses (LN-5: only then does the card
    /// replace it), so it is not "instead"; and the timetable counts only while Memory is on (Memory off empties its
    /// reader, MemoryVault.lockDown).
    func testFootersSayWhenThePhoneAlertComesAndWhenTheTimetableCounts() {
        XCTAssertTrue(LeaveSettingsCopy.toggleFooter.contains(
            ". If the glasses aren\u{2019}t showing Aster, or you aren\u{2019}t using them, your phone gets the alert. "),
                      LeaveSettingsCopy.toggleFooter)
        XCTAssertFalse(LeaveSettingsCopy.toggleFooter.contains("instead"), LeaveSettingsCopy.toggleFooter)
        XCTAssertTrue(LeaveSettingsCopy.calendarsFooter.hasSuffix("; your timetable in Memory counts while Memory is on."),
                      LeaveSettingsCopy.calendarsFooter)
        XCTAssertFalse(LeaveSettingsCopy.calendarsFooter.contains("always"), LeaveSettingsCopy.calendarsFooter)
    }

    /// Wipe fixes round, item 4: the phone-alert switch says when the alert comes, in the footer's own words (LN-5: it comes
    /// unless he is clearly wearing and using the glasses), not only "when the glasses aren't showing Aster".
    func testThePhoneAlertSwitchSaysWhenTheAlertComes() {
        let when = "the glasses aren\u{2019}t showing Aster or you aren\u{2019}t using them"
        XCTAssertEqual(LeaveSettingsCopy.phoneAlertTitle, "Phone alert when " + when)
        // The footer's sentence names the same two cases.
        XCTAssertTrue(LeaveSettingsCopy.toggleFooter.contains("If " + when.replacingOccurrences(of: " or you", with: ", or you")
                                                              + ", your phone gets the alert."), LeaveSettingsCopy.toggleFooter)
    }

    func testPrivacyRowNamesAppleTfLAndTheEventPlace() {
        let facts = AsterPrivacyConfig.facts(historyRetention: .d7)
        // Shown only while Time to leave is on. The field is off in the struct, so the 10-row pins hold; the screen's
        // builder (WhatLeavesView) sets it from the live settings (schedule.json's convention).
        XCTAssertFalse(PrivacyPersonal().leaveNow)
        XCTAssertFalse(PrivacyPersonal(ExperienceSettings(), captureLight: .notRun).leaveNow)
        let off = PrivacyCopy.rows(facts, location: .cityOnly, memoryEnabled: true, personal: PrivacyPersonal())
        XCTAssertEqual(off.count, 10)
        XCTAssertFalse(off.contains(PrivacyCopy.leaveNowRow))
        var on = PrivacyPersonal()
        on.leaveNow = true
        let rows = PrivacyCopy.rows(facts, location: .cityOnly, memoryEnabled: true, personal: on)
        XCTAssertEqual(rows.count, 11)
        XCTAssertEqual(rows.last, PrivacyCopy.leaveNowRow, "appended after the earlier rows, in landing order")

        let row = PrivacyCopy.leaveNowRow
        XCTAssertEqual(row.data, "Your location (Time to leave)")
        // His location goes to Apple Maps, and rounded to about 100 m to TfL (design §6.11).
        XCTAssertTrue(row.goesTo.hasPrefix("Apple Maps, from this phone, to work out walking and transit times"), row.goesTo)
        XCTAssertTrue(row.goesTo.contains("with TfL on, rounded to about 100 m, to TfL"), row.goesTo)
        // Critique A5: TfL and Apple also get both ends of the trip.
        XCTAssertTrue(row.goesTo.contains("TfL and Apple also get the place of your next event and when you need to be there"),
                      row.goesTo)
        // Never Aster's server; the model gets the leave time, the event and the travel time, not where he is.
        XCTAssertTrue(row.goesTo.contains("Never to Aster\u{2019}s server"), row.goesTo)
        XCTAssertTrue(row.goesTo.contains("not where you are"), row.goesTo)
        XCTAssertTrue(row.when.contains("about 4 hours before"), row.when)
        XCTAssertTrue(row.kept.contains("Your location isn\u{2019}t stored"), row.kept)
        XCTAssertTrue(row.kept.contains("kept on this phone for 30 days"), row.kept)
        XCTAssertTrue(row.control.contains("Settings \u{203A} Personal \u{203A} Time to leave"), row.control)
        XCTAssertTrue(row.control.contains("iOS Settings \u{203A} Location"), row.control)
        // The numbers are the feature's own: 3 decimals (about 100 m), the 4 h lookahead, the 30-day place cache.
        XCTAssertEqual(LeaveTiming.originDecimals, 3)
        XCTAssertEqual(LeaveTiming.lookahead, 4 * 3600)
        XCTAssertEqual(LeaveTiming.placeCacheDays, 30)
        // Plain, like the other rows: no internal service name, no URL, no "on-device".
        let text = [row.data, row.goesTo, row.when, row.kept, row.control].joined(separator: " ")
        XCTAssertFalse(text.contains("aster-api"))
        XCTAssertFalse(text.contains("http"))
        XCTAssertFalse(text.lowercased().contains("on-device"))
    }

    func testInfoPlistHasTheLocationStringsAndNoNewBackgroundMode() throws {
        let data = try Data(contentsOf: iosRoot.appendingPathComponent("AsterPocket/Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        // When In Use: Nearby answers' city as before, and now Time to leave's travel time.
        let whenInUse = try XCTUnwrap(plist["NSLocationWhenInUseUsageDescription"] as? String)
        for words in ["Nearby answers", "city", "Time to leave", "Apple Maps", "TfL"] {
            XCTAssertTrue(whenInUse.contains(words), "\(words): \(whenInUse)")
        }
        // Always (design §6.10, founder decision LN-2): asked with the app in front, after When In Use.
        let always = try XCTUnwrap(plist["NSLocationAlwaysAndWhenInUseUsageDescription"] as? String)
        for words in ["Time to leave", "never goes to Aster's server"] {
            XCTAssertTrue(always.contains(words), "\(words): \(always)")
        }
        // Critique G: precise off offers temporary full accuracy, under the purpose key LeaveLocation asks with.
        let temporary = try XCTUnwrap(plist["NSLocationTemporaryUsageDescriptionDictionary"] as? [String: String])
        XCTAssertEqual(Set(temporary.keys), ["LeaveNow"])
        XCTAssertTrue(temporary["LeaveNow"]?.contains("walking time") ?? false, "\(temporary)")
        let location = try String(contentsOf: iosRoot.appendingPathComponent("AsterPocket/LeaveNow/LeaveLocation.swift"),
                                  encoding: .utf8)
        XCTAssertTrue(location.contains("static let precisePurposeKey = \"LeaveNow\""))
        // No new background mode: no fetch (critique F2 deferred BGAppRefresh) and no location (window tracking is P2), and
        // no leave refresh task.
        XCTAssertEqual(plist["UIBackgroundModes"] as? [String],
                       ["audio", "bluetooth-central", "bluetooth-peripheral", "external-accessory", "processing"])
        XCTAssertEqual(plist["BGTaskSchedulerPermittedIdentifiers"] as? [String], ["app.aster.pocket.maintenance"])
    }

    func testStatusRowsOfferOnlyWhatHelps() {
        typealias C = LeaveSettingsCopy
        // Location (design §8 status section, §6.10).
        XCTAssertEqual(C.locationRow(auth: .always, precise: true, alwaysAsked: true),
                       LeaveStatusRow(title: "Location", value: "Always · Precise", ok: true, actions: []))
        let whileUsing = C.locationRow(auth: .whenInUse, precise: true, alwaysAsked: false)
        XCTAssertEqual(whileUsing.value, "While using: alerts may use an older travel time")
        XCTAssertFalse(whileUsing.ok)
        XCTAssertEqual(whileUsing.actions, [.allowAlways])
        XCTAssertEqual(C.locationRow(auth: .whenInUse, precise: true, alwaysAsked: true).actions, [.openSettings],
                       "iOS shows the Always upgrade once; after that only iOS Settings can change it")
        // Critique G: precise off offers the one-time full accuracy before iOS Settings.
        let precise = C.locationRow(auth: .whenInUse, precise: false, alwaysAsked: false)
        XCTAssertEqual(precise.value, "Precise off")
        XCTAssertEqual(precise.actions, [.allowPreciseOnce, .openSettings])
        XCTAssertEqual(C.locationRow(auth: .always, precise: false, alwaysAsked: true).actions, [.allowPreciseOnce, .openSettings])
        XCTAssertEqual(C.locationRow(auth: .notDetermined, precise: false, alwaysAsked: false),
                       LeaveStatusRow(title: "Location", value: "Not asked yet", ok: false, actions: [.allowLocation]))
        XCTAssertEqual(C.locationRow(auth: .denied, precise: false, alwaysAsked: false),
                       LeaveStatusRow(title: "Location", value: "Off", ok: false, actions: [.openSettings]))
        XCTAssertEqual(C.locationRow(auth: .restricted, precise: false, alwaysAsked: false).value, "Off")
        // Calendar: read through UpcomingSource's store (critique B14); asked like the calendar card asks.
        XCTAssertEqual(C.calendarRow(.full), LeaveStatusRow(title: "Calendar", value: "Allowed", ok: true, actions: []))
        XCTAssertEqual(C.calendarRow(.undetermined).actions, [.allowCalendar])
        XCTAssertEqual(C.calendarRow(.denied), LeaveStatusRow(title: "Calendar", value: "Not allowed", ok: false, actions: [.openSettings]))
        XCTAssertEqual(C.calendarRow(.writeOnly).value, "Not allowed")
        XCTAssertEqual(C.calendarRow(.restricted).value, "Not allowed")
        // Notifications.
        XCTAssertEqual(C.notificationsRow(.allowed(timeSensitive: true)),
                       LeaveStatusRow(title: "Notifications", value: "Allowed · Time Sensitive", ok: true, actions: []))
        let quiet = C.notificationsRow(.allowed(timeSensitive: false))
        XCTAssertEqual(quiet.value, "Allowed, not Time Sensitive")
        XCTAssertEqual(quiet.actions, [.openSettings])
        XCTAssertEqual(C.notificationsRow(.denied), LeaveStatusRow(title: "Notifications", value: "Off", ok: false, actions: [.openSettings]))
        XCTAssertEqual(C.notificationsRow(.notDetermined).actions, [.allowNotifications])
        XCTAssertEqual(C.notificationsRow(nil).actions, [], "not read yet")
        // Every action has its own button words.
        XCTAssertEqual(Set(LeaveStatusAction.allCases.map(C.actionTitle)).count, LeaveStatusAction.allCases.count)
        XCTAssertEqual(C.actionTitle(.openSettings), "Open iOS Settings")
        XCTAssertEqual(C.actionTitle(.allowAlways), "Allow always")
        // The next line (design §8).
        var s = LeaveStatusSnapshot()
        XCTAssertEqual(C.nextLine(s), "Time to leave is off")
        s.active = true
        XCTAssertEqual(C.nextLine(s), "Not checked yet")
        s.evaluatedAt = Date(timeIntervalSince1970: 1_793_000_000)
        XCTAssertEqual(C.nextLine(s), LeaveShell.nothingAhead)
        s.next = "10:00 ML lecture · leave 09:41 · 14 min walk · checked 09:35"
        XCTAssertEqual(C.nextLine(s), "10:00 ML lecture · leave 09:41 · 14 min walk · checked 09:35")
    }

    func testCalendarChoicesLeaveOutBirthdaysAndHolidays() {
        // Critique B14: every calendar except Birthdays and holiday subscriptions; a timetable subscription stays in.
        let calendars = [
            LeaveCalendarInfo(id: "c-work", title: "Work", isBirthday: false, isSubscribed: false),
            LeaveCalendarInfo(id: "c-bday", title: "Birthdays", isBirthday: true, isSubscribed: false),
            LeaveCalendarInfo(id: "c-hol", title: "UK Holidays", isBirthday: false, isSubscribed: true),
            LeaveCalendarInfo(id: "c-ics", title: "Lecture timetable", isBirthday: false, isSubscribed: true),
            LeaveCalendarInfo(id: "c-home", title: "home", isBirthday: false, isSubscribed: false),
        ]
        let choices = LeaveSettingsCopy.calendarChoices(calendars, excluded: ["c-home"])
        XCTAssertEqual(choices.map(\.id), ["c-home", "c-ics", "c-work"], "sorted by title; birthdays and holidays left out")
        XCTAssertEqual(choices.map(\.included), [false, true, true])
        // Switching one off adds it once; switching it on again removes it.
        XCTAssertEqual(LeaveSettingsCopy.excluded(["c-home"], id: "c-work", included: false), ["c-home", "c-work"])
        XCTAssertEqual(LeaveSettingsCopy.excluded(["c-home"], id: "c-home", included: false), ["c-home"])
        XCTAssertEqual(LeaveSettingsCopy.excluded(["c-home", "c-work"], id: "c-home", included: true), ["c-work"])
    }

    /// L11 review: Developer › Leave-now's settings count as developer settings. Settings' one-line note names the ones
    /// changed (Developer mode only hides them, it never resets them), and Reset developer settings puts them back. His own
    /// Time to leave settings are neither listed nor reset.
    func testLeaveDeveloperSettingsCountAsDeveloperOverrides() {
        let d = ExperienceSettings()
        XCTAssertEqual(LeaveSettingsCopy.developerOverrides(d), [])
        // His own settings (Settings › Time to leave) are not developer overrides.
        var x = d
        x.leaveNow = false
        x.leaveMode = .walk
        x.leaveTfL = false
        x.leaveEarlyMinutes = 10
        x.leaveCampus = "Strand Campus"
        x.leaveExcludedCalendarIds = ["c-work"]
        x.leavePhoneAlert = false
        x.leavePhoneAlertSound = false
        let own = x
        XCTAssertEqual(LeaveSettingsCopy.developerOverrides(x), [])
        // Developer › Leave-now's switches, Heads-up and Walk up to, and the leave flags that have no switch yet.
        x.flagLeaveNow = false
        x.flagLeaveSearchShortcut = false
        x.flagLeaveLensReplacesAlert = false
        x.leaveRemindAtLeaveTime = true
        x.flagLeaveIdleCards = false
        x.flagLeaveBackground = true
        x.flagLeaveWindowTracking = true
        x.flagLeavePlatform = true
        x.leaveHeadsUpMinutes = 10
        x.leaveWalkMaxMinutes = 30
        let names = LeaveSettingsCopy.developerOverrides(x)
        XCTAssertEqual(names, ["leave developer switch off", "leave search shortcut off", "lens card replaces leave alert off",
                               "leave reminder at leave time on", "leave resting cards off", "leave background checks on",
                               "leave window tracking on", "leave platforms on", "leave heads-up 10 min", "leave walk up to 30 min"])
        // One alone is listed alone.
        var one = d
        one.leaveHeadsUpMinutes = 2
        XCTAssertEqual(LeaveSettingsCopy.developerOverrides(one), ["leave heads-up 2 min"])
        // Settings shows them, Personal use or not (none is a setting the personal profile makes).
        var personal = x
        personal.personalUse = true
        XCTAssertEqual(PersonalSettingsCopy.shownOverrides(names, personal), names)
        XCTAssertTrue(SettingsCopy.developerOverridesNote(names)?.contains("leave search shortcut off, ") == true)
        // Reset: those go back to their defaults, and his own stay as he set them.
        LeaveSettingsCopy.resetDeveloper(&x)
        XCTAssertEqual(x, own)
        XCTAssertEqual(LeaveSettingsCopy.developerOverrides(x), [])
    }

    func testDeveloperAndDiagnosticsCopyCarryCodesOnly() {
        // The TfL key (Developer › Leave-now, founder decision LN-7): blank removes it, a malformed one changes nothing.
        XCTAssertEqual(LeaveSettingsCopy.keyOutcome(raw: "  \n", stored: true), .removed)
        XCTAssertEqual(LeaveSettingsCopy.keyOutcome(raw: "not a key", stored: false), .malformed)
        XCTAssertEqual(LeaveSettingsCopy.keyOutcome(raw: " synthetic0key\n", stored: true), .saved)
        XCTAssertEqual(LeaveSettingsCopy.keyOutcome(raw: "synthetic0key", stored: false), .failed)
        let messages = [LeaveKeyOutcome.saved, .removed, .malformed, .failed].map(LeaveSettingsCopy.keyMessage)
        XCTAssertEqual(Set(messages).count, 4)
        XCTAssertTrue(messages.allSatisfy { !$0.contains("synthetic0key") })
        XCTAssertTrue(LeaveSettingsCopy.keyStatus(saved: true).contains("500"))
        XCTAssertTrue(LeaveSettingsCopy.keyStatus(saved: false).contains("50"))

        // Check now: codes, never the title, the place or where he is.
        let zone = TimeZone(identifier: "Europe/London")!
        let day = LocalDay(year: 2026, month: 10, day: 26)
        func t(_ hhmm: String, _ s: Double = 0) -> Date { day.at(hhmm, in: zone)!.addingTimeInterval(s) }
        let start = t("10:00")
        let trip = LeaveTrip(key: LeaveTrips.tripKey(sourceId: "cal-ml", start: start), title: "ML lecture", start: start,
                             end: start.addingTimeInterval(3600), placeText: "Bush House, Strand, London", placeTitle: "Bush House",
                             source: .calendar)
        let route = LeaveRoute(kind: .walk, travelSeconds: 14 * 60, provider: .mapkitWalk, checkedAt: t("09:35"))
        let plan = LeavePlan(trip: trip, place: LeavePlace(coordinate: LeaveCoordinate(51.5131, -0.1172), name: "Bush House", source: .geo),
                             route: route, leaveAt: t("09:41"), arriveBy: t("09:55"), etaArrive: t("09:55"), checkedAt: t("09:35"),
                             stage: .soon, origin: LeaveFix(coordinate: LeaveCoordinate(51.5290, -0.1255), accuracy: 20, at: t("09:35")))
        let codes = LeaveSettingsCopy.checkCodes(plan: plan, unavailable: nil, trip: trip, evaluatedAt: t("09:35"), now: t("09:35", 12))
        XCTAssertEqual(codes, "stage soon · mapkit_walk · 14 min · leave in 6 min · checked 12 s ago")
        XCTAssertEqual(LeaveSettingsCopy.checkCodes(plan: nil, unavailable: .locationOff, trip: trip, evaluatedAt: t("09:35"), now: t("09:35")),
                       "unavailable location_off")
        XCTAssertEqual(LeaveSettingsCopy.checkCodes(plan: nil, unavailable: nil, trip: nil, evaluatedAt: t("09:35"), now: t("09:35")),
                       "no trip ahead")
        XCTAssertEqual(LeaveSettingsCopy.checkCodes(plan: nil, unavailable: nil, trip: nil, evaluatedAt: nil, now: t("09:35")),
                       "not checked yet")

        // Diagnostics' row (design §7.3): on, location, notifications, the plan's time, mode and check, pending alerts.
        var s = LeaveStatusSnapshot()
        s.active = true
        s.location = .whenInUse
        s.precise = true
        s.evaluatedAt = t("09:35")
        s.plan = "leave 09:41 · 14 min walk · checked 09:35"
        s.next = "10:00 ML lecture · leave 09:41 · 14 min walk · checked 09:35"
        s.pendingAlerts = 1
        let row = LeaveSettingsCopy.diagnostics(s, notifications: .allowed(timeSensitive: true))
        XCTAssertEqual(row, "On · location when_in_use, precise · notifications allowed, time sensitive · leave 09:41 · 14 min walk · "
                       + "checked 09:35 · 1 alert pending")
        for text in [codes, row] {
            for secret in ["ML lecture", "Bush", "Strand", "51.5", "-0.1"] { XCTAssertFalse(text.contains(secret), "\(secret) in \(text)") }
        }
        var off = LeaveStatusSnapshot()
        off.location = .denied
        XCTAssertEqual(LeaveSettingsCopy.diagnostics(off, notifications: nil),
                       "Off · location denied · notifications not read · not checked yet · 0 alerts pending")
        s.plan = nil
        s.unavailable = .preciseOff
        s.pendingAlerts = 2
        XCTAssertEqual(LeaveSettingsCopy.diagnostics(s, notifications: .notDetermined),
                       "On · location when_in_use, precise · notifications not asked · no travel time: precise_off · 2 alerts pending")
    }
}
