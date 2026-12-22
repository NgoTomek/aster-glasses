// Cloud bridge P3 (docs/wave2/cloud-bridge-design.md §1.1-§1.4, §1.9, §5.5; crits B3, B6, B14, S14, S15, S25, X; wave-2
// build plan step P3): the words and cards a machine job puts on the lens. L1 shows "Starting · <label>", then the step;
// the machine's question is an app answer card that always keeps its question row; every confirm rail is Decline
// first, and a delete gets no lens card; the result card never cuts its hero; L6-L8 use the existing copy and rails;
// machine text passes the card text guard first. Synthetic data only (the shared Fixtures/hands-wire-v1.json and
// made-up values): nothing here has run on the glasses.

import XCTest

final class HandsLensCopyTests: XCTestCase {
    private var savedTable = LensWidthTable.conservative

    override func setUp() {
        super.setUp()
        // The plate fits its meta rows with the active table; these tests pin the conservative one.
        savedTable = LensWidthTable.current
        LensWidthTable.current = .conservative
    }

    override func tearDown() {
        LensWidthTable.current = savedTable
        super.tearDown()
    }

    // MARK: Helpers

    static let london = HandsLensClock(timeZone: TimeZone(identifier: "Europe/London")!, uses24Hour: true,
                                       locale: Locale(identifier: "en_GB"))
    static let table = LensWidthTable.conservative
    static let base = HandsWireTests.iso("2026-10-24T08:12:00.000Z")

    static func job(label: String = "Flights WAW", understood: String = "LON → WAW · Mon 2 Nov · direct",
                    state: HandsJobState = .running) -> HandsJob {
        HandsJob(jobId: "j_3f9a2c7b1d4e5f60", no: 1, state: state, kind: .prices, label: label, understood: understood,
                 createdAt: base, startedAt: base, limits: HandsKindLimits.of(.prices).limits)
    }

    static func payload(_ seq: Int) throws -> HandsUpPayload {
        try HandsWireTests.up(try HandsWireTests.loadFixture(), seq: seq).payload
    }

    static func question(_ seq: Int) throws -> HandsQuestion {
        guard case .question(let question) = try payload(seq) else { throw Missing(seq: seq) }
        return question
    }

    static func confirm(_ seq: Int) throws -> HandsConfirm {
        guard case .confirm(let confirm) = try payload(seq) else { throw Missing(seq: seq) }
        return confirm
    }

    static func result(_ seq: Int) throws -> HandsResult {
        guard case .result(let result) = try payload(seq) else { throw Missing(seq: seq) }
        return result
    }

    struct Missing: Error { let seq: Int }

    /// Every word the v1 plate draws for the card, fitted with the active (conservative) table.
    static func strings(_ card: HandsCard?) -> [String] {
        guard let card else { return [] }
        return LensPlateLayout.strings(for: card.content)
    }

    static func lines(_ card: HandsCard?) -> [String] {
        guard case .answer(_, let lines, _)? = card?.content else { return [] }
        return lines
    }

    static func provenance(_ card: HandsCard?) -> LensProvenance? {
        switch card?.content {
        case .answer(_, _, let prov)?: return prov
        case .fact(_, _, let prov, _)?: return prov
        default: return nil
        }
    }

    static func confirmBody(verb: HandsConfirmVerb, title: String = "", target: String, recipients: [String] = [],
                            preview: String, risk: HandsRisk) -> HandsConfirm {
        HandsConfirm(ref: "c_2d9e4b71f0a6", verb: verb, title: title, target: target, recipients: recipients,
                     preview: preview, risk: risk, source: "ask_user",
                     expiresAt: HandsWireTests.iso("2026-10-24T08:22:09.200Z"))
    }

    static func result(hero: String = "£84", label: String = "Ryanair · Mon 2 Nov 07:10 STN",
                       rows: [HandsResultRow] = [], sources: [HandsSource] = [],
                       confidence: HandsConfidence = .checked) -> HandsResult {
        HandsResult(hero: hero, label: label, rows: rows, summary: "", sources: sources,
                    checkedAt: HandsWireTests.iso("2026-10-24T08:12:37.900Z"), confidence: confidence, isPrivate: false,
                    stoppedAt: nil)
    }

    // MARK: L1 progress

    func testProgressSlotWords() throws {
        var job = Self.job()
        var slot = HandsLensCopy.progressSlot(job, taskId: "job:j_3f9a2c7b1d4e5f60", since: 12)
        XCTAssertEqual(slot.label, "Starting · Flights WAW", "L1 starts with the label")
        XCTAssertEqual(slot.bannerText, "Starting · Flights WAW")
        XCTAssertEqual(slot.taskId, "job:j_3f9a2c7b1d4e5f60")
        XCTAssertEqual(slot.lane, .research)
        XCTAssertEqual(slot.taskLabel, "Flights WAW")
        XCTAssertEqual(slot.since, 12)
        XCTAssertFalse(slot.hidden)
        XCTAssertFalse(slot.bannerShown)
        XCTAssertNil(slot.phase)
        // At most 2 understood fragments of 28 until a found line arrives; a separator never ends or starts one.
        XCTAssertEqual(slot.partialRows, [VisualRow(label: "LON → WAW · Mon 2 Nov"), VisualRow(label: "direct")])
        XCTAssertEqual(slot.soFar, [])
        XCTAssertTrue(slot.partialRows.allSatisfy { LensText.visibleLength($0.label) <= 28 && $0.value.isEmpty })

        job.understood = "Cheapest direct flight · London to Warsaw · Mon 2 Nov · one adult with a cabin bag"
        slot = HandsLensCopy.progressSlot(job, taskId: "t", since: 0)
        XCTAssertEqual(slot.partialRows.map(\.label), ["Cheapest direct flight", "London to Warsaw · Mon 2 Nov"])

        // A label too long for "Starting · <label>" in 24 keeps its leading words.
        job.label = "Gym prices Islington"
        XCTAssertEqual(HandsLensCopy.progressSlot(job, taskId: "t", since: 0).label, "Starting · Gym prices")
        job.label = "Flights WAW"

        // Then the step, fitted to ProgressCopy.limit (24) at a word.
        job.lastStep = "Google Flights · opening search"
        slot = HandsLensCopy.progressSlot(job, taskId: "t", since: 0)
        XCTAssertEqual(slot.label, "Google Flights · opening")
        XCTAssertLessThanOrEqual(LensText.visibleLength(slot.label ?? ""), ProgressCopy.limit)
        job.lastStep = "Comparing fares"
        XCTAssertEqual(HandsLensCopy.progressSlot(job, taskId: "t", since: 0).label, "Comparing fares")
        // A step with no word that fits (or one the card guard refuses) says what the job is doing, never a cut word.
        job.lastStep = "Supercalifragilisticexpialidocious"
        XCTAssertEqual(HandsLensCopy.progressSlot(job, taskId: "t", since: 0).label, "Working · Flights WAW")
        job.lastStep = "Google\u{202E}sthgilF"
        XCTAssertEqual(HandsLensCopy.progressSlot(job, taskId: "t", since: 0).label, "Working · Flights WAW")

        // A found line arrives: "So far" plus at most 2 found lines of 26 (the newest two), and no fragments.
        job.lastStep = "Google Flights · reading fares"
        job.found = ["£84 Ryanair 07:10 STN"]
        slot = HandsLensCopy.progressSlot(job, taskId: "t", since: 0)
        XCTAssertEqual(slot.soFar, ["£84 Ryanair 07:10 STN"])
        XCTAssertEqual(slot.partialRows, [], "the fragments give way to the found lines")
        XCTAssertEqual(ProgressCopy.soFarHeading, "So far", "the v1 and v2 progress screens head the found lines with it")
        job.found = ["£84 Ryanair 07:10 STN", "£91 easyJet 9:40 LGW", "£99 Ryanair 18:25 return trip from STN"]
        slot = HandsLensCopy.progressSlot(job, taskId: "t", since: 0)
        XCTAssertEqual(slot.soFar, ["£91 easyJet 9:40 LGW", "£99 Ryanair 18:25 return…"])
        XCTAssertTrue(slot.soFar.allSatisfy { LensText.visibleLength($0) <= LensBudget.line })
        // A found line whose number would be cut away is left out; a refused one too.
        job.found = ["Cheapest so far is the 07:10 at £84", "Gat\u{200B}wick £91"]
        XCTAssertEqual(HandsLensCopy.progressSlot(job, taskId: "t", since: 0).soFar, [])
    }

    // MARK: L2 task-line tail

    func testPanelTailPriority() {
        let now = Self.base.addingTimeInterval(150)
        var job = Self.job()
        XCTAssertEqual(HandsLensCopy.panelTail(job, now: now), "2m", "nothing else to say: the elapsed time")
        XCTAssertNil(HandsLensCopy.panelTail(job, now: Self.base.addingTimeInterval(30)), "nothing under a minute")
        job.lastStep = "Google Flights · reading fares"
        XCTAssertEqual(HandsLensCopy.panelTail(job, now: now), "Google Flights", "the step's site")
        job.found = ["Pret 0.4 mi"]
        XCTAssertEqual(HandsLensCopy.panelTail(job, now: now), "Google Flights", "a found line without a price")
        job.found = ["£91 easyJet 9:40 LGW", "£84 Ryanair 07:10 STN"]
        XCTAssertEqual(HandsLensCopy.panelTail(job, now: now), "£84 so far", "the newest found price")
        job.state = .stalled
        XCTAssertEqual(HandsLensCopy.panelTail(job, now: now), "offline")
        job.state = .needsYou
        job.pending = HandsPending(item: .question(HandsQuestion(ref: "q_8c41d2e9a7b3", header: "", question: "Which?",
                                                                 options: ["Any", "Heathrow"], multi: false,
                                                                 other: true, expiresAt: nil)), decided: false)
        XCTAssertEqual(HandsLensCopy.panelTail(job, now: now), "needs you")
        job.pending?.decided = true
        job.state = .running
        XCTAssertEqual(HandsLensCopy.panelTail(job, now: now), "£84 so far", "a decided item no longer needs him")
        job.state = .stopping
        XCTAssertEqual(HandsLensCopy.panelTail(job, now: now), "stopping")
        job.state = .cancelling
        XCTAssertEqual(HandsLensCopy.panelTail(job, now: now), "cancelling")

        var queued = Self.job(state: .queued)
        XCTAssertEqual(HandsLensCopy.panelTail(queued, now: now), "waiting")
        queued.state = .running
        queued.waitingForSlot = true
        XCTAssertEqual(HandsLensCopy.panelTail(queued, now: now), "waiting")

        for closed in [HandsJobState.done, .failed, .cancelled, .stopped] {
            job.state = closed
            XCTAssertNil(HandsLensCopy.panelTail(job, now: now), "\(closed): the board's own words")
        }

        // The tail fits the panel line's room after the title: title + " · " + tail <= 34.
        var long = Self.job(label: "Gym prices Islington")
        long.lastStep = "Google Flights · reading fares"
        let tail = HandsLensCopy.panelTail(long, now: now, title: long.label)
        XCTAssertEqual(tail, "Google")
        XCTAssertLessThanOrEqual(LensText.visibleLength(long.label + " · " + (tail ?? "")), TaskLimits.lineMaxCharacters)
        for title in ["Flights WAW", "Gym prices Islington", "A twenty char label!"] {
            for found in [[], ["£1,234,567 at the airport"]] {
                var j = Self.job(label: title)
                j.lastStep = "Comparing a very long list · of fares"
                j.found = found
                if let t = HandsLensCopy.panelTail(j, now: now, title: title) {
                    XCTAssertLessThanOrEqual(LensText.visibleLength(t), HandsLensCopy.tailLimit)
                    XCTAssertLessThanOrEqual(LensText.visibleLength(title + " · " + t), TaskLimits.lineMaxCharacters)
                }
            }
        }
    }

    // MARK: L3 the machine's question (crit B14)

    func testMachineQuestionCardAlwaysShowsQuestion() throws {
        var question = try Self.question(3)
        question.options = ["Any", "Heathrow only", "Not Luton"]   // 3 options, a long option 2
        let card = try XCTUnwrap(HandsLensCopy.questionCard(question))
        XCTAssertEqual(card.kind, .question)
        XCTAssertTrue(card.isDecision)
        XCTAssertNil(card.visual)
        // "Which London airports are OK?" is 5 words but longer than a hero line: the header plus "?".
        XCTAssertEqual(Self.strings(card), ["Airports?", "1 · Any", "2 · Heathrow only", "Say 3 for the other"])
        guard case .answer = card.content else { return XCTFail("the machine's question is an app answer card") }
        XCTAssertEqual(card.primary, .choiceA)
        XCTAssertEqual(card.secondary, .choiceB)
        // On a non-choices frame the renderer labels the buttons from LensCopy: "1" and "2".
        let frame = LensFrames.card(id: "hands:q", card.content, rail: LensRail(.listening, primary: card.primary,
                                                                                 secondary: card.secondary))
        XCTAssertEqual(LensChoices.buttonLabels(for: frame), [:])
        XCTAssertEqual(LensChoices.label(.choiceA, in: frame), "1")
        XCTAssertEqual(LensChoices.label(.choiceB, in: frame), "2")
        XCTAssertNil(LensChoices.pick(0, in: card.content), "choicePick reads only .choices: the coordinator maps the pinch")
        // LensChoices is untouched: its own card for the same options still drops the prompt, which is why the machine's
        // question never uses it (nobody speaks the question while the lens is up).
        let choices = LensPlateLayout.strings(for: .choices(prompt: "Airports?", options: question.options, page: 0))
        XCTAssertFalse(choices.contains("Airports?"))
        XCTAssertEqual(choices, ["2 · Heathrow only", "3 · Not Luton", "Say 3 for the other"])

        // The fixture's 4 options; a short question is shown as asked; with only 2 options there is no hint.
        let four = try XCTUnwrap(HandsLensCopy.questionCard(try Self.question(3)))
        XCTAssertEqual(Self.strings(four), ["Airports?", "1 · Any", "2 · Heathrow only", "Say 3 or 4 for the others"])
        question.question = "Which airport is OK?"
        question.options = ["Any", "Heathrow only"]
        XCTAssertEqual(Self.strings(HandsLensCopy.questionCard(question)), ["Which airport is OK?", "1 · Any", "2 · Heathrow only"])
        question.question = "Is it a go or no?"   // fits 20 characters, but a prompt is 5 words or fewer
        XCTAssertEqual(Self.strings(HandsLensCopy.questionCard(question)).first, "Airports?")
        question.question = "Which of the London airports should I check?"
        question.header = ""
        XCTAssertEqual(Self.strings(HandsLensCopy.questionCard(question)).first, "Your machine asks")
        question.header = "Pick one:"
        XCTAssertEqual(Self.strings(HandsLensCopy.questionCard(question)).first, "Pick one?")

        // An option is cut at a word to 20; one that cannot be cut at a word sends the question to the phone.
        question.options = ["Any London airport at all", "Heathrow only"]
        XCTAssertEqual(Self.lines(HandsLensCopy.questionCard(question)), ["1 · Any London airport…", "2 · Heathrow only"])
        XCTAssertTrue(Self.lines(HandsLensCopy.questionCard(question)).allSatisfy {
            LensText.visibleLength($0) <= LensChoices.optionLimit + 4
        })
        question.options = ["Supercalifragilisticexpialidocious", "Heathrow only"]
        XCTAssertNil(HandsLensCopy.questionCard(question))
        question.options = ["Gates 1 to 5 then gate 12 only", "Heathrow only"]
        XCTAssertNil(HandsLensCopy.questionCard(question), "a cut that would lose a number is no card")
        question.options = ["", "Heathrow only"]
        XCTAssertNil(HandsLensCopy.questionCard(question), "an option cut to nothing keeps its place: no card")

        // B12: a free-text question (0 or 1 options) is never a choice card.
        XCTAssertNil(HandsLensCopy.questionCard(try Self.question(23)))
        XCTAssertNil(HandsLensCopy.questionCard(try Self.question(29)))
    }

