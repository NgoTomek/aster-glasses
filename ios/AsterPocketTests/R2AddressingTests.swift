// r2 (s1023, docs/s1023/r2-design.md §2.7 and its Critique T6, T7): who Aster answers.
//
// Pinned texts, the replacement of the server's addressing block (synthetic prompts), the bare-name cancel rule, the
// decline override and the turn book. Fixtures are synthetic; nothing here is hardware-verified.

import XCTest

final class R2AddressingTests: XCTestCase {
    // MARK: Pinned text (Critique MUST-5, T7)

    static let defaultBlock = """
    # Addressing
    Before every reply, check silently: is this a question or request to you? This check comes before every other \
    rule, including saying what you can't do. The user also talks to people nearby, to their computer and to \
    themselves, and your last answer does not make the next words yours.
    Signs it is not, even when it says "you" or sounds like a question or request: it calls someone else by name or \
    pet name ("Sam, …") or wakes another assistant ("Hey Siri", "Alexa", "Hey Meta"); it is for a person there: \
    passing, handing or fetching something, or ordering food or drink from staff (you never do these, so never answer \
    them); it is text for their computer: dictation with spoken punctuation or layout words, or words to put or type \
    into a message, document or code (never repeat or rewrite them); it is text read aloud; it narrates what the user \
    is doing or about to do ("now I'll…", "let me just…"), or thinks aloud; it answers, corrects or chooses something \
    you never mentioned ("no, not that one"); a lone filler ("hmm", "um"), silence, other voices, TV, music or noise.
    Signs it is: your name ("Aster, …", "…, Aster?"); it asks for information, or asks you to find, check, work out, \
    translate, show, recall or remember something; it follows up on your last answer; it replies to what you just said \
    (thanks, or an answer to your question); it tells you about the user, their plans, people or work in reply to you.
    If unsure and it is not a question about something you can do, it is not for you.
    Reply only to a question or request to you. For everything else, call wait_for_user with no text at all: no "Got \
    it", no "I can't…", no repeating or rewriting their words, never "I'm here" or "I didn't catch that".
    If the user says only your name: if their last request is still unanswered, answer it now; otherwise say \
    "Yes?" and nothing else.
    Keep spoken answers short: about two sentences, unless the user asks for more detail. Never read out a list: give \
    the one or two that matter most and ask "Want more?" (results you are told to give each of, and options the user \
    asked to compare, are not a list). If you are still unsure after looking it up, or it cannot be looked up, say so \
    in one sentence.
    If the user only asks you to stop, wait or be quiet ("that's enough", "shh", "not now", "hold on"), call \
    wait_for_user and say nothing.
    """ + "\n" + lookupBlock

    /// r2 follow-up (bare-name skeptic, review #2): strict mode keeps r2's own bare-name rule. S1034 (finding #7): the
    /// spoken-length rule follows the bare-name rule in both blocks.
    static let strictBlock = """
    # Addressing
    Respond only when the user's turn starts with or contains "Aster". For everything else, including follow-ups \
    without the name, call wait_for_user and say nothing.
    If the user says only your name, say "Yes?" and nothing else.
    Keep spoken answers short: about two sentences, unless the user asks for more detail. Never read out a list: give \
    the one or two that matter most and ask "Want more?" (results you are told to give each of, and options the user \
    asked to compare, are not a list). If you are still unsure after looking it up, or it cannot be looked up, say so \
    in one sentence.
    If the user only asks you to stop, wait or be quiet ("that's enough", "shh", "not now", "hold on"), call \
    wait_for_user and say nothing.
    """ + "\n" + lookupBlock

    /// s1025 quality (L1, L2): the lookup rules close the phone's block in both modes (25 Oct: four "which venue?"
    /// questions instead of a search, and a venues-only answer to a request for prices). s1025 r2: the wording measured
    /// against several paraphrases (convbench lookup_followthrough), one ask after RECENT CONVERSATION and recall.
    /// S1034 (finding #8): the search before any words opens it.
    static let lookupBlock = """
    # Lookups
    - When you search, call quick_search (or research) before any spoken words, then say at most one short line \
    ("Checking."). Recall first, asking for a missing name, and saying the part a result already covers still follow \
    the rules below.
    - You find venues, places, dates, times, prices, line-ups and listings yourself; the user never has to name them. \
    "Both places", "the two venues", "their other show" and "which is cheaper" ask you to find them. Never ask which \
    venues or places, or for their names.
    - For example, asked to price up a band's two nights: wrong: "Which two venues?"; right, if you know the band: \
    search both now; right, if you don't: call recall, and only if it has nothing, "Which artist?".
    - To find them you need only who or what it is about (the artist, team, event or product), with the city and month \
    if you know them. Search now: one quick_search per option in the same response ("<artist> <city> <month> tickets"), \
    or research with that name in the question. If you already asked which place or date, don't wait: search.
    - To compare (prices, venues, times or any options), call quick_search for every option at once, in the same \
    response; never search one option, give its answer, and then search the next.
    - If you don't know who or what it is about: look in RECENT CONVERSATION, then call recall with what they asked \
    about ("<month> gig <city>"); if it names it, search with that name. Only if neither has it, ask for the name, \
    once, in three words ("Which artist?"). If they ask again without it, don't ask for the places: say in one short \
    sentence that you need the name to find them. Never search without it.
    - Search for exactly what they named, as you heard it, every name included, even an unusual one. Never put a \
    general word ("concert", "gig", "show") where a name was.
    - When the user answers your question, carry out their whole earlier request now (for example the prices at both \
    venues), not only the part you asked about.
    - When a result covers only part of the request (it names the places or dates but they asked for prices or a \
    comparison), say that part in a few words and search for the rest in the same response.
    - A date without a year is the next one.
    """

    func testModeLinesArePinnedAndShort() {
        XCTAssertEqual(AddressingRules.modeLine(strict: false), "a question or request to you? If not, wait_for_user")
        XCTAssertEqual(AddressingRules.modeLine(strict: true), "strict: answer only when named Aster", "strict is unchanged")
        XCTAssertLessThanOrEqual(AddressingRules.modeLine(strict: false).count, 60)
        XCTAssertFalse(AddressingRules.modeLine(strict: false).contains("follow-up window"),
                       "no timing rule the model cannot apply (RB1)")
    }

    func testBlocksArePinned() {
        XCTAssertEqual(AddressingRules.block(strict: false, precedence: false), Self.defaultBlock)
        XCTAssertEqual(AddressingRules.block(strict: true, precedence: false), Self.strictBlock)
        XCTAssertEqual(AddressingRules.block(strict: false, precedence: true),
                       Self.defaultBlock.replacingOccurrences(of: "# Addressing\n",
                                                             with: "# Addressing\nThese rules replace any Addressing rules above.\n"))
    }

    /// s1025 quality (L1, L2): the lookup rules follow the quiet rule, once, in both modes and in the no-base item;
    /// they never weaken the addressing check (side talk is still decided before them).
    func testLookupRulesCloseTheBlockOnceInBothModes() {
        XCTAssertEqual(AddressingRules.lookupRules, Self.lookupBlock)
        for strict in [false, true] {
            let out = AddressingRules.sessionInstructions(base: Self.liveShapedBase, context: "## Context", strict: strict)
            XCTAssertEqual(out.components(separatedBy: AddressingRules.lookupRules).count - 1, 1, "strict \(strict)")
            XCTAssertTrue(out.hasSuffix(AddressingRules.quietRule + "\n" + AddressingRules.lookupRules), "strict \(strict)")
            XCTAssertEqual(out.components(separatedBy: "# Addressing").count - 1, 1, "one addressing section")
        }
        XCTAssertTrue(AddressingRules.block(strict: false, precedence: true).hasSuffix("\n" + AddressingRules.lookupRules),
                      "the addressing item sent without base instructions carries them too")
        for phrase in ["the user never has to name them", "Never ask which venues or places, or for their names.",
                       "wrong: \"Which two venues?\"", "Search now: one quick_search per option in the same response",
                       "look in RECENT CONVERSATION, then call recall",
                       "Only if neither has it, ask for the name, once, in three words (\"Which artist?\")",
                       "Never search without it.", "carry out their whole earlier request now",
                       "search for the rest in the same response", "A date without a year is the next one."] {
            XCTAssertTrue(AddressingRules.lookupRules.contains(phrase), phrase)
        }
        // s1025 r2 (review): never the same clarification twice; the repeat gets one sentence, not the question again.
        XCTAssertFalse(AddressingRules.lookupRules.contains("ask for the name again"))
        XCTAssertTrue(AddressingRules.lookupRules.contains(
            "If they ask again without it, don't ask for the places: say in one short sentence that you need the name"))
        // Placeholders only: the rules never name a real act, city or month the bench could echo.
        XCTAssertTrue(AddressingRules.lookupRules.contains("\"<artist> <city> <month> tickets\""))
        // The decision procedure still comes first: the lookup rules never make side talk Aster's.
        let block = AddressingRules.block(strict: false, precedence: false)
        if let check = block.range(of: "Before every reply, check silently"), let lookups = block.range(of: "# Lookups") {
            XCTAssertTrue(check.upperBound <= lookups.lowerBound)
        } else {
            XCTFail("both sections are in the block")
        }
    }

