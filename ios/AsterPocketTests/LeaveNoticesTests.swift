// Wave 2 leave-now L5 (docs/wave2/leave-now-design.md §3, §6.9, critique A1, A3, B6, B7): the phone notices, pure. The
// heads-up scheduled ahead with its 20 s grace; the clock in the title and the fix's age in the body; silent during a memo
// or inside another located event; replaced only on a real change; a hold pushes the pending alert past its deadline;
// cancelled only by an engaged lens card, a trip gone or a stage passed (never by a locked, empty read); late and change
// at once within the caps; banners in the foreground for leave ids only. Synthetic trips and times only. Nothing here is
// hardware-verified.

import XCTest

final class LeaveNoticesTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    private let coventGarden = LeaveCoordinate(51.5129, -0.1243)
    private let kingsCross = LeaveCoordinate(51.5308, -0.1238)
    private let home = LeaveCoordinate(51.5290, -0.1255)

    private func t(_ hhmm: String, _ seconds: Double = 0) -> Date {
        monday.at(hhmm, in: london)!.addingTimeInterval(seconds)
    }

    private func settings(headsUp: Int = 5, remind: Bool = false, alerts: Bool = true, sound: Bool = true,
                          on: Bool = true) -> LeaveSettings {
        var x = ExperienceSettings()
        x.leaveHeadsUpMinutes = headsUp
        x.leaveRemindAtLeaveTime = remind
        x.leavePhoneAlert = alerts
        x.leavePhoneAlertSound = sound
        x.leaveNow = on
        return LeaveSettings(x)
    }

    private func trip(_ id: String = "cal-ml", title: String = "ML lecture", start: String = "10:00", hedged: Bool = false,
                      askOnly: Bool = false) -> LeaveTrip {
        let s = t(start)
        return LeaveTrip(key: LeaveTrips.tripKey(sourceId: id, start: s), title: title, start: s, end: s.addingTimeInterval(3600),
                         placeText: "Bush House", source: .calendar, hedged: hedged, askOnly: askOnly)
    }

    /// The 10:00 ML lecture on foot (default: leave 09:41, 14 min walk), from a fix taken at `fix`.
    private func plan(_ stage: LeaveStage, trip: LeaveTrip? = nil, leave: String = "09:41", travel minutes: Double = 14,
                      fix: String = "09:35", eta: String? = nil, late: Int = 0, previousEnd: String? = nil) -> LeavePlan {
        let trip = trip ?? self.trip()
        let leaveAt = t(leave)
        let route = LeaveRoute(kind: .walk, travelSeconds: minutes * 60, provider: .mapkitWalk, checkedAt: t(fix))
        return LeavePlan(trip: trip, place: LeavePlace(coordinate: bushHouse, name: "Bush House", source: .geo), route: route,
                         leaveAt: leaveAt, arriveBy: trip.start.addingTimeInterval(-5 * 60),
                         etaArrive: eta.map { t($0) } ?? leaveAt.addingTimeInterval(minutes * 60), checkedAt: t(fix),
                         lateMinutes: late, stage: stage, origin: LeaveFix(coordinate: home, accuracy: 20, at: t(fix)),
                         previousEventEnd: previousEnd.map { t($0) })
    }

    /// §1.2: the 10:00 Seminar at Covent Garden by the Piccadilly line from King's Cross (TfL, checked 09:15).
    private func tubePlan(_ stage: LeaveStage, leave: String = "09:28", minutes: Double = 26, severity: Int = 10,
                          desc: String = "Good Service") -> LeavePlan {
        let trip = self.trip("cal-seminar", title: "Seminar")
        let depart = t(leave)
        let legs = [TransitLeg(mode: .walking, durationSeconds: 360, departAt: depart),
                    TransitLeg(mode: .tube, lineId: "piccadilly", lineName: "Piccadilly", durationSeconds: minutes * 60 - 360,
                               departAt: depart.addingTimeInterval(360), fromName: "King's Cross St. Pancras Underground Station",
                               fromNaptan: "940GZZLUKSX")]
        let route = LeaveRoute(kind: .transit, travelSeconds: minutes * 60, departAt: depart,
                               arriveAt: depart.addingTimeInterval(minutes * 60), legs: legs, walkToFirstStop: 360, provider: .tfl,
                               checkedAt: t("09:15"))
        let status = LineStatus(lineId: "piccadilly", lineName: "Piccadilly", mode: .tube, severity: severity, description: desc,
                                checkedAt: t("09:15"))
        return LeavePlan(trip: trip, place: LeavePlace(coordinate: coventGarden, name: "Covent Garden", source: .geo), route: route,
                         leaveAt: depart, arriveBy: t("09:55"), etaArrive: depart.addingTimeInterval(minutes * 60),
                         statuses: [status], checkedAt: t("09:15"), stage: stage,
                         origin: LeaveFix(coordinate: kingsCross, accuracy: 20, at: t("09:15")))
    }

    /// Glasses off: notifications allowed, nothing on the lens.
    private func phoneOnly() -> LeaveSurface {
        var s = LeaveSurface()
        s.notificationsAllowed = true
        return s
    }

    private func lensUp() -> LeaveSurface {
        var s = phoneOnly()
        s.conversationLensUp = true
        s.worn = true
        s.donned = true
        s.lensAvailable = true
        s.lastActivityAge = 5
        return s
    }

    private func notices(_ p: LeavePlan, _ ledger: LeaveLedger? = nil, _ decision: LeavePushDecision = .none(.notDue),
                         surface: LeaveSurface? = nil, settings x: LeaveSettings? = nil, at now: Date, h24: Bool = true,
                         fixAt: Date? = nil) -> [LeaveNotice] {
        LeaveNotices.plan(p, ledger: ledger ?? LeaveLedger(zone: london), decision: decision, surface: surface ?? phoneOnly(),
                          settings: x ?? settings(), now: now, zone: london, uses24h: h24, fixAt: fixAt)
    }

    // MARK: - Scheduling and words

    func testHeadsUpScheduledWithGrace() throws {
        // 08:20: the plan for the 10:00 ML lecture (14 min walk, 5 min early: leave 09:41); the heads-up 5 min before.
        let p = plan(.later, fix: "08:19")
        let all = notices(p, at: t("08:20"))
        XCTAssertEqual(all.count, 1)
        let heads = try XCTUnwrap(all.first)
        XCTAssertEqual(p.trip.key.count, 16)
        XCTAssertEqual(heads.id, "leave.\(p.trip.key).heads_up")
        XCTAssertEqual(LeaveNotices.id(trip: p.trip.key, kind: .headsUp), heads.id)
        XCTAssertEqual(heads.kind, .headsUp)
        XCTAssertEqual(heads.tripKey, p.trip.key)
        XCTAssertEqual(heads.fireAt, t("09:36", 20), "the heads-up time + 20 s, so the lens can claim it")
        XCTAssertFalse(heads.immediate(now: t("08:20")))
        XCTAssertEqual(heads.userInfo, ["leave": "heads_up", "trip": p.trip.key], "never the title")
        XCTAssertEqual(heads.leaveAt, t("09:41"))
        XCTAssertEqual(heads.tripStart, t("10:00"))
        XCTAssertEqual(LeaveTiming.alertGrace, 20)
        // The heads-up minutes move it: 10 min before is 09:31:20.
        XCTAssertEqual(notices(p, settings: settings(headsUp: 10), at: t("08:20")).first?.fireAt, t("09:31", 20))
        // Back-to-back (critique B6): it waits for the other event's end (10:00), + 20 s.
        XCTAssertEqual(notices(plan(.soon, leave: "10:00", travel: 10, previousEnd: "10:00"), at: t("09:40")).first?.fireAt,
                       t("10:00", 20))
        // First due after its heads-up moment with only the phone to show it (glasses off): posted at once. (With the lens or
        // the resting frame to show the card it waits 20 s: testHeadsUpFirstDueLateWaitsForTheLensOrTheRestingCard.)
        var glassesOff = LeaveLedger(zone: london)
        let phone = LeavePushPolicy.decide(plan(.headsUp), ledger: glassesOff, surface: phoneOnly(), settings: settings(),
                                           proactive: ProactiveLedger(zone: london), now: t("09:38"))
        XCTAssertEqual(phone, .phone(.headsUp))
        glassesOff.note(phone, plan: plan(.headsUp), at: t("09:38"))
        let first = try XCTUnwrap(notices(plan(.headsUp), glassesOff, phone, at: t("09:38")).first)
        XCTAssertEqual(first.fireAt, t("09:38"))
        XCTAssertTrue(first.immediate(now: t("09:38")))
        XCTAssertEqual(first.body, "in 3 min · 10:00 ML lecture · 14 min walk")
        // Before the leave time it is scheduled; from the leave time on there is no heads-up alert.
        for stage in [LeaveStage.later, .soon, .headsUp] {
            XCTAssertEqual(notices(plan(stage), at: t("09:00")).map(\.kind), [.headsUp], "\(stage)")
        }
        for stage in [LeaveStage.now, .late, .underway, .there, .gone] {
            XCTAssertEqual(notices(plan(stage), at: t("09:41")), [], "\(stage)")
        }
        // Nothing with the alert off, notifications not allowed, Time to leave off, or an ask-only trip.
        XCTAssertEqual(notices(p, settings: settings(alerts: false), at: t("08:20")), [])
        var denied = phoneOnly()
        denied.notificationsAllowed = false
        XCTAssertEqual(notices(p, surface: denied, at: t("08:20")), [])
        XCTAssertEqual(notices(p, settings: settings(on: false), at: t("08:20")), [])
        XCTAssertEqual(notices(plan(.later, trip: trip(askOnly: true)), at: t("08:20")), [])
        XCTAssertEqual(LeaveNotices.plan(nil, ledger: LeaveLedger(zone: london), decision: .none(.noTrip), surface: phoneOnly(),
                                         settings: settings(), now: t("08:20"), zone: london, uses24h: true), [])
    }

    func testHeadsUpFirstDueLateWaitsForTheLensOrTheRestingCard() throws {
        // A re-plan pulled the leave time in (to 09:41, the §1.2 kind of change), so the heads-up first becomes due at 09:38,
        // after its 09:36 moment. With the conversation's lens up and him engaged the card goes up at once; its alert waits
        // the 20 s grace from that moment instead of being posted at once, so the engaged card can claim it (critique A1).
        let p = plan(.headsUp)
        let proactive = ProactiveLedger(zone: london)
        var ledger = LeaveLedger(zone: london)
        let lens = LeavePushPolicy.decide(p, ledger: ledger, surface: lensUp(), settings: settings(), proactive: proactive,
                                          now: t("09:38"))
        XCTAssertEqual(lens, .lens(.headsUp))
        XCTAssertTrue(LeavePushPolicy.cancelsAlert(lensUp(), settings: settings()), "engaged")
        ledger.note(lens, plan: p, at: t("09:38"))
        let alert = try XCTUnwrap(notices(p, ledger, lens, surface: lensUp(), at: t("09:38")).first)
        XCTAssertEqual(alert.fireAt, t("09:38", 20))
        XCTAssertFalse(alert.immediate(now: t("09:38")))
        XCTAssertEqual(alert.title, "Leave by 09:41")
        // The engaged card claims it at once...
        var engaged = ledger
        engaged.recordLens(.headsUp, plan: p, at: t("09:38"), engaged: true)
        XCTAssertEqual(LeaveNotices.diff(current: [alert], desired: notices(p, engaged, surface: lensUp(), at: t("09:38")),
                                         now: t("09:38")).remove, [alert.id])
        // ...and a card he is not engaged with leaves it where it is, to fire at 09:38:20 (A1), on every later tick.
        var unengaged = ledger
        unengaged.recordLens(.headsUp, plan: p, at: t("09:38"), engaged: false)
        let later = notices(p, unengaged, surface: lensUp(), at: t("09:38", 5))
        XCTAssertEqual(later.map(\.fireAt), [t("09:38", 20)])
        XCTAssertTrue(LeaveNotices.diff(current: [alert], desired: later, now: t("09:38", 5)).isEmpty)

        // The resting frame (glasses on, no conversation) offered the card at 09:40:50: the alert waits for the card's 20 s
        // to be confirmed (09:41:10); unconfirmed by then it is the phone's, and the same alert is due.
        var resting = phoneOnly()
        resting.restingWanted = true
        resting.worn = true
        resting.donned = true
        var r = LeaveLedger(zone: london)
        let offered = LeavePushPolicy.decide(p, ledger: r, surface: resting, settings: settings(), proactive: proactive,
                                             now: t("09:40", 50))
        XCTAssertEqual(offered, .resting(.headsUp))
        r.note(offered, plan: p, at: t("09:40", 50))
        let waiting = try XCTUnwrap(notices(p, r, offered, surface: resting, at: t("09:40", 50)).first)
        XCTAssertEqual(waiting.fireAt, t("09:41", 10))
        let atLeave = plan(.now)
        let unconfirmed = LeavePushPolicy.decide(atLeave, ledger: r, surface: resting, settings: settings(), proactive: proactive,
                                                 now: t("09:41", 10))
        XCTAssertEqual(unconfirmed, .phone(.headsUp))
        let fallback = notices(atLeave, r, unconfirmed, surface: resting, at: t("09:41", 10))
        XCTAssertEqual(fallback.map(\.fireAt), [t("09:41", 10)])
        XCTAssertTrue(LeaveNotices.diff(current: [waiting], desired: fallback, now: t("09:41", 9)).isEmpty, "the same alert")

        // On time, the grace still runs from the heads-up time: the card at 09:36 leaves the alert at 09:36:20.
        var onTime = LeaveLedger(zone: london)
        onTime.note(.lens(.headsUp), plan: p, at: t("09:36"))
        XCTAssertEqual(notices(p, onTime, .lens(.headsUp), surface: lensUp(), at: t("09:36")).map(\.fireAt), [t("09:36", 20)])
    }

    func testAlertHasTheClockAndAgeAndIsSilentDuringAMemo() throws {
        // A fresh fix: the clock in the title, the relative form only in the body.
        let fresh = try XCTUnwrap(notices(plan(.soon, fix: "09:35"), at: t("09:35")).first)
        XCTAssertEqual(fresh.title, "Leave by 09:41")
        XCTAssertEqual(fresh.body, "in 5 min · 10:00 ML lecture · 14 min walk")
        XCTAssertTrue(fresh.sound)
        // The plan's fix older than 15 min when the alert fires: the body ends with where the time came from.
        let old = try XCTUnwrap(notices(plan(.later, fix: "08:19"), at: t("08:20")).first)
        XCTAssertEqual(old.title, "Leave by 09:41")
        XCTAssertEqual(old.body, "in 5 min · 10:00 ML lecture · 14 min walk · from 08:19")
        // Exactly 15 min is not older; the latest fix, when the engine passes it, is the one that counts.
        XCTAssertEqual(notices(plan(.later, fix: "08:19"), at: t("08:20"), fixAt: t("09:21", 20)).first?.body,
                       "in 5 min · 10:00 ML lecture · 14 min walk")
        XCTAssertEqual(notices(plan(.later, fix: "08:19"), at: t("08:20"), fixAt: t("09:21", 19)).first?.body,
                       "in 5 min · 10:00 ML lecture · 14 min walk · from 09:21")
        XCTAssertEqual(LeaveTiming.alertFixAgeShown, 15 * 60)
        // The 12-hour clock.
        let h12 = try XCTUnwrap(notices(plan(.later, fix: "08:19"), at: t("08:20"), h24: false).first)
        XCTAssertEqual(h12.title, "Leave by 9:41am")
        XCTAssertEqual(h12.body, "in 5 min · 10:00am ML lecture · 14 min walk · from 8:19am")

        // During a memo: at once and silent (critique A3, B7).
        var memo = phoneOnly()
        memo.memoRecording = true
        let quiet = try XCTUnwrap(notices(plan(.headsUp), nil, .phone(.headsUp), surface: memo, at: t("09:36")).first)
        XCTAssertFalse(quiet.sound)
        XCTAssertEqual(quiet.fireAt, t("09:36"))
        XCTAssertEqual(quiet.body, "in 5 min · 10:00 ML lecture · 14 min walk")
        XCTAssertFalse(try XCTUnwrap(notices(plan(.soon), surface: memo, at: t("09:30")).first).sound, "built during a memo")
        // The Sound setting off: no sound.
        XCTAssertFalse(try XCTUnwrap(notices(plan(.soon), settings: settings(sound: false), at: t("09:35")).first).sound)

        // Transit: the line and its time; a line on an alert adds its status.
        let good = try XCTUnwrap(notices(tubePlan(.soon), at: t("09:16")).first)
        XCTAssertEqual(good.title, "Leave by 09:28")
        XCTAssertEqual(good.body, "in 5 min · 10:00 Seminar · Piccadilly 26 min")
        XCTAssertEqual(notices(tubePlan(.soon, severity: 6, desc: "Severe Delays"), at: t("09:16")).first?.body,
                       "in 5 min · 10:00 Seminar · Piccadilly 26 min · severe delays")
        XCTAssertTrue(try XCTUnwrap(notices(tubePlan(.soon, severity: 6, desc: "Severe Delays"), at: t("09:16")).first).lineAlert)
        XCTAssertFalse(good.lineAlert)
        // A hedged timetable time keeps its "?".
        XCTAssertEqual(notices(plan(.soon, trip: trip(hedged: true)), at: t("09:35")).first?.body,
                       "in 5 min · 10:00? ML lecture · 14 min walk")
        // A bus and a MapKit transit time (no legs).
        var bus = tubePlan(.soon, minutes: 18)
        bus.route.legs[1].mode = .bus
        bus.route.legs[1].lineName = "26"
        XCTAssertEqual(notices(bus, at: t("09:16")).first?.body, "in 5 min · 10:00 Seminar · Bus 26, 18 min")
        var mapkit = tubePlan(.soon)
        mapkit.route.legs = []
        mapkit.route.provider = .mapkitTransit
        mapkit.statuses = []
        XCTAssertEqual(notices(mapkit, at: t("09:16")).first?.body, "in 5 min · 10:00 Seminar · 26 min by transit")
    }

    // MARK: - Changes

    func testDiffOnlyOnRealChange() throws {
        let a = try XCTUnwrap(notices(plan(.soon, fix: "09:30"), at: t("09:30")).first)
        XCTAssertEqual(a.fireAt, t("09:36", 20))
        // Nothing changed: nothing to do.
        var ch = LeaveNotices.diff(current: [a], desired: [a], now: t("09:31"))
        XCTAssertEqual(ch.add, [])
        XCTAssertEqual(ch.remove, [])
        XCTAssertEqual(ch.pending, [a])
        XCTAssertTrue(ch.isEmpty)
        // The same plan a minute later, from a fresher fix and the same leave time: no change.
        let again = try XCTUnwrap(notices(plan(.soon, fix: "09:31"), at: t("09:31")).first)
        XCTAssertEqual(LeaveNotices.diff(current: [a], desired: [again], now: t("09:31")).add, [])
        // Moved by less than a minute with the same words: kept as it is.
        var nudged = a
        nudged.fireAt = a.fireAt.addingTimeInterval(59)
        ch = LeaveNotices.diff(current: [a], desired: [nudged], now: t("09:31"))
        XCTAssertEqual(ch.add, [])
        XCTAssertEqual(ch.pending, [a])
        // Moved a minute with the same words: replaced under the same id.
        var minute = a
        minute.fireAt = a.fireAt.addingTimeInterval(-60)
        ch = LeaveNotices.diff(current: [a], desired: [minute], now: t("09:31"))
        XCTAssertEqual(ch.add, [minute])
        XCTAssertEqual(ch.remove, [])
        XCTAssertEqual(ch.pending, [minute])
        // The leave time moved (09:40): new time, new words, the same id.
        let moved = try XCTUnwrap(notices(plan(.soon, leave: "09:40", fix: "09:30"), at: t("09:30")).first)
        XCTAssertEqual(moved.id, a.id)
        XCTAssertEqual(LeaveNotices.diff(current: [a], desired: [moved], now: t("09:31")).add, [moved])
        // The words changed (the fix it came from would be old when it fires): replaced.
        let worded = try XCTUnwrap(notices(plan(.soon, fix: "09:30"), at: t("09:30"), fixAt: t("09:10")).first)
        XCTAssertNotEqual(worded.body, a.body)
        XCTAssertEqual(worded.fireAt, a.fireAt)
        XCTAssertEqual(LeaveNotices.diff(current: [a], desired: [worded], now: t("09:31")).add, [worded])
        // The sound changed (the setting, a memo): replaced.
        let silent = try XCTUnwrap(notices(plan(.soon, fix: "09:30"), settings: settings(sound: false), at: t("09:30")).first)
        XCTAssertEqual(LeaveNotices.diff(current: [a], desired: [silent], now: t("09:31")).add, [silent])
        // A new one is added; one no longer wanted is removed.
        let other = try XCTUnwrap(notices(plan(.later, trip: trip("cal-other", start: "11:00"), leave: "10:41", fix: "09:30"),
                                          at: t("09:30")).first)
        ch = LeaveNotices.diff(current: [a], desired: [other], now: t("09:31"))
        XCTAssertEqual(ch.add, [other])
        XCTAssertEqual(ch.remove, [a.id])
        XCTAssertEqual(ch.pending, [other])
        // One that already fired is no longer pending: never removed, never kept.
        ch = LeaveNotices.diff(current: [a], desired: [], now: t("09:36", 20))
        XCTAssertEqual(ch.remove, [])
        XCTAssertEqual(ch.pending, [])
    }

    func testHoldPushesThePendingAlertPastTheDeadline() throws {
        let p = plan(.headsUp)
        let scheduled = try XCTUnwrap(notices(p, at: t("09:35")).first)
        XCTAssertEqual(scheduled.fireAt, t("09:36", 20))
        // A busy floor from 09:36:00 to 09:36:30: the same alert moves to 09:36:35.
        var ledger = LeaveLedger(zone: london)
        let floor = LeavePushDecision.hold(.headsUp, until: t("09:36", 30), why: .floor)
        ledger.note(floor, plan: p, at: t("09:36"))
        let held = notices(p, ledger, floor, surface: lensUp(), at: t("09:36"))
        XCTAssertEqual(held.map(\.id), [scheduled.id])
        XCTAssertEqual(held.first?.fireAt, t("09:36", 35))
        let ch = LeaveNotices.diff(current: [scheduled], desired: held, now: t("09:36"))
        XCTAssertEqual(ch.add.map(\.fireAt), [t("09:36", 35)], "a 15 s move, applied because a hold made it")
        XCTAssertEqual(ch.remove, [], "the same id replaces the pending request")
        XCTAssertEqual(LeaveTiming.alertAfterHold, 5)
        // A busy lens holds up to 09:37:00, so 09:37:05.
        let busy = LeavePushDecision.hold(.headsUp, until: t("09:37"), why: .lensBusy)
        XCTAssertEqual(notices(p, ledger, busy, surface: lensUp(), at: t("09:36", 10)).first?.fireAt, t("09:37", 5))
        // The hold ends with an unengaged lens card: the alert stays where the hold put it (15 s back is no change).
        let pushed = try XCTUnwrap(held.first)
        var shown = ledger
        shown.recordLens(.headsUp, plan: p, at: t("09:36", 30), engaged: false)
        let after = LeaveNotices.diff(current: [pushed], desired: notices(p, shown, surface: lensUp(), at: t("09:36", 30)),
                                      now: t("09:36", 30))
        XCTAssertEqual(after.add, [])
        XCTAssertEqual(after.pending.map(\.fireAt), [t("09:36", 35)])
        // ...and an engaged one cancels it.
        var engaged = ledger
        engaged.recordLens(.headsUp, plan: p, at: t("09:36", 30), engaged: true)
        XCTAssertEqual(LeaveNotices.diff(current: [pushed], desired: notices(p, engaged, surface: lensUp(), at: t("09:36", 30)),
                                         now: t("09:36", 30)).remove, [pushed.id])
        // A follow-up held the same way: the change alert waits for the hold's end + 5 s.
        let tube = tubePlan(.now, leave: "09:24", severity: 6, desc: "Severe Delays")
        var t2 = LeaveLedger(zone: london)
        t2.recordLens(.headsUp, plan: tubePlan(.headsUp), at: t("09:23"), engaged: true)
        let hold2 = LeavePushDecision.hold(.change, until: t("09:25", 30), why: .floor)
        t2.note(hold2, plan: tube, at: t("09:25"))
        XCTAssertEqual(notices(tube, t2, hold2, surface: lensUp(), at: t("09:25")).map(\.fireAt), [t("09:25", 35)])
    }

    func testHoldAcrossTheLeaveTimeKeepsTheMovedAlert() throws {
        // Critique A3: the heads-up first became due at 09:40:35 while Aster was speaking, so its alert moved past the wait,
        // to 09:41:10. At the leave time the wait still runs, and the alert stays where it was moved.
        var ledger = LeaveLedger(zone: london)
        let floor = LeavePushDecision.hold(.headsUp, until: t("09:41", 5), why: .floor)
        ledger.note(floor, plan: plan(.headsUp), at: t("09:40", 35))
        let held = notices(plan(.headsUp), ledger, floor, surface: lensUp(), at: t("09:40", 35))
        XCTAssertEqual(held.map(\.fireAt), [t("09:41", 10)])
        let atLeave = notices(plan(.now), ledger, floor, surface: lensUp(), at: t("09:41"))
        XCTAssertEqual(atLeave.map(\.fireAt), [t("09:41", 10)])
        let ch = LeaveNotices.diff(current: held, desired: atLeave, now: t("09:41"))
        XCTAssertEqual(ch.remove, [], "the leave time passing never cancels a heads-up still owed")
        XCTAssertEqual(ch.add, [])
        XCTAssertEqual(ch.pending.map(\.fireAt), [t("09:41", 10)])
        // The wait ends with a card he is not engaged with: the alert still fires (critique A1). An engaged one claims it.
        var unengaged = ledger
        unengaged.recordLens(.headsUp, plan: plan(.now), at: t("09:41", 5), engaged: false)
        XCTAssertEqual(LeaveNotices.diff(current: held, desired: notices(plan(.now), unengaged, surface: lensUp(), at: t("09:41", 5)),
                                         now: t("09:41", 5)).pending.map(\.fireAt), [t("09:41", 10)])
        var engaged = ledger
        engaged.recordLens(.headsUp, plan: plan(.now), at: t("09:41", 5), engaged: true)
        XCTAssertEqual(LeaveNotices.diff(current: held, desired: notices(plan(.now), engaged, surface: lensUp(), at: t("09:41", 5)),
                                         now: t("09:41", 5)).remove, held.map(\.id))
        // A busy lens from 09:40:15: the wait ends on the phone at 09:41:15, and the phone's alert is the moved one.
        var covered = LeaveLedger(zone: london)
        let busy = LeavePushDecision.hold(.headsUp, until: t("09:41", 15), why: .lensBusy)
        covered.note(busy, plan: plan(.headsUp), at: t("09:40", 15))
        let moved = notices(plan(.headsUp), covered, busy, surface: lensUp(), at: t("09:40", 15))
        XCTAssertEqual(moved.map(\.fireAt), [t("09:41", 20)])
        let end = LeaveNotices.diff(current: moved, desired: notices(plan(.now), covered, .phone(.headsUp), surface: lensUp(),
                                                                     at: t("09:41", 15)), now: t("09:41", 15))
        XCTAssertEqual(end.remove, [])
        XCTAssertEqual(end.pending.map(\.fireAt), [t("09:41", 20)])
        // Still only a heads-up that became due, and only through the leave time itself.
        XCTAssertEqual(notices(plan(.now), at: t("09:41")), [], "never due: no heads-up alert from the leave time on")
        for stage in [LeaveStage.late, .underway, .there, .gone] {
            XCTAssertEqual(notices(plan(stage), ledger, at: t("09:44")), [], "\(stage)")
        }
    }

    func testCancelOnlyOnEngagedLensTripGoneOrStagePassed() throws {
        let p = plan(.headsUp)
        let pending = notices(p, at: t("09:35"))
        let id = try XCTUnwrap(pending.first?.id)
        func removed(_ desired: [LeaveNotice]) -> [String] {
            LeaveNotices.diff(current: pending, desired: desired, now: t("09:36", 10)).remove
        }
        // Kept: an unengaged lens card, a hold, a fresher fix with the same leave time, a leave time 2 min later.
        var unengaged = LeaveLedger(zone: london)
        unengaged.recordLens(.headsUp, plan: p, at: t("09:36", 5), engaged: false)
        XCTAssertEqual(removed(notices(p, unengaged, surface: lensUp(), at: t("09:36", 10))), [])
        var held = LeaveLedger(zone: london)
        let hold = LeavePushDecision.hold(.headsUp, until: t("09:36", 30), why: .floor)
        held.note(hold, plan: p, at: t("09:36"))
        XCTAssertEqual(removed(notices(p, held, hold, surface: lensUp(), at: t("09:36", 10))), [])
        XCTAssertEqual(removed(notices(plan(.headsUp, fix: "09:36"), at: t("09:36", 10))), [])
        XCTAssertEqual(removed(notices(plan(.soon, leave: "09:43"), at: t("09:36", 10))), [], "moved, not removed")
        // Cancelled: the lens card went up while he was engaged (or he pressed Done on it).
        var engaged = LeaveLedger(zone: london)
        engaged.recordLens(.headsUp, plan: p, at: t("09:36", 5), engaged: true)
        XCTAssertEqual(removed(notices(p, engaged, surface: lensUp(), at: t("09:36", 10))), [id])
        // Cancelled: the trip is gone (moved away, cancelled, deleted) on a read that can be trusted.
        XCTAssertEqual(removed(LeaveNotices.plan(nil, ledger: LeaveLedger(zone: london), decision: .none(.noTrip),
                                                 surface: phoneOnly(), settings: settings(), now: t("09:36", 10), zone: london,
                                                 uses24h: true)), [id])
        // Cancelled: the stage passed (on his way, there, the event over).
        for stage in [LeaveStage.underway, .there, .gone] {
            XCTAssertEqual(removed(notices(plan(stage), at: t("09:36", 10))), [id], "\(stage)")
        }
        // Off is complete and immediate: Time to leave off or the alert off cancels it too.
        XCTAssertEqual(removed(notices(p, settings: settings(on: false), at: t("09:36", 10))), [id])
        XCTAssertEqual(removed(notices(p, settings: settings(alerts: false), at: t("09:36", 10))), [id])
    }

    func testLateAndChangeImmediateWithinCaps() throws {
        // §1.2: the heads-up alert went out for the 09:28 tube. At 09:25 the line is on severe delays and the plan now
        // leaves at 09:24. With no lens, the change alert is posted at once.
        let heads = tubePlan(.headsUp)
        var ledger = LeaveLedger(zone: london)
        ledger.recordAlert(try XCTUnwrap(notices(heads, at: t("09:16")).first))
        let changed = tubePlan(.now, leave: "09:24", minutes: 31, severity: 6, desc: "Severe Delays")
        let decision = LeavePushPolicy.decide(changed, ledger: ledger, surface: phoneOnly(), settings: settings(),
                                              proactive: ProactiveLedger(zone: london), now: t("09:25"))
        XCTAssertEqual(decision, .phone(.change))
        ledger.note(decision, plan: changed, at: t("09:25"))
        let change = notices(changed, ledger, decision, at: t("09:25"))
        XCTAssertEqual(change.map(\.kind), [.change])
        let c = try XCTUnwrap(change.first)
        XCTAssertEqual(c.id, "leave.\(changed.trip.key).change")
        XCTAssertEqual(c.fireAt, t("09:25"))
        XCTAssertTrue(c.immediate(now: t("09:25")))
        XCTAssertEqual(c.title, "Leave by 09:24")
        XCTAssertEqual(c.body, "4 min earlier · Piccadilly: severe delays · 10:00 Seminar")
        XCTAssertEqual(c.userInfo, ["leave": "change", "trip": changed.trip.key])

        // Late (with "Remind me again" on): at once too.
        let remind = settings(remind: true)
        let lecture = plan(.headsUp)
        var l = LeaveLedger(zone: london)
        l.recordAlert(try XCTUnwrap(notices(lecture, at: t("09:35")).first))
        let late = plan(.late, fix: "09:49", eta: "10:04", late: 4)
        let lateDecision = LeavePushPolicy.decide(late, ledger: l, surface: phoneOnly(), settings: remind,
                                                  proactive: ProactiveLedger(zone: london), now: t("09:50"))
        XCTAssertEqual(lateDecision, .phone(.late))
        l.note(lateDecision, plan: late, at: t("09:50"))
        let n = try XCTUnwrap(notices(late, l, lateDecision, settings: remind, at: t("09:50")).first)
        XCTAssertEqual(n.kind, .late)
        XCTAssertEqual(n.fireAt, t("09:50"))
        XCTAssertEqual(n.title, "Running late")
        XCTAssertEqual(n.body, "Arrive 10:04 for 10:00 ML lecture")

        // Within the caps: 2 alerts per event...
        l.recordAlert(n)
        XCTAssertEqual(l.trip(late.trip.key).alerts, 2)
        let earlier = plan(.late, leave: "09:37", fix: "09:51", eta: "10:05", late: 5)
        l.note(.phone(.change), plan: earlier, at: t("09:51"))
        XCTAssertEqual(notices(earlier, l, .phone(.change), settings: remind, at: t("09:51")), [])
        // ...and 6 a day.
        var day = LeaveLedger(zone: london)
        for (i, start) in ["07:00", "07:30", "08:00"].enumerated() {
            let other = plan(.headsUp, trip: trip("cal-\(i)", start: start), leave: start)
            day.recordAlert(LeaveNotice(id: LeaveNotices.id(trip: other.trip.key, kind: .headsUp), tripKey: other.trip.key,
                                        kind: .headsUp, fireAt: t(start), title: "", body: "", sound: true, leaveAt: other.leaveAt,
                                        lineAlert: false, tripStart: other.trip.start))
            day.recordAlert(LeaveNotice(id: LeaveNotices.id(trip: other.trip.key, kind: .change), tripKey: other.trip.key,
                                        kind: .change, fireAt: t(start, 60), title: "", body: "", sound: true,
                                        leaveAt: other.leaveAt, lineAlert: false, tripStart: other.trip.start))
        }
        XCTAssertEqual(day.alertCount(at: t("09:00")), 6)
        day.recordLens(.headsUp, plan: heads, at: t("09:23"), engaged: true)
        day.note(.phone(.change), plan: changed, at: t("09:25"))
        XCTAssertEqual(notices(changed, day, .phone(.change), at: t("09:25")), [])
        // The per-event cap is a backstop that one heads-up and one follow-up never reach: an event whose ledger already
        // holds two alerts gets no third, not even its heads-up.
        var two = LeaveLedger(zone: london)
        for kind in [LeaveCardKind.now, .late] {
            two.recordAlert(LeaveNotice(id: LeaveNotices.id(trip: lecture.trip.key, kind: kind), tripKey: lecture.trip.key,
                                        kind: kind, fireAt: t("08:00"), title: "", body: "", sound: true, leaveAt: lecture.leaveAt,
                                        lineAlert: false, tripStart: lecture.trip.start))
        }
        XCTAssertEqual(two.trip(lecture.trip.key).alerts, 2)
        XCTAssertEqual(notices(plan(.soon), two, at: t("09:30")), [])
        XCTAssertEqual(notices(plan(.soon), LeaveLedger(zone: london), at: t("09:30")).map(\.kind), [.headsUp])

        // Routed to the lens instead, a follow-up's alert waits 20 s for an engaged card to claim it (critique A1).
        var lens = LeaveLedger(zone: london)
        lens.recordLens(.headsUp, plan: heads, at: t("09:23"), engaged: true)
        lens.note(.lens(.change), plan: changed, at: t("09:25"))
        XCTAssertEqual(notices(changed, lens, .lens(.change), surface: lensUp(), at: t("09:25")).map(\.fireAt), [t("09:25", 20)])
        var claimed = lens
        claimed.recordLens(.change, plan: changed, at: t("09:25", 2), engaged: true)
        XCTAssertEqual(notices(changed, claimed, surface: lensUp(), at: t("09:25", 3)), [])
        var unclaimed = lens
        unclaimed.recordLens(.change, plan: changed, at: t("09:25", 2), engaged: false)
        XCTAssertEqual(notices(changed, unclaimed, surface: lensUp(), at: t("09:25", 3)).map(\.fireAt), [t("09:25", 20)])
        // A follow-up whose stage passed is not alerted: on his way, the pending late alert goes.
        var routed = LeaveLedger(zone: london)
        routed.recordAlert(try XCTUnwrap(notices(lecture, at: t("09:35")).first))
        routed.note(.phone(.late), plan: late, at: t("09:50"))
        XCTAssertEqual(notices(late, routed, .phone(.late), settings: remind, at: t("09:50")).map(\.kind), [.late])
        let onTheWay = plan(.underway, fix: "09:50", eta: "10:04")
        XCTAssertEqual(notices(onTheWay, routed, .none(.notDue), settings: remind, at: t("09:51")), [])
    }

    func testLockedEmptyReadNeverCancels() throws {
        let p = plan(.headsUp)
        let pending = notices(p, at: t("09:35"))
        XCTAssertEqual(pending.count, 1)
        // A locked phone reads its calendar as empty: no trip, no plan. The scheduled alert stays (the cal critique's B5).
        let locked = LeaveNotices.diff(current: pending, desired: [], now: t("09:36"), lockedEmpty: true)
        XCTAssertEqual(locked.remove, [])
        XCTAssertEqual(locked.pending, pending)
        XCTAssertTrue(locked.isEmpty)
        // Unlocked, the same empty read is the trip gone.
        XCTAssertEqual(LeaveNotices.diff(current: pending, desired: [], now: t("09:36")).remove, pending.map(\.id))
        // A plan that is only unavailable for now (no fix, no route) while its trip is still in the read keeps its alert.
        let unavailable = LeaveNotices.diff(current: pending, desired: [], now: t("09:36"), keepTrips: [p.trip.key])
        XCTAssertEqual(unavailable.remove, [])
        XCTAssertEqual(unavailable.pending, pending)
        // A locked read still applies a real change to what it does plan.
        let moved = notices(plan(.headsUp, leave: "09:40"), at: t("09:35"))
        let lockedMove = LeaveNotices.diff(current: pending, desired: moved, now: t("09:35", 10), lockedEmpty: true)
        XCTAssertEqual(lockedMove.add, moved)
        XCTAssertEqual(lockedMove.remove, [])
    }

    func testSilentInsideAnotherLocatedEvent() throws {
        // B6: lecture A runs to 10:00; seminar B starts at 10:00, a 10 min walk away. The heads-up comes at A's end and the
        // phone stays silent in the room.
        let seminar = trip("cal-seminar", title: "Seminar")
        let b2b = plan(.headsUp, trip: seminar, leave: "10:00", travel: 10, fix: "09:50", previousEnd: "10:00")
        let n = try XCTUnwrap(notices(b2b, at: t("10:00")).first)
        XCTAssertFalse(n.sound)
        XCTAssertEqual(n.fireAt, t("10:00", 20))
        XCTAssertEqual(n.title, "Leave by 10:00")
        XCTAssertEqual(n.body, "Next: 10:00 Seminar · 10 min walk")
        // Its change alert is silent too.
        var ledger = LeaveLedger(zone: london)
        ledger.recordAlert(n)
        let delayed = plan(.headsUp, trip: seminar, leave: "10:00", travel: 10, fix: "10:00", previousEnd: "10:00")
        ledger.note(.phone(.change), plan: delayed, at: t("10:01"))
        XCTAssertEqual(notices(delayed, ledger, .phone(.change), at: t("10:01")).map(\.sound), [false])
        // Not back-to-back, the sound follows the setting.
        XCTAssertTrue(try XCTUnwrap(notices(plan(.soon), at: t("09:35")).first).sound)
    }

    func testForegroundPresentationOnlyForLeaveIds() {
        XCTAssertTrue(LeaveNotices.presentsInForeground(id: "leave.0123456789abcdef.heads_up"))
        XCTAssertTrue(LeaveNotices.presentsInForeground(id: LeaveNotices.id(trip: "0123456789abcdef", kind: .change)))
        for other in ["", "leave", "leaves.x", "camera.notice", "aster.leave.x", "Leave.0123.heads_up", " leave.x"] {
            XCTAssertFalse(LeaveNotices.presentsInForeground(id: other), other)
        }
        XCTAssertEqual(LeaveNotices.idPrefix, "leave.")
    }
}
