// Wave 2 leave-now L13 (docs/wave2/leave-now-design.md §6.5, §6.6, §6.11, §7.2, §9; plan L13): TfLClient, TfL's Journey
// Planner from the phone, against a URLProtocol stub (no network, never a live TfL call). The request is anonymous unless a
// key is set, holds his location rounded to 3 decimals, goes through an ephemeral session (no cookies, no cache, 4 s);
// answers and failures come back as plain values or codes for the controller; leave_tfl holds codes and counts only, never
// the URL or the key. HOSTED (the client is app-only). Synthetic fixtures (AsterPocketTests' TfLSamples are not in this
// bundle, so the bodies here are trimmed copies). Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

/// Answers every request with one canned reply and records what was asked (no network). Its state is behind `lock`.
final class StubTfLURLProtocol: URLProtocol {
    struct Reply: Sendable {
        var status: Int
        var body: String
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var stored: Reply?
    nonisolated(unsafe) private static var asked: [URLRequest] = []

    /// nil: the request fails as if offline.
    static var reply: Reply? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }

    static var requests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return asked
    }

    static func reset() {
        lock.lock()
        stored = nil
        asked = []
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.asked.append(request)
        let reply = Self.stored
        Self.lock.unlock()
        guard let reply, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class TfLClientHostTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    /// About 100 m off King's Cross, unrounded, as a fix would be.
    private let fix = LeaveCoordinate(51.52937, -0.12483)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    private var dir: URL!
    private var probe: ProbeLog!

    /// One tube journey at 09:28 with the Piccadilly line's status (a trimmed copy of TfLSamples.journeys26Oct).
    private let journeyBody = #"""
    {"journeys": [{"startDateTime": "2026-10-26T09:28:00", "duration": 26, "arrivalDateTime": "2026-10-26T09:54:00", "legs": [
      {"duration": 5, "departureTime": "2026-10-26T09:28:00", "mode": {"id": "walking"}, "routeOptions": [{"name": "", "directions": [""]}]},
      {"duration": 9, "departureTime": "2026-10-26T09:35:00", "mode": {"id": "tube"}, "departurePoint": {"commonName": "King's Cross St. Pancras Underground Station", "naptanId": "940GZZLUKSX", "platformName": ""}, "routeOptions": [{"name": "Piccadilly", "directions": ["Heathrow Terminal 5 Underground Station"], "lineIdentifier": {"id": "piccadilly", "name": "Piccadilly"}}]},
      {"duration": 10, "departureTime": "2026-10-26T09:44:00", "mode": {"id": "walking"}, "routeOptions": [{"name": "", "directions": [""]}]}]}],
     "lines": [{"id": "piccadilly", "name": "Piccadilly", "modeName": "tube", "lineStatuses": [{"statusSeverity": 6, "statusSeverityDescription": "Severe Delays"}]}],
     "recommendedMaxAgeMinutes": 5,
     "journeyVector": {"from": "51.529,-0.125", "to": "51.513100,-0.117200", "uri": "/journey/journeyresults/51.529,-0.125/to/51.513100,-0.117200"}}
    """#

    override func setUp() async throws {
        StubTfLURLProtocol.reset()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tfl-host-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        probe = ProbeLog(directory: dir.appendingPathComponent("probe"))
    }

    override func tearDown() async throws {
        StubTfLURLProtocol.reset()
        try? FileManager.default.removeItem(at: dir)
    }

    private func t(_ hhmm: String) -> Date { monday.at(hhmm, in: london)! }

    private func client(key: String? = nil) -> TfLClient {
        TfLClient(protocolClasses: [StubTfLURLProtocol.self], appKey: { key }, log: probe)
    }

    private var tflRecords: [ProbeRecord] { probe.tail(limit: 200).filter { $0.ev == "leave_tfl" } }

    /// Every probe record's data as text (but the boot header's device fields).
    private var probeText: String {
        probe.tail(limit: 200).filter { $0.ev != "header" }.map { $0.ev + " " + String(describing: $0.data) }.joined(separator: "\n")
    }

    // MARK: The request (design §6.5, §7.2, D2)

    func testJourneyRequestIsAnonymousEphemeralAndBounded() async throws {
        StubTfLURLProtocol.reply = .init(status: 200, body: journeyBody)
        let got = await client().journeys(from: fix, to: bushHouse, arriveBy: t("09:55"))

        // One GET to TfL with his location rounded to 3 decimals, the place, the London time to arrive by, and no key.
        let request = try XCTUnwrap(StubTfLURLProtocol.requests.first)
        XCTAssertEqual(StubTfLURLProtocol.requests.count, 1)
        XCTAssertEqual(request.url, TfLWire.journeyURL(from: fix, to: bushHouse, arriveBy: t("09:55"), appKey: nil))
        XCTAssertEqual(request.url?.host, "api.tfl.gov.uk")
        XCTAssertEqual(request.url?.path, "/Journey/JourneyResults/51.529,-0.125/to/51.513100,-0.117200")
        XCTAssertNil(request.url?.query?.range(of: "app_key"), "anonymous by default")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"), "no cookies")
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.timeoutInterval, 4)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)

        // The answer as the controller takes it: the journey, the line's status, TfL's 5 min cap.
        let answer = try XCTUnwrap(got.value)
        XCTAssertNil(got.failureCode)
        XCTAssertEqual(answer.journeys.count, 1)
        XCTAssertEqual(answer.journeys.first?.startAt, t("09:28"))
        XCTAssertEqual(answer.journeys.first?.legs.map(\.mode), [.walking, .tube, .walking])
        XCTAssertEqual(answer.statuses.map(\.lineId), ["piccadilly"])
        XCTAssertEqual(answer.statuses.map(\.severity), [6])
        XCTAssertEqual(answer.maxAge, 300)

        // The session: ephemeral, 4 s for the request and the whole load, no cookies, no URL cache, no credential store, no
        // waiting for a network.
        let config = TfLClient.configuration()
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertEqual(config.httpCookieAcceptPolicy, .never)
        XCTAssertNil(config.urlCache)
        XCTAssertEqual(config.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertEqual(config.timeoutIntervalForRequest, 4)
        XCTAssertEqual(config.timeoutIntervalForResource, 4)
        XCTAssertFalse(config.waitsForConnectivity)

        // leave_tfl: codes and counts only (design §9).
        let record = try XCTUnwrap(tflRecords.last)
        XCTAssertEqual(tflRecords.count, 1)
        XCTAssertEqual(record.data["endpoint"], "journey")
        XCTAssertEqual(record.data["status"], 200)
        XCTAssertEqual(record.data["journeys"], 1)
        XCTAssertEqual(record.data["lines"], 1)
        XCTAssertEqual(record.data["alert"], true, "severe delays")
        XCTAssertEqual(record.data["keyed"], false)
        XCTAssertNotNil(record.data["ms"]?.intValue)
        XCTAssertNil(record.data["error"])
        XCTAssertTrue(Set(record.data.keys).isSubset(of: ["endpoint", "status", "ms", "journeys", "lines", "alert", "keyed", "error"]))
        for secret in ["api.tfl.gov.uk", "JourneyResults", "51.5", "-0.1", "King's Cross", "Piccadilly", "Bush"] {
            XCTAssertFalse(probeText.contains(secret), "the probe log holds \(secret)")
        }
    }

    func testAKeyGoesOnlyAsAppKeyAndIsNeverLogged() async throws {
        // With a key in the Keychain (Developer › Leave-now, L11) it goes as app_key, trimmed, and nowhere else; the log
        // says only that one was sent.
        StubTfLURLProtocol.reply = .init(status: 200, body: journeyBody)
        let got = await client(key: "  synthetic0key\n").journeys(from: fix, to: bushHouse, arriveBy: t("09:55"))
        XCTAssertNotNil(got.value)
        let request = try XCTUnwrap(StubTfLURLProtocol.requests.first)
        XCTAssertEqual(request.url, TfLWire.journeyURL(from: fix, to: bushHouse, arriveBy: t("09:55"), appKey: "synthetic0key"))
        XCTAssertTrue(request.url?.query?.hasSuffix("&app_key=synthetic0key") ?? false)
        XCTAssertNil(request.value(forHTTPHeaderField: "app_key"))
        XCTAssertEqual(tflRecords.last?.data["keyed"], true)
        XCTAssertFalse(probeText.contains("synthetic0key"))
        XCTAssertFalse(probeText.contains("app_key"))

        // A malformed key is not sent at all (and the log says so).
        StubTfLURLProtocol.reset()
        StubTfLURLProtocol.reply = .init(status: 200, body: journeyBody)
        _ = await client(key: "not a key").journeys(from: fix, to: bushHouse, arriveBy: t("09:55"))
        XCTAssertNil(StubTfLURLProtocol.requests.first?.url?.query?.range(of: "app_key"))
        XCTAssertEqual(tflRecords.last?.data["keyed"], false)
    }

    // MARK: Failures (design §6.6)

    func testFailuresComeBackAsCodesForTheController() async throws {
        // Each failure is a code: the controller backs off 60 s after a 429 or 420 and has MapKit transit stand in.
        let cases: [(StubTfLURLProtocol.Reply?, String, Int)] = [
            (.init(status: 429, body: #"{"statusCode": 429, "message": "Rate limit is exceeded."}"#), "http_429", 429),
            (.init(status: 420, body: ""), "http_420", 420),
            (.init(status: 300, body: #"{"toLocationDisambiguation": {"matchStatus": "list"}}"#), "http_300", 300),
            (.init(status: 500, body: #"{"message": "An error has occurred."}"#), "http_500", 500),
            (.init(status: 200, body: #"{"journeys": [], "lines": []}"#), "empty", 200),
            (.init(status: 200, body: "<html></html>"), "bad_json", 200),
            (nil, "url_-1009", 0),
        ]
        for (reply, code, status) in cases {
            StubTfLURLProtocol.reset()
            StubTfLURLProtocol.reply = reply
            let got = await client().journeys(from: fix, to: bushHouse, arriveBy: t("09:55"))
            XCTAssertNil(got.value, code)
            XCTAssertEqual(got.failureCode, code)
            XCTAssertEqual(StubTfLURLProtocol.requests.count, 1, code)
            XCTAssertEqual(tflRecords.last?.data["error"], .string(code))
            XCTAssertEqual(tflRecords.last?.data["status"], .int(status))
        }
        XCTAssertEqual(TfLWire.backoff("http_429"), 60)
        XCTAssertFalse(probeText.contains("api.tfl.gov.uk"), "a failure never logs the URL")
        XCTAssertFalse(probeText.contains("Rate limit"), "nor TfL's text")
    }

    func testNoRequestOutsideLondonNorForTheStatusPollYet() async throws {
        StubTfLURLProtocol.reply = .init(status: 200, body: journeyBody)
        let tfl = client()
        // Outside the Greater London box TfL gets nothing of his (design §6.5).
        let oxford = LeaveCoordinate(51.7520, -1.2577)
        let outside = await tfl.journeys(from: oxford, to: bushHouse, arriveBy: t("09:55"))
        XCTAssertEqual(outside.failureCode, "outside_london")
        let cambridge = LeaveCoordinate(52.2053, 0.1218)
        let far = await tfl.journeys(from: fix, to: cambridge, arriveBy: t("09:55"))
        XCTAssertEqual(far.failureCode, "outside_london")
        // Line-status polling is L15 (P1): until then the journey's own statuses stand and no request is made.
        let polled = await tfl.statuses(lineIds: ["piccadilly"])
        XCTAssertNil(polled.value)
        XCTAssertEqual(polled.failureCode, "unsupported")
        XCTAssertEqual(StubTfLURLProtocol.requests.count, 0, "no request at all")
        XCTAssertFalse(probeText.contains("51.7"))
    }

    // MARK: The optional key's store (the L13 review's round trip, with L11's Developer › Leave-now field)

    func testKeyStoreRoundTripAndTheClientReadsIt() async throws {
        // Developer › Leave-now saves the pasted key with TfLKeyStore (the Keychain, this device only, the app-only pin), and
        // the client reads it for each request. Synthetic keys only; whatever the simulator held before is put back.
        let store = TfLKeyStore()
        let prior = store.load()
        defer {
            if let prior { store.save(prior) } else { store.clear() }
        }
        XCTAssertTrue(store.clear())
        XCTAssertNil(store.load(), "no key: TfL is asked anonymously")
        XCTAssertTrue(store.save("  synthetic0key0abc\n"))
        XCTAssertEqual(store.load(), "synthetic0key0abc", "kept trimmed")
        XCTAssertEqual(TfLKeyStore().load(), "synthetic0key0abc", "a new store, as the client makes per request, reads it")
        // A malformed paste changes nothing; a second key replaces the first.
        XCTAssertFalse(store.save("not a key"))
        XCTAssertEqual(store.load(), "synthetic0key0abc")
        XCTAssertTrue(store.save("synthetic1key1def"))
        XCTAssertEqual(store.load(), "synthetic1key1def")

        // The client as the app makes it (its key comes from the store) sends it as app_key, and logs only that one went.
        StubTfLURLProtocol.reply = .init(status: 200, body: journeyBody)
        let keyed = TfLClient(protocolClasses: [StubTfLURLProtocol.self], log: probe)
        let got = await keyed.journeys(from: fix, to: bushHouse, arriveBy: t("09:55"))
        XCTAssertNotNil(got.value)
        XCTAssertTrue(StubTfLURLProtocol.requests.last?.url?.query?.hasSuffix("&app_key=synthetic1key1def") ?? false)
        XCTAssertEqual(tflRecords.last?.data["keyed"], true)
        XCTAssertFalse(probeText.contains("synthetic1key1def"))

        // A blank paste removes it, as clear() does: anonymous again on the next request.
        XCTAssertTrue(store.save("   "))
        XCTAssertNil(store.load())
        _ = await keyed.journeys(from: fix, to: bushHouse, arriveBy: t("09:55"))
        XCTAssertNil(StubTfLURLProtocol.requests.last?.url?.query?.range(of: "app_key"))
        XCTAssertEqual(tflRecords.last?.data["keyed"], false)
        XCTAssertTrue(store.save("synthetic0key0abc"))
        XCTAssertTrue(store.clear())
        XCTAssertNil(store.load())
        XCTAssertTrue(store.clear(), "clearing when nothing is kept is fine")
    }
}
