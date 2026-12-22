// Cloud bridge P4 (docs/wave2/cloud-bridge-design.md §1.6, §1.10, §5.5, §5.6, §5.9, §5.11; crits B2, S2, S4, S5, S19,
// S20, S26, X; wave-2 build plan step P4): when and how a machine job reaches the wearer. A result is spoken only in a
// live, worn, quiet-free conversation with no side talk, his voice and the setting allowing it; a delete is approved on
// the phone; chimes only for jobs he waits on and for what is blocked on him; the scripted "On it." only with the lens
// off; nothing lands on a decision card, the undo window or an answer he is reading; the router's gate for a job
// delivery; one phone line per item per conversation; the pump runs only when someone can use it. Synthetic values
// only: nothing here has run on the phone or the glasses.

import XCTest

final class HandsDeliveryPolicyTests: XCTestCase {
    // MARK: Helpers

    static let flights = HandsDeliveryItem.result(kind: .prices, isPrivate: false)
    static let question = HandsDeliveryItem.question(cardFits: true, isPrivate: false)
    static let send = HandsDeliveryItem.confirm(verb: .send, risk: .external, cardFits: true)

    /// A live conversation, the lens up, the glasses worn and open, nothing else going on.
    static func live(_ item: HandsDeliveryItem) -> HandsDeliveryInput {
        HandsDeliveryInput(item: item, conversationLive: true, lensAvailable: true, don: "donned", hinge: "open")
    }

    static func decide(_ item: HandsDeliveryItem, _ change: (inout HandsDeliveryInput) -> Void = { _ in }) -> HandsDelivery {
        var input = live(item)
        change(&input)
        return HandsDeliveryPolicy.decide(input)
    }

    static func result(hero: String = "£84", label: String = "Ryanair · Mon 2 Nov 07:10 STN",
                       rows: [HandsResultRow] = [], isPrivate: Bool = false) -> HandsResult {
        HandsResult(hero: hero, label: label, rows: rows, summary: "", sources: [], checkedAt: nil, confidence: .checked,
                    isPrivate: isPrivate, stoppedAt: nil)
    }

    // MARK: Spoken or lens-only

