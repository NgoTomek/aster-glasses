// Wave 2 leave-now L12 (docs/wave2/leave-now-design.md §3, §6.8, §6.9, critique A1-A3, B13): the pure rules of the
// proactive card and the scheduled alert, hostless.
// - The surface AppModel reads (LeaveSurface(reading:)): the conversation's lens is up only in a conversation that takes
//   cards, with the lens `.available` and not held by the probe; worn and donned from the glasses' reports ("unknown" is
//   worn, never donned); the floor counts the sends about to happen (B13).
// - The lens's proactive send path's rules (LensProactive): the voice states that take a card, what a card nobody asked
//   for must not cover, and what each outcome means for the policy (LeavePresentResult, LeaveLedger.record).
// - The notifier's rules (LeaveNotices): only `leave.` ids, the calendar trigger's wall time, the permission asked once a
//   launch with Aster in front and Time to leave on, and alerts an earlier run left pending.
// Synthetic trips and times only. Nothing here is hardware-verified.

import XCTest

final class LeaveProactiveTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    private let home = LeaveCoordinate(51.5290, -0.1255)

    private func t(_ hhmm: String, _ seconds: Double = 0, on day: LocalDay? = nil) -> Date {
        (day ?? monday).at(hhmm, in: london)!.addingTimeInterval(seconds)
    }

    private func settings(replaces: Bool = true) -> LeaveSettings {
        var x = ExperienceSettings()
        x.flagLeaveLensReplacesAlert = replaces
        return LeaveSettings(x)
    }

    /// The 10:00 ML lecture: leave 09:41 on a 14 min walk, checked 09:35, in its heads-up stage.
    private func plan(_ stage: LeaveStage = .headsUp) -> LeavePlan {
        let start = t("10:00")
        let trip = LeaveTrip(key: LeaveTrips.tripKey(sourceId: "cal-ml", start: start), title: "ML lecture", start: start,
                             end: start.addingTimeInterval(3600), placeText: "Bush House", source: .calendar)
        let route = LeaveRoute(kind: .walk, travelSeconds: 14 * 60, provider: .mapkitWalk, checkedAt: t("09:35"))
        return LeavePlan(trip: trip, place: LeavePlace(coordinate: bushHouse, name: "Bush House", source: .geo), route: route,
                         leaveAt: t("09:41"), arriveBy: t("09:55"), etaArrive: t("09:55"), checkedAt: t("09:35"), stage: stage,
                         origin: LeaveFix(coordinate: home, accuracy: 20, at: t("09:35")))
    }

    /// The conversation's lens up and free, worn and donned, alerts allowed, Aster in front.
    private func reading(_ change: (inout LeaveSurfaceReading) -> Void = { _ in }) -> LeaveSurfaceReading {
        var r = LeaveSurfaceReading()
        r.conversation.voice = .listening
        r.conversation.micOpen = true
        r.lensInConversation = true
        r.lensAvailable = true
        r.don = "donned"
        r.hinge = "open"
        r.notificationsAllowed = true
        r.appActive = true
        change(&r)
        return r
    }

    // MARK: - The surface (design §6.8, critique A1, B13)

    func testSurfaceFromTheLiveReading() {
        let up = LeaveSurface(reading: reading())
        XCTAssertTrue(up.conversationLensUp)
        XCTAssertTrue(up.lensAvailable)
        XCTAssertTrue(up.worn)
        XCTAssertTrue(up.donned)
        XCTAssertTrue(up.notificationsAllowed)
        XCTAssertTrue(up.appActive)
        XCTAssertFalse(up.floorBusy)
        XCTAssertFalse(up.memoRecording)
        XCTAssertNil(up.lensBusy)
        XCTAssertNil(up.freshCardAge)
        XCTAssertFalse(up.restingWanted, "in a conversation the resting frame takes nothing")
        XCTAssertNil(up.lastActivityAge, "the controller fills in when he last spoke, pinched or donned")
        XCTAssertFalse(up.micOpenKeepAwake, "the mic is open but keep-awake is not running")

        // The conversation's lens is up only in a conversation that takes cards, `.available`, not held by the probe.
        XCTAssertFalse(LeaveSurface(reading: reading { $0.lensInConversation = false }).conversationLensUp)
        XCTAssertFalse(LeaveSurface(reading: reading { $0.lensAvailable = false }).conversationLensUp, "dismissed, hidden, lost, off")
        XCTAssertFalse(LeaveSurface(reading: reading { $0.lensAvailable = false }).lensAvailable)
        XCTAssertFalse(LeaveSurface(reading: reading { $0.conversation.heldByProbe = true }).conversationLensUp)
        for voice: VoiceState in [.off, .ended(.userVoice), .reconnecting(attempt: 1, of: 3), .offline, .paused(.micLost)] {
            XCTAssertFalse(LeaveSurface(reading: reading { $0.conversation.voice = voice }).conversationLensUp, "\(voice)")
        }
        for voice: VoiceState in [.connecting, .hearing, .thinking, .speaking, .standby, .paused(.userPinch),
                                  .working(topic: "Pret"), .looking(topic: "menu")] {
            XCTAssertTrue(LeaveSurface(reading: reading { $0.conversation.voice = voice }).conversationLensUp, "\(voice)")
        }

        // L14 (critique E): the resting frame takes a card only outside a conversation, while the lens says it is up on a
        // started display, wanted and not dismissed.
        XCTAssertTrue(LeaveSurface(reading: reading { $0.lensInConversation = false; $0.restingUp = true }).restingWanted)
        XCTAssertFalse(LeaveSurface(reading: reading { $0.lensInConversation = false }).restingWanted)
        XCTAssertFalse(LeaveSurface(reading: reading { $0.restingUp = true }).restingWanted, "a conversation owns the lens")

        // Critique A2: a dismissed lens counts in a conversation only.
        let dismissed = LeaveSurface(reading: reading { $0.lensAvailable = false; $0.lensDismissed = true })
        XCTAssertTrue(dismissed.lensDismissed)
        XCTAssertFalse(dismissed.conversationLensUp)
        XCTAssertFalse(LeaveSurface(reading: reading { $0.lensInConversation = false; $0.lensDismissed = true }).lensDismissed)
        XCTAssertFalse(up.lensDismissed)

        // Worn: not doffed and not folded ("unknown" counts); donned only when the glasses say so (critique A1).
        let unknown = LeaveSurface(reading: reading { $0.don = "unknown"; $0.hinge = "unknown" })
        XCTAssertTrue(unknown.worn)
        XCTAssertFalse(unknown.donned, "unknown is never donned")
        XCTAssertFalse(LeaveSurface(reading: reading { $0.don = "doffed" }).worn)
        XCTAssertFalse(LeaveSurface(reading: reading { $0.hinge = "closed" }).worn)

        // The mic open with keep-awake running needs both.
        XCTAssertTrue(LeaveSurface(reading: reading { $0.keepAwake = true }).micOpenKeepAwake)
        XCTAssertFalse(LeaveSurface(reading: reading { $0.keepAwake = true; $0.conversation.micOpen = false }).micOpenKeepAwake)

        // The rest passes through.
        let busy = LeaveSurface(reading: reading {
            $0.conversation.floorBusy = true
            $0.conversation.memoRecording = true
            $0.lensBusy = "steps"
            $0.freshCardAge = 4
            $0.notificationsAllowed = false
            $0.appActive = false
        })
        XCTAssertTrue(busy.floorBusy)
        XCTAssertTrue(busy.memoRecording)
        XCTAssertEqual(busy.lensBusy, "steps")
        XCTAssertEqual(busy.freshCardAge, 4)
        XCTAssertFalse(busy.notificationsAllowed)
        XCTAssertFalse(busy.appActive)
        XCTAssertTrue(busy.conversationLensUp, "a busy floor or lens still has the lens up: the policy holds the card")

        // Critique A1 through the policy: engaged needs donned, the lens available, and activity or the mic kept awake.
        var engaged = LeaveSurface(reading: reading())
        engaged.lastActivityAge = 5
        XCTAssertTrue(LeavePushPolicy.cancelsAlert(engaged, settings: settings()))
        var unknownDon = LeaveSurface(reading: reading { $0.don = "unknown" })
        unknownDon.lastActivityAge = 5
        XCTAssertFalse(LeavePushPolicy.cancelsAlert(unknownDon, settings: settings()))
        XCTAssertTrue(LeavePushPolicy.cancelsAlert(LeaveSurface(reading: reading { $0.keepAwake = true }), settings: settings()))
        XCTAssertFalse(LeavePushPolicy.cancelsAlert(LeaveSurface(reading: reading()), settings: settings()),
                       "no activity in 20 s and no keep-awake: the alert stays")
    }

    /// Critique B13: a send that is about to happen holds the floor too, not only somebody speaking.
    func testFloorCountsSendsAboutToHappen() {
        func busy(_ voice: VoiceState = .listening, result: Bool = true, owed: Bool = false, line: Bool = false,
                  delivery: Bool = false) -> Bool {
            LeaveSurface.floorBusy(voice: voice, resultFloorFree: result, createOwed: owed, phoneLineInFlight: line,
                                   deliveryRunning: delivery)
        }
        XCTAssertFalse(busy())
        XCTAssertFalse(busy(.standby))
        XCTAssertFalse(busy(.paused(.userPinch)))
        XCTAssertTrue(busy(result: false), "an active response, Aster's held speech, a look, a memo, his words, no call")
        XCTAssertTrue(busy(owed: true), "a create owed")
        XCTAssertTrue(busy(line: true), "a phone line on its way")
        XCTAssertTrue(busy(delivery: true), "a result delivery running")
        for voice: VoiceState in [.hearing, .thinking, .speaking, .connecting, .looking(topic: "menu")] {
            XCTAssertTrue(busy(voice), "\(voice)")
        }
    }

    // MARK: - The lens's proactive path (critique A2, A3)

    func testTakesCardsFollowsTheLensOwnList() {
        for voice: VoiceState in [.off, .ended(.userVoice), .reconnecting(attempt: 2, of: 3), .offline, .paused(.micLost)] {
            XCTAssertFalse(LensProactive.takesCards(voice), "\(voice)")
        }
        for voice: VoiceState in [.connecting, .listening, .hearing, .thinking, .speaking, .standby, .paused(.userPinch),
                                  .paused(.audioInterruption), .working(topic: "x"), .looking(topic: "y")] {
            XCTAssertTrue(LensProactive.takesCards(voice), "\(voice)")
        }
    }

    func testBusyLensReasons() {
        func reason(_ card: LensContent?, pages: Int = 1, work: Bool = false, looking: Bool = false, selfTest: Bool = false,
                    shown: LensContent? = nil) -> String? {
            LensProactive.busyReason(card: card, pages: pages, workRunning: work, looking: looking, selfTest: selfTest, shown: shown)
        }
        let image = LensImageRef(key: "k", sourceURL: "https://example.invalid/a.jpg", width: 10, height: 10)
        let busy: [(LensContent, String)] = [
            (.step(n: 1, of: 3, item: StepItem(doText: "Whisk the eggs", expect: nil)), "steps"),
            (.checklist(current: "Passport", next: "Keys", done: 0, total: 3), "checklist"),
            (.list(topic: "Trains", page: "1/2", items: ["a", "b"]), "paged_list"),
            (.picture(caption: "Bridge", source: "Wikimedia", image: image, index: 1, of: 1), "picture"),
            (.choices(prompt: "Which?", options: ["A", "B"], page: 0), "choices"),
            (.memory(header: .offer, fact: "Likes oat milk", meta: nil), "offer"),
            (.memory(header: .offerPrivate, fact: "Likes oat milk", meta: nil), "offer"),
            (.memory(header: .updateOffer, fact: "Likes oat milk", meta: nil), "offer"),
            (.looking(text: "Looking at the menu"), "look"),
            (.working(text: "Searching"), "work"),
            (.nonceTest(code: "1234"), "setup"),
            (.pairingCode("123456"), "setup"),
            (.pairingApprove(code: "123456"), "setup"),
        ]
        for (card, code) in busy { XCTAssertEqual(reason(card), code, card.kindName) }
        let free: [LensContent] = [
            .answer(hero: "£3.95", lines: [], provenance: nil),
            .fact(value: "£3.95", label: "Pret flat white", provenance: nil, image: nil),
            .list(topic: "Trains", page: nil, items: ["a"]),
            .sources(domains: ["pret.com"], checkedAt: "09:30"),
            .memory(header: .saved, fact: "Likes oat milk", meta: nil),
            .problem(glyph: .exclamationTriangle, fact: "No answer", wayOut: "Try again"),
        ]
        for card in free { XCTAssertNil(reason(card), card.kindName) }
        XCTAssertNil(reason(nil), "nothing on the lens")
        XCTAssertEqual(reason(.answer(hero: "a", lines: [], provenance: nil), pages: 3), "paged_list", "a card of several pages")
        XCTAssertEqual(reason(nil, work: true), "work", "the work banner: its result card is on the way")
        XCTAssertEqual(reason(.fact(value: "£3.95", label: "x", provenance: nil, image: nil), work: true), "work")
        XCTAssertEqual(reason(nil, looking: true), "look")
        XCTAssertEqual(reason(nil, selfTest: true), "setup")
        XCTAssertEqual(reason(nil, shown: .pairingApprove(code: "123456")), "setup", "a pairing frame the phone put up")
        XCTAssertNil(reason(nil, shown: .answer(hero: "a", lines: [], provenance: nil)))
    }

    /// The S1026 merge (one owner of the lens at a time): a machine decision card (its question, an OK before a send, or the
    /// undo window) is an `.answer` card the machine put up for his decision, so the content alone reads free. It waits
    /// for him like choices or an offer do: a card nobody asked for never covers it.
    func testAMachineDecisionCardIsBusy() {
        let decision = LensContent.answer(hero: "Send it?", lines: ["To Sam Patel \u{00B7} gmail.com"], provenance: nil)
        XCTAssertNil(LensProactive.busyReason(card: decision, pages: 1, workRunning: false, looking: false, selfTest: false,
                                              shown: decision), "the same card from anyone else is free")
        XCTAssertEqual(LensProactive.busyReason(card: decision, pages: 1, workRunning: false, looking: false, selfTest: false,
                                                shown: decision, machineDecision: true), "decision")
        XCTAssertEqual(LensProactive.busyReason(card: decision, pages: 1, workRunning: true, looking: false, selfTest: false,
                                                shown: decision, machineDecision: true), "decision", "ahead of the work banner")
        XCTAssertEqual(LensProactive.busyReason(card: nil, pages: 0, workRunning: false, looking: false, selfTest: true,
                                                shown: nil, machineDecision: true), "setup", "the phone's own frames first")
    }

    func testPresentResultFromTheLensOutcome() {
        XCTAssertEqual(LeavePresentResult(.sent(cardId: "a_1")), .sent(cardId: "a_1"))
        XCTAssertEqual(LeavePresentResult(.notAvailable(.dismissed)), .notSent(.dismissed))
        XCTAssertEqual(LeavePresentResult(.notAvailable(.hidden)), .notSent(.hidden))
        XCTAssertEqual(LeavePresentResult(.notAvailable(.cardsOff)), .notSent(.cardsOff))
        for availability: LensAvailability in [.idle, .starting, .lost(.lensOff), .lost(.thermal), .lost(.callScreen)] {
            XCTAssertEqual(LeavePresentResult(.notAvailable(availability)), .notSent(.lensOff), "\(availability)")
        }
        XCTAssertEqual(LeavePresentResult(.noConversation), .notSent(.noConversation))
        XCTAssertEqual(LeavePresentResult(.busy("steps")), .held(.lensBusy))
        XCTAssertEqual(LeavePresentResult(.failed), .notSent(.failed))
        // L12 follow-up: the shared path's `stillWanted` answering false (leave-now passes none; the mapping is total).
        XCTAssertEqual(LeavePresentResult(.notWanted), .notSent(.notWanted))
        XCTAssertEqual(LeavePresentResult.notSent(.notWanted).reason, "not_wanted")
        XCTAssertTrue(LeavePresentResult.sent(cardId: "a_1").sent)
        XCTAssertNil(LeavePresentResult.sent(cardId: "a_1").reason)
        XCTAssertEqual(LeavePresentResult.held(.floor).reason, "floor")
        XCTAssertEqual(LeavePresentResult.notSent(.dismissed).reason, "dismissed")
        XCTAssertEqual(LeavePresentResult.notSent(.cardsOff).reason, "cards_off")
        XCTAssertFalse(LeavePresentResult.held(.floor).sent)
    }

    /// What the send did, in the ledger: counted and (engaged) seen; a dismissed lens declines the stage; the rest nothing.
    func testLedgerRecordsWhatTheSendDid() {
        let p = plan()
        let key = p.trip.key
        let now = t("09:36", 2)
        var engaged = LeaveLedger(zone: london)
        engaged.record(.sent(cardId: "a_1"), kind: .headsUp, plan: p, at: now, engaged: true)
        XCTAssertEqual(engaged.trip(key).shown, [.headsUp])
        XCTAssertEqual(engaged.trip(key).seen, [.headsUp], "critique A1: clearly engaged, so the stage is seen")
        XCTAssertEqual(engaged.lensCount(at: now), 1)
        XCTAssertTrue(LeaveNotices.plan(p, ledger: engaged, decision: .none(.notDue), surface: LeaveSurface(reading: reading()),
                                        settings: settings(), now: now, zone: london, uses24h: true).isEmpty,
                      "its alert is not wanted any more")

        var notEngaged = LeaveLedger(zone: london)
        notEngaged.record(.sent(cardId: "a_1"), kind: .headsUp, plan: p, at: now, engaged: false)
        XCTAssertEqual(notEngaged.trip(key).shown, [.headsUp])
        XCTAssertTrue(notEngaged.trip(key).seen.isEmpty, "a sent card is not a seen card")
        XCTAssertEqual(LeaveNotices.plan(p, ledger: notEngaged, decision: .none(.notDue), surface: LeaveSurface(reading: reading()),
                                         settings: settings(), now: now, zone: london, uses24h: true).map(\.kind), [.headsUp],
                       "the alert stays")

        var dismissed = LeaveLedger(zone: london)
        dismissed.record(.notSent(.dismissed), kind: .headsUp, plan: p, at: now, engaged: true)
        XCTAssertEqual(dismissed.trip(key).declined, [.headsUp], "critique A2: the rest of the stage is the phone's")
        XCTAssertTrue(dismissed.trip(key).seen.isEmpty)
        XCTAssertEqual(dismissed.lensCount(at: now), 0)
        // With the lens up again the policy still sends it to the phone, and the alert stays wanted.
        var up = LeaveSurface(reading: reading())
        up.lastActivityAge = 2
        XCTAssertEqual(LeavePushPolicy.decide(p, ledger: dismissed, surface: up, settings: settings(),
                                              proactive: ProactiveLedger(zone: london), now: now), .phone(.headsUp))

        for result: LeavePresentResult in [.held(.floor), .held(.lensBusy), .notSent(.hidden), .notSent(.cardsOff),
                                           .notSent(.lensOff), .notSent(.noConversation), .notSent(.probe), .notSent(.memo),
                                           .notSent(.notWanted), .notSent(.failed)] {
            var ledger = LeaveLedger(zone: london)
            ledger.record(result, kind: .headsUp, plan: p, at: now, engaged: true)
            XCTAssertEqual(ledger, LeaveLedger(zone: london), "\(result): nothing changes")
        }
        // An asked card is never counted (L9's own path never comes here, and the ledger refuses it anyway).
        var asked = LeaveLedger(zone: london)
        asked.record(.sent(cardId: "a_2"), kind: .asked, plan: p, at: now, engaged: true)
        XCTAssertEqual(asked.lensCount(at: now), 0)
        XCTAssertTrue(asked.trip(key).shown.isEmpty)
    }

    /// Critique A2: a card that comes due while he has the lens dismissed declines its stage (its alert stays).
    func testADismissedLensDeclinesTheStageThatComesDue() {
        let p = plan()
        let now = t("09:36")
        var s = LeaveSurface(reading: reading { $0.lensAvailable = false; $0.lensDismissed = true })
        s.lastActivityAge = 2
        let ledger = LeaveLedger(zone: london)
        func declined(_ p: LeavePlan, _ l: LeaveLedger, _ s: LeaveSurface, _ x: LeaveSettings? = nil) -> LeaveCardKind? {
            LeavePushPolicy.declinedByDismissedLens(p, trip: l.trip(p.trip.key), surface: s, settings: x ?? settings(),
                                                    walking: false, now: now)
        }
        XCTAssertEqual(declined(p, ledger, s), .headsUp)
        XCTAssertEqual(LeavePushPolicy.decide(p, ledger: ledger, surface: s, settings: settings(),
                                              proactive: ProactiveLedger(zone: london), now: now), .phone(.headsUp),
                       "the card itself goes to the phone")
        XCTAssertNil(declined(p, ledger, LeaveSurface(reading: reading())), "the lens is not dismissed")
        XCTAssertNil(declined(plan(.soon), ledger, s), "nothing is due yet")
        var off = ExperienceSettings()
        off.leaveNow = false
        XCTAssertNil(declined(p, ledger, s, LeaveSettings(off)), "Time to leave off")
        var already = ledger
        already.lensDismissed(.headsUp, plan: p)
        XCTAssertNil(declined(p, already, s), "declined already")
        // Declined, the lens back up and its alert delivered: the re-send on don never puts it up in this stage.
        let alert = LeaveNotice(id: LeaveNotices.id(trip: p.trip.key, kind: .headsUp), tripKey: p.trip.key, kind: .headsUp,
                                fireAt: t("09:36", 20), title: "Leave by 09:41", body: "", sound: true, leaveAt: p.leaveAt,
                                lineAlert: false, tripStart: p.trip.start)
        already.recordAlert(alert)
        var up = LeaveSurface(reading: reading())
        up.lastActivityAge = 2
        XCTAssertEqual(LeavePushPolicy.decide(p, ledger: already, surface: up, settings: settings(),
                                              proactive: ProactiveLedger(zone: london), now: t("09:36", 30)), .none(.notDue))
        var notDeclined = LeaveLedger(zone: london)
        notDeclined.recordAlert(alert)
        XCTAssertEqual(LeavePushPolicy.decide(p, ledger: notDeclined, surface: up, settings: settings(),
                                              proactive: ProactiveLedger(zone: london), now: t("09:36", 30)), .lens(.headsUp),
                       "without the decline the re-send would put it up")
    }

    // MARK: - The notifier's rules (design §3)

    func testNotificationAskedOnceInFrontWithLeaveNowOn() {
        XCTAssertTrue(LeaveNotices.asksAuthorization(leaveNowOn: true, appActive: true, access: .notDetermined, askedThisLaunch: false))
        XCTAssertFalse(LeaveNotices.asksAuthorization(leaveNowOn: false, appActive: true, access: .notDetermined, askedThisLaunch: false),
                       "Time to leave off")
        XCTAssertFalse(LeaveNotices.asksAuthorization(leaveNowOn: true, appActive: false, access: .notDetermined, askedThisLaunch: false),
                       "never from the background")
        XCTAssertFalse(LeaveNotices.asksAuthorization(leaveNowOn: true, appActive: true, access: .notDetermined, askedThisLaunch: true),
                       "once a launch")
        XCTAssertFalse(LeaveNotices.asksAuthorization(leaveNowOn: true, appActive: true, access: nil, askedThisLaunch: false),
                       "not before the permission is read")
        for access: LeaveNotificationAccess in [.denied, .allowed(timeSensitive: true), .allowed(timeSensitive: false)] {
            XCTAssertFalse(LeaveNotices.asksAuthorization(leaveNowOn: true, appActive: true, access: access, askedThisLaunch: false),
                           "\(access): already answered")
        }
    }

    func testTriggerIsTheWallTimeToTheSecondWithTheZone() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = london
        let now = t("09:30")
        // 09:36:20 on Monday 26 Oct (GMT since the clocks went back on the 25th).
        let c = try XCTUnwrap(LeaveNotices.triggerComponents(fireAt: t("09:36", 20), now: now, calendar: calendar))
        XCTAssertEqual([c.year, c.month, c.day, c.hour, c.minute, c.second], [2026, 10, 26, 9, 36, 20])
        XCTAssertEqual(c.timeZone, london)
        XCTAssertEqual(calendar.date(from: c), t("09:36", 20))
        // A fraction of a second goes up to the next second, never before its time.
        let up = try XCTUnwrap(LeaveNotices.triggerComponents(fireAt: t("09:36", 20.3), now: now, calendar: calendar))
        XCTAssertEqual(up.second, 21)
        // Due within a second (or already): posted at once, no trigger.
        XCTAssertNil(LeaveNotices.triggerComponents(fireAt: now, now: now, calendar: calendar))
        XCTAssertNil(LeaveNotices.triggerComponents(fireAt: now.addingTimeInterval(0.6), now: now, calendar: calendar))
        XCTAssertNil(LeaveNotices.triggerComponents(fireAt: now.addingTimeInterval(-30), now: now, calendar: calendar))
        XCTAssertNotNil(LeaveNotices.triggerComponents(fireAt: now.addingTimeInterval(1), now: now, calendar: calendar))
        // On a summer day the wall time is BST's.
        let june = LocalDay(year: 2026, month: 6, day: 15)
        let s = try XCTUnwrap(LeaveNotices.triggerComponents(fireAt: t("09:36", on: june), now: t("09:00", on: june), calendar: calendar))
        XCTAssertEqual([s.hour, s.minute, s.second], [9, 36, 0])
        XCTAssertEqual(calendar.date(from: s), t("09:36", on: june))
    }

    func testOnlyLeaveIdsAreTouched() {
        let key = "0123456789abcdef"
        let leave = LeaveNotice(id: LeaveNotices.id(trip: key, kind: .headsUp), tripKey: key, kind: .headsUp, fireAt: t("09:36", 20),
                                title: "Leave by 09:41", body: "in 5 min · 10:00 ML lecture · 14 min walk", sound: true,
                                leaveAt: t("09:41"), lineAlert: false, tripStart: t("10:00"))
        var foreign = leave
        foreign.id = CameraNotice.notificationId
        let changes = LeaveNoticeChanges(add: [leave, foreign],
                                         remove: ["leave.fedcba9876543210.change", CameraNotice.notificationId, "leave."],
                                         removeDelivered: [CameraNotice.notificationId, "leave.\(key).heads_up", "other"],
                                         pending: [leave])
        let only = changes.leaveOnly
        XCTAssertEqual(only.add, [leave])
        XCTAssertEqual(only.remove, ["leave.fedcba9876543210.change"])
        XCTAssertEqual(only.removeDelivered, ["leave.\(key).heads_up"])
        XCTAssertEqual(only.pending, [leave])
        XCTAssertTrue(LeaveNotices.isLeave("leave.\(key).heads_up"))
        for other in [CameraNotice.notificationId, "leave.", "leaves.x", "", "aster.leave.x"] {
            XCTAssertFalse(LeaveNotices.isLeave(other), other)
            XCTAssertFalse(LeaveNotices.presentsInForeground(id: other), other)
        }
        XCTAssertEqual(LeaveNotices.categoryId, "LEAVE")
        XCTAssertEqual(LeaveNotices.threadId, "leave")
    }

    /// Alerts an earlier run left pending (an event that moved or was cancelled while Aster was not running) go once a
    /// read can be trusted; nothing else of the app is ever touched.
    func testStaleAlertsFromBeforeARelaunch() {
        let old = "leave.1111111111111111.heads_up"
        let kept = "leave.2222222222222222.heads_up"
        let current = "leave.3333333333333333.heads_up"
        let system: Set<String> = [old, kept, current, CameraNotice.notificationId]
        let pending = [LeaveNotice(id: current, tripKey: "3333333333333333", kind: .headsUp, fireAt: t("09:36", 20), title: "",
                                   body: "", sound: true, leaveAt: t("09:41"), lineAlert: false, tripStart: t("10:00"))]
        XCTAssertEqual(LeaveNotices.stale(systemIds: system, pending: pending, active: true, trusted: true, keptTrip: nil),
                       [old, kept])
        XCTAssertEqual(LeaveNotices.stale(systemIds: system, pending: pending, active: true, trusted: true,
                                          keptTrip: "2222222222222222"), [old],
                       "a trip still in the read whose plan is missing for now keeps its alerts")
        XCTAssertNil(LeaveNotices.stale(systemIds: system, pending: pending, active: true, trusted: false, keptTrip: nil),
                     "a locked phone's empty read settles nothing")
        XCTAssertEqual(LeaveNotices.stale(systemIds: system, pending: [], active: false, trusted: false, keptTrip: nil),
                       [old, kept, current], "Time to leave off: every leave alert goes")
        XCTAssertEqual(LeaveNotices.stale(systemIds: [CameraNotice.notificationId], pending: [], active: false, trusted: true,
                                          keptTrip: nil), [])
    }
}
