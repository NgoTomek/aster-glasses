// AppModel: the lens foreground gate's phone side (s1023 L2, HANDOFF open bug 2; docs/s1023/lens-design.md §3 and its
// Critique CR-1, CR-6, CR-11). Owner: lens.
//
// `LensGateWiring` keeps the phone's lock notice (`PhoneLockClock`) from UIApplication's data-protection notices and
// reports when the gate may have opened:
// - didBecomeActive: at once ("app_active"). It never clears the lock notice: every lock made with Aster in front posts
//   a stray activation 0.9-1.5 s after the notice, before the background (CR-1).
// - protectedDataWillBecomeUnavailable (the lock): ONE re-ask `LensForegroundGate.lockSettle` (4 s) later that reads the
//   gate again ("phone_locked"), not in the lock transition itself (CR-6); an unlock in between cancels it.
// - protectedDataDidBecomeAvailable (the unlock): clears the notice. It comes in pairs; everything here is idempotent.
// `lensGateOpened` asks GlassesSession's held create, LensController's held display start and the idle frame again; each
// releases at most once per hold (CR-11). Replaces the 3 Oct `didBecomeActive` observer of the idle frame.
// Nothing here is hardware-verified [HW].

import Foundation
import UIKit

@MainActor
final class LensGateWiring {
    private enum Edge: Sendable { case active, lockNotice, unlocked }

    private(set) var lockClock = PhoneLockClock()
    /// The gate may have opened: the release and, for the lock, the settle it waited.
    var onOpened: (@MainActor (GateRelease, Double?) -> Void)?
    let lockSettle: Double

    private let center: NotificationCenter
    private let appState: @MainActor () -> String
    private let protectedDataAvailable: @MainActor () -> Bool
    private let now: @MainActor () -> Double
    private var observers: [NSObjectProtocol] = []
    private var lockRelease: Task<Void, Never>?

    init(center: NotificationCenter = .default,
         appState: @escaping @MainActor () -> String = { AppModelAppState.current() },
         protectedDataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable },
         now: @escaping @MainActor () -> Double = { Double(ProbeClock.monoNs()) / 1_000_000_000 },
         lockSettle: Double = LensForegroundGate.lockSettle) {
        self.center = center
        self.appState = appState
        self.protectedDataAvailable = protectedDataAvailable
        self.now = now
        self.lockSettle = lockSettle
    }

    /// Starts observing the three notices. Idempotent.
    func start() {
        guard observers.isEmpty else { return }
        observe(UIApplication.didBecomeActiveNotification, .active)
        observe(UIApplication.protectedDataWillBecomeUnavailableNotification, .lockNotice)
        observe(UIApplication.protectedDataDidBecomeAvailableNotification, .unlocked)
    }

    func stop() {
        observers.forEach(center.removeObserver)
        observers.removeAll()
        lockRelease?.cancel()
        lockRelease = nil
    }

    /// The phone now, for one gate decision.
    func reading() -> LensGateReading {
        LensGateReading(appState: appState(), protectedDataAvailable: protectedDataAvailable(),
                        lockNoticeAge: lockClock.age(now: now()))
    }

    private func observe(_ name: Notification.Name, _ edge: Edge) {
        observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handle(edge) }
        })
    }

    private func handle(_ edge: Edge) {
        switch edge {
        case .active:
            // CR-1: the lock notice stays (a stray activation follows every lock from the front).
            onOpened?(.appActive, nil)
        case .lockNotice:
            lockClock.lockNoticed(now: now())
            lockRelease?.cancel()
            let settle = lockSettle
            lockRelease = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.lockRelease = nil
                self.onOpened?(.phoneLocked, settle)
            }
        case .unlocked:
            lockClock.unlocked()
            lockRelease?.cancel()
            lockRelease = nil
        }
    }
}

extension AppModel {
    /// s1023 L2: wires the gate into GlassesSession (held creates), LensController (held display starts, the idle frame)
    /// and the wearer's asks. Called once from init.
    func wireLensGate() {
        lensGate.onOpened = { [weak self] release, settle in self?.lensGateOpened(by: release, settle: settle) }
        glasses.foregroundGate = { [weak self] in self?.lensGate.reading() ?? .open }
        lensController.displayStartGate = { [weak self] in self?.lensGate.reading() ?? .open }
        lensController.attachWearerAsked = { [weak self] in self?.glasses.sessionCreateWearerAsked ?? false }
        lensController.onWearerAskedForLens = { [weak self] in self?.glasses.foregroundGateOpened(by: .wearer) }
        lensController.lastHFPChangeAt = { [weak self] in self?.glasses.lifecycle.lastHFPChangeAt }
        lensGate.start()
    }

    /// The gate may have opened (Aster in front at once; the phone locked after the settle): every hold is asked again
    /// and reads the gate again; the idle frame is re-decided (it used to wait for didBecomeActive alone).
    func lensGateOpened(by release: GateRelease, settle: Double?) {
        var data = lensGate.reading().logFields
        data["phase"] = "opened"
        data["by"] = .string(release.rawValue)
        if let settle { data["settle_s"] = .double(settle) }
        log.log("lens_gate", data: data)
        glasses.foregroundGateOpened(by: release, settle: settle)
        lensController.foregroundGateOpened(by: release)
        refreshIdleStart(reason: release.rawValue)
    }
}
