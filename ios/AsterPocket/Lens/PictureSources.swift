// "Show me…" pictures: the tool contract, where a picture may come from, and how big it is on the
// lens (Patch A2 X2; PATCH_A2_PLAN P1-P3, D-X2-1; AGENTS.md "Show me… images", founder 1 Oct night).
// Owner: X2.
//
// PURE FILE plus one fetcher (Foundation only; compiled into AsterPocketTests, like
// LensImagePolicy's `LensImageFetcher`, so the hostless tests can drive it with a stub URLProtocol).
// The per-conversation picture set, the RAM image store and the lens bitmap live app-side in
// Visual/PictureLookup.swift.
//
// Rules (D-X2-1: found on the phone, no backend image function):
// - The model never gives a URL. It gives `query` (the wearer's words) and, for a thing, place,
//   animal or person, `wiki_title` (an English Wikipedia article title).
// - Things / places / animals / people: the Wikimedia REST summary for `wiki_title`, then
//   `en.wikipedia.org/w/rest.php/v1/search/page?q=<query>&limit=3` for alternates. Images only from
//   https://upload.wikimedia.org (thumb path resized to a standard 330 px bucket, never above 640).
// - Products / shop items (no `wiki_title`): the existing quick search route ("<query> photo"). Its
//   `image` or a source's image when present; otherwise the TOP source page is fetched (https,
//   LensImagePolicy.allowedURL, <= 512 KB, text/html, no cookies, ephemeral session, 3 s) and its
//   `og:image` / `twitter:image` meta tag (bounded scan of meta tags only) is used. The page itself
//   declares that image, so its host may be the page's CDN; it must pass the same URL rules.
// - Every image then goes through LensImageFetcher (https, <= 1 MB, image/*, ImageIO thumbnail):
//   <= 360 px / JPEG <= 40 KB, or 160 px / 16 KB after two failed picture sends.
// - Up to 3 pictures per ask. Provenance: "Wikipedia" or the page's registrable domain. Logs carry
//   domains only, never a URL or the query text.
// - Patch M1 (hardware log 2 Oct 03:24): `PictureDiscovery` replaces the order above. Wikimedia first (REST
//   summary, Wikipedia search WITH lead images via the action API's pageimages, Commons file search), the
//   quick search started in parallel and used only when Wikimedia has nothing, every source page tried for
//   og:image / twitter:image except sites that never expose one, all under deadlines (2 s Wikimedia, 3.5 s
//   quick, 2.5 s image fetches, 6 s overall), and a miss says "Couldn't find a picture." The rest.php
//   search (`wikiSearchURL` / `searchCandidates`) is no longer called (its 60 px thumbnails were the weak
//   link); it stays for its tests.
// - Patch M2 (hardware audit 2 Oct, audit-images F1-F8):
//   V1 Wikimedia images come from upload.wikimedia.org OR thumb.wikimedia.org (the API's current host), the URL
//      kept as given (utm_* query too), thumb widths snapped to 330 / 500 / 960;
//   V2 never the og:image of a home page (empty path, "/", a locale root like /en or /en-gb/, index.*): a home
//      page's picture is the site's logo (wikipedia.org's is the Wikipedia globe);
//   V3 logos, icons, crests, flags, placeholders and rendered SVGs are refused by URL (`LensImagePolicy.logoSuspect`)
//      and by pixels after decode (`PictureSanity`); a page picture is captioned with the page's og:title /
//      <title>, never the wearer's words;
//   V4 the whole ask has 5 s (`PictureDiscovery.totalBudget`) and a miss says "No picture for that." with
//      `retry:false`;
//   V6 a page is read only up to `</head>` (<= 256 KB, streamed) with a Safari User-Agent and Accept-Language.
// Nothing here is hardware-verified: picture size, send time and rendering are [HW] (CHART_SPEC C1).

import Foundation

// MARK: - Tool contract (P1)

enum PictureAction: String, Sendable, Equatable, CaseIterable {
    case show, next, again
}

/// `show_image` arguments as the phone accepts them (schema lengths are advice; this is the authority).
struct PictureRequest: Equatable, Sendable {
    var action: PictureAction
    /// show: what to picture, in the wearer's words (cleaned, <= 120 characters).
    var query: String?
    /// show: an English Wikipedia article title (<= 80, a usable title), else nil.
    var wikiTitle: String?

    static let maxQuery = 120
    static let maxWikiTitle = DefinitionImage.maxTitleCharacters

    /// nil = invalid arguments (unknown action, or `show` with nothing to picture).
    static func parse(_ arguments: String) -> PictureRequest? {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any],
              let raw = obj["action"] as? String, let action = PictureAction(rawValue: raw) else { return nil }
        let query = (obj["query"] as? String).flatMap { clean($0, limit: maxQuery) }
        var title = (obj["wiki_title"] as? String).flatMap { clean($0, limit: maxWikiTitle + 1) }
        if let t = title, t.count > maxWikiTitle || DefinitionImage.summaryURL(title: t) == nil { title = nil }
        if action == .show, query == nil, title == nil { return nil }
        return PictureRequest(action: action, query: action == .show ? (query ?? title) : nil,
                              wikiTitle: action == .show ? title : nil)
    }

    /// Control characters out, whitespace collapsed, cut at a word boundary to `limit`; nil when empty.
    static func clean(_ raw: String, limit: Int) -> String? {
        let scalars = raw.unicodeScalars.map { ($0.value < 0x20 || (0x7F...0x9F).contains($0.value)) ? " " : $0 }
        let text = String(String.UnicodeScalarView(scalars)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty else { return nil }
        return text.count <= limit ? text : LensText.cutAtWord(text, limit: limit).text
    }
}

/// `show_image` tool output (phone -> model).
enum PictureToolOutput {
    enum Reason: String, Sendable { case notFound = "not_found", lensOff = "lens_off", failed }

    static func shown(index: Int, of: Int, caption: String, source: String) -> JSONValue {
        ["shown": true, "index": .int(index), "of": .int(of), "caption": .string(caption), "source": .string(source)]
    }

    static func notShown(_ reason: Reason) -> JSONValue {
        guard reason == .notFound else { return ["shown": false, "reason": .string(reason.rawValue)] }
        // Patch M1: fail fast and say so (the hardware log's picture asks ended in silence after 5-8 s).
        // Patch M2 V4 (I-V4; audit-images F5: the model retried show_image silently and the wearer heard
        // "No image is available" 28 s after asking): `retry:false` and one short line. The ToolRouter
        // forwards this payload unchanged.
        return ["shown": false, "reason": .string(reason.rawValue), "retry": false, "say": .string(notFoundLine)]
    }

    /// Spoken when no picture was found (then at most one sentence describing it).
    static let notFoundLine = "No picture for that."
}

