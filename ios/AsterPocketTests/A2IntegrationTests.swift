// Patch A2 coordinator tests: the sealer gap X1 reported ("the wifi password at home is …", "my PIN
// for the bike lock is 5512" were not sealed, so explicit saves and automatic extraction could send
// them back to the model and to the extract route unmasked). Pure. Synthetic text only.

import XCTest

final class A2IntegrationTests: XCTestCase {
    private func sealed(_ text: String) -> [String] {
        MemoryMasking.sealedValues(text, spans: MemorySealer.seal(text, askedPrivate: false))
    }

    func testQualifiedTriggersAreSealed() {
        let cases: [(String, [String])] = [
            ("The wifi password at home is sunflower22", ["sunflower22"]),
            ("My PIN for the bike lock is 5512", ["5512"]),
            ("the door code at Mum's flat is 4471, ring twice", ["4471"]),
            ("Password for the NAS: kettle-99", ["kettle-99"]),
            ("the alarm code at the office was 9081.", ["9081"]),
        ]
        for (text, expected) in cases {
            XCTAssertEqual(sealed(text), expected, text)
        }
    }

    func testQualifiedDescriptionsStayUnsealed() {
        let cases = [
            "The router admin password is on a sticker under the router",
            "The wifi password at home is on the fridge",
            "the code for the gate is written on the post",
            "The code is in the drawer which is locked",
            "My password for work, the one I always forget",
            "Locker 108",
        ]
        for text in cases {
            XCTAssertEqual(sealed(text), [], text)
        }
    }

    func testMaskedQualifiedValueNeverLeaves() {
        let text = "My PIN for the bike lock is 5512"
        let spans = MemorySealer.seal(text, askedPrivate: false)
        XCTAssertEqual(spans.first?.rule, "S-code")
        let masked = MemoryMasking.masked(text, spans: spans)
        XCTAssertFalse(masked.contains("5512"), masked)
    }

    func testExtractBatchMasksQualifiedValues() {
        var t = MemoryTranscript(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_790_000_000))
        let texts = ["The wifi password at home is sunflower22", "My PIN for the bike lock is 5512"]
        t.lines = texts.enumerated().map { i, text in
            MemoryTranscriptLine(id: UUID(), speaker: .you, text: text,
                                 at: Date(timeIntervalSince1970: 1_790_000_000 + Double(i) * 10))
        }
        let batch = MemoryExtraction.batch(t, notes: [], timeZone: TimeZone(identifier: "Europe/London")!)!
        for line in batch.request.lines {
            XCTAssertFalse(line.text.contains("sunflower22") || line.text.contains("5512"), line.text)
            XCTAssertTrue(line.text.contains("[sealed]"), line.text)
        }
    }
}
