// Wave 2 capture (C1): the capture phrases (docs/wave2/capture-design.md §2.1 with Critique B2), their precedence
// against the other phone parsers, the short replies while a capture card is up, and the `capture_event` arguments.
// Synthetic phrases only. Nothing here is hardware-verified.

import XCTest

final class CaptureVoiceTests: XCTestCase {
    /// Every capture phrase of these tests; the precedence test runs the other phone parsers over all of them.
    private let calendarPhrases = [
        "add this to my calendar", "put that in my diary", "stick this in my calendar", "save this event", "save the date",
        "add this poster to my calendar", "can you add what I'm looking at to my calendar please",
        "aster add this to my agenda", "Aster, pop that on my calendar.", "save this to my calendar",
        "make an event from this flyer", "add that as an event", "calendar this", "add these tickets to my diary",
        "Hey Aster, could you put the letter in my calendar?", "add what's in front of me to my calendar",
        "Add what is in front of me to the calendar.", "save that appointment", "add this one to my google calendar",
    ]
    private let reminderPhrases = [
        "remind me about this", "remind me of that", "set a reminder for this", "add this to my reminders",
        "don't let me forget this flyer", "make sure I don't forget this letter", "put that in my reminders",
        "Aster, remind me about this poster.", "create a reminder about that ticket",
    ]
    private let tailPhrases = [
        "add this to my calendar for Friday", "add this poster to my calendar on Monday at 9", "remind me about this tomorrow",
        "remind me about this at half four", "save the date for next Saturday", "put that in my diary at 7:30pm tonight",
        "add this to my calendar at 9 a.m. tomorrow",
    ]
    private let inFrontOfMePhrases = ["add what's in front of me to my calendar", "Add what is in front of me to the calendar."]

    // MARK: Forms

    func testCalendarFormsMatch() {
        for phrase in calendarPhrases {
            let intent = CaptureVoice.parse(phrase)
            XCTAssertEqual(intent?.want, .calendar, phrase)
            XCTAssertNil(intent?.dayWords, phrase)
            XCTAssertNil(intent?.timeWords, phrase)
        }
        XCTAssertEqual(CaptureVoice.parse("save the date")?.form, "save_the_date")
        XCTAssertEqual(CaptureVoice.parse("put that in my diary")?.form, "put_in")
    }

    func testReminderFormsMatch() {
        for phrase in reminderPhrases {
            XCTAssertEqual(CaptureVoice.parse(phrase)?.want, .reminder, phrase)
        }
        XCTAssertEqual(CaptureVoice.parse("remind me about this")?.form, "remind_about")
    }

    /// Critique B2: a named physical thing is worth a photo; a bare this/that (or "save the date") may mean what Aster
    /// just said.
    func testReferentKind() {
        for phrase in ["add this poster to my calendar", "put the letter in my diary",
                       "can you add what I'm looking at to my calendar", "add what i am looking at to my calendar",
                       "add what's in front of me to my calendar", "remind me about this flyer",
                       "don't let me forget this flyer", "add the ticket here to my calendar",
                       "add these tickets to my calendar", "make an event from that invitation",
                       "put this sign in my diary", "add that whiteboard to my calendar"] {
            XCTAssertEqual(CaptureVoice.parse(phrase)?.referent, .physical, phrase)
        }
        for phrase in ["add this to my calendar", "add that to my calendar", "put these in my diary",
                       "add those to my calendar", "save this event", "save the date", "remind me about that",
                       "add this one to my calendar", "add that card to my calendar", "calendar this",
                       "set a reminder for this", "save that appointment for friday"] {
            XCTAssertEqual(CaptureVoice.parse(phrase)?.referent, .bare, phrase)
        }
        for phrase in inFrontOfMePhrases { XCTAssertEqual(CaptureVoice.parse(phrase)?.inFrontOfMe, true, phrase) }
        XCTAssertEqual(CaptureVoice.parse("add what I'm looking at to my calendar")?.inFrontOfMe, false)
        XCTAssertEqual(CaptureVoice.parse("add this poster to my calendar")?.inFrontOfMe, false)
    }