/// Whether a picture is worth looking up for the lens state: not while the wearer hid the lens, cards
/// are off, or the display is lost (a dismissed / idle / starting lens comes back for a card).
enum PictureLensGate {
    static func mayTry(_ availability: LensAvailability) -> Bool {
        switch availability {
        case .hidden, .lost, .cardsOff: return false
        case .idle, .starting, .available, .dismissed: return true
        }
    }
}

// MARK: - Candidates (P2)

/// Where one picture is: an image URL already, or a page whose og:image must be read first.
enum PictureLocator: Equatable, Sendable {
    case image(String)
    case page(String)
}

/// One picture the phone may fetch for an ask.
struct PictureCandidate: Equatable, Sendable {
    let locator: PictureLocator
    /// One line under the picture (<= `PictureSources.captionLimit`).
    let caption: String
    /// "Wikipedia" or the page's registrable domain (the source line).
    let source: String
}

enum PictureSources {
    static let wikipediaHost = DefinitionImage.summaryHost
    static let wikimediaHost = DefinitionImage.imageHost
    static let maxPictures = 3
    /// Standard Wikimedia thumbnail bucket used for search alternates (their thumbnails are 60 px).
    /// Patch M3: 500 (was 330), the standard bucket that yields the 480 px picture on the long side for a
    /// landscape photo (a portrait one arrives taller and is scaled down to 480).
    static let wikiThumbWidth = 500
    static let wikiThumbMaxWidth = 640
    static let maxJSONBytes = 64_000
    /// Patch M2 V6: only the page's `<head>` is read: streamed and stopped at `</head` or this many bytes
    /// (ticketmaster.co.uk's home page is 518 KB with `</head>` at 70 KB; the old all-or-nothing 512 KB read
    /// refused it as too large).
    static let maxPageBytes = 256_000
    static let fetchTimeout: Double = 3
    /// The meta-tag scan stops after this many characters of HTML and this many tags.
    static let maxScanCharacters = 256_000
    static let maxMetaTags = 300
    /// Caption: one body line under the picture.
    static let captionLimit = LensBudget.line
    static let wikipediaSource = "Wikipedia"

    enum Route: Equatable, Sendable {
        /// A Wikipedia article title was given: Wikimedia first, the shop path if it finds nothing.
        case wikipedia(title: String)
        /// No title: a product or shop item; Wikipedia search by query if the shop path finds nothing.
        case product
    }

    static func route(_ request: PictureRequest) -> Route {
        if let t = request.wikiTitle { return .wikipedia(title: t) }
        return .product
    }

    /// The query sent to the quick search route for a product picture.
    static func productQuery(_ query: String) -> String { query + " photo" }

    /// `en.wikipedia.org/w/rest.php/v1/search/page?q=<query>&limit=3`, or nil for an unusable query.
    static func wikiSearchURL(query: String) -> URL? {
        guard let q = PictureRequest.clean(query, limit: PictureRequest.maxQuery) else { return nil }
        var c = URLComponents()
        c.scheme = "https"
        c.host = wikipediaHost
        c.path = "/w/rest.php/v1/search/page"
        c.queryItems = [URLQueryItem(name: "q", value: q), URLQueryItem(name: "limit", value: String(maxPictures))]
        return c.url
    }