    func testSpokenOrLensOnly() {
        // The baseline: the card first, then the chime, the framed note and one create (design §5.6).
        let spoken = Self.decide(Self.flights)
        XCTAssertEqual(spoken.mode, .spoken)
        XCTAssertNil(spoken.why)
        XCTAssertTrue(spoken.lensCard)
        XCTAssertEqual(spoken.note, .spoken)
        XCTAssertTrue(spoken.create)
        XCTAssertEqual(spoken.chime, .result)
        XCTAssertNil(spoken.phoneLine)
        XCTAssertFalse(spoken.notify)

        // Each reason makes it lens-only: the note says not to mention it, and there is never a create.
        func lensOnly(_ why: HandsDeliveryWhy, _ change: (inout HandsDeliveryInput) -> Void, line: UInt = #line) {
            let d = Self.decide(Self.flights, change)
            XCTAssertEqual(d.mode, .lensOnly, "\(why)", line: line)
            XCTAssertEqual(d.why, why, line: line)
            XCTAssertEqual(d.note, .lensOnly, line: line)
            XCTAssertFalse(d.create, line: line)
            XCTAssertNil(d.phoneLine, line: line)
            XCTAssertFalse(d.notify, "the lens is up", line: line)
        }
        lensOnly(.quiet) { $0.quiet = true }
        lensOnly(.private) { $0.item = .result(kind: .prices, isPrivate: true) }
        lensOnly(.sideTalk) { $0.sinceSideTalk = 59 }
        lensOnly(.wearerSpeaking) { $0.wearerSpeaking = true }
        lensOnly(.setting) { $0.speakResults = false }
        lensOnly(.stale) { $0.age = 601 }
        lensOnly(.stale) { $0.arrivedBeforeConversation = true }
        // A failure follows the same rules (it carries nothing private).
        XCTAssertEqual(Self.decide(.failed(kind: .prices)) { $0.quiet = true }.mode, .lensOnly)
        XCTAssertEqual(Self.decide(.failed(kind: .prices)).mode, .spoken)

        // The boundaries: side talk exactly 60 s ago and an item exactly 600 s old are still spoken.
        XCTAssertEqual(Self.decide(Self.flights) { $0.sinceSideTalk = 60 }.mode, .spoken)
        XCTAssertEqual(Self.decide(Self.flights) { $0.age = 600 }.mode, .spoken)

        // Lens-only puts the card up only on a free lens; otherwise the task line keeps its tick and Open.
        XCTAssertTrue(Self.decide(Self.flights) { $0.quiet = true }.lensCard)
        XCTAssertFalse(Self.decide(Self.flights) { $0.quiet = true; $0.lensHasCard = true }.lensCard)
        // A spoken result replaces what is up (the job banner, an older card), as a quick result does.
        XCTAssertTrue(Self.decide(Self.flights) { $0.lensHasCard = true }.lensCard)

        // The lens off in a live conversation: still spoken, one sentence, no card (design §9 case 21).
        let lensOff = Self.decide(Self.flights) { $0.lensAvailable = false }
        XCTAssertEqual(lensOff.mode, .spoken)
        XCTAssertFalse(lensOff.lensCard)
        XCTAssertTrue(lensOff.create)
        // Lens-only with the lens off reaches him nowhere else: the phone notifies, when he allows it.
        XCTAssertTrue(Self.decide(Self.flights) { $0.lensAvailable = false; $0.quiet = true }.notify)
        XCTAssertFalse(Self.decide(Self.flights) { $0.lensAvailable = false; $0.quiet = true; $0.phoneNotices = false }.notify)

        // Private: the result's own flag, or a masking hit in a lens field (a code, an account or a long number).
        // Money and places alone are not private (design §9 case 18).
        XCTAssertFalse(HandsDeliveryPolicy.isPrivate(Self.result()))
        XCTAssertTrue(HandsDeliveryPolicy.isPrivate(Self.result(isPrivate: true)))
        XCTAssertTrue(HandsDeliveryPolicy.isPrivate(Self.result(hero: "Booked", label: "Reference 48213377")))
        XCTAssertTrue(HandsDeliveryPolicy.isPrivate(Self.result(rows: [HandsResultRow(label: "Door code", value: "4471")])))
        XCTAssertFalse(HandsDeliveryPolicy.isPrivate(Self.result(hero: "£24", label: "Cheapest gym near Islington")))
        let ask = HandsQuestion(ref: "q_1b9f6c3d8e24", header: "Card", question: "Pay with the card ending 4421 9917 3301?",
                                options: ["Yes", "No"], multi: false, other: true, expiresAt: nil)
        XCTAssertTrue(HandsDeliveryPolicy.isPrivate(ask))
        var plain = ask
        plain.question = "Which London airports are OK?"
        plain.header = "Airports"
        XCTAssertFalse(HandsDeliveryPolicy.isPrivate(plain))
    }

    func testNoConversationDoffedOrFoldedIsPhoneOnly() {
        let items: [HandsDeliveryItem] = [Self.flights, .failed(kind: .errand), Self.question, Self.send,
                                          .confirm(verb: .delete, risk: .destructive, cardFits: false)]
        for item in items {
            for (why, change) in [(HandsDeliveryWhy.noConversation, { (i: inout HandsDeliveryInput) in i.conversationLive = false }),
                                  (.doffed, { (i: inout HandsDeliveryInput) in i.don = "doffed" }),
                                  (.doffed, { (i: inout HandsDeliveryInput) in i.hinge = "closed" })] {
                let d = Self.decide(item, change)
                XCTAssertEqual(d.mode, .phoneOnly, "\(item) \(why)")
                XCTAssertEqual(d.why, why, "\(item)")
                XCTAssertFalse(d.lensCard, "the card waits for the next conversation")
                XCTAssertNil(d.note)
                XCTAssertFalse(d.create)
                XCTAssertNil(d.phoneLine, "nobody to say it to")
                XCTAssertNil(d.chime)
                XCTAssertTrue(d.notify, "a local notification while the app runs")
            }
            XCTAssertFalse(Self.decide(item) { $0.conversationLive = false; $0.phoneNotices = false }.notify)
        }
        // DAT's "unknown" wear states are not a doff (DAT may not report them).
        XCTAssertEqual(Self.decide(Self.flights) { $0.don = "unknown"; $0.hinge = "unknown" }.mode, .spoken)
        XCTAssertTrue(HandsDeliveryPolicy.worn(don: "unknown", hinge: "unknown"))
        XCTAssertFalse(HandsDeliveryPolicy.worn(don: "doffed", hinge: "open"))
        XCTAssertFalse(HandsDeliveryPolicy.worn(don: "donned", hinge: "closed"))
    }

