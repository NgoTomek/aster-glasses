// Wave 2 leave-now L10 (docs/wave2/leave-now-design.md §6.1, §7.2): the sources LeaveNowController reads, behind small
// protocols, so the host tests drive the controller with stubs and never touch CoreLocation, MapKit, EventKit or the
// network. App-only.
//
// - LeaveLocating: LeaveLocation (its own CLLocationManager, one-shot fixes at hundred-metre accuracy; motion history only
//   with Motion & Fitness already allowed).
// - LeaveRouting: LeaveMapKit (walking and transit ETAs, MKLocalSearch, CLGeocoder).
// - LeaveCalendarReading: LeaveCalendarReader (EventKit through UpcomingSource's store, critique B14).
// - LeaveTfLFetching: TfL phone-direct (L13's TfLClient; its answer, LeaveTfLJourneys, is the pure TfLWire's); without
//   one, MapKit transit stands in.
// - LeaveNotifying: the phone alerts (L12's LeaveNotifier, over UNUserNotificationCenter); without one, nothing is
//   scheduled.
// - LeaveClock and LeaveBound: real time in the app, a hand-driven clock in the host tests; every source call is bounded
//   (6 s a request, 8 s a tick, design §6.1).
//
// Values crossing these protocols are plain (LeaveTypes). Nothing here logs. Nothing here is hardware-verified.

import Foundation

// MARK: - Answers

/// A source's answer, or a failure code for the probe log (codes only: never a URL, a place or a coordinate).
enum LeaveFetch<T: Sendable>: Sendable {
    case ok(T)
    case failed(String)

    var value: T? {
        if case .ok(let v) = self { return v }
        return nil
    }

    var failureCode: String? {
        if case .failed(let code) = self { return code }
        return nil
    }
}

/// One ETA as MapKit gives it.
struct LeaveETA: Equatable, Sendable {
    var travelSeconds: Double
    /// Metres, when given.
    var distance: Double?
    /// Transit only: MapKit's expected departure and arrival.
    var departAt: Date?
    var arriveAt: Date?
}

/// One calendar read (design §6.3): the mirror from now − 1 h to now + 12 h, and what the read could see.
struct LeaveCalendarRead: Equatable, Sendable {
    /// Empty without full access.
    var events: [LeaveCalendarEvent]
    var access: CalendarAccess
    /// The phone was unlocked (a locked phone reads EventKit as empty).
    var protectedData: Bool
}

// MARK: - Sources

/// Where he is (design §6.10). Coordinates stay in memory; nothing is logged beyond an accuracy bucket.
@MainActor
protocol LeaveLocating: AnyObject {
    var authorization: LocationAuth { get }
    /// Precise location on (`accuracyAuthorization == .fullAccuracy`).
    var precise: Bool { get }
    /// Called when the authorization or the accuracy changes.
    var onAuthorizationChange: (() -> Void)? { get set }
    /// One fix (nil: not allowed, failed or cancelled). The caller bounds it.
    func requestFix() async -> LeaveFix?
    /// The last minutes' main activity, oldest first; empty without Motion & Fitness access (never asks).
    func recentMotion(now: Date) async -> [LeaveActivity]
    func requestWhenInUse()
    func requestAlways()
    /// Critique G: precise off, one temporary full-accuracy request (Settings offers it before "Open iOS Settings").
    func requestTemporaryPrecise()
}

/// Apple Maps (design §6.4, §6.5). His location goes to Apple, from this phone only.
@MainActor
protocol LeaveRouting: AnyObject {
    func walk(from: LeaveCoordinate, to: LeaveCoordinate) async -> LeaveFetch<LeaveETA>
    /// Transit arriving by `arriveBy` (outside London, TfL off, or TfL had nothing to ride).
    func transit(from: LeaveCoordinate, to: LeaveCoordinate, arriveBy: Date) async -> LeaveFetch<LeaveETA>
    /// MKLocalSearch for points of interest and addresses in a region `spanDegrees` wide around `center`.
    func search(_ text: String, near center: LeaveCoordinate, spanDegrees: Double) async -> LeaveFetch<[LeavePlaceCandidate]>
    func geocode(_ text: String) async -> LeaveFetch<[LeavePlaceCandidate]>
}

