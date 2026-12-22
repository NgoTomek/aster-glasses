// Wave 2 leave-now L13 (docs/wave2/leave-now-design.md §6.5, §6.6, §6.11, §9, §10, Appendix A, D2, D12; critique A5, F1):
// TfL's Journey Planner on the wire, pure.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). TfLClient (LeaveNow/, app-only) makes the GET; what it sends
// and how it reads the answer live here, so they are tested hostless with synthetic fixtures:
// - `journeyURL`: GET /Journey/JourneyResults/{origin}/to/{place} with the London date and time to arrive by,
//   timeIs=Arriving, journeyPreference=LeastTime, the modes, walkingSpeed=Average, and app_key only when a key is set
//   (TfL's portal: app_id is no longer needed). His location is rounded to 3 decimals (about 100 m) here as well as in the
//   controller: it is all TfL ever gets of where he is (design D2). The place is the event's, at full precision, with the
//   arrive-by time (critique A5). Both ends must lie in the Greater London box, or there is no request at all.
// - `journeyAnswer`: the journeys (legs, modes, lines, stops, directions, London-local times) and the line statuses that
//   come with them (`lines[].lineStatuses`), or nil with the code the probe log gets ("http_429", "empty", "bad_json").
// - `londonTime`: TfL's times carry no zone; they are Europe/London wall times. On the night the clocks go back (Sun
//   25 Oct 2026) 01:00-01:59 happens twice: a journey's arrival is taken nearest the arrive-by time asked for, its start
//   nearest the arrival less its duration, and each leg nearest where the previous one ended.
// - `severity` (alert, information, good: the classes LeavePushPolicy and LeaveContext use), `backoff` (60 s after a 429
//   or 420; the controller keeps it and has MapKit transit stand in), `appKey` (the optional free key, checked before it is
//   sent) and `logFields`: all `leave_tfl` may hold (the endpoint, the HTTP status, ms, counts, the alert flag, whether a
//   key went, a failure code). Never the URL: it holds his rounded location, the event's place and the key.
//
// Arrivals and ArrivalDepartures (platforms, P1b behind flagLeavePlatform) and the /Line/{ids}/Status poll (L15) come
// later. The field shapes follow the anonymous public-landmark sample of 24 Oct 2026 (Appendix A); nothing here is
// hardware-verified (LN-H8 checks TfL from his phone).

import Foundation

/// TfL's journeys for one trip, with the line statuses that came with them: what the wire makes of a journey answer and
/// what the controller takes (L10 declared it beside the source protocols; it lives with the wire that builds it).
struct LeaveTfLJourneys: Equatable, Sendable {
    var journeys: [TransitJourney]
    var statuses: [LineStatus]
    /// TfL's `recommendedMaxAgeMinutes`, in seconds.
    var maxAge: Double?
}

enum TfLWire {
    static let host = "api.tfl.gov.uk"
    /// Design §6.5: every mode a trip in London may ride, and walking, in TfL's spelling.
    static let modes = ["tube", "elizabeth-line", "overground", "dlr", "bus", "national-rail", "walking"]
    /// TfL's times are London wall times.
    static let london = TimeZone(identifier: "Europe/London") ?? TimeZone(secondsFromGMT: 0)!
    /// The place goes at full precision: 6 decimals is about 0.1 m.
    static let placeDecimals = 6

    /// What `leave_tfl.endpoint` names (design §9). Only the journey is requested so far.
    enum Endpoint: String, Sendable {
        case journey, status, arrivals, arrdep
    }

    /// Design §6.6: how a line's status is drawn. Alert: with the warning glyph, never dropped. Information: without it.
    /// Good: no status row (critique C1).
    enum Severity: String, Equatable, Sendable {
        case alert, info, good
    }

    // MARK: The request (design §6.5, D2; critique A5)

    /// Inside the Greater London box TfL plans within (LeavePlanner's box: one box for both).
    static func inLondonBox(_ c: LeaveCoordinate) -> Bool {
        LeavePlanner.inLondon(c)
    }

