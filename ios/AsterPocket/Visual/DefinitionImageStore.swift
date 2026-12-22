// "What is X" picture fetch (Build A A21; docs/BUILD_A_PLAN.md D10). Owner: L.
//
// APP-ONLY (Foundation). The pure rules are Lens/DefinitionImage.swift: title -> the Wikimedia REST
// summary URL on en.wikipedia.org, `thumbnail.source` only when https on {upload, thumb}.wikimedia.org (Patch
// M2 V1), never a logo / rendered SVG (V3). The
// image itself goes through Visual/LensImageStore (LensImagePolicy: ephemeral session, no cookies,
// <= 1 MB, <= 160 px, JPEG <= 16 KB, per-turn cache). The whole path waits at most
// `DefinitionImage.cardWait` (1 s) and never blocks speech: the card goes without the picture.
// Logs: `definition_image {ok, stage, ms}`; never the title or a URL.
// Caller: the show_card path (ConversationController+ToolDelegate.prepareVisual, owner Q) when
// `DefinitionImage.wanted(...)`.

import Foundation

final class DefinitionImageStore: @unchecked Sendable {
    static let shared = DefinitionImageStore()

    private let session: URLSession
    private let images: LensImageStore
    private let log: ProbeLog
    private let lock = NSLock()
    /// Summary answers per title key for the current and previous turn (nil = no picture).
    private var thumbnails: [String: (url: String?, turn: Int)] = [:]

    init(images: LensImageStore = .shared, log: ProbeLog = .shared, protocolClasses: [AnyClass]? = nil) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = DefinitionImage.summaryTimeout
        config.timeoutIntervalForResource = DefinitionImage.summaryTimeout
        config.waitsForConnectivity = false
        if let protocolClasses { config.protocolClasses = protocolClasses }
        session = URLSession(configuration: config)
        self.images = images
        self.log = log
    }

    /// The picture for an article title, waiting at most `wait` seconds in total; nil = no picture.
    func ref(title: String, turn: Int, wait: Double = DefinitionImage.cardWait) async -> LensImageRef? {
        guard let summaryURL = DefinitionImage.summaryURL(title: title) else {
            log.log("definition_image", data: ["ok": false, "stage": "title"])
            return nil
        }
        let started = Date()
        let key = summaryURL.absoluteString
        prune(turn: turn)
        let thumb: String?
        var stage = "summary"
        if let cached = cachedThumbnail(key) {
            thumb = cached
        } else {
            let fetched = await fetchThumbnail(summaryURL, wait: wait)
            thumb = fetched.thumb
            // Patch M2 V1/V6: a summary that HAS a thumbnail the rules refused is `thumb_refused` (the host change
            // of audit-images F1 hid behind `stage:"summary"`).
            if fetched.thumb == nil, fetched.hadSource { stage = "thumb_refused" }
            store(key, thumb, turn: turn)
        }
        guard let thumb else {
            log.log("definition_image", data: ["ok": false, "stage": .string(stage),
                                               "ms": .double(Date().timeIntervalSince(started) * 1000)])
            return nil
        }
        let remaining = max(0, wait - Date().timeIntervalSince(started))
        // Patch M2 review: definition pictures get the same pixel rules as "show me…" pictures (no flat artwork,
        // emblems, banners or tiny images on the fact card).
        let ref = await images.ref(for: thumb, turn: turn, wait: remaining, sanity: true)
        var data: [String: JSONValue] = ["ok": .bool(ref != nil), "stage": "image",
                                         "ms": .double(Date().timeIntervalSince(started) * 1000)]
        if ref == nil, let rule = images.sanityRefusal(for: thumb) {
            data["stage"] = "pixels"
            data["rule"] = .string(rule)
        }
        log.log("definition_image", data: data)
        return ref
    }

    // MARK: Private

    private func fetchThumbnail(_ url: URL, wait: Double) async -> (thumb: String?, hadSource: Bool) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: min(DefinitionImage.summaryTimeout, max(0.1, wait)))
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.host?.lowercased() == DefinitionImage.summaryHost,
              data.count <= DefinitionImage.maxSummaryBytes else { return (nil, false) }
        WikiContractLog.shared.note(summary: data, log: log)
        return (DefinitionImage.thumbnail(fromSummary: data), DefinitionImage.summaryThumbnailSource(data) != nil)
    }

    /// `nil` = not asked yet; `.some(nil)` = asked, no picture.
    private func cachedThumbnail(_ key: String) -> String?? {
        lock.lock(); defer { lock.unlock() }
        guard let hit = thumbnails[key] else { return nil }
        return .some(hit.url)
    }

    private func store(_ key: String, _ url: String?, turn: Int) {
        lock.lock(); defer { lock.unlock() }
        thumbnails[key] = (url, turn)
    }

    private func prune(turn: Int) {
        lock.lock(); defer { lock.unlock() }
        thumbnails = thumbnails.filter { $0.value.turn >= turn - 1 }
    }
}
