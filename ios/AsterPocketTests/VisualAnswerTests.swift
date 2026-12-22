// Visual answers: the fact card, quick-result facts and images, and the image policy / fetcher
// (BIG_ROUND_PLAN §2 (3), §5 V). Owner: V. Pure logic only; nothing here proves anything about
// the glasses (whether `Image(image:)` renders at all is CHART_SPEC C1).

import CoreGraphics
import ImageIO
import XCTest

final class VisualAnswerTests: XCTestCase {
    private func ctx(sources: [SearchSourceRef] = []) -> CardValidationContext {
        var c = CardValidationContext()
        c.sources = sources
        c.locale = Locale(identifier: "en_GB")
        return c
    }

    private let pret = SearchSourceRef(id: "s1", title: "Flat White | Pret A Manger", url: "https://www.pret.co.uk/en-GB/products/flat-white",
                                       domain: "pret.co.uk")

    private func fact(_ title: String, label: String? = "Flat white · Pret", sources: [String]? = ["s1"]) -> ShowCardArgs {
        ShowCardArgs(kind: "fact", title: title, sourceIds: sources, label: label)
    }

    // MARK: Fact rules

    func testValidFactCarriesValueLabelAndSourceName() {
        let out = CardValidator.validate(fact("£4.50"), context: ctx(sources: [pret]),
                                         evidence: CardEvidence(texts: ["A flat white at Pret costs £4.50 in London."]))
        guard case .valid(let card) = out, case .fact(let v, let l, let p, let img) = card.content else {
            return XCTFail("expected a fact card, got \(out)")
        }
        XCTAssertEqual(card.kind, .fact)
        XCTAssertEqual(v, "£4.50")
        XCTAssertEqual(l, "Flat white · Pret")
        XCTAssertEqual(p?.text, "Pret A Manger", "the site-name segment of the page title")
        XCTAssertEqual(p?.glyph, .globeWesternHemisphere)
        XCTAssertNil(img, "the validator never attaches an image; the app does after fetching")
        XCTAssertEqual(LensFrames.restingRail(for: card.content, hasSources: false).secondary, .sources)
    }

    func testFactValueTooLongIsRefusedNeverCut() {
        // Track cal (s1023 C3, Critique M12): words beside the number move to the label; the number is never cut.
        let out = CardValidator.validate(fact("£4.50 per cup today"), context: ctx(sources: [pret]),
                                         evidence: CardEvidence(texts: ["£4.50"]))
        guard case .valid(let card) = out, case .fact(let v, let l, _, _) = card.content else { return XCTFail("\(out)") }
        XCTAssertEqual(v, "£4.50")
        XCTAssertTrue(l.hasPrefix("Per cup today"), l)
        // A number that does not fit the value budget is still refused, never cut.
        XCTAssertEqual(CardValidator.validate(fact("£1,234,567.89"), context: ctx(sources: [pret]),
                                              evidence: CardEvidence(texts: ["£1,234,567.89"])), .notSent(.invalid))
    }

    func testInventedNumberIsRefused() {
        let out = CardValidator.validate(fact("£3.95"), context: ctx(sources: [pret]),
                                         evidence: CardEvidence(texts: ["A flat white costs £4.50."]))
        XCTAssertEqual(out, .notSent(.invalid))
    }

    func testNumberWithoutEvidenceIsRefused() {
        XCTAssertEqual(CardValidator.validate(fact("£4.50"), context: ctx(sources: [pret])), .notSent(.invalid))
    }

    func testNumberFromTheWearersWordsIsAllowed() {
        let out = CardValidator.validate(fact("42 km", label: "Marathon distance", sources: nil), context: ctx(),
                                         evidence: CardEvidence(texts: ["is a marathon really 42 km"]))
        guard case .valid(let card) = out, case .fact(_, _, let p, _) = card.content else { return XCTFail("\(out)") }
        XCTAssertNil(p, "no source id → no provenance (never invented)")
        XCTAssertNil(LensFrames.restingRail(for: card.content, hasSources: true).secondary)
    }

    func testWordFactNeedsThreeWordsOrFewer() {
        let ok = CardValidator.validate(fact("Canberra", label: "Capital of Australia", sources: nil), context: ctx(), evidence: nil)
        guard case .valid(let c) = ok, case .fact = c.content else { return XCTFail("\(ok)") }
        let long = CardValidator.validate(fact("No it is not", label: "Pret", sources: nil), context: ctx(), evidence: nil)
        XCTAssertEqual(long, .notSent(.invalid))
    }

