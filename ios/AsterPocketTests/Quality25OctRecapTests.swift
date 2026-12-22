// s1025 quality (25 Oct glasses test, item R1): "What did we just talk about?" right after a relaunch was answered
// with the conversation of 1.5 minutes before plus yesterday's weather and a plan from MEMORY's day summaries. The
// RECENT CONVERSATION item gave every earlier conversation the same kind of header ("Yesterday, …", "Earlier today,
// …") and nothing said which one "just" means. Synthetic conversations only (Europe/London, fixed dates). Nothing here
// is a phone, glasses or model measurement.

import XCTest

final class Quality25OctRecapTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 12:00 in London (GMT; yesterday is after the clocks went back too).
    private let noon = Date(timeIntervalSince1970: 1_793_016_000)

    private func at(_ minutes: Double) -> Date { noon.addingTimeInterval(minutes * 60) }

    private func talk(_ question: String, _ answer: String, endedMinutesAgo: Double) -> MemoryTranscript {
        let end = at(-endedMinutesAgo)
        var t = MemoryTranscript(id: UUID(), startedAt: end.addingTimeInterval(-60))
        t.lines = [MemoryTranscriptLine(id: UUID(), speaker: .you, text: question, at: end.addingTimeInterval(-60), isPrivate: nil,
                                        aside: nil, tool: nil),
                   MemoryTranscriptLine(id: UUID(), speaker: .aster, text: answer, at: end, isPrivate: nil, aside: nil,
                                        tool: nil)]
        t.endedAt = end
        return t
    }

    private func build(_ kind: RecentContextKind, earlier: [MemoryTranscript], current: [RecentEntry] = [],
                       access: RecentEarlierAccess = .ok) -> RecentContextOutcome {
        let part = access == .ok
            ? RecentContextPolicy.earlierPart(earlier, now: noon, timeZone: london, excluding: nil, privateToLens: true,
                                              forgottenShapes: [])
            : RecentEarlierPart.empty(at: noon)
        return RecentContextPolicy.build(RecentContextInput(kind: kind, now: noon, timeZone: london, flagOn: true,
                                                            offRecord: false, privateToLens: true, current: current,
                                                            currentStartedAt: current.isEmpty ? nil : at(-5), earlier: part,
                                                            earlierAccess: access, forgottenShapes: [], owedCallIds: []))
    }

    /// A cold start 2 minutes after the last conversation (the 25 Oct relaunch): that conversation is labelled the last
    /// one; yesterday's keeps its day header; the header says what "just" means.
    func testColdStartMarksTheLastConversation() {
        let yesterday = talk("Is it going to rain this evening?", "Light rain after six.", endedMinutesAgo: 20 * 60)
        let last = talk("How much are tickets for the harbour gig?", "From £24.", endedMinutesAgo: 2)
        let out = build(.cold, earlier: [last, yesterday])
        let text = out.text ?? ""
        XCTAssertTrue(text.contains("\nLast conversation (what you just talked about), earlier today, 11:57–11:58:\n"), text)
        XCTAssertTrue(text.contains("\nYesterday, 15:59–16:00:\n"), text)
        XCTAssertFalse(text.contains("Earlier today, 11:57"), "the newest one is the last conversation")
        XCTAssertTrue(text.contains(RecentContextPolicy.recapLine))
        // The last conversation still comes last (oldest first), right before nothing: no This conversation block.
        if let a = text.range(of: "Yesterday, "), let b = text.range(of: "Last conversation (") {
            XCTAssertTrue(a.upperBound <= b.lowerBound)
        }
        XCTAssertEqual(RecentContextPolicy.header(.ok).components(separatedBy: "\n").count, 4)
    }

    /// With this conversation in the item (a renewal), "just" means this conversation: no earlier block is "last".
    func testThisConversationIsTheRecapTarget() {
        let last = talk("How much are tickets for the harbour gig?", "From £24.", endedMinutesAgo: 30)
        let current = [RecentEntry(kind: .wearer, text: "What's the time in Lisbon?", at: at(-4), turn: 1),
                       RecentEntry(kind: .aster, text: "It's eleven there.", at: at(-4), turn: 1)]
        let out = build(.renewal, earlier: [last], current: current)
        let text = out.text ?? ""
        XCTAssertTrue(text.contains("This conversation (since 11:55):"), text)
        XCTAssertFalse(text.contains(RecentContextPolicy.lastLabel), text)
        XCTAssertTrue(text.contains("Earlier today, 11:29–11:30:"), text)
        XCTAssertTrue(text.contains(RecentContextPolicy.recapLine))
    }

    /// s1025 r2 (review should-fix): "what you just talked about" is a conversation that ended minutes ago, never
    /// yesterday's (round 1 labelled the newest earlier conversation at any age in the 24 h window). Yesterday's only
    /// conversation keeps its day header.
    func testYesterdaysConversationKeepsItsDayHeader() {
        let out = build(.cold, earlier: [talk("Is it going to rain this evening?", "Light rain after six.", endedMinutesAgo: 20 * 60)])
        let text = out.text ?? ""
        XCTAssertTrue(text.contains("\nYesterday, 15:59–16:00:\n"), text)
        XCTAssertFalse(text.contains(RecentContextPolicy.lastLabel), text)
    }

    /// The label needs the conversation to have ended within `lastLabelSeconds` (30 minutes); an older one this
    /// morning keeps "Earlier today".
    func testTheLabelNeedsARecentEnd() {
        XCTAssertEqual(RecentContextPolicy.lastLabelSeconds, 30 * 60)
        let recent = build(.cold, earlier: [talk("How much are tickets for the harbour gig?", "From £24.", endedMinutesAgo: 25)])
        XCTAssertTrue(recent.text?.contains("\nLast conversation (what you just talked about), earlier today, 11:34–11:35:\n") == true,
                      recent.text ?? "")
        let older = build(.cold, earlier: [talk("How much are tickets for the harbour gig?", "From £24.", endedMinutesAgo: 45)])
        let text = older.text ?? ""
        XCTAssertTrue(text.contains("\nEarlier today, 11:14–11:15:\n"), text)
        XCTAssertFalse(text.contains(RecentContextPolicy.lastLabel), text)
    }

    /// Without earlier conversations (continuity only), no recap line: there is nothing to tell apart.
    func testContinuityHeaderHasNoRecapLine() {
        XCTAssertFalse(RecentContextPolicy.header(.locked).contains(RecentContextPolicy.recapLine))
        XCTAssertTrue(RecentContextPolicy.header(.ok).contains(RecentContextPolicy.recapLine))
        for phrase in ["Asked what you just talked about", "the newest block alone"] {
            XCTAssertTrue(RecentContextPolicy.recapLine.contains(phrase), phrase)
        }
        // "without recall" also made the model deny keeping a log of the chats more often (convbench memory_honesty).
        XCTAssertFalse(RecentContextPolicy.recapLine.contains("recall"))
        // Critique point 16 kept the header to about 115 tokens; the recap line adds about 25 (2% of the item's cap).
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(RecentContextPolicy.header(.ok)), 145)
    }
}