    /// Responsive round (bg-search, 27 Oct): on S1031 a comparison's
    /// searches ran one after another in separate responses (14 s and 36 s apart) and only once in one response. A
    /// comparison calls quick_search for every option at once, in the same response; the router runs them together.
    func testAComparisonSearchesEveryOptionAtOnce() throws {
        let rule = "- To compare (prices, venues, times or any options), call quick_search for every option at once, in "
            + "the same response; never search one option, give its answer, and then search the next."
        XCTAssertTrue(AddressingRules.lookupRules.contains(rule + "\n"))
        let rules = AddressingRules.lookupRules
        let search = try XCTUnwrap(rules.range(of: "Search now: one quick_search per option in the same response"))
        let compare = try XCTUnwrap(rules.range(of: rule))
        let unknown = try XCTUnwrap(rules.range(of: "- If you don't know who or what it is about"))
        XCTAssertTrue(search.upperBound <= compare.lowerBound && compare.upperBound <= unknown.lowerBound,
                      "right after the rule that finds them, before the one that asks for a name")
        for strict in [false, true] {
            XCTAssertTrue(AddressingRules.block(strict: strict, precedence: false).contains(rule), "strict \(strict)")
        }
    }

    /// S1034 (finding #7; 27 Oct: 12 of 46 replies ran 150 characters or more, up to 292 for a 15-character question, and
    /// the wearer talked over Aster 13 times in 11 minutes): spoken length was capped only on result lines. The phone's
    /// block now asks for about two sentences unless more detail is asked for, "Want more?" instead of a list read out,
    /// and one sentence for an unsure answer, in both modes, once, after the bare-name rule and before the quiet rule (so
    /// the addressing rules still end with the quiet rule, then the lookup rules). Instruction text: pinned, not benched.
    func testSpokenAnswersAreShortInBothModes() throws {
        let rule = "Keep spoken answers short: about two sentences, unless the user asks for more detail. Never read out a "
            + "list: give the one or two that matter most and ask \"Want more?\" (results you are told to give each of, "
            + "and options the user asked to compare, are not a list). If you are still unsure after looking it up, or "
            + "it cannot be looked up, say so in one sentence."
        for strict in [false, true] {
            for precedence in [false, true] {
                let block = AddressingRules.block(strict: strict, precedence: precedence)
                let tag = "strict \(strict) precedence \(precedence)"
                XCTAssertEqual(block.components(separatedBy: "Keep spoken answers short").count - 1, 1, tag)
                let bare = try XCTUnwrap(block.range(of: "If the user says only your name"), tag)
                let length = try XCTUnwrap(block.range(of: "\n" + rule + "\n"), tag)
                let quiet = try XCTUnwrap(block.range(of: "If the user only asks you to stop"), tag)
                XCTAssertTrue(bare.upperBound <= length.lowerBound && length.upperBound <= quiet.lowerBound, tag)
                XCTAssertTrue(block.hasSuffix("\n" + AddressingRules.quietRule + "\n" + AddressingRules.lookupRules), tag)
            }
        }
        // The result lines' own caps stay as they were (QuickSearchPolicy); this rule never replaces them.
        XCTAssertFalse(AddressingRules.lookupRules.contains("Keep spoken answers short"), "one rule, in one place")
    }

    /// S1034 fix-up (skeptic nit on finding #7): "Never read out a list" could cut a comparison or the phone's
    /// combined results ("Give each in one short sentence, in this order") to two items and "Want more?". Results the
    /// phone asks to be given each, and options the wearer asked to compare, are not a list.
    func testComparedOptionsAndEachResultAreNotAList() {
        let rule = AddressingRules.spokenLengthRule
        XCTAssertTrue(rule.contains("ask \"Want more?\" (results you are told to give each of, and options the user asked "
                                    + "to compare, are not a list)."), rule)
        for strict in [false, true] {
            XCTAssertEqual(AddressingRules.block(strict: strict, precedence: false)
                .components(separatedBy: "are not a list").count - 1, 1, "strict \(strict)")
        }
    }

    /// S1034 fix-up (skeptic on finding #7): "If you are unsure of an answer, say so in one sentence" covered every
    /// answer and was read before the lookup rules, so a fact Aster can find but does not know offhand could get "I'm not
    /// sure" instead of a search. The sentence now covers only what is still unsure after a lookup, or cannot be looked
    /// up; findable facts stay with the lookup rules, and an unsure result keeps its own line (QuickSearchPolicy).
    func testUnsureIsOneSentenceOnlyAfterLookingItUp() {
        let sentence = "If you are still unsure after looking it up, or it cannot be looked up, say so in one sentence."
        XCTAssertTrue(AddressingRules.spokenLengthRule.hasSuffix(sentence))
        for strict in [false, true] {
            for precedence in [false, true] {
                let block = AddressingRules.block(strict: strict, precedence: precedence)
                let tag = "strict \(strict) precedence \(precedence)"
                XCTAssertEqual(block.components(separatedBy: sentence).count - 1, 1, tag)
                XCTAssertFalse(block.contains("If you are unsure of an answer"), "\(tag): never unsure before a lookup")
                XCTAssertTrue(block.contains("You find venues, places, dates, times, prices, line-ups and listings yourself"),
                              tag)
            }
        }
    }

    /// S1034 (finding #8; 27 Oct: on all 11 lookups the search started 0.9-2.0 s after the wearer stopped talking, because
    /// the model called quick_search after its spoken preamble, up to 87 characters, and the phone starts a search when
    /// its response is done): the lookup rules open with the search before any words, then one short line at most. Both
    /// modes, once; the rule that finds them and the comparison rule keep their order after it.
    func testALookupCallsQuickSearchBeforeAnyWords() throws {
        let rule = "- When you search, call quick_search (or research) before any spoken words, then say at most one "
            + "short line (\"Checking.\"). Recall first, asking for a missing name, and saying the part a result already "
            + "covers still follow the rules below."
        XCTAssertTrue(AddressingRules.lookupRules.hasPrefix("# Lookups\n" + rule + "\n"), "it opens the lookup rules")
        let rules = AddressingRules.lookupRules
        let first = try XCTUnwrap(rules.range(of: rule))
        let find = try XCTUnwrap(rules.range(of: "- You find venues, places, dates"))
        let compare = try XCTUnwrap(rules.range(of: "- To compare (prices, venues, times or any options)"))
        XCTAssertTrue(first.upperBound <= find.lowerBound && find.upperBound <= compare.lowerBound)
        for strict in [false, true] {
            let block = AddressingRules.block(strict: strict, precedence: false)
            XCTAssertEqual(block.components(separatedBy: "before any spoken words").count - 1, 1,
                           "strict \(strict)")
            // The addressing check still comes first: the rule never makes side talk a lookup.
            if !strict {
                let check = try XCTUnwrap(block.range(of: "Before every reply, check silently"))
                XCTAssertTrue(check.upperBound <= (block.range(of: rule)?.lowerBound ?? check.lowerBound))
            }
        }
    }

