// Wave 2 fast answers FA1-1 (docs/wave2/fast-answers-design.md §5.1 with critique A2, A3, A6, C and leave-now B): the
// lookup detector. tools/fixtures/fast_answer_cases.json pins both ports; tools/fastbench/spec_replay.py (the Python
// port, which reads the same FastAnswerRules.json by path) checks the same rows.
// Synthetic text only. Nothing here is a phone, glasses or model measurement.

import XCTest

final class FastAnswerIntentTests: XCTestCase {
    private typealias Intent = FastAnswerIntent

    private static var fixtureURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("tools/fixtures/fast_answer_cases.json")
    }

    private func rules() throws -> FastAnswerRules { try XCTUnwrap(FastAnswerRules.load(), "the bundled rules") }

    private func classify(_ text: String, _ exclusions: Intent.Exclusions = .none) throws -> Intent.Verdict {
        Intent.classify(text, rules: try rules(), exclusions: exclusions)
    }

    private func lookup(_ confidence: Intent.Confidence, _ query: String, _ cues: [FastAnswerRules.CueGroup],
                        compound: Bool = false) -> Intent.Verdict {
        .lookup(confidence, query: query, cues: cues, compound: compound)
    }

    /// The trip ahead leave-now's parser reads (synthetic): the next one is a train, with no leave plan yet, so no place.
    private static let tripAhead: LeaveTrip = {
        let start = Date(timeIntervalSince1970: 1_793_008_800)   // Mon 26 Oct 2026, 10:00 in London
        return LeaveTrip(key: LeaveTrips.tripKey(sourceId: "cal-train", start: start), title: "Train to Leeds", start: start,
                         end: start.addingTimeInterval(7200), placeText: "King's Cross, London", placeTitle: "King's Cross",
                         source: .calendar)
    }()

    /// Leave-now's parser as the leave card runs it (`LeaveVoice.intent`, ConversationController+Leave.swift): with the
    /// trip ahead and no plan.
    private static let leaveParser: @Sendable (String) -> Intent.Reason? = {
        LeaveVoice.intent($0, trip: tripAhead) != nil ? .leave : nil
    }

    /// The app parsers that exist on this tree, run as FA1-6 will inject them (no city; leave-now's with a trip ahead and
    /// no plan).
    private static let appParsers: [@Sendable (String) -> Intent.Reason?] = [
        { VoiceCommandParser.parse($0) != nil ? .command : nil },
        { CalendarVoice.parse($0) != nil ? .calendar : nil },
        { PhoneIntentCards.intent($0) != nil ? .phoneIntent : nil },
        leaveParser,
    ]

    /// A stand-in for an app parser this tree does not have yet (the briefs' BriefVoice and DayBriefVoice, which have not
    /// landed; leave-now's LeaveVoice has, and runs for real above), or a probe of the exclusion list itself: it claims
    /// exactly the lines it is given.
    private static func standIn(_ lines: Set<String>, _ reason: Intent.Reason) -> @Sendable (String) -> Intent.Reason? {
        { lines.contains($0) ? reason : nil }
    }

    // MARK: The shared fixture

    func testSharedFixtureVerdicts() throws {
        let rules = try rules()
        let fixture = try XCTUnwrap(JSONValue.decode(try Data(contentsOf: Self.fixtureURL)), "the shared fixture")
        XCTAssertEqual(fixture["synthetic"], .bool(true))
        let cases = try XCTUnwrap(fixture["cases"]?.arrayValue)
        XCTAssertGreaterThanOrEqual(cases.count, 80)

        // Rows that need an app parser get a stand-in that claims exactly those rows (the fixture's rule), so this
        // test agrees with the Python port, which has no app parsers.
        var needs: [String: Intent.Reason] = [:]
        for row in cases {
            guard let need = row["needs"]?.stringValue else { continue }
            needs[try XCTUnwrap(row["utterance"]?.stringValue)] = try XCTUnwrap(Intent.Reason(rawValue: need), need)
        }
        XCTAssertEqual(Set(needs.values), [.command, .phoneIntent, .calendar, .leave, .brief])
        let claimed = needs
        let standIns = Intent.Exclusions([{ claimed[$0] }])

        var lookups = 0
        for row in cases {
            let id = try XCTUnwrap(row["id"]?.stringValue)
            let utterance = try XCTUnwrap(row["utterance"]?.stringValue)
            let expected = try Self.expectedVerdict(row)
            XCTAssertEqual(Intent.classify(utterance, rules: rules, exclusions: standIns), expected, id)
            if case .lookup(_, let query, _, _) = expected {
                lookups += 1
                XCTAssertEqual(Intent.query(from: utterance, rules: rules), query, "query(from:) agrees: \(id)")
            }
        }
        XCTAssertGreaterThanOrEqual(lookups, 40)

        // With the real app parsers this tree has (FA1-6 injects them), no fixture lookup is claimed: they never
        // suppress a fresh-fact question. Each needs row of theirs is claimed by its parser, leave-now's too (with the
        // trip ahead). The briefs' row is checked only with the stand-ins above: BriefVoice and DayBriefVoice have not
        // landed.
        let real = Intent.Exclusions(Self.appParsers)
        var leaveRows = 0
        for row in cases {
            let id = try XCTUnwrap(row["id"]?.stringValue)
            let utterance = try XCTUnwrap(row["utterance"]?.stringValue)
            let verdict = Intent.classify(utterance, rules: rules, exclusions: real)
            if case .lookup = try Self.expectedVerdict(row) {
                XCTAssertEqual(verdict, try Self.expectedVerdict(row), "real parsers leave the lookup alone: \(id)")
            }
            if let need = row["needs"]?.stringValue.flatMap(Intent.Reason.init(rawValue:)),
               [.command, .phoneIntent, .calendar, .leave].contains(need) {
                XCTAssertEqual(verdict, .skip(need), "the real parser claims it: \(id)")
                if need == .leave { leaveRows += 1 }
            }
        }
        XCTAssertEqual(leaveRows, 2, "the fixture's two leave rows went through the real parser")
    }

    private static func expectedVerdict(_ row: JSONValue) throws -> Intent.Verdict {
        let id = row["id"]?.stringValue ?? "?"
        let compound = try XCTUnwrap(row["compound"]?.boolValue, id)
        switch row["verdict"]?.stringValue {
        case "lookup":
            let confidence = try XCTUnwrap(row["confidence"]?.stringValue.flatMap(Intent.Confidence.init(rawValue:)), id)
            let query = try XCTUnwrap(row["query"]?.stringValue, id)
            let cues = try XCTUnwrap(row["cues"]?.arrayValue, id).map {
                try XCTUnwrap($0.stringValue.flatMap(FastAnswerRules.CueGroup.init(rawValue:)), id)
            }
            return .lookup(confidence, query: query, cues: cues, compound: compound)
        case "skip":
            XCTAssertFalse(compound, id)
            return .skip(try XCTUnwrap(row["reason"]?.stringValue.flatMap(Intent.Reason.init(rawValue:)), id))
        default:
            XCTFail("unknown verdict: \(id)")
            return .skip(.noCue)
        }
    }

    // MARK: Step 1: normalise

    func testWakeWordFillersPolitenessAndDiacriticsStripped() throws {
        let rules = try rules()
        let flatWhite = lookup(.high, "how much is a flat white at pret", [.price])
        XCTAssertEqual(try classify("Aster, um, how much is a flat white at Prêt please"), flatWhite)
        XCTAssertEqual(Intent.query(from: "Aster, um, how much is a flat white at Prêt please", rules: rules),
                       "how much is a flat white at pret")
        // The name is dropped wherever it is, a trailing "Aster" included; the misheard "Astor" leads like the name.
        XCTAssertEqual(try classify("How much is a flat white at Pret Aster?"), flatWhite)
        XCTAssertEqual(try classify("Astor, how much is a pint at the Red Lion?"),
                       lookup(.high, "how much is a pint at the red lion", [.price]))
        // Several leading words and fillers, then trailing politeness and the name.
        XCTAssertEqual(try classify("Hey Aster, erm, what time does Boots close today, thanks Aster"),
                       lookup(.high, "what time does boots close today", [.hours]))
        XCTAssertEqual(try classify("okay so what's the Arsenal score mate"),
                       lookup(.medium, "what's the arsenal score", [.sport]))
        XCTAssertEqual(try classify("Is Café Nero open?"), lookup(.high, "is cafe nero open", [.hours]))
        // Leading request phrases leave the query (they still make a question form).
        XCTAssertEqual(try classify("Can you tell me the price of a pint at the Red Lion?"),
                       lookup(.high, "the price of a pint at the red lion", [.price]))
        XCTAssertNil(Intent.query(from: "", rules: rules), "nothing left: no query")
        XCTAssertNil(Intent.query(from: "Aster, um, please", rules: rules))
    }

    // MARK: Step 4: the app parsers

    func testInjectedExclusionsWinOverCues() throws {
        // The app's exclusions: the real parsers this tree has, leave-now's included, plus a stand-in for the briefs
        // (BriefVoice and DayBriefVoice have not landed).
        let leaveAsk = "When should I leave for my next lecture?"
        let briefAsk = "Brief me on my next meeting"
        let app = Intent.Exclusions(Self.appParsers + [Self.standIn([briefAsk], .brief)])
        XCTAssertEqual(try classify("What's the weather?", app), .skip(.phoneIntent))
        XCTAssertEqual(try classify("What time is it?", app), .skip(.phoneIntent))
        XCTAssertEqual(try classify("What's on my calendar tomorrow?", app), .skip(.calendar))
        XCTAssertEqual(try classify(leaveAsk, app), .skip(.leave))
        XCTAssertEqual(try classify(briefAsk, app), .skip(.brief))

        // An exclusion wins over a line the detector alone would fire on, and it reads the raw transcript.
        let line = "What time does Boots close today?"
        XCTAssertEqual(try classify(line), lookup(.high, "what time does boots close today", [.hours]))
        XCTAssertEqual(try classify(line, Intent.Exclusions([Self.standIn([line], .leave)])), .skip(.leave))
        XCTAssertEqual(try classify(line, Intent.Exclusions([Self.standIn(["what time does boots close today"], .leave)])),
                       lookup(.high, "what time does boots close today", [.hours]), "the raw text, not the normal form")
        // The first claim wins; a check that returns nil passes the line on.
        let claimAll: @Sendable (String) -> Intent.Reason? = { _ in .calendar }
        let passAll: @Sendable (String) -> Intent.Reason? = { _ in nil }
        XCTAssertEqual(try classify(line, Intent.Exclusions([passAll, claimAll, { _ in .brief }])), .skip(.calendar))
        // They run after the private, cancel and length checks, and before errand and side talk.
        let claim = Intent.Exclusions([claimAll])
        XCTAssertEqual(try classify("What's the price of the plan for john@example.com?", claim), .skip(.privateData))
        XCTAssertEqual(try classify("What time does Boots close, never mind", claim), .skip(.cancelled))
        XCTAssertEqual(try classify("Arsenal score", claim), .skip(.short))
        XCTAssertEqual(try classify("Go and find me flights to Lisbon on Google Flights", claim), .skip(.calendar))
        XCTAssertEqual(try classify("Hey Siri, what's the price of Bitcoin?", claim), .skip(.calendar))
        XCTAssertEqual(try classify("When should I leave to go and catch the train?", Intent.Exclusions([Self.leaveParser])),
                       .skip(.leave))
        XCTAssertEqual(try classify("When should I leave to go and catch the train?"), .skip(.errand), "unclaimed: an errand")
    }

    // MARK: FA1-6: the controller's exclusion list and strict mode's name

    /// FA1-6 injects the phone-intent chain's claim query (schedule shared infra #5) as the exclusion list: each claimant
    /// is the detector's reason for it, and a line it claims is skipped with that reason, at step 4 (private data, a
    /// cancel tail and a short line are decided before it). Nothing claimed leaves a lookup alone.
    func testChainClaimIsTheExclusionList() throws {
        XCTAssertEqual(Intent.Reason(claimant: .voiceCommand), .command)
        XCTAssertEqual(Intent.Reason(claimant: .entry(.meetingBrief)), .brief)
        XCTAssertEqual(Intent.Reason(claimant: .entry(.dayBrief)), .brief)
        XCTAssertEqual(Intent.Reason(claimant: .entry(.calendar)), .calendar)
        XCTAssertEqual(Intent.Reason(claimant: .entry(.capture)), .command)
        XCTAssertEqual(Intent.Reason(claimant: .entry(.leave)), .leave)
        XCTAssertEqual(Intent.Reason(claimant: .entry(.phoneIntentCard)), .phoneIntent)

        let line = "How much is a flat white at the bench cafe?"
        let flatWhite = lookup(.high, "how much is a flat white at the bench cafe", [.price])
        XCTAssertEqual(try classify(line, .chain(nil)), flatWhite, "nothing claims it: the lookup stands")
        XCTAssertEqual(try classify(line, .chain(.entry(.leave))), .skip(.leave))
        XCTAssertEqual(try classify(line, .chain(.voiceCommand)), .skip(.command))
        XCTAssertEqual(try classify(line, .chain(.entry(.phoneIntentCard))), .skip(.phoneIntent))
        XCTAssertEqual(try classify("How much is it at the bench cafe, my PIN is 4821?", .chain(.voiceCommand)),
                       .skip(.privateData))
        XCTAssertEqual(try classify("What time does Boots close, never mind", .chain(.voiceCommand)), .skip(.cancelled))
        XCTAssertEqual(try classify("Arsenal score", .chain(.voiceCommand)), .skip(.short))
    }

    /// Strict mode ("Answer only when named") needs the name: "Aster" as a word, or a misheard name voicebench logged
    /// ("Astor", "Asder", critique C), whatever the case, accents or punctuation around it; never a word that only
    /// contains it. The same rule as the Python replay's `contains_name`.
    func testNamesAsterAcceptsTheListedMishearings() throws {
        let rules = try rules()
        XCTAssertEqual(rules.nameVariants, ["aster", "astor", "asder"])
        for named in ["Aster, how much is a flat white?", "how much is a flat white, aster", "ASTER?",
                      "Astor, what time does Boots close", "Asder what's the Arsenal score", "Ástor, the price of a pint",
                      "Aster's pick: how much is it", "hey—aster—quick one"] {
            XCTAssertTrue(Intent.namesAster(named, rules: rules), named)
        }
        for unnamed in ["How much is a flat white?", "What a disaster", "Master, how much is it", "Astoria opening hours",
                        "the asters are out", "Easter opening hours", ""] {
            XCTAssertFalse(Intent.namesAster(unnamed, rules: rules), unnamed)
        }
    }

    // MARK: Steps 5-10

    func testErrandWordsAreNotQuickLookups() throws {
        XCTAssertEqual(try classify("go and find me flights to Lisbon on Google Flights"), .skip(.errand))
        XCTAssertEqual(try classify("Flights to Warsaw on the 2nd"), .skip(.errand), "cloud-bridge B10")
        XCTAssertEqual(try classify("Book a table for two at Dishoom tonight"), .skip(.errand))
        XCTAssertEqual(try classify("Order me a pizza from Domino's"), .skip(.errand))
        XCTAssertEqual(try classify("Compare every supermarket's price for oat milk"), .skip(.errand))
        XCTAssertEqual(try classify("Is flight BA117 on time?"), lookup(.high, "is flight ba117 on time", [.travel]))
    }

    func testGeneralKnowledgeIsNotALookup() throws {
        XCTAssertEqual(try classify("how do I poach an egg"), .skip(.general))
        XCTAssertEqual(try classify("Who was the first person on the moon?"), .skip(.general))
        XCTAssertEqual(try classify("Explain how tides work"), .skip(.general))
        XCTAssertEqual(try classify("What's the capital of Portugal?"), .skip(.noCue), "no cue and no general form")
    }

    func testCueBeatsGeneralForm() throws {
        XCTAssertEqual(try classify("what is the price of a Freddo now"),
                       lookup(.high, "what is the price of a freddo now", [.price]))
        XCTAssertEqual(try classify("What is a good price for a used Golf?"),
                       lookup(.high, "what is a good price for a used golf", [.price]))
    }

    func testPrivateDataCheckedBeforeNormalising() throws {
        let rules = try rules()
        for raw in ["john@example.com", "+44 7700 900123", "4111-1111-1111-1111", "482913", "my PIN is 4096",
                    "john at example dot com", "07700 900123", "the door code is 1234", "what's my password"] {
            XCTAssertTrue(Intent.containsPrivateData(raw, rules: rules), raw)
        }
        // A6: normalising erases "@", "+" and dashes, so the check reads the raw transcript.
        XCTAssertEqual(FastAnswerRules.normalForm("john@example.com"), "john example com")
        XCTAssertFalse(Intent.containsPrivateData("john example com", rules: rules))
        // Whole sentences that would otherwise be lookups.
        for line in ["What's the price of the plan for john@example.com?",
                     "What's the price of the plan for john at example dot com?",
                     "How much does a call to +44 7700 900123 cost?", "What's the price of a call to 07700 900123?",
                     "Is there a fee on card 4111-1111-1111-1111?", "What's 482913 divided by 7?", "My PIN is 4096",
                     "How much is a flat white at Pret, call me on 07700 900123"] {
            XCTAssertEqual(try classify(line), .skip(.privateData), line)
        }
        // Short numbers are not private.
        for line in ["Is flight BA117 on time?", "Is the 25 bus running?", "What's the 2024 FA Cup final score?",
                     "How much is a flat white at Pret?"] {
            XCTAssertFalse(Intent.containsPrivateData(line, rules: rules), line)
        }
        XCTAssertEqual(try classify("What's the price of the plan for john example com?"),
                       lookup(.high, "what's the price of the plan for john example com", [.price]))
    }

    func testPoundSignIsAPriceCue() throws {
        XCTAssertEqual(try classify("Is a flat white at Pret £3.95?"),
                       lookup(.high, "is a flat white at pret 3 95", [.price]))
        XCTAssertEqual(try classify("Is a Big Mac still under five quid?"),
                       lookup(.high, "is a big mac still under five quid", [.price]))
        XCTAssertEqual(try classify("Is a flat white at Pret under four pounds?"),
                       lookup(.high, "is a flat white at pret under four pounds", [.price]))
        // "£" has no word position, so it never makes a line compound; a worded price cue does.
        XCTAssertEqual(try classify("Is a pint £5 and is the Jubilee line running?"),
                       lookup(.high, "is a pint 5 and is the jubilee line running", [.price, .travel]))
        XCTAssertEqual(try classify("How much is a pint and is the Jubilee line running?"),
                       lookup(.high, "how much is a pint and is the jubilee line running", [.price, .travel],
                              compound: true))
    }

    func testAnaphoraShortAndCancelTail() throws {
        XCTAssertEqual(try classify("how much is it"), .skip(.anaphora))
        XCTAssertEqual(try classify("What time does it close?"), .skip(.anaphora))
        XCTAssertEqual(try classify("Is it open today?"), .skip(.anaphora))
        XCTAssertEqual(try classify("How much is that one?"), .skip(.anaphora))
        XCTAssertEqual(try classify("the price"), .skip(.short))
        XCTAssertEqual(try classify("Arsenal score"), .skip(.short))
        XCTAssertEqual(try classify("How much is a flat white at Pret, never mind"), .skip(.cancelled))
        XCTAssertEqual(try classify("What time does Boots close? Scratch that"), .skip(.cancelled))
        // "there" after a form of "be" is existential, not anaphora.
        XCTAssertEqual(try classify("Are there any buses to Camden?"),
                       lookup(.medium, "are there any buses to camden", [.travel]))
    }

    func testMyTrainIsPersonal() throws {
        // A3: any "my", "our" or "mine" needs context the phone never sends, travel included.
        XCTAssertEqual(try classify("is my train delayed"), .skip(.personal))
        XCTAssertEqual(try classify("how much is my car insurance"), .skip(.personal))
        XCTAssertEqual(try classify("Is our flight on time?"), .skip(.personal))
        XCTAssertEqual(try classify("nearest pharmacy near me"),
                       lookup(.medium, "nearest pharmacy near me", [.nearby]), "'near me' stays a lookup")
        XCTAssertEqual(try classify("Is there a pharmacy near me?"),
                       lookup(.high, "is there a pharmacy near me", [.nearby]))
    }

    // MARK: Step 13: the query (A2)

    func testLongQuestionBecomesKeywordQuery() throws {
        let rules = try rules()
        // Over 60 characters: the content words in order, request phrases, fillers and the name dropped.
        XCTAssertEqual(try classify("Aster, can you check what time the big Tesco on the high street closes tonight because I need milk?"),
                       lookup(.high, "time big tesco high street closes tonight milk", [.hours]))
        // At most 12 words.
        let long = "Aster, do you know how much a return ticket from London Kings Cross to Edinburgh Waverley costs on "
            + "the Friday evening train next week with a railcard?"
        XCTAssertEqual(try classify(long), lookup(.high, "return ticket london kings cross edinburgh waverley costs "
                                                  + "friday evening train next", [.price, .travel]))
        XCTAssertEqual(Intent.query(from: long, rules: rules)?.split(separator: " ").count, 12)
        // The boundary: 60 characters stay as he said them, 61 are cut.
        let sixty = "what time does the big tesco on the high street shut tonight"
        XCTAssertEqual(sixty.count, 60)
        XCTAssertEqual(Intent.query(from: sixty, rules: rules), sixty)
        let sixtyOne = "what time does the big tesco on the high street close tonight"
        XCTAssertEqual(sixtyOne.count, 61)
        XCTAssertEqual(Intent.query(from: sixtyOne, rules: rules), "time big tesco high street close tonight")
    }

    func testOver100CharactersSkipped() throws {
        let rules = try rules()
        let line = "How much does parking cost at Llanfairpwllgwyngyllgogerychwyrndrobwllllantysiliogogogoch station "
            + "for overnight international visitors tomorrow?"
        XCTAssertEqual(try classify(line), .skip(.long))
        XCTAssertNil(Intent.query(from: line, rules: rules), "nothing to send")
    }

    // MARK: Cues (leave-now B) and side talk (critique C)

    func testTravelTimeIsNotACue() throws {
        // leave-now B: a web search for travel time has no origin, and it would send his destinations out.
        XCTAssertEqual(try classify("how long to get to Leeds"), .skip(.noCue))
        XCTAssertEqual(try classify("how far is Leeds"), .skip(.noCue))
        XCTAssertEqual(try classify("How far is Leeds from here?"), .skip(.noCue))
    }

    func testSideTalkShapes() throws {
        for line in ["Hey Siri, set a timer for ten minutes", "hey Siri what's the price of bitcoin",
                     "Alexa, how much is a flat white", "Hey Google, what's the score in the Arsenal game?",
                     "Hey Meta, is the tube running", "Sam, do you know what time the match starts?",
                     "Hey Sam, is the train on time?", "Is Sarah's flight delayed?"] {
            XCTAssertEqual(try classify(line), .skip(.sideTalk), line)
        }
        // Brands, places and acknowledgements are not people.
        XCTAssertEqual(try classify("What are Sainsbury's opening hours today?"),
                       lookup(.high, "what are sainsbury's opening hours today", [.hours]))
        XCTAssertEqual(try classify("What time does McDonald's close tonight?"),
                       lookup(.high, "what time does mcdonald's close tonight", [.hours]))
        XCTAssertEqual(try classify("Is Nando's open now?"), lookup(.high, "is nando's open now", [.hours]))
        XCTAssertEqual(try classify("Is St John's Wood station open?"),
                       lookup(.high, "is st john's wood station open", [.hours]))
        XCTAssertEqual(try classify("Cool, how much is a flat white at Pret?"),
                       lookup(.high, "how much is a flat white at pret", [.price]))
        XCTAssertEqual(try classify("Hey Master, what time does Boots close today?"),
                       lookup(.high, "what time does boots close today", [.hours]), "a mishearing, not a person")
    }
}
