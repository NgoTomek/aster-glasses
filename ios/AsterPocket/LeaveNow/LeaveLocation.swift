// Wave 2 leave-now L10 (docs/wave2/leave-now-design.md §6.10, critique G): where he is, for travel times.
//
// App-only. Its own CLLocationManager at hundred-metre accuracy, one-shot `requestLocation()` only: no significant-change
// monitoring, no CLMonitor and no background location until L16 (behind flagLeaveBackground, off). The existing
// LocationProvider (City only, reduced accuracy) is unchanged and shares the app's authorization. Asks happen only when the
// controller says so (the app in front, Time to leave on). Motion history comes from the motion coprocessor only when
// Motion & Fitness is already allowed (LensMotionSource asks for it); this file never asks.
//
// The fix stays in memory (the controller's); nothing here logs a coordinate. Nothing here is hardware-verified.

import CoreLocation
import CoreMotion
import Foundation

@MainActor
final class LeaveLocation: NSObject, LeaveLocating {
    /// The temporary full-accuracy purpose key (Info.plist NSLocationTemporaryUsageDescriptionDictionary, added in L11).
    static let precisePurposeKey = "LeaveNow"

    private(set) var authorization: LocationAuth
    private(set) var precise: Bool
    var onAuthorizationChange: (() -> Void)?

    private let manager: CLLocationManager
    private let motion = CMMotionActivityManager()
    /// Callers waiting for the one request in flight, by id (a cancelled caller is answered nil at once).
    private var waiters: [Int: CheckedContinuation<LeaveFix?, Never>] = [:]
    private var nextWaiter = 0
    /// When the request in flight was made: CoreLocation always answers one, but one older than this is asked again.
    private var requestedAt: Date?
    private static let requestStale: TimeInterval = 20

    override init() {
        let manager = CLLocationManager()
        self.manager = manager
        authorization = Self.auth(manager.authorizationStatus)
        precise = manager.accuracyAuthorization == .fullAccuracy
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    func requestFix() async -> LeaveFix? {
        guard authorization.allowed else { return nil }
        nextWaiter += 1
        let id = nextWaiter
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<LeaveFix?, Never>) in
                waiters[id] = c
                let now = Date()
                if requestedAt.map({ now.timeIntervalSince($0) > Self.requestStale }) ?? true {
                    requestedAt = now
                    manager.requestLocation()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.answer(id, with: nil) }
        }
    }

    func recentMotion(now: Date) async -> [LeaveActivity] {
        guard CMMotionActivityManager.isActivityAvailable(), CMMotionActivityManager.authorizationStatus() == .authorized else {
            return []
        }
        let minutes = LeaveTiming.motionMinutesWindow
        let from = now.addingTimeInterval(-Double(minutes + 1) * 60)
        let samples: [LeaveMotionSample] = await withCheckedContinuation { (c: CheckedContinuation<[LeaveMotionSample], Never>) in
            motion.queryActivityStarting(from: from, to: now, to: .main) { activities, _ in
                c.resume(returning: (activities ?? []).map {
                    LeaveMotionSample(start: $0.startDate,
                                      activity: LeaveShell.activity(stationary: $0.stationary, walking: $0.walking, running: $0.running,
                                                                    cycling: $0.cycling, automotive: $0.automotive))
                })
            }
        }
        return LeaveShell.motionMinutes(samples.map { (start: $0.start, activity: $0.activity) }, now: now, minutes: minutes)
    }

    func requestWhenInUse() {
        manager.requestWhenInUseAuthorization()
    }

    func requestAlways() {
        manager.requestAlwaysAuthorization()
    }

    func requestTemporaryPrecise() {
        guard authorization.allowed, !precise else { return }
        manager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: Self.precisePurposeKey) { _ in }
    }

    // MARK: Delegate answers (main actor)

    private func answer(_ id: Int, with fix: LeaveFix?) {
        waiters.removeValue(forKey: id)?.resume(returning: fix)
    }

    fileprivate func delivered(_ fix: LeaveFix?) {
        requestedAt = nil
        let all = waiters
        waiters = [:]
        for c in all.values { c.resume(returning: fix) }
    }

    fileprivate func authorizationChanged(_ status: CLAuthorizationStatus, precise: Bool) {
        let auth = Self.auth(status)
        guard auth != authorization || precise != self.precise else { return }
        authorization = auth
        self.precise = precise
        if !auth.allowed { delivered(nil) }
        onAuthorizationChange?()
    }

    nonisolated static func auth(_ status: CLAuthorizationStatus) -> LocationAuth {
        switch status {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .authorizedAlways: return .always
        case .authorizedWhenInUse: return .whenInUse
        @unknown default: return .denied
        }
    }
}

/// One motion coprocessor reading, as plain values (CMMotionActivity is not Sendable).
private struct LeaveMotionSample: Sendable {
    var start: Date
    var activity: LeaveActivity
}

extension LeaveLocation: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let fix = locations.last.flatMap {
            LeaveShell.fix(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude, accuracy: $0.horizontalAccuracy,
                           at: $0.timestamp)
        }
        Task { @MainActor in self.delivered(fix) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.delivered(nil) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let precise = manager.accuracyAuthorization == .fullAccuracy
        Task { @MainActor in self.authorizationChanged(status, precise: precise) }
    }
}