    /// A Wikimedia image URL (upload. or thumb.wikimedia.org, protocol-relative accepted), with a thumb path set
    /// to `width` px snapped to a standard bucket (330 / 500 / 960), else its own width snapped. The query
    /// string is kept. A non-thumb file URL is kept as it is; a logo / icon / rendered SVG path is refused
    /// (Patch M2 V3); anything else is nil.
    static func wikimediaImage(_ raw: String?, width: Int? = nil) -> String? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasPrefix("//") { s = "https:" + s }
        guard DefinitionImage.isAllowedImage(s), LensImagePolicy.logoSuspect(s) == nil else { return nil }
        return DefinitionImage.standardThumb(s, width: width)
    }

    /// Patch M4 (SPEC §4.3.3): the larger copies of a picture to try for zoom, largest first. A Wikimedia thumb is
    /// asked at 1920 then 1280 px wide (Wikimedia refuses a thumb wider than its original, so the next one is
    /// tried) and finally as the original's thumb size; any other image URL is fetched as it is (og:images are
    /// commonly 1200 px). Every URL passes `LensImagePolicy.allowedURL`. [HW/network: the 1920 / 1280 widths are
    /// Wikimedia's standard sizes but are not verified from the app.]
    static let zoomThumbWidths = [1920, 1280]

    static func zoomSourceURLs(_ raw: String) -> [String] {
        guard LensImagePolicy.allowedURL(raw) != nil else { return [] }
        guard DefinitionImage.isAllowedImage(raw), var c = URLComponents(string: raw), c.percentEncodedPath.contains("/thumb/") else {
            return [raw]
        }
        var parts = c.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let last = parts.last, let px = last.range(of: "px-"), !last[..<px.lowerBound].isEmpty,
              last[..<px.lowerBound].allSatisfy(\.isNumber) else { return [raw] }
        var out: [String] = []
        for width in zoomThumbWidths {
            parts[parts.count - 1] = "\(width)" + last[px.lowerBound...]
            c.percentEncodedPath = parts.joined(separator: "/")
            if let u = c.string, LensImagePolicy.allowedURL(u) != nil, !out.contains(u) { out.append(u) }
        }
        return out
    }

    /// The REST summary's picture with the article title as the caption; nil for no picture.
    static func summaryCandidate(_ data: Data) -> PictureCandidate? {
        guard let thumb = DefinitionImage.thumbnail(fromSummary: data),
              let image = wikimediaImage(thumb, width: wikiThumbWidth),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let title = (obj["title"] as? String) ?? ""
        return PictureCandidate(locator: .image(image), caption: caption(title), source: wikipediaSource)
    }

    /// Up to 3 search results that have a thumbnail, resized to the standard bucket.
    static func searchCandidates(_ data: Data) -> [PictureCandidate] {
        guard data.count <= maxJSONBytes,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let pages = obj["pages"] as? [[String: Any]] else { return [] }
        var out: [PictureCandidate] = []
        for page in pages.prefix(maxPictures) {
            guard let thumb = page["thumbnail"] as? [String: Any],
                  (thumb["mimetype"] as? String)?.lowercased() != "image/svg+xml",
                  let image = wikimediaImage(thumb["url"] as? String, width: wikiThumbWidth) else { continue }
            let title = (page["title"] as? String) ?? ""
            out.append(PictureCandidate(locator: .image(image), caption: caption(title), source: wikipediaSource))
        }
        return out
    }

    /// Product candidates from a quick search result: the result's own image, sources' images, then the
    /// source pages (og:image). Never more than 3; an unsure result still has real sources.
    /// Patch M2: a candidate image is captioned with its source's title when there is one (V3: never the wearer's
    /// words over whatever image arrived; a page's og:title replaces it after the fetch), and a home page is
    /// never a candidate (V2).
    static func productCandidates(_ result: QuickSearchResult, query: String) -> [PictureCandidate] {
        productDiscovery(result, query: query).candidates
    }

    /// `productCandidates` plus the registrable domains of the home pages it skipped (`picture_page error:home_page`).
    static func productDiscovery(_ result: QuickSearchResult, query: String) -> (candidates: [PictureCandidate], homePages: [String]) {
        var out: [PictureCandidate] = []
        var homePages: [String] = []
        var seen = Set<String>()
        func titleCaption(_ sourceId: String?, page: String?) -> String {
            let src = result.sources.first(where: { ($0.id == sourceId && sourceId != nil) || ($0.url == page && page != nil) })
            let t = src?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // A bare domain as the title ("wikipedia.org", the Gemini arm's titles) says nothing about the picture.
            let domainLike = !t.contains(where: \.isWhitespace) && t.contains(".")
            if t.isEmpty || domainLike { return caption(query) }
            return caption(t)
        }
        func add(_ locator: PictureLocator, page: String?, cap: String) {
            let key: String
            switch locator { case .image(let u), .page(let u): key = u }
            guard out.count < maxPictures, !seen.contains(key) else { return }
            seen.insert(key)
            out.append(PictureCandidate(locator: locator, caption: cap, source: sourceName(page ?? key)))
        }
        if let img = result.image, LensImagePolicy.allowedURL(img.url) != nil, !neverHasImage(img.url),
           LensImagePolicy.logoSuspect(img.url) == nil {
            let page = result.sources.first(where: { $0.id == img.sourceId })?.url
            if page.map(neverHasImage) != true { add(.image(img.url), page: page, cap: titleCaption(img.sourceId, page: page)) }
        }
        for src in result.sources where src.url.map(neverHasImage) != true {
            if let u = src.imageURL, LensImagePolicy.allowedURL(u) != nil, !neverHasImage(u), LensImagePolicy.logoSuspect(u) == nil {
                add(.image(u), page: src.url, cap: titleCaption(src.id, page: src.url))
            }
        }
        // Patch M1: the source pages' og:image / twitter:image, in result order, skipping sites that never expose
        // a picture to a plain fetch (stock libraries, walled social sites): the hardware log's shutterstock.com
        // page cost a fetch and had none. Patch M2 V2: never a home page (its og:image is the site's logo).
        for src in result.sources {
            guard let url = src.url, LensImagePolicy.allowedURL(url) != nil, !neverHasImage(url) else { continue }
            if isHomePage(url) {
                let d = LensText.registrableDomain(url)
                if !homePages.contains(d) { homePages.append(d) }
                continue
            }
            add(.page(url), page: url, cap: titleCaption(src.id, page: url))
        }
        return (out, homePages)
    }

    /// Patch M2 V2: a site's home page: an empty path, "/", a locale root ("/en", "/en-gb/", "/uk") or an
    /// `index.*` page (at the root or under a locale root). Its og:image is the site's logo or a generic banner.
    static func isHomePage(_ raw: String) -> Bool {
        guard let c = URLComponents(string: raw) else { return false }
        let segments = c.path.split(separator: "/").map { $0.lowercased() }
        guard !segments.isEmpty else { return true }
        func isLocale(_ s: String) -> Bool {
            let parts = s.split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count), parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isLetter) }) else { return false }
            return true
        }
        func isIndex(_ s: String) -> Bool { s == "index" || s.hasPrefix("index.") || s == "home" || s.hasPrefix("home.") }
        switch segments.count {
        case 1: return isLocale(segments[0]) || isIndex(segments[0])
        case 2: return isLocale(segments[0]) && isIndex(segments[1])
        default: return false
        }
    }

    /// Joins candidate lists in order, dropping repeats of the same locator, at most 3.
    static func merged(_ lists: [[PictureCandidate]]) -> [PictureCandidate] {
        var out: [PictureCandidate] = []
        for c in lists.joined() where !out.contains(where: { $0.locator == c.locator }) {
            out.append(c)
            if out.count == maxPictures { break }
        }
        return out
    }

    /// One body line: cleaned, cut at a word boundary; the first letter upper-cased ("pret flat white").
    static func caption(_ raw: String) -> String {
        let cleaned = LensText.clean(raw)
        let cut = LensText.cutAtWord(cleaned, limit: captionLimit).text
        guard let first = cut.first else { return cut }
        return first.uppercased() + cut.dropFirst()
    }

    /// The source line for a page or image URL: its registrable domain ("pret.co.uk").
    static func sourceName(_ url: String) -> String {
        let d = LensText.registrableDomain(url)
        return d.isEmpty ? "Web" : String(d.prefix(LensBudget.meta - 9))
    }

    /// "Wikipedia · 2 of 3" (meta row), or the source alone for a single picture.
    static func sourceLine(_ source: String, index: Int, of total: Int) -> String {
        total > 1 ? "\(source) · \(index) of \(total)" : source
    }

    // MARK: Patch M1: Wikimedia search with pictures, and sites that never expose one

    static let commonsHost = "commons.wikimedia.org"

    /// Registrable domains whose pages never give a plain fetch a usable og:image (stock libraries hide it
    /// behind bot walls / watermark pages; social sites need a login). Their pages are never fetched.
    static let neverImageDomains: Set<String> = [
        "shutterstock.com", "gettyimages.com", "gettyimages.co.uk", "istockphoto.com", "alamy.com", "dreamstime.com",
        "depositphotos.com", "123rf.com", "stock.adobe.com", "vecteezy.com", "freepik.com",
        "pinterest.com", "pinterest.co.uk", "instagram.com", "facebook.com", "tiktok.com", "x.com", "twitter.com",
        "linkedin.com", "threads.net", "quora.com",
    ]

    /// The page's registrable domain or its exact host ("stock.adobe.com") is on the list.
    static func neverHasImage(_ url: String) -> Bool {
        if neverImageDomains.contains(LensText.registrableDomain(url)) { return true }
        guard let host = URL(string: url)?.host?.lowercased() else { return false }
        let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return neverImageDomains.contains(bare)
    }

    /// Wikipedia search WITH the lead images (MediaWiki action API, `generator=search` + `prop=pageimages`): one
    /// request returns up to 3 matching articles and their thumbnails at the standard bucket.
    static func pageImagesSearchURL(query: String) -> URL? {
        guard let q = PictureRequest.clean(query, limit: PictureRequest.maxQuery) else { return nil }
        var c = URLComponents()
        c.scheme = "https"
        c.host = wikipediaHost
        c.path = "/w/api.php"
        c.queryItems = [
            URLQueryItem(name: "action", value: "query"), URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "formatversion", value: "2"), URLQueryItem(name: "generator", value: "search"),
            URLQueryItem(name: "gsrsearch", value: q), URLQueryItem(name: "gsrnamespace", value: "0"),
            URLQueryItem(name: "gsrlimit", value: String(maxPictures)), URLQueryItem(name: "prop", value: "pageimages"),
            URLQueryItem(name: "piprop", value: "thumbnail"), URLQueryItem(name: "pithumbsize", value: String(wikiThumbWidth)),
            URLQueryItem(name: "redirects", value: "1"),
        ]
        return c.url
    }

    /// Wikimedia Commons file search (namespace 6, bitmaps only) with a thumbnail URL at the standard bucket.
    static func commonsSearchURL(query: String) -> URL? {
        guard let q = PictureRequest.clean(query, limit: PictureRequest.maxQuery) else { return nil }
        var c = URLComponents()
        c.scheme = "https"
        c.host = commonsHost
        c.path = "/w/api.php"
        c.queryItems = [
            URLQueryItem(name: "action", value: "query"), URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "formatversion", value: "2"), URLQueryItem(name: "generator", value: "search"),
            URLQueryItem(name: "gsrsearch", value: q + " filetype:bitmap"), URLQueryItem(name: "gsrnamespace", value: "6"),
            URLQueryItem(name: "gsrlimit", value: String(maxPictures)), URLQueryItem(name: "prop", value: "imageinfo"),
            URLQueryItem(name: "iiprop", value: "url|mime"), URLQueryItem(name: "iiurlwidth", value: String(wikiThumbWidth)),
        ]
        return c.url
    }

    /// `query.pages` of an action-API answer in search order (`index`), or [] for anything else.
    static func actionPages(_ data: Data) -> [[String: Any]] {
        guard data.count <= maxJSONBytes,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let query = obj["query"] as? [String: Any] else { return [] }
        let pages: [[String: Any]]
        if let list = query["pages"] as? [[String: Any]] {
            pages = list
        } else if let map = query["pages"] as? [String: [String: Any]] {
            pages = Array(map.values)   // formatversion 1 shape
        } else {
            return []
        }
        return pages.enumerated().sorted { a, b in
            let ia = (a.element["index"] as? Int) ?? Int.max, ib = (b.element["index"] as? Int) ?? Int.max
            return ia != ib ? ia < ib : a.offset < b.offset
        }.map(\.element)
    }

    /// Articles that have a lead image, in search order (<= 3), resized to the standard bucket.
    static func pageImagesCandidates(_ data: Data) -> [PictureCandidate] {
        var out: [PictureCandidate] = []
        for page in actionPages(data) where out.count < maxPictures {
            guard let thumb = page["thumbnail"] as? [String: Any],
                  let image = wikimediaImage(thumb["source"] as? String, width: wikiThumbWidth) else { continue }
            out.append(PictureCandidate(locator: .image(image), caption: caption((page["title"] as? String) ?? ""),
                                        source: wikipediaSource))
        }
        return out
    }

    /// Commons files with a bitmap thumbnail on upload.wikimedia.org, in search order (<= 3). The caption is the
    /// file's own title (Patch M1 review: never the wearer's words, which would claim a loosely matching file
    /// is exactly what was asked for), or "Wikimedia Commons" when the title has nothing readable; the source
    /// is "Wikimedia Commons".
    static func commonsCandidates(_ data: Data) -> [PictureCandidate] {
        let bitmap: Set<String> = ["image/jpeg", "image/png", "image/webp", "image/gif"]
        var out: [PictureCandidate] = []
        for page in actionPages(data) where out.count < maxPictures {
            guard let info = (page["imageinfo"] as? [[String: Any]])?.first,
                  let mime = (info["mime"] as? String)?.lowercased(), bitmap.contains(mime),
                  let image = wikimediaImage((info["thumburl"] as? String) ?? (info["url"] as? String)) else { continue }
            out.append(PictureCandidate(locator: .image(image), caption: commonsCaption(page["title"] as? String),
                                        source: commonsSource))
        }
        return out
    }

    static let commonsSource = "Wikimedia Commons"

    /// A Commons file title as a caption: "File:" and the extension stripped, underscores as spaces
    /// ("File:Red_panda.jpg" -> "Red panda"); "Wikimedia Commons" when
    /// nothing readable is left.
    static func commonsCaption(_ title: String?) -> String {
        var t = (title ?? "").replacingOccurrences(of: "_", with: " ")
        if let colon = t.firstIndex(of: ":"), t[..<colon].lowercased() == "file" || t[..<colon].lowercased() == "image" {
            t = String(t[t.index(after: colon)...])
        }
        if let dot = t.lastIndex(of: "."), t.distance(from: dot, to: t.endIndex) <= 5 {
            t = String(t[..<dot])
        }
        let cap = caption(t.trimmingCharacters(in: .whitespacesAndNewlines))
        return cap.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? commonsSource : cap
    }

    // MARK: og:image (bounded scan of meta tags only)

    /// The page's declared picture: `og:image:secure_url`, `og:image`, `twitter:image`,
    /// `twitter:image:src`, in that order. Relative URLs resolve against `pageURL`; the result must
    /// pass LensImagePolicy.allowedURL and must not be an SVG.
    static func ogImage(html: String, pageURL: URL) -> String? {
        let text = String(html.prefix(maxScanCharacters))
        let priority = ["og:image:secure_url", "og:image", "og:image:url", "twitter:image", "twitter:image:src"]
        // The head ends at `</head`; a body never declares the page picture.
        let end = text.range(of: "</head", options: [.caseInsensitive])?.lowerBound ?? text.endIndex
        var found: [String: String] = [:]
        var tags = 0
        var searchStart = text.startIndex
        while tags < maxMetaTags, searchStart < end,
              let open = text.range(of: "<meta", options: [.caseInsensitive], range: searchStart..<end) {
            guard let close = text.range(of: ">", range: open.upperBound..<end) else { break }
            tags += 1
            let attrs = attributes(String(text[open.upperBound..<close.lowerBound]))
            let key = (attrs["property"] ?? attrs["name"] ?? "").lowercased()
            if priority.contains(key), found[key] == nil, let content = attrs["content"], !content.isEmpty {
                found[key] = decodeEntities(content)
            }
            searchStart = close.upperBound
        }
        for key in priority {
            guard let raw = found[key], let resolved = URL(string: raw, relativeTo: pageURL)?.absoluteURL.absoluteString,
                  let url = LensImagePolicy.allowedURL(resolved) else { continue }
            if url.path.lowercased().hasSuffix(".svg") { continue }
            // Patch M2 V3: a logo, crest, icon, placeholder or rendered SVG is not a picture of the thing.
            if LensImagePolicy.logoSuspect(url.absoluteString) != nil { continue }
            return url.absoluteString
        }
        return nil
    }

    /// Patch M2 V3: the page's own title for the caption: `og:title`, else `twitter:title`, else `<title>`, cleaned
    /// and cut to one line; nil when the head has none. Read from the head only (bounded scan, like `ogImage`).
    static func pageTitle(html: String) -> String? {
        let text = String(html.prefix(maxScanCharacters))
        let end = text.range(of: "</head", options: [.caseInsensitive])?.lowerBound ?? text.endIndex
        var found: [String: String] = [:]
        var tags = 0
        var searchStart = text.startIndex
        while tags < maxMetaTags, searchStart < end,
              let open = text.range(of: "<meta", options: [.caseInsensitive], range: searchStart..<end) {
            guard let close = text.range(of: ">", range: open.upperBound..<end) else { break }
            tags += 1
            let attrs = attributes(String(text[open.upperBound..<close.lowerBound]))
            let key = (attrs["property"] ?? attrs["name"] ?? "").lowercased()
            if key == "og:title" || key == "twitter:title", found[key] == nil, let content = attrs["content"], !content.isEmpty {
                found[key] = decodeEntities(content)
            }
            searchStart = close.upperBound
        }
        var title = found["og:title"] ?? found["twitter:title"]
        if title == nil, let open = text.range(of: "<title", options: [.caseInsensitive], range: text.startIndex..<end),
           let gt = text.range(of: ">", range: open.upperBound..<end),
           let close = text.range(of: "</title", options: [.caseInsensitive], range: gt.upperBound..<end) {
            title = decodeEntities(String(text[gt.upperBound..<close.lowerBound]))
        }
        guard let t = title?.split(whereSeparator: \.isWhitespace).joined(separator: " "), !t.isEmpty else { return nil }
        let cap = caption(t)
        return cap.isEmpty ? nil : cap
    }

    /// Attribute parser for one tag body: name="v", name='v' or name=v (lower-cased names).
    static func attributes(_ body: String) -> [String: String] {
        var out: [String: String] = [:]
        let chars = Array(body)
        var i = 0
        func skipSpace() { while i < chars.count, chars[i].isWhitespace || chars[i] == "/" { i += 1 } }
        while i < chars.count {
            skipSpace()
            var name = ""
            while i < chars.count, !chars[i].isWhitespace, chars[i] != "=", chars[i] != "/" { name.append(chars[i]); i += 1 }
            skipSpace()
            guard !name.isEmpty else { i += 1; continue }
            guard i < chars.count, chars[i] == "=" else { out[name.lowercased()] = out[name.lowercased()] ?? ""; continue }
            i += 1
            skipSpace()
            var value = ""
            if i < chars.count, chars[i] == "\"" || chars[i] == "'" {
                let quote = chars[i]
                i += 1
                while i < chars.count, chars[i] != quote { value.append(chars[i]); i += 1 }
                i += 1
            } else {
                while i < chars.count, !chars[i].isWhitespace { value.append(chars[i]); i += 1 }
            }
            if out[name.lowercased()] == nil { out[name.lowercased()] = value }
        }
        return out
    }

    static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&#38;", with: "&")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'").replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#x2F;", with: "/")
            .replacingOccurrences(of: "&#47;", with: "/").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `text/html` (parameters ignored).
    static func isHTML(_ mime: String?) -> Bool {
        mime?.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces) == "text/html"
    }

    static func isJSON(_ mime: String?) -> Bool {
        guard let m = mime?.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces) else { return false }
        return m == "application/json" || m.hasSuffix("+json")
    }
}

