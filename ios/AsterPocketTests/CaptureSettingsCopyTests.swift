// Wave 2 capture C9 (docs/wave2/capture-design.md §6 and §2.8-§2.9 with its Critique M9 and M12; the build plan's C9
// tests_first): the phone's capture screens. Hostless: CaptureSettingsCopy.swift and PhoneCopy.swift are pure; the screens,
// the notice and the URL are pinned on their source (this target cannot run them). Capture stays off by default and no
// founder-decision default changes. Synthetic captures only; nothing here reaches EventKit, Reminders, a notification, the
// camera or the network. "Now" is Sat 24 Oct 2026 14:02 BST. Nothing here is hardware-verified.

import XCTest

final class CaptureSettingsCopyTests: XCTestCase {
    private let zone = TimeZone(identifier: "Europe/London")!
    /// Sat 24 Oct 2026 14:02 BST.
    private var now: Date { LocalDay(year: 2026, month: 10, day: 24).at(hour: 14, minute: 2, in: zone) }
    private var context: CaptureCard.Context { CaptureCard.Context(now: now, zone: zone, uses24h: true) }

    private func event(_ title: String = "Northbridge Hackathon", place: String? = "Shoreditch Town Hall",
                       day: LocalDay? = LocalDay(year: 2026, month: 10, day: 31), start: Int? = 600, end: Int? = 1080,
                       index: Int = 0) -> CaptureEvent {
        CaptureEvent(index: index, title: title, kind: .event, day: day, start: start, end: end, place: place)
    }

    private func item(_ reason: CaptureInboxReason = .expired, id: String = "e_run_0001", want: CaptureWant = .calendar,
                      events: [CaptureEvent]? = nil, more: Int = 0) -> CaptureInboxItem {
        CaptureInboxItem(id: id, want: want, reason: reason, parkedAt: now.addingTimeInterval(-120), events: events ?? [event()],
                         more: more)
    }

    // MARK: - Settings › Personal › Add from camera (design §6)

    /// CAP-1 as built (C2's CaptureAskOrAdd), not the design's older "adds it when you pinch Add": a clear single date goes
    /// in at once with Undo, anything unsure or several dates waits for his pinch; "Always" is pinch-first. "Needs Camera
    /// look." only while Seeing is off. Nothing about speed or the glasses.
    func testFooterSaysCAP1AsBuiltAndNeedsCameraLookWithSeeingOff() {
        let footer = CaptureSettingsCopy.footer(askFirst: .whenUnsure, cameraLookOn: true)
        XCTAssertEqual(footer, "Say \u{201C}add this to my calendar\u{201D} or \u{201C}remind me about this\u{201D} while you look at "
                       + "a poster, letter or ticket. Aster takes one photo and reads the date from it. A clear single date goes "
                       + "in at once, with Undo; anything unsure, several dates or a reminder with no date waits for your pinch. "
                       + "The photo goes to Aster\u{2019}s server to be read and isn\u{2019}t kept; Privacy \u{203A} What leaves "
                       + "your phone says who reads it.")
        XCTAssertFalse(footer.contains("when you pinch Add"), "the design's pinch-first sentence is stale for CAP-1")
        XCTAssertFalse(footer.contains(CaptureSettingsCopy.needsCameraLook))
        let seeingOff = CaptureSettingsCopy.footer(askFirst: .whenUnsure, cameraLookOn: false)
        XCTAssertEqual(seeingOff, footer + " Needs Camera look.")
        let always = CaptureSettingsCopy.footer(askFirst: .always, cameraLookOn: true)
        XCTAssertTrue(always.contains("Nothing goes in until you pinch Add."), always)
        XCTAssertFalse(always.contains("at once"), always)
        XCTAssertTrue(CaptureSettingsCopy.footer(askFirst: .always, cameraLookOn: false).hasSuffix(" Needs Camera look."))
        for text in [footer, seeingOff, always] {
            for claim in ["fast", "quick", "instant", "second", "speed", "glasses", "light", "proven", "Gemini", "OpenAI"] {
                XCTAssertFalse(text.localizedCaseInsensitiveContains(claim), "\(claim) in \(text)")
            }
        }
    }

    /// The access rows: Full access, Add only (calendar write-only), Off (denied or restricted), Not asked. Allow only while
    /// never asked (iOS asks once); Off goes to iPhone Settings; an access an add can use needs no button. Reminders have no
    /// write-only level, so an add needs full access there.
    func testAccessRowsSayFullAccessAddOnlyOffNotAsked() {
        XCTAssertEqual(CaptureSettingsCopy.accessValue(.full), "Full access")
        XCTAssertEqual(CaptureSettingsCopy.accessValue(.writeOnly), "Add only")
        XCTAssertEqual(CaptureSettingsCopy.accessValue(.denied), "Off")
        XCTAssertEqual(CaptureSettingsCopy.accessValue(.restricted), "Off")
        XCTAssertEqual(CaptureSettingsCopy.accessValue(.undetermined), "Not asked")
        let notAsked = CaptureSettingsCopy.accessRow(.calendar, .undetermined)
        XCTAssertEqual(notAsked, CaptureAccessRow(want: .calendar, title: "Calendar access", value: "Not asked", ok: false,
                                                  action: .allow))
        XCTAssertEqual(CaptureSettingsCopy.accessRow(.calendar, .full).action, nil)
        XCTAssertEqual(CaptureSettingsCopy.accessRow(.calendar, .writeOnly).ok, true)
        XCTAssertEqual(CaptureSettingsCopy.accessRow(.calendar, .writeOnly).action, nil)
        XCTAssertEqual(CaptureSettingsCopy.accessRow(.calendar, .denied).action, .openSettings)
        XCTAssertEqual(CaptureSettingsCopy.accessRow(.calendar, .restricted).action, .openSettings)
        XCTAssertEqual(CaptureSettingsCopy.accessRow(.reminder, .undetermined),
                       CaptureAccessRow(want: .reminder, title: "Reminders access", value: "Not asked", ok: false, action: .allow))
        XCTAssertEqual(CaptureSettingsCopy.accessRow(.reminder, .full).ok, true)
        XCTAssertEqual(CaptureSettingsCopy.accessRow(.reminder, .denied).value, "Off")
        XCTAssertEqual(CaptureSettingsCopy.accessRow(.reminder, .writeOnly).ok, false, "Reminders needs full access")
        XCTAssertEqual(CaptureSettingsCopy.actionTitle(.allow), "Allow")
        XCTAssertEqual(CaptureSettingsCopy.actionTitle(.openSettings), "Open iPhone Settings")
        XCTAssertEqual(CaptureSettingsCopy.calendarAccessTitle, "Calendar access")
        XCTAssertEqual(CaptureSettingsCopy.remindersAccessTitle, "Reminders access")
    }

