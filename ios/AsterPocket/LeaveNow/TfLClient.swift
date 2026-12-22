// Wave 2 leave-now L13 (docs/wave2/leave-now-design.md §6.5, §6.6, §6.11, §7.2, §9, D2, D12; plan L13): TfL's Journey
// Planner, phone-direct and anonymous. App-only (URLSession, and the optional key's Keychain read).
//
// - One GET per journey request, built by TfLWire: his location rounded to 3 decimals (about 100 m), the event's place, the
//   London date and time to arrive by. Straight from the phone, never through aster-api, which never sees a coordinate
//   (design D2). Both ends must lie in the Greater London box, or nothing is sent.
// - An ephemeral session: 4 s for the request and the whole load, no cookies, no URL cache, no credential store, no waiting
//   for a network.
// - Anonymous by default (TfL allows 50 requests a minute); with a key in the Keychain (TfLKeyStore, from Developer ›
//   Leave-now in L11) it goes as app_key. The URL holds the key, his rounded location and the place, so it is never logged
//   or printed: leave_tfl gets TfLWire.logFields only (the endpoint, the HTTP status, ms, counts, the alert flag, whether a
//   key went, a failure code).
// - Failures come back as codes ("http_429", "empty", "url_-1001"); the controller keeps the 60 s back-off after a 429 or
//   420 (TfLWire.backoff) and has MapKit transit stand in. The answer is parsed off the main actor.
// - Line-status polling (GET /Line/{ids}/Status every 2 min in the active window) is L15 (P1): until then the journey's own
//   lines[].lineStatuses are the status, and `statuses(lineIds:)` sends nothing. Arrivals and ArrivalDepartures (platforms)
//   wait for P1b (flagLeavePlatform).
// Not wired into AppModel yet (L11 passes it to LeaveNowController). Nothing here is hardware-verified (LN-H8: TfL from his
// phone, the anonymous 429 rate).

import Foundation

@MainActor
final class TfLClient: LeaveTfLFetching {
    private let session: URLSession
    private let appKey: @MainActor () -> String?
    private let log: ProbeLog

    /// `protocolClasses` lets the host tests stub the network (URLProtocol); nil in the app. `appKey` reads the optional key
    /// (the Keychain's), once per request.
    init(protocolClasses: [AnyClass]? = nil, appKey: @escaping @MainActor () -> String? = { TfLKeyStore().load() },
         log: ProbeLog = .shared) {
        session = URLSession(configuration: Self.configuration(protocolClasses: protocolClasses))
        self.appKey = appKey
        self.log = log
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// Design §7.2: ephemeral, 4 s, no cookies, no URL cache, no credential store, no waiting for connectivity.
    static func configuration(protocolClasses: [AnyClass]? = nil) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = LeaveTiming.tflTimeout
        config.timeoutIntervalForResource = LeaveTiming.tflTimeout
        config.waitsForConnectivity = false
        if let protocolClasses { config.protocolClasses = protocolClasses }
        return config
    }

    // MARK: LeaveTfLFetching

    func journeys(from origin: LeaveCoordinate, to place: LeaveCoordinate, arriveBy: Date) async -> LeaveFetch<LeaveTfLJourneys> {
        let key = TfLWire.appKey(appKey())
        let keyed = key != nil
        guard let url = TfLWire.journeyURL(from: origin, to: place, arriveBy: arriveBy, appKey: key) else {
            log.log("leave_tfl", data: TfLWire.logFields(.journey, status: 0, ms: 0, keyed: keyed, error: "outside_london"))
            return .failed("outside_london")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: LeaveTiming.tflTimeout)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let started = Date()
        let status: Int
        let body: Data
        do {
            let (data, response) = try await session.data(for: request)
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            body = data
        } catch {
            let code = TfLWire.transportCode(error)
            log.log("leave_tfl", data: TfLWire.logFields(.journey, status: 0, ms: Self.ms(since: started), keyed: keyed, error: code))
            return .failed(code)
        }
        let checkedAt = Date()
        let reply = await Task.detached(priority: .utility) {
            TfLWire.journeyAnswer(status: status, data: body, checkedAt: checkedAt, arriveBy: arriveBy)
        }.value
        log.log("leave_tfl", data: TfLWire.logFields(.journey, status: status, ms: Self.ms(since: started), answer: reply.answer,
                                                     keyed: keyed, error: reply.code))
        guard let answer = reply.answer else { return .failed(reply.code ?? "empty") }
        return .ok(answer)
    }

    /// L15 (P1) polls /Line/{ids}/Status; until then nothing is sent and the journey's own statuses stand.
    func statuses(lineIds: [String]) async -> LeaveFetch<[LineStatus]> {
        .failed("unsupported")
    }

    private static func ms(since start: Date) -> Int {
        max(0, Int(Date().timeIntervalSince(start) * 1000))
    }
}