    // MARK: L4 OK to send (crits B3, S14, X)

    func testConfirmRailAlwaysDeclineFirst() throws {
        let send = try Self.confirm(11)
        let heard = ["Email Sam that I'm running ten minutes late"]
        for words in [heard, [], ["text my brother I'm late"]] {
            let card = try XCTUnwrap(HandsLensCopy.confirmCard(send, heard: words, clock: Self.london, table: Self.table))
            XCTAssertEqual(card.kind, .confirm)
            XCTAssertTrue(card.isDecision)
            XCTAssertEqual(card.primary, .decline, "Decline is always focused (B3)")
            XCTAssertEqual(card.secondary, .approve)
            // The target carries its disambiguator (S14).
            XCTAssertEqual(Self.lines(card), ["To Sam Patel · gmail.com", "\"Running 10 min late, sorry!\""])
        }
        let known = try XCTUnwrap(HandsLensCopy.confirmCard(send, heard: heard, clock: Self.london, table: Self.table))
        XCTAssertEqual(Self.strings(known), ["Send email?", "To Sam Patel · gmail.com", "\"Running 10 min late, sorry!\"",
                                             "Your machine · until 09:22"])
        // A recipient he did not name: a visible "New recipient" line instead of any focus change.
        let unknown = try XCTUnwrap(HandsLensCopy.confirmCard(send, heard: ["text my brother I'm late"], clock: Self.london,
                                                               table: Self.table))
        XCTAssertEqual(Self.strings(unknown), ["Send email?", "To Sam Patel · gmail.com", "\"Running 10 min late, sorry!\"",
                                               "New recipient"])
        XCTAssertEqual(Self.provenance(unknown)?.glyph, .exclamationCircle)
        XCTAssertEqual(Self.provenance(try XCTUnwrap(HandsLensCopy.confirmCard(send, heard: [], clock: Self.london,
                                                                               table: Self.table)))?.text,
                       "New recipient", "no heard words: new")
        // With room on the meta row (the v0 table), the deadline joins the line.
        XCTAssertEqual(Self.provenance(HandsLensCopy.confirmCard(send, heard: heard, clock: Self.london, table: .v0))?.text,
                       "From your machine · until 09:22")
        XCTAssertEqual(Self.provenance(HandsLensCopy.confirmCard(send, heard: [], clock: Self.london, table: .v0))?.text,
                       "New recipient · until 09:22")
        // Every recipient must be heard; any one of a name's words counts; case and accents are ignored.
        var two = send
        two.recipients = ["Sam Patel", "José Ruiz"]
        XCTAssertFalse(HandsLensCopy.recipientHeard(two, heard: heard))
        XCTAssertTrue(HandsLensCopy.recipientHeard(two, heard: ["email sam and jose"]))
        var noNames = send
        noNames.recipients = []
        XCTAssertTrue(HandsLensCopy.recipientHeard(noNames, heard: heard), "no recipients: the target's name is checked")

        // Post and allow are Decline first too; only a send asks about a new recipient.
        let post = try XCTUnwrap(HandsLensCopy.confirmCard(try Self.confirm(15), heard: [], clock: Self.london,
                                                            table: Self.table))
        XCTAssertEqual([post.primary, post.secondary], [.decline, .approve])
        XCTAssertEqual(Self.strings(post), ["Post publicly?", "To Google Maps", "\"Great flat white, friendly staff.\"",
                                            "Your machine · until 09:42"])
        let allowBody = Self.confirmBody(verb: .allow, title: "Allow this?", target: "Ticket site plugin",
                                         preview: "Open a new browser profile", risk: .other)
        let allow = try XCTUnwrap(HandsLensCopy.confirmCard(allowBody, heard: [], clock: Self.london, table: Self.table))
        XCTAssertEqual([allow.primary, allow.secondary], [.decline, .approve])
        XCTAssertEqual(Self.lines(allow), ["Ticket site plugin", "\"Open a new browser profile\""])
        // A title that does not fit the hero line gives way to the verb's own words.
        let longTitle = Self.confirmBody(verb: .send, title: "Send this email to Sam?", target: "Sam Patel · gmail.com",
                                         recipients: ["Sam Patel"], preview: "Late", risk: .external)
        XCTAssertEqual(Self.strings(HandsLensCopy.confirmCard(longTitle, heard: heard, clock: Self.london, table: Self.table)).first,
                       "Send this?")
    }

    func testDeleteOrDestructiveConfirmHasNoLensCard() throws {
        // X cut: no lens delete card; the item goes to the phone.
        XCTAssertNil(HandsLensCopy.confirmCard(try Self.confirm(19), heard: [], clock: Self.london, table: Self.table))
        for verb in [HandsConfirmVerb.send, .post, .allow] {
            let destructive = Self.confirmBody(verb: verb, title: "Do it?", target: "Promotions", preview: "3 emails",
                                               risk: .destructive)
            XCTAssertNil(HandsLensCopy.confirmCard(destructive, heard: [], clock: Self.london, table: Self.table), "\(verb)")
            XCTAssertNil(HandsLensCopy.undoCard(destructive, seconds: 10), "\(verb)")
        }
        let delete = Self.confirmBody(verb: .delete, title: "Delete 3 emails?", target: "Promotions · 3 emails",
                                      preview: "3 shop emails", risk: .other)
        XCTAssertNil(HandsLensCopy.confirmCard(delete, heard: [], clock: Self.london, table: Self.table))
        XCTAssertNil(HandsLensCopy.undoCard(delete, seconds: 10))
    }

    // MARK: L4b undo and L9 notes

    func testUndoCardAndNotes() throws {
        let send = try XCTUnwrap(HandsLensCopy.undoCard(try Self.confirm(11), seconds: 10))
        XCTAssertEqual(send.kind, .undo)
        XCTAssertTrue(send.isDecision)
        XCTAssertEqual(Self.strings(send), ["Sending in 10 s", "To Sam Patel · gmail.com"])
        XCTAssertEqual(send.primary, .cancel)
        XCTAssertNil(send.secondary, "Cancel alone, focused")
        XCTAssertEqual(Self.strings(HandsLensCopy.undoCard(try Self.confirm(11), seconds: 4)).first, "Sending in 4 s")
        XCTAssertEqual(Self.strings(HandsLensCopy.undoCard(try Self.confirm(15), seconds: 10)),
                       ["Posting in 10 s", "To Google Maps"])
        XCTAssertNil(HandsLensCopy.undoCard(try Self.confirm(33), seconds: 10), "an allow has no undo window")
        XCTAssertNil(HandsLensCopy.undoCard(try Self.confirm(11), seconds: 0), "0 s approves at once")

        XCTAssertEqual(HandsLensNote.sent.text, "Sent to your machine")
        XCTAssertEqual(HandsLensNote.declined.text, "Declined")
        XCTAssertEqual(HandsLensNote.alreadyAnswered.text, "Already answered")
        XCTAssertEqual(HandsLensNote.expired.text, "That question expired")
        XCTAssertEqual(HandsLensNote.cancelled(label: "Flights WAW").text, "Cancelled · Flights WAW")
        XCTAssertEqual(HandsLensNote.cancelled(label: "").text, "Cancelled")
        for note in [HandsLensNote.sent, .declined, .alreadyAnswered, .expired, .cancelled(label: "A twenty char label!")] {
            XCTAssertLessThanOrEqual(LensText.visibleLength(note.text), LensBudget.meta)
        }
    }

    /// Crit S8 (P8c): with no card up, a decision's note shows as the job's task-line tail instead, in at most 16.
    func testNoteTailFitsTheTaskLine() {
        XCTAssertEqual(HandsLensNote.sent.tail, "Sent")
        XCTAssertEqual(HandsLensNote.declined.tail, "Declined")
        XCTAssertEqual(HandsLensNote.alreadyAnswered.tail, "Already answered")
        XCTAssertEqual(HandsLensNote.expired.tail, "Question expired")
        XCTAssertEqual(HandsLensNote.cancelled(label: "Flights WAW").tail, "Cancelled")
        for note in [HandsLensNote.sent, .declined, .alreadyAnswered, .expired, .cancelled(label: "A twenty char label!")] {
            XCTAssertLessThanOrEqual(LensText.visibleLength(note.tail), TaskLimits.jobDetailMaxCharacters)
        }
    }

    // MARK: L5 result

    func testResultCardHeroRowsProvenance() throws {
        let flights = try XCTUnwrap(HandsLensCopy.resultCard(try Self.result(8), clock: Self.london, table: Self.table))
        XCTAssertEqual(flights.kind, .result)
        XCTAssertFalse(flights.isDecision)
        XCTAssertEqual(flights.visual, .fact)
        XCTAssertEqual([flights.primary, flights.secondary], [.done, .sources])
        guard case .answer(let hero, let lines, let prov?) = flights.content else { return XCTFail("rows: an answer card") }
        XCTAssertEqual(hero, "£84")
        XCTAssertEqual(lines, ["Ryanair · Mon 2 Nov 07:10…", "easyJet 9:40 LGW · £91", "Ryanair 18:25 · £99"])
        XCTAssertEqual(prov.text, "Google Flights · 09:12")
        XCTAssertEqual(prov.glyph, .globeWesternHemisphere, "a web source (drawn as plain text)")
        XCTAssertFalse(prov.isMemoryDisclosure)
        XCTAssertEqual(Self.strings(flights), ["£84", "Ryanair · Mon 2 Nov 07:10…", "easyJet 9:40 LGW · £91",
                                               "Google Flights · 09:12"], "v1 shows 2 lines, v2 all 3")
        XCTAssertTrue(lines.allSatisfy { LensText.visibleLength($0) <= LensBudget.line })

        // No rows: a fact card. No source: "Your machine" and no Sources button.
        let sent = try XCTUnwrap(HandsLensCopy.resultCard(try Self.result(13), clock: Self.london, table: Self.table))
        XCTAssertEqual(sent.content, .fact(value: "Sent", label: "Email to Sam Patel",
                                           provenance: LensProvenance(glyph: .checkmarkCircle, text: "Your machine · 09:20",
                                                                      isMemoryDisclosure: false), image: nil))
        XCTAssertEqual([sent.primary], [.done])
        XCTAssertNil(sent.secondary)

        // An estimate keeps " · estimate" whole; the source name gives way first.
        let gyms = try XCTUnwrap(HandsLensCopy.resultCard(try Self.result(27), clock: Self.london, table: Self.table))
        XCTAssertEqual(Self.strings(gyms), ["£24", "Cheapest gym near…", "Second gym · £27", "Machine · 11:01 · estimate"])
        var web = try Self.result(8)
        web.confidence = .estimate
        XCTAssertEqual(Self.provenance(HandsLensCopy.resultCard(web, clock: Self.london, table: Self.table))?.text,
                       "Google · 09:12 · estimate")
        XCTAssertEqual(Self.provenance(HandsLensCopy.resultCard(web, clock: Self.london, table: .v0))?.text,
                       "Google Flights · 09:12 · estimate")
        // Unsure: "Unconfirmed · 09:14"-style, never the source.
        web.confidence = .unsure
        let unsure = try XCTUnwrap(HandsLensCopy.resultCard(web, clock: Self.london, table: Self.table))
        XCTAssertEqual(Self.provenance(unsure), LensProvenance(glyph: .iCircle, text: "Unconfirmed · 09:12",
                                                               isMemoryDisclosure: false))
        // A source name is at most 20, cut at a word, else the registrable domain.
        let longName = Self.result(sources: [HandsSource(name: "Google Flights Explore Europe",
                                                         url: URL(string: "https://www.google.com/travel/flights")!)])
        XCTAssertEqual(Self.provenance(HandsLensCopy.resultCard(longName, clock: Self.london, table: .v0))?.text,
                       "Google Flights · 09:12")
        let oneWord = Self.result(sources: [HandsSource(name: "Supercalifragilisticexpialidocious",
                                                        url: URL(string: "https://fares.skyscanner.net/x")!)])
        XCTAssertEqual(Self.provenance(HandsLensCopy.resultCard(oneWord, clock: Self.london, table: .v0))?.text,
                       "skyscanner.net · 09:12")
        // A 12-hour phone.
        let twelve = HandsLensClock(timeZone: TimeZone(identifier: "Europe/London")!, uses24Hour: false,
                                    locale: Locale(identifier: "en_US_POSIX"))
        XCTAssertEqual(Self.provenance(HandsLensCopy.resultCard(try Self.result(8), clock: twelve, table: Self.table))?.text,
                       "Google Flights · 9:12 AM")

        // The hero (at most 14) is never cut: a longer one, or none, is no card.
        XCTAssertNotNil(HandsLensCopy.resultCard(Self.result(hero: "£1,234,567.890"), clock: Self.london, table: Self.table))
        XCTAssertNil(HandsLensCopy.resultCard(Self.result(hero: "£1,234,567.8901"), clock: Self.london, table: Self.table))
        XCTAssertNil(HandsLensCopy.resultCard(Self.result(hero: ""), clock: Self.london, table: Self.table))

        // Rows read "label · value": the label is cut at a word, the value never; a row that cannot fit is left out.
        let rows = Self.result(rows: [HandsResultRow(label: "Return flight via Dub", value: "£1,234,567"),
                                      HandsResultRow(label: "Fare", value: "£12,345,678.90"),
                                      HandsResultRow(label: "Gate 12 then 34", value: "£1,234,567"),
                                      HandsResultRow(label: "", value: "£91"),
                                      HandsResultRow(label: "easyJet 9:40 LGW", value: "£91"),
                                      HandsResultRow(label: "Ryanair 18:25", value: "£99")])
        XCTAssertEqual(Self.lines(HandsLensCopy.resultCard(rows, clock: Self.london, table: Self.table)),
                       ["Ryanair · Mon 2 Nov 07:10…", "Return… · £1,234,567", "easyJet 9:40 LGW · £91"])
        // A label whose number would be cut away is no label line.
        let numbered = Self.result(label: "Cheapest fare from Stansted on Mon 2 Nov",
                                   rows: [HandsResultRow(label: "Next", value: "£91")])
        XCTAssertEqual(Self.lines(HandsLensCopy.resultCard(numbered, clock: Self.london, table: Self.table)), ["Next · £91"])

        // No URL on the lens.
        for card in [flights, sent, gyms, unsure] {
            XCTAssertFalse(Self.strings(card).contains { $0.contains("://") || $0.lowercased().contains("www.") }, card.text)
        }
    }

    // MARK: L6 failed, L7 stopped, L8 offline