    /// "Ask before adding": Only when unsure (CAP-1's default, kept) or Always; the alert picker's four (CAP-4's 1 hour
    /// before, kept). Add from camera stays off in this build.
    func testAskBeforeAddingOptionsAndTheDefaultsStay() {
        XCTAssertEqual(CaptureSettingsCopy.toggleTitle, "Add from camera")
        XCTAssertEqual(CaptureSettingsCopy.askFirstTitle, "Ask before adding")
        XCTAssertEqual(CaptureSettingsCopy.askFirstOptions, [.whenUnsure, .always])
        XCTAssertEqual(CaptureSettingsCopy.askFirstOptions.map(\.title), ["Only when unsure", "Always"])
        XCTAssertEqual(CaptureSettingsCopy.alertOptions.map(\.title), ["None", "At the time", "1 hour before", "1 day before"])
        XCTAssertEqual(Set(CaptureSettingsCopy.alertOptions), Set(CaptureAlert.allCases), "every alert is offered")
        let d = ExperienceSettings()
        XCTAssertFalse(d.captureCalendar, "Add from camera stays off by default")
        XCTAssertEqual(d.captureAskFirst, .whenUnsure, "CAP-1's default")
        XCTAssertEqual(d.captureAlert, .hourBefore, "CAP-4's default")
        XCTAssertEqual(d.captureReader, .auto)
        XCTAssertEqual(d.captureStream, .high7)
    }

    // MARK: - What leaves your phone (critique M9)

    /// M9: the row is exact per route. Today's import route reads with Gemini, OpenAI too when it finds dates, Anthropic only
    /// if Gemini fails; after the server update, Gemini first and OpenAI only if Gemini is slow or fails. Shown only while
    /// Add from camera is on: off in the struct, so the 10-row pins hold, and appended after leave-now's row (landing order).
    /// a66b1a3's longer-look recipients stay on the Search queries row.
    func testPrivacyRowIsExactPerRoute() throws {
        let facts = AsterPrivacyConfig.facts(historyRetention: .d7)
        XCTAssertFalse(PrivacyPersonal().captureCalendar)
        XCTAssertFalse(PrivacyPersonal(ExperienceSettings(), captureLight: .notRun).captureCalendar)
        let off = PrivacyCopy.rows(facts, location: .cityOnly, memoryEnabled: true, personal: PrivacyPersonal())
        XCTAssertEqual(off.count, 10)
        XCTAssertFalse(off.contains { $0.data == "Calendar captures" })
        var on = PrivacyPersonal()
        on.captureCalendar = true
        let rows = PrivacyCopy.rows(facts, location: .cityOnly, memoryEnabled: true, personal: on)
        XCTAssertEqual(rows.count, 11)
        let row = try XCTUnwrap(rows.last)
        XCTAssertEqual(row, PrivacyCopy.captureRow)
        let m9 = "Calendar captures: one photo to Aster's server. Google Gemini reads it; OpenAI checks it too when it finds dates; "
            + "Anthropic only if Gemini fails. After the server update: Gemini first, OpenAI only if Gemini is slow or fails. "
            + "Aster doesn't keep the photo."
        XCTAssertEqual(row.data + ": " + String(row.goesTo.prefix(1)).lowercased() + String(row.goesTo.dropFirst()) + ". "
                       + row.kept + ".", m9)
        XCTAssertEqual(AsterPrivacyConfig.captureRecipients,
                       "Google Gemini reads it; OpenAI checks it too when it finds dates; Anthropic only if Gemini fails. After "
                       + "the server update: Gemini first, OpenAI only if Gemini is slow or fails")
        XCTAssertEqual(row.goesTo, "One photo to Aster's server. " + AsterPrivacyConfig.captureRecipients)
        XCTAssertTrue(row.when.hasPrefix("Only when you ask"), row.when)
        XCTAssertEqual(row.control, "Settings \u{203A} Personal \u{203A} Add from camera")
        XCTAssertNotEqual(row.data, "Calendar", "meeting-brief's Calendar row keeps its own name")
        var both = on
        both.leaveNow = true
        let all = PrivacyCopy.rows(facts, location: .cityOnly, memoryEnabled: true, personal: both)
        XCTAssertEqual(all.suffix(2).map(\.data), [PrivacyCopy.leaveNowRow.data, "Calendar captures"], "landing order")
        let search = try XCTUnwrap(rows.first { $0.data == "Search queries" })
        XCTAssertTrue(search.goesTo.contains(AsterPrivacyConfig.longerLookRecipients), "a66b1a3 kept: \(search.goesTo)")
    }

    // MARK: - Developer › Capture