/// s1025 r2 fix-up (skeptic should-fix, L1): 25 Oct, "price for <act> tickets" came with the act misheard, and the act
/// had been looked up two days before; RECENT CONVERSATION carries only the last 24 h, recall was never called (0/16
/// and 0/6 in text), and Aster asked for the venues again and again. The asks of earlier conversations that do not
/// travel as conversations now travel on one header line (the model's own search words: subject, city, month), at most
/// `maxOlderLookups`, from the last `olderLookupDays`, never a private, forgotten or off-the-record one. s1025 r2
/// re-check: newest first, and the lead says to ask which before searching when more than one could be meant.
/// Synthetic conversations only (Europe/London, fixed dates).
final class Quality25OctOlderLookupsTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 12:00 in London (GMT).
    private let noon = Date(timeIntervalSince1970: 1_793_016_000)

    private func at(_ minutes: Double) -> Date { noon.addingTimeInterval(minutes * 60) }

    private func line(_ speaker: MemoryTranscriptLine.Speaker, _ text: String, _ when: Date, aside: String? = nil,
                      tool: String? = nil, forgotten: Bool = false, isPrivate: Bool? = nil) -> MemoryTranscriptLine {
        var l = MemoryTranscriptLine(id: UUID(), speaker: speaker, text: text, at: when, isPrivate: isPrivate, aside: aside,
                                     tool: tool)
        if forgotten { l.forgottenBy = "fp" }
        return l
    }

    /// A conversation that ended `minutesAgo`: the wearer's question, then each ask (and a result) a minute apart.
    private func lookup(_ question: String, asks: [String], minutesAgo: Double, tool: String = "quick_search",
                        forgotten: Bool = false) -> MemoryTranscript {
        let end = at(-minutesAgo)
        var t = MemoryTranscript(id: UUID(), startedAt: end.addingTimeInterval(-120))
        t.lines = [line(.you, question, end.addingTimeInterval(-120), forgotten: forgotten)]
        for ask in asks {
            t.lines.append(line(.aster, ask, end.addingTimeInterval(-60), aside: "ask", tool: tool))
            t.lines.append(line(.aster, "From £24 at the first venue.", end.addingTimeInterval(-30), aside: "result", tool: tool))
        }
        t.lines.append(line(.aster, "Tickets start at £24.", end))
        t.endedAt = end
        return t
    }

    private func build(_ earlier: [MemoryTranscript], offRecord: Set<UUID> = [], access: RecentEarlierAccess = .ok,
                       privateToLens: Bool = true,
                       isPrivate: @escaping (String, RecentEntry.Kind) -> Bool = { _, _ in false }) -> RecentContextOutcome {
        let part = RecentContextPolicy.earlierPart(earlier, now: noon, timeZone: london, excluding: nil, offRecord: offRecord,
                                                   privateToLens: privateToLens, forgottenShapes: [], isPrivate: isPrivate)
        return RecentContextPolicy.build(RecentContextInput(kind: .cold, now: noon, timeZone: london, flagOn: true,
                                                            offRecord: false, privateToLens: privateToLens, current: [],
                                                            currentStartedAt: nil, earlier: part, earlierAccess: access,
                                                            forgottenShapes: [], owedCallIds: []))
    }

    /// Sat 24 Oct 19:40 (BST), outside the 24 h window: its ask travels on the header's last line, with its day; the
    /// result does not (asks only); a conversation inside the window keeps its own block.
    func testALookupFromDaysAgoTravels() {
        let saturday = lookup("How much are tickets for that gig in March?", asks: ["Halden Rue Manchester March tickets"],
                              minutesAgo: 2480)
        let today = MemoryTranscript(id: UUID(), startedAt: at(-121))
        var t = today
        t.lines = [line(.you, "Is it going to rain later?", at(-121)), line(.aster, "Dry until the evening.", at(-120))]
        t.endedAt = at(-120)
        let out = build([t, saturday])
        let text = out.text ?? ""
        XCTAssertTrue(text.contains(RecentContextPolicy.header(.ok) + "\n" + RecentContextPolicy.olderLookupsLead
                                    + "Sat 24 Oct, Halden Rue Manchester March tickets.\n\n"), text)
        XCTAssertFalse(text.contains("From £24 at the first venue"), "asks only")
        XCTAssertTrue(text.contains("\nEarlier today, 09:59–10:00:\n"), text)
        XCTAssertEqual(out.olderLookups, 1)
        // s1025 r2 re-check 2: one search on the line, so 69dea01's lead (no "ask which" clause).
        XCTAssertEqual(RecentContextPolicy.olderLookupsLead,
                       "Your own searches on earlier days (who or what a request may be about): ")
    }

    /// Only the item's safe, recent, distinct lookups: none older than 7 days, none private, forgotten or off the
    /// record, no picture, a repeat once (the newer one), at most four (the newest, s1025 r2 re-check: shown newest
    /// first).
    func testOnlyRecentSafeDistinctLookupsTravel() {
        let old = lookup("Tickets?", asks: ["Old Act Leeds tickets"], minutesAgo: 8 * 1440)
        let privateAsk = lookup("Where can I get it?", asks: ["PRIVATE clinic opening hours"], minutesAgo: 3000)
        let forgotten = lookup("Forget this one later", asks: ["Forgotten Act Bristol tickets"], minutesAgo: 3100, forgotten: true)
        let offRecord = lookup("Off the record question", asks: ["Secret Act Cardiff tickets"], minutesAgo: 3200)
        let picture = lookup("Show me the venue", asks: ["Larkspur Hall"], minutesAgo: 3300, tool: "show_image")
        let repeatOld = lookup("Tickets for them?", asks: ["Halden Rue Manchester March tickets"], minutesAgo: 6000)
        let repeatNew = lookup("Tickets for them again?", asks: ["Halden Rue Manchester March tickets"], minutesAgo: 2500)
        let more = (1...5).map { n in
            lookup("Question \(n)?", asks: ["Act \(n) Glasgow February tickets"], minutesAgo: 4000 + Double(n) * 100)
        }
        let out = build([old, privateAsk, forgotten, offRecord, picture, repeatOld, repeatNew] + more,
                        offRecord: [offRecord.id], isPrivate: { text, _ in text.contains("PRIVATE") })
        let text = out.text ?? ""
        for never in ["Old Act", "PRIVATE", "Forgotten Act", "Secret Act", "Larkspur Hall"] {
            XCTAssertFalse(text.contains(never), never)
        }
        XCTAssertEqual(text.components(separatedBy: "Halden Rue Manchester March tickets").count - 1, 1, "a repeat once")
        XCTAssertEqual(out.olderLookups, RecentContextPolicy.maxOlderLookups)
        XCTAssertEqual(RecentContextPolicy.maxOlderLookups, 4)
        // The newest four: Halden Rue (2500 min ago), then Act 1, Act 2, Act 3 (4100-4300); Act 4 and 5 are older.
        XCTAssertTrue(text.contains("Act 1 Glasgow") && text.contains("Act 2 Glasgow") && text.contains("Act 3 Glasgow"), text)
        XCTAssertFalse(text.contains("Act 4 Glasgow") || text.contains("Act 5 Glasgow"), text)
        let order = ["Halden Rue", "Act 1 Glasgow", "Act 2 Glasgow", "Act 3 Glasgow"].map { text.range(of: $0)?.lowerBound }
        XCTAssertFalse(order.contains(nil), text)
        XCTAssertEqual(order.compactMap { $0 }, order.compactMap { $0 }.sorted(), "newest first: \(text)")
    }

    /// s1025 r2 re-check (should-fix): two acts in the same city and month on the line and a turn that names neither
    /// ("Check both and tell me which works out less"): Aster searched the first-listed, older act without asking in 3 of
    /// 6 trials, and never named both. The searches go newest first, and the lead says to ask which before searching,
    /// naming them, when more than one could be meant. Synthetic acts.
    func testTwoActsGoNewestFirstUnderALeadThatSaysToAskWhich() {
        let older = lookup("Is Tobin Hale doing Newcastle in May?", asks: ["Tobin Hale Newcastle May tickets"],
                           minutesAgo: 4000)
        let newer = lookup("Is Wrenna Lisk doing Newcastle in May?", asks: ["Wrenna Lisk Newcastle May tickets"],
                           minutesAgo: 2480)
        let text = build([older, newer]).text ?? ""
        XCTAssertTrue(text.hasSuffix(RecentContextPolicy.olderLookupsAskLead + "Sat 24 Oct, Wrenna Lisk Newcastle May tickets; "
                                     + "Fri 23 Oct, Tobin Hale Newcastle May tickets."), text)
        for phrase in ["newest first", "if more than one could be meant, ask which before you search, naming them"] {
            XCTAssertTrue(RecentContextPolicy.olderLookupsAskLead.contains(phrase), phrase)
        }
    }

    /// s1025 r2 re-check 2 (should-fix): the "ask which" clause may make Aster ask for the act again when only one act is
    /// on the line, the 25 Oct complaint the line was meant to fix: a search carried the act in 14/28 trials against
    /// 18/29 with 69dea01's line (pooled with the fix-up's runs 29/52 against 36/53). The clause and the newest-first
    /// order now go on the line only when two of its searches could answer the same request (they share at least
    /// `olderLookupsSharedWords` words: two acts in one city and month); otherwise the line is 69dea01's, oldest first,
    /// byte for byte. Synthetic acts.
    func testTheAskWhichLeadGoesOnlyWhenTwoSearchesCouldBeMeant() {
        let act = lookup("Is Bryony Kestle doing Bristol in March?", asks: ["Bryony Kestle Bristol March tickets"],
                         minutesAgo: 2480)
        // One act and an unrelated search (the re-check's one-act shape): 69dea01's line.
        let lido = lookup("Is the lido open?", asks: ["Clifton Lido opening hours"], minutesAgo: 5800)
        let one = build([lido, act]).text ?? ""
        XCTAssertTrue(one.hasSuffix(RecentContextPolicy.olderLookupsLead + "Thu 22 Oct, Clifton Lido opening hours; "
                                    + "Sat 24 Oct, Bryony Kestle Bristol March tickets."), one)
        XCTAssertFalse(one.contains("ask which"), one)
        // Two acts in one city and month: the ask lead, newest first.
        let other = lookup("Is Ansel Treadway doing Bristol in March?", asks: ["Ansel Treadway Bristol March tickets"],
                           minutesAgo: 5800)
        let two = build([other, act]).text ?? ""
        XCTAssertTrue(two.hasSuffix(RecentContextPolicy.olderLookupsAskLead + "Sat 24 Oct, Bryony Kestle Bristol March tickets; "
                                    + "Thu 22 Oct, Ansel Treadway Bristol March tickets."), two)
        // The rule (s1025 r3: each names someone or something the other does not, and they share a word; it was two shared
        // words). Two acts in different cities and months that share "tickets" moved from apart to confusable: "How much
        // are the tickets?" could mean either (lens B's two-act pairs, testTwoSearchesCouldBeMeantWhenEachNamesSomething…).
        for confusable in [["Tobin Hale Newcastle May tickets", "Wrenna Lisk Newcastle May tickets"],
                           ["Harrogate weather this weekend", "Ivo Brandt Leeds tickets", "Cass Varrow Leeds tickets"],
                           ["London Lisbon December flights", "London Porto December flights"],
                           ["Halden Rue Manchester March tickets", "Odile Marsh Bristol May tickets"]] {
            XCTAssertTrue(RecentContextPolicy.olderLookupsConfusable(confusable), "\(confusable)")
        }
        for apart in [["Brackenford Arena car park", "Wrenna Lisk Newcastle May tickets"],
                      ["Glasgow weather this weekend", "Ivo Brandt Glasgow February tickets"],
                      ["Corvane Hotel in Edinburgh for two", "Brannock Street bakery in the Old Town"],
                      ["Bryony Kestle Bristol March tickets"]] {
            XCTAssertFalse(RecentContextPolicy.olderLookupsConfusable(apart), "\(apart)")
        }
        XCTAssertEqual(RecentContextPolicy.lookupNames(RecentContextPolicy.lookupWords("Bryony Kestle Bristol March tickets 2027")),
                       ["bryony", "kestle", "bristol"])
    }

    /// s1025 r3 (re-check 3, should-fix): 50fb07d's test (two shared words) was a poor proxy for "could be meant": it put
    /// the clause on 8 of lens B's 10 unrelated pairs, on one act searched twice and on a real 25 Oct shape (a
    /// generic search of the event, then the act's own search of it), and missed 6 of 9 pairs of two acts. Two searches
    /// could be meant now when each names someone or something the other does not (words outside the common search words)
    /// and they share a word. Lens B's synthetic pairs.
    func testTwoSearchesCouldBeMeantWhenEachNamesSomethingTheOtherDoes() {
        let twoActs: [[String]] = [
            ["Ivo Brandt Glasgow February tickets", "Cass Varrow Glasgow February tickets"],
            ["Ivo Brandt Glasgow March tickets", "Cass Varrow Glasgow May tickets"],
            ["Ivo Brandt tour dates", "Cass Varrow tour dates"],
            ["Ivo Brandt Glasgow February tickets", "Cass Varrow Glasgow gig"],
            ["Ivo Brandt tickets", "Cass Varrow tickets"],
            ["Ivo Brandt concert Leeds", "Cass Varrow Leeds O2 Academy"],
            ["Ivo Brandt February", "Cass Varrow February"],
            ["Ivo Brandt Glasgow prices", "Cass Varrow Glasgow tickets"],
        ]
        for pair in twoActs { XCTAssertTrue(RecentContextPolicy.olderLookupsConfusable(pair), "two acts: \(pair)") }
        let apart: [[String]] = [
            // One act searched twice, and a generic search with the act's own search of the same event (25 Oct's shape).
            ["Halden Rue Manchester March tickets", "Halden Rue setlist"],
            ["Ivo Brandt Glasgow February tickets", "Ivo Brandt Glasgow parking"],
            ["concert tickets March Bristol price range", "Bryony Kestle March concerts Bristol line up venue"],
            // Unrelated searches of one place: only the place is a name.
            ["Leeds restaurants Saturday", "Leeds trains Saturday"], ["Manchester weather tomorrow", "Manchester parking tomorrow"],
            ["Bristol weather this weekend", "Bristol events this weekend"], ["London weather", "London Bridge closures"],
            // Two acts that share no word at all.
            ["Ivo Brandt Barrowland", "Cass Varrow O2 Academy Glasgow"],
        ]
        for pair in apart { XCTAssertFalse(RecentContextPolicy.olderLookupsConfusable(pair), "apart: \(pair)") }
        // The 25 Oct shape on the line: 69dea01's lead, oldest first.
        let generic = lookup("How much are tickets for that gig in March?", asks: ["concert tickets March Bristol price range"],
                             minutesAgo: 5000)
        let act = lookup("Who's playing that March gig?", asks: ["Bryony Kestle March concerts Bristol line up venue"],
                         minutesAgo: 4990)
        let text = build([generic, act]).text ?? ""
        XCTAssertTrue(text.contains(RecentContextPolicy.olderLookupsLead + "Fri 23 Oct, concert tickets March Bristol price range; "
                                    + "Fri 23 Oct, Bryony Kestle March concerts Bristol line up venue."), text)
    }

    /// s1025 r3 fix-up (skeptic, nit): 70bc079 counted question words ("how", "much", "what", "when", "who") and verbs
    /// ("playing", "going") as names, so searches worded as questions got the ask-which clause: an act and a car park, an
    /// act and the weather, one act searched twice, the 25 Oct shape. Question and auxiliary words never count now, and
    /// event and weather words are no names; two acts asked about in question form still get the clause. Synthetic.
    func testQuestionWordsNeverMakeTwoSearchesConfusable() {
        let apart: [[String]] = [
            ["How much are tickets for Mira Solenne?", "How much is parking at Usher Hall?"],
            ["When is Mira Solenne playing in Leeds?", "When is it going to rain in Leeds?"],
            ["Who is Mira Solenne?", "When is Mira Solenne touring?"],
            ["What's on in Glasgow?", "Is Mira Solenne playing in Glasgow?"],
        ]
        for pair in apart { XCTAssertFalse(RecentContextPolicy.olderLookupsConfusable(pair), "apart: \(pair)") }
        let twoActs: [[String]] = [
            ["How much are tickets for Mira Solenne in Leeds?", "How much are tickets for Theo Brack in Leeds?"],
            ["When is Mira Solenne playing at Usher Hall?", "When is Theo Brack playing at Usher Hall?"],
        ]
        for pair in twoActs { XCTAssertTrue(RecentContextPolicy.olderLookupsConfusable(pair), "two acts: \(pair)") }
    }

    /// s1025 r3 (re-check 3, should-fix): two acts where one was searched within 24 h: that search travels in its
    /// conversation's block, so only the other was on the line and the clause never went on. The block's searches count.
    func testASearchInThe24HourBlockCountsForTheAskWhichLead() {
        let older = lookup("Is Ivo Brandt playing Glasgow in February?", asks: ["Ivo Brandt Glasgow February tickets"],
                           minutesAgo: 3 * 1440)
        let today = lookup("And Cass Varrow?", asks: ["Cass Varrow Glasgow February tickets"], minutesAgo: 300)
        let text = build([older, today]).text ?? ""
        XCTAssertTrue(text.contains(RecentContextPolicy.olderLookupsAskLead + "Fri 23 Oct, Ivo Brandt Glasgow February tickets."),
                      text)
        XCTAssertTrue(text.contains("Looked up: Cass Varrow Glasgow February tickets"), text)
        // A block search the clause has nothing to do with (no name of its own) changes nothing.
        let weather = lookup("Will it rain?", asks: ["Glasgow weather this weekend"], minutesAgo: 300)
        XCTAssertTrue((build([older, weather]).text ?? "").contains(RecentContextPolicy.olderLookupsLead
                                                                     + "Fri 23 Oct, Ivo Brandt Glasgow February tickets."))
    }

    /// A long ask is cut at a word to `olderLookupCharacters`; with only older lookups the item still goes (a cold start
    /// after two quiet days), and without earlier access (locked, Memory off) nothing travels.
    func testOlderLookupsAloneAndTheirLimits() {
        let long = "Halden Rue Manchester March tickets prices both nights Larkspur Hall and Northmoor Arena seated "
            + "standing compare cheapest options"
        let out = build([lookup("How much?", asks: [long], minutesAgo: 2600)])
        XCTAssertEqual(out.text, RecentContextPolicy.header(.ok) + "\n" + RecentContextPolicy.olderLookupsLead + "Sat 24 Oct, "
                       + RecentText.clip(long, RecentContextPolicy.olderLookupCharacters) + ".", "the item goes with the lookups alone")
        XCTAssertEqual(RecentContextPolicy.olderLookupCharacters, 100)
        XCTAssertNil(build([lookup("How much?", asks: [long], minutesAgo: 2600)], access: .locked).text?
            .range(of: RecentContextPolicy.olderLookupsLead))
        XCTAssertNil(build([lookup("How much?", asks: [long], minutesAgo: 2600)], access: .memoryOff).text?
            .range(of: RecentContextPolicy.olderLookupsLead))
    }

    private typealias Said = (speaker: MemoryTranscriptLine.Speaker, text: String, aside: String?, isPrivate: Bool?)

    /// A conversation that ended `minutesAgo`, its lines 10 s apart (an aside is a quick search's).
    private func conversation(_ minutesAgo: Double, _ lines: [Said]) -> MemoryTranscript {
        let end = at(-minutesAgo)
        var t = MemoryTranscript(id: UUID(), startedAt: end.addingTimeInterval(-Double(lines.count) * 10))
        t.lines = lines.enumerated().map { i, l in
            line(l.speaker, l.text, end.addingTimeInterval(-Double(lines.count - i) * 10), aside: l.aside,
                 tool: l.aside == nil ? nil : "quick_search", isPrivate: l.isPrivate)
        }
        t.endedAt = end
        return t
    }

    /// 79 lines after a wearer line and its ask: the newest `earlierLinesScanned` (80) of the conversation begin at the ask,
    /// after its wearer line.
    private var filler: [Said] {
        var out: [Said] = [(.aster, "Anything else?", nil, nil)]
        for n in 0..<39 { out += [(.you, "Filler question \(n)?", nil, nil), (.aster, "Filler answer \(n).", nil, nil)] }
        return out
    }

    /// The re-check's private turns, a turn the scan begins inside and a turn the archive's dedupe splits from its wearer
    /// line, ending `base` minutes ago and older, each with the words that must never travel. The wearer lines are marked
    /// as the archive marks them (`MemoryAutoLearner.privateLine`, pinned below): a line that asks for privacy, and the
    /// next wearer line after a bare request; Aster's lines and searches carry no mark of their own.
    private func privateTurns(base: Double) -> [(conversation: MemoryTranscript, never: String)] {
        [(conversation(base, [(.you, "Privately, find me tickets for Friday's gig in Leeds.", nil, true),
                              (.aster, "Wrenna Lisk Leeds tickets Friday", "ask", nil),
                              (.aster, "From £30.", "result", nil), (.aster, "They start at £30.", nil, nil)]), "Wrenna Lisk"),
         (conversation(base + 100, [(.you, "Keep the next thing secret.", nil, true), (.aster, "Okay.", nil, nil),
                                    (.you, "How much are engagement rings at Halloway?", nil, true),
                                    (.aster, "Halloway Jewellers engagement ring prices", "ask", nil),
                                    (.aster, "From £900.", nil, nil)]), "Halloway"),
         (conversation(base + 200, [(.you, "Keep this secret: flights to Lisbon in December?", nil, true),
                                    (.aster, "London Lisbon December flight prices", "ask", nil),
                                    (.aster, "About £120 return.", nil, nil)]), "Lisbon"),
         // An ask itself marked private (the archive marks none today; a backstop).
         (conversation(base + 300, [(.you, "What's on at the Tivoli?", nil, nil),
                                    (.aster, "Tivoli Bath cinema listings tonight", "ask", true),
                                    (.aster, "Three films.", nil, nil)]), "Tivoli Bath cinema"),
         // The scan's newest 80 lines begin at the ask, after its private wearer line.
         (conversation(base + 400, [(.you, "Privately, check the Corran Vale tour dates.", nil, true),
                                    (.aster, "Corran Vale tour dates 2027", "ask", nil)] + filler), "Corran Vale"),
         // A private line said twice running: the archive keeps the newer copy, so the older one's ask follows no wearer
         // line in its group.
         (conversation(base + 500, [(.you, "Privately, price for Mara Quill tickets.", nil, true),
                                    (.aster, "Mara Quill Bristol tickets price", "ask", nil),
                                    (.you, "Privately, price for Mara Quill tickets.", nil, true),
                                    (.aster, "Checking.", nil, nil)]), "Mara Quill")]
    }

    /// The same before-the-scan shape with a forgotten wearer line: the turn goes with it, as a forgotten turn does
    /// inside the scan (`archiveTurns`, review fix R2).
    private func forgottenBeforeTheScan(_ minutesAgo: Double) -> MemoryTranscript {
        var t = conversation(minutesAgo, [(.you, "How much are Elsby Thorn tickets?", nil, nil),
                                          (.aster, "Elsby Thorn Sheffield tickets", "ask", nil)] + filler)
        t.lines[0].forgottenBy = "fp"
        return t
    }

    /// s1025 r2 re-check (must-fix): a search from a turn the wearer asked to keep private never travels on the line,
    /// whatever its own words, with Private to lens on or off: inside the window the same turn goes out only as
    /// "[private detail]" (`renderArchiveTurn`), and recall and the memory extractor treat it as private too
    /// (`MemoryExtraction.indexed`). The re-check's shapes ("Privately, find me …", a bare request and the next line,
    /// "Keep this secret: …"), an ask itself marked private, a private turn whose wearer line lies before the newest 80
    /// lines the scan reads, a private line said twice running, and a forgotten turn the scan begins inside. Synthetic
    /// lines.
    func testASearchFromAPrivateTurnNeverTravels() {
        // The marks are the archive's own (`MemoryAutoLearner.privateLine` runs `MemorySaveIntent`).
        XCTAssertTrue(MemorySaveIntent.asksPrivate("Privately, find me tickets for Friday's gig in Leeds."))
        XCTAssertTrue(MemorySaveIntent.asksPrivateWithoutFact("Keep the next thing secret."), "a bare request: the next line")
        XCTAssertFalse(MemorySaveIntent.asksPrivate("How much are engagement rings at Halloway?"), "private by the carry only")
        XCTAssertTrue(MemorySaveIntent.asksPrivate("Keep this secret: flights to Lisbon in December?"))
        XCTAssertTrue(MemorySaveIntent.asksPrivate("Privately, check the Corran Vale tour dates."))
        XCTAssertTrue(MemorySaveIntent.asksPrivate("Privately, price for Mara Quill tickets."))
        XCTAssertEqual(filler.count + 1, RecentContextPolicy.earlierLinesScanned)
        let turns = privateTurns(base: 2600)
        let open = lookup("How much are tickets for that gig in March?", asks: ["Halden Rue Manchester March tickets"],
                          minutesAgo: 3200)
        for privateToLens in [true, false] {
            let out = build(turns.map { $0.conversation } + [forgottenBeforeTheScan(3150), open], privateToLens: privateToLens)
            let text = out.text ?? ""
            for never in turns.map({ $0.never }) + ["Elsby Thorn"] {
                XCTAssertFalse(text.contains(never), "\(never) (Private to lens \(privateToLens))")
            }
            XCTAssertTrue(text.contains(RecentContextPolicy.olderLookupsLead), text)
            XCTAssertTrue(text.contains("Halden Rue Manchester March tickets"), "an open search still travels: \(text)")
            XCTAssertEqual(out.olderLookups, 1, "Private to lens \(privateToLens)")
        }
    }

    /// The same turns inside the 24 h window, each the only earlier conversation, Private to lens on: a private turn's
    /// search is a pointer there too when its group holds no wearer line (the scan begins inside the turn, or the dedupe
    /// split the turn from its repeated wearer line), and a forgotten turn the scan begins inside never travels.
    func testAPrivateTurnStaysPrivateInTheWindowWhenItsWearerLineIsNotInItsGroup() {
        let clock = RecentContextPolicy.clockFormatter(london)
        for (t, never) in privateTurns(base: 100) {
            let text = build([t]).text ?? ""
            XCTAssertFalse(text.contains(never), "\(never): \(text)")
            if let ask = t.lines.first(where: { $0.aside == "ask" }) {
                XCTAssertTrue(text.contains(clock.string(from: ask.at) + " Looked up: " + RecentContextPolicy.pointerText),
                              "\(never): the search travels as a pointer: \(text)")
            }
        }
        let text = build([forgottenBeforeTheScan(100)]).text ?? ""
        XCTAssertFalse(text.contains("Elsby Thorn"), text)
        XCTAssertTrue(text.contains("User: Filler question 0?"), "the turns after it travel: \(text)")
    }

    /// A lookup of a conversation that travels whole (inside the window) is not repeated in the block.
    func testATravellingConversationsLookupIsNotRepeated() {
        let out = build([lookup("Tickets for the gig?", asks: ["Halden Rue Manchester March tickets"], minutesAgo: 200)])
        let text = out.text ?? ""
        XCTAssertFalse(text.contains(RecentContextPolicy.olderLookupsLead), text)
        XCTAssertFalse(text.contains(RecentContextPolicy.olderLookupsAskLead), text)
        XCTAssertEqual(text.components(separatedBy: "Halden Rue Manchester March tickets").count - 1, 1)
        XCTAssertEqual(out.olderLookups, 0)
    }
}