    /// A shape that fits only with a tail the date parser can't read gives way to the next shape that fits the whole
    /// utterance: "add this deadline" + "to my reminders" is not a calendar ask with a bad tail.
    func testAnUnreadableTailFallsThroughToTheNextShape() {
        let deadline = CaptureVoice.parse("add this deadline to my reminders")
        XCTAssertEqual(deadline?.want, .reminder)
        XCTAssertEqual(deadline?.form, "add_to_reminders")
        XCTAssertNil(deadline?.dayWords)
        let appointment = CaptureVoice.parse("Aster, add that appointment to my reminders for Friday")
        XCTAssertEqual(appointment?.form, "add_to_reminders")
        XCTAssertEqual(appointment?.dayWords, "friday")
        let date = CaptureVoice.parse("add this date as an event")
        XCTAssertEqual(date?.want, .calendar)
        XCTAssertEqual(date?.form, "add_as_event")
        XCTAssertEqual(CaptureVoice.parse("save this event for friday")?.form, "save_noun")
        XCTAssertNil(CaptureVoice.parse("add this deadline to my shopping list"))
    }

    /// The day and time words go through the one date parser; a tail it can't read is no match, never "today".
    func testTailDayAndTimeWords() {
        let friday = CaptureVoice.parse("add this to my calendar for Friday")
        XCTAssertEqual(friday?.dayWords, "friday")
        XCTAssertNil(friday?.timeWords)
        XCTAssertEqual(ScheduleQueryParser.day(friday?.dayWords), .weekday(5))

        let monday = CaptureVoice.parse("add this poster to my calendar on Monday at 9")
        XCTAssertEqual(monday?.dayWords, "monday")
        XCTAssertEqual(monday?.timeWords, "9")
        XCTAssertEqual(monday?.referent, .physical)
        XCTAssertEqual(ScheduleQueryParser.day(monday?.dayWords), .weekday(1))
        XCTAssertEqual(ScheduleQueryParser.time(monday?.timeWords)?.hour, 9)

        let tomorrow = CaptureVoice.parse("remind me about this tomorrow")
        XCTAssertEqual(tomorrow?.want, .reminder)
        XCTAssertEqual(tomorrow?.dayWords, "tomorrow")
        XCTAssertEqual(ScheduleQueryParser.day(tomorrow?.dayWords), .offset(1))

        let halfFour = CaptureVoice.parse("remind me about this at half four")
        XCTAssertNil(halfFour?.dayWords)
        XCTAssertEqual(halfFour?.timeWords, "half four")
        XCTAssertEqual(ScheduleQueryParser.time(halfFour?.timeWords)?.hour, 16)
        XCTAssertEqual(ScheduleQueryParser.time(halfFour?.timeWords)?.minute, 30)

        XCTAssertEqual(ScheduleQueryParser.day(CaptureVoice.parse("save the date for next Saturday")?.dayWords), .nextWeekday(6))
        let tonight = CaptureVoice.parse("put that in my diary at 7:30pm tonight")
        XCTAssertEqual(tonight?.dayWords, "tonight")
        XCTAssertEqual(ScheduleQueryParser.time(tonight?.timeWords)?.hour, 19)
        let morning = CaptureVoice.parse("add this to my calendar at 9 a.m. tomorrow")
        XCTAssertEqual(morning?.dayWords, "tomorrow")
        XCTAssertEqual(ScheduleQueryParser.time(morning?.timeWords)?.hour, 9)

        for phrase in tailPhrases {
            let intent = CaptureVoice.parse(phrase)
            XCTAssertNotNil(intent, phrase)
            if let day = intent?.dayWords { XCTAssertNotNil(ScheduleQueryParser.day(day), phrase) }
            if let time = intent?.timeWords { XCTAssertNotNil(ScheduleQueryParser.time(time), phrase) }
        }
        for phrase in ["add this to my calendar and also tell me the weather", "add this to my calendar on the 5th",
                       "remind me about this next month", "add this to my calendar for the weekend",
                       "add this to my calendar at some point", "remind me about this in an hour",
                       "put that in my diary for whenever"] {
            XCTAssertNil(CaptureVoice.parse(phrase), phrase)
        }
    }

    func testNonCapturesDoNotMatch() {
        XCTAssertNotNil(CaptureVoice.parse("add this to my calendar"), "control")
        for phrase in ["I need to add this to my calendar later", "add milk to my shopping list", "what's on my calendar",
                       "pull up my calendar", "remind me to call Mum at 5", "remember this", "save this", "what's this",
                       "add this to my shopping list", "my calendar is full this week", "save this photo",
                       "add the date to my calendar", "can you add this", "remind me",
                       String(repeating: "add this to my calendar ", count: 6)] {
            XCTAssertNil(CaptureVoice.parse(phrase), phrase)
        }
    }