// MARK: - Discovery with a deadline (Patch M1)

/// Patch M1 (hardware log 2 Oct 03:24: picture_lookup took 8.4 s and 5.1 s and showed nothing): where the
/// candidates come from and how long each step may take.
/// - Wikimedia, in parallel: the REST summary for `wiki_title`, Wikipedia search with lead images
///   (`generator=search` + `pageimages`) and Commons file search, each cut at `wikiBudget`.
/// - The quick search (for source pages' og:image / twitter:image) starts at the same moment, cut at
///   `quickBudget`.
/// - Order (Patch M1 review): with a `wiki_title` (a thing, place, animal or person) Wikimedia first, the quick
///   search used only when Wikimedia found nothing; with NO `wiki_title` (a product or shop item, the base
///   route) the quick search's product images first, Wikimedia only when it found nothing.
/// - The image fetches then share `fetchBudget` (PictureLookup), and the whole ask is never longer than
///   `totalBudget`: when nothing arrives the tool says "Couldn't find a picture" at once.
enum PictureDiscovery {
    /// Patch M2 V4 (audit-images F5 "Picture rules" §5): Wikimedia 1.5 s, the web route 3.5 s, the image
    /// fetches 1.5 s, and never more than 5 s for the whole ask (M1: 2 / 3.5 / 2.5 / 6 s).
    static let wikiBudget: Double = 1.5
    static let quickBudget: Double = 3.5
    /// The parallel image (and og:image page) fetches.
    static let fetchBudget: Double = 1.5
    static let totalBudget: Double = 5.0