    func testDeleteOrDestructiveConfirmIsPhoneOnly() {
        // X cut: no lens delete card in phase 1, whatever the lens or the card builder could do.
        for item in [HandsDeliveryItem.confirm(verb: .delete, risk: .destructive, cardFits: true),
                     .confirm(verb: .delete, risk: .other, cardFits: true),
                     .confirm(verb: .allow, risk: .destructive, cardFits: true)] {
            let d = Self.decide(item)
            XCTAssertEqual(d.mode, .phoneOnly, "\(item)")
            XCTAssertEqual(d.why, .delete)
            XCTAssertFalse(d.lensCard, "never a lens card")
            XCTAssertNil(d.note, "no note: the Tasks line says it needs an OK (crit S7)")
            XCTAssertEqual(d.phoneLine, .ok, "the conversation is live and not quiet")
            XCTAssertTrue(d.notify)
            XCTAssertNil(d.chime)
            // The line only where he may hear a voice: not in quiet mode, not over side talk.
            XCTAssertNil(Self.decide(item) { $0.quiet = true }.phoneLine)
            XCTAssertNil(Self.decide(item) { $0.sinceSideTalk = 5 }.phoneLine)
            XCTAssertEqual(Self.decide(item) { $0.quiet = true }.mode, .phoneOnly)
            // It never needs the lens, so a decision card or the undo window does not hold it: the phone takes it at
            // once, but the scripted line waits for nobody and is left out (hands lines never talk over them, crit B2).
            for hold in [{ (i: inout HandsDeliveryInput) in i.decisionCardUp = true },
                         { (i: inout HandsDeliveryInput) in i.undoWindowOpen = true }] {
                let held = Self.decide(item, hold)
                XCTAssertEqual(held.mode, .phoneOnly)
                XCTAssertNil(held.phoneLine)
                XCTAssertTrue(held.notify)
            }
        }
        XCTAssertEqual(HandsPhoneLine.ok.text, "Your machine needs an OK on your phone.")
        XCTAssertEqual(HandsPhoneLine.ok.reason, "hands_phone:ok")
        XCTAssertEqual(HandsPhoneLine.question.text, "Your machine has a question on your phone.")
        XCTAssertEqual(HandsPhoneLine.question.reason, "hands_phone:question")

        // At most one such line per item per conversation (crit S26).
        var nags = HandsNagPolicy()
        nags.conversationBegan("conv-1")
        XCTAssertTrue(nags.takePhoneLine(ref: "c_4e6b8d02a9f1"))
        XCTAssertFalse(nags.takePhoneLine(ref: "c_4e6b8d02a9f1"))

        // A send or a post goes on the lens; with the lens off, or a card that would not fit, the phone takes it.
        XCTAssertEqual(Self.decide(Self.send).mode, .lensOnly)
        XCTAssertTrue(Self.decide(Self.send).lensCard)
        let lensOff = Self.decide(Self.send) { $0.lensAvailable = false }
        XCTAssertEqual(lensOff.mode, .phoneOnly)
        XCTAssertEqual(lensOff.why, .lensOff)
        XCTAssertEqual(lensOff.phoneLine, .ok)
        XCTAssertTrue(lensOff.notify)
        let tooBig = Self.decide(.confirm(verb: .post, risk: .public, cardFits: false))
        XCTAssertEqual(tooBig.mode, .phoneOnly)
        XCTAssertEqual(tooBig.why, .noFit)
        XCTAssertEqual(tooBig.phoneLine, .ok)
    }

