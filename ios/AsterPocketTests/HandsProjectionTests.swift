// Cloud bridge (P8b; design §5.3, crit B7): a machine job's board note, the context's machine line and its signature
// (Conversation/Logic/HandsProjection.swift). Synthetic jobs; nothing here has run against the bridge.

import XCTest

final class HandsProjectionTests: XCTestCase {
    private let utc = HandsLensClock(timeZone: TimeZone(identifier: "UTC")!, uses24Hour: true,
                                     locale: Locale(identifier: "en_GB"))

    private func job(_ state: HandsJobState, pending: HandsPending.Item? = nil, slotFull: Bool = false) -> HandsJob {
        var job = HandsJob(jobId: "job-1", no: 1, state: state, kind: .prices, label: "Flights WAW", understood: "flights",
                           createdAt: Date(timeIntervalSince1970: 0), limits: HandsKindLimits.of(.prices).limits)
        if let pending { job.pending = HandsPending(item: pending, decided: false) }
        job.waitingForSlot = slotFull
        return job
    }

    private let question = HandsQuestion(ref: "q1", header: "Airports", question: "Which airport?",
                                         options: ["Heathrow only", "Gatwick"], multi: false, other: false, expiresAt: nil)
    private let freeText = HandsQuestion(ref: "q2", header: "Name", question: "Which name on the booking?",
                                         options: [], multi: false, other: true, expiresAt: nil)

    private func confirm(_ verb: HandsConfirmVerb, risk: HandsRisk = .external) -> HandsConfirm {
        HandsConfirm(ref: "c1", verb: verb, title: "Send this?", target: "Sam Patel \u{00B7} gmail.com", recipients: ["Sam Patel"],
                     preview: "Running late", risk: risk, source: "message-send", expiresAt: nil)
    }

    func testRunningStatesInAppWordsOnly() {
        XCTAssertEqual(HandsProjection.jobNote(job(.queued), machineOnline: true, lensAvailable: true), .running,
                       "queued on an online machine: about to start")
        XCTAssertEqual(HandsProjection.jobNote(job(.queued), machineOnline: false, lensAvailable: true), .queuedOffline)
        XCTAssertEqual(HandsProjection.jobNote(job(.queued, slotFull: true), machineOnline: true, lensAvailable: true),
                       .waitingForSlot)
        XCTAssertEqual(HandsProjection.jobNote(job(.running), machineOnline: true, lensAvailable: true), .running)
        XCTAssertEqual(HandsProjection.jobNote(job(.running, slotFull: true), machineOnline: true, lensAvailable: true),
                       .waitingForSlot)
        XCTAssertEqual(HandsProjection.jobNote(job(.stalled), machineOnline: false, lensAvailable: true), .machineOffline)
        XCTAssertEqual(HandsProjection.jobNote(job(.cancelling), machineOnline: true, lensAvailable: true), .cancelling)
        XCTAssertEqual(HandsProjection.jobNote(job(.stopping), machineOnline: true, lensAvailable: true), .stopping)
    }

    func testWhatHeIsAskedFor() {
        XCTAssertEqual(HandsProjection.jobNote(job(.needsYou, pending: .question(question)), machineOnline: true,
                                               lensAvailable: true), .needsChoiceOnLens)
        XCTAssertEqual(HandsProjection.jobNote(job(.needsYou, pending: .question(question)), machineOnline: true,
                                               lensAvailable: false), .needsSpokenAnswer, "the lens off: asked aloud")
        XCTAssertEqual(HandsProjection.jobNote(job(.needsYou, pending: .question(freeText)), machineOnline: true,
                                               lensAvailable: true), .needsChoiceOnPhone, "no card for a free-text question")
        XCTAssertEqual(HandsProjection.jobNote(job(.needsYou, pending: .confirm(confirm(.send))), machineOnline: true,
                                               lensAvailable: true), .needsOKOnLens)
        XCTAssertEqual(HandsProjection.jobNote(job(.needsYou, pending: .confirm(confirm(.send))), machineOnline: true,
                                               lensAvailable: false), .needsOKOnPhone)
        XCTAssertEqual(HandsProjection.jobNote(job(.needsYou, pending: .confirm(confirm(.delete))), machineOnline: true,
                                               lensAvailable: true), .needsOKOnPhone, "deletes are phone-only (X cut)")
        XCTAssertEqual(HandsProjection.jobNote(job(.needsYou, pending: .confirm(confirm(.post, risk: .destructive))),
                                               machineOnline: true, lensAvailable: true), .needsOKOnPhone)
        var decided = job(.needsYou, pending: .question(question))
        decided.pending?.decided = true
        XCTAssertEqual(HandsProjection.jobNote(decided, machineOnline: true, lensAvailable: true), .running)
    }

