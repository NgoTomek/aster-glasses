// Wave 2 leave-now L6 (docs/wave2/leave-now-design.md §1.1-§1.3, §6.1, §6.2, critique A1, A3, B2, B3, D1, F1): the engine's
// step, replayed on a simulated clock. A stand-in shell (no app code) answers the engine's needs from a scripted world,
// fetches in at most 4 rounds, acts on the final decision as LeaveNowController.act does since L12 (a `.lens` decision
// made again at the send, one card at most a tick, then the final step after the card, whose notices alone are applied),
// keeps the pending alerts, and sleeps until the engine's next check or the next trigger. The engine's ledger and the
// shared ProactiveLedger carry over from step to step. Synthetic events, times and public-landmark coordinates only.
// Nothing here is hardware-verified.

import XCTest

final class LeaveEngineReplayTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let home = LeaveCoordinate(51.5290, -0.1255)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    private let kingsCross = LeaveCoordinate(51.5308, -0.1238)
    private let coventGarden = LeaveCoordinate(51.5129, -0.1243)

    private func t(_ hhmm: String, _ seconds: Double = 0) -> Date {
        monday.at(hhmm, in: london)!.addingTimeInterval(seconds)
    }

    private func settings(tfl: Bool = true) -> LeaveSettings {
        var x = ExperienceSettings()
        x.leaveTfL = tfl
        return LeaveSettings(x)
    }

    // MARK: - The scripted world and the stand-in shell

    /// What the phone would find out at a given moment (each answer carries that moment as its checked time).
    private struct World {
        var calendar: [LeaveCalendarEvent]
        var fix: (Date) -> LeaveFix?
        var place: LeavePlaceLookup? = nil
        var walk: (Date) -> LeaveRoute?
        var tfl: (Date) -> [TransitJourney]? = { _ in nil }
        var mapkitTransit: (Date) -> LeaveRoute? = { _ in nil }
        var statuses: (Date) -> [LineStatus] = { _ in [] }
        var surface: (Date) -> LeaveSurface
        var motion: (Date) -> [LeaveActivity] = { _ in [] }
        var regionExit: (Date) -> Bool = { _ in false }
    }

    /// A card the shell put on the lens.
    private struct Card: Equatable {
        var kind: LeaveCardKind
        var at: Date
        var engaged: Bool
        var leaveAt: Date
    }

    private final class Shell {
        let world: World
        var inputs: LeaveEngine.Inputs
        /// Each tick's decision, in order (for a card, the `.lens` decision made again at the send).
        private(set) var outputs: [LeaveEngine.Output] = []
        /// The steps after a card went up: the outputs whose notices that tick applied.
        private(set) var afterCard: [LeaveEngine.Output] = []
        private(set) var cards: [Card] = []
        /// Alerts that fired (pending when their time came).
        private(set) var delivered: [LeaveNotice] = []
        /// Every alert ever scheduled or replaced, and every id cancelled.
        private(set) var scheduled: [LeaveNotice] = []
        private(set) var cancelled: [String] = []
        private(set) var removedDelivered: [String] = []
        /// The rounds each tick fetched in, and every need asked for.
        private(set) var rounds: [Int] = []
        private(set) var needs: [LeaveNeed] = []
        /// Every step of every tick's fetch rounds, the ones the shell does not act on included.
        private(set) var stepped: [LeaveEngine.Output] = []
        /// L8: the latched "Leave:" line (L7), fed each tick's final answer as LeaveNowController will, and when it changed
        /// (a context send in a live conversation); when the plan was last evaluated; the cards he asked for.
        private(set) var latch = LeaveContextLatch()
        private(set) var lineChanges: [Date] = []
        private(set) var evaluatedAt: Date?
        private(set) var asks: [Ask] = []

        init(world: World, settings: LeaveSettings, zone: TimeZone) {
            self.world = world
            inputs = LeaveEngine.Inputs(now: Date(timeIntervalSince1970: 0), settings: settings, zone: zone, uses24h: true,
                                        ledger: LeaveLedger(zone: zone), proactive: ProactiveLedger(zone: zone))
        }

        /// One tick: read the trips, fetch what the engine needs (at most 4 rounds), act.
        @discardableResult
        func tick(_ now: Date) -> LeaveEngine.Output {
            inputs.now = now
            inputs.read = LeaveTrips.trips(calendar: world.calendar, timetable: [], now: now, zone: inputs.zone)
            inputs.surface = world.surface(now)
            inputs.motion = world.motion(now)
            inputs.regionExit = world.regionExit(now)
            inputs.round = 0
            inputs.attempted = []
            delivered += inputs.notices.filter { $0.fireAt <= now }
            var out = LeaveEngine.step(inputs)
            stepped.append(out)
            while !out.needs.isEmpty {
                needs += out.needs
                fetch(out.needs, trip: out.trip?.key, at: now)
                inputs.attempted.formUnion(out.needs.map(\.kind))
                inputs.round += 1
                inputs.ledger = out.ledger
                inputs.origin = out.origin
                out = LeaveEngine.step(inputs)
                stepped.append(out)
            }
            rounds.append(inputs.round)
            let final = act(out, at: now)
            evaluatedAt = now
            if latch.update(plan: final.plan, unavailable: final.unavailable, trip: final.trip, now: now, zone: inputs.zone,
                            uses24h: inputs.uses24h) {
                lineChanges.append(now)
            }
            return final
        }

        private func fetch(_ wanted: [LeaveNeed], trip key: String?, at now: Date) {
            for need in wanted {
                switch need {
                case .fix:
                    if let f = world.fix(now) { inputs.fix = f }
                case .place:
                    if let key, let p = world.place { inputs.places[key] = p }
                case .walk:
                    if let key, let r = world.walk(now) { inputs.routes[key, default: LeaveRoutes()].walk = r }
                case .tfl:
                    if let key, let j = world.tfl(now) {
                        inputs.routes[key, default: LeaveRoutes()].tfl = LeaveJourneys(journeys: j, checkedAt: now)
                        inputs.statuses = world.statuses(now)
                    }
                case .mapkitTransit:
                    if let key, let r = world.mapkitTransit(now) { inputs.routes[key, default: LeaveRoutes()].mapkitTransit = r }
                case .status:
                    inputs.statuses = world.statuses(now)
                case .arrivals:
                    break
                }
            }
        }

        /// What LeaveNowController.act does with the tick's final output (L12). A decision other than `.lens` is acted on as
        /// it is: its notices are applied. A `.lens` decision is made again at the send with no rounds left
        /// (`LeaveTiming.maxRounds`, so it is final whatever the clock did); if it still says `.lens`, the card goes up (the
        /// replay's lens always takes it) and is recorded with A1's engaged rule (`LeaveLedger.record`). One more step, final
        /// too, gives the notices to apply: only that step's, never the decision's (an alert is never posted for a card that
        /// just claimed it), plus the delivered alert the re-send on don takes out with its card. One card at most a tick.
        private func act(_ decided: LeaveEngine.Output, at now: Date) -> LeaveEngine.Output {
            guard case .lens = decided.push, decided.plan != nil else {
                outputs.append(decided)
                return apply(decided)
            }
            inputs.round = LeaveTiming.maxRounds
            inputs.ledger = decided.ledger
            inputs.origin = decided.origin
            let out = LeaveEngine.step(inputs)
            outputs.append(out)
            guard case .lens(let kind) = out.push, let plan = out.plan else { return apply(out) }
            let engaged = LeavePushPolicy.cancelsAlert(inputs.surface, settings: inputs.settings)
            inputs.ledger = out.ledger
            inputs.ledger.record(.sent(cardId: "replay-\(cards.count + 1)"), kind: kind, plan: plan, at: now, engaged: engaged)
            inputs.proactive.record(kind: .leave, at: now)
            cards.append(Card(kind: kind, at: now, engaged: engaged, leaveAt: plan.leaveAt))
            var after = LeaveEngine.step(inputs)
            XCTAssertEqual(after.needs, [], "the step after a card is a final one")
            after.notices.removeDelivered = out.notices.removeDelivered
            afterCard.append(after)
            return apply(after)
        }

        /// The notices of the output acted on; its ledger, origin and pending alerts carry over to the next tick.
        private func apply(_ out: LeaveEngine.Output) -> LeaveEngine.Output {
            inputs.ledger = out.ledger
            inputs.origin = out.origin
            inputs.notices = out.notices.pending
            scheduled += out.notices.add
            cancelled += out.notices.remove
            removedDelivered += out.notices.removeDelivered
            return out
        }

        /// Ticks from `start` to `end`, each at the engine's next check or the next trigger.
        func run(from start: Date, to end: Date, triggers: [Date] = []) {
            var now = start
            var count = 0
            while now <= end {
                let out = tick(now)
                var next = out.nextCheck
                if let trigger = triggers.sorted().first(where: { $0 > now }) { next = min(next, trigger) }
                count += 1
                guard next > now, count < 1_000 else {
                    XCTFail("the replay made no progress at \(now)")
                    return
                }
                now = next
            }
        }

        /// One "When should I leave?" (L8, critique B11).
        struct Ask {
            /// The card as it went up at the ask.
            var shown: LeaveAskedCard
            /// The card once the refresh landed (the same when nothing moved it).
            var card: LeaveAskedCard
            /// When the refresh's answers landed; nil when the plan was fresh enough.
            var refreshedAt: Date?
        }

        /// He asks at `now`. The card goes up at once from the latched line (what the model was given). A plan more than
        /// 3 min old is refreshed: a tick whose answers land `latency` seconds later, which may move the card in place once.
        @discardableResult
        func ask(at now: Date, refreshTakes latency: Double = 2) -> Ask? {
            guard let shown = LeaveAskedCard(latched: latch.snapshot, at: now) else { return nil }
            var card = shown
            var refreshedAt: Date?
            if LeaveVoice.refreshNeeded(evaluatedAt: evaluatedAt, now: now) {
                let landed = now.addingTimeInterval(latency)
                card.refreshed(tick(landed).plan, at: landed)
                refreshedAt = landed
            }
            let ask = Ask(shown: shown, card: card, refreshedAt: refreshedAt)
            asks.append(ask)
            return ask
        }
    }

    // MARK: - §1.1 A normal weekday, walking

    /// The 10:00 ML lecture at Bush House, 14 min from home on foot (leave 09:41). At 09:31 he starts Aster; at the
    /// heads-up (09:36) Aster is speaking until 09:36:08. He leaves at 09:41: walking from 09:40, the start region's exit
    /// at 09:42.
    private func morningWalk(engagedAtCard: Bool) -> World {
        let lecture = LeaveCalendarEvent(id: "cal-ml", title: "ML lecture", start: t("10:00"), end: t("11:00"),
                                         location: "Bush House, Strand, London", placeTitle: "Bush House", geo: bushHouse)
        return World(
            calendar: [lecture],
            fix: { now in
                let walked = max(0, now.timeIntervalSince(self.t("09:41")))
                let share = min(1, walked / 840)
                let c = LeaveCoordinate(self.home.latitude + (self.bushHouse.latitude - self.home.latitude) * share,
                                        self.home.longitude + (self.bushHouse.longitude - self.home.longitude) * share)
                return LeaveFix(coordinate: c, accuracy: 20, at: now)
            },
            walk: { now in
                let left = max(60, 840 - max(0, now.timeIntervalSince(self.t("09:41"))))
                return LeaveRoute(kind: .walk, travelSeconds: left, provider: .mapkitWalk, checkedAt: now)
            },
            surface: { now in
                var s = LeaveSurface()
                s.notificationsAllowed = true
                s.appActive = now < self.t("08:25")
                guard now >= self.t("09:31") else { return s }
                s.conversationLensUp = true
                s.worn = true
                s.donned = true
                s.lensAvailable = true
                s.floorBusy = now >= self.t("09:35", 40) && now < self.t("09:36", 8)
                if engagedAtCard {
                    s.micOpenKeepAwake = !s.floorBusy
                    s.lastActivityAge = now.timeIntervalSince(self.t("09:35", 30))
                } else {
                    s.lastActivityAge = now.timeIntervalSince(self.t("09:35", 20))
                }
                return s
            },
            motion: { now in now >= self.t("09:40") ? [.walking, .walking, .walking] : [.stationary, .stationary, .stationary] },
            regionExit: { now in now >= self.t("09:42") })
    }

    func testMorningWalkWithConversationEngaged() throws {
        let shell = Shell(world: morningWalk(engagedAtCard: true), settings: settings(), zone: london)
        shell.run(from: t("08:20"), to: t("09:50"), triggers: [t("09:31"), t("09:36", 8), t("09:42")])

        // 08:20: the plan holds (leave 09:41) and one alert is scheduled for 09:36:20 as the backup.
        let launch = try XCTUnwrap(shell.outputs.first)
        let plan = try XCTUnwrap(launch.plan)
        XCTAssertEqual(plan.leaveAt, t("09:41"))
        XCTAssertEqual(plan.route.travelMinutes, 14)
        XCTAssertEqual(plan.stage, .later)
        XCTAssertEqual(launch.notices.add.map(\.kind), [.headsUp])
        XCTAssertEqual(launch.notices.add.first?.fireAt, t("09:36", 20))
        XCTAssertEqual(launch.notices.add.first?.title, "Leave by 09:41")
        let alertId = try XCTUnwrap(launch.notices.add.first?.id)

        // 09:36:00: Aster is speaking, so the card waits for the floor and the alert moves past the wait.
        let heads = try XCTUnwrap(shell.outputs.first { $0.push.kind == .headsUp })
        XCTAssertEqual(heads.push, .hold(.headsUp, until: t("09:36", 30), why: .floor))
        XCTAssertEqual(heads.notices.add.first?.fireAt, t("09:36", 35))

        // 09:36:08: the floor is free: exactly one card, sent while he is engaged, so the alert is cancelled.
        XCTAssertEqual(shell.cards, [Card(kind: .headsUp, at: t("09:36", 8), engaged: true, leaveAt: t("09:41"))])
        XCTAssertTrue(shell.cancelled.contains(alertId))
        XCTAssertEqual(shell.delivered, [], "no phone alert")
        XCTAssertTrue(shell.inputs.notices.isEmpty)

        // 09:41: "Leave now" stays off by default (D1); 09:42: the start region's exit makes him underway. Nothing more.
        XCTAssertEqual(shell.outputs.last { $0.plan != nil && $0.nextCheck > t("09:41") && $0.nextCheck <= t("09:42") }?.plan?.stage,
                       .now)
        XCTAssertEqual(shell.outputs.last?.plan?.stage, .underway)
        XCTAssertEqual(shell.inputs.ledger.trip(plan.trip.key).lensCards, 1)
        XCTAssertEqual(shell.inputs.ledger.trip(plan.trip.key).seen, [.headsUp])
        XCTAssertEqual(shell.inputs.ledger.alertCount(at: t("09:50")), 0)
        XCTAssertEqual(shell.inputs.proactive.used(at: t("09:50")), 1, "one entry in the shared budget")
        // Every tick fetched in at most 4 rounds; inside the window the fix stays fresh.
        XCTAssertLessThanOrEqual(shell.rounds.max() ?? 0, LeaveTiming.maxRounds)

        // A longer answer: Aster talks until 09:37:10. The engine wakes at the wait's end, so the silent card goes up at
        // 09:36:30 over the busy floor (A3); he has not spoken for a minute, so the alert stays and fires at 09:36:35.
        var longAnswer = morningWalk(engagedAtCard: true)
        let talking = longAnswer.surface
        longAnswer.surface = { now in
            var s = talking(now)
            if now >= self.t("09:35", 40), now < self.t("09:37", 10) {
                s.floorBusy = true
                s.micOpenKeepAwake = false
            }
            return s
        }
        let long = Shell(world: longAnswer, settings: settings(), zone: london)
        long.run(from: t("08:20"), to: t("09:40"), triggers: [t("09:31")])
        XCTAssertEqual(long.cards, [Card(kind: .headsUp, at: t("09:36", 30), engaged: false, leaveAt: t("09:41"))])
        XCTAssertEqual(long.delivered.map(\.fireAt), [t("09:36", 35)])
        XCTAssertEqual(shell.needs.filter { $0.kind == .tfl }.count, 1,
                       "transit asked once, beside the first walk; a 14 min walk never needs it again")
    }

    func testMorningWalkNotEngagedKeepsTheAlert() throws {
        let shell = Shell(world: morningWalk(engagedAtCard: false), settings: settings(), zone: london)
        shell.run(from: t("08:20"), to: t("09:50"), triggers: [t("09:31"), t("09:36", 8), t("09:42")])
        // The card still goes up at 09:36:08, but he has not spoken for 48 s and the mic is not open: the alert stays where
        // the hold put it (09:36:35) and fires (critique A1).
        XCTAssertEqual(shell.cards, [Card(kind: .headsUp, at: t("09:36", 8), engaged: false, leaveAt: t("09:41"))])
        XCTAssertEqual(shell.delivered.map(\.kind), [.headsUp])
        XCTAssertEqual(shell.delivered.first?.fireAt, t("09:36", 35))
        XCTAssertEqual(shell.delivered.first?.title, "Leave by 09:41")
        XCTAssertEqual(shell.cancelled, [])
        let key = try XCTUnwrap(shell.outputs.first?.plan?.trip.key)
        XCTAssertEqual(shell.inputs.ledger.trip(key).alerts, 1)
        XCTAssertEqual(shell.inputs.ledger.trip(key).notified, [.headsUp])
        XCTAssertEqual(shell.inputs.ledger.trip(key).lensCards, 1)
        XCTAssertEqual(shell.removedDelivered, [], "the card was already up: no re-send, nothing taken out")
    }

    // MARK: - §1.2 A tube day with a delay

    /// The 10:00 Seminar at Covent Garden from King's Cross: a 35 min walk, so the Piccadilly line. The latest journey
    /// arriving by 09:55 starts at 09:28 (heads-up 09:23). At 09:25 the line turns to severe delays and the journeys move:
    /// the latest in time now starts at 09:24, already due.
    private func tubeDay(tfl: Bool = true, engaged: Bool = true) -> World {
        let seminar = LeaveCalendarEvent(id: "cal-seminar", title: "Seminar", start: t("10:00"), end: t("11:00"),
                                         location: "Covent Garden, London", placeTitle: "Covent Garden", geo: coventGarden)
        func journey(_ start: String, _ arrive: String) -> TransitJourney {
            let s = t(start), a = t(arrive)
            return TransitJourney(startAt: s, arriveAt: a, legs: [
                TransitLeg(mode: .walking, durationSeconds: 360, departAt: s),
                TransitLeg(mode: .tube, lineId: "piccadilly", lineName: "Piccadilly", durationSeconds: a.timeIntervalSince(s) - 360,
                           departAt: s.addingTimeInterval(360), fromName: "King's Cross St. Pancras Underground Station",
                           fromNaptan: "940GZZLUKSX", directions: ["Heathrow Terminal 5"]),
            ])
        }
        let delayed = t("09:25")
        return World(
            calendar: [seminar],
            fix: { now in LeaveFix(coordinate: self.kingsCross, accuracy: 20, at: now) },
            walk: { now in LeaveRoute(kind: .walk, travelSeconds: 35 * 60, provider: .mapkitWalk, checkedAt: now) },
            tfl: { now in
                guard tfl else { return nil }
                return now < delayed
                    ? [journey("09:24", "09:51"), journey("09:25", "09:52"), journey("09:28", "09:54"), journey("09:32", "09:58")]
                    : [journey("09:24", "09:55"), journey("09:28", "10:00"), journey("09:32", "10:04")]
            },
            mapkitTransit: { now in
                LeaveRoute(kind: .transit, travelSeconds: 26 * 60, departAt: self.t("09:28"), arriveAt: self.t("09:54"),
                           provider: .mapkitTransit, checkedAt: now)
            },
            statuses: { now in
                let bad = now >= delayed
                return [LineStatus(lineId: "piccadilly", lineName: "Piccadilly", mode: .tube, severity: bad ? 6 : 10,
                                   description: bad ? "Severe Delays" : "Good Service", checkedAt: now)]
            },
            surface: { now in
                var s = LeaveSurface()
                s.notificationsAllowed = true
                guard now >= self.t("09:20") else { return s }
                s.conversationLensUp = true
                s.worn = true
                s.donned = true
                s.lensAvailable = true
                s.micOpenKeepAwake = engaged
                s.lastActivityAge = engaged ? 3 : 90
                return s
            })
    }

    func testTubeDelayChangeCard() throws {
        let shell = Shell(world: tubeDay(), settings: settings(), zone: london)
        shell.run(from: t("09:00"), to: t("09:45"), triggers: [t("09:20")])

        let first = try XCTUnwrap(shell.outputs.first?.plan)
        XCTAssertEqual(first.route.provider, .tfl)
        XCTAssertEqual(first.leaveAt, t("09:28"), "the latest journey arriving by 09:55")
        XCTAssertEqual(first.route.legs.first { $0.mode == .tube }?.lineName, "Piccadilly")

        // The heads-up at 09:23, then exactly one change card once the delay is seen: at the line's next status check
        // (statuses older than 2 min are checked on the next tick) and, because the line turned to an alert after the
        // journey was planned, with the journey re-planned in the same tick. It says go now: 09:24, 4 min earlier.
        XCTAssertEqual(shell.cards.map(\.kind), [.headsUp, .change])
        XCTAssertEqual(shell.cards.first?.at, t("09:23"))
        XCTAssertEqual(shell.cards.first?.leaveAt, t("09:28"))
        let change = try XCTUnwrap(shell.cards.last)
        XCTAssertGreaterThanOrEqual(change.at, t("09:25"))
        XCTAssertLessThanOrEqual(change.at, t("09:28"), "within one status check of the delay")
        XCTAssertEqual(change.leaveAt, t("09:24"))
        XCTAssertTrue(shell.cards.allSatisfy(\.engaged))
        let atChange = try XCTUnwrap(shell.outputs.first { $0.push == .lens(.change) })
        XCTAssertTrue(atChange.plan?.stage == .now || atChange.plan?.stage == .late, "already due")
        XCTAssertEqual(atChange.plan?.statuses.map(\.severity), [6])
        XCTAssertEqual(atChange.plan?.route.checkedAt, change.at, "the journey re-planned in the tick that saw the delay")
        // Engaged both times: no phone alert. Nothing after the one follow-up (running late stays off by default).
        XCTAssertEqual(shell.delivered, [])
        XCTAssertEqual(shell.inputs.ledger.trip(first.trip.key).lensCards, 2)
        XCTAssertEqual(shell.inputs.proactive.used(at: t("09:45")), 2)
        XCTAssertTrue(shell.needs.contains { $0.kind == .tfl })
        XCTAssertFalse(shell.needs.contains { $0.kind == .mapkitTransit }, "one transit source in London (F1)")
    }

    // MARK: - §1.3 Glasses off

    func testNoGlassesUsesOnlyNotification() throws {
        var world = morningWalk(engagedAtCard: true)
        world.surface = { _ in
            var s = LeaveSurface()
            s.notificationsAllowed = true
            return s
        }
        let shell = Shell(world: world, settings: settings(), zone: london)
        shell.run(from: t("08:20"), to: t("09:50"), triggers: [t("09:42")])
        // Nothing on the lens; the scheduled alert fires at 09:36:20, once.
        XCTAssertEqual(shell.cards, [])
        XCTAssertEqual(shell.delivered.map(\.kind), [.headsUp])
        XCTAssertEqual(shell.delivered.first?.fireAt, t("09:36", 20))
        XCTAssertEqual(shell.delivered.first?.title, "Leave by 09:41")
        XCTAssertEqual(shell.delivered.first?.body, "in 5 min · 10:00 ML lecture · 14 min walk")
        XCTAssertEqual(shell.delivered.first?.sound, true)
        XCTAssertEqual(shell.outputs.first { $0.push.kind == .headsUp }?.push, .phone(.headsUp))
        let key = try XCTUnwrap(shell.outputs.first?.plan?.trip.key)
        XCTAssertEqual(shell.inputs.ledger.trip(key).alerts, 1)
        XCTAssertEqual(shell.inputs.ledger.trip(key).lensCards, 0)
        XCTAssertEqual(shell.inputs.proactive.used(at: t("09:50")), 0)
        XCTAssertEqual(shell.cancelled, [])
    }

    func testGlassesOnAfterTheAlertResendTheCardOnceAndClearTheAlert() throws {
        // Design §1.3, the re-send on don, through the engine: glasses off at the heads-up, so the alert fires at 09:36:20.
        // At 09:38 he puts them on with a conversation live, still in the heads-up stage: the card goes up once, and the
        // delivered notification comes out of Notification Center with it. Nothing further.
        var world = morningWalk(engagedAtCard: true)
        let on = world.surface
        world.surface = { now in
            guard now >= self.t("09:38") else {
                var off = LeaveSurface()
                off.notificationsAllowed = true
                return off
            }
            return on(now)
        }
        let shell = Shell(world: world, settings: settings(), zone: london)
        shell.run(from: t("08:20"), to: t("09:50"), triggers: [t("09:38"), t("09:42")])
        let alert = try XCTUnwrap(shell.delivered.first)
        XCTAssertEqual(shell.delivered.map(\.kind), [.headsUp])
        XCTAssertEqual(alert.fireAt, t("09:36", 20))
        XCTAssertEqual(shell.cards, [Card(kind: .headsUp, at: t("09:38"), engaged: true, leaveAt: t("09:41"))])
        XCTAssertEqual(shell.removedDelivered, [alert.id])
        XCTAssertEqual(shell.outputs.first { $0.push == .lens(.headsUp) }?.notices.removeDelivered, [alert.id])
        XCTAssertEqual(shell.outputs.filter { !$0.notices.removeDelivered.isEmpty }.count, 1, "once")
        // As LeaveNowController.act applies it (L12): with the step after the card, once that card is on the lens.
        XCTAssertEqual(shell.afterCard.map(\.notices.removeDelivered), [[alert.id]])
        let key = try XCTUnwrap(shell.outputs.first?.plan?.trip.key)
        XCTAssertTrue(shell.inputs.ledger.trip(key).refired)
        XCTAssertEqual(shell.inputs.ledger.trip(key).lensCards, 1)
        XCTAssertEqual(shell.inputs.ledger.trip(key).alerts, 1)
        XCTAssertEqual(shell.cancelled, [])
    }

    func testWalkingOffWithoutARegionIsUnderwayFromTheKeptOrigin() throws {
        // Until the start region arrives (L16, behind flagLeaveBackground, off), a walker's only underway signal is the
        // distance from critique B3's origin: the first fix inside the active window, which the engine keeps in memory. No
        // region event at all here.
        var world = morningWalk(engagedAtCard: true)
        world.regionExit = { _ in false }
        let shell = Shell(world: world, settings: settings(), zone: london)
        shell.run(from: t("08:20"), to: t("09:50"), triggers: [t("09:31"), t("09:36", 8)])
        // Nothing is kept before the window opens (09:11); from then on the origin is home, and it stays home while he walks.
        XCTAssertNil(shell.outputs.first?.origin)
        let kept = shell.outputs.compactMap(\.origin)
        XCTAssertFalse(kept.isEmpty)
        XCTAssertTrue(kept.allSatisfy { $0.fix.coordinate == home }, "\(kept.map(\.fix.coordinate))")
        XCTAssertEqual(shell.outputs.last?.origin?.fix.coordinate, home)
        XCTAssertEqual(shell.outputs.last?.plan?.stage, .underway, "200 m and more from home, with no region")
        XCTAssertEqual(shell.cards.map(\.kind), [.headsUp])
    }

    // MARK: - Critique A3: a wait that runs past the leave time

    /// §1.1 with no fix until `firstFix`: the first plan (leave 09:41, a 14 min walk) comes inside the heads-up, so the
    /// heads-up first becomes due then. Aster speaks over `floor`; steps cover the lens over `lensBusy`. He is in the
    /// conversation but not engaged (no word for a minute, the mic not open), so a card leaves its alert to fire (critique
    /// A1). He stays at home.
    private func lateFirstPlan(firstFix: Date, floor: Range<Date>? = nil, lensBusy: Range<Date>? = nil) -> World {
        var world = morningWalk(engagedAtCard: false)
        world.fix = { now in now < firstFix ? nil : LeaveFix(coordinate: self.home, accuracy: 20, at: now) }
        world.walk = { now in LeaveRoute(kind: .walk, travelSeconds: 840, provider: .mapkitWalk, checkedAt: now) }
        world.motion = { _ in [.stationary, .stationary, .stationary] }
        world.regionExit = { _ in false }
        world.surface = { now in
            var s = LeaveSurface()
            s.notificationsAllowed = true
            s.conversationLensUp = true
            s.worn = true
            s.donned = true
            s.lensAvailable = true
            s.lastActivityAge = 60
            s.floorBusy = floor?.contains(now) ?? false
            s.lensBusy = lensBusy?.contains(now) == true ? "steps" : nil
            return s
        }
        return world
    }

    func testHoldAcrossTheLeaveTimeStillEndsOnTheLensOrThePhone() throws {
        // Aster speaks from 09:40:30 to 09:41:30, and the first plan comes at 09:40:35: the heads-up waits for the floor until
        // 09:41:05, past the leave time, and its alert moves to 09:41:10.
        let floor = Shell(world: lateFirstPlan(firstFix: t("09:40", 35), floor: t("09:40", 30)..<t("09:41", 30)),
                          settings: settings(), zone: london)
        floor.run(from: t("09:40"), to: t("09:45"), triggers: [t("09:40", 35)])
        let first = try XCTUnwrap(floor.outputs.first { $0.plan != nil })
        XCTAssertEqual(first.plan?.leaveAt, t("09:41"))
        XCTAssertEqual(first.plan?.stage, .headsUp)
        XCTAssertEqual(first.push, .hold(.headsUp, until: t("09:41", 5), why: .floor))
        XCTAssertEqual(first.notices.add.map(\.fireAt), [t("09:41", 10)])
        // At the leave time the wait still runs and the alert stays; then the silent card goes up over the busy floor, and
        // the alert, which a card he is not engaged with does not claim, fires where the wait moved it.
        let atLeave = try XCTUnwrap(floor.outputs.first { $0.plan?.stage == .now })
        XCTAssertEqual(atLeave.push, .hold(.headsUp, until: t("09:41", 5), why: .floor))
        XCTAssertEqual(atLeave.notices.remove, [])
        XCTAssertEqual(floor.cards, [Card(kind: .headsUp, at: t("09:41", 5), engaged: false, leaveAt: t("09:41"))])
        XCTAssertEqual(floor.delivered.map(\.fireAt), [t("09:41", 10)])
        XCTAssertEqual(floor.cancelled, [])

        // Steps on the lens from 09:40:10 to 09:42, and the first plan at 09:40:15: the heads-up waits up to 60 s for the
        // lens, past the leave time, then it is the phone's: the alert fires at the wait's end + 5 s. Nothing on the lens.
        let busy = Shell(world: lateFirstPlan(firstFix: t("09:40", 15), lensBusy: t("09:40", 10)..<t("09:42")),
                         settings: settings(), zone: london)
        busy.run(from: t("09:40"), to: t("09:45"), triggers: [t("09:40", 15)])
        XCTAssertEqual(busy.outputs.first { $0.plan != nil }?.push, .hold(.headsUp, until: t("09:41", 15), why: .lensBusy))
        XCTAssertEqual(busy.outputs.first { $0.push == .phone(.headsUp) }?.plan?.stage, .now)
        XCTAssertEqual(busy.cards, [])
        XCTAssertEqual(busy.delivered.map(\.fireAt), [t("09:41", 20)])
        XCTAssertEqual(busy.cancelled, [])

        // The control: a wait that ends before the leave time (the first plan at 09:39:30, Aster speaking until 09:40:10)
        // ends the same way, as it always did.
        let early = Shell(world: lateFirstPlan(firstFix: t("09:39", 30), floor: t("09:39", 20)..<t("09:40", 10)),
                          settings: settings(), zone: london)
        early.run(from: t("09:39"), to: t("09:45"), triggers: [t("09:39", 30)])
        XCTAssertEqual(early.cards, [Card(kind: .headsUp, at: t("09:40"), engaged: false, leaveAt: t("09:41"))])
        XCTAssertEqual(early.delivered.map(\.fireAt), [t("09:40", 5)])
        XCTAssertEqual(early.cancelled, [])
    }

    // MARK: - Critique A1: a heads-up that first becomes due after its moment

    func testHeadsUpFirstDueAfterAReplanGoesOnTheLensAndItsAlertIsClaimed() throws {
        // §1.1's lecture. At 08:20 the walk is 10 min (leave 09:45), so the backup alert waits for 09:40:20. From 09:30 a
        // closed street makes it 14 min (leave 09:41). He starts Aster at 09:38 and is engaged: the fresh walk pulls the
        // leave time in, so the heads-up first becomes due then, after its 09:36 moment (the §1.2 kind of change). One
        // silent card goes up. The decision moves its alert to 09:38:20, the 20 s grace from that moment, instead of posting
        // it at once; as LeaveNowController.act applies only the step after the card (L12), the engaged card claims it
        // there (critique A1): it is cancelled, never moved or posted, and nothing reaches the phone.
        var world = morningWalk(engagedAtCard: true)
        world.walk = { now in
            LeaveRoute(kind: .walk, travelSeconds: now < self.t("09:30") ? 600 : 840, provider: .mapkitWalk, checkedAt: now)
        }
        world.surface = { now in
            var s = LeaveSurface()
            s.notificationsAllowed = true
            guard now >= self.t("09:38") else { return s }
            s.conversationLensUp = true
            s.worn = true
            s.donned = true
            s.lensAvailable = true
            s.micOpenKeepAwake = true
            s.lastActivityAge = 2
            return s
        }
        let shell = Shell(world: world, settings: settings(), zone: london)
        shell.tick(t("08:20"))
        let backup = try XCTUnwrap(shell.inputs.notices.first)
        XCTAssertEqual(backup.fireAt, t("09:40", 20))
        XCTAssertEqual(backup.title, "Leave by 09:45")

        let at = shell.tick(t("09:38"))
        let key = try XCTUnwrap(at.plan?.trip.key)
        let decided = try XCTUnwrap(shell.outputs.first { $0.push == .lens(.headsUp) })
        XCTAssertEqual(decided.plan?.leaveAt, t("09:41"))
        XCTAssertEqual(shell.cards, [Card(kind: .headsUp, at: t("09:38"), engaged: true, leaveAt: t("09:41"))])
        // The decision's own alert change: the same request, replaced, 20 s after it first became due, not at once.
        let moved = try XCTUnwrap(decided.notices.add.first)
        XCTAssertEqual(moved.id, backup.id, "the same request, replaced")
        XCTAssertEqual(moved.title, "Leave by 09:41")
        XCTAssertEqual(moved.fireAt, t("09:38", 20), "20 s after it first became due, not at once")
        // What the tick applied, the step after the card: the engaged card claims the alert, so it is only cancelled.
        XCTAssertEqual(shell.scheduled, [backup], "never moved or posted: only the 08:20 backup was ever scheduled")
        XCTAssertEqual(shell.cancelled, [backup.id], "claimed by the engaged card")
        XCTAssertEqual(shell.inputs.notices, [])
        XCTAssertEqual(shell.inputs.ledger.trip(key).notified, [])
        XCTAssertEqual(shell.inputs.ledger.alertCount(at: t("09:38")), 0)
        // Nothing more through the leave time: no second card, nothing on the phone.
        shell.run(from: t("09:38", 30), to: t("09:41", 30))
        XCTAssertEqual(shell.cards.count, 1)
        XCTAssertEqual(shell.delivered, [])
        XCTAssertEqual(shell.inputs.ledger.alertCount(at: t("09:41", 30)), 0)
    }

    // MARK: - The engine's own alert handling

    /// The §1.1 lecture planned at 09:00 from home (a 14 min walk, leave 09:41): the heads-up alert waits for 09:36:20. The
    /// inputs come back at 09:01 with that alert pending and the engine's ledger carried over.
    private func plannedAtNine() throws -> (inputs: LeaveEngine.Inputs, alert: LeaveNotice, lecture: LeaveCalendarEvent) {
        let lecture = LeaveCalendarEvent(id: "cal-ml", title: "ML lecture", start: t("10:00"), end: t("11:00"),
                                         location: "Bush House, Strand, London", placeTitle: "Bush House", geo: bushHouse)
        var inputs = LeaveEngine.Inputs(now: t("09:00"), settings: settings(), zone: london, ledger: LeaveLedger(zone: london),
                                        proactive: ProactiveLedger(zone: london))
        inputs.read = LeaveTrips.trips(calendar: [lecture], timetable: [], now: t("09:00"), zone: london)
        let key = try XCTUnwrap(inputs.read?.trips.first?.key)
        inputs.surface.notificationsAllowed = true
        inputs.fix = LeaveFix(coordinate: home, accuracy: 20, at: t("09:00"))
        inputs.routes[key] = LeaveRoutes(walk: LeaveRoute(kind: .walk, travelSeconds: 840, provider: .mapkitWalk,
                                                          checkedAt: t("09:00")))
        let out = LeaveEngine.step(inputs)
        XCTAssertEqual(out.plan?.leaveAt, t("09:41"))
        let alert = try XCTUnwrap(out.notices.add.first)
        XCTAssertEqual(alert.fireAt, t("09:36", 20))
        inputs.notices = out.notices.pending
        inputs.ledger = out.ledger
        inputs.now = t("09:01")
        return (inputs, alert, lecture)
    }

    func testEngineCancelsAlertsOnlyWhenOffOrTheTripIsGone() throws {
        let (base, alert, lecture) = try plannedAtNine()
        XCTAssertEqual(base.notices, [alert])
        func step(_ change: (inout LeaveEngine.Inputs) -> Void) -> LeaveEngine.Output {
            var i = base
            change(&i)
            return LeaveEngine.step(i)
        }
        // Off is complete and immediate (Time to leave off, or its kill switch): the pending alert goes.
        var userOff = ExperienceSettings()
        userOff.leaveNow = false
        var killed = ExperienceSettings()
        killed.flagLeaveNow = false
        for x in [userOff, killed] {
            let off = step { $0.settings = LeaveSettings(x) }
            XCTAssertEqual(off.push, .none(.off))
            XCTAssertEqual(off.notices.remove, [alert.id])
            XCTAssertEqual(off.notices.pending, [])
        }
        // A read that can be trusted, without the trip (moved, cancelled, deleted): its alert goes.
        let gone = step { $0.read = LeaveTrips.trips(calendar: [], timetable: [], now: self.t("09:01"), zone: self.london) }
        XCTAssertEqual(gone.push, .none(.noTrip))
        XCTAssertEqual(gone.notices.remove, [alert.id])
        // A locked phone's empty read, or no read yet: nothing is cancelled (the cal critique's B5).
        let lockedEmpty = step { $0.read = LeaveTripsRead(trips: [], lockedEmpty: true) }
        let unread = step { $0.read = nil }
        for (name, out) in [("locked, empty", lockedEmpty), ("no read", unread)] {
            XCTAssertEqual(out.push, .none(.noTrip), name)
            XCTAssertEqual(out.notices.remove, [], name)
            XCTAssertEqual(out.notices.pending, [alert], name)
        }
        // The trip still in the read with no plan for now (location off, precise location off, no route): its alert stays.
        let locationOff = step { $0.location = .off }
        let preciseOff = step { $0.location = .preciseOff }
        let noRoute = step {
            $0.routes = [:]
            $0.attempted = [.walk, .tfl, .mapkitTransit]
            $0.round = 1
        }
        for (why, out) in [(LeaveUnavailable.locationOff, locationOff), (.preciseOff, preciseOff), (.noRoute, noRoute)] {
            XCTAssertEqual(out.unavailable, why)
            XCTAssertEqual(out.notices.remove, [], "\(why)")
            XCTAssertEqual(out.notices.pending, [alert], "\(why)")
        }
        // A locked read that plans a trip: an alert it no longer plans stays (the last real read stands in for the calendar);
        // a read that can be trusted cancels it.
        let other = LeaveNotice(id: LeaveNotices.id(trip: "0123456789abcdef", kind: .headsUp), tripKey: "0123456789abcdef",
                                kind: .headsUp, fireAt: t("10:36", 20), title: "Leave by 10:41", body: "in 5 min · 11:00 Seminar",
                                sound: true, leaveAt: t("10:41"), lineAlert: false, tripStart: t("11:00"))
        let locked = step {
            $0.notices = [alert, other]
            $0.read = LeaveTrips.trips(calendar: [], timetable: [], previousCalendar: [lecture], protectedDataAvailable: false,
                                       now: self.t("09:01"), zone: self.london)
        }
        XCTAssertEqual(locked.plan?.leaveAt, t("09:41"))
        XCTAssertEqual(locked.notices.remove, [])
        XCTAssertEqual(Set(locked.notices.pending.map(\.id)), [alert.id, other.id])
        let trusted = step { $0.notices = [alert, other] }
        XCTAssertEqual(trusted.plan?.leaveAt, t("09:41"))
        XCTAssertEqual(trusted.notices.remove, [other.id])
        XCTAssertEqual(trusted.notices.pending, [alert])
    }

    func testNextCheckWakesForTheRestingConfirmAndTheLeaveNowGap() throws {
        let (base, _, _) = try plannedAtNine()
        var i = base
        func at(_ now: Date) {
            i.now = now
            i.fix = LeaveFix(coordinate: home, accuracy: 20, at: now)
            if let key = i.read?.trips.first?.key {
                i.routes[key] = LeaveRoutes(walk: LeaveRoute(kind: .walk, travelSeconds: 840, provider: .mapkitWalk, checkedAt: now))
            }
        }
        // 09:36, glasses on with no conversation: the resting frame takes the heads-up. Not confirmed within 20 s it is the
        // phone's, so the engine wakes at 09:36:20, not at its next minute; a tick in between keeps that wake-up.
        at(t("09:36"))
        i.surface.restingWanted = true
        i.surface.worn = true
        i.surface.donned = true
        let offered = LeaveEngine.step(i)
        XCTAssertEqual(offered.push, .resting(.headsUp))
        XCTAssertEqual(offered.nextCheck, t("09:36", 20))
        i.ledger = offered.ledger
        i.notices = offered.notices.pending
        at(t("09:36", 19))
        let again = LeaveEngine.step(i)
        XCTAssertEqual(again.push, .resting(.headsUp))
        XCTAssertEqual(again.nextCheck, t("09:36", 20))

        // "Leave now" (with "Remind me again at leave time") keeps 90 s from the last card: the heads-up went up at
        // 09:40:40 while he was engaged, so at 09:41:20 the engine wakes when the gap ends (09:42:10), not at its next
        // minute (09:42:20).
        var x = ExperienceSettings()
        x.leaveRemindAtLeaveTime = true
        var remind = base
        remind.settings = LeaveSettings(x)
        remind.notices = []
        i = remind
        at(t("09:40", 40))
        let heads = try XCTUnwrap(LeaveEngine.step(i).plan)
        i.ledger.recordLens(.headsUp, plan: heads, at: t("09:40", 40), engaged: true)
        at(t("09:41", 20))
        let gap = LeaveEngine.step(i)
        XCTAssertEqual(gap.plan?.stage, .now)
        XCTAssertEqual(gap.push, .none(.notDue))
        XCTAssertEqual(gap.nextCheck, t("09:42", 10))
        i.ledger = gap.ledger
        at(t("09:42", 10))
        XCTAssertEqual(LeaveEngine.step(i).push, .phone(.now))
    }

    // MARK: - Fetch rounds

    func testNeedsAreBoundedToFourRounds() throws {
        // A timetable-style trip with no coordinate: the place must be looked up. Nothing is known yet.
        let lecture = LeaveCalendarEvent(id: "cal-ml", title: "ML lecture", start: t("10:00"), end: t("11:00"),
                                         location: "Bush House, Strand, London")
        let read = LeaveTrips.trips(calendar: [lecture], timetable: [], now: t("09:00"), zone: london)
        var inputs = LeaveEngine.Inputs(now: t("09:00"), settings: settings(), zone: london, ledger: LeaveLedger(zone: london),
                                        proactive: ProactiveLedger(zone: london))
        inputs.read = read
        inputs.surface.notificationsAllowed = true
        let key = try XCTUnwrap(read.trips.first?.key)

        // Round by round, each round needs what the last one brought: the fix and the place first, then the routes.
        var out = LeaveEngine.step(inputs)
        XCTAssertEqual(out.trip?.key, key)
        XCTAssertEqual(out.needs.map(\.kind), [.fix, .place])
        if case .place(let q) = out.needs.last { XCTAssertEqual(q.search, "Bush House, Strand, London") }
        XCTAssertNil(out.plan)
        inputs.fix = LeaveFix(coordinate: home, accuracy: 20, at: t("09:00"))
        inputs.places[key] = .found(LeavePlace(coordinate: bushHouse, name: "Bush House", source: .search))
        inputs.attempted = [.fix, .place]
        inputs.round = 1
        out = LeaveEngine.step(inputs)
        XCTAssertEqual(out.needs.map(\.kind), [.walk, .tfl], "the walk, and TfL beside it while the walk is unknown")
        inputs.routes[key] = LeaveRoutes(walk: LeaveRoute(kind: .walk, travelSeconds: 840, provider: .mapkitWalk, checkedAt: t("09:00")))
        inputs.attempted.formUnion([.walk, .tfl])
        inputs.round = 2
        out = LeaveEngine.step(inputs)
        XCTAssertEqual(out.needs, [])
        XCTAssertEqual(out.plan?.leaveAt, t("09:41"))

        // Every fetch fails: with the attempts passed back, the tick ends after one round, and says why.
        var failing = inputs
        failing.fix = nil
        failing.places = [:]
        failing.routes = [:]
        failing.attempted = []
        failing.round = 0
        var rounds = 0
        out = LeaveEngine.step(failing)
        while !out.needs.isEmpty {
            failing.attempted.formUnion(out.needs.map(\.kind))
            failing.round += 1
            rounds += 1
            out = LeaveEngine.step(failing)
        }
        XCTAssertEqual(rounds, 1)
        XCTAssertNil(out.plan)
        XCTAssertEqual(out.unavailable, .placeNotFound)
        XCTAssertEqual(out.push, .none(.unavailable))
        // A shell that never passes its attempts back still stops: at most 4 rounds.
        var forgetful = failing
        forgetful.attempted = []
        forgetful.round = 0
        rounds = 0
        out = LeaveEngine.step(forgetful)
        while !out.needs.isEmpty {
            forgetful.round += 1
            rounds += 1
            XCTAssertLessThanOrEqual(rounds, 10)
            out = LeaveEngine.step(forgetful)
        }
        XCTAssertEqual(rounds, LeaveTiming.maxRounds)
        XCTAssertEqual(LeaveTiming.maxRounds, 4)
        // A fix that is always old does not loop either: asked once per tick, then used as it is.
        var stale = inputs
        stale.now = t("09:20")
        stale.fix = LeaveFix(coordinate: home, accuracy: 20, at: t("09:00"))
        stale.attempted = []
        stale.round = 0
        out = LeaveEngine.step(stale)
        XCTAssertEqual(out.needs.map(\.kind), [.fix])
        stale.attempted = [.fix]
        stale.round = 1
        out = LeaveEngine.step(stale)
        XCTAssertEqual(out.needs.map(\.kind), [.walk], "the walk from the old fix is refreshed in the next round")

        // Location off, or precise location off: no needs, the honest reason, no card.
        var off = inputs
        off.location = .off
        XCTAssertEqual(LeaveEngine.step(off).unavailable, .locationOff)
        XCTAssertEqual(LeaveEngine.step(off).needs, [])
        off.location = .preciseOff
        XCTAssertEqual(LeaveEngine.step(off).unavailable, .preciseOff)
        XCTAssertEqual(LeaveEngine.step(off).push, .none(.unavailable))
    }

    func testAStaleFetchRoundNeverMarksTheHeadsUpDue() throws {
        // The 10:00 lecture planned at 09:30 from a 10 min walk (leave 09:45; the backup alert for 09:40:20). From 09:35 a
        // closed street makes the walk 16 min (leave 09:39). Nothing runs until 09:40:10 (the app asleep): that tick's first
        // rounds still plan from the 09:30 fix and walk (leave 09:45, the heads-up stage) while they fetch, and only the last
        // one plans from the fresh walk, already past the leave time. A plan first seen past the leave time stands alone
        // (§6.8 with critique D1): with "Remind me again" off nothing goes out, on the lens or the phone, and the backup alert
        // for the old leave time goes. Only the final round notes its decision, so the stale rounds' heads-up never became
        // due and is not owed at the leave time (critique A3).
        for lens in [true, false] {
            let name = lens ? "lens up" : "phone only"
            var world = morningWalk(engagedAtCard: true)
            world.fix = { now in LeaveFix(coordinate: self.home, accuracy: 20, at: now) }
            world.walk = { now in
                LeaveRoute(kind: .walk, travelSeconds: now < self.t("09:35") ? 600 : 960, provider: .mapkitWalk, checkedAt: now)
            }
            world.motion = { _ in [.stationary, .stationary, .stationary] }
            world.regionExit = { _ in false }
            world.surface = { _ in
                var s = LeaveSurface()
                s.notificationsAllowed = true
                guard lens else { return s }
                s.conversationLensUp = true
                s.worn = true
                s.donned = true
                s.lensAvailable = true
                s.micOpenKeepAwake = true
                s.lastActivityAge = 2
                return s
            }
            let shell = Shell(world: world, settings: settings(), zone: london)
            shell.tick(t("09:30"))
            let backup = try XCTUnwrap(shell.inputs.notices.first, name)
            XCTAssertEqual(backup.fireAt, t("09:40", 20), name)
            let before = shell.stepped.count

            let out = shell.tick(t("09:40", 10))
            let stale = shell.stepped.dropFirst(before).filter { !$0.needs.isEmpty }
            XCTAssertFalse(stale.isEmpty, name)
            XCTAssertTrue(stale.allSatisfy { $0.plan?.leaveAt == self.t("09:45") && $0.plan?.stage == .headsUp },
                          "\(name): the stale rounds plan the heads-up")
            XCTAssertTrue(stale.allSatisfy { $0.ledger.trip(backup.tripKey).due.isEmpty }, "\(name): and note nothing")
            XCTAssertEqual(out.plan?.leaveAt, t("09:39"), name)
            XCTAssertEqual(out.plan?.stage, .now, name)
            XCTAssertEqual(out.push, .none(.notDue), name)
            XCTAssertEqual(shell.cards, [], name)
            XCTAssertEqual(shell.cancelled, [backup.id], name)
            XCTAssertEqual(shell.inputs.notices, [], name)
            XCTAssertEqual(shell.inputs.ledger.trip(backup.tripKey).due, [:], name)
        }
    }

    // MARK: - TfL off

    func testTfLOffIsAFullMapKitPath() throws {
        let shell = Shell(world: tubeDay(tfl: false, engaged: false), settings: settings(tfl: false), zone: london)
        shell.run(from: t("09:00"), to: t("09:30"), triggers: [t("09:20")])
        // A plan from Apple Maps' transit time: leave 09:28; TfL is never asked.
        let plan = try XCTUnwrap(shell.outputs.first?.plan)
        XCTAssertEqual(plan.route.provider, .mapkitTransit)
        XCTAssertEqual(plan.leaveAt, t("09:28"))
        XCTAssertFalse(shell.needs.contains { $0.kind == .tfl })
        XCTAssertTrue(shell.needs.contains { $0.kind == .mapkitTransit })
        XCTAssertTrue(shell.outputs.allSatisfy { $0.plan?.route.provider != .tfl })
        // A card at the heads-up (he is not engaged) and the alert as well.
        XCTAssertEqual(shell.cards, [Card(kind: .headsUp, at: t("09:23"), engaged: false, leaveAt: t("09:28"))])
        XCTAssertEqual(shell.delivered.map(\.kind), [.headsUp])
        XCTAssertEqual(shell.delivered.first?.fireAt, t("09:23", 20))
        XCTAssertEqual(shell.delivered.first?.body, "in 5 min · 10:00 Seminar · 26 min by transit")
    }

    // MARK: - Voice (L8, design §1.4, §4.2, critique B11)

    /// §1.1 with a closed street from 08:57: the walk becomes `minutes` long (17: leave 09:38).
    private func detour(_ minutes: Double = 17) -> World {
        var world = morningWalk(engagedAtCard: true)
        let usual = world.walk
        world.walk = { now in
            guard now >= self.t("08:57"), now < self.t("09:41") else { return usual(now) }
            return LeaveRoute(kind: .walk, travelSeconds: minutes * 60, provider: .mapkitWalk, checkedAt: now)
        }
        return world
    }

    func testVoiceAskRefreshesStalePlan() throws {
        XCTAssertEqual(LeaveTiming.voicePlanFresh, 3 * 60)
        XCTAssertEqual(LeaveTiming.voiceRefreshBound, 3.5)
        let shell = Shell(world: morningWalk(engagedAtCard: true), settings: settings(), zone: london)
        // A plan every 5 min while leaving is within 2 h: the last one at 08:55 (its fix and walk from 08:40).
        shell.run(from: t("08:20"), to: t("08:55"))
        XCTAssertEqual(shell.evaluatedAt, t("08:55"))
        let latched = try XCTUnwrap(shell.latch.snapshot?.plan)
        // 08:59, "When should I leave?": the plan is 4 min old. The card goes up at once, from the plan the model was given;
        // the refresh runs and its answers land 2 s later, inside the 3.5 s bound.
        let ask = try XCTUnwrap(shell.ask(at: t("08:59"), refreshTakes: 2))
        XCTAssertEqual(ask.shown.askedAt, t("08:59"), "the card does not wait for the refresh")
        XCTAssertEqual(ask.shown.plan, latched, "it shows the latched plan, with its own checked time")
        XCTAssertEqual(ask.refreshedAt, t("08:59", 2))
        XCTAssertLessThanOrEqual(try XCTUnwrap(ask.refreshedAt).timeIntervalSince(t("08:59")), LeaveTiming.voiceRefreshBound)
        XCTAssertEqual(shell.evaluatedAt, t("08:59", 2), "the plan is fresh again")
        XCTAssertEqual(shell.outputs.last?.plan?.route.checkedAt, t("08:59", 2), "the 19 min old walk was fetched again")
        XCTAssertFalse(ask.card.updated, "the same 14 min walk: nothing to move")
        // 09:01: the plan is 2 min old: no refresh.
        let again = try XCTUnwrap(shell.ask(at: t("09:01")))
        XCTAssertNil(again.refreshedAt)
        XCTAssertEqual(shell.evaluatedAt, t("08:59", 2))
        // Asked cards are free: neither budget moved, and the backup alert is still the one for 09:36:20.
        XCTAssertEqual(shell.inputs.ledger.trip(latched.trip.key).lensCards, 0)
        XCTAssertEqual(shell.inputs.proactive.used(at: t("09:01")), 0)
        XCTAssertEqual(shell.inputs.notices.map(\.fireAt), [t("09:36", 20)])
        XCTAssertEqual(shell.cards, [])
    }

    func testAskedCardMatchesTheLineThenUpdatesOnce() throws {
        // A closed street from 08:57 makes the walk 17 min. At 08:59 the model still has the 08:40 line: "by 09:41".
        let shell = Shell(world: detour(), settings: settings(), zone: london)
        shell.run(from: t("08:20"), to: t("08:55"))
        let line = try XCTUnwrap(shell.latch.snapshot?.line(includeTitle: true).text)
        XCTAssertTrue(line.hasPrefix("Leave: by 09:41 for 10:00 ML lecture"), line)
        let changesBefore = shell.lineChanges.count
        // He asks: the card shows what the model was given, at once.
        let ask = try XCTUnwrap(shell.ask(at: t("08:59"), refreshTakes: 2))
        XCTAssertEqual(ask.shown.plan, shell.asks.first?.shown.plan)
        XCTAssertEqual(ask.shown.plan?.leaveAt, t("09:41"))
        XCTAssertEqual(ask.shown.plan?.route.travelMinutes, 14)
        // The refresh lands 2 s later with the detour: leave 09:38, 3 min earlier. The card moves in place, once, and the line
        // moves in the same tick (one context send), so the two agree again.
        XCTAssertTrue(ask.card.updated)
        XCTAssertEqual(ask.card.plan?.leaveAt, t("09:38"))
        XCTAssertEqual(shell.lineChanges.count, changesBefore + 1)
        XCTAssertEqual(shell.lineChanges.last, t("08:59", 2))
        let moved = try XCTUnwrap(shell.latch.snapshot?.line(includeTitle: true).text)
        XCTAssertTrue(moved.hasPrefix("Leave: by 09:38 for 10:00 ML lecture"), moved)
        // The one allowed update: a second answer inside the bound that moves it again changes nothing.
        var card = ask.card
        var later = try XCTUnwrap(card.plan)
        later.leaveAt = t("09:35")
        XCTAssertFalse(card.refreshed(later, at: t("08:59", 3)))
        XCTAssertEqual(card.plan?.leaveAt, t("09:38"))
        // The card he asked for counts in no budget.
        XCTAssertEqual(shell.inputs.ledger.trip(try XCTUnwrap(ask.card.plan).trip.key).lensCards, 0)
        XCTAssertEqual(shell.inputs.proactive.used(at: t("09:00")), 0)

        // The same ask with a refresh slower than 3.5 s: the card keeps what the model was told. The line moves when the
        // answer lands, so the next turn hears 09:38.
        let slow = Shell(world: detour(), settings: settings(), zone: london)
        slow.run(from: t("08:20"), to: t("08:55"))
        let late = try XCTUnwrap(slow.ask(at: t("08:59"), refreshTakes: 5))
        XCTAssertFalse(late.card.updated)
        XCTAssertEqual(late.card.plan?.leaveAt, t("09:41"))
        XCTAssertEqual(slow.lineChanges.last, t("08:59", 5))
        XCTAssertTrue(try XCTUnwrap(slow.latch.snapshot?.line(includeTitle: true).text).hasPrefix("Leave: by 09:38"))

        // A refresh that moves it by a minute (a 15 min walk): the card stays at 09:41, within 2 min of the line.
        let jitter = Shell(world: detour(15), settings: settings(), zone: london)
        jitter.run(from: t("08:20"), to: t("08:55"))
        let small = try XCTUnwrap(jitter.ask(at: t("08:59")))
        XCTAssertFalse(small.card.updated)
        XCTAssertEqual(small.card.plan?.leaveAt, t("09:41"))
        let lineLeave = try XCTUnwrap(jitter.latch.snapshot?.plan?.leaveAt)
        XCTAssertLessThan(abs(lineLeave.timeIntervalSince(t("09:41"))), LeaveTiming.askedUpdateMove)
    }
}