    /// Developer › Capture reader and Capture stream count as developer settings: Settings' note names them (Developer mode
    /// only hides them) and Reset developer settings puts them back. His own settings are neither listed nor reset.
    func testDeveloperOverridesNameTheReaderAndStreamAndResetPutsThemBack() {
        let d = ExperienceSettings()
        XCTAssertEqual(CaptureSettingsCopy.developerOverrides(d), [])
        var x = d
        x.captureCalendar = true
        x.captureAskFirst = .always
        x.captureAlert = .dayBefore
        let own = x
        XCTAssertEqual(CaptureSettingsCopy.developerOverrides(x), [], "his own settings are not developer overrides")
        x.captureReader = .importOnly
        x.captureStream = .medium15
        let names = CaptureSettingsCopy.developerOverrides(x)
        XCTAssertEqual(names, ["capture reader import route only", "capture stream medium \u{00B7} 15 fps"])
        var one = d
        one.captureStream = .high15
        XCTAssertEqual(CaptureSettingsCopy.developerOverrides(one), ["capture stream high \u{00B7} 15 fps"])
        var personal = x
        personal.personalUse = true
        XCTAssertEqual(PersonalSettingsCopy.shownOverrides(names, personal), names, "none is the personal profile's")
        XCTAssertTrue(SettingsCopy.developerOverridesNote(names)?.contains("capture reader import route only, ") == true)
        CaptureSettingsCopy.resetDeveloper(&x)
        XCTAssertEqual(x, own)
        XCTAssertEqual(CaptureSettingsCopy.developerOverrides(x), [])
        XCTAssertEqual(CaptureSettingsCopy.readerTitle, "Capture reader")
        XCTAssertEqual(CaptureSettingsCopy.streamTitle, "Capture stream")
        XCTAssertEqual(CaptureReaderRoute.allCases.map(\.title), ["Auto", "Import route only"])
        XCTAssertEqual(CaptureStream.allCases.map(\.title), ["High \u{00B7} 7 fps", "High \u{00B7} 15 fps", "Medium \u{00B7} 15 fps"])
    }

    // MARK: - Home's "To add" list (design §2.8; critique M12)

    /// Each waiting capture: its events as the lens shows them (the date and time, then the title), why it waits, and "+N
    /// more on the photo". A private event's title stays off Home (History's rule) and no place is ever shown.
    func testToAddRowsShowTheDateAndTitleButNeverAPrivateTitleOrAPlace() {
        let row = CaptureInboxCopy.row(item(), access: .full, context: context)
        XCTAssertEqual(row.id, "e_run_0001")
        XCTAssertEqual(row.events.map(\.text), ["Sat 31 Oct \u{00B7} 10:00\u{2013}18:00 \u{00B7} Northbridge Hackathon"])
        XCTAssertEqual(row.why, "Calendar \u{00B7} The lens card timed out")
        XCTAssertNil(row.more)
        XCTAssertEqual(row.button, .add)
        let private_ = CaptureInboxCopy.row(item(events: [event("Dentist check-up", place: "12 Harley Street",
                                                                day: LocalDay(year: 2026, month: 11, day: 3), start: 570, end: nil)]),
                                            access: .full, context: context)
        XCTAssertEqual(private_.events.map(\.text), ["Tue 3 Nov \u{00B7} 09:30 \u{00B7} Private event"])
        let reminder = CaptureInboxCopy.row(item(.permission, want: .reminder,
                                                 events: [event("Call the venue", place: nil,
                                                                day: LocalDay(year: 2026, month: 11, day: 2), start: nil, end: nil)]),
                                            access: .undetermined, context: context)
        XCTAssertEqual(reminder.events.map(\.text), ["Mon 2 Nov \u{00B7} 09:00 \u{00B7} Call the venue"], "when it is due")
        XCTAssertEqual(reminder.why, "Reminders \u{00B7} Needs Reminders access")
        let several = CaptureInboxCopy.row(item(events: [event(index: 0),
                                                         event("Riverside Book Fair", day: LocalDay(year: 2026, month: 11, day: 2),
                                                               index: 1)], more: 2),
                                           access: .full, context: context)
        XCTAssertEqual(several.events.map(\.index), [0, 1], "an Add each")
        XCTAssertEqual(several.more, "+2 more on the photo")
        for text in [row, private_, reminder, several].flatMap({ $0.events.map(\.text) + [$0.why] + [$0.more].compactMap { $0 } }) {
            for place in ["Shoreditch", "Harley", "Town Hall"] { XCTAssertFalse(text.contains(place), "\(place) in \(text)") }
            XCTAssertFalse(text.contains("Dentist"), text)
        }
        let reasons = CaptureInboxReason.allCases.map { CaptureInboxCopy.reason($0, want: .calendar) }
        XCTAssertEqual(reasons, ["The lens card timed out", "Another card took the lens", "You moved on", "The lens was off",
                                 "The conversation ended", "Needs Calendar access", "Couldn\u{2019}t add it", "Adds when you unlock"])
    }

    /// Add, or Open Settings while the access is off (Reminders needs full access); a write approved while the phone was
    /// locked has no Add (it adds itself at the unlock; Dismiss still cancels it).
    func testToAddButtonsFollowTheAccessAndTheLock() {
        func button(_ access: CalendarAccess, _ reason: CaptureInboxReason = .expired, want: CaptureWant = .calendar)
            -> CaptureInboxButton? {
            CaptureInboxCopy.row(item(reason, want: want), access: access, context: context).button
        }
        XCTAssertEqual(button(.full), .add)
        XCTAssertEqual(button(.undetermined), .add, "the tap asks")
        XCTAssertEqual(button(.writeOnly), .add)
        XCTAssertEqual(button(.denied), .openSettings)
        XCTAssertEqual(button(.restricted), .openSettings)
        XCTAssertEqual(button(.undetermined, .permission), .add)
        XCTAssertEqual(button(.full, .writeFailed), .add)
        XCTAssertEqual(button(.writeOnly, want: .reminder), .openSettings)
        XCTAssertNil(button(.full, .locked))
        XCTAssertEqual(CaptureInboxCopy.title, "To add")
        XCTAssertEqual([CaptureInboxCopy.add, CaptureInboxCopy.dismiss, CaptureInboxCopy.undo, CaptureInboxCopy.openSettings],
                       ["Add", "Dismiss", "Undo", "Open Settings"])
    }

