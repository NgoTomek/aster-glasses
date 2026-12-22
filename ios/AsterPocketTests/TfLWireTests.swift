// Wave 2 leave-now L13 (docs/wave2/leave-now-design.md §6.5, §6.6, §6.11, §9, Appendix A; critique F1): TfL's Journey
// Planner on the wire. The request (his fix rounded to 3 decimals, the event's place at full precision, the London date and
// time, the fixed options, app_key only with a key); the answer (journeys, legs, modes, lines, stops, directions,
// London-local times and the lines' statuses); the severity classes; the UK clock change on Sun 25 Oct 2026; the failures
// that hand over to MapKit transit and the 60 s back-off; the London box; what leave_tfl may hold. Synthetic fixtures
// (Fixtures/TfLSamples.swift): public landmarks only, nothing key-shaped, no live TfL call. Nothing here is
// hardware-verified.

import XCTest

final class TfLWireTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026: London wall time is UTC.
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    /// Sun 25 Oct 2026: the clocks go back at 02:00 BST (01:00 UTC).
    private let sunday = LocalDay(year: 2026, month: 10, day: 25)
    /// About 100 m off King's Cross, unrounded, as a fix would be.
    private let fix = LeaveCoordinate(51.52937, -0.12483)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)
    private let base = "https://api.tfl.gov.uk/Journey/JourneyResults/51.529,-0.125/to/51.513100,-0.117200"
    private let options = "&timeIs=Arriving&journeyPreference=LeastTime&mode=tube,elizabeth-line,overground,dlr,bus,national-rail,"
        + "walking&walkingSpeed=Average"

    private func t(_ hhmm: String, on day: LocalDay? = nil) -> Date { (day ?? monday).at(hhmm, in: london)! }
    private func iso(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }
    private func bytes(_ s: String) -> Data { Data(s.utf8) }

    private func answer(_ json: String, checkedAt: Date? = nil, arriveBy: Date? = nil) throws -> LeaveTfLJourneys {
        let reply = TfLWire.journeyAnswer(status: 200, data: bytes(json), checkedAt: checkedAt ?? t("09:20"),
                                          arriveBy: arriveBy ?? t("09:55"))
        XCTAssertNil(reply.code)
        return try XCTUnwrap(reply.answer)
    }

    // MARK: The request (design §6.5, D2; critique A5)

    func testJourneyURL() throws {
        // His fix goes rounded to 3 decimals (about 100 m); the place (the event's, not his) at full precision; the arrive-by
        // moment as the London date and time; the fixed options in TfL's order.
        let url = try XCTUnwrap(TfLWire.journeyURL(from: fix, to: bushHouse, arriveBy: t("09:55"), appKey: nil))
        XCTAssertEqual(url.absoluteString, base + "?date=20261026&time=0955" + options)
        XCTAssertEqual(url.host, "api.tfl.gov.uk")
        XCTAssertEqual(url.scheme, "https")
        XCTAssertFalse(url.absoluteString.contains("app_key"), "anonymous by default")
        XCTAssertFalse(url.absoluteString.contains("51.52937"), "never the fix itself")
        // The builder rounds the origin itself, so an unrounded fix never leaves the phone; seconds never move the minute.
        XCTAssertEqual(TfLWire.journeyURL(from: fix.rounded(3), to: bushHouse, arriveBy: t("09:55").addingTimeInterval(59),
                                          appKey: nil), url)
        // A key, when one is set, goes last as app_key (TfL's portal: app_id is no longer needed), trimmed.
        let keyed = try XCTUnwrap(TfLWire.journeyURL(from: fix, to: bushHouse, arriveBy: t("09:55"), appKey: "  synthetic0key\n"))
        XCTAssertEqual(keyed.absoluteString, base + "?date=20261026&time=0955" + options + "&app_key=synthetic0key")
        // A blank or malformed key is not sent at all.
        for bad in ["", "   ", "has space1", "key=value123", "short", String(repeating: "a", count: 65), "ключключключ"] {
            XCTAssertEqual(TfLWire.journeyURL(from: fix, to: bushHouse, arriveBy: t("09:55"), appKey: bad), url, bad)
        }
        // British Summer Time: 08:55 UTC on 1 Jul is 09:55 in London.
        let summer = try XCTUnwrap(TfLWire.journeyURL(from: fix, to: bushHouse, arriveBy: iso("2026-07-01T08:55:00Z"), appKey: nil))
        XCTAssertEqual(summer.absoluteString, base + "?date=20260701&time=0955" + options)
        // On the meridian: no "-0.000".
        let greenwich = try XCTUnwrap(TfLWire.journeyURL(from: LeaveCoordinate(51.4779, -0.0003), to: LeaveCoordinate(51.4826, -0.0077),
                                                         arriveBy: t("09:55"), appKey: nil))
        XCTAssertTrue(greenwich.absoluteString.hasPrefix("https://api.tfl.gov.uk/Journey/JourneyResults/51.478,0.000/to/51.482600,-0.007700?"),
                      greenwich.absoluteString)
    }

    func testTheOptionalKeyIsCheckedBeforeItIsSent() {
        // Developer › Leave-now (L11) takes the key as pasted. Only 8 to 64 ASCII letters and digits go out (TfL portal keys
        // are 32 hex characters); surrounding blanks are trimmed; anything else is nothing.
        XCTAssertEqual(TfLWire.appKey("synthetic0key"), "synthetic0key")
        XCTAssertEqual(TfLWire.appKey(" \tsynthetic0key \n"), "synthetic0key")
        XCTAssertEqual(TfLWire.appKey(String(repeating: "0", count: 64))?.count, 64)
        for bad: String? in [nil, "", "  ", "short12", "has space1", "a&b=c12345", "app_key123", "1234567890€", String(repeating: "0", count: 65)] {
            XCTAssertNil(TfLWire.appKey(bad), bad ?? "nil")
        }
    }

    // MARK: The answer (Appendix A)

    func testJourneyParsing() throws {
        let a = try answer(TfLSamples.journeys26Oct)
        XCTAssertEqual(a.journeys.count, 4)
        XCTAssertEqual(a.maxAge, 300, "recommendedMaxAgeMinutes 5")
        // The tube at 09:28: London-local times, a walk, the Piccadilly line from King's Cross, a walk.
        let tube = a.journeys[2]
        XCTAssertEqual(tube.startAt, t("09:28"))
        XCTAssertEqual(tube.arriveAt, t("09:54"))
        XCTAssertEqual(tube.legs.map(\.mode), [.walking, .tube, .walking])
        let ride = tube.legs[1]
        XCTAssertEqual(ride.lineId, "piccadilly")
        XCTAssertEqual(ride.lineName, "Piccadilly")
        XCTAssertEqual(ride.durationSeconds, 9 * 60)
        XCTAssertEqual(ride.departAt, t("09:35"))
        XCTAssertEqual(ride.fromName, "King's Cross St. Pancras Underground Station")
        XCTAssertEqual(ride.fromNaptan, "940GZZLUKSX")
        XCTAssertNil(ride.fromPlatform, "the tube has no stop letter (TfL sends \"\")")
        XCTAssertEqual(ride.directions, ["Heathrow Terminal 5 Underground Station"])
        let walk = tube.legs[0]
        XCTAssertNil(walk.lineId, "walking has no line")
        XCTAssertNil(walk.lineName)
        XCTAssertEqual(walk.directions, [])
        XCTAssertEqual(walk.departAt, t("09:28"))
        XCTAssertEqual(tube.walkSeconds, 15 * 60)
        // The 26 bus at 09:25 from stop F.
        let bus = a.journeys[1].legs[1]
        XCTAssertEqual(bus.mode, .bus)
        XCTAssertEqual(bus.lineId, "26")
        XCTAssertEqual(bus.lineName, "26")
        XCTAssertEqual(bus.fromPlatform, "F")
        XCTAssertEqual(bus.fromNaptan, "490000129F")
        XCTAssertEqual(bus.departAt, t("09:29"))
        // National Rail from a station TfL gives no naptanId for.
        let rail = a.journeys[3].legs[1]
        XCTAssertEqual(rail.mode, .nationalRail)
        XCTAssertEqual(rail.lineId, "thameslink")
        XCTAssertNil(rail.fromNaptan)
        XCTAssertEqual(rail.fromName, "St Pancras International")
        // The lines' statuses come with the journeys, checked when TfL answered.
        XCTAssertEqual(a.statuses, [
            LineStatus(lineId: "piccadilly", lineName: "Piccadilly", mode: .tube, severity: 10, description: "Good Service",
                       checkedAt: t("09:20")),
            LineStatus(lineId: "26", lineName: "26", mode: .bus, severity: 0, description: "Special Service", checkedAt: t("09:20")),
            LineStatus(lineId: "thameslink", lineName: "Thameslink", mode: .nationalRail, severity: 9, description: "Minor Delays",
                       checkedAt: t("09:20")),
        ])
        // What the planner makes of it (design §6.5): the latest start arriving by 09:55 is the 09:28 tube.
        let pick = try XCTUnwrap(LeavePlanner.pickJourney(a.journeys, arriveBy: t("09:55")))
        XCTAssertEqual(pick.journey, tube)
        XCTAssertFalse(pick.late)

        // A line with two statuses keeps both, in TfL's order, once each (the card shows the worse); a status with no
        // severity is skipped; line ids match the legs' (lower case). A journey with no arrival time is dropped; a mode the
        // planner does not know is "other".
        let more = try answer(TfLSamples.partSuspended)
        XCTAssertEqual(more.statuses.map(\.lineId), ["piccadilly", "piccadilly"])
        XCTAssertEqual(more.statuses.map(\.severity), [3, 10])
        XCTAssertEqual(more.statuses.map(\.description), ["Part Suspended", "Good Service"])
        XCTAssertEqual(more.journeys.count, 1, "the journey with no arrival time is dropped")
        XCTAssertEqual(more.journeys.first?.legs.map(\.mode), [.walking, .other, .walking])
        XCTAssertEqual(more.journeys.first?.legs[1].lineId, "london-cable-car")
        XCTAssertNil(more.maxAge, "no recommendedMaxAgeMinutes, no cap")
        // TfL's walk-only plan is an answer (not "empty"): the planner rides nothing and MapKit walking decides.
        let onFoot = try answer(TfLSamples.walkingOnly)
        XCTAssertEqual(onFoot.journeys.first?.legs.map(\.mode), [.walking])
        XCTAssertNil(LeavePlanner.pickJourney(onFoot.journeys, arriveBy: t("09:55")))
    }

    func testSeverityMap() {
        // Design §6.6 (`/Line/Meta/Severity`): alert 1-7, 9, 11, 15-17, 20; good 10 and 18; information 0, 8, 12-14, 19 and
        // any code TfL adds later.
        let alert: Set<Int> = [1, 2, 3, 4, 5, 6, 7, 9, 11, 15, 16, 17, 20]
        let good: Set<Int> = [10, 18]
        for code in 0...20 {
            let expected: TfLWire.Severity = alert.contains(code) ? .alert : (good.contains(code) ? .good : .info)
            XCTAssertEqual(TfLWire.severity(code), expected, "severity \(code)")
        }
        XCTAssertEqual(Set((0...20).filter { TfLWire.severity($0) == .info }), [0, 8, 12, 13, 14, 19])
        XCTAssertEqual(TfLWire.severity(42), .info, "a new code is shown without the glyph")
        XCTAssertEqual(TfLWire.severity(-1), .info)
        // The same classes the push policy and the context line already use.
        XCTAssertEqual(alert, LeavePushPolicy.alertSeverities)
        XCTAssertEqual(good, LeaveContext.goodSeverities)
    }

    // MARK: The UK clock change (Sun 25 Oct 2026)

    func testLocalTimesOnDSTEndDay() throws {
        // TfL's times carry no zone: they are London wall times.
        XCTAssertEqual(TfLWire.londonTime("2026-10-26T09:28:00"), iso("2026-10-26T09:28:00Z"))
        XCTAssertEqual(TfLWire.londonTime("2026-07-01T09:28:00"), iso("2026-07-01T08:28:00Z"), "BST")
        XCTAssertEqual(TfLWire.londonTime("2026-10-25T09:28:00"), iso("2026-10-25T09:28:00Z"), "after the change: GMT")
        XCTAssertEqual(TfLWire.londonTime("2026-10-25T00:30:00"), iso("2026-10-24T23:30:00Z"), "before it: BST")
        // A time that does carry a trailing "Z" is UTC (design §7.1), not London's summer time.
        XCTAssertEqual(TfLWire.londonTime("2026-07-01T08:28:00Z"), iso("2026-07-01T08:28:00Z"), "UTC")
        // 01:00-01:59 happens twice that night: the instant nearest the reference is taken.
        XCTAssertEqual(TfLWire.londonTime("2026-10-25T01:30:00", near: iso("2026-10-25T00:40:00Z")), iso("2026-10-25T00:30:00Z"))
        XCTAssertEqual(TfLWire.londonTime("2026-10-25T01:30:00", near: iso("2026-10-25T01:40:00Z")), iso("2026-10-25T01:30:00Z"))
        XCTAssertEqual(TfLWire.londonTime("2026-10-25T01:30:00"), iso("2026-10-25T00:30:00Z"), "no reference: the first")
        // What is not a TfL time is nothing.
        for bad in ["", "09:28", "2026-10-26 09:28", "2026-13-01T09:28:00", "2026-10-26T25:00:00", "26/10/2026 09:28"] {
            XCTAssertNil(TfLWire.londonTime(bad), bad)
        }

        // The Sunday's 09:28 tube leaves at 09:28 GMT and is the pick for 09:55 (design §10).
        let sundayAnswer = try answer(TfLSamples.journeysDSTEnd, checkedAt: t("08:00", on: sunday), arriveBy: t("09:55", on: sunday))
        XCTAssertEqual(sundayAnswer.journeys.map(\.startAt), [iso("2026-10-25T09:24:00Z"), iso("2026-10-25T09:28:00Z")])
        XCTAssertEqual(LeavePlanner.pickJourney(sundayAnswer.journeys, arriveBy: t("09:55", on: sunday))?.journey.startAt,
                       iso("2026-10-25T09:28:00Z"))
        // Across the change, with every leg in order: a night tube leaves at 01:40 BST and arrives at 01:10 GMT, 30 minutes
        // later (00:40, 00:47, 01:05 UTC); a night bus leaves at 01:20 BST and arrives at 01:10 GMT, 50 minutes later (its
        // start is settled by its duration, not by the nearest 01:20).
        let night = try answer(TfLSamples.journeyAcrossTheChange, checkedAt: iso("2026-10-25T00:10:00Z"),
                               arriveBy: iso("2026-10-25T01:15:00Z"))
        XCTAssertEqual(night.journeys.count, 2)
        let tube = try XCTUnwrap(night.journeys.first)
        XCTAssertEqual(tube.startAt, iso("2026-10-25T00:40:00Z"))
        XCTAssertEqual(tube.arriveAt, iso("2026-10-25T01:10:00Z"))
        XCTAssertEqual(tube.durationSeconds, 30 * 60)
        XCTAssertEqual(tube.legs.map(\.departAt), [iso("2026-10-25T00:40:00Z"), iso("2026-10-25T00:47:00Z"), iso("2026-10-25T01:05:00Z")])
        let bus = try XCTUnwrap(night.journeys.last)
        XCTAssertEqual(bus.startAt, iso("2026-10-25T00:20:00Z"))
        XCTAssertEqual(bus.arriveAt, iso("2026-10-25T01:10:00Z"))
        XCTAssertEqual(bus.durationSeconds, 50 * 60)
        XCTAssertEqual(bus.legs.map(\.departAt), [iso("2026-10-25T00:20:00Z"), iso("2026-10-25T00:25:00Z"), iso("2026-10-25T01:05:00Z")])
        XCTAssertEqual(bus.legs[1].lineId, "n91")
        // The request on that day: 10:00 UTC is 10:00 in London; 00:30 UTC is 01:30 (BST).
        let morning = try XCTUnwrap(TfLWire.journeyURL(from: fix, to: bushHouse, arriveBy: iso("2026-10-25T10:00:00Z"), appKey: nil))
        XCTAssertEqual(morning.absoluteString, base + "?date=20261025&time=1000" + options)
        let early = try XCTUnwrap(TfLWire.journeyURL(from: fix, to: bushHouse, arriveBy: iso("2026-10-25T00:30:00Z"), appKey: nil))
        XCTAssertEqual(early.absoluteString, base + "?date=20261025&time=0130" + options)
    }

    // MARK: Failures (design §6.6, §10)

    func testErrorsFallBack() {
        // Every failure is nil with the code the log gets; the controller then has MapKit transit stand in.
        let cases: [(Int, String, String)] = [
            (429, TfLSamples.rateLimited, "http_429"),
            (420, TfLSamples.rateLimited, "http_420"),
            (300, TfLSamples.disambiguation, "http_300"),
            (500, TfLSamples.serverError, "http_500"),
            (503, "", "http_503"),
            (404, TfLSamples.serverError, "http_404"),
            (200, TfLSamples.noJourneys, "empty"),
            (200, #"{"lines": []}"#, "empty"),
            (200, "<html>maintenance</html>", "bad_json"),
            (200, "[]", "bad_json"),
            (200, "", "bad_json"),
        ]
        for (status, body, code) in cases {
            let reply = TfLWire.journeyAnswer(status: status, data: bytes(body), checkedAt: t("09:20"), arriveBy: t("09:55"))
            XCTAssertNil(reply.answer, "\(status) \(code)")
            XCTAssertEqual(reply.code, code, "\(status)")
        }
        // Only TfL's rate limit (429, or 420 in forum reports) keeps TfL quiet, for 60 s; a 300, a 5xx, an empty answer or a
        // network failure hands that one tick over to MapKit transit.
        XCTAssertEqual(TfLWire.backoff("http_429"), 60)
        XCTAssertEqual(TfLWire.backoff("http_420"), 60)
        XCTAssertEqual(TfLWire.backoff("http_429"), LeaveTiming.tflBackoff)
        for code in ["http_300", "http_500", "http_503", "http_404", "empty", "bad_json", "url_-1001", "timeout", "outside_london"] {
            XCTAssertNil(TfLWire.backoff(code), code)
        }
        // Network failures are codes only (never the error's text, which holds the URL).
        XCTAssertEqual(TfLWire.transportCode(URLError(.timedOut)), "url_-1001")
        XCTAssertEqual(TfLWire.transportCode(URLError(.notConnectedToInternet)), "url_-1009")
        XCTAssertEqual(TfLWire.transportCode(CancellationError()), "cancelled")
        XCTAssertEqual(TfLWire.transportCode(NSError(domain: "x", code: 7, userInfo: [NSLocalizedDescriptionKey: "https://api.tfl.gov.uk/..."])),
                       "url_other")
    }

    // MARK: The London box (design §6.5)

    func testLondonBox() throws {
        // Both ends inside the Greater London box (lat 51.28-51.70, lon -0.52-0.34, edges included), or no request at all:
        // TfL never gets a location outside London.
        XCTAssertNotNil(TfLWire.journeyURL(from: LeaveCoordinate(51.28, -0.52), to: LeaveCoordinate(51.70, 0.34), arriveBy: t("09:55"),
                                           appKey: nil))
        let cambridge = LeaveCoordinate(52.2053, 0.1218)
        let oxford = LeaveCoordinate(51.7520, -1.2577)
        for (from, to, name) in [(oxford, bushHouse, "his fix in Oxford"), (fix, cambridge, "the place in Cambridge"),
                                 (LeaveCoordinate(51.7010, -0.12), bushHouse, "just north"), (fix, LeaveCoordinate(51.5, 0.3410), "just east"),
                                 (LeaveCoordinate(51.2790, -0.12), bushHouse, "just south"), (fix, LeaveCoordinate(51.5, -0.5210), "just west")] {
            XCTAssertNil(TfLWire.journeyURL(from: from, to: to, arriveBy: t("09:55"), appKey: nil), name)
        }
        // One box: the planner's.
        for c in [fix, bushHouse, cambridge, oxford, LeaveCoordinate(51.28, -0.52), LeaveCoordinate(51.70, 0.34), LeaveCoordinate(51.71, 0)] {
            XCTAssertEqual(TfLWire.inLondonBox(c), LeavePlanner.inLondon(c), "\(c)")
        }
    }

    // MARK: What leave_tfl may hold (design §9)

    func testRequestLogFieldsCarryNoKeyOrPlace() throws {
        // The endpoint, the HTTP status, ms, counts, the alert flag, whether a key was sent and a failure code: never the
        // URL, which holds his rounded location, the event's place and the key.
        let a = try answer(TfLSamples.journeys26Oct)
        let ok = TfLWire.logFields(.journey, status: 200, ms: 640, answer: a, keyed: true)
        XCTAssertEqual(ok, ["endpoint": "journey", "status": 200, "ms": 640, "journeys": 4, "lines": 3, "alert": true, "keyed": true])
        let failed = TfLWire.logFields(.journey, status: 429, ms: 120, keyed: false, error: "http_429")
        XCTAssertEqual(failed, ["endpoint": "journey", "status": 429, "ms": 120, "keyed": false, "error": "http_429"])
        let offline = TfLWire.logFields(.journey, status: 0, ms: -5, keyed: false, error: "url_-1009")
        XCTAssertEqual(offline["ms"], 0)
        XCTAssertEqual(offline["error"], "url_-1009")
        // No alert on the line: false; two statuses of one line count as one line.
        XCTAssertEqual(TfLWire.logFields(.journey, status: 200, ms: 1, answer: try answer(TfLSamples.journeysDSTEnd), keyed: false)["alert"],
                       false)
        XCTAssertEqual(TfLWire.logFields(.journey, status: 200, ms: 1, answer: try answer(TfLSamples.partSuspended), keyed: false)["lines"],
                       1)
        // A code is a code: anything else (say, a URL passed by mistake) is logged as "other".
        let url = try XCTUnwrap(TfLWire.journeyURL(from: fix, to: bushHouse, arriveBy: t("09:55"), appKey: "synthetic0key"))
        XCTAssertEqual(TfLWire.logFields(.journey, status: 0, ms: 1, keyed: true, error: url.absoluteString)["error"], "other")
        let allowed: Set<String> = ["endpoint", "status", "ms", "journeys", "lines", "alert", "keyed", "error"]
        for fields in [ok, failed, offline] {
            XCTAssertTrue(Set(fields.keys).isSubset(of: allowed), "\(fields.keys)")
            let text = JSONValue.object(fields).encodedString()
            for secret in ["api.tfl.gov.uk", "app_key", "synthetic0key", "51.5", "-0.1", "King's Cross", "Piccadilly", "Bush"] {
                XCTAssertFalse(text.contains(secret), "\(secret) in \(text)")
            }
        }
    }
}
