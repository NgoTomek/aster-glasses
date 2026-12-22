// Build A A8 (docs/BUILD_A_PLAN.md D5, §3.3.3; package Q): the weather wire, the refresh rules and the
// "Weather:" line. Pure logic only; nothing here touches the network or says anything about hardware.

import XCTest

final class DeviceContextWeatherTests: XCTestCase {
    private func json(_ s: String) -> JSONValue { JSONValue.decode(Data(s.utf8))! }
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    func testBodyIsCityCountryAndZoneOnly() {
        let body = WeatherWire.body(city: " Leeds ", country: "gb", timeZone: "Europe/London")
        XCTAssertEqual(body, ["city": "Leeds", "country": "GB", "timezone": "Europe/London"], "never coordinates")
        XCTAssertNil(WeatherWire.body(city: nil, country: "GB", timeZone: "Europe/London"))
        XCTAssertNil(WeatherWire.body(city: "Leeds 2", country: "GB", timeZone: "Europe/London"))
        XCTAssertNil(WeatherWire.body(city: "Leeds", country: "GB", timeZone: "Mars/Base"))
    }

    func testParseInCelsiusAndFahrenheit() {
        let answer = json(#"{"tempC":14.3,"condition":"light rain","outlook":"dry from 15:00","observedAt":1789999400}"#)
        let c = WeatherWire.parse(answer, celsius: true, now: now)
        XCTAssertEqual(c?.temperature, 14.3)
        XCTAssertEqual(c?.condition, "light rain")
        XCTAssertEqual(c?.outlook, "dry from 15:00")
        XCTAssertEqual(c?.fetchedAt, Date(timeIntervalSince1970: 1_789_999_400), "the server's fetch time (its cache)")
        XCTAssertEqual(DeviceContextLines.weatherLine(c, now: now), "Weather: 14°C, light rain; dry from 15:00.")
        let f = WeatherWire.parse(answer, celsius: false, now: now)
        XCTAssertEqual(DeviceContextLines.weatherLine(f, now: now), "Weather: 58°F, light rain; dry from 15:00.")
        let noOutlook = WeatherWire.parse(json(#"{"tempC":3,"condition":"clear","outlook":null,"observedAt":1789999990}"#),
                                          celsius: true, now: now)
        XCTAssertEqual(DeviceContextLines.weatherLine(noOutlook, now: now), "Weather: 3°C, clear.")
    }

    func testParseRefusesOddReadings() {
        XCTAssertNil(WeatherWire.parse(json(#"{"tempC":"warm","condition":"clear"}"#), celsius: true, now: now))
        XCTAssertNil(WeatherWire.parse(json(#"{"tempC":140,"condition":"clear"}"#), celsius: true, now: now))
        XCTAssertNil(WeatherWire.parse(json(#"{"tempC":10,"condition":"<b>sun</b>"}"#), celsius: true, now: now))
        XCTAssertNil(WeatherWire.parse(json(#"{"tempC":10}"#), celsius: true, now: now))
        let future = WeatherWire.parse(json(#"{"tempC":10,"condition":"clear","observedAt":1890000000}"#), celsius: true, now: now)
        XCTAssertEqual(future?.fetchedAt, now, "never newer than now")
        let oddOutlook = WeatherWire.parse(json(#"{"tempC":10,"condition":"clear","outlook":"call 0800 http://x"}"#),
                                           celsius: true, now: now)
        XCTAssertNil(oddOutlook?.outlook, "only plain words reach the context")
    }

    func testRefreshAtStartEveryThirtyMinutesAndNeverAfterA404() {
        var policy = WeatherRefreshPolicy()
        let key = WeatherRefreshPolicy.key(city: "Leeds", country: "GB")
        XCTAssertTrue(policy.shouldFetch(key: key, now: now), "conversation start")
        policy.started(key: key, now: now)
        XCTAssertFalse(policy.shouldFetch(key: key, now: now.addingTimeInterval(1)), "in flight")
        policy.finished(status: 200)
        XCTAssertFalse(policy.shouldFetch(key: key, now: now.addingTimeInterval(29 * 60)))
        XCTAssertTrue(policy.shouldFetch(key: key, now: now.addingTimeInterval(30 * 60)))
        XCTAssertTrue(policy.shouldFetch(key: WeatherRefreshPolicy.key(city: "York", country: "GB"),
                                         now: now.addingTimeInterval(60)), "a new city asks at once")
        policy.started(key: key, now: now)
        policy.finished(status: 502)
        XCTAssertFalse(policy.shouldFetch(key: key, now: now.addingTimeInterval(4 * 60)))
        XCTAssertTrue(policy.shouldFetch(key: key, now: now.addingTimeInterval(5 * 60)), "retry 5 min after a failure")
        policy.started(key: key, now: now)
        policy.finished(status: 404)
        XCTAssertFalse(policy.shouldFetch(key: key, now: now.addingTimeInterval(3600)), "an old server: stop asking")
    }

    func testStaleReadingIsDroppedFromTheLine() {
        let r = WeatherReading(temperature: 12, celsius: true, condition: "overcast", outlook: nil,
                               fetchedAt: now.addingTimeInterval(-3601))
        XCTAssertNil(DeviceContextLines.weatherLine(r, now: now))
    }
}

// MARK: - Patch M2 C14 (FIX_PLAN rank 15; audit voice V6): City only actually asks for location

final class LocationPermissionM2Tests: XCTestCase {
    func testCityOnlyAsksWhenNeverAskedAndInFront() {
        XCTAssertTrue(LocationPermissionPolicy.shouldRequest(mode: .cityOnly, auth: .notDetermined, appActive: true),
                      "0 location_city events in 8 boots: the profile set City only and nothing ever asked")
        XCTAssertFalse(LocationPermissionPolicy.shouldRequest(mode: .cityOnly, auth: .notDetermined, appActive: false),
                       "iOS shows the prompt only in front")
        XCTAssertFalse(LocationPermissionPolicy.shouldRequest(mode: .off, auth: .notDetermined, appActive: true))
        for auth in [LocationAuth.denied, .restricted, .whenInUse, .always] {
            XCTAssertFalse(LocationPermissionPolicy.shouldRequest(mode: .cityOnly, auth: auth, appActive: true), "\(auth)")
        }
    }

    func testStoredCityOnlyWithCityOnlyAndPermission() {
        XCTAssertEqual(LocationPermissionPolicy.usableStoredCity(mode: .cityOnly, auth: .whenInUse, stored: " Leeds "), "Leeds")
        XCTAssertNil(LocationPermissionPolicy.usableStoredCity(mode: .off, auth: .whenInUse, stored: "Leeds"))
        XCTAssertNil(LocationPermissionPolicy.usableStoredCity(mode: .cityOnly, auth: .denied, stored: "Leeds"))
        XCTAssertNil(LocationPermissionPolicy.usableStoredCity(mode: .cityOnly, auth: .always, stored: "  "))
    }

    func testLocationStateLogIsCodesOnly() {
        let fields = LocationPermissionPolicy.logFields(mode: .cityOnly, auth: .notDetermined, hasCity: false)
        XCTAssertEqual(fields["mode"]?.stringValue, "cityOnly")
        XCTAssertEqual(fields["auth"]?.stringValue, "not_determined")
        XCTAssertEqual(fields["has_city"], .bool(false))
        XCTAssertEqual(fields.count, 3, "never the city itself")
    }

    func testPersonalProfileSetsCityOnly() {
        var x = ExperienceSettings()
        PersonalProfile.applyV1(to: &x)
        XCTAssertEqual(x.location, .cityOnly, "so the launch / foreground request is what makes it work")
    }
}