    func testChimesOnlyForWaitedKindsAndNeedsYou() {
        // Jobs he waits on: the result chime when done, the problem chime when failed.
        XCTAssertEqual(Self.decide(.result(kind: .prices, isPrivate: false)).chime, .result)
        XCTAssertEqual(Self.decide(.result(kind: .lookup, isPrivate: false)).chime, .result)
        XCTAssertEqual(Self.decide(.failed(kind: .lookup)).chime, .problem)
        // A background job (an errand, other) finishes or fails quietly, even when it is spoken.
        for kind in [HandsJobKind.errand, .other] {
            let done = Self.decide(.result(kind: kind, isPrivate: false))
            XCTAssertEqual(done.mode, .spoken)
            XCTAssertNil(done.chime, "\(kind)")
            XCTAssertNil(Self.decide(.failed(kind: kind)).chime, "\(kind)")
        }
        XCTAssertEqual(HandsJobKind.allCases.filter(\.isWaitedOn),
                       HandsJobKind.allCases.filter { HandsKindLimits.of($0).whenOffline == .refuse })
        // Something blocked on him: the ack earcon when it reaches the lens or the voice.
        XCTAssertEqual(Self.decide(Self.question).chime, .ack)
        XCTAssertEqual(Self.decide(Self.send).chime, .ack)
        XCTAssertEqual(Self.decide(Self.question) { $0.lensAvailable = false }.chime, .ack, "asked aloud with the lens off")
        // Never in quiet mode, never within 60 s of side talk, never over his own speech.
        for change in [{ (i: inout HandsDeliveryInput) in i.quiet = true },
                       { (i: inout HandsDeliveryInput) in i.sinceSideTalk = 30 },
                       { (i: inout HandsDeliveryInput) in i.wearerSpeaking = true }] {
            XCTAssertNil(Self.decide(Self.flights, change).chime)
            XCTAssertNil(Self.decide(Self.question, change).chime)
        }
        XCTAssertEqual(Self.decide(Self.flights) { $0.sinceSideTalk = 60 }.chime, .result)
        // "Say results out loud" off: lens-only, with the chime (design §7). Private: lens-only, chime too.
        XCTAssertEqual(Self.decide(Self.flights) { $0.speakResults = false }.chime, .result)
        XCTAssertEqual(Self.decide(.result(kind: .prices, isPrivate: true)).chime, .result)
        // Nothing for a stale item, an item the phone takes, an item that waits, or a needs-you item kept to the task
        // line.
        XCTAssertNil(Self.decide(Self.flights) { $0.arrivedBeforeConversation = true }.chime)
        XCTAssertNil(Self.decide(Self.flights) { $0.age = 700 }.chime)
        XCTAssertNil(Self.decide(Self.flights) { $0.conversationLive = false }.chime)
        XCTAssertNil(Self.decide(Self.send) { $0.lensAvailable = false }.chime)
        XCTAssertNil(Self.decide(Self.flights) { $0.decisionCardUp = true }.chime)
        XCTAssertNil(Self.decide(Self.question) { $0.responseActive = true; $0.waited = 11 }.chime)
    }

    // MARK: The scripted "On it." (crit S4)

    func testAckOnlyWithLensOff() {
        func ack(started: Bool = true, audio: Bool = false, lens: Bool = false, banner: Bool = false, quiet: Bool = false,
                 sideTalk: Double? = nil) -> Bool {
            HandsAckPolicy.saysAck(jobStarted: started, responseHadAudio: audio, lensAvailable: lens, bannerUp: banner,
                                   quiet: quiet, sinceSideTalk: sideTalk)
        }
        XCTAssertTrue(ack(), "a started job, a response with no audio, the lens off")
        XCTAssertFalse(ack(lens: true), "the lens shows L1 within a second")
        XCTAssertFalse(ack(banner: true), "never while the job banner is up")
        XCTAssertFalse(ack(quiet: true))
        XCTAssertFalse(ack(sideTalk: 20), "never after side talk")
        XCTAssertTrue(ack(sideTalk: 61))
        XCTAssertFalse(ack(audio: true), "the model's own preamble was heard")
        XCTAssertFalse(ack(started: false), "a refusal, a queued errand or a repeat has its own words")
        XCTAssertEqual(HandsVoice.ackLine, "On it.")
        XCTAssertEqual(HandsReason.ack, "hands_ack")
    }

    // MARK: Holds (crits B2, S2)

