// Track cal (s1023 C1, C4): the calendar by voice: phrase shapes, the one date parser (Critique M11), routing, the
// turn book's four orders (B1), the kept model card (B2), quiet mode (B3), the batch frame (M10), precedence (m17),
// the spoken lines and the import wire. Synthetic phrases only. Nothing here is hardware-verified.

import XCTest

final class CalendarVoiceTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!

    private func at(_ s: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)!
    }

    private func day(_ intent: CalendarIntent?, now: Date) -> LocalDay? {
        guard let intent, case .success(let q) = ScheduleQueryParser.resolve(intent.args, now: now, zone: london) else { return nil }
        return q.day
    }

    // MARK: Shapes

    func testExplicitShowPhrasesMatchToday() {
        for phrase in ["pull up my calendar", "Can you pull up a calendar for me?", "bring up the calendar please",
                       "show me my diary", "open my agenda", "my calendar", "Aster, show me my calendar",
                       "could you pull up my schedule", "Hey Aster, can you show my calendar", "what's on my calendar",
                       "check my calendar", "show me my day", "what does my day look like", "Put up my calendar."] {
            let i = CalendarVoice.parse(phrase)
            XCTAssertEqual(i?.form, .show, phrase)
            XCTAssertEqual(i?.args.ask, .day, phrase)
            XCTAssertEqual(i?.args.day, "today", phrase)
        }
        XCTAssertEqual(CalendarVoice.parse("show me my week")?.args.ask, .week)
        XCTAssertEqual(CalendarVoice.parse("what does my week look like")?.args.ask, .week)
        XCTAssertEqual(CalendarVoice.parse("pull up my calendar for tomorrow")?.args.day, "tomorrow")
        XCTAssertEqual(CalendarVoice.parse("show my calendar for next week")?.args, ScheduleToolArgs(ask: .week, day: "next monday"))
        XCTAssertEqual(CalendarVoice.parse("what does friday look like")?.args.day, "friday")
        XCTAssertEqual(CalendarVoice.parse("pull up my diary for next tuesday")?.range, "next_weekday")
    }

    func testQuestionFormsAreNotExplicit() {
        let cases: [(String, ScheduleToolArgs)] = [
            ("what's on tomorrow", ScheduleToolArgs(ask: .day, day: "tomorrow")),
            ("What's on today?", ScheduleToolArgs(ask: .day, day: "today")),
            ("what have I got on today", ScheduleToolArgs(ask: .day, day: "today")),
            ("what have i got on", ScheduleToolArgs(ask: .day, day: "today")),
            ("what do I have on friday", ScheduleToolArgs(ask: .day, day: "friday")),
            ("what's on this week", ScheduleToolArgs(ask: .week)),
            ("anything on tomorrow", ScheduleToolArgs(ask: .day, day: "tomorrow")),
            ("am I free at 3", ScheduleToolArgs(ask: .free, time: "3")),
            ("am I free tomorrow at half four", ScheduleToolArgs(ask: .free, day: "tomorrow", time: "half four")),
            ("am I busy at 3pm tomorrow", ScheduleToolArgs(ask: .free, day: "tomorrow", time: "3pm")),
            ("am i free at 15:30", ScheduleToolArgs(ask: .free, time: "15:30")),
            ("am I free", ScheduleToolArgs(ask: .free)),
            ("am I busy tomorrow", ScheduleToolArgs(ask: .day, day: "tomorrow")),
            ("what's my next class", ScheduleToolArgs(ask: .next, query: "class")),
            ("when's my next lecture", ScheduleToolArgs(ask: .next, query: "lecture")),
            ("when is my next lab", ScheduleToolArgs(ask: .next, query: "lab")),
            ("what's my next meeting", ScheduleToolArgs(ask: .next)),
            ("where am I meant to be", ScheduleToolArgs(ask: .now)),
            ("where should i be right now", ScheduleToolArgs(ask: .now)),
            ("is my day free", ScheduleToolArgs(ask: .day, day: "today")),
        ]
        for (phrase, args) in cases {
            let i = CalendarVoice.parse(phrase)
            XCTAssertEqual(i?.form, .question, phrase)
            XCTAssertEqual(i?.args, args, phrase)
        }
    }

    func testOtherSpeechDoesNotMatch() {
        for phrase in ["I need to pull up my calendar later", "the calendar app is broken", "what's on TV tonight please no",
                       "show me the train times", "what's the date", "am I free to talk", "what do I have",
                       "what's on", "pull up my calendar for next month", "what's on the 5th", "show me a calendar of events in Leeds",
                       "my calendar is a mess", "is the dentist free", "what's next",
                       String(repeating: "pull up my calendar ", count: 7)] {
            XCTAssertNil(CalendarVoice.parse(phrase), phrase)
        }
    }

    /// Critique M11: one date parser. The voice words resolve exactly as the tool's own day words on a fixed Monday,
    /// Thursday and Sunday (today counts for day / week; "next monday" is never today).
    func testRangeWordsResolveLikeTheToolOnFixedDays() {
        for now in [at("2026-10-19T09:00:00+01:00"), at("2026-10-22T13:40:00+01:00"), at("2026-10-25T20:00:00Z")] {
            for (phrase, toolDay) in [("pull up my calendar for tomorrow", "tomorrow"), ("show my calendar for friday", "friday"),
                                      ("what's on next monday", "next monday"), ("what's on sunday", "sunday"),
                                      ("show me my calendar for this thursday", "this thursday"), ("what's on today", "today")] {
                let voice = day(CalendarVoice.parse(phrase), now: now)
                guard case .success(let q) = ScheduleQueryParser.resolve(ScheduleToolArgs(ask: .day, day: toolDay), now: now, zone: london)
                else { return XCTFail(toolDay) }
                XCTAssertNotNil(voice, phrase)
                XCTAssertEqual(voice, q.day, "\(phrase) at \(now)")
            }
            // "next week" is the week after this one, whatever the day.
            guard let intent = CalendarVoice.parse("what's on next week"),
                  case .success(let q) = ScheduleQueryParser.resolve(intent.args, now: now, zone: london), let d = q.day
            else { return XCTFail("next week") }
            XCTAssertEqual(d.monday, LocalDay.of(now, in: london).monday.adding(days: 7))
        }
    }

    // MARK: Route and turn book (Critique B1)

    func testRouteDecisionTable() {
        let show = CalendarVoice.parse("pull up my calendar")!
        let question = CalendarVoice.parse("what's on tomorrow")!
        XCTAssertEqual(CalendarRoute.decide(show, schedulePinned: true, claimed: false), .phone("explicit"))
        XCTAssertEqual(CalendarRoute.decide(show, schedulePinned: false, claimed: false), .phone("explicit"))
        XCTAssertEqual(CalendarRoute.decide(question, schedulePinned: true, claimed: false), .model("schedule_pinned"))
        XCTAssertEqual(CalendarRoute.decide(question, schedulePinned: false, claimed: false), .phone("schedule_not_pinned"))
        XCTAssertEqual(CalendarRoute.decide(show, schedulePinned: false, claimed: true), .none("already_shown"))
        XCTAssertTrue(CalendarRoute.addressedEnough(strict: false, containsName: false, addressed: true))
        XCTAssertFalse(CalendarRoute.addressedEnough(strict: true, containsName: false, addressed: true), "strict needs the name")
        XCTAssertTrue(CalendarRoute.addressedEnough(strict: true, containsName: true, addressed: false))
        XCTAssertFalse(CalendarRoute.addressedEnough(strict: false, containsName: false, addressed: false), "side talk")
    }

    /// B1(d): the four orders of the phone path and the model's `schedule` call.
    func testTurnBookFourOrders() {
        let sig = "day:2026-10-22"
        // 1. The tool call streamed, then the transcript: the phone stays out; the tool presents.
        var book = CalendarTurnBook()
        book.claimForTool(turn: 1)
        XCTAssertFalse(book.claimForPhone(turn: 1, signature: sig))
        XCTAssertEqual(CalendarRoute.decide(CalendarVoice.parse("pull up my calendar")!, schedulePinned: true,
                                            claimed: book.claimed(turn: 1) != nil), .none("already_shown"))
        XCTAssertEqual(book.toolStep(turn: 1, signature: sig, onLens: false), .present)
        XCTAssertEqual(CalendarShown.presented(sent: true, quiet: false, access: .full, unverified: false).speak, true)
        // 2. The transcript while the call streams: the phone claims first; the call that streams after does not take over.
        book = CalendarTurnBook()
        XCTAssertTrue(book.claimForPhone(turn: 2, signature: sig))
        book.claimForTool(turn: 2)
        XCTAssertEqual(book.claimed(turn: 2)?.by, .phone)
        // 3. ...and the response the phone cancelled still completed: same request -> no send, no speech.
        let step = book.toolStep(turn: 2, signature: sig, onLens: false)
        XCTAssertEqual(step, .phoneShown)
        let skipped = CalendarShown.skipped(step, quiet: false, access: .full)
        XCTAssertEqual(skipped?.speak, false)
        XCTAssertEqual(skipped?.by, .phone)
        XCTAssertEqual(skipped.flatMap(CalendarSpeech.toolNote), CalendarSpeech.phoneShownNote)
        // 4. The tool call, then a late transcript: decided as already shown; the tool's own answer is spoken.
        book = CalendarTurnBook()
        book.claimForTool(turn: 3)
        XCTAssertEqual(book.toolStep(turn: 3, signature: sig, onLens: false), .present)
        XCTAssertEqual(book.toolStep(turn: 3, signature: sig, onLens: true), .alreadyUp, "the same request is never sent twice")
        XCTAssertEqual(CalendarShown.skipped(.alreadyUp, quiet: false, access: .full)?.speak, true)
        // A new turn starts clean.
        XCTAssertNil(book.claimed(turn: 4))
        XCTAssertTrue(book.claimForPhone(turn: 4, signature: sig))
    }

    /// Critique M10: a different request in the same turn replaces the frame; the same one is skipped.
    func testTurnBookSignatures() {
        var book = CalendarTurnBook()
        XCTAssertTrue(book.claimForPhone(turn: 1, signature: "day:2026-10-22"))
        XCTAssertEqual(book.toolStep(turn: 1, signature: "free:1/60", onLens: false), .present)
        XCTAssertEqual(book.claimed(turn: 1)?.signatures, ["day:2026-10-22", "free:1/60"])
        XCTAssertNil(book.claimed(turn: 1)?.sent, "on its way")
        book.noteSent(turn: 1, true)
        XCTAssertTrue(book.agendaUp(turn: 1, onLens: true))
        book.reset()
        XCTAssertNil(book.claimed(turn: 1))
        XCTAssertFalse(book.decided(turn: 1))
    }

    /// Review fix: only the phone's own request is "phone shown", and only while its frame is coming, up or could not
    /// go up; a request the tool put up is up (the model answers); a frame that is gone, or a failed send, goes up again.
    func testTurnBookKnowsWhoPutEachRequestUp() {
        var book = CalendarTurnBook()
        XCTAssertTrue(book.claimForPhone(turn: 1, signature: "day:a"))
        XCTAssertEqual(book.toolStep(turn: 1, signature: "free:b", onLens: true), .present)
        book.noteSent(turn: 1, true)
        XCTAssertEqual(book.toolStep(turn: 1, signature: "free:b", onLens: true), .alreadyUp, "the tool's own: the model answers")
        XCTAssertEqual(book.toolStep(turn: 1, signature: "day:a", onLens: true), .phoneShown)
        XCTAssertEqual(CalendarShown.skipped(.alreadyUp, quiet: false, access: .full)?.speak, true)
        // The tool's frame is gone from the lens (Done, its 60 s): the same request goes up again.
        XCTAssertEqual(book.toolStep(turn: 1, signature: "free:b", onLens: false), .present)
        // The tool's send failed (the lens was off): the same request goes up again, not "already up".
        book = CalendarTurnBook()
        XCTAssertEqual(book.toolStep(turn: 2, signature: "day:c", onLens: false), .present)
        book.noteSent(turn: 2, false)
        XCTAssertEqual(book.toolStep(turn: 2, signature: "day:c", onLens: false), .present)
        XCTAssertEqual(book.claimed(turn: 2)?.signatures, ["day:c"], "listed once")
        XCTAssertNil(book.claimed(turn: 2)?.sent, "on its way again")
        // The phone's own send failed: it said the key item aloud, so the tool stays silent for it. s1025 r2 re-check
        // (should-fix): and its answer never says the request is on the lens (`phoneSaid`, not `phoneShown`).
        book = CalendarTurnBook()
        XCTAssertTrue(book.claimForPhone(turn: 3, signature: "day:d"))
        book.noteSent(turn: 3, false)
        XCTAssertEqual(book.toolStep(turn: 3, signature: "day:d", onLens: false), .phoneSaid)
        let said = CalendarShown.skipped(.phoneSaid, quiet: false, access: .full)
        XCTAssertEqual(said?.speak, false, "the tool stays silent for it")
        XCTAssertEqual(said?.shown, false, "nothing went up")
        XCTAssertEqual(said?.by, .phone)
        XCTAssertEqual(said.flatMap(CalendarSpeech.toolNote), CalendarSpeech.phoneSaidNote)
        // The phone's frame went up and is gone (a typed C2 turn keeps the turn number): asked again, it goes up again
        // and is the tool's from then on (its model answers a repeat).
        book = CalendarTurnBook()
        XCTAssertTrue(book.claimForPhone(turn: 4, signature: "day:e"))
        book.noteSent(turn: 4, true)
        XCTAssertEqual(book.toolStep(turn: 4, signature: "day:e", onLens: false), .present)
        XCTAssertEqual(book.claimed(turn: 4)?.by, .tool)
        book.noteSent(turn: 4, true)
        XCTAssertEqual(book.toolStep(turn: 4, signature: "day:e", onLens: true), .alreadyUp)
    }

    /// Critique B2: while this turn's agenda is up, a model card (except choices) is kept off the lens.
    func testModelCardsAreKeptOffWhileTheAgendaIsUp() {
        var book = CalendarTurnBook()
        XCTAssertFalse(book.keepsAgenda(againstCardKind: "fact", turn: 1, onLens: true), "nothing up")
        XCTAssertTrue(book.claimForPhone(turn: 1, signature: "day:x"))
        for kind in ["fact", "points", "answer", "list", "figure"] {
            XCTAssertTrue(book.keepsAgenda(againstCardKind: kind, turn: 1, onLens: false), "on its way: \(kind)")
        }
        XCTAssertFalse(book.keepsAgenda(againstCardKind: "choices", turn: 1, onLens: true))
        XCTAssertFalse(book.keepsAgenda(againstCardKind: "fact", turn: 2, onLens: true), "another turn")
        book.noteSent(turn: 1, true)
        XCTAssertTrue(book.keepsAgenda(againstCardKind: "fact", turn: 1, onLens: true), "up")
        // Review fix: Done, its 60 s or another card took it off: nothing is held back for the rest of the turn (a
        // typed C2 turn keeps the wearer turn number, so "this turn" alone would hold every later card).
        XCTAssertFalse(book.keepsAgenda(againstCardKind: "fact", turn: 1, onLens: false), "gone from the lens")
        XCTAssertFalse(book.agendaUp(turn: 1, onLens: false))
        book.noteSent(turn: 1, false)
        XCTAssertFalse(book.keepsAgenda(againstCardKind: "fact", turn: 1, onLens: true), "the frame never went up: the card may")
        XCTAssertTrue(CalendarSpeech.keptNote.contains("Do not call show_card"))
        // m19: the phone's own line is recognised by its create reason.
        XCTAssertTrue(CalendarSpeech.isPhoneLine(CalendarSpeech.lineReason))
        XCTAssertTrue(ScriptedResponse.isScripted(reason: CalendarSpeech.lineReason), "a fixed line: no tools")
        XCTAssertFalse(CalendarSpeech.isPhoneLine("tools"))
    }

    /// Critique B3 (review fix): only the replies the frame answers keep their quiet text off the lens; a search
    /// result or a notice in the same turn is new content.
    func testQuietTextKeptOffOnlyForTheFramesOwnReplies() {
        XCTAssertTrue(CalendarSpeech.frameAnswers(nil))
        XCTAssertTrue(CalendarSpeech.frameAnswers(.wearerVoice))
        XCTAssertTrue(CalendarSpeech.frameAnswers(.wearerText))
        XCTAssertTrue(CalendarSpeech.frameAnswers(.phone(reason: "tools")))
        XCTAssertTrue(CalendarSpeech.frameAnswers(.phone(reason: "repair")))
        XCTAssertTrue(CalendarSpeech.frameAnswers(.phone(reason: CalendarSpeech.lineReason)))
        for reason in ["quick_result", "longer_look_result", "notice", "reconnected", "lens_status"] {
            XCTAssertFalse(CalendarSpeech.frameAnswers(.phone(reason: reason)), reason)
        }
    }

    /// Critique B3: quiet mode with the frame up asks for no reply (a text reply would replace the frame).
    func testQuietModeWithTheFrameUpAsksForNoReply() {
        XCTAssertFalse(CalendarShown.presented(sent: true, quiet: true, access: .full, unverified: false).speak)
        XCTAssertTrue(CalendarShown.presented(sent: false, quiet: true, access: .full, unverified: false).speak, "nothing up: answer")
        XCTAssertTrue(CalendarShown.presented(sent: true, quiet: false, access: .full, unverified: false).speak)
        XCTAssertEqual(CalendarShown.skipped(.alreadyUp, quiet: true, access: .full)?.speak, false)
        XCTAssertNil(CalendarShown.skipped(.present, quiet: true, access: .full))
        XCTAssertEqual(CalendarSpeech.toolNote(CalendarShown(shown: true, by: .tool, speak: false, quiet: true)), CalendarSpeech.quietNote)
        XCTAssertEqual(CalendarSpeech.toolNote(CalendarShown(shown: false, by: .tool, speak: true)), nil, "not shown: the M5 lines")
    }

    // MARK: Batch, import wire, precedence

    func testBatchGivesOneFrame() {
        let sat = CalendarRequest(.day(LocalDay(year: 2026, month: 10, day: 24)))
        let sun = CalendarRequest(.day(LocalDay(year: 2026, month: 10, day: 25)))
        let free = CalendarRequest(.free(start: Date(timeIntervalSince1970: 1_790_000_000), minutes: 60))
        XCTAssertEqual(CalendarBatch.frameRequest([sat, sun])?.kind, .days([sat, sun].compactMap {
            if case .day(let d) = $0.kind { return d } else { return nil }
        }))
        XCTAssertEqual(CalendarBatch.frameRequest([sat, free]), free, "otherwise the last call wins")
        XCTAssertEqual(CalendarBatch.frameRequest([sat, sat]), sat)
        XCTAssertNil(CalendarBatch.frameRequest([]))
        let span = CalendarBatch.frameRequest([sat, sun])!
        XCTAssertTrue(CalendarBatch.covers(span, sat))
        XCTAssertTrue(CalendarBatch.covers(span, sun))
        XCTAssertFalse(CalendarBatch.covers(free, sat))
        XCTAssertEqual(span.signature, "days:2026-10-24,2026-10-25")
    }

    func testImportWireOnForTheCalendarWithMemoryAuto() {
        XCTAssertTrue(CalendarImportWire.on(flagMemoryImport: false, flagCalendarVoice: true, memoryAuto: true))
        XCTAssertTrue(CalendarImportWire.on(flagMemoryImport: true, flagCalendarVoice: false, memoryAuto: true))
        XCTAssertFalse(CalendarImportWire.on(flagMemoryImport: false, flagCalendarVoice: false, memoryAuto: true),
                       "both off: the F2 session")
        XCTAssertFalse(CalendarImportWire.on(flagMemoryImport: true, flagCalendarVoice: true, memoryAuto: false),
                       "the server applies import with memory auto only")
        XCTAssertTrue(ExperienceSettings().flagCalendarVoice, "on by default")
        // Tolerant decoding: an install from before the switch gets it on.
        let old = try? JSONDecoder().decode(ExperienceSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(old?.flagCalendarVoice, true)
    }

    /// Critique m17: a voice command wins over the calendar, and the calendar's words never trip the date card.
    func testPrecedenceWithCommandsAndPhoneIntents() {
        for command in ["what's next", "show that again", "next", "stop"] {
            XCTAssertNotNil(VoiceCommandParser.parse(command), command)
            XCTAssertNil(CalendarVoice.parse(command), command)
        }
        XCTAssertNil(PhoneIntentCards.intent("what's on today"))
        XCTAssertNil(CalendarVoice.parse("what's today"), "the date card's phrase stays the date card's")
        XCTAssertEqual(PhoneIntentCards.intent("what's today"), .date)
    }

    // MARK: Speech

    private func agenda(_ layout: LensAgenda.Layout, hero: LensAgenda.Hero?, rows: Int = 2, empty: String? = nil) -> LensAgenda {
        var a = LensAgenda(layout: layout, title: "Today · Thu 22 Oct", hero: hero, emptyLine: empty, signature: "s")
        a.rows = (0..<rows).map { LensAgenda.Row(lead: "16:0\($0)", title: "Lab session \($0)", trailing: "Room 1.12") }
        a.counts.items = rows + (hero == nil ? 0 : 1)
        a.rangeWord = "today"
        return a
    }

    private let dentist = LensAgenda.Hero(kind: .next, label: "Next", heading: "14:00", title: "Dentist", detail: "Harley St",
                                          time: nil, spokenWhen: "at 14:00")

    func testSpokenLinesAreShortAndNeverNameATitleWhileShown() {
        let day = agenda(.day, hero: dentist)
        XCTAssertEqual(CalendarSpeech.line(day, context: CalendarSpeech.Context()), "Here's today. Next at 14:00.")
        var friday = agenda(.day, hero: LensAgenda.Hero(kind: .first, label: "First", heading: "09:00", title: "Standup",
                                                        time: nil, spokenWhen: "at 09:00"), rows: 2)
        friday.rangeWord = "Friday"
        XCTAssertEqual(CalendarSpeech.line(friday, context: CalendarSpeech.Context()), "Here's Friday: three things, first at 09:00.")
        var evening = agenda(.day, hero: nil, rows: 0, empty: "Nothing else today")
        evening.ahead = [LensAgenda.Row(lead: "09:00", title: "Standup")]
        XCTAssertEqual(CalendarSpeech.line(evening, context: CalendarSpeech.Context()), "Nothing else today. Tomorrow starts at 09:00.")
        var week = agenda(.week, hero: LensAgenda.Hero(kind: .next, label: "Next", heading: "Fri 09:00", title: "Standup",
                                                       time: nil, spokenWhen: "on Friday at 09:00"), rows: 0)
        week.rangeWord = "this week"
        XCTAssertEqual(CalendarSpeech.line(week, context: CalendarSpeech.Context()), "Here's your week. Next on Friday at 09:00.")
        let busy = agenda(.free, hero: LensAgenda.Hero(kind: .busy, label: "", heading: "Busy", title: "Dentist", time: nil))
        XCTAssertEqual(CalendarSpeech.line(busy, context: CalendarSpeech.Context()), "You're busy then.")
        let free = agenda(.free, hero: LensAgenda.Hero(kind: .free, label: "", heading: "Free", time: nil, spokenUntil: "until 16:00"))
        XCTAssertEqual(CalendarSpeech.line(free, context: CalendarSpeech.Context()), "You're free then, until 16:00.")
        var noClass = agenda(.next, hero: nil, rows: 0, empty: "No classes coming up")
        noClass.classesOnly = true
        XCTAssertEqual(CalendarSpeech.line(noClass, context: CalendarSpeech.Context()), "No classes coming up.")
        for a in [day, friday, evening, week, busy, free, noClass] {
            let line = CalendarSpeech.line(a, context: CalendarSpeech.Context()) ?? ""
            XCTAssertLessThanOrEqual(line.split(separator: " ").count, 12, line)
            XCTAssertFalse(line.contains("Dentist") || line.contains("Standup") || line.contains("Lab"), "no title while shown: \(line)")
        }
        // Quiet: the frame is the answer.
        XCTAssertNil(CalendarSpeech.line(day, context: CalendarSpeech.Context(quiet: true)))
        // The lens could not take it: the key item aloud; the title only with Private things on the lens off.
        XCTAssertEqual(CalendarSpeech.line(day, context: CalendarSpeech.Context(lensShown: false)), "Next at 14:00.")
        XCTAssertEqual(CalendarSpeech.line(day, context: CalendarSpeech.Context(lensShown: false, privateToLens: false)),
                       "Next at 14:00, Dentist.")
        // Review fix: quiet mode with no frame up still gets the key item (the model's reply was cancelled; the quiet
        // fallback speaks a text reply the lens cannot take), never a title with Private things on the lens on.
        XCTAssertEqual(CalendarSpeech.line(day, context: CalendarSpeech.Context(quiet: true, lensShown: false)), "Next at 14:00.")
    }

    func testAccessAndLockedLines() {
        let empty = agenda(.day, hero: nil, rows: 0, empty: "Nothing found")
        XCTAssertEqual(CalendarSpeech.line(empty, context: CalendarSpeech.Context(access: .undetermined)), CalendarSpeech.undeterminedLine)
        XCTAssertEqual(CalendarSpeech.line(empty, context: CalendarSpeech.Context(access: .denied)), CalendarSpeech.offLine)
        // The timetable still answers; the access line goes once with it.
        let withTimetable = agenda(.day, hero: dentist)
        XCTAssertEqual(CalendarSpeech.line(withTimetable, context: CalendarSpeech.Context(sayAccess: true, access: .denied)),
                       "Here's today. Next at 14:00. " + CalendarSpeech.offLine)
        // Critique B5: an empty read while locked never says free or nothing.
        var locked = agenda(.day, hero: nil, rows: 0, empty: "Nothing found")
        locked.unverified = true
        let line = CalendarSpeech.line(locked, context: CalendarSpeech.Context()) ?? ""
        XCTAssertEqual(line, CalendarSpeech.lockedLine)
        XCTAssertFalse(line.lowercased().contains("free") || line.lowercased().contains("nothing"))
        XCTAssertEqual(CalendarSpeech.accessLine(.full), nil)
        XCTAssertEqual(CalendarSpeech.things(1), "one thing")
        XCTAssertEqual(CalendarSpeech.things(12), "12 things")
    }
}