    /// "it" may mean an event in the conversation: the model's (design §2.1).
    func testItIsLeftToTheModel() {
        XCTAssertNotNil(CaptureVoice.parse("remind me about this"), "control")
        for phrase in ["add it to my calendar", "remind me about it", "put it in my diary", "save it to my calendar",
                       "add it to my reminders"] {
            XCTAssertNil(CaptureVoice.parse(phrase), phrase)
        }
    }

    /// Bare "don't let me forget" forms belong to auto-learning and the model; only a named thing is a capture.
    func testBareForgetFormsAreLeftToTheModel() {
        XCTAssertEqual(CaptureVoice.parse("don't let me forget this flyer")?.want, .reminder, "control")
        for phrase in ["don't let me forget this", "make sure I don't forget that", "dont let me forget that",
                       "make sure I don't forget this one"] {
            XCTAssertNil(CaptureVoice.parse(phrase), phrase)
        }
        // ConversationPolicy.looksLikeSaveRequest matches only the first wording (the plan's rules_check #6, corrected).
        XCTAssertTrue(VoiceCommandParser.looksLikeSaveRequest("don't let me forget this"))
        XCTAssertFalse(VoiceCommandParser.looksLikeSaveRequest("make sure I don't forget that"))
    }

    // MARK: Precedence (the calendar parser, the phone voice commands)

    func testPrecedenceWithOtherPhoneParsers() {
        let phrases = calendarPhrases + reminderPhrases + tailPhrases
        for phrase in phrases {
            XCTAssertNotNil(CaptureVoice.parse(phrase), phrase)
            XCTAssertNil(CalendarVoice.parse(phrase), phrase)
            let command = VoiceCommandParser.parse(phrase)
            if inFrontOfMePhrases.contains(phrase) {
                // ConversationPolicy parseContained reads these as "what am I looking at": C10 lets a claimed capture win.
                XCTAssertEqual(command, .look, phrase)
                XCTAssertTrue(CaptureVoice.overlapsLookCommand(phrase), phrase)
            } else {
                XCTAssertNil(command, phrase)
                XCTAssertFalse(CaptureVoice.overlapsLookCommand(phrase), phrase)
            }
        }
        XCTAssertNil(CaptureVoice.parse("pull up my calendar"))
        XCTAssertNil(CaptureVoice.parse("show me my calendar for friday"))
        XCTAssertFalse(CaptureVoice.overlapsLookCommand("what's in front of me"), "the look itself is not a capture")
    }

    /// The cross product's parts (288 phrases): every verb form, every kind of referent, every tail.
    private let crossThings = ["this", "that one", "these tickets", "this poster", "the letter", "the screen",
                               "what I'm looking at", "what's in front of me"]
    private let crossVerbs: [(String, String)] = [
        ("add ", " to my calendar"), ("put ", " in my diary"), ("put ", " on my calendar"), ("pop ", " on my agenda"),
        ("save ", " to my calendar"), ("make an event from ", ""), ("add ", " as an event"),
        ("remind me about ", ""), ("set a reminder for ", ""), ("add ", " to my reminders"),
        ("don't let me forget ", ""), ("make sure I don't forget ", ""),
    ]
    private let crossTails = ["", " tomorrow", " on friday at 10"]

    /// Every verb form crossed with every kind of referent and tail: the calendar parser never claims one, and the only
    /// phone voice commands inside them are the look overlap and "put the screen on …" (VoiceCommandParser's lens-on
    /// wording), which a voice command wins (cal m17).
    func testEveryFormTimesEveryReferentKeepsPrecedence() {
        let things = crossThings
        let verbs = crossVerbs
        var voiceCommandWins: [String] = []
        for (head, rest) in verbs {
            for thing in things {
                for tail in crossTails {
                    let phrase = head + thing + rest + tail
                    XCTAssertNil(CalendarVoice.parse(phrase), phrase)
                    let intent = CaptureVoice.parse(phrase)
                    let command = VoiceCommandParser.parse(phrase)
                    if let command, command != .look {
                        XCTAssertNil(intent, phrase)
                        voiceCommandWins.append(phrase)
                        continue
                    }
                    let forgetForm = head.contains("forget")
                    let bare = thing == "this" || thing == "that one"
                    if forgetForm, bare {
                        XCTAssertNil(intent, phrase)
                        continue
                    }
                    XCTAssertNotNil(intent, phrase)
                    XCTAssertEqual(command == .look, thing == "what's in front of me", phrase)
                    XCTAssertEqual(CaptureVoice.overlapsLookCommand(phrase), command == .look, phrase)
                    XCTAssertEqual(intent?.referent, bare ? .bare : .physical, phrase)
                }
            }
        }
        XCTAssertFalse(voiceCommandWins.isEmpty)
        for phrase in voiceCommandWins { XCTAssertTrue(phrase.hasPrefix("put the screen on"), phrase) }
    }