    struct Outcome: Equatable, Sendable {
        var candidates: [PictureCandidate]
        /// For `picture_lookup.route`: "wikimedia", "product" or "none".
        var route: String
        /// Patch M2 V2: registrable domains of the source pages skipped as home pages (`picture_page home_page`).
        var homePages: [String] = []
        /// Patch M2 V6: candidates each Wikimedia stage kept ("summary", "pageimages", "commons"); a stage that
        /// never answered (deadline, transport) is absent.
        var wikiKept: [String: Int] = [:]

        init(candidates: [PictureCandidate], route: String, homePages: [String] = [], wikiKept: [String: Int] = [:]) {
            self.candidates = candidates
            self.route = route
            self.homePages = homePages
            self.wikiKept = wikiKept
        }
    }

    typealias JSONFetch = @Sendable (URL) async -> Data?
    typealias QuickFetch = @Sendable (String) async -> QuickSearchResult?

    /// Patch M4 (SPEC §6.1): with no `wiki_title`, once Wikimedia has candidates the product route gets at most
    /// this much longer (runN2 09:54:47 / 09:57:42: Wikimedia answered in 0.57-0.72 s and the ask waited 3.5 s for a
    /// `/search/quick` that was then cancelled).
    static let productGrace: Double = VisualLimits.productRouteGraceSeconds