    func testHeldWhileDecisionCardOrUndoWindow() {
        for hold in [{ (i: inout HandsDeliveryInput) in i.decisionCardUp = true },
                     { (i: inout HandsDeliveryInput) in i.undoWindowOpen = true }] {
            // A result waits up to 30 s for the decision, then arrives without its card and without a voice.
            let waiting = Self.decide(Self.flights) { hold(&$0); $0.lensHasCard = true; $0.waited = 29 }
            XCTAssertEqual(waiting.mode, .queued)
            XCTAssertEqual(waiting.why, .decisionCard)
            XCTAssertFalse(waiting.lensCard)
            XCTAssertNil(waiting.note)
            XCTAssertNil(waiting.chime)
            let late = Self.decide(Self.flights) { hold(&$0); $0.lensHasCard = true; $0.waited = 30 }
            XCTAssertEqual(late.mode, .lensOnly)
            XCTAssertEqual(late.why, .decisionCard)
            XCTAssertFalse(late.lensCard, "never over a decision card")
            XCTAssertEqual(late.note, .lensOnly)
            XCTAssertFalse(late.create, "no voice over a decision card: its rail would turn into Stop")
            XCTAssertNil(late.chime, "no chime over a decision card either")
            // Even if the lens were to report no card, the decision card or the undo window keeps the result off it.
            XCTAssertFalse(Self.decide(Self.flights) { hold(&$0); $0.lensHasCard = false; $0.waited = 30 }.lensCard)
            // A failure waits the same way.
            XCTAssertEqual(Self.decide(.failed(kind: .prices)) { hold(&$0); $0.waited = 5 }.mode, .queued)
            // One decision card at a time, oldest first: a question or an OK waits its turn, however long.
            for item in [Self.question, Self.send] {
                let next = Self.decide(item) { hold(&$0); $0.waited = 300 }
                XCTAssertEqual(next.mode, .queued, "\(item)")
                XCTAssertEqual(next.why, .decisionCard)
                XCTAssertNil(next.phoneLine, "hands scripted lines wait too")
            }
            // A lens-off question waits as well rather than speaking over the window.
            XCTAssertEqual(Self.decide(Self.question) { hold(&$0); $0.lensAvailable = false }.mode, .queued)
        }
    }

    func testNeedsYouWaitsForAnAnswerBeingRead() {
        for item in [Self.question, Self.send] {
            // A card under 60 s old, or a response being given: the task line takes the item; its card waits ≤ 10 s.
            for reading in [{ (i: inout HandsDeliveryInput) in i.cardAge = 30 },
                            { (i: inout HandsDeliveryInput) in i.responseActive = true }] {
                let held = Self.decide(item) { reading(&$0); $0.waited = 9 }
                XCTAssertEqual(held.mode, .queued, "\(item)")
                XCTAssertEqual(held.why, .answerUp)
                XCTAssertFalse(held.lensCard)
                // After 10 s it stays a task line until Open, a lens return or the next resting frame.
                let taskLine = Self.decide(item) { reading(&$0); $0.waited = 10 }
                XCTAssertEqual(taskLine.mode, .lensOnly)
                XCTAssertEqual(taskLine.why, .answerUp)
                XCTAssertFalse(taskLine.lensCard)
                XCTAssertNil(taskLine.note)
                XCTAssertNil(taskLine.chime)
                XCTAssertNil(taskLine.phoneLine)
            }
            // A card 60 s old is no longer being read: the decision card goes up at once, with no note (crit S7).
            let shown = Self.decide(item) { $0.cardAge = 60 }
            XCTAssertEqual(shown.mode, .lensOnly)
            XCTAssertNil(shown.why)
            XCTAssertTrue(shown.lensCard)
            XCTAssertNil(shown.note)
            XCTAssertEqual(shown.chime, .ack)
        }
    }

    // MARK: The router's gate for a job delivery