    /// Design §5.10 (P8c): the History card words of a job. A result names its label, hero, label line, source and check
    /// time (never the 300-character summary); a private one only the label; a decision what he chose and to whom,
    /// never the preview.
    func testHistoryCardWordsNeverCarryPreviewOrSummary() {
        let source = HandsSource(name: "Google Flights", url: URL(string: "https://www.google.com/travel/flights")!)
        var result = HandsResult(hero: "£84", label: "Ryanair 07:10 STN",
                                 rows: [HandsResultRow(label: "easyJet 09:40", value: "£91")],
                                 summary: "Synthetic summary that stays on the phone.", sources: [source],
                                 checkedAt: Date(timeIntervalSince1970: 9 * 3600 + 14 * 60), confidence: .checked,
                                 isPrivate: false, stoppedAt: nil)
        XCTAssertEqual(HandsHistoryCopy.result(label: "Flights WAW", result: result, clock: utc),
                       "Machine: Flights WAW \u{2192} £84 \u{00B7} Ryanair 07:10 STN (Google Flights 09:14)")
        let fact = HandsHistoryCopy.fact(result, clock: utc)
        XCTAssertEqual(fact?.value, "£84")
        XCTAssertEqual(fact?.label, "Ryanair 07:10 STN")
        XCTAssertEqual(fact?.source, "Google Flights \u{00B7} 09:14")
        result.hero = ""
        XCTAssertNil(HandsHistoryCopy.fact(result, clock: utc), "no hero, no fact")
        XCTAssertEqual(HandsHistoryCopy.result(label: "Flights WAW", result: result, clock: utc),
                       "Machine: Flights WAW \u{2192} Ryanair 07:10 STN (Google Flights 09:14)")
        result.label = ""
        result.sources = []
        result.checkedAt = nil
        XCTAssertEqual(HandsHistoryCopy.result(label: "Flights WAW", result: result, clock: utc),
                       "Machine: Flights WAW (result on the phone)")
        XCTAssertEqual(HandsHistoryCopy.privateResult(label: "Flights WAW"), "Machine: Flights WAW (private result)")
        XCTAssertEqual(HandsHistoryCopy.failed(label: "Flights WAW", code: "blocked"),
                       "Machine: Flights WAW couldn't finish (blocked)")

        XCTAssertEqual(HandsHistoryCopy.answered(question, choice: 1), "Machine: answered \"Heathrow only\"")
        XCTAssertEqual(HandsHistoryCopy.answered(question, choice: nil), "Machine: answered a question", "free text")
        XCTAssertEqual(HandsHistoryCopy.answered(question, choice: 9), "Machine: answered a question")
        let secret = HandsQuestion(ref: "q3", header: "Card", question: "Which card?", options: ["Visa 4111 1111 1111 1111", "Other"],
                                   multi: false, other: false, expiresAt: nil)
        XCTAssertEqual(HandsHistoryCopy.answered(secret, choice: 1), "Machine: answered a question", "a sealed option stays out")
        XCTAssertEqual(HandsHistoryCopy.confirm(confirm(.send), approved: true), "Machine: approved a send to Sam Patel")
        XCTAssertEqual(HandsHistoryCopy.confirm(confirm(.post), approved: false), "Machine: declined a post to Sam Patel")
        XCTAssertEqual(HandsHistoryCopy.confirm(confirm(.delete), approved: true), "Machine: approved a delete")
        XCTAssertEqual(HandsHistoryCopy.confirm(confirm(.allow), approved: false), "Machine: declined a command")
        var hidden = confirm(.send)
        hidden.target = "Sam\u{202E}letaP"
        XCTAssertEqual(HandsHistoryCopy.confirm(hidden, approved: true), "Machine: approved a send", "a refused target stays out")
        for text in [HandsHistoryCopy.confirm(confirm(.send), approved: true), HandsHistoryCopy.answered(question, choice: 1)] {
            XCTAssertFalse(text.contains("Running late"), "never the preview")
        }
    }