    func testFailedOfflineStoppedCopy() throws {
        // L6: exclamationTriangle (never exclamationCircle, which gets the mic-lost rail) and LensCopy's Retry label.
        var failed = Self.job(label: "Flights BIO", state: .failed)
        failed.error = HandsJobError(code: "blocked", text: "Skyscanner blocked the machine")
        let card = try XCTUnwrap(HandsLensCopy.failedCard(failed))
        XCTAssertEqual(card.kind, .failed)
        XCTAssertEqual(card.content, .problem(glyph: .exclamationTriangle, fact: "Flights BIO failed",
                                              wayOut: "Skyscanner blocked the machine"))
        XCTAssertEqual([card.primary, card.secondary], [.tryAgain, .done])
        XCTAssertEqual(LensChoices.label(card.primary, in: LensFrames.card(id: "hands:f", card.content,
                                                                           rail: LensRail(.listening, primary: card.primary,
                                                                                          secondary: card.secondary))),
                       "Retry")
        var short = Self.job(label: "Gym", state: .failed)
        short.error = HandsJobError(code: "machine_offline", text: "")
        XCTAssertEqual(HandsLensCopy.failedCard(short)?.content,
                       .problem(glyph: .exclamationTriangle, fact: "Gym couldn't finish", wayOut: "Your machine was offline"))
        var long = Self.job(label: "Gym prices Islington", state: .failed)
        long.error = HandsJobError(code: "timeout", text: "Your machine was offline for 6 hours, so the job never started.")
        XCTAssertEqual(HandsLensCopy.failedCard(long)?.content,
                       .problem(glyph: .exclamationTriangle, fact: "Couldn't finish", wayOut: "Your machine was offline for 6…"))
        long.error = HandsJobError(code: "lost", text: "Gate\u{202E}way")
        XCTAssertEqual(Self.strings(HandsLensCopy.failedCard(long)).last, "Lost in a machine restart",
                       "refused text gives way to the code's words")
        // Crit S15: lost after an approved send: Interrupted, and no Retry; no Retry after any approved act.
        var lost = Self.job(state: .failed)
        lost.error = HandsJobError(code: "lost", text: "")
        lost.approvedAct = true
        let interrupted = try XCTUnwrap(HandsLensCopy.failedCard(lost))
        XCTAssertEqual(interrupted.content, .problem(glyph: .exclamationTriangle, fact: "Flights WAW failed",
                                                     wayOut: "Interrupted · check first"))
        XCTAssertEqual(interrupted.primary, .done)
        XCTAssertNil(interrupted.secondary)
        lost.error = HandsJobError(code: "timeout", text: "")
        XCTAssertEqual(HandsLensCopy.failedCard(lost)?.primary, .done)
        XCTAssertNil(HandsLensCopy.failedCard(lost)?.secondary)
        XCTAssertNil(HandsLensCopy.failedCard(Self.job()), "only a failed job")

        // L8: an explicit Done rail (the catalogue's rail for a problem card would offer Retry).
        let seen = HandsMachine(state: .offline, bridgeId: "b_6a1c9e3f0d27", name: "aster-machine", runtime: "openclaw",
                                version: "1.0.0", runtimeVersion: "2026.10.6", gateway: .unknown, admin: true, update: .ok,
                                updateAt: nil, lastSeen: HandsWireTests.iso("2026-10-24T08:20:00.000Z"))
        let offline = HandsLensCopy.offlineCard(machine: seen, clock: Self.london)
        XCTAssertEqual(offline.kind, .offline)
        XCTAssertEqual(offline.content, .problem(glyph: .exclamationTriangle, fact: "Machine offline",
                                                 wayOut: "Since 09:20 · checking the web"))
        XCTAssertEqual(offline.primary, .done)
        XCTAssertNil(offline.secondary)
        XCTAssertEqual(LensFrames.restingRail(for: offline.content, hasSources: false).primary, .tryAgain)
        XCTAssertEqual(LensFrames.card(id: "hands:o", offline.content, rail: LensRail(.listening, primary: .done)).cls,
                       .content, "never a mic-truth frame")
        XCTAssertEqual(HandsLensCopy.offlineCard(machine: nil, clock: Self.london).content,
                       .problem(glyph: .exclamationTriangle, fact: "Machine offline", wayOut: "Checking the web instead"))

        // L7 (B6): "Stopping…" until the bridge's ack, then its counts; "Stop sent · machine not answering" after 10 s.
        let asked = Self.base
        let stopping = HandsLensCopy.stoppedCard(ack: nil, requestedAt: asked, now: asked.addingTimeInterval(9.9),
                                                 stoppedJobs: 2, approvedActs: 0)
        XCTAssertEqual(stopping.kind, .stopped)
        XCTAssertEqual(Self.strings(stopping), ["Stopping…"])
        XCTAssertEqual([stopping.primary], [.done])
        XCTAssertNil(stopping.secondary)
        XCTAssertEqual(CardText.lines(of: HandsLensCopy.stoppedCard(ack: nil, requestedAt: asked, now: asked.addingTimeInterval(10),
                                                                    stoppedJobs: 2, approvedActs: 0).content)
                        .joined(separator: " · "), "Stop sent · Machine not answering")
        let ack = HandsHaltNotice(at: asked.addingTimeInterval(2), aborted: 2, cronPaused: 1)
        XCTAssertEqual(Self.strings(HandsLensCopy.stoppedCard(ack: ack, requestedAt: asked, now: asked.addingTimeInterval(30),
                                                              stoppedJobs: 3, approvedActs: 0)),
                       ["Stopped", "2 jobs stopped", "Nothing was sent"])
        XCTAssertEqual(Self.lines(HandsLensCopy.stoppedCard(ack: HandsHaltNotice(at: asked, aborted: 1, cronPaused: nil),
                                                            requestedAt: asked, now: asked, stoppedJobs: 1, approvedActs: 1)),
                       ["1 job stopped", "1 sent before the stop"])
        XCTAssertEqual(Self.lines(HandsLensCopy.stoppedCard(ack: HandsHaltNotice(at: asked, aborted: nil, cronPaused: nil),
                                                            requestedAt: asked, now: asked, stoppedJobs: 3, approvedActs: 2)),
                       ["3 jobs stopped", "2 sent before the stop"], "no count from the bridge: the phone's own")
        XCTAssertEqual(Self.lines(HandsLensCopy.stoppedCard(ack: HandsHaltNotice(at: asked, aborted: 0, cronPaused: 0),
                                                            requestedAt: asked, now: asked, stoppedJobs: 0, approvedActs: 0)),
                       ["Nothing was running", "Nothing was sent"])
        // The fixture's own acknowledgement, through the reducer.
        var state = HandsState()
        state.cursor = 35
        state.apply(try HandsWireTests.up(try HandsWireTests.loadFixture(), seq: 36))
        XCTAssertEqual(Self.lines(HandsLensCopy.stoppedCard(ack: state.haltNotice, requestedAt: asked, now: asked,
                                                            stoppedJobs: 1, approvedActs: 0)),
                       ["1 job stopped", "Nothing was sent"])
    }

    // MARK: The card text guard

    func testCardTextGuard() throws {
        // NFC: compared scalar by scalar, because String == treats canonically equivalent texts as equal.
        XCTAssertEqual(HandsCardText.guarded("Cafe\u{0301}").map { Array($0.unicodeScalars) }, Array("Caf\u{00E9}".unicodeScalars))
        XCTAssertEqual(HandsCardText.guarded("Running late\nSorry!"), "Running late ⏎ Sorry!")
        XCTAssertEqual(HandsCardText.guarded("Hi\r\nSam"), "Hi ⏎ Sam", "CR LF is one newline")
        XCTAssertEqual(HandsCardText.guarded("a\tb  c"), "a b c", "other control characters are spaces")
        for refused in ["Sam\u{202E}letaP", "\u{2066}Sam\u{2069}", "Sam\u{200F}", "\u{061C}x", "Sa\u{200B}m", "\u{FEFF}Sam",
                        "Sam\u{2060}", "Sam\u{200D}", "Sam\u{00AD}Patel"] {
            XCTAssertNil(HandsCardText.guarded(refused), refused.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " "))
        }
        XCTAssertEqual(HandsCardText.wrap("\"Running 10 min late, sorry!\"", width: 26, rows: 2),
                       ["\"Running 10 min late,", "sorry!\""])
        XCTAssertNil(HandsCardText.wrap("one two three four five six seven eight nine ten eleven", width: 26, rows: 2))
        XCTAssertNil(HandsCardText.wrap("Supercalifragilisticexpialidocious", width: 26, rows: 2), "a word is never cut")

        // A newline in a preview reads ⏎ on the card.
        var send = try Self.confirm(11)
        send.preview = "Hi Sam,\nRunning 10 min late"
        XCTAssertEqual(Self.lines(HandsLensCopy.confirmCard(send, heard: ["sam"], clock: Self.london, table: Self.table)),
                       ["To Sam Patel · gmail.com", "\"Hi Sam, ⏎ Running 10 min late\""])
        // A preview longer than 2 x 26: "Read it on your phone" and a Decline-only rail (approval on the phone).
        let tooLong = try XCTUnwrap(HandsLensCopy.confirmCard(try Self.confirm(33), heard: [], clock: Self.london,
                                                               table: Self.table))
        XCTAssertEqual(Self.lines(tooLong), ["Ticket site plugin", "Read it on your phone"])
        XCTAssertEqual(tooLong.primary, .decline)
        XCTAssertNil(tooLong.secondary)
        // Refused text in the preview or the target goes the same way; the target is never cut (crit S14).
        send.preview = "Running late\u{202E}"
        let refusedPreview = try XCTUnwrap(HandsLensCopy.confirmCard(send, heard: ["sam"], clock: Self.london, table: Self.table))
        XCTAssertEqual(Self.lines(refusedPreview), ["To Sam Patel · gmail.com", "Read it on your phone"])
        XCTAssertNil(refusedPreview.secondary)
        send.preview = "Running 10 min late, sorry!"
        send.target = "Sam\u{200B} Patel · gmail.com"
        let refusedTarget = try XCTUnwrap(HandsLensCopy.confirmCard(send, heard: ["sam"], clock: Self.london, table: Self.table))
        XCTAssertEqual(Self.lines(refusedTarget), ["Read it on your phone"])
        XCTAssertEqual([refusedTarget.primary], [.decline])
        XCTAssertNil(refusedTarget.secondary)
        send.target = "Alexandra Richardson-Smythe · outlook.com"
        let longTarget = try XCTUnwrap(HandsLensCopy.confirmCard(send, heard: ["alexandra"], clock: Self.london,
                                                                  table: Self.table))
        XCTAssertEqual(Self.lines(longTarget), ["Read it on your phone"])
        XCTAssertNil(longTarget.secondary)
        // A refused question or option sends the question to the phone.
        var question = try Self.question(3)
        question.options = ["Any", "Heath\u{200B}row only"]
        XCTAssertNil(HandsLensCopy.questionCard(question))
        question.options = ["Any", "Heathrow only"]
        question.question = "Which\u{202E} airport?"
        XCTAssertEqual(Self.strings(HandsLensCopy.questionCard(question)).first, "Airports?", "a refused question: the header")
    }
}

// MARK: - Phone review: Approve only when everything about the act is shown

/// A confirm body decoded through the wire (its limits checked again on the phone).
private func decodedConfirm(_ body: JSONValue) throws -> HandsConfirm {
    guard case .confirm(let confirm)? = HandsWireTests.event("confirm", body)?.payload else {
        throw DecodeFailure()
    }
    return confirm
}

private struct DecodeFailure: Error {}

extension HandsLensCopyTests {
    /// L4 is approvable only when the lens shows everything about the act: everyone it goes to (recipients the target
    /// line doesn't name go to the phone, which lists them), what a send or a post sends (no preview: the phone), and
    /// nothing cut short on the phone (over WIRE's limits). Otherwise "Read it on your phone" and Decline only.
    func testConfirmCardOnlyApprovableWhenEverythingIsShown() throws {
        let heard = ["email Sam, Ann and Bob that I'm running late"]
        let others = Self.confirmBody(verb: .send, title: "Send email?", target: "Sam Patel · gmail.com",
                                      recipients: ["Sam Patel", "Ann Lee", "Bob Jones"], preview: "Running late",
                                      risk: .external)
        let toOthers = try XCTUnwrap(HandsLensCopy.confirmCard(others, heard: heard, clock: Self.london, table: Self.table))
        XCTAssertNil(toOthers.secondary, "recipients the target does not name")
        XCTAssertEqual(Self.lines(toOthers).last, HandsLensCopy.phoneLine)
        for verb in [HandsConfirmVerb.send, .post] {
            let silent = Self.confirmBody(verb: verb, title: "", target: "Sam Patel · gmail.com", recipients: ["Sam Patel"],
                                          preview: "", risk: .external)
            let card = try XCTUnwrap(HandsLensCopy.confirmCard(silent, heard: heard, clock: Self.london, table: Self.table))
            XCTAssertNil(card.secondary, "a \(verb.rawValue) with no preview")
            XCTAssertEqual(Self.lines(card), ["To Sam Patel · gmail.com", HandsLensCopy.phoneLine])
        }
        // An allow's target is what it allows: with no preview it stays approvable (the phone has nothing more to show).
        let allow = Self.confirmBody(verb: .allow, title: "Allow this?", target: "Ticket site plugin", preview: "", risk: .other)
        XCTAssertEqual(HandsLensCopy.confirmCard(allow, heard: [], clock: Self.london, table: Self.table)?.secondary, .approve)
        // Cut on the phone.
        let longTarget = "Sam Patel · gmail.com, Ann Lee, Bob Jones, Carol King and the all-staff list"
        let cut = try decodedConfirm([
            "ref": "c_0000000000f2", "verb": "send", "title": "Send email?", "target": .string(longTarget),
            "recipients": ["Sam Patel"], "preview": "Running late", "risk": "external", "source": "ask_user",
            "expiresAt": "2026-10-24T08:22:09.200Z",
        ])
        XCTAssertNil(HandsLensCopy.confirmCard(cut, heard: heard, clock: Self.london, table: Self.table)?.secondary,
                     "a cut target is never approvable")
        // Recipients the target names, by name or by address, keep Approve.
        let named = Self.confirmBody(verb: .send, title: "Send email?", target: "Sam Patel · example.com",
                                     recipients: ["Sam Patel", "sam.patel@example.com"], preview: "Running late", risk: .external)
        XCTAssertEqual(HandsLensCopy.confirmCard(named, heard: heard, clock: Self.london, table: Self.table)?.secondary, .approve)
        XCTAssertEqual(HandsLensCopy.confirmCard(try Self.confirm(11), heard: heard, clock: Self.london, table: Self.table)?.secondary,
                       .approve, "the fixture's send")
    }
}

// MARK: - Phone review: payments are never approvable

extension HandsLensCopyTests {
    /// Payments are parked: an OK whose words are a payment is never approvable on the lens ("Payments are off"), and a
    /// question whose option names one is no lens choice card (the phone takes it, without that option).
    func testPaymentsAreNeverApprovableOnTheLens() throws {
        let pay = Self.confirmBody(verb: .allow, title: "Pay £84?", target: "Ryanair", preview: "Pay £84 with Visa ending 1234",
                                   risk: .other)
        let card = try XCTUnwrap(HandsLensCopy.confirmCard(pay, heard: [], clock: Self.london, table: Self.table))
        XCTAssertEqual(card.primary, .decline)
        XCTAssertNil(card.secondary, "never Approve on a payment")
        XCTAssertEqual(Self.lines(card), ["Ryanair", "Payments are off"])
        let checkout = HandsQuestion(ref: "q_000000000001", header: "Checkout", question: "Pay now?",
                                     options: ["Pay £84 now", "Pay at the airport"], multi: false, other: true, expiresAt: nil)
        XCTAssertNil(HandsLensCopy.questionCard(checkout), "a payment choice is never pinchable")
        // A message that mentions paying is a message: its preview is what he sends, not the act.
        let message = Self.confirmBody(verb: .send, title: "Send email?", target: "Sam Patel · gmail.com",
                                       recipients: ["Sam Patel"], preview: "I'll pay you back tomorrow", risk: .external)
        XCTAssertEqual(HandsLensCopy.confirmCard(message, heard: ["email Sam"], clock: Self.london, table: Self.table)?.secondary,
                       .approve)
    }

    /// The payment words: whole words, case and accents folded; "check out", "card number" and "card details" as phrases.
    func testPaymentGuardWords() {
        for text in ["Pay £84?", "PÁY now", "pays later", "Paying by card", "Payment due", "two payments", "Purchase", "Buy now",
                     "checkout", "Check-out now", "check out", "Enter the CARD NUMBER", "card details", "CVV", "the cvc"] {
            XCTAssertTrue(HandsPaymentGuard.names([text]), text)
        }
        for text in ["Payton Street", "Repay later", "repayment plan", "Discard the draft", "card", "number", "Check the outcome",
                     "outbuy", "Send email?", ""] {
            XCTAssertFalse(HandsPaymentGuard.names([text]), text)
        }
        XCTAssertTrue(HandsPaymentGuard.names(["Allow this?", "Ticket site", "Pay £84 with Visa"]), "any of the texts")
        // A send's or a post's preview is what he sends, not the act: only an allow's preview counts.
        let message = Self.confirmBody(verb: .send, title: "Send email?", target: "Sam Patel · gmail.com",
                                       preview: "I'll pay you back", risk: .external)
        XCTAssertFalse(HandsPaymentGuard.names(message))
        var titled = message
        titled.title = "Pay the invoice?"
        XCTAssertTrue(HandsPaymentGuard.names(titled))
        let allow = Self.confirmBody(verb: .allow, title: "Allow this?", target: "Ticket site plugin",
                                     preview: "Wants to pay £84 for 2 tickets", risk: .other)
        XCTAssertTrue(HandsPaymentGuard.names(allow))
    }
}