    func testLabelIsCutAtAWord() {
        let out = CardValidator.validate(fact("£4.50", label: "Large oat flat white with an extra shot at Pret"),
                                         context: ctx(sources: [pret]), evidence: CardEvidence(texts: ["£4.50"]))
        guard case .valid(let card) = out, case .fact(_, let l, _, _) = card.content else { return XCTFail("\(out)") }
        XCTAssertLessThanOrEqual(LensText.visibleLength(l), 26)
        XCTAssertTrue(l.hasSuffix("…"))
        XCTAssertTrue(card.trimmed.contains("label"))
    }

    func testMissingLabelBecomesAnAnswerWithTheValueAsHero() {
        let out = CardValidator.validate(fact("£4.50", label: nil), context: ctx(sources: [pret]),
                                         evidence: CardEvidence(texts: ["£4.50"]))
        guard case .valid(let card) = out, case .answer(let hero, _, _) = card.content else { return XCTFail("\(out)") }
        XCTAssertEqual(hero, "£4.50")
        XCTAssertEqual(card.kind, .answer)
    }

    func testMemoryDisclosureWinsOverTheSource() {
        var c = ctx(sources: [pret])
        c.memory = [MemoryItem(id: "m1", fact: "My locker is 214", savedAt: nil)]
        let args = ShowCardArgs(kind: "fact", title: "214", sourceIds: ["s1"], memoryIds: ["m1"], label: "Your locker")
        let out = CardValidator.validate(args, context: c, evidence: CardEvidence(texts: ["My locker is 214"]))
        guard case .valid(let card) = out, case .fact(_, _, let p?, _) = card.content else { return XCTFail("\(out)") }
        XCTAssertTrue(p.isMemoryDisclosure)
    }

    func testSourceNameRules() {
        XCTAssertEqual(CardValidator.sourceName(title: "Met Office", fallback: "metoffice.gov.uk"), "Met Office")
        XCTAssertEqual(CardValidator.sourceName(title: "Flat White | Pret A Manger", fallback: "pret.co.uk"), "Pret A Manger")
        XCTAssertEqual(CardValidator.sourceName(title: "An extremely long page title that will never fit anywhere at all",
                                                fallback: "example.co.uk"), "example.co.uk")
        XCTAssertNil(CardValidator.sourceName(title: "", fallback: nil))
    }