    func testMachineLineAndSignature() {
        var machine = HandsMachine.never
        XCTAssertNil(HandsProjection.machineLine(machine: nil, halted: false, clock: utc))
        XCTAssertNil(HandsProjection.machineLine(machine: machine, halted: false, clock: utc))
        machine.state = .online
        XCTAssertEqual(HandsProjection.machineLine(machine: machine, halted: false, clock: utc), "Machine: online.")
        machine.state = .offline
        XCTAssertEqual(HandsProjection.machineLine(machine: machine, halted: false, clock: utc), "Machine: offline.")
        machine.lastSeen = Date(timeIntervalSince1970: 9 * 3600 + 20 * 60)
        XCTAssertEqual(HandsProjection.machineLine(machine: machine, halted: false, clock: utc), "Machine: offline since 09:20.")
        XCTAssertEqual(HandsProjection.machineLine(machine: machine, halted: true, clock: utc), "Machine: stopped by the user.")

        XCTAssertEqual(HandsProjection.signature(machine: nil, halted: false), "machine:none")
        XCTAssertEqual(HandsProjection.signature(machine: machine, halted: false), "machine:offline")
        XCTAssertEqual(HandsProjection.signature(machine: machine, halted: true), "machine:offline;halted")
        machine.lastSeen = Date()
        XCTAssertEqual(HandsProjection.signature(machine: machine, halted: false), "machine:offline", "times never count")
    }
}

// MARK: - Machine fixes (crash hunt, 26 Oct): the Tasks line names where the item is decided

extension HandsProjectionTests {
    /// The crash hunt's text-logic-4: the Tasks line names the place the coordinator sends the item to
    /// (HandsCoordinator.deliveryItem, HandsDeliveryPolicy.place). An OK goes on the lens only when its card there offers
    /// Approve; one whose card offers Decline only (a preview the card cannot show whole, a cut field, recipients its
    /// target line does not name, a send asked as a question, a payment) needs an OK on the phone, so the model never
    /// tells him to pinch an Approve that is not there. With the lens off, a question that holds a private detail or
    /// names a payment is never asked aloud: it needs a choice on the phone.
    func testTheTasksLineNamesWhereTheItemIsDecided() {
        func note(_ item: HandsPending.Item, lens: Bool) -> TaskJobNote {
            HandsProjection.jobNote(job(.needsYou, pending: item), machineOnline: true, lensAvailable: lens)
        }
        let whole = confirm(.send)
        XCTAssertEqual(note(.confirm(whole), lens: true), .needsOKOnLens, "shown whole: Approve on the lens")
        var long = confirm(.send)
        long.preview = String(repeating: "Running about ten minutes late, sorry. ", count: 3)
        var cut = confirm(.send)
        cut.cut = true
        var others = confirm(.send)
        others.recipients = ["Sam Patel", "Ann Lee"]
        let asked = HandsConfirm(ref: "c2", verb: .send, title: "Send this?", target: "", recipients: [],
                                 preview: "WhatsApp Sam: dinner was £84?", risk: .external, source: "ask_user", expiresAt: nil)
        let pay = HandsConfirm(ref: "c3", verb: .allow, title: "Pay £84?", target: "Ryanair", recipients: [],
                               preview: "Pay £84 with Visa ending 1234", risk: .other, source: "plugin", expiresAt: nil)
        for (shown, why) in [(long, "a preview the card cannot show whole"), (cut, "a field the phone cut"),
                             (others, "recipients the target does not name"), (asked, "a send asked as a question"),
                             (pay, "a payment")] {
            XCTAssertEqual(note(.confirm(shown), lens: true), .needsOKOnPhone, why)
        }
        // Each agrees with where the coordinator sends it: the lens only when the card there offers Approve.
        for shown in [whole, long, cut, others, asked, pay] {
            let approvable = HandsLensCopy.confirmCard(shown, heard: [], clock: HandsLensClock())?.secondary == .approve
            XCTAssertEqual(note(.confirm(shown), lens: true) == .needsOKOnLens, approvable, shown.preview)
        }
        // The lens off: a private or paying question goes to the phone; any other is asked aloud.
        let code = HandsQuestion(ref: "q3", header: "Door", question: "Which door code should I give the courier?",
                                 options: ["Code 4471", "Code 5582"], multi: false, other: false, expiresAt: nil)
        XCTAssertTrue(HandsDeliveryPolicy.isPrivate(code))
        XCTAssertEqual(note(.question(code), lens: false), .needsChoiceOnPhone, "a private question")
        let card = HandsQuestion(ref: "q4", header: "Card", question: "Which card should I use?",
                                 options: ["Visa ending 4242", "Amex ending 0005"], multi: false, other: false, expiresAt: nil)
        XCTAssertEqual(note(.question(card), lens: false), .needsChoiceOnPhone, "a question that names a payment")
        XCTAssertEqual(note(.question(question), lens: false), .needsSpokenAnswer, "any other question is asked aloud")
        XCTAssertEqual(note(.question(code), lens: true), .needsChoiceOnLens, "the lens up: its card")
    }
}
