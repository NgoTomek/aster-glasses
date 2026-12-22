// s1025 quality (25 Oct glasses test, item C1): "pull up my calendar" with one all-day item today. The lens showed the
// day with one all-day row, but its hero read "Nothing else today" and so did the phone's line, twice; then a phone line
// the model said with the whole conversation in view came out as "I can't pull up your calendar". Synthetic events and
// lines only (no title or wording from the logs). Nothing here is hardware-verified.

import XCTest

final class Quality25OctCalendarTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!

    private func at(_ s: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)!
    }

    private func ev(_ title: String, _ start: String, _ end: String, allDay: Bool = false) -> ScheduleCalendarEvent {
        ScheduleCalendarEvent(title: title, start: at(start), end: at(end), location: nil, allDay: allDay, showsFree: false)
    }

    private func build(_ events: [ScheduleCalendarEvent], day: LocalDay, now: String) -> LensAgenda {
        CalendarAgendaBuilder.build(CalendarRequest(.day(day)), input: ScheduleToolInput(snapshot: .empty, calendar: events,
                                                                                       zone: london),
                                    now: at(now))
    }

    /// Sunday 25 Oct 2026, the day British Summer Time ends (the all-day item spans 25 hours).
    private let sun = LocalDay(year: 2026, month: 10, day: 25)
    private var holiday: ScheduleCalendarEvent {
        ev("Family day", "2026-10-25T00:00:00+01:00", "2026-10-26T00:00:00Z", allDay: true)
    }

    // MARK: The frame and the line

    func testTodayWithOnlyAnAllDayItemLeadsWithIt() {
        let a = build([holiday], day: sun, now: "2026-10-25T11:58:00Z")
        XCTAssertEqual(a.hero?.kind, .allDay)
        XCTAssertEqual(a.hero?.heading, "All day")
        XCTAssertEqual(a.hero?.title, "Family day")
        XCTAssertNil(a.emptyLine, "never 'Nothing else today' while an item is on")
        XCTAssertTrue(a.rows.isEmpty, "the hero is not repeated as a row")
        XCTAssertEqual(CalendarSpeech.line(a, context: CalendarSpeech.Context()), "Here's today: one all-day thing.")
        XCTAssertEqual(a.summary, "calendar \"Today · Sun 25 Oct\" — 1 item, all day")
    }

    /// s1025 r2 (review should-fix): timed items that are over and an all-day one still on. The all-day item leads only
    /// on a day with nothing timed, so the evening keeps its design (cal-design §2.3): no hero, "Nothing else today"
    /// and tomorrow's start, and the line counts nothing that is over (round 1 said "three things, one all day" at 21:00
    /// and dropped tomorrow).
    func testFinishedTimedItemsKeepTheEveningLookAhead() {
        let today = [holiday, ev("Brunch", "2026-10-25T10:00:00Z", "2026-10-25T11:00:00Z"),
                     ev("Call", "2026-10-25T12:00:00Z", "2026-10-25T12:30:00Z")]
        let events = today + [ev("Standup", "2026-10-26T09:00:00Z", "2026-10-26T09:15:00Z")]
        let a = build(events, day: sun, now: "2026-10-25T21:00:00Z")
        XCTAssertNil(a.hero)
        XCTAssertEqual(a.emptyLine, "Nothing else today")
        XCTAssertEqual(a.aheadTitle, "Tomorrow · Mon 26 Oct")
        XCTAssertEqual(a.ahead.map(\.title), ["Standup"])
        XCTAssertEqual(a.rows.map(\.title), ["Family day", "Brunch", "Call"], "the all-day row, then the finished ones")
        XCTAssertEqual(a.rows.map(\.past), [false, true, true])
        XCTAssertEqual(CalendarSpeech.line(a, context: CalendarSpeech.Context()), "Nothing else today. Tomorrow starts at 09:00.")
        XCTAssertEqual(CalendarSpeech.line(build(today, day: sun, now: "2026-10-25T21:00:00Z"), context: CalendarSpeech.Context()),
                       "Nothing else today.")
        // A timed item still to come leads, as before.
        let morning = build(events, day: sun, now: "2026-10-25T09:00:00Z")
        XCTAssertEqual(morning.hero?.kind, .next)
        XCTAssertEqual(morning.hero?.title, "Brunch")
        XCTAssertEqual(CalendarSpeech.line(morning, context: CalendarSpeech.Context()), "Here's today. Next at 10:00.")
    }

    func testTwoAllDayItemsAreCounted() {
        let a = build([holiday, ev("Grandma's birthday", "2026-10-25T00:00:00+01:00", "2026-10-26T00:00:00Z", allDay: true)],
                      day: sun, now: "2026-10-25T11:58:00Z")
        XCTAssertEqual(a.hero?.kind, .allDay)
        XCTAssertEqual(a.rows.map(\.title), ["Grandma's birthday"])
        XCTAssertEqual(CalendarSpeech.line(a, context: CalendarSpeech.Context()), "Here's today: two all-day things.")
        XCTAssertEqual(a.summary, "calendar \"Today · Sun 25 Oct\" — 2 items, all day")
    }

    /// Nothing at all today is said plainly; a finished day with nothing all-day still says "Nothing else today".
    func testAnEmptyDayIsSaidPlainly() {
        let empty = build([], day: sun, now: "2026-10-25T11:58:00Z")
        XCTAssertNil(empty.hero)
        XCTAssertEqual(CalendarSpeech.line(empty, context: CalendarSpeech.Context()), "Nothing on today.")
        let done = build([ev("Brunch", "2026-10-25T10:00:00Z", "2026-10-25T11:00:00Z")], day: sun, now: "2026-10-25T21:00:00Z")
        XCTAssertNil(done.hero)
        XCTAssertEqual(done.emptyLine, "Nothing else today")
    }

    /// The lens off: the all-day item is said aloud (its title only with "Private things on the lens" off). Before, an
    /// all-day hero built "Next ." here.
    func testAllDayHeroWithTheLensOffIsSaid() {
        let a = build([holiday], day: sun, now: "2026-10-25T11:58:00Z")
        XCTAssertEqual(CalendarSpeech.line(a, context: CalendarSpeech.Context(lensShown: false)), "One all-day thing today.")
        XCTAssertEqual(CalendarSpeech.line(a, context: CalendarSpeech.Context(lensShown: false, privateToLens: false)),
                       "All day today: Family day.")
        let monday = build([ev("Bank holiday", "2026-10-26T00:00:00Z", "2026-10-27T00:00:00Z", allDay: true)],
                           day: sun.adding(days: 1), now: "2026-10-25T11:58:00Z")
        XCTAssertEqual(monday.hero?.kind, .allDay)
        XCTAssertEqual(CalendarSpeech.line(monday, context: CalendarSpeech.Context(lensShown: false)),
                       "One all-day thing tomorrow.")
        XCTAssertEqual(CalendarSpeech.line(monday, context: CalendarSpeech.Context()), "Here's tomorrow: one all-day thing.")
        for line in [CalendarSpeech.line(a, context: CalendarSpeech.Context()), CalendarSpeech.line(monday, context: .init())] {
            XCTAssertFalse(line?.contains("Family") ?? true, "never a title while the frame is up")
            XCTAssertFalse(line?.contains("Next .") ?? true)
        }
    }

    func testTheLensFrameShowsTheAllDayItemNotNothingElse() {
        let a = build([holiday], day: sun, now: "2026-10-25T11:58:00Z")
        var c = LensV2Context()
        c.timeZone = london
        c.now = 1000
        c.wallOffset = at("2026-10-25T11:58:00Z").timeIntervalSince1970 - 1000
        for mode in LV2Mode.allCases {
            c.mode = mode
            guard let f = LensV2Composer.compose(LensFrames.card(id: "a_cal", .agenda(a), rail: LensRail(.listening, primary: .done)), c)
            else { return XCTFail("composed") }
            let text = f.main.flatMap { g in g.blocks.compactMap { $0.line.map { [$0.lead?.text, $0.main.text, $0.trailing?.text]
                .compactMap { $0 }.joined(separator: " ") } } }.joined(separator: " | ")
            XCTAssertFalse(text.contains("Nothing else today"), text)
            XCTAssertTrue(text.contains("All day"), text)
            XCTAssertTrue(text.contains("Family day"), text)
            XCTAssertFalse(LV2Check.run(f).overflow, "\(mode)")
        }
    }

    // MARK: The model is told the phone showed it

    /// Injected after the phone's own calendar frame: title-free (the summary), and it says the calendar can be seen.
    /// s1025 r2 (review should-fix): it stays in the conversation after the lens drops, so it never says "on the lens"
    /// (round 1's bench: "It's already up on the lens" in 8/16 as the lens dropped); it says when the phone showed it.
    func testThePhoneShowedNoteIsTitleFreeAndForbidsTheDenial() {
        let a = build([holiday], day: sun, now: "2026-10-25T11:58:00Z")
        let note = CalendarSpeech.phoneShowedNote(summary: a.summary, lensShown: true, schedulePinned: true, at: "11:58")
        XCTAssertTrue(note.hasPrefix("[Note from the Aster phone app: "))
        XCTAssertTrue(note.contains("calendar \"Today · Sun 25 Oct\" — 1 item, all day"))
        XCTAssertTrue(note.contains("at 11:58"), note)
        XCTAssertFalse(note.lowercased().contains("lens"), "never 'on the lens': the lens may be gone: \(note)")
        XCTAssertFalse(note.contains("Family"), "never a title")
        XCTAssertTrue(note.contains("never say you can't"))
        XCTAssertTrue(note.contains("call schedule"))
        let unpinned = CalendarSpeech.phoneShowedNote(summary: a.summary, lensShown: false, schedulePinned: false, at: "11:58")
        XCTAssertFalse(unpinned.contains("schedule"), "no tool the session lacks")
        XCTAssertTrue(unpinned.contains("said it aloud"))
        XCTAssertFalse(unpinned.lowercased().contains("lens"))
    }

    // MARK: A denial is cut

    /// s1025 r2: a denial of access only: an access verb, then optional "your" / "the", then calendar or diary, with
    /// nothing else between, judged once its clause has ended. ("I'm not able to see your schedule" no longer counts:
    /// the review narrowed the nouns to calendar and diary.)
    func testCalendarDenialsAreRecognised() {
        for denial in ["I can't pull up your calendar from here, sorry.", "Sorry, I cannot access your calendar.",
                       "I don't have access to your diary.", "Unfortunately I can\u{2019}t open your calendar.",
                       "I can't pull up your calendar directly right now. You can read me", "I'm not able to see your calendar.",
                       "I can't access the calendar from here right now."] {
            XCTAssertTrue(CalendarDenial.isDenial(denial), denial)
        }
        for fine in ["Here's today: one all-day thing.", "Lens is off for now; I'll keep talking.",
                     "I can't hear you well; your calendar is on the lens.", "Your calendar shows one thing today.",
                     "I can only see a few weeks ahead.", "I can't find a reliable answer for that price.",
                     "I'm not able to see your schedule from here."] {
            XCTAssertFalse(CalendarDenial.isDenial(fine), fine)
        }
    }

    /// The review's five true replies (the C1 check compiled the round-1 matcher and every one was cut). None is a denial
    /// of access, so none is ever cut, on any turn, inside the window.
    func testTheReviewsFiveTrueRepliesAreNeverCut() {
        let trueReplies = ["I can't show your calendar right now.",                              // offRecordNotShownNote
                           "I can't see that far ahead in your calendar.",                       // beyondWindowNote
                           "I can't see anything on your calendar for tomorrow, so you're free.",
                           "I can't see any meetings on your calendar after three.",
                           "I can't check your work calendar, only the one on this phone."]
        for reply in trueReplies {
            XCTAssertFalse(CalendarDenial.isDenial(reply), reply)
            XCTAssertFalse(CalendarDenial.isDenial(reply, calendarTurn: true), reply)
            for limit in [false, true] {
                XCTAssertFalse(CalendarDenial.cuts(spoken: reply, shownAt: 100, now: 112, phoneCalendarLine: false,
                                                   limitNoted: limit, calendarTurn: true), reply)
            }
        }
        // The same verbs right before the calendar, with a limit word in the clause: still true replies.
        for reply in ["I can't see your calendar that far ahead.", "I can't access your calendar for work.",
                      "I can't open the calendar for any other account.", "I can't see your calendar beyond next month.",
                      "I can't check your calendar until the phone is unlocked."] {
            XCTAssertFalse(CalendarDenial.isDenial(reply, calendarTurn: true), reply)
        }
    }

    /// Round 1 missed "I can't pull your calendar up" and "I can't pull it up" (2 of main's 14 bench denials). The
    /// pronoun form counts only on a turn that asked about the calendar ("it" is the calendar there, not a page).
    func testTheMissedShapesAreCaught() {
        XCTAssertTrue(CalendarDenial.isDenial("I can't pull your calendar up right now. You can check it in your app."))
        XCTAssertTrue(CalendarDenial.isDenial("Sorry, I can\u{2019}t bring the diary up from here."))
        for pronoun in ["I can't pull it up right now. Check your phone's calendar app.",
                        "I can\u{2019}t pull it up from here right now, if you want I can help."] {
            XCTAssertTrue(CalendarDenial.isDenial(pronoun, calendarTurn: true), pronoun)
            XCTAssertFalse(CalendarDenial.isDenial(pronoun, calendarTurn: false), "another turn's 'it': \(pronoun)")
        }
    }

    /// The reply streams: a denial is judged only once its sentence has ended, so a limit word later in it still counts.
    /// s1025 r2 fix-up (skeptic must-fix): round 2 judged at the first clause mark, so "I can't see your calendar, your
    /// phone's locked." was cut at the comma; a limit anywhere in the sentence now keeps it.
    func testADenialIsJudgedOnlyOnceItsSentenceEnds() {
        XCTAssertFalse(CalendarDenial.isDenial("I can't see your calendar"), "the clause is still open")
        XCTAssertFalse(CalendarDenial.isDenial("I can't see your calendar that far"))
        XCTAssertFalse(CalendarDenial.isDenial("I can't see your calendar that far ahead, only a few weeks."))
        XCTAssertFalse(CalendarDenial.isDenial("I can't see your calendar, sorry"), "the sentence is still open")
        XCTAssertTrue(CalendarDenial.isDenial("I can't see your calendar, sorry."), "the sentence ended")
        XCTAssertFalse(CalendarDenial.isDenial("I can't see your calendar, your phone's locked."), "a limit after the comma")
    }

    /// s1025 r2 fix-up (skeptic should-fix): the last clause has no mark after it until the transcript's done event; it is
    /// judged then (`final`).
    func testTheLastClauseIsJudgedAtTheEnd() {
        XCTAssertFalse(CalendarDenial.isDenial("I can't see your calendar"))
        XCTAssertTrue(CalendarDenial.isDenial("I can't see your calendar", final: true))
        XCTAssertTrue(CalendarDenial.isDenial("Sorry I can't pull up your calendar right now", final: true))
        XCTAssertFalse(CalendarDenial.isDenial("I can't see your calendar that far ahead", final: true))
        XCTAssertFalse(CalendarDenial.isDenial("Here's today: one all-day thing", final: true))
        XCTAssertTrue(CalendarDenial.cuts(spoken: "I can't access your calendar", shownAt: 100, now: 110,
                                          phoneCalendarLine: false, final: true))
        XCTAssertFalse(CalendarDenial.cuts(spoken: "I can't access your calendar", shownAt: 100, now: 110,
                                           phoneCalendarLine: false))
    }

    /// s1025 r2 fix-up (skeptic must-fix): true replies round 2 still cut at their first clause mark. The lens-off ones
    /// mean what "I can't show your calendar" means (25 Oct: the lens dropped 11 s after the calendar was shown, inside
    /// the window); others name a limit after the comma, or a thing that is not the calendar itself (an entry, another
    /// device's calendar). None is ever cut, on any turn, whether the sentence or the transcript has ended.
    func testTrueRepliesAboutTheLensOrALimitAreNeverCut() {
        let trueReplies = [
            "I can't pull up your calendar on the lens right now, but you've got one thing today.",
            "I can't bring your calendar up on the lens at the moment, the lens is off.",
            "Sorry, I can't pull it up on the lens right now, but today is clear.",
            "I can't see your calendar, your phone's locked.",
            "I can't read your calendar out loud here, but it's on your lens.",
            "I couldn't find the calendar entry for your dentist appointment.",
            "I can't see the calendar on your Mac, just the one on this phone.",
            "I can't pull up your calendar on the glasses right now, so here it is: one thing today.",
            "I can't put your calendar on the display, the lens is reconnecting.",
            "I can't open the calendar invite from here.",
            "I can't see the calendar notes for that meeting.",
            "I can't check your calendar right now because your phone is locked.",
            "I can't read your calendar aloud, it's private to the lens.",
            "I can't see your calendar events past next month.",
        ]
        for reply in trueReplies {
            for final in [false, true] {
                XCTAssertFalse(CalendarDenial.isDenial(reply, calendarTurn: true, final: final), reply)
                XCTAssertFalse(CalendarDenial.cuts(spoken: reply, shownAt: 100, now: 111, phoneCalendarLine: false,
                                                   calendarTurn: true, final: final), reply)
            }
        }
    }

    /// s1025 r2 re-check (should-fix): with the lens off, a true reply may name the lens or a limit only in its next
    /// sentence ("I can't pull up your calendar right now. The lens is off, but you're free all afternoon."): round 2's
    /// fix-up cut it at its first sentence, so the wearer heard only that and then silence. While the lens is unavailable
    /// a denial is judged once the sentence after it has ended (or at the transcript's done event), and never when any
    /// sentence names the lens, the glasses, a display or screen, or a limit. Streamed word by word, then at done.
    func testWithTheLensOffALimitInTheNextSentenceKeepsTheReply() {
        let trueReplies = [
            "I can't pull up your calendar right now. The lens is off, but you're free all afternoon.",
            "I can't see your calendar right now. Your phone is locked.",
            "I can't bring your calendar up right now. Nothing shows on the glasses, but you have one thing at four.",
            "I can't pull up your calendar at the moment. The display is off; you're free until six.",
            "I can't open your calendar right now. It won't go on the screen while the lens is off.",
        ]
        for reply in trueReplies {
            for prefix in Self.wordPrefixes(reply) {
                XCTAssertFalse(CalendarDenial.isDenial(prefix, calendarTurn: true, lensOff: true), prefix)
                XCTAssertFalse(CalendarDenial.cuts(spoken: prefix, shownAt: 100, now: 111, phoneCalendarLine: false,
                                                   calendarTurn: true, lensOff: true), prefix)
            }
            XCTAssertFalse(CalendarDenial.isDenial(reply, calendarTurn: true, final: true, lensOff: true), reply)
            XCTAssertFalse(CalendarDenial.cuts(spoken: reply, shownAt: 100, now: 111, phoneCalendarLine: false,
                                               calendarTurn: true, final: true, lensOff: true), reply)
        }
        // With the lens on, the first sentence alone is still a denial once it ends (unchanged).
        XCTAssertTrue(CalendarDenial.isDenial("I can't pull up your calendar right now. The lens"))
    }

    /// The same guard with the lens off still cuts a denial: once the sentence after it has ended with no lens or limit
    /// word, or at the done event when it is the reply's only sentence.
    func testWithTheLensOffADenialIsCutAfterItsNextSentence() {
        let first = "I can't pull up your calendar right now."
        XCTAssertFalse(CalendarDenial.isDenial(first, lensOff: true), "its next sentence may name the lens")
        XCTAssertFalse(CalendarDenial.isDenial(first + " Try again", lensOff: true), "the next sentence is still open")
        XCTAssertTrue(CalendarDenial.isDenial(first + " Try again in a bit.", lensOff: true))
        XCTAssertTrue(CalendarDenial.cuts(spoken: first + " Try again in a bit.", shownAt: 100, now: 112,
                                          phoneCalendarLine: false, lensOff: true))
        XCTAssertTrue(CalendarDenial.isDenial(first, final: true, lensOff: true), "the only sentence, at the done event")
        XCTAssertTrue(CalendarDenial.isDenial("I can't access your calendar", final: true, lensOff: true))
        XCTAssertFalse(CalendarDenial.cuts(spoken: first + " Try again in a bit.", shownAt: 100, now: 112,
                                           phoneCalendarLine: false, limitNoted: true, lensOff: true), "a limit turn")
    }

    /// Every word-by-word prefix of `text` (as the transcript streams).
    private static func wordPrefixes(_ text: String) -> [String] {
        let words = text.split(separator: " ", omittingEmptySubsequences: false)
        return (1...words.count).map { words.prefix($0).joined(separator: " ") }
    }

    /// s1025 r2 fix-up (skeptic should-fix): denial shapes round 1's two-word filler caught and round 2 missed: an adverb
    /// or "seem to" before the verb, "direct access", a product name before calendar, "what's in", "I don't have your
    /// calendar". Each is cut once its sentence ends.
    func testDenialsWithAnAdverbOrAProductNameAreCaught() {
        let denials = [
            "I can't actually see your calendar.",
            "I can't directly access your calendar.",
            "I can't seem to pull up your calendar right now.",
            "I can't currently see your calendar.",
            "I can't really check your calendar from here.",
            "I don't have direct access to your calendar.",
            "I don't have access to your Google Calendar.",
            "I can't see what's in your calendar.",
            "I can't check that, I don't have your calendar.",
            "Unfortunately, I'm unable to just open your iPhone calendar at the moment.",
        ]
        for denial in denials {
            XCTAssertTrue(CalendarDenial.isDenial(denial), denial)
            XCTAssertTrue(CalendarDenial.cuts(spoken: denial, shownAt: 100, now: 112, phoneCalendarLine: false), denial)
        }
    }

    /// s1025 r2 re-check (nit): denial wordings the guard still missed: an adverb between "don't" / "do not" and "have" or
    /// between "not" and "able to", "direct calendar access", "any access" ("any" is otherwise a limit word), and on a
    /// calendar turn "access / see / open / check it" when it is the reply's first sentence (later in a reply, "it" is
    /// often an event's link or invite). Each is cut once its sentence ends; the same verbs about the lens, a limit or
    /// another thing are never cut.
    func testTheRecheckMissedDenialShapesAreCaught() {
        for denial in ["I don't currently have access to your calendar.", "I don't actually have access to your calendar.",
                       "I do not have direct calendar access.", "I don't have any access to your calendar.",
                       "I'm not actually able to see your calendar."] {
            XCTAssertTrue(CalendarDenial.isDenial(denial), denial)
            XCTAssertTrue(CalendarDenial.cuts(spoken: denial, shownAt: 100, now: 112, phoneCalendarLine: false), denial)
            XCTAssertFalse(CalendarDenial.isDenial(String(denial.dropLast())), "the sentence is still open: \(denial)")
        }
        for pronoun in ["I can't access it.", "I can't see it right now.", "I can't check that for you.",
                        "I can't open it from here.", "Sorry, I can't access it right now."] {
            XCTAssertTrue(CalendarDenial.isDenial(pronoun, calendarTurn: true), pronoun)
            XCTAssertFalse(CalendarDenial.isDenial(pronoun, calendarTurn: false), "another turn's 'it': \(pronoun)")
        }
        for fine in ["I don't actually have access to your work calendar.", "I can't see it on the lens right now.",
                     "I don't have any access to the calendar on your Mac.",
                     "You've got the dentist at four. It has a video link, but I can't open it.",
                     "I can't check that far ahead.", "I'm not actually able to see your calendar beyond next month."] {
            for final in [false, true] {
                XCTAssertFalse(CalendarDenial.isDenial(fine, calendarTurn: true, final: final), fine)
            }
        }
    }

    /// The window: a denial is cut only shortly after the phone showed the calendar with full access, never on a turn
    /// whose `schedule` answer said a true limit (off the record, beyond the read window, a locked phone).
    func testDenialGuardActsOnlyAfterTheCalendarWasShown() {
        XCTAssertTrue(CalendarDenial.cuts(spoken: "I can't pull up your calendar right now.", shownAt: 100, now: 112,
                                          phoneCalendarLine: false))
        XCTAssertFalse(CalendarDenial.cuts(spoken: "I can't pull up your calendar right now.", shownAt: nil, now: 112,
                                           phoneCalendarLine: false), "never shown: the model may be right")
        XCTAssertFalse(CalendarDenial.cuts(spoken: "I can't pull up your calendar right now.", shownAt: 100,
                                           now: 100 + CalendarDenial.window + 1, phoneCalendarLine: false))
        XCTAssertFalse(CalendarDenial.cuts(spoken: "I can't see your calendar yet. Open Aster on your phone to allow it.",
                                           shownAt: 100, now: 101, phoneCalendarLine: true), "the phone's own access line")
        XCTAssertFalse(CalendarDenial.cuts(spoken: "I can't pull up your calendar right now.", shownAt: 100, now: 112,
                                           phoneCalendarLine: false, limitNoted: true), "a limit turn")
    }

    /// The `schedule` answers that tell the model to say a true limit: a reply on that turn is never cut.
    func testScheduleLimitNotesAreRecognised() {
        let limits: [JSONValue] = [
            ["shown": false, "off_record": true, "note": .string(CalendarSpeech.offRecordNotShownNote)],
            ["error": "beyond_window", "note": .string(CalendarSpeech.beyondWindowNote)],
            ["items": [], "shown": true, "calendar": "unverified", "note": .string(CalendarSpeech.unverifiedNote)],
            ["error": "unavailable", "note": .string(CalendarSpeech.unavailableNote)],
            ["error": "off_record", "note": "This conversation is off the record. Do not save; say so in a few words."],
            ["items": [], "shown": true, "calendar_access": "not_allowed", "access_line": .string(CalendarSpeech.offLine)],
            // s1025 r2 re-check (should-fix): the lens is off and nothing was shown.
            ["items": [], "shown": false, "note": .string(CalendarSpeech.lensOffNote)],
        ]
        for output in limits { XCTAssertTrue(CalendarDenial.honestLimit(output), "\(output)") }
        let fine: [JSONValue] = [["items": [], "shown": true, "note": .string(CalendarSpeech.shownNote)],
                                 ["shown": true, "off_record": true, "note": .string(CalendarSpeech.offRecordNote)],
                                 ["items": [], "shown": false]]
        for output in fine { XCTAssertFalse(CalendarDenial.honestLimit(output), "\(output)") }
    }

    /// r2 (on main, not in the S1023 build of 25 Oct) already cuts a tagged phone line that runs off script: the lens
    /// line hijacked into a calendar denial shares none of the line's words (synthetic denial wording).
    func testR2CutsTheLensLineTurnedIntoADenial() {
        let lens = "Lens is off for now; I'll keep talking."
        if case .diverged = ScriptedLineGuard.verdict(expected: lens, spoken: "I can't open your diary from here right now, but") {
        } else {
            XCTFail("the hijacked line diverges")
        }
        XCTAssertEqual(ScriptedLinePolicy.rule(reason: "lens_lost").lineClass, .status)
        XCTAssertEqual(ScriptedLinePolicy.rule(reason: CalendarSpeech.lineReason).lineClass, .answer)
    }
}
