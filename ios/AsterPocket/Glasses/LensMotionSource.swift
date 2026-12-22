// Lens v2 motion signal (design/lens-v2/LENS_V2_SPEC.md §2): the phone's motion coprocessor says whether
// the wearer is still or moving; LensController's `LensMotionClassifier` applies the hysteresis.
//
// - CoreMotion activity (`CMMotionActivityManager`): low power, runs while the app runs (background audio).
//   Asks for Motion & Fitness access the first time (Info.plist NSMotionUsageDescription).
// - Walking, running, cycling and driving are `moving` (driving: the road must stay visible); stationary
//   with medium or high confidence is `stationary`; anything else is `unknown` (= Moving on the lens).
// - Started while a conversation runs with Lens v2 on and the layout on Auto; stopped otherwise.
// - Logged: the signal only (never location). Nothing here is hardware-verified [HW G8].

import CoreMotion
import Foundation

@MainActor
final class LensMotionSource {
    private let manager = CMMotionActivityManager()
    private(set) var running = false
    private let log: ProbeLog
    /// Called on the main actor with each new signal.
    var onSignal: ((LensMotionSignal) -> Void)?
    private var last: LensMotionSignal?

    init(log: ProbeLog = .shared) {
        self.log = log
    }

    static var available: Bool { CMMotionActivityManager.isActivityAvailable() }

    static var denied: Bool {
        let s = CMMotionActivityManager.authorizationStatus()
        return s == .denied || s == .restricted
    }

    func start() {
        guard !running else { return }
        guard Self.available, !Self.denied else {
            onSignal?(.unknown)
            return
        }
        running = true
        manager.startActivityUpdates(to: .main) { [weak self] activity in
            guard let activity else { return }
            let signal = Self.signal(stationary: activity.stationary, walking: activity.walking, running: activity.running,
                                     cycling: activity.cycling, automotive: activity.automotive,
                                     confidence: activity.confidence)
            MainActor.assumeIsolated {
                guard let self else { return }
                if signal != self.last {
                    self.last = signal
                    self.log.log("lens_motion", data: ["signal": .string(signal.rawValue)])
                }
                self.onSignal?(signal)
            }
        }
        log.log("lens_motion_start", data: [:])
    }

    /// The app came to the front with the Auto layout on: trigger the Motion & Fitness prompt once with a
    /// one-minute history query (never again after a denial). A start in the background cannot prompt.
    func requestAccessIfNeeded() {
        guard Self.available, CMMotionActivityManager.authorizationStatus() == .notDetermined else { return }
        let now = Date()
        manager.queryActivityStarting(from: now.addingTimeInterval(-60), to: now, to: .main) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.log.log("lens_motion_access", data: ["granted": .bool(!Self.denied)])
                if self.running { self.restart() }
            }
        }
    }

    private func restart() {
        manager.stopActivityUpdates()
        running = false
        start()
    }

    func stop() {
        guard running else { return }
        manager.stopActivityUpdates()
        running = false
        last = nil
        onSignal?(.unknown)
        log.log("lens_motion_stop", data: [:])
    }

    nonisolated static func signal(stationary: Bool, walking: Bool, running: Bool, cycling: Bool, automotive: Bool,
                                   confidence: CMMotionActivityConfidence) -> LensMotionSignal {
        // Patch M2 review (restores M1's order): any moving activity switches to Moving at any confidence (a walk
        // starts, or the phone is in a bag, at low confidence); only a low-confidence STATIONARY reading stays
        // `unknown`, which keeps the lens's mode (the lens starts in Still).
        if walking || running || cycling || automotive { return .moving }
        if stationary, confidence != .low { return .stationary }
        return .unknown
    }
}