    /// S1034 fix-up (skeptic on finding #8): the search-first line opened the lookup rules with no conditions ("For a
    /// lookup, call quick_search before you say anything"), read before the rules that call recall or ask for a missing
    /// name first ("Never search without it") and the one that says the part a result covers before searching for the
    /// rest. It now applies when Aster searches and hands those cases to the rules below, which keep their text and
    /// order; the s1025 L1-L3 rules are not undone.
    func testTheSearchFirstLineLeavesRecallTheNameAndPartialResultsToTheRulesBelow() throws {
        let rules = AddressingRules.lookupRules
        let first = try XCTUnwrap(rules.split(separator: "\n").dropFirst().first.map(String.init))
        XCTAssertTrue(first.hasPrefix("- When you search, call quick_search (or research) before any spoken words"), first)
        for exception in ["Recall first", "asking for a missing name", "the part a result already covers",
                          "still follow the rules below"] {
            XCTAssertTrue(first.contains(exception), exception)
        }
        XCTAssertFalse(rules.contains("before you say anything"), "never an unconditional search before recall or the name")
        let end = try XCTUnwrap(rules.range(of: first)).upperBound
        for later in ["call recall, and only if it has nothing, \"Which artist?\"", "or research with that name in the "
                      + "question", "Never search without it.", "say that part in a few words and search for the rest in "
                      + "the same response"] {
            let at = try XCTUnwrap(rules.range(of: later), later)
            XCTAssertTrue(end <= at.lowerBound, "\(later): below the search-first line")
        }
    }

    /// lane-addr (cand-2): the tie-break is replaced on purpose (r2 Critique point 5 sent every unsure question or
    /// request to Aster, and convbench measured side talk silent on 12% of turns). An unsure turn is now silent unless it
    /// is a question about something Aster can do; "recall or remember something" keeps questions about earlier for Aster.
    func testDefaultBlockNamesClearSideTalkAndAnUnsureTurnIsSilentUnlessAQuestionAboutWhatAsterCanDo() {
        let block = AddressingRules.block(strict: false, precedence: false)
        for phrase in ["wait_for_user", "say nothing", "\"Yes?\"",
                       "If unsure and it is not a question about something you can do, it is not for you.", "Hey Siri",
                       "Alexa", "Hey Meta", "recall or remember something", "their plans, people or work"] {
            XCTAssertTrue(block.contains(phrase), phrase)
        }
        XCTAssertFalse(block.contains("If you are not sure whether a question or request is for you, it is for you."),
                       "r2's tie-breaker is replaced on purpose")
        // Critique MUST-5: decoys that would silence real requests, or that sit too close to real requests.
        // "phone" never: Aster itself runs on the phone.
        for decoy in ["dictating,", "paste this in", "new prompt", "where was I", "talking to a computer, phone", "phone"] {
            XCTAssertFalse(block.contains(decoy), decoy)
        }
        let strict = AddressingRules.block(strict: true, precedence: false)
        XCTAssertFalse(strict.contains("If unsure"), "strict mode answers only when named")
        XCTAssertFalse(strict.contains("If you are not sure"), "strict mode answers only when named")
        XCTAssertFalse(strict.contains("Hey Sam"))
    }

    /// lane-addr (cand-2), after r2 fix (review #3): the block asks for a silent check before every reply. Talk with
    /// people nearby, text for the computer, narration and thinking aloud are side talk even right after an answer; a
    /// remark about the user's plans or work is for Aster when said in reply to Aster; questions and requests for
    /// information, and follow-ups, are for Aster (convbench: every real request still answered).
    func testUnnamedSideTalkAndNarrationAreSilentAndRequestsStayForAster() {
        let block = AddressingRules.block(strict: false, precedence: false)
        for phrase in ["Before every reply, check silently: is this a question or request to you?",
                       "The user also talks to people nearby, to their computer and to themselves",
                       "your last answer does not make the next words yours", "it is text for their computer",
                       "it narrates what the user is doing or about to do", "or thinks aloud", "it asks for information",
                       "it follows up on your last answer", "their plans, people or work in reply to you",
                       "If unsure and it is not a question about something you can do, it is not for you."] {
            XCTAssertTrue(block.contains(phrase), phrase)
        }
        XCTAssertFalse(block.contains("anything the user tells you"), "a remark is for Aster only when said to Aster")
        XCTAssertFalse(block.contains("If you are not sure, it is for you."))
        // The signs that it is not come first, then the signs that it is, then the instruction for everything else.
        let not = block.range(of: "Signs it is not")
        let yes = block.range(of: "Signs it is:")
        let then = block.range(of: "call wait_for_user with no text at all")
        XCTAssertNotNil(not)
        XCTAssertNotNil(yes)
        XCTAssertNotNil(then)
        if let not, let yes, let then {
            XCTAssertTrue(not.upperBound <= yes.lowerBound && yes.upperBound <= then.lowerBound)
        }
    }

    // MARK: Replacing the server's block (Critique MUST-6)

    static let liveShapedBase = "# Persona\nYou are Aster.\n\n# Seeing\nYou cannot see yet.\n\n# Addressing\n"
        + "The user often talks to other people.\nRespond when the user says \"Aster\", or is clearly continuing the "
        + "conversation within a few seconds of your last reply."

    func testSessionInstructionsReplaceTheServerBlock() {
        let context = "## Context\nNow: Fri 24 Oct 10:00.\nMode: " + AddressingRules.modeLine(strict: false)
        let out = AddressingRules.sessionInstructions(base: Self.liveShapedBase, context: context, strict: false)
        XCTAssertEqual(out, "# Persona\nYou are Aster.\n\n# Seeing\nYou cannot see yet.\n\n" + context + "\n\n" + Self.defaultBlock)
        XCTAssertFalse(out.contains("within a few seconds"), "one addressing block, the phone's")
        XCTAssertEqual(out.components(separatedBy: "# Addressing").count - 1, 1)
        XCTAssertTrue(out.hasSuffix(Self.defaultBlock), "the addressing rules are read last, as on the server")
        XCTAssertFalse(out.contains(AddressingRules.precedenceLine))
    }

    func testSectionsAfterTheServerBlockAreKept() {
        let base = Self.liveShapedBase + "\n\n# Later\nKept text."
        let out = AddressingRules.sessionInstructions(base: base, context: "## Context", strict: true)
        XCTAssertEqual(out, "# Persona\nYou are Aster.\n\n# Seeing\nYou cannot see yet.\n\n# Later\nKept text.\n\n## Context\n\n"
                       + Self.strictBlock)
    }

    func testWithoutTheMarkerTheBlockSaysItReplacesTheRulesAbove() {
        let base = "# Persona\nYou are Aster. Answer when addressed."
        let out = AddressingRules.sessionInstructions(base: base, context: "## Context", strict: false)
        XCTAssertTrue(out.hasPrefix(base + "\n\n## Context\n\n# Addressing\n" + AddressingRules.precedenceLine + "\n"))
        XCTAssertNil(AddressingRules.baseWithoutAddressing(base))
    }