    func testFactPlateLinesAndHeight() {
        let ref = LensImageRef(key: "img:1", sourceURL: "https://a.example.com/x.jpg", width: 120, height: 120)
        let content = LensContent.fact(value: "£4.50", label: "Flat white · Pret", provenance: .sources("Pret A Manger", more: 0),
                                       image: ref)
        let lines = LensPlateLayout.lines(for: content)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0].main.style, .heading)
        XCTAssertEqual(lines[0].image, ref, "the image sits on the value row")
        XCTAssertEqual(LensPlateLayout.strings(for: content), ["£4.50", "Flat white · Pret", "Pret A Manger"])
        let frame = LensFrames.card(id: "f", content, rail: LensFrames.restingRail(for: content, hasSources: false))
        XCTAssertTrue(HeightEstimator.estimate(frame).meetsSoftTarget)
        XCTAssertEqual(CardValidator.visibleCharacters(content), 5 + 17 + 13)
    }

    // MARK: Quick result (contract 2)

    private func quickJSON(fact: String = #"{"value":"£4.50","label":"Flat white · Pret"}"#, unsure: Bool = false,
                           image: String = #"{"url":"https://img.pret.co.uk/fw.jpg","sourceId":"s1","width":400}"#) -> JSONValue {
        let raw = """
        {"answer":"A flat white at Pret is £4.50.","facts":["£4.50 flat white"],"unsure":\(unsure),"searched":true,
         "sources":[{"id":"s1","title":"Flat White | Pret A Manger","url":"https://www.pret.co.uk/fw","image":"https://img.pret.co.uk/s1.jpg"},
                    {"id":"s2","title":"Other","url":"https://other.example.com/","image":"http://insecure.example.com/x.jpg"}],
         "fact":\(fact),"image":\(image)}
        """
        return JSONValue.decode(Data(raw.utf8))!
    }

    func testParserReadsFactImageAndSourceImages() throws {
        let r = try XCTUnwrap(QuickSearchParser.parse(quickJSON()))
        XCTAssertEqual(r.fact, QuickFact(value: "£4.50", label: "Flat white · Pret"))
        XCTAssertEqual(r.image?.url, "https://img.pret.co.uk/fw.jpg")
        XCTAssertEqual(r.image?.sourceId, "s1")
        XCTAssertEqual(r.image?.width, 400)
        XCTAssertNil(r.image?.height)
        XCTAssertEqual(r.sources[0].imageURL, "https://img.pret.co.uk/s1.jpg")
        XCTAssertNil(r.sources[1].imageURL, "http images are dropped")
        XCTAssertEqual(r.factImageURL, "https://img.pret.co.uk/fw.jpg")
    }

    /// Review fix: the card names s1 (Pret); an image tied to s2 (another site) is never shown
    /// under Pret's name. The first source's own image is used instead, or none.
    func testFactImageComesOnlyFromTheNamedSource() throws {
        let other = try XCTUnwrap(QuickSearchParser.parse(quickJSON(
            image: #"{"url":"https://coffee-guide.example/fw.jpg","sourceId":"s2"}"#)))
        XCTAssertEqual(other.factImageURL, "https://img.pret.co.uk/s1.jpg", "s1's own image, never s2's")
        XCTAssertEqual(QuickAnswerCard.factSourceName(other.sources), "Pret A Manger")
        let untied = try XCTUnwrap(QuickSearchParser.parse(quickJSON(image: #"{"url":"https://coffee-guide.example/fw.jpg"}"#)))
        XCTAssertNotEqual(untied.factImageURL, "https://coffee-guide.example/fw.jpg")
        let noSources = QuickSearchResult(answer: "x", facts: [], unsure: false, sources: [], live: false, searched: true,
                                          model: "", serviceTier: nil, elapsedMs: 0,
                                          image: QuickImage(url: "https://a.example/x.jpg", sourceId: "s1", width: nil, height: nil))
        XCTAssertNil(noSources.factImageURL)
    }

    /// show_card citing [s1, s2] names s1, so only s1 may give the picture.
    func testShowCardFactSourceIdIsTheNamedSource() {
        let guide = SearchSourceRef(id: "s2", title: "Coffee guide", url: "https://coffee-guide.example/", domain: "coffee-guide.example")
        let c = ctx(sources: [pret, guide])
        XCTAssertEqual(CardValidator.factSourceId(["s1", "s2"], context: c), "s1")
        XCTAssertEqual(CardValidator.factSourceName(["s1", "s2"], context: c), "Pret A Manger")
        XCTAssertEqual(CardValidator.factSourceId(["s9", "s2"], context: c), "s2", "the first id that resolves")
        XCTAssertNil(CardValidator.factSourceId(["s9"], context: c))
    }

    func testOlderServerAndUnsureCarryNoFactOrImage() throws {
        let old = try XCTUnwrap(QuickSearchParser.parse(JSONValue.decode(Data(#"{"answer":"x","facts":[],"searched":true}"#.utf8))!))
        XCTAssertNil(old.fact)
        XCTAssertNil(old.image)
        let unsure = try XCTUnwrap(QuickSearchParser.parse(quickJSON(unsure: true)))
        XCTAssertNil(unsure.fact)
        XCTAssertNil(unsure.image)
        XCTAssertTrue(unsure.sources.allSatisfy { $0.imageURL == nil })
        let tooLong = try XCTUnwrap(QuickSearchParser.parse(quickJSON(fact: #"{"value":"£4.50 for a regular","label":"x"}"#)))
        XCTAssertNil(tooLong.fact, "a value over 12 is never cut: no fact")
        let badImage = try XCTUnwrap(QuickSearchParser.parse(quickJSON(image: #"{"url":"javascript:alert(1)"}"#)))
        XCTAssertNil(badImage.image)
    }

    func testQuickResultWithFactBuildsAFactCard() throws {
        let r = try XCTUnwrap(QuickSearchParser.parse(quickJSON()))
        let built = try XCTUnwrap(QuickAnswerCard.build(for: r, context: ctx()))
        guard case .fact(let v, let l, let p, let img) = built.content else { return XCTFail("\(built.content)") }
        XCTAssertEqual(v, "£4.50")
        XCTAssertEqual(l, "Flat white · Pret")
        XCTAssertEqual(p?.text, "Pret A Manger")
        XCTAssertNil(img)
        XCTAssertTrue(built.hasSources)
        XCTAssertEqual(built.text, "£4.50 · Flat white · Pret")
    }

    func testFeedSourceIsNamedNeverLinked() {
        let sources = [QuickSource(id: "s1", title: "x", url: nil, feed: "oai-finance")]
        XCTAssertEqual(QuickAnswerCard.factSourceName(sources), "Live prices")
    }

    func testUnsureQuickResultGetsNoCard() throws {
        var r = try XCTUnwrap(QuickSearchParser.parse(quickJSON()))
        r = QuickSearchResult(answer: r.answer, facts: r.facts, unsure: true, sources: r.sources, live: false, searched: true,
                              model: "", serviceTier: nil, elapsedMs: 0, viaResearchFallback: false, fact: r.fact, image: r.image)
        XCTAssertNil(QuickAnswerCard.build(for: r, context: ctx()))
    }

    // MARK: Image policy

    func testImageURLRules() {
        XCTAssertNotNil(LensImagePolicy.allowedURL("https://img.pret.co.uk/a.jpg"))
        XCTAssertNotNil(LensImagePolicy.allowedURL("https://img.pret.co.uk:443/a.jpg"))
        XCTAssertNil(LensImagePolicy.allowedURL("http://img.pret.co.uk/a.jpg"))
        XCTAssertNil(LensImagePolicy.allowedURL("https://127.0.0.1/a.jpg"))
        XCTAssertNil(LensImagePolicy.allowedURL("https://127.1/a.jpg"))
        XCTAssertNil(LensImagePolicy.allowedURL("https://0x7f.0.0.1/a.jpg"))
        XCTAssertNil(LensImagePolicy.allowedURL("https://[::1]/a.jpg"))
        XCTAssertNil(LensImagePolicy.allowedURL("https://printer.local/a.jpg"))
        XCTAssertNil(LensImagePolicy.allowedURL("https://localhost/a.jpg"))
        XCTAssertNil(LensImagePolicy.allowedURL("https://intranet/a.jpg"))
        XCTAssertNil(LensImagePolicy.allowedURL("https://user:pw@img.example.com/a.jpg"))
        XCTAssertNil(LensImagePolicy.allowedURL("https://img.example.com:8443/a.jpg"))
        XCTAssertNil(LensImagePolicy.allowedURL("https://img.example.com/" + String(repeating: "a", count: 2100)))
        XCTAssertNil(LensImagePolicy.allowedURL(nil))
    }

    func testMimeLengthAndSizeCaps() {
        XCTAssertTrue(LensImagePolicy.isImageMIME("image/jpeg"))
        XCTAssertTrue(LensImagePolicy.isImageMIME("image/png; charset=binary"))
        XCTAssertFalse(LensImagePolicy.isImageMIME("image/svg+xml"))
        XCTAssertFalse(LensImagePolicy.isImageMIME("text/html"))
        XCTAssertFalse(LensImagePolicy.isImageMIME(nil))
        XCTAssertTrue(LensImagePolicy.lengthAllowed(-1))
        XCTAssertFalse(LensImagePolicy.lengthAllowed(1_000_001))
        XCTAssertFalse(LensImagePolicy.sourceSizeAllowed(width: 5000, height: 10))
        XCTAssertTrue(LensImagePolicy.outputSize(width: 1000, height: 500) == (160, 80))
        XCTAssertTrue(LensImagePolicy.outputSize(width: 90, height: 60) == (90, 60), "never upscaled")
        XCTAssertEqual(LensImagePolicy.key(for: "https://a.example.com/x"), LensImagePolicy.key(for: "https://a.example.com/x"))
        XCTAssertNotEqual(LensImagePolicy.key(for: "https://a.example.com/x"), LensImagePolicy.key(for: "https://a.example.com/y"))
        XCTAssertFalse(LensImagePolicy.key(for: "https://a.example.com/x").contains("example"), "the key never carries the URL")
        XCTAssertEqual(LensImagePolicy.logDomain("https://img.pret.co.uk/a.jpg?token=1"), "pret.co.uk")
    }

    // MARK: Fetcher (stub URLProtocol; no network)

    static func pngData(width: Int, height: Int) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for y in stride(from: 0, to: height, by: 20) {
            ctx.setFillColor(red: CGFloat(y % 255) / 255, green: 0.5, blue: 0.2, alpha: 1)
            ctx.fill(CGRect(x: 0, y: y, width: width, height: 20))
        }
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    func testFetcherDownscalesWithinCaps() async throws {
        StubImageProtocol.respond = .init(status: 200, mime: "image/png", body: Self.pngData(width: 1200, height: 600))
        let fetcher = LensImageFetcher(protocolClasses: [StubImageProtocol.self])
        let img = try await fetcher.fetch("https://img.example.com/big.png")
        XCTAssertEqual(img.width, 160)
        XCTAssertEqual(img.height, 80)
        XCTAssertLessThanOrEqual(img.jpeg.count, LensImagePolicy.maxJPEGBytes)
        XCTAssertNil(StubImageProtocol.lastCookieHeader, "no cookies are sent")
    }

    func testFetcherRefusesNonImagesOversizeAndErrors() async {
        let fetcher = LensImageFetcher(protocolClasses: [StubImageProtocol.self])
        StubImageProtocol.respond = .init(status: 200, mime: "text/html", body: Data("<html>".utf8))
        await assertFetchFails(fetcher, .notImage)
        StubImageProtocol.respond = .init(status: 200, mime: "image/jpeg", body: Data(count: 10), declaredLength: 2_000_000)
        await assertFetchFails(fetcher, .tooLarge)
        StubImageProtocol.respond = .init(status: 404, mime: "image/png", body: Self.pngData(width: 10, height: 10))
        await assertFetchFails(fetcher, .httpStatus)
        StubImageProtocol.respond = .init(status: 200, mime: "image/png", body: Data("not an image".utf8))
        await assertFetchFails(fetcher, .decode)
        await assertFetchFails(fetcher, .urlRefused, url: "http://img.example.com/a.png")
    }

    private func assertFetchFails(_ fetcher: LensImageFetcher, _ expected: LensImageFetchError,
                                  url: String = "https://img.example.com/a.png", line: UInt = #line) async {
        do {
            _ = try await fetcher.fetch(url)
            XCTFail("expected \(expected)", line: line)
        } catch let e as LensImageFetchError {
            XCTAssertEqual(e, expected, line: line)
        } catch {
            XCTFail("unexpected \(error)", line: line)
        }
    }
}

/// Serves one canned response for any request (tests only).
final class StubImageProtocol: URLProtocol, @unchecked Sendable {
    struct Response: Sendable {
        var status: Int
        var mime: String
        var body: Data
        var declaredLength: Int? = nil
    }
    nonisolated(unsafe) static var respond = Response(status: 200, mime: "image/png", body: Data())
    nonisolated(unsafe) static var lastCookieHeader: String?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastCookieHeader = request.value(forHTTPHeaderField: "Cookie")
        let r = Self.respond
        let headers = ["Content-Type": r.mime, "Content-Length": String(r.declaredLength ?? r.body.count)]
        let response = HTTPURLResponse(url: request.url!, statusCode: r.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: r.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

extension VisualAnswerTests {
    /// Review fix: the height fit never keeps a third-party picture without its source line.
    func testHeightFitKeepsOrDropsTheFactImageWithItsSource() {
        let image = LensImageRef(key: "k", sourceURL: "https://img.pret.co.uk/fw.jpg", width: 96, height: 96)
        let content = LensContent.fact(value: "£4.50", label: "Flat white · Pret", provenance: .sources("Pret A Manger", more: 0),
                                       image: image)
        for lift in [0.0, 24, 48, 72, 96] {
            for note in [nil, LensNote(.iCircle, "Searching · coffee", channel: .caption)] {
                let frame = LensFrame(id: "f", cls: .content, content: content, note: note,
                                      rail: LensRail(.listening, primary: .done), lift: lift)
                let fitted = HeightEstimator.fit(frame).frame
                guard case .fact(_, _, let prov, let img)? = fitted.content else { return XCTFail("fact must stay a fact") }
                XCTAssertEqual(prov == nil, img == nil, "lift \(lift): image and source go together")
            }
        }
    }
}
