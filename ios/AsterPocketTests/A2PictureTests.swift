// Patch A2 X2 "show me…" pictures (PATCH_A2_PLAN P1-P3, D-X2-1). Pure rules plus the picture fetcher
// driven by a stub URLProtocol (no network). Nothing here says the picture renders on the glasses [HW C1].

import CoreGraphics
import ImageIO
import XCTest

final class A2PictureTests: XCTestCase {
    // MARK: Tool contract (P1)

    func testParseShowWithTitleAndQuery() throws {
        let r = try XCTUnwrap(PictureRequest.parse(#"{"action":"show","query":"the  Shard\nat night","wiki_title":"The Shard"}"#))
        XCTAssertEqual(r.action, .show)
        XCTAssertEqual(r.query, "the Shard at night")
        XCTAssertEqual(r.wikiTitle, "The Shard")
        XCTAssertEqual(PictureSources.route(r), .wikipedia(title: "The Shard"))
    }

    func testParseShowWithoutTitleIsTheProductRoute() throws {
        let r = try XCTUnwrap(PictureRequest.parse(#"{"action":"show","query":"Pret flat white"}"#))
        XCTAssertNil(r.wikiTitle)
        XCTAssertEqual(PictureSources.route(r), .product)
        XCTAssertEqual(PictureSources.productQuery(r.query!), "Pret flat white photo")
    }

    func testParseRefusesBadArguments() {
        XCTAssertNil(PictureRequest.parse(#"{"action":"zoom","query":"x"}"#))
        XCTAssertNil(PictureRequest.parse(#"{"action":"show"}"#))
        XCTAssertNil(PictureRequest.parse(#"{"action":"show","query":"   "}"#))
        XCTAssertNil(PictureRequest.parse("not json"))
    }

    func testParseDropsAnUnusableTitleAndKeepsTheQuery() throws {
        let r = try XCTUnwrap(PictureRequest.parse(#"{"action":"show","query":"a fox","wiki_title":"https://evil.example/x"}"#))
        XCTAssertNil(r.wikiTitle, "a URL is never a title")
        XCTAssertEqual(PictureSources.route(r), .product)
        let titleOnly = try XCTUnwrap(PictureRequest.parse(#"{"action":"show","wiki_title":"Red fox"}"#))
        XCTAssertEqual(titleOnly.query, "Red fox", "the title stands in for a missing query")
    }

    func testParseNextAndAgainCarryNoQuery() throws {
        let next = try XCTUnwrap(PictureRequest.parse(#"{"action":"next","query":"ignored"}"#))
        XCTAssertEqual(next.action, .next)
        XCTAssertNil(next.query)
        XCTAssertEqual(PictureRequest.parse(#"{"action":"again"}"#)?.action, .again)
    }

    func testParseCutsALongQuery() throws {
        let long = String(repeating: "word ", count: 60)
        let r = try XCTUnwrap(PictureRequest.parse(#"{"action":"show","query":"\#(long)"}"#))
        XCTAssertLessThanOrEqual(r.query!.count, PictureRequest.maxQuery)
    }

    func testToolOutputShapes() {
        XCTAssertEqual(PictureToolOutput.shown(index: 1, of: 3, caption: "The Shard", source: "Wikipedia"),
                       ["shown": true, "index": 1, "of": 3, "caption": "The Shard", "source": "Wikipedia"])
        XCTAssertEqual(PictureToolOutput.notShown(.lensOff), ["shown": false, "reason": "lens_off"])
        XCTAssertEqual(PictureToolOutput.notShown(.notFound)["reason"]?.stringValue, "not_found")
        XCTAssertEqual(PictureToolOutput.notShown(.notFound)["say"]?.stringValue, "No picture for that.",
                       "Patch M1: a miss is said at once (Patch M2 V4 wording, with retry:false)")
        XCTAssertEqual(PictureToolOutput.notShown(.failed)["reason"]?.stringValue, "failed")
    }

    func testLensGate() {
        XCTAssertTrue(PictureLensGate.mayTry(.available))
        XCTAssertTrue(PictureLensGate.mayTry(.dismissed))
        XCTAssertTrue(PictureLensGate.mayTry(.idle))
        XCTAssertFalse(PictureLensGate.mayTry(.hidden))
        XCTAssertFalse(PictureLensGate.mayTry(.cardsOff))
        XCTAssertFalse(PictureLensGate.mayTry(.lost(.thermal)))
    }

    // MARK: Sources (P2)

    func testWikiSearchURL() throws {
        let url = try XCTUnwrap(PictureSources.wikiSearchURL(query: "ripe avocado"))
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "en.wikipedia.org")
        XCTAssertEqual(url.path, "/w/rest.php/v1/search/page")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first(where: { $0.name == "q" })?.value, "ripe avocado")
        XCTAssertEqual(items.first(where: { $0.name == "limit" })?.value, "3")
    }

    func testWikimediaThumbRewrite() {
        let raw = "//upload.wikimedia.org/wikipedia/commons/thumb/a/ab/The_Shard.jpg/60px-The_Shard.jpg"
        XCTAssertEqual(PictureSources.wikimediaImage(raw, width: 330),
                       "https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/The_Shard.jpg/330px-The_Shard.jpg")
        XCTAssertEqual(PictureSources.wikimediaImage(raw, width: 5000)?.contains("/960px-"), true,
                       "Patch M2 V1: snapped to a standard bucket (330 / 500 / 960), never a computed width")
        let file = "https://upload.wikimedia.org/wikipedia/commons/a/ab/The_Shard.jpg"
        XCTAssertEqual(PictureSources.wikimediaImage(file, width: 330), file, "an original file is kept")
        XCTAssertNil(PictureSources.wikimediaImage("http://upload.wikimedia.org/x/60px-a.jpg", width: 330))
        XCTAssertNil(PictureSources.wikimediaImage("https://evil.example/thumb/60px-a.jpg", width: 330))
        XCTAssertNil(PictureSources.wikimediaImage(nil))
    }

    func testSummaryCandidate() throws {
        let ok = Data(#"{"type":"standard","title":"The Shard","thumbnail":{"source":"https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/S.jpg/330px-S.jpg"}}"#.utf8)
        let c = try XCTUnwrap(PictureSources.summaryCandidate(ok))
        XCTAssertEqual(c.caption, "The Shard")
        XCTAssertEqual(c.source, "Wikipedia")
        // Patch M3: the lead image is asked at the 500 px bucket (pictures were too small on the lens).
        XCTAssertEqual(c.locator, .image("https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/S.jpg/500px-S.jpg"))
        let disambiguation = Data(#"{"type":"disambiguation","title":"Shard","thumbnail":{"source":"https://upload.wikimedia.org/a.jpg"}}"#.utf8)
        XCTAssertNil(PictureSources.summaryCandidate(disambiguation))
        let foreign = Data(#"{"type":"standard","title":"X","thumbnail":{"source":"https://cdn.example.com/a.jpg"}}"#.utf8)
        XCTAssertNil(PictureSources.summaryCandidate(foreign))
    }

    func testSearchCandidatesKeepOnlyResultsWithAThumbnail() {
        let json = #"""
        {"pages":[
          {"title":"Avocado","thumbnail":{"url":"//upload.wikimedia.org/wikipedia/commons/thumb/1/11/A.jpg/60px-A.jpg"}},
          {"title":"Avocado toast"},
          {"title":"Hass avocado","thumbnail":{"url":"//upload.wikimedia.org/wikipedia/commons/thumb/2/22/H.jpg/60px-H.jpg"}},
          {"title":"Evil","thumbnail":{"url":"//evil.example/thumb/60px-E.jpg"}}
        ]}
        """#
        let c = PictureSources.searchCandidates(Data(json.utf8))
        XCTAssertEqual(c.map(\.caption), ["Avocado", "Hass avocado"])
        XCTAssertTrue(c.allSatisfy { if case .image(let u) = $0.locator { return u.contains("/500px-") }; return false },
                      "Patch M3: the 500 px bucket")
    }

    private func quickResult(sources: [QuickSource], image: QuickImage? = nil) -> QuickSearchResult {
        var r = QuickSearchResult(answer: "x", facts: [], unsure: false, sources: sources, live: false, searched: true,
                                  model: "m", serviceTier: nil, elapsedMs: 1)
        r.image = image
        return r
    }

    func testProductCandidatesOrderAndRules() {
        let r = quickResult(sources: [
            QuickSource(id: "s1", title: "Flat White | Pret", url: "https://www.pret.co.uk/en-GB/products/flat-white", feed: nil),
            QuickSource(id: "s2", title: "Costa", url: "https://www.costa.co.uk/menu", feed: nil,
                        imageURL: "https://img.costa.co.uk/fw.jpg"),
            QuickSource(id: "s3", title: "Plain", url: "http://plain.example/x", feed: nil, imageURL: "http://plain.example/a.jpg"),
        ], image: QuickImage(url: "https://images.pret.co.uk/fw.jpg", sourceId: "s1", width: nil, height: nil))
        let c = PictureSources.productCandidates(r, query: "pret flat white")
        XCTAssertEqual(c.count, 3)
        XCTAssertEqual(c[0].locator, .image("https://images.pret.co.uk/fw.jpg"))
        XCTAssertEqual(c[0].source, "pret.co.uk", "the source line names the page's site")
        XCTAssertEqual(c[1].locator, .image("https://img.costa.co.uk/fw.jpg"))
        XCTAssertEqual(c[2].locator, .page("https://www.pret.co.uk/en-GB/products/flat-white"), "then the top page's og:image")
        // Patch M2 V3: a candidate is captioned with its source's title, never the wearer's words over its picture.
        XCTAssertEqual(c[0].caption, "Flat White | Pret")
        XCTAssertEqual(c[1].caption, "Costa")
    }

    func testProductCandidatesWithNoImageUseTheTopPage() {
        let r = quickResult(sources: [QuickSource(id: "s1", title: "Shop", url: "https://shop.example.com/p/1", feed: nil)])
        XCTAssertEqual(PictureSources.productCandidates(r, query: "kettle").map(\.locator), [.page("https://shop.example.com/p/1")])
        XCTAssertTrue(PictureSources.productCandidates(quickResult(sources: []), query: "kettle").isEmpty)
    }

    func testMergedDropsRepeatsAndCapsAtThree() {
        let a = PictureCandidate(locator: .image("https://upload.wikimedia.org/a.jpg"), caption: "A", source: "Wikipedia")
        let b = PictureCandidate(locator: .image("https://upload.wikimedia.org/b.jpg"), caption: "B", source: "Wikipedia")
        let c = PictureCandidate(locator: .image("https://upload.wikimedia.org/c.jpg"), caption: "C", source: "Wikipedia")
        let d = PictureCandidate(locator: .image("https://upload.wikimedia.org/d.jpg"), caption: "D", source: "Wikipedia")
        XCTAssertEqual(PictureSources.merged([[a], [a, b, c, d]]).map(\.caption), ["A", "B", "C"])
    }

    func testCaptionAndSourceLine() {
        XCTAssertEqual(PictureSources.caption("pret flat white"), "Pret flat white")
        XCTAssertLessThanOrEqual(PictureSources.caption("the very tall glass skyscraper by the river in London").count,
                                 PictureSources.captionLimit)
        XCTAssertEqual(PictureSources.sourceLine("Wikipedia", index: 2, of: 3), "Wikipedia · 2 of 3")
        XCTAssertEqual(PictureSources.sourceLine("pret.co.uk", index: 1, of: 1), "pret.co.uk")
    }

    // MARK: og:image (bounded meta scan)

    private let page = URL(string: "https://www.pret.co.uk/en-GB/products/flat-white")!

    func testOgImageAbsolute() {
        let html = #"<html><head><meta property="og:image" content="https://images.pret.co.uk/fw.jpg"></head></html>"#
        XCTAssertEqual(PictureSources.ogImage(html: html, pageURL: page), "https://images.pret.co.uk/fw.jpg")
    }

    func testOgImageRelativeResolvesAgainstThePage() {
        let html = #"<head><META PROPERTY='og:image' CONTENT='/img/fw.jpg?w=800&amp;q=80'></head>"#
        XCTAssertEqual(PictureSources.ogImage(html: html, pageURL: page), "https://www.pret.co.uk/img/fw.jpg?w=800&q=80")
    }

    func testOgImagePriorityAndTwitterFallback() {
        let both = #"<head><meta name="twitter:image" content="https://a.example.com/t.jpg"><meta property="og:image" content="https://a.example.com/o.jpg"><meta property="og:image:secure_url" content="https://a.example.com/s.jpg"></head>"#
        XCTAssertEqual(PictureSources.ogImage(html: both, pageURL: page), "https://a.example.com/s.jpg")
        let twitter = #"<head><meta name=twitter:image content=https://a.example.com/t.jpg></head>"#
        XCTAssertEqual(PictureSources.ogImage(html: twitter, pageURL: page), "https://a.example.com/t.jpg")
    }

    func testOgImageRefusesUnsafeURLs() {
        for bad in ["http://a.example.com/o.jpg", "https://127.0.0.1/o.jpg", "https://localhost/o.jpg",
                    "https://a.example.com/logo.svg", "javascript:alert(1)", "https://user:pw@a.example.com/o.jpg"] {
            let html = #"<head><meta property="og:image" content="\#(bad)"></head>"#
            XCTAssertNil(PictureSources.ogImage(html: html, pageURL: page), bad)
        }
    }

    func testOgImageIgnoresTheBody() {
        let html = #"<head><title>x</title></head><body><meta property="og:image" content="https://a.example.com/o.jpg"></body>"#
        XCTAssertNil(PictureSources.ogImage(html: html, pageURL: page))
    }

    func testOgImageScanIsBounded() {
        let filler = String(repeating: "<meta name=\"x\" content=\"y\">", count: PictureSources.maxMetaTags + 5)
        let html = "<head>" + filler + #"<meta property="og:image" content="https://a.example.com/o.jpg"></head>"#
        XCTAssertNil(PictureSources.ogImage(html: html, pageURL: page), "past the tag cap nothing is read")
    }

    // MARK: Picture set (next / again)

    private func item(_ n: Int) -> PictureItem {
        PictureItem(image: LensImageRef(key: "pic:\(n)", sourceURL: "https://upload.wikimedia.org/\(n).jpg", width: 300, height: 200),
                    caption: "P\(n)", source: "Wikipedia")
    }

    func testPictureSetSteps() {
        let set = PictureSet(items: [item(1), item(2), item(3)], position: 0)
        XCTAssertEqual(set.step(.show, lensPosition: nil), .show(start: 0))
        XCTAssertEqual(set.step(.next, lensPosition: nil), .show(start: 1))
        XCTAssertEqual(set.step(.next, lensPosition: 1), .show(start: 2), "the lens page wins over the last shown")
        XCTAssertEqual(set.step(.next, lensPosition: 2), .noMore)
        XCTAssertEqual(set.step(.again, lensPosition: 2), .show(start: 2))
        XCTAssertEqual(set.step(.again, lensPosition: nil), .show(start: 0))
        XCTAssertEqual(PictureSet(items: []).step(.again, lensPosition: nil), .noMore)
    }

    func testPictureSetPagesNameTheirPlace() {
        let set = PictureSet(items: [item(1), item(2), item(3)])
        let pages = set.contents(from: 1)
        XCTAssertEqual(pages.count, 2)
        guard case .picture(let caption, _, _, let index, let of) = pages[0] else { return XCTFail() }
        XCTAssertEqual(caption, "P2")
        XCTAssertEqual(index, 2)
        XCTAssertEqual(of, 3)
        XCTAssertTrue(set.contents(from: 3).isEmpty)
    }

    // MARK: Lens (P3)

    private func picture(index: Int = 1, of: Int = 3) -> LensContent {
        .picture(caption: "The Shard", source: "Wikipedia", image: item(1).image, index: index, of: of)
    }

    func testPictureKindAndRail() {
        XCTAssertEqual(picture().kindName, "picture")
        XCTAssertFalse(picture().isPinnedKind)
        // Patch M4 (visuals-m4 SPEC §4.3): Bigger · Next, and Bigger · Done on the last picture (was Done · Next).
        XCTAssertEqual(LensFrames.restingRail(for: picture(index: 1, of: 3), hasSources: false),
                       LensRail(.listening, primary: .bigger, secondary: .next))
        XCTAssertEqual(LensFrames.restingRail(for: picture(index: 3, of: 3), hasSources: false),
                       LensRail(.listening, primary: .bigger, secondary: .done), "no Next on the last picture")
        XCTAssertEqual(LensFrames.pictureRail(index: 1, of: 1).secondary, .done)
    }

    func testPictureFitUnderTheZoneRule() throws {
        // 600 − 28 − 80 rail − 10 − (6 + 40 + 6 + 32) − 240 = 158 px at Lens position Low.
        XCTAssertEqual(PictureFrameFit.height(lift: 0, railHeight: 80, noteRows: 0), 158)
        XCTAssertEqual(PictureFrameFit.height(lift: 48, railHeight: 80, noteRows: 0), 110)
        XCTAssertEqual(PictureFrameFit.height(lift: 0, railHeight: HeightEstimator.stackedRailHeight, noteRows: 0), 108)
        XCTAssertNil(PictureFrameFit.height(lift: 48, railHeight: HeightEstimator.stackedRailHeight, noteRows: 1))
        let fit = PictureFrameFit.fitted(imageWidth: 360, imageHeight: 240, boxHeight: 158)
        XCTAssertEqual(fit.height, 158)
        XCTAssertEqual(fit.width, 237)
        let tall = PictureFrameFit.fitted(imageWidth: 100, imageHeight: 400, boxHeight: 120)
        XCTAssertEqual(tall.height, 120)
        XCTAssertEqual(tall.width, 30)
    }

    func testPictureFrameNeverCrossesTheHardTop() {
        for lift in [0.0, 24, 48] {
            for stacked in [false, true] {
                for note in [nil, LensNote(nil, "Phone mic", channel: .status)] {
                    var f = LensFrames.card(id: "c_p", picture(), rail: LensFrames.pictureRail(index: 1, of: 3), note: note, lift: lift)
                    f.stackedRail = stacked
                    let estimate = HeightEstimator.estimate(f)
                    if HeightEstimator.pictureHeight(f) != nil {
                        XCTAssertGreaterThanOrEqual(estimate.top, LensMetrics.hardTop - 0.5, "lift \(lift) stacked \(stacked)")
                    }
                }
            }
        }
    }

    func testPicturePlateFallbackRows() {
        let lines = LensPlateLayout.lines(for: picture(index: 2, of: 3))
        XCTAssertEqual(lines.map(\.main.text), ["The Shard", "Wikipedia · 2 of 3"])
        XCTAssertNotNil(lines[0].image, "the small picture sits at the end of the caption row")
        XCTAssertEqual(CardText.lines(of: picture()), ["The Shard", "Wikipedia"])
        XCTAssertGreaterThan(CardValidator.visibleCharacters(picture()), 0)
        XCTAssertLessThanOrEqual(CardValidator.visibleCharacters(picture()), LensBudget.card)
    }

    func testPictureCardLivesSixtySecondsEvenWhenPaged() {
        let frame = LensFrames.card(id: "c_p", picture(), rail: LensFrames.pictureRail(index: 1, of: 3))
        let pinned = LensCardSlot(card: frame, sentAt: 100, pinned: true, position: 0, total: 3)
        XCTAssertEqual(LensFrameDeriver.cardDeadline(slot: pinned, speechEndedAt: nil, words: 3, scale: .standard), 160)
        XCTAssertEqual(LensFrameDeriver.pinnedDeadline(slot: pinned, lastInputAt: 130), 190, "each page change restarts the 60 s")
    }

    // MARK: Sizes and downsizing

    func testSendHealthDownsizesAfterTwoFailuresInARow() {
        var h = PictureSendHealth()
        // Patch M3: 480 px / 64 KB, stepping down to 320 px / 32 KB (never 160 px).
        XCTAssertEqual(h.maxSide, 480)
        XCTAssertEqual(h.maxBytes, 64_000)
        XCTAssertFalse(h.record(sent: false))
        XCTAssertFalse(h.record(sent: true), "a success resets the count")
        XCTAssertFalse(h.record(sent: false))
        XCTAssertTrue(h.record(sent: false), "the second failure in a row switches once")
        XCTAssertFalse(h.record(sent: false))
        XCTAssertEqual(h.maxSide, 320)
        XCTAssertEqual(h.maxBytes, 32_000)
    }

    func testDownscaleToThePictureSize() throws {
        let data = try XCTUnwrap(Self.jpeg(width: 1200, height: 800))
        let big = try LensImageFetcher.downscale(data, maxSide: LensImagePolicy.pictureMaxSide, maxBytes: LensImagePolicy.pictureMaxJPEGBytes)
        XCTAssertLessThanOrEqual(max(big.width, big.height), 480)
        XCTAssertLessThanOrEqual(big.jpeg.count, 64_000)
        let small = try LensImageFetcher.downscale(data)
        XCTAssertLessThanOrEqual(max(small.width, small.height), 160, "the fact-card size is unchanged")
        XCTAssertLessThanOrEqual(small.jpeg.count, 16_000)
    }

    static func jpeg(width: Int, height: Int) -> Data? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        for i in 0..<12 {
            ctx.setFillColor(red: CGFloat(i) / 12, green: CGFloat(12 - i) / 12, blue: 0.5, alpha: 1)
            ctx.fill(CGRect(x: i * width / 12, y: 0, width: width / 12 + 1, height: height))
        }
        guard let image = ctx.makeImage() else { return nil }
        return LensImageFetcher.jpegData(image, quality: 0.9)
    }

    // MARK: Fetcher (stub network)

    override func tearDown() {
        A2PictureStub.routes = [:]
        super.tearDown()
    }

    private var fetcher: PictureFetcher { PictureFetcher(protocolClasses: [A2PictureStub.self]) }

    func testWikiJSONFetch() async throws {
        let url = URL(string: "https://en.wikipedia.org/api/rest_v1/page/summary/The_Shard")!
        A2PictureStub.routes[url.absoluteString] = .init(status: 200, mime: "application/json; charset=utf-8", body: Data("{}".utf8))
        let data = try await fetcher.wikiJSON(url)
        XCTAssertEqual(data, Data("{}".utf8))
        XCTAssertNil(A2PictureStub.lastCookie, "no cookies are sent")
    }

    func testWikiJSONRefusesOtherHostsAndTypes() async {
        do {
            _ = try await fetcher.wikiJSON(URL(string: "https://evil.example/api")!)
            XCTFail("another host is refused")
        } catch { XCTAssertEqual(error as? PictureFetchError, .urlRefused) }
        let url = URL(string: "https://en.wikipedia.org/w/rest.php/v1/search/page?q=x&limit=3")!
        A2PictureStub.routes[url.absoluteString] = .init(status: 200, mime: "text/html", body: Data("<html>".utf8))
        do {
            _ = try await fetcher.wikiJSON(url)
            XCTFail("HTML is not JSON")
        } catch { XCTAssertEqual(error as? PictureFetchError, .wrongType) }
    }

    func testWikiJSONAllowsCommons() async throws {
        let url = try XCTUnwrap(PictureSources.commonsSearchURL(query: "fan tuan"))
        A2PictureStub.routes[url.absoluteString] = .init(status: 200, mime: "application/json", body: Data("{}".utf8))
        let data = try await fetcher.wikiJSON(url)
        XCTAssertEqual(data, Data("{}".utf8))
    }

    func testPageFetchCapsAndTypes() async throws {
        let ok = "https://www.pret.co.uk/p"
        A2PictureStub.routes[ok] = .init(status: 200, mime: "text/html; charset=utf-8",
                                         body: Data(#"<head><meta property="og:image" content="/i.jpg"></head>"#.utf8))
        let got = try await fetcher.page(ok)
        XCTAssertEqual(PictureSources.ogImage(html: got.html, pageURL: got.url), "https://www.pret.co.uk/i.jpg")

        let big = "https://big.example.com/p"
        A2PictureStub.routes[big] = .init(status: 200, mime: "text/html",
                                          body: Data(repeating: 0x61, count: PictureSources.maxPageBytes + 10))
        // Patch M2 V6: a large page is no longer refused; only its first 256 KB (the head) is read.
        let head = try await fetcher.page(big)
        XCTAssertEqual(head.html.utf8.count, PictureSources.maxPageBytes)
        let pdf = "https://doc.example.com/p"
        A2PictureStub.routes[pdf] = .init(status: 200, mime: "application/pdf", body: Data("x".utf8))
        do { _ = try await fetcher.page(pdf); XCTFail("only text/html") } catch {
            XCTAssertEqual(error as? PictureFetchError, .wrongType)
        }
        do { _ = try await fetcher.page("http://plain.example.com/p"); XCTFail("https only") } catch {
            XCTAssertEqual(error as? PictureFetchError, .urlRefused)
        }
        let missing = "https://gone.example.com/p"
        A2PictureStub.routes[missing] = .init(status: 404, mime: "text/html", body: Data())
        do { _ = try await fetcher.page(missing); XCTFail("404") } catch {
            XCTAssertEqual(error as? PictureFetchError, .httpStatus)
        }
    }
}

/// Patch M1 (hardware log 2 Oct 03:24: picture_lookup 8.4 s / 5.1 s, nothing shown): Wikimedia search with
/// pictures first, the source pages' og:image after, domains that never expose a picture skipped, every
/// step under a deadline, and a spoken miss.
final class PatchM1PictureTests: XCTestCase {
    private let wiki1 = "https://upload.wikimedia.org/wikipedia/commons/thumb/1/11/F.jpg/330px-F.jpg"

    func testPageImagesSearchURL() throws {
        let url = try XCTUnwrap(PictureSources.pageImagesSearchURL(query: "Taiwanese breakfast"))
        XCTAssertEqual(url.host, "en.wikipedia.org")
        XCTAssertEqual(url.path, "/w/api.php")
        let q = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(q["generator"], "search")
        XCTAssertEqual(q["gsrsearch"], "Taiwanese breakfast")
        XCTAssertEqual(q["prop"], "pageimages")
        XCTAssertEqual(q["pithumbsize"], "500", "Patch M3: the 500 px bucket")
        XCTAssertEqual(q["gsrlimit"], "3")
    }

    func testCommonsSearchURL() throws {
        let url = try XCTUnwrap(PictureSources.commonsSearchURL(query: "fan tuan"))
        XCTAssertEqual(url.host, "commons.wikimedia.org")
        let q = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(q["gsrnamespace"], "6", "files only")
        XCTAssertEqual(q["gsrsearch"], "fan tuan filetype:bitmap")
        XCTAssertEqual(q["prop"], "imageinfo")
        XCTAssertNil(PictureSources.commonsSearchURL(query: "   "))
    }

    func testPageImagesCandidatesInSearchOrderWithPicturesOnly() {
        let json = #"""
        {"query":{"pages":[
          {"title":"Fan tuan","index":2,"thumbnail":{"source":"https://upload.wikimedia.org/wikipedia/commons/thumb/2/22/T.jpg/330px-T.jpg"}},
          {"title":"Taiwanese cuisine","index":1,"thumbnail":{"source":"https://upload.wikimedia.org/wikipedia/commons/thumb/1/11/C.jpg/330px-C.jpg"}},
          {"title":"Soy milk","index":3},
          {"title":"Evil","index":4,"thumbnail":{"source":"https://evil.example/x.jpg"}}
        ]}}
        """#
        let c = PictureSources.pageImagesCandidates(Data(json.utf8))
        XCTAssertEqual(c.map(\.caption), ["Taiwanese cuisine", "Fan tuan"])
        XCTAssertTrue(c.allSatisfy { $0.source == "Wikipedia" })
        XCTAssertTrue(PictureSources.pageImagesCandidates(Data("{}".utf8)).isEmpty)
        XCTAssertTrue(PictureSources.pageImagesCandidates(Data("not json".utf8)).isEmpty)
    }

    func testCommonsCandidatesBitmapsOnly() {
        let json = #"""
        {"query":{"pages":[
          {"title":"File:A.jpg","index":1,"imageinfo":[{"mime":"image/jpeg","thumburl":"https://upload.wikimedia.org/wikipedia/commons/thumb/a/aa/A.jpg/330px-A.jpg","url":"https://upload.wikimedia.org/wikipedia/commons/a/aa/A.jpg"}]},
          {"title":"File:B.pdf","index":2,"imageinfo":[{"mime":"application/pdf","thumburl":"https://upload.wikimedia.org/x/330px-B.jpg"}]},
          {"title":"File:C.png","index":3,"imageinfo":[{"mime":"image/png","thumburl":"https://cdn.example.com/C.png"}]}
        ]}}
        """#
        let c = PictureSources.commonsCandidates(Data(json.utf8))
        XCTAssertEqual(c.count, 1)
        XCTAssertEqual(c.first?.locator, .image("https://upload.wikimedia.org/wikipedia/commons/thumb/a/aa/A.jpg/330px-A.jpg"))
        XCTAssertEqual(c.first?.caption, "A", "the file's own title, never the wearer's words")
        XCTAssertEqual(c.first?.source, "Wikimedia Commons")
    }

    /// Patch M1 review: a Commons hit is captioned with what the file is, not with what the wearer asked for.
    func testCommonsCaptionIsTheFileTitle() {
        XCTAssertEqual(PictureSources.commonsCaption("File:Red_panda.jpg"), "Red panda")
        XCTAssertEqual(PictureSources.commonsCaption("File:fan tuan breakfast.JPEG"), "Fan tuan breakfast")
        XCTAssertEqual(PictureSources.commonsCaption("File:.jpg"), "Wikimedia Commons")
        XCTAssertEqual(PictureSources.commonsCaption(nil), "Wikimedia Commons")
        let json = #"{"query":{"pages":[{"title":"File:Taipei_101_at_night.jpg","index":1,"imageinfo":[{"mime":"image/jpeg","thumburl":"https://upload.wikimedia.org/wikipedia/commons/thumb/a/aa/T.jpg/330px-T.jpg"}]}]}}"#
        XCTAssertEqual(PictureSources.commonsCandidates(Data(json.utf8)).first?.caption, "Taipei 101 at night")
    }

    func testDomainsThatNeverExposeAPictureAreSkipped() {
        XCTAssertTrue(PictureSources.neverHasImage("https://www.shutterstock.com/search/fan-tuan"))
        XCTAssertTrue(PictureSources.neverHasImage("https://stock.adobe.com/search?k=x"))
        XCTAssertFalse(PictureSources.neverHasImage("https://www.adobe.com/products/photoshop.html"))
        XCTAssertFalse(PictureSources.neverHasImage("https://www.pret.co.uk/en-GB"))
        var r = QuickSearchResult(answer: "x", facts: [], unsure: false, sources: [
            QuickSource(id: "s1", title: "Stock", url: "https://www.shutterstock.com/search/fan-tuan", feed: nil,
                        imageURL: "https://image.shutterstock.com/a.jpg"),
            QuickSource(id: "s2", title: "Panorama", url: "https://www.taiwan-panorama.com/en/Articles/1", feed: nil),
            QuickSource(id: "s3", title: "Blog", url: "https://food.example.com/fan-tuan", feed: nil),
        ], live: false, searched: true, model: "m", serviceTier: nil, elapsedMs: 1)
        r.image = nil
        let c = PictureSources.productCandidates(r, query: "fan tuan")
        XCTAssertEqual(c.map(\.locator), [.page("https://www.taiwan-panorama.com/en/Articles/1"), .page("https://food.example.com/fan-tuan")],
                       "every usable source page is tried (in parallel), never a stock library")
    }

    // MARK: Discovery order and deadlines

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _quickStarted = false
        private var _quickCancelled = false
        var quickStarted: Bool { lock.lock(); defer { lock.unlock() }; return _quickStarted }
        var quickCancelled: Bool { lock.lock(); defer { lock.unlock() }; return _quickCancelled }
        func started() { lock.lock(); _quickStarted = true; lock.unlock() }
        func cancelled() { lock.lock(); _quickCancelled = true; lock.unlock() }
    }

    private func pageImagesJSON(_ title: String) -> Data {
        Data(#"{"query":{"pages":[{"title":"\#(title)","index":1,"thumbnail":{"source":"\#(wiki1)"}}]}}"#.utf8)
    }

    private static func quickResult(_ url: String) -> QuickSearchResult {
        QuickSearchResult(answer: "x", facts: [], unsure: false,
                          sources: [QuickSource(id: "s1", title: "Shop", url: url, feed: nil)],
                          live: false, searched: true, model: "m", serviceTier: nil, elapsedMs: 1)
    }

    func testWikimediaFirstForAWikiTitleAndTheQuickSearchIsCancelled() async {
        let calls = Calls()
        let json = pageImagesJSON("Flat white")
        let out = await PictureDiscovery.candidates(
            for: PictureRequest(action: .show, query: "flat white", wikiTitle: "Flat white"),
            wikiJSON: { url in url.path == "/w/api.php" && url.host == "en.wikipedia.org" ? json : nil },
            quick: { _ in
                calls.started()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { calls.cancelled() }
                return Self.quickResult("https://www.pret.co.uk/p")
            })
        XCTAssertEqual(out.route, "wikimedia")
        // Patch M3: page images are asked at the 500 px bucket.
        XCTAssertEqual(out.candidates.first?.locator, .image(wiki1.replacingOccurrences(of: "/330px-", with: "/500px-")))
        XCTAssertEqual(out.candidates.first?.caption, "Flat white")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(calls.quickStarted, "the web route starts in parallel")
        XCTAssertTrue(calls.quickCancelled, "and is cancelled once Wikimedia has a picture")
    }

    /// Patch M1 review: with no `wiki_title` (a product or shop item) the product route leads, as in the base.
    func testProductFirstWithoutAWikiTitle() async {
        let json = pageImagesJSON("Flat white")
        let out = await PictureDiscovery.candidates(
            for: PictureRequest(action: .show, query: "pret flat white", wikiTitle: nil),
            wikiJSON: { _ in json },
            quick: { _ in Self.quickResult("https://www.pret.co.uk/p") })
        XCTAssertEqual(out.route, "product")
        XCTAssertEqual(out.candidates.map(\.locator), [.page("https://www.pret.co.uk/p")])
    }

    /// Patch M1 review: with no `wiki_title` and no product picture, Wikimedia (already fetched) is the fallback.
    func testWikimediaFallbackWithoutAWikiTitle() async {
        let json = pageImagesJSON("Flat white")
        let out = await PictureDiscovery.candidates(
            for: PictureRequest(action: .show, query: "pret flat white", wikiTitle: nil),
            wikiJSON: { url in url.path == "/w/api.php" && url.host == "en.wikipedia.org" ? json : nil },
            quick: { _ in nil })
        XCTAssertEqual(out.route, "wikimedia")
        XCTAssertEqual(out.candidates.first?.caption, "Flat white")
    }

    func testProductPagesWhenWikimediaHasNothing() async {
        let out = await PictureDiscovery.candidates(
            for: PictureRequest(action: .show, query: "pret flat white", wikiTitle: nil),
            wikiJSON: { _ in Data(#"{"query":{"pages":[]}}"#.utf8) },
            quick: { q in
                XCTAssertEqual(q, "pret flat white photo")
                return Self.quickResult("https://www.pret.co.uk/p")
            })
        XCTAssertEqual(out.route, "product")
        XCTAssertEqual(out.candidates.map(\.locator), [.page("https://www.pret.co.uk/p")])
    }

    func testSummaryLeadsForAWikiTitle() async {
        let summary = Data(#"{"type":"standard","title":"The Shard","thumbnail":{"source":"https://upload.wikimedia.org/wikipedia/commons/thumb/a/ab/S.jpg/330px-S.jpg"}}"#.utf8)
        let search = pageImagesJSON("Shard")
        let out = await PictureDiscovery.candidates(
            for: PictureRequest(action: .show, query: "the Shard", wikiTitle: "The Shard"),
            wikiJSON: { url in url.path.contains("/page/summary/") ? summary : (url.host == "en.wikipedia.org" ? search : nil) },
            quick: { _ in nil })
        XCTAssertEqual(out.candidates.map(\.caption), ["The Shard", "Shard"])
    }

    func testFailsFastWhenEverySourceIsSlow() async {
        let started = Date()
        let out = await PictureDiscovery.candidates(
            for: PictureRequest(action: .show, query: "fan tuan", wikiTitle: nil),
            wikiJSON: { _ in
                // Ignores cancellation on purpose: the deadline must still hold.
                let until = Date().addingTimeInterval(3)
                while Date() < until { try? await Task.sleep(nanoseconds: 50_000_000) }
                return nil
            },
            quick: { _ in
                let until = Date().addingTimeInterval(3)
                while Date() < until { try? await Task.sleep(nanoseconds: 50_000_000) }
                return nil
            },
            wikiBudget: 0.3, quickBudget: 0.6)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(out.route, "none")
        XCTAssertTrue(out.candidates.isEmpty)
        XCTAssertLessThan(elapsed, 1.5, "the ask ends at its deadline, not when the slow fetch gives up")
    }

    func testDeadlineReturnsTheValueOrNil() async {
        let fast = await PictureDeadline.run(seconds: 1) { 42 }
        XCTAssertEqual(fast, 42)
        let slow = await PictureDeadline.run(seconds: 0.1) { () -> Int in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            return 7
        }
        XCTAssertNil(slow)
    }

    func testBudgets() {
        XCTAssertEqual(PictureDiscovery.fetchBudget, 1.5, "Patch M2 V4: 1.5 s image fetches, 5 s whole ask")
        XCTAssertLessThanOrEqual(PictureDiscovery.wikiBudget, PictureDiscovery.fetchBudget)
        XCTAssertLessThanOrEqual(PictureDiscovery.totalBudget, 6, "never the 8.4 s of the hardware log")
    }
}

/// Per-URL stub responses for the picture fetcher (no network).
final class A2PictureStub: URLProtocol, @unchecked Sendable {
    struct Response: Sendable {
        var status: Int
        var mime: String
        var body: Data
    }
    nonisolated(unsafe) static var routes: [String: Response] = [:]
    nonisolated(unsafe) static var lastCookie: String?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastCookie = request.value(forHTTPHeaderField: "Cookie")
        let key = request.url?.absoluteString ?? ""
        guard let r = Self.routes[key] else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let headers = ["Content-Type": r.mime, "Content-Length": String(r.body.count)]
        let response = HTTPURLResponse(url: request.url!, statusCode: r.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: r.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