/// s1025 r2 re-check 2 (must-fix): "Keep the next thing private." (and "Keep the next one private.", "… private,
/// please.") marked nothing. `MemorySaveIntent.asksPrivate` caught only "keep this / it / that private", "privately" and
/// "secret", so the archive marked neither that line nor the next, and the next turn's search travelled on the
/// older-lookups line ("Fri 23 Oct, Corvane Hotel Edinburgh two nights") with Private to lens on and off, and in plain
/// text in the 24 h block; recall, the extractor, RECENT CONVERSATION's own log and the journal treated it as open too.
/// Every line here is written the way the app writes it (`MemoryAutoLearner.lineAppended` / `asideAppended`, into a real
/// encrypted archive), so every private mark is the archive's own, never a hand mark. Synthetic lines.
@MainActor
final class Quality25OctPrivateRequestTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 12:00 in London (GMT).
    private let noon = Date(timeIntervalSince1970: 1_793_016_000)
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("q25-private-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    enum Step {
        case you(String)
        case aster(String)
        /// A quick search's ask, and its result right behind it.
        case ask(String)
        /// A camera look's ask (its description is Aster's line).
        case look(String)
    }

    private func rig() -> (MemoryTranscriptArchive, MemoryAutoLearner) {
        let archive = MemoryTranscriptArchive(directory: dir.appendingPathComponent(UUID().uuidString), flushDelay: 60)
        archive.configure(keys: FakeMemoryKeys())
        archive.unlock()
        let learner = MemoryAutoLearner(archive: archive, vault: MemoryVault())
        XCTAssertTrue(learner.isActive, "the archive is open")
        return (archive, learner)
    }

    /// One conversation that ended `endedMinutesAgo`, its steps 5 s apart: wearer and Aster lines through `lineAppended`
    /// (History's onLine), asks and results through `asideAppended`.
    @discardableResult
    private func converse(_ learner: MemoryAutoLearner, _ steps: [Step], endedMinutesAgo: Double) -> UUID {
        let id = UUID()
        let end = noon.addingTimeInterval(-endedMinutesAgo * 60)
        let start = end.addingTimeInterval(-Double(steps.count + 1) * 5)
        var at = start.addingTimeInterval(5)
        for step in steps {
            switch step {
            case .you(let text):
                learner.lineAppended(conversation: id, startedAt: start,
                                     line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: text, at: at), addressed: true)
            case .aster(let text):
                learner.lineAppended(conversation: id, startedAt: start,
                                     line: MemoryTranscriptLine(id: UUID(), speaker: .aster, text: text, at: at), addressed: nil)
            case .ask(let text):
                let ask = MemoryTranscriptLine(id: UUID(), speaker: .aster, text: text, at: at, aside: "ask", tool: "quick_search")
                XCTAssertTrue(learner.asideAppended(conversation: id, startedAt: start, line: ask, after: nil))
                let result = MemoryTranscriptLine(id: UUID(), speaker: .aster, text: "From £40.", at: at.addingTimeInterval(1),
                                                  aside: "result", tool: "quick_search")
                XCTAssertTrue(learner.asideAppended(conversation: id, startedAt: start, line: result, after: ask.id))
            case .look(let text):
                let ask = MemoryTranscriptLine(id: UUID(), speaker: .aster, text: text, at: at, aside: "ask", tool: "look")
                XCTAssertTrue(learner.asideAppended(conversation: id, startedAt: start, line: ask, after: nil))
            }
            at = at.addingTimeInterval(5)
        }
        learner.archive.end(id, at: end)
        return id
    }

    /// The cold-start RECENT CONVERSATION item, as `recentEarlierPart` and `build` make it.
    private func item(_ archive: MemoryTranscriptArchive, privateToLens: Bool) -> RecentContextOutcome {
        let part = RecentContextPolicy.earlierPart(archive.transcripts, now: noon, timeZone: london, excluding: nil,
                                                   privateToLens: privateToLens, forgottenShapes: archive.forgottenShapes)
        return RecentContextPolicy.build(RecentContextInput(kind: .cold, now: noon, timeZone: london, flagOn: true,
                                                            offRecord: false, privateToLens: privateToLens, current: [],
                                                            currentStartedAt: nil, earlier: part, earlierAccess: .ok,
                                                            forgottenShapes: archive.forgottenShapes, owedCallIds: []))
    }

    /// The forward requests the re-check named, and their kin, each followed by the line it asks to keep private.
    private let forward: [(request: String, next: String, ask: String, never: String)] = [
        ("Keep the next thing private.", "How much is a room at the Corvane Hotel in Edinburgh?",
         "Corvane Hotel Edinburgh two nights", "Corvane"),
        ("Keep the next one private.", "When does the Brannock Street bakery open?", "Brannock Street bakery opening hours",
         "Brannock"),
        ("Keep the next thing private, please.", "Find Halverd Jewellers engagement rings.",
         "Halverd Jewellers engagement rings", "Halverd"),
        ("Aster, keep what I say next private.", "Tickets for Odile Marsh in Bristol?", "Odile Marsh Bristol tickets", "Odile"),
        ("Keep this next bit private.", "Find a family lawyer near Kelso.", "Family lawyer Kelso", "Kelso"),
    ]

    /// The rule itself: the forward requests ask for privacy and carry no fact (the next wearer line is the fact), on word
    /// edges; a line that only talks about keeping something private is never marked.
    func testAForwardPrivateRequestAsksForPrivacyWithNoFactOfItsOwn() {
        for f in forward {
            XCTAssertTrue(MemorySaveIntent.asksPrivate(f.request), f.request)
            XCTAssertTrue(MemorySaveIntent.asksPrivateWithoutFact(f.request), "\(f.request): the next line is the fact")
            XCTAssertFalse(MemorySaveIntent.asksPrivate(f.next), "\(f.next): private by the carry only")
        }
        XCTAssertFalse(MemorySaveIntent.asksPrivateWithoutFact("Keep the next thing private: my locker is 108."),
                       "a fact of its own")
        for open in ["How do I keep my profile private?", "Keep my profile private in the app settings.",
                     "Is the next one private?", "The next thing on my list is the bins.", "Should I keep the next one?",
                     "Keep the next one for me."] {
            XCTAssertFalse(MemorySaveIntent.asksPrivate(open), open)
        }
    }

    /// Older lookups (Fri 23 Oct, outside the 24 h window): the private turn's search never travels, with Private to lens
    /// on or off; an open search still does. The archive's own marks: the request and the line after it.
    func testASearchAfterAForwardPrivateRequestNeverTravels() {
        let (archive, learner) = rig()
        var ids: [UUID] = []
        for (n, f) in forward.enumerated() {
            ids.append(converse(learner, [.you(f.request), .aster("Okay."), .you(f.next), .ask(f.ask), .aster("From £40.")],
                                endedMinutesAgo: 4300 + Double(n) * 10))
        }
        converse(learner, [.you("What's the weather in Harrogate this weekend?"), .ask("Harrogate weather this weekend"),
                           .aster("Dry and mild.")], endedMinutesAgo: 4400)
        for (id, f) in zip(ids, forward) {
            let marks = archive.transcript(id)?.lines.filter { $0.speaker == .you }.map { $0.isPrivate == true }
            XCTAssertEqual(marks, [true, true], "\(f.request): the request and the next wearer line are private")
        }
        for privateToLens in [true, false] {
            let out = item(archive, privateToLens: privateToLens)
            let text = out.text ?? ""
            for f in forward {
                XCTAssertFalse(text.contains(f.never), "\(f.never) (Private to lens \(privateToLens)): \(text)")
            }
            XCTAssertTrue(text.contains("Harrogate weather this weekend"), "an open search still travels: \(text)")
            XCTAssertEqual(out.olderLookups, 1, "Private to lens \(privateToLens)")
        }
    }

    /// The same turn inside the 24 h window goes as "[private detail]" (Private to lens on), and recall and the extractor
    /// treat it as private.
    func testAForwardPrivateTurnIsPrivateInTheWindowInRecallAndForTheExtractor() {
        let (archive, learner) = rig()
        let f = forward[0]
        let id = converse(learner, [.you(f.request), .aster("Okay."), .you(f.next), .ask(f.ask), .aster("Rooms from £140."),
                                    .you("Thanks, that's all for now."), .aster("Any time.")], endedMinutesAgo: 100)
        let text = item(archive, privateToLens: true).text ?? ""
        XCTAssertFalse(text.contains(f.never), text)
        XCTAssertTrue(text.contains("User: " + RecentContextPolicy.pointerText), text)
        XCTAssertTrue(text.contains("Looked up: " + RecentContextPolicy.pointerText), text)
        let hits = learner.searchConversations(MemoryTranscriptQuery(text: "Corvane Hotel Edinburgh"))
        XCTAssertFalse(hits.isEmpty, "recall finds the turn")
        for hit in hits {
            XCTAssertTrue(MemoryTranscriptSearch.isPrivate(hit), "recall treats it as private: \(hit.text)")
        }
        guard let t = archive.transcript(id), let batch = MemoryExtraction.batch(t, notes: [], timeZone: london) else {
            return XCTFail("a batch")
        }
        XCTAssertFalse(batch.request.lines.contains { $0.text.contains(f.never) }, "never sent to the extractor")
    }

    /// RECENT CONVERSATION's own log of this conversation (`RecentTurnLog`) and the journal follow the same rule.
    func testThisConversationsLogAndTheJournalMarkTheLineAfterAForwardRequest() {
        let t0 = noon.addingTimeInterval(-300)
        for f in forward {
            var log = RecentTurnLog()
            log.turnBegan(itemId: "i1")
            XCTAssertEqual(log.wearer(f.request, itemId: "i1", at: t0)?.isPrivate, true, f.request)
            log.turnBegan(itemId: "i2")
            XCTAssertEqual(log.wearer(f.next, itemId: "i2", at: t0.addingTimeInterval(5))?.isPrivate, true, f.next)
            log.responseCreated(id: "r2")
            XCTAssertNotNil(log.ask(callId: "c2", tool: "quick_search", arguments: #"{"query":"\#(f.ask)"}"#, responseId: "r2",
                                    at: t0.addingTimeInterval(6)))
            log.askStarted(callId: "c2")
            let out = RecentContextPolicy.build(RecentContextInput(kind: .renewal, now: noon, timeZone: london, flagOn: true,
                                                                   offRecord: false, privateToLens: true, current: log.entries,
                                                                   currentStartedAt: t0, earlier: .empty(at: noon),
                                                                   earlierAccess: .ok, forgottenShapes: [], owedCallIds: []))
            XCTAssertFalse((out.text ?? "").contains(f.never), out.text ?? "")
            var journal = JournalPrivacyTracker()
            XCTAssertTrue(journal.wearerLine(f.request, at: t0), f.request)
            XCTAssertTrue(journal.wearerLine(f.next, at: t0.addingTimeInterval(5)), "journal: \(f.next)")
        }
    }

    // MARK: s1025 r2 re-check 2 (should-fix): "Keep that private." after a search

    /// The bare requests that point back at what was just said, and whether the line after them is private too.
    private let backward: [(request: String, nextPrivate: Bool)] = [
        ("Keep that private.", false), ("Keep it private, please.", false), ("Aster, keep that secret.", false),
        ("Keep what I just said private.", false), ("Keep the last one private.", false),
        // "this" may mean what was said or what comes next: both (over-marking is the safe side).
        ("Keep this private.", true),
    ]

    /// "Keep that private." said right after a search protected the wrong line: the archive marked that line and carried
    /// the mark to the next wearer line, so the turn it refers to stayed open and its search travelled on the
    /// older-lookups line ("Fri 23 Oct, Halloway Jewellers engagement rings", Private to lens on and off). A bare request
    /// that points back now marks the turn before it (its wearer line, Aster's reply and its searches) and carries
    /// nothing forward ("this" does both). Written through `MemoryAutoLearner.lineAppended`.
    func testKeepThatPrivateAfterASearchMarksTheTurnBeforeIt() {
        for (n, b) in backward.enumerated() {
            let (archive, learner) = rig()
            let id = converse(learner, [.you("Find Halloway Jewellers engagement rings."),
                                        .ask("Halloway Jewellers engagement rings"), .aster("They start at £900."),
                                        .you(b.request), .aster("Okay."),
                                        .you("What's the weather in Harrogate this weekend?"),
                                        .ask("Harrogate weather this weekend"), .aster("Dry and mild.")],
                              endedMinutesAgo: 4300 + Double(n))
            let lines = archive.transcript(id)?.lines ?? []
            XCTAssertEqual(lines.filter { $0.speaker == .you }.map { $0.isPrivate == true }, [true, true, b.nextPrivate],
                           "\(b.request): the turn before it is private")
            XCTAssertEqual(lines.first { $0.aside == "ask" && $0.text.hasPrefix("Halloway") }?.isPrivate, true,
                           "\(b.request): its search")
            for privateToLens in [true, false] {
                let text = item(archive, privateToLens: privateToLens).text ?? ""
                XCTAssertFalse(text.contains("Halloway"), "\(b.request) (Private to lens \(privateToLens)): \(text)")
                XCTAssertEqual(text.contains("Harrogate weather this weekend"), !b.nextPrivate,
                               "\(b.request) (Private to lens \(privateToLens)): the line after it: \(text)")
            }
            for hit in learner.searchConversations(MemoryTranscriptQuery(text: "Halloway Jewellers engagement rings")) {
                XCTAssertTrue(MemoryTranscriptSearch.isPrivate(hit), "\(b.request): recall: \(hit.text)")
            }
        }
        // A request with a fact of its own marks only itself, and a forward request only the line after it: the turn
        // before stays open.
        for (n, request) in ["Keep that private: the gate code is 4471.", "Keep the next thing private."].enumerated() {
            let (archive, learner) = rig()
            let id = converse(learner, [.you("What's the weather in Harrogate this weekend?"),
                                        .ask("Harrogate weather this weekend"), .aster("Dry and mild."), .you(request),
                                        .aster("Okay.")], endedMinutesAgo: 4400 + Double(n))
            XCTAssertEqual(archive.transcript(id)?.lines.filter { $0.speaker == .you }.map { $0.isPrivate == true },
                           [false, true], request)
            XCTAssertTrue((item(archive, privateToLens: true).text ?? "").contains("Harrogate weather this weekend"), request)
        }
    }

    /// RECENT CONVERSATION's own log of this conversation follows the same rule: the turn before "Keep that private." is
    /// private (its wearer line, its search, Aster's reply, also one logged after the request), the line after it is not.
    func testKeepThatPrivateMarksTheTurnBeforeItInThisConversationsLog() {
        let t0 = noon.addingTimeInterval(-300)
        for b in backward {
            var log = RecentTurnLog()
            log.turnBegan(itemId: "i1")
            log.wearer("Find Halloway Jewellers engagement rings.", itemId: "i1", at: t0)
            log.responseCreated(id: "r1")
            log.ask(callId: "c1", tool: "quick_search", arguments: #"{"query":"Halloway Jewellers engagement rings"}"#,
                    responseId: "r1", at: t0.addingTimeInterval(1))
            log.askStarted(callId: "c1")
            log.turnBegan(itemId: "i2")
            log.wearer(b.request, itemId: "i2", at: t0.addingTimeInterval(9))
            log.aster("They start at £900.", responseId: "r1", at: t0.addingTimeInterval(10))
            log.turnBegan(itemId: "i3")
            let next = log.wearer("What's the weather in Harrogate this weekend?", itemId: "i3", at: t0.addingTimeInterval(15))
            XCTAssertEqual(next?.isPrivate, b.nextPrivate, b.request)
            XCTAssertTrue(log.entries.filter { $0.turn == 1 }.allSatisfy(\.isPrivate), "\(b.request): \(log.entries)")
            let out = RecentContextPolicy.build(RecentContextInput(kind: .renewal, now: noon, timeZone: london, flagOn: true,
                                                                   offRecord: false, privateToLens: true, current: log.entries,
                                                                   currentStartedAt: t0, earlier: .empty(at: noon),
                                                                   earlierAccess: .ok, forgottenShapes: [], owedCallIds: []))
            let text = out.text ?? ""
            XCTAssertFalse(text.contains("Halloway") || text.contains("£900"), "\(b.request): \(text)")
            XCTAssertEqual(text.contains("Harrogate"), !b.nextPrivate, "\(b.request): \(text)")
        }
    }

    // MARK: s1025 r3 (re-check 3, should-fix): privacy requests in everyday words

    /// Lens B's wordings (synthetic) and the turn each one means: "back", the turn before it with nothing carried;
    /// "forward", the next line; "either", both; "question", never the turn before (a question about privacy). 7060c36 and
    /// 801d00f matched a fixed phrase list: 3 "secret" forms marked themselves and the next line, 7 marked only themselves
    /// because a filler ("thanks", "actually", "as well") counted as a content word, and 19 backward and 6 forward
    /// wordings marked nothing, while Aster answered "Okay".
    private let everyday: [(request: String, means: String)] = [
        ("Keep it a secret.", "back"), ("Keep that a secret.", "back"), ("That's a secret.", "back"), ("That's private.", "back"),
        ("Keep that search private.", "back"), ("Keep the last search private.", "back"), ("Keep that last one private.", "back"),
        ("Keep that last bit private.", "back"), ("Keep what I just asked private.", "back"), ("Keep all that private.", "back"),
        ("Keep all of that private.", "back"), ("Keep those private.", "back"), ("Keep them private.", "back"),
        ("Keep that between us.", "back"), ("Keep that to yourself.", "back"), ("Make that private.", "back"),
        ("Mark that as private.", "back"), ("Keep that confidential.", "back"), ("Keep the previous one private.", "back"),
        ("Keep that question private.", "back"), ("Keep my last question private.", "back"),
        ("Keep that private, thanks.", "back"), ("Keep that private, thank you.", "back"),
        ("Actually, keep that private.", "back"), ("Oh, keep that private.", "back"), ("Yeah, keep that private.", "back"),
        ("Wait, keep that private.", "back"), ("Keep that private as well.", "back"), ("Can you keep that private?", "back"),
        ("Keep that private for me.", "back"),
        ("Keep this one private.", "either"), ("Keep this a secret.", "either"), ("Keep this between us.", "either"),
        ("Keep my next question private.", "forward"), ("Keep what I'm about to ask private.", "forward"),
        ("Keep the next few things private.", "forward"), ("The next thing is private.", "forward"),
        ("Keep the following private.", "forward"), ("Next one's private.", "forward"),
        ("Keep the next thing private, thanks.", "forward"), ("Keep the next thing private for me.", "forward"),
        ("Do you keep it private?", "question"), ("Should I keep it private?", "question"),
    ]

    /// The rule itself: each wording points the way it means; a question about privacy never marks the turn before; talk
    /// about privacy, a manner and a request with a fact of its own are never a bare request.
    func testPrivacyRequestsInEverydayWordsPointTheWayTheyMean() {
        for e in everyday {
            XCTAssertTrue(MemorySaveIntent.asksPrivate(e.request), "\(e.request): asks for privacy")
            XCTAssertEqual(MemorySaveIntent.asksPrivateForPrevious(e.request), e.means == "back" || e.means == "either",
                           "\(e.request): the turn before")
            if e.means != "question" {
                XCTAssertEqual(MemorySaveIntent.carriesPrivateToNext(e.request), e.means == "forward" || e.means == "either",
                               "\(e.request): the next line")
            }
        }
        for open in ["How do I keep my profile private?", "Is the next one private?", "Keep the next one for me.", "Keep it short.",
                     "Keep that one.", "What's the secret to good bread?", "The beach is private."] {
            XCTAssertFalse(MemorySaveIntent.asksPrivateForPrevious(open), open)
            XCTAssertFalse(MemorySaveIntent.carriesPrivateToNext(open), open)
        }
        for fact in ["Keep that between us: the gate code is 4471.", "Make that private, the locker is 108."] {
            XCTAssertTrue(MemorySaveIntent.asksPrivate(fact), fact)
            XCTAssertFalse(MemorySaveIntent.asksPrivateForPrevious(fact), "\(fact): a fact of its own")
            XCTAssertFalse(MemorySaveIntent.carriesPrivateToNext(fact), "\(fact): a fact of its own")
        }
    }

    /// Through the real learner and archive: an everyday backward request after a search hides that search on the
    /// older-lookups line (Private to lens on and off) and in recall, and never the next line; an everyday forward request
    /// hides the next line's search.
    func testEverydayPrivacyRequestsMarkTheTurnTheyMeanInTheArchive() {
        let back = ["Keep it a secret.", "That's private.", "Keep that between us.", "Keep the last search private.",
                    "Keep that private, thanks.", "Mark that as private.", "Actually, keep that private."]
        for (n, request) in back.enumerated() {
            let (archive, learner) = rig()
            let id = converse(learner, [.you("Find Halloway Jewellers engagement rings."),
                                        .ask("Halloway Jewellers engagement rings"), .aster("They start at £900."),
                                        .you(request), .aster("Okay."),
                                        .you("What's the weather in Harrogate this weekend?"),
                                        .ask("Harrogate weather this weekend"), .aster("Dry and mild.")],
                              endedMinutesAgo: 4300 + Double(n))
            XCTAssertEqual(archive.transcript(id)?.lines.filter { $0.speaker == .you }.map { $0.isPrivate == true },
                           [true, true, false], "\(request): the turn before it, never the next line")
            for privateToLens in [true, false] {
                let text = item(archive, privateToLens: privateToLens).text ?? ""
                XCTAssertFalse(text.contains("Halloway"), "\(request) (Private to lens \(privateToLens)): \(text)")
                XCTAssertTrue(text.contains("Harrogate weather this weekend"), "\(request): the next search travels: \(text)")
            }
            for hit in learner.searchConversations(MemoryTranscriptQuery(text: "Halloway Jewellers engagement rings")) {
                XCTAssertTrue(MemoryTranscriptSearch.isPrivate(hit), "\(request): recall: \(hit.text)")
            }
        }
        let forward = ["Keep my next question private.", "Keep what I'm about to ask private.", "The next thing is private.",
                       "Next one's private."]
        for (n, request) in forward.enumerated() {
            let (archive, learner) = rig()
            let id = converse(learner, [.you(request), .aster("Okay."), .you("How much is a room at the Corvane Hotel in Edinburgh?"),
                                        .ask("Corvane Hotel Edinburgh two nights"), .aster("Rooms from £140.")],
                              endedMinutesAgo: 4400 + Double(n))
            XCTAssertEqual(archive.transcript(id)?.lines.filter { $0.speaker == .you }.map { $0.isPrivate == true },
                           [true, true], request)
            for privateToLens in [true, false] {
                XCTAssertFalse((item(archive, privateToLens: privateToLens).text ?? "").contains("Corvane"), request)
            }
        }
    }

    /// RECENT CONVERSATION's own log follows the same rule for the everyday backward wordings.
    func testEverydayBackwardRequestsMarkTheTurnBeforeInThisConversationsLog() {
        let t0 = noon.addingTimeInterval(-300)
        for request in ["Keep it a secret.", "That's private.", "Keep that between us.", "Keep that private, thanks."] {
            var log = RecentTurnLog()
            log.turnBegan(itemId: "i1")
            log.wearer("Find Halloway Jewellers engagement rings.", itemId: "i1", at: t0)
            log.responseCreated(id: "r1")
            log.ask(callId: "c1", tool: "quick_search", arguments: #"{"query":"Halloway Jewellers engagement rings"}"#,
                    responseId: "r1", at: t0.addingTimeInterval(1))
            log.askStarted(callId: "c1")
            log.turnBegan(itemId: "i2")
            log.wearer(request, itemId: "i2", at: t0.addingTimeInterval(9))
            log.turnBegan(itemId: "i3")
            let next = log.wearer("What's the weather in Harrogate this weekend?", itemId: "i3", at: t0.addingTimeInterval(15))
            XCTAssertEqual(next?.isPrivate, false, "\(request): never the next line")
            XCTAssertTrue(log.entries.filter { $0.turn == 1 }.allSatisfy(\.isPrivate), "\(request): \(log.entries)")
        }
    }

    // MARK: s1025 r3 fix-up (skeptic, should-fix): more everyday wordings, counted requests, this whole conversation

    /// Fresh synthetic wordings 57a7a3a's grammar missed (18 of the skeptic's 49 marked nothing), and what each one means:
    /// "back", the turn before; "forward", the next line; "conversation", every line of the conversation, before the
    /// request and after it.
    private let fresher: [(request: String, means: String)] = [
        ("Keep that result private.", "back"), ("Keep the answer private.", "back"), ("Keep the results private.", "back"),
        ("Keep my search private.", "back"), ("Keep that info to ourselves.", "back"),
        ("Keep the last two searches private.", "back"), ("Keep both of those private.", "back"),
        ("Keep those last two private.", "back"), ("Keep the last couple of searches private.", "back"),
        ("Keep the last few things private.", "back"), ("Keep them both private.", "back"),
        ("That stays between us.", "back"), ("That was private.", "back"), ("That should stay private.", "back"),
        ("It has to stay between us.", "back"), ("I want that kept private.", "back"), ("I'd like that kept private.", "back"),
        ("I want you to keep that private.", "back"), ("Make sure that's private.", "back"),
        ("Please make sure that stays between us.", "back"), ("Keep that quiet.", "back"),
        ("Thanks, keep that quiet.", "back"), ("Keep that under wraps.", "back"),
        ("Don't tell anyone about that.", "back"), ("Don't tell anybody.", "back"), ("Don't share that with anyone.", "back"),
        ("Don't share that.", "back"), ("Don't mention the last search to anyone.", "back"),
        ("Nobody needs to know about that.", "back"), ("No one else needs to know.", "back"),
        ("Keep that hush hush.", "back"), ("Keep that off the record.", "back"), ("Don't save that.", "back"),
        ("Don't remember that.", "back"),
        ("Don't tell anyone what I'm about to ask.", "forward"), ("Keep the next two questions private.", "forward"),
        ("Keep whatever I say next private.", "forward"), ("Keep the rest private.", "forward"),
        ("From now on keep things private.", "forward"),
        ("Keep this conversation private.", "conversation"), ("Keep this whole conversation private.", "conversation"),
        ("Keep our chat private.", "conversation"), ("Keep the conversation private.", "conversation"),
        ("Keep everything private.", "conversation"),
    ]

    /// The rule itself: each fresh wording points the way it means; lines that only talk about privacy, ask about it or
    /// mean something else ("Don't mention it." is "you're welcome", "Make it quiet." is the volume) are never a bare
    /// request.
    func testFresherPrivacyRequestsPointTheWayTheyMean() {
        for f in fresher {
            XCTAssertTrue(MemorySaveIntent.asksPrivate(f.request), "\(f.request): asks for privacy")
            XCTAssertEqual(MemorySaveIntent.asksPrivateForPrevious(f.request), f.means != "forward", "\(f.request): before it")
            XCTAssertEqual(MemorySaveIntent.carriesPrivateToNext(f.request), f.means != "back", "\(f.request): after it")
        }
        for line in ["Don't tell me that.", "Don't mention it.", "Make it quiet.", "Was that private?", "Is that private?",
                     "That's not private.", "I don't share that view.", "Nobody knows why.", "Keep the change.",
                     "The beach is private.", "Should it stay private?", "Don't repeat that.", "I don't remember that.",
                     "Don't save that to my calendar."] {
            XCTAssertFalse(MemorySaveIntent.asksPrivateForPrevious(line), line)
            XCTAssertFalse(MemorySaveIntent.carriesPrivateToNext(line), line)
        }
    }

    /// Through the real learner and archive, on the older-lookups line (Private to lens on and off): a fresh backward
    /// wording hides the search before it, never the next one; a counted one hides that many searches; "Keep this
    /// conversation private." hides every search of that conversation, before and after it, and none of another.
    func testFresherPrivacyRequestsMarkTheTurnsTheyMeanInTheArchive() {
        let cases: [(request: String, hidden: [String], open: [String])] = [
            ("That stays between us.", ["Corvane"], ["Brannock", "Halloway", "Harrogate"]),
            ("Don't tell anyone about that.", ["Corvane"], ["Brannock", "Halloway", "Harrogate"]),
            ("I want that kept private.", ["Corvane"], ["Brannock", "Halloway", "Harrogate"]),
            ("Make sure that's private.", ["Corvane"], ["Brannock", "Halloway", "Harrogate"]),
            ("Keep that quiet.", ["Corvane"], ["Brannock", "Halloway", "Harrogate"]),
            ("Keep the answer private.", ["Corvane"], ["Brannock", "Halloway", "Harrogate"]),
            ("Keep the last two searches private.", ["Halloway", "Corvane"], ["Brannock", "Harrogate"]),
            ("Keep both of those private.", ["Halloway", "Corvane"], ["Brannock", "Harrogate"]),
            ("Keep this conversation private.", ["Brannock", "Halloway", "Corvane", "Harrogate"], []),
        ]
        for (n, c) in cases.enumerated() {
            let (archive, learner) = rig()
            converse(learner, [.you("When does the Brannock Street bakery open?"), .ask("Brannock Street bakery opening hours"),
                               .aster("It opens at nine."), .you("Find Halloway Jewellers engagement rings."),
                               .ask("Halloway Jewellers engagement rings"), .aster("They start at £900."),
                               .you("How much is a room at the Corvane Hotel?"), .ask("Corvane Hotel room price"),
                               .aster("Rooms from £140."), .you(c.request), .aster("Okay."),
                               .you("What's the weather in Harrogate this weekend?"), .ask("Harrogate weather this weekend"),
                               .aster("Dry and mild.")], endedMinutesAgo: 4300 + Double(n))
            converse(learner, [.you("Any trains to York tonight?"), .ask("Trains to York tonight"), .aster("Every half hour.")],
                     endedMinutesAgo: 4200)
            for privateToLens in [true, false] {
                let text = item(archive, privateToLens: privateToLens).text ?? ""
                for word in c.hidden { XCTAssertFalse(text.contains(word), "\(c.request): \(word) (\(privateToLens)): \(text)") }
                for word in c.open { XCTAssertTrue(text.contains(word), "\(c.request): \(word) stays (\(privateToLens)): \(text)") }
                XCTAssertTrue(text.contains("Trains to York tonight"), "\(c.request): another conversation (\(privateToLens))")
            }
        }
    }

    /// A counted request that points on ("Keep the next two questions private.") hides that many searches after it and
    /// never a third; "Keep the rest private." hides every later one (both marked nothing before).
    func testACountedOrRestRequestHidesTheLinesAfterIt() {
        for (n, c) in [(request: "Keep the next two questions private.", hidden: ["Brannock", "Halloway"], open: ["Corvane"]),
                       (request: "Keep the rest private.", hidden: ["Brannock", "Halloway", "Corvane"], open: [])].enumerated() {
            let (archive, learner) = rig()
            converse(learner, [.you(c.request), .aster("Okay."), .you("When does the Brannock Street bakery open?"),
                               .ask("Brannock Street bakery opening hours"), .aster("It opens at nine."),
                               .you("Find Halloway Jewellers engagement rings."), .ask("Halloway Jewellers engagement rings"),
                               .aster("They start at £900."), .you("How much is a room at the Corvane Hotel?"),
                               .ask("Corvane Hotel room price"), .aster("Rooms from £140.")], endedMinutesAgo: 4300 + Double(n))
            for privateToLens in [true, false] {
                let text = item(archive, privateToLens: privateToLens).text ?? ""
                for word in c.hidden { XCTAssertFalse(text.contains(word), "\(c.request): \(word) (\(privateToLens)): \(text)") }
                for word in c.open { XCTAssertTrue(text.contains(word), "\(c.request): \(word) stays (\(privateToLens)): \(text)") }
            }
        }
    }

    /// RECENT CONVERSATION's own log: the turns a counted request means, and every turn of the conversation for "Keep
    /// this conversation private.", the line after it too.
    func testCountedAndWholeConversationRequestsInThisConversationsLog() {
        let t0 = noon.addingTimeInterval(-300)
        func privateTurns(_ request: String) -> [Int] {
            var log = RecentTurnLog()
            let lines = ["When does the Brannock Street bakery open?", "Find Halloway Jewellers engagement rings.",
                         "How much is a room at the Corvane Hotel?", request, "What's the weather in Harrogate this weekend?"]
            for (n, line) in lines.enumerated() {
                log.turnBegan(itemId: "i\(n)")
                log.responseCreated(id: "r\(n)")
                log.wearer(line, itemId: "i\(n)", at: t0.addingTimeInterval(Double(n) * 10))
                log.aster("Okay, done.", responseId: "r\(n)", at: t0.addingTimeInterval(Double(n) * 10 + 2))
            }
            let turns = Set(log.entries.filter(\.isPrivate).map(\.turn))
            XCTAssertTrue(log.entries.filter { turns.contains($0.turn) }.allSatisfy(\.isPrivate), "\(request): \(log.entries)")
            return turns.sorted()
        }
        XCTAssertEqual(privateTurns("That stays between us."), [3, 4])
        XCTAssertEqual(privateTurns("Keep the last two searches private."), [2, 3, 4])
        XCTAssertEqual(privateTurns("Keep both of those private."), [2, 3, 4])
        XCTAssertEqual(privateTurns("Keep the last few things private."), [1, 2, 3, 4])
        XCTAssertEqual(privateTurns("Keep this conversation private."), [1, 2, 3, 4, 5])
        var log = RecentTurnLog()
        let after = ["Keep the next two questions private.", "When does the Brannock Street bakery open?",
                     "Find Halloway Jewellers engagement rings.", "How much is a room at the Corvane Hotel?"]
        for (n, line) in after.enumerated() {
            log.turnBegan(itemId: "f\(n)")
            log.wearer(line, itemId: "f\(n)", at: t0.addingTimeInterval(Double(n) * 20))
        }
        XCTAssertEqual(log.entries.map(\.isPrivate), [true, true, true, false], "the next two lines, never a third")
        var rest = RecentTurnLog()
        for (n, line) in (["Keep the rest private."] + after.dropFirst()).enumerated() {
            rest.turnBegan(itemId: "g\(n)")
            rest.wearer(line, itemId: "g\(n)", at: t0.addingTimeInterval(Double(n) * 90))
        }
        XCTAssertTrue(rest.entries.allSatisfy(\.isPrivate), "every later line, however late: \(rest.entries)")
    }

    /// The off-the-record act's own phrases ("This is off the record.", "Keep this off the record.") are the act
    /// (`MemoryVoiceAct.isOffRecord`), never a privacy request: said to someone else (declined side talk) they leave the
    /// conversation on the record and in clear, as R2CreateGateHostTests pins. 36d6fc4 made "off the record" a privacy word,
    /// so the journal made the turn before such side talk private (the q3-rk-fx gate caught it). Other wordings stay
    /// requests ("Keep that off the record.", "That's off the record.").
    func testTheOffTheRecordActsPhrasesAreNoPrivacyRequest() {
        for act in ["This is off the record.", "Keep this off the record.", "Off the record.", "Let's go off the record.",
                    "Aster, off the record."] {
            XCTAssertTrue(MemoryVoiceAct.isOffRecord(act), act)
            XCTAssertFalse(MemorySaveIntent.asksPrivate(act), act)
            XCTAssertFalse(MemorySaveIntent.asksPrivateForPrevious(act), act)
            XCTAssertFalse(MemorySaveIntent.carriesPrivateToNext(act), act)
        }
        for request in ["Keep that off the record.", "That's off the record."] {
            XCTAssertFalse(MemoryVoiceAct.isOffRecord(request), request)
            XCTAssertTrue(MemorySaveIntent.asksPrivateForPrevious(request), request)
        }
    }

    /// The scope itself (`MemorySaveIntent.privateScope`, added with this fix-up): how many turns of their own a request
    /// means, and whether the rest of the conversation is private too.
    func testPrivacyRequestsSayHowManyTurnsTheyMean() {
        for (request, turns) in [("Keep that private.", 1), ("Keep the last two searches private.", 2),
                                 ("Keep both of those private.", 2), ("Keep those last two private.", 2),
                                 ("Keep the last couple of searches private.", 2), ("Keep the last few things private.", 3),
                                 ("Keep them both private.", 2), ("Keep the previous three questions private.", 3)] {
            XCTAssertEqual(MemorySaveIntent.privateScope(request)?.turns, turns, request)
            XCTAssertEqual(MemorySaveIntent.privateScope(request)?.rest, false, request)
        }
        for request in ["Keep this conversation private.", "Keep our chat private.", "Keep the whole conversation private."] {
            XCTAssertEqual(MemorySaveIntent.privateScope(request),
                           MemorySaveIntent.PrivateScope(direction: .either, turns: MemorySaveIntent.wholeConversation, rest: true),
                           request)
        }
    }

    // MARK: s1025 r3 (re-check 3, should-fix): a voice command or the bare name before the request

    /// What the wearer may say between a search and "Keep that private.": a voice command and its reply, or the bare name
    /// and Aster's "Yes?" (25 Oct: the bare name came before a request twice within 7 s). Voice commands are History lines
    /// like any other wearer line, so the archive marked "Stop." or "Aster." and the search stayed open.
    private let between: [(said: String, reply: String)] = [("Stop.", "Okay."), ("Aster.", "Yes?"), ("Hey Aster?", "Yes?"),
                                                             ("Pause.", "Paused.")]

    /// Through the real learner and archive: the search's turn is marked (its wearer line and its ask), so it never travels
    /// on the older-lookups line (Private to lens on and off) and recall treats it as private.
    func testACommandOrTheBareNameBeforeKeepThatPrivateMarksTheSearchsTurn() {
        for (n, b) in between.enumerated() {
            XCTAssertNotNil(VoiceCommandParser.parse(b.said), "\(b.said) is a voice command")
            let (archive, learner) = rig()
            let id = converse(learner, [.you("Find Halloway Jewellers engagement rings."),
                                        .ask("Halloway Jewellers engagement rings"), .aster("They start at £900."),
                                        .you(b.said), .aster(b.reply), .you("Keep that private."), .aster("Okay.")],
                              endedMinutesAgo: 4300 + Double(n))
            let lines = archive.transcript(id)?.lines ?? []
            XCTAssertEqual(lines.first { $0.speaker == .you }?.isPrivate, true, "\(b.said): the search's wearer line")
            XCTAssertEqual(lines.first { $0.aside == "ask" }?.isPrivate, true, "\(b.said): its search")
            for privateToLens in [true, false] {
                let text = item(archive, privateToLens: privateToLens).text ?? ""
                XCTAssertFalse(text.contains("Halloway"), "\(b.said) (Private to lens \(privateToLens)): \(text)")
            }
            for hit in learner.searchConversations(MemoryTranscriptQuery(text: "Halloway Jewellers engagement rings")) {
                XCTAssertTrue(MemoryTranscriptSearch.isPrivate(hit), "\(b.said): recall: \(hit.text)")
            }
        }
    }

    /// RECENT CONVERSATION's own log: the search's turn is private (its wearer line, its search, Aster's reply logged
    /// later), with the command's turn between them.
    func testACommandOrTheBareNameBeforeKeepThatPrivateMarksTheSearchsTurnInThisConversationsLog() {
        let t0 = noon.addingTimeInterval(-300)
        for b in between {
            var log = RecentTurnLog()
            log.turnBegan(itemId: "i1")
            log.wearer("Find Halloway Jewellers engagement rings.", itemId: "i1", at: t0)
            log.responseCreated(id: "r1")
            log.ask(callId: "c1", tool: "quick_search", arguments: #"{"query":"Halloway Jewellers engagement rings"}"#,
                    responseId: "r1", at: t0.addingTimeInterval(1))
            log.askStarted(callId: "c1")
            log.turnBegan(itemId: "i2")
            log.wearer(b.said, itemId: "i2", at: t0.addingTimeInterval(6))
            log.responseCreated(id: "r2")
            log.aster(b.reply, responseId: "r2", at: t0.addingTimeInterval(7))
            log.turnBegan(itemId: "i3")
            log.wearer("Keep that private.", itemId: "i3", at: t0.addingTimeInterval(9))
            log.aster("They start at £900.", responseId: "r1", at: t0.addingTimeInterval(10))
            XCTAssertTrue(log.entries.filter { $0.turn == 1 }.allSatisfy(\.isPrivate), "\(b.said): \(log.entries)")
            let out = RecentContextPolicy.build(RecentContextInput(kind: .renewal, now: noon, timeZone: london, flagOn: true,
                                                                   offRecord: false, privateToLens: true, current: log.entries,
                                                                   currentStartedAt: t0, earlier: .empty(at: noon),
                                                                   earlierAccess: .ok, forgottenShapes: [], owedCallIds: []))
            let text = out.text ?? ""
            XCTAssertFalse(text.contains("Halloway") || text.contains("£900"), "\(b.said): \(text)")
        }
    }

    // MARK: s1025 r3 fix-up (skeptic, must-fix): a camera look or a follow-up before the request

    /// Camera looks (synthetic wordings): `VoiceCommandParser.parse` knows them (`.look`), and so 9de728d skipped them.
    private let looks = ["What's this?", "What am I looking at?", "Is this mole normal? What am I looking at?",
                         "Look at this.", "Tell me what you see."]
    private let lookDescription = "That's a letter from Pellow Bank about a 350 pound overdraft."
    /// Follow-ups that read, show or repeat what the turn before them said (`.readIt`, `.showAgain`, `.repeatStep`).
    private let followUps = ["Tell me more.", "Read it to me.", "What was that?", "Say that again."]

    /// 9de728d skipped every line the voice command parser knows when it looked for the turn a request means, the camera
    /// look too. A look that opened its conversation was never marked: its words and Aster's description went to the
    /// extractor and stayed in clear in the 24 h block (Private to lens on) and in recall. A look is a turn of its own.
    func testKeepThatPrivateAfterACameraLookMarksTheLook() {
        for (n, look) in looks.enumerated() {
            let (archive, learner) = rig()
            let id = converse(learner, [.you(look), .look("Camera look at a letter"), .aster(lookDescription),
                                        .you("Keep that private."), .aster("Okay.")], endedMinutesAgo: 100 + Double(n))
            let lines = archive.transcript(id)?.lines ?? []
            XCTAssertEqual(lines.prefix(3).map { $0.isPrivate == true }, [true, true, true],
                           "\(look): the look, its ask and Aster's description")
            let text = item(archive, privateToLens: true).text ?? ""
            XCTAssertFalse(text.contains("Pellow"), "\(look): the 24 h block: \(text)")
            if let t = archive.transcript(id), let batch = MemoryExtraction.batch(t, notes: [], timeZone: london) {
                XCTAssertFalse(batch.request.lines.contains { $0.text.contains("Pellow") || $0.text == look },
                               "\(look): never sent to the extractor")
            }
            for hit in learner.searchConversations(MemoryTranscriptQuery(text: "Pellow Bank overdraft letter")) {
                XCTAssertTrue(MemoryTranscriptSearch.isPrivate(hit), "\(look): recall: \(hit.text)")
            }
        }
    }

    /// A look after a search is the turn meant: the search before it stays open (756a432 marked both). A follow-up after a
    /// search ("Tell me more.") reads or shows what the search's turn said: that turn is meant, and the follow-up and its
    /// reply are marked with it.
    func testALookAfterASearchIsTheTurnMeantAndAFollowUpGoesWithTheSearch() {
        let (archive, learner) = rig()
        let id = converse(learner, [.you("When does the Brannock Street bakery open?"), .ask("Brannock Street bakery opening hours"),
                                    .aster("It opens at nine."), .you("What's this?"), .look("Camera look at a letter"),
                                    .aster(lookDescription), .you("Keep that private.")], endedMinutesAgo: 4300)
        let lines = archive.transcript(id)?.lines ?? []
        XCTAssertEqual(lines.first { $0.text == "What's this?" }?.isPrivate, true, "the look")
        XCTAssertEqual(lines.first { $0.text == lookDescription }?.isPrivate, true, "Aster's description")
        XCTAssertNotEqual(lines.first { $0.text.hasPrefix("When does") }?.isPrivate, true, "the search before the look")
        for privateToLens in [true, false] {
            let text = item(archive, privateToLens: privateToLens).text ?? ""
            XCTAssertTrue(text.contains("Brannock Street bakery opening hours"), "the open search travels (\(privateToLens)): \(text)")
        }
        for (n, followUp) in followUps.enumerated() {
            let (archive, learner) = rig()
            let id = converse(learner, [.you("Find Halloway Jewellers engagement rings."), .ask("Halloway Jewellers engagement rings"),
                                        .aster("They start at £900."), .you(followUp),
                                        .aster("Halloway's platinum range starts at £1,400."), .you("Keep that private.")],
                              endedMinutesAgo: 100 + Double(n))
            let lines = archive.transcript(id)?.lines ?? []
            XCTAssertTrue(lines.allSatisfy { $0.isPrivate == true }, "\(followUp): \(lines.map { $0.isPrivate == true })")
            let text = item(archive, privateToLens: true).text ?? ""
            XCTAssertFalse(text.contains("Halloway") || text.contains("1,400"), "\(followUp): the 24 h block: \(text)")
        }
    }

    /// RECENT CONVERSATION's own log of this conversation: the look's turn is private, first or after a search (the search
    /// stays open); after a search and a follow-up, both turns are (756a432 left the look and the follow-up's reply in
    /// clear and marked the search instead, or nothing).
    func testALookOrAFollowUpBeforeKeepThatPrivateInThisConversationsLog() {
        let t0 = noon.addingTimeInterval(-300)
        func log(_ turns: [(you: String, aster: String)]) -> RecentTurnLog {
            var log = RecentTurnLog()
            for (n, turn) in turns.enumerated() {
                log.turnBegan(itemId: "i\(n)")
                log.responseCreated(id: "r\(n)")
                log.wearer(turn.you, itemId: "i\(n)", at: t0.addingTimeInterval(Double(n) * 10))
                log.aster(turn.aster, responseId: "r\(n)", at: t0.addingTimeInterval(Double(n) * 10 + 2))
            }
            log.turnBegan(itemId: "ik")
            log.wearer("Keep that private.", itemId: "ik", at: t0.addingTimeInterval(Double(turns.count) * 10))
            return log
        }
        func text(_ log: RecentTurnLog) -> String {
            RecentContextPolicy.build(RecentContextInput(kind: .renewal, now: noon, timeZone: london, flagOn: true,
                                                         offRecord: false, privateToLens: true, current: log.entries,
                                                         currentStartedAt: t0, earlier: .empty(at: noon), earlierAccess: .ok,
                                                         forgottenShapes: [], owedCallIds: [])).text ?? ""
        }
        let search = (you: "When does the Brannock Street bakery open?", aster: "It opens at nine on Saturdays.")
        for look in looks {
            let first = log([(look, lookDescription)])
            XCTAssertTrue(first.entries.filter { $0.turn == 1 }.allSatisfy(\.isPrivate), "\(look) first: \(first.entries)")
            XCTAssertFalse(text(first).contains("Pellow"), "\(look) first")
            let after = log([search, (look, lookDescription)])
            XCTAssertTrue(after.entries.filter { $0.turn == 2 }.allSatisfy(\.isPrivate), "\(look) after a search: \(after.entries)")
            XCTAssertFalse(text(after).contains("Pellow"), "\(look) after a search")
            XCTAssertTrue(text(after).contains("Brannock"), "\(look): the search before it stays open")
        }
        for followUp in followUps {
            let after = log([("Find Halloway Jewellers engagement rings.", "They start at £900."),
                             (followUp, "Halloway's platinum range starts at £1,400.")])
            XCTAssertTrue(after.entries.filter { $0.turn < 3 }.allSatisfy(\.isPrivate), "\(followUp): \(after.entries)")
            XCTAssertFalse(text(after).contains("Halloway") || text(after).contains("1,400"), "\(followUp): \(text(after))")
            let first = log([(followUp, "Halloway's platinum range starts at £1,400.")])
            XCTAssertTrue(first.entries.filter { $0.turn == 1 }.allSatisfy(\.isPrivate), "\(followUp) first: \(first.entries)")
        }
    }

    /// A short thanks or yes between a search and the request has no words of its own either: the search's turn is meant
    /// (it marked only the thanks, so the search travelled on the older-lookups line), in the archive and the log.
    func testAThanksOrYesBeforeKeepThatPrivateGoesWithTheSearch() {
        for (n, thanks) in ["Thanks.", "Okay, great.", "Thank you very much.", "Yes."].enumerated() {
            let (archive, learner) = rig()
            let id = converse(learner, [.you("Find Halloway Jewellers engagement rings."), .ask("Halloway Jewellers engagement rings"),
                                        .aster("They start at £900."), .you(thanks), .aster("You're welcome."),
                                        .you("Keep that private.")], endedMinutesAgo: 4300 + Double(n))
            XCTAssertEqual(archive.transcript(id)?.lines.first?.isPrivate, true, "\(thanks): the search's wearer line")
            for privateToLens in [true, false] {
                let text = item(archive, privateToLens: privateToLens).text ?? ""
                XCTAssertFalse(text.contains("Halloway"), "\(thanks) (Private to lens \(privateToLens)): \(text)")
            }
            var log = RecentTurnLog()
            let t0 = noon.addingTimeInterval(-300)
            for (k, line) in ["Find Halloway Jewellers engagement rings.", thanks, "Keep that private."].enumerated() {
                log.turnBegan(itemId: "i\(k)")
                log.wearer(line, itemId: "i\(k)", at: t0.addingTimeInterval(Double(k) * 5))
            }
            XCTAssertEqual(log.entries.first?.isPrivate, true, "\(thanks): the search's turn in the log")
        }
    }

    /// The rule itself (`MemorySaveIntent.opensOwnTurn`, added with this fix-up): a camera look and a recording open a turn
    /// of their own; commands with no words of their own, follow-ups and a short thanks never do; anything else does.
    func testWhichWearerLinesOpenATurnOfTheirOwn() {
        for line in looks + ["Record this meeting.", "Find Halloway Jewellers engagement rings.", "Keep that private.",
                             "Thanks for the bakery times, what about Sunday?"] {
            XCTAssertTrue(MemorySaveIntent.opensOwnTurn(line), line)
        }
        for line in followUps + ["Stop.", "Aster.", "Hey Aster?", "Pause.", "Undo that.", "Lens off.", "Go quiet.", "Next step.",
                                 "Zoom in.", "That's all.", "Stop recording.", "What's next?", "Thanks.", "Okay, great."] {
            XCTAssertFalse(MemorySaveIntent.opensOwnTurn(line), line)
        }
    }

    // MARK: Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 4): "can we …", "let's …"

    /// Fresh synthetic wordings that open with "can / could / shall we" or "let's / lets / let us" (of the check's 50
    /// fresh wordings, "Can we keep that private?" marked itself and the wearer's NEXT line, so the turn he meant stayed
    /// open everywhere and an unrelated next line was hidden, and "Let's keep that private." marked only itself). The Mac
    /// port has the same table (test_pull_conversations, WE_AND_LETS).
    private let weAndLets: [(request: String, means: String)] = [
        ("Can we keep that private?", "back"), ("Could we keep that between us?", "back"),
        ("Shall we keep that private?", "back"), ("Let's keep that private.", "back"), ("Lets keep that quiet.", "back"),
        ("Let us keep that between ourselves.", "back"), ("Okay, let's keep that private.", "back"),
        ("Can we keep the last two searches private?", "back"),
        ("Can we keep the next question private?", "forward"), ("Let's keep the rest private.", "forward"),
        ("Let's keep this conversation private.", "conversation"),
    ]

    /// The rule itself: "can / could / shall we" and "let's / lets / let us" lead a request as "can you" does; lines that
    /// only open the same way are never a request.
    func testRequestsThatOpenWithWeOrLetsPointTheWayTheyMean() {
        for f in weAndLets {
            XCTAssertTrue(MemorySaveIntent.asksPrivate(f.request), "\(f.request): asks for privacy")
            XCTAssertEqual(MemorySaveIntent.asksPrivateForPrevious(f.request), f.means != "forward", "\(f.request): before it")
            XCTAssertEqual(MemorySaveIntent.carriesPrivateToNext(f.request), f.means != "back", "\(f.request): after it")
        }
        XCTAssertEqual(MemorySaveIntent.privateScope("Can we keep the last two searches private?"),
                       MemorySaveIntent.PrivateScope(direction: .back, turns: 2))
        for line in ["Can we go to the private beach?", "Let's keep it simple.", "Shall we keep going?", "Let's make it quiet.",
                     "Can we keep the change?", "Could we book a private room?"] {
            XCTAssertFalse(MemorySaveIntent.asksPrivateForPrevious(line), line)
            XCTAssertFalse(MemorySaveIntent.carriesPrivateToNext(line), line)
        }
    }

    /// Through the real learner and archive, and RECENT CONVERSATION's own log: "Can we keep that private?" and "Let's
    /// keep that private." hide the search before them (Private to lens on and off) and recall treats it as private; the
    /// next line stays open and its search still travels.
    func testRequestsThatOpenWithWeOrLetsMarkTheTurnBeforeThem() {
        for (n, request) in ["Can we keep that private?", "Let's keep that private."].enumerated() {
            let (archive, learner) = rig()
            let id = converse(learner, [.you("Find Halloway Jewellers engagement rings."),
                                        .ask("Halloway Jewellers engagement rings"), .aster("They start at £900."),
                                        .you(request), .aster("Okay."),
                                        .you("What's the weather in Harrogate this weekend?"),
                                        .ask("Harrogate weather this weekend"), .aster("Dry and mild.")],
                              endedMinutesAgo: 4500 + Double(n))
            XCTAssertEqual(archive.transcript(id)?.lines.filter { $0.speaker == .you }.map { $0.isPrivate == true },
                           [true, true, false], "\(request): the turn before it, never the next line")
            for privateToLens in [true, false] {
                let text = item(archive, privateToLens: privateToLens).text ?? ""
                XCTAssertFalse(text.contains("Halloway"), "\(request) (Private to lens \(privateToLens)): \(text)")
                XCTAssertTrue(text.contains("Harrogate weather this weekend"), "\(request): the next search travels: \(text)")
            }
            for hit in learner.searchConversations(MemoryTranscriptQuery(text: "Halloway Jewellers engagement rings")) {
                XCTAssertTrue(MemoryTranscriptSearch.isPrivate(hit), "\(request): recall: \(hit.text)")
            }
            var log = RecentTurnLog()
            let t0 = noon.addingTimeInterval(-300)
            for (k, line) in ["Find Halloway Jewellers engagement rings.", request,
                              "What's the weather in Harrogate this weekend?"].enumerated() {
                log.turnBegan(itemId: "w\(k)")
                log.wearer(line, itemId: "w\(k)", at: t0.addingTimeInterval(Double(k) * 5))
            }
            XCTAssertEqual(log.entries.map(\.isPrivate), [true, true, false], "\(request): this conversation's log")
        }
    }

    // MARK: Quality 25 Oct r3 landing fix-up (the privacy check's should-fix 1): a private ask answered in a clear turn

    /// RECENT CONVERSATION's own log: the response the phone creates to deliver a private ask's result is created in the
    /// turn that is current then, often a later clear one, and its lines went in clear under it (the check's probe R1).
    /// Its Aster lines, the asks it makes and their results are private now (`responseCreated(id:delivers:)`; a promoted
    /// look's id is its quick check's); a delivery of a clear ask, and the clear turn's own lines, stay clear; and a later
    /// "Keep that private." still marks the turn it means, with the delivery created in it.
    func testADeliveryOfAPrivateAsksResultIsPrivateInThisConversationsLog() {
        let t0 = noon.addingTimeInterval(-300)
        var log = RecentTurnLog()
        log.turnBegan(itemId: "i1")
        log.responseCreated(id: "r1")
        log.wearer("Privately, find Halloway Jewellers engagement rings.", itemId: "i1", at: t0)
        log.ask(callId: "c1", tool: "quick_search", arguments: #"{"query":"Halloway Jewellers engagement rings"}"#,
                responseId: "r1", at: t0.addingTimeInterval(1))
        log.askStarted(callId: "c1")
        log.turnBegan(itemId: "i2")
        log.responseCreated(id: "r2")
        log.wearer("When does the Brannock Street bakery open?", itemId: "i2", at: t0.addingTimeInterval(8))
        log.ask(callId: "c2", tool: "quick_search", arguments: #"{"query":"Brannock Street bakery opening hours"}"#,
                responseId: "r2", at: t0.addingTimeInterval(9))
        log.askStarted(callId: "c2")
        log.aster("Checking the bakery.", responseId: "r2", at: t0.addingTimeInterval(10))
        // The private ask's answer (its quick check was promoted), with a search it chains; then the clear ask's answer.
        log.responseCreated(id: "r_d1", delivers: ["promoted_c1"])
        log.aster("Halloway's engagement rings start at nine hundred pounds.", responseId: "r_d1", at: t0.addingTimeInterval(12))
        log.ask(callId: "c3", tool: "quick_search", arguments: #"{"query":"Halloway Jewellers ring sizes"}"#,
                responseId: "r_d1", at: t0.addingTimeInterval(13))
        log.askStarted(callId: "c3")
        log.result(taskId: "c3", askCallId: "c3", text: "Sizes H to Z", outcome: .found, at: t0.addingTimeInterval(14))
        log.responseCreated(id: "r_d2", delivers: ["c2"])
        log.aster("The bakery opens at half seven.", responseId: "r_d2", at: t0.addingTimeInterval(15))
        let marked = Dictionary(uniqueKeysWithValues: log.entries.map { ($0.text, $0.isPrivate) })
        for line in ["Halloway's engagement rings start at nine hundred pounds.", "Halloway Jewellers ring sizes", "Sizes H to Z"] {
            XCTAssertEqual(marked[line], true, line)
        }
        for line in ["When does the Brannock Street bakery open?", "Checking the bakery.", "The bakery opens at half seven."] {
            XCTAssertEqual(marked[line], false, line)
        }
        let item = RecentContextPolicy.build(RecentContextInput(kind: .renewal, now: noon, timeZone: london, flagOn: true,
                                                                offRecord: false, privateToLens: true, current: log.entries,
                                                                currentStartedAt: t0, earlier: .empty(at: noon),
                                                                earlierAccess: .ok, forgottenShapes: [], owedCallIds: []))
        let text = item.text ?? ""
        for words in ["Halloway", "nine hundred", "Sizes H"] { XCTAssertFalse(text.contains(words), "\(words): \(text)") }
        XCTAssertTrue(text.contains("The bakery opens at half seven."), text)
        // "Keep that private." now means the bakery turn (the latest of its own), with every line created in it since.
        log.turnBegan(itemId: "i3")
        log.wearer("Keep that private.", itemId: "i3", at: t0.addingTimeInterval(20))
        XCTAssertTrue(log.entries.filter { $0.turn >= 2 }.allSatisfy(\.isPrivate), "\(log.entries)")
    }
}

