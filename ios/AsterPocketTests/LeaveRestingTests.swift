// Wave 2 leave-now L14 (docs/wave2/leave-now-design.md §6.8, §6.9 with its critique A1, A2, B8, B10, C4): the leave card
// as the resting frame's variant, the shell's rules (LeaveNow/Logic/LeaveResting.swift). The offer and its times, what the
// provider gives (nothing once ended; a card that went up only in its absolute form), the taps, the ledger records (each
// one applied twice changes nothing) and the layout's motion rule. Pure and hostless; the controller and the lens are
// LeaveRestingHostTests'. Synthetic trips and times only. Nothing here is hardware-verified.

import XCTest

final class LeaveRestingTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    private let home = LeaveCoordinate(51.5290, -0.1255)

    private func t(_ hhmm: String, _ seconds: Double = 0) -> Date {
        monday.at(hhmm, in: london)!.addingTimeInterval(seconds)
    }

    private func trip(_ id: String = "cal-ml", start: String = "10:00") -> LeaveTrip {
        let s = t(start)
        return LeaveTrip(key: LeaveTrips.tripKey(sourceId: id, start: s), title: "ML lecture", start: s,
                         end: s.addingTimeInterval(3600), placeText: "Bush House", source: .calendar)
    }

    /// The 10:00 ML lecture: leave 09:41, a 14 min walk checked 09:35.
    private func plan(_ stage: LeaveStage = .headsUp, trip: LeaveTrip? = nil) -> LeavePlan {
        let trip = trip ?? self.trip()
        let leaveAt = t("09:41")
        let checked = t("09:35")
        let route = LeaveRoute(kind: .walk, travelSeconds: 14 * 60, provider: .mapkitWalk, checkedAt: checked)
        return LeavePlan(trip: trip, place: LeavePlace(coordinate: bushHouse, name: "Bush House", source: .geo), route: route,
                         leaveAt: leaveAt, arriveBy: trip.start.addingTimeInterval(-5 * 60),
                         etaArrive: leaveAt.addingTimeInterval(14 * 60), statuses: [], checkedAt: checked, lateMinutes: 0,
                         stage: stage, origin: LeaveFix(coordinate: home, accuracy: 20, at: checked))
    }

    private func card(_ kind: LensLeave.Kind = .headsUp, plan p: LeavePlan? = nil, at now: Date) -> LensLeave {
        LeaveCardBuilder.card(kind, plan: p ?? plan(), now: now, zone: london, uses24h: true)
    }

    private func offer(at now: Date, _ kind: LeaveCardKind = .headsUp, slot: LeaveRestingSlot? = nil,
                       still: Bool = false) -> LeaveRestingSlot? {
        let lensKind = LensLeave.Kind(rawValue: kind.rawValue)!
        return LeaveResting.after(.resting(kind), plan: plan(), card: card(lensKind, at: now), still: still, slot: slot, now: now)
    }

    // MARK: The offer

    /// A `.resting` decision offers the card; the same trip and kind keep their times (a card not yet up takes the newer
    /// words); not confirmed within 20 s the provider gives nothing, and any other decision withdraws it.
    func testOfferKeepsItsTimesAndIsWithdrawnWhenTheDecisionMovesOn() throws {
        let first = try XCTUnwrap(offer(at: t("09:36")))
        XCTAssertEqual(first.offeredAt, t("09:36"))
        XCTAssertNil(first.shownAt)
        XCTAssertEqual(first.frameId, "idle:leave:" + plan().trip.key + ":heads_up")
        XCTAssertEqual(first.card.hero, "Leave in 5 min")
        let again = try XCTUnwrap(offer(at: t("09:37", 1), slot: first))
        XCTAssertEqual(again.offeredAt, t("09:36"), "the 20 s never restart")
        XCTAssertEqual(again.card.hero, "Leave in 4 min", "not yet up: the newer words")
        XCTAssertEqual(again.frameId, first.frameId)

        // The provider: the card until its 20 s run out unconfirmed.
        XCTAssertEqual(first.variant(now: t("09:36", 19.9)), RestingLeave(card: first.card, tripKey: first.tripKey, still: false))
        XCTAssertNil(first.variant(now: t("09:36", 20)))
        XCTAssertEqual(first.endsAt, t("09:36", 20))

        // Any other decision withdraws a card that never went up.
        for decision: LeavePushDecision in [.phone(.headsUp), .none(.notDue), .hold(.headsUp, until: t("09:37"), why: .floor),
                                            .lens(.headsUp)] {
            XCTAssertNil(LeaveResting.after(decision, plan: plan(), card: nil, still: false, slot: first, now: t("09:36", 21)),
                         "\(decision)")
        }
        // Another kind (or trip) replaces it with a new offer.
        let change = try XCTUnwrap(offer(at: t("09:38"), .change, slot: first))
        XCTAssertEqual(change.kind, .change)
        XCTAssertEqual(change.offeredAt, t("09:38"))
        XCTAssertNotEqual(change.frameId, first.frameId)
        // A `.resting` decision without its plan or card offers nothing.
        XCTAssertNil(LeaveResting.after(.resting(.headsUp), plan: nil, card: nil, still: false, slot: nil, now: t("09:36")))
    }

    /// Once the lens confirmed its send the card lives 60 s from that send whatever the decision says, and a second send
    /// (the frame came back within its 60 s) carries its absolute form, never a relative hero a minute old (B8).
    func testAShownCardLivesSixtySecondsAndGoesAgainOnlyInItsAbsoluteForm() throws {
        var slot = try XCTUnwrap(offer(at: t("09:36")))
        slot.shownAt = t("09:36", 2)
        XCTAssertEqual(slot.endsAt, t("09:37", 2))
        for decision: LeavePushDecision in [.none(.notDue), .phone(.headsUp)] {
            XCTAssertEqual(LeaveResting.after(decision, plan: plan(), card: nil, still: false, slot: slot, now: t("09:36", 30)),
                           slot, "\(decision)")
        }
        let again = try XCTUnwrap(slot.variant(now: t("09:37", 1.9)))
        XCTAssertEqual(again.card.hero, "Leave by 09:41", "the absolute form (B8)")
        XCTAssertEqual(again.card, slot.card.reshowed)
        XCTAssertEqual(IdleStartPolicy.leaveFrame(again, lift: 0).id, slot.frameId, "the same frame: no re-send while it is up")
        XCTAssertNil(slot.variant(now: t("09:37", 2)), "gone at 60 s")
        // A `.resting` decision for the same trip and kind leaves a shown card as it went up.
        let same = try XCTUnwrap(offer(at: t("09:36", 40), slot: slot))
        XCTAssertEqual(same, slot)
    }

    // MARK: Critique B8, B10: the taps

    /// Done on the leave variant is leave-now's and stops there; Talk is leave-now's to end and goes on to the conversation;
    /// either counts only on the card that went up. Every other frame's tap, and every other action, is not leave-now's.
    func testTapsOnTheLeaveVariant() throws {
        var slot = try XCTUnwrap(offer(at: t("09:36")))
        let id = slot.frameId
        XCTAssertEqual(LeaveResting.tap(.done, frameId: id, slot: slot), .done(counted: false), "never went up")
        XCTAssertEqual(LeaveResting.tap(.talk, frameId: id, slot: slot), .talk(counted: false))
        slot.shownAt = t("09:36", 1)
        XCTAssertEqual(LeaveResting.tap(.done, frameId: id, slot: slot), .done(counted: true))
        XCTAssertEqual(LeaveResting.tap(.talk, frameId: id, slot: slot), .talk(counted: true))
        let other = IdleStartPolicy.leaveFrameId(tripKey: "fedcba9876543210", kind: .headsUp)
        XCTAssertEqual(LeaveResting.tap(.done, frameId: other, slot: slot), .done(counted: false), "another leave card")
        XCTAssertEqual(LeaveResting.tap(.hide, frameId: id, slot: slot), .pass)
        for frame in [IdleStartPolicy.frameId, "idle:meeting:k1", "idle:morning:2026-10-26", "a_1x2y", "nonce:4821"] {
            for action in [LensAction.done, .talk] {
                XCTAssertEqual(LeaveResting.tap(action, frameId: frame, slot: slot), .notMine, "\(action) on \(frame)")
            }
        }
    }

    // MARK: The ledger records

    /// A good send is counted once (A1: seen only when engaged); Done is seen and declined with no "Leave now"; Talk is seen;
    /// his Back declines the stage and keeps the alert (A2). Applying any of them twice changes nothing, so a tick that began
    /// before one can apply it again at its finish.
    func testRecordsApplyOnce() {
        let p = plan()
        let key = p.trip.key
        var shown = LeaveLedger(zone: london)
        shown.apply(.shown(plan: p, kind: .headsUp, at: t("09:36"), engaged: false))
        let once = shown
        shown.apply(.shown(plan: p, kind: .headsUp, at: t("09:36", 5), engaged: true))
        XCTAssertEqual(shown, once, "counted once")
        XCTAssertEqual(shown.trip(key).lensCards, 1)
        XCTAssertEqual(shown.lensCount(at: t("09:36")), 1)
        XCTAssertEqual(shown.trip(key).shown, [.headsUp])
        XCTAssertEqual(shown.trip(key).seen, [], "not engaged: the alert stays")
        XCTAssertEqual(shown.trip(key).headsUpLeaveAt, t("09:41"))
        var engaged = LeaveLedger(zone: london)
        engaged.apply(.shown(plan: p, kind: .headsUp, at: t("09:36"), engaged: true))
        XCTAssertEqual(engaged.trip(key).seen, [.headsUp])

        var done = once
        done.apply(.done(tripKey: key, kind: .headsUp))
        let doneOnce = done
        done.apply(.done(tripKey: key, kind: .headsUp))
        XCTAssertEqual(done, doneOnce)
        XCTAssertEqual(done.trip(key).seen, [.headsUp])
        XCTAssertEqual(done.trip(key).declined, [.headsUp])
        XCTAssertTrue(done.trip(key).dismissed, "no Leave now")

        var talk = once
        talk.apply(.talk(tripKey: key, kind: .headsUp))
        let talkOnce = talk
        talk.apply(.talk(tripKey: key, kind: .headsUp))
        XCTAssertEqual(talk, talkOnce)
        XCTAssertEqual(talk.trip(key).seen, [.headsUp])
        XCTAssertEqual(talk.trip(key).declined, [])
        XCTAssertFalse(talk.trip(key).dismissed)

        var back = once
        back.apply(.back(plan: p, kind: .headsUp))
        let backOnce = back
        back.apply(.back(plan: p, kind: .headsUp))
        XCTAssertEqual(back, backOnce)
        XCTAssertEqual(back.trip(key).declined, [.headsUp])
        XCTAssertEqual(back.trip(key).seen, [], "his Back keeps the alert (A2)")

        // Talk or Done on a card the ledger never showed changes nothing; an asked card is never counted.
        var empty = LeaveLedger(zone: london)
        empty.apply(.talk(tripKey: key, kind: .headsUp))
        empty.apply(.done(tripKey: key, kind: .headsUp))
        XCTAssertEqual(empty, LeaveLedger(zone: london))
        empty.apply(.shown(plan: p, kind: .asked, at: t("09:36"), engaged: true))
        XCTAssertEqual(empty.lensCount(at: t("09:36")), 0)
    }

    // MARK: Critique C4: the layout

    /// Moving unless leave-now's own motion query says he is still: 2 of the last 3 minutes stationary and nothing that
    /// moves. No history, or "unknown", is no signal.
    func testStillOnlyWhenTheMotionSaysStationary() throws {
        XCTAssertFalse(LeaveResting.still([]))
        XCTAssertFalse(LeaveResting.still([.unknown, .unknown, .unknown]))
        XCTAssertFalse(LeaveResting.still([.stationary]))
        XCTAssertTrue(LeaveResting.still([.stationary, .stationary]))
        XCTAssertTrue(LeaveResting.still([.walking, .stationary, .unknown, .stationary]), "only the last 3 minutes count")
        XCTAssertFalse(LeaveResting.still([.stationary, .walking, .stationary]))
        XCTAssertFalse(LeaveResting.still([.stationary, .stationary, .automotive]))
        let still = try XCTUnwrap(offer(at: t("09:36"), still: true))
        XCTAssertEqual(still.variant(now: t("09:36"))?.still, true)
        XCTAssertEqual(try XCTUnwrap(offer(at: t("09:36"))).variant(now: t("09:36"))?.still, false)
    }
}
