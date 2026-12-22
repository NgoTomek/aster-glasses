// ProbeLifecycle: app lifecycle, lock-state, thermal and heartbeat evidence
// for PLAN.md §3b item 7 (locked phone). Owner: G5.
//
// Events:
// - "app_lifecycle" {event, app_state, bg_remaining_s?}: UIApplication
//   notifications (did/will background/foreground/active) and
//   protected-data (un)available, which iOS posts when a passcode-protected
//   device locks/unlocks.
// - "phone_thermal" {state}, "phone_battery" {level, state}.
// - "probe_heartbeat" {n, app_state, bg_remaining_s?, thermal, interval_s}
//   every `heartbeatInterval` seconds while a probe run is active. A Timer
//   does not fire while the app is suspended, so a gap between heartbeats
//   (together with the mono_ns / mono_raw_ns divergence) is the signature of
//   suspension or device sleep. A steady heartbeat only shows that this
//   process kept running; it says nothing about the glasses link.

import Foundation
import UIKit

@MainActor
final class ProbeLifecycle {
    var heartbeatInterval: TimeInterval = 5
    private let log: ProbeLog
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var beats = 0

    init(log: ProbeLog) {
        self.log = log
    }

    /// Starts observing notifications. Idempotent.
    func startObserving() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let names: [(Notification.Name, String)] = [
            (UIApplication.didEnterBackgroundNotification, "did_enter_background"),
            (UIApplication.willEnterForegroundNotification, "will_enter_foreground"),
            (UIApplication.didBecomeActiveNotification, "did_become_active"),
            (UIApplication.willResignActiveNotification, "will_resign_active"),
            (UIApplication.protectedDataWillBecomeUnavailableNotification, "protected_data_unavailable"),
            (UIApplication.protectedDataDidBecomeAvailableNotification, "protected_data_available"),
            (UIApplication.willTerminateNotification, "will_terminate"),
            (UIApplication.didReceiveMemoryWarningNotification, "memory_warning"),
        ]
        for (name, label) in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.logLifecycle(label) }
            })
        }
        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.log.log("phone_thermal", data: ["state": .string(Self.thermalName())])
            }
        })
        UIDevice.current.isBatteryMonitoringEnabled = true
        observers.append(center.addObserver(forName: UIDevice.batteryLevelDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.logBattery() }
        })
        logLifecycle("observing")
        logBattery()
    }

    func stopObserving() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    /// Starts (or restarts) the heartbeat.
    func startHeartbeat() {
        timer?.invalidate()
        beats = 0
        let timer = Timer(timeInterval: heartbeatInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.beat() }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        beat()
    }

    func stopHeartbeat() {
        timer?.invalidate()
        timer = nil
    }

    private func beat() {
        beats += 1
        var data = stateData()
        data["n"] = .int(beats)
        data["interval_s"] = .double(heartbeatInterval)
        data["thermal"] = .string(Self.thermalName())
        log.log("probe_heartbeat", data: data)
    }

    private func logLifecycle(_ event: String) {
        var data = stateData()
        data["event"] = .string(event)
        log.log("app_lifecycle", data: data)
    }

    private func logBattery() {
        let device = UIDevice.current
        let state: String
        switch device.batteryState {
        case .charging: state = "charging"
        case .full: state = "full"
        case .unplugged: state = "unplugged"
        default: state = "unknown"
        }
        log.log("phone_battery", data: ["level": .double(Double(device.batteryLevel)), "state": .string(state)])
    }

    private func stateData() -> [String: JSONValue] {
        let app = UIApplication.shared
        let state: String
        switch app.applicationState {
        case .active: state = "active"
        case .inactive: state = "inactive"
        case .background: state = "background"
        @unknown default: state = "unknown"
        }
        var data: [String: JSONValue] = [
            "app_state": .string(state),
            "protected_data": .bool(app.isProtectedDataAvailable),
        ]
        let remaining = app.backgroundTimeRemaining
        // DBL_MAX while in the foreground; only record finite values.
        if remaining < 1e9 { data["bg_remaining_s"] = .double(remaining) }
        return data
    }

    private static func thermalName() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}
