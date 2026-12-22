// Patch M5 P5 sealing tests (docs/memory-import-m5/SPEC.md rev 2 §7; T8): the new keywords, bare 7-10 digit runs on
// their own line in IMPORTED text, and "20481234" (timetable_v1's invented student number) in no model-bound string
// this package builds: the request `text` parts and titles, `notes`, schedule titles, the stored document text and an
// imported fact's masked text. Times, dates and room numbers stay readable.

import XCTest

@MainActor
final class M5SealerTests: XCTestCase {
    private let v1Text = """
    Northbridge University · Autumn term 2026 timetable
    Student no.
    20481234
    Algorithms and Data Structures 09:00-11:00 Harland Building S2.01
    Discrete Mathematics Seminar 12:00-13:00 Mercer Hall 2.40 · 8 Oct 2026
    """

    func testKeywordsSealTheirValues() {
        for text in ["Student number 2048123", "student ID: AB12345", "Candidate number 4471-22", "Employee number 99812"] {
            let spans = MemorySealer.seal(text, askedPrivate: false)
            XCTAssertFalse(spans.isEmpty, text)
            XCTAssertEqual(spans.first?.rule, "S-account", text)
        }
        XCTAssertEqual(MemorySealer.seal("student union bar at 6", askedPrivate: false), [])
    }

    func testBareDigitRunOnItsOwnLineIsSealedInImportedTextOnly() {
        let masked = MemorySealer.maskImported(v1Text)
        XCTAssertFalse(masked.contains("20481234"))
        XCTAssertTrue(masked.contains("09:00-11:00"))
        XCTAssertTrue(masked.contains("S2.01"))
        XCTAssertTrue(masked.contains("2.40"))
        XCTAssertTrue(masked.contains("8 Oct 2026"))
        // An 8-digit line that looks like a date is still sealed in imported text (the usual rule spares dates).
        XCTAssertFalse(MemorySealer.maskImported("ID\n20261001\n").contains("20261001"))
        XCTAssertFalse(MemorySealer.maskImported("ID\n  2048123  \n").contains("2048123"))
        XCTAssertEqual(MemorySealer.maskImported("Room\n1234\n"), "Room\n1234\n")
        XCTAssertEqual(MemorySealer.maskImported("Code\n12345678901\n").contains("12345678901"), false)   // the usual 6+ rule
        // Spoken notes keep the old rules (a date-like 8-digit run stays).
        XCTAssertTrue(MemorySealer.seal("20261001", askedPrivate: false).isEmpty)
    }

    func testT8NoModelBoundStringCarriesTheStudentNumber() {
        // Request text parts and titles.
        let part = ImportRequestPart.textPart(v1Text, title: "Student no. 20481234")
        let context = ImportRequestContext(jobId: UUID(), origin: ImportOrigin.share, timezone: "Europe/London", at: Date(),
                                           hintTimetable: true)
        // Notes: an earlier note holding the number is masked.
        let record = MemoryRecord(id: UUID(), kind: .fact, text: "My student number is 20481234", subject: nil,
                                  sealedSpans: MemorySealer.seal("My student number is 20481234", askedPrivate: false), isPrivate: true,
                                  pinned: false, personId: nil, place: nil, createdAt: Date(), updatedAt: Date(), dateUnknown: false,
                                  timeZone: "UTC", expiresAt: nil, source: .autoLearned, consentSurface: .phone, version: 1)
        var ctx = context
        ctx.notes = ImportRequestBuilder.notes(from: [record])
        let set = ScheduleSet(id: UUID(), label: "Timetable 20481234", kind: .classes, timezone: "Europe/London", validFrom: nil, validTo: nil,
                              validToSource: .cap, week1Monday: nil, anchored: false, cycle: nil, importOrigin: ImportOrigin.share,
                              status: .active, createdAt: Date(), updatedAt: Date())
        let refs = ImportRequestBuilder.scheduleRefs([(set, ["Lab\n20481234"])])
        for batch in ImportRequestBuilder.batches([part]) {
            let body = JSONValue.object(ImportRequestBuilder.body(parts: batch, context: ctx, scheduleWire: refs.wire)).encodedString()
            XCTAssertNil(body.range(of: "20481234"))
            XCTAssertNotNil(body.range(of: "09:00-11:00"))
        }
    }

    func testT8StoredTextAndImportedFactsAreSealed() async throws {
        let vault = MemoryVault()
        let suite = "m5-sealer-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        vault.configure(MemoryVault.Dependencies(keys: FakeMemoryKeys(), store: FakeMemoryStore(), backup: nil, workspaceBinding: "ws",
                                                 defaults: defaults, importStore: FakeMemoryStore()))
        await vault.unlock()
        let doc = MemoryDocument(id: UUID(), importOrigin: ImportOrigin.share, kind: .image, title: "Photo", kindGuess: nil, summary: nil,
                                 createdAt: Date(), updatedAt: Date(), mime: nil, pageCount: nil, sha256: "s", thumbId: nil,
                                 status: .reading)
        _ = try vault.commitDocument(doc)
        try vault.saveDocumentText(docId: doc.id, text: v1Text)
        XCTAssertFalse(vault.documentText(docId: doc.id).contains("20481234"))
        XCTAssertTrue(vault.documentText(docId: doc.id).contains("Harland Building S2.01"))
        // An imported fact keeps its exact text; its model view (`maskedText`) is sealed.
        let outcome = await vault.saveImported(MemorySaveRequest(text: "Student number\n20481234", kindHint: .fact, source: .autoLearned,
                                                                 surface: .phone), importOrigin: ImportOrigin.share, documentId: doc.id)
        guard case .saved(let record, _) = outcome else { return XCTFail("not saved") }
        XCTAssertFalse(record.maskedText.contains("20481234"))
        XCTAssertTrue(record.isPrivate)
    }
}