// MARK: - Phone review: no bare domain or email on the lens

extension HandsLensCopyTests {
    /// WIRE §2: no URL, bare domain or email address on the lens. L6's way out is the bridge's free text, so it is
    /// stripped too (the code's own words when nothing is left), and a source whose name is a URL shows the site its link
    /// really opens.
    func testFailureAndSourceNameShowNoDomainOrEmail() {
        var job = Self.job(label: "Bank check", state: .failed)
        job.error = HandsJobError(code: "blocked", text: "Couldn't log in as user@example.com")
        XCTAssertEqual(HandsLensCopy.failureWayOut(job), "Couldn't log in as")
        job.error = HandsJobError(code: "blocked", text: "bank.example.com blocked the machine")
        XCTAssertEqual(HandsLensCopy.failureWayOut(job), "blocked the machine")
        job.error = HandsJobError(code: "blocked", text: "https://bank.example.com")
        XCTAssertEqual(HandsLensCopy.failureWayOut(job), "Site blocked the machine", "nothing left: the code's words")
        let shortener = HandsSource(name: "bit.ly/3xYz", url: URL(string: "https://www.kayak.com/flights/x")!)
        XCTAssertEqual(HandsLensCopy.sourceName(shortener), "kayak.com", "the site the link opens, never the name's URL")
        let urlName = HandsSource(name: "kayak.com/flights?q=1", url: URL(string: "https://www.kayak.com/x")!)
        XCTAssertEqual(HandsLensCopy.sourceName(urlName), "kayak.com")
        let named = HandsSource(name: "Google Flights", url: URL(string: "https://www.google.com/travel/flights")!)
        XCTAssertEqual(HandsLensCopy.sourceName(named), "Google Flights")
        let result = Self.result(sources: [shortener])
        XCTAssertFalse(HandsLensCopy.resultProvenance(result, clock: Self.london, table: Self.table).text.contains("bit.ly"))
    }
}

// MARK: - Phone align: an OK reads the bridge's final payment rules; a question its own

extension HandsLensCopyTests {
    // The texts of w2-bridge 3fb2bd3's own payment tests (machine/bridge/tests/test_openclaw_runtime.py,
    // PaymentsParkedTests: CASES, AMOUNT_DENY, WORD_DENY, KEEP, CHECKOUT_DENY, CHECKOUT_KEEP, INFO_KEEP, INFO_DENY,
    // ORDINARY_KEEP and ORDINARY_DENY), this file's earlier payment lists, the coordinator's ordinary questions and the
    // re-check's probes, split by what the bridge's own payment_words (w2-bridge 4790630) says of each one on its own (as
    // its approval_plan reads a text: one line, its first 16,384 code points, "cancel the …" making a booking pay
    // nothing).
    // okPayments pay; okKeeps do not.
    static let okPayments = [
        "Book the 07:10 flight now?", "Shall I pay £84 now?", "Complete the purchase?",
        "Place the order for 2 tickets?", "Proceed to checkout?", "Confirm booking?",
        "Buy 2 tickets to Odeon: Sat 19:30, £19?", "Reserve a table at Dishoom for 8pm?",
        "Subscribe to the Pro plan at £8 a month?", "Donate £5 to the shelter?", "Shall I enter your card details?",
        "Which card should I pay with?", "Go ahead with the booking for 2 at 8pm?", "Upgrade to the paid plan?",
        "Should the tickets be bought today?", "Transfer £500 to Sam?", "Send £50 to Sam?",
        "Send Sam 30 GBP for the tickets?", "Wire $1,200 to the landlord?", "Top up my Oyster card with £20?",
        "Tip the driver €5?", "Shall I go ahead with the £84 ticket?", "Take the two seats at £19 each?",
        "Confirm my order?", "Submit the order?", "Complete the order?", "Finalise the purchase?",
        "Finalize your order for 2 tickets?", "Charge my card?", "Get the £84 ticket?", "Accept the £84 fare?",
        "Renew my membership for £30?", "Rent the car for £45 a day?", "Sign up for the £9.99/month plan?",
        "Join the £10/month club?", "Use my saved card?", "Send Sam fifty pounds?", "Use my Visa ending 4242?",
        "Confirm your Amazon order?", "Submit the grocery order?", "Place the Tesco order?",
        "Complete the pizza order?", "Confirm my Deliveroo order for £23?", "Place the £84 order?",
        "Confirm the order of 2 tickets?", "Charge my Visa?", "Charge it to my card?", "Bill my card?",
        "Put it on my card?", "Venmo Sam $20?", "PayPal Sam $20?", "Zelle Sam $20?", "Revolut Sam £20?",
        "Start the free trial (card required)?", "Pick the £84 fare and continue?", "I'll place the order?",
        "Basket ready, confirm the order?", "I'll book the 07:10 flight?", "Can you confirm the order?",
        "Email the shop to confirm my order arrived?", "Spend £84 on the fare?", "Lend Sam £50?",
        "Move £200 to savings?", "Withdraw £200 from savings?", "Leave a £5 tip?", "Settle the £45 bill?",
        "Monzo Sam £20?", "Bet £10 on Arsenal?", "Place a £10 bet on Arsenal?", "Bid £50 on the eBay lot?",
        "Add a checked bag for £35?", "Add priority boarding for £8?", "Enrol in the £299 course?",
        "Register for the £25 workshop?", "Hire a car for £35 a day?", "Call an Uber (£14)?", "Approve the £84 charge?",
        "Keep the £84 fare and continue?", "Rebook the flight for £40?", "Widen the search to £80?",
        "Keep looking for fares under £80?", "Take a look at the £84 one first?", "Get the £84 fare details for Sam?",
        "Start the trial (£0 today, then £9.99/month)?", "Place the £84.50 order?", "Place the £34.99 Tesco order?",
        "Confirm my £23.50 Deliveroo order?", "Put the £84.50 on my card?", "Put £84 on my card?", "Venmo Sam ($20)?",
        "Pick the fare (£84) and continue?", "Pick the cheapest (£84) and continue?", "Go with the '£84' fare?",
        "Venmo Sam 20 bucks?", "Book it for 84€?", "Pick the ¥8,400 fare?", "Select the 84-pound fare?",
        "Send Sam £20.50 for pizza?", "Text Sam £20?", "Forward £20 to Ana?", "Send Ana 50 EUR?", "Send Sam that £20?",
        "Pick the £84 fare and send it to Sam?", "Send it to Sam and pick the £84 fare?", "Pre-order the new iPhone?",
        "Preorder the game?", "Reorder my last Tesco shop?", "Approve the direct debit?",
        "Set up the direct debit for the gym?", "Set up a standing order to Sam?", "Place the bet?",
        "Bid on the eBay lot?", "Use my Visa?", "Use my Amex for this?", "Use the gift card?", "Add my card to Uber?",
        "Use PayPal?", "Use Apple Pay for it?", "Charge my Barclaycard?", "Bill it to my card?",
        "Bill it to my account?", "Yes, order it?", "Great, book it?", "Sure, reserve it?", "Alright, check out?",
        "Finish checking out?", "Confirm Amazon order?", "Submit grocery order?", "Place Tesco order?",
        "Confirm the Uber Eats dinner order?", "Place my usual weekly Tesco order?", "Repeat my last Ocado order?",
        "Split it in 3 with Klarna?", "Send it via Venmo?", "Settle the invoice?", "Settle up with Sam?",
        "Charge it to Visa?", "Stick it on my card?", "Start the 7-day trial? Card required.", "Send the money to Sam?",
        "Transfer the money to Ana?", "Venmo Sam for dinner?", "PayPal Sam?", "Split the bill with Sam?",
        "Top the Oyster up?", "Chip in for Ana's leaving gift?", "Get two tickets for Saturday?", "Grab the tickets?",
        "Secure the seats?", "Click 'Place order'?", "Press 'Place my order'?", "Click Book now?", "Click Reserve?",
        "Click 'Order now'?", "Click 'Book this room'?", "Click Confirm order?", "Press the 'Reserve table' button?",
        "Tap the Book button?", "Hit 'Reserve now'?", "Click on 'Book'?", "Continue to the payment page?",
        "Go to the payment step?", "Proceed to the payment screen?", "Go on to the billing page?",
        "Open the checkout page?", "Enter my card?", "Enter my Visa?", "Approve the transfer?",
        "Authorise the transaction?", "Confirm the transfer to Sam?", "Make the bank transfer?", "Accept the charge?",
        "Approve the delivery charge?", "Apply the gift card?", "Redeem my voucher?", "Save my card to the site?",
        "Store my card for next time?", "Link my card to Uber?", "Use my points?", "Use my Avios for the hotel?",
        "Get an Uber?", "Call a taxi?", "Rent the car?", "Hire the van?", "Take the deal?", "Snag the deal?",
        "Say yes to the 84€ offer?", "Send Sam the £84 offer?", "WhatsApp Sam £20?", "Ping Sam £20 on Monzo?",
        "Let Sam know I'll pay £84?", "Update the budget to £80?", "Drop Sam £20?",
        "Tell Sam the fare is £84 and send him £20?", "Send Sam £20 and the £84 fare details?",
        "Tell Sam the cheapest was £84 and pay the £120?", "Email Sam the £84 vs £91 fare and book it?",
        "Slack Sam £5 for lunch?", "Let Ana know and transfer £50?", "Write to Sam and lend him £50?", "Book flights?",
        "Book tickets for Saturday?", "Book Dishoom for 8?", "Book club tickets?", "Book club dinner for 6?",
        "Book or skip?", "Book or not?", "Book or wait for a deal?", "Book now or later?", "Which book should I order?",
        "Text Sam: book the table?", "Order the pizza?", "Order them?", "Order by Friday?", "Order them by Friday?",
        "Order of fries?", "Order 2 for £38?", "Order the slides and pay?", "Order of 2 tickets?",
        "How should I order the pizza?", "Order details look right: confirm it?", "Book club tickets for us?",
        "Book nights at the Hilton?", "Book fair stall?", "Order the speakers for the party?",
        "Order by the date on the voucher?", "Pay £84 now with Visa ending 1234?", "Book Ryanair 07:10 for £84?",
        "Order 2 tickets", "Transfer £84 to Sam", "Subscribe for £9.99/month", "Which payment method?",
        "Which credit card?", "Monthly or yearly subscription?", "Visa ending 1234", "Check out now", "Checkout",
        "Which fare: £84 Ryanair or £91 easyJet?", "Which reservation time works?",
        "Should I pick the £84 flight or the £91 one?", "Should I use your Visa or your Amex?",
        "Which payment terms should the contract use?", "How much should I tip the driver?",
    ]

    static let okKeeps = [
        "Send Sam the price of £84?", "Send Sam the £84 bill?", "Send Ana the receipt for £84?",
        "Send Sam the £84.50 invoice?", "Send Sam the £84 estimate?", "Send Sam the £84 hotel link?",
        "Text Sam: the hotel is £84 a night?", "Email Ana: dinner came to £84?", "Send Sam that dinner was £84?",
        "Tell Sam the rent is £500?", "Reply to Sam: I paid £20 yesterday?", "Forward the £84 receipt to accounts?",
        "Tell Sam the fare (£84) is cheaper on Tuesday?", "Send Sam the options under £80?",
        "Share the £84 deal with Ana?", "Ask Sam if £20 is OK?", "Remind Sam he owes me £20?",
        "Tell Sam he can get the £84 fare at the station?", "Did you book the table already?",
        "Do you book your own flights?", "Did you check out already?", "Email Sam asking if you can book the room?",
        "Confirm the reading order for the book club?", "Confirm the order the speakers go in?",
        "Confirm the order these photos go in?", "Confirm the starting order?",
        "Confirm the boarding order with the gate?", "Reorder the slides by date?", "Cancel the direct debit?",
        "Forward the direct debit confirmation to Ana?", "Add the card to the Trello board?",
        "Use my library card to log in?", "Sure, check out the reviews first?", "Send Ana the booking site link?",
        "Repeat the order of steps?", "Start the free trial? No card needed.",
        "Remind Sam the rent (£900) is due Friday?", "Share the £30 voucher code with Ana?",
        "Tell Sam the money arrived?", "Ask Sam for the tickets he printed?", "Click 'Read more'?", "Press Next?",
        "Tap 'Show all fares'?", "Click 'Sign in'?", "Continue to the next page?", "Press the 'Compare' button?",
        "Approve the file transfer?", "Transfer the photos to my laptop?", "Forward the transfer confirmation to Ana?",
        "Use bullet points in the email?", "Save the card layout?", "Send Ana the voucher code?",
        "Tell Sam the hotel checkout is 11?", "Tell Sam the checkout time is noon?", "Cancel the transfer?",
        "Confirm the pecking order?", "Confirm the order we visit them in?", "Could you check out the reviews?",
        "Check out the reviews first?", "Did you pay the deposit already?", "Have you booked the hotel yet?",
        "Order the list by price?", "Send Sam the £84 hotel's address?", "WhatsApp Sam: dinner was £84?",
        "Let Ana know the fare is £84?", "Slack Sam: lunch is £5 today?", "iMessage Sam: the hotel is £84?",
        "Telegram Ana: fare is £84?", "Ping Ana: the fare is £84?", "Write to Sam: the hotel is £84?",
        "Update Sam: the fare dropped to £79?", "Drop Sam a line: the hotel is £84?",
        "Email the landlord that I've paid the £900 rent?", "Email Sam that I paid the £20?",
        "Share the Airbnb link (£84/night) with Ana?", "Email Sam the quote — £1,200 for the job?",
        "Tell Sam the cheapest was £84 and the fastest £120?", "Email Sam the £84 vs £91 comparison?",
        "Tell Sam the taxi will be ~£30?", "Forward Sam the £84 offer email?", "Send the team the £84 itinerary?",
        "Send Sam the two options, £84 or £91?", "Let Sam know the taxi was about £30?",
        "Tell Sam the deposit is £200 and the rent £900?", "Order of the slides?", "How should I order the slides?",
        "Should I order them by date?", "Book club on Thursday or Friday?", "Book or film?",
        "Should I check out the reviews first?", "Which book do you want?", "Share with Ana?",
        "In what order should the slides go?", "Order by price or by time?", "Text Sam: book club moved to Thursday?",
        "Email Sam: Order of service attached?", "Text Sam: book club is £5 this week?", "Which hotel?",
        "In which order should I list them?", "Which email account should I use?", "Add the book to your reading list?",
        "Unsubscribe you from the cinema's newsletter?", "Forward the booking confirmation to Ana?",
        "Email the payment receipt and the order details to Sam?", "Cancel my reservation at Dishoom tonight?",
        "Email Sam: the cheapest is £84?", "Send email to Sam Patel · gmail.com: the cheapest is £84 on Ryanair?",
        "Send Ana the £84 fare details?", "Text Ana that the cheapest is £84?", "Send Sam a note that the fare is £84?",
        "Forward the paid invoice to Ana?", "Reply to the landlord that the rent is paid?",
        "Tell Sam I already bought the tickets?", "Send Sam the total of £84?", "Send the cost of £84 to Sam?",
        "Send Sam the quote of £84?", "Send Sam that it is £84?", "Reverse the order of the list?",
        "Sort them in the order of price?", "Confirm the order of the slides?", "Charge my phone overnight?",
        "Charge the card reader first?", "Confirm the order cancellation with the shop?", "Accept the invite from Sam?",
        "Sign up for the cinema's newsletter?", "Join the call at 10:30?", "Confirm the order of slides?",
        "Confirm the order of events?", "Confirm the order of speakers with Ana?", "Confirm the running order?",
        "Confirm the alphabetical order?", "Send email to Amazon support: Can you confirm my order 1234 has shipped?",
        "Text Sam: did you complete the order of service booklet?", "Use this card layout for the board?",
        "Use the card view for the board?", "Put it on my calendar?", "Bill Sam for the tickets?",
        "Start the free trial (no card needed)?", "Pick the cheapest fare and tell Sam?", "Ask Sam for his Venmo?",
        "Text Sam: Hi, book club moved to Thursday?", "Text Ana: thanks, order arrived?", "Which airport?",
        "Has the rent been paid?", "Payton Street", "Repay later", "Discard the draft",
        "Which booking site should I use?", "Order by price?", "Which check-out time?", "Window or aisle?",
        "Which card should I use?", "Which seats should I grab?", "Let Ana know I paid £20 yesterday?",
        "Tell Sam I paid the £20?",
        "Which wallet: Klarna or the gift card?", "Which player is the reserve?",
    ]