    /// The journey request, or nil when either end lies outside the London box. `origin` is rounded to 3 decimals whatever
    /// the caller passes; `appKey` goes as app_key only when `appKey(_:)` accepts it.
    static func journeyURL(from origin: LeaveCoordinate, to place: LeaveCoordinate, arriveBy: Date, appKey key: String?) -> URL? {
        let from = origin.rounded(LeaveTiming.originDecimals)
        guard inLondonBox(from), inLondonBox(place) else { return nil }
        let wall = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: arriveBy)
        guard let year = wall.year, let month = wall.month, let day = wall.day, let hour = wall.hour, let minute = wall.minute
        else { return nil }
        var c = URLComponents()
        c.scheme = "https"
        c.host = host
        c.path = "/Journey/JourneyResults/\(pair(from, decimals: LeaveTiming.originDecimals))/to/\(pair(place, decimals: placeDecimals))"
        var items = [URLQueryItem(name: "date", value: String(format: "%04d%02d%02d", year, month, day)),
                     URLQueryItem(name: "time", value: String(format: "%02d%02d", hour, minute)),
                     URLQueryItem(name: "timeIs", value: "Arriving"),
                     URLQueryItem(name: "journeyPreference", value: "LeastTime"),
                     URLQueryItem(name: "mode", value: modes.joined(separator: ",")),
                     URLQueryItem(name: "walkingSpeed", value: "Average")]
        if let key = appKey(key) { items.append(URLQueryItem(name: "app_key", value: key)) }
        c.queryItems = items
        return c.url
    }

    /// The optional free key as pasted (Developer › Leave-now, L11), trimmed: 8 to 64 ASCII letters and digits (TfL portal
    /// keys are 32 hex characters), else nil, and nothing is sent.
    static func appKey(_ raw: String?) -> String? {
        guard let key = raw?.trimmingCharacters(in: .whitespacesAndNewlines), (8...64).contains(key.unicodeScalars.count),
              key.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.alphanumerics.contains($0) }) else { return nil }
        return key
    }

    /// "51.529,-0.125": both values at `decimals` places, never "-0.000".
    static func pair(_ c: LeaveCoordinate, decimals: Int) -> String {
        number(c.latitude, decimals) + "," + number(c.longitude, decimals)
    }

    private static func number(_ x: Double, _ decimals: Int) -> String {
        let scale = pow(10, Double(decimals))
        let value = (x * scale).rounded() / scale + 0   // + 0 turns -0.0 into 0.0
        return String(format: "%.\(decimals)f", value)
    }

    // MARK: The answer (Appendix A)

    /// The journeys and their lines' statuses in a 2xx answer, or nil with the code the log gets: "http_<status>" (300 is
    /// TfL's "did you mean" list, 429 and 420 its rate limit), "bad_json", or "empty" (no journey that can be read). A
    /// walk-only journey is an answer: the planner rides nothing, so MapKit walking decides. `arriveBy` is the time the
    /// request asked for (it settles the clock-change hour).
    static func journeyAnswer(status: Int, data: Data, checkedAt: Date, arriveBy: Date) -> (answer: LeaveTfLJourneys?, code: String?) {
        guard (200..<300).contains(status) else { return (nil, "http_\(status)") }
        guard let root = JSONValue.decode(data), root.objectValue != nil else { return (nil, "bad_json") }
        let journeys = (root["journeys"]?.arrayValue ?? []).compactMap { journey($0, arriveBy: arriveBy) }
        guard !journeys.isEmpty else { return (nil, "empty") }
        let maxAge = double(root["recommendedMaxAgeMinutes"]).map { $0 * 60 }
        return (LeaveTfLJourneys(journeys: journeys, statuses: statuses(root["lines"], checkedAt: checkedAt), maxAge: maxAge), nil)
    }

    /// One journey, or nil when its times cannot be read or it has no legs.
    private static func journey(_ v: JSONValue, arriveBy: Date) -> TransitJourney? {
        guard let arriveText = v["arrivalDateTime"]?.stringValue, let startText = v["startDateTime"]?.stringValue,
              let arrive = londonTime(arriveText, near: arriveBy) else { return nil }
        let minutes = double(v["duration"]) ?? 0
        guard let start = londonTime(startText, near: arrive.addingTimeInterval(-minutes * 60)), start <= arrive else { return nil }
        var legs: [TransitLeg] = []
        var at = start
        for value in v["legs"]?.arrayValue ?? [] {
            let next = leg(value, near: at)
            legs.append(next)
            at = (next.departAt ?? at).addingTimeInterval(next.durationSeconds)
        }
        return legs.isEmpty ? nil : TransitJourney(startAt: start, arriveAt: arrive, legs: legs)
    }

    /// One leg: the mode, the line (none for walking), its time, where it starts (the stop, its NaPTAN id when TfL gives one,
    /// a bus stop's letter) and the line's directions (for matching a platform later).
    private static func leg(_ v: JSONValue, near reference: Date) -> TransitLeg {
        let mode = TransitMode(tflId: v["mode"]?["id"]?.stringValue ?? "")
        let option = v["routeOptions"]?.arrayValue?.first
        let rides = mode != .walking
        let point = v["departurePoint"]
        let departs = v["departureTime"]?.stringValue ?? v["scheduledDepartureTime"]?.stringValue
        return TransitLeg(mode: mode,
                          lineId: rides ? text(option?["lineIdentifier"]?["id"])?.lowercased() : nil,
                          lineName: rides ? (text(option?["name"]) ?? text(option?["lineIdentifier"]?["name"])) : nil,
                          durationSeconds: (double(v["duration"]) ?? 0) * 60,
                          departAt: departs.flatMap { londonTime($0, near: reference) },
                          fromName: text(point?["commonName"]),
                          fromNaptan: text(point?["naptanId"]),
                          fromPlatform: text(point?["platformName"]),
                          directions: (option?["directions"]?.arrayValue ?? []).compactMap { text($0) })
    }

    /// `lines[].lineStatuses`: one status per entry, in TfL's order, once each (a line may have two at a time, say part
    /// suspended and good service; the card shows the worse). Line ids in lower case, as the legs have them.
    private static func statuses(_ lines: JSONValue?, checkedAt: Date) -> [LineStatus] {
        var out: [LineStatus] = []
        for line in lines?.arrayValue ?? [] {
            guard let id = text(line["id"])?.lowercased() else { continue }
            let name = text(line["name"]) ?? id
            let mode = TransitMode(tflId: line["modeName"]?.stringValue ?? "")
            for entry in line["lineStatuses"]?.arrayValue ?? [] {
                guard let severity = entry["statusSeverity"]?.intValue else { continue }
                let status = LineStatus(lineId: id, lineName: name, mode: mode, severity: severity,
                                        description: entry["statusSeverityDescription"]?.stringValue ?? "", checkedAt: checkedAt)
                if !out.contains(status) { out.append(status) }
            }
        }
        return out
    }

    private static func text(_ v: JSONValue?) -> String? {
        guard let s = v?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    private static func double(_ v: JSONValue?) -> Double? {
        switch v {
        case .int(let i)?: return Double(i)
        case .double(let d)?: return d
        default: return nil
        }
    }

    // MARK: London wall times (design §10: the UK clock change)

    private static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = london
        return c
    }

    /// "2026-10-26T09:28:00" (no zone; a trailing "Z" means UTC) as an instant. In the hour that happens twice when the
    /// clocks go back, the instant nearest `reference` (the earlier one on a tie, or without a reference). nil when it is not
    /// such a time.
    static func londonTime(_ text: String, near reference: Date? = nil) -> Date? {
        var body = Substring(text)
        let utc = body.hasSuffix("Z")
        if utc { body = body.dropLast() }
        let parts = body.split(separator: "T", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let day = parts[0].split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
        let clock = parts[1].split(separator: ":", omittingEmptySubsequences: false)
        guard day.count == 3, clock.count == 3, let year = day[0], let month = day[1], let date = day[2],
              let hour = Int(clock[0]), let minute = Int(clock[1]),
              let second = Int(clock[2].split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)[0]),
              (1...12).contains(month), (1...31).contains(date), (0...23).contains(hour), (0...59).contains(minute),
              (0...60).contains(second) else { return nil }
        var cal = calendar
        if utc { cal.timeZone = TimeZone(secondsFromGMT: 0)! }
        let wall = DateComponents(year: year, month: month, day: date, hour: hour, minute: minute, second: second)
        guard let first = cal.date(from: wall) else { return nil }
        let candidates = [first.addingTimeInterval(-3600), first, first.addingTimeInterval(3600)].filter { instant in
            let back = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: instant)
            return back.year == year && back.month == month && back.day == date && back.hour == hour && back.minute == minute
                && back.second == second
        }
        // A wall time the clocks skip (spring forward) has no instant of its own: the calendar's stands in.
        guard let earliest = candidates.first else { return first }
        guard let reference, candidates.count > 1 else { return earliest }
        return candidates.min { abs($0.timeIntervalSince(reference)) < abs($1.timeIntervalSince(reference)) } ?? earliest
    }

    // MARK: Failures (design §6.6)

    /// Seconds without TfL after this failure: 60 after its rate limit (429, or 420 in forum reports); nil otherwise (a 300,
    /// a 5xx, an empty answer or a network failure hands only that tick to MapKit transit).
    static func backoff(_ code: String) -> Double? {
        code == "http_429" || code == "http_420" ? LeaveTiming.tflBackoff : nil
    }

    /// A network failure as a code ("url_-1001"), never its text (which holds the URL).
    static func transportCode(_ error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let e = error as? URLError { return "url_\(e.code.rawValue)" }
        return "url_other"
    }

    // MARK: The log (design §9)

    /// What `leave_tfl` holds: the endpoint, the HTTP status (0 without a response), ms, the journeys and lines in the answer,
    /// whether a line is on an alert, whether a key was sent, and a failure code (anything that is not a short code is
    /// "other"). Never the URL, the key, a coordinate, a stop or a line name.
    static func logFields(_ endpoint: Endpoint, status: Int, ms: Int, answer: LeaveTfLJourneys? = nil, keyed: Bool,
                          error: String? = nil) -> [String: JSONValue] {
        var data: [String: JSONValue] = ["endpoint": .string(endpoint.rawValue), "status": .int(status), "ms": .int(max(0, ms)),
                                         "keyed": .bool(keyed)]
        if let answer {
            data["journeys"] = .int(answer.journeys.count)
            data["lines"] = .int(Set(answer.statuses.map(\.lineId)).count)
            data["alert"] = .bool(answer.statuses.contains { severity($0.severity) == .alert })
        }
        if let error { data["error"] = .string(isCode(error) ? error : "other") }
        return data
    }

    /// "http_429", "url_-1001", "empty": lower-case letters, digits, "_" and "-", 24 characters at most.
    private static func isCode(_ s: String) -> Bool {
        (1...24).contains(s.count) && s.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-" }
    }

    // MARK: Severities (design §6.6, `/Line/Meta/Severity`)

    /// Alert 1-7, 9, 11, 15-17, 20 (LeavePushPolicy's set); good 10 and 18 (LeaveContext's); information 0, 8, 12-14, 19 and
    /// any code TfL adds later.
    static func severity(_ code: Int) -> Severity {
        if LeavePushPolicy.alertSeverities.contains(code) { return .alert }
        if LeaveContext.goodSeverities.contains(code) { return .good }
        return .info
    }
}
