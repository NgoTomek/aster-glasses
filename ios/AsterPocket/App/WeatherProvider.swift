// WeatherProvider: the "Weather:" context line's reading (Build A A8; docs/BUILD_A_PLAN.md D5, §3.3.3).
// Owner: Q.
//
// - City only: the city name and country (from LocationProvider's City-only reverse geocode) go to
//   aster-api, which asks Open-Meteo. No coordinates ever leave the phone.
// - Off the turn path: a fetch starts when the context is built and the reading is missing or older than
//   30 min (WeatherRefreshPolicy); the line appears in the NEXT context update. Never awaited by a turn.
// - A 404 (a server without the route) stops asking for this app run.
// - Logged: has_reading, status and ms only (never the city or the reading).
// Nothing here is hardware-verified.

import Foundation

@MainActor
final class WeatherProvider {
    static let shared = WeatherProvider()

    private(set) var reading: WeatherReading?
    private var readingKey: String?
    private var policy = WeatherRefreshPolicy()
    private let log: ProbeLog

    init(log: ProbeLog = .shared) {
        self.log = log
    }

    /// The reading for this city, if one was fetched for it (the line drops it after 60 min).
    func reading(city: String, country: String) -> WeatherReading? {
        readingKey == WeatherRefreshPolicy.key(city: city, country: country) ? reading : nil
    }

    /// Starts a fetch when due. `onUpdate` runs on the main actor after a new reading arrived.
    func refreshIfNeeded(api: AsterAPI, city: String, country: String, timeZone: String, celsius: Bool,
                         onUpdate: @escaping @MainActor () -> Void) {
        let key = WeatherRefreshPolicy.key(city: city, country: country)
        let now = Date()
        guard policy.shouldFetch(key: key, now: now) else { return }
        policy.started(key: key, now: now)
        let started = ProbeClock.monoNs()
        Task { @MainActor [weak self] in
            var status = 0
            var fresh: WeatherReading?
            do {
                fresh = try await api.weather(city: city, country: country, timeZone: timeZone, celsius: celsius)
                status = 200
            } catch let error as AsterAPIError {
                status = error.status
            } catch {
                status = 0
            }
            guard let self else { return }
            self.policy.finished(status: status)
            self.log.log("weather_fetch", data: ["status": .int(status), "has_reading": .bool(fresh != nil),
                                                 "ms": .double(ProbeClock.ms(from: started, to: ProbeClock.monoNs()))])
            if let fresh {
                self.reading = fresh
                self.readingKey = key
                onUpdate()
            }
        }
    }

    /// Location turned off or the setting turned off: forget the reading.
    func clear() {
        reading = nil
        readingKey = nil
    }
}