    // MARK: Precedence (leave-now's parser, the weather and time card, the phone-intent chain)

    /// A synthetic trip, built the way LeaveVoiceTests builds one: the 10:00 ML lecture at Bush House on Mon 26 Oct 2026.
    private var leaveTrip: LeaveTrip {
        let start = LocalDay(year: 2026, month: 10, day: 26).at("10:00", in: TimeZone(identifier: "Europe/London")!)!
        return LeaveTrip(key: LeaveTrips.tripKey(sourceId: "cal-ml", start: start), title: "ML lecture", start: start,
                         end: start.addingTimeInterval(3600), placeText: "Bush House, Strand, London", placeTitle: "Bush House",
                         source: .calendar)
    }

    private let leavePlace = LeavePlace(coordinate: LeaveCoordinate(51.5131, -0.1172), name: "Bush House", source: .geo)

    /// The chain's claim query with each entry's real parser, as ConversationController+IntentChain asks it (the meeting
    /// brief and the day brief are still empty slots). `lookSetAside`: the voice command `.look` does not claim, C10's rule
    /// for a turn the capture claims.
    private func claimant(_ utterance: String, lookSetAside: Bool = false) -> PhoneIntentClaimant? {
        let trip = leaveTrip
        let place = leavePlace
        return PhoneIntentChain.claimant(of: utterance, voiceCommand: { said in
            guard let command = VoiceCommandParser.parse(said) else { return false }
            return !(lookSetAside && command == .look)
        }, matches: { entry, said in
            switch entry {
            case .meetingBrief, .dayBrief: return false
            case .calendar: return CalendarVoice.parse(said) != nil
            case .capture: return CaptureVoice.parse(said) != nil
            case .leave: return LeaveVoice.intent(said, trip: trip, place: place) != nil
            case .phoneIntentCard: return PhoneIntentCards.intent(said, city: "London") != nil
            }
        })
    }

    /// The plan's C1 rows for leave-now's parser, added at the merge that brought it (main 9c32dc8): no capture phrase is a
    /// leave question or a weather or time ask, and the phone-intent chain gives every one to capture, except the
    /// in-front-of-me forms, which stay the voice command's (`.look`): C10 lets a claimed capture win there, pinned by
    /// `overlapsLookCommand`. A leave ask is never a capture. The day brief's rows wait for the brief.
    func testPrecedenceWithLeaveNowAndThePhoneIntentChain() {
        let trip = leaveTrip
        // Controls: the leave parser answers for this trip, and the weather and time parser is live.
        XCTAssertEqual(LeaveVoice.intent("when should I leave", trip: trip, place: leavePlace)?.form, .when, "control")
        XCTAssertEqual(PhoneIntentCards.intent("what time is it", city: "London"), .time, "control")
        for phrase in calendarPhrases + reminderPhrases + tailPhrases {
            XCTAssertNotNil(CaptureVoice.parse(phrase), phrase)
            XCTAssertNil(LeaveVoice.intent(phrase, trip: trip, place: leavePlace), phrase)
            XCTAssertNil(PhoneIntentCards.intent(phrase, city: "London"), phrase)
            if inFrontOfMePhrases.contains(phrase) {
                // VoiceCommandParser reads these as "what am I looking at", and a voice command runs before the chain.
                XCTAssertEqual(VoiceCommandParser.parse(phrase), .look, phrase)
                XCTAssertEqual(claimant(phrase), .voiceCommand, phrase)
                XCTAssertTrue(CaptureVoice.overlapsLookCommand(phrase), phrase)
                // With the look set aside (C10), capture is the first entry that claims them.
                XCTAssertEqual(claimant(phrase, lookSetAside: true), .entry(.capture), phrase)
            } else {
                XCTAssertEqual(claimant(phrase), .entry(.capture), phrase)
            }
        }
        // Leave asks are never a capture, so capture's slot ahead of leave in the chain never takes one.
        for ask in ["when should I leave", "what time do I need to leave for my 10:00", "am I going to be late"] {
            XCTAssertNil(CaptureVoice.parse(ask), ask)
            XCTAssertNotEqual(claimant(ask), .entry(.capture), ask)
        }
        XCTAssertEqual(claimant("when should I leave"), .entry(.leave))
        XCTAssertEqual(claimant("am I going to be late"), .entry(.leave))
    }