/// s1025 r3 (re-check 3, should-fix): "Keep that private." said first in a new conversation, right after another one
/// ended, marked nothing: the archive's mark works per conversation and RecentTurnLog is cleared when a conversation
/// begins. So the search the wearer meant stayed open in the 24 h block with Private to lens on, in recall and for the
/// extractor, and later went on the older-lookups line for 7 days, while Aster answered "Okay". On 25 Oct two of the
/// three conversation starts came 11 s and 21 s after the previous conversation's last event (app restarts). A
/// backward request with nothing in its own conversation to point back at now marks the latest turn of the
/// conversation whose last line was at most `MemorySaveIntent.reachBackSeconds` before it, and the automatic notes
/// learned from that turn go (its extractor batch usually ran at that conversation's end). Written through the real
/// learner into an encrypted archive and a ready vault. Synthetic lines.
@MainActor
final class Quality25OctPrivateReachBackTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 12:00 in London (GMT).
    private let noon = Date(timeIntervalSince1970: 1_793_016_000)
    private var dir: URL!
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("q25-reach-\(UUID().uuidString)")
        suite = "q25-reach-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
        defaults.removePersistentDomain(forName: suite)
    }

    /// The real learner over an encrypted archive and a ready, migrated vault.
    private func make() async throws -> MemoryAutoLearner {
        let keys = FakeMemoryKeys()
        let vault = MemoryVault()
        let noon = self.noon
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = london
        vault.configure(MemoryVault.Dependencies(keys: keys, store: FakeMemoryStore(), backup: FakeMemoryServer(),
                                                 workspaceBinding: "ws", defaults: defaults, calendar: calendar,
                                                 now: { noon }))
        await vault.unlock()
        try await vault.runMigration(MemoryMigrationPlan(), backup: .phoneOnly)
        let archive = MemoryTranscriptArchive(directory: dir.appendingPathComponent(UUID().uuidString), flushDelay: 60)
        archive.configure(keys: keys)
        archive.unlock()
        let learner = MemoryAutoLearner(archive: archive, vault: vault)
        learner.calendar = calendar
        learner.now = { noon }
        XCTAssertTrue(learner.isActive)
        return learner
    }

    private func you(_ learner: MemoryAutoLearner, _ id: UUID, _ text: String, at: Date) {
        learner.lineAppended(conversation: id, startedAt: at, line: MemoryTranscriptLine(id: UUID(), speaker: .you, text: text, at: at),
                             addressed: true)
    }

    private func aster(_ learner: MemoryAutoLearner, _ id: UUID, _ text: String, at: Date) {
        learner.lineAppended(conversation: id, startedAt: at, line: MemoryTranscriptLine(id: UUID(), speaker: .aster, text: text, at: at),
                             addressed: nil)
    }

    /// A conversation that searched for Halloway rings, its last line `endedAgo` seconds before noon.
    @discardableResult
    private func searched(_ learner: MemoryAutoLearner, endedAgo: Double) -> UUID {
        let id = UUID()
        let last = noon.addingTimeInterval(-endedAgo)
        you(learner, id, "Find Halloway Jewellers engagement rings.", at: last.addingTimeInterval(-10))
        let ask = MemoryTranscriptLine(id: UUID(), speaker: .aster, text: "Halloway Jewellers engagement rings",
                                       at: last.addingTimeInterval(-9), aside: "ask", tool: "quick_search")
        XCTAssertTrue(learner.asideAppended(conversation: id, startedAt: last.addingTimeInterval(-10), line: ask, after: nil))
        aster(learner, id, "They start at £900.", at: last)
        learner.archive.end(id, at: last.addingTimeInterval(5))
        return id
    }

    /// The cold-start item at `now` (Private to lens on): the 24 h block, or the older-lookups line two days on.
    private func item(_ learner: MemoryAutoLearner, now: Date, privateToLens: Bool = true) -> String {
        let a = learner.archive
        let part = RecentContextPolicy.earlierPart(a.transcripts, now: now, timeZone: london, excluding: nil,
                                                   privateToLens: privateToLens, forgottenShapes: a.forgottenShapes)
        return RecentContextPolicy.build(RecentContextInput(kind: .cold, now: now, timeZone: london, flagOn: true,
                                                            offRecord: false, privateToLens: privateToLens, current: [],
                                                            currentStartedAt: nil, earlier: part, earlierAccess: .ok,
                                                            forgottenShapes: a.forgottenShapes, owedCallIds: [])).text ?? ""
    }

    func testKeepThatPrivateFirstInANewConversationMarksTheOneThatJustEnded() async throws {
        for first in [nil, "Aster."] as [String?] {
            let learner = try await make()
            let earlier = searched(learner, endedAgo: 40)
            let id = UUID()
            if let first { you(learner, id, first, at: noon.addingTimeInterval(-22)) }
            you(learner, id, "Keep that private.", at: noon.addingTimeInterval(-20))
            let lines = learner.archive.transcript(earlier)?.lines ?? []
            XCTAssertEqual(lines.first { $0.speaker == .you }?.isPrivate, true, "the search's wearer line (\(first ?? "first"))")
            XCTAssertEqual(lines.first { $0.aside == "ask" }?.isPrivate, true, "its search (\(first ?? "first"))")
            XCTAssertFalse(item(learner, now: noon).contains("Halloway"), "the 24 h block (\(first ?? "first"))")
            for privateToLens in [true, false] {
                XCTAssertFalse(item(learner, now: noon.addingTimeInterval(2 * 86_400), privateToLens: privateToLens)
                    .contains("Halloway"), "the older-lookups line, Private to lens \(privateToLens)")
            }
            for hit in learner.searchConversations(MemoryTranscriptQuery(text: "Halloway Jewellers engagement rings")) {
                XCTAssertTrue(MemoryTranscriptSearch.isPrivate(hit), "recall: \(hit.text)")
            }
        }
    }

    /// Never past `reachBackSeconds`, never when this conversation has its own turn to point back at, never a forward
    /// request.
    func testTheReachBackIsShortAndOnlyForANewConversationWithNothingToPointAt() async throws {
        let cases: [(endedAgo: Double, lines: [String])] = [
            (200, ["Keep that private."]),
            (40, ["What's the weather in Harrogate this weekend?", "Keep that private."]),
            (40, ["Keep the next thing private."]),
        ]
        for c in cases {
            let learner = try await make()
            let earlier = searched(learner, endedAgo: c.endedAgo)
            let id = UUID()
            for (n, line) in c.lines.enumerated() {
                you(learner, id, line, at: noon.addingTimeInterval(-30 + Double(n) * 5))
            }
            XCTAssertNotEqual(learner.archive.transcript(earlier)?.lines.first { $0.speaker == .you }?.isPrivate, true,
                              "\(c): the earlier conversation stays open")
        }
    }

    /// The window, and the hook the controller rebuilds its live item on (the controller's side: HistoryContextHostTests):
    /// once for a reach-back, never for a request that marks its own conversation.
    func testTheReachBackWindowAndItsHook() async throws {
        XCTAssertEqual(MemorySaveIntent.reachBackSeconds, 120)
        let learner = try await make()
        var reached = 0
        learner.onEarlierTurnPrivate.append { reached += 1 }
        searched(learner, endedAgo: 40)
        let id = UUID()
        you(learner, id, "Keep that private.", at: noon.addingTimeInterval(-20))
        XCTAssertEqual(reached, 1)
        you(learner, id, "What's the weather in Harrogate this weekend?", at: noon.addingTimeInterval(-15))
        you(learner, id, "Keep that private.", at: noon.addingTimeInterval(-10))
        XCTAssertEqual(reached, 1, "a request that marks its own conversation")
    }

    /// The automatic notes learned from the turn it marks go at once (a private turn is never extracted); a note
    /// learned from another turn of that conversation stays.
    func testReachingBackDeletesTheNotesLearnedFromThatTurn() async throws {
        let learner = try await make()
        let earlier = UUID()
        let start = noon.addingTimeInterval(-90)
        you(learner, earlier, "I prefer aisle seats on trains.", at: start)
        aster(learner, earlier, "Noted.", at: start.addingTimeInterval(2))
        you(learner, earlier, "My gym locker is number 214.", at: start.addingTimeInterval(30))
        aster(learner, earlier, "Got it.", at: start.addingTimeInterval(32))
        learner.archive.end(earlier, at: start.addingTimeInterval(40))
        for text in ["I prefer aisle seats on trains", "My gym locker is number 214"] {
            var request = MemorySaveRequest(text: text, source: .autoLearned, surface: .phone)
            request.sourceConversation = earlier
            guard case .saved = await learner.vault.save(request) else { return XCTFail("saved: \(text)") }
        }
        XCTAssertEqual(learner.vault.records.count, 2)
        you(learner, UUID(), "Keep that private.", at: noon.addingTimeInterval(-30))
        for _ in 0..<20 where learner.vault.records.count == 2 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(learner.vault.records.map(\.text), ["I prefer aisle seats on trains"], "the locker note went")
    }

    // MARK: s1025 r3 fix-up (skeptic, must-fix): a camera look or a follow-up before the request

    private let lookDescription = "That's a letter from Pellow Bank about a 350 pound overdraft."

    /// An automatic note learned from `conversation`.
    private func learned(_ learner: MemoryAutoLearner, _ text: String, from conversation: UUID) async {
        var request = MemorySaveRequest(text: text, source: .autoLearned, surface: .phone)
        request.sourceConversation = conversation
        guard case .saved = await learner.vault.save(request) else { return XCTFail("saved: \(text)") }
    }

    /// Waits (bounded) while the vault still holds `count` notes: a deletion runs in its own task.
    private func settle(_ learner: MemoryAutoLearner, from count: Int) async throws {
        for _ in 0..<50 where learner.vault.records.count == count { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// A camera look that opens a conversation right after another one is a turn of its own: "Keep that private." marks
    /// the look and never reaches back. 756a432 skipped the look as a voice command: it marked the earlier conversation's
    /// last turn, deleted the note learned from it, and left the look open.
    func testALookFirstRightAfterAnotherConversationIsTheTurnMeant() async throws {
        let learner = try await make()
        let earlier = UUID()
        let start = noon.addingTimeInterval(-90)
        you(learner, earlier, "My gym locker is number 214.", at: start)
        aster(learner, earlier, "Got it.", at: start.addingTimeInterval(2))
        learner.archive.end(earlier, at: start.addingTimeInterval(5))
        await learned(learner, "My gym locker is number 214", from: earlier)
        let id = UUID()
        you(learner, id, "What's this?", at: noon.addingTimeInterval(-40))
        aster(learner, id, lookDescription, at: noon.addingTimeInterval(-38))
        you(learner, id, "Keep that private.", at: noon.addingTimeInterval(-30))
        try await settle(learner, from: 1)
        XCTAssertEqual(learner.vault.records.map(\.text), ["My gym locker is number 214"], "the earlier conversation's note stays")
        XCTAssertNotEqual(learner.archive.transcript(earlier)?.lines.first?.isPrivate, true, "never reaches back")
        XCTAssertEqual(learner.archive.transcript(id)?.lines.prefix(2).map { $0.isPrivate == true }, [true, true],
                       "the look and its description")
        XCTAssertFalse(item(learner, now: noon).contains("Pellow"), "the 24 h block")
    }

    /// A fact, then a look, then the request, in one conversation: only the look is meant, and the fact's note stays
    /// (756a432 marked both turns and deleted it).
    func testAFactThenALookThenKeepThatPrivateMarksOnlyTheLook() async throws {
        let learner = try await make()
        let id = UUID()
        you(learner, id, "My gym locker is number 214.", at: noon.addingTimeInterval(-60))
        aster(learner, id, "Got it.", at: noon.addingTimeInterval(-58))
        await learned(learner, "My gym locker is number 214", from: id)
        you(learner, id, "What's this?", at: noon.addingTimeInterval(-40))
        aster(learner, id, lookDescription, at: noon.addingTimeInterval(-38))
        you(learner, id, "Keep that private.", at: noon.addingTimeInterval(-30))
        try await settle(learner, from: 1)
        XCTAssertEqual(learner.vault.records.map(\.text), ["My gym locker is number 214"], "the fact's note stays")
        let lines = learner.archive.transcript(id)?.lines ?? []
        XCTAssertNotEqual(lines.first?.isPrivate, true, "the fact's turn stays open")
        XCTAssertEqual(lines.first { $0.text == "What's this?" }?.isPrivate, true, "the look")
        XCTAssertEqual(lines.first { $0.text == lookDescription }?.isPrivate, true, "its description")
    }

    /// s1025 r3 fix-up (skeptic, should-fix): b3ae6ee tells the wearer that notes they saved are never deleted, but no
    /// test checked it (deleting them left every test green). A note the wearer saved stays though the marked turn's words
    /// ground it, and so does an automatic note learned in another conversation; reaching back, and inside the
    /// conversation. Only the automatic note learned from that turn goes.
    func testANoteTheWearerSavedOrOneLearnedElsewhereStays() async throws {
        for reachBack in [true, false] {
            let learner = try await make()
            let id = UUID()
            let start = noon.addingTimeInterval(-90)
            you(learner, id, "My gym locker is number 214, the spare bike key is in the blue tin and my dentist is on Kirkgate.",
                at: start)
            aster(learner, id, "Got it.", at: start.addingTimeInterval(2))
            if reachBack { learner.archive.end(id, at: start.addingTimeInterval(5)) }
            await learned(learner, "My gym locker is number 214", from: id)
            var saved = MemorySaveRequest(text: "The spare bike key is in the blue tin", source: .voiceAsked, surface: .voiceReadback)
            saved.sourceConversation = id
            guard case .saved = await learner.vault.save(saved) else { return XCTFail("saved by the wearer") }
            await learned(learner, "My dentist is on Kirkgate", from: UUID())
            XCTAssertEqual(learner.vault.records.count, 3)
            you(learner, reachBack ? UUID() : id, "Keep that private.", at: start.addingTimeInterval(30))
            try await settle(learner, from: 3)
            XCTAssertEqual(Set(learner.vault.records.map(\.text)),
                           ["The spare bike key is in the blue tin", "My dentist is on Kirkgate"],
                           "reach back \(reachBack): only the automatic note learned from that turn goes")
        }
    }

    /// A follow-up after a fact ("Say that again.") goes with the fact's turn: that turn is meant, so the note learned from
    /// it goes (the follow-up's own words ground nothing).
    func testAFollowUpAfterAFactMeansTheFactsTurnAndItsNoteGoes() async throws {
        let learner = try await make()
        let id = UUID()
        you(learner, id, "My gym locker is number 214.", at: noon.addingTimeInterval(-60))
        aster(learner, id, "Got it.", at: noon.addingTimeInterval(-58))
        await learned(learner, "My gym locker is number 214", from: id)
        you(learner, id, "Say that again.", at: noon.addingTimeInterval(-40))
        aster(learner, id, "Your gym locker is number 214.", at: noon.addingTimeInterval(-38))
        you(learner, id, "Keep that private.", at: noon.addingTimeInterval(-30))
        try await settle(learner, from: 1)
        XCTAssertEqual(learner.vault.records.map(\.text), [], "the fact's note went")
        XCTAssertEqual(learner.archive.transcript(id)?.lines.prefix(4).map { $0.isPrivate == true }, [true, true, true, true])
    }

    /// A follow-up that opens a conversation ("Tell me more." right after another one ended) continues the turn before it:
    /// the request marks that conversation's last turn, and the follow-up and its reply here (756a432 left the reply in
    /// clear in the 24 h block).
    func testAFollowUpFirstRightAfterAnotherConversationMarksBoth() async throws {
        let learner = try await make()
        let earlier = searched(learner, endedAgo: 40)
        let id = UUID()
        you(learner, id, "Tell me more.", at: noon.addingTimeInterval(-28))
        aster(learner, id, "Halloway's platinum range starts at £1,400.", at: noon.addingTimeInterval(-26))
        you(learner, id, "Keep that private.", at: noon.addingTimeInterval(-20))
        XCTAssertEqual(learner.archive.transcript(earlier)?.lines.first?.isPrivate, true, "the search it continues")
        XCTAssertEqual(learner.archive.transcript(id)?.lines.prefix(2).map { $0.isPrivate == true }, [true, true],
                       "the follow-up and its reply")
        let block = item(learner, now: noon)
        XCTAssertFalse(block.contains("Halloway") || block.contains("1,400"), "the 24 h block: \(block)")
    }
}