    /// The block rides outside the context block's 150-token budget: memory lines are never dropped for it.
    func testContextBudgetIsUntouched() {
        var context = ConversationContext(now: Date(timeIntervalSince1970: 1_800_000_000), timeZone: TimeZone(identifier: "Europe/London")!,
                                          unitsLine: "Units: °C, £, miles, 24 h.", nearCity: "Leeds", lensLine: "Lens: on.",
                                          micLine: nil, lensShows: nil, pending: nil,
                                          memoryLines: ["m_1 \"A synthetic note\"", "m_2 \"Another synthetic note\""],
                                          background: nil, modeLine: AddressingRules.modeLine(strict: false))
        let rendered = context.render()
        XCTAssertTrue(rendered.contains("m_2"), "both memory lines fit with the new mode line")
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(rendered), ConversationContext.tokenBudget)
        let out = AddressingRules.sessionInstructions(base: Self.liveShapedBase, context: rendered, strict: false)
        XCTAssertTrue(out.contains(rendered), "the context block goes as rendered")
        context.modeLine = "answer when addressed; follow-up window 8 s"
        XCTAssertLessThanOrEqual(ConversationContext.estimateTokens(AddressingRules.modeLine(strict: false))
                                 - ConversationContext.estimateTokens(context.modeLine), 4)
    }

    // MARK: A bare "Aster" (Critique MUST-8, T5)

    func testBareNameCancelNeedsEveryCondition() {
        func cancels(item: Bool = true, wearer: Bool = true, tagged: Bool = false, started: Bool = false, ack: Bool = true,
                     listening: Bool = false) -> Bool {
            AddressingRules.cancelsBareNameReply(responseIsForTheItem: item, wearerVoice: wearer, tagged: tagged,
                                                 outputStarted: started, ackWillPlay: ack, lensShowsListening: listening)
        }
        XCTAssertTrue(cancels(), "the wearer's own reply to the bare name, silent so far, the ack heard")
        XCTAssertTrue(cancels(ack: false, listening: true), "no ack, but the lens shows Listening")
        XCTAssertFalse(cancels(item: false), "a reply to another item (a long answer on a half-duplex route)")
        XCTAssertFalse(cancels(wearer: false), "a phone-created reply (a result) is never cancelled")
        XCTAssertFalse(cancels(tagged: true), "a phone line")
        XCTAssertFalse(cancels(started: true), "audio already started: the model's \"Yes?\" stands")
        XCTAssertFalse(cancels(ack: false, listening: false), "barge-in hold or Sounds off, lens down: never silence")
        XCTAssertTrue(AddressingRules.ackWillPlay(soundsAllowAck: true, bargeInInForce: false))
        XCTAssertFalse(AddressingRules.ackWillPlay(soundsAllowAck: true, bargeInInForce: true))
        XCTAssertFalse(AddressingRules.ackWillPlay(soundsAllowAck: false, bargeInInForce: false))
        XCTAssertEqual(AddressingRules.bareNameHold, 4)
        // r2 fix (review #7): an answer already on its way waits only for the request that usually follows a name.
        XCTAssertEqual(AddressingRules.bareNameAnswerHold, 1.5)
        XCTAssertEqual(AddressingRules.bareNameAnswerHold, AddressingRules.bareNameRescueWait, "the same measured gap")
        XCTAssertLessThan(AddressingRules.bareNameAnswerHold, AddressingRules.bareNameHold)
    }

    /// The bare-name phrase set is unchanged (regression), and point 16's contract: a lookup the bare name cut off is
    /// still re-run; the bare-name reply's own calls (cancelled by the phone) are not.
    func testBareNameContract() {
        for said in ["Aster.", "Aster?", "aster", "Hey Aster", "OK Aster"] {
            XCTAssertEqual(VoiceCommandParser.parse(said), .attention, said)
        }
        XCTAssertNotEqual(VoiceCommandParser.parse("Aster, what's the time?"), .attention, "a request with the name")
        XCTAssertTrue(DroppedToolRerun.rerunAfter(cuttingTurn: "Aster."))
        XCTAssertFalse(DroppedToolRerun.shouldRerun(name: "quick_search", arguments: #"{"query":"synthetic"}"#,
                                                    status: "cancelled", reason: "client_cancelled"))
        XCTAssertTrue(DroppedToolRerun.shouldRerun(name: "quick_search", arguments: #"{"query":"synthetic"}"#,
                                                   status: "cancelled", reason: "turn_detected"))
    }

    // MARK: Declined turns (Critique MUST-7, point 14, T6)

    func testDeclineOverride() {
        func why(_ transcript: String?, command: Bool = false, talk: Bool = false, afterName: Bool = false,
                 strict: Bool = false) -> AddressingRules.OverrideWhy? {
            AddressingRules.declineOverride(transcript: transcript, isPhoneCommand: command, inTalkWindow: talk,
                                            afterBareName: afterName, strict: strict)
        }
        XCTAssertEqual(why("Aster, how far is the station?"), .named)
        XCTAssertNil(why("Aster.", command: true, talk: true, afterName: true), "a phone command is the phone's")
        XCTAssertNil(why("disaster recovery plan"), "the name as a word only")
        XCTAssertEqual(why("how far is the station", talk: true), .talkWindow)
        XCTAssertEqual(why("how far is the station", afterName: true), .afterBareName)
        XCTAssertNil(why("see you at six then"), "plain side talk stays declined")
        XCTAssertNil(why("Aster, stop", command: true))
        // r2 review: no request words, no override (noise, a cough, thinking aloud: the decline was right).
        XCTAssertNil(why(nil, talk: true, afterName: true), "no transcript at all")
        XCTAssertNil(why("", talk: true, afterName: true), "an empty transcript")
        for filler in ["Hmm.", "Um.", "Uh huh.", "Mm.", "Erm…", "Aster, um."] {
            XCTAssertNil(why(filler, talk: true, afterName: true), filler)
        }
        XCTAssertEqual(why("Yes please.", talk: true), .talkWindow, "a short reply is words")
        XCTAssertEqual(why("Hmm, what's the time?", afterName: true), .afterBareName)
        // r2 review: strict mode answers the name only (the phone's own strict rule).
        XCTAssertNil(why("how far is the station", talk: true, afterName: true, strict: true))
        XCTAssertEqual(why("Aster, how far is the station?", strict: true), .named)
        XCTAssertEqual(AddressingRules.quietingCommands, [.stop, .pause, .goQuiet, .stopRecording])
        XCTAssertTrue(AddressingRules.overrideNote.hasPrefix("[Note from the Aster phone app:"))
        XCTAssertTrue(AddressingRules.cutReplyNote.contains("go on"))
        // r2 fix (review #8, #17): a mention of Aster to someone else is not the name used as an address; the decline
        // (the block's "speech to a named person") stands, in strict mode too.
        for mention in ["Sam, Aster's the assistant in my glasses, it can show my calendar.", "Sam, I'll ask Aster later.",
                        "Aster can tell you what this is.", "Is that Aster?", "Okay, the Aster app keeps saying the lens is off."] {
            XCTAssertNil(why(mention), mention)
            XCTAssertNil(why(mention, strict: true), mention)
        }
        // The name as an address still overrides: opening, after a greeting, or a closing tag after a pause mark.
        for vocative in ["How far is the station from here, Aster?", "Hey Aster, what time does the pharmacy close?",
                         "Um, Aster, what's next on my list?"] {
            XCTAssertEqual(why(vocative), .named, vocative)
            XCTAssertEqual(why(vocative, strict: true), .named, vocative)
        }
        // A Talk or a bare name before the turn is its own evidence and is unchanged.
        XCTAssertEqual(why("Sam, I'll ask Aster later.", talk: true), .talkWindow)
        // r2 fix (review #8): a request for quiet or to wait is never answered after all, whatever came before it.
        for quiet in ["Aster, hold on.", "Aster, not now.", "Aster, that's enough.", "Aster, shh.", "Hold on.",
                      "Shh.", "Not now, Aster.", "Wait, hold on.", "Give me a minute, Aster."] {
            XCTAssertNil(why(quiet, talk: true, afterName: true), quiet)
        }
        XCTAssertEqual(why("Hold on, what time does the train leave?", talk: true), .talkWindow, "a request after a hold")
        XCTAssertEqual(why("Aster, wait, what's the time?"), .named)
        // r2 fix-up (review #8): said in other words, a request for quiet is still never answered after all (the model
        // obeys the quiet rule, and the override used to make Aster cut in 1.5-3 s later).
        for quiet in ["Aster, that's enough for now.", "Aster, stop it.", "Aster, please stop.", "Aster, all right, that's enough.",
                      "Aster, thanks, that's enough.", "Aster, hold on a moment.", "Aster, please be quiet.",
                      "Aster, you can stop now.", "Hang on a moment.", "Be quiet for a sec.", "Hold that thought, Aster."] {
            XCTAssertNil(why(quiet), quiet)
            XCTAssertNil(why(quiet, talk: true, afterName: true), quiet)
        }
        // The same words around a real request still let the override answer it.
        for request in ["Aster, stop, what's that sign say?", "Aster, that's enough about trains, what about buses?",
                        "Aster, wait a minute, is that the right platform?", "Aster, stop the timer."] {
            XCTAssertEqual(why(request), .named, request)
        }
        XCTAssertEqual(why("Hold on a moment, how far is it now?", talk: true), .talkWindow)
    }

    // MARK: The name as an address, and requests for quiet (r2 fix, review #8, #17)

    /// The override answered any declined turn with "aster" in it ("Sam, Aster's the assistant…", "ask Aster", "Is that
    /// Aster?"). Only the name used to address Aster counts now: it opens the turn and is not followed by a statement
    /// about Aster, or it closes the turn after a pause mark.
    func testOnlyTheNameUsedAsAnAddressCounts() {
        for said in ["Aster, how far is the station?", "Hey Aster, what time is it?", "What's the weather, Aster?",
                     "How far is the station from here, Aster?", "Um, Aster, what's next?", "Okay so Aster what's the time",
                     "Aster what's the time", "Aster can you check the trains?", "Aster is it raining?",
                     "No, Aster, the other one.", "Sorry, Aster, what was that?", "Wait, Aster, how far is it?",
                     "Excuse me Aster, where's the pharmacy?", "Aster could I get a taxi from here?",
                     "Aster did I leave my keys at work?", "What's the time, Aster, please?", "Aster. What's the time?",
                     "Hey, Aster, how long to Leeds?", "Aster I need a taxi", "Aster who is the prime minister?",
                     "Aster which train should I take?", "Is that you, Aster?", "Can you check that for me, Aster, thanks",
                     "Aster my train is late, what now?", "ASTER, WHAT'S THE TIME?"] {
            XCTAssertTrue(AddressingRules.addressesByName(said), said)
        }
        for said in ["Sam, Aster's the assistant in my glasses, it can show my calendar.",
                     "Sam, Aster\u{2019}s the assistant in my glasses, it can show my calendar.",
                     "Sam, I'll ask Aster later.", "Is that Aster?", "Aster can tell you what this is.",
                     "Sam, Aster can tell you what this is.", "Okay, the Aster app keeps saying the lens is off.",
                     "Tell the Aster worker to fix the lens.", "This is Aster, my assistant.", "Aster's lens is off.",
                     "I told Sam about Aster yesterday", "Open the Aster folder and paste the log.",
                     "Aster is the assistant in my glasses", "Aster told me it would rain", "So Aster is the assistant",
                     "No, Aster can't do that", "Me and Aster went shopping", "I asked Aster, and it said no",
                     "Aster said it's raining", "And Aster told me to leave", "Hey Aster's lens is off",
                     "Aster will remind me", "Aster has my calendar", "disaster recovery plan", "Asters are flowers", "",
                     // A closing name without a pause mark cannot be told from a mention ("…about Aster"): not counted.
                     "How far is the station Aster?",
                     // Two people addressed at once: the turn opens with someone else's name.
                     "Sam, Aster, what do you think?"] {
            XCTAssertFalse(AddressingRules.addressesByName(said), said)
        }
    }

    /// r2 fix-up (review #17): a request that opens with the name but no pause mark still counts when the auxiliary after
    /// the name starts a question about something else ("Aster is the pharmacy open?"), or when an adverb after the name
    /// leads into a request ("Aster just tell me the time"). Statements about Aster stay mentions.
    func testANamedRequestWithoutAPauseAfterTheNameStillCounts() {
        for said in ["Aster is the pharmacy open?", "Aster does the 38 bus stop here?", "Aster will the train be late?",
                     "Aster has Sam replied?", "Aster did Sam call?", "Aster is the 9.30 to Leeds on time?",
                     "Okay Aster could the pharmacy still be open?", "Aster just tell me the time",
                     "Aster also remind me to call Mum", "Aster still there?", "Aster just check the trains, please.",
                     "Aster also, can you check the trains?"] {
            XCTAssertTrue(AddressingRules.addressesByName(said), said)
        }
        for said in ["Aster is the assistant in my glasses.", "Aster can tell you what this is.", "Aster just said it's raining",
                     "Aster never answers when I ask it things.", "Aster already sent it", "Aster still works on the old phone",
                     "Aster usually reads them out", "Aster also reminds me to drink water.", "Aster just crashed again",
                     "Aster is the assistant in my glasses", "Aster will remind me.",
                     // No sentence mark at all: not a question.
                     "Aster is the pharmacy open",
                     // The question mark ends a later sentence, not the one the name opens.
                     "Aster is the assistant I told you about. Want to try it?"] {
            XCTAssertFalse(AddressingRules.addressesByName(said), said)
        }
    }

    /// r2 follow-up (review #17, should-fix): a request that opens with the name and no comma is the name used as an
    /// address: "Aster is the pharmacy open?", "Aster what's the time", "Aster can you…". The decline override is the only
    /// net for a real request the model declines (in strict mode the name is all it has), so these count, in strict mode
    /// too; a statement about Aster in the same shape ("Aster is the assistant in my glasses.", "Aster can tell you what
    /// this is.") is a mention, and its decline stands.
    func testANameFirstRequestWithoutACommaIsAnAddress() {
        func why(_ transcript: String, strict: Bool) -> AddressingRules.OverrideWhy? {
            AddressingRules.declineOverride(transcript: transcript, isPhoneCommand: VoiceCommandParser.parse(transcript) != nil,
                                            inTalkWindow: false, afterBareName: false, strict: strict)
        }
        for said in ["Aster is the pharmacy open?", "Aster what's the time", "Aster what's the time?", "Aster whats the time",
                     "Aster can you…", "Aster can you", "Aster can you check the trains", "Aster can you tell me the time?",
                     "Aster could you look up the train times", "Okay Aster can you…", "Hey Aster what's the time",
                     "Aster is it raining", "Aster are the shops open", "Aster is there a pharmacy near here",
                     "Aster does the 38 bus stop here?", "Aster will the train be late?"] {
            XCTAssertTrue(AddressingRules.addressesByName(said), said)
            XCTAssertEqual(why(said, strict: false), .named, said)
            XCTAssertEqual(why(said, strict: true), .named, "strict: " + said)
        }
        for said in ["Aster is the assistant in my glasses.", "Aster can tell you what this is.", "Aster can show my calendar",
                     "Aster can't do that", "Aster is great", "Aster told me the time", "Aster could never find it",
                     "Aster will remind me.", "Aster is my assistant", "Aster can be a bit slow"] {
            XCTAssertFalse(AddressingRules.addressesByName(said), said)
            XCTAssertNil(why(said, strict: false), said)
            XCTAssertNil(why(said, strict: true), "strict: " + said)
        }
    }

    /// r2 fix-up (review #17, nit): a closing name after "assistant" introduces Aster to someone; it is not an address.
    func testAClosingNameAfterAnIntroductionIsNotAnAddress() {
        for said in ["Sam, this is my assistant, Aster.", "Meet my assistant, Aster.", "Say hi to my assistant, um, Aster."] {
            XCTAssertFalse(AddressingRules.addressesByName(said), said)
        }
        for said in ["Is that you, Aster?", "What's the time, Aster?", "Can you check that for me, Aster, thanks"] {
            XCTAssertTrue(AddressingRules.addressesByName(said), said)
        }
    }

    /// "Aster, that's enough / shh / not now / hold on" ask for silence: their decline is never answered after all.
    func testARequestForQuietOrToWaitIsRecognised() {
        for said in ["Aster, hold on.", "Aster, not now.", "Not now, Aster.", "Aster, shh.", "That's enough, Aster.",
                     "Aster, that\u{2019}s enough", "Aster, shut up.", "Hold on, Aster, hold on.", "Okay, okay, hold on, Aster.",
                     "Wait, hold on.", "Aster, wait.", "Wait.", "Hang on a sec, Aster", "Give me a minute, Aster.",
                     "Aster, um, hold on", "No, not now.", "Shh, shh.", "Hold on.", "Aster, one sec.", "Not yet, Aster.",
                     "Aster, stop talking please"] {
            XCTAssertTrue(AddressingRules.asksForQuiet(said), said)
        }
        for said in ["Hold on, what time does the train leave?", "Wait, what's the time?", "Aster, wait for me at the door",
                     "Hold on, Sam", "Okay", "No", "Aster", "", "Aster, give me one", "Aster, not now but remind me later",
                     "Shh, Sam's asleep", "That's enough salt, Aster", "Aster, hold on to this for me",
                     "How far is the station?"] {
            XCTAssertFalse(AddressingRules.asksForQuiet(said), said)
        }
    }

    /// r2 fix-up (review #8): the quiet rule asks the model for silence after any request to stop, wait or be quiet, so
    /// a fixed list let the override answer the rewordings ("Aster, please stop", "thanks, that's enough for now"): every
    /// word must belong to a request for quiet or only soften it (politeness, openers, hesitations, how long).
    func testRewordedRequestsForQuietOrToWaitAreRecognised() {
        for said in ["Aster, that's enough for now.", "Aster, stop it.", "Aster, please stop.", "Aster, all right, that's enough.",
                     "Aster, thanks, that's enough.", "Aster, hold on a moment.", "Aster, please be quiet.",
                     "Aster, you can stop now.", "Aster, stop there.", "Hang on a moment.", "Be quiet for a sec.",
                     "Be quiet for a second, Aster.", "Hold that thought, Aster.", "Silence.", "Aster, okay, okay, stop.",
                     "Aster, can you stop?", "Could you be quiet, please?", "I said stop, Aster.", "That's enough, thank you.",
                     "Okay, that's fine, you can stop there.", "Aster, wait a moment.", "Give me one second.",
                     "Aster, just a minute.", "Aster, that's enough for today.", "Hold up, hold up.", "Aster, shhhhh.",
                     "Great, thanks, that's enough, Aster.", "Not now, thank you.", "Aster, give me a minute to think.",
                     "Hmm, let me think about it.", "Hang on a tick, Aster."] {
            XCTAssertTrue(AddressingRules.asksForQuiet(said), said)
        }
        // A real request in the same words is not one.
        for said in ["Aster, stop, what's that sign say?", "Aster, that's enough about trains, what about buses?",
                     "Aster, wait a minute, is that the right platform?", "Aster, stop the timer.", "Hold on a moment, how far is it?",
                     "Aster, keep going.", "Aster, don't stop.", "Can you stop at the pharmacy on the way?",
                     "Aster, stop talking about trains.", "Aster, stop recording.", "Just a second, what did you say?",
                     "Aster, give me a minute by minute plan.", "Okay, thanks", "Thank you", "Aster, that's fine",
                     "Aster, you can go on", "Quiet places to work near here?", "Let me think, what's the fastest route?"] {
            XCTAssertFalse(AddressingRules.asksForQuiet(said), said)
        }
    }

    /// r2 fix-up (review #8): named, every rewording of a request to stop or be quiet is the phone's Stop, not only the
    /// fixed phrases; a hold stays a hold, and unnamed they stay with the model.
    func testRewordedNamedRequestsToStopAreThePhonesStop() {
        for said in ["Aster, that's enough for now.", "Aster, stop it.", "Aster, please stop.", "Aster, all right, that's enough.",
                     "Aster, thanks, that's enough.", "Aster, please be quiet.", "Aster, you can stop now.", "Stop it, Aster.",
                     "Aster, okay, okay, stop.", "Aster, silence.", "Aster, can you stop?", "Aster, I said stop.",
                     "Aster, shhhhh.", "Okay Aster, stop there.", "Aster, stop that, please."] {
            XCTAssertEqual(VoiceCommandParser.parse(said), .stop, said)
            XCTAssertFalse(DroppedToolRerun.rerunAfter(cuttingTurn: said), said)
        }
        for said in ["Aster, hold on a moment.", "Aster, wait a moment.", "Hold that thought, Aster.", "Aster, just a minute.",
                     "Stop it.", "Thanks, that's enough.", "You can stop now.", "Aster, stop the timer.", "Aster, stop it, Sam.",
                     "Aster, stop talking about trains.", "Aster, that's enough about trains, what about buses?"] {
            XCTAssertNotEqual(VoiceCommandParser.parse(said), .stop, said)
        }
        XCTAssertEqual(VoiceCommandParser.parse("Please stop."), .stop, "the unnamed table already drops a leading please")
        XCTAssertEqual(VoiceCommandParser.parse("Aster, stop recording."), .stopRecording, "unchanged")
        XCTAssertEqual(VoiceCommandParser.parse("Aster, stay quiet."), .goQuiet, "unchanged")
        XCTAssertTrue(DroppedToolRerun.rerunAfter(cuttingTurn: "Aster, hold on a moment."), "a hold keeps the lookup")
    }

    /// r2 follow-up (review #8, must-fix): the quiet rule asks the model for silence after any request to stop, wait or be
    /// quiet, so the decline override must never answer one after all either: in the wearer's words ("Aster, can you be
    /// quiet for a sec", "give me a minute", "not right now, Aster", "stop talking please", "Aster, enough") and in the
    /// other usual ones the fix-up's word list left out ("pipe down", "zip it", "enough of that", "I need a minute").
    /// The same words around a real request still let the override answer it.
    func testRequestsForQuietInOtherWordsAreNeverAnsweredAfterAll() {
        func why(_ transcript: String, talk: Bool = false, afterName: Bool = false) -> AddressingRules.OverrideWhy? {
            let command = VoiceCommandParser.parse(transcript) != nil || AddressingRules.isMemoryAct(transcript)
            return AddressingRules.declineOverride(transcript: transcript, isPhoneCommand: command, inTalkWindow: talk,
                                                   afterBareName: afterName, strict: false)
        }
        let common = ["Aster, can you be quiet for a sec", "Aster, can you be quiet for a sec?", "Give me a minute.",
                        "Aster, give me a minute.", "Not right now, Aster.", "Stop talking, please.",
                        "Aster, stop talking please.", "Aster, enough.", "Aster, enough!"]
        let others = ["Aster, pipe down.", "Aster, zip it.", "Aster, enough of that.", "Aster, enough talking.",
                      "Aster, that's enough talking.", "Aster, be silent.", "Aster, shut it.", "Aster, I need a minute.",
                      "I need a second, Aster.", "Aster, one minute.", "Aster, wait up.", "Aster, bear with me.",
                      "Okay, enough of that, thanks.", "Pipe down, please.", "Aster, I need a minute to think."]
        for said in common + others {
            XCTAssertTrue(AddressingRules.asksForQuiet(said), said)
            XCTAssertNil(why(said), said)
            XCTAssertNil(why(said, talk: true, afterName: true), said)
        }
        // Named, a request to stop is the phone's Stop (a lookup it cut is not re-run); a hold never is.
        for said in ["Aster, pipe down.", "Aster, zip it.", "Aster, enough of that.", "Enough talking, Aster.",
                     "Aster, be silent.", "Aster, shut it.", "Aster, can you be quiet for a sec", "Not right now, Aster.",
                     "Aster, enough."] {
            XCTAssertEqual(VoiceCommandParser.parse(said), .stop, said)
            XCTAssertFalse(DroppedToolRerun.rerunAfter(cuttingTurn: said), said)
        }
        for said in ["Aster, I need a minute.", "Aster, one minute.", "Aster, wait up.", "Aster, bear with me.",
                     "Aster, give me a minute."] {
            XCTAssertNil(VoiceCommandParser.parse(said), said)
            XCTAssertTrue(DroppedToolRerun.rerunAfter(cuttingTurn: said), "a hold keeps the lookup: " + said)
        }
        XCTAssertNil(VoiceCommandParser.parse("Pipe down."), "unnamed, it stays with the model")
        // The same words around a real request are a request.
        for said in ["Aster, enough of that, what's the weather tomorrow?", "Aster, one minute, how far is the station?",
                     "Aster, I need a minute to find a taxi, where's the rank?", "Aster, how do I zip it?",
                     "Aster, stop talking about trains and tell me about buses.", "Aster, pipe down the volume.",
                     "Aster, I need a minute by minute plan for tomorrow.", "Aster, wait up for Sam at the gate."] {
            XCTAssertFalse(AddressingRules.asksForQuiet(said), said)
            XCTAssertEqual(why(said), .named, said)
        }
        for said in ["Enough of that, what's next on my list?", "One minute, which platform is it?", "Shut it down."] {
            XCTAssertFalse(AddressingRules.asksForQuiet(said), said)
            XCTAssertEqual(why(said, talk: true), .talkWindow, said)
        }
    }

    /// Named, the plain requests for silence are the phone's Stop (Aster stops at once and its "Okay" is cancelled);
    /// unnamed they stay with the model (they are common in talk with people, and Stop drops an owed answer). A hold
    /// ("Aster, hold on") is never a Stop: a lookup it cut is still re-run.
    func testNamedRequestsForSilenceAreThePhonesStop() {
        for said in ["Aster, shh.", "Shh, Aster.", "Aster, that's enough.", "That's enough, Aster.", "Aster, shut up.",
                     "Aster, not now.", "Not now, Aster.", "Hey Aster, shh", "Aster, not right now, thanks",
                     "Aster, that\u{2019}s enough!"] {
            XCTAssertEqual(VoiceCommandParser.parse(said), .stop, said)
            XCTAssertFalse(DroppedToolRerun.rerunAfter(cuttingTurn: said), said)
        }
        for said in ["Shh.", "That's enough, thanks.", "Not now.", "Shut up!", "Aster, hold on.", "That's enough salt, Aster",
                     "Not now, Sam.", "Aster, not now but later", "Sam, shh"] {
            XCTAssertNil(VoiceCommandParser.parse(said), said)
        }
        XCTAssertTrue(DroppedToolRerun.rerunAfter(cuttingTurn: "Aster, hold on."), "a hold keeps the lookup")
        // With a picture up, "that's enough" still closes it first (Patch M4).
        XCTAssertEqual(VoiceCommandParser.parse("Aster, that's enough", picture: PictureCommandContext(pictureUp: true, cardUp: true)),
                       .closePicture)
        // The unnamed table is unchanged.
        XCTAssertEqual(VoiceCommandParser.parse("Enough."), .stop)
        XCTAssertEqual(VoiceCommandParser.parse("Shush."), .stop)
    }

    /// Both modes tell the model to answer a request for quiet with silence, not "Okay". s1025 quality: the addressing
    /// rules still end with it; only the lookup rules follow.
    func testTheBlockAsksForSilenceAfterARequestForQuiet() {
        for strict in [false, true] {
            let block = AddressingRules.block(strict: strict, precedence: false)
            XCTAssertTrue(block.hasSuffix("If the user only asks you to stop, wait or be quiet (\"that's enough\", \"shh\", "
                                          + "\"not now\", \"hold on\"), call wait_for_user and say nothing.\n"
                                          + AddressingRules.lookupRules), "strict \(strict)")
        }
    }

    func testTurnBookAfterBareNameAndOncePerItem() {
        var book = AddressingTurnBook()
        func turn(_ item: String, _ t: Double) -> AddressingTurnBook.Turn {
            .init(item: item, startedAt: t, inTalkWindow: false, inFollowUp: false, talkedOver: false, cutReply: nil)
        }
        book.turnStarted(turn("i1", 10))
        book.noteBareName(item: "i1", at: 10.6)
        book.turnStarted(turn("i2", 11.2))
        book.turnStarted(turn("i3", 16.5))
        XCTAssertTrue(book.afterBareName("i2"), "the request 1.2 s after the name")
        XCTAssertFalse(book.afterBareName("i1"), "not the bare name itself")
        XCTAssertFalse(book.afterBareName("i3"), "more than 5 s later")
        book.awaitTranscript("i2")
        XCTAssertTrue(book.isPending("i2"))
        XCTAssertTrue(book.decide("i2"))
        XCTAssertFalse(book.isPending("i2"))
        XCTAssertFalse(book.decide("i2"), "once per item")
        book.awaitTranscript("i2")
        XCTAssertFalse(book.isPending("i2"), "a decided item never waits again")
        book.responseCreated("r1", item: "i3")
        XCTAssertEqual(book.item(ofResponse: "r1"), "i3")
        XCTAssertNil(book.item(ofResponse: "r0"))
        for n in 0..<20 { book.turnStarted(turn("x\(n)", 20 + Double(n))) }
        XCTAssertEqual(book.turns.count, AddressingTurnBook.capacity)
        XCTAssertEqual(AddressingRules.wordCount("Hmm, okay then."), 3)
    }

    /// A response that spoke (or showed text) and then only waited is a reply already given: its decline is never
    /// overridden into a second answer.
    func testTurnBookRemembersARepliedThenWaitedTurn() {
        var book = AddressingTurnBook()
        book.noteDecline(item: "i1", spoke: false)
        XCTAssertFalse(book.spokeBeforeDecline("i1"), "a silent decline")
        book.noteDecline(item: "i2", spoke: true)
        book.noteDecline(item: "i2", spoke: true)
        XCTAssertTrue(book.spokeBeforeDecline("i2"))
        XCTAssertEqual(book.spokeThenWaited, ["i2"], "kept once")
        book.noteDecline(item: nil, spoke: true)
        for n in 0..<20 { book.noteDecline(item: "s\(n)", spoke: true) }
        XCTAssertEqual(book.spokeThenWaited.count, AddressingTurnBook.capacity, "bounded")
    }

    /// r2 fix (review #6, #16): a decline decided without words (the 2 s wait) is decided once more when they land, never
    /// twice and never after it was answered after all; each turn's transcript is kept by item, bounded.
    func testTurnBookLetsLateWordsDecideOnceMore() {
        var book = AddressingTurnBook()
        book.awaitTranscript("i1")
        XCTAssertTrue(book.decide("i1"))
        XCTAssertFalse(book.decideAgainWithWords("i1"), "decided with its words: never again")
        book.noteDecidedWithoutWords("i1")
        XCTAssertTrue(book.decideAgainWithWords("i1"), "its words decide it once more")
        XCTAssertFalse(book.decideAgainWithWords("i1"), "once")
        XCTAssertTrue(book.isDecided("i1"), "still decided: the renewal floor stays free")
        XCTAssertFalse(book.isPending("i1"))
        book.noteDecidedWithoutWords("i2")
        book.noteOverridden("i2")
        XCTAssertTrue(book.wasOverridden("i2"))
        XCTAssertFalse(book.decideAgainWithWords("i2"), "answered after all: never a second time")
        book.noteTranscript(item: "i1", text: "first")
        book.noteTranscript(item: "i1", text: "second")
        XCTAssertEqual(book.transcript("i1"), "second")
        XCTAssertNil(book.transcript("i0"))
        XCTAssertNil(book.transcript(nil))
        for n in 0..<20 {
            book.noteTranscript(item: "x\(n)", text: "t")
            book.noteDecidedWithoutWords("x\(n)")
            book.noteOverridden("x\(n)")
        }
        XCTAssertEqual(book.transcripts.count, AddressingTurnBook.capacity, "bounded")
        XCTAssertNil(book.transcript("i1"))
        XCTAssertEqual(book.decidedWithoutWords.count, AddressingTurnBook.capacity)
        XCTAssertEqual(book.overridden.count, AddressingTurnBook.capacity)
        XCTAssertEqual(AddressingRules.lateOverrideCap, 8)
    }

    /// r2 fix (review #4): a bare name noted late (its words after the next turn's) counts from its own start, and never
    /// replaces a later bare name.
    func testTurnBookKeepsTheLatestBareName() {
        var book = AddressingTurnBook()
        func turn(_ item: String, _ t: Double) -> AddressingTurnBook.Turn {
            .init(item: item, startedAt: t, inTalkWindow: false, inFollowUp: false, talkedOver: false, cutReply: nil)
        }
        book.turnStarted(turn("a", 10))
        book.turnStarted(turn("b", 10.6))
        book.noteBareName(item: "a", at: 11.4)   // its words landed after "b" started
        XCTAssertEqual(book.bareName?.startedAt, 10, "its own start, not when its words landed")
        XCTAssertTrue(book.afterBareName("b"))
        book.turnStarted(turn("c", 12))
        book.turnStarted(turn("d", 12.5))
        book.noteBareName(item: "c", at: 12.8)
        book.noteBareName(item: "a", at: 13)   // the older name's words again
        XCTAssertEqual(book.bareName?.item, "c", "an older name never replaces a later one")
        XCTAssertTrue(book.afterBareName("d"))
    }

    // MARK: "Aster?" after a request that got no answer (r2 fix, review #2)

    /// The default block asks the model to answer a request still unanswered when the user says only its name, and
    /// "Yes?" otherwise (the phone's own answer covers the reply it cuts).
    func testTheBareNameRuleAnswersARequestStillUnanswered() {
        let rule = "If the user says only your name: if their last request is still unanswered, answer it now; otherwise "
            + "say \"Yes?\" and nothing else."
        XCTAssertEqual(AddressingRules.bareNameRule, rule)
        for precedence in [false, true] {
            let block = AddressingRules.block(strict: false, precedence: precedence)
            XCTAssertTrue(block.contains("\n" + rule + "\n"), "precedence \(precedence)")
            XCTAssertEqual(block.components(separatedBy: "If the user says only your name").count - 1, 1, "one rule")
        }
    }

    /// r2 follow-up (bare-name skeptic, review #2): strict mode never asks the model to answer the words before a bare
    /// name, because the phone never does there (`planAnswerBeforeBareName`: the name only) and those words are an
    /// unnamed turn the strict rule tells it to leave alone. Told "if their last request is still unanswered, answer it
    /// now", the model answered talk with a cashier or a friend whenever the phone could not cut its reply to the name
    /// in time. The prompt and the phone agree now: strict mode keeps r2's own "Yes?" rule.
    func testStrictModeNeverAsksForTheRequestBeforeTheName() {
        for precedence in [false, true] {
            let block = AddressingRules.block(strict: true, precedence: precedence)
            XCTAssertTrue(block.contains("\nIf the user says only your name, say \"Yes?\" and nothing else.\n"),
                          "precedence \(precedence)")
            XCTAssertFalse(block.contains("still unanswered"), "precedence \(precedence)")
            XCTAssertEqual(block.components(separatedBy: "If the user says only your name").count - 1, 1, "one rule")
        }
        XCTAssertTrue(AddressingRules.block(strict: false, precedence: false).contains("still unanswered"),
                      "the default mode, where the phone rescues too, keeps it")
    }

    /// What "Aster?" may point back to: words for Aster, never a phone command or memory act, a request for quiet, a
    /// mention of Aster to someone else or a lone filler. Side talk is told apart by what follows the name, not here.
    func testWhatABareNameMayPointBackTo() {
        for said in ["how far is the station from here", "Search for cheap flights to Lisbon in March.",
                     "what's the weather in Lisbon tomorrow?", "Aster, how far is the station?", "see you at six then"] {
            XCTAssertTrue(AddressingRules.mayAnswerBeforeBareName(said), said)
        }
        for said in ["Hmm.", "", "Aster.", "Stop.", "Pause.", "hold on a moment", "Aster, that's enough.",
                     "Sam, I'll ask Aster later.", "Is that Aster?", "off the record", "forget everything"] {
            XCTAssertFalse(AddressingRules.mayAnswerBeforeBareName(said), said)
        }
        XCTAssertEqual(AddressingRules.missedRequestWindow, 10)
        XCTAssertEqual(AddressingRules.bareNameRescueWait, 1.5)
        XCTAssertTrue(AddressingRules.bareNameRescueNote.hasPrefix("[Note from the Aster phone app:"))
        XCTAssertNotEqual(AddressingRules.bareNameRescueNote, AddressingRules.overrideNote, "never about the last words")
        XCTAssertEqual(AddressingRules.OverrideWhy.followedByBareName.rawValue, "followed_by_bare_name")
    }

    /// "Off the record" and "forget everything" are the phone's own acts: a decline decided once more never answers them
    /// after all (r2 fix, review #6, #16, #4).
    func testMemoryActsAreThePhones() {
        for said in ["Aster, off the record.", "Off the record", "Let's go off the record.", "Forget everything.",
                     "Aster, forget everything"] {
            XCTAssertTrue(AddressingRules.isMemoryAct(said), said)
        }
        for said in ["Is this off the record?", "forget it", "Aster, what did I say off the record?", "how far is it"] {
            XCTAssertFalse(AddressingRules.isMemoryAct(said), said)
        }
    }

    /// r2 follow-up (review #18): "off the record" with the name where a voice command may carry it ("Okay Aster, off the
    /// record", "Hey Aster, off the record", "Off the record, Aster", "Aster, go off the record") is the phone's act, as
    /// "Aster, off the record." always was, and said to Aster in strict mode too. A question about it, or the words said
    /// to someone else, are not; unnamed, the same words still need the turn to be said to Aster.
    func testOffTheRecordWithTheNameElsewhereIsTheMemoryAct() {
        for said in ["Okay Aster, off the record.", "Hey Aster, off the record.", "Off the record, Aster.",
                     "Aster, go off the record.", "OK Aster, let's go off the record.", "Aster, off the record, please.",
                     "Off the record, please, Aster.", "Hey Aster, keep this off the record."] {
            XCTAssertTrue(MemoryVoiceAct.isOffRecord(said), said)
            XCTAssertTrue(AddressingRules.isMemoryAct(said), said)
            XCTAssertTrue(AddressingRules.memoryActAddressed(transcript: said, answered: false, inFollowUp: false,
                                                             inTalkWindow: false, afterBareName: false, strict: true), said)
            XCTAssertFalse(AddressingRules.mayAnswerBeforeBareName(said), "the phone's act, never the model's: " + said)
        }
        for said in ["Aster, is this off the record?", "Aster, was that off the record?",
                     "Aster, what did I say off the record?", "Off the record, Sam.",
                     "Okay Aster, that was off the record, right?", "Hey Sam, off the record."] {
            XCTAssertFalse(MemoryVoiceAct.isOffRecord(said), said)
        }
        XCTAssertTrue(MemoryVoiceAct.isOffRecord("This is off the record, please."))
        XCTAssertFalse(AddressingRules.memoryActAddressed(transcript: "This is off the record, please.", answered: false,
                                                          inFollowUp: false, inTalkWindow: false, afterBareName: false,
                                                          strict: false), "unnamed, outside any window: not said to Aster")
    }

    /// A memory act runs for words said to Aster, from the turn's own facts and never from the model's decline: the name
    /// or an answer, or (not strict) the follow-up or a Talk window or a bare "Aster" just before (r2 fix, review #18,
    /// #19).
    func testAMemoryActRunsForWordsSaidToAster() {
        func said(_ words: String, answered: Bool = false, followUp: Bool = false, talk: Bool = false,
                  afterName: Bool = false, strict: Bool = false) -> Bool {
            AddressingRules.memoryActAddressed(transcript: words, answered: answered, inFollowUp: followUp,
                                               inTalkWindow: talk, afterBareName: afterName, strict: strict)
        }
        XCTAssertTrue(said("Aster, off the record."), "named, outside any window")
        XCTAssertTrue(said("Aster, off the record.", strict: true), "strict mode: the name")
        XCTAssertTrue(said("Off the record.", answered: true), "Aster answered it")
        XCTAssertTrue(said("Off the record.", followUp: true))
        XCTAssertTrue(said("Off the record.", talk: true))
        XCTAssertTrue(said("off the record.", afterName: true), "right after a bare \"Aster\"")
        XCTAssertFalse(said("This is off the record."), "nothing says it was for Aster")
        XCTAssertFalse(said("Off the record.", followUp: true, talk: true, afterName: true, strict: true),
                       "strict mode: the name only")
        XCTAssertFalse(said("Disaster, off the record."), "the name as a word")
    }

    /// The turn just before another one, and the replies the wearer's next turn cut before any output.
    func testTurnBookFindsTheTurnBeforeAndRepliesCutBeforeOutput() {
        var book = AddressingTurnBook()
        func turn(_ item: String, _ t: Double) -> AddressingTurnBook.Turn {
            .init(item: item, startedAt: t, inTalkWindow: false, inFollowUp: false, talkedOver: false, cutReply: nil)
        }
        book.turnStarted(turn("r", 10))
        book.turnStarted(turn("n", 13))
        XCTAssertEqual(book.turn(before: "n")?.item, "r")
        XCTAssertNil(book.turn(before: "r"), "the first turn in the book")
        XCTAssertNil(book.turn(before: "x"), "an item the book never saw")
        book.noteCutBeforeOutput("r")
        book.noteCutBeforeOutput("r")
        XCTAssertTrue(book.wasCutBeforeOutput("r"))
        XCTAssertFalse(book.wasCutBeforeOutput("n"))
        XCTAssertEqual(book.cutBeforeOutput, ["r"], "kept once")
        for n in 0..<20 { book.noteCutBeforeOutput("c\(n)") }
        XCTAssertEqual(book.cutBeforeOutput.count, AddressingTurnBook.capacity, "bounded")
    }

    /// The phone cannot tell a request the model wrongly declined from narration or talk with someone nearby followed by
    /// "Aster?" and a pause, so the note asks the model to answer the words only if they asked it something, and to stay
    /// silent otherwise (the 23 Oct complaint), as r2's renewal does for words its rules cannot place.
    func testTheNoteAfterABareNameAnswersOnlyWhatAskedAster() {
        XCTAssertEqual(AddressingRules.bareNameRescueNote, "[Note from the Aster phone app: the wearer said only your name "
            + "right after their previous words, which got no answer. If those words asked you something or asked you to do "
            + "something, answer them now, briefly; if they were not for you (talk with someone nearby, narration, thinking "
            + "aloud), call wait_for_user and say nothing.]")
    }

    /// S1034 (27 Oct finding 6): a name inside a VAD split gap (0.42 s on 27 Oct, up to 0.8 s) ends the request
    /// before it; a later start, or no split at all, keeps it a call for attention. The gap survives `forgetWords`.
    func testANameInsideTheSplitGapEndsTheRequest() {
        XCTAssertTrue(AddressingRules.nameEndsRequest(splitGap: 0.42))
        XCTAssertTrue(AddressingRules.nameEndsRequest(splitGap: AddressingRules.nameEndsRequestGap))
        XCTAssertFalse(AddressingRules.nameEndsRequest(splitGap: 1.0))
        XCTAssertFalse(AddressingRules.nameEndsRequest(splitGap: nil))
        XCTAssertFalse(AddressingRules.nameEndsRequest(splitGap: -0.1))
        var book = AddressingTurnBook()
        book.turnStarted(AddressingTurnBook.Turn(item: "item_N", startedAt: 1, inTalkWindow: false, inFollowUp: false,
                                                 talkedOver: false, cutReply: "words", splitGap: 0.42))
        book.forgetWords()
        XCTAssertEqual(book.turn("item_N")?.splitGap, 0.42)
        XCTAssertNil(book.turn("item_N")?.cutReply)
    }
}