    /// The same rows over the generated cross product (testEveryFormTimesEveryReferentKeepsPrecedence's 288 phrases):
    /// leave-now's parser and the weather and time card claim none of them, and the chain gives every capture to
    /// capture. The voice command keeps its own: "put the screen on …" (the lens-on wording) and the look overlap,
    /// which capture claims once the look is set aside (C10). Nobody claims the bare forget forms: the model answers
    /// them. The day brief's parser joins `claimant` when the brief lands, and these rows then cover it too.
    func testEveryFormTimesEveryReferentInThePhoneIntentChain() {
        let trip = leaveTrip
        var toCapture = 0, lookOverlap = 0, voiceCommand = 0, nobody = 0
        for (head, rest) in crossVerbs {
            for thing in crossThings {
                for tail in crossTails {
                    let phrase = head + thing + rest + tail
                    XCTAssertNil(LeaveVoice.intent(phrase, trip: trip, place: leavePlace), phrase)
                    XCTAssertNil(PhoneIntentCards.intent(phrase, city: "London"), phrase)
                    switch (CaptureVoice.parse(phrase) != nil, VoiceCommandParser.parse(phrase)) {
                    case (true, .look?):
                        XCTAssertEqual(claimant(phrase), .voiceCommand, phrase)
                        XCTAssertEqual(claimant(phrase, lookSetAside: true), .entry(.capture), phrase)
                        lookOverlap += 1
                    case (true, nil):
                        XCTAssertEqual(claimant(phrase), .entry(.capture), phrase)
                        toCapture += 1
                    case (true, .some(let command)):
                        XCTFail("a capture inside the voice command \(command): \(phrase)")
                    case (false, .some):
                        XCTAssertEqual(claimant(phrase), .voiceCommand, phrase)
                        voiceCommand += 1
                    case (false, nil):
                        XCTAssertNil(claimant(phrase), phrase)
                        nobody += 1
                    }
                }
            }
        }
        // 288 = 237 straight to capture + 36 look overlaps (one referent, every form and tail)
        //     + 3 "put the screen on …" + 12 bare forget forms (two forms, two bare referents, every tail).
        XCTAssertEqual(crossVerbs.count * crossThings.count * crossTails.count, 288)
        XCTAssertEqual([toCapture, lookOverlap, voiceCommand, nobody], [237, 36, 3, 12])
    }

    // MARK: Short replies while a capture card is up

