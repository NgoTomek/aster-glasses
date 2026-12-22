// Lens v2 calendar (design/lens-v2/LENS_V2_SPEC.md §8.1 "Today", the strip's next event).
// Reads today's remaining events from EventKit on the phone.
//
// - Titles, times and locations stay on the phone: they go to the lens only (never to aster-api, never
//   to the model, never logged; the log carries counts).
// - Asks for calendar access the first time the lens needs it (Settings › Lens › "Calendar on the lens",
//   on by default for the personal build); a denial turns nothing else off and is not asked again.
// - Refreshes at start, on `EKEventStoreChanged`, every 5 minutes while running, and at the next event
//   start / end so the strip's "next event" moves on time (spec §7: ambient, event-driven, nothing ticks).
// Nothing here is hardware-verified.

import EventKit
import Foundation
import UIKit

@MainActor
final class LensCalendarSource {
    private let store = EKEventStore()
    private let log: ProbeLog
    private(set) var running = false
    /// The lens wants events (between `start()` and `stop()`), even while access is still undecided.
    private var wanted = false
    private var refreshTask: Task<Void, Never>?
    private var boundaryTask: Task<Void, Never>?
    private var observer: NSObjectProtocol?
    /// Called on the main actor with today's remaining events, soonest first (empty when off or denied).
    var onEvents: (([LV2Event]) -> Void)?

    static let refreshSeconds: Double = 300
    static let maxEvents = 6

    init(log: ProbeLog = .shared) {
        self.log = log
    }

    static var authorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
    static var undetermined: Bool { EKEventStore.authorizationStatus(for: .event) == .notDetermined }

    /// Starts reading (asking for access first when it was never asked).
    func start() {
        wanted = true
        guard !running else { return }
        running = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            // The system prompt needs the app in front: from the background (a glasses start) it waits for
            // `requestAccessIfNeeded()` at the next app activation.
            if Self.undetermined, UIApplication.shared.applicationState == .active { await self.requestAccess() }
            guard self.running else { return }
            guard Self.authorized else {
                self.onEvents?([])
                self.running = false
                return
            }
            self.observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: self.store,
                                                                   queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reload(reason: "store_changed") }
            }
            self.reload(reason: "start")
            self.refreshTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(Self.refreshSeconds * 1_000_000_000))
                    guard !Task.isCancelled, let self, self.running else { return }
                    self.reload(reason: "timer")
                }
            }
        }
    }

    /// The app came to the front with "Calendar on the lens" on: ask once (never again after a denial).
    func requestAccessIfNeeded() {
        guard Self.undetermined else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.requestAccess()
            if self.wanted, !self.running, Self.authorized { self.start() }
        }
    }

    /// Track cal (s1023 C1): "pull up my calendar" with access never asked: ask now if the app is in front (never from
    /// the background), start the lens feed after a grant, and say whether access is now full.
    func requestAccessForAsk() async -> Bool {
        guard Self.undetermined, UIApplication.shared.applicationState == .active else { return Self.authorized }
        await requestAccess()
        if wanted, !running, Self.authorized { start() }
        return Self.authorized
    }

    private func requestAccess() async {
        let granted = (try? await store.requestFullAccessToEvents()) ?? false
        log.log("lens_calendar_access", data: ["granted": .bool(granted)])
    }

    func stop() {
        wanted = false
        guard running else { return }
        running = false
        refreshTask?.cancel()
        refreshTask = nil
        boundaryTask?.cancel()
        boundaryTask = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        onEvents?([])
    }

    private func reload(reason: String) {
        guard running, Self.authorized else { return }
        let now = Date()
        let cal = Calendar.current
        let end = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now)) ?? now.addingTimeInterval(86_400)
        let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-3600), end: end, calendars: nil)
        let events = store.events(matching: predicate)
            // Track cal (Critique m16): cancelled events and declined invitations are not on the wearer's day.
            .filter { !$0.isAllDay && ($0.endDate ?? $0.startDate) > now && UpcomingSource.keeps($0) }
            .sorted { $0.startDate < $1.startDate }
            .prefix(Self.maxEvents)
            .map { e in
                LV2Event(title: (e.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Event" : (e.title ?? "Event"),
                         start: e.startDate, end: e.endDate, location: e.location, allDay: e.isAllDay)
            }
        log.log("lens_calendar", data: ["count": .int(events.count), "reason": .string(reason)])
        onEvents?(Array(events))
        scheduleBoundary(Array(events), now: now)
    }

    /// One wake-up at the next event start or end, so "Next" moves on without a ticking repaint.
    private func scheduleBoundary(_ events: [LV2Event], now: Date) {
        boundaryTask?.cancel()
        let boundaries = events.flatMap { [$0.start, $0.end ?? $0.start] }.filter { $0 > now }
        guard let next = boundaries.min() else { return }
        let delay = min(next.timeIntervalSince(now) + 1, Self.refreshSeconds)
        boundaryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1, delay) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.reload(reason: "boundary")
        }
    }
}
