// Wave 2 leave-now L8 (docs/wave2/leave-now-design.md §4.2, §4.3, critique A5, B11, B12, G; plan issues 15, 16): the voice
// side, pure. Leave questions matched whole, after CalendarVoice's own clean-up (its leading "can I" / "so" / "Aster" strip
// included), never when a voice command claims the utterance, never for another destination or another origin, and never
// over the calendar, weather or time intents; the model's travel searches the phone can answer for the planned trip; the
// phone's answer with no origin, naming the card only when it went up. Synthetic trips and times only. Nothing here is
// hardware-verified.

import XCTest

final class LeaveVoiceTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let home = LeaveCoordinate(51.5290, -0.1255)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    private let kingsCross = LeaveCoordinate(51.5308, -0.1238)
    private let coventGarden = LeaveCoordinate(51.5129, -0.1243)

    private func t(_ hhmm: String, _ seconds: Double = 0) -> Date {
        monday.at(hhmm, in: london)!.addingTimeInterval(seconds)
    }

    // MARK: - Fixtures

    /// The 10:00 ML lecture at Bush House.
    private var lecture: LeaveTrip {
        let s = t("10:00")
        return LeaveTrip(key: LeaveTrips.tripKey(sourceId: "cal-ml", start: s), title: "ML lecture", start: s,
                         end: s.addingTimeInterval(3600), placeText: "Bush House, Strand, London", placeTitle: "Bush House",
                         source: .calendar)
    }

    private var bushHousePlace: LeavePlace { LeavePlace(coordinate: bushHouse, name: "Bush House", source: .geo) }

    /// On foot from home: leave 09:41 for a 14 min walk, checked at `checked`.
    private func walk(_ stage: LeaveStage, leave: String = "09:41", minutes: Double = 14, checked: String = "09:35",
                      eta: String? = nil, late: Int = 0) -> LeavePlan {
        let leaveAt = t(leave)
        let route = LeaveRoute(kind: .walk, travelSeconds: minutes * 60, provider: .mapkitWalk, checkedAt: t(checked))
        return LeavePlan(trip: lecture, place: bushHousePlace, route: route, leaveAt: leaveAt, arriveBy: t("09:55"),
                         etaArrive: eta.map { t($0) } ?? leaveAt.addingTimeInterval(minutes * 60), checkedAt: t(checked),
                         lateMinutes: late, stage: stage, origin: LeaveFix(coordinate: home, accuracy: 20, at: t(checked)))
    }

    /// §1.2: the 10:00 Seminar at Covent Garden by the Piccadilly line from King's Cross (TfL, checked 09:23).
    private func tube(_ stage: LeaveStage = .headsUp) -> LeavePlan {
        let s = t("10:00")
        let trip = LeaveTrip(key: LeaveTrips.tripKey(sourceId: "cal-seminar", start: s), title: "Seminar", start: s,
                             end: s.addingTimeInterval(3600), placeText: "Covent Garden, London", placeTitle: "Covent Garden",
                             source: .calendar)
        let depart = t("09:28")
        let legs = [TransitLeg(mode: .walking, durationSeconds: 360, departAt: depart),
                    TransitLeg(mode: .tube, lineId: "piccadilly", lineName: "Piccadilly", durationSeconds: 1200,
                               departAt: depart.addingTimeInterval(360), fromName: "King's Cross St. Pancras Underground Station",
                               fromNaptan: "940GZZLUKSX", directions: ["Heathrow Terminal 5"])]
        let route = LeaveRoute(kind: .transit, travelSeconds: 1560, departAt: depart, arriveAt: t("09:54"), legs: legs,
                               walkToFirstStop: 360, provider: .tfl, checkedAt: t("09:23"))
        return LeavePlan(trip: trip, place: LeavePlace(coordinate: coventGarden, name: "Covent Garden", source: .geo), route: route,
                         leaveAt: depart, arriveBy: t("09:55"), etaArrive: t("09:54"),
                         statuses: [LineStatus(lineId: "piccadilly", lineName: "Piccadilly", mode: .tube, severity: 10,
                                               description: "Good Service", checkedAt: t("09:23"))],
                         platform: PlatformInfo(kind: .tube, platform: "Platform 6",
                                                stopName: "King's Cross St. Pancras Underground Station", at: t("09:35"),
                                                checkedAt: t("09:23")),
                         checkedAt: t("09:23"), stage: stage, origin: LeaveFix(coordinate: kingsCross, accuracy: 20, at: t("09:23")))
    }

    private func intent(_ words: String, trip: LeaveTrip? = nil) -> LeaveIntent? {
        LeaveVoice.intent(words, trip: trip ?? lecture, place: bushHousePlace)
    }

    /// Every phrase family of design §4.2, with the form each gives.
    private let families: [(String, LeaveIntent.Form)] = [
        // When to leave.
        ("When should I leave?", .when), ("When do I need to leave?", .when), ("When do I have to leave?", .when),
        ("What time should I leave?", .when), ("What time do I need to go?", .when), ("When should I set off?", .when),
        ("When should I head out?", .when), ("When do I need to head off for my lecture?", .when),
        ("When should I make a move?", .when), ("What time should we leave?", .when), ("When should I leave home?", .when),
        ("How soon do I need to leave?", .when), ("How long until I need to leave?", .when),
        ("When's the latest I can leave?", .when), ("When should I leave for Bush House?", .when),
        ("Is it time to leave?", .when), ("Is it time to go yet?", .when), ("Should I leave now?", .when), ("Should I go?", .when),
        ("Should I head out yet?", .when), ("Do I need to leave soon?", .when), ("Do I have to go now?", .when),
        ("Do I need to get going?", .when),
        // How long it takes.
        ("How long to get there?", .howLong), ("How long will it take to get there?", .howLong),
        ("How long will it take me to get to my lecture?", .howLong), ("How long does it take to walk to Bush House?", .howLong),
        ("How long to get to my next class?", .howLong), ("How long to my lecture?", .howLong),
        ("How long is it to my meeting?", .howLong), ("How long is the walk?", .howLong),
        ("How long's the journey to my appointment?", .howLong),
        // How far.
        ("How far is my next class?", .howFar), ("How far is it to my lecture?", .howFar), ("How far away is my meeting?", .howFar),
        // Will I make it.
        ("Will I make it?", .makeIt), ("Can I make it?", .makeIt), ("Am I going to make it?", .makeIt),
        ("Will I make it on time?", .makeIt), ("Can I make it to my lecture in time?", .makeIt),
        // Late.
        ("Am I late?", .late), ("Am I going to be late?", .late), ("Will I be late for my lecture?", .late), ("Am I running late?", .late),
    ]

    // MARK: - Intents (design §4.2)

    func testLeaveQuestionsMatch() throws {
        for (words, form) in families {
            XCTAssertEqual(intent(words)?.form, form, words)
        }
        // Spoken as the transcript arrives: lower case, no punctuation, curly apostrophes.
        XCTAssertEqual(intent("when should i leave")?.form, .when)
        XCTAssertEqual(intent("How long\u{2019}s the walk")?.form, .howLong)
        // No trip ahead: nothing for the phone to show.
        XCTAssertNil(LeaveVoice.intent("When should I leave?", trip: nil, place: nil))
        // Matched whole, and never past 120 characters (a longer utterance is about something else).
        let long = "When should I leave for " + String(repeating: "my lecture ", count: 11) + "today?"
        XCTAssertGreaterThan(long.count, LeaveVoice.maxCharacters)
        XCTAssertNil(intent(long))
        let short = "When should I leave for " + String(repeating: "my lecture ", count: 7) + "today?"
        XCTAssertLessThanOrEqual(short.count, LeaveVoice.maxCharacters)
        XCTAssertNotNil(intent(short), "the same words under the limit match")
        XCTAssertEqual(LeaveVoice.maxCharacters, 120)
    }

    func testLeadingWordsStrippedLikeCalendarVoice() throws {
        // CalendarVoice.core drops a leading "can I", "so", "Aster" (and the rest of its list) before the match, so the
        // leave phrases are written for what is left (plan issue 16).
        XCTAssertEqual(CalendarVoice.core("Can I make it?"), "make it")
        XCTAssertEqual(intent("Can I make it?")?.form, .makeIt)
        XCTAssertEqual(intent("Could I make it?")?.form, .makeIt)
        XCTAssertEqual(intent("So when should I leave?")?.form, .when)
        XCTAssertEqual(intent("Aster, when do I need to leave?")?.form, .when)
        XCTAssertEqual(intent("Hey Aster, will I make it, please?")?.form, .makeIt)
        XCTAssertEqual(intent("Um, how long to get there?")?.form, .howLong)
        // What the strip leaves of these is not a leave question.
        XCTAssertNil(intent("Make it louder"))
        XCTAssertNil(intent("Can you make it bigger?"))
        XCTAssertNil(intent("Can I make it brighter?"))
        XCTAssertNil(intent("Could you make it shorter?"))
    }

    func testOtherSpeechDoesNotMatch() throws {
        for words in ["leave it", "Leave me alone", "When did I leave?", "How long is the film?", "I'll leave this conversation",
                      "Leave it there", "When should I leave it?", "Should I leave a tip?", "How long will it take to cook rice?",
                      "How far is the moon?", "Go home", "Let's go", "I need to leave", "When did you leave?",
                      "How long have I been here?", "Is it time for lunch?", "Should I go with the blue one?",
                      "When should I go home?", "Should I go to the gym?", "Is it time to go to bed?"] {
            XCTAssertNil(intent(words), words)
        }
    }

    func testVoiceCommandWins() throws {
        // The calendar's rule (+Calendar.swift maybeHandleCalendarIntent): an utterance a voice command claims is never a
        // leave intent. Two questions in one transcript: the lens status is the phone's, the leave question the model's.
        let both = "When should I leave for my lecture? Is the lens on?"
        XCTAssertEqual(VoiceCommandParser.parse(both), .lensStatus)
        XCTAssertNil(intent(both))
        XCTAssertEqual(VoiceCommandParser.parse("When should I leave for my lecture? Show me that again."), .showAgain)
        XCTAssertNil(intent("When should I leave for my lecture? Show me that again."))
        XCTAssertNotNil(intent("When should I leave for my lecture?"), "without the command it is a leave question")
        // A picture command, parsed with the lens's picture context, wins the same way.
        let zoomed = PictureCommandContext(pictureUp: true, cardUp: true, zoomed: true, magnifier: false)
        XCTAssertNil(LeaveVoice.intent("Stop", trip: lecture, place: bushHousePlace, picture: zoomed))
        for command in ["stop", "show that again", "turn the lens on", "what's next", "done", "never mind", "go back"] {
            XCTAssertNotNil(VoiceCommandParser.parse(command), command)
            XCTAssertNil(intent(command), command)
        }
    }

    func testAnotherDestinationIsNotThePlan() throws {
        // "for / to <words>" must be the plan's title or place, or one of next, lecture, class, meeting, appointment, it,
        // there; anything else is the model's (design §4.2's destination guard).
        for words in ["When should I leave for the airport?", "How long to get to the airport?",
                      "How long will it take to get to King's Cross?", "When do I need to leave for dinner?",
                      "Will I make it to the cinema?", "Am I late for the train?", "How far is the station?"] {
            XCTAssertNil(intent(words), words)
        }
        for words in ["When should I leave for my lecture?", "When should I leave for Bush House?",
                      "When should I leave for the ML lecture?", "When should I leave for it?", "How long to my next class?",
                      "How long to get to my appointment?", "Will I make it to my meeting?", "How long will it take to get there?",
                      "How long to walk to bush house?", "Am I late for my ML lecture?"] {
            XCTAssertNotNil(intent(words), words)
        }
        // The seminar plan does not answer for the lecture by name, but generic words still point at the next trip.
        let seminar = tube()
        XCTAssertNil(LeaveVoice.intent("When should I leave for Bush House?", trip: seminar.trip, place: seminar.place))
        XCTAssertNotNil(LeaveVoice.intent("When should I leave for Covent Garden?", trip: seminar.trip, place: seminar.place))
        XCTAssertNotNil(LeaveVoice.intent("When should I leave for my class?", trip: seminar.trip, place: seminar.place))
    }

    func testAnotherOriginIsNotThePlan() throws {
        // Critique B12: the plan starts where he is. Another starting point is the model's.
        XCTAssertNil(intent("When should I leave for my lecture from Waterloo?"))
        XCTAssertNil(intent("How long to get to Bush House from Waterloo?"))
        XCTAssertNil(intent("How long from the office to my lecture?"))
        XCTAssertNotNil(intent("How long to get to Bush House from here?"))
        XCTAssertTrue(LeaveVoice.namesAnotherOrigin("walking time from Waterloo to Bush House"))
        XCTAssertTrue(LeaveVoice.namesAnotherOrigin("tube from King's Cross to Covent Garden"))
        XCTAssertTrue(LeaveVoice.namesAnotherOrigin("how long from the office"))
        XCTAssertFalse(LeaveVoice.namesAnotherOrigin("travel time from current location to Bush House"))
        XCTAssertFalse(LeaveVoice.namesAnotherOrigin("walk from here to Bush House"))
        XCTAssertFalse(LeaveVoice.namesAnotherOrigin("how long from my location"))
        XCTAssertFalse(LeaveVoice.namesAnotherOrigin("how long from now"))
        XCTAssertFalse(LeaveVoice.namesAnotherOrigin("walking time to Bush House"))
        // The search shortcut refuses it too, even on a matched turn.
        let fresh = walk(.soon)
        XCTAssertEqual(LeaveVoice.shortcut(query: "walking time from Waterloo to Bush House", plan: fresh, evaluatedAt: t("09:35"),
                                           fix: LeaveFix(coordinate: home, accuracy: 20, at: t("09:35")), now: t("09:35", 30),
                                           turnMatched: true, enabled: true),
                       .search("other_origin"))
    }

    func testTravelQueryAndNamesPlan() throws {
        // The model's quick_search query is a travel question (design §4.3's words).
        for q in ["how long to walk to Bush House", "travel time to Bush House Strand London", "tube from Kings Cross to Covent Garden",
                  "walking time Bush House", "journey to ML lecture", "bus 26 times", "train to Leeds", "am I going to be late",
                  "can I make it to Bush House by 10", "commute Bush House", "when to leave for Bush House", "getting to Bush House"] {
            XCTAssertTrue(LeaveVoice.travelQuery(q), q)
        }
        for q in ["weather London tomorrow", "ML lecture room", "when does Tesco close", "Bush House history", "Piccadilly line status"] {
            XCTAssertFalse(LeaveVoice.travelQuery(q), q)
        }
        // It names the plan: token Jaccard 0.5 or more with the place or the title, or "my next".
        let trip = lecture
        for q in ["how long to walk to Bush House", "walking time to Harland College London Bush House", "journey to ML lecture",
                  "how long to my next lecture", "travel time to Bush House, Strand"] {
            XCTAssertTrue(LeaveVoice.namesPlan(q, trip: trip, place: bushHousePlace), q)
        }
        for q in ["travel time to the Strand", "train to Leeds", "how long to walk to Harland College London main building",
                  "how long to get there"] {
            XCTAssertFalse(LeaveVoice.namesPlan(q, trip: trip, place: bushHousePlace), q)
        }
        // The gate (design §4.3, critique B12), with its log codes.
        let fresh = walk(.soon)
        let fix = LeaveFix(coordinate: home, accuracy: 20, at: t("09:35"))
        func gate(_ q: String, plan: LeavePlan? = nil, at: Date? = nil, fix f: LeaveFix?? = nil, now: Date? = nil,
                  matched: Bool = false, enabled: Bool = true) -> LeaveShortcut {
            LeaveVoice.shortcut(query: q, plan: plan ?? fresh, evaluatedAt: at ?? t("09:35"), fix: f ?? fix, now: now ?? t("09:36"),
                                turnMatched: matched, enabled: enabled)
        }
        XCTAssertEqual(gate("how long to walk to Bush House"), .answer, "names the place")
        XCTAssertEqual(gate("how long to get there", matched: true), .answer, "a matched turn needs no name")
        XCTAssertEqual(gate("how long to get there"), .search("not_named"))
        XCTAssertEqual(gate("weather London tomorrow", matched: true), .search("not_travel"))
        XCTAssertEqual(gate("how long to walk to Bush House", enabled: false), .search("flag_off"))
        XCTAssertEqual(LeaveVoice.shortcut(query: "how long to walk to Bush House", plan: nil, evaluatedAt: nil, fix: fix,
                                           now: t("09:36"), turnMatched: true, enabled: true), .search("no_plan"))
        // Fresh: evaluated in the last 3 min, with the fix and the route inside their maximum ages.
        XCTAssertEqual(gate("how long to walk to Bush House", at: t("09:32", 59)), .search("stale"), "evaluated 3 min 1 s ago")
        XCTAssertEqual(gate("how long to walk to Bush House", at: t("09:33")), .answer, "evaluated 3 min ago")
        XCTAssertEqual(gate("how long to walk to Bush House", fix: .some(nil)), .search("stale"), "no fix")
        let oldFix = LeaveFix(coordinate: home, accuracy: 20, at: t("09:31"))
        XCTAssertEqual(gate("how long to walk to Bush House", fix: oldFix, now: t("09:36")), .search("stale"),
                       "in the active window a fix older than 3 min is stale")
        XCTAssertEqual(gate("how long to walk to Bush House", plan: walk(.later, checked: "08:20"), at: t("08:20"),
                            fix: LeaveFix(coordinate: home, accuracy: 20, at: t("08:10")), now: t("08:21")),
                       .answer, "an hour before, a 10 min old fix will do")
        XCTAssertEqual(gate("how long to walk to Bush House", plan: walk(.soon, checked: "09:20"), at: t("09:35"), now: t("09:36")),
                       .search("stale"), "a walk route 16 min old")
    }

    func testPrecedence() throws {
        // Voice commands, then the calendar intent, then leave, then weather and time (design §4.2): no leave phrase is a
        // calendar ask, a weather or time ask, or a voice command.
        for (words, _) in families {
            XCTAssertNil(CalendarVoice.parse(words), "\(words) is a calendar ask")
            XCTAssertNil(PhoneIntentCards.intent(words), "\(words) is a weather or time ask")
            XCTAssertNil(VoiceCommandParser.parse(words), "\(words) is a voice command")
        }
        // "Is it time to leave" is not the time intent.
        XCTAssertNil(PhoneIntentCards.intent("Is it time to leave?"))
        XCTAssertEqual(PhoneIntentCards.intent("What time is it?"), .time)
        XCTAssertNil(intent("What time is it?"))
        // "Where should I be" stays the calendar's; so does "when's my next lecture".
        XCTAssertNotNil(CalendarVoice.parse("Where should I be?"))
        XCTAssertNil(intent("Where should I be?"))
        XCTAssertNotNil(CalendarVoice.parse("When's my next lecture?"))
        XCTAssertNil(intent("When's my next lecture?"))
    }

    // MARK: - The search answer (design §4.3)

    func testSearchOutputHasNoOrigin() throws {
        // Critique A5: the tube plan leaves from King's Cross (leg, platform, fix); the answer says when, how long and how
        // the line is running, never where from. No title or place either.
        let out = LeaveVoice.searchOutput(tube(), now: t("09:23"), zone: london, uses24h: true, cardSent: true)
        XCTAssertEqual(out["status"], "answered")
        XCTAssertEqual(out["source"], "phone_maps")
        XCTAssertEqual(out["answer"], "Leave by 09:28 for the 10:00: Piccadilly 26 min, good service (TfL 09:23).")
        XCTAssertEqual(out["relative"], "in 5 min", "the relative minutes come from the phone, at call time")
        let outputs = [out,
                       LeaveVoice.searchOutput(walk(.soon), now: t("09:35"), zone: london, uses24h: true, cardSent: false),
                       LeaveVoice.searchOutput(walk(.late, checked: "09:52", eta: "10:06", late: 6), now: t("09:52"), zone: london,
                                               uses24h: true, cardSent: true),
                       LeaveVoice.searchOutput(walk(.underway, checked: "09:50", eta: "09:58"), now: t("09:50"), zone: london,
                                               uses24h: true, cardSent: false),
                       LeaveVoice.searchOutput(tube(.underway), now: t("09:40"), zone: london, uses24h: false, cardSent: true)]
        for o in outputs {
            let text = o.encodedString()
            for secret in ["King's Cross", "Kings Cross", "Pancras", "Underground", "Platform", "Heathrow", " from ",
                           "ML lecture", "Seminar", "Bush House", "Covent Garden"] {
                XCTAssertFalse(text.contains(secret), "\(text) carries \(secret)")
            }
        }
        // Every stage, as a clock time.
        XCTAssertEqual(outputs[1]["answer"], "Leave by 09:41 for the 10:00: 14 min walk (Apple Maps 09:35).")
        XCTAssertEqual(outputs[1]["relative"], "in 6 min")
        XCTAssertEqual(outputs[2]["answer"], "Leave now: arrive about 10:06 for the 10:00, 6 min late (Apple Maps 09:52).")
        XCTAssertNil(outputs[2]["relative"])
        XCTAssertEqual(outputs[3]["answer"], "On the way: arrive about 09:58 for the 10:00 (Apple Maps 09:50).")
        XCTAssertEqual(LeaveVoice.searchOutput(walk(.now, checked: "09:42"), now: t("09:42"), zone: london, uses24h: true,
                                               cardSent: false)["relative"], "now")
        XCTAssertEqual(LeaveVoice.searchOutput(walk(.there, checked: "09:57", eta: "09:57"), now: t("09:57"), zone: london,
                                               uses24h: true, cardSent: false)["answer"], "Already there for the 10:00.")
        XCTAssertEqual(LeaveVoice.searchOutput(walk(.soon), now: t("09:35"), zone: london, uses24h: false, cardSent: false)["answer"],
                       "Leave by 9:41am for the 10:00am: 14 min walk (Apple Maps 9:35am).")
    }

    func testSearchOutputSaysTheCardIsUpOnlyWhenSent() throws {
        // Critique B12: "The leave card is on the lens" only when the phone's card went up.
        let sent = LeaveVoice.searchOutput(walk(.soon), now: t("09:35"), zone: london, uses24h: true, cardSent: true)
        XCTAssertEqual(sent["note"], "From the phone's maps. The leave card is on the lens. Say the time first in one short sentence; do not search again.")
        let notSent = LeaveVoice.searchOutput(walk(.soon), now: t("09:35"), zone: london, uses24h: true, cardSent: false)
        XCTAssertEqual(notSent["note"], "From the phone's maps. Say the time first in one short sentence; do not search again.")
        XCTAssertFalse(notSent.encodedString().contains("card"))
        // The model's own card while the phone's is up (L9's kept rule).
        XCTAssertEqual(LeaveVoice.keptNote, "The phone already put the leave card on the lens. Do not call show_card for it; just answer.")
    }

    // MARK: - The card he asks for (critique B11)

    func testAskedCardShowsTheLatchedPlanAndMovesOnceWithinTheBound() throws {
        var latch = LeaveContextLatch()
        latch.update(plan: walk(.soon, checked: "09:20"), unavailable: nil, trip: nil, now: t("09:20"), zone: london, uses24h: true)
        latch.update(plan: walk(.soon, leave: "09:40", minutes: 15, checked: "09:22"), unavailable: nil, trip: nil, now: t("09:22"),
                     zone: london, uses24h: true)
        // The card shows the latched plan (the model's "by 09:41"), not the latest one (09:40).
        var card = try XCTUnwrap(LeaveAskedCard(latched: latch.snapshot, at: t("09:24")))
        XCTAssertEqual(card.plan, latch.snapshot?.plan)
        XCTAssertEqual(card.plan?.leaveAt, t("09:41"))
        XCTAssertEqual(card.askedAt, t("09:24"))
        XCTAssertFalse(card.updated)
        // A refresh within 3.5 s that moves the leave time by a minute: no update.
        XCTAssertFalse(card.refreshed(walk(.soon, leave: "09:40", minutes: 15, checked: "09:24"), at: t("09:24", 2)))
        XCTAssertEqual(card.plan?.leaveAt, t("09:41"))
        // By 2 min: updated in place.
        XCTAssertTrue(card.refreshed(walk(.soon, leave: "09:39", minutes: 16, checked: "09:24"), at: t("09:24", 3)))
        XCTAssertEqual(card.plan?.leaveAt, t("09:39"))
        XCTAssertTrue(card.updated)
        // Only once.
        XCTAssertFalse(card.refreshed(walk(.soon, leave: "09:35", minutes: 20, checked: "09:24"), at: t("09:24", 3.4)))
        XCTAssertEqual(card.plan?.leaveAt, t("09:39"))
        // A refresh landing after 3.5 s is not this ask's.
        var slow = try XCTUnwrap(LeaveAskedCard(latched: latch.snapshot, at: t("09:24")))
        XCTAssertFalse(slow.refreshed(walk(.soon, leave: "09:35", minutes: 20, checked: "09:24"), at: t("09:24", 3.6)))
        XCTAssertEqual(slow.plan?.leaveAt, t("09:41"))
        // Late, the time it states is the arrival: held within 2 min too.
        var late = LeaveContextLatch()
        late.update(plan: walk(.late, checked: "09:52", eta: "10:06", late: 6), unavailable: nil, trip: nil, now: t("09:52"),
                    zone: london, uses24h: true)
        var lateCard = try XCTUnwrap(LeaveAskedCard(latched: late.snapshot, at: t("09:53")))
        XCTAssertFalse(lateCard.refreshed(walk(.late, checked: "09:53", eta: "10:07", late: 7), at: t("09:53", 1)))
        XCTAssertTrue(lateCard.refreshed(walk(.late, checked: "09:53", eta: "10:08", late: 8), at: t("09:53", 2)))
        // No travel time when he asked, then a plan: updated. Never to "no travel time", never another trip's plan.
        var unknown = LeaveContextLatch()
        unknown.update(plan: nil, unavailable: .locationNotReady, trip: lecture, now: t("09:20"), zone: london, uses24h: true)
        var first = try XCTUnwrap(LeaveAskedCard(latched: unknown.snapshot, at: t("09:24")))
        XCTAssertNil(first.plan)
        XCTAssertEqual(first.unavailable, .locationNotReady)
        XCTAssertTrue(first.refreshed(walk(.soon, checked: "09:24"), at: t("09:24", 1)))
        XCTAssertNil(first.unavailable)
        var kept = try XCTUnwrap(LeaveAskedCard(latched: latch.snapshot, at: t("09:24")))
        XCTAssertFalse(kept.refreshed(nil, at: t("09:24", 1)))
        XCTAssertFalse(kept.refreshed(tube(), at: t("09:24", 1)))
        XCTAssertEqual(kept.plan?.leaveAt, t("09:41"))
        // Nothing latched (no trip ahead): no card.
        XCTAssertNil(LeaveAskedCard(latched: nil, at: t("09:24")))
        // A plan more than 3 min old is refreshed for an ask.
        XCTAssertTrue(LeaveVoice.refreshNeeded(evaluatedAt: nil, now: t("09:24")))
        XCTAssertFalse(LeaveVoice.refreshNeeded(evaluatedAt: t("09:21"), now: t("09:24")))
        XCTAssertTrue(LeaveVoice.refreshNeeded(evaluatedAt: t("09:20", 59), now: t("09:24")))
    }
}