    /// Home is unchanged until something waits: no block with no item, no open Undo and no fresh line. After an add from the
    /// phone its Undo stays 60 s (even when that was the last item); a line after a tap that added nothing stays 8 s.
    func testTheBlockShowsOnlyWithAnItemAnUndoOrAFreshLine() throws {
        let full: (CaptureWant) -> CalendarAccess = { _ in .full }
        XCTAssertNil(CaptureInboxCopy.block(items: [], state: CapturePhoneState(), access: full, context: context))
        let one = try XCTUnwrap(CaptureInboxCopy.block(items: [item()], state: CapturePhoneState(), access: full, context: context))
        XCTAssertEqual(one.title, "To add")
        XCTAssertEqual(one.rows.map(\.id), ["e_run_0001"])
        XCTAssertNil(one.added)
        XCTAssertNil(one.message)
        XCTAssertFalse(one.busy)
        var state = CapturePhoneState()
        XCTAssertTrue(state.beginAdd("e_run_0001"))
        XCTAssertEqual(CaptureInboxCopy.block(items: [item()], state: state, access: full, context: context)?.busy, true)
        let summary = "Added to calendar \u{00B7} Sat 31 Oct \u{00B7} 10:00\u{2013}18:00 \u{00B7} Northbridge Hackathon"
        state.finishAdd(.added(runId: "e_run_0001", summary: summary), at: now)
        func at(_ seconds: Double) -> CaptureCard.Context { CaptureCard.Context(now: now.addingTimeInterval(seconds), zone: zone, uses24h: true) }
        XCTAssertEqual(CaptureInboxCopy.block(items: [], state: state, access: full, context: at(59))?.added, summary,
                       "the Undo outlives the last item")
        XCTAssertNil(CaptureInboxCopy.block(items: [], state: state, access: full, context: at(60)))
        var failed = CapturePhoneState()
        XCTAssertTrue(failed.beginAdd("e_run_0001"))
        failed.finishAdd(.failed, at: now)
        XCTAssertEqual(CaptureInboxCopy.block(items: [], state: failed, access: full, context: at(7))?.message,
                       "Couldn\u{2019}t add it. Try again.")
        XCTAssertNil(CaptureInboxCopy.block(items: [], state: failed, access: full, context: at(8)))
    }

    /// The c9 skeptic's should-fix: Home never lists an item past its 24 h, though the inbox has not swept it yet (it sweeps
    /// at its next call): 1 min before its 24 h it shows; at 24 h it does not, and a newer one still does. Past it, an open
    /// Undo or a fresh line still shows, with no row.
    func testTheBlockLeavesOutWhatIsPastItsDay() throws {
        let full: (CaptureWant) -> CalendarAccess = { _ in .full }
        XCTAssertEqual(CaptureInboxBook.lifetime, 24 * 3600)
        let old = item()
        var newer = item(id: "e_run_0002")
        newer.parkedAt = old.parkedAt.addingTimeInterval(3600)
        func at(_ seconds: Double) -> CaptureCard.Context {
            CaptureCard.Context(now: old.parkedAt.addingTimeInterval(seconds), zone: zone, uses24h: true)
        }
        XCTAssertEqual(CaptureInboxCopy.block(items: [old], state: CapturePhoneState(), access: full,
                                              context: at(CaptureInboxBook.lifetime - 60))?.rows.map(\.id), [old.id])
        XCTAssertNil(CaptureInboxCopy.block(items: [old], state: CapturePhoneState(), access: full,
                                            context: at(CaptureInboxBook.lifetime)), "past its 24 h: no row, so no list")
        XCTAssertEqual(CaptureInboxCopy.block(items: [newer, old], state: CapturePhoneState(), access: full,
                                              context: at(CaptureInboxBook.lifetime))?.rows.map(\.id), [newer.id])
        var state = CapturePhoneState()
        XCTAssertTrue(state.beginAdd(newer.id))
        state.finishAdd(.failed, at: at(CaptureInboxBook.lifetime).now)
        let line = try XCTUnwrap(CaptureInboxCopy.block(items: [old], state: state, access: full, context: at(CaptureInboxBook.lifetime)))
        XCTAssertEqual(line.rows, [])
        XCTAssertEqual(line.message, "Couldn\u{2019}t add it. Try again.")
    }

    /// The c9 skeptic's nit: the Undo line shows only while its add is still the open Undo (C8's lastAdded): the lens's Undo,
    /// a newer add or Forget everything takes it, and then nothing is left to show for it.
    func testTheUndoLineShowsOnlyWhileItsAddIsTheOpenUndo() {
        let full: (CaptureWant) -> CalendarAccess = { _ in .full }
        var state = CapturePhoneState()
        XCTAssertTrue(state.beginAdd("e_run_0001"))
        state.finishAdd(.added(runId: "e_run_0001", summary: "Added to calendar"), at: now)
        XCTAssertEqual(CaptureInboxCopy.block(items: [], state: state, access: full, context: context,
                                              undoOpen: { $0 == "e_run_0001" })?.added, "Added to calendar")
        XCTAssertNil(CaptureInboxCopy.block(items: [], state: state, access: full, context: context, undoOpen: { _ in false }),
                     "not the open Undo: nothing to show for it")
        let waiting = CaptureInboxCopy.block(items: [item(id: "e_run_0002")], state: state, access: full, context: context,
                                             undoOpen: { _ in false })
        XCTAssertEqual(waiting?.rows.map(\.id), ["e_run_0002"])
        XCTAssertNil(waiting?.added)
    }