    static func candidates(for request: PictureRequest, wikiJSON: @escaping JSONFetch, quick: @escaping QuickFetch,
                           wikiBudget: Double = wikiBudget, quickBudget: Double = quickBudget,
                           productGrace: Double = productGrace) async -> Outcome {
        let query = request.query ?? request.wikiTitle ?? ""
        let searchText = request.wikiTitle ?? query
        // The slow web route starts now, in parallel; it is cancelled when Wikimedia has a picture.
        let quickTask = Task { () -> QuickSearchResult? in
            await PictureDeadline.run(seconds: quickBudget) { await quick(PictureSources.productQuery(query)) } ?? nil
        }
        let wikiTask = Task { () -> (candidates: [PictureCandidate], kept: [String: Int]) in
            async let summary: [PictureCandidate]? = {
                guard let title = request.wikiTitle, let url = DefinitionImage.summaryURL(title: title),
                      let data = await PictureDeadline.run(seconds: wikiBudget, { await wikiJSON(url) }) ?? nil else { return nil }
                return PictureSources.summaryCandidate(data).map { [$0] } ?? []
            }()
            async let pages: [PictureCandidate]? = {
                guard let url = PictureSources.pageImagesSearchURL(query: searchText),
                      let data = await PictureDeadline.run(seconds: wikiBudget, { await wikiJSON(url) }) ?? nil else { return nil }
                return PictureSources.pageImagesCandidates(data)
            }()
            async let commons: [PictureCandidate]? = {
                guard let url = PictureSources.commonsSearchURL(query: searchText),
                      let data = await PictureDeadline.run(seconds: wikiBudget, { await wikiJSON(url) }) ?? nil else { return nil }
                return PictureSources.commonsCandidates(data)
            }()
            let (s, p, c) = (await summary, await pages, await commons)
            var kept: [String: Int] = [:]
            if let s { kept["summary"] = s.count }
            if let p { kept["pageimages"] = p.count }
            if let c { kept["commons"] = c.count }
            return (PictureSources.merged([s ?? [], p ?? [], c ?? []]), kept)
        }
        func productOutcome() async -> (candidates: [PictureCandidate], homePages: [String]) {
            guard let result = await quickTask.value else { return ([], []) }
            return PictureSources.productDiscovery(result, query: query)
        }
        if request.wikiTitle == nil {
            // A product or shop item: product images first (the base order), but Patch M4 (SPEC §6.1): once
            // Wikimedia has candidates the product route gets at most `productGrace` more, then Wikimedia is used.
            let productTask = Task { await productOutcome() }
            let first = await PictureRace.first(product: { await productTask.value }, wiki: { await wikiTask.value })
            switch first {
            case .product(let product):
                if !product.candidates.isEmpty {
                    wikiTask.cancel()
                    return Outcome(candidates: product.candidates, route: "product", homePages: product.homePages)
                }
                let wiki = await wikiTask.value
                return Outcome(candidates: wiki.candidates, route: wiki.candidates.isEmpty ? "none" : "wikimedia",
                               homePages: product.homePages, wikiKept: wiki.kept)
            case .wiki(let wiki):
                if wiki.candidates.isEmpty {
                    let product = await productTask.value
                    return Outcome(candidates: product.candidates, route: product.candidates.isEmpty ? "none" : "product",
                                   homePages: product.homePages, wikiKept: wiki.kept)
                }
                let late = await PictureDeadline.run(seconds: productGrace) { await productTask.value } ?? nil
                if let late, !late.candidates.isEmpty {
                    return Outcome(candidates: late.candidates, route: "product", homePages: late.homePages)
                }
                quickTask.cancel()
                productTask.cancel()
                return Outcome(candidates: wiki.candidates, route: "wikimedia", homePages: late?.homePages ?? [],
                               wikiKept: wiki.kept)
            }
        }
        let wiki = await wikiTask.value
        if !wiki.candidates.isEmpty {
            quickTask.cancel()
            return Outcome(candidates: wiki.candidates, route: "wikimedia", wikiKept: wiki.kept)
        }
        let product = await productOutcome()
        return Outcome(candidates: product.candidates, route: product.candidates.isEmpty ? "none" : "product",
                       homePages: product.homePages, wikiKept: wiki.kept)
    }
}

/// Patch M4 (SPEC §6.1): which of the two picture routes answered first (both keep running).
enum PictureRace {
    typealias Wiki = (candidates: [PictureCandidate], kept: [String: Int])
    typealias Product = (candidates: [PictureCandidate], homePages: [String])

    enum First: @unchecked Sendable {
        case product(Product)
        case wiki(Wiki)
    }

    static func first(product: @escaping @Sendable () async -> Product, wiki: @escaping @Sendable () async -> Wiki) async -> First {
        let once = PictureResumeOnce<First>()
        return await withCheckedContinuation { (cont: CheckedContinuation<First, Never>) in
            once.arm(cont)
            Task { once.resume(.product(await product())) }
            Task { once.resume(.wiki(await wiki())) }
        }
    }
}

/// Runs `op` for at most `seconds`; nil when the time ran out first. Returns AT the deadline even when `op`
/// ignores cancellation (it is cancelled and left to finish on its own); cancelling the caller cancels `op`.
enum PictureDeadline {
    static func run<T: Sendable>(seconds: Double, _ op: @escaping @Sendable () async -> T) async -> T? {
        let once = PictureResumeOnce<T?>()
        let work = Task { await op() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
                once.arm(cont)
                Task {
                    let value = await work.value
                    once.resume(value)
                }
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                    if once.resume(nil) { work.cancel() }
                }
            }
        } onCancel: {
            work.cancel()
            once.resume(nil)
        }
    }
}

/// Resumes a continuation exactly once, whichever side gets there first (a value armed before the
/// continuation is kept and delivered on `arm`).
final class PictureResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var pending: T?
    private var done = false

    func arm(_ c: CheckedContinuation<T, Never>) {
        lock.lock()
        if done, let value = pending {
            pending = nil
            lock.unlock()
            c.resume(returning: value)
            return
        }
        continuation = c
        lock.unlock()
    }

    /// True when this call delivered the value (the first one).
    @discardableResult
    func resume(_ value: T) -> Bool {
        lock.lock()
        guard !done else { lock.unlock(); return false }
        done = true
        if let c = continuation {
            continuation = nil
            lock.unlock()
            c.resume(returning: value)
        } else {
            pending = value
            lock.unlock()
        }
        return true
    }
}

// MARK: - Picture set per ask (next / again)

/// One fetched picture, ready to frame.
struct PictureItem: Equatable, Sendable {
    let image: LensImageRef
    let caption: String
    let source: String
    /// Patch M4 (SPEC §4.3.2): the source's mean luma before the tone lift (nil = not measured). Dark pictures are
    /// ranked after brighter ones and very dark ones refused (`PictureTone.ranked`).
    var meanLuma: Double? = nil
}

/// The pictures of the latest ask, kept in RAM for the conversation ("next", "show that again").
struct PictureSet: Equatable, Sendable {
    var items: [PictureItem]
    /// 0-based index of the picture last shown.
    var position = 0

    enum Step: Equatable, Sendable {
        /// Show pictures from `start` (the lens pages through the rest by itself).
        case show(start: Int)
        case noMore
    }

    /// `next`: the picture after the one on the lens (`lensPosition`, when a picture card is up) or
    /// after the last one shown. `again`: the one on the lens / last shown.
    func step(_ action: PictureAction, lensPosition: Int?) -> Step {
        guard !items.isEmpty else { return .noMore }
        let current = lensPosition ?? position
        switch action {
        case .show: return .show(start: 0)
        case .again: return .show(start: min(max(0, current), items.count - 1))
        case .next: return current + 1 < items.count ? .show(start: current + 1) : .noMore
        }
    }

