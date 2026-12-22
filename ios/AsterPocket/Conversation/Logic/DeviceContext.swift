// Device context (Build A A8, docs/BUILD_A_PLAN.md §3.2). Owner: Q.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Builds the "Weather:" context line
// from a provider reading, so "will it rain later?" and "what's it like out?" never cost a search.
// Rules: city-level only (never coordinates in the text), units from the phone locale, at most
// ~20 tokens, stale readings (> 60 min) dropped. Nothing here is hardware-verified.

import Foundation

/// One weather reading for the wearer's city (provider and fetch: App/WeatherProvider.swift, owner Q).
struct WeatherReading: Equatable, Sendable {
    /// Current temperature in the unit the line will show.
    var temperature: Double
    var celsius: Bool
    /// Short condition words ("light rain", "clear").
    var condition: String
    /// Next notable change today ("rain from 15:00"); nil = none.
    var outlook: String?
    /// When the reading was fetched (wall clock).
    var fetchedAt: Date
}

enum DeviceContextLines {
    /// Readings older than this are not sent (the model would present stale weather as now).
    static let maxAgeSeconds: Double = 60 * 60

    /// "Weather: 14°C, light rain; rain from 15:00." or nil. Seam body: the plain line; package Q
    /// owns the final wording and its tests.
    static func weatherLine(_ r: WeatherReading?, now: Date) -> String? {
        guard let r, now.timeIntervalSince(r.fetchedAt) <= maxAgeSeconds else { return nil }
        let t = "\(Int(r.temperature.rounded()))°\(r.celsius ? "C" : "F")"
        var line = "Weather: \(t), \(r.condition)"
        if let outlook = r.outlook, !outlook.isEmpty { line += "; \(outlook)" }
        return line + "."
    }
}

// MARK: - Build A A8: the weather reading from aster-api (BUILD_A_PLAN D5, §3.3.3)

/// `POST /api/device/context/weather` answer -> a reading. Pure and defensive: the server already
/// sanitised it; the phone keeps only short plain words and a plausible temperature.
enum WeatherWire {
    static let route = "/api/device/context/weather"
    static let maxWordsCharacters = 40

    /// Body `{city, country, timezone}`; nil when the city or country would be refused (quick-search rules).
    static func body(city: String?, country: String?, timeZone: String) -> [String: JSONValue]? {
        guard let place = QuickPlace.validated(city: city, country: country),
              QuickSearchRequest.isValidTimeZone(timeZone) else { return nil }
        return ["city": .string(place.city), "country": .string(place.country), "timezone": .string(timeZone)]
    }

    /// `{tempC, condition, outlook|null, observedAt}`; `celsius` false converts to °F for the line.
    /// The reading's age is the server's fetch time (its cache is up to 30 min old), never later than now.
    static func parse(_ json: JSONValue, celsius: Bool, now: Date) -> WeatherReading? {
        guard let tempC = number(json["tempC"]), tempC.isFinite, (-90...70).contains(tempC),
              let condition = words(json["condition"]?.stringValue) else { return nil }
        var fetchedAt = now
        if let observed = number(json["observedAt"]), observed.isFinite {
            fetchedAt = min(now, Date(timeIntervalSince1970: observed))
        }
        return WeatherReading(temperature: celsius ? tempC : tempC * 9 / 5 + 32, celsius: celsius, condition: condition,
                              outlook: words(json["outlook"]?.stringValue), fetchedAt: fetchedAt)
    }

    static func number(_ v: JSONValue?) -> Double? {
        switch v {
        case .int(let n)?: return Double(n)
        case .double(let n)?: return n
        default: return nil
        }
    }

    /// Letters, digits, spaces and ":" / "-" only, <= 40 characters; anything else is dropped.
    static func words(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let text = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty, text.count <= maxWordsCharacters,
              text.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || " :-".unicodeScalars.contains($0) })
        else { return nil }
        return text
    }
}

/// When the phone asks for weather (BUILD_A_PLAN §3.3.3): at conversation start and then at most every
/// 30 min, off the turn path; 5 min after a failure; never again this app run after a 404 (old server);
/// a new city asks at once.
struct WeatherRefreshPolicy: Equatable, Sendable {
    static let refreshSeconds: Double = 30 * 60
    static let retryAfterFailureSeconds: Double = 5 * 60

    private(set) var key: String?
    private(set) var lastAttempt: Date?
    private(set) var lastFailed = false
    private(set) var inFlight = false
    private(set) var routeMissing = false

    static func key(city: String, country: String) -> String { city.lowercased() + "|" + country }

    func shouldFetch(key: String, now: Date) -> Bool {
        guard !routeMissing, !inFlight else { return false }
        guard key == self.key, let last = lastAttempt else { return true }
        return now.timeIntervalSince(last) >= (lastFailed ? Self.retryAfterFailureSeconds : Self.refreshSeconds)
    }

    mutating func started(key: String, now: Date) {
        self.key = key
        lastAttempt = now
        inFlight = true
    }

    /// `status` 200 = ok; 404 = an old server without the route (stop asking); else a failure.
    mutating func finished(status: Int) {
        inFlight = false
        lastFailed = status != 200
        if status == 404 { routeMissing = true }
    }
}