    /// One tap at a time (an add or an Undo), the Undo only while it is shown, and Forget everything leaves nothing.
    func testPhoneStateTakesOneTapAtATimeAndForgetEverythingClearsIt() throws {
        var state = CapturePhoneState()
        XCTAssertTrue(state.beginAdd("a"))
        XCTAssertFalse(state.beginAdd("b"), "one add at a time")
        XCTAssertNil(state.beginUndo(now: now), "no Undo while an add runs, nor before one")
        state.finishAdd(.added(runId: "e_run_a", summary: "Added to calendar"), at: now)
        XCTAssertFalse(state.busy)
        let undo = try XCTUnwrap(state.beginUndo(now: now.addingTimeInterval(1)))
        XCTAssertEqual(undo.runId, "e_run_a")
        XCTAssertFalse(state.beginAdd("c"), "no add while the Undo runs")
        XCTAssertNil(state.beginUndo(now: now.addingTimeInterval(1)), "one Undo")
        state.finishUndo(.removed, at: now.addingTimeInterval(2))
        XCTAssertNil(state.undoShown(now: now.addingTimeInterval(2)))
        XCTAssertEqual(state.messageShown(now: now.addingTimeInterval(2)), "Removed.")
        var late = CapturePhoneState()
        XCTAssertTrue(late.beginAdd("a"))
        late.finishAdd(.added(runId: "e_run_a", summary: "Added to calendar"), at: now)
        XCTAssertNil(late.beginUndo(now: now.addingTimeInterval(CapturePhoneState.undoSeconds)), "past its 60 s")
        XCTAssertEqual(CapturePhoneState.undoSeconds, 60)
        var wiped = state
        XCTAssertTrue(wiped.beginAdd("d"))
        wiped.wipe()
        XCTAssertEqual(wiped, CapturePhoneState(), "Forget everything")
        var gone = CapturePhoneState()
        XCTAssertTrue(gone.beginAdd("a"))
        gone.finishAdd(.gone, at: now)
        XCTAssertNil(gone.messageShown(now: now), "nothing to say when it is not there any more")
    }

    /// The lines after a tap never carry a title, a place, a date or a digit.
    func testPhoneLinesCarryNoTitleDateOrPlace() {
        let outcomes: [CapturePhoneOutcome] = [.accessOff(.calendar), .accessOff(.reminder), .notAsked(.calendar), .notAsked(.reminder),
                                               .mayHaveAdded(.calendar), .mayHaveAdded(.reminder), .failed, .choose]
        let lines = outcomes.compactMap(CaptureInboxCopy.message)
            + [CaptureInboxCopy.undoMessage(.removed), CaptureInboxCopy.undoMessage(.failed(line: "Remove it in Calendar"))]
                .compactMap { $0 }
        XCTAssertEqual(lines.count, outcomes.count + 2)
        XCTAssertNil(CaptureInboxCopy.message(.added(runId: "e_run_a", summary: "Added to calendar")), "the Undo line says it")
        XCTAssertNil(CaptureInboxCopy.message(.gone))
        XCTAssertNil(CaptureInboxCopy.undoMessage(.stale))
        XCTAssertEqual(CaptureInboxCopy.message(.accessOff(.calendar)), "Calendar access is off for Aster. Open Settings to turn it on.")
        XCTAssertEqual(CaptureInboxCopy.undoMessage(.failed(line: "Remove it in Calendar")), "Couldn\u{2019}t remove it. Remove it in Calendar.")
        for line in lines {
            XCTAssertNil(line.rangeOfCharacter(from: .decimalDigits), line)
            for word in ["Northbridge", "Hackathon", "Shoreditch", "Oct", "Nov", "Sat"] { XCTAssertFalse(line.contains(word), "\(word) in \(line)") }
        }
    }
}

// MARK: - The screens, the notice and the URL, pinned on their source