    func testCommandsNeedTheirContext() {
        for phrase in ["yes", "Yes please.", "yeah", "yep", "add it", "Aster, add it", "go ahead", "okay", "sure", "save it",
                       "put it in", "yes add it"] {
            XCTAssertEqual(CaptureVoice.command(phrase, context: .confirm), .add, phrase)
        }
        for phrase in ["no", "nope", "cancel", "never mind", "no thanks", "not now", "don't add it", "skip it", "leave it"] {
            XCTAssertEqual(CaptureVoice.command(phrase, context: .confirm), .cancel, phrase)
            XCTAssertEqual(CaptureVoice.command(phrase, context: .choose(2)), .cancel, phrase)
        }
        XCTAssertNil(CaptureVoice.command("undo", context: .confirm))
        XCTAssertNil(CaptureVoice.command("2", context: .confirm))
        XCTAssertNil(CaptureVoice.command("yes I think we should add it to the calendar later tonight", context: .confirm))

        // Pick card.
        XCTAssertEqual(CaptureVoice.command("2", context: .choose(2)), .pick(1))
        XCTAssertEqual(CaptureVoice.command("the first one", context: .choose(2)), .pick(0))
        XCTAssertEqual(CaptureVoice.command("number two", context: .choose(3)), .pick(1))
        XCTAssertEqual(CaptureVoice.command("Aster, the second one", context: .choose(2)), .pick(1))
        XCTAssertEqual(CaptureVoice.command("3", context: .choose(3)), .pick(2))
        XCTAssertEqual(CaptureVoice.command("third", context: .choose(3)), .pick(2))
        XCTAssertNil(CaptureVoice.command("3", context: .choose(2)))
        XCTAssertNil(CaptureVoice.command("three", context: .choose(2)))
        XCTAssertNil(CaptureVoice.command("2", context: .choose(1)))
        XCTAssertNil(CaptureVoice.command("yes", context: .choose(2)), "which one?")
        for phrase in ["all", "all of them", "add them all", "add all"] {
            XCTAssertEqual(CaptureVoice.command(phrase, context: .choose(2)), .all, phrase)
            XCTAssertEqual(CaptureVoice.command(phrase, context: .choose(3)), .all, phrase)
        }
        XCTAssertEqual(CaptureVoice.command("both", context: .choose(2)), .all)
        XCTAssertEqual(CaptureVoice.command("add both", context: .choose(2)), .all)
        XCTAssertNil(CaptureVoice.command("both", context: .choose(3)), "both of three names two of them")
        XCTAssertEqual(CaptureVoice.command("all three", context: .choose(3)), .all)
        XCTAssertNil(CaptureVoice.command("all three", context: .choose(2)))

        // Added card (or within the voice undo window).
        for phrase in ["undo", "undo that", "remove it", "remove that", "take it out", "take that out", "delete it"] {
            XCTAssertEqual(CaptureVoice.command(phrase, context: .added(undoable: true)), .undo, phrase)
            XCTAssertNil(CaptureVoice.command(phrase, context: .added(undoable: false)), phrase)
            XCTAssertNil(CaptureVoice.command(phrase, context: .confirm), phrase)
        }
        XCTAssertNil(CaptureVoice.command("yes", context: .added(undoable: true)))
        XCTAssertNil(CaptureVoice.command("cancel", context: .added(undoable: true)))

        // No capture card: nothing is a capture command.
        for phrase in ["yes", "undo", "2", "all", "cancel"] { XCTAssertNil(CaptureVoice.command(phrase, context: .none), phrase) }
    }

    // MARK: Tool arguments

    func testToolArgsLenient() {
        XCTAssertEqual(CaptureToolArgs.parse("{}"), CaptureToolArgs(want: .calendar, source: .camera))
        XCTAssertEqual(CaptureToolArgs.parse("not json"), CaptureToolArgs())

        let words = CaptureToolArgs.parse(#"{"want":"reminder","source":"words","title":"Call Mum","day":"friday","time":"9am"}"#)
        XCTAssertEqual(words, CaptureToolArgs(want: .reminder, source: .words, title: "Call Mum", day: "friday", time: "9am"))

        let unknown = CaptureToolArgs.parse(#"{"want":"calendar","colour":"red","nested":{"a":1},"title":"  Car boot sale  "}"#)
        XCTAssertEqual(unknown, CaptureToolArgs(want: .calendar, source: .camera, title: "Car boot sale"))

        let long = CaptureToolArgs.parse(#"{"title":"\#(String(repeating: "Northbridge Hackathon ", count: 4))","day":"wednesday 12th of november","time":"half past four in the afternoon"}"#)
        XCTAssertEqual(long.title?.count, CaptureToolArgs.titleCap)
        XCTAssertEqual(long.title, "Northbridge Hackathon Northbridge Hackathon Northbridge Hack")
        XCTAssertEqual(CaptureToolArgs.titleCap, 60)
        XCTAssertLessThanOrEqual(long.day?.count ?? 99, 12)
        XCTAssertLessThanOrEqual(long.time?.count ?? 99, 12)
        XCTAssertEqual(long.day, "wednesday 12")

        XCTAssertEqual(CaptureToolArgs.parse(#"{"want":42}"#).want, .calendar)
        XCTAssertEqual(CaptureToolArgs.parse(#"{"want":"alarm","source":7}"#), CaptureToolArgs())
        XCTAssertEqual(CaptureToolArgs.parse(#"{"want":"Reminder","source":"WORDS"}"#), CaptureToolArgs(want: .reminder, source: .words))
        XCTAssertNil(CaptureToolArgs.parse(#"{"title":"   ","day":""}"#).title)
        XCTAssertNil(CaptureToolArgs.parse(#"{"title":"   ","day":""}"#).day)
    }
}
