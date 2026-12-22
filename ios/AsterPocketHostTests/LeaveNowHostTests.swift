// Wave 2 leave-now L10 (docs/wave2/leave-now-design.md §6.1, §6.2, §6.4, §6.11, §7.2, critique A4, B5, B7, B11, B14, G): the
// app shell that produces plans, LeaveNowController, with stub sources behind its protocols (no CoreLocation, MapKit,
// EventKit read or network) and a hand-driven clock, so 6 s timeouts and 3 s waits run in no time.
//
// HOSTED: the controller and its place cache are app-only. Nothing is wired into AppModel yet (L11). Synthetic events and
// public-landmark coordinates only. Nothing here is hardware-verified.

import CoreLocation
import EventKit
import XCTest
@testable import AsterPocket

// MARK: - A clock the test moves by hand

/// Sleeps wake only when the test advances the clock past them (or when their task is cancelled).
@MainActor
final class ManualLeaveClock: LeaveClock {
    final class Waiter: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var fired = false

        func park(_ c: CheckedContinuation<Void, Never>) {
            lock.lock()
            if fired {
                lock.unlock()
                c.resume()
                return
            }
            continuation = c
            lock.unlock()
        }

        func fire() {
            lock.lock()
            let c = continuation
            continuation = nil
            fired = true
            lock.unlock()
            c?.resume()
        }
    }

    private struct Sleeper {
        var until: Date
        var order: Int
        var waiter: Waiter
    }

    private(set) var now: Date
    private var sleepers: [Sleeper] = []
    private var order = 0

    init(_ start: Date) {
        now = start
    }

    func sleep(_ seconds: Double) async {
        guard seconds > 0 else { return }
        let waiter = Waiter()
        order += 1
        sleepers.append(Sleeper(until: now.addingTimeInterval(seconds), order: order, waiter: waiter))
        await withTaskCancellationHandler {
            await withCheckedContinuation { waiter.park($0) }
        } onCancel: {
            waiter.fire()
        }
    }

    /// Moves the clock on, waking each sleeper in deadline order and letting what it starts run. Tasks already started
    /// run first, so their sleeps count from the time they were asked for.
    func advance(by seconds: Double) async {
        await Self.settle()
        let target = now.addingTimeInterval(seconds)
        while let next = sleepers.filter({ $0.until <= target }).min(by: { ($0.until, $0.order) < ($1.until, $1.order) }) {
            sleepers.removeAll { $0.order == next.order }
            if next.until > now { now = next.until }
            next.waiter.fire()
            await Self.settle()
        }
        now = target
        await Self.settle()
    }

    /// Jumps to `date` without waking anyone (simulated ticks driven by refreshNow).
    func set(_ date: Date) {
        now = date
    }

    static func settle() async {
        for _ in 0..<200 { await Task.yield() }
    }
}

/// Suspends until the task is cancelled.
private func hangUntilCancelled() async {
    let waiter = ManualLeaveClock.Waiter()
    await withTaskCancellationHandler {
        await withCheckedContinuation { waiter.park($0) }
    } onCancel: {
        waiter.fire()
    }
}

// MARK: - Stub sources

@MainActor
private final class StubCalendar: LeaveCalendarReading {
    var events: [LeaveCalendarEvent]
    var access: CalendarAccess = .full
    var protectedData = true
    var onChange: (() -> Void)?
    private(set) var reads = 0

    init(_ events: [LeaveCalendarEvent]) {
        self.events = events
    }

    func read(now: Date) -> LeaveCalendarRead {
        reads += 1
        return LeaveCalendarRead(events: access == .full ? events : [], access: access, protectedData: protectedData)
    }
}

@MainActor
private final class StubLocation: LeaveLocating {
    var authorization: LocationAuth = .whenInUse
    var precise = true
    var onAuthorizationChange: (() -> Void)?
    /// What a request returns at the clock's time (nil: the request fails).
    var answer: (Date) -> LeaveFix?
    /// Clock seconds before it answers.
    var delay: Double = 0
    var hangs = false
    var motion: [LeaveActivity] = []
    /// Clock seconds before the motion history answers (each tick's first wait; the controller bounds it at 1 s).
    var motionDelay: Double = 0
    private(set) var fixCalls = 0
    /// Every tick asks for the motion first: a count of ticks that ran.
    private(set) var motionCalls = 0
    private(set) var asks: [String] = []
    private let clock: ManualLeaveClock

    init(clock: ManualLeaveClock, answer: @escaping (Date) -> LeaveFix?) {
        self.clock = clock
        self.answer = answer
    }

    func requestFix() async -> LeaveFix? {
        fixCalls += 1
        if hangs {
            await hangUntilCancelled()
            return nil
        }
        if delay > 0 { await clock.sleep(delay) }
        guard !Task.isCancelled else { return nil }
        return answer(clock.now)
    }

    func recentMotion(now: Date) async -> [LeaveActivity] {
        motionCalls += 1
        if motionDelay > 0 { await clock.sleep(motionDelay) }
        return motion
    }
    func requestWhenInUse() { asks.append("when_in_use") }
    func requestAlways() { asks.append("always") }
    func requestTemporaryPrecise() { asks.append("temporary_precise") }
}

@MainActor
private final class StubRouting: LeaveRouting {
    /// Walking minutes by call (nil: the request fails).
    var walkMinutes: (Int) -> Double? = { _ in 14 }
    /// A MapKit transit answer by call.
    var transitAnswer: (Int) -> LeaveETA? = { _ in nil }
    var candidates: [LeavePlaceCandidate] = []
    /// Search answers by text (any other text gets `candidates`).
    var searchAnswers: [String: [LeavePlaceCandidate]] = [:]
    var geocoded: [LeavePlaceCandidate] = []
    var hangsWalk = false
    /// Clock seconds before a walk, a search or a geocode answers (on the rig's clock).
    var walkDelay: Double = 0
    var searchDelay: Double = 0
    var geocodeDelay: Double = 0
    var clock: ManualLeaveClock?
    private(set) var walkCalls = 0
    private(set) var transitCalls = 0
    private(set) var searchCalls = 0
    private(set) var geocodeCalls = 0
    private(set) var walkCancelled = false
    private(set) var searchedNear: [LeaveCoordinate] = []
    private(set) var searchedTexts: [String] = []

    func walk(from: LeaveCoordinate, to: LeaveCoordinate) async -> LeaveFetch<LeaveETA> {
        walkCalls += 1
        if hangsWalk {
            await hangUntilCancelled()
            walkCancelled = Task.isCancelled
            return .failed("cancelled")
        }
        if walkDelay > 0 { await clock?.sleep(walkDelay) }
        guard let minutes = walkMinutes(walkCalls) else { return .failed("mk_4") }
        return .ok(LeaveETA(travelSeconds: minutes * 60, distance: minutes * 80))
    }

    func transit(from: LeaveCoordinate, to: LeaveCoordinate, arriveBy: Date) async -> LeaveFetch<LeaveETA> {
        transitCalls += 1
        guard let eta = transitAnswer(transitCalls) else { return .failed("mk_5") }
        return .ok(eta)
    }

    func search(_ text: String, near center: LeaveCoordinate, spanDegrees: Double) async -> LeaveFetch<[LeavePlaceCandidate]> {
        searchCalls += 1
        searchedNear.append(center)
        searchedTexts.append(text)
        if searchDelay > 0 { await clock?.sleep(searchDelay) }
        return .ok(searchAnswers[text] ?? candidates)
    }

    func geocode(_ text: String) async -> LeaveFetch<[LeavePlaceCandidate]> {
        geocodeCalls += 1
        if geocodeDelay > 0 { await clock?.sleep(geocodeDelay) }
        return .ok(geocoded)
    }
}

/// TfL phone-direct (L13's TfLClient stands here): records what it was given.
@MainActor
private final class StubTfL: LeaveTfLFetching {
    /// The journeys answer by call.
    var journeysAnswer: (Int) -> LeaveFetch<LeaveTfLJourneys> = { _ in .failed("http_500") }
    var statusAnswer: ([String]) -> LeaveFetch<[LineStatus]> = { _ in .ok([]) }
    /// Every origin TfL was given, in order.
    private(set) var origins: [LeaveCoordinate] = []
    private(set) var statusAsks: [[String]] = []

    func journeys(from origin: LeaveCoordinate, to place: LeaveCoordinate, arriveBy: Date) async -> LeaveFetch<LeaveTfLJourneys> {
        origins.append(origin)
        return journeysAnswer(origins.count)
    }

    func statuses(lineIds: [String]) async -> LeaveFetch<[LineStatus]> {
        statusAsks.append(lineIds)
        return statusAnswer(lineIds)
    }
}

@MainActor
private final class StubNotifier: LeaveNotifying {
    private(set) var applied: [LeaveNoticeChanges] = []
    /// Times every delivered leave alert was taken out of Notification Center (Forget everything, Time to leave off).
    private(set) var deliveredSweeps = 0
    /// The `leave.` alerts the system holds pending (none unless a test sets them), and the reads of them: the launch's, and
    /// Forget everything's. A read waits until the test fires `pendingRead`, when one is set.
    var systemPending: [String] = []
    var pendingRead: ManualLeaveClock.Waiter?
    private(set) var pendingReads = 0
    func apply(_ changes: LeaveNoticeChanges) { applied.append(changes) }
    func removeDeliveredLeave() { deliveredSweeps += 1 }
    func pendingLeaveIds() async -> [String] {
        pendingReads += 1
        if let read = pendingRead { await withCheckedContinuation { read.park($0) } }
        return systemPending
    }
}

/// A flag a test Task sets (a captured local cannot be mutated from it).
@MainActor
private final class Flag {
    var value = false
}

private final class StubScheduleStore: ScheduleStoreReading {
    var scheduleSnapshot: ScheduleSnapshot
    init(_ snapshot: ScheduleSnapshot) { scheduleSnapshot = snapshot }
}

/// The memory master key for a real MemoryVault here (the same shape as HistoryContextHostTests' private one).
private final class LeaveVaultKeys: MemoryKeyStore, @unchecked Sendable {
    private var key: Data?
    func loadOrCreateMasterKey() throws -> Data {
        if let key { return key }
        let new = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        key = new
        return new
    }
    func hasSyncedCopy() -> Bool { false }
    func setSyncedCopy(_ enabled: Bool) throws {}
    func adoptSyncedCopyIfPresent() throws -> Bool { false }
    func destroy() throws { key = nil }
}

/// A real MemoryVault's rows, in memory.
private final class LeaveVaultStore: MemoryBlobStore {
    private var rows: [UUID: MemoryBlobRow] = [:]
    func allRows() throws -> [MemoryBlobRow] { Array(rows.values) }
    func upsert(_ row: MemoryBlobRow) throws { rows[row.id] = row }
    func delete(id: UUID) throws { rows[id] = nil }
    func destroy() throws { rows = [:] }
}

// MARK: - Tests

