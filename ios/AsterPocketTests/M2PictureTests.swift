// Patch M2 package V, pictures (docs/audit-hw/FIX_PLAN.md M2-A; audit-images F1-F8). Pure: the URL rules, the
// candidate builders, the pixel sanity rules, the page fetch (stub network) and the tool payload. The Wikimedia
// fixtures were recorded from the live APIs on 2 Oct 2026 (REST summary/Capybara and search/page?q=Taipei): they
// answer on thumb.wikimedia.org with a utm_* query, which the installed build refused 100 % of the time.

import CoreGraphics
import ImageIO
import XCTest

final class M2PictureTests: XCTestCase {
    // MARK: Live fixtures (2 Oct 2026)

    /// `GET https://en.wikipedia.org/api/rest_v1/page/summary/Capybara`, the fields the phone reads.
    static let capybaraSummary = #"""
    {"type":"standard","title":"Capybara","displaytitle":"Capybara",
     "thumbnail":{"source":"https://thumb.wikimedia.org/wikipedia/commons/thumb/7/71/Capybaracropped.jpg/330px-Capybaracropped.jpg?utm_source=en.wikipedia.org&utm_campaign=api&utm_content=thumbnail","width":330,"height":220},
     "originalimage":{"source":"https://thumb.wikimedia.org/wikipedia/commons/thumb/7/71/Capybaracropped.jpg/3840px-Capybaracropped.jpg?utm_source=en.wikipedia.org&utm_campaign=api&utm_content=thumbnail","width":6458,"height":4308},
     "extract":"The capybara is a giant cavy rodent native to South America."}
    """#
    static let capybaraThumb = "https://thumb.wikimedia.org/wikipedia/commons/thumb/7/71/Capybaracropped.jpg/330px-Capybaracropped.jpg?utm_source=en.wikipedia.org&utm_campaign=api&utm_content=thumbnail"

    /// `GET https://en.wikipedia.org/w/rest.php/v1/search/page?q=Taipei&limit=3` (the thumbnail fields).
    static let taipeiSearch = #"""
    {"pages":[
     {"title":"Taipei","thumbnail":{"mimetype":"image/jpeg","width":60,"height":40,"url":"//thumb.wikimedia.org/wikipedia/commons/thumb/e/ea/Taipei_Skyline_2022.06.29.jpg/60px-Taipei_Skyline_2022.06.29.jpg?utm_source=en.wikipedia.org&utm_campaign=rest&utm_content=thumbnail"}},
     {"title":"Chinese Taipei","thumbnail":null},
     {"title":"Taipei 101","thumbnail":{"mimetype":"image/svg+xml","width":60,"height":26,"url":"//thumb.wikimedia.org/wikipedia/commons/thumb/0/0b/Taipei_101_logo.svg/60px-Taipei_101_logo.svg.png?utm_source=en.wikipedia.org&utm_campaign=rest&utm_content=thumbnail"}}
    ]}
    """#

    /// wikipedia.org's home page og:image (the Wikipedia globe, a rendered SVG on an allowed host).
    static let wikipediaHomeHead = """
    <html><head><title>Wikipedia</title>
    <meta property="og:image" content="https://upload.wikimedia.org/wikipedia/en/thumb/8/80/Wikipedia-logo-v2.svg/250px-Wikipedia-logo-v2.svg.png">
    </head><body></body></html>
    """

    // MARK: V1 Wikimedia hosts

    func testLiveCapybaraSummaryIsAccepted() throws {
        let data = Data(Self.capybaraSummary.utf8)
        XCTAssertEqual(DefinitionImage.thumbnail(fromSummary: data), Self.capybaraThumb,
                       "thumb host accepted, the URL kept as the API gave it (utm query included)")
        let c = try XCTUnwrap(PictureSources.summaryCandidate(data))
        // Patch M3: the picture is asked at the 500 px bucket (the fact-card thumbnail above keeps the API's 330).
        XCTAssertEqual(c.locator, .image(Self.capybaraThumb.replacingOccurrences(of: "/330px-", with: "/500px-")))
        XCTAssertEqual(c.caption, "Capybara")
        XCTAssertEqual(c.source, "Wikipedia")
        XCTAssertEqual(DefinitionImage.logHost(DefinitionImage.summaryThumbnailSource(data)), "thumb.wikimedia.org")
    }

    func testBothWikimediaHostsUnderWikipediaPathOnly() {
        XCTAssertTrue(DefinitionImage.isAllowedImage("https://thumb.wikimedia.org/wikipedia/commons/thumb/a/ab/S.jpg/330px-S.jpg?utm_source=x"))
        XCTAssertTrue(DefinitionImage.isAllowedImage("https://upload.wikimedia.org/wikipedia/commons/a/ab/S.jpg"))
        XCTAssertFalse(DefinitionImage.isAllowedImage("https://thumb.wikimedia.org/other/S.jpg"), "a /wikipedia/ path only")
        XCTAssertFalse(DefinitionImage.isAllowedImage("http://thumb.wikimedia.org/wikipedia/commons/S.jpg"), "https only")
        XCTAssertFalse(DefinitionImage.isAllowedImage("https://thumb.wikimedia.org.evil.com/wikipedia/S.jpg"))
        XCTAssertFalse(DefinitionImage.isAllowedImage("https://maps.wikimedia.org/wikipedia/S.jpg"))
        XCTAssertFalse(DefinitionImage.isAllowedImage("https://thumb.wikimedia.org:8443/wikipedia/S.jpg"))
    }

    func testWidthSnapsToAStandardBucketAndKeepsTheQuery() {
        XCTAssertEqual(DefinitionImage.snappedWidth(60), 330)
        XCTAssertEqual(DefinitionImage.snappedWidth(333), 330, "333 px is a 400 on Wikimedia")
        XCTAssertEqual(DefinitionImage.snappedWidth(640), 500)
        XCTAssertEqual(DefinitionImage.snappedWidth(5000), 960)
        let raw = "https://thumb.wikimedia.org/wikipedia/commons/thumb/7/71/C.jpg/250px-C.jpg?utm_source=en.wikipedia.org"
        XCTAssertEqual(DefinitionImage.standardThumb(raw),
                       "https://thumb.wikimedia.org/wikipedia/commons/thumb/7/71/C.jpg/330px-C.jpg?utm_source=en.wikipedia.org")
        XCTAssertEqual(DefinitionImage.standardThumb(raw, width: 960)?.contains("/960px-C.jpg?utm_source="), true)
        let file = "https://upload.wikimedia.org/wikipedia/commons/7/71/C.jpg"
        XCTAssertEqual(DefinitionImage.standardThumb(file), file, "a file URL (no thumb width) is kept")
    }

    func testLiveTaipeiSearchKeepsTheSkylineAndRefusesTheLogo() {
        let c = PictureSources.searchCandidates(Data(Self.taipeiSearch.utf8))
        XCTAssertEqual(c.map(\.caption), ["Taipei"], "no thumbnail and the SVG logo are both dropped")
        XCTAssertEqual(c.first?.locator, .image("https://thumb.wikimedia.org/wikipedia/commons/thumb/e/ea/Taipei_Skyline_2022.06.29.jpg/500px-Taipei_Skyline_2022.06.29.jpg?utm_source=en.wikipedia.org&utm_campaign=rest&utm_content=thumbnail"),
                       "Patch M3: the 500 px bucket")
    }

    // MARK: V2 home pages

    func testHomePageRule() {
        for home in ["https://wikipedia.org/", "https://wikipedia.org", "https://www.arsenal.com/en", "https://x.co.uk/en-gb/",
                     "https://x.com/index.html", "https://x.com/uk", "https://x.com/en/index.php"] {
            XCTAssertTrue(PictureSources.isHomePage(home), home)
        }
        for deep in ["https://en.wikipedia.org/wiki/Capybara", "https://www.pret.co.uk/en-GB/products/flat-white",
                     "https://x.com/menu", "https://x.com/en/drinks/flat-white"] {
            XCTAssertFalse(PictureSources.isHomePage(deep), deep)
        }
    }

    func testWikipediaHomePageIsRejectedWithHomePage() {
        // The Gemini arm's sources are bare home pages (backend `_gemini_page`): no page candidate, logged home_page.
        var q = QuickSearchResult(answer: "Taipei is the capital of Taiwan.", facts: [], unsure: false,
                                  sources: [QuickSource(id: "s1", title: "wikipedia.org", url: "https://wikipedia.org/", feed: nil),
                                            QuickSource(id: "s2", title: "taiwan-panorama.com", url: "https://taiwan-panorama.com/",
                                                        feed: nil)],
                                  live: false, searched: true, model: "m", serviceTier: nil, elapsedMs: 900)
        q.provider = "gemini"
        let out = PictureSources.productDiscovery(q, query: "Taipei")
        XCTAssertTrue(out.candidates.isEmpty)
        XCTAssertEqual(out.homePages, ["wikipedia.org", "taiwan-panorama.com"])
        // And were the home page fetched anyway, its og:image (the globe) is refused as a rendered SVG logo.
        XCTAssertNil(PictureSources.ogImage(html: Self.wikipediaHomeHead, pageURL: URL(string: "https://www.wikipedia.org/")!))
    }

    // MARK: V3 logos, sizes, captions

    func testLogoAndSVGURLsAreRefused() {
        XCTAssertEqual(LensImagePolicy.logoSuspect("https://thumb.wikimedia.org/wikipedia/commons/thumb/0/0b/Taipei_101_logo.svg/330px-Taipei_101_logo.svg.png"), "svg")
        XCTAssertEqual(LensImagePolicy.logoSuspect("https://www.arsenal.com/sites/default/files/arsenal-crest.png"), "crest")
        XCTAssertEqual(LensImagePolicy.logoSuspect("https://cdn.example.com/img/site_logo.png"), "logo")
        XCTAssertEqual(LensImagePolicy.logoSuspect("https://upload.wikimedia.org/wikipedia/commons/thumb/7/72/Flag_of_Taiwan.png/330px-Flag_of_Taiwan.png"), "flag_of")
        XCTAssertEqual(LensImagePolicy.logoSuspect("https://cdn.example.com/favicon.ico"), "favicon")
        XCTAssertNil(LensImagePolicy.logoSuspect("https://cdn.example.com/img/iconic-tower-at-night.jpg"), "whole tokens only")
        XCTAssertNil(LensImagePolicy.logoSuspect(Self.capybaraThumb))
        XCTAssertNil(PictureSources.wikimediaImage("https://thumb.wikimedia.org/wikipedia/commons/thumb/0/0b/Taipei_101_logo.svg/330px-Taipei_101_logo.svg.png"))
    }

    func testTinyImageIsRejected() throws {
        XCTAssertEqual(PictureSanity.rule(data: try XCTUnwrap(Self.png(120, 120, pattern: .noise))), "small", "a 120 px image")
        XCTAssertNil(PictureSanity.rule(data: try XCTUnwrap(Self.png(330, 220, pattern: .noise))), "a Wikimedia 330 px photo passes")
        XCTAssertEqual(PictureSanity.rule(data: try XCTUnwrap(Self.png(960, 240, pattern: .noise))), "aspect", "a 4:1 banner")
        XCTAssertEqual(PictureSanity.rule(data: try XCTUnwrap(Self.png(400, 400, pattern: .flat))), "flat")
        XCTAssertEqual(PictureSanity.rule(data: try XCTUnwrap(Self.png(400, 400, pattern: .emblem))), "transparent")
    }

    func testCaptionComesFromOgTitleNotTheWearersWords() {
        let html = """
        <head><meta property="og:title" content="Flat White &amp; Milk | Pret"><title>Pret</title>
        <meta property="og:image" content="https://www.pret.co.uk/images/flat-white.jpg"></head>
        """
        XCTAssertEqual(PictureSources.pageTitle(html: html), "Flat White & Milk | Pret")
        XCTAssertEqual(PictureSources.pageTitle(html: "<head><title> The Shard  - London </title></head>"), "The Shard - London")
        XCTAssertNil(PictureSources.pageTitle(html: "<head></head><body><title>Body</title></body>"))
        // A source with a real title captions its candidate; a bare-domain title falls back to the words.
        let q = QuickSearchResult(answer: "", facts: [], unsure: false,
                                  sources: [QuickSource(id: "s1", title: "Flat White | Pret A Manger",
                                                        url: "https://www.pret.co.uk/en-GB/products/flat-white", feed: nil),
                                            QuickSource(id: "s2", title: "costa.co.uk", url: "https://www.costa.co.uk/menu/flat-white",
                                                        feed: nil)],
                                  live: false, searched: true, model: "m", serviceTier: nil, elapsedMs: 900)
        let c = PictureSources.productCandidates(q, query: "pret flat white")
        XCTAssertEqual(c.map(\.caption), ["Flat White | Pret A Manger", "Pret flat white"])
    }

    // MARK: V4 not found, budgets

    func testNotFoundCarriesRetryFalse() {
        let out = PictureToolOutput.notShown(.notFound)
        XCTAssertEqual(out["shown"], false)
        XCTAssertEqual(out["retry"], false)
        XCTAssertEqual(out["say"]?.stringValue, "No picture for that.")
        XCTAssertNil(PictureToolOutput.notShown(.lensOff)["retry"], "only a miss says not to retry")
    }

    func testWholeAskStaysWithinFiveSeconds() {
        XCTAssertEqual(PictureDiscovery.totalBudget, 5)
        XCTAssertLessThanOrEqual(max(PictureDiscovery.wikiBudget, PictureDiscovery.quickBudget) + PictureDiscovery.fetchBudget,
                                 PictureDiscovery.totalBudget)
        let slot = LensWorkSlot(taskId: "picture:1", lane: .search, topic: "Taipei", since: 0, label: "Finding a picture")
        XCTAssertEqual(slot.bannerText, "Finding a picture", "the lens-owned label wins over Checking <topic>")
    }

    func testDiscoveryReportsWikimediaStagesAndHomePages() async {
        let request = PictureRequest(action: .show, query: "Taipei", wikiTitle: nil)
        let q = QuickSearchResult(answer: "", facts: [], unsure: false,
                                  sources: [QuickSource(id: "s1", title: "wikipedia.org", url: "https://wikipedia.org/", feed: nil)],
                                  live: false, searched: true, model: "m", serviceTier: nil, elapsedMs: 900)
        let search = Data(Self.taipeiSearch.utf8)
        let out = await PictureDiscovery.candidates(for: request, wikiJSON: { url in
            url.path.hasSuffix("/api.php") && url.host == "en.wikipedia.org" ? Data("{\"query\":{\"pages\":[]}}".utf8) : search
        }, quick: { _ in q }, wikiBudget: 0.5, quickBudget: 0.5)
        XCTAssertEqual(out.route, "none")
        XCTAssertEqual(out.homePages, ["wikipedia.org"])
        XCTAssertEqual(out.wikiKept["pageimages"], 0)
        XCTAssertNotNil(out.wikiKept["commons"])
        XCTAssertNil(out.wikiKept["summary"], "no wiki_title: no summary call")
    }

    // MARK: V6 the page head (stub network)

    override func tearDown() {
        M2PictureStub.routes = [:]
        M2PictureStub.lastHeaders = [:]
        super.tearDown()
    }

    func testPageIsReadOnlyToTheEndOfTheHeadWithBrowserHeaders() async throws {
        let head = "<html><head><meta property=\"og:image\" content=\"https://cdn.example.com/p.jpg\"></head><body>"
        let body = head + String(repeating: "x", count: 600_000)
        M2PictureStub.routes["https://shop.example.com/p/1"] = .init(status: 200, mime: "text/html", body: Data(body.utf8))
        let fetcher = PictureFetcher(protocolClasses: [M2PictureStub.self])
        let r = await fetcher.pageDetailed("https://shop.example.com/p/1")
        XCTAssertNil(r.error, "a 600 KB page is not refused: only its head is needed")
        XCTAssertEqual(r.http, 200)
        XCTAssertLessThanOrEqual(r.bytes, PictureSources.maxPageBytes)
        XCTAssertEqual(PictureSources.ogImage(html: r.html ?? "", pageURL: r.url!), "https://cdn.example.com/p.jpg")
        XCTAssertEqual(M2PictureStub.lastHeaders["User-Agent"], PictureFetcher.userAgent)
        XCTAssertEqual(M2PictureStub.lastHeaders["Accept-Language"], PictureFetcher.acceptLanguage)
        XCTAssertNil(M2PictureStub.lastHeaders["Cookie"])
    }

    func testPageFailuresAreToldApart() async {
        M2PictureStub.routes["https://www.shutter.example.com/x"] = .init(status: 403, mime: "text/html", body: Data("no".utf8))
        M2PictureStub.routes["https://pdf.example.com/x"] = .init(status: 200, mime: "application/pdf", body: Data("%PDF".utf8))
        let fetcher = PictureFetcher(protocolClasses: [M2PictureStub.self])
        let walled = await fetcher.pageDetailed("https://www.shutter.example.com/x")
        XCTAssertEqual(walled.error, .httpStatus)
        XCTAssertEqual(walled.http, 403, "a bot wall is http_status 403, never no_og_image")
        let pdf = await fetcher.pageDetailed("https://pdf.example.com/x")
        XCTAssertEqual(pdf.error, .wrongType)
        let refused = await fetcher.pageDetailed("http://plain.example.com/x")
        XCTAssertEqual(refused.error, .urlRefused)
    }

    // MARK: Helpers

    enum Pattern { case noise, flat, emblem }

    /// A PNG of `w` x `h`: random noise (a photo), one flat colour, or a small opaque dot on transparency.
    static func png(_ w: Int, _ h: Int, pattern: Pattern) -> Data? {
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        switch pattern {
        case .flat:
            ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        case .emblem:
            ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setFillColor(red: 0.6, green: 0.6, blue: 0.6, alpha: 1)
            ctx.fillEllipse(in: CGRect(x: w / 3, y: h / 3, width: w / 4, height: h / 4))
        case .noise:
            var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
            let step = 4
            for y in stride(from: 0, to: h, by: step) {
                for x in stride(from: 0, to: w, by: step) {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    let r = Double((seed >> 16) & 0xFF) / 255, g = Double((seed >> 24) & 0xFF) / 255, b = Double((seed >> 32) & 0xFF) / 255
                    ctx.setFillColor(red: r, green: g, blue: b, alpha: 1)
                    ctx.fill(CGRect(x: x, y: y, width: step, height: step))
                }
            }
        }
        guard let image = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}

/// Stub network for the page fetch; records the request headers.
final class M2PictureStub: URLProtocol, @unchecked Sendable {
    struct Response: Sendable {
        var status: Int
        var mime: String
        var body: Data
    }
    nonisolated(unsafe) static var routes: [String: Response] = [:]
    nonisolated(unsafe) static var lastHeaders: [String: String] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastHeaders = request.allHTTPHeaderFields ?? [:]
        let key = request.url?.absoluteString ?? ""
        guard let r = Self.routes[key] else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let headers = ["Content-Type": r.mime, "Content-Length": String(r.body.count)]
        let response = HTTPURLResponse(url: request.url!, statusCode: r.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // In chunks, as a network would deliver them.
        var offset = 0
        while offset < r.body.count {
            let end = min(r.body.count, offset + 16_384)
            client?.urlProtocol(self, didLoad: r.body.subdata(in: offset..<end))
            offset = end
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