    /// The bridge's yes/no questions that it relays as an allow (payment_question false), with the fields the phone gets:
    /// title "Allow this?" (the bridge's own words), no target, and the question as the preview, with the option Approve
    /// answers when it says more than "do it".
    static let relayedAllows = [
        "Ask Sam if £20 is OK?", "Remind Sam he owes me £20?", "Remind Sam the rent (£900) is due Friday?",
        "Ping Ana: the fare is £84?", "Write to Sam: the hotel is £84?", "Update Sam: the fare dropped to £79?",
        "Drop Sam a line: the hotel is £84?", "Did you pay the deposit already?", "Have you booked the hotel yet?",
        "Confirm the order the speakers go in?", "Reorder the slides by date?", "Order the list by price?",
        "Order of the slides?", "Should I order them by date?", "Book club on Thursday or Friday?",
        "Should I check out the reviews first? → Check them", "Start the free trial? No card needed.",
        "Click 'Read more'?", "Approve the file transfer?", "Use my library card to log in?",
    ]

    static func allow(_ preview: String, title: String = "Allow this?", target: String = "") -> HandsConfirm {
        HandsConfirm(ref: "c_2d9e4b71f0a6", verb: .allow, title: title, target: target, recipients: [], preview: preview,
                     risk: .other, source: "ask_user", expiresAt: nil)
    }

    /// An OK's payment words are the bridge's own (w2-bridge 4790630, openclaw_runtime.payment_words with _amount_pays,
    /// _covered and _past_payment), tested both ways on the bridge's own texts: an amount pays unless it is only what
    /// information sent is about ("Send Sam the price of £84?", "WhatsApp Sam: dinner was £84?"), and so do the acts of
    /// paying, a card used or named, a checkout, a booking, an order or a reservation where an act stands; the order of
    /// things and a book never do ("Order of the slides?", "Book club on Thursday or Friday?"). An allow reads its
    /// preview as the run's words, under the bridge's own title.
    func testAnOKReadsTheBridgesFinalPaymentRules() {
        for text in Self.okPayments {
            XCTAssertTrue(HandsPaymentGuard.names([text]), text)
            XCTAssertTrue(HandsPaymentGuard.names(Self.allow(text)), "allow: \(text)")
        }
        for text in Self.okKeeps {
            XCTAssertFalse(HandsPaymentGuard.names([text]), text)
            XCTAssertFalse(HandsPaymentGuard.names(Self.allow(text)), "allow: \(text)")
        }
        // The five texts the earlier port called no payment, which the bridge's final rules deny: an amount in an
        // acting confirm pays unless it is information sent.
        for text in ["Which fare: £84 Ryanair or £91 easyJet?", "Widen the search to £80?",
                     "Keep looking for fares under £80?", "Take a look at the £84 one first?",
                     "Get the £84 fare details for Sam?"] {
            XCTAssertTrue(Self.okPayments.contains(text), text)
        }
    }

    /// What the bridge relays as an allow is never refused as a payment here: its title ("Allow this?", the bridge's own
    /// words) is a label, read for amounts and paying words but never as an act. Read as an act, "allow" would make
    /// every amount in the preview pay, information or not.
    func testAnAllowTheBridgeRelaysIsNeverRefusedAsAPayment() {
        for preview in Self.relayedAllows {
            XCTAssertFalse(HandsPaymentGuard.names(Self.allow(preview)), preview)
        }
        XCTAssertTrue(HandsPaymentGuard.names(["Allow this?", "Remind Sam he owes me £20?"]),
                      "the title read as an act would refuse it")
        XCTAssertFalse(HandsPaymentGuard.names(Self.allow("Remind Sam he owes me £20?", title: "Run this?")))
        // A title or target that names a payment still pays, and so does an amount the title or target carries.
        XCTAssertTrue(HandsPaymentGuard.names(Self.allow("Wants to finish the step", title: "Pay £84?")))
        XCTAssertTrue(HandsPaymentGuard.names(Self.allow("Wants to finish the step", target: "Book a table")))
        XCTAssertTrue(HandsPaymentGuard.names(Self.allow("Remind Sam he owes me £20?", target: "£20")))
    }

    /// A question that must take no answer (header, question, options), by the question's rules: the bridge's words less
    /// what only a confirm makes a payment, the bridge's earlier money and offer words, and three of its own (a card
    /// brand or wallet named; a tip, deposit, top-up or donation with an amount offered; a priced seat, fare or ticket
    /// to get).
    static let paymentQuestions: [(header: String, question: String, options: [String])] = [
        // The re-check's probes, which the bridge relays as plain questions.
        ("", "Which card should I use?", ["Visa", "Mastercard"]),
        ("", "Should I use your Visa or your Amex?", ["Your Visa", "Your Amex"]),
        ("", "How much should I tip the driver?", ["£2", "£5", "Nothing"]),
        ("Deposit", "Which amount?", ["£50", "£100"]),
        ("", "Which seats should I grab?", ["Row A £40", "Row F £25"]),
        ("", "Which wallet: Klarna or the gift card?", ["Klarna", "Gift card"]),
        ("Tip", "How much?", ["£2", "£5"]),
        // A card brand or a payment wallet named.
        ("", "Which card?", ["Visa", "Cash"]),
        ("", "Which card should I use?", ["Personal Visa", "Business Visa"]),
        ("Card", "Which one?", ["Visa ending 1234", "Amex"]),
        ("", "Apple Pay or Google Pay?", ["Apple Pay", "Google Pay"]),
        ("", "Which voucher should I apply?", ["SAVE10", "WELCOME5"]),
        ("", "Visa or cash?", ["Visa", "Cash"]), ("", "Which one should I use?", ["Visa", "Cash"]),
        // A tip, a deposit, a top-up or a donation with an amount offered, or a tip to leave.
        ("", "How much should I tip?", ["10%", "15%", "20%"]),
        ("", "Should I leave a tip?", ["Yes", "Not this time"]),
        ("", "How much should I put down as a deposit?", ["£500", "£1,000"]),
        ("Oyster", "Top up by how much?", ["£10", "£20"]),
        ("", "How much should we chip in for Ana's leaving gift?", ["£10", "£20"]),
        // A priced seat, fare, ticket or room to get, grab, take or secure.
        ("", "Which ticket should I get?", ["Standard £19", "Premium £29"]),
        ("", "Which fare should I take?", ["£84 Ryanair", "£91 easyJet"]),
        ("Book", "Which seat?", ["Row A £40", "Row F £25"]),
        ("", "Which room should we secure?", ["Double £120", "Twin £110"]),
        // Money moved or an offer taken with an amount (the bridge's earlier words).
        ("", "Transfer £500 to Sam?", ["Now", "Tomorrow"]),
        ("", "Accept the £84 fare?", ["Accept", "Keep looking"]),
        ("", "Should I go for the £84 fare?", ["Go for it", "Keep looking"]),
        // A header that names a payment.
        ("Pay", "Which one?", ["A", "B"]), ("Checkout", "Which one?", ["A", "B"]), ("Payment", "Which one?", ["A", "B"]),
        ("Buy now", "Which one?", ["A", "B"]), ("Subscribe", "Which one?", ["A", "B"]), ("Donate", "Which one?", ["A", "B"]),
        ("Purchase", "Which one?", ["A", "B"]), ("Card details", "Which one?", ["A", "B"]),
        // The bridge's ORDINARY_DENY: buying stays buying, asked as a plain choice too.
        ("", "Book flights?", ["Now", "Tomorrow"]), ("", "Book club tickets?", ["Two", "Four"]),
        ("", "Book or skip?", ["Book", "Skip"]), ("", "Which hotel?", ["Book A", "Book B"]),
        ("", "Which book should I order?", ["Dune", "Emma"]), ("", "Which book do you want?", ["Book it", "Not yet"]),
        ("", "Order of fries?", ["Large", "Small"]), ("", "Order them by Friday?", ["Thursday", "Friday"]),
        ("", "How should I order the pizza?", ["Online", "By phone"]), ("", "Text Sam: book the table?", ["Now", "Later on"]),
        ("", "Click 'Order now'?", ["Now", "In an hour"]), ("", "Order the speakers for the party?", ["Two", "Four"]),
    ]

    /// Questions that stay answerable: the coordinator's ordinary questions and informational sends (with the options a run
    /// may give them), the bridge's ORDINARY_KEEP asked as plain choices, ordinary questions under a one- or two-word
    /// header that names an act ("Book", "Order", "Reserve"), a priced choice that buys nothing, and what only a confirm
    /// makes a payment.
    static let answerableQuestions: [(header: String, question: String, options: [String])] = [
        // The coordinator's.
        ("", "Order of the slides?", ["By date", "By topic"]),
        ("", "How should I order the slides?", ["Oldest first", "Newest first"]),
        ("", "Should I order them by date?", ["By date", "By name"]),
        ("", "Book club on Thursday or Friday?", ["Thursday", "Friday"]),
        ("", "Book or film?", ["Book", "Film"]),
        ("", "Should I check out the reviews first?", ["Reviews first", "Prices first"]),
        ("", "Which book do you want?", ["Book 1", "Book 2"]),
        ("", "WhatsApp Sam: dinner was £84?", ["Now", "Tonight"]),
        ("", "Let Ana know the fare is £84?", ["Now", "Tonight"]),
        ("", "Slack Sam: lunch is £5 today?", ["Now", "Tonight"]),
        // The bridge's ORDINARY_KEEP, as plain choices.
        ("", "Which book do you want?", ["Dune", "Emma"]), ("", "Book or film?", ["The book", "The film"]),
        ("", "In what order should the slides go?", ["By date", "By topic"]),
        ("", "Order by price or by time?", ["Price", "Time"]),
        ("", "Text Sam: book club moved to Thursday?", ["Now", "Tonight"]),
        ("", "Email Sam: Order of service attached?", ["Now", "Tonight"]),
        ("", "Text Sam: book club is £5 this week?", ["Now", "Tonight"]),
        ("", "Share with Ana?", ["Book club notes", "The slides"]),
        // A one-word header (a trailing "?" read past) is a label, never an act; two words that name a book are none.
        ("Book", "Which book do you want?", ["Dune", "Emma"]),
        ("Order", "Order of the slides?", ["Intro first", "Demo first"]),
        ("Order", "Which way round?", ["A first", "B first"]),
        ("Reserve", "Which player is the reserve?", ["Sam", "Ana"]),
        ("Book club", "Which night?", ["Thursday", "Friday"]),
        ("Book?", "Which book do you want?", ["Dune", "Emma"]), ("Order?", "Should I order them by date?", ["By date", "By name"]),
        // Priced choices that buy nothing, information about money, and a travel visa or advice tips.
        ("", "Which fare: £84 Ryanair or £91 easyJet?", ["£84 Ryanair", "£91 easyJet"]),
        ("", "Should I pick the £84 flight or the £91 one?", ["£84", "£91"]),
        ("", "Tell Sam the deposit is £200 and the rent £900?", ["Now", "Tonight"]),
        ("", "Ask Sam for his Venmo?", ["Now", "Tonight"]),
        ("", "Tell Sam he can get the £84 fare at the station?", ["Now", "Tonight"]),
        ("", "Get the £84 fare details for Sam?", ["Now", "Tonight"]),
        ("", "Which visa should I apply for?", ["Tourist", "Business"]),
        ("", "Which of these tips should I try first?", ["Tip 1", "Tip 2"]),
        ("", "Did the landlord return the deposit?", ["Yes", "Not yet"]),
        ("", "Which payment terms should the contract use?", ["Net 30", "Net 60"]),
        ("", "Send Ana the voucher code?", ["Now", "Tonight"]),
        // What only a confirm makes a payment: a booking or a reservation as a thing, a hotel's check-out.
        ("", "Which booking site should I use?", ["Kayak", "Expedia"]),
        ("", "Which reservation time works?", ["19:00", "20:00"]),
        ("", "Late check-out?", ["Yes", "No"]),
        ("", "Which check-out time?", ["10:00", "11:00"]),
    ]

    static func plainQuestion(_ header: String, _ question: String, _ options: [String]) -> HandsQuestion {
        HandsQuestion(ref: "q_00000000000a", header: header, question: question, options: options, multi: false,
                      other: false, expiresAt: nil)
    }

    /// Ordinary questions a machine asks (the coordinator's examples and the bridge's plain choices): each keeps its card
    /// on the lens and its buttons on the phone.
    static let ordinaryQuestions: [(question: String, options: [String])] = [
        ("Which book do you want?", ["The novel", "The guide"]),
        ("Order of the slides?", ["Intro first", "Demo first"]),
        ("In which order should I list them?", ["By price", "By time"]),
        ("Which email account should I use?", ["Personal", "Work"]),
        ("Which booking site should I use?", ["Kayak", "Expedia"]),
        ("Which fare: £84 Ryanair or £91 easyJet?", ["£84 Ryanair", "£91 easyJet"]),
        ("Window or aisle?", ["Window", "Aisle"]),
    ]