    func testJobDeliveryGate() {
        let open = HandsDeliveryGate(now: 100)
        XCTAssertTrue(open.isOpen)
        XCTAssertNil(open.closedBecause)
        func closed(_ reason: HandsDeliveryGate.Closed, _ change: (inout HandsDeliveryGate) -> Void, line: UInt = #line) {
            var gate = open
            change(&gate)
            XCTAssertFalse(gate.isOpen, "\(reason)", line: line)
            XCTAssertEqual(gate.closedBecause, reason, line: line)
        }
        closed(.held) { $0.held = true }
        closed(.floor) { $0.floorFree = false }
        closed(.createOwed) { $0.createOwed = true }
        closed(.phoneLine) { $0.phoneLineInFlight = true }
        closed(.bareName) { $0.bareNameHold = true }
        closed(.routerResult) { $0.routerResultWaiting = true }
        closed(.redelivery) { $0.redeliveryOwed = true }
        closed(.delivering) { $0.deliveriesRunning = 1 }
        closed(.spacing) { $0.lastDeliveryAt = 98.6 }
        closed(.decisionCard) { $0.decisionCardUp = true }
        closed(.undoWindow) { $0.undoWindowOpen = true }
        // 1.5 s after the last delivery (ToolRouter.deliverySpacing) it opens again.
        var spaced = open
        spaced.lastDeliveryAt = 98.5
        XCTAssertTrue(spaced.isOpen)
        XCTAssertEqual(HandsDeliveryGate.spacing, 1.5)
    }

    // MARK: Nags (crit S26)

    func testPhoneOkLineOncePerItemAndAtMostTwoReshows() {
        var nags = HandsNagPolicy()
        nags.conversationBegan("conv-1")
        XCTAssertTrue(nags.takePhoneLine(ref: "c_2d9e4b71f0a6"))
        XCTAssertFalse(nags.takePhoneLine(ref: "c_2d9e4b71f0a6"), "once per item in a conversation")
        XCTAssertTrue(nags.takePhoneLine(ref: "q_8c41d2e9a7b3"), "another item has its own line")
        nags.conversationBegan("conv-1")
        XCTAssertFalse(nags.takePhoneLine(ref: "c_2d9e4b71f0a6"), "a renewal is the same conversation")
        nags.conversationBegan("conv-2")
        XCTAssertTrue(nags.takePhoneLine(ref: "c_2d9e4b71f0a6"), "the next conversation may say it once")

        // Automatic re-shows (the lens returns, a resting frame): at most two per item, then the phone only.
        XCTAssertTrue(nags.takeReshow(ref: "c_2d9e4b71f0a6", asked: false))
        XCTAssertTrue(nags.takeReshow(ref: "c_2d9e4b71f0a6", asked: false))
        XCTAssertFalse(nags.takeReshow(ref: "c_2d9e4b71f0a6", asked: false))
        XCTAssertFalse(nags.takeReshow(ref: "c_2d9e4b71f0a6", asked: false))
        // Open on the panel or task_result is his own ask: it always shows the card and is not counted.
        XCTAssertTrue(nags.takeReshow(ref: "c_2d9e4b71f0a6", asked: true))
        XCTAssertTrue(nags.takeReshow(ref: "q_8c41d2e9a7b3", asked: false), "counts are per item")
        XCTAssertEqual(HandsNagPolicy.maxAutomaticReshows, 2)
        // A resolved item leaves the book.
        nags.itemClosed(ref: "c_2d9e4b71f0a6")
        XCTAssertTrue(nags.takePhoneLine(ref: "c_2d9e4b71f0a6"))
        XCTAssertTrue(nags.takeReshow(ref: "c_2d9e4b71f0a6", asked: false))
    }

    // MARK: The event pump (crits S19, S20)

