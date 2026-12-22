// Patch M5 web pages and feeds (docs/memory-import-m5/SPEC.md rev 2 §3.4). Owner P5. App-only (URLSession).
//
// - The phone fetches a URL only when nothing else arrived with the share (no PDF, image or preprocessed page text):
//   https only, <= 2 MB, 6 s, NO cookies (ephemeral session, no cookie storage, no cache), <= 3 redirects, all https.
//   The server never fetches a URL.
// - `webcal:` / `.ics` links: "Import now" fetches the feed once over https and imports a snapshot (`ICalParser`).
// - A fetched page is turned into text; `ImportLoginDetector` decides `needsSignIn` (no read is sent).
// Logs: counts, codes, sizes and ms only; never a URL, host or title.

import Foundation

enum ImportWebText {
    static let maxBytes = 2 * 1024 * 1024
    static let timeoutSeconds: TimeInterval = 6
    static let maxRedirects = 3

    struct Fetched: Sendable {
        var data: Data
        var mime: String?
        var isCalendar: Bool
    }

    enum FetchError: Error, Equatable { case notHTTPS, tooLarge, status(Int), redirects, transport }

    /// One GET with the rules above.
    static func fetch(_ url: URL) async throws -> Fetched {
        guard url.scheme?.lowercased() == "https", url.host?.isEmpty == false else { throw FetchError.notHTTPS }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds
        let guardian = RedirectGuard(limit: maxRedirects)
        let session = URLSession(configuration: config, delegate: guardian, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSeconds)
        request.httpShouldHandleCookies = false
        request.setValue("text/html, text/calendar, text/plain;q=0.9, */*;q=0.5", forHTTPHeaderField: "Accept")
        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            throw guardian.refused ? FetchError.redirects : FetchError.transport
        }
        guard let http = response as? HTTPURLResponse else { throw FetchError.transport }
        guard http.url?.scheme?.lowercased() == "https" else { throw FetchError.notHTTPS }
        guard (200..<300).contains(http.statusCode) else { throw FetchError.status(http.statusCode) }
        if http.expectedContentLength > Int64(maxBytes) { throw FetchError.tooLarge }
        var data = Data()
        data.reserveCapacity(min(maxBytes, max(0, Int(http.expectedContentLength))))
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes { throw FetchError.tooLarge }
            }
        } catch let error as FetchError {
            throw error
        } catch {
            throw FetchError.transport
        }
        let mime = http.mimeType?.lowercased()
        let isCalendar = mime == "text/calendar" || url.path.lowercased().hasSuffix(".ics")
            || String(decoding: data.prefix(64), as: UTF8.self).uppercased().contains("BEGIN:VCALENDAR")
        return Fetched(data: data, mime: mime, isCalendar: isCalendar)
    }

    /// Page text from HTML: title, visible text (scripts and styles dropped), whether a password field exists.
    static func pageText(_ data: Data) -> (title: String?, text: String, hasPassword: Bool) {
        let html = String(decoding: data, as: UTF8.self)
        let lower = html.lowercased()
        let hasPassword = lower.range(of: #"<input[^>]*type\s*=\s*["']?password"#, options: .regularExpression) != nil
        var title: String?
        // Crash fix (24 Oct): the title's ends are found in `html` itself (case-insensitively) and used as `html`'s own
        // indices. Counted in `lower` they were not: a lowercase can hold more characters ("Ⓜ" + ZWJ + emoji is one
        // character, but its lowercase "ⓜ" is not an emoji and splits off), so the end ran past the page and trapped.
        if let open = html.range(of: "<title", options: .caseInsensitive),
           let close = html.range(of: "</title>", options: .caseInsensitive, range: open.upperBound..<html.endIndex),
           let gt = html.range(of: ">", range: open.upperBound..<close.lowerBound) {
            title = decodeEntities(String(html[gt.upperBound..<close.lowerBound])).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var text = html
        for pattern in [#"(?is)<script.*?</script>"#, #"(?is)<style.*?</style>"#, #"(?is)<head.*?</head>"#] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: #"(?i)<(br|/p|/div|/tr|/li|/h[1-6])[^>]*>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)</t[dh]>"#, with: " \t ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        text = decodeEntities(text)
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ") }
            .filter { !$0.isEmpty }
        return (title, String(lines.joined(separator: "\n").prefix(MemoryLimits.docTextChars)), hasPassword)
    }

    static func decodeEntities(_ text: String) -> String {
        var out = text
        for (entity, value) in [("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"),
                                ("&apos;", "'"), ("&ndash;", "-"), ("&mdash;", "-")] {
            out = out.replacingOccurrences(of: entity, with: value)
        }
        return out
    }
}

/// Refuses a 4th redirect and any redirect that leaves https.
private final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var count = 0
    private var _refused = false

    init(limit: Int) { self.limit = limit }

    var refused: Bool { lock.withLock { _refused } }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let allow: Bool = lock.withLock {
            count += 1
            let ok = count <= limit && request.url?.scheme?.lowercased() == "https"
            if !ok { _refused = true }
            return ok
        }
        var next = request
        next.httpShouldHandleCookies = false
        completionHandler(allow ? next : nil)
    }
}