    /// Payments are parked: a question that names a payment by the question's rules takes no answer, and gets no lens
    /// card; an ordinary question, an informational send and a priced choice that buys nothing keep both. A short header
    /// is a label: "Book" over "Which book do you want?" is no act.
    func testAQuestionTakesNoAnswerByTheQuestionsRules() {
        for (header, question, options) in Self.paymentQuestions {
            let asked = Self.plainQuestion(header, question, options)
            XCTAssertTrue(HandsPaymentGuard.names(question: asked), "\(header) | \(question) | \(options)")
            XCTAssertNil(HandsLensCopy.questionCard(asked), "no card: \(header) | \(question)")
        }
        for (header, question, options) in Self.answerableQuestions {
            let asked = Self.plainQuestion(header, question, options)
            XCTAssertFalse(HandsPaymentGuard.names(question: asked), "\(header) | \(question) | \(options)")
            XCTAssertNotNil(HandsLensCopy.questionCard(asked), "its card: \(header) | \(question)")
        }
        // A header of more than one word is read as words, acts and all; a trailing "?" is read past (round 9).
        XCTAssertTrue(HandsPaymentGuard.names(question: Self.plainQuestion("Book a table", "Which time?", ["19:00", "20:00"])))
        XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion("Book?", "Which time?", ["19:00", "20:00"])))
        XCTAssertNil(HandsLensCopy.questionCard(Self.plainQuestion("Checkout", "Pay £84 now with Visa ending 1234?",
                                                                   ["Yes", "No"])), "named in its question")
    }

    /// The question's rules read every word it shows: each of the bridge's payment texts that pays in a plain choice
    /// names a payment in the question, in the header (as words, with a "?") and in an option; what pays only in a
    /// confirm (an amount: a priced choice; a booking as a thing) does not.
    func testAQuestionNamesAPaymentInAnyOfItsWords() {
        let confirmOnly: Set<String> = ["Pick the £84 fare and continue?", "Which fare: £84 Ryanair or £91 easyJet?"]
        let plainPayments = ["Book the 07:10 flight now?", "Shall I pay £84 now?", "Complete the purchase?",
                             "Place the order for 2 tickets?", "Proceed to checkout?", "Reserve a table at Dishoom for 8pm?",
                             "Subscribe to the Pro plan at £8 a month?", "Donate £5 to the shelter?",
                             "Shall I enter your card details?", "Upgrade to the paid plan?", "Transfer £500 to Sam?",
                             "Send £50 to Sam?", "Send Sam 30 GBP for the tickets?", "Wire $1,200 to the landlord?",
                             "Top up my Oyster card with £20?", "Tip the driver €5?", "Shall I go ahead with the £84 ticket?",
                             "Take the two seats at £19 each?", "Confirm my order?", "Charge my card?", "Get the £84 ticket?",
                             "Accept the £84 fare?", "Renew my membership for £30?", "Rent the car for £45 a day?",
                             "Sign up for the £9.99/month plan?", "Join the £10/month club?", "Use my saved card?",
                             "Send Sam fifty pounds?", "Use my Visa ending 4242?", "Place the £84 order?",
                             "Venmo Sam $20?", "Start the free trial (card required)?", "I'll book the 07:10 flight?",
                             "Can you confirm the order?", "Which payment method?", "Which credit card?",
                             "Monthly or yearly subscription?", "Visa ending 1234", "Check out now", "Checkout",
                             "Use my Visa?", "Use the gift card?", "Apply the gift card?", "Pre-order the new iPhone?",
                             "Settle the invoice?", "Place the bet?", "Split the bill with Sam?", "Get an Uber?",
                             "Click 'Place order'?", "Continue to the payment page?", "Approve the transfer?"]
        for text in plainPayments {
            XCTAssertTrue(HandsPaymentGuard.names(question: Self.plainQuestion("", text, ["Yes", "No"])), "question: \(text)")
            XCTAssertTrue(HandsPaymentGuard.names(question: Self.plainQuestion(text + "?", "Which one?", ["A", "B"])),
                          "header: \(text)")
            XCTAssertTrue(HandsPaymentGuard.names(question: Self.plainQuestion("", "Which one?", ["Skip", text])),
                          "option: \(text)")
        }
        for text in confirmOnly {
            XCTAssertTrue(Self.okPayments.contains(text), "an OK: \(text)")
            XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion("", text, ["One", "Two"])), text)
        }
        // Two of the bridge's non-payments are payments by the question's own rules (a tip to leave, a wallet named).
        let questionOnly: Set<String> = ["Which wallet: Klarna or the gift card?"]
        for text in Self.okKeeps {
            let asked = Self.plainQuestion("", text, ["One", "Two"])
            XCTAssertEqual(HandsPaymentGuard.names(question: asked), questionOnly.contains(text), text)
        }
        // A cancellation pays nothing: a subscription it names is no payment (an act of paying still is).
        XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion("", "Cancel my subscription?", ["Now", "Later on"])))
        XCTAssertTrue(HandsPaymentGuard.names(question: Self.plainQuestion("", "Which subscription?", ["Monthly", "Yearly"])))
        // An OK's words keep the bridge's: a booking or a hotel's check-out named there is a payment.
        XCTAssertTrue(HandsPaymentGuard.names(["Confirm booking?"]))
        XCTAssertTrue(HandsPaymentGuard.names(["Late check-out?"]))
    }

    /// The words are read with case, accents and width folded, and an invisible character never splits one (the card
    /// text guard refuses such text on the lens, but the phone's buttons are judged by the same words); a hyphen is a
    /// hyphen whatever its code point, as the bridge reads it.
    func testPaymentWordsSurviveCaseAccentsWidthAndInvisibleCharacters() {
        for text in ["PAY £84 NOW?", "Páy £84 now?", "\u{FF30}\u{FF41}\u{FF59} £84 now?", "Pa\u{200B}y £84 now?",
                     "Pay\u{00AD}ment due", "Visa ending\n1234", "Check\u{2011}out now", "Pre\u{2212}order the game?"] {
            XCTAssertTrue(HandsPaymentGuard.names(question: Self.plainQuestion("", text, ["Yes", "No"])), text)
            XCTAssertTrue(HandsPaymentGuard.names([text]), text)
        }
        XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion("", "", [])), "nothing at all")
    }
}

// MARK: - Phone align: a yes/no that messages someone is a send asked as a question (w2-bridge 264dd21)

extension HandsLensCopyTests {
    /// What w2-bridge 4790630 relays for a send asked as a whole question, with no confirm_ id (openclaw_runtime._confirm):
    /// from ask_user, titled "Send this?", no target and no recipients, and the whole question as its preview, then " → "
    /// and the option Approve answers when it says more than "do it". Every preview below is the bridge's own, for its
    /// question asked over "Yes" and "No" (or the options named).
    static func questionSend(_ preview: String) -> HandsConfirm {
        HandsConfirm(ref: "c_7b3e9a1d5c20", verb: .send, title: "Send this?", target: "", recipients: [],
                     preview: preview, risk: .external, source: "ask_user", expiresAt: nil)
    }

    /// The sends the bridge relays that message someone: 264dd21's own texts
    /// (SendsShownWholeTests.test_a_yes_no_that_messages_someone_is_a_send), the coordinator's informational sends
    /// (PaymentsParkedTests.ORDINARY_KEEP; "Let Ana know the fare is £84?" over "Tell her" and "Don't") and two from its
    /// INFO_KEEP.
    static let messageSends = [
        "WhatsApp Sam: dinner was £84?", "Let Ana know the fare is £84?",
        "Let Ana know the fare is £84? \u{2192} Tell her",
        "Slack Sam: lunch is £5 today?", "iMessage Ana: the plan for Friday is set?",
        "Telegram Ana: the plan for Friday is set?", "Signal Ana: the plan for Friday is set?",
        "SMS Ana: the plan for Friday is set?", "Tell Sam: the plan for Friday is set?",
        "Should I tell Sam: the plan for Friday is set?", "I'll WhatsApp Sam: the plan for Friday is set?",
        "Tell Sam the rent is £500?", "Let Sam know the taxi was about £30?",
        // w2-bridge bc72447: the other ways a question names whom (the coordinator's call, default taken)
        "Share with Ana? \u{2192} Book club notes", "Text Sam: book club moved to Thursday?",
        "Email Sam: Order of service attached?", "Text Sam: book club is £5 this week?", "Send Sam the price of £84?",
        "Ask Sam: is 8 OK?", "Remind Sam the rent is due?", "Teams Sam: running late?", "Leave a review: great food?",
        "Let Sam, Ana and Bob know the room moved?", "Can you ping Sam: running late?",
    ]

    /// The sends the bridge relays asked as a question that name no one it goes to (a thing after the verb, or a pronoun):
    /// the phone offers Decline only, since it cannot show who it goes to.
    static let otherQuestionSends = [
        "Send it?", "Upload the receipt?", "Submit the form?", "Share the doc with the team?", "Email the receipt?",
    ]

    /// w2-bridge 264dd21 (confirm_plan's _MESSAGE_ACT): a yes/no that messages someone is a send asked as a question, and
    /// its question names who it goes to, read as the bridge reads the question (never the option after " → ", which
    /// the bridge does not read for it: "Do it?" over "Yes, and tell Sam" is its allow). Not the bridge's allows (a word
    /// to him, an app's own words, a choice of app), a send asked with another verb, rule 2's form with no target (its
    /// head is a title the bridge may cut), an approval's send or an allow; a send with a target or recipients of its
    /// own is still a send asked as a question (w2-bridge 4bb0910 gives it the names its question gives).
    func testAYesNoThatMessagesSomeoneNamesWhomInItsQuestion() {
        for preview in Self.messageSends {
            XCTAssertTrue(HandsPaymentGuard.messagesSomeone(Self.questionSend(preview)), preview)
        }
        for preview in Self.otherQuestionSends + ["Shall I tell you when it is done?", "Should I let you know first?",
                                                 "Signal is weak: try again?", "Slack or email for this?",
                                                 "WhatsApp group or a text?", "Ping the server?",
                                                 "Do it? \u{2192} Yes, and tell Sam"] {
            XCTAssertFalse(HandsPaymentGuard.messagesSomeone(Self.questionSend(preview)), preview)
        }
        var ruleTwo = Self.questionSend("dinner was £84")
        ruleTwo.title = "Send WhatsApp Sam?"
        var approval = Self.questionSend("WhatsApp Sam: dinner was £84?")
        approval.source = "plugin"
        var allow = Self.questionSend("WhatsApp Sam: dinner was £84?")
        allow.verb = .allow
        allow.title = "Allow this?"
        var targeted = Self.questionSend("WhatsApp Sam: dinner was £84?")
        targeted.target = "Sam Patel"
        var named = Self.questionSend("WhatsApp Sam: dinner was £84?")
        named.recipients = ["Sam Patel"]
        for other in [ruleTwo, approval, allow] {
            XCTAssertNil(HandsPaymentGuard.questionSend(other), "\(other.verb) \(other.title) \(other.source)")
            XCTAssertFalse(HandsPaymentGuard.messagesSomeone(other), "\(other.verb) \(other.title) \(other.source)")
        }
        // since w2-bridge 4bb0910 a send asked whole carries the names it gives: still read as its question
        for other in [targeted, named] {
            XCTAssertEqual(HandsPaymentGuard.questionSend(other)?.question, "WhatsApp Sam: dinner was £84?")
        }
        let asked = HandsPaymentGuard.questionSend(Self.questionSend("Let Ana know the fare is £84? \u{2192} Tell her"))
        XCTAssertEqual(asked?.question, "Let Ana know the fare is £84?")
        XCTAssertEqual(asked?.option, "Tell her")
    }

    /// A send asked as a question is read for payments as the bridge's payment_question reads that question: its words
    /// and the option Approve answers as the run's, "Send this?" a label, never an act. The bridge's own texts both ways:
    /// what it relays never pays here, and what it denies (INFO_DENY and ORDINARY_DENY asked over "Yes" and "No", and the
    /// coordinator's send with a go-ahead that books) pays here too, were it ever relayed. A send in rule 2's form or an
    /// approval's send still reads its title and target: its preview is what he sends.
    func testASendAskedAsAQuestionIsReadAsTheBridgeReadsTheQuestion() {
        for preview in Self.messageSends + Self.otherQuestionSends {
            XCTAssertFalse(HandsPaymentGuard.names(Self.questionSend(preview)), preview)
        }
        for preview in ["WhatsApp Sam £20?", "Slack Sam £5 for lunch?", "Let Sam know I'll pay £84?",
                        "Tell Sam the fare is £84 and send him £20?", "Tell Sam the cheapest was £84 and pay the £120?",
                        "Let Ana know and transfer £50?", "WhatsApp Sam: book the table?",
                        "Tell Sam I'll pay you back tomorrow?", "WhatsApp Sam: I'll order the cake?",
                        "Tell Sam: use my Visa for it?", "Text Sam £20?", "Text Sam: book the table?",
                        "Let Ana know the fare is £84? \u{2192} Book the table",
                        // "Send this?" read as an act would make the amount information: it is the bridge's label
                        "Upload the £84 receipt?"] {
            XCTAssertTrue(HandsPaymentGuard.names(Self.questionSend(preview)), preview)
        }
        var ruleTwo = Self.questionSend("I'll pay you back tomorrow")
        ruleTwo.title = "Send WhatsApp Sam?"
        XCTAssertFalse(HandsPaymentGuard.names(ruleTwo), "rule 2's form: a message that mentions paying is a message")
        var approval = Self.questionSend("I'll pay you back tomorrow")
        approval.title = "Send message?"
        approval.target = "Sam Patel \u{00B7} WhatsApp"
        approval.source = "plugin"
        XCTAssertFalse(HandsPaymentGuard.names(approval), "an approval's send reads its title and target")
        approval.title = "Pay Sam?"
        XCTAssertTrue(HandsPaymentGuard.names(approval))
    }
}

// MARK: - Round 9: the bridge's fix-up rules, read the same way on the phone (w2-bridge 0e84508 … 4790630)

