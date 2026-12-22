// Wave 2 leave-now L5 (docs/wave2/leave-now-design.md §6.8, Appendix B, critique A1-A3, B3, B4, D1, D2): the push policy
// and the per-event ledger. One heads-up and at most one follow-up per event; only the change follow-up unless "Remind me
// again at leave time" is on; the hold table; the lens replaces the phone alert only when he is clearly engaged; Done (and
// only Done) is seen and declined; no lens or not worn means the phone; the re-send on don; the day budgets with local
// midnight and the shared ProactiveLedger. Synthetic trips and times only. Nothing here is hardware-verified.

import XCTest

final class LeavePushPolicyTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    private let home = LeaveCoordinate(51.5290, -0.1255)

    private func t(_ hhmm: String, _ seconds: Double = 0, on day: LocalDay? = nil) -> Date {
        (day ?? monday).at(hhmm, in: london)!.addingTimeInterval(seconds)
    }

    private func settings(remind: Bool = false, alerts: Bool = true, sound: Bool = true, replaces: Bool = true,
                          idle: Bool = true, on: Bool = true) -> LeaveSettings {
        var x = ExperienceSettings()
        x.leaveRemindAtLeaveTime = remind
        x.leavePhoneAlert = alerts
        x.leavePhoneAlertSound = sound
        x.flagLeaveLensReplacesAlert = replaces
        x.flagLeaveIdleCards = idle
        x.leaveNow = on
        return LeaveSettings(x)
    }

    private func trip(_ id: String = "cal-ml", title: String = "ML lecture", start: String = "10:00", on day: LocalDay? = nil,
                      hedged: Bool = false, askOnly: Bool = false) -> LeaveTrip {
        let s = t(start, on: day)
        return LeaveTrip(key: LeaveTrips.tripKey(sourceId: id, start: s), title: title, start: s, end: s.addingTimeInterval(3600),
                         placeText: "Bush House", source: .calendar, hedged: hedged, askOnly: askOnly)
    }

    /// A walking plan for the trip (default: the 10:00 ML lecture, leave 09:41, 14 min walk, checked 09:35).
    private func plan(_ stage: LeaveStage, trip: LeaveTrip? = nil, leave: String = "09:41", on day: LocalDay? = nil,
                      travel minutes: Double = 14, statuses: [LineStatus] = [], late: Int = 0) -> LeavePlan {
        let trip = trip ?? self.trip()
        let leaveAt = t(leave, on: day)
        let checked = leaveAt.addingTimeInterval(-6 * 60)
        let route = LeaveRoute(kind: .walk, travelSeconds: minutes * 60, provider: .mapkitWalk, checkedAt: checked)
        return LeavePlan(trip: trip, place: LeavePlace(coordinate: bushHouse, name: "Bush House", source: .geo), route: route,
                         leaveAt: leaveAt, arriveBy: trip.start.addingTimeInterval(-5 * 60),
                         etaArrive: leaveAt.addingTimeInterval(minutes * 60), statuses: statuses, checkedAt: checked,
                         lateMinutes: late, stage: stage, origin: LeaveFix(coordinate: home, accuracy: 20, at: checked))
    }

    /// Another day's event with its own leave time (the budget tests).
    private func event(_ id: String, _ start: String, leave: String, on day: LocalDay? = nil) -> LeavePlan {
        plan(.headsUp, trip: trip(id, start: start, on: day), leave: leave, on: day)
    }

    private func line(_ severity: Int, _ text: String) -> LineStatus {
        LineStatus(lineId: "piccadilly", lineName: "Piccadilly", mode: .tube, severity: severity, description: text,
                   checkedAt: t("09:30"))
    }

    /// A live conversation on the lens, worn and engaged (he spoke 5 s ago).
    private func lensUp() -> LeaveSurface {
        var s = LeaveSurface()
        s.conversationLensUp = true
        s.worn = true
        s.donned = true
        s.lensAvailable = true
        s.lastActivityAge = 5
        s.notificationsAllowed = true
        s.appActive = true
        return s
    }

    /// No glasses: nothing on the lens, notifications allowed.
    private func noLens() -> LeaveSurface {
        var s = LeaveSurface()
        s.notificationsAllowed = true
        return s
    }

    private func decide(_ p: LeavePlan, _ ledger: LeaveLedger, _ s: LeaveSurface, _ x: LeaveSettings? = nil,
                        proactive: ProactiveLedger? = nil, walking: Bool = false, at now: Date) -> LeavePushDecision {
        LeavePushPolicy.decide(p, ledger: ledger, surface: s, settings: x ?? settings(),
                               proactive: proactive ?? ProactiveLedger(zone: london), walking: walking, now: now)
    }

    /// The phone alerts the notices want for this plan at `now` (no decision in flight).
    private func notices(_ p: LeavePlan, _ ledger: LeaveLedger, at now: Date, _ x: LeaveSettings? = nil) -> [LeaveNotice] {
        LeaveNotices.plan(p, ledger: ledger, decision: .none(.notDue), surface: lensUp(), settings: x ?? settings(), now: now,
                          zone: london, uses24h: true)
    }

    /// A delivered alert, as the engine hands it to the ledger.
    private func notice(_ kind: LeaveCardKind, _ p: LeavePlan, at: Date) -> LeaveNotice {
        LeaveNotice(id: LeaveNotices.id(trip: p.trip.key, kind: kind), tripKey: p.trip.key, kind: kind, fireAt: at, title: "Leave",
                    body: "", sound: true, leaveAt: p.leaveAt, lineAlert: LeavePushPolicy.lineAlert(p.statuses),
                    tripStart: p.trip.start)
    }

    // MARK: - Heads-up and follow-ups

    func testOneHeadsUpThenAtMostOneFollowUp() {
        var ledger = LeaveLedger(zone: london)
        let heads = plan(.headsUp)
        let key = heads.trip.key
        XCTAssertEqual(decide(heads, ledger, lensUp(), at: t("09:36")), .lens(.headsUp))
        ledger.recordLens(.headsUp, plan: heads, at: t("09:36"), engaged: true)
        XCTAssertEqual(decide(heads, ledger, lensUp(), at: t("09:37")), .none(.notDue), "one heads-up per event")
        XCTAssertEqual(ledger.trip(key).headsUpLeaveAt, t("09:41"))

        // The leave time moves 3 min earlier: the one follow-up.
        let earlier = plan(.headsUp, leave: "09:38")
        XCTAssertEqual(decide(earlier, ledger, lensUp(), at: t("09:37")), .lens(.change))
        ledger.recordLens(.change, plan: earlier, at: t("09:37"), engaged: true)

        // Nothing after it: another 3 min earlier, the leave time, running late (both with "Remind me again" on).
        let remind = settings(remind: true)
        XCTAssertEqual(decide(plan(.now, leave: "09:35"), ledger, lensUp(), remind, at: t("09:37")), .none(.notDue))
        XCTAssertEqual(decide(plan(.now, leave: "09:38"), ledger, lensUp(), remind, at: t("09:39")), .none(.notDue))
        XCTAssertEqual(decide(plan(.late, leave: "09:38", late: 4), ledger, lensUp(), remind, at: t("09:48")), .none(.notDue))
        XCTAssertEqual(ledger.trip(key).lensCards, 2)
        XCTAssertEqual(ledger.lensCount(at: t("09:48")), 2)

        // The same on the phone: the heads-up alert, one change alert, then nothing.
        var phone = LeaveLedger(zone: london)
        XCTAssertEqual(decide(heads, phone, noLens(), at: t("09:36")), .phone(.headsUp))
        phone.recordAlert(notice(.headsUp, heads, at: t("09:36", 20)))
        XCTAssertEqual(phone.trip(key).headsUpLeaveAt, t("09:41"), "the alert's leave time is what the change compares with")
        XCTAssertEqual(decide(earlier, phone, noLens(), at: t("09:37")), .phone(.change))
        phone.recordAlert(notice(.change, earlier, at: t("09:37")))
        XCTAssertEqual(decide(plan(.now, leave: "09:35"), phone, noLens(), remind, at: t("09:37")), .none(.notDue))
        XCTAssertEqual(phone.trip(key).alerts, 2)
        XCTAssertEqual(phone.alertCount(at: t("09:37")), 2)
        // A delivered alert recorded twice (the engine sees it on two rounds) counts once.
        phone.recordAlert(notice(.change, earlier, at: t("09:37")))
        XCTAssertEqual(phone.trip(key).alerts, 2)
        XCTAssertEqual(phone.alertCount(at: t("09:37")), 2)

        // A hedged timetable time (critique B4) gets the heads-up and no follow-up.
        var hedged = LeaveLedger(zone: london)
        let doubt = plan(.headsUp, trip: trip(hedged: true))
        XCTAssertEqual(decide(doubt, hedged, lensUp(), at: t("09:36")), .lens(.headsUp))
        hedged.recordLens(.headsUp, plan: doubt, at: t("09:36"), engaged: true)
        XCTAssertEqual(decide(plan(.headsUp, trip: trip(hedged: true), leave: "09:38"), hedged, lensUp(), at: t("09:37")),
                       .none(.notDue))
    }

    func testOnlyTheChangeFollowUpByDefault() {
        var ledger = LeaveLedger(zone: london)
        ledger.recordLens(.headsUp, plan: plan(.headsUp), at: t("09:36"), engaged: true)
        let off = settings()
        XCTAssertFalse(off.remindAtLeaveTime, "\"Remind me again at leave time\" is off by default (D1)")
        // At the leave time and running late: nothing, though every other rule would allow the card.
        XCTAssertEqual(decide(plan(.now), ledger, lensUp(), off, at: t("09:41")), .none(.notDue))
        XCTAssertEqual(decide(plan(.late, late: 4), ledger, lensUp(), off, at: t("09:50")), .none(.notDue))
        XCTAssertEqual(decide(plan(.now), ledger, noLens(), off, at: t("09:41")), .none(.notDue), "and no phone alert")
        // A plan first seen past the leave time gets no "Leave now" or "Running late" either.
        XCTAssertEqual(decide(plan(.now), LeaveLedger(zone: london), lensUp(), off, at: t("09:41")), .none(.notDue))
        XCTAssertEqual(decide(plan(.late, late: 4), LeaveLedger(zone: london), noLens(), off, at: t("09:50")), .none(.notDue))

        // The change follow-up runs by default: the leave time 3 min or more earlier...
        XCTAssertEqual(decide(plan(.headsUp, leave: "09:38"), ledger, lensUp(), off, at: t("09:37")), .lens(.change))
        XCTAssertEqual(decide(plan(.headsUp, leave: "09:39"), ledger, lensUp(), off, at: t("09:37")), .none(.notDue),
                       "2 min earlier is not a change")
        XCTAssertEqual(decide(plan(.headsUp, leave: "09:45"), ledger, lensUp(), off, at: t("09:37")), .none(.notDue),
                       "later is not a change")
        // ...or a route line turned to an alert (TfL severities 1-7, 9, 11, 15-17, 20).
        XCTAssertEqual(decide(plan(.headsUp, statuses: [line(6, "Severe Delays")]), ledger, lensUp(), off, at: t("09:37")),
                       .lens(.change))
        XCTAssertEqual(decide(plan(.headsUp, statuses: [line(9, "Minor Delays")]), ledger, noLens(), off, at: t("09:37")),
                       .phone(.change))
        XCTAssertEqual(decide(plan(.headsUp, statuses: [line(10, "Good Service")]), ledger, lensUp(), off, at: t("09:37")),
                       .none(.notDue))
        XCTAssertEqual(decide(plan(.headsUp, statuses: [line(0, "Special Service")]), ledger, lensUp(), off, at: t("09:37")),
                       .none(.notDue), "information is not an alert")
        // A line that was already on an alert at the heads-up has not turned.
        var already = LeaveLedger(zone: london)
        already.recordLens(.headsUp, plan: plan(.headsUp, statuses: [line(6, "Severe Delays")]), at: t("09:36"), engaged: true)
        XCTAssertEqual(decide(plan(.headsUp, statuses: [line(6, "Severe Delays")]), already, lensUp(), off, at: t("09:37")),
                       .none(.notDue))
        XCTAssertEqual(LeavePushPolicy.alertSeverities, [1, 2, 3, 4, 5, 6, 7, 9, 11, 15, 16, 17, 20])
        // Before the heads-up nothing is a change: the heads-up itself comes at the new time.
        XCTAssertEqual(decide(plan(.soon, leave: "09:38"), LeaveLedger(zone: london), lensUp(), off, at: t("09:20")), .none(.notDue))

        // With the setting on, the leave-time cards come back.
        let on = settings(remind: true)
        XCTAssertEqual(decide(plan(.now), ledger, lensUp(), on, at: t("09:41")), .lens(.now))
        XCTAssertEqual(decide(plan(.late, late: 4), ledger, lensUp(), on, at: t("09:50")), .lens(.late))
        XCTAssertEqual(decide(plan(.now), LeaveLedger(zone: london), lensUp(), on, at: t("09:41")), .lens(.now),
                       "a plan first seen at the leave time")
    }

    func testFollowUpPriorityWithRemindOn() {
        var ledger = LeaveLedger(zone: london)
        ledger.recordLens(.headsUp, plan: plan(.headsUp), at: t("09:36"), engaged: true)
        let on = settings(remind: true)
        // Running late and 4 min earlier: the change wins over late.
        XCTAssertEqual(decide(plan(.late, leave: "09:37", late: 4), ledger, lensUp(), on, at: t("09:50")), .lens(.change))
        // Late, the leave time unchanged: late.
        XCTAssertEqual(decide(plan(.late, late: 4), ledger, lensUp(), on, at: t("09:50")), .lens(.late))
        // Late by less than 3 min is no card (and no "Leave now": the stage is late).
        XCTAssertEqual(decide(plan(.late, late: 2), ledger, lensUp(), on, at: t("09:48")), .none(.notDue))
        // At the leave time with a line turned to an alert: the change wins over now.
        XCTAssertEqual(decide(plan(.now, statuses: [line(6, "Severe Delays")]), ledger, lensUp(), on, at: t("09:41")),
                       .lens(.change))
        // At the leave time, nothing changed: now.
        XCTAssertEqual(decide(plan(.now), ledger, lensUp(), on, at: t("09:41")), .lens(.now))
        // The same order on the phone.
        XCTAssertEqual(decide(plan(.late, leave: "09:37", late: 4), ledger, noLens(), on, at: t("09:50")), .phone(.change))
        XCTAssertEqual(decide(plan(.late, late: 4), ledger, noLens(), on, at: t("09:50")), .phone(.late))
        XCTAssertEqual(decide(plan(.now), ledger, noLens(), on, at: t("09:41")), .phone(.now))
    }

    func testNowCardRules() {
        let on = settings(remind: true)
        let key = plan(.headsUp).trip.key
        var ledger = LeaveLedger(zone: london)
        ledger.recordLens(.headsUp, plan: plan(.headsUp), at: t("09:36"), engaged: true)
        // Every rule met: travel 8 min or more, not dismissed, not on the way or walking, 90 s since the last card.
        XCTAssertEqual(decide(plan(.now), ledger, lensUp(), on, at: t("09:41")), .lens(.now))
        // Travel under 8 min: no card. Exactly 8: the card.
        XCTAssertEqual(decide(plan(.now, travel: 7.5), ledger, lensUp(), on, at: t("09:41")), .none(.notDue))
        XCTAssertEqual(decide(plan(.now, travel: 8), ledger, lensUp(), on, at: t("09:41")), .lens(.now))
        // Walking for 2 of the last 3 minutes holds back only this card (critique B3)...
        XCTAssertEqual(decide(plan(.now), ledger, lensUp(), on, walking: true, at: t("09:41")), .none(.notDue))
        // ...never the heads-up or a change card.
        XCTAssertEqual(decide(plan(.headsUp), LeaveLedger(zone: london), lensUp(), on, walking: true, at: t("09:36")),
                       .lens(.headsUp))
        XCTAssertEqual(decide(plan(.now, leave: "09:38"), ledger, lensUp(), on, walking: true, at: t("09:38")), .lens(.change))
        // On the way: nothing.
        XCTAssertEqual(decide(plan(.underway), ledger, lensUp(), on, at: t("09:41")), .none(.notDue))
        XCTAssertEqual(decide(plan(.there), ledger, noLens(), on, at: t("09:41")), .none(.notDue))
        // Done on the heads-up: no "Leave now".
        var done = ledger
        XCTAssertTrue(done.dismissed(.headsUp, trip: key, reason: "done"))
        XCTAssertEqual(decide(plan(.now), done, lensUp(), on, at: t("09:41")), .none(.notDue))
        // The last card less than 90 s ago: not yet; from 90 s: the card.
        var recent = LeaveLedger(zone: london)
        recent.recordLens(.headsUp, plan: plan(.headsUp), at: t("09:40"), engaged: true)
        XCTAssertEqual(decide(plan(.now), recent, lensUp(), on, at: t("09:41", 29)), .none(.notDue))
        XCTAssertEqual(decide(plan(.now), recent, lensUp(), on, at: t("09:41", 30)), .lens(.now))
        // An asked card is a card too: it is not counted, but "Leave now" keeps 90 s from it.
        var asked = ledger
        asked.recordLens(.asked, plan: plan(.now), at: t("09:40", 50), engaged: true)
        XCTAssertEqual(decide(plan(.now), asked, lensUp(), on, at: t("09:41")), .none(.notDue))
        XCTAssertEqual(decide(plan(.now), asked, lensUp(), on, at: t("09:42", 20)), .lens(.now))
        XCTAssertEqual(LeaveTiming.nowCardMinTravel, 8 * 60)
        XCTAssertEqual(LeaveTiming.followUpGap, 90)
    }

    // MARK: - Holds (critique A3)

    func testHoldTableAndExpiry() {
        XCTAssertEqual(LeaveTiming.floorHold, 30)
        XCTAssertEqual(LeaveTiming.busyLensHold, 60)
        XCTAssertEqual(LeaveTiming.memoHold, 0)
        XCTAssertEqual(LeaveTiming.freshCardHold, 15)
        let heads = plan(.headsUp)
        let due = t("09:36")

        // A busy floor: up to 30 s, then the lens anyway (the card is silent).
        var floor = lensUp()
        floor.floorBusy = true
        var a = LeaveLedger(zone: london)
        let first = decide(heads, a, floor, at: due)
        XCTAssertEqual(first, .hold(.headsUp, until: due.addingTimeInterval(30), why: .floor))
        a.note(first, plan: heads, at: due)
        XCTAssertEqual(decide(heads, a, floor, at: due.addingTimeInterval(29)), first, "a later tick never restarts the wait")
        XCTAssertEqual(decide(heads, a, floor, at: due.addingTimeInterval(30)), .lens(.headsUp))
        XCTAssertEqual(decide(heads, a, lensUp(), at: due.addingTimeInterval(8)), .lens(.headsUp), "the floor freed early")

        // A busy lens (steps, checklist, list, picture, choices, an offer, the work banner, a look): up to 60 s, then the
        // phone. It rules over a busy floor, and a card never covers it.
        var busy = lensUp()
        busy.lensBusy = "steps"
        var b = LeaveLedger(zone: london)
        let hold = decide(heads, b, busy, at: due)
        XCTAssertEqual(hold, .hold(.headsUp, until: due.addingTimeInterval(60), why: .lensBusy))
        b.note(hold, plan: heads, at: due)
        XCTAssertEqual(decide(heads, b, busy, at: due.addingTimeInterval(59)), hold)
        XCTAssertEqual(decide(heads, b, busy, at: due.addingTimeInterval(60)), .phone(.headsUp))
        var both = busy
        both.floorBusy = true
        XCTAssertEqual(decide(heads, b, both, at: due.addingTimeInterval(10)), hold)
        XCTAssertEqual(decide(heads, b, lensUp(), at: due.addingTimeInterval(40)), .lens(.headsUp), "the lens freed in time")
        XCTAssertEqual(decide(heads, b, busy, settings(alerts: false), at: due.addingTimeInterval(60)), .none(.alertsOff))

        // A recording memo: the phone at once, never a wait (silent: LeaveNoticesTests).
        var memo = lensUp()
        memo.memoRecording = true
        XCTAssertEqual(decide(heads, LeaveLedger(zone: london), memo, at: due), .phone(.headsUp))
        var memoOnly = noLens()
        memoOnly.memoRecording = true
        XCTAssertEqual(decide(heads, LeaveLedger(zone: london), memoOnly, at: due), .phone(.headsUp))

        // Another card younger than 15 s: wait until it is 15 s old (never more than 15 s), then the lens.
        var fresh = lensUp()
        fresh.freshCardAge = 5
        var c = LeaveLedger(zone: london)
        let wait = decide(heads, c, fresh, at: due)
        XCTAssertEqual(wait, .hold(.headsUp, until: due.addingTimeInterval(10), why: .freshCard))
        c.note(wait, plan: heads, at: due)
        fresh.freshCardAge = 15
        XCTAssertEqual(decide(heads, c, fresh, at: due.addingTimeInterval(10)), .lens(.headsUp))

        // A follow-up waits the same way: the change card behind a busy floor, timed from when it became due.
        var d = LeaveLedger(zone: london)
        d.recordLens(.headsUp, plan: heads, at: t("09:36"), engaged: true)
        let earlier = plan(.headsUp, leave: "09:38")
        let changeDue = t("09:37")
        let held = decide(earlier, d, floor, at: changeDue)
        XCTAssertEqual(held, .hold(.change, until: changeDue.addingTimeInterval(30), why: .floor))
        d.note(held, plan: earlier, at: changeDue)
        XCTAssertEqual(decide(earlier, d, floor, at: changeDue.addingTimeInterval(30)), .lens(.change))
        XCTAssertEqual(held.kind, .change)
    }

    func testHoldAcrossTheLeaveTimeStillEndsOnTheLensOrThePhone() {
        // Critique A3: a heads-up that first becomes due within its wait of the leave time (a re-plan pulled the leave time
        // in, or the first fix came only now) still ends as the table says: on the lens after a busy floor, on the phone
        // after a busy lens or an unconfirmed resting card. The leave time passing does not drop it: it stays due, with its
        // wait timed from when it became due.
        let soon = plan(.headsUp)
        let atLeave = plan(.now)
        var floor = lensUp()
        floor.floorBusy = true
        var spoken = LeaveLedger(zone: london)
        let held = decide(soon, spoken, floor, at: t("09:40", 35))
        XCTAssertEqual(held, .hold(.headsUp, until: t("09:41", 5), why: .floor))
        spoken.note(held, plan: soon, at: t("09:40", 35))
        XCTAssertEqual(decide(atLeave, spoken, floor, at: t("09:41")), held, "at the leave time it still waits, the same wait")
        XCTAssertEqual(decide(atLeave, spoken, floor, at: t("09:41", 5)), .lens(.headsUp), "then the silent card")
        XCTAssertEqual(decide(atLeave, spoken, lensUp(), at: t("09:41", 2)), .lens(.headsUp), "or as soon as the floor frees")

        var busy = lensUp()
        busy.lensBusy = "steps"
        var covered = LeaveLedger(zone: london)
        let wait = decide(soon, covered, busy, at: t("09:40", 15))
        XCTAssertEqual(wait, .hold(.headsUp, until: t("09:41", 15), why: .lensBusy))
        covered.note(wait, plan: soon, at: t("09:40", 15))
        XCTAssertEqual(decide(atLeave, covered, busy, at: t("09:41")), wait)
        XCTAssertEqual(decide(atLeave, covered, busy, at: t("09:41", 15)), .phone(.headsUp))

        var resting = noLens()
        resting.restingWanted = true
        resting.worn = true
        resting.donned = true
        var idle = LeaveLedger(zone: london)
        let offered = decide(soon, idle, resting, at: t("09:40", 50))
        XCTAssertEqual(offered, .resting(.headsUp))
        idle.note(offered, plan: soon, at: t("09:40", 50))
        XCTAssertEqual(decide(atLeave, idle, resting, at: t("09:41", 9)), .resting(.headsUp))
        XCTAssertEqual(decide(atLeave, idle, resting, at: t("09:41", 10)), .phone(.headsUp))

        // With "Remind me again at leave time" the owed heads-up keeps its own wait (no fresh one for "Leave now"); "Leave
        // now" comes after it, 90 s after it went up. Without the setting nothing follows it (D1).
        let remind = settings(remind: true)
        XCTAssertEqual(decide(atLeave, covered, busy, remind, at: t("09:41")), wait)
        var shown = spoken
        shown.recordLens(.headsUp, plan: atLeave, at: t("09:41", 5), engaged: false)
        XCTAssertEqual(decide(atLeave, shown, lensUp(), at: t("09:41", 30)), .none(.notDue))
        XCTAssertEqual(decide(atLeave, shown, lensUp(), remind, at: t("09:42", 34)), .none(.notDue))
        XCTAssertEqual(decide(atLeave, shown, lensUp(), remind, at: t("09:42", 35)), .lens(.now))

        // Only a heads-up that became due is owed, and only through the leave time itself: first seen at the leave time, it
        // stands alone as before (nothing by default); running late, on the way or there, it is no longer owed.
        XCTAssertEqual(decide(atLeave, LeaveLedger(zone: london), floor, at: t("09:41")), .none(.notDue))
        XCTAssertEqual(decide(plan(.late, late: 4), spoken, floor, at: t("09:44")), .none(.notDue))
        XCTAssertEqual(decide(plan(.underway), spoken, floor, at: t("09:41", 5)), .none(.notDue))
        XCTAssertEqual(decide(plan(.there), spoken, floor, at: t("09:41", 5)), .none(.notDue))
    }

    // MARK: - The lens and the alert (critique A1, A2)

    func testLensSendCancelsTheAlertOnlyWhenEngaged() {
        let x = settings()
        var s = lensUp()
        XCTAssertTrue(LeavePushPolicy.engaged(s), "donned, the lens available, he spoke 5 s ago")
        XCTAssertTrue(LeavePushPolicy.cancelsAlert(s, settings: x))
        s.lastActivityAge = 20
        XCTAssertTrue(LeavePushPolicy.cancelsAlert(s, settings: x), "20 s is inside the window")
        s.lastActivityAge = 20.5
        XCTAssertFalse(LeavePushPolicy.cancelsAlert(s, settings: x))
        s.lastActivityAge = nil
        XCTAssertFalse(LeavePushPolicy.cancelsAlert(s, settings: x), "no known activity")
        s.micOpenKeepAwake = true
        XCTAssertTrue(LeavePushPolicy.cancelsAlert(s, settings: x), "the mic open with keep-awake running")
        var notAvailable = s
        notAvailable.lensAvailable = false
        XCTAssertFalse(LeavePushPolicy.cancelsAlert(notAvailable, settings: x))
        var doffed = s
        doffed.donned = false
        doffed.worn = false
        XCTAssertFalse(LeavePushPolicy.cancelsAlert(doffed, settings: x))
        XCTAssertFalse(LeavePushPolicy.cancelsAlert(lensUp(), settings: settings(replaces: false)),
                       "flagLeaveLensReplacesAlert off: a lens card never replaces the alert")
        XCTAssertEqual(LeaveTiming.engagedWindow, 20)

        // An engaged send marks the stage seen, so its alert goes; an unengaged one leaves the alert. Either way the card
        // went up and counts.
        let heads = plan(.headsUp)
        let key = heads.trip.key
        var engaged = LeaveLedger(zone: london)
        engaged.recordLens(.headsUp, plan: heads, at: t("09:36", 8), engaged: true)
        XCTAssertEqual(engaged.trip(key).seen, [.headsUp])
        XCTAssertEqual(notices(heads, engaged, at: t("09:36", 8)), [])
        var unengaged = LeaveLedger(zone: london)
        unengaged.recordLens(.headsUp, plan: heads, at: t("09:36", 8), engaged: false)
        XCTAssertEqual(unengaged.trip(key).seen, [])
        XCTAssertEqual(notices(heads, unengaged, at: t("09:36", 8)).map(\.kind), [.headsUp])
        XCTAssertEqual(engaged.trip(key).lensCards, 1)
        XCTAssertEqual(unengaged.trip(key).lensCards, 1)
        XCTAssertEqual(engaged.trip(key).shown, [.headsUp])
    }

    func testUnknownDonNeverCancelsTheAlert() {
        // "unknown" counts as worn for showing the card (".unknown never gates anything"), never as donned.
        var unknown = lensUp()
        unknown.donned = false
        unknown.worn = true
        unknown.lastActivityAge = 1
        unknown.micOpenKeepAwake = true
        XCTAssertFalse(LeavePushPolicy.engaged(unknown))
        XCTAssertFalse(LeavePushPolicy.cancelsAlert(unknown, settings: settings()))
        let heads = plan(.headsUp)
        XCTAssertEqual(decide(heads, LeaveLedger(zone: london), unknown, at: t("09:36")), .lens(.headsUp), "the card goes up")
        var ledger = LeaveLedger(zone: london)
        ledger.recordLens(.headsUp, plan: heads, at: t("09:36"),
                          engaged: LeavePushPolicy.cancelsAlert(unknown, settings: settings()))
        let kept = notices(heads, ledger, at: t("09:36"))
        XCTAssertEqual(kept.map(\.kind), [.headsUp], "and the alert still fires")
        XCTAssertEqual(kept.first?.fireAt, t("09:36", 20))
    }

    /// L14, critique A1 on the resting frame: a leave card the resting frame confirmed replaces the phone alert only when he
    /// donned (never "unknown") and donned, pinched or spoke in the last 20 s. Outside a conversation there is no
    /// `.available` lens or open mic to read, so neither counts; with flagLeaveLensReplacesAlert off it never replaces it.
    func testRestingVariantKeepsTheAlertUnlessDonnedWithin20s() {
        let x = settings()
        var s = noLens()
        s.restingWanted = true
        s.worn = true
        s.donned = true
        s.lastActivityAge = 5
        XCTAssertTrue(LeavePushPolicy.restingCancelsAlert(s, settings: x), "donned 5 s ago")
        s.lastActivityAge = 20
        XCTAssertTrue(LeavePushPolicy.restingCancelsAlert(s, settings: x), "20 s is inside the window")
        s.lastActivityAge = 20.5
        XCTAssertFalse(LeavePushPolicy.restingCancelsAlert(s, settings: x))
        s.lastActivityAge = nil
        XCTAssertFalse(LeavePushPolicy.restingCancelsAlert(s, settings: x), "no known don or activity")
        var conversationLike = s
        conversationLike.micOpenKeepAwake = true
        conversationLike.lensAvailable = true
        XCTAssertFalse(LeavePushPolicy.restingCancelsAlert(conversationLike, settings: x),
                       "a conversation's open mic or lens never stands in for the don")
        var unknown = s
        unknown.lastActivityAge = 1
        unknown.donned = false
        XCTAssertFalse(LeavePushPolicy.restingCancelsAlert(unknown, settings: x), "unknown counts as worn, never as donned")
        s.lastActivityAge = 1
        XCTAssertTrue(LeavePushPolicy.restingCancelsAlert(s, settings: x))
        XCTAssertFalse(LeavePushPolicy.restingCancelsAlert(s, settings: settings(replaces: false)),
                       "flagLeaveLensReplacesAlert off: the resting card never replaces the alert")

        // Through the decision, the ledger and the notices: the resting frame takes the heads-up, and once it went up the
        // alert stays unless he was engaged then.
        let heads = plan(.headsUp)
        let key = heads.trip.key
        XCTAssertEqual(decide(heads, LeaveLedger(zone: london), s, at: t("09:36")), .resting(.headsUp))
        var kept = LeaveLedger(zone: london)
        kept.apply(.shown(plan: heads, kind: .headsUp, at: t("09:36", 2), engaged: false))
        let alert = notices(heads, kept, at: t("09:36", 2))
        XCTAssertEqual(alert.map(\.kind), [.headsUp], "the card went up and the alert still fires")
        XCTAssertEqual(alert.first?.fireAt, t("09:36", 20))
        XCTAssertEqual(kept.trip(key).lensCards, 1)
        var gone = LeaveLedger(zone: london)
        gone.apply(.shown(plan: heads, kind: .headsUp, at: t("09:36", 2),
                          engaged: LeavePushPolicy.restingCancelsAlert(s, settings: x)))
        XCTAssertEqual(notices(heads, gone, at: t("09:36", 2)), [], "donned a moment ago: the card replaces the alert")
        XCTAssertEqual(gone.trip(key).seen, [.headsUp])
    }

    func testDismissCountsAsSeenForTheStage() {
        let heads = plan(.headsUp)
        let key = heads.trip.key
        // Done on the heads-up card: seen (the alert an unengaged send left is cancelled) and declined (no further lens
        // card in this stage).
        var done = LeaveLedger(zone: london)
        done.recordLens(.headsUp, plan: heads, at: t("09:36"), engaged: false)
        XCTAssertEqual(notices(heads, done, at: t("09:36", 5)).map(\.kind), [.headsUp])
        XCTAssertTrue(done.dismissed(.headsUp, trip: key, reason: "done"))
        XCTAssertEqual(notices(heads, done, at: t("09:36", 10)), [])
        XCTAssertEqual(done.trip(key).seen, [.headsUp])
        XCTAssertEqual(done.trip(key).declined, [.headsUp])
        XCTAssertEqual(decide(heads, done, lensUp(), at: t("09:37")), .none(.notDue))
        // The next stage is open: a change card may still use the lens.
        XCTAssertEqual(decide(plan(.headsUp, leave: "09:38"), done, lensUp(), at: t("09:37")), .lens(.change))

        // The wearer dismissed the lens itself (critique A2): the proactive send came back not sent. The rest of the stage
        // goes to the phone, even when the lens is back; the alert stays.
        var dismissedLens = LeaveLedger(zone: london)
        dismissedLens.lensDismissed(.headsUp, plan: heads)
        XCTAssertEqual(dismissedLens.trip(key).declined, [.headsUp])
        XCTAssertEqual(dismissedLens.trip(key).seen, [])
        XCTAssertEqual(decide(heads, dismissedLens, lensUp(), at: t("09:36", 10)), .phone(.headsUp))
        XCTAssertEqual(notices(heads, dismissedLens, at: t("09:36", 10)).map(\.kind), [.headsUp])
        // Once the alert is delivered, the lens coming back re-sends nothing in that stage...
        dismissedLens.recordAlert(notice(.headsUp, heads, at: t("09:36", 20)))
        XCTAssertEqual(decide(heads, dismissedLens, lensUp(), at: t("09:37")), .none(.notDue))
        // ...while the next stage's card may use the lens.
        XCTAssertEqual(decide(plan(.headsUp, leave: "09:38"), dismissedLens, lensUp(), at: t("09:37")), .lens(.change))
    }

    func testOnlyDoneCountsAsDismissed() {
        let heads = plan(.headsUp)
        let key = heads.trip.key
        let on = settings(remind: true)
        var shown = LeaveLedger(zone: london)
        shown.recordLens(.headsUp, plan: heads, at: t("09:36"), engaged: false)
        for reason in ["replaced", "stale", "new_topic", "hide"] {
            var l = shown
            XCTAssertFalse(l.dismissed(.headsUp, trip: key, reason: reason), reason)
            XCTAssertEqual(l, shown, "\(reason) leaves the stage open")
            XCTAssertEqual(notices(heads, l, at: t("09:36", 10)).map(\.kind), [.headsUp], reason)
            XCTAssertEqual(decide(plan(.now), l, lensUp(), on, at: t("09:41")), .lens(.now), reason)
        }
        var done = shown
        XCTAssertTrue(done.dismissed(.headsUp, trip: key, reason: "done"))
        XCTAssertTrue(done.trip(key).dismissed)
        XCTAssertEqual(notices(heads, done, at: t("09:36", 10)), [])
        XCTAssertEqual(decide(plan(.now), done, lensUp(), on, at: t("09:41")), .none(.notDue))
        // Done on a card for a trip the ledger never showed changes nothing.
        var unknown = LeaveLedger(zone: london)
        XCTAssertFalse(unknown.dismissed(.headsUp, trip: key, reason: "done"))
        XCTAssertEqual(unknown, LeaveLedger(zone: london))
    }

    func testNoLensOrNotWornGoesToPhone() {
        let heads = plan(.headsUp)
        var doffed = lensUp()
        doffed.worn = false
        doffed.donned = false
        var folded = lensUp()
        folded.worn = false
        // Hidden, lost (thermal, a call screen), "Show cards: Off" and the probe's hold all leave the lens not up.
        var hidden = lensUp()
        hidden.conversationLensUp = false
        hidden.lensAvailable = false
        let cases: [(String, LeaveSurface)] = [("doffed", doffed), ("folded", folded), ("hidden", hidden), ("lost", hidden),
                                               ("cards off", hidden), ("no session", noLens())]
        for (name, s) in cases {
            XCTAssertEqual(decide(heads, LeaveLedger(zone: london), s, at: t("09:36")), .phone(.headsUp), name)
            XCTAssertEqual(decide(heads, LeaveLedger(zone: london), s, settings(alerts: false), at: t("09:36")), .none(.alertsOff),
                           name)
            var denied = s
            denied.notificationsAllowed = false
            XCTAssertEqual(decide(heads, LeaveLedger(zone: london), denied, at: t("09:36")), .none(.alertsOff), name)
        }

        // The resting frame (L14) takes the card when its rules hold; not confirmed within 20 s, it is the phone.
        var resting = noLens()
        resting.restingWanted = true
        resting.worn = true
        resting.donned = true
        var r = LeaveLedger(zone: london)
        let first = decide(heads, r, resting, at: t("09:36"))
        XCTAssertEqual(first, .resting(.headsUp))
        r.note(first, plan: heads, at: t("09:36"))
        XCTAssertEqual(decide(heads, r, resting, at: t("09:36", 19)), .resting(.headsUp))
        XCTAssertEqual(decide(heads, r, resting, at: t("09:36", 20)), .phone(.headsUp))
        XCTAssertEqual(decide(heads, LeaveLedger(zone: london), resting, settings(idle: false), at: t("09:36")), .phone(.headsUp),
                       "flagLeaveIdleCards off")

        // Off is complete: Time to leave off pushes nothing. An ask-only trip (critique B4) is never pushed.
        XCTAssertEqual(decide(heads, LeaveLedger(zone: london), lensUp(), settings(on: false), at: t("09:36")), .none(.off))
        XCTAssertEqual(decide(plan(.headsUp, trip: trip(askOnly: true)), LeaveLedger(zone: london), lensUp(), at: t("09:36")),
                       .none(.askOnly))
    }

    func testRefireOnDonOnce() {
        let heads = plan(.headsUp)
        let key = heads.trip.key
        // Glasses off at the heads-up: the alert went out at 09:36:20.
        var ledger = LeaveLedger(zone: london)
        XCTAssertEqual(decide(heads, ledger, noLens(), at: t("09:36")), .phone(.headsUp))
        let alert = notice(.headsUp, heads, at: t("09:36", 20))
        ledger.recordAlert(alert)
        XCTAssertEqual(decide(heads, ledger, noLens(), at: t("09:37")), .none(.notDue))
        // 09:38: he puts the glasses on and a conversation is live: the card goes up once, and the delivered notification
        // comes out of Notification Center with it.
        XCTAssertEqual(decide(heads, ledger, lensUp(), at: t("09:38")), .lens(.headsUp))
        XCTAssertEqual(LeaveNotices.removeDelivered(for: .lens(.headsUp), plan: heads, ledger: ledger), [alert.id])
        XCTAssertEqual(LeaveNotices.removeDelivered(for: .lens(.headsUp), plan: heads, ledger: LeaveLedger(zone: london)), [],
                       "nothing delivered, nothing to take out")
        ledger.recordLens(.headsUp, plan: heads, at: t("09:38"), engaged: true)
        XCTAssertTrue(ledger.trip(key).refired)
        XCTAssertEqual(decide(heads, ledger, lensUp(), at: t("09:39")), .none(.notDue), "once")
        XCTAssertEqual(LeaveNotices.removeDelivered(for: .none(.notDue), plan: heads, ledger: ledger), [])
        // Once per card, not once per event: glasses off again, the change goes only to the phone; on the next don that
        // card goes up once too.
        let moved = plan(.now, leave: "09:37")
        XCTAssertEqual(decide(moved, ledger, noLens(), at: t("09:39")), .phone(.change))
        ledger.recordAlert(notice(.change, moved, at: t("09:39")))
        XCTAssertEqual(decide(moved, ledger, lensUp(), at: t("09:40")), .lens(.change))
        ledger.recordLens(.change, plan: moved, at: t("09:40"), engaged: true)
        XCTAssertEqual(decide(moved, ledger, lensUp(), at: t("09:40", 30)), .none(.notDue))
        XCTAssertEqual(ledger.trip(key).lensCards, 2)

        // Only in its own stage: at the leave time a don re-sends nothing.
        var delivered = LeaveLedger(zone: london)
        delivered.recordAlert(alert)
        XCTAssertEqual(decide(plan(.now), delivered, lensUp(), at: t("09:41")), .none(.notDue))
        // Not worn, or the floor busy: it waits; a later tick in the stage still re-sends.
        var notWorn = lensUp()
        notWorn.worn = false
        XCTAssertEqual(decide(heads, delivered, notWorn, at: t("09:38")), .none(.notDue))
        var speaking = lensUp()
        speaking.floorBusy = true
        XCTAssertEqual(decide(heads, delivered, speaking, at: t("09:38")), .none(.notDue))
        XCTAssertEqual(decide(heads, delivered, lensUp(), at: t("09:39")), .lens(.headsUp))
        // Only the latest card: after a change alert, the change re-sends and the heads-up never comes back.
        var change = delivered
        let earlier = plan(.headsUp, leave: "09:38")
        change.recordAlert(notice(.change, earlier, at: t("09:37")))
        XCTAssertEqual(decide(earlier, change, lensUp(), at: t("09:37", 30)), .lens(.change))
        change.recordLens(.change, plan: earlier, at: t("09:37", 30), engaged: true)
        XCTAssertEqual(decide(earlier, change, lensUp(), at: t("09:37", 40)), .none(.notDue))
    }

    // MARK: - Budgets (critique D2)

    func testDailyBudgetsResetAtLocalMidnight() throws {
        XCTAssertEqual(LeaveTiming.lensCardsPerEvent, 2)
        XCTAssertEqual(LeaveTiming.lensCardsPerDay, 6)
        XCTAssertEqual(LeaveTiming.alertsPerEvent, 2)
        XCTAssertEqual(LeaveTiming.alertsPerDay, 6)
        let a = event("a", "11:00", leave: "10:41"), b = event("b", "13:00", leave: "12:41"), c = event("c", "15:00", leave: "14:41")
        let d = event("d", "18:00", leave: "17:41")

        // Six lens cards today over three events (a heads-up and a change each): the fourth event's heads-up goes to the
        // phone.
        var ledger = LeaveLedger(zone: london)
        for p in [a, b, c] {
            ledger.recordLens(.headsUp, plan: p, at: p.leaveAt.addingTimeInterval(-300), engaged: true)
            ledger.recordLens(.change, plan: p, at: p.leaveAt.addingTimeInterval(-240), engaged: true)
        }
        XCTAssertEqual(ledger.lensCount(at: t("16:00")), 6)
        XCTAssertEqual(decide(d, ledger, lensUp(), at: t("17:36")), .phone(.headsUp))
        // Two lens cards per event: a third send for one event is never asked for.
        var perEvent = LeaveLedger(zone: london)
        perEvent.recordLens(.headsUp, plan: d, at: t("17:36"), engaged: false)
        perEvent.recordLens(.headsUp, plan: d, at: t("17:36", 30), engaged: false)
        XCTAssertEqual(perEvent.trip(d.trip.key).lensCards, 2)
        XCTAssertEqual(decide(event("d", "18:00", leave: "17:38"), perEvent, lensUp(), at: t("17:37")), .phone(.change))
        // Cards he asks for are never counted.
        var asked = ledger
        asked.recordLens(.asked, plan: d, at: t("17:30"), engaged: true)
        XCTAssertEqual(asked.lensCount(at: t("17:30")), 6)
        XCTAssertEqual(asked.trip(d.trip.key).lensCards, 0)
        XCTAssertEqual(asked.trip(d.trip.key).shown, [])

        // Six alerts today: nothing more on the phone, while the lens is still free.
        var alerts = LeaveLedger(zone: london)
        for p in [a, b, c] {
            alerts.recordAlert(notice(.headsUp, p, at: p.leaveAt.addingTimeInterval(-280)))
            alerts.recordAlert(notice(.change, p, at: p.leaveAt.addingTimeInterval(-200)))
        }
        XCTAssertEqual(alerts.alertCount(at: t("16:00")), 6)
        XCTAssertEqual(decide(d, alerts, noLens(), at: t("17:36")), .none(.budget))
        XCTAssertEqual(LeaveNotices.plan(d, ledger: alerts, decision: .none(.budget), surface: noLens(), settings: settings(),
                                         now: t("17:00"), zone: london, uses24h: true), [], "and none is scheduled")
        XCTAssertEqual(decide(d, alerts, lensUp(), at: t("17:36")), .lens(.headsUp))
        // Two alerts per event: a third is never planned for it.
        var twice = LeaveLedger(zone: london)
        twice.recordAlert(notice(.headsUp, d, at: t("17:36", 20)))
        twice.recordAlert(notice(.change, d, at: t("17:38")))
        twice.note(.phone(.late), plan: d, at: t("17:50"))
        XCTAssertEqual(LeaveNotices.plan(plan(.late, trip: d.trip, leave: "17:41", late: 4), ledger: twice,
                                         decision: .phone(.late), surface: noLens(), settings: settings(remind: true),
                                         now: t("17:50"), zone: london, uses24h: true), [])

        // The shared ProactiveLedger: 8 unprompted cards a day across the features. Six briefs leave the last two to leave;
        // with all 8 spent, the leave card goes to the phone.
        var briefs = ProactiveLedger(zone: london)
        var at = t("06:00")
        for _ in 0..<6 {
            briefs.record(kind: .meeting, at: at)
            at.addTimeInterval(11 * 60)
        }
        XCTAssertEqual(decide(d, LeaveLedger(zone: london), lensUp(), proactive: briefs, at: t("17:36")), .lens(.headsUp))
        briefs.record(kind: .leave, at: t("12:00"))
        briefs.record(kind: .leave, at: t("13:00"))
        XCTAssertEqual(decide(d, LeaveLedger(zone: london), lensUp(), proactive: briefs, at: t("17:36")), .phone(.headsUp))

        // Local midnight (Europe/London) resets both day budgets; the per-event counts stay with their events.
        let tuesday = monday.adding(days: 1)
        let wednesday = monday.adding(days: 2)
        let e = event("e", "00:30", leave: "00:11", on: tuesday)
        ledger.recordLens(.headsUp, plan: e, at: t("23:55"), engaged: true)
        XCTAssertEqual(ledger.lensCount(at: t("23:55")), 7, "a heads-up at 23:55 counts on Monday")
        XCTAssertEqual(ledger.lensCount(at: t("00:06", on: tuesday)), 0)
        XCTAssertEqual(alerts.alertCount(at: t("00:06", on: tuesday)), 0)
        let f = event("f", "01:00", leave: "00:41", on: tuesday)
        XCTAssertEqual(decide(f, ledger, lensUp(), at: t("00:36", on: tuesday)), .lens(.headsUp))
        XCTAssertEqual(decide(f, alerts, noLens(), at: t("00:36", on: tuesday)), .phone(.headsUp))
        XCTAssertEqual(ledger.trip(e.trip.key).lensCards, 1)

        // The day rolls: only today's and tomorrow's events are kept.
        var rolled = ledger
        rolled.roll(to: t("00:06", on: tuesday))
        XCTAssertEqual(Set(rolled.tripKeys), [e.trip.key])
        rolled.roll(to: t("08:00", on: wednesday))
        XCTAssertEqual(rolled.tripKeys, [])

        // Persisted in UserDefaults under its own key: hashed trip keys, counts and times; never a title, place or point.
        let suite = "LeavePushPolicyTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(LeaveLedger.defaultsKey, "aster.leave.ledger.v1")
        XCTAssertEqual(LeaveLedger.load(from: defaults, zone: london), LeaveLedger(zone: london))
        var saved = ledger
        saved.roll(to: t("00:06", on: tuesday))
        saved.save(to: defaults)
        XCTAssertEqual(LeaveLedger.load(from: defaults, zone: london), saved)
        let json = try XCTUnwrap(String(data: try XCTUnwrap(defaults.data(forKey: LeaveLedger.defaultsKey)), encoding: .utf8))
        for secret in ["ML lecture", "Bush House", "51.5", "cal-e"] { XCTAssertFalse(json.contains(secret), secret) }
        XCTAssertTrue(json.contains(e.trip.key))
        defaults.set(Data("{".utf8), forKey: LeaveLedger.defaultsKey)
        XCTAssertEqual(LeaveLedger.load(from: defaults, zone: london), LeaveLedger(zone: london), "a bad blob is an empty ledger")
    }
}