    /// Patch M4 (SPEC §4.5): the 0-based index `delta` pictures from `current` (next +1, prev -1), nil past an end.
    func neighbour(of current: Int, delta: Int) -> Int? {
        let target = current + delta
        return items.indices.contains(target) ? target : nil
    }

    /// The lens pages from `start` to the end; each page names its place in the whole set.
    func contents(from start: Int) -> [LensContent] {
        guard start < items.count else { return [] }
        return items[start...].enumerated().map { offset, item in
            .picture(caption: item.caption, source: item.source, image: item.image, index: start + offset + 1, of: items.count)
        }
    }
}

// MARK: - Lens fit (P3: the chart's `.fill` path, no layout redesign)

/// The picture's bitmap box under the existing zone rules: width 552, height = what is left above the
/// rail, note rows, the caption (body 40) and the source line (meta 32), never above y = 240 (zone A).
enum PictureFrameFit {
    static let width: Double = LensChartBitmapSize.width
    static let gap: Double = 6
    static let captionHeight = LensMetrics.lineHeightBody
    static let sourceHeight = LensMetrics.lineHeightMeta
    /// Below this the picture goes up as a fact-style plate with the small image instead.
    static let minHeight: Double = 72
    static let maxHeight: Double = LensChartBitmapSize.full.height

    static var textHeight: Double { gap + captionHeight + gap + sourceHeight }

    static func available(lift: Double, railHeight: Double, noteRows: Int) -> Double {
        LensMetrics.canvas - LensMetrics.rootBottom - lift - railHeight - LensMetrics.gapStack
            - Double(noteRows) * (LensMetrics.noteRowHeight + LensMetrics.gapStack) - textHeight - LensMetrics.hardTop
    }

    /// The box height (whole pixels), or nil when no useful picture fits.
    static func height(lift: Double, railHeight: Double, noteRows: Int) -> Double? {
        let room = available(lift: lift, railHeight: railHeight, noteRows: noteRows).rounded(.down)
        guard room >= minHeight else { return nil }
        return min(room, maxHeight)
    }

    /// Content height of a picture frame (bitmap + caption + source).
    static func contentHeight(_ boxHeight: Double) -> Double { boxHeight + textHeight }

    /// Aspect-fit size of an image inside the box (never upscaled past 2x, whole pixels).
    static func fitted(imageWidth: Int, imageHeight: Int, boxWidth: Double = width, boxHeight: Double) -> (width: Double, height: Double) {
        guard imageWidth > 0, imageHeight > 0, boxWidth > 0, boxHeight > 0 else { return (0, 0) }
        let scale = min(boxWidth / Double(imageWidth), boxHeight / Double(imageHeight), 2)
        return ((Double(imageWidth) * scale).rounded(.down), (Double(imageHeight) * scale).rounded(.down))
    }
}

// MARK: - Downsize after failed sends (P3 [HW])

/// Two failed picture sends in a row switch the conversation to the smaller picture size (Patch M3: 320 px /
/// 32 KB). Patch M3: only a send the lens could have taken counts (`attempted`); a lens that is off, hidden or
/// restarting is not a picture-size problem (N1 df751234 downsized after two `lens_off` refusals).
struct PictureSendHealth: Equatable, Sendable {
    private(set) var consecutiveFailures = 0
    private(set) var downsized = false
    /// Patch M4 (SPEC §4.3.1): the durations of the last `VisualLimits.sendTimeWindow` image sends that went out.
    private(set) var sendTimes: [Double] = []
    /// Why the size stepped down: "failures" (M3's floor) or "slow" (the measured p50).
    private(set) var downsizeCause: String?

    /// Patch M4 (SPEC §4.3.1): the full-screen / zoom bitmap detail (1 = the full 552 × 438 box; after a step-down a
    /// smaller canvas the lens scales up). [HW: the right size comes from the 16 / 32 / 64 KB probe.]
    var viewDetail: Double { downsized ? 0.6 : 1 }

    /// The median of the recorded send times (nil until the window is full).
    var p50: Double? {
        guard sendTimes.count >= VisualLimits.sendTimeWindow else { return nil }
        let sorted = sendTimes.sorted()
        let n = sorted.count
        return n % 2 == 1 ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2
    }

    /// Patch M4: a send with its measured duration. A sent image adds its time to the window; when the window's
    /// p50 is over `VisualLimits.sendTimeP50StepDownSeconds` the size steps down (true when this call switched).
    /// The M3 two-failure rule still applies through `record(sent:attempted:)`.
    mutating func record(sent: Bool, attempted: Bool, seconds: Double?) -> Bool {
        let switched = record(sent: sent, attempted: attempted)
        guard sent, let seconds, seconds.isFinite, seconds >= 0 else { return switched }
        sendTimes.append(seconds)
        if sendTimes.count > VisualLimits.sendTimeWindow { sendTimes.removeFirst(sendTimes.count - VisualLimits.sendTimeWindow) }
        guard !downsized, let p50, p50 > VisualLimits.sendTimeP50StepDownSeconds else { return switched }
        downsized = true
        downsizeCause = "slow"
        return true
    }

    var maxSide: Int { downsized ? LensImagePolicy.pictureDownsizedSide : LensImagePolicy.pictureMaxSide }
    var maxBytes: Int { downsized ? LensImagePolicy.pictureDownsizedJPEGBytes : LensImagePolicy.pictureMaxJPEGBytes }

    /// Records a send; returns true when this failure switched to the small size. `attempted` false (the lens
    /// was not up): neither a success nor a failure.
    mutating func record(sent: Bool, attempted: Bool = true) -> Bool {
        if sent { consecutiveFailures = 0; return false }
        guard attempted else { return false }
        consecutiveFailures += 1
        guard !downsized, consecutiveFailures >= 2 else { return false }
        downsized = true
        downsizeCause = "failures"
        return true
    }

    mutating func reset() { self = PictureSendHealth() }
}

// MARK: - Fetcher (JSON and HTML pages; images go through LensImageFetcher)

enum PictureFetchError: String, Error, Sendable {
    case urlRefused = "url_refused"
    case transport
    case httpStatus = "http_status"
    case wrongType = "wrong_type"
    case tooLarge = "too_large"
    case redirectRefused = "redirect_refused"
    case wrongHost = "wrong_host"
}

/// Patch M2 V6: one page fetch as the log needs it (`picture_page {domain, http, bytes, ms, error}`).
struct PicturePageFetch: Sendable {
    var html: String?
    var url: URL?
    /// The HTTP status when a response arrived (also for a refused one: 403, 429 …).
    var http: Int?
    var bytes: Int
    var error: PictureFetchError?
}

/// The two small text fetches of the picture path: Wikipedia JSON and a source page's HTML head.
/// Ephemeral session, no cookies / cache / credentials, https-only redirects, a byte cap, 3 s.
/// Patch M2 V6: a page is streamed and read only up to `</head` (<= 256 KB, a larger page is no longer
/// refused), with an iOS Safari User-Agent and `Accept-Language: en-GB` (bot walls refused the default
/// CFNetwork agent: shutterstock 403, expedia 429, tesco 403). No cookies are stored either way.
final class PictureFetcher: @unchecked Sendable {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_6 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/18.6 Mobile/15E148 Safari/604.1"
    static let acceptLanguage = "en-GB,en;q=0.9"