@MainActor
final class LeaveNowHostTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let home = LeaveCoordinate(51.5290, -0.1255)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    private let coventGarden = LeaveCoordinate(51.5129, -0.1243)
    private var dir: URL!
    private var probe: ProbeLog!
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("leave-host-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        probe = ProbeLog(directory: dir.appendingPathComponent("probe"))
        suite = "leave-host-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    private func t(_ hhmm: String, _ seconds: Double = 0) -> Date {
        monday.at(hhmm, in: london)!.addingTimeInterval(seconds)
    }

    private func event(_ id: String = "evt-ml", _ title: String = "ML lecture", at start: String = "10:00", place: String = "Bush House",
                       geo: LeaveCoordinate?) -> LeaveCalendarEvent {
        LeaveCalendarEvent(id: id, title: title, start: t(start), end: t(start).addingTimeInterval(3600), location: place,
                           placeTitle: geo == nil ? nil : place, geo: geo, calendarId: "cal-1")
    }

    private func settings(_ change: (inout ExperienceSettings) -> Void = { _ in }) -> LeaveSettings {
        var x = ExperienceSettings()
        x.leaveTfL = false
        change(&x)
        return LeaveSettings(x)
    }

    private struct Rig {
        let controller: LeaveNowController
        let clock: ManualLeaveClock
        let calendar: StubCalendar
        let location: StubLocation
        let routing: StubRouting
    }

    /// `from`: where every fix says he is (home by default).
    private func rig(at start: Date, events: [LeaveCalendarEvent]? = nil, settings: LeaveSettings? = nil,
                     placesDir: URL? = nil, tfl: LeaveTfLFetching? = nil, from: LeaveCoordinate? = nil) -> Rig {
        let clock = ManualLeaveClock(start)
        let calendar = StubCalendar(events ?? [event(geo: bushHouse)])
        let at = from ?? home
        let location = StubLocation(clock: clock) { now in LeaveFix(coordinate: at, accuracy: 25, at: now) }
        let routing = StubRouting()
        routing.clock = clock
        let controller = LeaveNowController(calendar: calendar, location: location, routing: routing, tfl: tfl,
                                            places: LeavePlaceCache(directory: placesDir ?? dir.appendingPathComponent("LeaveNow")),
                                            clock: clock, log: probe, defaults: defaults, settings: settings ?? self.settings())
        let zone = london
        controller.zone = { zone }
        controller.uses24h = { true }
        return Rig(controller: controller, clock: clock, calendar: calendar, location: location, routing: routing)
    }

    /// Polls (real time) until `condition` holds; false after `timeout` seconds.
    private func eventually(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            await ManualLeaveClock.settle()
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    private var leaveRecords: [ProbeRecord] { probe.tail(limit: 500).filter { $0.ev.hasPrefix("leave_") } }

    /// The last record of a probe event.
    private func lastRecord(_ ev: String) -> ProbeRecord? {
        probe.tail(limit: 500).last { $0.ev == ev }
    }

    /// A timetable class, Mon 10:00 "Algorithms" in "Bush House (S) 2.01" (stripped to the building for the search).
    private func algorithms() -> ScheduleOccurrence {
        ScheduleOccurrence(start: t("10:00"), end: t("11:00"), title: "Algorithms", location: "Bush House (S) 2.01",
                           source: .timetable, entryId: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!,
                           zoneId: "Europe/London")
    }

    /// A campus in central London, as a search finds it.
    private var strandCampus: LeavePlaceCandidate {
        LeavePlaceCandidate(name: "Strand Campus", address: "Strand, London WC2R 2LS", coordinate: LeaveCoordinate(51.5115, -0.1160))
    }

    private func lineStatus(_ id: String = "piccadilly", severity: Int = 10, _ description: String = "Good Service",
                            at: Date) -> LineStatus {
        LineStatus(lineId: id, lineName: id.capitalized, mode: .tube, severity: severity, description: description, checkedAt: at)
    }

    // MARK: The plan (design §6.1, §8; critique A4, B11)

    func testControllerPublishesAPlanFromStubSources() async throws {
        let r = rig(at: t("09:35"))
        var changes = 0
        r.controller.onContextLineChanged = { changes += 1 }
        await r.controller.refreshNow(trigger: .launch)

        // One calendar event at 10:00 with a geo, a 14 min walk, 5 min early: leave by 09:41, checked when the walk came.
        XCTAssertEqual(r.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:35")
        XCTAssertEqual(r.controller.status.next, "10:00 ML lecture · leave 09:41 · 14 min walk · checked 09:35")
        XCTAssertEqual(r.controller.status.stage, .soon)
        XCTAssertTrue(r.controller.status.active)
        XCTAssertEqual(r.controller.status.location, .whenInUse)
        XCTAssertEqual(r.controller.status.calendar, .full)
        XCTAssertEqual(r.location.fixCalls, 1)
        XCTAssertEqual(r.routing.walkCalls, 1)
        XCTAssertEqual(r.routing.searchCalls, 0, "the structured geo needs no search")
        XCTAssertEqual(r.routing.transitCalls, 1, "MapKit transit is asked beside the walk while the walk is unknown (L4)")

        // The latched "Leave:" line (critique A4), with the title and without it (Memory off or off the record).
        let line = try XCTUnwrap(r.controller.contextLine(includeTitle: true, now: t("09:35")))
        XCTAssertEqual(line.text, "Leave: by 09:41 for 10:00 ML lecture, Bush House; 14 min walk (Apple Maps 09:35). "
                       + "Say clock times for leave questions; no search. Mention only if asked.")
        XCTAssertTrue(line.urgent)
        let bare = try XCTUnwrap(r.controller.contextLine(includeTitle: false, now: t("09:35")))
        XCTAssertFalse(bare.text.contains("ML lecture"))
        XCTAssertFalse(bare.text.contains("Bush House"))
        XCTAssertEqual(changes, 1, "the first line is a change")
        // The same answers a minute later: the latch holds, nothing fires.
        r.clock.set(t("09:36"))
        await r.controller.refreshNow(trigger: .timer)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(r.routing.walkCalls, 1, "the walk is fresh for 10 min")
        XCTAssertEqual(r.routing.transitCalls, 1, "a 14 min walk needs no transit once it is known")
        // No line for a trip that has gone (the app may sleep through the end).
        XCTAssertNil(r.controller.contextLine(includeTitle: true, now: t("10:16")))

        // The card he asks for shows the latched plan (critique B11): the asked kind, never a pushed one.
        let card = try XCTUnwrap(r.controller.askedCard(now: t("09:36")))
        XCTAssertEqual(card.kind, .asked)
        XCTAssertEqual(card.plan?.leaveAt, t("09:41"))
        XCTAssertEqual(card.trip.title, "ML lecture")
        XCTAssertFalse(card.updated)
        // Nor a card for a trip that has gone.
        XCTAssertNil(r.controller.askedCard(now: t("10:16")))

        // The phone answers a travel search for the trip (design §4.3), with no title, place or origin.
        let answer = r.controller.searchAnswer(query: "how long to walk to Bush House", turnMatched: false, cardSent: false)
        XCTAssertEqual(answer.why, "answered")
        let output = try XCTUnwrap(answer.output)
        XCTAssertEqual(output.objectValue?["source"], "phone_maps")
        XCTAssertFalse(String(describing: output).contains("ML lecture"))
        XCTAssertEqual(r.controller.searchAnswer(query: "pret opening hours", turnMatched: true, cardSent: false).why, "not_travel")

        // The probe log holds codes and counts only: never the title, the place or a coordinate.
        let records = leaveRecords
        XCTAssertTrue(records.contains { $0.ev == "leave_plan" })
        XCTAssertTrue(records.contains { $0.ev == "leave_trips" })
        for record in records {
            let text = String(describing: record.data)
            for secret in ["ML lecture", "Bush", "51.5", "-0.1"] {
                XCTAssertFalse(text.contains(secret), "\(record.ev) holds \(secret): \(text)")
            }
        }
    }

    func testLatchedLineChangeFiresOnceAndJitterNever() async throws {
        // MapKit transit (TfL off), refreshed every tick 3 min apart in the active window: the departure jitters by a minute
        // (10:00, 10:01, ...). The latched line moves only on a 10 min old check (tick 4), a move of 2 min or more (tick 6,
        // 3 min earlier) and a new stage (tick 10, on the way).
        let seminar = event("evt-sem", "Seminar", at: "10:30", place: "Covent Garden", geo: coventGarden)
        let r = rig(at: t("09:31"), events: [seminar])
        let departures = ["10:00", "10:01", "10:00", "10:01", "10:00", "10:01", "09:57", "09:58", "09:57", "09:58", "09:57"]
        r.routing.walkMinutes = { _ in 35 }
        r.routing.transitAnswer = { [unowned self] call in
            let depart = self.t(departures[min(call, departures.count) - 1])
            return LeaveETA(travelSeconds: 20 * 60, distance: nil, departAt: depart, arriveAt: depart.addingTimeInterval(20 * 60))
        }
        var fired: [Int] = []
        var tick = 0
        r.controller.onContextLineChanged = { fired.append(tick) }
        for k in 0...10 {
            tick = k
            r.clock.set(t("09:31", Double(k) * 181))
            if k == 10 {
                // About 500 m from where the plan started: on the way (critique B3).
                r.location.answer = { now in LeaveFix(coordinate: LeaveCoordinate(51.5250, -0.1230), accuracy: 25, at: now) }
            }
            await r.controller.refreshNow(trigger: .timer)
        }
        XCTAssertEqual(r.routing.transitCalls, 11, "transit refreshed every tick (3 min in the window)")
        XCTAssertEqual(fired, [0, 4, 6, 10], "the first line, the 10 min age, the 3 min move, the new stage; never the jitter")
        let line = try XCTUnwrap(r.controller.contextLine(includeTitle: true, now: t("09:31", 1810)))
        XCTAssertTrue(line.text.hasPrefix("Leave: on the way to 10:30 Seminar"), line.text)
    }

    // MARK: Critique G

    func testNoNetworkTickWhileConnecting() async throws {
        let r = rig(at: t("09:20"))
        r.controller.start()   // the launch tick comes due in 1 s
        r.controller.voiceChanged(.connecting, wasCold: true)
        await r.clock.advance(by: 5)
        XCTAssertEqual(r.location.fixCalls, 0, "nothing while connecting")
        XCTAssertEqual(r.routing.walkCalls, 0)
        // Connected: still nothing until the first audio or 3 s.
        r.controller.voiceChanged(.listening, wasCold: false)
        await r.clock.advance(by: 2.9)
        XCTAssertEqual(r.location.fixCalls, 0)
        await r.clock.advance(by: 0.1)
        let ran = await eventually { r.routing.walkCalls == 1 }
        XCTAssertTrue(ran, "the tick runs 3 s after the connection")
        XCTAssertEqual(r.location.fixCalls, 1)
        XCTAssertEqual(r.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:20")
        XCTAssertEqual(probe.tail(limit: 500).last { $0.ev == "leave_plan" }?.data["trigger"], "conversation_started")

        // The next conversation (the plan more than 5 min old): the first audio releases at once. (The clock jumps, so the
        // minute timer that came due meanwhile wakes only once the call connects, and waits too.)
        r.controller.voiceChanged(.ended(.userVoice), wasCold: false)
        r.clock.set(t("09:30"))
        let callsBefore = r.location.fixCalls
        r.controller.voiceChanged(.connecting, wasCold: true)
        await r.clock.advance(by: 1)
        r.controller.voiceChanged(.listening, wasCold: false)
        await r.clock.advance(by: 0.5)
        XCTAssertEqual(r.location.fixCalls, callsBefore)
        r.controller.voiceChanged(.speaking, wasCold: false)
        let released = await eventually { r.location.fixCalls == callsBefore + 1 }
        XCTAssertTrue(released, "the first audio releases the start's tick")

        // Design §6.2: the floor frees up with the plan more than 5 min old: a tick.
        r.clock.set(t("09:37"))
        r.controller.voiceChanged(.listening, wasCold: false)
        let freed = await eventually { r.location.fixCalls == callsBefore + 2 }
        XCTAssertTrue(freed, "floor freed")
        XCTAssertEqual(probe.tail(limit: 500).last { $0.ev == "leave_plan" }?.data["trigger"], "floor_freed")
        // With a fresh plan it does not.
        r.controller.voiceChanged(.speaking, wasCold: false)
        r.controller.voiceChanged(.listening, wasCold: false)
        await ManualLeaveClock.settle()
        XCTAssertEqual(r.location.fixCalls, callsBefore + 2)
        r.controller.stop()
    }

    // MARK: Critique B11 through the controller

    func testVoiceAskShowsTheLatchedPlanThenMovesItOnce() async throws {
        let r = rig(at: t("09:20"))
        r.routing.walkMinutes = { call in call == 1 ? 14 : 18 }
        var changes = 0
        r.controller.onContextLineChanged = { changes += 1 }
        await r.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(changes, 1)

        // 11 min later he asks: the card shows what the model was given (leave 09:41) at once.
        r.clock.set(t("09:31"))
        let shown = try XCTUnwrap(r.controller.askedCard(now: t("09:31")))
        XCTAssertEqual(shown.plan?.leaveAt, t("09:41"))
        // The plan is more than 3 min old: the refresh walks 18 min now, so the card moves in place to 09:37, once, and the
        // model's line moves with it.
        let refreshed = await r.controller.refreshNow(trigger: .voiceAsk)
        let moved = try XCTUnwrap(refreshed)
        XCTAssertEqual(moved.plan?.leaveAt, t("09:37"))
        XCTAssertTrue(moved.updated)
        XCTAssertEqual(changes, 2)
        XCTAssertTrue(r.controller.contextLine(includeTitle: true, now: t("09:31"))?.text.contains("by 09:37") == true)
        // A fresh plan is not refreshed again (no tick runs: every tick asks for the motion first), and the card has had its
        // one update.
        let ticks = r.location.motionCalls
        let again = await r.controller.refreshNow(trigger: .voiceAsk)
        XCTAssertNil(again)
        XCTAssertEqual(r.location.motionCalls, ticks, "a plan 3 min old or younger is not refreshed")
        XCTAssertEqual(r.routing.walkCalls, 2)
    }

    /// L9 follow-up (the phone-intent chain's claim query reads the trip ahead from it, at any moment): the latched card is a
    /// read. It is the card `askedCard` would hand out, and reading it between his ask and its refresh leaves the ask alone:
    /// the refresh still moves the card he was shown.
    func testTheLatchedCardIsAReadThatLeavesTheAskAlone() async throws {
        let r = rig(at: t("09:20"))
        r.routing.walkMinutes = { call in call == 1 ? 14 : 18 }
        await r.controller.refreshNow(trigger: .launch)
        r.clock.set(t("09:31"))
        let shown = try XCTUnwrap(r.controller.askedCard(now: t("09:31")))
        // Two seconds later something reads the latched card (the claim query, say): the same trip and plan, at its time.
        r.clock.set(t("09:31", 2))
        let read = try XCTUnwrap(r.controller.latchedCard(now: t("09:31", 2)))
        XCTAssertEqual(read.trip, shown.trip)
        XCTAssertEqual(read.plan, shown.plan)
        XCTAssertEqual(read.askedAt, t("09:31", 2))
        XCTAssertFalse(read.updated)
        // The refresh moves the card he was shown (asked at 09:31), not the read.
        let refreshed = await r.controller.refreshNow(trigger: .voiceAsk)
        let moved = try XCTUnwrap(refreshed)
        XCTAssertEqual(moved.plan?.leaveAt, t("09:37"))
        XCTAssertEqual(moved.askedAt, t("09:31"), "the card he was shown")
        // Nothing for a trip that has gone.
        XCTAssertNil(r.controller.latchedCard(now: t("10:16")))
    }

    func testATickInFlightFetchesNothingMoreOnceACallConnects() async throws {
        // A tick waits for its fix when Talk is pressed (and the launch tick queues behind it): the fix lands, but no route
        // is asked while the call connects; the tick the start owes runs once the gate lifts.
        let r = rig(at: t("09:20"))
        r.controller.start()
        r.location.delay = 4
        let inFlight = Task { @MainActor in _ = await r.controller.refreshNow(trigger: .launch) }
        await r.clock.advance(by: 1)
        XCTAssertEqual(r.location.fixCalls, 1)
        r.controller.voiceChanged(.connecting, wasCold: true)
        await r.clock.advance(by: 3)
        await inFlight.value
        await ManualLeaveClock.settle()
        XCTAssertEqual(r.routing.walkCalls, 0, "no route while the call connects")
        XCTAssertEqual(r.location.motionCalls, 1, "and the launch tick queued behind it does not run either")
        r.controller.voiceChanged(.listening, wasCold: false)
        await r.clock.advance(by: 3)
        let ran = await eventually { r.routing.walkCalls == 1 }
        XCTAssertTrue(ran, "the start's tick runs once the gate lifts")
        r.controller.stop()

        // A rotation (nothing owed, nothing queued) cuts the start's own tick short between rounds the same way: the tick
        // is held, and it runs once the gate lifts.
        let q = rig(at: t("09:20"))
        q.location.delay = 4
        q.controller.start()                                     // its tick comes due in 1 s and asks for the fix
        await q.clock.advance(by: 1)
        XCTAssertEqual(q.location.fixCalls, 1)
        q.controller.voiceChanged(.connecting, wasCold: false)
        await q.clock.advance(by: 4)
        XCTAssertEqual(q.routing.walkCalls, 0, "no route while the call connects")
        q.location.delay = 0
        q.controller.voiceChanged(.listening, wasCold: false)
        await q.clock.advance(by: 3)
        let held = await eventually { q.routing.walkCalls == 1 }
        XCTAssertTrue(held, "the tick cut short runs once the gate lifts")
        q.controller.stop()
    }

    func testNoPlaceRequestStartsWhileACallConnects() async throws {
        let bush = LeavePlaceCandidate(name: "Bush House", address: "Strand, London WC2B", coordinate: bushHouse)

        // 1. The fix is in flight when Talk is pressed (the engine asks for the fix and the place in one round): the fix
        //    lands, but the place search does not start while the call connects; the tick the start owes finds the place.
        let r = rig(at: t("09:20"), events: [event(geo: nil)])
        r.routing.candidates = [bush]
        r.controller.start()
        r.location.delay = 4
        let fixing = Task { @MainActor in _ = await r.controller.refreshNow(trigger: .launch) }
        await r.clock.advance(by: 1)
        XCTAssertEqual(r.location.fixCalls, 1)
        r.controller.voiceChanged(.connecting, wasCold: true)
        await r.clock.advance(by: 3)
        await fixing.value
        await ManualLeaveClock.settle()
        XCTAssertEqual(r.routing.searchCalls, 0, "no place search while the call connects")
        XCTAssertEqual(r.routing.geocodeCalls, 0, "no geocoder while the call connects")
        XCTAssertNil(lastRecord("leave_place"), "no place lookup at all: the round stops after the fix")
        r.location.delay = 0
        r.controller.voiceChanged(.listening, wasCold: false)
        await r.clock.advance(by: 3)
        let found = await eventually { r.controller.status.plan != nil }
        XCTAssertTrue(found, "the place is found once the gate lifts")
        XCTAssertEqual(r.routing.searchCalls, 1)
        r.controller.stop()

        // 2. (Its own place cache, so phase 1's place is not there.) The start's tick is searching when a rotation starts
        //    connecting (nothing owed) and the search finds nothing that matches: the geocoder does not start while the call
        //    connects and nothing is recorded; the tick it cut short runs again once the gate lifts and finds the place.
        let s = rig(at: t("09:20"), events: [event(geo: nil)], placesDir: dir.appendingPathComponent("places-2"))
        s.routing.searchDelay = 3
        s.controller.start()                                     // its tick comes due in 1 s
        await s.clock.advance(by: 1)
        XCTAssertEqual(s.routing.searchCalls, 1, "the search is in flight")
        s.controller.voiceChanged(.connecting, wasCold: false)
        await s.clock.advance(by: 3)
        XCTAssertEqual(s.routing.geocodeCalls, 0, "no geocoder while the call connects")
        XCTAssertEqual(lastRecord("leave_place")?.data["source"], "gated")
        s.routing.searchDelay = 0
        s.routing.candidates = [bush]
        s.controller.voiceChanged(.listening, wasCold: false)
        await s.clock.advance(by: 3)
        let again = await eventually { s.controller.status.plan != nil }
        XCTAssertTrue(again, "the tick cut short looks the place up again once the gate lifts")
        XCTAssertEqual(s.routing.searchCalls, 2)
        s.controller.stop()

        // 3. A timetable room: the start's tick is geocoding when a rotation starts connecting, and the geocoder finds
        //    nothing, so the campus is next; its search does not start while the call connects. Once the gate lifts the
        //    tick runs again, the room is looked up again and the campus is the place.
        let g = rig(at: t("09:20"), events: [], settings: settings { $0.leaveCampus = "Strand Campus" },
                    placesDir: dir.appendingPathComponent("places-3"))
        g.controller.timetable = { [unowned self] _, _ in [self.algorithms()] }
        g.routing.searchAnswers = ["Strand Campus": [strandCampus]]
        g.routing.geocodeDelay = 3
        g.controller.start()                                     // its tick comes due in 1 s
        await g.clock.advance(by: 1)
        XCTAssertEqual(g.routing.geocodeCalls, 1, "the geocoder is in flight")
        g.controller.voiceChanged(.connecting, wasCold: false)
        await g.clock.advance(by: 3)
        XCTAssertEqual(g.routing.searchedTexts, ["Bush House, Strand Campus"], "no campus search while the call connects")
        g.routing.geocodeDelay = 0
        g.controller.voiceChanged(.listening, wasCold: false)
        await g.clock.advance(by: 3)
        let atCampus = await eventually { g.controller.status.plan != nil }
        XCTAssertTrue(atCampus, "the campus is found once the gate lifts")
        XCTAssertEqual(g.routing.searchedTexts, ["Bush House, Strand Campus", "Bush House, Strand Campus", "Strand Campus"])
        XCTAssertEqual(lastRecord("leave_place")?.data["source"], "campus")
        g.controller.stop()
    }

    func testATickCutShortByACallRunsAgainOnceTheGateLifts() async throws {
        // The lecture moves to Covent Garden (no geo) and his last fix is 16 min old, so the tick asks for a fix and the place
        // in one round. A rotation starts connecting while the fix is in flight: the place waits, and nothing is owed (not a
        // cold start), so the tick it cut short is held and runs 3 s after the connection, not at the next check (5 min).
        let r = rig(at: t("09:20"))
        await r.controller.refreshNow(trigger: .launch)
        r.calendar.events = [event(place: "Covent Garden", geo: nil)]
        r.routing.candidates = [LeavePlaceCandidate(name: "Covent Garden", address: "London WC2E", coordinate: coventGarden)]
        r.location.delay = 2
        r.clock.set(t("09:36"))
        r.controller.start()                                     // its tick comes due in 1 s
        await r.clock.advance(by: 1)
        XCTAssertEqual(r.location.fixCalls, 2, "the fix is in flight")
        r.controller.voiceChanged(.connecting, wasCold: false)   // a rotation: no tick is owed
        await r.clock.advance(by: 2)
        XCTAssertEqual(r.routing.searchCalls, 0, "no place search while the call connects")
        XCTAssertNil(r.controller.status.plan)
        r.location.delay = 0
        r.controller.voiceChanged(.listening, wasCold: false)
        await r.clock.advance(by: 2.9)
        XCTAssertEqual(r.routing.searchCalls, 0, "nor in the connection's first 3 s")
        await r.clock.advance(by: 0.1)
        let ran = await eventually { r.controller.status.plan != nil }
        XCTAssertTrue(ran, "the tick cut short runs again 3 s after the connection")
        XCTAssertEqual(r.routing.searchedTexts, ["Covent Garden"])
        XCTAssertEqual(r.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:36")
        XCTAssertEqual(lastRecord("leave_plan")?.data["trigger"], "launch")
        r.controller.stop()
    }

    func testATickCutShortStillNotesTheDecisionItActsOn() async throws {
        // Planned at 09:27 (leave 09:41, a 14 min walk), with notifications allowed and no lens. At 09:38 the fix and the walk
        // are both 11 min old, so the tick asks for the fix, then the walk; the plan from them is already in the heads-up
        // stage, and with no lens the heads-up is the phone's. A rotation starts connecting while the fix is in flight, so the
        // walk is not asked and the tick acts on what it has. The engine notes only a step that needs nothing more, so the
        // controller steps once more with no rounds left: the decision it acts on is the one noted in the kept ledger (when
        // the heads-up became due: the step that acts at 09:38:03, not the round that was about to fetch the fix at 09:38:01).
        let r = rig(at: t("09:27"))
        r.controller.surface = {
            var s = LeaveSurface()
            s.notificationsAllowed = true
            return s
        }
        await r.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(r.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:27")
        let notifier = StubNotifier()
        r.controller.notifier = notifier
        r.location.delay = 2
        r.clock.set(t("09:38"))
        r.controller.start()                                     // its tick comes due in 1 s
        await r.clock.advance(by: 1)
        XCTAssertEqual(r.location.fixCalls, 2, "the fix is in flight")
        r.controller.voiceChanged(.connecting, wasCold: false)   // a rotation: no tick is owed
        await r.clock.advance(by: 2)
        let acted = await eventually { !notifier.applied.isEmpty }
        XCTAssertTrue(acted, "the tick cut short acts on what it has")
        XCTAssertEqual(r.routing.walkCalls, 1, "no walk while the call connects")
        XCTAssertEqual(notifier.applied.first?.add.map(\.kind), [.headsUp])
        XCTAssertEqual(notifier.applied.first?.add.first?.fireAt, t("09:38", 3), "no lens: the heads-up alert at once")
        let ledger = LeaveLedger.load(from: defaults, zone: london)
        let key = try XCTUnwrap(ledger.tripKeys.first, "the decision the tick acted on is noted")
        XCTAssertEqual(ledger.trip(key).due[LeaveCardKind.headsUp.rawValue], t("09:38", 3))
        r.controller.stop()
    }

    func testALiftTimerFromTheLastConnectionDoesNotOpenTheGate() async throws {
        // Talk connects (its 3 s lift comes due at +4 s), then a rotation starts connecting at +2 s: the first connection's
        // lift must not open the gate while the second call connects; the second connection's own lift runs the owed tick.
        let r = rig(at: t("09:20"))
        r.controller.start()
        r.controller.voiceChanged(.connecting, wasCold: true)    // no plan yet: the start's tick is owed
        await r.clock.advance(by: 1)                             // the launch poke comes due and is held
        r.controller.voiceChanged(.listening, wasCold: false)    // connected at +1 s: the gate would lift at +4 s
        await r.clock.advance(by: 1)
        r.controller.voiceChanged(.connecting, wasCold: false)   // +2 s: a rotation starts connecting
        await r.clock.advance(by: 5)                             // +7 s: still connecting
        XCTAssertEqual(r.location.fixCalls, 0, "nothing while the second call connects")
        XCTAssertEqual(r.routing.walkCalls, 0)
        r.controller.voiceChanged(.listening, wasCold: false)    // connected again at +7 s
        await r.clock.advance(by: 2.9)
        XCTAssertEqual(r.location.fixCalls, 0, "nor in its first 3 s")
        await r.clock.advance(by: 0.1)
        let ran = await eventually { r.routing.walkCalls == 1 }
        XCTAssertTrue(ran, "the second connection's own lift runs the tick the start owes")
        XCTAssertEqual(lastRecord("leave_plan")?.data["trigger"], "conversation_started")
        r.controller.stop()
    }

    // MARK: Design §6.11: his location, 30 min at most

    func testAFixOlderThanThirtyMinutesIsNotKept() async throws {
        // His location stays in memory only as the last fix, 30 min or younger. A new trip 31 min after the last fix, with
        // the fix request failing: no route is asked from where he was half an hour ago; the plan waits for a fix.
        let r = rig(at: t("09:00"))
        await r.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(r.routing.walkCalls, 1)
        XCTAssertNotNil(r.controller.status.plan)
        r.location.answer = { _ in nil }
        r.calendar.events = [event("evt-sem", "Seminar", at: "10:30", place: "Covent Garden", geo: coventGarden)]
        r.clock.set(t("09:31"))
        await r.controller.refreshNow(trigger: .timer)
        XCTAssertEqual(r.location.fixCalls, 2)
        XCTAssertEqual(r.routing.walkCalls, 1, "no walk from a 31 min old position")
        XCTAssertNil(r.controller.status.plan)
        XCTAssertEqual(r.controller.status.unavailable, .locationNotReady)
    }

    // MARK: TfL through the controller (L13 plugs the client in)

    func testTfLGetsARoundedOriginAndMapKitStandsInWhenItFails() async throws {
        // A London trip with TfL on and a 35 min walk, so TfL plans the ride. It gets the origin rounded to 3 decimals (about
        // 100 m), never the fix; a failed call (429) has MapKit transit stand in within the same tick; the line statuses that
        // come with the journeys reach the plan, and the status poll replaces them line by line.
        let fix = LeaveCoordinate(51.52937, -0.12483)
        let tfl = StubTfL()
        let r = rig(at: t("09:20"), settings: settings { $0.leaveTfL = true }, tfl: tfl, from: fix)
        r.routing.walkMinutes = { _ in 35 }
        r.routing.transitAnswer = { [unowned self] _ in
            LeaveETA(travelSeconds: 22 * 60, distance: nil, departAt: self.t("09:28"), arriveAt: self.t("09:50"))
        }
        tfl.journeysAnswer = { _ in .failed("http_429") }
        await r.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(tfl.origins, [LeaveCoordinate(51.529, -0.125)], "about 100 m")
        XCTAssertNotEqual(tfl.origins.first, fix, "never the fix itself")
        XCTAssertEqual(r.routing.transitCalls, 1, "MapKit transit stands in, in the same tick")
        XCTAssertEqual(r.controller.lastOutput?.plan?.route.provider, .mapkitTransit)
        XCTAssertEqual(r.controller.status.plan, "leave 09:28 · 22 min by transit · checked 09:20")

        // TfL answers: its journey is the plan, with the line's status from the same answer.
        let journey = TransitJourney(startAt: t("09:30"), arriveAt: t("09:50"), legs: [
            TransitLeg(mode: .walking, durationSeconds: 300),
            TransitLeg(mode: .tube, lineId: "piccadilly", lineName: "Piccadilly", durationSeconds: 720, departAt: t("09:35")),
            TransitLeg(mode: .walking, durationSeconds: 180),
        ])
        tfl.journeysAnswer = { [unowned self] _ in
            .ok(LeaveTfLJourneys(journeys: [journey], statuses: [self.lineStatus(at: self.t("09:24"))], maxAge: nil))
        }
        r.clock.set(t("09:24"))
        await r.controller.refreshNow(trigger: .timer)
        XCTAssertEqual(tfl.origins, [LeaveCoordinate(51.529, -0.125), LeaveCoordinate(51.529, -0.125)])
        let plan = try XCTUnwrap(r.controller.lastOutput?.plan)
        XCTAssertEqual(plan.route.provider, .tfl)
        XCTAssertEqual(plan.leaveAt, t("09:30"))
        XCTAssertEqual(plan.statuses, [lineStatus(at: t("09:24"))])
        XCTAssertEqual(r.routing.transitCalls, 1, "TfL answered: no MapKit transit")

        // 2.5 min later, in the window: the journey is still fresh (3 min) but the status is not (2 min), so only the status
        // is polled, and the newer answer replaces the older one for that line.
        tfl.statusAnswer = { [unowned self] ids in .ok(ids.map { self.lineStatus($0, at: self.t("09:26", 30)) }) }
        r.clock.set(t("09:26", 30))
        await r.controller.refreshNow(trigger: .timer)
        XCTAssertEqual(tfl.statusAsks, [["piccadilly"]])
        XCTAssertEqual(tfl.origins.count, 2, "the journey is fresh")
        XCTAssertEqual(r.controller.lastOutput?.plan?.statuses, [lineStatus(at: t("09:26", 30))])
    }

    // MARK: L13: TfL's back-off and its failures through the controller

    func testTfL429BacksOffSixtySecondsAndUsesMapKitTransit() async throws {
        // Design §6.6: a 429 (or 420) keeps TfL quiet for 60 s while MapKit transit stands in; then TfL is asked again. A
        // failed call never leaves TfL's older journeys in the plan: MapKit transit stands in, with no TfL status row. A 500
        // is not a rate limit: MapKit stands in for that tick only. The statuses that come with the journeys are as old as
        // the journeys. A London trip with TfL on and a 35 min walk, so TfL plans the ride.
        let tfl = StubTfL()
        let r = rig(at: t("09:20"), settings: settings { $0.leaveTfL = true }, tfl: tfl)
        r.routing.walkMinutes = { _ in 35 }
        r.routing.transitAnswer = { [unowned self] _ in
            LeaveETA(travelSeconds: 22 * 60, distance: nil, departAt: self.t("09:28"), arriveAt: self.t("09:50"))
        }
        tfl.journeysAnswer = { _ in .failed("http_429") }
        await r.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(tfl.origins.count, 1)
        XCTAssertEqual(r.routing.transitCalls, 1, "MapKit transit stands in at once")
        XCTAssertEqual(r.controller.lastOutput?.plan?.route.provider, .mapkitTransit)
        // The controller's leave_eta says which source failed and how (design §9): TfL's provider code, codes only.
        let etas = leaveRecords.filter { $0.ev == "leave_eta" }.map(\.data)
        let tflFailed: [String: JSONValue] = ["provider": .string("tfl_journey"), "ok": .bool(false), "error": .string("http_429")]
        XCTAssertTrue(etas.contains { d in tflFailed.allSatisfy { d[$0.key] == $0.value } }, "\(etas)")

        // TfL would answer now, but it is backing off: 30 s and 59 s after the 429 it is not asked; MapKit's route stands.
        let journey = TransitJourney(startAt: t("09:30"), arriveAt: t("09:50"), legs: [
            TransitLeg(mode: .walking, durationSeconds: 300),
            TransitLeg(mode: .tube, lineId: "piccadilly", lineName: "Piccadilly", durationSeconds: 720, departAt: t("09:35")),
            TransitLeg(mode: .walking, durationSeconds: 180),
        ])
        tfl.journeysAnswer = { [unowned self] _ in
            .ok(LeaveTfLJourneys(journeys: [journey], statuses: [self.lineStatus(at: self.t("09:19"))], maxAge: 300))
        }
        for seconds in [30.0, 59] {
            r.clock.set(t("09:20", seconds))
            await r.controller.refreshNow(trigger: .timer)
            XCTAssertEqual(tfl.origins.count, 1, "no TfL call \(Int(seconds)) s after a 429")
            XCTAssertEqual(r.controller.lastOutput?.plan?.route.provider, .mapkitTransit)
        }
        XCTAssertEqual(r.routing.transitCalls, 1, "MapKit's route is fresh for 3 min in the window")

        // 60 s after the 429 TfL is asked again. Its journey is the plan, and the line status that came with it is as old as
        // the journey (09:21), whatever time the client put on it.
        r.clock.set(t("09:21"))
        await r.controller.refreshNow(trigger: .timer)
        XCTAssertEqual(tfl.origins.count, 2)
        var plan = try XCTUnwrap(r.controller.lastOutput?.plan)
        XCTAssertEqual(plan.route.provider, .tfl)
        XCTAssertEqual(plan.leaveAt, t("09:30"))
        XCTAssertEqual(plan.statuses, [lineStatus(at: t("09:21"))])

        // 3.5 min later TfL's journeys are stale and the call fails (500): they are not used any more. MapKit transit stands
        // in, asked again, with no TfL status row.
        tfl.journeysAnswer = { _ in .failed("http_500") }
        r.clock.set(t("09:24", 30))
        await r.controller.refreshNow(trigger: .timer)
        XCTAssertEqual(tfl.origins.count, 3)
        XCTAssertEqual(r.routing.transitCalls, 2)
        plan = try XCTUnwrap(r.controller.lastOutput?.plan)
        XCTAssertEqual(plan.route.provider, .mapkitTransit)
        XCTAssertEqual(plan.statuses, [], "no TfL status row once MapKit stands in")

        // No back-off after a 500: TfL is asked at the next tick.
        r.clock.set(t("09:25"))
        await r.controller.refreshNow(trigger: .timer)
        XCTAssertEqual(tfl.origins.count, 4, "a 500 is not a rate limit")
    }

    func testTfLIsAskedOnlyInLondonWithTfLOn() async throws {
        // Design §6.5 and plan L13: TfL is asked only with TfL on and both his fix and the place inside the Greater London box;
        // otherwise MapKit transit is the one transit source (critique F1) and TfL gets nothing of his.
        let cambridge = LeaveCoordinate(52.2053, 0.1218)
        let millLane = LeaveCoordinate(52.2010, 0.1170)
        let cases: [(name: String, tflOn: Bool, from: LeaveCoordinate, place: LeaveCoordinate)] = [
            ("both ends outside London", true, cambridge, millLane),
            ("the place outside London", true, home, millLane),
            ("his fix outside London", true, cambridge, bushHouse),
            ("TfL off", false, home, bushHouse),
        ]
        for c in cases {
            let tfl = StubTfL()
            let r = rig(at: t("09:20"), events: [event(geo: c.place)], settings: settings { $0.leaveTfL = c.tflOn }, tfl: tfl,
                        from: c.from)
            r.routing.walkMinutes = { _ in 35 }
            r.routing.transitAnswer = { [unowned self] _ in
                LeaveETA(travelSeconds: 22 * 60, distance: nil, departAt: self.t("09:28"), arriveAt: self.t("09:50"))
            }
            await r.controller.refreshNow(trigger: .launch)
            XCTAssertEqual(tfl.origins, [], c.name)
            XCTAssertEqual(r.routing.transitCalls, 1, c.name)
            XCTAssertEqual(r.controller.lastOutput?.plan?.route.provider, .mapkitTransit, c.name)
        }
    }

    func testTurningTfLOffMidTickSendsNothingToTfL() async throws {
        // Off is complete and immediate (design §8): TfL is switched off while a tick waits for the fix. The tick started with
        // TfL on, so its next round still asks for a TfL journey; the shell holds it, nothing goes to TfL, and MapKit transit
        // stands in.
        let tfl = StubTfL()
        let r = rig(at: t("09:20"), settings: settings { $0.leaveTfL = true }, tfl: tfl)
        r.routing.walkMinutes = { _ in 35 }
        r.routing.transitAnswer = { [unowned self] _ in
            LeaveETA(travelSeconds: 22 * 60, distance: nil, departAt: self.t("09:28"), arriveAt: self.t("09:50"))
        }
        r.location.delay = 2
        let tick = Task { @MainActor in _ = await r.controller.refreshNow(trigger: .launch) }
        await ManualLeaveClock.settle()
        XCTAssertEqual(r.location.fixCalls, 1, "the tick waits for the fix")
        r.controller.settings = settings { $0.leaveTfL = false }
        await r.clock.advance(by: 2)
        await tick.value
        XCTAssertEqual(tfl.origins, [], "nothing goes to TfL once it is off")
        XCTAssertEqual(r.routing.transitCalls, 1, "MapKit transit stands in")
        XCTAssertEqual(r.controller.lastOutput?.plan?.route.provider, .mapkitTransit)
    }

    func testTurningTfLOffMidTickAsksNoLineStatus() async throws {
        // The same for the line-status poll (landing nit, 26 Oct; TfLClient sends nothing for it until L15): a tick that
        // began with TfL on and needs only the status (the journey is fresh, its status is not) asks for none once TfL is
        // switched off while the tick waits, here on the motion history. With TfL on, the same tick asks for the route's
        // line (testTfLGetsARoundedOriginAndMapKitStandsInWhenItFails).
        let tfl = StubTfL()
        let r = rig(at: t("09:24"), settings: settings { $0.leaveTfL = true }, tfl: tfl)
        r.routing.walkMinutes = { _ in 35 }
        let journey = TransitJourney(startAt: t("09:30"), arriveAt: t("09:50"), legs: [
            TransitLeg(mode: .walking, durationSeconds: 300),
            TransitLeg(mode: .tube, lineId: "piccadilly", lineName: "Piccadilly", durationSeconds: 720, departAt: t("09:35")),
            TransitLeg(mode: .walking, durationSeconds: 180),
        ])
        tfl.journeysAnswer = { [unowned self] _ in
            .ok(LeaveTfLJourneys(journeys: [journey], statuses: [self.lineStatus(at: self.t("09:24"))], maxAge: nil))
        }
        await r.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(r.controller.lastOutput?.plan?.route.provider, .tfl)
        XCTAssertEqual(tfl.statusAsks, [])
        tfl.statusAnswer = { [unowned self] ids in .ok(ids.map { self.lineStatus($0, at: self.t("09:26", 30)) }) }
        r.clock.set(t("09:26", 30))
        r.location.motionDelay = 0.5
        let tick = Task { @MainActor in _ = await r.controller.refreshNow(trigger: .timer) }
        await ManualLeaveClock.settle()
        XCTAssertEqual(r.location.motionCalls, 2, "the tick waits on the motion")
        r.controller.settings = settings { $0.leaveTfL = false }
        await r.clock.advance(by: 0.5)
        await tick.value
        XCTAssertEqual(tfl.statusAsks, [], "no line status is asked once TfL is off")
        XCTAssertEqual(tfl.origins.count, 1, "nor a journey")
    }

    // MARK: The calendar and the timetable through the controller

    func testALockedPhoneKeepsItsTripAcrossTicks() async throws {
        // A locked phone reads the calendar as empty: the last real read stands in, tick after tick, so the trip and its
        // plan stay; the empty read never replaces it.
        let r = rig(at: t("09:30"))
        await r.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(r.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:30")
        r.calendar.events = []
        r.calendar.protectedData = false
        for minute in ["09:31", "09:32"] {
            r.clock.set(t(minute))
            await r.controller.refreshNow(trigger: .timer)
            XCTAssertEqual(r.controller.status.next, "10:00 ML lecture · leave 09:41 · 14 min walk · checked 09:30", minute)
        }
        XCTAssertEqual(lastRecord("leave_trips")?.data["locked_empty"], .bool(true))
    }

    func testAChangedPlaceForTheSameEventIsLookedUpAgain() async throws {
        // The event moves from Bush House to Covent Garden (the same event, so the same trip): the old place and its walk go;
        // the new place is searched for and walked to.
        let r = rig(at: t("09:35"), events: [event(geo: nil)])
        r.routing.candidates = [
            LeavePlaceCandidate(name: "Bush House", address: "Strand, London WC2B", coordinate: bushHouse),
            LeavePlaceCandidate(name: "Covent Garden", address: "London WC2E", coordinate: coventGarden),
        ]
        await r.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(r.routing.searchedTexts, ["Bush House"])
        XCTAssertEqual(r.routing.walkCalls, 1)
        r.calendar.events = [event(place: "Covent Garden", geo: nil)]
        r.routing.walkMinutes = { _ in 12 }
        r.clock.set(t("09:36"))
        await r.controller.refreshNow(trigger: .timer)
        XCTAssertEqual(r.routing.searchedTexts, ["Bush House", "Covent Garden"])
        XCTAssertEqual(r.routing.walkCalls, 2, "the walk is asked again, to the new place")
        XCTAssertEqual(r.controller.status.plan, "leave 09:43 · 12 min walk · checked 09:36")
    }

    func testATimetableRoomNotFoundFallsBackToTheCampus() async throws {
        // A timetable class in "Bush House (S) 2.01" with the campus set: the building is searched for (with the campus),
        // then geocoded; neither finds it, so the campus itself is the place (design §6.4).
        let r = rig(at: t("09:35"), events: [], settings: settings { $0.leaveCampus = "Strand Campus" })
        r.controller.timetable = { [unowned self] _, _ in [self.algorithms()] }
        r.routing.searchAnswers = ["Strand Campus": [strandCampus]]
        await r.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(r.routing.searchedTexts, ["Bush House, Strand Campus", "Strand Campus"])
        XCTAssertEqual(r.routing.geocodeCalls, 1)
        XCTAssertEqual(r.controller.lastOutput?.plan?.place.source, .campus)
        XCTAssertEqual(r.controller.status.next, "10:00 Algorithms · leave 09:41 · 14 min walk · checked 09:35")
        XCTAssertEqual(lastRecord("leave_place")?.data["source"], "campus")
    }

    // MARK: Critique B7: an honest checked time

    func testStaleFixUsesTheLastRouteWithItsOwnCheckedTime() async throws {
        let r = rig(at: t("09:20"))
        await r.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(r.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:20")

        // 11 min later, in the active window: the walk is due again, but the fix request fails. The walk is not asked again
        // from a stale position; the plan keeps the last route and says when it was checked.
        r.location.answer = { _ in nil }
        r.clock.set(t("09:31"))
        await r.controller.refreshNow(trigger: .timer)
        XCTAssertEqual(r.location.fixCalls, 2)
        XCTAssertEqual(r.routing.walkCalls, 1)
        XCTAssertEqual(r.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:20")
        let line = try XCTUnwrap(r.controller.contextLine(includeTitle: true, now: t("09:31")))
        XCTAssertTrue(line.text.contains("(Apple Maps 09:20)"), line.text)
        // The voice shortcut will not answer from a stale fix (design §4.3): the search runs as today.
        XCTAssertEqual(r.controller.searchAnswer(query: "how long to walk to Bush House", turnMatched: true, cardSent: false).why, "stale")

        // A fresh fix: the walk is asked again from it, with its own new time.
        r.location.answer = { [home] now in LeaveFix(coordinate: home, accuracy: 25, at: now) }
        r.clock.set(t("09:33"))
        await r.controller.refreshNow(trigger: .timer)
        XCTAssertEqual(r.routing.walkCalls, 2)
        XCTAssertEqual(r.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:33")
    }

    // MARK: Design §6.1: 6 s a request, 8 s a tick

    func testRequestsAreBoundedSixSecondsEachEightTotal() async throws {
        XCTAssertEqual(LeaveTiming.requestTimeout, 6)
        XCTAssertEqual(LeaveTiming.roundsBudget, 8)
        XCTAssertEqual(LeaveTiming.maxRounds, 4)

        // A fix that never comes: the request is dropped at 6 s and the tick ends without a plan.
        let hung = rig(at: t("09:20"))
        hung.location.hangs = true
        let firstDone = Flag()
        let first = Task { @MainActor in
            await hung.controller.refreshNow(trigger: .launch)
            firstDone.value = true
        }
        await hung.clock.advance(by: 5.9)
        XCTAssertFalse(firstDone.value)
        await hung.clock.advance(by: 0.1)
        let ended = await eventually { firstDone.value }
        XCTAssertTrue(ended, "dropped at 6 s")
        if !ended { await hung.clock.advance(by: 60) }   // a broken bound fails here instead of hanging the run
        await first.value
        XCTAssertEqual(hung.controller.status.unavailable, .locationNotReady)
        XCTAssertNil(hung.controller.status.plan)

        // The fix takes 4 s, then the walk hangs: the walk gets what is left of the tick's 8 s, not its own 6 s.
        let slow = rig(at: t("09:20"))
        slow.location.delay = 4
        slow.routing.hangsWalk = true
        let secondDone = Flag()
        let second = Task { @MainActor in
            await slow.controller.refreshNow(trigger: .launch)
            secondDone.value = true
        }
        await slow.clock.advance(by: 3.9)
        XCTAssertEqual(slow.routing.walkCalls, 0)
        await slow.clock.advance(by: 0.1)
        let walking = await eventually { slow.routing.walkCalls == 1 }
        XCTAssertTrue(walking, "the walk is asked once the fix lands")
        await slow.clock.advance(by: 3.9)
        XCTAssertFalse(secondDone.value, "7.9 s into the tick")
        await slow.clock.advance(by: 0.1)
        let bounded = await eventually { secondDone.value }
        XCTAssertTrue(bounded, "the tick ends at 8 s")
        XCTAssertEqual(slow.clock.now, t("09:20", 8))
        if !bounded { await slow.clock.advance(by: 60) }
        await second.value
        let cancelled = await eventually { slow.routing.walkCancelled }
        XCTAssertTrue(cancelled, "the late request is cancelled")
        XCTAssertEqual(slow.controller.status.unavailable, .noRoute)
    }

    // MARK: Design §6.11: the place cache

    func testPlaceCacheTTLAndWipe() async throws {
        let folder = dir.appendingPathComponent("LeaveNow")
        let cache = LeavePlaceCache(directory: folder)
        let day0 = t("09:00")
        let bush = LeavePlace(coordinate: bushHouse, name: "Bush House", source: .search)
        cache.save(bush, for: "Bush House", now: day0)
        // Application Support/LeaveNow/places.json in the app; complete until first unlock, never in a backup.
        XCTAssertEqual(LeavePlaceCache.defaultDirectory.lastPathComponent, "LeaveNow")
        XCTAssertEqual(LeavePlaceCache.defaultDirectory.deletingLastPathComponent().lastPathComponent, "Application Support")
        XCTAssertEqual(cache.fileURL, folder.appendingPathComponent("places.json"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.fileURL.path))
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try cache.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(LeavePlaceCache.protection, .completeUntilFirstUserAuthentication)
        // What write() uses: the folder is created class C, the file is written class C and atomically.
        XCTAssertEqual(LeavePlaceCache.folderAttributes[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        XCTAssertEqual(LeavePlaceCache.writeOptions, [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // The simulator does not enforce Data Protection (the class on disk is a hardware check); when it reports the class,
        // it is class C.
        if let p = try FileManager.default.attributesOfItem(atPath: cache.fileURL.path)[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(p, .completeUntilFirstUserAuthentication)
        }

        // 30 days, read back from the file by a new cache (as after a relaunch).
        let reopened = LeavePlaceCache(directory: folder)
        XCTAssertEqual(reopened.place(for: "bush house", now: day0.addingTimeInterval(29 * 86_400)), bush)
        XCTAssertNil(reopened.place(for: "Bush House", now: day0.addingTimeInterval(31 * 86_400)))
        // 200 entries at most.
        for i in 0..<205 {
            reopened.save(LeavePlace(coordinate: coventGarden, name: "Place \(i)", source: .geocode), for: "place \(i)",
                          now: day0.addingTimeInterval(Double(i + 1)))
        }
        XCTAssertEqual(reopened.count, 200)
        XCTAssertEqual(LeavePlaceCache(directory: folder).count, 200)

        // Clear saved places: the file goes, and the controller looks places up again.
        let r = rig(at: t("09:35"), events: [event(geo: nil)], placesDir: folder)
        r.routing.candidates = [LeavePlaceCandidate(name: "Bush House", address: "Strand, London", coordinate: bushHouse)]
        await r.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(r.routing.searchCalls, 1)
        XCTAssertEqual(r.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:35")
        r.controller.clearPlaces()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("places.json").path))
        XCTAssertEqual(LeavePlaceCache(directory: folder).count, 0)
        r.clock.set(t("09:36"))
        await r.controller.refreshNow(trigger: .timer)
        XCTAssertEqual(r.routing.searchCalls, 2, "nothing kept in memory either")
    }

    // MARK: Critique B5 through the controller

    func testPlaceSearchNeedsOverlapAndAFixThenUsesTheCache() async throws {
        let r = rig(at: t("09:35"), events: [event(geo: nil)])
        // No fix yet: nothing to judge a result by, so no search and nothing recorded.
        r.location.answer = { _ in nil }
        await r.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(r.routing.searchCalls, 0)
        XCTAssertEqual(r.controller.status.unavailable, .placeNotFound)

        // With a fix: a result that only shares a word is refused, the real one within 10 km is taken and kept.
        r.location.answer = { [home] now in LeaveFix(coordinate: home, accuracy: 25, at: now) }
        r.routing.candidates = [
            LeavePlaceCandidate(name: "Bush Theatre", address: "7 Uxbridge Road", coordinate: LeaveCoordinate(51.5040, -0.2240)),
            LeavePlaceCandidate(name: "Bush House", address: "Strand, London WC2B", coordinate: bushHouse),
        ]
        r.clock.set(t("09:36"))
        await r.controller.refreshNow(trigger: .timer)
        XCTAssertEqual(r.routing.searchCalls, 1)
        XCTAssertEqual(r.routing.searchedNear, [home], "the region is around the fix")
        XCTAssertEqual(r.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:36")

        // A second controller (a relaunch) finds it in the cache: no search.
        let again = rig(at: t("09:37"), events: [event(geo: nil)])
        await again.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(again.routing.searchCalls, 0)
        XCTAssertEqual(again.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:37")
        XCTAssertEqual(probe.tail(limit: 500).last { $0.ev == "leave_place" }?.data["source"], "cache")

        // Nothing that matches: "Place not found", from the search and the geocoder both.
        let nowhere = rig(at: t("09:35"), events: [event("evt-x", "Drinks", place: "The Albion Rooms", geo: nil)])
        nowhere.routing.candidates = [LeavePlaceCandidate(name: "Bush House", address: nil, coordinate: bushHouse)]
        await nowhere.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(nowhere.routing.searchCalls, 1)
        XCTAssertEqual(nowhere.routing.geocodeCalls, 1)
        XCTAssertEqual(nowhere.controller.status.unavailable, .placeNotFound)
    }

    // MARK: Critique B14: one EKEventStore; the timetable through UpcomingSource

    func testCalendarReaderReusesUpcomingStoreAndKeepsNoNotes() throws {
        let upcoming = UpcomingSource()
        let reader = LeaveCalendarReader(upcoming: upcoming)
        XCTAssertTrue(reader.store === upcoming.eventStore, "no third EKEventStore")

        let e = EKEvent(eventStore: upcoming.eventStore)
        e.title = "ML lecture"
        e.startDate = t("10:00")
        e.endDate = t("11:00")
        e.location = "Bush House; Microsoft Teams Meeting"
        let structured = EKStructuredLocation(title: "Bush House\nStrand, London WC2B 4BG")
        structured.geoLocation = CLLocation(latitude: bushHouse.latitude, longitude: bushHouse.longitude)
        e.structuredLocation = structured
        e.notes = "Join online: https://uni.zoom.us/j/123456789"
        e.url = URL(string: "https://teams.microsoft.com/l/meetup-join/abc")
        e.availability = .free
        let m = LeaveCalendarReader.mirror(e)
        XCTAssertEqual(m.title, "ML lecture")
        XCTAssertEqual(m.start, t("10:00"))
        XCTAssertEqual(m.end, t("11:00"))
        XCTAssertEqual(m.location, e.location)
        XCTAssertEqual(m.placeTitle, "Bush House")
        XCTAssertEqual(m.geo?.latitude ?? 0, bushHouse.latitude, accuracy: 1e-9)
        XCTAssertEqual(m.geo?.longitude ?? 0, bushHouse.longitude, accuracy: 1e-9)
        XCTAssertTrue(m.hasMeetingLink, "computed from the notes in memory")
        XCTAssertEqual(m.urlHost, "teams.microsoft.com")
        XCTAssertEqual(m.availabilityFree, e.availability == .free, "EventKit keeps no availability without a calendar")
        XCTAssertNil(m.myParticipantStatus, "not an invitation")
        XCTAssertFalse(m.isBirthday)
        // The notes themselves are never kept.
        XCTAssertFalse(String(describing: m).contains("123456789"))

        // The timetable's occurrences come from UpcomingSource's store, with no calendar of their own.
        let setId = UUID()
        let set = ScheduleSet(id: setId, label: "Term 1", kind: .classes, timezone: "Europe/London", validFrom: "2026-09-28",
                              validTo: "2026-12-11", validToSource: .printed, anchored: true, importOrigin: ImportOrigin.share,
                              status: .active, createdAt: t("08:00"), updatedAt: t("08:00"))
        let entry = ScheduleEntry(id: UUID(), weekday: 1, start: "11:00", end: "12:00", title: "Algorithms",
                                  location: "Bush House (S) 2.01", timePrinted: true, check: false, agreement: .both)
        let store = StubScheduleStore(ScheduleSnapshot(sets: [set], entries: [setId: [entry]]))
        upcoming.store = store
        upcoming.zone = { [london] in london }
        let occurrences = upcoming.timetableOccurrences(from: t("09:00"), to: t("21:00"))
        XCTAssertEqual(occurrences.map(\.title), ["Algorithms"])
        XCTAssertEqual(occurrences.first?.start, t("11:00"))
        XCTAssertEqual(occurrences.first?.source == .calendar, false)
    }

    // MARK: Design §6.10: permission asks only with the app in front

    func testAppBecameActiveAsksWhenInUseThenAlwaysOnce() async throws {
        let r = rig(at: t("09:00"))
        r.location.authorization = .notDetermined
        r.controller.appBecameActive()
        XCTAssertEqual(r.location.asks, ["when_in_use"])
        r.location.authorization = .whenInUse
        r.controller.appBecameActive()
        r.controller.appBecameActive()
        XCTAssertEqual(r.location.asks, ["when_in_use", "always"], "Always once a launch; iOS decides when to show it")
        // Time to leave off: nothing is asked.
        let off = rig(at: t("09:00"), settings: settings { $0.leaveNow = false })
        off.location.authorization = .notDetermined
        off.controller.appBecameActive()
        XCTAssertEqual(off.location.asks, [])
        // A notifier, when one is set (L12), gets the engine's alert changes; none are wanted here (alerts not allowed).
        let notifier = StubNotifier()
        r.controller.notifier = notifier
        await r.controller.refreshNow(trigger: .foreground)
        XCTAssertTrue(notifier.applied.allSatisfy(\.isEmpty))
        XCTAssertEqual(r.controller.status.pendingAlerts, 0)
    }

    // MARK: L11: Forget everything, the budget, Settings' asks

    /// A plan for an earlier event today (08:30 "Tutorial"), for a ledger entry kept from the morning.
    private func earlierPlan() -> LeavePlan {
        let s = t("08:30")
        let trip = LeaveTrip(key: LeaveTrips.tripKey(sourceId: "evt-tut", start: s), title: "Tutorial", start: s,
                             end: s.addingTimeInterval(3600), placeText: "Bush House", placeTitle: "Bush House", source: .calendar)
        let route = LeaveRoute(kind: .walk, travelSeconds: 14 * 60, provider: .mapkitWalk, checkedAt: t("08:05"))
        return LeavePlan(trip: trip, place: LeavePlace(coordinate: bushHouse, name: "Bush House", source: .geo), route: route,
                         leaveAt: t("08:11"), arriveBy: t("08:25"), etaArrive: t("08:25"), checkedAt: t("08:05"), stage: .headsUp,
                         origin: LeaveFix(coordinate: home, accuracy: 25, at: t("08:05")))
    }

    /// Both ledgers hold something from this morning: the leave ledger an earlier heads-up card, the shared one its count.
    private func seedLedgers() -> String {
        let earlier = earlierPlan()
        var ledger = LeaveLedger(zone: london)
        ledger.recordLens(.headsUp, plan: earlier, at: t("08:06"), engaged: false)
        ledger.save(to: defaults)
        var shared = ProactiveLedger(zone: london)
        shared.record(kind: .leave, at: t("08:06"))
        shared.save(to: defaults)
        XCTAssertEqual(LeaveLedger.load(from: defaults, zone: london).tripKeys, [earlier.trip.key])
        XCTAssertEqual(ProactiveLedger.load(from: defaults, zone: london).used(at: t("09:00")), 1)
        return earlier.trip.key
    }

    func testForgetEverythingClearsPlacesAndThePlan() async throws {
        // Forget everything (vault.onWipe, wired in AppModel+Leave): the saved places, the plan and the ledgers go, an
        // alert still pending (its words hold the title) is cancelled, and the delivered ones leave Notification Center.
        let earlierKey = seedLedgers()
        let folder = dir.appendingPathComponent("LeaveNow")
        let r = rig(at: t("09:35"), events: [event(geo: nil)], placesDir: folder)
        r.routing.candidates = [LeavePlaceCandidate(name: "Bush House", address: "Strand, London", coordinate: bushHouse)]
        r.controller.surface = {
            var s = LeaveSurface()
            s.notificationsAllowed = true
            return s
        }
        let notifier = StubNotifier()
        r.controller.notifier = notifier
        var changes = 0
        r.controller.onContextLineChanged = { changes += 1 }
        await r.controller.refreshNow(trigger: .launch)
        XCTAssertEqual(r.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:35")
        XCTAssertEqual(r.routing.searchCalls, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("places.json").path))
        let pending = try XCTUnwrap(notifier.applied.last?.pending.first, "the heads-up alert is scheduled ahead")
        XCTAssertEqual(r.controller.status.pendingAlerts, 1)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(notifier.deliveredSweeps, 0, "a tick takes no delivered alert out")

        r.controller.forgetEverything()

        // The saved places: the file, and nothing held in memory either (the next tick searches again, below).
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("places.json").path))
        XCTAssertEqual(LeavePlaceCache(directory: folder).count, 0)
        // The plan: no line (the model hears so: one more context send), no card, no phone answer, nothing on the screens.
        XCTAssertEqual(changes, 2)
        XCTAssertNil(r.controller.contextLine(includeTitle: true, now: t("09:35")))
        XCTAssertNil(r.controller.askedCard(now: t("09:35")))
        XCTAssertNil(r.controller.latchedCard(now: t("09:35")))
        XCTAssertNil(r.controller.lastOutput)
        XCTAssertNil(r.controller.evaluatedAt)
        XCTAssertEqual(r.controller.searchAnswer(query: "how long to walk to Bush House", turnMatched: true, cardSent: false).why, "no_plan")
        XCTAssertNil(r.controller.status.plan)
        XCTAssertNil(r.controller.status.next)
        XCTAssertNil(r.controller.status.evaluatedAt)
        // The pending alert is cancelled.
        XCTAssertEqual(notifier.applied.last?.remove, [pending.id])
        XCTAssertEqual(r.controller.status.pendingAlerts, 0)
        // Landing fix (26 Oct): the alerts already delivered go too (their words hold titles as well; the notifier takes out
        // `leave.` ids only, LeaveProactiveHostTests).
        XCTAssertEqual(notifier.deliveredSweeps, 1, "the delivered leave alerts leave Notification Center")
        // Both ledgers.
        XCTAssertNil(defaults.data(forKey: LeaveLedger.defaultsKey))
        XCTAssertNil(defaults.data(forKey: ProactiveLedger.defaultsKey))
        // Logged with a code only.
        XCTAssertEqual(lastRecord("leave_state")?.data["op"], "forget_everything")

        // His calendar is not Aster's memory: the next tick plans again from it, finding the place afresh. The morning's
        // ledger entry is not written back.
        r.clock.set(t("09:36"))
        await r.controller.refreshNow(trigger: .timer)
        XCTAssertEqual(r.routing.searchCalls, 2)
        XCTAssertEqual(r.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:36")
        let after = LeaveLedger.load(from: defaults, zone: london)
        XCTAssertFalse(after.tripKeys.contains(earlierKey), "\(after.tripKeys)")
        XCTAssertEqual(ProactiveLedger.load(from: defaults, zone: london).used(at: t("09:36")), 0)
    }

    func testTimeToLeaveGoingOffTakesItsDeliveredAlertsOut() async throws {
        // Landing fix (26 Oct): off is complete and immediate (design §8). The off tick cancels what is pending (the
        // engine), and every leave alert already delivered leaves Notification Center as Time to leave goes off: once,
        // whichever switch turns it off, never for another change or as it comes back on.
        let r = rig(at: t("09:35"))
        r.controller.surface = {
            var s = LeaveSurface()
            s.notificationsAllowed = true
            return s
        }
        let notifier = StubNotifier()
        r.controller.notifier = notifier
        await r.controller.refreshNow(trigger: .launch)
        let pending = try XCTUnwrap(notifier.applied.last?.pending.first, "the heads-up alert is scheduled ahead")
        XCTAssertEqual(notifier.deliveredSweeps, 0, "a tick takes no delivered alert out")
        r.controller.settings = settings { $0.leaveHeadsUpMinutes = 10 }
        XCTAssertEqual(notifier.deliveredSweeps, 0, "another change takes nothing out")
        r.controller.settings = settings { $0.leaveNow = false }
        XCTAssertEqual(notifier.deliveredSweeps, 1, "Time to leave off: the delivered ones go")
        r.controller.settings = settings {
            $0.leaveNow = false
            $0.leaveEarlyMinutes = 10
        }
        XCTAssertEqual(notifier.deliveredSweeps, 1, "still off: once")
        // The off tick cancels the pending one (the engine's diff), as before.
        r.clock.set(t("09:36"))
        await r.controller.refreshNow(trigger: .settingsChanged)
        XCTAssertEqual(notifier.applied.last?.remove, [pending.id])
        r.controller.settings = settings()
        XCTAssertEqual(notifier.deliveredSweeps, 1, "back on: nothing taken out")
        r.controller.settings = settings { $0.flagLeaveNow = false }
        XCTAssertEqual(notifier.deliveredSweeps, 2, "the developer switch off is off as well")
    }

    func testResetBudgetStartsTheDayAgain() async throws {
        // Developer › Leave-now › Reset today's budget: what went out for each event and the shared count start again.
        let earlierKey = seedLedgers()
        let r = rig(at: t("09:35"))
        r.controller.surface = {
            var s = LeaveSurface()
            s.notificationsAllowed = true
            return s
        }
        r.controller.resetBudget()
        XCTAssertNil(defaults.data(forKey: LeaveLedger.defaultsKey))
        XCTAssertNil(defaults.data(forKey: ProactiveLedger.defaultsKey))
        XCTAssertEqual(lastRecord("leave_state")?.data["op"], "reset_budget")
        // The heads-up becomes due at 09:36: the ledger written then starts from nothing (the morning's entry is gone).
        r.clock.set(t("09:36", 5))
        await r.controller.refreshNow(trigger: .launch)
        let after = LeaveLedger.load(from: defaults, zone: london)
        XCTAssertEqual(after.tripKeys.count, 1, "\(after.tripKeys)")
        XCTAssertFalse(after.tripKeys.contains(earlierKey))
    }

    func testSettingsAsksFollowTheStatusAndNeedTimeToLeaveOn() async throws {
        // Settings › Time to leave's buttons (AppModel.leaveAsk lets them through only with Aster in front): When In Use only
        // while never asked; Always only from While using, once a launch; precise once only while precise is off.
        let r = rig(at: t("09:00"))
        r.location.authorization = .notDetermined
        r.controller.askAlways()
        r.controller.askPreciseOnce()
        XCTAssertEqual(r.location.asks, [], "nothing to upgrade yet")
        r.controller.askWhileUsing()
        XCTAssertEqual(r.location.asks, ["when_in_use"])
        r.location.authorization = .whenInUse
        r.controller.askWhileUsing()
        XCTAssertEqual(r.location.asks, ["when_in_use"], "already allowed")
        XCTAssertFalse(r.controller.alwaysAsked)
        r.controller.askAlways()
        XCTAssertTrue(r.controller.alwaysAsked)
        r.controller.askAlways()
        r.controller.appBecameActive()
        XCTAssertEqual(r.location.asks, ["when_in_use", "always"], "Always once a launch, from Settings or the front")
        r.controller.askPreciseOnce()
        XCTAssertEqual(r.location.asks, ["when_in_use", "always"], "precise is on")
        r.location.precise = false
        r.controller.askPreciseOnce()
        XCTAssertEqual(r.location.asks, ["when_in_use", "always", "temporary_precise"], "critique G")
        XCTAssertEqual(leaveRecords.filter { $0.ev == "leave_state" && $0.data["source"] == "settings" }.map { $0.data["ask"] },
                       ["when_in_use", "always", "precise_once"])
        // Time to leave off: nothing is asked.
        let off = rig(at: t("09:00"), settings: settings { $0.leaveNow = false })
        off.location.authorization = .notDetermined
        off.controller.askWhileUsing()
        off.location.authorization = .whenInUse
        off.location.precise = false
        off.controller.askAlways()
        off.controller.askPreciseOnce()
        XCTAssertEqual(off.location.asks, [])
    }

    // MARK: L11 review: a wipe while a tick is fetching

    /// Forget everything (vault.onWipe) can land while a tick waits on a request. The tick then writes back nothing it read
    /// before the wipe: no place saved, no plan or line latched, no ledger written back, and nothing more is asked for the
    /// trip the wipe took (here a timetable class, which goes with the vault). The wipe lands while the motion history is
    /// read (the tick's first wait, after its trips were read), while the fix is asked, while the place is searched for, and
    /// while it is geocoded. The next tick plans from what is left: no trip. And a trip that survives the wipe (his calendar)
    /// gets a fix of its own at the check after: none the tick held, or got back after the wipe, is kept.
    func testForgetEverythingMidTickWritesNothingTheTickReadBefore() async throws {
        let bush = LeavePlaceCandidate(name: "Bush House", address: "Strand, London WC2R", coordinate: bushHouse)
        for phase in ["motion", "fix", "search", "geocode"] {
            let earlierKey = seedLedgers()
            let folder = dir.appendingPathComponent("LeaveNow-\(phase)")
            let r = rig(at: t("09:35"), events: [], placesDir: folder)
            r.controller.timetable = { [unowned self] _, _ in [self.algorithms()] }
            switch phase {
            case "motion":
                r.routing.candidates = [bush]
                r.location.motionDelay = 0.5                     // within the controller's 1 s bound on the motion read
            case "fix":
                r.routing.candidates = [bush]
                r.location.delay = 2
            case "search":
                r.routing.candidates = [bush]
                r.routing.searchDelay = 2
            default:
                r.routing.geocoded = [bush]                      // the search finds nothing that matches
                r.routing.geocodeDelay = 2
            }
            var changes = 0
            r.controller.onContextLineChanged = { changes += 1 }
            let ticking = Task { @MainActor in _ = await r.controller.refreshNow(trigger: .launch) }
            await r.clock.advance(by: phase == "motion" ? 0.25 : 1)
            let fixes = phase == "motion" ? 0 : 1
            let searched = phase == "fix" || phase == "motion" ? 0 : 1
            let geocoded = phase == "geocode" ? 1 : 0
            XCTAssertEqual(r.location.motionCalls, 1, phase)
            XCTAssertEqual(r.location.fixCalls, fixes, phase)
            XCTAssertEqual(r.routing.searchCalls, searched, "\(phase) in flight")
            XCTAssertEqual(r.routing.geocodeCalls, geocoded, "\(phase) in flight")
            // Forget everything: the vault's wipe takes the timetable with it.
            r.controller.timetable = { _, _ in [] }
            r.controller.forgetEverything()
            await r.clock.advance(by: 3)
            await ticking.value
            r.location.motionDelay = 0                           // only the tick the wipe cut into waits on the motion
            // Nothing more is asked for the class the wipe took, and nothing the tick read comes back.
            XCTAssertEqual(r.location.fixCalls, fixes, "\(phase): no fix after the wipe")
            XCTAssertEqual(r.routing.searchCalls, searched, "\(phase): no search after the wipe")
            XCTAssertEqual(r.routing.geocodeCalls, geocoded, "\(phase): no geocode after the wipe")
            XCTAssertEqual(r.routing.walkCalls, 0, "\(phase): no route after the wipe")
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("places.json").path),
                           "\(phase): the place is not saved again")
            XCTAssertNil(r.controller.contextLine(includeTitle: true, now: r.clock.now), phase)
            XCTAssertNil(r.controller.lastOutput, phase)
            XCTAssertNil(r.controller.evaluatedAt, phase)
            XCTAssertEqual(changes, 0, "\(phase): the model never hears the old line again")
            XCTAssertNil(defaults.data(forKey: LeaveLedger.defaultsKey), "\(phase): the old ledger is not written back")
            XCTAssertEqual(lastRecord("leave_state")?.data["op"], "tick_dropped", phase)
            // The next tick plans from what is left: the class went with the vault.
            r.clock.set(t("09:36"))
            await r.controller.refreshNow(trigger: .timer)
            XCTAssertNil(r.controller.status.plan, phase)
            XCTAssertNil(r.controller.contextLine(includeTitle: true, now: r.clock.now), phase)
            XCTAssertFalse(LeaveLedger.load(from: defaults, zone: london).tripKeys.contains(earlierKey), phase)
            XCTAssertEqual(changes, 0, phase)
            // A trip that survives the wipe (his calendar is not Aster's memory): the check after asks for a fix of its own.
            // The fix the tick got back after the wipe (fix phase) or held before it (search, geocode) is not kept, though at
            // a minute or two old it would still count as fresh.
            r.location.delay = 0
            r.calendar.events = [event(geo: bushHouse)]
            let fixesBefore = r.location.fixCalls
            r.clock.set(t("09:36", 30))
            await r.controller.refreshNow(trigger: .calendarChanged)
            XCTAssertEqual(r.location.fixCalls, fixesBefore + 1, "\(phase): a fix of its own, none kept from before the wipe")
            XCTAssertEqual(r.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:36", phase)
        }
    }

    /// Reset today's budget can land mid-tick too: the ledger the tick read before the reset is not written back. A tick a
    /// wipe or a reset cut into keeps nothing it read, so what it was asking is asked again; it runs again (debounced 1 s),
    /// the plan comes back and the next check is still scheduled. The reset lands while the place is searched for, and
    /// while the walk is asked (a structured location: no search).
    func testResetBudgetMidTickWritesNoOldLedgerBack() async throws {
        for phase in ["search", "walk"] {
            let earlierKey = seedLedgers()
            let r = rig(at: t("09:35"), events: [event(geo: phase == "search" ? nil : bushHouse)],
                        placesDir: dir.appendingPathComponent("LeaveNow-reset-\(phase)"))
            r.routing.candidates = [LeavePlaceCandidate(name: "Bush House", address: "Strand, London WC2R", coordinate: bushHouse)]
            if phase == "search" { r.routing.searchDelay = 2 } else { r.routing.walkDelay = 2 }
            let asked = { phase == "search" ? r.routing.searchCalls : r.routing.walkCalls }
            r.controller.start()                                     // its tick comes due in 1 s
            await r.clock.advance(by: 1)
            XCTAssertEqual(asked(), 1, "the \(phase) is in flight")
            let droppedBefore = leaveRecords.filter { $0.ev == "leave_state" && $0.data["op"] == "tick_dropped" }.count
            r.controller.resetBudget()
            r.routing.searchDelay = 0
            r.routing.walkDelay = 0
            await r.clock.advance(by: 3)
            let planned = await eventually { r.controller.status.plan != nil }
            XCTAssertTrue(planned, "\(phase): a plan after the reset")
            XCTAssertEqual(r.location.motionCalls, 2, "\(phase): two ticks, the one the reset cut into and its run again")
            XCTAssertEqual(asked(), 2, "\(phase): nothing the first tick read was kept, so it is asked again")
            XCTAssertEqual(r.controller.status.plan, "leave 09:41 · 14 min walk · checked 09:35", phase)
            XCTAssertFalse(LeaveLedger.load(from: defaults, zone: london).tripKeys.contains(earlierKey),
                           "\(phase): the morning's entry is not written back")
            let dropped = leaveRecords.filter { $0.ev == "leave_state" && $0.data["op"] == "tick_dropped" }
            XCTAssertEqual(dropped.count - droppedBefore, 1, phase)
            XCTAssertEqual(dropped.last?.data["trigger"], "launch", phase)
            r.controller.stop()
        }
    }

    // MARK: Landing fix: the vault's timetable after Forget everything and Memory off

    /// The app's chain (AppModel+M5, AppModel+Leave): the vault's timetable, `vault.scheduleReader`, UpcomingSource, then
    /// the controller's `timetable`. After Forget everything, run as Settings › Memory runs it (the Undo window, then the
    /// wipe, whose `onWipe` calls the controller's `forgetEverything`), and after Memory is switched off (`lockDown`), the
    /// next tick in the same run plans nothing from the timetable and alerts nothing for it; its pending alert is
    /// cancelled. Before the fix the reader kept the deleted timetable until a relaunch, so the class was planned again,
    /// named on the Leave: line and alerted with its title.
    func testATimetableForgottenOrLockedAwayIsNeitherPlannedNorAlerted() async throws {
        for path in ["forget everything", "memory off"] {
            let suite = "leave-vault-\(UUID().uuidString)"
            let vaultDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { vaultDefaults.removePersistentDomain(forName: suite) }
            let vault = MemoryVault()
            vault.configure(MemoryVault.Dependencies(keys: LeaveVaultKeys(), store: LeaveVaultStore(), backup: nil,
                                                     workspaceBinding: "ws", defaults: vaultDefaults,
                                                     importStore: LeaveVaultStore()))
            await vault.unlock()
            XCTAssertTrue(vault.importReady, path)
            let photo = MemoryDocument(id: UUID(), importOrigin: ImportOrigin.share, kind: .image, title: "Photo", kindGuess: nil,
                                       summary: nil, createdAt: t("08:00"), updatedAt: t("08:00"), mime: "image/jpeg",
                                       pageCount: nil, sha256: "leave-sha-\(path.count)", thumbId: nil, textPartIds: [],
                                       scheduleSetId: nil, factIds: [], status: .reading, statusLine: nil, attempts: 0,
                                       lastAttemptAt: nil, originalStored: true, url: nil)
            let document = try vault.commitDocument(photo)
            var term = ScheduleSet(id: UUID(), label: "Term 1", kind: .classes, timezone: "Europe/London", validFrom: "2026-09-28",
                                   validTo: "2026-12-11", validToSource: .printed, anchored: true,
                                   importOrigin: ImportOrigin.share, status: .active, createdAt: t("08:00"), updatedAt: t("08:00"))
            term.documentIds = [document.id]
            let algorithms = ScheduleEntry(id: UUID(), weekday: 1, start: "10:00", end: "11:00", title: "Algorithms",
                                           location: "Bush House (S) 2.01", timePrinted: true, check: false, agreement: .both)
            _ = try vault.saveSchedule(term, entries: [algorithms])

            let upcoming = UpcomingSource()
            upcoming.store = vault.scheduleReader
            upcoming.zone = { [london] in london }
            let r = rig(at: t("09:30"), events: [])
            r.controller.timetable = { from, to in upcoming.timetableOccurrences(from: from, to: to) }
            r.routing.candidates = [LeavePlaceCandidate(name: "Bush House", address: "Strand, London WC2R 2LS", coordinate: bushHouse)]
            r.controller.surface = {
                var s = LeaveSurface()
                s.notificationsAllowed = true
                return s
            }
            let notifier = StubNotifier()
            r.controller.notifier = notifier
            let controller = r.controller
            vault.onWipe.append { [weak controller] in controller?.forgetEverything() }
            await r.controller.refreshNow(trigger: .launch)
            XCTAssertEqual(r.controller.lastOutput?.trip?.title, "Algorithms", "\(path): the class is planned")
            let alert = try XCTUnwrap(notifier.applied.flatMap(\.add).first { $0.body.contains("Algorithms") },
                                      "\(path): its heads-up alert is scheduled ahead")

            if path == "forget everything" {
                XCTAssertTrue(vault.beginForgetEverything(), path)
                try await vault.forgetEverything()
            } else {
                vault.lockDown()
            }
            XCTAssertEqual(vault.scheduleReader.scheduleSnapshot, ScheduleSnapshot(), "\(path): the reader holds no timetable")
            let addsBefore = notifier.applied.flatMap(\.add).count

            // The next tick, in the same run.
            r.clock.set(t("09:31"))
            await r.controller.refreshNow(trigger: .timer)
            XCTAssertNil(r.controller.lastOutput?.trip, "\(path): no trip from the timetable")
            XCTAssertNil(r.controller.contextLine(includeTitle: true, now: t("09:31")), "\(path): no Leave: line names it")
            XCTAssertFalse(r.controller.status.next?.contains("Algorithms") ?? false, "\(path): \(r.controller.status.next ?? "")")
            XCTAssertEqual(Array(notifier.applied.flatMap(\.add).dropFirst(addsBefore)).map(\.id), [], "\(path): no alert for it")
            XCTAssertTrue(notifier.applied.flatMap(\.remove).contains(alert.id), "\(path): its pending alert is cancelled")
        }
    }

    // MARK: Landing fix (the final check): Memory off and Forget everything tell the timetable's readers at once

    /// A real vault holding one Monday 10:00 class, "Algorithms" in "Bush House (S) 2.01", and UpcomingSource reading it
    /// through `vault.scheduleReader` on London time (AppModel+M5's chain). `suite` holds the vault's defaults.
    private func algorithmsVault() async throws -> (vault: MemoryVault, upcoming: UpcomingSource, suite: String) {
        let suite = "leave-vault-\(UUID().uuidString)"
        let vaultDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let vault = MemoryVault()
        vault.configure(MemoryVault.Dependencies(keys: LeaveVaultKeys(), store: LeaveVaultStore(), backup: nil,
                                                 workspaceBinding: "ws", defaults: vaultDefaults, importStore: LeaveVaultStore()))
        await vault.unlock()
        XCTAssertTrue(vault.importReady)
        let photo = MemoryDocument(id: UUID(), importOrigin: ImportOrigin.share, kind: .image, title: "Photo", kindGuess: nil,
                                   summary: nil, createdAt: t("08:00"), updatedAt: t("08:00"), mime: "image/jpeg",
                                   pageCount: nil, sha256: "leave-sha-algorithms", thumbId: nil, textPartIds: [],
                                   scheduleSetId: nil, factIds: [], status: .reading, statusLine: nil, attempts: 0,
                                   lastAttemptAt: nil, originalStored: true, url: nil)
        let document = try vault.commitDocument(photo)
        var term = ScheduleSet(id: UUID(), label: "Term 1", kind: .classes, timezone: "Europe/London", validFrom: "2026-09-28",
                               validTo: "2026-12-11", validToSource: .printed, anchored: true,
                               importOrigin: ImportOrigin.share, status: .active, createdAt: t("08:00"), updatedAt: t("08:00"))
        term.documentIds = [document.id]
        let algorithms = ScheduleEntry(id: UUID(), weekday: 1, start: "10:00", end: "11:00", title: "Algorithms",
                                       location: "Bush House (S) 2.01", timePrinted: true, check: false, agreement: .both)
        _ = try vault.saveSchedule(term, entries: [algorithms])
        let upcoming = UpcomingSource(log: probe)
        upcoming.store = vault.scheduleReader
        upcoming.zone = { [london] in london }
        return (vault, upcoming, suite)
    }

    /// Memory off alone wakes a check. With AppModel+Leave's two vault hooks wired and the controller running, switching
    /// Memory off (`lockDown`, as AppModel.memorySettingsChanged runs it) cancels the class's pending alert within the 1 s
    /// poke debounce, and the Leave: line goes: `lockDown` tells the import owners (`onImportChanged`). Before, nothing told
    /// Time to leave (its settings hold no Memory switch, and `lockDown` ran neither hook), so the alert stayed pending until
    /// the next check (here a minute away; up to 15 min, and only while Aster is awake) and still came with the class's name.
    func testMemoryOffCancelsATimetableClassAlertWithinTheDebounce() async throws {
        let (vault, upcoming, suite) = try await algorithmsVault()
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let r = rig(at: t("09:30"), events: [])
        r.controller.timetable = { from, to in upcoming.timetableOccurrences(from: from, to: to) }
        r.routing.candidates = [LeavePlaceCandidate(name: "Bush House", address: "Strand, London WC2R 2LS", coordinate: bushHouse)]
        r.controller.surface = {
            var s = LeaveSurface()
            s.notificationsAllowed = true
            return s
        }
        let notifier = StubNotifier()
        r.controller.notifier = notifier
        var changes = 0
        r.controller.onContextLineChanged = { changes += 1 }
        // AppModel+Leave's two vault hooks.
        let controller = r.controller
        vault.onWipe.append { [weak controller] in controller?.forgetEverything() }
        vault.onImportChanged.append { [weak controller] in controller?.poke(.scheduleChanged) }
        r.controller.start()
        defer { r.controller.stop() }
        await r.clock.advance(by: 1)
        let planned = await eventually { r.controller.lastOutput?.trip?.title == "Algorithms" }
        XCTAssertTrue(planned, "the launch tick plans the class")
        let alert = try XCTUnwrap(notifier.applied.flatMap(\.add).first { $0.body.contains("Algorithms") },
                                  "its heads-up alert is scheduled ahead")
        XCTAssertEqual(r.controller.status.pendingAlerts, 1)
        XCTAssertNotNil(r.controller.contextLine(includeTitle: true, now: r.clock.now))
        let changesBefore = changes

        vault.lockDown()                                     // Memory off
        await r.clock.advance(by: 1)                         // the poke's debounce; the next check is a minute away
        let cancelled = await eventually { notifier.applied.flatMap(\.remove).contains(alert.id) }
        XCTAssertTrue(cancelled, "the class's pending alert is cancelled within the debounce")
        XCTAssertNil(r.controller.lastOutput?.trip, "no trip from the timetable")
        XCTAssertEqual(r.controller.status.pendingAlerts, 0)
        XCTAssertNil(r.controller.contextLine(includeTitle: true, now: r.clock.now), "no Leave: line names it")
        XCTAssertEqual(changes, changesBefore + 1, "the model hears that the line went")
        XCTAssertEqual(lastRecord("leave_trips")?.data["trigger"], "schedule_changed")
    }

    /// Main-side: the lens's upcoming list (UpcomingSource's published list, which AppModel+M5 puts on the lens with
    /// `setV2Events`) drops the deleted class at once after Forget everything and after Memory off, through AppModel+M5's
    /// import hook (`importStoreChanged`: `upcoming.refresh()`), which `lockDown` now runs once the reader is empty. Before,
    /// neither the wipe nor `lockDown` told UpcomingSource, so the list kept the class until its next publish (a boundary, a
    /// calendar change or the 5-min safety timer), though its reader was already empty.
    func testTheLensListDropsTheClassAtOnceAfterForgetEverythingOrMemoryOff() async throws {
        for path in ["forget everything", "memory off"] {
            let (vault, upcoming, suite) = try await algorithmsVault()
            defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            var lens: [[String]] = []
            upcoming.onEvents = { events in lens.append(events.map(\.title)) }   // AppModel+M5: lensController.setV2Events
            vault.onImportChanged.append { upcoming.refresh() }                  // AppModel+M5: importStoreChanged()
            let at = t("09:30")
            upcoming.now = { at }
            upcoming.start()
            defer { upcoming.stop() }
            XCTAssertEqual(upcoming.published?.map(\.title), ["Algorithms"], "\(path): the lens lists the class")
            XCTAssertEqual(lens.last, ["Algorithms"], path)

            if path == "forget everything" {
                XCTAssertTrue(vault.beginForgetEverything(), path)
                try await vault.forgetEverything()
            } else {
                vault.lockDown()
            }
            XCTAssertEqual(upcoming.published?.map(\.title), [], "\(path): the list drops the class at once")
            XCTAssertEqual(lens.last, [], "\(path): the lens is sent the list without it")
        }
    }

    /// Landing nit (the final check): Forget everything also cancels the pending leave alerts this run does not know. Here an
    /// earlier run's two alerts for the 10:00 lecture: its first trusted read has the trip but no plan (the walk fails), so
    /// `LeaveNotices.stale` keeps them for the plan to come back, and the launch list is settled; neither `pendingNotices`
    /// nor the launch list holds them then. The system's pending list is read, and only what nothing wants by the time the
    /// read lands is cancelled: a check that plans the lecture again meanwhile keeps its heads-up (the same id).
    func testForgetEverythingCancelsPendingAlertsThisRunDoesNotKnow() async throws {
        let r = rig(at: t("09:30"))
        let key = LeaveTrips.tripKey(sourceId: "calendar:evt-ml", start: t("10:00"))
        let headsUp = LeaveNotices.id(trip: key, kind: .headsUp)
        let change = LeaveNotices.id(trip: key, kind: .change)
        r.routing.walkMinutes = { _ in nil }
        r.controller.surface = {
            var s = LeaveSurface()
            s.notificationsAllowed = true
            return s
        }
        let notifier = StubNotifier()
        notifier.systemPending = [change, headsUp]               // an earlier run's, for the same lecture
        r.controller.notifier = notifier
        r.controller.start()
        defer { r.controller.stop() }
        await r.clock.advance(by: 1)
        let ran = await eventually { r.controller.evaluatedAt != nil }
        XCTAssertTrue(ran, "the launch tick ran")
        XCTAssertEqual(r.controller.lastOutput?.trip?.key, key, "the lecture is read")
        XCTAssertNil(r.controller.lastOutput?.plan, "with no plan for now")
        XCTAssertEqual(notifier.applied.flatMap(\.remove), [], "a trusted read keeps the alerts of a trip with no plan for now")
        XCTAssertEqual(r.controller.status.pendingAlerts, 0, "this run knows neither")

        // Forget everything, with the system's pending list read only when the test says.
        let read = ManualLeaveClock.Waiter()
        notifier.pendingRead = read
        r.controller.forgetEverything()
        let asked = await eventually { notifier.pendingReads == 2 }  // the launch's read, then Forget everything's
        XCTAssertTrue(asked, "the system's pending alerts are read")
        // Meanwhile a check plans the lecture again (the walk answers now): its heads-up is wanted again, under the same id.
        r.routing.walkMinutes = { _ in 14 }
        r.clock.set(t("09:30", 30))
        await r.controller.refreshNow(trigger: .calendarChanged)
        XCTAssertEqual(r.controller.lastOutput?.plan?.leaveAt, t("09:41"))
        XCTAssertEqual(notifier.applied.last?.add.map(\.id), [headsUp])
        let applied = notifier.applied.count
        read.fire()
        let swept = await eventually { notifier.applied.count == applied + 1 }
        XCTAssertTrue(swept, "the read lands")
        XCTAssertEqual(notifier.applied.last?.remove, [change], "the earlier run's other alert goes; the heads-up wanted again stays")
        XCTAssertEqual(notifier.applied.last?.add, [])
        XCTAssertEqual(r.controller.status.pendingAlerts, 1)
    }
}