final class CaptureScreensWiringTests: XCTestCase {
    private var app: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("AsterPocket")
    }

    /// A file's code: comment lines and trailing comments left out (so a comment naming a call never counts as the call),
    /// with every run of white space as one space (so a wrapped line reads as one).
    private func code(_ path: String) throws -> String {
        let lines = try String(contentsOf: app.appendingPathComponent(path), encoding: .utf8).components(separatedBy: "\n")
            .compactMap { line -> String? in
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { return nil }
                if let range = line.range(of: " // ") { return String(line[..<range.lowerBound]) }
                return line
            }
        return lines.joined(separator: "\n").components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// The text from `start` up to (not including) the first `end` after it.
    private func slice(_ text: String, from start: String, to end: String) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), "no \(start)")
        let to = try XCTUnwrap(text.range(of: end, range: from.upperBound..<text.endIndex), "no \(end) after \(start)")
        return String(text[from.lowerBound..<to.lowerBound])
    }

    private func count(_ needle: String, in text: String) -> Int { text.components(separatedBy: needle).count - 1 }

    private func assertOrder(_ text: String, _ steps: [String], file: StaticString = #filePath, line: UInt = #line) {
        var last: String.Index?
        for step in steps {
            guard let range = text.range(of: step) else { return XCTFail("missing \(step)", file: file, line: line) }
            if let last { XCTAssertLessThan(last, range.lowerBound, "\(step) out of order", file: file, line: line) }
            last = range.lowerBound
        }
    }

    /// Every Swift file of the app, by its path under AsterPocket/.
    private func appFiles() throws -> [String] {
        let walker = try XCTUnwrap(FileManager.default.enumerator(atPath: app.path), "no \(app.path)")
        return walker.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }.sorted()
    }

    /// The notice (schedule.json: branch by id prefix): a tap keeps the camera branch first, then capture.permission, then
    /// the machine's hands.* branch. In front, a capture notice is still not shown (willPresent stays [] for every id but a
    /// leave alert's).
    func testTheNoticeBranchOrderInDidReceive() throws {
        let notice = try code("App/CameraNoticeController.swift")
        let receive = try slice(notice, from: "didReceive response: UNNotificationResponse,", to: "nonisolated static func handsURL(")
        assertOrder(receive, ["if id == CameraNotice.notificationId, action == UNNotificationDefaultActionIdentifier {",
                              "CameraNoticeController.shared.urlOpened(source: \"notification\")",
                              "} else if CaptureNotice.isCapture(notificationId: id), action == UNNotificationDefaultActionIdentifier {",
                              "CameraNoticeController.shared.model?.captureOpenedFromNotice(source: \"notification\")",
                              "} else if action == UNNotificationDefaultActionIdentifier, let url = Self.handsURL(notificationId: id,",
                              "completionHandler()"])
        XCTAssertEqual(count("captureOpenedFromNotice(", in: receive), 1, receive)
        let present = try slice(notice, from: "willPresent notification: UNNotification,", to: "didReceive response:")
        XCTAssertEqual(count("completionHandler(LeaveNotices.presentsInForeground(id: notification.request.identifier) ? "
                             + "[.banner, .list, .sound] : [])", in: present), 1, present)
        XCTAssertFalse(LeaveNotices.presentsInForeground(id: CaptureNotice.permissionId), "not shown while Aster is in front")
    }

    /// asterpocket://capture is checked after the camera's allow URL and before handleOpenURL (never the DAT callback path).
    func testOnOpenURLChecksTheCaptureURLBeforeHandleOpenURL() throws {
        let entry = try code("App/AsterPocketApp.swift")
        let open = try slice(entry, from: ".onOpenURL { url in", to: ".onChange(of: scenePhase)")
        assertOrder(open, ["if CameraNotice.isAllowCameraURL(url) {", "CameraNoticeController.shared.urlOpened(source: \"url\")",
                           "if CaptureNotice.isCaptureURL(url) { model.captureOpenedFromNotice(source: \"url\") return }",
                           "Task { await model.handleOpenURL(url) }"])
        XCTAssertEqual(count("captureOpenedFromNotice(", in: entry), 1)
        let scene = try slice(entry, from: ".onChange(of: scenePhase) { _, phase in", to: "private static func name(")
        XCTAssertEqual(count("capture", in: scene.lowercased()), 0, "nothing of capture's runs at a scene change")
    }

    /// Home (schedule.json): To add, then the meeting brief's block (not on this branch), then the bridge's Jobs row, which
    /// lives in the rows below. HomeView passes the list only when the capture services exist, with Add from camera's switch
    /// (the c9 fix-up: the list draws nothing while it is off; CapturePhoneHostTests draws it).
    func testHomeShowsToAddBeforeTheRowsAndTheJobsRow() throws {
        let home = try code("UI/HomeView.swift")
        let stack = try slice(home, from: "private var stack: some View {", to: "private var toneColor: Color {")
        assertOrder(stack, ["stateBlock", "if let offer = p.offerFact {", "if let toAdd { toAdd }", "rows.padding(.top, 24)",
                            "primaryBlock.padding(.top, 20)"])
        XCTAssertEqual(count("toAdd", in: stack), 2, stack)
        let rows = try slice(home, from: "private var rows: some View {", to: "@ViewBuilder private var primaryBlock: some View {")
        XCTAssertEqual(count("if let jobs = p.jobsRow {", in: rows), 1, "the Jobs row is in the rows, after To add")
        XCTAssertEqual(count("HomeScreen(presentation: HomePresentation.make(homeInput), toAdd: toAdd, actions: actions)", in: home), 1)
        XCTAssertEqual(count("model.captureServices.map { AnyView(CaptureInboxHome(services: $0, captureOn: "
                             + "model.settings.experience.captureCalendar, model: model)) }", in: home), 1)
        // The block's own view: the inbox's items and the phone's state, observed; nothing asked or written but on a tap.
        let view = try code("UI/CaptureInboxView.swift")
        XCTAssertEqual(count("@ObservedObject var inbox: CaptureInbox", in: view), 1)
        XCTAssertEqual(count("@ObservedObject var services: CaptureServices", in: view), 1)
        XCTAssertEqual(count("CaptureInboxCopy.block(items: inbox.items, state: services.phone,", in: view), 1, view)
        // The c9 fix-up (the skeptic's nit): Home's Undo only while its add is still the open Undo.
        XCTAssertEqual(count("undoOpen: { model.conversation.captureUndoOpen(runId: $0) }", in: view), 1, view)
        XCTAssertEqual(count("undoOpen: undoOpen) {", in: view), 1, view)
    }

    /// No permission is asked outside a button action: Settings' Allow (C7's writer, through AppModel.captureAllow) and Home's
    /// Add are taps; the notice's ask follows his tap on it; the run's own ask follows his ask or pinch. Nothing at launch or
    /// when a screen appears; at an activation only C10's one Reminders ask (CAP-5: while Add from camera is on, never after
    /// a No; CaptureServicesWiringTests pins where it is called).
    func testNoPermissionIsAskedOutsideAButtonAction() throws {
        var asks: [String: Int] = [:]
        for file in try appFiles() {
            let n = count("writer.requestAccess(", in: try code(file))
            if n > 0 { asks[file] = n }
        }
        XCTAssertEqual(asks, ["Conversation/ConversationController+Capture.swift": 3, "App/AppModel+Capture.swift": 2], "\(asks)")
        let run = try code("Conversation/ConversationController+Capture.swift")
        for function in ["private func writeCapture(id: String, events: [CaptureEvent], byVoice: Bool) async {",
                         "func captureAddFromPhone(id: String, eventIndex: Int? = nil) async -> CapturePhoneOutcome {",
                         "func captureNoticeOpened() async -> CapturePhoneOutcome {"] {
            let body = try slice(run, from: function, to: " func ")
            XCTAssertEqual(count("writer.requestAccess(", in: body), 1, function)
        }
        let model = try code("App/AppModel+Capture.swift")
        let allow = try slice(model, from: "func captureAllow(_ want: CaptureWant) async -> CalendarAccess {", to: " func ")
        XCTAssertEqual(count("writer.requestAccess(", in: allow), 1, allow)
        // C10 (CAP-5): the activation's one ask, Reminders only, through the pure rule.
        let activation = try slice(model, from: "func captureAppBecameActive() {", to: " func ")
        XCTAssertEqual(count("writer.requestAccess(", in: activation), 1, activation)
        XCTAssertEqual(count("writer.requestAccess(.reminder)", in: activation), 1, activation)
        XCTAssertEqual(count("CaptureReminderAsk.shouldAsk(", in: activation), 1, activation)
        // Who calls them: Settings' Allow, Home's Add, the notice's tap.
        var callers: [String: Int] = [:]
        for file in try appFiles() {
            let text = try code(file)
            let n = count("model.captureAllow(", in: text) + count("model.captureAddFromPhone(", in: text)
                + count(".captureOpenedFromNotice(source:", in: text)
            if n > 0 { callers[file] = n }
        }
        XCTAssertEqual(callers, ["UI/SettingsView.swift": 1, "UI/CaptureInboxView.swift": 1, "App/AsterPocketApp.swift": 1,
                                 "App/CameraNoticeController.swift": 1], "\(callers)")
        let settings = try code("UI/SettingsView.swift")
        XCTAssertEqual(count("allow: { await model.captureAllow($0) }", in: settings), 1)
        // Settings' section: the one ask sits in its Allow button's action; appearing and coming back only read the access.
        let section = try code("UI/CaptureSettingsSection.swift")
        XCTAssertEqual(count("actions.allow(", in: section), 1)
        let button = try slice(section, from: "Button(CaptureSettingsCopy.actionTitle(action)) {", to: ".disabled(asking)")
        XCTAssertEqual(count("_ = await actions.allow(row.want)", in: button), 1, button)
        let refresh = try slice(section, from: "private func refresh() {", to: "}")
        XCTAssertEqual(count("actions.access(", in: refresh), 2, refresh)
        XCTAssertEqual(count(".task { refresh() }", in: section), 1)
        XCTAssertEqual(count(".onChange(of: scenePhase) { _, phase in if phase == .active { refresh() } }", in: section), 1)
        // Home's list never asks or writes by itself.
        let list = try code("UI/CaptureInboxView.swift")
        for never in ["requestAccess", "requestFullAccess", "requestAuthorization", ".task", ".onAppear", "writer."] {
            XCTAssertEqual(count(never, in: list), 0, never)
        }
        // Not at launch, not at an activation.
        let appModel = try code("App/AppModel.swift")
        let scene = try slice(appModel, from: "func sceneDidChange(_ phase: String) {", to: "func applyBaseURL(")
        // (The lens calendar's and motion's own asks there are Lens v2's, not capture's.)
        for never in ["captureAllow", "captureOpenedFromNotice", "writer.requestAccess", "captureAddFromPhone", "captureServices"] {
            XCTAssertEqual(count(never, in: scene), 0, never)
        }
        let wire = try slice(model, from: "func wireCapture() {", to: " func captureStill()")
        for never in ["requestAccess", "captureAllow", "captureOpenedFromNotice", "captureAddFromPhone"] {
            XCTAssertEqual(count(never, in: wire), 0, never)
        }
    }

    /// Settings › Personal: capture's section right after the camera section (the brief's goes before it when it lands);
    /// Developer › Capture its own section after leave-now's; both developer settings in AppModel's overrides and reset,
    /// after leave-now's.
    func testSettingsAndDeveloperPlaceCaptureAfterTheirNeighbours() throws {
        let settings = try code("UI/SettingsView.swift")
        let personal = try slice(settings, from: "struct PersonalSettingsScreen: View {", to: "struct DiscretionSettingsScreen: View {")
        assertOrder(personal, ["Toggle(PersonalSettingsCopy.cameraTitle,", "CameraAccessCopy.footer(seeingOn:",
                               "CaptureSettingsSection(experience: $experience, cameraLookOn: PersonalSettingsCopy.cameraLookOn(experience), actions: capture)",
                               "Toggle(PersonalSettingsCopy.weatherTitle, isOn: $experience.deviceWeather)"])
        XCTAssertEqual(count("CaptureSettingsSection(", in: settings), 1)
        let developer = try code("UI/DeveloperSettingsView.swift")
        assertOrder(developer, ["LeaveNowDeveloperSection(leaveNow: model.leaveNow)",
                                "CaptureDeveloperSection(experience: $model.settings.experience)"])
        let section = try code("UI/CaptureSettingsSection.swift")
        let dev = try slice(section, from: "struct CaptureDeveloperSection: View {", to: "#Preview")
        for row in ["Picker(CaptureSettingsCopy.readerTitle, selection: $experience.captureReader) {",
                    "ForEach(CaptureReaderRoute.allCases, id: \\.self) { Text($0.title).tag($0) }",
                    "Picker(CaptureSettingsCopy.streamTitle, selection: $experience.captureStream) {",
                    "ForEach(CaptureStream.allCases, id: \\.self) { Text($0.title).tag($0) }"] {
            XCTAssertEqual(count(row, in: dev), 1, row)
        }
        let model = try code("App/AppModel.swift")
        let overrides = try slice(model, from: "var developerOverrides: [String] {", to: "func resetDeveloperSettings() {")
        assertOrder(overrides, ["out += LeaveSettingsCopy.developerOverrides(x)", "out += CaptureSettingsCopy.developerOverrides(x)",
                                "let defaultServer"])
        let reset = try slice(model, from: "func resetDeveloperSettings() {", to: "func registerGlasses() async {")
        assertOrder(reset, ["LeaveSettingsCopy.resetDeveloper(&s.experience)", "CaptureSettingsCopy.resetDeveloper(&s.experience)",
                            "PersonalSettingsCopy.restorePersonalDeveloperDefaults(&s.experience)"])
    }

    /// The c9 skeptic's must-fix: with Add from camera off, a tap on an old notice, or asterpocket://capture (any app or page
    /// can open it), returns before it logs, waits or asks; and the switch going off calls the services' switchedOff (it
    /// takes the notice back: CapturePhoneHostTests has what it does, and what the run's own phone paths do while off).
    func testWithAddFromCameraOffTheNoticesOpenStopsAtTheDoor() throws {
        let model = try code("App/AppModel+Capture.swift")
        let opened = try slice(model, from: "func captureOpenedFromNotice(source: String) {", to: "extension CaptureStream {")
        assertOrder(opened, ["guard settings.experience.captureCalendar, let services = captureServices else { return }",
                             "log.log(\"capture_notice\", data: [\"op\": \"tapped\"", "services.noticeTask = Task"])
        let door = try slice(opened, from: "func captureOpenedFromNotice(source: String) {", to: "log.log(")
        XCTAssertEqual(count("guard ", in: door), 1, "the switch is the first thing it reads: \(door)")
        let wire = try slice(model, from: "func wireCapture() {", to: " func captureStill()")
        XCTAssertEqual(count("$settings.map(\\.experience.captureCalendar).removeDuplicates().dropFirst()", in: wire), 1, wire)
        XCTAssertEqual(count("if !on { MainActor.assumeIsolated { services?.switchedOff() } }", in: wire), 1, wire)
        XCTAssertEqual(count("switchedOff()", in: model), 2, "declared once, called once: by the watch")
    }

    /// The c9 skeptic's should-fix: Home's list reads the inbox again when Home appears and when Aster comes to the front
    /// (a launch before the first unlock left the sealed file unread; an item may be past its 24 h), and the reading never
    /// asks for anything. (The run's own phone paths read it again first: CapturePhoneHostTests.)
    func testHomeAndTheFrontReadTheInboxAgain() throws {
        let home = try code("UI/HomeView.swift")
        let view = try slice(home, from: "struct HomeView: View {", to: "private var toAdd: AnyView? {")
        XCTAssertEqual(count("@Environment(\\.scenePhase) private var scenePhase", in: view), 1, view)
        XCTAssertEqual(count(".onAppear { model.refreshCaptureInbox() }", in: view), 1, view)
        XCTAssertEqual(count(".onChange(of: scenePhase) { _, phase in if phase == .active { model.refreshCaptureInbox() } }",
                             in: view), 1, view)
        XCTAssertEqual(count("refreshCaptureInbox()", in: home), 2)
        let model = try code("App/AppModel+Capture.swift")
        let refresh = try slice(model, from: "func refreshCaptureInbox() {", to: "}")
        XCTAssertEqual(refresh, "func refreshCaptureInbox() { captureServices?.inbox.refresh() ", refresh)
        let read = try slice(try code("App/CaptureInbox.swift"), from: "func refresh() {", to: "}")
        for never in ["request", "post", "notice"] { XCTAssertEqual(count(never, in: read.lowercased()), 0, never) }
    }

    /// The c9 skeptic's nit: Settings' Allow checks, right after iOS answers, whether anything still waits for an access the
    /// notice asks for (CapturePhoneHostTests has what the check does, and its other triggers).
    func testSettingsAllowTakesTheNoticeBackOnceNothingWaitsForIt() throws {
        let model = try code("App/AppModel+Capture.swift")
        let allow = try slice(model, from: "func captureAllow(_ want: CaptureWant) async -> CalendarAccess {", to: " func ")
        assertOrder(allow, ["await writer.requestAccess(want)", "captureServices?.withdrawNoticeIfDone()"])
        XCTAssertEqual(count("withdrawCaptureNoticeIfDone", in: model), 0, "one check, the services' own")
    }

    /// What leaves your phone passes the live Add from camera; Forget everything empties Home's list (the inbox's items by
    /// C7's hook, the phone's Undo and last line by C9's).
    func testWhatLeavesAndForgetEverythingWiring() throws {
        let leaves = try code("UI/WhatLeavesView.swift")
        XCTAssertEqual(count("p.captureCalendar = model.settings.experience.captureCalendar", in: leaves), 1, leaves)
        let wire = try slice(try code("App/AppModel+Capture.swift"), from: "func wireCapture() {", to: " func captureStill()")
        XCTAssertEqual(count("vault.onWipe.append { [weak inbox] in inbox?.wipe() }", in: wire), 1)
        XCTAssertEqual(count("vault.onWipe.append { [weak services] in services?.forgetPhone() }", in: wire), 1, wire)
        let forget = try slice(try code("App/AppModel+Capture.swift"), from: "func forgetPhone() {", to: "}")
        XCTAssertEqual(count("phone.wipe()", in: forget), 1, forget)
    }
}