    private let session: URLSession

    /// `protocolClasses` lets tests stub the network (URLProtocol); nil in the app.
    init(protocolClasses: [AnyClass]? = nil, timeout: Double = PictureSources.fetchTimeout) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = false
        if let protocolClasses { config.protocolClasses = protocolClasses }
        session = URLSession(configuration: config)
    }

    deinit { session.invalidateAndCancel() }

    /// Wikipedia / Commons JSON (summary or search): en.wikipedia.org or commons.wikimedia.org only, <= 64 KB.
    func wikiJSON(_ url: URL) async throws -> Data {
        let hosts: Set<String> = [PictureSources.wikipediaHost, PictureSources.commonsHost]
        guard let host = url.host?.lowercased(), hosts.contains(host), url.scheme == "https" else { throw PictureFetchError.urlRefused }
        let (data, final) = try await get(url, accept: "application/json", maxBytes: PictureSources.maxJSONBytes,
                                          typeOK: PictureSources.isJSON)
        guard final.host?.lowercased() == host else { throw PictureFetchError.wrongHost }
        return data
    }

    /// A source page's HTML head (text/html, read to `</head` or 256 KB) and its final URL (for relative
    /// og:image URLs).
    func page(_ raw: String) async throws -> (html: String, url: URL) {
        let r = await pageDetailed(raw)
        if let e = r.error { throw e }
        guard let html = r.html, let url = r.url else { throw PictureFetchError.transport }
        return (html, url)
    }

    /// The same fetch with what the `picture_page` log needs (status, bytes, error class); never throws.
    func pageDetailed(_ raw: String) async -> PicturePageFetch {
        guard let url = LensImagePolicy.allowedURL(raw) else {
            return PicturePageFetch(html: nil, url: nil, http: nil, bytes: 0, error: .urlRefused)
        }
        let r = await get(url, accept: "text/html,application/xhtml+xml", maxBytes: PictureSources.maxPageBytes,
                          typeOK: PictureSources.isHTML, headOnly: true)
        return PicturePageFetch(html: r.data.map { String(decoding: $0, as: UTF8.self) }, url: r.final, http: r.http,
                                bytes: r.data?.count ?? 0, error: r.error)
    }

    private func get(_ url: URL, accept: String, maxBytes: Int, typeOK: (String?) -> Bool) async throws -> (Data, URL) {
        let r = await get(url, accept: accept, maxBytes: maxBytes, typeOK: typeOK, headOnly: false)
        if let e = r.error { throw e }
        guard let data = r.data, let final = r.final else { throw PictureFetchError.transport }
        return (data, final)
    }

    /// One bounded GET. `headOnly` (pages): no Content-Length refusal, the browser headers, and the read stops at
    /// `</head` or at `maxBytes` with what was read (the og:image tags live in the head).
    private func get(_ url: URL, accept: String, maxBytes: Int, typeOK: (String?) -> Bool,
                     headOnly: Bool) async -> (data: Data?, final: URL?, http: Int?, error: PictureFetchError?) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: PictureSources.fetchTimeout)
        request.httpShouldHandleCookies = false
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if headOnly {
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(Self.acceptLanguage, forHTTPHeaderField: "Accept-Language")
        }
        let guardDelegate = RedirectGuard()
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request, delegate: guardDelegate)
        } catch {
            return (nil, nil, nil, guardDelegate.refused ? .redirectRefused : .transport)
        }
        guard let http = response as? HTTPURLResponse else { return (nil, nil, nil, .transport) }
        let status = http.statusCode
        if (300...399).contains(status) { bytes.task.cancel(); return (nil, nil, status, .redirectRefused) }
        guard (200...299).contains(status) else { bytes.task.cancel(); return (nil, nil, status, .httpStatus) }
        guard typeOK(response.mimeType) else { bytes.task.cancel(); return (nil, nil, status, .wrongType) }
        if !headOnly, response.expectedContentLength > Int64(maxBytes) { bytes.task.cancel(); return (nil, nil, status, .tooLarge) }
        guard let final = http.url ?? response.url, LensImagePolicy.allowedURL(final.absoluteString) != nil else {
            bytes.task.cancel()
            return (nil, nil, status, .redirectRefused)
        }
        var data = Data()
        data.reserveCapacity(min(maxBytes, 64_000))
        let headEnd = Array("</head".utf8)
        var scanned = 0
        do {
            for try await b in bytes {
                data.append(b)
                if headOnly {
                    if data.count >= maxBytes { bytes.task.cancel(); break }
                    // The head ends: stop reading (checked every 512 bytes over the new tail).
                    if data.count - scanned >= 512, Self.contains(data, headEnd, from: max(0, scanned - headEnd.count)) {
                        bytes.task.cancel()
                        break
                    }
                    if data.count - scanned >= 512 { scanned = data.count }
                } else if data.count > maxBytes {
                    bytes.task.cancel()
                    return (nil, nil, status, .tooLarge)
                }
            }
        } catch {
            // A head that was already read in full is enough; anything else is a transport failure.
            if !(headOnly && Self.contains(data, headEnd, from: 0)) { return (nil, nil, status, .transport) }
        }
        return (data, final, status, nil)
    }

    /// Case-insensitive ASCII search of `needle` in `data` from `from`.
    static func contains(_ data: Data, _ needle: [UInt8], from: Int) -> Bool {
        let start = max(0, min(from, data.count))
        guard data.count - start >= needle.count else { return false }
        let bytes = [UInt8](data[(data.startIndex + start)...])
        var i = 0
        while i + needle.count <= bytes.count {
            var match = true
            for (k, n) in needle.enumerated() {
                var c = bytes[i + k]
                if c >= 65 && c <= 90 { c += 32 }
                if c != n { match = false; break }
            }
            if match { return true }
            i += 1
        }
        return false
    }
}

/// Per-request delegate: a redirect must satisfy the same URL rules (https, public host, no user info).
private final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var _refused = false
    var refused: Bool { lock.lock(); defer { lock.unlock() }; return _refused }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let raw = request.url?.absoluteString, LensImagePolicy.allowedURL(raw) != nil else {
            lock.lock(); _refused = true; lock.unlock()
            completionHandler(nil)
            return
        }
        var r = request
        r.httpShouldHandleCookies = false
        completionHandler(r)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

/// Patch M3: whether a picture send counts toward `PictureSendHealth` (PURE). A send that went out counts as a
/// success; a refusal counts as a failure only when the lens was up after the attempt (the send itself failed).
enum PictureSendAttempt {
    static func counts(sent: Bool, lensAvailable: Bool) -> Bool { sent || lensAvailable }
}