/// The phone calendar (design §6.3, critique B14).
@MainActor
protocol LeaveCalendarReading: AnyObject {
    var access: CalendarAccess { get }
    func read(now: Date) -> LeaveCalendarRead
    /// Called when the calendar database changes.
    var onChange: (() -> Void)? { get set }
}

/// TfL, phone-direct and anonymous (L13). The origin it gets is already rounded to about 100 m.
@MainActor
protocol LeaveTfLFetching: AnyObject {
    func journeys(from origin: LeaveCoordinate, to place: LeaveCoordinate, arriveBy: Date) async -> LeaveFetch<LeaveTfLJourneys>
    func statuses(lineIds: [String]) async -> LeaveFetch<[LineStatus]>
}

/// The phone alerts (L12): adds and removals of `leave.` requests only.
@MainActor
protocol LeaveNotifying: AnyObject {
    func apply(_ changes: LeaveNoticeChanges)
    /// Aster came to the front (LeaveNowController.appBecameActive): the permission is read again, and asked once a launch
    /// while Time to leave is on and it was never asked.
    func appBecameActive(leaveNowOn: Bool)
    /// The `leave.` alerts Notification Center holds pending now: at launch, what an earlier run left; at Forget everything,
    /// so that no pending alert this run does not know is left (the final check).
    func pendingLeaveIds() async -> [String]
    /// Forget everything and Time to leave going off (landing fix, 26 Oct): every `leave.` alert already delivered leaves
    /// Notification Center too, as its words hold the event's title. Pending ones are cancelled through `apply`.
    func removeDeliveredLeave()
}

extension LeaveNotifying {
    func appBecameActive(leaveNowOn: Bool) {}
    func pendingLeaveIds() async -> [String] { [] }
    func removeDeliveredLeave() {}
}

// MARK: - Time

/// The controller's clock: real time in the app, a hand-driven one in the host tests.
@MainActor
protocol LeaveClock: AnyObject {
    var now: Date { get }
    /// Suspends for `seconds`; returns early when the task is cancelled.
    func sleep(_ seconds: Double) async
}

@MainActor
final class LeaveSystemClock: LeaveClock {
    init() {}

    var now: Date { Date() }

    func sleep(_ seconds: Double) async {
        guard seconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(min(seconds, 86_400) * 1_000_000_000))
    }
}

/// Every source call with a time limit (design §6.1: 6 s a request, at most 8 s a tick).
@MainActor
enum LeaveBound {
    /// `op`'s answer, or nil once `seconds` of `clock` time pass first: the call is cancelled and its late answer dropped,
    /// so a source that never answers cannot hold a tick. nil at once for a limit of 0 or less.
    static func run<T: Sendable>(_ seconds: Double, clock: LeaveClock, _ op: @escaping @Sendable @MainActor () async -> T?) async -> T? {
        guard seconds > 0 else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let race = LeaveRace(continuation)
            race.work = Task { @MainActor in race.finish(await op()) }
            race.timer = Task { @MainActor in
                await clock.sleep(seconds)
                race.finish(nil)
            }
        }
    }
}

/// One bounded call: whichever of the answer and the time limit comes first resumes the caller, once.
@MainActor
private final class LeaveRace<T: Sendable> {
    private var continuation: CheckedContinuation<T?, Never>?
    var work: Task<Void, Never>?
    var timer: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<T?, Never>) {
        self.continuation = continuation
    }

    func finish(_ value: T?) {
        guard let continuation else { return }
        self.continuation = nil
        work?.cancel()
        timer?.cancel()
        continuation.resume(returning: value)
    }
}
