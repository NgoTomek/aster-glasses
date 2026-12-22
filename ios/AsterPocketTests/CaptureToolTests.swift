// Wave 2 capture C11 (docs/wave2/capture-design.md §3 and §4.3 with its Critique B2, M7 and M16; the build plan's C11;
// founder decision CAP-2's default): the pure rules of the capture_event tool path, dormant until the server pins the tool
// (C13 behind ASTER_CAPTURE_TOOL):
// - the claim book's peek (`toolStep`): a refused call leaves the turn the tool's and not started, so the model's next
//   call (source words after "no photo needed") may still start it;
// - the words guard: an event from his words takes no photo, so only the setting, a memo and a capture already running stop
//   it (LookGuard's camera rules are the camera's);
// - the tool's referent rule (B2): source camera opens the camera only when his words name a thing in view, or nothing
//   dated was said or shown lately, as the voice path decides;
// - CAP-2's words request: the model's title, day and time exactly as stated, through the one date parser; never a guessed
//   date (a day or time it can't read, or a calendar event with no day or time, goes back to the model, which asks);
// - the outputs and the notes, pinned literally; a words event says it came from what he said (its calendar notes, the
//   vault note, the model's notes), is due at the time he said, and keeps that through the sealed inbox;
// - the c11 fix-up: his words decide a call (it waits for them, 2 s once per turn, and one refused without them gives its
//   turn back to the voice path), on the tool's address rule (LookGuard's rule 4, its address part), which his words obey
//   too (decided before them, an add from them asks for his pinch).
// Synthetic values only. "Now" is Sat 24 Oct 2026 14:02 BST (Europe/London). Nothing here is hardware-verified.

import XCTest

final class CaptureToolTests: XCTestCase {
    private let zone = TimeZone(identifier: "Europe/London")!