    func testPumpRunsOnlyWithConversationOpenJobOrScreen() {
        let paired = HandsPumpInput(flagHands: true, machinePaired: true)
        XCTAssertFalse(HandsPumpPolicy.shouldRun(paired), "paired, but nobody can use it")
        func runs(_ change: (inout HandsPumpInput) -> Void, from base: HandsPumpInput = paired) -> Bool {
            var input = base
            change(&input)
            return HandsPumpPolicy.shouldRun(input)
        }
        XCTAssertTrue(runs { $0.conversationLive = true })
        XCTAssertTrue(runs { $0.openJobs = 1 })
        XCTAssertTrue(runs { $0.jobsScreenVisible = true; $0.appActive = true })
        XCTAssertTrue(runs { $0.machineScreenVisible = true; $0.appActive = true })
        XCTAssertFalse(runs { $0.appActive = true }, "the app being in front is not enough (crit S20)")
        // A Jobs or Machine screen left open in a backgrounded app (SwiftUI sends no onDisappear for that): nobody looks.
        XCTAssertFalse(runs { $0.jobsScreenVisible = true }, "a Jobs screen in the background")
        XCTAssertFalse(runs { $0.machineScreenVisible = true }, "a Machine screen in the background")
        XCTAssertTrue(runs { $0.jobsScreenVisible = true; $0.conversationLive = true }, "a conversation still runs it")
        XCTAssertTrue(runs { $0.machineScreenVisible = true; $0.openJobs = 1 }, "an open job still runs it")
        // Off, lane missing or stopped for repair: never, whatever else holds.
        let busy: (inout HandsPumpInput) -> Void = { $0.conversationLive = true; $0.openJobs = 2; $0.jobsScreenVisible = true }
        XCTAssertFalse(runs({ busy(&$0); $0.flagHands = false }))
        XCTAssertFalse(runs({ busy(&$0); $0.laneMissing = true }))
        XCTAssertFalse(runs({ busy(&$0); $0.repairStopped = true }))
        // No machine was ever paired and no job is open: nothing to poll for, even in a conversation.
        XCTAssertFalse(runs({ $0.machinePaired = false; $0.conversationLive = true }))
        XCTAssertTrue(runs({ $0.machinePaired = false; $0.openJobs = 1 }), "a job kept from before still updates")
    }

    func testReprobeAtForegroundAndConversationStart() {
        // The first probe of a run, and every foreground and conversation start after it (not once per run), so a
        // morning deploy shows without a relaunch. A 404 earlier in the run never stops the next probe.
        XCTAssertTrue(HandsPumpPolicy.shouldProbe(.launch, flagHands: true, lastProbeAt: nil, now: 0))
        XCTAssertTrue(HandsPumpPolicy.shouldProbe(.foreground, flagHands: true, lastProbeAt: 0, now: 3_600))
        XCTAssertTrue(HandsPumpPolicy.shouldProbe(.conversationStart, flagHands: true, lastProbeAt: 0, now: 31))
        // A conversation that starts right after a foreground shares its probe.
        XCTAssertFalse(HandsPumpPolicy.shouldProbe(.conversationStart, flagHands: true, lastProbeAt: 100, now: 110))
        XCTAssertTrue(HandsPumpPolicy.shouldProbe(.conversationStart, flagHands: true, lastProbeAt: 100, now: 130))
        XCTAssertEqual(HandsPumpPolicy.probeSpacing, 30)
        // His own acts always probe: switching the feature on, pairing a machine.
        XCTAssertTrue(HandsPumpPolicy.shouldProbe(.settingOn, flagHands: true, lastProbeAt: 100, now: 101))
        XCTAssertTrue(HandsPumpPolicy.shouldProbe(.paired, flagHands: true, lastProbeAt: 100, now: 101))
        // A clock that went backwards probes again.
        XCTAssertTrue(HandsPumpPolicy.shouldProbe(.foreground, flagHands: true, lastProbeAt: 100, now: 50))
        // The feature off: never a probe.
        for trigger in [HandsProbeTrigger.launch, .foreground, .conversationStart, .jobsScreen, .settingOn, .paired] {
            XCTAssertFalse(HandsPumpPolicy.shouldProbe(trigger, flagHands: false, lastProbeAt: nil, now: 0), "\(trigger)")
        }
        // The last lane and paired state is kept for a day, so a cold start's first call can send `hands` without
        // waiting for the probe; older, or from a clock ahead of now, it is not used.
        let saved = Date(timeIntervalSince1970: 1_793_000_000)
        XCTAssertFalse(HandsPumpPolicy.rememberedLaneUsable(savedAt: nil, now: saved))
        XCTAssertTrue(HandsPumpPolicy.rememberedLaneUsable(savedAt: saved, now: saved.addingTimeInterval(10 * 3600)))
        XCTAssertTrue(HandsPumpPolicy.rememberedLaneUsable(savedAt: saved, now: saved.addingTimeInterval(24 * 3600)))
        XCTAssertFalse(HandsPumpPolicy.rememberedLaneUsable(savedAt: saved, now: saved.addingTimeInterval(24 * 3600 + 1)))
        XCTAssertFalse(HandsPumpPolicy.rememberedLaneUsable(savedAt: saved, now: saved.addingTimeInterval(-60)))
    }
}
