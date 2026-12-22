// LocationProvider: the city name for "Nearby answers" (LENS_EXPERIENCE.md §8.6, §10.3).
// Owner: P5.
//
// - Off by default. Only `LocationMode.cityOnly` asks for When-In-Use permission.
// - Reduced accuracy (`kCLLocationAccuracyReduced`); only the locality name is kept, never
//   coordinates. The city is refreshed at most once per `refreshSeconds`, at conversation
//   start, and is never logged (ProbeLog gets only "has_city").
// - Turning the setting Off clears the city at once.
// - Patch M2 C14 (FIX_PLAN rank 15): `auth` as plain values for LocationPermissionPolicy (AppModel asks at
//   launch / foreground when City only was never asked). The last city name (never coordinates) is kept
//   on this phone so a start before the first fix still has one; it goes with the setting.

import CoreLocation
import Foundation

@MainActor
final class LocationProvider: NSObject, ObservableObject {
    @Published private(set) var city: String?
    /// ISO country of the same reverse geocode (quick search `place`, vision spec §3.7). Never logged.
    @Published private(set) var countryCode: String?
    @Published private(set) var authorization: CLAuthorizationStatus

    var mode: LocationMode = .off {
        didSet {
            guard mode != oldValue else { return }
            if mode == .off {
                city = nil; countryCode = nil; lastFixAt = nil
                Self.storeLastCity(nil, country: nil)
            } else {
                restoreLastCity()
            }
        }
    }

    /// Patch M2 C14: CoreLocation's authorization as `LocationAuth`.
    var auth: LocationAuth {
        switch authorization {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        case .authorizedAlways: return .always
        case .authorizedWhenInUse: return .whenInUse
        @unknown default: return .denied
        }
    }

    private static let lastCityKey = "aster.location.lastCity"
    private static let lastCountryKey = "aster.location.lastCountry"

    private static func storeLastCity(_ city: String?, country: String?) {
        let d = UserDefaults.standard
        if let city { d.set(city, forKey: lastCityKey) } else { d.removeObject(forKey: lastCityKey) }
        if let country { d.set(country, forKey: lastCountryKey) } else { d.removeObject(forKey: lastCountryKey) }
    }

    /// Patch M2 C14: the city from the last fix while no fresh one exists (City only with permission).
    private func restoreLastCity() {
        guard city == nil,
              let stored = LocationPermissionPolicy.usableStoredCity(mode: mode, auth: auth,
                                                                     stored: UserDefaults.standard.string(forKey: Self.lastCityKey))
        else { return }
        city = stored
        countryCode = UserDefaults.standard.string(forKey: Self.lastCountryKey)
    }

    /// Minimum seconds between two lookups [INF].
    var refreshSeconds: Double = 15 * 60

    private let manager = CLLocationManager()
    private let geocoder = CLGeocoder()
    private let log: ProbeLog
    private var lastFixAt: Date?
    private var lookupInFlight = false

    init(log: ProbeLog = .shared) {
        self.log = log
        self.authorization = manager.authorizationStatus
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyReduced
    }

    var isDenied: Bool { authorization == .denied || authorization == .restricted }

    /// Asks for When-In-Use permission (only called when the wearer chose City only).
    func requestPermission() {
        guard authorization == .notDetermined else { refreshIfNeeded(force: true); return }
        manager.requestWhenInUseAuthorization()
    }

    /// Refreshes the city when allowed and stale.
    func refreshIfNeeded(force: Bool = false) {
        guard mode == .cityOnly, !lookupInFlight else { return }
        guard authorization == .authorizedWhenInUse || authorization == .authorizedAlways else { return }
        if !force, let last = lastFixAt, Date().timeIntervalSince(last) < refreshSeconds { return }
        lookupInFlight = true
        manager.requestLocation()
    }

    fileprivate func received(_ location: CLLocation?) {
        guard let location, mode == .cityOnly else { lookupInFlight = false; return }
        geocoder.reverseGeocodeLocation(location) { [weak self] placemarks, _ in
            let locality = placemarks?.first?.locality
            let country = placemarks?.first?.isoCountryCode
            Task { @MainActor in
                guard let self else { return }
                self.lookupInFlight = false
                guard self.mode == .cityOnly else { return }
                self.city = locality
                self.countryCode = locality == nil ? nil : country
                self.lastFixAt = Date()
                if locality != nil { Self.storeLastCity(locality, country: self.countryCode) }
                self.log.log("location_city", data: ["has_city": .bool(locality != nil)])
            }
        }
    }

    fileprivate func failed() {
        lookupInFlight = false
        log.log("location_city", data: ["has_city": false, "error": true])
    }

    fileprivate func authorizationChanged(_ status: CLAuthorizationStatus) {
        authorization = status
        if status == .authorizedWhenInUse || status == .authorizedAlways { restoreLastCity(); refreshIfNeeded(force: true) }
        if status == .denied || status == .restricted { city = nil; countryCode = nil; Self.storeLastCity(nil, country: nil) }
    }
}

extension LocationProvider: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let last = locations.last
        Task { @MainActor in self.received(last) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.failed() }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in self.authorizationChanged(status) }
    }
}