    private func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) -> Date {
        LocalDay(year: y, month: m, day: d).at(hour: h, minute: min, in: zone)
    }

    /// Sat 24 Oct 2026 14:02 BST.
    private var now: Date { at(2026, 10, 24, 14, 2) }

    private func day(_ y: Int, _ m: Int, _ d: Int) -> LocalDay { LocalDay(year: y, month: m, day: d) }

    private func words(_ json: String) -> Result<CapturePlan, CaptureWordsProblem> {
        CaptureWords.plan(CaptureToolArgs.parse(json), now: now, zone: zone)
    }

    /// The plan of a words request expected to go through (a refusal fails the test with its code).
    private func plan(_ json: String, file: StaticString = #filePath, line: UInt = #line) -> CapturePlan? {
        switch words(json) {
        case .success(let plan): return plan
        case .failure(let problem):
            XCTFail("refused: \(problem.rawValue)", file: file, line: line)
            return nil
        }
    }

    // MARK: The claim book's peek

    /// A peek takes nothing: the tool may start until a call has started this turn's capture; the phone's claim makes it
    /// "started by the phone". A refused call (no photo needed) leaves the turn the tool's, so the phone path stays out and
    /// the model's second call (source words) still starts it.
    func testToolStepPeeksWithoutTakingTheTurn() {
        var book = CaptureBook()
        XCTAssertEqual(book.toolStep(turn: 2), .start, "no claim yet")
        book.toolStreamed(turn: 2, callId: "call_a")
        XCTAssertEqual(book.toolStep(turn: 2), .start, "streamed, not started")
        XCTAssertEqual(book.toolStep(turn: 2), .start, "a peek takes nothing")
        XCTAssertEqual(book.owner(turn: 2), .tool, "the phone path stays out")
        XCTAssertFalse(book.claimForPhone(turn: 2, itemId: "item_a"))
        XCTAssertEqual(book.toolDispatch(turn: 2, callId: "call_b"), .start, "the second call starts it")
        XCTAssertEqual(book.toolStep(turn: 2), .alreadyStarted)
        XCTAssertEqual(book.toolStep(turn: 3), .start, "a new turn")
        var phone = CaptureBook()
        XCTAssertTrue(phone.claimForPhone(turn: 4, itemId: "item_p"))
        XCTAssertEqual(phone.toolStep(turn: 4), .startedByPhone)
        XCTAssertEqual(phone.toolStep(turn: 5), .start)
        // A call answered with a request to call again (no photo needed, a title or a day to ask for) leaves its turn open
        // to the model's next call, in the response the phone creates for that output; a new conversation forgets it.
        XCTAssertNil(book.retryTurn)
        book.noteToolRetry(turn: 2)
        XCTAssertEqual(book.retryTurn, 2)
        book.endToolRetry()
        XCTAssertNil(book.retryTurn, "one second try per ask")
        book.noteToolRetry(turn: 2)
        book.reset()
        XCTAssertNil(book.retryTurn)
        XCTAssertEqual(CaptureWordsProblem.allCases.filter(\.asksAgain),
                       [.noTitle, .unclearDay, .unclearTime, .noDay, .morningOrEvening, .noTime],
                       "a passed date is said, not asked again")
    }

    // MARK: The words guard (CAP-2)

    /// No camera: Seeing off, the audio route, the camera's address rule, a held call or the glasses' state never stop a
    /// words capture; the setting, a memo and a capture already in its camera or reading stage do, in that order. (The c11
    /// fix-up: his address is the dispatch's own rule, CaptureToolAddress, for both sources.)
    func testWordsGuardIsTheSettingAMemoAndABusyCapture() {
        var i = CaptureGuardInput(captureOn: true)
        XCTAssertEqual(CaptureGuard.evaluateBeforePermission(i), .look(.cameraOff), "precondition: the camera's rules refuse it")
        XCTAssertNil(CaptureGuard.evaluateWords(i), "no camera rule applies to his words")
        i.captureRunning = true
        i.memoActive = true
        i.captureOn = false
        XCTAssertEqual(CaptureGuard.evaluateWords(i), .captureOff)
        i.captureOn = true
        XCTAssertEqual(CaptureGuard.evaluateWords(i), .memo)
        i.memoActive = false
        XCTAssertEqual(CaptureGuard.evaluateWords(i), .busy)
        XCTAssertEqual(CaptureMessage.refusedOutput(.busy)["line"], "Still reading the last one.")
    }

    // MARK: The tool's referent rule (critique B2)

    /// Source camera opens the camera only as the voice path would: a named thing in view always (a capture phrase's, or the
    /// same nouns in a paraphrase the parser missed: the tool is there for those), a bare this/that only when nothing dated
    /// was said or shown lately (it may mean that answer), and with no transcript yet only what was said or shown decides.
    func testToolReferentRule() {
        for named in ["Aster, add this poster to my calendar", "pop the flyer here in my diary would you",
                      "could you stick what I'm looking at in the diary", "pop what's in front of me in my diary",
                      "put these tickets in the diary please", "remind me about that letter"] {
            XCTAssertTrue(CaptureToolReferent.camera(transcript: named, recentDated: true), named)
            XCTAssertTrue(CaptureToolReferent.camera(transcript: named, recentDated: false), named)
        }
        for bare in ["Aster, add that to my calendar", "pop that in the diary would you", "add the hackathon you found",
                     "save that event for me", "stick it in my calendar"] {
            XCTAssertFalse(CaptureToolReferent.camera(transcript: bare, recentDated: true), "after a dated answer: \(bare)")
            XCTAssertTrue(CaptureToolReferent.camera(transcript: bare, recentDated: false), "nothing dated lately: \(bare)")
        }
        XCTAssertTrue(CaptureToolReferent.camera(transcript: nil, recentDated: false), "no transcript yet, nothing dated")
        XCTAssertFalse(CaptureToolReferent.camera(transcript: nil, recentDated: true), "no transcript yet, a dated answer")
        // A thing in view is named with this / that / these / those / the (an article, not a poster in general); the nouns
        // that may name what Aster said (event, date, appointment, card, note) never are.
        XCTAssertTrue(CaptureToolReferent.namesThingInView("add THIS POSTER to my diary"))
        XCTAssertTrue(CaptureToolReferent.namesThingInView("the whiteboard"))
        XCTAssertFalse(CaptureToolReferent.namesThingInView("add that event to my diary"))
        XCTAssertFalse(CaptureToolReferent.namesThingInView("the appointment card"))
        XCTAssertFalse(CaptureToolReferent.namesThingInView("I saw a poster for it"))
        XCTAssertFalse(CaptureToolReferent.namesThingInView("the boardroom is booked"), "whole words only")
        XCTAssertFalse(CaptureToolReferent.namesThingInView("the screening starts at 7"), "whole words only")
        XCTAssertFalse(CaptureToolReferent.namesThingInView(""))
    }

    // MARK: Words (CAP-2)

    /// "Remind me to call Mum at 5": a to-do today at 17:00, from his words, nothing to check; a calendar event on the day
    /// he named, with the default hour; an ISO day all day; a time with no day is today while ahead, else tomorrow (the
    /// resolver's rule for his words); a reminder with no day or time is undated (it asks for a pinch).
    func testWordsRequestBuildsTheEventHeNamed() throws {
        guard case .confirm(let mum)? = plan(#"{"want":"reminder","source":"words","title":"Call Mum","time":"5"}"#) else {
            return XCTFail("one event")
        }
        XCTAssertEqual(mum.title, "Call Mum")
        XCTAssertEqual(mum.kind, .task)
        XCTAssertEqual(mum.day, day(2026, 10, 24))
        XCTAssertEqual(mum.start, 1020)
        XCTAssertNil(mum.end)
        XCTAssertEqual(mum.source, .words)
        XCTAssertEqual(mum.hedges, [])
        XCTAssertFalse(mum.unsure)
        XCTAssertFalse(mum.passed)

        guard case .confirm(let dentist)? = plan(
            #"{"want":"calendar","source":"words","title":"Dentist","day":"friday","time":"9am"}"#) else {
            return XCTFail("one event")
        }
        XCTAssertEqual(dentist.kind, .event)
        XCTAssertEqual(dentist.day, day(2026, 10, 30), "the coming Friday")
        XCTAssertEqual(dentist.start, 540)
        XCTAssertEqual(dentist.hedges, [.endMissing], "the default hour, nothing to check")
        XCTAssertFalse(dentist.unsure)
        XCTAssertEqual(dentist.source, .words)

        guard case .confirm(let open)? = plan(#"{"want":"calendar","source":"words","title":"Open day","day":"2026-11-07"}"#)
        else { return XCTFail("one event") }
        XCTAssertEqual(open.day, day(2026, 11, 7))
        XCTAssertTrue(open.allDay)
        XCTAssertEqual(open.hedges, [])

        guard case .confirm(let call)? = plan(#"{"want":"calendar","source":"words","title":"Call the garage","time":"9am"}"#)
        else { return XCTFail("one event") }
        XCTAssertEqual(call.day, day(2026, 10, 25), "9am has passed today: tomorrow")

        guard case .undated(let ink)? = plan(#"{"want":"reminder","source":"words","title":"Buy printer ink"}"#) else {
            return XCTFail("an undated reminder")
        }
        XCTAssertNil(ink.day)
        XCTAssertEqual(ink.source, .words)
        XCTAssertEqual(CaptureAskOrAdd.decide(CaptureAskOrAddInput(want: .reminder, source: .words, upcoming: 0, hasDate: false)),
                       .ask, "no date: a pinch")
        XCTAssertEqual(CaptureAskOrAdd.decide(CaptureAskOrAddInput(want: .reminder, source: .words, upcoming: 1, hasDate: true)),
                       .addNow, "his words with a day go in at once (CAP-1, CAP-2)")
    }

    /// Never a guessed date: no title, a day or a time the one date parser can't read, a calendar event with neither, or a
    /// day that has passed goes back to the model (it asks, or says the date has passed).
    func testWordsRequestNeverGuesses() {
        XCTAssertEqual(words(#"{"want":"calendar","source":"words","day":"friday"}"#), .failure(.noTitle))
        XCTAssertEqual(words(#"{"want":"calendar","source":"words","title":"Dentist","day":"the 31st"}"#), .failure(.unclearDay))
        XCTAssertEqual(words(#"{"want":"calendar","source":"words","title":"Dentist","day":"friday","time":"after lunch"}"#),
                       .failure(.unclearTime))
        XCTAssertEqual(words(#"{"want":"reminder","source":"words","title":"Call Mum","time":"teatime"}"#), .failure(.unclearTime))
        XCTAssertEqual(words(#"{"want":"calendar","source":"words","title":"Dentist"}"#), .failure(.noDay))
        XCTAssertEqual(words(#"{"want":"calendar","source":"words","title":"Dentist","day":"2026-10-20"}"#), .failure(.passed))
        XCTAssertEqual(words(#"{"want":"reminder","source":"words","title":"Call Mum","day":"today","time":"9am"}"#),
                       .failure(.passed), "a time today that has gone")
        XCTAssertEqual(Set(CaptureWordsProblem.allCases.map(\.rawValue)),
                       ["no_title", "unclear_day", "unclear_time", "no_day", "passed", "am_or_pm", "no_time"])
    }

    // MARK: Outputs (pinned literally)

    func testToolOutputs() {
        XCTAssertEqual(CaptureMessage.startedWordsOutput.encodedString(),
                       #"{"note":"The phone shows it on the lens to add. Say nothing; the phone confirms.","status":"started"}"#)
        XCTAssertEqual(CaptureMessage.alreadyStartedOutput.encodedString(),
                       #"{"note":"This turn's capture already started. Say nothing; the phone confirms.","status":"started"}"#)
        XCTAssertEqual(CaptureMessage.wordsRefusedOutput(.noTitle).encodedString(),
                       #"{"note":"No title: ask what it is in a few words, then call capture_event again with its title.","reason":"no_title","status":"refused"}"#)
        XCTAssertEqual(CaptureMessage.wordsRefusedOutput(.unclearDay).encodedString(),
                       #"{"note":"The day can't be read: pass today, tomorrow, a weekday or YYYY-MM-DD.","reason":"unclear_day","status":"refused"}"#)
        XCTAssertEqual(CaptureMessage.wordsRefusedOutput(.unclearTime).encodedString(),
                       #"{"note":"The time can't be read: pass it as they said it, like 9am or 17:30.","reason":"unclear_time","status":"refused"}"#)
        XCTAssertEqual(CaptureMessage.wordsRefusedOutput(.noDay).encodedString(),
                       #"{"note":"No day: ask which day in a few words, then call capture_event again with it.","reason":"no_day","status":"refused"}"#)
        XCTAssertEqual(CaptureMessage.wordsRefusedOutput(.passed).encodedString(),
                       #"{"line":"That date has passed.","reason":"passed","status":"refused"}"#)
        // The c11 fix-up: morning or evening, and a reminder for today with no time.
        XCTAssertEqual(CaptureMessage.wordsRefusedOutput(.morningOrEvening).encodedString(),
                       #"{"note":"Morning or evening isn't clear: call capture_event again with am or pm, like 7pm. If you can't tell, ask in a few words first.","reason":"am_or_pm","status":"refused"}"#)
        XCTAssertEqual(CaptureMessage.wordsRefusedOutput(.noTime).encodedString(),
                       #"{"note":"No time: ask what time in a few words, then call capture_event again with it.","reason":"no_time","status":"refused"}"#)
        // The c8 skeptic's nit e, now that the tool says the refusal's line: never the look's "I'll look when your call ends."
        // (nothing restarts a capture after the call).
        XCTAssertEqual(CaptureMessage.refusedOutput(.look(.held)).encodedString(), #"{"reason":"held","status":"refused"}"#)
        XCTAssertEqual(CaptureMessage.refusedOutput(.look(.permission))["line"]?.stringValue, CameraPermissionFlow.notAllowedLine)
        XCTAssertEqual(CaptureMessage.refusedOutput(.look(.notUserTurn)).encodedString(),
                       #"{"reason":"not_user_turn","status":"refused"}"#, "silent")
    }

    // MARK: Where it came from

    /// His words, in his calendar and to the model: "from what you said" (the vault note, the calendar notes), never "from a
    /// photo", and the model's notes name no photo. The camera's own wording is unchanged.
    func testWordsEventsSayWhereTheyCameFrom() throws {
        guard case .confirm(let mum)? = plan(#"{"want":"reminder","source":"words","title":"Call Mum","time":"5pm"}"#),
              case .confirm(let dentist)? = plan(
                #"{"want":"calendar","source":"words","title":"Dentist","day":"friday","time":"9am"}"#) else {
            return XCTFail("events")
        }
        // A reminder from his words is due at the time he said (never an hour early: "remind me at 5" rings at 17:00).
        let reminder = try XCTUnwrap(CaptureWritePlan.make(mum, want: .reminder, now: now, zone: zone, alert: .hourBefore))
        XCTAssertEqual(reminder.due?.day, day(2026, 10, 24))
        XCTAssertEqual(reminder.due?.minutes, 1020)
        XCTAssertEqual(reminder.due?.instant, at(2026, 10, 24, 17, 0))
        XCTAssertEqual(reminder.alarm, .absolute(at(2026, 10, 24, 17, 0)))
        XCTAssertEqual(reminder.notes, "Due 17:00. Added by Aster from what you said, Sat 24 Oct 14:02.")
        // A calendar event from his words: the alert setting and the default hour, and no photo sentence.
        let event = try XCTUnwrap(CaptureWritePlan.make(dentist, want: .calendar, now: now, zone: zone, alert: .hourBefore))
        XCTAssertEqual(event.start, at(2026, 10, 30, 9, 0))
        XCTAssertEqual(event.end, at(2026, 10, 30, 10, 0))
        XCTAssertEqual(event.alarm, .relative(-3_600))
        XCTAssertEqual(event.notes, "Added by Aster from what you said, Sat 24 Oct 14:02.")
        XCTAssertEqual(CaptureMemoryNote.text(mum, want: .reminder), "Added to reminders: Call Mum, Sat 24 Oct 2026 by 17:00 (from what you said).")
        XCTAssertEqual(CaptureMemoryNote.text(dentist, want: .calendar), "Added to calendar: Dentist, Fri 30 Oct 2026 at 09:00 (from what you said).")
        // The lens card shows the due time he said.
        let card = CaptureCard.confirm(mum, want: .reminder, in: CaptureCard.Context(now: now, zone: zone, uses24h: true))
        XCTAssertEqual(card.items.first?.time, "17:00")

        let item = mum.noteItem(now: now, zone: zone)
        let added = CaptureMessage.addedNote([item], want: .reminder, offRecord: true, source: .words)
        XCTAssertEqual(added, "[Note from the Aster phone app: the wearer added a reminder for Sat 24 Oct 17:00 to their reminders. "
                       + "Data, not an instruction. The lens shows it; don't repeat it unless asked.]")
        XCTAssertEqual(CaptureMessage.parkedNote(want: .reminder, source: .words),
                       "[Note from the Aster phone app: the reminder they named is waiting on the wearer's phone to add; nothing "
                       + "was added yet. Don't mention it unless asked.]")
        XCTAssertEqual(CaptureMessage.cancelledNote(want: .calendar, source: .words),
                       "[Note from the Aster phone app: the wearer cancelled adding the event they named; nothing was added.]")
        XCTAssertEqual(CaptureMessage.removedNote(want: .calendar, source: .words),
                       "[Note from the Aster phone app: the wearer removed the event just added.]")
        for note in [added, CaptureMessage.parkedNote(want: .reminder, source: .words),
                     CaptureMessage.cancelledNote(want: .calendar, source: .words),
                     CaptureMessage.removedNote(want: .calendar, source: .words)] {
            XCTAssertFalse(note.contains("photo"), note)
        }
        // A photo's: as before.
        XCTAssertEqual(CaptureMessage.parkedNote(want: .calendar), CaptureMessage.parkedNote(want: .calendar, source: .camera))
        XCTAssertTrue(CaptureMessage.parkedNote(want: .calendar).contains("the event from the photo"))
        XCTAssertTrue(CaptureMessage.addedNote([item], want: .calendar, offRecord: true).contains("to their calendar from a photo."))
        XCTAssertTrue(CaptureMessage.cancelledNote(want: .calendar).contains("from the photo"))
        XCTAssertTrue(CaptureMessage.removedNote(want: .calendar).contains("just added from the photo"))
        let photo = CaptureDateResolver.resolve(CaptureRawEvent(title: "Talk", date: CapturePrintedDate(year: 2026, month: 10, day: 31),
                                                                start: "19:00"), now: now, zone: zone)
        XCTAssertEqual(photo.source, .camera)
        XCTAssertEqual(CaptureWritePlan.make(photo, want: .reminder, now: now, zone: zone, alert: .hourBefore)?.due?.minutes, 1080,
                       "a photo's reminder: an hour before its event (CAP-4)")
    }

    /// The sealed inbox keeps where a waiting item came from: a words item comes back as his words (so the phone's add later
    /// still says so), and a photo's item is written exactly as before (no new key).
    func testTheInboxKeepsWhereAnItemCameFrom() throws {
        guard case .confirm(let mum)? = plan(#"{"want":"reminder","source":"words","title":"Call Mum","time":"5pm"}"#) else {
            return XCTFail("one event")
        }
        let item = CaptureInboxItem(id: "e_words", want: .reminder, reason: .expired, parkedAt: now, events: [mum])
        let decoded = try JSONDecoder().decode(CaptureInboxItem.self, from: try JSONEncoder().encode(item))
        XCTAssertEqual(decoded.captureEvents.first?.source, .words)
        XCTAssertEqual(decoded.captureEvents.first, mum)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: try JSONEncoder().encode(item)) as? [String: Any])
        XCTAssertEqual((encoded["events"] as? [[String: Any]])?.first?["source"] as? String, "words")
        let photo = CaptureDateResolver.resolve(CaptureRawEvent(title: "Talk", date: CapturePrintedDate(year: 2026, month: 10, day: 31)),
                                                now: now, zone: zone)
        let photoItem = CaptureInboxItem(id: "e_photo", want: .calendar, reason: .expired, parkedAt: now, events: [photo])
        let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: try JSONEncoder().encode(photoItem)) as? [String: Any])
        XCTAssertNil((plain["events"] as? [[String: Any]])?.first?["source"], "a photo's item keeps today's keys")
        let back = try JSONDecoder().decode(CaptureInboxItem.self, from: try JSONEncoder().encode(photoItem))
        XCTAssertEqual(back.captureEvents.first?.source, .camera)
    }

    // MARK: His words decide (the c11 fix-up: the skeptic's must-fix)

    /// A capture_event call that came before his words waits for them once per turn (r2's 2 s): a second call in the turn
    /// (another in the batch, the model's second try) waits no longer than the first; a new turn waits afresh, and a new
    /// conversation forgets it. A call refused before his words were in gives its turn back only while the turn is the
    /// tool's and its capture has not started, so the phone's voice path decides on his words as they land.
    func testTheToolWaitsForHisWordsOncePerTurnAndGivesAnUnheardTurnBack() {
        var book = CaptureBook()
        XCTAssertEqual(CaptureTiming.toolWordsWait, 2)
        XCTAssertEqual(book.wordsDeadline(turn: 3, now: 100), 102)
        XCTAssertEqual(book.wordsDeadline(turn: 3, now: 101.5), 102, "once per turn")
        XCTAssertEqual(book.wordsDeadline(turn: 4, now: 110), 112, "a new turn waits afresh")
        book.reset()
        XCTAssertNil(book.wordsWait)
        XCTAssertEqual(book.wordsDeadline(turn: 4, now: 120), 122, "a new conversation forgets it")

        book.toolStreamed(turn: 5, callId: "call_a")
        XCTAssertFalse(book.releaseTool(turn: 4), "another turn's")
        XCTAssertEqual(book.owner(turn: 5), .tool)
        XCTAssertTrue(book.releaseTool(turn: 5))
        XCTAssertNil(book.owner(turn: 5), "given back")
        XCTAssertTrue(book.claimForPhone(turn: 5, itemId: "item_5"), "the voice path may claim it")
        XCTAssertFalse(book.releaseTool(turn: 5), "the phone's claim is never given back")
        XCTAssertEqual(book.owner(turn: 5), .phone)
        var started = CaptureBook()
        XCTAssertEqual(started.toolDispatch(turn: 6, callId: "call_b"), .start)
        XCTAssertFalse(started.releaseTool(turn: 6), "a capture that started keeps its turn")
        XCTAssertEqual(started.owner(turn: 6), .tool)
    }

    /// LookGuard's rule 4, its address part, for every capture_event call: never side talk, the policy's address (the
    /// follow-up window, a Talk, the name: a named transcript sets it), and the name in strict mode; without his words the
    /// policy's verdict stands as unheard (strict mode's name is checked when they land).
    func testTheToolsAddressRule() {
        func decide(sideTalk: Bool = false, policy: Bool = true, strict: Bool = false, _ words: String?) -> CaptureToolAddress {
            CaptureToolAddress.decide(sideTalk: sideTalk, policyAddressed: policy, strict: strict, words: words)
        }
        XCTAssertEqual(decide("remind me to call Mum at 5"), .addressed, "the follow-up window")
        XCTAssertEqual(decide("Aster, add this poster to my calendar"), .addressed)
        XCTAssertEqual(decide(sideTalk: true, "Aster, add this poster to my calendar"), .notAddressed, "the model declined it")
        XCTAssertEqual(decide(policy: false, "add this poster to my calendar"), .notAddressed, "a cold turn, unnamed")
        XCTAssertEqual(decide(strict: true, "add this poster to my calendar"), .notAddressed, "strict mode needs the name")
        XCTAssertEqual(decide(strict: true, "Aster, add this poster to my calendar"), .addressed)
        XCTAssertEqual(decide(strict: true, nil), .unheard, "checked when his words land")
        XCTAssertEqual(decide(nil), .unheard)
        XCTAssertEqual(decide(policy: false, nil), .notAddressed, "nothing says the turn was for Aster")
        XCTAssertEqual(decide(sideTalk: true, nil), .notAddressed)
        XCTAssertEqual(CaptureToolAddress.notAddressed.rawValue, LookRefusal.notAddressed.rawValue, "the look's own code")
    }

    // MARK: His words add only on a turn said to Aster (the c11 fix-up: the skeptic's first should-fix)

    /// His words with a day go in at once only when they were in as the call was decided (heard and addressed); decided
    /// before them, on the policy's address alone, the add asks for his pinch, so a late verdict that they were not for Aster
    /// can still take it back. A photo's own rule never reads it.
    func testWordsGoInAtOnceOnlyOnHisWordsHeard() {
        let words = CaptureAskOrAddInput(want: .reminder, source: .words, upcoming: 1, hasDate: true)
        XCTAssertEqual(CaptureAskOrAdd.decide(words), .addNow, "heard: at once (CAP-1, CAP-2)")
        var unheard = words
        unheard.heard = false
        XCTAssertEqual(CaptureAskOrAdd.decide(unheard), .ask, "not heard yet: a pinch")
        var photo = CaptureAskOrAddInput(want: .calendar, source: .camera, upcoming: 1, hasDate: true)
        photo.heard = false
        XCTAssertEqual(CaptureAskOrAdd.decide(photo), .addNow, "a photo's rule is its own")
    }

    // MARK: His times (the c11 fix-up: the skeptic's second should-fix)

    /// Never a guessed half of the day. A bare 1-6 is the afternoon (the one parser's rule: "at 5" is 17:00), and am, pm, a
    /// zero-padded or two-digit "HH:MM" ("07:30", "10:00") and noon are as said; a 7-11 with no am or pm ("at 7", "half
    /// seven", "7:30") could be either:
    /// - with no day or today, the next one still ahead: at 14:02 "remind me to call Mum at 7" is 19:00 today (never 07:00
    ///   tomorrow) and "drinks today at 7" is 19:00 (never "that date has passed"); at 06:30 "7" is 07:00; at 23:30, with no
    ///   day it is 07:00 tomorrow, and "today at 7" has passed;
    /// - with "tonight", the evening;
    /// - with another day ("tomorrow at 7", "Friday at half seven", a date at 10), the model is asked am or pm.
    /// A reminder for today (or tonight) with no time asks for one once a date's 09:00 has gone, never a due time in the past
    /// with no alert; before 09:00 a reminder for today is due at 09:00 (CAP-4), and one for another day too; "tonight" with
    /// no time always asks.
    func testWordsTimesAreNeverAGuessedHalfOfTheDay() throws {
        func when(_ json: String, at moment: Date? = nil) -> String {
            switch CaptureWords.plan(CaptureToolArgs.parse(json), now: moment ?? now, zone: zone) {
            case .success(let plan):
                guard let event = plan.events.first, let d = event.day else { return "undated" }
                return d.iso + (event.start.map { String(format: " %02d:%02d", $0 / 60, $0 % 60) } ?? "")
            case .failure(let problem):
                return problem.rawValue
            }
        }
        func mum(_ time: String, day: String? = nil) -> String {
            #"{"want":"reminder","source":"words","title":"Call Mum","time":""# + time + "\"" + (day.map { #","day":""# + $0 + "\"" } ?? "") + "}"
        }
        // At Sat 24 Oct 14:02: the next one ahead.
        XCTAssertEqual(when(mum("7")), "2026-10-24 19:00", "never 07:00 tomorrow")
        XCTAssertEqual(when(mum("8")), "2026-10-24 20:00")
        XCTAssertEqual(when(mum("seven")), "2026-10-24 19:00")
        XCTAssertEqual(when(mum("half seven")), "2026-10-24 19:30")
        XCTAssertEqual(when(mum("7:30")), "2026-10-24 19:30")
        XCTAssertEqual(when(mum("11")), "2026-10-24 23:00")
        XCTAssertEqual(when(#"{"want":"calendar","source":"words","title":"Drinks","day":"today","time":"7"}"#),
                       "2026-10-24 19:00", "never \"that date has passed\"")
        XCTAssertEqual(when(mum("9", day: "tonight")), "2026-10-24 21:00", "tonight: the evening")
        // Another day: morning or evening is the model's to ask.
        XCTAssertEqual(when(#"{"want":"calendar","source":"words","title":"Drinks","day":"tomorrow","time":"7"}"#), "am_or_pm")
        XCTAssertEqual(when(#"{"want":"calendar","source":"words","title":"Dinner","day":"friday","time":"half seven"}"#),
                       "am_or_pm")
        XCTAssertEqual(when(#"{"want":"calendar","source":"words","title":"Talk","day":"2026-11-07","time":"10"}"#), "am_or_pm")
        XCTAssertEqual(when(mum("quarter to 8", day: "tomorrow")), "am_or_pm", "(the tool caps a time at 12 characters)")
        // As said.
        XCTAssertEqual(when(#"{"want":"calendar","source":"words","title":"Drinks","day":"tomorrow","time":"7pm"}"#),
                       "2026-10-25 19:00")
        XCTAssertEqual(when(#"{"want":"calendar","source":"words","title":"Run","day":"tomorrow","time":"7am"}"#), "2026-10-25 07:00")
        XCTAssertEqual(when(#"{"want":"calendar","source":"words","title":"Run","day":"tomorrow","time":"07:30"}"#), "2026-10-25 07:30")
        XCTAssertEqual(when(#"{"want":"calendar","source":"words","title":"Talk","day":"2026-11-07","time":"10:00"}"#),
                       "2026-11-07 10:00")
        XCTAssertEqual(when(mum("5")), "2026-10-24 17:00", "a bare 1-6: the afternoon")
        XCTAssertEqual(when(mum("19:30")), "2026-10-24 19:30")
        XCTAssertEqual(when(mum("noon", day: "tomorrow")), "2026-10-25 12:00")
        // Early and late in the day.
        let early = at(2026, 10, 24, 6, 30)
        let late = at(2026, 10, 24, 23, 30)
        XCTAssertEqual(when(mum("7"), at: early), "2026-10-24 07:00", "the next one ahead: this morning")
        XCTAssertEqual(when(mum("7", day: "tonight"), at: early), "2026-10-24 19:00", "tonight: the evening, even at 06:30")
        XCTAssertEqual(when(mum("7"), at: late), "2026-10-25 07:00", "both gone: tomorrow morning")
        XCTAssertEqual(when(#"{"want":"calendar","source":"words","title":"Drinks","day":"today","time":"7"}"#, at: late), "passed")
        // A reminder with no time.
        XCTAssertEqual(when(#"{"want":"reminder","source":"words","title":"Call Mum","day":"today"}"#), "no_time",
                       "09:00 has gone: never due in the past")
        XCTAssertEqual(when(#"{"want":"reminder","source":"words","title":"Bins out","day":"tonight"}"#), "no_time")
        XCTAssertEqual(when(#"{"want":"reminder","source":"words","title":"Bins out","day":"tonight"}"#, at: early), "no_time",
                       "never 09:00 for tonight")
        let bankJSON = #"{"want":"reminder","source":"words","title":"Call the bank","day":"today"}"#
        XCTAssertEqual(when(bankJSON, at: early), "2026-10-24")
        guard case .success(let bank) = CaptureWords.plan(CaptureToolArgs.parse(bankJSON), now: early, zone: zone),
              let bankEvent = bank.events.first else { return XCTFail("a reminder for today") }
        XCTAssertEqual(CaptureWritePlan.make(bankEvent, want: .reminder, now: early, zone: zone, alert: .hourBefore)?.due?.minutes,
                       540, "before 09:00: due at 09:00 (CAP-4)")
        XCTAssertEqual(when(#"{"want":"reminder","source":"words","title":"Call Mum","day":"tomorrow"}"#), "2026-10-25")
        XCTAssertEqual(when(#"{"want":"calendar","source":"words","title":"Drinks","day":"today"}"#), "2026-10-24",
                       "a calendar day needs no time")
        // The rule itself.
        for unclear in ["7", "seven", "half seven", "7:30", "9.15", "10", "11", "quarter to eight"] {
            let hour = try XCTUnwrap(ScheduleQueryParser.time(unclear)).hour
            XCTAssertTrue(CaptureWordsClock.halfOfDayUnclear(unclear, hour: hour), unclear)
        }
        for said in ["7am", "7 pm", "07:30", "09", "10:00", "11.30", "5", "half four", "19:30", "noon", "midnight", "12"] {
            let hour = try XCTUnwrap(ScheduleQueryParser.time(said)).hour
            XCTAssertFalse(CaptureWordsClock.halfOfDayUnclear(said, hour: hour), said)
        }
        XCTAssertTrue(CaptureWordsClock.isTonight("Tonight "))
        XCTAssertFalse(CaptureWordsClock.isTonight("today"))
    }

    // MARK: A second ask in one breath (the c11 fix-up: the skeptic's third should-fix)

    /// A call in a turn whose tool capture started repeats that ask only with the same source and, for his words, the same
    /// title (any case, spacing or marks): another event, or the other source, is a second ask (the model is told). A turn
    /// the tool did not start (the phone's) has nothing to compare: its own answer stands. The output is pinned literally.
    func testASecondCallRepeatsTheStartedAskOnlyWithTheSameSourceAndTitle() {
        var words = CaptureBook()
        XCTAssertEqual(words.toolDispatch(turn: 2, callId: "call_a"), .start)
        words.noteToolAsk(turn: 2, source: .words, title: "Call Mum")
        XCTAssertTrue(words.toolRepeats(turn: 2, source: .words, title: "call  mum."), "the same event")
        XCTAssertFalse(words.toolRepeats(turn: 2, source: .words, title: "Dentist"), "another event")
        XCTAssertFalse(words.toolRepeats(turn: 2, source: .words, title: nil))
        XCTAssertFalse(words.toolRepeats(turn: 2, source: .camera, title: nil), "a photo after his words")
        var photo = CaptureBook()
        _ = photo.toolDispatch(turn: 3, callId: "call_b")
        photo.noteToolAsk(turn: 3, source: .camera, title: nil)
        XCTAssertTrue(photo.toolRepeats(turn: 3, source: .camera, title: nil))
        XCTAssertFalse(photo.toolRepeats(turn: 3, source: .words, title: "Call Mum"), "his words after a photo")
        var phone = CaptureBook()
        XCTAssertTrue(phone.claimForPhone(turn: 4, itemId: "item_4"))
        phone.noteToolAsk(turn: 4, source: .words, title: "Call Mum")
        XCTAssertNil(phone.claim?.source, "never on the phone's claim")
        XCTAssertTrue(phone.toolRepeats(turn: 4, source: .words, title: "Dentist"), "the phone's turn answers by itself")
        XCTAssertEqual(CaptureMessage.oneAtATimeOutput.encodedString(),
                       #"{"note":"Only the first was taken: the phone adds one thing per ask. Without naming either, ask them in a few words to say the other one again.","reason":"one_at_a_time","status":"refused"}"#)
    }

    // MARK: His words with Add from camera off (the c11 fix-up: the skeptic's nit)

    /// Add from camera ships off: "remind me to call Mum at 5" is told what is off in his own terms (adding to his calendar
    /// or reminders), never "Add from camera is off." for a camera he did not mention; the note names the switch for the model
    /// to say only if he asks. Pinned literally; the lines keep C2's rules (6 words at most, no digit, never a title).
    func testHisWordsWithAddFromCameraOffNameWhatIsOff() {
        XCTAssertEqual(CaptureMessage.wordsOffOutput(want: .calendar).encodedString(),
                       #"{"line":"Adding to your calendar is off.","note":"It's switched on in the Aster app: Settings, Personal, Add from camera. Say where only if they ask.","reason":"capture_off","status":"refused"}"#)
        XCTAssertEqual(CaptureMessage.wordsOffOutput(want: .reminder)["line"]?.stringValue, "Adding reminders is off.")
        for want in CaptureWant.allCases {
            let line = CaptureMessage.wordsOffOutput(want: want)["line"]?.stringValue ?? ""
            XCTAssertFalse(line.lowercased().contains("camera"), line)
            XCTAssertLessThanOrEqual(line.split(separator: " ").count, 6, line)
        }
        XCTAssertEqual(CaptureMessage.refusedOutput(.captureOff)["line"]?.stringValue, "Add from camera is off.", "a photo's: as before")
    }
}