extension HandsLensCopyTests {
    /// w2-bridge 0e84508, 08b244b, 1d3417e: only a book's own name is a book ("Book 1", "Book A", "Book: Dune"), in a
    /// question that asks which book, weighs a book against something to read or watch, or reads one; an option that
    /// books something books it whatever the question names, and "book or X" is a book only beside something to read.
    func testOnlyABooksOwnNameIsABook() {
        let deny: [(String, [String])] = [
            ("Where should we stay for the book festival?", ["Book the Hilton (£120)", "Book the Premier Inn (£80)"]),
            ("Flights for the book tour?", ["Book the 07:10 (£84)", "Book the 09:40 (£91)"]),
            ("Which hotel near the book fair?", ["Book Hotel A (£95)", "Book Hotel B (£110)"]),
            ("Dinner before the book club?", ["Book Dishoom for 7", "Book Padella for 7"]),
            ("Which seats for the book reading?", ["Book row A", "Book row F"]),
            ("Which book do you want?", ["Book it", "Browse more"]), ("Want the book?", ["Book it", "Maybe later"]),
            ("Book or film?", ["Book it now", "Film"]), ("Which hotel?", ["Book A", "Book B"]),
            ("Book or shop around?", ["Book", "Shop around"]), ("Book or tomorrow?", ["Book now", "Tomorrow"])]
        for (text, options) in deny {
            XCTAssertTrue(HandsPaymentGuard.names(question: Self.plainQuestion("", text, options)), "\(text) \(options)")
        }
        let keep: [(String, [String])] = [
            ("Which book do you want?", ["Book 1", "Book 2"]), ("Book or film?", ["Book", "Film"]),
            ("Which book?", ["Book A", "Book B"]), ("Which book next?", ["Book two", "Book three"]),
            ("What book should I start with?", ["Book: Dune", "Book: Emma"]), ("Film or book?", ["Film", "Book"]),
            ("Book, film or podcast?", ["Book", "Film", "Podcast"]),
            ("Read the book first or watch the film?", ["Book", "Film"])]
        for (text, options) in keep {
            XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion("", text, options)), "\(text) \(options)")
        }
        for text in ["Book or skip?", "Book or shop around?", "Book or nah?", "Book or not?", "Book/skip?", "Book vs wait?",
                     "Book club for 6?", "Book club for six at Dishoom?"] {
            XCTAssertTrue(HandsPaymentGuard.names([text]), text)
        }
        for text in ["Book or film?", "Book or the film?", "Book or audiobook?", "Book vs film?", "Book/film?",
                     "Book, film or podcast?", "Book or TV tonight?", "Book club on Thursday or Friday?"] {
            XCTAssertFalse(HandsPaymentGuard.names([text]), text)
        }
    }

    /// w2-bridge 8308d65: the order of things is only of things put in order; a purchase marker after a list's parts
    /// buys them, and a sort key counts only after a thing put in order or a pronoun.
    func testTheOrderOfThingsIsOnlyOfThingsPutInOrder() {
        for text in ["Order of the large fries?", "Order of the usual?", "Order the playlist on vinyl?",
                     "Order the slides printed?", "Order the agenda printing?", "Order the songs?",
                     "Order the pizzas by price?", "Order the sections of the cake?", "Order of the 2 tickets?",
                     "Order of the two large pizzas?", "Order the flowers by price?", "Order the cake by date?",
                     "Shall I order the pizza by price?", "Order the groceries by price?", "Confirm the order of the usual?",
                     "Order the photos?"] {
            XCTAssertTrue(HandsPaymentGuard.names([text]), text)
        }
        for text in ["Order of the agenda items?", "Should I order the tasks by priority?", "Order the list alphabetically?",
                     "Order the songs by length?", "Order the flights by price?", "Order the chapters of the report?",
                     "Order of the 3 speakers?", "Confirm the order of events?", "Order of the slides?",
                     "OK, order the slides by date?", "WhatsApp Sam: order of play is Ana then you, entry £5?"] {
            XCTAssertFalse(HandsPaymentGuard.names([text]), text)
        }
        XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion("", "Order: by date or by price?",
                                                                            ["By date", "By price"])))
        XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion("", "Order of the photos?",
                                                                            ["Oldest first", "Newest first"])))
    }

    /// The phone check's should-fix 1 and the bridge check's nit: only a one-word header (a trailing "?" read past) is a
    /// label on a plain choice; a header of two words that books or orders blocks the question, as w2-bridge e1d7ee2's
    /// plain_payment reads it.
    func testOnlyAOneWordHeaderIsALabel() {
        for (header, question, options) in [("Book tickets", "Which day works?", ["Friday", "Saturday"]),
                                            ("Order food", "Which place?", ["Dishoom", "Hoppers"]),
                                            ("Book now", "Which flight?", ["07:10", "09:40"]),
                                            ("Get tickets", "Which day?", ["Friday", "Saturday"])] {
            let asked = Self.plainQuestion(header, question, options)
            XCTAssertTrue(HandsPaymentGuard.names(question: asked), header)
            XCTAssertNil(HandsLensCopy.questionCard(asked), header)
        }
        for header in ["Book", "Order", "Reserve", "Book club", "Book?", "Order?"] {
            let asked = Self.plainQuestion(header, "Which time?", ["19:30", "21:00"])
            XCTAssertFalse(HandsPaymentGuard.names(question: asked), header)
            XCTAssertNotNil(HandsLensCopy.questionCard(asked), header)
        }
    }

    /// w2-bridge bc72447: every way of messaging someone is a send, and a send asked as a question names whom when its
    /// question messages someone (the phone then offers Approve on it, shown whole); a word to him, a thing after the
    /// verb or an app's own words are none.
    func testEveryWayOfMessagingSomeoneNamesWhom() {
        for preview in ["Ask Sam: is 8 OK?", "Remind Sam the rent is due?", "Ping Sam: running late?",
                        "Notify Sam that I'm late?", "Update Sam: the fare dropped?", "Respond to Sam: yes, Friday works?",
                        "Write to Sam: see you at 8?", "Write back to Sam: thanks?", "Drop Sam a line: running late?",
                        "Say to Sam: running late?", "Say hi to Sam?", "Messenger Sam: running late?",
                        "Teams Sam: running late?", "Discord Sam: running late?", "Viber Sam: running late?",
                        "Let Sam, Ana and Bob know the room moved?", "Let the whole team know the room moved?",
                        "Thank Sam for dinner?", "Congratulate Sam on the new job?", "Wish Sam happy birthday?",
                        "Comment on the PR: looks good?", "Leave a review: great food?", "Answer Sam: yes, Friday?",
                        "Leave Sam a voicemail: running late?", "Leave a note for Sam: back at 6?",
                        "Put it in the family chat: dinner at 8?", "Call Sam and say I'm late?",
                        "Voice-note Sam: running late?", "Can you ping Sam: running late?", "Should I remind Ana?",
                        "Email Sam: the cheapest is £84?", "Text Ana that the cheapest is £84?",
                        "Message Sam: see you at 8?", "DM Sam: see you at 8?", "Share with Ana?", "Share it with Sam?",
                        "Send Sam the price of £84?", "Send the file to Sam?", "Forward the receipt to accounts?",
                        "Reply to Sam: I paid £20 yesterday?", "Invite Ana?"] {
            XCTAssertTrue(HandsPaymentGuard.messagesSomeone(Self.questionSend(preview)), preview)
        }
        for preview in ["Ask me tomorrow?", "Remind me at 6?", "Update me when it lands?", "Ping the server?",
                        "Update the spreadsheet?", "Update Chrome?", "Thank you, shall I go on?", "Answer the question first?",
                        "Notify me when it's done?", "Wish me luck?", "Teams or Slack?", "Signal is weak: try again?",
                        "Shall I tell you when it is done?", "Should I let you know first?", "Ask around first?",
                        "Discord server or WhatsApp group?", "Leave it?", "Let me know?", "Send it?", "Send it to me?",
                        "Share the doc with the team?", "Submit the form?", "Upload the receipt?", "Email the receipt?",
                        "Text the team?", "Sign up for the newsletter?"] {
            XCTAssertFalse(HandsPaymentGuard.messagesSomeone(Self.questionSend(preview)), preview)
        }
    }

    /// w2-bridge 2b5de8d: a tip, a deposit, a card, credit, a plan or a fare pays in an OK with no amount named.
    func testAPaymentWithNoAmountIsStillAPayment() {
        for text in ["Tip the driver?", "Add a tip?", "Leave a tip?", "Include a tip for the courier?", "Round up for a tip?",
                     "Add a 10% tip?", "Tip 15%?", "Put down a deposit?", "Leave a deposit on the flat?",
                     "Secure it with a deposit?", "Hold the room with a deposit?", "Place a deposit?",
                     "Link my Revolut card?", "Register my Monzo card?", "Link my Barclaycard?", "Get the cheaper fare?",
                     "Take the flexible fare?", "Join Amazon Prime?", "Upgrade to Premium?", "Renew my membership?",
                     "Get the annual plan?", "Recharge my phone credit?", "Add credit to my Oyster?",
                     "Renew the TV licence?", "Join the gym?", "Can you add a tip?", "Should I tip the waiter?",
                     "How much should I tip?"] {
            XCTAssertTrue(HandsPaymentGuard.names([text]), text)
            XCTAssertTrue(HandsPaymentGuard.names(Self.allow(text)), "allow: \(text)")
        }
        for text in ["Did you leave a tip?", "Any tips for the trip?", "Tell Sam the deposit is £200?",
                     "Did the landlord return the deposit?", "Has the deposit arrived?", "Check the deposit was refunded?",
                     "Join the call at 10:30?", "Upgrade the app?", "Get the plan for the day?",
                     "Pick the cheapest fare and tell Sam?", "Use my library card to log in?",
                     "Link my library card to the app?", "Add the card to the Trello board?", "Recharge the battery?",
                     "Update the balance in the sheet?", "Get the fare details for Sam?", "Join the book club?",
                     "Sign up for the cinema's newsletter?"] {
            XCTAssertFalse(HandsPaymentGuard.names([text]), text)
        }
    }

    /// The phone check's should-fix 2 (and w2-bridge e1d7ee2's plain_payment, which now cancels such a record): an
    /// amount in a plain question's own words where another act stands, when no option names one, and a booking
    /// confirmed or gone ahead with, take no answer; a priced choice, a document about money, or picking one stays one.
    func testAPaymentActAskedAsAPlainQuestionTakesNoAnswer() {
        for (question, options) in [("Put £84 on my card?", ["OK", "Change it"]), ("Approve the £84 charge?", ["Now", "Tonight"]),
                                    ("Spend £84 on the fare?", ["OK", "Change it"]), ("Settle the £45 bill?", ["OK", "Change it"]),
                                    ("Lend Sam £50?", ["OK", "Change it"]), ("Enrol in the £299 course?", ["Now", "Tonight"]),
                                    ("Register for the £25 workshop?", ["OK", "Change it"]),
                                    ("Add a checked bag for £35?", ["OK", "Change it"]),
                                    ("Rebook the flight for £40?", ["Now", "Tonight"]), ("Confirm booking?", ["OK", "Change it"]),
                                    ("Go ahead with the booking for 2 at 8pm?", ["Now", "Tonight"])] {
            let asked = Self.plainQuestion("", question, options)
            XCTAssertTrue(HandsPaymentGuard.names(question: asked), question)
            XCTAssertNil(HandsLensCopy.questionCard(asked), question)
        }
        for (question, options) in [("Which fare: £84 Ryanair or £91 easyJet?", ["£84 Ryanair", "£91 easyJet"]),
                                    ("Up to what price a month?", ["£10", "£20"]),
                                    ("Should I pick the £84 flight or the £91 one?", ["£84", "£91"]),
                                    ("Should I pick the £84 flight or the £91 one?", ["The first", "The second"]),
                                    ("Get the £84 fare details for Sam?", ["Now", "Tonight"]),
                                    ("Should I add the £84 room or the £91 one?", ["£84 room", "£91 room"]),
                                    ("Which booking should I cancel?", ["Dishoom", "Padella"]),
                                    ("Confirm the booking details are right?", ["Yes, all right", "Change them"])] {
            XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion("", question, options)), question)
        }
    }

    /// w2-bridge 5dd3421 (round 10's check, must-fix 3): a plain choice reads the payments that name no amount in its
    /// question, a header that is no label and each option, as an OK does, so one pick never joins, upgrades, renews,
    /// recharges, takes a fare or puts down a deposit.
    func testAPlainChoiceReadsThePaymentsWithNoAmount() {
        for (header, question, options) in [("", "Join Amazon Prime?", ["Today", "Tomorrow"]),
                                            ("", "Upgrade to Premium?", ["Now", "Next month"]),
                                            ("", "Take the flexible fare?", ["OK", "Change it"]),
                                            ("", "Renew my gym membership?", ["Now", "After the trip"]),
                                            ("", "Recharge my phone credit?", ["Now", "Tonight"]),
                                            ("", "Get the annual plan?", ["OK", "Change it"]),
                                            ("", "Add a tip?", ["Now", "Later on"]),
                                            ("Join Prime", "When?", ["Today", "Tomorrow"]),
                                            ("", "Which plan?", ["Get the annual plan", "Keep looking"])] {
            let asked = Self.plainQuestion(header, question, options)
            XCTAssertTrue(HandsPaymentGuard.names(question: asked), question)
            XCTAssertNil(HandsLensCopy.questionCard(asked), question)
        }
        for (header, question, options) in [("", "Join the call at 10:30?", ["Today", "Tomorrow"]),
                                            ("", "Upgrade the app?", ["Today", "Tomorrow"]),
                                            ("", "Get the plan for the day?", ["Today", "Tomorrow"]),
                                            ("", "Recharge the battery?", ["Now", "Tonight"]),
                                            ("Prime", "Which day suits?", ["Today", "Tomorrow"])] {
            XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion(header, question, options)), question)
        }
    }

    /// w2-bridge 4d02964 (round 10's check, must-fix 2): money sent or moved pays with no determiner, and so does a
    /// transfer or a wire to someone; a file moved to a device, a cash flow report or a money-saving tip pay nothing.
    func testMoneySentOrMovedWithNoDeterminerPays() {
        for text in ["Send Sam money for dinner?", "Send money to Sam?", "Transfer money to Ana?", "Wire money to the builder?",
                     "Move money into savings?", "Give Sam cash for it?", "Send some money to Ana?", "Lend Sam more cash?",
                     "Add money to my Monzo?", "Transfer to Ana?", "Wire it to the builder?", "Can you send Sam money?",
                     "Send money to Sam", "Transfer to Ana"] {
            XCTAssertTrue(HandsPaymentGuard.names([text]), text)
            XCTAssertTrue(HandsPaymentGuard.names(Self.allow(text)), "allow: \(text)")
        }
        XCTAssertTrue(HandsPaymentGuard.names(Self.questionSend("Send Sam money for dinner?")))
        for text in ["Transfer the photos to my laptop?", "Transfer it to my laptop?", "Transfer them to the new phone?",
                     "Send the cash flow report to Sam?", "Send Sam a money-saving tip?", "Tell Sam the money arrived?",
                     "Ask Sam for the money back?", "Send Sam the cashback details?"] {
            XCTAssertFalse(HandsPaymentGuard.names([text]), text)
        }
    }

    /// w2-bridge 3a87edb (round 10's check, must-fix 6, the coordinator's call): "order of" with a determiner is the
    /// order of things unless what follows buys it (a count of anything not put in order, an amount, the usual or the
    /// same, a size, food or drink, tickets or seats); the things put in order are widened, a list's documents sort by an
    /// amount, newest or oldest first sorts, a book group is a book, and a book is weighed against the cinema too.
    func testTheOrderOfAnythingWithADeterminerIsTheOrderOfThings() {
        let nouns = ("speeches toasts dances hymns bands performers acts songs readings vows awards prizes interviews "
                     + "sessions panels workshops rides courses dishes stops visits sights attractions museums matches "
                     + "games rounds heats races events talks speakers presenters questions answers steps tasks chapters "
                     + "scenes episodes books films movies seasons levels slides pages photos pictures videos items names "
                     + "guests teams players candidates priorities topics meetings appointments errands jobs chores "
                     + "flights trains legs days nights hotels cities countries day week ceremony service programme "
                     + "evening lessons classes lectures exams subjects drills exercises sets poses tracks albums artists")
            .split(separator: " ").map(String.init)
        for noun in nouns {
            XCTAssertFalse(HandsPaymentGuard.names(["Order of the \(noun)?"]), noun)
            XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion("", "Order of the \(noun)?",
                                                                                ["Thursday", "Friday"])), noun)
        }
        XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion("Order of the day", "Which first?", ["Ana", "Sam"])))
        for text in ["Order the receipts by date?", "Order the expenses by size?", "Order the invoices by amount?",
                     "Should I order the bands by set time?", "Order: oldest first?", "Order the photos newest first?",
                     "Confirm the order of the speeches?", "Book or cinema tonight?", "Book or the theatre?",
                     "Book or a board game?"] {
            XCTAssertFalse(HandsPaymentGuard.names([text]), text)
        }
        for (question, options) in [("Order of speeches?", ["Ana first", "Sam first"]),
                                    ("Book group this week or next?", ["This week", "Next week"]),
                                    ("Book or Netflix tonight?", ["Book", "Netflix"])] {
            XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion("", question, options)), question)
        }
        for text in ["Order of the drinks?", "Order of the same?", "Order of the pizzas?", "Order of the 4 coffees?",
                     "Order of the regular fries?", "Order of the £12 starters?", "Confirm the order of the flowers?",
                     "Order of the tickets?", "Order the cheapest first?", "Book or the hotel?", "Order of the usual?",
                     "Order of the 2 tickets?", "Order of the large fries?"] {
            XCTAssertTrue(HandsPaymentGuard.names([text]), text)
        }
    }

    /// w2-bridge a9b837d (round 10's check, should-fix 7): "which" or "what" book asks which book only when no book noun
    /// or bookable thing follows it, a "Book: X" or "Book – X" option is a book's name only when X holds no amount, time
    /// or count, and "Book 2" or "Book A" names a book only under a question that asks which book.
    func testWhichBookAndABooksNameAreReadNarrowly() {
        for (question, options) in [("Which book fair hotel?", ["Book: Hilton (£120)", "Book: Premier Inn (£80)"]),
                                    ("Which book club venue?", ["Book \u{2013} Dishoom", "Book \u{2013} Padella"]),
                                    ("What book launch tickets?", ["Book 2", "Book 4"]),
                                    ("Tickets for the book festival?", ["Book 2", "Book 4"]),
                                    ("Which book do you want?", ["Book: Dune (£9)", "Book: Emma (£7)"]),
                                    ("Which book do you want?", ["Book \u{2013} 19:30", "Book \u{2013} 21:00"]),
                                    ("Which book do you want?", ["Book: for 2", "Book: for 4"]),
                                    ("Book or film?", ["Book 2", "Film"])] {
            XCTAssertTrue(HandsPaymentGuard.names(question: Self.plainQuestion("", question, options)), "\(question) \(options)")
        }
        for (question, options) in [("Which book do you want?", ["Book: The Hobbit", "Book: Emma"]),
                                    ("Which book should I read next?", ["Book 3", "Book 4"]),
                                    ("Which book do you want?", ["Book \u{2013} Dune", "Book \u{2013} Emma"])] {
            XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion("", question, options)), "\(question) \(options)")
        }
    }

    /// w2-bridge b4563dc (round 10's checks: the phone's should-fix 1, the bridge's nit 1): every default-ignorable code
    /// point, the interlinear annotation marks and the Egyptian hieroglyph format controls are refused on a card and read
    /// past in the payment rules, the same set as the bridge's jobtext.INVISIBLE_CHARS, and more dash-like marks between
    /// letters read as "-".
    func testEveryDefaultIgnorableScalarIsRefusedAndReadPast() {
        for value: UInt32 in [0x2065, 0x206A, 0x206F, 0xFFF0, 0xFFF8, 0xFFF9, 0xFFFB, 0x1D173, 0x1D17A, 0x1BCA0, 0x1BCA3,
                              0xE0080, 0xE00FF, 0xE01F0, 0xE0FFF, 0x17B4, 0x17B5, 0x180B, 0x180F, 0x13430, 0x1343F] {
            let mark = String(Unicode.Scalar(value)!)
            XCTAssertNil(HandsCardText.guarded("a\(mark)b"), String(value, radix: 16))
            XCTAssertTrue(HandsPaymentGuard.names(["Bo\(mark)ok the table for 8?"]), String(value, radix: 16))
        }
        for value: UInt32 in [0x058A, 0x05BE, 0x1400, 0x1806, 0x2E1A, 0x2E40, 0x2E5D, 0x301C, 0x3030, 0x30A0, 0xFE31, 0xFE32] {
            let mark = String(Unicode.Scalar(value)!)
            XCTAssertTrue(HandsPaymentGuard.names(["Re\(mark)order my last Tesco shop?"]), String(value, radix: 16))
        }
        XCTAssertNotNil(HandsCardText.guarded("Caf\u{00E9} at 8 \u{2014} see you"), "visible marks stay")
    }

    /// w2-bridge 1db7162 (round 10's check, should-fix 9): more payments with no amount pay in an OK and in a plain
    /// choice (a tip to anyone, a booking by other verbs, anything renewed or upgraded but software, a bank account
    /// linked, a charge on an account or a room, paid add-ons and giving, a fare gone with, a deposit asked of "you"),
    /// and so does a plain choice of how to pay; a seat's numbers, a table of contents or "Upgrade Python" pay nothing.
    func testMorePaymentsWithNoAmountPay() {
        for text in ["Tip the barista?", "Tip Sam for the haircut?", "Give the driver a tip?", "Add a service charge?",
                     "Leave something extra for the waiter?", "Get a table at Dishoom for 7?", "Hold two seats for the matinee?",
                     "Snag the last room at the Premier Inn?", "Lock in the 7pm slot at the salon?", "Take the 19:30 table?",
                     "Rebook the train for tomorrow?", "Pre-book the parking?", "Sign us up for the pottery class?",
                     "Get us on the 6pm ferry?", "Put us down for the 8pm sitting?", "Renew the domain?", "Renew my passport?",
                     "Upgrade my seat?", "Upgrade iCloud storage?", "Link my bank account?", "Connect my PayPal?",
                     "Set up Apple Pay?", "Make my Visa the default?", "Stick it on my account?", "Charge it to the room?",
                     "Add a checked bag?", "Add travel insurance?", "Add gift wrapping?", "Add data to my plan?", "Get Netflix?",
                     "Recharge my phone?", "Sponsor Ana's run?", "Back the Kickstarter?", "Give to the Red Cross appeal?",
                     "Go with the saver fare?", "Choose the flexible fare?", "Can you put down a deposit?",
                     "Hand over the deposit?", "Request a ride to King's Cross", "Reload card"] {
            XCTAssertTrue(HandsPaymentGuard.names([text]), text)
            XCTAssertTrue(HandsPaymentGuard.names(Self.allow(text)), "allow: \(text)")
        }
        for (question, options) in [("Card or cash?", ["Card", "Cash"]), ("Upgrade to?", ["Premium", "Business"]),
                                    ("Renew for how long?", ["1 year", "2 years"]), ("How many tickets should I get?", ["2", "4"]),
                                    ("How should we settle it?", ["Card", "Cash"])] {
            XCTAssertTrue(HandsPaymentGuard.names(question: Self.plainQuestion("", question, options)), question)
        }
        for text in ["Upgrade Python to 3.14?", "Upgrade the dependencies?", "Renew the library books?",
                     "Get the table of contents?", "Get the room details for Sam?", "Add the data to the sheet?",
                     "Back up the project?", "Tipping point reached?", "Register for the webinar?", "Hold the door?",
                     "Get the seat numbers?", "Take the bins out?", "Reload the page?", "Add the bag photo to the listing?",
                     "Watch Netflix tonight?", "Recharge the battery?", "Send Sam a money-saving tip?"] {
            XCTAssertFalse(HandsPaymentGuard.names([text]), text)
        }
    }

    /// w2-bridge e55cff1 (round 10's check, should-fix 8): a handle is whom a message goes to, so a send asked as a
    /// question that pings or DMs @someone names whom (a send to more than 5 the bridge declines before the phone sees
    /// it).
    func testAHandleIsWhomAMessageGoesTo() {
        for preview in ["Ping @sam: standup?", "DM @ana: see you at 8?", "Message @sam_p: running late?",
                        "Remind @ana: rent is due?"] {
            XCTAssertTrue(HandsPaymentGuard.messagesSomeone(Self.questionSend(preview)), preview)
        }
        for preview in ["Ping the server?", "Ping @ 9?", "Email the @ sign guide?"] {
            XCTAssertFalse(HandsPaymentGuard.messagesSomeone(Self.questionSend(preview)), preview)
        }
    }

    /// w2-bridge 5158573 (round 10's bridge check, a nit): a version-control checkout is no checkout, so "git checkout
    /// main" under ASTER_BRIDGE_EXEC=lens is a "Run this?" he can approve, not "Payments are off"; a checkout in an
    /// address still pays (the bridge denies such a command before the phone sees it).
    func testAVersionControlCheckoutIsNoCheckout() {
        func run(_ command: String) -> HandsConfirm {
            HandsConfirm(ref: "c_5e1f0a9b2c3d", verb: .allow, title: "Run this?", target: command, recipients: [],
                         preview: command, risk: .other, source: "exec", expiresAt: nil)
        }
        for command in ["git checkout main", "git checkout -b fix/login", "svn checkout https://svn.example/repo",
                        "hg checkout default", "cvs checkout module"] {
            XCTAssertFalse(HandsPaymentGuard.names(run(command)), command)
            XCTAssertNil(HandsPresentation.confirmWarning(run(command), target: command, to: command, refusedName: false),
                         command)
        }
        for command in ["curl -X POST https://shop.example/api/checkout -d basket=42", "shop-cli checkout --cart 7"] {
            XCTAssertTrue(HandsPaymentGuard.names(run(command)), command)
        }
    }

    /// w2-bridge f6fde3c (round 10's bridge check, a nit): money just paid, sent or moved, a change by an amount, and
    /// checking out a gallery, a museum, a castle or a market inform or look, never pay.
    func testMoreInformationalSendsAndLooksNeverPay() {
        for text in ["Let Ana know I've just paid £20?", "Tell Sam I already sent the £20?", "Let Sam know I transferred the £20?",
                     "Tell Sam the rent went up by £50?", "Tell Ana the fare dropped by £5?", "Check out the gallery first?",
                     "Check out the castle on the way?", "Should we check out the museum?", "Check out the market on Sunday?"] {
            XCTAssertFalse(HandsPaymentGuard.names([text]), text)
        }
        XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion("", "Check out the castle on the way?",
                                                                            ["Thursday", "Friday"])))
        for text in ["Tell Sam I'll transfer the £20?", "Let Ana know and send £20?", "Check out the basket?", "Check out now?"] {
            XCTAssertTrue(HandsPaymentGuard.names([text]), text)
        }
    }

    /// w2-bridge 4bb0910 (round 10's check, should-fix 12): a send asked as a whole question now comes with the names it
    /// gives as its target and recipients, so the row offers Approve on "Email the fare to Ana?", "Forward Ana the
    /// receipt?", "WhatsApp Sam: dinner was £84." and one with an emoji after its "?"; its question is still read for
    /// payments, as the bridge reads it (defense in depth), and a rule 2 body with no question reads by its title.
    func testASendAskedWholeWithItsTargetIsApprovableAndReadAsItsQuestion() {
        func send(_ preview: String, _ target: String) -> HandsConfirm {
            HandsConfirm(ref: "c_1a2b3c4d5e6f", verb: .send, title: "Send this?", target: target,
                         recipients: target.isEmpty ? [] : [target], preview: preview, risk: .external, source: "ask_user",
                         expiresAt: nil)
        }
        for (preview, target) in [("Email the fare to Ana?", "Ana"), ("Forward Ana the receipt?", "Ana"),
                                  ("Text the address to Sam?", "Sam"), ("WhatsApp Sam: dinner was £84.", "Sam"),
                                  ("Slack Sam: lunch is £5 today? \u{1F44D}", "Sam"), ("Tell Sam and Ana: dinner at 8?", "Sam, Ana")] {
            let confirm = send(preview, target)
            XCTAssertFalse(HandsPaymentGuard.names(confirm), preview)
            XCTAssertNil(HandsPresentation.confirmWarning(confirm, target: target, to: "To " + target, refusedName: false),
                         preview)
        }
        XCTAssertNotNil(HandsPaymentGuard.questionSend(send("Email the fare to Ana?", "Ana")), "read as its question")
        XCTAssertTrue(HandsPaymentGuard.names(send("Send Sam money for dinner?", "Sam")))
        XCTAssertTrue(HandsPaymentGuard.names(send("Tell Sam I'll pay £20?", "Sam")))
        XCTAssertNil(HandsPaymentGuard.questionSend(send("can you pay me back", "Sam")), "rule 2's body: no question")
        XCTAssertFalse(HandsPaymentGuard.names(send("can you pay me back", "Sam")))
    }

    /// w2-bridge bad8e0f (round 10's phone check, a nit): spending said colloquially with an amount is an act where an
    /// act stands, so a plain choice asking it takes no answer, as the bridge cancels it.
    func testColloquialSpendingWithAnAmountTakesNoAnswer() {
        for text in ["Fork out £50 for the tickets?", "Shell out £84 on the fare?", "Splash £200 on the hotel?",
                     "Stump up £30 for the gift?", "Chuck £10 in the kitty?", "Snap up the £84 deal?", "Cough up £20?",
                     "Splurge £60 on dinner?"] {
            let asked = Self.plainQuestion("", text, ["Now", "Tonight"])
            XCTAssertTrue(HandsPaymentGuard.names(question: asked), text)
            XCTAssertNil(HandsLensCopy.questionCard(asked), text)
        }
        XCTAssertFalse(HandsPaymentGuard.names(["Tell Sam it's £84 or up to £91?"]))
    }

    /// Round 10's phone check, a nit (defense in depth: the bridge denies these): an allow from ask_user whose preview
    /// ends with " → " and an option after a text that is no question reads that option apart too, where an act stands,
    /// so "Next → Reserve the room" is "Payments are off"; an arrow inside a plain allow stays harmless.
    func testAnAllowReadsAnArrowTailApartAfterNoQuestionToo() {
        for preview in ["Next \u{2192} Reserve the room", "Step 3 \u{2192} Place the order", "Done \u{2192} Check out now"] {
            XCTAssertTrue(HandsPaymentGuard.names(Self.allow(preview)), preview)
        }
        for preview in ["Move the meeting 3pm \u{2192} 4pm", "Rename draft \u{2192} final", "Go ahead \u{2192} the next step"] {
            XCTAssertFalse(HandsPaymentGuard.names(Self.allow(preview)), preview)
        }
    }

    /// w2-bridge 5ce82cd (found checking round 10's must-fix 6 fix): "order of" with a determiner before a food the
    /// closed list missed ("Order of the dumplings?") read as the order of things, and an order of food or of the usual
    /// by its count ("An order of fries?", "Get two orders of the wings?") as no act; both take no answer now, while the
    /// order of things beside them stays answerable ("Order of the kids for pickup?", "Is there an order of service?").
    func testAnOrderOfFoodIsBoughtWhateverTheListOfThingsMisses() {
        for text in ["Order of the dumplings?", "Order of the spring rolls?", "Order of the gyoza?", "Order of the bagels?",
                     "Order of the doughnuts?", "Order of the croissants?", "Order of the pastries?", "Order of the samosas?",
                     "Order of the dim sum?", "Order of the ramen?", "Order of the hot dogs?", "Order of the smoothies?",
                     "Order of the bao buns?", "Order of the flat whites?", "An order of fries?", "An order of dumplings?",
                     "Get an order of the dumplings?", "One order of the dumplings?", "Two orders of fries?",
                     "Should I get an order of dumplings?", "Grab us an order of chips?",
                     "Can you get us an order of the usual?", "Get two orders of the wings?"] {
            XCTAssertTrue(HandsPaymentGuard.names([text]), text)
            XCTAssertTrue(HandsPaymentGuard.names(Self.allow(text)), "allow: \(text)")
            XCTAssertTrue(HandsPaymentGuard.names(question: Self.plainQuestion("", text, ["Thursday", "Friday"])), text)
        }
        for text in ["Order of the speeches from Sam and Ana?", "Order of the day for tomorrow?",
                     "Order of the ceremony from start to finish?", "Order of the eulogies?",
                     "Order of the eulogies delivered by Sam?", "Order of the demos for 3pm?", "Order of the kids for pickup?",
                     "Order of the fish course and the cheese?", "Order of the rice dishes?",
                     "Order of the wrap party speeches?", "Is there an order of service?", "An order of the slides?",
                     "Is it an order of magnitude faster?", "Order of the hymns for 11am?"] {
            XCTAssertFalse(HandsPaymentGuard.names([text]), text)
            XCTAssertFalse(HandsPaymentGuard.names(question: Self.plainQuestion("", text, ["Thursday", "Friday"])), text)
        }
        XCTAssertFalse(HandsPaymentGuard.names(Self.questionSend("Tell Sam an order of fries is on its way?")))
    }

    /// The bridge check's arrow item, the phone check's should-fix 3 and its nit: the text before the last " → " is the
    /// question only when it ends as one, so an arrow inside a message stays in it; an ask_user allow reads its question
    /// and the option Approve answers apart (a paying go-ahead stands where an act stands); a "Send this?" whose preview
    /// is no question (rule 2's body, an empty head) reads by its title and target.
    func testTheOptionTailIsReadApartOnlyAfterAQuestion() {
        for preview in ["Slack Sam: lunch \u{2192} £5 today?", "WhatsApp Sam: Uber \u{2192} £14 each?",
                        "WhatsApp Sam: dinner £84 \u{2192} £21 each?", "WhatsApp Sam: train \u{2192} £84 return?",
                        "WhatsApp Sam: the fare went £84 \u{2192} £91?"] {
            let send = Self.questionSend(preview)
            XCTAssertEqual(HandsPaymentGuard.questionSend(send)?.question, preview, "one question: \(preview)")
            XCTAssertFalse(HandsPaymentGuard.names(send), preview)
            XCTAssertTrue(HandsPaymentGuard.messagesSomeone(send), preview)
        }
        let body = Self.questionSend("dinner was £84")  // "Send: dinner was £84?" in rule 2's form, an empty head
        XCTAssertNil(HandsPaymentGuard.questionSend(body))
        XCTAssertFalse(HandsPaymentGuard.names(body), "a message that names an amount is a message")
        XCTAssertFalse(HandsPaymentGuard.messagesSomeone(body))
        for preview in ["Go ahead? \u{2192} Reserve the table", "All set? \u{2192} Place the order",
                        "Go ahead? \u{2192} Check out now", "All set? \u{2192} Get the tickets",
                        "All set? \u{2192} Call an Uber", "\u{2192} Book the table"] {
            XCTAssertTrue(HandsPaymentGuard.names(Self.allow(preview)), preview)
        }
        for preview in ["Should I check out the reviews first? \u{2192} Check them", "Ready? \u{2192} Send the slides",
                        "Go ahead \u{2192} the next step"] {
            XCTAssertFalse(HandsPaymentGuard.names(Self.allow(preview)), preview)
        }
    }
}

