// Build A A21 "what is X" pictures (BUILD_A_PLAN D10, package L): title -> summary URL, the host
// rule, the thumbnail pick and the card content.

import XCTest

final class DefinitionImageTests: XCTestCase {
    func testSummaryURLFromTitle() {
        XCTAssertEqual(DefinitionImage.summaryURL(title: "Quokka")?.absoluteString,
                       "https://en.wikipedia.org/api/rest_v1/page/summary/Quokka")
        XCTAssertEqual(DefinitionImage.summaryURL(title: " Flat white ")?.absoluteString,
                       "https://en.wikipedia.org/api/rest_v1/page/summary/Flat_white")
        XCTAssertEqual(DefinitionImage.summaryURL(title: "Café au lait")?.host, "en.wikipedia.org")
    }

    func testModelTitleNeverBecomesAURL() {
        for bad in ["https://evil.example/x.png", "www.evil.com", "../../etc", "a/b", "Quokka?x=1", "Quokka#top",
                    "100%", "", String(repeating: "a", count: 81), "Line\nbreak"] {
            XCTAssertNil(DefinitionImage.summaryURL(title: bad), bad)
        }
    }

    func testImageHostRule() {
        XCTAssertTrue(DefinitionImage.isAllowedImage("https://upload.wikimedia.org/wikipedia/commons/thumb/a/a6/Quokka.jpg/320px-Quokka.jpg"))
        XCTAssertFalse(DefinitionImage.isAllowedImage("http://upload.wikimedia.org/x.jpg"), "https only")
        XCTAssertFalse(DefinitionImage.isAllowedImage("https://upload.wikimedia.org.evil.com/x.jpg"))
        XCTAssertFalse(DefinitionImage.isAllowedImage("https://evil.com/upload.wikimedia.org/x.jpg"))
        XCTAssertFalse(DefinitionImage.isAllowedImage("https://user@upload.wikimedia.org/x.jpg"))
        XCTAssertFalse(DefinitionImage.isAllowedImage("https://upload.wikimedia.org:8443/x.jpg"))
        XCTAssertFalse(DefinitionImage.isAllowedImage(nil))
    }

    func testThumbnailPick() {
        let ok = #"{"type":"standard","title":"Quokka","thumbnail":{"source":"https://upload.wikimedia.org/wikipedia/commons/thumb/q.jpg","width":320,"height":240}}"#
        XCTAssertEqual(DefinitionImage.thumbnail(fromSummary: Data(ok.utf8)), "https://upload.wikimedia.org/wikipedia/commons/thumb/q.jpg")
        let otherHost = #"{"type":"standard","thumbnail":{"source":"https://example.com/q.jpg"}}"#
        XCTAssertNil(DefinitionImage.thumbnail(fromSummary: Data(otherHost.utf8)))
        let disambiguation = #"{"type":"disambiguation","thumbnail":{"source":"https://upload.wikimedia.org/q.jpg"}}"#
        XCTAssertNil(DefinitionImage.thumbnail(fromSummary: Data(disambiguation.utf8)))
        XCTAssertNil(DefinitionImage.thumbnail(fromSummary: Data(#"{"type":"standard"}"#.utf8)))
        XCTAssertNil(DefinitionImage.thumbnail(fromSummary: Data("not json".utf8)))
        XCTAssertNil(DefinitionImage.thumbnail(fromSummary: Data(count: DefinitionImage.maxSummaryBytes + 1)))
    }

    func testContentGetsPictureAndWikipediaLine() {
        let ref = LensImageRef(key: "img:1", sourceURL: "https://upload.wikimedia.org/q.jpg", width: 120, height: 90)
        let fact = LensContent.fact(value: "Quokka", label: "Small wallaby", provenance: nil, image: nil)
        guard case .fact(_, _, let prov, let image) = DefinitionImage.content(fact, image: ref) else { return XCTFail() }
        XCTAssertEqual(prov?.text, "Wikipedia")
        XCTAssertEqual(image, ref)
        XCTAssertEqual(DefinitionImage.content(fact, image: nil), fact, "no picture: no Wikipedia line")
        let note = LensContent.fact(value: "Quokka", label: "x", provenance: .memory("2 Oct"), image: nil)
        XCTAssertEqual(DefinitionImage.content(note, image: ref), note, "the memory disclosure is never replaced (T6)")
    }

    func testWantedNeedsBothSwitchesAndATitle() {
        XCTAssertTrue(DefinitionImage.wanted(picture: "Quokka", flagDefinitionImages: true, flagLensImages: true))
        XCTAssertFalse(DefinitionImage.wanted(picture: "Quokka", flagDefinitionImages: true, flagLensImages: false))
        XCTAssertFalse(DefinitionImage.wanted(picture: "Quokka", flagDefinitionImages: false, flagLensImages: true))
        XCTAssertFalse(DefinitionImage.wanted(picture: nil, flagDefinitionImages: true, flagLensImages: true))
        XCTAssertFalse(DefinitionImage.wanted(picture: "https://x.com/a.png", flagDefinitionImages: true, flagLensImages: true))
    }

    func testDefinitionCardValidates() {
        // "what is a quokka": kind fact, title = the thing, label = what it is, picture = the article.
        let args = ShowCardArgs(kind: "fact", title: "Quokka", label: "Small wallaby", picture: "Quokka")
        guard case .valid(let card) = CardValidator.validate(args, context: CardValidationContext(), evidence: CardEvidence())
        else { return XCTFail() }
        XCTAssertEqual(card.content, .fact(value: "Quokka", label: "Small wallaby", provenance: nil, image: nil))
    }
}
